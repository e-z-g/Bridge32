// More of the classic Toolbox, for VISE X: icon suites (Icons.h), the Control, Menu and Window Manager calls that Carbon kept from it, and Color Picker's.
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/QuickDraw.h"
#include "core/objc/Bridge.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <Carbon/Carbon.h>

#include <algorithm>
#include <cstring>
#include <map>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace b32::appkit {
void qdThemeFrame(Call &c, GuestAddr rect, bool active);  // qddraw.mm
}

namespace {

uint32_t other(Call &c, const char *symbol, std::initializer_list<uint32_t> args) { return uint32_t(c.cpu.call(c.rt.thunks().stubFor(symbol), args)); }

// --- Icon suites ---
//
// A suite is a guest handle with, here, the handles of its icons by type: a picture and its mask in each of three sizes, 32 x 32 ('ICN#', 'icl4', 'icl8'),
// 16 x 16 ('ics#', 'ics4', 'ics8') and 16 x 12 ('icm#', 'icm4', 'icm8'). The '#' icon has the size's mask after its picture.
struct Kind {
    uint32_t type;
    int width, height, depth;
    uint32_t selector;  // IconSelectorValue
};
const Kind kKinds[] = {{'icl8', 32, 32, 8, 4},      {'icl4', 32, 32, 4, 2},      {'ICN#', 32, 32, 1, 1},      {'ics8', 16, 16, 8, 0x400},  {'ics4', 16, 16, 4, 0x200},
                       {'ics#', 16, 16, 1, 0x100},  {'icm8', 16, 12, 8, 0x40000}, {'icm4', 16, 12, 4, 0x20000}, {'icm#', 16, 12, 1, 0x10000}};
std::unordered_map<GuestAddr, std::map<uint32_t, GuestAddr>> suites;

// The system's 256 colors (GetCTable(8)) and 16 colors, as RGB.
uint32_t systemColor(int depth, int index) {
    if (depth == 1) return index ? 0 : 0xFFFFFF;
    if (depth == 4) {
        static const uint32_t sixteen[16] = {0xFFFFFF, 0xFCF305, 0xFF6402, 0xDD0806, 0xF20884, 0x4600A5, 0x0000D4, 0x02ABEA,
                                             0x1FB714, 0x006411, 0x562C05, 0x90713A, 0xC0C0C0, 0x808080, 0x404040, 0x000000};
        return sixteen[index & 15];
    }
    if (index < 215) {
        auto level = [](int i) { return uint32_t(255 - 51 * i); };
        return level(index / 36) << 16 | level(index / 6 % 6) << 8 | level(index % 6);
    }
    if (index == 255) return 0;
    static const uint32_t ramp[10] = {0xEE, 0xDD, 0xBB, 0xAA, 0x88, 0x77, 0x55, 0x44, 0x22, 0x11};
    const uint32_t v = ramp[(index - 215) % 10];
    switch ((index - 215) / 10) {
    case 0: return v << 16;
    case 1: return v << 8;
    case 2: return v;
    default: return v << 16 | v << 8 | v;
    }
}
const uint8_t *bytesOf(Call &c, GuestAddr handle, uint32_t atLeast) {
    const GuestAddr p = handle ? c.mem.read<uint32_t>(handle) : 0;
    return p && other(c, "_GetHandleSize", {handle}) >= atLeast ? c.mem.ptr<uint8_t>(p) : nullptr;
}
// The suite's picture for a rectangle that many points high. The transform's low byte 1 is disabled, 0x4000 selected.
CGImageRef suitePicture(Call &c, const std::map<uint32_t, GuestAddr> &suite, int height, uint32_t transform) {
    const int wanted = height >= 32 ? 32 : height > 12 ? 16 : 12;
    auto find = [&](bool rightSize) -> const Kind * {
        for (const Kind &k : kKinds)
            if (suite.count(k.type) && (k.height == wanted) == rightSize && bytesOf(c, suite.at(k.type), uint32_t(k.width * k.height * k.depth / 8))) return &k;
        return nullptr;
    };
    const Kind *kind = find(true);
    if (!kind) kind = find(false);
    if (!kind) return nullptr;
    const uint32_t masks[3] = {'ICN#', 'ics#', 'icm#'};
    const uint32_t plane = uint32_t(kind->width * kind->height / 8);
    auto maskIcon = suite.find(masks[kind->height == 32 ? 0 : kind->height == 16 ? 1 : 2]);
    const uint8_t *mask = maskIcon == suite.end() ? nullptr : bytesOf(c, maskIcon->second, plane * 2);
    const uint8_t *bits = bytesOf(c, suite.at(kind->type), 1);
    std::vector<uint32_t> pixels(size_t(kind->width * kind->height));
    for (int i = 0; i < kind->width * kind->height; i++) {
        const int index = kind->depth == 8 ? bits[i] : kind->depth == 4 ? bits[i / 2] >> (i & 1 ? 0 : 4) & 15 : bits[i / 8] >> (7 - i % 8) & 1;
        const bool shown = mask ? mask[plane + uint32_t(i / 8)] >> (7 - i % 8) & 1 : true;
        uint32_t rgb = systemColor(kind->depth, index);
        if (transform & 0x4000) rgb = rgb >> 1 & 0x7F7F7F;
        if (!shown) continue;
        const uint32_t alpha = (transform & 0xFF) == 1 ? 128 : 255;  // premultiplied
        pixels[size_t(i)] = alpha << 24 | (rgb >> 16 & 255) * alpha / 255 << 16 | (rgb >> 8 & 255) * alpha / 255 << 8 | (rgb & 255) * alpha / 255;
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels.data(), size_t(kind->width), size_t(kind->height), 8, size_t(kind->width) * 4, space,
                                                 uint32_t(kCGImageAlphaPremultipliedFirst) | uint32_t(kCGBitmapByteOrder32Host));
    CGImageRef picture = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    CGColorSpaceRelease(space);
    return picture;
}
// The icon in its own size or the rectangle's, whichever is smaller, placed by the alignment (0 fills the rectangle).
int32_t plotSuite(Call &c, GuestAddr r, uint32_t alignment, uint32_t transform, const std::map<uint32_t, GuestAddr> &suite) {
    const GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (!r || !port) return -50;
    int top = c.mem.read<int16_t>(r), left = c.mem.read<int16_t>(r + 2), bottom = c.mem.read<int16_t>(r + 4), right = c.mem.read<int16_t>(r + 6);
    CGImageRef picture = suitePicture(c, suite, bottom - top, transform);
    if (!picture) return -2580;  // noMaskFoundErr is -1000; this is noSuchIconErr
    if (alignment) {
        const int width = std::min(right - left, int(CGImageGetWidth(picture))), height = std::min(bottom - top, int(CGImageGetHeight(picture)));
        const uint32_t across = alignment & 12, down = alignment & 3;  // 1 centre, 2 top or left (4, 8 by 4s), 3 bottom or right
        if (across == 4) left += (right - left - width) / 2;
        if (across == 12) left = right - width;
        if (down == 1) top += (bottom - top - height) / 2;
        if (down == 3) top = bottom - height;
        right = left + width, bottom = top + height;
    }
    GuestAddr variable = c.heap.calloc(1, 4);
    other(c, "_QDBeginCGContext", {port, variable});
    if (auto context = (CGContextRef)c.rt.bridge().toHost(c.mem.read<uint32_t>(variable))) {
        if (right - left == int(CGImageGetWidth(picture))) CGContextSetInterpolationQuality(context, kCGInterpolationNone);
        CGContextDrawImage(context, CGRectMake(left, CGFloat(CGBitmapContextGetHeight(context)) - bottom, right - left, bottom - top), picture);
    }
    other(c, "_QDEndCGContext", {port, variable});
    c.heap.free(variable);
    CGImageRelease(picture);
    return 0;
}
std::map<uint32_t, GuestAddr> suiteFromResources(Call &c, int id, uint32_t selector) {
    std::map<uint32_t, GuestAddr> suite;
    for (const Kind &k : kKinds)
        if (selector & k.selector)
            if (GuestAddr h = other(c, "_GetResource", {k.type, uint32_t(id)})) suite[k.type] = h;
    return suite;
}
GuestAddr keepSuite(Call &c, std::map<uint32_t, GuestAddr> suite) {
    const GuestAddr handle = b32::appkit::newHandleOfSize(c, 40);
    suites[handle] = std::move(suite);
    return handle;
}
constexpr uint32_t kAllAvailableData = 0xFFFFFFFF;

}  // namespace

// OSErr GetIconSuite(IconSuiteRef *, SInt16 id, IconSelectorValue), NewIconSuite(IconSuiteRef *), AddIconToSuite(Handle, IconSuiteRef, ResType),
// GetIconFromSuite(Handle *, IconSuiteRef, ResType), DisposeIconSuite(IconSuiteRef, Boolean disposeData), IconFamilyToIconSuite(IconFamilyHandle,
// IconSelectorValue, IconSuiteRef *).
B32_THUNK(_GetIconSuite) {
    GuestAddr out = c.args.ptr();
    const int id = int16_t(c.args.u32());
    auto suite = suiteFromResources(c, id, c.args.u32());
    const bool found = !suite.empty();
    if (out) c.mem.write<uint32_t>(out, found ? keepSuite(c, std::move(suite)) : 0);
    c.ret(found ? 0u : uint32_t(int32_t(resNotFound)));
}
B32_THUNK(_NewIconSuite) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, keepSuite(c, {}));
    c.ret(0);
}
B32_THUNK(_AddIconToSuite) {
    const GuestAddr data = c.args.ptr(), suite = c.args.ptr();
    const uint32_t type = c.args.u32();
    if (!suites.count(suite)) return c.ret(uint32_t(-50));
    suites[suite][type] = data;
    c.ret(0);
}
B32_THUNK(_GetIconFromSuite) {
    const GuestAddr out = c.args.ptr(), suite = c.args.ptr();
    const uint32_t type = c.args.u32();
    const GuestAddr found = suites.count(suite) && suites[suite].count(type) ? suites[suite][type] : 0;
    if (out) c.mem.write<uint32_t>(out, found);
    c.ret(found ? 0u : uint32_t(-50));
}
B32_THUNK(_DisposeIconSuite) {
    const GuestAddr suite = c.args.ptr();
    suites.erase(suite);  // the icons themselves are resources here, which the resource file keeps
    c.ret(0);
}
B32_THUNK(_IconFamilyToIconSuite) {
    const GuestAddr family = c.args.ptr();
    const uint32_t selector = c.args.u32();
    const GuestAddr out = c.args.ptr();
    std::map<uint32_t, GuestAddr> suite;
    const uint32_t size = family ? other(c, "_GetHandleSize", {family}) : 0;
    std::string bytes = size >= 8 ? std::string(c.mem.ptr<char>(c.mem.read<uint32_t>(family)), size) : std::string();
    auto be = [&](size_t at) { return uint32_t(uint8_t(bytes[at])) << 24 | uint32_t(uint8_t(bytes[at + 1])) << 16 | uint32_t(uint8_t(bytes[at + 2])) << 8 | uint8_t(bytes[at + 3]); };
    for (size_t at = 8; at + 8 <= bytes.size();) {
        const uint32_t type = be(at), length = be(at + 4);
        if (length < 8 || at + length > bytes.size()) break;
        for (const Kind &k : kKinds)
            if (k.type == type && (selector & k.selector)) {
                const GuestAddr h = b32::appkit::newHandleOfSize(c, length - 8);
                c.mem.copyIn(c.mem.read<uint32_t>(h), bytes.data() + at + 8, length - 8);
                suite[type] = h;
            }
        at += length;
    }
    const bool found = !suite.empty();
    if (out) c.mem.write<uint32_t>(out, found ? keepSuite(c, std::move(suite)) : 0);
    c.ret(found ? 0u : uint32_t(-50));
}
// OSErr PlotIconSuite(const Rect *, IconAlignmentType, IconTransformType, IconSuiteRef), PlotIconID(const Rect *, IconAlignmentType, IconTransformType, SInt16
// id); void PlotIcon(const Rect *, Handle), an 'ICON' of 32 x 32 with no mask; Boolean PtInIconID(Point, const Rect *, IconAlignmentType, SInt16).
B32_THUNK(_PlotIconSuite) {
    const GuestAddr r = c.args.ptr();
    const uint32_t alignment = c.args.u32() & 0xFFFF, transform = c.args.u32() & 0xFFFF;
    const GuestAddr suite = c.args.ptr();
    if (!suites.count(suite)) return c.ret(uint32_t(-50));
    c.ret(uint32_t(plotSuite(c, r, alignment, transform, suites[suite])));
}
B32_THUNK(_PlotIconID) {
    const GuestAddr r = c.args.ptr();
    const uint32_t alignment = c.args.u32() & 0xFFFF, transform = c.args.u32() & 0xFFFF;
    c.ret(uint32_t(plotSuite(c, r, alignment, transform, suiteFromResources(c, int16_t(c.args.u32()), kAllAvailableData))));
}
B32_THUNK(_PlotIcon) {
    const GuestAddr r = c.args.ptr(), icon = c.args.ptr();
    if (icon) plotSuite(c, r, 0, 0, {{'ICN#', icon}});
}
B32_THUNK(_PtInIconID) {
    const uint32_t point = c.args.u32();
    c.ret(other(c, "_PtInRect", {point, c.args.ptr()}) & 0xff);
}

// --- Controls, menus and windows ---

// UInt16 GetControlHilite(ControlRef): 255 for a dimmed one. ControlVariant GetControlVariant(ControlRef).
B32_THUNK(_GetControlHilite) { c.ret(other(c, "_IsControlActive", {c.args.ptr()}) & 0xff ? 0 : 255); }
B32_THUNK(_GetControlVariant) { c.ret(0); }
// OSStatus InvalidateMenuItems(MenuRef, MenuItemIndex, ItemCount), UpdateInvalidMenuItems(MenuRef): AppKit draws a menu as it opens.
B32_THUNK(_InvalidateMenuItems) { c.ret(0); }
B32_THUNK(_UpdateInvalidMenuItems) { c.ret(0); }
// void InsertResMenu(MenuRef, ResType, MenuItemIndex after): AppendResMenu's.
B32_THUNK(_InsertResMenu) {
    const uint32_t menu = c.args.u32();
    other(c, "_AppendResMenu", {menu, c.args.u32()});
}
// UInt32 MenuEvent(const EventRecord *): AppKit chooses an item by its key before the program has the event.
B32_THUNK(_MenuEvent) { c.ret(0); }
// WindowRef NewWindow(...): NewCWindow's arguments. Boolean ResizeWindow(...) and long GrowWindow: AppKit resizes a window by its edges.
B32_THUNK(_NewWindow) {
    uint32_t a[8];
    for (uint32_t &v : a) v = c.args.u32();
    c.ret(other(c, "_NewCWindow", {a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]}));
}
B32_THUNK(_ResizeWindow) { c.ret(0); }
// A window title's path menu is AppKit's. OSStatus TrackWindowProxyDrag(WindowRef, Point): errUserWantsToDragWindow, and the program moves the window.
B32_THUNK(_IsWindowPathSelectClick) { c.ret(0); }
B32_THUNK(_WindowPathSelect) {
    c.args.ptr(), c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_TrackWindowProxyDrag) { c.ret(uint32_t(-5607)); }
// long DragGrayRgn(RgnHandle, Point start, const Rect *limit, const Rect *slop, short axis, DragGrayRgnUPP): how far the mouse went (v high, h low) until its
// button came up, within limit, or 0x80008000 outside slop. axis 1 keeps to h, 2 to v. No outline follows the mouse.
B32_THUNK(_DragGrayRgn) {
    c.args.ptr();
    const uint32_t start = c.args.u32();
    const GuestAddr limit = c.args.ptr(), slop = c.args.ptr();
    const int axis = int16_t(c.args.u32());
    const GuestAddr at = c.heap.calloc(1, 4);
    while (other(c, "_StillDown", {}) & 0xff) [NSThread sleepForTimeInterval:0.01];
    other(c, "_GetMouse", {at});
    int v = c.mem.read<int16_t>(at), h = c.mem.read<int16_t>(at + 2);
    c.heap.free(at);
    auto side = [&](GuestAddr r, uint32_t i) { return int(c.mem.read<int16_t>(r + i * 2)); };
    if (slop && (v < side(slop, 0) || h < side(slop, 1) || v >= side(slop, 2) || h >= side(slop, 3))) return c.ret(0x80008000);
    if (limit) v = std::clamp(v, side(limit, 0), std::max(side(limit, 0), side(limit, 2))), h = std::clamp(h, side(limit, 1), std::max(side(limit, 1), side(limit, 3)));
    int dv = v - int16_t(start & 0xFFFF), dh = h - int16_t(start >> 16);
    if (axis == 1) dv = 0;
    if (axis == 2) dh = 0;
    c.ret(uint32_t(uint16_t(dv)) << 16 | uint16_t(dh));
}
// Boolean GetColor(Point where, ConstStr255Param prompt, const RGBColor *in, RGBColor *out): the system's Colors panel, and the color it has when it closes.
B32_THUNK(_GetColor) {
    c.args.u32(), c.args.ptr();
    const GuestAddr in = c.args.ptr(), out = c.args.ptr();
    NSColorPanel *panel = NSColorPanel.sharedColorPanel;
    auto part = [&](uint32_t i) { return in ? c.mem.read<uint16_t>(in + i * 2) / 65535.0 : 0.0; };
    panel.color = [NSColor colorWithSRGBRed:part(0) green:part(1) blue:part(2) alpha:1];
    id closed = [NSNotificationCenter.defaultCenter addObserverForName:NSWindowWillCloseNotification object:panel queue:nil usingBlock:^(NSNotification *) { [NSApp stopModal]; }];
    [NSApp runModalForWindow:panel];
    [NSNotificationCenter.defaultCenter removeObserver:closed];
    NSColor *color = [panel.color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if (!out || !color) return c.ret(0);
    const double parts[3] = {color.redComponent, color.greenComponent, color.blueComponent};
    for (uint32_t i = 0; i < 3; i++) c.mem.write<uint16_t>(out + i * 2, uint16_t(std::lround(std::clamp(parts[i], 0.0, 1.0) * 65535)));
    c.ret(1);
}
// OSStatus CreateEditTextControl(WindowRef, const Rect *, CFStringRef, Boolean isPassword, Boolean useInlineInput, const ControlFontStyleRec *, ControlRef *).
B32_THUNK(_CreateEditTextControl) {
    const uint32_t window = c.args.u32(), bounds = c.args.u32(), text = c.args.u32(), password = c.args.u32();
    c.args.u32();
    const uint32_t style = c.args.u32();
    c.ret(other(c, "_CreateEditUnicodeTextControl", {window, bounds, text, password, style, c.args.u32()}));
}

// --- Themes and text ---

// OSStatus DrawThemePrimaryGroup(const Rect *, ThemeDrawState), DrawThemeSecondaryGroup: a gray outline. DrawThemeFocusRegion(RgnHandle, Boolean): not drawn.
B32_THUNK(_DrawThemePrimaryGroup) {
    const GuestAddr rect = c.args.ptr();
    b32::appkit::qdThemeFrame(c, rect, c.args.u32() == 1);
    c.ret(0);
}
B32_THUNK(_DrawThemeSecondaryGroup) {
    const GuestAddr rect = c.args.ptr();
    b32::appkit::qdThemeFrame(c, rect, c.args.u32() == 1);
    c.ret(0);
}
B32_THUNK(_DrawThemeFocusRegion) { c.ret(0); }
B32_THUNK(_IsThemeInColor) { c.ret(1); }
// OSStatus TruncateThemeText(CFMutableStringRef, ThemeFontID, ThemeDrawState, SInt16 width, TruncCode, Boolean *): the text cut to the width with an ellipsis at
// its end (0) or in its middle (0x4000).
B32_THUNK(_TruncateThemeText) {
    id text = c.rt.bridge().toHost(c.args.ptr());
    const uint32_t font = c.args.u32(), state = c.args.u32();
    const int width = int16_t(c.args.u32());
    const uint32_t where = c.args.u32() & 0xFFFF;
    const GuestAddr out = c.args.ptr(), size = c.heap.calloc(1, 4);
    if (out) c.mem.write<uint8_t>(out, 0);
    if ([text isKindOfClass:[NSMutableString class]]) {
        auto widthOf = [&](NSString *s) {
            other(c, "_GetThemeTextDimensions", {c.rt.bridge().toGuest(s), font, state, 0, size, 0});
            return int(c.mem.read<int16_t>(size + 2));
        };
        NSString *whole = [[text copy] autorelease], *cut = whole;
        for (NSUInteger keep = whole.length; keep > 0 && widthOf(cut) > width;) {
            keep--;
            const NSUInteger head = where == 0x4000 ? (keep + 1) / 2 : keep;
            cut = [NSString stringWithFormat:@"%@\u2026%@", [whole substringToIndex:head], [whole substringFromIndex:whole.length - (keep - head)]];
        }
        if (cut != whole) {
            [text setString:cut];
            if (out) c.mem.write<uint8_t>(out, 1);
        }
    }
    c.heap.free(size);
    c.ret(0);
}
// void StdText(short count, const void *text, Point numer, Point denom); short StdTxMeas(short count, const void *text, Point *numer, Point *denom, FontInfo *).
B32_THUNK(_StdText) {
    const uint32_t count = c.args.u32();
    other(c, "_DrawText", {c.args.ptr(), 0, count});
}
B32_THUNK(_StdTxMeas) {
    const uint32_t count = c.args.u32(), text = c.args.u32();
    c.args.ptr(), c.args.ptr();
    if (GuestAddr info = c.args.ptr()) other(c, "_GetFontInfo", {info});
    c.ret(other(c, "_TextWidth", {text, 0, count}));
}
// The system font's family and size (LowMem.h): 0 for systemFont at its usual size.
B32_THUNK(_LMGetSysFontFam) { c.ret(0); }
B32_THUNK(_LMGetSysFontSize) { c.ret(0); }
B32_THUNK(_LMSetSysFontFam) {}
B32_THUNK(_LMSetSysFontSize) {}
B32_THUNK(_LMSetLastSPExtra) {}
// Ptr P2CStr(StringPtr): a Pascal string made a C string where it is.
B32_THUNK(_P2CStr) {
    const GuestAddr at = c.args.ptr();
    if (at) {
        const uint8_t length = c.mem.read<uint8_t>(at);
        for (uint32_t i = 0; i < length; i++) c.mem.write<uint8_t>(at + i, c.mem.read<uint8_t>(at + i + 1));
        c.mem.write<uint8_t>(at + length, 0);
    }
    c.ret(at);
}
B32_THUNK(_SetFractEnable) {}
B32_THUNK(_LMGetFractEnable) { c.ret(0); }
B32_THUNK(_LMGetMainDevice) { c.ret(other(c, "_GetMainDevice", {})); }
B32_THUNK(_LMGetBootDrive) { c.ret(uint32_t(-1)); }
B32_THUNK(_IsPortRegionBeingDefined) { c.ret(0); }
B32_THUNK(_PortSize) {}
// void QDSetPatternOrigin(Point), QDGetPatternOrigin(Point *): kept, and patterns stay aligned to the port.
namespace {
uint32_t patternOrigin = 0;
}
B32_THUNK(_QDSetPatternOrigin) { patternOrigin = c.args.u32(); }
B32_THUNK(_QDGetPatternOrigin) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, patternOrigin);
}
// OSStatus PMSessionSetError(PMPrintSession, OSStatus).
B32_THUNK(_PMSessionSetError) { c.ret(0); }

// --- Resources ---

B32_THUNK(_Count1Types) { c.ret(uint32_t(Count1Types())); }
B32_THUNK(_Get1IndType) {
    const GuestAddr out = c.args.ptr();
    ResType type = 0;
    Get1IndType(&type, ResourceIndex(int16_t(c.args.u32())));
    if (out) c.mem.write<uint32_t>(out, type);
}
