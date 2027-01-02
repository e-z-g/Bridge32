// What the pieces of the Carbon layer share. Carbon's UI has no 64-bit host, so
// core/appkit/carbon_ui.mm rebuilds the part old games use on AppKit.
#pragma once
#include <string>

#include "core/mem/GuestMemory.h"

#include <CoreGraphics/CoreGraphics.h>

@class NSMenu;
@class NSString;
@class NSView;
@class NSWindow;
@class NSOpenGLContext;
typedef struct _CGLContextObject *CGLContextObj;

#include <vector>

#ifdef __OBJC__
@class NSEvent;
#endif

#ifdef __OBJC__
@class NSImage;
#endif

#ifdef __OBJC__
@class NSTextView;
#endif
namespace b32 {

class Runtime;
struct Call;

namespace appkit {

// Where the guest's SetPort and SetGWorld leave the current port, and the
// screen's PixMapHandle to stand in for a window port's own
// (core/appkit/quickdraw.mm).
extern GuestAddr currentPort;
GuestAddr screenPixMap(Runtime &rt);
// The screen's pixels: the main device's PixMap given a buffer of its bounds' size (32 bits) the first time this is
// asked, which CopyBits to a window and a game drawing on the screen itself write into.
GuestAddr screenFramebuffer(Runtime &rt);
// Shows the framebuffer's pixels under a Carbon window (its port) in the window, or under every Carbon window.
bool showCarbonWindowPort(Runtime &rt, GuestAddr port);
void notePortDrawing(GuestAddr port);
// A resource as a guest handle, in the guest's byte order (carbon_files.mm); 0 if there is none.
GuestAddr guestResource(Call &c, uint32_t type, int16_t id);
void showCarbonWindows(Runtime &rt);
// Sends the program kEventAppLaunchNotification for an application it opened (pid), and kEventAppTerminated when that
// quits; the program has no Dock icon meanwhile (carbon_ui.mm).
void followOpenedApplication(pid_t pid);
// The handle of the GDevice standing for the main screen (GetMainDevice's).
GuestAddr mainDeviceHandle(Runtime &rt);
// Makes the guest a running Mac application the first time Carbon UI is used.
void ensureCarbonApplication();
// The content view behind a guest window or its port, or nil.
NSView *carbonViewForPort(GuestAddr port);
// A view an OpenGL context draws in (aglSetDrawable): its window's QuickDraw pixels are not put on its layer.
void markOpenGLView(NSView *view, bool drawing);
void copyOffScreen();  // the current context's picture into the memory aglSetOffScreen gave it, if any
// The pointer of a scripted test run (B32_CLICKS, appkit.mm): where it is on the screen, from the top left of the
// main display, and whether its button is down. False when no script is running, for the real mouse.
bool scriptedPointer(double &x, double &y, bool &down);
// Whether a press of the primary button has reached the application since the last time this was asked (and clears
// it): a press the program reads the button's state for only after the button is let go still counts once.
bool takeLatchedPress();
// Whether a key (a Mac virtual key code) is down now, as GetKeys reports it (the HID keyboard in macsys.mm).
bool keyIsDown(unsigned short code);
extern bool eventsRead;  // the program has read events, or runs its event loop
#ifdef __OBJC__
// Calls `see` with each event as the application's queue gives it out, on the main thread, before the program has it.
void observeDequeuedEvents(void (^see)(NSEvent *event));
#endif
// A key's change of state (a Cocoa key code), for the HID keyboard's event queues (core/appkit/macsys.mm).
void noteHidKey(unsigned short code, bool down);
// The path of a guest FSSpec, as the File Manager calls here resolve it (carbon_files.mm).
std::string specFilePath(b32::Call &c, GuestAddr spec);
// Writes the FSSpec of a file or folder by its host path (carbon_files.mm's writeSpec).
void writeFileSpec(b32::Call &c, GuestAddr spec, const std::string &path);
// Apple events (appleevents.mm). A new event of this class and ID addressed to the program, as a guest AEDesc, which
// freeAppleEvent frees with its contents. The event whose handler runs, for AEGetTheCurrentEvent: the last one set.
GuestAddr newAppleEvent(Runtime &rt, uint32_t cls, uint32_t id);
void freeAppleEvent(Runtime &rt, GuestAddr desc);
GuestAddr setCurrentAppleEvent(GuestAddr event);
// Calls the program's handler for an event, or gives errAEEventNotHandled (carbon_ui.mm).
int32_t dispatchAppleEvent(b32::Call &c, uint32_t cls, uint32_t id, GuestAddr event, GuestAddr reply);
// The files of a Navigation Services selection (carbon_files.mm); false for any other descriptor.
bool navSelectionPaths(b32::Call &c, GuestAddr desc, std::vector<std::string> &paths);
// The same pointer in the frontmost window's content, from its top left, as B32_CLICKS gives it.
bool scriptedContentPoint(double &x, double &y);
// The program moved the pointer (CGWarpMouseCursorPosition): the next scripted event first takes a program that
// moves a pointer of its own by the events' movement to a known place (appkit.mm's postMouse). True in a run with scripted
// input, where the scripted pointer moves to the screen point given and the Mac's stays.
bool scriptedPointerWarped(double x, double y);
// How many CGLLockContext calls of this thread have no CGLUnlockContext yet.
int contextsLockedHere();
// With B32_ASSUME_ACTIVE, once: every window of the application, hidden ones too, is announced as having become key
// (called at the first presented frame; SDL 1.2 in full screen draws through Bridge32's own window and never
// heard its own become key).
void announceKeyWindowsOnce();
// The WindowRef standing for a Cocoa window the guest made itself (-[NSWindow windowRef]), so the Carbon and AGL
// calls it hands that to find the window and its own content view; the window's view and delegate are left alone.
GuestAddr windowRefForCocoaWindow(Runtime &rt, NSWindow *window);
// A new Memory Manager handle of `size` zeroed bytes (carbon_files.mm).
GuestAddr newHandleOfSize(Call &c, uint32_t size);
#ifdef __OBJC__
GuestAddr pictureOfFile(Call &c, NSData *file, int width, int height);  // a PicHandle of a PNG, JPEG, GIF or TIFF file's image
#endif
// The file of a data reference of type 'alis' that QTNewDataReferenceFromFSRef or
// QTNewDataReferenceFromFullPathCFString made, or "" for any other handle (movies.mm).
std::string movieDataRefPath(Call &c, GuestAddr dataRef);
std::string aliasHandlePath(Call &c, GuestAddr handle);
// A Memory Manager handle resized to `size` bytes, its contents kept and any new bytes zeroed (carbon_files.mm).
void setHandleSize(Call &c, GuestAddr master, uint32_t size);
uint32_t handleSizeOf(Call &c, GuestAddr master);
#ifdef __OBJC__
NSTextView *hiTextView(GuestAddr object);  // the text view of an HITextView's TXNObject, or nil (carbon_ui.mm)
NSImage *iconPicture(Call &c, GuestAddr cicon);  // a CIconHandle's picture (qddraw.mm)
NSImage *iconImage(GuestAddr iconRef);  // an IconRef's picture, or nil (icons.mm)
NSImage *iconImageSized(GuestAddr iconRef, double size);  // a copy of it that many points wide
#endif
// A window filling the main display, for aglSetFullScreen.
// The view a game's "full screen" picture goes in: a borderless window over the whole screen, or with
// B32_WINDOWED=1 (or B32Windowed in the app's Info.plist) an ordinary window of the size the game asked for.
// A zero size asks for the display's current mode, which a windowed picture takes from the last mode the guest
// asked the display for (or 1024 x 768); the size used comes back in width and height.
NSView *carbonFullScreenView(int &width, int &height);
// Remembers the resolution a guest asked for, as CGDisplayBestModeForParameters is given it.
void setRequestedDisplaySize(int width, int height);
// Runs AppKit work on the main thread (at once there; from another thread through the main queue and the work
// that guest waits on the main thread run, falling back to the calling thread after ten seconds).
void onMainThread(void (^work)(void));
// A full-screen mode change a game asks for itself (CGDisplaySetDisplayMode: SDL 2's, Telltale's The Wolf Among Us)
// leaves the real screen as it is. While one is in force the game is told the display has the mode's size, its
// full-screen window fills the real screen but tells the game it has the mode's size, its picture is drawn at the
// mode's size and scaled to the window, and the pointer is scaled to match. 0 x 0: no mode change in force.
void setEmulatedDisplayMode(int width, int height);
// The main screen GDevice's gdRect and its PixMap's bounds made a mode's size, or the screen's again with 0 x 0 (QuickTime's BeginFullScreen).
void setMainDeviceRect(Runtime &rt, int width, int height);
bool emulatedDisplaySize(int &width, int &height);
// The size of the display a game believes it has: an emulated mode's, or else that of its full-screen picture
// (carbonFullScreenView: aglSetFullScreen, CGLSetFullScreen). False when the game has neither.
bool gameDisplaySize(int &width, int &height);
// The window standing for the emulated display (nil when there is none), set from -[NSWindow setContentSize:].
NSWindow *emulatedDisplayWindow();
// Whether a test run keeps a web address from the browser (appkit.mm); it is then logged.
bool webLinkHeldBack(NSURL *url);
void setEmulatedDisplayWindow(NSWindow *window);
// A point in that window as the game measures it (the mode's size), from one in the real window, and back.
CGPoint toEmulatedWindowPoint(CGPoint point);
// A point on the screen a game believes it fills, as the point of the real screen that shows it: where the
// cursor goes when the game moves it. The point itself when no game has a full-screen picture.
CGPoint gameScreenPoint(CGPoint point);
// +[NSEvent mouseLocation] as a game with a full-screen picture should see it: on the display it believes it has
// (AppKit's bottom-left origin, the mode's size), from the scripted pointer or the real one. False when no game has
// such a picture.
bool gameMouseLocation(CGPoint &out);
// Runs the Cocoa event queue, tracking key and mouse state, until something
// arrives or `seconds` pass.
void pumpCarbonEvents(double seconds);
// For a frame being presented: runs the queue for a guest that doesn't pull events itself, so its window
// stays live. A guest that pulls its own (ReceiveNextEvent, WaitNextEvent) is left them, keys included.
void pumpForPresent();
// A guest's CGLContextObj (a context record CGLCreateContext made, an AGL context's record, or a host handle) as the
// host's, and the other way.
CGLContextObj cglFromGuest(uint32_t handle);
// Whether the guest holds a display captured (CGDisplayCapture, CGCaptureAllDisplays) (macsys.mm).
bool displaysCaptured();
// A full-screen CGL context made while no display is captured reads the screen (Apple's OpenGLScreenCapture way):
// glReadPixels from its front buffer gives the guest's screen picture, until it first flushes, when it is shown full
// screen (agl.mm). True when the read was answered so.
bool readScreenForContext(Call &c, CGLContextObj context, int x, int y, int width, int height, unsigned format,
                          unsigned type, void *pixels);
// Called before a context's first flush: a screen-reading context is shown full screen.
void showPendingFullScreen(CGLContextObj context);
// The folder of the guest program's own file (Contents/MacOS, or B32Guest/MacOS in an older wrapper).
std::string guestProgramFolder();
// Whether a handle is a Carbon window, control (HIView) or menu made here: on a Mac each is a CF type (an HIObject),
// which programs retain and release with CFRetain and CFRelease.
bool isCarbonObject(uint32_t handle);
// CFRetain and CFRelease of such an object: a window's reference count, the window disposed when the last goes
// (carbon_ui.mm).
void retainCarbonObject(Call &c, uint32_t handle);
void releaseCarbonObject(Call &c, uint32_t handle);
// Whether `context` is the one AppKit draws the focused view in.
bool isViewContext(CGContextRef context);
// A Quartz context CreateCGContextForPort made over a port's pixels: the port shown again (false for any other
// context); `last` for a release, which forgets it once its last reference goes.
bool showPortContext(Runtime &rt, CGContextRef ctx, bool last);
#ifdef __OBJC__
void clearedInView(CGRect rect);
void clearedInContext(CGContextRef context, CGRect rect);
#endif
// Text ATSU draws into a window's context while another port is current, drawn again over QuickDraw's drawing at the
// next flush (qddraw.mm): whether to keep it, the pixels it changed (its rectangle in the bitmap's rows from the top,
// with the pixels there before it was drawn), and the drawing again, for one port or (0) every one.
bool deferWindowText(CGContextRef ctx);
void textDrawn(CGContextRef ctx, int x, int y, int width, int height, const std::vector<uint32_t> &before, const std::vector<uint32_t> &alone);
void drawWindowText(Runtime &rt, GuestAddr port);
// The release callbacks of data providers the guest made over its own bytes (CGDataProviderCreateWithData) whose host
// providers have gone, called on this guest thread (coregraphics.mm): at the next such provider and at each event.
void releaseProviderData(Call &c);
uint32_t guestCGLHandle(CGLContextObj context);
// The guest's CGLContextObj for an NSOpenGLContext: a record with CGLMacro.h's rend and dispatch table, made the first
// time it is asked for (agl.mm).
uint32_t guestCGLRecord(Call &c, NSOpenGLContext *context);

// The current resource chain's resource of that type and id, as its file holds it (for a big-endian guest, not the
// host's byte-swapped copy of Apple's own types): false if there is none.
bool resourceBytes(uint32_t type, int16_t id, std::vector<uint8_t> &out);

// Whether the program says it supports high-resolution displays (B32GuestHighResolution, or the wrapper's
// NSHighResolutionCapable when that is missing): it is told the real backing scale. core/appkit/appkit.mm
bool guestHighResolution();

// The program's CoreEndian flipper for a resource type (CoreEndianInstallFlipper with the 'rsrc' domain), run on the
// guest's copy of each such resource a little-endian guest is handed (carbon.mm, carbon_files.mm).
void installResourceFlipper(uint32_t type, uint32_t proc, uint32_t refcon);
// A 'CNTL' resource's control in a Carbon window (one CreateNewWindow or a nib made) as the AppKit view the matching
// Create...Control call makes; 0 for a classic window (carbon_ui.mm).
uint32_t carbonControlFromResource(Call &c, uint32_t window, int top, int left, int bottom, int right,
                                   const std::string &macRomanTitle, bool visible, int value, int minimum, int maximum,
                                   int procID, uint32_t refcon);
bool resourceFlipper(uint32_t type, uint32_t &proc, uint32_t &refcon);
// After TrackControl's click in a classic control ends on a part: kEventControlHit to the control's event target, and
// when nothing handles it and the control has a command ID, kEventCommandProcess (carbon_ui.mm).
// Set when the program reads the current port (GetPort), and cleared before each kEventControlDraw: then it draws through the port.
extern bool portReadInDraw;
// A control that is an AppKit view, for HandleControlClick and TrackControl: the part a press in it has (0 for no such control, -1
// when AppKit has already followed the press), whether a point of its window's content is in it, and its look while pressed.
// The view that HIViewAddSubview put a classic control in (0 for none): its rectangle is then in the view's coordinates. Returns the last.
GuestAddr classicSetParent(GuestAddr control, GuestAddr view);
// A view's top left in its window's content.
bool viewOriginInContent(GuestAddr view, int &top, int &left);
// A dialog whose items are AppKit views (GetNewDialog's), for DialogSelect: whether the window is one, and the item pressed or typed in since
// the last call, 0 for none.
bool isViewDialog(GuestAddr window);
int takeViewDialogHit(GuestAddr window);
int viewControlPart(Call &c, GuestAddr control);
bool viewControlContains(GuestAddr control, int v, int h);
void viewControlPressed(GuestAddr control, bool pressed);
void viewControlReleased(GuestAddr control);  // inside: a control made with autoToggle changes its value
void classicControlHit(Call &c, GuestAddr control, int part);
int paneHitTest(GuestAddr control, int v, int h);  // TestControl on a pane
// MLTE's work in a window whose text object has the focus: a press in it moves the insertion point, and typed text (UTF-16) goes in
// it. False when the window has no such object.
bool mlteClick(Call &c, GuestAddr window);
bool mlteKeys(Call &c, GuestAddr window, const std::vector<uint16_t> &typed);
// A plain MLTE object's text and selection (TXNNewObject's; an HITextView's are its view's). Offsets as the program gives them:
// 0xFFFFFFFF is the selection and 0x7FFFFFFF the end. False, or nil, when the object is not one.
NSString *mlteText(Call &c, GuestAddr object, uint32_t start, uint32_t end);
bool mlteSetText(Call &c, GuestAddr object, uint32_t start, uint32_t end, NSString *text);
bool mlteSelection(Call &c, GuestAddr object, uint32_t &start, uint32_t &end);
bool mlteSelect(Call &c, GuestAddr object, uint32_t start, uint32_t end);
// A Carbon control's reference (GetControlReference, SetControlReference): false when the handle is not one, which
// leaves a classic control's record to classicui.mm. A Carbon control has no record behind its handle (carbon_ui.mm).
bool carbonControlReference(GuestAddr control, uint32_t &refcon);
bool setCarbonControlReference(GuestAddr control, uint32_t refcon);
// MoveControl and SizeControl for a Carbon control (an AppKit view): its frame's top left put at the point, or its size
// made the one given; false when the handle is not one (carbon_ui.mm).
bool moveCarbonControl(GuestAddr control, int h, int v);
bool sizeCarbonControl(GuestAddr control, int width, int height);
// DrawControls for a window's Carbon controls, which have no classic control list: each shown user pane through its
// drawing procedure, and each view that draws with a kEventControlDraw handler of the program's own (carbon_ui.mm).
// Super Nisqually's window, on the update that follows its loading, draws its game's user pane so, and that pane's
// handler makes the picture the game draws each frame into.
void drawCarbonControls(Call &c, GuestAddr window);
// core/audio/qtmusic.mm: a movie's music track ('musi') as a Standard MIDI File, empty when it has none.
std::vector<uint8_t> quickTimeMusicAsMIDI(const std::string &path);
// An overlay window's pixels (premultiplied BGRA, the content's size, transparent at first): false for any other port.
bool overlayPixels(GuestAddr port, void *&pixels, size_t &width, size_t &height);
bool windowIsCompositing(GuestAddr window);  // made with kWindowCompositingAttribute, or changed to it

#ifdef __OBJC__
// The Data Browser (databrowser.mm): its view, from CreateDataBrowserControl's style or a nib's list view.
struct BrowserColumn {
    uint32_t property = 0, type = 0x74657874, flags = 0;     // 'text'
    int minimum = 0, maximum = 0, order = 1, alignment = 0;  // alignment: -1 right, 1 centered
    NSString *title = nil;
};
struct BrowserAbout {
    uint32_t style = 0, selectionFlags = 0;
    uint16_t rowHeight = 0;
    std::vector<BrowserColumn> columns;
};
NSView *makeBrowserView(CGRect frame, const BrowserAbout &about);
// A control in a Carbon window whose view `make` gives, on the main thread (carbon_ui.mm). 0 for no such window.
GuestAddr makeCarbonControl(Call &c, GuestAddr window, NSView *(^make)(void));
NSView *carbonControlView(GuestAddr control);  // nil for a classic control, which has none
NSMenu *carbonMenu(GuestAddr menu);
void carbonOnMainThread(void (^work)(void));
#endif

}  // namespace b32::appkit

}  // namespace b32
