// What the QuickDraw layer (quickdraw.mm) knows about a port, for the pieces that draw into one: the text
// engine (ats.mm) draws a string where the port's pen is, in its colors, into its pixels.
#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include "core/mem/GuestMemory.h"

#include <array>
#include <cstdint>
#include <functional>
#include <vector>

namespace b32 {
class Runtime;
struct Call;
}

namespace b32::appkit {
// A 32-bit PixMap's pixelFormat (38) when its bytes are B, G, R, x: what an i386 program's screen, windows and
// view ports hold (the host's order, shown as they are); a GWorld's are x, R, G, B (k32ARGBPixelFormat, 32).
constexpr uint32_t kPixelFormatBGRA = 0x42475241;  // 'BGRA'


// A CGrafPort's fields as classic Mac OS lays them out (68k alignment, which classic programs read directly):
// device 0, portPixMap 2, portVersion 6 (0xC000 for a colour port), grafVars 8, chExtra 12, pnLocHFrac 14,
// portRect 16, visRgn 24, clipRgn 28; 108 bytes in all.
constexpr uint32_t kPortPixMap = 2, kPortVersion = 6, kPortRect = 16, kPortVisRgn = 24, kPortClipRgn = 28, kPortSize = 108;

// A Point { v, h } passed by value comes as one word: in memory order on the guest's processor, so v is the high half
// on PowerPC and the low half on i386.
inline void splitPoint(uint32_t packed, int16_t &v, int16_t &h) {
#if defined(B32_GUEST_BIG_ENDIAN)
    v = int16_t(packed >> 16), h = int16_t(packed);
#else
    v = int16_t(packed), h = int16_t(packed >> 16);
#endif
}

// An RGBColor: 16 bits a component.
struct QDColor {
    uint16_t red = 0, green = 0, blue = 0;
};

// A port's pixels in the guest's memory: where its rows start, how far apart they are, the bits a pixel has
// (1, 16 or 32) and the rect of the port's own coordinates they cover (top, left, bottom, right).
struct PortPixels {
    GuestAddr base = 0;
    uint32_t rowBytes = 0;
    int depth = 0;
    int16_t top = 0, left = 0, bottom = 0, right = 0;
};

// The port QuickDraw draws in now (SetPort, SetGWorld).
GuestAddr currentQuickDrawPort();
// Between OpenRgn and CloseRgn the outlines drawn make a region instead of reaching the port: whether one is open,
// and a framed rectangle's area put into it (exclusive-or, as QuickDraw's inversion points combine).
bool qdRegionOpen();
void qdRegionAddRect(int top, int left, int bottom, int right);
// The same with a region's record (big-endian words). qdRegionAddLines adds the outlines that lines have drawn since
// OpenRgn (qddraw.mm).
void qdRegionAddRecord(const std::vector<uint8_t> &record);
void qdRegionAddLines();
// Whether a point (the region's coordinates) is inside the region behind a handle.
bool qdPointInRegion(Call &c, GuestAddr handle, int v, int h);
// A port's pixels, when it has some of its own: a GWorld, or a port made over one. A window's port has none
// here (the host draws windows).
bool portPixels(Runtime &rt, GuestAddr port, PortPixels &out);

// What a port draws with: the pen's place (in the port's coordinates), the colors, and the text settings
// (a font family, a style's bits, a size in points; 0 is the system font at its size).
struct PortState {
    int16_t penH = 0, penV = 0;
    QDColor fore{0, 0, 0}, back{0xffff, 0xffff, 0xffff};
    int16_t textFont = 0, textFace = 0, textSize = 0;
    // What the drawing calls (qddraw.mm) use: the pen's size, transfer mode and pattern, whether it is hidden
    // (HidePen counts), the background pattern, the text mode, and the clip region as the guest's region bytes
    // (empty: no clip). A window's port also keeps its origin here (SetOrigin; a GWorld's moves its rects).
    int16_t penWidth = 1, penHeight = 1, penMode = 8;  // patCopy
    uint8_t penPattern[8] = {0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff};
    uint8_t backPattern[8] = {};
    int16_t penHidden = 0, textMode = 1;  // srcOr
    std::vector<uint8_t> clip;
    // While the standard window handler has the window draw its content (kEventWindowDrawContent after an unhandled
    // kEventWindowUpdate): the update region in the port's local coordinates, a record of big-endian words. Drawing
    // keeps inside it as BeginUpdate's narrowed visRgn keeps it, and GetPortVisibleRegion answers it.
    std::vector<uint8_t> updateClip;
    int16_t originH = 0, originV = 0;
    GuestAddr backPixPat = 0;  // BackPixPat's: erasing paints with it
    GuestAddr penPixPat = 0;   // PenPixPat's: painting in patCopy paints with it; PenPat and PenNormal end it
};
// Where a PixMap's pixels are: its baseAddr, or for one built by hand as an offscreen world's (pmVersion 2) what the
// handle in its baseAddr leads to, as LockPixels and GetPixBaseAddr gave it (handles don't move here).
GuestAddr pixelsOf(GuestMemory &mem, GuestAddr map);
PortState portState(GuestAddr port);
// The current port's font family, style and size, as TextFont, TextFace and TextSize set them (UseThemeFont).
void setCurrentPortText(int16_t font, int16_t face, int16_t size);
// A 'PICT' resource's bytes (as its file holds them) drawn at width x height on white, as RGB rows: a Carbon
// dialog's picture items (CrossCards' registration dialog is all picture but its buttons).
bool renderPicture(Call &c, const std::vector<uint8_t> &pict, int width, int height, std::vector<uint8_t> &rgb, uint32_t background = 0xFFFFFF);
// SetPort's work: the current port, also written to the program's qd.thePort (quickdraw.mm).
void setCurrentPort(Runtime &rt, GuestAddr port);
// Quartz drawing in the current port's local coordinates, y down, shown as QDEndCGContext shows it.
void drawInCurrentPort(Call &c, const std::function<void(CGContextRef)> &draw);
// A theme brush's colour (hitheme.mm), as GetThemeBrushAsColor gives it. False when the Mac has none for it.
bool themeBrushColour(int brush, uint16_t &red, uint16_t &green, uint16_t &blue);
// What draw puts in a rectangle of a window's port, as a picture, clear where it leaves the background: drawn over white and over black,
// and the port's pixels put back. Null when the port is not a window's of 32 bits, or nothing of the rectangle is on the screen.
CGImageRef pictureOfDrawing(Call &c, GuestAddr port, int top, int left, int bottom, int right, const std::function<void()> &draw);
bool copyDescribedPixMap(Call &c, GuestAddr data, GuestAddr descHandle, GuestAddr pixMap, GuestAddr srcRect, GuestAddr dstRect,
                         int mode, GuestAddr maskHandle);
// Changes a port's state under QuickDraw's lock.
void editPortState(GuestAddr port, const std::function<void(PortState &)> &change);
// Whether a port is one QuickDraw made with pixels of its own (a GWorld, or a port made by CreateNewPort).
bool isWorldPort(GuestAddr port);
// For a window's port (carbon_ui.mm): its PixMap made the screen's pixels with bounds that put its local
// coordinates at the window's place, and its portRect the content's size at the port's origin. False for any
// other port.
bool syncWindowPort(Runtime &rt, GuestAddr port);
// The screen rects of the visible windows in front of a window's port (carbon_ui.mm).
void windowsAbove(GuestAddr port, std::vector<std::array<int, 4>> &out);
// The Window Manager port (GetWMgrPort's), and the window whose definition is drawing in it now: drawing there leaves
// the windows in front of that one alone, as ClipAbove made it.
GuestAddr wmgrPort(Runtime &rt);
extern GuestAddr wmgrDrawingFor;
// A classic window's update region added to, in its port's local coordinates (carbon_ui.mm).
void classicInvalidate(Call &c, GuestAddr window, int top, int left, int bottom, int right);

// A QuickDraw region's rectangles, band by band: {top, left, bottom, right} each (QDRegionToRects's order; an empty
// region has none, a rectangular one its bounds).
std::vector<std::array<int, 4>> regionRects(GuestMemory &mem, GuestAddr rgn);
// Region records (big-endian words), for the files that keep regions of their own (quickdraw.mm).
std::vector<uint8_t> regionRecordOf(Call &c, GuestAddr handle);
void setRegionRecord(Call &c, GuestAddr handle, const std::vector<uint8_t> &record);
std::vector<uint8_t> combineRegionRecords(int operation, const std::vector<uint8_t> &a, const std::vector<uint8_t> &b);
std::vector<uint8_t> offsetRegionRecord(const std::vector<uint8_t> &a, int dh, int dv);
std::vector<uint8_t> rectRegionRecord(int top, int left, int bottom, int right);
}  // namespace b32::appkit
