// The Sound Manager's Sound Converter (Sound.h), on an AudioConverter, and the calls that read a movie's sound samples for it.
//
// A program opens a converter with two SoundComponentData records, sets its parameters, and calls SoundConverterFillBuffer until its own
// procedure has no more data. RealPlayer Converter compresses a movie's sound to AAC so. From one compressed format to another, the sound is
// decoded first: an AudioConverter goes only to or from samples.
//
// SoundComponentData: flags 0, format 4, numChannels (short) 8, sampleSize (short) 10, sampleRate (UnsignedFixed) 12, sampleCount 16,
// buffer 20, reserved 24. ExtendedSoundComponentData goes on with recordSize 28, extendedFlags 32, bufferSize 36, frameCount 40,
// frameSizesArray 44, commonFrameSize 48.
// CompressionInfo: recordSize 0, format 4, then shorts, compressionID 8, samplesPerPacket 10, bytesPerPacket 12, bytesPerFrame 14,
// bytesPerSample 16.
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/moviewriter.h"
#include "core/thunks/Thunks.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>

using b32::Call;
using b32::GuestAddr;

namespace {

constexpr int32_t kParamErr = -50, kBadFormat = -206, kUnknownInfoType = -231, kInvalidTime = -2015, kInvalidMedia = -2008;
constexpr uint32_t kDidntFillBuffer = 1, kHasLeftOverData = 2;  // SoundConverterFillBuffer's flags

uint32_t big32(const uint8_t *p) { return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3]; }

struct Converter {
    AudioStreamBasicDescription in = {}, out = {};
    std::vector<uint8_t> params;  // siCompressionParams
    std::vector<uint8_t> inParams;  // siDecompressionParams
    AudioStreamBasicDescription samples = {};  // what the compressor is given: the input, or its sound decoded
    AudioConverterRef host = nullptr, decoder = nullptr;
    std::vector<uint8_t> decoded;
    std::vector<AudioStreamPacketDescription> described;
    uint32_t packet = 0;  // the size of a compressed packet in what the procedure gave
    bool begun = false, ended = false;
    b32::GuestMemory *mem = nullptr;
    GuestAddr proc = 0, refCon = 0, scratch = 0;
    GuestAddr data = 0;  // what the program's procedure gave and is not used yet
    uint32_t left = 0;
    uint32_t largest = 0;  // the largest packet
    bool packets() const { return out.mBytesPerPacket == 0; }
};
std::mutex lock;
std::unordered_map<GuestAddr, std::unique_ptr<Converter>> converters;

Converter *converterOf(GuestAddr handle) {
    std::lock_guard guard(lock);
    auto it = converters.find(handle);
    return it == converters.end() ? nullptr : it->second.get();
}

// The format of a SoundComponentData, whose rate is UnsignedFixed.
AudioStreamBasicDescription formatOf(uint32_t type, uint32_t channels, uint32_t bits, double rate) {
    AudioStreamBasicDescription f = {};
    f.mSampleRate = rate, f.mChannelsPerFrame = std::max(1u, channels), f.mFormatID = kAudioFormatLinearPCM, f.mFramesPerPacket = 1;
    auto pcm = [&](uint32_t width, UInt32 flags) {
        f.mBitsPerChannel = width, f.mFormatFlags = flags | kAudioFormatFlagIsPacked;
        f.mBytesPerFrame = f.mBytesPerPacket = width / 8 * f.mChannelsPerFrame;
    };
    constexpr UInt32 kSigned = kAudioFormatFlagIsSignedInteger, kBig = kAudioFormatFlagIsBigEndian, kFloat = kAudioFormatFlagIsFloat;
    switch (type) {
        case 'sowt': pcm(bits == 8 ? 8 : 16, kSigned); break;
        case 'twos': pcm(bits == 8 ? 8 : 16, kSigned | kBig); break;
        case 0: case 'NONE': case 'raw ': bits == 16 ? pcm(16, kSigned | kBig) : pcm(8, 0); break;
        case 'in24': pcm(24, kSigned | kBig); break;
        case 'in32': pcm(32, kSigned | kBig); break;
        case 'fl32': pcm(32, kFloat | kBig); break;
        case 'fl64': pcm(64, kFloat | kBig); break;
        default:
            f.mFormatID = type == 'mp4a' ? kAudioFormatMPEG4AAC : type, f.mFramesPerPacket = 0;  // a file's name for AAC, and Core Audio's
            UInt32 size = sizeof f;
            AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nullptr, &size, &f);
    }
    return f;
}

bool begin(Converter &s) {
    if (s.begun) return s.host != nullptr;
    s.begun = true;
    uint32_t bitRate = 0, channels = 0;
    double rate = 0;
    if (s.out.mFormatID == kAudioFormatMPEG4AAC && b32::appkit::readAudioSettings(s.params.data(), s.params.size(), bitRate, rate, channels) && rate)
        s.out = formatOf('mp4a', channels ? channels : s.out.mChannelsPerFrame, 0, rate);
    s.samples = s.in;
    OSStatus status = noErr;
    if (s.in.mFormatID != kAudioFormatLinearPCM) {
        std::vector<uint8_t> cookie;
        for (size_t at = 0; at + 12 <= s.inParams.size(); at++)  // AAC's: the contents of 'esds' after its version
            if (big32(&s.inParams[at + 4]) == 'esds' && big32(&s.inParams[at]) > 12 && big32(&s.inParams[at]) <= s.inParams.size() - at) {
                cookie.assign(s.inParams.begin() + long(at) + 12, s.inParams.begin() + long(at + big32(&s.inParams[at])));
                break;
            }
        double inRate = 0;
        uint32_t inChannels = 0, inBits = 0;
        if (b32::appkit::readAudioSettings(s.inParams.data(), s.inParams.size(), inBits, inRate, inChannels) && inRate)
            s.in = formatOf('mp4a', inChannels ? inChannels : s.in.mChannelsPerFrame, 0, inRate);
        s.samples = formatOf('fl32', s.in.mChannelsPerFrame, 32, s.in.mSampleRate);
        s.samples.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;
        status = AudioConverterNew(&s.in, &s.samples, &s.decoder);
        if (status == noErr && !cookie.empty()) AudioConverterSetProperty(s.decoder, kAudioConverterDecompressionMagicCookie, UInt32(cookie.size()), cookie.data());
    }
    if (status == noErr) status = AudioConverterNew(&s.samples, &s.out, &s.host);
    const uint32_t from = CFSwapInt32HostToBig(s.in.mFormatID), to = CFSwapInt32HostToBig(s.out.mFormatID);
    if (status != noErr) s.host = nullptr;
    b32::log("Sound Converter: '%.4s' %g Hz %u ch to '%.4s' %g Hz %u ch, %u bits per second: %d", reinterpret_cast<const char *>(&from), s.in.mSampleRate,
             s.in.mChannelsPerFrame, reinterpret_cast<const char *>(&to), s.out.mSampleRate, s.out.mChannelsPerFrame, bitRate, int(status));
    if (!s.host) return false;
    if (bitRate) {  // the nearest rate the encoder has
        UInt32 size = 0;
        if (AudioConverterGetPropertyInfo(s.host, kAudioConverterApplicableEncodeBitRates, &size, nullptr) == noErr && size >= sizeof(AudioValueRange)) {
            std::vector<AudioValueRange> rates(size / sizeof(AudioValueRange));
            AudioConverterGetProperty(s.host, kAudioConverterApplicableEncodeBitRates, &size, rates.data());
            double best = 0;
            for (const AudioValueRange &r : rates) {
                const double near = std::clamp(double(bitRate), r.mMinimum, r.mMaximum);
                if (!best || std::abs(near - bitRate) < std::abs(best - bitRate)) best = near;
            }
            UInt32 chosen = UInt32(best);
            AudioConverterSetProperty(s.host, kAudioConverterEncodeBitRate, sizeof chosen, &chosen);
        }
    }
    UInt32 size = sizeof s.out;
    AudioConverterGetProperty(s.host, kAudioConverterCurrentOutputStreamDescription, &size, &s.out);
    UInt32 largest = 0;
    size = sizeof largest;
    AudioConverterGetProperty(s.host, kAudioConverterPropertyMaximumOutputPacketSize, &size, &largest);
    s.largest = largest;
    return true;
}

// The program's procedure, Boolean (*)(SoundComponentDataPtr *, void *refCon), false when there is no more.
void more(Converter &s) {
    b32::GuestMemory &mem = *s.mem;
    if (!s.left && !s.ended) {
        mem.write<uint32_t>(s.scratch, 0);
        const bool given = b32::Runtime::threadCpu().call(s.proc, {s.scratch, s.refCon}) & 0xFF;
        const GuestAddr d = mem.read<uint32_t>(s.scratch);
        if (d) {
            const uint32_t extended = mem.read<uint32_t>(d) & 0x4000 ? mem.read<uint32_t>(d + 32) : 0;  // kExtendedSoundData
            const bool sized = extended & 2;                                                            // kExtendedSoundBufferSizeValid
            s.data = mem.read<uint32_t>(d + 20);
            s.left = !s.data ? 0 : sized ? mem.read<uint32_t>(d + 36) : mem.read<uint32_t>(d + 16) * s.in.mBytesPerFrame;
        }
        s.packet = d && s.left && (mem.read<uint32_t>(d) & 0x4000) && (mem.read<uint32_t>(d + 32) & 8) ? mem.read<uint32_t>(d + 48) : 0;  // kExtendedSoundCommonFrameSizeValid
        if (!s.packet) s.packet = s.in.mBytesPerPacket ? s.in.mBytesPerPacket : s.left;
        if (!given || !s.left) s.ended = true;
    }
}
// The compressed packets, for the decoder.
OSStatus feedPackets(AudioConverterRef, UInt32 *packets, AudioBufferList *list, AudioStreamPacketDescription **descriptions, void *user) {
    auto &s = *static_cast<Converter *>(user);
    more(s);
    const uint32_t each = s.packet, count = each ? std::min<uint32_t>(*packets, s.left / each) : 0;
    s.described.assign(std::max(count, 1u), {});
    for (uint32_t i = 0; i < count; i++) s.described[i] = {int64_t(i) * each, 0, each};
    *packets = count;
    list->mBuffers[0] = {s.in.mChannelsPerFrame, count * each, count ? s.mem->ptr<void>(s.data) : nullptr};
    if (descriptions) *descriptions = s.described.data();
    s.data += count * each;
    s.left = count ? s.left - count * each : 0;
    return noErr;
}
OSStatus feed(AudioConverterRef, UInt32 *packets, AudioBufferList *list, AudioStreamPacketDescription **, void *user) {
    auto &s = *static_cast<Converter *>(user);
    if (s.decoder) {
        s.decoded.resize(size_t(*packets) * s.samples.mBytesPerFrame);
        AudioBufferList into = {1, {{s.samples.mChannelsPerFrame, UInt32(s.decoded.size()), s.decoded.data()}}};
        const OSStatus status = AudioConverterFillComplexBuffer(s.decoder, feedPackets, &s, packets, &into, nullptr);
        list->mBuffers[0] = {s.samples.mChannelsPerFrame, *packets * s.samples.mBytesPerFrame, s.decoded.data()};
        return status;
    }
    more(s);
    b32::GuestMemory &mem = *s.mem;
    const uint32_t each = s.in.mBytesPerFrame, count = std::min<uint32_t>(*packets, s.left / each);
    *packets = count;
    list->mBuffers[0].mNumberChannels = s.in.mChannelsPerFrame;
    list->mBuffers[0].mDataByteSize = count * each;
    list->mBuffers[0].mData = count ? mem.ptr<void>(s.data) : nullptr;
    s.data += count * each;
    s.left = count ? s.left - count * each : 0;
    return noErr;
}
OSStatus fill(Converter &s, uint8_t *to, uint32_t room, uint32_t &packets, uint32_t &bytes) {
    AudioBufferList list = {1, {{s.out.mChannelsPerFrame, room, to}}};
    std::vector<AudioStreamPacketDescription> each(s.packets() ? packets : 0);
    UInt32 made = packets;
    const OSStatus status = AudioConverterFillComplexBuffer(s.host, feed, &s, &made, &list, each.empty() ? nullptr : each.data());
    packets = made, bytes = made ? list.mBuffers[0].mDataByteSize : 0;
    return status;
}

// A movie's sound, read as it is stored.
struct SoundSource {
    std::string path;
    AVAssetTrack *track = nil;
    AVURLAsset *asset = nil;
    AVAssetReader *reader = nil;
    AVAssetReaderTrackOutput *output = nil;
    CMSampleBufferRef buffer = nullptr;
    CMItemIndex index = 0;
    int64_t next = -1;  // the time of the sample at index
    int32_t scale = 0, duration = 0;
    bool picture = false;
    void stop() {
        if (buffer) CFRelease(buffer), buffer = nullptr;
        [reader cancelReading];
        [reader release], reader = nil;
        [output release], output = nil;
        next = -1;
    }
    ~SoundSource() {
        stop();
        [track release];
        [asset release];
    }
};
std::unordered_map<GuestAddr, std::unique_ptr<SoundSource>> sources;  // by movie, under lock

// The sound of a movie from a file, for the media of its sound. For the media of its picture, nothing.
SoundSource *sourceOf(GuestAddr media) {
    if (media <= 8) return nullptr;
    const GuestAddr movie = b32::appkit::movieOfTrack(media);
    const std::string path = b32::appkit::movieSourcePath(movie);
    if (path.empty()) return nullptr;
    std::lock_guard guard(lock);
    auto &s = sources[movie];
    if (!s || s->path != path) {
        s = std::make_unique<SoundSource>();
        s->path = path;
        s->asset = [[AVURLAsset alloc] initWithURL:[NSURL fileURLWithPath:@(path.c_str())] options:nil];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        s->picture = [s->asset tracksWithMediaType:AVMediaTypeVideo].count > 0;
        s->track = [[s->asset tracksWithMediaType:AVMediaTypeAudio].firstObject retain];
#pragma clang diagnostic pop
        if (s->track) {
            s->scale = s->track.naturalTimeScale;
            s->duration = int32_t(CMTimeConvertScale(s->track.timeRange.duration, s->scale, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value);
        }
    }
    return s->track && (!s->picture || b32::appkit::isSoundOfPicture(media)) ? s.get() : nullptr;
}
int64_t inScale(CMTime t, int32_t scale) { return CMTimeConvertScale(t, scale, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value; }

// The buffer with the sample at a time, false past the end.
bool readTo(SoundSource &s, int64_t time) {
    if (time != s.next) {
        s.stop();
        s.reader = [[AVAssetReader alloc] initWithAsset:s.asset error:nil];
        s.output = [[AVAssetReaderTrackOutput alloc] initWithTrack:s.track outputSettings:nil];
        if (!s.reader || ![s.reader canAddOutput:s.output]) return false;
        [s.reader addOutput:s.output];
        s.reader.timeRange = CMTimeRangeMake(CMTimeMake(time, s.scale), kCMTimePositiveInfinity);
        if (![s.reader startReading]) return false;
        s.next = time;
    }
    while (!s.buffer || s.index >= CMSampleBufferGetNumSamples(s.buffer)) {
        if (s.buffer) CFRelease(s.buffer), s.buffer = nullptr;
        s.buffer = [s.output copyNextSampleBuffer];
        if (!s.buffer) return false;
        s.index = 0;
        const CMItemCount count = CMSampleBufferGetNumSamples(s.buffer);
        if (!count || !CMSampleBufferGetDataBuffer(s.buffer)) {
            s.index = count;
            continue;
        }
        // Read from a time on, the first buffer can begin before it.
        for (; s.index < count; s.index++) {
            CMSampleTimingInfo timing = {};
            if (CMSampleBufferGetSampleTimingInfo(s.buffer, s.index, &timing) != noErr) break;
            const int64_t at = inScale(timing.presentationTimeStamp, s.scale), lasts = std::max<int64_t>(1, inScale(timing.duration, s.scale));
            if (at + lasts > time) break;
        }
    }
    return true;
}

}  // namespace

namespace b32::appkit {
bool readAudioSettings(const uint8_t *p, size_t size, uint32_t &bitRate, double &rate, uint32_t &channels) {
    size_t at = 0;
    while (at + 8 <= size && big32(p + at) != 'esds') at++;
    if (at + 8 > size) return false;
    at += 8;  // the type, and the version and flags
    // MPEG-4's descriptors (ISO 14496-1): a tag, a length of one to four bytes, and the contents.
    auto open = [&](uint8_t tag) {
        if (at >= size || p[at++] != tag) return false;
        for (int i = 0; i < 4 && at < size; i++)
            if (!(p[at++] & 0x80)) break;
        return true;
    };
    if (!open(3) || (at += 3) > size) return false;             // the elementary stream's number and flags
    if (!open(4) || at + 13 > size) return false;               // the decoder's configuration
    bitRate = big32(p + at + 9), at += 13;                      // the average
    if (!open(5) || at + 2 > size) return false;                // the AudioSpecificConfig (ISO 14496-3)
    static constexpr int kRates[] = {96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350};
    const uint32_t bits = uint32_t(p[at]) << 8 | p[at + 1], index = bits >> 7 & 15;
    if (index >= std::size(kRates)) return false;
    rate = kRates[index], channels = bits >> 3 & 15;
    return true;
}
bool soundMediaTiming(GuestAddr media, int32_t &scale, int32_t &duration) {
    SoundSource *s = sourceOf(media);
    if (s) scale = s->scale, duration = s->duration;
    return s != nullptr;
}
uint32_t soundDescriptionCount(GuestAddr media) {
    SoundSource *s = sourceOf(media);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return s ? uint32_t(s->track.formatDescriptions.count) : 0;
#pragma clang diagnostic pop
}
bool describeSoundMedia(Call &c, GuestAddr media, int32_t index, GuestAddr handle) {
    SoundSource *s = sourceOf(media);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (!s || index < 1 || index > NSInteger(s->track.formatDescriptions.count)) return false;
    return writeSoundDescription(c, (CMAudioFormatDescriptionRef)s->track.formatDescriptions[NSUInteger(index - 1)], 0, handle);
#pragma clang diagnostic pop
}
void forgetSoundMedia(GuestAddr movie) {
    std::lock_guard guard(lock);
    sources.erase(movie);
}
}  // namespace b32::appkit

// OSErr GetMediaSample(Media, Handle dataOut, long maxSizeToGrow, long *size, TimeValue time, TimeValue *sampleTime, TimeValue *durationPerSample,
// SampleDescriptionHandle, long *descriptionIndex, long maxNumberOfSamples, long *numberOfSamples, short *sampleFlags): samples of one size
// come together, as many as the most bytes and the most samples allow. The handle grows when it is too small, and is not moved otherwise.
B32_THUNK(_GetMediaSample) {
    const GuestAddr media = c.args.ptr(), handle = c.args.ptr();
    const int32_t most = c.args.i32();
    const GuestAddr sizeOut = c.args.ptr();
    const int32_t time = c.args.i32();
    const GuestAddr timeOut = c.args.ptr(), durationOut = c.args.ptr(), description = c.args.ptr(), indexOut = c.args.ptr();
    const int32_t mostSamples = c.args.i32();
    const GuestAddr countOut = c.args.ptr(), flagsOut = c.args.ptr();
    if (sizeOut) c.mem.write<int32_t>(sizeOut, 0);
    if (countOut) c.mem.write<int32_t>(countOut, 0);
    SoundSource *s = sourceOf(media);
    if (!s) return c.ret(uint32_t(kInvalidMedia));
    @autoreleasepool {
        if (time < 0 || !readTo(*s, time)) return c.ret(uint32_t(kInvalidTime));
        const CMItemCount all = CMSampleBufferGetNumSamples(s->buffer);
        CMItemCount sizes = 0;
        CMSampleBufferGetSampleSizeArray(s->buffer, 0, nullptr, &sizes);
        CMSampleTimingInfo timing = {};
        CMSampleBufferGetSampleTimingInfo(s->buffer, s->index, &timing);
        const int64_t at = inScale(timing.presentationTimeStamp, s->scale), lasts = std::max<int64_t>(1, inScale(timing.duration, s->scale));
        const size_t each = CMSampleBufferGetSampleSize(s->buffer, s->index);
        size_t from = 0;
        CMItemCount count = 1;
        if (sizes == 1) {  // all of one size
            from = size_t(s->index) * each, count = all - s->index;
            if (most > 0 && each) count = std::min<CMItemCount>(count, std::max<CMItemCount>(1, CMItemCount(size_t(most) / each)));
            if (mostSamples > 0) count = std::min<CMItemCount>(count, mostSamples);
        } else {
            for (CMItemIndex i = 0; i < s->index; i++) from += CMSampleBufferGetSampleSize(s->buffer, i);
        }
        const uint32_t size = uint32_t(size_t(count) * each);
        if (handle) {
            if (b32::appkit::handleSizeOf(c, handle) < size) b32::appkit::setHandleSize(c, handle, size);
            CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(s->buffer), from, size, c.mem.ptr<uint8_t>(c.mem.read<uint32_t>(handle)));
        }
        if (sizeOut) c.mem.write<int32_t>(sizeOut, int32_t(size));
        if (timeOut) c.mem.write<int32_t>(timeOut, int32_t(at));
        if (durationOut) c.mem.write<int32_t>(durationOut, int32_t(lasts));
        if (description) b32::appkit::describeSoundMedia(c, media, 1, description);
        if (indexOut) c.mem.write<int32_t>(indexOut, 1);
        if (countOut) c.mem.write<int32_t>(countOut, int32_t(count));
        if (flagsOut) c.mem.write<int16_t>(flagsOut, 0);
        s->index += count, s->next = at + count * lasts;
    }
    c.ret(0);
}

// OSErr SoundConverterOpen(const SoundComponentData *in, const SoundComponentData *out, SoundConverter *)
B32_THUNK(_SoundConverterOpen) {
    const GuestAddr in = c.args.ptr(), to = c.args.ptr(), result = c.args.ptr();
    if (result) c.mem.write<uint32_t>(result, 0);
    if (!in || !to || !result) return c.ret(uint32_t(kParamErr));
    auto read = [&](GuestAddr d) {
        return formatOf(c.mem.read<uint32_t>(d + 4), c.mem.read<uint16_t>(d + 8), c.mem.read<uint16_t>(d + 10), c.mem.read<uint32_t>(d + 12) / 65536.0);
    };
    auto s = std::make_unique<Converter>();
    s->in = read(in), s->out = read(to);
    if (!s->in.mSampleRate || !s->in.mFramesPerPacket) {
        const uint32_t type = CFSwapInt32HostToBig(c.mem.read<uint32_t>(in + 4));
        b32::log("SoundConverterOpen: no conversion from '%.4s'", reinterpret_cast<const char *>(&type));
        return c.ret(uint32_t(kBadFormat));
    }
    if (!s->out.mSampleRate) s->out.mSampleRate = s->in.mSampleRate;
    s->scratch = c.heap.calloc(1, 16);
    const GuestAddr handle = s->scratch;
    c.mem.write<uint32_t>(result, handle);
    std::lock_guard guard(lock);
    converters[handle] = std::move(s);
    c.ret(0);
}
B32_THUNK(_SoundConverterClose) {
    const GuestAddr handle = c.args.ptr();
    std::lock_guard guard(lock);
    auto it = converters.find(handle);
    if (it == converters.end()) return c.ret(uint32_t(kParamErr));
    if (it->second->host) AudioConverterDispose(it->second->host);
    if (it->second->decoder) AudioConverterDispose(it->second->decoder);
    converters.erase(it);
    c.heap.free(handle);
    c.ret(0);
}
// OSErr SoundConverterSetInfo(SoundConverter, OSType selector, void *info): 'cprt' the output's rate (UnsignedFixed), 'cpct' its channels (short),
// 'evaw' the compressor's parameters and 'wave' the decompressor's, atoms one after another. The rest need nothing here.
B32_THUNK(_SoundConverterSetInfo) {
    Converter *s = converterOf(c.args.ptr());
    const uint32_t selector = c.args.u32();
    const GuestAddr info = c.args.ptr();
    if (!s) return c.ret(uint32_t(kParamErr));
    if ((selector == 'evaw' || selector == 'wave') && info) {
        // The size is not passed. The atoms are counted instead, to a terminator or to something that is not one.
        uint32_t end = 0;
        while (end < 1u << 16) {
            const uint8_t *p = c.mem.ptr<uint8_t>(info + end);
            const uint32_t size = big32(p);
            const bool named = std::all_of(p + 4, p + 8, [](uint8_t b) { return b >= 32 && b < 127; });
            if (size < 8 || size > 1u << 16 || !named) break;
            end += size;
        }
        (selector == 'evaw' ? s->params : s->inParams).assign(c.mem.ptr<uint8_t>(info), c.mem.ptr<uint8_t>(info) + end);
    }
    const bool pcm = s->out.mFormatID == kAudioFormatLinearPCM;
    if (selector == 'cprt' && info)
        if (const double rate = c.mem.read<uint32_t>(info) / 65536.0) s->out.mSampleRate = rate;
    if (selector == 'cpct' && info)
        if (const uint32_t channels = c.mem.read<uint16_t>(info)) {
            s->out.mChannelsPerFrame = channels;
            if (pcm) s->out.mBytesPerFrame = s->out.mBytesPerPacket = s->out.mBitsPerChannel / 8 * channels;
        }
    c.ret(0);
}
// OSErr SoundConverterGetInfo(SoundConverter, OSType selector, void *info): 'cort' the output's rate, 'cmfa' a CompressionInfo, 'cmxp' the largest packet.
B32_THUNK(_SoundConverterGetInfo) {
    Converter *s = converterOf(c.args.ptr());
    const uint32_t selector = c.args.u32();
    const GuestAddr info = c.args.ptr();
    if (!s || !info) return c.ret(uint32_t(kParamErr));
    if (!begin(*s)) return c.ret(uint32_t(kBadFormat));
    if (selector == 'cort') return c.mem.write<uint32_t>(info, uint32_t(s->out.mSampleRate * 65536)), c.ret(0);
    if (selector == 'cmxp') return c.mem.write<uint32_t>(info, s->largest), c.ret(0);
    if (selector == 'cmfa') {
        const bool pcm = s->out.mFormatID == kAudioFormatLinearPCM;
        const uint32_t packet = s->out.mBytesPerPacket / std::max<UInt32>(1, s->out.mChannelsPerFrame);  // one channel's
        c.mem.write<uint32_t>(info, 20);
        c.mem.write<uint32_t>(info + 4, s->out.mFormatID == kAudioFormatMPEG4AAC ? 'mp4a' : s->out.mFormatID);
        c.mem.write<int16_t>(info + 8, s->packets() ? -2 : pcm ? 0 : -1);  // variableCompression, notCompressed, fixedCompression
        c.mem.write<uint16_t>(info + 10, uint16_t(s->out.mFramesPerPacket));
        c.mem.write<uint16_t>(info + 12, uint16_t(packet));
        c.mem.write<uint16_t>(info + 14, uint16_t(s->out.mBytesPerPacket));
        c.mem.write<uint16_t>(info + 16, uint16_t(pcm ? packet : 2));
        c.mem.write<uint16_t>(info + 18, 0);
        return c.ret(0);
    }
    c.ret(uint32_t(kUnknownInfoType));
}
// OSErr SoundConverterGetBufferSizes(SoundConverter, unsigned long inputBytesTarget, unsigned long *inputFrames, *inputBytes, *outputBytes)
B32_THUNK(_SoundConverterGetBufferSizes) {
    Converter *s = converterOf(c.args.ptr());
    const uint32_t target = c.args.u32();
    const GuestAddr framesOut = c.args.ptr(), bytesOut = c.args.ptr(), sizeOut = c.args.ptr();
    if (!s || !begin(*s)) return c.ret(uint32_t(kParamErr));
    // A compressed input is taken as an eighth of its samples' size at least.
    const uint32_t frameBytes = s->in.mBytesPerFrame ? s->in.mBytesPerFrame : std::max(1u, s->in.mChannelsPerFrame / 4), frames = target / frameBytes;
    const uint32_t packets = uint32_t(frames * s->out.mSampleRate / s->in.mSampleRate / std::max<UInt32>(1, s->out.mFramesPerPacket)) + 1;
    if (framesOut) c.mem.write<uint32_t>(framesOut, frames);
    if (bytesOut) c.mem.write<uint32_t>(bytesOut, frames * frameBytes);
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, packets * std::max(s->largest, 1u));
    c.ret(0);
}
B32_THUNK(_SoundConverterBeginConversion) {
    Converter *s = converterOf(c.args.ptr());
    c.ret(!s ? uint32_t(kParamErr) : begin(*s) ? 0 : uint32_t(kBadFormat));
}
// OSErr SoundConverterFillBuffer(SoundConverter, SoundConverterFillBufferDataUPP, void *refCon, void *out, unsigned long outSize, unsigned long *bytes, *frames,
// *flags). Packets of different sizes come one in each call: the program stores what a call gives as samples of one size.
B32_THUNK(_SoundConverterFillBuffer) {
    Converter *s = converterOf(c.args.ptr());
    const GuestAddr proc = c.args.ptr(), refCon = c.args.ptr(), out = c.args.ptr();
    const uint32_t room = c.args.u32();
    const GuestAddr bytesOut = c.args.ptr(), framesOut = c.args.ptr(), flagsOut = c.args.ptr();
    if (!s || !proc || !out || !begin(*s)) return c.ret(uint32_t(kParamErr));
    s->proc = proc, s->refCon = refCon, s->mem = &c.mem;
    OSStatus status = noErr;
    const uint32_t asked = s->packets() ? 1 : room / s->out.mBytesPerPacket;
    uint32_t packets = 0, bytes = 0;
    packets = asked;
    status = fill(*s, c.mem.ptr<uint8_t>(out), room, packets, bytes);
    if (status != noErr) b32::log("SoundConverterFillBuffer: %d", int(status));
    if (bytesOut) c.mem.write<uint32_t>(bytesOut, bytes);
    if (framesOut) c.mem.write<uint32_t>(framesOut, packets);
    if (flagsOut) c.mem.write<uint32_t>(flagsOut, asked && packets == asked ? kHasLeftOverData : kDidntFillBuffer);
    c.ret(status == noErr ? 0 : uint32_t(kBadFormat));
}
// OSErr SoundConverterEndConversion(SoundConverter, void *out, unsigned long *frames, unsigned long *bytes): the last call of the one above gave all there was.
B32_THUNK(_SoundConverterEndConversion) {
    Converter *s = converterOf(c.args.ptr());
    c.args.ptr();
    for (int i = 0; i < 2; i++)
        if (const GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(s ? 0 : uint32_t(kParamErr));
}
B32_THUNK(_NewSoundConverterFillBufferDataUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_DisposeSoundConverterFillBufferDataUPP) { c.args.ptr(); }
