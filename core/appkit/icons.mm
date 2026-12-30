// Icon Services (IconsCore.h, Icons.h): an IconRef here is a guest handle with an NSImage behind it. Icons come from .icns files,
// icon families in memory, files and folders on disk, and types, and show on Carbon buttons, in toolbars, in Data Browser lists
// and where a program plots them. Before 29 December 2026 every IconRef was NULL, and Express Scribe's and Copper's toolbars and
// buttons had no pictures.
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/QuickDraw.h"
#include "core/objc/Bridge.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <Carbon/Carbon.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <algorithm>
#include <climits>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace {

constexpr int32_t kNoSuchIcon = -2580, kParam = -50;

struct Icon {
    NSImage *image;
    int references;
    bool shared;  // one for all of its kind (a type's or a folder's), kept for the run
};
std::mutex iconsLock;
std::unordered_map<GuestAddr, Icon> icons;
std::map<std::pair<uint32_t, uint32_t>, GuestAddr> registered;  // by creator and type
std::unordered_map<std::string, GuestAddr> byKind;

GuestAddr newIcon(Call &c, NSImage *image, bool shared = false) {
    if (!image) return 0;
    GuestAddr ref = c.heap.calloc(1, 16);
    std::lock_guard guard(iconsLock);
    icons[ref] = {[image retain], 1, shared};
    return ref;
}
// The icon of a kind, made the first time it is needed.
GuestAddr iconOfKind(Call &c, const std::string &kind, NSImage *(^make)(void)) {
    {
        std::lock_guard guard(iconsLock);
        if (auto it = byKind.find(kind); it != byKind.end()) return it->second;
    }
    GuestAddr ref = newIcon(c, make(), true);
    std::lock_guard guard(iconsLock);
    return byKind.emplace(kind, ref).first->second;
}
void giveIcon(Call &c, GuestAddr out, GuestAddr ref) {
    if (out) c.mem.write<uint32_t>(out, ref);
    c.ret(ref ? 0u : uint32_t(kNoSuchIcon));
}
std::string pathOf(Call &c, GuestAddr fsRef) {
    char path[PATH_MAX];
    if (!fsRef || FSRefMakePath(static_cast<FSRef *>(c.mem.ptr<void>(fsRef)), reinterpret_cast<UInt8 *>(path), sizeof path) != noErr) return {};
    return path;
}
// The Finder's icon of a file. Files of one extension share an icon, but for those with a custom icon and applications.
GuestAddr iconOfFile(Call &c, const std::string &path) {
    NSString *file = @(path.c_str());
    BOOL folder = NO;
    if (!file.length || ![NSFileManager.defaultManager fileExistsAtPath:file isDirectory:&folder]) return 0;
    NSString *extension = file.pathExtension.lowercaseString;
    FSRef ref;
    FSCatalogInfo info = {};
    bool custom = FSPathMakeRef(reinterpret_cast<const UInt8 *>(path.c_str()), &ref, nullptr) == noErr &&
                  FSGetCatalogInfo(&ref, kFSCatInfoFinderInfo, &info, nullptr, nullptr, nullptr) == noErr &&
                  (reinterpret_cast<const FileInfo *>(info.finderInfo)->finderFlags & kHasCustomIcon);
    if (!custom && !folder && extension.length)
        return iconOfKind(c, std::string("ext:") + extension.UTF8String, ^{ return [NSWorkspace.sharedWorkspace iconForFile:file]; });
    if (!custom && folder && !extension.length) return iconOfKind(c, "folder", ^{ return [NSWorkspace.sharedWorkspace iconForFile:@"/usr"]; });
    return iconOfKind(c, "path:" + path, ^{ return [NSWorkspace.sharedWorkspace iconForFile:file]; });
}
// An icon family's bytes ('icns', its length, then its elements, big-endian) as a picture.
NSImage *familyImage(Call &c, GuestAddr at, uint32_t most) {
    if (!at || c.mem.ptr<uint8_t>(at)[0] != 'i' || std::memcmp(c.mem.ptr<uint8_t>(at), "icns", 4)) return nil;
    const uint8_t *p = c.mem.ptr<uint8_t>(at);
    const uint32_t length = uint32_t(p[4]) << 24 | uint32_t(p[5]) << 16 | uint32_t(p[6]) << 8 | p[7];
    if (length <= 8 || (most && length > most) || length > 64u << 20) return nil;
    return [[[NSImage alloc] initWithData:[NSData dataWithBytes:p length:length]] autorelease];
}
void registerIcon(Call &c, uint32_t creator, uint32_t type, NSImage *image, GuestAddr out) {
    GuestAddr ref = newIcon(c, image);
    if (ref) {
        std::lock_guard guard(iconsLock);
        registered[{creator, type}] = ref;
        icons[ref].references++;
    }
    giveIcon(c, out, ref);
}

}  // namespace

NSImage *b32::appkit::iconImage(GuestAddr ref) {
    std::lock_guard guard(iconsLock);
    auto it = icons.find(ref);
    return it == icons.end() ? nil : [[it->second.image retain] autorelease];
}
NSImage *b32::appkit::iconImageSized(GuestAddr ref, double size) {
    NSImage *image = [[iconImage(ref) copy] autorelease];
    image.size = NSMakeSize(size, size);
    return image;
}

// Boolean IsIconRefMaskEmpty(IconRef): whether an icon has nothing to show.
B32_THUNK(_IsIconRefMaskEmpty) { c.ret(b32::appkit::iconImage(c.args.ptr()) ? 0 : 1); }
// OSErr GetIconRef(SInt16 vRefNum, OSType creator, OSType type, IconRef *): one the program registered, else the system's for the
// type ('fldr', 'APPL', 'docu', a file's type).
B32_THUNK(_GetIconRef) {
    c.args.u32();
    const uint32_t creator = c.args.u32(), type = c.args.u32();
    GuestAddr out = c.args.ptr(), ref = 0;
    {
        std::lock_guard guard(iconsLock);
        if (auto it = registered.find({creator, type}); it != registered.end()) ref = it->second, icons[ref].references++;
    }
    if (!ref)
        ref = iconOfKind(c, "type:" + std::to_string(type), ^{ return [NSWorkspace.sharedWorkspace iconForFileType:NSFileTypeForHFSTypeCode(type)]; });
    giveIcon(c, out, ref);
}
// OSErr RegisterIconRefFromIconFamily(OSType creator, OSType type, IconFamilyHandle, IconRef *). A family with nothing to show is
// taken all the same, as before, with a NULL IconRef.
B32_THUNK(_RegisterIconRefFromIconFamily) {
    const uint32_t creator = c.args.u32(), type = c.args.u32();
    GuestAddr handle = c.args.ptr(), out = c.args.ptr();
    NSImage *image = familyImage(c, handle ? c.mem.read<uint32_t>(handle) : 0, 0);
    if (image) return registerIcon(c, creator, type, image, out);
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
// OSStatus RegisterIconRefFromFSRef(OSType creator, OSType type, const FSRef *, IconRef *) and OSErr RegisterIconRefFromIconFile(
// creator, type, const FSSpec *, IconRef *): an .icns file.
namespace {
NSImage *fileImage(const std::string &path) {
    return path.empty() ? nil : [[[NSImage alloc] initWithContentsOfFile:@(path.c_str())] autorelease];
}
}  // namespace
B32_THUNK(_RegisterIconRefFromFSRef) {
    const uint32_t creator = c.args.u32(), type = c.args.u32();
    const std::string path = pathOf(c, c.args.ptr());
    registerIcon(c, creator, type, fileImage(path), c.args.ptr());
}
B32_THUNK(_RegisterIconRefFromIconFile) {
    const uint32_t creator = c.args.u32(), type = c.args.u32();
    GuestAddr spec = c.args.ptr();
    registerIcon(c, creator, type, spec ? fileImage(b32::appkit::specFilePath(c, spec)) : nil, c.args.ptr());
}
// OSErr UnregisterIconRef(OSType creator, OSType type).
B32_THUNK(_UnregisterIconRef) {
    const uint32_t creator = c.args.u32(), type = c.args.u32();
    std::lock_guard guard(iconsLock);
    registered.erase({creator, type});
    c.ret(0);
}
// OSStatus GetIconRefFromIconFamilyPtr(const IconFamilyResource *, Size, IconRef *).
B32_THUNK(_GetIconRefFromIconFamilyPtr) {
    GuestAddr family = c.args.ptr();
    const uint32_t size = c.args.u32();
    GuestAddr out = c.args.ptr();
    GuestAddr ref = newIcon(c, familyImage(c, family, size));
    if (out) c.mem.write<uint32_t>(out, ref);
    c.ret(0);
}
// OSErr GetIconRefFromFile(const FSSpec *, IconRef *, SInt16 *label), OSStatus GetIconRefFromFileInfo(const FSRef *, count, name,
// what, const FSCatalogInfo *, flags, IconRef *, SInt16 *label), OSErr GetIconRefFromTypeInfo(creator, type, CFStringRef
// extension, CFStringRef MIME, flags, IconRef *) and OSErr GetIconRefFromFolder(vRefNum, parent, folder, attributes, privileges,
// IconRef *).
B32_THUNK(_GetIconRefFromFile) {
    GuestAddr spec = c.args.ptr(), out = c.args.ptr(), label = c.args.ptr();
    if (label) c.mem.write<int16_t>(label, 0);
    giveIcon(c, out, spec ? iconOfFile(c, b32::appkit::specFilePath(c, spec)) : 0);
}
B32_THUNK(_GetIconRefFromFileInfo) {
    const std::string path = pathOf(c, c.args.ptr());
    for (int i = 0; i < 5; i++) c.args.u32();
    GuestAddr out = c.args.ptr(), label = c.args.ptr();
    if (label) c.mem.write<int16_t>(label, 0);
    giveIcon(c, out, iconOfFile(c, path));
}
B32_THUNK(_GetIconRefFromTypeInfo) {
    c.args.u32();
    const uint32_t type = c.args.u32();
    id extension = c.rt.bridge().toHost(c.args.ptr());
    c.args.ptr(), c.args.u32();
    GuestAddr out = c.args.ptr();
    NSString *kind = [extension isKindOfClass:NSString.class] && [extension length] ? extension : type ? NSFileTypeForHFSTypeCode(type) : @"";
    giveIcon(c, out, iconOfKind(c, std::string("info:") + kind.UTF8String, ^{ return [NSWorkspace.sharedWorkspace iconForFileType:kind]; }));
}
B32_THUNK(_GetIconRefFromFolder) {
    for (int i = 0; i < 5; i++) c.args.u32();
    giveIcon(c, c.args.ptr(), iconOfKind(c, "folder", ^{ return [NSWorkspace.sharedWorkspace iconForFile:@"/usr"]; }));
}
B32_THUNK(_AcquireIconRef) {
    std::lock_guard guard(iconsLock);
    if (auto it = icons.find(c.args.ptr()); it != icons.end()) it->second.references++;
    c.ret(0);
}
B32_THUNK(_ReleaseIconRef) {
    std::lock_guard guard(iconsLock);
    auto it = icons.find(c.args.ptr());
    if (it != icons.end() && !it->second.shared && --it->second.references <= 0) {
        [it->second.image release];
        icons.erase(it);
    }
    c.ret(0);
}
B32_THUNK(_IsValidIconRef) {
    std::lock_guard guard(iconsLock);
    c.ret(icons.count(c.args.ptr()) ? 1 : 0);
}
// OSErr CompositeIconRef(IconRef background, IconRef foreground, IconRef *): the one over the other.
B32_THUNK(_CompositeIconRef) {
    NSImage *under = b32::appkit::iconImage(c.args.ptr()), *over = b32::appkit::iconImage(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!under || !over) return giveIcon(c, out, newIcon(c, under ?: over));
    NSImage *both = [NSImage imageWithSize:NSMakeSize(128, 128) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [under drawInRect:r];
        [over drawInRect:r];
        return YES;
    }];
    giveIcon(c, out, newIcon(c, both));
}

namespace {
void drawIcon(CGContextRef context, CGRect rect, GuestAddr ref) {
    NSImage *image = b32::appkit::iconImage(ref);
    if (!context || !image) return;
    NSRect proposed = NSRectFromCGRect(rect);
    if (CGImageRef picture = [image CGImageForProposedRect:&proposed context:nil hints:nil]) CGContextDrawImage(context, rect, picture);
}
}  // namespace
// OSStatus PlotIconRefInContext(CGContextRef, const CGRect *, alignment, transform, const RGBColor *, flags, IconRef): the icon the
// right way up in a context whose y runs up. In an HIView's, whose y runs down, a program turns the context first
// (kPlotIconRefNormalFlags draws as CGContextDrawImage does).
B32_THUNK(_PlotIconRefInContext) {
    auto context = (CGContextRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr r = c.args.ptr();
    for (int i = 0; i < 4; i++) c.args.u32();
    GuestAddr ref = c.args.ptr();
    if (context && r) drawIcon(context, CGRectMake(c.mem.read<float>(r), c.mem.read<float>(r + 4), c.mem.read<float>(r + 8), c.mem.read<float>(r + 12)), ref);
    c.ret(0);
}
// OSErr PlotIconRef(const Rect *, alignment, transform, flags, IconRef): in the current port.
B32_THUNK(_PlotIconRef) {
    GuestAddr r = c.args.ptr();
    for (int i = 0; i < 3; i++) c.args.u32();
    GuestAddr ref = c.args.ptr(), port = b32::appkit::currentQuickDrawPort();
    if (!r || !port || !b32::appkit::iconImage(ref)) return c.ret(uint32_t(kNoSuchIcon));
    const int top = c.mem.read<int16_t>(r), left = c.mem.read<int16_t>(r + 2), bottom = c.mem.read<int16_t>(r + 4), right = c.mem.read<int16_t>(r + 6);
    GuestAddr variable = c.heap.calloc(1, 4);
    c.cpu.call(c.rt.thunks().stubFor("_QDBeginCGContext"), {port, variable});
    if (auto context = (CGContextRef)c.rt.bridge().toHost(c.mem.read<uint32_t>(variable)))
        drawIcon(context, CGRectMake(left, CGFloat(CGBitmapContextGetHeight(context)) - bottom, right - left, bottom - top), ref);
    c.cpu.call(c.rt.thunks().stubFor("_QDEndCGContext"), {port, variable});
    c.heap.free(variable);
    c.ret(0);
}
// OSErr SetIconFamilyData(IconFamilyHandle, OSType, Handle): the element put in the family, or in place of the one of its type. The
// data is as an .icns file has it, big-endian lengths included. The data handle's size is not known here, so a mask or a raw
// picture has its type's size (IconsCore.h).
static void setFamilyData(Call &c, GuestAddr handle, uint32_t type, GuestAddr data) {
    static const std::map<uint32_t, uint32_t> sizes = {{'is32', 256 * 4}, {'s8mk', 256}, {'il32', 1024 * 4}, {'l8mk', 1024}, {'ih32', 2304 * 4},
                                                       {'h8mk', 2304}, {'it32', 16384 * 4}, {'t8mk', 16384}, {'ics#', 64}, {'ICN#', 256}};
    auto size = sizes.find(type);
    GuestAddr from = data ? c.mem.read<uint32_t>(data) : 0, family = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!handle || !from || size == sizes.end()) return c.ret(0);
    std::vector<uint8_t> old;
    if (family && !std::memcmp(c.mem.ptr<uint8_t>(family), "icns", 4)) {
        const uint8_t *p = c.mem.ptr<uint8_t>(family);
        old.assign(p, p + (uint32_t(p[4]) << 24 | uint32_t(p[5]) << 16 | uint32_t(p[6]) << 8 | p[7]));
    }
    auto word = [](std::vector<uint8_t> &to, uint32_t v) { to.insert(to.end(), {uint8_t(v >> 24), uint8_t(v >> 16), uint8_t(v >> 8), uint8_t(v)}); };
    auto read = [&](size_t at) { return uint32_t(old[at]) << 24 | uint32_t(old[at + 1]) << 16 | uint32_t(old[at + 2]) << 8 | old[at + 3]; };
    std::vector<uint8_t> made;
    word(made, 'icns'), word(made, 0);
    for (size_t at = 8; at + 8 <= old.size();) {
        const uint32_t length = read(at + 4);
        if (length < 8 || at + length > old.size()) break;
        if (read(at) != type) made.insert(made.end(), old.begin() + long(at), old.begin() + long(at + length));
        at += length;
    }
    word(made, type), word(made, size->second + 8);
    const uint8_t *bytes = c.mem.ptr<uint8_t>(from);
    made.insert(made.end(), bytes, bytes + size->second);
    const uint32_t total = uint32_t(made.size());
    for (int i = 0; i < 4; i++) made[size_t(4 + i)] = uint8_t(total >> (24 - 8 * i));
    b32::appkit::setHandleSize(c, handle, total);
    if (GuestAddr to = c.mem.read<uint32_t>(handle)) c.mem.copyIn(to, made.data(), total);
    c.ret(0);
}
// The types of 10.5 with ARGB pixels, the color not premultiplied (IconStorage.h: 'ic04' 16 by 16, 'ic05' 32, 'ic06' 48, 'ic07' 128), go in as the older pair of a picture and its
// mask. wxWidgets 2.8.10 makes its toolbar icons with them (pgAdmin).
B32_THUNK(_SetIconFamilyData) {
    const GuestAddr handle = c.args.ptr();
    const uint32_t type = c.args.u32();
    const GuestAddr data = c.args.ptr(), from = data ? c.mem.read<uint32_t>(data) : 0;
    struct Pair {
        uint32_t side, picture, mask;
    };
    static const std::map<uint32_t, Pair> argb = {{'ic04', {16, 'is32', 's8mk'}}, {'ic05', {32, 'il32', 'l8mk'}}, {'ic06', {48, 'ih32', 'h8mk'}}, {'ic07', {128, 'it32', 't8mk'}}};
    const auto pair = argb.find(type);
    if (pair == argb.end() || !from) return setFamilyData(c, handle, type, data);
    const uint32_t count = pair->second.side * pair->second.side;
    const GuestAddr picture = c.heap.calloc(1, count * 4), mask = c.heap.calloc(1, count), holder = c.heap.calloc(1, 4);
    const uint8_t *in = c.mem.ptr<uint8_t>(from);
    uint8_t *color = c.mem.ptr<uint8_t>(picture), *alpha = c.mem.ptr<uint8_t>(mask);
    for (uint32_t i = 0; i < count; i++) {
        alpha[i] = in[4 * i];
        for (uint32_t k = 1; k < 4; k++) color[4 * i + k] = in[4 * i + k];
    }
    c.mem.write<uint32_t>(holder, picture);
    setFamilyData(c, handle, pair->second.picture, holder);
    c.mem.write<uint32_t>(holder, mask);
    setFamilyData(c, handle, pair->second.mask, holder);
    c.heap.free(picture), c.heap.free(mask), c.heap.free(holder);
    c.ret(0);
}

// OSErr IconRefToIconFamily(IconRef, IconSelectorValue, IconFamilyHandle *): the icon in the sizes of an .icns file of Mac OS X 10.5,
// 16 to 128 points as 24-bit color with an 8-bit mask, and 256 and 512 as pictures. The selector is not read: all sizes are given.
// iconCompo makes its folder and document pictures from it, and without it from pictures of 2048 pixels, one pixel at a time.
namespace {
void familyWord(std::vector<uint8_t> &to, uint32_t v) { to.insert(to.end(), {uint8_t(v >> 24), uint8_t(v >> 16), uint8_t(v >> 8), uint8_t(v)}); }
void familyElement(std::vector<uint8_t> &to, uint32_t type, const std::vector<uint8_t> &data) {
    familyWord(to, type), familyWord(to, uint32_t(data.size() + 8));
    to.insert(to.end(), data.begin(), data.end());
}
NSBitmapImageRep *drawnIcon(NSImage *image, int size) {
    NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:size pixelsHigh:size bitsPerSample:8 samplesPerPixel:4
                                                                       hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
                                                                    bytesPerRow:size * 4 bitsPerPixel:32] autorelease];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [image drawInRect:NSMakeRect(0, 0, size, size) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1];
    [NSGraphicsContext restoreGraphicsState];
    return rep;
}
std::vector<uint8_t> iconFamily(NSImage *image) {
    std::vector<uint8_t> family;
    familyWord(family, 'icns'), familyWord(family, 0);
    const struct { int size; uint32_t color, mask; } small[] = {{16, 'is32', 's8mk'}, {32, 'il32', 'l8mk'}, {48, 'ih32', 'h8mk'}, {128, 'it32', 't8mk'}};
    for (auto &kind : small) {
        const size_t count = size_t(kind.size) * size_t(kind.size);
        const uint8_t *p = drawnIcon(image, kind.size).bitmapData;
        std::vector<uint8_t> color, mask(count);
        if (kind.size == 128) color.assign(4, 0);
        for (size_t channel = 0; channel < 3; channel++)
            for (size_t at = 0; at < count;) {  // runs of up to 128 bytes, stored as they are
                const size_t run = std::min<size_t>(128, count - at);
                color.push_back(uint8_t(run - 1));
                for (size_t i = 0; i < run; i++, at++) {
                    const unsigned alpha = p[at * 4 + 3], value = p[at * 4 + channel];
                    color.push_back(alpha ? uint8_t(std::min(255u, value * 255 / alpha)) : 0);
                }
            }
        for (size_t at = 0; at < count; at++) mask[at] = p[at * 4 + 3];
        familyElement(family, kind.color, color), familyElement(family, kind.mask, mask);
    }
    for (auto [size, type] : {std::pair<int, uint32_t>{256, 'ic08'}, {512, 'ic09'}}) {
        NSData *data = [drawnIcon(image, size) representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        const auto *bytes = static_cast<const uint8_t *>(data.bytes);
        familyElement(family, type, std::vector<uint8_t>(bytes, bytes + data.length));
    }
    for (int i = 0; i < 4; i++) family[size_t(4 + i)] = uint8_t(family.size() >> (24 - 8 * i));
    return family;
}
}  // namespace
B32_THUNK(_IconRefToIconFamily) {
    NSImage *image = b32::appkit::iconImage(c.args.ptr());
    c.args.u32();
    GuestAddr out = c.args.ptr(), handle = 0;
    if (image) {
        const std::vector<uint8_t> family = iconFamily(image);
        handle = b32::appkit::newHandleOfSize(c, uint32_t(family.size()));
        if (GuestAddr to = handle ? c.mem.read<uint32_t>(handle) : 0) c.mem.copyIn(to, family.data(), uint32_t(family.size()));
    }
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(handle ? 0u : uint32_t(-2582));  // noIconDataAvailableErr
}

// Boolean IsDataAvailableInIconRef(OSType iconKind, IconRef): an icon here has every size.
B32_THUNK(_IsDataAvailableInIconRef) {
    c.args.u32();
    c.ret(b32::appkit::iconImage(c.args.ptr()) ? 1 : 0);
}
