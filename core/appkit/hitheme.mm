// HITheme's drawing calls, forwarded to the host's HIToolbox, which still draws them (HIThemeDrawButton and the
// others are in the 64-bit Carbon). The guest's draw-info records are read field by field at their i386 offsets
// (the 10.4u SDK's HITheme.h, measured with tools/apple-docs/i386layout.py; 68k alignment, so 2-byte packing) into
// the host's own records, whose layout is the host compiler's. HIRect is four floats in the guest, four doubles here.
// Revolution (HTML Stripper) draws all its controls with these.
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/appkit/QuickDraw.h"
#include "core/thunks/Thunks.h"

#import <Carbon/Carbon.h>

using namespace b32;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

namespace {

CGRect guestRect(Call &c, GuestAddr p) {
    if (!p) return CGRectZero;
    return CGRectMake(c.mem.read<float>(p), c.mem.read<float>(p + 4), c.mem.read<float>(p + 8), c.mem.read<float>(p + 12));
}
void putRect(Call &c, GuestAddr p, CGRect r) {
    if (!p) return;
    c.mem.write<float>(p, float(r.origin.x));
    c.mem.write<float>(p + 4, float(r.origin.y));
    c.mem.write<float>(p + 8, float(r.size.width));
    c.mem.write<float>(p + 12, float(r.size.height));
}
CGContextRef context(Call &c, GuestAddr guest) { return (CGContextRef)c.rt.bridge().toHost(guest); }

// HIThemeTrackDrawInfo, i386: version 0, kind 4 (UInt16), bounds 6, min 22, max 26, value 30, reserved 34,
// attributes 38 (UInt16), enableState 40, filler1 41, trackInfo 42 (scrollbar: viewsize 42, pressState 46;
// slider: thumbDir 42, pressState 43; progress: phase 42). 48 bytes.
HIThemeTrackDrawInfo trackInfo(Call &c, GuestAddr p) {
    HIThemeTrackDrawInfo t{};
    t.version = 0;
    t.kind = c.mem.read<uint16_t>(p + 4);
    t.bounds = guestRect(c, p + 6);
    t.min = c.mem.read<int32_t>(p + 22);
    t.max = c.mem.read<int32_t>(p + 26);
    t.value = c.mem.read<int32_t>(p + 30);
    t.attributes = c.mem.read<uint16_t>(p + 38);
    t.enableState = c.mem.read<uint8_t>(p + 40);
    switch (t.kind) {
    case kThemeSmallScrollBar:
    case kThemeMediumScrollBar:
        t.trackInfo.scrollbar.viewsize = c.mem.read<int32_t>(p + 42);
        t.trackInfo.scrollbar.pressState = c.mem.read<uint8_t>(p + 46);
        break;
    case kThemeMediumProgressBar:
    case kThemeLargeProgressBar:
    case kThemeMediumIndeterminateBar:
    case kThemeLargeIndeterminateBar:
        t.trackInfo.progress.phase = c.mem.read<uint8_t>(p + 42);
        break;
    default:
        t.trackInfo.slider.thumbDir = c.mem.read<uint8_t>(p + 42);
        t.trackInfo.slider.pressState = c.mem.read<uint8_t>(p + 43);
        break;
    }
    return t;
}

}  // namespace

// OSStatus HIThemeDrawTrack(const HIThemeTrackDrawInfo *, const HIRect *ghost, CGContextRef, HIThemeOrientation)
B32_THUNK(_HIThemeDrawTrack) {
    GuestAddr info = c.args.ptr(), ghost = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeTrackDrawInfo t = trackInfo(c, info);
    CGRect g = guestRect(c, ghost);
    c.ret(uint32_t(HIThemeDrawTrack(&t, ghost ? &g : nullptr, ctx, orientation)));
}
// OSStatus HIThemeDrawTrackTickMarks(const HIThemeTrackDrawInfo *, ItemCount, CGContextRef, HIThemeOrientation)
B32_THUNK(_HIThemeDrawTrackTickMarks) {
    GuestAddr info = c.args.ptr();
    ItemCount ticks = c.args.u32();
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeTrackDrawInfo t = trackInfo(c, info);
    c.ret(uint32_t(HIThemeDrawTrackTickMarks(&t, ticks, ctx, orientation)));
}
// OSStatus HIThemeDrawButton(const HIRect *, const HIThemeButtonDrawInfo *, CGContextRef, HIThemeOrientation,
// HIRect *outLabelRect). i386: version 0, state 4, kind 8 (UInt16), value 10, adornment 12, animation 14 (two
// CFAbsoluteTimes, or a frame index UInt32).
B32_THUNK(_HIThemeDrawButton) {
    CGRect bounds = guestRect(c, c.args.ptr());
    GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    GuestAddr label = c.args.ptr();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeButtonDrawInfo b{};
    b.version = c.mem.read<uint32_t>(info) ? 1 : 0;
    b.state = c.mem.read<uint32_t>(info + 4);
    b.kind = c.mem.read<uint16_t>(info + 8);
    b.value = c.mem.read<uint16_t>(info + 10);
    b.adornment = c.mem.read<uint16_t>(info + 12);
    if (b.version == 1) b.animation.frame.index = c.mem.read<uint32_t>(info + 14);
    else b.animation.time.start = b.animation.time.current = 0;
    CGRect out = CGRectZero;
    OSStatus status = HIThemeDrawButton(&bounds, &b, ctx, orientation, label ? &out : nullptr);
    putRect(c, label, out);
    c.ret(uint32_t(status));
}
// OSStatus HIThemeDrawFocusRect(const HIRect *, Boolean hasFocus, CGContextRef, HIThemeOrientation)
B32_THUNK(_HIThemeDrawFocusRect) {
    CGRect bounds = guestRect(c, c.args.ptr());
    Boolean focus = Boolean(c.args.u32() & 0xFF);
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    if (!ctx) return c.ret(uint32_t(-50));
    c.ret(uint32_t(HIThemeDrawFocusRect(&bounds, focus, ctx, orientation)));
}
// OSStatus HIThemeDrawFrame(const HIRect *, const HIThemeFrameDrawInfo *, CGContextRef, HIThemeOrientation).
// i386: version 0, kind 4, state 8, isFocused 12.
B32_THUNK(_HIThemeDrawFrame) {
    CGRect bounds = guestRect(c, c.args.ptr());
    GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeFrameDrawInfo f{};
    f.kind = c.mem.read<uint32_t>(info + 4);
    f.state = c.mem.read<uint32_t>(info + 8);
    f.isFocused = c.mem.read<uint8_t>(info + 12);
    c.ret(uint32_t(HIThemeDrawFrame(&bounds, &f, ctx, orientation)));
}
// OSStatus HIThemeDrawGroupBox(const HIRect *, const HIThemeGroupBoxDrawInfo *, CGContextRef, HIThemeOrientation).
// i386: version 0, state 4, kind 8.
B32_THUNK(_HIThemeDrawGroupBox) {
    CGRect bounds = guestRect(c, c.args.ptr());
    GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeGroupBoxDrawInfo g{};
    g.state = c.mem.read<uint32_t>(info + 4);
    g.kind = c.mem.read<uint32_t>(info + 8);
    c.ret(uint32_t(HIThemeDrawGroupBox(&bounds, &g, ctx, orientation)));
}
// OSStatus HIThemeDrawTab(const HIRect *, const HIThemeTabDrawInfo *, CGContextRef, HIThemeOrientation,
// HIRect *outLabelRect). i386: version 0, style 4 (UInt16), direction 6 (UInt16), size 8, adornment 12; version 1
// adds kind 16 and position 20.
B32_THUNK(_HIThemeDrawTab) {
    CGRect bounds = guestRect(c, c.args.ptr());
    GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    GuestAddr label = c.args.ptr();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeTabDrawInfo t{};
    t.version = 1;
    t.style = c.mem.read<uint16_t>(info + 4);
    t.direction = c.mem.read<uint16_t>(info + 6);
    t.size = c.mem.read<uint32_t>(info + 8);
    t.adornment = c.mem.read<uint32_t>(info + 12);
    if (c.mem.read<uint32_t>(info) >= 1) {
        t.kind = c.mem.read<uint32_t>(info + 16);
        t.position = c.mem.read<uint32_t>(info + 20);
    } else {
        t.kind = kHIThemeTabKindNormal;
        t.position = kHIThemeTabPositionOnly;
    }
    CGRect out = CGRectZero;
    OSStatus status = HIThemeDrawTab(&bounds, &t, ctx, orientation, label ? &out : nullptr);
    putRect(c, label, out);
    c.ret(uint32_t(status));
}
// OSStatus HIThemeDrawTabPane(const HIRect *, const HIThemeTabPaneDrawInfo *, CGContextRef, HIThemeOrientation).
// i386: version 0, state 4, direction 8 (UInt16), size 10; version 1 adds kind 14 and adornment 18.
B32_THUNK(_HIThemeDrawTabPane) {
    CGRect bounds = guestRect(c, c.args.ptr());
    GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeTabPaneDrawInfo t{};
    t.version = 1;
    t.state = c.mem.read<uint32_t>(info + 4);
    t.direction = c.mem.read<uint16_t>(info + 8);
    t.size = c.mem.read<uint32_t>(info + 10);
    if (c.mem.read<uint32_t>(info) >= 1) {
        t.kind = c.mem.read<uint32_t>(info + 14);
        t.adornment = c.mem.read<uint32_t>(info + 18);
    } else {
        t.kind = kHIThemeTabKindNormal;
        t.adornment = kHIThemeTabPaneAdornmentNormal;
    }
    c.ret(uint32_t(HIThemeDrawTabPane(&bounds, &t, ctx, orientation)));
}
// OSStatus HIThemeDrawBackground(const HIRect *, const HIThemeBackgroundDrawInfo *, CGContextRef,
// HIThemeOrientation). i386: version 0, state 4, kind 8.
B32_THUNK(_HIThemeDrawBackground) {
    CGRect bounds = guestRect(c, c.args.ptr());
    GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeBackgroundDrawInfo b{};
    b.state = c.mem.read<uint32_t>(info + 4);
    b.kind = c.mem.read<uint32_t>(info + 8);
    c.ret(uint32_t(HIThemeDrawBackground(&bounds, &b, ctx, orientation)));
}

// OSStatus HIThemeDrawHeader and HIThemeDrawPlacard(const HIRect *, const info *, CGContextRef, HIThemeOrientation): the
// info is { version, state, kind }, a placard's without the kind (DiskTracker).
namespace {
template <typename Info, typename Draw> void drawPlain(Call &c, Draw draw) {
    CGRect bounds = guestRect(c, c.args.ptr());
    GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    Info host{};
    host.state = c.mem.read<uint32_t>(info + 4);
    if constexpr (requires { host.kind; }) host.kind = decltype(host.kind)(c.mem.read<uint32_t>(info + 8));
    c.ret(uint32_t(draw(&bounds, &host, ctx, orientation)));
}
}  // namespace
B32_THUNK(_HIThemeDrawHeader) { drawPlain<HIThemeHeaderDrawInfo>(c, HIThemeDrawHeader); }
B32_THUNK(_HIThemeDrawPlacard) { drawPlain<HIThemePlacardDrawInfo>(c, HIThemeDrawPlacard); }

// OSStatus HIThemeGetButtonContentBounds(const HIRect *, const HIThemeButtonDrawInfo *, HIRect *out) and
// HIThemeGetButtonBackgroundBounds: the host's, from the same draw info as HIThemeDrawButton (Scrabble3D's Qt 4).
namespace {
HIThemeButtonDrawInfo buttonInfo(Call &c, GuestAddr info) {
    HIThemeButtonDrawInfo b{};
    b.version = c.mem.read<uint32_t>(info) ? 1 : 0;
    b.state = c.mem.read<uint32_t>(info + 4);
    b.kind = c.mem.read<uint16_t>(info + 8);
    b.value = c.mem.read<uint16_t>(info + 10);
    b.adornment = c.mem.read<uint16_t>(info + 12);
    if (b.version == 1) b.animation.frame.index = c.mem.read<uint32_t>(info + 14);
    return b;
}
}  // namespace
B32_THUNK(_HIThemeGetButtonContentBounds) {
    CGRect bounds = guestRect(c, c.args.ptr());
    GuestAddr info = c.args.ptr(), out = c.args.ptr();
    if (!info || !out) return c.ret(uint32_t(-50));
    HIThemeButtonDrawInfo b = buttonInfo(c, info);
    CGRect r = CGRectZero;
    OSStatus status = HIThemeGetButtonContentBounds(&bounds, &b, &r);
    putRect(c, out, r);
    c.ret(uint32_t(status));
}
B32_THUNK(_HIThemeGetButtonBackgroundBounds) {
    CGRect bounds = guestRect(c, c.args.ptr());
    GuestAddr info = c.args.ptr(), out = c.args.ptr();
    if (!info || !out) return c.ret(uint32_t(-50));
    HIThemeButtonDrawInfo b = buttonInfo(c, info);
    CGRect r = CGRectZero;
    OSStatus status = HIThemeGetButtonBackgroundBounds(&bounds, &b, &r);
    putRect(c, out, r);
    c.ret(uint32_t(status));
}
// OSStatus HIThemeGetGrowBoxBounds(const HIPoint *origin, const HIThemeGrowBoxDrawInfo *, HIRect *out):
// HIThemeGrowBoxDrawInfo on i386 is version 0, state 4, kind 8, direction 12 (UInt16), size 14; 18 bytes
// (i386layout.py, 10.6 SDK).
B32_THUNK(_HIThemeGetGrowBoxBounds) {
    GuestAddr origin = c.args.ptr(), info = c.args.ptr(), out = c.args.ptr();
    if (!origin || !info || !out) return c.ret(uint32_t(-50));
    CGPoint at = CGPointMake(c.mem.read<float>(origin), c.mem.read<float>(origin + 4));
    HIThemeGrowBoxDrawInfo g{};
    g.state = c.mem.read<uint32_t>(info + 4);
    g.kind = c.mem.read<uint32_t>(info + 8);
    g.direction = c.mem.read<uint16_t>(info + 12);
    g.size = c.mem.read<uint32_t>(info + 14);
    CGRect r = CGRectZero;
    OSStatus status = HIThemeGetGrowBoxBounds(&at, &g, &r);
    putRect(c, out, r);
    c.ret(uint32_t(status));
}
// OSStatus HIThemeDrawMenuBackground(const HIRect *, const HIThemeMenuDrawInfo *, CGContextRef, HIThemeOrientation):
// HIThemeMenuDrawInfo's menuType at 4 (UInt16) on i386.
B32_THUNK(_HIThemeDrawMenuBackground) {
    CGRect bounds = guestRect(c, c.args.ptr());
    GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeMenuDrawInfo m{};
    m.menuType = c.mem.read<uint16_t>(info + 4);
    c.ret(uint32_t(HIThemeDrawMenuBackground(&bounds, &m, ctx, orientation)));
}

// OSStatus GetThemeTextColor(ThemeTextColor, SInt16 depth, Boolean colorDevice, RGBColor *) and
// GetThemeBrushAsColor(ThemeBrush, SInt16, Boolean, RGBColor *): the host's answer, an RGBColor (three UInt16s).
// In the host's 64-bit HIToolbox but left out of its headers; the prototypes are the 10.4u SDK's (Appearance.h).
extern "C" OSStatus GetThemeTextColor(ThemeTextColor, SInt16, Boolean, RGBColor *);
extern "C" OSStatus GetThemeBrushAsColor(ThemeBrush, SInt16, Boolean, RGBColor *);
namespace {
void putRGB(Call &c, GuestAddr out, const RGBColor &rgb) {
    if (!out) return;
    c.mem.write<uint16_t>(out, rgb.red);
    c.mem.write<uint16_t>(out + 2, rgb.green);
    c.mem.write<uint16_t>(out + 4, rgb.blue);
}
}  // namespace
B32_THUNK(_GetThemeTextColor) {
    ThemeTextColor which = ThemeTextColor(c.args.i32());
    SInt16 depth = SInt16(c.args.i32());
    Boolean colour = Boolean(c.args.u32() & 0xFF);
    GuestAddr out = c.args.ptr();
    RGBColor rgb{};
    OSStatus status = GetThemeTextColor(which, depth, colour, &rgb);
    if (status == noErr) putRGB(c, out, rgb);
    c.ret(uint32_t(status));
}
bool b32::appkit::themeBrushColour(int brush, uint16_t &red, uint16_t &green, uint16_t &blue) {
    RGBColor rgb{};
    if (GetThemeBrushAsColor(ThemeBrush(brush), 32, true, &rgb) != noErr) return false;
    red = rgb.red, green = rgb.green, blue = rgb.blue;
    return true;
}
B32_THUNK(_GetThemeBrushAsColor) {
    ThemeBrush which = ThemeBrush(c.args.i32());
    SInt16 depth = SInt16(c.args.i32());
    Boolean colour = Boolean(c.args.u32() & 0xFF);
    GuestAddr out = c.args.ptr();
    RGBColor rgb{};
    OSStatus status = GetThemeBrushAsColor(which, depth, colour, &rgb);
    if (status == noErr) putRGB(c, out, rgb);
    c.ret(uint32_t(status));
}

#pragma clang diagnostic pop

// OSStatus HIViewDrawCGImage(CGContextRef, const HIRect *, CGImageRef): the picture upright in the rect of an HIView's
// context, whose y runs down (CGContextDrawImage alone would draw it upside down there). Lazarus draws its glyphs
// with it.
B32_THUNK(_HIViewDrawCGImage) {
    CGContextRef ctx = context(c, c.args.ptr());
    GuestAddr rect = c.args.ptr();
    CGImageRef image = (CGImageRef)c.rt.bridge().toHost(c.args.ptr());
    if (!ctx || !rect || !image) return c.ret(uint32_t(-50));  // paramErr
    CGRect r = guestRect(c, rect);
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, CGRectGetMaxY(r));
    CGContextScaleCTM(ctx, 1, -1);
    CGContextDrawImage(ctx, CGRectMake(r.origin.x, 0, r.size.width, r.size.height), image);
    CGContextRestoreGState(ctx);
    c.ret(0);
}

// --- HIShape's calls that take a rect or point: floats on the guest, CGFloat on the host. The shapes are the host's
// own CF objects; the family's other calls are forwarded from forwarded_calls.mm.

// HIShapeRef HIShapeCreateWithRect(const HIRect *), HIMutableShapeRef HIShapeCreateMutableWithRect(const HIRect *)
B32_THUNK(_HIShapeCreateWithRect) {
    CGRect r = guestRect(c, c.args.ptr());
    HIShapeRef shape = HIShapeCreateWithRect(&r);
    c.ret(shape ? c.rt.bridge().toGuest((__bridge id)shape) : 0);
}
B32_THUNK(_HIShapeCreateMutableWithRect) {
    CGRect r = guestRect(c, c.args.ptr());
    HIMutableShapeRef shape = HIShapeCreateMutableWithRect(&r);
    c.ret(shape ? c.rt.bridge().toGuest((__bridge id)shape) : 0);
}
// HIShapeRef HIShapeCreateWithQDRgn(RgnHandle): the region's rectangles joined (wxWidgets 2.8 makes its update shapes
// so: TinyTumblers Editor). The stub's NULL went on to a forwarded HIShape call, which crashed.
B32_THUNK(_HIShapeCreateWithQDRgn) {
    GuestAddr rgn = c.args.ptr();
    HIMutableShapeRef shape = HIShapeCreateMutable();
    for (auto &q : b32::appkit::regionRects(c.mem, rgn)) {
        CGRect r = CGRectMake(q[1], q[0], q[3] - q[1], q[2] - q[0]);
        HIShapeUnionWithRect(shape, &r);
    }
    HIShapeRef copy = HIShapeCreateCopy(shape);
    CFRelease(shape);
    c.ret(copy ? c.rt.bridge().toGuest((__bridge id)copy) : 0);
}
// HIRect *HIShapeGetBounds(HIShapeRef, HIRect *out): the out pointer back.
B32_THUNK(_HIShapeGetBounds) {
    auto shape = (HIShapeRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    CGRect r = CGRectZero;
    if (shape) HIShapeGetBounds(shape, &r);
    putRect(c, out, r);
    c.ret(out);
}
// Boolean HIShapeContainsPoint(HIShapeRef, const HIPoint *), HIShapeIntersectsRect(HIShapeRef, const HIRect *)
B32_THUNK(_HIShapeContainsPoint) {
    auto shape = (HIShapeRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr p = c.args.ptr();
    CGPoint point = p ? CGPointMake(c.mem.read<float>(p), c.mem.read<float>(p + 4)) : CGPointZero;
    c.ret(shape && p && HIShapeContainsPoint(shape, &point) ? 1 : 0);
}
B32_THUNK(_HIShapeIntersectsRect) {
    auto shape = (HIShapeRef)c.rt.bridge().toHost(c.args.ptr());
    CGRect r = guestRect(c, c.args.ptr());
    c.ret(shape && HIShapeIntersectsRect(shape, &r) ? 1 : 0);
}
// OSStatus HIShapeUnionWithRect(HIMutableShapeRef, const HIRect *)
B32_THUNK(_HIShapeUnionWithRect) {
    auto shape = (HIMutableShapeRef)c.rt.bridge().toHost(c.args.ptr());
    CGRect r = guestRect(c, c.args.ptr());
    c.ret(shape ? uint32_t(HIShapeUnionWithRect(shape, &r)) : uint32_t(-50));
}
