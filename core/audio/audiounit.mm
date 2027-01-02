// Audio units (RemoteIO output, which many games mix their own sound into)
// on the host's AudioToolbox. Components and units are guest handles.
//
// The render callback is the only part that needs converting: the host calls
// it on its audio thread with an AudioBufferList of 64-bit AudioBuffers, so
// each unit keeps a guest copy of the callback's arguments
//   flags (4), AudioTimeStamp (64, same layout), AudioBufferList
//   { mNumberBuffers, { mNumberChannels, mDataByteSize, mData }... }
// with the sample data in guest memory, copied back to the host's buffers
// after the guest has filled them. Other properties (stream formats, flags)
// have the same layout in both ABIs and pass through, their values' bytes
// reversed for the big-endian (PowerPC) guest (guestaudio.h).

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/thunks/CTable.h"
#include "core/audio/guestaudio.h"
#include "core/appkit/Carbon.h"

#include <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <map>
#include <tuple>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace b32::audio {
void setDeviceFrames(uint32_t frames);  // the I/O size the guest set on its device
}
using namespace b32;
namespace ga = b32::audio;

namespace {

// A guest AURenderCallback: the render callback, or a render notification.
struct Callback {
    GuestAddr proc = 0, refCon = 0;
    GuestAddr scratch = 0;  // the callback's guest arguments
    uint32_t scratchSize = 0;
    // AudioUnit version 1's AUInputRenderCallback (kAudioUnitProperty_SetInputCallback, SDL 1.2's): the flags by
    // value and one AudioBuffer rather than a list: OSStatus (*)(refCon, flags, timeStamp, bus, AudioBuffer *).
    bool version1 = false;
    // The most frames the guest takes in a call (kAudioUnitProperty_MaximumFramesPerSlice), or 0 for any number.
    std::atomic<uint32_t> most{0};
};

struct Unit {
    AudioUnit host;
    uint32_t handle;
    // A render callback for each input (scope and element): a mixer has one for each of its buses (Peggle Deluxe's
    // sounds each feed one of a stereo mixer's inputs, and with one callback for the unit every bus called the sound
    // set last, so a sound being released was never serviced and the game waited for it for ever). Kept until the
    // unit is disposed: the host may be calling one when the guest replaces it.
    std::map<std::pair<AudioUnitScope, AudioUnitElement>, Callback *> renders;
    std::vector<Callback *> notifications;
    uint32_t most = 0;  // kAudioUnitProperty_MaximumFramesPerSlice as the guest set it
    Callback *renderFor(AudioUnitScope scope, AudioUnitElement element);
};

std::mutex lock;
std::unordered_map<uint32_t, Unit *> units;

// The guest sets callbacks from its audio thread too (Peggle's post-render notification reconnects its sounds).
Callback *Unit::renderFor(AudioUnitScope scope, AudioUnitElement element) {
    std::lock_guard guard(lock);
    Callback *&r = renders[{scope, element}];
    if (!r) r = new Callback;
    r->most = most;
    return r;
}

// The unit for a guest handle; for an unknown one (games stop units they
// never made, even NULL) the thunk returns paramErr, as the host would.
Unit *unitFor(Call &c, uint32_t handle) {
    std::lock_guard guard(lock);
    auto it = units.find(handle);
    if (it != units.end()) return it->second;
    c.ret(uint32_t(kAudio_ParamError));
    return nullptr;
}

GuestMemory &guestMemory() { return objc::Bridge::shared()->runtime().mem(); }
GuestHeap &guestHeap() { return objc::Bridge::shared()->runtime().heap(); }

constexpr uint32_t kTimeStampOffset = 4, kBufferListOffset = 4 + 64;

OSStatus callGuestOnce(void *data, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timeStamp, UInt32 bus,
                       UInt32 frames, AudioBufferList *ioData) {
    auto *unit = static_cast<Callback *>(data);
    GuestMemory &mem = guestMemory();
    static std::once_flag first;
    std::call_once(first, [&] { log("AudioUnit: the guest's first render callback, %u frames", frames); });
    uint32_t count = ioData ? ioData->mNumberBuffers : 0;
    uint32_t bytes = 0;
    for (uint32_t i = 0; i < count; i++) bytes += ioData->mBuffers[i].mDataByteSize;
    uint32_t listSize = 4 + count * 12;
    uint32_t needed = kBufferListOffset + listSize + bytes;
    if (needed > unit->scratchSize) {
        if (unit->scratch) guestHeap().free(unit->scratch);
        unit->scratchSize = needed * 2;
        unit->scratch = guestHeap().calloc(1, unit->scratchSize);
    }
    GuestAddr base = unit->scratch;
    mem.write<uint32_t>(base, flags ? *flags : 0);
    if (timeStamp) ga::writeTimeStamp(mem, base + kTimeStampOffset, *timeStamp);
    GuestAddr list = base + kBufferListOffset;
    mem.write<uint32_t>(list, count);
    GuestAddr samples = list + listSize;
    for (uint32_t i = 0; i < count; i++) {
        const AudioBuffer &b = ioData->mBuffers[i];
        mem.write<uint32_t>(list + 4 + i * 12, b.mNumberChannels);
        mem.write<uint32_t>(list + 8 + i * 12, b.mDataByteSize);
        mem.write<uint32_t>(list + 12 + i * 12, samples);
        if (b.mData) mem.copyIn(samples, b.mData, b.mDataByteSize);
        samples += b.mDataByteSize;
    }

    auto status = unit->version1
                      ? OSStatus(Runtime::threadCpu().call(unit->proc, {unit->refCon, flags ? *flags : 0u, base + kTimeStampOffset, bus, list + 4}))
                      : OSStatus(Runtime::threadCpu().call(unit->proc, {unit->refCon, base, base + kTimeStampOffset, bus, frames, list}));

    if (flags) *flags = mem.read<uint32_t>(base);
    for (uint32_t i = 0; i < count; i++) {
        AudioBuffer &b = ioData->mBuffers[i];
        GuestAddr guestData = mem.read<uint32_t>(list + 12 + i * 12);
        uint32_t size = std::min(mem.read<uint32_t>(list + 8 + i * 12), b.mDataByteSize);
        if (b.mData && guestData) std::memcpy(b.mData, mem.ptr<void>(guestData), size);
    }
    // B32_DUMP_AUDIO=file: every render's buffers appended to the file as they go to the host, raw (the stream's own
    // format: the layout logged once), to measure what a program plays (Scruffy3D's volume settings) without hearing it.
    static FILE *dump = [] {
        const char *path = getenv("B32_DUMP_AUDIO");
        return path ? std::fopen(path, "ab") : nullptr;
    }();
    if (dump && ioData) {
        static std::once_flag told;
        std::call_once(told, [&] {
            log("B32_DUMP_AUDIO: %u buffers a render, the first %u channels, %u bytes for %u frames", count,
                count ? ioData->mBuffers[0].mNumberChannels : 0, count ? ioData->mBuffers[0].mDataByteSize : 0, frames);
        });
        for (uint32_t i = 0; i < count; i++)
            if (ioData->mBuffers[i].mData) std::fwrite(ioData->mBuffers[i].mData, 1, ioData->mBuffers[i].mDataByteSize, dump);
        std::fflush(dump);
    }
    return status;
}
// The guest's callback for what the host requests, in slices of the most frames the guest takes in a call. A Song In The Void
// (PortAudio) set a device buffer and a largest slice of 64 frames. The device here goes on with 512, a unit limited to 64
// refuses that without calling anyone, and the game had no sound and waited for its voice.
OSStatus callGuest(void *data, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timeStamp, UInt32 bus,
                   UInt32 frames, AudioBufferList *ioData) {
    const uint32_t most = static_cast<Callback *>(data)->most;
    if (!most || frames <= most || !ioData) return callGuestOnce(data, flags, timeStamp, bus, frames, ioData);
    const uint32_t count = ioData->mNumberBuffers;
    std::vector<uint8_t> storage(offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * std::max(count, 1u));
    auto *part = reinterpret_cast<AudioBufferList *>(storage.data());
    part->mNumberBuffers = count;
    AudioTimeStamp when = timeStamp ? *timeStamp : AudioTimeStamp{};
    OSStatus status = noErr;
    for (uint32_t done = 0; done < frames && status == noErr;) {
        const uint32_t now = std::min(most, frames - done);
        for (uint32_t i = 0; i < count; i++) {
            const AudioBuffer &whole = ioData->mBuffers[i];
            const uint32_t each = whole.mDataByteSize / frames;
            part->mBuffers[i] = {whole.mNumberChannels, now * each, whole.mData ? static_cast<uint8_t *>(whole.mData) + done * each : nullptr};
        }
        status = callGuestOnce(data, flags, timeStamp ? &when : nullptr, bus, now, part);
        when.mSampleTime += now;
        done += now;
    }
    return status;
}

// The I/O size the guest set on its device (hal.mm), given to a unit that plays. On a Mac the device and the unit are the same
// hardware. Nestopia sets it to one emulated frame's sound and takes that much in each callback, and with 512 frames its store
// of sound overflowed in seconds. Sizes under 512 stay at 512, as shorter callbacks leave translated code little time.
std::atomic<uint32_t> deviceFrames{0};
void giveDeviceFrames(AudioUnit unit) {
    AudioComponentDescription about = {};
    if (!deviceFrames || AudioComponentGetDescription(AudioComponentInstanceGetComponent(unit), &about) != noErr ||
        about.componentType != kAudioUnitType_Output)
        return;
    const UInt32 frames = std::max<UInt32>(deviceFrames, 512);
    const OSStatus status = AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, sizeof frames);
    if (status != noErr || getenv("B32_TRACE_SOUND")) log("the output unit's buffer of %u frames: %d", frames, int(status));
}
}  // namespace
void b32::audio::setDeviceFrames(uint32_t frames) {
    if (deviceFrames.exchange(frames) == frames) return;
    std::vector<AudioUnit> all;  // set outside the lock, which the callbacks take
    {
        std::lock_guard guard(lock);
        for (auto &[handle, unit] : units) all.push_back(unit->host);
    }
    for (AudioUnit unit : all) giveDeviceFrames(unit);
}

// AudioComponent AudioComponentFindNext(AudioComponent, const AudioComponentDescription *)
B32_THUNK(_AudioComponentFindNext) {
    auto after = static_cast<AudioComponent>(hostPointer(c.args.u32()));
    GuestAddr descAddr = c.args.ptr();
    AudioComponentDescription desc = ga::readDescription(c.mem, descAddr);
    AudioComponent found = AudioComponentFindNext(after, &desc);
    c.ret(found ? hostHandle(found) : 0);
}

// OSStatus AudioComponentGetDescription(AudioComponent, AudioComponentDescription *): five UInt32s. OSStatus
// AudioComponentCopyName(AudioComponent, CFStringRef *) (Soundboard).
B32_THUNK(_AudioComponentGetDescription) {
    auto component = static_cast<AudioComponent>(hostPointer(c.args.u32()));
    GuestAddr out = c.args.ptr();
    AudioComponentDescription desc = {};
    OSStatus status = AudioComponentGetDescription(component, &desc);
    const uint32_t words[5] = {desc.componentType, desc.componentSubType, desc.componentManufacturer, desc.componentFlags,
                               desc.componentFlagsMask};
    if (out && status == noErr)
        for (uint32_t i = 0; i < 5; i++) c.mem.write<uint32_t>(out + i * 4, words[i]);
    c.ret(uint32_t(status));
}
B32_THUNK(_AudioComponentCopyName) {
    auto component = static_cast<AudioComponent>(hostPointer(c.args.u32()));
    GuestAddr out = c.args.ptr();
    CFStringRef name = nullptr;
    OSStatus status = AudioComponentCopyName(component, &name);
    if (out) c.mem.write<uint32_t>(out, name ? c.rt.bridge().toGuest((id)name) : 0);
    c.ret(uint32_t(status));
}

// OSStatus AudioComponentInstanceNew(AudioComponent, AudioComponentInstance *out)
B32_THUNK(_AudioComponentInstanceNew) {
    auto component = static_cast<AudioComponent>(hostPointer(c.args.u32()));
    GuestAddr out = c.args.ptr();
    AudioComponentInstance instance = nullptr;
    OSStatus status = AudioComponentInstanceNew(component, &instance);
    if (status == noErr) {
        auto *unit = new Unit{instance, hostHandle(instance)};
        {
            std::lock_guard guard(lock);
            units[unit->handle] = unit;
        }
        c.mem.write<uint32_t>(out, unit->handle);
    }
    c.ret(uint32_t(status));
}

B32_THUNK(_AudioComponentInstanceDispose) {
    Unit *unit = unitFor(c, c.args.u32());
    if (!unit) return;
    OSStatus status = AudioComponentInstanceDispose(unit->host);
    {
        std::lock_guard guard(lock);
        units.erase(unit->handle);
    }
    forgetHostHandle(unit->host);
    for (auto &[key, r] : unit->renders) {
        if (r->scratch) c.heap.free(r->scratch);
        delete r;
    }
    for (Callback *n : unit->notifications) {
        if (n->scratch) c.heap.free(n->scratch);
        delete n;
    }
    delete unit;
    c.ret(uint32_t(status));
}

// The old Component Manager's names for the same thing, with the same shapes: Component
// FindNextComponent(Component, ComponentDescription *) (whose description is AudioComponentDescription's),
// OSErr OpenAComponent(Component, ComponentInstance *), OSErr CloseComponent(ComponentInstance).
//
// QuickTime's components come after the sound units: picture decoders ('imdc') for the formats this Mac plays through AVFoundation or that are drawn here,
// compressors ('imco') as moviewriter.mm has them, movie importers ('eat ') for the files NewMovieFromFile opens, and graphics importers ('grip') for the ones ImageIO reads. They can be found and described,
// and not opened by their Component. VideoSpec's analysis ends with an error when its list of components has none of a kind.
namespace {
struct QuickTimeComponent {
    uint32_t type, subtype, maker;
    const char *name;
};
constexpr QuickTimeComponent kQuickTime[] = {
    {'imdc', 'avc1', 'appl', "H.264 Decoder"}, {'imdc', 'mp4v', 'appl', "MPEG-4 Video Decompressor"}, {'imdc', 'jpeg', 'appl', "Apple Photo - JPEG"},
    {'imdc', 'png ', 'appl', "Apple PNG"}, {'imdc', 'raw ', 'appl', "Apple None"}, {'imdc', 'apch', 'appl', "Apple ProRes 422 (HQ)"},
    {'imdc', 'apcn', 'appl', "Apple ProRes 422"}, {'imdc', 'apcs', 'appl', "Apple ProRes 422 (LT)"}, {'imdc', 'apco', 'appl', "Apple ProRes 422 (Proxy)"},
    {'imdc', 'ap4h', 'appl', "Apple ProRes 4444"}, {'imco', 'jpeg', 'appl', "Apple Photo - JPEG"}, {'imco', 'png ', 'appl', "Apple PNG"},
    {'imco', 'raw ', 'appl', "Apple None"}, {'imco', 'rle ', 'appl', "Apple Animation"}, {'imco', 'mp4v', 'appl', "Apple MPEG4 Compressor"},
    {'imco', 'avc1', 'appl', "Apple H.264"}, {'eat ', 'mpg4', 'vide', "MPEG-4"}, {'eat ', 'MPG3', 'soun', "MP3"}, {'eat ', 'WAVE', 'soun', "Wave"},
    {'eat ', 'AIFF', 'soun', "AIFF"}, {'eat ', 'M4A ', 'soun', "AAC Audio"}, {'eat ', 'Midi', 'musi', "Standard MIDI"}, {'grip', 'JPEG', 'appl', "JPEG"},
    {'grip', 'PNGf', 'appl', "PNG"}, {'grip', 'TIFF', 'appl', "TIFF"}, {'grip', 'GIFf', 'appl', "GIF"}, {'grip', 'BMPf', 'appl', "BMP"},
    {'grip', '8BPS', 'appl', "Photoshop"}, {'grex', 'BMPf', 'appl', "BMP"}, {'grex', 'JPEG', 'appl', "JPEG"}, {'grex', 'jp2 ', 'appl', "JPEG 2000"},
    {'grex', '8BPS', 'appl', "Photoshop"}, {'grex', 'PNGf', 'appl', "PNG"}, {'grex', 'TIFF', 'appl', "TIFF"}, {'grex', 'TPIC', 'appl', "TGA"},
    {'grex', 'GIFf', 'appl', "GIF"}};
constexpr uint32_t kFirstQuickTime = 0x7E000001, kQuickTimeCount = sizeof kQuickTime / sizeof *kQuickTime;
bool isQuickTime(uint32_t component) { return component >= kFirstQuickTime && component < kFirstQuickTime + kQuickTimeCount; }
bool quickTimeType(uint32_t type) { return type == 'imdc' || type == 'imco' || type == 'eat ' || type == 'grip' || type == 'grex'; }
uint32_t nextQuickTime(uint32_t after, const AudioComponentDescription &desc) {
    for (uint32_t i = isQuickTime(after) ? after - kFirstQuickTime + 1 : 0; i < kQuickTimeCount; i++) {
        const QuickTimeComponent &q = kQuickTime[i];
        if ((!desc.componentType || desc.componentType == q.type) && (!desc.componentSubType || desc.componentSubType == q.subtype) &&
            (!desc.componentManufacturer || desc.componentManufacturer == q.maker))
            return kFirstQuickTime + i;
    }
    return 0;
}
}  // namespace
namespace {
// The instance of a graphics importer or exporter in the list, or 0 for the other kinds.
uint32_t openPictureComponent(Call &c, uint32_t component) {
    const QuickTimeComponent &q = kQuickTime[component - kFirstQuickTime];
    if (q.type != 'grip' && q.type != 'grex') return 0;
    return uint32_t(c.cpu.call(c.rt.thunks().stubFor("_OpenDefaultComponent"), {q.type, q.subtype}));
}
}  // namespace
B32_THUNK(_FindNextComponent) {
    AudioComponentDescription desc = ga::readDescription(c.mem, c.cpu.arg(1));
    if (isQuickTime(c.cpu.arg(0)) || quickTimeType(desc.componentType)) return c.ret(nextQuickTime(c.cpu.arg(0), desc));
    // A component that is none of ours starts the search from the first: Video Ambush passes a variable it has not set.
    auto after = static_cast<AudioComponent>(b32::isHostHandle(c.cpu.arg(0)) ? hostPointer(c.cpu.arg(0)) : nullptr);
    // The Component Manager's 'sdev' (kSoundOutputDeviceType) and an old default output subtype are today's
    // output units; a mask of zero bits means "any".
    // AudioUnit version 1's description of the default output ('aunt', 'out ', 'def ': SDL 1.2's) is today's
    // kAudioUnitType_Output / kAudioUnitSubType_DefaultOutput / Apple.
    if (desc.componentType == 'aunt' && desc.componentSubType == 'out ') {
        desc.componentType = kAudioUnitType_Output;
        desc.componentSubType = desc.componentManufacturer == 'sys ' ? kAudioUnitSubType_SystemOutput : kAudioUnitSubType_DefaultOutput;
        desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    }
    AudioComponent found = AudioComponentFindNext(after, &desc);
    if (!found && !desc.componentType) return c.ret(nextQuickTime(0, desc));
    if (!found) log("FindNextComponent found nothing for '%.4s' '%.4s' '%.4s' flags %x mask %x", (char *)&desc.componentType,
                    (char *)&desc.componentSubType, (char *)&desc.componentManufacturer, desc.componentFlags, desc.componentFlagsMask);
    c.ret(found ? hostHandle(found) : 0);
}
B32_THUNK(_OpenAComponent) {
    // QuickTime's components but the picture ones are only in the list: badComponentType, and no instance (RealPlayer Converter then leaves out the H.264
    // compressor's settings).
    if (!isQuickTime(c.cpu.arg(0))) return thunk__AudioComponentInstanceNew(c);
    const uint32_t instance = openPictureComponent(c, c.cpu.arg(0));
    if (const GuestAddr out = c.cpu.arg(1)) c.mem.write<uint32_t>(out, instance);
    c.ret(instance ? 0 : uint32_t(-2005));
}
// long CallComponentVersion(ComponentInstance): the component's version (OpenAL's Mac framework checks the
// default output's); 0 for an instance not known here.
B32_THUNK(_CallComponentVersion) {
    Unit *unit = unitFor(c, c.args.u32());
    UInt32 version = 0;
    if (unit) AudioComponentGetVersion(AudioComponentInstanceGetComponent(unit->host), &version);
    c.ret(uint32_t(version));
}
// long GetComponentVersion(ComponentInstance): the same, under the Component Manager's other name (the OpenAL
// framework Tumblebugs carries).
B32_THUNK(_GetComponentVersion) { thunk__CallComponentVersion(c); }
// ComponentInstance OpenComponent(Component): OpenAComponent's older form, the instance returned (0 on failure)
// (OpenAL's Mac framework opens its default output this way).
B32_THUNK(_OpenComponent) {
    if (isQuickTime(c.cpu.arg(0))) return c.ret(openPictureComponent(c, c.cpu.arg(0)));
    auto component = static_cast<AudioComponent>(hostPointer(c.args.u32()));
    AudioComponentInstance instance = nullptr;
    if (!component || AudioComponentInstanceNew(component, &instance) != noErr) {
        c.ret(0);
        return;
    }
    auto *unit = new Unit{instance, hostHandle(instance)};
    {
        std::lock_guard guard(lock);
        units[unit->handle] = unit;
    }
    c.ret(unit->handle);
}
namespace b32 {
// Other kinds of component instance (QuickTime's graphics importers, in quickdraw.mm) are closed by whoever made
// them: true when the hook knew the instance.
extern bool (*closeComponentHook)(GuestAddr);  // defined in quickdraw.mm, which the PowerPC build also has
}  // namespace b32
B32_THUNK(_CloseComponent) {
    if (b32::closeComponentHook && b32::closeComponentHook(c.cpu.arg(0))) {
        c.ret(0);
        return;
    }
    thunk__AudioComponentInstanceDispose(c);
}
// OSErr GetComponentInfo(Component, ComponentDescription *, Handle name, Handle info, Handle icon): the
// description; the handles are left as they are.
B32_THUNK(_GetComponentInfo) {
    if (const uint32_t component = c.cpu.arg(0); isQuickTime(component)) {
        const QuickTimeComponent &d = kQuickTime[component - kFirstQuickTime];
        if (GuestAddr out = c.cpu.arg(1)) ga::writeDescription(c.mem, out, {d.type, d.subtype, d.maker, 0, 0});
        if (GuestAddr name = c.cpu.arg(2)) {
            const uint32_t length = uint32_t(std::strlen(d.name));
            c.cpu.call(c.rt.thunks().stubFor("_SetHandleSize"), {name, length + 1});
            const GuestAddr at = c.mem.read<uint32_t>(name);
            c.mem.write<uint8_t>(at, uint8_t(length));
            c.mem.copyIn(at + 1, d.name, length);
        }
        return c.ret(0);
    }
    auto component = static_cast<AudioComponent>(hostPointer(c.args.u32()));
    GuestAddr out = c.args.ptr();
    AudioComponentDescription desc = {};
    OSStatus status = component ? AudioComponentGetDescription(component, &desc) : OSStatus(kAudio_ParamError);
    if (out && status == noErr) ga::writeDescription(c.mem, out, desc);
    c.ret(uint32_t(status));
}
// Handle GetComponentInstanceStorage(ComponentInstance): what a component implementation keeps, which no
// unit here has.
B32_THUNK(_GetComponentInstanceStorage) {
    c.args.u32();
    c.ret(0);
}

B32_THUNK(_AudioUnitInitialize) {
    if (Unit *unit = unitFor(c, c.args.u32())) c.ret(uint32_t(AudioUnitInitialize(unit->host)));
}
B32_THUNK(_AudioUnitUninitialize) {
    if (Unit *unit = unitFor(c, c.args.u32())) c.ret(uint32_t(AudioUnitUninitialize(unit->host)));
}
B32_THUNK(_AudioOutputUnitStart) {
    if (Unit *unit = unitFor(c, c.args.u32())) {
        giveDeviceFrames(unit->host);
        OSStatus status = AudioOutputUnitStart(unit->host);
        if (status != noErr || getenv("B32_TRACE_SOUND")) {
            AudioStreamBasicDescription in = {}, out = {};
            UInt32 size = sizeof in, running = 0, small = sizeof running;
            AudioUnitGetProperty(unit->host, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &in, &size);
            size = sizeof out;
            AudioUnitGetProperty(unit->host, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &out, &size);
            AudioUnitGetProperty(unit->host, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &small);
            log("AudioOutputUnitStart: %d, running %u, from %g Hz %u channels %u bits flags 0x%x to %g Hz %u channels", int(status), running,
                in.mSampleRate, in.mChannelsPerFrame, in.mBitsPerChannel, in.mFormatFlags, out.mSampleRate, out.mChannelsPerFrame);
        }
        c.ret(uint32_t(status));
    }
}
B32_THUNK(_AudioOutputUnitStop) {
    if (Unit *unit = unitFor(c, c.args.u32())) c.ret(uint32_t(AudioOutputUnitStop(unit->host)));
}
// OSStatus AudioUnitReset(AudioUnit, AudioUnitScope, AudioUnitElement): PortAudio does so as it stops (Audacity's Play).
B32_THUNK(_AudioUnitReset) {
    Unit *unit = unitFor(c, c.args.u32());
    if (!unit) return;
    const AudioUnitScope scope = c.args.u32();
    const AudioUnitElement element = c.args.u32();
    c.ret(uint32_t(AudioUnitReset(unit->host, scope, element)));
}

// OSStatus AudioUnitSetProperty(AudioUnit, AudioUnitPropertyID, AudioUnitScope,
//     AudioUnitElement, const void *data, UInt32 size)
B32_THUNK(_AudioUnitSetProperty) {
    Unit *unit = unitFor(c, c.args.u32());
    if (!unit) return;
    AudioUnitPropertyID property = c.args.u32();
    AudioUnitScope scope = c.args.u32();
    AudioUnitElement element = c.args.u32();
    GuestAddr data = c.args.ptr();
    UInt32 size = c.args.u32();
    constexpr AudioUnitPropertyID kVersion1InputCallback = 7;  // kAudioUnitProperty_SetInputCallback, gone since 10.5's SDK
    if (property == kVersion1InputCallback) {
        // AudioUnitInputCallback { inputProc, inputProcRefCon }, run as today's render callback.
        Callback *render = unit->renderFor(scope, element);
        render->proc = data ? c.mem.read<uint32_t>(data) : 0;
        render->refCon = data ? c.mem.read<uint32_t>(data + 4) : 0;
        render->version1 = true;
        AURenderCallbackStruct callback = {render->proc ? callGuest : nullptr, render};
        c.ret(uint32_t(AudioUnitSetProperty(unit->host, kAudioUnitProperty_SetRenderCallback, scope, element, &callback, sizeof callback)));
        return;
    }
    if (property == kAudioUnitProperty_SetRenderCallback) {
        // A callback given with the output scope is the input's. Mac OS X of the time looked at the element only, and today's units
        // accept it and never call it (PortAudio gives it so: A Song In The Void had no sound, and waited for its voice).
        if (scope == kAudioUnitScope_Output) {
            static bool said = false;
            if (!said) log("AudioUnitSetProperty: a render callback with the output scope, set on the input");
            said = true;
            scope = kAudioUnitScope_Input;
        }
        // AURenderCallbackStruct { proc, refCon }: two guest words.
        Callback *render = unit->renderFor(scope, element);
        render->proc = data ? c.mem.read<uint32_t>(data) : 0;
        render->refCon = data ? c.mem.read<uint32_t>(data + 4) : 0;
        render->version1 = false;
        AURenderCallbackStruct callback = {render->proc ? callGuest : nullptr, render};
        OSStatus status = AudioUnitSetProperty(unit->host, property, scope, element, &callback, sizeof callback);
        if (status != noErr || getenv("B32_TRACE_SOUND"))
            log("AudioUnitSetProperty: render callback 0x%08x, scope %u, element %u: %d", render->proc, scope, element, int(status));
        c.ret(uint32_t(status));
        return;
    }
    // AudioUnitConnection { AudioUnit sourceAudioUnit; UInt32 sourceOutputNumber, destInputNumber }: the source is a
    // guest handle, the host unit behind it here (Peggle Deluxe joins its mixer to its output so).
    if (property == kAudioUnitProperty_MakeConnection && data && size >= 12) {
        AudioUnitConnection connection = {nullptr, c.mem.read<uint32_t>(data + 4), c.mem.read<uint32_t>(data + 8)};
        if (uint32_t source = c.mem.read<uint32_t>(data)) {
            std::lock_guard guard(lock);
            auto it = units.find(source);
            if (it == units.end()) return c.ret(uint32_t(kAudio_ParamError));
            connection.sourceAudioUnit = it->second->host;
        }
        c.ret(uint32_t(AudioUnitSetProperty(unit->host, property, scope, element, &connection, sizeof connection)));
        return;
    }
    // The guest's device is the HAL's virtual one (hal.mm), which the host's units don't know; they stay on
    // the default output.
    if (property == kAudioOutputUnitProperty_CurrentDevice) {
        c.ret(0);
        return;
    }
    if (property == kAudioOutputUnitProperty_SetInputCallback) {
        log("audio input callbacks aren't supported; ignoring");
        c.ret(0);
        return;
    }
    // Nor is recording: turning on the input bus (element 1) would only make
    // macOS ask for the microphone and block AudioOutputUnitStart until it's
    // answered (Black Ops Zombies' voice chat).
    if (property == kAudioOutputUnitProperty_EnableIO && scope == kAudioUnitScope_Input && element == 1) {
        c.ret(0);
        return;
    }
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, data ? size : 0, ga::unitPropertyLayout(property));
    // The host's unit has room for whatever the device requests, and the guest has slices of its size (callGuest).
    if (property == kAudioUnitProperty_MaximumFramesPerSlice && value.size() >= 4) {
        UInt32 &frames = *reinterpret_cast<UInt32 *>(value.data());
        std::lock_guard guard(lock);
        unit->most = frames;
        for (auto &[key, r] : unit->renders) r->most = frames;
        frames = std::max<UInt32>(frames, 4096);
    }
    OSStatus status = AudioUnitSetProperty(unit->host, property, scope, element, data ? value.data() : nullptr, size);
    // A big-endian guest names its own byte order in the formats it sets (kAudioFormatFlagsNativeEndian), and
    // today's units refuse big-endian samples on their output (the 3D mixer: kAudioUnitErr_FormatNotSupported). A
    // unit's output goes to the next host unit, not through the guest, so it takes the host's order there.
    if (ga::kGuestSwaps && status == kAudioUnitErr_FormatNotSupported && property == kAudioUnitProperty_StreamFormat &&
        scope == kAudioUnitScope_Output && size >= sizeof(AudioStreamBasicDescription)) {
        auto *format = reinterpret_cast<AudioStreamBasicDescription *>(value.data());
        if (format->mFormatFlags & kAudioFormatFlagIsBigEndian) {
            format->mFormatFlags &= ~kAudioFormatFlagIsBigEndian;
            status = AudioUnitSetProperty(unit->host, property, scope, element, value.data(), size);
        }
    }
    // B32_TRACE_SOUND=1: each property set and what the host's unit answered.
    static const bool trace = getenv("B32_TRACE_SOUND") != nullptr;
    if (trace || status != noErr) log("AudioUnitSetProperty %u, scope %u, element %u, %u bytes (first word %u): %d", property, scope, element, size,
                                        data && size >= 4 ? c.mem.read<uint32_t>(data) : 0, int(status));
    c.ret(uint32_t(status));
}

// OSStatus AudioUnitGetProperty(AudioUnit, AudioUnitPropertyID, AudioUnitScope,
//     AudioUnitElement, void *outData, UInt32 *ioSize)
// OSStatus AudioUnitGetPropertyInfo(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement,
//                                   UInt32 *size, Boolean *writable)
B32_THUNK(_AudioUnitGetPropertyInfo) {
    Unit *unit = unitFor(c, c.args.u32());
    if (!unit) return;
    AudioUnitPropertyID property = c.args.u32();
    AudioUnitScope scope = c.args.u32();
    AudioUnitElement element = c.args.u32();
    GuestAddr sizeOut = c.args.ptr(), writableOut = c.args.ptr();
    UInt32 size = 0;
    Boolean writable = false;
    OSStatus status = AudioUnitGetPropertyInfo(unit->host, property, scope, element, &size, &writable);
    // A property holding a CF object is a 4-byte reference here (see AudioUnitGetProperty).
    if (property == kAudioUnitProperty_ClassInfo || property == kAudioUnitProperty_ElementName ||
        property == kAudioUnitProperty_ParameterValueStrings || property == kAudioUnitProperty_FactoryPresets)
        size = 4;
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, size);
    if (writableOut) c.mem.write<uint8_t>(writableOut, writable);
    c.ret(uint32_t(status));
}

B32_THUNK(_AudioUnitGetProperty) {
    Unit *unit = unitFor(c, c.args.u32());
    if (!unit) return;
    AudioUnitPropertyID property = c.args.u32();
    AudioUnitScope scope = c.args.u32();
    AudioUnitElement element = c.args.u32();
    GuestAddr data = c.args.ptr(), size = c.args.ptr();
    // An output unit's device is the HAL's virtual one (hal.mm, device 2), whose properties the guest asks next:
    // Allegro 4's sound driver reads its name with AudioDeviceGetProperty and gives up on any other id (Garden of
    // Coloured Lights).
    if (property == kAudioOutputUnitProperty_CurrentDevice) {
        if (data) c.mem.write<uint32_t>(data, 2);
        if (size) c.mem.write<uint32_t>(size, 4);
        c.ret(0);
        return;
    }
    if (property == kAudioUnitProperty_MaximumFramesPerSlice && unit->most) {
        if (data) c.mem.write<uint32_t>(data, unit->most);
        if (size) c.mem.write<uint32_t>(size, 4);
        return c.ret(0);
    }
    // Properties holding a CF object (the caller owns it): a 4-byte guest
    // reference in place of the host pointer.
    if (property == kAudioUnitProperty_ClassInfo || property == kAudioUnitProperty_ElementName ||
        property == kAudioUnitProperty_ParameterValueStrings || property == kAudioUnitProperty_FactoryPresets) {
        CFTypeRef object = nullptr;
        UInt32 hostSize = sizeof object;
        OSStatus status = AudioUnitGetProperty(unit->host, property, scope, element, data ? &object : nullptr, &hostSize);
        if (data) c.mem.write<uint32_t>(data, status == noErr && object ? objc::Bridge::shared()->toGuest((id)object) : 0);
        if (size) c.mem.write<uint32_t>(size, 4);
        c.ret(uint32_t(status));
        return;
    }
    UInt32 hostSize = size ? c.mem.read<uint32_t>(size) : 0;
    // The copy is no larger than the property: a caller may pass a size it never set (Tumblebugs' OpenAL, for
    // property 3010), which the host only compared with the property's.
    UInt32 propertySize = 0;
    if (AudioUnitGetPropertyInfo(unit->host, property, scope, element, &propertySize, nullptr) == noErr)
        hostSize = std::min(hostSize, propertySize);
    ga::Layout layout = ga::unitPropertyLayout(property);
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, data ? hostSize : 0, layout);
    OSStatus status = AudioUnitGetProperty(unit->host, property, scope, element, data ? value.data() : nullptr, size ? &hostSize : nullptr);
    if (data && status == noErr) ga::copyOut(c.mem, data, value, std::min<UInt32>(hostSize, UInt32(value.size())), layout);
    if (size) c.mem.write<uint32_t>(size, hostSize);
    c.ret(uint32_t(status));
}

// OSStatus AudioUnitAddRenderNotify(AudioUnit, AURenderCallback, void *refCon): a guest
// function called before and after each render, with the same arguments.
B32_THUNK(_AudioUnitAddRenderNotify) {
    Unit *unit = unitFor(c, c.args.u32());
    if (!unit) return;
    auto *notification = new Callback{c.args.ptr(), c.args.ptr()};
    unit->notifications.push_back(notification);
    c.ret(uint32_t(AudioUnitAddRenderNotify(unit->host, callGuest, notification)));
}

// AudioUnitParameterValue (a float) AudioUnitGetParameter / SetParameter.
// OSStatus AudioUnitGetParameter(AudioUnit, AudioUnitParameterID, AudioUnitScope, AudioUnitElement,
//     AudioUnitParameterValue *)
B32_THUNK(_AudioUnitGetParameter) {
    Unit *unit = unitFor(c, c.args.u32());
    if (!unit) return;
    AudioUnitParameterID id = c.args.u32();
    AudioUnitScope scope = c.args.u32();
    AudioUnitElement element = c.args.u32();
    GuestAddr out = c.args.ptr();
    AudioUnitParameterValue value = 0;
    OSStatus status = AudioUnitGetParameter(unit->host, id, scope, element, &value);
    if (out) c.mem.write<float>(out, value);
    c.ret(uint32_t(status));
}
// OSStatus AudioUnitSetParameter(AudioUnit, AudioUnitParameterID, AudioUnitScope, AudioUnitElement,
//     AudioUnitParameterValue, UInt32 bufferOffsetInFrames)
// OSStatus MusicDeviceMIDIEvent(MusicDeviceComponent, UInt32 status, UInt32 data1, UInt32 data2,
// UInt32 offsetSampleFrame) and MusicDeviceSysEx(MusicDeviceComponent, const UInt8 *data, UInt32 length): to the
// host's unit (Allegro 4.2's MIDI driver plays through a DLS synth in a graph: Zelda Classic).
B32_THUNK(_MusicDeviceMIDIEvent) {
    Unit *unit = unitFor(c, c.args.u32());
    uint32_t status = c.args.u32(), data1 = c.args.u32(), data2 = c.args.u32(), offset = c.args.u32();
    c.ret(unit ? uint32_t(MusicDeviceMIDIEvent(unit->host, status, data1, data2, offset)) : uint32_t(kAudio_ParamError));
}
B32_THUNK(_MusicDeviceSysEx) {
    Unit *unit = unitFor(c, c.args.u32());
    GuestAddr data = c.args.ptr();
    uint32_t length = c.args.u32();
    if (!unit || (!data && length)) return c.ret(uint32_t(kAudio_ParamError));
    c.ret(uint32_t(MusicDeviceSysEx(unit->host, c.mem.ptr<UInt8>(data), length)));
}
B32_THUNK(_AudioUnitSetParameter) {
    Unit *unit = unitFor(c, c.args.u32());
    if (!unit) return;
    AudioUnitParameterID id = c.args.u32();
    AudioUnitScope scope = c.args.u32();
    AudioUnitElement element = c.args.u32();
    float value = c.args.f32();
    c.ret(uint32_t(AudioUnitSetParameter(unit->host, id, scope, element, value, c.args.u32())));
}

// OSStatus AudioUnitRemoveRenderNotify(AudioUnit, AURenderCallback, void *refCon)
B32_THUNK(_AudioUnitRemoveRenderNotify) {
    Unit *unit = unitFor(c, c.args.u32());
    if (!unit) return;
    GuestAddr proc = c.args.ptr(), refCon = c.args.ptr();
    for (auto it = unit->notifications.begin(); it != unit->notifications.end(); ++it) {
        Callback *n = *it;
        if (n->proc != proc || n->refCon != refCon) continue;
        OSStatus status = AudioUnitRemoveRenderNotify(unit->host, callGuest, n);
        // The host may be about to call it on the audio thread, so the
        // scratch arguments stay allocated.
        unit->notifications.erase(it);
        c.ret(uint32_t(status));
        return;
    }
    c.ret(0);
}

// Property listeners would call the guest from the host's notification
// threads; nothing so far needs them, so they're accepted and never called.
B32_THUNK(_AudioUnitAddPropertyListener) { c.ret(0); }
B32_THUNK(_AudioUnitRemovePropertyListener) { c.ret(0); }
B32_THUNK(_AudioUnitRemovePropertyListenerWithUserData) { c.ret(0); }

// OSStatus AudioUnitRender(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *,
//     UInt32 bus, UInt32 frames, AudioBufferList *): the flags and time stamp have the
// same layout, the buffer list is rebuilt with host pointers to the guest's samples.
B32_THUNK(_AudioUnitRender) {
    Unit *unit = unitFor(c, c.args.u32());
    if (!unit) return;
    GuestAddr flags = c.args.ptr(), timeStamp = c.args.ptr();
    UInt32 bus = c.args.u32(), frames = c.args.u32();
    GuestAddr list = c.args.ptr();
    uint32_t count = c.mem.read<uint32_t>(list);
    std::vector<uint8_t> storage(offsetof(AudioBufferList, mBuffers) + std::max(count, 1u) * sizeof(AudioBuffer));
    auto *hostList = reinterpret_cast<AudioBufferList *>(storage.data());
    hostList->mNumberBuffers = count;
    for (uint32_t i = 0; i < count; i++) {
        GuestAddr data = c.mem.read<uint32_t>(list + 12 + i * 12);
        if (!data) fatal("AudioUnitRender into the unit's own buffers isn't supported");
        hostList->mBuffers[i] = {c.mem.read<uint32_t>(list + 4 + i * 12), c.mem.read<uint32_t>(list + 8 + i * 12),
                                 c.mem.ptr<void>(data)};
    }
    AudioUnitRenderActionFlags hostFlags = flags ? c.mem.read<uint32_t>(flags) : 0;
    AudioTimeStamp hostTime = ga::readTimeStamp(c.mem, timeStamp);
    OSStatus status = AudioUnitRender(unit->host, flags ? &hostFlags : nullptr, &hostTime, bus, frames, hostList);
    if (flags) c.mem.write<uint32_t>(flags, hostFlags);
    for (uint32_t i = 0; i < count; i++) c.mem.write<uint32_t>(list + 8 + i * 12, hostList->mBuffers[i].mDataByteSize);
    c.ret(uint32_t(status));
}

// Processing graphs. The AUGraph is a host handle; AUNodes are plain numbers
// in both ABIs; a node's AudioUnit becomes a guest unit handle like one from
// AudioComponentInstanceNew (owned by the graph, so never disposed here).

namespace {

AUGraph graphFor(uint32_t handle) { return static_cast<AUGraph>(hostPointer(handle)); }

uint32_t unitHandle(AudioUnit host) {
    uint32_t handle = hostHandle(host);
    std::lock_guard guard(lock);
    if (!units.count(handle)) units[handle] = new Unit{host, handle};
    return handle;
}

}  // namespace

// OSStatus NewAUGraph(AUGraph *out)
B32_THUNK(_NewAUGraph) {
    GuestAddr out = c.args.ptr();
    AUGraph graph = nullptr;
    OSStatus status = NewAUGraph(&graph);
    if (status == noErr) c.mem.write<uint32_t>(out, hostHandle(graph));
    c.ret(uint32_t(status));
}

B32_THUNK(_DisposeAUGraph) {
    AUGraph graph = graphFor(c.args.u32());
    c.ret(uint32_t(DisposeAUGraph(graph)));
    forgetHostHandle(graph);
}

B32_THUNK(_AUGraphOpen) { c.ret(uint32_t(AUGraphOpen(graphFor(c.args.u32())))); }
B32_THUNK(_AUGraphClose) { c.ret(uint32_t(AUGraphClose(graphFor(c.args.u32())))); }
B32_THUNK(_AUGraphInitialize) { c.ret(uint32_t(AUGraphInitialize(graphFor(c.args.u32())))); }
B32_THUNK(_AUGraphUninitialize) { c.ret(uint32_t(AUGraphUninitialize(graphFor(c.args.u32())))); }
B32_THUNK(_AUGraphStart) { c.ret(uint32_t(AUGraphStart(graphFor(c.args.u32())))); }
B32_THUNK(_AUGraphStop) { c.ret(uint32_t(AUGraphStop(graphFor(c.args.u32())))); }

// OSStatus AUGraphIsOpen/IsInitialized/IsRunning(AUGraph, Boolean *out)
template <OSStatus (*query)(AUGraph, Boolean *)>
static void graphQuery(Call &c) {
    AUGraph graph = graphFor(c.args.u32());
    GuestAddr out = c.args.ptr();
    Boolean value = false;
    OSStatus status = query(graph, &value);
    if (out) c.mem.write<uint8_t>(out, value);
    c.ret(uint32_t(status));
}
B32_THUNK(_AUGraphIsOpen) { graphQuery<AUGraphIsOpen>(c); }
B32_THUNK(_AUGraphIsInitialized) { graphQuery<AUGraphIsInitialized>(c); }
B32_THUNK(_AUGraphIsRunning) { graphQuery<AUGraphIsRunning>(c); }

// OSStatus AUGraphUpdate(AUGraph, Boolean *outIsUpdated)
B32_THUNK(_AUGraphUpdate) { graphQuery<AUGraphUpdate>(c); }

// OSStatus AUGraphAddNode(AUGraph, const AudioComponentDescription *, AUNode *out)
B32_THUNK(_AUGraphAddNode) {
    AUGraph graph = graphFor(c.args.u32());
    AudioComponentDescription desc = ga::readDescription(c.mem, c.args.ptr());
    GuestAddr out = c.args.ptr();
    AUNode node = 0;
    OSStatus status = AUGraphAddNode(graph, &desc, &node);
    if (out) c.mem.write<int32_t>(out, node);
    c.ret(uint32_t(status));
}

// OSStatus AUGraphNewNode(AUGraph, const ComponentDescription *, UInt32 classDataSize, const void *classData,
// AUNode *out): the 10.0-10.4 call, AUGraphAddNode's predecessor (deprecated in 10.5, gone from today's headers);
// a ComponentDescription is laid out as an AudioComponentDescription, and the class data was reserved (zero).
B32_THUNK(_AUGraphNewNode) {
    AUGraph graph = graphFor(c.args.u32());
    AudioComponentDescription desc = ga::readDescription(c.mem, c.args.ptr());
    c.args.u32();  // inClassDataSize
    c.args.ptr();  // inClassData
    GuestAddr out = c.args.ptr();
    AUNode node = 0;
    OSStatus status = AUGraphAddNode(graph, &desc, &node);
    if (out) c.mem.write<int32_t>(out, node);
    c.ret(uint32_t(status));
}

// OSStatus AUGraphGetNodeInfo(AUGraph, AUNode, ComponentDescription *outDesc, UInt32 *outClassDataSize,
// void **outClassData, AudioUnit *outUnit): AUGraphNodeInfo's predecessor; no class data.
B32_THUNK(_AUGraphGetNodeInfo) {
    AUGraph graph = graphFor(c.args.u32());
    AUNode node = AUNode(c.args.u32());
    GuestAddr desc = c.args.ptr(), outSize = c.args.ptr(), outData = c.args.ptr(), outUnit = c.args.ptr();
    AudioUnit unit = nullptr;
    AudioComponentDescription hostDesc = {};
    OSStatus status = AUGraphNodeInfo(graph, node, desc ? &hostDesc : nullptr, outUnit ? &unit : nullptr);
    if (desc && status == noErr) ga::writeDescription(c.mem, desc, hostDesc);
    if (outSize) c.mem.write<uint32_t>(outSize, 0);
    if (outData) c.mem.write<uint32_t>(outData, 0);
    if (outUnit) c.mem.write<uint32_t>(outUnit, status == noErr && unit ? unitHandle(unit) : 0);
    c.ret(uint32_t(status));
}

B32_THUNK(_AUGraphRemoveNode) {
    AUGraph graph = graphFor(c.args.u32());
    c.ret(uint32_t(AUGraphRemoveNode(graph, AUNode(c.args.u32()))));
}

// OSStatus AUGraphGetNodeCount(AUGraph, UInt32 *out)
B32_THUNK(_AUGraphGetNodeCount) {
    AUGraph graph = graphFor(c.args.u32());
    GuestAddr out = c.args.ptr();
    UInt32 count = 0;
    OSStatus status = AUGraphGetNodeCount(graph, &count);
    if (out) c.mem.write<uint32_t>(out, count);
    c.ret(uint32_t(status));
}

// OSStatus AUGraphGetIndNode(AUGraph, UInt32 index, AUNode *out)
B32_THUNK(_AUGraphGetIndNode) {
    AUGraph graph = graphFor(c.args.u32());
    UInt32 index = c.args.u32();
    GuestAddr out = c.args.ptr();
    AUNode node = 0;
    OSStatus status = AUGraphGetIndNode(graph, index, &node);
    if (out) c.mem.write<int32_t>(out, node);
    c.ret(uint32_t(status));
}

// OSStatus AUGraphNodeInfo(AUGraph, AUNode, AudioComponentDescription *outDesc, AudioUnit *outUnit)
B32_THUNK(_AUGraphNodeInfo) {
    AUGraph graph = graphFor(c.args.u32());
    AUNode node = AUNode(c.args.u32());
    GuestAddr desc = c.args.ptr(), outUnit = c.args.ptr();
    AudioUnit unit = nullptr;
    AudioComponentDescription hostDesc = {};
    OSStatus status = AUGraphNodeInfo(graph, node, desc ? &hostDesc : nullptr, outUnit ? &unit : nullptr);
    if (desc && status == noErr) ga::writeDescription(c.mem, desc, hostDesc);
    if (outUnit) c.mem.write<uint32_t>(outUnit, status == noErr && unit ? unitHandle(unit) : 0);
    c.ret(uint32_t(status));
}

// OSStatus AUGraphConnectNodeInput(AUGraph, AUNode source, UInt32 sourceOutput, AUNode dest, UInt32 destInput)
B32_THUNK(_AUGraphConnectNodeInput) {
    AUGraph graph = graphFor(c.args.u32());
    AUNode source = AUNode(c.args.u32());
    UInt32 output = c.args.u32();
    AUNode dest = AUNode(c.args.u32());
    c.ret(uint32_t(AUGraphConnectNodeInput(graph, source, output, dest, c.args.u32())));
}

B32_THUNK(_AUGraphDisconnectNodeInput) {
    AUGraph graph = graphFor(c.args.u32());
    AUNode dest = AUNode(c.args.u32());
    c.ret(uint32_t(AUGraphDisconnectNodeInput(graph, dest, c.args.u32())));
}

// OSStatus AUGraphCountNodeInteractions(AUGraph, AUNode, UInt32 *), AUGraphGetNodeInteractions(AUGraph, AUNode, UInt32 *io,
// AUNodeInteraction *): an interaction is its type, 1 a connection (source, output, destination, input) and 2 an input callback
// (destination, input, then the callback, given as none: the graph has the host's stand-in for it).
B32_THUNK(_AUGraphCountNodeInteractions) {
    AUGraph graph = graphFor(c.args.u32());
    const AUNode node = AUNode(c.args.u32());
    UInt32 count = 0;
    const OSStatus status = AUGraphCountNodeInteractions(graph, node, &count);
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, count);
    c.ret(uint32_t(status));
}
B32_THUNK(_AUGraphGetNodeInteractions) {
    AUGraph graph = graphFor(c.args.u32());
    const AUNode node = AUNode(c.args.u32());
    const GuestAddr countAt = c.args.ptr(), out = c.args.ptr();
    UInt32 count = countAt ? c.mem.read<uint32_t>(countAt) : 0;
    std::vector<AUNodeInteraction> all(count);
    const OSStatus status = AUGraphGetNodeInteractions(graph, node, &count, all.data());
    if (status == noErr) {
        if (countAt) c.mem.write<uint32_t>(countAt, count);
        for (UInt32 i = 0; i < count && i < all.size() && out; i++) {
            const AUNodeInteraction &one = all[i];
            const GuestAddr at = out + i * 20;
            uint32_t words[5] = {one.nodeInteractionType, 0, 0, 0, 0};
            if (one.nodeInteractionType == kAUNodeInteraction_Connection)
                words[1] = uint32_t(one.nodeInteraction.connection.sourceNode), words[2] = one.nodeInteraction.connection.sourceOutputNumber,
                words[3] = uint32_t(one.nodeInteraction.connection.destNode), words[4] = one.nodeInteraction.connection.destInputNumber;
            else
                words[1] = uint32_t(one.nodeInteraction.inputCallback.destNode), words[2] = one.nodeInteraction.inputCallback.destInputNumber;
            c.mem.writeArray<uint32_t>(at, words, 5);
        }
    }
    c.ret(uint32_t(status));
}
// Listeners to audio units' parameters, which a program's panels follow: made and kept, and never called. OSStatus
// AUListenerCreate(proc, data, CFRunLoopRef, CFStringRef, Float32, ref *), AUEventListenerCreate(..., Float32, Float32, ref *), and the calls
// that take a listener.
static void makeListener(Call &c, int floats) {
    for (int i = 0; i < 4 + floats; i++) c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.heap.calloc(1, 16));
    c.ret(0);
}
B32_THUNK(_AUListenerCreate) { makeListener(c, 1); }
B32_THUNK(_AUEventListenerCreate) { makeListener(c, 2); }
B32_THUNK(_AUListenerDispose) {
    if (GuestAddr listener = c.args.ptr()) c.heap.free(listener);
    c.ret(0);
}
B32_THUNK(_AUListenerAddParameter) { c.ret(0); }
B32_THUNK(_AUListenerRemoveParameter) { c.ret(0); }
B32_THUNK(_AUParameterListenerNotify) { c.ret(0); }
B32_THUNK(_AUEventListenerAddEventType) { c.ret(0); }
B32_THUNK(_AUEventListenerRemoveEventType) { c.ret(0); }
B32_THUNK(_AUEventListenerNotify) { c.ret(0); }
B32_THUNK(_AUGraphClearConnections) { c.ret(uint32_t(AUGraphClearConnections(graphFor(c.args.u32())))); }

// OSStatus AUGraphSetNodeInputCallback(AUGraph, AUNode, UInt32 input, const AURenderCallbackStruct *):
// like a unit's render callback, one guest copy of the arguments per input.
B32_THUNK(_AUGraphSetNodeInputCallback) {
    AUGraph graph = graphFor(c.args.u32());
    AUNode node = AUNode(c.args.u32());
    UInt32 input = c.args.u32();
    GuestAddr data = c.args.ptr();
    // Kept for the graph's lifetime: the host may still be rendering with an
    // earlier one when it's replaced.
    auto *callback = new Callback{data ? c.mem.read<uint32_t>(data) : 0, data ? c.mem.read<uint32_t>(data + 4) : 0};
    AURenderCallbackStruct host = {callback->proc ? callGuest : nullptr, callback};
    c.ret(uint32_t(AUGraphSetNodeInputCallback(graph, node, input, &host)));
}

// OSStatus AUGraphAddRenderNotify(AUGraph, AURenderCallback, void *refCon): a guest function called before and after
// each render of the graph's output node, with the same arguments (Broken Sword 2 Remastered). The callback is kept
// by graph, function and refCon, for AUGraphRemoveRenderNotify.
namespace {
std::map<std::tuple<AUGraph, GuestAddr, GuestAddr>, Callback *> graphNotifications;
}
B32_THUNK(_AUGraphAddRenderNotify) {
    AUGraph graph = graphFor(c.args.u32());
    GuestAddr proc = c.args.ptr(), refCon = c.args.ptr();
    Callback *&notification = graphNotifications[{graph, proc, refCon}];
    if (!notification) notification = new Callback{proc, refCon};
    c.ret(uint32_t(AUGraphAddRenderNotify(graph, callGuest, notification)));
}
// OSStatus AUGraphRemoveRenderNotify(AUGraph, AURenderCallback, void *refCon). The callback stays allocated, as the
// host may be rendering with it.
B32_THUNK(_AUGraphRemoveRenderNotify) {
    AUGraph graph = graphFor(c.args.u32());
    GuestAddr proc = c.args.ptr(), refCon = c.args.ptr();
    auto it = graphNotifications.find({graph, proc, refCon});
    if (it == graphNotifications.end()) return c.ret(uint32_t(int32_t(kAudioUnitErr_InvalidParameter)));
    c.ret(uint32_t(AUGraphRemoveRenderNotify(graph, callGuest, it->second)));
}

// --- AudioFormat: what the system knows about formats ------------------------------------------
// The specifiers and answers games ask about (an AudioStreamBasicDescription, a format ID, a list of them)
// have the same layout in both ABIs.

namespace {
// A name, which comes as a CFString: 4 bytes in the guest and 8 here (Max's list of data formats).
bool formatName(AudioFormatPropertyID property) {
    return property == kAudioFormatProperty_FormatName || property == kAudioFormatProperty_ChannelLayoutName ||
           property == kAudioFormatProperty_ChannelLayoutSimpleName || property == kAudioFormatProperty_ChannelName ||
           property == kAudioFormatProperty_ChannelShortName;
}
}  // namespace
// OSStatus AudioFormatGetPropertyInfo(AudioFormatPropertyID, UInt32 specifierSize, const void *specifier,
//                                     UInt32 *size)
B32_THUNK(_AudioFormatGetPropertyInfo) {
    AudioFormatPropertyID property = c.args.u32();
    UInt32 specifierSize = c.args.u32();
    GuestAddr specifier = c.args.ptr(), sizeOut = c.args.ptr();
    UInt32 size = 0;
    std::vector<uint8_t> spec = ga::copyIn(c.mem, specifier, specifier ? specifierSize : 0, ga::formatSpecifierLayout(property, specifierSize));
    if (specifier && (property == kAudioFormatProperty_FormatList || property == kAudioFormatProperty_FirstPlayableFormatFromList))
        ga::toggleOrder(spec.data(), spec.size(), property == kAudioFormatProperty_FormatList ? ga::Layout::StreamFormats : ga::Layout::FormatListItems);
    OSStatus status = AudioFormatGetPropertyInfo(property, specifierSize, specifier ? spec.data() : nullptr, &size);
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, formatName(property) ? 4 : size);
    c.ret(uint32_t(status));
}
// OSStatus AudioFormatGetProperty(AudioFormatPropertyID, UInt32 specifierSize, const void *specifier,
//                                 UInt32 *ioSize, void *data)
B32_THUNK(_AudioFormatGetProperty) {
    AudioFormatPropertyID property = c.args.u32();
    UInt32 specifierSize = c.args.u32();
    GuestAddr specifier = c.args.ptr(), size = c.args.ptr(), data = c.args.ptr();
    std::vector<uint8_t> spec = ga::copyIn(c.mem, specifier, specifier ? specifierSize : 0, ga::formatSpecifierLayout(property, specifierSize));
    // FormatList's specifier is an AudioFormatInfo (an AudioStreamBasicDescription, then a cookie's pointer and size);
    // FirstPlayableFormatFromList's is a list of AudioFormatListItems.
    if (specifier && (property == kAudioFormatProperty_FormatList || property == kAudioFormatProperty_FirstPlayableFormatFromList))
        ga::toggleOrder(spec.data(), spec.size(), property == kAudioFormatProperty_FormatList ? ga::Layout::StreamFormats : ga::Layout::FormatListItems);
    if (formatName(property) && size && data) {
        id name = nil;
        UInt32 nameSize = sizeof name;
        const OSStatus status = AudioFormatGetProperty(property, specifierSize, specifier ? spec.data() : nullptr, &nameSize, &name);
        c.mem.write<uint32_t>(data, status == noErr && name ? c.rt.bridge().toGuest(name) : 0);
        c.mem.write<uint32_t>(size, 4);
        return c.ret(uint32_t(status));
    }
    UInt32 hostSize = size ? c.mem.read<uint32_t>(size) : 0;
    ga::Layout layout = ga::formatDataLayout(property);
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, data ? hostSize : 0, layout);
    OSStatus status = AudioFormatGetProperty(property, specifierSize, specifier ? spec.data() : nullptr, size ? &hostSize : nullptr,
                                             data ? value.data() : nullptr);
    if (data && status == noErr) ga::copyOut(c.mem, data, value, std::min<UInt32>(hostSize, UInt32(value.size())), layout);
    if (size) c.mem.write<uint32_t>(size, hostSize);
    c.ret(uint32_t(status));
}

// --- MusicSequence's tracks and events (10.5 MusicPlayer.h), the host's ----------------------------------------
// Sequences, tracks and iterators are handles, as the forwarded MusicPlayer calls give them. Bug Defender reads
// its MIDI files' events and is told of user events as they play.
namespace {
// An event's data, copied into the guest: kept until the iterator's next GetEventInfo or its disposal. The
// structures MusicPlayer.h gives for each event type are laid out alike on i386 and the host, except AUPresetEvent,
// whose property list pointer means nothing to the guest.
std::mutex musicLock;
std::unordered_map<uint32_t, GuestAddr> eventCopies;  // by iterator handle
struct GuestUserCallback {
    GuestAddr function = 0, clientData = 0;
};
std::unordered_map<uint32_t, GuestUserCallback> userCallbacks;  // by sequence handle
void userEventFired(void *client, MusicSequence sequence, MusicTrack track, MusicTimeStamp time,
                    const MusicEventUserData *data, MusicTimeStamp startBeat, MusicTimeStamp endBeat) {
    GuestUserCallback callback;
    {
        std::lock_guard guard(musicLock);
        auto it = userCallbacks.find(uint32_t(uintptr_t(client)));
        if (it == userCallbacks.end() || !it->second.function) return;
        callback = it->second;
    }
    Runtime &rt = b32::objc::Bridge::shared()->runtime();
    uint32_t length = data ? data->length : 0;
    GuestAddr copy = rt.heap().alloc(4 + std::max<uint32_t>(length, 1));
    rt.mem().write<uint32_t>(copy, length);
    if (length) rt.mem().copyIn(copy + 4, data->data, length);
    auto words = [](double v, uint32_t &lo, uint32_t &hi) {
        uint64_t bits;
        memcpy(&bits, &v, 8);
        lo = uint32_t(bits), hi = uint32_t(bits >> 32);
    };
    uint32_t t0, t1, s0, s1, e0, e1;
    words(time, t0, t1), words(startBeat, s0, s1), words(endBeat, e0, e1);
    Runtime::threadCpu().call(callback.function, {callback.clientData, hostHandle(sequence), hostHandle(track), t0, t1, copy,
                                                  s0, s1, e0, e1});
    rt.heap().free(copy);
}
}  // namespace
// OSStatus MusicSequenceGetTrackCount(MusicSequence, UInt32 *)
B32_THUNK(_MusicSequenceGetTrackCount) {
    auto sequence = static_cast<MusicSequence>(hostPointer(c.args.u32()));
    GuestAddr out = c.args.ptr();
    UInt32 count = 0;
    OSStatus err = MusicSequenceGetTrackCount(sequence, &count);
    if (out) c.mem.write<uint32_t>(out, count);
    c.ret(uint32_t(err));
}
// OSStatus MusicSequenceGetIndTrack(MusicSequence, UInt32 index, MusicTrack *)
B32_THUNK(_MusicSequenceGetIndTrack) {
    auto sequence = static_cast<MusicSequence>(hostPointer(c.args.u32()));
    uint32_t index = c.args.u32();
    GuestAddr out = c.args.ptr();
    MusicTrack track = nullptr;
    OSStatus err = MusicSequenceGetIndTrack(sequence, index, &track);
    if (out) c.mem.write<uint32_t>(out, track ? hostHandle(track) : 0);
    c.ret(uint32_t(err));
}
// OSStatus MusicSequenceLoadSMF(MusicSequence, const FSSpec *): gone from the host; the file the spec names, through
// MusicSequenceFileLoad as a MIDI file.
B32_THUNK(_MusicSequenceLoadSMF) {
    auto sequence = static_cast<MusicSequence>(hostPointer(c.args.u32()));
    std::string path = b32::appkit::specFilePath(c, c.args.ptr());
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]];
    c.ret(uint32_t(MusicSequenceFileLoad(sequence, (__bridge CFURLRef)url, kMusicSequenceFile_MIDIType, 0)));
}
// OSStatus MusicSequenceLoadSMFData(MusicSequence, CFDataRef): gone from the host; the data through
// MusicSequenceFileLoadData as a MIDI file (Race Into Space's music).
B32_THUNK(_MusicSequenceLoadSMFData) {
    auto sequence = static_cast<MusicSequence>(hostPointer(c.args.u32()));
    id data = c.rt.bridge().toHost(c.args.ptr());
    c.ret(uint32_t(MusicSequenceFileLoadData(sequence, (__bridge CFDataRef)data, kMusicSequenceFile_MIDIType, 0)));
}
// OSStatus MusicPlayerGetTime(MusicPlayer, MusicTimeStamp *): a double, laid out alike on i386 and the host.
B32_THUNK(_MusicPlayerGetTime) {
    auto player = static_cast<MusicPlayer>(hostPointer(c.args.u32()));
    GuestAddr out = c.args.ptr();
    MusicTimeStamp time = 0;
    OSStatus err = MusicPlayerGetTime(player, &time);
    if (out) c.mem.write<double>(out, time);
    c.ret(uint32_t(err));
}
// OSStatus MusicSequenceSetUserCallback(MusicSequence, MusicSequenceUserCallback, void *clientData): the guest's
// routine called on the player's thread with the event's data copied in (MusicEventUserData: length, then bytes).
B32_THUNK(_MusicSequenceSetUserCallback) {
    uint32_t handle = c.args.u32();
    auto sequence = static_cast<MusicSequence>(hostPointer(handle));
    GuestAddr function = c.args.ptr(), client = c.args.ptr();
    {
        std::lock_guard guard(musicLock);
        if (function) userCallbacks[handle] = {function, client};
        else userCallbacks.erase(handle);
    }
    c.ret(uint32_t(MusicSequenceSetUserCallback(sequence, function ? userEventFired : nullptr, (void *)uintptr_t(handle))));
}
// OSStatus NewMusicEventIterator(MusicTrack, MusicEventIterator *), DisposeMusicEventIterator(MusicEventIterator),
// MusicEventIteratorHasNextEvent(MusicEventIterator, Boolean *), MusicEventIteratorNextEvent(MusicEventIterator)
B32_THUNK(_NewMusicEventIterator) {
    auto track = static_cast<MusicTrack>(hostPointer(c.args.u32()));
    GuestAddr out = c.args.ptr();
    MusicEventIterator iterator = nullptr;
    OSStatus err = NewMusicEventIterator(track, &iterator);
    if (out) c.mem.write<uint32_t>(out, iterator ? hostHandle(iterator) : 0);
    c.ret(uint32_t(err));
}
B32_THUNK(_DisposeMusicEventIterator) {
    uint32_t handle = c.args.u32();
    auto iterator = static_cast<MusicEventIterator>(hostPointer(handle));
    {
        std::lock_guard guard(musicLock);
        auto it = eventCopies.find(handle);
        if (it != eventCopies.end()) c.heap.free(it->second), eventCopies.erase(it);
    }
    if (iterator) forgetHostHandle(iterator);
    c.ret(uint32_t(DisposeMusicEventIterator(iterator)));
}
B32_THUNK(_MusicEventIteratorHasNextEvent) {
    auto iterator = static_cast<MusicEventIterator>(hostPointer(c.args.u32()));
    GuestAddr out = c.args.ptr();
    Boolean has = false;
    OSStatus err = MusicEventIteratorHasNextEvent(iterator, &has);
    if (out) c.mem.write<uint8_t>(out, has);
    c.ret(uint32_t(err));
}
B32_THUNK(_MusicEventIteratorNextEvent) {
    c.ret(uint32_t(MusicEventIteratorNextEvent(static_cast<MusicEventIterator>(hostPointer(c.args.u32())))));
}
// OSStatus MusicEventIteratorGetEventInfo(MusicEventIterator, MusicTimeStamp *, MusicEventType *, const void **data,
// UInt32 *size): the data copied into the guest (see eventCopies).
B32_THUNK(_MusicEventIteratorGetEventInfo) {
    uint32_t handle = c.args.u32();
    auto iterator = static_cast<MusicEventIterator>(hostPointer(handle));
    GuestAddr timeOut = c.args.ptr(), typeOut = c.args.ptr(), dataOut = c.args.ptr(), sizeOut = c.args.ptr();
    MusicTimeStamp time = 0;
    MusicEventType type = 0;
    const void *data = nullptr;
    UInt32 size = 0;
    OSStatus err = MusicEventIteratorGetEventInfo(iterator, &time, &type, &data, &size);
    if (timeOut) c.mem.write<double>(timeOut, time);
    if (typeOut) c.mem.write<uint32_t>(typeOut, type);
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, size);
    if (dataOut) {
        GuestAddr copy = 0;
        if (err == noErr && data && size) {
            copy = c.heap.alloc(size);
            c.mem.copyIn(copy, data, size);
        }
        std::lock_guard guard(musicLock);
        auto it = eventCopies.find(handle);
        if (it != eventCopies.end()) c.heap.free(it->second);
        if (copy) eventCopies[handle] = copy;
        else if (it != eventCopies.end()) eventCopies.erase(it);
        c.mem.write<uint32_t>(dataOut, copy);
    }
    c.ret(uint32_t(err));
}

// long CountComponents(ComponentDescription *): how many FindNextComponent goes through.
B32_THUNK(_CountComponents) {
    AudioComponentDescription desc = ga::readDescription(c.mem, c.cpu.arg(0));
    uint32_t count = quickTimeType(desc.componentType) ? 0 : AudioComponentCount(&desc);
    for (uint32_t q = nextQuickTime(0, desc); q; q = nextQuickTime(q, desc)) count++;
    c.ret(count);
}
