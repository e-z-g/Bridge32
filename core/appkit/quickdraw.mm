// QuickDraw's graphics model: the screen's GDevice, offscreen GWorlds with
// pixel buffers of the guest's own memory, and the current port and device.
// Most drawing calls are no-ops — the games that come here draw their own
// pixels into the buffers (a texture, a cursor) or draw through OpenGL — but the
// structures they walk have to be there, in the guest's memory and byte order.
// What a game draws text with is real: a port's pen, colors and font, EraseRect,
// and the text itself (ATSUDrawText, in ats.mm), into a GWorld's pixels.

#include "core/appkit/moviewriter.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/Fonts.h"
#include "core/appkit/QuickDraw.h"
#include "core/appkit/graphicsexport.h"
#include "core/graphite-bridge/Graphite.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <map>
#include <CoreText/CoreText.h>
#include <ImageIO/ImageIO.h>

#include <algorithm>
#include <iterator>
#include <cmath>
#include <cstdlib>
#include <atomic>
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
// A colour table copied into a new handle (CTab: ctSeed, ctFlags, ctSize, then 8 bytes an entry).
GuestAddr copyColorTable(Runtime &rt, GuestAddr tableHandle) {
    GuestAddr table = tableHandle ? rt.mem().read<uint32_t>(tableHandle) : 0;
    if (!table) return 0;
    uint32_t size = 8 + (uint32_t(rt.mem().read<int16_t>(table + 6) & 0xFF) + 1) * 8;
    GuestAddr handle = rt.heap().alloc(4), copy = rt.heap().calloc(1, size);
    for (uint32_t i = 0; i < size; i++) rt.mem().write<uint8_t>(copy + i, rt.mem().read<uint8_t>(table + i));
    rt.mem().write<uint32_t>(handle, copy);
    return handle;
}
// The standard colour table of an indexed depth, as QuickDraw's default ones: for 8 bits the 6 x 6 x 6 cube from
// white down, then ramps of red, green, blue and grey (the cube's levels left out) and black (carbon_files.mm's
// GetCTable gives the same); for fewer bits a grey ramp from white to black.
GuestAddr standardColorTable(Runtime &rt, int depth) {
    std::vector<uint32_t> colours;  // 0xRRGGBB
    if (depth == 8) {
        const uint8_t cube[6] = {0xFF, 0xCC, 0x99, 0x66, 0x33, 0x00};
        for (int r = 0; r < 6; r++)
            for (int g = 0; g < 6; g++)
                for (int b = 0; b < 6; b++)
                    if (r < 5 || g < 5 || b < 5) colours.push_back(uint32_t(cube[r]) << 16 | uint32_t(cube[g]) << 8 | cube[b]);
        const uint8_t ramp[10] = {0xEE, 0xDD, 0xBB, 0xAA, 0x88, 0x77, 0x55, 0x44, 0x22, 0x11};
        for (int channel = 0; channel < 4; channel++)
            for (uint8_t level : ramp)
                colours.push_back((channel == 0 || channel == 3 ? uint32_t(level) << 16 : 0) | (channel == 1 || channel == 3 ? uint32_t(level) << 8 : 0) |
                                  (channel == 2 || channel == 3 ? level : 0));
        colours.push_back(0);
    } else {
        int n = 1 << depth;
        for (int i = 0; i < n; i++) {
            uint32_t v = uint32_t(255 - i * 255 / (n - 1));
            colours.push_back(v << 16 | v << 8 | v);
        }
    }
    GuestAddr handle = rt.heap().alloc(4), table = rt.heap().calloc(1, 8 + uint32_t(colours.size()) * 8);
    rt.mem().write<uint32_t>(table, uint32_t(depth));
    rt.mem().write<uint16_t>(table + 6, uint16_t(colours.size() - 1));
    for (size_t i = 0; i < colours.size(); i++) {
        GuestAddr spec = table + 8 + uint32_t(i) * 8;
        rt.mem().write<uint16_t>(spec, uint16_t(i));
        for (int k = 0; k < 3; k++) {
            uint16_t v = uint16_t((colours[i] >> (16 - 8 * k)) & 0xFF);
            rt.mem().write<uint16_t>(spec + 2 + uint32_t(k) * 2, uint16_t(v << 8 | v));
        }
    }
    rt.mem().write<uint32_t>(handle, table);
    return handle;
}

GuestAddr newPixMapHandle(Runtime &rt, GuestAddr base, uint32_t rowBytes, GuestAddr bounds, int16_t depth, GuestAddr ctab = 0) {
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
    // An indexed PixMap (8 bits or fewer): pixelType 0, one component of the depth, and a real colour table, a copy
    // of the one the program gave or the depth's standard one.
    if (depth <= 8) {
        rt.mem().write<int16_t>(map + 30, 0);
        rt.mem().write<int16_t>(map + 34, 1);
        rt.mem().write<int16_t>(map + 36, depth);
        GuestAddr own = ctab ? copyColorTable(rt, ctab) : 0;
        rt.mem().write<uint32_t>(map + 42, own ? own : standardColorTable(rt, depth));
    }
    return handle;
}

// --- the screen's one device ------------------------------------------------

// GDevice (Quickdraw.h): gdType 4, gdFlags 20, gdPMap 22, gdNextGD 30, gdRect 34;
// 64 bytes behind a handle.
// The screen's, a window's and a view port's 32-bit pixels are in the host's order for an i386 program (BGRx, shown
// as they are), so their PixMaps say 'BGRA'; a PowerPC program's are xRGB in its own order, as a GWorld's are.
void markHostOrder(Runtime &rt, GuestAddr pixmapHandle) {
#if !defined(B32_GUEST_BIG_ENDIAN)
    rt.mem().write<uint32_t>(rt.mem().read<uint32_t>(pixmapHandle) + 38, b32::appkit::kPixelFormatBGRA);
#else
    (void)rt, (void)pixmapHandle;
#endif
}
GuestAddr screenDeviceHandle(Runtime &rt) {
    static GuestAddr deviceHandle = 0;
    if (deviceHandle) return deviceHandle;
    NSScreen *screen = NSScreen.mainScreen;
    int16_t width = int16_t(screen.frame.size.width), height = int16_t(screen.frame.size.height);
    // B32_DISPLAY_MODE=WxH: the program starts with that display mode emulated, as if the screen had been switched to
    // it before (a CD game of the time takes the screen as it finds it: the ClueFinders' Toy Store Adventure made
    // windows the size of 1440 x 900 and drew its 640 x 480 in a corner). The device's rectangles are that size.
    int modeWidth = 0, modeHeight = 0;
    if (const char *mode = getenv("B32_DISPLAY_MODE"); mode && sscanf(mode, "%dx%d", &modeWidth, &modeHeight) == 2 &&
        modeWidth > 0 && modeHeight > 0 && (modeWidth != width || modeHeight != height)) {
        b32::appkit::setEmulatedDisplayMode(modeWidth, modeHeight);
        b32::appkit::setRequestedDisplaySize(modeWidth, modeHeight);
        width = int16_t(modeWidth);
        height = int16_t(modeHeight);
    }

    GuestAddr pixmapBounds = rt.heap().alloc(8);
    writeRect(rt, pixmapBounds, 0, 0, height, width);
    GuestAddr pixmapHandle = newPixMapHandle(rt, 0, uint32_t(width) * 4, pixmapBounds, 32);
    markHostOrder(rt, pixmapHandle);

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
// Each offscreen port's own GDevice, as a GWorld has (GetGWorldDevice): its gdPMap the port's PixMap, its gdRect the
// bounds. A program may put another PixMap into it (Director's IMLLib swaps its own into the GWorld's device while it
// draws, and back after); with the screen's device handed out in its place, that PixMap became every window's.
std::unordered_map<GuestAddr, GuestAddr> worldDevices;
// The GWorlds made at depth 0, whose port and PixMap start at (0,0) (NewGWorld), for UpdateGWorld.
std::unordered_set<GuestAddr> rootedWorlds;
// The pixels NewGWorld and UpdateGWorld allocated for each GWorld, freed by DisposeGWorld and when UpdateGWorld makes
// new ones (a GWorld from NewGWorldFromPtr draws into the caller's buffer, which stays the caller's). 2299, a REALbasic
// game, makes and disposes a 610 x 336 GWorld for each window update, and ran out of guest heap in seconds.
std::unordered_map<GuestAddr, GuestAddr> worldPixels;

// A rect region's handle (rgnSize 10, rgnBBox).
GuestAddr newRectRegion(Runtime &rt, int16_t top, int16_t left, int16_t bottom, int16_t right) {
    GuestAddr handle = rt.heap().alloc(4), region = rt.heap().calloc(1, 10);
    rt.mem().write<uint16_t>(region, 10);
    writeRect(rt, region + 2, top, left, bottom, right);
    rt.mem().write<uint32_t>(handle, region);
    return handle;
}
// A CGrafPort (QuickDraw.h's layout) over a PixMap, its portRect the bounds, with a visRgn of its rect and a clipRgn
// of the whole plane, as OpenCPort left them.
GuestAddr newWorldPort(Runtime &rt, GuestAddr pixmapHandle, GuestAddr bounds) {
    using namespace b32::appkit;
    GuestAddr port = rt.heap().calloc(1, kPortSize);
    rt.mem().write<uint32_t>(port + kPortPixMap, pixmapHandle);
    rt.mem().write<uint16_t>(port + kPortVersion, 0xC000);
    copyRect(rt, port + kPortRect, bounds);
    rt.mem().write<uint32_t>(port + kPortVisRgn, newRectRegion(rt, rt.mem().read<int16_t>(bounds), rt.mem().read<int16_t>(bounds + 2),
                                                               rt.mem().read<int16_t>(bounds + 4), rt.mem().read<int16_t>(bounds + 6)));
    rt.mem().write<uint32_t>(port + kPortClipRgn, newRectRegion(rt, -32767, -32767, 32767, 32767));
    // GDevice (Quickdraw.h): gdType 4 (clutType 0 for an indexed PixMap, directType 2), gdFlags 20 (gdDevType, colour,
    // and noDriver, 14: an offscreen device), gdPMap 22, gdRect 34; 64 bytes behind a handle.
    GuestAddr map = pixmapHandle ? rt.mem().read<uint32_t>(pixmapHandle) : 0;
    int16_t depth = map ? rt.mem().read<int16_t>(map + 32) : 32;
    GuestAddr device = rt.heap().calloc(1, 64), deviceHandle = rt.heap().alloc(4);
    rt.mem().write<uint32_t>(deviceHandle, device);
    rt.mem().write<int16_t>(device + 4, depth > 8 ? 2 : 0);
    rt.mem().write<int16_t>(device + 20, int16_t(1 << 14 | 1));
    rt.mem().write<uint32_t>(device + 22, pixmapHandle);
    copyRect(rt, device + 34, bounds);
    std::lock_guard guard(portsLock);
    worldDevices[port] = deviceHandle;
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
void setMainDeviceRect(Runtime &rt, int width, int height) {
    if (width <= 0 || height <= 0) {
        width = int(NSScreen.mainScreen.frame.size.width);
        height = int(NSScreen.mainScreen.frame.size.height);
    }
    GuestAddr device = rt.mem().read<uint32_t>(screenDeviceHandle(rt));
    writeRect(rt, device + 34, 0, 0, int16_t(height), int16_t(width));
    // and its PixMap's bounds (at 6), which GetPixBounds gives and Word Challenge Extreme sizes its window from; the
    // row bytes stay the screen's, the pixels being the screen's still.
    GuestAddr pixmap = rt.mem().read<uint32_t>(rt.mem().read<uint32_t>(device + 22));
    writeRect(rt, pixmap + 6, 0, 0, int16_t(height), int16_t(width));
}
}  // namespace b32::appkit

namespace b32::appkit {

GuestAddr currentQuickDrawPort() { return currentPort; }

bool portPixels(Runtime &rt, GuestAddr port, PortPixels &out) {
    {
        std::lock_guard guard(portsLock);
        if (!worldPorts.count(port)) return false;
    }
    GuestAddr handle = rt.mem().read<uint32_t>(port + kPortPixMap);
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
void editPortState(GuestAddr port, const std::function<void(PortState &)> &change) {
    std::lock_guard guard(portsLock);
    change(stateOf(port));
}
bool isWorldPort(GuestAddr port) {
    std::lock_guard guard(portsLock);
    return worldPorts.count(port) != 0;
}

}  // namespace b32::appkit

namespace {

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
namespace {
GuestAddr qdThePort = 0;  // the program's qd.thePort, InitGraf's argument
}
namespace b32::appkit {
// The current port changed (SetPort, SetGWorld): kept here and in the program's qd.thePort, which a classic program
// reads directly (Cythera copies to "the current port" through it).
void setCurrentPort(Runtime &rt, GuestAddr port) {
    currentPort = port;
    if (qdThePort && port) rt.mem().write<uint32_t>(qdThePort, port);
}
}  // namespace b32::appkit
B32_THUNK(_InitGraf) {
    GuestAddr port = c.args.ptr();
    qdThePort = port;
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
// void ScreenRes(short *scrnHRes, short *scrnVRes): 72 dots an inch each way, as the screen's PixMap says (Sveerz).
B32_THUNK(_ScreenRes) {
    GuestAddr h = c.args.ptr(), v = c.args.ptr();
    if (h) c.mem.write<int16_t>(h, 72);
    if (v) c.mem.write<int16_t>(v, 72);
}
// OSErr SetDepth(GDHandle, short depth, short whichFlags, short flags): a program asking for the screen's depth (Gold
// Miner Joe, 32 bits); the screen is the host's, drawn into through the program's own windows, and is left as it is.
B32_THUNK(_SetDepth) {
    c.args.ptr();
    c.args.u32();
    c.args.u32();
    c.args.u32();
    c.ret(0);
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
// void DisposeCCursor(CCrsrHandle), and DisposeCCrsr, its older name: one from GetCCursor (Turing Time's toolbar).
namespace {
void disposeColorCursor(Call &c) {
    GuestAddr handle = c.args.ptr();
    if (!handle) return;
    c.heap.free(c.mem.read<uint32_t>(handle));
    c.heap.free(handle);
}
}  // namespace
B32_THUNK(_DisposeCCursor) { disposeColorCursor(c); }
B32_THUNK(_DisposeCCrsr) { disposeColorCursor(c); }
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
namespace b32::appkit {
GuestAddr wmgrPort(Runtime &rt) { return windowManagerPort(rt); }
GuestAddr wmgrDrawingFor = 0;  // the window whose definition draws in the Window Manager port now (classic)
}  // namespace b32::appkit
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
    if (port) b32::appkit::setCurrentPort(c.rt, port);
    if (device) currentDevice = device;
}
// void GetPortBounds(CGrafPtr port, Rect *out): the port's own rect, where it
// was laid out. A window's port is served in carbon_ui.mm, with its live bounds.
// PixMapHandle GetPortPixMap(CGrafPtr port)
B32_THUNK(_GetPortPixMap) {
    GuestAddr port = c.args.ptr();
    b32::appkit::syncWindowPort(c.rt, port);
    c.ret(c.mem.read<uint32_t>(port + b32::appkit::kPortPixMap));
}

// Boolean IsPortColor(CGrafPtr): every port here is a colour port (a CGrafPort, its portVersion's top bits set).
B32_THUNK(_IsPortColor) {
    c.args.ptr();
    c.ret(1);
}
// PixMapHandle NewPixMap(void): a PixMap with no pixels and empty bounds at the screen's depth, as NewGWorld makes
// them (Director's Font Xtra keeps one in its text records).
B32_THUNK(_NewPixMap) {
    GuestAddr screen = c.mem.read<uint32_t>(b32::appkit::screenPixMap(c.rt));
    int16_t depth = c.mem.read<int16_t>(screen + 32);
    GuestAddr bounds = c.heap.calloc(1, 8);
    c.ret(newPixMapHandle(c.rt, 0, 0, bounds, depth ? depth : 32));
}
// void DisposePixMap(PixMapHandle): left allocated.
B32_THUNK(_DisposePixMap) { c.args.ptr(); }
// void SetPortPix(PixMapHandle): the current port's PixMap replaced.
B32_THUNK(_SetPortPix) {
    GuestAddr pixmap = c.args.ptr();
    if (GuestAddr port = b32::appkit::currentQuickDrawPort()) c.mem.write<uint32_t>(port + b32::appkit::kPortPixMap, pixmap);
}
// void SetPortVisibleRegion(CGrafPtr, RgnHandle): a port's visible region is its whole rect (GetPortVisibleRegion).
B32_THUNK(_SetPortVisibleRegion) {
    c.args.ptr();
    c.args.ptr();
}
// void DisposeCTable(CTabHandle): left allocated (a PixMap's own table may still be pointed to).
B32_THUNK(_DisposeCTable) { c.args.ptr(); }
// long GetCTSeed(void): a new colour-table seed each call, above QuickDraw's own (1023, Quickdraw.h's minSeed).
B32_THUNK(_GetCTSeed) {
    static std::atomic<uint32_t> seed{4096};
    c.ret(seed++);
}
// void MakeITable(CTabHandle, ITabHandle, short res): colours are matched without inverse tables.
B32_THUNK(_MakeITable) {
    c.args.ptr();
    c.args.ptr();
    c.args.i32();
}
// void GetPen(Point *): the current port's pen location, { v, h }.
B32_THUNK(_GetPen) {
    GuestAddr out = c.args.ptr();
    b32::appkit::PortState st = b32::appkit::portState(b32::appkit::currentQuickDrawPort());
    if (out) {
        c.mem.write<int16_t>(out, st.penV);
        c.mem.write<int16_t>(out + 2, st.penH);
    }
}
// OSErr QDError(void): the result of the last QuickDraw call, noErr here, where a failing call reports its own result.
// Super Nisqually checks it after each drawing call of each frame.
B32_THUNK(_QDError) { c.ret(0); }
// QDErr NewGWorld(GWorldPtr *out, short depth, Rect *bounds, CTabHandle, GDHandle, GWorldFlags)
B32_THUNK(_NewGWorld) {
    GuestAddr out = c.args.ptr();
    int16_t depth = c.args.i32();
    const int16_t requested = depth;
    GuestAddr bounds = c.args.ptr();
    GuestAddr ctab = c.args.ptr();
    c.args.ptr();
    uint32_t flags = c.args.u32();
    // 0 is the screen's depth, and 24 is held as 32 bits a pixel: Rats and Spears makes 24-bit GWorlds and writes four
    // bytes a pixel into them, and with three its fill of one ran past its end into a window record.
    if (depth == 0 || depth == 24) depth = 32;
    int16_t rect[4];
    for (int i = 0; i < 4; i++) rect[i] = c.mem.read<int16_t>(bounds + uint32_t(i) * 2);
    uint32_t width = uint32_t(rect[3] - rect[1]), height = uint32_t(rect[2] - rect[0]);
    uint32_t bytes = (width * uint32_t(depth) + 31) / 32 * 4;  // long-aligned rows
    // 16- and 32-bit rows 16 bytes longer than their pixels, 16-byte aligned: Rats and Spears never asks a GWorld's
    // rowBytes and takes each row as 16 bytes past its pixels (4 more pixels at 32 bits, 8 at 16).
    if (depth >= 16) bytes = (bytes + 15) / 16 * 16 + 16;
    GuestAddr buffer = c.heap.calloc(std::max<uint32_t>(height, 1), std::max<uint32_t>(bytes, 4));
    // At depth 0, boundsRect is in global coordinates (the screens it crosses give the depth), and the port, its
    // PixMap and its device are given its size with the top-left at (0,0) (QuickDraw's GWorld.a, NewGWorld: "The
    // port's portRect is set to the same size as boundsRect with the topLeft coordinates set to (0,0)", which
    // systemless applies at depth 0). The Flash Asset Xtra of Director 8.5 makes its sprite's GWorld at the
    // sprite's place on the stage, clips its drawing to 0 through the width and indexes pixels from -bounds.left:
    // with Super Sleuth's sprite at {68,30} it filled each row from 30 pixels before the buffer, over its own heap.
    // At any other depth boundsRect is "the boundary rectangle and port rectangle for the offscreen pixel map"
    // (QuickDraw Reference, NewGWorld): REALbasic makes each control's 16-bit GWorld at the control's place in the
    // window and paints its background there in window coordinates, which a GWorld at (0,0) left undrawn (Find a
    // Word's letters, each turn's over the last).
    GuestAddr rooted = 0;
    if (requested == 0) {
        rooted = c.heap.alloc(8);
        writeRect(c.rt, rooted, 0, 0, int16_t(height), int16_t(width));
        bounds = rooted;
    }
    GuestAddr pixmap = newPixMapHandle(c.rt, buffer, bytes, bounds, depth, ctab);
    // kNativeEndianPixMap (1 << 8): pixels in the CPU's byte order, 'BGRA' at 32 bits and 'L555' at 16 on Intel
    // (Universal Binary Programming Guidelines, "GWorlds"). Avernum 5 sets it and masks its pixels with 0x00FFFFFF
    // to clear the alpha byte, which in ARGB order cleared blue instead.
#if !defined(B32_GUEST_BIG_ENDIAN)
    if (flags & 0x100) {
        if (depth == 32) markHostOrder(c.rt, pixmap);
        else if (depth == 16) c.mem.write<uint32_t>(c.mem.read<uint32_t>(pixmap) + 38, 'L555');
    }
#else
    (void)flags;
#endif
    GuestAddr port = newWorldPort(c.rt, pixmap, bounds);
    {
        std::lock_guard guard(portsLock);
        worldPixels[port] = buffer;
        if (rooted) rootedWorlds.insert(port);
    }
    if (rooted) c.heap.free(rooted);
    c.mem.write<uint32_t>(out, port);
    if (getenv("B32_TRACE_BITMAPS"))
        log("NewGWorld depth %d (asked %d) bounds {%d,%d,%d,%d} flags 0x%x: port 0x%08x, rowBytes %u, pixels 0x%08x-0x%08x (from 0x%08x)",
            depth, requested, rect[0], rect[1], rect[2], rect[3], flags, port, bytes, buffer,
            buffer + std::max<uint32_t>(height, 1) * std::max<uint32_t>(bytes, 4), c.cpu.returnAddress());
    c.ret(0);
}
// GWorldFlags UpdateGWorld(GWorldPtr *, short depth, const Rect *bounds, CTabHandle, GDHandle, GWorldFlags): the
// port and PixMap given the bounds (their size at (0,0) for a GWorld made at depth 0), new pixels when the size or depth changed (depth 0: as it was),
// the given colour table copied in; the flags given back with reallocPix (1 << 20) when the pixels were made anew.
// The old pixels aren't copied over.
B32_THUNK(_UpdateGWorld) {
    GuestAddr inout = c.args.ptr();
    int16_t depth = int16_t(c.args.i32());
    GuestAddr bounds = c.args.ptr();
    GuestAddr ctab = c.args.ptr();
    c.args.ptr();
    uint32_t flags = c.args.u32();
    GuestAddr port = inout ? c.mem.read<uint32_t>(inout) : 0;
    GuestAddr handle = port ? c.mem.read<uint32_t>(port + b32::appkit::kPortPixMap) : 0;
    GuestAddr map = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!map || !bounds) return c.ret(0x80000000u);  // gwFlagErr
    int16_t oldDepth = c.mem.read<int16_t>(map + 32);
    if (depth == 0) depth = oldDepth;
    int16_t r[4], o[4];
    for (int i = 0; i < 4; i++) r[i] = c.mem.read<int16_t>(bounds + uint32_t(i) * 2), o[i] = c.mem.read<int16_t>(map + 6 + uint32_t(i) * 2);
    // Rooted at (0,0) when NewGWorld rooted it (depth 0), else at the bounds given.
    bool root;
    {
        std::lock_guard guard(portsLock);
        root = rootedWorlds.count(port) != 0;
    }
    GuestAddr rooted = 0;
    if (root) {
        rooted = c.heap.alloc(8);
        writeRect(c.rt, rooted, 0, 0, int16_t(r[2] - r[0]), int16_t(r[3] - r[1]));
        bounds = rooted;
    }
    uint32_t result = flags & 0xF0000000u;
    if (depth != oldDepth || r[2] - r[0] != o[2] - o[0] || r[3] - r[1] != o[3] - o[1]) {
        uint32_t width = uint32_t(r[3] - r[1]), height = uint32_t(r[2] - r[0]);
        uint32_t bytes = (width * uint32_t(depth) + 31) / 32 * 4;
        GuestAddr buffer = c.heap.calloc(std::max<uint32_t>(height, 1), std::max<uint32_t>(bytes, 4));
        GuestAddr table = c.mem.read<uint32_t>(map + 42);
        GuestAddr fresh = newPixMapHandle(c.rt, buffer, bytes, bounds, depth, ctab ? ctab : (depth <= 8 ? table : 0));
        c.mem.write<uint32_t>(port + b32::appkit::kPortPixMap, fresh);
        std::lock_guard guard(portsLock);
        auto it = worldDevices.find(port);
        if (it != worldDevices.end()) c.mem.write<uint32_t>(c.mem.read<uint32_t>(it->second) + 22, fresh);
        GuestAddr &pixels = worldPixels[port];
        if (pixels) c.heap.free(pixels);
        pixels = buffer;
        result |= 1u << 20;  // reallocPix
    } else {
        copyRect(c.rt, map + 6, bounds);
        if (ctab && depth <= 8)
            if (GuestAddr own = copyColorTable(c.rt, ctab)) c.mem.write<uint32_t>(map + 42, own);
    }
    copyRect(c.rt, port + b32::appkit::kPortRect, bounds);
    {
        std::lock_guard guard(portsLock);
        auto it = worldDevices.find(port);
        if (it != worldDevices.end()) copyRect(c.rt, c.mem.read<uint32_t>(it->second) + 34, bounds);
    }
    if (rooted) c.heap.free(rooted);
    c.ret(result);
}
// GWorldFlags GetPixelsState(PixMapHandle), void SetPixelsState(PixMapHandle, GWorldFlags): never purged or moved.
B32_THUNK(_GetPixelsState) {
    c.args.ptr();
    c.ret(1u << 7);  // pixelsLocked
}
B32_THUNK(_SetPixelsState) {}
// QDErr NewGWorldFromPtr(GWorldPtr *out, short depth, Rect *bounds, CTabHandle, GDHandle,
//                       GWorldFlags, Ptr base, long rowBytes): the guest's buffer, as it is.
// OSErr NewGWorldFromPtr(GWorldPtr *out, unsigned long pixelFormat, const Rect *bounds, CTabHandle, GDHandle,
// GWorldFlags, Ptr base, long rowBytes): a depth or, as QTNewGWorldFromPtr takes, a four-character format (Jane's
// Hotel's 'L565'; read as a depth, its low half made 13877-bit pixels and a black window: 10 December 2026).
B32_THUNK(_NewGWorldFromPtr) {
    GuestAddr out = c.args.ptr();
    uint32_t format = c.args.u32();
    GuestAddr bounds = c.args.ptr();
    c.args.ptr();
    c.args.ptr();
    c.args.u32();
    GuestAddr base = c.args.ptr();
    uint32_t rowBytes = c.args.u32();
    int16_t depth = format <= 32 ? int16_t(format)
                    : (format == 'b16g' || format == 'L565' || format == 'B565' || format == 'L555' || format == 'B555') ? 16 : 32;
    GuestAddr pixmapHandle = newPixMapHandle(c.rt, base, rowBytes & 0x3fff, bounds, depth);
    if (format > 32) c.mem.write<uint32_t>(c.mem.read<uint32_t>(pixmapHandle) + 38, format);
    GuestAddr port = newWorldPort(c.rt, pixmapHandle, bounds);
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
// void DisposeGWorld(GWorldPtr): the pixels NewGWorld or UpdateGWorld allocated are freed (worldPixels). The port, its
// PixMap and its device stay allocated, so no later GWorld has the same port address while a cache still names it.
B32_THUNK(_DisposeGWorld) {
    GuestAddr port = c.args.ptr();
    GuestAddr pixels = 0;
    {
        std::lock_guard guard(portsLock);
        if (auto it = worldPixels.find(port); it != worldPixels.end()) {
            pixels = it->second;
            worldPixels.erase(it);
        }
        rootedWorlds.erase(port);
    }
    if (pixels) c.heap.free(pixels);
}
// PixMapHandle GetGWorldPixMap(GWorldPtr)
B32_THUNK(_GetGWorldPixMap) {
    GuestAddr port = c.args.ptr();
    c.ret(c.mem.read<uint32_t>(port + b32::appkit::kPortPixMap));
}
// Boolean LockPixels(PixMapHandle)
B32_THUNK(_LockPixels) { c.ret(1); }
// void UnlockPixels(PixMapHandle)
B32_THUNK(_UnlockPixels) { c.args.ptr(); }
// Ptr GetPixBaseAddr(PixMapHandle)
// AmbrosiaTools builds its images' PixMaps itself with the pixels' handle in baseAddr, and wrote them over its handle
// blocks when it was given that (Apeiron X).
GuestAddr b32::appkit::pixelsOf(GuestMemory &mem, GuestAddr map) {
    GuestAddr base = mem.read<uint32_t>(map);
    if (!base || !(mem.read<uint16_t>(map + 4) & 0x8000) || mem.read<int16_t>(map + 14) != 2 || !mem.isMapped(base) || !mem.isMapped(base + 3))
        return base;
    GuestAddr pixels = mem.read<uint32_t>(base);
    return pixels && mem.isMapped(pixels) ? pixels : base;
}
B32_THUNK(_GetPixBaseAddr) {
    GuestAddr handle = c.args.ptr(), map = handle ? c.mem.read<uint32_t>(handle) : 0;
    c.ret(map ? b32::appkit::pixelsOf(c.mem, map) : 0);
}
// long GetPixRowBytes(PixMapHandle)
B32_THUNK(_GetPixRowBytes) { c.ret(c.mem.read<uint16_t>(c.mem.read<uint32_t>(c.args.ptr()) + 4) & 0x3fff); }
// long QTGetPixMapHandleRowBytes(PixMapHandle), QTGetPixMapPtrRowBytes(PixMapPtr) and the calls that set it (ImageCompression.h): the row bytes, whose upper two bits are flags.
// REALbasic's picture plug-ins read a picture's memory with them (HDRtist).
B32_THUNK(_QTGetPixMapHandleRowBytes) { c.ret(c.mem.read<uint16_t>(c.mem.read<uint32_t>(c.args.ptr()) + 4) & 0x3fff); }
B32_THUNK(_QTGetPixMapPtrRowBytes) { c.ret(c.mem.read<uint16_t>(c.args.ptr() + 4) & 0x3fff); }
static void setRowBytes(Call &c, GuestAddr map) {
    c.mem.write<uint16_t>(map + 4, uint16_t((c.mem.read<uint16_t>(map + 4) & 0xc000) | (c.args.u32() & 0x3fff)));
    c.ret(0);
}
B32_THUNK(_QTSetPixMapHandleRowBytes) { setRowBytes(c, c.mem.read<uint32_t>(c.args.ptr())); }
B32_THUNK(_QTSetPixMapPtrRowBytes) { setRowBytes(c, c.args.ptr()); }
// void GetPixBounds(PixMapHandle, Rect *out)
// Rect *GetPixBounds(PixMapHandle, Rect *bounds). The arguments are read one at a time: as arguments of one call
// their order isn't fixed, and clang read the handle as the place to write, writing the bounds over its master pointer.
B32_THUNK(_GetPixBounds) {
    GuestAddr handle = c.args.ptr(), bounds = c.args.ptr();
    if (handle && bounds) copyRect(c.rt, bounds, c.mem.read<uint32_t>(handle) + 6);
    c.ret(bounds);
}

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
    int16_t v, h;
    b32::appkit::splitPoint(c.args.u32(), v, h);
    GuestAddr dst = c.args.ptr();
    c.mem.write<int16_t>(dst, int16_t(c.mem.read<int16_t>(dst) + v));
    c.mem.write<int16_t>(dst + 2, int16_t(c.mem.read<int16_t>(dst + 2) + h));
}
B32_THUNK(_SubPt) {
    int16_t v, h;
    b32::appkit::splitPoint(c.args.u32(), v, h);
    GuestAddr dst = c.args.ptr();
    c.mem.write<int16_t>(dst, int16_t(c.mem.read<int16_t>(dst) - v));
    c.mem.write<int16_t>(dst + 2, int16_t(c.mem.read<int16_t>(dst + 2) - h));
}
// Boolean EqualPt(Point, Point)
B32_THUNK(_EqualPt) {
    uint32_t a = c.args.u32(), b = c.args.u32();
    c.ret(a == b);
}
// Boolean PtInRect(Point, const Rect *): on the top or left edge counts, the bottom or right doesn't.
B32_THUNK(_PtInRect) {
    int16_t v, h;
    b32::appkit::splitPoint(c.args.u32(), v, h);
    GuestAddr rect = c.args.ptr();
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
    int16_t pv, ph;
    b32::appkit::splitPoint(pt, pv, ph);
    int16_t v = std::max(top, std::min(pv, int16_t(bottom - 1)));
    int16_t h = std::max(left, std::min(ph, int16_t(right - 1)));
    c.ret(uint32_t(uint16_t(v)) << 16 | uint16_t(h));
}
// void EraseRect(const Rect *): the current port's background color, in a GWorld's pixels.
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
B32_THUNK(_KillPicture) { c.args.ptr(); }
// PicHandle OpenPicture(const Rect *frame), void ClosePicture(void): a picture recorded as its pixels. The drawing
// between them goes into white 32-bit pixels of the frame's size (an offscreen port made current), and ClosePicture
// stores them as a version 2 PICT of one DirectBitsRect (0x9A, unpacked xRGB rows), which DrawPicture reads.
// REALbasic records its bevel buttons' pictures so, with a DrawPicture of its own picture (Turing Time). Lines and
// text a program records come out as pixels too, not as their opcodes.
namespace {
struct PictureRecording {
    GuestAddr handle = 0, world = 0, base = 0, savedPort = 0;
    int16_t frame[4] = {0, 0, 0, 0};
};
std::mutex recordingLock;
PictureRecording recording;
void putBE16(std::vector<uint8_t> &b, uint32_t v) { b.push_back(uint8_t(v >> 8)), b.push_back(uint8_t(v)); }
void putBE32(std::vector<uint8_t> &b, uint32_t v) { putBE16(b, v >> 16), putBE16(b, v & 0xFFFF); }
void putRect(std::vector<uint8_t> &b, const int16_t r[4]) { for (int i = 0; i < 4; i++) putBE16(b, uint16_t(r[i])); }
}  // namespace
B32_THUNK(_OpenPicture) {
    GuestAddr rect = c.args.ptr();
    std::lock_guard guard(recordingLock);
    if (!rect || recording.handle) return c.ret(0);
    int16_t frame[4];
    for (int i = 0; i < 4; i++) frame[i] = c.mem.read<int16_t>(rect + uint32_t(i) * 2);
    int w = frame[3] - frame[1], h = frame[2] - frame[0];
    if (w <= 0 || h <= 0 || w > 4096 || h > 4096) return c.ret(0);
    GuestAddr base = c.heap.alloc(uint32_t(w * h * 4));
    std::memset(c.mem.ptr<uint8_t>(base), 0xFF, size_t(w) * size_t(h) * 4);
    GuestAddr bounds = c.heap.alloc(8);
    writeRect(c.rt, bounds, frame[0], frame[1], frame[2], frame[3]);
    GuestAddr pixmap = newPixMapHandle(c.rt, base, uint32_t(w) * 4, bounds, 32);
    GuestAddr world = newWorldPort(c.rt, pixmap, bounds);
    GuestAddr handle = c.heap.alloc(4), block = c.heap.calloc(1, 10);
    c.mem.write<uint32_t>(handle, block);
    recording = {handle, world, base, currentPort, {frame[0], frame[1], frame[2], frame[3]}};
    b32::appkit::setCurrentPort(c.rt, world);
    c.ret(handle);
}
// PicHandle OpenCPicture(const OpenCPicParams *): the parameters begin with the picture's rectangle, and its resolution follows.
B32_THUNK(_OpenCPicture) { thunk__OpenPicture(c); }
B32_THUNK(_ClosePicture) {
    PictureRecording r;
    {
        std::lock_guard guard(recordingLock);
        r = recording;
        recording = {};
    }
    if (!r.handle) return;
    int w = r.frame[3] - r.frame[1], h = r.frame[2] - r.frame[0];
    std::vector<uint8_t> b;
    putBE16(b, 0);  // picSize, below
    putRect(b, r.frame);
    putBE16(b, 0x0011), putBE16(b, 0x02FF);  // version 2
    putBE16(b, 0x0C00), putBE32(b, 0xFFFE0000), putBE32(b, 72 << 16), putBE32(b, 72 << 16), putRect(b, r.frame), putBE32(b, 0);
    putBE16(b, 0x0001), putBE16(b, 10), putRect(b, r.frame);  // clip
    putBE16(b, 0x009A), putBE32(b, 0x000000FF);
    putBE16(b, uint32_t(w * 4) | 0x8000), putRect(b, r.frame);
    putBE16(b, 0), putBE16(b, 1), putBE32(b, 0), putBE32(b, 72 << 16), putBE32(b, 72 << 16);  // pmVersion, packType 1
    putBE16(b, 16), putBE16(b, 32), putBE16(b, 3), putBE16(b, 8);  // RGBDirect, 32 bits, 3 components of 8
    putBE32(b, 0), putBE32(b, 0), putBE32(b, 0);
    putRect(b, r.frame), putRect(b, r.frame), putBE16(b, 0);  // source, destination, srcCopy
    const uint8_t *pixels = c.mem.ptr<uint8_t>(r.base);
    b.insert(b.end(), pixels, pixels + size_t(w) * size_t(h) * 4);  // x, R, G, B: a GWorld's bytes
    putBE16(b, 0x00FF);
    b[0] = uint8_t(b.size() >> 8), b[1] = uint8_t(b.size());
    GuestAddr block = c.heap.alloc(uint32_t(b.size()));
    c.mem.copyIn(block, b.data(), b.size());
    c.heap.free(c.mem.read<uint32_t>(r.handle));
    c.mem.write<uint32_t>(r.handle, block);
    if (currentPort == r.world) b32::appkit::setCurrentPort(c.rt, r.savedPort);
}
// OSErr GetPictInfo(PicHandle, PictInfo *, short verb, short colorsRequested, short colorPickMethod, short version):
// the frame (the picture's big-endian picFrame), 72 dpi and the deepest depth there may be, 32; nothing counted.
// PictInfo (PictUtils.h, mac68k alignment): version 0, uniqueColors 2, thePalette 6, theColorTable 10, hRes 14, vRes 18,
// depth 22, sourceRect 24, the counts and handles from 32; 104 bytes.
B32_THUNK(_GetPictInfo) {
    GuestAddr pic = c.args.ptr(), out = c.args.ptr();
    GuestAddr block = pic ? c.mem.read<uint32_t>(pic) : 0;
    if (!block || !out) return c.ret(uint32_t(-50));
    for (uint32_t i = 0; i < 104; i += 2) c.mem.write<uint16_t>(out + i, 0);
    c.mem.write<int32_t>(out + 14, 72 << 16);
    c.mem.write<int32_t>(out + 18, 72 << 16);
    c.mem.write<int16_t>(out + 22, 32);
    const uint8_t *p = c.mem.ptr<uint8_t>(block);
    for (int i = 0; i < 4; i++) c.mem.write<int16_t>(out + 24 + uint32_t(i) * 2, int16_t(p[2 + i * 2] << 8 | p[3 + i * 2]));
    c.mem.write<int32_t>(out + 68, 1);  // pixMapCount
    c.ret(0);
}
// void QDFlushPortBuffer(CGrafPtr, RgnHandle): a view's port is shown (see CopyBits, below).
void showViewPortIfAny(Runtime &rt, GuestAddr port);
B32_THUNK(_QDFlushPortBuffer) {
    GuestAddr port = c.args.ptr();
    c.args.ptr();
    b32::appkit::drawWindowText(c.rt, port);
    showViewPortIfAny(c.rt, port);
}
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
// RGBColor *GetPortForeColor(CGrafPtr, RGBColor *), GetPortBackColor(CGrafPtr, RGBColor *): a port's colours.
B32_THUNK(_GetPortForeColor) {
    GuestAddr port = c.args.ptr(), out = c.args.ptr();
    b32::appkit::QDColor color = b32::appkit::portState(port).fore;
    const uint16_t rgb[3] = {color.red, color.green, color.blue};
    if (out) c.mem.writeArray<uint16_t>(out, rgb, 3);
    c.ret(out);
}
B32_THUNK(_GetPortBackColor) {
    GuestAddr port = c.args.ptr(), out = c.args.ptr();
    b32::appkit::QDColor color = b32::appkit::portState(port).back;
    const uint16_t rgb[3] = {color.red, color.green, color.blue};
    if (out) c.mem.writeArray<uint16_t>(out, rgb, 3);
    c.ret(out);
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
void b32::appkit::setCurrentPortText(int16_t font, int16_t face, int16_t size) {
    std::lock_guard guard(portsLock);
    stateOf(currentPort).textFont = font;
    stateOf(currentPort).textFace = face;
    stateOf(currentPort).textSize = size;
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
// FMOutPtr FMSwapFont(const FMInput *): the Font Manager's record of the font asked for (FMInput: family 0, size 2,
// face 4, needBits 5, device 6, numer 8, denom 12), one block it keeps and rewrites each call (FMOutput, 68k-aligned:
// errNum 0, fontHandle 2, boldPixels 6, italicPixels 7, ulOffset 8, ulShadow 9, ulThick 10, shadowPixels 11, extra
// 12, ascent 13, descent 14, widMax 15, leading 16, curStyle 17, numer 18, denom 22). The metrics are CoreText's for
// the font, as GetFontInfo gives them; there is no font resource (fontHandle 0); bold and shadow are a pixel each,
// the underline a pixel below the baseline (Director's Text Xtra).
B32_THUNK(_FMSwapFont) {
    GuestAddr in = c.args.ptr();
    static GuestAddr out = 0;
    if (!out) out = c.heap.calloc(1, 26);
    int16_t family = in ? c.mem.read<int16_t>(in) : 0, size = in ? c.mem.read<int16_t>(in + 2) : 12;
    uint8_t face = in ? c.mem.read<uint8_t>(in + 4) : 0;
    CTFontRef font = b32::appkit::copyQuickDrawFont(family, size ? size : 12, face);
    auto clamp = [](double v) { return uint8_t(std::clamp<long>(std::lround(v), 0, 255)); };
    uint8_t bold = (face & 1) ? 1 : 0, shadow = (face & 16) ? 1 : 0;
    c.mem.write<int16_t>(out, 0);
    c.mem.write<uint32_t>(out + 2, 0);
    const uint8_t bytes[12] = {bold, 0, 1, 1, 1, shadow, uint8_t(bold + shadow), clamp(CTFontGetAscent(font)),
                               clamp(CTFontGetDescent(font)), clamp(CGRectGetWidth(CTFontGetBoundingBox(font))),
                               clamp(CTFontGetLeading(font)), face};
    c.mem.writeArray<uint8_t>(out + 6, bytes, 12);
    for (GuestAddr p : {out + 18, out + 20, out + 22, out + 24}) c.mem.write<int16_t>(p, 1);
    CFRelease(font);
    c.ret(out);
}
// void FontMetrics(FMetricRecPtr): the port's font's ascent, descent, leading and widest character in 16.16
// (FMetricRec, Fonts.h), and a handle to a width table whose tabData[256] holds each Mac Roman character's advance
// (WidthTable, Fonts.h; only tabData, fID and fSize are filled). The table is one block, rewritten each call.
B32_THUNK(_FontMetrics) {
    GuestAddr out = c.args.ptr();
    static GuestAddr table = 0;
    if (!table) {
        table = c.heap.alloc(4);
        c.mem.write<uint32_t>(table, c.heap.calloc(1, 1100));
    }
    b32::appkit::PortState state = b32::appkit::portState(currentPort);
    CTFontRef font = portFont();
    auto fixed = [](double v) { return uint32_t(int32_t(std::lround(v * 65536))); };
    GuestAddr widths = c.mem.read<uint32_t>(table);
    for (int b = 0; b < 256; b++) {
        uint8_t byte = uint8_t(b);
        CFStringRef s = CFStringCreateWithBytes(nullptr, &byte, 1, kCFStringEncodingMacRoman, false);
        UniChar ch = s && CFStringGetLength(s) == 1 ? CFStringGetCharacterAtIndex(s, 0) : 0;
        if (s) CFRelease(s);
        CGGlyph glyph = 0;
        double advance = 0;
        if (ch >= 32 && CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1))
            advance = CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, &glyph, nullptr, 1);
        c.mem.write<uint32_t>(widths + uint32_t(b) * 4, fixed(advance));
    }
    c.mem.write<int16_t>(widths + 1036, state.textFont);
    c.mem.write<int16_t>(widths + 1038, state.textSize);
    if (out) {
        c.mem.write<uint32_t>(out, fixed(CTFontGetAscent(font)));
        c.mem.write<uint32_t>(out + 4, fixed(CTFontGetDescent(font)));
        c.mem.write<uint32_t>(out + 8, fixed(CTFontGetLeading(font)));
        c.mem.write<uint32_t>(out + 12, fixed(CGRectGetWidth(CTFontGetBoundingBox(font))));
        c.mem.write<uint32_t>(out + 16, table);
    }
    CFRelease(font);
}
// void MeasureJustified(Ptr text, long length, Fixed slop, Ptr charLocs, JustStyleCode, Point numer, Point denom):
// each character boundary's offset from the start in the port's font, length + 1 shorts. The slop (extra width
// spread over the spaces) and the scaling are left out.
B32_THUNK(_MeasureJustified) {
    GuestAddr text = c.args.ptr();
    int32_t length = int32_t(c.args.u32());
    c.args.u32();
    GuestAddr locs = c.args.ptr();
    if (!text || !locs || length < 0) return;
    NSString *string = [[NSString alloc] initWithBytes:c.mem.ptr<char>(text) length:NSUInteger(length) encoding:NSMacOSRomanStringEncoding];
    CTFontRef font = portFont();
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:string ?: @"" attributes:@{(id)kCTFontAttributeName : (__bridge id)font}];
    CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)attributed);
    for (int32_t i = 0; i <= length; i++)
        c.mem.write<int16_t>(locs + uint32_t(i) * 2, int16_t(std::lround(CTLineGetOffsetForStringIndex(line, i, nullptr))));
    CFRelease(line);
    CFRelease(font);
    [attributed release];
    [string release];
}
// OSStatus FMGetFontContainer(FMFont, FSSpec *): fonts here are the host's, in no file a program could open as a
// font suitcase (kFMInvalidFontErr). Director's Font Xtra then goes without the font's FOND.
B32_THUNK(_FMGetFontContainer) {
    c.args.u32();
    c.args.ptr();
    c.ret(uint32_t(-982));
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
// void MeasureText(short count, const void *text, void *charLocs): count + 1 shorts, the left edge of each of the Mac Roman
// text's characters in the port's font and then the text's width (Blades of Avernum).
B32_THUNK(_MeasureText) {
    int16_t count = int16_t(c.args.i32());
    GuestAddr text = c.args.ptr(), locs = c.args.ptr();
    if (!locs) return;
    c.mem.write<int16_t>(locs, 0);
    if (!text || count <= 0) return;
    NSString *string = [[NSString alloc] initWithBytes:c.mem.ptr<char>(text) length:NSUInteger(count) encoding:NSMacOSRomanStringEncoding];
    CTFontRef font = portFont();
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:string ?: @"" attributes:@{(id)kCTFontAttributeName : (__bridge id)font}];
    CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)attributed);
    double width = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
    // Mac Roman is one byte a character, one UTF-16 unit each.
    for (int16_t i = 1; i < count; i++)
        c.mem.write<int16_t>(locs + uint32_t(i) * 2, int16_t(std::lround(CTLineGetOffsetForStringIndex(line, i, nullptr))));
    c.mem.write<int16_t>(locs + uint32_t(count) * 2, int16_t(std::lround(width)));
    CFRelease(line);
    CFRelease(font);
    [attributed release];
    [string release];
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
// OSStatus FMGetFontFamilyName(FMFontFamily, Str255 name) (10.5 Fonts.h): as GetFontName.
B32_THUNK(_FMGetFontFamilyName) {
    int16_t family = int16_t(c.args.i32());
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    NSString *name = @(b32::appkit::quickDrawFamilyName(family).c_str());
    NSData *bytes = [name dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    uint8_t length = uint8_t(std::min<NSUInteger>(bytes.length, 255));
    c.mem.write<uint8_t>(out, length);
    c.mem.copyIn(out + 1, bytes.bytes, length);
    c.ret(0);
}
// void Pt2Rect(Point, Point, Rect *): the smallest rectangle with both points at its corners.
B32_THUNK(_Pt2Rect) {
    int16_t v1, h1, v2, h2;
    b32::appkit::splitPoint(c.args.u32(), v1, h1);
    b32::appkit::splitPoint(c.args.u32(), v2, h2);
    if (GuestAddr out = c.args.ptr()) {
        const int16_t r[4] = {std::min(v1, v2), std::min(h1, h2), std::max(v1, v2), std::max(h1, h2)};
        c.mem.writeArray<int16_t>(out, r, 4);
    }
}
// void DeviceLoop(RgnHandle, DeviceLoopDrawingUPP, long userData, DeviceLoopFlags): the drawing procedure once, for the
// one screen there is here, 32 bits deep and colour (gdDevType, bit 0 of gdFlags):
// void (*)(short depth, short deviceFlags, GDHandle, long userData).
B32_THUNK(_DeviceLoop) {
    c.args.ptr();
    GuestAddr proc = c.args.ptr();
    uint32_t userData = c.args.u32();
    if (proc) c.cpu.call(proc, {32u, 1u, screenDeviceHandle(c.rt), userData});
}
// short GetPortTextMode(CGrafPtr)
B32_THUNK(_GetPortTextMode) { c.ret(uint32_t(int32_t(b32::appkit::portState(c.args.ptr()).textMode))); }
// Boolean RealFont(short family, short size): whether the family is installed; any size of an outline font is real.
B32_THUNK(_RealFont) {
    int16_t family = int16_t(c.args.u32());
    c.args.u32();
    c.ret(b32::appkit::quickDrawFamilyName(family).empty() ? 0 : 1);
}
// GDHandle GetGWorldDevice(GWorldPtr): the screen's, which every GWorld here is made for.
// GDHandle GetGWorldDevice(GWorldPtr): an offscreen port's own device, a window's the screen's.
B32_THUNK(_GetGWorldDevice) {
    GuestAddr port = c.args.ptr();
    {
        std::lock_guard guard(portsLock);
        auto it = worldDevices.find(port);
        if (it != worldDevices.end()) return c.ret(it->second);
    }
    c.ret(screenDeviceHandle(c.rt));
}

// A pattern of QuickDraw's globals: written where the program asks and that address returned (QuickdrawAPI.h). Without an
// address, one kept for each. City of Rauma's REALbasic framework gives the address, never set, to PenPat.
void patternBytes(Call &c, uint8_t even, uint8_t odd) {
    GuestAddr out = c.args.ptr();
    if (!out) {
        static std::map<uint16_t, GuestAddr> kept;
        GuestAddr &at = kept[uint16_t(even << 8 | odd)];
        if (!at) at = c.heap.alloc(8);
        out = at;
    }
    for (uint32_t i = 0; i < 8; i++) c.mem.write<uint8_t>(out + i, i & 1 ? odd : even);
    c.ret(out);
}
// Pattern *GetQDGlobalsBlack(Pattern *), and the white, gray, light gray and dark gray ones: two rows in turn.
B32_THUNK(_GetQDGlobalsBlack) { patternBytes(c, 0xFF, 0xFF); }
B32_THUNK(_GetQDGlobalsWhite) { patternBytes(c, 0, 0); }
B32_THUNK(_GetQDGlobalsGray) { patternBytes(c, 0xAA, 0x55); }
B32_THUNK(_GetQDGlobalsLightGray) { patternBytes(c, 0x88, 0x22); }
B32_THUNK(_GetQDGlobalsDarkGray) { patternBytes(c, 0x77, 0xDD); }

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
// OSErr BitMapToRegion(RgnHandle, const BitMap *): the set pixels of a one-bit bitmap (baseAddr 0, rowBytes 4,
// bounds 6, most significant bit first) as a region in the bitmap's coordinates. Built row by row: the x's where
// being inside changes in a row, kept where they differ from the row above's (the region's own rows). A PixMap
// (rowBytes' top bit) is refused, as the call takes only one-bit ones here; a record past 32767 bytes is rgnTooBigError
// (-147, MacErrors.h). Mike's Marbles makes its marbles' shapes so.
B32_THUNK(_BitMapToRegion) {
    GuestAddr handle = c.args.ptr(), map = c.args.ptr();
    if (!handle || !map) return c.ret(uint32_t(-50));  // paramErr
    GuestAddr base = c.mem.read<uint32_t>(map);
    uint16_t rowBytesField = c.mem.read<uint16_t>(map + 4);
    if (rowBytesField & 0x8000) return c.ret(uint32_t(int32_t(-148)));  // pixmapTooDeepErr
    uint32_t rowBytes = rowBytesField & 0x3FFF;
    int top = c.mem.read<int16_t>(map + 6), left = c.mem.read<int16_t>(map + 8);
    int bottom = c.mem.read<int16_t>(map + 10), right = c.mem.read<int16_t>(map + 12);
    int width = right - left, height = bottom - top;
    if (width <= 0 || height <= 0 || !base || rowBytes * 8 < uint32_t(width)) {
        setRectRegion(c, handle, 0, 0, 0, 0);
        return c.ret(0);
    }
    std::vector<int16_t> words = {0, 0, 0, 0, 0};  // rgnSize and the bounds, filled in at the end
    std::vector<int> previous, current, changed;
    int minX = INT32_MAX, maxX = INT32_MIN, minY = INT32_MAX, maxY = INT32_MIN;
    std::vector<uint8_t> row(rowBytes);
    for (int y = 0; y <= height; y++) {
        current.clear();
        if (y < height) {
            std::memcpy(row.data(), c.mem.ptr<uint8_t>(base + GuestAddr(y) * rowBytes), rowBytes);
            bool inside = false;
            for (int x = 0; x <= width; x++) {
                bool set = x < width && (row[x >> 3] & (0x80 >> (x & 7)));
                if (set != inside) current.push_back(left + x), inside = set;
                if (set) minX = std::min(minX, left + x), maxX = std::max(maxX, left + x + 1),
                         minY = std::min(minY, top + y), maxY = std::max(maxY, top + y + 1);
            }
        }
        changed.clear();
        std::set_symmetric_difference(previous.begin(), previous.end(), current.begin(), current.end(),
                                      std::back_inserter(changed));
        if (!changed.empty()) {
            words.push_back(int16_t(top + y));
            for (int x : changed) words.push_back(int16_t(x));
            words.push_back(0x7FFF);
        }
        previous.swap(current);
        if (words.size() * 2 > 32766) return c.ret(uint32_t(int32_t(-147)));
    }
    if (minX > maxX) {
        setRectRegion(c, handle, 0, 0, 0, 0);
        return c.ret(0);
    }
    words.push_back(0x7FFF);
    // A rectangle is the bounds alone: two rows of two x's, the first at the top and the second at the bottom.
    if (words.size() == 5 + 4 * 2 + 1 && words[5] == minY && words[6] == minX && words[7] == maxX &&
        words[9] == maxY && words[10] == minX && words[11] == maxX)
        words.resize(5);
    words[0] = int16_t(words.size() * 2);
    words[1] = int16_t(minY), words[2] = int16_t(minX), words[3] = int16_t(maxY), words[4] = int16_t(maxX);
    std::vector<uint8_t> record(words.size() * 2);
    for (size_t i = 0; i < words.size(); i++) record[i * 2] = uint8_t(uint16_t(words[i]) >> 8), record[i * 2 + 1] = uint8_t(words[i]);
    setRegion(c, handle, record.data(), uint32_t(record.size()));
    c.ret(0);
}
// void OpenRgn(void), CloseRgn(RgnHandle): the rectangles, round rectangles and ovals framed in between make the region
// (each by its bounding rectangle, exclusive-or with the rest), and draw nothing; lines drawn add nothing (Key Caps
// makes each key's shape of framed rectangles).
namespace {
std::mutex openRegionLock;
bool regionIsOpen = false;
std::vector<uint8_t> openRegionRecord;
std::vector<uint8_t> rectRecord(int top, int left, int bottom, int right) {
    if (top >= bottom || left >= right) top = left = bottom = right = 0;
    const int16_t words[5] = {10, int16_t(top), int16_t(left), int16_t(bottom), int16_t(right)};
    std::vector<uint8_t> record(10);
    for (int i = 0; i < 5; i++) record[size_t(i) * 2] = uint8_t(uint16_t(words[i]) >> 8), record[size_t(i) * 2 + 1] = uint8_t(words[i]);
    return record;
}
}  // namespace
bool b32::appkit::qdRegionOpen() {
    std::lock_guard guard(openRegionLock);
    return regionIsOpen;
}
void b32::appkit::qdRegionAddRect(int top, int left, int bottom, int right) { qdRegionAddRecord(rectRecord(top, left, bottom, right)); }
void b32::appkit::qdRegionAddRecord(const std::vector<uint8_t> &add) {
    std::lock_guard guard(openRegionLock);
    if (!regionIsOpen) return;
    uint8_t *out = nullptr;
    long length = b32_region_combine(kB32RegionXor, openRegionRecord.data(), long(openRegionRecord.size()), add.data(), long(add.size()), &out);
    if (length >= 10 && out) openRegionRecord.assign(out, out + length);
    std::free(out);
}
B32_THUNK(_OpenRgn) {
    std::lock_guard guard(openRegionLock);
    regionIsOpen = true;
    openRegionRecord = rectRecord(0, 0, 0, 0);
}
B32_THUNK(_CloseRgn) {
    GuestAddr handle = c.args.ptr();
    b32::appkit::qdRegionAddLines();
    std::vector<uint8_t> record;
    {
        std::lock_guard guard(openRegionLock);
        regionIsOpen = false;
        record.swap(openRegionRecord);
    }
    if (record.size() >= 10) setRegion(c, handle, record.data(), uint32_t(record.size()));
    else setRectRegion(c, handle, 0, 0, 0, 0);
}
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
// covers part of a window): an offscreen port's rect as made, a window's content from its top left corner; while the
// standard window handler has the window draw an update, the update region (PortState::updateClip).
B32_THUNK(_GetPortVisibleRegion) {
    GuestAddr port = c.args.ptr(), region = c.args.ptr();
    b32::appkit::syncWindowPort(c.rt, port);
    GuestAddr r = port + b32::appkit::kPortRect;
    int16_t top = c.mem.read<int16_t>(r), left = c.mem.read<int16_t>(r + 2);
    int16_t bottom = c.mem.read<int16_t>(r + 4), right = c.mem.read<int16_t>(r + 6);
    bool offscreen;
    {
        std::lock_guard guard(portsLock);
        offscreen = worldPorts.count(port) != 0;
    }
    std::vector<uint8_t> update = b32::appkit::portState(port).updateClip;
    if (!offscreen && !update.empty()) b32::appkit::setRegionRecord(c, region, update);
    else if (offscreen) setRectRegion(c, region, top, left, bottom, right);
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
namespace b32::appkit {
// For carbon_ui.mm and qddraw.mm: region records (big-endian words) read from and written to handles, combined and
// moved, and a rectangle's.
std::vector<uint8_t> regionRecordOf(Call &c, GuestAddr handle) { return regionRecord(c, regionOf(c, handle)); }
void setRegionRecord(Call &c, GuestAddr handle, const std::vector<uint8_t> &record) {
    setRegion(c, handle, record.data(), uint32_t(record.size()));
}
std::vector<uint8_t> combineRegionRecords(int operation, const std::vector<uint8_t> &a, const std::vector<uint8_t> &b) {
    uint8_t *out = nullptr;
    long length = b32_region_combine(operation, a.data(), long(a.size()), b.data(), long(b.size()), &out);
    std::vector<uint8_t> record;
    if (length > 0 && out) record.assign(out, out + length);
    std::free(out);
    return record.size() >= 10 ? record : std::vector<uint8_t>{0, 10, 0, 0, 0, 0, 0, 0, 0, 0};
}
std::vector<uint8_t> offsetRegionRecord(const std::vector<uint8_t> &a, int dh, int dv) {
    uint8_t *out = nullptr;
    long length = b32_region_offset(a.data(), long(a.size()), int16_t(dh), int16_t(dv), &out);
    std::vector<uint8_t> record;
    if (length > 0 && out) record.assign(out, out + length);
    std::free(out);
    return record.size() >= 10 ? record : a;
}
std::vector<uint8_t> rectRegionRecord(int top, int left, int bottom, int right) {
    std::vector<uint8_t> r{0, 10};
    for (int v : {top, left, bottom, right}) r.push_back(uint8_t(uint16_t(v) >> 8)), r.push_back(uint8_t(v));
    return r;
}
}  // namespace b32::appkit
B32_THUNK(_UnionRgn) { combineRegions(c, kB32RegionUnion); }
B32_THUNK(_DiffRgn) { combineRegions(c, kB32RegionDiff); }
B32_THUNK(_XorRgn) { combineRegions(c, kB32RegionXor); }
// Boolean PtInRgn(Point, RgnHandle): a Point is { v, h }, v in the low word.
B32_THUNK(_PtInRgn) {
    uint32_t pt = c.args.u32();
    GuestAddr region = regionOf(c, c.args.ptr());
    std::vector<uint8_t> record = regionRecord(c, region);
    int16_t v, h;
    b32::appkit::splitPoint(pt, v, h);
    c.ret(region && b32_region_contains_point(record.data(), long(record.size()), h, v) == 1);
}
bool b32::appkit::qdPointInRegion(Call &c, GuestAddr handle, int v, int h) {
    GuestAddr region = regionOf(c, handle);
    std::vector<uint8_t> record = regionRecord(c, region);
    return region && b32_region_contains_point(record.data(), long(record.size()), int16_t(h), int16_t(v)) == 1;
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
// Boolean EmptyRect(const Rect *): whether the rect holds no pixel (bottom <= top or right <= left); the rect is only
// read (QuickDraw.h). Bridge32 had emptied it and answered nothing, and CrossCards then never drew its board.
B32_THUNK(_EmptyRect) {
    GuestAddr rect = c.args.ptr();
    bool empty = true;
    if (rect) {
        int16_t top = c.mem.read<int16_t>(rect), left = c.mem.read<int16_t>(rect + 2);
        int16_t bottom = c.mem.read<int16_t>(rect + 4), right = c.mem.read<int16_t>(rect + 6);
        empty = bottom <= top || right <= left;
    }
    c.ret(empty ? 1 : 0);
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
    if (port) copyRect(c.rt, port + b32::appkit::kPortRect, rect);
}
// Boolean EqualRect(const Rect *, const Rect *)
B32_THUNK(_EqualRect) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr();
    bool equal = true;
    for (int i = 0; i < 8; i++) equal = equal && c.mem.read<uint8_t>(a + i) == c.mem.read<uint8_t>(b + i);
    c.ret(equal);
}
// void FillRect(const Rect *): the port's pixels are the game's business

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
// void GetEntryUsage(PaletteHandle, short entry, short *usage, short *tolerance): palettes hold no entries here.
B32_THUNK(_GetEntryUsage) {
    c.args.ptr();
    c.args.i32();
    GuestAddr usage = c.args.ptr(), tolerance = c.args.ptr();
    if (usage) c.mem.write<int16_t>(usage, 0);
    if (tolerance) c.mem.write<int16_t>(tolerance, 0);
}
// void AnimatePalette(WindowRef, CTabHandle, short srcIndex, short dstEntry, short count): there is no colour
// lookup table to animate (every port is direct colour).
B32_THUNK(_AnimatePalette) {
    c.args.ptr();
    c.args.ptr();
    c.args.i32();
    c.args.i32();
    c.args.i32();
}
// void Palette2CTab(PaletteHandle, CTabHandle): the palette holds no colours, so the table is left as it is.
B32_THUNK(_Palette2CTab) {
    c.args.ptr();
    c.args.ptr();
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
// OSErr DMGetDisplayMode(GDHandle, VDSwitchInfoPtr): the screen's mode as the mode list numbers it (DMNewDisplayModeList:
// csData the DisplayModeID, 0x80 and up in the list's order; csMode the depth mode, 0x81 for 32 bits). VDSwitchInfoRec
// is packed the 68k way (Video.h: options align=mac68k): csMode 0, csData 2, csPage 6, csBaseAddr 8, csReserved 12
// (Gold Miner Joe).
B32_THUNK(_DMGetDisplayMode) {
    c.args.ptr();
    GuestAddr info = c.args.ptr();
    std::vector<std::pair<uint32_t, uint32_t>> modes = displayModes();
    NSSize screen = NSScreen.mainScreen.frame.size;
    auto it = std::find(modes.begin(), modes.end(), std::make_pair(uint32_t(screen.width), uint32_t(screen.height)));
    uint32_t index = uint32_t(it == modes.end() ? 0 : it - modes.begin());
    // An emulated mode (DMSetDisplayMode's, BeginFullScreen's or B32_DISPLAY_MODE's) is the one reported.
    int emulatedWidth = 0, emulatedHeight = 0;
    if (appkit::emulatedDisplaySize(emulatedWidth, emulatedHeight)) {
        auto at = std::find(modes.begin(), modes.end(), std::make_pair(uint32_t(emulatedWidth), uint32_t(emulatedHeight)));
        if (at != modes.end()) index = uint32_t(at - modes.begin());
    }
    if (info) {
        c.mem.write<uint16_t>(info + 0, uint16_t(0x80 + kDepthCount - 1));
        c.mem.write<uint32_t>(info + 2, 0x80 + index);
        c.mem.write<uint16_t>(info + 6, 0);
        c.mem.write<uint32_t>(info + 8, 0);
        c.mem.write<uint32_t>(info + 12, 0);
    }
    c.ret(0);
}
// OSErr DMSetDisplayMode(GDHandle, unsigned long mode, unsigned long *depthMode, unsigned long reserved,
// Handle displayState) (Displays.h, 10.4u SDK): mode is a DisplayModeID from the list above (0x80 and up). The screen
// isn't switched: the mode is emulated as BeginFullScreen's is, a borderless window that size filling the screen and
// the main GDevice's gdRect and PixMap bounds that size (the ClueFinders' Toy Store Adventure, 640 x 480, drew in a
// corner of 1440 x 900 when the call was a stub that answered 0). The screen's own mode ends the emulation.
B32_THUNK(_DMSetDisplayMode) {
    c.args.ptr();
    uint32_t mode = c.args.u32();
    std::vector<std::pair<uint32_t, uint32_t>> modes = displayModes();
    constexpr int32_t kParamErr = -50;
    if (mode < 0x80 || mode - 0x80 >= modes.size()) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    auto [width, height] = modes[mode - 0x80];
    NSSize screen = NSScreen.mainScreen.frame.size;
    bool same = width == uint32_t(screen.width) && height == uint32_t(screen.height);
    log("DMSetDisplayMode: %u x %u%s", width, height, same ? ", the screen's" : ", emulated");
    appkit::setEmulatedDisplayMode(same ? 0 : int(width), same ? 0 : int(height));
    appkit::setRequestedDisplaySize(int(width), int(height));
    appkit::setMainDeviceRect(c.rt, same ? 0 : int(width), same ? 0 : int(height));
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
    int32_t graphicsMode = 0;  // GraphicsImportSetGraphicsMode's; the alpha ones (256-260) blend over the port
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

// The AppleScript component ('osa ' 'ascr'): scripts load, and running one answers errAEEventNotHandled, so no Apple
// event goes from a guest's script to another program (Phoenix Ball's asks iTunes what it is playing, and quits at
// the start without the component; a failed call reads as iTunes not playing).
std::unordered_map<GuestAddr, uint32_t> scriptingComponents;  // instance -> the last script id given out
constexpr uint32_t kOSAComponentType = 'osa ';
constexpr int32_t kEventNotHandled = -1708;  // errAEEventNotHandled, MacErrors.h

GuestAddr newScriptingComponent(Call &c) {
    GuestAddr instance = c.heap.calloc(1, 16);
    std::lock_guard guard(importersLock);
    scriptingComponents[instance] = 0;
    static std::once_flag said;
    std::call_once(said, [] { b32::log("AppleScript component: scripts load; none is run (each answers errAEEventNotHandled)"); });
    return instance;
}
bool isScriptingComponent(GuestAddr instance) {
    std::lock_guard guard(importersLock);
    return scriptingComponents.count(instance);
}

const bool importerHookSet = [] {
    b32::closeComponentHook = [](GuestAddr instance) {
        if (b32::appkit::closeCompressionComponent(instance) || b32::appkit::closeGraphicsExporter(instance)) return true;
        std::lock_guard guard(importersLock);
        if (dataHandlers.erase(instance) || scriptingComponents.erase(instance)) return true;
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

// The port's pixels in a rect, read into an ARGB buffer as writePixels writes them, opaque: what an image drawn in
// an alpha graphics mode is blended over.
void readPixels(std::vector<uint8_t> &argb, size_t width, size_t height, const uint8_t *pixels, uint32_t rowBytes,
                int depth, uint32_t order, int top, int left, int bottom, int right) {
    for (int y = std::max(top, 0); y < std::min(bottom, int(height)); y++)
        for (int x = std::max(left, 0); x < std::min(right, int(width)); x++) {
            uint8_t *d = &argb[(size_t(y) * width + size_t(x)) * 4];
            uint8_t r, g, b;
            if (depth == 32) {
                const uint8_t *p = pixels + size_t(y) * rowBytes + size_t(x) * 4;
                if (order == 'BGRA') b = p[0], g = p[1], r = p[2];
                else if (order == 'RGBA') r = p[0], g = p[1], b = p[2];
                else if (order == 'ABGR') b = p[1], g = p[2], r = p[3];
                else r = p[1], g = p[2], b = p[3];
            } else {
                const uint8_t *p = pixels + size_t(y) * rowBytes + size_t(x) * 2;
                uint16_t v = uint16_t(p[0] << 8 | p[1]);
                r = uint8_t(((v >> 10) & 31) * 255 / 31), g = uint8_t(((v >> 5) & 31) * 255 / 31), b = uint8_t((v & 31) * 255 / 31);
            }
            d[0] = 255, d[1] = r, d[2] = g, d[3] = b;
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
    if (type == kOSAComponentType && (subtype == 'ascr' || subtype == 0)) return c.ret(newScriptingComponent(c));
    if (type == 'scdi' || type == 'spit') return c.ret(b32::appkit::newCompressionComponent(c, type, subtype));  // 'spit' exports a movie (movieexport.mm)
    if (type == 'grex')
        if (const GuestAddr exporter = b32::appkit::newGraphicsExporter(c, subtype)) return c.ret(exporter);
    if (type != kGraphicsImporterType) {
        log("OpenDefaultComponent: no '%.4s' '%.4s' component", (char *)&type, (char *)&subtype);
        c.ret(0);
        return;
    }
    c.ret(newImporter(c));
}
// OSErr OpenADefaultComponent(OSType, OSType, ComponentInstance *): OpenDefaultComponent's, with an error when there's
// none (badComponentType, -2005, MacErrors.h: the documentation names none).
B32_THUNK(_OpenADefaultComponent) {
    uint32_t type = c.args.u32(), subtype = c.args.u32();
    GuestAddr out = c.args.ptr();
    GuestAddr instance = b32::openMusicComponent(c.rt, type);
    if (!instance && type == kGraphicsImporterType) instance = newImporter(c);
    if (!instance && type == kOSAComponentType && (subtype == 'ascr' || subtype == 0)) instance = newScriptingComponent(c);
    if (!instance && (type == 'scdi' || type == 'spit')) instance = b32::appkit::newCompressionComponent(c, type, subtype);
    if (!instance && type == 'grex') instance = b32::appkit::newGraphicsExporter(c, subtype);
    if (!instance) log("OpenADefaultComponent: no '%.4s' '%.4s' component", (char *)&type, (char *)&subtype);
    if (out) c.mem.write<uint32_t>(out, instance);
    c.ret(instance ? 0 : uint32_t(-2005));
}
#if defined(B32_GUEST_PPC)
// OSErr CloseComponent(ComponentInstance): audiounit.mm has it for i386 (it closes AudioUnits as well).
B32_THUNK(_CloseComponent) {
    GuestAddr instance = c.args.ptr();
    if (b32::closeComponentHook) b32::closeComponentHook(instance);
    c.ret(0);
}
#endif
// OSAError OSALoad(ComponentInstance, const AEDesc *scriptData, SInt32 modeFlags, OSAID *resultingScriptID): a new
// id for the script, which is not read.
B32_THUNK(_OSALoad) {
    GuestAddr instance = c.args.ptr();
    c.args.ptr(), c.args.u32();
    GuestAddr out = c.args.ptr();
    uint32_t id = 0;
    {
        std::lock_guard guard(importersLock);
        auto it = scriptingComponents.find(instance);
        if (it != scriptingComponents.end()) id = ++it->second;
    }
    if (!id) return c.ret(uint32_t(kNoComponentErr));
    if (out) c.mem.write<uint32_t>(out, id);
    c.ret(0);
}
// OSAError OSADispose(ComponentInstance, OSAID): nothing kept.
B32_THUNK(_OSADispose) { c.ret(isScriptingComponent(c.args.ptr()) ? 0 : uint32_t(kNoComponentErr)); }
// OSAError OSAExecuteEvent(ComponentInstance, const AppleEvent *, OSAID contextID, SInt32 modeFlags, OSAID *result)
// and OSAExecute(ComponentInstance, OSAID compiledScriptID, OSAID contextID, SInt32 modeFlags, OSAID *result): not
// run (above); the result is kOSANullScript (0).
B32_THUNK(_OSAExecuteEvent) {
    GuestAddr instance = c.args.ptr();
    c.args.ptr(), c.args.u32(), c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(isScriptingComponent(instance) ? kEventNotHandled : kNoComponentErr));
}
B32_THUNK(_OSAExecute) {
    GuestAddr instance = c.args.ptr();
    c.args.u32(), c.args.u32(), c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(isScriptingComponent(instance) ? kEventNotHandled : kNoComponentErr));
}
// OSErr GetGraphicsImporterForDataRef(Handle dataRef, OSType dataRefType, ComponentInstance *): a handle data
// reference ('hndl', a handle that holds the handle of the bytes), a URL one ('url ', a C string) or a file's that
// QTNewDataReferenceFromFSRef made ('alis', Pangea Arcade's pictures).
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
    } else if (refType == 'alis') {
        std::string path = b32::appkit::movieDataRefPath(c, ref);
        if (!path.empty()) data = [NSData dataWithContentsOfFile:@(path.c_str())];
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
// ComponentResult GraphicsImportCreateCGImage(GraphicsImportComponent, CGImageRef *, UInt32 flags): the decoded
// image, retained for the caller (Angband's tile pictures).
CGImageRef b32::appkit::importedImage(GuestAddr importer) {
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(importer);
    return imp && decode(*imp) ? CGImageRetain(imp->image) : nullptr;
}
B32_THUNK(_GraphicsImportCreateCGImage) {
    GuestAddr instance = c.args.ptr(), out = c.args.ptr();
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    if (!out) return c.ret(uint32_t(kParamErr));
    if (!imp || !decode(*imp)) {
        c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(kParamErr));
    }
    c.mem.write<uint32_t>(out, c.rt.bridge().toGuest((id)CGImageRetain(imp->image)));
    c.ret(0);
}
// ComponentResult GraphicsImportGetImageCount(GraphicsImportComponent, unsigned long *): the images ImageIO finds
B32_THUNK(_GraphicsImportGetImageCount) {
    GuestAddr instance = c.args.ptr(), out = c.args.ptr();
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    if (!imp || !imp->data) return c.ret(uint32_t(kParamErr));
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)imp->data, nullptr);
    size_t count = source ? CGImageSourceGetCount(source) : 0;
    if (source) CFRelease(source);
    if (out) c.mem.write<uint32_t>(out, uint32_t(count));
    c.ret(0);
}
// ComponentResult GraphicsImportGetImageDescription(GraphicsImportComponent, ImageDescriptionHandle *): a new
// description with the image's size and depth (32, or 40 for grey: ImageCompression.h's 33-40). ImageDescription:
// idSize 0, cType 4, width 32, height 34, hRes 36, vRes 40, frameCount 48, depth 82, clutID 84; 86 bytes.
B32_THUNK(_GraphicsImportGetImageDescription) {
    GuestAddr instance = c.args.ptr(), out = c.args.ptr();
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    if (!imp || !decode(*imp) || !out) return c.ret(uint32_t(kParamErr));
    CGColorSpaceRef space = CGImageGetColorSpace(imp->image);
    bool grey = space && CGColorSpaceGetModel(space) == kCGColorSpaceModelMonochrome;
    GuestAddr handle = c.heap.alloc(4), desc = c.heap.calloc(1, 86);
    c.mem.write<uint32_t>(handle, desc);
    c.mem.write<int32_t>(desc, 86);
    c.mem.write<uint32_t>(desc + 4, 'raw ');
    c.mem.write<int16_t>(desc + 32, int16_t(CGImageGetWidth(imp->image)));
    c.mem.write<int16_t>(desc + 34, int16_t(CGImageGetHeight(imp->image)));
    c.mem.write<int32_t>(desc + 36, 72 << 16);
    c.mem.write<int32_t>(desc + 40, 72 << 16);
    c.mem.write<int16_t>(desc + 48, 1);
    c.mem.write<int16_t>(desc + 82, grey ? 40 : 32);
    c.mem.write<int16_t>(desc + 84, -1);
    c.mem.write<uint32_t>(out, handle);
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
// A version 2 picture holding a picture file as a QuickTime image (opcode 0x8200), its ImageDescription naming the file's own type, as
// QuickTime makes one of a compressed image. DrawPicture here draws such an image through ImageIO (Bug Defender).
GuestAddr b32::appkit::pictureOfFile(Call &c, NSData *file, int w, int h) {
    const uint8_t *fb = static_cast<const uint8_t *>(file.bytes);
    uint32_t type = file.length > 4 && fb[0] == 0x89 && fb[1] == 'P' ? 'png '
                    : file.length > 2 && fb[0] == 0xFF && fb[1] == 0xD8 ? 'jpeg'
                    : file.length > 3 && fb[0] == 'G' && fb[1] == 'I' ? 'gif '
                    : file.length > 2 && (fb[0] == 'I' || fb[0] == 'M') && fb[1] == fb[0] ? 'tiff' : 'png ';
    std::vector<uint8_t> pict;
    auto u16 = [&](uint32_t v) { pict.push_back(uint8_t(v >> 8)), pict.push_back(uint8_t(v)); };
    auto u32 = [&](uint32_t v) { u16(v >> 16), u16(v & 0xffff); };
    auto rect = [&](int t, int l, int b, int r) { u16(uint32_t(t)), u16(uint32_t(l)), u16(uint32_t(b)), u16(uint32_t(r)); };
    u16(0);  // picSize, filled below
    rect(0, 0, h, w);
    u16(0x0011), u16(0x02FF);
    u16(0x0C00), u16(0xFFFE), u16(0), u32(0x00480000), u32(0x00480000), rect(0, 0, h, w), u32(0);
    u16(0x8200);
    size_t lengthAt = pict.size();
    u32(0);
    size_t start = pict.size();
    u16(0);  // version
    const uint32_t matrix[9] = {0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000};
    for (uint32_t v : matrix) u32(v);
    u32(0), rect(0, 0, 0, 0);  // no matte
    u16(0);                    // mode
    rect(0, 0, h, w);          // srcRect
    u32(0), u32(0);            // accuracy, no mask
    // ImageDescription, 86 bytes
    u32(86), u32(type), u32(0), u16(0), u16(0), u16(0), u16(0), u32(0), u32(0), u32(0);
    u16(uint32_t(w)), u16(uint32_t(h)), u32(0x00480000), u32(0x00480000), u32(uint32_t(file.length)), u16(1);
    for (int i = 0; i < 32; i++) pict.push_back(0);
    u16(32), u16(0xFFFF);
    pict.insert(pict.end(), fb, fb + file.length);
    uint32_t length = uint32_t(pict.size() - start);
    for (int i = 0; i < 4; i++) pict[lengthAt + size_t(i)] = uint8_t(length >> (24 - 8 * i));
    if (pict.size() & 1) pict.push_back(0);
    u16(0x00FF);
    pict[0] = uint8_t(pict.size() >> 8), pict[1] = uint8_t(pict.size());
    GuestAddr master = c.heap.calloc(1, 4), block = c.heap.calloc(1, uint32_t(pict.size()));
    c.mem.copyIn(block, pict.data(), pict.size());
    c.mem.write<uint32_t>(master, block);
    return master;
}
// ComponentResult GraphicsImportGetAsPicture(GraphicsImportComponent, PicHandle *)
B32_THUNK(_GraphicsImportGetAsPicture) {
    GuestAddr instance = c.args.ptr(), out = c.args.ptr();
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    if (!imp || !decode(*imp) || !out) return c.ret(uint32_t(-8960));  // codecErr
    c.mem.write<uint32_t>(out, b32::appkit::pictureOfFile(c, imp->data, int(CGImageGetWidth(imp->image)), int(CGImageGetHeight(imp->image))));
    c.ret(0);
}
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
    // A bounds rectangle upside down (top below bottom) or right to left maps the image with a negative scale, so
    // it is drawn mirrored that way: Chopper loads its sprites with top and bottom swapped, upside down as GL wants.
    bool flipV = top > bottom, flipH = left > right;
    if (flipV) std::swap(top, bottom);
    if (flipH) std::swap(left, right);
    // The PixMap's pixelFormat (38): QTNewGWorldFromPtr's 'BGRA', 'RGBA' or 'ABGR'; anything else is ARGB.
    GuestAddr port = imp->port ? imp->port : currentPort;
    GuestAddr pixmapHandle = c.mem.read<uint32_t>(port + b32::appkit::kPortPixMap);
    uint32_t order = pixmapHandle ? c.mem.read<uint32_t>(c.mem.read<uint32_t>(pixmapHandle) + 38) : 0;
    // An alpha graphics mode (graphicsModeStraightAlpha 256 and the others to 260, ImageCompression.h) draws over
    // what the port has: MBS's picture plugin draws Walking Stick's pictures so.
    bool blend = imp->graphicsMode >= 256 && imp->graphicsMode <= 260;
    if (blend) readPixels(argb, width, height, c.mem.ptr<uint8_t>(px.base), px.rowBytes, px.depth, order, top, left, bottom, right);
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    CGContextSetBlendMode(context, blend ? kCGBlendModeNormal : kCGBlendModeCopy);
    CGRect drawn = CGRectMake(left, CGFloat(height) - bottom, right - left, bottom - top);
    if (flipV) CGContextTranslateCTM(context, 0, 2 * drawn.origin.y + drawn.size.height), CGContextScaleCTM(context, 1, -1);
    if (flipH) CGContextTranslateCTM(context, 2 * drawn.origin.x + drawn.size.width, 0), CGContextScaleCTM(context, -1, 1);
    CGContextDrawImage(context, drawn, imp->image);
    CGContextRelease(context);
    writePixels(argb, width, height, c.mem.ptr<uint8_t>(px.base), px.rowBytes, px.depth, order, top, left, bottom, right);
    c.ret(0);
}
// OSErr DecompressImage(Ptr data, ImageDescriptionHandle, PixMapHandle dst, const Rect *srcRect, const Rect *dstRect,
// short mode, RgnHandle mask): JPEG (or any image ImageIO reads) into a PixMap, scaled to dstRect (or the
// PixMap's bounds). ImageDescription: cType 4, width 32, height 34, dataSize 44; PixMap: baseAddr 0, rowBytes 4
// (flag bits above 0x3fff), bounds 6, pixelSize 32, pixelFormat 38. Nanosaur 2's model and terrain textures.
B32_THUNK(_DecompressImage) {
    GuestAddr data = c.args.ptr(), descHandle = c.args.ptr(), pmHandle = c.args.ptr();
    GuestAddr srcRect = c.args.ptr();
    GuestAddr dstRect = c.args.ptr();
    int mode = int16_t(c.args.i32());
    GuestAddr maskHandle = c.args.ptr();
    // A PixMap's own pixels, described by MakeImageDescriptionForPixMap: SuperCard draws all its pictures so.
    if (b32::appkit::copyDescribedPixMap(c, data, descHandle, pmHandle ? c.mem.read<uint32_t>(pmHandle) : 0, srcRect, dstRect, mode, maskHandle))
        return c.ret(0);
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
// ComponentResult GraphicsImportSetGraphicsMode(GraphicsImportComponent, long mode, const RGBColor *opColor)
// (the colour is not used: graphicsModeStraightAlphaBlend's weight is taken as full)
B32_THUNK(_GraphicsImportSetGraphicsMode) {
    GuestAddr instance = c.args.ptr();
    int32_t mode = c.args.i32();
    std::lock_guard guard(importersLock);
    Importer *imp = importerFor(instance);
    if (!imp) return c.ret(uint32_t(kParamErr));
    imp->graphicsMode = mode;
    c.ret(0);
}
// OSErr GetImageDescriptionCTable(ImageDescriptionHandle, CTabHandle *): a direct image has none.
B32_THUNK(_GetImageDescriptionCTable) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
// Boolean QDIsPortBufferDirty(CGrafPtr): taken to be, so that a program that flushes only then does (SuperCard).
B32_THUNK(_QDIsPortBufferDirty) {
    c.args.ptr();
    c.ret(1);
}
// Boolean IsPortPictureBeingDefined(CGrafPtr): between OpenPicture and ClosePicture.
B32_THUNK(_IsPortPictureBeingDefined) {
    GuestAddr port = c.args.ptr();
    std::lock_guard guard(recordingLock);
    c.ret(recording.handle && (port == recording.world || port == recording.savedPort) ? 1 : 0);
}
// void SetPt(Point *, short h, short v)
B32_THUNK(_SetPt) {
    GuestAddr out = c.args.ptr();
    int16_t h = int16_t(c.args.i32()), v = int16_t(c.args.i32());
    if (!out) return;
    c.mem.write<int16_t>(out, v);
    c.mem.write<int16_t>(out + 2, h);
}
// void FetchFontInfo(SInt16 font, SInt16 size, SInt16 style, FontInfo *): as GetFontInfo, for the font named.
B32_THUNK(_FetchFontInfo) {
    int16_t family = int16_t(c.args.i32()), size = int16_t(c.args.i32()), style = int16_t(c.args.i32());
    GuestAddr out = c.args.ptr();
    CTFontRef font = b32::appkit::copyQuickDrawFont(family, size, style);
    const int16_t info[4] = {int16_t(std::lround(CTFontGetAscent(font))), int16_t(std::lround(CTFontGetDescent(font))),
                             int16_t(std::lround(CGRectGetWidth(CTFontGetBoundingBox(font)))),
                             int16_t(std::lround(CTFontGetLeading(font)))};
    CFRelease(font);
    if (out) c.mem.writeArray<int16_t>(out, info, 4);
    c.ret(0);
}
// OSStatus FMGetFontFamilyTextEncoding(FMFontFamily, TextEncoding *): Mac Roman (0), as the text calls here read it.
B32_THUNK(_FMGetFontFamilyTextEncoding) {
    c.args.i32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
// Boolean QDIsPortBuffered(CGrafPtr): every window is, on Mac OS X.
B32_THUNK(_QDIsPortBuffered) {
    c.args.ptr();
    c.ret(1);
}

// --- NSQuickDrawView's port and CopyBits ----------------------------------------------------------------------
// A view's port (-[NSQuickDrawView qdPort]) has 32-bit pixels of the guest's own, which the guest draws into or
// CopyBits copies into (Allegro 4's windowed driver: Pyjamarama), shown as the view's layer after each copy and
// QDFlushPortBuffer. Pixels are the guest's: 32-bit xRGB in the guest's byte order.
// On Mac OS X the port is its window's, and its pixels, locked with LockPortBits, are the whole window, title bar
// included, from the window's top: the PixMap's bounds start above the port's rect by the title bar's height. Allegro
// writes into them so (base address plus (the window frame's height - the game's) rows, qzwindow.m's
// prepare_window_for_animation and osx_update_dirty_lines), so a buffer of only the view's height had the picture
// written a title bar's height past its end, over the next heap blocks: the port itself, and the game thread's
// packfiles, bitmaps and palette (Pyjamarama's crashes at different places from run to run). The pixels here are
// laid out the same way: rows for the window's frame above the view's, and the view's area shown.

#include "core/objc/Bridge.h"
#include "core/objc/Dispatch.h"

#include <objc/runtime.h>

namespace {

struct ViewPort {
    NSView *view;
    GuestAddr base;                    // the buffer's first row: the window frame's top
    uint32_t width, height, rowBytes;  // the view's area
    uint32_t above, left;              // where the view's area is in the pixels: rows from the frame's top, and columns
};
std::mutex viewPortsLock;
std::unordered_map<GuestAddr, ViewPort> viewPorts;        // port -> its view and pixels
std::unordered_map<void *, GuestAddr> portOfView;          // NSView * -> port
// A port's pixels as copied at the guest's flush, waiting for the main thread to put them in the view; a block is queued
// only while none is waiting, and it shows the newest copy.
struct PendingPicture {
    std::mutex lock;
    CFDataRef data = nullptr;
};
std::unordered_map<GuestAddr, PendingPicture *> showPending;  // port -> its picture waiting to be shown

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
    // Where the view is in the window's frame, as the guest will be told it ([NSWindow frame]). SDL 1.2 given a view of the
    // program's writes at the view's place in the window's rows. Movie Effects has it at the top right, and with rows of the
    // view's width, and the view taken to be at the frame's bottom left, its picture was written outside the part shown.
    uint32_t above = 0, left = 0, across = width, down = height;
    if (NSWindow *window = view.window) {
        const NSRect at = [view convertRect:view.bounds toView:nil];
        above = uint32_t(std::max<CGFloat>(0, window.frame.size.height - NSMaxY(at)));
        left = uint32_t(std::max<CGFloat>(0, NSMinX(at)));
        across = std::max(left + width, uint32_t(window.frame.size.width));
        down = std::max(above + height, uint32_t(window.frame.size.height)) - above;
    }
    // A further margin below, so a window that grows after this doesn't take the picture past the buffer again.
    constexpr uint32_t kMarginRows = 64;
    uint32_t rowBytes = across * 4;
    GuestAddr base = rt.heap().calloc(above + down + kMarginRows, rowBytes);
    GuestAddr mapBounds = rt.heap().calloc(1, 8), portRect = rt.heap().calloc(1, 8);
    writeRect(rt, mapBounds, -int16_t(above), -int16_t(left), int16_t(down), int16_t(across - left));
    writeRect(rt, portRect, 0, 0, int16_t(height), int16_t(width));
    GuestAddr viewMap = newPixMapHandle(rt, base, rowBytes, mapBounds, 32);
    markHostOrder(rt, viewMap);
    GuestAddr port = newWorldPort(rt, viewMap, portRect);
    viewPorts[port] = {view, base, width, height, rowBytes, above, left};
    portOfView[(__bridge void *)view] = port;
    showPending[port] = new PendingPicture;
    [view retain];
    log("NSQuickDrawView port 0x%08x: %ux%u, %u rows down and %u columns across in the window's frame", port, width, height, above, left);
    return port;
}

// The port whose pixels start at base, or 0.
GuestAddr viewPortWithBase(GuestAddr base) {
    std::lock_guard guard(viewPortsLock);
    for (auto &[port, vp] : viewPorts)
        if (vp.base == base) return port;
    return 0;
}

// Puts a view port's pixels in its view. They are copied here, when the guest flushes, and shown on the main thread:
// copied there instead, they were whatever the guest had drawn since, and Kuklomenos, which erases each frame by
// drawing it again in black after SDL_Flip, showed an empty field most of the time.
void showViewPort(Runtime &rt, GuestAddr port) {
    ViewPort vp;
    PendingPicture *pending;
    {
        std::lock_guard guard(viewPortsLock);
        auto it = viewPorts.find(port);
        if (it == viewPorts.end()) return;
        vp = it->second;
        pending = showPending[port];
    }
    // From the view's first pixel to its last: the last row ends at the view's right edge.
    CFDataRef copied = CFDataCreate(nullptr, rt.mem().ptr<UInt8>(vp.base + vp.above * vp.rowBytes + vp.left * 4),
                                    CFIndex(size_t(vp.rowBytes) * (vp.height - 1) + vp.width * 4));
    {
        std::lock_guard guard(pending->lock);
        bool queued = pending->data != nullptr;
        if (queued) CFRelease(pending->data);
        pending->data = copied;
        if (queued) return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        CFDataRef data;
        {
            std::lock_guard guard(pending->lock);
            data = pending->data;
            pending->data = nullptr;
        }
        if (!data) return;
        // A view made smaller after its port was made (an SDL 1.2 game setting a smaller video mode in the same
        // window: Fish Fillets' levels) shows the part of the pixels it now covers; the guest still writes rows of
        // the port's rowBytes. Scaling the whole port into it shrank the picture and kept the old one's edges.
        NSSize now = vp.view.bounds.size;
        uint32_t width = vp.width, height = vp.height;
        if (now.width >= 1 && now.height >= 1) {
            width = std::min(width, uint32_t(now.width));
            height = std::min(height, uint32_t(now.height));
        }
        CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
#if defined(B32_GUEST_BIG_ENDIAN)
        CGBitmapInfo info = kCGBitmapByteOrder32Big | CGBitmapInfo(kCGImageAlphaNoneSkipFirst);
#else
        CGBitmapInfo info = kCGBitmapByteOrder32Little | CGBitmapInfo(kCGImageAlphaNoneSkipFirst);
#endif
        CGImageRef image = CGImageCreate(width, height, 8, 32, vp.rowBytes, space, info, provider, nullptr, false,
                                         kCGRenderingIntentDefault);
        vp.view.wantsLayer = YES;
        CALayer *shown = vp.view.layer;
        // The port's pixels were the window's on Mac OS X, so what a program flushed was over the view's subviews. Movie Effects
        // has a black color well in the view as its backdrop. The picture is above them in a layer of its own.
        bool covered = false;
        for (NSView *inside in vp.view.subviews) covered |= !inside.hidden;
        static const char kPictureLayer = 0;
        CALayer *above = objc_getAssociatedObject(vp.view, &kPictureLayer);
        if (covered || above) {
            if (!above) {
                above = [CALayer layer];
                above.zPosition = 1000;
                above.actions = @{@"contents" : [NSNull null], @"bounds" : [NSNull null], @"position" : [NSNull null]};
                objc_setAssociatedObject(vp.view, &kPictureLayer, above, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            if (above.superlayer != shown) [shown addSublayer:above];
            above.frame = shown.bounds;
            shown = above;
        }
        shown.contentsGravity = kCAGravityResize;
        shown.magnificationFilter = kCAFilterNearest;
        shown.contents = (__bridge id)image;
        CGImageRelease(image);
        CGColorSpaceRelease(space);
        CGDataProviderRelease(provider);
        CFRelease(data);
    });
}

}  // namespace

B32_OVERRIDE_WHEN(isQuickDrawView, "qdPort") { o.c.ret(viewPortOf(o.c.rt, (NSView *)o.receiver)); }

// OSErr LockPortBits(GrafPtr), UnlockPortBits(GrafPtr): the pixels never move.
B32_THUNK(_LockPortBits) { c.args.ptr(); c.ret(0); }
B32_THUNK(_UnlockPortBits) { c.args.ptr(); c.ret(0); }
// const BitMap *GetPortBitMapForCopyBits(CGrafPtr): the port's PixMap itself.
B32_THUNK(_GetPortBitMapForCopyBits) {
    GuestAddr port = c.args.ptr();
    b32::appkit::syncWindowPort(c.rt, port);  // a window's: the screen's pixels at its place
    GuestAddr handle = c.mem.read<uint32_t>(port + b32::appkit::kPortPixMap);
    c.ret(handle ? c.mem.read<uint32_t>(handle) : 0);
}
// void GetQDGlobalsScreenBits(BitMap *): the screen's PixMap, as a BitMap { baseAddr, rowBytes, bounds }.
B32_THUNK(_GetQDGlobalsScreenBits) {
    GuestAddr out = c.args.ptr();
    b32::appkit::screenFramebuffer(c.rt);
    GuestAddr map = c.mem.read<uint32_t>(b32::appkit::screenPixMap(c.rt));
    for (uint32_t i = 0; i < 14; i++) c.mem.write<uint8_t>(out + i, c.mem.read<uint8_t>(map + i));
    c.ret(out);  // the BitMap it was given, which Praat reads from
}
// CGrafPtr CreateNewPortForCGDisplayID(UInt32 display): a port over the screen's pixels, the PixMap
// GetQDGlobalsScreenBits gives, its rect the screen's (RezLib makes one for the screen it switches).
B32_THUNK(_CreateNewPortForCGDisplayID) {
    c.args.u32();
    b32::appkit::screenFramebuffer(c.rt);
    GuestAddr handle = b32::appkit::screenPixMap(c.rt);
    GuestAddr map = c.mem.read<uint32_t>(handle);
    GuestAddr bounds = c.heap.calloc(1, 8);
    copyRect(c.rt, bounds, map + 6);
    c.ret(newWorldPort(c.rt, handle, bounds));
}
// Boolean QDDone(GrafPtr): drawing here is done when the call returns.
B32_THUNK(_QDDone) { c.args.ptr(); c.ret(1); }

namespace b32::appkit {
// After CopyBits (qddraw.mm) into a map: a view's port with those pixels is shown, or the windows on the screen.
void showAfterCopyInto(Runtime &rt, GuestAddr dstBase) {
    if (GuestAddr port = viewPortWithBase(dstBase)) showViewPort(rt, port);
    else if (dstBase == rt.mem().read<uint32_t>(rt.mem().read<uint32_t>(b32::appkit::screenPixMap(rt)))) b32::appkit::showCarbonWindows(rt);
}
}  // namespace b32::appkit

void showViewPortIfAny(Runtime &rt, GuestAddr port) {
    if (!b32::appkit::showCarbonWindowPort(rt, port)) showViewPort(rt, port);
}
// OSStatus QDGetDirtyRegion(CGrafPtr, RgnHandle): the whole port, as no dirty region is recorded here; every flush shows
// the port entire (QDFlushPortBuffer). OSStatus QDSetDirtyRegion(CGrafPtr, RgnHandle): nothing to record (Picture
// Puzzle's Real Studio framework).
B32_THUNK(_QDGetDirtyRegion) {
    GuestAddr port = c.args.ptr(), region = c.args.ptr();
    if (!port || !region) return c.ret(uint32_t(int32_t(-50)));
    GuestAddr r = port + b32::appkit::kPortRect;
    setRectRegion(c, region, c.mem.read<int16_t>(r), c.mem.read<int16_t>(r + 2), c.mem.read<int16_t>(r + 4), c.mem.read<int16_t>(r + 6));
    c.ret(0);
}
B32_THUNK(_QDSetDirtyRegion) { c.ret(0); }
