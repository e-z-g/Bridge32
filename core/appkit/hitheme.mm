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

#import <AppKit/AppKit.h>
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

// The part of a track that its kind decides (trackInfo).
void trackDetails(Call &c, HIThemeTrackDrawInfo &t, GuestAddr p) {
    switch (t.kind) {
    case kThemeSmallScrollBar:
    case kThemeMediumScrollBar:
        t.trackInfo.scrollbar.viewsize = c.mem.read<int32_t>(p);
        t.trackInfo.scrollbar.pressState = c.mem.read<uint8_t>(p + 4);
        break;
    case kThemeMediumProgressBar:
    case kThemeLargeProgressBar:
    case kThemeMediumIndeterminateBar:
    case kThemeLargeIndeterminateBar:
        t.trackInfo.progress.phase = c.mem.read<uint8_t>(p);
        break;
    default:
        t.trackInfo.slider.thumbDir = c.mem.read<uint8_t>(p);
        t.trackInfo.slider.pressState = c.mem.read<uint8_t>(p + 1);
        break;
    }
}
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
    trackDetails(c, t, p + 42);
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
// OSStatus HIThemeGetTrackThumbShape(const HIThemeTrackDrawInfo *, HIShapeRef *) (HQ Photo Enlarger, with Qt 4), HIThemeGetTrackBounds(info,
// HIRect *), HIThemeGetTrackDragRect(info, HIRect *), HIThemeGetTrackPartBounds(info, ControlPartCode, HIRect *), and Boolean
// HIThemeHitTestTrack(info, const HIPoint *, ControlPartCode *).
B32_THUNK(_HIThemeGetTrackThumbShape) {
    const GuestAddr info = c.args.ptr(), out = c.args.ptr();
    if (!info || !out) return c.ret(uint32_t(-50));
    const HIThemeTrackDrawInfo t = trackInfo(c, info);
    HIShapeRef shape = nullptr;
    const OSStatus status = HIThemeGetTrackThumbShape(&t, &shape);
    c.mem.write<uint32_t>(out, shape ? c.rt.bridge().toGuest((id)shape) : 0);
    c.ret(uint32_t(status));
}
B32_THUNK(_HIThemeGetTrackBounds) {
    const GuestAddr info = c.args.ptr(), out = c.args.ptr();
    if (!info || !out) return c.ret(uint32_t(-50));
    const HIThemeTrackDrawInfo t = trackInfo(c, info);
    CGRect r = t.bounds;
    const OSStatus status = HIThemeGetTrackBounds(&t, &r);
    putRect(c, out, r);
    c.ret(uint32_t(status));
}
B32_THUNK(_HIThemeGetTrackDragRect) {
    const GuestAddr info = c.args.ptr(), out = c.args.ptr();
    if (!info || !out) return c.ret(uint32_t(-50));
    const HIThemeTrackDrawInfo t = trackInfo(c, info);
    CGRect r = CGRectZero;
    const OSStatus status = HIThemeGetTrackDragRect(&t, &r);
    putRect(c, out, r);
    c.ret(uint32_t(status));
}
B32_THUNK(_HIThemeGetTrackPartBounds) {
    const GuestAddr info = c.args.ptr();
    const ControlPartCode part = ControlPartCode(c.args.u32());
    const GuestAddr out = c.args.ptr();
    if (!info || !out) return c.ret(uint32_t(-50));
    const HIThemeTrackDrawInfo t = trackInfo(c, info);
    CGRect r = CGRectZero;
    const OSStatus status = HIThemeGetTrackPartBounds(&t, part, &r);
    putRect(c, out, CGRectIsNull(r) ? CGRectZero : r);
    c.ret(uint32_t(status));
}
B32_THUNK(_HIThemeHitTestTrack) {
    const GuestAddr info = c.args.ptr(), point = c.args.ptr(), out = c.args.ptr();
    if (!info || !point) return c.ret(0);
    const HIThemeTrackDrawInfo t = trackInfo(c, info);
    const HIPoint at = CGPointMake(c.mem.read<float>(point), c.mem.read<float>(point + 4));
    ControlPartCode part = 0;
    const bool hit = HIThemeHitTestTrack(&t, &at, &part);
    if (out) c.mem.write<int16_t>(out, part);
    c.ret(hit);
}
// Boolean HIThemeHitTestScrollBarArrows(const HIRect *, const HIScrollBarTrackInfo *, Boolean isHoriz, const HIPoint *, HIRect *track,
// ControlPartCode *). Today's scroll bars have no arrows: never hit, and the track is the whole bar.
B32_THUNK(_HIThemeHitTestScrollBarArrows) {
    const GuestAddr bounds = c.args.ptr();
    for (int i = 0; i < 3; i++) c.args.u32();
    const GuestAddr track = c.args.ptr(), part = c.args.ptr();
    if (bounds && track) putRect(c, track, guestRect(c, bounds));
    if (part) c.mem.write<int16_t>(part, 0);
    c.ret(0);
}
// The same tracks by the Appearance Manager's calls, in the current port with its Rects. ThemeTrackDrawInfo, i386 (68k alignment):
// kind 0, bounds 2, min 10, max 14, value 18, reserved 22, attributes 26, enableState 28, filler1 29, trackInfo 30 (as above). 36 bytes.
// Revolution finds a scroll bar's thumb and its pressed part so (TexFinderX).
namespace {
HIThemeTrackDrawInfo oldTrackInfo(Call &c, GuestAddr p) {
    HIThemeTrackDrawInfo t{};
    t.kind = c.mem.read<uint16_t>(p);
    const int top = c.mem.read<int16_t>(p + 2), left = c.mem.read<int16_t>(p + 4), bottom = c.mem.read<int16_t>(p + 6), right = c.mem.read<int16_t>(p + 8);
    t.bounds = CGRectMake(left, top, right - left, bottom - top);
    t.min = c.mem.read<int32_t>(p + 10), t.max = c.mem.read<int32_t>(p + 14), t.value = c.mem.read<int32_t>(p + 18);
    t.attributes = c.mem.read<uint16_t>(p + 26);
    t.enableState = c.mem.read<uint8_t>(p + 28);
    trackDetails(c, t, p + 30);
    return t;
}
void putQDRect(Call &c, GuestAddr p, CGRect r) {
    if (!p) return;
    const int16_t words[4] = {int16_t(lround(CGRectGetMinY(r))), int16_t(lround(CGRectGetMinX(r))), int16_t(lround(CGRectGetMaxY(r))), int16_t(lround(CGRectGetMaxX(r)))};
    c.mem.writeArray<int16_t>(p, words, 4);
}
CGRect thumbOf(const HIThemeTrackDrawInfo &t) {
    HIShapeRef shape = nullptr;
    CGRect r = CGRectZero;
    if (HIThemeGetTrackThumbShape(&t, &shape) == noErr && shape) HIShapeGetBounds(shape, &r);
    if (shape) CFRelease(shape);
    return CGRectIsNull(r) ? CGRectZero : r;
}
CGRect qdRect(Call &c, GuestAddr p) {
    const int top = c.mem.read<int16_t>(p), left = c.mem.read<int16_t>(p + 2);
    return CGRectMake(left, top, c.mem.read<int16_t>(p + 6) - left, c.mem.read<int16_t>(p + 4) - top);
}
HIPoint packedPoint(uint32_t packed) {
    int16_t v, h;
    b32::appkit::splitPoint(packed, v, h);
    return CGPointMake(h, v);
}
}  // namespace
// OSStatus DrawThemeTrack(const ThemeTrackDrawInfo *, RgnHandle ghost, ThemeEraseUPP, URefCon)
B32_THUNK(_DrawThemeTrack) {
    const HIThemeTrackDrawInfo t = oldTrackInfo(c, c.args.ptr());
    b32::appkit::drawInCurrentPort(c, [&](CGContextRef ctx) { HIThemeDrawTrack(&t, nullptr, ctx, kHIThemeOrientationNormal); });
    c.ret(0);
}
// OSStatus DrawThemeTrackTickMarks(const ThemeTrackDrawInfo *, ItemCount, ThemeEraseUPP, URefCon)
B32_THUNK(_DrawThemeTrackTickMarks) {
    const HIThemeTrackDrawInfo t = oldTrackInfo(c, c.args.ptr());
    const ItemCount ticks = c.args.u32();
    b32::appkit::drawInCurrentPort(c, [&](CGContextRef ctx) { HIThemeDrawTrackTickMarks(&t, ticks, ctx, kHIThemeOrientationNormal); });
    c.ret(0);
}
// Boolean HitTestThemeTrack(const ThemeTrackDrawInfo *, Point, AppearancePartCode *)
B32_THUNK(_HitTestThemeTrack) {
    const HIThemeTrackDrawInfo t = oldTrackInfo(c, c.args.ptr());
    const HIPoint at = packedPoint(c.args.u32());
    ControlPartCode part = 0;
    const bool hit = HIThemeHitTestTrack(&t, &at, &part);
    if (GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, part);
    c.ret(hit);
}
// OSStatus GetThemeTrackBounds(const ThemeTrackDrawInfo *, Rect *), GetThemeTrackDragRect
B32_THUNK(_GetThemeTrackBounds) {
    const HIThemeTrackDrawInfo t = oldTrackInfo(c, c.args.ptr());
    CGRect r = t.bounds;
    const OSStatus status = HIThemeGetTrackBounds(&t, &r);
    putQDRect(c, c.args.ptr(), r);
    c.ret(uint32_t(status));
}
B32_THUNK(_GetThemeTrackDragRect) {
    const HIThemeTrackDrawInfo t = oldTrackInfo(c, c.args.ptr());
    CGRect r = CGRectZero;
    const OSStatus status = HIThemeGetTrackDragRect(&t, &r);
    putQDRect(c, c.args.ptr(), r);
    c.ret(uint32_t(status));
}
// OSStatus GetThemeTrackThumbRgn(const ThemeTrackDrawInfo *, RgnHandle): the thumb's rectangle, as a region (rgnSize, rgnBBox).
B32_THUNK(_GetThemeTrackThumbRgn) {
    const HIThemeTrackDrawInfo t = oldTrackInfo(c, c.args.ptr());
    const GuestAddr handle = c.args.ptr(), region = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!region) return c.ret(uint32_t(-50));
    c.mem.write<uint16_t>(region, 10);
    putQDRect(c, region + 2, thumbOf(t));
    c.ret(0);
}
// OSStatus GetThemeTrackThumbPositionFromOffset(info, Point, SInt32 *), GetThemeTrackThumbPositionFromRegion(info, RgnHandle, SInt32 *),
// GetThemeTrackLiveValue(info, SInt32 position, SInt32 *value)
B32_THUNK(_GetThemeTrackThumbPositionFromOffset) {
    const HIThemeTrackDrawInfo t = oldTrackInfo(c, c.args.ptr());
    const HIPoint offset = packedPoint(c.args.u32());
    CGFloat position = 0;
    const OSStatus status = HIThemeGetTrackThumbPositionFromOffset(&t, &offset, &position);
    if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, int32_t(lround(position)));
    c.ret(uint32_t(status));
}
B32_THUNK(_GetThemeTrackThumbPositionFromRegion) {
    const HIThemeTrackDrawInfo t = oldTrackInfo(c, c.args.ptr());
    const GuestAddr handle = c.args.ptr(), region = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!region) return c.ret(uint32_t(-50));
    const CGRect r = qdRect(c, region + 2);
    CGFloat position = 0;
    const OSStatus status = HIThemeGetTrackThumbPositionFromBounds(&t, &r, &position);
    if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, int32_t(lround(position)));
    c.ret(uint32_t(status));
}
B32_THUNK(_GetThemeTrackLiveValue) {
    const HIThemeTrackDrawInfo t = oldTrackInfo(c, c.args.ptr());
    const CGFloat position = c.args.i32();
    SInt32 value = 0;
    const OSStatus status = HIThemeGetTrackLiveValue(&t, position, &value);
    if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, value);
    c.ret(uint32_t(status));
}
// Boolean HitTestThemeScrollBarArrows(const Rect *, ThemeTrackEnableState, ThemeTrackPressState, Boolean isHoriz, Point, Rect *track,
// ControlPartCode *). Today's scroll bars have no arrows: never hit, and the track is the whole bar.
B32_THUNK(_HitTestThemeScrollBarArrows) {
    const GuestAddr bounds = c.args.ptr();
    for (int i = 0; i < 4; i++) c.args.u32();
    const GuestAddr track = c.args.ptr(), part = c.args.ptr();
    if (bounds && track) putQDRect(c, track, qdRect(c, bounds));
    if (part) c.mem.write<int16_t>(part, 0);
    c.ret(0);
}
// OSStatus GetThemeScrollBarTrackRect(const Rect *, ThemeTrackEnableState, ThemeTrackPressState, Boolean isHoriz, Rect *)
B32_THUNK(_GetThemeScrollBarTrackRect) {
    const GuestAddr bounds = c.args.ptr();
    for (int i = 0; i < 3; i++) c.args.u32();
    if (GuestAddr track = c.args.ptr(); bounds && track) putQDRect(c, track, qdRect(c, bounds));
    c.ret(0);
}
// OSStatus GetThemeScrollBarArrowStyle(ThemeScrollBarArrowStyle *): one at each end (0).
B32_THUNK(_GetThemeScrollBarArrowStyle) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint16_t>(out, 0);
    c.ret(0);
}
namespace {
HIThemeButtonDrawInfo buttonInfo(Call &c, GuestAddr info) {
    HIThemeButtonDrawInfo b{};
    b.version = c.mem.read<uint32_t>(info) ? 1 : 0;
    b.state = c.mem.read<uint32_t>(info + 4);
    b.kind = c.mem.read<uint16_t>(info + 8);
    b.value = c.mem.read<uint16_t>(info + 10);
    b.adornment = c.mem.read<uint16_t>(info + 12);
    if (b.version == 1) b.animation.frame.index = c.mem.read<uint32_t>(info + 14);
    else b.animation.time.start = b.animation.time.current = 0;
    return b;
}
// HIShapeRef is a CF object, here at +1 for the caller.
void putShape(Call &c, GuestAddr out, HIShapeRef shape) {
    if (out) c.mem.write<uint32_t>(out, shape ? c.rt.bridge().toGuest((id)shape) : 0);
    else if (shape) CFRelease(shape);
}
}  // namespace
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
    HIThemeButtonDrawInfo b = buttonInfo(c, info);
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

// OSStatus HIThemeApplyBackground(const HIRect *, const HIThemeBackgroundDrawInfo *, CGContextRef, HIThemeOrientation): the background as the fill of what is
// drawn next. Today's windows have a plain one, so the fill is the window's color.
B32_THUNK(_HIThemeApplyBackground) {
    c.args.ptr(), c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    if (!ctx) return c.ret(uint32_t(-50));
    CGContextSetFillColorWithColor(ctx, NSColor.windowBackgroundColor.CGColor);
    c.ret(0);
}
// OSStatus HIThemeDrawMenuItem(const HIRect *menu, const HIRect *item, const HIThemeMenuItemDrawInfo *, CGContextRef, HIThemeOrientation, HIRect *content): the info
// is { version, item type (2 bytes), state (2) }; state 1 is the selected item, drawn on the selection's color.
B32_THUNK(_HIThemeDrawMenuItem) {
    c.args.ptr();
    const GuestAddr itemAt = c.args.ptr(), info = c.args.ptr(), ctxAt = c.args.ptr();
    c.args.u32();
    const GuestAddr content = c.args.ptr();
    CGContextRef ctx = context(c, ctxAt);
    if (!itemAt || !info || !ctx) return c.ret(uint32_t(-50));
    const CGRect item = guestRect(c, itemAt);
    if (c.mem.read<uint16_t>(info + 6) == 1) {
        CGContextSaveGState(ctx);
        CGContextSetFillColorWithColor(ctx, NSColor.selectedContentBackgroundColor.CGColor);
        CGContextFillRect(ctx, item);
        CGContextRestoreGState(ctx);
    }
    if (content) {
        const float edges[4] = {float(item.origin.x), float(item.origin.y), float(item.size.width), float(item.size.height)};
        c.mem.writeArray<float>(content, edges, 4);
    }
    c.ret(0);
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
// OSStatus HIShapeEnumerate(HIShapeRef, OptionBits, HIShapeEnumerateProcPtr, void *): the program's function called with 1 at the start, 2 and a rectangle for each part of the
// shape, and 3 at the end; an answer other than 0 ends it. Qt 4.8's Designer. OSStatus HIThemeGetMenuBackgroundShape(const HIRect *, const HIThemeMenuDrawInfo *, HIShapeRef *):
// the menu's rectangle.
B32_THUNK(_HIShapeEnumerate) {
    const GuestAddr handle = c.args.ptr();
    auto shape = (HIShapeRef)c.rt.bridge().toHost(handle);
    const uint32_t options = c.args.u32();
    const GuestAddr proc = c.args.ptr(), refcon = c.args.ptr();
    if (!shape || !proc) return c.ret(uint32_t(-50));
    const GuestAddr rect = c.heap.calloc(1, 16);
    __block uint32_t status = 0;
    struct Info {
        Runtime *rt;
        GuestAddr shape, proc, refcon, rect;
    } info{&c.rt, handle, proc, refcon, rect};
    status = uint32_t(HIShapeEnumerate(shape, options, [](int message, HIShapeRef, const CGRect *r, void *ref) -> OSStatus {
        auto &i = *static_cast<Info *>(ref);
        if (message == 2 && r) {
            const float parts[4] = {float(r->origin.x), float(r->origin.y), float(r->size.width), float(r->size.height)};
            i.rt->mem().writeArray<float>(i.rect, parts, 4);
        }
        return OSStatus(uint32_t(Runtime::threadCpu().call(i.proc, {uint32_t(message), i.shape, message == 2 ? i.rect : 0, i.refcon})));
    }, &info));
    c.heap.free(rect);
    c.ret(status);
}
B32_THUNK(_HIThemeGetMenuBackgroundShape) {
    const GuestAddr rect = c.args.ptr();
    c.args.ptr();
    const GuestAddr out = c.args.ptr();
    if (!rect || !out) return c.ret(uint32_t(-50));
    const CGRect r = CGRectMake(c.mem.read<float>(rect), c.mem.read<float>(rect + 4), c.mem.read<float>(rect + 8), c.mem.read<float>(rect + 12));
    HIShapeRef shape = HIShapeCreateWithRect(&r);
    c.mem.write<uint32_t>(out, c.rt.bridge().toGuest((id)shape));
    c.ret(0);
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

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
// OSStatus HIThemeGetButtonShape(const HIRect *, const HIThemeButtonDrawInfo *, HIShapeRef *)
B32_THUNK(_HIThemeGetButtonShape) {
    const CGRect bounds = guestRect(c, c.args.ptr());
    const GuestAddr info = c.args.ptr(), out = c.args.ptr();
    if (!info || !out) return c.ret(uint32_t(-50));
    const HIThemeButtonDrawInfo b = buttonInfo(c, info);
    HIShapeRef shape = nullptr;
    const OSStatus status = HIThemeGetButtonShape(&bounds, &b, &shape);
    putShape(c, out, shape);
    c.ret(uint32_t(status));
}
// A window's frame, as Qt 4 draws it for a window inside a window (QMdiArea). HIThemeWindowDrawInfo, i386: version 0, state 4,
// windowType 8 (UInt16), attributes 10, titleHeight 14 (float), titleWidth 18. HIThemeWindowWidgetDrawInfo: version 0, widgetState 4,
// widgetType 8 (UInt16), windowState 10, windowType 14 (UInt16), attributes 16, titleHeight 20, titleWidth 24. HIThemeGrowBoxDrawInfo:
// version 0, state 4, kind 8, direction 12 (UInt16), size 14.
namespace {
HIThemeWindowDrawInfo windowInfo(Call &c, GuestAddr p) {
    HIThemeWindowDrawInfo w{};
    w.state = c.mem.read<uint32_t>(p + 4);
    w.windowType = c.mem.read<uint16_t>(p + 8);
    w.attributes = c.mem.read<uint32_t>(p + 10);
    w.titleHeight = c.mem.read<float>(p + 14);
    w.titleWidth = c.mem.read<float>(p + 18);
    return w;
}
}  // namespace
// OSStatus HIThemeDrawWindowFrame(const HIRect *, const HIThemeWindowDrawInfo *, CGContextRef, HIThemeOrientation, HIRect *outTitleRect)
B32_THUNK(_HIThemeDrawWindowFrame) {
    const CGRect bounds = guestRect(c, c.args.ptr());
    const GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    const HIThemeOrientation orientation = c.args.u32();
    const GuestAddr title = c.args.ptr();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    const HIThemeWindowDrawInfo w = windowInfo(c, info);
    CGRect out = CGRectZero;
    const OSStatus status = HIThemeDrawWindowFrame(&bounds, &w, ctx, orientation, title ? &out : nullptr);
    putRect(c, title, out);
    c.ret(uint32_t(status));
}
// OSStatus HIThemeGetWindowShape(const HIRect *, const HIThemeWindowDrawInfo *, WindowRegionCode, HIShapeRef *)
B32_THUNK(_HIThemeGetWindowShape) {
    const CGRect bounds = guestRect(c, c.args.ptr());
    const GuestAddr info = c.args.ptr();
    const WindowRegionCode region = WindowRegionCode(c.args.u32());
    const GuestAddr out = c.args.ptr();
    if (!info || !out) return c.ret(uint32_t(-50));
    const HIThemeWindowDrawInfo w = windowInfo(c, info);
    HIShapeRef shape = nullptr;
    const OSStatus status = HIThemeGetWindowShape(&bounds, &w, region, &shape);
    putShape(c, out, shape);
    c.ret(uint32_t(status));
}
// OSStatus HIThemeDrawTitleBarWidget(const HIRect *, const HIThemeWindowWidgetDrawInfo *, CGContextRef, HIThemeOrientation)
B32_THUNK(_HIThemeDrawTitleBarWidget) {
    const CGRect bounds = guestRect(c, c.args.ptr());
    const GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    const HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeWindowWidgetDrawInfo w{};
    w.widgetState = c.mem.read<uint32_t>(info + 4);
    w.widgetType = c.mem.read<uint16_t>(info + 8);
    w.windowState = c.mem.read<uint32_t>(info + 10);
    w.windowType = c.mem.read<uint16_t>(info + 14);
    w.attributes = c.mem.read<uint32_t>(info + 16);
    w.titleHeight = c.mem.read<float>(info + 20);
    w.titleWidth = c.mem.read<float>(info + 24);
    c.ret(uint32_t(HIThemeDrawTitleBarWidget(&bounds, &w, ctx, orientation)));
}
// OSStatus HIThemeDrawGrowBox(const HIPoint *, const HIThemeGrowBoxDrawInfo *, CGContextRef, HIThemeOrientation)
B32_THUNK(_HIThemeDrawGrowBox) {
    const GuestAddr origin = c.args.ptr(), info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    const HIThemeOrientation orientation = c.args.u32();
    if (!origin || !info || !ctx) return c.ret(uint32_t(-50));
    const HIPoint at = CGPointMake(c.mem.read<float>(origin), c.mem.read<float>(origin + 4));
    HIThemeGrowBoxDrawInfo g{};
    g.state = c.mem.read<uint32_t>(info + 4);
    g.kind = c.mem.read<uint32_t>(info + 8);
    g.direction = c.mem.read<uint16_t>(info + 12);
    g.size = c.mem.read<uint32_t>(info + 14);
    c.ret(uint32_t(HIThemeDrawGrowBox(&at, &g, ctx, orientation)));
}
// OSStatus HIThemeDrawMenuBarBackground(const HIRect *, const HIThemeMenuBarDrawInfo *, CGContextRef, HIThemeOrientation). i386: version 0,
// state 4 (UInt16), attributes 6.
B32_THUNK(_HIThemeDrawMenuBarBackground) {
    const CGRect bounds = guestRect(c, c.args.ptr());
    const GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    const HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeMenuBarDrawInfo m{};
    m.state = c.mem.read<uint16_t>(info + 4);
    m.attributes = c.mem.read<uint32_t>(info + 6);
    c.ret(uint32_t(HIThemeDrawMenuBarBackground(&bounds, &m, ctx, orientation)));
}
// OSStatus HIThemeDrawMenuSeparator(const HIRect *menu, const HIRect *item, const HIThemeMenuItemDrawInfo *, CGContextRef,
// HIThemeOrientation). i386: version 0, itemType 4 (UInt16), state 6 (UInt16).
B32_THUNK(_HIThemeDrawMenuSeparator) {
    const CGRect menu = guestRect(c, c.args.ptr()), item = guestRect(c, c.args.ptr());
    const GuestAddr info = c.args.ptr();
    CGContextRef ctx = context(c, c.args.ptr());
    const HIThemeOrientation orientation = c.args.u32();
    if (!info || !ctx) return c.ret(uint32_t(-50));
    HIThemeMenuItemDrawInfo m{};
    m.itemType = c.mem.read<uint16_t>(info + 4);
    m.state = c.mem.read<uint16_t>(info + 6);
    c.ret(uint32_t(HIThemeDrawMenuSeparator(&menu, &item, &m, ctx, orientation)));
}

#pragma clang diagnostic pop
