// QuickTime's compression sessions (ICMCompressionSession and its options, frames and frame options) over VideoToolbox, whose sessions have the same shape. Each
// encoded frame reaches the program's callback on the thread that gave the source frames, in decode order, while EncodeFrame or CompleteFrames runs.
//
// 'avc1', 'jpeg' and the ProRes kinds are compressed as such. MPEG-4 video, which macOS plays and does not write, becomes H.264, and any other kind Photo - JPEG:
// the frame's image description has the kind that was written.
#include "core/appkit/moviewriter.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/objc/Bridge.h"
#include "core/thunks/Thunks.h"

#import <Cocoa/Cocoa.h>
#import <VideoToolbox/VideoToolbox.h>

#include <deque>
#include <memory>
#include <mutex>
#include <unordered_map>

using b32::Call;
using b32::GuestAddr;
using b32::Runtime;

namespace {

constexpr int32_t kParamErr = -50, kCodecErr = -8960, kNotSupported = -2195;  // kQTPropertyNotSupportedErr

struct Options {
    bool temporal = false, reordering = false, durations = false, timeChanges = false;
    int32_t keyInterval = 0, dataRate = 0;
    uint32_t quality = 0x200;
    double frameRate = 0;
    std::unordered_map<uint32_t, std::vector<uint8_t>> others;  // properties kept as given
};
struct Encoded {
    CMSampleBufferRef sample = nullptr;
    OSStatus status = noErr;
};
struct Session {
    VTCompressionSessionRef host = nullptr;
    int width = 0, height = 0, references = 1;
    int32_t scale = 600;
    uint32_t type = 'avc1';
    GuestAddr handle = 0, callback = 0, refcon = 0, description = 0;
    std::mutex lock;
    std::deque<Encoded> done;
    int64_t lastEnd = 0;
};
struct Frame {
    GuestAddr data = 0, description = 0;
    uint32_t size = 0;
    int64_t decode = 0, display = 0, lasts = 0;
    int32_t scale = 600;
    bool key = true;
    int references = 1;
};

std::recursive_mutex lock;
std::unordered_map<GuestAddr, std::shared_ptr<Options>> optionSets;
std::unordered_map<GuestAddr, std::shared_ptr<Session>> sessions;
std::unordered_map<GuestAddr, std::shared_ptr<Frame>> frames;
std::unordered_map<GuestAddr, bool> frameOptions;  // whether a key frame is wanted

template <typename Map> auto find(Map &map, GuestAddr handle) {
    std::lock_guard guard(lock);
    auto it = map.find(handle);
    return it == map.end() ? typename Map::mapped_type() : it->second;
}

uint32_t writtenType(uint32_t asked) {
    switch (asked) {
    case 'avc1': case 'mp4v': return 'avc1';
    case 'apcn': case 'apch': case 'apcs': case 'apco': case 'ap4h': return asked;
    default: return 'jpeg';
    }
}

void collect(void *session, void *, OSStatus status, VTEncodeInfoFlags, CMSampleBufferRef sample) {
    auto *s = static_cast<Session *>(session);
    std::lock_guard guard(s->lock);
    if (sample) CFRetain(sample);
    s->done.push_back({sample, status});
}

// ImageDescription (moviewriter.mm has its fields), with the codec's setup atoms ('avcC') after it, which are in the file's byte order.
GuestAddr describe(Call &c, CMFormatDescriptionRef format, const Session &s) {
    const auto size = CMVideoFormatDescriptionGetDimensions(format);
    NSMutableData *atoms = [NSMutableData data];
    NSDictionary *all = (NSDictionary *)CMFormatDescriptionGetExtension(format, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    for (NSString *name in all) {
        const char *type = name.UTF8String;
        for (NSData *data in [all[name] isKindOfClass:[NSArray class]] ? (NSArray *)all[name] : @[ all[name] ]) {
            const uint32_t length = CFSwapInt32HostToBig(uint32_t(data.length + 8));
            [atoms appendBytes:&length length:4];
            [atoms appendBytes:type length:4];
            [atoms appendData:data];
        }
    }
    const uint32_t total = 86 + uint32_t(atoms.length);
    const GuestAddr handle = b32::appkit::newHandleOfSize(c, total), d = c.mem.read<uint32_t>(handle);
    std::memset(c.mem.ptr<uint8_t>(d), 0, total);
    const uint32_t type = CMFormatDescriptionGetMediaSubType(format);
    const char *name = type == 'avc1' ? "H.264" : type == 'jpeg' ? "Photo - JPEG" : "Apple ProRes 422";
    c.mem.write<uint32_t>(d, total), c.mem.write<uint32_t>(d + 4, type), c.mem.write<uint32_t>(d + 20, 'appl');
    c.mem.write<uint32_t>(d + 24, 0x200), c.mem.write<uint32_t>(d + 28, 0x200);
    c.mem.write<int16_t>(d + 32, int16_t(size.width ? size.width : s.width)), c.mem.write<int16_t>(d + 34, int16_t(size.height ? size.height : s.height));
    c.mem.write<uint32_t>(d + 36, 72 << 16), c.mem.write<uint32_t>(d + 40, 72 << 16);
    c.mem.write<int16_t>(d + 48, 1), c.mem.write<uint8_t>(d + 50, uint8_t(std::strlen(name)));
    c.mem.copyIn(d + 51, name, uint32_t(std::strlen(name)));
    c.mem.write<int16_t>(d + 82, 24), c.mem.write<int16_t>(d + 84, -1);
    if (atoms.length) c.mem.copyIn(d + 86, static_cast<const char *>(atoms.bytes), uint32_t(atoms.length));
    return handle;
}

// The frames encoded so far go to the program's callback: OSStatus callback(void *refcon, session, OSStatus, ICMEncodedFrameRef, void *reserved).
int32_t deliver(Call &c, const std::shared_ptr<Session> &s) {
    int32_t result = 0;
    for (;;) {
        Encoded e;
        {
            std::lock_guard guard(s->lock);
            if (s->done.empty()) return result;
            e = s->done.front();
            s->done.pop_front();
        }
        if (!e.sample) {
            if (e.status != noErr && s->callback) c.cpu.call(s->callback, {s->refcon, s->handle, uint32_t(kCodecErr), 0, 0});
            continue;
        }
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(e.sample);
        auto f = std::make_shared<Frame>();
        f->size = block ? uint32_t(CMBlockBufferGetDataLength(block)) : 0;
        f->data = c.heap.alloc(std::max(f->size, 1u), 16);
        if (f->size) CMBlockBufferCopyDataBytes(block, 0, f->size, c.mem.ptr<void>(f->data));
        if (!s->description) s->description = describe(c, CMSampleBufferGetFormatDescription(e.sample), *s);
        f->description = s->description;
        auto inScale = [&](CMTime t) { return CMTIME_IS_NUMERIC(t) ? CMTimeConvertScale(t, s->scale, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value : INT64_MIN; };
        f->display = inScale(CMSampleBufferGetPresentationTimeStamp(e.sample));
        f->decode = inScale(CMSampleBufferGetDecodeTimeStamp(e.sample));
        if (f->decode == INT64_MIN) f->decode = f->display;
        f->lasts = inScale(CMSampleBufferGetDuration(e.sample));
        if (f->lasts == INT64_MIN) f->lasts = 0;
        f->scale = s->scale;
        CFArrayRef notes = CMSampleBufferGetSampleAttachmentsArray(e.sample, false);
        NSDictionary *first = notes && CFArrayGetCount(notes) ? (NSDictionary *)CFArrayGetValueAtIndex(notes, 0) : nil;
        f->key = ![first[(id)kCMSampleAttachmentKey_NotSync] boolValue];
        CFRelease(e.sample);
        const GuestAddr handle = c.heap.calloc(1, 16);
        {
            std::lock_guard guard(lock);
            frames[handle] = f;
        }
        if (s->callback) result = int32_t(c.cpu.call(s->callback, {s->refcon, s->handle, 0, handle, 0}));
        std::lock_guard guard(lock);
        if (--f->references == 0) {
            frames.erase(handle);
            c.heap.free(f->data), c.heap.free(handle);
        }
    }
}

template <typename T> int32_t giveValue(Call &c, GuestAddr out, uint32_t room, GuestAddr used, T value) {
    if (room < sizeof(T) || !out) return kParamErr;
    c.mem.write<T>(out, value);
    if (used) c.mem.write<uint32_t>(used, sizeof(T));
    return 0;
}

}  // namespace

// Compression options are a Core Foundation object, which a program can also retain and release as one (RealPlayer Converter autoreleases
// them). The program's handle is this object's, and the record goes with it.
@interface B32CompressionOptions : NSObject {
  @public
    GuestAddr handle;
}
@end
@implementation B32CompressionOptions
- (void)dealloc {
    {
        std::lock_guard guard(lock);
        optionSets.erase(handle);
    }
    [super dealloc];
}
@end
// OSStatus ICMCompressionSessionOptionsCreate(CFAllocatorRef, ICMCompressionSessionOptionsRef *), CreateCopy(CFAllocatorRef, original, *), Retain, Release.
namespace {
GuestAddr newOptions(Call &c, const Options &from) {
    B32CompressionOptions *object = [[B32CompressionOptions alloc] init];  // the program's to release
    const GuestAddr handle = object->handle = c.rt.bridge().toGuest(object);
    std::lock_guard guard(lock);
    optionSets[handle] = std::make_shared<Options>(from);
    return handle;
}
}  // namespace
B32_THUNK(_ICMCompressionSessionOptionsCreate) {
    c.args.ptr();
    const GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(kParamErr));
    c.mem.write<uint32_t>(out, newOptions(c, {}));
    c.ret(0);
}
B32_THUNK(_ICMCompressionSessionOptionsCreateCopy) {
    c.args.ptr();
    auto from = find(optionSets, c.args.ptr());
    const GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(kParamErr));
    c.mem.write<uint32_t>(out, newOptions(c, from ? *from : Options{}));
    c.ret(0);
}
B32_THUNK(_ICMCompressionSessionOptionsRetain) {
    const GuestAddr handle = c.args.ptr();
    if (find(optionSets, handle)) [c.rt.bridge().toHost(handle) retain];
    c.ret(handle);
}
B32_THUNK(_ICMCompressionSessionOptionsRelease) {
    const GuestAddr handle = c.args.ptr();
    if (find(optionSets, handle)) [c.rt.bridge().toHost(handle) release];
}
#define B32_ICM_FLAG(name, field)                                                                                    \
    B32_THUNK(_ICMCompressionSessionOptionsSet##name) {                                                              \
        auto o = find(optionSets, c.args.ptr());                                                                     \
        if (o) o->field = (c.args.u32() & 0xFF) != 0;                                                                \
        c.ret(o ? 0u : uint32_t(kParamErr));                                                                         \
    }                                                                                                                \
    B32_THUNK(_ICMCompressionSessionOptionsGet##name) {                                                              \
        auto o = find(optionSets, c.args.ptr());                                                                     \
        c.ret(o && o->field ? 1 : 0);                                                                                \
    }
B32_ICM_FLAG(AllowTemporalCompression, temporal)
B32_ICM_FLAG(AllowFrameReordering, reordering)
B32_ICM_FLAG(DurationsNeeded, durations)
B32_ICM_FLAG(AllowFrameTimeChanges, timeChanges)
#undef B32_ICM_FLAG
B32_THUNK(_ICMCompressionSessionOptionsSetMaxKeyFrameInterval) {
    auto o = find(optionSets, c.args.ptr());
    if (o) o->keyInterval = c.args.i32();
    c.ret(o ? 0u : uint32_t(kParamErr));
}
B32_THUNK(_ICMCompressionSessionOptionsGetMaxKeyFrameInterval) {
    auto o = find(optionSets, c.args.ptr());
    c.ret(o ? uint32_t(o->keyInterval) : 0);
}
// OSStatus ICMCompressionSessionOptionsSetProperty(options, class, property, ByteCount, const void *), GetProperty(options, class, property, ByteCount, void *,
// ByteCount *used). The ones not used here are kept and given back.
B32_THUNK(_ICMCompressionSessionOptionsSetProperty) {
    auto o = find(optionSets, c.args.ptr());
    c.args.u32();
    const uint32_t property = c.args.u32(), size = c.args.u32();
    const GuestAddr value = c.args.ptr();
    if (!o || (size && !value)) return c.ret(uint32_t(kParamErr));
    const bool flag = size && c.mem.read<uint8_t>(value) != 0;
    switch (property) {
    case 'p ok': o->temporal = flag; break;
    case 'b ok': o->reordering = flag; break;
    case 'need': o->durations = flag; break;
    case '+ ok': o->timeChanges = flag; break;
    case 'kyfr': if (size >= 4) o->keyInterval = c.mem.read<int32_t>(value); break;
    case 'aver': if (size >= 4) o->dataRate = c.mem.read<int32_t>(value); break;
    case 'qual': if (size >= 4) o->quality = c.mem.read<uint32_t>(value); break;
    case 'fran': if (size >= 4) o->frameRate = c.mem.read<int32_t>(value) / 65536.0; break;
    default: o->others[property].assign(c.mem.ptr<uint8_t>(value), c.mem.ptr<uint8_t>(value) + size); break;
    }
    c.ret(0);
}
B32_THUNK(_ICMCompressionSessionOptionsGetProperty) {
    auto o = find(optionSets, c.args.ptr());
    c.args.u32();
    const uint32_t property = c.args.u32(), size = c.args.u32();
    const GuestAddr out = c.args.ptr(), used = c.args.ptr();
    if (!o) return c.ret(uint32_t(kParamErr));
    switch (property) {
    case 'p ok': return c.ret(uint32_t(giveValue<uint8_t>(c, out, size, used, o->temporal)));
    case 'b ok': return c.ret(uint32_t(giveValue<uint8_t>(c, out, size, used, o->reordering)));
    case 'need': return c.ret(uint32_t(giveValue<uint8_t>(c, out, size, used, o->durations)));
    case '+ ok': return c.ret(uint32_t(giveValue<uint8_t>(c, out, size, used, o->timeChanges)));
    case 'kyfr': return c.ret(uint32_t(giveValue<int32_t>(c, out, size, used, o->keyInterval)));
    case 'aver': return c.ret(uint32_t(giveValue<int32_t>(c, out, size, used, o->dataRate)));
    case 'qual': return c.ret(uint32_t(giveValue<uint32_t>(c, out, size, used, o->quality)));
    case 'fran': return c.ret(uint32_t(giveValue<int32_t>(c, out, size, used, int32_t(o->frameRate * 65536))));
    default: break;
    }
    auto it = o->others.find(property);
    if (it == o->others.end() || it->second.size() > size || !out) {
        if (used) c.mem.write<uint32_t>(used, 0);
        return c.ret(uint32_t(kNotSupported));
    }
    c.mem.copyIn(out, it->second.data(), uint32_t(it->second.size()));
    if (used) c.mem.write<uint32_t>(used, uint32_t(it->second.size()));
    c.ret(0);
}

// OSStatus ICMCompressionSessionCreate(CFAllocatorRef, int width, int height, CodecType, TimeScale, options, CFDictionaryRef sourceAttributes, ICMEncodedFrameOutputRecord
// *{ callback, refcon, allocator }, ICMCompressionSessionRef *)
B32_THUNK(_ICMCompressionSessionCreate) {
    c.args.ptr();
    const int width = c.args.i32(), height = c.args.i32();
    const uint32_t asked = c.args.u32();
    const int32_t scale = c.args.i32();
    auto options = find(optionSets, c.args.ptr());
    NSDictionary *attributes = c.rt.bridge().toHost(c.args.ptr());
    const GuestAddr record = c.args.ptr(), out = c.args.ptr();
    if (!out || width <= 0 || height <= 0) return c.ret(uint32_t(kParamErr));
    auto s = std::make_shared<Session>();
    s->width = width, s->height = height, s->scale = scale > 0 ? scale : 600, s->type = writtenType(asked);
    if (record) s->callback = c.mem.read<uint32_t>(record), s->refcon = c.mem.read<uint32_t>(record + 4);
    const OSStatus status = VTCompressionSessionCreate(nullptr, width, height, s->type, nullptr, [attributes isKindOfClass:[NSDictionary class]] ? (CFDictionaryRef)attributes : nullptr,
                                                       nullptr, collect, s.get(), &s->host);
    const uint32_t word = CFSwapInt32HostToBig(asked), written = CFSwapInt32HostToBig(s->type);
    b32::log("ICMCompressionSessionCreate: %dx%d '%.4s' as '%.4s': %d", width, height, reinterpret_cast<const char *>(&word), reinterpret_cast<const char *>(&written), int(status));
    if (status != noErr || !s->host) return c.ret(uint32_t(kCodecErr));
    const Options o = options ? *options : Options{};
    VTSessionSetProperty(s->host, kVTCompressionPropertyKey_RealTime, kCFBooleanFalse);
    VTSessionSetProperty(s->host, kVTCompressionPropertyKey_AllowTemporalCompression, o.temporal ? kCFBooleanTrue : kCFBooleanFalse);
    VTSessionSetProperty(s->host, kVTCompressionPropertyKey_AllowFrameReordering, o.temporal && o.reordering ? kCFBooleanTrue : kCFBooleanFalse);
    if (o.keyInterval > 0) VTSessionSetProperty(s->host, kVTCompressionPropertyKey_MaxKeyFrameInterval, (CFNumberRef) @(o.keyInterval));
    if (o.dataRate > 0) VTSessionSetProperty(s->host, kVTCompressionPropertyKey_AverageBitRate, (CFNumberRef) @(int64_t(o.dataRate) * 8));
    else VTSessionSetProperty(s->host, kVTCompressionPropertyKey_Quality, (CFNumberRef) @(std::min(1.0, o.quality / 1024.0)));
    if (o.frameRate > 0) VTSessionSetProperty(s->host, kVTCompressionPropertyKey_ExpectedFrameRate, (CFNumberRef) @(o.frameRate));
    s->handle = c.heap.calloc(1, 16);
    {
        std::lock_guard guard(lock);
        sessions[s->handle] = s;
    }
    c.mem.write<uint32_t>(out, s->handle);
    c.ret(0);
}
B32_THUNK(_ICMCompressionSessionRetain) {
    const GuestAddr handle = c.args.ptr();
    if (auto s = find(sessions, handle)) s->references++;
    c.ret(handle);
}
B32_THUNK(_ICMCompressionSessionRelease) {
    const GuestAddr handle = c.args.ptr();
    auto s = find(sessions, handle);
    if (!s || --s->references > 0) return;
    VTCompressionSessionInvalidate(s->host);
    CFRelease(s->host);
    for (Encoded &e : s->done)
        if (e.sample) CFRelease(e.sample);
    std::lock_guard guard(lock);
    sessions.erase(handle);
    c.heap.free(handle);
}
// OSStatus ICMCompressionSessionEncodeFrame(session, CVPixelBufferRef, TimeValue64 display, TimeValue64 duration, ICMValidTimeFlags, frame options,
// ICMSourceTrackingCallbackRecord *, void *). The flags: 1 the time is valid, 2 the duration is.
B32_THUNK(_ICMCompressionSessionEncodeFrame) {
    auto s = find(sessions, c.args.ptr());
    CVPixelBufferRef buffer = (CVPixelBufferRef)c.rt.bridge().toHost(c.args.ptr());
    const int64_t at = int64_t(c.args.u64()), lasts = int64_t(c.args.u64());
    const uint32_t valid = c.args.u32();
    const GuestAddr given = c.args.ptr(), tracking = c.args.ptr(), sourceRef = c.args.ptr();
    if (!s || !buffer) return c.ret(uint32_t(kParamErr));
    bool key = false;
    {
        std::lock_guard guard(lock);
        if (auto it = frameOptions.find(given); it != frameOptions.end()) key = it->second;
    }
    const int64_t time = valid & 1 ? at : s->lastEnd;
    const CMTime duration = valid & 2 ? CMTimeMake(lasts, s->scale) : kCMTimeInvalid;
    s->lastEnd = time + (valid & 2 ? lasts : 0);
    const OSStatus status = VTCompressionSessionEncodeFrame(s->host, buffer, CMTimeMake(time, s->scale), duration,
                                                            key ? (CFDictionaryRef) @{(id)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nullptr, nullptr, nullptr);
    // ICMSourceTrackingCallbackRecord { callback, refcon }: void callback(void *refcon, ICMSourceTrackingFlags, void *sourceFrameRefCon, void *). The source frame
    // was read (1 << 1, released its pixel buffer).
    if (tracking)
        if (const GuestAddr callback = c.mem.read<uint32_t>(tracking)) c.cpu.call(callback, {c.mem.read<uint32_t>(tracking + 4), 3, sourceRef, 0});
    deliver(c, s);
    c.ret(status == noErr ? 0u : uint32_t(kCodecErr));
}
// OSStatus ICMCompressionSessionCompleteFrames(session, Boolean all, TimeValue64 until, TimeValue64 next)
B32_THUNK(_ICMCompressionSessionCompleteFrames) {
    auto s = find(sessions, c.args.ptr());
    const bool all = (c.args.u32() & 0xFF) != 0;
    const int64_t until = int64_t(c.args.u64());
    if (!s) return c.ret(uint32_t(kParamErr));
    const OSStatus status = VTCompressionSessionCompleteFrames(s->host, all ? kCMTimeInvalid : CMTimeMake(until, s->scale));
    deliver(c, s);
    c.ret(status == noErr ? 0u : uint32_t(kCodecErr));
}
// OSStatus ICMCompressionSessionGetProperty(session, class, property, ByteCount, void *, ByteCount *used): the time scale ('tscl'), the attributes of its pixel
// buffers ('batt'), their pool ('pool') and the image description ('idsc'), which is known after the first frame.
B32_THUNK(_ICMCompressionSessionGetProperty) {
    auto s = find(sessions, c.args.ptr());
    c.args.u32();
    const uint32_t property = c.args.u32(), size = c.args.u32();
    const GuestAddr out = c.args.ptr(), used = c.args.ptr();
    if (!s) return c.ret(uint32_t(kParamErr));
    switch (property) {
    case 'tscl': return c.ret(uint32_t(giveValue<int32_t>(c, out, size, used, s->scale)));
    case 'pool': {
        CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(s->host);
        return c.ret(pool ? uint32_t(giveValue<uint32_t>(c, out, size, used, c.rt.bridge().toGuest((id)pool))) : uint32_t(kNotSupported));
    }
    case 'batt': {
        CFDictionaryRef wanted = nullptr;
        VTSessionCopyProperty(s->host, kVTCompressionPropertyKey_VideoEncoderPixelBufferAttributes, nullptr, &wanted);
        NSDictionary *plain = wanted ? [(NSDictionary *)wanted autorelease]
                                     : @{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_422YpCbCr8), (id)kCVPixelBufferWidthKey : @(s->width),
                                         (id)kCVPixelBufferHeightKey : @(s->height)};
        return c.ret(uint32_t(giveValue<uint32_t>(c, out, size, used, c.rt.bridge().toGuest(plain))));
    }
    case 'idsc': return c.ret(s->description ? uint32_t(giveValue<uint32_t>(c, out, size, used, s->description)) : uint32_t(kNotSupported));
    default: return c.ret(uint32_t(kNotSupported));
    }
}
B32_THUNK(_ICMCompressionSessionSetProperty) { c.ret(0); }
B32_THUNK(_ICMCompressionSessionGetTimeScale) {
    auto s = find(sessions, c.args.ptr());
    c.ret(s ? uint32_t(s->scale) : 0);
}
B32_THUNK(_ICMCompressionSessionGetPixelBufferPool) {
    auto s = find(sessions, c.args.ptr());
    CVPixelBufferPoolRef pool = s ? VTCompressionSessionGetPixelBufferPool(s->host) : nullptr;
    c.ret(pool ? c.rt.bridge().toGuest((id)pool) : 0);
}
B32_THUNK(_ICMCompressionSessionGetImageDescription) {
    auto s = find(sessions, c.args.ptr());
    const GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, s ? s->description : 0);
    c.ret(s && s->description ? 0u : uint32_t(kParamErr));
}
// One pass is made: the sessions do not offer more.
B32_THUNK(_ICMCompressionSessionSupportsMultiPassEncoding) {
    c.args.ptr(), c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_ICMCompressionSessionBeginPass) { c.ret(0); }
B32_THUNK(_ICMCompressionSessionEndPass) { c.ret(0); }
B32_THUNK(_ICMCompressionSessionProcessBetweenPasses) {
    c.args.ptr(), c.args.u32();
    if (GuestAddr done = c.args.ptr()) c.mem.write<uint8_t>(done, 1);
    if (GuestAddr next = c.args.ptr()) c.mem.write<uint32_t>(next, 0);
    c.ret(0);
}
B32_THUNK(_ICMMultiPassStorageCreateWithTemporaryFile) {
    for (int i = 0; i < 4; i++) c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.heap.calloc(1, 16));
    c.ret(0);
}
B32_THUNK(_ICMMultiPassStorageRelease) { c.heap.free(c.args.ptr()); }
// OSStatus ICMCompressionFrameOptionsCreate(CFAllocatorRef, session, ICMCompressionFrameOptionsRef *), SetForceKeyFrame(options, Boolean), Release.
B32_THUNK(_ICMCompressionFrameOptionsCreate) {
    c.args.ptr(), c.args.ptr();
    const GuestAddr out = c.args.ptr(), handle = c.heap.calloc(1, 16);
    std::lock_guard guard(lock);
    frameOptions[handle] = false;
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
B32_THUNK(_ICMCompressionFrameOptionsSetForceKeyFrame) {
    const GuestAddr handle = c.args.ptr();
    std::lock_guard guard(lock);
    frameOptions[handle] = (c.args.u32() & 0xFF) != 0;
    c.ret(0);
}
B32_THUNK(_ICMCompressionFrameOptionsRelease) {
    const GuestAddr handle = c.args.ptr();
    std::lock_guard guard(lock);
    if (frameOptions.erase(handle)) c.heap.free(handle);
}

// ICMEncodedFrame's parts. MediaSampleFlags: 1 for a frame that is not a key frame. The frame types are 'I' and 'P'.
B32_THUNK(_ICMEncodedFrameRetain) {
    const GuestAddr handle = c.args.ptr();
    if (auto f = find(frames, handle)) f->references++;
    c.ret(handle);
}
B32_THUNK(_ICMEncodedFrameRelease) {
    const GuestAddr handle = c.args.ptr();
    std::lock_guard guard(lock);
    if (auto f = find(frames, handle); f && --f->references == 0) frames.erase(handle), c.heap.free(f->data), c.heap.free(handle);
}
B32_THUNK(_ICMEncodedFrameGetDataPtr) {
    auto f = find(frames, c.args.ptr());
    c.ret(f ? f->data : 0);
}
B32_THUNK(_ICMEncodedFrameGetDataSize) {
    auto f = find(frames, c.args.ptr());
    c.ret(f ? f->size : 0);
}
B32_THUNK(_ICMEncodedFrameGetBufferSize) {
    auto f = find(frames, c.args.ptr());
    c.ret(f ? f->size : 0);
}
B32_THUNK(_ICMEncodedFrameGetDecodeTimeStamp) {
    auto f = find(frames, c.args.ptr());
    c.ret64(uint64_t(f ? f->decode : 0));
}
B32_THUNK(_ICMEncodedFrameGetDisplayTimeStamp) {
    auto f = find(frames, c.args.ptr());
    c.ret64(uint64_t(f ? f->display : 0));
}
B32_THUNK(_ICMEncodedFrameGetDisplayOffset) {
    auto f = find(frames, c.args.ptr());
    c.ret64(uint64_t(f ? f->display - f->decode : 0));
}
B32_THUNK(_ICMEncodedFrameGetDecodeDuration) {
    auto f = find(frames, c.args.ptr());
    c.ret64(uint64_t(f ? f->lasts : 0));
}
B32_THUNK(_ICMEncodedFrameGetDisplayDuration) {
    auto f = find(frames, c.args.ptr());
    c.ret64(uint64_t(f ? f->lasts : 0));
}
B32_THUNK(_ICMEncodedFrameGetTimeScale) {
    auto f = find(frames, c.args.ptr());
    c.ret(f ? uint32_t(f->scale) : 0);
}
B32_THUNK(_ICMEncodedFrameGetMediaSampleFlags) {
    auto f = find(frames, c.args.ptr());
    c.ret(f && !f->key ? 1 : 0);
}
B32_THUNK(_ICMEncodedFrameGetFrameType) {
    auto f = find(frames, c.args.ptr());
    c.ret(!f ? 0 : f->key ? 'I' : 'P');
}
B32_THUNK(_ICMEncodedFrameGetValidTimeFlags) { c.ret(0xF); }
B32_THUNK(_ICMEncodedFrameGetImageDescription) {
    auto f = find(frames, c.args.ptr());
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, f ? f->description : 0);
    c.ret(f ? 0u : uint32_t(kParamErr));
}
// OSErr AddMediaSampleFromEncodedFrame(Media, ICMEncodedFrameRef, TimeValue64 *decodeTime)
B32_THUNK(_AddMediaSampleFromEncodedFrame) {
    const GuestAddr media = c.args.ptr();
    auto f = find(frames, c.args.ptr());
    const GuestAddr out = c.args.ptr();
    if (!f) return c.ret(uint32_t(kParamErr));
    int64_t when = 0;
    const int32_t status = b32::appkit::addWrittenSample(c, media, f->data, f->size, uint32_t(f->lasts), int32_t(f->display - f->decode), f->description, 1, f->key, &when);
    if (out) c.mem.write<int64_t>(out, when);
    c.ret(uint32_t(status));
}
// ComponentResult SCCopyCompressionSessionOptions(ComponentInstance, ICMCompressionSessionOptionsRef *): the standard compression component's settings.
B32_THUNK(_SCCopyCompressionSessionOptions) {
    const GuestAddr instance = c.args.ptr(), out = c.args.ptr();
    if (!out) return c.ret(uint32_t(kParamErr));
    Options o;
    b32::appkit::compressionSettings(instance, o.quality, o.frameRate, o.keyInterval);
    o.temporal = true;
    c.mem.write<uint32_t>(out, newOptions(c, o));
    c.ret(0);
}

// --- decompression sessions ------------------------------------------------------------------------------------------
// OSStatus ICMDecompressionSessionCreate(CFAllocatorRef, ImageDescriptionHandle, options, CFDictionaryRef destinationAttributes, ICMDecompressionTrackingCallbackRecord *{
// callback, refcon }, ICMDecompressionSessionRef *), and DecodeFrame(session, const UInt8 *, ByteCount, frame options, const ICMFrameTimeRecord *, void *refcon): each
// frame as a pixel buffer to the program's callback, at once. Uncompressed kinds are copied into one (Video Ambush's yuv4qt gives 'y420' frames to a
// compression session so), and the others are decompressed by VideoToolbox.
namespace {
struct Decoder {
    VTDecompressionSessionRef host = nullptr;
    CMVideoFormatDescriptionRef format = nullptr;
    VTPixelTransferSessionRef transfer = nullptr;
    int width = 0, height = 0, depth = 24, references = 1;
    uint32_t type = 0, wanted = 0;
    GuestAddr callback = 0, refcon = 0;
};
std::unordered_map<GuestAddr, std::shared_ptr<Decoder>> decoders;

CVPixelBufferRef newBuffer(int width, int height, uint32_t format) {
    CVPixelBufferRef buffer = nullptr;
    CVPixelBufferCreate(nullptr, size_t(width), size_t(height), format, (CFDictionaryRef) @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}}, &buffer);
    return buffer;
}
void copyRows(uint8_t *to, size_t toRow, const uint8_t *from, size_t fromRow, size_t bytes, int rows) {
    for (int y = 0; y < rows; y++) std::memcpy(to + size_t(y) * toRow, from + size_t(y) * fromRow, bytes);
}
// An uncompressed frame, or nullptr for a kind that is not one: QuickTime's layouts have no padding but an even width for the 4:2:2 kinds.
CVPixelBufferRef uncompressed(const Decoder &d, const uint8_t *data, size_t size) {
    const size_t w = size_t(d.width), h = size_t(d.height), even = (w + 1) & ~size_t(1);
    auto packed = [&](uint32_t format, size_t row, size_t bytes, bool flipChroma) -> CVPixelBufferRef {
        if (size < row * h) return nullptr;
        CVPixelBufferRef buffer = newBuffer(d.width, d.height, format);
        if (!buffer) return nullptr;
        CVPixelBufferLockBaseAddress(buffer, 0);
        auto *to = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(buffer));
        const size_t toRow = CVPixelBufferGetBytesPerRow(buffer);
        copyRows(to, toRow, data, row, std::min(bytes, toRow), d.height);
        if (flipChroma)
            for (size_t y = 0; y < h; y++)
                for (size_t x = 1; x < bytes; x += 2) to[y * toRow + x] ^= 0x80;
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        return buffer;
    };
    switch (d.type) {
    case '2vuy': return packed(kCVPixelFormatType_422YpCbCr8, even * 2, even * 2, false);
    case 'yuvs': return packed(kCVPixelFormatType_422YpCbCr8_yuvs, even * 2, even * 2, false);
    case 'yuvu': return packed(kCVPixelFormatType_422YpCbCr8_yuvs, even * 2, even * 2, true);  // its chroma is signed
    case 'v408': return packed(kCVPixelFormatType_4444YpCbCrA8, w * 4, w * 4, false);
    case 'v308': return packed(kCVPixelFormatType_444YpCbCr8, w * 3, w * 3, false);
    case 'raw ': return d.depth == 32 ? packed(kCVPixelFormatType_32ARGB, w * 4, w * 4, false) : packed(kCVPixelFormatType_24RGB, w * 3, w * 3, false);
    case 'y420': {
        const size_t cw = (w + 1) / 2, ch = (h + 1) / 2;
        if (size < w * h + 2 * cw * ch) return nullptr;
        CVPixelBufferRef buffer = newBuffer(d.width, d.height, kCVPixelFormatType_420YpCbCr8Planar);
        if (!buffer) return nullptr;
        CVPixelBufferLockBaseAddress(buffer, 0);
        const uint8_t *planes[3] = {data, data + w * h, data + w * h + cw * ch};
        size_t rows[3] = {w, cw, cw};
        // PlanarPixmapInfoYUV420 (ImageCompression.h), before the planes: an offset and a row's bytes for each, in big-endian order.
        auto big = [&](size_t at) { return size_t(data[at]) << 24 | size_t(data[at + 1]) << 16 | size_t(data[at + 2]) << 8 | data[at + 3]; };
        if (size >= 24) {
            bool header = true;
            for (size_t i = 0; i < 3; i++) {
                const size_t offset = big(i * 8), row = big(i * 8 + 4), need = i ? ch : h, wide = i ? cw : w;
                header = header && offset >= 24 && row >= wide && row < 65536 && offset + row * (need - 1) + wide <= size;
            }
            if (header)
                for (size_t i = 0; i < 3; i++) planes[i] = data + big(i * 8), rows[i] = big(i * 8 + 4);
        }
        for (size_t i = 0; i < 3; i++)
            copyRows(static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, i)), CVPixelBufferGetBytesPerRowOfPlane(buffer, i), planes[i], rows[i],
                     i ? cw : w, int(i ? ch : h));
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        return buffer;
    }
    default: return nullptr;
    }
}
CVPixelBufferRef decompressed(Decoder &d, const uint8_t *data, size_t size) {
    CMBlockBufferRef block = nullptr;
    if (CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, size, nullptr, nullptr, 0, size, kCMBlockBufferAssureMemoryNowFlag, &block) != noErr) return nullptr;
    CMBlockBufferReplaceDataBytes(data, block, 0, size);
    CMSampleBufferRef sample = nullptr;
    CMSampleBufferCreateReady(nullptr, block, d.format, 1, 0, nullptr, 1, &size, &sample);
    CFRelease(block);
    __block CVPixelBufferRef found = nullptr;
    if (sample) {
        VTDecompressionSessionDecodeFrameWithOutputHandler(d.host, sample, 0, nullptr, ^(OSStatus, VTDecodeInfoFlags, CVImageBufferRef image, CMTime, CMTime) {
            if (image) found = CVPixelBufferRetain(image);
        });
        VTDecompressionSessionWaitForAsynchronousFrames(d.host);
        CFRelease(sample);
    }
    return found;
}
}  // namespace
B32_THUNK(_ICMDecompressionSessionCreate) {
    c.args.ptr();
    const GuestAddr handle = c.args.ptr();
    c.args.ptr();
    NSDictionary *attributes = c.rt.bridge().toHost(c.args.ptr());
    const GuestAddr record = c.args.ptr(), out = c.args.ptr(), at = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!at || !out) return c.ret(uint32_t(kParamErr));
    auto d = std::make_shared<Decoder>();
    d->type = c.mem.read<uint32_t>(at + 4), d->width = c.mem.read<int16_t>(at + 32), d->height = c.mem.read<int16_t>(at + 34), d->depth = c.mem.read<int16_t>(at + 82);
    if (record) d->callback = c.mem.read<uint32_t>(record), d->refcon = c.mem.read<uint32_t>(record + 4);
    if ([attributes isKindOfClass:[NSDictionary class]]) {
        id format = attributes[(id)kCVPixelBufferPixelFormatTypeKey];
        if ([format isKindOfClass:[NSArray class]]) format = [format firstObject];
        if ([format isKindOfClass:[NSNumber class]]) d->wanted = [format unsignedIntValue];
    }
    const bool plain = d->type == '2vuy' || d->type == 'yuvs' || d->type == 'yuvu' || d->type == 'v408' || d->type == 'v308' || d->type == 'raw ' || d->type == 'y420';
    const uint32_t word = CFSwapInt32HostToBig(d->type);
    if (!plain) {
        // The codec's setup atoms follow the description's 86 bytes, in the file's byte order.
        NSMutableDictionary *atoms = [NSMutableDictionary dictionary];
        const uint32_t size = c.mem.read<uint32_t>(at);
        for (uint32_t p = 86; p + 8 <= size;) {
            const uint8_t *atom = c.mem.ptr<uint8_t>(at + p);
            const uint32_t length = uint32_t(atom[0]) << 24 | uint32_t(atom[1]) << 16 | uint32_t(atom[2]) << 8 | atom[3];
            if (length < 8 || p + length > size) break;
            NSString *name = [[[NSString alloc] initWithBytes:atom + 4 length:4 encoding:NSMacOSRomanStringEncoding] autorelease];
            atoms[name] = [NSData dataWithBytes:atom + 8 length:length - 8];
            p += length;
        }
        CMVideoFormatDescriptionCreate(nullptr, d->type, d->width, d->height,
                                       atoms.count ? (CFDictionaryRef) @{(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms : atoms} : nullptr, &d->format);
        const OSStatus status = d->format ? VTDecompressionSessionCreate(nullptr, d->format, nullptr, nullptr, nullptr, &d->host) : OSStatus(kCodecErr);
        if (status != noErr) {
            b32::log("ICMDecompressionSessionCreate: '%.4s' is not decompressed here (%d)", reinterpret_cast<const char *>(&word), int(status));
            if (d->format) CFRelease(d->format);
            return c.ret(uint32_t(kCodecErr));
        }
    }
    b32::log("ICMDecompressionSessionCreate: %dx%d '%.4s'", d->width, d->height, reinterpret_cast<const char *>(&word));
    const GuestAddr made = c.heap.calloc(1, 16);
    std::lock_guard guard(lock);
    decoders[made] = d;
    c.mem.write<uint32_t>(out, made);
    c.ret(0);
}
B32_THUNK(_ICMDecompressionSessionDecodeFrame) {
    auto d = find(decoders, c.args.ptr());
    const GuestAddr data = c.args.ptr();
    const uint32_t size = c.args.u32();
    c.args.ptr();
    const GuestAddr time = c.args.ptr(), sourceRef = c.args.ptr();
    if (!d || !data) return c.ret(uint32_t(kParamErr));
    const uint8_t *bytes = c.mem.ptr<uint8_t>(data);
    CVPixelBufferRef buffer = d->host ? decompressed(*d, bytes, size) : uncompressed(*d, bytes, size);
    if (buffer && d->wanted && CVPixelBufferGetPixelFormatType(buffer) != d->wanted) {
        if (!d->transfer) VTPixelTransferSessionCreate(nullptr, &d->transfer);
        CVPixelBufferRef converted = newBuffer(d->width, d->height, d->wanted);
        if (converted && d->transfer && VTPixelTransferSessionTransferImage(d->transfer, buffer, converted) == noErr) std::swap(buffer, converted);
        if (converted) CVPixelBufferRelease(converted);
    }
    // ICMFrameTimeRecord: value 0 (64 bits), scale 8, base 12, duration 16. Its callback: (refcon, OSStatus, flags, CVPixelBufferRef, TimeValue64 display, TimeValue64
    // duration, ICMValidTimeFlags, void *reserved, void *sourceFrameRefCon). Flags: last call 1, source data released 2, emitting a frame 4, decoded 8.
    const int64_t display = time ? c.mem.read<int64_t>(time) : 0, lasts = time ? c.mem.read<int32_t>(time + 16) : 0;
    if (d->callback)
        c.cpu.call(d->callback, {d->refcon, buffer ? 0u : uint32_t(kCodecErr), buffer ? 15u : 3u, buffer ? c.rt.bridge().toGuest((id)buffer) : 0, uint32_t(display),
                                 uint32_t(uint64_t(display) >> 32), uint32_t(lasts), uint32_t(uint64_t(lasts) >> 32), time ? 3u : 0u, 0, sourceRef});
    if (buffer) CVPixelBufferRelease(buffer);
    c.ret(buffer ? 0u : uint32_t(kCodecErr));
}
B32_THUNK(_ICMDecompressionSessionSetNonScheduledDisplayTime) { c.ret(0); }
B32_THUNK(_ICMDecompressionSessionFlush) { c.ret(0); }
B32_THUNK(_ICMDecompressionSessionRetain) {
    const GuestAddr handle = c.args.ptr();
    if (auto d = find(decoders, handle)) d->references++;
    c.ret(handle);
}
B32_THUNK(_ICMDecompressionSessionRelease) {
    const GuestAddr handle = c.args.ptr();
    std::lock_guard guard(lock);
    auto d = find(decoders, handle);
    if (!d || --d->references > 0) return;
    if (d->host) VTDecompressionSessionInvalidate(d->host), CFRelease(d->host);
    if (d->format) CFRelease(d->format);
    if (d->transfer) CFRelease(d->transfer);
    decoders.erase(handle);
    c.heap.free(handle);
}
