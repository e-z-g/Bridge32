// The Audio Hardware API that older Mac guests drive directly (the BASS library
// among them). The modern SDK has dropped these calls, and a guest only needs
// one place to send its samples, so this presents a single stereo output device
// and feeds the guest's IOProc from the host's default output unit.
//
// An IOProc runs as (device, now, in, inTime, out, outTime, client), with 32-bit
// AudioBufferLists. Everything handed to the guest, and the samples it hands
// back, are in its byte order, which for a PowerPC guest isn't the host's.

#include "core/GuestClock.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/thunks/Thunks.h"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>

#include <atomic>
#include <cstring>
#include <mutex>
#include <set>
#include <vector>

namespace b32::audio {
void setDeviceFrames(uint32_t frames);  // audiounit.mm
}
using namespace b32;

namespace {
// Not 1: that's kAudioObjectSystemObject to a guest using the AudioObject calls.
constexpr uint32_t kDevice = 2;
constexpr uint32_t kStream = 3;  // the device's one output stream (kAudioDevicePropertyStreams)
constexpr uint32_t kInputStream = 4;  // and its input stream, when it has one
constexpr uint32_t kChannels = 2, kFrameBytes = kChannels * sizeof(Float32);
constexpr uint32_t kMinFrames = 64, kMaxFrames = 4096;
constexpr OSStatus kUnknownProperty = 'who?', kBadDevice = '!dev', kNotRunning = 'stop';
constexpr uint32_t kTimesSize = 3 * sizeof(AudioTimeStamp);

struct Device {
    std::mutex lock;
    Float64 rate = 44100;
    uint32_t frames = 512;
    GuestAddr proc = 0, client = 0;
    AudioUnit unit = nullptr;
    bool running = false;
    std::atomic<uint64_t> sampleTime{0};
    // The host time from which the guest's IOProc is called; until then the output is silent. AudioOutputUnitStart waits
    // for the host's output, so the first callback could come while the guest was still in AudioDeviceStart. irrKlang
    // makes the lock its IOProc uses right after that call (Swords & Soldiers: a null read in some starts).
    std::atomic<uint64_t> callsFrom{UINT64_MAX};
    GuestAddr scratch = 0;
    uint32_t scratchSize = 0;
} device;

AudioStreamBasicDescription format() {
    AudioStreamBasicDescription d{};
    d.mSampleRate = device.rate;
    d.mFormatID = kAudioFormatLinearPCM;
    d.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian;
    d.mBytesPerPacket = d.mBytesPerFrame = kFrameBytes;
    d.mFramesPerPacket = 1;
    d.mChannelsPerFrame = kChannels;
    d.mBitsPerChannel = 32;
    return d;
}

// The format as the guest reads it: the same, but "native endian" means the guest's.
AudioStreamBasicDescription guestFormat() {
    AudioStreamBasicDescription d = format();
    d.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
#if defined(B32_GUEST_BIG_ENDIAN)
    d.mFormatFlags |= kAudioFormatFlagIsBigEndian;
#endif
    return d;
}

// An AudioTimeStamp is 64 bytes in the guest's byte order: { sampleTime, hostTime, rateScalar, wordClockTime,
// SMPTETime (24 bytes), flags, reserved }.
void writeTimeStamp(GuestMemory &mem, GuestAddr at, const AudioTimeStamp &s) {
    mem.write<double>(at, s.mSampleTime);
    mem.write<uint64_t>(at + 8, b32::guestTime(s.mHostTime));
    mem.write<double>(at + 16, s.mRateScalar);
    mem.write<uint64_t>(at + 24, s.mWordClockTime);
    mem.write<int16_t>(at + 32, s.mSMPTETime.mSubframes);
    mem.write<int16_t>(at + 34, s.mSMPTETime.mSubframeDivisor);
    mem.write<uint32_t>(at + 36, s.mSMPTETime.mCounter);
    mem.write<uint32_t>(at + 40, s.mSMPTETime.mType);
    mem.write<uint32_t>(at + 44, s.mSMPTETime.mFlags);
    mem.write<int16_t>(at + 48, s.mSMPTETime.mHours);
    mem.write<int16_t>(at + 50, s.mSMPTETime.mMinutes);
    mem.write<int16_t>(at + 52, s.mSMPTETime.mSeconds);
    mem.write<int16_t>(at + 54, s.mSMPTETime.mFrames);
    mem.write<uint32_t>(at + 56, s.mFlags);
    mem.write<uint32_t>(at + 60, s.mReserved);
}

GuestMemory &guestMemory() { return objc::Bridge::shared()->runtime().mem(); }
GuestHeap &guestHeap() { return objc::Bridge::shared()->runtime().heap(); }

// Whether the device has an input too, which is silent. It has one for Max/MSP alone (pMix): its driver stops when no device has an input, as each Mac of its time
// had one, and other programs offer to record when there is one.
bool hasInput() {
    static std::atomic<int> known{-1};
    static std::atomic<size_t> seen{0};
    if (known.load() == 1) return true;
    Runtime &rt = objc::Bridge::shared()->runtime();
    const size_t count = rt.imageCount();
    for (size_t i = seen.exchange(count); i < count; i++)
        if (rt.imageAt(i).path.ends_with("/MaxAudioAPI")) known = 1;
    return known.load() == 1;
}

OSStatus render(void *, AudioUnitRenderActionFlags *, const AudioTimeStamp *time, UInt32, UInt32 frames, AudioBufferList *io) {
    AudioBuffer &output = io->mBuffers[0];
    if (AudioGetCurrentHostTime() < device.callsFrom.load()) {
        std::memset(output.mData, 0, output.mDataByteSize);
        return noErr;
    }
    uint32_t bytes = frames * kFrameBytes;
    const bool input = hasInput();
    uint32_t inputList = kTimesSize, outputList = inputList + 16, samples = outputList + 16, silence = samples + bytes;
    const uint32_t needed = silence + (input ? bytes : 0);
    if (needed > device.scratchSize) {
        if (device.scratch) guestHeap().free(device.scratch);
        device.scratchSize = needed * 2;
        device.scratch = guestHeap().calloc(1, device.scratchSize);
    }
    GuestMemory &mem = guestMemory();
    GuestAddr base = device.scratch;
    AudioTimeStamp stamp = *time;
    stamp.mSampleTime = Float64(device.sampleTime.load());
    stamp.mFlags |= kAudioTimeStampSampleTimeValid;
    for (uint32_t i = 0; i < 3; i++) writeTimeStamp(mem, base + i * uint32_t(sizeof stamp), stamp);
    mem.write<uint32_t>(base + inputList, input ? 1 : 0);
    if (input) {
        mem.write<uint32_t>(base + inputList + 4, kChannels);
        mem.write<uint32_t>(base + inputList + 8, bytes);
        mem.write<uint32_t>(base + inputList + 12, base + silence);
        std::memset(mem.ptr<uint8_t>(base + silence), 0, bytes);
    }
    mem.write<uint32_t>(base + outputList, 1);
    mem.write<uint32_t>(base + outputList + 4, kChannels);
    mem.write<uint32_t>(base + outputList + 8, bytes);
    mem.write<uint32_t>(base + outputList + 12, base + samples);
    std::memset(mem.ptr<uint8_t>(base + samples), 0, bytes);

    Runtime::threadCpu().call(device.proc, {kDevice, base, base + inputList, base + 64, base + outputList, base + 128, device.client});

    // The guest mixed floats in its own byte order.
    float *out = static_cast<float *>(output.mData);
    uint32_t count = std::min(bytes, output.mDataByteSize) / sizeof(float);
    for (uint32_t i = 0; i < count; i++) out[i] = mem.read<float>(base + samples + i * 4);
    device.sampleTime += frames;
    return noErr;
}

OSStatus startUnit() {
    AudioComponentDescription d{kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent component = AudioComponentFindNext(nullptr, &d);
    if (!component) return kBadDevice;
    OSStatus status = AudioComponentInstanceNew(component, &device.unit);
    if (status) return status;
    AudioStreamBasicDescription f = format();
    AURenderCallbackStruct callback{render, nullptr};
    status = AudioUnitSetProperty(device.unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f);
    if (!status) status = AudioUnitSetProperty(device.unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, sizeof callback);
    if (!status) {
        // The guest sized its mixing to this; the host treats it as a request.
        UInt32 frames = device.frames;
        AudioUnitSetProperty(device.unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, sizeof frames);
        status = AudioUnitInitialize(device.unit);
    }
    if (!status) status = AudioOutputUnitStart(device.unit);
    if (status) {
        AudioComponentInstanceDispose(device.unit);
        device.unit = nullptr;
    }
    return status;
}

void stopUnit() {
    if (!device.unit) return;
    AudioOutputUnitStop(device.unit);
    AudioUnitUninitialize(device.unit);
    AudioComponentInstanceDispose(device.unit);
    device.unit = nullptr;
}

void logUnknown(uint32_t property) {
    static std::mutex lock;
    static std::set<uint32_t> seen;
    std::lock_guard guard(lock);
    if (seen.insert(property).second)
        log("audio hardware: no property '%c%c%c%c'", char(property >> 24), char(property >> 16), char(property >> 8), char(property));
}

// What the Mac's output goes to, kAudioDevicePropertyDataSource ('ssrc') of its default output device: 'ispk' for its speakers, 'hdpn' for headphones, which have a device to
// themselves on Apple silicon. 0 for a device with no source. Breakaway pauses iTunes as it changes.
uint32_t outputSource() {
    AudioObjectPropertyAddress address{kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectID output = 0;
    UInt32 size = sizeof output, source = 0;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &output) || !output) return 0;
    address = {kAudioDevicePropertyDataSource, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
    size = sizeof source;
    return AudioObjectGetPropertyData(output, &address, 0, nullptr, &size, &source) ? 0 : source;
}
struct SourceListener {
    uint32_t channel, isInput, proc, client;
};
std::vector<SourceListener> sourceListeners;  // main thread
// Each listener is called on the main thread when the source is another one: the default device changed, or its source did.
void watchOutputSource() {
    static bool watching = false;
    if (std::exchange(watching, true)) return;
    static uint32_t last = outputSource();
    static AudioObjectID watched = 0;
    static AudioObjectPropertyListenerBlock changed = nil;
    const AudioObjectPropertyAddress defaultOutput{kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    changed = [^(UInt32, const AudioObjectPropertyAddress *) {
        AudioObjectPropertyAddress address = defaultOutput;
        const AudioObjectPropertyAddress ofSource{kAudioDevicePropertyDataSource, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
        AudioObjectID output = 0;
        UInt32 size = sizeof output;
        AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &output);
        if (output != watched) {
            if (watched) AudioObjectRemovePropertyListenerBlock(watched, &ofSource, dispatch_get_main_queue(), changed);
            watched = output;
            if (watched) AudioObjectAddPropertyListenerBlock(watched, &ofSource, dispatch_get_main_queue(), changed);
        }
        const uint32_t now = outputSource();
        if (now == last) return;
        last = now;
        for (const SourceListener &l : std::vector<SourceListener>(sourceListeners))
            Runtime::threadCpu().call(l.proc, {kDevice, l.channel, l.isInput, uint32_t(kAudioDevicePropertyDataSource), l.client});
    } copy];
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &defaultOutput, dispatch_get_main_queue(), changed);
    changed(0, nullptr);
}

const CFStringRef kDeviceUID = CFSTR("Bridge32Output");
// kAudioHardwarePropertyDeviceForUID: an AudioValueTranslation { void *in, UInt32 size, void *out, UInt32 size } with the place of a CFStringRef and of an
// AudioDeviceID, which is kAudioDeviceUnknown for a UID of another device (iShowU HD).
bool deviceForUID(Call &c, GuestAddr translation) {
    const GuestAddr in = translation ? c.mem.read<uint32_t>(translation) : 0, out = translation ? c.mem.read<uint32_t>(translation + 8) : 0;
    if (!in || !out) return false;
    id uid = c.rt.bridge().toHost(c.mem.read<uint32_t>(in));
    c.mem.write<uint32_t>(out, [uid isKindOfClass:NSString.class] && [uid isEqual:(__bridge id)kDeviceUID] ? kDevice : uint32_t(kAudioDeviceUnknown));
    return true;
}

// The property's value in guest form, or empty if there's no such property.
bool deviceProperty(Call &c, bool isInput, uint32_t property, std::vector<uint8_t> &out) {
    // Each value is appended in the guest's byte order.
    if (property == kAudioDevicePropertyDataSource && !isInput) {
        const uint32_t source = GuestMemory::inGuestOrder(outputSource());
        if (!source) return false;
        out.insert(out.end(), reinterpret_cast<const uint8_t *>(&source), reinterpret_cast<const uint8_t *>(&source) + 4);
        return true;
    }
    auto put = [&](auto value) {
        auto guest = GuestMemory::inGuestOrder(value);
        out.insert(out.end(), reinterpret_cast<uint8_t *>(&guest), reinterpret_cast<uint8_t *>(&guest) + sizeof guest);
    };
    out.clear();
    auto scalar = [&](auto value) { put(value); };
    auto words = [&](std::initializer_list<uint32_t> values) {
        for (uint32_t value : values) put(value);
    };
    switch (property) {
    case kAudioDevicePropertyDeviceIsAlive:  // 'livn' (SDL_mixer's CoreAudio driver asks it, through AudioDeviceGetProperty)
        scalar(uint32_t(1));
        return true;
    case kAudioDevicePropertyDeviceNameCFString:
        scalar(c.rt.bridge().toGuest((__bridge id)CFSTR("Default Output")));
        return true;
    case kAudioDevicePropertyDeviceUID:
        scalar(c.rt.bridge().toGuest((__bridge id)kDeviceUID));
        return true;
    case kAudioDevicePropertyDeviceName: {  // the same name as a C string
        static const char name[] = "Default Output";
        out.insert(out.end(), name, name + sizeof name);
        return true;
    }
    case kAudioDevicePropertyDeviceManufacturer: {
        static const char maker[] = "Apple Inc.";
        out.insert(out.end(), maker, maker + sizeof maker);
        return true;
    }
    case kAudioDevicePropertyAvailableNominalSampleRates:  // 'nsr#': an AudioValueRange for each rate
        for (const double rate : {44100.0, 48000.0}) put(rate), put(rate);
        return true;
    case kAudioDevicePropertyChannelName: {  // 'chnm'
        if (isInput && !hasInput()) return false;
        static const char name[] = "Channel";
        out.insert(out.end(), name, name + sizeof name);
        return true;
    }
    case kAudioDevicePropertyNominalSampleRate:
        scalar(device.rate);
        return true;
    case kAudioDevicePropertyBufferFrameSize:
        scalar(device.frames);
        return true;
    case kAudioDevicePropertyBufferSize:  // in bytes of the output stream's frames
        scalar(device.frames * kFrameBytes);
        return true;
    case kAudioDevicePropertyBufferSizeRange:  // an AudioValueRange of doubles
        put(double(kMinFrames * kFrameBytes));
        put(double(kMaxFrames * kFrameBytes));
        return true;
    case kAudioDevicePropertyBufferFrameSizeRange:  // the same, in frames
        put(double(kMinFrames));
        put(double(kMaxFrames));
        return true;
    case kAudioDevicePropertyPreferredChannelsForStereo:  // left and right are the device's first two
        if (isInput && !hasInput()) return false;
        words({1, 2});
        return true;
    case kAudioDevicePropertyLatency:
        scalar(uint32_t(0));
        return true;
    case kAudioDevicePropertyStreamFormat:
        if (isInput && !hasInput()) return false;
        {
            // The 40 bytes of the struct, field by field in the guest's byte order (see writeFormat).
            AudioStreamBasicDescription d = guestFormat();
            put(d.mSampleRate);
            for (uint32_t field : {d.mFormatID, d.mFormatFlags, d.mBytesPerPacket, d.mFramesPerPacket, d.mBytesPerFrame,
                                   d.mChannelsPerFrame, d.mBitsPerChannel, d.mReserved})
                put(field);
        }
        return true;
    case kAudioDevicePropertyStreamConfiguration: {
        if (isInput && !hasInput())
            words({0});
        else
            words({1, kChannels, device.frames * kFrameBytes, 0});
        return true;
    }
    case kAudioDevicePropertyStreams:  // 'stm#': one output stream, no input (RtAudio's probe asks it)
        if (!isInput || hasInput()) words({isInput ? kInputStream : kStream});
        return true;
    case kAudioDevicePropertyStreamFormats:  // 'sfm#': "an array of AudioStreamBasicDescriptions", the one format
    case kAudioStreamPropertyPhysicalFormats:  // 'pft#', the stream's own list (FMOD 3 asks 'sfm#': Plasma Pong)
        return deviceProperty(c, isInput, kAudioDevicePropertyStreamFormat, out);
    case kAudioStreamPropertyPhysicalFormat:  // a stream's formats, physical and virtual ('sfmt', the device's), alike
        return deviceProperty(c, isInput, kAudioDevicePropertyStreamFormat, out);
    case kAudioStreamPropertyStartingChannel:
        if (isInput && !hasInput()) return false;
        scalar(uint32_t(1));
        return true;
    case kAudioStreamPropertyDirection:  // 0 for output
        scalar(uint32_t(isInput ? 1 : 0));
        return true;
    case kAudioDevicePropertyPreferredChannelLayout: {
        if (isInput && !hasInput()) return false;
        words({kAudioChannelLayoutTag_Stereo, 0, 0});
        return true;
    }
    }
    return false;
}
}  // namespace

// --- the system object ---------------------------------------------------------------

B32_THUNK(_AudioGetCurrentHostTime) { c.ret64(b32::guestNow()); }
// UInt64 AudioConvertHostTimeToNanos(UInt64), AudioConvertNanosToHostTime(UInt64): in the guest's clock (GuestClock.h).
B32_THUNK(_AudioConvertHostTimeToNanos) { c.ret64(b32::nanosFromGuestTime(c.args.u64())); }
B32_THUNK(_AudioConvertNanosToHostTime) { c.ret64(b32::guestTimeFromNanos(c.args.u64())); }
// OSStatus AudioHardwareUnload(void): the host's HAL stays loaded for the process.
B32_THUNK(_AudioHardwareUnload) { c.ret(0); }
B32_THUNK(_AudioGetHostClockFrequency) { c.retF64(1e9 * b32::guestTimebase().denom / b32::guestTimebase().numer); }

// OSStatus AudioHardwareGetPropertyInfo(id, UInt32 *size, Boolean *writable)
B32_THUNK(_AudioHardwareGetPropertyInfo) {
    uint32_t property = c.args.u32();
    GuestAddr size = c.args.ptr(), writable = c.args.ptr();
    if (property != kAudioHardwarePropertyDevices && property != kAudioHardwarePropertyDefaultOutputDevice &&
        property != kAudioHardwarePropertyDefaultInputDevice && property != kAudioHardwarePropertyDeviceForUID) {
        logUnknown(property);
        c.ret(uint32_t(kUnknownProperty));
        return;
    }
    if (size) c.mem.write<uint32_t>(size, property == kAudioHardwarePropertyDeviceForUID ? 16 : 4);
    if (writable) c.mem.write<uint8_t>(writable, 0);
    c.ret(0);
}
// OSStatus AudioHardwareGetProperty(id, UInt32 *ioSize, void *out)
B32_THUNK(_AudioHardwareGetProperty) {
    uint32_t property = c.args.u32();
    GuestAddr size = c.args.ptr(), out = c.args.ptr();
    uint32_t value;
    if (property == kAudioHardwarePropertyDeviceForUID) return c.ret(deviceForUID(c, out) ? 0 : uint32_t(kUnknownProperty));
    switch (property) {
    case kAudioHardwarePropertyDevices:
    case kAudioHardwarePropertyDefaultOutputDevice: value = kDevice; break;
    case kAudioHardwarePropertyDefaultInputDevice: value = hasInput() ? kDevice : uint32_t(kAudioDeviceUnknown); break;
    case kAudioHardwarePropertyRunLoop: value = c.rt.bridge().toGuest((id)CFRunLoopGetMain()); break;
    default:
        logUnknown(property);
        c.ret(uint32_t(kUnknownProperty));
        return;
    }
    c.mem.write<uint32_t>(out, value);
    c.mem.write<uint32_t>(size, 4);
    c.ret(0);
}
// OSStatus AudioHardwareSetProperty(AudioHardwarePropertyID, UInt32 size, const void *data): the system's settings
// are the host's own and stay as they are; a setting this process may make is taken (hog mode allowed, 'hogr', and
// the HAL's run loop, 'rnlp': BlitzMax's FreeAudio sets both at start, Invaders Corruption), anything else refused.
B32_THUNK(_AudioHardwareSetProperty) {
    uint32_t property = c.args.u32();
    c.args.u32();
    c.args.ptr();
    if (property == 'hogr' || property == 'rnlp') return c.ret(0);
    logUnknown(property);
    c.ret(uint32_t(kUnknownProperty));
}
// --- AudioObject properties (10.5 and later), for the system object and the device --------------
// OSStatus AudioObjectGetPropertyData(AudioObjectID, const AudioObjectPropertyAddress *, UInt32 qualifierSize,
//     const void *qualifier, UInt32 *ioDataSize, void *outData); the address is {selector, scope, element}.
namespace {
bool objectProperty(Call &c, uint32_t object, GuestAddr address, std::vector<uint8_t> &value) {
    uint32_t selector = c.mem.read<uint32_t>(address), scope = c.mem.read<uint32_t>(address + 4);
    auto word = [&](uint32_t v) {
        auto guest = GuestMemory::inGuestOrder(v);
        value.assign(reinterpret_cast<uint8_t *>(&guest), reinterpret_cast<uint8_t *>(&guest) + 4);
    };
    if (object == kAudioObjectSystemObject) {
        switch (selector) {
        case kAudioHardwarePropertyDevices:
        case kAudioHardwarePropertyDefaultOutputDevice:
        case kAudioHardwarePropertyDefaultSystemOutputDevice: word(kDevice); return true;
        case kAudioHardwarePropertyDefaultInputDevice: word(hasInput() ? kDevice : uint32_t(kAudioDeviceUnknown)); return true;
        case kAudioHardwarePropertyDeviceForUID: value.resize(16); return true;
        // The HAL's run loop, where it sends its notices: the main thread's (StepMania made no sound without an answer).
        case kAudioHardwarePropertyRunLoop: word(c.rt.bridge().toGuest((id)CFRunLoopGetMain())); return true;
        }
        logUnknown(selector);
        return false;
    }
    if (object != kDevice) return false;
    switch (selector) {
    case kAudioDevicePropertyDeviceIsAlive: word(1); return true;
    case kAudioDevicePropertyHogMode: word(uint32_t(-1)); return true;  // no process has it
    case kAudioDevicePropertyDeviceIsRunning: word(device.running); return true;
    case kAudioObjectPropertyName: word(c.rt.bridge().toGuest(@"Bridge32 output")); return true;
    case kAudioDevicePropertyDeviceName: {
        const char name[] = "Bridge32 output";
        value.assign(name, name + sizeof name);
        return true;
    }
    }
    if (deviceProperty(c, scope == kAudioObjectPropertyScopeInput, selector, value)) return true;
    logUnknown(selector);
    return false;
}
}  // namespace
B32_THUNK(_AudioObjectGetPropertyData) {
    uint32_t object = c.args.u32();
    GuestAddr address = c.args.ptr();
    c.args.u32(), c.args.ptr();
    GuestAddr size = c.args.ptr(), out = c.args.ptr();
    std::vector<uint8_t> value;
    if (address && object == kAudioObjectSystemObject && c.mem.read<uint32_t>(address) == kAudioHardwarePropertyDeviceForUID)
        return c.ret(deviceForUID(c, out) ? 0 : uint32_t(kUnknownProperty));
    std::lock_guard guard(device.lock);
    if (!address || !objectProperty(c, object, address, value)) {
        c.ret(uint32_t(object == kAudioObjectSystemObject || object == kDevice ? kUnknownProperty : kBadDevice));
        return;
    }
    uint32_t n = std::min(c.mem.read<uint32_t>(size), uint32_t(value.size()));
    if (out) c.mem.copyIn(out, value.data(), n);
    c.mem.write<uint32_t>(size, n);
    c.ret(0);
}
// OSStatus AudioObjectGetPropertyDataSize(AudioObjectID, address, qualifierSize, qualifier, UInt32 *outDataSize)
B32_THUNK(_AudioObjectGetPropertyDataSize) {
    uint32_t object = c.args.u32();
    GuestAddr address = c.args.ptr();
    c.args.u32(), c.args.ptr();
    GuestAddr size = c.args.ptr();
    std::vector<uint8_t> value;
    std::lock_guard guard(device.lock);
    if (!address || !objectProperty(c, object, address, value)) {
        c.ret(uint32_t(object == kAudioObjectSystemObject || object == kDevice ? kUnknownProperty : kBadDevice));
        return;
    }
    if (size) c.mem.write<uint32_t>(size, uint32_t(value.size()));
    c.ret(0);
}
// Boolean AudioObjectHasProperty(AudioObjectID, const AudioObjectPropertyAddress *)
B32_THUNK(_AudioObjectHasProperty) {
    uint32_t object = c.args.u32();
    GuestAddr address = c.args.ptr();
    std::vector<uint8_t> value;
    std::lock_guard guard(device.lock);
    c.ret(address && objectProperty(c, object, address, value));
}

// OSStatus AudioObjectIsPropertySettable(AudioObjectID, const AudioObjectPropertyAddress *, Boolean *): no, for a property
// it has (Soundboard).
B32_THUNK(_AudioObjectIsPropertySettable) {
    uint32_t object = c.args.u32();
    GuestAddr address = c.args.ptr(), out = c.args.ptr();
    std::vector<uint8_t> value;
    std::lock_guard guard(device.lock);
    if (out) c.mem.write<uint8_t>(out, 0);
    c.ret(address && objectProperty(c, object, address, value) ? 0 : uint32_t(kAudioHardwareUnknownPropertyError));
}

// One device that never changes but for what its output goes to, so there is nothing else to tell a listener.
B32_THUNK(_AudioHardwareAddPropertyListener) { c.ret(0); }
B32_THUNK(_AudioHardwareRemovePropertyListener) { c.ret(0); }
// OSStatus AudioDeviceAddPropertyListener(device, channel, Boolean isInput, property, proc, void *client), and Remove without the client.
B32_THUNK(_AudioDeviceAddPropertyListener) {
    c.args.u32();
    const uint32_t channel = c.args.u32(), isInput = c.args.u32() & 0xff, property = c.args.u32(), proc = c.args.u32(), client = c.args.u32();
    c.ret(0);
    if (property != kAudioDevicePropertyDataSource || isInput || !proc) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        sourceListeners.push_back({channel, isInput, proc, client});
        watchOutputSource();
    });
}
B32_THUNK(_AudioDeviceRemovePropertyListener) {
    for (int i = 0; i < 4; i++) c.args.u32();
    const uint32_t proc = c.args.u32();
    c.ret(0);
    dispatch_async(dispatch_get_main_queue(), ^{ std::erase_if(sourceListeners, [&](const SourceListener &l) { return l.proc == proc; }); });
}

// --- the device ----------------------------------------------------------------------

// OSStatus AudioDeviceGetPropertyInfo(device, channel, isInput, id, UInt32 *size, Boolean *writable)
B32_THUNK(_AudioDeviceGetPropertyInfo) {
    uint32_t id = c.args.u32();
    c.args.u32();
    bool isInput = c.args.u32() & 0xff;
    uint32_t property = c.args.u32();
    GuestAddr size = c.args.ptr(), writable = c.args.ptr();
    std::vector<uint8_t> value;
    if (id != kDevice) {
        c.ret(uint32_t(kBadDevice));
        return;
    }
    std::lock_guard guard(device.lock);
    if (!deviceProperty(c, isInput, property, value)) {
        logUnknown(property);
        c.ret(uint32_t(kUnknownProperty));
        return;
    }
    if (size) c.mem.write<uint32_t>(size, uint32_t(value.size()));
    if (writable)
        c.mem.write<uint8_t>(writable, property == kAudioDevicePropertyBufferFrameSize || property == kAudioDevicePropertyBufferSize ||
                                           property == kAudioDevicePropertyNominalSampleRate);
    c.ret(0);
}
// OSStatus AudioDeviceGetProperty(device, channel, isInput, id, UInt32 *ioSize, void *out)
B32_THUNK(_AudioDeviceGetProperty) {
    uint32_t id = c.args.u32();
    c.args.u32();
    bool isInput = c.args.u32() & 0xff;
    uint32_t property = c.args.u32();
    GuestAddr size = c.args.ptr(), out = c.args.ptr();
    std::vector<uint8_t> value;
    if (id != kDevice) {
        c.ret(uint32_t(kBadDevice));
        return;
    }
    std::lock_guard guard(device.lock);
    if (!deviceProperty(c, isInput, property, value)) {
        logUnknown(property);
        c.ret(uint32_t(kUnknownProperty));
        return;
    }
    uint32_t n = std::min(c.mem.read<uint32_t>(size), uint32_t(value.size()));
    if (out) c.mem.copyIn(out, value.data(), n);
    c.mem.write<uint32_t>(size, n);
    c.ret(0);
}
// OSStatus AudioStreamGetPropertyInfo(stream, channel, id, UInt32 *size, Boolean *writable), AudioStreamGetProperty(
// stream, channel, id, UInt32 *ioSize, void *out), AudioStreamSetProperty(stream, when, channel, id, size, data): the
// output stream's properties are the device's output ones.
B32_THUNK(_AudioStreamGetPropertyInfo) {
    uint32_t id = c.args.u32();
    c.args.u32();
    uint32_t property = c.args.u32();
    GuestAddr size = c.args.ptr(), writable = c.args.ptr();
    std::vector<uint8_t> value;
    if (id != kStream && id != kInputStream) return c.ret(uint32_t(kBadDevice));
    std::lock_guard guard(device.lock);
    if (!deviceProperty(c, id == kInputStream, property, value)) {
        logUnknown(property);
        return c.ret(uint32_t(kUnknownProperty));
    }
    if (size) c.mem.write<uint32_t>(size, uint32_t(value.size()));
    if (writable) c.mem.write<uint8_t>(writable, 0);
    c.ret(0);
}
B32_THUNK(_AudioStreamGetProperty) {
    uint32_t id = c.args.u32();
    c.args.u32();
    uint32_t property = c.args.u32();
    GuestAddr size = c.args.ptr(), out = c.args.ptr();
    std::vector<uint8_t> value;
    if (id != kStream && id != kInputStream) return c.ret(uint32_t(kBadDevice));
    std::lock_guard guard(device.lock);
    if (!deviceProperty(c, id == kInputStream, property, value)) {
        logUnknown(property);
        return c.ret(uint32_t(kUnknownProperty));
    }
    uint32_t n = std::min(c.mem.read<uint32_t>(size), uint32_t(value.size()));
    if (out) c.mem.copyIn(out, value.data(), n);
    c.mem.write<uint32_t>(size, n);
    c.ret(0);
}
// Setting a stream's format: the rate is taken, as for the device; the samples stay 32-bit float stereo.
B32_THUNK(_AudioStreamSetProperty) {
    uint32_t id = c.args.u32();
    c.args.ptr();
    c.args.u32();
    uint32_t property = c.args.u32();
    c.args.u32();
    GuestAddr data = c.args.ptr();
    if (id != kStream && id != kInputStream) return c.ret(uint32_t(kBadDevice));
    std::lock_guard guard(device.lock);
    if (property == kAudioDevicePropertyStreamFormat || property == kAudioStreamPropertyPhysicalFormat) {
        device.rate = c.mem.read<Float64>(data);
        return c.ret(0);
    }
    logUnknown(property);
    c.ret(uint32_t(kUnknownProperty));
}
// OSStatus AudioDeviceSetProperty(device, when, channel, isInput, id, size, const void *data)
namespace {
void setDeviceProperty(Call &c, uint32_t property, GuestAddr data);
}  // namespace
B32_THUNK(_AudioDeviceSetProperty) {
    uint32_t id = c.args.u32();
    c.args.ptr();
    c.args.u32();
    c.args.u32();
    uint32_t property = c.args.u32();
    c.args.u32();
    GuestAddr data = c.args.ptr();
    if (id != kDevice) {
        c.ret(uint32_t(kBadDevice));
        return;
    }
    setDeviceProperty(c, property, data);
}
namespace {
void setDeviceProperty(Call &c, uint32_t property, GuestAddr data) {
    std::lock_guard guard(device.lock);
    switch (property) {
    case kAudioDevicePropertyNominalSampleRate: device.rate = c.mem.read<Float64>(data); break;
    case kAudioDevicePropertyBufferFrameSize:
        device.frames = std::clamp(c.mem.read<uint32_t>(data), kMinFrames, kMaxFrames);
        b32::audio::setDeviceFrames(device.frames);
        break;
    case kAudioDevicePropertyBufferSize:
        device.frames = std::clamp(c.mem.read<uint32_t>(data) / kFrameBytes, kMinFrames, kMaxFrames);
        b32::audio::setDeviceFrames(device.frames);
        break;
    case kAudioDevicePropertyStreamFormat: device.rate = c.mem.read<Float64>(data); break;
    default:
        logUnknown(property);
        c.ret(uint32_t(kUnknownProperty));
        return;
    }
    c.ret(0);
}
}  // namespace
// OSStatus AudioObjectSetPropertyData(AudioObjectID, const AudioObjectPropertyAddress *, UInt32 qualifierSize,
// const void *qualifier, UInt32 dataSize, const void *data): the system object's as AudioHardwareSetProperty, the
// device's as AudioDeviceSetProperty (SDL 1.2.14 and later set the device's buffer size so: Rainbow Space Donkey
// Escape, A Song In The Void, Wall Jump Time Sphincter Box Set).
B32_THUNK(_AudioObjectSetPropertyData) {
    uint32_t object = c.args.u32();
    GuestAddr address = c.args.ptr();
    c.args.u32(), c.args.ptr(), c.args.u32();
    GuestAddr data = c.args.ptr();
    uint32_t selector = address ? c.mem.read<uint32_t>(address) : 0;
    if (object == kAudioObjectSystemObject) {
        if (selector == 'hogr' || selector == 'rnlp') return c.ret(0);
        logUnknown(selector);
        return c.ret(uint32_t(kUnknownProperty));
    }
    if (object != kDevice) return c.ret(uint32_t(kBadDevice));
    setDeviceProperty(c, selector, data);
}
// OSStatus AudioObjectAddPropertyListener(AudioObjectID, address, listener, client) and Remove: the one device never
// changes (above).
B32_THUNK(_AudioObjectAddPropertyListener) { c.ret(0); }
B32_THUNK(_AudioObjectRemovePropertyListener) { c.ret(0); }
// The same with a dispatch queue and a block in place of the procedure and its data (10.7, iShowU HD).
B32_THUNK(_AudioObjectAddPropertyListenerBlock) { c.ret(0); }
B32_THUNK(_AudioObjectRemovePropertyListenerBlock) { c.ret(0); }

// OSStatus AudioDeviceAddIOProc(device, proc, client)
B32_THUNK(_AudioDeviceAddIOProc) {
    c.args.u32();
    std::lock_guard guard(device.lock);
    device.proc = c.args.ptr();
    device.client = c.args.ptr();
    c.ret(0);
}
B32_THUNK(_AudioDeviceRemoveIOProc) {
    std::lock_guard guard(device.lock);
    stopUnit();
    device.running = false;
    device.proc = 0;
    c.ret(0);
}
// OSStatus AudioDeviceCreateIOProcID(device, proc, client, AudioDeviceIOProcID *out) (10.5): AddIOProc's later form;
// an AudioDeviceIOProcID is the AudioDeviceIOProc itself (AudioHardware.h, typedef AudioDeviceIOProc
// AudioDeviceIOProcID), which AudioDeviceStart and Stop then take.
B32_THUNK(_AudioDeviceCreateIOProcID) {
    c.args.u32();
    std::lock_guard guard(device.lock);
    device.proc = c.args.ptr();
    device.client = c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, device.proc);
    c.ret(0);
}
// OSStatus AudioDeviceDestroyIOProcID(device, AudioDeviceIOProcID)
B32_THUNK(_AudioDeviceDestroyIOProcID) {
    std::lock_guard guard(device.lock);
    stopUnit();
    device.running = false;
    device.proc = 0;
    c.ret(0);
}
B32_THUNK(_AudioDeviceStart) {
    std::lock_guard guard(device.lock);
    OSStatus status = noErr;
    if (!device.running && device.proc) {
        device.callsFrom = UINT64_MAX;
        status = startUnit();
        device.running = status == noErr;
        if (device.running) device.callsFrom = AudioGetCurrentHostTime() + AudioConvertNanosToHostTime(50'000'000);
    }
    c.ret(uint32_t(status));
}
B32_THUNK(_AudioDeviceStop) {
    std::lock_guard guard(device.lock);
    stopUnit();
    device.running = false;
    c.ret(0);
}
// OSStatus AudioDeviceGetCurrentTime(device, AudioTimeStamp *out)
B32_THUNK(_AudioDeviceGetCurrentTime) {
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!device.running) {
        c.ret(uint32_t(kNotRunning));
        return;
    }
    AudioTimeStamp stamp{};
    stamp.mSampleTime = Float64(device.sampleTime.load());
    stamp.mHostTime = AudioGetCurrentHostTime();
    stamp.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
    writeTimeStamp(c.mem, out, stamp);
    c.ret(0);
}
