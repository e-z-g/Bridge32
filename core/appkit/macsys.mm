// The system calls SDL-style Mac games make: displays, the Carbon odds and ends
// that survived, IOKit HID and force feedback.
//
// Guest code never captures the display or changes its mode; those calls
// succeed and do nothing, so a misbehaving guest can't take over the screen.
// HID presents a keyboard and a mouse of Bridge32's own and no game controllers.

#include "core/GuestClock.h"
#include "core/Log.h"
#include "core/objc/Dispatch.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/appkit/Carbon.h"
#include "core/thunks/CTable.h"
#include "core/thunks/Discs.h"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <ApplicationServices/ApplicationServices.h>
#include <Carbon/Carbon.h>
#include <CoreVideo/CoreVideo.h>
#include <ImageIO/ImageIO.h>
#include <OpenGL/OpenGL.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <sys/sysctl.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <deque>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

using namespace b32;
using namespace b32::objc;

namespace {
Bridge &bridge(Call &c) { return c.rt.bridge(); }
void *process() { return RTLD_DEFAULT; }

const CFunction kDisplays[] = {
    {"CGMainDisplayID", "u:"},
#if !defined(B32_GUEST_BIG_ENDIAN)
    {"CGGetOnlineDisplayList", "i:upp"},
    {"CGGetActiveDisplayList", "i:upp"},
#endif
    {"CGDisplayIsMain", "i:u"},
    {"CGDisplayPrimaryDisplay", "u:u"},
    {"CGDisplayMirrorsDisplay", "u:u"},
    {"CGDisplayIDToOpenGLDisplayMask", "u:u"},
    {"CGDisplayUnitNumber", "u:u"},
    {"CGDisplayVendorNumber", "u:u"},
    {"CGDisplayModelNumber", "u:u"},
    {"CGShieldingWindowLevel", "i:"},
    {"CGWindowLevelForKey", "i:i"},
#if !defined(B32_GUEST_BIG_ENDIAN)
    {"CGGetDisplayTransferByTable", "i:uuppppp"},
#endif
    {"CGAssociateMouseAndMouseCursorPosition", "i:u"},
    {"CGDisplayHideCursor", "i:u"},
    {"CGDisplayShowCursor", "i:u"},
    {"CGCursorIsVisible", "u:"},
    {"CFRunLoopRunInMode", "i:odu"},
};

// Not available any more; SDL only used it to name the pixel format.
CFStringRef copyPixelEncoding(CGDisplayModeRef) { return CFSTR("--------RRRRRRRRGGGGGGGGBBBBBBBB"); }
}  // namespace

B32_C_FUNCTIONS(kDisplays, process);

B32_THUNK(_CGDisplayModeCopyPixelEncoding) {
    c.args.ptr();
    c.ret(bridge(c).toGuest((id)copyPixelEncoding(nullptr)));
}

// CGError CGDisplayRegisterReconfigurationCallback(CGDisplayReconfigurationCallBack, void *userInfo),
// CGDisplayRemoveReconfigurationCallback(the same): the guest's displays are fixed for the run (an emulated mode is
// set by the guest itself), so the callback is kept by no one and never called (Adobe AIR 3.5).
B32_THUNK(_CGDisplayRegisterReconfigurationCallback) { c.ret(0); }
B32_THUNK(_CGDisplayRemoveReconfigurationCallback) { c.ret(0); }
B32_THUNK(_CGDisplayBounds) {
    StructResult out(c, 16);
    CGRect r = CGDisplayBounds(c.args.u32());
    int width, height;
    // The display the game believes in: an emulated mode, or its full-screen picture's size (Irrlicht's Mac device
    // takes its screen height from here after CGLSetFullScreen and measures the pointer against it: Puzzle Moppet).
    if (appkit::gameDisplaySize(width, height)) r = CGRectMake(0, 0, width, height);
    c.mem.write<float>(out, float(r.origin.x));
    c.mem.write<float>(out + 4, float(r.origin.y));
    c.mem.write<float>(out + 8, float(r.size.width));
    c.mem.write<float>(out + 12, float(r.size.height));
}
// The display's size is the emulated mode's while one is in force (appkit::setEmulatedDisplayMode).
// boolean_t CGDisplayIsActive(CGDirectDisplayID), CGDisplayIsAsleep.
B32_THUNK(_CGDisplayIsActive) { c.ret(CGDisplayIsActive(c.args.u32())); }
B32_THUNK(_CGDisplayIsOnline) { c.ret(CGDisplayIsOnline(c.args.u32())); }
B32_THUNK(_CGDisplayIsInMirrorSet) { c.ret(CGDisplayIsInMirrorSet(c.args.u32())); }
B32_THUNK(_CGOpenGLDisplayMaskToDisplayID) { c.ret(CGOpenGLDisplayMaskToDisplayID(c.args.u32())); }
B32_THUNK(_CGDisplayIsAsleep) { c.ret(CGDisplayIsAsleep(c.args.u32())); }
B32_THUNK(_CGDisplayPixelsWide) {
    CGDirectDisplayID display = c.args.u32();
    int width, height;
    c.ret(uint32_t(appkit::gameDisplaySize(width, height) ? width : CGDisplayPixelsWide(display)));
}
B32_THUNK(_CGDisplayPixelsHigh) {
    CGDirectDisplayID display = c.args.u32();
    int width, height;
    c.ret(uint32_t(appkit::gameDisplaySize(width, height) ? height : CGDisplayPixelsHigh(display)));
}
B32_THUNK(_CGDisplayScreenSize) {
    StructResult out(c, 8);
    CGSize s = CGDisplayScreenSize(c.args.u32());
    c.mem.write<float>(out, float(s.width));
    c.mem.write<float>(out + 4, float(s.height));
}
B32_THUNK(_CGWarpMouseCursorPosition) {
    float x = c.args.structFloat();  // a CGPoint passed by value
    CGPoint point = CGPointMake(x, c.args.structFloat());
    point = appkit::gameScreenPoint(point);
    c.ret(appkit::scriptedPointerWarped(point.x, point.y) ? kCGErrorSuccess : CGWarpMouseCursorPosition(point));
}
// The old event status driver (10.5 event_status_driver.h) and IOHIDLib.h's acceleration calls (Bug Defender saves
// the mouse's acceleration and sets its own). The handle is a number; the acceleration is read from the user's
// settings and never set, since that would change the Mac's own mouse; NXGet/SetMouseScaling the header calls
// unsupported, so no scale levels.
B32_THUNK(_NXOpenEventStatus) { c.ret(1); }
B32_THUNK(_NXCloseEventStatus) { c.args.u32(); }
B32_THUNK(_NXGetMouseScaling) {
    c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, 0);  // numScaleLevels
}
B32_THUNK(_NXSetMouseScaling) { c.args.u32(); }
// kern_return_t IOHIDGetAccelerationWithKey(io_connect_t, CFStringRef key, double *), IOHIDSetAccelerationWithKey(
// io_connect_t, CFStringRef key, double)
B32_THUNK(_IOHIDGetAccelerationWithKey) {
    c.args.u32();
    NSString *key = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    double value = 0;
    if ([key isKindOfClass:[NSString class]]) {
        id stored = [[NSUserDefaults standardUserDefaults] persistentDomainForName:NSGlobalDomain][key];
        if ([stored respondsToSelector:@selector(doubleValue)]) value = [stored doubleValue];
    }
    if (out) c.mem.write<double>(out, value);
    c.ret(0);
}
B32_THUNK(_IOHIDSetAccelerationWithKey) {
    c.args.u32();
    c.args.ptr();
    c.args.f64();
    c.ret(0);
}
// kern_return_t IOHIDSetMouseLocation(io_connect_t, int x, int y): as CGWarpMouseCursorPosition.
B32_THUNK(_IOHIDSetMouseLocation) {
    c.args.u32();
    int x = c.args.i32(), y = c.args.i32();
    CGPoint point = appkit::gameScreenPoint(CGPointMake(x, y));
    if (!appkit::scriptedPointerWarped(point.x, point.y)) CGWarpMouseCursorPosition(point);
    c.ret(0);
}
// CGError CGSetLocalEventsSuppressionInterval(CFTimeInterval): how long the mouse stays still after
// a warp; mouse-look games set it to 0.
B32_THUNK(_CGSetLocalEventsSuppressionInterval) {
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
    CGEventSourceSetLocalEventsSuppressionInterval(source, c.args.f64());
    if (source) CFRelease(source);
    c.ret(0);
}
// void CGGetLastMouseDelta(int32_t *dx, int32_t *dy): the host's, which is the last mouse event's
// movement, as it was.
B32_THUNK(_CGGetLastMouseDelta) {
    GuestAddr dxOut = c.args.ptr(), dyOut = c.args.ptr();
    int32_t dx = 0, dy = 0;
    CGGetLastMouseDelta(&dx, &dy);
    // During a scripted run (B32_CLICKS) the movement is the scripted pointer's: the first call pins a full-screen
    // game's relative pointer to its top left corner (SDL 1.2 moves its pointer by these deltas alone in full
    // screen, and in a window while it holds the mouse), and each later one moves it by the change since the last.
    // For a tenth of a second after the pin the calls answer no movement: SDL adds up the deltas of one pass over
    // its events and posts their sum, so a move asked for in the same pass would cancel against the pin (OpenArena's
    // first click, whose events come with those its warp sends). The scripted click's second movement event, 0.15 s
    // after the first, then brings the move in a pass of its own.
    double x, y;
    if (appkit::scriptedContentPoint(x, y)) {
        static bool pinned = false;
        static double lastX = 0, lastY = 0;
        static std::chrono::steady_clock::time_point pinnedAt;
        if (!pinned) {
            pinned = true;
            pinnedAt = std::chrono::steady_clock::now();
            dx = dy = -20000;
        } else if (std::chrono::steady_clock::now() - pinnedAt < std::chrono::milliseconds(100)) {
            dx = dy = 0;
        } else {
            dx = int32_t(std::lround(x - lastX));
            dy = int32_t(std::lround(y - lastY));
            lastX = x;
            lastY = y;
        }
    }
    static const bool traceDeltas = getenv("B32_TRACE_EVENTS") != nullptr;
    if (traceDeltas) {
        double sx = 0, sy = 0;
        bool have = appkit::scriptedContentPoint(sx, sy);
        log("CGGetLastMouseDelta -> %d,%d (scripted point %s %.0f,%.0f)", dx, dy, have ? "at" : "none", sx, sy);
    }
    if (dxOut) c.mem.write<int32_t>(dxOut, dx);
    if (dyOut) c.mem.write<int32_t>(dyOut, dy);
}
B32_THUNK(_CGDisplayMoveCursorToPoint) {
    uint32_t display = c.args.u32();
    float x = c.args.structFloat();
    CGPoint point = appkit::gameScreenPoint(CGPointMake(x, c.args.structFloat()));
    CGRect bounds = CGDisplayBounds(display);
    if (appkit::scriptedPointerWarped(bounds.origin.x + point.x, bounds.origin.y + point.y)) return c.ret(kCGErrorSuccess);
    c.ret(CGDisplayMoveCursorToPoint(display, point));
}

#if defined(B32_GUEST_BIG_ENDIAN)
// The display lists and the gamma table are arrays of 32-bit integers and floats,
// written to the guest in its byte order.
namespace {
void displayList(Call &c, bool active) {
    uint32_t maximum = c.args.u32();
    GuestAddr out = c.args.ptr(), count = c.args.ptr();
    std::vector<CGDirectDisplayID> ids(maximum);
    uint32_t n = 0;
    CGError error = active ? CGGetActiveDisplayList(maximum, ids.data(), &n) : CGGetOnlineDisplayList(maximum, ids.data(), &n);
    if (out) c.mem.writeArray<uint32_t>(out, ids.data(), std::min(n, maximum));
    if (count) c.mem.write<uint32_t>(count, n);
    c.ret(uint32_t(error));
}
}  // namespace
B32_THUNK(_CGGetActiveDisplayList) { displayList(c, true); }
B32_THUNK(_CGGetOnlineDisplayList) { displayList(c, false); }
#endif
// CGError CGGetDisplaysWithRect(CGRect, uint32_t max, CGDirectDisplayID *displays, uint32_t *count): the rect comes as
// four 32-bit floats in argument words (a struct by value), asked of the host (RezLib, Bubble Trouble's resolution
// library, finds its screen so; for i386 programs too: MBS's DisplayMBS asks for it first, and without it Walking
// Stick said its display wasn't set to millions of colours).
B32_THUNK(_CGGetDisplaysWithRect) {
    float f[4];
    for (float &v : f) {
        uint32_t bits = c.args.u32();
        std::memcpy(&v, &bits, 4);
    }
    uint32_t maximum = c.args.u32();
    GuestAddr out = c.args.ptr(), count = c.args.ptr();
    std::vector<CGDirectDisplayID> ids(std::max<uint32_t>(maximum, 1));
    uint32_t n = 0;
    CGError error = CGGetDisplaysWithRect(CGRectMake(f[0], f[1], f[2], f[3]), maximum, ids.data(), &n);
    if (out) c.mem.writeArray<uint32_t>(out, ids.data(), std::min(n, maximum));
    if (count) c.mem.write<uint32_t>(count, n);
    c.ret(uint32_t(error));
}
// size_t CGDisplayBitsPerPixel(display): 32, the depth the screen's pixels have here, or 8 in an 8-bit mode.
namespace {
bool inPaletteModeNow();
}  // namespace
B32_THUNK(_CGDisplayBitsPerPixel) {
    c.args.u32();
    c.ret(inPaletteModeNow() ? 8 : 32);
}
#if defined(B32_GUEST_BIG_ENDIAN)
// CGError CGGetDisplayTransferByTable(display, capacity, red[], green[], blue[], uint32_t *sampleCount)
B32_THUNK(_CGGetDisplayTransferByTable) {
    uint32_t display = c.args.u32(), capacity = c.args.u32();
    GuestAddr tables[3] = {c.args.ptr(), c.args.ptr(), c.args.ptr()};
    GuestAddr countOut = c.args.ptr();
    std::vector<CGGammaValue> channels[3] = {std::vector<CGGammaValue>(capacity), std::vector<CGGammaValue>(capacity),
                                             std::vector<CGGammaValue>(capacity)};
    uint32_t samples = 0;
    CGError error = CGGetDisplayTransferByTable(display, capacity, channels[0].data(), channels[1].data(), channels[2].data(), &samples);
    for (int i = 0; i < 3; i++)
        if (tables[i]) c.mem.writeArray<float>(tables[i], channels[i].data(), std::min(samples, capacity));
    if (countOut) c.mem.write<uint32_t>(countOut, samples);
    c.ret(uint32_t(error));
}
#endif

// The legacy display modes, CFDictionaries of the main display's width, height,
// depth and refresh rate. Modes are only described, never switched to: a game
// asking for another size gets a dictionary saying so, and its picture is
// scaled to the screen (aglSetFullScreen).
namespace {
// The keys are CGDirectDisplay.h's (10.6 SDK), the flags those of a mode that is valid, safe and plain: Back to the
// Future's engine keeps only modes marked safe for the hardware and not stretched, and with none its settings menu
// stopped on a nil list of resolutions and the main menu never opened (8 December 2026).
// "Mode" (kCGDisplayMode) is the mode's number, one for each size here: AmbrosiaTools takes no mode without it (Apeiron X).
NSDictionary *modeDictionary(size_t width, size_t height, double refresh) {
    return @{@"Mode" : @(int(width << 13 | height)), @"Width" : @(width), @"Height" : @(height), @"BitsPerPixel" : @32, @"BitsPerSample" : @8,
             @"SamplesPerPixel" : @3, @"RefreshRate" : @(refresh), @"UsableForDesktopGUI" : @YES,
             @"kCGDisplayBytesPerRow" : @(width * 4), @"IOFlags" : @(0x1 | 0x2), @"kCGDisplayModeIsSafeForHardware" : @YES,
             @"kCGDisplayModeIsInterlaced" : @NO, @"kCGDisplayModeIsStretched" : @NO, @"kCGDisplayModeIsTelevisionOutput" : @NO};
}
}  // namespace
namespace {
std::mutex paletteModeLock;
int paletteWidth = 0, paletteHeight = 0;  // 0: no 8-bit mode
uint32_t displayPalette[256];             // 0xAARRGGBB, as the frame buffer's 32-bit pixels are read
NSDictionary *paletteModeDictionary(size_t width, size_t height) {
    static NSMutableDictionary<NSString *, NSDictionary *> *kept = [[NSMutableDictionary alloc] init];
    NSString *key = [NSString stringWithFormat:@"%zux%zu", width, height];
    @synchronized(kept) {
        if (!kept[key]) {
            NSMutableDictionary *mode = [modeDictionary(width, height, 60) mutableCopy];
            mode[@"BitsPerPixel"] = @8;
            mode[@"SamplesPerPixel"] = @1;
            mode[@"kCGDisplayBytesPerRow"] = @(width);
            kept[key] = [mode autorelease];
        }
        return kept[key];
    }
}
bool inPaletteMode(int &width, int &height) {
    std::lock_guard guard(paletteModeLock);
    width = paletteWidth, height = paletteHeight;
    return paletteWidth > 0;
}
bool inPaletteModeNow() {
    int w, h;
    return inPaletteMode(w, h);
}
}  // namespace
// The modes offered, for CGDisplayAvailableModes and 10.6's CGDisplayMode calls (SDL 2's) alike: the sizes games of
// the day offered, up to the screen's, and the screen's own, as dictionaries. A host mode (none is handed out now)
// is read as itself. The 16:10 sizes 1024 x 640 and 1152 x 720 are there because SDL 1.2 takes the smallest mode
// that holds the size asked for, and a program may lay out its picture against that mode's height: Super Crate Box's
// GameMaker runner asks for 960 x 640, and with 1024 x 768 its surfaces' viewports were 128 rows too high.
namespace {
NSArray *modeList(CGDirectDisplayID display) {
    size_t screenWidth = CGDisplayPixelsWide(display), screenHeight = CGDisplayPixelsHigh(display);
    static const size_t sizes[][2] = {{640, 480}, {800, 600}, {1024, 640}, {1024, 768}, {1152, 720}, {1152, 864}, {1280, 720}, {1280, 800},
                                      {1280, 960}, {1280, 1024}, {1440, 900}, {1600, 1200}, {1680, 1050}, {1920, 1080},
                                      {1920, 1200}};
    static NSMutableDictionary<NSNumber *, NSArray *> *lists = [[NSMutableDictionary alloc] init];
    if (NSArray *kept = lists[@(display)]) return kept;
    NSMutableArray *modes = [NSMutableArray array];
    for (const auto &size : sizes)
        if (size[0] <= screenWidth && size[1] <= screenHeight && !(size[0] == screenWidth && size[1] == screenHeight))
            [modes addObject:modeDictionary(size[0], size[1], 60)];
    [modes addObject:modeDictionary(screenWidth, screenHeight, 60)];
    lists[@(display)] = modes;  // kept, as the system's modes would be while the guest holds them
    return modes;
}
// The listed mode of a size, the one CGDisplayAvailableModes holds, else the smallest listed that holds the size, else
// a new one: CGDisplayBestModeForParameters gave one of the system's own list, and No Gravity finds the mode it was
// given in that list by its address, then switches to it (a new dictionary was in no list, and it switched to NULL).
NSDictionary *listedMode(CGDirectDisplayID display, size_t width, size_t height, double refresh) {
    NSDictionary *best = nil;
    for (NSDictionary *mode in modeList(display)) {
        size_t w = [mode[@"Width"] unsignedLongValue], h = [mode[@"Height"] unsignedLongValue];
        if (w == width && h == height) return mode;
        if (w >= width && h >= height && (!best || w * h < [best[@"Width"] unsignedLongValue] * [best[@"Height"] unsignedLongValue]))
            best = mode;
    }
    return best ?: modeDictionary(width, height, refresh);
}
double modeValue(id mode, NSString *key) {
    if ([mode isKindOfClass:[NSDictionary class]]) return [((NSDictionary *)mode)[key] doubleValue];
    if (!mode) return 0;
    CGDisplayModeRef ref = (__bridge CGDisplayModeRef)mode;
    if ([key isEqualToString:@"Width"]) return CGDisplayModeGetWidth(ref);
    if ([key isEqualToString:@"Height"]) return CGDisplayModeGetHeight(ref);
    return CGDisplayModeGetRefreshRate(ref);
}
}  // namespace
B32_THUNK(_CGDisplayAvailableModes) { c.ret(bridge(c).toGuest(modeList(c.args.u32()))); }
// CFArrayRef CGDisplayCopyAllDisplayModes(display, CFDictionaryRef options), at +1 as its name says (SDL 2
// releases it, and keeps the modes it retains).
B32_THUNK(_CGDisplayCopyAllDisplayModes) {
    CGDirectDisplayID display = c.args.u32();
    c.ret(bridge(c).toGuest([modeList(display) retain]));
}
// CGDisplayModeRef CGDisplayCopyDisplayMode(display): the screen's (the last mode in the list), at +1.
B32_THUNK(_CGDisplayCopyDisplayMode) { c.ret(bridge(c).toGuest([modeList(c.args.u32()).lastObject retain])); }
B32_THUNK(_CGDisplayModeGetWidth) { c.ret(uint32_t(modeValue(bridge(c).toHost(c.args.ptr()), @"Width"))); }
B32_THUNK(_CGDisplayModeGetHeight) { c.ret(uint32_t(modeValue(bridge(c).toHost(c.args.ptr()), @"Height"))); }
// uint32_t CGDisplayModeGetIOFlags(CGDisplayModeRef): every mode here is valid and safe (IOGraphicsTypes.h:
// kDisplayModeValidFlag 1, kDisplayModeSafeFlag 2); the screen's own, the last, is the default too (4).
B32_THUNK(_CGDisplayModeGetIOFlags) {
    id mode = bridge(c).toHost(c.args.ptr());
    bool screens = [mode isKindOfClass:[NSDictionary class]] && [modeList(CGMainDisplayID()).lastObject isEqual:mode];
    c.ret(0x1 | 0x2 | (screens ? 0x4 : 0));
}
B32_THUNK(_CGDisplayModeGetRefreshRate) { c.retF64(modeValue(bridge(c).toHost(c.args.ptr()), @"RefreshRate")); }
B32_THUNK(_CGDisplayModeRetain) {
    GuestAddr mode = c.args.ptr();
    [bridge(c).toHost(mode) retain];
    c.ret(mode);
}
B32_THUNK(_CGDisplayModeRelease) { [bridge(c).toHost(c.args.ptr()) release]; }
// CGError CGDisplaySetDisplayMode(display, CGDisplayModeRef, options): the screen stays as it is, and a mode of
// another size than the screen's is emulated (appkit::setEmulatedDisplayMode).
B32_THUNK(_CGDisplaySetDisplayMode) {
    CGDirectDisplayID display = c.args.u32();
    id mode = bridge(c).toHost(c.args.ptr());
    if (mode) {
        int width = int(modeValue(mode, @"Width")), height = int(modeValue(mode, @"Height"));
        bool same = size_t(width) == CGDisplayPixelsWide(display) && size_t(height) == CGDisplayPixelsHigh(display);
        appkit::setEmulatedDisplayMode(same ? 0 : width, same ? 0 : height);
        // and is the size a full-screen picture is made at (CGLSetFullScreen, aglSetFullScreen: SDL 1.2's), as
        // CGDisplaySwitchToMode's is; Superfrog HD drew for the screen into a window of 1024 x 768 without it.
        if (width > 0 && height > 0) appkit::setRequestedDisplaySize(width, height);
    }
    c.ret(0);
}
// CGError CGDisplaySwitchToMode(display, CFDictionaryRef mode): the screen stays as it is, and the game's
// picture is scaled to it from the size it asked for. A mode of another size than the screen's is emulated, as
// CGDisplaySetDisplayMode's is: Destination Treasure Island sizes its window from the main screen's frame after
// the switch, and drew its 1280 x 800 in a corner of a window the screen's size.
B32_THUNK(_CGDisplaySwitchToMode) {
    CGDirectDisplayID display = c.args.u32();
    NSDictionary *mode = bridge(c).toHost(c.args.ptr());
    NSNumber *width = mode[@"Width"], *height = mode[@"Height"];
    if (width && height) appkit::setRequestedDisplaySize(width.intValue, height.intValue);
    if (width && height) {
        bool same = size_t(width.intValue) == CGDisplayPixelsWide(display) && size_t(height.intValue) == CGDisplayPixelsHigh(display);
        appkit::setEmulatedDisplayMode(same ? 0 : width.intValue, same ? 0 : height.intValue);
    }
    {
        std::lock_guard guard(paletteModeLock);
        bool eight = [mode isKindOfClass:[NSDictionary class]] && [mode[@"BitsPerPixel"] intValue] == 8 && width && height;
        paletteWidth = eight ? width.intValue : 0, paletteHeight = eight ? height.intValue : 0;
    }
    if (getenv("B32_TRACE_WINDOWS")) log("CGDisplaySwitchToMode %d x %d (%s)", width.intValue, height.intValue, [[mode description] UTF8String] ?: "nil");
    c.ret(0);
}
// CGError CGConfigureDisplayMode(CGDisplayConfigRef, display, CFDictionaryRef mode): the mode is taken at once, as
// CGDisplaySwitchToMode takes it, and not at the end of the configuration (E.P.I.C. Wishmaster Adventures).
B32_THUNK(_CGConfigureDisplayMode) {
    c.args.ptr();
    thunk__CGDisplaySwitchToMode(c);
}
B32_THUNK(_CGDisplayCurrentMode) {
    CGDirectDisplayID display = c.args.u32();
    c.ret(bridge(c).toGuest(modeDictionary(CGDisplayPixelsWide(display), CGDisplayPixelsHigh(display), 60)));
}
// CFDictionaryRef CGDisplayBestModeForParametersAndRefreshRate(display, bitsPerPixel, width, height, refresh,
//                                                              boolean_t *exactMatch)
B32_THUNK(_CGDisplayBestModeForParametersAndRefreshRate) {
    CGDirectDisplayID display = c.args.u32();
    c.args.u32();
    size_t width = c.args.u32(), height = c.args.u32();
    double refresh = c.args.f64();
    GuestAddr exact = c.args.ptr();
    if (exact) c.mem.write<uint32_t>(exact, 1);
    appkit::setRequestedDisplaySize(int(width), int(height));
    c.ret(bridge(c).toGuest(listedMode(display, width, height, refresh > 0 ? refresh : 60)));
}
// The same with a property the mode must have (kCGDisplayModeIsSafeForHardware and the like), which every mode here
// has: (display, bitsPerPixel, width, height, refresh, CFStringRef property, boolean_t *exactMatch).
B32_THUNK(_CGDisplayBestModeForParametersAndRefreshRateWithProperty) {
    CGDirectDisplayID display = c.args.u32();
    c.args.u32();
    size_t width = c.args.u32(), height = c.args.u32();
    double refresh = c.args.f64();
    c.args.ptr();
    GuestAddr exact = c.args.ptr();
    if (exact) c.mem.write<uint32_t>(exact, 1);
    appkit::setRequestedDisplaySize(int(width), int(height));
    c.ret(bridge(c).toGuest(listedMode(display, width, height, refresh > 0 ? refresh : 60)));
}
// DMGetGDeviceByDisplayID(DisplayIDType, GDHandle *, Boolean failToMain): a handle to a blank GDevice.
B32_THUNK(_DMGetGDeviceByDisplayID) {
    c.args.u32();
    GuestAddr out = c.args.ptr();
    static GuestAddr handle = 0;
    if (!handle) {
        handle = c.heap.calloc(1, 4);
        c.mem.write<uint32_t>(handle, c.heap.calloc(1, 64));
    }
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
// --- DrawSprocket ---------------------------------------------------------------------------------
// Mac OS X's DrawSprocket (to 10.6) offered a display's modes as contexts. Here the contexts are the Display
// Manager's list, each size in 16 and then 32-bit color. A context is a guest word holding its place in the list.
// Reserving one asks for its size, which the picture is scaled to; the screen is never switched. Torque's Mac
// platform reads its resolutions from them (Darkwind).
namespace {
struct DSpMode {
    uint32_t width, height, depth;
};
std::vector<DSpMode> &dspModes() {
    static std::vector<DSpMode> modes = [] {
        std::vector<DSpMode> list;
        for (NSDictionary *mode in modeList(CGMainDisplayID()))
            for (uint32_t depth : {16u, 32u})
                list.push_back({uint32_t([mode[@"Width"] unsignedLongValue]), uint32_t([mode[@"Height"] unsignedLongValue]), depth});
        return list;
    }();
    return modes;
}
std::vector<GuestAddr> dspContexts;
GuestAddr dspContext(Call &c, size_t index) {
    if (dspContexts.empty()) {
        for (size_t i = 0; i < dspModes().size(); i++) {
            GuestAddr context = c.heap.calloc(1, 4);
            c.mem.write<uint32_t>(context, uint32_t(i));
            dspContexts.push_back(context);
        }
    }
    return index < dspContexts.size() ? dspContexts[index] : 0;
}
// The context's place in the list, or -1 for an address that is none.
int dspIndex(Call &c, GuestAddr context) {
    dspContext(c, 0);
    auto it = std::find(dspContexts.begin(), dspContexts.end(), context);
    return it == dspContexts.end() ? -1 : int(it - dspContexts.begin());
}
// The DSpContextAttributes of a mode (72 bytes: Fixed frequency, then UInt32s and OptionBits, pageCount at 48 and
// the Boolean gameMustConfirmSwitch at 55).
void writeDSpAttributes(Call &c, GuestAddr out, const DSpMode &mode) {
    for (uint32_t i = 0; i < 72; i += 4) c.mem.write<uint32_t>(out + i, 0);
    c.mem.write<uint32_t>(out + 0, 60u << 16);  // frequency
    c.mem.write<uint32_t>(out + 4, mode.width);
    c.mem.write<uint32_t>(out + 8, mode.height);
    uint32_t mask = mode.depth == 16 ? 1u << 4 : 1u << 5;  // kDSpDepthMask_16, kDSpDepthMask_32
    c.mem.write<uint32_t>(out + 32, mask);                  // backBufferDepthMask
    c.mem.write<uint32_t>(out + 36, mask);                  // displayDepthMask
    c.mem.write<uint32_t>(out + 40, mode.depth);            // backBufferBestDepth
    c.mem.write<uint32_t>(out + 44, mode.depth);            // displayBestDepth
    c.mem.write<uint32_t>(out + 48, 1);                     // pageCount
}
// The smallest listed mode that holds the size asked for, in the depth asked for (32 unless it is 16), else the
// largest.
size_t dspBest(Call &c, GuestAddr desired) {
    uint32_t width = c.mem.read<uint32_t>(desired + 4), height = c.mem.read<uint32_t>(desired + 8);
    uint32_t depth = c.mem.read<uint32_t>(desired + 44) == 16 ? 16 : 32;
    const auto &modes = dspModes();
    size_t best = modes.size();
    for (size_t i = 0; i < modes.size(); i++) {
        if (modes[i].depth != depth || modes[i].width < width || modes[i].height < height) continue;
        if (best == modes.size() || modes[i].width * modes[i].height < modes[best].width * modes[best].height) best = i;
    }
    return best == modes.size() ? modes.size() - (depth == 32 ? 1 : 2) : best;
}
}  // namespace
// OSStatus DSpStartup(void) and DSpShutdown(void)
B32_THUNK(_DSpStartup) { c.ret(0); }
B32_THUNK(_DSpShutdown) { c.ret(0); }
// NumVersion DSpGetVersion(void): 1.99 final, BCD as NumVersion is. Torque stops on 1.98 and earlier.
B32_THUNK(_DSpGetVersion) { c.ret(0x01998000); }
// OSStatus DSpGetFirstContext(DisplayIDType, DSpContextReference *out)
B32_THUNK(_DSpGetFirstContext) {
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, dspContext(c, 0));
    c.ret(0);
}
// OSStatus DSpGetNextContext(DSpContextReference current, DSpContextReference *out): kDSpContextNotFoundErr after
// the last.
B32_THUNK(_DSpGetNextContext) {
    int index = dspIndex(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    GuestAddr next = index < 0 ? 0 : dspContext(c, size_t(index) + 1);
    if (out) c.mem.write<uint32_t>(out, next);
    c.ret(next ? 0 : kDSpContextNotFoundErr);
}
// OSStatus DSpContext_GetAttributes(DSpContextReferenceConst, DSpContextAttributesPtr out)
B32_THUNK(_DSpContext_GetAttributes) {
    int index = dspIndex(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (index < 0) return c.ret(kDSpInvalidContextErr);
    if (out) writeDSpAttributes(c, out, dspModes()[size_t(index)]);
    c.ret(0);
}
// OSStatus DSpContext_GetDisplayID(DSpContextReferenceConst, DisplayIDType *out): the Display Manager's one display
// (0x100, as DMGetDisplayIDByGDevice gives).
B32_THUNK(_DSpContext_GetDisplayID) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0x100);
    c.ret(0);
}
// OSStatus DSpFindBestContext(DSpContextAttributesPtr desired, DSpContextReference *out)
B32_THUNK(_DSpFindBestContext) {
    GuestAddr desired = c.args.ptr(), out = c.args.ptr();
    if (!desired) return c.ret(kDSpInvalidAttributesErr);
    if (out) c.mem.write<uint32_t>(out, dspContext(c, dspBest(c, desired)));
    c.ret(0);
}
// OSStatus DSpFindBestContextOnDisplayID(DSpContextAttributesPtr desired, DSpContextReference *out, DisplayIDType)
B32_THUNK(_DSpFindBestContextOnDisplayID) { thunk__DSpFindBestContext(c); }
// OSStatus DSpContext_Reserve(DSpContextReference, DSpContextAttributesPtr desired): the size the game asked for
// is the size its full-screen picture is scaled from.
B32_THUNK(_DSpContext_Reserve) {
    int index = dspIndex(c, c.args.ptr());
    GuestAddr desired = c.args.ptr();
    if (index < 0) return c.ret(kDSpInvalidContextErr);
    uint32_t width = desired ? c.mem.read<uint32_t>(desired + 4) : 0, height = desired ? c.mem.read<uint32_t>(desired + 8) : 0;
    if (!width || !height) width = dspModes()[size_t(index)].width, height = dspModes()[size_t(index)].height;
    appkit::setRequestedDisplaySize(int(width), int(height));
    c.ret(0);
}
// OSStatus DSpContext_Release(DSpContextReference) and DSpContext_SetState(DSpContextReference, DSpContextState)
B32_THUNK(_DSpContext_Release) { c.ret(0); }
B32_THUNK(_DSpContext_SetState) { c.ret(0); }
// OSStatus DSpProcessEvent(EventRecord *, Boolean *outEventWasProcessed): no event is DrawSprocket's.
B32_THUNK(_DSpProcessEvent) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint8_t>(out, 0);
    c.ret(0);
}
// OSStatus DSpSetBlankingColor(const RGBColor *)
B32_THUNK(_DSpSetBlankingColor) { c.ret(0); }
// CFDictionaryRef CGDisplayBestModeForParameters(display, bitsPerPixel, width, height, boolean_t *exactMatch):
// the screen never changes; what it is is the best there is.
B32_THUNK(_CGDisplayBestModeForParameters) {
    uint32_t display = c.args.u32();
    uint32_t bits = c.args.u32();
    size_t width = c.args.u32(), height = c.args.u32();
    GuestAddr exact = c.args.ptr();
    if (exact) c.mem.write<uint32_t>(exact, 1);
    if (getenv("B32_TRACE_WINDOWS")) log("CGDisplayBestModeForParameters %zu x %zu, %u bits", width, height, bits);
    if (bits == 8) return c.ret(bridge(c).toGuest(paletteModeDictionary(width, height)));
    c.ret(bridge(c).toGuest(listedMode(display, width, height, 60)));
}
// An 8-bit display mode with a palette, for a program that draws the display's memory itself (Allegro 4's
// full-screen driver: Garden of Coloured Lights asks for 640 x 480 at 8 bits). CGDisplayBestModeForParameters with 8
// bits a pixel gives a mode saying so, and CGDisplaySwitchToMode to it makes the frame buffer below that size at one
// byte a pixel, shown through the palette CGDisplaySetPalette last set. Any other mode switched to is 32 bits again.
namespace {
// A palette is guest memory: a count, then that many CGDeviceColors (three floats, red, green, blue).
constexpr uint32_t kPaletteEntries = 256;
GuestAddr newPalette(Call &c) {
    GuestAddr palette = c.heap.calloc(1, 4 + kPaletteEntries * 12);
    c.mem.write<uint32_t>(palette, kPaletteEntries);
    return palette;
}
void setPaletteEntry(Call &c, GuestAddr palette, uint32_t index, float r, float g, float b) {
    if (!palette || index >= c.mem.read<uint32_t>(palette)) return;
    GuestAddr at = palette + 4 + index * 12;
    c.mem.write<float>(at, r), c.mem.write<float>(at + 4, g), c.mem.write<float>(at + 8, b);
}
// The default colour palette: the 6 x 6 x 6 colour cube and a ramp of greys after it.
void fillDefaultPalette(Call &c, GuestAddr palette) {
    for (uint32_t i = 0; i < kPaletteEntries; i++) {
        if (i < 216) setPaletteEntry(c, palette, i, float(5 - i / 36) / 5, float(5 - i / 6 % 6) / 5, float(5 - i % 6) / 5);
        else setPaletteEntry(c, palette, i, float(255 - i) / 39, float(255 - i) / 39, float(255 - i) / 39);
    }
}
}  // namespace
// CGDirectPaletteRef CGPaletteCreateDefaultColorPalette(void), CGPaletteCreateWithDisplay(display),
// CGPaletteCreateWithCapacity(count): 256 entries, from the default palette or the display's.
B32_THUNK(_CGPaletteCreateDefaultColorPalette) {
    GuestAddr palette = newPalette(c);
    fillDefaultPalette(c, palette);
    c.ret(palette);
}
B32_THUNK(_CGPaletteCreateWithCapacity) {
    GuestAddr palette = newPalette(c);
    fillDefaultPalette(c, palette);
    c.ret(palette);
}
B32_THUNK(_CGPaletteCreateWithDisplay) {
    GuestAddr palette = newPalette(c);
    std::lock_guard guard(paletteModeLock);
    for (uint32_t i = 0; i < kPaletteEntries; i++) {
        uint32_t v = displayPalette[i];
        setPaletteEntry(c, palette, i, float(v >> 16 & 0xFF) / 255, float(v >> 8 & 0xFF) / 255, float(v & 0xFF) / 255);
    }
    c.ret(palette);
}
B32_THUNK(_CGPaletteRelease) {
    if (GuestAddr palette = c.args.ptr()) c.heap.free(palette);
}
// void CGPaletteSetColorAtIndex(CGDirectPaletteRef, CGDeviceColor color (three floats, by value), CGTableCount index)
B32_THUNK(_CGPaletteSetColorAtIndex) {
    GuestAddr palette = c.args.ptr();
    float rgb[3];
    for (float &v : rgb) {
        uint32_t bits = c.args.u32();
        std::memcpy(&v, &bits, 4);
    }
    setPaletteEntry(c, palette, c.args.u32(), rgb[0], rgb[1], rgb[2]);
}
// CGDeviceColor CGPaletteGetColorAtIndex(CGDirectPaletteRef, CGTableCount index): 12 bytes, returned through memory.
B32_THUNK(_CGPaletteGetColorAtIndex) {
    StructResult out(c, 12);
    GuestAddr palette = c.args.ptr();
    uint32_t index = c.args.u32();
    for (uint32_t k = 0; k < 3; k++)
        c.mem.write<float>(out + k * 4, palette && index < c.mem.read<uint32_t>(palette) ? c.mem.read<float>(palette + 4 + index * 12 + k * 4) : 0);
}
B32_THUNK(_CGPaletteGetNumberOfSamples) {
    GuestAddr palette = c.args.ptr();
    c.ret(palette ? c.mem.read<uint32_t>(palette) : 0);
}
// boolean_t CGDisplayCanSetPalette(display): in an 8-bit mode only.
B32_THUNK(_CGDisplayCanSetPalette) {
    c.args.u32();
    int w, h;
    c.ret(inPaletteMode(w, h) ? 1 : 0);
}
// CGDisplayErr CGDisplaySetPalette(display, CGDirectPaletteRef): the colours the 8-bit frame buffer is shown with.
B32_THUNK(_CGDisplaySetPalette) {
    c.args.u32();
    GuestAddr palette = c.args.ptr();
    int w, h;
    if (!palette || !inPaletteMode(w, h)) return c.ret(1001);  // kCGErrorIllegalArgument
    uint32_t count = std::min(c.mem.read<uint32_t>(palette), kPaletteEntries);
    std::lock_guard guard(paletteModeLock);
    for (uint32_t i = 0; i < count; i++) {
        uint32_t v = 0xFF000000;
        for (uint32_t k = 0; k < 3; k++) {
            float f = std::clamp(c.mem.read<float>(palette + 4 + i * 12 + k * 4), 0.0f, 1.0f);
            v |= uint32_t(f * 255 + 0.5f) << (16 - 8 * k);
        }
        displayPalette[i] = v;
    }
    c.ret(0);
}
// void *CGDisplayBaseAddress(display), size_t CGDisplayBytesPerRow(display): the display's memory, which a program
// with a captured display draws its picture into (SDL 1.2.15 on 10.6 and before, for a software surface in full
// screen: strife's ZDoom). No Mac today hands that out, so the guest gets a buffer of its own at the display's size
// (the mode the game set, or the screen's), 32 bits a pixel as the mode says, and a timer shows it 60 times a second
// in the game's full-screen view (carbonFullScreenView: scaled to the screen, or a window with B32_WINDOWED). With 0
// here SDL's flip thread copied each frame to address 0 and its main thread waited for it.
namespace {
struct FrameBuffer {
    std::mutex lock;
    GuestAddr guest = 0;
    uint8_t *pixels = nullptr;
    int width = 0, height = 0;
    int bytesPerPixel = 4;  // 1 in an 8-bit mode, shown through displayPalette
    std::vector<uint32_t> expanded;
    CALayer *layer = nil;
    dispatch_source_t timer = nullptr;
};
FrameBuffer frameBuffer;

void frameBufferSize(CGDirectDisplayID display, int &width, int &height) {
    if (inPaletteMode(width, height)) return;
    if (!appkit::emulatedDisplaySize(width, height) || width <= 0 || height <= 0) {
        width = int(CGDisplayPixelsWide(display ? display : CGMainDisplayID()));
        height = int(CGDisplayPixelsHigh(display ? display : CGMainDisplayID()));
    }
}

void showFrameBuffer() {
    CGImageRef image = nullptr;
    CALayer *layer = nil;
    {
        std::lock_guard guard(frameBuffer.lock);
        if (!frameBuffer.pixels || !frameBuffer.layer) return;
        static CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
#if defined(B32_GUEST_BIG_ENDIAN)
        const CGBitmapInfo order = kCGBitmapByteOrder32Big;
#else
        const CGBitmapInfo order = kCGBitmapByteOrder32Little;
#endif
        void *pixels = frameBuffer.pixels;
        if (frameBuffer.bytesPerPixel == 1) {
            // One byte a pixel, through the palette, into 32-bit pixels of the host's order.
            size_t n = size_t(frameBuffer.width) * size_t(frameBuffer.height);
            frameBuffer.expanded.resize(n);
            uint32_t colours[256];
            {
                std::lock_guard inner(paletteModeLock);
                std::memcpy(colours, displayPalette, sizeof colours);
            }
            for (size_t i = 0; i < n; i++) frameBuffer.expanded[i] = colours[frameBuffer.pixels[i]];
            pixels = frameBuffer.expanded.data();
        }
        CGContextRef context = CGBitmapContextCreate(pixels, frameBuffer.width, frameBuffer.height, 8,
                                                     size_t(frameBuffer.width) * 4, space,
                                                     kCGImageAlphaNoneSkipFirst |
                                                         (frameBuffer.bytesPerPixel == 1 ? kCGBitmapByteOrder32Little : order));
        if (context) {
            image = CGBitmapContextCreateImage(context);  // a copy, so the guest may go on drawing
            CGContextRelease(context);
        }
        layer = frameBuffer.layer;
    }
    if (!image) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.contents = (__bridge id)image;
    [CATransaction commit];
    CGImageRelease(image);
}

GuestAddr frameBufferFor(Call &c, CGDirectDisplayID display) {
    int width, height;
    frameBufferSize(display, width, height);
    bool first;
    GuestAddr guest;
    {
        std::lock_guard guard(frameBuffer.lock);
        int w8, h8, bytes = inPaletteMode(w8, h8) ? 1 : 4;
        if (frameBuffer.guest && frameBuffer.width == width && frameBuffer.height == height && frameBuffer.bytesPerPixel == bytes)
            return frameBuffer.guest;
        // A buffer of a new size or depth; an older one is kept, as the guest may still write to it.
        frameBuffer.guest = guest = c.heap.calloc(uint32_t(width) * uint32_t(height), uint32_t(bytes));
        frameBuffer.bytesPerPixel = bytes;
        frameBuffer.pixels = c.mem.ptr<uint8_t>(frameBuffer.guest);
        frameBuffer.width = width;
        frameBuffer.height = height;
        first = !frameBuffer.timer;
        if (first) frameBuffer.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                              dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
    }
    // Outside the lock: the view is made on the main thread, which may be this one.
    if (first) {
        __block int w = width, h = height;
        appkit::onMainThread(^{
            NSView *view = appkit::carbonFullScreenView(w, h);
            view.wantsLayer = YES;
            CALayer *layer = [CALayer layer];
            layer.frame = view.bounds;
            layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
            layer.contentsGravity = kCAGravityResize;
            layer.magnificationFilter = kCAFilterNearest;
            layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
            [view.layer addSublayer:layer];
            std::lock_guard inner(frameBuffer.lock);
            frameBuffer.layer = [layer retain];
        });
        dispatch_source_set_timer(frameBuffer.timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 60, NSEC_PER_MSEC);
        dispatch_source_set_event_handler(frameBuffer.timer, ^{ showFrameBuffer(); });
        dispatch_resume(frameBuffer.timer);
    }
    if (getenv("B32_TRACE_WINDOWS")) log("CGDisplayBaseAddress: a %d x %d frame buffer at 0x%08x", width, height, guest);
    return guest;
}
}  // namespace
B32_THUNK(_CGDisplayBaseAddress) { c.ret(frameBufferFor(c, c.args.u32())); }
B32_THUNK(_CGDisplayBytesPerRow) {
    int width, height, w8, h8;
    frameBufferSize(c.args.u32(), width, height);
    c.ret(uint32_t(width) * (inPaletteMode(w8, h8) ? 1 : 4));
}
B32_THUNK(_CGDisplayBeamPosition) { c.args.u32(); c.ret(0); }
// CGDisplayErr CGDisplayWaitForBeamPositionOutsideLines(CGDirectDisplayID, CGBeamPosition upper, CGBeamPosition lower):
// today's displays have no beam to wait for (CGDisplayBeamPosition above answers 0); success at once.
B32_THUNK(_CGDisplayWaitForBeamPositionOutsideLines) { c.ret(0); }
B32_THUNK(_CGGetDisplayTransferByFormula) { c.ret(1000); }  // kCGErrorFailure
B32_THUNK(_CGSetDisplayTransferByFormula) { c.ret(1000); }
// CGDataProviderRef CGDataProviderCreateWithURL(CFURLRef): the program's to release, as each Create call's result is.
// It was autoreleased as well, and Pac the Man X, which releases it, stopped when the pool was drained.
B32_THUNK(_CGDataProviderCreateWithURL) {
    NSURL *url = (NSURL *)bridge(c).toHost(c.args.ptr());
    CGDataProviderRef provider = url ? CGDataProviderCreateWithURL((__bridge CFURLRef)url) : nullptr;
    c.ret(provider ? bridge(c).toGuest((id)provider) : 0);
}

// The screen stays the user's.
#define B32_SUCCEEDS(symbol) B32_THUNK(symbol) { c.ret(0); }
// Captures are kept only as a count, for CGDisplayIsCaptured: SDL 1.2 asks it whether its picture is full screen, and
// otherwise converts the mouse through the window view it never made in full screen (Super Crate Box).
namespace {
std::atomic<int> displayCaptures{0};
}
bool b32::appkit::displaysCaptured() { return displayCaptures > 0; }
B32_THUNK(_CGDisplayCaptureWithOptions) { displayCaptures++; c.ret(0); }
B32_THUNK(_CGDisplayIsCaptured) { c.ret(displayCaptures > 0 ? 1u : 0u); }
B32_THUNK(_CGCaptureAllDisplays) { displayCaptures++; c.ret(0); }
B32_THUNK(_CGReleaseAllDisplays) { displayCaptures = 0; c.ret(0); }
B32_THUNK(_CGDisplayCapture) { displayCaptures++; c.ret(0); }
B32_THUNK(_CGDisplayRelease) { if (displayCaptures > 0) displayCaptures--; c.ret(0); }
B32_SUCCEEDS(_CGSetDisplayTransferByTable)
B32_THUNK(_CGDisplayRestoreColorSyncSettings) {}  // the gamma was never changed
B32_SUCCEEDS(_CGDisplayFade)
B32_SUCCEEDS(_CGReleaseDisplayFadeReservation)
// CGDisplayErr: kCGErrorFailure, so no fade is attempted.
B32_THUNK(_CGAcquireDisplayFadeReservation) { c.ret(1000); }

B32_THUNK(_LSRegisterURL) { c.ret(0); }  // the application is known to Launch Services as it is
// OSStatus UCConvertUTCDateTimeToCFAbsoluteTime(const UTCDateTime *, CFAbsoluteTime *out)
B32_THUNK(_UCConvertUTCDateTimeToCFAbsoluteTime) {
    UTCDateTime date;
    std::memcpy(&date, c.mem.ptr<char>(c.args.ptr()), sizeof date);
    GuestAddr out = c.args.ptr();
    CFAbsoluteTime time = 0;
    OSStatus status = UCConvertUTCDateTimeToCFAbsoluteTime(&date, &time);
    c.mem.write<double>(out, time);
    c.ret(uint32_t(status));
}
// OSStatus UCConvertSecondsToCFAbsoluteTime(UInt32 seconds, CFAbsoluteTime *out), UCCompareTextDefault(options, UniChar *, count,
// UniChar *, count, Boolean *equivalent, SInt32 *order), LSCopyKindStringForTypeInfo(type, creator, extension, CFStringRef *),
// UTCreateStringForOSType, UTTypeCopyDescription and LSGetExtensionInfo(count, name, UniCharCount *start): the host's
// (DiskCatalogMaker's columns).
B32_THUNK(_UCConvertSecondsToCFAbsoluteTime) {
    const uint32_t seconds = c.args.u32();
    GuestAddr out = c.args.ptr();
    CFAbsoluteTime time = 0;
    OSStatus status = UCConvertSecondsToCFAbsoluteTime(seconds, &time);
    if (out) c.mem.write<double>(out, time);
    c.ret(uint32_t(status));
}
namespace {
std::vector<UniChar> uniChars(Call &c, GuestAddr text, uint32_t count) {
    std::vector<UniChar> out(count);
    for (uint32_t i = 0; i < count; i++) out[i] = c.mem.read<uint16_t>(text + i * 2);
    return out;
}
}  // namespace
B32_THUNK(_UCCompareTextDefault) {
    const uint32_t options = c.args.u32();
    GuestAddr one = c.args.ptr();
    const uint32_t oneCount = c.args.u32();
    GuestAddr two = c.args.ptr();
    const uint32_t twoCount = c.args.u32();
    GuestAddr equalOut = c.args.ptr(), orderOut = c.args.ptr();
    auto a = uniChars(c, one, oneCount), b = uniChars(c, two, twoCount);
    Boolean equal = false;
    SInt32 order = 0;
    OSStatus status = UCCompareTextDefault(options, a.data(), a.size(), b.data(), b.size(), &equal, &order);
    if (equalOut) c.mem.write<uint8_t>(equalOut, equal);
    if (orderOut) c.mem.write<int32_t>(orderOut, order);
    c.ret(uint32_t(status));
}
B32_THUNK(_LSCopyKindStringForTypeInfo) {
    const uint32_t type = c.args.u32(), creator = c.args.u32();
    CFStringRef extension = (__bridge CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    CFStringRef kind = nullptr;
    OSStatus status = LSCopyKindStringForTypeInfo(type, creator, extension, &kind);
    if (out) c.mem.write<uint32_t>(out, kind ? c.rt.bridge().toGuest((__bridge id)kind) : 0);
    c.ret(uint32_t(status));
}
// const CFStringEncoding *CFStringGetListOfAvailableEncodings(void): the host's, copied once, with kCFStringEncodingInvalidId after the
// last (MIDITrail).
B32_THUNK(_CFStringGetListOfAvailableEncodings) {
    static const GuestAddr list = [&] {
        const CFStringEncoding *from = CFStringGetListOfAvailableEncodings();
        uint32_t count = 0;
        while (from[count] != kCFStringEncodingInvalidId) count++;
        const GuestAddr made = c.heap.alloc((count + 1) * 4);
        for (uint32_t i = 0; i <= count; i++) c.mem.write<uint32_t>(made + 4 * i, from[i]);
        return made;
    }();
    c.ret(list);
}
// OSStatus TECGetTextEncodingInternetName(TextEncoding, Str255), TextEncodingVariant GetTextEncodingVariant(TextEncoding): the host's.
B32_THUNK(_TECGetTextEncodingInternetName) {
    const TextEncoding encoding = c.args.u32();
    GuestAddr out = c.args.ptr();
    Str255 name = {};
    const OSStatus status = TECGetTextEncodingInternetName(encoding, name);
    if (out) c.mem.copyIn(out, name, size_t(name[0]) + 1);
    c.ret(uint32_t(status));
}
B32_THUNK(_GetTextEncodingVariant) { c.ret(GetTextEncodingVariant(c.args.u32())); }
// OSStatus TECGetTextEncodingFromInternetName(TextEncoding *, ConstStr255Param), and OSStatus GetFontFamilyFromMenuSelection(menu,
// item, FMFontFamily *, FMFontStyle *): no menu here is made of font families (paramErr).
B32_THUNK(_TECGetTextEncodingFromInternetName) {
    GuestAddr out = c.args.ptr(), name = c.args.ptr();
    TextEncoding encoding = 0;
    OSStatus status = name ? TECGetTextEncodingFromInternetName(&encoding, c.mem.ptr<unsigned char>(name)) : -50;
    if (out) c.mem.write<uint32_t>(out, encoding);
    c.ret(uint32_t(status));
}
B32_THUNK(_GetFontFamilyFromMenuSelection) { c.ret(uint32_t(int32_t(-50))); }
// CGImageRef QLThumbnailImageCreate(allocator, CFURLRef, CGSize most, CFDictionaryRef options): the host's Quick Look, whose call
// has no header now (DiskCatalogMaker's thumbnails).
B32_THUNK(_QLThumbnailImageCreate) {
    c.args.ptr();
    CFURLRef url = (__bridge CFURLRef)c.rt.bridge().toHost(c.args.ptr());
    const CGSize most = CGSizeMake(c.args.f32(), c.args.f32());
    CFDictionaryRef options = (__bridge CFDictionaryRef)c.rt.bridge().toHost(c.args.ptr());
    using Create = CGImageRef (*)(CFAllocatorRef, CFURLRef, CGSize, CFDictionaryRef);
    static const auto create = reinterpret_cast<Create>(dlsym(dlopen("/System/Library/Frameworks/QuickLook.framework/QuickLook", RTLD_LAZY), "QLThumbnailImageCreate"));
    CGImageRef image = create && url ? create(kCFAllocatorDefault, url, most, options) : nullptr;
    c.ret(image ? c.rt.bridge().toGuest((__bridge id)image) : 0);
}
// ServiceManagement's jobs and login items. The helper a program starts at login is a 32-bit one in its bundle, which macOS cannot run, so no
// job is there and none is added (Command-F looks for its helper's as its preferences open).
// CFArrayRef SMCopyAllJobDictionaries(CFStringRef domain), CFDictionaryRef SMJobCopyDictionary(CFStringRef domain, CFStringRef label)
B32_THUNK(_SMCopyAllJobDictionaries) { c.ret(c.rt.bridge().toGuest([[NSArray alloc] init])); }
B32_THUNK(_SMJobCopyDictionary) { c.ret(0); }
namespace {
void refuseJob(Call &c, const char *name, GuestAddr errorOut) {
    b32::log("%s: not done", name);
    if (errorOut) c.mem.write<uint32_t>(errorOut, 0);
    c.ret(0);
}
}  // namespace
// Boolean SMLoginItemSetEnabled(CFStringRef identifier, Boolean), SMJobSubmit(CFStringRef domain, CFDictionaryRef job, AuthorizationRef, CFErrorRef *),
// SMJobRemove(CFStringRef domain, CFStringRef label, AuthorizationRef, Boolean wait, CFErrorRef *), SMJobBless(CFStringRef domain, CFStringRef label,
// AuthorizationRef, CFErrorRef *)
B32_THUNK(_SMLoginItemSetEnabled) { refuseJob(c, "SMLoginItemSetEnabled", 0); }
B32_THUNK(_SMJobSubmit) { c.args.u32(), c.args.u32(), c.args.u32(); refuseJob(c, "SMJobSubmit", c.args.ptr()); }
B32_THUNK(_SMJobRemove) { c.args.u32(), c.args.u32(), c.args.u32(), c.args.u32(); refuseJob(c, "SMJobRemove", c.args.ptr()); }
B32_THUNK(_SMJobBless) { c.args.u32(), c.args.u32(), c.args.u32(); refuseJob(c, "SMJobBless", c.args.ptr()); }

// LSSharedFileListItemRef LSSharedFileListInsertItemURL(list, after, CFStringRef name, IconRef, CFURLRef, CFDictionaryRef set,
// CFArrayRef clear): a login item or a Favorite of the Finder's. Held back in a test run, where it would stay on the Mac afterwards.
B32_THUNK(_LSSharedFileListInsertItemURL) {
    auto &bridge = c.rt.bridge();
    id list = bridge.toHost(c.args.ptr()), after = bridge.toHost(c.args.ptr()), name = bridge.toHost(c.args.ptr());
    c.args.ptr();  // the icon, which the Mac has by the URL
    id url = bridge.toHost(c.args.ptr()), set = bridge.toHost(c.args.ptr()), clear = bridge.toHost(c.args.ptr());
    if (getenv("B32_MUTE") || getenv("B32_CLICKS")) {
        log("a login item or Finder favorite not added in a test run: %s", [url description].UTF8String ?: "");
        return c.ret(0);
    }
    if (!list || !url) return c.ret(0);
    LSSharedFileListItemRef item = LSSharedFileListInsertItemURL((LSSharedFileListRef)list, (LSSharedFileListItemRef)after, (CFStringRef)name, nullptr,
                                                                 (CFURLRef)url, (CFDictionaryRef)set, (CFArrayRef)clear);
    c.ret(item ? bridge.toGuest((id)item) : 0);
}
// OSStatus ICGetSeed(ICInstance, long *): a number that changes with the Internet preferences, which do not change here. OSStatus
// ICGetConfigName(ICInstance, Boolean, Str255). OSErr LaunchApplication(LaunchPBPtr): fnfErr, as `open` serves the newer calls.
// OSAError OSAScriptError(...): errOSASystemError (-1750). OverlayApplicationDockTileImage and RestoreApplicationDockTileImage.
B32_THUNK(_ICGetSeed) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, 1);
    c.ret(0);
}
B32_THUNK(_ICGetConfigName) {
    c.args.ptr(), c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_LaunchApplication) { c.ret(uint32_t(int32_t(-43))); }
B32_THUNK(_OSAScriptError) { c.ret(uint32_t(int32_t(-1750))); }
B32_THUNK(_OverlayApplicationDockTileImage) { c.ret(0); }
B32_THUNK(_RestoreApplicationDockTileImage) {
    dispatch_async(dispatch_get_main_queue(), ^{ NSApp.applicationIconImage = nil; });
    c.ret(0);
}
// CGContextRef BeginCGContextForApplicationDockTile(void), void EndCGContextForApplicationDockTile(CGContextRef): a picture of 128 by 128 with the program's icon as it is,
// drawn on by the program and then its icon in the Dock (HDRtist's progress).
B32_THUNK(_BeginCGContextForApplicationDockTile) {
    // On the thread that asks: the main one may be waiting for its turn among the Thread Manager's (HDRtist's saving thread).
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef tile = CGBitmapContextCreate(nullptr, 128, 128, 8, 0, space, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    NSRect whole = NSMakeRect(0, 0, 128, 128);
    if (CGImageRef icon = [NSApp.applicationIconImage CGImageForProposedRect:&whole context:nil hints:nil]) CGContextDrawImage(tile, CGRectMake(0, 0, 128, 128), icon);
    c.ret(tile ? c.rt.bridge().toGuest((__bridge id)tile) : 0);
}
B32_THUNK(_EndCGContextForApplicationDockTile) {
    CGContextRef tile = (__bridge CGContextRef)c.rt.bridge().toHost(c.args.ptr());
    if (!tile) return;
    CGImageRef picture = CGBitmapContextCreateImage(tile);
    if (!picture) return;
    NSImage *icon = [[NSImage alloc] initWithCGImage:picture size:NSMakeSize(128, 128)];
    CGImageRelease(picture);
    dispatch_async(dispatch_get_main_queue(), ^{ NSApp.applicationIconImage = icon; });
}
B32_THUNK(_UTCreateStringForOSType) {
    CFStringRef text = UTCreateStringForOSType(c.args.u32());
    c.ret(text ? c.rt.bridge().toGuest((__bridge id)text) : 0);
}
B32_THUNK(_UTTypeCopyDescription) {
    CFStringRef type = (__bridge CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    CFStringRef text = type ? UTTypeCopyDescription(type) : nullptr;
    c.ret(text ? c.rt.bridge().toGuest((__bridge id)text) : 0);
}
B32_THUNK(_LSGetExtensionInfo) {
    const uint32_t count = c.args.u32();
    GuestAddr name = c.args.ptr(), out = c.args.ptr();
    auto text = uniChars(c, name, count);
    UniCharCount start = 0;
    OSStatus status = LSGetExtensionInfo(text.size(), text.data(), &start);
    if (out) c.mem.write<uint32_t>(out, start == kLSInvalidExtensionIndex ? 0xFFFFFFFFu : uint32_t(start));
    c.ret(uint32_t(status));
}
// OSStatus UCConvertCFAbsoluteTimeToSeconds(CFAbsoluteTime, UInt32 *out)
B32_THUNK(_UCConvertCFAbsoluteTimeToSeconds) {
    CFAbsoluteTime time = c.args.f64();
    GuestAddr out = c.args.ptr();
    UInt32 seconds = 0;
    OSStatus status = UCConvertCFAbsoluteTimeToSeconds(time, &seconds);
    c.mem.write<uint32_t>(out, seconds);
    c.ret(uint32_t(status));
}
// OSStatus UCConvertCFAbsoluteTimeToLongDateTime(CFAbsoluteTime, LongDateTime *out) and
// UCConvertLongDateTimeToCFAbsoluteTime(LongDateTime, CFAbsoluteTime *out) (10.5 DateTimeUtils.h): LongDateTime is
// an SInt64 (REALbasic's Date, Zoltan!).
B32_THUNK(_UCConvertCFAbsoluteTimeToLongDateTime) {
    CFAbsoluteTime time = c.args.f64();
    GuestAddr out = c.args.ptr();
    LongDateTime when = 0;
    OSStatus status = UCConvertCFAbsoluteTimeToLongDateTime(time, &when);
    if (out) c.mem.write<int64_t>(out, when);
    c.ret(uint32_t(status));
}
B32_THUNK(_UCConvertLongDateTimeToCFAbsoluteTime) {
    LongDateTime when = LongDateTime(c.args.u64());
    GuestAddr out = c.args.ptr();
    CFAbsoluteTime time = 0;
    OSStatus status = UCConvertLongDateTimeToCFAbsoluteTime(when, &time);
    if (out) c.mem.write<double>(out, time);
    c.ret(uint32_t(status));
}
// HideMenuBar: the menu bar put away while the program is active, but not with B32_WINDOWED (or B32Windowed in the
// app's Info.plist), where the program is in a window: there the bar was a black band over the desktop while it was
// active (Subway Scramble's Director projector in ClarusCrate, 8 December 2026).
B32_THUNK(_HideMenuBar) {
    static const bool windowed = getenv("B32_WINDOWED") || [[NSBundle.mainBundle objectForInfoDictionaryKey:@"B32Windowed"] boolValue];
    if (!windowed) [NSMenu setMenuBarVisible:NO];
}
B32_THUNK(_ShowMenuBar) { [NSMenu setMenuBarVisible:YES]; }
B32_THUNK(_UpdateSystemActivity) { c.ret(0); }
// UInt32 PMFeatures(void) (Power.h): the Power Manager's features, one a bit. hasWakeupTimer and hasSleep are set.
// MacMAME takes any feature for a Mac with a Power Manager.
B32_THUNK(_PMFeatures) { c.ret(1u << 0 | 1u << 17); }

// A real display link whose callback runs guest code, on the link's thread.
namespace {
struct GuestLinkCallback {
    GuestAddr function = 0, context = 0;
};
CVReturn displayLinkFired(CVDisplayLinkRef link, const CVTimeStamp *now, const CVTimeStamp *output, CVOptionFlags flagsIn,
                          CVOptionFlags *flagsOut, void *user) {
    auto *callback = static_cast<GuestLinkCallback *>(user);
    if (!callback->function) return kCVReturnSuccess;
    Runtime &rt = Bridge::shared()->runtime();
    Cpu &cpu = Runtime::threadCpu();
    GuestAddr stamps = rt.heap().alloc(sizeof(CVTimeStamp) * 2 + 8);
    GuestAddr guestNow = stamps, guestOutput = stamps + sizeof(CVTimeStamp), guestFlags = stamps + sizeof(CVTimeStamp) * 2;
    CVTimeStamp nowStamp = *now, outputStamp = *output;
    nowStamp.hostTime = b32::guestTime(nowStamp.hostTime);
    outputStamp.hostTime = b32::guestTime(outputStamp.hostTime);
    rt.mem().copyIn(guestNow, &nowStamp, sizeof nowStamp);
    rt.mem().copyIn(guestOutput, &outputStamp, sizeof outputStamp);
    rt.mem().write<uint64_t>(guestFlags, 0);
    // CVOptionFlags is 64-bit, so it takes two words.
    uint32_t result = uint32_t(cpu.call(callback->function, {hostHandle(link), guestNow, guestOutput, uint32_t(flagsIn),
                                                             uint32_t(flagsIn >> 32), guestFlags, callback->context}));
    rt.heap().free(stamps);
    return CVReturn(result);
}
CVDisplayLinkRef linkArg(Call &c) { return static_cast<CVDisplayLinkRef>(hostPointer(c.args.u32())); }
}  // namespace

B32_THUNK(_CVDisplayLinkCreateWithActiveCGDisplays) {
    GuestAddr out = c.args.ptr();
    CVDisplayLinkRef link = nullptr;
    CVReturn result = CVDisplayLinkCreateWithActiveCGDisplays(&link);
    c.mem.write<uint32_t>(out, link ? hostHandle(link) : 0);
    c.ret(uint32_t(result));
}
// CVReturn CVDisplayLinkCreateWithCGDisplay(CGDirectDisplayID, CVDisplayLinkRef *): a real link, as for the active
// displays (The Fall Trilogy shows its videos' frames from its callback). A display the host has no link for gets a
// link for the active displays.
B32_THUNK(_CVDisplayLinkCreateWithCGDisplay) {
    CGDirectDisplayID display = c.args.u32();
    GuestAddr out = c.args.ptr();
    CVDisplayLinkRef link = nullptr;
    CVReturn result = CVDisplayLinkCreateWithCGDisplay(display, &link);
    if (!link) result = CVDisplayLinkCreateWithActiveCGDisplays(&link);
    c.mem.write<uint32_t>(out, link ? hostHandle(link) : 0);
    c.ret(uint32_t(result));
}
// CVReturn CVDisplayLinkCreateWithOpenGLDisplayMask(CGOpenGLDisplayMask, CVDisplayLinkRef *): one bit a display, and a
// link for the active displays when the host has none for the mask (Mubi).
B32_THUNK(_CVDisplayLinkCreateWithOpenGLDisplayMask) {
    CGOpenGLDisplayMask mask = c.args.u32();
    GuestAddr out = c.args.ptr();
    CVDisplayLinkRef link = nullptr;
    CVReturn result = CVDisplayLinkCreateWithOpenGLDisplayMask(mask, &link);
    if (!link) result = CVDisplayLinkCreateWithActiveCGDisplays(&link);
    c.mem.write<uint32_t>(out, link ? hostHandle(link) : 0);
    c.ret(uint32_t(result));
}
// CVReturn CVDisplayLinkSetCurrentCGDisplay(CVDisplayLinkRef, CGDirectDisplayID)
B32_THUNK(_CVDisplayLinkSetCurrentCGDisplay) {
    CVDisplayLinkRef link = linkArg(c);
    CGDirectDisplayID display = c.args.u32();
    c.ret(uint32_t(link ? CVDisplayLinkSetCurrentCGDisplay(link, display) : kCVReturnInvalidArgument));
}
// CVReturn CVDisplayLinkSetOutputCallback(link, callback, context)
B32_THUNK(_CVDisplayLinkSetOutputCallback) {
    CVDisplayLinkRef link = linkArg(c);
    GuestAddr function = c.args.ptr();
    auto *callback = new GuestLinkCallback{function, c.args.ptr()};
    c.ret(uint32_t(CVDisplayLinkSetOutputCallback(link, displayLinkFired, callback)));
}
// OSErr DMRegisterExtendedNotifyProc(DMExtendedNotificationUPP, void *userData, unsigned short flags,
// DMProcessInfoPtr): accepted; display changes are not reported to it (Amju Super Cool Pool).
B32_THUNK(_DMRegisterExtendedNotifyProc) {
    c.args.ptr();
    c.args.ptr();
    c.args.u32();
    c.args.ptr();
    c.ret(0);
}
// CGDirectDisplayID CVDisplayLinkGetCurrentCGDisplay(CVDisplayLinkRef) (1112 episode 03)
B32_THUNK(_CVDisplayLinkGetCurrentCGDisplay) { c.ret(CVDisplayLinkGetCurrentCGDisplay(linkArg(c))); }
// uint32_t CGShieldingWindowID(CGDirectDisplayID): the window that covers a captured display, and kCGNullWindowID (0) when
// none is captured. The host has neither. ShiVa3D asks it whether the game is full screen, and with 0 there it read no mouse
// button in AmericansVsAliens, which captures the displays and hides its window. TurboRacing, in a window, has 0.
B32_THUNK(_CGShieldingWindowID) {
    c.args.u32();
    c.ret(displayCaptures > 0 ? 0x7FFFFFF0u : 0u);
}
B32_THUNK(_CVDisplayLinkSetCurrentCGDisplayFromOpenGLContext) {
    CVDisplayLinkRef link = linkArg(c);
    CGLContextObj context = b32::appkit::cglFromGuest(c.args.u32());
    auto format = static_cast<CGLPixelFormatObj>(hostPointer(c.args.u32()));
    c.ret(uint32_t(CVDisplayLinkSetCurrentCGDisplayFromOpenGLContext(link, context, format)));
}
B32_THUNK(_CVDisplayLinkStart) { c.ret(uint32_t(CVDisplayLinkStart(linkArg(c)))); }
B32_THUNK(_CVDisplayLinkStop) { c.ret(uint32_t(CVDisplayLinkStop(linkArg(c)))); }
B32_THUNK(_CVDisplayLinkIsRunning) { c.ret(CVDisplayLinkIsRunning(linkArg(c))); }
B32_THUNK(_CVDisplayLinkRelease) {
    uint32_t handle = c.args.u32();
    if (handle) CVDisplayLinkRelease(static_cast<CVDisplayLinkRef>(hostPointer(handle)));
}
B32_THUNK(_CVDisplayLinkGetNominalOutputVideoRefreshPeriod) {
    // CVTime: the value as 8 bytes, its scale and its flags. A program multiplies it out (PixelConduit waits 50 periods or so before it
    // plays, and waited for ever on a value that was not set).
    StructResult out(c, 16);
    const uint32_t handle = c.args.u32();
    CVTime period = handle ? CVDisplayLinkGetNominalOutputVideoRefreshPeriod(static_cast<CVDisplayLinkRef>(hostPointer(handle))) : kCVIndefiniteTime;
    if (period.timeScale <= 0 || period.timeValue <= 0 || (period.flags & kCVTimeIsIndefinite)) period = {1, 60, 0};
    c.mem.write<int64_t>(out, period.timeValue);
    c.mem.write<int32_t>(out + 8, period.timeScale);
    c.mem.write<int32_t>(out + 12, period.flags);
}

// OSStatus CSBackupSetItemExcluded(NSURL *item, Boolean exclude, Boolean excludeByPath): Time Machine
// exclusions (Xcode 3's build folders), which are the user's to set; nothing changes.
B32_THUNK(_CSBackupSetItemExcluded) { c.ret(0); }

// --- Launch Services ------------------------------------------------------------------------

// OSStatus LSFindApplicationForInfo(OSType creator, CFStringRef bundleID, CFStringRef name,
//     FSRef *outAppRef, CFURLRef *outAppURL): the guest can't launch another app, so none is found.
B32_THUNK(_LSFindApplicationForInfo) {
    c.args.u32();
    c.args.ptr();
    c.args.ptr();
    GuestAddr ref = c.args.ptr(), url = c.args.ptr();
    if (ref) std::memset(c.mem.ptr<uint8_t>(ref), 0, 80);  // FSRef
    if (url) c.mem.write<uint32_t>(url, 0);
    c.ret(uint32_t(-10814));  // kLSApplicationNotFoundErr
}
// OSStatus LSGetApplicationForInfo(OSType type, OSType creator, CFStringRef extension, LSRolesMask, FSRef *outAppRef,
//     CFURLRef *outAppURL): as LSFindApplicationForInfo, none found. Answered 0 as a missing call, Super Sleuth's
// Director Xtra went on to use the URL never written and stopped ("not a live object").
B32_THUNK(_LSGetApplicationForInfo) {
    c.args.u32();
    c.args.u32();
    c.args.ptr();
    c.args.u32();
    GuestAddr ref = c.args.ptr(), url = c.args.ptr();
    if (ref) std::memset(c.mem.ptr<uint8_t>(ref), 0, 80);  // FSRef
    if (url) c.mem.write<uint32_t>(url, 0);
    c.ret(uint32_t(-10814));  // kLSApplicationNotFoundErr
}

// --- keyboard layout ------------------------------------------------------------------------

// TISInputSourceRef TISCopyCurrentKeyboardLayoutInputSource(void): the host's, at +1 (the guest releases it). It was
// NULL, to leave SDL its US key map; but SDL 1.3 fills its keymap only when the layout differs from the one it last
// saw, NULL at first, so every key's symbol stayed 0 (Giana's Return took no key at all).
B32_THUNK(_TISCopyCurrentKeyboardLayoutInputSource) {
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    c.ret(source ? c.rt.bridge().toGuest((id)source) : 0);
}
// The current input source itself is the host's (Unity 4 players read its type and compare it with
// kTISTypeKeyboardLayout, and stopped on the NULL it was before): its properties are the host's, bridged.
B32_THUNK(_TISGetInputSourceProperty) {
    auto source = (TISInputSourceRef)c.rt.bridge().toHost(c.args.ptr());
    auto key = (CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    void *value = source && key ? TISGetInputSourceProperty(source, key) : nullptr;
    c.ret(value ? c.rt.bridge().toGuest((id)value) : 0);
}
// OSStatus TISSelectInputSource(TISInputSourceRef) (TextInputSources.h): the Mac's keyboard stays as the user has it,
// for a program that puts back the source it read (E.P.I.C.: Wishmaster Adventures).
B32_THUNK(_TISSelectInputSource) { c.ret(0); }
B32_THUNK(_TISCopyCurrentKeyboardInputSource) {
    TISInputSourceRef source = TISCopyCurrentKeyboardInputSource();
    c.ret(source ? c.rt.bridge().toGuest((id)source) : 0);  // +1: the guest releases it
}
B32_THUNK(_TISCopyCurrentASCIICapableKeyboardInputSource) {
    TISInputSourceRef source = TISCopyCurrentASCIICapableKeyboardInputSource();
    c.ret(source ? c.rt.bridge().toGuest((id)source) : 0);  // +1: the guest releases it
}
B32_THUNK(_TISCopyCurrentASCIICapableKeyboardLayoutInputSource) {
    TISInputSourceRef source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
    c.ret(source ? c.rt.bridge().toGuest((id)source) : 0);  // +1: the guest releases it
}
// PhysicalKeyboardLayoutType KBGetLayoutType(SInt16 keyboardType): kKeyboardANSI ('ANSI', Keyboards.h); 0 is none
// of the three types it may answer.
B32_THUNK(_KBGetLayoutType) { c.ret(uint32_t('ANSI')); }
B32_THUNK(_LMGetKbdType) { c.ret(0); }
// The Keyboard Layout Services of 10.2 to 10.4 hand out the current layout's 'uchr' data, which
// here is a copy of the host's in guest memory; UCKeyTranslate reads it in place. (The data is
// self-relative, so a copy works anywhere.)
namespace {
GuestAddr guestUchr(Call &c) {
    static GuestAddr copy = [&]() -> GuestAddr {
        TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
        CFDataRef data = source ? (CFDataRef)TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) : nullptr;
        GuestAddr out = 0;
        if (data && CFDataGetLength(data) > 0) {
            out = c.heap.alloc(uint32_t(CFDataGetLength(data)));
            c.mem.copyIn(out, CFDataGetBytePtr(data), size_t(CFDataGetLength(data)));
        }
        if (source) CFRelease(source);
        return out;
    }();
    return copy;
}
}  // namespace
// A handle to that copy: the 'uchr' resource a program asks the System file for (Key Caps 10.1, by the keyboard
// script's smScriptKeys id).
GuestAddr b32_hostUchrHandle(Call &c) {
    static GuestAddr handle = 0;
    if (!handle) {
        if (GuestAddr data = guestUchr(c)) {
            handle = c.heap.calloc(1, 4);
            c.mem.write<uint32_t>(handle, data);
        }
    }
    return handle;
}
// The character a key code and classic modifiers (EventRecord's) type on the host's current layout, in Mac Roman;
// false for none, one outside Mac Roman, or a control character.
bool b32_hostKeyCharacter(uint16_t keyCode, uint16_t modifiers, uint8_t &out) {
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    if (!source) return false;
    CFDataRef data = (CFDataRef)TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData);
    bool ok = false;
    if (data) {
        UInt32 dead = 0;
        UniChar chars[4];
        UniCharCount length = 0;
        if (UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(data), keyCode, kUCKeyActionDown, (modifiers >> 8) & 0xFF,
                           LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &length, chars) == noErr &&
            length == 1 && chars[0] >= 0x20 && chars[0] != 0x7F) {
            CFStringRef text = CFStringCreateWithCharacters(nullptr, chars, 1);
            UInt8 byte = 0;
            CFIndex used = 0;
            ok = CFStringGetBytes(text, CFRangeMake(0, 1), kCFStringEncodingMacRoman, 0, false, &byte, 1, &used) == 1 && used == 1;
            if (ok) out = byte;
            CFRelease(text);
        }
    }
    CFRelease(source);
    return ok;
}
namespace {
GuestAddr keyboardLayoutRef(Call &c) {
    static GuestAddr ref = c.heap.calloc(1, 16);
    return ref;
}
}  // namespace
// void WebInitForCarbon(void): WebKit's set-up for Carbon programs, before any HIWebView. Nothing is needed for it here,
// and the HIWebView calls are missing, so a program that makes one stops there (REALbasic's runtime calls it at
// start: Sim Stapler Arena, Rats and Spears).
B32_THUNK(_WebInitForCarbon) {
    static std::once_flag logged;
    std::call_once(logged, [] { log("WebInitForCarbon: nothing to set up"); });
}
// OSStatus KLGetCurrentKeyboardLayout(KeyboardLayoutRef *)
B32_THUNK(_KLGetCurrentKeyboardLayout) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, keyboardLayoutRef(c));
    c.ret(0);
}
// OSStatus KLGetKeyboardLayoutWithIdentifier(SInt32 identifier, KeyboardLayoutRef *): the one layout there is, whose
// kKLIdentifier is 0 (below); another identifier fails with paramErr. Cider's macdrv asks for one.
B32_THUNK(_KLGetKeyboardLayoutWithIdentifier) {
    int32_t identifier = c.args.i32();
    GuestAddr out = c.args.ptr();
    if (identifier != 0) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, keyboardLayoutRef(c));
    c.ret(0);
}
// OSStatus KLGetKeyboardLayoutProperty(KeyboardLayoutRef, KeyboardLayoutPropertyTag, const void **value):
// kKLuchrData (1) is the host's layout; there is no 'KCHR' (0). The names (kKLLocalizedName 4, kKLName 5) and
// kKLLanguageCode (9) are the host's current layout's, as CFStrings the guest doesn't own; kKLIdentifier (2),
// kKLGroupIdentifier (6) and kKLKind (7) are numbers in the pointer: U.S. (0), Roman (0), uchr only (1).
// (DEFCON passes the name straight to CFStringGetCString.)
B32_THUNK(_KLGetKeyboardLayoutProperty) {
    c.args.u32();
    uint32_t tag = c.args.u32();
    GuestAddr out = c.args.ptr();
    constexpr uint32_t kKLKCHRData = 0, kKLuchrData = 1, kKLIdentifier = 2, kKLLocalizedName = 4, kKLName = 5,
                       kKLGroupIdentifier = 6, kKLKind = 7, kKLLanguageCode = 9;
    GuestAddr value = 0;
    bool known = tag == kKLKCHRData;
    if (tag == kKLuchrData) {
        value = guestUchr(c);
        known = value != 0;
    } else if (tag == kKLIdentifier || tag == kKLGroupIdentifier) {
        known = true;
    } else if (tag == kKLKind) {
        value = 1;  // kKLuchrKind
        known = true;
    } else if (tag == kKLLocalizedName || tag == kKLName || tag == kKLLanguageCode) {
        static GuestAddr names[3];
        int slot = tag == kKLLanguageCode ? 2 : tag == kKLName ? 1 : 0;
        if (!names[slot]) {
            CFStringRef text = CFSTR("U.S.");
            if (TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource()) {
                if (slot == 2) {
                    auto languages = (CFArrayRef)TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages);
                    text = languages && CFArrayGetCount(languages) ? (CFStringRef)CFArrayGetValueAtIndex(languages, 0) : CFSTR("en");
                } else if (auto name = (CFStringRef)TISGetInputSourceProperty(source, kTISPropertyLocalizedName)) {
                    text = name;
                }
                text = CFStringCreateCopy(nullptr, text);  // kept for the run: the guest doesn't own it
                CFRelease(source);
            }
            names[slot] = c.rt.bridge().toGuest((__bridge id)text);
        }
        value = names[slot];
        known = true;
    }
    if (out) c.mem.write<uint32_t>(out, value);
    c.ret(known ? 0 : uint32_t(-50));  // paramErr
}
// OSStatus UCKeyTranslate(const UCKeyboardLayout *, UInt16 keyCode, UInt16 action, UInt32 modifiers,
//     UInt32 keyboardType, OptionBits options, UInt32 *deadKeyState, UniCharCount max,
//     UniCharCount *length, UniChar *chars): the host's, on the guest's copy of a layout.
B32_THUNK(_UCKeyTranslate) {
    GuestAddr layout = c.args.ptr();
    uint16_t keyCode = uint16_t(c.args.u32()), action = uint16_t(c.args.u32());
    uint32_t modifiers = c.args.u32(), keyboardType = c.args.u32(), options = c.args.u32();
    GuestAddr deadOut = c.args.ptr();
    uint32_t maximum = c.args.u32();
    GuestAddr lengthOut = c.args.ptr(), charsOut = c.args.ptr();
    if (!layout || !deadOut) return c.ret(uint32_t(-50));
    UInt32 dead = c.mem.read<uint32_t>(deadOut);
    std::vector<UniChar> chars(std::max<uint32_t>(maximum, 1));
    UniCharCount length = 0;
    // The layout is the host's bytes as they are (guestUchr), opaque to the guest, on either byte order.
    auto *hostLayout = reinterpret_cast<const UCKeyboardLayout *>(c.mem.ptr<uint8_t>(layout));
    OSStatus status = UCKeyTranslate(hostLayout, keyCode, action, modifiers,
                                     keyboardType ? keyboardType : LMGetKbdType(), options, &dead, maximum, &length,
                                     chars.data());
    c.mem.write<uint32_t>(deadOut, dead);
    if (lengthOut) c.mem.write<uint32_t>(lengthOut, uint32_t(length));
    if (charsOut && length) c.mem.writeArray<uint16_t>(charsOut, chars.data(), std::min<size_t>(length, maximum));
    c.ret(uint32_t(status));
}

// --- symbolic hot keys (CarbonEvents.h) -----------------------------------------------------------------------

// OSStatus CopySymbolicHotKeys(CFArrayRef *outHotKeyArray): the host's list of system-wide hot keys, the array
// at +1 for the caller to release (StarCraft).
B32_THUNK(_CopySymbolicHotKeys) {
    GuestAddr out = c.args.ptr();
    CFArrayRef keys = nullptr;
    OSStatus status = CopySymbolicHotKeys(&keys);
    if (out) c.mem.write<uint32_t>(out, status == noErr && keys ? bridge(c).toGuest((id)keys) : 0);
    c.ret(uint32_t(status));
}
// void *PushSymbolicHotKeyMode(OptionBits), PopSymbolicHotKeyMode(void *token), OptionBits GetSymbolicHotKeyMode():
// "applications are only allowed to disable hotkeys if the 'Enable access for assistive devices' checkbox is
// checked ... If this feature is not enabled, PushSymbolicHotKeyMode will still push the mode request onto the mode
// stack and return a valid token, but the actual hotkey mode will not change" (CarbonEvents.h). Bridge32 is not
// trusted for that, so the stack is its own and the mode stays all enabled: the host's hot keys are never changed.
namespace {
std::mutex hotKeyLock;
std::vector<uint32_t> hotKeyModes;  // the tokens pushed, oldest first
uint32_t nextHotKeyToken = 0x484b0001;  // 'HK', any non-null value
}  // namespace
B32_THUNK(_PushSymbolicHotKeyMode) {
    c.args.u32();
    std::lock_guard guard(hotKeyLock);
    hotKeyModes.push_back(nextHotKeyToken);
    c.ret(nextHotKeyToken++);
}
B32_THUNK(_PopSymbolicHotKeyMode) {
    uint32_t token = c.args.u32();
    std::lock_guard guard(hotKeyLock);
    hotKeyModes.erase(std::remove(hotKeyModes.begin(), hotKeyModes.end(), token), hotKeyModes.end());
}
B32_THUNK(_GetSymbolicHotKeyMode) { c.ret(0); }  // kHIHotKeyModeAllEnabled

// --- IOKit: the registry where a device name leads, and discs of its own --------------
//
// A disc check (Age of Mythology's) matches a volume by name, reads the mount table for a
// read-only local one, and asks IOKit whether its device sits on CD media. The host has no
// discs, but its disc images are discs to a guest: asked for optical media, each mounted
// disc volume (core/thunks/Discs.h) gets an IOCDMedia of its own, with the volume's IOMedia
// under it as a partition's is on the real thing.

constexpr uint32_t kIOReturnFailure = 0xE00002BC;
#define B32_IOKIT_ERROR(symbol) B32_THUNK(symbol) { c.ret(kIOReturnFailure); }
#define B32_NOTHING(symbol) B32_THUNK(symbol) { c.ret(0); }

B32_DATA(_kIOMasterPortDefault, 4) {}

// The registry entries a guest sees for a disc: the IOCDMedia that is its whole media, and
// the IOMedia of each volume mounted from it. A handle is minted far above the mach ports
// io_object_t values are, so the host's own can't be mistaken for one. Entries live as long
// as the guest runs; an iterator goes when released.
namespace {
struct FakeEntry {
    const char *cls = nullptr;  // the class IOObjectGetClass reports; null when the handle is the host's
    std::string bsd;            // the media's "BSD Name"
    uint32_t parent = 0;        // the entry above, 0 at the top
};
std::mutex fakeLock;
std::unordered_map<uint32_t, FakeEntry> fakeRegistry;
std::unordered_map<uint32_t, std::vector<uint32_t>> fakeIterators;  // what an iterator has left
uint32_t nextFakeHandle = 0x70000000;

uint32_t mintFake(const char *cls, std::string bsd, uint32_t parent) {
    std::lock_guard guard(fakeLock);
    uint32_t handle = nextFakeHandle++;
    fakeRegistry.emplace(handle, FakeEntry{cls, std::move(bsd), parent});
    return handle;
}
uint32_t mintFakeIterator(std::vector<uint32_t> entries) {
    std::lock_guard guard(fakeLock);
    uint32_t handle = nextFakeHandle++;
    fakeIterators.emplace(handle, std::move(entries));
    return handle;
}
FakeEntry fakeEntry(uint32_t handle) {
    std::lock_guard guard(fakeLock);
    auto it = fakeRegistry.find(handle);
    return it == fakeRegistry.end() ? FakeEntry{} : it->second;
}
bool isFakeHandle(uint32_t handle) {
    std::lock_guard guard(fakeLock);
    return fakeRegistry.count(handle) != 0 || fakeIterators.count(handle) != 0;
}
// The host notification ports behind the guest's handles.
std::mutex portsLock;
std::unordered_map<uint32_t, IONotificationPortRef> ports;
IONotificationPortRef hostPort(uint32_t handle) {
    std::lock_guard guard(portsLock);
    auto it = ports.find(handle);
    return it == ports.end() ? nullptr : it->second;
}
}  // namespace

// io_service_t CGDisplayIOServicePort(display): an IOFramebuffer entry of the guest's own, since
// Apple Silicon's displays have none with the properties games read (IOFBMemorySize), one per display.
namespace {
// The video memory a game is told of: the GL renderer's, at most 1 GB, which a 32-bit count of bytes
// still holds.
uint32_t framebufferMemory() {
    static uint32_t bytes = [] {
        GLint megabytes = 0, count = 0;
        CGLRendererInfoObj info = nullptr;
        if (CGLQueryRendererInfo(CGDisplayIDToOpenGLDisplayMask(CGMainDisplayID()), &info, &count) == kCGLNoError) {
            for (GLint i = 0; i < count && !megabytes; i++) {
                GLint accelerated = 0;
                CGLDescribeRenderer(info, i, kCGLRPAccelerated, &accelerated);
                if (accelerated) CGLDescribeRenderer(info, i, kCGLRPVideoMemoryMegabytes, &megabytes);
            }
            CGLDestroyRendererInfo(info);
        }
        return uint32_t(std::clamp<GLint>(megabytes, 64, 1024)) << 20;
    }();
    return bytes;
}
}  // namespace
B32_THUNK(_CGDisplayIOServicePort) {
    uint32_t display = c.args.u32();
    static std::mutex lock;
    static std::unordered_map<uint32_t, uint32_t> entries;
    std::lock_guard guard(lock);
    uint32_t &entry = entries[display];
    if (!entry) entry = mintFake("IOFramebuffer", "", 0);
    c.ret(entry);
}

// --- Bridge32's HID keyboard -----------------------------------------------------------------------------
// The one HID device a guest finds: a keyboard, with an element per key (usage page 7), whose cookie is its
// usage plus 0x100. Its IOCFPlugIn and IOHIDDeviceInterface are COM objects in guest memory, a pointer to a
// table of stubs, which IOHIDLibObsolete.h lays out (the IUnknown part first: a reserved word, QueryInterface,
// AddRef, Release). getElementValue answers from the keys GetKeys reports; the rest succeed doing nothing,
// or say unsupported. Queues aren't given.
namespace {
// HID usage (keyboard page) -> Mac virtual key code, matched by name between IOHIDUsageTables.h and
// HIToolbox's Events.h (10.6 SDK); 0xff: no key on a Mac keyboard.
const uint8_t kHidToMacKey[0xe8] = {
    0xff, 0xff, 0xff, 0xff, 0x00, 0x0b, 0x08, 0x02, 0x0e, 0x03, 0x05, 0x04,
    0x22, 0x26, 0x28, 0x25, 0x2e, 0x2d, 0x1f, 0x23, 0x0c, 0x0f, 0x01, 0x11,
    0x20, 0x09, 0x0d, 0x07, 0x10, 0x06, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16,
    0x1a, 0x1c, 0x19, 0x1d, 0x24, 0x35, 0x33, 0x30, 0x31, 0x1b, 0x18, 0x21,
    0x1e, 0x2a, 0xff, 0x29, 0x27, 0x32, 0x2b, 0x2f, 0x2c, 0x39, 0x7a, 0x78,
    0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6d, 0x67, 0x6f, 0xff, 0xff,
    0xff, 0xff, 0x73, 0x74, 0x75, 0x77, 0x79, 0x7c, 0x7b, 0x7d, 0x7e, 0x47,
    0x4b, 0x43, 0x4e, 0x45, 0x4c, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
    0x5b, 0x5c, 0x52, 0x41, 0x0a, 0xff, 0xff, 0x51, 0x69, 0x6b, 0x71, 0x6a,
    0x40, 0x4f, 0x50, 0x5a, 0xff, 0xff, 0xff, 0xff, 0xff, 0x72, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x4a, 0x48, 0x49, 0xff, 0xff,
    0xff, 0x5f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0x24, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x3b, 0x38, 0x3a, 0x37,
    0x3e, 0x3c, 0x3d, 0xff,
};
// The keys' names, for a game's controls screen (Events.h's kVK_ names without their ANSI_ prefix).
const char *const kHidKeyNames[0xe8] = {
    nullptr, nullptr, nullptr, nullptr, "A", "B", "C", "D",
    "E", "F", "G", "H", "I", "J", "K", "L",
    "M", "N", "O", "P", "Q", "R", "S", "T",
    "U", "V", "W", "X", "Y", "Z", "1", "2",
    "3", "4", "5", "6", "7", "8", "9", "0",
    "Return", "Escape", "Delete", "Tab", "Space", "-", "=", "[",
    "]", "\\", nullptr, ";", "'", "`", ",", ".",
    "/", "CapsLock", "F1", "F2", "F3", "F4", "F5", "F6",
    "F7", "F8", "F9", "F10", "F11", "F12", nullptr, nullptr,
    nullptr, nullptr, "Home", "PageUp", "ForwardDelete", "End", "PageDown", "RightArrow",
    "LeftArrow", "DownArrow", "UpArrow", "KeypadClear", "KeypadDivide", "KeypadMultiply", "KeypadMinus", "KeypadPlus",
    "KeypadEnter", "Keypad1", "Keypad2", "Keypad3", "Keypad4", "Keypad5", "Keypad6", "Keypad7",
    "Keypad8", "Keypad9", "Keypad0", "KeypadDecimal", "Section", nullptr, nullptr, "KeypadEquals",
    "F13", "F14", "F15", "F16", "F17", "F18", "F19", "F20",
    nullptr, nullptr, nullptr, nullptr, nullptr, "Help", nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, "Mute",
    "VolumeUp", "VolumeDown", nullptr, nullptr, nullptr, "KeypadComma", nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, "Return", nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
    nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr,
    "Control", "Shift", "Option", "Command", "RightControl", "RightShift", "RightOption", nullptr,
};
constexpr uint32_t kCookieBase = 0x100;
constexpr int32_t kUnsupported = int32_t(0xe00002c7);  // kIOReturnUnsupported

// The keyboard sits under an IOUSBInterface under an IOUSBDevice, as a USB keyboard does: Apple's HID Utilities
// (Unity 1.x and 2.x players) read a device's usage, vendor and name only after finding its two parents in the
// IOService plane and the second one's properties, and queue only devices whose usage they read.
uint32_t usbDevice() {
    static uint32_t handle = mintFake("IOUSBDevice", "", 0);
    return handle;
}
uint32_t virtualKeyboard() {
    static uint32_t handle = mintFake("IOHIDDevice", "", mintFake("IOUSBInterface", "", usbDevice()));
    return handle;
}
NSDictionary *usbDeviceProperties() {
    static NSDictionary *properties = [@{@"USB Product Name": @"Bridge32 Keyboard", @"USB Vendor Name": @"Bridge32",
                                         @"idVendor": @0x05ac, @"idProduct": @0x0221, @"locationID": @0x1d100000} retain];
    return properties;
}
NSDictionary *keyboardProperties() {
    static NSDictionary *properties = [] {
        NSMutableArray *keys = [NSMutableArray array];
        for (uint32_t usage = 4; usage < 0xe8; usage++) {
            if (kHidToMacKey[usage] == 0xff) continue;
            [keys addObject:@{@"ElementCookie": @(kCookieBase + usage), @"Type": @2 /* input button */,
                              @"UsagePage": @7, @"Usage": @(usage), @"Min": @0, @"Max": @1, @"ScaledMin": @0,
                              @"ScaledMax": @1, @"Size": @1, @"Name": @(kHidKeyNames[usage] ?: "Key")}];
        }
        NSDictionary *collection = @{@"ElementCookie": @1, @"Type": @513 /* collection */, @"UsagePage": @1,
                                     @"Usage": @6, @"Min": @0, @"Max": @0, @"ScaledMin": @0, @"ScaledMax": @0,
                                     @"Name": @"Keyboard", @"Elements": keys};
        return [@{@"Product": @"Bridge32 Keyboard", @"Manufacturer": @"Bridge32", @"VendorID": @0x05ac,
                  @"ProductID": @0x0221, @"VersionNumber": @1, @"LocationID": @0x1d100000, @"PrimaryUsagePage": @1, @"PrimaryUsage": @6,
                  @"Transport": @"USB", @"Elements": @[collection]} retain];
    }();
    return properties;
}
// A mouse of Bridge32's own: three buttons (button page 9), X, Y and a wheel (generic desktop 0x30, 0x31, 0x38).
// Allegro 4.2's Mac mouse driver counts a HID mouse's buttons and won't install without one (Zelda Classic); the
// pointer itself comes from the window's events. Babylon 5: I've Found Her opens every HID device and reads its pointer
// from this one alone. Its values come from the program's mouse events (startHidMouse).
constexpr uint32_t kMouseCookieBase = 0x3000;
uint32_t virtualMouse() {
    static uint32_t handle = mintFake("IOHIDDevice", "", mintFake("IOUSBInterface", "", usbDevice()));
    return handle;
}
NSDictionary *mouseProperties() {
    static NSDictionary *properties = [] {
        NSMutableArray *elements = [NSMutableArray array];
        for (int button = 1; button <= 3; button++)
            [elements addObject:@{@"ElementCookie": @(kMouseCookieBase + button), @"Type": @2 /* input button */,
                                  @"UsagePage": @9, @"Usage": @(button), @"Min": @0, @"Max": @1, @"ScaledMin": @0,
                                  @"ScaledMax": @1, @"Size": @1, @"Name": [NSString stringWithFormat:@"Button %d", button]}];
        const int axes[3] = {0x30, 0x31, 0x38};
        for (int i = 0; i < 3; i++)
            [elements addObject:@{@"ElementCookie": @(kMouseCookieBase + 0x10 + i), @"Type": @1 /* input misc */,
                                  @"UsagePage": @1, @"Usage": @(axes[i]), @"Min": @-127, @"Max": @127,
                                  @"ScaledMin": @-127, @"ScaledMax": @127, @"Size": @8, @"IsRelative": @YES,
                                  @"Name": i == 0 ? @"X" : i == 1 ? @"Y" : @"Wheel"}];
        NSDictionary *collection = @{@"ElementCookie": @(kMouseCookieBase), @"Type": @513 /* collection */,
                                     @"UsagePage": @1, @"Usage": @2, @"Min": @0, @"Max": @0, @"ScaledMin": @0,
                                     @"ScaledMax": @0, @"Name": @"Mouse", @"Elements": elements};
        return [@{@"Product": @"Bridge32 Mouse", @"Manufacturer": @"Bridge32", @"VendorID": @0x05ac,
                  @"ProductID": @0x0304, @"VersionNumber": @1, @"LocationID": @0x1d200000, @"PrimaryUsagePage": @1,
                  @"PrimaryUsage": @2, @"Transport": @"USB", @"Elements": @[collection]} retain];
    }();
    return properties;
}
// Whether a matching dictionary for IOHIDDevice names a mouse (generic desktop page 1, usage 2), by
// PrimaryUsagePage/PrimaryUsage, DeviceUsagePage/DeviceUsage or among DeviceUsagePairs.
bool matchesMouse(CFDictionaryRef matching) {
    NSDictionary *d = (__bridge NSDictionary *)matching;
    auto names = [](id page, id usage) { return page && usage && [page intValue] == 1 && [usage intValue] == 2; };
    if (NSArray *pairs = d[@"DeviceUsagePairs"]; [pairs isKindOfClass:[NSArray class]])
        for (NSDictionary *pair in pairs)
            if ([pair isKindOfClass:[NSDictionary class]] && names(pair[@"DeviceUsagePage"], pair[@"DeviceUsage"])) return true;
    if (!d[@"DeviceUsagePairs"] && !d[@"PrimaryUsagePage"] && !d[@"PrimaryUsage"] && !d[@"DeviceUsagePage"] && !d[@"DeviceUsage"])
        return true;  // a search for every HID device
    return names(d[@"PrimaryUsagePage"], d[@"PrimaryUsage"]) || names(d[@"DeviceUsagePage"], d[@"DeviceUsage"]);
}
// Whether a matching dictionary for IOHIDDevice would match the keyboard: it names no usage, or a keyboard's
// (generic desktop page 1, usage 6), by PrimaryUsagePage/PrimaryUsage, DeviceUsagePage/DeviceUsage or among
// DeviceUsagePairs. A search for joysticks (DDHidLib's, Mr Dork 2's) must not find it.
bool matchesKeyboard(CFDictionaryRef matching) {
    NSDictionary *d = (__bridge NSDictionary *)matching;
    auto fits = [](id page, id usage) {
        return (!page || [page intValue] == 1) && (!usage || [usage intValue] == 6);
    };
    if (NSArray *pairs = d[@"DeviceUsagePairs"]; [pairs isKindOfClass:[NSArray class]] && pairs.count) {
        for (NSDictionary *pair in pairs)
            if ([pair isKindOfClass:[NSDictionary class]] && fits(pair[@"DeviceUsagePage"], pair[@"DeviceUsage"])) return true;
        return false;
    }
    return fits(d[@"PrimaryUsagePage"], d[@"PrimaryUsage"]) && fits(d[@"DeviceUsagePage"], d[@"DeviceUsage"]);
}

// A COM object: a guest word holding the address of a table of stubs named "_b32hid<suffix>_<method>".
GuestAddr makeComObject(Call &c, const char *const *methods, size_t count) {
    GuestAddr table = c.heap.calloc(uint32_t(count), 4);
    for (size_t i = 0; i < count; i++)
        if (methods[i]) c.mem.write<uint32_t>(table + uint32_t(i) * 4, c.rt.thunks().stubFor(methods[i]));
    GuestAddr object = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(object, table);
    return object;
}
GuestAddr keyboardDevice(Call &c) {
    static GuestAddr device = 0;
    if (!device) {
        static const char *const kDevice[] = {
            nullptr, "_b32hid_QueryInterface", "_b32hid_AddRef", "_b32hid_Release",
            "_b32hidq_createAsyncEventSource", "_b32hidq_getAsyncEventSource", "_b32hid_unsupported", "_b32hid_null",  // async source, port
            "_b32hid_success", "_b32hid_success", "_b32hid_success",                     // open, close, setRemovalCallback
            "_b32hid_getElementValue", "_b32hid_unsupported", "_b32hid_getElementValue",   // get, set, query
            "_b32hid_success", "_b32hid_success",                                          // start, stop all queues
            "_b32hid_allocQueue", "_b32hid_null",                                          // allocQueue, allocOutputTransaction
            "_b32hid_unsupported", "_b32hid_unsupported", "_b32hid_unsupported", "_b32hid_unsupported",
        };
        device = makeComObject(c, kDevice, sizeof kDevice / sizeof *kDevice);
    }
    return device;
}
GuestAddr keyboardPlugIn(Call &c) {
    static GuestAddr plugIn = 0;
    if (!plugIn) {
        // IOCFPlugInInterface: IUnknown, then version and revision (two UInt16 in one word), Probe, Start, Stop.
        static const char *const kPlugIn[] = {nullptr, "_b32hid_QueryInterface", "_b32hid_AddRef", "_b32hid_Release",
                                             nullptr, "_b32hid_success", "_b32hid_success", "_b32hid_success"};
        plugIn = makeComObject(c, kPlugIn, sizeof kPlugIn / sizeof *kPlugIn);
        GuestAddr table = c.mem.read<uint32_t>(plugIn);
        c.mem.write<uint16_t>(table + 16, 1);
    }
    return plugIn;
}
}  // namespace

// HRESULT QueryInterface(void *self, REFIID iid (16 bytes by value), LPVOID *ppv): the device interface,
// whichever was asked for (the plug-in is only ever asked for it).
B32_THUNK(_b32hid_QueryInterface) {
    c.args.ptr();
    for (int i = 0; i < 4; i++) c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, keyboardDevice(c));
    c.ret(0);
}
B32_THUNK(_b32hid_AddRef) { c.ret(1); }
B32_THUNK(_b32hid_Release) { c.ret(1); }
B32_THUNK(_b32hid_success) { c.ret(0); }
B32_THUNK(_b32hid_null) { c.ret(0); }
B32_THUNK(_b32hid_unsupported) { c.ret(uint32_t(kUnsupported)); }
// The keyboard's event queues (IOHIDQueueInterface), as Apple's HID Utilities use them (Unity 1.x and 2.x
// players: allocQueue, create, addElement for each key, start, then getNextEvent each frame until it underruns).
// Each key's change of state, as noteKey records it, goes to every started queue that has the key's element.
namespace {
struct HidEvent {
    uint32_t cookie;
    int32_t value;
    uint64_t when;
};
struct HidQueue {
    uint32_t depth = 0;
    bool started = false;
    std::set<uint32_t> cookies;
    std::deque<HidEvent> events;
    // The callout setEventCallout gave, made from the run loop that has the queue's source (createAsyncEventSource).
    CFRunLoopSourceRef source = nullptr;
    std::set<CFRunLoopRef> loops;
    GuestAddr callback = 0, target = 0, refcon = 0;
    void add(const HidEvent &event) {
        if (depth && events.size() >= depth) events.pop_front();
        events.push_back(event);
        if (!source) return;
        CFRunLoopSourceSignal(source);
        for (CFRunLoopRef loop : loops) CFRunLoopWakeUp(loop);
    }
};
std::mutex hidQueueLock;
std::map<GuestAddr, HidQueue> hidQueues;
constexpr int32_t kUnderrun = int32_t(0xe00002e7);  // kIOReturnUnderrun
HidQueue *hidQueue(GuestAddr self) {  // under hidQueueLock
    auto it = hidQueues.find(self);
    return it == hidQueues.end() ? nullptr : &it->second;
}
}  // namespace
namespace b32::appkit {
void noteHidKey(unsigned short code, bool down) {
    uint32_t usage = 0;
    for (uint32_t u = 0; u < sizeof kHidToMacKey; u++)
        if (kHidToMacKey[u] == code) { usage = u; break; }
    if (!usage) return;
    uint32_t cookie = kCookieBase + usage;
    uint64_t now = b32::guestNow();
    std::lock_guard guard(hidQueueLock);
    for (auto &[self, q] : hidQueues) {
        if (!q.started || !q.cookies.count(cookie)) continue;
        q.add({cookie, down ? 1 : 0, now});
    }
}
}  // namespace b32::appkit
// The mouse: its movement, wheel and buttons go to the started queues as they come, and are added up for getElementValue,
// which gives what came since it was last read.
namespace {
double hidMouseTotal[3];     // X, Y and wheel, not yet read (under hidQueueLock)
double hidMouseFraction[3];  // what is left of each after the whole units queued
uint32_t hidMouseButtons = 0;
void queueHidValue(uint32_t cookie, int32_t value, uint64_t now) {  // under hidQueueLock
    for (auto &[self, q] : hidQueues) {
        if (!q.started || !q.cookies.count(cookie)) continue;
        q.add({cookie, value, now});
    }
}
void noteHidMouse(NSEvent *event) {
    uint64_t now = b32::guestNow();
    std::lock_guard guard(hidQueueLock);
    auto move = [&](int axis, double by) {
        if (by == 0) return;
        hidMouseTotal[axis] += by;
        hidMouseFraction[axis] += by;
        int32_t whole = int32_t(hidMouseFraction[axis]);
        if (!whole) return;
        hidMouseFraction[axis] -= whole;
        queueHidValue(kMouseCookieBase + 0x10 + uint32_t(axis), whole, now);
    };
    auto press = [&](NSInteger number, bool down) {
        // NSEvent numbers the left, right and other buttons 0, 1 and 2, as HID's 1, 2 and 3.
        if (number < 0 || number > 2) return;
        if (down) hidMouseButtons |= 1u << number;
        else hidMouseButtons &= ~(1u << number);
        queueHidValue(kMouseCookieBase + 1 + uint32_t(number), down ? 1 : 0, now);
    };
    switch (event.type) {
    case NSEventTypeMouseMoved:
    case NSEventTypeLeftMouseDragged:
    case NSEventTypeRightMouseDragged:
    case NSEventTypeOtherMouseDragged: {
        double x, y;
        if (!b32::appkit::scriptedContentPoint(x, y)) {
            move(0, event.deltaX), move(1, event.deltaY);
            break;
        }
        // A scripted run (B32_CLICKS): to the corner once, then by the change since the last movement. The events' own
        // movement has the corner's jump in it after each warp, and a program that adds up a frame's movements stays there.
        static bool pinned = false;
        static double lastX = 0, lastY = 0;
        if (!pinned) {
            pinned = true;
            move(0, -20000), move(1, -20000);
            break;
        }
        move(0, x - lastX), move(1, y - lastY);
        lastX = x, lastY = y;
        break;
    }
    case NSEventTypeScrollWheel: move(2, event.deltaY); break;
    case NSEventTypeLeftMouseDown: press(0, true); break;
    case NSEventTypeLeftMouseUp: press(0, false); break;
    case NSEventTypeRightMouseDown: press(1, true); break;
    case NSEventTypeRightMouseUp: press(1, false); break;
    case NSEventTypeOtherMouseDown: press(event.buttonNumber, true); break;
    case NSEventTypeOtherMouseUp: press(event.buttonNumber, false); break;
    default: break;
    }
}
// Called when a program opens the mouse. Its windows are told to send movements, which a window does only when asked to.
void startHidMouse() {
    static std::once_flag once;
    std::call_once(once, [] {
        dispatch_async(dispatch_get_main_queue(), ^{
            b32::appkit::observeDequeuedEvents(^(NSEvent *event) { noteHidMouse(event); });
            for (NSWindow *window in NSApp.windows) window.acceptsMouseMovedEvents = YES;
            [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidBecomeKeyNotification
                                                            object:nil
                                                             queue:nil
                                                        usingBlock:^(NSNotification *note) {
                                                            ((NSWindow *)note.object).acceptsMouseMovedEvents = YES;
                                                        }];
        });
    });
}
}  // namespace
// IOHIDQueueInterface **allocQueue(void *self)
B32_THUNK(_b32hid_allocQueue) {
    static const char *const kQueue[] = {
        nullptr, "_b32hid_QueryInterface", "_b32hid_AddRef", "_b32hid_Release",
        "_b32hidq_createAsyncEventSource", "_b32hidq_getAsyncEventSource", "_b32hid_unsupported", "_b32hid_null",  // async source, port
        "_b32hidq_create", "_b32hidq_dispose", "_b32hidq_addElement", "_b32hidq_removeElement",
        "_b32hidq_hasElement", "_b32hidq_start", "_b32hidq_stop", "_b32hidq_getNextEvent",
        "_b32hidq_setEventCallout", "_b32hid_unsupported",  // setEventCallout, getEventCallout
    };
    GuestAddr queue = makeComObject(c, kQueue, sizeof kQueue / sizeof *kQueue);
    b32::appkit::keyIsDown(0);  // the key monitor, on the first call
    std::lock_guard guard(hidQueueLock);
    hidQueues[queue];
    c.ret(queue);
}
// IOReturn createAsyncEventSource(void *self, CFRunLoopSourceRef *source), CFRunLoopSourceRef getAsyncEventSource(void
// *self) and IOReturn setEventCallout(void *self, IOHIDCallbackFunction, void *target, void *refcon). The callout is
// void (*)(void *target, IOReturn result, void *refcon, void *sender), the sender the queue, on the thread whose run loop has
// the source (StepMania's keyboard, on a thread of its own). A device's source is one that is never signalled.
namespace {
GuestAddr hidSelf(const void *info) { return GuestAddr(reinterpret_cast<uintptr_t>(info)); }
void hidCallout(void *info) {
    GuestAddr self = hidSelf(info), callback = 0, target = 0, refcon = 0;
    {
        std::lock_guard guard(hidQueueLock);
        if (HidQueue *q = hidQueue(self); q && !q->events.empty()) callback = q->callback, target = q->target, refcon = q->refcon;
    }
    if (callback) Runtime::threadCpu().call(callback, {target, 0, refcon, self});
}
CFRunLoopSourceRef hidSource(GuestAddr self) {
    CFRunLoopSourceContext context{};
    context.info = reinterpret_cast<void *>(uintptr_t(self));
    context.perform = hidCallout;
    context.schedule = [](void *info, CFRunLoopRef loop, CFRunLoopMode) {
        std::lock_guard guard(hidQueueLock);
        if (HidQueue *q = hidQueue(hidSelf(info))) q->loops.insert(loop);
    };
    context.cancel = [](void *info, CFRunLoopRef loop, CFRunLoopMode) {
        std::lock_guard guard(hidQueueLock);
        if (HidQueue *q = hidQueue(hidSelf(info))) q->loops.erase(loop);
    };
    return CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
}
std::map<GuestAddr, CFRunLoopSourceRef> hidDeviceSources;  // under hidQueueLock
}  // namespace
B32_THUNK(_b32hidq_createAsyncEventSource) {
    GuestAddr self = c.args.ptr(), out = c.args.ptr();
    CFRunLoopSourceRef source;
    {
        std::lock_guard guard(hidQueueLock);
        HidQueue *q = hidQueue(self);
        CFRunLoopSourceRef &slot = q ? q->source : hidDeviceSources[self];
        if (!slot) slot = hidSource(self);
        source = slot;
    }
    CFRetain(source);
    if (out) c.mem.write<uint32_t>(out, bridge(c).toGuest((id)source));
    c.ret(0);
}
B32_THUNK(_b32hidq_getAsyncEventSource) {
    GuestAddr self = c.args.ptr();
    CFRunLoopSourceRef source = nullptr;
    {
        std::lock_guard guard(hidQueueLock);
        if (HidQueue *q = hidQueue(self)) source = q->source;
        else if (auto it = hidDeviceSources.find(self); it != hidDeviceSources.end()) source = it->second;
    }
    c.ret(source ? bridge(c).toGuest((id)source) : 0);
}
B32_THUNK(_b32hidq_setEventCallout) {
    GuestAddr self = c.args.ptr(), callback = c.args.ptr(), target = c.args.ptr(), refcon = c.args.ptr();
    std::lock_guard guard(hidQueueLock);
    HidQueue *q = hidQueue(self);
    if (q) q->callback = callback, q->target = target, q->refcon = refcon;
    c.ret(q ? 0 : uint32_t(kUnsupported));
}
// IOReturn create(void *self, UInt32 flags, UInt32 depth)
B32_THUNK(_b32hidq_create) {
    GuestAddr self = c.args.ptr();
    c.args.u32();
    uint32_t depth = c.args.u32();
    std::lock_guard guard(hidQueueLock);
    HidQueue *q = hidQueue(self);
    if (q) q->depth = depth;
    c.ret(q ? 0 : uint32_t(kUnsupported));
}
// IOReturn dispose(void *self)
B32_THUNK(_b32hidq_dispose) {
    GuestAddr self = c.args.ptr();
    CFRunLoopSourceRef source = nullptr;
    {
        std::lock_guard guard(hidQueueLock);
        if (HidQueue *q = hidQueue(self)) source = q->source, *q = HidQueue{};
    }
    if (source) {
        CFRunLoopSourceInvalidate(source);  // its cancel callback uses the lock
        CFRelease(source);
    }
    c.ret(0);
}
// IOReturn addElement(void *self, IOHIDElementCookie, UInt32 flags), removeElement(void *self, cookie)
B32_THUNK(_b32hidq_addElement) {
    GuestAddr self = c.args.ptr();
    uint32_t cookie = c.args.u32();
    std::lock_guard guard(hidQueueLock);
    if (HidQueue *q = hidQueue(self)) q->cookies.insert(cookie);
    c.ret(0);
}
B32_THUNK(_b32hidq_removeElement) {
    GuestAddr self = c.args.ptr();
    uint32_t cookie = c.args.u32();
    std::lock_guard guard(hidQueueLock);
    if (HidQueue *q = hidQueue(self)) q->cookies.erase(cookie);
    c.ret(0);
}
// Boolean hasElement(void *self, IOHIDElementCookie)
B32_THUNK(_b32hidq_hasElement) {
    GuestAddr self = c.args.ptr();
    uint32_t cookie = c.args.u32();
    std::lock_guard guard(hidQueueLock);
    HidQueue *q = hidQueue(self);
    c.ret(q && q->cookies.count(cookie) ? 1 : 0);
}
// IOReturn start(void *self), stop(void *self)
B32_THUNK(_b32hidq_start) {
    GuestAddr self = c.args.ptr();
    std::lock_guard guard(hidQueueLock);
    if (HidQueue *q = hidQueue(self)) q->started = true;
    c.ret(0);
}
B32_THUNK(_b32hidq_stop) {
    GuestAddr self = c.args.ptr();
    std::lock_guard guard(hidQueueLock);
    if (HidQueue *q = hidQueue(self)) q->started = false;
    c.ret(0);
}
// IOReturn getNextEvent(void *self, IOHIDEventStruct *, AbsoluteTime maxTime, UInt32 timeoutMS): the oldest
// event, or kIOReturnUnderrun when there is none.
B32_THUNK(_b32hidq_getNextEvent) {
    GuestAddr self = c.args.ptr();
    GuestAddr event = c.args.ptr();
    HidEvent e{};
    {
        std::lock_guard guard(hidQueueLock);
        HidQueue *q = hidQueue(self);
        if (!q || q->events.empty() || !event) {
            c.ret(uint32_t(kUnderrun));
            return;
        }
        e = q->events.front();
        q->events.pop_front();
    }
    // kIOHIDElementTypeInput_Misc for the mouse's axes and kIOHIDElementTypeInput_Button for the rest
    c.mem.write<uint32_t>(event, e.cookie >= kMouseCookieBase + 0x10 ? 1 : 2);
    c.mem.write<uint32_t>(event + 4, e.cookie);
    c.mem.write<int32_t>(event + 8, e.value);
    c.mem.write<uint32_t>(event + 12, uint32_t(e.when));
    c.mem.write<uint32_t>(event + 16, uint32_t(e.when >> 32));
    c.mem.write<uint32_t>(event + 20, 0);
    c.mem.write<uint32_t>(event + 24, 0);
    c.ret(0);
}
// IOReturn getElementValue(void *self, IOHIDElementCookie, IOHIDEventStruct *): type 0, cookie 4, value 8,
// timestamp 12, longValueSize 20, longValue 24 (28 bytes in i386).
B32_THUNK(_b32hid_getElementValue) {
    c.args.ptr();
    uint32_t cookie = c.args.u32();
    GuestAddr event = c.args.ptr();
    if (uint32_t element = cookie - kMouseCookieBase; event && cookie > kMouseCookieBase && element <= 0x12) {
        int32_t value = 0;
        bool axis = element >= 0x10;
        if (!axis && element > 3) return c.ret(uint32_t(kUnsupported));
        {
            std::lock_guard guard(hidQueueLock);
            if (axis) {
                double &total = hidMouseTotal[element - 0x10];
                value = int32_t(total);
                total -= value;
            } else {
                value = hidMouseButtons >> (element - 1) & 1;
            }
        }
        uint64_t when = b32::guestNow();
        const uint32_t words[7] = {axis ? 1u : 2u, cookie, uint32_t(value), uint32_t(when), uint32_t(when >> 32), 0, 0};
        for (uint32_t i = 0; i < 7; i++) c.mem.write<uint32_t>(event + i * 4, words[i]);
        return c.ret(0);
    }
    uint32_t usage = cookie - kCookieBase;
    if (!event || cookie < kCookieBase || usage >= sizeof kHidToMacKey || kHidToMacKey[usage] == 0xff) {
        c.ret(uint32_t(kUnsupported));
        return;
    }
    uint64_t now = b32::guestNow();
    c.mem.write<uint32_t>(event, 2);
    c.mem.write<uint32_t>(event + 4, cookie);
    c.mem.write<int32_t>(event + 8, b32::appkit::keyIsDown(kHidToMacKey[usage]) ? 1 : 0);
    c.mem.write<uint32_t>(event + 12, uint32_t(now));  // UnsignedWide: lo first on a little-endian Mac
    c.mem.write<uint32_t>(event + 16, uint32_t(now >> 32));
    c.mem.write<uint32_t>(event + 20, 0);
    c.mem.write<uint32_t>(event + 24, 0);
    c.ret(0);
}
// CFUUIDRef CFUUIDGetConstantUUIDWithBytes(CFAllocatorRef, UInt8 byte0, ..., UInt8 byte15): called directly,
// since arm64 packs byte arguments past the eighth one to a byte each on the stack, which the table's words
// didn't (CoreFoundation trapped in its allocator: Nanosaur 2's HID interface IDs). A constant, not owned.
B32_THUNK(_CFUUIDGetConstantUUIDWithBytes) {
    c.args.ptr();
    UInt8 b[16];
    for (UInt8 &byte : b) byte = UInt8(c.args.u32());
    CFUUIDRef uuid = CFUUIDGetConstantUUIDWithBytes(nullptr, b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8],
                                                    b[9], b[10], b[11], b[12], b[13], b[14], b[15]);
    c.ret(uuid ? bridge(c).toGuest((id)uuid) : 0);
}
// kern_return_t IORegistryEntryCreateCFProperties(entry, CFMutableDictionaryRef *, allocator, options): the
// keyboard's, the mouse's and their USB device's; no other entry's are read.
B32_THUNK(_IORegistryEntryCreateCFProperties) {
    uint32_t entry = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (entry && (entry == virtualKeyboard() || entry == virtualMouse() || entry == usbDevice())) {
        NSDictionary *properties = entry == usbDevice()      ? usbDeviceProperties()
                                   : entry == virtualMouse() ? mouseProperties()
                                                             : keyboardProperties();
        if (out) c.mem.write<uint32_t>(out, bridge(c).toGuest([properties mutableCopy]));
        c.ret(kIOReturnSuccess);
        return;
    }
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(kIOReturnUnsupported));
}

// CFMutableDictionaryRef IOServiceMatching(const char *className): a real dictionary, which
// IOServiceGetMatchingServices answers.
B32_THUNK(_IOServiceMatching) {
    GuestAddr name = c.args.ptr();
    CFMutableDictionaryRef matching = name ? IOServiceMatching(c.mem.cstr(name)) : nullptr;
    c.ret(matching ? bridge(c).toGuest((id)CFBridgingRelease(matching)) : 0);
}
// CFMutableDictionaryRef IOServiceNameMatching(const char *name)
B32_THUNK(_IOServiceNameMatching) {
    GuestAddr name = c.args.ptr();
    CFMutableDictionaryRef matching = name ? IOServiceNameMatching(c.mem.cstr(name)) : nullptr;
    c.ret(matching ? bridge(c).toGuest((id)CFBridgingRelease(matching)) : 0);
}
// kern_return_t IOMasterPort(mach_port_t bootstrapPort, mach_port_t *masterPort)
B32_THUNK(_IOMasterPort) {
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, kIOMasterPortDefault);
    c.ret(kIOReturnSuccess);
}

// CFMutableDictionaryRef IOBSDNameMatching(masterPort, options, const char *name)
B32_THUNK(_IOBSDNameMatching) {
    c.args.u32();
    uint32_t options = c.args.u32();
    GuestAddr name = c.args.ptr();
    CFMutableDictionaryRef matching = name ? IOBSDNameMatching(kIOMasterPortDefault, options, c.mem.cstr(name)) : nullptr;
    c.ret(matching ? bridge(c).toGuest((id)CFBridgingRelease(matching)) : 0);
}
// What a matching dictionary finds, as IOServiceGetMatchingServices and IOServiceGetMatchingService give it to a
// guest: the host's matches first and the discs' after. The host's iterator is drained on the spot.
std::vector<uint32_t> matchingEntries(CFDictionaryRef dictionary, kern_return_t &status) {
    io_iterator_t iterator = 0;
    status = IOServiceGetMatchingServices(kIOMasterPortDefault, dictionary, &iterator);
    std::vector<uint32_t> entries;
    if (status != KERN_SUCCESS) return entries;
    CFStringRef provider = (CFStringRef)CFDictionaryGetValue(dictionary, CFSTR("IOProviderClass"));
    // HID devices are none: they are only good for their IOCFPlugIn device interfaces, which
    // IOCreatePlugInInterfaceForService can't give, and older code calls through those unchecked (Unity 2.x's
    // players enumerate joysticks this way and fault on this Mac's keyboard and trackpad).
    bool hid = provider && CFGetTypeID(provider) == CFStringGetTypeID() &&
               CFStringCompare(provider, CFSTR(kIOHIDDeviceKey), 0) == kCFCompareEqualTo;
    while (io_object_t entry = IOIteratorNext(iterator)) {
        if (hid) IOObjectRelease(entry);
        else entries.push_back(entry);
    }
    IOObjectRelease(iterator);
    // In their place, one keyboard of Bridge32's own, whose device interface answers from the keys GetKeys
    // reports (Nanosaur 2 won't start without a HID keyboard, and reads its controls through it).
    if (hid && matchesKeyboard(dictionary)) entries.push_back(virtualKeyboard());
    if (hid && matchesMouse(dictionary)) entries.push_back(virtualMouse());
    bool optical = provider && (CFStringCompare(provider, CFSTR("IOCDMedia"), 0) == 0 ||
                                CFStringCompare(provider, CFSTR("IODVDMedia"), 0) == 0 ||
                                CFStringCompare(provider, CFSTR("IOBDMedia"), 0) == 0);
    if (optical)
        for (const discs::Volume &volume : discs::mounted()) {
            // A CD's shape: the whole media is the IOCDMedia, and the mounted volume's
            // IOMedia hangs under it, as a partition's does on the real thing.
            uint32_t disc = mintFake("IOCDMedia", volume.whole.substr(5), 0);
            mintFake("IOMedia", volume.device.substr(5), disc);
            entries.push_back(disc);
        }
    return entries;
}

// kern_return_t IOServiceGetMatchingServices(masterPort, matching, io_iterator_t *): the call consumes the
// dictionary, which the bridge still owns a reference to.
B32_THUNK(_IOServiceGetMatchingServices) {
    c.args.u32();
    GuestAddr matching = c.args.ptr(), out = c.args.ptr();
    if (!matching) {
        c.ret(kIOReturnFailure);
        return;
    }
    CFDictionaryRef dictionary = (CFDictionaryRef)bridge(c).toHost(matching);
    CFRetain(dictionary);
    kern_return_t status;
    std::vector<uint32_t> entries = matchingEntries(dictionary, status);
    if (status != KERN_SUCCESS) {
        if (out) c.mem.write<uint32_t>(out, 0);
        c.ret(uint32_t(status));
        return;
    }
    if (out) c.mem.write<uint32_t>(out, mintFakeIterator(std::move(entries)));
    c.ret(kIOReturnSuccess);
}
// io_service_t IOServiceGetMatchingService(masterPort, CFDictionaryRef matching): "The first service matched is
// returned on success. The service must be released by the caller", and one reference to the dictionary is
// consumed (IOKitLib.h). Twin Moons reads IOPlatformExpertDevice's IOPlatformUUID through it.
B32_THUNK(_IOServiceGetMatchingService) {
    c.args.u32();
    GuestAddr matching = c.args.ptr();
    if (!matching) return c.ret(0);
    CFDictionaryRef dictionary = (CFDictionaryRef)bridge(c).toHost(matching);
    CFRetain(dictionary);
    kern_return_t status;
    std::vector<uint32_t> entries = matchingEntries(dictionary, status);
    for (size_t i = 1; i < entries.size(); i++)
        if (!isFakeHandle(entries[i])) IOObjectRelease(entries[i]);
    c.ret(entries.empty() ? 0 : entries.front());
}

// io_object_t IOIteratorNext(io_iterator_t iterator)
B32_THUNK(_IOIteratorNext) {
    uint32_t iterator = c.args.u32();
    uint32_t next = 0;
    bool fake = false;
    {
        std::lock_guard guard(fakeLock);
        if (auto it = fakeIterators.find(iterator); it != fakeIterators.end()) {
            fake = true;
            if (!it->second.empty()) {
                next = it->second.front();
                it->second.erase(it->second.begin());
            }
        }
    }
    c.ret(fake ? next : IOIteratorNext(iterator));
}
// boolean IOIteratorIsValid(io_iterator_t iterator)
B32_THUNK(_IOIteratorIsValid) { uint32_t iterator = c.args.u32(); c.ret(isFakeHandle(iterator) ? 1 : IOIteratorIsValid(iterator)); }
// kern_return_t IOObjectRelease(io_object_t object)
B32_THUNK(_IOObjectRelease) {
    uint32_t object = c.args.u32();
    bool fake = isFakeHandle(object);
    if (fake) {
        std::lock_guard guard(fakeLock);
        fakeIterators.erase(object);
    }
    c.ret(fake ? kIOReturnSuccess : IOObjectRelease(object));
}
// kern_return_t IOObjectRetain(io_object_t object)
B32_THUNK(_IOObjectRetain) { uint32_t object = c.args.u32(); c.ret(isFakeHandle(object) ? kIOReturnSuccess : IOObjectRetain(object)); }
// boolean IOObjectIsEqualTo(io_object_t a, io_object_t b)
B32_THUNK(_IOObjectIsEqualTo) {
    uint32_t a = c.args.u32(), b = c.args.u32();
    c.ret((isFakeHandle(a) || isFakeHandle(b)) ? uint32_t(a == b) : uint32_t(IOObjectIsEqualTo(a, b)));
}
// kern_return_t IOObjectGetClass(io_object_t object, io_name_t className)
B32_THUNK(_IOObjectGetClass) {
    uint32_t object = c.args.u32();
    GuestAddr name = c.args.ptr();
    if (FakeEntry entry = fakeEntry(object); entry.cls) {
        strlcpy(c.mem.ptr<char>(name), entry.cls, sizeof(io_name_t));
        c.ret(kIOReturnSuccess);
        return;
    }
    c.ret(IOObjectGetClass(object, c.mem.ptr<char>(name)));
}
// kern_return_t IORegistryEntryGetParentEntry(io_registry_entry_t entry, const io_name_t plane,
//                                             io_registry_entry_t *parent)
B32_THUNK(_IORegistryEntryGetParentEntry) {
    uint32_t entry = c.args.u32();
    GuestAddr plane = c.args.ptr(), parent = c.args.ptr();
    if (FakeEntry fake = fakeEntry(entry); fake.cls) {
        bool servicePlane = plane && !strcmp(c.mem.cstr(plane), "IOService");
        if (servicePlane && fake.parent) {
            c.mem.write<uint32_t>(parent, fake.parent);
            c.ret(kIOReturnSuccess);
        } else {
            c.ret(kIOReturnNoDevice);
        }
        return;
    }
    io_object_t hostParent = 0;
    kern_return_t status = IORegistryEntryGetParentEntry(entry, plane ? c.mem.cstr(plane) : nullptr, &hostParent);
    if (status == KERN_SUCCESS && parent) c.mem.write<uint32_t>(parent, hostParent);
    c.ret(uint32_t(status));
}
// kern_return_t IORegistryEntryGetChildEntry(io_registry_entry_t entry, const io_name_t plane,
//                                            io_registry_entry_t *child): the first one
B32_THUNK(_IORegistryEntryGetChildEntry) {
    uint32_t entry = c.args.u32();
    GuestAddr plane = c.args.ptr(), child = c.args.ptr();
    if (FakeEntry fake = fakeEntry(entry); fake.cls) {
        uint32_t first = 0;
        if (plane && !strcmp(c.mem.cstr(plane), "IOService")) {
            std::lock_guard guard(fakeLock);
            for (const auto &[handle, under] : fakeRegistry)
                if (under.parent == entry && (!first || handle < first)) first = handle;
        }
        if (first && child) c.mem.write<uint32_t>(child, first);
        c.ret(first ? kIOReturnSuccess : kIOReturnNoDevice);
        return;
    }
    io_registry_entry_t hostChild = 0;
    kern_return_t status = IORegistryEntryGetChildEntry(entry, plane ? c.mem.cstr(plane) : nullptr, &hostChild);
    if (status == KERN_SUCCESS && child) c.mem.write<uint32_t>(child, hostChild);
    c.ret(uint32_t(status));
}
// kern_return_t IORegistryEntryGetName(io_registry_entry_t entry, io_name_t name): a disc's entries are
// named for their class.
B32_THUNK(_IORegistryEntryGetName) {
    uint32_t entry = c.args.u32();
    GuestAddr name = c.args.ptr();
    if (FakeEntry fake = fakeEntry(entry); fake.cls) {
        strlcpy(c.mem.ptr<char>(name), fake.cls, sizeof(io_name_t));
        c.ret(kIOReturnSuccess);
        return;
    }
    c.ret(IORegistryEntryGetName(entry, c.mem.ptr<char>(name)));
}
// kern_return_t IORegistryEntryGetPath(io_registry_entry_t entry, const io_name_t plane, io_string_t path):
// a disc's entries have no place in the host's registry to give a path to.
B32_THUNK(_IORegistryEntryGetPath) {
    uint32_t entry = c.args.u32();
    GuestAddr plane = c.args.ptr(), path = c.args.ptr();
    if (isFakeHandle(entry)) {
        c.ret(kIOReturnNoDevice);
        return;
    }
    c.ret(IORegistryEntryGetPath(entry, plane ? c.mem.cstr(plane) : nullptr, c.mem.ptr<char>(path)));
}
// boolean_t IOObjectConformsTo(io_object_t object, const io_name_t className): a disc's IOCDMedia is
// an IOMedia too.
B32_THUNK(_IOObjectConformsTo) {
    uint32_t object = c.args.u32();
    const char *name = c.mem.cstr(c.args.ptr());
    if (FakeEntry fake = fakeEntry(object); fake.cls) {
        c.ret(!strcmp(fake.cls, name) || (!strcmp(name, "IOMedia") && strstr(fake.cls, "Media")) ? 1 : 0);
        return;
    }
    c.ret(IOObjectConformsTo(object, name));
}
// kern_return_t IORegistryEntryCreateIterator(io_registry_entry_t entry, const io_name_t plane,
//                                             IOOptionBits options, io_iterator_t *iter)
B32_THUNK(_IORegistryEntryCreateIterator) {
    uint32_t entry = c.args.u32();
    GuestAddr plane = c.args.ptr();
    uint32_t options = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (FakeEntry fake = fakeEntry(entry); fake.cls) {
        std::vector<uint32_t> walk;
        if (plane && !strcmp(c.mem.cstr(plane), "IOService")) {
            if (options & kIORegistryIterateParents) {  // up: the chain this entry hangs from
                for (uint32_t up = fake.parent; up; up = fakeEntry(up).parent) walk.push_back(up);
            } else {                                    // down: the entries hanging from this one
                std::lock_guard guard(fakeLock);
                for (const auto &[handle, child] : fakeRegistry)
                    if (child.parent == entry) walk.push_back(handle);
            }
        }
        if (out) c.mem.write<uint32_t>(out, mintFakeIterator(std::move(walk)));
        c.ret(kIOReturnSuccess);
        return;
    }
    io_iterator_t hostIterator = 0;
    kern_return_t status = IORegistryEntryCreateIterator(entry, plane ? c.mem.cstr(plane) : nullptr, options, &hostIterator);
    if (status == KERN_SUCCESS && out) c.mem.write<uint32_t>(out, hostIterator);
    c.ret(uint32_t(status));
}
// CFTypeRef IORegistryEntryCreateCFProperty(io_registry_entry_t entry, CFStringRef name,
//                                            CFAllocatorRef allocator, IOOptionBits options)
B32_THUNK(_IORegistryEntryCreateCFProperty) {
    uint32_t entry = c.args.u32();
    NSString *key = (NSString *)bridge(c).toHost(c.args.u32());
    CFAllocatorRef allocator = (CFAllocatorRef)bridge(c).toHost(c.args.u32());
    uint32_t options = c.args.u32();
    if (FakeEntry fake = fakeEntry(entry); fake.cls) {
        id value = nil;
        if (!strcmp(fake.cls, "IOHIDDevice") || !strcmp(fake.cls, "IOUSBDevice") || !strcmp(fake.cls, "IOUSBInterface")) {
            if (!strcmp(fake.cls, "IOHIDDevice"))
                value = [(entry == virtualMouse() ? mouseProperties() : keyboardProperties())[key] retain];
            else if (!strcmp(fake.cls, "IOUSBDevice")) value = [usbDeviceProperties()[key] retain];
            c.ret(value ? bridge(c).toGuest(value) : 0);
            return;
        }
        if (!strcmp(fake.cls, "IOFramebuffer")) {
            if ([key isEqualToString:@"IOFBMemorySize"]) value = [[NSNumber alloc] initWithUnsignedInt:framebufferMemory()];
            c.ret(value ? bridge(c).toGuest(value) : 0);
            return;
        }
        if ([key isEqualToString:@"BSD Name"]) value = [[NSString alloc] initWithUTF8String:fake.bsd.c_str()];
        else if ([key isEqualToString:@"Ejectable"] || [key isEqualToString:@"Removable"])
            value = [[NSNumber alloc] initWithBool:YES];
        else if ([key isEqualToString:@"Whole"]) value = [[NSNumber alloc] initWithBool:fake.parent == 0];
        else if ([key isEqualToString:@"Writable"]) value = [[NSNumber alloc] initWithBool:NO];
        c.ret(value ? bridge(c).toGuest(value) : 0);
        return;
    }
    CFTypeRef value = IORegistryEntryCreateCFProperty(entry, (__bridge CFStringRef)key, allocator ?: kCFAllocatorDefault, options);
    // +1, as the fake entries' values above: a Create call's result is the guest's to release (Unity 4 releases
    // the serial number it reads, which an autoreleased copy then over-released).
    c.ret(value ? bridge(c).toGuest((id)value) : 0);
}
// CFDictionaryRef IODisplayCreateInfoDictionary(io_service_t framebuffer, IOOptionBits options): only the
// product name, {"DisplayProductName": {"en_US": the main screen's name}}, at +1; SDL2 reads it for the display's
// name and releases it unchecked (Super Time Force Ultra).
B32_THUNK(_IODisplayCreateInfoDictionary) {
    NSString *name = NSScreen.mainScreen.localizedName ?: @"Display";
    c.ret(bridge(c).toGuest([[NSDictionary alloc] initWithObjectsAndKeys:@{@"en_US" : name}, @"DisplayProductName", nil]));
}
B32_NOTHING(_IOPSCopyPowerSourcesInfo)
B32_NOTHING(_IOPSCopyPowerSourcesList)
B32_NOTHING(_IOPSGetPowerSourceDescription)
B32_NOTHING(_IOPMAssertionCreateWithDescription)
// IOReturn IOPMAssertionCreateWithName(CFStringRef type, IOPMAssertionLevel, CFStringRef name, IOPMAssertionID *out):
// a program keeping the display awake (Spec Ops: The Line). Not asserted: the success and an ID to release.
B32_THUNK(_IOPMAssertionCreateWithName) {
    c.args.ptr();
    c.args.u32();
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 1);
    c.ret(0);
}
// IOReturn IOPMAssertionCreate(CFStringRef type, IOPMAssertionLevel, IOPMAssertionID *): 10.5's form (RoadMovie).
B32_THUNK(_IOPMAssertionCreate) {
    c.args.ptr(), c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 1);
    c.ret(0);
}
B32_NOTHING(_IOPMAssertionRelease)

// An IOHIDManager that opens and never reports a device.
// --- notifications and plug-in interfaces --------------------------------------------------------
// A port is the host's own, whose run loop source the guest schedules. Matching notifications are armed
// the way a guest expects (an iterator it drains of what's already there), but find nothing and never
// fire: a device the guest found would need its plug-in interface, a COM object of host function pointers,
// which a guest can't call, so IOCreatePlugInInterfaceForService says it's unsupported.

// IONotificationPortRef IONotificationPortCreate(mach_port_t masterPort)
B32_THUNK(_IONotificationPortCreate) {
    IONotificationPortRef port = IONotificationPortCreate(kIOMasterPortDefault);
    if (!port) return c.ret(0);
    uint32_t handle = mintFakeIterator({});  // a handle no one else hands out
    std::lock_guard guard(portsLock);
    ports[handle] = port;
    c.ret(handle);
}
// io_connect_t IORegisterForSystemPower(refcon, IONotificationPortRef *, callback, io_object_t *notifier):
// the guest gets a real notification port, which SDL 1.2 adds to its run loop even when registration
// fails, and a connection that never delivers a sleep or wake message.
B32_THUNK(_IORegisterForSystemPower) {
    c.args.ptr();
    GuestAddr portOut = c.args.ptr();
    c.args.ptr();
    GuestAddr notifier = c.args.ptr();
    IONotificationPortRef port = IONotificationPortCreate(kIOMasterPortDefault);
    uint32_t handle = 0;
    if (port) {
        handle = mintFakeIterator({});
        std::lock_guard guard(portsLock);
        ports[handle] = port;
    }
    if (portOut) c.mem.write<uint32_t>(portOut, handle);
    if (notifier) c.mem.write<uint32_t>(notifier, mintFakeIterator({}));
    c.ret(port ? mintFakeIterator({}) : 0);
}
B32_THUNK(_IOAllowPowerChange) { c.ret(0); }
// CFRunLoopSourceRef IONotificationPortGetRunLoopSource(IONotificationPortRef)
B32_THUNK(_IONotificationPortGetRunLoopSource) {
    IONotificationPortRef port = hostPort(c.args.u32());
    CFRunLoopSourceRef source = port ? IONotificationPortGetRunLoopSource(port) : nullptr;
    c.ret(source ? bridge(c).toGuest((__bridge id)source) : 0);
}
B32_THUNK(_IONotificationPortDestroy) {
    uint32_t handle = c.args.u32();
    if (IONotificationPortRef port = hostPort(handle)) {
        IONotificationPortDestroy(port);
        std::lock_guard guard(portsLock);
        ports.erase(handle);
    }
}
// kern_return_t IOServiceAddMatchingNotification(IONotificationPortRef, const io_name_t type,
//     CFDictionaryRef matching, IOServiceMatchingCallback, void *refCon, io_iterator_t *notification):
// consumes the dictionary, as IOServiceGetMatchingServices does. A program drains the iterator on the spot to
// arm the notification, and a first-match or publish notification gives it the services present then: here
// Bridge32's own (its HID keyboard and mouse, the discs), never the host's, which a guest could not open. Table
// Tennis Pro Lite finds its keyboard and mouse this way and stopped with "No device list" on an empty iterator.
// The callback is never called, since nothing is added or removed later.
B32_THUNK(_IOServiceAddMatchingNotification) {
    c.args.u32();
    GuestAddr type = c.args.ptr(), matching = c.args.ptr();
    c.args.ptr();
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    std::vector<uint32_t> entries;
    std::string kind = type ? c.mem.cstr(type) : "";
    if (matching && kind != kIOTerminatedNotification) {
        CFDictionaryRef dictionary = (CFDictionaryRef)bridge(c).toHost(matching);
        CFRetain(dictionary);
        kern_return_t status;
        for (uint32_t entry : matchingEntries(dictionary, status)) {
            if (isFakeHandle(entry)) entries.push_back(entry);
            else IOObjectRelease(entry);
        }
    }
    if (out) c.mem.write<uint32_t>(out, mintFakeIterator(std::move(entries)));
    c.ret(kIOReturnSuccess);
}
// kern_return_t IOServiceAddInterestNotification(IONotificationPortRef, io_service_t, const io_name_t,
//     IOServiceInterestCallback, void *refCon, io_object_t *notification)
B32_THUNK(_IOServiceAddInterestNotification) {
    for (int i = 0; i < 5; i++) c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, mintFakeIterator({}));
    c.ret(kIOReturnSuccess);
}
// kern_return_t IOCreatePlugInInterfaceForService(io_service_t, CFUUIDRef pluginType, CFUUIDRef interfaceType,
//     IOCFPlugInInterface ***theInterface, SInt32 *theScore)
B32_THUNK(_IOCreatePlugInInterfaceForService) {
    uint32_t service = c.args.u32();
    c.args.u32(), c.args.u32();
    GuestAddr out = c.args.ptr(), score = c.args.ptr();
    if (service && (service == virtualKeyboard() || service == virtualMouse())) {
        if (service == virtualMouse()) startHidMouse();  // the same interface serves both, by the elements' cookies
        if (out) c.mem.write<uint32_t>(out, keyboardPlugIn(c));
        if (score) c.mem.write<int32_t>(score, 0);
        c.ret(kIOReturnSuccess);
        return;
    }
    if (out) c.mem.write<uint32_t>(out, 0);
    if (score) c.mem.write<int32_t>(score, 0);
    c.ret(uint32_t(kIOReturnUnsupported));
}
B32_THUNK(_IODestroyPlugInInterface) { c.ret(kIOReturnSuccess); }

namespace {
id hidManager() {
    static id manager = [[NSObject alloc] init];
    return manager;
}
}  // namespace
B32_THUNK(_IOHIDManagerCreate) { c.ret(bridge(c).toGuest(hidManager())); }
// CFTypeID IOHIDManagerGetTypeID(void): the type IOHIDManagerCreate's object has, so a CFGetTypeID test of it
// passes (Pax Britannica).
B32_THUNK(_IOHIDManagerGetTypeID) { c.ret(uint32_t(CFGetTypeID((__bridge CFTypeRef)hidManager()))); }
// CFSetRef IOHIDManagerCopyDevices(IOHIDManagerRef): no devices, an empty set at +1 (Unity 4 and 5 players count
// it; NULL stopped Expendabros, PAC-MAN 256 and shadowbug).
B32_THUNK(_IOHIDManagerCopyDevices) {
    c.args.ptr();
    c.ret(bridge(c).toGuest([[NSSet alloc] init]));
}
B32_NOTHING(_IOHIDManagerClose)
B32_NOTHING(_IOHIDManagerOpen)
B32_NOTHING(_IOHIDManagerRegisterDeviceMatchingCallback)
// No device is ever matched, so none is removed either (Adobe AIR 3.2's game input).
B32_NOTHING(_IOHIDManagerRegisterDeviceRemovalCallback)
B32_NOTHING(_IOHIDManagerScheduleWithRunLoop)
B32_NOTHING(_IOHIDManagerSetDeviceMatchingMultiple)
B32_NOTHING(_IOHIDManagerUnscheduleFromRunLoop)
B32_NOTHING(_IOHIDDeviceCopyMatchingElements)
B32_NOTHING(_IOHIDDeviceGetProperty)
B32_NOTHING(_IOHIDDeviceGetService)
B32_IOKIT_ERROR(_IOHIDDeviceGetValue)
B32_NOTHING(_IOHIDDeviceRegisterRemovalCallback)
B32_NOTHING(_IOHIDDeviceScheduleWithRunLoop)
B32_NOTHING(_IOHIDDeviceUnscheduleFromRunLoop)
B32_NOTHING(_IOHIDElementGetChildren)
B32_NOTHING(_IOHIDElementGetCookie)
B32_NOTHING(_IOHIDElementGetDevice)
B32_NOTHING(_IOHIDElementGetParent)
B32_NOTHING(_IOHIDElementGetLogicalMax)
B32_NOTHING(_IOHIDElementGetLogicalMin)
B32_NOTHING(_IOHIDElementGetType)
B32_NOTHING(_IOHIDElementGetTypeID)
B32_NOTHING(_IOHIDElementGetUsage)
B32_NOTHING(_IOHIDElementGetUsagePage)
B32_NOTHING(_IOHIDValueGetIntegerValue)

// Force feedback: no device has it.
constexpr uint32_t kFFErrNoInterface = 0x80004002;
#define B32_FF(symbol) B32_THUNK(symbol) { c.ret(kFFErrNoInterface); }
B32_FF(_FFIsForceFeedback)
B32_FF(_FFCreateDevice)
B32_FF(_FFDeviceCreateEffect)
B32_FF(_FFDeviceGetForceFeedbackCapabilities)
B32_FF(_FFDeviceGetForceFeedbackProperty)
B32_FF(_FFDeviceReleaseEffect)
B32_FF(_FFDeviceSendForceFeedbackCommand)
B32_FF(_FFDeviceSetForceFeedbackProperty)
B32_FF(_FFEffectGetEffectStatus)
B32_FF(_FFEffectSetParameters)
B32_FF(_FFEffectStart)
B32_FF(_FFEffectStop)
B32_FF(_FFReleaseDevice)

// The old Component Manager's audio calls are AudioUnits for both guests (core/audio/audiounit.mm).

// --- HAL converters: not reached by playback through AudioUnit (AudioObject properties are in hal.mm) ---

B32_THUNK(_AudioObjectAddPropertyListener) { c.ret(0); }
B32_THUNK(_AudioObjectRemovePropertyListener) { c.ret(0); }
// The converters, for both guests, are core/audio/audioqueue.mm's. Stubs here answering 'what' had been registered
// first and hid them from i386 guests (Broken Sword 2 Remastered's bundled OpenAL made no converter and played nothing).

// --- image loading (SDL_image): a sequential provider's callbacks are guest code -------

// CGDataProviderRef CGDataProviderCreateSequential(void *info, const CGDataProviderSequentialCallbacks *)
// with { version, getBytes, skipForward, rewind, releaseInfo }: read it all now, from the start (rewind first: SDL_image
// makes a provider over the same stream for its type check and then for the image, and the second read nothing from
// where the first left it, so Mystical Island's textures came out empty).
B32_THUNK(_CGDataProviderCreateSequential) {
    GuestAddr info = c.args.ptr(), callbacks = c.args.ptr();
    GuestAddr getBytes = c.mem.read<uint32_t>(callbacks + 4);
    GuestAddr rewind = c.mem.read<uint32_t>(callbacks + 12);
    GuestAddr release = c.mem.read<uint32_t>(callbacks + 16);
    if (rewind) c.cpu.call(rewind, {info});
    NSMutableData *all = [NSMutableData data];
    constexpr uint32_t kChunk = 64 * 1024;
    GuestAddr buffer = c.heap.alloc(kChunk);
    for (;;) {
        uint32_t got = uint32_t(c.cpu.call(getBytes, {info, buffer, kChunk}));
        if (!got || got > kChunk) break;
        [all appendBytes:c.mem.ptr<void>(buffer) length:got];
    }
    c.heap.free(buffer);
    if (release) c.cpu.call(release, {info});
    c.ret(bridge(c).toGuest((__bridge id)CGDataProviderCreateWithCFData((CFDataRef)all)));
}
B32_THUNK(_CGImageSourceCreateWithURL) {
    NSURL *url = bridge(c).toHost(c.args.ptr());
    NSDictionary *options = bridge(c).toHost(c.args.ptr());
    c.ret(bridge(c).toGuest((__bridge id)CGImageSourceCreateWithURL((CFURLRef)url, (CFDictionaryRef)b32::objc::asObjects(bridge(c), options))));
}
B32_THUNK(_CGImageSourceGetType) {
    CGImageSourceRef source = (CGImageSourceRef)bridge(c).toHost(c.args.ptr());
    c.ret(bridge(c).toGuest((id)CGImageSourceGetType(source)));
}
B32_THUNK(_CGColorSpaceGetColorTableCount) {
    c.ret(uint32_t(CGColorSpaceGetColorTableCount((CGColorSpaceRef)bridge(c).toHost(c.args.ptr()))));
}
B32_THUNK(_CGColorSpaceGetColorTable) {
    CGColorSpaceRef space = (CGColorSpaceRef)bridge(c).toHost(c.args.ptr());
    CGColorSpaceGetColorTable(space, c.mem.ptr<uint8_t>(c.args.ptr()));
}
B32_THUNK(_UTTypeConformsTo) {
    NSString *a = bridge(c).toHost(c.args.ptr());
    NSString *b = bridge(c).toHost(c.args.ptr());
    c.ret(UTTypeConformsTo((CFStringRef)a, (CFStringRef)b));
}
// CFDictionaryRef _CFCopySystemVersionDictionary(void): SystemVersion.plist as the guest sees it, the
// same Mac OS X 10.6.8 that Gestalt reports.
B32_THUNK(__CFCopySystemVersionDictionary) {
    NSDictionary *version = @{
        @"ProductName" : @"Mac OS X",
        @"ProductVersion" : @"10.6.8",
        @"ProductUserVisibleVersion" : @"10.6.8",
        @"ProductBuildVersion" : @"10K549",
        @"ProductCopyright" : @"1983-2011 Apple Inc.",
    };
    c.ret(c.rt.bridge().toGuest([version retain]));  // a copy the caller releases
}

// OSErr Gestalt(OSType selector, SInt32 *response): the guest sees Mac OS X 10.6.8,
// the last system that ran both its PowerPC-era and Intel-era APIs.
// Selectors a program set itself (SetGestaltValue, NewGestaltValue, ReplaceGestaltValue: REALbasic's runtime sets
// one of its own), answered before the system's.
namespace {
std::mutex programGestaltLock;
std::unordered_map<uint32_t, int32_t> programGestalt;
void setProgramGestalt(Call &c) {
    uint32_t selector = c.args.u32();
    int32_t value = c.args.i32();
    std::lock_guard guard(programGestaltLock);
    programGestalt[selector] = value;
    c.ret(0);
}
}  // namespace
B32_THUNK(_SetGestaltValue) { setProgramGestalt(c); }
B32_THUNK(_NewGestaltValue) { setProgramGestalt(c); }
B32_THUNK(_ReplaceGestaltValue) { setProgramGestalt(c); }
B32_THUNK(_Gestalt) {
    uint32_t selector = c.args.u32();
    GuestAddr out = c.args.ptr();
    {
        std::lock_guard guard(programGestaltLock);
        if (auto it = programGestalt.find(selector); it != programGestalt.end()) {
            if (out) c.mem.write<int32_t>(out, it->second);
            return c.ret(0);
        }
    }
    int32_t value = -1;
    switch (selector) {
    case 'sysv': value = 0x1068; break;
    case 'sys1': value = 10; break;
    case 'sys2': value = 6; break;
    case 'sys3': value = 8; break;
    case 'qtim': value = 0x07658000; break;  // QuickTime 7.6.5; its calls are thunks that fail softly
    case 'cbon': value = 0x0160; break;  // CarbonLib 1.6, as Mac OS X answered a CFM program (Bubble Trouble wants 1.0.4)
    case 'evnt': value = 0x17; break;        // Apple events present (bit 0), the launch's Open Application among them (carbon_ui.mm),
                                             // scripting (1), the object support library (2) and URLs (4): JES Deinterlacer needs 1 and 2
    case 'qtrs': value = 1; break;           // QuickTime's features: its PowerPC library is present (bit 0)
    case 'cpnt': value = 0x00030000; break;  // the Component Manager, as QuickTime 3 brought it (Cythera asks
                                             // before it opens QuickTime Music's tune player)
    case 'cpu ': value = 0x108; break;       // a G3 (gestaltCPU750): no AltiVec, which a program told G4 may use
    // gestaltNativeCPUtype and gestaltNativeCPUfamily (Gestalt.h): the selectors are 'cput' and 'cpuf' ('cpu ', above,
    // is in no header; found 5 Dec 2026 checking Bridge32's codes against the 10.4u headers). A PowerPC guest is told
    // the same G3; an i386 guest gestaltCPUX86 ('ixxx'), the header's x86 of no particular kind.
    case 'cput':
    case 'cpuf':
#if defined(B32_GUEST_BIG_ENDIAN)
        value = 0x108;
#else
        value = 'ixxx';
#endif
        break;
    // gestaltPowerPCProcessorFeatures (Gestalt.h): the G3's, as 'cpu ' says, fres/frsqrte/fsel (bit 0) and stfiwx (1);
    // the CPU emulated (Unicorn's 7447A) has both. No fsqrt, AltiVec or 64-bit. Sveerz's Director projector says
    // "This application cannot run" without an answer.
    case 'ppcf': value = 0x3; break;
    case 'cfrg': value = 1; break;       // the Code Fragment Manager is present
    // The Folder Manager (gestaltFindFolderAttr, Gestalt.h): present (bit 0), FolderDesc calls (1), aliases followed
    // (2), the extended calls (3), domains (4) and the FSRef calls (5). Mike's Marbles finds its preferences folder
    // only when bit 0 is set, and its shareware check quits the game without the file.
    case 'fold': value = 0x3F; break;
    // The file system's attributes (Gestalt.h's gestaltFSAttr bits: FSSpec calls, HFS Plus APIs, POSIX paths for
    // conversion, ...): the host's own answer. Xerces-C's Mac file code chooses its calls by them, and with no answer
    // couldn't open Enigma's schema files.
    case 'fs  ': {
        SInt32 host = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        value = Gestalt(gestaltFSAttr, &host) == noErr ? int32_t(host) : -1;
#pragma clang diagnostic pop
        break;
    }
    // The Display Manager (Gestalt.h: 'dplv' its version, 'dply' its attributes, bit 0 present): StarCraft (Carbon)
    // asks for 'dply' at start and otherwise says "requires Display Manager 2.0 or greater". The version is given as
    // 2.0, at least what it wants whether it reads it as 0x200 or 0x20000.
    // The Appearance Manager (Gestalt.h): 'appr' bit 0 present, not in compatibility mode; 'apvr' its version in BCD,
    // 1.1 (Iconographer asks for both, and quit without them).
    // The Menu Manager's attributes, all seven of Gestalt.h's as on Mac OS X 10.3 and later. Programs look at bit 1 (menus
    // have the Aqua layout) to know Mac OS X from Mac OS 9 (Audio Overload).
    case 'menu': value = 0x7F; break;
    case 'pclk': value = 2000000000; break;  // the processor's speed in hertz and in megahertz, a 2 GHz one's
    case 'mclk': value = 2000; break;
#if defined(B32_GUEST_BIG_ENDIAN)
    case 'sysa': value = 2; break;       // gestaltPowerPC
#else
    case 'sysa': value = 10; break;      // gestaltIntel
#endif
    case 'alis': value = 0xC1; break;    // the Alias Manager, with its HFS+ calls, by path first
    case 'cntl': value = 1; break;       // gestaltControlMgrPresent
    case 'cmnu': value = 0xE; break;     // contextual menus: the calls, their attributes and modifier keys, and Unicode (Menus.h)
    case 'tsmv': value = 0x0230; break;  // Text Services Manager 2.3, as Mac OS X 10.4 has
    case 'drag': value = 0xF; break;  // gestaltDragMgrPresent, floating windows, the PowerPC library and SetDragImage (drag.mm)
    case 'appr': value = 1 << 0; break;
    case 'apvr': value = 0x0110; break;
    case 'dplv': value = 0x00020000; break;
    case 'dply': value = 1 << 0; break;
    case 'thds': value = 7; break;       // the Thread Manager is present (0), with specific-match support (1), and
                                         // its PowerPC library, ThreadsLib (2), which a CFM program asks for
    case 'qd  ': value = 0x0230; break;  // 32-bit Color QuickDraw (CrossCards wants colour)
    case 'qdrw': value = 0xF; break;     // QuickDraw's features: colour, deep GWorlds, direct PixMaps, greyish text
    // The Sound Manager's attributes: 16-bit sound, double buffering, several channels, 16-bit audio support, the
    // sound input manager (JumpStart 6th Grade checks for "Sound Manager 3.0").
    case 'snd ': value = 1 << 3 | 1 << 7 | 1 << 10 | 1 << 11 | 1 << 12; break;
    case 'ram ':   // physical RAM, bytes, as capped at 2 GB in the era
    case 'lram':   // logical RAM, bytes
    case 'ramm': {  // physical RAM, megabytes: a game with too little refuses to start
        const uint64_t bytes = reportedMemory();
        if (selector == 'ramm') value = int32_t(bytes >> 20);
        else value = int32_t(std::min<uint64_t>(bytes, 0x7FFFFFFF));
        break;
    }
    default: {
        static std::mutex lock;
        static std::set<uint32_t> told;
        std::lock_guard guard(lock);
        if (told.insert(selector).second)
            log("Gestalt('%c%c%c%c'): not answered", char(selector >> 24), char(selector >> 16), char(selector >> 8), char(selector));
        break;
    }
    }
    if (out) c.mem.write<int32_t>(out, value < 0 ? 0 : value);
    c.ret(value < 0 ? uint32_t(-5551) : 0);  // gestaltUndefSelectorErr
}

// AbsoluteTime is an 8-byte struct, returned as structs are (EAX:EDX on i386, through a hidden pointer on PowerPC);
// as ticks of mach_absolute_time, which is what callers treat it as.
B32_THUNK(_UpTime) {
    StructResult out(c, 8);
    c.mem.write<uint64_t>(out, b32::guestNow());
}
// void GetTimeBaseInfo(UInt32 *minDelta, UInt32 *numerator, UInt32 *denominator, UInt32 *processorSpeed,
// UInt32 *busSpeed): UpTime's units, mach_absolute_time's, as numerator / denominator nanoseconds.
B32_THUNK(_GetTimeBaseInfo) {
    mach_timebase_info_data_t base = b32::guestTimebase();
    const uint32_t values[5] = {1, base.numer, base.denom, 1000000000u, 100000000u};
    for (uint32_t value : values)
        if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, value);
}
// Duration: milliseconds if positive.
B32_THUNK(_AbsoluteToDuration) {
    mach_timebase_info_data_t base = b32::guestTimebase();
    uint64_t ticks = c.args.u64();
    c.ret(uint32_t(ticks * base.numer / base.denom / 1000000));
}
// Duration AbsoluteDeltaToDuration(AbsoluteTime left, AbsoluteTime right): left less right, as AbsoluteToDuration
// gives it (milliseconds); 0 when right is the later (Amju Pet Zoo).
B32_THUNK(_AbsoluteDeltaToDuration) {
    mach_timebase_info_data_t base = b32::guestTimebase();
    uint64_t left = c.args.u64(), right = c.args.u64();
    uint64_t ms = left > right ? (left - right) * base.numer / base.denom / 1000000 : 0;
    c.ret(uint32_t(std::min<uint64_t>(ms, 0x7fffffff)));
}
B32_THUNK(_CFBundleGetValueForInfoDictionaryKey) {
    CFBundleRef bundle = (CFBundleRef)bridge(c).toHost(c.args.ptr());
    NSString *key = bridge(c).toHost(c.args.ptr());
    c.ret(bridge(c).toGuest((id)CFBundleGetValueForInfoDictionaryKey(bundle, (CFStringRef)key)));
}

B32_DATA(_NSAppKitVersionNumber, 8) { rt.mem().write<double>(addr, 1671.0); }  // 10.14's
B32_DATA(_NSZeroPoint, 8) {}
B32_DATA(_NSZeroSize, 8) {}
B32_DATA(_NSZeroRect, 16) {}
B32_DATA(_kCFTypeArrayCallBacks, 20) {}
B32_DATA(_kCFTypeSetCallBacks, 24) {}
// Boolean IOBluetoothLocalDeviceAvailable(void): no Bluetooth for a guest (a game's Wii remote support stays off)
B32_THUNK(_IOBluetoothLocalDeviceAvailable) { c.ret(0); }

// QTKit's video capture (gone from the host with QTKit): a game that looks for a camera finds none, so
// +[QTCaptureDevice defaultInputDeviceWithMediaType:] is nil and the other classes are never made.
@interface B32Compat_QTCaptureDevice : NSObject
@end
@implementation B32Compat_QTCaptureDevice
+ (id)defaultInputDeviceWithMediaType:(NSString *)type { return nil; }
+ (NSArray *)inputDevicesWithMediaType:(NSString *)type { return @[]; }
+ (NSArray *)inputDevices { return @[]; }
+ (id)deviceWithUniqueID:(NSString *)identifier { return nil; }
@end
@interface B32Compat_QTCaptureDeviceInput : NSObject
@end
@implementation B32Compat_QTCaptureDeviceInput
@end
@interface B32Compat_QTCaptureSession : NSObject
@end
@implementation B32Compat_QTCaptureSession
@end
@interface B32Compat_QTCaptureVideoPreviewOutput : NSObject
@end
@implementation B32Compat_QTCaptureVideoPreviewOutput
@end
B32_DATA(_QTMediaTypeVideo, 4) { rt.mem().write<uint32_t>(addr, rt.bridge().toGuest(@"vide")); }
B32_DATA(_QTMediaTypeSound, 4) { rt.mem().write<uint32_t>(addr, rt.bridge().toGuest(@"soun")); }
// The others that AVFoundation has too, with its values, by which a movie's tracks are found.
B32_DATA(_QTMediaTypeText, 4) { rt.mem().write<uint32_t>(addr, rt.bridge().toGuest(@"text")); }
B32_DATA(_QTMediaTypeTimeCode, 4) { rt.mem().write<uint32_t>(addr, rt.bridge().toGuest(@"tmcd")); }
B32_DATA(_QTMediaTypeSubtitle, 4) { rt.mem().write<uint32_t>(addr, rt.bridge().toGuest(@"sbtl")); }
B32_DATA(_QTMediaTypeClosedCaption, 4) { rt.mem().write<uint32_t>(addr, rt.bridge().toGuest(@"clcp")); }
B32_DATA(_QTMediaTypeMuxed, 4) { rt.mem().write<uint32_t>(addr, rt.bridge().toGuest(@"muxx")); }

// --- Speech Recognition Manager -------------------------------------------------------------------------------------
// There is no recognition system here: SROpenRecognitionSystem fails with kSRNotAvailable (-5100,
// SpeechRecognition.h), and every other call does too, with 0 for any object it would make, for a program that goes
// on building its language model regardless (Chess does).
namespace {
constexpr uint32_t kNoRecognition = uint32_t(-5100);  // kSRNotAvailable
// The calls that make an object write it through their second argument.
void srMade(Call &c) {
    c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(kNoRecognition);
}
}  // namespace
B32_THUNK(_SROpenRecognitionSystem) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(kNoRecognition);
}
B32_THUNK(_SRNewRecognizer) { srMade(c); }
B32_THUNK(_SRNewLanguageModel) { srMade(c); }
B32_THUNK(_SRNewPath) { srMade(c); }
B32_THUNK(_SRNewPhrase) { srMade(c); }
B32_THUNK(_SRNewWord) { srMade(c); }
B32_THUNK(_SRCloseRecognitionSystem) { c.ret(kNoRecognition); }
B32_THUNK(_SRAddLanguageObject) { c.ret(kNoRecognition); }
B32_THUNK(_SRSetProperty) { c.ret(kNoRecognition); }
B32_THUNK(_SRGetProperty) { c.ret(kNoRecognition); }
B32_THUNK(_SRReleaseObject) { c.ret(kNoRecognition); }
B32_THUNK(_SRStartListening) { c.ret(kNoRecognition); }
B32_THUNK(_SRStopListening) { c.ret(kNoRecognition); }
B32_THUNK(_SRSetLanguageModel) { c.ret(kNoRecognition); }
B32_THUNK(_SREmptyLanguageObject) { c.ret(kNoRecognition); }

// --- DiskArbitration: a session with no disks -----------------------------------------------------------------
// Cider's ntdll watches disks appear and go (DARegisterDiskAppearedCallback and the like) to give Windows drive
// letters to discs. Here the session is real but never scheduled, so no callback runs and no disk appears; the
// program reaches its folders through its drive mappings. The description keys are the host's, from the
// framework loaded on first use.
namespace {
void *diskArbitration() {
    static void *handle = dlopen("/System/Library/Frameworks/DiskArbitration.framework/DiskArbitration", RTLD_LAZY);
    return handle;
}
}  // namespace
// DASessionRef DASessionCreate(CFAllocatorRef)
B32_THUNK(_DASessionCreate) {
    using Create = CFTypeRef (*)(CFAllocatorRef);
    auto create = diskArbitration() ? reinterpret_cast<Create>(dlsym(diskArbitration(), "DASessionCreate")) : nullptr;
    CFTypeRef session = create ? create(kCFAllocatorDefault) : nullptr;
    c.ret(session ? c.rt.bridge().toGuest((__bridge_transfer id)session) : 0);
}
B32_THUNK(_DARegisterDiskAppearedCallback) { c.ret(0); }
B32_THUNK(_DARegisterDiskDisappearedCallback) { c.ret(0); }
B32_THUNK(_DARegisterDiskDescriptionChangedCallback) { c.ret(0); }
B32_THUNK(_DASessionScheduleWithRunLoop) { c.ret(0); }
B32_THUNK(_DASessionUnscheduleFromRunLoop) { c.ret(0); }
// DADiskRef DADiskCreateFromBSDName(CFAllocatorRef, DASessionRef, const char *): no disk is known.
B32_THUNK(_DADiskCreateFromBSDName) { c.ret(0); }
B32_THUNK(_DADiskCopyDescription) { c.ret(0); }
B32_THUNK(_DADiskGetBSDName) { c.ret(0); }
// void DADiskUnmount(DADiskRef, DADiskUnmountOptions, DADiskUnmountCallback, void *context): nothing is unmounted.
B32_THUNK(_DADiskUnmount) { c.ret(0); }
#define B32_DA_CONSTANT(name) \
    B32_DATA(_##name, 4) {    \
        diskArbitration();    \
        objcConstant(rt, addr, #name); \
    }
B32_DA_CONSTANT(kDADiskDescriptionMatchVolumeMountable)
B32_DA_CONSTANT(kDADiskDescriptionVolumePathKey)
B32_DA_CONSTANT(kDADiskDescriptionWatchVolumePath)

// -[NSHost name] of the current host: the Mac's host name. NSHost looks for a name of each of the Mac's addresses in
// turn, and each search without an answer lasts some seconds. Durak stood at its first picture for 40 s.
// +currentHost gives a new object each time, so each one is marked.
namespace {
char currentHostKey;
bool isHostClass(id receiver) { return object_isClass(receiver) && receiver == [NSHost class]; }
bool isCurrentHost(id receiver) {
    return !object_isClass(receiver) && [receiver isKindOfClass:[NSHost class]] && objc_getAssociatedObject(receiver, &currentHostKey);
}
}  // namespace
B32_OVERRIDE_WHEN(isHostClass, "currentHost") {
    NSHost *host = [NSHost currentHost];
    if (host) objc_setAssociatedObject(host, &currentHostKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    o.c.ret(o.bridge.toGuest(host));
}
B32_OVERRIDE_WHEN(isCurrentHost, "name") {
    char name[256] = {};
    if (gethostname(name, sizeof name - 1) != 0 || !name[0]) std::strcpy(name, "localhost");
    o.c.ret(o.bridge.toGuest(@(name)));
}
// The user defaults' locale values (NSUserDefaults.h, deprecated in 10.5): the separators, currency, day and month names and
// date formats, which today's defaults lack. As Foundation's 10.5 release notes have it, they are derived from NSLocale,
// NSDateFormatter and NSNumberFormatter. They go in the registration domain, behind any the user or program set. The
// Calculator of 10.1 split its number by NSDecimalSeparator, and with nil no key worked. The words that were in English
// for every language (NSEarlierTimeDesignations and the like) are left out.
namespace {
// A Unicode date pattern in NSCalendarDate's form ("EEEE, MMMM d, yyyy": "%A, %B %e, %Y").
NSString *calendarFormat(NSString *pattern) {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < pattern.length;) {
        const unichar letter = [pattern characterAtIndex:i];
        if (letter == '\'') {  // quoted text, '' an apostrophe
            NSUInteger end = i + 1;
            while (end < pattern.length && [pattern characterAtIndex:end] != '\'') end++;
            [out appendString:end == i + 1 ? @"'" : [pattern substringWithRange:NSMakeRange(i + 1, end - i - 1)]];
            i = end + 1;
            continue;
        }
        NSUInteger n = 1;
        while (i + n < pattern.length && [pattern characterAtIndex:i + n] == letter) n++;
        i += n;
        switch (letter) {
        case 'y': case 'u': [out appendString:n == 2 ? @"%y" : @"%Y"]; break;
        case 'M': case 'L': [out appendString:n >= 4 ? @"%B" : n == 3 ? @"%b" : @"%m"]; break;
        case 'd': [out appendString:n == 2 ? @"%d" : @"%e"]; break;
        case 'E': case 'c': [out appendString:n >= 4 ? @"%A" : @"%a"]; break;
        case 'H': case 'k': [out appendString:@"%H"]; break;
        case 'h': case 'K': [out appendString:@"%I"]; break;
        case 'm': [out appendString:@"%M"]; break;
        case 's': [out appendString:@"%S"]; break;
        case 'a': case 'b': case 'B': [out appendString:@"%p"]; break;
        case 'z': case 'v': case 'V': [out appendString:@"%Z"]; break;
        case 'G': break;
        // Today's patterns part the time and AM or PM with a narrow space, which Mac Roman lacks.
        case 0x202F: case 0x00A0: while (n--) [out appendString:@" "]; break;
        default: while (n--) [out appendFormat:@"%C", letter]; break;
        }
    }
    return out;
}
}  // namespace
namespace b32::appkit {
void registerLocaleDefaults() {
    @autoreleasepool {
        NSLocale *locale = NSLocale.currentLocale;
        NSDateFormatter *dates = [[NSDateFormatter new] autorelease];
        NSNumberFormatter *numbers = [[NSNumberFormatter new] autorelease];
        dates.locale = numbers.locale = locale;
        NSMutableDictionary *values = [NSMutableDictionary dictionary];
        auto put = [&](NSString *key, id value) { if (value) values[key] = value; };
        put(@"NSDecimalSeparator", numbers.decimalSeparator);
        put(@"NSThousandsSeparator", numbers.groupingSeparator);
        put(@"NSCurrencySymbol", locale.currencySymbol);
        put(@"NSInternationalCurrencyString", locale.currencyCode);
        put(@"NSWeekDayNameArray", dates.weekdaySymbols);
        put(@"NSShortWeekDayNameArray", dates.shortWeekdaySymbols);
        put(@"NSMonthNameArray", dates.monthSymbols);
        put(@"NSShortMonthNameArray", dates.shortMonthSymbols);
        if (dates.AMSymbol && dates.PMSymbol) put(@"NSAMPMDesignation", @[dates.AMSymbol, dates.PMSymbol]);
        auto format = [&](NSDateFormatterStyle date, NSDateFormatterStyle time) {
            dates.dateStyle = date;
            dates.timeStyle = time;
            return calendarFormat(dates.dateFormat);
        };
        put(@"NSDateFormatString", format(NSDateFormatterFullStyle, NSDateFormatterNoStyle));
        put(@"NSShortDateFormatString", format(NSDateFormatterShortStyle, NSDateFormatterNoStyle));
        put(@"NSTimeFormatString", format(NSDateFormatterNoStyle, NSDateFormatterMediumStyle));
        put(@"NSTimeDateFormatString", format(NSDateFormatterFullStyle, NSDateFormatterLongStyle));
        put(@"NSShortTimeDateFormatString", format(NSDateFormatterShortStyle, NSDateFormatterShortStyle));
        [NSUserDefaults.standardUserDefaults registerDefaults:values];
        if (getenv("B32_TRACE_LOCALE")) log("the locale's defaults: %s", values.description.UTF8String);
    }
}
}  // namespace b32::appkit

// void DRNotificationCenterAddObserver(DRNotificationCenterRef, observer, callback, CFStringRef name, DRTypeRef object), and RemoveObserver: no disc recorder
// comes or goes here, so nothing is posted (Switch). IOReturn IODeregisterForSystemPower(io_object_t *), IOCancelPowerChange(io_connect_t, long).
B32_THUNK(_DRNotificationCenterAddObserver) {}
B32_THUNK(_DRNotificationCenterRemoveObserver) {}
B32_THUNK(_IODeregisterForSystemPower) { c.ret(0); }
B32_THUNK(_IOCancelPowerChange) { c.ret(0); }
// int getgroups(int count, gid_t list[])
B32_THUNK(_getgroups) {
    const int32_t count = c.args.i32();
    const GuestAddr list = c.args.ptr();
    gid_t groups[NGROUPS_MAX];
    const int n = getgroups(NGROUPS_MAX, groups);
    if (count > 0 && list) for (int i = 0; i < std::min(n, count); i++) c.mem.write<uint32_t>(list + uint32_t(i) * 4, groups[i]);
    c.ret(uint32_t(count > 0 ? std::min(n, count) : n));
}

// --- SearchKit ----------------------------------------------------------------------------------------------------------------
// An SKDocumentRef is a Core Foundation object, which a program can retain and autorelease (CHM View). The document identifiers
// are CFIndex: 4 bytes for the guest.
namespace {
template <typename T> T hostRef(Call &c) { return (T)(CFTypeRef)bridge(c).toHost(c.args.ptr()); }
}  // namespace
B32_THUNK(_SKDocumentCreateWithURL) {
    CFURLRef url = hostRef<CFURLRef>(c);
    c.ret(url ? bridge(c).toGuest((id)SKDocumentCreateWithURL(url)) : 0);
}
B32_THUNK(_SKDocumentCopyURL) {
    SKDocumentRef document = hostRef<SKDocumentRef>(c);
    c.ret(document ? bridge(c).toGuest((id)SKDocumentCopyURL(document)) : 0);
}
// Boolean SKIndexAddDocumentWithText(SKIndexRef, SKDocumentRef, CFStringRef text, Boolean canReplace)
B32_THUNK(_SKIndexAddDocumentWithText) {
    SKIndexRef index = hostRef<SKIndexRef>(c);
    SKDocumentRef document = hostRef<SKDocumentRef>(c);
    CFStringRef text = hostRef<CFStringRef>(c);
    const Boolean replace = Boolean(c.args.u32());
    c.ret(index && document ? SKIndexAddDocumentWithText(index, document, text, replace) : 0);
}
B32_THUNK(_SKSearchCreate) {
    SKIndexRef index = hostRef<SKIndexRef>(c);
    CFStringRef query = hostRef<CFStringRef>(c);
    const SKSearchOptions options = c.args.u32();
    c.ret(index && query ? bridge(c).toGuest((id)SKSearchCreate(index, query, options)) : 0);
}
B32_THUNK(_SKSearchCancel) {
    if (SKSearchRef search = hostRef<SKSearchRef>(c)) SKSearchCancel(search);
}
// Boolean SKSearchFindMatches(SKSearchRef, CFIndex maximum, SKDocumentID *identifiers, float *scores, CFTimeInterval maximumTime,
// CFIndex *found): YES while there is more to find.
B32_THUNK(_SKSearchFindMatches) {
    SKSearchRef search = hostRef<SKSearchRef>(c);
    const int32_t most = std::max(0, c.args.i32());
    const GuestAddr identifiersOut = c.args.ptr(), scoresOut = c.args.ptr();
    const CFTimeInterval time = c.args.f64();
    const GuestAddr foundOut = c.args.ptr();
    std::vector<SKDocumentID> identifiers(size_t(most) + 1);
    std::vector<float> scores(size_t(most) + 1);
    CFIndex found = 0;
    const Boolean more = search ? SKSearchFindMatches(search, most, identifiers.data(), scores.data(), time, &found) : false;
    for (CFIndex i = 0; i < found; i++) {
        if (identifiersOut) c.mem.write<int32_t>(identifiersOut + uint32_t(i) * 4, int32_t(identifiers[size_t(i)]));
        if (scoresOut) c.mem.write<float>(scoresOut + uint32_t(i) * 4, scores[size_t(i)]);
    }
    if (foundOut) c.mem.write<int32_t>(foundOut, int32_t(found));
    c.ret(more);
}
// void SKIndexCopyDocumentRefsForDocumentIDs(SKIndexRef, CFIndex count, SKDocumentID *, SKDocumentRef *), and the same with URLs
namespace {
void copyForIdentifiers(Call &c, void (*copy)(SKIndexRef, CFIndex, SKDocumentID *, CFTypeRef *)) {
    SKIndexRef index = hostRef<SKIndexRef>(c);
    const int32_t count = std::max(0, c.args.i32());
    const GuestAddr in = c.args.ptr(), out = c.args.ptr();
    if (!index || !in || !out || !count) return;
    std::vector<SKDocumentID> identifiers(static_cast<size_t>(count));
    std::vector<CFTypeRef> objects(size_t(count), nullptr);
    for (int32_t i = 0; i < count; i++) identifiers[size_t(i)] = c.mem.read<int32_t>(in + uint32_t(i) * 4);
    copy(index, count, identifiers.data(), objects.data());
    for (int32_t i = 0; i < count; i++) c.mem.write<uint32_t>(out + uint32_t(i) * 4, bridge(c).toGuest((id)objects[size_t(i)]));
}
}  // namespace
B32_THUNK(_SKIndexCopyDocumentRefsForDocumentIDs) {
    copyForIdentifiers(c, [](SKIndexRef i, CFIndex n, SKDocumentID *ids, CFTypeRef *out) { SKIndexCopyDocumentRefsForDocumentIDs(i, n, ids, out); });
}
B32_THUNK(_SKIndexCopyDocumentURLsForDocumentIDs) {
    copyForIdentifiers(c, [](SKIndexRef i, CFIndex n, SKDocumentID *ids, CFTypeRef *out) { SKIndexCopyDocumentURLsForDocumentIDs(i, n, ids, (CFURLRef *)out); });
}

// NSUInteger NSExtraRefCount(id), void NSIncrementExtraRefCount(id) and BOOL NSDecrementExtraRefCountWasZero(id): Foundation's counts beside
// an object, for a class with a -retain of its own (OmniFoundation).
namespace {
std::mutex extraCountsLock;
std::unordered_map<GuestAddr, uint32_t> extraCounts;
}  // namespace
B32_THUNK(_NSExtraRefCount) {
    std::lock_guard guard(extraCountsLock);
    auto it = extraCounts.find(c.args.ptr());
    c.ret(it == extraCounts.end() ? 0 : it->second);
}
B32_THUNK(_NSIncrementExtraRefCount) {
    std::lock_guard guard(extraCountsLock);
    extraCounts[c.args.ptr()]++;
}
B32_THUNK(_NSDecrementExtraRefCountWasZero) {
    std::lock_guard guard(extraCountsLock);
    auto it = extraCounts.find(c.args.ptr());
    if (it == extraCounts.end()) return c.ret(1);
    if (!--it->second) extraCounts.erase(it);
    c.ret(0);
}
// CFCharacterSetRef CFCharacterSetCreateWithCharactersInRange(CFAllocatorRef, CFRange), and void CFCharacterSetRemoveCharactersInRange(
// CFMutableCharacterSetRef, CFRange)
B32_THUNK(_CFCharacterSetCreateWithCharactersInRange) {
    c.args.ptr();
    const int32_t at = c.args.i32(), count = c.args.i32();
    c.ret(bridge(c).toGuest((id)CFCharacterSetCreateWithCharactersInRange(nullptr, CFRangeMake(at, count))));
}
B32_THUNK(_CFCharacterSetRemoveCharactersInRange) {
    auto set = (CFMutableCharacterSetRef)bridge(c).toHost(c.args.ptr());
    const int32_t at = c.args.i32(), count = c.args.i32();
    if (set) CFCharacterSetRemoveCharactersInRange(set, CFRangeMake(at, count));
}
// int64_t CGEventGetIntegerValueField(CGEventRef, CGEventField)
B32_THUNK(_CGEventGetIntegerValueField) {
    auto event = (CGEventRef)bridge(c).toHost(c.args.ptr());
    const auto field = CGEventField(c.args.u32());
    c.ret64(event ? uint64_t(CGEventGetIntegerValueField(event, field)) : 0);
}
// kern_return_t thread_switch(thread, int option, mach_msg_timeout_t): the thread gives its turn away, for a while with an option.
B32_THUNK(_thread_switch) {
    c.args.u32();
    const uint32_t option = c.args.u32(), milliseconds = c.args.u32();
    if (option && milliseconds) usleep(std::min(milliseconds, 1000u) * 1000);
    else sched_yield();
    c.ret(0);
}
// MenuRef _NSGetCarbonMenu(NSMenu *): no Carbon menu stands behind one.
B32_THUNK(__NSGetCarbonMenu) { c.ret(0); }

// NSGraphics.h's grays, a CGFloat each.
B32_DATA(_NSWhite, 4) { rt.mem().write<float>(addr, 1.0f); }
B32_DATA(_NSLightGray, 4) { rt.mem().write<float>(addr, 2.0f / 3.0f); }
B32_DATA(_NSDarkGray, 4) { rt.mem().write<float>(addr, 1.0f / 3.0f); }
B32_DATA(_NSBlack, 4) {}
// Numbers of macOS's, the same four bytes for the guest. A name with no value here is taken for a function, and the program reads the code of
// its stub as the number: uPhoto to Movier gave Core Image such a pixel format and saved blank pictures.
#define B32_HOST_NUMBER(name) \
    B32_DATA(name, 4) { \
        if (const void *value = dlsym(RTLD_DEFAULT, &#name[1])) rt.mem().write<uint32_t>(addr, *static_cast<const uint32_t *>(value)); \
    }
B32_HOST_NUMBER(_kCIFormatARGB8)
B32_HOST_NUMBER(_kCIFormatBGRA8)
B32_HOST_NUMBER(_kCIFormatRGBA8)
B32_HOST_NUMBER(_kCIFormatABGR8)
B32_HOST_NUMBER(_kCIFormatRGBA16)
B32_HOST_NUMBER(_kCIFormatRGBAf)
B32_HOST_NUMBER(_kCIFormatRGBAh)
B32_HOST_NUMBER(_kCFStreamErrorDomainFTP)
B32_HOST_NUMBER(_kCFStreamErrorDomainHTTP)
B32_HOST_NUMBER(_kCFStreamErrorDomainMach)
B32_HOST_NUMBER(_kCFStreamErrorDomainNetDB)
B32_HOST_NUMBER(_kCFStreamErrorDomainSOCKS)
B32_HOST_NUMBER(_kCFStreamErrorDomainSSL)
B32_HOST_NUMBER(_kCFStreamErrorDomainSystemConfiguration)
B32_HOST_NUMBER(_NSCarbonWindowPropertyTag)
B32_HOST_NUMBER(_NSAppKitPropertyCreator)
B32_HOST_NUMBER(_NSUnderlineByWordMask)
B32_HOST_NUMBER(_NSUnderlineStrikethroughMask)
#undef B32_HOST_NUMBER
// Foundation's debugging switches, off.
B32_DATA(_NSDebugEnabled, 4) {}
B32_DATA(_NSZombieEnabled, 4) {}
B32_DATA(_NSKeepAllocationStatistics, 4) {}
// DiscRecording's speeds, in thousands of bytes a second (its DRCoreDevice.h and DRDevice.h).
B32_DATA(_kDRDeviceBurnSpeedCD1x, 4) { rt.mem().write<float>(addr, 176.4f); }
B32_DATA(_kDRDeviceBurnSpeedDVD1x, 4) { rt.mem().write<float>(addr, 1385.0f); }
B32_DATA(_DRDeviceBurnSpeedCD1x, 4) { rt.mem().write<float>(addr, 176.4f); }
B32_DATA(_DRDeviceBurnSpeedDVD1x, 4) { rt.mem().write<float>(addr, 1385.0f); }

// void *CFPlugInInstanceCreate(CFAllocatorRef, CFUUIDRef factory, CFUUIDRef type): the plug-in's Info.plist has the name of the factory's
// function, which is guest code and makes the instance (Panorama Maker 5's Extras and Print bundles).
B32_THUNK(_CFPlugInInstanceCreate) {
    const GuestAddr allocator = c.args.ptr();
    auto factory = (CFUUIDRef)bridge(c).toHost(c.args.ptr());
    const GuestAddr type = c.args.ptr();
    if (!factory) return c.ret(0);
    NSString *wanted = [(NSString *)CFUUIDCreateString(nullptr, factory) autorelease];
    for (id one in (NSArray *)CFBundleGetAllBundles()) {
        NSDictionary *info = (NSDictionary *)CFBundleGetInfoDictionary((CFBundleRef)one);
        NSDictionary *factories = info[@"CFPlugInFactories"];
        if (![factories isKindOfClass:NSDictionary.class]) continue;
        NSString *function = nil;
        for (NSString *key in factories)
            if ([key caseInsensitiveCompare:wanted] == NSOrderedSame) function = factories[key];
        if (![function isKindOfClass:NSString.class]) continue;
        const uint32_t entry = uint32_t(c.cpu.call(c.rt.thunks().stubFor("_CFBundleGetFunctionPointerForName"),
                                                   {bridge(c).toGuest(one), bridge(c).toGuest(function)}));
        log("CFPlugInInstanceCreate: %s of %s, %s", function.UTF8String, [(NSString *)CFBundleGetIdentifier((CFBundleRef)one) UTF8String] ?: "a bundle",
            entry ? "called" : "not found");
        if (entry) return c.ret(uint32_t(c.cpu.call(entry, {allocator, type})));
    }
    log("CFPlugInInstanceCreate: no bundle has the factory %s", wanted.UTF8String);
    c.ret(0);
}

// CFStreamError CFReadStreamGetError(CFReadStreamRef) and CFWriteStreamGetError(CFWriteStreamRef): the domain and the code, 4 bytes each
B32_THUNK(_CFReadStreamGetError) {
    StructResult out(c, 8);
    auto stream = (CFReadStreamRef)bridge(c).toHost(c.args.ptr());
    const CFStreamError error = stream ? CFReadStreamGetError(stream) : CFStreamError{0, 0};
    c.mem.write<int32_t>(out, int32_t(error.domain)), c.mem.write<int32_t>(out + 4, error.error);
}
B32_THUNK(_CFWriteStreamGetError) {
    StructResult out(c, 8);
    auto stream = (CFWriteStreamRef)bridge(c).toHost(c.args.ptr());
    const CFStreamError error = stream ? CFWriteStreamGetError(stream) : CFStreamError{0, 0};
    c.mem.write<int32_t>(out, int32_t(error.domain)), c.mem.write<int32_t>(out + 4, error.error);
}

// --- CFTree (CFTree.h) ---------------------------------------------------------------------------------------------------------
// The host's trees, each with a record of the guest's context { version, info, retain, release, copyDescription } as its info.
namespace {
struct TreeInfo {
    GuestAddr info, retain, release, describe;
};
void releaseTree(const void *p) {
    auto *tree = static_cast<const TreeInfo *>(p);
    if (tree->release) Runtime::threadCpu().call(tree->release, {tree->info});
    delete tree;
}
CFTreeContext hostTreeContext(Call &c, GuestAddr context) {
    auto *tree = new TreeInfo{};
    if (context) {
        tree->info = c.mem.read<uint32_t>(context + 4), tree->retain = c.mem.read<uint32_t>(context + 8);
        tree->release = c.mem.read<uint32_t>(context + 12), tree->describe = c.mem.read<uint32_t>(context + 16);
        if (tree->retain) tree->info = GuestAddr(c.cpu.call(tree->retain, {tree->info}));
    }
    // CFTreeCreate and CFTreeSetContext retain the info by this function, and there is one holder of the record.
    return {0, tree, nullptr, releaseTree, nullptr};
}
CFTreeRef treeArg(Call &c) { return (CFTreeRef)bridge(c).toHost(c.args.ptr()); }
void giveTree(Call &c, CFTreeRef tree) { c.ret(tree ? bridge(c).toGuest((id)tree) : 0); }
}  // namespace
B32_THUNK(_CFTreeGetTypeID) { c.ret(uint32_t(CFTreeGetTypeID())); }
B32_THUNK(_CFTreeCreate) {
    c.args.ptr();
    const CFTreeContext context = hostTreeContext(c, c.args.ptr());
    giveTree(c, CFTreeCreate(nullptr, &context));
}
B32_THUNK(_CFTreeSetContext) {
    CFTreeRef tree = treeArg(c);
    const CFTreeContext context = hostTreeContext(c, c.args.ptr());
    if (tree) CFTreeSetContext(tree, &context);
}
B32_THUNK(_CFTreeGetContext) {
    CFTreeRef tree = treeArg(c);
    const GuestAddr out = c.args.ptr();
    if (!tree || !out) return;
    CFTreeContext context{};
    CFTreeGetContext(tree, &context);
    auto *info = static_cast<const TreeInfo *>(context.info);
    const uint32_t words[5] = {0, info ? info->info : 0, info ? info->retain : 0, info ? info->release : 0, info ? info->describe : 0};
    c.mem.writeArray<uint32_t>(out, words, 5);
}
B32_THUNK(_CFTreeGetParent) { giveTree(c, CFTreeGetParent(treeArg(c))); }
B32_THUNK(_CFTreeGetNextSibling) { giveTree(c, CFTreeGetNextSibling(treeArg(c))); }
B32_THUNK(_CFTreeGetFirstChild) { giveTree(c, CFTreeGetFirstChild(treeArg(c))); }
B32_THUNK(_CFTreeFindRoot) { giveTree(c, CFTreeFindRoot(treeArg(c))); }
B32_THUNK(_CFTreeGetChildCount) { c.ret(uint32_t(CFTreeGetChildCount(treeArg(c)))); }
B32_THUNK(_CFTreeGetChildAtIndex) {
    CFTreeRef tree = treeArg(c);
    const int32_t index = c.args.i32();
    giveTree(c, index >= 0 && index < CFTreeGetChildCount(tree) ? CFTreeGetChildAtIndex(tree, index) : nullptr);
}
B32_THUNK(_CFTreeGetChildren) {
    CFTreeRef tree = treeArg(c);
    const GuestAddr out = c.args.ptr();
    for (CFIndex i = 0, n = CFTreeGetChildCount(tree); out && i < n; i++)
        c.mem.write<uint32_t>(out + uint32_t(i) * 4, bridge(c).toGuest((id)CFTreeGetChildAtIndex(tree, i)));
}
B32_THUNK(_CFTreeApplyFunctionToChildren) {
    CFTreeRef tree = treeArg(c);
    const GuestAddr function = c.args.ptr(), context = c.args.ptr();
    for (CFTreeRef child = CFTreeGetFirstChild(tree); child;) {
        CFTreeRef next = CFTreeGetNextSibling(child);
        c.cpu.call(function, {bridge(c).toGuest((id)child), context});
        child = next;
    }
}
B32_THUNK(_CFTreePrependChild) {
    CFTreeRef tree = treeArg(c);
    CFTreePrependChild(tree, treeArg(c));
}
B32_THUNK(_CFTreeAppendChild) {
    CFTreeRef tree = treeArg(c);
    CFTreeAppendChild(tree, treeArg(c));
}
B32_THUNK(_CFTreeInsertSibling) {
    CFTreeRef tree = treeArg(c);
    CFTreeInsertSibling(tree, treeArg(c));
}
B32_THUNK(_CFTreeRemove) { CFTreeRemove(treeArg(c)); }
B32_THUNK(_CFTreeRemoveAllChildren) { CFTreeRemoveAllChildren(treeArg(c)); }

// OSStatus UCConvertCFAbsoluteTimeToUTCDateTime(CFAbsoluteTime, UTCDateTime *out): 8 bytes, the high 16 bits of the seconds since 1904, the low 32 and the fraction in 16.
B32_THUNK(_UCConvertCFAbsoluteTimeToUTCDateTime) {
    const double time = c.args.f64();
    const GuestAddr out = c.args.ptr();
    UTCDateTime date{};
    const OSStatus status = UCConvertCFAbsoluteTimeToUTCDateTime(time, &date);
    if (out && status == noErr) {
        c.mem.write<uint16_t>(out, date.highSeconds), c.mem.write<uint32_t>(out + 2, date.lowSeconds);
        c.mem.write<uint16_t>(out + 6, date.fraction);
    }
    c.ret(uint32_t(status));
}
