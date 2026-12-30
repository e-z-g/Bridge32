// The Appearance Manager's drawing in a QuickDraw port (Appearance.h): DrawThemeButton and the calls beside it, each drawn by its
// HITheme equivalent into the current port. Qt 3 draws all its controls with them (Mnemosyne). They did nothing until 30 December
// 2026. A program's own procedures come as it gave them: the one that erases first, and the one that draws the title last, in the
// room that the theme leaves for it.
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/appkit/QuickDraw.h"
#include "core/thunks/Thunks.h"

#import <Carbon/Carbon.h>

using namespace b32;

namespace {
constexpr uint32_t kParam = uint32_t(-50);

CGRect readRect16(Call &c, GuestAddr r) {
    if (!r) return CGRectZero;
    const int top = c.mem.read<int16_t>(r), left = c.mem.read<int16_t>(r + 2), bottom = c.mem.read<int16_t>(r + 4), right = c.mem.read<int16_t>(r + 6);
    return CGRectMake(left, top, right - left, bottom - top);
}
void writeRect16(Call &c, GuestAddr out, CGRect r) {
    if (!out) return;
    c.mem.write<int16_t>(out, int16_t(std::lround(CGRectGetMinY(r))));
    c.mem.write<int16_t>(out + 2, int16_t(std::lround(CGRectGetMinX(r))));
    c.mem.write<int16_t>(out + 4, int16_t(std::lround(CGRectGetMaxY(r))));
    c.mem.write<int16_t>(out + 6, int16_t(std::lround(CGRectGetMaxX(r))));
}
// A procedure of the program's with a rectangle first.
void callWithRect(Call &c, GuestAddr proc, CGRect r, std::vector<uint32_t> rest) {
    if (!proc) return;
    const GuestAddr rect = c.heap.calloc(1, 8);
    writeRect16(c, rect, r);
    rest.insert(rest.begin(), rect);
    c.cpu.call(proc, rest);
    c.heap.free(rect);
}
void draw(Call &c, const std::function<void(CGContextRef)> &with) { b32::appkit::drawInCurrentPort(c, with); }
// ThemeButtonDrawInfo: state 0, value 4 and adornment 6.
HIThemeButtonDrawInfo buttonInfo(Call &c, uint16_t kind, GuestAddr info) {
    HIThemeButtonDrawInfo b{};
    b.kind = kind;
    b.state = info ? c.mem.read<uint32_t>(info) : kThemeStateActive;
    b.value = info ? c.mem.read<uint16_t>(info + 4) : 0;
    b.adornment = info ? c.mem.read<uint16_t>(info + 6) : 0;
    return b;
}
// A Point by value: v is first in memory.
CGPoint point(Call &c) {
    const uint32_t word = c.args.u32();
    const auto *half = reinterpret_cast<const uint8_t *>(&word);
#if defined(B32_GUEST_BIG_ENDIAN)
    const int v = int16_t(word >> 16), h = int16_t(word);
#else
    const int v = int16_t(half[0] | half[1] << 8), h = int16_t(half[2] | half[3] << 8);
#endif
    (void)half;
    return CGPointMake(h, v);
}
constexpr uint32_t kDepth = 32, kInColor = 1;
}  // namespace

// OSStatus DrawThemeButton(const Rect *, ThemeButtonKind, const ThemeButtonDrawInfo *new, const ThemeButtonDrawInfo *previous, ThemeEraseUPP, ThemeButtonDrawUPP, userData)
B32_THUNK(_DrawThemeButton) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    const uint16_t kind = uint16_t(c.args.u32());
    const GuestAddr info = c.args.ptr();
    c.args.ptr();
    const GuestAddr erase = c.args.ptr(), label = c.args.ptr();
    const uint32_t user = c.args.u32();
    const HIThemeButtonDrawInfo b = buttonInfo(c, kind, info);
    callWithRect(c, erase, bounds, {user, kDepth, kInColor});
    draw(c, [&](CGContextRef context) { HIThemeDrawButton(&bounds, &b, context, kHIThemeOrientationNormal, nullptr); });
    if (label) {
        CGRect content = bounds;
        HIThemeGetButtonContentBounds(&bounds, &b, &content);
        callWithRect(c, label, content, {kind, info, user, kDepth, kInColor});
    }
    c.ret(0);
}
// OSStatus GetThemeButtonContentBounds(const Rect *, ThemeButtonKind, const ThemeButtonDrawInfo *, Rect *), GetThemeButtonRegion(const Rect *, ThemeButtonKind, const
// ThemeButtonDrawInfo *, RgnHandle): the region as the button's rectangle.
B32_THUNK(_GetThemeButtonContentBounds) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    const uint16_t kind = uint16_t(c.args.u32());
    const HIThemeButtonDrawInfo b = buttonInfo(c, kind, c.args.ptr());
    CGRect content = bounds;
    HIThemeGetButtonContentBounds(&bounds, &b, &content);
    writeRect16(c, c.args.ptr(), content);
    c.ret(0);
}
B32_THUNK(_GetThemeButtonRegion) {
    const GuestAddr rect = c.args.ptr();
    c.args.u32(), c.args.ptr();
    const GuestAddr region = c.args.ptr();
    if (!rect || !region) return c.ret(kParam);
    c.cpu.call(c.rt.thunks().stubFor("_RectRgn"), {region, rect});
    c.ret(0);
}
// OSStatus DrawThemeTab(const Rect *, ThemeTabStyle, ThemeTabDirection, ThemeTabTitleDrawUPP, userData), DrawThemeTabPane(const Rect *, ThemeDrawState)
B32_THUNK(_DrawThemeTab) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    HIThemeTabDrawInfo t{};
    t.version = 0;
    t.style = ThemeTabStyle(c.args.u32());
    t.direction = ThemeTabDirection(c.args.u32());
    t.size = kHIThemeTabSizeNormal;
    t.adornment = kHIThemeTabAdornmentNone;
    const GuestAddr label = c.args.ptr();
    const uint32_t user = c.args.u32();
    CGRect title = CGRectInset(bounds, 8, 3);
    draw(c, [&](CGContextRef context) {
        CGRect inside = CGRectZero;
        if (HIThemeDrawTab(&bounds, &t, context, kHIThemeOrientationNormal, &inside) == noErr && !CGRectIsEmpty(inside)) title = inside;
    });
    callWithRect(c, label, title, {t.style, t.direction, kDepth, kInColor, user});
    c.ret(0);
}
B32_THUNK(_DrawThemeTabPane) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    HIThemeTabPaneDrawInfo t{};
    t.state = c.args.u32();
    t.direction = kThemeTabNorth;
    t.size = kHIThemeTabSizeNormal;
    draw(c, [&](CGContextRef context) { HIThemeDrawTabPane(&bounds, &t, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
// OSStatus DrawThemePopupArrow(const Rect *, ThemeArrowOrientation, ThemePopupArrowSize, ThemeDrawState, ThemeEraseUPP, eraseData), and DrawThemeChasingArrows(const Rect *,
// UInt32 index, ThemeDrawState, ThemeEraseUPP, eraseData)
B32_THUNK(_DrawThemePopupArrow) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    HIThemePopupArrowDrawInfo a{};
    a.orientation = ThemeArrowOrientation(c.args.u32());
    a.size = ThemePopupArrowSize(c.args.u32());
    a.state = c.args.u32();
    const GuestAddr erase = c.args.ptr();
    callWithRect(c, erase, bounds, {c.args.u32(), kDepth, kInColor});
    draw(c, [&](CGContextRef context) { HIThemeDrawPopupArrow(&bounds, &a, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
B32_THUNK(_DrawThemeChasingArrows) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    HIThemeChasingArrowsDrawInfo a{};
    a.index = c.args.u32();
    a.state = c.args.u32();
    const GuestAddr erase = c.args.ptr();
    callWithRect(c, erase, bounds, {c.args.u32(), kDepth, kInColor});
    draw(c, [&](CGContextRef context) { HIThemeDrawChasingArrows(&bounds, &a, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
// OSStatus DrawThemePlacard, DrawThemeSeparator and DrawThemeWindowHeader(const Rect *, ThemeDrawState), DrawThemeGenericWell(const Rect *, ThemeDrawState, Boolean fillCenter)
B32_THUNK(_DrawThemePlacard) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    HIThemePlacardDrawInfo p{};
    p.state = c.args.u32();
    draw(c, [&](CGContextRef context) { HIThemeDrawPlacard(&bounds, &p, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
B32_THUNK(_DrawThemeSeparator) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    HIThemeSeparatorDrawInfo s{};
    s.state = c.args.u32();
    draw(c, [&](CGContextRef context) { HIThemeDrawSeparator(&bounds, &s, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
B32_THUNK(_DrawThemeWindowHeader) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    HIThemeHeaderDrawInfo h{};
    h.state = c.args.u32();
    h.kind = kHIThemeHeaderKindWindow;
    draw(c, [&](CGContextRef context) { HIThemeDrawHeader(&bounds, &h, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
B32_THUNK(_DrawThemeGenericWell) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    HIThemeButtonDrawInfo b{};
    b.state = c.args.u32();
    b.value = (c.args.u32() & 0xFF) ? kThemeButtonOn : kThemeButtonOff;
    draw(c, [&](CGContextRef context) { HIThemeDrawGenericWell(&bounds, &b, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
// OSStatus DrawThemeMenuBarBackground(const Rect *, ThemeMenuBarState, UInt32), DrawThemeMenuTitle(const Rect *bar, const Rect *title, ThemeMenuState, UInt32, MenuTitleDrawingUPP,
// data), DrawThemeMenuBackground(const Rect *, ThemeMenuType), DrawThemeMenuItem(const Rect *menu, const Rect *item, SInt16 virtualTop, SInt16 virtualBottom, ThemeMenuState,
// ThemeMenuItemType, MenuItemDrawingUPP, data), DrawThemeMenuSeparator(const Rect *item)
B32_THUNK(_DrawThemeMenuBarBackground) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    HIThemeMenuBarDrawInfo m{};
    m.state = ThemeMenuBarState(c.args.u32());
    m.attributes = c.args.u32();
    draw(c, [&](CGContextRef context) { HIThemeDrawMenuBarBackground(&bounds, &m, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
B32_THUNK(_DrawThemeMenuTitle) {
    const CGRect bar = readRect16(c, c.args.ptr()), title = readRect16(c, c.args.ptr());
    HIThemeMenuTitleDrawInfo m{};
    m.state = ThemeMenuState(c.args.u32());
    m.attributes = c.args.u32();
    const GuestAddr proc = c.args.ptr();
    const uint32_t data = c.args.u32();
    draw(c, [&](CGContextRef context) { HIThemeDrawMenuTitle(&bar, &title, &m, context, kHIThemeOrientationNormal, nullptr); });
    callWithRect(c, proc, title, {kDepth, kInColor, data});
    c.ret(0);
}
B32_THUNK(_DrawThemeMenuBackground) {
    const CGRect bounds = readRect16(c, c.args.ptr());
    HIThemeMenuDrawInfo m{};
    m.menuType = ThemeMenuType(c.args.u32());
    draw(c, [&](CGContextRef context) { HIThemeDrawMenuBackground(&bounds, &m, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
B32_THUNK(_DrawThemeMenuItem) {
    const CGRect menu = readRect16(c, c.args.ptr()), item = readRect16(c, c.args.ptr());
    c.args.u32(), c.args.u32();
    HIThemeMenuItemDrawInfo m{};
    m.state = ThemeMenuState(c.args.u32());
    m.itemType = ThemeMenuItemType(c.args.u32());
    const GuestAddr proc = c.args.ptr();
    const uint32_t data = c.args.u32();
    draw(c, [&](CGContextRef context) { HIThemeDrawMenuItem(&menu, &item, &m, context, kHIThemeOrientationNormal, nullptr); });
    callWithRect(c, proc, item, {kDepth, kInColor, data});
    c.ret(0);
}
B32_THUNK(_DrawThemeMenuSeparator) {
    const CGRect item = readRect16(c, c.args.ptr());
    HIThemeMenuItemDrawInfo m{};
    m.itemType = kThemeMenuItemPlain;
    draw(c, [&](CGContextRef context) { HIThemeDrawMenuSeparator(&item, &item, &m, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
// OSStatus GetThemeStandaloneGrowBoxBounds(Point, ThemeGrowDirection, Boolean small, Rect *), DrawThemeStandaloneGrowBox and DrawThemeStandaloneNoGrowBox(Point,
// ThemeGrowDirection, Boolean small, ThemeDrawState)
namespace {
HIThemeGrowBoxDrawInfo growInfo(uint32_t direction, bool small, uint32_t state) {
    HIThemeGrowBoxDrawInfo g{};
    g.state = state;
    g.kind = kHIThemeGrowBoxKindNormal;
    g.direction = ThemeGrowDirection(direction);
    g.size = small ? kHIThemeGrowBoxSizeSmall : kHIThemeGrowBoxSizeNormal;
    return g;
}
void growBox(Call &c, bool none) {
    const CGPoint origin = point(c);
    const uint32_t direction = c.args.u32();
    const bool small = c.args.u32() & 0xFF;
    HIThemeGrowBoxDrawInfo g = growInfo(direction, small, c.args.u32());
    if (none) g.kind = kHIThemeGrowBoxKindNone;
    draw(c, [&](CGContextRef context) { HIThemeDrawGrowBox(&origin, &g, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
}  // namespace
B32_THUNK(_GetThemeStandaloneGrowBoxBounds) {
    const CGPoint origin = point(c);
    const uint32_t direction = c.args.u32();
    const bool small = c.args.u32() & 0xFF;
    const HIThemeGrowBoxDrawInfo g = growInfo(direction, small, kThemeStateActive);
    CGRect bounds = CGRectZero;
    if (HIThemeGetGrowBoxBounds(&origin, &g, &bounds) != noErr || CGRectIsEmpty(bounds)) bounds = CGRectMake(origin.x, origin.y, small ? 11 : 15, small ? 11 : 15);
    writeRect16(c, c.args.ptr(), bounds);
    c.ret(0);
}
B32_THUNK(_DrawThemeStandaloneGrowBox) { growBox(c, false); }
B32_THUNK(_DrawThemeStandaloneNoGrowBox) { growBox(c, true); }
// OSStatus GetThemeWindowRegion(ThemeWindowType, const Rect *content, ThemeDrawState, const ThemeWindowMetrics *, ThemeWindowAttributes, AppearanceRegionCode, RgnHandle): the
// content, with the title bar for the structure (32), or the title bar alone (0). DrawThemeWindowFrame and DrawThemeTitleBarWidget, a window's frame and buttons drawn in it
// (Qt 3's inner windows).
namespace {
constexpr CGFloat kTitle = 22;
HIThemeWindowDrawInfo windowInfo(uint32_t type, uint32_t state, uint32_t attributes) {
    HIThemeWindowDrawInfo w{};
    w.state = state;
    w.windowType = ThemeWindowType(type);
    w.attributes = attributes;
    w.titleHeight = kTitle;
    return w;
}
}  // namespace
B32_THUNK(_GetThemeWindowRegion) {
    c.args.u32();
    CGRect r = readRect16(c, c.args.ptr());
    c.args.u32(), c.args.ptr();
    const uint32_t attributes = c.args.u32(), code = c.args.u32() & 0xFFFF;
    const GuestAddr region = c.args.ptr();
    if (!region) return c.ret(kParam);
    const CGFloat bar = attributes ? kTitle : 0;
    if (code == 32) r = CGRectMake(r.origin.x, r.origin.y - bar, r.size.width, r.size.height + bar);
    else if (code == 0) r = CGRectMake(r.origin.x, r.origin.y - bar, r.size.width, bar);
    const GuestAddr rect = c.heap.calloc(1, 8);
    writeRect16(c, rect, r);
    c.cpu.call(c.rt.thunks().stubFor("_RectRgn"), {region, rect});
    c.heap.free(rect);
    c.ret(0);
}
B32_THUNK(_DrawThemeWindowFrame) {
    const uint32_t type = c.args.u32();
    const CGRect content = readRect16(c, c.args.ptr());
    const uint32_t state = c.args.u32();
    c.args.ptr();
    const HIThemeWindowDrawInfo w = windowInfo(type, state, c.args.u32());
    const GuestAddr proc = c.args.ptr();
    const uint32_t data = c.args.u32();
    CGRect title = CGRectMake(content.origin.x + 70, content.origin.y - kTitle, std::max<CGFloat>(0, content.size.width - 140), kTitle);
    draw(c, [&](CGContextRef context) {
        CGRect inside = CGRectZero;
        if (HIThemeDrawWindowFrame(&content, &w, context, kHIThemeOrientationNormal, &inside) == noErr && !CGRectIsEmpty(inside)) title = inside;
    });
    callWithRect(c, proc, title, {kDepth, kInColor, data});
    c.ret(0);
}
B32_THUNK(_DrawThemeTitleBarWidget) {
    const uint32_t type = c.args.u32();
    const CGRect content = readRect16(c, c.args.ptr());
    const uint32_t state = c.args.u32();
    c.args.ptr();
    HIThemeWindowWidgetDrawInfo w{};
    w.widgetState = w.windowState = state;
    w.windowType = ThemeWindowType(type);
    w.attributes = c.args.u32();
    w.widgetType = ThemeTitleBarWidget(c.args.u32());
    w.titleHeight = kTitle;
    draw(c, [&](CGContextRef context) { HIThemeDrawTitleBarWidget(&content, &w, context, kHIThemeOrientationNormal); });
    c.ret(0);
}
// OSStatus GetThemeMenuSeparatorHeight(SInt16 *), and OSStatus GetAvailableWindowPositioningRegion(GDHandle, RgnHandle): the screen's room for windows, as
// GetAvailableWindowPositioningBounds gives it.
B32_THUNK(_GetThemeMenuSeparatorHeight) {
    if (const GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, 12);
    c.ret(0);
}
B32_THUNK(_GetAvailableWindowPositioningRegion) {
    const GuestAddr device = c.args.ptr(), region = c.args.ptr();
    if (!region) return c.ret(kParam);
    const GuestAddr rect = c.heap.calloc(1, 8);
    const uint32_t status = uint32_t(c.cpu.call(c.rt.thunks().stubFor("_GetAvailableWindowPositioningBounds"), {device, rect}));
    c.cpu.call(c.rt.thunks().stubFor("_RectRgn"), {region, rect});
    c.heap.free(rect);
    c.ret(status);
}
// Boolean IsMenuKeyEvent(MenuRef, EventRef, MenuEventOptions, MenuRef *, MenuItemIndex *): no, since the menu bar here is AppKit's and takes its keys itself.
// ItemCount GetWindowGroupRetainCount(WindowGroupRef): 1.
B32_THUNK(_IsMenuKeyEvent) { c.ret(0); }
B32_THUNK(_GetWindowGroupRetainCount) { c.ret(1); }
// OSErr WakeUpProcess(const ProcessSerialNumber *): a program here wakes for each event. OSStatus HIViewFlashDirtyArea(WindowRef), a debugging aid.
B32_THUNK(_WakeUpProcess) { c.ret(0); }
B32_THUNK(_HIViewFlashDirtyArea) { c.ret(0); }
