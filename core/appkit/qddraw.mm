// Classic QuickDraw's drawing, for programs that draw with QuickDraw itself rather than into pixels of their own
// (a classic PowerPC program such as Cythera): rectangles, ovals, round rects, polygons and regions filled, framed,
// painted, erased and inverted with the pen's pattern and transfer mode; lines; text; PICT pictures; CopyBits and
// its masked forms. Everything is drawn into a port's pixels in the guest's memory: a GWorld's own, or, for a
// window's port, the screen framebuffer at the window's place (quickdraw.mm), which carbon_ui.mm shows in the
// window. 1-, 8-, 16- and 32-bit pixels; an 8-bit port's colours are looked up in its colour table.
//
// The rules are Inside Macintosh's (Imaging With QuickDraw, 1994), as remembered where the book wasn't to hand:
// a pattern lines up with the port's local coordinates; the pen hangs below and to the right of the point it
// draws at; a frame lies inside its rect; the clip region and the port's rect both clip.

#include "core/appkit/moviewriter.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/Fonts.h"
#include "core/appkit/QuickDraw.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <climits>
#include <CoreText/CoreText.h>
#include <ImageIO/ImageIO.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <iterator>
#include <mutex>
#include <unordered_map>
#include <set>
#include <vector>

using namespace b32;
using b32::appkit::PortState;
using b32::appkit::QDColor;

namespace b32::appkit {
void showAfterCopyInto(Runtime &rt, GuestAddr dstBase);  // quickdraw.mm: a view's port or the screen's windows shown
}

namespace {

// Transfer modes: the pattern ones (8-15; 12-15 the same with the pattern inverted), the source ones (0-7), and
// transparent.
constexpr int kPatCopy = 8, kPatOr = 9, kPatXor = 10, kPatBic = 11, kNotPatCopy = 12;
constexpr int kSrcCopy = 0, kSrcOr = 1, kSrcXor = 2, kSrcBic = 3, kNotSrcCopy = 4, kNotSrcOr = 5, kNotSrcXor = 6,
              kNotSrcBic = 7, kTransparent = 36;

uint32_t rgbOf(QDColor c) { return uint32_t(c.red >> 8) << 16 | uint32_t(c.green >> 8) << 8 | (c.blue >> 8); }

// --- colour tables ---------------------------------------------------------------------------------

// A colour table (CTabHandle: ctSeed 0, ctFlags 4, ctSize 6, then ColorSpec { value, red, green, blue }), read,
// with a cache from 15-bit colours to the nearest entry.
struct Palette {
    uint32_t rgb[256] = {};
    int count = 0;
    std::vector<uint16_t> nearest = std::vector<uint16_t>(32768, 0xFFFF);
};
std::mutex palettesLock;
std::unordered_map<GuestAddr, std::pair<uint64_t, Palette *>> palettes;  // by table block, with its bytes' hash

Palette *paletteOf(GuestMemory &mem, GuestAddr tableHandle) {
    GuestAddr table = tableHandle ? mem.read<uint32_t>(tableHandle) : 0;
    if (!table) return nullptr;
    int size = std::min(255, int(mem.read<int16_t>(table + 6))) + 1;
    if (size <= 0) return nullptr;
    bool device = mem.read<uint16_t>(table + 4) & 0x8000;
    uint64_t hash = 1469598103934665603ull;
    for (int i = 0; i < size * 8 + 8; i++) hash = (hash ^ mem.read<uint8_t>(table + uint32_t(i))) * 1099511628211ull;
    std::lock_guard guard(palettesLock);
    auto &slot = palettes[table];
    if (slot.second && slot.first == hash) return slot.second;
    delete slot.second;
    auto *p = new Palette;
    p->count = size;
    for (int i = 0; i < size; i++) {
        GuestAddr spec = table + 8 + uint32_t(i) * 8;
        int index = device ? i : (mem.read<int16_t>(spec) & 0xFF);
        p->rgb[index] = uint32_t(mem.read<uint16_t>(spec + 2) >> 8) << 16 | uint32_t(mem.read<uint16_t>(spec + 4) >> 8) << 8 |
                        (mem.read<uint16_t>(spec + 6) >> 8);
        p->count = std::max(p->count, index + 1);
    }
    slot = {hash, p};
    return p;
}

int nearestIndex(Palette *p, uint32_t rgb) {
    if (!p) return 0;
    uint32_t key = (rgb >> 9 & 0x7C00) | (rgb >> 6 & 0x03E0) | (rgb >> 3 & 0x001F);
    uint16_t &cached = p->nearest[key];
    if (cached != 0xFFFF) {
        if (p->rgb[cached] == rgb) return cached;
    }
    int r = rgb >> 16 & 0xFF, g = rgb >> 8 & 0xFF, b = rgb & 0xFF, best = 0;
    long bestDistance = -1;
    for (int i = 0; i < p->count; i++) {
        int dr = int(p->rgb[i] >> 16 & 0xFF) - r, dg = int(p->rgb[i] >> 8 & 0xFF) - g, db = int(p->rgb[i] & 0xFF) - b;
        long d = long(dr) * dr * 3 + long(dg) * dg * 4 + long(db) * db * 2;
        if (bestDistance < 0 || d < bestDistance) bestDistance = d, best = i;
        if (d == 0) break;
    }
    cached = uint16_t(best);
    return best;
}

// --- regions ---------------------------------------------------------------------------------------

// A region as QuickDraw stores it: rgnSize 0, rgnBBox 2; a rectangle when the size is 10, else rows from 10: a y,
// the x's where being inside changes against the row before, 0x7FFF, and a last 0x7FFF.
struct Region {
    int top = 0, left = 0, bottom = 0, right = 0;
    bool rect = true;
    std::vector<std::pair<int, std::vector<int>>> rows;
    bool empty() const { return bottom <= top || right <= left; }
};
Region regionFromBytes(const uint8_t *p, size_t size, bool bigEndian) {
    auto rd = [&](size_t at) -> int {
        if (at + 2 > size) return 0x7FFF;
        return int16_t(bigEndian ? (p[at] << 8 | p[at + 1]) : (p[at + 1] << 8 | p[at]));
    };
    Region r;
    int rgnSize = rd(0) & 0xFFFF;
    r.top = rd(2), r.left = rd(4), r.bottom = rd(6), r.right = rd(8);
    if (rgnSize <= 10 || size <= 10) return r;
    r.rect = false;
    size_t at = 10;
    while (at + 2 <= std::min<size_t>(size, size_t(rgnSize))) {
        int y = rd(at);
        at += 2;
        if (y == 0x7FFF) break;
        std::vector<int> xs;
        while (at + 2 <= size) {
            int x = rd(at);
            at += 2;
            if (x == 0x7FFF) break;
            xs.push_back(x);
        }
        r.rows.push_back({y, xs});
    }
    return r;
}
std::vector<uint8_t> regionBytes(GuestMemory &mem, GuestAddr handle) {
    GuestAddr block = handle ? mem.read<uint32_t>(handle) : 0;
    if (!block) return {};
    uint32_t size = mem.read<uint16_t>(block);
    if (size < 10) size = 10;
    std::vector<uint8_t> bytes(size);
    for (uint32_t i = 0; i < size; i++) bytes[i] = mem.read<uint8_t>(block + i);
    return bytes;  // the guest's byte order
}
constexpr bool kGuestBigEndian =
#if defined(B32_GUEST_BIG_ENDIAN)
    true;
#else
    false;
#endif
Region readRegion(GuestMemory &mem, GuestAddr handle) {
    std::vector<uint8_t> b = regionBytes(mem, handle);
    return b.empty() ? Region{} : regionFromBytes(b.data(), b.size(), kGuestBigEndian);
}

// Walks a region's rows from its top: the x pairs [x0, x1) inside at each y.
struct RegionWalker {
    const Region &r;
    size_t next = 0;
    std::vector<int> active;
    int y;
    explicit RegionWalker(const Region &region) : r(region), y(region.top) {}
    // The spans at row `row` (rows must be asked in increasing order).
    const std::vector<int> &at(int row) {
        while (next < r.rows.size() && r.rows[next].first <= row) {
            for (int x : r.rows[next].second) {
                auto it = std::lower_bound(active.begin(), active.end(), x);
                if (it != active.end() && *it == x) active.erase(it);
                else active.insert(it, x);
            }
            next++;
        }
        return active;
    }
};

// --- surfaces --------------------------------------------------------------------------------------

// Where drawing in a port lands: pixels with their bounds (the pixmap's coordinates), how local coordinates map
// onto them (x + dx), the clip in pixmap coordinates, and the port's clip region (local coordinates).
struct Surface {
    GuestMemory *mem = nullptr;
    GuestAddr base = 0;
    uint32_t rowBytes = 0;
    int depth = 0;
    int top = 0, left = 0, bottom = 0, right = 0;
    int dx = 0, dy = 0;
    int clipTop = 0, clipLeft = 0, clipBottom = 0, clipRight = 0;
    Palette *palette = nullptr;
    Region clip;
    bool hasClip = false;
    GuestAddr port = 0;
    bool window = false;
    // A 32-bit map's bytes B, G, R, x (its PixMap's pixelFormat 'BGRA': an i386 program's screen, windows and view
    // ports, in the host's order) rather than x, R, G, B (k32ARGBPixelFormat, a GWorld's: Nanosaur 2 swaps its
    // calibration pictures' words to ARGB on Intel, as their bytes were on Mac OS X).
    bool bgra = false;
    // And with red and blue exchanged: 'ABGR' (x, B, G, R) and 'RGBA' (R, G, B, x). Bryce copies its pictures from a PixMap with 'ABGR'.
    bool swapped = false;
    void setFormat32(uint32_t format) {
        bgra = format == b32::appkit::kPixelFormatBGRA || format == 'RGBA';
        swapped = format == 'ABGR' || format == 'RGBA';
    }
    // xRGB from or to the bytes of a pixel.
    uint32_t rgbFrom(const uint8_t *q) const {
        const uint32_t v = bgra ? uint32_t(q[2]) << 16 | uint32_t(q[1]) << 8 | q[0] : uint32_t(q[1]) << 16 | uint32_t(q[2]) << 8 | q[3];
        return swapped ? (v & 0xFF) << 16 | (v & 0xFF00) | v >> 16 : v;
    }
    void rgbTo(uint8_t *q, uint32_t v, uint8_t alpha) const {
        if (swapped) v = (v & 0xFF) << 16 | (v & 0xFF00) | (v >> 16 & 0xFF);
        if (bgra) q[0] = uint8_t(v), q[1] = uint8_t(v >> 8), q[2] = uint8_t(v >> 16), q[3] = alpha;
        else q[0] = alpha, q[1] = uint8_t(v >> 16), q[2] = uint8_t(v >> 8), q[3] = uint8_t(v);
    }
    // Values written have the pixel's alpha in their top byte (a QuickTime image with alpha drawn into a 32-bit GWorld);
    // otherwise a pixel written is opaque.
    bool keepAlpha = false;
    // A 16-bit map's pixelFormat when it names one (NewGWorldFromPtr's 'L565', 'B565', 'L555', 'B555': Jane's Hotel
    // draws in 'L565'): read and written with that layout and byte order, as the 1555 value the rest takes. 0: 1555
    // words in the guest's order.
    uint32_t format16 = 0;
    std::vector<std::array<int, 4>> covered;  // pixmap rects of windows in front, left alone (a window's visRgn)
};
uint32_t format16Of(GuestMemory &mem, GuestAddr pixMap, int depth) {
    if (depth != 16) return 0;
    uint32_t f = mem.read<uint32_t>(pixMap + 38);
    return f == 'L565' || f == 'B565' || f == 'L555' || f == 'B555' ? f : 0;
}

bool surfaceForPort(Runtime &rt, GuestAddr port, Surface &s) {
    if (!port) return false;
    GuestMemory &mem = rt.mem();
    s.mem = &mem;
    s.port = port;
    PortState state = b32::appkit::portState(port);
    s.window = b32::appkit::syncWindowPort(rt, port);
    if (s.window || b32::appkit::isWorldPort(port)) {
        GuestAddr handle = mem.read<uint32_t>(port + b32::appkit::kPortPixMap);
        GuestAddr map = handle ? mem.read<uint32_t>(handle) : 0;
        if (!map) return false;
        s.base = b32::appkit::pixelsOf(mem, map);
        uint16_t rb = mem.read<uint16_t>(map + 4);
        s.rowBytes = rb & 0x3FFF;
        s.top = mem.read<int16_t>(map + 6), s.left = mem.read<int16_t>(map + 8);
        s.bottom = mem.read<int16_t>(map + 10), s.right = mem.read<int16_t>(map + 12);
        s.depth = (rb & 0x8000) ? mem.read<int16_t>(map + 32) : 1;
        if (s.depth <= 8 && s.depth > 1) s.palette = paletteOf(mem, mem.read<uint32_t>(map + 42));
        if (s.depth == 32) s.setFormat32(mem.read<uint32_t>(map + 38));
        s.format16 = format16Of(mem, map, s.depth);
        // The port's rect clips too.
        GuestAddr rect = port + b32::appkit::kPortRect;
        int pt = mem.read<int16_t>(rect), pl = mem.read<int16_t>(rect + 2), pb = mem.read<int16_t>(rect + 4),
            pr = mem.read<int16_t>(rect + 6);
        s.clipTop = std::max<int>(s.top, pt), s.clipLeft = std::max<int>(s.left, pl);
        s.clipBottom = std::min<int>(s.bottom, pb), s.clipRight = std::min<int>(s.right, pr);
        if (pb <= pt || pr <= pl) s.clipTop = s.top, s.clipLeft = s.left, s.clipBottom = s.bottom, s.clipRight = s.right;
    } else {
        return false;
    }
    if (s.window) {  // windows in front, in the pixmap's coordinates (its bounds put the screen's origin at -top, -left)
        std::vector<std::array<int, 4>> above;
        b32::appkit::windowsAbove(port, above);
        for (auto &r : above) s.covered.push_back({r[0] + s.top, r[1] + s.left, r[2] + s.top, r[3] + s.left});
    } else if (b32::appkit::wmgrDrawingFor && port == b32::appkit::wmgrPort(rt)) {  // a window's frame: global coordinates
        b32::appkit::windowsAbove(b32::appkit::wmgrDrawingFor, s.covered);
    }
    if (!state.updateClip.empty()) {  // an update being drawn: the clip less what lies outside the update region
        std::vector<uint8_t> clip = state.updateClip;
        if (!state.clip.empty()) {
            std::vector<uint8_t> own = state.clip;
            if (!kGuestBigEndian)
                for (size_t i = 0; i + 1 < own.size(); i += 2) std::swap(own[i], own[i + 1]);
            clip = b32::appkit::combineRegionRecords(1 /* kB32RegionSect */, own, state.updateClip);
        }
        s.clip = regionFromBytes(clip.data(), clip.size(), true);
        s.hasClip = true;
        s.clipTop = std::max(s.clipTop, s.clip.top + s.dy), s.clipBottom = std::min(s.clipBottom, s.clip.bottom + s.dy);
        s.clipLeft = std::max(s.clipLeft, s.clip.left + s.dx), s.clipRight = std::min(s.clipRight, s.clip.right + s.dx);
    } else if (!state.clip.empty()) {
        s.clip = regionFromBytes(state.clip.data(), state.clip.size(), kGuestBigEndian);
        s.hasClip = true;
        s.clipTop = std::max(s.clipTop, s.clip.top + s.dy), s.clipBottom = std::min(s.clipBottom, s.clip.bottom + s.dy);
        s.clipLeft = std::max(s.clipLeft, s.clip.left + s.dx), s.clipRight = std::min(s.clipRight, s.clip.right + s.dx);
    }
    return s.base && s.rowBytes && s.clipBottom > s.clipTop && s.clipRight > s.clipLeft;
}

// A surface for a BitMap or PixMap as CopyBits is handed one (baseAddr 0, rowBytes 4, bounds 6; a PixMap's
// pixelSize 32, pmTable 42), unclipped.
Surface surfaceForBits(GuestMemory &mem, GuestAddr map) {
    Surface s;
    s.mem = &mem;
    // A colour port's portBits (&port->portBits, at 2): its "baseAddr" is the port's PixMap handle and its "rowBytes"
    // the portVersion, 0xC000, which says so (Imaging With QuickDraw, CopyBits with a CGrafPort's portBits).
    // A PixMap 4096 or more pixels wide at 32 bits has the same two bits in its rowBytes (0x8000 and a row of 0x4000
    // bytes or more; a 15360-wide GWorld when QDGetPictureBounds gave frames unswapped): there the first field is the
    // pixels, so the "handle" is taken as one only if it leads to a PixMap.
    if ((mem.read<uint16_t>(map + 4) & 0xC000) == 0xC000)
        if (GuestAddr handle = mem.read<uint32_t>(map); handle && mem.isMapped(handle) && mem.isMapped(handle + 3))
            if (GuestAddr pixMap = mem.read<uint32_t>(handle); pixMap && mem.isMapped(pixMap) && mem.isMapped(pixMap + 49) &&
                                                               (mem.read<uint16_t>(pixMap + 4) & 0x8000))
                map = pixMap;
    s.base = b32::appkit::pixelsOf(mem, map);
    uint16_t rb = mem.read<uint16_t>(map + 4);
    s.rowBytes = rb & 0x3FFF;
    s.top = mem.read<int16_t>(map + 6), s.left = mem.read<int16_t>(map + 8);
    s.bottom = mem.read<int16_t>(map + 10), s.right = mem.read<int16_t>(map + 12);
    s.depth = (rb & 0x8000) ? mem.read<int16_t>(map + 32) : 1;
    if (s.depth <= 8 && s.depth > 1) s.palette = paletteOf(mem, mem.read<uint32_t>(map + 42));
    if (s.depth == 32) s.setFormat32(mem.read<uint32_t>(map + 38));
    s.format16 = (rb & 0x8000) ? format16Of(mem, map, s.depth) : 0;
    s.clipTop = s.top, s.clipLeft = s.left, s.clipBottom = s.bottom, s.clipRight = s.right;
    return s;
}

uint8_t *rowAt(const Surface &s, int y) { return s.mem->ptr<uint8_t>(s.base + uint32_t(y - s.top) * s.rowBytes); }

uint32_t getRaw(const Surface &s, int x, int y) {
    uint8_t *row = rowAt(s, y);
    uint32_t c = uint32_t(x - s.left);
    GuestAddr at = s.base + uint32_t(y - s.top) * s.rowBytes;
    switch (s.depth) {
    case 32: {
        const uint8_t *q = s.mem->ptr<uint8_t>(at + c * 4);
        return s.rgbFrom(q);
    }
    case 16: {
        if (!s.format16) return s.mem->read<uint16_t>(at + c * 2);
        const uint8_t *q = s.mem->ptr<uint8_t>(at + c * 2);
        uint16_t w = s.format16 >> 24 == 'L' ? uint16_t(q[0] | q[1] << 8) : uint16_t(q[0] << 8 | q[1]);
        if ((s.format16 & 0xFFFF) == '65') w = uint16_t((w >> 1 & 0x7FE0) | (w & 0x1F));  // 565 to 555
        return w & 0x7FFF;
    }
    case 8: return row[c];
    case 4: return (row[c / 2] >> (c & 1 ? 0 : 4)) & 0xF;
    case 2: return (row[c / 4] >> (6 - 2 * (c & 3))) & 3;
    case 1: return (row[c / 8] >> (7 - (c & 7))) & 1;
    default: return 0;
    }
}
// 32-bit pixels are xRGB in the map's byte order (Surface::bgra), 16-bit ones xRGB 1555 words in the guest's.
void putRaw(const Surface &s, int x, int y, uint32_t v) {
    uint8_t *row = rowAt(s, y);
    uint32_t c = uint32_t(x - s.left);
    GuestAddr at = s.base + uint32_t(y - s.top) * s.rowBytes;
    switch (s.depth) {
    case 32: {
        uint8_t *q = s.mem->ptr<uint8_t>(at + c * 4);
        const uint8_t alpha = s.keepAlpha ? uint8_t(v >> 24) : 0xFF;
        s.rgbTo(q, v, alpha);
        break;
    }
    case 16: {
        if (!s.format16) {
            s.mem->write<uint16_t>(at + c * 2, uint16_t(v));
            break;
        }
        uint16_t w = uint16_t(v & 0x7FFF);
        if ((s.format16 & 0xFFFF) == '65') w = uint16_t((w & 0x7FE0) << 1 | (w >> 4 & 0x20) | (w & 0x1F));  // 555 to 565
        uint8_t *q = s.mem->ptr<uint8_t>(at + c * 2);
        if (s.format16 >> 24 == 'L') q[0] = uint8_t(w), q[1] = uint8_t(w >> 8);
        else q[0] = uint8_t(w >> 8), q[1] = uint8_t(w);
        break;
    }
    case 8: row[c] = uint8_t(v); break;
    case 4: {
        int shift = c & 1 ? 0 : 4;
        row[c / 2] = uint8_t((row[c / 2] & ~(0xF << shift)) | ((v & 0xF) << shift));
        break;
    }
    case 2: {
        int shift = 6 - 2 * int(c & 3);
        row[c / 4] = uint8_t((row[c / 4] & ~(3 << shift)) | ((v & 3) << shift));
        break;
    }
    case 1: {
        uint8_t bit = uint8_t(0x80 >> (c & 7));
        row[c / 8] = v ? row[c / 8] | bit : row[c / 8] & ~bit;
        break;
    }
    default: break;
    }
}
// A colour as a pixel value of the surface, and back.
uint32_t valueOf(const Surface &s, uint32_t rgb) {
    switch (s.depth) {
    case 32: return rgb;
    case 16: return (rgb >> 9 & 0x7C00) | (rgb >> 6 & 0x03E0) | (rgb >> 3 & 0x001F);
    case 1: return ((rgb >> 16 & 0xFF) * 299 + (rgb >> 8 & 0xFF) * 587 + (rgb & 0xFF) * 114) < 128000 ? 1 : 0;
    default: return s.palette ? uint32_t(nearestIndex(s.palette, rgb)) : 0;
    }
}
uint32_t rgbOfValue(const Surface &s, uint32_t v) {
    switch (s.depth) {
    case 32: return v & 0xFFFFFF;
    case 16: {
        uint32_t r = v >> 10 & 31, g = v >> 5 & 31, b = v & 31;
        return (r << 3 | r >> 2) << 16 | (g << 3 | g >> 2) << 8 | (b << 3 | b >> 2);
    }
    case 1:  // white and black, or the map's own two colours where it was given them (a 1-bit pixel pattern)
        if (s.palette && int(v) < s.palette->count) return s.palette->rgb[v];
        return v ? 0 : 0xFFFFFF;
    default: return s.palette && int(v) < s.palette->count ? s.palette->rgb[v] : 0;
    }
}
uint32_t inverted(const Surface &s, uint32_t v) {
    switch (s.depth) {
    case 32: return v ^ 0xFFFFFF;
    case 16: return v ^ 0x7FFF;
    default: return v ^ ((1u << s.depth) - 1);
    }
}

// Calls fn(y, x, x1) for a span with the windows in front taken out.
template <typename Fn> void uncoveredSpans(const Surface &s, int y, int x0, int x1, Fn fn) {
    if (s.covered.empty()) return fn(y, x0, x1);
    std::vector<std::pair<int, int>> spans{{x0, x1}}, next;
    for (const auto &r : s.covered) {
        if (y < r[0] || y >= r[2]) continue;
        next.clear();
        for (auto [a, b] : spans) {
            if (r[3] <= a || r[1] >= b) {
                next.push_back({a, b});
                continue;
            }
            if (a < r[1]) next.push_back({a, r[1]});
            if (r[3] < b) next.push_back({r[3], b});
        }
        spans.swap(next);
        if (spans.empty()) return;
    }
    for (auto [a, b] : spans) fn(y, a, b);
}
// Calls fn(y, x0, x1) for the parts of a rect (pixmap coordinates) inside the surface's clip and not under a window
// in front.
template <typename Fn> void forClippedSpans(const Surface &s, int top, int left, int bottom, int right, Fn fn) {
    top = std::max(top, s.clipTop), bottom = std::min(bottom, s.clipBottom);
    left = std::max(left, s.clipLeft), right = std::min(right, s.clipRight);
    if (top >= bottom || left >= right) return;
    if (!s.hasClip || s.clip.rect) {
        for (int y = top; y < bottom; y++) uncoveredSpans(s, y, left, right, fn);
        return;
    }
    RegionWalker walk(s.clip);
    for (int y = top; y < bottom; y++) {
        const std::vector<int> &xs = walk.at(y - s.dy);
        for (size_t i = 0; i + 1 < xs.size(); i += 2) {
            int x0 = std::max(left, xs[i] + s.dx), x1 = std::min(right, xs[i + 1] + s.dx);
            if (x0 < x1) uncoveredSpans(s, y, x0, x1, fn);
        }
    }
}

// A pen or fill pattern: on at (x, y) in local coordinates.
bool patternOn(const uint8_t *pattern, int x, int y) { return (pattern[y & 7] >> (7 - (x & 7))) & 1; }

// Draws with a pattern transfer mode (8-15) over the span: fore where the pattern is on, back where it's off, as
// the mode says.
struct PatternInk {
    const uint8_t *pattern;
    uint32_t fore, back;  // pixel values
    int mode;
    bool solid;           // every bit on
};
// UInt8 LMGetHiliteMode(void), void LMSetHiliteMode(UInt8): with bit 7 (hiliteBit) clear, the next inversion changes the background
// colour to the highlight colour and back and leaves other pixels alone, and QuickDraw sets the bit again (Imaging With QuickDraw,
// "The Hilite Mode"). Praat's lists select a row so.
std::atomic<uint8_t> hiliteMode{0x80};
constexpr uint32_t kHiliteRGB = 0xB5D5FF;  // LMGetHiliteRGB's
bool takeHiliteMode() { return !(hiliteMode.fetch_or(0x80) & 0x80); }
void hiliteSpan(const Surface &s, const PortState &st, int y, int x0, int x1) {
    const uint32_t back = valueOf(s, rgbOf(st.back)), hilite = valueOf(s, kHiliteRGB);
    for (int x = x0; x < x1; x++) {
        const uint32_t rgb = rgbOfValue(s, getRaw(s, x, y)) & 0xFFFFFF;
        if (rgb == (rgbOfValue(s, back) & 0xFFFFFF)) putRaw(s, x, y, hilite);
        else if (rgb == (rgbOfValue(s, hilite) & 0xFFFFFF)) putRaw(s, x, y, back);
    }
}
PatternInk inkFor(const Surface &s, const PortState &st, const uint8_t *pattern, int mode) {
    PatternInk ink{pattern, valueOf(s, rgbOf(st.fore)), valueOf(s, rgbOf(st.back)), mode, true};
    for (int i = 0; i < 8; i++) ink.solid = ink.solid && pattern[i] == 0xFF;
    return ink;
}
void inkSpan(const Surface &s, const PatternInk &ink, int y, int x0, int x1) {
    int mode = ink.mode >= 8 && ink.mode <= 15 ? ink.mode : ink.mode >= 0 && ink.mode <= 7 ? ink.mode + 8 : kPatCopy;
    bool invert = mode >= kNotPatCopy;
    if (invert) mode -= 4;
    for (int x = x0; x < x1; x++) {
        bool on = ink.solid || patternOn(ink.pattern, x - s.dx, y - s.dy);
        if (invert) on = !on;
        switch (mode) {
        case kPatCopy: putRaw(s, x, y, on ? ink.fore : ink.back); break;
        case kPatOr:
            if (on) putRaw(s, x, y, ink.fore);
            break;
        case kPatXor:
            if (on) putRaw(s, x, y, inverted(s, getRaw(s, x, y)));
            break;
        case kPatBic:
            if (on) putRaw(s, x, y, ink.back);
            break;
        default: break;
        }
    }
}

// --- the shapes ------------------------------------------------------------------------------------

struct Rect16 {
    int top, left, bottom, right;
};
Rect16 readRect(GuestMemory &mem, GuestAddr r) {
    return {mem.read<int16_t>(r), mem.read<int16_t>(r + 2), mem.read<int16_t>(r + 4), mem.read<int16_t>(r + 6)};
}

// A shape as spans of local x for each local y: a rect, an oval or a round rect (oval corners ow x oh).
enum class Shape { Rect, Oval, RoundRect };
void shapeSpan(Shape shape, const Rect16 &r, int ow, int oh, int y, int &x0, int &x1) {
    x0 = r.left, x1 = r.right;
    if (shape == Shape::Rect) return;
    double a, b, cy;
    if (shape == Shape::Oval) {
        a = (r.right - r.left) / 2.0, b = (r.bottom - r.top) / 2.0, cy = (r.top + r.bottom) / 2.0;
        double t = (y + 0.5 - cy) / b, half = t * t < 1 ? a * std::sqrt(1 - t * t) : 0;
        double cx = (r.left + r.right) / 2.0;
        x0 = int(std::lround(cx - half)), x1 = int(std::lround(cx + half));
        return;
    }
    ow = std::min(ow, r.right - r.left), oh = std::min(oh, r.bottom - r.top);
    a = ow / 2.0, b = oh / 2.0;
    double yy = y + 0.5, inset = 0;
    if (yy < r.top + b) {
        double t = (r.top + b - yy) / b;
        inset = a - a * std::sqrt(std::max(0.0, 1 - t * t));
    } else if (yy > r.bottom - b) {
        double t = (yy - (r.bottom - b)) / b;
        inset = a - a * std::sqrt(std::max(0.0, 1 - t * t));
    }
    x0 = int(std::lround(r.left + inset)), x1 = int(std::lround(r.right - inset));
}

enum class Verb { Paint, Erase, Invert, Fill, Frame };

// A full-colour pixel pattern (PixPat: patType 0, patMap 2, patData 6) tiled over a span, aligned with the port's
// local coordinates; false if it isn't one with 8-bit or deeper pixels.
bool tilePixPat(const Surface &s, GuestAddr pp, int y, int x0, int x1) {
    GuestMemory &mem = *s.mem;
    GuestAddr pat = pp ? mem.read<uint32_t>(pp) : 0;
    if (!pat || mem.read<int16_t>(pat) != 1) return false;
    GuestAddr mapH = mem.read<uint32_t>(pat + 2), dataH = mem.read<uint32_t>(pat + 6);
    GuestAddr map = mapH ? mem.read<uint32_t>(mapH) : 0;
    if (!map || !dataH) return false;
    Surface tile = surfaceForBits(mem, map);
    tile.base = mem.read<uint32_t>(dataH);
    int tw = tile.right - tile.left, th = tile.bottom - tile.top;
    if (!tile.base || tw <= 0 || th <= 0 || tile.depth < 8) return false;
    int ly = ((y - s.dy) % th + th) % th;
    for (int x = x0; x < x1; x++) {
        int lx = ((x - s.dx) % tw + tw) % tw;
        putRaw(s, x, y, valueOf(s, rgbOfValue(tile, getRaw(tile, tile.left + lx, tile.top + ly))));
    }
    return true;
}

// Adds a region with rows (each the row and the x's where being inside changes from the row above) to the open region.
void addToOpenRegion(const Region &r) {
    if (r.empty()) return;
    if (r.rect) return b32::appkit::qdRegionAddRect(r.top, r.left, r.bottom, r.right);
    std::vector<uint8_t> record;
    auto word = [&](int value) { record.push_back(uint8_t(uint16_t(value) >> 8)), record.push_back(uint8_t(value)); };
    for (int value : {0, r.top, r.left, r.bottom, r.right}) word(value);
    for (auto &[y, changes] : r.rows) {
        word(y);
        for (int x : changes) word(x);
        word(0x7FFF);
    }
    word(0x7FFF);
    if (record.size() > 0xFFFF) return;
    record[0] = uint8_t(record.size() >> 8), record[1] = uint8_t(record.size());
    b32::appkit::qdRegionAddRecord(record);
}
// The same with an oval or a rounded rectangle, by its outline. Mike's Arcade cuts its ghosts and dots out of square pictures
// with ovals, and they were squares when only the rectangle went in.
void addShapeToOpenRegion(Shape shape, Rect16 r, int ow, int oh) {
    if (shape == Shape::Rect) return b32::appkit::qdRegionAddRect(r.top, r.left, r.bottom, r.right);
    if (r.bottom <= r.top || r.right <= r.left) return;
    Region region;
    region.rect = false;
    region.top = INT_MAX, region.left = INT_MAX, region.bottom = INT_MIN, region.right = INT_MIN;
    std::vector<int> before;
    for (int y = r.top; y <= r.bottom; y++) {
        std::vector<int> now, changes;
        int x0 = 0, x1 = 0;
        if (y < r.bottom) shapeSpan(shape, r, ow, oh, y, x0, x1);
        if (x0 < x1) {
            now = {x0, x1};
            region.top = std::min(region.top, y), region.bottom = std::max(region.bottom, y + 1);
            region.left = std::min(region.left, x0), region.right = std::max(region.right, x1);
        }
        std::set_symmetric_difference(before.begin(), before.end(), now.begin(), now.end(), std::back_inserter(changes));
        if (!changes.empty()) region.rows.push_back({y, changes});
        before = now;
    }
    if (!region.rows.empty()) addToOpenRegion(region);
}

// Draws a shape in the current port: paint (pen pattern and mode), erase (background pattern, patCopy), invert,
// fill (the given pattern, patCopy) or frame (the outline, the pen's size thick, inside the shape).
void drawShape(Call &c, Verb verb, Shape shape, Rect16 r, int ow = 0, int oh = 0, const uint8_t *fillPattern = nullptr) {
    if (verb == Verb::Frame && b32::appkit::qdRegionOpen()) return addShapeToOpenRegion(shape, r, ow, oh);
    Surface s;
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (!surfaceForPort(c.rt, port, s) || r.bottom <= r.top || r.right <= r.left) return;
    PortState st = b32::appkit::portState(port);
    // B32_TRACE_SHAPES=1: each rectangle, oval or rounded rectangle drawn, with the port, its offset and clip box.
    static const bool traceShapes = getenv("B32_TRACE_SHAPES") != nullptr;
    if (traceShapes) {
        Rect16 pr = readRect(c.mem, port + b32::appkit::kPortRect);
        GuestAddr handle = c.mem.read<uint32_t>(port + b32::appkit::kPortPixMap);
        GuestAddr map = handle ? c.mem.read<uint32_t>(handle) : 0;
        Rect16 bounds = map ? readRect(c.mem, map + 6) : Rect16{};
        log("shape verb %d shape %d (%d,%d)-(%d,%d) port 0x%08x portRect (%d,%d)-(%d,%d) bounds (%d,%d)-(%d,%d) offset %d,%d "
            "clip (%d,%d)-(%d,%d) pen hidden %d fore %04x%04x%04x",
            int(verb), int(shape), r.left, r.top, r.right, r.bottom, port, pr.left, pr.top, pr.right, pr.bottom, bounds.left,
            bounds.top, bounds.right, bounds.bottom, s.dx, s.dy, s.clipLeft, s.clipTop, s.clipRight, s.clipBottom,
            st.penHidden, st.fore.red, st.fore.green, st.fore.blue);
    }
    if ((verb == Verb::Paint || verb == Verb::Frame) && st.penHidden > 0) return;
    PatternInk ink;
    static const uint8_t black[8] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};
    switch (verb) {
    case Verb::Paint:
    case Verb::Frame: ink = inkFor(s, st, st.penPattern, st.penMode); break;
    case Verb::Erase: {
        PortState swapped = st;
        std::swap(swapped.fore, swapped.back);
        ink = inkFor(s, swapped, black, kPatCopy);
        bool plain = true;
        for (int i = 0; i < 8; i++) plain = plain && st.backPattern[i] == 0;
        if (!plain) ink = inkFor(s, st, st.backPattern, kNotPatCopy);
        break;
    }
    case Verb::Invert: ink = inkFor(s, st, black, kPatXor); break;
    case Verb::Fill: ink = inkFor(s, st, fillPattern ? fillPattern : black, kPatCopy); break;
    }
    // A pixel pattern as the pen paints its pixels in patCopy (other modes take its one-bit form).
    const bool hilite = verb == Verb::Invert && takeHiliteMode();
    bool penTiles = (verb == Verb::Paint || verb == Verb::Frame) && st.penPixPat && st.penMode == kPatCopy;
    int pw = std::max(1, int(st.penWidth)), ph = std::max(1, int(st.penHeight));
    Rect16 inner{r.top + ph, r.left + pw, r.bottom - ph, r.right - pw};
    for (int y = r.top; y < r.bottom; y++) {
        int x0, x1;
        shapeSpan(shape, r, ow, oh, y, x0, x1);
        if (x0 >= x1) continue;
        auto put = [&](int a, int b) {
            if (a >= b) return;
            forClippedSpans(s, y + s.dy, a + s.dx, y + 1 + s.dy, b + s.dx, [&](int py, int px0, int px1) {
                if (verb == Verb::Erase && st.backPixPat && tilePixPat(s, st.backPixPat, py, px0, px1)) return;
                if (penTiles && tilePixPat(s, st.penPixPat, py, px0, px1)) return;
                if (hilite) return hiliteSpan(s, st, py, px0, px1);
                inkSpan(s, ink, py, px0, px1);
            });
        };
        if (verb != Verb::Frame || inner.bottom <= inner.top || inner.right <= inner.left || y < inner.top || y >= inner.bottom) {
            put(x0, x1);
            continue;
        }
        int i0, i1;
        shapeSpan(shape, inner, std::max(0, ow - 2 * pw), std::max(0, oh - 2 * ph), y, i0, i1);
        if (i0 >= i1) put(x0, x1);
        else put(x0, std::min(i0, x1)), put(std::max(i1, x0), x1);
    }
    if (s.window) b32::appkit::showCarbonWindowPort(c.rt, port);
}

// Paints the region (local coordinates) with an ink.
void drawRegion(Call &c, Verb verb, const Region &rgn, const uint8_t *fillPattern = nullptr) {
    Surface s;
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (rgn.empty() || !surfaceForPort(c.rt, port, s)) return;
    PortState st = b32::appkit::portState(port);
    if ((verb == Verb::Paint || verb == Verb::Frame) && st.penHidden > 0) return;
    static const uint8_t black[8] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};
    PatternInk ink;
    if (verb == Verb::Erase) {
        PortState swapped = st;
        std::swap(swapped.fore, swapped.back);
        ink = inkFor(s, swapped, black, kPatCopy);
    } else if (verb == Verb::Invert) {
        ink = inkFor(s, st, black, kPatXor);
    } else if (verb == Verb::Fill) {
        ink = inkFor(s, st, fillPattern ? fillPattern : black, kPatCopy);
    } else {
        ink = inkFor(s, st, st.penPattern, st.penMode);
    }
    const bool hilite = verb == Verb::Invert && takeHiliteMode();
    auto spansOf = [&](int y, std::vector<int> &out, RegionWalker &walk) {
        out.clear();
        if (rgn.rect) {
            if (y >= rgn.top && y < rgn.bottom) out = {rgn.left, rgn.right};
        } else {
            out = walk.at(y);
        }
    };
    RegionWalker walk(rgn), above(rgn), below(rgn);
    std::vector<int> row, up, down;
    for (int y = rgn.top; y < rgn.bottom; y++) {
        spansOf(y, row, walk);
        for (size_t i = 0; i + 1 < row.size(); i += 2) {
            int x0 = row[i], x1 = row[i + 1];
            if (verb != Verb::Frame) {
                forClippedSpans(s, y + s.dy, x0 + s.dx, y + 1 + s.dy, x1 + s.dx, [&](int py, int a, int b) {
                    if (verb == Verb::Erase && st.backPixPat && tilePixPat(s, st.backPixPat, py, a, b)) return;
                    if (verb == Verb::Paint && st.penPixPat && st.penMode == kPatCopy && tilePixPat(s, st.penPixPat, py, a, b)) return;
                    if (hilite) return hiliteSpan(s, st, py, a, b);
                    inkSpan(s, ink, py, a, b);
                });
                continue;
            }
            // A frame: the pixels inside whose neighbour above, below, left or right is outside.
            if (y > rgn.top) spansOf(y - 1, up, above); else up.clear();
            if (y + 1 < rgn.bottom) spansOf(y + 1, down, below); else down.clear();
            auto inside = [](const std::vector<int> &xs, int x) {
                for (size_t k = 0; k + 1 < xs.size(); k += 2)
                    if (x >= xs[k] && x < xs[k + 1]) return true;
                return false;
            };
            for (int x = x0; x < x1; x++)
                if (x == x0 || x == x1 - 1 || !inside(up, x) || !inside(down, x))
                    forClippedSpans(s, y + s.dy, x + s.dx, y + 1 + s.dy, x + 1 + s.dx, [&](int py, int a, int b) { inkSpan(s, ink, py, a, b); });
        }
    }
    if (s.window) b32::appkit::showCarbonWindowPort(c.rt, port);
}

// A line from (h0, v0) to (h1, v1), local coordinates, with the pen: its rect at every point.
void drawLine(Call &c, int h0, int v0, int h1, int v1) {
    Surface s;
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (!surfaceForPort(c.rt, port, s)) return;
    PortState st = b32::appkit::portState(port);
    if (st.penHidden > 0) return;
    PatternInk ink = inkFor(s, st, st.penPattern, st.penMode);
    int pw = std::max(1, int(st.penWidth)), ph = std::max(1, int(st.penHeight));
    int dx = std::abs(h1 - h0), dy = -std::abs(v1 - v0), sx = h0 < h1 ? 1 : -1, sy = v0 < v1 ? 1 : -1, err = dx + dy;
    int x = h0, y = v0;
    for (int guard = 0; guard < 70000; guard++) {
        forClippedSpans(s, y + s.dy, x + s.dx, y + ph + s.dy, x + pw + s.dx, [&](int py, int a, int b) { inkSpan(s, ink, py, a, b); });
        if (x == h1 && y == v1) break;
        int e2 = 2 * err;
        if (e2 >= dy) err += dy, x += sx;
        if (e2 <= dx) err += dx, y += sy;
    }
    if (s.window) b32::appkit::showCarbonWindowPort(c.rt, port);
}

// --- polygons ----------------------------------------------------------------------------------------

// While a polygon is open (OpenPoly), LineTo and Line add its points instead of drawing.
std::mutex polyLock;
bool polyOpen = false;
std::vector<std::pair<int, int>> polyPoints;  // (h, v)

// A polygon handle: polySize 0, polyBBox 2, then points (v, h).
std::vector<std::pair<int, int>> readPoly(GuestMemory &mem, GuestAddr handle) {
    std::vector<std::pair<int, int>> points;
    GuestAddr p = handle ? mem.read<uint32_t>(handle) : 0;
    if (!p) return points;
    uint32_t size = mem.read<uint16_t>(p);
    for (uint32_t at = 10; at + 4 <= size; at += 4) points.push_back({mem.read<int16_t>(p + at + 2), mem.read<int16_t>(p + at)});
    return points;
}
// The polygon as a region of spans (even-odd).
Region polyRegion(const std::vector<std::pair<int, int>> &pts) {
    Region r;
    if (pts.size() < 3) return r;
    int top = INT32_MAX, bottom = INT32_MIN, left = INT32_MAX, right = INT32_MIN;
    for (auto &[h, v] : pts) top = std::min(top, v), bottom = std::max(bottom, v), left = std::min(left, h), right = std::max(right, h);
    r.top = top, r.bottom = bottom, r.left = left, r.right = right, r.rect = false;
    std::vector<int> previous;
    for (int y = top; y < bottom; y++) {
        std::vector<double> xs;
        for (size_t i = 0; i < pts.size(); i++) {
            auto [h0, v0] = pts[i];
            auto [h1, v1] = pts[(i + 1) % pts.size()];
            double yy = y + 0.5;
            if ((v0 <= yy && v1 > yy) || (v1 <= yy && v0 > yy)) xs.push_back(h0 + (yy - v0) * (h1 - h0) / double(v1 - v0));
        }
        std::sort(xs.begin(), xs.end());
        std::vector<int> spans;
        for (size_t i = 0; i + 1 < xs.size(); i += 2) {
            int a = int(std::lround(xs[i])), b = int(std::lround(xs[i + 1]));
            if (a < b) spans.push_back(a), spans.push_back(b);
        }
        // The row as inversion points against the row before.
        std::vector<int> changes;
        std::set_symmetric_difference(previous.begin(), previous.end(), spans.begin(), spans.end(), std::back_inserter(changes));
        if (!changes.empty()) r.rows.push_back({y, changes});
        previous = spans;
    }
    if (!previous.empty()) r.rows.push_back({bottom, previous});
    return r;
}

// --- text ------------------------------------------------------------------------------------------

NSString *macRoman(const char *bytes, size_t length) {
    NSString *s = [[[NSString alloc] initWithBytes:bytes length:length encoding:NSMacOSRomanStringEncoding] autorelease];
    return s ?: @"";
}
CTFontRef fontOf(const PortState &st) { return b32::appkit::copyQuickDrawFont(st.textFont, st.textSize, st.textFace); }
double textWidth(NSString *text, CTFontRef font) {
    NSAttributedString *a = [[[NSAttributedString alloc] initWithString:text attributes:@{(id)kCTFontAttributeName : (__bridge id)font}] autorelease];
    CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)a);
    double w = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
    CFRelease(line);
    return w;
}

// Draws text with its baseline's left end at the pen, in the fore colour, without smoothing but for a window's (as QuickDraw drew
// it), the text mode's way: srcCopy fills the line's box with the back colour first; srcOr and the rest draw the
// glyphs alone (srcXor inverts under them, srcBic paints them back). The pen moves on by the width.
void drawTextAtPen(Call &c, NSString *text) {
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    PortState st = b32::appkit::portState(port);
    CTFontRef font = fontOf(st);
    NSAttributedString *a = [[[NSAttributedString alloc] initWithString:text attributes:@{(id)kCTFontAttributeName : (__bridge id)font,
                                                                                         (id)kCTForegroundColorFromContextAttributeName : @YES}] autorelease];
    CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)a);
    CGFloat ascent = 0, descent = 0, leading = 0;
    double width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    int w = int(std::ceil(width)) + 2, up = int(std::ceil(ascent)) + 1, down = int(std::ceil(descent)) + 1, h = up + down;
    Surface s;
    if (w > 2 && h > 0 && w < 8192 && surfaceForPort(c.rt, port, s)) {
        std::vector<uint8_t> alpha(size_t(w) * h, 0);
        CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
        CGContextRef ctx = CGBitmapContextCreate(alpha.data(), size_t(w), size_t(h), 8, size_t(w), gray, kCGImageAlphaNone);
        // Text that goes straight to a window in millions of colors has smooth edges, as Mac OS X drew it. Without them the thin strokes of small text were lost
        // (VISE X's labels). Anywhere else it has none: a program may look for the colors in its picture afterwards.
        const bool smooth = s.window && s.depth == 32 && st.textMode != kSrcXor && st.textMode != kSrcBic;
        CGContextSetShouldAntialias(ctx, smooth);
        CGContextSetShouldSmoothFonts(ctx, false);
        CGContextSetGrayFillColor(ctx, 1, 1);
        CGContextSetTextPosition(ctx, 0, down);
        CTLineDraw(line, ctx);
        CGContextRelease(ctx);
        CGColorSpaceRelease(gray);
        uint32_t fore = valueOf(s, rgbOf(st.fore)), back = valueOf(s, rgbOf(st.back));
        int left = st.penH, top = st.penV - up;
        if (st.textMode == kSrcCopy)
            forClippedSpans(s, top + s.dy, left + s.dx, top + h + s.dy, left + int(std::lround(width)) + s.dx, [&](int y, int x0, int x1) {
                for (int x = x0; x < x1; x++) putRaw(s, x, y, back);
            });
        forClippedSpans(s, top + s.dy, left + s.dx, top + h + s.dy, left + w + s.dx, [&](int y, int x0, int x1) {
            const uint8_t *row = alpha.data() + size_t(y - s.dy - top) * w;  // the context's rows run top down
            for (int x = x0; x < x1; x++) {
                const uint32_t cover = row[x - s.dx - left];
                if (smooth && cover && cover < 255) {
                    const uint32_t under = rgbOfValue(s, getRaw(s, x, y)), over = rgbOf(st.fore);
                    auto mix = [&](int shift) { return ((under >> shift & 255) * (255 - cover) + (over >> shift & 255) * cover) / 255 << shift; };
                    putRaw(s, x, y, valueOf(s, mix(16) | mix(8) | mix(0)));
                    continue;
                }
                if (cover < 128) continue;
                switch (st.textMode) {
                case kSrcXor: putRaw(s, x, y, inverted(s, getRaw(s, x, y))); break;
                case kSrcBic: putRaw(s, x, y, back); break;
                default: putRaw(s, x, y, fore); break;
                }
            }
        });
        if (s.window) b32::appkit::showCarbonWindowPort(c.rt, port);
        // B32_TRACE_TEXT=1: each string drawn, with the port's state and how many of its pixels came out (Subway
        // Scramble's faint labels: its text was drawn elsewhere, by Director's Text Xtra).
        static const bool traceText = getenv("B32_TRACE_TEXT") != nullptr;
        if (traceText) {
            int lit = 0;
            for (uint8_t v : alpha) lit += v >= 128;
            log("text \"%s\" port 0x%08x depth %d%s font %d size %d face %d mode %d fore %04x,%04x,%04x (%08x) back "
                "%04x,%04x,%04x (%08x) at %d,%d box %dx%d lit %d, bounds %d,%d,%d,%d", text.UTF8String, port, s.depth,
                s.window ? " (window)" : "", st.textFont, st.textSize, st.textFace, st.textMode, st.fore.red,
                st.fore.green, st.fore.blue, fore, st.back.red, st.back.green, st.back.blue, back, left, top, w, h, lit,
                s.top, s.left, s.bottom, s.right);
        }
    }
    CFRelease(line);
    CFRelease(font);
    b32::appkit::editPortState(port, [&](PortState &p) { p.penH = int16_t(p.penH + std::lround(width)); });
}

// --- pictures --------------------------------------------------------------------------------------

// A picture's bytes are big-endian whatever the program's order.
struct Reader {
    const uint8_t *p;
    size_t size, at = 0;
    bool ok() const { return at <= size; }
    int u8() { return at < size ? p[at++] : (at++, 0); }
    int s16() { int v = int16_t(at + 2 <= size ? (p[at] << 8 | p[at + 1]) : 0); at += 2; return v; }
    int u16() { return s16() & 0xFFFF; }
    uint32_t u32() { uint32_t v = at + 4 <= size ? uint32_t(p[at]) << 24 | uint32_t(p[at + 1]) << 16 | uint32_t(p[at + 2]) << 8 | p[at + 3] : 0; at += 4; return v; }
    Rect16 rect() { int t = s16(), l = s16(), b = s16(), r = s16(); return {t, l, b, r}; }
    void skip(size_t n) { at += n; }
};

// One PackBits row into `out` (`count` bytes), the packed length first: a byte, or a word when rowBytes > 250.
void unpackRow(Reader &rd, uint32_t rowBytes, std::vector<uint8_t> &out, size_t count, bool words) {
    out.assign(count, 0);
    if (rowBytes < 8) {
        for (size_t i = 0; i < rowBytes && i < count; i++) out[i] = uint8_t(rd.u8());
        return;
    }
    size_t length = rowBytes > 250 ? size_t(rd.u16()) : size_t(rd.u8()), end = rd.at + length, o = 0;
    size_t unit = words ? 2 : 1;
    while (rd.at < end && rd.at < rd.size) {
        int n = rd.u8();
        if (n >= 128) {
            int times = 257 - n;
            uint8_t v[2] = {uint8_t(rd.u8()), uint8_t(unit == 2 ? rd.u8() : 0)};
            for (int k = 0; k < times; k++)
                for (size_t u = 0; u < unit; u++)
                    if (o < count) out[o++] = v[u];
        } else {
            for (size_t k = 0; k < (n + 1) * unit; k++) {
                uint8_t v = uint8_t(rd.u8());
                if (o < count) out[o++] = v;
            }
        }
    }
    rd.at = end;
}

// Draws one bits opcode's image (rows of 0x00RRGGBB, `w` x `h`, at srcRect within the source bounds) onto the
// destination rect (local coordinates of the current port), through the mask region (picture coordinates) if
// any, mapped from picture coordinates by (frame -> dst).
struct PictureMap {
    Rect16 frame, dst;
    int x(int px) const { return frame.right == frame.left ? dst.left : dst.left + (px - frame.left) * (dst.right - dst.left) / (frame.right - frame.left); }
    int y(int py) const { return frame.bottom == frame.top ? dst.top : dst.top + (py - frame.top) * (dst.bottom - dst.top) / (frame.bottom - frame.top); }
};

void blitImage(const Surface &s, const std::vector<uint32_t> &image, int w, int h, Rect16 bounds, Rect16 src, Rect16 dstPic,
               const Region *mask, const PictureMap &map, int mode, uint32_t backRgb) {
    Rect16 d{map.y(dstPic.top), map.x(dstPic.left), map.y(dstPic.bottom), map.x(dstPic.right)};
    int dw = d.right - d.left, dh = d.bottom - d.top, sw = src.right - src.left, sh = src.bottom - src.top;
    if (dw <= 0 || dh <= 0 || sw <= 0 || sh <= 0) return;
    // The walker keeps a reference: `mask ? *mask : Region{}` would be a copy, gone at the end of the statement (a
    // masked picture then read freed rows; CrossCards' board crashed so).
    static const Region none;
    RegionWalker walk(mask ? *mask : none);
    std::vector<int> spans;
    for (int y = d.top; y < d.bottom; y++) {
        int sy = src.top + (y - d.top) * sh / dh - bounds.top;
        if (sy < 0 || sy >= h) continue;
        bool masked = mask && !mask->rect;
        if (masked) {
            // The mask is in picture coordinates: its row at the source's y mapped into the picture's destination.
            int py = dstPic.top + (y - d.top) * (dstPic.bottom - dstPic.top) / dh;
            spans = walk.at(py);
        }
        forClippedSpans(s, y + s.dy, d.left + s.dx, y + 1 + s.dy, d.right + s.dx, [&](int py, int x0, int x1) {
            for (int x = x0; x < x1; x++) {
                int lx = x - s.dx;
                if (masked) {
                    int px = dstPic.left + (lx - d.left) * (dstPic.right - dstPic.left) / dw;
                    bool in = false;
                    for (size_t k = 0; k + 1 < spans.size(); k += 2)
                        if (px >= spans[k] && px < spans[k + 1]) in = true;
                    if (!in) continue;
                } else if (mask && mask->rect) {
                    int px = dstPic.left + (lx - d.left) * (dstPic.right - dstPic.left) / dw;
                    int pyy = dstPic.top + (py - s.dy - d.top) * (dstPic.bottom - dstPic.top) / dh;
                    if (px < mask->left || px >= mask->right || pyy < mask->top || pyy >= mask->bottom) continue;
                }
                int sx = src.left + (lx - d.left) * sw / dw - bounds.left;
                if (sx < 0 || sx >= w) continue;
                uint32_t rgb = image[size_t(sy) * w + sx];
                if (mode == kTransparent && rgb == backRgb) continue;
                putRaw(s, x, py, valueOf(s, rgb));
            }
        });
    }
}

// Reads a bits opcode (0x90, 0x91, 0x98, 0x99, 0x9A, 0x9B) at the reader and draws it.
// `drawn`: where the QuickTime image just before was drawn, or null. A one-bit image over the same place is the stand-in for a
// Mac without QuickTime ("QuickTime and a Photo - JPEG decompressor are needed to see this picture"), and is only read past.
bool pictureBits(Reader &rd, int op, const Surface &s, const PictureMap &map, const PortState &st, const Rect16 *drawn = nullptr) {
    bool direct = op == 0x9A || op == 0x9B, region = op & 1, packed = op != 0x90 && op != 0x91;
    if (direct) rd.skip(4);  // baseAddr
    int rb = rd.u16();
    bool pixmap = direct || (rb & 0x8000);
    uint32_t rowBytes = uint32_t(rb & 0x3FFF);
    Rect16 bounds = rd.rect();
    int pixelSize = 1, packType = 0, cmpCount = 1;
    uint32_t palette[256];
    for (int i = 0; i < 256; i++) palette[i] = 0;
    palette[0] = rgbOf(st.back), palette[1] = rgbOf(st.fore);
    if (pixmap) {
        rd.u16();  // pmVersion
        packType = rd.u16();
        rd.u32(), rd.u32(), rd.u32();  // packSize, hRes, vRes
        rd.u16();                      // pixelType
        pixelSize = rd.u16();
        cmpCount = rd.u16();
        rd.u16();                      // cmpSize
        rd.u32(), rd.u32(), rd.u32();  // planeBytes, pmTable, pmReserved
        if (!direct) {
            rd.u32();
            int flags = rd.u16(), size = rd.u16();
            for (int i = 0; i <= size && i < 256; i++) {
                int value = rd.u16();
                int r = rd.u16(), g = rd.u16(), b = rd.u16();
                palette[(flags & 0x8000) ? i : (value & 0xFF)] = uint32_t(r >> 8) << 16 | uint32_t(g >> 8) << 8 | uint32_t(b >> 8);
            }
        }
    }
    Rect16 src = rd.rect(), dst = rd.rect();
    int mode = rd.u16();
    Region mask;
    bool hasMask = false;
    if (region) {
        size_t start = rd.at;
        int size = rd.u16();
        mask = regionFromBytes(rd.p + start, std::min<size_t>(size_t(size), rd.size - start), true);
        hasMask = true;
        rd.at = start + size_t(size);
    }
    int w = bounds.right - bounds.left, h = bounds.bottom - bounds.top;
    if (w <= 0 || h <= 0 || w > 8192 || h > 8192 || !rd.ok()) return false;
    std::vector<uint32_t> image(size_t(w) * h, 0);
    std::vector<uint8_t> row;
    for (int y = 0; y < h; y++) {
        if (pixelSize == 32 && (packType == 4 || packType == 0) && packed && rowBytes >= 8) {  // the components' planes, packed a byte at a time
            unpackRow(rd, rowBytes, row, size_t(w) * cmpCount, false);
            int skipAlpha = cmpCount == 4 ? w : 0;
            for (int x = 0; x < w; x++)
                image[size_t(y) * w + x] = uint32_t(row[skipAlpha + x]) << 16 | uint32_t(row[skipAlpha + w + x]) << 8 | row[skipAlpha + 2 * w + x];
            continue;
        }
        if (pixelSize == 16 && packed && (packType == 3 || packType == 0) && rowBytes >= 8) unpackRow(rd, rowBytes, row, rowBytes, true);
        else if (packed && rowBytes >= 8 && packType != 1 && packType != 2) unpackRow(rd, rowBytes, row, rowBytes, false);
        else {
            size_t n = packType == 2 ? size_t(w) * 3 : rowBytes;
            row.assign(n, 0);
            for (size_t i = 0; i < n; i++) row[i] = uint8_t(rd.u8());
        }
        for (int x = 0; x < w; x++) {
            uint32_t rgb = 0;
            switch (pixelSize) {
            case 1: rgb = palette[(row[x / 8] >> (7 - x % 8)) & 1]; break;
            case 2: rgb = palette[(row[x / 4] >> (6 - 2 * (x % 4))) & 3]; break;
            case 4: rgb = palette[(row[x / 2] >> (x % 2 ? 0 : 4)) & 0xF]; break;
            case 8: rgb = palette[row[x]]; break;
            case 16: {
                uint32_t v = uint32_t(row[2 * x]) << 8 | row[2 * x + 1], r = v >> 10 & 31, g = v >> 5 & 31, b = v & 31;
                rgb = (r << 3 | r >> 2) << 16 | (g << 3 | g >> 2) << 8 | (b << 3 | b >> 2);
                break;
            }
            case 32:
                rgb = packType == 2 ? uint32_t(row[3 * x]) << 16 | uint32_t(row[3 * x + 1]) << 8 | row[3 * x + 2]
                                    : uint32_t(row[4 * x + 1]) << 16 | uint32_t(row[4 * x + 2]) << 8 | row[4 * x + 3];
                break;
            default: break;
            }
            image[size_t(y) * w + x] = rgb;
        }
    }
    if (!rd.ok()) return false;
    if (drawn && pixelSize == 1 && dst.top == drawn->top && dst.left == drawn->left && dst.bottom == drawn->bottom && dst.right == drawn->right)
        return true;
    blitImage(s, image, w, h, bounds, src, dst, hasMask ? &mask : nullptr, map, mode & 0x7F, rgbOf(st.back));
    return true;
}

// A picture's rect opcode (0x30-0x34: frame, paint, erase, invert, fill) on a surface, in the given colours, within
// its clip; the pen is one pixel and a fill pattern is taken as the fore colour.
void pictureRect(const Surface &s, Rect16 r, int verb, uint32_t foreRgb, uint32_t backRgb) {
    int top = std::max(r.top, s.clipTop), bottom = std::min(r.bottom, s.clipBottom);
    int left = std::max(r.left, s.clipLeft), right = std::min(r.right, s.clipRight);
    uint32_t value = valueOf(s, verb == 2 ? backRgb : foreRgb);
    for (int y = top; y < bottom; y++)
        for (int x = left; x < right; x++) {
            if (verb == 0 && y != r.top && y != r.bottom - 1 && x != r.left && x != r.right - 1) continue;
            putRaw(s, x, y, verb == 3 ? inverted(s, getRaw(s, x, y)) : value);
        }
}
// The color under the clear parts of the pictures with alpha drawn into a map's pixels, by the pixels' address.
std::mutex mattesLock;
std::unordered_map<GuestAddr, uint32_t> mattes;
void noteMatte(GuestAddr base, uint32_t rgb) {
    std::lock_guard guard(mattesLock);
    mattes[base] = rgb;
}
bool matteOf(GuestAddr base, uint32_t &rgb) {
    std::lock_guard guard(mattesLock);
    auto it = mattes.find(base);
    if (it == mattes.end()) return false;
    rgb = it->second;
    return true;
}
// A picture's compressed QuickTime image (opcode 0x8200, after its length): version, matrix (MatrixRecord, 36 bytes),
// matteSize, matteRect, mode, srcRect, accuracy, maskSize, the matte's description and data, the mask region, then
// the ImageDescription (idSize at 0, dataSize at 44) and the image's data. Images ImageIO reads (PNG, JPEG, TIFF,
// GIF...) are drawn, at the matrix's scale and offset; others are left out. REALbasic stores its pictures so.
// True when the image was drawn, with its place in the picture's coordinates in `at`.
bool pictureQuickTime(const uint8_t *p, size_t size, const Surface &s, const PictureMap &map, uint32_t backRgb, Rect16 &at) {
    Reader rd{p, size};
    rd.u16();  // version
    int32_t m[9];
    for (int32_t &v : m) v = int32_t(rd.u32());
    uint32_t matteSize = rd.u32();
    rd.rect();
    int mode = rd.u16();
    Rect16 src = rd.rect();
    rd.u32();  // accuracy
    uint32_t maskSize = rd.u32();
    rd.skip(matteSize);  // the matte (its description and data) isn't drawn
    Region mask;
    bool hasMask = false;
    if (maskSize) {
        mask = regionFromBytes(p + rd.at, std::min<size_t>(maskSize, size - std::min(size, rd.at)), true);
        hasMask = true;
        rd.skip(maskSize);
    }
    size_t desc = rd.at;
    uint32_t idSize = rd.u32();
    if (!rd.ok() || idSize < 86 || desc + idSize > size) return false;
    Reader dr{p + desc, idSize};
    dr.skip(44);
    uint32_t dataSize = dr.u32();
    size_t data = desc + idSize;
    if (!dataSize || data + dataSize > size) dataSize = uint32_t(size - std::min(size, data));
    NSData *bytes = [NSData dataWithBytes:p + data length:dataSize];
    CGImageSourceRef source = CGImageSourceCreateWithData((CFDataRef)bytes, nullptr);
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, nullptr) : nullptr;
    if (source) CFRelease(source);
    if (!image) {
        static bool told = false;
        if (!told) log("DrawPicture: a '%.4s' QuickTime image not decoded", reinterpret_cast<const char *>(p + desc + 4)), told = true;
        return false;
    }
    int w = int(CGImageGetWidth(image)), h = int(CGImageGetHeight(image));
    std::vector<uint32_t> pixels(size_t(w) * size_t(h), backRgb);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels.data(), size_t(w), size_t(h), 8, size_t(w) * 4, rgb,
                                                 uint32_t(kCGImageAlphaNoneSkipFirst) | uint32_t(kCGBitmapByteOrder32Host));
    CGColorSpaceRelease(rgb);
    if (context) {
        CGContextDrawImage(context, CGRectMake(0, 0, w, h), image);
        CGContextRelease(context);
    }
    for (uint32_t &v : pixels) v &= 0xFFFFFF;
    // Into a 32-bit GWorld the image's alpha goes along, as QuickTime's decompressors wrote it, over the colors as drawn on
    // the back color: a copy in graphicsModeStraightAlpha uses it (copyBits), and other copies show the picture as before.
    const CGImageAlphaInfo alphaInfo = CGImageGetAlphaInfo(image);
    const bool hasAlpha = alphaInfo != kCGImageAlphaNone && alphaInfo != kCGImageAlphaNoneSkipFirst && alphaInfo != kCGImageAlphaNoneSkipLast;
    Surface target = s;
    if (hasAlpha && s.depth == 32 && !s.window && ((mode & 0x7F) == kSrcCopy || (mode & 0x7F) == 64)) {
        std::vector<uint8_t> alpha(size_t(w) * size_t(h));
        if (CGContextRef only = CGBitmapContextCreate(alpha.data(), size_t(w), size_t(h), 8, size_t(w), nullptr, uint32_t(kCGImageAlphaOnly))) {
            CGContextDrawImage(only, CGRectMake(0, 0, w, h), image);
            CGContextRelease(only);
            for (size_t i = 0; i < pixels.size(); i++) pixels[i] |= uint32_t(alpha[i]) << 24;
            target.keepAlpha = true;
            noteMatte(s.base, backRgb);
        }
    }
    CGImageRelease(image);
    if (src.right <= src.left || src.bottom <= src.top) src = {0, 0, h, w};
    // The matrix: Fixed scale at [0][0] and [1][1], offset at [2][0] and [2][1] (rotation is not drawn).
    double sx = m[0] / 65536.0, sy = m[4] / 65536.0, tx = m[6] / 65536.0, ty = m[7] / 65536.0;
    at = Rect16{int(std::lround(src.top * sy + ty)), int(std::lround(src.left * sx + tx)), int(std::lround(src.bottom * sy + ty)),
                int(std::lround(src.right * sx + tx))};
    int blitMode = (mode & 0x7F) == 64 ? 0 : (mode & 0x7F);
    blitImage(target, pixels, w, h, Rect16{0, 0, h, w}, src, at, hasMask ? &mask : nullptr, map, blitMode, backRgb);
    return true;
}

// Draws a picture (PicHandle) into the current port's dstRect. Version 2 pictures (and version 1 bits): their
// pixel opcodes, with the colour, pen and comment opcodes read past; a shape opcode or one not known ends the
// picture, logged once.
void drawPictureOn(Call &c, GuestAddr handle, Rect16 dst, Surface &s, const PortState &st);
void drawPicture(Call &c, GuestAddr handle, Rect16 dst) {
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    Surface s;
    if (!surfaceForPort(c.rt, port, s)) return;
    drawPictureOn(c, handle, dst, s, b32::appkit::portState(port));
    if (s.window) b32::appkit::showCarbonWindowPort(c.rt, port);
}
// The same onto any surface, with a port's state (its colours, for transfer modes).
void drawPictureOn(Call &c, GuestAddr handle, Rect16 dst, Surface &s, const PortState &st) {
    GuestAddr pic = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!pic) return;
    // The picture's length: the handle's block (its first word is only the low 16 bits).
    uint32_t size = c.heap.sizeOf(pic);
    if (size < 12) return;
    std::vector<uint8_t> bytes(size);
    for (uint32_t i = 0; i < size; i++) bytes[i] = c.mem.read<uint8_t>(pic + i);
    Reader rd{bytes.data(), bytes.size()};
    rd.skip(2);
    PictureMap map{rd.rect(), dst};
    bool v2 = bytes.size() > 14 && bytes[10] == 0x00 && bytes[11] == 0x11 && bytes[12] == 0x02 && bytes[13] == 0xFF;
    bool v1 = bytes[10] == 0x11 && bytes[11] == 0x01;
    if (!v1 && !v2) return;
    rd.at = v2 ? 14 : 12;
    uint32_t foreRgb = rgbOf(st.fore), backRgb = rgbOf(st.back);
    Rect16 lastRect{0, 0, 0, 0}, imageRect{0, 0, 0, 0};
    bool imageBefore = false;  // the opcode before was a QuickTime image, drawn at imageRect
    auto mapped = [&](Rect16 r) { return Rect16{map.y(r.top), map.x(r.left), map.y(r.bottom), map.x(r.right)}; };
    for (int guard = 0; guard < 100000 && rd.at < rd.size; guard++) {
        if (v2 && (rd.at & 1)) rd.at++;
        int op = v2 ? rd.u16() : rd.u8();
        const bool afterImage = imageBefore;
        imageBefore = false;
        switch (op) {
        case 0x1A: case 0x1B: {  // RGBFgCol, RGBBkCol
            uint32_t r = uint32_t(rd.u16()) >> 8, g = uint32_t(rd.u16()) >> 8, b = uint32_t(rd.u16()) >> 8;
            (op == 0x1A ? foreRgb : backRgb) = r << 16 | g << 8 | b;
            break;
        }
        case 0x30: case 0x31: case 0x32: case 0x33: case 0x34:  // a rect: frame, paint, erase, invert, fill
            lastRect = rd.rect();
            pictureRect(s, mapped(lastRect), op - 0x30, foreRgb, backRgb);
            break;
        case 0x38: case 0x39: case 0x3A: case 0x3B: case 0x3C:  // the same rect again
            pictureRect(s, mapped(lastRect), op - 0x38, foreRgb, backRgb);
            break;
        case 0x8200: case 0x8201: {  // a QuickTime image, compressed or not
            uint32_t length = rd.u32();
            size_t start = rd.at;
            if (op == 0x8200 && start + length <= rd.size) imageBefore = pictureQuickTime(rd.p + start, length, s, map, backRgb, imageRect);
            rd.at = start + length;
            break;
        }
        case 0x00: case 0x1E: case 0x1C: break;               // NOP, DefHilite, HiliteMode
        case 0xFF: goto done;                                   // the end
        case 0x0C00: rd.skip(24); break;                        // the version 2 header
        case 0x01: rd.skip(size_t(rd.u16()) - 2); break;        // clip region
        case 0x03: case 0x04: case 0x05: case 0x08: case 0x0D: case 0x11: case 0x15: case 0x16: case 0x23: case 0xA0: rd.skip(2); break;
        case 0x06: case 0x07: case 0x0B: case 0x0C: case 0x0E: case 0x0F: case 0x21: rd.skip(4); break;
        case 0x1D: case 0x1F: case 0x22: rd.skip(6); break;
        case 0x02: case 0x09: case 0x0A: case 0x10: case 0x20: rd.skip(8); break;
        case 0x12: case 0x13: case 0x14: goto done;            // pixel patterns: not read
        case 0xA1: rd.skip(2), rd.skip(size_t(rd.u16())); break;
        case 0x2C: case 0x2E: rd.skip(size_t(rd.u16())); break; // font name, glyph state
        case 0x28: rd.skip(4), rd.skip(size_t(rd.u8())); break;
        case 0x29: case 0x2A: rd.skip(1), rd.skip(size_t(rd.u8())); break;
        case 0x2B: rd.skip(2), rd.skip(size_t(rd.u8())); break;
        case 0x90: case 0x91: case 0x98: case 0x99: case 0x9A: case 0x9B:
            if (!pictureBits(rd, op, s, map, st, afterImage ? &imageRect : nullptr)) goto done;
            break;
        default: {
            static std::mutex lock;
            static std::unordered_map<int, bool> told;
            std::lock_guard guard(lock);
            if (!told[op]) log("DrawPicture: opcode 0x%04x not drawn; the rest of the picture is left out", op), told[op] = true;
            goto done;
        }
        }
    }
done:
    return;
}

}  // namespace

namespace b32::appkit {
bool renderPicture(Call &c, const std::vector<uint8_t> &pict, int width, int height, std::vector<uint8_t> &rgb, uint32_t background) {
    if (width <= 0 || height <= 0 || pict.size() < 12) return false;
    GuestAddr bytes = c.heap.alloc(uint32_t(pict.size())), handle = c.heap.calloc(1, 4);
    c.mem.copyIn(bytes, pict.data(), pict.size());
    c.mem.write<uint32_t>(handle, bytes);
    uint32_t rowBytes = uint32_t(width) * 4;
    GuestAddr pixels = c.heap.alloc(rowBytes * uint32_t(height));
    Surface s;
    s.mem = &c.mem;
    s.base = pixels, s.rowBytes = rowBytes, s.depth = 32;
    s.top = 0, s.left = 0, s.bottom = height, s.right = width;
    s.clipTop = 0, s.clipLeft = 0, s.clipBottom = height, s.clipRight = width;
    uint32_t empty = valueOf(s, background);
    for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++) putRaw(s, x, y, empty);
    drawPictureOn(c, handle, Rect16{0, 0, height, width}, s, PortState{});
    rgb.resize(size_t(width) * size_t(height) * 3);
    for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++) {
            uint32_t v = rgbOfValue(s, getRaw(s, x, y));
            uint8_t *out = &rgb[(size_t(y) * size_t(width) + size_t(x)) * 3];
            out[0] = uint8_t(v >> 16), out[1] = uint8_t(v >> 8), out[2] = uint8_t(v);
        }
    c.heap.free(pixels);
    c.heap.free(bytes);
    c.heap.free(handle);
    return true;
}
}  // namespace b32::appkit

// For the List Manager (listmgr.mm): a rect of the current port erased or inverted, and text drawn at the pen.
namespace b32::appkit {
void qdEraseRect(Call &c, int top, int left, int bottom, int right) { drawShape(c, Verb::Erase, Shape::Rect, {top, left, bottom, right}); }
void qdDrawPicture(Call &c, GuestAddr picture, int top, int left, int bottom, int right) { drawPicture(c, picture, {top, left, bottom, right}); }
void qdInvertRect(Call &c, int top, int left, int bottom, int right) { drawShape(c, Verb::Invert, Shape::Rect, {top, left, bottom, right}); }
void qdDrawText(Call &c, const std::string &text) { drawTextAtPen(c, macRoman(text.data(), text.size())); }
void qdFrameRect(Call &c, int top, int left, int bottom, int right) { drawShape(c, Verb::Frame, Shape::Rect, {top, left, bottom, right}); }
// The frame of a text field or list, a line of gray around the rectangle, the port's color and pen left as they were.
void qdThemeFrame(Call &c, GuestAddr rect, bool active) {
    const GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (!rect || !port) return;
    const Rect16 r = readRect(c.mem, rect);
    const PortState before = b32::appkit::portState(port);
    b32::appkit::editPortState(port, [&](PortState &p) {
        const PortState plain;
        p.penHidden = 0, p.penWidth = p.penHeight = 1, p.penMode = plain.penMode, p.penPixPat = 0;
        std::memcpy(p.penPattern, plain.penPattern, sizeof p.penPattern);
        const uint16_t gray = active ? 0x8E8E : 0xC0C0;
        p.fore = {gray, gray, gray};
    });
    drawShape(c, Verb::Frame, Shape::Rect, {int16_t(r.top - 1), int16_t(r.left - 1), int16_t(r.bottom + 1), int16_t(r.right + 1)});
    b32::appkit::editPortState(port, [&](PortState &p) { p = before; });
}
void qdPaintRect(Call &c, int top, int left, int bottom, int right) { drawShape(c, Verb::Paint, Shape::Rect, {top, left, bottom, right}); }
void qdFrameRoundRect(Call &c, int top, int left, int bottom, int right, int ow, int oh) {
    drawShape(c, Verb::Frame, Shape::RoundRect, {top, left, bottom, right}, ow, oh);
}
void qdFrameOval(Call &c, int top, int left, int bottom, int right) { drawShape(c, Verb::Frame, Shape::Oval, {top, left, bottom, right}); }
void qdPaintOval(Call &c, int top, int left, int bottom, int right) { drawShape(c, Verb::Paint, Shape::Oval, {top, left, bottom, right}); }
void qdLine(Call &c, int h0, int v0, int h1, int v1) { drawLine(c, h0, v0, h1, v1); }
// The current port's text: a Mac Roman string's width, and the font's ascent, descent and leading (rounded up).
int qdTextWidth(Call &c, const std::string &text) {
    CTFontRef font = fontOf(b32::appkit::portState(b32::appkit::currentQuickDrawPort()));
    double w = textWidth(macRoman(text.data(), text.size()), font);
    CFRelease(font);
    return int(std::lround(w));
}
void qdFontMetrics(Call &c, int &ascent, int &descent, int &leading) {
    CTFontRef font = fontOf(b32::appkit::portState(b32::appkit::currentQuickDrawPort()));
    ascent = int(std::ceil(CTFontGetAscent(font))), descent = int(std::ceil(CTFontGetDescent(font))),
    leading = int(std::ceil(CTFontGetLeading(font)));
    CFRelease(font);
}
}  // namespace b32::appkit

// --- the calls -------------------------------------------------------------------------------------

// void PaintRect(const Rect *), FrameRect, EraseRect, InvertRect, FillRect(const Rect *, const Pattern *)
// void SetCPixel(short h, short v, const RGBColor *): one pixel of the current port set to the colour (the nearest
// the port has), inside its clip; the port's own colours are left as they are (Bubble Trouble).
// OSStatus QDRegionToRects(RgnHandle, QDRegionParseDirection, RegionToRectsUPP proc, void *data): the region as
// rectangles, each band's spans from the top, to proc(message, rgn, const Rect *, data) (QuickdrawAPI.h): message
std::vector<std::array<int, 4>> b32::appkit::regionRects(GuestMemory &mem, GuestAddr rgn) {
    std::vector<std::array<int, 4>> out;
    Region r = readRegion(mem, rgn);
    if (r.empty()) return out;
    if (r.rect || r.rows.empty()) return {{r.top, r.left, r.bottom, r.right}};
    std::vector<int> active;
    for (size_t i = 0; i < r.rows.size(); i++) {
        std::vector<int> next;
        std::set_symmetric_difference(active.begin(), active.end(), r.rows[i].second.begin(), r.rows[i].second.end(),
                                      std::back_inserter(next));
        active = next;
        int y0 = r.rows[i].first, y1 = i + 1 < r.rows.size() ? r.rows[i + 1].first : r.bottom;
        for (size_t k = 0; k + 1 < active.size() && y1 > y0; k += 2) out.push_back({y0, active[k], y1, active[k + 1]});
    }
    return out;
}
// kQDRegionToRectsMsgInit (1), then kQDRegionToRectsMsgParse (2) for each rectangle, then kQDRegionToRectsMsgTerminate
// (3), the first two with the region's bounds. A procedure that answers other than noErr ends it with its answer. The
// direction isn't followed. Qt 4 reads every Carbon region so; the missing call left all of them empty, and its
// QGLWidget's buffer rectangle 0 x 0 (QtMutatris).
B32_THUNK(_QDRegionToRects) {
    GuestAddr rgn = c.args.ptr();
    c.args.i32();
    GuestAddr proc = c.args.ptr(), data = c.args.ptr();
    if (!rgn || !proc) return c.ret(uint32_t(-50));
    Region r = readRegion(c.mem, rgn);
    GuestAddr rect = c.heap.calloc(1, 8);
    auto send = [&](uint32_t message, int top, int left, int bottom, int right) -> int32_t {
        c.mem.write<int16_t>(rect, int16_t(top));
        c.mem.write<int16_t>(rect + 2, int16_t(left));
        c.mem.write<int16_t>(rect + 4, int16_t(bottom));
        c.mem.write<int16_t>(rect + 6, int16_t(right));
        return int32_t(c.cpu.call(proc, {message, rgn, rect, data}));
    };
    int32_t result = send(1, r.top, r.left, r.bottom, r.right);
    if (result == 0)
        for (auto &q : b32::appkit::regionRects(c.mem, rgn))
            if ((result = send(2, q[0], q[1], q[2], q[3])) != 0) break;
    if (result == 0) result = send(3, r.top, r.left, r.bottom, r.right);
    c.heap.free(rect);
    c.ret(uint32_t(result));
}
B32_THUNK(_SetCPixel) {
    int h = int16_t(c.args.u32()), v = int16_t(c.args.u32());
    GuestAddr color = c.args.ptr();
    Surface s;
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (!color || !surfaceForPort(c.rt, port, s)) return;
    if (v < s.clipTop || v >= s.clipBottom || h < s.clipLeft || h >= s.clipRight) return;
    QDColor rgb{c.mem.read<uint16_t>(color), c.mem.read<uint16_t>(color + 2), c.mem.read<uint16_t>(color + 4)};
    putRaw(s, h, v, valueOf(s, rgbOf(rgb)));
    if (s.window) b32::appkit::showCarbonWindowPort(c.rt, port);
}
namespace {
// The screen as a port with no pixel map of its own (CreateNewPort's) reads it: the desktop picture, scaled to fill
// the main screen as the system draws it, made once, in global coordinates (0,0 the main screen's top left). The
// real screen would need the Screen Recording permission. Zoltan! reads the screen under its window at start to make
// its sky, so the window looks see-through above its hill.
bool desktopPixel(int h, int v, uint32_t &rgb) {
    static std::vector<uint32_t> pixels;
    static int width = 0, height = 0;
    static std::once_flag once;
    std::call_once(once, [] {
        __block NSURL *url = nil;
        __block NSRect frame = NSZeroRect;
        b32::appkit::onMainThread(^{
            NSScreen *screen = NSScreen.screens.firstObject;
            frame = screen.frame;
            url = [NSWorkspace.sharedWorkspace desktopImageURLForScreen:screen];
        });
        width = int(frame.size.width), height = int(frame.size.height);
        if (!url || width <= 0 || height <= 0) return log("the screen read: no desktop picture (%dx%d)", width, height);
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, nullptr);
        CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, nullptr) : nullptr;
        if (source) CFRelease(source);
        log("the screen read as the desktop picture %s (%dx%d)%s", url.path.UTF8String, width, height, image ? "" : ": not read");
        if (!image) return;
        pixels.assign(size_t(width) * height, 0);
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGContextRef bc = CGBitmapContextCreate(pixels.data(), width, height, 8, size_t(width) * 4, space,
                                                kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
        if (bc) {
            double iw = double(CGImageGetWidth(image)), ih = double(CGImageGetHeight(image));
            double scale = std::max(width / iw, height / ih);  // fill the screen, the rest cut off at the edges
            CGContextDrawImage(bc, CGRectMake((width - iw * scale) / 2, (height - ih * scale) / 2, iw * scale, ih * scale), image);
            CGContextRelease(bc);
        }
        CGColorSpaceRelease(space);
        CGImageRelease(image);
    });
    if (pixels.empty() || h < 0 || v < 0 || h >= width || v >= height) return false;
    rgb = pixels[size_t(v) * width + h] & 0xFFFFFF;  // rows top down: the context's first row is its top
    return true;
}
}  // namespace
// void GetCPixel(short h, short v, RGBColor *): the colour of a pixel of the current port; black outside it. A port
// with no pixel map (CreateNewPort's) is the screen's: the desktop picture (desktopPixel).
B32_THUNK(_GetCPixel) {
    int h = int16_t(c.args.u32()), v = int16_t(c.args.u32());
    GuestAddr color = c.args.ptr();
    if (!color) return;
    Surface s;
    uint32_t rgb = 0;
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (surfaceForPort(c.rt, port, s)) {
        if (v >= s.top && v < s.bottom && h >= s.left && h < s.right) rgb = rgbOfValue(s, getRaw(s, h, v));
    } else if (port && c.mem.read<uint32_t>(port + 2) == 0) {
        desktopPixel(h, v, rgb);
    }
    c.mem.write<uint16_t>(color, uint16_t(((rgb >> 16) & 0xFF) * 0x101));
    c.mem.write<uint16_t>(color + 2, uint16_t(((rgb >> 8) & 0xFF) * 0x101));
    c.mem.write<uint16_t>(color + 4, uint16_t((rgb & 0xFF) * 0x101));
}
// Boolean GetPixel(short h, short v): whether the current port's pixel is black.
B32_THUNK(_GetPixel) {
    int h = int16_t(c.args.u32()), v = int16_t(c.args.u32());
    Surface s;
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (!surfaceForPort(c.rt, port, s) || v < s.top || v >= s.bottom || h < s.left || h >= s.right) return c.ret(0);
    c.ret((rgbOfValue(s, getRaw(s, h, v)) & 0xFFFFFF) == 0 ? 1 : 0);
}
// void FrameArc(const Rect *, short startAngle, short arcAngle): the part of the oval in the rect from an angle, clockwise from the
// top in degrees of the rect, as lines with the pen, which is left where it was (Praat).
B32_THUNK(_FrameArc) {
    const Rect16 r = readRect(c.mem, c.args.ptr());
    const int start = int16_t(c.args.i32()), arc = int16_t(c.args.i32());
    if (!arc || r.right <= r.left || r.bottom <= r.top) return;
    const GuestAddr at = c.heap.calloc(1, 4);
    auto send = [&](const char *name, std::vector<uint32_t> args) { c.cpu.call(c.rt.thunks().stubFor(name), args); };
    send("_GetPen", {at});
    const int16_t penV = c.mem.read<int16_t>(at), penH = c.mem.read<int16_t>(at + 2);
    c.heap.free(at);
    const double midH = (r.left + r.right - 1) / 2.0, midV = (r.top + r.bottom - 1) / 2.0;
    const double wide = (r.right - r.left - 1) / 2.0, high = (r.bottom - r.top - 1) / 2.0;
    const int steps = std::max(1, std::min(360, std::abs(arc)) / 4);
    for (int i = 0; i <= steps; i++) {
        const double angle = (start + double(std::clamp(arc, -360, 360)) * i / steps) * M_PI / 180;
        const int h = int(std::lround(midH + wide * std::sin(angle))), v = int(std::lround(midV - high * std::cos(angle)));
        send(i ? "_LineTo" : "_MoveTo", {uint32_t(h), uint32_t(v)});
    }
    send("_MoveTo", {uint32_t(penH), uint32_t(penV)});
}
B32_THUNK(_PaintRect) { drawShape(c, Verb::Paint, Shape::Rect, readRect(c.mem, c.args.ptr())); }
B32_THUNK(_FrameRect) { drawShape(c, Verb::Frame, Shape::Rect, readRect(c.mem, c.args.ptr())); }
B32_THUNK(_EraseRect) { drawShape(c, Verb::Erase, Shape::Rect, readRect(c.mem, c.args.ptr())); }
B32_THUNK(_LMGetHiliteMode) { c.ret(hiliteMode.load()); }
B32_THUNK(_LMSetHiliteMode) { hiliteMode = uint8_t(c.args.u32()); }
B32_THUNK(_InvertRect) { drawShape(c, Verb::Invert, Shape::Rect, readRect(c.mem, c.args.ptr())); }
B32_THUNK(_FillRect) {
    Rect16 r = readRect(c.mem, c.args.ptr());
    GuestAddr pat = c.args.ptr();
    uint8_t pattern[8];
    for (int i = 0; i < 8; i++) pattern[i] = pat ? c.mem.read<uint8_t>(pat + uint32_t(i)) : 0xFF;
    drawShape(c, Verb::Fill, Shape::Rect, r, 0, 0, pattern);
}
B32_THUNK(_PaintOval) { drawShape(c, Verb::Paint, Shape::Oval, readRect(c.mem, c.args.ptr())); }
B32_THUNK(_FrameOval) { drawShape(c, Verb::Frame, Shape::Oval, readRect(c.mem, c.args.ptr())); }
B32_THUNK(_EraseOval) { drawShape(c, Verb::Erase, Shape::Oval, readRect(c.mem, c.args.ptr())); }
B32_THUNK(_InvertOval) { drawShape(c, Verb::Invert, Shape::Oval, readRect(c.mem, c.args.ptr())); }
// void FillOval(const Rect *, const Pattern *), FillRoundRect(const Rect *, short ovalWidth, short ovalHeight,
// const Pattern *), InvertRoundRect(const Rect *, short, short): as FillRect, InvertRect (Zoltan!).
namespace {
void readPattern(Call &c, GuestAddr pat, uint8_t pattern[8]) {
    for (int i = 0; i < 8; i++) pattern[i] = pat ? c.mem.read<uint8_t>(pat + uint32_t(i)) : 0xFF;
}
}  // namespace
B32_THUNK(_FillOval) {
    Rect16 r = readRect(c.mem, c.args.ptr());
    uint8_t pattern[8];
    readPattern(c, c.args.ptr(), pattern);
    drawShape(c, Verb::Fill, Shape::Oval, r, 0, 0, pattern);
}
B32_THUNK(_FillRoundRect) {
    Rect16 r = readRect(c.mem, c.args.ptr());
    int ow = int16_t(c.args.i32()), oh = int16_t(c.args.i32());
    uint8_t pattern[8];
    readPattern(c, c.args.ptr(), pattern);
    drawShape(c, Verb::Fill, Shape::RoundRect, r, ow, oh, pattern);
}
B32_THUNK(_InvertRoundRect) {
    Rect16 r = readRect(c.mem, c.args.ptr());
    int ow = int16_t(c.args.i32()), oh = int16_t(c.args.i32());
    drawShape(c, Verb::Invert, Shape::RoundRect, r, ow, oh);
}
// void PaintRoundRect(const Rect *, short ovalWidth, short ovalHeight), FrameRoundRect, EraseRoundRect
B32_THUNK(_PaintRoundRect) {
    Rect16 r = readRect(c.mem, c.args.ptr());
    int ow = int16_t(c.args.i32()), oh = int16_t(c.args.i32());
    drawShape(c, Verb::Paint, Shape::RoundRect, r, ow, oh);
}
B32_THUNK(_FrameRoundRect) {
    Rect16 r = readRect(c.mem, c.args.ptr());
    int ow = int16_t(c.args.i32()), oh = int16_t(c.args.i32());
    drawShape(c, Verb::Frame, Shape::RoundRect, r, ow, oh);
}
B32_THUNK(_EraseRoundRect) {
    Rect16 r = readRect(c.mem, c.args.ptr());
    int ow = int16_t(c.args.i32()), oh = int16_t(c.args.i32());
    drawShape(c, Verb::Erase, Shape::RoundRect, r, ow, oh);
}
// void FillCRect(const Rect *, PixPatHandle): a pixel pattern's one-bit form (pat1Data, at 20 of the PixPat), with
// the port's colours; a full-colour pattern's pixels are tiled when its PixMap is 8-bit or deeper.
B32_THUNK(_FillCRect) {
    Rect16 r = readRect(c.mem, c.args.ptr());
    GuestAddr pp = c.args.ptr();
    GuestAddr pat = pp ? c.mem.read<uint32_t>(pp) : 0;
    uint8_t pattern[8];
    for (int i = 0; i < 8; i++) pattern[i] = pat ? c.mem.read<uint8_t>(pat + 20 + uint32_t(i)) : 0xFF;
    GuestAddr mapHandle = pat ? c.mem.read<uint32_t>(pat + 2) : 0, dataHandle = pat ? c.mem.read<uint32_t>(pat + 6) : 0;
    Surface s;
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (pat && c.mem.read<int16_t>(pat) == 1 && mapHandle && dataHandle && surfaceForPort(c.rt, port, s)) {
        GuestAddr map = c.mem.read<uint32_t>(mapHandle);
        Surface tile = surfaceForBits(c.mem, map);
        tile.base = c.mem.read<uint32_t>(dataHandle);
        // A 1-bit pixel pattern's two colours are its own colour table's (CrossCards' 'ppat' 201, its shadows: two
        // dark greys), not white and black.
        if (map && tile.depth == 1 && (c.mem.read<uint16_t>(map + 4) & 0x8000) && c.mem.read<uint32_t>(map + 42))
            tile.palette = paletteOf(c.mem, c.mem.read<uint32_t>(map + 42));
        int tw = tile.right - tile.left, th = tile.bottom - tile.top;
        if (map && tile.base && tw > 0 && th > 0 && tile.depth >= 1) {  // any depth: CrossCards' background is 4-bit, its shadows 1-bit
            forClippedSpans(s, r.top + s.dy, r.left + s.dx, r.bottom + s.dy, r.right + s.dx, [&](int y, int x0, int x1) {
                for (int x = x0; x < x1; x++) {
                    int lx = ((x - s.dx) % tw + tw) % tw, ly = ((y - s.dy) % th + th) % th;
                    putRaw(s, x, y, valueOf(s, rgbOfValue(tile, getRaw(tile, tile.left + lx, tile.top + ly))));
                }
            });
            if (s.window) b32::appkit::showCarbonWindowPort(c.rt, port);
            return;
        }
    }
    drawShape(c, Verb::Fill, Shape::Rect, r, 0, 0, pattern);
}
// void FillCRgn(RgnHandle, PixPatHandle): the region filled with a colour pattern, tiled from the port's origin as
// FillCRect does (a pixel pattern, type 1), else its black-and-white pattern (CrossCards fills its board's squares
// so).
B32_THUNK(_FillCRgn) {
    Region rgn = readRegion(c.mem, c.args.ptr());
    GuestAddr pp = c.args.ptr();
    GuestAddr pat = pp ? c.mem.read<uint32_t>(pp) : 0;
    uint8_t pattern[8];
    for (int i = 0; i < 8; i++) pattern[i] = pat ? c.mem.read<uint8_t>(pat + 20 + uint32_t(i)) : 0xFF;
    GuestAddr mapHandle = pat ? c.mem.read<uint32_t>(pat + 2) : 0, dataHandle = pat ? c.mem.read<uint32_t>(pat + 6) : 0;
    Surface s;
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    static const bool trace = getenv("B32_TRACE_COPYBITS") != nullptr;
    if (trace)
        log("FillCRgn from 0x%08x: region (%d,%d,%d,%d)%s, pattern type %d, map %s, port 0x%08x", c.cpu.returnAddress(), rgn.top, rgn.left,
            rgn.bottom, rgn.right, rgn.rect ? " a rect" : "", pat ? c.mem.read<int16_t>(pat) : -1, mapHandle ? "yes" : "no", port);
    if (!rgn.empty() && pat && c.mem.read<int16_t>(pat) == 1 && mapHandle && dataHandle && surfaceForPort(c.rt, port, s)) {
        GuestAddr map = c.mem.read<uint32_t>(mapHandle);
        Surface tile = surfaceForBits(c.mem, map);
        tile.base = c.mem.read<uint32_t>(dataHandle);
        // A 1-bit pixel pattern's two colours are its own colour table's (CrossCards' 'ppat' 201, its shadows: two
        // dark greys), not white and black.
        if (map && tile.depth == 1 && (c.mem.read<uint16_t>(map + 4) & 0x8000) && c.mem.read<uint32_t>(map + 42))
            tile.palette = paletteOf(c.mem, c.mem.read<uint32_t>(map + 42));
        int tw = tile.right - tile.left, th = tile.bottom - tile.top;
        if (trace) {
            GuestAddr th2 = c.mem.read<uint32_t>(map + 42), t = th2 ? c.mem.read<uint32_t>(th2) : 0;
            if (t)
                log("  its colour table 0x%08x: flags %04x, size %d, entries %04x:%04x%04x%04x %04x:%04x%04x%04x; rowBytes %04x", th2,
                    c.mem.read<uint16_t>(t + 4), c.mem.read<int16_t>(t + 6), c.mem.read<uint16_t>(t + 8), c.mem.read<uint16_t>(t + 10),
                    c.mem.read<uint16_t>(t + 12), c.mem.read<uint16_t>(t + 14), c.mem.read<uint16_t>(t + 16), c.mem.read<uint16_t>(t + 18),
                    c.mem.read<uint16_t>(t + 20), c.mem.read<uint16_t>(t + 22), c.mem.read<uint16_t>(map + 4));
        }
        if (trace)
            log("  FillCRgn's pattern: %dx%d at %d bits, base 0x%08x, first pixels %06x %06x %06x", tw, th, tile.depth, tile.base,
                tile.base ? rgbOfValue(tile, getRaw(tile, tile.left, tile.top)) : 0, tile.base && tw > 1 ? rgbOfValue(tile, getRaw(tile, tile.left + 1, tile.top)) : 0,
                tile.base && th > 1 ? rgbOfValue(tile, getRaw(tile, tile.left, tile.top + 1)) : 0);
        if (map && tile.base && tw > 0 && th > 0 && tile.depth >= 1) {  // any depth: CrossCards' background is 4-bit, its shadows 1-bit
            RegionWalker walk(rgn);
            std::vector<int> row;
            for (int y = rgn.top; y < rgn.bottom; y++) {
                if (rgn.rect) row = {rgn.left, rgn.right};
                else row = walk.at(y);
                for (size_t i = 0; i + 1 < row.size(); i += 2)
                    forClippedSpans(s, y + s.dy, row[i] + s.dx, y + 1 + s.dy, row[i + 1] + s.dx, [&](int py, int x0, int x1) {
                        for (int x = x0; x < x1; x++) {
                            int lx = ((x - s.dx) % tw + tw) % tw, ly = ((py - s.dy) % th + th) % th;
                            putRaw(s, x, py, valueOf(s, rgbOfValue(tile, getRaw(tile, tile.left + lx, tile.top + ly))));
                        }
                    });
            }
            if (s.window) b32::appkit::showCarbonWindowPort(c.rt, port);
            return;
        }
    }
    drawRegion(c, Verb::Fill, rgn, pattern);
}
// void PaintRgn(RgnHandle), EraseRgn, InvertRgn, FrameRgn, FillRgn(RgnHandle, const Pattern *)
B32_THUNK(_PaintRgn) { drawRegion(c, Verb::Paint, readRegion(c.mem, c.args.ptr())); }
B32_THUNK(_EraseRgn) { drawRegion(c, Verb::Erase, readRegion(c.mem, c.args.ptr())); }
B32_THUNK(_InvertRgn) { drawRegion(c, Verb::Invert, readRegion(c.mem, c.args.ptr())); }
B32_THUNK(_FrameRgn) {
    Region r = readRegion(c.mem, c.args.ptr());
    if (b32::appkit::qdRegionOpen()) return addToOpenRegion(r);
    drawRegion(c, Verb::Frame, r);
}
B32_THUNK(_FillRgn) {
    Region r = readRegion(c.mem, c.args.ptr());
    GuestAddr pat = c.args.ptr();
    uint8_t pattern[8];
    for (int i = 0; i < 8; i++) pattern[i] = pat ? c.mem.read<uint8_t>(pat + uint32_t(i)) : 0xFF;
    drawRegion(c, Verb::Fill, r, pattern);
}

// The pen: void PenSize(short width, short height), PenMode(short), PenPat(const Pattern *), PenNormal(void),
// HidePen(void), ShowPen(void), BackPat(const Pattern *), TextMode(short).
B32_THUNK(_PenSize) {
    int16_t w = int16_t(c.args.i32()), h = int16_t(c.args.i32());
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) { p.penWidth = w, p.penHeight = h; });
}
B32_THUNK(_PenMode) {
    int16_t mode = int16_t(c.args.i32());
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) { p.penMode = mode; });
}
B32_THUNK(_PenPat) {
    GuestAddr pat = c.args.ptr();
    uint8_t bytes[8];
    for (int i = 0; i < 8; i++) bytes[i] = pat ? c.mem.read<uint8_t>(pat + uint32_t(i)) : 0xFF;
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) {
        std::memcpy(p.penPattern, bytes, 8);
        p.penPixPat = 0;
    });
}
B32_THUNK(_BackPat) {
    GuestAddr pat = c.args.ptr();
    uint8_t bytes[8];
    for (int i = 0; i < 8; i++) bytes[i] = pat ? c.mem.read<uint8_t>(pat + uint32_t(i)) : 0;
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) {
        std::memcpy(p.backPattern, bytes, 8);
        p.backPixPat = 0;
    });
}
// void BackPixPat(PixPatHandle): erasing paints with it (its pixels, or its one-bit form).
B32_THUNK(_BackPixPat) {
    GuestAddr pp = c.args.ptr();
    GuestAddr pat = pp ? c.mem.read<uint32_t>(pp) : 0;
    uint8_t bytes[8] = {};
    for (int i = 0; i < 8 && pat; i++) bytes[i] = c.mem.read<uint8_t>(pat + 20 + uint32_t(i));
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) {
        std::memcpy(p.backPattern, bytes, 8);
        p.backPixPat = pp;
    });
}
// void PenPixPat(PixPatHandle): painting in patCopy tiles its pixels (Revolution paints every background so, from a
// pattern it fills through a GWorld); other modes, and a pattern of fewer than 8 bits, take its one-bit form.
B32_THUNK(_PenPixPat) {
    GuestAddr pp = c.args.ptr();
    GuestAddr pat = pp ? c.mem.read<uint32_t>(pp) : 0;
    uint8_t bytes[8];
    for (int i = 0; i < 8; i++) bytes[i] = pat ? c.mem.read<uint8_t>(pat + 20 + uint32_t(i)) : 0xFF;
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) {
        std::memcpy(p.penPattern, bytes, 8);
        p.penPixPat = pp;
    });
}
// Boolean IsPortOffscreen(CGrafPtr): a GWorld's port.
B32_THUNK(_IsPortOffscreen) { c.ret(b32::appkit::isWorldPort(c.args.ptr()) ? 1 : 0); }
B32_THUNK(_PenNormal) {
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [](PortState &p) {
        p.penWidth = p.penHeight = 1;
        p.penMode = kPatCopy;
        std::memset(p.penPattern, 0xFF, 8);
        p.penPixPat = 0;
    });
}
B32_THUNK(_HidePen) { b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [](PortState &p) { p.penHidden++; }); }
B32_THUNK(_ShowPen) { b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [](PortState &p) { p.penHidden--; }); }
B32_THUNK(_TextMode) {
    int16_t mode = int16_t(c.args.i32());
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) { p.textMode = mode; });
}
B32_THUNK(_CharExtra) { c.args.u32(); }
// void GetPenState(PenState *), SetPenState(const PenState *): PenState { Point pnLoc (v, h); Point pnSize;
// short pnMode; Pattern pnPat; }.
B32_THUNK(_GetPenState) {
    GuestAddr out = c.args.ptr();
    PortState st = b32::appkit::portState(b32::appkit::currentQuickDrawPort());
    const int16_t fields[5] = {st.penV, st.penH, st.penHeight, st.penWidth, st.penMode};
    c.mem.writeArray<int16_t>(out, fields, 5);
    for (int i = 0; i < 8; i++) c.mem.write<uint8_t>(out + 10 + uint32_t(i), st.penPattern[i]);
}
// Point *GetPortPenLocation(CGrafPtr, Point *), short GetPortPenVisibility(CGrafPtr): 0 when the pen draws, less when
// HidePen hid it.
B32_THUNK(_GetPortPenLocation) {
    GuestAddr port = c.args.ptr(), out = c.args.ptr();
    PortState st = b32::appkit::portState(port);
    if (out) c.mem.write<int16_t>(out, st.penV), c.mem.write<int16_t>(out + 2, st.penH);
    c.ret(out);
}
B32_THUNK(_GetPortPenVisibility) { c.ret(uint32_t(int32_t(-b32::appkit::portState(c.args.ptr()).penHidden))); }
B32_THUNK(_SetPenState) {
    GuestAddr in = c.args.ptr();
    PortState read;
    read.penV = c.mem.read<int16_t>(in), read.penH = c.mem.read<int16_t>(in + 2);
    read.penHeight = c.mem.read<int16_t>(in + 4), read.penWidth = c.mem.read<int16_t>(in + 6);
    read.penMode = c.mem.read<int16_t>(in + 8);
    for (int i = 0; i < 8; i++) read.penPattern[i] = c.mem.read<uint8_t>(in + 10 + uint32_t(i));
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) {
        p.penV = read.penV, p.penH = read.penH, p.penWidth = read.penWidth, p.penHeight = read.penHeight, p.penMode = read.penMode;
        std::memcpy(p.penPattern, read.penPattern, 8);
    });
}

// Lines between OpenRgn and CloseRgn outline the region and draw nothing. A line that begins where the last one ended goes
// on with its outline. SuperCard makes the region of each picture from a polygon's points this way.
namespace {
std::mutex regionLinesLock;
std::vector<std::vector<std::pair<int, int>>> regionLines;
bool lineInRegion(int h0, int v0, int h1, int v1) {
    if (!b32::appkit::qdRegionOpen()) return false;
    std::lock_guard guard(regionLinesLock);
    if (regionLines.empty() || regionLines.back().back() != std::pair{h0, v0}) regionLines.push_back({{h0, v0}});
    regionLines.back().push_back({h1, v1});
    return true;
}
}  // namespace
void b32::appkit::qdRegionAddLines() {
    std::vector<std::vector<std::pair<int, int>>> outlines;
    {
        std::lock_guard guard(regionLinesLock);
        outlines.swap(regionLines);
    }
    for (auto &outline : outlines) {
        Region r = polyRegion(outline);
        if (!r.empty() && !r.rows.empty()) addToOpenRegion(r);
    }
}
// Lines: void LineTo(short h, short v), Line(short dh, short dv). In an open polygon they add a point.
B32_THUNK(_LineTo) {
    int h = int16_t(c.args.i32()), v = int16_t(c.args.i32());
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    PortState st = b32::appkit::portState(port);
    {
        std::lock_guard guard(polyLock);
        if (polyOpen) {
            if (polyPoints.empty()) polyPoints.push_back({st.penH, st.penV});
            polyPoints.push_back({h, v});
        }
    }
    if (!polyOpen && !lineInRegion(st.penH, st.penV, h, v)) drawLine(c, st.penH, st.penV, h, v);
    b32::appkit::editPortState(port, [&](PortState &p) { p.penH = int16_t(h), p.penV = int16_t(v); });
}
B32_THUNK(_Line) {
    int dh = int16_t(c.args.i32()), dv = int16_t(c.args.i32());
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    PortState st = b32::appkit::portState(port);
    int h = st.penH + dh, v = st.penV + dv;
    {
        std::lock_guard guard(polyLock);
        if (polyOpen) {
            if (polyPoints.empty()) polyPoints.push_back({st.penH, st.penV});
            polyPoints.push_back({h, v});
        }
    }
    if (!polyOpen && !lineInRegion(st.penH, st.penV, h, v)) drawLine(c, st.penH, st.penV, h, v);
    b32::appkit::editPortState(port, [&](PortState &p) { p.penH = int16_t(h), p.penV = int16_t(v); });
}

// Polygons: PolyHandle OpenPoly(void), void ClosePoly(void), KillPoly(PolyHandle), PaintPoly(PolyHandle) and the
// others. The handle is made at OpenPoly and filled at ClosePoly.
GuestAddr openPolyHandle = 0;
B32_THUNK(_OpenPoly) {
    std::lock_guard guard(polyLock);
    polyOpen = true;
    polyPoints.clear();
    openPolyHandle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(openPolyHandle, c.heap.calloc(1, 10));
    c.ret(openPolyHandle);
}
B32_THUNK(_ClosePoly) {
    std::lock_guard guard(polyLock);
    polyOpen = false;
    if (!openPolyHandle) return;
    uint32_t size = 10 + 4 * uint32_t(polyPoints.size());
    GuestAddr p = c.heap.calloc(1, size);
    int top = 32767, left = 32767, bottom = -32768, right = -32768;
    for (size_t i = 0; i < polyPoints.size(); i++) {
        auto [h, v] = polyPoints[i];
        c.mem.write<int16_t>(p + 10 + uint32_t(i) * 4, int16_t(v));
        c.mem.write<int16_t>(p + 12 + uint32_t(i) * 4, int16_t(h));
        top = std::min(top, v), left = std::min(left, h), bottom = std::max(bottom, v), right = std::max(right, h);
    }
    c.mem.write<uint16_t>(p, uint16_t(size));
    if (!polyPoints.empty()) {
        const int16_t box[4] = {int16_t(top), int16_t(left), int16_t(bottom), int16_t(right)};
        c.mem.writeArray<int16_t>(p + 2, box, 4);
    }
    c.mem.write<uint32_t>(openPolyHandle, p);
    openPolyHandle = 0;
}
B32_THUNK(_KillPoly) { c.args.ptr(); }
B32_THUNK(_PaintPoly) { drawRegion(c, Verb::Paint, polyRegion(readPoly(c.mem, c.args.ptr()))); }
B32_THUNK(_ErasePoly) { drawRegion(c, Verb::Erase, polyRegion(readPoly(c.mem, c.args.ptr()))); }
B32_THUNK(_InvertPoly) { drawRegion(c, Verb::Invert, polyRegion(readPoly(c.mem, c.args.ptr()))); }
// void PaintArc, EraseArc and InvertArc(const Rect *, short startAngle, short arcAngle), FillArc with a Pattern: the wedge from the middle of the rect, FrameArc's angles.
// void PtToAngle(const Rect *, Point, short *angle): the angle, 0 to 359, of a point from the middle of the rect, in the rect's proportions.
namespace {
Region arcRegion(const Rect16 &r, int start, int arc) {
    std::vector<std::pair<int, int>> pts;
    if (!arc || r.right <= r.left || r.bottom <= r.top) return Region{};
    const double wide = (r.right - r.left) / 2.0, high = (r.bottom - r.top) / 2.0, midH = r.left + wide, midV = r.top + high;
    const bool whole = std::abs(arc) >= 360;
    if (!whole) pts.push_back({int(std::lround(midH)), int(std::lround(midV))});
    const int steps = std::max(1, std::min(360, std::abs(arc)) / 3);
    for (int i = 0; i <= steps; i++) {
        const double angle = (start + double(std::clamp(arc, -360, 360)) * i / steps) * M_PI / 180;
        pts.push_back({int(std::lround(midH + wide * std::sin(angle))), int(std::lround(midV - high * std::cos(angle)))});
    }
    pts.push_back(pts.front());
    return polyRegion(pts);
}
void drawArc(Call &c, Verb verb, bool patterned = false) {
    const Rect16 r = readRect(c.mem, c.args.ptr());
    const int start = int16_t(c.args.i32()), arc = int16_t(c.args.i32());
    uint8_t pattern[8];
    if (patterned) readPattern(c, c.args.ptr(), pattern);
    const Region wedge = arcRegion(r, start, arc);
    if (wedge.empty()) return;
    if (patterned) drawRegion(c, verb, wedge, pattern);
    else drawRegion(c, verb, wedge);
}
}  // namespace
B32_THUNK(_PaintArc) { drawArc(c, Verb::Paint); }
B32_THUNK(_EraseArc) { drawArc(c, Verb::Erase); }
B32_THUNK(_InvertArc) { drawArc(c, Verb::Invert); }
B32_THUNK(_FillArc) { drawArc(c, Verb::Fill, true); }
B32_THUNK(_PtToAngle) {
    const Rect16 r = readRect(c.mem, c.args.ptr());
    const uint32_t point = c.args.u32();
    const GuestAddr out = c.args.ptr();
    // A Point by value: v first in memory, so in the low half here on Intel and the high half on PowerPC.
    const int v = int16_t(kGuestBigEndian ? point >> 16 : point), h = int16_t(kGuestBigEndian ? point : point >> 16);
    const double wide = std::max(1, r.right - r.left), high = std::max(1, r.bottom - r.top);
    const double angle = std::atan2((h - (r.left + r.right) / 2.0) / wide, ((r.top + r.bottom) / 2.0 - v) / high) * 180 / M_PI;
    if (out) c.mem.write<int16_t>(out, int16_t(int(std::lround(angle) + 360) % 360));
}
// void FillPoly(PolyHandle, const Pattern *): as FillRgn over the polygon's region.
B32_THUNK(_FillPoly) {
    Region r = polyRegion(readPoly(c.mem, c.args.ptr()));
    GuestAddr pat = c.args.ptr();
    uint8_t pattern[8];
    for (int i = 0; i < 8; i++) pattern[i] = pat ? c.mem.read<uint8_t>(pat + uint32_t(i)) : 0xFF;
    drawRegion(c, Verb::Fill, r, pattern);
}
B32_THUNK(_FramePoly) {
    std::vector<std::pair<int, int>> pts = readPoly(c.mem, c.args.ptr());
    if (b32::appkit::qdRegionOpen()) {
        Region r = polyRegion(pts);
        if (!r.empty() && !r.rows.empty()) addToOpenRegion(r);
        return;
    }
    for (size_t i = 0; i + 1 < pts.size(); i++) drawLine(c, pts[i].first, pts[i].second, pts[i + 1].first, pts[i + 1].second);
}

// Clipping: void ClipRect(const Rect *), SetClip(RgnHandle), GetClip(RgnHandle).
B32_THUNK(_ClipRect) {
    Rect16 r = readRect(c.mem, c.args.ptr());
    std::vector<uint8_t> bytes(10);
    const int fields[5] = {10, r.top, r.left, r.bottom, r.right};
    for (int i = 0; i < 5; i++) {
        uint16_t v = uint16_t(fields[i]);
        bytes[size_t(i) * 2] = kGuestBigEndian ? uint8_t(v >> 8) : uint8_t(v);
        bytes[size_t(i) * 2 + 1] = kGuestBigEndian ? uint8_t(v) : uint8_t(v >> 8);
    }
    // The whole plane (QuickDraw's default) clips nothing.
    if (r.top <= -32000 && r.left <= -32000 && r.bottom >= 32000 && r.right >= 32000) bytes.clear();
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) { p.clip = bytes; });
}
B32_THUNK(_SetClip) {
    std::vector<uint8_t> bytes = regionBytes(c.mem, c.args.ptr());
    Region r = bytes.empty() ? Region{} : regionFromBytes(bytes.data(), bytes.size(), kGuestBigEndian);
    if (r.rect && r.top <= -32000 && r.left <= -32000 && r.bottom >= 32000 && r.right >= 32000) bytes.clear();
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) { p.clip = bytes; });
}
// void SetPortClipRegion(CGrafPtr, RgnHandle): SetClip's for any port (Mike's Marbles clips its offscreen worlds so).
B32_THUNK(_SetPortClipRegion) {
    GuestAddr port = c.args.ptr();
    std::vector<uint8_t> bytes = regionBytes(c.mem, c.args.ptr());
    if (!port) return;
    Region r = bytes.empty() ? Region{} : regionFromBytes(bytes.data(), bytes.size(), kGuestBigEndian);
    if (r.rect && r.top <= -32000 && r.left <= -32000 && r.bottom >= 32000 && r.right >= 32000) bytes.clear();
    b32::appkit::editPortState(port, [&](PortState &p) { p.clip = bytes; });
}
namespace {
void copyClip(Call &c, GuestAddr port, GuestAddr handle);
}
B32_THUNK(_GetClip) {
    GuestAddr handle = c.args.ptr();
    if (handle) copyClip(c, b32::appkit::currentQuickDrawPort(), handle);
}
// RgnHandle GetPortClipRegion(CGrafPtr, RgnHandle): GetClip's for any port (REALbasic tests its controls' rects
// against it before drawing them).
B32_THUNK(_GetPortClipRegion) {
    GuestAddr port = c.args.ptr(), handle = c.args.ptr();
    if (handle && port) copyClip(c, port, handle);
    c.ret(handle);
}
namespace {
void copyClip(Call &c, GuestAddr port, GuestAddr handle) {
    std::vector<uint8_t> bytes = b32::appkit::portState(port).clip;
    if (bytes.empty()) {  // the whole plane
        bytes.resize(10);
        const int fields[5] = {10, -32767, -32767, 32767, 32767};
        for (int i = 0; i < 5; i++) {
            uint16_t v = uint16_t(fields[i]);
            bytes[size_t(i) * 2] = kGuestBigEndian ? uint8_t(v >> 8) : uint8_t(v);
            bytes[size_t(i) * 2 + 1] = kGuestBigEndian ? uint8_t(v) : uint8_t(v >> 8);
        }
    }
    GuestAddr block = c.mem.read<uint32_t>(handle);
    if (!block || c.heap.sizeOf(block) < bytes.size()) {
        block = c.heap.calloc(1, uint32_t(bytes.size()));
        c.mem.write<uint32_t>(handle, block);
    }
    c.mem.copyIn(block, bytes.data(), bytes.size());
}
}  // namespace

// void SetOrigin(short h, short v): the port's top left becomes (h, v). A GWorld's rect and its PixMap's bounds
// move by the change, as QuickDraw moved them; a window's origin is kept with its port.
B32_THUNK(_SetOrigin) {
    int h = int16_t(c.args.i32()), v = int16_t(c.args.i32());
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    static const bool traceShapes = getenv("B32_TRACE_SHAPES") != nullptr;
    if (traceShapes) log("SetOrigin(%d, %d) in port 0x%08x", h, v, port);
    if (!port) return;
    if (b32::appkit::syncWindowPort(c.rt, port)) {
        // The visible region moves with the coordinates, and with it the update region an update draws in. The clip region
        // stays as it is. FLTK sets the origin for each view in a window, and the window behind the views was not redrawn.
        b32::appkit::editPortState(port, [&](PortState &p) {
            if (!p.updateClip.empty()) p.updateClip = b32::appkit::offsetRegionRecord(p.updateClip, h - p.originH, v - p.originV);
            p.originH = int16_t(h), p.originV = int16_t(v);
        });
        b32::appkit::syncWindowPort(c.rt, port);
        return;
    }
    if (!b32::appkit::isWorldPort(port)) return;
    GuestAddr rect = port + b32::appkit::kPortRect;
    int dh = h - c.mem.read<int16_t>(rect + 2), dv = v - c.mem.read<int16_t>(rect);
    if (!dh && !dv) return;
    auto shift = [&](GuestAddr r) {
        c.mem.write<int16_t>(r, int16_t(c.mem.read<int16_t>(r) + dv));
        c.mem.write<int16_t>(r + 2, int16_t(c.mem.read<int16_t>(r + 2) + dh));
        c.mem.write<int16_t>(r + 4, int16_t(c.mem.read<int16_t>(r + 4) + dv));
        c.mem.write<int16_t>(r + 6, int16_t(c.mem.read<int16_t>(r + 6) + dh));
    };
    shift(rect);
    GuestAddr handle = c.mem.read<uint32_t>(port + b32::appkit::kPortPixMap);
    if (GuestAddr map = handle ? c.mem.read<uint32_t>(handle) : 0) shift(map + 6);
}

// Text: void DrawString(ConstStr255Param), DrawText(const void *, short first, short count), DrawChar(CharParameter);
// short StringWidth(ConstStr255Param), CharWidth(CharParameter).
B32_THUNK(_DrawString) {
    GuestAddr s = c.args.ptr();
    if (!s) return;
    drawTextAtPen(c, macRoman(c.mem.ptr<char>(s + 1), c.mem.read<uint8_t>(s)));
}
B32_THUNK(_DrawText) {
    GuestAddr text = c.args.ptr();
    int first = int16_t(c.args.i32()), count = int16_t(c.args.i32());
    if (!text || count <= 0) return;
    drawTextAtPen(c, macRoman(c.mem.ptr<char>(text + uint32_t(first)), size_t(count)));
}
// The calls for justified text (QuickDrawText.h). The slop, a Fixed number of points, is spread over the text's spaces.
// Every run counts as the only one on its line, and the scaling (numer, denom) is 1.
namespace {
int spacesIn(const char *text, int length) { return int(std::count(text, text + length, ' ')); }
// The left edge of each character and then the text's right edge, in points from its left.
std::vector<double> characterEdges(const char *text, int length, double slop) {
    std::vector<double> edges(size_t(length) + 1, 0);
    if (length <= 0) return edges;
    CTFontRef font = fontOf(b32::appkit::portState(b32::appkit::currentQuickDrawPort()));
    NSAttributedString *a = [[[NSAttributedString alloc] initWithString:macRoman(text, size_t(length))
                                                             attributes:@{(id)kCTFontAttributeName : (__bridge id)font}] autorelease];
    CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)a);
    const int spaces = spacesIn(text, length);
    double added = 0;
    for (int i = 0; i <= length; i++) {
        edges[size_t(i)] = (i == length ? CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr)
                                        : double(CTLineGetOffsetForStringIndex(line, i, nullptr))) + added;
        if (i < length && text[i] == ' ' && spaces) added += slop / spaces;
    }
    CFRelease(line);
    CFRelease(font);
    return edges;
}
}  // namespace
// void DrawJustified(Ptr text, long length, Fixed slop, JustStyleCode, Point numer, Point denom)
B32_THUNK(_DrawJustified) {
    GuestAddr text = c.args.ptr();
    int length = c.args.i32();
    double slop = c.args.i32() / 65536.0;
    if (!text || length <= 0) return;
    std::string s(c.mem.ptr<char>(text), size_t(length));
    const int spaces = spacesIn(s.data(), length);
    if (!spaces || slop == 0) return drawTextAtPen(c, macRoman(s.data(), s.size()));
    double owed = 0;
    for (size_t from = 0; from < s.size();) {
        size_t space = s.find(' ', from), to = space == std::string::npos ? s.size() : space + 1;
        drawTextAtPen(c, macRoman(s.data() + from, to - from));
        if (space != std::string::npos) {
            owed += slop / spaces;
            int whole = int(std::floor(owed));
            owed -= whole;
            b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](PortState &p) { p.penH = int16_t(p.penH + whole); });
        }
        from = to;
    }
}
// Fixed PortionLine(Ptr text, long length, JustStyleCode, Point numer, Point denom): this run's share of a line's slop,
// in the same measure for every run (its count of spaces).
B32_THUNK(_PortionLine) {
    GuestAddr text = c.args.ptr();
    int length = c.args.i32();
    c.ret(text && length > 0 ? uint32_t(spacesIn(c.mem.ptr<char>(text), length)) << 16 : 0);
}
// short CharToPixel(Ptr text, long length, Fixed slop, long offset, short direction, ...): where the character at an
// offset begins.
B32_THUNK(_CharToPixel) {
    GuestAddr text = c.args.ptr();
    int length = c.args.i32();
    double slop = c.args.i32() / 65536.0;
    int offset = c.args.i32();
    if (!text || length <= 0) return c.ret(0);
    std::vector<double> edges = characterEdges(c.mem.ptr<char>(text), length, slop);
    c.ret(uint32_t(int32_t(std::lround(edges[size_t(std::clamp(offset, 0, length))]))));
}
// short PixelToChar(Ptr text, long length, Fixed slop, Fixed width, Boolean *leadingEdge, Fixed *widthRemaining, ...): the
// character a point falls on when on its left half (leadingEdge true), else the next one. widthRemaining is -1, or what
// is left of the width past the text's end.
B32_THUNK(_PixelToChar) {
    GuestAddr text = c.args.ptr();
    int length = c.args.i32();
    double slop = c.args.i32() / 65536.0;
    int32_t width = c.args.i32();
    GuestAddr leading = c.args.ptr(), remaining = c.args.ptr();
    std::vector<double> edges = characterEdges(text ? c.mem.ptr<char>(text) : "", text ? std::max(length, 0) : 0, slop);
    const double at = width / 65536.0;
    const int count = int(edges.size()) - 1;
    int found = count;
    bool left = false;
    int32_t rest = -1;
    if (at >= edges.back()) {
        rest = int32_t((at - edges.back()) * 65536);
    } else {
        for (int i = 0; i < count; i++)
            if (at < edges[size_t(i) + 1]) {
                left = at < (edges[size_t(i)] + edges[size_t(i) + 1]) / 2;
                found = left ? i : i + 1;
                break;
            }
    }
    if (leading) c.mem.write<uint8_t>(leading, left ? 1 : 0);
    if (remaining) c.mem.write<int32_t>(remaining, rest);
    c.ret(uint32_t(found));
}
B32_THUNK(_DrawChar) {
    char ch = char(c.args.u32() & 0xFF);
    drawTextAtPen(c, macRoman(&ch, 1));
}
B32_THUNK(_StringWidth) {
    GuestAddr s = c.args.ptr();
    if (!s) return c.ret(0);
    CTFontRef font = fontOf(b32::appkit::portState(b32::appkit::currentQuickDrawPort()));
    double w = textWidth(macRoman(c.mem.ptr<char>(s + 1), c.mem.read<uint8_t>(s)), font);
    CFRelease(font);
    c.ret(uint32_t(int32_t(std::lround(w))));
}
B32_THUNK(_CharWidth) {
    char ch = char(c.args.u32() & 0xFF);
    CTFontRef font = fontOf(b32::appkit::portState(b32::appkit::currentQuickDrawPort()));
    double w = textWidth(macRoman(&ch, 1), font);
    CFRelease(font);
    c.ret(uint32_t(int32_t(std::lround(w))));
}
// short TruncString(short width, Str255 string, TruncCode where): cut to fit, with an ellipsis (Mac Roman 0xC9) at
// the end (truncEnd 0) or in the middle (truncMiddle 0x4000); 1 if it was cut, 0 if it fitted.
B32_THUNK(_TruncString) {
    int width = int16_t(c.args.i32());
    GuestAddr s = c.args.ptr();
    int where = int16_t(c.args.i32());
    if (!s) return c.ret(0);
    std::string text(c.mem.ptr<char>(s + 1), c.mem.read<uint8_t>(s));
    CTFontRef font = fontOf(b32::appkit::portState(b32::appkit::currentQuickDrawPort()));
    auto fits = [&](const std::string &t) { return textWidth(macRoman(t.data(), t.size()), font) <= width; };
    int result = 0;
    if (!fits(text)) {
        result = 1;
        std::string cut;
        for (size_t keep = text.size(); keep-- > 0;) {
            if (where == 0x4000) {
                size_t head = (keep + 1) / 2, tail = keep / 2;
                cut = text.substr(0, head) + "\xC9" + text.substr(text.size() - tail);
            } else {
                cut = text.substr(0, keep) + "\xC9";
            }
            if (fits(cut) || keep == 0) break;
        }
        text = cut;
        c.mem.write<uint8_t>(s, uint8_t(text.size()));
        c.mem.copyIn(s + 1, text.data(), text.size());
    }
    CFRelease(font);
    c.ret(uint32_t(result));
}
// void TETextBox(const void *text, long length, const Rect *box, short just): the text wrapped at words into the
// box, left (0), centred (1) or right (-1), each line's baseline one line height down, clipped to the box.
namespace {
void textBox(Call &c, const std::string &all, Rect16 box, int just, bool draw = true, int *bounds = nullptr);
}
B32_THUNK(_TETextBox) {
    GuestAddr text = c.args.ptr();
    int32_t length = c.args.i32();
    Rect16 box = readRect(c.mem, c.args.ptr());
    int just = int16_t(c.args.i32());
    if (!text || length <= 0) return;
    textBox(c, std::string(c.mem.ptr<char>(text), size_t(length)), box, just);
}
namespace b32::appkit {
void qdTextBox(Call &c, const std::string &text, int top, int left, int bottom, int right, int just, bool draw, int *bounds) {
    textBox(c, text, {top, left, bottom, right}, just, draw, bounds);
}
}  // namespace b32::appkit
namespace {
// With draw false only measured; bounds, if given, gets the lines' bounding box (top, left, bottom, right).
void textBox(Call &c, const std::string &all, Rect16 box, int just, bool draw, int *bounds) {
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    PortState saved = b32::appkit::portState(port);
    CTFontRef font = fontOf(saved);
    double ascent = CTFontGetAscent(font), lineHeight = std::ceil(ascent + CTFontGetDescent(font) + CTFontGetLeading(font));
    std::vector<std::string> lines;
    size_t at = 0;
    while (at < all.size()) {
        size_t end = all.find('\r', at);
        std::string paragraph = all.substr(at, end == std::string::npos ? std::string::npos : end - at);
        at = end == std::string::npos ? all.size() : end + 1;
        std::string line;
        size_t p = 0;
        while (p <= paragraph.size()) {
            size_t space = paragraph.find(' ', p);
            std::string word = paragraph.substr(p, space == std::string::npos ? std::string::npos : space - p);
            std::string candidate = line.empty() ? word : line + " " + word;
            if (!line.empty() && textWidth(macRoman(candidate.data(), candidate.size()), font) > box.right - box.left) {
                lines.push_back(line);
                line = word;
            } else {
                line = candidate;
            }
            if (space == std::string::npos) break;
            p = space + 1;
        }
        lines.push_back(line);
    }
    if (bounds) {
        double left = box.right, right = box.left;
        for (const std::string &line : lines) {
            double w = textWidth(macRoman(line.data(), line.size()), font);
            double x = just == 1 ? box.left + (box.right - box.left - w) / 2 : just == -1 ? box.right - w : box.left;
            left = std::min(left, x), right = std::max(right, x + w);
        }
        bounds[0] = box.top, bounds[1] = int(std::floor(left)), bounds[2] = box.top + int(lines.size() * lineHeight);
        bounds[3] = int(std::ceil(right));
    }
    if (!draw) {
        CFRelease(font);
        return;
    }
    std::vector<uint8_t> oldClip = saved.clip;
    {  // the box clips, inside any clip the port has (its rect is used: the region's bounds)
        std::vector<uint8_t> bytes(10);
        const int fields[5] = {10, box.top, box.left, box.bottom, box.right};
        for (int i = 0; i < 5; i++) {
            uint16_t v = uint16_t(fields[i]);
            bytes[size_t(i) * 2] = kGuestBigEndian ? uint8_t(v >> 8) : uint8_t(v);
            bytes[size_t(i) * 2 + 1] = kGuestBigEndian ? uint8_t(v) : uint8_t(v >> 8);
        }
        b32::appkit::editPortState(port, [&](PortState &p) { p.clip = bytes; });
    }
    for (size_t i = 0; i < lines.size(); i++) {
        double w = textWidth(macRoman(lines[i].data(), lines[i].size()), font);
        int x = just == 1 ? int(box.left + (box.right - box.left - w) / 2) : just == -1 ? int(box.right - w) : box.left;
        int y = int(box.top + ascent + i * lineHeight);
        b32::appkit::editPortState(port, [&](PortState &p) { p.penH = int16_t(x), p.penV = int16_t(y); });
        drawTextAtPen(c, macRoman(lines[i].data(), lines[i].size()));
    }
    b32::appkit::editPortState(port, [&](PortState &p) {
        p.clip = oldClip;
        p.penH = saved.penH, p.penV = saved.penV;
    });
    CFRelease(font);
}
}  // namespace

// For classicui.mm: a dialog's picture item drawn.
void b32_drawPicture(Call &c, GuestAddr pic, GuestAddr rect) {
    if (rect) drawPicture(c, pic, readRect(c.mem, rect));
}
// StyledLineBreakCode StyledLineBreak(Ptr text, long textLen, long textStart, long textEnd, long flags, Fixed *width,
// long *offset): where a line breaks in this style run (textStart to textEnd) given the width left (Fixed), in the
// current port's font. The whole run fits: the width it takes is taken off and smBreakOverflow (2) given, offset the
// run's end. Otherwise offset is the last word boundary that fits, smBreakWord (0); on a line's first run (offset
// nonzero on entry) with no word fitting, as many characters as fit, smBreakChar (1).
B32_THUNK(_StyledLineBreak) {
    GuestAddr text = c.args.ptr();
    c.args.i32();
    int32_t start = c.args.i32(), end = c.args.i32();
    c.args.i32();
    GuestAddr widthPtr = c.args.ptr(), offsetPtr = c.args.ptr();
    if (!text || !widthPtr || !offsetPtr || end < start) return c.ret(2);
    double width = int32_t(c.mem.read<uint32_t>(widthPtr)) / 65536.0;
    bool firstRun = c.mem.read<int32_t>(offsetPtr) != 0;
    std::string run(c.mem.ptr<char>(text + uint32_t(start)), size_t(end - start));
    CTFontRef font = fontOf(b32::appkit::portState(b32::appkit::currentQuickDrawPort()));
    auto measure = [&](size_t n) { return textWidth(macRoman(run.data(), n), font); };
    double whole = measure(run.size());
    if (whole <= width) {
        CFRelease(font);
        c.mem.write<uint32_t>(widthPtr, uint32_t(int32_t(std::lround((width - whole) * 65536))));
        c.mem.write<int32_t>(offsetPtr, end);
        return c.ret(2);
    }
    size_t best = 0;
    for (size_t i = 0; i < run.size(); i++)  // after each space or return, the longest that fits
        if ((run[i] == ' ' || run[i] == '\r') && measure(i + 1) <= width) best = i + 1;
    int code = 0;
    if (best == 0) {
        if (firstRun) {
            size_t n = 0;
            while (n < run.size() && measure(n + 1) <= width) n++;
            best = std::max<size_t>(n, 1);
            code = 1;
        }
    }
    CFRelease(font);
    c.mem.write<int32_t>(offsetPtr, start + int32_t(best));
    c.ret(uint32_t(code));
}
// long VisibleLength(Ptr text, long length): the length without the white space at its end.
B32_THUNK(_VisibleLength) {
    GuestAddr text = c.args.ptr();
    int32_t length = c.args.i32();
    while (length > 0 && text) {
        uint8_t ch = c.mem.read<uint8_t>(text + uint32_t(length - 1));
        if (ch != ' ' && ch != '\r' && ch != '\t' && ch != '\n') break;
        length--;
    }
    c.ret(uint32_t(std::max(length, 0)));
}
// void DrawPicture(PicHandle, const Rect *dstRect)
// Rect *QDGetPictureBounds(PicHandle, Rect *out): the picture's picFrame, the Rect after its 2-byte size, in the
// program's order: a picture's header is big-endian on Intel too, and this call is what swaps it (Universal Binary
// Programming Guidelines, "QuickDraw Routines"). Given as it was stored, a 60-pixel picture was 15360 wide, and
// REALbasic's GWorld for it was 15360 square (City of Rauma, Heat Stroke, Zoltan!).
B32_THUNK(_QDGetPictureBounds) {
    GuestAddr handle = c.args.ptr(), out = c.args.ptr();
    GuestAddr pic = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (out)
        for (uint32_t i = 0; i < 8; i += 2)
            c.mem.write<int16_t>(out + i, pic ? int16_t(c.mem.read<uint8_t>(pic + 2 + i) << 8 | c.mem.read<uint8_t>(pic + 3 + i)) : 0);
    c.ret(out);
}
B32_THUNK(_DrawPicture) {
    GuestAddr pic = c.args.ptr();
    GuestAddr dst = c.args.ptr();
    if (dst) drawPicture(c, pic, readRect(c.mem, dst));
    // B32_DUMP_PICTURES=<folder>: the 32-bit map each picture was drawn into, after it, as pict-<n>.png there.
    static const char *dumpTo = getenv("B32_DUMP_PICTURES");
    if (dumpTo && dst) {
        static int count = 0;
        Surface s;
        if (surfaceForPort(c.rt, b32::appkit::currentQuickDrawPort(), s) && s.depth == 32 && s.base && !s.window) {
            int w = s.right - s.left, h = s.bottom - s.top;
            std::vector<uint8_t> px(size_t(w) * h * 4);
            for (int y = 0; y < h; y++) std::memcpy(px.data() + size_t(y) * w * 4, c.mem.base() + s.base + uint32_t(y) * s.rowBytes, size_t(w) * 4);
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            CGContextRef bc = CGBitmapContextCreate(px.data(), w, h, 8, size_t(w) * 4, space,
                                                    kCGImageAlphaNoneSkipFirst | (s.bgra ? kCGBitmapByteOrder32Little : kCGBitmapByteOrder32Big));
            CGImageRef img = bc ? CGBitmapContextCreateImage(bc) : nullptr;
            NSString *path = [NSString stringWithFormat:@"%s/pict-%03d.png", dumpTo, count++];
            if (img) {
                CGImageDestinationRef out = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, nullptr);
                if (out) CGImageDestinationAddImage(out, img, nullptr), CGImageDestinationFinalize(out), CFRelease(out);
                CGImageRelease(img);
            }
            if (bc) CGContextRelease(bc);
            CGColorSpaceRelease(space);
            log("DrawPicture: %s (%dx%d)", path.UTF8String, w, h);
        }
    }
    // With B32_TRACE_COPYBITS: the picture's frame, size and first opcodes, the destination, and the port.
    static const bool trace = getenv("B32_TRACE_COPYBITS") != nullptr;
    if (trace && dst) {
        GuestAddr p = pic ? c.mem.read<uint32_t>(pic) : 0;
        Rect16 d = readRect(c.mem, dst);
        GuestAddr port = b32::appkit::currentQuickDrawPort();
        Surface s;
        bool ok = surfaceForPort(c.rt, port, s);
        log("DrawPicture from 0x%08x: handle 0x%08x (%u bytes, frame %d,%d,%d,%d, bytes 10-17 %02x%02x %02x%02x %02x%02x %02x%02x) -> [%d,%d,%d,%d] port 0x%08x%s base 0x%08x (%d,%d,%d,%d) %d-bit",
            c.cpu.returnAddress(), pic, p ? c.heap.sizeOf(p) : 0, p ? c.mem.read<int16_t>(p + 2) : 0, p ? c.mem.read<int16_t>(p + 4) : 0,
            p ? c.mem.read<int16_t>(p + 6) : 0, p ? c.mem.read<int16_t>(p + 8) : 0,
            p ? c.mem.read<uint8_t>(p + 10) : 0, p ? c.mem.read<uint8_t>(p + 11) : 0, p ? c.mem.read<uint8_t>(p + 12) : 0, p ? c.mem.read<uint8_t>(p + 13) : 0,
            p ? c.mem.read<uint8_t>(p + 14) : 0, p ? c.mem.read<uint8_t>(p + 15) : 0, p ? c.mem.read<uint8_t>(p + 16) : 0, p ? c.mem.read<uint8_t>(p + 17) : 0,
            d.top, d.left, d.bottom, d.right, port, ok && s.window ? " (a window)" : "", ok ? s.base : 0, ok ? s.top : 0, ok ? s.left : 0,
            ok ? s.bottom : 0, ok ? s.right : 0, ok ? s.depth : 0);
    }
}

// --- copying -----------------------------------------------------------------------------------------

namespace {
// Copies src's srcRect onto dst's dstRect (each in its own map's coordinates), scaled, through the mode: srcCopy;
// transparent (the destination port's back colour left out); srcOr, srcBic and srcXor as for a one-bit source
// (where it is black: fore, back, inverted); a mask region (dst coordinates) and a mask map (mask coordinates,
// where it is set) when given.
void copyBits(Call &c, Surface &src, Surface &dst, Rect16 s, Rect16 d, int mode, const Region *maskRgn, Surface *mask, Rect16 m) {
    int sw = s.right - s.left, sh = s.bottom - s.top, dw = d.right - d.left, dh = d.bottom - d.top;
    if (sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0 || !src.base || !dst.base) return;
    PortState st = b32::appkit::portState(b32::appkit::currentQuickDrawPort());
    uint32_t backRgb = rgbOf(st.back), foreValue = valueOf(dst, rgbOf(st.fore)), backValue = valueOf(dst, backRgb);
    // graphicsModeStraightAlpha (256) and graphicsModeStraightAlphaBlend (272), from QuickTime (ImageCompression.h): the
    // source's alpha blends it with what is there. A picture that Bridge32 drew into the source is over its matte color.
    const bool blend = (mode == 256 || mode == 272) && src.depth == 32 && dst.depth >= 16;
    uint32_t matte = 0;
    const bool matted = blend && matteOf(src.base, matte);
    mode = blend ? 256 : mode & 0x7F;
    bool same = sw == dw && sh == dh, direct = (mode == kSrcCopy || mode == 64 /*ditherCopy*/) && !maskRgn && !mask && !(dst.hasClip && !dst.clip.rect) &&
                                                src.depth == dst.depth && src.depth >= 8 && (src.depth != 32 || (src.bgra == dst.bgra && src.swapped == dst.swapped)) &&
                                                (src.depth != 8 || src.palette == dst.palette ||
                                                 (src.palette && dst.palette && !std::memcmp(src.palette->rgb, dst.palette->rgb, sizeof src.palette->rgb)));
    std::vector<uint32_t> map;  // a source index to the destination's value, for an indexed source
    if (src.depth <= 8 && src.depth > 1 && !direct) {
        map.resize(size_t(1) << src.depth);
        for (size_t i = 0; i < map.size(); i++) map[i] = valueOf(dst, rgbOfValue(src, uint32_t(i)));
    }
    static const Region none;  // not `maskRgn ? *maskRgn : Region{}`, a temporary copy the walker would outlive
    RegionWalker walk(maskRgn ? *maskRgn : none);
    // The destination port's clip region when it is more than its box (clipToPort): its spans, in the map's coordinates,
    // narrow the mask region's, or stand for it.
    bool clipped = dst.hasClip && !dst.clip.rect;
    RegionWalker clipWalk(clipped ? dst.clip : none);
    const Region *maskRgnGiven = maskRgn;
    if (clipped && !maskRgn) maskRgn = &none;  // so the paths below that honour a mask honour the clip
    // One pixel through the transfer mode.
    auto drawPixel = [&](int x, int y, int sx, int sy) {
            uint32_t sv = getRaw(src, sx, sy);
            if (src.depth == 1) {
                bool on = sv != 0;
                switch (mode) {
                case kSrcCopy: putRaw(dst, x, y, on ? foreValue : backValue); break;
                case kNotSrcCopy: putRaw(dst, x, y, on ? backValue : foreValue); break;
                case kSrcOr: case kTransparent: if (on) putRaw(dst, x, y, foreValue); break;
                case kNotSrcOr: if (!on) putRaw(dst, x, y, foreValue); break;
                case kSrcBic: if (on) putRaw(dst, x, y, backValue); break;
                case kNotSrcBic: if (!on) putRaw(dst, x, y, backValue); break;
                case kSrcXor: if (on) putRaw(dst, x, y, inverted(dst, getRaw(dst, x, y))); break;
                case kNotSrcXor: if (!on) putRaw(dst, x, y, inverted(dst, getRaw(dst, x, y))); break;
                default: putRaw(dst, x, y, on ? foreValue : backValue); break;
                }
                return;
            }
            uint32_t value = map.empty() ? (src.depth == dst.depth && direct ? sv : valueOf(dst, rgbOfValue(src, sv))) : map[sv];
            switch (mode) {
            case 256: {
                const uint8_t *q = rowAt(src, sy) + uint32_t(sx - src.left) * 4;
                const int a = src.bgra ? q[3] : q[0];
                if (a == 0) return;
                if (a < 255) {
                    const uint32_t under = rgbOfValue(dst, getRaw(dst, x, y));
                    uint32_t mixed = 0;
                    for (int shift = 16; shift >= 0; shift -= 8) {
                        const int over = int(sv >> shift & 0xFF), below = int(under >> shift & 0xFF), back = int(matte >> shift & 0xFF);
                        const int v = matted ? over + (below - back) * (255 - a) / 255 : (over * a + below * (255 - a)) / 255;
                        mixed |= uint32_t(std::clamp(v, 0, 255)) << shift;
                    }
                    value = valueOf(dst, mixed);
                }
                putRaw(dst, x, y, value);
                break;
            }
            case kTransparent:
                if (rgbOfValue(src, sv) == backRgb) return;
                putRaw(dst, x, y, value);
                break;
            case kSrcOr:  // a colour source: what isn't white
                if (rgbOfValue(src, sv) == 0xFFFFFF) return;
                putRaw(dst, x, y, value);
                break;
            case kSrcXor: putRaw(dst, x, y, getRaw(dst, x, y) ^ value); break;
            case kSrcBic:
                if (rgbOfValue(src, sv) != 0xFFFFFF) putRaw(dst, x, y, backValue);
                break;
            case kNotSrcCopy: putRaw(dst, x, y, inverted(dst, value)); break;
            default: putRaw(dst, x, y, value); break;
            }
    };
    for (int y = d.top; y < d.bottom; y++) {
        if (y < dst.clipTop || y >= dst.clipBottom) continue;
        int sy = s.top + (same ? y - d.top : (y - d.top) * sh / dh);
        if (sy < src.top || sy >= src.bottom) continue;
        int x0 = std::max<int>(d.left, dst.clipLeft), x1 = std::min<int>(d.right, dst.clipRight);
        if (x0 >= x1) continue;
        std::vector<int> spans;
        if (maskRgnGiven) {
            if (maskRgnGiven->rect) spans = (y >= maskRgnGiven->top && y < maskRgnGiven->bottom) ? std::vector<int>{maskRgnGiven->left, maskRgnGiven->right} : std::vector<int>{};
            else spans = walk.at(y);
            if (spans.empty()) continue;
        }
        if (clipped) {
            std::vector<int> clip;
            const std::vector<int> &xs = clipWalk.at(y - dst.dy);
            for (size_t i = 0; i + 1 < xs.size(); i += 2) clip.push_back(xs[i] + dst.dx), clip.push_back(xs[i + 1] + dst.dx);
            if (maskRgnGiven) {  // the two sets of spans intersected
                std::vector<int> both;
                for (size_t i = 0; i + 1 < spans.size(); i += 2)
                    for (size_t j = 0; j + 1 < clip.size(); j += 2) {
                        int a = std::max(spans[i], clip[j]), b = std::min(spans[i + 1], clip[j + 1]);
                        if (a < b) both.push_back(a), both.push_back(b);
                    }
                spans.swap(both);
            } else {
                spans.swap(clip);
            }
            if (spans.empty()) continue;
        }
        bool coveredRow = false;
        for (const auto &r : dst.covered)
            if (y >= r[0] && y < r[2] && r[1] < x1 && r[3] > x0) coveredRow = true;
        if (direct && same && spans.empty() && !coveredRow) {
            int sx0 = s.left + (x0 - d.left), lo = std::max(sx0, src.left), shift = lo - sx0;
            int n = std::min(x1 - x0 - shift, src.right - lo);
            if (n <= 0) continue;
            uint32_t bpp = uint32_t(src.depth) / 8;
            std::memmove(rowAt(dst, y) + uint32_t(x0 + shift - dst.left) * bpp, rowAt(src, sy) + uint32_t(lo - src.left) * bpp, size_t(n) * bpp);
            continue;
        }
        // The common case a row at a time through the rows' own pointers: same size, no masks, nothing in front,
        // a copy or transparent copy between 8- and 32-bit maps.
        if (same && !maskRgn && !mask && !coveredRow && (mode == kSrcCopy || mode == kTransparent || mode == 64) &&
            (src.depth == 8 || src.depth == 32) && (dst.depth == 8 || dst.depth == 32)) {
            int sx0 = s.left + (x0 - d.left), lo = std::max(sx0, src.left), shift = lo - sx0;
            int n = std::min(x1 - x0 - shift, src.right - lo);
            if (n <= 0) continue;
            const uint8_t *sp = rowAt(src, sy) + uint32_t(lo - src.left) * uint32_t(src.depth / 8);
            uint8_t *dp = rowAt(dst, y) + uint32_t(x0 + shift - dst.left) * uint32_t(dst.depth / 8);
            bool transparent = mode == kTransparent;
            for (int i = 0; i < n; i++) {
                uint32_t rgb, value;
                if (src.depth == 8) {
                    uint8_t index = sp[i];
                    rgb = src.palette && index < src.palette->count ? src.palette->rgb[index] : 0;
                    if (transparent && rgb == backRgb) continue;
                    value = dst.depth == 8 ? (map.empty() ? index : map[index]) : rgb;
                } else {
                    const uint8_t *q = sp + i * 4;
                    rgb = src.rgbFrom(q);
                    if (transparent && rgb == backRgb) continue;
                    value = dst.depth == 8 ? valueOf(dst, rgb) : rgb;
                }
                if (dst.depth == 8) {
                    dp[i] = uint8_t(value);
                } else {
                    uint8_t *q = dp + i * 4;
                    dst.rgbTo(q, value, 0xFF);
                }
            }
            continue;
        }
        for (int x = x0; x < x1; x++) {
            if (coveredRow) {
                bool under = false;
                for (const auto &r : dst.covered)
                    if (y >= r[0] && y < r[2] && x >= r[1] && x < r[3]) under = true;
                if (under) continue;
            }
            if (maskRgn) {
                bool in = false;
                for (size_t k = 0; k + 1 < spans.size(); k += 2)
                    if (x >= spans[k] && x < spans[k + 1]) in = true;
                if (!in) continue;
            }
            int sx = s.left + (same ? x - d.left : (x - d.left) * sw / dw);
            if (sx < src.left || sx >= src.right) continue;
            if (mask) {
                int mx = m.left + (x - d.left) * (m.right - m.left) / dw, my = m.top + (y - d.top) * (m.bottom - m.top) / dh;
                if (mx < mask->left || mx >= mask->right || my < mask->top || my >= mask->bottom) continue;
                uint32_t mv = getRaw(*mask, mx, my);
                const uint32_t share = mask->depth == 1 ? (mv ? 0 : 0xFFFFFF) : rgbOfValue(*mask, mv);
                if (share == 0xFFFFFF) continue;
                // A mask deeper than a bit gives each component's share of the destination, (1 - mask) x source + mask x
                // destination (QuickDraw Reference, CopyDeepMask). Motor Pants! has JPEG masks whose white is mostly 254,
                // and one of its clouds had a white box around it.
                if (share != 0) {
                    const uint32_t under = rgbOfValue(dst, getRaw(dst, x, y));
                    drawPixel(x, y, sx, sy);
                    const uint32_t over = rgbOfValue(dst, getRaw(dst, x, y));
                    if (over == under) continue;
                    uint32_t mixed = 0;
                    for (int shift = 16; shift >= 0; shift -= 8) {
                        const uint32_t m8 = share >> shift & 0xFF;
                        mixed |= (((over >> shift & 0xFF) * (255 - m8) + (under >> shift & 0xFF) * m8 + 127) / 255) << shift;
                    }
                    putRaw(dst, x, y, valueOf(dst, mixed));
                    continue;
                }
            }
            drawPixel(x, y, sx, sy);
        }
    }
}
// A destination map that is a port's own (the current port's PixMap, or the screen's for a window) is clipped as
// the port is.
void clipToPort(Call &c, Surface &dst, GuestAddr port) {
    Surface ps;
    if (!port || !surfaceForPort(c.rt, port, ps) || ps.base != dst.base) return;
    dst.clipTop = std::max(dst.clipTop, ps.clipTop), dst.clipLeft = std::max(dst.clipLeft, ps.clipLeft);
    dst.clipBottom = std::min(dst.clipBottom, ps.clipBottom), dst.clipRight = std::min(dst.clipRight, ps.clipRight);
    // The windows in front, from the port's pixmap coordinates to this map's (the same pixels, maybe other bounds).
    for (auto r : ps.covered) dst.covered.push_back({r[0] - ps.top + dst.top, r[1] - ps.left + dst.left, r[2] - ps.top + dst.top, r[3] - ps.left + dst.left});
    // And the clip region itself, not only its box: REALbasic clips its window's backdrop to the window less its
    // controls, and MrBriscola's table, copied after its cards, covered them.
    if (ps.hasClip && !ps.clip.rect) {
        dst.clip = ps.clip, dst.hasClip = true;
        dst.dx = ps.dx + dst.left - ps.left, dst.dy = ps.dy + dst.top - ps.top;
    }
}
void clipToPort(Call &c, Surface &dst) { clipToPort(c, dst, b32::appkit::currentQuickDrawPort()); }
}  // namespace

// void CopyBits(const BitMap *src, const BitMap *dst, const Rect *srcRect, const Rect *dstRect, short mode,
// RgnHandle maskRgn)
B32_THUNK(_CopyBits) {
    GuestAddr srcMap = c.args.ptr(), dstMap = c.args.ptr(), srcRect = c.args.ptr(), dstRect = c.args.ptr();
    int mode = int16_t(c.args.i32());
    GuestAddr maskHandle = c.args.ptr();
    if (!srcMap || !dstMap || !srcRect || !dstRect) return;
    Surface src = surfaceForBits(c.mem, srcMap), dst = surfaceForBits(c.mem, dstMap);
    clipToPort(c, dst);
    Region mask;
    if (maskHandle) mask = readRegion(c.mem, maskHandle);
    // B32_TRACE_COPYBITS=1: each copy's source and destination (base, bounds, depth), rects and mode, and whether the
    // source rect is all one colour (a world nothing was drawn in).
    static const bool trace = getenv("B32_TRACE_COPYBITS") != nullptr;
    if (trace) {
        Rect16 sr = readRect(c.mem, srcRect), dr = readRect(c.mem, dstRect);
        bool flat = true;
        uint32_t first = 0;
        for (int y = std::max(sr.top, src.top); y < std::min(sr.bottom, src.bottom) && flat; y += 3)
            for (int x = std::max(sr.left, src.left); x < std::min(sr.right, src.right); x += 3) {
                uint32_t v = getRaw(src, x, y);
                if (y == std::max(sr.top, src.top) && x == std::max(sr.left, src.left)) first = v;
                else if (v != first) { flat = false; break; }
            }
        log("CopyBits from 0x%08x: src 0x%08x (%d,%d,%d,%d) %d-bit [%d,%d,%d,%d] -> dst 0x%08x (%d,%d,%d,%d) %d-bit [%d,%d,%d,%d] mode %d%s%s; "
            "clipped to [%d,%d,%d,%d], %zu rects covered by windows in front",
            c.cpu.returnAddress(), src.base, src.top, src.left, src.bottom, src.right, src.depth, sr.top, sr.left, sr.bottom, sr.right,
            dst.base, dst.top, dst.left, dst.bottom, dst.right, dst.depth, dr.top, dr.left, dr.bottom, dr.right, mode,
            maskHandle ? " masked" : "", flat ? " (source all one colour)" : "", dst.clipTop, dst.clipLeft, dst.clipBottom,
            dst.clipRight, dst.covered.size());
    }
    copyBits(c, src, dst, readRect(c.mem, srcRect), readRect(c.mem, dstRect), mode, maskHandle ? &mask : nullptr, nullptr, {});
    b32::appkit::showAfterCopyInto(c.rt, dst.base);
}
// void StdBits(const BitMap *src, const Rect *srcRect, const Rect *dstRect, short mode, RgnHandle mask): CopyBits into the
// current port. void StdRect(GrafVerb, const Rect *): frame 0, paint 1, erase 2, invert 3 and fill 4, the last painted.
static void traceCopy(Call &c, const char *what, const Surface &src, const Surface &dst, Rect16 from, Rect16 to, int mode, GuestAddr maskHandle);
B32_THUNK(_StdBits) {
    GuestAddr srcMap = c.args.ptr(), srcRect = c.args.ptr(), dstRect = c.args.ptr();
    int mode = int16_t(c.args.i32());
    GuestAddr maskHandle = c.args.ptr();
    Surface dst;
    if (!srcMap || !srcRect || !dstRect || !surfaceForPort(c.rt, b32::appkit::currentQuickDrawPort(), dst)) return;
    Surface src = surfaceForBits(c.mem, srcMap);
    Region mask;
    if (maskHandle) mask = readRegion(c.mem, maskHandle);
    traceCopy(c, "StdBits", src, dst, readRect(c.mem, srcRect), readRect(c.mem, dstRect), mode, maskHandle);
    copyBits(c, src, dst, readRect(c.mem, srcRect), readRect(c.mem, dstRect), mode, maskHandle ? &mask : nullptr, nullptr, {});
    b32::appkit::showAfterCopyInto(c.rt, dst.base);
}
// void ScrollRect(const Rect *, short dh, short dv, RgnHandle update): the pixels moved within the rectangle, and what they left erased, which is the region.
B32_THUNK(_ScrollRect) {
    GuestAddr rect = c.args.ptr();
    const int dh = int16_t(c.args.i32()), dv = int16_t(c.args.i32());
    const GuestAddr update = c.args.ptr();
    auto call = [&](const char *name, std::initializer_list<uint32_t> args) { c.cpu.call(c.rt.thunks().stubFor(name), args); };
    if (update) call("_SetEmptyRgn", {update});
    Surface s;
    if (!rect || (!dh && !dv) || !surfaceForPort(c.rt, b32::appkit::currentQuickDrawPort(), s)) return;
    const Rect16 all = readRect(c.mem, rect);
    Rect16 from = all, to = all;
    from.left = std::max(all.left, all.left - dh), from.right = std::min(all.right, all.right - dh);
    from.top = std::max(all.top, all.top - dv), from.bottom = std::min(all.bottom, all.bottom - dv);
    to.left = from.left + dh, to.right = from.right + dh, to.top = from.top + dv, to.bottom = from.bottom + dv;
    const bool moved = from.left < from.right && from.top < from.bottom;
    if (moved) copyBits(c, s, s, from, to, kSrcCopy, nullptr, nullptr, {});
    std::vector<Rect16> left;
    if (!moved) left.push_back(all);
    else {
        Rect16 r = all;
        if (dv > 0) r.bottom = to.top; else r.top = to.bottom;
        if (dv) left.push_back(r);
        r = all;
        if (dh > 0) r.right = to.left; else r.left = to.right;
        if (dh) left.push_back(r);
    }
    for (const Rect16 &r : left) {
        drawShape(c, Verb::Erase, Shape::Rect, r);
        if (!update) continue;
        const GuestAddr piece = uint32_t(c.cpu.call(c.rt.thunks().stubFor("_NewRgn"), {}));
        call("_SetRectRgn", {piece, uint32_t(r.left), uint32_t(r.top), uint32_t(r.right), uint32_t(r.bottom)});
        call("_UnionRgn", {update, piece, update});
        call("_DisposeRgn", {piece});
    }
    b32::appkit::showAfterCopyInto(c.rt, s.base);
}
B32_THUNK(_StdRect) {
    int verb = int8_t(c.args.i32());
    static const Verb kVerbs[] = {Verb::Frame, Verb::Paint, Verb::Erase, Verb::Invert, Verb::Paint};
    if (GuestAddr rect = c.args.ptr(); rect && verb >= 0 && verb < 5) drawShape(c, kVerbs[verb], Shape::Rect, readRect(c.mem, rect));
}
// void CalcMask(const void *src, void *dst, short srcRow, short dstRow, short height, short words): a one-bit picture's
// mask: every bit but the white ones that can be reached from the edges.
B32_THUNK(_CalcMask) {
    GuestAddr src = c.args.ptr(), dst = c.args.ptr();
    int srcRow = int16_t(c.args.i32()), dstRow = int16_t(c.args.i32()), height = int16_t(c.args.i32()), width = int16_t(c.args.i32()) * 16;
    if (!src || !dst || height <= 0 || width <= 0) return;
    std::vector<uint8_t> outside(size_t(width) * size_t(height));
    std::vector<std::pair<int, int>> todo;
    auto reach = [&](int x, int y) {
        if (x < 0 || y < 0 || x >= width || y >= height) return;
        uint8_t &seen = outside[size_t(y) * size_t(width) + size_t(x)];
        if (seen || (c.mem.read<uint8_t>(src + uint32_t(y * srcRow + x / 8)) >> (7 - x % 8) & 1)) return;
        seen = 1;
        todo.push_back({x, y});
    };
    for (int x = 0; x < width; x++) reach(x, 0), reach(x, height - 1);
    for (int y = 0; y < height; y++) reach(0, y), reach(width - 1, y);
    while (!todo.empty()) {
        auto [x, y] = todo.back();
        todo.pop_back();
        reach(x - 1, y), reach(x + 1, y), reach(x, y - 1), reach(x, y + 1);
    }
    for (int y = 0; y < height; y++)
        for (int b = 0; b < width / 8; b++) {
            uint8_t bits = 0;
            for (int i = 0; i < 8; i++) bits = uint8_t(bits << 1 | !outside[size_t(y) * size_t(width) + size_t(b * 8 + i)]);
            c.mem.write<uint8_t>(dst + uint32_t(y * dstRow + b), bits);
        }
}
// void CopyMask(const BitMap *src, const BitMap *mask, const BitMap *dst, const Rect *srcRect, const Rect *maskRect,
// const Rect *dstRect), CopyDeepMask(..., short mode, RgnHandle maskRgn)
B32_THUNK(_CopyMask) {
    GuestAddr srcMap = c.args.ptr(), maskMap = c.args.ptr(), dstMap = c.args.ptr();
    GuestAddr srcRect = c.args.ptr(), maskRect = c.args.ptr(), dstRect = c.args.ptr();
    if (!srcMap || !dstMap || !srcRect || !dstRect) return;
    Surface src = surfaceForBits(c.mem, srcMap), dst = surfaceForBits(c.mem, dstMap), mask;
    if (maskMap) mask = surfaceForBits(c.mem, maskMap);
    clipToPort(c, dst);
    copyBits(c, src, dst, readRect(c.mem, srcRect), readRect(c.mem, dstRect), kSrcCopy, nullptr, maskMap ? &mask : nullptr,
             maskRect ? readRect(c.mem, maskRect) : readRect(c.mem, srcRect));
    b32::appkit::showAfterCopyInto(c.rt, dst.base);
}
// --- QuickTime's decompression sequences over uncompressed pixels -----------------------------------------------
// MakeImageDescriptionForPixMap describes a PixMap's pixels ('raw '); a sequence begun on such a description copies
// the pixels of each frame (a base address with the PixMap's layout) into a port through a matrix's scale and offset:
// CopyBits by another name. MBS's QuickTime plugin copies one GWorld into another so (Walking Stick's pictures).
// Other codecs and rotating matrices are refused (codecErr). ImageDescription (ImageCompression.h): idSize 0,
// cType 4, width 32, height 34, hRes 36, vRes 40, dataSize 44, frameCount 48, name 50 (Str31), depth 82, clutID 84;
// 86 bytes. MatrixRecord: Fixed matrix[3][3], scale at [0][0] and [1][1], offset at [2][0] and [2][1].
namespace {
struct DecompressSequence {
    GuestAddr layout = 0;  // a copy of the described PixMap, its baseAddr set to each frame's data
    GuestAddr port = 0;
    Rect16 source{};       // in the image's coordinates (0, 0 at its top left)
    double scaleX = 1, scaleY = 1, offsetX = 0, offsetY = 0;
    int mode = 0;
    Region mask;
    bool masked = false;
};
std::mutex sequencesLock;
std::unordered_map<GuestAddr, GuestAddr> describedPixMaps;  // ImageDescriptionHandle -> the PixMap copy
std::unordered_map<uint32_t, DecompressSequence> sequences;
uint32_t nextSequence = 1;
constexpr int32_t kParamErr = -50;
double fixedValue(GuestMemory &mem, GuestAddr at) { return mem.read<int32_t>(at) / 65536.0; }
}  // namespace

// OSErr MakeImageDescriptionForPixMap(PixMapHandle, ImageDescriptionHandle *)
B32_THUNK(_MakeImageDescriptionForPixMap) {
    GuestAddr pmHandle = c.args.ptr(), out = c.args.ptr();
    GuestAddr pm = pmHandle ? c.mem.read<uint32_t>(pmHandle) : 0;
    if (!pm || !out) return c.ret(uint32_t(kParamErr));
    GuestAddr layout = c.heap.calloc(1, 50);
    std::memcpy(c.mem.ptr<uint8_t>(layout), c.mem.ptr<uint8_t>(pm), 50);
    int16_t top = c.mem.read<int16_t>(pm + 6), left = c.mem.read<int16_t>(pm + 8);
    int16_t bottom = c.mem.read<int16_t>(pm + 10), right = c.mem.read<int16_t>(pm + 12);
    uint16_t rowBytes = c.mem.read<uint16_t>(pm + 4);
    int16_t depth = (rowBytes & 0x8000) ? c.mem.read<int16_t>(pm + 32) : 1;
    GuestAddr handle = c.heap.alloc(4), desc = c.heap.calloc(1, 86);
    c.mem.write<uint32_t>(handle, desc);
    c.mem.write<int32_t>(desc, 86);
    c.mem.write<uint32_t>(desc + 4, 'raw ');
    c.mem.write<int16_t>(desc + 32, int16_t(right - left));
    c.mem.write<int16_t>(desc + 34, int16_t(bottom - top));
    c.mem.write<int32_t>(desc + 36, 72 << 16);
    c.mem.write<int32_t>(desc + 40, 72 << 16);
    c.mem.write<int32_t>(desc + 44, int32_t(uint32_t(rowBytes & 0x3FFF) * uint32_t(bottom - top)));
    c.mem.write<int16_t>(desc + 48, 1);
    c.mem.write<int16_t>(desc + 82, depth);
    c.mem.write<int16_t>(desc + 84, -1);
    {
        std::lock_guard guard(sequencesLock);
        // The handle's address may have been another description's, disposed since.
        if (auto old = describedPixMaps.find(handle); old != describedPixMaps.end()) {
            bool used = false;
            for (auto &[id, sequence] : sequences) used = used || sequence.layout == old->second;
            if (!used) c.heap.free(old->second);
        }
        describedPixMaps[handle] = layout;
    }
    c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
// B32_TRACE_COPYBITS=1: what StdBits and DecompressImage copy.
static void traceCopy(Call &c, const char *what, const Surface &src, const Surface &dst, Rect16 from, Rect16 to, int mode, GuestAddr maskHandle) {
    static const bool trace = getenv("B32_TRACE_COPYBITS") != nullptr;
    if (!trace) return;
    Rect16 m{};
    if (GuestAddr p = maskHandle ? c.mem.read<uint32_t>(maskHandle) : 0) m = readRect(c.mem, p + 2);
    log("%s from 0x%08x: src 0x%08x (%d,%d,%d,%d) %d-bit [%d,%d,%d,%d] -> dst 0x%08x (%d,%d,%d,%d) %d-bit [%d,%d,%d,%d] mode %d, mask %d,%d,%d,%d; "
        "clipped to [%d,%d,%d,%d], %zu rects covered by windows in front",
        what, c.cpu.returnAddress(), src.base, src.top, src.left, src.bottom, src.right, src.depth, from.top, from.left, from.bottom,
        from.right, dst.base, dst.top, dst.left, dst.bottom, dst.right, dst.depth, to.top, to.left, to.bottom, to.right, mode, m.top,
        m.left, m.bottom, m.right, dst.clipTop, dst.clipLeft, dst.clipBottom, dst.clipRight, dst.covered.size());
}
// DecompressImage of a described PixMap's pixels: CopyBits into the destination, the source rect counted from the image's
// top left. False for any other description (quickdraw.mm decodes it).
bool b32::appkit::copyDescribedPixMap(Call &c, GuestAddr data, GuestAddr descHandle, GuestAddr pixMap, GuestAddr srcRect,
                                      GuestAddr dstRect, int mode, GuestAddr maskHandle) {
    GuestAddr desc = descHandle ? c.mem.read<uint32_t>(descHandle) : 0, layout = 0;
    if (!data || !pixMap || !desc || c.mem.read<uint32_t>(desc + 4) != 'raw ') return false;
    {
        std::lock_guard guard(sequencesLock);
        auto it = describedPixMaps.find(descHandle);
        if (it == describedPixMaps.end()) return false;
        layout = it->second;
    }
    c.mem.write<uint32_t>(layout, data);
    Surface src = surfaceForBits(c.mem, layout), dst = surfaceForBits(c.mem, pixMap);
    clipToPort(c, dst);
    Rect16 from = srcRect ? readRect(c.mem, srcRect) : Rect16{0, 0, src.bottom - src.top, src.right - src.left};
    from = {from.top + src.top, from.left + src.left, from.bottom + src.top, from.right + src.left};
    Rect16 to = dstRect ? readRect(c.mem, dstRect) : Rect16{dst.top, dst.left, dst.bottom, dst.right};
    Region mask;
    if (maskHandle) mask = readRegion(c.mem, maskHandle);
    traceCopy(c, "DecompressImage", src, dst, from, to, mode, maskHandle);
    copyBits(c, src, dst, from, to, mode, maskHandle ? &mask : nullptr, nullptr, {});
    showAfterCopyInto(c.rt, dst.base);
    return true;
}
// void RectMatrix(MatrixRecord *, const Rect *srcRect, const Rect *dstRect): the scale and offset that take one rect
// onto the other.
B32_THUNK(_RectMatrix) {
    GuestAddr matrix = c.args.ptr(), from = c.args.ptr(), to = c.args.ptr();
    if (!matrix || !from || !to) return;
    Rect16 s = readRect(c.mem, from), d = readRect(c.mem, to);
    double sx = s.right > s.left ? double(d.right - d.left) / (s.right - s.left) : 1;
    double sy = s.bottom > s.top ? double(d.bottom - d.top) / (s.bottom - s.top) : 1;
    int32_t values[9] = {int32_t(lround(sx * 65536)), 0, 0, 0, int32_t(lround(sy * 65536)), 0,
                         int32_t(lround((d.left - s.left * sx) * 65536)), int32_t(lround((d.top - s.top * sy) * 65536)),
                         0x40000000};  // the last column is Fract (2.30): 0, 0, 1
    for (int i = 0; i < 9; i++) c.mem.write<int32_t>(matrix + uint32_t(i) * 4, values[i]);
}
// MatrixRecord: Fixed matrix[3][3] (ImageCompression.h), a point taken as the row [x y 1] times it; the last column is
// Fract (2.30). void SetIdentityMatrix(MatrixRecord *).
B32_THUNK(_SetIdentityMatrix) {
    GuestAddr matrix = c.args.ptr();
    if (!matrix) return;
    const int32_t values[9] = {0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000};
    for (int i = 0; i < 9; i++) c.mem.write<int32_t>(matrix + uint32_t(i) * 4, values[i]);
}
// void ConcatMatrix(const MatrixRecord *a, MatrixRecord *b): b times a into b. Boolean EqualMatrix(m1, m2), short GetMatrixType(const MatrixRecord *) (ImageCompression.h: 0
// identity, 1 moves, 2 scales, 3 both, 4 and 5 a general 2 x 2 without and with moving, 6 perspective), Boolean InverseMatrix(const MatrixRecord *, MatrixRecord *), void
// RotateMatrix(MatrixRecord *, Fixed degrees, Fixed aboutX, Fixed aboutY), OSErr TransformFixedPoints(const MatrixRecord *, FixedPoint *, long count).
namespace {
struct Matrix {
    double m[9];
    static double unit(int i) { return i % 3 == 2 ? 1073741824.0 : 65536.0; }
    static Matrix read(GuestMemory &mem, GuestAddr at) {
        Matrix r;
        for (int i = 0; i < 9; i++) r.m[i] = mem.read<int32_t>(at + uint32_t(i) * 4) / unit(i);
        return r;
    }
    void write(GuestMemory &mem, GuestAddr at) const {
        for (int i = 0; i < 9; i++) mem.write<int32_t>(at + uint32_t(i) * 4, int32_t(std::clamp(std::round(m[i] * unit(i)), double(INT32_MIN), double(INT32_MAX))));
    }
    Matrix times(const Matrix &o) const {
        Matrix r;
        for (int i = 0; i < 3; i++)
            for (int j = 0; j < 3; j++) r.m[i * 3 + j] = m[i * 3] * o.m[j] + m[i * 3 + 1] * o.m[3 + j] + m[i * 3 + 2] * o.m[6 + j];
        return r;
    }
};
}  // namespace
B32_THUNK(_ConcatMatrix) {
    const GuestAddr a = c.args.ptr(), b = c.args.ptr();
    if (a && b) Matrix::read(c.mem, b).times(Matrix::read(c.mem, a)).write(c.mem, b);
}
B32_THUNK(_EqualMatrix) {
    const GuestAddr a = c.args.ptr(), b = c.args.ptr();
    bool same = a && b;
    for (uint32_t i = 0; same && i < 9; i++) same = c.mem.read<uint32_t>(a + i * 4) == c.mem.read<uint32_t>(b + i * 4);
    c.ret(same ? 1 : 0);
}
B32_THUNK(_GetMatrixType) {
    const GuestAddr at = c.args.ptr();
    if (!at) return c.ret(0);
    const Matrix m = Matrix::read(c.mem, at);
    const bool moves = m.m[6] || m.m[7], scales = m.m[0] != 1 || m.m[4] != 1, turns = m.m[1] || m.m[3];
    if (m.m[2] || m.m[5] || m.m[8] != 1) return c.ret(6);
    c.ret(turns ? (moves ? 5 : 4) : (scales ? 2 : 0) + (moves ? 1 : 0));
}
B32_THUNK(_InverseMatrix) {
    const GuestAddr from = c.args.ptr(), to = c.args.ptr();
    if (!from || !to) return c.ret(0);
    const auto &a = Matrix::read(c.mem, from).m;
    const double det = a[0] * (a[4] * a[8] - a[5] * a[7]) - a[1] * (a[3] * a[8] - a[5] * a[6]) + a[2] * (a[3] * a[7] - a[4] * a[6]);
    if (std::fabs(det) < 1e-12) return c.ret(0);
    const Matrix r{{(a[4] * a[8] - a[5] * a[7]) / det, (a[2] * a[7] - a[1] * a[8]) / det, (a[1] * a[5] - a[2] * a[4]) / det,
                    (a[5] * a[6] - a[3] * a[8]) / det, (a[0] * a[8] - a[2] * a[6]) / det, (a[2] * a[3] - a[0] * a[5]) / det,
                    (a[3] * a[7] - a[4] * a[6]) / det, (a[1] * a[6] - a[0] * a[7]) / det, (a[0] * a[4] - a[1] * a[3]) / det}};
    r.write(c.mem, to);
    c.ret(1);
}
B32_THUNK(_RotateMatrix) {
    const GuestAddr at = c.args.ptr();
    const double angle = c.args.i32() / 65536.0 * M_PI / 180, x = c.args.i32() / 65536.0, y = c.args.i32() / 65536.0;
    if (!at) return;
    const double s = std::sin(angle), k = std::cos(angle);
    const Matrix turn{{k, s, 0, -s, k, 0, x - x * k + y * s, y - x * s - y * k, 1}};
    Matrix::read(c.mem, at).times(turn).write(c.mem, at);
}
B32_THUNK(_TransformFixedPoints) {
    const GuestAddr at = c.args.ptr(), points = c.args.ptr();
    const int32_t count = c.args.i32();
    if (!at || !points) return c.ret(uint32_t(-50));
    const auto &m = Matrix::read(c.mem, at).m;
    for (int32_t i = 0; i < count; i++) {  // a FixedPoint is x, y
        const GuestAddr p = points + uint32_t(i) * 8;
        const double x = c.mem.read<int32_t>(p) / 65536.0, y = c.mem.read<int32_t>(p + 4) / 65536.0, w = x * m[2] + y * m[5] + m[8];
        c.mem.write<int32_t>(p, int32_t(std::lround((x * m[0] + y * m[3] + m[6]) / (w ? w : 1) * 65536)));
        c.mem.write<int32_t>(p + 4, int32_t(std::lround((x * m[1] + y * m[4] + m[7]) / (w ? w : 1) * 65536)));
    }
    c.ret(0);
}
// void InvertColor(RGBColor *): the complement.
B32_THUNK(_InvertColor) {
    if (const GuestAddr at = c.args.ptr())
        for (uint32_t i = 0; i < 6; i += 2) c.mem.write<uint16_t>(at + i, uint16_t(~c.mem.read<uint16_t>(at + i)));
}
// void ScaleMatrix(MatrixRecord *m, Fixed scaleX, Fixed scaleY, Fixed aboutX, Fixed aboutY): "concatenates" a scaling
// about the anchor onto what is in m (QuickTime Compression and Decompression Reference): m times
// [[sx 0 0] [0 sy 0] [ax(1-sx) ay(1-sy) 1]], so the third column is unchanged.
B32_THUNK(_ScaleMatrix) {
    GuestAddr matrix = c.args.ptr();
    double sx = int32_t(c.args.u32()) / 65536.0, sy = int32_t(c.args.u32()) / 65536.0;
    double ax = int32_t(c.args.u32()) / 65536.0, ay = int32_t(c.args.u32()) / 65536.0;
    if (!matrix) return;
    for (uint32_t row = 0; row < 3; row++) {
        GuestAddr at = matrix + row * 12;
        double m0 = c.mem.read<int32_t>(at) / 65536.0, m1 = c.mem.read<int32_t>(at + 4) / 65536.0;
        double w = c.mem.read<int32_t>(at + 8) / 1073741824.0;
        c.mem.write<int32_t>(at, int32_t(lround((m0 * sx + w * ax * (1 - sx)) * 65536)));
        c.mem.write<int32_t>(at + 4, int32_t(lround((m1 * sy + w * ay * (1 - sy)) * 65536)));
    }
}
// OSErr FindCodec(CodecType, CodecComponent specCodec, CompressorComponent *, DecompressorComponent *): there are no
// codec components here (a sequence decompresses only a PixMap's own description, below), so both are 0 and the
// answer is noCodecErr (-8961, MacErrors.h). SDL 1.2's Quartz YUV overlay (SDL_QuartzYUV.m, 1.2.8 to 1.2.13) asks for
// 'y420' and on an error makes its overlay in software instead.
B32_THUNK(_FindCodec) {
    c.args.u32();
    c.args.u32();
    GuestAddr compressor = c.args.ptr(), decompressor = c.args.ptr();
    if (compressor) c.mem.write<uint32_t>(compressor, 0);
    if (decompressor) c.mem.write<uint32_t>(decompressor, 0);
    c.ret(uint32_t(-8961));
}
// OSErr DecompressSequenceBeginS(ImageSequence *, ImageDescriptionHandle, Ptr data, long dataSize, CGrafPtr port,
// GDHandle, const Rect *srcRect, MatrixRecordPtr, short mode, RgnHandle mask, CodecFlags, CodecQ accuracy,
// DecompressorComponent): the port 0 is the current one; no matrix is the identity.
B32_THUNK(_DecompressSequenceBeginS) {
    GuestAddr out = c.args.ptr(), descHandle = c.args.ptr();
    c.args.ptr();
    c.args.u32();
    GuestAddr port = c.args.ptr();
    c.args.ptr();
    GuestAddr srcRect = c.args.ptr(), matrix = c.args.ptr();
    int mode = int16_t(c.args.u32());
    GuestAddr maskHandle = c.args.ptr();
    DecompressSequence sequence;
    {
        std::lock_guard guard(sequencesLock);
        auto it = describedPixMaps.find(descHandle);
        if (it != describedPixMaps.end()) sequence.layout = it->second;
    }
    if (!sequence.layout) {
        GuestAddr desc = descHandle ? c.mem.read<uint32_t>(descHandle) : 0;
        log("DecompressSequenceBeginS: '%.4s' isn't decompressed here (only a PixMap's own description)",
            desc ? c.mem.ptr<char>(desc + 4) : "?");
        if (out) c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(-8960));  // codecErr
    }
    if (matrix && (c.mem.read<int32_t>(matrix + 4) || c.mem.read<int32_t>(matrix + 12))) {
        log("DecompressSequenceBeginS: a rotating or skewing matrix isn't drawn here");
        if (out) c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(-8960));
    }
    GuestAddr layout = sequence.layout;
    int16_t top = c.mem.read<int16_t>(layout + 6), left = c.mem.read<int16_t>(layout + 8);
    int16_t bottom = c.mem.read<int16_t>(layout + 10), right = c.mem.read<int16_t>(layout + 12);
    sequence.source = srcRect ? readRect(c.mem, srcRect) : Rect16{0, 0, bottom - top, right - left};
    if (matrix) {
        sequence.scaleX = fixedValue(c.mem, matrix), sequence.scaleY = fixedValue(c.mem, matrix + 16);
        sequence.offsetX = fixedValue(c.mem, matrix + 24), sequence.offsetY = fixedValue(c.mem, matrix + 28);
    }
    sequence.port = port ? port : b32::appkit::currentQuickDrawPort();
    sequence.mode = mode;
    if (maskHandle) sequence.mask = readRegion(c.mem, maskHandle), sequence.masked = true;
    uint32_t id;
    {
        std::lock_guard guard(sequencesLock);
        id = nextSequence++;
        sequences[id] = std::move(sequence);
    }
    if (out) c.mem.write<uint32_t>(out, id);
    c.ret(0);
}
// OSErr DecompressSequenceFrameS(ImageSequence, Ptr data, long dataSize, CodecFlags inFlags, CodecFlags *outFlags,
// ICMCompletionProcRecordPtr): the frame drawn at once (a completion procedure is not called).
B32_THUNK(_DecompressSequenceFrameS) {
    uint32_t id = c.args.u32();
    GuestAddr data = c.args.ptr();
    c.args.u32();
    c.args.u32();
    GuestAddr outFlags = c.args.ptr();
    DecompressSequence sequence;
    {
        std::lock_guard guard(sequencesLock);
        auto it = sequences.find(id);
        if (it == sequences.end()) return c.ret(uint32_t(kParamErr));
        sequence = it->second;
    }
    if (!data || !sequence.port) return c.ret(uint32_t(kParamErr));
    c.mem.write<uint32_t>(sequence.layout, data);
    Surface src = surfaceForBits(c.mem, sequence.layout);
    Surface dst = surfaceForBits(c.mem, sequence.port + 2);  // the CGrafPort's portPixMap and portVersion
    clipToPort(c, dst, sequence.port);
    Rect16 s = sequence.source;
    Rect16 d{int(lround(s.top * sequence.scaleY + sequence.offsetY)), int(lround(s.left * sequence.scaleX + sequence.offsetX)),
             int(lround(s.bottom * sequence.scaleY + sequence.offsetY)), int(lround(s.right * sequence.scaleX + sequence.offsetX))};
    s = {s.top + src.top, s.left + src.left, s.bottom + src.top, s.right + src.left};  // image to PixMap coordinates
    int mode = sequence.mode == 64 ? kSrcCopy : sequence.mode;  // ditherCopy: a plain copy
    copyBits(c, src, dst, s, d, mode, sequence.masked ? &sequence.mask : nullptr, nullptr, {});
    b32::appkit::showAfterCopyInto(c.rt, dst.base);
    if (outFlags) c.mem.write<uint16_t>(outFlags, 0);
    c.ret(0);
}
// OSErr SetDSequenceMatrix(ImageSequence, MatrixRecordPtr): the matrix for the next frame; NULL is the identity.
B32_THUNK(_SetDSequenceMatrix) {
    uint32_t id = c.args.u32();
    GuestAddr matrix = c.args.ptr();
    if (matrix && (c.mem.read<int32_t>(matrix + 4) || c.mem.read<int32_t>(matrix + 12))) {
        log("SetDSequenceMatrix: a rotating or skewing matrix isn't drawn here");
        return c.ret(uint32_t(-8960));  // codecErr
    }
    std::lock_guard guard(sequencesLock);
    auto it = sequences.find(id);
    if (it == sequences.end()) return c.ret(uint32_t(kParamErr));
    DecompressSequence &sequence = it->second;
    sequence.scaleX = matrix ? fixedValue(c.mem, matrix) : 1, sequence.scaleY = matrix ? fixedValue(c.mem, matrix + 16) : 1;
    sequence.offsetX = matrix ? fixedValue(c.mem, matrix + 24) : 0, sequence.offsetY = matrix ? fixedValue(c.mem, matrix + 28) : 0;
    c.ret(0);
}
// OSErr CDSequenceEnd(ImageSequence)
B32_THUNK(_CDSequenceEnd) {
    uint32_t id = c.args.u32();
    if (b32::appkit::endCompressSequence(id)) return c.ret(0);
    std::lock_guard guard(sequencesLock);
    sequences.erase(id);
    c.ret(0);
}
// A PixMap's pixels for a compressor (moviewriter.mm), as R, G, B triples.
bool b32::appkit::readPixMapRGB(Call &c, GuestAddr handle, GuestAddr rect, std::vector<uint8_t> &rgb, int &width, int &height) {
    const GuestAddr map = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!map) return false;
    const Surface s = surfaceForBits(c.mem, map);
    Rect16 r = rect ? readRect(c.mem, rect) : Rect16{s.top, s.left, s.bottom, s.right};
    width = r.right - r.left, height = r.bottom - r.top;
    if (!s.base || width <= 0 || height <= 0) return false;
    rgb.assign(size_t(width) * size_t(height) * 3, 0xFF);
    for (int y = std::max<int>(r.top, s.top); y < std::min<int>(r.bottom, s.bottom); y++) {
        uint8_t *out = rgb.data() + (size_t(y - r.top) * size_t(width) + size_t(std::max<int>(r.left, s.left) - r.left)) * 3;
        for (int x = std::max<int>(r.left, s.left); x < std::min<int>(r.right, s.right); x++) {
            const uint32_t v = rgbOfValue(s, getRaw(s, x, y));
            *out++ = uint8_t(v >> 16), *out++ = uint8_t(v >> 8), *out++ = uint8_t(v);
        }
    }
    return true;
}
// short GetPixDepth(PixMapHandle): pixelSize
B32_THUNK(_GetPixDepth) {
    GuestAddr handle = c.args.ptr();
    GuestAddr pm = handle ? c.mem.read<uint32_t>(handle) : 0;
    c.ret(pm ? uint32_t(int32_t(c.mem.read<int16_t>(pm + 32))) : 0);
}
// OSStatus CreateCGContextForPort(CGrafPtr, CGContextRef *): a Quartz bitmap context over the port's own 32-bit pixels,
// the port rectangle's size, with Quartz's origin at its bottom left ("Handling Carbon Windows and Controls": the
// origin at the bottom left of the context, its height the port's), clipped to the port's clip box. What is drawn
// shows when the context is released, flushed or synchronized (Zoltan!'s answers, written with
// CGContextShowTextAtPoint on its scroll). A port of fewer bits gets none, as before, and REALbasic's drawing then
// stays with QuickDraw.
namespace {
std::mutex portContextsLock;
std::map<CGContextRef, GuestAddr> portContexts;
// Text drawn into a window's context while another port was current, to be drawn again over what QuickDraw put
// there before the context's next flush: the pixels the text changed in a rectangle of the context's bitmap.
struct PendingText {
    CGContextRef context;
    GuestAddr port;
    int x, y, width, height;  // in the bitmap's rows, from the top
    std::vector<uint32_t> pixels;
    std::vector<uint8_t> changed;
    int alphaByte = 0;
};
std::vector<PendingText> pendingText;
void drawPendingText(GuestAddr port, CGContextRef only) {
    std::lock_guard guard(portContextsLock);
    for (auto it = pendingText.begin(); it != pendingText.end();) {
        if ((port && it->port != port) || (only && it->context != only)) {
            ++it;
            continue;
        }
        auto *base = static_cast<uint8_t *>(CGBitmapContextGetData(it->context));
        size_t rowBytes = CGBitmapContextGetBytesPerRow(it->context);
        for (int r = 0; base && r < it->height; r++) {
            auto *row = reinterpret_cast<uint32_t *>(base + size_t(it->y + r) * rowBytes) + it->x;
            for (int i = 0; i < it->width; i++) {
                const size_t k = size_t(r * it->width + i);
                if (!it->changed[k]) continue;
                // The text's own pixel over what is there now (premultiplied, its opacity in the byte that is first in ARGB).
                auto *to = reinterpret_cast<uint8_t *>(row + i);
                auto *from = reinterpret_cast<const uint8_t *>(&it->pixels[k]);
                const int clear = 255 - from[it->alphaByte];
                for (int b = 0; b < 4; b++)
                    if (b != it->alphaByte) to[b] = uint8_t(std::min(255, from[b] + (to[b] * clear + 127) / 255));
            }
        }
        CGContextRelease(it->context);
        it = pendingText.erase(it);
    }
}
}  // namespace
namespace b32::appkit {
// A context CreateCGContextForPort made: the port shown again, and forgotten when `last` (its release).
bool showPortContext(Runtime &rt, CGContextRef ctx, bool last) {
    GuestAddr port = 0;
    {
        std::lock_guard guard(portContextsLock);
        auto it = portContexts.find(ctx);
        if (it == portContexts.end()) return false;
        port = it->second;
    }
    drawPendingText(0, ctx);
    {
        std::lock_guard guard(portContextsLock);
        auto it = portContexts.find(ctx);
        if (last && it != portContexts.end() && CFGetRetainCount(ctx) <= 1) portContexts.erase(it);
    }
    CGContextSynchronize(ctx);
    notePortDrawing(port);
    showCarbonWindowPort(rt, port);
    return true;
}
// A window's context holds its drawing until it is flushed ("Forces all pending drawing operations in a window
// context to be rendered", CGContextFlush), so QuickDraw's drawing into the window lands under it. REALbasic draws a
// control's background into a GWorld, its text with ATSU into the window's context (at the window's height less y),
// and then copies the GWorld onto the window and calls QDFlushPortBuffer: the copy covered Find a Word's letters. Text
// ATSU draws into a window's context while another port is current is drawn at once and kept (`textDrawn`, with the
// bitmap's rectangle around it before and after), and drawn again at QDFlushPortBuffer, the context's flush,
// synchronize or release, and the next event the program asks for (`drawWindowText`).
bool deferWindowText(CGContextRef ctx) {
    std::lock_guard guard(portContextsLock);
    auto it = portContexts.find(ctx);
    return it != portContexts.end() && !isWorldPort(it->second) && currentQuickDrawPort() != it->second;
}
void textDrawn(CGContextRef ctx, int x, int y, int width, int height, const std::vector<uint32_t> &before, const std::vector<uint32_t> &alone) {
    auto *base = static_cast<uint8_t *>(CGBitmapContextGetData(ctx));
    size_t rowBytes = CGBitmapContextGetBytesPerRow(ctx);
    if (!base) return;
    PendingText pending{ctx, 0, x, y, width, height, std::vector<uint32_t>(before.size()), std::vector<uint8_t>(before.size())};
    const uint32_t order = CGBitmapContextGetBitmapInfo(ctx) & kCGBitmapByteOrderMask;
    pending.alphaByte = order == kCGBitmapByteOrder32Little ? 3 : 0;
    pending.pixels = alone;
    // Text whose style has no color took the context's, which `alone` was drawn without: read from its most solid pixel that
    // the drawing changed.
    int best = 127;
    size_t bestAt = 0;
    const uint8_t *solid = nullptr;
    for (int r = 0; r < height; r++) {
        auto *row = reinterpret_cast<const uint32_t *>(base + size_t(y + r) * rowBytes) + x;
        for (int i = 0; i < width; i++) {
            const size_t k = size_t(r * width + i);
            const int alpha = reinterpret_cast<const uint8_t *>(&alone[k])[pending.alphaByte];
            if (alpha > best && row[i] != before[k]) best = alpha, bestAt = k, solid = reinterpret_cast<const uint8_t *>(row + i);
        }
    }
    if (solid) {
        auto *was = reinterpret_cast<const uint8_t *>(&before[bestAt]), *text = reinterpret_cast<const uint8_t *>(&alone[bestAt]);
        int color[4] = {};
        bool other = false;
        for (int b = 0; b < 4; b++) {
            if (b == pending.alphaByte) continue;
            color[b] = std::clamp((solid[b] * 255 - was[b] * (255 - best)) / best, 0, 255);
            other = other || std::abs(color[b] - text[b] * 255 / best) > 32;
        }
        if (other)
            for (uint32_t &pixel : pending.pixels) {
                auto *q = reinterpret_cast<uint8_t *>(&pixel);
                for (int b = 0; b < 4; b++)
                    if (b != pending.alphaByte) q[b] = uint8_t(color[b] * q[pending.alphaByte] / 255);
            }
    }
    const std::vector<uint32_t> &own = pending.pixels;
    bool any = false;
    for (int r = 0; r < height; r++) {
        auto *row = reinterpret_cast<const uint32_t *>(base + size_t(y + r) * rowBytes) + x;
        for (int i = 0; i < width; i++) {
            size_t k = size_t(r * width + i);
            auto *text = reinterpret_cast<const uint8_t *>(&own[k]), *now = reinterpret_cast<const uint8_t *>(row + i);
            const int alpha = text[pending.alphaByte];
            // A pixel the drawing left as it was, and that is not the text's color, was outside the clip.
            bool same = true;
            for (int b = 0; b < 4; b++)
                if (b != pending.alphaByte) same = same && std::abs(now[b] * alpha / 255 - text[b]) < 24;
            pending.changed[k] = alpha && (row[i] != before[k] || same || alpha < 16);
            any = any || pending.changed[k];
        }
    }
    if (!any) return;
    std::lock_guard guard(portContextsLock);
    auto it = portContexts.find(ctx);
    if (it == portContexts.end()) return;
    pending.port = it->second;
    // Text drawn again over the same place replaces what was there before it.
    std::erase_if(pendingText, [&](const PendingText &p) {
        bool same = p.context == ctx && p.x == x && p.y == y && p.width == width && p.height == height;
        if (same) CGContextRelease(p.context);
        return same;
    });
    CGContextRetain(ctx);
    pendingText.push_back(std::move(pending));
}
void drawWindowText(Runtime &rt, GuestAddr port) {
    std::vector<GuestAddr> ports;
    {
        std::lock_guard guard(portContextsLock);
        if (pendingText.empty()) return;
        for (const PendingText &p : pendingText)
            if (!port || p.port == port) ports.push_back(p.port);
    }
    drawPendingText(port, nullptr);
    std::sort(ports.begin(), ports.end());
    ports.erase(std::unique(ports.begin(), ports.end()), ports.end());
    for (GuestAddr p : ports) showCarbonWindowPort(rt, p);
}
}  // namespace b32::appkit
namespace {
// The parts of a window's port that windows in front cover, in the coordinates of the context QDBeginCGContext made over it:
// left alone, as QuickDraw's own calls leave them. The windows share the screen's pixels. The Toy Cars vehicle editor
// (FLTK) drew its second window's graph over the first. Only for QDBeginCGContext, whose context lasts for one drawing.
std::map<CGContextRef, std::vector<CGRect>> contextCovered;  // under portContextsLock
std::vector<CGRect> coveredIn(const std::vector<std::array<int, 4>> &windows, int top, int left, int bottom, int right) {
    std::vector<CGRect> covered;
    for (const auto &q : windows) {
        CGRect one = CGRectIntersection(CGRectMake(q[1] - left, bottom - q[2], q[3] - q[1], q[2] - q[0]), CGRectMake(0, 0, right - left, bottom - top));
        if (!CGRectIsEmpty(one)) covered.push_back(one);
    }
    return covered;
}
void clipCovered(CGContextRef ctx, const std::vector<CGRect> &covered) {
    for (const CGRect &r : covered) {
        CGContextBeginPath(ctx);
        CGContextAddRect(ctx, CGRectInfinite);
        CGContextAddRect(ctx, r);
        CGContextEOClip(ctx);
    }
}
uint32_t makePortContext(Call &c, GuestAddr port, GuestAddr out, const char *caller, bool brief = false) {
    if (out) c.mem.write<uint32_t>(out, 0);
    void *over;
    size_t overWidth, overHeight;
    if (out && port && b32::appkit::overlayPixels(port, over, overWidth, overHeight)) {
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(over, overWidth, overHeight, 8, overWidth * 4, rgb,
                                                 kCGBitmapByteOrder32Little | CGBitmapInfo(kCGImageAlphaPremultipliedFirst));
        CGColorSpaceRelease(rgb);
        if (!ctx) return uint32_t(kParamErr);
        {
            std::lock_guard guard(portContextsLock);
            portContexts[ctx] = port;
        }
        c.mem.write<uint32_t>(out, c.rt.bridge().toGuest((id)ctx));
        return 0;
    }
    Surface ps;
    GuestAddr rect = port + b32::appkit::kPortRect;
    int pt = port ? c.mem.read<int16_t>(rect) : 0, pl = port ? c.mem.read<int16_t>(rect + 2) : 0;
    int pb = port ? c.mem.read<int16_t>(rect + 4) : 0, pr = port ? c.mem.read<int16_t>(rect + 6) : 0;
    if (!out || !surfaceForPort(c.rt, port, ps) || ps.depth != 32 || pb <= pt || pr <= pl || pt < ps.top || pl < ps.left ||
        pb > ps.bottom || pr > ps.right) {
        if (getenv("B32_TRACE_BITMAPS"))
            log("%s(0x%08x): none; port %d,%d,%d,%d, pixels %d,%d,%d,%d of %d bits", caller, port, pt, pl, pb, pr, ps.top, ps.left, ps.bottom, ps.right, ps.depth);
        return uint32_t(kParamErr);
    }
    GuestAddr data = ps.base + uint32_t(pt - ps.top) * ps.rowBytes + uint32_t(pl - ps.left) * 4;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    uint32_t info = kCGImageAlphaNoneSkipFirst | (ps.bgra ? kCGBitmapByteOrder32Little : kCGBitmapByteOrder32Big);
    CGContextRef ctx = CGBitmapContextCreate(c.mem.ptr<void>(data), size_t(pr - pl), size_t(pb - pt), 8, ps.rowBytes, space, info);
    CGColorSpaceRelease(space);
    if (!ctx) return uint32_t(kParamErr);
    // The clip box, from the port's top-left coordinates to Quartz's bottom-left ones.
    CGContextClipToRect(ctx, CGRectMake(ps.clipLeft - pl, pb - ps.clipBottom, ps.clipRight - ps.clipLeft, ps.clipBottom - ps.clipTop));
    std::vector<CGRect> covered;
    if (brief) covered = coveredIn(ps.covered, pt, pl, pb, pr);
    clipCovered(ctx, covered);
    {
        std::lock_guard guard(portContextsLock);
        portContexts[ctx] = port;
        if (covered.empty()) contextCovered.erase(ctx);
        else contextCovered[ctx] = covered;
    }
    if (getenv("B32_TRACE_BITMAPS")) log("%s(0x%08x): %dx%d -> %p", caller, port, pr - pl, pb - pt, ctx);
    c.mem.write<uint32_t>(out, c.rt.bridge().toGuest((id)ctx));
    return 0;
}
}  // namespace
B32_THUNK(_CreateCGContextForPort) {
    GuestAddr port = c.args.ptr();
    c.ret(makePortContext(c, port, c.args.ptr(), "CreateCGContextForPort"));
}
namespace {
std::set<CGContextRef> syncedContexts;  // under portContextsLock
bool onlyMoved(const CGAffineTransform &m) { return m.a == 1 && m.b == 0 && m.c == 0 && m.d == 1; }
}  // namespace
// OSStatus QDBeginCGContext(CGrafPtr, CGContextRef *): the same context over the port's pixels (Angband draws its
// terminal so); QDEndCGContext(CGrafPtr, CGContextRef *) shows what was drawn, releases the context and clears the
// variable. A port of fewer than 32 bits gets paramErr and a null context, as before: REALbasic's DrawPicture then
// draws with QuickDraw.
// The context's origin has the port's SetOrigin in it, as after SyncCGContextOriginWithPort. REALbasic draws each row of a list in a
// small port whose origin is the row's place, and gives ATSUDrawText the port's height less the row's local y with no Sync, which
// is right only so: Illumination Software Creator's lists and text fields were empty.
B32_THUNK(_QDBeginCGContext) {
    GuestAddr port = c.args.ptr(), out = c.args.ptr();
    const uint32_t result = makePortContext(c, port, out, "QDBeginCGContext", true);
    if (auto ctx = result == 0 ? (CGContextRef)c.rt.bridge().toHost(c.mem.read<uint32_t>(out)) : nullptr) {
        const int top = c.mem.read<int16_t>(port + b32::appkit::kPortRect), left = c.mem.read<int16_t>(port + b32::appkit::kPortRect + 2);
        std::lock_guard guard(portContextsLock);
        syncedContexts.erase(ctx);
        if (top || left) {
            CGContextTranslateCTM(ctx, -left, top);
            syncedContexts.insert(ctx);
        }
    }
    c.ret(result);
}
void b32::appkit::drawInCurrentPort(Call &c, const std::function<void(CGContextRef)> &draw) {
    const GuestAddr port = currentQuickDrawPort(), variable = c.heap.calloc(1, 4);
    if (port && makePortContext(c, port, variable, "theme drawing", true) == 0)
        if (auto ctx = (CGContextRef)c.rt.bridge().toHost(c.mem.read<uint32_t>(variable))) {
            const int top = c.mem.read<int16_t>(port + kPortRect), left = c.mem.read<int16_t>(port + kPortRect + 2),
                      bottom = c.mem.read<int16_t>(port + kPortRect + 4);
            CGContextTranslateCTM(ctx, -left, bottom);
            CGContextScaleCTM(ctx, 1, -1);
            draw(ctx);
            if (showPortContext(c.rt, ctx, true)) CGContextRelease(ctx);
        }
    c.heap.free(variable);
}
B32_THUNK(_QDEndCGContext) {
    c.args.ptr();
    GuestAddr variable = c.args.ptr();
    GuestAddr guest = variable ? c.mem.read<uint32_t>(variable) : 0;
    auto ctx = guest ? (CGContextRef)c.rt.bridge().toHost(guest) : nullptr;
    if (ctx && b32::appkit::showPortContext(c.rt, ctx, true)) CGContextRelease(ctx);
    if (variable) c.mem.write<uint32_t>(variable, 0);
    c.ret(0);
}
// OSStatus SyncCGContextOriginWithPort(CGContextRef, CGrafPtr): the context's origin moved for the port's SetOrigin
// (QA1010: it moves the origin from the bottom left to account for SetOrigin, without flipping), so that x is the
// port's local x and a flip by the port's height (QA1009's listing, which Zoltan! follows) gives its local y. A
// context not made over a port is left alone, with an error. The origin is set, not moved again by each call:
// REALbasic's text fields keep one context and call this before every draw, and the text went a little further
// from its field each time (Atomic Combat's country name).
B32_THUNK(_SyncCGContextOriginWithPort) {
    auto ctx = (CGContextRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr port = c.args.ptr();
    bool ours = false;
    {
        std::lock_guard guard(portContextsLock);
        auto it = portContexts.find(ctx);
        ours = it != portContexts.end() && it->second == port;
        if (ours) syncedContexts.insert(ctx);
    }
    if (!ours) return c.ret(uint32_t(kParamErr));
    GuestAddr rect = port + b32::appkit::kPortRect;
    CGAffineTransform now = CGContextGetCTM(ctx);
    if (!onlyMoved(now)) now = CGAffineTransformIdentity;
    CGContextTranslateCTM(ctx, -c.mem.read<int16_t>(rect + 2) - now.tx, c.mem.read<int16_t>(rect) - now.ty);
    c.ret(0);
}
B32_THUNK(_CopyDeepMask) {
    GuestAddr srcMap = c.args.ptr(), maskMap = c.args.ptr(), dstMap = c.args.ptr();
    GuestAddr srcRect = c.args.ptr(), maskRect = c.args.ptr(), dstRect = c.args.ptr();
    int mode = int16_t(c.args.i32());
    GuestAddr maskHandle = c.args.ptr();
    if (!srcMap || !dstMap || !srcRect || !dstRect) return;
    Surface src = surfaceForBits(c.mem, srcMap), dst = surfaceForBits(c.mem, dstMap), mask;
    if (maskMap) mask = surfaceForBits(c.mem, maskMap);
    clipToPort(c, dst);
    Region rgn;
    if (maskHandle) rgn = readRegion(c.mem, maskHandle);
    copyBits(c, src, dst, readRect(c.mem, srcRect), readRect(c.mem, dstRect), mode, maskHandle ? &rgn : nullptr,
             maskMap ? &mask : nullptr, maskRect ? readRect(c.mem, maskRect) : readRect(c.mem, srcRect));
    b32::appkit::showAfterCopyInto(c.rt, dst.base);
}
// void StdPix(PixMapPtr src, const Rect *srcRect, MatrixRecordPtr, short mode, RgnHandle mask, PixMapPtr matte,
// const Rect *matteRect, short flags) (ImageCompression.h): the source rect drawn into the current port where the
// matrix's scale and offset put it (no matrix is the identity), through the mask region and the matte, as
// CopyDeepMask draws. A rotating or skewing matrix is not drawn. REALbasic's Appearance Pak draws its buttons with
// it (Motor Pants!), and its absence ended the run.
B32_THUNK(_StdPix) {
    GuestAddr srcMap = c.args.ptr(), srcRect = c.args.ptr(), matrix = c.args.ptr();
    int mode = int16_t(c.args.u32());
    GuestAddr maskHandle = c.args.ptr(), matteMap = c.args.ptr(), matteRect = c.args.ptr();
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (!srcMap || !srcRect || !port) return;
    if (matrix && (c.mem.read<int32_t>(matrix + 4) || c.mem.read<int32_t>(matrix + 12))) {
        log("StdPix: a rotating or skewing matrix isn't drawn here");
        return;
    }
    Surface dst;
    if (!surfaceForPort(c.rt, port, dst)) return;
    Surface src = surfaceForBits(c.mem, srcMap), matte;
    if (matteMap) matte = surfaceForBits(c.mem, matteMap);
    Rect16 s = readRect(c.mem, srcRect), d = s;
    if (matrix) {
        double scaleX = fixedValue(c.mem, matrix), scaleY = fixedValue(c.mem, matrix + 16);
        double offsetX = fixedValue(c.mem, matrix + 24), offsetY = fixedValue(c.mem, matrix + 28);
        d = Rect16{int16_t(std::lround(s.top * scaleY + offsetY)), int16_t(std::lround(s.left * scaleX + offsetX)),
                   int16_t(std::lround(s.bottom * scaleY + offsetY)), int16_t(std::lround(s.right * scaleX + offsetX))};
    }
    Region rgn;
    if (maskHandle) rgn = readRegion(c.mem, maskHandle);
    copyBits(c, src, dst, s, d, mode, maskHandle ? &rgn : nullptr, matteMap ? &matte : nullptr, matteRect ? readRect(c.mem, matteRect) : s);
    b32::appkit::showAfterCopyInto(c.rt, dst.base);
}

// void PlotCIcon(const Rect *, CIconHandle): the icon's pixels (iconPMap, its baseAddr the image GetCIcon gave it)
// through its mask (iconMask) into the current port, scaled to the rect.
B32_THUNK(_PlotCIcon) {
    GuestAddr rect = c.args.ptr(), handle = c.args.ptr();
    GuestAddr record = handle ? c.mem.read<uint32_t>(handle) : 0;
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    if (!rect || !record || !port) return;
    Surface dst;
    if (!surfaceForPort(c.rt, port, dst)) return;
    Surface src = surfaceForBits(c.mem, record), mask = surfaceForBits(c.mem, record + 50);
    Rect16 bounds = readRect(c.mem, record + 6), maskBounds = readRect(c.mem, record + 56);
    copyBits(c, src, dst, bounds, readRect(c.mem, rect), kSrcCopy, nullptr, &mask, maskBounds);
    b32::appkit::showAfterCopyInto(c.rt, dst.base);
}

// A CIcon as a picture for AppKit, clear outside its mask (a button's: setButtonContent in carbon_ui.mm), or nil.
CGImageRef b32::appkit::pictureOfDrawing(Call &c, GuestAddr port, int top, int left, int bottom, int right, const std::function<void()> &draw) {
    Surface s;
    if (bottom <= top || right <= left || !surfaceForPort(c.rt, port, s) || s.depth != 32) return nullptr;
    const int x = left + s.dx, y = top + s.dy, width = right - left, height = bottom - top;
    if (y < s.top || x < s.left || y + height > s.bottom || x + width > s.right) return nullptr;
    auto row = [&](int i) { return c.mem.ptr<uint8_t>(s.base + uint32_t(y - s.top + i) * s.rowBytes + uint32_t(x - s.left) * 4); };
    const size_t line = size_t(width) * 4;
    auto copy = [&](std::vector<uint8_t> &to) {
        to.resize(line * size_t(height));
        for (int i = 0; i < height; i++) std::memcpy(&to[line * size_t(i)], row(i), line);
    };
    std::vector<uint8_t> before, onWhite, onBlack;
    copy(before);
    for (const bool white : {true, false}) {
        for (int i = 0; i < height; i++) std::memset(row(i), white ? 0xFF : 0, line);
        draw();
        copy(white ? onWhite : onBlack);
    }
    for (int i = 0; i < height; i++) std::memcpy(row(i), &before[line * size_t(i)], line);
    const size_t first = s.bgra ? 0 : 1, alpha = s.bgra ? 3 : 0;  // the colours' bytes and the one QuickDraw leaves unused
    for (size_t i = 0; i < onBlack.size(); i += 4) {
        int through = 0;
        for (size_t k = first; k < first + 3; k++) through = std::max(through, onWhite[i + k] - onBlack[i + k]);
        for (size_t k = first; k < first + 3; k++) onBlack[i + k] = uint8_t(std::min<int>(onBlack[i + k], 255 - through));  // premultiplied
        onBlack[i + alpha] = uint8_t(255 - through);
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef over = CGBitmapContextCreate(onBlack.data(), size_t(width), size_t(height), 8, line, space,
                                              uint32_t(kCGImageAlphaPremultipliedFirst) | uint32_t(s.bgra ? kCGBitmapByteOrder32Little : kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(space);
    CGImageRef image = over ? CGBitmapContextCreateImage(over) : nullptr;
    if (over) CGContextRelease(over);
    return image;
}
NSImage *b32::appkit::iconPicture(Call &c, GuestAddr handle) {
    GuestAddr record = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!record) return nil;
    Surface src = surfaceForBits(c.mem, record), mask = surfaceForBits(c.mem, record + 50);
    const int width = src.right - src.left, height = src.bottom - src.top;
    if (width <= 0 || height <= 0 || width > 512 || height > 512) return nil;
    NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:width pixelsHigh:height bitsPerSample:8
        samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:width * 4 bitsPerPixel:32] autorelease];
    for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++) {
            uint8_t *to = rep.bitmapData + (y * width + x) * 4;
            const bool shown = !mask.base || getRaw(mask, x, y);
            const uint32_t rgb = shown ? rgbOfValue(src, getRaw(src, x, y)) : 0;
            to[0] = uint8_t(rgb >> 16), to[1] = uint8_t(rgb >> 8), to[2] = uint8_t(rgb), to[3] = shown ? 255 : 0;
        }
    NSImage *image = [[[NSImage alloc] initWithSize:NSMakeSize(width, height)] autorelease];
    [image addRepresentation:rep];
    return image;
}
// PixPatHandle NewPixPat(void): a full-colour pattern (patType 1) with a PixMap (patMap 2) and an empty data
// handle (patData 6) for the program to fill, patXData 10, patXValid 14 (-1), patXMap 16, pat1Data 20 (black).
namespace {
GuestAddr newHandleOf(Call &c, uint32_t size) {
    GuestAddr handle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(handle, c.heap.calloc(1, size ? size : 1));
    return handle;
}
}  // namespace
B32_THUNK(_NewPixPat) {
    GuestAddr pp = newHandleOf(c, 28), pat = c.mem.read<uint32_t>(pp);
    c.mem.write<int16_t>(pat, 1);
    c.mem.write<uint32_t>(pat + 2, newHandleOf(c, 50));
    c.mem.write<uint32_t>(pat + 6, newHandleOf(c, 0));
    c.mem.write<uint32_t>(pat + 10, newHandleOf(c, 0));
    c.mem.write<int16_t>(pat + 14, -1);
    c.mem.write<uint32_t>(pat + 16, newHandleOf(c, 50));
    for (uint32_t i = 0; i < 8; i++) c.mem.write<uint8_t>(pat + 20 + i, 0xFF);
    c.ret(pp);
}
// PixPatHandle GetPixPat(short id): the 'ppat' resource made a PixPat: the record at 0 with offsets where handles go
// (patMap at 2, patData at 6), the PixMap at its offset (its pmTable an offset to the colour table), the pixels from
// patData's offset to the table.
B32_THUNK(_GetPixPat) {
    int16_t id = int16_t(c.args.u32());
    GuestAddr res = b32::appkit::guestResource(c, 'ppat', id);
    GuestAddr r = res ? c.mem.read<uint32_t>(res) : 0;
    if (!r) return c.ret(0);
    uint32_t size = c.heap.sizeOf(r);
    uint32_t mapOff = c.mem.read<uint32_t>(r + 2), dataOff = c.mem.read<uint32_t>(r + 6);
    GuestAddr pp = newHandleOf(c, 28), pat = c.mem.read<uint32_t>(pp);
    for (uint32_t i = 0; i < 28; i++) c.mem.write<uint8_t>(pat + i, c.mem.read<uint8_t>(r + i));
    c.mem.write<uint32_t>(pat + 10, newHandleOf(c, 0));
    c.mem.write<int16_t>(pat + 14, -1);
    c.mem.write<uint32_t>(pat + 16, newHandleOf(c, 50));
    if (c.mem.read<int16_t>(r) == 1 && mapOff + 50 <= size && dataOff < size) {
        GuestAddr mapH = newHandleOf(c, 50), map = c.mem.read<uint32_t>(mapH);
        for (uint32_t i = 0; i < 50; i++) c.mem.write<uint8_t>(map + i, c.mem.read<uint8_t>(r + mapOff + i));
        uint32_t tableOff = c.mem.read<uint32_t>(map + 42);
        uint32_t dataEnd = tableOff > dataOff && tableOff < size ? tableOff : size;
        GuestAddr dataH = newHandleOf(c, dataEnd - dataOff);
        c.mem.copyIn(c.mem.read<uint32_t>(dataH), c.mem.ptr<char>(r + dataOff), dataEnd - dataOff);
        GuestAddr tableH = 0;
        if (tableOff && tableOff + 8 <= size) {
            uint32_t tableSize = 8 + (uint32_t(c.mem.read<int16_t>(r + tableOff + 6) & 0xFF) + 1) * 8;
            tableSize = std::min(tableSize, size - tableOff);
            tableH = newHandleOf(c, tableSize);
            c.mem.copyIn(c.mem.read<uint32_t>(tableH), c.mem.ptr<char>(r + tableOff), tableSize);
        }
        c.mem.write<uint32_t>(map, c.mem.read<uint32_t>(dataH));  // baseAddr: the data, for anything that reads it
        c.mem.write<uint32_t>(map + 42, tableH);
        c.mem.write<uint32_t>(pat + 2, mapH);
        c.mem.write<uint32_t>(pat + 6, dataH);
    } else {
        c.mem.write<int16_t>(pat, 0);
        c.mem.write<uint32_t>(pat + 2, newHandleOf(c, 50));
        c.mem.write<uint32_t>(pat + 6, newHandleOf(c, 0));
    }
    c.ret(pp);
}
B32_THUNK(_PixPatChanged) { c.args.ptr(); }
B32_THUNK(_DisposePixPat) { c.args.ptr(); }
// void CTab2Palette(CTabHandle, PaletteHandle, short usage, short tolerance), SetEntryUsage(...): palettes only
// matter on an indexed screen, which this isn't.
B32_THUNK(_CTab2Palette) {}
B32_THUNK(_SetEntryUsage) {}
// void SetCCursor(CCrsrHandle): the arrow stays.
B32_THUNK(_SetCCursor) { c.args.ptr(); }
// long Color2Index(const RGBColor *): the nearest entry of the current port's colour table (an 8-bit GWorld's), or
// the colour itself packed for a direct port.
B32_THUNK(_Color2Index) {
    GuestAddr rgb = c.args.ptr();
    QDColor color{c.mem.read<uint16_t>(rgb), c.mem.read<uint16_t>(rgb + 2), c.mem.read<uint16_t>(rgb + 4)};
    Surface s;
    if (surfaceForPort(c.rt, b32::appkit::currentQuickDrawPort(), s)) return c.ret(valueOf(s, rgbOf(color)));
    c.ret(rgbOf(color));
}
// Boolean GetGray(GDHandle, const RGBColor *back, RGBColor *fore): the colour halfway between, which a direct
// screen always has.
B32_THUNK(_GetGray) {
    c.args.ptr();
    GuestAddr back = c.args.ptr(), fore = c.args.ptr();
    for (int i = 0; i < 3; i++)
        c.mem.write<uint16_t>(fore + uint32_t(i) * 2, uint16_t((c.mem.read<uint16_t>(back + uint32_t(i) * 2) + c.mem.read<uint16_t>(fore + uint32_t(i) * 2)) / 2));
    c.ret(1);
}
B32_THUNK(_OpColor) { c.args.ptr(); }
// void InsetRect(Rect *, short dh, short dv)
B32_THUNK(_InsetRect) {
    GuestAddr r = c.args.ptr();
    int dh = int16_t(c.args.u32()), dv = int16_t(c.args.u32());
    if (!r) return;
    c.mem.write<int16_t>(r, int16_t(c.mem.read<int16_t>(r) + dv));
    c.mem.write<int16_t>(r + 2, int16_t(c.mem.read<int16_t>(r + 2) + dh));
    c.mem.write<int16_t>(r + 4, int16_t(c.mem.read<int16_t>(r + 4) - dv));
    c.mem.write<int16_t>(r + 6, int16_t(c.mem.read<int16_t>(r + 6) - dh));
}
// OSStatus ClipCGContextToRegion(CGContextRef, const Rect *portRect, RgnHandle): the context's clip set to the
// region's rectangles, the context's origin at the bottom left of portRect with no flip. It "needs to reset any
// CGContext clipPath before setting it" (Quickdraw.h), so CoreGraphics' CGContextResetClip comes first. Real Studio's
// framework finds it with CFBundleGetFunctionPointerForName and calls it without checking (Picture Puzzle), and calls
// it with the port's bounds after SyncCGContextOriginWithPort, whose move is left out of the clip.
extern "C" void CGContextResetClip(CGContextRef);
B32_THUNK(_ClipCGContextToRegion) {
    auto ctx = (CGContextRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr portRect = c.args.ptr(), rgn = c.args.ptr();
    if (!ctx || !portRect || !rgn) return c.ret(uint32_t(int32_t(-50)));
    int left = c.mem.read<int16_t>(portRect + 2), bottom = c.mem.read<int16_t>(portRect + 4);
    std::vector<CGRect> rects;
    for (auto &q : b32::appkit::regionRects(c.mem, rgn))
        rects.push_back(CGRectMake(q[1] - left, bottom - q[2], q[3] - q[1], q[2] - q[0]));
    CGAffineTransform moved = CGAffineTransformIdentity;
    // The windows in front as they are now: REALbasic's text fields keep a context (CreateCGContextForPort) and clip it before each
    // draw, and those of OMMs's hidden help window drew over its main one.
    std::vector<CGRect> covered;
    GuestAddr port = 0;
    {
        std::lock_guard guard(portContextsLock);
        if (syncedContexts.count(ctx) && onlyMoved(CGContextGetCTM(ctx))) moved = CGContextGetCTM(ctx);
        if (auto it = contextCovered.find(ctx); it != contextCovered.end()) covered = it->second;
        if (auto it = portContexts.find(ctx); it != portContexts.end()) port = it->second;
    }
    if (Surface ps; port && surfaceForPort(c.rt, port, ps) && !ps.covered.empty()) {
        const GuestAddr box = port + b32::appkit::kPortRect;
        covered = coveredIn(ps.covered, c.mem.read<int16_t>(box), c.mem.read<int16_t>(box + 2), c.mem.read<int16_t>(box + 4), c.mem.read<int16_t>(box + 6));
    }
    CGContextResetClip(ctx);
    CGContextTranslateCTM(ctx, -moved.tx, -moved.ty);
    if (rects.empty()) CGContextClipToRect(ctx, CGRectZero);
    else CGContextClipToRects(ctx, rects.data(), rects.size());
    clipCovered(ctx, covered);
    CGContextTranslateCTM(ctx, moved.tx, moved.ty);
    c.ret(0);
}
