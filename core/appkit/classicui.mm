// The Control Manager's NewControl and GetNewControl, the dialog calls that read a DialogRecord, and TextEdit, with
// their records in the program's memory, where it reads and writes them. Written for classic programs, whose classic
// mode (a CFM program's own dialogs and calls) is on the cfm branch; any program that calls these gets them. Cythera
// clones every control of a dialog
// with its own control definition, reading the ControlRecord's fields to do it, installs its own procedure for each
// user item, and runs dialogs from its own event loop through DialogSelect (the Cythera workspace's
// ghidra-cythera/all.c: FaceADialog, CloneControl, TDialog; its SYSTEMLESS-NOTES.md, 22-23 September). The layouts
// are Macintosh Toolbox Essentials' (1992) and QuickDraw's headers (Universal Interfaces), 68K-aligned.
//
// ControlRecord: nextControl 0, contrlOwner 4, contrlRect 8, contrlVis 16, contrlHilite 17, contrlValue 18,
// contrlMin 20, contrlMax 22, contrlDefProc 24, contrlData 28, contrlAction 32, contrlRfCon 36, contrlTitle 40
// (Str255); 296 bytes. A window's controls are listed from its WindowRecord's controlList (140). A control whose
// procID names a definition of the program's own ('CDEF' id 128 or more: procID 16 x id + variant) has that resource's
// handle as its contrlDefProc and is drawn, tested and set up by it, as CDEF(variant, control, message, param):
// drawCntl 0, testCntl 1, initCntl 3, dispCntl 4. Cythera's CDEFs are stubs it patches into JMP (4EF9) to MyCDEF,
// as its WDEFs. Standard ones (buttons, check boxes, radio buttons, scroll bars, pop-ups) are drawn here, plainly.
//
// DialogRecord: a WindowRecord (156 bytes), then items 156 (the item list), textH 160, editField 164 (the edit item's
// number - 1, or -1), editOpen 166, aDefItem 168. The item list is the 'DITL' resource's: a count - 1, then for each
// item its handle (4), rect (8), type (1; 0x80 disabled), and data (a length byte, padded to even). A control item's
// handle is its control; a text item's, a handle of its text; a user item's, the procedure that draws it,
// proc(dialog, item).
//
// TERec: destRect 0, viewRect 8, selRect 16, lineHeight 24, fontAscent 26, selPoint 28, selStart 32, selEnd 34,
// active 36, wordBreak 38, clickLoop 42, clickTime 46, clickLoc 50, caretTime 52, caretState 56, just 58,
// teLength 60, hText 62, txFont 74, txFace 76, txMode 78, txSize 80, inPort 82, nLines 94, lineStarts 96.

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/ClassicUI.h"
#include "core/appkit/Fonts.h"
#include "core/appkit/QuickDraw.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>

#include <algorithm>
#include <cmath>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

using namespace b32;

namespace b32::appkit {
void qdEraseRect(Call &c, int top, int left, int bottom, int right);
void qdDrawPicture(Call &c, GuestAddr picture, int top, int left, int bottom, int right);
void qdInvertRect(Call &c, int top, int left, int bottom, int right);
void qdDrawText(Call &c, const std::string &text);
void qdFrameRect(Call &c, int top, int left, int bottom, int right);
void qdPaintRect(Call &c, int top, int left, int bottom, int right);
void qdFrameRoundRect(Call &c, int top, int left, int bottom, int right, int ow, int oh);
void qdFrameOval(Call &c, int top, int left, int bottom, int right);
void qdPaintOval(Call &c, int top, int left, int bottom, int right);
void qdLine(Call &c, int h0, int v0, int h1, int v1);
int qdTextWidth(Call &c, const std::string &text);
void qdFontMetrics(Call &c, int &ascent, int &descent, int &leading);
void qdTextBox(Call &c, const std::string &text, int top, int left, int bottom, int right, int just, bool draw = true,
               int *bounds = nullptr);
}  // namespace b32::appkit

// Bridges into the other files' work, by plain functions (it lives in anonymous namespaces there): the pointer in
// the current port's coordinates (GetMouse), whether the button is down (StillDown), a picture drawn, a window's
// update region emptied (EndUpdate), the front window (FrontWindow).
void b32_getMouseLocal(b32::Call &c, b32::GuestAddr out);
bool b32_buttonDown(b32::Call &c);
void b32_localToGlobal(int &v, int &h);
void b32_drawPicture(b32::Call &c, b32::GuestAddr pic, b32::GuestAddr rect);
void b32_endUpdate(b32::Call &c, b32::GuestAddr window);
b32::GuestAddr b32_frontWindow(b32::Call &c);

namespace {

using b32::appkit::PortState;

// --- small helpers ----------------------------------------------------------------------------------

struct R {
    int top = 0, left = 0, bottom = 0, right = 0;
    bool contains(int v, int h) const { return v >= top && v < bottom && h >= left && h < right; }
};
R readR(GuestMemory &mem, GuestAddr at) {
    return {mem.read<int16_t>(at), mem.read<int16_t>(at + 2), mem.read<int16_t>(at + 4), mem.read<int16_t>(at + 6)};
}
void writeR(GuestMemory &mem, GuestAddr at, const R &r) {
    const int16_t v[4] = {int16_t(r.top), int16_t(r.left), int16_t(r.bottom), int16_t(r.right)};
    mem.writeArray<int16_t>(at, v, 4);
}
uint32_t packPoint(int v, int h) {
#if defined(B32_GUEST_BIG_ENDIAN)
    return uint32_t(uint16_t(v)) << 16 | uint16_t(h);
#else
    return uint32_t(uint16_t(h)) << 16 | uint16_t(v);
#endif
}
std::string pstring(GuestMemory &mem, GuestAddr p) { return p ? std::string(mem.ptr<char>(p + 1), mem.read<uint8_t>(p)) : std::string(); }
void writePascal(GuestMemory &mem, GuestAddr p, const std::string &s) {
    uint8_t n = uint8_t(std::min<size_t>(s.size(), 255));
    mem.write<uint8_t>(p, n);
    if (n) mem.copyIn(p + 1, s.data(), n);
}
GuestAddr newHandle(Call &c, uint32_t size) {
    GuestAddr h = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(h, c.heap.calloc(1, size ? size : 1));
    return h;
}
// A handle's bytes as a string, and replaced by a string (a new block of that size).
std::string handleText(Call &c, GuestAddr h) {
    GuestAddr b = h ? c.mem.read<uint32_t>(h) : 0;
    if (!b) return {};
    uint32_t n = c.heap.sizeOf(b);
    return std::string(c.mem.ptr<char>(b), n);
}
// Text handles keep their own length (the heap rounds a block up).
std::unordered_map<GuestAddr, uint32_t> textLengths;
std::string textOf(Call &c, GuestAddr h) {
    std::string s = handleText(c, h);
    auto it = textLengths.find(h);
    if (it != textLengths.end() && it->second <= s.size()) s.resize(it->second);
    return s;
}
void setText(Call &c, GuestAddr h, const std::string &s) {
    if (!h) return;
    GuestAddr b = c.heap.calloc(1, s.empty() ? 1 : uint32_t(s.size()));
    if (!s.empty()) c.mem.copyIn(b, s.data(), s.size());
    c.mem.write<uint32_t>(h, b);
    textLengths[h] = uint32_t(s.size());
}

// Draws in a port for the length of a scope, putting the current port back after.
struct InPort {
    Call &c;
    GuestAddr saved;
    InPort(Call &call, GuestAddr port) : c(call), saved(b32::appkit::currentQuickDrawPort()) {
        if (port) b32::appkit::setCurrentPort(c.rt, port);
    }
    ~InPort() { b32::appkit::setCurrentPort(c.rt, saved); }
};

// The program's definition behind a definition handle (its JMP stub's target), or 0.
GuestAddr definitionRoutine(GuestMemory &mem, GuestAddr handle) {
    GuestAddr code = handle ? mem.read<uint32_t>(handle) : 0;
    if (!code || mem.read<uint16_t>(code) != 0x4EF9) return 0;
    return mem.read<uint32_t>(code + 2);
}

// --- controls -------------------------------------------------------------------------------------

constexpr uint32_t kNextControl = 0, kOwner = 4, kRect = 8, kVis = 16, kHilite = 17, kValue = 18, kMin = 20, kMax = 22,
                   kDefProc = 24, kData = 28, kAction = 32, kRefCon = 36, kTitle = 40, kControlSize = 296;
constexpr uint32_t kControlList = 140;
constexpr int kDrawCntl = 0, kTestCntl = 1, kInitCntl = 3, kDispCntl = 4;
constexpr int kInButton = 10, kInCheckBox = 11;

struct Control {
    int procID = 0, variant = 0;
    bool own = false;  // drawn by the program's definition
    // Or by an event-based definition (CreateCustomControl, carbon_ui.mm): the classic messages as Carbon events.
    b32::appkit::ControlDefinition def;
    int32_t value = 0, minimum = 0, maximum = 0;  // its 32-bit values (the record keeps 16 bits)
    uint32_t command = 0;  // SetControlCommandID's
    // A bevel button's (procID 32-47): its picture (a PicHandle), where the picture goes (ControlButtonGraphicAlignment,
    // ControlDefinitions.h: centre 0, left 1, right 2, top 3, bottom 4, then the corners) and where its title goes
    // (ControlButtonTextPlacement: normally 0, right of the picture 1, left 2, below 3, above 4).
    GuestAddr picture = 0;
    int graphicAlignment = 0, textPlacement = 0;
    int16_t menuID = 0, titleWidth = 0;  // a pop-up menu's (NewControl's min and max)
    GuestAddr menu = 0;                  // the menu the program gave it instead
    std::string text;                    // a static text's (procID 288), and where it goes: 0 left, 1 centre, -1 right
    int just = 0;
    int32_t viewSize = 0;  // SetControlViewSize's: how much of a scroll bar's range shows, for the length of its thumb
    GuestAddr parent = 0;  // the view it was added to, in whose coordinates its rectangle is (classicSetParent)
};
std::unordered_map<GuestAddr, Control> controls;

GuestAddr ctlRec(Call &c, GuestAddr h) { return h ? c.mem.read<uint32_t>(h) : 0; }

uint32_t callControlDef(Call &c, GuestAddr ctl, int message, uint32_t param) {
    auto it = controls.find(ctl);
    if (it == controls.end() || !it->second.own) return 0;
    if (it->second.def) {
        b32::appkit::ControlDefinition def = it->second.def;  // a copy: the handler may make or dispose controls
        return def(c, ctl, message, param);
    }
    GuestAddr routine = definitionRoutine(c.mem, c.mem.read<uint32_t>(ctlRec(c, ctl) + kDefProc));
    if (!routine) return 0;
    return uint32_t(c.cpu.call(routine, {uint32_t(it->second.variant), ctl, uint32_t(message), param}));
}

// A control's kind (procID / 16) and variant, with the Appearance Manager's push buttons, check boxes and radio
// buttons (ControlDefinitions.h: kControlPushButtonProc 368, kControlCheckBoxProc 369, kControlRadioButtonProc 370,
// the auto-toggling 371 and 372, the push buttons with an icon 374 and 375) taken as System 7's (kind 0, variants 0,
// 1 and 2). Heat Stroke (REALbasic) makes them with NewControl in a NewCWindow window.
void classicKind(int procID, int &kind, int &variant) {
    kind = procID >> 4, variant = procID & 3;
    switch (procID) {
    case 368: case 374: case 375: kind = 0, variant = 0; break;
    case 369: case 371: kind = 0, variant = 1; break;
    case 370: case 372: kind = 0, variant = 2; break;
    case 384: case 386: kind = 1, variant = procID & 2; break;  // kControlScrollBarProc, kControlScrollBarLiveProc
    }
}
constexpr int kTriangleKind = 4;  // kControlTriangleProc 64 (65 to the left, 66 and 67 that toggle themselves)
constexpr int kProgressKind = 5, kLittleArrowsKind = 6;  // kControlProgressBarProc 80, kControlLittleArrowsProc 96
constexpr int kStaticTextKind = 18;  // kControlStaticTextProc 288
constexpr int kPopupKind = 63, kPopupButtonKind = 25;  // popupMenuProc 1008, kControlPopupButtonProc 400
bool isPopup(int kind) { return kind == kPopupKind || kind == kPopupButtonKind; }
constexpr int kMenuPart = 2;  // kControlMenuPart
constexpr int kUpPart = 20, kDownPart = 21;  // kControlUpButtonPart, kControlDownButtonPart
constexpr int kSliderKind = 3, kSeparatorKind = 9, kGroupBoxKind = 10, kImageWellKind = 11;  // kControlImageWellProc 176  // kControlSliderProc 48, kControlSeparatorLineProc 144, kControlGroupBoxTextTitleProc 160

// Draws with the port's foreground colour set to a grey, as the Appearance Manager's lines are.
template <typename F> void inGrey(F draw) {
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    b32::appkit::QDColor before = b32::appkit::portState(port).fore;
    b32::appkit::editPortState(port, [](b32::appkit::PortState &s) { s.fore = b32::appkit::QDColor{0x8888, 0x8888, 0x8888}; });
    draw();
    b32::appkit::editPortState(port, [&](b32::appkit::PortState &s) { s.fore = before; });
}

// Draws with the port's colours set, and set back after.
template <typename F> void inColors(uint16_t fore, uint16_t back, F draw) {
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    const b32::appkit::PortState before = b32::appkit::portState(port);
    b32::appkit::editPortState(port, [&](b32::appkit::PortState &s) {
        s.fore = b32::appkit::QDColor{fore, fore, fore}, s.back = b32::appkit::QDColor{back, back, back};
    });
    draw();
    b32::appkit::editPortState(port, [&](b32::appkit::PortState &s) { s.fore = before.fore, s.back = before.back; });
}

// A control's value (0), minimum (1) or maximum (2) in 32 bits: its record has 16, and the ends of those stand for a larger one.
int32_t wholeValue(Call &c, GuestAddr ctl, const Control &info, int which) {
    GuestAddr p = ctlRec(c, ctl);
    const int32_t kept = which == 0 ? info.value : which == 1 ? info.minimum : info.maximum;
    const int32_t v = c.mem.read<int16_t>(p + (which == 0 ? kValue : which == 1 ? kMin : kMax));
    return (v == 32767 && kept > v) || (v == -32768 && kept < v) ? kept : v;
}

// A scroll bar's parts, along its longer side from its start: an arrow at each end, the thumb between them (its length by the
// view size, else square) and the areas that move by a page before and after it. Without a range there is no thumb.
constexpr int kPageUpPart = 22, kPageDownPart = 23, kThumbPart = 129;  // kAppearancePartPageUpArea, ...PageDownArea, ...Indicator
struct ScrollBar {
    R r;
    bool vertical = false, live = false;
    int length = 0, arrow = 0, thumb = 0, thumbAt = 0;  // thumbAt from the bar's start; thumb 0 without one
    int64_t value = 0, min = 0, max = 0;
    int track() const { return length - 2 * arrow; }
    int along(int v, int h) const { return vertical ? v - r.top : h - r.left; }
    R part(int from, int to) const { return vertical ? R{r.top + from, r.left, r.top + to, r.right} : R{r.top, r.left + from, r.bottom, r.left + to}; }
    int hit(int v, int h) const {
        if (max <= min || !r.contains(v, h)) return 0;
        const int at = along(v, h);
        if (at < arrow) return kUpPart;
        if (at >= length - arrow) return kDownPart;
        if (!thumb) return 0;
        return at < thumbAt ? kPageUpPart : at >= thumbAt + thumb ? kPageDownPart : kThumbPart;
    }
    // The value with the thumb's start at a point along the bar.
    int64_t valueAt(int start) const {
        const int span = track() - thumb;
        if (span <= 0) return value;
        const int64_t from = std::clamp(start - arrow, 0, span);
        return min + (from * (max - min) + span / 2) / span;
    }
};
ScrollBar scrollBarOf(Call &c, GuestAddr ctl, const Control &info) {
    ScrollBar b;
    b.r = readR(c.mem, ctlRec(c, ctl) + kRect);
    const int height = b.r.bottom - b.r.top, width = b.r.right - b.r.left;
    b.vertical = height > width;
    b.live = info.procID == 386 || info.procID == 26;
    b.length = std::max(height, width);
    b.arrow = std::min(std::min(height, width), b.length / 2);
    b.value = wholeValue(c, ctl, info, 0), b.min = wholeValue(c, ctl, info, 1), b.max = wholeValue(c, ctl, info, 2);
    if (b.max <= b.min || b.track() < 12) return b;
    const int64_t range = b.max - b.min;
    int thumb = info.viewSize > 0 ? int(int64_t(b.track()) * info.viewSize / (range + info.viewSize)) : b.arrow;
    b.thumb = std::min(std::max(thumb, 12), b.track() - 2);
    b.thumbAt = b.arrow + int((std::clamp(b.value, b.min, b.max) - b.min) * (b.track() - b.thumb) / range);
    return b;
}
void drawScrollBar(Call &c, const ScrollBar &b, int hilite) {
    using namespace b32::appkit;
    const bool on = b.max > b.min && hilite != 255;
    inColors(0, 0xFFFF, [&] {
        const R &r = b.r;
        qdEraseRect(c, r.top, r.left, r.bottom, r.right);
        if (on) inColors(0xDDDD, 0xFFFF, [&] {
            const R t = b.part(b.arrow, b.length - b.arrow);
            qdPaintRect(c, t.top, t.left, t.bottom, t.right);
        });
        inColors(on ? 0x5555 : 0xBBBB, 0xFFFF, [&] {
            qdFrameRect(c, r.top, r.left, r.bottom, r.right);
            for (int end = 0; end < 2; end++) {
                const R a = end ? b.part(b.length - b.arrow, b.length) : b.part(0, b.arrow);
                qdFrameRect(c, a.top, a.left, a.bottom, a.right);
                const int v = (a.top + a.bottom) / 2, h = (a.left + a.right) / 2, half = std::max(1, b.arrow / 4);
                for (int i = 0; i <= half; i++) {  // the arrow, a row at a time from its point
                    const int at = end ? half / 2 - i : i - half / 2;
                    if (b.vertical) qdPaintRect(c, v + at, h - i, v + at + 1, h + i + 1);
                    else qdPaintRect(c, v - i, h + at, v + i + 1, h + at + 1);
                }
                if (hilite == (end ? kDownPart : kUpPart)) qdInvertRect(c, a.top + 1, a.left + 1, a.bottom - 1, a.right - 1);
            }
        });
        if (on && b.thumb) {
            const R t = b.part(b.thumbAt, b.thumbAt + b.thumb);
            inColors(hilite == kThumbPart ? 0x7777 : 0x9999, 0xFFFF, [&] { qdPaintRect(c, t.top + 1, t.left + 1, t.bottom - 1, t.right - 1); });
            inColors(0x5555, 0xFFFF, [&] { qdFrameRect(c, t.top, t.left, t.bottom, t.right); });
        }
    });
}

// Where a slider's thumb is centred, for its value; and the value for a point along it.
int sliderAt(const R &r, int value, int min, int max) {
    int span = r.right - r.left - 12;
    return r.left + 6 + (max > min && span > 0 ? (std::clamp(value, min, max) - min) * span / (max - min) : 0);
}
int sliderValue(const R &r, int h, int min, int max) {
    int span = r.right - r.left - 12;
    if (max <= min || span <= 0) return min;
    return min + (std::clamp(h - r.left - 6, 0, span) * (max - min) + span / 2) / span;
}

// A standard control drawn: a push button's rounded frame and centred title, a check box's or radio button's box or
// circle and title, a scroll bar (drawScrollBar), a slider's track and thumb, a separator's line, a group box's
// frame with its title in a gap at the top (neither erasing what lies inside), a progress bar filled up to its value,
// the little arrows' two halves, a pop-up's frame and title; dimmed (hilite 255) in grey.
void drawStandard(Call &c, GuestAddr ctl, const Control &info) {
    GuestAddr p = ctlRec(c, ctl);
    R r = readR(c.mem, p + kRect);
    int hilite = c.mem.read<uint8_t>(p + kHilite), value = c.mem.read<int16_t>(p + kValue);
    std::string title = pstring(c.mem, p + kTitle);
    int ascent, descent, leading;
    b32::appkit::qdFontMetrics(c, ascent, descent, leading);
    int kind, variant;
    classicKind(info.procID, kind, variant);
    if (kind != kSeparatorKind && kind != kGroupBoxKind && kind != kTriangleKind) b32::appkit::qdEraseRect(c, r.top, r.left, r.bottom, r.right);
    auto text = [&](int h, int baseline) {
        b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &s) { s.penH = int16_t(h), s.penV = int16_t(baseline); });
        b32::appkit::qdDrawText(c, title);
    };
    // A title wider than its button is cut off at the end (ECM's 16-point button named Untitled).
    auto fit = [&] {
        while (!title.empty() && b32::appkit::qdTextWidth(c, title) > r.right - r.left) title.pop_back();
    };
    int baseline = (r.top + r.bottom + ascent - descent) / 2;
    if (kind == 0 && variant == 0) {
        b32::appkit::qdFrameRoundRect(c, r.top, r.left, r.bottom, r.right, 16, 16);
        fit();
        text((r.left + r.right - b32::appkit::qdTextWidth(c, title)) / 2, baseline);
        if (hilite && hilite != 255) b32::appkit::qdInvertRect(c, r.top + 1, r.left + 2, r.bottom - 1, r.right - 2);
    } else if (kind == 0) {
        int box = std::min(12, r.bottom - r.top), top = (r.top + r.bottom - box) / 2;
        if (variant == 1) {
            b32::appkit::qdFrameRect(c, top, r.left + 2, top + box, r.left + 2 + box);
            if (value) {
                b32::appkit::qdLine(c, r.left + 2, top, r.left + 1 + box, top + box - 1);
                b32::appkit::qdLine(c, r.left + 1 + box, top, r.left + 2, top + box - 1);
            }
        } else {
            b32::appkit::qdFrameOval(c, top, r.left + 2, top + box, r.left + 2 + box);
            if (value) b32::appkit::qdPaintOval(c, top + 3, r.left + 5, top + box - 3, r.left + box - 1);
        }
        text(r.left + box + 6, baseline);
    } else if (kind == 1) {
        drawScrollBar(c, scrollBarOf(c, ctl, info), hilite);
    } else if (kind == kSliderKind) {
        int min = c.mem.read<int16_t>(p + kMin), max = c.mem.read<int16_t>(p + kMax), mid = (r.top + r.bottom) / 2;
        b32::appkit::qdFrameRoundRect(c, mid - 2, r.left + 4, mid + 3, r.right - 4, 4, 4);
        int at = sliderAt(r, value, min, max), half = std::min(6, (r.bottom - r.top) / 2);
        b32::appkit::qdEraseRect(c, mid - half, at - 5, mid + half, at + 6);
        b32::appkit::qdFrameRoundRect(c, mid - half, at - 5, mid + half, at + 6, 4, 4);
        if (hilite == 129) b32::appkit::qdInvertRect(c, mid - half + 1, at - 4, mid + half - 1, at + 5);
    } else if (kind == kImageWellKind) {  // a sunken frame with its picture centred, shrunk to fit when larger
        b32::appkit::qdFrameRect(c, r.top, r.left, r.bottom, r.right);
        GuestAddr block = info.picture ? c.mem.read<uint32_t>(info.picture) : 0;
        const uint8_t *pic = block ? c.mem.ptr<uint8_t>(block) : nullptr;
        int ph = pic ? int16_t(pic[6] << 8 | pic[7]) - int16_t(pic[2] << 8 | pic[3]) : 0,
            pw = pic ? int16_t(pic[8] << 8 | pic[9]) - int16_t(pic[4] << 8 | pic[5]) : 0;
        int iw = r.right - r.left - 4, ih = r.bottom - r.top - 4;
        if (pw > 0 && ph > 0 && iw > 0 && ih > 0) {
            if (pw > iw || ph > ih) {
                double k = std::min(double(iw) / pw, double(ih) / ph);
                pw = std::max(1, int(pw * k)), ph = std::max(1, int(ph * k));
            }
            int x = (r.left + r.right - pw) / 2, y = (r.top + r.bottom - ph) / 2;
            b32::appkit::qdDrawPicture(c, info.picture, y, x, y + ph, x + pw);
        }
    } else if (kind == kSeparatorKind) {
        inGrey([&] {
            if (r.right - r.left >= r.bottom - r.top) b32::appkit::qdLine(c, r.left, (r.top + r.bottom) / 2, r.right - 1, (r.top + r.bottom) / 2);
            else b32::appkit::qdLine(c, (r.left + r.right) / 2, r.top, (r.left + r.right) / 2, r.bottom - 1);
        });
    } else if (kind == kGroupBoxKind) {
        int lineV = title.empty() ? r.top : r.top + (ascent + descent) / 2;
        inGrey([&] { b32::appkit::qdFrameRect(c, lineV, r.left, r.bottom, r.right); });
        if (!title.empty()) {
            int width = b32::appkit::qdTextWidth(c, title);
            b32::appkit::qdEraseRect(c, r.top, r.left + 6, r.top + ascent + descent + 1, r.left + 14 + width);
            text(r.left + 10, r.top + ascent);
        }
    } else if (kind == 2) {  // a bevel button: its picture, its title and a frame over them; pressed, inverted
        int inTop = r.top + 2, inLeft = r.left + 2, inBottom = r.bottom - 2, inRight = r.right - 2;
        int textHeight = title.empty() ? 0 : ascent + descent + 2;
        if (info.picture) {
            GuestAddr block = c.mem.read<uint32_t>(info.picture);
            const uint8_t *pic = block ? c.mem.ptr<uint8_t>(block) : nullptr;
            int pw = 0, ph = 0;
            if (pic) ph = int16_t(pic[6] << 8 | pic[7]) - int16_t(pic[2] << 8 | pic[3]), pw = int16_t(pic[8] << 8 | pic[9]) - int16_t(pic[4] << 8 | pic[5]);
            int areaTop = inTop, areaBottom = inBottom;
            if (info.textPlacement == 3) areaBottom -= textHeight;
            else if (info.textPlacement == 4) areaTop += textHeight;
            int a = info.graphicAlignment;
            int x = (inLeft + inRight - pw) / 2, y = (areaTop + areaBottom - ph) / 2;
            if (a == 1 || a == 5 || a == 6) x = inLeft;
            if (a == 2 || a == 7 || a == 8) x = inRight - pw;
            if (a == 3 || a == 5 || a == 7) y = areaTop;
            if (a == 4 || a == 6 || a == 8) y = areaBottom - ph;
            if (pw > 0 && ph > 0) b32::appkit::qdDrawPicture(c, info.picture, y, x, y + ph, x + pw);
        }
        fit();
        if (!title.empty()) {
            int h = (r.left + r.right - b32::appkit::qdTextWidth(c, title)) / 2;
            if (info.picture && info.textPlacement == 3) text(h, inBottom - descent - 1);
            else if (info.picture && info.textPlacement == 4) text(h, inTop + ascent + 1);
            else text(h, baseline);
        }
        b32::appkit::qdFrameRect(c, r.top, r.left, r.bottom, r.right);
        if (hilite && hilite != 255) b32::appkit::qdInvertRect(c, r.top + 1, r.left + 1, r.bottom - 1, r.right - 1);
    } else if (kind == kProgressKind) {
        int min = c.mem.read<int16_t>(p + kMin), max = c.mem.read<int16_t>(p + kMax), span = r.right - r.left - 4;
        b32::appkit::qdFrameRect(c, r.top, r.left, r.bottom, r.right);
        if (max > min && span > 0)
            if (int filled = (std::clamp(value, min, max) - min) * span / (max - min))
                b32::appkit::qdPaintRect(c, r.top + 2, r.left + 2, r.bottom - 2, r.left + 2 + filled);
    } else if (kind == kTriangleKind) {  // filled in grey: it points down when open (value 1), else to the right, or the left for 65 and 67
        const int half = std::max(2, std::min(r.right - r.left, r.bottom - r.top) / 2 - 2), h = (r.left + r.right) / 2, v = (r.top + r.bottom) / 2;
        inGrey([&] {
            for (int i = 0; i <= half; i++) {
                if (value) b32::appkit::qdLine(c, h - half + i, v - half / 2 + i, h + half - i, v - half / 2 + i);
                else if (variant & 1) b32::appkit::qdLine(c, h + half / 2 - i, v - half + i, h + half / 2 - i, v + half - i);
                else b32::appkit::qdLine(c, h - half / 2 + i, v - half + i, h - half / 2 + i, v + half - i);
            }
        });
    } else if (kind == kLittleArrowsKind) {  // an arrow in each half, the pressed half inverted
        int mid = (r.top + r.bottom) / 2, centre = (r.left + r.right) / 2, half = std::max(1, std::min((r.right - r.left - 5) / 2, mid - r.top - 5));
        b32::appkit::qdFrameRoundRect(c, r.top, r.left, r.bottom, r.right, 6, 6);
        b32::appkit::qdLine(c, r.left, mid, r.right - 1, mid);
        int up = (r.top + mid - half) / 2, down = (mid + r.bottom + half) / 2;
        for (int i = 0; i <= half; i++) {
            b32::appkit::qdLine(c, centre - i, up + i, centre + i, up + i);
            b32::appkit::qdLine(c, centre - i, down - i, centre + i, down - i);
        }
        if (hilite == kUpPart) b32::appkit::qdInvertRect(c, r.top + 1, r.left + 1, mid, r.right - 1);
        if (hilite == kDownPart) b32::appkit::qdInvertRect(c, mid + 1, r.left + 1, r.bottom - 1, r.right - 1);
    } else if (isPopup(kind)) {  // its title, then a frame with the item chosen and an arrow
        // A width of -1 is the title's own, with room after it.
        const int box = r.left + (info.titleWidth >= 0 ? info.titleWidth : title.empty() ? 0 : std::min(r.right - r.left - 26, b32::appkit::qdTextWidth(c, title) + 6));
        if (info.titleWidth && !title.empty()) text(r.left, baseline);
        b32::appkit::qdFrameRoundRect(c, r.top, box, r.bottom, r.right, 6, 6);
        title = b32::appkit::menuItemTitle(info.menu ? info.menu : b32::appkit::menuWithID(c, info.menuID), value);
        while (!title.empty() && b32::appkit::qdTextWidth(c, title) > r.right - box - 24) title.pop_back();
        text(box + 7, baseline);
        const int h = r.right - 11, v = (r.top + r.bottom) / 2 - 2;
        for (int i = 0; i < 4; i++) b32::appkit::qdPaintRect(c, v + i, h - 3 + i, v + i + 1, h + 4 - i);
        if (hilite && hilite != 255) b32::appkit::qdInvertRect(c, r.top + 1, box + 1, r.bottom - 1, r.right - 1);
    } else if (kind == kStaticTextKind) {
        if (!info.text.empty()) b32::appkit::qdTextBox(c, info.text, r.top, r.left, r.bottom, r.right, info.just, true, nullptr);
    } else {  // anything else: a frame and the title
        b32::appkit::qdFrameRect(c, r.top, r.left, r.bottom, r.right);
        text(r.left + 6, baseline);
    }
}

// The port's origin moved to a control's parent view while the control is drawn or followed.
struct InParent {
    Call &c;
    GuestAddr owner = 0;
    int16_t v = 0, h = 0;
    InParent(Call &call, GuestAddr window, GuestAddr parent) : c(call) {
        int top = 0, left = 0;
        if (!parent || !b32::appkit::windowIsCompositing(window) || !b32::appkit::viewOriginInContent(parent, top, left)) return;
        owner = window;
        b32::appkit::editPortState(owner, [&](b32::appkit::PortState &s) { v = s.originV, h = s.originH, s.originV = int16_t(-top), s.originH = int16_t(-left); });
        b32::appkit::syncWindowPort(c.rt, owner);
    }
    ~InParent() {
        if (!owner) return;
        b32::appkit::editPortState(owner, [&](b32::appkit::PortState &s) { s.originV = v, s.originH = h; });
        b32::appkit::syncWindowPort(c.rt, owner);
    }
};
void drawControl(Call &c, GuestAddr ctl, int part = 0) {
    auto it = controls.find(ctl);
    GuestAddr p = ctlRec(c, ctl);
    if (it == controls.end() || !p || !c.mem.read<uint8_t>(p + kVis)) return;
    GuestAddr owner = c.mem.read<uint32_t>(p + kOwner);
    InPort in(c, owner);
    // In a compositing window a control is a view, drawn with none of the state the program left in the port: black on
    // white, the origin at 0,0 and no clip (REALbasic leaves its last view's, Atomic Combat's black background).
    bool view = b32::appkit::windowIsCompositing(owner);
    b32::appkit::PortState before;
    if (view) {
        before = b32::appkit::portState(owner);
        b32::appkit::editPortState(owner, [](b32::appkit::PortState &s) { s = b32::appkit::PortState{}; });
        b32::appkit::syncWindowPort(c.rt, owner);
    }
    {
        InParent placed(c, owner, it->second.parent);
        if (it->second.own) callControlDef(c, ctl, kDrawCntl, uint32_t(part));
        else drawStandard(c, ctl, it->second);
    }
    if (view) {
        b32::appkit::editPortState(owner, [&](b32::appkit::PortState &s) { s = before; });
        b32::appkit::syncWindowPort(c.rt, owner);
    }
}

// Which part of a control a point (its owner's local coordinates) is in: 0 for none, or a dimmed or hidden one.
int testControl(Call &c, GuestAddr ctl, int v, int h) {
    auto it = controls.find(ctl);
    GuestAddr p = ctlRec(c, ctl);
    if (it == controls.end() || !p || !c.mem.read<uint8_t>(p + kVis) || c.mem.read<uint8_t>(p + kHilite) == 255) return 0;
    if (it->second.own) return int(int16_t(callControlDef(c, ctl, kTestCntl, packPoint(v, h))));
    R r = readR(c.mem, p + kRect);
    if (!r.contains(v, h)) return 0;
    int kind, variant;
    classicKind(it->second.procID, kind, variant);
    if (kind == kSeparatorKind || kind == kGroupBoxKind || kind == kProgressKind) return 0;  // nothing to press: a click goes to what lies inside
    if (kind == kLittleArrowsKind) return v < (r.top + r.bottom) / 2 ? kUpPart : kDownPart;
    if (kind == 0) return variant == 0 ? kInButton : kInCheckBox;
    if (kind == 1) return scrollBarOf(c, ctl, it->second).hit(v, h);
    if (kind == kSliderKind) return 129;  // inThumb, kControlIndicatorPart
    if (isPopup(kind)) return kMenuPart;
    return kInButton;
}

GuestAddr newControl(Call &c, GuestAddr window, const R &rect, const std::string &title, bool visible, int value, int min, int max,
                     int procID, uint32_t refCon) {
    GuestAddr h = newHandle(c, kControlSize), p = ctlRec(c, h);
    c.mem.write<uint32_t>(p + kOwner, window);
    writeR(c.mem, p + kRect, rect);
    c.mem.write<uint8_t>(p + kVis, visible ? 255 : 0);
    c.mem.write<int16_t>(p + kValue, int16_t(value));
    c.mem.write<int16_t>(p + kMin, int16_t(min));
    c.mem.write<int16_t>(p + kMax, int16_t(max));
    c.mem.write<uint32_t>(p + kRefCon, refCon);
    writePascal(c.mem, p + kTitle, title);
    Control info{procID, procID & 15, false};
    int defID = procID >> 4;
    if (defID >= 128)
        if (GuestAddr def = b32::appkit::guestResource(c, 'CDEF', int16_t(defID)); def && definitionRoutine(c.mem, def)) {
            c.mem.write<uint32_t>(p + kDefProc, def);
            info.own = true;
        }
    int kind = 0, variant = 0;
    classicKind(procID, kind, variant);
    if (!info.own && isPopup(kind)) {  // the menu's id and the title's width came as the minimum and maximum
        info.menuID = int16_t(min), info.titleWidth = int16_t(std::max(-1, max));
        // -12345 is no menu yet: the program gives the control one (VISE X's pop-ups).
        info.minimum = 1, info.maximum = info.menuID == -12345 ? 0 : b32::appkit::menuItemCount(b32::appkit::menuWithID(c, info.menuID));
        // No item chosen in a menu with none: REALbasic's PopupMenu reads the item at the value less 1, and with 1 here an
        // empty menu's text was an out of bounds error (Turing Time's "Create a new Machine").
        info.value = std::min(1, info.maximum);
        c.mem.write<int16_t>(p + kValue, int16_t(info.value));
        c.mem.write<int16_t>(p + kMin, 1);
        c.mem.write<int16_t>(p + kMax, int16_t(info.maximum));
    }
    static const bool trace = getenv("B32_TRACE_WINDOWS") != nullptr;
    if (trace) log("control procID %d '%s': %s", procID, title.c_str(), info.own ? "the program's CDEF" : "standard");
    controls[h] = info;
    if (window) {  // first in the window's list, as NewControl put it
        c.mem.write<uint32_t>(p + kNextControl, c.mem.read<uint32_t>(window + kControlList));
        c.mem.write<uint32_t>(window + kControlList, h);
    }
    if (info.own) {
        InPort in(c, window);
        callControlDef(c, h, kInitCntl, 0);
    }
    if (visible) drawControl(c, h);
    return h;
}


void eraseControl(Call &c, GuestAddr ctl) {
    GuestAddr p = ctlRec(c, ctl);
    if (!p) return;
    InPort in(c, c.mem.read<uint32_t>(p + kOwner));
    R r = readR(c.mem, p + kRect);
    b32::appkit::qdEraseRect(c, r.top, r.left, r.bottom, r.right);
}

// The current point of the mouse in the current port's coordinates.
void mouseLocal(Call &c, int &v, int &h) {
    GuestAddr pt = c.heap.calloc(1, 4);
    // GetMouse's work: the guest's own call isn't reachable from here, so the pointer's global place less the port's.
    b32_getMouseLocal(c, pt);
    v = c.mem.read<int16_t>(pt), h = c.mem.read<int16_t>(pt + 2);
    c.heap.free(pt);
}

// TrackControl's work: the part hilited while the button is held over it (the action procedure called, for a part
// other than the thumb), unhilited after; the part if the button came up over it.
int trackControl(Call &c, GuestAddr ctl, int v, int h, GuestAddr action) {
    GuestAddr p = ctlRec(c, ctl);
    int part = testControl(c, ctl, v, h);
    if (!part || !p) return 0;
    GuestAddr owner = c.mem.read<uint32_t>(p + kOwner);
    InPort in(c, owner);
    InParent placed(c, owner, controls.count(ctl) ? controls[ctl].parent : 0);
    if (action == 0xFFFFFFFFu) action = c.mem.read<uint32_t>(p + kAction);
    int now = part;
    c.mem.write<uint8_t>(p + kHilite, uint8_t(part));
    drawControl(c, ctl, part);
    int kind = 0, variant = 0;
    if (auto it = controls.find(ctl); it != controls.end() && !it->second.own) classicKind(it->second.procID, kind, variant);
    if (isPopup(kind)) {  // the menu over the control with its item on it; the control has the value of the one chosen
        const Control info = controls[ctl];
        const R r = readR(c.mem, p + kRect);
        const int value = c.mem.read<int16_t>(p + kValue);
        int top = r.top + 2, left = r.left + std::max<int>(0, info.titleWidth) + 2;
        b32_localToGlobal(top, left);
        const int chosen = b32::appkit::popUpMenu(info.menu ? info.menu : b32::appkit::menuWithID(c, info.menuID), top, left, value);
        if (!controls.count(ctl)) return 0;
        if (chosen) b32::appkit::classicSetControlValue(c, ctl, 0, chosen);
        c.mem.write<uint8_t>(p + kHilite, 0);
        drawControl(c, ctl, 0);
        if (chosen && action) c.cpu.call(action, {ctl, uint32_t(part)});
        return chosen ? part : 0;
    }
    // A scroll bar's thumb follows the pointer from where it was pressed, and goes back when the pointer is far from the bar. A
    // live one's action routine hears each change, another's value is set when the button comes up. The arrows and page areas
    // call the action once, then again and again after a third of a second.
    const bool bar = kind == 1, thumb = bar && part == kThumbPart;
    const ScrollBar pressed = bar ? scrollBarOf(c, ctl, controls[ctl]) : ScrollBar{};
    const int grip = bar ? pressed.along(v, h) - pressed.thumbAt : 0;
    int64_t dragged = pressed.value;
    const double downAt = NSProcessInfo.processInfo.systemUptime;
    double nextAction = 0;
    auto setValue = [&](int64_t value) {
        b32::appkit::classicSetControlValue(c, ctl, 0, int32_t(value));
        drawControl(c, ctl, part);
    };
    for (int guard = 0; guard < 1000000 && b32_buttonDown(c); guard++) {
        int mv, mh;
        mouseLocal(c, mv, mh);
        if (thumb) {
            const R near{pressed.r.top - 40, pressed.r.left - 40, pressed.r.bottom + 40, pressed.r.right + 40};
            const int64_t value = near.contains(mv, mh) ? pressed.valueAt(pressed.along(mv, mh) - grip) : pressed.value;
            if (value != dragged) {
                dragged = value;
                setValue(value);
                if (action && pressed.live) c.cpu.call(action, {ctl, uint32_t(part)});
            }
            if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
            else usleep(10000);
            continue;
        }
        if (kind == kSliderKind) {  // the thumb follows the pointer; a live slider's action routine hears each change
            R r = readR(c.mem, p + kRect);
            int value = sliderValue(r, mh, c.mem.read<int16_t>(p + kMin), c.mem.read<int16_t>(p + kMax));
            if (value != c.mem.read<int16_t>(p + kValue)) {
                c.mem.write<int16_t>(p + kValue, int16_t(value));
                drawControl(c, ctl, part);
                if (action) c.cpu.call(action, {ctl, uint32_t(part)});
            }
            if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
            else usleep(10000);
            continue;
        }
        int over = testControl(c, ctl, mv, mh) == part ? part : 0;
        if (over != now) {
            now = over;
            c.mem.write<uint8_t>(p + kHilite, uint8_t(now));
            drawControl(c, ctl, now);
        }
        const double clock = NSProcessInfo.processInfo.systemUptime;
        if (now && action && part != 129 && (!bar || clock >= nextAction)) {
            c.cpu.call(action, {ctl, uint32_t(part)});
            nextAction = clock + 0.03;
            if (clock - downAt < 0.33) nextAction = downAt + 0.33;
        }
        if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        else usleep(10000);
    }
    if (kind == kSliderKind || thumb) now = part;
    else if (now && kind == 0 && variant != 0) {  // the auto-toggling check box and radio button (371, 372) set themselves
        int procID = controls.count(ctl) ? controls[ctl].procID : 0;
        if (procID == 371) c.mem.write<int16_t>(p + kValue, c.mem.read<int16_t>(p + kValue) ? 0 : 1);
        if (procID == 372) c.mem.write<int16_t>(p + kValue, 1);
    } else if (now && kind == kTriangleKind && (variant & 2)) {  // and the triangle (66, 67): Belle Nuit Subtitler's four sections
        b32::appkit::classicSetControlValue(c, ctl, 0, c.mem.read<int16_t>(p + kValue) ? 0 : 1);
    }
    c.mem.write<uint8_t>(p + kHilite, 0);
    drawControl(c, ctl, 0);
    return now;
}

// --- dialogs --------------------------------------------------------------------------------------

constexpr uint32_t kItems = 156, kTextH = 160, kEditField = 164, kADefItem = 168;
constexpr int kUserItem = 0, kCtrlItem = 4, kBtnCtrl = 0, kChkCtrl = 1, kRadCtrl = 2, kResCtrl = 3, kStatText = 8,
              kEditText = 16, kIconItem = 32, kPicItem = 64, kItemDisable = 128;

std::unordered_set<GuestAddr> dialogs;
std::string paramTexts[4];

struct Item {
    GuestAddr at;  // the item's entry in the list
    GuestAddr handle;
    R rect;
    int type;
    std::string data;
};
std::vector<Item> itemsOf(Call &c, GuestAddr dialog) {
    std::vector<Item> out;
    GuestAddr list = c.mem.read<uint32_t>(dialog + kItems);
    GuestAddr p = list ? c.mem.read<uint32_t>(list) : 0;
    if (!p) return out;
    int count = c.mem.read<int16_t>(p) + 1;
    GuestAddr at = p + 2;
    for (int i = 0; i < count && i < 1000; i++) {
        Item item;
        item.at = at;
        item.handle = c.mem.read<uint32_t>(at);
        item.rect = readR(c.mem, at + 4);
        item.type = c.mem.read<uint8_t>(at + 12);
        int len = c.mem.read<uint8_t>(at + 13);
        item.data = std::string(c.mem.ptr<char>(at + 14), size_t(len));
        out.push_back(item);
        at += 14 + uint32_t(len) + uint32_t(len & 1);
    }
    return out;
}
std::string substituted(const std::string &text) {
    std::string out;
    for (size_t i = 0; i < text.size(); i++)
        if (text[i] == '^' && i + 1 < text.size() && text[i + 1] >= '0' && text[i + 1] <= '3') out += paramTexts[text[++i] - '0'];
        else out += text[i];
    return out;
}

// --- TextEdit -------------------------------------------------------------------------------------

constexpr uint32_t kDest = 0, kView = 8, kLineHeight = 24, kFontAscent = 26, kSelStart = 32, kSelEnd = 34, kActive = 36,
                   kCaretState = 56, kJust = 58, kTELength = 60, kHText = 62, kTxFont = 74, kTxFace = 76, kTxSize = 80,
                   kInPort = 82, kNLines = 94, kTERecSize = 96 + 2 * 64;
std::unordered_set<GuestAddr> textEdits;

GuestAddr teRec(Call &c, GuestAddr te) { return te ? c.mem.read<uint32_t>(te) : 0; }
std::string teText(Call &c, GuestAddr te) { return textOf(c, c.mem.read<uint32_t>(teRec(c, te) + kHText)); }

// The text's lines within destRect's width: (start, length) each, broken at returns and between words.
std::vector<std::pair<int, int>> teLines(Call &c, GuestAddr te, const std::string &text) {
    R dest = readR(c.mem, teRec(c, te) + kDest);
    int width = std::max(1, dest.right - dest.left);
    std::vector<std::pair<int, int>> lines;
    size_t at = 0;
    while (at <= text.size()) {
        size_t end = text.find('\r', at);
        size_t paraEnd = end == std::string::npos ? text.size() : end;
        size_t start = at;
        while (true) {
            size_t fit = start, i = start;
            while (i < paraEnd) {
                size_t next = text.find(' ', i);
                next = next == std::string::npos || next > paraEnd ? paraEnd : next + 1;
                if (b32::appkit::qdTextWidth(c, text.substr(start, next - start)) > width && fit > start) break;
                fit = i = next;
            }
            if (fit == start) fit = paraEnd;
            lines.push_back({int(start), int(fit - start)});
            if (fit >= paraEnd) break;
            start = fit;
        }
        if (end == std::string::npos) break;
        at = end + 1;
    }
    return lines;
}
void teCaretPlace(Call &c, GuestAddr te, int offset, int &v, int &h) {
    GuestAddr p = teRec(c, te);
    std::string text = teText(c, te);
    R dest = readR(c.mem, p + kDest);
    int lineHeight = c.mem.read<int16_t>(p + kLineHeight);
    auto lines = teLines(c, te, text);
    for (size_t i = 0; i < lines.size(); i++)
        if (offset <= lines[i].first + lines[i].second || i + 1 == lines.size()) {
            v = dest.top + int(i) * lineHeight;
            h = dest.left + b32::appkit::qdTextWidth(c, text.substr(size_t(lines[i].first), size_t(std::max(0, offset - lines[i].first))));
            return;
        }
    v = dest.top, h = dest.left;
}
void teDrawCaret(Call &c, GuestAddr te) {
    GuestAddr p = teRec(c, te);
    int v, h;
    teCaretPlace(c, te, c.mem.read<int16_t>(p + kSelStart), v, h);
    b32::appkit::qdInvertRect(c, v, h, v + c.mem.read<int16_t>(p + kLineHeight), h + 1);
    c.mem.write<int16_t>(p + kCaretState, int16_t(c.mem.read<int16_t>(p + kCaretState) ^ 0xFF));
}
void teUpdate(Call &c, GuestAddr te) {
    GuestAddr p = teRec(c, te);
    InPort in(c, c.mem.read<uint32_t>(p + kInPort));
    R view = readR(c.mem, p + kView), dest = readR(c.mem, p + kDest);
    b32::appkit::qdEraseRect(c, view.top, view.left, view.bottom, view.right);
    std::string text = teText(c, te);
    int lineHeight = c.mem.read<int16_t>(p + kLineHeight), ascent = c.mem.read<int16_t>(p + kFontAscent);
    int just = c.mem.read<int16_t>(p + kJust);
    auto lines = teLines(c, te, text);
    for (size_t i = 0; i < lines.size(); i++) {
        std::string line = text.substr(size_t(lines[i].first), size_t(lines[i].second));
        while (!line.empty() && line.back() == '\r') line.pop_back();
        int w = b32::appkit::qdTextWidth(c, line);
        int h = just == 1 ? (dest.left + dest.right - w) / 2 : just == -1 ? dest.right - w : dest.left;
        b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &s) {
            s.penH = int16_t(h), s.penV = int16_t(dest.top + int(i) * lineHeight + ascent);
        });
        b32::appkit::qdDrawText(c, line);
    }
    c.mem.write<int16_t>(p + kNLines, int16_t(lines.size()));
    int start = c.mem.read<int16_t>(p + kSelStart), end = c.mem.read<int16_t>(p + kSelEnd);
    if (c.mem.read<int16_t>(p + kActive) && start != end) {  // the selection inverted, a line at a time
        for (size_t i = 0; i < lines.size(); i++) {
            int a = std::max(start, lines[i].first), b = std::min(end, lines[i].first + lines[i].second);
            if (a >= b) continue;
            int h0 = dest.left + b32::appkit::qdTextWidth(c, text.substr(size_t(lines[i].first), size_t(a - lines[i].first)));
            int h1 = dest.left + b32::appkit::qdTextWidth(c, text.substr(size_t(lines[i].first), size_t(b - lines[i].first)));
            int v = dest.top + int(i) * lineHeight;
            b32::appkit::qdInvertRect(c, v, h0, v + lineHeight, h1);
        }
    }
    c.mem.write<int16_t>(p + kCaretState, 0);
    if (c.mem.read<int16_t>(p + kActive) && start == end) teDrawCaret(c, te);
}
void teSetText(Call &c, GuestAddr te, const std::string &text) {
    GuestAddr p = teRec(c, te);
    setText(c, c.mem.read<uint32_t>(p + kHText), text);
    c.mem.write<int16_t>(p + kTELength, int16_t(text.size()));
    c.mem.write<int16_t>(p + kSelStart, int16_t(text.size()));
    c.mem.write<int16_t>(p + kSelEnd, int16_t(text.size()));
}
void teReplaceSelection(Call &c, GuestAddr te, const std::string &with) {
    GuestAddr p = teRec(c, te);
    std::string text = teText(c, te);
    int start = std::clamp<int>(c.mem.read<int16_t>(p + kSelStart), 0, int(text.size()));
    int end = std::clamp<int>(c.mem.read<int16_t>(p + kSelEnd), start, int(text.size()));
    text = text.substr(0, size_t(start)) + with + text.substr(size_t(end));
    setText(c, c.mem.read<uint32_t>(p + kHText), text);
    c.mem.write<int16_t>(p + kTELength, int16_t(text.size()));
    c.mem.write<int16_t>(p + kSelStart, int16_t(start + int(with.size())));
    c.mem.write<int16_t>(p + kSelEnd, int16_t(start + int(with.size())));
}
GuestAddr teNew(Call &c, const R &dest, const R &view) {
    GuestAddr te = newHandle(c, kTERecSize), p = teRec(c, te);
    writeR(c.mem, p + kDest, dest);
    writeR(c.mem, p + kView, view);
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    PortState st = b32::appkit::portState(port);
    int ascent, descent, leading;
    b32::appkit::qdFontMetrics(c, ascent, descent, leading);
    c.mem.write<int16_t>(p + kLineHeight, int16_t(ascent + descent + leading));
    c.mem.write<int16_t>(p + kFontAscent, int16_t(ascent));
    c.mem.write<int16_t>(p + kTxFont, st.textFont);
    c.mem.write<int16_t>(p + kTxFace, st.textFace);
    c.mem.write<int16_t>(p + kTxSize, st.textSize);
    c.mem.write<uint32_t>(p + kInPort, port);
    GuestAddr text = newHandle(c, 0);
    textLengths[text] = 0;
    c.mem.write<uint32_t>(p + kHText, text);
    textEdits.insert(te);
    return te;
}
// A key typed into a TERec: backspace (8) deletes, the arrows (28, 29) move the insertion point, anything else is put
// in place of the selection.
void teKey(Call &c, GuestAddr te, uint8_t key) {
    GuestAddr p = teRec(c, te);
    InPort in(c, c.mem.read<uint32_t>(p + kInPort));
    int start = c.mem.read<int16_t>(p + kSelStart), end = c.mem.read<int16_t>(p + kSelEnd);
    int length = c.mem.read<int16_t>(p + kTELength);
    if (key == 8) {
        if (start == end && start > 0) c.mem.write<int16_t>(p + kSelStart, int16_t(start - 1));
        teReplaceSelection(c, te, "");
    } else if (key == 28 || key == 29) {
        int at = key == 28 ? (start == end ? std::max(0, start - 1) : start) : (start == end ? std::min(length, end + 1) : end);
        c.mem.write<int16_t>(p + kSelStart, int16_t(at));
        c.mem.write<int16_t>(p + kSelEnd, int16_t(at));
    } else if (key >= 32 || key == 13) {
        teReplaceSelection(c, te, std::string(1, char(key)));
    }
    teUpdate(c, te);
}

// --- the dialog's own work ------------------------------------------------------------------------

void drawItem(Call &c, GuestAddr dialog, int number, const Item &item) {
    if (item.rect.left >= 8192) return;  // hidden (HideDialogItem moves it off by 16384)
    int type = item.type & 0x7F;
    if (type & kCtrlItem) {
        drawControl(c, item.handle);
        return;
    }
    switch (type) {
    case kStatText:
        b32::appkit::qdTextBox(c, substituted(textOf(c, item.handle)), item.rect.top, item.rect.left, item.rect.bottom, item.rect.right, 0);
        return;
    case kEditText: {
        b32::appkit::qdFrameRect(c, item.rect.top - 3, item.rect.left - 3, item.rect.bottom + 3, item.rect.right + 3);
        GuestAddr te = c.mem.read<uint32_t>(dialog + kTextH);
        if (te && c.mem.read<int16_t>(dialog + kEditField) == number - 1) teUpdate(c, te);
        else b32::appkit::qdTextBox(c, textOf(c, item.handle), item.rect.top, item.rect.left, item.rect.bottom, item.rect.right, 0);
        return;
    }
    case kPicItem: {
        if (item.data.size() >= 2) {
            int id = int16_t(uint8_t(item.data[0]) << 8 | uint8_t(item.data[1]));
            GuestAddr pic = b32::appkit::guestResource(c, 'PICT', int16_t(id));
            if (pic) {
                GuestAddr rect = c.heap.calloc(1, 8);
                writeR(c.mem, rect, item.rect);
                b32_drawPicture(c, pic, rect);
                c.heap.free(rect);
            }
        }
        return;
    }
    case kUserItem:
        if (item.handle) c.cpu.call(item.handle, {dialog, uint32_t(number)});
        return;
    default:
        return;
    }
}
void drawDialog(Call &c, GuestAddr dialog) {
    InPort in(c, dialog);
    auto items = itemsOf(c, dialog);
    for (size_t i = 0; i < items.size(); i++) drawItem(c, dialog, int(i) + 1, items[i]);
}

// An event for a dialog: true with the item it hits. Update events draw it; activate events show or hide its edit
// field's insertion point; a click goes to the control under it (tracked) or the edit field; keys to the edit field.
bool dialogEvent(Call &c, GuestAddr event, GuestAddr &dialog, int &itemHit) {
    int what = c.mem.read<int16_t>(event);
    uint32_t message = c.mem.read<uint32_t>(event + 2);
    if (what == 6 || what == 8) {  // update, activate
        dialog = message;
        if (!dialogs.count(dialog)) return false;
        if (what == 6) {
            drawDialog(c, dialog);
            b32_endUpdate(c, dialog);
        } else if (GuestAddr te = c.mem.read<uint32_t>(dialog + kTextH)) {
            GuestAddr p = teRec(c, te);
            c.mem.write<int16_t>(p + kActive, (c.mem.read<uint16_t>(event + 14) & 1) ? 1 : 0);
            if (c.mem.read<int16_t>(dialog + kEditField) >= 0) teUpdate(c, te);
        }
        return false;
    }
    dialog = b32_frontWindow(c);
    if (!dialogs.count(dialog)) return false;
    InPort in(c, dialog);
    auto items = itemsOf(c, dialog);
    if (what == 1) {  // mouseDown
        int v, h;
        mouseLocal(c, v, h);
        for (size_t i = 0; i < items.size(); i++) {
            const Item &item = items[i];
            if (!item.rect.contains(v, h)) continue;
            int type = item.type & 0x7F;
            bool enabled = !(item.type & kItemDisable);
            if (type & kCtrlItem) {
                if (trackControl(c, item.handle, v, h, 0xFFFFFFFFu) && enabled) return itemHit = int(i) + 1, true;
                return false;
            }
            if (type == kEditText) {
                GuestAddr te = c.mem.read<uint32_t>(dialog + kTextH);
                if (te && c.mem.read<int16_t>(dialog + kEditField) != int(i)) {
                    c.mem.write<int16_t>(dialog + kEditField, int16_t(i));
                    GuestAddr p = teRec(c, te);
                    writeR(c.mem, p + kDest, item.rect);
                    writeR(c.mem, p + kView, item.rect);
                    std::string text = textOf(c, item.handle);
                    teSetText(c, te, text);
                    teUpdate(c, te);
                }
            }
            if (enabled) return itemHit = int(i) + 1, true;
            return false;
        }
        return false;
    }
    if (what == 3 || what == 5) {  // keyDown, autoKey
        int field = c.mem.read<int16_t>(dialog + kEditField);
        GuestAddr te = c.mem.read<uint32_t>(dialog + kTextH);
        if (field < 0 || !te || size_t(field) >= items.size()) return false;
        teKey(c, te, uint8_t(message & 0xFF));
        setText(c, items[size_t(field)].handle, teText(c, te));
        if (!(items[size_t(field)].type & kItemDisable)) return itemHit = field + 1, true;
        return false;
    }
    if (what == 0) {  // null: the insertion point blinks
        GuestAddr te = c.mem.read<uint32_t>(dialog + kTextH);
        if (te && c.mem.read<int16_t>(dialog + kEditField) >= 0) {
            GuestAddr p = teRec(c, te);
            static uint32_t last = 0;
            uint32_t now = uint32_t(NSProcessInfo.processInfo.systemUptime * 60);
            if (c.mem.read<int16_t>(p + kActive) && now - last >= 30) {
                last = now;
                teDrawCaret(c, te);
            }
        }
    }
    return false;
}

}  // namespace


namespace b32::appkit {

const std::string &classicParamTextOf(int i) { return paramTexts[i & 3]; }
void classicParamText(const std::string texts[4]) {
    for (int i = 0; i < 4; i++) paramTexts[i] = texts[i];
}

// --- the Control Manager calls ---

GuestAddr classicNewDefinedControl(Call &c, GuestAddr window, int top, int left, int bottom, int right, bool visible, ControlDefinition def) {
    GuestAddr h = newControl(c, window, R{top, left, bottom, right}, "", false, 0, 0, 0, 0, 0);
    Control &info = controls[h];
    info.own = true;
    info.def = std::move(def);
    {
        InPort in(c, window);
        callControlDef(c, h, kInitCntl, 0);
    }
    if (visible) {
        c.mem.write<uint8_t>(ctlRec(c, h) + kVis, 255);
        drawControl(c, h);
    }
    return h;
}
bool classicIsControl(GuestAddr control) { return controls.count(control) != 0; }
// A classic pop-up's menu, by handle ('mhan', 'omrf') or ID ('mnid').
GuestAddr classicControlMenu(Call &c, GuestAddr control) {
    auto it = controls.find(control);
    int kind = 0, variant = 0;
    if (it != controls.end() && !it->second.own) classicKind(it->second.procID, kind, variant);
    if (!isPopup(kind)) return 0;
    return it->second.menu ? it->second.menu : it->second.menuID == -12345 ? 0 : b32::appkit::menuWithID(c, it->second.menuID);
}
bool classicControlMenuData(Call &c, GuestAddr control, uint32_t tag, GuestAddr data, uint32_t size, bool set) {
    auto it = controls.find(control);
    int kind = 0, variant = 0;
    if (it != controls.end() && !it->second.own) classicKind(it->second.procID, kind, variant);
    if (kind == kStaticTextKind && data && (tag == 'text' || tag == 'cfst' || tag == 'just')) {
        Control &info = it->second;
        if (tag == 'just') {
            if (!set) c.mem.write<int16_t>(data, int16_t(info.just));
            else info.just = c.mem.read<int16_t>(data);
        } else if (set) {
            if (tag == 'text') info.text.assign(c.mem.ptr<char>(data), size);
            else {
                NSData *roman = [(NSString *)c.rt.bridge().toHost(c.mem.read<uint32_t>(data)) dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
                info.text.assign(static_cast<const char *>(roman.bytes), roman.length);
            }
        } else if (tag == 'text') {
            c.mem.copyIn(data, info.text.data(), uint32_t(std::min<size_t>(size, info.text.size())));
        } else {
            NSString *text = [[NSString alloc] initWithBytes:info.text.data() length:info.text.size() encoding:NSMacOSRomanStringEncoding];
            c.mem.write<uint32_t>(data, c.rt.bridge().toGuest(text));
            [text release];
        }
        if (set) drawControl(c, control);
        return true;
    }
    if (!isPopup(kind) || !data || (tag != 'mhan' && tag != 'omrf' && tag != 'mnid')) return false;
    if (!set) {
        if (tag == 'mnid') c.mem.write<int16_t>(data, it->second.menuID);
        else c.mem.write<uint32_t>(data, classicControlMenu(c, control));
        return true;
    }
    if (tag == 'mnid') it->second.menuID = c.mem.read<int16_t>(data);
    else it->second.menu = c.mem.read<uint32_t>(data);
    const int count = b32::appkit::menuItemCount(classicControlMenu(c, control));
    it->second.maximum = count;
    if (const GuestAddr p = ctlRec(c, control)) {
        c.mem.write<int16_t>(p + kMax, int16_t(count));
        if (count && it->second.value < 1) it->second.value = 1, c.mem.write<int16_t>(p + kValue, 1);
    }
    drawControl(c, control);
    return true;
}
std::vector<GuestAddr> classicWindowControls(Call &c, GuestAddr window) {
    std::vector<GuestAddr> list;
    for (GuestAddr h = window ? c.mem.read<uint32_t>(window + kControlList) : 0; h && list.size() < 10000;
         h = c.mem.read<uint32_t>(ctlRec(c, h) + kNextControl))
        list.push_back(h);
    return list;
}
void classicDrawControl(Call &c, GuestAddr control) { drawControl(c, control); }
void drawClassicControlsIn(Call &c, GuestAddr window, int top, int left, int bottom, int right) {
    std::vector<GuestAddr> list;
    for (GuestAddr h = window ? c.mem.read<uint32_t>(window + kControlList) : 0; h && list.size() < 10000; h = c.mem.read<uint32_t>(ctlRec(c, h) + kNextControl)) {
        R r = readR(c.mem, ctlRec(c, h) + kRect);
        if (r.left < right && r.right > left && r.top < bottom && r.bottom > top) list.push_back(h);
    }
    for (auto it = list.rbegin(); it != list.rend(); ++it) drawControl(c, *it);
}
bool classicControlRect(Call &c, GuestAddr control, int &top, int &left, int &bottom, int &right) {
    GuestAddr p = controls.count(control) ? ctlRec(c, control) : 0;
    if (!p) return false;
    R r = readR(c.mem, p + kRect);
    top = r.top, left = r.left, bottom = r.bottom, right = r.right;
    return true;
}
void classicSetControlRect(Call &c, GuestAddr control, int top, int left, int bottom, int right) {
    if (GuestAddr p = controls.count(control) ? ctlRec(c, control) : 0) writeR(c.mem, p + kRect, R{top, left, bottom, right});
}
bool classicControlVisible(Call &c, GuestAddr control) {
    GuestAddr p = controls.count(control) ? ctlRec(c, control) : 0;
    return p && c.mem.read<uint8_t>(p + kVis);
}
void classicSetControlVisible(Call &c, GuestAddr control, bool visible) {
    GuestAddr p = controls.count(control) ? ctlRec(c, control) : 0;
    if (!p || bool(c.mem.read<uint8_t>(p + kVis)) == visible) return;
    c.mem.write<uint8_t>(p + kVis, visible ? 255 : 0);
    if (visible) drawControl(c, control);
}
int classicControlHilite(Call &c, GuestAddr control) {
    GuestAddr p = controls.count(control) ? ctlRec(c, control) : 0;
    return p ? c.mem.read<uint8_t>(p + kHilite) : 0;
}
void classicSetControlHilite(Call &c, GuestAddr control, int hilite) {
    if (GuestAddr p = controls.count(control) ? ctlRec(c, control) : 0) c.mem.write<uint8_t>(p + kHilite, uint8_t(hilite));
}
GuestAddr classicControlOwner(Call &c, GuestAddr control) {
    GuestAddr p = controls.count(control) ? ctlRec(c, control) : 0;
    return p ? c.mem.read<uint32_t>(p + kOwner) : 0;
}
// Values: 0 the value, 1 the minimum, 2 the maximum. A defined control keeps 32 bits; the record gets 16.
int32_t classicControlValue(Call &c, GuestAddr control, int which) {
    auto it = controls.find(control);
    GuestAddr p = it != controls.end() ? ctlRec(c, control) : 0;
    if (!p) return 0;
    if (it->second.def) return which == 0 ? it->second.value : which == 1 ? it->second.minimum : it->second.maximum;
    return wholeValue(c, control, it->second, which);
}
// SetControlViewSize's, for a scroll bar's thumb.
void classicSetControlViewSize(Call &c, GuestAddr control, int32_t size) {
    auto it = controls.find(control);
    if (it == controls.end() || it->second.viewSize == size) return;
    it->second.viewSize = size;
    drawControl(c, control);
}
void classicSetControlValue(Call &c, GuestAddr control, int which, int32_t value) {
    auto it = controls.find(control);
    GuestAddr p = it != controls.end() ? ctlRec(c, control) : 0;
    if (!p) return;
    (which == 0 ? it->second.value : which == 1 ? it->second.minimum : it->second.maximum) = value;
    c.mem.write<int16_t>(p + (which == 0 ? kValue : which == 1 ? kMin : kMax), int16_t(std::clamp<int32_t>(value, -32768, 32767)));
}
uint32_t classicControlCommand(GuestAddr control) {
    auto it = controls.find(control);
    return it == controls.end() ? 0 : it->second.command;
}
void classicSetControlCommand(GuestAddr control, uint32_t command) {
    if (auto it = controls.find(control); it != controls.end()) it->second.command = command;
}
uint32_t classicControlRefCon(Call &c, GuestAddr control) {
    GuestAddr p = controls.count(control) ? ctlRec(c, control) : 0;
    return p ? c.mem.read<uint32_t>(p + kRefCon) : 0;
}
// Out of its window's list, its definition told (dispCntl), and forgotten.
void classicDisposeControl(Call &c, GuestAddr control) {
    GuestAddr p = controls.count(control) ? ctlRec(c, control) : 0;
    if (!p) return;
    callControlDef(c, control, kDispCntl, 0);
    if (GuestAddr window = c.mem.read<uint32_t>(p + kOwner)) {
        GuestAddr link = window + kControlList;
        for (int guard = 0; guard < 10000; guard++) {
            GuestAddr h = c.mem.read<uint32_t>(link);
            if (!h) break;
            if (h == control) {
                c.mem.write<uint32_t>(link, c.mem.read<uint32_t>(p + kNextControl));
                break;
            }
            link = ctlRec(c, h) + kNextControl;
        }
    }
    controls.erase(control);
}

// --- the Dialog Manager calls ---

// DialogRef GetNewDialog(short id, void *storage, WindowRef behind): from 'DLOG' (bounds 0, procID 8, visible 10,
// goAway 12, refCon 14, itemsID 18, title 20) and its 'DITL', each control item made a control and each text item
// given a handle of its text.
// void ModalDialog(ModalFilterUPP, DialogItemIndex *itemHit): events taken until the filter, or the dialog's own
// handling (dialogEvent), says an item was hit; Return or Enter is the default item (1) when the filter doesn't take
// the key.
// void GetDialogItem(DialogRef, short item, short *type, Handle *, Rect *)
// void GetDialogItemText(Handle, Str255), SetDialogItemText(Handle, ConstStr255Param): the item redrawn.

}  // namespace b32::appkit

// --- calls Bridge32 had no Carbon version of -------------------------------------------------------

// ControlRef NewControl(WindowRef, const Rect *, ConstStr255Param title, Boolean visible, short value, short min,
// short max, short procID, long refCon)
B32_THUNK(_NewControl) {
    GuestAddr window = c.args.ptr(), rect = c.args.ptr(), title = c.args.ptr();
    bool visible = c.args.u32() & 0xFF;
    int value = int16_t(c.args.u32()), min = int16_t(c.args.u32()), max = int16_t(c.args.u32()), procID = int16_t(c.args.u32());
    uint32_t refCon = c.args.u32();
    if (getenv("B32_TRACE_WINDOWS")) {
        R at = readR(c.mem, rect);
        log("NewControl procID %d \"%s\" value %d (%d..%d) at %d,%d %dx%d of 0x%08x%s", procID, pstring(c.mem, title).c_str(), value, min, max,
            at.left, at.top, at.right - at.left, at.bottom - at.top, window, visible ? "" : ", hidden");
    }
    c.ret(newControl(c, window, readR(c.mem, rect), pstring(c.mem, title), visible, value, min, max, procID, refCon));
}
// OSStatus CreateScrollBarControl(WindowRef, const Rect *, SInt32 value, SInt32 min, SInt32 max, SInt32 viewSize,
// Boolean liveTracking, ControlActionUPP, ControlRef *out): a scroll bar (procID 16) with its action routine.
B32_THUNK(_CreateScrollBarControl) {
    GuestAddr window = c.args.ptr(), rect = c.args.ptr();
    int32_t value = c.args.i32(), min = c.args.i32(), max = c.args.i32();
    const int32_t shows = c.args.i32();
    c.args.u32();  // live tracking
    GuestAddr action = c.args.ptr(), out = c.args.ptr();
    if (const R at = readR(c.mem, rect); b32::appkit::createViewScrollBar(c, window, at.top, at.left, at.bottom, at.right, value, min, max, shows, action, out)) return;
    GuestAddr h = newControl(c, window, readR(c.mem, rect), "", true, value, min, max, 16, 0);
    c.mem.write<uint32_t>(ctlRec(c, h) + kAction, action);
    if (out) c.mem.write<uint32_t>(out, h);
    c.ret(0);
}
// OSErr CreateRootControl(WindowRef, ControlRef *out): controls here aren't embedded, so there's no root (0).
B32_THUNK(_CreateRootControl) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
// ControlRef GetNewControl(short id, WindowRef): from 'CNTL' (rect 0, value 8, visible 10, max 12, min 14, procID 16,
// refCon 18, title 22).
B32_THUNK(_GetNewControl) {
    int16_t id = int16_t(c.args.u32());
    GuestAddr window = c.args.ptr();
    GuestAddr res = b32::appkit::guestResource(c, 'CNTL', id);
    GuestAddr q = res ? c.mem.read<uint32_t>(res) : 0;
    if (!q) {
        if (getenv("B32_TRACE_WINDOWS")) log("GetNewControl(%d): no 'CNTL' %d in the resource chain (current file %d)", id, id, CurResFile());
        return c.ret(0);
    }
    // A Carbon window's control is an AppKit view (carbon_ui.mm), as Create...Control makes one.
    {
        R r = readR(c.mem, q);
        if (uint32_t made = b32::appkit::carbonControlFromResource(c, window, r.top, r.left, r.bottom, r.right, pstring(c.mem, q + 22),
                                                                   c.mem.read<int16_t>(q + 10) != 0, c.mem.read<int16_t>(q + 8),
                                                                   c.mem.read<int16_t>(q + 14), c.mem.read<int16_t>(q + 12),
                                                                   c.mem.read<int16_t>(q + 16), c.mem.read<uint32_t>(q + 18)))
            return c.ret(made);
    }
    c.ret(newControl(c, window, readR(c.mem, q), pstring(c.mem, q + 22), c.mem.read<int16_t>(q + 10) != 0, c.mem.read<int16_t>(q + 8),
                     c.mem.read<int16_t>(q + 14), c.mem.read<int16_t>(q + 12), c.mem.read<int16_t>(q + 16), c.mem.read<uint32_t>(q + 18)));
}
// void DrawControls(WindowRef): every visible control of the window, last made first, and its Carbon controls.
B32_THUNK(_DrawControls) {
    GuestAddr window = c.args.ptr();
    std::vector<GuestAddr> list;
    for (GuestAddr h = window ? c.mem.read<uint32_t>(window + kControlList) : 0; h && list.size() < 10000; h = c.mem.read<uint32_t>(ctlRec(c, h) + kNextControl))
        list.push_back(h);
    for (auto it = list.rbegin(); it != list.rend(); ++it) drawControl(c, *it);
    if (window) b32::appkit::drawCarbonControls(c, window);
}
// ControlPartCode FindControl(Point, WindowRef, ControlRef *): the visible, active control under the point (local).
B32_THUNK(_FindControl) {
    int16_t v, h;
    b32::appkit::splitPoint(c.args.u32(), v, h);
    GuestAddr window = c.args.ptr(), out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    for (GuestAddr ctl = window ? c.mem.read<uint32_t>(window + kControlList) : 0; ctl; ctl = c.mem.read<uint32_t>(ctlRec(c, ctl) + kNextControl)) {
        int part = testControl(c, ctl, v, h);
        if (part) {
            if (out) c.mem.write<uint32_t>(out, ctl);
            return c.ret(uint32_t(part));
        }
    }
    c.ret(0);
}
// ControlPartCode TestControl(ControlRef, Point), TrackControl(ControlRef, Point, ControlActionUPP). The point is in
// the port's coordinates, but in a compositing window in the view's, from the control's top left (Controls.h,
// TestControl), and REALbasic converts it so for both.
namespace {
void controlPoint(Call &c, GuestAddr ctl, uint32_t packed, int16_t &v, int16_t &h) {
    b32::appkit::splitPoint(packed, v, h);
    GuestAddr p = controls.count(ctl) ? ctlRec(c, ctl) : 0;
    if (!p || !b32::appkit::windowIsCompositing(c.mem.read<uint32_t>(p + kOwner))) return;
    R r = readR(c.mem, p + kRect);
    v = int16_t(v + r.top), h = int16_t(h + r.left);
}
}  // namespace
B32_THUNK(_TestControl) {
    GuestAddr ctl = c.args.ptr();
    int16_t v, h;
    controlPoint(c, ctl, c.args.u32(), v, h);
    c.ret(uint32_t(controls.count(ctl) ? testControl(c, ctl, v, h) : b32::appkit::paneHitTest(ctl, v, h)));
}
// The press followed in a control that is an AppKit view, until the button comes up: its part when that is inside it. A program that
// reads events itself is given the press, not the view (Praat's buttons did nothing).
static int trackView(Call &c, GuestAddr ctl, GuestAddr action) {
    const int part = b32::appkit::viewControlPart(c, ctl);
    if (part <= 0) return part < 0 ? 1 : 0;
    bool inside = true;
    b32::appkit::viewControlPressed(ctl, true);
    for (int guard = 0; guard < 1000000 && b32_buttonDown(c); guard++) {
        int v, h;
        mouseLocal(c, v, h);
        if (const bool now = b32::appkit::viewControlContains(ctl, v, h); now != inside) b32::appkit::viewControlPressed(ctl, inside = now);
        if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        else usleep(10000);
    }
    b32::appkit::viewControlPressed(ctl, false);
    if (!inside) return 0;
    b32::appkit::viewControlReleased(ctl);
    if (action && action != 0xFFFFFFFFu) c.cpu.call(action, {ctl, uint32_t(part)});
    return part;
}
B32_THUNK(_TrackControl) {
    GuestAddr ctl = c.args.ptr();
    int16_t v, h;
    controlPoint(c, ctl, c.args.u32(), v, h);
    GuestAddr action = c.args.ptr();
    int part = controls.count(ctl) ? trackControl(c, ctl, v, h, action) : trackView(c, ctl, action);
    if (part) b32::appkit::classicControlHit(c, ctl, part);
    if (getenv("B32_TRACE_WINDOWS")) {
        GuestAddr p = controls.count(ctl) ? ctlRec(c, ctl) : 0;
        log("TrackControl(%d,%d) on procID %d \"%s\": part %d", h, v, controls.count(ctl) ? controls[ctl].procID : -1,
            p ? pstring(c.mem, p + kTitle).c_str() : "", part);
    }
    c.ret(uint32_t(part));
}
// ControlPartCode HandleControlClick(ControlRef, Point, EventModifiers, ControlActionUPP): TrackControl's, the modifiers
// aside (MrBriscola, REALbasic, on its New Game button).
GuestAddr b32::appkit::classicSetParent(GuestAddr control, GuestAddr view) {
    auto it = controls.find(control);
    return it == controls.end() ? 0 : std::exchange(it->second.parent, view);
}
B32_THUNK(_HandleControlClick) {
    GuestAddr ctl = c.args.ptr();
    int16_t v, h;
    controlPoint(c, ctl, c.args.u32(), v, h);
    c.args.u32();  // modifiers
    GuestAddr action = c.args.ptr();
    int part = controls.count(ctl) ? trackControl(c, ctl, v, h, action) : trackView(c, ctl, action);
    if (part) b32::appkit::classicControlHit(c, ctl, part);
    if (getenv("B32_TRACE_WINDOWS")) {
        const GuestAddr p = controls.count(ctl) ? ctlRec(c, ctl) : 0;
        log("HandleControlClick(%d,%d) on 0x%08x, procID %d \"%s\": part %d", h, v, ctl, p ? controls[ctl].procID : -1,
            p ? pstring(c.mem, p + kTitle).c_str() : "", part);
    }
    c.ret(uint32_t(part));
}
// OSErr SetBevelButtonContentInfo(ControlRef, ControlButtonContentInfoPtr): ControlButtonContentInfo (Controls.h,
// mac68k alignment) is contentType (SInt16) 0, then the handle or resource number at 2. A picture by handle
// (kControlContentPictHandle 131) or by 'PICT' resource (kControlContentPictRes 3) is drawn; icons are not.
B32_THUNK(_SetBevelButtonContentInfo) {
    GuestAddr ctl = c.args.ptr(), info = c.args.ptr();
    auto it = controls.find(ctl);
    if (it == controls.end() || !info) return c.ret(uint32_t(-50));
    int type = c.mem.read<int16_t>(info);
    GuestAddr picture = 0;
    if (type == 131) picture = c.mem.read<uint32_t>(info + 2);
    else if (type == 3) picture = b32::appkit::guestResource(c, 'PICT', c.mem.read<int16_t>(info + 2));
    it->second.picture = picture;
    drawControl(c, ctl);
    c.ret(0);
}
// OSErr SetImageWellContentInfo(ControlRef, ControlButtonContentInfoPtr): an image well's picture, as a bevel
// button's (MrBriscola, REALbasic: its card pictures and flags).
B32_THUNK(_SetImageWellContentInfo) { thunk__SetBevelButtonContentInfo(c); }
// OSErr GetBevelButtonContentInfo / GetImageWellContentInfo(ControlRef, ControlButtonContentInfoPtr): the picture by
// handle (kControlContentPictHandle 131), or none (kControlContentTextOnly 0).
B32_THUNK(_GetBevelButtonContentInfo) {
    GuestAddr ctl = c.args.ptr(), info = c.args.ptr();
    auto it = controls.find(ctl);
    if (it == controls.end() || !info) return c.ret(uint32_t(-50));
    c.mem.write<int16_t>(info, int16_t(it->second.picture ? 131 : 0));
    c.mem.write<uint32_t>(info + 2, it->second.picture);
    c.ret(0);
}
B32_THUNK(_GetImageWellContentInfo) { thunk__GetBevelButtonContentInfo(c); }
// OSErr SetBevelButtonGraphicAlignment(ControlRef, ControlButtonGraphicAlignment, SInt16 hOffset, SInt16 vOffset)
B32_THUNK(_SetBevelButtonGraphicAlignment) {
    GuestAddr ctl = c.args.ptr();
    int alignment = int16_t(c.args.u32());
    auto it = controls.find(ctl);
    if (it == controls.end()) return c.ret(uint32_t(-50));
    it->second.graphicAlignment = alignment;
    c.ret(0);
}
// OSErr SetBevelButtonTextPlacement(ControlRef, ControlButtonTextPlacement)
B32_THUNK(_SetBevelButtonTextPlacement) {
    GuestAddr ctl = c.args.ptr();
    int placement = int16_t(c.args.u32());
    auto it = controls.find(ctl);
    if (it == controls.end()) return c.ret(uint32_t(-50));
    it->second.textPlacement = placement;
    c.ret(0);
}
// OSErr SetBevelButtonTextAlignment(ControlRef, ControlButtonTextAlignment, SInt16 hOffset): titles are centred here.
B32_THUNK(_SetBevelButtonTextAlignment) { c.ret(controls.count(c.args.ptr()) ? 0 : uint32_t(-50)); }
// OSErr SetBevelButtonMenuValue(ControlRef, SInt16) and GetBevelButtonMenuValue(ControlRef, MenuItemIndex *): a bevel
// button's menu isn't shown here; the item chosen is kept for the getter (MrBriscola asks).
namespace {
std::unordered_map<GuestAddr, int16_t> bevelMenuValues;
}
B32_THUNK(_SetBevelButtonMenuValue) {
    GuestAddr ctl = c.args.ptr();
    int16_t value = int16_t(c.args.u32());
    if (!controls.count(ctl)) return c.ret(uint32_t(-50));
    bevelMenuValues[ctl] = value;
    c.ret(0);
}
B32_THUNK(_GetBevelButtonMenuValue) {
    GuestAddr ctl = c.args.ptr(), out = c.args.ptr();
    if (!controls.count(ctl)) return c.ret(uint32_t(-50));
    if (out) c.mem.write<int16_t>(out, bevelMenuValues.count(ctl) ? bevelMenuValues[ctl] : 0);
    c.ret(0);
}
// void HiliteControl(ControlRef, ControlPartCode): 0 normal, 255 dimmed, a part hilited.
B32_THUNK(_HiliteControl) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    int part = int16_t(c.args.u32());
    if (b32::appkit::carbonHiliteControl(ctl, part)) return;  // a dialog's or a nib's control, a view
    if (!p || c.mem.read<uint8_t>(p + kHilite) == uint8_t(part)) return;
    c.mem.write<uint8_t>(p + kHilite, uint8_t(part));
    drawControl(c, ctl, part == 255 ? 0 : part);
}
// OSErr SetControlVisibility(ControlRef, Boolean visible, Boolean draw): a view shown or hidden, or a ControlRecord's
// visibility set, and drawn or erased when asked.
B32_THUNK(_SetControlVisibility) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    bool visible = c.args.u32() & 0xFF, draw = c.args.u32() & 0xFF;
    c.ret(0);
    if (b32::appkit::carbonSetControlHidden(ctl, !visible) || !p) return;
    bool was = c.mem.read<uint8_t>(p + kVis);
    c.mem.write<uint8_t>(p + kVis, visible ? 255 : 0);
    if (!draw || was == visible) return;
    if (visible) drawControl(c, ctl);
    else eraseControl(c, ctl);
}
B32_THUNK(_IdleControls) { c.args.ptr(); }
// void MoveControl(ControlRef, short h, short v), SizeControl(ControlRef, short w, short h): redrawn where it is.
// void MoveControl(ControlRef, SInt16 h, SInt16 v), SizeControl(ControlRef, SInt16 w, SInt16 h): a classic control's
// rectangle, or a Carbon control's frame. REALbasic makes a tab panel's tabs control at 10000,10000 and moves it into
// its window (Motor Pants!'s manager window), and left there, nothing on its page was drawn.
B32_THUNK(_MoveControl) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    int h = int16_t(c.args.u32()), v = int16_t(c.args.u32());
    if (getenv("B32_TRACE_WINDOWS")) log("MoveControl 0x%08x to %d,%d", ctl, h, v);
    if (b32::appkit::moveCarbonControl(ctl, h, v)) return;
    if (!p) return;
    bool visible = c.mem.read<uint8_t>(p + kVis);
    if (visible) eraseControl(c, ctl);
    R r = readR(c.mem, p + kRect);
    writeR(c.mem, p + kRect, {v, h, v + r.bottom - r.top, h + r.right - r.left});
    if (visible) drawControl(c, ctl);
}
B32_THUNK(_SizeControl) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    int w = int16_t(c.args.u32()), h = int16_t(c.args.u32());
    if (b32::appkit::sizeCarbonControl(ctl, w, h)) return;
    if (!p) return;
    bool visible = c.mem.read<uint8_t>(p + kVis);
    if (visible) eraseControl(c, ctl);
    R r = readR(c.mem, p + kRect);
    writeR(c.mem, p + kRect, {r.top, r.left, r.top + h, r.left + w});
    if (visible) drawControl(c, ctl);
}
// void GetControlTitle(ControlRef, Str255), SetControlTitle(ControlRef, ConstStr255Param)
B32_THUNK(_GetControlTitle) {
    GuestAddr p = ctlRec(c, c.args.ptr()), out = c.args.ptr();
    if (out) writePascal(c.mem, out, p ? pstring(c.mem, p + kTitle) : std::string());
}
B32_THUNK(_SetControlTitle) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl), in = c.args.ptr();
    if (!p) return;
    writePascal(c.mem, p + kTitle, pstring(c.mem, in));
    drawControl(c, ctl);
}
// SInt32 GetControlReference(ControlRef), void SetControlReference(ControlRef, SInt32), ControlActionUPP
// GetControlAction(ControlRef). A Carbon control (Create...Control) keeps its reference beside its view, having no
// record: the reference was lost, and Super Nisqually's mouse handler called through the 0 it got back.
B32_THUNK(_GetControlReference) {
    GuestAddr ctl = c.args.ptr();
    uint32_t refcon = 0;
    if (b32::appkit::carbonControlReference(ctl, refcon)) return c.ret(refcon);
    GuestAddr p = ctlRec(c, ctl);
    c.ret(p ? c.mem.read<uint32_t>(p + kRefCon) : 0);
}
B32_THUNK(_SetControlReference) {
    GuestAddr ctl = c.args.ptr();
    uint32_t v = c.args.u32();
    if (b32::appkit::setCarbonControlReference(ctl, v)) return;
    GuestAddr p = ctlRec(c, ctl);
    if (p) c.mem.write<uint32_t>(p + kRefCon, v);
}
// SetControlAction for a control NewControl made: the routine HandleControlClick calls when it is given -1. REALbasic gives it
// so for its sliders, and without it a slider's knob moved and the program's value did not (Color Schemes).
void b32::appkit::classicSetControlAction(Call &c, GuestAddr ctl, GuestAddr action) {
    if (GuestAddr p = ctlRec(c, ctl)) c.mem.write<uint32_t>(p + kAction, action);
}
B32_THUNK(_GetControlAction) {
    GuestAddr p = ctlRec(c, c.args.ptr());
    c.ret(p ? c.mem.read<uint32_t>(p + kAction) : 0);
}
// Boolean GetAuxiliaryControlRecord(ControlRef, AuxCtlHandle *): one shared record (acNext 0, acOwner 4, acCTable 8,
// acFlags 12, acReserved 14, acRefCon 18) with the standard control colours (ctSize 3: frame black, body white, text
// black, thumb white); a definition reads its colours there (Cythera's MyCDEF faulted on none).
B32_THUNK(_GetAuxiliaryControlRecord) {
    GuestAddr ctl = c.args.ptr(), out = c.args.ptr();
    static GuestAddr aux = 0;
    if (!aux) {
        aux = newHandle(c, 22);
        GuestAddr table = newHandle(c, 8 + 4 * 8), t = c.mem.read<uint32_t>(table);
        c.mem.write<int16_t>(t + 6, 3);
        const uint16_t colours[4][3] = {{0, 0, 0}, {0xFFFF, 0xFFFF, 0xFFFF}, {0, 0, 0}, {0xFFFF, 0xFFFF, 0xFFFF}};
        for (int i = 0; i < 4; i++) {
            c.mem.write<int16_t>(t + 8 + uint32_t(i) * 8, int16_t(i));
            for (int k = 0; k < 3; k++) c.mem.write<uint16_t>(t + 10 + uint32_t(i) * 8 + uint32_t(k) * 2, colours[i][k]);
        }
        c.mem.write<uint32_t>(c.mem.read<uint32_t>(aux) + 8, table);
    }
    c.mem.write<uint32_t>(c.mem.read<uint32_t>(aux) + 4, ctl);
    if (out) c.mem.write<uint32_t>(out, aux);
    c.ret(1);
}
// Boolean GetAuxWin(WindowRef, AuxWinHandle *): one shared record (awNext 0, awOwner 4, awCTable 8, dialogCItem 12,
// awFlags 16, awReserved 20, awRefCon 24) with the standard window colours (content white, frame black, text black,
// hilite black, title bar white); a window or control definition reads its colours there.
B32_THUNK(_GetAuxWin) {
    GuestAddr window = c.args.ptr(), out = c.args.ptr();
    static GuestAddr aux = 0;
    if (!aux) {
        aux = newHandle(c, 28);
        GuestAddr table = newHandle(c, 8 + 5 * 8), t = c.mem.read<uint32_t>(table);
        c.mem.write<int16_t>(t + 6, 4);
        const uint16_t colours[5] = {0xFFFF, 0, 0, 0, 0xFFFF};
        for (int i = 0; i < 5; i++) {
            c.mem.write<int16_t>(t + 8 + uint32_t(i) * 8, int16_t(i));
            for (int k = 0; k < 3; k++) c.mem.write<uint16_t>(t + 10 + uint32_t(i) * 8 + uint32_t(k) * 2, colours[i]);
        }
        c.mem.write<uint32_t>(c.mem.read<uint32_t>(aux) + 8, table);
    }
    c.mem.write<uint32_t>(c.mem.read<uint32_t>(aux) + 4, window);
    if (out) c.mem.write<uint32_t>(out, aux);
    c.ret(1);
}
// SInt8 HGetState(Handle), void HSetState(Handle, SInt8): handles never move or get purged here (state 0).
B32_THUNK(_HGetState) {
    c.args.ptr();
    c.ret(0);
}
// void HSetState(Handle, SInt8): handles here are never purged or moved, so there is no state to set.
B32_THUNK(_HSetState) {}
// void DrawDialog(DialogRef), UpdateDialog(DialogRef, RgnHandle)
B32_THUNK(_DrawDialog) { drawDialog(c, c.args.ptr()); }
B32_THUNK(_UpdateDialog) { drawDialog(c, c.args.ptr()); }
// Boolean IsDialogEvent(const EventRecord *): an event for a dialog of ours (the front one, or the window an update
// or activate event names).
B32_THUNK(_IsDialogEvent) {
    GuestAddr event = c.args.ptr();
    int what = c.mem.read<int16_t>(event);
    GuestAddr window = (what == 6 || what == 8) ? c.mem.read<uint32_t>(event + 2) : b32_frontWindow(c);
    c.ret(dialogs.count(window) || b32::appkit::isViewDialog(window) ? 1 : 0);
}
// Boolean DialogSelect(const EventRecord *, DialogRef *, DialogItemIndex *)
B32_THUNK(_DialogSelect) {
    GuestAddr event = c.args.ptr(), dialogOut = c.args.ptr(), itemOut = c.args.ptr();
    GuestAddr dialog = 0;
    int item = 0;
    bool hit;
    const int what = c.mem.read<int16_t>(event);
    const GuestAddr window = (what == 6 || what == 8) ? c.mem.read<uint32_t>(event + 2) : b32_frontWindow(c);
    if (b32::appkit::isViewDialog(window)) {
        dialog = window, item = what == 6 || what == 8 ? 0 : b32::appkit::takeViewDialogHit(window), hit = item != 0;
        if (what == 6) b32_endUpdate(c, window);
    } else {
        hit = dialogEvent(c, event, dialog, item);
    }
    if (dialogOut) c.mem.write<uint32_t>(dialogOut, dialog);
    if (itemOut) c.mem.write<int16_t>(itemOut, int16_t(item));
    c.ret(hit ? 1 : 0);
}
B32_THUNK(_DialogCut) { c.args.ptr(); }
B32_THUNK(_DialogCopy) { c.args.ptr(); }
B32_THUNK(_DialogPaste) { c.args.ptr(); }
B32_THUNK(_DialogDelete) { c.args.ptr(); }

// --- TextEdit ---

// TEHandle TENew(const Rect *dest, const Rect *view), TEStyleNew(...)
B32_THUNK(_TENew) {
    GuestAddr dest = c.args.ptr(), view = c.args.ptr();
    c.ret(teNew(c, readR(c.mem, dest), readR(c.mem, view)));
}
B32_THUNK(_TEStyleNew) {
    GuestAddr dest = c.args.ptr(), view = c.args.ptr();
    c.ret(teNew(c, readR(c.mem, dest), readR(c.mem, view)));
}
B32_THUNK(_TEDispose) { textEdits.erase(c.args.ptr()); }
// void TESetText(const void *, long, TEHandle); CharsHandle TEGetText(TEHandle)
B32_THUNK(_TESetText) {
    GuestAddr text = c.args.ptr();
    int32_t len = c.args.i32();
    GuestAddr te = c.args.ptr();
    if (!teRec(c, te)) return;
    teSetText(c, te, text && len > 0 ? std::string(c.mem.ptr<char>(text), size_t(len)) : std::string());
}
B32_THUNK(_TEGetText) {
    GuestAddr p = teRec(c, c.args.ptr());
    c.ret(p ? c.mem.read<uint32_t>(p + kHText) : 0);
}
// void TEKey(CharParameter, TEHandle), TEClick(Point, Boolean extend, TEHandle), TEUpdate(const Rect *, TEHandle)
B32_THUNK(_TEKey) {
    uint8_t key = uint8_t(c.args.u32() & 0xFF);
    GuestAddr te = c.args.ptr();
    if (teRec(c, te)) teKey(c, te, key);
}
namespace {
// The insertion point put at a point of the text (local coordinates), and the text drawn again.
void teClickAt(Call &c, GuestAddr te, int v, int h) {
    GuestAddr p = teRec(c, te);
    InPort in(c, c.mem.read<uint32_t>(p + kInPort));
    std::string text = teText(c, te);
    R dest = readR(c.mem, p + kDest);
    int lineHeight = std::max<int>(1, c.mem.read<int16_t>(p + kLineHeight));
    auto lines = teLines(c, te, text);
    size_t line = size_t(std::clamp((v - dest.top) / lineHeight, 0, int(lines.size()) - 1));
    int offset = lines.empty() ? 0 : lines[line].first + lines[line].second;
    if (!lines.empty())
        for (int k = 0; k <= lines[line].second; k++)
            if (dest.left + b32::appkit::qdTextWidth(c, text.substr(size_t(lines[line].first), size_t(k))) >= h) {
                offset = lines[line].first + k;
                break;
            }
    c.mem.write<int16_t>(p + kSelStart, int16_t(offset));
    c.mem.write<int16_t>(p + kSelEnd, int16_t(offset));
    teUpdate(c, te);
}
// The insertion point blinks, twice a second.
void teIdle(Call &c, GuestAddr te) {
    GuestAddr p = teRec(c, te);
    if (!p || !c.mem.read<int16_t>(p + kActive) || c.mem.read<int16_t>(p + kSelStart) != c.mem.read<int16_t>(p + kSelEnd)) return;
    uint32_t now = uint32_t(NSProcessInfo.processInfo.systemUptime * 60);
    if (now - c.mem.read<uint32_t>(p + 52) < 30) return;
    c.mem.write<uint32_t>(p + 52, now);
    InPort in(c, c.mem.read<uint32_t>(p + kInPort));
    teDrawCaret(c, te);
}
}  // namespace
B32_THUNK(_TEClick) {
    int16_t v, h;
    b32::appkit::splitPoint(c.args.u32(), v, h);
    c.args.u32();
    GuestAddr te = c.args.ptr();
    if (teRec(c, te)) teClickAt(c, te, v, h);
}
B32_THUNK(_TEUpdate) {
    c.args.ptr();
    GuestAddr te = c.args.ptr();
    if (teRec(c, te)) teUpdate(c, te);
}
B32_THUNK(_TEActivate) {
    GuestAddr te = c.args.ptr(), p = teRec(c, te);
    if (!p) return;
    c.mem.write<int16_t>(p + kActive, 1);
    teUpdate(c, te);
}
B32_THUNK(_TEDeactivate) {
    GuestAddr te = c.args.ptr(), p = teRec(c, te);
    if (!p) return;
    c.mem.write<int16_t>(p + kActive, 0);
    teUpdate(c, te);
}
// void TEIdle(TEHandle): the insertion point blinks, twice a second.
B32_THUNK(_TEIdle) {
    GuestAddr te = c.args.ptr();
    if (teRec(c, te)) teIdle(c, te);
}
// void TEInsert(const void *, long, TEHandle), TEStyleInsert(..., StScrpHandle, TEHandle), TEDelete(TEHandle)
B32_THUNK(_TEInsert) {
    GuestAddr text = c.args.ptr();
    int32_t len = c.args.i32();
    GuestAddr te = c.args.ptr();
    if (!teRec(c, te)) return;
    GuestAddr p = teRec(c, te);
    c.mem.write<int16_t>(p + kSelEnd, c.mem.read<int16_t>(p + kSelStart));
    teReplaceSelection(c, te, text && len > 0 ? std::string(c.mem.ptr<char>(text), size_t(len)) : std::string());
}
B32_THUNK(_TEStyleInsert) {
    GuestAddr text = c.args.ptr();
    int32_t len = c.args.i32();
    c.args.ptr();
    GuestAddr te = c.args.ptr();
    if (!teRec(c, te)) return;
    GuestAddr p = teRec(c, te);
    c.mem.write<int16_t>(p + kSelEnd, c.mem.read<int16_t>(p + kSelStart));
    teReplaceSelection(c, te, text && len > 0 ? std::string(c.mem.ptr<char>(text), size_t(len)) : std::string());
}
B32_THUNK(_TEDelete) {
    GuestAddr te = c.args.ptr();
    if (teRec(c, te)) teReplaceSelection(c, te, "");
}
// TextEdit's private scrap: void TECopy(TEHandle), TECut, TEPaste, OSErr TEFromScrap(void) (the clipboard's text into it), TEToScrap(void), Handle
// TEGetScrapHandle(void), long TEGetScrapLength(void), void TESetScrapLength(long).
namespace {
std::string teScrap;  // Mac Roman
GuestAddr teScrapHandle = 0;
std::string teSelected(Call &c, GuestAddr te) {
    const GuestAddr p = teRec(c, te);
    if (!p) return "";
    const std::string text = teText(c, te);
    const size_t from = std::min<size_t>(size_t(std::max<int>(0, c.mem.read<int16_t>(p + kSelStart))), text.size());
    const size_t to = std::min<size_t>(size_t(std::max<int>(0, c.mem.read<int16_t>(p + kSelEnd))), text.size());
    return to > from ? text.substr(from, to - from) : "";
}
}  // namespace
B32_THUNK(_TECopy) { teScrap = teSelected(c, c.args.ptr()); }
B32_THUNK(_TECut) {
    const GuestAddr te = c.args.ptr();
    teScrap = teSelected(c, te);
    if (teRec(c, te)) teReplaceSelection(c, te, "");
}
B32_THUNK(_TEPaste) {
    const GuestAddr te = c.args.ptr();
    if (teRec(c, te)) teReplaceSelection(c, te, teScrap);
}
B32_THUNK(_TEFromScrap) {
    NSString *string = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
    NSData *text = [[string stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"] dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    if (text) teScrap.assign(static_cast<const char *>(text.bytes), std::min<size_t>(text.length, 32000));  // a TextEdit record's most
    c.ret(0);
}
B32_THUNK(_TEToScrap) {
    NSString *string = [[[NSString alloc] initWithBytes:teScrap.data() length:teScrap.size() encoding:NSMacOSRomanStringEncoding] autorelease];
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:string ?: @"" forType:NSPasteboardTypeString];
    c.ret(0);
}
B32_THUNK(_TEGetScrapHandle) {
    if (!teScrapHandle) teScrapHandle = b32::appkit::newHandleOfSize(c, 0);
    b32::appkit::setHandleSize(c, teScrapHandle, uint32_t(teScrap.size()));
    if (!teScrap.empty()) c.mem.copyIn(c.mem.read<uint32_t>(teScrapHandle), teScrap.data(), uint32_t(teScrap.size()));
    c.ret(teScrapHandle);
}
B32_THUNK(_TEScrapHandle) { thunk__TEGetScrapHandle(c); }
B32_THUNK(_TEGetScrapLength) { c.ret(uint32_t(teScrap.size())); }
// void GetParamText(StringPtr, StringPtr, StringPtr, StringPtr): ParamText's four.
B32_THUNK(_GetParamText) {
    for (int i = 0; i < 4; i++)
        if (GuestAddr out = c.args.ptr()) {
            const std::string &text = b32::appkit::classicParamTextOf(i);
            c.mem.write<uint8_t>(out, uint8_t(std::min<size_t>(text.size(), 255)));
            c.mem.copyIn(out + 1, text.data(), uint32_t(std::min<size_t>(text.size(), 255)));
        }
}
B32_THUNK(_TESetScrapLength) { teScrap.resize(size_t(std::max(0, c.args.i32()))); }
B32_THUNK(_TECalText) { c.args.ptr(); }
// long TEGetHeight(long endLine, long startLine, TEHandle): lines counted from 1, as many as there are.
B32_THUNK(_TEGetHeight) {
    int32_t endLine = c.args.i32(), startLine = c.args.i32();
    GuestAddr te = c.args.ptr(), p = teRec(c, te);
    if (!p) return c.ret(0);
    int lines = std::max<int>(1, int(teLines(c, te, teText(c, te)).size()));
    int first = std::max(1, std::min(startLine, endLine)), last = std::min(lines, std::max(startLine, endLine));
    c.ret(uint32_t(std::max(0, last - first + 1) * std::max<int>(1, c.mem.read<int16_t>(p + kLineHeight))));
}
// void TEAutoView(Boolean, TEHandle): the view doesn't scroll by itself here.
// void TECustomHook(TEIntHook which, UniversalProcPtr *addr, TEHandle) (TextEdit.h): the program's procedure for part of
// TextEdit's work is not called here, so the text is drawn and measured in the usual way. The one it replaces is none.
B32_THUNK(_TECustomHook) {
    c.args.u32();
    if (GuestAddr address = c.args.ptr()) c.mem.write<uint32_t>(address, 0);
}
B32_THUNK(_TEAutoView) {
    c.args.u32();
    c.args.ptr();
}
// short TEFeatureFlag(short feature, short action, TEHandle): kept per record and returned, with no effect
// (teBitClear 0, teBitSet 1, teBitTest -1).
B32_THUNK(_TEFeatureFlag) {
    static std::unordered_map<GuestAddr, uint32_t> flags;
    int feature = int16_t(c.args.u32()), action = int16_t(c.args.u32());
    GuestAddr te = c.args.ptr();
    uint32_t &bits = flags[te];
    uint32_t bit = feature >= 0 && feature < 32 ? 1u << feature : 0;
    int before = (bits & bit) ? 1 : 0;
    if (action == 0) bits &= ~bit;
    else if (action == 1) bits |= bit;
    c.ret(uint32_t(before));
}
// Boolean TEContinuousStyle(short *mode, TextStyle *, TEHandle): the record's one style (font 0, face 2, size 4,
// colour 6), the same everywhere.
B32_THUNK(_TEContinuousStyle) {
    c.args.ptr();
    GuestAddr style = c.args.ptr(), p = teRec(c, c.args.ptr());
    if (!p) return c.ret(0);
    if (style) {
        c.mem.write<int16_t>(style, c.mem.read<int16_t>(p + kTxFont));
        c.mem.write<uint8_t>(style + 2, c.mem.read<uint8_t>(p + kTxFace));
        c.mem.write<uint8_t>(style + 3, 0);
        c.mem.write<int16_t>(style + 4, c.mem.read<int16_t>(p + kTxSize));
        for (uint32_t i = 0; i < 6; i += 2) c.mem.write<uint16_t>(style + 6 + i, 0);
    }
    c.ret(1);
}
// void TESetStyle(short mode, const TextStyle *, Boolean redraw, TEHandle): font, face and size (doFont 1, doFace 2,
// doSize 4) for the whole text; colour isn't kept.
B32_THUNK(_TESetStyle) {
    int mode = int16_t(c.args.u32());
    GuestAddr style = c.args.ptr();
    bool redraw = c.args.u32() & 0xFF;
    GuestAddr te = c.args.ptr(), p = teRec(c, te);
    if (!p || !style) return;
    if (mode & 1) c.mem.write<int16_t>(p + kTxFont, c.mem.read<int16_t>(style));
    if (mode & 2) c.mem.write<uint8_t>(p + kTxFace, c.mem.read<uint8_t>(style + 2));
    if (mode & 4) c.mem.write<int16_t>(p + kTxSize, c.mem.read<int16_t>(style + 4));
    if (redraw) teUpdate(c, te);
}
// StScrpHandle TEGetStyleScrapHandle(TEHandle): no style scrap (one style).
B32_THUNK(_TEGetStyleScrapHandle) {
    c.args.ptr();
    c.ret(0);
}
// --- MLTE (the Multilingual Text Editor), on the TextEdit above ---
// A TXNObject is a TERec handle, drawn in its window with the object's one font, size and style (MLTE kept styled
// runs; here the whole text has one). Kept text is Mac Roman, as TextEdit's.
namespace {
struct Txn {
    GuestAddr window = 0;
    int16_t font = 1, size = 12, face = 0;
    b32::appkit::QDColor color{0, 0, 0};  // MLTE's text has a color apart from the one the port draws in
};
std::unordered_map<GuestAddr, Txn> txns;
Txn *txnOf(Call &c, GuestAddr object) {
    auto it = txns.find(object);
    return it != txns.end() && teRec(c, object) ? &it->second : nullptr;
}
// Runs `work` with the object's window as the port and its font set there, then puts both back.
void inTxn(Call &c, GuestAddr object, const std::function<void()> &work) {
    Txn *t = txnOf(c, object);
    if (!t) return;
    InPort in(c, t->window);
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    PortState saved = b32::appkit::portState(port);
    b32::appkit::editPortState(port, [&](PortState &s) { s.textFont = t->font, s.textSize = t->size, s.textFace = t->face, s.fore = t->color; });
    int ascent, descent, leading;
    b32::appkit::qdFontMetrics(c, ascent, descent, leading);
    GuestAddr p = teRec(c, object);
    c.mem.write<int16_t>(p + kLineHeight, int16_t(ascent + descent + leading));
    c.mem.write<int16_t>(p + kFontAscent, int16_t(ascent));
    c.mem.write<uint32_t>(p + kInPort, t->window);
    work();
    b32::appkit::editPortState(port, [&](PortState &s) { s.textFont = saved.textFont, s.textSize = saved.textSize, s.textFace = saved.textFace, s.fore = saved.fore; });
}
void txnDraw(Call &c, GuestAddr object) { inTxn(c, object, [&] { teUpdate(c, object); }); }
std::string selectedText(Call &c, GuestAddr object) {
    GuestAddr p = teRec(c, object);
    std::string text = teText(c, object);
    int start = std::clamp<int>(c.mem.read<int16_t>(p + kSelStart), 0, int(text.size()));
    int end = std::clamp<int>(c.mem.read<int16_t>(p + kSelEnd), start, int(text.size()));
    return text.substr(size_t(start), size_t(end - start));
}
std::unordered_map<GuestAddr, GuestAddr> fontMenus;  // TXNFontMenuObject -> its MenuRef
GuestAddr nextFontMenu = 0x7A6E0001;
}  // namespace
// OSStatus TXNInitTextension(const TXNMacOSPreferredFontDescription[], ItemCount, TXNInitOptions), void
// TXNTerminateTextension(void)
B32_THUNK(_TXNInitTextension) { c.ret(0); }
B32_THUNK(_TXNTerminateTextension) {}
// OSStatus TXNNewObject(const FSSpec *, WindowRef, const Rect *frame, TXNFrameOptions, TXNFrameType, TXNFileType,
//                       TXNPermanentTextEncodingType, TXNObject *, TXNFrameID *, TXNObjectRefcon): an empty text in the
// frame (the window's port rect with none); no file is read.
B32_THUNK(_TXNNewObject) {
    c.args.ptr();
    GuestAddr window = c.args.ptr(), frame = c.args.ptr();
    for (int i = 0; i < 4; i++) c.args.u32();
    GuestAddr out = c.args.ptr(), frameID = c.args.ptr();
    R r = frame ? readR(c.mem, frame) : R{0, 0, 400, 600};
    GuestAddr object;
    {
        InPort in(c, window);
        object = teNew(c, r, r);
    }
    txns[object] = Txn{window};
    if (out) c.mem.write<uint32_t>(out, object);
    if (frameID) c.mem.write<uint32_t>(frameID, 1);
    c.ret(0);
}
// void TXNDeleteObject(TXNObject)
B32_THUNK(_TXNDeleteObject) {
    GuestAddr object = c.args.ptr();
    txns.erase(object);
    textEdits.erase(object);
}
// void TXNDraw(TXNObject, GWorldPtr): in the object's window (a GWorld given isn't drawn into).
B32_THUNK(_TXNDraw) { txnDraw(c, c.args.ptr()); }
// void TXNKeyDown(TXNObject, const EventRecord *): typed as TEKey. The character is the one the message's key code
// and the event's modifiers type on the current layout, as MLTE took it (Key Caps posts its keys with 'a' as the
// character), or the message's low byte where they type none (arrows, Return, Delete).
bool b32_hostKeyCharacter(uint16_t keyCode, uint16_t modifiers, uint8_t &out);
B32_THUNK(_TXNKeyDown) {
    GuestAddr object = c.args.ptr(), event = c.args.ptr();
    if (!event) return;
    uint32_t message = c.mem.read<uint32_t>(event + 2);
    uint8_t key = uint8_t(message & 0xFF);
    b32_hostKeyCharacter(uint16_t((message >> 8) & 0xFF), c.mem.read<uint16_t>(event + 14), key);
    inTxn(c, object, [&] { teKey(c, object, key); });
}
// void TXNClick(TXNObject, const EventRecord *): the insertion point where the pointer is (the event's point is global).
B32_THUNK(_TXNClick) {
    GuestAddr object = c.args.ptr();
    c.args.ptr();
    inTxn(c, object, [&] {
        static GuestAddr point = c.heap.calloc(1, 4);
        b32_getMouseLocal(c, point);
        teClickAt(c, object, c.mem.read<int16_t>(point), c.mem.read<int16_t>(point + 2));
    });
}
// MLTE takes presses and typing itself, with Carbon event handlers of its own, for the object TXNFocus gave the focus
// (MacTextEditor.h: Carbon events are always used from 10.1). SpeakToMe (REALbasic) never calls TXNClick or TXNKeyDown.
namespace {
GuestAddr focusedTxn(Call &c, GuestAddr window) {
    for (auto &[object, t] : txns)
        if (window && t.window == window && teRec(c, object) && c.mem.read<int16_t>(teRec(c, object) + kActive)) return object;
    return 0;
}
}  // namespace
bool b32::appkit::mlteClick(Call &c, GuestAddr window) {
    GuestAddr object = focusedTxn(c, window);
    bool inside = false;
    if (object) inTxn(c, object, [&] {
        static GuestAddr point = c.heap.calloc(1, 4);
        b32_getMouseLocal(c, point);
        const int v = c.mem.read<int16_t>(point), h = c.mem.read<int16_t>(point + 2);
        R r = readR(c.mem, teRec(c, object) + kView);
        if (v < r.top || v >= r.bottom || h < r.left || h >= r.right) return;
        inside = true;
        teClickAt(c, object, v, h);
    });
    return inside;
}
bool b32::appkit::mlteKeys(Call &c, GuestAddr window, const std::vector<uint16_t> &typed) {
    GuestAddr object = focusedTxn(c, window);
    if (!object || typed.empty()) return false;
    NSString *text = [NSString stringWithCharacters:typed.data() length:typed.size()];
    NSData *roman = [text dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    const std::string keys((const char *)roman.bytes, roman.length);
    inTxn(c, object, [&] { for (char key : keys) teKey(c, object, uint8_t(key)); });
    return true;
}
namespace {
std::pair<int, int> txnRange(Call &c, GuestAddr object, uint32_t start, uint32_t end) {
    const GuestAddr p = teRec(c, object);
    const uint32_t length = uint32_t(teText(c, object).size());
    if (start == 0xFFFFFFFF) start = uint32_t(c.mem.read<int16_t>(p + kSelStart)), end = uint32_t(c.mem.read<int16_t>(p + kSelEnd));
    start = std::min(start, length), end = std::clamp(end, start, length);
    return {int(start), int(end)};
}
}  // namespace
NSString *b32::appkit::mlteText(Call &c, GuestAddr object, uint32_t start, uint32_t end) {
    if (!txnOf(c, object)) return nil;
    const auto [from, to] = txnRange(c, object, start, end);
    const std::string text = teText(c, object).substr(size_t(from), size_t(to - from));
    return [[[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSMacOSRomanStringEncoding] autorelease];
}
bool b32::appkit::mlteSetText(Call &c, GuestAddr object, uint32_t start, uint32_t end, NSString *text) {
    if (!txnOf(c, object)) return false;
    const auto range = txnRange(c, object, start, end);
    NSData *roman = [text dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    inTxn(c, object, [&] {
        const GuestAddr p = teRec(c, object);
        c.mem.write<int16_t>(p + kSelStart, int16_t(range.first));
        c.mem.write<int16_t>(p + kSelEnd, int16_t(range.second));
        teReplaceSelection(c, object, std::string((const char *)roman.bytes, roman.length));
        teUpdate(c, object);
    });
    return true;
}
bool b32::appkit::mlteSelection(Call &c, GuestAddr object, uint32_t &start, uint32_t &end) {
    if (!txnOf(c, object)) return false;
    const auto range = txnRange(c, object, 0xFFFFFFFF, 0xFFFFFFFF);
    start = uint32_t(range.first), end = uint32_t(range.second);
    return true;
}
bool b32::appkit::mlteSelect(Call &c, GuestAddr object, uint32_t start, uint32_t end) {
    if (!txnOf(c, object)) return false;
    const auto range = txnRange(c, object, start, end);
    const GuestAddr p = teRec(c, object);
    c.mem.write<int16_t>(p + kSelStart, int16_t(range.first));
    c.mem.write<int16_t>(p + kSelEnd, int16_t(range.second));
    txnDraw(c, object);
    return true;
}
// void TXNIdle(TXNObject), TXNFocus(TXNObject, Boolean); UInt32 TXNGetSleepTicks(TXNObject): the caret's blink.
B32_THUNK(_TXNIdle) {
    GuestAddr object = c.args.ptr();
    inTxn(c, object, [&] { teIdle(c, object); });
}
B32_THUNK(_TXNFocus) {
    GuestAddr object = c.args.ptr();
    bool focused = c.args.u32() & 0xFF;
    if (!txnOf(c, object)) return;
    c.mem.write<int16_t>(teRec(c, object) + kActive, focused ? 1 : 0);
    txnDraw(c, object);
}
B32_THUNK(_TXNGetSleepTicks) {
    c.args.ptr();
    c.ret(30);
}
// void TXNAdjustCursor(TXNObject, RgnHandle), TXNShowSelection(TXNObject, Boolean), TXNZoomWindow(TXNObject, SInt16):
// the text is always in view and the cursor the window's.
B32_THUNK(_TXNAdjustCursor) {}
B32_THUNK(_TXNShowSelection) {
    if (NSTextView *view = b32::appkit::hiTextView(c.args.ptr())) b32::appkit::onMainThread(^{ [view scrollRangeToVisible:view.selectedRange]; });
}
B32_THUNK(_TXNZoomWindow) {}
// void TXNSelectAll(TXNObject); Boolean TXNIsSelectionEmpty(TXNObject)
B32_THUNK(_TXNSelectAll) {
    GuestAddr object = c.args.ptr();
    // An HITextView's object has an NSTextView (carbon_ui.mm), in the calls below too. wxWidgets selects all and then sets the text in place of the selection.
    if (NSTextView *view = b32::appkit::hiTextView(object)) return b32::appkit::onMainThread(^{ view.selectedRange = NSMakeRange(0, view.string.length); });
    if (!txnOf(c, object)) return;
    GuestAddr p = teRec(c, object);
    c.mem.write<int16_t>(p + kSelStart, 0);
    c.mem.write<int16_t>(p + kSelEnd, c.mem.read<int16_t>(p + kTELength));
    txnDraw(c, object);
}
B32_THUNK(_TXNIsSelectionEmpty) {
    GuestAddr object = c.args.ptr();
    if (NSTextView *view = b32::appkit::hiTextView(object)) {
        __block bool empty = true;
        b32::appkit::onMainThread(^{ empty = view.selectedRange.length == 0; });
        return c.ret(empty ? 1 : 0);
    }
    GuestAddr p = txnOf(c, object) ? teRec(c, object) : 0;
    c.ret(!p || c.mem.read<int16_t>(p + kSelStart) == c.mem.read<int16_t>(p + kSelEnd) ? 1 : 0);
}
// OSStatus TXNClear, TXNCut, TXNCopy, TXNPaste(TXNObject): through the host's pasteboard, as text.
// Boolean TXNIsScrapPastable(void); OSStatus TXNConvertToPublicScrap(void), TXNConvertFromPublicScrap(void): the
// pasteboard is the scrap already.
namespace {
void copySelection(Call &c, GuestAddr object) {
    std::string text = selectedText(c, object);
    NSString *string = [[[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSMacOSRomanStringEncoding] autorelease];
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:string ?: @"" forType:NSPasteboardTypeString];
}
void replaceSelection(Call &c, GuestAddr object, const std::string &with) {
    inTxn(c, object, [&] {
        teReplaceSelection(c, object, with);
        teUpdate(c, object);
    });
}
}  // namespace
B32_THUNK(_TXNClear) {
    GuestAddr object = c.args.ptr();
    if (NSTextView *view = b32::appkit::hiTextView(object)) {
        b32::appkit::onMainThread(^{ [view delete:nil]; });
        return c.ret(0);
    }
    if (txnOf(c, object)) replaceSelection(c, object, "");
    c.ret(0);
}
B32_THUNK(_TXNCut) {
    GuestAddr object = c.args.ptr();
    if (NSTextView *view = b32::appkit::hiTextView(object)) {
        b32::appkit::onMainThread(^{ [view cut:nil]; });
        return c.ret(0);
    }
    if (txnOf(c, object)) copySelection(c, object), replaceSelection(c, object, "");
    c.ret(0);
}
B32_THUNK(_TXNCopy) {
    GuestAddr object = c.args.ptr();
    if (NSTextView *view = b32::appkit::hiTextView(object)) {
        b32::appkit::onMainThread(^{ [view copy:nil]; });
        return c.ret(0);
    }
    if (txnOf(c, object)) copySelection(c, object);
    c.ret(0);
}
B32_THUNK(_TXNPaste) {
    GuestAddr object = c.args.ptr();
    if (NSTextView *view = b32::appkit::hiTextView(object)) {
        b32::appkit::onMainThread(^{ [view pasteAsPlainText:nil]; });
        return c.ret(0);
    }
    NSString *string = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
    NSData *bytes = [[string stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"] dataUsingEncoding:NSMacOSRomanStringEncoding
                                                                                       allowLossyConversion:YES];
    if (txnOf(c, object) && bytes) replaceSelection(c, object, std::string((const char *)bytes.bytes, bytes.length));
    c.ret(0);
}
B32_THUNK(_TXNIsScrapPastable) { c.ret([NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString] ? 1 : 0); }
B32_THUNK(_TXNConvertToPublicScrap) { c.ret(0); }
B32_THUNK(_TXNConvertFromPublicScrap) { c.ret(0); }
// void TXNSetFrameBounds(TXNObject, SInt32 top, left, bottom, right, TXNFrameID), TXNResizeFrame(TXNObject, UInt32 width,
// UInt32 height, TXNFrameID), TXNGetViewRect(TXNObject, Rect *)
B32_THUNK(_TXNSetFrameBounds) {
    GuestAddr object = c.args.ptr();
    R r;
    r.top = c.args.i32(), r.left = c.args.i32(), r.bottom = c.args.i32(), r.right = c.args.i32();
    if (!txnOf(c, object)) return;
    writeR(c.mem, teRec(c, object) + kDest, r);
    writeR(c.mem, teRec(c, object) + kView, r);
}
B32_THUNK(_TXNResizeFrame) {
    GuestAddr object = c.args.ptr();
    uint32_t width = c.args.u32(), height = c.args.u32();
    if (!txnOf(c, object)) return;
    R r = readR(c.mem, teRec(c, object) + kView);
    r.right = r.left + int(width), r.bottom = r.top + int(height);
    writeR(c.mem, teRec(c, object) + kDest, r);
    writeR(c.mem, teRec(c, object) + kView, r);
}
B32_THUNK(_TXNGetViewRect) {
    GuestAddr object = c.args.ptr(), out = c.args.ptr();
    if (txnOf(c, object) && out) writeR(c.mem, out, readR(c.mem, teRec(c, object) + kView));
}
// OSStatus TXNSetTXNObjectControls(TXNObject, Boolean clearAll, ItemCount, const TXNControlTag[], const TXNControlData[]):
// for an HITextView's object whether the lines wrap (kTXNWordWrapStateTag 'wwrs', 1 for no) and whether the user may type (kTXNNoUserIOTag 'nuio', 1 for no). The others are not kept.
B32_THUNK(_TXNSetTXNObjectControls) {
    NSTextView *view = b32::appkit::hiTextView(c.args.ptr());
    c.args.u32();
    const uint32_t count = c.args.u32();
    const GuestAddr tags = c.args.ptr(), data = c.args.ptr();
    for (uint32_t i = 0; view && tags && data && i < std::min<uint32_t>(count, 64); i++) {
        const uint32_t tag = c.mem.read<uint32_t>(tags + i * 4), value = c.mem.read<uint32_t>(data + i * 4);
        b32::appkit::onMainThread(^{
            if (tag == 'nuio') view.editable = !(value & 0xff);
            if (tag != 'wwrs') return;
            const bool wraps = !(value & 0xff);
            view.textContainer.widthTracksTextView = wraps;
            view.horizontallyResizable = !wraps;
            view.textContainer.size = NSMakeSize(wraps ? view.bounds.size.width : 1e6, 1e7);
        });
    }
    c.ret(0);
}
// OSStatus TXNGetTXNObjectControls(TXNObject, ItemCount, const TXNControlTag[], TXNControlData[]): each 0, as
// TXNSetTXNObjectControls keeps none (AlterAeon). void TXNRecalcTextLayout(TXNObject): the text view lays itself out.
B32_THUNK(_TXNGetTXNObjectControls) {
    c.args.ptr();
    uint32_t count = c.args.u32();
    c.args.ptr();
    GuestAddr data = c.args.ptr();
    for (uint32_t i = 0; data && i < count && i < 4096; i++) c.mem.write<uint32_t>(data + i * 4, 0);
    c.ret(0);
}
B32_THUNK(_TXNRecalcTextLayout) { c.args.ptr(); }
// OSStatus TXNSetCommandEventSupport(TXNObject, TXNCommandEventSupportOptions): accepted; the text view's own
// commands are AppKit's (AlterAeon).
B32_THUNK(_TXNSetCommandEventSupport) {
    c.args.ptr();
    c.args.u32();
    c.ret(0);
}
// OSStatus TXNGetCommandEventSupport(TXNObject, TXNCommandEventSupportOptions *): none (0), as TXNSetCommandEventSupport
// changes nothing here (AlterAeon).
B32_THUNK(_TXNGetCommandEventSupport) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
// OSStatus TXNSetBackground(TXNObject, const TXNBackground *): the text view's background stays as it is (AlterAeon).
B32_THUNK(_TXNSetBackground) { c.ret(0); }
// OSStatus TXNSetTypeAttributes(TXNObject, ItemCount, const TXNTypeAttributes[], TXNOffset start, TXNOffset end): the
// font by name ('fntn', a Str255) or number ('font'), the size ('size', Fixed) and the style ('face'), for the whole
// text; { tag, size, data } of 12 bytes each.
namespace {
struct TextLook {  // an HITextView's font as the program set it, for its next attribute and its questions
    int16_t font = 0, size = 12, face = 0;
};
std::unordered_map<GuestAddr, TextLook> textLooks;
}  // namespace
B32_THUNK(_TXNSetTypeAttributes) {
    GuestAddr object = c.args.ptr();
    uint32_t count = c.args.u32();
    GuestAddr attributes = c.args.ptr();
    if (NSTextView *view = b32::appkit::hiTextView(object)) {
        TextLook &look = textLooks[object];
        for (uint32_t i = 0; i < count && attributes; i++) {
            const uint32_t tag = c.mem.read<uint32_t>(attributes + i * 12), data = c.mem.read<uint32_t>(attributes + i * 12 + 8);
            if (tag == 'font') look.font = int16_t(data);
            else if (tag == 'size' && data != 0xFFFFFFFF) look.size = int16_t(std::max<uint32_t>(1, data >> 16));
            else if (tag == 'face' && (data & 0xFF) != 0xFF) look.face = int16_t(data & 0xFF);
            else if (tag == 'fntn' && data) {
                std::string name = pstring(c.mem, data);
                NSString *text = [[[NSString alloc] initWithBytes:name.data() length:name.size() encoding:NSMacOSRomanStringEncoding] autorelease];
                if (int16_t number = b32::appkit::quickDrawFamilyNumber(text.UTF8String ?: "")) look.font = number;
            }
        }
        CTFontRef font = b32::appkit::copyQuickDrawFont(look.font, look.size, look.face);
        if (font) b32::appkit::onMainThread(^{ view.font = (NSFont *)font; });
        if (font) CFRelease(font);
        return c.ret(0);
    }
    Txn *t = txnOf(c, object);
    if (!t) return c.ret(uint32_t(int32_t(-50)));
    for (uint32_t i = 0; i < count && attributes; i++) {
        uint32_t tag = c.mem.read<uint32_t>(attributes + i * 12), data = c.mem.read<uint32_t>(attributes + i * 12 + 8);
        if (tag == 'fntn' && data) {
            std::string name = pstring(c.mem, data);
            NSString *text = [[[NSString alloc] initWithBytes:name.data() length:name.size() encoding:NSMacOSRomanStringEncoding] autorelease];
            if (int16_t number = b32::appkit::quickDrawFamilyNumber(text.UTF8String ?: "")) t->font = number;
        } else if (tag == 'font') {
            t->font = int16_t(data);
        } else if (tag == 'size' && data != 0xFFFFFFFF) {
            t->size = int16_t(std::max<uint32_t>(1, data >> 16));
        } else if (tag == 'face' && (data & 0xFF) != 0xFF) {
            t->face = int16_t(data & 0xFF);
        } else if (tag == 'klor' && data) {  // kTXNQDFontColorAttribute: an RGBColor at the address
            t->color = {c.mem.read<uint16_t>(data), c.mem.read<uint16_t>(data + 2), c.mem.read<uint16_t>(data + 4)};
        }
    }
    txnDraw(c, object);
    c.ret(0);
}
// OSStatus TXNGetContinuousTypeAttributes(TXNObject, TXNContinuousFlags *, ItemCount, TXNTypeAttributes[]): the one font,
// size and style the whole text has, so each is continuous: the QuickDraw family ('font') or its name ('fntn'), the
// ATSUI font (kATSUFontTag), size and style, and no font variations ('atva').
B32_THUNK(_TXNGetContinuousTypeAttributes) {
    GuestAddr object = c.args.ptr(), flags = c.args.ptr();
    uint32_t count = c.args.u32();
    GuestAddr attributes = c.args.ptr();
    Txn shown;
    Txn *t = txnOf(c, object);
    if (!t && b32::appkit::hiTextView(object)) {
        const TextLook &look = textLooks[object];
        shown.font = look.font, shown.size = look.size, shown.face = look.face;
        t = &shown;
    }
    if (!t) return c.ret(uint32_t(int32_t(-50)));
    if (flags) c.mem.write<uint32_t>(flags, 0xF);  // font, size, style and colour continuous
    for (uint32_t i = 0; i < count && attributes; i++) {
        GuestAddr a = attributes + i * 12;
        uint32_t tag = c.mem.read<uint32_t>(a);
        if (tag == 'font') c.mem.write<uint32_t>(a + 8, uint32_t(int32_t(t->font)));
        else if (tag == 'size') c.mem.write<uint32_t>(a + 8, uint32_t(t->size) << 16);
        else if (tag == 'face') c.mem.write<uint32_t>(a + 8, uint32_t(t->face));
        else if (tag == 261) c.mem.write<uint32_t>(a + 8, b32::appkit::atsuFontOfFamily(t->font, t->face));  // kATSUFontTag
        else if (tag == 'atva') c.mem.write<uint32_t>(a + 8, 0x7FFF);  // kTXNNoFontVariations
        else if (tag == 'fntn' && c.mem.read<uint32_t>(a + 8)) {
            NSString *name = @(b32::appkit::quickDrawFamilyName(t->font).c_str());
            NSData *bytes = [name dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
            writePascal(c.mem, c.mem.read<uint32_t>(a + 8), std::string((const char *)bytes.bytes, bytes.length));
        }
    }
    c.ret(0);
}
// OSStatus TXNNewFontMenuObject(MenuRef, SInt16 menuID, SInt16 startHierMenuID, TXNFontMenuObject *): the menu filled
// with the installed families; TXNPrepareFontMenu(TXNObject, TXNFontMenuObject) checks the object's;
// TXNDoFontMenuSelection(TXNObject, TXNFontMenuObject, SInt16 menuID, SInt16 item) sets the one chosen.
B32_THUNK(_TXNNewFontMenuObject) {
    GuestAddr menu = c.args.ptr();
    c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    b32::appkit::carbonAppendFontFamilies(menu);
    GuestAddr object = nextFontMenu++;
    fontMenus[object] = menu;
    if (out) c.mem.write<uint32_t>(out, object);
    c.ret(0);
}
B32_THUNK(_TXNPrepareFontMenu) {
    GuestAddr object = c.args.ptr(), fontMenu = c.args.ptr();
    Txn *t = txnOf(c, object);
    auto it = fontMenus.find(fontMenu);
    if (t && it != fontMenus.end()) b32::appkit::carbonCheckMenuItemTitled(it->second, b32::appkit::quickDrawFamilyName(t->font));
    c.ret(0);
}
B32_THUNK(_TXNDoFontMenuSelection) {
    GuestAddr object = c.args.ptr(), fontMenu = c.args.ptr();
    c.args.u32();
    int item = int16_t(c.args.u32());
    Txn *t = txnOf(c, object);
    auto it = fontMenus.find(fontMenu);
    if (!t || it == fontMenus.end()) return c.ret(uint32_t(int32_t(-50)));
    if (int16_t number = b32::appkit::quickDrawFamilyNumber(b32::appkit::carbonMenuItemText(it->second, item))) t->font = number;
    txnDraw(c, object);
    c.ret(0);
}
B32_THUNK(_TXNDisposeFontMenuObject) {
    fontMenus.erase(c.args.ptr());
    c.ret(0);
}
// OSStatus TXNDrawUnicodeTextBox(const UniChar[], UniCharCount, Rect *box, ATSUStyle, const TXNTextBoxOptionsData *):
// the text in the box with the style's font, size and colour (the port's with no style), its glyphs alone as ATSUI
// drew them (whatever the port's text mode), flush left, or as the options' flushness says (kTXNSetFlushnessMask, a
// Fract: 0 left, 0.5 centred, 1 right).
namespace {
void drawTextBox(Call &c, NSString *string, GuestAddr box, uint32_t style, GuestAddr options) {
    NSData *bytes = [string dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    int just = 0;
    uint32_t tags = options ? c.mem.read<uint32_t>(options) : 0;
    if (tags & 1) {  // kTXNSetFlushnessMask
        int32_t flush = int32_t(c.mem.read<uint32_t>(options + 4));
        just = flush >= 0x30000000 ? -1 : flush >= 0x10000000 ? 1 : 0;
    }
    R r = readR(c.mem, box);
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    PortState saved = b32::appkit::portState(port);
    b32::appkit::QuickDrawStyle look;
    bool styled = style && b32::appkit::atsuStyleAsQuickDraw(style, look);
    b32::appkit::editPortState(port, [&](PortState &s) {
        s.textMode = 1;  // srcOr
        if (styled) {
            if (look.family) s.textFont = look.family;
            s.textSize = look.size, s.textFace = look.face;
            if (look.colored) s.fore = {look.red, look.green, look.blue};
        }
    });
    // kTXNDontDrawTextMask (1 << 6) only measures; the box becomes the text's bounds unless kTXNDontUpdateBoxRectMask
    // (1 << 5) is set (MacTextEditor.h). Super Nisqually measured its trial line so, and it was drawn at the top left.
    int bounds[4];
    b32::appkit::qdTextBox(c, std::string((const char *)bytes.bytes, bytes.length), r.top, r.left, r.bottom, r.right, just,
                           !(tags & (1u << 6)), bounds);
    if (!(tags & (1u << 5)))
        for (int i = 0; i < 4; i++) c.mem.write<int16_t>(box + GuestAddr(i) * 2, int16_t(bounds[i]));
    b32::appkit::editPortState(port, [&](PortState &s) {
        s.textMode = saved.textMode, s.textFont = saved.textFont, s.textSize = saved.textSize, s.textFace = saved.textFace;
        s.fore = saved.fore;
    });
}
}  // namespace
B32_THUNK(_TXNDrawUnicodeTextBox) {
    GuestAddr text = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr box = c.args.ptr();
    uint32_t style = c.args.u32();
    GuestAddr options = c.args.ptr();
    if (!box) return c.ret(uint32_t(int32_t(-50)));
    std::vector<uint16_t> units(length);
    for (uint32_t i = 0; i < length; i++) units[i] = c.mem.read<uint16_t>(text + i * 2);
    drawTextBox(c, [NSString stringWithCharacters:units.data() length:length], box, style, options);
    c.ret(0);
}
// OSStatus TXNDrawCFStringTextBox(CFStringRef, Rect *box, ATSUStyle, const TXNTextBoxOptionsData *): as
// TXNDrawUnicodeTextBox, the text a CFString (MacTextEditor.h). Super Nisqually draws its loading screen's text so.
B32_THUNK(_TXNDrawCFStringTextBox) {
    NSString *string = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr box = c.args.ptr();
    uint32_t style = c.args.u32();
    GuestAddr options = c.args.ptr();
    if (!box) return c.ret(uint32_t(int32_t(-50)));
    if ([string isKindOfClass:[NSString class]]) drawTextBox(c, string, box, style, options);
    c.ret(0);
}
// Boolean IsAntiAliasedTextEnabled(SInt16 *minFontSize): QuickDraw's text is smoothed from the size given (Quickdraw.h);
// Bridge32 draws it with Core Text, smoothed at every size.
B32_THUNK(_IsAntiAliasedTextEnabled) {
    if (GuestAddr size = c.args.ptr()) c.mem.write<int16_t>(size, 0);
    c.ret(1);
}
// TEClickLoopUPP NewTEClickLoopUPP(TEClickLoopProcPtr): the routine itself.
B32_THUNK(_NewTEClickLoopUPP) { c.ret(c.args.ptr()); }
// short GetSysFont(void), GetDefFontSize(void): the system font (0) at 12 points.
B32_THUNK(_GetSysFont) { c.ret(0); }
B32_THUNK(_GetDefFontSize) { c.ret(12); }
// short GetAppFont(void): applFont (1, Fonts.h).
B32_THUNK(_GetAppFont) { c.ret(1); }
