// The classic Control Manager, Dialog Manager and TextEdit, for a classic program (Runtime::classicToolbox), with
// their records in the program's memory, where it reads and writes them: Cythera clones every control of a dialog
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
#include "core/appkit/Carbon.h"
#include "core/appkit/ClassicUI.h"
#include "core/appkit/QuickDraw.h"
#include "core/thunks/Thunks.h"

#import <Foundation/Foundation.h>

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
void qdTextBox(Call &c, const std::string &text, int top, int left, int bottom, int right, int just);
}  // namespace b32::appkit

// Bridges into the other files' work, by plain functions (it lives in anonymous namespaces there): the pointer in
// the current port's coordinates (GetMouse), whether the button is down (StillDown), a picture drawn, a window's
// update region emptied (EndUpdate), the front window (FrontWindow).
void b32_getMouseLocal(b32::Call &c, b32::GuestAddr out);
bool b32_buttonDown(b32::Call &c);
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
};
std::unordered_map<GuestAddr, Control> controls;

GuestAddr ctlRec(Call &c, GuestAddr h) { return h ? c.mem.read<uint32_t>(h) : 0; }

uint32_t callControlDef(Call &c, GuestAddr ctl, int message, uint32_t param) {
    auto it = controls.find(ctl);
    if (it == controls.end() || !it->second.own) return 0;
    GuestAddr routine = definitionRoutine(c.mem, c.mem.read<uint32_t>(ctlRec(c, ctl) + kDefProc));
    if (!routine) return 0;
    return uint32_t(c.cpu.call(routine, {uint32_t(it->second.variant), ctl, uint32_t(message), param}));
}

// A standard control drawn: a push button's rounded frame and centred title, a check box's or radio button's box or
// circle and title, a scroll bar's frame and thumb, a pop-up's frame and title; dimmed (hilite 255) in grey.
void drawStandard(Call &c, GuestAddr ctl, const Control &info) {
    GuestAddr p = ctlRec(c, ctl);
    R r = readR(c.mem, p + kRect);
    int hilite = c.mem.read<uint8_t>(p + kHilite), value = c.mem.read<int16_t>(p + kValue);
    std::string title = pstring(c.mem, p + kTitle);
    int ascent, descent, leading;
    b32::appkit::qdFontMetrics(c, ascent, descent, leading);
    int kind = info.procID >> 4, variant = info.procID & 3;
    b32::appkit::qdEraseRect(c, r.top, r.left, r.bottom, r.right);
    auto text = [&](int h, int baseline) {
        b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &s) { s.penH = int16_t(h), s.penV = int16_t(baseline); });
        b32::appkit::qdDrawText(c, title);
    };
    int baseline = (r.top + r.bottom + ascent - descent) / 2;
    if (kind == 0 && variant == 0) {
        b32::appkit::qdFrameRoundRect(c, r.top, r.left, r.bottom, r.right, 16, 16);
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
    } else if (kind == 1) {  // a scroll bar
        b32::appkit::qdFrameRect(c, r.top, r.left, r.bottom, r.right);
        int min = c.mem.read<int16_t>(p + kMin), max = c.mem.read<int16_t>(p + kMax);
        bool vertical = r.bottom - r.top > r.right - r.left;
        int span = vertical ? r.bottom - r.top - 32 : r.right - r.left - 32;
        if (max > min && span > 0) {
            int at = (value - min) * span / (max - min) + 16;
            if (vertical) b32::appkit::qdPaintRect(c, r.top + at - 8, r.left + 2, r.top + at + 8, r.right - 2);
            else b32::appkit::qdPaintRect(c, r.top + 2, r.left + at - 8, r.bottom - 2, r.left + at + 8);
        }
    } else {  // a pop-up and anything else: a frame and the title
        b32::appkit::qdFrameRect(c, r.top, r.left, r.bottom, r.right);
        text(r.left + 6, baseline);
    }
}

void drawControl(Call &c, GuestAddr ctl, int part = 0) {
    auto it = controls.find(ctl);
    GuestAddr p = ctlRec(c, ctl);
    if (it == controls.end() || !p || !c.mem.read<uint8_t>(p + kVis)) return;
    InPort in(c, c.mem.read<uint32_t>(p + kOwner));
    if (it->second.own) callControlDef(c, ctl, kDrawCntl, uint32_t(part));
    else drawStandard(c, ctl, it->second);
}

// Which part of a control a point (its owner's local coordinates) is in: 0 for none, or a dimmed or hidden one.
int testControl(Call &c, GuestAddr ctl, int v, int h) {
    auto it = controls.find(ctl);
    GuestAddr p = ctlRec(c, ctl);
    if (it == controls.end() || !p || !c.mem.read<uint8_t>(p + kVis) || c.mem.read<uint8_t>(p + kHilite) == 255) return 0;
    if (it->second.own) return int(int16_t(callControlDef(c, ctl, kTestCntl, packPoint(v, h))));
    R r = readR(c.mem, p + kRect);
    if (!r.contains(v, h)) return 0;
    int kind = it->second.procID >> 4;
    if (kind == 0) return (it->second.procID & 3) == 0 ? kInButton : kInCheckBox;
    if (kind == 1) return 129;  // inThumb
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

void unlinkControl(Call &c, GuestAddr ctl) {
    GuestAddr p = ctlRec(c, ctl);
    GuestAddr window = p ? c.mem.read<uint32_t>(p + kOwner) : 0;
    if (!window) return;
    GuestAddr at = window + kControlList;
    for (int guard = 0; guard < 10000; guard++) {
        GuestAddr h = c.mem.read<uint32_t>(at);
        if (!h) return;
        if (h == ctl) {
            c.mem.write<uint32_t>(at, c.mem.read<uint32_t>(p + kNextControl));
            return;
        }
        at = ctlRec(c, h) + kNextControl;
    }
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
    if (action == 0xFFFFFFFFu) action = c.mem.read<uint32_t>(p + kAction);
    int now = part;
    c.mem.write<uint8_t>(p + kHilite, uint8_t(part));
    drawControl(c, ctl, part);
    for (int guard = 0; guard < 1000000 && b32_buttonDown(c); guard++) {
        int mv, mh;
        mouseLocal(c, mv, mh);
        int over = testControl(c, ctl, mv, mh) == part ? part : 0;
        if (over != now) {
            now = over;
            c.mem.write<uint8_t>(p + kHilite, uint8_t(now));
            drawControl(c, ctl, now);
        }
        if (now && action && part != 129) c.cpu.call(action, {ctl, uint32_t(part)});
        if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        else usleep(10000);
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
void redrawItem(Call &c, GuestAddr dialog, int number) {
    auto items = itemsOf(c, dialog);
    if (number < 1 || size_t(number) > items.size()) return;
    InPort in(c, dialog);
    const Item &item = items[size_t(number) - 1];
    if ((item.type & 0x7F) == kStatText) b32::appkit::qdEraseRect(c, item.rect.top, item.rect.left, item.rect.bottom, item.rect.right);
    drawItem(c, dialog, number, item);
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

void classic_DisposeControl(Call &c) {
    GuestAddr ctl = c.args.ptr();
    if (!controls.count(ctl)) return;
    eraseControl(c, ctl);
    callControlDef(c, ctl, kDispCntl, 0);
    unlinkControl(c, ctl);
    controls.erase(ctl);
}
void classic_Draw1Control(Call &c) { drawControl(c, c.args.ptr()); }
void classic_ShowControl(Call &c) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    if (!p || c.mem.read<uint8_t>(p + kVis)) return;
    c.mem.write<uint8_t>(p + kVis, 255);
    drawControl(c, ctl);
}
void classic_HideControl(Call &c) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    if (!p || !c.mem.read<uint8_t>(p + kVis)) return;
    eraseControl(c, ctl);
    c.mem.write<uint8_t>(p + kVis, 0);
}
namespace {
void setField(Call &c, uint32_t field) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    int value = int16_t(c.args.u32());
    if (!p) return;
    c.mem.write<int16_t>(p + field, int16_t(value));
    int min = c.mem.read<int16_t>(p + kMin), max = std::max<int>(min, c.mem.read<int16_t>(p + kMax));
    c.mem.write<int16_t>(p + kMax, int16_t(max));
    c.mem.write<int16_t>(p + kValue, int16_t(std::clamp<int>(c.mem.read<int16_t>(p + kValue), min, max)));
    drawControl(c, ctl);
}
void getField(Call &c, uint32_t field) {
    GuestAddr p = ctlRec(c, c.args.ptr());
    c.ret(p ? uint32_t(int32_t(c.mem.read<int16_t>(p + field))) : 0);
}
}  // namespace
void classic_SetControlValue(Call &c) { setField(c, kValue); }
void classic_GetControlValue(Call &c) { getField(c, kValue); }
void classic_SetControlMinimum(Call &c) { setField(c, kMin); }
void classic_GetControlMinimum(Call &c) { getField(c, kMin); }
void classic_SetControlMaximum(Call &c) { setField(c, kMax); }
void classic_GetControlMaximum(Call &c) { getField(c, kMax); }
void classic_SetControlAction(Call &c) {
    GuestAddr p = ctlRec(c, c.args.ptr());
    GuestAddr action = c.args.ptr();
    if (p) c.mem.write<uint32_t>(p + kAction, action);
}
void classic_GetControlData(Call &c) { c.ret(uint32_t(int32_t(-30584))); }  // errDataNotSupported
void classic_SetControlData(Call &c) { c.ret(uint32_t(int32_t(-30584))); }

// --- the Dialog Manager calls ---

// DialogRef GetNewDialog(short id, void *storage, WindowRef behind): from 'DLOG' (bounds 0, procID 8, visible 10,
// goAway 12, refCon 14, itemsID 18, title 20) and its 'DITL', each control item made a control and each text item
// given a handle of its text.
void classic_GetNewDialog(Call &c) {
    int16_t id = int16_t(c.args.u32());
    GuestAddr res = guestResource(c, 'DLOG', id);
    GuestAddr p = res ? c.mem.read<uint32_t>(res) : 0;
    if (!p) {
        log("GetNewDialog: no 'DLOG' %d", id);
        return c.ret(0);
    }
    R bounds = readR(c.mem, p);
    int procID = c.mem.read<int16_t>(p + 8);
    bool visible = c.mem.read<uint8_t>(p + 10);
    uint32_t refCon = c.mem.read<uint32_t>(p + 14);
    int16_t itemsID = c.mem.read<int16_t>(p + 18);
    std::string title = pstring(c.mem, p + 20);
    GuestAddr dialog = makeClassicWindow(c, bounds.top, bounds.left, bounds.bottom, bounds.right, title, false, procID, refCon);
    static const bool trace = getenv("B32_TRACE_WINDOWS") != nullptr;
    if (trace) log("GetNewDialog(%d): 0x%08x", id, dialog);
    c.mem.write<int16_t>(dialog + 108, 2);  // dialogKind
    dialogs.insert(dialog);
    GuestAddr ditl = guestResource(c, 'DITL', itemsID);
    GuestAddr src = ditl ? c.mem.read<uint32_t>(ditl) : 0;
    uint32_t size = src ? c.heap.sizeOf(src) : 2;
    GuestAddr list = newHandle(c, size);
    if (src) c.mem.copyIn(c.mem.read<uint32_t>(list), c.mem.ptr<char>(src), size);
    c.mem.write<uint32_t>(dialog + kItems, list);
    c.mem.write<int16_t>(dialog + kEditField, -1);
    c.mem.write<int16_t>(dialog + kADefItem, 1);
    InPort in(c, dialog);
    auto items = itemsOf(c, dialog);
    for (size_t i = 0; i < items.size(); i++) {
        Item &item = items[i];
        int type = item.type & 0x7F;
        GuestAddr handle = 0;
        if (type & kCtrlItem) {
            int kind = type & 3;
            if (kind == kResCtrl && item.data.size() >= 2) {
                int cid = int16_t(uint8_t(item.data[0]) << 8 | uint8_t(item.data[1]));
                GuestAddr cntl = guestResource(c, 'CNTL', int16_t(cid));
                GuestAddr q = cntl ? c.mem.read<uint32_t>(cntl) : 0;
                if (q)
                    handle = newControl(c, dialog, item.rect, pstring(c.mem, q + 22), c.mem.read<int16_t>(q + 10) != 0, c.mem.read<int16_t>(q + 8),
                                        c.mem.read<int16_t>(q + 14), c.mem.read<int16_t>(q + 12), c.mem.read<int16_t>(q + 16), c.mem.read<uint32_t>(q + 18));
            } else {
                handle = newControl(c, dialog, item.rect, item.data, true, 0, 0, 1, kind, 0);
            }
        } else if (type == kStatText || type == kEditText) {
            handle = newHandle(c, 0);
            setText(c, handle, item.data);
            if (type == kEditText && c.mem.read<int16_t>(dialog + kEditField) < 0) {
                c.mem.write<int16_t>(dialog + kEditField, int16_t(i));
                GuestAddr te = teNew(c, item.rect, item.rect);
                teSetText(c, te, item.data);
                c.mem.write<int16_t>(teRec(c, te) + kSelStart, 0);
                c.mem.write<uint32_t>(dialog + kTextH, te);
            }
        }
        c.mem.write<uint32_t>(item.at, handle);
    }
    if (visible) showClassicWindow(c, dialog, true);
    c.ret(dialog);
}
void classic_DisposeDialog(Call &c) {
    GuestAddr dialog = c.args.ptr();
    static const bool trace = getenv("B32_TRACE_WINDOWS") != nullptr;
    if (trace) log("DisposeDialog(0x%08x)%s", dialog, dialogs.count(dialog) ? "" : ": not a dialog of ours");
    if (!dialogs.count(dialog)) return;
    for (const Item &item : itemsOf(c, dialog))
        if ((item.type & 0x7F) & kCtrlItem) {
            controls.erase(item.handle);
        }
    dialogs.erase(dialog);
    disposeClassicWindow(c, dialog);
}
// void ModalDialog(ModalFilterUPP, DialogItemIndex *itemHit): events taken until the filter, or the dialog's own
// handling (dialogEvent), says an item was hit; Return or Enter is the default item (1) when the filter doesn't take
// the key.
void classic_ModalDialog(Call &c) {
    GuestAddr filter = c.args.ptr(), itemOut = c.args.ptr();
    GuestAddr dialog = b32_frontWindow(c);
    GuestAddr event = c.heap.calloc(1, 16), itemPtr = c.heap.calloc(1, 2);
    for (int guard = 0; guard < 100000000; guard++) {
        nextClassicEvent(c, event, 1.0 / 60);
        c.mem.write<int16_t>(itemPtr, 0);
        if (filter && (c.cpu.call(filter, {dialog, event, itemPtr}) & 0xFF)) {
            if (itemOut) c.mem.write<int16_t>(itemOut, c.mem.read<int16_t>(itemPtr));
            break;
        }
        int what = c.mem.read<int16_t>(event);
        uint32_t message = c.mem.read<uint32_t>(event + 2);
        if ((what == 3 || what == 5) && ((message & 0xFF) == 13 || (message & 0xFF) == 3)) {
            if (itemOut) c.mem.write<int16_t>(itemOut, c.mem.read<int16_t>(dialog + kADefItem));
            break;
        }
        if (what == 6 && message != dialog && !dialogs.count(message)) b32_endUpdate(c, message);  // not ours to draw
        GuestAddr hitDialog = 0;
        int hit = 0;
        if (dialogEvent(c, event, hitDialog, hit) && hitDialog == dialog) {
            if (itemOut) c.mem.write<int16_t>(itemOut, int16_t(hit));
            break;
        }
    }
    c.heap.free(event);
    c.heap.free(itemPtr);
}
// void GetDialogItem(DialogRef, short item, short *type, Handle *, Rect *)
void classic_GetDialogItem(Call &c) {
    GuestAddr dialog = c.args.ptr();
    int number = int16_t(c.args.u32());
    GuestAddr typeOut = c.args.ptr(), handleOut = c.args.ptr(), rectOut = c.args.ptr();
    auto items = itemsOf(c, dialog);
    if (number < 1 || size_t(number) > items.size()) return;
    const Item &item = items[size_t(number) - 1];
    if (typeOut) c.mem.write<int16_t>(typeOut, int16_t(item.type));
    if (handleOut) c.mem.write<uint32_t>(handleOut, item.handle);
    if (rectOut) writeR(c.mem, rectOut, item.rect);
}
// void GetDialogItemText(Handle, Str255), SetDialogItemText(Handle, ConstStr255Param): the item redrawn.
void classic_GetDialogItemText(Call &c) {
    GuestAddr h = c.args.ptr(), out = c.args.ptr();
    if (out) writePascal(c.mem, out, textOf(c, h));
}
void classic_SetDialogItemText(Call &c) {
    GuestAddr h = c.args.ptr(), in = c.args.ptr();
    std::string text = pstring(c.mem, in);
    setText(c, h, text);
    for (GuestAddr dialog : dialogs) {
        auto items = itemsOf(c, dialog);
        for (size_t i = 0; i < items.size(); i++)
            if (items[i].handle == h) {
                GuestAddr te = c.mem.read<uint32_t>(dialog + kTextH);
                if ((items[i].type & 0x7F) == kEditText && te && c.mem.read<int16_t>(dialog + kEditField) == int(i)) teSetText(c, te, text);
                redrawItem(c, dialog, int(i) + 1);
                return;
            }
    }
}
void classic_CountDITL(Call &c) { c.ret(uint32_t(itemsOf(c, c.args.ptr()).size())); }
void classic_TESetSelect(Call &c) {
    int start = c.args.i32(), end = c.args.i32();
    GuestAddr te = c.args.ptr(), p = teRec(c, te);
    if (!p) return;
    int length = c.mem.read<int16_t>(p + kTELength);
    c.mem.write<int16_t>(p + kSelStart, int16_t(std::clamp(start, 0, length)));
    c.mem.write<int16_t>(p + kSelEnd, int16_t(std::clamp(end, 0, length)));
}

}  // namespace b32::appkit

// --- calls Bridge32 had no Carbon version of -------------------------------------------------------

// ControlRef NewControl(WindowRef, const Rect *, ConstStr255Param title, Boolean visible, short value, short min,
// short max, short procID, long refCon)
B32_THUNK(_NewControl) {
    GuestAddr window = c.args.ptr(), rect = c.args.ptr(), title = c.args.ptr();
    bool visible = c.args.u32() & 0xFF;
    int value = int16_t(c.args.u32()), min = int16_t(c.args.u32()), max = int16_t(c.args.u32()), procID = int16_t(c.args.u32());
    uint32_t refCon = c.args.u32();
    c.ret(newControl(c, window, readR(c.mem, rect), pstring(c.mem, title), visible, value, min, max, procID, refCon));
}
// ControlRef GetNewControl(short id, WindowRef): from 'CNTL' (rect 0, value 8, visible 10, max 12, min 14, procID 16,
// refCon 18, title 22).
B32_THUNK(_GetNewControl) {
    int16_t id = int16_t(c.args.u32());
    GuestAddr window = c.args.ptr();
    GuestAddr res = b32::appkit::guestResource(c, 'CNTL', id);
    GuestAddr q = res ? c.mem.read<uint32_t>(res) : 0;
    if (!q) return c.ret(0);
    c.ret(newControl(c, window, readR(c.mem, q), pstring(c.mem, q + 22), c.mem.read<int16_t>(q + 10) != 0, c.mem.read<int16_t>(q + 8),
                     c.mem.read<int16_t>(q + 14), c.mem.read<int16_t>(q + 12), c.mem.read<int16_t>(q + 16), c.mem.read<uint32_t>(q + 18)));
}
// void DrawControls(WindowRef): every visible control of the window, last made first.
B32_THUNK(_DrawControls) {
    GuestAddr window = c.args.ptr();
    std::vector<GuestAddr> list;
    for (GuestAddr h = window ? c.mem.read<uint32_t>(window + kControlList) : 0; h && list.size() < 10000; h = c.mem.read<uint32_t>(ctlRec(c, h) + kNextControl))
        list.push_back(h);
    for (auto it = list.rbegin(); it != list.rend(); ++it) drawControl(c, *it);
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
// ControlPartCode TestControl(ControlRef, Point), TrackControl(ControlRef, Point, ControlActionUPP)
B32_THUNK(_TestControl) {
    GuestAddr ctl = c.args.ptr();
    int16_t v, h;
    b32::appkit::splitPoint(c.args.u32(), v, h);
    c.ret(uint32_t(testControl(c, ctl, v, h)));
}
B32_THUNK(_TrackControl) {
    GuestAddr ctl = c.args.ptr();
    int16_t v, h;
    b32::appkit::splitPoint(c.args.u32(), v, h);
    GuestAddr action = c.args.ptr();
    c.ret(uint32_t(trackControl(c, ctl, v, h, action)));
}
// void HiliteControl(ControlRef, ControlPartCode): 0 normal, 255 dimmed, a part hilited.
B32_THUNK(_HiliteControl) {
    if (!c.rt.classicToolbox()) return b32::appkit::carbon_HiliteControl(c);
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    int part = int16_t(c.args.u32());
    if (!p || c.mem.read<uint8_t>(p + kHilite) == uint8_t(part)) return;
    c.mem.write<uint8_t>(p + kHilite, uint8_t(part));
    drawControl(c, ctl, part == 255 ? 0 : part);
}
void b32::appkit::classic_ActivateControl(Call &c) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    if (p && c.mem.read<uint8_t>(p + kHilite) == 255) c.mem.write<uint8_t>(p + kHilite, 0), drawControl(c, ctl);
    c.ret(0);
}
void b32::appkit::classic_DeactivateControl(Call &c) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    if (p && c.mem.read<uint8_t>(p + kHilite) != 255) c.mem.write<uint8_t>(p + kHilite, 255), drawControl(c, ctl);
    c.ret(0);
}
B32_THUNK(_IdleControls) { c.args.ptr(); }
// void MoveControl(ControlRef, short h, short v), SizeControl(ControlRef, short w, short h): redrawn where it is.
B32_THUNK(_MoveControl) {
    GuestAddr ctl = c.args.ptr(), p = ctlRec(c, ctl);
    int h = int16_t(c.args.u32()), v = int16_t(c.args.u32());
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
// GetControlAction(ControlRef)
B32_THUNK(_GetControlReference) {
    GuestAddr p = ctlRec(c, c.args.ptr());
    c.ret(p ? c.mem.read<uint32_t>(p + kRefCon) : 0);
}
B32_THUNK(_SetControlReference) {
    GuestAddr p = ctlRec(c, c.args.ptr());
    uint32_t v = c.args.u32();
    if (p) c.mem.write<uint32_t>(p + kRefCon, v);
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
B32_THUNK(_HSetState) {}
// void SetDialogItem(DialogRef, short item, short type, Handle, const Rect *)
B32_THUNK(_SetDialogItem) {
    if (!c.rt.classicToolbox()) return b32::appkit::carbon_SetDialogItem(c);
    GuestAddr dialog = c.args.ptr();
    int number = int16_t(c.args.u32()), type = int16_t(c.args.u32());
    GuestAddr handle = c.args.ptr(), rect = c.args.ptr();
    auto items = itemsOf(c, dialog);
    if (number < 1 || size_t(number) > items.size()) return;
    GuestAddr at = items[size_t(number) - 1].at;
    c.mem.write<uint32_t>(at, handle);
    if (rect) writeR(c.mem, at + 4, readR(c.mem, rect));
    c.mem.write<uint8_t>(at + 12, uint8_t(type));
    // A control put in from elsewhere (CloneControl) belongs to this dialog now.
    if ((type & 0x7F) & kCtrlItem)
        if (GuestAddr p = ctlRec(c, handle)) c.mem.write<uint32_t>(p + kOwner, dialog);
}
// void HideDialogItem(DialogRef, short), ShowDialogItem(DialogRef, short): the item moved 16384 to the right and
// back, as the Dialog Manager did; a control hidden or shown with it.
B32_THUNK(_HideDialogItem) {
    if (!c.rt.classicToolbox()) return b32::appkit::carbon_HideDialogItem(c);
    GuestAddr dialog = c.args.ptr();
    int number = int16_t(c.args.u32());
    auto items = itemsOf(c, dialog);
    if (number < 1 || size_t(number) > items.size()) return;
    Item item = items[size_t(number) - 1];
    if (item.rect.left >= 8192) return;
    InPort in(c, dialog);
    if ((item.type & 0x7F) & kCtrlItem) {
        GuestAddr p = ctlRec(c, item.handle);
        if (p && c.mem.read<uint8_t>(p + kVis)) eraseControl(c, item.handle), c.mem.write<uint8_t>(p + kVis, 0);
    } else {
        b32::appkit::qdEraseRect(c, item.rect.top, item.rect.left, item.rect.bottom, item.rect.right);
    }
    item.rect.left += 16384, item.rect.right += 16384;
    writeR(c.mem, item.at + 4, item.rect);
}
B32_THUNK(_ShowDialogItem) {
    if (!c.rt.classicToolbox()) return b32::appkit::carbon_ShowDialogItem(c);
    GuestAddr dialog = c.args.ptr();
    int number = int16_t(c.args.u32());
    auto items = itemsOf(c, dialog);
    if (number < 1 || size_t(number) > items.size()) return;
    Item item = items[size_t(number) - 1];
    if (item.rect.left < 8192) return;
    item.rect.left -= 16384, item.rect.right -= 16384;
    writeR(c.mem, item.at + 4, item.rect);
    if ((item.type & 0x7F) & kCtrlItem)
        if (GuestAddr p = ctlRec(c, item.handle)) c.mem.write<uint8_t>(p + kVis, 255);
    redrawItem(c, dialog, number);
}
// void DrawDialog(DialogRef), UpdateDialog(DialogRef, RgnHandle)
B32_THUNK(_DrawDialog) { drawDialog(c, c.args.ptr()); }
B32_THUNK(_UpdateDialog) { drawDialog(c, c.args.ptr()); }
// Boolean IsDialogEvent(const EventRecord *): an event for a dialog of ours (the front one, or the window an update
// or activate event names).
B32_THUNK(_IsDialogEvent) {
    GuestAddr event = c.args.ptr();
    int what = c.mem.read<int16_t>(event);
    GuestAddr window = (what == 6 || what == 8) ? c.mem.read<uint32_t>(event + 2) : b32_frontWindow(c);
    c.ret(dialogs.count(window) ? 1 : 0);
}
// Boolean DialogSelect(const EventRecord *, DialogRef *, DialogItemIndex *)
B32_THUNK(_DialogSelect) {
    GuestAddr event = c.args.ptr(), dialogOut = c.args.ptr(), itemOut = c.args.ptr();
    GuestAddr dialog = 0;
    int item = 0;
    bool hit = dialogEvent(c, event, dialog, item);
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
B32_THUNK(_TEClick) {
    int16_t v, h;
    b32::appkit::splitPoint(c.args.u32(), v, h);
    c.args.u32();
    GuestAddr te = c.args.ptr(), p = teRec(c, te);
    if (!p) return;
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
    GuestAddr te = c.args.ptr(), p = teRec(c, te);
    if (!p || !c.mem.read<int16_t>(p + kActive) || c.mem.read<int16_t>(p + kSelStart) != c.mem.read<int16_t>(p + kSelEnd)) return;
    uint32_t now = uint32_t(NSProcessInfo.processInfo.systemUptime * 60);
    if (now - c.mem.read<uint32_t>(p + 52) < 30) return;
    c.mem.write<uint32_t>(p + 52, now);
    InPort in(c, c.mem.read<uint32_t>(p + kInPort));
    teDrawCaret(c, te);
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
B32_THUNK(_TECalText) { c.args.ptr(); }
