// QuickDraw's graphics model: the screen's GDevice, offscreen GWorlds with
// pixel buffers of the guest's own memory, and the current port and device.
// Most drawing calls are no-ops — the games that come here draw their own
// pixels into the buffers (a texture, a cursor) or draw through OpenGL — but the
// structures they walk have to be there, in the guest's memory and byte order.
// What a game draws text with is real: a port's pen, colors and font, EraseRect,
// and the text itself (ATSUDrawText, in ats.mm), into a GWorld's pixels.

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/Fonts.h"
#include "core/appkit/QuickDraw.h"
#include "core/graphite-bridge/Graphite.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <CoreText/CoreText.h>
#include <ImageIO/ImageIO.h>

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include <vector>

using namespace b32;

namespace b32::appkit {

GuestAddr currentPort = 0;  // where SetPort and SetGWorld leave it

}  // namespace b32::appkit

namespace {

using b32::appkit::currentPort;

// Rect: top, left, bottom, right, in the guest's byte order.
void writeRect(Runtime &rt, GuestAddr rect, int16_t top, int16_t left, int16_t bottom, int16_t right) {
    rt.mem().write<int16_t>(rect, top);
    rt.mem().write<int16_t>(rect + 2, left);
    rt.mem().write<int16_t>(rect + 4, bottom);
    rt.mem().write<int16_t>(rect + 6, right);
}
void copyRect(Runtime &rt, GuestAddr to, GuestAddr from) {
    for (int i = 0; i < 8; i++) rt.mem().write<uint8_t>(to + i, rt.mem().read<uint8_t>(from + i));
}

// A PixMap in the guest's memory, behind a handle: baseAddr 0, rowBytes 4,
// bounds 6, pmVersion 14, hRes 22, vRes 26, pixelType 30, pixelSize 32,
// cmpCount 34, cmpSize 36, pixelFormat 38, pmTable 42 (see Quickdraw.h; 50 bytes).
GuestAddr newPixMapHandle(Runtime &rt, GuestAddr base, uint32_t rowBytes, GuestAddr bounds, int16_t depth) {
    GuestAddr handle = rt.heap().alloc(4);
    GuestAddr map = rt.heap().calloc(1, 50);
    rt.mem().write<uint32_t>(handle, map);
    rt.mem().write<uint32_t>(map, base);
    rt.mem().write<uint16_t>(map + 4, uint16_t(rowBytes | 0x8000));
    copyRect(rt, map + 6, bounds);
    rt.mem().write<int32_t>(map + 22, 72 << 16);  // hRes
    rt.mem().write<int32_t>(map + 26, 72 << 16);  // vRes
    rt.mem().write<int16_t>(map + 30, 16);        // RGBDirect
    rt.mem().write<int16_t>(map + 32, depth);
    rt.mem().write<int16_t>(map + 34, depth == 32 ? 4 : 3);
    rt.mem().write<int16_t>(map + 36, 8);
    // pmTable: a direct PixMap's colour table is a token one, as QuickDraw's were, { ctSeed, ctFlags, ctSize (entries
    // - 1), one entry }: a game reads and copies its seed (Zoombinis Mountain Rescue, from the screen's to its GWorld's).
    GuestAddr table = rt.heap().alloc(4);
    GuestAddr tableData = rt.heap().calloc(1, 16);
    rt.mem().write<uint32_t>(table, tableData);
    rt.mem().write<uint32_t>(tableData, uint32_t(depth));  // ctSeed: what QuickDraw seeds a direct device's table with
    rt.mem().write<uint32_t>(map + 42, table);
    return handle;
}

// --- the screen's one device ------------------------------------------------

// GDevice (Quickdraw.h): gdType 4, gdFlags 20, gdPMap 22, gdNextGD 30, gdRect 34;
// 64 bytes behind a handle.
GuestAddr screenDeviceHandle(Runtime &rt) {
    static GuestAddr deviceHandle = 0;
    if (deviceHandle) return deviceHandle;
    NSScreen *screen = NSScreen.mainScreen;
    int16_t width = int16_t(screen.frame.size.width), height = int16_t(screen.frame.size.height);

    GuestAddr pixmapBounds = rt.heap().alloc(8);
    writeRect(rt, pixmapBounds, 0, 0, height, width);
    GuestAddr pixmapHandle = newPixMapHandle(rt, 0, uint32_t(width) * 4, pixmapBounds, 32);

    deviceHandle = rt.heap().alloc(4);
    GuestAddr device = rt.heap().calloc(1, 64);
    rt.mem().write<uint32_t>(deviceHandle, device);
    rt.mem().write<int16_t>(device + 4, 2);  // directScreen
    // gdFlags: the attribute bits TestDeviceAttribute reads: gdDevType (colour) 0, mainScreen 11, allInit 12,
    // screenDevice 13, screenActive 15 (noDriver, 14, left clear: the device has a driver, the gamma calls below).
    rt.mem().write<int16_t>(device + 20, int16_t(0xB801));
    rt.mem().write<uint32_t>(device + 22, pixmapHandle);
    writeRect(rt, device + 34, 0, 0, height, width);
    return deviceHandle;
}

GuestAddr currentDevice;
GuestAddr qdDevice(Runtime &rt) { return currentDevice ?: screenDeviceHandle(rt); }

// --- offscreen GWorlds -------------------------------------------------------

// The ports made here, which have pixels of their own (a window's port is a window, in carbon_ui.mm), and
// what each draws with.
std::mutex portsLock;
std::unordered_set<GuestAddr> worldPorts;
std::unordered_map<GuestAddr, b32::appkit::PortState> portStates;

// CGrafPort: portPixMap 4, portRect 18 (the classic 32-bit layout; 100 bytes).
GuestAddr newWorldPort(Runtime &rt, GuestAddr pixmapHandle, GuestAddr bounds) {
    GuestAddr port = rt.heap().calloc(1, 100);
    rt.mem().write<uint32_t>(port + 4, pixmapHandle);
    copyRect(rt, port + 18, bounds);
    std::lock_guard guard(portsLock);
    worldPorts.insert(port);
    portStates[port] = {};
    return port;
}

b32::appkit::PortState &stateOf(GuestAddr port) {
    return portStates[port];  // a window's port gets the defaults the first time it is asked about
}

}  // namespace

namespace b32::appkit {
GuestAddr mainDeviceHandle(Runtime &rt) { return screenDeviceHandle(rt); }
}  // namespace b32::appkit

namespace b32::appkit {

GuestAddr currentQuickDrawPort() { return currentPort; }

bool portPixels(Runtime &rt, GuestAddr port, PortPixels &out) {
    {
        std::lock_guard guard(portsLock);
        if (!worldPorts.count(port)) return false;
    }
    GuestAddr handle = rt.mem().read<uint32_t>(port + 4);
    if (!handle) return false;
    GuestAddr map = rt.mem().read<uint32_t>(handle);
    if (!map) return false;
    out.base = rt.mem().read<uint32_t>(map);
    out.rowBytes = rt.mem().read<uint16_t>(map + 4) & 0x3fff;
    out.top = rt.mem().read<int16_t>(map + 6);
    out.left = rt.mem().read<int16_t>(map + 8);
    out.bottom = rt.mem().read<int16_t>(map + 10);
    out.right = rt.mem().read<int16_t>(map + 12);
    out.depth = rt.mem().read<int16_t>(map + 32);
    return out.base && out.rowBytes && out.bottom > out.top && out.right > out.left;
}

PortState portState(GuestAddr port) {
    std::lock_guard guard(portsLock);
    return stateOf(port);
}

}  // namespace b32::appkit

namespace {

// Paints a rect of a port's pixels one color, clipped to them: how EraseRect clears a GWorld. 1-bit pixels
// are ink (1) for a dark color and paper (0) for a light one, as QuickDraw mapped colors to black and white.
void fillPixels(Runtime &rt, const b32::appkit::PortPixels &px, int16_t top, int16_t left, int16_t bottom, int16_t right,
                b32::appkit::QDColor color) {
    top = std::max(top, px.top);
    left = std::max(left, px.left);
    bottom = std::min(bottom, px.bottom);
    right = std::min(right, px.right);
    if (top >= bottom || left >= right) return;
    uint8_t *pixels = rt.mem().ptr<uint8_t>(px.base);
    for (int y = top; y < bottom; y++) {
        uint8_t *row = pixels + uint32_t(y - px.top) * px.rowBytes;
        for (int x = left; x < right; x++) {
            uint32_t column = uint32_t(x - px.left);
            switch (px.depth) {
            case 1: {
                bool ink = color.red * 0.299 + color.green * 0.587 + color.blue * 0.114 < 0x8000;
                uint8_t bit = uint8_t(0x80 >> (column % 8));
                row[column / 8] = ink ? row[column / 8] | bit : row[column / 8] & ~bit;
                break;
            }
            case 16: {  // xRGB, five bits each, big-endian
                uint16_t value = uint16_t((color.red >> 11) << 10 | (color.green >> 11) << 5 | color.blue >> 11);
                row[column * 2] = uint8_t(value >> 8);
                row[column * 2 + 1] = uint8_t(value);
                break;
            }
            case 32: {  // xRGB, a byte each, in that order whatever the processor
                uint8_t *p = row + column * 4;
                p[0] = 0xff;
                p[1] = uint8_t(color.red >> 8);
                p[2] = uint8_t(color.green >> 8);
                p[3] = uint8_t(color.blue >> 8);
                break;
            }
            default:
                return;
            }
        }
    }
}

// The color a classic color constant (ForeColor, BackColor) names.
b32::appkit::QDColor classicColor(int32_t constant) {
    switch (constant) {
    case 30: return {0xffff, 0xffff, 0xffff};  // whiteColor
    case 205: return {0xffff, 0, 0};           // redColor
    case 341: return {0, 0xffff, 0};           // greenColor
    case 409: return {0, 0, 0xffff};           // blueColor
    case 273: return {0, 0xffff, 0xffff};      // cyanColor
    case 137: return {0xffff, 0, 0xffff};      // magentaColor
    case 69: return {0xffff, 0xffff, 0};       // yellowColor
    default: return {0, 0, 0};                 // blackColor, and anything else
    }
}
b32::appkit::QDColor readColor(Call &c, GuestAddr rgb) {
    return {c.mem.read<uint16_t>(rgb), c.mem.read<uint16_t>(rgb + 2), c.mem.read<uint16_t>(rgb + 4)};
}
void setPortColor(GuestAddr port, bool fore, b32::appkit::QDColor color) {
    std::lock_guard guard(portsLock);
    (fore ? stateOf(port).fore : stateOf(port).back) = color;
}

}  // namespace

namespace b32::appkit {

// A window's port draws on the screen: the screen device's pixmap stands in
// for its own, which the host owns the pixels of.
GuestAddr screenPixMap(Runtime &rt) {
    GuestAddr deviceHandle = screenDeviceHandle(rt);
    return rt.mem().read<uint32_t>(rt.mem().read<uint32_t>(deviceHandle) + 22);
}

GuestAddr screenFramebuffer(Runtime &rt) {
    static std::mutex lock;
    std::lock_guard guard(lock);
    GuestAddr map = rt.mem().read<uint32_t>(screenPixMap(rt));
    if (GuestAddr base = rt.mem().read<uint32_t>(map)) return base;
    int16_t top = rt.mem().read<int16_t>(map + 6), left = rt.mem().read<int16_t>(map + 8);
    int16_t bottom = rt.mem().read<int16_t>(map + 10), right = rt.mem().read<int16_t>(map + 12);
    uint32_t width = uint32_t(std::max(1, right - left)), height = uint32_t(std::max(1, bottom - top));
    GuestAddr base = rt.heap().calloc(height, width * 4);
    rt.mem().write<uint32_t>(map, base);
    rt.mem().write<uint16_t>(map + 4, uint16_t(width * 4) | 0x8000);
    log("the screen's pixels: %ux%u at 0x%08x", width, height, base);
    // A program may write the screen's memory itself, with no call that says so (Bink's movies: Zoombinis Mountain
    // Rescue), as a Mac's screen showed its memory: the windows over it are refreshed from it 30 times a second.
    Runtime *runtime = &rt;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0), NSEC_PER_SEC / 30, NSEC_PER_SEC / 120);
    dispatch_source_set_event_handler(timer, ^{ showCarbonWindows(*runtime); });
    dispatch_resume(timer);
    return base;
}

}  // namespace b32::appkit

// GDHandle GetMainDevice(void)
B32_THUNK(_GetMainDevice) { c.ret(screenDeviceHandle(c.rt)); }
// --- the classic start-up calls (Mac OS 8 and 9 programs; Carbon dropped them) ------------------------------------
// void InitGraf(void *thePort): QuickDraw's globals, laid out before the address given (the thePort field, last of
// QDGlobals): white -8, black -16, gray -24, ltGray -32, dkGray -40 (patterns of 8 bytes), arrow -108 (a Cursor, 68
// bytes, left blank), screenBits -122 (a BitMap, 14 bytes: the screen's pixels, quickdraw.mm's framebuffer), randSeed
// -126. thePort stays as the program set it until a SetPort.
B32_THUNK(_InitGraf) {
    GuestAddr port = c.args.ptr();
    auto pattern = [&](int32_t at, uint8_t even, uint8_t odd) {
        for (uint32_t i = 0; i < 8; i++) c.mem.write<uint8_t>(port + uint32_t(at) + i, i % 2 ? odd : even);
    };
    pattern(-8, 0x00, 0x00);
    pattern(-16, 0xFF, 0xFF);
    pattern(-24, 0xAA, 0x55);
    pattern(-32, 0x88, 0x22);
    pattern(-40, 0x77, 0xDD);
    for (uint32_t i = 0; i < 68; i++) c.mem.write<uint8_t>(port - 108 + i, 0);
    b32::appkit::screenFramebuffer(c.rt);
    GuestAddr map = c.mem.read<uint32_t>(b32::appkit::screenPixMap(c.rt));
    for (uint32_t i = 0; i < 14; i++) c.mem.write<uint8_t>(port - 122 + i, c.mem.read<uint8_t>(map + i));
    c.mem.write<int32_t>(port - 126, 1);
}
// void InitFonts(void), InitWindows(void), InitMenus(void), TEInit(void), InitDialogs(void *resumeProc),
// MaxApplZone(void): Mac OS X needed none of them.
B32_THUNK(_InitFonts) {}
B32_THUNK(_InitWindows) {}
B32_THUNK(_InitMenus) {}
B32_THUNK(_TEInit) {}
B32_THUNK(_InitDialogs) { c.args.ptr(); }
B32_THUNK(_MaxApplZone) {}
// void SetPalette(WindowRef, PaletteHandle, Boolean), ActivatePalette(WindowRef): direct colour has no palette to set.
B32_THUNK(_SetPalette) {}
B32_THUNK(_ActivatePalette) {}
// CGrafPtr GetQDGlobalsThePort(void): the current port.
B32_THUNK(_GetQDGlobalsThePort) { c.ret(currentPort); }
// short GetMBarHeight(void): Mac OS X's menu bar, 22 pixels.
B32_THUNK(_GetMBarHeight) { c.ret(22); }
// void LMSetMBarHeight(short): a program hiding the menu bar (0) and showing it again; the Mac's own stays.
B32_THUNK(_LMSetMBarHeight) { c.args.u32(); }
// void CalcVisBehind(WindowRef, RgnHandle), PaintBehind(WindowRef, RgnHandle): the Window Manager's redrawing after
// the gray region changed; AppKit draws its own windows.
B32_THUNK(_CalcVisBehind) {}
B32_THUNK(_PaintBehind) {}
// short HasDepth(GDHandle, short depth, short whichFlags, short flags): the screen can show 1 to 32 bits.
B32_THUNK(_HasDepth) {
    c.args.ptr();
    int16_t depth = int16_t(c.args.u32());
    c.ret(depth >= 1 && depth <= 32 ? 1 : 0);
}
// void CTabChanged(CTabHandle): the table's seed would change; nothing keeps a copy here.
B32_THUNK(_CTabChanged) { c.args.ptr(); }
// CCrsrHandle GetCCursor(short id): a blank colour cursor (the system's arrow shows).
B32_THUNK(_GetCCursor) {
    c.args.u32();
    GuestAddr handle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(handle, c.heap.calloc(1, 96));
    c.ret(handle);
}
// void GetCWMgrPort(CGrafPtr *), GetWMgrPort(GrafPtr *): the Window Manager's port, the whole screen (the screen's
// PixMap and its bounds), made the first time it is asked for.
namespace {
GuestAddr windowManagerPort(Runtime &rt) {
    static GuestAddr port = 0;
    if (port) return port;
    b32::appkit::screenFramebuffer(rt);
    GuestAddr pixmap = b32::appkit::screenPixMap(rt);
    GuestAddr bounds = rt.heap().calloc(1, 8);
    copyRect(rt, bounds, rt.mem().read<uint32_t>(pixmap) + 6);
    port = newWorldPort(rt, pixmap, bounds);
    return port;
}
}  // namespace
B32_THUNK(_GetCWMgrPort) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, windowManagerPort(c.rt));
}
B32_THUNK(_GetWMgrPort) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, windowManagerPort(c.rt));
}
// GDHandle GetMaxDevice(const Rect *): the deepest device over the rect, the screen's (the only one here).
B32_THUNK(_GetMaxDevice) {
    c.args.ptr();
    c.ret(screenDeviceHandle(c.rt));
}
// GDHandle GetDeviceList(void): the first device, the screen's (the only one here).
B32_THUNK(_GetDeviceList) { c.ret(screenDeviceHandle(c.rt)); }
// Boolean TestDeviceAttribute(GDHandle, short attribute): that bit of gdFlags.
B32_THUNK(_TestDeviceAttribute) {
    GuestAddr handle = c.args.ptr();
    int attribute = int16_t(c.args.u32());
    GuestAddr device = handle ? c.mem.read<uint32_t>(handle) : 0;
    c.ret(device && attribute >= 0 && attribute < 16 ? (c.mem.read<uint16_t>(device + 20) >> attribute) & 1 : 0);
}
// GDHandle GetNextDevice(GDHandle)
B32_THUNK(_GetNextDevice) { c.args.ptr(); c.ret(0); }
// GDHandle GetGDevice(void)
B32_THUNK(_GetGDevice) { c.ret(qdDevice(c.rt)); }
// void SetGDevice(GDHandle)
B32_THUNK(_SetGDevice) { currentDevice = c.args.ptr(); }
// GDHandle DMGetFirstScreenDevice(Boolean activeOnly): the one screen there is.
B32_THUNK(_DMGetFirstScreenDevice) {
    c.args.u32();
    c.ret(screenDeviceHandle(c.rt));
}
// GDHandle DMGetNextScreenDevice(GDHandle current, Boolean activeOnly)
B32_THUNK(_DMGetNextScreenDevice) {
    c.args.ptr();
    c.args.u32();
    c.ret(0);
}

// void GetGWorld(CGrafPtr *port, GDHandle *device)
B32_THUNK(_GetGWorld) {
    GuestAddr port = c.args.ptr(), device = c.args.ptr();
    if (port) c.mem.write<uint32_t>(port, currentPort);
    if (device) c.mem.write<uint32_t>(device, qdDevice(c.rt));
}
// void SetGWorld(CGrafPtr port, GDHandle device)
B32_THUNK(_SetGWorld) {
    GuestAddr port = c.args.ptr(), device = c.args.ptr();
    if (port) currentPort = port;
    if (device) currentDevice = device;
}
// void GetPortBounds(CGrafPtr port, Rect *out): the port's own rect, where it
// was laid out. A window's port is served in carbon_ui.mm, with its live bounds.
// PixMapHandle GetPortPixMap(CGrafPtr port)
B32_THUNK(_GetPortPixMap) { c.ret(c.mem.read<uint32_t>(c.args.ptr() + 4)); }

// QDErr NewGWorld(GWorldPtr *out, short depth, Rect *bounds, CTabHandle, GDHandle, GWorldFlags)
B32_THUNK(_NewGWorld) {
    GuestAddr out = c.args.ptr();
    int16_t depth = c.args.i32();
    GuestAddr bounds = c.args.ptr();
    c.args.ptr();
    c.args.ptr();
    c.args.u32();
    int16_t rect[4];
    for (int i = 0; i < 4; i++) rect[i] = c.mem.read<int16_t>(bounds + uint32_t(i) * 2);
    uint32_t width = uint32_t(rect[3] - rect[1]), height = uint32_t(rect[2] - rect[0]);
    uint32_t bytes = (width * uint32_t(depth) + 31) / 32 * 4;  // long-aligned rows
    GuestAddr buffer = c.heap.calloc(std::max<uint32_t>(height, 1), std::max<uint32_t>(bytes, 4));
    GuestAddr port = newWorldPort(c.rt, newPixMapHandle(c.rt, buffer, bytes, bounds, depth), bounds);
    c.mem.write<uint32_t>(out, port);
    c.ret(0);
}
// QDErr NewGWorldFromPtr(GWorldPtr *out, short depth, Rect *bounds, CTabHandle, GDHandle,
//                       GWorldFlags, Ptr base, long rowBytes): the guest's buffer, as it is.
B32_THUNK(_NewGWorldFromPtr) {
    GuestAddr out = c.args.ptr();
    int16_t depth = c.args.i32();
    GuestAddr bounds = c.args.ptr();
    c.args.ptr();
    c.args.ptr();
    c.args.u32();
    GuestAddr base = c.args.ptr();
    uint32_t rowBytes = c.args.u32();
    GuestAddr port = newWorldPort(c.rt, newPixMapHandle(c.rt, base, rowBytes & 0x3fff, bounds, depth), bounds);
    c.mem.write<uint32_t>(out, port);
    c.ret(0);
}
// OSErr QTNewGWorldFromPtr(GWorldPtr *out, OSType pixelFormat, const Rect *bounds, CTabHandle, GDHandle,
// GWorldFlags, void *base, long rowBytes): a small number is a depth (k32ARGBPixelFormat is 32); a four-character
// format is 32-bit in that byte order, kept in the PixMap's pixelFormat for the importers.
B32_THUNK(_QTNewGWorldFromPtr) {
    GuestAddr out = c.args.ptr();
    uint32_t format = c.args.u32();
    GuestAddr bounds = c.args.ptr();
    c.args.ptr();
    c.args.ptr();
    c.args.u32();
    GuestAddr base = c.args.ptr();
    uint32_t rowBytes = c.args.u32();
    int16_t depth = format <= 32 ? int16_t(format) : (format == 'b16g' || format == 'L565' || format == 'L555' ? 16 : 32);
    GuestAddr pixmapHandle = newPixMapHandle(c.rt, base, rowBytes & 0x3fff, bounds, depth);
    c.mem.write<uint32_t>(c.mem.read<uint32_t>(pixmapHandle) + 38, format);
    GuestAddr port = newWorldPort(c.rt, pixmapHandle, bounds);
    c.mem.write<uint32_t>(out, port);
    c.ret(0);
}
// void DisposeGWorld(GWorldPtr): the heap holds what it allocated until the guest ends
B32_THUNK(_DisposeGWorld) { c.args.ptr(); }
// PixMapHandle GetGWorldPixMap(GWorldPtr)
B32_THUNK(_GetGWorldPixMap) { c.ret(c.mem.read<uint32_t>(c.args.ptr() + 4)); }
// Boolean LockPixels(PixMapHandle)
B32_THUNK(_LockPixels) { c.ret(1); }
// void UnlockPixels(PixMapHandle)
B32_THUNK(_UnlockPixels) { c.args.ptr(); }
// Ptr GetPixBaseAddr(PixMapHandle)
B32_THUNK(_GetPixBaseAddr) { c.ret(c.mem.read<uint32_t>(c.mem.read<uint32_t>(c.args.ptr()))); }
// long GetPixRowBytes(PixMapHandle)
B32_THUNK(_GetPixRowBytes) { c.ret(c.mem.read<uint16_t>(c.mem.read<uint32_t>(c.args.ptr()) + 4) & 0x3fff); }
// void GetPixBounds(PixMapHandle, Rect *out)
B32_THUNK(_GetPixBounds) { copyRect(c.rt, c.args.ptr(), c.mem.read<uint32_t>(c.args.ptr()) + 6); }

// --- rect arithmetic and the drawing calls a game still makes ----------------
// (SetRect itself is in carbon_ui.mm, with the windows.)

// void OffsetRect(Rect *, short dh, short dv)
B32_THUNK(_OffsetRect) {
    GuestAddr rect = c.args.ptr();
    int16_t dh = c.args.i32(), dv = c.args.i32();
    int16_t r[4];
    for (int i = 0; i < 4; i++) r[i] = c.mem.read<int16_t>(rect + uint32_t(i) * 2);
    writeRect(c.rt, rect, int16_t(r[0] + dv), int16_t(r[1] + dh), int16_t(r[2] + dv), int16_t(r[3] + dh));
}
// Boolean SectRect(const Rect *, const Rect *, Rect *out): false when empty
B32_THUNK(_SectRect) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr(), out = c.args.ptr();
    int16_t ra[4], rb[4];
    for (int i = 0; i < 4; i++) {
        ra[i] = c.mem.read<int16_t>(a + uint32_t(i) * 2);
        rb[i] = c.mem.read<int16_t>(b + uint32_t(i) * 2);
    }
    int16_t top = std::max(ra[0], rb[0]), left = std::max(ra[1], rb[1]);
    int16_t bottom = std::min(ra[2], rb[2]), right = std::min(ra[3], rb[3]);
    writeRect(c.rt, out, top, left, bottom, right);
    c.ret(top < bottom && left < right);
}
// void UnionRect(const Rect *, const Rect *, Rect *out): the smallest rect holding both.
B32_THUNK(_UnionRect) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr(), out = c.args.ptr();
    int16_t ra[4], rb[4];
    for (int i = 0; i < 4; i++) {
        ra[i] = c.mem.read<int16_t>(a + uint32_t(i) * 2);
        rb[i] = c.mem.read<int16_t>(b + uint32_t(i) * 2);
    }
    writeRect(c.rt, out, std::min(ra[0], rb[0]), std::min(ra[1], rb[1]), std::max(ra[2], rb[2]), std::max(ra[3], rb[3]));
}
// void SetCursor(const Cursor *), GetQDGlobalsArrow(Cursor *): the system's arrow shows; the arrow given back is
// blank (Cursor: data 32, mask 32, hotSpot 4).
B32_THUNK(_SetCursor) { c.args.ptr(); }
B32_THUNK(_GetQDGlobalsArrow) {
    GuestAddr out = c.args.ptr();
    for (uint32_t i = 0; out && i < 68; i++) c.mem.write<uint8_t>(out + i, 0);
    c.ret(out);
}
// Points: { short v, h }, a word on the stack when passed by value (v in its low half).
// void AddPt(Point src, Point *dst), SubPt(Point src, Point *dst): dst plus or minus src.
B32_THUNK(_AddPt) {
    uint32_t src = c.args.u32();
    GuestAddr dst = c.args.ptr();
    c.mem.write<int16_t>(dst, int16_t(c.mem.read<int16_t>(dst) + int16_t(src)));
    c.mem.write<int16_t>(dst + 2, int16_t(c.mem.read<int16_t>(dst + 2) + int16_t(src >> 16)));
}
B32_THUNK(_SubPt) {
    uint32_t src = c.args.u32();
    GuestAddr dst = c.args.ptr();
    c.mem.write<int16_t>(dst, int16_t(c.mem.read<int16_t>(dst) - int16_t(src)));
    c.mem.write<int16_t>(dst + 2, int16_t(c.mem.read<int16_t>(dst + 2) - int16_t(src >> 16)));
}
// Boolean EqualPt(Point, Point)
B32_THUNK(_EqualPt) {
    uint32_t a = c.args.u32(), b = c.args.u32();
    c.ret(a == b);
}
// Boolean PtInRect(Point, const Rect *): on the top or left edge counts, the bottom or right doesn't.
B32_THUNK(_PtInRect) {
    uint32_t pt = c.args.u32();
    GuestAddr rect = c.args.ptr();
    int16_t v = int16_t(pt), h = int16_t(pt >> 16);
    c.ret(v >= c.mem.read<int16_t>(rect) && h >= c.mem.read<int16_t>(rect + 2) && v < c.mem.read<int16_t>(rect + 4) &&
          h < c.mem.read<int16_t>(rect + 6));
}
// long PinRect(const Rect *, Point): the point moved into the rect (short of its bottom and right
// edges), v in the high word and h in the low.
B32_THUNK(_PinRect) {
    GuestAddr rect = c.args.ptr();
    uint32_t pt = c.args.u32();
    int16_t top = c.mem.read<int16_t>(rect), left = c.mem.read<int16_t>(rect + 2);
    int16_t bottom = c.mem.read<int16_t>(rect + 4), right = c.mem.read<int16_t>(rect + 6);
    int16_t v = std::max(top, std::min(int16_t(pt), int16_t(bottom - 1)));
    int16_t h = std::max(left, std::min(int16_t(pt >> 16), int16_t(right - 1)));
    c.ret(uint32_t(uint16_t(v)) << 16 | uint16_t(h));
}
// void EraseRect(const Rect *): the current port's background color, in a GWorld's pixels.
B32_THUNK(_EraseRect) {
    GuestAddr rect = c.args.ptr();
    b32::appkit::PortPixels px;
    if (!rect || !b32::appkit::portPixels(c.rt, currentPort, px)) return;
    fillPixels(c.rt, px, c.mem.read<int16_t>(rect), c.mem.read<int16_t>(rect + 2), c.mem.read<int16_t>(rect + 4),
               c.mem.read<int16_t>(rect + 6), b32::appkit::portState(currentPort).back);
}
// PicHandle GetPicture(short id): none. The host has nothing left that reads a 'PICT', so a
// splash screen drawn from one is skipped, as a game does when the resource is missing.
// void SetEntries(short start, short count, CSpecArray): the screen's colour table changed; the screen here has
// direct colour, so there is no table to change.
B32_THUNK(_SetEntries) {}
// void RestoreDeviceClut(GDHandle): the colour table put back; there is none to put back.
B32_THUNK(_RestoreDeviceClut) {}
// void PortChanged(GrafPtr): the port's fields were changed by the program; they are read when used.
B32_THUNK(_PortChanged) {}
// void OpenPort(GrafPtr): a classic port made current; the port's fields are the program's.
B32_THUNK(_OpenPort) { b32::appkit::currentPort = c.args.ptr(); }
// GetPicture is carbon_files.mm's (a 'PICT' resource); a picture isn't drawn yet.
B32_THUNK(_DrawPicture) { c.args.ptr(); }
B32_THUNK(_KillPicture) { c.args.ptr(); }
// The rest paint nothing: the guest's own blitter or OpenGL puts the pixels up.
B32_THUNK(_PaintRect) { c.args.ptr(); }
B32_THUNK(_FrameRect) { c.args.ptr(); }
B32_THUNK(_InvalRect) { c.args.ptr(); }
B32_THUNK(_ValidRect) { c.args.ptr(); }
B32_THUNK(_ClipRect) { c.args.ptr(); }
// void QDFlushPortBuffer(CGrafPtr, RgnHandle): a view's port is shown (see CopyBits, below).
void showViewPortIfAny(Runtime &rt, GuestAddr port);
B32_THUNK(_QDFlushPortBuffer) {
    GuestAddr port = c.args.ptr();
    c.args.ptr();
    showViewPortIfAny(c.rt, port);
}
// void SetClip(RgnHandle), GetClip(RgnHandle): no clipping is kept (drawing here isn't clipped), and the clip given
// back is the whole plane.
B32_THUNK(_SetClip) { c.args.ptr(); }
B32_THUNK(_GetClip) {
    GuestAddr region = c.args.ptr();
    if (!region) return;
    GuestAddr r = c.mem.read<uint32_t>(region);
    if (!r) return;
    c.mem.write<uint16_t>(r, 10);
    writeRect(c.rt, r + 2, -32767, -32767, 32767, 32767);
}
B32_THUNK(_PenNormal) {}
B32_THUNK(_PenSize) { c.args.i32(); c.args.i32(); }
// The current port's colors: what text is drawn and a rect erased in.
B32_THUNK(_RGBForeColor) { setPortColor(currentPort, true, readColor(c, c.args.ptr())); }
B32_THUNK(_RGBBackColor) { setPortColor(currentPort, false, readColor(c, c.args.ptr())); }
B32_THUNK(_ForeColor) { setPortColor(currentPort, true, classicColor(c.args.i32())); }
B32_THUNK(_BackColor) { setPortColor(currentPort, false, classicColor(c.args.i32())); }
// void GetForeColor(RGBColor *), GetBackColor(RGBColor *)
B32_THUNK(_GetForeColor) {
    b32::appkit::QDColor color = b32::appkit::portState(currentPort).fore;
    const uint16_t rgb[3] = {color.red, color.green, color.blue};
    c.mem.writeArray<uint16_t>(c.args.ptr(), rgb, 3);
}
B32_THUNK(_GetBackColor) {
    b32::appkit::QDColor color = b32::appkit::portState(currentPort).back;
    const uint16_t rgb[3] = {color.red, color.green, color.blue};
    c.mem.writeArray<uint16_t>(c.args.ptr(), rgb, 3);
}

// --- the pen and the port's text settings ----------------------------------------------------------

// void MoveTo(short h, short v), Move(short dh, short dv): where the pen is, which is where text is drawn.
B32_THUNK(_MoveTo) {
    int16_t h = int16_t(c.args.i32()), v = int16_t(c.args.i32());
    std::lock_guard guard(portsLock);
    stateOf(currentPort).penH = h;
    stateOf(currentPort).penV = v;
}
B32_THUNK(_Move) {
    int16_t dh = int16_t(c.args.i32()), dv = int16_t(c.args.i32());
    std::lock_guard guard(portsLock);
    stateOf(currentPort).penH = int16_t(stateOf(currentPort).penH + dh);
    stateOf(currentPort).penV = int16_t(stateOf(currentPort).penV + dv);
}
// void GetPenState(PenState *), SetPenState(const PenState *): the pen's place is all that is kept;
// it is drawn with nowhere else. PenState is { Point pnLoc, pnSize; short pnMode; Pattern pnPat; }.
B32_THUNK(_GetPenState) {
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(portsLock);
    const int16_t fields[5] = {stateOf(currentPort).penV, stateOf(currentPort).penH, 1, 1, 8};  // patCopy
    c.mem.writeArray<int16_t>(out, fields, 5);
    for (int i = 0; i < 8; i++) c.mem.write<uint8_t>(out + 10 + uint32_t(i), 0xff);  // black
}
B32_THUNK(_SetPenState) {
    GuestAddr in = c.args.ptr();
    std::lock_guard guard(portsLock);
    stateOf(currentPort).penV = c.mem.read<int16_t>(in);
    stateOf(currentPort).penH = c.mem.read<int16_t>(in + 2);
}
// void TextFont(short family), TextFace(StyleParameter), TextSize(short)
B32_THUNK(_TextFont) {
    int16_t value = int16_t(c.args.i32());
    std::lock_guard guard(portsLock);
    stateOf(currentPort).textFont = value;
}
B32_THUNK(_TextFace) {
    int16_t value = int16_t(c.args.i32());
    std::lock_guard guard(portsLock);
    stateOf(currentPort).textFace = value;
}
B32_THUNK(_TextSize) {
    int16_t value = int16_t(c.args.i32());
    std::lock_guard guard(portsLock);
    stateOf(currentPort).textSize = value;
}
// short GetPortTextFont(CGrafPtr), Style GetPortTextFace(CGrafPtr), short GetPortTextSize(CGrafPtr)
B32_THUNK(_GetPortTextFont) { c.ret(uint32_t(int32_t(b32::appkit::portState(c.args.ptr()).textFont))); }
B32_THUNK(_GetPortTextFace) { c.ret(uint32_t(b32::appkit::portState(c.args.ptr()).textFace & 0xff)); }
B32_THUNK(_GetPortTextSize) { c.ret(uint32_t(int32_t(b32::appkit::portState(c.args.ptr()).textSize))); }

namespace {
// The current port's font, as CoreText has it.
CTFontRef portFont() {
    b32::appkit::PortState state = b32::appkit::portState(currentPort);
    return b32::appkit::copyQuickDrawFont(state.textFont, state.textSize, state.textFace);
}
}  // namespace
// void GetFontInfo(FontInfo *): ascent, descent, widest character and leading of the port's font, in pixels.
B32_THUNK(_GetFontInfo) {
    GuestAddr out = c.args.ptr();
    CTFontRef font = portFont();
    const int16_t info[4] = {int16_t(std::lround(CTFontGetAscent(font))), int16_t(std::lround(CTFontGetDescent(font))),
                             int16_t(std::lround(CGRectGetWidth(CTFontGetBoundingBox(font)))),
                             int16_t(std::lround(CTFontGetLeading(font)))};
    CFRelease(font);
    if (out) c.mem.writeArray<int16_t>(out, info, 4);
}
// short TextWidth(const void *text, short firstByte, short byteCount): the Mac Roman text's width in the port's font.
B32_THUNK(_TextWidth) {
    GuestAddr text = c.args.ptr();
    int16_t first = int16_t(c.args.i32()), count = int16_t(c.args.i32());
    if (!text || count <= 0) {
        c.ret(0);
        return;
    }
    NSString *string = [[NSString alloc] initWithBytes:c.mem.ptr<char>(text + uint32_t(first)) length:NSUInteger(count) encoding:NSMacOSRomanStringEncoding];
    CTFontRef font = portFont();
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:string ?: @"" attributes:@{(id)kCTFontAttributeName : (__bridge id)font}];
    CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)attributed);
    double width = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
    CFRelease(line);
    CFRelease(font);
    [attributed release];
    [string release];
    c.ret(uint32_t(int32_t(std::lround(width))));
}
// void GetFontName(short family, Str255 name)
B32_THUNK(_GetFontName) {
    int16_t family = int16_t(c.args.i32());
    GuestAddr out = c.args.ptr();
    if (!out) return;
    NSString *name = @(b32::appkit::quickDrawFamilyName(family).c_str());
    NSData *bytes = [name dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    uint8_t length = uint8_t(std::min<NSUInteger>(bytes.length, 255));
    c.mem.write<uint8_t>(out, length);
    c.mem.copyIn(out + 1, bytes.bytes, length);
}
// GDHandle GetGWorldDevice(GWorldPtr): the screen's, which every GWorld here is made for.
B32_THUNK(_GetGWorldDevice) {
    c.args.ptr();
    c.ret(screenDeviceHandle(c.rt));
}

// The eight-byte pattern a guest is handed a pointer to.
GuestAddr patternBytes(Call &c, uint8_t fill) {
    GuestAddr pattern = c.heap.alloc(8);
    uint8_t bytes[8];
    std::fill(bytes, bytes + 8, fill);
    c.mem.copyIn(pattern, bytes, 8);
    return pattern;
}
// ConstPatternParam GetQDGlobalsBlack(void)
B32_THUNK(_GetQDGlobalsBlack) { c.ret(patternBytes(c, 0xff)); }
// ConstPatternParam GetQDGlobalsWhite(void)
B32_THUNK(_GetQDGlobalsWhite) { c.ret(patternBytes(c, 0x00)); }
// ConstPatternParam GetQDGlobalsGray(void)
B32_THUNK(_GetQDGlobalsGray) { c.ret(patternBytes(c, 0xaa)); }
// ConstPatternParam GetQDGlobalsLightGray(void), GetQDGlobalsDarkGray(void): QuickDraw's light and dark grey patterns
// (one byte repeated, as the others here).
B32_THUNK(_GetQDGlobalsLightGray) { c.ret(patternBytes(c, 0x88)); }
B32_THUNK(_GetQDGlobalsDarkGray) { c.ret(patternBytes(c, 0x77)); }

// --- regions: what a game invalidates and clips with --------------------------
// The host has no QuickDraw, so these work on Graphite2D's Region
// (core/graphite-bridge). A region's record lives in its handle's block in the
// guest's byte order, as QuickDraw kept it: rgnSize, rgnBBox, then the
// scanlines of one that isn't a rectangle. NewRgn and SetRectRgn live in
// carbon_ui.mm. A handle that isn't one (0 from a stub that had nothing) reads
// as an empty region.

namespace {
// The region behind a handle, or 0: what a game hands over can be a handle it
// made some other way, and a pointer into nowhere reads as no region.
GuestAddr regionOf(Call &c, GuestAddr handle) {
    if (!handle || !c.mem.isMapped(handle) || !c.mem.isMapped(handle + 4)) return 0;
    GuestAddr region = c.mem.read<uint32_t>(handle);
    return region && c.mem.isMapped(region) && c.mem.isMapped(region + 9) ? region : 0;
}
bool regionEmpty(Call &c, GuestAddr region) {
    if (!region) return true;
    return c.mem.read<int16_t>(region + 2) >= c.mem.read<int16_t>(region + 6) ||
           c.mem.read<int16_t>(region + 4) >= c.mem.read<int16_t>(region + 8);
}

// A region's record as Graphite reads it, its words big-endian; no region is the empty one. rgnSize is the
// record's length, or its low 15 bits for one over 32 KB, so a block that holds more is read to its end.
std::vector<uint8_t> regionRecord(Call &c, GuestAddr region) {
    if (!region) return std::vector<uint8_t>{0, 10, 0, 0, 0, 0, 0, 0, 0, 0};
    uint32_t size = std::max<uint32_t>(c.mem.read<uint16_t>(region), 10);
    uint32_t block = c.heap.sizeOf(region);
    if (block >= size + 0x8000) size = block;
    else if (block) size = std::min(size, block);
    size = std::max<uint32_t>(size & ~1u, 10);
    std::vector<uint8_t> bytes(size);
    for (uint32_t i = 0; i < size; i += 2) {
        uint16_t word = c.mem.read<uint16_t>(region + i);
        bytes[i] = uint8_t(word >> 8);
        bytes[i + 1] = uint8_t(word);
    }
    return bytes;
}
// Writes a big-endian record into a region's handle, growing its block when it needs room. A block the heap
// didn't make can't grow, so one too small for the record gets the region's bounds alone.
void setRegion(Call &c, GuestAddr handle, const uint8_t *record, uint32_t length) {
    GuestAddr region = regionOf(c, handle);
    if (!region || length < 10) return;
    uint32_t block = c.heap.sizeOf(region);
    if (block && block < length) {
        if (GuestAddr grown = c.heap.realloc(region, length)) {
            c.mem.write<uint32_t>(handle, grown);
            region = grown;
            block = length;
        }
    }
    if (block < length && length > 10) {
        uint8_t bounds[10];
        std::copy(record, record + 10, bounds);
        bounds[0] = 0;
        bounds[1] = 10;
        return setRegion(c, handle, bounds, 10);
    }
    for (uint32_t i = 0; i < length; i += 2) c.mem.write<uint16_t>(region + i, uint16_t(record[i] << 8 | record[i + 1]));
}
void setRectRegion(Call &c, GuestAddr handle, int16_t top, int16_t left, int16_t bottom, int16_t right) {
    if (top >= bottom || left >= right) top = left = bottom = right = 0;
    const int16_t words[5] = {10, top, left, bottom, right};
    uint8_t record[10];
    for (int i = 0; i < 5; i++) {
        record[i * 2] = uint8_t(uint16_t(words[i]) >> 8);
        record[i * 2 + 1] = uint8_t(words[i]);
    }
    setRegion(c, handle, record, 10);
}
// Puts what Graphite made into a region's handle and frees it; a record that didn't parse leaves it alone.
void takeRegion(Call &c, GuestAddr handle, long length, uint8_t *record) {
    if (length > 0 && record) setRegion(c, handle, record, uint32_t(length));
    std::free(record);
}
// UnionRgn, SectRgn, DiffRgn and XorRgn: (RgnHandle a, RgnHandle b, RgnHandle out), where out may be either.
void combineRegions(Call &c, B32RegionOperation operation) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr(), out = c.args.ptr();
    std::vector<uint8_t> ra = regionRecord(c, regionOf(c, a)), rb = regionRecord(c, regionOf(c, b));
    uint8_t *record = nullptr;
    long length = b32_region_combine(operation, ra.data(), long(ra.size()), rb.data(), long(rb.size()), &record);
    takeRegion(c, out, length, record);
}
}  // namespace

// void DisposeRgn(RgnHandle): frees what NewRgn made; a handle the heap didn't make is left.
B32_THUNK(_DisposeRgn) {
    GuestAddr handle = c.args.ptr();
    if (!handle || !c.heap.sizeOf(handle)) return;
    if (GuestAddr region = c.mem.read<uint32_t>(handle); region && c.heap.sizeOf(region)) c.heap.free(region);
    c.heap.free(handle);
}
// Boolean EmptyRgn(RgnHandle)
B32_THUNK(_EmptyRgn) { c.ret(regionEmpty(c, regionOf(c, c.args.ptr()))); }
// Boolean IsRegionRectangular(RgnHandle)
B32_THUNK(_IsRegionRectangular) {
    GuestAddr region = regionOf(c, c.args.ptr());
    c.ret(!region || c.mem.read<uint16_t>(region) <= 10);
}
// Rect *GetRegionBounds(RgnHandle, Rect *out)
B32_THUNK(_GetRegionBounds) {
    GuestAddr handle = c.args.ptr(), out = c.args.ptr(), region = regionOf(c, handle);
    if (region)
        copyRect(c.rt, out, region + 2);
    else
        writeRect(c.rt, out, 0, 0, 0, 0);
    c.ret(out);
}
// void SetEmptyRgn(RgnHandle)
B32_THUNK(_SetEmptyRgn) { setRectRegion(c, c.args.ptr(), 0, 0, 0, 0); }
// void RectRgn(RgnHandle, const Rect *)
B32_THUNK(_RectRgn) {
    GuestAddr handle = c.args.ptr(), rect = c.args.ptr();
    setRectRegion(c, handle, c.mem.read<int16_t>(rect), c.mem.read<int16_t>(rect + 2), c.mem.read<int16_t>(rect + 4),
                  c.mem.read<int16_t>(rect + 6));
}
// void OpenRgn(void), CloseRgn(RgnHandle): drawing isn't recorded as a region here; the region comes out empty.
B32_THUNK(_OpenRgn) {}
B32_THUNK(_CloseRgn) { setRectRegion(c, c.args.ptr(), 0, 0, 0, 0); }
// RgnHandle GetGrayRgn(void): the desktop, the screen below the menu bar (22 pixels: GetMBarHeight).
// RgnHandle LMGetGrayRgn(void): the same region; a program that hides the menu bar adds its strip to it.
static void thunk__GetGrayRgn(::b32::Call &c);
B32_THUNK(_LMGetGrayRgn) { thunk__GetGrayRgn(c); }
B32_THUNK(_GetGrayRgn) {
    static GuestAddr gray = 0;
    if (!gray) {
        gray = c.heap.calloc(1, 4);
        c.mem.write<uint32_t>(gray, c.heap.calloc(1, 10));
    }
    GuestAddr map = c.mem.read<uint32_t>(b32::appkit::screenPixMap(c.rt));
    setRectRegion(c, gray, 22, c.mem.read<int16_t>(map + 8), c.mem.read<int16_t>(map + 10), c.mem.read<int16_t>(map + 12));
    c.ret(gray);
}
// RgnHandle GetPortVisibleRegion(CGrafPtr, RgnHandle): the port's whole rect, in its own coordinates (nothing here
// covers part of a window): an offscreen port's rect as made, a window's content from its top left corner.
B32_THUNK(_GetPortVisibleRegion) {
    GuestAddr port = c.args.ptr(), region = c.args.ptr();
    int16_t top = c.mem.read<int16_t>(port + 18), left = c.mem.read<int16_t>(port + 20);
    int16_t bottom = c.mem.read<int16_t>(port + 22), right = c.mem.read<int16_t>(port + 24);
    bool offscreen;
    {
        std::lock_guard guard(portsLock);
        offscreen = worldPorts.count(port) != 0;
    }
    if (offscreen) setRectRegion(c, region, top, left, bottom, right);
    else setRectRegion(c, region, 0, 0, int16_t(bottom - top), int16_t(right - left));
    c.ret(region);
}
// void CopyRgn(RgnHandle src, RgnHandle dst)
B32_THUNK(_CopyRgn) {
    GuestAddr src = c.args.ptr(), dst = c.args.ptr();
    std::vector<uint8_t> record = regionRecord(c, regionOf(c, src));
    setRegion(c, dst, record.data(), uint32_t(record.size()));
}
// void OffsetRgn(RgnHandle, short dh, short dv)
B32_THUNK(_OffsetRgn) {
    GuestAddr handle = c.args.ptr();
    int16_t dh = int16_t(c.args.i32()), dv = int16_t(c.args.i32());
    GuestAddr region = regionOf(c, handle);
    if (!region || regionEmpty(c, region)) return;
    std::vector<uint8_t> record = regionRecord(c, region);
    uint8_t *out = nullptr;
    takeRegion(c, handle, b32_region_offset(record.data(), long(record.size()), dh, dv, &out), out);
}
// void InsetRgn(RgnHandle, short dh, short dv)
B32_THUNK(_InsetRgn) {
    GuestAddr handle = c.args.ptr();
    int16_t dh = int16_t(c.args.i32()), dv = int16_t(c.args.i32());
    GuestAddr region = regionOf(c, handle);
    if (!region) return;
    std::vector<uint8_t> record = regionRecord(c, region);
    uint8_t *out = nullptr;
    takeRegion(c, handle, b32_region_inset(record.data(), long(record.size()), dh, dv, &out), out);
}
// void SectRgn(RgnHandle, RgnHandle, RgnHandle out), and the rest of the family
B32_THUNK(_SectRgn) { combineRegions(c, kB32RegionSect); }
B32_THUNK(_UnionRgn) { combineRegions(c, kB32RegionUnion); }
B32_THUNK(_DiffRgn) { combineRegions(c, kB32RegionDiff); }
B32_THUNK(_XorRgn) { combineRegions(c, kB32RegionXor); }
// Boolean PtInRgn(Point, RgnHandle): a Point is { v, h }, v in the low word.
B32_THUNK(_PtInRgn) {
    uint32_t pt = c.args.u32();
    GuestAddr region = regionOf(c, c.args.ptr());
    std::vector<uint8_t> record = regionRecord(c, region);
    c.ret(region && b32_region_contains_point(record.data(), long(record.size()), int16_t(pt >> 16), int16_t(pt)) == 1);
}
// Boolean RectInRgn(const Rect *, RgnHandle): whether any of the rectangle is in the region.
B32_THUNK(_RectInRgn) {
    GuestAddr rect = c.args.ptr(), region = regionOf(c, c.args.ptr());
    std::vector<uint8_t> record = regionRecord(c, region);
    c.ret(region && b32_region_intersects_rect(record.data(), long(record.size()), c.mem.read<int16_t>(rect),
                                               c.mem.read<int16_t>(rect + 2), c.mem.read<int16_t>(rect + 4),
                                               c.mem.read<int16_t>(rect + 6)) == 1);
}
// Boolean EqualRgn(RgnHandle, RgnHandle)
B32_THUNK(_EqualRgn) {
    std::vector<uint8_t> a = regionRecord(c, regionOf(c, c.args.ptr())), b = regionRecord(c, regionOf(c, c.args.ptr()));
    c.ret(b32_region_equal(a.data(), long(a.size()), b.data(), long(b.size())) == 1);
}
// void EmptyRect(Rect *)
B32_THUNK(_EmptyRect) {
    GuestAddr rect = c.args.ptr();
    writeRect(c.rt, rect, 0, 0, 0, 0);
}
// void SetEntryColor(PaletteHandle, short entry, const RGBColor *): the palette
// holds nothing to color.
B32_THUNK(_SetEntryColor) {
    c.args.ptr();
    c.args.i32();
    c.args.ptr();
    c.ret(0);
}
// void SetPortBounds(CGrafPtr, const Rect *)
B32_THUNK(_SetPortBounds) {
    GuestAddr port = c.args.ptr(), rect = c.args.ptr();
    if (port) copyRect(c.rt, port + 18, rect);
}
// Boolean EqualRect(const Rect *, const Rect *)
B32_THUNK(_EqualRect) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr();
    bool equal = true;
    for (int i = 0; i < 8; i++) equal = equal && c.mem.read<uint8_t>(a + i) == c.mem.read<uint8_t>(b + i);
    c.ret(equal);
}
// void FillRect(const Rect *): the port's pixels are the game's business
B32_THUNK(_FillRect) { c.args.ptr(); }

// --- ports a guest makes for itself -------------------------------------------

// CGrafPtr CreateNewPort(void)
B32_THUNK(_CreateNewPort) {
    GuestAddr bounds = c.heap.calloc(1, 8);
    c.ret(newWorldPort(c.rt, 0, bounds));
}
// void DisposePort(CGrafPtr)
B32_THUNK(_DisposePort) { c.args.ptr(); }

// --- the palette and the cursor QuickDraw kept --------------------------------

// PaletteHandle NewPalette(short entries): entries of nothing, behind a handle.
B32_THUNK(_NewPalette) {
    c.args.i32();
    GuestAddr handle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(handle, c.heap.calloc(1, 4));
    c.ret(handle);
}
// void DisposePalette(PaletteHandle)
B32_THUNK(_DisposePalette) { c.args.ptr(); }
// OSStatus QDRegisterNamedPixMapCursor(CFStringRef, PixMapHandle, PixMapHandle)
B32_THUNK(_QDRegisterNamedPixMapCursor) {
    c.args.ptr();
    c.args.ptr();
    c.args.ptr();
    c.ret(0);
}

// OSStatus QDSetNamedPixMapCursor(CFStringRef), QDUnregisterNamedPixMapCursur(CFStringRef) (sic): the
// cursor stays the system's.
B32_THUNK(_QDSetNamedPixMapCursor) {
    c.args.ptr();
    c.ret(0);
}
B32_THUNK(_QDUnregisterNamedPixMapCursur) {
    c.args.ptr();
    c.ret(0);
}

// --- the Display Manager's names for the device -------------------------------

// The one display's Display Manager ID. Not 1: games start a "same display as the last one" check at 1,
// since the IDs of the time never were.
constexpr uint32_t kDisplayID = 0x100;

// OSStatus DMGetDisplayIDByGDevice(GDHandle, DisplayIDType *out, Boolean)
B32_THUNK(_DMGetDisplayIDByGDevice) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    c.args.u32();
    if (out) c.mem.write<uint32_t>(out, kDisplayID);
    c.ret(0);
}

// --- the Display Manager's mode lists ------------------------------------------------------------
// A game asks for the display's modes and is called back with each. The screen is never switched (a game's
// picture is scaled to it), so the list is the resolutions games of the time chose from, and the screen's
// own, each in 16 and 32-bit color at 60 Hz.
namespace {
// One mode's records, laid out as a 32-bit program has them: Displays.h's in their natural alignment, and
// the video driver's (IOMacOSVideo.h, Video.h) packed to two bytes:
//   DMDisplayModeListEntryRec 32: flags 0, switch info 4, resolution info 8, timing info 12, depth block 16,
//                                 version 20, name 24, display info 28
//   VDResolutionInfoRec 30:       previous mode 0, this mode 4, width 8, height 12, refresh rate (Fixed) 16,
//                                 deepest depth mode 20, flags 22
//   VDSwitchInfoRec 16:           depth mode 0, display mode 2, page 6, base address 8
//   DMDepthInfoBlockRec 20:       count 0, depths 4, flags 8
//   DMDepthInfoRec 20:            switch info 0, VPBlock 4, flags 8
//   VPBlock 42:                   row bytes 4, bounds 6, version 14, horizontal and vertical resolution
//                                 22 and 26, pixel type 30, pixel size 32, components 34, component size 36
constexpr uint32_t kEntrySize = 32, kResolutionSize = 32, kSwitchSize = 16, kDepthBlockSize = 20, kDepthSize = 20,
                   kVPBlockSize = 44;
constexpr uint16_t kDepths[] = {16, 32};
constexpr uint32_t kDepthCount = sizeof kDepths / sizeof kDepths[0];
constexpr uint32_t kModeSize = kEntrySize + kResolutionSize + kSwitchSize + kDepthBlockSize +
                               kDepthCount * (kDepthSize + kSwitchSize + kVPBlockSize);
// A list: its count, then each mode's records.
constexpr uint32_t kListHeader = 4;

std::vector<std::pair<uint32_t, uint32_t>> displayModes() {
    std::vector<std::pair<uint32_t, uint32_t>> modes = {{640, 480},   {800, 600},   {1024, 768},  {1152, 864},
                                                        {1280, 960},  {1280, 1024}, {1440, 900},  {1600, 1200},
                                                        {1680, 1050}, {1920, 1080}, {1920, 1200}};
    NSSize screen = NSScreen.mainScreen.frame.size;
    modes.emplace_back(uint32_t(screen.width), uint32_t(screen.height));
    std::sort(modes.begin(), modes.end());
    modes.erase(std::unique(modes.begin(), modes.end()), modes.end());
    return modes;
}

void writeMode(Call &c, GuestAddr at, uint32_t index, uint32_t width, uint32_t height) {
    GuestAddr entry = at, resolution = entry + kEntrySize, modeSwitch = resolution + kResolutionSize,
              block = modeSwitch + kSwitchSize, depths = block + kDepthBlockSize;
    uint32_t mode = 0x80 + index;  // a DisplayModeID
    c.mem.write<uint32_t>(entry + 4, modeSwitch);
    c.mem.write<uint32_t>(entry + 8, resolution);
    c.mem.write<uint32_t>(entry + 16, block);
    c.mem.write<uint32_t>(resolution + 4, mode);
    c.mem.write<uint32_t>(resolution + 8, width);
    c.mem.write<uint32_t>(resolution + 12, height);
    c.mem.write<uint32_t>(resolution + 16, 60u << 16);
    c.mem.write<uint16_t>(resolution + 20, uint16_t(0x80 + kDepthCount - 1));  // the deepest depth mode
    c.mem.write<uint16_t>(modeSwitch + 0, 0x80);
    c.mem.write<uint32_t>(modeSwitch + 2, mode);
    c.mem.write<uint32_t>(block + 0, kDepthCount);
    c.mem.write<uint32_t>(block + 4, depths);
    for (uint32_t d = 0; d < kDepthCount; d++) {
        GuestAddr depth = depths + d * kDepthSize;
        GuestAddr depthSwitch = depths + kDepthCount * kDepthSize + d * (kSwitchSize + kVPBlockSize);
        GuestAddr vp = depthSwitch + kSwitchSize;
        uint16_t bits = kDepths[d];
        c.mem.write<uint32_t>(depth + 0, depthSwitch);
        c.mem.write<uint32_t>(depth + 4, vp);
        c.mem.write<uint16_t>(depthSwitch + 0, uint16_t(0x80 + d));
        c.mem.write<uint32_t>(depthSwitch + 2, mode);
        c.mem.write<uint16_t>(vp + 4, uint16_t(width * bits / 8));
        const int16_t bounds[4] = {0, 0, int16_t(height), int16_t(width)};
        c.mem.writeArray<int16_t>(vp + 6, bounds, 4);
        c.mem.write<uint32_t>(vp + 22, 72u << 16);
        c.mem.write<uint32_t>(vp + 26, 72u << 16);
        c.mem.write<uint16_t>(vp + 30, 16);  // RGBDirect
        c.mem.write<uint16_t>(vp + 32, bits);
        c.mem.write<uint16_t>(vp + 34, 3);
        c.mem.write<uint16_t>(vp + 36, bits == 16 ? 5 : 8);
    }
}
}  // namespace

// OSErr DMNewDisplayModeList(DisplayIDType, UInt32 flags, UInt32 reserved, DMListIndexType *count, DMListType *list)
B32_THUNK(_DMNewDisplayModeList) {
    c.args.u32();
    c.args.u32();
    c.args.u32();
    GuestAddr countOut = c.args.ptr(), listOut = c.args.ptr();
    std::vector<std::pair<uint32_t, uint32_t>> modes = displayModes();
    uint32_t count = uint32_t(modes.size());
    GuestAddr list = c.heap.calloc(1, kListHeader + count * kModeSize);
    c.mem.write<uint32_t>(list, count);
    for (uint32_t i = 0; i < count; i++) writeMode(c, list + kListHeader + i * kModeSize, i, modes[i].first, modes[i].second);
    if (countOut) c.mem.write<uint32_t>(countOut, count);
    if (listOut) c.mem.write<uint32_t>(listOut, list);
    c.ret(0);
}
// OSErr DMGetIndexedDisplayModeFromList(DMListType, DMListIndexType index, UInt32 options,
//                                       DMDisplayModeListIteratorUPP, void *userData): the iterator is called
// with (userData, index, the mode's DMDisplayModeListEntryRec).
B32_THUNK(_DMGetIndexedDisplayModeFromList) {
    GuestAddr list = c.args.ptr();
    uint32_t index = c.args.u32();
    c.args.u32();
    GuestAddr iterator = c.args.ptr(), user = c.args.u32();
    constexpr int32_t kParamErr = -50;
    if (!list || index >= c.mem.read<uint32_t>(list)) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    if (iterator) c.cpu.call(iterator, {user, index, list + kListHeader + index * kModeSize});
    c.ret(0);
}
// OSErr DMDisposeList(DMListType)
B32_THUNK(_DMDisposeList) {
    if (GuestAddr list = c.args.ptr()) c.heap.free(list);
    c.ret(0);
}
// On Mac OS X a UPP is the function itself.
B32_THUNK(_NewDMDisplayModeListIteratorUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_DisposeDMDisplayModeListIteratorUPP) { c.args.ptr(); }

// --- QuickTime's graphics importers ------------------------------------------
// A 'grip' component reads an image file (PNG, JPEG, TIFF, ...) and draws it into a port. Here ImageIO decodes
// it and CoreGraphics draws it, scaled to the importer's bounds, into a GWorld's pixels: 32-bit ones as ARGB
// with the image's alpha unpremultiplied (what QuickTime's copy mode leaves), 16-bit ones as xRGB 1555.

namespace b32 {
bool (*closeComponentHook)(GuestAddr) = nullptr;  // audiounit.mm's CloseComponent asks it first
GuestAddr openMusicComponent(Runtime &rt, uint32_t type);  // qtmusic.mm: tune players and note allocators
bool closeMusicComponent(GuestAddr instance);
}

namespace {

struct Importer {
    NSData *data = nil;            // the file's bytes
    CGImageRef image = nullptr;    // decoded the first time it is needed
    int16_t bounds[4] = {0, 0, 0, 0};  // top, left, bottom, right; the image's own size until set
    bool boundsSet = false;
    GuestAddr port = 0;
};
std::mutex importersLock;
std::unordered_map<GuestAddr, Importer> importers;

Importer *importerFor(GuestAddr instance) {
    auto it = importers.find(instance);
    return it == importers.end() ? nullptr : &it->second;
}

bool decode(Importer &imp) {
    if (imp.image) return true;
    if (!imp.data) return false;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)imp.data, nullptr);
    if (!source) return false;
    imp.image = CGImageSourceCreateImageAtIndex(source, 0, nullptr);
    CFRelease(source);
    if (!imp.image) return false;
    if (!imp.boundsSet) {
        imp.bounds[0] = imp.bounds[1] = 0;
        imp.bounds[2] = int16_t(CGImageGetHeight(imp.image));
        imp.bounds[3] = int16_t(CGImageGetWidth(imp.image));
    }
    return true;
}

void setData(Importer &imp, NSData *data) {
    [imp.data release];
    imp.data = [data retain];
    if (imp.image) CGImageRelease(imp.image);
    imp.image = nullptr;
}

GuestAddr newImporter(Call &c) {
    GuestAddr instance = c.heap.calloc(1, 16);
    std::lock_guard guard(importersLock);
    importers[instance] = {};
    return instance;
}

// QuickTime's pointer data handler ('ptr '), as pyglet opens one to hand an image's bytes to an importer: the
// instance only keeps the PointerDataRefRecord { void *data; Size dataLength; } it was opened with.
std::unordered_map<GuestAddr, std::pair<GuestAddr, uint32_t>> dataHandlers;

const bool importerHookSet = [] {
    b32::closeComponentHook = [](GuestAddr instance) {
        std::lock_guard guard(importersLock);
        if (dataHandlers.erase(instance)) return true;
        Importer *imp = importerFor(instance);
        if (!imp) return b32::closeMusicComponent(instance);
        [imp->data release];
        if (imp->image) CGImageRelease(imp->image);
        importers.erase(instance);
        return true;
    };
    return true;
}();

// Premultiplied ARGB, drawn the destination's size, copied into its pixels where the image is: 32-bit in the
// PixMap's byte order ('BGRA', 'RGBA', 'ABGR', else ARGB), or 16-bit 555 big-endian.
void writePixels(const std::vector<uint8_t> &argb, size_t width, size_t height, uint8_t *pixels, uint32_t rowBytes,
                 int depth, uint32_t order, int top, int left, int bottom, int right) {
    for (int y = std::max(top, 0); y < std::min(bottom, int(height)); y++)
        for (int x = std::max(left, 0); x < std::min(right, int(width)); x++) {
            const uint8_t *s = &argb[(size_t(y) * width + size_t(x)) * 4];
            uint8_t a = s[0], r = s[1], g = s[2], b = s[3];
            if (a && a != 255) {
                r = uint8_t(std::min(255, r * 255 / a));
                g = uint8_t(std::min(255, g * 255 / a));
                b = uint8_t(std::min(255, b * 255 / a));
            }
            if (depth == 32) {
                uint8_t *d = pixels + size_t(y) * rowBytes + size_t(x) * 4;
                if (order == 'BGRA') d[0] = b, d[1] = g, d[2] = r, d[3] = a;
                else if (order == 'RGBA') d[0] = r, d[1] = g, d[2] = b, d[3] = a;
                else if (order == 'ABGR') d[0] = a, d[1] = b, d[2] = g, d[3] = r;
                else d[0] = a, d[1] = r, d[2] = g, d[3] = b;
            } else {
                uint16_t v = uint16_t((r >> 3) << 10 | (g >> 3) << 5 | (b >> 3));
                uint8_t *d = pixels + size_t(y) * rowBytes + size_t(x) * 2;
                d[0] = uint8_t(v >> 8), d[1] = uint8_t(v);
            }
        }
}

constexpr uint32_t kGraphicsImporterType = 'grip';
constexpr int32_t kNoComponentErr = -2000;  // invalidComponentID
constexpr int32_t kParamErr = -50;

}  // namespace

// ComponentInstance OpenDefaultComponent(OSType type, OSType subType): a graphics importer for any image type
// ImageIO reads, and QuickTime Music's tune player and note allocator (qtmusic.mm); no other kind here.
B32_THUNK(_OpenDefaultComponent) {
    uint32_t type = c.args.u32(), subtype = c.args.u32();
    if (GuestAddr music = b32::openMusicComponent(c.rt, type)) return c.ret(music);
    if (type != kGraphicsImporterType) {
        log("OpenDefaultComponent: no '%.4s' '%.4s' component", (char *)&type, (char *)&subtype);
        c.ret(0);
        return;
    }
    c.ret(newImporter(c));
}
#if defined(B32_GUEST_PPC)
// OSErr CloseComponent(ComponentInstance): audiounit.mm has it for i386 (it closes AudioUnits as well).
B32_THUNK(_CloseComponent) {
    GuestAddr instance = c.args.ptr();
    if (b32::closeComponentHook) b32::closeComponentHook(instance);
    c.ret(0);
}
#endif
// OSErr GetGraphicsImporterForDataRef(Handle dataRef, OSType dataRefType, ComponentInstance *): a handle data
// reference ('hndl', a handle that holds the handle of the bytes) or a URL one ('url ', a C string).
B32_THUNK(_GetGraphicsImporterForDataRef) {
    GuestAddr ref = c.args.ptr();
    uint32_t refType = c.args.u32();
    GuestAddr out = c.args.ptr();
    NSData *data = nil;
    GuestAddr block = ref ? c.mem.read<uint32_t>(ref) : 0;
    if (block && refType == 'hndl') {
        GuestAddr dataHandle = c.mem.read<uint32_t>(block);
        GuestAddr bytes = dataHandle ? c.mem.read<uint32_t>(dataHandle) : 0;
        if (bytes) data = [NSData dataWithBytes:c.mem.ptr<char>(bytes) length:c.heap.sizeOf(bytes)];
    } else if (block && refType == 'ptr ') {
        GuestAddr bytes = c.mem.read<uint32_t>(block);
        uint32_t length = c.mem.read<uint32_t>(block + 4);
        if (bytes && length) data = [NSData dataWithBytes:c.mem.ptr<char>(bytes) length:length];
    } else if (block && refType == 'url ') {
        NSString *text = [NSString stringWithUTF8String:c.mem.ptr<char>(block)];
        NSURL *url = text ? [NSURL URLWithString:text] : nil;
        if (url) data = [NSData dataWithContentsOfURL:url];
    }
    if (!data) {
        log("GetGraphicsImporterForDataRef: nothing read from a '%.4s' reference", (char *)&refType);
        if (out) c.mem.write<uint32_t>(out, 0);
        c.ret(uint32_t(kNoComponentErr));
        return;
    }
    GuestAddr instance = newImporter(c);
    {
        std::lock_guard guard(importersLock);
        setData(*importerFor(instance), data);
    }
    if (out) c.mem.write<uint32_t>(out, instance);
    c.ret(0);
}
// OSErr GetGraphicsImporterForFile(const FSSpec *, ComponentInstance *): the file's bytes, as a handle data
// reference's (Nanosaur 2's pictures).
B32_THUNK(_GetGraphicsImporterForFile) {
    std::string path = b32::appkit::specFilePath(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    NSData *data = [NSData dataWithContentsOfFile:@(path.c_str())];
    if (!data) {
        log("GetGraphicsImporterForFile(%s): not read", path.c_str());
        if (out) c.mem.write<uint32_t>(out, 0);
        c.ret(uint32_t(kNoComponentErr));
        return;
    }
    GuestAddr instance = newImporter(c);
    {
        std::lock_guard guard(importersLock);
        setData(*importerFor(instance), data);
    }
    if (out) c.mem.write<uint32_t>(out, instance);
    c.ret(0);
}
// OSErr OpenADataHandler(Handle dataRef, OSType subType, Handle anchor, OSType anchorType, TimeBase, long flags,
// ComponentInstance *out): pointer data references only.
B32_THUNK(_OpenADataHandler) {
    GuestAddr ref = c.args.ptr();
    uint32_t subtype = c.args.u32();
    c.args.ptr();
    c.args.u32();
    c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    GuestAddr block = ref ? c.mem.read<uint32_t>(ref) : 0;
    if (subtype != 'ptr ' || !block) {
        log("OpenADataHandler: no '%.4s' data handler", (char *)&subtype);
        if (out) c.mem.write<uint32_t>(out, 0);
        c.ret(uint32_t(kNoComponentErr));
        return;
    }
    GuestAddr instance = c.heap.calloc(1, 16);
    {
        std::lock_guard guard(importersLock);
        dataHandlers[instance] = {c.mem.read<uint32_t>(block), c.mem.read<uint32_t>(block + 4)};
    }
    if (out) c.mem.write<uint32_t>(out, instance);
    c.ret(0);
}
// ComponentResult DataHSetDataRefExtension(DataHandler, Handle extension, OSType idType): the file name is only a
// hint to the importer's choice, which ImageIO makes from the bytes.
B32_THUNK(_DataHSetDataRefExtension) { c.ret(0); }
// ComponentResult DataHGetDataRef(DataHandler, Handle *dataRef): a new handle holding the same record.
B32_THUNK(_DataHGetDataRef) {
    GuestAddr instance = c.args.ptr(), out = c.args.ptr();
    std::pair<GuestAddr, uint32_t> record;
    {
        std::lock_guard guard(importersLock);
        auto it = dataHandlers.find(instance);
        if (it == dataHandlers.end()) {
            c.ret(uint32_t(kParamErr));
            return;
        }
        record = it->second;
    }
    GuestAddr master = c.heap.calloc(1, 4), block = c.heap.calloc(1, 8);
    c.mem.write<uint32_t>(master, block);
    c.mem.write<uint32_t>(block, record.first);
    c.mem.write<uint32_t>(block + 4, record.second);
    if (out) c.mem.write<uint32_t>(out, master);
    c.ret(0);
}
// ComponentResult GraphicsImportSetDataHandle(GraphicsImportComponent, Handle): the bytes the handle holds now
B32_THUNK(_GraphicsImportSetDataHandle) {
    GuestAddr instance = c.args.ptr(), handle = c.args.ptr();
    GuestAddr bytes = handle ? c.mem.read<uint32_t>(handle) : 0;
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    if (!imp || !bytes) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    setData(*imp, [NSData dataWithBytes:c.mem.ptr<char>(bytes) length:c.heap.sizeOf(bytes)]);
    c.ret(0);
}
// ComponentResult GraphicsImportGetNaturalBounds(GraphicsImportComponent, Rect *)
B32_THUNK(_GraphicsImportGetNaturalBounds) {
    GuestAddr instance = c.args.ptr(), rect = c.args.ptr();
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    if (!imp || !decode(*imp)) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    writeRect(c.rt, rect, 0, 0, int16_t(CGImageGetHeight(imp->image)), int16_t(CGImageGetWidth(imp->image)));
    c.ret(0);
}
// ComponentResult GraphicsImportGetBoundsRect(GraphicsImportComponent, Rect *)
B32_THUNK(_GraphicsImportGetBoundsRect) {
    GuestAddr instance = c.args.ptr(), rect = c.args.ptr();
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    if (!imp || !decode(*imp)) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    writeRect(c.rt, rect, imp->bounds[0], imp->bounds[1], imp->bounds[2], imp->bounds[3]);
    c.ret(0);
}
// ComponentResult GraphicsImportSetBoundsRect(GraphicsImportComponent, const Rect *)
B32_THUNK(_GraphicsImportSetBoundsRect) {
    GuestAddr instance = c.args.ptr(), rect = c.args.ptr();
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    if (!imp || !rect) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    for (int i = 0; i < 4; i++) imp->bounds[i] = c.mem.read<int16_t>(rect + uint32_t(i) * 2);
    imp->boundsSet = true;
    c.ret(0);
}
// ComponentResult GraphicsImportSetGWorld(GraphicsImportComponent, CGrafPtr, GDHandle): 0 is the current port
B32_THUNK(_GraphicsImportSetGWorld) {
    GuestAddr instance = c.args.ptr(), port = c.args.ptr();
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    if (!imp) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    imp->port = port;
    c.ret(0);
}
// ComponentResult GraphicsImportDraw(GraphicsImportComponent)
B32_THUNK(_GraphicsImportDraw) {
    GuestAddr instance = c.args.ptr();
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    b32::appkit::PortPixels px;
    if (!imp || !decode(*imp) || !b32::appkit::portPixels(c.rt, imp->port ? imp->port : currentPort, px) ||
        (px.depth != 32 && px.depth != 16)) {
        log("GraphicsImportDraw: no image or no 16- or 32-bit port to draw it in");
        c.ret(uint32_t(kParamErr));
        return;
    }
    size_t width = size_t(px.right - px.left), height = size_t(px.bottom - px.top);
    // Drawn premultiplied into a buffer the port's size, then copied over the port's pixels where the image is.
    std::vector<uint8_t> argb(width * height * 4, 0);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(argb.data(), width, height, 8, width * 4, rgb,
                                                 uint32_t(kCGImageAlphaPremultipliedFirst) | uint32_t(kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(rgb);
    if (!context) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    int top = imp->bounds[0] - px.top, left = imp->bounds[1] - px.left;
    int bottom = imp->bounds[2] - px.top, right = imp->bounds[3] - px.left;
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextDrawImage(context, CGRectMake(left, CGFloat(height) - bottom, right - left, bottom - top), imp->image);
    CGContextRelease(context);
    // The PixMap's pixelFormat (38): QTNewGWorldFromPtr's 'BGRA', 'RGBA' or 'ABGR'; anything else is ARGB.
    GuestAddr port = imp->port ? imp->port : currentPort;
    GuestAddr pixmapHandle = c.mem.read<uint32_t>(port + 4);
    uint32_t order = pixmapHandle ? c.mem.read<uint32_t>(c.mem.read<uint32_t>(pixmapHandle) + 38) : 0;
    writePixels(argb, width, height, c.mem.ptr<uint8_t>(px.base), px.rowBytes, px.depth, order, top, left, bottom, right);
    c.ret(0);
}
// OSErr DecompressImage(Ptr data, ImageDescriptionHandle, PixMapHandle dst, const Rect *srcRect, const Rect *dstRect,
// short mode, RgnHandle mask): JPEG (or any image ImageIO reads) into a PixMap, scaled to dstRect (or the
// PixMap's bounds). ImageDescription: cType 4, width 32, height 34, dataSize 44; PixMap: baseAddr 0, rowBytes 4
// (flag bits above 0x3fff), bounds 6, pixelSize 32, pixelFormat 38. Nanosaur 2's model and terrain textures.
B32_THUNK(_DecompressImage) {
    GuestAddr data = c.args.ptr(), descHandle = c.args.ptr(), pmHandle = c.args.ptr();
    c.args.ptr();
    GuestAddr dstRect = c.args.ptr();
    GuestAddr desc = descHandle ? c.mem.read<uint32_t>(descHandle) : 0;
    GuestAddr pm = pmHandle ? c.mem.read<uint32_t>(pmHandle) : 0;
    if (!data || !desc || !pm) return c.ret(uint32_t(kParamErr));
    uint32_t size = c.mem.read<uint32_t>(desc + 44);
    if (!size) size = c.heap.sizeOf(data);
    NSData *bytes = [NSData dataWithBytesNoCopy:c.mem.ptr<char>(data) length:size freeWhenDone:NO];
    CGImageSourceRef source = CGImageSourceCreateWithData((CFDataRef)bytes, nullptr);
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, nullptr) : nullptr;
    if (source) CFRelease(source);
    int depth = c.mem.read<int16_t>(pm + 32);
    if (!image || (depth != 32 && depth != 16)) {
        log("DecompressImage: '%.4s' not decoded, or a %d-bit destination", c.mem.ptr<char>(desc + 4), depth);
        if (image) CGImageRelease(image);
        return c.ret(uint32_t(-8960));  // codecErr
    }
    int pmTop = c.mem.read<int16_t>(pm + 6), pmLeft = c.mem.read<int16_t>(pm + 8);
    int pmBottom = c.mem.read<int16_t>(pm + 10), pmRight = c.mem.read<int16_t>(pm + 12);
    size_t width = size_t(pmRight - pmLeft), height = size_t(pmBottom - pmTop);
    int top = 0, left = 0, bottom = int(height), right = int(width);
    if (dstRect) {
        top = c.mem.read<int16_t>(dstRect) - pmTop, left = c.mem.read<int16_t>(dstRect + 2) - pmLeft;
        bottom = c.mem.read<int16_t>(dstRect + 4) - pmTop, right = c.mem.read<int16_t>(dstRect + 6) - pmLeft;
    }
    std::vector<uint8_t> argb(width * height * 4, 0);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(argb.data(), width, height, 8, width * 4, rgb,
                                                 uint32_t(kCGImageAlphaPremultipliedFirst) | uint32_t(kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(rgb);
    if (context) {
        CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
        CGContextSetBlendMode(context, kCGBlendModeCopy);
        CGContextDrawImage(context, CGRectMake(left, CGFloat(height) - bottom, right - left, bottom - top), image);
        CGContextRelease(context);
    }
    CGImageRelease(image);
    uint32_t rowBytes = c.mem.read<uint16_t>(pm + 4) & 0x3fff;
    writePixels(argb, width, height, c.mem.ptr<uint8_t>(c.mem.read<uint32_t>(pm)), rowBytes, depth,
                c.mem.read<uint32_t>(pm + 38), top, left, bottom, right);
    c.ret(0);
}
B32_THUNK(_GraphicsImportSetQuality) { c.ret(0); }

// --- NSQuickDrawView's port and CopyBits ----------------------------------------------------------------------
// A view's port (-[NSQuickDrawView qdPort]) has 32-bit pixels of the guest's own, the view's size, which the guest
// draws into or CopyBits copies into (Allegro 4's windowed driver: Pyjamarama), shown as the view's layer after each
// copy and QDFlushPortBuffer. Pixels are the guest's: 32-bit xRGB in the guest's byte order.

#include "core/objc/Bridge.h"
#include "core/objc/Dispatch.h"

#include <objc/runtime.h>

namespace {

struct ViewPort {
    NSView *view;
    GuestAddr base;
    uint32_t width, height, rowBytes;
};
std::mutex viewPortsLock;
std::unordered_map<GuestAddr, ViewPort> viewPorts;        // port -> its view and pixels
std::unordered_map<void *, GuestAddr> portOfView;          // NSView * -> port
std::unordered_map<GuestAddr, std::atomic<bool> *> showPending;  // port -> a layer update already queued

bool isQuickDrawView(id receiver) {
    static Class quickDrawView = objc_getClass("NSQuickDrawView");
    return quickDrawView && !object_isClass(receiver) && [receiver isKindOfClass:quickDrawView];
}

GuestAddr viewPortOf(Runtime &rt, NSView *view) {
    std::lock_guard guard(viewPortsLock);
    if (auto it = portOfView.find((__bridge void *)view); it != portOfView.end()) return it->second;
    NSSize size = view.bounds.size;
    if (size.width < 1 || size.height < 1) size = view.window.contentView.bounds.size;
    uint32_t width = std::max<uint32_t>(1, uint32_t(size.width)), height = std::max<uint32_t>(1, uint32_t(size.height));
    uint32_t rowBytes = width * 4;
    GuestAddr base = rt.heap().calloc(height, rowBytes);
    GuestAddr bounds = rt.heap().calloc(1, 8);
    writeRect(rt, bounds, 0, 0, int16_t(height), int16_t(width));
    GuestAddr port = newWorldPort(rt, newPixMapHandle(rt, base, rowBytes, bounds, 32), bounds);
    viewPorts[port] = {view, base, width, height, rowBytes};
    portOfView[(__bridge void *)view] = port;
    showPending[port] = new std::atomic<bool>(false);
    [view retain];
    log("NSQuickDrawView port 0x%08x: %ux%u", port, width, height);
    return port;
}

// The port whose pixels start at base, or 0.
GuestAddr viewPortWithBase(GuestAddr base) {
    std::lock_guard guard(viewPortsLock);
    for (auto &[port, vp] : viewPorts)
        if (vp.base == base) return port;
    return 0;
}

// Puts a view port's pixels in its view, on the main thread; one update queued at a time.
void showViewPort(Runtime &rt, GuestAddr port) {
    ViewPort vp;
    std::atomic<bool> *pending;
    {
        std::lock_guard guard(viewPortsLock);
        auto it = viewPorts.find(port);
        if (it == viewPorts.end()) return;
        vp = it->second;
        pending = showPending[port];
    }
    if (pending->exchange(true)) return;
    GuestMemory *mem = &rt.mem();
    dispatch_async(dispatch_get_main_queue(), ^{
        pending->store(false);
        size_t bytes = size_t(vp.rowBytes) * vp.height;
        CFDataRef data = CFDataCreate(nullptr, mem->ptr<UInt8>(vp.base), CFIndex(bytes));
        CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
#if defined(B32_GUEST_BIG_ENDIAN)
        CGBitmapInfo info = kCGBitmapByteOrder32Big | CGBitmapInfo(kCGImageAlphaNoneSkipFirst);
#else
        CGBitmapInfo info = kCGBitmapByteOrder32Little | CGBitmapInfo(kCGImageAlphaNoneSkipFirst);
#endif
        CGImageRef image = CGImageCreate(vp.width, vp.height, 8, 32, vp.rowBytes, space, info, provider, nullptr, false,
                                         kCGRenderingIntentDefault);
        vp.view.wantsLayer = YES;
        vp.view.layer.contentsGravity = kCAGravityResize;
        vp.view.layer.magnificationFilter = kCAFilterNearest;
        vp.view.layer.contents = (__bridge id)image;
        CGImageRelease(image);
        CGColorSpaceRelease(space);
        CGDataProviderRelease(provider);
        CFRelease(data);
    });
}

// A BitMap or PixMap as CopyBits is given it: baseAddr 0, rowBytes 4 (top bit: a PixMap), bounds 6, and in a PixMap
// pixelSize 32, pmTable 42.
struct Bits {
    GuestAddr base;
    uint32_t rowBytes;
    int16_t top, left, bottom, right;
    int depth;
    GuestAddr table;  // CTabHandle of an indexed PixMap
};
Bits readBits(GuestMemory &mem, GuestAddr map) {
    Bits b{};
    b.base = mem.read<uint32_t>(map);
    uint16_t rb = mem.read<uint16_t>(map + 4);
    b.rowBytes = rb & 0x3fff;
    b.top = mem.read<int16_t>(map + 6);
    b.left = mem.read<int16_t>(map + 8);
    b.bottom = mem.read<int16_t>(map + 10);
    b.right = mem.read<int16_t>(map + 12);
    b.depth = (rb & 0x8000) ? mem.read<int16_t>(map + 32) : 1;
    b.table = (rb & 0x8000) ? mem.read<uint32_t>(map + 42) : 0;
    return b;
}

// One pixel as 0x00RRGGBB.
uint32_t readPixel(GuestMemory &mem, const Bits &b, const uint32_t *palette, int x, int y) {
    GuestAddr row = b.base + uint32_t(y - b.top) * b.rowBytes;
    int dx = x - b.left;
    switch (b.depth) {
    case 32: return mem.read<uint32_t>(row + uint32_t(dx) * 4) & 0xFFFFFF;
    case 16: {
        uint16_t p = mem.read<uint16_t>(row + uint32_t(dx) * 2);
        uint32_t r = (p >> 10) & 31, g = (p >> 5) & 31, bl = p & 31;
        return (r << 19 | r << 14) & 0xFF0000 | (g << 11 | g << 6) & 0xFF00 | (bl << 3 | bl >> 2);
    }
    case 8: return palette[mem.read<uint8_t>(row + uint32_t(dx))];
    case 1: return (mem.read<uint8_t>(row + uint32_t(dx) / 8) >> (7 - dx % 8)) & 1 ? 0 : 0xFFFFFF;
    default: return 0;
    }
}
void writePixel(GuestMemory &mem, const Bits &b, int x, int y, uint32_t rgb) {
    GuestAddr row = b.base + uint32_t(y - b.top) * b.rowBytes;
    int dx = x - b.left;
    switch (b.depth) {
    case 32: mem.write<uint32_t>(row + uint32_t(dx) * 4, rgb); break;
    case 16:
        mem.write<uint16_t>(row + uint32_t(dx) * 2,
                            uint16_t((rgb >> 9 & 0x7C00) | (rgb >> 6 & 0x03E0) | (rgb >> 3 & 0x001F)));
        break;
    default: break;
    }
}

}  // namespace

B32_OVERRIDE_WHEN(isQuickDrawView, "qdPort") { o.c.ret(viewPortOf(o.c.rt, (NSView *)o.receiver)); }

// OSErr LockPortBits(GrafPtr), UnlockPortBits(GrafPtr): the pixels never move.
B32_THUNK(_LockPortBits) { c.args.ptr(); c.ret(0); }
B32_THUNK(_UnlockPortBits) { c.args.ptr(); c.ret(0); }
// const BitMap *GetPortBitMapForCopyBits(CGrafPtr): the port's PixMap itself.
B32_THUNK(_GetPortBitMapForCopyBits) {
    GuestAddr handle = c.mem.read<uint32_t>(c.args.ptr() + 4);
    if (handle == b32::appkit::screenPixMap(c.rt)) b32::appkit::screenFramebuffer(c.rt);  // a window's port
    c.ret(c.mem.read<uint32_t>(handle));
}
// void GetQDGlobalsScreenBits(BitMap *): the screen's PixMap, as a BitMap { baseAddr, rowBytes, bounds }.
B32_THUNK(_GetQDGlobalsScreenBits) {
    GuestAddr out = c.args.ptr();
    b32::appkit::screenFramebuffer(c.rt);
    GuestAddr map = c.mem.read<uint32_t>(b32::appkit::screenPixMap(c.rt));
    for (uint32_t i = 0; i < 14; i++) c.mem.write<uint8_t>(out + i, c.mem.read<uint8_t>(map + i));
}
// Boolean QDDone(GrafPtr): drawing here is done when the call returns.
B32_THUNK(_QDDone) { c.args.ptr(); c.ret(1); }

// void CopyBits(const BitMap *src, const BitMap *dst, const Rect *srcRect, const Rect *dstRect, short mode,
// RgnHandle mask): a plain copy, scaled to the destination rect, between 1-, 8- (through the colour table), 16- and
// 32-bit maps; the mode and mask are left out. Into a view's port, the view is shown afterwards.
B32_THUNK(_CopyBits) {
    GuestAddr srcMap = c.args.ptr(), dstMap = c.args.ptr(), srcRect = c.args.ptr(), dstRect = c.args.ptr();
    c.args.i32();
    c.args.ptr();
    Bits src = readBits(c.mem, srcMap), dst = readBits(c.mem, dstMap);
    auto rectAt = [&](GuestAddr r, int16_t v[4]) {
        for (int i = 0; i < 4; i++) v[i] = c.mem.read<int16_t>(r + uint32_t(i) * 2);
    };
    int16_t s[4], d[4];  // top, left, bottom, right
    rectAt(srcRect, s);
    rectAt(dstRect, d);
    int sw = s[3] - s[1], sh = s[2] - s[0], dw = d[3] - d[1], dh = d[2] - d[0];
    if (sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0 || !src.base || !dst.base) return;
    uint32_t palette[256] = {};
    if (src.depth == 8 && src.table) {
        GuestAddr table = c.mem.read<uint32_t>(src.table);
        int count = std::min(255, int(c.mem.read<int16_t>(table + 6))) + 1;
        for (int i = 0; i < count; i++) {
            GuestAddr spec = table + 8 + uint32_t(i) * 8;
            int index = c.mem.read<int16_t>(spec) & 0xFF;
            palette[index] = uint32_t(c.mem.read<uint16_t>(spec + 2) >> 8) << 16 |
                             uint32_t(c.mem.read<uint16_t>(spec + 4) >> 8) << 8 | (c.mem.read<uint16_t>(spec + 6) >> 8);
        }
    }
    bool sameSize = sw == dw && sh == dh;
    for (int y = d[0]; y < d[2]; y++) {
        if (y < dst.top || y >= dst.bottom) continue;
        int sy = s[0] + (sameSize ? y - d[0] : (y - d[0]) * sh / dh);
        if (sy < src.top || sy >= src.bottom) continue;
        if (sameSize && src.depth == dst.depth && src.depth >= 8) {
            // A row at a time: the bytes as they are.
            int x0 = std::max<int>(d[1], dst.left), x1 = std::min<int>(d[3], dst.right);
            int sx0 = s[1] + (x0 - d[1]);
            int lo = std::max(sx0, int(src.left)), shift = lo - sx0;
            int n = std::min(x1 - x0 - shift, int(src.right) - lo);
            if (n <= 0) continue;
            uint32_t bpp = uint32_t(src.depth) / 8;
            std::memmove(c.mem.ptr<uint8_t>(dst.base + uint32_t(y - dst.top) * dst.rowBytes + uint32_t(x0 + shift - dst.left) * bpp),
                         c.mem.ptr<uint8_t>(src.base + uint32_t(sy - src.top) * src.rowBytes + uint32_t(lo - src.left) * bpp),
                         size_t(n) * bpp);
            continue;
        }
        for (int x = d[1]; x < d[3]; x++) {
            if (x < dst.left || x >= dst.right) continue;
            int sx = s[1] + (sameSize ? x - d[1] : (x - d[1]) * sw / dw);
            if (sx < src.left || sx >= src.right) continue;
            writePixel(c.mem, dst, x, y, readPixel(c.mem, src, palette, sx, sy));
        }
    }
    if (GuestAddr port = viewPortWithBase(dst.base)) showViewPort(c.rt, port);
    else if (dst.base == c.mem.read<uint32_t>(c.mem.read<uint32_t>(b32::appkit::screenPixMap(c.rt)))) b32::appkit::showCarbonWindows(c.rt);
}

void showViewPortIfAny(Runtime &rt, GuestAddr port) {
    if (!b32::appkit::showCarbonWindowPort(rt, port)) showViewPort(rt, port);
}
