// AudioQueue output and AudioFile on the host's AudioToolbox.
//
// Queues and files are guest handles. Queue buffers are the tricky part: the
// guest reads and writes AudioQueueBuffer fields directly, so every host
// buffer has a guest mirror in the 32-bit layout
//   { mAudioDataBytesCapacity, mAudioData, mAudioDataByteSize, mUserData,
//     mPacketDescriptionCapacity, mPacketDescriptions, mPacketDescriptionCount }
// with its data in guest memory, copied to the host buffer on enqueue.
// AudioStreamBasicDescription, AudioTimeStamp and AudioStreamPacketDescription
// have the same layout in both ABIs; for the big-endian (PowerPC) guest their
// values are read and written field by field (guestaudio.h).

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/thunks/CTable.h"
#include "core/arch/Arch.h"
#include "core/audio/guestaudio.h"

#include <AudioToolbox/AudioToolbox.h>

#include <cstddef>
#include <mutex>
#include <vector>
#include <unordered_map>

using namespace b32;
namespace ga = b32::audio;

namespace {

struct Queue {
    AudioQueueRef host;
    uint32_t handle;
    GuestAddr callback;
    GuestAddr userData;
    std::unordered_map<AudioQueueBufferRef, GuestAddr> mirrors;  // host buffer -> guest mirror
    std::unordered_map<GuestAddr, AudioQueueBufferRef> buffers;  // guest mirror -> host buffer
};

std::mutex lock;
std::unordered_map<uint32_t, Queue *> queues;

Queue *queueFor(uint32_t handle) {
    if (!handle) return nullptr;
    std::lock_guard guard(lock);
    auto it = queues.find(handle);
    if (it == queues.end()) fatal("bad AudioQueue handle %u", handle);
    return it->second;
}
// The host's calls answer a null queue with paramErr (checked on macOS 27); Jack of All Tribes makes one of them.
constexpr uint32_t kNoQueue = uint32_t(-50);

GuestMemory &guestMemory() { return objc::Bridge::shared()->runtime().mem(); }
GuestHeap &guestHeap() { return objc::Bridge::shared()->runtime().heap(); }

// The host finished playing a buffer: hand its mirror back to the guest.
void outputCallback(void *data, AudioQueueRef, AudioQueueBufferRef buffer) {
    auto *q = static_cast<Queue *>(data);
    GuestAddr mirror;
    {
        std::lock_guard guard(lock);
        mirror = q->mirrors.at(buffer);
    }
    Runtime::threadCpu().call(q->callback, {q->userData, q->handle, mirror});
}

struct PropertyListener {
    GuestAddr proc;
    GuestAddr userData;
    uint32_t queue;
};

void propertyCallback(void *data, AudioQueueRef, AudioQueuePropertyID property) {
    auto *l = static_cast<PropertyListener *>(data);
    Runtime::threadCpu().call(l->proc, {l->userData, l->queue, property});
}

}  // namespace

// OSStatus AudioQueueNewOutput(const AudioStreamBasicDescription *, AudioQueueOutputCallback,
//     void *userData, CFRunLoopRef, CFStringRef runLoopMode, UInt32 flags, AudioQueueRef *out)
B32_THUNK(_AudioQueueNewOutput) {
    AudioStreamBasicDescription format = ga::readStreamFormat(c.mem, c.args.ptr());
    auto *q = new Queue{};
    q->callback = c.args.ptr();
    q->userData = c.args.ptr();
    CFRunLoopRef runLoop = (CFRunLoopRef)c.rt.bridge().toHost(c.args.ptr());
    CFStringRef mode = (CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    UInt32 flags = c.args.u32();
    GuestAddr out = c.args.ptr();
    OSStatus status = AudioQueueNewOutput(&format, outputCallback, q, runLoop, mode, flags, &q->host);
    if (status != noErr) {
        delete q;
        c.ret(uint32_t(status));
        return;
    }
    q->handle = hostHandle(q->host);
    {
        std::lock_guard guard(lock);
        queues[q->handle] = q;
    }
    c.mem.write<uint32_t>(out, q->handle);
    c.ret(0);
}

// OSStatus AudioQueueAllocateBuffer(AudioQueueRef, UInt32 size, AudioQueueBufferRef *out)
// OSStatus AudioQueueAllocateBufferWithPacketDescriptions(AudioQueueRef, UInt32 size,
//     UInt32 numberPacketDescriptions, AudioQueueBufferRef *): the guest mirror gets an array
// of 16-byte AudioStreamPacketDescriptions of its own.
B32_THUNK(_AudioQueueAllocateBufferWithPacketDescriptions) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    uint32_t size = c.args.u32();
    uint32_t descriptionCount = c.args.u32();
    GuestAddr out = c.args.ptr();
    AudioQueueBufferRef buffer = nullptr;
    OSStatus status = AudioQueueAllocateBufferWithPacketDescriptions(q->host, size, descriptionCount, &buffer);
    if (status != noErr) {
        c.ret(uint32_t(status));
        return;
    }
    GuestAddr mirror = c.heap.calloc(1, 28);
    c.mem.write<uint32_t>(mirror, size);
    c.mem.write<uint32_t>(mirror + 4, c.heap.calloc(1, size));
    c.mem.write<uint32_t>(mirror + 16, descriptionCount);
    c.mem.write<uint32_t>(mirror + 20, c.heap.calloc(std::max(descriptionCount, 1u), 16));
    {
        std::lock_guard guard(lock);
        q->mirrors[buffer] = mirror;
        q->buffers[mirror] = buffer;
    }
    c.mem.write<uint32_t>(out, mirror);
    c.ret(0);
}

B32_THUNK(_AudioQueueAllocateBuffer) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    uint32_t size = c.args.u32();
    GuestAddr out = c.args.ptr();
    AudioQueueBufferRef buffer = nullptr;
    OSStatus status = AudioQueueAllocateBuffer(q->host, size, &buffer);
    if (status != noErr) {
        c.ret(uint32_t(status));
        return;
    }
    GuestAddr mirror = c.heap.calloc(1, 28);
    c.mem.write<uint32_t>(mirror, size);
    c.mem.write<uint32_t>(mirror + 4, c.heap.calloc(1, size));
    {
        std::lock_guard guard(lock);
        q->mirrors[buffer] = mirror;
        q->buffers[mirror] = buffer;
    }
    c.mem.write<uint32_t>(out, mirror);
    c.ret(0);
}

// OSStatus AudioQueueEnqueueBuffer(AudioQueueRef, AudioQueueBufferRef, UInt32 numPacketDescs,
//                                  const AudioStreamPacketDescription *)
namespace {
// Copies a guest buffer's audio (and its packet descriptions, when the caller
// passes none and the buffer has its own) into the host buffer; returns the
// descriptions to enqueue with.
// HOLD keeps the caller's descriptions in the host's order while the buffer is enqueued.
AudioStreamPacketDescription *prepareBuffer(Call &c, AudioQueueBufferRef buffer, GuestAddr mirror,
                                            uint32_t &descriptionCount, GuestAddr descriptions,
                                            std::vector<AudioStreamPacketDescription> &hold) {
    uint32_t bytes = std::min(c.mem.read<uint32_t>(mirror + 8), buffer->mAudioDataBytesCapacity);
    std::memcpy(buffer->mAudioData, c.mem.ptr<void>(c.mem.read<uint32_t>(mirror + 4)), bytes);
    buffer->mAudioDataByteSize = bytes;
    buffer->mUserData = nullptr;
    if (descriptions) {
        hold = ga::readPacketDescriptions(c.mem, descriptions, descriptionCount);
        return hold.data();
    }
    uint32_t own = c.mem.read<uint32_t>(mirror + 24);
    GuestAddr ownDescriptions = c.mem.read<uint32_t>(mirror + 20);
    if (own && ownDescriptions && buffer->mPacketDescriptions) {
        own = std::min(own, buffer->mPacketDescriptionCapacity);
        auto read = ga::readPacketDescriptions(c.mem, ownDescriptions, own);
        std::copy(read.begin(), read.end(), buffer->mPacketDescriptions);
        buffer->mPacketDescriptionCount = own;
    }
    descriptionCount = 0;
    return nullptr;
}
}  // namespace

B32_THUNK(_AudioQueueEnqueueBuffer) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    GuestAddr mirror = c.args.ptr();
    uint32_t descriptionCount = c.args.u32();
    GuestAddr descriptions = c.args.ptr();
    AudioQueueBufferRef buffer;
    {
        std::lock_guard guard(lock);
        buffer = q->buffers.at(mirror);
    }
    std::vector<AudioStreamPacketDescription> hold;
    auto *packets = prepareBuffer(c, buffer, mirror, descriptionCount, descriptions, hold);
    c.ret(uint32_t(AudioQueueEnqueueBuffer(q->host, buffer, descriptionCount, packets)));
}

// OSStatus AudioQueueEnqueueBufferWithParameters(AudioQueueRef, AudioQueueBufferRef, UInt32 numPacketDescs,
//     const AudioStreamPacketDescription *, UInt32 trimFramesAtStart, UInt32 trimFramesAtEnd,
//     UInt32 numParamValues, const AudioQueueParameterEvent *, const AudioTimeStamp *startTime,
//     AudioTimeStamp *outActualStartTime)
// Parameter events ({ id, Float32 value }) and timestamps have the same layout in both.
B32_THUNK(_AudioQueueEnqueueBufferWithParameters) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    GuestAddr mirror = c.args.ptr();
    uint32_t descriptionCount = c.args.u32();
    GuestAddr descriptions = c.args.ptr();
    uint32_t trimStart = c.args.u32(), trimEnd = c.args.u32(), paramCount = c.args.u32();
    GuestAddr params = c.args.ptr(), start = c.args.ptr(), actual = c.args.ptr();
    AudioQueueBufferRef buffer;
    {
        std::lock_guard guard(lock);
        buffer = q->buffers.at(mirror);
    }
    std::vector<AudioStreamPacketDescription> hold;
    auto *packets = prepareBuffer(c, buffer, mirror, descriptionCount, descriptions, hold);
    std::vector<AudioQueueParameterEvent> events(paramCount);
    for (uint32_t i = 0; i < paramCount; i++) events[i] = {c.mem.read<uint32_t>(params + i * 8), c.mem.read<float>(params + i * 8 + 4)};
    AudioTimeStamp startTime = start ? ga::readTimeStamp(c.mem, start) : AudioTimeStamp{}, actualTime = {};
    OSStatus status = AudioQueueEnqueueBufferWithParameters(q->host, buffer, descriptionCount, packets, trimStart, trimEnd,
                                                            paramCount, params ? events.data() : nullptr,
                                                            start ? &startTime : nullptr, actual ? &actualTime : nullptr);
    if (actual && status == noErr) ga::writeTimeStamp(c.mem, actual, actualTime);
    c.ret(uint32_t(status));
}

B32_THUNK(_AudioQueueFreeBuffer) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    GuestAddr mirror = c.args.ptr();
    AudioQueueBufferRef buffer;
    {
        std::lock_guard guard(lock);
        buffer = q->buffers.at(mirror);
        q->buffers.erase(mirror);
        q->mirrors.erase(buffer);
    }
    c.heap.free(c.mem.read<uint32_t>(mirror + 4));
    c.heap.free(mirror);
    c.ret(uint32_t(AudioQueueFreeBuffer(q->host, buffer)));
}

B32_THUNK(_AudioQueueDispose) {
    uint32_t handle = c.args.u32();
    Boolean immediate = Boolean(c.args.u32());
    Queue *q = queueFor(handle);
    if (!q) return c.ret(kNoQueue);
    OSStatus status = AudioQueueDispose(q->host, immediate);
    std::lock_guard guard(lock);
    for (auto &[mirror, buffer] : q->buffers) {
        guestHeap().free(guestMemory().read<uint32_t>(mirror + 4));
        guestHeap().free(mirror);
    }
    forgetHostHandle(q->host);
    queues.erase(handle);
    delete q;
    c.ret(uint32_t(status));
}

// OSStatus AudioQueueStart(AudioQueueRef, const AudioTimeStamp *)
B32_THUNK(_AudioQueueStart) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    GuestAddr time = c.args.ptr();
    AudioTimeStamp start = time ? ga::readTimeStamp(c.mem, time) : AudioTimeStamp{};
    c.ret(uint32_t(AudioQueueStart(q->host, time ? &start : nullptr)));
}

B32_THUNK(_AudioQueueStop) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    c.ret(uint32_t(AudioQueueStop(q->host, Boolean(c.args.u32()))));
}
B32_THUNK(_AudioQueuePause) {
    Queue *q = queueFor(c.args.u32());
    c.ret(q ? uint32_t(AudioQueuePause(q->host)) : kNoQueue);
}
B32_THUNK(_AudioQueueReset) {
    Queue *q = queueFor(c.args.u32());
    c.ret(q ? uint32_t(AudioQueueReset(q->host)) : kNoQueue);
}
B32_THUNK(_AudioQueueFlush) {
    Queue *q = queueFor(c.args.u32());
    c.ret(q ? uint32_t(AudioQueueFlush(q->host)) : kNoQueue);
}

// OSStatus AudioQueuePrime(AudioQueueRef, UInt32 framesToPrepare, UInt32 *outFramesPrepared)
B32_THUNK(_AudioQueuePrime) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    UInt32 frames = c.args.u32();
    GuestAddr out = c.args.ptr();
    UInt32 prepared = 0;
    OSStatus status = AudioQueuePrime(q->host, frames, out ? &prepared : nullptr);
    if (out) c.mem.write<uint32_t>(out, prepared);
    c.ret(uint32_t(status));
}

// OSStatus AudioQueueSetParameter(AudioQueueRef, AudioQueueParameterID, AudioQueueParameterValue)
B32_THUNK(_AudioQueueSetParameter) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    AudioQueueParameterID parameter = c.args.u32();
    c.ret(uint32_t(AudioQueueSetParameter(q->host, parameter, c.args.f32())));
}

B32_THUNK(_AudioQueueGetParameter) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    AudioQueueParameterID parameter = c.args.u32();
    GuestAddr out = c.args.ptr();
    AudioQueueParameterValue value = 0;
    OSStatus status = AudioQueueGetParameter(q->host, parameter, &value);
    if (out) c.mem.write<float>(out, value);
    c.ret(uint32_t(status));
}

// Queue properties are plain values (UInt32s, an ASBD, magic cookie bytes).
B32_THUNK(_AudioQueueSetProperty) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    AudioQueuePropertyID property = c.args.u32();
    GuestAddr data = c.args.ptr();
    UInt32 size = c.args.u32();
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, data ? size : 0, ga::queuePropertyLayout(property));
    c.ret(uint32_t(AudioQueueSetProperty(q->host, property, data ? value.data() : nullptr, size)));
}

B32_THUNK(_AudioQueueGetProperty) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    AudioQueuePropertyID property = c.args.u32();
    GuestAddr data = c.args.ptr();
    GuestAddr size = c.args.ptr();
    UInt32 hostSize = size ? c.mem.read<uint32_t>(size) : 0;
    ga::Layout layout = ga::queuePropertyLayout(property);
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, data ? hostSize : 0, layout);
    OSStatus status = AudioQueueGetProperty(q->host, property, data ? value.data() : nullptr, &hostSize);
    if (data && status == noErr) ga::copyOut(c.mem, data, value, std::min<UInt32>(hostSize, UInt32(value.size())), layout);
    if (size) c.mem.write<uint32_t>(size, hostSize);
    c.ret(uint32_t(status));
}

// OSStatus AudioQueueGetCurrentTime(AudioQueueRef, AudioQueueTimelineRef, AudioTimeStamp *, Boolean *)
B32_THUNK(_AudioQueueGetCurrentTime) {
    Queue *q = queueFor(c.args.u32());
    if (!q) return c.ret(kNoQueue);
    c.args.u32();  // timelines aren't bridged
    GuestAddr time = c.args.ptr();
    GuestAddr discontinuity = c.args.ptr();
    AudioTimeStamp now = {};
    Boolean jumped = false;
    OSStatus status = AudioQueueGetCurrentTime(q->host, nullptr, time ? &now : nullptr, discontinuity ? &jumped : nullptr);
    if (time && status == noErr) ga::writeTimeStamp(c.mem, time, now);
    if (discontinuity) c.mem.write<uint8_t>(discontinuity, jumped);
    c.ret(uint32_t(status));
}

// OSStatus AudioQueueAddPropertyListener(AudioQueueRef, AudioQueuePropertyID, AudioQueuePropertyListenerProc, void *)
B32_THUNK(_AudioQueueAddPropertyListener) {
    uint32_t handle = c.args.u32();
    Queue *q = queueFor(handle);
    if (!q) return c.ret(kNoQueue);
    AudioQueuePropertyID property = c.args.u32();
    auto *listener = new PropertyListener{c.args.ptr(), 0, handle};
    listener->userData = c.args.ptr();
    c.ret(uint32_t(AudioQueueAddPropertyListener(q->host, property, propertyCallback, listener)));
}

B32_THUNK(_AudioQueueRemovePropertyListener) { c.ret(0); }

// --- AudioFile ---------------------------------------------------------------------------------

namespace {
AudioFileID audioFile(uint32_t handle) { return static_cast<AudioFileID>(hostPointer(handle)); }

// Callbacks for AudioFileOpenWithCallbacks run the guest's functions.
struct FileCallbacks {
    GuestAddr clientData, read, write, getSize, setSize;
};

OSStatus readProc(void *data, SInt64 position, UInt32 count, void *buffer, UInt32 *actual) {
    auto *f = static_cast<FileCallbacks *>(data);
    GuestHeap &heap = guestHeap();
    GuestMemory &mem = guestMemory();
    GuestAddr guestBuffer = heap.alloc(std::max(count, 1u));
    GuestAddr guestActual = heap.calloc(1, 4);
    // OSStatus (*)(void *, SInt64 position, UInt32 count, void *buffer, UInt32 *actual)
    auto status = OSStatus(Runtime::threadCpu().call(
        f->read, {f->clientData, arch::kHighWordFirst ? uint32_t(uint64_t(position) >> 32) : uint32_t(position),
                  arch::kHighWordFirst ? uint32_t(position) : uint32_t(uint64_t(position) >> 32), count, guestBuffer, guestActual}));
    *actual = mem.read<uint32_t>(guestActual);
    std::memcpy(buffer, mem.ptr<void>(guestBuffer), *actual);
    heap.free(guestBuffer);
    heap.free(guestActual);
    return status;
}

SInt64 getSizeProc(void *data) {
    auto *f = static_cast<FileCallbacks *>(data);
    return SInt64(Runtime::threadCpu().call(f->getSize, {f->clientData}));
}
}  // namespace

// OSStatus AudioFileOpenURL(CFURLRef, AudioFilePermissions, AudioFileTypeID, AudioFileID *)
B32_THUNK(_AudioFileOpenURL) {
    CFURLRef url = (CFURLRef)c.rt.bridge().toHost(c.args.ptr());
    AudioFilePermissions permissions = AudioFilePermissions(c.args.u32());
    AudioFileTypeID hint = c.args.u32();
    GuestAddr out = c.args.ptr();
    AudioFileID file = nullptr;
    OSStatus status = AudioFileOpenURL(url, permissions, hint, &file);
    c.mem.write<uint32_t>(out, hostHandle(file));
    c.ret(uint32_t(status));
}

// OSStatus AudioFileOpen(const FSRef *, AudioFilePermissions, AudioFileTypeID, AudioFileID *): the 10.2-10.5 call
// (deprecated in 10.6), the FSRef (the host's, held in guest memory) made a URL for AudioFileOpenURL.
B32_THUNK(_AudioFileOpen) {
    GuestAddr ref = c.args.ptr();
    AudioFilePermissions permissions = AudioFilePermissions(c.args.u32());
    AudioFileTypeID hint = c.args.u32();
    GuestAddr out = c.args.ptr();
    CFURLRef url = ref ? CFURLCreateFromFSRef(nullptr, reinterpret_cast<const FSRef *>(c.mem.ptr<uint8_t>(ref))) : nullptr;
    if (!url) {
        c.ret(uint32_t(fnfErr));
        return;
    }
    AudioFileID file = nullptr;
    OSStatus status = AudioFileOpenURL(url, permissions, hint, &file);
    CFRelease(url);
    c.mem.write<uint32_t>(out, status == noErr ? hostHandle(file) : 0);
    c.ret(uint32_t(status));
}

// OSStatus AudioFileOpenWithCallbacks(void *clientData, read, write, getSize, setSize,
//                                     AudioFileTypeID, AudioFileID *)
B32_THUNK(_AudioFileOpenWithCallbacks) {
    auto *f = new FileCallbacks{c.args.ptr(), c.args.ptr(), c.args.ptr(), c.args.ptr(), c.args.ptr()};
    AudioFileTypeID hint = c.args.u32();
    GuestAddr out = c.args.ptr();
    AudioFileID file = nullptr;
    // Read-only: the guest's write callbacks aren't needed for playback.
    OSStatus status = AudioFileOpenWithCallbacks(f, readProc, nullptr, getSizeProc, nullptr, hint, &file);
    c.mem.write<uint32_t>(out, hostHandle(file));
    c.ret(uint32_t(status));
}

B32_THUNK(_AudioFileClose) {
    uint32_t handle = c.args.u32();
    AudioFileID file = audioFile(handle);
    forgetHostHandle(file);
    c.ret(uint32_t(AudioFileClose(file)));
}

// File properties are plain values or ASBDs, as for queues.
// Properties whose structure is shorter in a 32-bit program, where a 64-bit value is aligned to 4: AudioFramePacketTranslation (20 bytes, 24
// today) and AudioFormatListItem (44 and 48). Today's call answers an error for the shorter size, and Soundboard opened no sound file.
static bool shorterFileProperty(Call &c, AudioFileID file, AudioFilePropertyID property, GuestAddr size, GuestAddr data) {
    const UInt32 room = size ? c.mem.read<uint32_t>(size) : 0;
    if (property == kAudioFilePropertyPacketToFrame || property == kAudioFilePropertyFrameToPacket) {
        if (room != 20 || !data) return false;
        AudioFramePacketTranslation t{c.mem.read<int64_t>(data), c.mem.read<int64_t>(data + 8), c.mem.read<uint32_t>(data + 16)};
        UInt32 hostSize = sizeof t;
        const OSStatus status = AudioFileGetProperty(file, property, &hostSize, &t);
        if (status == noErr) {
            c.mem.write<int64_t>(data, t.mFrame);
            c.mem.write<int64_t>(data + 8, t.mPacket);
            c.mem.write<uint32_t>(data + 16, t.mFrameOffsetInPacket);
        }
        c.ret(uint32_t(status));
        return true;
    }
    if (property != kAudioFilePropertyFormatList || !size || !data) return false;
    std::vector<AudioFormatListItem> items(room / 44);
    UInt32 hostSize = UInt32(items.size() * sizeof(AudioFormatListItem));
    const OSStatus status = AudioFileGetProperty(file, property, &hostSize, items.data());
    const uint32_t count = status == noErr ? hostSize / uint32_t(sizeof(AudioFormatListItem)) : 0;
    for (uint32_t i = 0; i < count; i++) {
        const AudioStreamBasicDescription &d = items[i].mASBD;
        const GuestAddr at = data + i * 44;
        c.mem.write<double>(at, d.mSampleRate);
        const uint32_t words[9] = {d.mFormatID, d.mFormatFlags, d.mBytesPerPacket, d.mFramesPerPacket, d.mBytesPerFrame,
                                   d.mChannelsPerFrame, d.mBitsPerChannel, 0, items[i].mChannelLayoutTag};
        c.mem.writeArray<uint32_t>(at + 8, words, 9);
    }
    c.mem.write<uint32_t>(size, count * 44);
    c.ret(uint32_t(status));
    return true;
}
B32_THUNK(_AudioFileGetProperty) {
    AudioFileID file = audioFile(c.args.u32());
    AudioFilePropertyID property = c.args.u32();
    GuestAddr size = c.args.ptr();
    GuestAddr data = c.args.ptr();
    if (shorterFileProperty(c, file, property, size, data)) return;
    UInt32 hostSize = size ? c.mem.read<uint32_t>(size) : 0;
    ga::Layout layout = ga::filePropertyLayout(property);
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, data ? hostSize : 0, layout);
    OSStatus status = AudioFileGetProperty(file, property, &hostSize, data ? value.data() : nullptr);
    if (data && status == noErr) ga::copyOut(c.mem, data, value, std::min<UInt32>(hostSize, UInt32(value.size())), layout);
    if (size) c.mem.write<uint32_t>(size, hostSize);
    c.ret(uint32_t(status));
}

B32_THUNK(_AudioFileGetPropertyInfo) {
    AudioFileID file = audioFile(c.args.u32());
    AudioFilePropertyID property = c.args.u32();
    GuestAddr size = c.args.ptr();
    GuestAddr writable = c.args.ptr();
    UInt32 hostSize = 0, hostWritable = 0;
    OSStatus status = AudioFileGetPropertyInfo(file, property, size ? &hostSize : nullptr, writable ? &hostWritable : nullptr);
    if (property == kAudioFilePropertyFormatList) hostSize = hostSize / UInt32(sizeof(AudioFormatListItem)) * 44;
    if (size) c.mem.write<uint32_t>(size, hostSize);
    if (writable) c.mem.write<uint32_t>(writable, hostWritable);
    c.ret(uint32_t(status));
}

// OSStatus AudioFileReadPackets(AudioFileID, Boolean useCache, UInt32 *outNumBytes,
//     AudioStreamPacketDescription *, SInt64 startingPacket, UInt32 *ioNumPackets, void *outBuffer)
// OSStatus AudioFileReadPacketData(AudioFileID, Boolean useCache, UInt32 *ioNumBytes,
//     AudioStreamPacketDescription *, SInt64 startingPacket, UInt32 *ioNumPackets, void *outBuffer):
// AudioFileReadPackets with the buffer's size given.
namespace {
// AudioFileReadPackets and AudioFileReadPacketData: the counts and descriptions through host copies, the audio
// straight into the guest's buffer.
template <typename Read> void readPackets(Call &c, Read read) {
    AudioFileID file = audioFile(c.args.u32());
    Boolean useCache = Boolean(c.args.u32());
    GuestAddr bytes = c.args.ptr();
    GuestAddr descriptions = c.args.ptr();
    SInt64 start = SInt64(c.args.u64());
    GuestAddr packets = c.args.ptr();
    GuestAddr buffer = c.args.ptr();
    UInt32 hostBytes = bytes ? c.mem.read<uint32_t>(bytes) : 0, hostPackets = c.mem.read<uint32_t>(packets);
    std::vector<AudioStreamPacketDescription> hostDescriptions(descriptions ? hostPackets : 0);
    OSStatus status = read(file, useCache, bytes ? &hostBytes : nullptr, descriptions ? hostDescriptions.data() : nullptr,
                           start, &hostPackets, buffer ? c.mem.ptr<void>(buffer) : nullptr);
    if (bytes) c.mem.write<uint32_t>(bytes, hostBytes);
    c.mem.write<uint32_t>(packets, hostPackets);
    if (descriptions)
        ga::writePacketDescriptions(c.mem, descriptions, hostDescriptions.data(), std::min<UInt32>(hostPackets, UInt32(hostDescriptions.size())));
    c.ret(uint32_t(status));
}
}  // namespace

B32_THUNK(_AudioFileReadPacketData) { readPackets(c, AudioFileReadPacketData); }

B32_THUNK(_AudioFileReadPackets) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    readPackets(c, AudioFileReadPackets);
#pragma clang diagnostic pop
}

// OSStatus AudioFileReadBytes(AudioFileID, Boolean useCache, SInt64 startingByte, UInt32 *ioNumBytes, void *buffer)
B32_THUNK(_AudioFileReadBytes) {
    AudioFileID file = audioFile(c.args.u32());
    Boolean useCache = Boolean(c.args.u32());
    SInt64 start = SInt64(c.args.u64());
    GuestAddr count = c.args.ptr();
    GuestAddr buffer = c.args.ptr();
    UInt32 hostCount = c.mem.read<uint32_t>(count);
    OSStatus status = AudioFileReadBytes(file, useCache, start, &hostCount, c.mem.ptr<void>(buffer));
    c.mem.write<uint32_t>(count, hostCount);
    c.ret(uint32_t(status));
}

// --- run loops: audio callbacks may be delivered on a guest thread's run loop ------------------
// (CFRunLoopRunInMode is in core/uikit/eventloop.mm, which also dispatches input.)

B32_THUNK(_CFRunLoopStop) { CFRunLoopStop((CFRunLoopRef)c.rt.bridge().toHost(c.args.ptr())); }

// --- ExtAudioFile: decoding audio files to PCM ------------------------------------------------
// The properties games use (file and client stream formats, length in
// frames) have the same layout in both ABIs; only the buffer list that
// ExtAudioFileRead fills holds pointers.

namespace {
ExtAudioFileRef extAudioFile(uint32_t handle) { return static_cast<ExtAudioFileRef>(hostPointer(handle)); }
// An ExtAudioFile's converter, which the file owns, for the guest's AudioConverter calls (below).
uint32_t lendConverter(AudioConverterRef host);
void endLoan(AudioConverterRef host);
}  // namespace

// OSStatus ExtAudioFileOpenURL(CFURLRef, ExtAudioFileRef *)
B32_THUNK(_ExtAudioFileOpenURL) {
    CFURLRef url = (CFURLRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    ExtAudioFileRef file = nullptr;
    OSStatus status = ExtAudioFileOpenURL(url, &file);
    if (out) c.mem.write<uint32_t>(out, hostHandle(file));
    c.ret(uint32_t(status));
}

// OSStatus ExtAudioFileOpen(const FSRef *, ExtAudioFileRef *): the FSRef is the host's (see carbon.mm), so
// it names the file as it is.
B32_THUNK(_ExtAudioFileOpen) {
    GuestAddr ref = c.args.ptr();
    GuestAddr out = c.args.ptr();
    CFURLRef url = ref ? CFURLCreateFromFSRef(nullptr, reinterpret_cast<const FSRef *>(c.mem.ptr<uint8_t>(ref))) : nullptr;
    ExtAudioFileRef file = nullptr;
    OSStatus status = url ? ExtAudioFileOpenURL(url, &file) : OSStatus(-43);
    if (url) CFRelease(url);
    if (out) c.mem.write<uint32_t>(out, file ? hostHandle(file) : 0);
    c.ret(uint32_t(status));
}

// OSStatus ExtAudioFileWrapAudioFileID(AudioFileID, Boolean forWriting, ExtAudioFileRef *): an AudioFile the guest
// opened (Antares' sounds, through AudioFileOpenWithCallbacks, whose reads run the guest's callbacks) decoded through
// an ExtAudioFile.
B32_THUNK(_ExtAudioFileWrapAudioFileID) {
    AudioFileID audio = audioFile(c.args.u32());
    Boolean forWriting = Boolean(c.args.u32() & 0xFF);
    GuestAddr out = c.args.ptr();
    ExtAudioFileRef file = nullptr;
    OSStatus status = ExtAudioFileWrapAudioFileID(audio, forWriting, &file);
    if (out) c.mem.write<uint32_t>(out, file ? hostHandle(file) : 0);
    c.ret(uint32_t(status));
}

B32_THUNK(_ExtAudioFileDispose) {
    ExtAudioFileRef file = extAudioFile(c.args.u32());
    AudioConverterRef converter = nullptr;
    UInt32 converterSize = sizeof converter;
    if (ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &converterSize, &converter) == noErr) endLoan(converter);
    OSStatus status = ExtAudioFileDispose(file);
    forgetHostHandle(file);
    c.ret(uint32_t(status));
}

// OSStatus ExtAudioFileGetProperty(ExtAudioFileRef, ExtAudioFilePropertyID, UInt32 *ioSize, void *outData)
B32_THUNK(_ExtAudioFileGetProperty) {
    ExtAudioFileRef file = extAudioFile(c.args.u32());
    ExtAudioFilePropertyID property = c.args.u32();
    GuestAddr size = c.args.ptr(), data = c.args.ptr();
    // The converter and the AudioFile are pointers, 4 bytes in the guest and 8 here: handles go back (Gosu reads the
    // converter's priming before a sound's first samples).
    if ((property == kExtAudioFileProperty_AudioConverter || property == kExtAudioFileProperty_AudioFile) && size && data) {
        if (c.mem.read<uint32_t>(size) < 4) return c.ret(uint32_t(kAudio_ParamError));
        void *object = nullptr;
        UInt32 pointerSize = sizeof object;
        OSStatus status = ExtAudioFileGetProperty(file, property, &pointerSize, &object);
        bool converter = property == kExtAudioFileProperty_AudioConverter;
        uint32_t handle = !object ? 0 : converter ? lendConverter(static_cast<AudioConverterRef>(object)) : hostHandle(object);
        if (status == noErr) c.mem.write<uint32_t>(data, handle);
        c.mem.write<uint32_t>(size, 4);
        return c.ret(uint32_t(status));
    }
    UInt32 hostSize = size ? c.mem.read<uint32_t>(size) : 0;
    ga::Layout layout = ga::extFilePropertyLayout(property);
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, data ? hostSize : 0, layout);
    OSStatus status = ExtAudioFileGetProperty(file, property, size ? &hostSize : nullptr, data ? value.data() : nullptr);
    if (data && status == noErr) ga::copyOut(c.mem, data, value, std::min<UInt32>(hostSize, UInt32(value.size())), layout);
    if (size) c.mem.write<uint32_t>(size, hostSize);
    c.ret(uint32_t(status));
}

// OSStatus ExtAudioFileGetPropertyInfo(ExtAudioFileRef, ExtAudioFilePropertyID, UInt32 *size, Boolean *writable)
B32_THUNK(_ExtAudioFileGetPropertyInfo) {
    ExtAudioFileRef file = extAudioFile(c.args.u32());
    ExtAudioFilePropertyID property = c.args.u32();
    GuestAddr sizeOut = c.args.ptr(), writableOut = c.args.ptr();
    UInt32 size = 0;
    Boolean writable = false;
    OSStatus status = ExtAudioFileGetPropertyInfo(file, property, &size, &writable);
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, size);
    if (writableOut) c.mem.write<uint8_t>(writableOut, writable);
    c.ret(uint32_t(status));
}

// OSStatus ExtAudioFileSetProperty(ExtAudioFileRef, ExtAudioFilePropertyID, UInt32 size, const void *data)
B32_THUNK(_ExtAudioFileSetProperty) {
    ExtAudioFileRef file = extAudioFile(c.args.u32());
    ExtAudioFilePropertyID property = c.args.u32();
    UInt32 size = c.args.u32();
    GuestAddr data = c.args.ptr();
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, data ? size : 0, ga::extFilePropertyLayout(property));
    c.ret(uint32_t(ExtAudioFileSetProperty(file, property, size, data ? value.data() : nullptr)));
}

// OSStatus ExtAudioFileRead(ExtAudioFileRef, UInt32 *ioNumberFrames, AudioBufferList *)
// Guest AudioBufferList: { mNumberBuffers, { mNumberChannels, mDataByteSize, mData }... }.
B32_THUNK(_ExtAudioFileRead) {
    ExtAudioFileRef file = extAudioFile(c.args.u32());
    GuestAddr frames = c.args.ptr(), list = c.args.ptr();
    uint32_t count = c.mem.read<uint32_t>(list);
    std::vector<uint8_t> storage(offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * std::max(count, 1u));
    auto *host = reinterpret_cast<AudioBufferList *>(storage.data());
    host->mNumberBuffers = count;
    for (uint32_t i = 0; i < count; i++) {
        GuestAddr b = list + 4 + i * 12;
        GuestAddr samples = c.mem.read<uint32_t>(b + 8);
        host->mBuffers[i] = {c.mem.read<uint32_t>(b), c.mem.read<uint32_t>(b + 4),
                             samples ? c.mem.ptr<void>(samples) : nullptr};
    }
    UInt32 hostFrames = c.mem.read<uint32_t>(frames);
    OSStatus status = ExtAudioFileRead(file, &hostFrames, host);
    c.mem.write<uint32_t>(frames, hostFrames);
    for (uint32_t i = 0; i < count; i++) c.mem.write<uint32_t>(list + 4 + i * 12 + 4, host->mBuffers[i].mDataByteSize);
    c.ret(uint32_t(status));
}

// OSStatus ExtAudioFileSeek(ExtAudioFileRef, SInt64 inFrameOffset)
B32_THUNK(_ExtAudioFileSeek) {
    ExtAudioFileRef file = extAudioFile(c.args.u32());
    c.ret(uint32_t(ExtAudioFileSeek(file, SInt64(c.args.u64()))));
}

// OSStatus ExtAudioFileTell(ExtAudioFileRef, SInt64 *outFrameOffset)
B32_THUNK(_ExtAudioFileTell) {
    ExtAudioFileRef file = extAudioFile(c.args.u32());
    GuestAddr out = c.args.ptr();
    SInt64 offset = 0;
    OSStatus status = ExtAudioFileTell(file, &offset);
    if (out) c.mem.write<int64_t>(out, offset);
    c.ret(uint32_t(status));
}

// OSStatus ExtAudioFileCreateNew(const FSRef *folder, CFStringRef name, AudioFileTypeID, const AudioStreamBasicDescription *, const
// AudioChannelLayout *, ExtAudioFileRef *), OSStatus ExtAudioFileWrite(ExtAudioFileRef, UInt32 frames, const AudioBufferList *), and
// OSStatus AudioFileInitialize(const FSRef *, AudioFileTypeID, const AudioStreamBasicDescription *, UInt32 flags, AudioFileID *):
// sound files written (Max).
B32_THUNK(_ExtAudioFileCreateNew) {
    GuestAddr folder = c.args.ptr();
    NSString *name = c.rt.bridge().toHost(c.args.ptr());
    const AudioFileTypeID type = c.args.u32();
    std::vector<uint8_t> format = ga::copyIn(c.mem, c.args.ptr(), sizeof(AudioStreamBasicDescription), ga::Layout::StreamFormats);
    const GuestAddr layoutAt = c.args.ptr(), out = c.args.ptr();
    std::vector<uint8_t> layout;
    if (layoutAt) layout = ga::copyIn(c.mem, layoutAt, 12 + 20 * std::min(c.mem.read<uint32_t>(layoutAt + 8), 64u), ga::Layout::Words);
    layout.resize(std::max<size_t>(layout.size(), layout.empty() ? 0 : sizeof(AudioChannelLayout)));
    NSURL *parent = folder ? [(NSURL *)CFURLCreateFromFSRef(nullptr, reinterpret_cast<const FSRef *>(c.mem.ptr<uint8_t>(folder))) autorelease] : nil;
    ExtAudioFileRef file = nullptr;
    OSStatus status = kAudio_ParamError;
    if (parent && name)
        status = ExtAudioFileCreateWithURL((CFURLRef)[parent URLByAppendingPathComponent:name], type,
                                           reinterpret_cast<const AudioStreamBasicDescription *>(format.data()),
                                           layout.empty() ? nullptr : reinterpret_cast<const AudioChannelLayout *>(layout.data()), 0, &file);
    if (out) c.mem.write<uint32_t>(out, file ? hostHandle(file) : 0);
    c.ret(uint32_t(status));
}
B32_THUNK(_ExtAudioFileWrite) {
    ExtAudioFileRef file = extAudioFile(c.args.u32());
    const uint32_t frames = c.args.u32();
    const GuestAddr list = c.args.ptr();
    const uint32_t count = list ? c.mem.read<uint32_t>(list) : 0;
    std::vector<uint8_t> storage(offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * std::max(count, 1u));
    auto *host = reinterpret_cast<AudioBufferList *>(storage.data());
    host->mNumberBuffers = count;
    for (uint32_t i = 0; i < count; i++) {
        const GuestAddr b = list + 4 + i * 12, samples = c.mem.read<uint32_t>(b + 8);
        host->mBuffers[i] = {c.mem.read<uint32_t>(b), c.mem.read<uint32_t>(b + 4), samples ? c.mem.ptr<void>(samples) : nullptr};
    }
    c.ret(uint32_t(ExtAudioFileWrite(file, frames, host)));
}
B32_THUNK(_AudioFileInitialize) {
    GuestAddr ref = c.args.ptr();
    const AudioFileTypeID type = c.args.u32();
    std::vector<uint8_t> format = ga::copyIn(c.mem, c.args.ptr(), sizeof(AudioStreamBasicDescription), ga::Layout::StreamFormats);
    c.args.u32();
    const GuestAddr out = c.args.ptr();
    NSURL *url = ref ? [(NSURL *)CFURLCreateFromFSRef(nullptr, reinterpret_cast<const FSRef *>(c.mem.ptr<uint8_t>(ref))) autorelease] : nil;
    AudioFileID file = nullptr;
    const OSStatus status = url ? AudioFileCreateWithURL((CFURLRef)url, type, reinterpret_cast<const AudioStreamBasicDescription *>(format.data()),
                                                         kAudioFileFlags_EraseFile, &file)
                                : OSStatus(kAudio_ParamError);
    if (out) c.mem.write<uint32_t>(out, file ? hostHandle(file) : 0);
    c.ret(uint32_t(status));
}
// OSStatus AudioFileCreate(const FSRef *folder, CFStringRef name, AudioFileTypeID, const AudioStreamBasicDescription *, UInt32 flags, FSRef
// *made, AudioFileID *), AudioFileCreateWithURL(CFURLRef, type, format, flags, AudioFileID *) and ExtAudioFileCreateWithURL(CFURLRef, type,
// format, const AudioChannelLayout *, UInt32 flags, ExtAudioFileRef *). Soundboard writes a copy of each sound it is given.
B32_THUNK(_AudioFileCreate) {
    const GuestAddr folder = c.args.ptr();
    NSString *name = c.rt.bridge().toHost(c.args.ptr());
    const AudioFileTypeID type = c.args.u32();
    std::vector<uint8_t> format = ga::copyIn(c.mem, c.args.ptr(), sizeof(AudioStreamBasicDescription), ga::Layout::StreamFormats);
    const UInt32 flags = c.args.u32();
    const GuestAddr made = c.args.ptr(), out = c.args.ptr();
    NSURL *parent = folder ? [(NSURL *)CFURLCreateFromFSRef(nullptr, reinterpret_cast<const FSRef *>(c.mem.ptr<uint8_t>(folder))) autorelease] : nil;
    NSURL *url = parent && name ? [parent URLByAppendingPathComponent:name] : nil;
    AudioFileID file = nullptr;
    const OSStatus status = url ? AudioFileCreateWithURL((CFURLRef)url, type, reinterpret_cast<const AudioStreamBasicDescription *>(format.data()), flags, &file)
                                : OSStatus(kAudio_ParamError);
    if (made && file) CFURLGetFSRef((CFURLRef)url, reinterpret_cast<FSRef *>(c.mem.ptr<uint8_t>(made)));
    if (out) c.mem.write<uint32_t>(out, file ? hostHandle(file) : 0);
    c.ret(uint32_t(status));
}
B32_THUNK(_AudioFileCreateWithURL) {
    NSURL *url = c.rt.bridge().toHost(c.args.ptr());
    const AudioFileTypeID type = c.args.u32();
    std::vector<uint8_t> format = ga::copyIn(c.mem, c.args.ptr(), sizeof(AudioStreamBasicDescription), ga::Layout::StreamFormats);
    const UInt32 flags = c.args.u32();
    const GuestAddr out = c.args.ptr();
    AudioFileID file = nullptr;
    const OSStatus status = url ? AudioFileCreateWithURL((CFURLRef)url, type, reinterpret_cast<const AudioStreamBasicDescription *>(format.data()), flags, &file)
                                : OSStatus(kAudio_ParamError);
    if (out) c.mem.write<uint32_t>(out, file ? hostHandle(file) : 0);
    c.ret(uint32_t(status));
}
B32_THUNK(_ExtAudioFileCreateWithURL) {
    NSURL *url = c.rt.bridge().toHost(c.args.ptr());
    const AudioFileTypeID type = c.args.u32();
    std::vector<uint8_t> format = ga::copyIn(c.mem, c.args.ptr(), sizeof(AudioStreamBasicDescription), ga::Layout::StreamFormats);
    const GuestAddr layoutAt = c.args.ptr();
    const UInt32 flags = c.args.u32();
    const GuestAddr out = c.args.ptr();
    std::vector<uint8_t> layout;
    if (layoutAt) layout = ga::copyIn(c.mem, layoutAt, 12 + 20 * std::min(c.mem.read<uint32_t>(layoutAt + 8), 64u), ga::Layout::Words);
    layout.resize(std::max<size_t>(layout.size(), layout.empty() ? 0 : sizeof(AudioChannelLayout)));
    ExtAudioFileRef file = nullptr;
    const OSStatus status = url ? ExtAudioFileCreateWithURL((CFURLRef)url, type, reinterpret_cast<const AudioStreamBasicDescription *>(format.data()),
                                                            layout.empty() ? nullptr : reinterpret_cast<const AudioChannelLayout *>(layout.data()), flags, &file)
                                : OSStatus(kAudio_ParamError);
    if (out) c.mem.write<uint32_t>(out, file ? hostHandle(file) : 0);
    c.ret(uint32_t(status));
}
// OSStatus AudioFileWritePackets(AudioFileID, Boolean cache, UInt32 bytes, const AudioStreamPacketDescription *, SInt64 start, UInt32 *packets,
// const void *), AudioFileSetProperty(AudioFileID, property, UInt32 size, const void *), AudioFileOptimize(AudioFileID)
B32_THUNK(_AudioFileWritePackets) {
    AudioFileID file = audioFile(c.args.u32());
    const Boolean cache = Boolean(c.args.u32());
    const UInt32 bytes = c.args.u32();
    const GuestAddr descriptions = c.args.ptr();
    const SInt64 start = SInt64(c.args.u64());
    const GuestAddr countAt = c.args.ptr(), data = c.args.ptr();
    UInt32 count = countAt ? c.mem.read<uint32_t>(countAt) : 0;
    std::vector<AudioStreamPacketDescription> packets(descriptions ? count : 0);
    for (uint32_t i = 0; i < packets.size(); i++) {
        const GuestAddr at = descriptions + i * 16;
        packets[i] = {c.mem.read<int64_t>(at), c.mem.read<uint32_t>(at + 8), c.mem.read<uint32_t>(at + 12)};
    }
    const OSStatus status = AudioFileWritePackets(file, cache, bytes, packets.empty() ? nullptr : packets.data(), start, &count, data ? c.mem.ptr<void>(data) : nullptr);
    if (countAt) c.mem.write<uint32_t>(countAt, count);
    c.ret(uint32_t(status));
}
B32_THUNK(_AudioFileSetProperty) {
    AudioFileID file = audioFile(c.args.u32());
    const AudioFilePropertyID property = c.args.u32();
    const uint32_t size = c.args.u32();
    const GuestAddr data = c.args.ptr();
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, data ? size : 0, ga::filePropertyLayout(property));
    c.ret(uint32_t(AudioFileSetProperty(file, property, size, value.data())));
}
B32_THUNK(_AudioFileOptimize) { c.ret(uint32_t(AudioFileOptimize(audioFile(c.args.u32())))); }
// OSStatus AudioFileGetGlobalInfoSize(property, UInt32 specifierSize, void *specifier, UInt32 *size), AudioFileGetGlobalInfo(property,
// UInt32 specifierSize, void *specifier, UInt32 *size, void *data): the kinds of sound file the Mac has, with their formats, and a
// kind's name and its extensions, which are objects, 4 bytes each here.
namespace {
bool globalInfoObject(AudioFilePropertyID property) {
    return property == kAudioFileGlobalInfo_FileTypeName || property == kAudioFileGlobalInfo_AllExtensions || property == kAudioFileGlobalInfo_ExtensionsForType;
}
}  // namespace
B32_THUNK(_AudioFileGetGlobalInfoSize) {
    const AudioFilePropertyID property = c.args.u32();
    const uint32_t specifierSize = c.args.u32();
    std::vector<uint8_t> specifier = ga::copyIn(c.mem, c.args.ptr(), specifierSize, ga::Layout::Words);
    const GuestAddr out = c.args.ptr();
    UInt32 size = 0;
    const OSStatus status = AudioFileGetGlobalInfoSize(property, specifierSize, specifierSize ? specifier.data() : nullptr, &size);
    if (out) c.mem.write<uint32_t>(out, globalInfoObject(property) ? 4 : size);
    c.ret(uint32_t(status));
}
B32_THUNK(_AudioFileGetGlobalInfo) {
    const AudioFilePropertyID property = c.args.u32();
    const uint32_t specifierSize = c.args.u32();
    std::vector<uint8_t> specifier = ga::copyIn(c.mem, c.args.ptr(), specifierSize, ga::Layout::Words);
    const GuestAddr sizeAt = c.args.ptr(), data = c.args.ptr();
    void *with = specifierSize ? specifier.data() : nullptr;
    if (!sizeAt || !data) return c.ret(uint32_t(kAudio_ParamError));
    if (globalInfoObject(property)) {
        id object = nil;
        UInt32 size = sizeof object;
        const OSStatus status = AudioFileGetGlobalInfo(property, specifierSize, with, &size, &object);
        c.mem.write<uint32_t>(data, status == noErr && object ? c.rt.bridge().toGuest(object) : 0);
        c.mem.write<uint32_t>(sizeAt, 4);
        return c.ret(uint32_t(status));
    }
    UInt32 size = c.mem.read<uint32_t>(sizeAt);
    std::vector<uint8_t> value(size);
    const OSStatus status = AudioFileGetGlobalInfo(property, specifierSize, with, &size, value.data());
    if (status == noErr)
        ga::copyOut(c.mem, data, value, std::min<UInt32>(size, UInt32(value.size())),
                    property == kAudioFileGlobalInfo_AvailableStreamDescriptionsForFormat ? ga::Layout::StreamFormats : ga::Layout::Words);
    c.mem.write<uint32_t>(sizeAt, size);
    c.ret(uint32_t(status));
}

// --- AudioConverter ---------------------------------------------------------------------------
// Converters are guest handles. FillComplexBuffer's input callback is the
// guest's: it fills a guest AudioBufferList { count, { channels, size, data }... }
// with pointers to its own data, which are guest memory and so usable by the
// host in place. Packet descriptions have the same layout in both.

namespace {
struct Converter {
    AudioConverterRef host;
    uint32_t handle;
    GuestAddr proc = 0, userData = 0;
    GuestAddr scratch = 0;  // the callback's guest arguments
    uint32_t scratchSize = 0;
    std::vector<AudioStreamPacketDescription> inputDescriptions;  // the callback's, in the host's order
};
std::mutex convertersLock;
std::unordered_map<uint32_t, Converter *> converters;

Converter *converterFor(uint32_t handle) {
    std::lock_guard guard(convertersLock);
    auto it = converters.find(handle);
    if (it == converters.end()) fatal("bad AudioConverter handle %u", handle);
    return it->second;
}

uint32_t lendConverter(AudioConverterRef host) {
    uint32_t handle = hostHandle(host);
    std::lock_guard guard(convertersLock);
    if (!converters.count(handle)) converters[handle] = new Converter{host, handle};
    return handle;
}
void endLoan(AudioConverterRef host) {
    std::lock_guard guard(convertersLock);
    for (auto it = converters.begin(); it != converters.end(); ++it) {
        if (it->second->host != host) continue;
        delete it->second;
        converters.erase(it);
        forgetHostHandle(host);
        return;
    }
}

// AudioConverterComplexInputDataProc(AudioConverterRef, UInt32 *ioNumberDataPackets,
//     AudioBufferList *ioData, AudioStreamPacketDescription **outDataPacketDescription, void *inUserData)
OSStatus converterInput(AudioConverterRef, UInt32 *packets, AudioBufferList *ioData,
                        AudioStreamPacketDescription **descriptions, void *data) {
    auto *conv = static_cast<Converter *>(data);
    GuestMemory &mem = guestMemory();
    uint32_t count = ioData->mNumberBuffers;
    uint32_t needed = 8 + 4 + count * 12;  // packets, descriptions pointer, buffer list
    if (needed > conv->scratchSize) {
        if (conv->scratch) guestHeap().free(conv->scratch);
        conv->scratchSize = needed;
        conv->scratch = guestHeap().calloc(1, needed);
    }
    GuestAddr guestPackets = conv->scratch, guestDescriptions = conv->scratch + 4, list = conv->scratch + 8;
    // One packet a call for sound whose packets have descriptions, as the AAC decoder of the time did. Today's requests
    // many, and Destination: Treasure Island reads as many as requested into a record with room for one description,
    // on its stack. The converter calls again for the rest.
    mem.write<uint32_t>(guestPackets, descriptions ? std::min<UInt32>(*packets, 1) : *packets);
    mem.write<uint32_t>(guestDescriptions, 0);
    mem.write<uint32_t>(list, count);
    for (uint32_t i = 0; i < count; i++) {
        mem.write<uint32_t>(list + 4 + i * 12, ioData->mBuffers[i].mNumberChannels);
        mem.write<uint32_t>(list + 8 + i * 12, 0);
        mem.write<uint32_t>(list + 12 + i * 12, 0);
    }
    auto status = OSStatus(Runtime::threadCpu().call(
        conv->proc, {conv->handle, guestPackets, list, descriptions ? guestDescriptions : 0, conv->userData}));
    *packets = mem.read<uint32_t>(guestPackets);
    for (uint32_t i = 0; i < count; i++) {
        GuestAddr samples = mem.read<uint32_t>(list + 12 + i * 12);
        ioData->mBuffers[i].mNumberChannels = mem.read<uint32_t>(list + 4 + i * 12);
        ioData->mBuffers[i].mDataByteSize = mem.read<uint32_t>(list + 8 + i * 12);
        ioData->mBuffers[i].mData = samples ? mem.ptr<void>(samples) : nullptr;
    }
    if (descriptions) {
        GuestAddr d = mem.read<uint32_t>(guestDescriptions);
        if (!ga::kGuestSwaps) {
            *descriptions = d ? reinterpret_cast<AudioStreamPacketDescription *>(mem.ptr<uint8_t>(d)) : nullptr;
        } else {
            conv->inputDescriptions = d ? ga::readPacketDescriptions(mem, d, *packets) : std::vector<AudioStreamPacketDescription>();
            *descriptions = d ? conv->inputDescriptions.data() : nullptr;
        }
    }
    return status;
}
}  // namespace

// OSStatus AudioConverterNew(const AudioStreamBasicDescription *, const AudioStreamBasicDescription *,
//     AudioConverterRef *)
B32_THUNK(_AudioConverterNew) {
    AudioStreamBasicDescription from = ga::readStreamFormat(c.mem, c.args.ptr());
    AudioStreamBasicDescription to = ga::readStreamFormat(c.mem, c.args.ptr());
    GuestAddr out = c.args.ptr();
    AudioConverterRef host = nullptr;
    OSStatus status = AudioConverterNew(&from, &to, &host);
    if (status == noErr) {
        auto *conv = new Converter{host, hostHandle(host)};
        {
            std::lock_guard guard(convertersLock);
            converters[conv->handle] = conv;
        }
        c.mem.write<uint32_t>(out, conv->handle);
    }
    c.ret(uint32_t(status));
}

B32_THUNK(_AudioConverterDispose) {
    Converter *conv = converterFor(c.args.u32());
    OSStatus status = AudioConverterDispose(conv->host);
    {
        std::lock_guard guard(convertersLock);
        converters.erase(conv->handle);
    }
    forgetHostHandle(conv->host);
    if (conv->scratch) c.heap.free(conv->scratch);
    delete conv;
    c.ret(uint32_t(status));
}

// OSStatus AudioConverterReset(AudioConverterRef)
B32_THUNK(_AudioConverterReset) { c.ret(uint32_t(AudioConverterReset(converterFor(c.args.u32())->host))); }

// OSStatus AudioConverterConvertBuffer(AudioConverterRef, UInt32 inSize, const void *in, UInt32 *ioOutSize,
// void *out): plain bytes both ways (for conversions with no change of rate).
B32_THUNK(_AudioConverterConvertBuffer) {
    Converter *conv = converterFor(c.args.u32());
    UInt32 inSize = c.args.u32();
    GuestAddr in = c.args.ptr(), ioOutSize = c.args.ptr(), out = c.args.ptr();
    UInt32 outSize = c.mem.read<uint32_t>(ioOutSize);
    OSStatus status = AudioConverterConvertBuffer(conv->host, inSize, in ? c.mem.ptr<void>(in) : nullptr, &outSize,
                                                  out ? c.mem.ptr<void>(out) : nullptr);
    c.mem.write<uint32_t>(ioOutSize, outSize);
    c.ret(uint32_t(status));
}

// OSStatus AudioConverterSetProperty(AudioConverterRef, AudioConverterPropertyID, UInt32 size, const void *)
// The properties games set (magic cookies, quality, channel maps) are plain bytes.
B32_THUNK(_AudioConverterSetProperty) {
    Converter *conv = converterFor(c.args.u32());
    AudioConverterPropertyID property = c.args.u32();
    UInt32 size = c.args.u32();
    GuestAddr data = c.args.ptr();
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, data ? size : 0, ga::converterPropertyLayout(property));
    c.ret(uint32_t(AudioConverterSetProperty(conv->host, property, size, data ? value.data() : nullptr)));
}

// OSStatus AudioConverterGetPropertyInfo(AudioConverterRef, AudioConverterPropertyID, UInt32 *size, Boolean *writable)
B32_THUNK(_AudioConverterGetPropertyInfo) {
    const uint32_t handle = c.args.u32();
    const AudioConverterPropertyID property = c.args.u32();
    const GuestAddr sizeOut = c.args.ptr(), writableOut = c.args.ptr();
    if (!handle) return c.ret(uint32_t(kAudio_ParamError));
    UInt32 size = 0;
    Boolean writable = false;
    const OSStatus status = AudioConverterGetPropertyInfo(converterFor(handle)->host, property, &size, &writable);
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, size);
    if (writableOut) c.mem.write<uint8_t>(writableOut, writable);
    c.ret(uint32_t(status));
}
// OSStatus AudioConverterGetProperty(AudioConverterRef, AudioConverterPropertyID, UInt32 *ioSize, void *)
B32_THUNK(_AudioConverterGetProperty) {
    uint32_t handle = c.args.u32();
    AudioConverterPropertyID property = c.args.u32();
    GuestAddr size = c.args.ptr(), data = c.args.ptr();
    if (!handle || !size || !data) return c.ret(uint32_t(kAudio_ParamError));
    UInt32 hostSize = c.mem.read<uint32_t>(size);
    ga::Layout layout = ga::converterPropertyLayout(property);
    std::vector<uint8_t> value = ga::copyIn(c.mem, data, hostSize, layout);
    OSStatus status = AudioConverterGetProperty(converterFor(handle)->host, property, &hostSize, value.data());
    if (status == noErr) ga::copyOut(c.mem, data, value, std::min<UInt32>(hostSize, UInt32(value.size())), layout);
    c.mem.write<uint32_t>(size, hostSize);
    c.ret(uint32_t(status));
}

// OSStatus AudioConverterFillBuffer(AudioConverterRef, AudioConverterInputDataProc, void *inUserData, UInt32
// *ioOutputDataSize, void *outOutputData), the call before AudioConverterFillComplexBuffer, for data without packet
// descriptions. The procedure is OSStatus (*)(AudioConverterRef, UInt32 *ioDataSize, void **outData, void *inUserData).
namespace {
OSStatus plainInput(AudioConverterRef, UInt32 *size, void **data, void *user) {
    auto *conv = static_cast<Converter *>(user);
    GuestMemory &mem = guestMemory();
    if (conv->scratchSize < 8) {
        if (conv->scratch) guestHeap().free(conv->scratch);
        conv->scratchSize = 8;
        conv->scratch = guestHeap().calloc(1, 8);
    }
    GuestAddr sizeOut = conv->scratch, dataOut = conv->scratch + 4;
    mem.write<uint32_t>(sizeOut, *size);
    mem.write<uint32_t>(dataOut, 0);
    auto status = OSStatus(Runtime::threadCpu().call(conv->proc, {conv->handle, sizeOut, dataOut, conv->userData}));
    GuestAddr bytes = mem.read<uint32_t>(dataOut);
    *size = mem.read<uint32_t>(sizeOut);
    *data = bytes ? mem.ptr<void>(bytes) : nullptr;
    return status;
}
}  // namespace
B32_THUNK(_AudioConverterFillBuffer) {
    Converter *conv = converterFor(c.args.u32());
    conv->proc = c.args.ptr();
    conv->userData = c.args.ptr();
    GuestAddr size = c.args.ptr(), out = c.args.ptr();
    UInt32 hostSize = c.mem.read<uint32_t>(size);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    OSStatus status = AudioConverterFillBuffer(conv->host, plainInput, conv, &hostSize, c.mem.ptr<void>(out));
#pragma clang diagnostic pop
    c.mem.write<uint32_t>(size, hostSize);
    c.ret(uint32_t(status));
}

// OSStatus AudioConverterFillComplexBuffer(AudioConverterRef, AudioConverterComplexInputDataProc,
//     void *inUserData, UInt32 *ioOutputDataPacketSize, AudioBufferList *outOutputData,
//     AudioStreamPacketDescription *outPacketDescription)
B32_THUNK(_AudioConverterFillComplexBuffer) {
    Converter *conv = converterFor(c.args.u32());
    conv->proc = c.args.ptr();
    conv->userData = c.args.ptr();
    GuestAddr packets = c.args.ptr(), list = c.args.ptr(), descriptions = c.args.ptr();
    uint32_t count = c.mem.read<uint32_t>(list);
    std::vector<uint8_t> storage(offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * std::max(count, 1u));
    auto *host = reinterpret_cast<AudioBufferList *>(storage.data());
    host->mNumberBuffers = count;
    for (uint32_t i = 0; i < count; i++) {
        GuestAddr b = list + 4 + i * 12, samples = c.mem.read<uint32_t>(b + 8);
        host->mBuffers[i] = {c.mem.read<uint32_t>(b), c.mem.read<uint32_t>(b + 4), samples ? c.mem.ptr<void>(samples) : nullptr};
    }
    UInt32 hostPackets = c.mem.read<uint32_t>(packets);
    std::vector<AudioStreamPacketDescription> out(descriptions ? hostPackets : 0);
    OSStatus status = AudioConverterFillComplexBuffer(conv->host, converterInput, conv, &hostPackets, host,
                                                      descriptions ? out.data() : nullptr);
    c.mem.write<uint32_t>(packets, hostPackets);
    if (descriptions) ga::writePacketDescriptions(c.mem, descriptions, out.data(), std::min<UInt32>(hostPackets, UInt32(out.size())));
    for (uint32_t i = 0; i < count; i++) c.mem.write<uint32_t>(list + 4 + i * 12 + 4, host->mBuffers[i].mDataByteSize);
    c.ret(uint32_t(status));
}

// OSStatus AudioFileStreamOpen(void *clientData, AudioFileStream_PropertyListenerProc,
//     AudioFileStream_PacketsProc, AudioFileTypeID hint, AudioFileStreamID *out)
// The two procs are guest code, called from inside AudioFileStreamParseBytes (forwarded, on the guest's own
// thread). MonoMac's AudioFileStream, which MonoGame's SoundEffect loads its sounds through (Solar 2's
// "Audio loading error", 9 Dec 2026). The stream's other calls are forwarded; its handle is hostHandle's.
namespace {
struct FileStream {
    GuestAddr clientData, propertyProc, packetsProc;
    uint32_t handle = 0;
};

void fileStreamProperty(void *data, AudioFileStreamID, AudioFileStreamPropertyID property,
                        AudioFileStreamPropertyFlags *flags) {
    auto *s = static_cast<FileStream *>(data);
    if (!s->propertyProc) return;
    GuestHeap &heap = guestHeap();
    GuestMemory &mem = guestMemory();
    GuestAddr guestFlags = heap.calloc(1, 4);
    mem.write<uint32_t>(guestFlags, flags ? *flags : 0);
    Runtime::threadCpu().call(s->propertyProc, {s->clientData, s->handle, property, guestFlags});
    if (flags) *flags = mem.read<uint32_t>(guestFlags);
    heap.free(guestFlags);
}

void fileStreamPackets(void *data, UInt32 bytes, UInt32 packets, const void *input,
                       AudioStreamPacketDescription *descriptions) {
    auto *s = static_cast<FileStream *>(data);
    if (!s->packetsProc) return;
    GuestHeap &heap = guestHeap();
    GuestMemory &mem = guestMemory();
    // The bytes are usually in the buffer the guest handed to AudioFileStreamParseBytes; a packet split over two
    // calls comes from the stream's own buffer, copied in.
    auto *p = static_cast<const uint8_t *>(input);
    bool inGuest = p >= mem.base() && p + bytes <= mem.base() + GuestMemory::kSize;
    GuestAddr guestInput = 0;
    if (input) {
        if (inGuest) {
            guestInput = mem.guestAddrOf(input);
        } else {
            guestInput = heap.calloc(1, std::max<UInt32>(bytes, 1));
            mem.copyIn(guestInput, input, bytes);
        }
    }
    GuestAddr guestDescriptions = 0;
    if (descriptions && packets) {
        guestDescriptions = heap.calloc(packets, 16);
        ga::writePacketDescriptions(mem, guestDescriptions, descriptions, packets);
    }
    Runtime::threadCpu().call(s->packetsProc, {s->clientData, bytes, packets, guestInput, guestDescriptions});
    if (guestDescriptions) heap.free(guestDescriptions);
    if (input && !inGuest) heap.free(guestInput);
}
}  // namespace

B32_THUNK(_AudioFileStreamOpen) {
    auto *s = new FileStream{};
    s->clientData = c.args.ptr();
    s->propertyProc = c.args.ptr();
    s->packetsProc = c.args.ptr();
    AudioFileTypeID hint = c.args.u32();
    GuestAddr out = c.args.ptr();
    AudioFileStreamID stream = nullptr;
    OSStatus status = AudioFileStreamOpen(s, fileStreamProperty, fileStreamPackets, hint, &stream);
    if (status != noErr) {
        delete s;
        c.ret(uint32_t(status));
        return;
    }
    s->handle = hostHandle(stream);
    if (out) c.mem.write<uint32_t>(out, s->handle);
    c.ret(0);
}
