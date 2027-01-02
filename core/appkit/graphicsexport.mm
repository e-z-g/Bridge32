// QuickTime's graphics exporters (ImageCompression.h): a 'grex' component writes an image in a file format to a file, a data reference or a
// Handle. ImageIO writes the formats here. The image comes from an importer, a picture, an offscreen world, a PixMap, a CGImage or a picture file's bytes.
// About 115 programs of the survey have these calls (ImageConvert's Convert, the MoviePlayer plug-in of REALbasic).
// Not here: an offset into the output, metadata, color profiles, progress procedures, and the settings dialog, which leaves the settings as they are.
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/QuickDraw.h"
#include "core/appkit/atoms.h"
#include "core/appkit/graphicsexport.h"
#include "core/objc/Bridge.h"
#include "core/thunks/Thunks.h"

#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include <algorithm>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <vector>

using b32::Call;
using b32::GuestAddr;
using b32::log;

namespace {

constexpr int32_t kParamErr = -50, kNoComponent = -2000, kCodecErr = -8960, kBadComponentType = -2005;

struct Format {
    uint32_t type;
    const char *uti, *extension, *mime, *name;
};
constexpr Format kFormats[] = {
    {'BMPf', "com.microsoft.bmp", "bmp", "image/x-bmp", "BMP"},
    {'JPEG', "public.jpeg", "jpg", "image/jpeg", "JPEG"},
    {'jp2 ', "public.jpeg-2000", "jp2", "image/jp2", "JPEG 2000"},
    {'8BPS', "com.adobe.photoshop-image", "psd", "image/x-photoshop", "Photoshop"},
    {'PNGf', "public.png", "png", "image/png", "PNG"},
    {'TIFF', "public.tiff", "tif", "image/tiff", "TIFF"},
    {'TPIC', "com.truevision.tga-image", "tga", "image/x-targa", "TGA"},
    {'GIFf', "com.compuserve.gif", "gif", "image/gif", "GIF"},
};
const Format *formatFor(uint32_t type) {
    for (const Format &f : kFormats)
        if (f.type == type) return &f;
    return nullptr;
}

enum class Input { None, Importer, Picture, World, PixMap, Image, Bytes };
struct Exporter {
    const Format *format = nullptr;
    Input input = Input::None;
    GuestAddr from = 0;       // the importer, PicHandle, port or PixMapHandle, read at the export
    CGImageRef image = nullptr;
    NSData *bytes = nil;
    std::string path;         // the output: a file, or else a Handle
    GuestAddr handle = 0;
    std::map<std::string, std::vector<uint32_t>> settings;  // as the Set calls gave them, for the Get calls and the export
    uint32_t setting(const char *name, uint32_t otherwise, size_t at = 0) const {
        auto it = settings.find(name);
        return it == settings.end() || at >= it->second.size() ? otherwise : it->second[at];
    }
};
std::mutex lock;
std::map<GuestAddr, Exporter> exporters;  // an element stays in place while others come and go
Exporter *exporterFor(GuestAddr instance) {
    std::lock_guard guard(lock);
    auto it = exporters.find(instance);
    return it == exporters.end() ? nullptr : &it->second;
}

void setInput(Exporter &e, Input input, GuestAddr from = 0, CGImageRef image = nullptr, NSData *bytes = nil) {
    if (image) CGImageRetain(image);
    [bytes retain];
    if (e.image) CGImageRelease(e.image);
    [e.bytes release];
    e.input = input, e.from = from, e.image = image, e.bytes = bytes;
}

CGImageRef imageOfBytes(NSData *data) {
    CGImageSourceRef source = data ? CGImageSourceCreateWithData((__bridge CFDataRef)data, nullptr) : nullptr;
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, nullptr) : nullptr;
    if (source) CFRelease(source);
    return image;
}

// What draw puts in a new 32-bit offscreen world with these bounds (a Rect at `bounds`), opaque. The program's port stays the current one after.
template <typename Draw> CGImageRef drawnImage(Call &c, GuestAddr bounds, Draw draw) {
    auto call = [&](const char *name, std::initializer_list<uint32_t> args) { return uint32_t(c.cpu.call(c.rt.thunks().stubFor(name), args)); };
    const GuestAddr words = c.heap.calloc(3, 4);
    CGImageRef image = nullptr;
    if (!call("_NewGWorld", {words, 32, bounds, 0, 0, 0}) && c.mem.read<uint32_t>(words)) {
        const GuestAddr world = c.mem.read<uint32_t>(words);
        call("_GetGWorld", {words + 4, words + 8});
        call("_SetGWorld", {world, 0});
        call("_EraseRect", {bounds});
        draw(world, call);
        b32::appkit::PortPixels px;
        if (b32::appkit::portPixels(c.rt, world, px) && px.depth == 32 && px.base && px.right > px.left && px.bottom > px.top) {
            const size_t width = size_t(px.right - px.left), height = size_t(px.bottom - px.top);
            CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef context = CGBitmapContextCreate(c.mem.ptr<uint8_t>(px.base), width, height, 8, px.rowBytes, rgb,
                                                         uint32_t(kCGImageAlphaNoneSkipFirst) | uint32_t(kCGBitmapByteOrder32Big));
            CGColorSpaceRelease(rgb);
            image = context ? CGBitmapContextCreateImage(context) : nullptr;  // a copy, since the world goes
            if (image) {
                CFDataRef held = CGDataProviderCopyData(CGImageGetDataProvider(image));
                CGDataProviderRef provider = CGDataProviderCreateWithCFData(held);
                CGImageRef copy = CGImageCreate(width, height, 8, 32, CGImageGetBytesPerRow(image), CGImageGetColorSpace(image), CGImageGetBitmapInfo(image),
                                                provider, nullptr, false, kCGRenderingIntentDefault);
                CGDataProviderRelease(provider), CFRelease(held), CGImageRelease(image);
                image = copy;
            }
            if (context) CGContextRelease(context);
        }
        call("_SetGWorld", {c.mem.read<uint32_t>(words + 4), c.mem.read<uint32_t>(words + 8)});
        call("_DisposeGWorld", {world});
    }
    c.heap.free(words);
    return image;
}

CGImageRef inputImage(Call &c, Exporter &e) {
    switch (e.input) {
    case Input::None: return nullptr;
    case Input::Importer: return b32::appkit::importedImage(e.from);
    case Input::Image: return CGImageRetain(e.image);
    case Input::Bytes: return imageOfBytes(e.bytes);
    case Input::Picture: {
        const GuestAddr bounds = c.heap.calloc(1, 8);
        c.cpu.call(c.rt.thunks().stubFor("_QDGetPictureBounds"), {e.from, bounds});
        CGImageRef image = drawnImage(c, bounds, [&](GuestAddr, auto &call) { call("_DrawPicture", {e.from, bounds}); });
        c.heap.free(bounds);
        return image;
    }
    case Input::World: case Input::PixMap: {
        // CopyBits reads any depth and colour table.
        const GuestAddr map = e.input == Input::World ? uint32_t(c.cpu.call(c.rt.thunks().stubFor("_GetPortBitMapForCopyBits"), {e.from}))
                                                      : c.mem.read<uint32_t>(e.from);
        if (!map) return nullptr;
        const GuestAddr bounds = c.heap.calloc(1, 8);
        c.mem.copyIn(bounds, c.mem.ptr<uint8_t>(map + 6), 8);
        CGImageRef image = drawnImage(c, bounds, [&](GuestAddr world, auto &call) {
            call("_CopyBits", {map, call("_GetPortBitMapForCopyBits", {world}), bounds, bounds, 0, 0});
        });
        c.heap.free(bounds);
        return image;
    }
    }
    return nullptr;
}

NSData *encode(CGImageRef image, const Exporter &e, double quality) {
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef to = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, (__bridge CFStringRef)@(e.format->uti), 1, nullptr);
    if (!to) return nil;
    NSMutableDictionary *options = [NSMutableDictionary dictionaryWithObject:@(quality) forKey:(id)kCGImageDestinationLossyCompressionQuality];
    if (const uint32_t across = e.setting("Resolution", 0)) {  // Fixed, dots an inch
        options[(id)kCGImagePropertyDPIWidth] = @(across / 65536.0);
        options[(id)kCGImagePropertyDPIHeight] = @(e.setting("Resolution", across, 1) / 65536.0);
    }
    if (e.format->type == 'TIFF')
        if (const uint32_t method = e.setting("CompressionMethod", 0))
            options[(id)kCGImagePropertyTIFFDictionary] = @{(id)kCGImagePropertyTIFFCompression: @(method)};
    CGImageDestinationAddImage(to, image, (__bridge CFDictionaryRef)options);
    const bool done = CGImageDestinationFinalize(to);
    CFRelease(to);
    return done ? out : nil;
}

int32_t doExport(Call &c, Exporter &e, uint32_t *written) {
    CGImageRef image = inputImage(c, e);
    if (!image) {
        log("GraphicsExportDoExport: no image to write (input %d)", int(e.input));
        return kCodecErr;
    }
    if (e.setting("Depth", 32) == 24 && CGImageGetAlphaInfo(image) != kCGImageAlphaNone) {
        CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        const size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
        CGContextRef context = CGBitmapContextCreate(nullptr, width, height, 8, 0, rgb, kCGImageAlphaNoneSkipLast);
        CGColorSpaceRelease(rgb);
        if (context) {
            CGContextSetRGBFillColor(context, 1, 1, 1, 1);
            CGContextFillRect(context, CGRectMake(0, 0, width, height));
            CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
            CGImageRelease(image);
            image = CGBitmapContextCreateImage(context);
            CGContextRelease(context);
        }
    }
    double quality = std::min(1.0, e.setting("CompressionQuality", 0x200) / 1023.0);  // codecNormalQuality, codecMaxQuality
    NSData *data = encode(image, e, quality);
    // A size to stay under, which the quality comes down for.
    if (const uint32_t target = e.setting("TargetDataSize", 0))
        for (; data && data.length > target && quality > 0.05; data = encode(image, e, quality)) quality *= 0.75;
    log("GraphicsExportDoExport: %zu x %zu as %s, %lu bytes, to %s", CGImageGetWidth(image), CGImageGetHeight(image), e.format->name,
        (unsigned long)data.length, e.path.empty() ? "a handle" : e.path.c_str());
    CGImageRelease(image);
    if (!data) return kCodecErr;
    if (!e.path.empty()) {
        NSError *error = nil;
        if (![data writeToFile:@(e.path.c_str()) options:0 error:&error]) {
            log("GraphicsExportDoExport: %s", error.localizedDescription.UTF8String);
            return -36;  // ioErr
        }
    } else if (e.handle) {
        b32::appkit::setHandleSize(c, e.handle, uint32_t(data.length));
        c.mem.copyIn(c.mem.read<uint32_t>(e.handle), data.bytes, data.length);
    } else return kParamErr;
    if (written) *written = uint32_t(data.length);
    return 0;
}

// The output, or the bytes, of a data reference: a file's or a Handle's ('hndl', a Handle that has the Handle).
void setOutput(Call &c, Exporter &e, GuestAddr ref, uint32_t type) {
    e.path.clear(), e.handle = 0;
    const GuestAddr block = ref ? c.mem.read<uint32_t>(ref) : 0;
    if (block && type == 'hndl') e.handle = c.mem.read<uint32_t>(block);
    else if (block && type == 'url ') {
        NSURL *url = [NSURL URLWithString:@(c.mem.ptr<char>(block))];
        if (url.isFileURL) e.path = url.path.fileSystemRepresentation;
    } else if (block) e.path = b32::appkit::movieDataRefPath(c, ref);
}
NSData *handleBytes(Call &c, GuestAddr handle) {
    const GuestAddr at = handle ? c.mem.read<uint32_t>(handle) : 0;
    return at ? [NSData dataWithBytes:c.mem.ptr<char>(at) length:b32::appkit::handleSizeOf(c, handle)] : nil;
}

std::vector<uint8_t> typeBytes(uint32_t t) { return {uint8_t(t >> 24), uint8_t(t >> 16), uint8_t(t >> 8), uint8_t(t)}; }
std::vector<uint8_t> textBytes(const char *s) { return {s, s + std::strlen(s)}; }
uint32_t extensionType(const Format &f) {
    uint32_t v = 0;
    for (size_t i = 0, n = std::strlen(f.extension); i < 4; i++) v = v << 8 | uint8_t(i < n ? f.extension[i] : ' ');
    return v;
}

// A Set call's words kept under the setting's name, and a Get call's words written through its pointers.
void setWords(Call &c, const char *name, int count) {
    Exporter *e = exporterFor(c.args.ptr());
    if (!e) return c.ret(uint32_t(kNoComponent));
    std::vector<uint32_t> words;
    for (int i = 0; i < count; i++) words.push_back(c.args.u32());
    e->settings[name] = words;
    c.ret(0);
}
void getWords(Call &c, const char *name, std::initializer_list<uint32_t> otherwise, bool firstIsBoolean = false) {
    Exporter *e = exporterFor(c.args.ptr());
    if (!e) return c.ret(uint32_t(kNoComponent));
    size_t i = 0;
    for (const uint32_t d : otherwise) {
        const uint32_t v = e->setting(name, d, i);
        if (const GuestAddr out = c.args.ptr()) {
            if (!i && firstIsBoolean) c.mem.write<uint8_t>(out, uint8_t(v));
            else c.mem.write<uint32_t>(out, v);
        }
        i++;
    }
    c.ret(0);
}
// A Get call for the input or output, 0 when it is of another kind.
void getFrom(Call &c, Input input) {
    Exporter *e = exporterFor(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    if (!e) return c.ret(uint32_t(kNoComponent));
    if (out) c.mem.write<uint32_t>(out, e->input == input ? e->from : 0);
    c.ret(0);
}

}  // namespace

GuestAddr b32::appkit::newGraphicsExporter(Call &c, uint32_t type) {
    const Format *format = type ? formatFor(type) : formatFor('PNGf');
    if (!format) return 0;
    const GuestAddr instance = c.heap.calloc(1, 16);
    std::lock_guard guard(lock);
    exporters[instance].format = format;
    return instance;
}
bool b32::appkit::closeGraphicsExporter(GuestAddr instance) {
    std::lock_guard guard(lock);
    auto it = exporters.find(instance);
    if (it == exporters.end()) return false;
    setInput(it->second, Input::None);
    exporters.erase(it);
    return true;
}

// ComponentResult GraphicsExportDoExport(GraphicsExportComponent, unsigned long *actualSizeWritten)
B32_THUNK(_GraphicsExportDoExport) {
    Exporter *e = exporterFor(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    if (!e) return c.ret(uint32_t(kNoComponent));
    uint32_t written = 0;
    const int32_t status = doExport(c, *e, &written);
    if (out) c.mem.write<uint32_t>(out, written);
    c.ret(uint32_t(status));
}
// An input's bytes are always decoded and written anew.
B32_THUNK(_GraphicsExportCanTranscode) { c.args.ptr(); if (GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, 0); c.ret(0); }
B32_THUNK(_GraphicsExportCanUseCompressor) { c.args.ptr(); if (GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, 0); c.ret(0); }

// --- the input
B32_THUNK(_GraphicsExportSetInputGraphicsImporter) {
    Exporter *e = exporterFor(c.args.ptr());
    if (e) setInput(*e, Input::Importer, c.args.ptr());
    c.ret(e ? 0 : uint32_t(kNoComponent));
}
B32_THUNK(_GraphicsExportSetInputPicture) {
    Exporter *e = exporterFor(c.args.ptr());
    if (e) setInput(*e, Input::Picture, c.args.ptr());
    c.ret(e ? 0 : uint32_t(kNoComponent));
}
B32_THUNK(_GraphicsExportSetInputGWorld) {
    Exporter *e = exporterFor(c.args.ptr());
    if (e) setInput(*e, Input::World, c.args.ptr());
    c.ret(e ? 0 : uint32_t(kNoComponent));
}
B32_THUNK(_GraphicsExportSetInputPixmap) {
    Exporter *e = exporterFor(c.args.ptr());
    if (e) setInput(*e, Input::PixMap, c.args.ptr());
    c.ret(e ? 0 : uint32_t(kNoComponent));
}
B32_THUNK(_GraphicsExportSetInputCGImage) {
    Exporter *e = exporterFor(c.args.ptr());
    if (!e) return c.ret(uint32_t(kNoComponent));
    CGImageRef image = (CGImageRef)c.rt.bridge().toHost(c.args.ptr());
    setInput(*e, image ? Input::Image : Input::None, 0, image);
    c.ret(0);
}
// The image a bitmap context has now.
B32_THUNK(_GraphicsExportSetInputCGBitmapContext) {
    Exporter *e = exporterFor(c.args.ptr());
    if (!e) return c.ret(uint32_t(kNoComponent));
    CGContextRef context = (CGContextRef)c.rt.bridge().toHost(c.args.ptr());
    CGImageRef image = context ? CGBitmapContextCreateImage(context) : nullptr;
    setInput(*e, image ? Input::Image : Input::None, 0, image);
    if (image) CGImageRelease(image);
    c.ret(0);
}
B32_THUNK(_GraphicsExportSetInputFile) {
    Exporter *e = exporterFor(c.args.ptr());
    if (!e) return c.ret(uint32_t(kNoComponent));
    setInput(*e, Input::Bytes, 0, nullptr, [NSData dataWithContentsOfFile:@(b32::appkit::specFilePath(c, c.args.ptr()).c_str())]);
    c.ret(0);
}
B32_THUNK(_GraphicsExportSetInputHandle) {
    Exporter *e = exporterFor(c.args.ptr());
    if (!e) return c.ret(uint32_t(kNoComponent));
    setInput(*e, Input::Bytes, 0, nullptr, handleBytes(c, c.args.ptr()));
    c.ret(0);
}
B32_THUNK(_GraphicsExportSetInputPtr) {
    Exporter *e = exporterFor(c.args.ptr());
    if (!e) return c.ret(uint32_t(kNoComponent));
    const GuestAddr at = c.args.ptr();
    const uint32_t size = c.args.u32();
    setInput(*e, Input::Bytes, 0, nullptr, at ? [NSData dataWithBytes:c.mem.ptr<char>(at) length:size] : nil);
    c.ret(0);
}
B32_THUNK(_GraphicsExportSetInputDataReference) {
    Exporter *e = exporterFor(c.args.ptr());
    const GuestAddr ref = c.args.ptr();
    if (!e) return c.ret(uint32_t(kNoComponent));
    Exporter source;
    setOutput(c, source, ref, c.args.u32());
    setInput(*e, Input::Bytes, 0, nullptr, source.handle ? handleBytes(c, source.handle) : [NSData dataWithContentsOfFile:@(source.path.c_str())]);
    c.ret(0);
}
B32_THUNK(_GraphicsExportGetInputGraphicsImporter) { getFrom(c, Input::Importer); }
B32_THUNK(_GraphicsExportGetInputPicture) { getFrom(c, Input::Picture); }
B32_THUNK(_GraphicsExportGetInputGWorld) { getFrom(c, Input::World); }
B32_THUNK(_GraphicsExportGetInputPixmap) { getFrom(c, Input::PixMap); }
// ComponentResult GraphicsExportGetInputImageDimensions(GraphicsExportComponent, Rect *)
B32_THUNK(_GraphicsExportGetInputImageDimensions) {
    Exporter *e = exporterFor(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    CGImageRef image = e ? inputImage(c, *e) : nullptr;
    if (!image || !out) return c.ret(uint32_t(e ? kParamErr : kNoComponent));
    const int16_t rect[4] = {0, 0, int16_t(CGImageGetHeight(image)), int16_t(CGImageGetWidth(image))};
    for (uint32_t i = 0; i < 4; i++) c.mem.write<int16_t>(out + i * 2, rect[i]);
    CGImageRelease(image);
    c.ret(0);
}

// --- the output
B32_THUNK(_GraphicsExportSetOutputFile) {
    Exporter *e = exporterFor(c.args.ptr());
    if (!e) return c.ret(uint32_t(kNoComponent));
    e->path = b32::appkit::specFilePath(c, c.args.ptr()), e->handle = 0;
    c.ret(e->path.empty() ? uint32_t(kParamErr) : 0);
}
B32_THUNK(_GraphicsExportSetOutputHandle) {
    Exporter *e = exporterFor(c.args.ptr());
    if (!e) return c.ret(uint32_t(kNoComponent));
    e->path.clear(), e->handle = c.args.ptr();
    c.ret(0);
}
B32_THUNK(_GraphicsExportGetOutputHandle) {
    Exporter *e = exporterFor(c.args.ptr());
    if (!e) return c.ret(uint32_t(kNoComponent));
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, e->handle);
    c.ret(0);
}
B32_THUNK(_GraphicsExportSetOutputDataReference) {
    Exporter *e = exporterFor(c.args.ptr());
    const GuestAddr ref = c.args.ptr();
    if (!e) return c.ret(uint32_t(kNoComponent));
    setOutput(c, *e, ref, c.args.u32());
    if (e->path.empty() && !e->handle) log("GraphicsExportSetOutputDataReference: a reference that leads nowhere known");
    c.ret(e->path.empty() && !e->handle ? uint32_t(kParamErr) : 0);
}

// --- the settings
B32_THUNK(_GraphicsExportSetCompressionQuality) { setWords(c, "CompressionQuality", 1); }
B32_THUNK(_GraphicsExportGetCompressionQuality) { getWords(c, "CompressionQuality", {0x200}); }
B32_THUNK(_GraphicsExportSetCompressionMethod) { setWords(c, "CompressionMethod", 1); }
B32_THUNK(_GraphicsExportGetCompressionMethod) { getWords(c, "CompressionMethod", {1}); }
B32_THUNK(_GraphicsExportSetTargetDataSize) { setWords(c, "TargetDataSize", 1); }
B32_THUNK(_GraphicsExportGetTargetDataSize) { getWords(c, "TargetDataSize", {0}); }
B32_THUNK(_GraphicsExportSetResolution) { setWords(c, "Resolution", 2); }
B32_THUNK(_GraphicsExportGetResolution) { getWords(c, "Resolution", {72 << 16, 72 << 16}); }
B32_THUNK(_GraphicsExportSetDepth) { setWords(c, "Depth", 1); }
B32_THUNK(_GraphicsExportGetDepth) { getWords(c, "Depth", {32}); }
B32_THUNK(_GraphicsExportSetInterlaceStyle) { setWords(c, "InterlaceStyle", 1); }
B32_THUNK(_GraphicsExportGetInterlaceStyle) { getWords(c, "InterlaceStyle", {0}); }
B32_THUNK(_GraphicsExportSetDontRecompress) { setWords(c, "DontRecompress", 1); }
B32_THUNK(_GraphicsExportGetDontRecompress) { getWords(c, "DontRecompress", {0}, true); }
B32_THUNK(_GraphicsExportSetThumbnailEnabled) { setWords(c, "Thumbnail", 3); }
B32_THUNK(_GraphicsExportGetThumbnailEnabled) { getWords(c, "Thumbnail", {0, 0, 0}, true); }
B32_THUNK(_GraphicsExportSetExifEnabled) { setWords(c, "Exif", 1); }
B32_THUNK(_GraphicsExportGetExifEnabled) { getWords(c, "Exif", {0}, true); }
B32_THUNK(_GraphicsExportSetFlags) { setWords(c, "Flags", 1); }
B32_THUNK(_GraphicsExportGetFlags) { getWords(c, "Flags", {0}); }
B32_THUNK(_GraphicsExportSetColorSyncProfile) { c.ret(0); }
B32_THUNK(_GraphicsExportGetColorSyncProfile) { getWords(c, "ColorSyncProfile", {0}); }
B32_THUNK(_GraphicsExportSetMetaData) { c.ret(0); }
B32_THUNK(_GraphicsExportGetMetaData) { c.ret(0); }
B32_THUNK(_GraphicsExportSetProgressProc) { c.ret(0); }
B32_THUNK(_GraphicsExportRequestSettings) {
    log("GraphicsExportRequestSettings: no dialog, and the settings stay");
    c.ret(0);
}
B32_THUNK(_GraphicsExportSetOutputFileTypeAndCreator) { setWords(c, "TypeAndCreator", 2); }
B32_THUNK(_GraphicsExportGetOutputFileTypeAndCreator) {
    Exporter *e = exporterFor(c.cpu.arg(0));
    getWords(c, "TypeAndCreator", {e ? e->format->type : 0, 'ogle'});  // PictureViewer's
}
B32_THUNK(_GraphicsExportGetDefaultFileTypeAndCreator) {
    Exporter *e = exporterFor(c.cpu.arg(0));
    getWords(c, "DefaultTypeAndCreator", {e ? e->format->type : 0, 'ogle'});
}
B32_THUNK(_GraphicsExportGetDefaultFileNameExtension) {
    Exporter *e = exporterFor(c.cpu.arg(0));
    getWords(c, "Extension", {e ? extensionType(*e->format) : 0});
}
// ComponentResult GraphicsExportGetSettingsAsAtomContainer(GraphicsExportComponent, QTAtomContainer *) and its Set: every word set, as an atom
// of this exporter's making. QuickTime's own containers are not read.
B32_THUNK(_GraphicsExportGetSettingsAsAtomContainer) {
    Exporter *e = exporterFor(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    if (!e || !out) return c.ret(uint32_t(e ? kParamErr : kNoComponent));
    const GuestAddr container = b32::appkit::newAtomContainer(c);
    uint32_t id = 1;
    for (const auto &[name, words] : e->settings) {
        auto data = textBytes(name.c_str());
        data.push_back(0);
        for (const uint32_t w : words)
            for (const uint8_t b : typeBytes(w)) data.push_back(b);
        b32::appkit::insertAtom(c, container, 0, 'b3' << 16 | id, id, data), id++;
    }
    c.mem.write<uint32_t>(out, container);
    c.ret(0);
}
B32_THUNK(_GraphicsExportSetSettingsFromAtomContainer) {
    Exporter *e = exporterFor(c.args.ptr());
    const GuestAddr container = c.args.ptr();
    if (!e) return c.ret(uint32_t(kNoComponent));
    for (uint32_t id = 1; container; id++) {
        const uint32_t atom = b32::appkit::findAtom(c, container, 0, 'b3' << 16 | id);
        if (!atom) break;
        const auto data = b32::appkit::atomData(c, container, atom);
        const size_t end = size_t(std::find(data.begin(), data.end(), 0) - data.begin());
        std::vector<uint32_t> words;
        for (size_t i = end + 1; i + 4 <= data.size(); i += 4)
            words.push_back(uint32_t(data[i]) << 24 | uint32_t(data[i + 1]) << 16 | uint32_t(data[i + 2]) << 8 | data[i + 3]);
        e->settings[std::string(data.begin(), data.begin() + long(end))] = words;
    }
    c.ret(0);
}
// ComponentResult GraphicsExportGetSettingsAsText(GraphicsExportComponent, Handle *): the format's name
B32_THUNK(_GraphicsExportGetSettingsAsText) {
    Exporter *e = exporterFor(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    if (!e || !out) return c.ret(uint32_t(e ? kParamErr : kNoComponent));
    const uint32_t size = uint32_t(std::strlen(e->format->name));
    const GuestAddr handle = b32::appkit::newHandleOfSize(c, size);
    c.mem.copyIn(c.mem.read<uint32_t>(handle), e->format->name, size);
    c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}

// --- an importer's export calls
// ComponentResult GraphicsImportGetExportImageTypeList(GraphicsImportComponent, QTAtomContainer *): an 'expo' atom for each format, with its file type,
// MIME type, file name extension and name
B32_THUNK(_GraphicsImportGetExportImageTypeList) {
    c.args.ptr();
    const GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(kParamErr));
    const GuestAddr container = b32::appkit::newAtomContainer(c);
    uint32_t id = 1;
    for (const Format &f : kFormats) {
        const uint32_t group = b32::appkit::insertAtom(c, container, 0, 'expo', id++);
        b32::appkit::insertAtom(c, container, group, 'ftyp', 1, typeBytes(f.type));
        b32::appkit::insertAtom(c, container, group, 'mime', 1, textBytes(f.mime));
        b32::appkit::insertAtom(c, container, group, 'ext ', 1, textBytes(f.extension));
        b32::appkit::insertAtom(c, container, group, 'desc', 1, textBytes(f.name));
    }
    c.mem.write<uint32_t>(out, container);
    c.ret(0);
}
// ComponentResult GraphicsImportExportImageFile(GraphicsImportComponent, OSType fileType, OSType creator, const FSSpec *, ScriptCode), and the same to a data
// reference (Handle, OSType): file type 0 is a picture's, which no format here writes
B32_THUNK(_GraphicsImportExportImageFile) {
    Exporter e;
    e.input = Input::Importer, e.from = c.args.ptr(), e.format = formatFor(c.args.u32());
    c.args.u32();
    e.path = b32::appkit::specFilePath(c, c.args.ptr());
    c.ret(uint32_t(e.format ? doExport(c, e, nullptr) : kBadComponentType));
}
B32_THUNK(_GraphicsImportExportImageFileToDataRef) {
    Exporter e;
    e.input = Input::Importer, e.from = c.args.ptr(), e.format = formatFor(c.args.u32());
    c.args.u32();
    const GuestAddr ref = c.args.ptr();
    setOutput(c, e, ref, c.args.u32());
    c.ret(uint32_t(e.format ? doExport(c, e, nullptr) : kBadComponentType));
}
