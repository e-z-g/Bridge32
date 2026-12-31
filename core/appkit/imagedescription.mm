// QuickTime's image descriptions, and a sound description at the end. An image description has what a movie's picture is coded with, its size,
// and its extensions, among them the shape of its pixels ('pasp'), its color ('colr'), its fields ('fiel') and the part to show ('clap').
// JES Extensifier reads and writes them.
//
// An ImageDescription (ImageCompression.h) is 86 bytes, then the extensions, each a size, a type and its contents. The first 86 bytes
// are in the program's byte order. Extensions are big-endian always, sizes and types included (Apple's Q&A "Sample
// Description Endianness", DTS40007467). The extension calls pass their contents so, and the property calls in the program's byte order.
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/moviewriter.h"
#include "core/thunks/Thunks.h"
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#include <algorithm>
#include <cstring>
#include <optional>
#include <vector>
using b32::Call;
using b32::GuestAddr;

namespace {
constexpr uint32_t kHeader = 86;
constexpr int32_t kNoExtension = -8971;  // codecExtensionNotFoundErr
constexpr int32_t kNoProperty = -2195;   // kQTPropertyNotSupportedErr
constexpr int32_t kBadParameter = -50;   // paramErr

uint32_t big32(const uint8_t *p) { return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3]; }
void putBig32(uint8_t *p, uint32_t v) { p[0] = uint8_t(v >> 24), p[1] = uint8_t(v >> 16), p[2] = uint8_t(v >> 8), p[3] = uint8_t(v); }

struct Extension {
    uint32_t type, at, size;  // where it starts, and its size with the 8 bytes of size and type
};
// The description's bytes as they are, its first four, its size, checked.
std::vector<uint8_t> bytesOf(Call &c, GuestAddr handle) {
    const GuestAddr d = handle ? c.mem.read<uint32_t>(handle) : 0;
    const uint32_t size = d ? c.mem.read<uint32_t>(d) : 0;
    if (size < kHeader || size > 1u << 24) return {};
    const uint8_t *p = c.mem.ptr<uint8_t>(d);
    return {p, p + size};
}
std::vector<Extension> extensionsIn(const std::vector<uint8_t> &d) {
    std::vector<Extension> found;
    for (uint32_t at = kHeader; at + 8 <= d.size();) {
        const uint32_t size = big32(&d[at]);
        if (size < 8 || size > d.size() - at) break;  // four zeros can end the list
        found.push_back({big32(&d[at + 4]), at, size});
        at += size;
    }
    return found;
}
void store(Call &c, GuestAddr handle, const std::vector<uint8_t> &d) {
    b32::appkit::setHandleSize(c, handle, uint32_t(d.size()));
    const GuestAddr to = c.mem.read<uint32_t>(handle);
    c.mem.copyIn(to, d.data(), d.size());
    c.mem.write<uint32_t>(to, uint32_t(d.size()));
}
// The index-th extension of a type, counted from 1.
std::optional<Extension> extensionOf(const std::vector<uint8_t> &d, uint32_t type, int32_t index) {
    for (const Extension &e : extensionsIn(d))
        if (e.type == type && --index == 0) return e;
    return std::nullopt;
}
void append(std::vector<uint8_t> &d, uint32_t type, const uint8_t *contents, uint32_t size) {
    // After the last extension, over the zeros that can end the list.
    const std::vector<Extension> all = extensionsIn(d);
    d.resize(all.empty() ? kHeader : all.back().at + all.back().size);
    uint8_t start[8];
    putBig32(start, size + 8), putBig32(start + 4, type);
    d.insert(d.end(), start, start + 8);
    d.insert(d.end(), contents, contents + size);
}
void erase(std::vector<uint8_t> &d, const Extension &e) { d.erase(d.begin() + e.at, d.begin() + e.at + e.size); }

// The properties that are an extension: its type, and the sizes of its fields in turn.
struct Property {
    uint32_t id, extension;
    std::vector<uint8_t> fields;
};
const Property *propertyOf(uint32_t id) {
    static const std::vector<Property> all = {
        {'nclc', 'colr', {4, 2, 2, 2}},  // 'nclc', primaries, transfer function, matrix
        {'pasp', 'pasp', {4, 4}},
        {'clap', 'clap', {4, 4, 4, 4, 4, 4, 4, 4}},
        {'fiel', 'fiel', {1, 1}},
        {'gama', 'gama', {4}},
    };
    for (const Property &p : all)
        if (p.id == id) return &p;
    return nullptr;
}
uint32_t sizeOf(const Property &p) {
    uint32_t size = 0;
    for (uint8_t f : p.fields) size += f;
    return size;
}
std::optional<Extension> extensionFor(const std::vector<uint8_t> &d, const Property &p) {
    for (const Extension &e : extensionsIn(d))
        // A 'colr' extension can have an ICC profile instead ('prof').
        if (e.type == p.extension && e.size >= 8 + sizeOf(p) && (p.id != 'nclc' || big32(&d[e.at + 8]) == 'nclc')) return e;
    return std::nullopt;
}
}  // namespace

// A track's own description, from Core Media, which writes it as a movie file has it. False when there is none.
bool b32::appkit::writeImageDescription(Call &c, CMFormatDescriptionRef format, GuestAddr handle) {
    CMBlockBufferRef block = nullptr;
    if (CMVideoFormatDescriptionCopyAsBigEndianImageDescriptionBlockBuffer(kCFAllocatorDefault, format, kCFStringEncodingMacRoman,
                                                                           kCMImageDescriptionFlavor_QuickTimeMovie, &block) != noErr || !block)
        return false;
    std::vector<uint8_t> d(CMBlockBufferGetDataLength(block));
    const bool copied = d.size() >= kHeader && CMBlockBufferCopyDataBytes(block, 0, d.size(), d.data()) == noErr;
    CFRelease(block);
    if (!copied) return false;
    return writeImageDescriptionBytes(c, d, handle);
}
// The same, from its bytes as a movie file has them.
bool b32::appkit::writeImageDescriptionBytes(Call &c, const std::vector<uint8_t> &d, GuestAddr handle) {
    if (d.size() < kHeader) return false;
    // The header's fields after the size, which store() writes, and the codec's name at 50, which is text.
    const std::vector<uint8_t> header(d.begin(), d.begin() + kHeader);
    store(c, handle, d);
    const GuestAddr to = c.mem.read<uint32_t>(handle);
    for (uint32_t at : {4u, 8u, 20u, 24u, 28u, 36u, 40u, 44u}) c.mem.write<uint32_t>(to + at, big32(&header[at]));
    for (uint32_t at : {12u, 14u, 16u, 18u, 32u, 34u, 48u, 82u, 84u}) c.mem.write<uint16_t>(to + at, uint16_t(header[at] << 8 | header[at + 1]));
    return true;
}

// OSErr CountImageDescriptionExtensionType(ImageDescriptionHandle, long type, long *count)
B32_THUNK(_CountImageDescriptionExtensionType) {
    const std::vector<uint8_t> d = bytesOf(c, c.args.ptr());
    const uint32_t type = c.args.u32();
    const GuestAddr out = c.args.ptr();
    if (d.empty() || !out) return c.ret(uint32_t(kBadParameter));
    uint32_t count = 0;
    for (const Extension &e : extensionsIn(d)) count += e.type == type;
    c.mem.write<uint32_t>(out, count);
    c.ret(0);
}
// OSErr GetNextImageDescriptionExtensionType(ImageDescriptionHandle, long *type): the type after *type, each once, 0 first and last.
B32_THUNK(_GetNextImageDescriptionExtensionType) {
    const std::vector<uint8_t> d = bytesOf(c, c.args.ptr());
    const GuestAddr out = c.args.ptr();
    if (d.empty() || !out) return c.ret(uint32_t(kBadParameter));
    std::vector<uint32_t> types;
    for (const Extension &e : extensionsIn(d))
        if (std::find(types.begin(), types.end(), e.type) == types.end()) types.push_back(e.type);
    const uint32_t last = c.mem.read<uint32_t>(out);
    size_t next = 0;
    if (last) next = size_t(std::find(types.begin(), types.end(), last) - types.begin()) + 1;
    c.mem.write<uint32_t>(out, next < types.size() ? types[next] : 0);
    c.ret(0);
}
// OSErr GetImageDescriptionExtension(ImageDescriptionHandle, Handle *, long type, long index): its contents, in a new handle.
B32_THUNK(_GetImageDescriptionExtension) {
    const std::vector<uint8_t> d = bytesOf(c, c.args.ptr());
    const GuestAddr out = c.args.ptr();
    const uint32_t type = c.args.u32();
    const int32_t index = c.args.i32();
    if (out) c.mem.write<uint32_t>(out, 0);
    if (d.empty() || !out) return c.ret(uint32_t(kBadParameter));
    const std::optional<Extension> e = extensionOf(d, type, index);
    if (!e) return c.ret(uint32_t(kNoExtension));
    const GuestAddr handle = b32::appkit::newHandleOfSize(c, e->size - 8);
    if (e->size > 8) c.mem.copyIn(c.mem.read<uint32_t>(handle), &d[e->at + 8], e->size - 8);
    c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
// OSErr AddImageDescriptionExtension(ImageDescriptionHandle, Handle contents, long type)
B32_THUNK(_AddImageDescriptionExtension) {
    const GuestAddr handle = c.args.ptr(), contents = c.args.ptr();
    const uint32_t type = c.args.u32();
    std::vector<uint8_t> d = bytesOf(c, handle);
    const GuestAddr from = contents ? c.mem.read<uint32_t>(contents) : 0;
    if (d.empty() || !from) return c.ret(uint32_t(kBadParameter));
    append(d, type, c.mem.ptr<uint8_t>(from), b32::appkit::handleSizeOf(c, contents));
    store(c, handle, d);
    c.ret(0);
}
// OSErr RemoveImageDescriptionExtension(ImageDescriptionHandle, long type, long index)
B32_THUNK(_RemoveImageDescriptionExtension) {
    const GuestAddr handle = c.args.ptr();
    const uint32_t type = c.args.u32();
    const int32_t index = c.args.i32();
    std::vector<uint8_t> d = bytesOf(c, handle);
    if (d.empty()) return c.ret(uint32_t(kBadParameter));
    const std::optional<Extension> e = extensionOf(d, type, index);
    if (!e) return c.ret(uint32_t(kNoExtension));
    erase(d, *e);
    store(c, handle, d);
    c.ret(0);
}

// OSStatus ICMImageDescriptionGetProperty(ImageDescriptionHandle, ComponentPropertyClass, ComponentPropertyID, ByteCount, void *,
// ByteCount *used): the coded size, and the properties that are extensions. The rest have no answer here.
B32_THUNK(_ICMImageDescriptionGetProperty) {
    const std::vector<uint8_t> d = bytesOf(c, c.args.ptr());
    const GuestAddr header = c.mem.read<uint32_t>(c.cpu.arg(0));
    const uint32_t kind = c.args.u32(), id = c.args.u32(), room = c.args.u32();
    const GuestAddr out = c.args.ptr(), used = c.args.ptr();
    if (used) c.mem.write<uint32_t>(used, 0);
    if (d.empty()) return c.ret(uint32_t(kBadParameter));
    if (kind == 'idsc' && (id == 'encw' || id == 'ench') && room >= 4 && out) {
        c.mem.write<int32_t>(out, c.mem.read<int16_t>(header + (id == 'encw' ? 32 : 34)));
        if (used) c.mem.write<uint32_t>(used, 4);
        return c.ret(0);
    }
    const Property *p = kind == 'idsc' ? propertyOf(id) : nullptr;
    if (!p) return c.ret(uint32_t(kNoProperty));
    const std::optional<Extension> e = extensionFor(d, *p);
    if (!e) return c.ret(uint32_t(kNoExtension));
    if (!out || room < sizeOf(*p)) return c.ret(uint32_t(kBadParameter));
    uint32_t at = 0;
    for (uint8_t f : p->fields) {
        const uint8_t *from = &d[e->at + 8 + at];
        if (f == 4) c.mem.write<uint32_t>(out + at, big32(from));
        else if (f == 2) c.mem.write<uint16_t>(out + at, uint16_t(from[0] << 8 | from[1]));
        else c.mem.write<uint8_t>(out + at, *from);
        at += f;
    }
    if (used) c.mem.write<uint32_t>(used, at);
    c.ret(0);
}
// OSStatus ICMImageDescriptionSetProperty(ImageDescriptionHandle, ComponentPropertyClass, ComponentPropertyID, ByteCount, const void *)
B32_THUNK(_ICMImageDescriptionSetProperty) {
    const GuestAddr handle = c.args.ptr();
    const uint32_t kind = c.args.u32(), id = c.args.u32(), size = c.args.u32();
    const GuestAddr in = c.args.ptr();
    std::vector<uint8_t> d = bytesOf(c, handle);
    if (d.empty() || !in) return c.ret(uint32_t(kBadParameter));
    const Property *p = kind == 'idsc' ? propertyOf(id) : nullptr;
    if (!p) return c.ret(uint32_t(kNoProperty));
    if (size < sizeOf(*p)) return c.ret(uint32_t(kBadParameter));
    std::vector<uint8_t> contents;
    uint32_t at = 0;
    for (uint8_t f : p->fields) {
        const uint32_t v = f == 4 ? c.mem.read<uint32_t>(in + at) : f == 2 ? c.mem.read<uint16_t>(in + at) : c.mem.read<uint8_t>(in + at);
        for (int shift = (f - 1) * 8; shift >= 0; shift -= 8) contents.push_back(uint8_t(v >> shift));
        at += f;
    }
    if (const std::optional<Extension> e = extensionFor(d, *p)) erase(d, *e);
    append(d, p->extension, contents.data(), uint32_t(contents.size()));
    store(c, handle, d);
    c.ret(0);
}

// OSStatus QTSoundDescriptionCreate(AudioStreamBasicDescription *, AudioChannelLayout *, ByteCount, void *magicCookie, ByteCount,
// QTSoundDescriptionKind, SoundDescriptionHandle *): the description that Core Media writes in a movie file, with the first 36 bytes, and version 1's
// and 2's further fields, in the program's byte order. RealPlayer Converter describes its sound samples so.
B32_THUNK(_QTSoundDescriptionCreate) {
    const GuestAddr format = c.args.ptr(), layout = c.args.ptr();
    const uint32_t layoutSize = c.args.u32();
    const GuestAddr cookie = c.args.ptr();
    const uint32_t cookieSize = c.args.u32(), kind = c.args.u32();
    const GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    if (!format || !out) return c.ret(uint32_t(kBadParameter));
    AudioStreamBasicDescription stream = {};
    stream.mSampleRate = c.mem.read<double>(format);
    UInt32 *fields = &stream.mFormatID;  // eight 32-bit fields in both
    for (uint32_t i = 0; i < 8; i++) fields[i] = c.mem.read<uint32_t>(format + 8 + i * 4);
    std::vector<uint32_t> channels(layout ? layoutSize / 4 : 0);  // an AudioChannelLayout is 32-bit fields throughout
    for (uint32_t i = 0; i < channels.size(); i++) channels[i] = c.mem.read<uint32_t>(layout + i * 4);
    CMAudioFormatDescriptionRef made = nullptr;
    OSStatus status = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &stream, channels.size() * 4,
                                                     channels.empty() ? nullptr : reinterpret_cast<const AudioChannelLayout *>(channels.data()), cookie ? cookieSize : 0,
                                                     cookie && cookieSize ? c.mem.ptr<uint8_t>(cookie) : nullptr, nullptr, &made);
    if (status != noErr) return c.ret(uint32_t(status));
    const GuestAddr handle = b32::appkit::newHandleOfSize(c, 0);
    const bool written = b32::appkit::writeSoundDescription(c, made, kind, handle);
    CFRelease(made);
    if (!written) return c.ret(uint32_t(kBadParameter));
    c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
bool b32::appkit::writeSoundDescription(Call &c, CMAudioFormatDescriptionRef format, uint32_t kind, GuestAddr handle) {
    CMBlockBufferRef block = nullptr;
    const OSStatus status = CMAudioFormatDescriptionCopyAsBigEndianSoundDescriptionBlockBuffer(
        kCFAllocatorDefault, format, kind == 'mvv2' ? kCMSoundDescriptionFlavor_QuickTimeMovieV2 : kCMSoundDescriptionFlavor_QuickTimeMovie, &block);
    if (status != noErr || !block) return false;
    std::vector<uint8_t> d(CMBlockBufferGetDataLength(block));
    CMBlockBufferCopyDataBytes(block, 0, d.size(), d.data());
    CFRelease(block);
    if (d.size() < 36) return false;
    b32::appkit::setHandleSize(c, handle, uint32_t(d.size()));
    const GuestAddr to = c.mem.read<uint32_t>(handle);
    c.mem.copyIn(to, d.data(), d.size());
    auto long32 = [&](uint32_t at) { if (at + 4 <= d.size()) c.mem.write<uint32_t>(to + at, big32(&d[at])); };
    for (uint32_t at : {4u, 8u, 20u, 32u}) long32(at);
    c.mem.write<uint32_t>(to, uint32_t(d.size()));
    for (uint32_t at : {12u, 14u, 16u, 18u, 24u, 26u, 28u, 30u}) c.mem.write<uint16_t>(to + at, uint16_t(d[at] << 8 | d[at + 1]));
    const int version = d[16] << 8 | d[17];
    if (version == 1)
        for (uint32_t at = 36; at < 52; at += 4) long32(at);
    if (version == 2 && d.size() >= 72) {
        long32(36);
        c.mem.write<uint64_t>(to + 40, uint64_t(big32(&d[40])) << 32 | big32(&d[44]));
        for (uint32_t at = 48; at < 72; at += 4) long32(at);
    }
    return true;
}

// A sound description's extensions follow its 36 bytes, or 52 in version 1 and 72 in version 2. AddSoundDescriptionExtension(SoundDescriptionHandle, Handle
// contents, OSType), GetSoundDescriptionExtension(SoundDescriptionHandle, Handle *contents, OSType), in a new handle.
B32_THUNK(_AddSoundDescriptionExtension) {
    const GuestAddr handle = c.args.ptr(), contents = c.args.ptr();
    const uint32_t type = c.args.u32();
    const GuestAddr d = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!d || !contents) return c.ret(uint32_t(kBadParameter));
    const uint32_t size = c.mem.read<uint32_t>(d), more = b32::appkit::handleSizeOf(c, contents);
    b32::appkit::setHandleSize(c, handle, size + 8 + more);
    const GuestAddr to = c.mem.read<uint32_t>(handle);
    uint8_t header[8];
    putBig32(header, more + 8), putBig32(header + 4, type);
    c.mem.copyIn(to + size, header, 8);
    if (more) c.mem.copyIn(to + size + 8, c.mem.ptr<uint8_t>(c.mem.read<uint32_t>(contents)), more);
    c.mem.write<uint32_t>(to, size + 8 + more);
    c.ret(0);
}
B32_THUNK(_GetSoundDescriptionExtension) {
    const GuestAddr handle = c.args.ptr(), out = c.args.ptr();
    const uint32_t type = c.args.u32();
    const GuestAddr d = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!d || !out) return c.ret(uint32_t(kBadParameter));
    const uint32_t size = c.mem.read<uint32_t>(d), version = size >= 36 ? c.mem.read<uint16_t>(d + 16) : 0;
    for (uint32_t at = version == 2 ? 72 : version == 1 ? 52 : 36; at + 8 <= size;) {
        const uint8_t *p = c.mem.ptr<uint8_t>(d + at);
        const uint32_t each = big32(p);
        if (each < 8 || each > size - at) break;
        if (big32(p + 4) == type) {
            const std::vector<uint8_t> found(p + 8, p + each);
            const GuestAddr made = b32::appkit::newHandleOfSize(c, uint32_t(found.size()));
            if (!found.empty()) c.mem.copyIn(c.mem.read<uint32_t>(made), found.data(), uint32_t(found.size()));
            c.mem.write<uint32_t>(out, made);
            return c.ret(0);
        }
        at += each;
    }
    c.ret(uint32_t(kNoExtension));
}
