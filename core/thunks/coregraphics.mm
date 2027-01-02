// CoreGraphics and CoreFoundation basics. CF objects cross the bridge like
// ObjC objects (they are toll-free ObjC objects on the host); CGFloat is a
// float in the guest.
//
// Hand-written for now; most of these will come from the signature database.

#include "core/Log.h"
#include "core/appkit/Carbon.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/thunks/CTable.h"

#import <Accelerate/Accelerate.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>

#include <dlfcn.h>

#include <cmath>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace {
template <typename T> T ref(Call &c) { return (T)c.rt.bridge().toHost(c.args.ptr()); }
CGFloat cgf(Call &c) { return CGFloat(c.args.f32()); }
// A float that's part of a struct passed by value.
CGFloat cgs(Call &c) { return CGFloat(c.args.structFloat()); }
CGRect rect(Call &c) {
    CGFloat x = cgs(c), y = cgs(c), w = cgs(c), h = cgs(c);
    return CGRectMake(x, y, w, h);
}
CGPoint point(Call &c) {
    CGFloat x = cgs(c);
    return CGPointMake(x, cgs(c));
}
}  // namespace

// --- CoreFoundation memory management -------------------------------------------------

// A Carbon window, view or menu (an HIObject, a CF type on a Mac) is counted by the Carbon code: a window's references
// as RetainWindow and ReleaseWindow keep them, views and menus left as they are. Qt 4 retains its desktop window
// (QWidgetPrivate::create_sys: QtMutatris, Kakuro Nichiyou).
__attribute__((weak)) bool b32::appkit::isCarbonObject(uint32_t) { return false; }
__attribute__((weak)) void b32::appkit::retainCarbonObject(Call &, uint32_t) {}
__attribute__((weak)) void b32::appkit::releaseCarbonObject(Call &, uint32_t) {}
B32_THUNK(_CFRetain) {
    GuestAddr obj = c.args.ptr();
    if (b32::appkit::isCarbonObject(obj)) b32::appkit::retainCarbonObject(c, obj);
    else CFRetain((CFTypeRef)c.rt.bridge().toHost(obj));
    c.ret(obj);
}
// A context over a QuickDraw port (CreateCGContextForPort) shows what was drawn into it when it is released, flushed or
// synchronized (core/appkit/qddraw.mm).
__attribute__((weak)) bool b32::appkit::showPortContext(b32::Runtime &, CGContextRef, bool) { return false; }
__attribute__((weak)) bool b32::appkit::isViewContext(CGContextRef) { return false; }
__attribute__((weak)) void b32::appkit::clearedInContext(CGContextRef, CGRect) {}
B32_THUNK(_CFRelease) {
    GuestAddr obj = c.args.ptr();
    if (b32::appkit::isCarbonObject(obj)) return b32::appkit::releaseCarbonObject(c, obj);
    CFTypeRef ref = (CFTypeRef)c.rt.bridge().toHost(obj);
    if (ref && CFGetTypeID(ref) == CGContextGetTypeID()) b32::appkit::showPortContext(c.rt, (CGContextRef)ref, true);
    CFRelease(ref);
}

// --- CGContext ----------------------------------------------------------------------

B32_THUNK(_CGContextRelease) {
    auto ctx = ref<CGContextRef>(c);
    if (!ctx) return;
    b32::appkit::showPortContext(c.rt, ctx, true);
    CGContextRelease(ctx);
}
// void CGContextBeginPage(CGContextRef, const CGRect *mediaBox)
B32_THUNK(_CGContextBeginPage) {
    auto ctx = ref<CGContextRef>(c);
    const GuestAddr box = c.args.ptr();
    if (!ctx) return;
    CGRect r = CGRectZero;
    if (box) r = CGRectMake(c.mem.read<float>(box), c.mem.read<float>(box + 4), c.mem.read<float>(box + 8), c.mem.read<float>(box + 12));
    CGContextBeginPage(ctx, box ? &r : nullptr);
}
B32_THUNK(_CGContextSynchronize) {
    auto ctx = ref<CGContextRef>(c);
    if (!ctx) return;
    CGContextSynchronize(ctx);
    b32::appkit::showPortContext(c.rt, ctx, false);
}

B32_THUNK(_CGContextSetRGBFillColor) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat r = cgf(c), g = cgf(c), b = cgf(c);
    CGContextSetRGBFillColor(ctx, r, g, b, cgf(c));
}
// The old CoreGraphics text calls (deprecated in 10.9, still in the host's CoreGraphics), which dim3
// draws its fonts with. CGContextSelectFont(ctx, const char *name, CGFloat size, CGTextEncoding)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
B32_THUNK(_CGContextSelectFont) {
    auto ctx = ref<CGContextRef>(c);
    GuestAddr name = c.args.ptr();
    CGFloat size = cgf(c);
    CGTextEncoding encoding = CGTextEncoding(c.args.u32());
    std::string font = name ? c.mem.cstr(name) : "";
    // macOS's system font has a private name (.AppleSystemUIFont) that selects nothing here, and the text was not drawn (PDFStamp's stamps,
    // in the font NSFont gave it). Helvetica is used for it, since the program clips to the width NSFont measured and Lucida Grande is wider.
    if (font.rfind(".", 0) == 0) font = font.find("Bold") != std::string::npos ? "Helvetica-Bold" : "Helvetica";
    CGContextSelectFont(ctx, font.c_str(), size, encoding);
#if defined(B32_GUEST_MAC)
    // A window's views drew in one context before Mac OS X 10.14, and its text matrix kept the scale of the text AppKit had
    // drawn last, in a flipped text field. Rousseau selects its music font at size 1.5 on top of that, and its notes were
    // dots. A font under 4 pixels with no matrix set gets the system font's 13 points.
    const CGAffineTransform m = CGContextGetTextMatrix(ctx), ctm = CGContextGetCTM(ctx);
    const bool identity = m.a == 1 && m.b == 0 && m.c == 0 && m.d == 1;
    if (ctx && identity && size > 0 && size * std::hypot(ctm.c, ctm.d) < 4 && b32::appkit::isViewContext(ctx))
        CGContextSetTextMatrix(ctx, CGAffineTransformMakeScale(13, -13));
#endif
}
// CGContextShowTextAtPoint(ctx, CGFloat x, CGFloat y, const char *string, size_t length)
B32_THUNK(_CGContextShowTextAtPoint) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat x = cgf(c), y = cgf(c);
    GuestAddr text = c.args.ptr();
    uint32_t length = c.args.u32();
    if (text) CGContextShowTextAtPoint(ctx, x, y, c.mem.ptr<char>(text), length);
}
B32_THUNK(_CGContextShowText) {
    auto ctx = ref<CGContextRef>(c);
    GuestAddr text = c.args.ptr();
    uint32_t length = c.args.u32();
    if (text) CGContextShowText(ctx, c.mem.ptr<char>(text), length);
}
#pragma clang diagnostic pop
B32_THUNK(_CGContextSetRGBStrokeColor) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat r = cgf(c), g = cgf(c), b = cgf(c);
    CGContextSetRGBStrokeColor(ctx, r, g, b, cgf(c));
}
B32_THUNK(_CGContextFillRect) {
    auto ctx = ref<CGContextRef>(c);
    CGContextFillRect(ctx, rect(c));
}
B32_THUNK(_CGContextFillEllipseInRect) {
    auto ctx = ref<CGContextRef>(c);
    CGContextFillEllipseInRect(ctx, rect(c));
}
B32_THUNK(_CGContextStrokeRect) {
    auto ctx = ref<CGContextRef>(c);
    CGContextStrokeRect(ctx, rect(c));
}
B32_THUNK(_CGContextSetLineWidth) {
    auto ctx = ref<CGContextRef>(c);
    CGContextSetLineWidth(ctx, cgf(c));
}
B32_THUNK(_CGContextMoveToPoint) {
    auto ctx = ref<CGContextRef>(c);
    CGPoint p = point(c);
    CGContextMoveToPoint(ctx, p.x, p.y);
}
B32_THUNK(_CGContextAddLineToPoint) {
    auto ctx = ref<CGContextRef>(c);
    CGPoint p = point(c);
    CGContextAddLineToPoint(ctx, p.x, p.y);
}
B32_THUNK(_CGContextStrokePath) { CGContextStrokePath(ref<CGContextRef>(c)); }

// --- CGGeometry -----------------------------------------------------------------------
// Functions returning a CGRect take the result pointer in r0 (it's larger
// than 4 bytes in the guest ABI).

namespace {
void retRect(Call &c, GuestAddr out, CGRect r) {
    c.mem.write<float>(out, float(r.origin.x));
    c.mem.write<float>(out + 4, float(r.origin.y));
    c.mem.write<float>(out + 8, float(r.size.width));
    c.mem.write<float>(out + 12, float(r.size.height));
}
}  // namespace

B32_THUNK(_CGRectInset) {
    StructResult out(c, 16);
    CGRect r = rect(c);
    CGFloat dx = cgf(c);
    retRect(c, out, CGRectInset(r, dx, cgf(c)));
}
B32_THUNK(_CGRectOffset) {
    StructResult out(c, 16);
    CGRect r = rect(c);
    CGFloat dx = cgf(c);
    retRect(c, out, CGRectOffset(r, dx, cgf(c)));
}
B32_THUNK(_CGRectIntersection) {
    StructResult out(c, 16);
    CGRect a = rect(c);
    retRect(c, out, CGRectIntersection(a, rect(c)));
}
B32_THUNK(_CGRectUnion) {
    StructResult out(c, 16);
    CGRect a = rect(c);
    retRect(c, out, CGRectUnion(a, rect(c)));
}
B32_THUNK(_CGRectStandardize) {
    StructResult out(c, 16);
    retRect(c, out, CGRectStandardize(rect(c)));
}
B32_THUNK(_CGRectIntegral) {
    StructResult out(c, 16);
    retRect(c, out, CGRectIntegral(rect(c)));
}
B32_THUNK(_CGRectContainsPoint) {
    CGRect r = rect(c);
    c.ret(CGRectContainsPoint(r, point(c)));
}
B32_THUNK(_CGRectContainsRect) {
    CGRect a = rect(c);
    c.ret(CGRectContainsRect(a, rect(c)));
}
B32_THUNK(_CGRectIntersectsRect) {
    CGRect a = rect(c);
    c.ret(CGRectIntersectsRect(a, rect(c)));
}
B32_THUNK(_CGRectEqualToRect) {
    CGRect a = rect(c);
    c.ret(CGRectEqualToRect(a, rect(c)));
}
B32_THUNK(_CGRectIsEmpty) { c.ret(CGRectIsEmpty(rect(c))); }
B32_THUNK(_CGRectIsNull) { c.ret(CGRectIsNull(rect(c))); }
B32_THUNK(_CGSizeEqualToSize) {
    const float aw = c.args.f32(), ah = c.args.f32(), bw = c.args.f32(), bh = c.args.f32();
    c.ret(aw == bw && ah == bh);
}
B32_THUNK(_CGPointEqualToPoint) {
    CGPoint a = point(c);
    c.ret(CGPointEqualToPoint(a, point(c)));
}

#define B32_RECT_GETTER(fn)                                  \
    B32_THUNK(_##fn) { c.retF32(float(fn(rect(c)))); }
B32_RECT_GETTER(CGRectGetMinX)
B32_RECT_GETTER(CGRectGetMidX)
B32_RECT_GETTER(CGRectGetMaxX)
B32_RECT_GETTER(CGRectGetMinY)
B32_RECT_GETTER(CGRectGetMidY)
B32_RECT_GETTER(CGRectGetMaxY)
B32_RECT_GETTER(CGRectGetWidth)
B32_RECT_GETTER(CGRectGetHeight)

B32_DATA(_CGRectZero, 16) {}
B32_DATA(_CGPointZero, 8) {}
B32_DATA(_CGSizeZero, 8) {}

// --- more CGContext -------------------------------------------------------------------

#define B32_CONTEXT_OP(fn) \
    B32_THUNK(_##fn) { fn(ref<CGContextRef>(c)); }
B32_CONTEXT_OP(CGContextBeginPath)
B32_CONTEXT_OP(CGContextClosePath)
B32_CONTEXT_OP(CGContextFillPath)
B32_CONTEXT_OP(CGContextSaveGState)
B32_CONTEXT_OP(CGContextRestoreGState)

B32_THUNK(_CGContextScaleCTM) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat x = cgf(c);
    CGContextScaleCTM(ctx, x, cgf(c));
}
B32_THUNK(_CGContextTranslateCTM) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat x = cgf(c);
    CGContextTranslateCTM(ctx, x, cgf(c));
}
B32_THUNK(_CGContextAddRect) {
    auto ctx = ref<CGContextRef>(c);
    CGContextAddRect(ctx, rect(c));
}
B32_THUNK(_CGContextAddArcToPoint) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat x1 = cgf(c), y1 = cgf(c), x2 = cgf(c), y2 = cgf(c);
    CGContextAddArcToPoint(ctx, x1, y1, x2, y2, cgf(c));
}
// void CGContextAddArc(CGContextRef, CGFloat x, CGFloat y, CGFloat radius, CGFloat startAngle,
//                      CGFloat endAngle, int clockwise)
B32_THUNK(_CGContextAddArc) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat x = cgf(c), y = cgf(c), radius = cgf(c), start = cgf(c), end = cgf(c);
    CGContextAddArc(ctx, x, y, radius, start, end, c.args.i32());
}
B32_THUNK(_CGContextDrawImage) {
    auto ctx = ref<CGContextRef>(c);
    CGRect r = rect(c);
    CGContextDrawImage(ctx, r, ref<CGImageRef>(c));
}
// CGLayer (10.4u CGLayer.h): the calls that pass a size, point or rectangle by value, which the forwarded table
// leaves out. Imported by 53 to 59 programs of the census; two of the triage stopped on CGLayerCreateWithContext.
// CGLayerRef CGLayerCreateWithContext(CGContextRef, CGSize, CFDictionaryRef auxiliaryInfo)
B32_THUNK(_CGLayerCreateWithContext) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat w = cgs(c), h = cgs(c);
    auto info = ref<CFDictionaryRef>(c);
    c.ret(c.rt.bridge().toGuest((id)CGLayerCreateWithContext(ctx, CGSizeMake(w, h), info)));
}
// CGSize CGLayerGetSize(CGLayerRef)
B32_THUNK(_CGLayerGetSize) {
    StructResult out(c, 8);
    CGSize size = CGLayerGetSize(ref<CGLayerRef>(c));
    c.mem.write<float>(out, float(size.width));
    c.mem.write<float>(out + 4, float(size.height));
}
// void CGContextDrawLayerInRect(CGContextRef, CGRect, CGLayerRef)
B32_THUNK(_CGContextDrawLayerInRect) {
    auto ctx = ref<CGContextRef>(c);
    CGRect r = rect(c);
    CGContextDrawLayerInRect(ctx, r, ref<CGLayerRef>(c));
}
// void CGContextDrawLayerAtPoint(CGContextRef, CGPoint, CGLayerRef)
B32_THUNK(_CGContextDrawLayerAtPoint) {
    auto ctx = ref<CGContextRef>(c);
    CGPoint at = point(c);
    CGContextDrawLayerAtPoint(ctx, at, ref<CGLayerRef>(c));
}
B32_THUNK(_CGContextSetStrokeColorSpace) {
    auto ctx = ref<CGContextRef>(c);
    CGContextSetStrokeColorSpace(ctx, ref<CGColorSpaceRef>(c));
}
B32_THUNK(_CGContextSetFillColorSpace) {
    auto ctx = ref<CGContextRef>(c);
    CGContextSetFillColorSpace(ctx, ref<CGColorSpaceRef>(c));
}

namespace {
// Color components for the context's current color space (plus alpha), as
// guest floats.
std::vector<CGFloat> components(Call &c, GuestAddr p, size_t count) {
    std::vector<CGFloat> values(count);
    for (size_t i = 0; i < count; i++) values[i] = c.mem.read<float>(p + uint32_t(i) * 4);
    return values;
}
}  // namespace

// void CGContextSetFillColor(CGContextRef, const CGFloat *components): RGB(A)
// in practice; four components covers it.
B32_THUNK(_CGContextSetFillColor) {
    auto ctx = ref<CGContextRef>(c);
    CGContextSetFillColor(ctx, components(c, c.args.ptr(), 4).data());
}
B32_THUNK(_CGContextSetStrokeColor) {
    auto ctx = ref<CGContextRef>(c);
    CGContextSetStrokeColor(ctx, components(c, c.args.ptr(), 4).data());
}

// void CGContextStrokeLineSegments(CGContextRef, const CGPoint *points, size_t count)
B32_THUNK(_CGContextStrokeLineSegments) {
    auto ctx = ref<CGContextRef>(c);
    GuestAddr points = c.args.ptr();
    uint32_t count = c.args.u32();
    std::vector<CGPoint> host(count);
    for (uint32_t i = 0; i < count; i++)
        host[i] = CGPointMake(c.mem.read<float>(points + i * 8), c.mem.read<float>(points + i * 8 + 4));
    CGContextStrokeLineSegments(ctx, host.data(), count);
}

B32_THUNK(_CGColorSpaceCreateDeviceRGB) { c.ret(c.rt.bridge().toGuest((id)CGColorSpaceCreateDeviceRGB())); }
// CGColorSpaceRef CGColorSpaceCreateCalibratedRGB(const CGFloat white[3], black[3], gamma[3], matrix[9]): the guest's
// CGFloat is a float (Kill Dr Cote).
B32_THUNK(_CGColorSpaceCreateCalibratedRGB) {
    GuestAddr in[4] = {c.args.ptr(), c.args.ptr(), c.args.ptr(), c.args.ptr()};
    const int counts[4] = {3, 3, 3, 9};
    CGFloat values[4][9] = {};
    for (int a = 0; a < 4; a++)
        for (int i = 0; in[a] && i < counts[a]; i++) values[a][i] = c.mem.read<float>(in[a] + uint32_t(i) * 4);
    if (!in[0]) return c.ret(0);
    // A singular matrix (Mystical Island's SDL_image passes nine 1.0s) makes a space that CGBitmapContextCreate
    // refuses here and on 10.13, so every image SDL_image loads stayed empty. Device RGB in its place leaves the
    // image's bytes as they are, which is what the texture loader expects.
    if (in[3]) {
        const CGFloat *m = values[3];
        double det = m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) +
                     m[2] * (m[3] * m[7] - m[4] * m[6]);
        if (std::fabs(det) < 1e-6) {
            static bool told = false;
            if (!told) log("CGColorSpaceCreateCalibratedRGB: a singular matrix, so device RGB"), told = true;
            return c.ret(c.rt.bridge().toGuest((id)CGColorSpaceCreateDeviceRGB()));
        }
    }
    CGColorSpaceRef space = CGColorSpaceCreateCalibratedRGB(values[0], in[1] ? values[1] : nullptr, in[2] ? values[2] : nullptr,
                                                            in[3] ? values[3] : nullptr);
    c.ret(c.rt.bridge().toGuest((id)space));
}
// CGColorSpaceRef CGColorSpaceCreateCalibratedGray(const CGFloat whitePoint[3], const CGFloat blackPoint[3], CGFloat gamma) and
// CGColorSpaceCreateLab(whitePoint[3], blackPoint[3], const CGFloat range[4]).
namespace {
CGColorSpaceRef spaceFromPoints(Call &c, bool lab) {
    const GuestAddr white = c.args.ptr(), black = c.args.ptr();
    if (!white) return nullptr;
    const std::vector<CGFloat> w = components(c, white, 3), b = black ? components(c, black, 3) : std::vector<CGFloat>();
    if (!lab) return CGColorSpaceCreateCalibratedGray(w.data(), black ? b.data() : nullptr, cgf(c));
    const GuestAddr range = c.args.ptr();
    const std::vector<CGFloat> r = range ? components(c, range, 4) : std::vector<CGFloat>();
    return CGColorSpaceCreateLab(w.data(), black ? b.data() : nullptr, range ? r.data() : nullptr);
}
}  // namespace
B32_THUNK(_CGColorSpaceCreateCalibratedGray) { c.ret(c.rt.bridge().toGuest((id)spaceFromPoints(c, false))); }
B32_THUNK(_CGColorSpaceCreateLab) { c.ret(c.rt.bridge().toGuest((id)spaceFromPoints(c, true))); }
B32_THUNK(_CGColorSpaceRelease) { CGColorSpaceRelease(ref<CGColorSpaceRef>(c)); }
B32_THUNK(_CGImageGetWidth) { c.ret(uint32_t(CGImageGetWidth(ref<CGImageRef>(c)))); }
B32_THUNK(_CGImageGetHeight) { c.ret(uint32_t(CGImageGetHeight(ref<CGImageRef>(c)))); }

// --- CGAffineTransform: six CGFloats, 24 bytes, returned through r0 ------------------------

namespace {
CGAffineTransform transform(Call &c) {
    CGFloat v[6];
    for (auto &x : v) x = cgs(c);
    return CGAffineTransformMake(v[0], v[1], v[2], v[3], v[4], v[5]);
}
void writeTransform(Call &c, GuestAddr out, CGAffineTransform t) {
    const CGFloat v[6] = {t.a, t.b, t.c, t.d, t.tx, t.ty};
    for (int i = 0; i < 6; i++) c.mem.write<float>(out + uint32_t(i) * 4, float(v[i]));
}
}  // namespace

B32_DATA(_CGAffineTransformIdentity, 24) {
    const float identity[6] = {1, 0, 0, 1, 0, 0};
    rt.mem().writeArray<float>(addr, identity, 6);
}

// Inline functions in C, called by their names from REALbasic (HDRtist): CGPointMake, CGSizeMake, CGRectMake and CGAffineTransformMake return their arguments.
template <int N> static void floatsMake(Call &c) {
    StructResult out(c, N * 4);
    float v[N];
    for (float &one : v) one = c.args.f32();
    c.mem.writeArray<float>(out, v, N);
}
B32_THUNK(_CGPointMake) { floatsMake<2>(c); }
B32_THUNK(_CGSizeMake) { floatsMake<2>(c); }
B32_THUNK(_CGRectMake) { floatsMake<4>(c); }
B32_THUNK(_CFRangeMake) {
    StructResult out(c, 8);
    const uint32_t location = c.args.u32(), length = c.args.u32();
    c.mem.write<uint32_t>(out, location), c.mem.write<uint32_t>(out + 4, length);
}
B32_THUNK(_CGAffineTransformMake) {
    StructResult out(c, 24);
    CGFloat v[6];
    for (CGFloat &one : v) one = cgf(c);
    writeTransform(c, out, CGAffineTransformMake(v[0], v[1], v[2], v[3], v[4], v[5]));
}
B32_THUNK(_CGAffineTransformMakeRotation) {
    StructResult out(c, 24);
    writeTransform(c, out, CGAffineTransformMakeRotation(cgf(c)));
}
B32_THUNK(_CGAffineTransformMakeScale) {
    StructResult out(c, 24);
    CGFloat x = cgf(c);
    writeTransform(c, out, CGAffineTransformMakeScale(x, cgf(c)));
}
B32_THUNK(_CGAffineTransformMakeTranslation) {
    StructResult out(c, 24);
    CGFloat x = cgf(c);
    writeTransform(c, out, CGAffineTransformMakeTranslation(x, cgf(c)));
}
B32_THUNK(_CGAffineTransformRotate) {
    StructResult out(c, 24);
    CGAffineTransform t = transform(c);
    writeTransform(c, out, CGAffineTransformRotate(t, cgf(c)));
}
B32_THUNK(_CGAffineTransformScale) {
    StructResult out(c, 24);
    CGAffineTransform t = transform(c);
    CGFloat x = cgf(c);
    writeTransform(c, out, CGAffineTransformScale(t, x, cgf(c)));
}
B32_THUNK(_CGAffineTransformTranslate) {
    StructResult out(c, 24);
    CGAffineTransform t = transform(c);
    CGFloat x = cgf(c);
    writeTransform(c, out, CGAffineTransformTranslate(t, x, cgf(c)));
}
B32_THUNK(_CGAffineTransformConcat) {
    StructResult out(c, 24);
    CGAffineTransform a = transform(c);
    writeTransform(c, out, CGAffineTransformConcat(a, transform(c)));
}
B32_THUNK(_CGAffineTransformInvert) {
    StructResult out(c, 24);
    writeTransform(c, out, CGAffineTransformInvert(transform(c)));
}

// --- table-driven CoreGraphics (no CGFloat or struct arguments) ---------------------------------

namespace {
void *process() { return RTLD_DEFAULT; }

constexpr CFunction kCoreGraphics[] = {
    {"CGImageGetAlphaInfo", "u:o"}, {"CGImageGetBitmapInfo", "u:o"}, {"CGImageGetBitsPerComponent", "z:o"},
    {"CGImageGetBitsPerPixel", "z:o"}, {"CGImageGetBytesPerRow", "z:o"}, {"CGImageGetColorSpace", "o:o"},
    {"CGBitmapContextGetBitsPerComponent", "z:o"}, {"CGBitmapContextGetBitsPerPixel", "z:o"}, {"CGContextGetTypeID", "z:"},
    {"CGImageCreateCopy", "o:o"}, {"CGImageRelease", "v:o"}, {"CGImageRetain", "o:o"},
    {"CGImageCreateWithPNGDataProvider", "o:opuu"}, {"CGImageCreateWithJPEGDataProvider", "o:opuu"},
    {"CGDataProviderCreateWithCFData", "o:o"}, {"CGDataProviderRelease", "v:o"},
    {"CGDataProviderCopyData", "o:o"}, {"CGImageGetDataProvider", "o:o"},
    {"CGColorSpaceCreateDeviceGray", "o:"}, {"CGColorSpaceGetModel", "i:o"},
    {"CGColorSpaceGetNumberOfComponents", "z:o"}, {"CGColorSpaceRetain", "o:o"},
    {"CGColorRelease", "v:o"}, {"CGColorRetain", "o:o"}, {"CGColorGetColorSpace", "o:o"},
    {"CGColorGetNumberOfComponents", "z:o"},
    {"CGContextClip", "v:o"}, {"CGContextEOClip", "v:o"}, {"CGContextSetBlendMode", "v:oi"},
    {"CGContextSetFillColorWithColor", "v:oo"}, {"CGContextSetStrokeColorWithColor", "v:oo"},
    {"CGContextSetInterpolationQuality", "v:oi"}, {"CGContextSetLineJoin", "v:oi"}, {"CGContextSetLineCap", "v:oi"},
    {"CGContextSetTextDrawingMode", "v:oi"}, {"CGContextAddPath", "v:oo"}, {"CGContextSetShouldAntialias", "v:ou"},
    {"CGContextSetAllowsFontSubpixelPositioning", "v:ou"}, {"CGContextSetShouldSubpixelQuantizeFonts", "v:ou"},
    {"CGContextSetAllowsAntialiasing", "v:ou"}, {"CGContextDrawPath", "v:oi"}, {"CGContextEOFillPath", "v:o"},
    {"CGContextRetain", "o:o"},
    {"CGBitmapContextCreateImage", "o:o"}, {"CGBitmapContextGetWidth", "z:o"},
    {"CGBitmapContextGetHeight", "z:o"}, {"CGBitmapContextGetBytesPerRow", "z:o"},
    {"CGPathCreateMutable", "o:"}, {"CGPathRelease", "v:o"}, {"CGPathRetain", "o:o"}, {"CGPathCloseSubpath", "v:o"},
    {"CGPathCreateCopy", "o:o"}, {"CGPathIsEmpty", "B:o"},
    {"CGGradientRelease", "v:o"}, {"CGGradientCreateWithColors", "o:oop"},
    {"CGDataProviderCreateWithFilename", "o:p"}, {"CGFontCreateWithDataProvider", "o:o"},
    {"CGFontRelease", "v:o"}, {"CGFontRetain", "o:o"}, {"CGFontGetUnitsPerEm", "i:o"},
    {"CGFontGetAscent", "i:o"}, {"CGFontGetDescent", "i:o"}, {"CGFontGetLeading", "i:o"},
    {"CGFontGetCapHeight", "i:o"}, {"CGFontGetXHeight", "i:o"}, {"CGFontGetNumberOfGlyphs", "z:o"},
    {"CGFontCopyTableForTag", "o:ou"}, {"CGFontCreateWithFontName", "o:o"},
    {"CGFontGetGlyphWithGlyphName", "u:oo"}, {"CGFontCopyFullName", "o:o"},
    {"CGColorSpaceGetBaseColorSpace", "o:o"}, {"CGContextSetShouldSubpixelPositionFonts", "v:ou"},
    {"CGImageSourceCreateWithDataProvider", "o:oo"}, {"CGImageSourceCreateImageAtIndex", "o:ozo"},
    {"CGImageSourceCreateWithData", "o:oo"}, {"CGImageSourceGetCount", "z:o"}, {"UTTypeEqual", "B:oo"}, {"UTTypeCreatePreferredIdentifierForTag", "o:ooo"}, {"UTTypeCopyPreferredTagWithClass", "o:oo"}, {"HIShapeCreateEmpty", "o:"}, {"__CFStringMakeConstantString", "o:p"},
    {"CFAttributedStringCreate", "o:ooo"}, {"CFAttributedStringCreateWithSubstring", "o:oozz"},
    {"CFPropertyListCreateDeepCopy", "o:ooz"}, {"CFWriteStreamCopyProperty", "o:oo"},
    {"CFStringTokenizerCreate", "o:oozzzo"}, {"CFStringTokenizerAdvanceToNextToken", "z:o"},
    {"CFStringTokenizerCopyBestStringLanguage", "o:ozz"}, {"CFReadStreamCreateWithFile", "o:oo"},
    {"CFWriteStreamCreateWithFile", "o:oo"}, {"CFDataAppendBytes", "v:opz"},
    {"CFCharacterSetCreateMutable", "o:o"}, {"CFCharacterSetAddCharactersInRange", "v:ozz"},
    {"CFCharacterSetInvert", "v:o"}, {"CFRunLoopCopyAllModes", "o:o"}, {"CFSetAddValue", "v:oo"},
    {"CFSetContainsValue", "B:oo"}, {"CGContextReplacePathWithStrokedPath", "v:o"},
    {"CGImageCreateWithMask", "o:oo"},    {"CGPDFDocumentCreateWithProvider", "o:o"}, {"CGPDFDocumentGetPage", "o:oz"},
    {"CGPDFArrayGetObject", "C:hZH"}, {"CGPDFDictionaryGetObject", "C:hpH"},
    {"CGPDFObjectGetType", "i:h"}, {"CGPDFStreamCopyData", "o:hp"}, {"CGPDFDocumentRelease", "v:o"}, {"CGPDFDocumentRetain", "o:o"}, {"CGContextDrawPDFPage", "v:oo"},
};
}  // namespace

B32_C_FUNCTIONS(kCoreGraphics, process);

// --- bitmap contexts: always backed by guest memory ------------------------------------------------

// CGContextRef CGBitmapContextCreate(void *data, size_t width, size_t height, size_t bitsPerComponent,
//                                    size_t bytesPerRow, CGColorSpaceRef, uint32_t bitmapInfo)
// With no data, the buffer is allocated in the guest (and leaked), so the
// guest can read the pixels through CGBitmapContextGetData.
B32_THUNK(_CGBitmapContextCreate) {
    GuestAddr data = c.args.ptr();
    size_t width = c.args.u32(), height = c.args.u32(), bpc = c.args.u32(), bytesPerRow = c.args.u32();
    auto space = ref<CGColorSpaceRef>(c);
    uint32_t info = c.args.u32();
    if (!bytesPerRow) {
        size_t components = space ? CGColorSpaceGetNumberOfComponents(space) + ((info & kCGBitmapAlphaInfoMask) ? 1 : 0) : 1;
        bytesPerRow = (width * components * bpc / 8 + 15) & ~size_t(15);
    }
    if (!data) data = c.heap.calloc(1, uint32_t(bytesPerRow * height));
    CGContextRef ctx = CGBitmapContextCreate(c.mem.ptr<void>(data), width, height, bpc, bytesPerRow, space, info);
    if (getenv("B32_TRACE_BITMAPS")) log("CGBitmapContextCreate %zux%zu bpc %zu row %zu components %zu info 0x%x data 0x%08x-0x%08zx -> %p", width, height, bpc, bytesPerRow, space ? CGColorSpaceGetNumberOfComponents(space) : 0, info, data, data + bytesPerRow * height, ctx);
    c.ret(c.rt.bridge().toGuest((id)ctx));
}

B32_THUNK(_CGBitmapContextGetData) {
    auto *data = static_cast<uint8_t *>(CGBitmapContextGetData(ref<CGContextRef>(c)));
    uint8_t *base = c.mem.base();
    bool inGuest = data && data >= base && data < base + (uint64_t(1) << 32);
    if (data && !inGuest) log("CGBitmapContextGetData: the context's buffer isn't guest memory");
    c.ret(inGuest ? GuestAddr(data - base) : 0);
}

// --- PDF files --------------------------------------------------------------------------------------
//
// CGContextRef CGPDFContextCreateWithURL(CFURLRef, const CGRect *mediaBox, CFDictionaryRef info) and CGPDFContextCreate(
// CGDataConsumerRef, ...). A page's dictionary has each of its boxes as a CFData with a CGRect in it, 16 bytes of floats in an i386
// program and 32 bytes here (Mellel's PDF export).
namespace {
const CGRect *mediaBox(Call &c, GuestAddr at, CGRect &box) {
    if (!at) return nullptr;
    box = CGRectMake(c.mem.read<float>(at), c.mem.read<float>(at + 4), c.mem.read<float>(at + 8), c.mem.read<float>(at + 12));
    return &box;
}
NSDictionary *withWideBoxes(CFDictionaryRef given) {
    if (!given) return nil;
    NSMutableDictionary *made = [NSMutableDictionary dictionaryWithDictionary:(NSDictionary *)given];
    for (CFStringRef key : {kCGPDFContextMediaBox, kCGPDFContextCropBox, kCGPDFContextBleedBox, kCGPDFContextTrimBox, kCGPDFContextArtBox}) {
        NSData *data = made[(NSString *)key];
        if (![data isKindOfClass:[NSData class]] || data.length != 16) continue;
        float f[4];
        [data getBytes:f length:sizeof f];
        CGRect box = CGRectMake(f[0], f[1], f[2], f[3]);
        made[(NSString *)key] = [NSData dataWithBytes:&box length:sizeof box];
    }
    return made;
}
}  // namespace
B32_THUNK(_CGPDFContextCreateWithURL) {
    auto url = ref<CFURLRef>(c);
    CGRect box;
    const CGRect *given = mediaBox(c, c.args.ptr(), box);
    auto info = ref<CFDictionaryRef>(c);
    CGContextRef made = CGPDFContextCreateWithURL(url, given, (CFDictionaryRef)withWideBoxes(info));
    c.ret(made ? c.rt.bridge().toGuest((id)made) : 0);
}
B32_THUNK(_CGPDFContextCreate) {
    auto consumer = ref<CGDataConsumerRef>(c);
    CGRect box;
    const CGRect *given = mediaBox(c, c.args.ptr(), box);
    auto info = ref<CFDictionaryRef>(c);
    CGContextRef made = consumer ? CGPDFContextCreate(consumer, given, (CFDictionaryRef)withWideBoxes(info)) : nullptr;
    c.ret(made ? c.rt.bridge().toGuest((id)made) : 0);
}
B32_THUNK(_CGPDFContextBeginPage) {
    auto context = ref<CGContextRef>(c);
    CGPDFContextBeginPage(context, (CFDictionaryRef)withWideBoxes(ref<CFDictionaryRef>(c)));
}
B32_THUNK(_CGPDFContextAddDestinationAtPoint) {
    auto context = ref<CGContextRef>(c);
    auto name = ref<CFStringRef>(c);
    CGPDFContextAddDestinationAtPoint(context, name, point(c));
}
B32_THUNK(_CGPDFContextSetDestinationForRect) {
    auto context = ref<CGContextRef>(c);
    auto name = ref<CFStringRef>(c);
    CGPDFContextSetDestinationForRect(context, name, rect(c));
}
B32_THUNK(_CGPDFContextSetURLForRect) {
    auto context = ref<CGContextRef>(c);
    auto url = ref<CFURLRef>(c);
    CGPDFContextSetURLForRect(context, url, rect(c));
}

// --- colors -----------------------------------------------------------------------------------------

// CGColorRef CGColorCreate(CGColorSpaceRef, const CGFloat *components): one per
// space component plus alpha.
B32_THUNK(_CGColorCreate) {
    auto space = ref<CGColorSpaceRef>(c);
    GuestAddr p = c.args.ptr();
    size_t count = CGColorSpaceGetNumberOfComponents(space) + 1;
    c.ret(c.rt.bridge().toGuest((id)CGColorCreate(space, components(c, p, count).data())));
}

// CGColorRef CGColorCreateGenericRGB(CGFloat r, CGFloat g, CGFloat b, CGFloat a) (Xojo's framework draws with them).
B32_THUNK(_CGColorCreateGenericRGB) {
    CGFloat r = cgf(c), g = cgf(c), b = cgf(c), a = cgf(c);
    c.ret(c.rt.bridge().toGuest((id)CGColorCreateGenericRGB(r, g, b, a)));
}
// CGColorRef CGColorCreateGenericGray(CGFloat gray, CGFloat a)
B32_THUNK(_CGColorCreateGenericGray) {
    CGFloat gray = cgf(c), a = cgf(c);
    c.ret(c.rt.bridge().toGuest((id)CGColorCreateGenericGray(gray, a)));
}
// CGColorSpaceRef CGBitmapContextGetColorSpace(CGContextRef): not retained, as the context holds it.
B32_THUNK(_CGBitmapContextGetColorSpace) {
    CGColorSpaceRef space = CGBitmapContextGetColorSpace(ref<CGContextRef>(c));
    c.ret(space ? c.rt.bridge().toGuest((id)space) : 0);
}

// CGColorRef CGColorCreateCopyWithAlpha(CGColorRef, CGFloat alpha)
B32_THUNK(_CGColorCreateCopyWithAlpha) {
    auto color = ref<CGColorRef>(c);
    c.ret(c.rt.bridge().toGuest((id)CGColorCreateCopyWithAlpha(color, cgf(c))));
}

// const CGFloat *CGColorGetComponents(CGColorRef): a guest float copy kept with the color.
B32_THUNK(_CGColorGetComponents) {
    auto color = ref<CGColorRef>(c);
    size_t count = CGColorGetNumberOfComponents(color);
    const CGFloat *values = CGColorGetComponents(color);
    std::vector<float> floats(values, values + count);
    c.ret(c.rt.bridge().guestBytes(floats.data(), uint32_t(count * sizeof(float)), (id)color));
}

B32_THUNK(_CGContextSetGrayFillColor) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat gray = cgf(c);
    CGContextSetGrayFillColor(ctx, gray, cgf(c));
}
B32_THUNK(_CGContextSetGrayStrokeColor) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat gray = cgf(c);
    CGContextSetGrayStrokeColor(ctx, gray, cgf(c));
}
B32_THUNK(_CGContextSetAlpha) {
    auto ctx = ref<CGContextRef>(c);
    CGContextSetAlpha(ctx, cgf(c));
}
// void CGContextSetShadowWithColor(CGContextRef, CGSize offset, CGFloat blur, CGColorRef)
B32_THUNK(_CGContextSetShadowWithColor) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat w = cgf(c), h = cgf(c), blur = cgf(c);
    CGContextSetShadowWithColor(ctx, CGSizeMake(w, h), blur, ref<CGColorRef>(c));
}

// --- more drawing ---------------------------------------------------------------------------------

B32_THUNK(_CGContextAddEllipseInRect) {
    auto ctx = ref<CGContextRef>(c);
    CGContextAddEllipseInRect(ctx, rect(c));
}
B32_THUNK(_CGContextStrokeEllipseInRect) {
    auto ctx = ref<CGContextRef>(c);
    CGContextStrokeEllipseInRect(ctx, rect(c));
}
B32_THUNK(_CGContextClearRect) {
    auto ctx = ref<CGContextRef>(c);
    const CGRect r = rect(c);
    CGContextClearRect(ctx, r);
#if defined(B32_GUEST_MAC)
    b32::appkit::clearedInContext(ctx, r);
#endif
}
B32_THUNK(_CGContextClipToRect) {
    auto ctx = ref<CGContextRef>(c);
    CGContextClipToRect(ctx, rect(c));
}
// void CGContextClipToRects(CGContextRef, const CGRect rects[], size_t count), CGContextAddRects, CGContextFillRects
// and CGContextStrokeRect's array forms: the guest's CGRects are four floats.
namespace {
std::vector<CGRect> guestRects(Call &c, GuestAddr at, uint32_t count) {
    std::vector<CGRect> rects(count);
    for (uint32_t i = 0; i < count; i++) {
        GuestAddr r = at + i * 16;
        rects[i] = CGRectMake(c.mem.read<float>(r), c.mem.read<float>(r + 4), c.mem.read<float>(r + 8), c.mem.read<float>(r + 12));
    }
    return rects;
}
}  // namespace
B32_THUNK(_CGContextClipToRects) {
    auto ctx = ref<CGContextRef>(c);
    GuestAddr at = c.args.ptr();
    uint32_t count = c.args.u32();
    auto rects = guestRects(c, at, count);
    CGContextClipToRects(ctx, rects.data(), count);
}
B32_THUNK(_CGContextAddRects) {
    auto ctx = ref<CGContextRef>(c);
    GuestAddr at = c.args.ptr();
    uint32_t count = c.args.u32();
    auto rects = guestRects(c, at, count);
    CGContextAddRects(ctx, rects.data(), count);
}
// void CGContextAddLines(CGContextRef, const CGPoint *, size_t), void CGPathAddRects(CGMutablePathRef, const CGAffineTransform *, const CGRect *, size_t)
B32_THUNK(_CGContextAddLines) {
    auto ctx = ref<CGContextRef>(c);
    GuestAddr at = c.args.ptr();
    const uint32_t count = c.args.u32();
    std::vector<CGPoint> points(count);
    for (uint32_t i = 0; i < count; i++) points[i] = CGPointMake(c.mem.read<float>(at + i * 8), c.mem.read<float>(at + i * 8 + 4));
    if (ctx && count) CGContextAddLines(ctx, points.data(), count);
}
B32_THUNK(_CGPathAddRects) {
    auto path = (CGMutablePathRef)ref<CGPathRef>(c);
    GuestAddr m = c.args.ptr(), at = c.args.ptr();
    const uint32_t count = c.args.u32();
    CGAffineTransform t = CGAffineTransformIdentity;
    if (m) t = CGAffineTransformMake(c.mem.read<float>(m), c.mem.read<float>(m + 4), c.mem.read<float>(m + 8), c.mem.read<float>(m + 12), c.mem.read<float>(m + 16), c.mem.read<float>(m + 20));
    auto rects = guestRects(c, at, count);
    if (path && count) CGPathAddRects(path, m ? &t : nullptr, rects.data(), count);
}
B32_THUNK(_CGContextFillRects) {
    auto ctx = ref<CGContextRef>(c);
    GuestAddr at = c.args.ptr();
    uint32_t count = c.args.u32();
    auto rects = guestRects(c, at, count);
    CGContextFillRects(ctx, rects.data(), count);
}
B32_THUNK(_CGContextConcatCTM) {
    auto ctx = ref<CGContextRef>(c);
    CGContextConcatCTM(ctx, transform(c));
}
// CGPatternRef CGPatternCreate(void *info, CGRect bounds, CGAffineTransform, CGFloat xStep, CGFloat yStep,
//     CGPatternTiling, bool isColored, const CGPatternCallbacks *): the guest's callbacks (version, drawPattern,
// releaseInfo: 12 bytes) run for the host's pattern, drawPattern given the host context's guest handle (Scrabble3D's
// Qt 4 brushes).
namespace {
struct GuestPattern {
    GuestAddr info, draw, release;
};
std::mutex patternLock;
std::unordered_map<CGPatternRef, bool> patternColored;
}  // namespace
B32_THUNK(_CGPatternCreate) {
    GuestAddr info = c.args.ptr();
    CGRect bounds = rect(c);
    CGAffineTransform matrix = transform(c);
    CGFloat xStep = cgf(c), yStep = cgf(c);
    auto tiling = CGPatternTiling(c.args.u32());
    bool colored = (c.args.u32() & 0xFF) != 0;
    GuestAddr callbacks = c.args.ptr();
    auto *g = new GuestPattern{info, callbacks ? c.mem.read<uint32_t>(callbacks + 4) : 0,
                               callbacks ? c.mem.read<uint32_t>(callbacks + 8) : 0};
    static const CGPatternCallbacks hostCallbacks = {
        0,
        [](void *p, CGContextRef ctx) {
            auto *g = static_cast<GuestPattern *>(p);
            if (g->draw) Runtime::threadCpu().call(g->draw, {g->info, objc::Bridge::shared()->toGuest((id)ctx)});
        },
        [](void *p) {
            auto *g = static_cast<GuestPattern *>(p);
            if (g->release) Runtime::threadCpu().call(g->release, {g->info});
            delete g;
        },
    };
    CGPatternRef pattern = CGPatternCreate(g, bounds, matrix, xStep, yStep, tiling, colored, &hostCallbacks);
    if (pattern) {
        std::lock_guard guard(patternLock);
        patternColored[pattern] = colored;
    }
    c.ret(c.rt.bridge().toGuest((id)pattern));
}
// void CGContextSetFillPattern(CGContextRef, CGPatternRef, const CGFloat components[]): a coloured pattern's
// components are its alpha alone; an uncoloured one's are the base space's and alpha, up to five read (CMYK).
static bool patternHasColor(CGPatternRef pattern) {
    std::lock_guard guard(patternLock);
    auto it = patternColored.find(pattern);
    return it == patternColored.end() || it->second;
}
B32_THUNK(_CGContextSetFillPattern) {
    auto ctx = ref<CGContextRef>(c);
    auto pattern = ref<CGPatternRef>(c);
    GuestAddr in = c.args.ptr();
    if (!ctx || !pattern || !in) return;
    std::vector<CGFloat> values = components(c, in, patternHasColor(pattern) ? 1 : 5);
    CGContextSetFillPattern(ctx, pattern, values.data());
}
// void CGContextSetStrokePattern(CGContextRef, CGPatternRef, const CGFloat components[]), and CGColorRef
// CGColorCreateWithPattern(CGColorSpaceRef, CGPatternRef, const CGFloat components[]).
B32_THUNK(_CGContextSetStrokePattern) {
    auto ctx = ref<CGContextRef>(c);
    auto pattern = ref<CGPatternRef>(c);
    GuestAddr in = c.args.ptr();
    if (!ctx || !pattern || !in) return;
    CGContextSetStrokePattern(ctx, pattern, components(c, in, patternHasColor(pattern) ? 1 : 5).data());
}
B32_THUNK(_CGColorCreateWithPattern) {
    auto space = ref<CGColorSpaceRef>(c);
    auto pattern = ref<CGPatternRef>(c);
    GuestAddr in = c.args.ptr();
    if (!space || !pattern || !in) return c.ret(0);
    c.ret(c.rt.bridge().toGuest((id)CGColorCreateWithPattern(space, pattern, components(c, in, patternHasColor(pattern) ? 1 : 5).data())));
}
B32_THUNK(_CGContextRotateCTM) {
    auto ctx = ref<CGContextRef>(c);
    CGContextRotateCTM(ctx, cgf(c));
}
B32_THUNK(_CGContextSetTextMatrix) {
    auto ctx = ref<CGContextRef>(c);
    CGContextSetTextMatrix(ctx, transform(c));
}
B32_THUNK(_CGContextSetTextPosition) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat x = cgf(c);
    CGContextSetTextPosition(ctx, x, cgf(c));
}
// CGPoint CGContextGetTextPosition(CGContextRef), returned through r0
// CGPoint CGContextConvertPointToUserSpace(CGContextRef, CGPoint) and ...ToDeviceSpace, CGSize ...SizeTo..., CGRect
// ...RectTo...: the host's conversions, with the guest's floats (Qt 4: Kakuro Nichiyou).
B32_THUNK(_CGContextConvertPointToUserSpace) {
    StructResult out(c, 8);
    auto ctx = ref<CGContextRef>(c);
    CGPoint p = CGContextConvertPointToUserSpace(ctx, point(c));
    c.mem.write<float>(out, float(p.x)), c.mem.write<float>(out + 4, float(p.y));
}
B32_THUNK(_CGContextConvertPointToDeviceSpace) {
    StructResult out(c, 8);
    auto ctx = ref<CGContextRef>(c);
    CGPoint p = CGContextConvertPointToDeviceSpace(ctx, point(c));
    c.mem.write<float>(out, float(p.x)), c.mem.write<float>(out + 4, float(p.y));
}
B32_THUNK(_CGContextConvertSizeToUserSpace) {
    StructResult out(c, 8);
    auto ctx = ref<CGContextRef>(c);
    CGPoint in = point(c);
    CGSize z = CGContextConvertSizeToUserSpace(ctx, CGSizeMake(in.x, in.y));
    c.mem.write<float>(out, float(z.width)), c.mem.write<float>(out + 4, float(z.height));
}
B32_THUNK(_CGContextConvertSizeToDeviceSpace) {
    StructResult out(c, 8);
    auto ctx = ref<CGContextRef>(c);
    CGPoint in = point(c);
    CGSize z = CGContextConvertSizeToDeviceSpace(ctx, CGSizeMake(in.x, in.y));
    c.mem.write<float>(out, float(z.width)), c.mem.write<float>(out + 4, float(z.height));
}
B32_THUNK(_CGContextConvertRectToUserSpace) {
    StructResult out(c, 16);
    auto ctx = ref<CGContextRef>(c);
    CGRect r = CGContextConvertRectToUserSpace(ctx, rect(c));
    const float f[4] = {float(r.origin.x), float(r.origin.y), float(r.size.width), float(r.size.height)};
    for (int i = 0; i < 4; i++) c.mem.write<float>(out + 4 * i, f[i]);
}
B32_THUNK(_CGContextConvertRectToDeviceSpace) {
    StructResult out(c, 16);
    auto ctx = ref<CGContextRef>(c);
    CGRect r = CGContextConvertRectToDeviceSpace(ctx, rect(c));
    const float f[4] = {float(r.origin.x), float(r.origin.y), float(r.size.width), float(r.size.height)};
    for (int i = 0; i < 4; i++) c.mem.write<float>(out + 4 * i, f[i]);
}
B32_THUNK(_CGContextGetTextPosition) {
    StructResult out(c, 8);
    CGPoint at = CGContextGetTextPosition(ref<CGContextRef>(c));
    c.mem.write<float>(out, float(at.x));
    c.mem.write<float>(out + 4, float(at.y));
}

// void CGContextDrawLinearGradient(CGContextRef, CGGradientRef, CGPoint start, CGPoint end, CGGradientDrawingOptions)
B32_THUNK(_CGContextDrawLinearGradient) {
    auto ctx = ref<CGContextRef>(c);
    auto gradient = ref<CGGradientRef>(c);
    CGPoint start = point(c), end = point(c);
    CGContextDrawLinearGradient(ctx, gradient, start, end, c.args.u32());
}
// void CGContextDrawRadialGradient(CGContextRef, CGGradientRef, CGPoint startCenter, CGFloat startRadius,
//                                  CGPoint endCenter, CGFloat endRadius, CGGradientDrawingOptions)
B32_THUNK(_CGContextDrawRadialGradient) {
    auto ctx = ref<CGContextRef>(c);
    auto gradient = ref<CGGradientRef>(c);
    CGPoint start = point(c);
    CGFloat startRadius = cgf(c);
    CGPoint end = point(c);
    CGFloat endRadius = cgf(c);
    CGContextDrawRadialGradient(ctx, gradient, start, startRadius, end, endRadius, c.args.u32());
}

// CGGradientRef CGGradientCreateWithColorComponents(CGColorSpaceRef, const CGFloat components[],
//                                                   const CGFloat locations[], size_t count)
B32_THUNK(_CGGradientCreateWithColorComponents) {
    auto space = ref<CGColorSpaceRef>(c);
    GuestAddr comps = c.args.ptr(), locs = c.args.ptr();
    size_t count = c.args.u32();
    size_t perColor = CGColorSpaceGetNumberOfComponents(space) + 1;
    std::vector<CGFloat> colors = components(c, comps, perColor * count);
    std::vector<CGFloat> locations;
    if (locs) locations = components(c, locs, count);
    c.ret(c.rt.bridge().toGuest(
        (id)CGGradientCreateWithColorComponents(space, colors.data(), locs ? locations.data() : nullptr, count)));
}

// --- paths ------------------------------------------------------------------------------------------

namespace {
// An optional const CGAffineTransform * argument.
bool optionalTransform(Call &c, GuestAddr p, CGAffineTransform &t) {
    if (!p) return false;
    std::vector<float> v = c.mem.readArray<float>(p, 6);
    t = CGAffineTransformMake(v[0], v[1], v[2], v[3], v[4], v[5]);
    return true;
}
}  // namespace

// void CGPathAddPath(CGMutablePathRef, const CGAffineTransform *, CGPathRef), CGContextDrawTiledImage(CGContextRef, CGRect, CGImageRef)
B32_THUNK(_CGPathAddPath) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGPathAddPath(path, has ? &t : nullptr, ref<CGPathRef>(c));
}
B32_THUNK(_CGContextDrawTiledImage) {
    auto ctx = ref<CGContextRef>(c);
    CGRect r = rect(c);
    CGContextDrawTiledImage(ctx, r, ref<CGImageRef>(c));
}
B32_THUNK(_CGPathAddRect) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGPathAddRect(path, has ? &t : nullptr, rect(c));
}
B32_THUNK(_CGPathAddEllipseInRect) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGPathAddEllipseInRect(path, has ? &t : nullptr, rect(c));
}
// void CGPathAddLines(CGMutablePathRef, const CGAffineTransform *, const CGPoint points[], size_t count)
B32_THUNK(_CGPathAddLines) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    GuestAddr points = c.args.ptr();
    uint32_t count = c.args.u32();
    std::vector<CGPoint> host(count);
    for (uint32_t i = 0; i < count; i++)
        host[i] = CGPointMake(c.mem.read<float>(points + i * 8), c.mem.read<float>(points + i * 8 + 4));
    CGPathAddLines(path, has ? &t : nullptr, host.data(), count);
}
B32_THUNK(_CGPathMoveToPoint) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGFloat x = cgf(c);
    CGPathMoveToPoint(path, has ? &t : nullptr, x, cgf(c));
}
B32_THUNK(_CGPathAddLineToPoint) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGFloat x = cgf(c);
    CGPathAddLineToPoint(path, has ? &t : nullptr, x, cgf(c));
}
// bool CGPathContainsPoint(CGPathRef, const CGAffineTransform *, CGPoint, bool eoFill)
// bool CGContextPathContainsPoint(CGContextRef, CGPoint, CGPathDrawingMode): Model2Icon.
B32_THUNK(_CGContextPathContainsPoint) {
    auto ctx = ref<CGContextRef>(c);
    CGPoint p = point(c);
    c.ret(ctx && CGContextPathContainsPoint(ctx, p, CGPathDrawingMode(c.args.u32())) ? 1u : 0u);
}
B32_THUNK(_CGPathContainsPoint) {
    auto path = ref<CGPathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGPoint p = point(c);
    c.ret(CGPathContainsPoint(path, has ? &t : nullptr, p, c.args.u32() != 0));
}
// CGPathRef CGPathCreateCopyByStrokingPath(CGPathRef, const CGAffineTransform *, CGFloat lineWidth,
//                                          CGLineCap, CGLineJoin, CGFloat miterLimit)
B32_THUNK(_CGPathCreateCopyByStrokingPath) {
    auto path = ref<CGPathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGFloat width = cgf(c);
    auto cap = CGLineCap(c.args.i32());
    auto join = CGLineJoin(c.args.i32());
    c.ret(c.rt.bridge().toGuest((id)CGPathCreateCopyByStrokingPath(path, has ? &t : nullptr, width, cap, join, cgf(c))));
}

// --- geometry ----------------------------------------------------------------------------------------

// CGRect CGImageCreateWithImageInRect(CGImageRef, CGRect)
// CGImageRef CGImageCreateWithMaskingColors(CGImageRef, const CGFloat components[]): the image with a range of colors left out, a lowest and
// a highest value for each component, or NULL (REALbasic's framework draws an icon in a list so: iFileX).
B32_THUNK(_CGImageCreateWithMaskingColors) {
    auto image = ref<CGImageRef>(c);
    const GuestAddr ranges = c.args.ptr();
    CGColorSpaceRef space = image ? CGImageGetColorSpace(image) : nullptr;
    if (!space || !ranges) return c.ret(0);
    std::vector<CGFloat> values(2 * CGColorSpaceGetNumberOfComponents(space));
    for (size_t i = 0; i < values.size(); i++) values[i] = c.mem.read<float>(ranges + uint32_t(i) * 4);
    c.ret(c.rt.bridge().toGuest((id)CGImageCreateWithMaskingColors(image, values.data())));
}
B32_THUNK(_CGImageCreateWithImageInRect) {
    auto image = ref<CGImageRef>(c);
    c.ret(c.rt.bridge().toGuest((id)CGImageCreateWithImageInRect(image, rect(c))));
}

// CGRect CGRectApplyAffineTransform(CGRect, CGAffineTransform): through r0.
B32_THUNK(_CGRectApplyAffineTransform) {
    StructResult out(c, 16);
    CGRect r = rect(c);
    CGRect result = CGRectApplyAffineTransform(r, transform(c));
    const float v[4] = {float(result.origin.x), float(result.origin.y), float(result.size.width), float(result.size.height)};
    c.mem.writeArray<float>(out, v, 4);
}

// void CGRectDivide(CGRect, CGRect *slice, CGRect *remainder, CGFloat amount, CGRectEdge)
B32_THUNK(_CGRectDivide) {
    CGRect r = rect(c);
    GuestAddr slice = c.args.ptr(), remainder = c.args.ptr();
    CGFloat amount = cgf(c);
    CGRect s, rest;
    CGRectDivide(r, &s, &rest, amount, CGRectEdge(c.args.u32()));
    const float sv[4] = {float(s.origin.x), float(s.origin.y), float(s.size.width), float(s.size.height)};
    const float rv[4] = {float(rest.origin.x), float(rest.origin.y), float(rest.size.width), float(rest.size.height)};
    if (slice) c.mem.writeArray<float>(slice, sv, 4);
    if (remainder) c.mem.writeArray<float>(remainder, rv, 4);
}

B32_THUNK(_CGAffineTransformIsIdentity) { c.ret(CGAffineTransformIsIdentity(transform(c))); }
B32_THUNK(_CGAffineTransformEqualToTransform) {
    CGAffineTransform a = transform(c);
    c.ret(CGAffineTransformEqualToTransform(a, transform(c)));
}

// --- fonts and data providers -----------------------------------------------------------------

// CGDataProviderRef CGDataProviderCreateWithData(void *info, const void *data, size_t size,
//     CGDataProviderReleaseDataCallback): the bytes stay in guest memory, which never moves. The host provider's
// release, on whatever thread frees it, queues the guest's callback, which releaseProviderData calls on a guest
// thread. 2299 (REALbasic) copies a window's pixels into a buffer of its own for each update and deletes it in its
// callback, and without the callback ran out of guest heap in seconds.
namespace {
struct ProviderRelease {
    GuestAddr callback, info, data;
    uint32_t size;
    GuestAddr then = 0;  // and a second call after it, with the info alone
};
std::mutex providerReleasesLock;
std::vector<ProviderRelease> providerReleases;
void queueProviderRelease(void *record, const void *, size_t) {
    auto *r = static_cast<ProviderRelease *>(record);
    {
        std::lock_guard guard(providerReleasesLock);
        providerReleases.push_back(*r);
    }
    delete r;
}
}  // namespace
void b32::appkit::releaseProviderData(Call &c) {
    std::vector<ProviderRelease> due;
    {
        std::lock_guard guard(providerReleasesLock);
        if (providerReleases.empty()) return;
        due.swap(providerReleases);
    }
    for (const ProviderRelease &r : due) {
        if (r.callback) c.cpu.call(r.callback, {r.info, r.data, r.size});
        if (r.then) c.cpu.call(r.then, {r.info});
    }
}
// A provider over the program's memory, for CGDataProviderCreateDirect and CGDataProviderCreateDirectAccess: releaseBytePointer(info, bytes) and
// releaseInfo(info) are called once the host is done with it. Opera draws its window into such memory for as long as the image lasts. The bytes were copied before
// this and the callbacks called at once, so it drew into a block it had freed.
CGDataProviderRef b32::directProvider(Call &c, GuestAddr info, GuestAddr bytes, uint32_t size, GuestAddr releaseBytes, GuestAddr releaseInfo) {
    b32::appkit::releaseProviderData(c);
    auto *record = new ProviderRelease{releaseBytes, info, bytes, size, releaseInfo};
    return CGDataProviderCreateWithData(record, c.mem.ptr<void>(bytes), size, queueProviderRelease);
}
B32_THUNK(_CGDataProviderCreateWithData) {
    GuestAddr info = c.args.ptr();
    GuestAddr data = c.args.ptr();
    size_t size = c.args.u32();
    GuestAddr release = c.args.ptr();
    b32::appkit::releaseProviderData(c);
    if (!release) return c.ret(c.rt.bridge().toGuest((id)CGDataProviderCreateWithData(nullptr, c.mem.ptr<void>(data), size, nullptr)));
    auto *record = new ProviderRelease{release, info, data, uint32_t(size)};
    c.ret(c.rt.bridge().toGuest((id)CGDataProviderCreateWithData(record, c.mem.ptr<void>(data), size, queueProviderRelease)));
}

// CGDataProviderRef CGDataProviderCreate(void *info, const CGDataProviderCallbacks *) (10.4: getBytes, skipBytes,
// rewind, releaseProvider): a sequential provider, read to its end here through the guest's getBytes into host data
// (rewound first if it has nothing left), after which its release callback is called (every byte is taken by then). At most 256 MB.
B32_THUNK(_CGDataProviderCreate) {
    GuestAddr info = c.args.ptr(), callbacks = c.args.ptr();
    if (!callbacks) return c.ret(0);
    GuestAddr getBytes = c.mem.read<uint32_t>(callbacks), rewind = c.mem.read<uint32_t>(callbacks + 8);
    GuestAddr release = c.mem.read<uint32_t>(callbacks + 12);
    NSMutableData *data = [NSMutableData data];
    constexpr uint32_t kChunk = 65536;
    GuestAddr buffer = c.heap.alloc(kChunk, 16);
    // A stream found at its end is rewound and read again: SDL_image's ImageIO loader tries one format after
    // another over the same SDL_RWops, each through a new provider, and gave every one after the first nothing
    // (Rainbow Space Donkey Escape and other Niall Moody games: "failed assertion `it != images.end()'").
    for (int pass = 0; pass < 2 && getBytes && !data.length; pass++) {
        if (pass) {
            if (!rewind) break;
            c.cpu.call(rewind, {info});
        }
        while (data.length < (256u << 20)) {
            uint32_t got = uint32_t(c.cpu.call(getBytes, {info, buffer, kChunk}));
            if (!got || got > kChunk) break;
            [data appendBytes:c.mem.ptr<void>(buffer) length:got];
        }
    }
    c.heap.free(buffer);
    if (release) c.cpu.call(release, {info});
    c.ret(c.rt.bridge().toGuest((id)CGDataProviderCreateWithCFData((CFDataRef)data)));
}

// CGDataConsumerRef CGDataConsumerCreate(void *info, const CGDataConsumerCallbacks *): { size_t putBytes(info, const void *, size_t), void
// releaseConsumer(info) }. The bytes reach the guest's putBytes in pieces of 64 KB or less (VideoPad).
namespace {
struct GuestConsumer {
    Runtime *rt;
    GuestAddr info, put, release;
};
constexpr uint32_t kConsumerChunk = 65536;
}  // namespace
B32_THUNK(_CGDataConsumerCreate) {
    GuestAddr info = c.args.ptr(), callbacks = c.args.ptr();
    if (!callbacks) return c.ret(0);
    auto *g = new GuestConsumer{&c.rt, info, c.mem.read<uint32_t>(callbacks), c.mem.read<uint32_t>(callbacks + 4)};
    static const CGDataConsumerCallbacks hostCallbacks = {
        [](void *p, const void *data, size_t count) -> size_t {
            auto *g = static_cast<GuestConsumer *>(p);
            if (!g->put) return 0;
            const GuestAddr buffer = g->rt->heap().alloc(kConsumerChunk, 16);
            size_t done = 0;
            while (done < count) {
                const uint32_t piece = uint32_t(std::min<size_t>(count - done, kConsumerChunk));
                g->rt->mem().copyIn(buffer, static_cast<const uint8_t *>(data) + done, piece);
                const uint32_t took = uint32_t(Runtime::threadCpu().call(g->put, {g->info, buffer, piece}));
                done += std::min(took, piece);
                if (took < piece) break;
            }
            g->rt->heap().free(buffer);
            return done;
        },
        [](void *p) {
            auto *g = static_cast<GuestConsumer *>(p);
            if (g->release) Runtime::threadCpu().call(g->release, {g->info});
            delete g;
        },
    };
    c.ret(c.rt.bridge().toGuest((id)CGDataConsumerCreate(g, &hostCallbacks)));
}
// const CGFloat *CGImageGetDecode(CGImageRef): 0, the default mapping of an image's samples.
B32_THUNK(_CGImageGetDecode) { c.ret(0); }

// bool CGFontGetGlyphAdvances(CGFontRef, const CGGlyph glyphs[], size_t count, int advances[]):
// 16-bit glyphs in, 32-bit advances out, in the guest's byte order.
B32_THUNK(_CGFontGetGlyphAdvances) {
    auto font = ref<CGFontRef>(c);
    GuestAddr glyphs = c.args.ptr();
    size_t count = c.args.u32();
    GuestAddr advances = c.args.ptr();
    std::vector<CGGlyph> hostGlyphs = c.mem.readArray<CGGlyph>(glyphs, count);
    std::vector<int> hostAdvances(count);
    bool ok = CGFontGetGlyphAdvances(font, hostGlyphs.data(), count, hostAdvances.data());
    c.mem.writeArray<int32_t>(advances, hostAdvances.data(), count);
    c.ret(ok);
}

// bool CGFontGetGlyphBBoxes(CGFontRef, const CGGlyph glyphs[], size_t count, CGRect bboxes[]):
// the guest's CGRects are four floats.
B32_THUNK(_CGFontGetGlyphBBoxes) {
    auto font = ref<CGFontRef>(c);
    GuestAddr glyphs = c.args.ptr();
    size_t count = c.args.u32();
    GuestAddr bboxes = c.args.ptr();
    std::vector<CGRect> rects(count);
    std::vector<CGGlyph> hostGlyphs = c.mem.readArray<CGGlyph>(glyphs, count);
    bool ok = CGFontGetGlyphBBoxes(font, hostGlyphs.data(), count, rects.data());
    for (size_t i = 0; ok && i < count; i++) {
        const CGRect &r = rects[i];
        const float v[4] = {float(r.origin.x), float(r.origin.y), float(r.size.width), float(r.size.height)};
        c.mem.writeArray<float>(bboxes + GuestAddr(i * sizeof v), v, 4);
    }
    c.ret(ok);
}

// CGPathRef CGFontGetGlyphPath(CGFontRef, const CGAffineTransform *, int, CGGlyph), a private call Cairo's Quartz
// fonts look up with dlsym and need: without it Cairo made no font at all, and Wesnoth's text was all empty boxes
// ("failed to create cairo scaled font"). The glyph's outline in em units under the transform, for the caller to
// release. CoreText gives the same outline as the host's own private call, checked on this Mac, but nothing for a
// glyph with no outline, where the private call gives an empty path: an empty path is answered then.
B32_THUNK(_CGFontGetGlyphPath) {
    auto font = ref<CGFontRef>(c);
    GuestAddr matrix = c.args.ptr();
    c.args.u32();
    CGGlyph glyph = CGGlyph(c.args.u32());
    CGAffineTransform t = CGAffineTransformIdentity;
    if (matrix) {
        float v[6];
        for (int i = 0; i < 6; i++) v[i] = c.mem.read<float>(matrix + uint32_t(i) * 4);
        t = CGAffineTransformMake(v[0], v[1], v[2], v[3], v[4], v[5]);
    }
    CGPathRef path = nullptr;
    if (font) {
        CTFontRef ct = CTFontCreateWithGraphicsFont(font, 1.0, nullptr, nullptr);
        if (ct) {
            path = CTFontCreatePathForGlyph(ct, glyph, &t);
            CFRelease(ct);
        }
    }
    if (!path) path = CGPathCreateMutable();
    c.ret(c.rt.bridge().toGuest((id)path));
}
// CGRect CGFontGetFontBBox(CGFontRef): through r0. Cairo sizes a font's extents from it when it is there.
B32_THUNK(_CGFontGetFontBBox) {
    StructResult out(c, 16);
    CGRect r = CGFontGetFontBBox(ref<CGFontRef>(c));
    const float f[4] = {float(r.origin.x), float(r.origin.y), float(r.size.width), float(r.size.height)};
    c.mem.writeArray<float>(out, f, 4);
}

// CGContextShowGlyphsAtPoint is gone from the macOS SDK; it's drawn with
// CGContextShowGlyphsAtPositions, laying glyphs out by their advances in the
// font and size the guest set on the context (which CG doesn't hand back).
namespace {
struct TextState {
    CGFontRef font = nullptr;
    CGFloat size = 0;
    CGFloat spacing = 0;  // CGContextSetCharacterSpacing's, added after each glyph
};
std::mutex textLock;
std::unordered_map<CGContextRef, TextState> textStates;
}  // namespace

B32_THUNK(_CGContextSetFont) {
    auto ctx = ref<CGContextRef>(c);
    auto font = ref<CGFontRef>(c);
    CGContextSetFont(ctx, font);
    std::lock_guard guard(textLock);
    TextState &state = textStates[ctx];
    if (font) CGFontRetain(font);
    if (state.font) CGFontRelease(state.font);
    state.font = font;
}

// void CGContextSetCharacterSpacing(CGContextRef, CGFloat): kept for the glyphs placed here, which the host's own
// spacing doesn't reach (Angband spaces Monaco's 8.4-point glyphs to its 9-point cells so).
B32_THUNK(_CGContextSetCharacterSpacing) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat spacing = cgf(c);
    CGContextSetCharacterSpacing(ctx, spacing);
    std::lock_guard guard(textLock);
    textStates[ctx].spacing = spacing;
}
B32_THUNK(_CGContextSetFontSize) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat size = cgf(c);
    CGContextSetFontSize(ctx, size);
    std::lock_guard guard(textLock);
    textStates[ctx].size = size;
}

// CGFontRef CGContextGetFont(CGContextRef): the font the guest set last, which CG doesn't hand back.
B32_THUNK(_CGContextGetFont) {
    auto ctx = ref<CGContextRef>(c);
    std::lock_guard guard(textLock);
    auto it = textStates.find(ctx);
    c.ret(it != textStates.end() && it->second.font ? c.rt.bridge().toGuest((id)it->second.font) : 0);
}

// void CGContextShowGlyphsWithDeviceAdvances(CGContextRef, const CGGlyph *, const CGSize *advances, size_t):
// the advances are two floats each in the guest.
B32_THUNK(_CGContextShowGlyphsWithDeviceAdvances) {
    auto ctx = ref<CGContextRef>(c);
    GuestAddr glyphs = c.args.ptr(), advances = c.args.ptr();
    size_t count = c.args.u32();
    std::vector<CGGlyph> hostGlyphs = c.mem.readArray<CGGlyph>(glyphs, count);
    std::vector<float> sizes = c.mem.readArray<float>(advances, count * 2);
    std::vector<CGSize> hostAdvances(count);
    for (size_t i = 0; i < count; i++) hostAdvances[i] = CGSizeMake(sizes[i * 2], sizes[i * 2 + 1]);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGContextShowGlyphsWithAdvances(ctx, hostGlyphs.data(), hostAdvances.data(), count);
#pragma clang diagnostic pop
}

// void CGFontGetGlyphsForUnicodes(CGFontRef, const UniChar[], CGGlyph[], size_t count): through a CTFont of the
// same font, which is what answers it now.
B32_THUNK(_CGFontGetGlyphsForUnicodes) {
    auto font = ref<CGFontRef>(c);
    GuestAddr characters = c.args.ptr(), glyphsOut = c.args.ptr();
    size_t count = c.args.u32();
    std::vector<UniChar> chars = c.mem.readArray<UniChar>(characters, count);
    std::vector<CGGlyph> glyphs(count, 0);
    if (CTFontRef ct = CTFontCreateWithGraphicsFont(font, 0, nullptr, nullptr)) {
        CTFontGetGlyphsForCharacters(ct, chars.data(), glyphs.data(), CFIndex(count));
        CFRelease(ct);
    }
    c.mem.writeArray<CGGlyph>(glyphsOut, glyphs.data(), count);
}

B32_THUNK(_CGContextAddCurveToPoint) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat x1 = cgf(c), y1 = cgf(c), x2 = cgf(c), y2 = cgf(c), x = cgf(c);
    CGContextAddCurveToPoint(ctx, x1, y1, x2, y2, x, cgf(c));
}
B32_THUNK(_CGContextStrokeRectWithWidth) {
    auto ctx = ref<CGContextRef>(c);
    CGRect r = rect(c);
    CGContextStrokeRectWithWidth(ctx, r, cgf(c));
}
B32_THUNK(_CGContextSetPatternPhase) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat w = cgs(c);
    CGContextSetPatternPhase(ctx, CGSizeMake(w, cgs(c)));
}

// CoreGraphics Services, the window server's private calls (windows grouped to move and order together,
// a window's opacity): there's no window server to ask here, so they succeed and do nothing.
B32_THUNK(_CGSDefaultConnectionForThread) { c.ret(1); }
B32_THUNK(_CGSAddWindowToWindowOrderingGroup) { c.ret(0); }
B32_THUNK(_CGSRemoveFromOrderingGroup) { c.ret(0); }
B32_THUNK(_CGSAddWindowToWindowMovementGroup) { c.ret(0); }
B32_THUNK(_CGSRemoveWindowFromWindowMovementGroup) { c.ret(0); }
B32_THUNK(_CGSSetWindowOpacity) { c.ret(0); }

// void CGContextShowGlyphsAtPoint(CGContextRef, CGFloat x, CGFloat y, const CGGlyph glyphs[], size_t count)
namespace {
// Draws the glyphs from the point (x, y) in user space and leaves the text position after them, as the old
// CGContextShowGlyphsAtPoint did. The point becomes the text matrix's translation and the glyphs' positions are
// their advances along the text's baseline, since CGContextShowGlyphsAtPositions takes positions in text space:
// through a text matrix that flips y (Angband's [1 0 0 -1] over a flipped CTM), positions given in user space
// put every glyph outside the context.
void showGlyphsAt(CGContextRef ctx, CGFloat x, CGFloat y, const CGGlyph *glyphs, size_t count) {
    TextState state;
    {
        std::lock_guard guard(textLock);
        state = textStates[ctx];
    }
    std::vector<int> advances(count);
    if (state.font) CGFontGetGlyphAdvances(state.font, glyphs, count, advances.data());
    CGFloat scale = state.font ? state.size / CGFontGetUnitsPerEm(state.font) : 0;
    std::vector<CGPoint> positions(count);
    CGFloat pen = 0;
    for (size_t i = 0; i < count; i++) {
        positions[i] = CGPointMake(pen, 0);
        pen += advances[i] * scale + state.spacing;
    }
    CGContextSetTextPosition(ctx, x, y);
    CGContextShowGlyphsAtPositions(ctx, glyphs, positions.data(), count);
    CGAffineTransform t = CGContextGetTextMatrix(ctx);
    CGContextSetTextPosition(ctx, x + t.a * pen, y + t.b * pen);
    static const bool trace = getenv("B32_TRACE_TEXT") != nullptr;
    if (trace) {
        CGAffineTransform m = CGContextGetCTM(ctx);
        CGRect clip = CGContextGetClipBoundingBox(ctx);
        log("CGContext glyphs at (%.1f, %.1f): %zu, first %u, size %.1f, font %p; ctm [%.2f %.2f %.2f %.2f %.1f %.1f], "
            "text [%.2f %.2f %.2f %.2f], clip %.0f,%.0f %.0fx%.0f",
            x, y, count, count ? glyphs[0] : 0, state.size, state.font, m.a, m.b, m.c, m.d, m.tx, m.ty, t.a, t.b, t.c, t.d,
            clip.origin.x, clip.origin.y, clip.size.width, clip.size.height);
    }
}
}  // namespace

B32_THUNK(_CGContextShowGlyphsAtPoint) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat x = cgf(c), y = cgf(c);
    GuestAddr glyphs = c.args.ptr();
    size_t count = c.args.u32();
    std::vector<CGGlyph> hostGlyphs = c.mem.readArray<CGGlyph>(glyphs, count);
    showGlyphsAt(ctx, x, y, hostGlyphs.data(), count);
}
// void CGContextShowGlyphsWithAdvances(CGContextRef, const CGGlyph[], const CGSize advances[], size_t count): the
// host's own, the guest's CGSize two floats (Scrabble3D, Algodoo).
B32_THUNK(_CGContextShowGlyphsWithAdvances) {
    auto ctx = ref<CGContextRef>(c);
    GuestAddr glyphs = c.args.ptr(), advancesIn = c.args.ptr();
    size_t count = c.args.u32();
    std::vector<CGGlyph> hostGlyphs = c.mem.readArray<CGGlyph>(glyphs, count);
    std::vector<CGSize> advances(count);
    for (size_t i = 0; i < count; i++)
        advances[i] = CGSizeMake(c.mem.read<float>(advancesIn + uint32_t(i) * 8), c.mem.read<float>(advancesIn + uint32_t(i) * 8 + 4));
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGContextShowGlyphsWithAdvances(ctx, hostGlyphs.data(), advances.data(), count);
#pragma clang diagnostic pop
}
// void CGContextShowGlyphsAtPositions(CGContextRef, const CGGlyph[], const CGPoint[], size_t count)
B32_THUNK(_CGContextShowGlyphsAtPositions) {
    auto ctx = ref<CGContextRef>(c);
    const GuestAddr glyphs = c.args.ptr(), places = c.args.ptr();
    const size_t count = c.args.u32();
    if (!ctx || !count) return;
    std::vector<CGGlyph> hostGlyphs = c.mem.readArray<CGGlyph>(glyphs, count);
    const std::vector<CGFloat> xy = components(c, places, count * 2);
    std::vector<CGPoint> positions(count);
    for (size_t i = 0; i < count; i++) positions[i] = CGPointMake(xy[i * 2], xy[i * 2 + 1]);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGContextShowGlyphsAtPositions(ctx, hostGlyphs.data(), positions.data(), count);
#pragma clang diagnostic pop
}
// void CGContextShowGlyphs(CGContextRef, const CGGlyph glyphs[], size_t count): from the text
// position, which moves past them.
B32_THUNK(_CGContextShowGlyphs) {
    auto ctx = ref<CGContextRef>(c);
    GuestAddr glyphs = c.args.ptr();
    size_t count = c.args.u32();
    std::vector<CGGlyph> hostGlyphs = c.mem.readArray<CGGlyph>(glyphs, count);
    CGPoint at = CGContextGetTextPosition(ctx);
    showGlyphsAt(ctx, at.x, at.y, hostGlyphs.data(), count);
}

// --- transparency layers, masks, shadings, transformed paths ---------------------------------------

B32_THUNK(_CGContextBeginTransparencyLayer) {
    auto ctx = ref<CGContextRef>(c);
    CGContextBeginTransparencyLayer(ctx, ref<CFDictionaryRef>(c));
}
// void CGContextBeginTransparencyLayerWithRect(CGContextRef, CGRect, CFDictionaryRef auxiliaryInfo)
B32_THUNK(_CGContextBeginTransparencyLayerWithRect) {
    auto ctx = ref<CGContextRef>(c);
    CGRect r = rect(c);
    CGContextBeginTransparencyLayerWithRect(ctx, r, ref<CFDictionaryRef>(c));
}
B32_THUNK(_CGContextEndTransparencyLayer) { CGContextEndTransparencyLayer(ref<CGContextRef>(c)); }
// void CGContextClipToMask(CGContextRef, CGRect, CGImageRef mask)
B32_THUNK(_CGContextClipToMask) {
    auto ctx = ref<CGContextRef>(c);
    CGRect r = rect(c);
    CGContextClipToMask(ctx, r, ref<CGImageRef>(c));
}
B32_THUNK(_CGContextDrawShading) {
    auto ctx = ref<CGContextRef>(c);
    CGContextDrawShading(ctx, ref<CGShadingRef>(c));
}
B32_THUNK(_CGContextSetShouldSmoothFonts) {
    auto ctx = ref<CGContextRef>(c);
    CGContextSetShouldSmoothFonts(ctx, c.args.u32() & 0xff);
}
// double Fix2X(Fixed), Fixed X2Fix(double), Fixed Long2Fix(long), long Fix2Long(Fixed): the Toolbox's fixed point.
B32_THUNK(_Fix2X) { c.retF64(int32_t(c.args.u32()) / 65536.0); }
B32_THUNK(_X2Fix) { c.ret(uint32_t(int32_t(std::lround(std::clamp(c.args.f64(), -32768.0, 32767.99998) * 65536)))); }
B32_THUNK(_Long2Fix) {
    int32_t v = c.args.i32();
    c.ret(uint32_t(v > 32767 ? 0x7fffffff : v < -32768 ? int32_t(0x80000000) : v * 65536));
}
B32_THUNK(_Fix2Long) { c.ret(uint32_t((int32_t(c.args.u32()) + 0x8000) >> 16)); }
// short FixRound(Fixed): to the nearest integer, halves up, as Fix2Long rounds.
B32_THUNK(_FixRound) { c.ret(uint32_t(int16_t((int32_t(c.args.u32()) + 0x8000) >> 16))); }
B32_THUNK(_CGShadingRelease) { CGShadingRelease(ref<CGShadingRef>(c)); }
// CGFunctionRef CGFunctionCreate(void *info, size_t domainDimension, const CGFloat *domain, size_t rangeDimension,
// const CGFloat *range, const CGFunctionCallbacks *callbacks): a host CGFunction whose evaluate calls the guest's
// evaluate(info, const CGFloat *in, CGFloat *out) with the values in guest memory (CGFloat is a float here).
// CoreGraphics evaluates while it draws, which happens inside a guest call on the same thread (Otis's gradients).
namespace {
struct GuestFunction {
    Runtime *rt;
    GuestAddr info, evaluate, releaseInfo, scratch;
    size_t in, out;
};
void evaluateGuest(void *info, const CGFloat *in, CGFloat *out) {
    auto *f = static_cast<GuestFunction *>(info);
    Cpu *cpu = Runtime::currentCpu();
    if (!cpu || !f->evaluate) {
        for (size_t i = 0; i < f->out; i++) out[i] = 0;
        return;
    }
    for (size_t i = 0; i < f->in; i++) f->rt->mem().write<float>(f->scratch + uint32_t(i) * 4, float(in[i]));
    GuestAddr outAddr = f->scratch + uint32_t(f->in) * 4;
    cpu->call(f->evaluate, {f->info, f->scratch, outAddr});
    for (size_t i = 0; i < f->out; i++) out[i] = CGFloat(f->rt->mem().read<float>(outAddr + uint32_t(i) * 4));
}
void releaseGuest(void *info) {
    auto *f = static_cast<GuestFunction *>(info);
    if (Cpu *cpu = Runtime::currentCpu(); cpu && f->releaseInfo) cpu->call(f->releaseInfo, {f->info});
    f->rt->heap().free(f->scratch);
    delete f;
}
std::vector<CGFloat> floats(Call &c, GuestAddr at, size_t count) {
    std::vector<CGFloat> values;
    for (size_t i = 0; at && i < count; i++) values.push_back(CGFloat(c.mem.read<float>(at + uint32_t(i) * 4)));
    return values;
}
}  // namespace
B32_THUNK(_CGFunctionCreate) {
    GuestAddr info = c.args.ptr();
    size_t domainDimension = c.args.u32();
    GuestAddr domain = c.args.ptr();
    size_t rangeDimension = c.args.u32();
    GuestAddr range = c.args.ptr(), callbacks = c.args.ptr();
    auto *f = new GuestFunction{&c.rt, info, 0, 0, 0, domainDimension, rangeDimension};
    if (callbacks) {
        f->evaluate = c.mem.read<uint32_t>(callbacks + 4);
        f->releaseInfo = c.mem.read<uint32_t>(callbacks + 8);
    }
    f->scratch = c.rt.heap().alloc(uint32_t(domainDimension + rangeDimension) * 4 + 4);
    std::vector<CGFloat> d = floats(c, domain, domainDimension * 2), r = floats(c, range, rangeDimension * 2);
    static const CGFunctionCallbacks hostCallbacks = {0, evaluateGuest, releaseGuest};
    CGFunctionRef fn = CGFunctionCreate(f, domainDimension, domain ? d.data() : nullptr, rangeDimension,
                                        range ? r.data() : nullptr, &hostCallbacks);
    c.ret(c.rt.bridge().toGuest((id)fn));
}
B32_THUNK(_CGFunctionRelease) { CGFunctionRelease(ref<CGFunctionRef>(c)); }
B32_THUNK(_CGFunctionRetain) {
    GuestAddr guest = c.args.ptr();
    CGFunctionRetain((CGFunctionRef)c.rt.bridge().toHost(guest));
    c.ret(guest);
}
// CGShadingRef CGShadingCreateAxial(space, CGPoint start, CGPoint end, CGFunctionRef, bool extendStart, bool extendEnd)
B32_THUNK(_CGShadingCreateAxial) {
    auto space = ref<CGColorSpaceRef>(c);
    CGFloat x0 = cgs(c), y0 = cgs(c), x1 = cgs(c), y1 = cgs(c);
    auto fn = ref<CGFunctionRef>(c);
    bool extendStart = c.args.u32() & 0xff, extendEnd = c.args.u32() & 0xff;
    c.ret(c.rt.bridge().toGuest((id)CGShadingCreateAxial(space, CGPointMake(x0, y0), CGPointMake(x1, y1), fn, extendStart, extendEnd)));
}
// CGShadingRef CGShadingCreateRadial(space, CGPoint start, CGFloat startRadius, CGPoint end, CGFloat endRadius,
// CGFunctionRef, bool extendStart, bool extendEnd)
B32_THUNK(_CGShadingCreateRadial) {
    auto space = ref<CGColorSpaceRef>(c);
    CGFloat x0 = cgs(c), y0 = cgs(c), r0 = cgf(c), x1 = cgs(c), y1 = cgs(c), r1 = cgf(c);
    auto fn = ref<CGFunctionRef>(c);
    bool extendStart = c.args.u32() & 0xff, extendEnd = c.args.u32() & 0xff;
    c.ret(c.rt.bridge().toGuest((id)CGShadingCreateRadial(space, CGPointMake(x0, y0), r0, CGPointMake(x1, y1), r1, fn, extendStart, extendEnd)));
}
// CGPathRef CGPathCreateCopyByTransformingPath(CGPathRef, const CGAffineTransform *)
B32_THUNK(_CGPathCreateCopyByTransformingPath) {
    auto path = ref<CGPathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    c.ret(c.rt.bridge().toGuest((id)CGPathCreateCopyByTransformingPath(path, has ? &t : nullptr)));
}

// --- vImage (Accelerate) ---------------------------------------------------------------------

namespace {
// vImage_Buffer { void *data; vImagePixelCount height, width; size_t rowBytes }:
// four words in the guest.
vImage_Buffer imageBuffer(Call &c, GuestAddr p) {
    if (!p) return {};
    GuestAddr data = c.mem.read<uint32_t>(p);
    return {data ? c.mem.ptr<void>(data) : nullptr, c.mem.read<uint32_t>(p + 4), c.mem.read<uint32_t>(p + 8),
            c.mem.read<uint32_t>(p + 12)};
}
}  // namespace

// vImage_Error vImageBoxConvolve_ARGB8888(const vImage_Buffer *src, const vImage_Buffer *dest,
//     void *tempBuffer, vImagePixelCount srcOffsetToROI_X, vImagePixelCount srcOffsetToROI_Y,
//     uint32_t kernel_height, uint32_t kernel_width, const Pixel_8888 backgroundColor, vImage_Flags)
// With kvImageGetTempBufferSize the result is a size rather than an error.
B32_THUNK(_vImageBoxConvolve_ARGB8888) {
    vImage_Buffer src = imageBuffer(c, c.args.ptr()), dest = imageBuffer(c, c.args.ptr());
    GuestAddr temp = c.args.ptr();
    vImagePixelCount x = c.args.u32(), y = c.args.u32();
    uint32_t kernelHeight = c.args.u32(), kernelWidth = c.args.u32();
    GuestAddr background = c.args.ptr();
    vImage_Flags flags = c.args.u32();
    vImage_Error result = vImageBoxConvolve_ARGB8888(&src, &dest, temp ? c.mem.ptr<void>(temp) : nullptr, x, y,
                                                     kernelHeight, kernelWidth,
                                                     background ? c.mem.ptr<uint8_t>(background) : nullptr, flags);
    c.ret(uint32_t(int32_t(result)));
}

// The rest of vImage that the NCH programs (Switch, VideoPad) call: (src, dest, flags) with the scalars of each between. The calls' temporary
// buffers are made by vImage itself here.
B32_THUNK(_vImageScale_ARGB8888) {
    vImage_Buffer src = imageBuffer(c, c.args.ptr()), dest = imageBuffer(c, c.args.ptr());
    c.args.ptr();
    const vImage_Flags flags = c.args.u32();
    c.ret(flags & kvImageGetTempBufferSize ? 16u : uint32_t(int32_t(vImageScale_ARGB8888(&src, &dest, nullptr, flags))));
}
B32_THUNK(_vImageHorizontalReflect_ARGB8888) {
    vImage_Buffer src = imageBuffer(c, c.args.ptr()), dest = imageBuffer(c, c.args.ptr());
    c.ret(uint32_t(int32_t(vImageHorizontalReflect_ARGB8888(&src, &dest, c.args.u32()))));
}
B32_THUNK(_vImageVerticalReflect_ARGB8888) {
    vImage_Buffer src = imageBuffer(c, c.args.ptr()), dest = imageBuffer(c, c.args.ptr());
    c.ret(uint32_t(int32_t(vImageVerticalReflect_ARGB8888(&src, &dest, c.args.u32()))));
}
B32_THUNK(_vImageRotate90_ARGB8888) {
    vImage_Buffer src = imageBuffer(c, c.args.ptr()), dest = imageBuffer(c, c.args.ptr());
    const uint8_t turns = uint8_t(c.args.u32());
    const GuestAddr background = c.args.ptr();
    const Pixel_8888 none = {0, 0, 0, 0};
    c.ret(uint32_t(int32_t(vImageRotate90_ARGB8888(&src, &dest, turns, background ? c.mem.ptr<uint8_t>(background) : none, c.args.u32()))));
}
B32_THUNK(_vImageRotate_ARGB8888) {
    vImage_Buffer src = imageBuffer(c, c.args.ptr()), dest = imageBuffer(c, c.args.ptr());
    c.args.ptr();
    const float angle = c.args.f32();
    const GuestAddr background = c.args.ptr();
    const vImage_Flags flags = c.args.u32();
    const Pixel_8888 none = {0, 0, 0, 0};
    c.ret(flags & kvImageGetTempBufferSize
              ? 16u
              : uint32_t(int32_t(vImageRotate_ARGB8888(&src, &dest, nullptr, angle, background ? c.mem.ptr<uint8_t>(background) : none, flags))));
}
B32_THUNK(_vImageConvert_RGB888toARGB8888) {
    vImage_Buffer rgb = imageBuffer(c, c.args.ptr());
    const GuestAddr alphaAt = c.args.ptr();
    vImage_Buffer alpha = imageBuffer(c, alphaAt);
    const Pixel_8 value = Pixel_8(c.args.u32());
    vImage_Buffer dest = imageBuffer(c, c.args.ptr());
    const bool premultiply = (c.args.u32() & 0xFF) != 0;
    c.ret(uint32_t(int32_t(vImageConvert_RGB888toARGB8888(&rgb, alphaAt ? &alpha : nullptr, value, &dest, premultiply, c.args.u32()))));
}
B32_THUNK(_vImageOverwriteChannelsWithScalar_ARGB8888) {
    const Pixel_8 value = Pixel_8(c.args.u32());
    vImage_Buffer src = imageBuffer(c, c.args.ptr()), dest = imageBuffer(c, c.args.ptr());
    const uint8_t channels = uint8_t(c.args.u32());
    c.ret(uint32_t(int32_t(vImageOverwriteChannelsWithScalar_ARGB8888(value, &src, &dest, channels, c.args.u32()))));
}

// --- more colors, rects, paths and images ----------------------------------------------------

B32_THUNK(_CGColorGetAlpha) { c.retF32(float(CGColorGetAlpha(ref<CGColorRef>(c)))); }
B32_THUNK(_CGRectIsInfinite) { c.ret(CGRectIsInfinite(rect(c))); }

// CGPathRef CGPathCreateWithRect(CGRect, const CGAffineTransform *)
B32_THUNK(_CGPathCreateWithRect) {
    CGRect r = rect(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    c.ret(c.rt.bridge().toGuest((id)CGPathCreateWithRect(r, has ? &t : nullptr)));
}
// void CGPathAddRoundedRect(CGMutablePathRef, const CGAffineTransform *, CGRect,
//     CGFloat cornerWidth, CGFloat cornerHeight)
B32_THUNK(_CGPathAddRoundedRect) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGRect r = rect(c);
    CGFloat w = cgf(c);
    CGPathAddRoundedRect(path, has ? &t : nullptr, r, w, cgf(c));
}
// void CGPathAddArcToPoint(CGMutablePathRef, const CGAffineTransform *, CGFloat x1, CGFloat y1,
//     CGFloat x2, CGFloat y2, CGFloat radius)
B32_THUNK(_CGPathAddArcToPoint) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGFloat x1 = cgf(c), y1 = cgf(c), x2 = cgf(c), y2 = cgf(c);
    CGPathAddArcToPoint(path, has ? &t : nullptr, x1, y1, x2, y2, cgf(c));
}

// CGContextRef CGBitmapContextCreateWithData(void *data, size_t width, size_t height,
//     size_t bitsPerComponent, size_t bytesPerRow, CGColorSpaceRef, uint32_t bitmapInfo,
//     CGBitmapContextReleaseDataCallback, void *releaseInfo): like CGBitmapContextCreate.
// The release callback is guest code, run when the context goes.
namespace {
struct ReleaseData {
    GuestAddr callback, info;
};
void releaseBitmapData(void *p, void *data) {
    auto *r = static_cast<ReleaseData *>(p);
    Runtime &rt = objc::Bridge::shared()->runtime();
    if (r->callback) Runtime::threadCpu().call(r->callback, {r->info, rt.mem().guestAddrOf(data)});
    delete r;
}
}  // namespace
B32_THUNK(_CGBitmapContextCreateWithData) {
    GuestAddr data = c.args.ptr();
    size_t width = c.args.u32(), height = c.args.u32(), bpc = c.args.u32(), bytesPerRow = c.args.u32();
    auto space = ref<CGColorSpaceRef>(c);
    uint32_t info = c.args.u32();
    GuestAddr callback = c.args.ptr(), releaseInfo = c.args.ptr();
    if (!bytesPerRow) {
        size_t components = space ? CGColorSpaceGetNumberOfComponents(space) + ((info & kCGBitmapAlphaInfoMask) ? 1 : 0) : 1;
        bytesPerRow = (width * components * bpc / 8 + 15) & ~size_t(15);
    }
    // Without a buffer of its own the context would draw into host memory the guest can't see.
    bool ours = !data;
    if (ours) data = c.heap.calloc(1, uint32_t(bytesPerRow * height));
    CGContextRef ctx = CGBitmapContextCreateWithData(c.mem.ptr<void>(data), width, height, bpc, bytesPerRow, space, info,
                                                     callback && !ours ? releaseBitmapData : nullptr,
                                                     callback && !ours ? new ReleaseData{callback, releaseInfo} : nullptr);
    c.ret(c.rt.bridge().toGuest((id)ctx));
}

// CGImageRef CGImageCreate(size_t width, size_t height, size_t bitsPerComponent, size_t bitsPerPixel,
//     size_t bytesPerRow, CGColorSpaceRef, CGBitmapInfo, CGDataProviderRef, const CGFloat *decode,
//     bool shouldInterpolate, CGColorRenderingIntent)
B32_THUNK(_CGImageCreate) {
    size_t width = c.args.u32(), height = c.args.u32(), bpc = c.args.u32(), bpp = c.args.u32(), bpr = c.args.u32();
    auto space = ref<CGColorSpaceRef>(c);
    CGBitmapInfo info = c.args.u32();
    auto provider = ref<CGDataProviderRef>(c);
    GuestAddr decodeIn = c.args.ptr();
    bool interpolate = c.args.u32() & 0xff;
    auto intent = CGColorRenderingIntent(c.args.i32());
    std::vector<CGFloat> decode;
    if (decodeIn) {
        size_t n = 2 * (space ? CGColorSpaceGetNumberOfComponents(space) : 1);
        for (size_t i = 0; i < n; i++) decode.push_back(c.mem.read<float>(decodeIn + uint32_t(i) * 4));
    }
    c.ret(c.rt.bridge().toGuest((id)CGImageCreate(width, height, bpc, bpp, bpr, space, info, provider,
                                                  decodeIn ? decode.data() : nullptr, interpolate, intent)));
}

// CGImageRef CGImageMaskCreate(size_t width, size_t height, size_t bitsPerComponent, size_t bitsPerPixel,
//     size_t bytesPerRow, CGDataProviderRef, const CGFloat *decode, bool shouldInterpolate)
B32_THUNK(_CGImageMaskCreate) {
    size_t width = c.args.u32(), height = c.args.u32(), bpc = c.args.u32(), bpp = c.args.u32(), bpr = c.args.u32();
    auto provider = ref<CGDataProviderRef>(c);
    GuestAddr decodeIn = c.args.ptr();
    bool interpolate = c.args.u32() & 0xff;
    CGFloat decode[2] = {};
    if (decodeIn) decode[0] = c.mem.read<float>(decodeIn), decode[1] = c.mem.read<float>(decodeIn + 4);
    c.ret(c.rt.bridge().toGuest((id)CGImageMaskCreate(width, height, bpc, bpp, bpr, provider,
                                                      decodeIn ? decode : nullptr, interpolate)));
}

// CGAffineTransform CATransform3DGetAffineTransform(CATransform3D): sixteen floats in, six out through r0.
B32_THUNK(_CATransform3DGetAffineTransform) {
    StructResult out(c, 24);
    float m[16];
    for (float &v : m) v = c.args.f32();
    // m11 m12 . . / m21 m22 . . / . . . . / m41 m42 . .
    writeTransform(c, out, CGAffineTransformMake(m[0], m[1], m[4], m[5], m[12], m[13]));
}

// --- Core Foundation odds and ends ---------------------------------------------------------------

// void *CFAllocatorAllocate(CFAllocatorRef, CFIndex size, CFOptionFlags): guest heap memory
// (CFAllocatorDeallocate frees it the same way).
B32_THUNK(_CFAllocatorAllocate) {
    c.args.u32();
    c.ret(c.heap.alloc(std::max<uint32_t>(c.args.u32(), 1)));
}
// void *CFAllocatorReallocate(CFAllocatorRef, void *ptr, CFIndex newsize, CFOptionFlags): guest heap memory as
// CFAllocatorAllocate's; a null ptr allocates, a size of 0 frees (CFAllocator.h). LÖVE 0.7's PhysFS asks it.
B32_THUNK(_CFAllocatorReallocate) {
    c.args.u32();
    GuestAddr p = c.args.ptr();
    int32_t size = c.args.i32();
    if (size <= 0) {
        if (p) c.heap.free(p);
        return c.ret(0);
    }
    if (!p) return c.ret(c.heap.alloc(uint32_t(size)));
    uint32_t old = c.heap.sizeOf(p);
    GuestAddr q = c.heap.alloc(uint32_t(size));
    if (q) {
        c.mem.copyIn(q, c.mem.ptr<char>(p), std::min<uint32_t>(old, uint32_t(size)));
        c.heap.free(p);
    }
    c.ret(q);
}
B32_THUNK(_CFAllocatorDeallocate) {
    c.args.u32();
    if (GuestAddr p = c.args.ptr()) c.heap.free(p);
}
// CFTypeRef CFMakeCollectable(CFTypeRef): no garbage collection, so the object itself.
B32_THUNK(_CFMakeCollectable) { c.ret(c.args.ptr()); }
// CFMutableSetRef CFSetCreateMutable(CFAllocatorRef, CFIndex capacity, const CFSetCallBacks *):
// the guest's callbacks are its copy of kCFTypeSetCallBacks (or NULL for raw pointers, unsupported).
B32_THUNK(_CFSetCreateMutable) {
    c.args.u32();
    CFIndex capacity = c.args.i32();
    if (!c.args.ptr()) log("CFSetCreateMutable without callbacks: using CFType callbacks anyway");
    c.ret(c.rt.bridge().toGuest((id)CFSetCreateMutable(nullptr, capacity, &kCFTypeSetCallBacks)));
}
// void CFStreamCreatePairWithSocketToHost(CFAllocatorRef, CFStringRef host, UInt32 port,
//     CFReadStreamRef *, CFWriteStreamRef *)
B32_THUNK(_CFStreamCreatePairWithSocketToHost) {
    c.args.u32();
    auto host = ref<CFStringRef>(c);
    UInt32 port = c.args.u32();
    GuestAddr readOut = c.args.ptr(), writeOut = c.args.ptr();
    CFReadStreamRef read = nullptr;
    CFWriteStreamRef write = nullptr;
    CFStreamCreatePairWithSocketToHost(nullptr, host, port, readOut ? &read : nullptr, writeOut ? &write : nullptr);
    if (readOut) c.mem.write<uint32_t>(readOut, read ? c.rt.bridge().toGuest((id)read) : 0);
    if (writeOut) c.mem.write<uint32_t>(writeOut, write ? c.rt.bridge().toGuest((id)write) : 0);
}

// --- more context and path geometry --------------------------------------------------------

namespace {
void writeRectTo(Call &c, GuestAddr out, CGRect r) {
    const float f[4] = {float(r.origin.x), float(r.origin.y), float(r.size.width), float(r.size.height)};
    c.mem.writeArray<float>(out, f, 4);
}
}  // namespace

// CGAffineTransform CGContextGetCTM(CGContextRef) and the bounding boxes: through r0. The transform is given from the context's base, as a window's context had it,
// whose base was the window from its bottom left. A view's context has a base that is flipped now, and a flipped view's own transform there is the identity.
// Qt 4 makes a brush's pattern matrix from it, and patterns are placed by the base, so DAZ Studio's opening picture was upside down.
extern "C" CGAffineTransform CGContextGetBaseCTM(CGContextRef);
B32_THUNK(_CGContextGetCTM) {
    StructResult out(c, 24);
    auto ctx = ref<CGContextRef>(c);
    CGAffineTransform current = CGContextGetCTM(ctx);
    if (ctx)
        if (const CGAffineTransform base = CGContextGetBaseCTM(ctx); base.a * base.d - base.b * base.c != 0 && !CGAffineTransformIsIdentity(base))
            current = CGAffineTransformConcat(current, CGAffineTransformInvert(base));
    writeTransform(c, out, current);
}
// CGAffineTransform CGContextGetTextMatrix(CGContextRef), returned through the hidden pointer as GetCTM (Scrabble3D,
// Algodoo)
B32_THUNK(_CGContextGetTextMatrix) {
    StructResult out(c, 24);
    writeTransform(c, out, CGContextGetTextMatrix(ref<CGContextRef>(c)));
}
// void CGPathApply(CGPathRef, void *info, CGPathApplierFunction): the guest's function for each element, given a
// CGPathElement (type, then a pointer to its points as float pairs) in guest memory.
B32_THUNK(_CGPathApply) {
    auto path = ref<CGPathRef>(c);
    struct Apply {
        Runtime *rt;
        GuestAddr info, function, element;
    } apply{&c.rt, c.args.ptr(), c.args.ptr(), 0};
    if (!path || !apply.function) return;
    apply.element = c.heap.calloc(1, 8 + 3 * 8);
    CGPathApply(path, &apply, [](void *data, const CGPathElement *element) {
        auto *a = static_cast<Apply *>(data);
        int count = element->type == kCGPathElementAddCurveToPoint ? 3 : element->type == kCGPathElementAddQuadCurveToPoint ? 2
                    : element->type == kCGPathElementCloseSubpath ? 0 : 1;
        GuestAddr points = a->element + 8;
        a->rt->mem().write<int32_t>(a->element, int32_t(element->type));
        a->rt->mem().write<uint32_t>(a->element + 4, points);
        for (int i = 0; i < count; i++) {
            a->rt->mem().write<float>(points + uint32_t(i) * 8, float(element->points[i].x));
            a->rt->mem().write<float>(points + uint32_t(i) * 8 + 4, float(element->points[i].y));
        }
        Runtime::threadCpu().call(a->function, {a->info, a->element});
    });
    c.heap.free(apply.element);
}
B32_THUNK(_CGContextGetClipBoundingBox) {
    StructResult out(c, 16);
    writeRectTo(c, out, CGContextGetClipBoundingBox(ref<CGContextRef>(c)));
}
B32_THUNK(_CGContextGetPathBoundingBox) {
    StructResult out(c, 16);
    writeRectTo(c, out, CGContextGetPathBoundingBox(ref<CGContextRef>(c)));
}
// CGRect CGPathGetBoundingBox(CGPathRef), CGPathGetPathBoundingBox(CGPathRef) and
// CGPDFPageGetBoxRect(CGPDFPageRef, CGPDFBox): through r0.
B32_THUNK(_CGPathGetBoundingBox) {
    StructResult out(c, 16);
    writeRectTo(c, out, CGPathGetBoundingBox(ref<CGPathRef>(c)));
}
// bool CGPathIsRect(CGPathRef, CGRect *rect): the rectangle is written only when the path is one (Found).
B32_THUNK(_CGPathIsRect) {
    CGPathRef path = ref<CGPathRef>(c);
    GuestAddr out = c.args.ptr();
    CGRect rect;
    const bool is = path && CGPathIsRect(path, &rect);
    if (is && out) writeRectTo(c, out, rect);
    c.ret(is);
}
B32_THUNK(_CGPathGetPathBoundingBox) {
    StructResult out(c, 16);
    writeRectTo(c, out, CGPathGetPathBoundingBox(ref<CGPathRef>(c)));
}
// CGAffineTransform CGPDFPageGetDrawingTransform(CGPDFPageRef, CGPDFBox, CGRect, int rotate, bool preserveAspectRatio)
B32_THUNK(_CGPDFPageGetDrawingTransform) {
    StructResult out(c, 24);
    auto page = ref<CGPDFPageRef>(c);
    const auto box = CGPDFBox(c.args.i32());
    const CGRect into = rect(c);
    const int rotate = c.args.i32();
    const bool keep = c.args.u32() & 0xff;
    writeTransform(c, out, page ? CGPDFPageGetDrawingTransform(page, box, into, rotate, keep) : CGAffineTransformIdentity);
}
B32_THUNK(_CGPDFPageGetBoxRect) {
    StructResult out(c, 16);
    auto page = ref<CGPDFPageRef>(c);
    writeRectTo(c, out, CGPDFPageGetBoxRect(page, CGPDFBox(c.args.i32())));
}
B32_THUNK(_CGContextSetMiterLimit) {
    auto ctx = ref<CGContextRef>(c);
    CGContextSetMiterLimit(ctx, cgf(c));
}
// void CGContextSetLineDash(CGContextRef, CGFloat phase, const CGFloat lengths[], size_t count)
B32_THUNK(_CGContextSetLineDash) {
    auto ctx = ref<CGContextRef>(c);
    CGFloat phase = cgf(c);
    GuestAddr lengths = c.args.ptr();
    size_t count = c.args.u32();
    std::vector<CGFloat> values(count);
    for (size_t i = 0; i < count; i++) values[i] = c.mem.read<float>(lengths + uint32_t(i) * 4);
    CGContextSetLineDash(ctx, phase, lengths ? values.data() : nullptr, count);
}
// void CGPathAddArc(CGMutablePathRef, const CGAffineTransform *, CGFloat x, CGFloat y, CGFloat radius,
//     CGFloat startAngle, CGFloat endAngle, bool clockwise)
B32_THUNK(_CGPathAddArc) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGFloat x = cgf(c), y = cgf(c), radius = cgf(c), start = cgf(c), end = cgf(c);
    CGPathAddArc(path, has ? &t : nullptr, x, y, radius, start, end, c.args.u32() & 0xff);
}
// void CGPathAddCurveToPoint(CGMutablePathRef, const CGAffineTransform *, cp1x, cp1y, cp2x, cp2y, x, y)
B32_THUNK(_CGPathAddCurveToPoint) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGFloat a = cgf(c), b = cgf(c), d = cgf(c), e = cgf(c), x = cgf(c);
    CGPathAddCurveToPoint(path, has ? &t : nullptr, a, b, d, e, x, cgf(c));
}
// void CGPathAddQuadCurveToPoint(CGMutablePathRef, const CGAffineTransform *, cpx, cpy, x, y)
B32_THUNK(_CGPathAddQuadCurveToPoint) {
    auto path = ref<CGMutablePathRef>(c);
    CGAffineTransform t;
    bool has = optionalTransform(c, c.args.ptr(), t);
    CGFloat a = cgf(c), b = cgf(c), x = cgf(c);
    CGPathAddQuadCurveToPoint(path, has ? &t : nullptr, a, b, x, cgf(c));
}
// CGPoint CGPathGetCurrentPoint(CGPathRef): through r0.
B32_THUNK(_CGPathGetCurrentPoint) {
    StructResult out(c, 8);
    CGPoint at = CGPathGetCurrentPoint(ref<CGPathRef>(c));
    c.mem.write<float>(out, float(at.x));
    c.mem.write<float>(out + 4, float(at.y));
}

// --- more Core Foundation strings and property lists -------------------------------------------

// CFStringRef CFStringCreateWithCharactersNoCopy(CFAllocatorRef, const UniChar *, CFIndex, CFAllocatorRef):
// copied, since the guest's deallocator can't be honored.
B32_THUNK(_CFStringCreateWithCharactersNoCopy) {
    c.args.u32();
    GuestAddr chars = c.args.ptr();
    CFIndex length = c.args.i32();
    std::vector<UniChar> hostChars = c.mem.readArray<UniChar>(chars, size_t(std::max<CFIndex>(length, 0)));
    c.ret(c.rt.bridge().toGuest((id)CFStringCreateWithCharacters(nullptr, hostChars.data(), length)));
}
// Boolean CFStringFindCharacterFromSet(CFStringRef, CFCharacterSetRef, CFRange, CFStringCompareFlags, CFRange *)
B32_THUNK(_CFStringFindCharacterFromSet) {
    auto string = ref<CFStringRef>(c);
    auto set = ref<CFCharacterSetRef>(c);
    CFIndex location = c.args.i32(), length = c.args.i32();
    CFStringCompareFlags flags = c.args.u32();
    GuestAddr out = c.args.ptr();
    CFRange found;
    Boolean ok = CFStringFindCharacterFromSet(string, set, CFRangeMake(location, length), flags, &found);
    if (ok && out) {
        c.mem.write<int32_t>(out, int32_t(found.location));
        c.mem.write<int32_t>(out + 4, int32_t(found.length));
    }
    c.ret(ok);
}
// CFRange CFStringGetRangeOfComposedCharactersAtIndex(CFStringRef, CFIndex): through r0.
B32_THUNK(_CFStringGetRangeOfComposedCharactersAtIndex) {
    StructResult out(c, 8);
    auto string = ref<CFStringRef>(c);
    CFRange r = CFStringGetRangeOfComposedCharactersAtIndex(string, c.args.i32());
    c.mem.write<int32_t>(out, int32_t(r.location));
    c.mem.write<int32_t>(out + 4, int32_t(r.length));
}
// CFRange CFStringTokenizerGetCurrentTokenRange(CFStringTokenizerRef): the same way (Hero Academy's tutorial,
// 10 December 2026).
B32_THUNK(_CFStringTokenizerGetCurrentTokenRange) {
    StructResult out(c, 8);
    auto tokenizer = ref<CFStringTokenizerRef>(c);
    CFRange r = CFStringTokenizerGetCurrentTokenRange(tokenizer);
    c.mem.write<int32_t>(out, int32_t(r.location));
    c.mem.write<int32_t>(out + 4, int32_t(r.length));
}
// CFPropertyListRef CFPropertyListCreateWithData(CFAllocatorRef, CFDataRef, CFOptionFlags,
//     CFPropertyListFormat *, CFErrorRef *): the format is a 32-bit CFIndex in the guest.
B32_THUNK(_CFPropertyListCreateWithData) {
    c.args.u32();
    auto data = ref<CFDataRef>(c);
    CFOptionFlags options = c.args.u32();
    GuestAddr formatOut = c.args.ptr(), errorOut = c.args.ptr();
    CFPropertyListFormat format = kCFPropertyListBinaryFormat_v1_0;
    CFErrorRef error = nullptr;
    CFPropertyListRef plist = CFPropertyListCreateWithData(nullptr, data, options, &format, errorOut ? &error : nullptr);
    if (formatOut) c.mem.write<int32_t>(formatOut, int32_t(format));
    if (errorOut) c.mem.write<uint32_t>(errorOut, error ? c.rt.bridge().toGuest((id)error) : 0);
    c.ret(plist ? c.rt.bridge().toGuest((id)plist) : 0);
}

// void CGContextFlush(CGContextRef): the host's, after a hook the Mac shell sets (a window's drawing that SDL 1.2
// flushes, shown on its view: core/appkit/appkit.mm).
namespace b32 {
void (*contextFlushHook)(CGContextRef) = nullptr;
}
B32_THUNK(_CGContextFlush) {
    auto ctx = (CGContextRef)c.rt.bridge().toHost(c.args.ptr());
    if (!ctx) return;
    CGContextFlush(ctx);
    if (b32::appkit::showPortContext(c.rt, ctx, false)) return;
    if (b32::contextFlushHook) b32::contextFlushHook(ctx);
}

// --- PDF -------------------------------------------------------------------------------------------

// void CGContextDrawPDFDocument(CGContextRef, CGRect, CGPDFDocumentRef, int page): the page's media box fitted to the rect.
// CGRect CGPDFDocumentGetMediaBox(CGPDFDocumentRef, int page) and the calls for the other boxes. Pages count from 1.
B32_THUNK(_CGContextDrawPDFDocument) {
    auto ctx = ref<CGContextRef>(c);
    const CGRect to = rect(c);
    auto document = ref<CGPDFDocumentRef>(c);
    CGPDFPageRef page = document ? CGPDFDocumentGetPage(document, c.args.u32()) : nullptr;
    if (!ctx || !page) return;
    const CGRect box = CGPDFPageGetBoxRect(page, kCGPDFMediaBox);
    if (CGRectIsEmpty(box)) return;
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, to.origin.x, to.origin.y);
    CGContextScaleCTM(ctx, to.size.width / box.size.width, to.size.height / box.size.height);
    CGContextTranslateCTM(ctx, -box.origin.x, -box.origin.y);
    CGContextClipToRect(ctx, box);
    CGContextDrawPDFPage(ctx, page);
    CGContextRestoreGState(ctx);
}
namespace {
void pageBox(Call &c, CGPDFBox which) {
    StructResult out(c, 16);
    auto document = ref<CGPDFDocumentRef>(c);
    CGPDFPageRef page = document ? CGPDFDocumentGetPage(document, c.args.u32()) : nullptr;
    retRect(c, out, page ? CGPDFPageGetBoxRect(page, which) : CGRectZero);
}
}  // namespace
B32_THUNK(_CGPDFDocumentGetMediaBox) { pageBox(c, kCGPDFMediaBox); }
B32_THUNK(_CGPDFDocumentGetCropBox) { pageBox(c, kCGPDFCropBox); }
B32_THUNK(_CGPDFDocumentGetBleedBox) { pageBox(c, kCGPDFBleedBox); }
B32_THUNK(_CGPDFDocumentGetTrimBox) { pageBox(c, kCGPDFTrimBox); }
B32_THUNK(_CGPDFDocumentGetArtBox) { pageBox(c, kCGPDFArtBox); }

// The values in a PDF file's dictionaries and arrays. CGPDFInteger (long) and CGPDFReal (CGFloat) are four bytes each in the guest.
// bool CGPDFDictionaryGetInteger(CGPDFDictionaryRef, const char *key, CGPDFInteger *), CGPDFArrayGetInteger(CGPDFArrayRef, size_t index,
// CGPDFInteger *), the same for Number and Name (const char *), bool CGPDFObjectGetValue(CGPDFObjectRef, CGPDFObjectType, void *), and void
// CGPDFDictionaryApplyFunction(CGPDFDictionaryRef, void (*)(const char *key, CGPDFObjectRef, void *info), void *info).
namespace {
CGPDFObjectRef pdfEntry(Call &c, bool dictionary) {
    void *from = hostPointer(c.args.u32());
    const uint32_t key = c.args.u32();
    CGPDFObjectRef object = nullptr;
    if (!from || (dictionary && !key)) return nullptr;
    const bool found = dictionary ? CGPDFDictionaryGetObject(CGPDFDictionaryRef(from), c.mem.ptr<char>(key), &object)
                                  : CGPDFArrayGetObject(CGPDFArrayRef(from), key, &object);
    return found ? object : nullptr;
}
bool pdfValue(Call &c, CGPDFObjectRef object, CGPDFObjectType type, GuestAddr out) {
    if (!object) return false;
    if (type == kCGPDFObjectTypeNull) return CGPDFObjectGetValue(object, type, nullptr);
    if (type == kCGPDFObjectTypeBoolean) {
        CGPDFBoolean value = 0;
        if (!CGPDFObjectGetValue(object, type, &value)) return false;
        if (out) c.mem.write<uint8_t>(out, value);
    } else if (type == kCGPDFObjectTypeInteger) {
        CGPDFInteger value = 0;
        if (!CGPDFObjectGetValue(object, type, &value)) return false;
        if (out) c.mem.write<int32_t>(out, int32_t(value));
    } else if (type == kCGPDFObjectTypeReal) {
        CGPDFReal value = 0;
        if (!CGPDFObjectGetValue(object, type, &value)) return false;
        if (out) c.mem.write<float>(out, float(value));
    } else if (type == kCGPDFObjectTypeName) {
        const char *value = nullptr;
        if (!CGPDFObjectGetValue(object, type, &value)) return false;
        if (out) c.mem.write<uint32_t>(out, value ? c.rt.internString(value) : 0);
    } else {
        void *value = nullptr;
        if (!CGPDFObjectGetValue(object, type, &value)) return false;
        if (out) c.mem.write<uint32_t>(out, hostHandle(value));
    }
    return true;
}
void pdfEntryValue(Call &c, bool dictionary, CGPDFObjectType type) {
    CGPDFObjectRef object = pdfEntry(c, dictionary);
    c.ret(pdfValue(c, object, type, c.args.ptr()) ? 1u : 0u);
}
}  // namespace
B32_THUNK(_CGPDFDictionaryGetInteger) { pdfEntryValue(c, true, kCGPDFObjectTypeInteger); }
B32_THUNK(_CGPDFDictionaryGetNumber) { pdfEntryValue(c, true, kCGPDFObjectTypeReal); }
B32_THUNK(_CGPDFDictionaryGetName) { pdfEntryValue(c, true, kCGPDFObjectTypeName); }
B32_THUNK(_CGPDFArrayGetInteger) { pdfEntryValue(c, false, kCGPDFObjectTypeInteger); }
B32_THUNK(_CGPDFArrayGetNumber) { pdfEntryValue(c, false, kCGPDFObjectTypeReal); }
B32_THUNK(_CGPDFArrayGetName) { pdfEntryValue(c, false, kCGPDFObjectTypeName); }
B32_THUNK(_CGPDFObjectGetValue) {
    auto object = CGPDFObjectRef(hostPointer(c.args.u32()));
    const auto type = CGPDFObjectType(c.args.u32());
    c.ret(pdfValue(c, object, type, c.args.ptr()) ? 1u : 0u);
}
B32_THUNK(_CGPDFDictionaryApplyFunction) {
    auto dictionary = CGPDFDictionaryRef(hostPointer(c.args.u32()));
    const GuestAddr function = c.args.ptr(), info = c.args.u32();
    if (!dictionary || !function) return;
    std::vector<std::pair<std::string, CGPDFObjectRef>> entries;
    CGPDFDictionaryApplyFunction(dictionary, [](const char *key, CGPDFObjectRef value, void *list) {
        static_cast<decltype(entries) *>(list)->push_back({key, value});
    }, &entries);
    for (auto &[key, value] : entries) c.cpu.call(function, {c.rt.internString(key), hostHandle((void *)value), info});
}
