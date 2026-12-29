// The Sound Manager's sampled-sound channels, which HIToolbox's 64-bit side doesn't have, on AudioQueue.
//
// A channel is the guest's SndChannel (its callBack and userInfo where the guest reads them) and a host
// queue behind it. bufferCmd converts the sound header's samples into a queue buffer; callBackCmd calls
// the channel's callback once the buffers queued before it are nearly played, as the hardware had taken
// them, so a game that streams a buffer at a time from its callback (Halo's mixer, 550 frames at a
// time) keeps a short pipeline full instead of starving between buffers. Commands that change how the
// channel plays (volume, rate) take effect at once; quietCmd and flushCmd drop what hasn't played.
//
// Sample data is copied when its bufferCmd is taken, in the header's own format: 8-bit offset binary or
// 16-bit, which a program writes in its own byte order, little-endian on i386 and big-endian on PowerPC ('twos'
// and 'sowt' in a compressed header say which).

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/thunks/Thunks.h"

#include <AudioToolbox/AudioToolbox.h>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <deque>
#include <mutex>
#include <unordered_map>
#include <vector>
#include <unistd.h>

using namespace b32;

namespace {

constexpr uint16_t kClockComponentCmd = 50, kGetClockComponentCmd = 51;
constexpr uint16_t kQuietCmd = 3, kFlushCmd = 4, kReInitCmd = 5, kCallBackCmd = 13, kAvailableCmd = 24, kVersionCmd = 25,
                   kVolumeCmd = 46, kGetVolumeCmd = 47, kSoundCmd = 80, kBufferCmd = 81, kRateCmd = 82, kGetRateCmd = 85,
                   kRateMultiplierCmd = 86, kGetRateMultiplierCmd = 87;
constexpr uint8_t kStdSH = 0x00, kExtSH = 0xFF, kCmpSH = 0xFE;
constexpr uint32_t kChannelSize = 1060;  // SndChannel with its standard 128-command queue
constexpr uint32_t kCallBackOffset = 8;
constexpr uint32_t kLead = 3;  // buffers that may be queued ahead of a callback still to come
// The SndChannel's own command queue (Sound.h): qLength 30, qHead 32, qTail 34, queue[128] of 8-byte SndCommands at
// 36. A program may put commands into it itself, as classic programs could: Director 8's IMLLib double-buffers on
// Carbon by having its callback put the next bufferCmd and callBackCmd at the queue's head (qHead moved back one
// entry each, -1 standing for empty, qTail where an empty queue starts). Bridge32 keeps the queue empty, qHead -1
// and qTail at its middle, and carries out what a callback put there once it returns (takeGuestQueue).
constexpr uint32_t kQLengthOffset = 30, kQHeadOffset = 32, kQTailOffset = 34, kQueueOffset = 36;
constexpr int16_t kQueueMiddle = 64;
constexpr int32_t kBadChannel = -205, kBadFormat = -206;

GuestMemory &memory() { return objc::Bridge::shared()->runtime().mem(); }

struct Format {
    double rate = 0;
    uint32_t channels = 0;
    bool operator==(const Format &) const = default;
};

struct Channel {
    GuestAddr guest = 0;
    bool ownsMemory = false;
    // `lock` keeps the bookkeeping (generation, counts, callbacks), and is all the queue's own callback (bufferDone)
    // takes. `queueLock` is held by whatever waits on the queue (AudioQueueReset, AudioQueueDispose with immediate,
    // which wait for its callbacks) or gives it buffers, and never while waiting for `lock`'s holder: holding `lock`
    // across AudioQueueReset deadlocked against bufferDone until AudioToolbox's own wait gave up, seconds later
    // (Nanosaur 2 froze for about ten seconds at a time in play, its quietCmd in AudioQueueReset). `queue` changes
    // only with both held.
    std::mutex lock, queueLock;
    AudioQueueRef queue = nullptr;
    Format format;
    uint64_t enqueued = 0, completed = 0;  // buffers given to the queue, and played
    uint32_t generation = 0;               // bumped by quietCmd and flushCmd: older buffers don't count
    struct Pending {
        uint64_t after;  // the buffers queued before it
        uint16_t cmd;
        int16_t param1;
        uint32_t param2;
    };
    uint32_t stops = 0;                    // quietCmds and flushCmds alone
    std::deque<Pending> callbacks;
    std::deque<Pending> *taken = nullptr;  // where takeGuestQueue's callBackCmds go, on the thread `takingQueue` is set
    bool firing = false;  // a callback is running or about to, on `calls`: the next is chosen after it returns
    float volume = 1, pan = 0, rate = 1;
    dispatch_queue_t calls = dispatch_queue_create("b32.soundmanager", DISPATCH_QUEUE_SERIAL);
    GuestAddr scratch = 0;  // the SndCommand a callback gets
    GuestAddr doubleHeader = 0;  // SndPlayDoubleBuffer's SndDoubleBufferHeader, while it plays
};

std::mutex channelsLock;
std::unordered_map<GuestAddr, Channel *> channels;

Channel *channelAt(GuestAddr guest) {
    std::lock_guard guard(channelsLock);
    auto it = channels.find(guest);
    return it == channels.end() ? nullptr : it->second;
}

struct Tag {
    Channel *channel;
    uint32_t generation;
    int doubleBuffer = -1;  // SndPlayDoubleBuffer's buffer (0 or 1) this was, to be refilled once played
};

void refillDouble(Channel *ch, int index, uint32_t generation);

void applyControls(Channel *ch) {
    if (!ch->queue) return;
    AudioQueueSetParameter(ch->queue, kAudioQueueParam_Volume, ch->volume);
    AudioQueueSetParameter(ch->queue, kAudioQueueParam_Pan, ch->pan);
    AudioQueueSetParameter(ch->queue, kAudioQueueParam_PlayRate, std::clamp(ch->rate, 0.5f, 2.0f));
}

void fireDue(Channel *ch);

void bufferDone(void *data, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    auto *tag = static_cast<Tag *>(buffer->mUserData);
    Channel *ch = tag->channel;
    bool current;
    {
        std::lock_guard guard(ch->lock);
        current = tag->generation == ch->generation;
        if (current) ch->completed++;
    }
    int index = tag->doubleBuffer;
    uint32_t generation = tag->generation;
    delete tag;
    AudioQueueFreeBuffer(queue, buffer);
    if (current && index >= 0) refillDouble(ch, index, generation);
    if (current) fireDue(ch);
}

OSErr doCommand(Channel *ch, GuestAddr command, bool immediate);
thread_local Channel *takingQueue = nullptr;  // the channel whose guest queue this thread carries out

// Carries out the commands the guest put into the channel's own queue (in order, from qHead to qTail) and empties it.
// They come before the callbacks still pending, which wait for the buffers they queue.
// With `stops` no longer the channel's, a quietCmd or flushCmd came since the callback began and drops them.
void takeGuestQueue(Channel *ch, uint32_t stops) {
    GuestMemory &mem = memory();
    int16_t head = mem.read<int16_t>(ch->guest + kQHeadOffset), tail = mem.read<int16_t>(ch->guest + kQTailOffset);
    int16_t length = mem.read<int16_t>(ch->guest + kQLengthOffset);
    if (head < 0 || length <= 0 || head >= length || head == tail) return;
    // The callbacks from this queue go in front of all others, those another thread queues meanwhile too: a marker that the
    // program put after its sound ran in the middle of it otherwise (Sveerz).
    std::deque<Channel::Pending> first;
    auto stopped = [&] {
        std::lock_guard guard(ch->lock);
        return ch->stops != stops;
    };
    takingQueue = ch;
    ch->taken = &first;
    for (int16_t i = head, n = 0; i != tail && n < length && !stopped(); i = int16_t((i + 1) % length), n++)
        doCommand(ch, ch->guest + kQueueOffset + 8 * uint32_t(i), false);
    takingQueue = nullptr;
    ch->taken = nullptr;
    mem.write<int16_t>(ch->guest + kQHeadOffset, -1);
    mem.write<int16_t>(ch->guest + kQTailOffset, kQueueMiddle);
    std::lock_guard guard(ch->lock);
    for (Channel::Pending &w : ch->callbacks) w.after = std::max(w.after, ch->enqueued);
    if (ch->stops == stops) ch->callbacks.insert(ch->callbacks.begin(), first.begin(), first.end());
}

// Calls the callbacks whose buffers are nearly played, in order, one at a time on the channel's own thread: each
// may put commands into the channel's queue, which go before the rest.
void fireDue(Channel *ch) {
    Channel::Pending p;
    uint32_t stops;
    {
        std::lock_guard guard(ch->lock);
        stops = ch->stops;
        if (ch->firing || ch->callbacks.empty() || ch->callbacks.front().after >= ch->completed + kLead) return;
        p = ch->callbacks.front();
        ch->callbacks.pop_front();
        ch->firing = true;
    }
    dispatch_async(ch->calls, ^{
        GuestMemory &mem = memory();
        bool current;
        {
            std::lock_guard guard(ch->lock);
            current = ch->stops == stops;
        }
        if (GuestAddr proc = current ? mem.read<uint32_t>(ch->guest + kCallBackOffset) : 0) {
            mem.write<uint16_t>(ch->scratch, p.cmd);
            mem.write<int16_t>(ch->scratch + 2, p.param1);
            mem.write<uint32_t>(ch->scratch + 4, p.param2);
            static const bool trace = getenv("B32_TRACE_SOUND") != nullptr;
            if (trace) log("Sound Manager: callback 0x%08x(0x%08x, 0x%08x { %u, %d, 0x%08x })", proc, ch->guest, ch->scratch,
                           p.cmd, p.param1, mem.read<uint32_t>(ch->scratch + 4));
            Runtime::threadCpu().call(proc, {ch->guest, ch->scratch});
            takeGuestQueue(ch, stops);
        }
        {
            std::lock_guard guard(ch->lock);
            ch->firing = false;
        }
        fireDue(ch);
    });
}

// Makes the channel's queue play `format`, starting it afresh if it played another. With `queueLock` held and
// `lock` not: the old queue is disposed with `lock` free for its callbacks.
bool ensureQueue(Channel *ch, Format format) {
    if (ch->queue && ch->format == format) return true;
    if (ch->queue) {
        AudioQueueRef old;
        {
            std::lock_guard guard(ch->lock);
            old = ch->queue;
            ch->queue = nullptr;
            ch->generation++;
            ch->completed = ch->enqueued;
        }
        AudioQueueDispose(old, true);
    }
    AudioStreamBasicDescription asbd{};
    asbd.mSampleRate = format.rate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    asbd.mChannelsPerFrame = format.channels;
    asbd.mBitsPerChannel = 16;
    asbd.mBytesPerFrame = asbd.mBytesPerPacket = 2 * format.channels;
    asbd.mFramesPerPacket = 1;
    AudioQueueRef fresh = nullptr;
    if (AudioQueueNewOutput(&asbd, bufferDone, ch, nullptr, nullptr, 0, &fresh) != noErr) return false;
    // Varispeed, so rateCmd and rateMultiplierCmd change the pitch with the speed, as they did.
    UInt32 on = 1, varispeed = kAudioQueueTimePitchAlgorithm_Varispeed;
    AudioQueueSetProperty(fresh, kAudioQueueProperty_EnableTimePitch, &on, sizeof on);
    AudioQueueSetProperty(fresh, kAudioQueueProperty_TimePitchAlgorithm, &varispeed, sizeof varispeed);
    {
        std::lock_guard guard(ch->lock);
        ch->queue = fresh;
        ch->format = format;
        applyControls(ch);
    }
    AudioQueueStart(fresh, nullptr);
    return true;
}

OSErr enqueueSamples(Channel *ch, Format format, GuestAddr samples, uint32_t frames, uint32_t bits, bool bigEndian,
                     bool unsignedSamples, int doubleBuffer, const std::vector<int16_t> *decoded = nullptr);

// IMA 4:1 ('ima4'), as QuickTime has it: each packet has 34 bytes for each channel, one channel after another, for 64
// frames. The first two bytes, big-endian, have the sample to start from (its top nine bits) and the step's index (the
// low seven), and the other 32 have two 4-bit codes each, the low one first.
std::vector<int16_t> decodeIMA4(const uint8_t *in, uint32_t packets, uint32_t channels) {
    static const int steps[89] = {
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107,
        118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963,
        1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894,
        6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794,
        32767};
    static const int moves[8] = {-1, -1, -1, -1, 2, 4, 6, 8};
    std::vector<int16_t> out(size_t(packets) * 64 * channels);
    for (uint32_t packet = 0; packet < packets; packet++)
        for (uint32_t channel = 0; channel < channels; channel++, in += 34) {
            int head = in[0] << 8 | in[1], sample = int16_t(head & 0xFF80), index = std::min(head & 0x7F, 88);
            for (uint32_t i = 0; i < 64; i++) {
                int code = i & 1 ? in[2 + i / 2] >> 4 : in[2 + i / 2] & 15, step = steps[index];
                int change = step >> 3;
                if (code & 1) change += step >> 2;
                if (code & 2) change += step >> 1;
                if (code & 4) change += step;
                sample = std::clamp(code & 8 ? sample - change : sample + change, -32768, 32767);
                index = std::clamp(index + moves[code & 7], 0, 88);
                out[(size_t(packet) * 64 + i) * channels + channel] = int16_t(sample);
            }
        }
    return out;
}

// bufferCmd: the header's samples, as 16-bit native integers, onto the channel's queue.
OSErr playBuffer(Channel *ch, GuestAddr header) {
    GuestMemory &mem = memory();
    GuestAddr samples = mem.read<uint32_t>(header);
    uint8_t encode = mem.read<uint8_t>(header + 20);
    Format format;
    format.rate = mem.read<uint32_t>(header + 8) / 65536.0;
    uint32_t frames, bits = 8;
    bool bigEndian = false, unsignedSamples = false;
    if (encode == kStdSH) {
        format.channels = 1;
        frames = mem.read<uint32_t>(header + 4);
        unsignedSamples = true;
        if (!samples) samples = header + 22;
    } else if (encode == kExtSH || encode == kCmpSH) {
        format.channels = mem.read<uint32_t>(header + 4);
        frames = mem.read<uint32_t>(header + 22);
        bits = mem.read<uint16_t>(header + (encode == kExtSH ? 48 : 62));
        if (!samples) samples = header + 64;
        if (encode == kCmpSH) {
            uint32_t type = mem.read<uint32_t>(header + 40);
            int16_t compression = mem.read<int16_t>(header + 56);
            // The header counts packets. Bubble Trouble X has its music so, with the identifier fixedCompression.
            if (type == 'ima4') {
                if (!format.channels || format.channels > 8 || frames > 1u << 24) return kBadFormat;
                std::vector<int16_t> decoded = decodeIMA4(mem.ptr<const uint8_t>(samples), frames, format.channels);
                return enqueueSamples(ch, format, 0, frames * 64, 16, false, false, -1, &decoded);
            }
            if (compression != 0 && compression != -1) {  // notCompressed, fixedCompression
                static bool warned = false;
                if (!warned) log("Sound Manager: compressed sound (id %d) isn't played", compression), warned = true;
                return kBadFormat;
            }
            bigEndian = type == 'twos' || (type == 'NONE' && bits == 16);
            unsignedSamples = type == 'raw ' || (type == 'NONE' && bits == 8);
        } else {
            unsignedSamples = bits == 8;
#if defined(B32_GUEST_BIG_ENDIAN)
            bigEndian = bits == 16;  // the guest's own order, big-endian on PowerPC
#endif
        }
    } else {
        return kBadFormat;
    }
    return enqueueSamples(ch, format, samples, frames, bits, bigEndian, unsignedSamples, -1);
}

// `decoded`, or `frames` frames of samples at `samples`, onto the channel's queue as 16-bit native integers; `doubleBuffer` is
// SndPlayDoubleBuffer's buffer they came from, or -1.
OSErr enqueueSamples(Channel *ch, Format format, GuestAddr samples, uint32_t frames, uint32_t bits, bool bigEndian,
                     bool unsignedSamples, int doubleBuffer, const std::vector<int16_t> *decoded) {
    GuestMemory &mem = memory();
    if (!format.channels || format.channels > 8 || !(bits == 8 || bits == 16) || format.rate <= 0) return kBadFormat;
    if (!frames) return noErr;
    std::lock_guard queueGuard(ch->queueLock);
    if (!ensureQueue(ch, format)) return kBadFormat;
    uint32_t count = frames * format.channels, bytes = count * 2;
    AudioQueueBufferRef buffer = nullptr;
    if (AudioQueueAllocateBuffer(ch->queue, bytes, &buffer) != noErr) return kBadFormat;
    auto *out = static_cast<int16_t *>(buffer->mAudioData);
    if (decoded) {
        std::memcpy(out, decoded->data(), bytes);
    } else if (bits == 16) {
        std::memcpy(out, mem.ptr<const uint8_t>(samples), bytes);  // as bytes: the order is settled below
        if (bigEndian)
            for (uint32_t i = 0; i < count; i++) out[i] = int16_t(__builtin_bswap16(uint16_t(out[i])));
    } else {
        std::vector<uint8_t> raw(count);
        std::memcpy(raw.data(), mem.ptr<const uint8_t>(samples), count);
        for (uint32_t i = 0; i < count; i++)
            out[i] = int16_t((unsignedSamples ? int(raw[i]) - 128 : int(int8_t(raw[i]))) << 8);
    }
    buffer->mAudioDataByteSize = bytes;
    std::lock_guard guard(ch->lock);
    buffer->mUserData = new Tag{ch, ch->generation, doubleBuffer};
    if (AudioQueueEnqueueBuffer(ch->queue, buffer, 0, nullptr) != noErr) {
        delete static_cast<Tag *>(buffer->mUserData);
        AudioQueueFreeBuffer(ch->queue, buffer);
        return kBadFormat;
    }
    ch->enqueued++;
    return noErr;
}

// SndPlayDoubleBuffer. SndDoubleBufferHeader: dbhNumChannels 0, dbhSampleSize 2, dbhCompressionID 4,
// dbhPacketSize 6, dbhSampleRate 8 (Fixed), dbhBufferPtr[2] 12 and 16, dbhDoubleBack 20. SndDoubleBuffer:
// dbNumFrames 0, dbFlags 4 (dbBufferReady 1, dbLastBuffer 4), dbUserInfo 8, dbSoundData 16. A buffer the program
// has marked ready is queued; once played, its ready flag is cleared and the program's doubleBack(chan, buffer)
// called to fill it again, and it is queued again if marked ready (unless it was the last). Uncompressed only;
// 8-bit samples offset binary, 16-bit in the guest's own order.
constexpr uint32_t kDbBufferReady = 1, kDbLastBuffer = 4;

OSErr queueDouble(Channel *ch, int index) {
    GuestMemory &mem = memory();
    GuestAddr header = ch->doubleHeader;
    if (!header) return noErr;
    GuestAddr buffer = mem.read<uint32_t>(header + 12 + 4 * index);
    if (!buffer || !(mem.read<uint32_t>(buffer + 4) & kDbBufferReady)) return noErr;
    Format format;
    format.channels = uint32_t(mem.read<int16_t>(header));
    format.rate = mem.read<uint32_t>(header + 8) / 65536.0;
    uint32_t bits = uint32_t(mem.read<int16_t>(header + 2));
    bool bigEndian = false;
#if defined(B32_GUEST_BIG_ENDIAN)
    bigEndian = bits == 16;
#endif
    return enqueueSamples(ch, format, buffer + 16, mem.read<uint32_t>(buffer), bits, bigEndian, bits == 8, index);
}

void refillDouble(Channel *ch, int index, uint32_t generation) {
    dispatch_async(ch->calls, ^{
        GuestMemory &mem = memory();
        GuestAddr header;
        {
            std::lock_guard guard(ch->lock);
            if (generation != ch->generation) return;
            header = ch->doubleHeader;
        }
        if (!header) return;
        GuestAddr buffer = mem.read<uint32_t>(header + 12 + 4 * index);
        uint32_t flags = mem.read<uint32_t>(buffer + 4);
        if (flags & kDbLastBuffer) return;
        mem.write<uint32_t>(buffer + 4, flags & ~kDbBufferReady);
        if (GuestAddr proc = mem.read<uint32_t>(header + 20)) Runtime::threadCpu().call(proc, {ch->guest, buffer});
        {
            std::lock_guard guard(ch->lock);
            if (generation != ch->generation) return;
        }
        queueDouble(ch, index);
    });
}

// What hasn't played is dropped; callbacks still to come don't come. The queue is reset with `lock` free: the reset
// waits for the queue's callbacks, which take it.
void silence(Channel *ch) {
    memory().write<int16_t>(ch->guest + kQHeadOffset, -1);  // the guest's own queue is emptied too
    std::lock_guard queueGuard(ch->queueLock);
    {
        std::lock_guard guard(ch->lock);
        ch->callbacks.clear();
        ch->generation++;
        ch->stops++;
        ch->completed = ch->enqueued;
    }
    if (ch->queue) {
        AudioQueueReset(ch->queue);
        AudioQueueStart(ch->queue, nullptr);
    }
}

OSErr doCommand(Channel *ch, GuestAddr command, bool immediate) {
    GuestMemory &mem = memory();
    uint16_t cmd = mem.read<uint16_t>(command);
    int16_t param1 = mem.read<int16_t>(command + 2);
    uint32_t param2 = mem.read<uint32_t>(command + 4);
    static const bool trace = getenv("B32_TRACE_SOUND") != nullptr;
    if (trace) log("Sound Manager: command %u (%d, 0x%08x)%s on 0x%08x", cmd, param1, param2, immediate ? ", at once" : "", ch->guest);
    switch (cmd) {
    case kBufferCmd:
    case kSoundCmd:
        return playBuffer(ch, param2);
    case kCallBackCmd: {
        if (immediate) {  // run now, in the guest's own call
            std::lock_guard guard(ch->lock);
            ch->callbacks.push_front({0, cmd, param1, param2});
        } else {
            std::lock_guard guard(ch->lock);
            (takingQueue == ch && ch->taken ? *ch->taken : ch->callbacks).push_back({ch->enqueued, cmd, param1, param2});
        }
        fireDue(ch);
        return noErr;
    }
    case kQuietCmd:
    case kFlushCmd:
        silence(ch);
        return noErr;
    case kVolumeCmd: {  // left in the low word, right in the high, 0x100 each at full volume
        float left = (param2 & 0xffff) / 256.0f, right = (param2 >> 16) / 256.0f;
        std::lock_guard guard(ch->lock);
        ch->volume = std::min(std::max(left, right), 1.0f);
        ch->pan = left + right > 0 ? (right - left) / (left + right) : 0;
        applyControls(ch);
        return noErr;
    }
    case kGetVolumeCmd: {
        std::lock_guard guard(ch->lock);
        uint32_t left = uint32_t(std::lround(ch->volume * (1 - std::max(ch->pan, 0.0f)) * 256));
        uint32_t right = uint32_t(std::lround(ch->volume * (1 + std::min(ch->pan, 0.0f)) * 256));
        if (param2) mem.write<uint32_t>(param2, right << 16 | left);
        return noErr;
    }
    case kRateCmd:
    case kRateMultiplierCmd: {  // Fixed: 1.0 plays at the sound's own rate
        std::lock_guard guard(ch->lock);
        ch->rate = param2 ? param2 / 65536.0f : 1.0f;
        applyControls(ch);
        return noErr;
    }
    case kGetRateCmd:
    case kGetRateMultiplierCmd: {
        std::lock_guard guard(ch->lock);
        if (param2) mem.write<uint32_t>(param2, uint32_t(std::lround(ch->rate * 65536)));
        return noErr;
    }
    case kVersionCmd:
        if (param2) mem.write<uint32_t>(param2, 0x00030000);
        return noErr;
    case kClockComponentCmd:
    case kGetClockComponentCmd:  // a channel's clock component: none here, and MacMAME then times by the processor's
        return -200;  // noHardwareErr
    case kAvailableCmd:
    case kReInitCmd:
    default:
        return noErr;
    }
}

}  // namespace

// OSErr SndNewChannel(SndChannelPtr *chan, short synth, long init, SndCallBackUPP userRoutine)
B32_THUNK(_SndNewChannel) {
    GuestAddr out = c.args.ptr();
    c.args.u32();
    c.args.u32();
    GuestAddr routine = c.args.ptr();
    auto *ch = new Channel;
    ch->guest = c.mem.read<uint32_t>(out);
    if (!ch->guest) {
        ch->guest = c.heap.calloc(1, kChannelSize);
        ch->ownsMemory = true;
        c.mem.write<uint32_t>(out, ch->guest);
    }
    c.mem.write<uint32_t>(ch->guest + kCallBackOffset, routine);
    c.mem.write<int16_t>(ch->guest + kQLengthOffset, 128);
    c.mem.write<int16_t>(ch->guest + kQHeadOffset, -1);
    c.mem.write<int16_t>(ch->guest + kQTailOffset, kQueueMiddle);
    ch->scratch = c.heap.calloc(1, 8);
    std::lock_guard guard(channelsLock);
    channels[ch->guest] = ch;
    c.ret(0);
}
// OSErr SndDisposeChannel(SndChannelPtr, Boolean quietNow): what's queued is dropped either way.
B32_THUNK(_SndDisposeChannel) {
    GuestAddr guest = c.args.ptr();
    Channel *ch;
    {
        std::lock_guard guard(channelsLock);
        auto it = channels.find(guest);
        if (it == channels.end()) return c.ret(uint32_t(kBadChannel));
        ch = it->second;
        channels.erase(it);
    }
    {
        std::lock_guard guard(ch->lock);
        ch->doubleHeader = 0;
    }
    silence(ch);
    dispatch_sync(ch->calls, ^{});  // a callback already on its way finishes first
    if (ch->queue) AudioQueueDispose(ch->queue, true);
    if (ch->ownsMemory) c.heap.free(ch->guest);
    c.heap.free(ch->scratch);
    // The channel itself is kept: a buffer the queue already finished may still name it.
    c.ret(0);
}
// OSErr SndDoCommand(SndChannelPtr, const SndCommand *, Boolean noWait) and SndDoImmediate(chan, cmd)
B32_THUNK(_SndDoCommand) {
    Channel *ch = channelAt(c.args.ptr());
    GuestAddr command = c.args.ptr();
    c.ret(uint32_t(ch ? doCommand(ch, command, false) : kBadChannel));
}
B32_THUNK(_SndDoImmediate) {
    Channel *ch = channelAt(c.args.ptr());
    GuestAddr command = c.args.ptr();
    c.ret(uint32_t(ch ? doCommand(ch, command, true) : kBadChannel));
}
// OSErr SndChannelStatus(SndChannelPtr, short length, SCStatus *): busy while anything is left to play.
// SCStatus: scStartTime 0, scEndTime 4, scCurrentTime 8, scChannelBusy 12, scChannelDisposed 13,
// scChannelPaused 14, scUnused 15, scChannelAttributes 16, scCPULoad 20.
B32_THUNK(_SndChannelStatus) {
    Channel *ch = channelAt(c.args.ptr());
    int16_t length = int16_t(c.args.u32());
    GuestAddr status = c.args.ptr();
    if (!status || length <= 0) return c.ret(0);
    std::vector<uint8_t> zeros(size_t(length), 0);
    c.mem.copyIn(status, zeros.data(), zeros.size());
    if (ch && length > 12) {
        std::lock_guard guard(ch->lock);
        c.mem.write<uint8_t>(status + 12, ch->enqueued > ch->completed || !ch->callbacks.empty());
    }
    c.ret(0);
}
// OSErr SndPlay(SndChannelPtr, SndListHandle, Boolean async): a format 1 or 2 'snd ' resource's first bufferCmd or
// soundCmd with a header in the resource (the command's top bit set, param2 the header's offset), played through
// bufferCmd's path. A resource read from a file is big-endian and one made in memory (PutMovieIntoTypedHandle) is in
// the guest's order; the format word (1 or 2) tells which. A swapped header is rewritten as a compressed header (cmpSH)
// in the guest's order whose format ('twos', 'raw ') gives the samples' order. With no channel one is made for the
// sound and kept. Without async the call returns once the sound has played (Inside Macintosh: Sound, 2-152).
namespace {
Channel *soundPlayChannel(Call &c) {
    static Channel *shared = nullptr;
    if (shared) return shared;
    auto *ch = new Channel;
    ch->guest = c.heap.calloc(1, kChannelSize);
    ch->ownsMemory = true;
    c.mem.write<int16_t>(ch->guest + kQLengthOffset, 128);
    c.mem.write<int16_t>(ch->guest + kQHeadOffset, -1);
    c.mem.write<int16_t>(ch->guest + kQTailOffset, kQueueMiddle);
    ch->scratch = c.heap.calloc(1, 8);
    std::lock_guard guard(channelsLock);
    channels[ch->guest] = ch;
    return shared = ch;
}
}  // namespace
B32_THUNK(_SndPlay) {
    GuestAddr chanAddr = c.args.ptr(), handle = c.args.ptr();
    bool async = c.args.u32() & 0xff;
    GuestAddr data = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!data) return c.ret(uint32_t(int32_t(-50)));
    uint16_t format = c.mem.read<uint16_t>(data);
    bool swapped = false;
    if (format != 1 && format != 2) {
        format = __builtin_bswap16(format);
        swapped = true;
        if (format != 1 && format != 2) return c.ret(uint32_t(kBadFormat));
    }
    auto r16 = [&](GuestAddr a) { uint16_t v = c.mem.read<uint16_t>(a); return swapped ? __builtin_bswap16(v) : v; };
    auto r32 = [&](GuestAddr a) { uint32_t v = c.mem.read<uint32_t>(a); return swapped ? __builtin_bswap32(v) : v; };
    GuestAddr at = data + 2;
    if (format == 1) at += 2 + 6 * r16(data + 2);  // the modifiers
    else at += 2;                                   // refCount
    uint16_t commands = r16(at);
    GuestAddr header = 0;
    for (uint16_t i = 0; i < commands && !header; i++) {
        GuestAddr cmd = at + 2 + 8 * i;
        uint16_t number = r16(cmd);
        if ((number & 0x7fff) == kBufferCmd || (number & 0x7fff) == kSoundCmd)
            header = number & 0x8000 ? data + r32(cmd + 4) : r32(cmd + 4);
    }
    if (!header) return c.ret(uint32_t(kBadFormat));
    Channel *ch = chanAddr ? channelAt(chanAddr) : soundPlayChannel(c);
    if (!ch) return c.ret(uint32_t(kBadChannel));
    GuestAddr scratch = 0;
    if (swapped) {
        uint8_t encode = c.mem.read<uint8_t>(header + 20);
        GuestAddr samples = r32(header);
        uint32_t channelsCount = 1, frames, bits = 8, type = 'raw ';
        int16_t compression = 0;
        if (encode == kStdSH) {
            frames = r32(header + 4);
            if (!samples) samples = header + 22;
        } else if (encode == kExtSH || encode == kCmpSH) {
            channelsCount = r32(header + 4);
            frames = r32(header + 22);
            bits = r16(header + (encode == kExtSH ? 48 : 62));
            if (!samples) samples = header + 64;
            if (encode == kCmpSH) type = r32(header + 40), compression = int16_t(r16(header + 56));
            else type = bits == 16 ? 'twos' : 'raw ';
        } else {
            return c.ret(uint32_t(kBadFormat));
        }
        scratch = c.heap.calloc(1, 64);
        c.mem.write<uint32_t>(scratch, samples);
        c.mem.write<uint32_t>(scratch + 4, channelsCount);
        c.mem.write<uint32_t>(scratch + 8, r32(header + 8));
        c.mem.write<uint8_t>(scratch + 20, kCmpSH);
        c.mem.write<uint32_t>(scratch + 22, frames);
        c.mem.write<uint32_t>(scratch + 40, type);
        c.mem.write<int16_t>(scratch + 56, compression);
        c.mem.write<uint16_t>(scratch + 62, uint16_t(bits));
        header = scratch;
    }
    OSErr error = playBuffer(ch, header);
    if (scratch) c.heap.free(scratch);
    static const bool trace = getenv("B32_TRACE_SOUND") != nullptr;
    if (trace) log("Sound Manager: SndPlay of a format %d 'snd '%s on 0x%08x -> %d", format, swapped ? " (big-endian)" : "", ch->guest, error);
    if (error == noErr && !async)
        for (int waited = 0; waited < 6000; waited++) {  // at most a minute
            {
                std::lock_guard guard(ch->lock);
                if (ch->completed >= ch->enqueued) break;
            }
            usleep(10000);
        }
    c.ret(uint32_t(int32_t(error)));
}
// OSErr SetupSndHeader(SndListHandle, short numChannels, UnsignedFixed sampleRate, short sampleSize,
// OSType compressionType, short baseNote, unsigned long numBytes, short *headerLen) (Inside Macintosh: Sound, "Sound
// Input Manager Reference"; Sound.h): a format 1 'snd ' resource written into the handle, which is not resized. It has
// one modifier (sampledSynth, its init 0, which no page gives), one bufferCmd with dataOffsetFlag pointing at the
// header at 20, and the header: a SoundHeader for 'NONE' mono 8-bit, an ExtSoundHeader for other 'NONE' sound, and a
// CmpSoundHeader for any other compression type. headerLen is where the samples go. Laser Dolphin builds its sounds
// so, and with 0 for an answer played nothing and later read unmapped memory.
B32_THUNK(_SetupSndHeader) {
    GuestAddr handle = c.args.ptr();
    int16_t channels = int16_t(c.args.u32());
    uint32_t rate = c.args.u32();
    int16_t sampleSize = int16_t(c.args.u32());
    uint32_t compression = c.args.u32();
    int16_t baseNote = int16_t(c.args.u32());
    uint32_t bytes = c.args.u32();
    GuestAddr lengthOut = c.args.ptr();
    GuestAddr data = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!data) return c.ret(uint32_t(int32_t(-50)));
    uint8_t encode = compression != 'NONE' ? kCmpSH : (channels == 1 && sampleSize == 8) ? kStdSH : kExtSH;
    uint32_t length = 20 + (encode == kStdSH ? 22 : 64);
    std::memset(c.mem.ptr<uint8_t>(data), 0, length);
    c.mem.write<uint16_t>(data, 1);                   // format
    c.mem.write<uint16_t>(data + 2, 1);               // numModifiers
    c.mem.write<uint16_t>(data + 4, 5);               // modNumber: sampledSynth
    c.mem.write<uint16_t>(data + 10, 1);              // numCommands
    c.mem.write<uint16_t>(data + 12, kBufferCmd | 0x8000);  // bufferCmd, dataOffsetFlag
    c.mem.write<uint32_t>(data + 16, 20);             // param2: the header's offset
    GuestAddr header = data + 20;
    c.mem.write<uint32_t>(header + 8, rate);
    c.mem.write<uint8_t>(header + 20, encode);
    c.mem.write<uint8_t>(header + 21, uint8_t(baseNote));
    if (encode == kStdSH) {
        c.mem.write<uint32_t>(header + 4, bytes);  // length
    } else {
        c.mem.write<uint32_t>(header + 4, uint32_t(std::max<int16_t>(channels, 1)));
        // numFrames, for samples of the size given; left 0 for MAC3, MAC6 and other packed formats, whose frames
        // per byte no page here gives.
        uint32_t frameBytes = uint32_t(std::max<int16_t>(channels, 1)) * uint32_t(std::max<int16_t>(sampleSize, 8) / 8);
        bool packed = compression == 'MAC3' || compression == 'MAC6' || compression == 'ima4';
        c.mem.write<uint32_t>(header + 22, packed ? 0 : bytes / frameBytes);
        // AIFFSampleRate, an 80-bit extended: the sign and exponent (bias 16383), then the mantissa with its integer bit.
        double hz = rate / 65536.0;
        if (hz > 0) {
            int exponent = 0;
            double fraction = std::frexp(hz, &exponent);  // hz = fraction * 2^exponent, fraction in [0.5, 1)
            c.mem.write<uint16_t>(header + 26, uint16_t(exponent - 1 + 16383));
            c.mem.write<uint32_t>(header + 28, uint32_t(uint64_t(std::ldexp(fraction, 64)) >> 32));
            c.mem.write<uint32_t>(header + 32, uint32_t(uint64_t(std::ldexp(fraction, 64))));
        }
        if (encode == kExtSH) {
            c.mem.write<uint16_t>(header + 48, uint16_t(sampleSize));
        } else {
            c.mem.write<uint32_t>(header + 40, compression);  // format
            int16_t id = compression == 'MAC3' ? 3 : compression == 'MAC6' ? 4 : -1;  // threeToOne, sixToOne, fixedCompression
            c.mem.write<int16_t>(header + 56, id);
            c.mem.write<uint16_t>(header + 62, uint16_t(sampleSize));
        }
    }
    if (lengthOut) c.mem.write<int16_t>(lengthOut, int16_t(length));
    c.ret(0);
}
// OSErr SndPlayDoubleBuffer(SndChannelPtr, SndDoubleBufferHeaderPtr): see queueDouble.
B32_THUNK(_SndPlayDoubleBuffer) {
    Channel *ch = channelAt(c.args.ptr());
    GuestAddr header = c.args.ptr();
    if (!ch) return c.ret(uint32_t(kBadChannel));
    if (!header || c.mem.read<int16_t>(header + 4) != 0) return c.ret(uint32_t(kBadFormat));  // compressed
    {
        std::lock_guard guard(ch->lock);
        ch->doubleHeader = header;
    }
    OSErr error = queueDouble(ch, 0);
    if (error == noErr) error = queueDouble(ch, 1);
    static const bool trace = getenv("B32_TRACE_SOUND") != nullptr;
    if (trace) log("Sound Manager: SndPlayDoubleBuffer on 0x%08x: %d channels, %d bits, %.0f Hz -> %d", ch->guest,
                   c.mem.read<int16_t>(header), c.mem.read<int16_t>(header + 2), c.mem.read<uint32_t>(header + 8) / 65536.0, error);
    c.ret(uint32_t(int32_t(error)));
}
// OSErr SndGetInfo(SndChannelPtr, OSType selector, void *infoPtr) and GetSoundOutputInfo(Component, OSType selector,
// void *infoPtr) (Word Challenge Extreme): the output's rate ('srat', UnsignedFixed), sample size ('ssiz') and channel
// count ('chav' available, 'chan' current); siUnknownInfoType for anything else.
namespace {
void outputInfo(Call &c) {
    c.args.ptr();
    uint32_t selector = c.args.u32();
    GuestAddr info = c.args.ptr();
    if (!info) return c.ret(uint32_t(int32_t(-50)));
    switch (selector) {
    case 'srat': c.mem.write<uint32_t>(info, 44100u << 16); break;
    case 'ssiz': c.mem.write<int16_t>(info, 16); break;
    case 'chav': case 'chan': c.mem.write<int16_t>(info, 2); break;
    default: return c.ret(uint32_t(int32_t(-231)));
    }
    c.ret(0);
}
}  // namespace
B32_THUNK(_SndGetInfo) { outputInfo(c); }
B32_THUNK(_GetSoundOutputInfo) { outputInfo(c); }
// OSErr GetDefaultOutputVolume(long *level), SetDefaultOutputVolume(long level): the computer's own volume is
// never touched; it is said to be full (0x0100 each side), and a new one is taken and ignored.
B32_THUNK(_GetDefaultOutputVolume) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0x01000100);
    c.ret(0);
}
B32_THUNK(_SetDefaultOutputVolume) { c.ret(0); }
B32_THUNK(_NewSndCallBackUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_DisposeSndCallBackUPP) {}
