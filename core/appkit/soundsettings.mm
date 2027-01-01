// The sound settings of QuickTime's standard compression component ('scdi' 'audi'), as the component properties of class 'scda' (QuickTimeComponents.h):
// the format, channel layout, bit rate and magic cookie it is set to, and the lists of what it can be set to, from today's Audio Toolbox. iShowU HD.
#include "core/appkit/moviewriter.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/objc/Bridge.h"
#include "core/thunks/Thunks.h"

#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

#include <mutex>
#include <unordered_map>
#include <vector>

using b32::Call;
using b32::GuestAddr;

namespace {
constexpr int32_t kNotSupported = -2195, kBadValueSize = -2184;  // kQTPropertyNotSupportedErr, kQTPropertyBadValueSizeErr
constexpr uint32_t kCanSet = 1 << 1, kCanGet = 1 << 3, kMustBeReleased = 1 << 5, kIsCFType = 1 << 6;  // ComponentPropertyInfo's flags
constexpr uint32_t kSoundClass = 'scda';

struct Sound {
    AudioStreamBasicDescription format = {44100, kAudioFormatLinearPCM, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
    AudioChannelLayoutTag layout = kAudioChannelLayoutTag_Stereo;
    std::vector<uint8_t> cookie;  // as the program set it, or empty
};
std::mutex lock;
std::unordered_map<GuestAddr, Sound> sounds;

// The formats that QuickTime listed and today's Audio Toolbox writes.
std::vector<uint32_t> formats() {
    std::vector<uint32_t> known;
    UInt32 size = 0;
    if (!AudioFormatGetPropertyInfo(kAudioFormatProperty_EncodeFormatIDs, 0, nullptr, &size)) {
        known.resize(size / 4);
        if (AudioFormatGetProperty(kAudioFormatProperty_EncodeFormatIDs, 0, nullptr, &size, known.data())) known.clear();
    }
    std::vector<uint32_t> out = {kAudioFormatLinearPCM};
    for (uint32_t type : {kAudioFormatMPEG4AAC, kAudioFormatAppleLossless, kAudioFormatAppleIMA4, kAudioFormatULaw, kAudioFormatALaw})
        if (std::find(known.begin(), known.end(), type) != known.end()) out.push_back(type);
    return out;
}
NSString *formatName(uint32_t type) {
    AudioStreamBasicDescription format = {};
    format.mFormatID = type;
    CFStringRef name = nullptr;
    UInt32 size = sizeof name;
    if (type == kAudioFormatLinearPCM) return @"Linear PCM";  // the general name, where the Audio Toolbox describes one kind of it
    return AudioFormatGetProperty(kAudioFormatProperty_FormatName, sizeof format, &format, &size, &name) || !name ? @"" : CFBridgingRelease(name);
}
NSString *layoutName(uint32_t tag) {
    AudioChannelLayout layout = {};
    layout.mChannelLayoutTag = tag;
    CFStringRef name = nullptr;
    UInt32 size = sizeof name;
    return AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutName, sizeof layout, &layout, &size, &name) || !name ? @"" : CFBridgingRelease(name);
}
// A converter to the format, for the bit rate and the magic cookie that its encoder has.
std::vector<uint8_t> converterProperty(const AudioStreamBasicDescription &to, AudioConverterPropertyID property) {
    std::vector<uint8_t> out;
    if (to.mFormatID == kAudioFormatLinearPCM) return out;
    const UInt32 channels = to.mChannelsPerFrame ?: 2;
    const AudioStreamBasicDescription from = {to.mSampleRate ?: 44100, kAudioFormatLinearPCM, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                              channels * 2, 1, channels * 2, channels, 16, 0};
    AudioConverterRef converter = nullptr;
    if (AudioConverterNew(&from, &to, &converter)) return out;
    UInt32 size = 0;
    if (!AudioConverterGetPropertyInfo(converter, property, &size, nullptr) && size) {
        out.resize(size);
        if (AudioConverterGetProperty(converter, property, &size, out.data())) size = 0;
        out.resize(size);
    }
    AudioConverterDispose(converter);
    return out;
}

// The value of a property as the program's bytes, or a list of names in `object`. False for one that it does not have.
bool valueOf(const Sound &s, uint32_t property, std::vector<uint8_t> &bytes, NSArray **object, uint32_t &flags) {
    auto words = [&](std::initializer_list<uint32_t> list) {
        for (uint32_t w : list) bytes.insert(bytes.end(), reinterpret_cast<uint8_t *>(&w), reinterpret_cast<uint8_t *>(&w) + 4);
    };
    flags = kCanGet;
    const AudioStreamBasicDescription &f = s.format;
    switch (property) {
    case 'osbd':
        bytes.resize(8);
        std::memcpy(bytes.data(), &f.mSampleRate, 8);
        words({f.mFormatID, f.mFormatFlags, f.mBytesPerPacket, f.mFramesPerPacket, f.mBytesPerFrame, f.mChannelsPerFrame, f.mBitsPerChannel, 0});
        flags |= kCanSet;
        return true;
    case 'brat':
        bytes = converterProperty(f, kAudioConverterEncodeBitRate);
        bytes.resize(4);
        return true;
    case 'kuki':
        bytes = s.cookie.empty() ? converterProperty(f, kAudioConverterCompressionMagicCookie) : s.cookie;
        flags |= kCanSet;
        return true;
    case 'clay':
        words({s.layout, 0, 0, 0, 0, 0, 0, 0});  // room for one description, which is not in use
        flags |= kCanSet;
        return true;
    case 'acf#':
        for (uint32_t type : formats()) words({type});
        return true;
    case 'avl#':
        words({kAudioChannelLayoutTag_Mono, kAudioChannelLayoutTag_Stereo});
        return true;
    case 'cnm#':
    case 'vln#': {
        NSMutableArray *names = [NSMutableArray array];
        if (property == 'cnm#')
            for (uint32_t type : formats()) [names addObject:formatName(type)];
        else
            for (uint32_t tag : {kAudioChannelLayoutTag_Mono, kAudioChannelLayoutTag_Stereo}) [names addObject:layoutName(tag)];
        *object = names;
        flags |= kMustBeReleased | kIsCFType;
        return true;
    }
    }
    return false;
}
void note(const char *call, uint32_t kind, uint32_t property) {
    const uint32_t k = __builtin_bswap32(kind), p = __builtin_bswap32(property);
    b32::log("%s: no property '%.4s' '%.4s'", call, reinterpret_cast<const char *>(&k), reinterpret_cast<const char *>(&p));
}
}  // namespace

void b32::appkit::forgetSoundSettings(GuestAddr instance) {
    std::lock_guard guard(lock);
    sounds.erase(instance);
}

AudioStreamBasicDescription b32::appkit::soundFormat(GuestAddr instance) {
    std::lock_guard guard(lock);
    auto it = sounds.find(instance);
    return it == sounds.end() ? Sound().format : it->second.format;
}
void b32::appkit::setSoundFormat(GuestAddr instance, const AudioStreamBasicDescription &format) {
    std::lock_guard guard(lock);
    sounds[instance].format = format;
    sounds[instance].layout = format.mChannelsPerFrame == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo;
}

// ComponentResult QTGetComponentPropertyInfo(ComponentInstance, ComponentPropertyClass, ComponentPropertyID, ComponentValueType *, ByteCount *size,
// UInt32 *flags), QTGetComponentProperty(instance, class, ID, ByteCount, void *value, ByteCount *used), QTSetComponentProperty(instance, class, ID, ByteCount,
// const void *value). A component that is not the compression one has no property here.
B32_THUNK(_QTGetComponentPropertyInfo) {
    const GuestAddr instance = c.args.ptr();
    const uint32_t kind = c.args.u32(), property = c.args.u32();
    const GuestAddr typeOut = c.args.ptr(), sizeOut = c.args.ptr(), flagsOut = c.args.ptr();
    std::vector<uint8_t> bytes;
    NSArray *object = nil;
    uint32_t flags = 0;
    std::lock_guard guard(lock);
    if (kind != kSoundClass || !b32::appkit::isCompressionComponent(instance) || !valueOf(sounds[instance], property, bytes, &object, flags)) {
        note("QTGetComponentPropertyInfo", kind, property);
        return c.ret(uint32_t(kNotSupported));
    }
    if (typeOut) c.mem.write<uint32_t>(typeOut, property);
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, object ? 4 : uint32_t(bytes.size()));
    if (flagsOut) c.mem.write<uint32_t>(flagsOut, flags);
    c.ret(0);
}
B32_THUNK(_QTGetComponentProperty) {
    const GuestAddr instance = c.args.ptr();
    const uint32_t kind = c.args.u32(), property = c.args.u32(), size = c.args.u32();
    const GuestAddr out = c.args.ptr(), used = c.args.ptr();
    std::vector<uint8_t> bytes;
    NSArray *object = nil;
    uint32_t flags = 0;
    std::lock_guard guard(lock);
    if (kind != kSoundClass || !b32::appkit::isCompressionComponent(instance) || !valueOf(sounds[instance], property, bytes, &object, flags)) {
        note("QTGetComponentProperty", kind, property);
        return c.ret(uint32_t(kNotSupported));
    }
    const uint32_t whole = object ? 4 : uint32_t(bytes.size());
    const bool list = (property & 0xff) == '#' && !object;  // as much of a list as there is room for
    if (!out || (size < whole && !list)) return c.ret(uint32_t(kBadValueSize));
    if (object) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([object retain]));
    else if (std::min(size, whole)) c.mem.copyIn(out, bytes.data(), std::min(size, whole));
    if (used) c.mem.write<uint32_t>(used, std::min(size, whole));
    c.ret(0);
}
B32_THUNK(_QTSetComponentProperty) {
    const GuestAddr instance = c.args.ptr();
    const uint32_t kind = c.args.u32(), property = c.args.u32(), size = c.args.u32();
    const GuestAddr in = c.args.ptr();
    std::lock_guard guard(lock);
    if (kind != kSoundClass || !b32::appkit::isCompressionComponent(instance)) {
        note("QTSetComponentProperty", kind, property);
        return c.ret(uint32_t(kNotSupported));
    }
    Sound &s = sounds[instance];
    if (property == 'osbd') {
        if (!in || size < 40) return c.ret(uint32_t(kBadValueSize));
        AudioStreamBasicDescription f = {};
        f.mSampleRate = c.mem.read<double>(in);
        UInt32 *fields = &f.mFormatID;
        for (uint32_t i = 0; i < 8; i++) fields[i] = c.mem.read<uint32_t>(in + 8 + i * 4);
        UInt32 whole = sizeof f;
        if (f.mFormatID != kAudioFormatLinearPCM) AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nullptr, &whole, &f);  // the packet's size
        if (f.mFormatID != s.format.mFormatID) s.cookie.clear();
        s.format = f;
        s.layout = f.mChannelsPerFrame == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo;
    } else if (property == 'clay') {
        if (!in || size < 4) return c.ret(uint32_t(kBadValueSize));
        if (const uint32_t tag = c.mem.read<uint32_t>(in)) s.layout = tag;
    } else if (property == 'kuki') {
        s.cookie.assign(in && size ? c.mem.ptr<uint8_t>(in) : nullptr, in && size ? c.mem.ptr<uint8_t>(in) + size : nullptr);
    } else if (property != 'xprc') {  // the dialog's extra procedures, and no dialog shows
        note("QTSetComponentProperty", kind, property);
        return c.ret(uint32_t(kNotSupported));
    }
    c.ret(0);
}
