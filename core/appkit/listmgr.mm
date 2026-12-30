// The classic List Manager, kept in the guest's own ListRec, as a program reads and writes it there (Cythera sorts a
// list's cell offsets in place, and reads its cells' data through the record). The record's layout is More Macintosh
// Toolbox's (1993), pp. 4-72 to 4-73: rView 0, port 8, indent 12, cellSize 16, visible 20, vScroll 28, hScroll 32,
// selFlags 36, lActive 37, lReserved 38, listFlags 39, clikTime 40, clikLoc 44, mouseLoc 48, lClickLoop 52,
// lastClick 56, refCon 60, listDefProc 64, userHandle 68, dataBounds 72, cells 80, maxIndex 84, cellArray 86. The
// cells are numbered row by row (a cell's index is its row times the columns plus its column); cellArray holds each
// one's offset into the cells handle, its top bit the cell's selection, with one offset more past the last cell.
//
// Drawing goes through the list's definition. A list made with an LDEF resource of the program's own (procID other
// than 0) is drawn by the procedure the program stores in the refCon: Cythera's LDEF 128 is a 68K shell that, on
// lInitMsg, clears the refCon and for every other message calls what was stored there since (the Cythera
// workspace's SYSTEMLESS-NOTES.md, "Lists"), as LDEF(message, select, Rect *, Cell, dataOffset, dataLen, list). The
// standard definition draws each cell's bytes as text and inverts a selected one. LSetDrawingMode doesn't redraw
// (More Macintosh Toolbox, p. 4-84); there are no scroll bars here (vScroll and hScroll stay 0).

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/Fonts.h"
#include "core/appkit/QuickDraw.h"
#include "core/thunks/Thunks.h"

#import <Foundation/Foundation.h>
#include <CoreText/CoreText.h>

#include <algorithm>
#include <cmath>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace b32::appkit {
void qdEraseRect(Call &c, int top, int left, int bottom, int right);
void qdInvertRect(Call &c, int top, int left, int bottom, int right);
void qdDrawText(Call &c, const std::string &text);
}  // namespace b32::appkit

namespace {

constexpr uint32_t kRView = 0, kPort = 8, kIndent = 12, kCellSize = 16, kVisible = 20, kVScroll = 28, kHScroll = 32,
                   kSelFlags = 36, kLActive = 37, kListFlags = 39, kClikTime = 40, kClikLoc = 44, kLastClick = 56,
                   kRefCon = 60, kListDefProc = 64, kDataBounds = 72, kCells = 80, kMaxIndex = 84, kCellArray = 86;
constexpr int kInitMsg = 0, kDrawMsg = 1, kHiliteMsg = 2;
constexpr uint8_t kOnlyOne = 0x80;

struct Extra {
    bool draw = true;      // LSetDrawingMode
    bool ownDef = false;   // made with an LDEF of the program's own: drawn by the procedure in the refCon
    GuestAddr proc = 0;     // or by this one (CreateCustomList, RegisterListDefinition)
};
std::mutex listsLock;
std::unordered_map<GuestAddr, Extra> extras;  // by list handle

struct ListView {
    Call &c;
    GuestAddr handle;
    GuestAddr rec() const { return c.mem.read<uint32_t>(handle); }
    int16_t f16(uint32_t at) const { return c.mem.read<int16_t>(rec() + at); }
    void s16(uint32_t at, int v) const { c.mem.write<int16_t>(rec() + at, int16_t(v)); }
    int cols() const { return f16(kDataBounds + 6) - f16(kDataBounds + 2); }
    int rows() const { return f16(kDataBounds + 4) - f16(kDataBounds); }
    int count() const { return std::max(0, rows()) * std::max(0, cols()); }
    int indexOf(int row, int col) const { return (row - f16(kDataBounds)) * cols() + (col - f16(kDataBounds + 2)); }
    bool valid(int row, int col) const {
        return row >= f16(kDataBounds) && row < f16(kDataBounds + 4) && col >= f16(kDataBounds + 2) && col < f16(kDataBounds + 6);
    }
    uint16_t entry(int i) const { return c.mem.read<uint16_t>(rec() + kCellArray + uint32_t(i) * 2); }
    int offset(int i) const { return entry(i) & 0x7FFF; }
    bool selected(int i) const { return entry(i) & 0x8000; }
    GuestAddr cellsHandle() const { return c.mem.read<uint32_t>(rec() + kCells); }
    GuestAddr data() const { GuestAddr h = cellsHandle(); return h ? c.mem.read<uint32_t>(h) : 0; }
};

// The cells' data and selection, read out of the record, changed, and written back: the record grown or shrunk to
// fit the cell array, the data handle replaced.
struct Cells {
    std::vector<std::string> data;
    std::vector<bool> selected;
};
Cells readCells(const ListView &l) {
    Cells out;
    int n = l.count();
    GuestAddr d = l.data();
    for (int i = 0; i < n; i++) {
        int a = l.offset(i), b = l.offset(i + 1);
        out.data.push_back(d && b > a ? std::string(l.c.mem.ptr<char>(d + uint32_t(a)), size_t(b - a)) : std::string());
        out.selected.push_back(l.selected(i));
    }
    return out;
}
void writeCells(ListView &l, const Cells &cells) {
    Call &c = l.c;
    size_t n = cells.data.size();
    GuestAddr old = l.rec();
    uint32_t size = kCellArray + uint32_t(n + 1) * 2;
    GuestAddr rec = old;
    if (c.heap.sizeOf(old) < size) {
        rec = c.heap.calloc(1, size + 64);
        for (uint32_t i = 0; i < kCellArray; i++) c.mem.write<uint8_t>(rec + i, c.mem.read<uint8_t>(old + i));
        c.mem.write<uint32_t>(l.handle, rec);
    }
    std::string all;
    for (size_t i = 0; i < n; i++) {
        c.mem.write<uint16_t>(rec + kCellArray + uint32_t(i) * 2, uint16_t(all.size() | (cells.selected[i] ? 0x8000 : 0)));
        all += cells.data[i];
    }
    c.mem.write<uint16_t>(rec + kCellArray + uint32_t(n) * 2, uint16_t(all.size()));
    c.mem.write<int16_t>(rec + kMaxIndex, int16_t(n * 2));
    GuestAddr cellsH = c.mem.read<uint32_t>(rec + kCells);
    if (!cellsH) {
        cellsH = c.heap.calloc(1, 4);
        c.mem.write<uint32_t>(rec + kCells, cellsH);
    }
    GuestAddr block = c.heap.calloc(1, all.empty() ? 1 : uint32_t(all.size()));
    if (!all.empty()) c.mem.copyIn(block, all.data(), all.size());
    c.mem.write<uint32_t>(cellsH, block);
}

// The visible rect in cells: as many rows and columns as rView holds from visible's top left.
void updateVisible(ListView &l) {
    int ch = std::max<int>(1, l.f16(kCellSize)), cw = std::max<int>(1, l.f16(kCellSize + 2));
    int vh = l.f16(kRView + 4) - l.f16(kRView), vw = l.f16(kRView + 6) - l.f16(kRView + 2);
    int top = std::max<int>(l.f16(kVisible), l.f16(kDataBounds)), left = std::max<int>(l.f16(kVisible + 2), l.f16(kDataBounds + 2));
    l.s16(kVisible, top);
    l.s16(kVisible + 2, left);
    l.s16(kVisible + 4, std::min<int>(top + (vh + ch - 1) / ch, l.f16(kDataBounds + 4)));
    l.s16(kVisible + 6, std::min<int>(left + (vw + cw - 1) / cw, l.f16(kDataBounds + 6)));
}

// A cell's rect in the port's coordinates.
void cellRect(const ListView &l, int row, int col, int r[4]) {
    int ch = l.f16(kCellSize), cw = l.f16(kCellSize + 2);
    r[0] = l.f16(kRView) + (row - l.f16(kVisible)) * ch;
    r[1] = l.f16(kRView + 2) + (col - l.f16(kVisible + 2)) * cw;
    r[2] = r[0] + ch;
    r[3] = r[1] + cw;
}

uint32_t packCell(int row, int col) {
#if defined(B32_GUEST_BIG_ENDIAN)
    return uint32_t(uint16_t(row)) << 16 | uint16_t(col);
#else
    return uint32_t(uint16_t(col)) << 16 | uint16_t(row);
#endif
}
void cellArg(uint32_t packed, int &row, int &col) {
    int16_t v, h;
    b32::appkit::splitPoint(packed, v, h);
    row = v, col = h;
}

// Draws (or hilites) one cell: the program's definition through the refCon, or the standard one.
void drawCell(ListView &l, int row, int col, int message) {
    Call &c = l.c;
    Extra extra;
    {
        std::lock_guard guard(listsLock);
        extra = extras[l.handle];
    }
    if (!extra.draw || !l.valid(row, col)) return;
    if (row < l.f16(kVisible) || row >= l.f16(kVisible + 4) || col < l.f16(kVisible + 2) || col >= l.f16(kVisible + 6)) return;
    int r[4];
    cellRect(l, row, col, r);
    int i = l.indexOf(row, col);
    bool sel = l.selected(i);
    GuestAddr port = l.c.mem.read<uint32_t>(l.rec() + kPort);
    GuestAddr saved = b32::appkit::currentQuickDrawPort();
    if (port) b32::appkit::currentPort = port;
    if (extra.ownDef) {
        GuestAddr proc = extra.proc ? extra.proc : c.mem.read<uint32_t>(l.rec() + kRefCon);
        if (proc) {
            GuestAddr rect = c.heap.calloc(1, 8);
            const int16_t rr[4] = {int16_t(r[0]), int16_t(r[1]), int16_t(r[2]), int16_t(r[3])};
            c.mem.writeArray<int16_t>(rect, rr, 4);
            c.cpu.call(proc, {uint32_t(message), sel ? 1u : 0u, rect, packCell(row, col), uint32_t(l.offset(i)),
                              uint32_t(l.offset(i + 1) - l.offset(i)), l.handle});
            c.heap.free(rect);
        }
    } else if (message == kDrawMsg) {
        b32::appkit::qdEraseRect(c, r[0], r[1], r[2], r[3]);
        GuestAddr d = l.data();
        int a = l.offset(i), b = l.offset(i + 1);
        if (d && b > a) {
            b32::appkit::PortState st = b32::appkit::portState(b32::appkit::currentQuickDrawPort());
            CTFontRef font = b32::appkit::copyQuickDrawFont(st.textFont, st.textSize, st.textFace);
            int ascent = int(std::lround(CTFontGetAscent(font)));
            CFRelease(font);
            b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](b32::appkit::PortState &p) {
                p.penH = int16_t(r[1] + l.f16(kIndent + 2));
                p.penV = int16_t(r[0] + std::max<int>(l.f16(kIndent), ascent));
            });
            b32::appkit::qdDrawText(c, std::string(c.mem.ptr<char>(d + uint32_t(a)), size_t(b - a)));
        }
        if (sel) b32::appkit::qdInvertRect(c, r[0], r[1], r[2], r[3]);
    } else if (message == kHiliteMsg) {
        b32::appkit::qdInvertRect(c, r[0], r[1], r[2], r[3]);
    }
    b32::appkit::currentPort = saved;
}
void drawAll(ListView &l) {
    for (int row = l.f16(kVisible); row < l.f16(kVisible + 4); row++)
        for (int col = l.f16(kVisible + 2); col < l.f16(kVisible + 6); col++) drawCell(l, row, col, kDrawMsg);
}

// The procedures of RegisterListDefinition, by the LDEF's resource ID (under listsLock).
std::unordered_map<int16_t, GuestAddr> registeredDefs;

// A list definition's lInitMsg (0) or lCloseMsg (3), which come with no cell.
void tellDefinition(Call &c, GuestAddr proc, int message, GuestAddr handle) {
    GuestAddr rect = c.heap.calloc(1, 8);
    c.cpu.call(proc, {uint32_t(message), 0, rect, 0, 0, 0, handle});
    c.heap.free(rect);
}

GuestAddr newList(Call &c, GuestAddr rView, GuestAddr bounds, uint32_t cellSize, int16_t theProc, GuestAddr proc, GuestAddr window,
                  bool drawIt);
}  // namespace

// ListHandle LNew(const Rect *rView, const ListBounds *dataBounds, Point cSize, short theProc, WindowRef,
// Boolean drawIt, Boolean hasGrow, Boolean scrollHoriz, Boolean scrollVert)
B32_THUNK(_LNew) {
    GuestAddr rView = c.args.ptr(), bounds = c.args.ptr();
    uint32_t cellSize = c.args.u32();
    int16_t theProc = int16_t(c.args.u32());
    GuestAddr window = c.args.ptr(), proc = 0;
    bool drawIt = c.args.u32() & 0xFF;
    {
        std::lock_guard guard(listsLock);
        if (auto it = registeredDefs.find(theProc); it != registeredDefs.end()) proc = it->second;
    }
    c.ret(newList(c, rView, bounds, cellSize, theProc, proc, window, drawIt));
}
// OSStatus CreateCustomList(const Rect *rView, const ListBounds *dataBounds, Point cellSize, const ListDefSpec *,
// WindowRef, Boolean drawIt, Boolean hasGrow, Boolean scrollHoriz, Boolean scrollVert, ListHandle *outList): the
// ListDefSpec is { UInt32 defType, ListDefUPP userProc }, type 0 the program's procedure and 1 the standard text
// (Lists.h). The standard icon list (2) is drawn as text here. Praat's lists are of the first kind.
B32_THUNK(_CreateCustomList) {
    GuestAddr rView = c.args.ptr(), bounds = c.args.ptr();
    uint32_t cellSize = c.args.u32();
    GuestAddr spec = c.args.ptr(), window = c.args.ptr();
    bool drawIt = c.args.u32() & 0xFF;
    c.args.u32(), c.args.u32(), c.args.u32();
    GuestAddr out = c.args.ptr();
    GuestAddr proc = spec && !c.mem.read<uint32_t>(spec) ? c.mem.read<uint32_t>(spec + 4) : 0;
    GuestAddr handle = newList(c, rView, bounds, cellSize, 0, proc, window, drawIt);
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
// OSStatus RegisterListDefinition(SInt16 resID, ListDefSpec *): LNew's lists of that LDEF, drawn by the procedure.
B32_THUNK(_RegisterListDefinition) {
    int16_t id = int16_t(c.args.u32());
    GuestAddr spec = c.args.ptr();
    std::lock_guard guard(listsLock);
    if (spec && !c.mem.read<uint32_t>(spec)) registeredDefs[id] = c.mem.read<uint32_t>(spec + 4);
    else registeredDefs.erase(id);
    c.ret(0);
}
namespace {
GuestAddr newList(Call &c, GuestAddr rView, GuestAddr bounds, uint32_t cellSize, int16_t theProc, GuestAddr proc, GuestAddr window,
                  bool drawIt) {
    int cellV, cellH;
    {
        int16_t v, h;
        b32::appkit::splitPoint(cellSize, v, h);
        cellV = v, cellH = h;
    }
    GuestAddr handle = c.heap.calloc(1, 4), rec = c.heap.calloc(1, kCellArray + 64);
    c.mem.write<uint32_t>(handle, rec);
    for (uint32_t i = 0; i < 8; i++) {
        c.mem.write<uint8_t>(rec + kRView + i, c.mem.read<uint8_t>(rView + i));
        c.mem.write<uint8_t>(rec + kDataBounds + i, c.mem.read<uint8_t>(bounds + i));
    }
    c.mem.write<uint32_t>(rec + kPort, window);
    ListView l{c, handle};
    int cols = std::max(1, l.cols());
    if (cellV <= 0) {
        b32::appkit::PortState st = b32::appkit::portState(window ? window : b32::appkit::currentQuickDrawPort());
        CTFontRef font = b32::appkit::copyQuickDrawFont(st.textFont, st.textSize, st.textFace);
        cellV = int(std::ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)));
        CFRelease(font);
    }
    if (cellH <= 0) cellH = (l.f16(kRView + 6) - l.f16(kRView + 2)) / cols;
    l.s16(kCellSize, cellV);
    l.s16(kCellSize + 2, cellH);
    l.s16(kIndent, 0);
    l.s16(kIndent + 2, 4);
    l.s16(kVisible, l.f16(kDataBounds));
    l.s16(kVisible + 2, l.f16(kDataBounds + 2));
    c.mem.write<uint8_t>(rec + kLActive, 1);
    c.mem.write<uint32_t>(rec + kListDefProc, theProc && !proc ? b32::appkit::guestResource(c, 'LDEF', theProc) : 0);
    updateVisible(l);
    Cells cells;
    cells.data.assign(size_t(l.count()), std::string());
    cells.selected.assign(size_t(l.count()), false);
    writeCells(l, cells);
    {
        std::lock_guard guard(listsLock);
        extras[handle] = {drawIt, theProc != 0 || proc, proc};
    }
    if (proc) tellDefinition(c, proc, 0, handle);
    return handle;
}
}  // namespace
// void LDispose(ListHandle)
B32_THUNK(_LDispose) {
    GuestAddr handle = c.args.ptr(), proc = 0;
    {
        std::lock_guard guard(listsLock);
        if (auto it = extras.find(handle); it != extras.end()) proc = it->second.proc;
    }
    if (proc) tellDefinition(c, proc, 3, handle);
    std::lock_guard guard(listsLock);
    extras.erase(handle);
}
// short LAddRow(short count, short rowNum, ListHandle), LAddColumn(short count, short colNum, ListHandle): the new
// row or column's number (put at the end if rowNum is past it).
static void addLines(Call &c, bool rows) {
    int count = int16_t(c.args.u32()), at = int16_t(c.args.u32());
    GuestAddr handle = c.args.ptr();
    ListView l{c, handle};
    if (!l.rec() || count <= 0) return c.ret(uint32_t(int32_t(at)));
    Cells cells = readCells(l);
    int oldRows = l.rows(), oldCols = l.cols(), top = l.f16(kDataBounds), left = l.f16(kDataBounds + 2);
    int first = rows ? std::clamp(at, top, top + oldRows) : std::clamp(at, left, left + oldCols);
    int newRows = rows ? oldRows + count : std::max(oldRows, 0), newCols = rows ? std::max(oldCols, rows && oldCols == 0 ? 1 : oldCols) : oldCols + count;
    if (!rows && oldRows == 0) newRows = 0;
    Cells out;
    for (int r = 0; r < newRows; r++)
        for (int col = 0; col < newCols; col++) {
            int sr = r, sc = col;
            bool fresh = false;
            if (rows && r + top >= first && r + top < first + count) fresh = true;
            else if (rows && r + top >= first + count) sr = r - count;
            if (!rows && col + left >= first && col + left < first + count) fresh = true;
            else if (!rows && col + left >= first + count) sc = col - count;
            if (fresh || sr >= oldRows || sc >= oldCols) {
                out.data.push_back("");
                out.selected.push_back(false);
            } else {
                out.data.push_back(cells.data[size_t(sr * oldCols + sc)]);
                out.selected.push_back(cells.selected[size_t(sr * oldCols + sc)]);
            }
        }
    l.s16(kDataBounds + 4, top + newRows);
    l.s16(kDataBounds + 6, left + newCols);
    writeCells(l, out);
    updateVisible(l);
    bool draw;
    {
        std::lock_guard guard(listsLock);
        draw = extras[handle].draw;
    }
    if (draw) drawAll(l);
    c.ret(uint32_t(int32_t(first)));
}
B32_THUNK(_LAddRow) { addLines(c, true); }
B32_THUNK(_LAddColumn) { addLines(c, false); }
// void LDelRow(short count, short rowNum, ListHandle), LDelColumn(...): count 0 deletes them all.
static void deleteLines(Call &c, bool rows) {
    int count = int16_t(c.args.u32()), at = int16_t(c.args.u32());
    GuestAddr handle = c.args.ptr();
    ListView l{c, handle};
    if (!l.rec()) return;
    Cells cells = readCells(l);
    int oldRows = l.rows(), oldCols = l.cols(), top = l.f16(kDataBounds), left = l.f16(kDataBounds + 2);
    int first = rows ? at - top : at - left, total = rows ? oldRows : oldCols;
    if (count == 0) first = 0, count = total;
    count = std::max(0, std::min(count, total - first));
    Cells out;
    for (int r = 0; r < oldRows; r++)
        for (int col = 0; col < oldCols; col++) {
            if (rows && r >= first && r < first + count) continue;
            if (!rows && col >= first && col < first + count) continue;
            out.data.push_back(cells.data[size_t(r * oldCols + col)]);
            out.selected.push_back(cells.selected[size_t(r * oldCols + col)]);
        }
    if (rows) l.s16(kDataBounds + 4, top + oldRows - count);
    else l.s16(kDataBounds + 6, left + oldCols - count);
    writeCells(l, out);
    updateVisible(l);
}
B32_THUNK(_LDelRow) { deleteLines(c, true); }
B32_THUNK(_LDelColumn) { deleteLines(c, false); }
// void LSetCell(const void *data, short len, Cell, ListHandle), LAddToCell(...), LClrCell(Cell, ListHandle)
static void setCell(Call &c, bool append) {
    GuestAddr data = c.args.ptr();
    int len = int16_t(c.args.u32());
    int row, col;
    cellArg(c.args.u32(), row, col);
    GuestAddr handle = c.args.ptr();
    ListView l{c, handle};
    if (!l.rec() || !l.valid(row, col)) return;
    Cells cells = readCells(l);
    std::string bytes = data && len > 0 ? std::string(c.mem.ptr<char>(data), size_t(len)) : std::string();
    std::string &cell = cells.data[size_t(l.indexOf(row, col))];
    cell = append ? cell + bytes : bytes;
    writeCells(l, cells);
    drawCell(l, row, col, kDrawMsg);
}
B32_THUNK(_LSetCell) { setCell(c, false); }
B32_THUNK(_LAddToCell) { setCell(c, true); }
// void LGetCell(void *data, short *len, Cell, ListHandle): at most *len bytes copied, *len set to how many.
B32_THUNK(_LGetCell) {
    GuestAddr data = c.args.ptr(), lenPtr = c.args.ptr();
    int row, col;
    cellArg(c.args.u32(), row, col);
    ListView l{c, c.args.ptr()};
    if (!l.rec() || !lenPtr) return;
    if (!l.valid(row, col)) return c.mem.write<int16_t>(lenPtr, 0);
    int i = l.indexOf(row, col), a = l.offset(i), n = std::min<int>(l.offset(i + 1) - a, c.mem.read<int16_t>(lenPtr));
    if (data && n > 0) c.mem.copyIn(data, c.mem.ptr<char>(l.data() + uint32_t(a)), size_t(n));
    c.mem.write<int16_t>(lenPtr, int16_t(std::max(n, 0)));
}
// void LGetCellDataLocation(short *offset, short *len, Cell, ListHandle)
B32_THUNK(_LGetCellDataLocation) {
    GuestAddr offOut = c.args.ptr(), lenOut = c.args.ptr();
    int row, col;
    cellArg(c.args.u32(), row, col);
    ListView l{c, c.args.ptr()};
    int off = -1, len = 0;
    if (l.rec() && l.valid(row, col)) {
        int i = l.indexOf(row, col);
        off = l.offset(i), len = l.offset(i + 1) - off;
    }
    if (offOut) c.mem.write<int16_t>(offOut, int16_t(off));
    if (lenOut) c.mem.write<int16_t>(lenOut, int16_t(len));
}
// void LSetSelect(Boolean setIt, Cell, ListHandle): the cell's selection (with lOnlyOne the others cleared).
static void select(ListView &l, int row, int col, bool on) {
    if (!l.valid(row, col)) return;
    Cells cells = readCells(l);
    int i = l.indexOf(row, col);
    std::vector<int> changed;
    if (on && (l.c.mem.read<uint8_t>(l.rec() + kSelFlags) & kOnlyOne))
        for (size_t k = 0; k < cells.selected.size(); k++)
            if (cells.selected[k] && int(k) != i) cells.selected[k] = false, changed.push_back(int(k));
    if (cells.selected[size_t(i)] != on) cells.selected[size_t(i)] = on, changed.push_back(i);
    writeCells(l, cells);
    int cols = std::max(1, l.cols());
    for (int k : changed) drawCell(l, l.f16(kDataBounds) + k / cols, l.f16(kDataBounds + 2) + k % cols, kHiliteMsg);
}
B32_THUNK(_LSetSelect) {
    bool on = c.args.u32() & 0xFF;
    int row, col;
    cellArg(c.args.u32(), row, col);
    ListView l{c, c.args.ptr()};
    if (l.rec()) select(l, row, col, on);
}
// Boolean LGetSelect(Boolean next, Cell *, ListHandle): with next, the first selected cell at or after *cell
// (written back); without, whether *cell is selected.
B32_THUNK(_LGetSelect) {
    bool next = c.args.u32() & 0xFF;
    GuestAddr cellPtr = c.args.ptr();
    ListView l{c, c.args.ptr()};
    if (!l.rec() || !cellPtr) return c.ret(0);
    int row = c.mem.read<int16_t>(cellPtr), col = c.mem.read<int16_t>(cellPtr + 2);
    if (!next) return c.ret(l.valid(row, col) && l.selected(l.indexOf(row, col)) ? 1 : 0);
    int cols = std::max(1, l.cols());
    int start = l.valid(row, col) ? l.indexOf(row, col) : (row < l.f16(kDataBounds) ? 0 : l.count());
    for (int i = std::max(start, 0); i < l.count(); i++)
        if (l.selected(i)) {
            c.mem.write<int16_t>(cellPtr, int16_t(l.f16(kDataBounds) + i / cols));
            c.mem.write<int16_t>(cellPtr + 2, int16_t(l.f16(kDataBounds + 2) + i % cols));
            return c.ret(1);
        }
    c.ret(0);
}
// void LCellSize(Point, ListHandle); Boolean LNextCell(Boolean hNext, Boolean vNext, Cell *, ListHandle): the next cell along the row, down the column or both.
B32_THUNK(_LCellSize) {
    const uint32_t size = c.args.u32();
    ListView l{c, c.args.ptr()};
    if (!l.rec()) return;
    l.s16(kCellSize, int16_t(size & 0xFFFF));
    l.s16(kCellSize + 2, int16_t(size >> 16));
}
B32_THUNK(_LNextCell) {
    const bool across = c.args.u32() & 0xFF, down = c.args.u32() & 0xFF;
    const GuestAddr cell = c.args.ptr();
    ListView l{c, c.args.ptr()};
    if (!l.rec() || !cell) return c.ret(0);
    int row = c.mem.read<int16_t>(cell), col = c.mem.read<int16_t>(cell + 2);
    if (across) col++;
    if (across && down && !l.valid(row, col)) row++, col = l.f16(kDataBounds + 2);
    if (down && !across) row++;
    if (!l.valid(row, col)) return c.ret(0);
    c.mem.write<int16_t>(cell, int16_t(row));
    c.mem.write<int16_t>(cell + 2, int16_t(col));
    c.ret(1);
}
// void LRect(Rect *cellRect, Cell, ListHandle)
B32_THUNK(_LRect) {
    GuestAddr out = c.args.ptr();
    int row, col;
    cellArg(c.args.u32(), row, col);
    ListView l{c, c.args.ptr()};
    if (!out || !l.rec()) return;
    int r[4] = {0, 0, 0, 0};
    if (l.valid(row, col)) cellRect(l, row, col, r);
    const int16_t rr[4] = {int16_t(r[0]), int16_t(r[1]), int16_t(r[2]), int16_t(r[3])};
    c.mem.writeArray<int16_t>(out, rr, 4);
}
// void LSetDrawingMode(Boolean drawIt, ListHandle): no redraw when turned on.
B32_THUNK(_LSetDrawingMode) {
    bool on = c.args.u32() & 0xFF;
    GuestAddr handle = c.args.ptr();
    std::lock_guard guard(listsLock);
    extras[handle].draw = on;
}
// void LUpdate(RgnHandle, ListHandle), LDraw(Cell, ListHandle): the visible cells drawn.
B32_THUNK(_LUpdate) {
    c.args.ptr();
    ListView l{c, c.args.ptr()};
    if (l.rec()) drawAll(l);
}
B32_THUNK(_LDraw) {
    int row, col;
    cellArg(c.args.u32(), row, col);
    ListView l{c, c.args.ptr()};
    if (l.rec()) drawCell(l, row, col, kDrawMsg);
}
// void LSize(short width, short height, ListHandle): rView resized from its top left.
B32_THUNK(_LSize) {
    int w = int16_t(c.args.u32()), h = int16_t(c.args.u32());
    ListView l{c, c.args.ptr()};
    if (!l.rec()) return;
    l.s16(kRView + 4, l.f16(kRView) + h);
    l.s16(kRView + 6, l.f16(kRView + 2) + w);
    updateVisible(l);
}
// void LScroll(short dCols, short dRows, ListHandle): visible moved, kept inside the data.
B32_THUNK(_LScroll) {
    int dc = int16_t(c.args.u32()), dr = int16_t(c.args.u32());
    ListView l{c, c.args.ptr()};
    if (!l.rec()) return;
    int vr = l.f16(kVisible + 4) - l.f16(kVisible), vc = l.f16(kVisible + 6) - l.f16(kVisible + 2);
    int top = std::clamp<int>(l.f16(kVisible) + dr, l.f16(kDataBounds), std::max<int>(l.f16(kDataBounds), l.f16(kDataBounds + 4) - vr));
    int left = std::clamp<int>(l.f16(kVisible + 2) + dc, l.f16(kDataBounds + 2), std::max<int>(l.f16(kDataBounds + 2), l.f16(kDataBounds + 6) - vc));
    l.s16(kVisible, top);
    l.s16(kVisible + 2, left);
    updateVisible(l);
    bool draw;
    {
        std::lock_guard guard(listsLock);
        draw = extras[l.handle].draw;
    }
    if (draw) drawAll(l);
}
// Boolean LClick(Point, EventModifiers, ListHandle): the cell under the point selected; true for a second click on
// the same cell within the double-click time. lastClick, clikTime and clikLoc kept in the record.
B32_THUNK(_LClick) {
    int16_t v, h;
    b32::appkit::splitPoint(c.args.u32(), v, h);
    c.args.u32();
    ListView l{c, c.args.ptr()};
    if (!l.rec()) return c.ret(0);
    int ch = std::max<int>(1, l.f16(kCellSize)), cw = std::max<int>(1, l.f16(kCellSize + 2));
    int row = l.f16(kVisible) + (v - l.f16(kRView)) / ch, col = l.f16(kVisible + 2) + (h - l.f16(kRView + 2)) / cw;
    if (v < l.f16(kRView) || h < l.f16(kRView + 2) || !l.valid(row, col)) return c.ret(0);
    uint32_t now = uint32_t(NSProcessInfo.processInfo.systemUptime * 60);
    GuestAddr rec = l.rec();
    int lastRow = c.mem.read<int16_t>(rec + kLastClick), lastCol = c.mem.read<int16_t>(rec + kLastClick + 2);
    bool twice = lastRow == row && lastCol == col && now - c.mem.read<uint32_t>(rec + kClikTime) <= 30;
    select(l, row, col, true);
    rec = l.rec();
    c.mem.write<int16_t>(rec + kLastClick, int16_t(row));
    c.mem.write<int16_t>(rec + kLastClick + 2, int16_t(col));
    c.mem.write<uint32_t>(rec + kClikTime, now);
    c.mem.write<int16_t>(rec + kClikLoc, v);
    c.mem.write<int16_t>(rec + kClikLoc + 2, h);
    c.ret(twice ? 1 : 0);
}
// Boolean LSearch(const void *data, short len, ListSearchUPP, Cell *, ListHandle): the first cell at or after *cell
// whose bytes match, without regard to case (as IUMagIDString's default comparison); the given procedure isn't
// called.
B32_THUNK(_LSearch) {
    GuestAddr data = c.args.ptr();
    int len = int16_t(c.args.u32());
    c.args.ptr();
    GuestAddr cellPtr = c.args.ptr();
    ListView l{c, c.args.ptr()};
    if (!l.rec() || !cellPtr) return c.ret(0);
    std::string want = data && len > 0 ? std::string(c.mem.ptr<char>(data), size_t(len)) : std::string();
    auto lower = [](std::string s) { for (char &ch : s) ch = char(std::tolower(uint8_t(ch))); return s; };
    want = lower(want);
    Cells cells = readCells(l);
    int row = c.mem.read<int16_t>(cellPtr), col = c.mem.read<int16_t>(cellPtr + 2), cols = std::max(1, l.cols());
    int start = l.valid(row, col) ? l.indexOf(row, col) : 0;
    for (int i = start; i < int(cells.data.size()); i++)
        if (lower(cells.data[size_t(i)]) == want) {
            c.mem.write<int16_t>(cellPtr, int16_t(l.f16(kDataBounds) + i / cols));
            c.mem.write<int16_t>(cellPtr + 2, int16_t(l.f16(kDataBounds + 2) + i % cols));
            return c.ret(1);
        }
    c.ret(0);
}
// void LActivate(Boolean, ListHandle)
B32_THUNK(_LActivate) {
    bool on = c.args.u32() & 0xFF;
    ListView l{c, c.args.ptr()};
    if (l.rec()) c.mem.write<uint8_t>(l.rec() + kLActive, on ? 1 : 0);
}

// Carbon's accessors of the record (Lists.h). Those of a Rect, ListBounds, Point or Cell copy it to the caller's and
// return that address: Rect *GetListViewBounds(ListHandle, Rect *) and so on.
namespace {
void getField(Call &c, uint32_t at, uint32_t size) {
    GuestAddr list = c.args.ptr(), out = c.args.ptr(), rec = c.mem.read<uint32_t>(list);
    for (uint32_t i = 0; i < size; i += 2) c.mem.write<int16_t>(out + i, c.mem.read<int16_t>(rec + at + i));
    c.ret(out);
}
void setField(Call &c, uint32_t at, uint32_t size) {
    GuestAddr list = c.args.ptr(), from = c.args.ptr(), rec = c.mem.read<uint32_t>(list);
    for (uint32_t i = 0; i < size; i += 2) c.mem.write<int16_t>(rec + at + i, c.mem.read<int16_t>(from + i));
}
void getWord(Call &c, uint32_t at) { c.ret(c.mem.read<uint32_t>(c.mem.read<uint32_t>(c.args.ptr()) + at)); }
void setWord(Call &c, uint32_t at) {
    GuestAddr rec = c.mem.read<uint32_t>(c.args.ptr());
    c.mem.write<uint32_t>(rec + at, c.args.u32());
}
void getByte(Call &c, uint32_t at) { c.ret(c.mem.read<uint8_t>(c.mem.read<uint32_t>(c.args.ptr()) + at)); }
void setByte(Call &c, uint32_t at) {
    GuestAddr rec = c.mem.read<uint32_t>(c.args.ptr());
    c.mem.write<uint8_t>(rec + at, uint8_t(c.args.u32()));
}
}  // namespace
B32_THUNK(_GetListViewBounds) { getField(c, 0, 8); }
B32_THUNK(_GetListCellIndent) { getField(c, 12, 4); }
B32_THUNK(_GetListCellSize) { getField(c, 16, 4); }
B32_THUNK(_GetListVisibleCells) { getField(c, 20, 8); }
B32_THUNK(_GetListClickLocation) { getField(c, 44, 4); }
B32_THUNK(_GetListMouseLocation) { getField(c, 48, 4); }
B32_THUNK(_GetListDataBounds) { getField(c, 72, 8); }
B32_THUNK(_SetListCellIndent) { setField(c, 12, 4); }
B32_THUNK(_SetListLastClick) { setField(c, 56, 4); }
// void SetListViewBounds(ListHandle, const Rect *): the visible cells counted again.
B32_THUNK(_SetListViewBounds) {
    GuestAddr list = c.args.ptr(), from = c.args.ptr(), rec = c.mem.read<uint32_t>(list);
    for (uint32_t i = 0; i < 8; i += 2) c.mem.write<int16_t>(rec + i, c.mem.read<int16_t>(from + i));
    ListView l{c, list};
    updateVisible(l);
}
B32_THUNK(_GetListPort) { getWord(c, 8); }
B32_THUNK(_GetListVerticalScrollBar) { getWord(c, 28); }
B32_THUNK(_GetListHorizontalScrollBar) { getWord(c, 32); }
B32_THUNK(_GetListClickTime) { getWord(c, 40); }
B32_THUNK(_GetListClickLoop) { getWord(c, 52); }
B32_THUNK(_GetListRefCon) { getWord(c, 60); }
B32_THUNK(_GetListDefinition) { getWord(c, 64); }
B32_THUNK(_GetListUserHandle) { getWord(c, 68); }
B32_THUNK(_GetListDataHandle) { getWord(c, 80); }
B32_THUNK(_SetListPort) { setWord(c, 8); }
B32_THUNK(_SetListClickTime) { setWord(c, 40); }
B32_THUNK(_SetListClickLoop) { setWord(c, 52); }
B32_THUNK(_SetListRefCon) { setWord(c, 60); }
B32_THUNK(_SetListUserHandle) { setWord(c, 68); }
B32_THUNK(_GetListActive) { getByte(c, 37); }
B32_THUNK(_GetListFlags) { getByte(c, 39); }
B32_THUNK(_GetListSelectionFlags) { getByte(c, 36); }
B32_THUNK(_SetListFlags) { setByte(c, 39); }
B32_THUNK(_SetListSelectionFlags) { setByte(c, 36); }
