// Carbon's windows, controls, menus and events, rebuilt on AppKit for i386
// games: HIToolbox's UI has no 64-bit version to forward to. Interface Builder's
// Carbon nibs (objects.xib, XML) become NSWindows and NSControls. A WindowRef,
// ControlRef and so on is a small guest block whose address keys a host record.
// Everything here runs on the main thread, as Carbon UI had to.

#include "core/appkit/Drag.h"
#include "core/appkit/Fonts.h"
#include "Carbon.h"
#include "QuickDraw.h"
#include "ClassicUI.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/objc/Dispatch.h"
#include "core/thunks/CTable.h"

#import <AppKit/AppKit.h>
#include <set>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <atomic>
#include <cstring>
#include <deque>
#include <map>
#include <thread>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;
using namespace b32::objc;

namespace {
// The value of a Carbon checkbox or radio button on an NSButton: 0 off, 1 on, 2 mixed, drawn as a dash (HIButtonViews.h).
// AppKit takes the radio buttons in a view with the same action as a group, and setting one on sets the others off, in a program's
// calls too. Carbon's are a group only in a radio group control, and JES Extensifier has two pairs side by side. Each button
// has a selector of its own for the target's same method.
void ownAction(NSButton *button) {
    const char *name = button.action ? sel_getName(button.action) : "";
    if (!*name || !std::strncmp(name, "b32_own_", 8) || !button.target) return;
    Method method = class_getInstanceMethod(object_getClass(button.target), button.action);
    if (!method) return;
    static uint32_t next = 0;
    const SEL own = sel_registerName(("b32_own_" + std::to_string(next++) + "_" + name).c_str());
    class_addMethod(object_getClass(button.target), own, method_getImplementation(method), method_getTypeEncoding(method));
    button.action = own;
}
void showValue(NSButton *button, int32_t value) {
    ownAction(button);
    button.allowsMixedState = value == 2;  // allowed only then, as a click switches between on and off
    button.state = value == 2 ? NSControlStateValueMixed : value ? NSControlStateValueOn : NSControlStateValueOff;
}
int32_t shownValue(NSButton *button) {
    return button.state == NSControlStateValueMixed ? 2 : button.state == NSControlStateValueOn;
}
}  // namespace

namespace {

Bridge &bridge(Call &c) { return c.rt.bridge(); }
id object(Call &c) { return bridge(c).toHost(c.args.ptr()); }
GuestAddr newHandle(Call &c) { return c.heap.calloc(1, 16); }

constexpr int32_t kNoErr = 0, kEventNotHandled = -9874, kEventLoopTimedOut = -9875, kEventParamNotFound = -9870,
                  kControlNotFound = -30584, kBadNib = -10;

constexpr uint32_t fourCC(const char (&s)[5]) {
    return uint32_t(uint8_t(s[0])) << 24 | uint32_t(uint8_t(s[1])) << 16 | uint32_t(uint8_t(s[2])) << 8 | uint8_t(s[3]);
}
uint32_t fourCC(NSString *s) {
    uint32_t v = 0;
    const char *text = s.UTF8String ?: "";
    for (int i = 0; i < 4; i++) v = v << 8 | (text[i] ? uint8_t(text[i]) : ' ');
    return v;
}
constexpr uint32_t kClassCommand = fourCC("cmds"), kClassWindow = fourCC("wind"), kClassKeyboard = fourCC("keyb"),
                   kClassMouse = fourCC("mous"), kClassControl = fourCC("cntl"), kClassApplication = fourCC("appl");
constexpr uint32_t kDirectObject = fourCC("----"), kKeyCodeParam = fourCC("kcod"), kModifiersParam = fourCC("kmod"),
                   kMacCharParam = fourCC("kchr"), kKeyUnicodesParam = fourCC("kuni"), kMouseLocationParam = fourCC("mloc"), kMouseButtonParam = fourCC("mbtn");
constexpr uint32_t kCommandProcess = 1, kWindowClose = 72, kWindowUpdate = 1, kWindowDrawContent = 2;
constexpr uint32_t kKeyDown = 1, kKeyRepeat = 2, kKeyUp = 3, kModifiersChanged = 4;
constexpr uint32_t kMouseDown = 1, kMouseUp = 2, kMouseMoved = 5, kMouseDragged = 6;
constexpr uint32_t kMouseWheelMoved = 10;
constexpr uint32_t kClassTextInput = fourCC("text"), kTextInputUnicodeForKeyEvent = 2;
constexpr uint32_t kTextInputTextParam = fourCC("tstx"), kTextInputKeyEventParam = fourCC("tske");  // kEventParamTextInputSendKeyboardEvent (CarbonEvents.h); "tsky" until 5 Dec 2026
constexpr uint32_t kMouseDeltaParam = fourCC("mdta"), kWindowRefParam = fourCC("wind"), kWindowMouseLocationParam = fourCC("wmou"), kClickCountParam = fourCC("ccnt"),
                   kMouseChordParam = fourCC("chor"), kWheelAxisParam = fourCC("mwax"), kWheelDeltaParam = fourCC("mwdl");
constexpr uint32_t kTypeHIPoint = fourCC("hipt"), kTypeQDPoint = fourCC("QDpt");
constexpr uint32_t kClassAppleEvent = fourCC("eppc");  // kEventClassAppleEvent (CarbonEvents.h)
// HIObject.h: the class of an object's own events, its construct and initialize, and the instance parameter.
constexpr uint32_t kClassHIObject = fourCC("hiob"), kHIObjectConstruct = 1, kHIObjectInitialize = 2,
                   kHIObjectInstanceParam = fourCC("hioi");

enum class Kind { Button, CheckBox, StaticText, EditText, Popup, Box, Separator, Bar, Arrows, Pane, Image, RadioGroup, Slider, Tabs, ScrollBar };

struct Handler {
    GuestAddr function, user, ref;
    std::vector<std::pair<uint32_t, uint32_t>> types;
};
struct Target {
    std::vector<Handler *> handlers;
    GuestAddr parent = 0;  // where an event goes when this target doesn't take it
};
struct CMenu {
    NSMenu *menu;
    GuestAddr handle;
    std::vector<uint32_t> commands;
};
struct CWindow;
struct CControl {
    GuestAddr handle, target;
    id view;
    Kind kind;
    CWindow *window;
    uint32_t signature, command;
    int32_t identifier, minimum, maximum, value;
    GuestAddr action, refcon;
    CMenu *menu;
    GuestAddr drawProc;  // a user pane's drawing procedure (SetControlData's kControlUserPaneDrawProcTag)
    NSView *label = nil;  // a dialog's popup's title, or its tab control's frame: hidden and shown with the control
    bool autoToggles = true;             // a check box's value changes with a press (CreateCheckBoxControl's autoToggle)
    std::vector<CControl *> panes = {};  // a nib's tab control's panes, one for each tab, of which the chosen one shows
    bool holdsControls = false;          // a pane with controls in it, which shows no pixels of its own
    bool ownClass = false;    // made by HIObjectCreate from the program's own class: drawn by its handlers
    std::string hiClass;      // that class's ID
    bool drawQueued = false;  // marked to be drawn (HIViewSetNeedsDisplay), its draw waiting on the main run loop
    // The CGContext its draw events carry, kept while the view covers the same pixels (drawViewWithContext).
    CGContextRef drawContext = nullptr;
    void *drawPixels = nullptr;
    uint32_t features = 0;  // a user pane's, as CreateUserPaneControl was given them
    int references = 1;     // the creator's; CFRetain adds one and CFRelease takes one
};
struct CWindow {
    int references = 1;  // the creator's; RetainWindow and CFRetain add one each, ReleaseWindow and CFRelease take one
    GuestAddr handle, target;
    NSWindow *window;
    NSView *content;
    bool cocoa = false;  // an NSWindow of the program's, whose -windowRef it took: its content view may be another one later (showWindowPixels)
    std::vector<CControl *> controls;
    GuestAddr refcon;
    bool dialog = false;  // a Dialog Manager window: its items are views, not the screen's pixels
    // One of the modal classes, which are in a window group above the documents' (MacWindows.h): shown, it stays in front of the others.
    bool modalClass = false;
    // A window from a nib with controls AppKit draws: the screen's pixels show only in its user panes, the rest is
    // the window's own background under the controls (Nanosaur 2's anaglyph calibration window: a picture in a pane
    // among sliders and text, which the black screen behind it hid).
    bool panesOnly = false;
    uint32_t windowClass = 6;  // CreateNewWindow's WindowClass (MacWindows.h; 6 kDocumentWindowClass), for GetWindowClass
    bool standardHandler = false;  // kWindowStandardHandlerAttribute (1 << 25): the system answers its updates
    bool compositing = false;      // kWindowCompositingAttribute (1 << 19), or a nib's compositing window
    // kOverlayWindowClass (14): transparent but for what its CGContexts draw, which are over these pixels and not the
    // screen's, as windows over one another each have theirs (Tiles' tiles are a window each).
    bool overlay = false;
    std::vector<uint32_t> overlayPixels;
    size_t overlayWidth = 0, overlayHeight = 0;
    NSRect hostFrame = NSZeroRect;  // the frame when last seen to move (windowDidMove:)
    NSRect knownBounds = NSZeroRect;  // the content's bounds the program was last given, for a resize that is not its own
    bool userMoved = false;         // dragged by its title bar since the picture was last shown
    // In full screen (B32_WINDOWED's title bar's button): the frame it had before, where the program still sees it.
    NSRect fullScreenFrom = NSZeroRect;
    // The content's colour (SetWindowContentColor), 0x00RRGGBB, which the window's place is erased to as it shows.
    uint32_t contentColor = 0xFFFFFF;
    bool drawnHidden = false;  // drawn in while hidden (notePortDrawing)
    bool themeBackground = false;  // SetThemeWindowBackground gave it a brush: an update erases to it (drawUpdate)
    // The screen's pixels where it came up, and that place (saveUnder).
    std::vector<uint32_t> under;
    NSRect underAt = NSZeroRect;
};
CWindow *drawingView = nullptr;  // the window one of whose views is drawing (drawViewWithContext)
// The program's desk in a window (B32_WINDOWED): below, before makeNSWindow.
NSPoint guestToCocoa(double h, double v);
NSPoint quartzToGuest(NSPoint quartz);
NSPoint quartzToDesk(NSPoint quartz);
CGFloat screenTop();
extern NSWindow *fullScreenWindow;
extern NSRect fullScreenContentFrom;
void noteWindowMoved(NSWindow *ns);
void noteWindowSized(NSWindow *ns);
struct CEvent {
    uint32_t cls, kind;
    double when;
    std::atomic<int> references{1};  // the creator's; RetainEvent and the event queue add their own
    std::map<uint32_t, std::vector<uint8_t>> params;
    bool passedOn = false;  // a handler gave it to CallNextEventHandler, so the standard handlers behind it have had it
};

std::unordered_map<GuestAddr, Target *> targets;
std::unordered_map<GuestAddr, CWindow *> windows;
// The Window Manager's order of the program's windows, front first, hidden ones keeping their place: AppKit forgets
// a hidden window's place, and ShowWindow and ShowHide put a window back where it was ("ShowWindow does not change
// the front-to-back ordering of windows", Window Manager Reference). Street Cred's Director projector shows its
// screen-sized backdrop after making its stage in front of it, and the backdrop covered the stage.
std::vector<CWindow *> windowOrder;
std::recursive_mutex windowOrderLock;
// Puts a window in the order: in front of all (behind == nullptr, front true), at the back (front false), or just
// behind another.
void placeInOrder(CWindow *w, bool front, CWindow *behind = nullptr) {
    std::lock_guard guard(windowOrderLock);
    std::erase(windowOrder, w);
    if (behind) {
        auto it = std::find(windowOrder.begin(), windowOrder.end(), behind);
        windowOrder.insert(it == windowOrder.end() ? it : it + 1, w);
    } else if (front) {
        // Behind the modal dialogs that show. DiskTracker opens its catalog after its Registration dialog and waits for the dialog.
        auto at = windowOrder.begin();
        if (!w->modalClass)
            while (at != windowOrder.end() && (*at)->modalClass && (*at)->window.visible) ++at;
        windowOrder.insert(at, w);
    } else {
        windowOrder.push_back(w);
    }
}
// Whether one of the program's windows is in front of another: on a higher level (a floating window), or on the same one and
// before it in the order.
bool inFrontOf(CWindow *one, CWindow *other) {
    if (one->window.level != other->window.level) return one->window.level > other->window.level;
    std::lock_guard guard(windowOrderLock);
    for (CWindow *w : windowOrder)
        if (w == one || w == other) return w == one;
    return false;
}
// The nearest window in front of this one in the order that is on the screen, or nullptr: a window shown again goes
// just behind it.
CWindow *visibleInFrontOf(CWindow *w) {
    std::lock_guard guard(windowOrderLock);
    auto it = std::find(windowOrder.begin(), windowOrder.end(), w);
    while (it != windowOrder.begin()) {
        --it;
        if ((*it)->window.visible) return *it;
    }
    return nullptr;
}
// AppKit's part of showing a hidden window at its place: behind the visible window in front of it, or at the front
// and key when none is.
void orderShownWindow(CWindow *w) {
    if (CWindow *above = visibleInFrontOf(w)) [w->window orderWindow:NSWindowBelow relativeTo:above->window.windowNumber];
    else [w->window makeKeyAndOrderFront:nil];
}
std::unordered_map<GuestAddr, CControl *> controls;
std::unordered_map<GuestAddr, CMenu *> menus;
std::map<int16_t, GuestAddr> menusById;  // GetMenu's, GetNewMBar's, InsertMenu's and a nib's menus by MenuID
// The events by handle. A program makes and posts events from any thread, as Carbon let it, and two threads in a plain map at
// the same time corrupted the host's memory (DiskCatalogMaker's scan). An element stays where it is while others come and go,
// so the lock is for finding, adding and removing.
class EventTable {
    using Map = std::unordered_map<GuestAddr, CEvent *>;

public:
    struct Place {
        Map::value_type *element;
        Map::value_type *operator->() const { return element; }
        Map::value_type &operator*() const { return *element; }
        bool operator==(const Place &other) const { return element == other.element; }
        bool operator!=(const Place &other) const { return element != other.element; }
    };
    Place find(GuestAddr handle) {
        std::lock_guard guard(lock_);
        auto it = map_.find(handle);
        return {it == map_.end() ? nullptr : &*it};
    }
    Place end() const { return {nullptr}; }
    size_t count(GuestAddr handle) {
        std::lock_guard guard(lock_);
        return map_.count(handle);
    }
    CEvent *&operator[](GuestAddr handle) {
        std::lock_guard guard(lock_);
        return map_[handle];
    }
    void erase(GuestAddr handle) {
        std::lock_guard guard(lock_);
        map_.erase(handle);
    }

private:
    std::mutex lock_;
    Map map_;
} events;
std::unordered_map<GuestAddr, NSXMLDocument *> nibs;
// Carbon event loop timers: each one's NSTimer (retained), and the block and interval to make another with. A timer
// that doesn't repeat stays a Carbon timer after it fires, and SetEventLoopTimerNextFireTime sets it going again
// (pyglet's Carbon loop: Space Train), where its NSTimer was invalidated and freed by then.
std::unordered_map<GuestAddr, NSTimer *> timers;
std::unordered_map<GuestAddr, void (^)(NSTimer *)> timerBlocks;
std::unordered_map<GuestAddr, double> timerIntervals;
void keepTimer(GuestAddr handle, NSTimer *timer) {
    NSTimer *old = timers[handle];
    timers[handle] = [timer retain];
    [old release];
}
std::unordered_map<void *, CControl *> controlByView;
std::unordered_map<GuestAddr, CControl *> rootViews;  // by window
using b32::appkit::currentPort;  // QuickDraw's, where SetPort and SetGWorld leave it
GuestAddr applicationTarget = 0, dispatcherTarget = 0;

GuestAddr makeTarget(Call &c, GuestAddr parent) {
    GuestAddr handle = newHandle(c);
    auto *target = new Target;
    target->parent = parent;
    targets[handle] = target;
    return handle;
}
GuestAddr appTarget(Call &c) {
    if (!applicationTarget) applicationTarget = makeTarget(c, 0);
    return applicationTarget;
}

// The Cocoa keycode state that GetKeys reports, and the pointer.
uint8_t keyState[16];
void noteKey(unsigned short code, bool down) {
    if (code >= 128) return;
    bool was = (keyState[code >> 3] >> (code & 7)) & 1;
    if (down) keyState[code >> 3] |= 1 << (code & 7);
    else keyState[code >> 3] &= ~(1 << (code & 7));
    if (was != down) b32::appkit::noteHidKey(code, down);
}

GuestAddr makeEvent(Runtime &rt, uint32_t cls, uint32_t kind) {
    GuestAddr handle = rt.heap().calloc(1, 16);
    auto *event = new CEvent;
    event->cls = cls;
    event->kind = kind;
    event->when = NSProcessInfo.processInfo.systemUptime;
    events[handle] = event;
    return handle;
}
// Parameters are kept as the guest will read them back, in its byte order.
void setParamBytes(GuestAddr handle, uint32_t name, const void *bytes, size_t size) {
    auto &slot = events[handle]->params[name];
    slot.assign(static_cast<const uint8_t *>(bytes), static_cast<const uint8_t *>(bytes) + size);
}
template <typename T> void setParam(GuestAddr handle, uint32_t name, T value) {
    T guest = GuestMemory::inGuestOrder(value);
    setParamBytes(handle, name, &guest, sizeof guest);
}
void freeEvent(Runtime &rt, GuestAddr handle) {
    delete events[handle];
    events.erase(handle);
    rt.heap().free(handle);
}
// Drops one reference, and the event with its last.
void releaseEvent(Runtime &rt, GuestAddr handle) {
    auto it = events.find(handle);
    if (it != events.end() && --it->second->references <= 0) freeEvent(rt, handle);
}

// Runs the guest's handlers for an event at `target`, then up its chain (or only `target`'s, with `chain` false).
// B32_TRACE_DISPATCH=1: each event sent, by class and kind, the target it went to and the result.
int32_t dispatchTo(GuestAddr handle, GuestAddr target, bool chain = true) {
    CEvent *event = events[handle];
    Cpu &cpu = Runtime::threadCpu();
    static const bool trace = getenv("B32_TRACE_DISPATCH") != nullptr;
    auto note = [&](GuestAddr at, int32_t result) {
        if (trace)
            log("event '%c%c%c%c' %u to 0x%08x (sent to 0x%08x): %d", char(event->cls >> 24), char(event->cls >> 16),
                char(event->cls >> 8), char(event->cls), event->kind, at, target, result);
        return result;
    };
    for (GuestAddr t = target; t;) {
        auto found = targets.find(t);
        if (found == targets.end()) break;
        std::vector<Handler *> handlers = found->second->handlers;
        for (Handler *h : handlers)
            for (auto [cls, kind] : h->types)
                if (cls == event->cls && kind == event->kind) {
                    // The EventHandlerCallRef: CallNextEventHandler reads nothing from it, but Carbon never passed a
                    // null one, and Torque Game Builder's mouse handler (Go Beryllium!) returns at once on one, so
                    // that no click reached its GUI. A 16-byte guest block stands for it.
                    static const GuestAddr callRef = Bridge::shared()->runtime().heap().calloc(1, 16);
                    int32_t result = int32_t(cpu.call(h->function, {callRef, handle, h->user}));
                    if (result != kEventNotHandled) return note(t, result);
                    break;
                }
        if (!chain) break;
        t = found->second->parent;
    }
    return note(0, kEventNotHandled);
}

void standardQuit(Runtime &rt);
// Where a menu's command goes: to the user focus, which is the front window's focused control, then the window, then the
// application (CarbonEvents.h). DiskCatalogMaker's document window has the handler for most of its menus.
GuestAddr commandTarget();

// A menu's event target (GetMenuEventTarget), with what the menu's events go on to after it. A menu with no handlers has none of its own.
std::unordered_map<GuestAddr, GuestAddr> menuTargets;
GuestAddr menuTargetFor(GuestAddr menu, GuestAddr next) {
    auto it = menuTargets.find(menu);
    if (it == menuTargets.end() || targets[it->second]->handlers.empty()) return next;
    targets[it->second]->parent = next;
    return it->second;
}
// What a pop-up menu's handlers hear as an item is chosen in it: tracking begins (kEventMenuBeginTracking, 1), the item is under the pointer (kEventMenuTargetItem, 6, with its
// number), and tracking ends (kEventMenuEndTracking, 2). The NCH programs act on the last with the number from the one before it (Pitch Perfect's instruments).
void sendMenuTracking(GuestAddr menu, uint16_t item) {
    const GuestAddr target = menuTargetFor(menu, 0);
    if (!target) return;
    Runtime &rt = Bridge::shared()->runtime();
    for (uint32_t kind : {1u, 6u, 2u}) {
        GuestAddr event = makeEvent(rt, fourCC("menu"), kind);
        setParam<uint32_t>(event, kDirectObject, menu);
        if (kind == 6) setParam<uint16_t>(event, fourCC("item"), item);
        dispatchTo(event, target);
        releaseEvent(rt, event);
    }
}
void sendCommand(Runtime &rt, uint32_t command, GuestAddr target, GuestAddr menu = 0, uint16_t item = 0) {
    if (menu) target = menuTargetFor(menu, target);
    GuestAddr event = makeEvent(rt, kClassCommand, kCommandProcess);
    // HICommand: attributes, commandID, menu ref, menu item index.
    uint8_t hc[16] = {};
    const uint32_t commandGuest = GuestMemory::inGuestOrder(command), menuGuest = GuestMemory::inGuestOrder(menu);
    const uint16_t itemGuest = GuestMemory::inGuestOrder(item);
    const uint32_t attributesGuest = GuestMemory::inGuestOrder(menu ? 1u : 0u);  // kHICommandFromMenu
    std::memcpy(hc, &attributesGuest, 4);
    std::memcpy(hc + 4, &commandGuest, 4);
    std::memcpy(hc + 8, &menuGuest, 4);
    std::memcpy(hc + 12, &itemGuest, 2);
    setParamBytes(event, kDirectObject, hc, sizeof hc);
    int32_t result = dispatchTo(event, target);
    releaseEvent(rt, event);
    // Quit that the program's handlers leave alone goes on to the standard application handler (Subway Scramble's
    // DRM wrapper: its Quit button's handler reads the command and leaves it, and the button did nothing).
    if (result == kEventNotHandled && command == 'quit') standardQuit(rt);
}

CControl *controlOf(GuestAddr handle) {
    auto it = controls.find(handle);
    return it == controls.end() ? nullptr : it->second;
}
CWindow *windowOf(GuestAddr handle) {
    auto it = windows.find(handle);
    return it == windows.end() ? nullptr : it->second;
}
Runtime &runtime() { return Bridge::shared()->runtime(); }
bool isToolbarObject(GuestAddr handle);  // a toolbar or toolbar item (the HIToolbar section)
CMenu *menuOf(GuestAddr handle);        // the menus section

}  // namespace

namespace {
// The view a game's full-screen picture is in, and the resolution the game believes the screen has: its
// mouse positions are in that screen's coordinates, wherever the view really is.
NSView *gameView = nil;
NSSize gameSize = NSZeroSize;
// A guest window drawn clear over the full-screen picture (clearIfUnderFullScreen): it stays key, as the guest's
// own window is, so the picture's window doesn't take the keyboard from it.
NSWindow *coveringWindow = nil;
// Retained: the window can close while it is still named here (Unity's configuration window, key when Snowman's Day
// Out made its picture, is closed after), and a closed window then says it isn't visible.
void setCoveringWindow(NSWindow *w) {
    [w retain];
    [coveringWindow release];
    coveringWindow = w;
}
// Set while an event is being pulled for ReceiveNextEvent or WaitNextEvent, which hand it to the guest
// themselves: then the view doesn't also send it to the handlers.
bool handingEventToGuest = false;
void deliverMouse(NSView *view, NSEvent *event, uint32_t kind);
GuestAddr mouseEvent(NSView *view, NSEvent *event, uint32_t kind);
bool clickContent(NSView *view, NSEvent *event, GuestAddr target);
NSView *deepestControlView(NSView *v, NSPoint p);
void deliverKey(NSView *view, NSEvent *event, uint32_t kind);
std::map<GuestAddr, std::vector<uint8_t>> fontStyles;  // a control's ControlFontStyleRec as the program gave it
void showTabPane(CControl *control);
NSSegmentedControl *tabsOf(CControl *control);
}  // namespace

bool postGoAwayClick(NSWindow *window);
extern double lastClassicPull;
// A window that comes to the front or leaves it, for WaitNextEvent: an activate event (what 8, the window its message, activeFlag 1 in the modifiers when it is active),
// unless a Carbon handler took kEventWindowActivated. PowerPlant makes the window its target from it, and VISE X's menus stayed dim with none. AppKit tells of
// the new window first, and a Mac of the window before.
std::deque<std::pair<GuestAddr, bool>> activations;
std::map<GuestAddr, bool> activationTold;
void queueActivation(GuestAddr window, bool active) {
    std::erase_if(activations, [&](auto &a) { return a.first == window; });
    if (activationTold[window] == active) return;
    auto at = activations.end();
    while (!active && at != activations.begin() && std::prev(at)->second) --at;
    activations.insert(at, {window, active});
}
// AppKit sends a control's action and a window's close here.
static bool isPictureWindow(NSWindow *window);
@interface B32CarbonResponder : NSObject <NSWindowDelegate>
@end
static void userRaised(NSWindow *ns);
@implementation B32CarbonResponder
- (void)fire:(id)sender {
    auto it = controlByView.find(sender);
    if (it == controlByView.end()) return;
    CControl *control = it->second;
    if (control->kind == Kind::Tabs) {
        control->value = int32_t(tabsOf(control).selectedSegment) + 1;
        showTabPane(control);
    }
    if (control->kind == Kind::Popup && control->menu) sendMenuTracking(control->menu->handle, uint16_t(((NSPopUpButton *)control->view).indexOfSelectedItem + 1));
    if (!controlByView.count(sender)) return;
    if (control->action) Runtime::threadCpu().call(control->action, {control->handle, 0});
    // kEventControlHit to the control (and on to its window and the application), as the Control Manager sends it when a
    // click ends on a control, the part a push button's (10, kControlButtonPart), a check box's (11) or 1; then the
    // command when nothing handled the hit. Freeverse's registration window (FreeRegLib, Kill Monty) acts on its buttons
    // only from the hit: its Purchase Later did nothing.
    int16_t part = control->kind == Kind::Button ? 10 : control->kind == Kind::CheckBox ? 11 : 1;
    GuestAddr event = makeEvent(runtime(), kClassControl, 1);
    setParam<uint32_t>(event, kDirectObject, control->handle);
    setParam<int16_t>(event, fourCC("cprt"), part);
    setParam<uint32_t>(event, kModifiersParam, 0);
    int32_t result = dispatchTo(event, control->target);
    releaseEvent(runtime(), event);
    if (result == kEventNotHandled && control->command) sendCommand(runtime(), control->command, control->target);
}
// A radio button of a radio group: the group is the control (its value the button's number, from 1).
- (void)radioFired:(NSButton *)sender {
    for (NSButton *other in sender.superview.subviews)
        if ([other isKindOfClass:[NSButton class]] && other != sender) other.state = NSControlStateValueOff;
    sender.state = NSControlStateValueOn;
    [self fire:sender.superview];
}
- (void)menuFired:(NSMenuItem *)item {
    // With the menu and the item's number in it: Angband's New, Open and Import have one command, and it goes by the number.
    GuestAddr from = 0;
    for (auto &[handle, menu] : menus)
        if (menu->menu == item.menu) from = handle;
    sendCommand(runtime(), uint32_t(item.tag), commandTarget(), from, from ? uint16_t([item.menu indexOfItem:item] + 1) : 0);
}
- (BOOL)windowShouldClose:(NSWindow *)sender {
    for (auto &[handle, window] : windows)
        if (window->window == sender) {
            GuestAddr event = makeEvent(runtime(), kClassWindow, kWindowClose);
            setParam<uint32_t>(event, kDirectObject, handle);
            int32_t result = dispatchTo(event, window->target);
            releaseEvent(runtime(), event);
            // A program that reads classic events (WaitNextEvent) and has no handler for the close gets the click as a
            // Mac gave it: a mouse-down where FindWindow answers inGoAway, and the window is the program's to close.
            // AppKit closed it at once, and the program never knew (Subway Scramble's projector: each click hid one of
            // its windows and showed the next, 8 December 2026).
            if (result == kEventNotHandled && postGoAwayClick(sender)) return NO;
            return result == kEventNotHandled;
        }
    return YES;
}
// kEventWindowActivated (5) and kEventWindowDeactivated (6) to the window's handlers as it becomes or stops being the
// key window. Lazarus keeps its forms' and application's active state from them, and Game Maker 7's runner (built with
// Lazarus) freezes its game while the application isn't active.
- (void)sendActivation:(NSNotification *)note kind:(uint32_t)kind {
    static const bool trace = getenv("B32_TRACE_EVENTS") != nullptr;
    if (trace) log("window '%s' %s", ((NSWindow *)note.object).title.UTF8String, kind == 5 ? "activated" : "deactivated");
    for (auto &[handle, window] : windows)
        if (window->window == note.object) {
            GuestAddr event = makeEvent(runtime(), kClassWindow, kind);
            setParam<uint32_t>(event, kDirectObject, handle);
            const int32_t result = dispatchTo(event, window->target);
            releaseEvent(runtime(), event);
            if (result == kEventNotHandled && windows.count(handle) && !window->standardHandler) queueActivation(handle, kind == 5);
            return;
        }
}
- (void)windowDidMove:(NSNotification *)note { noteWindowMoved(note.object); }
// Full screen (a window's picture in B32_WINDOWED): the program's window stays where it was on its desk; the picture is
// scaled to the screen and the mouse back to the picture (quartzToGuest).
- (void)windowWillEnterFullScreen:(NSNotification *)note {
    for (auto &[handle, w] : windows)
        if (w->window == note.object) {
            w->fullScreenFrom = w->window.frame;
            NSRect content = [w->window contentRectForFrameRect:w->window.frame];
            fullScreenContentFrom = NSMakeRect(content.origin.x, screenTop() - NSMaxY(content), content.size.width, content.size.height);
            fullScreenWindow = w->window;
            log("full screen: window 0x%08x's %gx%g picture scaled to the screen", handle, content.size.width, content.size.height);
        }
}
- (void)windowDidEnterFullScreen:(NSNotification *)note { [self showAgain:note.object]; }
- (void)windowDidResize:(NSNotification *)note {
    if (note.object == fullScreenWindow) return [self showAgain:note.object];
    noteWindowSized(note.object);
}
- (void)windowDidExitFullScreen:(NSNotification *)note {
    for (auto &[handle, w] : windows)
        if (w->window == note.object && !NSIsEmptyRect(w->fullScreenFrom)) {
            // Back where it was; if not, the desk follows as for a drag.
            w->hostFrame = w->fullScreenFrom;
            w->fullScreenFrom = NSZeroRect;
            if (fullScreenWindow == w->window) fullScreenWindow = nil;
            w->content.layer.backgroundColor = nil;
            noteWindowMoved(w->window);
            [self showAgain:w->window];
        }
}
- (void)showAgain:(NSWindow *)ns {
    for (auto &[handle, w] : windows)
        if (w->window == ns) {
            w->content.layer.contentsGravity = (ns.styleMask & NSWindowStyleMaskFullScreen) ? kCAGravityResizeAspect : kCAGravityResize;
            if (ns.styleMask & NSWindowStyleMaskFullScreen) w->content.layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        }
}
- (void)windowDidBecomeKey:(NSNotification *)note {
    userRaised(note.object);
    [self sendActivation:note kind:5];
    // B32_FULL_SCREEN=1 (or B32FullScreen in the app's Info.plist) with B32_WINDOWED: the first picture window with a
    // full-screen button to become key goes to full screen, as its green button takes it.
    static bool fullScreenAsked = getenv("B32_FULL_SCREEN") || [[NSBundle.mainBundle objectForInfoDictionaryKey:@"B32FullScreen"] boolValue];
    NSWindow *ns = note.object;
    if (fullScreenAsked && (ns.collectionBehavior & NSWindowCollectionBehaviorFullScreenPrimary) && !(ns.styleMask & NSWindowStyleMaskFullScreen)) {
        fullScreenAsked = false;
        dispatch_async(dispatch_get_main_queue(), ^{ [ns toggleFullScreen:nil]; });
    }
}
- (void)windowDidResignKey:(NSNotification *)note {
    // The full-screen picture's window is made here and became key. On a Mac aglSetFullScreen left the program's window
    // active under the picture. Amelie's Cafe stops its loading while its window is deactivated, and stayed black.
    if (isPictureWindow(NSApp.keyWindow)) return;
    // In a test run's background application (B32_ASSUME_ACTIVE) only another window of the program ends it, not the
    // application's moment in front at its start (Blender's editor hears nothing in a window it counts as inactive).
    static const bool assume = getenv("B32_ASSUME_ACTIVE") != nullptr;
    if (assume) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (NSApp.keyWindow && NSApp.keyWindow != note.object) [self sendActivation:note kind:6];
        });
        return;
    }
    [self sendActivation:note kind:6];
}
@end

// A borderless window refuses the keyboard unless it says otherwise, and a full-screen game needs it.
@interface B32GameWindow : NSWindow
@end
@implementation B32GameWindow
// Not while a guest window lies clear over the picture: a click on the picture would make this window key, the guest's
// would resign and be told it was deactivated, and Peggle Deluxe then ignored every click after the first.
- (BOOL)canBecomeKeyWindow { return !(coveringWindow && coveringWindow.visible); }
- (BOOL)canBecomeMainWindow { return !(coveringWindow && coveringWindow.visible); }
@end
static bool isPictureWindow(NSWindow *window) { return [window isKindOfClass:[B32GameWindow class]]; }

// A Carbon window. AppKit gives the keyboard to a borderless window only when the window accepts it, and a Carbon one
// took it whatever its frame: one with a text field to type in accepts it (Addition's box for the player's name).
namespace b32::appkit {
bool programMovesWindow();  // while MoveWindow, SetWindowBounds and the like are under way
}
@interface B32CarbonWindow : NSWindow
@end
static void noteFirstResponder(NSWindow *window);
@implementation B32CarbonWindow
// AppKit moves a window with a title bar back below the menu bar, also when the program moved it. Outside every screen it is left where the
// program put it, as the Window Manager left it: old programs hide a window so (Listen's Done moves its Setup to 1000 points above the screen).
// The window stays there until the program moves it, as AppKit asks again when the windows' order changes.
- (NSRect)constrainFrameRect:(NSRect)frame toScreen:(NSScreen *)screen {
    static const char kOutside = 0;
    if (b32::appkit::programMovesWindow()) {
        bool seen = false;
        for (NSScreen *each in NSScreen.screens) seen = seen || NSIntersectsRect(each.frame, frame);
        objc_setAssociatedObject(self, &kOutside, seen ? nil : @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return objc_getAssociatedObject(self, &kOutside) ? frame : [super constrainFrameRect:frame toScreen:screen];
}
static bool hasField(NSView *view) {
    if (view.hidden) return false;
    if ([view isKindOfClass:[NSTextField class]] && ((NSTextField *)view).editable && ((NSTextField *)view).enabled) return true;
    if ([view isKindOfClass:[NSTextView class]] && ((NSTextView *)view).editable) return true;
    for (NSView *each in view.subviews)
        if (hasField(each)) return true;
    return false;
}
- (BOOL)canBecomeKeyWindow { return super.canBecomeKeyWindow || hasField(self.contentView); }
- (BOOL)makeFirstResponder:(NSResponder *)responder {
    const BOOL made = [super makeFirstResponder:responder];
    if (made) noteFirstResponder(self);
    return made;
}
@end

// A dialog's picture item with parts it leaves clear: clicks go to what is under it.
@interface B32ClearPicture : NSImageView
@end
@implementation B32ClearPicture
- (NSView *)hitTest:(NSPoint)point {
    return nil;
}
@end

// An HIView a program made of its own class (HIObjectCreate): drawn by its handlers, in the flipped coordinates
// HIViews have; mouse events go on to the content view, which hands them to the handlers.
@interface B32HIObjectView : NSView
@end
// CreateScrollBarControl in a compositing window (classicui.mm has the one drawn with QuickDraw, which such a window never shows): an NSScroller. Its action routine
// has the part pressed (Controls.h): kControlIndicatorPart 129 as the thumb moves, with the value already new, and kControlPageUpPart 22 or kControlPageDownPart 23,
// for which the program changes the value. Without a routine the bar changes it itself.
@interface B32CarbonScroller : NSScroller
+ (B32CarbonScroller *)scrollerWithFrame:(NSRect)frame;
@end
// The views in a view laid out after its size changed, by the settings of HIViewSetLayoutInfo.
void layoutAfterResize(NSView *holder, NSSize old);
static void queueMoved(NSView *view, NSRect before);
@implementation B32HIObjectView
- (BOOL)isFlipped { return YES; }
// Its pixels are the window's: where it was and where it is are drawn again however it is moved, by a call of the program's or by the view around it.
- (void)setFrameOrigin:(NSPoint)origin {
    const NSRect before = self.frame;
    [super setFrameOrigin:origin];
    if (!NSEqualPoints(before.origin, origin)) queueMoved(self, before);
}
- (void)setFrameSize:(NSSize)size {
    const NSRect before = self.frame;
    [super setFrameSize:size];
    if (!NSEqualSizes(before.size, size)) queueMoved(self, before);
}
- (void)resizeSubviewsWithOldSize:(NSSize)old {
    [super resizeSubviewsWithOldSize:old];
    layoutAfterResize(self, old);
}
@end

@interface B32CarbonContent : NSView
@end
// A view of a Carbon window with no drawing or clicks of its own. Its clicks go to the window's content view, which gives the
// program its mouse events. The next responder of a plain NSView is the view around it, and in Gridlock (wxWidgets) that is a
// text field for its box, where AppKit began to edit the text and kept every event until the release.
// A static text control: one line where it has the height of one, and wrapped where it has more. The NCH programs make theirs 18 points high, off to the
// side, and give each its height afterwards.
@interface B32StaticText : NSTextField
@end
@implementation B32StaticText
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    const BOOL one = size.height < 2 * (self.font.ascender - self.font.descender);
    if (self.usesSingleLineMode == one) return;
    self.usesSingleLineMode = one;
    self.needsDisplay = YES;
}
@end
@interface B32CarbonPane : NSView
@end
@implementation B32CarbonPane
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (NSResponder *)clickTaker {
    NSView *content = self.window.contentView;
    return [content isKindOfClass:[B32CarbonContent class]] && content != self ? content : self.nextResponder;
}
- (void)mouseDown:(NSEvent *)event { [self.clickTaker mouseDown:event]; }
- (void)mouseUp:(NSEvent *)event { [self.clickTaker mouseUp:event]; }
- (void)mouseDragged:(NSEvent *)event { [self.clickTaker mouseDragged:event]; }
- (void)rightMouseDown:(NSEvent *)event { [self.clickTaker rightMouseDown:event]; }
- (void)rightMouseUp:(NSEvent *)event { [self.clickTaker rightMouseUp:event]; }
- (void)rightMouseDragged:(NSEvent *)event { [self.clickTaker rightMouseDragged:event]; }
- (void)otherMouseDown:(NSEvent *)event { [self.clickTaker otherMouseDown:event]; }
- (void)otherMouseUp:(NSEvent *)event { [self.clickTaker otherMouseUp:event]; }
- (void)otherMouseDragged:(NSEvent *)event { [self.clickTaker otherMouseDragged:event]; }
@end
// A pane of CreateUserPaneControl's: the views put in it count from its top left, as an HIView's do.
@interface B32CarbonUserPane : B32CarbonPane
@end
@implementation B32CarbonUserPane
- (BOOL)isFlipped { return YES; }
- (void)resizeSubviewsWithOldSize:(NSSize)old {
    [super resizeSubviewsWithOldSize:old];
    layoutAfterResize(self, old);
}
@end
// A group box of a compositing window's nib with its controls in it: the box is behind them, in a view that moves with them (JES
// Deinterlacer puts whole groups of one window in another).
@interface B32CarbonGroup : B32CarbonUserPane {
@public
    NSBox *box;
}
- (instancetype)initWithFrame:(NSRect)frame title:(NSString *)title;
@property (nonatomic, copy) NSString *title;
@end
@implementation B32CarbonGroup
- (instancetype)initWithFrame:(NSRect)frame title:(NSString *)title {
    if ((self = [super initWithFrame:frame])) {
        box = [[NSBox alloc] initWithFrame:self.bounds];
        box.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        self.title = title;
        [self addSubview:box];
        [box release];
    }
    return self;
}
- (NSString *)title { return box.title; }
- (void)setTitle:(NSString *)title {
    box.title = title ?: @"";
    box.titlePosition = title.length ? NSAtTop : NSNoTitle;
}
@end
namespace {
B32CarbonResponder *responder();
}  // namespace
// A tab control of CreateTabsControl's in a compositing window: a view of the control's size with the row of tabs across its top and a box from the row's middle down. The
// program puts the pages in it (wxWidgets' notebooks). In pgAdmin the row had the whole size, and it was drawn half way down.
@interface B32CarbonTabs : B32CarbonPane {
@public
    NSSegmentedControl *tabs;
    NSBox *box;
}
- (void)place;
@end
@implementation B32CarbonTabs
- (BOOL)isFlipped { return YES; }
- (void)place {
    [tabs sizeToFit];
    const NSSize whole = self.bounds.size, size = tabs.frame.size;
    tabs.frame = NSMakeRect((whole.width - size.width) / 2, 0, size.width, size.height);
    box.frame = NSMakeRect(0, 11, whole.width, std::max<CGFloat>(whole.height - 11, 0));
}
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    [self place];
}
- (void)chosen:(id)sender { [(id)responder() performSelector:@selector(fire:) withObject:self]; }
@end
namespace {
NSSegmentedControl *tabsOf(CControl *control) {
    id view = control->view;
    return [view isKindOfClass:B32CarbonTabs.class] ? ((B32CarbonTabs *)view)->tabs : [view isKindOfClass:NSSegmentedControl.class] ? (NSSegmentedControl *)view : nil;
}
}  // namespace
namespace b32::appkit {
NSView *carbonPane(NSRect frame) { return [[B32CarbonPane alloc] initWithFrame:frame]; }
}  // namespace b32::appkit
@implementation B32CarbonContent
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)isFlipped { return YES; }
- (void)resizeSubviewsWithOldSize:(NSSize)old {
    [super resizeSubviewsWithOldSize:old];
    layoutAfterResize(self, old);
}
- (BOOL)acceptsFirstResponder { return YES; }
// A click in a window that isn't key (the full-screen picture's, under a guest window drawn clear) is a click.
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
// Keys are tracked at the queue for GetKeys; here they go to the handlers of a guest that has an event
// loop run rather than pulling events itself. No beep either way.
- (void)keyDown:(NSEvent *)event { deliverKey(self, event, event.isARepeat ? kKeyRepeat : kKeyDown); }
- (void)keyUp:(NSEvent *)event { deliverKey(self, event, kKeyUp); }
// A modifier key alone is kEventRawKeyModifiersChanged: ClanLib turns its modifiers into key presses (MindWall's
// menu selects with "control").
- (void)flagsChanged:(NSEvent *)event { deliverKey(self, event, kModifiersChanged); }
- (void)mouseDown:(NSEvent *)event { deliverMouse(self, event, kMouseDown); }
- (void)mouseUp:(NSEvent *)event { deliverMouse(self, event, kMouseUp); }
- (void)rightMouseDown:(NSEvent *)event { deliverMouse(self, event, kMouseDown); }
- (void)rightMouseUp:(NSEvent *)event { deliverMouse(self, event, kMouseUp); }
- (void)otherMouseDown:(NSEvent *)event { deliverMouse(self, event, kMouseDown); }
- (void)otherMouseUp:(NSEvent *)event { deliverMouse(self, event, kMouseUp); }
- (void)mouseMoved:(NSEvent *)event { deliverMouse(self, event, kMouseMoved); }
- (void)mouseDragged:(NSEvent *)event { deliverMouse(self, event, kMouseDragged); }
- (void)rightMouseDragged:(NSEvent *)event { deliverMouse(self, event, kMouseDragged); }
- (void)otherMouseDragged:(NSEvent *)event { deliverMouse(self, event, kMouseDragged); }
- (void)scrollWheel:(NSEvent *)event { deliverMouse(self, event, kMouseWheelMoved); }
@end

namespace {
B32CarbonResponder *responder() {
    static B32CarbonResponder *shared = [[B32CarbonResponder alloc] init];
    return shared;
}

// --- nibs ------------------------------------------------------------------------------

NSString *childText(NSXMLElement *e, NSString *name) {
    for (NSXMLElement *c in e.children)
        if ([c isKindOfClass:[NSXMLElement class]] && [[c attributeForName:@"name"].stringValue isEqualToString:name]) return c.stringValue;
    return nil;
}
NSXMLElement *child(NSXMLElement *e, NSString *name) {
    for (NSXMLElement *c in e.children)
        if ([c isKindOfClass:[NSXMLElement class]] && [[c attributeForName:@"name"].stringValue isEqualToString:name]) return c;
    return nil;
}
NSXMLElement *objectWithId(NSXMLDocument *doc, NSString *identifier) {
    NSArray *found = [doc nodesForXPath:[NSString stringWithFormat:@"//object[@id='%@']", identifier] error:nil];
    return found.firstObject;
}
// A reference element leads to the object it names.
NSXMLElement *resolve(NSXMLDocument *doc, NSXMLElement *e) {
    if ([e.name isEqualToString:@"reference"]) return objectWithId(doc, [e attributeForName:@"idRef"].stringValue);
    return e;
}
NSXMLElement *namedObject(NSXMLDocument *doc, NSString *name) {
    NSArray *table = [doc nodesForXPath:@"//dictionary[@name='nameTable']/*" error:nil];
    for (NSUInteger i = 0; i + 1 < table.count; i += 2)
        if ([[table[i] stringValue] isEqualToString:name]) return resolve(doc, table[i + 1]);
    return nil;
}
// "top left bottom right".
NSRect rectOf(NSString *text) {
    NSArray<NSString *> *p = [text componentsSeparatedByString:@" "];
    if (p.count < 4) return NSZeroRect;
    CGFloat t = p[0].doubleValue, l = p[1].doubleValue, b = p[2].doubleValue, r = p[3].doubleValue;
    return NSMakeRect(l, t, r - l, b - t);
}

CMenu *appMenu(Runtime &rt);
void readyMenu(NSMenu *menu);
void runOnMainThread(void (^work)(void));
// A nib's Apple menu is the application menu: its items come first, and after them the standard ones it has none of (Preferences, Hide,
// Quit), as Carbon added them. DiskCatalogMaker's and MovieDek's menus ended after About.
void joinAppleMenu(Call &c, CMenu *apple) {
    CMenu *standard = appMenu(c.rt);
    if (standard->menu == apple->menu) return;
    NSMenu *into = standard->menu;
    runOnMainThread(^{
        if (NSMenu *bar = into.supermenu)
            for (NSMenuItem *item in bar.itemArray)
                if (item.submenu == into) item.submenu = nil;
        NSArray<NSMenuItem *> *items = [[apple->menu.itemArray copy] autorelease];
        for (NSMenuItem *item in items)
            for (NSMenuItem *old in [[into.itemArray copy] autorelease])
                if (item.tag && old.tag == item.tag) [into removeItem:old];
        if (items.lastObject.isSeparatorItem && into.numberOfItems && [into itemAtIndex:0].isSeparatorItem) [into removeItemAtIndex:0];
        NSInteger at = 0;
        for (NSMenuItem *item in items) {
            [[item retain] autorelease];
            [apple->menu removeItem:item];
            [into insertItem:item atIndex:at++];
        }
        into.title = apple->menu.title;
        readyMenu(into);
    });
    apple->menu = into;
}
CMenu *buildMenu(Call &c, NSXMLDocument *doc, NSXMLElement *e) {
    auto *menu = new CMenu;
    menu->handle = newHandle(c);
    menu->menu = [[NSMenu alloc] initWithTitle:childText(e, @"title") ?: @""];
    menu->menu.autoenablesItems = NO;
    menus[menu->handle] = menu;
    // A nib's menu with a menuID is found by GetMenuHandle as InsertMenu's is (Subway Scramble's DRM wrapper reads
    // its Apple menu, 15, for the About item's text).
    if (NSString *menuID = childText(e, @"menuID")) menusById[int16_t(menuID.intValue)] = menu->handle;
    for (NSXMLElement *raw in child(e, @"items").children) {
        NSXMLElement *itemElement = resolve(doc, raw);
        if ([[childText(itemElement, @"separator") uppercaseString] isEqualToString:@"TRUE"]) {
            [menu->menu addItem:NSMenuItem.separatorItem];
            continue;
        }
        NSString *title = childText(itemElement, @"title") ?: @"";
        NSString *key = [[childText(itemElement, @"keyEquivalent") lowercaseString] stringByReplacingOccurrencesOfString:@"\uE01B" withString:@"\e"] ?: @"";
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:@selector(menuFired:) keyEquivalent:key];
        item.target = responder();
        NSString *command = childText(itemElement, @"command");
        if (command) item.tag = NSInteger(fourCC(command));
        item.enabled = ![[childText(itemElement, @"disabled") uppercaseString] isEqualToString:@"TRUE"];
        if ([[childText(itemElement, @"checked") uppercaseString] isEqualToString:@"TRUE"]) item.state = NSControlStateValueOn;
        if (NSXMLElement *sub = child(itemElement, @"submenu")) {
            CMenu *submenu = buildMenu(c, doc, resolve(doc, sub));
            item.submenu = submenu->menu;
            item.action = nil;
        }
        [menu->menu addItem:item];
    }
    if ([childText(e, @"name") isEqualToString:@"_NSAppleMenu"]) joinAppleMenu(c, menu);
    return menu;
}

void addControl(Call &c, NSXMLDocument *doc, NSXMLElement *e, CWindow *window, NSPoint origin, bool compositing, NSView *into);
NSView *nibTextView(Call &c, CControl *control, NSRect frame);
NSView *nibScrollView(NSRect frame);
// The control made for each of a nib's objects, by its number in the file, while a window is made from it.
std::map<std::string, CControl *> nibControls;

void addSubviews(Call &c, NSXMLDocument *doc, NSXMLElement *parent, CWindow *window, NSPoint origin, bool compositing, NSView *into) {
    NSXMLElement *subviews = child(parent, @"subviews");
    if (!subviews) return;
    for (NSXMLElement *raw in subviews.children)
        if ([raw isKindOfClass:[NSXMLElement class]]) addControl(c, doc, resolve(doc, raw), window, origin, compositing, into);
}
NSArray<NSXMLElement *> *elementsOf(NSXMLElement *e) {
    NSMutableArray<NSXMLElement *> *found = [NSMutableArray array];
    for (NSXMLNode *node in e.children)
        if ([node isKindOfClass:[NSXMLElement class]]) [found addObject:(NSXMLElement *)node];
    return found;
}
bool isTrue(NSXMLElement *e, NSString *key) { return [[childText(e, key) uppercaseString] isEqualToString:@"TRUE"]; }
// A tab control's pane for the tab chosen, and the others hidden.
void showTabPane(CControl *control) {
    for (size_t i = 0; i < control->panes.size(); i++)
        if (control->panes[i]) ((NSView *)control->panes[i]->view).hidden = int32_t(i + 1) != control->value;
}
NSView *pictureItemView(Call &c, const uint8_t *data, NSRect rect);
void setButtonContent(Call &c, CControl *control, GuestAddr info);
// The picture a nib gives a control (contentType, as ControlDefinitions.h's ControlContentType, with contentResID): an icon by its
// creator and type (132), or the resource 'icns' (1), 'cicn' (2) or 'PICT' (3).
NSImage *nibPicture(Call &c, NSXMLElement *e, int type, NSRect frame) {
    const int resource = [childText(e, @"contentResID") intValue];
    if (type == 132) {
        const uint32_t creator = uint32_t([childText(e, @"creator") ?: childText(e, @"iconCreator") longLongValue]);
        const uint32_t kind = uint32_t([childText(e, @"iconType") ?: childText(e, @"contentResID") longLongValue]);
        if (!kind) return nil;
        const GuestAddr out = c.heap.calloc(1, 4);
        c.cpu.call(c.rt.thunks().stubFor("_GetIconRef"), {uint32_t(-32768), creator, kind, out});
        const GuestAddr icon = c.mem.read<uint32_t>(out);
        c.heap.free(out);
        return b32::appkit::iconImageSized(icon, std::clamp<double>(std::min(frame.size.width, frame.size.height), 12, 128));
    }
    if (type == 1) {
        std::vector<uint8_t> bytes;
        if (b32::appkit::resourceBytes('icns', int16_t(resource), bytes))
            return [[[NSImage alloc] initWithData:[NSData dataWithBytes:bytes.data() length:bytes.size()]] autorelease];
    }
    if (type == 2) {
        const GuestAddr icon = GuestAddr(c.cpu.call(c.rt.thunks().stubFor("_GetCIcon"), {uint32_t(resource & 0xffff)}));
        NSImage *picture = icon ? b32::appkit::iconPicture(c, icon) : nil;
        if (icon) c.cpu.call(c.rt.thunks().stubFor("_DisposeCIcon"), {icon});
        return picture;
    }
    if (type == 3) {
        const uint8_t data[2] = {uint8_t(resource >> 8), uint8_t(resource)};
        NSView *view = pictureItemView(c, data, frame);
        return [view isKindOfClass:NSImageView.class] ? ((NSImageView *)view).image : nil;
    }
    return nil;
}
// A clock control's date as the LongDateRec (DateTimeUtils.h) that its data tag 'date' has: fourteen shorts, the era, the year, month,
// day, hour, minute and second, the day of the week (Sunday 1), the day and week of the year, and after noon.
void writeLongDate(Call &c, GuestAddr out, NSDate *date) {
    NSCalendar *calendar = NSCalendar.currentCalendar;
    NSDateComponents *d = [calendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay | NSCalendarUnitHour | NSCalendarUnitMinute |
                                               NSCalendarUnitSecond | NSCalendarUnitWeekday | NSCalendarUnitWeekOfYear fromDate:date];
    const int16_t dayOfYear = int16_t([calendar ordinalityOfUnit:NSCalendarUnitDay inUnit:NSCalendarUnitYear forDate:date]);
    const int16_t fields[14] = {0, int16_t(d.year), int16_t(d.month), int16_t(d.day), int16_t(d.hour), int16_t(d.minute), int16_t(d.second), int16_t(d.weekday),
                                dayOfYear, int16_t(d.weekOfYear), int16_t(d.hour >= 12), 0, 0, 0};
    c.mem.writeArray<int16_t>(out, fields, 14);
}
NSDate *readLongDate(Call &c, GuestAddr from) {
    NSDateComponents *d = [[[NSDateComponents alloc] init] autorelease];
    auto field = [&](uint32_t i) { return NSInteger(c.mem.read<int16_t>(from + i * 2)); };
    d.year = field(1), d.month = field(2), d.day = field(3), d.hour = field(4), d.minute = field(5), d.second = field(6);
    return [NSCalendar.currentCalendar dateFromComponents:d];
}
// A bevel button's title is in the small system font and goes on to more lines. One line cut the titles of the NCH programs' large buttons ("Encr...").
void bevelTitle(NSButton *button) {
    button.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    [button.cell setWraps:YES];
    [button.cell setLineBreakMode:NSLineBreakByWordWrapping];
}
// The font a little smaller, down to 8.5 points, where the longest word is wider than the picture leaves room for ("Decrypt" in Meo broke after "Decry").
void fitBevelTitle(NSButton *button) {
    if (!button.title.length || ![button.cell wraps]) return;
    const CGFloat room = button.frame.size.width - (button.image ? std::min(button.image.size.width, button.frame.size.height - 8) : 0) - 20;
    CGFloat widest = 0;
    for (NSString *word in [button.title componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet])
        widest = std::max(widest, [word sizeWithAttributes:@{NSFontAttributeName : button.font}].width);
    if (room <= 0 || widest <= room) return;
    button.font = [NSFont fontWithDescriptor:button.font.fontDescriptor size:std::max(8.5, std::floor(button.font.pointSize * room / widest * 2) / 2)];
}
// The controls below are those addControl has no longer code for: a view for the class, or nil. MovieDek's Preferences button and its
// arrows were black places, and its hidden ones showed.
NSView *simpleNibView(Call &c, NSXMLElement *e, NSString *cls, NSRect frame, NSString *title, CControl *control) {
    const int type = [childText(e, @"contentType") intValue];
    if ([cls isEqualToString:@"IBCarbonBevelButton"] || [cls isEqualToString:@"IBCarbonRoundButton"]) {
        control->kind = Kind::Button;
        const bool round = [cls isEqualToString:@"IBCarbonRoundButton"];
        NSButton *button = [NSButton buttonWithTitle:round ? @"" : title ?: @"" target:responder() action:@selector(fire:)];
        button.bezelStyle = round ? NSBezelStyleCircular : isTrue(e, @"rounded") ? NSBezelStyleFlexiblePush : NSBezelStyleSmallSquare;
        if (!round) bevelTitle(button);
        button.frame = frame;
        if (NSImage *picture = type ? nibPicture(c, e, type, NSInsetRect(frame, 4, 4)) : nil) {
            button.image = picture;
            button.imageScaling = NSImageScaleProportionallyDown;
            button.imagePosition = button.title.length ? NSImageLeft : NSImageOnly;
            fitBevelTitle(button);
        }
        return button;
    }
    if ([cls isEqualToString:@"IBCarbonPicture"] || [cls isEqualToString:@"IBCarbonIcon"]) {
        control->kind = Kind::Image;
        NSImageView *view = [[[NSImageView alloc] initWithFrame:frame] autorelease];
        view.image = nibPicture(c, e, [cls isEqualToString:@"IBCarbonPicture"] ? 3 : type, frame);
        view.imageScaling = [cls isEqualToString:@"IBCarbonPicture"] ? NSImageScaleAxesIndependently : NSImageScaleProportionallyUpOrDown;
        return view;
    }
    if ([cls isEqualToString:@"IBCarbonImageWell"]) {
        control->kind = Kind::Image;
        NSImageView *view = [[[NSImageView alloc] initWithFrame:frame] autorelease];
        view.imageFrameStyle = NSImageFrameGrayBezel;
        view.imageScaling = NSImageScaleProportionallyDown;
        if (type) view.image = nibPicture(c, e, type, frame);
        return view;
    }
    if ([cls isEqualToString:@"IBCarbonRadioButton"] || [cls isEqualToString:@"IBCarbonTriangle"]) {
        control->kind = Kind::CheckBox;
        const bool triangle = [cls isEqualToString:@"IBCarbonTriangle"];
        if (childText(e, @"initialState")) control->value = [childText(e, @"initialState") intValue] != 0;
        if (childText(e, @"collapsed")) control->value = !isTrue(e, @"collapsed");
        NSButton *button = triangle ? [NSButton buttonWithTitle:@"" target:responder() action:@selector(fire:)]
                                    : [NSButton radioButtonWithTitle:title ?: @"" target:responder() action:@selector(fire:)];
        if (triangle) {
            button.bezelStyle = NSBezelStyleDisclosure;
            [button setButtonType:NSButtonTypePushOnPushOff];
        }
        button.frame = frame;
        showValue(button, control->value);
        return button;
    }
    if ([cls isEqualToString:@"IBCarbonChasingArrows"]) {
        control->kind = Kind::Bar;
        NSProgressIndicator *arrows = [[[NSProgressIndicator alloc] initWithFrame:frame] autorelease];
        arrows.style = NSProgressIndicatorStyleSpinning;
        if (frame.size.height < 24) arrows.controlSize = NSControlSizeSmall;
        arrows.indeterminate = YES;
        [arrows startAnimation:nil];
        return arrows;
    }
    if ([cls isEqualToString:@"IBCarbonClockDate"]) {  // clockType: the time (0), with seconds (1), the date (2), the month and year (3)
        control->kind = Kind::Image;
        const int kind = [childText(e, @"clockType") intValue];
        NSDatePicker *picker = [[[NSDatePicker alloc] initWithFrame:frame] autorelease];
        picker.datePickerElements = kind == 0 ? NSDatePickerElementFlagHourMinute : kind == 1 ? NSDatePickerElementFlagHourMinuteSecond
                                    : kind == 3 ? NSDatePickerElementFlagYearMonth : NSDatePickerElementFlagYearMonthDay;
        picker.dateValue = NSDate.date;
        picker.target = responder();
        picker.action = @selector(fire:);
        return picker;
    }
    if ([cls isEqualToString:@"IBCarbonComboBox"] || [cls isEqualToString:@"IBCarbonSearchField"]) {
        control->kind = Kind::EditText;
        if ([cls isEqualToString:@"IBCarbonSearchField"]) {
            NSSearchField *field = [[[NSSearchField alloc] initWithFrame:frame] autorelease];
            field.placeholderString = childText(e, @"descriptiveText");
            field.target = responder();
            field.action = @selector(fire:);
            return field;
        }
        NSComboBox *box = [[[NSComboBox alloc] initWithFrame:frame] autorelease];
        for (NSXMLElement *entry in child(e, @"list").children)
            if ([entry isKindOfClass:[NSXMLElement class]]) [box addItemWithObjectValue:entry.stringValue ?: @""];
        box.stringValue = title ?: @"";
        return box;
    }
    return nil;
}

NSTextField *makeLabel(NSString *text, NSRect frame, BOOL small) {
    NSTextField *label = [B32StaticText wrappingLabelWithString:text ?: @""];
    if (small) label.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    // One line's room: as wide as the text needs, where a word that does not fit would go to a second line, unseen.
    if (frame.size.height < 2 * (label.font.ascender - label.font.descender)) {
        label.usesSingleLineMode = YES;
        const CGFloat needed = std::ceil([label.stringValue sizeWithAttributes:@{NSFontAttributeName : label.font}].width) + 4;
        if (needed > frame.size.width && needed < frame.size.width + 12) frame.size.width = needed;
    }
    label.frame = frame;
    return label;
}

// into: the view that holds this one, the window's content or a pane with controls in it, which hides them with itself.
void addControl(Call &c, NSXMLDocument *doc, NSXMLElement *e, CWindow *window, NSPoint origin, bool compositing, NSView *into) {
    NSString *cls = [e attributeForName:@"class"].stringValue;
    NSRect bounds = rectOf(childText(e, @"bounds"));
    NSRect frame = bounds;
    if (compositing) frame = NSOffsetRect(bounds, origin.x, origin.y);
    // viewFrame (x, y, width, height) is from the holding view's corner, and bounds in the same file from the window's (Fetch).
    if (NSString *own = compositing ? childText(e, @"viewFrame") : nil) {
        double x = 0, y = 0, width = 0, height = 0;
        if (sscanf(own.UTF8String, "%lf %lf %lf %lf", &x, &y, &width, &height) == 4) frame = NSMakeRect(origin.x + x, origin.y + y, width, height);
    }
    const NSRect inWindow = frame;
    if (into != window->content) frame = [into convertRect:frame fromView:window->content];
    NSString *title = childText(e, @"title");

    auto *control = new CControl{};
    control->handle = newHandle(c);
    control->target = makeTarget(c, window->target);
    control->window = window;
    control->signature = childText(e, @"controlSignature") ? fourCC(childText(e, @"controlSignature")) : 0;
    control->identifier = [childText(e, @"controlID") intValue];
    control->command = childText(e, @"command") ? fourCC(childText(e, @"command")) : 0;
    control->value = [childText(e, @"initialValue") intValue];
    control->minimum = [childText(e, @"minimumValue") intValue];
    // A maximum left out is Interface Builder's default: 100 for a control with a range (MovieDek's scale, from 1 at 100 percent).
    const bool ranged = [@[@"IBCarbonSlider", @"IBCarbonScrollBar", @"IBCarbonProgressBar", @"IBCarbonRelevanceBar", @"IBCarbonLittleArrows"] containsObject:cls];
    control->maximum = childText(e, @"maximumValue") ? [childText(e, @"maximumValue") intValue] : ranged ? 100 : 1;
    bool isSmall = [[childText(e, @"small") uppercaseString] isEqualToString:@"TRUE"];

    NSView *view = simpleNibView(c, e, cls, frame, title, control);
    if (view) {
    } else if ([cls isEqualToString:@"IBCarbonTab"]) {
        // The tabs across the top and a box under them, as CreateTabsControl's. tabItems has a dictionary for each tab, a flat list of
        // names and values.
        control->kind = Kind::Tabs;
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (NSXMLElement *item in child(e, @"tabItems").children) {
            if (![item isKindOfClass:[NSXMLElement class]]) continue;
            NSString *name = @"";
            NSArray<NSXMLElement *> *parts = elementsOf(item);
            for (NSUInteger i = 0; i + 1 < parts.count; i++)
                if ([parts[i].stringValue isEqualToString:@"tabName"]) name = parts[i + 1].stringValue ?: @"";
            [names addObject:name];
        }
        NSBox *box = [[[NSBox alloc] initWithFrame:NSMakeRect(frame.origin.x, frame.origin.y + 11, frame.size.width,
                                                              std::max<CGFloat>(frame.size.height - 11, 0))] autorelease];
        box.titlePosition = NSNoTitle;
        [into addSubview:box];
        NSSegmentedControl *tabs = [NSSegmentedControl segmentedControlWithLabels:names trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                           target:responder() action:@selector(fire:)];
        [tabs sizeToFit];
        const NSSize size = tabs.frame.size;
        tabs.frame = NSMakeRect(NSMidX(frame) - size.width / 2, frame.origin.y, size.width, size.height);
        if (names.count) tabs.selectedSegment = 0;
        control->label = box;
        control->value = control->minimum = 1;
        control->maximum = int32_t(names.count);
        view = tabs;
    } else if ([cls isEqualToString:@"IBCarbonButton"]) {
        control->kind = Kind::Button;
        NSButton *button = [NSButton buttonWithTitle:title ?: @"" target:responder() action:@selector(fire:)];
        button.frame = NSInsetRect(frame, -6, -5);
        if ([childText(e, @"buttonType") intValue] == 1) button.keyEquivalent = @"\r";
        view = button;
    } else if ([cls isEqualToString:@"IBCarbonCheckBox"]) {
        control->kind = Kind::CheckBox;
        if (childText(e, @"initialState")) control->value = [childText(e, @"initialState") intValue] != 0;
        NSButton *box = [NSButton checkboxWithTitle:title ?: @"" target:responder() action:@selector(fire:)];
        box.frame = frame;
        showValue(box, control->value);
        view = box;
    } else if ([cls isEqualToString:@"IBCarbonStaticText"]) {
        // AppKit keeps 2 points clear at each side of a label's text, and Carbon none: "KB" in 16 points was "K".
        control->kind = Kind::StaticText;
        view = makeLabel(title, NSInsetRect(frame, -2, 0), isSmall || [childText(e, @"controlSize") intValue] == 1);
        if (const int side = [childText(e, @"justification") intValue]) ((NSTextField *)view).alignment = side == 1 ? NSTextAlignmentCenter : NSTextAlignmentRight;
    } else if ([cls isEqualToString:@"IBCarbonEditText"]) {
        control->kind = Kind::EditText;
        // The bounds are the text's, and Carbon draws the frame 3 points outside them.
        NSTextField *field = [NSTextField textFieldWithString:title ?: @""];
        field.frame = NSInsetRect(frame, -3, -3);
        view = field;
    } else if ([cls isEqualToString:@"IBCarbonPopupButton"]) {
        control->kind = Kind::Popup;
        // The Carbon control includes its title on the left.
        NSRect popupFrame = frame;
        if (title.length) {
            CGFloat width = [title sizeWithAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:NSFont.systemFontSize]}].width + 8;
            NSTextField *label = makeLabel(title, NSMakeRect(frame.origin.x, frame.origin.y + 2, width, frame.size.height), NO);
            [into addSubview:label];
            popupFrame.origin.x += width;
            popupFrame.size.width -= width;
        }
        NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:popupFrame pullsDown:NO];
        popup.autoenablesItems = NO;
        popup.target = responder();
        popup.action = @selector(fire:);
        if (NSXMLElement *menuElement = child(e, @"menu")) {
            CMenu *menu = buildMenu(c, doc, resolve(doc, menuElement));
            control->menu = menu;
            for (NSMenuItem *item in menu->menu.itemArray) item.target = nil;
            popup.menu = menu->menu;
            popup.target = responder();
            popup.action = @selector(fire:);
            for (NSMenuItem *item in menu->menu.itemArray) { item.action = @selector(fire:); item.target = popup; item.action = nil; }
            // Numbered from 1, and left out for the first.
            const NSInteger chosen = [childText(e, @"selectedItem") integerValue];
            if (chosen >= 1 && chosen <= popup.numberOfItems) [popup selectItemAtIndex:chosen - 1];
        }
        view = popup;
    } else if ([cls isEqualToString:@"IBCarbonRadioGroup"]) {
        // One view holding a radio button per title, in rows (numRows, numColumns) with intercellHeight between,
        // as the Carbon group lays out its cells. Its value is the chosen button's number from 1; 0 is none.
        control->kind = Kind::RadioGroup;
        control->maximum = 0;
        // The titles are a flat list, or a list of rows each a list of its columns' titles (Nanosaur 2's image
        // chooser: one row of four); the columns' count is numColumns or numCols.
        NSMutableArray<NSString *> *titles = [NSMutableArray array];
        bool nested = false;
        for (NSXMLElement *entry in child(e, @"radioTitles").children) {
            if (![entry isKindOfClass:[NSXMLElement class]]) continue;
            if ([entry.name isEqualToString:@"array"]) {
                nested = true;
                for (NSXMLElement *cell in entry.children)
                    if ([cell isKindOfClass:[NSXMLElement class]]) [titles addObject:cell.stringValue ?: @""];
            } else {
                [titles addObject:entry.stringValue ?: @""];
            }
        }
        control->maximum = int32_t(titles.count);
        // With no initialValue the first button is the one chosen: Nanosaur 2 never sets its image chooser and
        // takes the value less 1 as the number of the picture to show, 0 at the start.
        // A nib that has selectedRow, from 0, names it so, in a group of one column (JES Extensifier).
        if (!childText(e, @"initialValue") && titles.count) control->value = 1;
        if (NSString *selected = childText(e, @"selectedRow"); selected && !childText(e, @"initialValue") && (childText(e, @"numColumns") ?: childText(e, @"numCols")).intValue <= 1 && selected.intValue >= 0 && selected.intValue < int(titles.count))
            control->value = selected.intValue + 1;
        NSString *columnText = childText(e, @"numColumns") ?: childText(e, @"numCols");
        NSInteger columns = std::max(1, [columnText intValue]);
        NSInteger rows = childText(e, @"numRows") ? std::max(1, [childText(e, @"numRows") intValue])
                                                  : (NSInteger(titles.count) + columns - 1) / columns;
        CGFloat gapY = [childText(e, @"intercellHeight") doubleValue], gapX = [childText(e, @"intercellWidth") doubleValue];
        CGFloat cellH = rows ? (frame.size.height - gapY * (rows - 1)) / rows : frame.size.height;
        CGFloat cellW = (frame.size.width - gapX * (columns - 1)) / columns;
        NSView *group = [[B32CarbonPane alloc] initWithFrame:frame];
        for (NSUInteger i = 0; i < titles.count; i++) {
            // A flat list fills the columns one after another; a nested one is in rows.
            NSInteger row = nested ? NSInteger(i) / columns : NSInteger(i) % rows;
            NSInteger column = nested ? NSInteger(i) % columns : NSInteger(i) / rows;
            NSButton *radio = [NSButton radioButtonWithTitle:titles[i] target:responder() action:@selector(radioFired:)];
            if (isSmall) {
                radio.controlSize = NSControlSizeSmall;
                radio.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
            }
            // The group's own view isn't flipped: rows count down from its top.
            radio.frame = NSMakeRect(column * (cellW + gapX), frame.size.height - (row + 1) * cellH - row * gapY, cellW, cellH);
            [group addSubview:radio];
        }
        view = group;
        control->view = view;
        if (control->value >= 1 && control->value <= control->maximum)
            ((NSButton *)group.subviews[NSUInteger(control->value - 1)]).state = NSControlStateValueOn;
    } else if ([cls isEqualToString:@"IBCarbonGroupBox"]) {
        control->kind = Kind::Box;
        if (compositing && child(e, @"subviews").childCount > 0) {
            control->holdsControls = true;
            view = [[B32CarbonGroup alloc] initWithFrame:frame title:title];
        } else {
            NSBox *box = [[NSBox alloc] initWithFrame:frame];
            box.title = title ?: @"";
            box.titlePosition = title.length ? NSAtTop : NSNoTitle;
            view = box;
        }
    } else if ([cls isEqualToString:@"IBCarbonSeparator"]) {
        control->kind = Kind::Separator;
        NSBox *line = [[NSBox alloc] initWithFrame:frame];
        line.boxType = NSBoxSeparator;
        view = line;
    } else if ([cls isEqualToString:@"IBCarbonDBListView"]) {  // the Data Browser's list (databrowser.mm)
        control->kind = Kind::Pane;
        b32::appkit::BrowserAbout about;
        about.selectionFlags = uint32_t([childText(e, @"selectionFlags") intValue]);
        about.rowHeight = uint16_t([childText(e, @"rowHeight") intValue]);
        for (NSXMLElement *raw in child(e, @"listViewColumns").children) {
            if (![raw isKindOfClass:[NSXMLElement class]]) continue;
            NSXMLElement *entry = resolve(doc, raw);
            b32::appkit::BrowserColumn column;
            column.property = childText(entry, @"propertyID") ? fourCC(childText(entry, @"propertyID")) : 0;
            if (childText(entry, @"propertyType")) column.type = fourCC(childText(entry, @"propertyType"));
            column.flags = uint32_t([childText(entry, @"propertyFlags") intValue]);
            column.minimum = [childText(entry, @"minWidth") intValue];
            column.maximum = [childText(entry, @"maxWidth") intValue];
            column.order = [childText(entry, @"sortOrder") intValue];
            column.alignment = [childText(entry, @"textAlignment") intValue];
            column.title = childText(entry, @"titleString");
            about.columns.push_back(column);
        }
        view = b32::appkit::makeBrowserView(frame, about);
    } else if ([cls isEqualToString:@"IBCarbonRelevanceBar"] || [cls isEqualToString:@"IBCarbonProgressBar"]) {
        control->kind = Kind::Bar;
        NSProgressIndicator *bar = [[NSProgressIndicator alloc] initWithFrame:frame];
        bar.indeterminate = [cls isEqualToString:@"IBCarbonProgressBar"] && [[childText(e, @"indeterminate") uppercaseString] isEqualToString:@"TRUE"];
        bar.minValue = control->minimum;
        bar.maxValue = control->maximum;
        bar.doubleValue = control->value;
        view = bar;
    } else if ([cls isEqualToString:@"IBCarbonSlider"]) {
        // Vertical when taller than wide, with its minimum at the bottom as AppKit has it (which end Carbon's vertical
        // slider has its minimum at is not checked). Live sliders send their command as they move.
        control->kind = Kind::Slider;
        NSSlider *slider = [NSSlider sliderWithValue:control->value minValue:control->minimum maxValue:control->maximum
                                              target:responder() action:@selector(fire:)];
        slider.frame = frame;
        slider.vertical = frame.size.height > frame.size.width;
        slider.continuous = [[childText(e, @"isLive") uppercaseString] isEqualToString:@"TRUE"];
        if (int ticks = [childText(e, @"numTickMarks") intValue]; ticks > 1) slider.numberOfTickMarks = ticks;
        view = slider;
    } else if ([cls isEqualToString:@"IBCarbonScrollBar"]) {
        control->kind = Kind::ScrollBar;
        view = [B32CarbonScroller scrollerWithFrame:frame];
    } else if ([cls isEqualToString:@"IBCarbonLittleArrows"]) {
        control->kind = Kind::Arrows;
        NSStepper *stepper = [[NSStepper alloc] initWithFrame:frame];
        stepper.minValue = control->minimum;
        stepper.maxValue = control->maximum;
        stepper.intValue = control->value;
        stepper.target = responder();
        stepper.action = @selector(fire:);
        view = stepper;
    } else if ([cls isEqualToString:@"IBCarbonImageView"]) {  // its image from HIImageViewSetImage
        control->kind = Kind::Image;
        NSImageView *image = [[NSImageView alloc] initWithFrame:frame];
        image.imageScaling = NSImageScaleAxesIndependently;
        view = image;
    } else if ([cls isEqualToString:@"IBCarbonTextView"]) {
        control->kind = Kind::Image;
        view = nibTextView(c, control, frame);
        ((NSTextView *)view).editable = !isTrue(e, @"readOnly");
        ((NSTextView *)view).selectable = !isTrue(e, @"noSelection");
    } else if ([cls isEqualToString:@"IBCarbonScrollView"]) {
        control->kind = Kind::Image;
        control->holdsControls = true;
        view = nibScrollView(frame);
    } else {
        // The program draws in a user pane, a custom control and an HIView of its own. Another class (a scroll bar, a clock) is an empty
        // place: as a pane it showed the screen's pixels, black.
        const bool drawn = [cls isEqualToString:@"IBCarbonUserPane"] || [cls isEqualToString:@"IBCarbonCustom"] || [cls isEqualToString:@"IBCarbonHIView"];
        control->kind = drawn ? Kind::Pane : Kind::Image;
        if (!drawn) log("nib: a control of class %s is left empty", cls.UTF8String);
        control->holdsControls = [cls isEqualToString:@"IBCarbonUserPane"] && child(e, @"subviews").childCount > 0;
        view = control->holdsControls ? [[B32CarbonUserPane alloc] initWithFrame:frame] : [[B32CarbonPane alloc] initWithFrame:frame];
    }
    control->view = view;
    if ([view isKindOfClass:NSControl.class]) {
        if ([childText(e, @"controlSize") intValue] == 1) {
            ((NSControl *)view).controlSize = NSControlSizeSmall;
            ((NSControl *)view).font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        }
        if ([[childText(e, @"enabled") uppercaseString] isEqualToString:@"FALSE"]) ((NSControl *)view).enabled = NO;
    }
    if (isTrue(e, @"hidden")) view.hidden = YES, control->label.hidden = YES;
    [into addSubview:view];
    controlByView[view] = control;
    controls[control->handle] = control;
    window->controls.push_back(control);
    if (NSString *number = [e attributeForName:@"id"].stringValue) nibControls[number.UTF8String] = control;
    // A radio group's buttons are views of its own to the program (JES Extensifier puts a copy of each group in its place, made from
    // its buttons' frames and titles).
    if (control->kind == Kind::RadioGroup)
        for (NSView *button in view.subviews) {
            auto *part = new CControl{};
            part->handle = newHandle(c);
            part->target = makeTarget(c, control->target);
            part->window = window;
            part->kind = Kind::CheckBox;
            part->maximum = 2;
            part->view = button;
            controlByView[button] = part;
            controls[part->handle] = part;
            window->controls.push_back(part);
        }
    addSubviews(c, doc, e, window, compositing ? inWindow.origin : origin, compositing, control->holdsControls ? view : into);
    if (control->kind == Kind::Tabs) {
        for (NSXMLElement *item in child(e, @"tabItems").children) {
            if (![item isKindOfClass:[NSXMLElement class]]) continue;
            CControl *pane = nullptr;
            NSArray<NSXMLElement *> *parts = elementsOf(item);
            for (NSUInteger i = 0; i + 1 < parts.count; i++) {
                if (![parts[i].stringValue isEqualToString:@"userPane"]) continue;
                NSXMLElement *named = parts[i + 1];
                NSString *number = [named attributeForName:@"idRef"].stringValue ?: [named attributeForName:@"id"].stringValue;
                if (auto it = nibControls.find(number.UTF8String ?: ""); it != nibControls.end()) pane = it->second;
            }
            control->panes.push_back(pane);
        }
        showTabPane(control);
    }
}

// The window's buttons as its class allows them (the Window Manager reference, Window Attributes): a close and a
// collapse box only on document (6), floating (5) and utility (8) windows, resizing also on movable modal (4) and
// sheet (11) ones. A nib gives no class for a document window. Nanosaur 2's dialogs are movable modal: a close box
// on its anaglyph calibration window closed it with its modal loop still running, and the Video Mode dialog behind
// it took nothing more.
NSWindowStyleMask styleFor(NSXMLElement *e) {
    NSWindowStyleMask style = NSWindowStyleMaskTitled;
    auto no = [&](NSString *key) { return [[childText(e, key) uppercaseString] isEqualToString:@"FALSE"]; };
    int windowClass = childText(e, @"carbonWindowClass") ? [childText(e, @"carbonWindowClass") intValue] : 6;
    bool boxes = windowClass == 5 || windowClass == 6 || windowClass == 8;
    bool resizable = boxes || windowClass == 4 || windowClass == 11;
    if (boxes && !no(@"hasCloseBox")) style |= NSWindowStyleMaskClosable;
    if (boxes && !no(@"hasCollapseBox")) style |= NSWindowStyleMaskMiniaturizable;
    if (resizable && !no(@"isResizable")) style |= NSWindowStyleMaskResizable;
    return style;
}

// A window's handle is big enough for a classic DialogRecord (170 bytes), whose WindowRecord fields a classic
// (InterfaceLib) program reads directly: windowKind 108, visible 110, hilited 111, nextWindow 144, refCon 152.
// linkWindows keeps the list and the flags as the windows are; the kind and refCon live in the record (a program may
// write them there itself: Cythera marks its windows with a kind of its own); the port at the start is Bridge32's own (quickdraw.mm).
constexpr uint32_t kWindowRecordSize = 172, kWindowKind = 108, kWindowVisible = 110, kWindowHilited = 111,
                   kStrucRgn = 114, kContRgn = 118, kUpdateRgn = 122, kWindowDefProc = 126, kDataHandle = 130,
                   kNextWindow = 144, kWindowRefCon = 152;
NSRect globalBounds(CWindow *w);
// A window's port: a CGrafPort (QuickDraw.h's layout) at the start of its record, with a PixMap of its own over the
// screen's pixels (syncWindowPort keeps its bounds at the window's place) and a visRgn and clipRgn.
GuestAddr newWindowRecord(Runtime &rt) {
    using namespace b32::appkit;
    GuestMemory &mem = rt.mem();
    GuestAddr record = rt.heap().calloc(1, kWindowRecordSize);
    GuestAddr pixmap = rt.heap().calloc(1, 50), pixmapHandle = rt.heap().alloc(4);
    mem.write<uint32_t>(pixmapHandle, pixmap);
    mem.write<uint32_t>(record + kPortPixMap, pixmapHandle);
    mem.write<uint16_t>(record + kPortVersion, 0xC000);
    mem.write<int16_t>(record + kWindowKind, 8);  // userKind
    for (uint32_t field : {kPortVisRgn, kPortClipRgn}) {
        GuestAddr region = rt.heap().calloc(1, 10), handle = rt.heap().alloc(4);
        mem.write<uint16_t>(region, 10);
        const int16_t wide[4] = {-32767, -32767, 32767, 32767};
        mem.writeArray<int16_t>(region + 2, wide, 4);
        mem.write<uint32_t>(handle, region);
        mem.write<uint32_t>(record + field, handle);
    }
    // strucRgn, contRgn and updateRgn: empty until the window is placed (classicRegions) or drawn into.
    for (uint32_t field : {kStrucRgn, kContRgn, kUpdateRgn}) {
        GuestAddr region = rt.heap().calloc(1, 10), handle = rt.heap().alloc(4);
        mem.write<uint16_t>(region, 10);
        mem.write<uint32_t>(handle, region);
        mem.write<uint32_t>(record + field, handle);
    }
    return record;
}
void runOnMainThread(void (^work)(void));
CWindow *registerWindow(Call &c, NSWindow *ns) {
    auto *window = new CWindow{};
    window->handle = newWindowRecord(c.rt);
    window->target = makeTarget(c, appTarget(c));
    window->window = ns;
    // AppKit's part on the main thread, whichever thread the program makes its window on (Penny Arcade Adventures calls
    // CreateNewWindow from its game thread, and AppKit stopped it: "NSWindow geometry should only be modified on the
    // main thread").
    runOnMainThread(^{
        B32CarbonContent *content2 = [[B32CarbonContent alloc] initWithFrame:ns.contentView.bounds];
        ns.contentView = content2;
        window->content = content2;
        // Carbon sends a window's handlers kEventMouseMoved as the pointer moves over it; AppKit sends mouseMoved:
        // only if the window asks for it, and to its first responder (a control's view passes it on up to here).
        // Flash Player 10's projector takes the button under the pointer from the moves alone, so a press with none
        // before it hit nothing (Windosill, Spectre).
        ns.acceptsMouseMovedEvents = YES;
        [ns makeFirstResponder:content2];
        ns.delegate = responder();
        window->hostFrame = ns.frame;
        ns.releasedWhenClosed = NO;
    });
    windows[window->handle] = window;
    placeInOrder(window, true);
    b32::appkit::syncWindowPort(c.rt, window->handle);
    b32::appkit::dragWindowMade(window->handle);
    return window;
}

// The window list as AppKit orders the windows, front first and hidden ones last, written into the WindowRecords;
// the first window's handle, 0 if none.
GuestAddr linkWindows(Call &c) {
    NSArray<NSWindow *> *ordered = NSApp.orderedWindows;
    std::vector<std::pair<NSUInteger, CWindow *>> list;
    for (auto &[handle, w] : windows) {
        NSUInteger at = [ordered indexOfObject:w->window];
        list.push_back({at == NSNotFound ? NSUIntegerMax : at, w});
    }
    std::sort(list.begin(), list.end(), [](auto &a, auto &b) { return a.first != b.first ? a.first < b.first : a.second->handle < b.second->handle; });
    NSWindow *key = NSApp.keyWindow;
    for (size_t i = 0; i < list.size(); i++) {
        CWindow *w = list[i].second;
        c.mem.write<uint8_t>(w->handle + kWindowVisible, w->window.visible ? 0xFF : 0);
        c.mem.write<uint8_t>(w->handle + kWindowHilited, w->window == key ? 0xFF : 0);
        c.mem.write<uint32_t>(w->handle + kNextWindow, i + 1 < list.size() ? list[i + 1].second->handle : 0);
    }
    return list.empty() ? 0 : list.front().second->handle;
}

// A Carbon window's port draws on the screen's PixMap at the window's place (its portRect, in screen
// coordinates), so what is drawn there is the screen framebuffer's (quickdraw.mm), shown in the window's content
// view: after CopyBits to the screen and on QDFlushPortBuffer. One update queued a window at a time.
namespace {
// Views an OpenGL context draws in. A Cocoa window a program gives a Carbon port to (Unity 3.5's, through its windowRef)
// has its content view as the port's view, and the context set on it takes its layer: the port's pixels, black, put
// on that layer covered every frame. The Cat That Got The Milk drew its menu and showed a black window.
NSHashTable<NSView *> *openGLViews() {
    static NSHashTable<NSView *> *views = [[NSHashTable weakObjectsHashTable] retain];
    return views;
}
std::mutex showLock;
std::unordered_map<GuestAddr, std::atomic<bool> *> showQueued;
bool sizeOverlay(CWindow *w) {
    __block NSSize size;
    runOnMainThread(^{ size = w->content.bounds.size; });
    size_t width = size_t(std::max(size.width, 1.0)), height = size_t(std::max(size.height, 1.0));
    if (w->overlayWidth == width && w->overlayHeight == height) return true;
    w->overlayPixels.assign(width * height, 0);
    w->overlayWidth = width, w->overlayHeight = height;
    return true;
}
void showOverlay(CWindow *w) {
    if (w->overlayPixels.empty()) return;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef over = CGBitmapContextCreate(w->overlayPixels.data(), w->overlayWidth, w->overlayHeight, 8, w->overlayWidth * 4, space,
                                              kCGBitmapByteOrder32Little | CGBitmapInfo(kCGImageAlphaPremultipliedFirst));
    CGColorSpaceRelease(space);
    CGImageRef image = over ? CGBitmapContextCreateImage(over) : nullptr;  // a copy, made as the pixels next change
    if (over) CGContextRelease(over);
    if (!image) return;
    NSView *view = [w->content retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        view.wantsLayer = YES;
        view.layer.contents = (id)image;
        CGImageRelease(image);
        [view release];
    });
}
void showWindowPixels(Runtime &rt, CWindow *w) {
    if (w->overlay) return showOverlay(w);
    std::atomic<bool> *queued;
    {
        std::lock_guard guard(showLock);
        auto &slot = showQueued[w->handle];
        if (!slot) slot = new std::atomic<bool>(false);
        queued = slot;
    }
    if (queued->exchange(true)) return;
    GuestMemory *mem = &rt.mem();
    Runtime *runtime = &rt;
    GuestAddr map = mem->read<uint32_t>(b32::appkit::screenPixMap(rt));
    dispatch_async(dispatch_get_main_queue(), ^{
        // The program put another content view in its NSWindow, and AppKit let the first one go (pMix, a Max/MSP program).
        if (w->cocoa && w->window.contentView && w->content != w->window.contentView) {
            [w->content autorelease];
            w->content = [w->window.contentView retain];
        }
        NSView *view = w->content;
        NSRect g = globalBounds(w);
        queued->store(false);
        if ([openGLViews() containsObject:view]) return;
        GuestAddr base = mem->read<uint32_t>(map);
        if (!base) return;
        uint32_t rowBytes = mem->read<uint16_t>(map + 4) & 0x3FFF;
        int top = mem->read<int16_t>(map + 6), left = mem->read<int16_t>(map + 8);
        int bottom = mem->read<int16_t>(map + 10), right = mem->read<int16_t>(map + 12);
        int wt = int(g.origin.y), wl = int(g.origin.x), wb = int(NSMaxY(g)), wr = int(NSMaxX(g));
        int t = std::max(wt, top), l = std::max(wl, left), b = std::min(wb, bottom), r = std::min(wr, right);
        if (b <= t || r <= l) return;
        size_t width = size_t(r - l), height = size_t(b - t);
        // Only when the pixels changed since the window last showed them: the refresh runs 30 times a second and
        // after every drawing call, and handing Core Animation a new image is the costly part. The screen's rows are
        // compared with the last copy where they lie, and only a change is copied.
        static std::unordered_map<CWindow *, std::vector<uint8_t>> shown;
        std::vector<uint8_t> &last = shown[w];
        size_t rowLength = width * 4;
        // A window moved (dragged by its title bar, or by the program) takes its pixels with it, as the Window
        // Manager copied a moved window's bits: the screen's pixels at its new place are the ones it showed, and its
        // port is put at the new place. Without that the picture stayed where the window had been and the window
        // showed black until the program drew again (Subway Scramble's projector, 8 December 2026).
        static std::unordered_map<CWindow *, NSRect> shownAt;
        auto at = shownAt.find(w);
        if (at != shownAt.end() && w->userMoved && w->window.visible && !w->panesOnly && last.size() == rowLength * height &&
            NSEqualSizes(at->second.size, g.size) && !NSEqualPoints(at->second.origin, g.origin)) {
            for (size_t y = 0; y < height; y++)
                std::memcpy(mem->ptr<uint8_t>(base + uint32_t(t - top + int(y)) * rowBytes + uint32_t(l - left) * 4),
                            last.data() + y * rowLength, rowLength);
            b32::appkit::syncWindowPort(*runtime, w->handle);
            if (getenv("B32_TRACE_WINDOWS"))
                log("window 0x%08x moved from %g,%g to %g,%g: its pixels copied", w->handle, at->second.origin.x, at->second.origin.y, g.origin.x, g.origin.y);
        }
        shownAt[w] = g;
        w->userMoved = false;
        bool same = last.size() == rowLength * height && (w->panesOnly || view.layer.contents);
        for (size_t y = 0; same && y < height; y++)
            same = std::memcmp(last.data() + y * rowLength, mem->ptr<uint8_t>(base + uint32_t(t - top + int(y)) * rowBytes + uint32_t(l - left) * 4),
                               rowLength) == 0;
        if (same) return;
        last.resize(rowLength * height);
        for (size_t y = 0; y < height; y++)
            std::memcpy(last.data() + y * rowLength, mem->ptr<uint8_t>(base + uint32_t(t - top + int(y)) * rowBytes + uint32_t(l - left) * 4), rowLength);
        NSMutableData *pixels = [NSMutableData dataWithBytes:last.data() length:last.size()];
        uint8_t *out = (uint8_t *)pixels.mutableBytes;
#if defined(B32_GUEST_BIG_ENDIAN)
        // The guest's xRGB bytes turned into the host's own order (BGRx), which Core Animation takes as it is.
        uint32_t *words = (uint32_t *)out;
        for (size_t i = 0, n = width * height; i < n; i++) words[i] = __builtin_bswap32(words[i]);
#endif
        // In the program's NSWindow, the background is clear in the picture, and the window's Cocoa drawing shows there.
        if (w->cocoa) {
            uint32_t *pixel = (uint32_t *)out;
            for (size_t i = 0, n = width * height; i < n; i++)
                pixel[i] = (pixel[i] & 0xFFFFFF) == w->contentColor ? 0 : pixel[i] | 0xFF000000u;
        }
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
        // In the window's own colour space, so nothing is converted on the way to the screen.
        CGColorSpaceRef space = w->window.colorSpace.CGColorSpace ? CGColorSpaceRetain(w->window.colorSpace.CGColorSpace)
                                                                  : CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGBitmapInfo info = kCGBitmapByteOrder32Little | CGBitmapInfo(w->cocoa ? kCGImageAlphaPremultipliedFirst : kCGImageAlphaNoneSkipFirst);
        CGImageRef image = CGImageCreate(width, height, 8, 32, width * 4, space, info, provider, nullptr, false,
                                         kCGRenderingIntentDefault);
        auto showIn = [](NSView *v, CGImageRef picture) {
            v.wantsLayer = YES;
            // Kept in proportion in full screen, on black.
            bool full = v.window.styleMask & NSWindowStyleMaskFullScreen;
            v.layer.contentsGravity = full ? kCAGravityResizeAspect : kCAGravityResize;
            if (full) v.layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
            v.layer.magnificationFilter = kCAFilterNearest;
            v.layer.contents = (__bridge id)picture;
        };
        if (w->panesOnly) {
            // Each user pane shows its part of the pixels (its frame is in the content view's flipped coordinates,
            // the picture's start at the content's place on the screen less what the screen's edge cut off).
            for (CControl *control : w->controls) {
                if (control->kind != Kind::Pane || (control->holdsControls && !control->drawProc)) continue;
                NSView *pane = (NSView *)control->view;
                NSRect f = NSOffsetRect(pane.superview ? [pane.superview convertRect:pane.frame toView:w->content] : pane.frame, -(l - wl), -(t - wt));
                CGImageRef part = CGImageCreateWithImageInRect(image, NSRectToCGRect(f));
                if (part) showIn((NSView *)control->view, part);
                CGImageRelease(part);
            }
        } else {
            showIn(view, image);
        }
        CGImageRelease(image);
        CGColorSpaceRelease(space);
        CGDataProviderRelease(provider);
    });
}
}  // namespace
}  // namespace (the file's)
namespace {
NSRect globalBounds(CWindow *w);
}
namespace b32::appkit {
// The screen rects (global: top, left, bottom, right) of the visible windows in front of a window: drawing in it
// leaves them alone, as its visRgn did (the screen's pixels are shared, and a window behind would paint over one in
// front).
void windowsAbove(GuestAddr port, std::vector<std::array<int, 4>> &out) {
    CWindow *w = windowOf(port);
    if (!w) return;
    CGFloat screen = screenTop();
    // The program's windows by its order: AppKit's is still the one before when a program draws right after SelectWindow
    // (City of Rauma). Other windows by AppKit's.
    std::vector<NSWindow *> above;
    {
        std::lock_guard guard(windowOrderLock);
        for (CWindow *other : windowOrder)
            // A window not shown has no part on the screen, and drawing in it leaves every other alone (OMMs keeps a window of help text
            // hidden, and the text lay across its main one).
            if (other != w && !other->overlay && (!w->window.visible || inFrontOf(other, w))) above.push_back(other->window);
    }
    for (NSWindow *ns in NSApp.orderedWindows) {
        if (ns == w->window) break;
        bool programs = false;
        for (auto &[handle, other] : windows) programs = programs || other->window == ns;
        if (!programs) above.push_back(ns);
    }
    for (NSWindow *ns : above) {
        if (!ns.visible) continue;
        NSRect f = ns.frame;
        NSPoint corner = quartzToDesk(NSMakePoint(f.origin.x, screen - NSMaxY(f)));
        out.push_back({int(corner.y), int(corner.x), int(corner.y + f.size.height), int(corner.x + f.size.width)});
    }
}
bool syncWindowPort(Runtime &rt, GuestAddr port) {
    CWindow *w = windowOf(port);
    if (!w) return false;
    GuestMemory &mem = rt.mem();
    GuestAddr base = screenFramebuffer(rt);
    GuestAddr screenMap = mem.read<uint32_t>(screenPixMap(rt));
    GuestAddr map = mem.read<uint32_t>(mem.read<uint32_t>(port + kPortPixMap));
    if (!screenMap || !map) return true;
    for (uint32_t i = 0; i < 50; i++) mem.write<uint8_t>(map + i, mem.read<uint8_t>(screenMap + i));
    mem.write<uint32_t>(map, base);
    NSRect g = globalBounds(w);
    PortState st = portState(port);
    int top = int(g.origin.y), left = int(g.origin.x);
    for (int i = 0; i < 4; i++) {
        int v = mem.read<int16_t>(screenMap + 6 + uint32_t(i) * 2) - (i % 2 ? left - st.originH : top - st.originV);
        mem.write<int16_t>(map + 6 + uint32_t(i) * 2, int16_t(v));
    }
    const int16_t rect[4] = {st.originV, st.originH, int16_t(st.originV + int(g.size.height)), int16_t(st.originH + int(g.size.width))};
    mem.writeArray<int16_t>(port + kPortRect, rect, 4);
    return true;
}
// A CGContext on the port of a window that is not shown yet was drawn in: the picture stays when the window is shown.
void notePortDrawing(GuestAddr port) {
    if (CWindow *w = windowOf(port); w && !w->compositing && !w->window.visible) w->drawnHidden = true;
}
bool showCarbonWindowPort(Runtime &rt, GuestAddr port) {
    CWindow *w = windowOf(port);
    if (!w) return false;
    showWindowPixels(rt, w);
    return true;
}
void showCarbonWindows(Runtime &rt) {
    // A dialog's items are AppKit views, drawn by AppKit: the screen's pixels under it, which nothing drew,
    // would hide them (the frame's refresh is for windows a program draws into).
    for (auto &[handle, w] : windows)
        if (!w->dialog) showWindowPixels(rt, w);
}
}  // namespace b32::appkit
namespace {

// Runs AppKit work on the main thread, which today's AppKit insists on for windows ("NSWindow should only be
// instantiated on the main thread", "...geometry should only be modified on the main thread"): at once on the main
// thread, and from a thread of the guest's own (Unity 3.5's player makes and titles its window from its game thread)
// through the main dispatch queue and postMainThreadWork, for when the main thread is itself in a guest's wait for
// that thread (Unity 3.5's applicationDidFinishLaunching in MPWaitOnSemaphore). If neither comes round within ten
// seconds, the work is done on the calling thread as before.
void runOnMainThread(void (^work)(void)) {
    if (NSThread.isMainThread) {
        work();
        return;
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    auto taken = std::make_shared<std::atomic<bool>>(false);
    void (^once)(void) = [^{
        if (taken->exchange(true)) return;
        work();
        dispatch_semaphore_signal(done);
    } copy];
    dispatch_async(dispatch_get_main_queue(), once);
    b32::postMainThreadWork([once] { once(); });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) != 0) {
        if (!taken->exchange(true)) {
            log("the main thread didn't come round within 10 s; doing its window work on this thread");
            work();
            return;
        }
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);  // being done right now
    }
}

// With B32_WINDOWED (or B32Windowed in the app's Info.plist) the program's windows are a desk of their own on the
// screen: its global coordinates are the screen's less deskOffset. The offset puts the first large window the program
// makes in the middle of the screen, where a full-screen program put its picture in the top left corner (Subway
// Scramble's Director projector), and a window dragged by its title bar takes the desk with it: the offset changes,
// the program's other windows move as much, and the program sees no window move. Without B32_WINDOWED the offset is
// nothing.
bool windowedMode() {
    static const bool windowed = getenv("B32_WINDOWED") || [[NSBundle.mainBundle objectForInfoDictionaryKey:@"B32Windowed"] boolValue];
    return windowed;
}
NSPoint deskOffset = NSZeroPoint;
bool deskPlaced = false;
bool movingDesk = false;     // moving the program's windows along with a dragged one
bool guestDragging = false;  // DragWindow's own loop is moving a window
bool programMoving = false;  // MoveWindow, SetWindowBounds and the like: the program moving a window
CGFloat screenTop() { return NSScreen.screens.firstObject.frame.size.height; }
// A global point of the program's as AppKit's screen point (bottom left origin), and back.
NSPoint guestToCocoa(double h, double v) { return NSMakePoint(h + deskOffset.x, screenTop() - (v + deskOffset.y)); }
NSPoint quartzToDesk(NSPoint quartz) { return NSMakePoint(quartz.x - deskOffset.x, quartz.y - deskOffset.y); }
// The window in full screen, if one is: its picture fills the screen with its proportions kept, and a point on the
// screen is the picture's point at the window's place before (what the program still believes).
NSWindow *fullScreenWindow = nil;
NSRect fullScreenContentFrom = NSZeroRect;  // its content before, in Quartz's coordinates
NSPoint quartzToGuest(NSPoint quartz) {
    if (NSWindow *ns = fullScreenWindow) {
        NSRect content = [ns contentRectForFrameRect:ns.frame], from = fullScreenContentFrom;
        if (from.size.width > 0 && from.size.height > 0 && content.size.width > 0 && content.size.height > 0) {
            CGFloat scale = std::min(content.size.width / from.size.width, content.size.height / from.size.height);
            CGFloat left = content.origin.x + (content.size.width - from.size.width * scale) / 2;
            CGFloat top = screenTop() - NSMaxY(content) + (content.size.height - from.size.height * scale) / 2;
            quartz = NSMakePoint(from.origin.x + (quartz.x - left) / scale, from.origin.y + (quartz.y - top) / scale);
        }
    }
    return quartzToDesk(quartz);
}
// Whether a borderless window is the program's picture, to have a title bar in a window: big, and small enough that
// the bar fits on the screen with it.
bool isPictureWindow(NSSize size) {
    NSRect visible = NSScreen.mainScreen.visibleFrame;
    return size.width >= 400 && size.height >= 300 && size.width <= visible.size.width && size.height + 28 <= visible.size.height;
}
void moveAllWindowsBy(CGFloat dx, CGFloat dy, NSWindow *except);
// A sheet is part of its parent's window: it neither places the desk nor gets a title bar.
NSWindow *makeNSWindow(NSRect contentRect, NSWindowStyleMask style, bool sheet = false) {
    // A window made small and then sized is one too, once it shows: the desk moved under DiskCatalogMaker's catalog as its Find window came.
    if (windowedMode() && !deskPlaced)
        for (auto &[handle, w] : windows) deskPlaced = deskPlaced || (w->window.visible && isPictureWindow(w->content.bounds.size));
    if (windowedMode() && !deskPlaced && !sheet && isPictureWindow(contentRect.size)) {
        // The desk so that this window's content is in the middle of the screen's room for windows, its title bar
        // included.
        NSRect visible = NSScreen.mainScreen.visibleFrame;
        CGFloat left = std::floor(NSMidX(visible) - contentRect.size.width / 2);
        CGFloat top = std::floor(screenTop() - NSMaxY(visible) + (visible.size.height - contentRect.size.height + 28) / 2);
        NSPoint before = deskOffset;
        deskOffset = NSMakePoint(left - contentRect.origin.x, top - contentRect.origin.y);
        deskPlaced = true;
        // Windows made before it keep their places on the program's desk.
        CGFloat dx = deskOffset.x - before.x, dy = deskOffset.y - before.y;
        runOnMainThread(^{ moveAllWindowsBy(dx, -dy, nil); });
        log("B32_WINDOWED: the program's desk %g,%g from the screen's top left, its %gx%g window in the middle", deskOffset.x,
            deskOffset.y, contentRect.size.width, contentRect.size.height);
    }
    // A frameless picture gets a title bar to move it by, named for the application.
    bool titled = windowedMode() && !sheet && style == NSWindowStyleMaskBorderless && isPictureWindow(contentRect.size);
    if (titled) style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    // Carbon's rectangles are global with the origin at the top left of the main display.
    NSPoint corner = guestToCocoa(contentRect.origin.x, NSMaxY(contentRect));
    NSRect cocoa = NSMakeRect(corner.x, corner.y, contentRect.size.width, contentRect.size.height);
    __block NSWindow *made = nil;
    runOnMainThread(^{
        made = [[B32CarbonWindow alloc] initWithContentRect:cocoa styleMask:style backing:NSBackingStoreBuffered defer:NO];
        if (titled) {
            made.title = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: @"";
            // The green button takes the picture to full screen, scaled (the program's window stays where it was).
            made.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
        }
    });
    return made;
}

CWindow *portWindow(GuestAddr port) { return windowOf(port); }  // a window's port is the window

void writeRect(Call &c, GuestAddr out, NSRect r) {
    const int16_t fields[4] = {int16_t(r.origin.y), int16_t(r.origin.x), int16_t(NSMaxY(r)), int16_t(NSMaxX(r))};
    c.mem.writeArray<int16_t>(out, fields, 4);
}
NSRect readRect(Call &c, GuestAddr in) {
    int16_t t = c.mem.read<int16_t>(in), l = c.mem.read<int16_t>(in + 2), b = c.mem.read<int16_t>(in + 4), r = c.mem.read<int16_t>(in + 6);
    return NSMakeRect(l, t, r - l, b - t);
}
NSRect globalBounds(CWindow *w) {
    // A window drawn clear over the full-screen picture is where the program put it, over the picture's whole screen:
    // the mouse positions it is given are in that screen's coordinates (Peggle Deluxe takes its window's corner from
    // the mouse's, and its real place on the Mac's screen put every click 62 points low).
    if (w->window == coveringWindow && gameSize.width > 0) return NSMakeRect(0, 0, gameSize.width, gameSize.height);
    // In a window (B32_WINDOWED), the frame last seen to move, which changes with the desk: while the window is being
    // dragged its frame runs ahead of the move notifications that move the desk, and from it the program saw its
    // window move between them.
    // In full screen, the content where it was before.
    if (!NSIsEmptyRect(w->fullScreenFrom) && w->window == fullScreenWindow) {
        NSPoint corner = quartzToDesk(fullScreenContentFrom.origin);
        return NSMakeRect(corner.x, corner.y, fullScreenContentFrom.size.width, fullScreenContentFrom.size.height);
    }
    NSRect frame = w->window.frame;
    if (windowedMode() && !NSIsEmptyRect(w->hostFrame) && NSEqualSizes(w->hostFrame.size, frame.size)) frame = w->hostFrame;
    NSRect content = [w->window contentRectForFrameRect:frame];
    NSPoint corner = quartzToDesk(NSMakePoint(content.origin.x, screenTop() - NSMaxY(content)));
    return NSMakeRect(corner.x, corner.y, content.size.width, content.size.height);
}
// A window that moved: by the person (neither the program, its DragWindow nor the desk moving it), it takes the desk
// and the program's other windows with it in a window (B32_WINDOWED), and otherwise, dragged by its title bar with
// the button held, is marked for its picture to follow it (showWindowPixels).
void noteWindowMoved(NSWindow *ns) {
    for (auto &[handle, w] : windows) {
        if (w->window != ns) continue;
        if (!NSIsEmptyRect(w->fullScreenFrom)) return;  // going into, in or out of full screen: the program's place stays
        NSRect was = w->hostFrame;
        w->hostFrame = ns.frame;
        if (movingDesk || guestDragging || programMoving || NSIsEmptyRect(was)) return;
        // A window not shown and a sheet are not dragged: AppKit places them. Switch's question whether to overwrite a file moved the desk and all
        // its windows 37 points, and the main window's strip was then drawn over its controls.
        if (!ns.visible || ns.parentWindow) return;
        // Measured at the top left: a program's SizeWindow keeps that corner and moves the frame's origin with no move
        // notification, and measured at the origin, the next small move counted the resize too. Don't Look Back's
        // Flash projector grows its window from 87 x 115 to 655 x 619 and then is nudged 15 points, and its desk
        // jumped 489 points, its clicks then above the screen where Flash ignored them.
        CGFloat dx = ns.frame.origin.x - was.origin.x, dy = NSMaxY(ns.frame) - NSMaxY(was);
        // Every move the program didn't make takes the desk along, the button held or not: the last move of a drag
        // can come after the button is up, and left out, the desk and the window disagreed by its distance. The
        // program then saw its window move and drew its picture again over the old one, a little lower or to the
        // side each time (Subway Scramble, dragged by the maintainer on 9 December 2026).
        if (windowedMode()) {
            deskOffset.x += dx;
            deskOffset.y -= dy;
            moveAllWindowsBy(dx, dy, ns);
        } else if (NSEvent.pressedMouseButtons & 1) {
            w->userMoved = true;
        }
        return;
    }
}
void moveAllWindowsBy(CGFloat dx, CGFloat dy, NSWindow *except) {
    if (!dx && !dy) return;
    movingDesk = true;
    for (auto &[handle, w] : windows) {
        if (w->window == except) continue;
        NSRect frame = w->window.frame;
        [w->window setFrameOrigin:NSMakePoint(frame.origin.x + dx, frame.origin.y + dy)];
        w->hostFrame = w->window.frame;
    }
    movingDesk = false;
}

// --- pumping -----------------------------------------------------------------------------

unichar carbonCharacter(unichar c);
// A key's character in an EventRecord: Carbon's (the old control characters for AppKit's function keys and delete),
// in Mac Roman; 0 for one outside it.
uint8_t classicCharacter(unichar c) {
    c = carbonCharacter(c);
    if (c < 0x80) return uint8_t(c);
    UInt8 byte = 0;
    CFIndex used = 0;
    CFStringRef text = CFStringCreateWithCharacters(nullptr, &c, 1);
    bool ok = CFStringGetBytes(text, CFRangeMake(0, 1), kCFStringEncodingMacRoman, 0, false, &byte, 1, &used) == 1 && used == 1;
    CFRelease(text);
    return ok ? byte : 0;
}
struct PumpedEvent {
    bool valid = false;
    int16_t what = 0;
    uint32_t message = 0;
    uint16_t modifiers = 0;
    NSPoint where = NSZeroPoint;
    // For the guest that pulls events itself: any mouse event, moves included, as the Carbon event its
    // view would have had, or a modifier key's kEventRawKeyModifiersChanged (ReceiveNextEvent hands it over; anyone
    // else releases it).
    GuestAddr mouse = 0;
};

uint16_t carbonModifiers(NSEventModifierFlags flags) {
    uint16_t m = 0;
    if (flags & NSEventModifierFlagCommand) m |= 0x0100;
    if (flags & NSEventModifierFlagShift) m |= 0x0200;
    if (flags & NSEventModifierFlagCapsLock) m |= 0x0400;
    if (flags & NSEventModifierFlagOption) m |= 0x0800;
    if (flags & NSEventModifierFlagControl) m |= 0x1000;
    return m;
}

// The pointer on the real screen, from the top left of the first screen (Quartz's way).
NSPoint quartzMouse() {
    double sx, sy;
    bool down;
    if (b32::appkit::scriptedPointer(sx, sy, down)) return NSMakePoint(sx, sy);
    NSPoint p = NSEvent.mouseLocation;
    return NSMakePoint(p.x, screenTop() - p.y);
}
NSPoint globalMouse() { return quartzToGuest(quartzMouse()); }

// When the guest last pulled an event itself.
double lastGuestPull = 0;

GuestAddr keyboardEvent(NSEvent *event, uint32_t kind);
// A press on a toolbar's item, which the toolbar answers. The program has no event for it, as on a Mac: VISE X took one for a press in the title bar, and
// dragged its window.
bool onToolbarItem(NSEvent *event) {
    if (!event.window.toolbar.visible) return false;
    for (NSView *v = [event.window.contentView.superview hitTest:event.locationInWindow]; v; v = v.superview)
        if (strstr(object_getClassName(v), "ToolbarItemViewer")) return true;
    return false;
}
PumpedEvent pumpOne(double seconds, bool handedToGuest = true) {
    if (handedToGuest) b32::appkit::eventsRead = true;
    if (!NSThread.isMainThread) {
        // A guest that runs its event loop on a thread of its own (Torque's Improviso): AppKit hands out events
        // on the main thread only, so the pull is done there.
        __block PumpedEvent pulled;
        runOnMainThread(^{ pulled = pumpOne(seconds, handedToGuest); });
        return pulled;
    }
    b32::appkit::ensureCarbonApplication();
    if (handedToGuest) lastGuestPull = NSProcessInfo.processInfo.systemUptime;
    PumpedEvent out;
    @autoreleasepool {
        NSDate *until = seconds > 0 ? [NSDate dateWithTimeIntervalSinceNow:seconds] : NSDate.distantPast;
        NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
        if (!event) return out;
        out.where = globalMouse();
        out.modifiers = carbonModifiers(event.modifierFlags);
        switch (event.type) {
        case NSEventTypeKeyDown:
        case NSEventTypeKeyUp: {
            bool down = event.type == NSEventTypeKeyDown;
            noteKey(event.keyCode, down);
            NSString *chars = event.charactersIgnoringModifiers;
            uint8_t character = chars.length ? classicCharacter([chars characterAtIndex:0]) : 0;
            out.valid = true;
            out.what = down ? (event.isARepeat ? 5 : 3) : 4;
            out.message = uint32_t(character) | uint32_t(event.keyCode) << 8;
            break;
        }
        case NSEventTypeFlagsChanged: {
            static const struct { unsigned short key; NSEventModifierFlags flag; } kModifiers[] = {
                {55, NSEventModifierFlagCommand}, {56, NSEventModifierFlagShift}, {57, NSEventModifierFlagCapsLock},
                {58, NSEventModifierFlagOption}, {59, NSEventModifierFlagControl}};
            for (auto m : kModifiers) noteKey(m.key, event.modifierFlags & m.flag);
            break;
        }
        case NSEventTypeLeftMouseDown:
            out.valid = true;
            out.what = 1;
            break;
        case NSEventTypeLeftMouseUp:
            out.valid = true;
            out.what = 2;
            break;
        default: break;
        }
        if (handedToGuest) {
            uint32_t kind = 0;
            switch (event.type) {
            case NSEventTypeLeftMouseDown: case NSEventTypeRightMouseDown: case NSEventTypeOtherMouseDown: kind = kMouseDown; break;
            case NSEventTypeLeftMouseUp: case NSEventTypeRightMouseUp: case NSEventTypeOtherMouseUp: kind = kMouseUp; break;
            case NSEventTypeMouseMoved: kind = kMouseMoved; break;
            case NSEventTypeLeftMouseDragged: case NSEventTypeRightMouseDragged: case NSEventTypeOtherMouseDragged: kind = kMouseDragged; break;
            case NSEventTypeScrollWheel: kind = kMouseWheelMoved; break;
            default: break;
            }
            if (kind && event.window) {
                NSView *view = gameView && gameView.window == event.window ? gameView : event.window.contentView;
                out.mouse = mouseEvent(view, event, kind);
            }
            // A modifier key alone has no EventRecord, but a guest pulling Carbon events gets
            // kEventRawKeyModifiersChanged for it, in the same field: ClanLib's handler turns the modifiers into key
            // presses (MindWall's menu selects with "control").
            if (event.type == NSEventTypeFlagsChanged) out.mouse = keyboardEvent(event, kModifiersChanged);
        }
        if (event.type == NSEventTypeLeftMouseDown && onToolbarItem(event)) {
            if (out.mouse) releaseEvent(runtime(), out.mouse);
            out = {};
        }
        handingEventToGuest = handedToGuest;
        [NSApp sendEvent:event];
        handingEventToGuest = false;
        [NSApp updateWindows];
    }
    return out;
}

// --- events for a guest whose handlers wait on an event loop ---------------------------------------

// The target an event in `view` starts at: its window's, or the application's for the game view.
GuestAddr targetOf(NSView *view) {
    for (auto &[handle, window] : windows)
        if (window->window == view.window) return window->target;
    return applicationTarget;
}
// An HIPoint: two floats, kept in the guest's byte order.
void setPoint(GuestAddr event, uint32_t name, double x, double y) {
    const float values[2] = {float(x), float(y)};
    uint32_t words[2];
    std::memcpy(words, values, sizeof words);
    for (uint32_t &word : words) word = GuestMemory::inGuestOrder(word);
    setParamBytes(event, name, words, sizeof words);
}
// The buttons down after a mouse event, one bit each (kEventParamMouseChord): the state from the event itself for its button, as the
// Mac's own state is a later one by the time the program reads the event, and a scripted press never changes it.
uint32_t buttonsAt(NSEvent *event, uint32_t kind) {
    double x, y;
    bool down = false;
    uint32_t held = b32::appkit::scriptedPointer(x, y, down) ? (down ? 1u : 0u) : uint32_t(NSEvent.pressedMouseButtons);
    if (kind == kMouseDown || kind == kMouseDragged) held |= 1u << event.buttonNumber;
    else if (kind == kMouseUp) held &= ~(1u << event.buttonNumber);
    return held;
}
void deliverMouse(NSView *view, NSEvent *event, uint32_t kind) {
    GuestAddr target = targetOf(view);
    if (getenv("B32_TRACE_EVENTS"))
        log("mouse event %u in %s to target 0x%x%s (window key %d, application active %d)", kind, object_getClassName(view), target,
            handingEventToGuest ? " (handed to the guest's own loop)" : "", view.window.isKeyWindow, NSApp.isActive);
    if (handingEventToGuest || !target) return;
    GuestAddr carbon = mouseEvent(view, event, kind);
    int32_t result = dispatchTo(carbon, target);
    releaseEvent(runtime(), carbon);
    if (kind == kMouseDown && result == kEventNotHandled) clickContent(view, event, target);
}
// A press that the program's mouse handlers leave, in a compositing window: the standard window handler gives it to the view
// under the pointer (CarbonEvents.h). kEventControlHitTest (3) gives the part pressed. With a part, the view is sent
// kEventControlClick (13), and when it leaves that alone, kEventControlTrack (51), and kEventControlHit (1) for the part
// it tracked. Only for views of the program's own classes. Gene Pool takes the hit test itself for its press.
void clickView(NSView *content, NSEvent *event) {
    const NSPoint at = [content convertPoint:event.locationInWindow fromView:nil];
    CControl *control = nullptr;
    NSView *hit = nil;
    for (NSView *sub in content.subviews.reverseObjectEnumerator) {
        if (sub.hidden || !NSPointInRect(at, sub.frame)) continue;
        hit = deepestControlView(sub, [content convertPoint:at toView:sub]);
        if (hit) break;
    }
    if (auto found = hit ? controlByView.find(hit) : controlByView.end(); found != controlByView.end()) control = found->second;
    if (!control || !control->ownClass || !control->target) return;
    Runtime &rt = runtime();
    const GuestAddr handle = control->handle, target = control->target;
    NSPoint local = [hit convertPoint:event.locationInWindow fromView:nil];
    if (!hit.isFlipped) local.y = hit.bounds.size.height - local.y;
    auto send = [&](uint32_t kind, NSPoint where, int16_t &part) {
        GuestAddr sent = makeEvent(rt, kClassControl, kind);
        setParam<uint32_t>(sent, kDirectObject, handle);
        setPoint(sent, kMouseLocationParam, where.x, where.y);
        setParam<uint32_t>(sent, kWindowRefParam, control->window ? control->window->handle : 0);
        setParam<uint32_t>(sent, kModifiersParam, carbonModifiers(event.modifierFlags));
        setParam<uint16_t>(sent, kMouseButtonParam, uint16_t(event.buttonNumber + 1));
        setParam<uint32_t>(sent, kClickCountParam, uint32_t(event.clickCount));
        setParam<uint32_t>(sent, kMouseChordParam, buttonsAt(event, kMouseDown));
        setParam<int16_t>(sent, fourCC("cprt"), part);
        const int32_t result = dispatchTo(sent, target, false);
        if (auto &bytes = events[sent]->params[fourCC("cprt")]; bytes.size() >= 2) {
            int16_t value;
            std::memcpy(&value, bytes.data(), 2);
            part = int16_t(GuestMemory::inGuestOrder(value));
        }
        releaseEvent(rt, sent);
        return result;
    };
    int16_t part = 0;
    if (send(3, local, part) == kEventNotHandled || !part || !controls.count(handle)) return;
    if (send(13, globalMouse(), part) != kEventNotHandled || !controls.count(handle)) return;
    int16_t tracked = part;
    if (send(51, local, tracked) == kEventNotHandled || !tracked || !controls.count(handle)) return;
    send(1, local, tracked);
}
// A press in a window's content that the program's mouse handlers leave: Carbon's standard window handler sends the
// window kEventWindowClickContentRgn (37), unless the window is compositing (CarbonEvents.h), with the parameters the
// header lists. Flash Player 10's projector (Don't Look Back, Windosill) answers a click there and nowhere else: its
// kEventMouseDown handler reads the place and returns eventNotHandledErr, and before this no click reached the film.
bool clickContent(NSView *view, NSEvent *event, GuestAddr target) {
    if (view != view.window.contentView) return false;
    for (auto &[handle, w] : windows) {
        if (w->window != view.window || w->target != target) continue;
        if (w->compositing) return clickView(view, event), false;
        Runtime &rt = runtime();
        GuestAddr click = makeEvent(rt, kClassWindow, 37);
        NSPoint local = [view convertPoint:event.locationInWindow fromView:nil], where = globalMouse();
        NSRect frame = view.window.frame, content = [view.window contentRectForFrameRect:frame];
        setParam<uint32_t>(click, kDirectObject, handle);
        setParam<uint32_t>(click, kWindowRefParam, handle);
        setPoint(click, kMouseLocationParam, where.x, where.y);
        // kEventParamWindowMouseLocation: from the top left of the window's structure, its title bar included.
        setPoint(click, kWindowMouseLocationParam, local.x, local.y + NSMaxY(frame) - NSMaxY(content));
        setParam<uint16_t>(click, fourCC("wpar"), 3);  // kEventParamWindowPartCode: inContent
        setParam<uint32_t>(click, kModifiersParam, carbonModifiers(event.modifierFlags));
        setParam<uint16_t>(click, kMouseButtonParam, uint16_t(event.buttonNumber + 1));
        setParam<uint32_t>(click, kClickCountParam, uint32_t(event.clickCount));
        setParam<uint32_t>(click, kMouseChordParam, buttonsAt(event, kMouseDown));
        // Left alone, it is followed by kEventWindowHandleContentClick (85) with the same parameters, for the click a
        // window's content has itself (CarbonEvents.h). Apeiron X's menu answers that one alone.
        int32_t result = dispatchTo(click, target);
        if (result == kEventNotHandled) {
            events[click]->kind = 85;
            result = dispatchTo(click, target);
        }
        releaseEvent(rt, click);
        return result != kEventNotHandled;
    }
    return false;
}
// The Carbon mouse event for an AppKit one in `view`.
GuestAddr mouseEvent(NSView *view, NSEvent *event, uint32_t kind) {
    Runtime &rt = runtime();
    GuestAddr carbon = makeEvent(rt, kClassMouse, kind);
    // Where in the view, from its top left; for the game view, in the screen the game believes in.
    NSPoint local = [view convertPoint:event.locationInWindow fromView:nil];
    NSPoint where = globalMouse();
    double scaleX = 1, scaleY = 1;
    if (view == gameView && gameSize.width > 0 && view.bounds.size.width > 0) {
        scaleX = gameSize.width / view.bounds.size.width;
        scaleY = gameSize.height / view.bounds.size.height;
        local = NSMakePoint(local.x * scaleX, local.y * scaleY);
        where = local;
    }
    setPoint(carbon, kMouseLocationParam, where.x, where.y);
    // From the top left of the window's structure, its title bar and toolbar included, and the part of the window (3, inContent; CarbonEvents.h). Beyond Compare converts the point
    // from the window to a view, and every press on its toolbar was a title bar too high.
    const NSRect whole = view.window.frame, inside = view.window ? [view.window contentRectForFrameRect:whole] : NSZeroRect;
    const CGFloat bar = view.window && view == view.window.contentView ? NSMaxY(whole) - NSMaxY(inside) : 0;
    setPoint(carbon, kWindowMouseLocationParam, local.x, local.y + bar);
    if (local.y >= 0) setParam<uint16_t>(carbon, fourCC("wpar"), 3);
    // kEventParamWindowRef, "the window under the mouse" (CarbonEvents.h), which the dispatcher sends it to.
    for (auto &[handle, window] : windows)
        if (window->window == view.window) setParam<uint32_t>(carbon, kWindowRefParam, handle);
    setParam<uint32_t>(carbon, kModifiersParam, carbonModifiers(event.modifierFlags));
    setParam<uint32_t>(carbon, kMouseChordParam, buttonsAt(event, kind));
    if (kind == kMouseWheelMoved) {
        bool vertical = event.scrollingDeltaY != 0 || event.scrollingDeltaX == 0;
        double delta = vertical ? event.scrollingDeltaY : event.scrollingDeltaX;
        setParam<uint16_t>(carbon, kWheelAxisParam, vertical ? 1 : 0);
        setParam<int32_t>(carbon, kWheelDeltaParam, delta > 0 ? 1 : delta < 0 ? -1 : 0);
    } else {
        // Carbon numbers the buttons left, right, middle; AppKit left, right, then the others.
        setParam<uint16_t>(carbon, kMouseButtonParam, uint16_t(event.buttonNumber + 1));
        setPoint(carbon, kMouseDeltaParam, event.deltaX * scaleX, event.deltaY * scaleY);
        if (kind == kMouseDown || kind == kMouseUp) setParam<uint32_t>(carbon, kClickCountParam, uint32_t(event.clickCount));
    }
    return carbon;
}
// The character Carbon gives for a key: AppKit's function-key code points and its delete are the old
// control characters there.
unichar carbonCharacter(unichar c) {
    switch (c) {
    case NSDeleteCharacter: return 0x08;
    case NSUpArrowFunctionKey: return 0x1E;
    case NSDownArrowFunctionKey: return 0x1F;
    case NSLeftArrowFunctionKey: return 0x1C;
    case NSRightArrowFunctionKey: return 0x1D;
    case NSDeleteFunctionKey: return 0x7F;
    case NSHomeFunctionKey: return 0x01;
    case NSEndFunctionKey: return 0x04;
    case NSPageUpFunctionKey: return 0x0B;
    case NSPageDownFunctionKey: return 0x0C;
    default: return c;
    }
}
// The Carbon keyboard event for an AppKit key event.
GuestAddr keyboardEvent(NSEvent *event, uint32_t kind) {
    GuestAddr carbon = makeEvent(runtime(), kClassKeyboard, kind);
    // A modifiers-changed event has the modifiers alone (and AppKit raises an exception for a flags-changed event's
    // characters).
    if (kind == kModifiersChanged) {
        setParam<uint32_t>(carbon, kModifiersParam, carbonModifiers(event.modifierFlags));
        return carbon;
    }
    NSString *chars = event.charactersIgnoringModifiers;
    setParam<uint32_t>(carbon, kKeyCodeParam, event.keyCode);
    setParam<uint8_t>(carbon, kMacCharParam, chars.length ? uint8_t(carbonCharacter([chars characterAtIndex:0])) : 0);
    setParam<uint32_t>(carbon, kModifiersParam, carbonModifiers(event.modifierFlags));
    // kEventParamKeyUnicodes: "identical to the TextInput event's kEventParamTextInputSendText" (CarbonEvents.h).
    // OIS, the input library of Ogre games (Tiny Tumblers), reads each key's character from it.
    if (NSString *typed = event.characters; typed.length) {
        std::vector<unichar> units(typed.length);
        [typed getCharacters:units.data() range:NSMakeRange(0, typed.length)];
        for (unichar &unit : units) unit = GuestMemory::inGuestOrder(carbonCharacter(unit));
        setParamBytes(carbon, kKeyUnicodesParam, units.data(), units.size() * sizeof(unichar));
    }
    return carbon;
}
void deliverKey(NSView *view, NSEvent *event, uint32_t kind) {
    GuestAddr target = targetOf(view);
    if (handingEventToGuest || !target) return;
    Runtime &rt = runtime();
    GuestAddr carbon = keyboardEvent(event, kind);
    int32_t result = dispatchTo(carbon, target);
    if (getenv("B32_TRACE_EVENTS"))
        log("key event %u (key %u) in %s to target 0x%08x: %d", kind, event.keyCode, object_getClassName(view), target, result);
    // A key press nobody took as a key becomes text: the characters typed, with the key event they came from.
    NSString *typed = kind == kModifiersChanged ? nil : event.characters;
    if (result == kEventNotHandled && kind != kKeyUp && typed.length && !(event.modifierFlags & NSEventModifierFlagCommand)) {
        GuestAddr text = makeEvent(rt, kClassTextInput, kTextInputUnicodeForKeyEvent);
        std::vector<unichar> units(typed.length);
        [typed getCharacters:units.data() range:NSMakeRange(0, typed.length)];
        for (unichar &unit : units) unit = GuestMemory::inGuestOrder(carbonCharacter(unit));
        setParamBytes(text, kTextInputTextParam, units.data(), units.size() * sizeof(unichar));
        setParam<uint32_t>(text, kTextInputKeyEventParam, carbon);
        int32_t textResult = dispatchTo(text, target);
        if (getenv("B32_TRACE_EVENTS")) log("text input event for key %u: %d", event.keyCode, textResult);
        releaseEvent(rt, text);
    }
    releaseEvent(rt, carbon);
}
}  // namespace
bool b32::appkit::programMovesWindow() { return programMoving; }

// AppKit opens an untitled document at launch when Info.plist has an NSDocumentClass, and a Carbon program with one there has no
// such class: DiskCatalogMaker began with "No document could be created." A program's delegate takes this one's place.
@interface B32CarbonAppDelegate : NSObject <NSApplicationDelegate>
@end
@implementation B32CarbonAppDelegate
- (BOOL)applicationShouldOpenUntitledFile:(NSApplication *)application { return NO; }
- (BOOL)applicationShouldHandleReopen:(NSApplication *)application hasVisibleWindows:(BOOL)visible { return NO; }
@end
namespace {
void eraseWindowPixels(CWindow *w, NSRect part = NSZeroRect);
}
namespace b32::appkit {
void onMainThread(void (^work)(void)) { runOnMainThread(work); }


void ensureCarbonApplication() {
    static bool done = false;
    if (done) return;
    done = true;
    if (getenv("B32_TRACE_WINDOWS")) {
        Cpu *cpu = Runtime::currentCpu();
        log("the application made and launched for Carbon (guest return address 0x%08x)", cpu ? cpu->returnAddress() : 0);
    }
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
    if (!NSApp.delegate) NSApp.delegate = [[B32CarbonAppDelegate alloc] init];
    [NSApp finishLaunching];
    [NSApp activateIgnoringOtherApps:YES];
}
NSView *carbonViewForPort(GuestAddr port) {
    CWindow *w = portWindow(port);
    return w ? w->content : nil;
}
GuestAddr windowRefForCocoaWindow(Runtime &rt, NSWindow *ns) {
    for (auto &[handle, w] : windows)
        if (w->window == ns) return handle;
    auto *window = new CWindow{};
    // A port like registerWindow's, without taking over the content view or the delegate.
    window->handle = newWindowRecord(rt);
    // Kept alive while its record is: a program closes its own window, which AppKit then frees, and the picture
    // queued for the record still asks for its frame. A Unity 3 player closes its first window and opens another
    // (its windowRef taken for both): TouchFly, Ballistic and Bouncy Toys ended with a segfault in
    // showWindowPixels, with no crash report kept, 4 to 6 s in (8 December 2026). A window at a freed one's
    // address would also have been taken for it.
    window->window = [ns retain];
    window->content = [ns.contentView retain];
    window->cocoa = true;
    windows[window->handle] = window;
    b32::appkit::syncWindowPort(rt, window->handle);
    // Its place in the screen's pixels starts as the window's own background, there and wherever it is put before it shows. REALbasic
    // draws only its controls' labels in the port, and Xport's windows were black under them.
    if (NSColor *colour = [ns.backgroundColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace]; colour && colour.alphaComponent > 0.5)
        window->contentColor = uint32_t(lround(colour.redComponent * 255)) << 16 | uint32_t(lround(colour.greenComponent * 255)) << 8 |
                               uint32_t(lround(colour.blueComponent * 255));
    void (^erase)(void) = ^{
        b32::appkit::syncWindowPort(runtime(), window->handle);
        eraseWindowPixels(window);
    };
    // A window already shown has the same start (DayCalc's buttons, drawn by a REALbasic plug-in).
    erase();
    if (!ns.visible) {
        for (NSNotificationName name in @[NSWindowDidMoveNotification, NSWindowDidResizeNotification])
            [NSNotificationCenter.defaultCenter addObserverForName:name object:ns queue:nil usingBlock:^(NSNotification *) {
                if (!ns.visible) erase();
            }];
    }
    return window->handle;
}
namespace {
int requestedWidth = 0, requestedHeight = 0;
}
void setRequestedDisplaySize(int width, int height) {
    requestedWidth = width;
    requestedHeight = height;
}
namespace {
// A Carbon window as large as the game's screen, shown before the full-screen picture was made, lay under it on a
// real Mac (the captured display covered it): drawn clear, passing clicks to the picture. ShowWindow's
// clearIfUnderFullScreen does this for one shown after. Worms Reloaded shows its 1024 x 768 window, then sets the mode;
// its window stayed in front of the windowed picture, and clicks went to it, with the mouse's place in the real
// screen's coordinates, not the game's (Decline and Apply Changes and Exit were never chosen).
void clearCarbonWindowsUnderPicture(NSWindow *picture) {
    for (auto &[handle, w] : windows) {
        NSWindow *ns = w->window;
        if (ns == picture || !ns.visible || ns.alphaValue == 0 || [ns isKindOfClass:[NSPanel class]]) continue;
        NSRect g = globalBounds(w);
        if (g.size.width < gameSize.width || g.size.height < gameSize.height) continue;
        log("window '%s' was shown before the full-screen picture: drawn clear under it", ns.title.UTF8String ?: "");
        ns.alphaValue = 0;
        ns.ignoresMouseEvents = YES;
        setCoveringWindow(ns);
    }
}
void keepUnderPicture(NSWindow *under, NSWindow *picture) {
    if (!under || under == picture || !under.visible || [under isKindOfClass:[NSPanel class]]) return;
    log("window '%s' is under the full-screen picture: drawn clear, and kept key and main", under.title.UTF8String ?: "");
    under.alphaValue = 0;
    under.ignoresMouseEvents = YES;
    setCoveringWindow(under);
    [under makeKeyAndOrderFront:nil];
    // AppKit raises when a window that cannot be main is made so (Lost Souls' borderless Cocoa window).
    if (under.canBecomeMainWindow) [under makeMainWindow];
}
}  // namespace
NSView *carbonFullScreenView(int &width, int &height) {
    if (!NSThread.isMainThread) {  // aglSetFullScreen from a game thread (Torque's Improviso)
        __block NSView *view = nil;
        __block int w = width, h = height;
        runOnMainThread(^{ view = carbonFullScreenView(w, h); });
        width = w;
        height = h;
        return view;
    }
    static NSWindow *window = nil;
    if (!window) {
        ensureCarbonApplication();
        // A Cocoa program's own window, key when its full-screen context is made (Avernum 6 orders it front and then
        // calls CGLSetFullScreen): on a Mac of the time it lay under the picture and stayed key and main. Here it is
        // drawn clear and kept so, or the program finds its window isn't main any more and waits as if put away.
        NSWindow *under = NSApp.keyWindow ?: NSApp.mainWindow;
        // None key or main yet (Sam & Max Season 3 goes full screen from its view's first -prepareOpenGL, before its
        // window is made key): the frontmost one shown, which otherwise stayed over or beside the picture.
        if (!under)
            for (NSWindow *w in NSApp.orderedWindows)
                if (w.visible && ![w isKindOfClass:[NSPanel class]]) {
                    under = w;
                    break;
                }
        for (auto &[handle, w] : windows)
            if (w->window == under) under = nil;  // a Carbon window: ShowWindow's clearIfUnderFullScreen takes it
        bool windowed = getenv("B32_WINDOWED") || [[NSBundle.mainBundle objectForInfoDictionaryKey:@"B32Windowed"] boolValue];
        if (windowed) {
            if (width <= 0 || height <= 0) {
                width = requestedWidth > 0 ? requestedWidth : 1024;
                height = requestedHeight > 0 ? requestedHeight : 768;
            }
            NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
            window = [[B32GameWindow alloc] initWithContentRect:NSMakeRect(0, 0, width, height) styleMask:style backing:NSBackingStoreBuffered defer:NO];
            window.title = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: @"Bridge32";
            window.releasedWhenClosed = NO;
            [window center];
            window.contentView = [[B32CarbonContent alloc] initWithFrame:window.contentView.bounds];
            window.acceptsMouseMovedEvents = YES;
            [window makeKeyAndOrderFront:nil];
            [window makeFirstResponder:window.contentView];
            gameView = window.contentView;
            gameSize = NSMakeSize(width, height);
            keepUnderPicture(under, window);
            clearCarbonWindowsUnderPicture(window);
            return window.contentView;
        }
        // Full screen as it was before Lion gave it a space of its own: a borderless window over the whole
        // display, with the menu bar and the Dock put away while the game is active. The screen the game believes
        // in is the mode it asked for (or else the one there is), and its picture is scaled to the display
        // at that shape, with black beside it where the display's shape differs.
        NSRect screen = NSScreen.mainScreen.frame;
        if (width <= 0 || height <= 0) {
            width = requestedWidth > 0 ? requestedWidth : int(screen.size.width);
            height = requestedHeight > 0 ? requestedHeight : int(screen.size.height);
        }
        window = [[B32GameWindow alloc] initWithContentRect:screen styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        // The normal level, with the menu bar and Dock hidden (only while the application is active): over the menu
        // bar, a game that hung left nothing to click, and the Mac had to be restarted (appkit.mm, setLevel:).
        window.level = NSNormalWindowLevel;
        window.backgroundColor = NSColor.blackColor;
        window.releasedWhenClosed = NO;
        window.acceptsMouseMovedEvents = YES;
        double scale = std::min(screen.size.width / width, screen.size.height / height);
        NSSize fitted = NSMakeSize(std::floor(width * scale), std::floor(height * scale));
        NSRect frame = NSMakeRect(std::floor((screen.size.width - fitted.width) / 2), std::floor((screen.size.height - fitted.height) / 2),
                                  fitted.width, fitted.height);
        gameView = [[B32CarbonContent alloc] initWithFrame:frame];
        gameSize = NSMakeSize(width, height);
        [window.contentView addSubview:gameView];
        NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
        [window makeKeyAndOrderFront:nil];
        [window makeFirstResponder:gameView];
        keepUnderPicture(under, window);
        clearCarbonWindowsUnderPicture(window);
    } else {
        // A later mode of another size (SDL 1.2 sets its video mode again, Lazarus GameMaker runners at 640 x 480 and
        // then the room's size): the picture takes the new size; it kept the first, and the game drew a 1024 x 768
        // picture of which 640 x 480 was kept (Stench Mechanics).
        int wantW = width > 0 ? width : requestedWidth, wantH = height > 0 ? height : requestedHeight;
        if (wantW > 0 && wantH > 0 && (wantW != int(gameSize.width) || wantH != int(gameSize.height))) {
            gameSize = NSMakeSize(wantW, wantH);
            if (gameView == window.contentView) {
                [window setContentSize:NSMakeSize(wantW, wantH)];
                [window center];
            } else {
                NSRect screen = NSScreen.mainScreen.frame;
                double scale = std::min(screen.size.width / wantW, screen.size.height / wantH);
                NSSize fitted = NSMakeSize(std::floor(wantW * scale), std::floor(wantH * scale));
                gameView.frame = NSMakeRect(std::floor((screen.size.width - fitted.width) / 2),
                                            std::floor((screen.size.height - fitted.height) / 2), fitted.width, fitted.height);
            }
        }
        width = int(gameSize.width);
        height = int(gameSize.height);
    }
    return gameView;
}
// These events go to the guest's handlers, as nothing here hands them to it.
void pumpCarbonEvents(double seconds) { pumpOne(seconds, false); }
// Set while a present pumps the host's events: Carbon fired an event-loop timer only while the program ran its event
// loop (ReceiveNextEvent, RunApplicationEventLoop and the like), never inside aglSwapBuffers, so InstallEventLoopTimer's
// timers hold their call until the next pump the program asked for (Depths of Peril installs its frame timer, shows
// a first frame and only then makes the objects the timer uses).
bool presentPumping = false;
bool eventsRead = false;  // the program has read events, or runs its event loop
namespace {
// The main run loop's nesting depth and when its outermost level last turned (timers or sources about to run).
// A guest that returns to the run loop between frames (Unity 2.5 from NSApplicationMain, its player loop on a
// timer) has its events handled there, between frames; one handled at the present landed in the middle of Unity's
// frame, after its scripts had looked for clicks and just before InputEndFrame cleared them (A Tack!, iminacave).
int runLoopDepth = 0;
double lastOuterTurn = -10;
__attribute__((constructor)) void watchRunLoopTurns() {
    CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
        nullptr, kCFRunLoopEntry | kCFRunLoopExit | kCFRunLoopBeforeTimers | kCFRunLoopBeforeSources, true, 0,
        ^(CFRunLoopObserverRef, CFRunLoopActivity activity) {
            if (activity == kCFRunLoopEntry) runLoopDepth++;
            else if (activity == kCFRunLoopExit) runLoopDepth--;
            else if (runLoopDepth == 1) lastOuterTurn = NSProcessInfo.processInfo.systemUptime;
            if (activity == kCFRunLoopBeforeSources && NSApp.running) eventsRead = true;
        });
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
}
}  // namespace
void pumpForPresent() {
    // A view drawn with GL swaps from its draw handler, and the events let in there had the same handler run inside itself (Model2Icon).
    if (drawingView) return;
    if (NSProcessInfo.processInfo.systemUptime - lastGuestPull < 1) return;
    if (NSProcessInfo.processInfo.systemUptime - lastOuterTurn < 0.5) return;
    presentPumping = true;
    pumpOne(0, false);
    presentPumping = false;
}

namespace {
int emulatedWidth = 0, emulatedHeight = 0;
NSWindow *emulatedWindow = nil;
}  // namespace
void setEmulatedDisplayMode(int width, int height) {
    int wasWidth = emulatedWidth, wasHeight = emulatedHeight;
    emulatedWidth = width > 0 && height > 0 ? width : 0;
    emulatedHeight = width > 0 && height > 0 ? height : 0;
    if (emulatedWidth == wasWidth && emulatedHeight == wasHeight) return;
    if (emulatedWidth)
        log("display mode %d x %d emulated on the %g x %g screen", width, height, NSScreen.mainScreen.frame.size.width,
            NSScreen.mainScreen.frame.size.height);
    else
        log("display mode back to the screen's");
}
bool emulatedDisplaySize(int &width, int &height) {
    if (!emulatedWidth) return false;
    width = emulatedWidth;
    height = emulatedHeight;
    return true;
}
bool gameDisplaySize(int &width, int &height) {
    if (emulatedDisplaySize(width, height)) return true;
    if (!gameView || gameSize.width <= 0 || gameSize.height <= 0) return false;
    width = int(gameSize.width);
    height = int(gameSize.height);
    return true;
}
NSWindow *emulatedDisplayWindow() { return emulatedWidth ? emulatedWindow : nil; }
void setEmulatedDisplayWindow(NSWindow *window) { emulatedWindow = window; }
CGPoint toEmulatedWindowPoint(CGPoint point) {
    NSWindow *window = emulatedDisplayWindow();
    if (!window) return point;
    NSSize real = window.frame.size;
    return NSMakePoint(point.x * emulatedWidth / real.width, point.y * emulatedHeight / real.height);
}

CGPoint gameScreenPoint(CGPoint point) {
    if (NSWindow *window = emulatedDisplayWindow()) {
        // Quartz's top-left origin is the same corner on the emulated display and the real one.
        NSRect real = window.frame;
        return CGPointMake(point.x * real.size.width / emulatedWidth, point.y * real.size.height / emulatedHeight);
    }
    if (!gameView || gameSize.width <= 0 || gameSize.height <= 0) return point;
    NSSize bounds = gameView.bounds.size;
    NSPoint inView = NSMakePoint(point.x * bounds.width / gameSize.width, point.y * bounds.height / gameSize.height);
    NSPoint onScreen = [gameView.window convertPointToScreen:[gameView convertPoint:inView toView:nil]];
    // Quartz measures down from the top of the first screen.
    return CGPointMake(onScreen.x, NSScreen.screens.firstObject.frame.size.height - onScreen.y);
}

// The other way: a point on the real screen (Quartz, from the top left of the first screen) on the display a
// full-screen game believes in, for a GetMouse with no window of the game's as the port (Nanosaur 2's menu
// cursor). False when the game has no such display.
bool screenToGamePoint(CGPoint point, CGPoint &out) {
    double top = NSScreen.screens.firstObject.frame.size.height;
    if (NSWindow *window = emulatedDisplayWindow()) {
        NSRect content = [window contentRectForFrameRect:window.frame];
        out = CGPointMake((point.x - content.origin.x) * emulatedWidth / content.size.width,
                          (point.y - (top - NSMaxY(content))) * emulatedHeight / content.size.height);
        return true;
    }
    if (!gameView || gameSize.width <= 0 || gameSize.height <= 0 || !gameView.window) return false;
    NSPoint inWindow = [gameView.window convertPointFromScreen:NSMakePoint(point.x, top - point.y)];
    NSPoint inView = [gameView convertPoint:inWindow fromView:nil];
    NSSize bounds = gameView.bounds.size;
    if (bounds.width <= 0 || bounds.height <= 0) return false;
    double y = gameView.isFlipped ? inView.y : bounds.height - inView.y;
    out = CGPointMake(inView.x * gameSize.width / bounds.width, y * gameSize.height / bounds.height);
    return true;
}

bool gameMouseLocation(CGPoint &out) {
    double sx, sy;
    bool down;
    CGPoint quartz;
    if (scriptedPointer(sx, sy, down)) {
        quartz = CGPointMake(sx, sy);
    } else {
        NSPoint p = NSEvent.mouseLocation;
        quartz = CGPointMake(p.x, NSScreen.screens.firstObject.frame.size.height - p.y);
    }
    CGPoint game;
    if (!screenToGamePoint(quartz, game)) return false;
    double height = emulatedDisplayWindow() ? emulatedHeight : gameSize.height;
    out = CGPointMake(game.x, height - game.y);
    return true;
}

}  // namespace b32::appkit

using b32::appkit::ensureCarbonApplication;

// --- nib references ------------------------------------------------------------------------

namespace {
void createNibReference(b32::Call &c, NSString *name, GuestAddr out, NSBundle *bundle = NSBundle.mainBundle);
}
// OSStatus CreateNibReference(CFStringRef name, IBNibRef *out)
B32_THUNK(_CreateNibReference) {
    NSString *name = object(c);
    createNibReference(c, name, c.args.ptr());
}
// OSStatus CreateNibReferenceWithCFBundle(CFBundleRef bundle, CFStringRef name, IBNibRef *out): the nib in that
// bundle (Nanosaur 2 passes CFBundleGetMainBundle(); Freeverse's Locksmith.framework, in Sim Stapler Arena, passes
// its own, from CFBundleGetBundleWithIdentifier, for its registration window). The main bundle when it is NULL.
B32_THUNK(_CreateNibReferenceWithCFBundle) {
    id given = object(c);
    NSBundle *bundle = NSBundle.mainBundle;
    if (given && CFGetTypeID((__bridge CFTypeRef)given) == CFBundleGetTypeID() &&
        (__bridge CFBundleRef)given != CFBundleGetMainBundle()) {
        CFURLRef url = CFBundleCopyBundleURL((__bridge CFBundleRef)given);
        if (url) {
            if (NSBundle *found = [NSBundle bundleWithURL:(__bridge NSURL *)url]) bundle = found;
            CFRelease(url);
        }
    }
    NSString *name = object(c);
    createNibReference(c, name, c.args.ptr(), bundle);
}
namespace {
void createNibReference(b32::Call &c, NSString *name, GuestAddr out, NSBundle *bundle) {
    // Localized, so it's found under English.lproj; the nib is a folder.
    NSString *nib = [bundle pathForResource:name ofType:@"nib"];
    NSString *path = [nib stringByAppendingPathComponent:@"objects.xib"];
    NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
    // These files are Mac Roman, without saying so, and those of later versions of Interface Builder UTF-8 (Angband's "Open...").
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (data && !text) text = [[NSString alloc] initWithData:data encoding:NSMacOSRomanStringEncoding];
    // They also hold raw control characters (key equivalents), which XML forbids.
    static NSRegularExpression *control = [[NSRegularExpression regularExpressionWithPattern:@"[\\x00-\\x08\\x0B\\x0C\\x0E-\\x1F]" options:0 error:nil] retain];
    if (text) text = [control stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@""];
    // And ones written as numbers, which are no better to the parser. The Escape key of a menu item is &#27; (JES Deinterlacer), and goes
    // through the parser as a private character, U+E01B.
    text = [text stringByReplacingOccurrencesOfString:@"&#27;" withString:@"\uE01B"];
    static NSRegularExpression *numbered = [[NSRegularExpression regularExpressionWithPattern:@"&#(?:0*(?:[0-8]|1[124-9]|2[0-9]|3[01])|x0*(?:[0-8bBcCeEfF]|1[0-9a-fA-F]));"
                                                                                      options:0 error:nil] retain];
    if (text) text = [numbered stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@""];
    NSXMLDocument *doc = text ? [[NSXMLDocument alloc] initWithXMLString:text options:0 error:nil] : nil;
    if (!doc) {
        log("CreateNibReference(%s): no readable objects.xib", name.UTF8String);
        c.ret(uint32_t(kBadNib));
        return;
    }
    GuestAddr handle = newHandle(c);
    nibs[handle] = doc;
    c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
}  // namespace
B32_THUNK(_DisposeNibReference) {
    GuestAddr handle = c.args.ptr();
    [nibs[handle] release];
    nibs.erase(handle);
    c.heap.free(handle);
}
namespace {
bool menuBarFromNib = false;  // the bar shown is a nib's, whose menus are not in `menuBar`
}
// OSStatus SetMenuBarFromNib(IBNibRef, CFStringRef name)
B32_THUNK(_SetMenuBarFromNib) {
    ensureCarbonApplication();
    GuestAddr handle = c.args.ptr();
    NSString *name = object(c);
    NSXMLDocument *doc = nibs[handle];
    NSXMLElement *e = namedObject(doc, name);
    if (!e) {
        c.ret(uint32_t(kBadNib));
        return;
    }
    appTarget(c);
    NSApp.mainMenu = buildMenu(c, doc, e)->menu;
    menuBarFromNib = true;
    c.ret(0);
}
// OSStatus CreateMenuFromNib(IBNibRef, CFStringRef name, MenuRef *out): the nib's menu, in no menu bar yet.
B32_THUNK(_CreateMenuFromNib) {
    ensureCarbonApplication();
    NSXMLDocument *doc = nibs[c.args.ptr()];
    NSString *name = object(c);
    GuestAddr out = c.args.ptr();
    NSXMLElement *e = namedObject(doc, name);
    if (out) c.mem.write<uint32_t>(out, 0);
    if (!e) return c.ret(uint32_t(kBadNib));
    appTarget(c);
    if (out) c.mem.write<uint32_t>(out, buildMenu(c, doc, e)->handle);
    c.ret(0);
}
// OSStatus CreateWindowFromNib(IBNibRef, CFStringRef name, WindowRef *out)
B32_THUNK(_CreateWindowFromNib) {
    ensureCarbonApplication();
    GuestAddr handle = c.args.ptr();
    NSString *name = object(c);
    GuestAddr out = c.args.ptr();
    NSXMLDocument *doc = nibs[handle];
    NSXMLElement *e = namedObject(doc, name);
    if (!e) {
        log("CreateWindowFromNib: no window named %s", name.UTF8String);
        c.ret(uint32_t(kBadNib));
        return;
    }
    NSWindow *ns = makeNSWindow(rectOf(childText(e, @"windowRect")), styleFor(e));
    ns.title = childText(e, @"title") ?: @"";
    // Its themeBrush when that is a plain color (-1 black, -2 white; the system's window color serves for the rest). Pitch Perfect's window is black, with white labels.
    const int brush = [childText(e, @"themeBrush") intValue];
    if (brush == -1 || brush == -2) ns.backgroundColor = brush == -1 ? NSColor.blackColor : NSColor.whiteColor;
    CWindow *window = registerWindow(c, ns);
    if (brush == -1) window->contentColor = 0x000000;
    if (getenv("B32_TRACE_WINDOWS")) log("CreateWindowFromNib: '%s', theme brush %d, content color %06x", ns.title.UTF8String, brush, window->contentColor);
    bool compositing = [[childText(e, @"compositing") uppercaseString] isEqualToString:@"TRUE"];
    window->compositing = compositing;
    if (NSString *kind = childText(e, @"carbonWindowClass")) window->windowClass = uint32_t(kind.intValue);
    // A nib's window has the standard handler: Xcode's Carbon template shows one and runs the event loop with no more,
    // and a nib has no setting for it. Pac the Man X's window draws in kEventWindowDrawContent alone.
    window->standardHandler = true;
    nibControls.clear();
    if (NSXMLElement *root = child(e, @"rootControl")) addSubviews(c, doc, resolve(doc, root), window, NSZeroPoint, compositing, window->content);
    for (CControl *control : window->controls)
        if (control->kind != Kind::Pane && control->kind != Kind::Image) window->panesOnly = true;
    programMoving = true;  // not a drag, which takes the desk and the other windows along (B32_WINDOWED)
    [ns center];
    programMoving = false;
    c.mem.write<uint32_t>(out, window->handle);
    c.ret(0);
}

// --- windows ------------------------------------------------------------------------------

// --- a window's update region ----------------------------------------------------------------------
// Kept in the window's record (updateRgn, 122, global coordinates), for update events (InvalWindowRect, BeginUpdate).
// The classic Window Manager (strucRgn, contRgn, a program's own WDEF) is on the cfm branch.
namespace {

void writeRectRegion(GuestMemory &mem, GuestAddr handle, int top, int left, int bottom, int right) {
    GuestAddr r = handle ? mem.read<uint32_t>(handle) : 0;
    if (!r) return;
    mem.write<uint16_t>(r, 10);
    const int16_t box[4] = {int16_t(top), int16_t(left), int16_t(bottom), int16_t(right)};
    mem.writeArray<int16_t>(r + 2, box, 4);
}
void regionBox(GuestMemory &mem, GuestAddr handle, int box[4]) {
    GuestAddr r = handle ? mem.read<uint32_t>(handle) : 0;
    for (int i = 0; i < 4; i++) box[i] = r ? mem.read<int16_t>(r + 2 + uint32_t(i) * 2) : 0;
}
bool regionEmpty(GuestMemory &mem, GuestAddr handle) {
    int b[4];
    regionBox(mem, handle, b);
    return b[2] <= b[0] || b[3] <= b[1];
}


}  // namespace
namespace b32::appkit {
void qdEraseRect(Call &c, int top, int left, int bottom, int right);
}
namespace {
void queueApplicationUpdates();
// The update region grows by the rect, as a region (not its bounds): an update drawn by the standard window handler
// keeps inside it (drawUpdate), and MrBriscola's table, redrawn where its New Game buttons were hidden, covered its
// cards when the region was their bounds.
void invalidate(Call &c, CWindow *w, int top, int left, int bottom, int right) {
    if (bottom <= top || right <= left) return;
    GuestAddr handle = c.mem.read<uint32_t>(w->handle + kUpdateRgn);
    std::vector<uint8_t> rect = b32::appkit::rectRegionRecord(top, left, bottom, right);
    if (regionEmpty(c.mem, handle)) b32::appkit::setRegionRecord(c, handle, rect);
    else b32::appkit::setRegionRecord(c, handle, b32::appkit::combineRegionRecords(0 /* union */, b32::appkit::regionRecordOf(c, handle), rect));
    queueApplicationUpdates();
}
// A window going away (disposed or hidden): its place added to the update region of each shown window it covered, as
// the Window Manager did, so that the program redraws what was under it. Blades of Avernum's dialogs are drawn into the
// screen's pixels over its main window, and stayed there after DisposeDialog until this.
// A Mac window had a buffer that nothing drew over, and QDIsPortBuffered says so. A program that then leaves out the drawing of
// an exposed part (FLTK, for one) has the picture that was under a menu or window put back when it goes: saved as the window
// comes up over others, and put back if it went from the same place. The update region is added to as well.
void swapUnder(Call &c, CWindow *w, bool save) {
    if (w->overlay || w->dialog || w->panesOnly) return;
    const NSRect g = globalBounds(w);
    if (!save && (w->under.empty() || !NSEqualRects(g, w->underAt))) return w->under.clear();
    GuestAddr map = c.mem.read<uint32_t>(b32::appkit::screenPixMap(c.rt)), base = map ? c.mem.read<uint32_t>(map) : 0;
    if (!base) return;
    const uint32_t rowBytes = c.mem.read<uint16_t>(map + 4) & 0x3FFF;
    const int top = c.mem.read<int16_t>(map + 6), left = c.mem.read<int16_t>(map + 8);
    const int bottom = c.mem.read<int16_t>(map + 10), right = c.mem.read<int16_t>(map + 12);
    const int width = int(g.size.width), height = int(g.size.height);
    if (width <= 0 || height <= 0 || rowBytes < uint32_t(right - left) * 4) return;
    std::vector<std::array<int, 4>> above;
    if (save) {
        bool over = false;
        for (auto &[handle, other] : windows)
            over = over || (other != w && other->window.visible && NSIntersectsRect(g, globalBounds(other)));
        w->under.assign(over ? size_t(width) * size_t(height) : 0, 0);
        if (!over) return;
        w->underAt = g;
    } else {
        b32::appkit::windowsAbove(w->handle, above);
    }
    for (int y = std::max(int(g.origin.y), top); y < std::min(int(NSMaxY(g)), bottom); y++)
        for (int x = std::max(int(g.origin.x), left); x < std::min(int(NSMaxX(g)), right); x++) {
            uint32_t &kept = w->under[size_t(y - int(g.origin.y)) * size_t(width) + size_t(x - int(g.origin.x))];
            auto *pixel = c.mem.ptr<uint8_t>(base + uint32_t(y - top) * rowBytes + uint32_t(x - left) * 4);
            if (save) { std::memcpy(&kept, pixel, 4); continue; }
            bool covered = false;
            for (const auto &a : above) covered = covered || (y >= a[0] && y < a[2] && x >= a[1] && x < a[3]);
            if (!covered) std::memcpy(pixel, &kept, 4);
        }
    if (!save) w->under.clear();
}
// A window's whole place on the program's screen, its title bar too.
NSRect frameBounds(CWindow *w) {
    const NSRect f = w->window.frame;
    const NSPoint corner = quartzToDesk(NSMakePoint(f.origin.x, screenTop() - NSMaxY(f)));
    return NSMakeRect(corner.x, corner.y, f.size.width, f.size.height);
}
void queueRectDraw(CWindow *window, NSRect place);
void exposeUnder(Call &c, CWindow *gone) {
    if (!gone) return;
    swapUnder(c, gone, false);
    NSRect r = NSUnionRect(globalBounds(gone), frameBounds(gone));
    for (auto &[handle, w] : windows) {
        if (w == gone || !w->window.visible) continue;
        NSRect both = NSIntersectionRect(r, globalBounds(w));
        if (NSIsEmptyRect(both)) continue;
        // A compositing window's views are drawn again there once the other window has gone: SuperLab's window stayed gray where its Block Editor had been.
        const NSRect place = globalBounds(w);
        queueRectDraw(w, NSOffsetRect(both, -place.origin.x, -place.origin.y));
        invalidate(c, w, int(NSMinY(both)), int(NSMinX(both)), int(NSMaxY(both)), int(NSMaxX(both)));
        if (!w->dialog && !w->panesOnly && !w->overlay) b32::appkit::showCarbonWindowPort(c.rt, handle);
    }
}
// A window about to come to the front: the parts that shown windows in front of it covered are added to its update region, as the
// Window Manager did. The windows share the screen's pixels, so without it the covering window's picture stayed in the
// window. City of Rauma shows its game window behind its title window and then selects it.
void uncover(Call &c, CWindow *w) {
    if (!w->window.visible || w->dialog || w->panesOnly || w->overlay) return;
    std::vector<CWindow *> above;
    {
        std::lock_guard guard(windowOrderLock);
        for (CWindow *other : windowOrder)
            if (other != w && other->window.level == w->window.level && inFrontOf(other, w)) above.push_back(other);
    }
    for (CWindow *other : above) {
        if (!other->window.visible || other->overlay) continue;
        const NSRect both = NSIntersectionRect(frameBounds(other), globalBounds(w));
        if (!NSIsEmptyRect(both)) invalidate(c, w, int(NSMinY(both)), int(NSMinX(both)), int(NSMaxY(both)), int(NSMaxX(both)));
    }
}
}  // namespace
// A window that became key in front of others the program still has before it: the user clicked it. It goes before them in the
// program's order.
static void userRaised(NSWindow *ns) {
    for (auto &[handle, w] : windows) {
        if (w->window != ns) continue;
        CWindow *first = nullptr;
        {
            std::lock_guard guard(windowOrderLock);
            for (CWindow *other : windowOrder)
                if (!first && other != w && other->window.visible && other->window.level == ns.level && inFrontOf(other, w)) first = other;
        }
        if (!first) return;
        Runtime &rt = b32::objc::Bridge::shared()->runtime();
        Cpu &cpu = Runtime::threadCpu();
        Call c{rt, cpu, rt.mem(), rt.heap(), Args(cpu), "SelectWindow"};
        uncover(c, w);
        std::lock_guard guard(windowOrderLock);
        std::erase(windowOrder, w);
        windowOrder.insert(std::find(windowOrder.begin(), windowOrder.end(), first), w);
        return;
    }
}
namespace {
// An update begun (BeginUpdate, or the standard window handler's drawing of one): the window's port draws only inside
// its update region, in the port's local coordinates, as the narrowed visRgn keeps it, and GetPortVisibleRegion
// answers that region; nothing narrows when the region is empty. Ended (EndUpdate): the port draws everywhere again
// and the region is emptied. MrBriscola (REALbasic) redraws its whole table on each update, and with nothing narrowed
// the table covered its cards wherever a hidden button had asked for an update.
bool beginUpdate(Call &c, CWindow *w, GuestAddr window) {
    GuestAddr handle = c.mem.read<uint32_t>(w->handle + kUpdateRgn);
    if (regionEmpty(c.mem, handle)) {
        if (getenv("B32_TRACE_EVENTS")) log("update of window 0x%08x begun, whole", window);
        return false;
    }
    NSRect g = globalBounds(w);
    b32::appkit::PortState st = b32::appkit::portState(window);
    std::vector<uint8_t> local = b32::appkit::offsetRegionRecord(b32::appkit::regionRecordOf(c, handle),
                                                                 st.originH - int(g.origin.x), st.originV - int(g.origin.y));
    b32::appkit::editPortState(window, [&](b32::appkit::PortState &s) { s.updateClip = local; });
    if (getenv("B32_TRACE_EVENTS")) {
        int box[4];
        regionBox(c.mem, handle, box);
        log("update of window 0x%08x begun inside %d,%d,%d,%d (global; %zu bytes)", window, box[0], box[1], box[2], box[3], local.size());
    }
    return true;
}
void endUpdate(Call &c, CWindow *w, GuestAddr window) {
    b32::appkit::editPortState(window, [](b32::appkit::PortState &s) { s.updateClip.clear(); });
    writeRectRegion(c.mem, c.mem.read<uint32_t>(w->handle + kUpdateRgn), 0, 0, 0, 0);
}
// The standard window handler's drawing of an update: kEventWindowDrawContent to the window between the two.
// With the port set to the window, as SetPort sets it, and the update region erased first in a window with a theme
// brush: the Window Manager erased a non-compositing window's background (MacWindows.h, InstallWindowContentPaintProc),
// and REALbasic draws a text with nothing under it (Spell-O-Gram's countdown, each number over the last). The brush is
// white, as SetThemeBackground's here.
void drawUpdate(Call &c, CWindow *w, GuestAddr window) {
    GuestAddr port = currentPort;
    currentPort = window;
    if (beginUpdate(c, w, window) && w->themeBackground && !w->compositing) {
        b32::appkit::PortState before = b32::appkit::portState(window);
        b32::appkit::editPortState(window, [](b32::appkit::PortState &s) {
            s.back = {0xffff, 0xffff, 0xffff}, s.backPixPat = 0;
            std::fill(s.backPattern, s.backPattern + 8, 0);
        });
        NSRect g = globalBounds(w);
        b32::appkit::qdEraseRect(c, before.originV, before.originH, before.originV + int(g.size.height), before.originH + int(g.size.width));
        b32::appkit::editPortState(window, [&](b32::appkit::PortState &s) {
            s.back = before.back, s.backPixPat = before.backPixPat;
            std::copy(before.backPattern, before.backPattern + 8, s.backPattern);
        });
    }
    GuestAddr draw = makeEvent(c.rt, kClassWindow, kWindowDrawContent);
    setParam<uint32_t>(draw, kDirectObject, window);
    dispatchTo(draw, w->target);
    releaseEvent(c.rt, draw);
    endUpdate(c, w, window);
    if (currentPort == window) currentPort = port;
}
// Part of the update region taken out (ValidWindowRect, ValidWindowRgn, ValidRect, ValidRgn): a region in the port's
// local coordinates.
void validate(Call &c, CWindow *w, GuestAddr window, const std::vector<uint8_t> &local) {
    GuestAddr handle = c.mem.read<uint32_t>(w->handle + kUpdateRgn);
    if (regionEmpty(c.mem, handle)) return;
    NSRect g = globalBounds(w);
    b32::appkit::PortState st = b32::appkit::portState(window);
    std::vector<uint8_t> global = b32::appkit::offsetRegionRecord(local, int(g.origin.x) - st.originH, int(g.origin.y) - st.originV);
    b32::appkit::setRegionRecord(c, handle, b32::appkit::combineRegionRecords(2 /* diff */, b32::appkit::regionRecordOf(c, handle), global));
}
// classic: for an update event in an EventRecord, which a compositing window never has (kEventWindowUpdate "is only sent
// to non-compositing windows", CarbonEvents.h). Killing Time (Runtime Revolution) takes update events until none is left,
// passes over its compositing windows', and never came to its first card.
bool takeUpdateEvent(Call &c, uint32_t &message, bool classic = false) {
    linkWindows(c);
    for (NSWindow *ns in NSApp.orderedWindows) {
        if (!ns.visible) continue;
        for (auto &[handle, window] : windows)
            if (window->window == ns && !(classic && window->compositing) &&
                !regionEmpty(c.mem, c.mem.read<uint32_t>(handle + kUpdateRgn))) {
                message = handle;
                return true;
            }
    }
    return false;
}
}  // namespace

namespace b32::appkit {
// For classicui.mm: a window's update region added to (local coordinates of its port), and the frame redrawn.
void classicInvalidate(Call &c, GuestAddr window, int top, int left, int bottom, int right) {
    CWindow *w = windowOf(window);
    if (!w) return;
    NSRect g = globalBounds(w);
    PortState st = portState(window);
    int dv = int(g.origin.y) - st.originV, dh = int(g.origin.x) - st.originH;
    invalidate(c, w, top + dv, left + dh, bottom + dv, right + dh);
}
}  // namespace b32::appkit

// A window from NewWindow, NewCWindow or 'WIND': a document window's frame for the standard document definitions
// (procID 0-15: documentProc, noGrowDocProc, zoomDocProc and their variants), none for the rest (dBoxProc, plainDBox,
// altDBoxProc), whose frames the program drew.
GuestAddr newClassicWindow(Call &c, NSRect rect, NSString *title, bool visible, int procID, uint32_t refcon, GuestAddr behind) {
    ensureCarbonApplication();
    bool document = (procID >= 0 && procID < 16 && procID != 1 && procID != 2 && procID != 3) || procID == 16;
    // A document window whose content starts at the screen's top has its title bar above the screen, out of sight:
    // it is a backdrop, made borderless, since AppKit keeps a title bar on the screen and pushed the content down
    // (Super Sleuth's and Street Cred's Director projectors cover the screen with a noGrowDocProc window at 0,0).
    if (document && rect.origin.y <= 0) document = false;
    NSWindowStyleMask style = document ? NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                                                : NSWindowStyleMaskBorderless;
    NSWindow *ns = makeNSWindow(rect, style);
    __block CWindow *window = nullptr;
    runOnMainThread(^{
        if (title) ns.title = title;
        window = registerWindow(c, ns);
        window->refcon = refcon;
        c.mem.write<uint32_t>(window->handle + kWindowRefCon, refcon);
    });
    // behind: (WindowRef)-1 in front of all, 0 at the back, else just behind that window (Window Manager Reference).
    if (behind != 0xFFFFFFFFu) {
        CWindow *other = behind ? windowOf(behind) : nullptr;
        if (!behind || other) placeInOrder(window, false, other);
    }
    if (visible) {
        CWindow *w = window;
        runOnMainThread(^{ orderShownWindow(w); });
    }
    return window->handle;
}
// WindowRef GetNewCWindow(short id, void *storage, WindowRef behind), GetNewWindow(...): from the 'WIND' resource:
// bounds 0, procID 8, visible 10, goAway 12, refCon 14, title 18 (a Pascal string), read in the guest's order.
B32_THUNK(_GetNewCWindow) {
    int16_t id = int16_t(c.args.u32());
    c.args.ptr();  // storage
    GuestAddr behind = c.args.ptr();
    GuestAddr handle = b32::appkit::guestResource(c, 'WIND', id);
    GuestAddr p = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!p) {
        log("GetNewCWindow: no 'WIND' %d", id);
        return c.ret(0);
    }
    NSRect rect = readRect(c, p);
    NSString *title = [[NSString alloc] initWithBytes:c.mem.ptr<char>(p + 19) length:c.mem.read<uint8_t>(p + 18) encoding:NSMacOSRomanStringEncoding];
    c.ret(newClassicWindow(c, rect, title, c.mem.read<uint16_t>(p + 10) != 0, c.mem.read<int16_t>(p + 8), c.mem.read<uint32_t>(p + 14), behind));
}
B32_THUNK(_GetNewWindow) { thunk__GetNewCWindow(c); }
// WindowRef NewCWindow(storage, Rect *bounds, title, visible, procID, behind, goAway, refCon)
B32_THUNK(_NewCWindow) {
    c.args.ptr();
    NSRect rect = readRect(c, c.args.ptr());
    GuestAddr titlePtr = c.args.ptr();
    bool visible = c.args.u32() & 0xff;
    int procID = int16_t(c.args.u32());
    GuestAddr behind = c.args.ptr();
    c.args.u32();
    GuestAddr refcon = c.args.u32();
    NSString *title = nil;
    if (titlePtr) {
        uint8_t length = c.mem.read<uint8_t>(titlePtr);
        title = [[NSString alloc] initWithBytes:c.mem.ptr<char>(titlePtr + 1) length:length encoding:NSMacOSRomanStringEncoding];
    }
    // B32_TRACE_WINDOWS=1: each window asked for, its rectangle and kind.
    static const bool traceWindows = getenv("B32_TRACE_WINDOWS") != nullptr;
    if (traceWindows)
        log("NewCWindow %.0f,%.0f %.0f x %.0f procID %d%s", rect.origin.x, rect.origin.y, rect.size.width, rect.size.height,
            procID, visible ? " visible" : "");
    c.ret(newClassicWindow(c, rect, title, visible, procID, refcon, behind));
}
// OSStatus CreateNewWindow(class, attributes, const Rect *bounds, WindowRef *out)
// The class and attributes (MacWindows.h) give the frame: none for help (10), toolbar (12), plain (13), overlay (14),
// alternate plain (16) and simple (18) windows, a sheet (11, and 15 for an alert's) and any with
// kWindowNoTitleBarAttribute (1 << 9); the others a title bar, with the close box (attribute bit 0), collapse box (3) and resizing (4) the attributes ask for.
namespace {
void makeCarbonWindow(Call &c, uint32_t windowClass, uint32_t attributes, NSRect rect, GuestAddr out) {
    ensureCarbonApplication();
    NSWindowStyleMask style = NSWindowStyleMaskBorderless;
    bool sheet = windowClass == 11 || windowClass == 15, overlay = windowClass == 14;
    bool plain = windowClass == 10 || windowClass == 12 || windowClass == 13 || windowClass == 16 || windowClass == 18 || (attributes & (1 << 9));
    if (!plain && !sheet && !overlay) {
        style = NSWindowStyleMaskTitled;
        if (attributes & (1 << 0)) style |= NSWindowStyleMaskClosable;
        if (attributes & (1 << 3)) style |= NSWindowStyleMaskMiniaturizable;
        if (attributes & (1 << 4)) style |= NSWindowStyleMaskResizable;
    }
    CWindow *window = registerWindow(c, makeNSWindow(rect, style, sheet || overlay));
    if (getenv("B32_TRACE_WINDOWS"))
        log("CreateNewWindow 0x%08x class %u attributes 0x%08x %s", window->handle, windowClass, attributes, NSStringFromRect(rect).UTF8String);
    window->windowClass = windowClass;
    if (overlay) {
        window->overlay = true;
        NSWindow *ns = window->window;
        bool passes = attributes & (1 << 29), shadow = !(attributes & (1 << 21));  // kWindowIgnoreClicks-, kWindowNoShadowAttribute
        runOnMainThread(^{
            ns.opaque = NO;
            ns.backgroundColor = NSColor.clearColor;
            ns.hasShadow = shadow;
            // Never set to NO: AppKit passes clicks on its transparent pixels to what is under them until this is set.
            if (passes) ns.ignoresMouseEvents = YES;
        });
    }
    // A floating window (5) stays above the program's document windows, a utility window (8) above every program's
    // (MacWindows.h): both at AppKit's floating level (Zoltan!'s banner, "Temple of Zoltan", over its main window).
    if (windowClass == 5 || windowClass == 8) {
        NSWindow *ns = window->window;
        runOnMainThread(^{ ns.level = NSFloatingWindowLevel; });
    }
    window->standardHandler = attributes & (1u << 25);
    window->compositing = attributes & (1u << 19);
    c.mem.write<uint32_t>(out, window->handle);
    c.ret(0);
}
NSRect readHIRect(Call &c, GuestAddr rect);  // below
}  // namespace
B32_THUNK(_CreateNewWindow) {
    uint32_t windowClass = c.args.u32(), attributes = c.args.u32();
    NSRect rect = readRect(c, c.args.ptr());
    makeCarbonWindow(c, windowClass, attributes, rect, c.args.ptr());
}
// OSStatus HIWindowCreate(WindowClass, const int *attributes, const WindowDefSpec *, HICoordinateSpace, const HIRect *,
// WindowRef *) (10.5): CreateNewWindow with the attributes as a list of bit numbers from 1, ended by 0 (kHIWindowBit... in
// MacWindows.h; those above 32 have no attribute bit), and the bounds in floats (fishdog.net's games).
B32_THUNK(_HIWindowCreate) {
    uint32_t windowClass = c.args.u32(), attributes = 0;
    if (GuestAddr list = c.args.ptr())
        for (uint32_t bit; (bit = c.mem.read<uint32_t>(list)) != 0; list += 4)
            if (bit <= 32) attributes |= 1u << (bit - 1);
    c.args.ptr();
    c.args.u32();
    NSRect rect = readHIRect(c, c.args.ptr());
    makeCarbonWindow(c, windowClass, attributes, rect, c.args.ptr());
}
// OSStatus CreateCustomWindow(const WindowDefSpec *, WindowClass, WindowAttributes, const Rect *bounds, WindowRef *):
// a window whose frame the application's own definition draws (Gratuitous Space Battles' plain one); here a
// window without a frame, which is what such definitions mostly drew.
B32_THUNK(_CreateCustomWindow) {
    ensureCarbonApplication();
    c.args.ptr();
    c.args.u32();
    c.args.u32();
    NSRect rect = readRect(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    CWindow *window = registerWindow(c, makeNSWindow(rect, NSWindowStyleMaskBorderless));
    window->window.acceptsMouseMovedEvents = YES;
    c.mem.write<uint32_t>(out, window->handle);
    c.ret(0);
}
// OSStatus RegisterToolboxObjectClass(CFStringRef, ToolboxObjectClassRef base, ItemCount, const EventTypeSpec *,
// EventHandlerUPP, void *, ToolboxObjectClassRef *out): a class's handler and the events it takes, for
// CreateCustomControl (REALbasic's runtime draws every control of its own so).
namespace {
struct ToolboxClass {
    GuestAddr handler, user;
    std::vector<std::pair<uint32_t, uint32_t>> types;
};
std::unordered_map<GuestAddr, ToolboxClass> toolboxClasses;
std::unordered_map<GuestAddr, GuestAddr> definedControlTargets;  // a custom or classic control's event target
}  // namespace
B32_THUNK(_RegisterToolboxObjectClass) {
    c.args.ptr();  // the class's name
    c.args.ptr();  // its base class
    uint32_t count = c.args.u32();
    GuestAddr list = c.args.ptr(), handler = c.args.ptr(), user = c.args.ptr(), out = c.args.ptr();
    ToolboxClass cls{handler, user, {}};
    for (uint32_t i = 0; i < count; i++) cls.types.push_back({c.mem.read<uint32_t>(list + i * 8), c.mem.read<uint32_t>(list + i * 8 + 4)});
    GuestAddr token = c.heap.calloc(1, 16);
    toolboxClasses[token] = std::move(cls);
    if (out) c.mem.write<uint32_t>(out, token);
    c.ret(0);
}
B32_THUNK(_UnregisterToolboxObjectClass) {
    toolboxClasses.erase(c.args.ptr());
    c.ret(0);
}
B32_THUNK(_RegisterAppearanceClient) { c.ret(0); }
B32_THUNK(_UnregisterAppearanceClient) { c.ret(0); }  // nothing on Mac OS X (Appearance.h)
// void SetWTitle(WindowRef, ConstStr255Param): the title from a Pascal string.
B32_THUNK(_SetWTitle) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr title = c.args.ptr();
    if (!w || !title) return;
    std::string text(c.mem.ptr<char>(title + 1), c.mem.read<uint8_t>(title));
    NSString *string = [[[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSMacOSRomanStringEncoding] autorelease] ?: @"";
    NSWindow *ns = w->window;
    runOnMainThread(^{ ns.title = string; });
}
// void GetWTitle(WindowRef, Str255): the title as a Pascal string in Mac Roman, cut at 255 bytes.
B32_THUNK(_GetWTitle) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!out) return;
    c.mem.write<uint8_t>(out, 0);
    if (!w) return;
    NSWindow *ns = w->window;
    __block NSString *title = nil;
    runOnMainThread(^{ title = [ns.title copy]; });
    NSData *bytes = [title dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    [title release];
    size_t n = std::min<size_t>(bytes.length, 255);
    c.mem.write<uint8_t>(out, uint8_t(n));
    if (n) c.mem.copyIn(out + 1, bytes.bytes, n);
}
namespace {
void disposeWindow(Call &c, GuestAddr handle);
}
B32_THUNK(_DisposeWindow) { disposeWindow(c, c.args.ptr()); }
// OSStatus RetainWindow(WindowRef), ReleaseWindow(WindowRef): one reference more or less; the window is disposed when
// the last goes. ItemCount GetWindowRetainCount(WindowRef). Qt 4 retains its root window with CFRetain for each widget
// made on it and releases it with ReleaseWindow when a widget is destroyed; disposed at the first release, the root
// window was gone for the next widget (Kakuro Nichiyou).
// OSStatus GetWindowProxyIcon(WindowRef, IconRef *): no window has a proxy icon here (errWindowDoesNotHaveProxy).
B32_THUNK(_GetWindowProxyIcon) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(-5602));
}
// OSStatus ValidWindowRect(WindowRef, const Rect *), ValidWindowRgn(WindowRef, RgnHandle): the window's update region
// less the rect or region (its port's coordinates).
B32_THUNK(_ValidWindowRect) {
    GuestAddr window = c.args.ptr(), r = c.args.ptr();
    if (CWindow *w = windowOf(window); w && r)
        validate(c, w, window, b32::appkit::rectRegionRecord(c.mem.read<int16_t>(r), c.mem.read<int16_t>(r + 2), c.mem.read<int16_t>(r + 4), c.mem.read<int16_t>(r + 6)));
    c.ret(0);
}
B32_THUNK(_ValidWindowRgn) {
    GuestAddr window = c.args.ptr(), rgn = c.args.ptr();
    if (CWindow *w = windowOf(window); w && rgn) validate(c, w, window, b32::appkit::regionRecordOf(c, rgn));
    c.ret(0);
}
// OSStatus CreateStandardFontMenu(MenuRef, MenuItemIndex after, MenuID firstHierMenuID, OptionBits, ItemCount *):
// no fonts are listed (a program's own font menu stays empty).
B32_THUNK(_CreateStandardFontMenu) {
    c.args.ptr();
    c.args.u32();
    c.args.u32();
    c.args.u32();
    GuestAddr count = c.args.ptr();
    if (count) c.mem.write<uint32_t>(count, 0);
    c.ret(0);
}
B32_THUNK(_ReleaseWindow) {
    GuestAddr handle = c.args.ptr();
    CWindow *w = windowOf(handle);
    if (!w) return c.ret(uint32_t(-5600));  // errInvalidWindowRef
    if (--w->references <= 0) disposeWindow(c, handle);
    c.ret(0);
}
// OSStatus GetWindowActivationScope(WindowRef, WindowActivationScope *), SetWindowActivationScope(WindowRef,
// WindowActivationScope): the scope isn't kept; every window is kWindowActivationScopeAll (2), as a document window
// is by default (Qt 4: Kakuro Nichiyou).
B32_THUNK(_GetWindowActivationScope) {
    GuestAddr handle = c.args.ptr(), out = c.args.ptr();
    if (!windowOf(handle)) return c.ret(uint32_t(-5600));
    if (out) c.mem.write<uint32_t>(out, 2);
    c.ret(0);
}
B32_THUNK(_SetWindowActivationScope) { c.ret(windowOf(c.args.ptr()) ? 0u : uint32_t(-5600)); }
B32_THUNK(_RetainWindow) {
    CWindow *w = windowOf(c.args.ptr());
    if (!w) return c.ret(uint32_t(-5600));
    w->references++;
    c.ret(0);
}
B32_THUNK(_GetWindowRetainCount) {
    CWindow *w = windowOf(c.args.ptr());
    c.ret(w ? uint32_t(std::max(w->references, 0)) : 0u);
}
// CFRetain and CFRelease of a window (core/thunks/coregraphics.mm): as RetainWindow and ReleaseWindow. Views and menus
// are left as they are, their lives DisposeControl's and DisposeMenu's.
namespace { void disposeControl(Call &c, GuestAddr handle); }
void b32::appkit::retainCarbonObject(Call &c, uint32_t handle) {
    if (CWindow *w = windowOf(handle)) w->references++;
    else if (CControl *control = controlOf(handle)) control->references++;
}
void b32::appkit::releaseCarbonObject(Call &c, uint32_t handle) {
    if (CWindow *w = windowOf(handle)) {
        if (--w->references <= 0) disposeWindow(c, handle);
        return;
    }
    // A view's parent does not retain it (HIViewAddSubview, HIView.h), so the creator's release is its end. wxWidgets disposes of every control so, and SuperLab's
    // license window had both the panels it threw away and the ones it made after them.
    if (CControl *control = controlOf(handle))
        if (--control->references <= 0) disposeControl(c, handle);
}
namespace {
void disposeWindow(Call &c, GuestAddr handle) {
    if (CWindow *w = windowOf(handle)) {
        if (w->window.visible) exposeUnder(c, w);
        runOnMainThread(^{ [w->window orderOut:nil]; });
        w->window.delegate = nil;
        for (CControl *control : w->controls) {
            controlByView.erase(control->view);
            controls.erase(control->handle);
            fontStyles.erase(control->handle);
        }
        windows.erase(handle);
        std::lock_guard guard(windowOrderLock);
        std::erase(windowOrder, w);
    }
    linkWindows(c);
}
}  // namespace
// void BeginUpdate(WindowRef), EndUpdate(WindowRef): the update's drawing kept inside the update region, and the
// region emptied after (beginUpdate, endUpdate). ValidRect(const Rect *), ValidRgn(RgnHandle): the current port's
// window's update region less the rect or region (its local coordinates).
B32_THUNK(_BeginUpdate) {
    GuestAddr window = c.args.ptr();
    if (CWindow *w = windowOf(window)) beginUpdate(c, w, window);
}
B32_THUNK(_EndUpdate) {
    GuestAddr window = c.args.ptr();
    if (CWindow *w = windowOf(window)) endUpdate(c, w, window);
}
B32_THUNK(_ValidRgn) {
    GuestAddr rgn = c.args.ptr();
    if (CWindow *w = windowOf(currentPort); w && rgn) validate(c, w, currentPort, b32::appkit::regionRecordOf(c, rgn));
}
B32_THUNK(_ValidRect) {
    GuestAddr r = c.args.ptr();
    if (CWindow *w = windowOf(currentPort); w && r)
        validate(c, w, currentPort, b32::appkit::rectRegionRecord(c.mem.read<int16_t>(r), c.mem.read<int16_t>(r + 2), c.mem.read<int16_t>(r + 4), c.mem.read<int16_t>(r + 6)));
}
// void InvalRect(const Rect *), InvalRgn(RgnHandle): the current port's window to be updated there (a region by its
// bounds).
B32_THUNK(_InvalRect) {
    GuestAddr r = c.args.ptr();
    if (r) b32::appkit::classicInvalidate(c, currentPort, c.mem.read<int16_t>(r), c.mem.read<int16_t>(r + 2), c.mem.read<int16_t>(r + 4), c.mem.read<int16_t>(r + 6));
}
B32_THUNK(_InvalRgn) {
    int b[4];
    regionBox(c.mem, c.args.ptr(), b);
    b32::appkit::classicInvalidate(c, currentPort, b[0], b[1], b[2], b[3]);
}
namespace b32::appkit {
void qdEraseRect(Call &c, int top, int left, int bottom, int right);
void qdThemeFrame(Call &c, GuestAddr rect, bool active);
}
namespace {
}  // namespace
// A window's user panes draw themselves through their procedures (ControlUserPaneDrawProcPtr: control, part 0).
namespace {
void drawUserPanes(CWindow *w) {
    for (CControl *control : w->controls)
        if (control->drawProc && ![(NSView *)control->view isHidden]) Runtime::threadCpu().call(control->drawProc, {control->handle, 0});
}
}  // namespace
// A window coming into view has its content erased to white and all of it to be updated, as the Window Manager did
// (REALbasic draws its windows only on the update events that follow).
namespace {
}
// A guest window the size of the whole screen a full-screen picture stands for (Peggle Deluxe sizes its event window to
// the 800 x 600 mode after CGLSetFullScreen and shows it) was under that picture on a real Mac, which took over the
// display: it is shown, as the guest believes, and stays key (the guest's events come through it), but is drawn
// clear and passes clicks to the windows below.
namespace {
bool clearIfUnderFullScreen(CWindow *w) {
    if (!gameView || gameView.window == w->window || gameSize.width <= 0) return false;
    NSRect g = globalBounds(w);
    // Wherever it is placed: Novashell (MindWall) shows its window of the mode's size at (50, 50), and it stayed grey
    // over the picture.
    if (g.size.width < gameSize.width || g.size.height < gameSize.height) return false;
    if (w->window.alphaValue == 0) return true;
    log("window %s covers the full-screen picture's %gx%g screen: drawn clear", w->window.title.UTF8String ?: "", gameSize.width,
        gameSize.height);
    w->window.alphaValue = 0;
    w->window.ignoresMouseEvents = YES;
    setCoveringWindow(w->window);
    return true;
}
}  // namespace
namespace {
void drawWindowRect(Call &c, CWindow *w, NSRect r);
void showWindowNow(Call &c, CWindow *w) {
    __block bool wasVisible = true;
    if (w) runOnMainThread(^{
            wasVisible = w->window.visible;
            clearIfUnderFullScreen(w);
            if (wasVisible) return;
            if (NSIsEmptyRect(w->knownBounds)) w->knownBounds = globalBounds(w);
            orderShownWindow(w);
            // In a test run's background application the window never becomes key: say it did (B32_ASSUME_ACTIVE).
            static const bool assume = getenv("B32_ASSUME_ACTIVE") != nullptr;
            // A program becomes the front one when it first reads events, so windows shown before that become active then
            // (Blender's editor hears nothing in a window activated while it was still being made).
            if (assume && !wasVisible && !w->window.keyWindow && !visibleInFrontOf(w)) {
                NSWindow *shown = w->window;
                if (b32::appkit::eventsRead)
                    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeKeyNotification object:shown];
                else
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (shown.visible && !shown.keyWindow) [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeKeyNotification object:shown];
                    });
            }
        });
    linkWindows(c);
    if (w && !wasVisible && !w->dialog && !w->panesOnly) {
        // Not erased when the program has drawn in it already, as a hidden window's picture stayed on a Mac: Tunatic draws its case once, before it shows its window.
        if (!w->drawnHidden) {
            swapUnder(c, w, true);
            eraseWindowPixels(w);
        }
        w->drawnHidden = false;
        NSRect g = globalBounds(w);
        invalidate(c, w, int(g.origin.y), int(g.origin.x), int(NSMaxY(g)), int(NSMaxX(g)));
    }
    // A dialog that the program shows and runs itself, with no ModalDialog to erase it: SuperCard's was black once its port was flushed.
    if (w && !wasVisible && w->dialog) eraseWindowPixels(w);
    if (w) drawUserPanes(w);
    // A compositing window's views are drawn as it is shown, before ShowWindow returns. Aria Maestosa makes its OpenGL context current in that drawing and sends its
    // textures right after. The first update draws them once more.
    if (w && !wasVisible && w->compositing && !w->dialog && windows.count(w->handle)) {
        drawWindowRect(c, w, w->content.bounds);
        showWindowPixels(c.rt, w);
    }
}
// The window that was active has gone: the program's front window is active now, as the Window Manager had it. AppKit does this only for the application in front.
void activateNext(bool wasKey) {
    // A test run's background application has no key window: the next one is told it became key, as orderShownWindow's caller does it (B32_ASSUME_ACTIVE).
    static const bool assume = getenv("B32_ASSUME_ACTIVE") != nullptr;
    if (assume && !wasKey && !NSApp.keyWindow) {
        for (NSWindow *ns in NSApp.orderedWindows)
            for (auto &[handle, w] : windows)
                if (w->window == ns && ns.visible && !w->overlay) return [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeKeyNotification object:ns];
        return;
    }
    if (!wasKey || NSApp.keyWindow) return;
    for (NSWindow *ns in NSApp.orderedWindows) {
        if (!ns.visible || !ns.canBecomeKeyWindow) continue;
        for (auto &[handle, w] : windows)
            if (w->window == ns && !w->overlay) return [ns makeKeyWindow];
    }
}
void hideWindowNow(Call &c, CWindow *w) {
    if (w && w->window.visible) exposeUnder(c, w);
    if (w)
        runOnMainThread(^{
            const bool wasKey = w->window.keyWindow;
            [w->window orderOut:nil];
            activateNext(wasKey);
        });
    linkWindows(c);
}
}  // namespace
B32_THUNK(_ShowWindow) { showWindowNow(c, windowOf(c.args.ptr())); }
B32_THUNK(_HideWindow) { hideWindowNow(c, windowOf(c.args.ptr())); }
// OSStatus ShowSheetWindow(WindowRef sheet, WindowRef parent), HideSheetWindow(WindowRef sheet),
// GetSheetWindowParent(WindowRef sheet, WindowRef *parent): a sheet is shown here as a child window of its parent, in
// the middle under the parent's title bar, so that it stays in front of the parent, and hidden as HideWindow hides
// one. REALbasic shows its sheets so (Atomic Combat 2.0), and the missing call ended the run.
namespace {
std::map<GuestAddr, GuestAddr> sheetParents;
}  // namespace
namespace b32::appkit {
NSAlert *makeStandardAlert(Call &c, NSString *title, NSString *text, GuestAddr params);
int standardAlertItem(NSAlert *alert, NSInteger response);
}  // namespace b32::appkit
namespace {
// CreateStandardSheet's alerts, by the DialogRef given for each (its window too: GetDialogWindow), and the event target to tell.
struct StandardSheet {
    NSAlert *alert;
    GuestAddr notify;
};
std::map<GuestAddr, StandardSheet> standardSheets;
// Shown on its parent's window. The button pressed ends it, and then the target has a command event (kEventCommandProcess) with
// kHICommandOK, kHICommandCancel or kHICommandOther (Dialogs.h, CreateStandardSheet).
void showStandardSheet(GuestAddr sheet, CWindow *parent) {
    const StandardSheet s = standardSheets[sheet];
    runOnMainThread(^{
        [s.alert beginSheetModalForWindow:parent->window completionHandler:^(NSModalResponse response) {
            const int item = b32::appkit::standardAlertItem(s.alert, response);
            standardSheets.erase(sheet);
            if (s.notify) sendCommand(runtime(), item == 2 ? uint32_t('not!') : item == 3 ? uint32_t('othr') : uint32_t('ok  '), s.notify);
            [s.alert release];
        }];
    });
}
}  // namespace
// OSStatus CreateStandardSheet(AlertType, CFStringRef error, CFStringRef explanation, const AlertStdCFStringAlertParamRec *,
// EventTargetRef notify, DialogRef *out): as CreateStandardAlert, for ShowSheetWindow (Freeverse's registration window).
B32_THUNK(_CreateStandardSheet) {
    c.args.u32();
    NSString *title = (NSString *)bridge(c).toHost(c.args.ptr()), *text = (NSString *)bridge(c).toHost(c.args.ptr());
    GuestAddr params = c.args.ptr(), notify = c.args.ptr(), out = c.args.ptr();
    NSAlert *alert = b32::appkit::makeStandardAlert(c, title, text, params);
    GuestAddr handle = newHandle(c);
    standardSheets[handle] = {alert, notify};
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
B32_THUNK(_ShowSheetWindow) {
    GuestAddr sheet = c.args.ptr(), parent = c.args.ptr();
    if (standardSheets.count(sheet)) {
        if (CWindow *over = windowOf(parent)) {
            showStandardSheet(sheet, over);
            return c.ret(0);
        }
        return c.ret(uint32_t(-5600));  // errInvalidWindowRef
    }
    CWindow *w = windowOf(sheet), *p = windowOf(parent);
    if (!w) return c.ret(uint32_t(-5600));  // errInvalidWindowRef
    sheetParents[sheet] = parent;
    if (getenv("B32_TRACE_WINDOWS") && p)
        log("ShowSheetWindow: sheet %s, parent %s", NSStringFromRect(w->window.frame).UTF8String, NSStringFromRect(p->window.frame).UTF8String);
    if (p && p != w)
        runOnMainThread(^{
            NSRect content = [p->window contentRectForFrameRect:p->window.frame], frame = w->window.frame;
            programMoving = true;
            [w->window setFrameTopLeftPoint:NSMakePoint(std::floor(NSMidX(content) - frame.size.width / 2), NSMaxY(content))];
            programMoving = false;
        });
    showWindowNow(c, w);
    placeInOrder(w, true);
    // A child of its parent's window, so that it stays in front of it as a sheet does.
    runOnMainThread(^{
        if (p && p->window != w->window) [p->window addChildWindow:w->window ordered:NSWindowAbove];
        [w->window makeKeyAndOrderFront:nil];
        // As in showWindowNow, for a test run's background application: REALbasic gives a field the keyboard only in a
        // window it was told is active (Atomic Combat's country name).
        static const bool assume = getenv("B32_ASSUME_ACTIVE") != nullptr;
        if (assume && !w->window.keyWindow)
            [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeKeyNotification object:w->window];
    });
    c.ret(0);
}
B32_THUNK(_HideSheetWindow) {
    GuestAddr sheet = c.args.ptr();
    CWindow *w = windowOf(sheet);
    if (!w) return c.ret(uint32_t(-5600));
    runOnMainThread(^{ [w->window.parentWindow removeChildWindow:w->window]; });
    hideWindowNow(c, w);
    sheetParents.erase(sheet);
    c.ret(0);
}
// OSStatus DetachSheetWindow(WindowRef sheet): a window by itself from then on, shown as it was.
B32_THUNK(_DetachSheetWindow) {
    const GuestAddr sheet = c.args.ptr();
    CWindow *w = windowOf(sheet);
    if (!w) return c.ret(uint32_t(-5600));
    runOnMainThread(^{ [w->window.parentWindow removeChildWindow:w->window]; });
    sheetParents.erase(sheet);
    c.ret(0);
}
B32_THUNK(_GetSheetWindowParent) {
    GuestAddr sheet = c.args.ptr(), out = c.args.ptr();
    auto it = sheetParents.find(sheet);
    if (out) c.mem.write<uint32_t>(out, it == sheetParents.end() ? 0 : it->second);
    c.ret(it == sheetParents.end() ? uint32_t(-5600) : 0);
}
// void ShowHide(WindowRef, Boolean show): shown or hidden, its place in the order kept. Hidden, the windows it covered
// get its place in their update regions, as with HideWindow; shown, it is erased and updated whole, as with
// ShowWindow. SquareBid hides its About window this way, and its game window under it went without its board.
B32_THUNK(_ShowHide) {
    GuestAddr handle = c.args.ptr();
    bool show = c.args.u32() & 0xFF;
    CWindow *w = windowOf(handle);
    __block bool wasVisible = false;
    if (w && !show && w->window.visible) exposeUnder(c, w);
    if (w) {
        runOnMainThread(^{
            wasVisible = w->window.visible;
            if (show && !wasVisible) orderShownWindow(w);
            else if (!show) [w->window orderOut:nil];
        });
    }
    linkWindows(c);
    if (w && show && !wasVisible && !w->dialog && !w->panesOnly) {
        swapUnder(c, w, true);
        eraseWindowPixels(w);
        NSRect g = globalBounds(w);
        invalidate(c, w, int(g.origin.y), int(g.origin.x), int(NSMaxY(g)), int(NSMaxX(g)));
    }
    if (w && show && !wasVisible && w->dialog) eraseWindowPixels(w);
}
// void SelectWindow(WindowRef): front of the others and active. A hidden window stays hidden until ShowWindow, which then
// erases it and has it updated (Praat selects its windows first, and they stayed black).
B32_THUNK(_SelectWindow) {
    CWindow *w = windowOf(c.args.ptr());
    if (w) uncover(c, w), placeInOrder(w, true);
    if (w) runOnMainThread(^{ if (w->window.visible) [w->window makeKeyAndOrderFront:nil]; });
}
// void BringToFront(WindowRef): front of the others; a hidden window stays hidden (AppKit's ordering would show it).
B32_THUNK(_BringToFront) {
    CWindow *w = windowOf(c.args.ptr());
    if (w) uncover(c, w), placeInOrder(w, true);
    if (w) runOnMainThread(^{
        if (w->window.visible) [w->window orderFront:nil];
    });
}
B32_THUNK(_ActivateWindow) { c.ret(0); }
// Boolean IsWindowCollapsed(WindowRef): whether it is in the Dock (AirportMania asks every frame).
// Boolean IsValidWindowPtr(WindowRef): whether it is a window made here. Penny Arcade Adventures (Torque) shows its
// window only after asking, and the missing call's 0 left the window hidden while the game drew into it.
B32_THUNK(_IsValidWindowPtr) { c.ret(windowOf(c.args.ptr()) ? 1u : 0u); }
B32_THUNK(_IsWindowCollapsed) {
    CWindow *w = windowOf(c.args.ptr());
    c.ret(w && w->window.miniaturized ? 1 : 0);
}
B32_THUNK(_IsWindowVisible) {
    CWindow *w = windowOf(c.args.ptr());
    c.ret(w && w->window.visible);
}
B32_THUNK(_GetWindowPort) { c.ret(c.args.ptr()); }
B32_THUNK(_GetWindowFromPort) { c.ret(c.args.ptr()); }
// void SetPortWindowPort(WindowRef): the window's port, which is the window.
B32_THUNK(_SetPortWindowPort) { currentPort = c.args.ptr(); }
// Rect *GetWindowPortBounds(WindowRef, Rect *): the port's rect, the content's size at the port's origin, and the
// address it is written to, which AmbrosiaTools reads it from (Apeiron X drew none of its sprites with that left out).
B32_THUNK(_GetWindowPortBounds) {
    GuestAddr port = c.args.ptr(), out = c.args.ptr();
    c.ret(out);
    if (!b32::appkit::syncWindowPort(c.rt, port) || !out) return;
    for (uint32_t i = 0; i < 8; i++) c.mem.write<uint8_t>(out + i, c.mem.read<uint8_t>(port + b32::appkit::kPortRect + i));
    // The content's size in a compositing window too: wxWidgets 2.8 makes its GL canvas's AGL buffer rectangle from this height and
    // the canvas's place in the content view (Gridlock).
}
// short GetWindowKind(WindowRef) / void SetWindowKind(WindowRef, short)
B32_THUNK(_GetWindowKind) {
    CWindow *w = windowOf(c.args.ptr());
    c.ret(w ? uint32_t(int32_t(c.mem.read<int16_t>(w->handle + kWindowKind))) : 0);
}
B32_THUNK(_SetWindowKind) {
    GuestAddr window = c.args.ptr();
    int16_t kind = c.args.i32();
    if (windowOf(window)) c.mem.write<int16_t>(window + kWindowKind, kind);
}
// WindowRef FrontWindow(void): the key window, or the front of what's visible.
// WindowRef LMGetWindowList(void): the first window of the list linkWindows keeps.
B32_THUNK(_LMGetWindowList) { c.ret(linkWindows(c)); }
// WindowRef GetWindowList(void): the same first window (SimpleText walks the list from it).
B32_THUNK(_GetWindowList) { c.ret(linkWindows(c)); }
B32_THUNK(_FrontWindow) {
    linkWindows(c);
#if defined(B32_GUEST_PPC)
    // The classic rule: the frontmost visible window, whether or not AppKit lets it be key (a borderless one can't:
    // Cythera's main menu, which takes its clicks only when it is the front window).
    static const bool trace = getenv("B32_TRACE_WINDOWS") != nullptr;
    for (NSWindow *ns in NSApp.orderedWindows) {
        if (!ns.visible) continue;
        for (auto &[handle, window] : windows)
            if (window->window == ns) {
                if (trace) log("FrontWindow: 0x%08x '%s'", handle, ns.title.UTF8String);
                return c.ret(handle);
            }
    }
#endif
    CWindow *front = nullptr;
    // With no key window, as while another program is the active one, the first shown in the program's order (Praat selects the window a
    // press is in until it is the front one).
    if (!NSApp.keyWindow) {
        std::lock_guard guard(windowOrderLock);
        for (CWindow *w : windowOrder)
            if (w->window.visible && !w->overlay) return c.ret(w->handle);
    }
    for (auto &[handle, window] : windows) {
        if (!window->window.visible) continue;
        if (!front || window->window == NSApp.keyWindow || (!NSApp.keyWindow && window->window == NSApp.mainWindow)) front = window;
    }
    c.ret(front ? front->handle : 0);
}
// WindowRef GetFrontWindowOfClass(WindowClass, Boolean mustBeVisible): the frontmost window of that class
// (kAllWindowClasses 0xFFFFFFFF any), in AppKit's order; hidden ones after, when they may be (Angband).
B32_THUNK(_GetFrontWindowOfClass) {
    uint32_t windowClass = c.args.u32();
    bool visible = (c.args.u32() & 0xff) != 0;
    auto matches = [&](CWindow *w) { return windowClass == 0xFFFFFFFF || w->windowClass == windowClass; };
    for (NSWindow *ns in NSApp.orderedWindows)
        for (auto &[handle, window] : windows)
            if (window->window == ns && matches(window) && (!visible || ns.visible)) return c.ret(handle);
    if (!visible)
        for (auto &[handle, window] : windows)
            if (matches(window)) return c.ret(handle);
    c.ret(0);
}
// WindowRef GetNextWindowOfClass(WindowRef, WindowClass, Boolean mustBeVisible): the next one behind it of that class
// (Sort the Socks).
B32_THUNK(_GetNextWindowOfClass) {
    CWindow *from = windowOf(c.args.ptr());
    uint32_t windowClass = c.args.u32();
    bool visible = (c.args.u32() & 0xff) != 0, behind = false;
    if (from)
        for (NSWindow *ns in NSApp.orderedWindows) {
            if (ns == from->window) {
                behind = true;
                continue;
            }
            if (!behind || (visible && !ns.visible)) continue;
            for (auto &[handle, window] : windows)
                if (window->window == ns && (windowClass == 0xFFFFFFFF || window->windowClass == windowClass)) return c.ret(handle);
        }
    c.ret(0);
}
// WindowRef FrontNonFloatingWindow(void): the front window; there are no floating ones here.
GuestAddr b32_frontWindow(Call &c);
B32_THUNK(_FrontNonFloatingWindow) { c.ret(b32_frontWindow(c)); }
B32_THUNK(_SetWRefCon) {
    CWindow *w = windowOf(c.args.ptr());
    uint32_t value = c.args.u32();
    if (w) {
        w->refcon = value;
        c.mem.write<uint32_t>(w->handle + kWindowRefCon, value);
    }
}
B32_THUNK(_GetWRefCon) {
    CWindow *w = windowOf(c.args.ptr());
    c.ret(w ? c.mem.read<uint32_t>(w->handle + kWindowRefCon) : 0);
}
B32_THUNK(_SetWindowTitleWithCFString) {
    CWindow *w = windowOf(c.args.ptr());
    NSString *title = [[object(c) copy] autorelease] ?: @"";
    // On the main thread: AppKit throws when a window's title is set from another (Jetbot sets it from its own thread).
    if (w) {
        NSWindow *ns = w->window;
        runOnMainThread(^{ ns.title = title; });
    }
    c.ret(0);
}
// OSStatus CopyWindowTitleAsCFString(WindowRef, CFStringRef *out): the window's title, a new string the caller releases
// (Subway Scramble's DRM wrapper reads it).
B32_THUNK(_CopyWindowTitleAsCFString) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, bridge(c).toGuest([(w ? w->window.title : @"") copy]));
    c.ret(w ? 0 : uint32_t(-5600));  // errInvalidWindowRef
}
// OSStatus SetWindowAlternateTitle(WindowRef, CFStringRef), CopyWindowAlternateTitle(WindowRef, CFStringRef *): the title for the
// Window menu and the Dock, NULL when there is none (Name Validator).
namespace { char alternateTitleKey; }
// OSStatus EnableSecureEventInput(void), DisableSecureEventInput(void): the keyboard stays shared (NicePlayer in full screen).
B32_THUNK(_EnableSecureEventInput) { c.ret(0); }
B32_THUNK(_DisableSecureEventInput) { c.ret(0); }
B32_THUNK(_SetWindowAlternateTitle) {
    CWindow *w = windowOf(c.args.ptr());
    NSString *title = object(c);
    if (!w) return c.ret(uint32_t(-5600));  // errInvalidWindowRef
    objc_setAssociatedObject(w->window, &alternateTitleKey, title, OBJC_ASSOCIATION_COPY);
    c.ret(0);
}
B32_THUNK(_CopyWindowAlternateTitle) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!w) return c.ret(uint32_t(-5600));
    NSString *title = objc_getAssociatedObject(w->window, &alternateTitleKey);
    if (out) c.mem.write<uint32_t>(out, title ? bridge(c).toGuest([title copy]) : 0);
    c.ret(0);
}
// OSStatus GetWindowRegion(WindowRef, WindowRegionCode, RgnHandle ioWinRgn) (MacWindows.h; it was taken as a Rect *,
// and the rect written over the region's master pointer): the update region (kWindowUpdateRgn 34) as kept, else the
// content's rect in global coordinates (kWindowContentRgn 33, kWindowGlobalPortRgn 40 and the rest), with the title
// bar above it for the structure (32) and the title bar (0) when the window has one (22 points).
B32_THUNK(_GetWindowRegion) {
    CWindow *w = windowOf(c.args.ptr());
    uint32_t code = c.args.u32() & 0xFFFF;
    GuestAddr out = c.args.ptr();
    if (!w) return c.ret(uint32_t(-5600));  // errInvalidWindowRef
    if (!out) return c.ret(uint32_t(-50));
    if (code == 34) {
        b32::appkit::setRegionRecord(c, out, b32::appkit::regionRecordOf(c, c.mem.read<uint32_t>(w->handle + kUpdateRgn)));
        return c.ret(0);
    }
    NSRect g = globalBounds(w);
    int top = int(g.origin.y), left = int(g.origin.x), bottom = int(NSMaxY(g)), right = int(NSMaxX(g));
    int bar = (w->window.styleMask & NSWindowStyleMaskTitled) ? 22 : 0;
    if (code == 32) top -= bar;
    else if (code == 0) bottom = top, top -= bar;
    b32::appkit::setRegionRecord(c, out, b32::appkit::rectRegionRecord(top, left, bottom, right));
    c.ret(0);
}
// OSStatus InvalWindowRect(WindowRef, const Rect *), InvalWindowRgn(WindowRef, RgnHandle): the window's update region
// grows by the rect (its port's coordinates), and WaitNextEvent gives the program an update event for it, as for a
// classic program (CrossCards draws its board on the update event its New Game asks for so; with no update event
// its title picture stayed).
B32_THUNK(_InvalWindowRect) {
    GuestAddr window = c.args.ptr(), r = c.args.ptr();
    if (r) b32::appkit::classicInvalidate(c, window, c.mem.read<int16_t>(r), c.mem.read<int16_t>(r + 2), c.mem.read<int16_t>(r + 4),
                                          c.mem.read<int16_t>(r + 6));
    c.ret(0);
}
B32_THUNK(_InvalWindowRgn) {
    GuestAddr window = c.args.ptr(), rgn = c.args.ptr();
    int b[4];
    if (rgn) {
        regionBox(c.mem, rgn, b);
        if (b[2] > b[0] && b[3] > b[1]) b32::appkit::classicInvalidate(c, window, b[0], b[1], b[2], b[3]);
    }
    c.ret(0);
}
// The Finder decorations a game dresses its window in; nothing to show for them.
B32_THUNK(_SetWindowProxyCreatorAndType) {
    c.args.ptr();
    c.args.u32();
    c.args.u32();
    c.args.u32();
    c.ret(0);
}
// OSStatus RemoveWindowProxy(WindowRef): nothing to remove.
B32_THUNK(_RemoveWindowProxy) {
    c.args.ptr();
    c.ret(0);
}
B32_THUNK(_SetWindowModified) {
    CWindow *w = windowOf(c.args.ptr());
    bool modified = c.args.u32() & 0xFF;
    if (w) runOnMainThread(^{ w->window.documentEdited = modified; });
    c.ret(0);
}
// Boolean IsWindowModified(WindowRef)
B32_THUNK(_IsWindowModified) {
    CWindow *w = windowOf(c.args.ptr());
    __block bool modified = false;
    if (w) runOnMainThread(^{ modified = w->window.documentEdited; });
    c.ret(modified ? 1 : 0);
}
// OSStatus SetWindowContentColor(WindowRef, const RGBColor *): the colour the window's content is erased to as it is
// shown. Director projectors make their screen-sized backdrop black so; it was white around Super Sleuth's stage.
B32_THUNK(_SetWindowContentColor) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr color = c.args.ptr();
    if (w && color)
        w->contentColor = uint32_t(c.mem.read<uint16_t>(color) >> 8) << 16 | uint32_t(c.mem.read<uint16_t>(color + 2) >> 8) << 8 |
                          uint32_t(c.mem.read<uint16_t>(color + 4) >> 8);
    c.ret(0);
}
// OSStatus GetWindowBounds(window, region, Rect *out)
// The height above the content that a compositing window's structure region (kWindowStructureRgn, 32) has and its content (33) has not: the title bar and toolbar, as
// HIViewConvertPoint counts them. Qt 4.5 takes the structure's corner from a mouse position and converts the rest with a NULL view, and with the content's corner every
// point came out a title bar too high: its buttons and tables took no press (Kid3).
namespace {
CGFloat structureBar(CWindow *w, uint32_t region) {
    if (!w || region != 32 || !w->compositing) return 0;
    __block CGFloat bar = 0;
    NSWindow *ns = w->window;
    runOnMainThread(^{ bar = ns.frame.size.height - [ns contentRectForFrameRect:ns.frame].size.height; });
    return bar;
}
// The title bar's rectangle (kWindowTitleBarRgn, 0), 22 points as GetWindowRegion has it, above the content and a toolbar. The NCH programs add its height to their window's, and
// with the content for it Pitch Perfect's window was twice as high as what it shows.
NSRect titleBarOf(CWindow *w) {
    __block bool titled = false;
    NSWindow *ns = w->window;
    runOnMainThread(^{ titled = (ns.styleMask & NSWindowStyleMaskTitled) != 0; });
    const NSRect content = globalBounds(w), whole = NSMakeRect(content.origin.x, content.origin.y - structureBar(w, 32), content.size.width, 22);
    if (!titled) return NSMakeRect(content.origin.x, content.origin.y, 0, 0);
    return w->compositing ? whole : NSMakeRect(content.origin.x, content.origin.y - 22, content.size.width, 22);
}
NSRect withBar(NSRect content, CGFloat bar) { return NSMakeRect(content.origin.x, content.origin.y - bar, content.size.width, content.size.height + bar); }
}  // namespace
B32_THUNK(_GetWindowBounds) {
    CWindow *w = windowOf(c.args.ptr());
    const uint32_t region = c.args.u32() & 0xFFFF;
    GuestAddr out = c.args.ptr();
    if (w) writeRect(c, out, region == 0 ? titleBarOf(w) : withBar(globalBounds(w), structureBar(w, region)));
    c.ret(0);
}
// OSStatus ConstrainWindowToScreen(WindowRef, WindowRegionCode, WindowConstrainOptions, const Rect *screen, Rect
// *outStructure): the window stays where it is (AppKit keeps it on a screen); the structure bounds written are its
// own (Second Life).
B32_THUNK(_ConstrainWindowToScreen) {
    CWindow *w = windowOf(c.args.ptr());
    c.args.u32();
    c.args.u32();
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (w && out) writeRect(c, out, globalBounds(w));
    c.ret(0);
}
// OSStatus HIWindowGetAvailablePositioningBounds(CGDirectDisplayID, HICoordinateSpace, HIRect *) (10.5): the
// screen's room for windows (below the menu bar, beside the Dock), in global points whichever space is asked
// (AlterAeon).
namespace {
NSRect availableBounds();  // below, with the zoom states
void writeHIRect(Call &c, GuestAddr out, NSRect r);  // below
}  // namespace
B32_THUNK(_HIWindowGetAvailablePositioningBounds) {
    c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) writeHIRect(c, out, availableBounds());
    c.ret(0);
}
// void HIPointConvert(HIPoint *, HICoordinateSpace from, void *fromObject, HICoordinateSpace to, void *toObject)
// (10.4u HIGeometry.h): global points (kHICoordSpace72DPIGlobal 1; kHICoordSpaceScreenPixel 2 taken the same),
// a window's (3: from its corner, which here is its content's) and a view's (4: through AppKit's own conversion to
// the window's flipped content view). Destination Insemination.
namespace {
NSPoint pointToGlobal(NSPoint p, uint32_t space, GuestAddr object) {
    if (space == 4) {
        CControl *control = controlOf(object);
        if (!control || !control->view || !control->window) return p;
        __block NSPoint inContent;
        NSView *view = (NSView *)control->view;
        NSView *content = control->window->content;
        runOnMainThread(^{ inContent = [view convertPoint:p toView:content]; });
        p = inContent, space = 3, object = control->window->handle;
    }
    if (space == 3)
        if (CWindow *w = windowOf(object)) {
            NSRect r = globalBounds(w);
            return NSMakePoint(r.origin.x + p.x, r.origin.y + p.y);
        }
    return p;
}
NSPoint pointFromGlobal(NSPoint p, uint32_t space, GuestAddr object) {
    CControl *control = space == 4 ? controlOf(object) : nullptr;
    CWindow *w = space == 3 ? windowOf(object) : control ? control->window : nullptr;
    if (!w) return p;
    NSRect r = globalBounds(w);
    p = NSMakePoint(p.x - r.origin.x, p.y - r.origin.y);
    if (control && control->view) {
        __block NSPoint inView;
        NSView *view = (NSView *)control->view;
        NSView *content = w->content;
        runOnMainThread(^{ inView = [view convertPoint:p fromView:content]; });
        p = inView;
    }
    return p;
}
}  // namespace
// OSStatus HIViewConvertPoint(HIPoint *, HIViewRef from, HIViewRef to): through the window's content view, by
// AppKit's own conversion; a NULL view is the window's coordinates: its content's (Plort), and in a compositing
// window its root view's, which starts at the top of the title bar. HIView.h says only "window-relative"; the title
// bar is added because Qt 4 takes its GL widget's AGL buffer rectangle as the frame's height less this point's y and
// the widget's height, which comes out right only so (QtMutatris).
B32_THUNK(_HIViewConvertPoint) {
    GuestAddr point = c.args.ptr();
    CControl *from = controlOf(c.args.ptr()), *to = controlOf(c.args.ptr());
    CWindow *w = from ? from->window : to ? to->window : nullptr;
    if (!point || !w) return c.ret(point ? 0 : uint32_t(-50));
    NSPoint p = NSMakePoint(c.mem.read<float>(point), c.mem.read<float>(point + 4));
    NSView *content = w->content, *fromView = from ? (NSView *)from->view : nil, *toView = to ? (NSView *)to->view : nil;
    NSWindow *ns = w->window;
    bool compositing = w->compositing;
    // A view that draws through the window's port, which starts at the content here: REALbasic 2011 sets the port's origin from this
    // point, and drew RealArchiver's window the title bar's and toolbar's height too low.
    const bool throughPort = drawingView == w && b32::appkit::portReadInDraw;
    __block NSPoint result = p;
    runOnMainThread(^{
        CGFloat bar = compositing && !throughPort ? ns.frame.size.height - [ns contentRectForFrameRect:ns.frame].size.height : 0;
        // An HIView's coordinates start at its top left; a control's NSView that isn't flipped starts at its bottom
        // left, and the point is turned over in it on the way in and out (wxWidgets 2.8's GL canvas, a user pane: its
        // top came out as its bottom, and its AGL buffer rectangle fell below the window in Gridlock).
        auto turn = [](NSView *v, NSPoint q) { return v.isFlipped ? q : NSMakePoint(q.x, v.bounds.size.height - q.y); };
        NSPoint inContent = fromView ? turn(content, [fromView convertPoint:turn(fromView, p) toView:content])
                                     : NSMakePoint(p.x, p.y - bar);
        result = toView ? turn(toView, [toView convertPoint:turn(content, inContent) fromView:content])
                        : NSMakePoint(inContent.x, inContent.y + bar);
    });
    if (getenv("B32_TRACE_WINDOWS")) log("HIViewConvertPoint %g,%g from 0x%08x to 0x%08x: %g,%g", p.x, p.y, from ? from->handle : 0, to ? to->handle : 0, result.x, result.y);
    c.mem.write<float>(point, float(result.x));
    c.mem.write<float>(point + 4, float(result.y));
    c.ret(0);
}
// OSStatus HIViewConvertRect(HIRect *, HIViewRef from, HIViewRef to): as HIViewConvertPoint, the rectangle's
// corners (Jetbot).
B32_THUNK(_HIViewConvertRect) {
    GuestAddr rect = c.args.ptr();
    CControl *from = controlOf(c.args.ptr()), *to = controlOf(c.args.ptr());
    CWindow *w = from ? from->window : to ? to->window : nullptr;
    if (!rect || !w) return c.ret(rect ? 0 : uint32_t(-50));
    NSRect r = NSMakeRect(c.mem.read<float>(rect), c.mem.read<float>(rect + 4), c.mem.read<float>(rect + 8), c.mem.read<float>(rect + 12));
    NSView *content = w->content, *fromView = from ? (NSView *)from->view : nil, *toView = to ? (NSView *)to->view : nil;
    __block NSRect result = r;
    // With no view, from the top of the title bar, as HIViewConvertPoint has it. Without the bar Beyond Compare placed its buttons a title bar too high on the screen, and took no
    // press for one of theirs.
    NSWindow *ns = w->window;
    const bool counted = w->compositing && !(drawingView == w && b32::appkit::portReadInDraw);
    runOnMainThread(^{
        const CGFloat bar = counted ? ns.frame.size.height - [ns contentRectForFrameRect:ns.frame].size.height : 0;
        // Top-left coordinates in each view, as HIViewConvertPoint.
        auto turn = [](NSView *v, NSRect q) {
            return v.isFlipped ? q : NSMakeRect(q.origin.x, v.bounds.size.height - q.origin.y - q.size.height, q.size.width, q.size.height);
        };
        NSRect inContent = fromView ? turn(content, [fromView convertRect:turn(fromView, r) toView:content]) : NSOffsetRect(r, 0, -bar);
        result = toView ? turn(toView, [toView convertRect:turn(content, inContent) fromView:content]) : NSOffsetRect(inContent, 0, bar);
    });
    c.mem.write<float>(rect, float(result.origin.x));
    c.mem.write<float>(rect + 4, float(result.origin.y));
    c.mem.write<float>(rect + 8, float(result.size.width));
    c.mem.write<float>(rect + 12, float(result.size.height));
    c.ret(0);
}
// OSStatus HIViewSetTextFont(HIViewRef, HIViewPartCode, CTFontRef) (10.5): the font of a view that shows text
// (Singleplayer).
B32_THUNK(_HIViewSetTextFont) {
    CControl *control = controlOf(c.args.ptr());
    c.args.u32();
    id font = bridge(c).toHost(c.args.ptr());
    if (!control) return c.ret(uint32_t(kControlNotFound));
    id view = control->view;
    if ([font isKindOfClass:[NSFont class]] && [view respondsToSelector:@selector(setFont:)])
        runOnMainThread(^{ [view setFont:font]; });
    c.ret(0);
}
// OSStatus HIViewSetTextHorizontalFlush(HIViewRef, HIViewPartCode, HIThemeTextHorizontalFlush): a text field's
// alignment, left (0), centre (1) or right (2) (HITheme.h); Singleplayer. HIViewSetTextVerticalFlush: accepted.
B32_THUNK(_HIViewSetTextHorizontalFlush) {
    CControl *control = controlOf(c.args.ptr());
    c.args.u32();
    uint32_t flush = c.args.u32();
    if (!control) return c.ret(uint32_t(kControlNotFound));
    id view = control->view;
    if (flush <= 2 && [view isKindOfClass:[NSTextField class]])
        runOnMainThread(^{
            ((NSTextField *)view).alignment = flush == 1 ? NSTextAlignmentCenter : flush == 2 ? NSTextAlignmentRight : NSTextAlignmentLeft;
        });
    c.ret(0);
}
B32_THUNK(_HIViewSetTextVerticalFlush) {
    CControl *control = controlOf(c.args.ptr());
    c.args.u32();
    c.args.u32();
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
// Boolean HIViewIsActive(HIViewRef, Boolean *latentActive): whether its window is active, as IsWindowActive.
B32_THUNK(_HIViewIsActive) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr latent = c.args.ptr();
    __block bool active = false;
    if (control && control->window) {
        NSWindow *ns = control->window->window;
        runOnMainThread(^{ active = ns.keyWindow || ns.mainWindow; });
    }
    if (latent) c.mem.write<uint8_t>(latent, 1);
    c.ret(active ? 1 : 0);
}
// OSStatus HIViewSetZOrder(HIViewRef, HIViewZOrderOp, HIViewRef other) (Jetbot): the view put above (1) or below
// (2) the other, or all its siblings.
B32_THUNK(_HIViewSetZOrder) {
    CControl *control = controlOf(c.args.ptr());
    uint32_t op = c.args.u32();
    CControl *other = controlOf(c.args.ptr());
    if (!control) return c.ret(uint32_t(kControlNotFound));
    NSView *view = (NSView *)control->view, *relative = other ? (NSView *)other->view : nil;
    runOnMainThread(^{
        NSView *parent = view.superview;
        if (!parent || (relative && relative.superview != parent)) return;
        [view retain];
        [view removeFromSuperview];
        [parent addSubview:view positioned:op == 2 ? NSWindowBelow : NSWindowAbove relativeTo:relative];
        [view release];
    });
    c.ret(0);
}
namespace {
void drawViewWithContext(Call &c, CControl *control, NSRect clip = NSZeroRect);
}  // namespace
extern "C" void CGContextResetClip(CGContextRef);  // CoreGraphics', not in its headers
namespace {
// A view of the program's own class marked to be drawn is drawn by its handlers, with the views in it, when the main
// run loop next comes round, as HIToolbox drew a compositing window's invalid views from its event loop: Qt 4's
// Carbon widgets mark their views (HIViewSetNeedsDisplayInRegion) and draw only on the kEventControlDraw that
// follows, never calling HIViewRender (QtMutatris). Marks before the draw make one draw. A view of a standard kind with
// a kEventControlDraw handler of the program's own on it is drawn the same way: wxWidgets 2.8 draws its windows from
// such handlers on user panes (TinyTumblers Editor).
bool hasOwnDrawHandler(CControl *control) {
    auto found = targets.find(control->target);
    if (found == targets.end()) return false;
    for (Handler *h : found->second->handlers)
        for (auto [cls, kind] : h->types)
            if (cls == kClassControl && kind == 4) return true;
    return false;
}
// The shown views over a rect of a window's content, bottom to top in the order they are stacked, each with the part
// of the rect it shows (content coordinates): a hidden view and the views in it are left out, and a view shows only
// within the views it is in.
void addViewsInRect(NSView *v, NSRect visible, NSView *content, NSRect r, std::vector<std::pair<NSView *, NSRect>> &out) {
    for (NSView *sub in v.subviews) {
        if (sub.hidden) continue;
        NSRect shown = NSIntersectionRect(visible, [sub convertRect:sub.bounds toView:content]);
        NSRect part = NSIntersectionRect(shown, r);
        if (NSIsEmptyRect(part)) continue;
        out.push_back({sub, part});
        addViewsInRect(sub, shown, content, r, out);
    }
}
// A rect of a window's content drawn again by the views over it that draw with handlers of their own, bottom to top,
// each clipped to the rect, as HIToolbox composited the invalid part of a window. The views draw straight into the
// window's pixels, so a view drawn alone covered the views stacked above it (Kakuro Nichiyou's editor spin box, under
// its scroll area, drew over the logo each time its text field's cursor blinked) and left no background behind a
// view that draws none (the status bar's text over its last message).
void drawWindowRect(Call &c, CWindow *w, NSRect r) {
    NSView *content = w->content;
    if (!content) return;
    __block std::vector<std::pair<NSView *, NSRect>> found;
    runOnMainThread(^{ addViewsInRect(content, content.bounds, content, r, found); });
    // The content view itself first, under the views in it, when the program draws in it: wxWidgets puts a frame's
    // handlers on it (iXiangQi's board).
    if (auto root = rootViews.find(w->handle); root != rootViews.end() && hasOwnDrawHandler(root->second)) {
        NSRect part = NSIntersectionRect(r, content.bounds);
        if (!NSIsEmptyRect(part)) drawViewWithContext(c, root->second, part);
    }
    for (auto &[v, part] : found) {
        auto it = controlByView.find((void *)v);
        if (it == controlByView.end()) continue;
        CControl *k = it->second;
        if (k->window == w && (k->ownClass || hasOwnDrawHandler(k))) drawViewWithContext(c, k, part);
    }
    // The controls NewControl made are views of a compositing window too, over the ones added before them, and the
    // program never draws them itself: REALbasic's push buttons (Atomic Combat's New Game and Quit).
    if (w->compositing)
        b32::appkit::drawClassicControlsIn(c, w->handle, int(std::floor(NSMinY(r))), int(std::floor(NSMinX(r))), int(std::ceil(NSMaxY(r))),
                                           int(std::ceil(NSMaxX(r))));
}
NSRect contentRectOf(CControl *control) {
    __block NSRect r = NSZeroRect;
    NSView *view = control->view, *content = control->window ? control->window->content : nil;
    if (view && content) runOnMainThread(^{ r = [view convertRect:view.bounds toView:content]; });
    return r;
}
void queueOwnDraw(CControl *control) {
    if (control->drawQueued || !(control->ownClass || hasOwnDrawHandler(control))) return;
    control->drawQueued = true;
    void (^work)(void) = ^{
        control->drawQueued = false;
        if (!control->window || [(NSView *)control->view isHidden]) return;
        if (![(NSView *)control->view isDescendantOf:control->window->content]) return;  // a toolbar item's, which AppKit draws
        Runtime &rt = b32::objc::Bridge::shared()->runtime();
        Cpu &cpu = Runtime::threadCpu();
        Call c{rt, cpu, rt.mem(), rt.heap(), Args(cpu), "kEventControlDraw"};
        // HIToolbox painted a compositing window's background under a view before it drew again, and a view draws only its
        // lines or text (Audio Overload's scope went black under all its earlier lines).
        const NSRect place = contentRectOf(control);
        if (control->window->compositing && !NSIsEmptyRect(place)) eraseWindowPixels(control->window, place);
        drawWindowRect(c, control->window, place);
        showWindowPixels(rt, control->window);
    };
    // Marked from inside a draw handler, the view waits for the screen's next refresh. pgAdmin's SQL pane does so at each draw, and it was drawn 500 times a second.
    if (drawingView) return dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 60), dispatch_get_main_queue(), work);
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, work);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
// Part of a compositing window drawn again when the main run loop next comes round, all the parts named before that in one. HIView marks the places a view leaves and comes to
// by itself, and Qt 4 counts on it (Kid3's table of tags stayed undrawn after the part above it was closed).
std::unordered_map<GuestAddr, NSRect> movedOver;  // main thread
void queueRectDraw(CWindow *window, NSRect place) {
    if (!window || !window->compositing || !window->window.isVisible || NSIsEmptyRect(place)) return;
    const GuestAddr handle = window->handle;
    auto [it, first] = movedOver.try_emplace(handle, place);
    if (!first) {
        it->second = NSUnionRect(it->second, place);
        return;
    }
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        const NSRect all = movedOver[handle];
        movedOver.erase(handle);
        CWindow *w = windowOf(handle);
        if (!w || !w->content) return;
        const NSRect part = NSIntersectionRect(all, w->content.bounds);
        if (NSIsEmptyRect(part)) return;
        Runtime &rt = b32::objc::Bridge::shared()->runtime();
        Cpu &cpu = Runtime::threadCpu();
        Call c{rt, cpu, rt.mem(), rt.heap(), Args(cpu), "kEventControlDraw"};
        eraseWindowPixels(w, part);
        drawWindowRect(c, w, part);
        showWindowPixels(rt, w);
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
// Whether the program draws the view or one inside it: its pixels are the window's then, and they stay there when the view goes.
bool drawnByProgram(CControl *control) {
    if (control->ownClass || hasOwnDrawHandler(control)) return true;
    for (NSView *sub in ((NSView *)control->view).subviews)
        if (auto it = controlByView.find((void *)sub); it != controlByView.end() && drawnByProgram(it->second)) return true;
    return false;
}
// `change` moves, shows or hides the view, and what it covered before and after is drawn again, when the program draws it. Main thread.
void changeAndDraw(CControl *control, void (^change)(void)) {
    const bool own = control->window && control->window->compositing && drawnByProgram(control);
    NSView *view = (NSView *)control->view;
    const NSRect before = own && !view.hiddenOrHasHiddenAncestor ? contentRectOf(control) : NSZeroRect;
    change();
    const NSRect after = own && !view.hiddenOrHasHiddenAncestor ? contentRectOf(control) : NSZeroRect;
    if (NSEqualRects(before, after)) return;
    queueRectDraw(control->window, before);
    queueRectDraw(control->window, after);
}
// The whole of a compositing window's content drawn again when the main run loop next comes round.
void queueWindowDraw(GuestAddr handle) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        CWindow *w = windowOf(handle);
        if (!w || !w->content) return;
        Runtime &rt = b32::objc::Bridge::shared()->runtime();
        Cpu &cpu = Runtime::threadCpu();
        Call c{rt, cpu, rt.mem(), rt.heap(), Args(cpu), "kEventControlDraw"};
        __block NSRect all;
        NSView *content = w->content;
        runOnMainThread(^{ all = content.bounds; });
        drawWindowRect(c, w, all);
        showWindowPixels(rt, w);
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
}  // namespace
static void queueMoved(NSView *view, NSRect before) {
    NSWindow *ns = view.window;
    if (!ns || !view.superview || view.hiddenOrHasHiddenAncestor) return;
    for (auto &[handle, w] : windows) {
        if (w->window != ns || !w->compositing) continue;
        queueRectDraw(w, [view.superview convertRect:before toView:w->content]);
        queueRectDraw(w, [view.superview convertRect:view.frame toView:w->content]);
        return;
    }
}
// OSStatus HIViewSetNeedsDisplayInShape(HIViewRef, HIShapeRef, Boolean): the whole view, as InRegion.
B32_THUNK(_HIViewSetNeedsDisplayInShape) {
    CControl *control = controlOf(c.args.ptr());
    c.args.ptr();
    bool needs = c.args.u32() & 0xff;
    if (control && needs) queueOwnDraw(control);
    if (control && needs) runOnMainThread(^{ ((NSView *)control->view).needsDisplay = YES; });
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
// OSStatus HIViewSetSubviewsNeedDisplayInShape(HIViewRef, HIShapeRef, Boolean): the view and all in it. VideoPad looks the function up and calls the result
// without a check. OSStatus HISliderSetTickMarkCount(HIViewRef, ItemCount).
B32_THUNK(_HIViewSetSubviewsNeedDisplayInShape) {
    CControl *control = controlOf(c.args.ptr());
    c.args.ptr();
    const bool needs = c.args.u32() & 0xff;
    if (!control || !control->view) return c.ret(uint32_t(kControlNotFound));
    __block NSArray<NSView *> *inside = nil;
    NSView *view = (NSView *)control->view;
    if (needs) {
        queueOwnDraw(control);
        runOnMainThread(^{
            NSMutableArray<NSView *> *all = [NSMutableArray arrayWithObject:view];
            for (NSUInteger i = 0; i < all.count; i++) [all addObjectsFromArray:all[i].subviews];
            for (NSView *v in all) v.needsDisplay = YES;
            inside = [all copy];
        });
        for (NSView *v in inside)
            if (auto it = controlByView.find((void *)v); it != controlByView.end() && it->second != control) queueOwnDraw(it->second);
        [inside release];
    }
    c.ret(0);
}
B32_THUNK(_HISliderSetTickMarkCount) {
    CControl *control = controlOf(c.args.ptr());
    const uint32_t count = c.args.u32();
    NSView *view = control ? (NSView *)control->view : nil;
    if ([view isKindOfClass:[NSSlider class]]) runOnMainThread(^{ ((NSSlider *)view).numberOfTickMarks = NSInteger(count); });
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
// OSStatus HIViewNewTrackingArea(HIViewRef, HIShapeRef, HIViewTrackingAreaID (UInt64), HIViewTrackingAreaRef *) and
// HIViewDisposeTrackingArea(HIViewTrackingAreaRef): a number stands for the area; no mouse-entered or -exited
// events are sent for it.
B32_THUNK(_HIViewNewTrackingArea) {
    c.args.ptr();
    c.args.ptr();
    c.args.u64();
    GuestAddr out = c.args.ptr();
    static uint32_t next = 1;
    if (out) c.mem.write<uint32_t>(out, next++);
    c.ret(0);
}
B32_THUNK(_HIViewDisposeTrackingArea) {
    c.args.ptr();
    c.ret(0);
}
// OSStatus SetWindowProxyAlias(WindowRef, AliasHandle), Boolean IsWindowPathSelectEvent(WindowRef, EventRef): no proxy icon, so no
// path menu. OSStatus HIObjectSetAccessibilityIgnored(HIObjectRef, Boolean): nothing reads it. OSErr
// HandleControlSetCursor(ControlRef, Point, EventModifiers, Boolean *wasSet): the control sets no cursor (DiskCatalogMaker).
B32_THUNK(_SetWindowProxyAlias) { c.ret(0); }
B32_THUNK(_IsWindowPathSelectEvent) { c.ret(0); }
B32_THUNK(_HIObjectSetAccessibilityIgnored) { c.ret(0); }
B32_THUNK(_HandleControlSetCursor) {
    c.args.ptr(), c.args.u32(), c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, 0);
    c.ret(0);
}
// OSStatus GetWindowResizeLimits(WindowRef, HISize *least, HISize *most): two floats each.
B32_THUNK(_GetWindowResizeLimits) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr least = c.args.ptr(), most = c.args.ptr();
    if (!w) return c.ret(uint32_t(-5600));
    __block NSSize small = NSZeroSize, large = NSZeroSize;
    runOnMainThread(^{ small = w->window.contentMinSize, large = w->window.contentMaxSize; });
    if (least) c.mem.write<float>(least, float(small.width)), c.mem.write<float>(least + 4, float(small.height));
    if (most) c.mem.write<float>(most, float(large.width)), c.mem.write<float>(most + 4, float(large.height));
    c.ret(0);
}
// Boolean IsUserCancelEventRef(EventRef): Escape, or Command and a period.
B32_THUNK(_IsUserCancelEventRef) {
    auto it = events.find(c.args.ptr());
    bool cancel = false;
    if (it != events.end() && it->second->cls == fourCC("keyb")) {
        auto &bytes = it->second->params[fourCC("kchr")];
        cancel = !bytes.empty() && bytes[0] == 0x1B;
    }
    c.ret(cancel ? 1 : 0);
}
// Boolean HIViewIsValid(HIViewRef), OSStatus HIViewSetBoundsOrigin(HIViewRef, x, y): a view's contents stay from its top left.
// OSStatus SetMouseTrackingRegionEnabled(MouseTrackingRef, Boolean). OSStatus CollapseAllWindows(Boolean): to the Dock or back.
B32_THUNK(_HIViewIsValid) { c.ret(controlOf(c.args.ptr()) ? 1 : 0); }
B32_THUNK(_HIViewSetBoundsOrigin) { c.ret(controlOf(c.args.ptr()) ? 0 : uint32_t(kControlNotFound)); }
B32_THUNK(_SetMouseTrackingRegionEnabled) { c.ret(0); }
B32_THUNK(_CollapseAllWindows) {
    const bool collapse = c.args.u32() & 0xff;
    runOnMainThread(^{
        for (auto &[handle, w] : windows)
            if (collapse ? w->window.visible : w->window.miniaturized) collapse ? [w->window miniaturize:nil] : [w->window deminiaturize:nil];
    });
    c.ret(0);
}
// OSStatus GetWindowDefaultButton(WindowRef, ControlRef *): the button whose key is Return.
B32_THUNK(_GetWindowDefaultButton) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr(), found = 0;
    if (w)
        for (CControl *k : w->controls)
            if ([(id)k->view isKindOfClass:NSButton.class] && [((NSButton *)k->view).keyEquivalent isEqualToString:@"\r"]) found = k->handle;
    if (out) c.mem.write<uint32_t>(out, found);
    c.ret(0);
}
// OSErr GetTabContentRect(ControlRef, Rect *): inside the tabs control's box.
B32_THUNK(_GetTabContentRect) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    NSView *box = control ? control->label ?: (NSView *)control->view : nil;
    if (!box) return c.ret(uint32_t(kControlNotFound));
    if (out && [box isKindOfClass:B32CarbonTabs.class]) {
        const NSRect whole = box.frame;
        writeRect(c, out, NSInsetRect(NSMakeRect(whole.origin.x, whole.origin.y + 22, whole.size.width, std::max<CGFloat>(whole.size.height - 22, 0)), 4, 4));
        return c.ret(0);
    }
    if (out) writeRect(c, out, NSInsetRect(NSMakeRect(box.frame.origin.x, box.frame.origin.y + 11, box.frame.size.width, box.frame.size.height - 11), 4, 4));
    c.ret(0);
}
// OSStatus SetWindowProxyFSSpec(WindowRef, const FSSpec *): no proxy icon here either (Nestopia, as it opens a game).
B32_THUNK(_SetWindowProxyFSSpec) {
    c.args.ptr();
    c.args.ptr();
    c.ret(0);
}
// OSStatus HIWindowSetProxyFSRef(WindowRef, const FSRef *): no proxy icon here, as RemoveWindowProxy.
B32_THUNK(_HIWindowSetProxyFSRef) {
    c.args.ptr();
    c.args.ptr();
    c.ret(0);
}
// Boolean IsWindowUpdatePending(WindowRef): false; updates are drawn as they are asked for.
B32_THUNK(_IsWindowUpdatePending) {
    c.args.ptr();
    c.ret(0);
}
// OSStatus HIGrowBoxViewSetTransparent(HIViewRef, Boolean): no grow box is drawn here (Jetbot).
B32_THUNK(_HIGrowBoxViewSetTransparent) {
    c.args.ptr();
    c.args.u32();
    c.ret(0);
}
B32_THUNK(_HIPointConvert) {
    GuestAddr point = c.args.ptr();
    uint32_t from = c.args.u32();
    GuestAddr fromObject = c.args.ptr();
    uint32_t to = c.args.u32();
    GuestAddr toObject = c.args.ptr();
    if (!point) return;
    NSPoint p = NSMakePoint(c.mem.read<float>(point), c.mem.read<float>(point + 4));
    p = pointFromGlobal(pointToGlobal(p, from, fromObject), to, toObject);
    c.mem.write<float>(point, float(p.x));
    c.mem.write<float>(point + 4, float(p.y));
}
// OSStatus HIWindowFlush(HIWindowRef) (10.5): what is drawn in the window's port is shown, as QDFlushPortBuffer does
// (the window is its port here; StoneLoops).
void showViewPortIfAny(Runtime &rt, GuestAddr port);  // quickdraw.mm
B32_THUNK(_HIWindowFlush) {
    GuestAddr window = c.args.ptr();
    showViewPortIfAny(c.rt, window);
    c.ret(0);
}
// Rect *GetWindowUserState(WindowRef, Rect *), GetWindowStandardState(...), and their Set calls: the frames a zoom
// goes between, global; the user state is where the window is until the program sets one, the standard state the
// screen's room for windows.
namespace {
std::unordered_map<GuestAddr, std::pair<NSRect, NSRect>> zoomStates;  // user, standard (zero if not set)
NSRect availableBounds() {
    CGFloat height = NSScreen.screens.firstObject.frame.size.height;
    NSRect visible = NSScreen.mainScreen.visibleFrame;
    return NSMakeRect(visible.origin.x, height - NSMaxY(visible), visible.size.width, visible.size.height);
}
NSRect readGlobalRect(Call &c, GuestAddr at) {
    int16_t top = c.mem.read<int16_t>(at), left = c.mem.read<int16_t>(at + 2), bottom = c.mem.read<int16_t>(at + 4),
            right = c.mem.read<int16_t>(at + 6);
    return NSMakeRect(left, top, right - left, bottom - top);
}
}  // namespace
B32_THUNK(_GetWindowUserState) {
    GuestAddr window = c.args.ptr(), out = c.args.ptr();
    CWindow *w = windowOf(window);
    NSRect r = zoomStates[window].first;
    if (NSIsEmptyRect(r) && w) r = globalBounds(w);
    if (out) writeRect(c, out, r);
    c.ret(out);
}
B32_THUNK(_GetWindowStandardState) {
    GuestAddr window = c.args.ptr(), out = c.args.ptr();
    NSRect r = zoomStates[window].second;
    if (NSIsEmptyRect(r)) r = availableBounds();
    if (out) writeRect(c, out, r);
    c.ret(out);
}
B32_THUNK(_SetWindowUserState) {
    GuestAddr window = c.args.ptr(), in = c.args.ptr();
    if (in) zoomStates[window].first = readGlobalRect(c, in);
}
B32_THUNK(_SetWindowStandardState) {
    GuestAddr window = c.args.ptr(), in = c.args.ptr();
    if (in) zoomStates[window].second = readGlobalRect(c, in);
}
// Boolean TrackGoAway(WindowRef, Point), TrackBox(WindowRef, Point, WindowPartCode): the button let go inside the box.
// AppKit tracks its own title bar's buttons, so a program asks only when it was told of a click there: yes.
B32_THUNK(_TrackGoAway) { c.ret(1); }
B32_THUNK(_TrackBox) { c.ret(1); }
// Boolean CheckWindowPosition(...), OSStatus AutoPositionWindow(...): not in the headers (Key Caps calls them once at
// start-up, after placing its window); the window stays where the program put it.
B32_THUNK(_CheckWindowPosition) { c.ret(0); }
B32_THUNK(_AutoPositionWindow) { c.ret(0); }

// OSStatus GetAvailableWindowPositioningBounds(GDHandle, Rect *out): the main screen less the menu bar and Dock.
B32_THUNK(_GetAvailableWindowPositioningBounds) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    NSScreen *screen = NSScreen.mainScreen;
    CGFloat height = NSScreen.screens.firstObject.frame.size.height;
    NSRect visible = screen.visibleFrame;
    writeRect(c, out, NSMakeRect(visible.origin.x, height - NSMaxY(visible), visible.size.width, visible.size.height));
    if (getenv("B32_TRACE_WINDOWS"))
        log("GetAvailableWindowPositioningBounds: %g,%g %g x %g (screen height %g) -> top %d left %d bottom %d right %d",
            visible.origin.x, visible.origin.y, visible.size.width, visible.size.height, height, c.mem.read<int16_t>(out),
            c.mem.read<int16_t>(out + 2), c.mem.read<int16_t>(out + 4), c.mem.read<int16_t>(out + 6));
    c.ret(0);
}
// OSStatus GetWindowStructureWidths(WindowRef, Rect *out): the frame's width on each side, the title bar on top.
B32_THUNK(_GetWindowStructureWidths) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    NSRect frame = w ? w->window.frame : NSZeroRect, content = w ? [w->window contentRectForFrameRect:frame] : NSZeroRect;
    const int16_t widths[4] = {int16_t(NSMaxY(frame) - NSMaxY(content)), int16_t(content.origin.x - frame.origin.x),
                               int16_t(content.origin.y - frame.origin.y), int16_t(NSMaxX(frame) - NSMaxX(content))};
    c.mem.writeArray<int16_t>(out, widths, 4);
    if (getenv("B32_TRACE_WINDOWS")) log("GetWindowStructureWidths: %d %d %d %d", widths[0], widths[1], widths[2], widths[3]);
    c.ret(0);
}
// GDHandle GetWindowGreatestAreaDevice(WindowRef, WindowRegionCode, GDHandle *out, Rect *outBounds): the main screen.
B32_THUNK(_GetWindowGreatestAreaDevice) {
    c.args.ptr();
    c.args.u32();
    GuestAddr device = c.args.ptr(), bounds = c.args.ptr();
    if (device) c.mem.write<uint32_t>(device, b32::appkit::mainDeviceHandle(c.rt));
    NSRect screen = NSScreen.screens.firstObject.frame;
    if (bounds) writeRect(c, bounds, NSMakeRect(0, 0, screen.size.width, screen.size.height));
    c.ret(0);
}
// OSStatus HIWindowGetGreatestAreaDisplay(WindowRef, WindowRegionCode, HICoordinateSpace, CGDirectDisplayID *, HIRect *): the same, as a display.
B32_THUNK(_HIWindowGetGreatestAreaDisplay) {
    for (int i = 0; i < 3; i++) c.args.u32();
    const GuestAddr display = c.args.ptr(), bounds = c.args.ptr();
    if (display) c.mem.write<uint32_t>(display, CGMainDisplayID());
    const NSRect screen = NSScreen.screens.firstObject.frame;
    const float r[4] = {0, 0, float(screen.size.width), float(screen.size.height)};
    if (bounds) c.mem.writeArray<float>(bounds, r, 4);
    c.ret(0);
}
// OSStatus HIViewSimulateClick(HIViewRef, HIViewPartCode, UInt32 modifiers, HIViewPartCode *): a press of a button's view, with its action.
B32_THUNK(_HIViewSimulateClick) {
    CControl *control = controlOf(c.args.ptr());
    const uint32_t part = c.args.u32();
    c.args.u32();
    const GuestAddr out = c.args.ptr();
    NSView *view = control ? (NSView *)control->view : nil;
    if ([view isKindOfClass:[NSButton class]]) runOnMainThread(^{ [(NSButton *)view performClick:nil]; });
    if (out) c.mem.write<int16_t>(out, int16_t(control ? part : 0));
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
// void MoveWindow(WindowRef, short h, short v, Boolean front): the content's top left to (h, v) on the screen.
namespace {
void sendBoundsChanged(Call &c, CWindow *w, NSRect before);
NSRect sendBoundsChanging(Call &c, CWindow *w, NSRect before, NSRect proposed);
}
// A compositing window the program moved or sized while it shows: moved, it takes its picture along, and a part it did not cover
// has its background painted and its views drawn. Without that Express Scribe's file dialog, which grows after it opens, showed
// the main window's status bar along its bottom.
namespace {
void placeChanged(CWindow *w, NSRect before) {
    const NSRect now = globalBounds(w);
    if (!w->compositing || w->overlay || !w->window.visible || NSEqualRects(before, now)) return;
    if (NSEqualSizes(before.size, now.size)) {
        w->userMoved = true;
        return showWindowPixels(runtime(), w);
    }
    if (!NSEqualPoints(before.origin, now.origin)) {
        w->drawnHidden = false;
        eraseWindowPixels(w);
    } else {
        const CGFloat wider = now.size.width - before.size.width, taller = now.size.height - before.size.height;
        if (wider > 0) eraseWindowPixels(w, NSMakeRect(before.size.width, 0, wider, now.size.height));
        if (taller > 0) eraseWindowPixels(w, NSMakeRect(0, before.size.height, now.size.width, taller));
    }
    queueWindowDraw(w->handle);
}
}  // namespace
B32_THUNK(_MoveWindow) {
    GuestAddr handle = c.args.ptr();
    int h = int16_t(c.args.u32()), v = int16_t(c.args.u32());
    bool front = c.args.u32() & 0xFF;
    CWindow *w = windowOf(handle);
    if (!w) return;
    const NSRect before = globalBounds(w);
    // front brings the window forward as SelectWindow does, but a hidden window stays hidden, with no activate event
    // until ShowWindow: Real Ball moves its window, front, between InstallEventHandler and ShowWindow, and its
    // kEventWindowActivated handler reached objects it had not made yet.
    if (front) placeInOrder(w, true);
    runOnMainThread(^{
        NSRect content = [w->window contentRectForFrameRect:w->window.frame];
        NSPoint corner = guestToCocoa(h, v + content.size.height);
        content.origin = corner;
        programMoving = true;
        [w->window setFrame:[w->window frameRectForContentRect:content] display:YES];
        programMoving = false;
        if (front && w->window.visible) [w->window makeKeyAndOrderFront:nil];
    });
    b32::appkit::syncWindowPort(c.rt, handle);
    placeChanged(w, before);
}
// void SizeWindow(WindowRef, short width, short height, Boolean update): the content that size, its top left kept.
B32_THUNK(_SizeWindow) {
    GuestAddr handle = c.args.ptr();
    int width = int16_t(c.args.u32()), height = int16_t(c.args.u32());
    c.args.u32();
    CWindow *w = windowOf(handle);
    if (!w || width <= 0 || height <= 0) return;
    NSRect before = globalBounds(w);
    NSRect wanted = sendBoundsChanging(c, w, before, NSMakeRect(before.origin.x, before.origin.y, width, height));
    width = int(wanted.size.width), height = int(wanted.size.height);
    runOnMainThread(^{
        NSRect content = [w->window contentRectForFrameRect:w->window.frame];
        CGFloat top = NSMaxY(content);
        content.size = NSMakeSize(width, height);
        content.origin.y = top - height;
        programMoving = true;
        [w->window setFrame:[w->window frameRectForContentRect:content] display:YES];
        programMoving = false;
    });
    b32::appkit::syncWindowPort(c.rt, handle);
    sendBoundsChanged(c, w, before);
    if (windowOf(handle) == w) placeChanged(w, before);
}
// long GrowWindow(WindowRef, Point start, const Rect *sizeConstraints): answers 0, the window not resized, which the
// Window Manager answers when the pointer comes back where it started (Worms Reloaded calls it for a click its
// FindWindow never gets, inGrow).
B32_THUNK(_GrowWindow) { c.ret(0); }
namespace { uint32_t pressedButtons(); NSPoint globalMouse(); }
// void DragWindow(WindowRef, Point start, const Rect *bounds): the window follows the pointer while the button is
// held, kept with its top left inside the bounds; brought to the front first.
B32_THUNK(_DragWindow) {
    GuestAddr handle = c.args.ptr();
    int16_t v0, h0;
    b32::appkit::splitPoint(c.args.u32(), v0, h0);
    c.args.ptr();
    CWindow *w = windowOf(handle);
    if (!w) return;
    runOnMainThread(^{ [w->window makeKeyAndOrderFront:nil]; });
    NSRect start = globalBounds(w);
    NSPoint from = globalMouse();
    guestDragging = true;
    for (int guard = 0; guard < 100000 && (pressedButtons() & 1); guard++) {
        if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        else usleep(10000);
        if (!(pressedButtons() & 1)) break;
        NSPoint now = globalMouse();
        if (now.x == from.x && now.y == from.y) continue;
        int h = int(start.origin.x + now.x - from.x), v = int(std::max(22.0, start.origin.y + now.y - from.y));
        runOnMainThread(^{  // (h, v) is the content's top left: the title bar and a toolbar are above it
            NSRect frame = w->window.frame;
            NSRect content = [w->window contentRectForFrameRect:frame];
            NSPoint at = guestToCocoa(h, v + content.size.height);
            [w->window setFrameOrigin:NSMakePoint(at.x - (content.origin.x - frame.origin.x), at.y - (content.origin.y - frame.origin.y))];
        });
    }
    guestDragging = false;
    b32::appkit::syncWindowPort(c.rt, handle);
}
// void SendBehind(WindowRef, WindowRef behind): behind that window, or to the back (0).
B32_THUNK(_SendBehind) {
    CWindow *w = windowOf(c.args.ptr());
    CWindow *other = windowOf(c.args.ptr());
    if (!w) return;
    placeInOrder(w, false, other);
    runOnMainThread(^{
        if (!w->window.visible) return;  // a hidden window stays hidden (AppKit's ordering would show it)
        if (other) [w->window orderWindow:NSWindowBelow relativeTo:other->window.windowNumber];
        else [w->window orderBack:nil];
    });
}
// void SetItemMark(MenuRef, short item, CharParameter mark): the menus are AppKit's; the mark isn't shown.
B32_THUNK(_SetItemMark) {}
namespace {
void setWindowBoundsNow(Call &c, CWindow *w, NSRect rect);
// kEventWindowBoundsChanged (27) to the window's handlers after the program changed its bounds, as Carbon sent it from
// SetWindowBounds and SizeWindow (CarbonEvents.h): the attributes (size changed 1 << 2, origin changed 1 << 3) and the
// content's bounds before (as both the original and the previous ones) and after, in global coordinates. Qt 4 stores
// a top-level widget's new geometry only from this event; without it a window it sized before showing went back to
// Qt's default size when shown (QtMutatris). Not sent from a handler of the event itself.
//
// kEventWindowBoundsChanging (26) goes before the change with the proposed bounds, which a handler may alter in
// kEventParamCurrentBounds; Carbon sent it for every change from 10.1 on. Qt 4 takes its geometry from this one on
// 10.4 and later, and ignores 27 there.
bool sendingBounds = false;
NSRect sendBoundsEvent(Call &c, CWindow *w, uint32_t kind, NSRect before, NSRect after) {
    uint32_t attributes = (NSEqualSizes(before.size, after.size) ? 0u : 1u << 2) | (NSEqualPoints(before.origin, after.origin) ? 0u : 1u << 3);
    if (!attributes || sendingBounds) return after;
    auto rect = [](NSRect r, int16_t out[4]) {
        int16_t v[4] = {int16_t(r.origin.y), int16_t(r.origin.x), int16_t(NSMaxY(r)), int16_t(NSMaxX(r))};
        for (int i = 0; i < 4; i++) out[i] = GuestMemory::inGuestOrder(v[i]);
    };
    int16_t was[4], now[4];
    rect(before, was);
    rect(after, now);
    GuestAddr event = makeEvent(c.rt, kClassWindow, kind);
    setParam<uint32_t>(event, kDirectObject, w->handle);
    setParam<uint32_t>(event, fourCC("attr"), attributes);
    setParamBytes(event, fourCC("orct"), was, sizeof was);
    setParamBytes(event, fourCC("prct"), was, sizeof was);
    setParamBytes(event, fourCC("crct"), now, sizeof now);
    sendingBounds = true;
    int32_t result = dispatchTo(event, w->target);
    sendingBounds = false;
    NSRect chosen = after;
    auto &params = events[event]->params;
    auto it = params.find(fourCC("crct"));
    if (kind == 26 && result == 0 && it != params.end() && it->second.size() >= 8) {
        int16_t v[4];
        std::memcpy(v, it->second.data(), sizeof v);
        for (int16_t &x : v) x = GuestMemory::inGuestOrder(x);
        if (v[2] > v[0] && v[3] > v[1]) chosen = NSMakeRect(v[1], v[0], v[3] - v[1], v[2] - v[0]);
    }
    releaseEvent(c.rt, event);
    return chosen;
}
NSRect sendBoundsChanging(Call &c, CWindow *w, NSRect before, NSRect proposed) { return sendBoundsEvent(c, w, 26, before, proposed); }
void sendBoundsChanged(Call &c, CWindow *w, NSRect before) {
    w->knownBounds = globalBounds(w);
    sendBoundsEvent(c, w, 27, before, w->knownBounds);
}
// A size the program did not set: the person drags an edge or presses the green button, or AppKit makes a window smaller than its screen as it shows
// (Switch asks for 890 points on a screen of 900). The program is sent kEventWindowBoundsChanged, as the Window Manager's resize did, and places its
// controls again.
void noteWindowSized(NSWindow *ns) {
    if (programMoving || sendingBounds) return;
    for (auto &[handle, w] : windows) {
        if (w->window != ns) continue;
        if (!NSIsEmptyRect(w->fullScreenFrom) || w->window == coveringWindow) return;
        w->hostFrame = ns.frame;  // its new place on the desk, which stays where it is
        const NSRect before = w->knownBounds, now = globalBounds(w);
        w->knownBounds = now;
        if (NSIsEmptyRect(before) || NSEqualSizes(before.size, now.size)) return;
        if (getenv("B32_TRACE_WINDOWS")) log("window 0x%08x sized %g x %g -> %g x %g", handle, before.size.width, before.size.height, now.size.width, now.size.height);
        Runtime &rt = runtime();
        Cpu &cpu = Runtime::threadCpu();
        Call c{rt, cpu, rt.mem(), rt.heap(), Args(cpu), "kEventWindowBoundsChanged"};
        b32::appkit::syncWindowPort(rt, handle);
        sendBoundsChanged(c, w, before);
        if (windowOf(handle) == w) placeChanged(w, before);
        return;
    }
}
}
// OSStatus HIWindowSetBounds(WindowRef, WindowRegionCode, HICoordinateSpace, const HIRect *) and HIWindowGetBounds(..., HIRect
// *) (10.5): SetWindowBounds and GetWindowBounds with floats.
B32_THUNK(_HIWindowSetBounds) {
    CWindow *w = windowOf(c.args.ptr());
    const uint32_t region = c.args.u32() & 0xFFFF;
    c.args.u32();
    setWindowBoundsNow(c, w, withBar(readHIRect(c, c.args.ptr()), -structureBar(w, region)));
}
B32_THUNK(_HIWindowGetBounds) {
    CWindow *w = windowOf(c.args.ptr());
    const uint32_t region = c.args.u32() & 0xFFFF;
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (w && out) {
        NSRect r = region == 0 ? titleBarOf(w) : withBar(globalBounds(w), structureBar(w, region));
        c.mem.write<float>(out, float(r.origin.x)), c.mem.write<float>(out + 4, float(r.origin.y));
        c.mem.write<float>(out + 8, float(r.size.width)), c.mem.write<float>(out + 12, float(r.size.height));
    }
    c.ret(0);
}
// OSStatus ShowFloatingWindows(void), HideFloatingWindows(void): AppKit hides the panels of an application that is not
// in front itself, so nothing is done.
B32_THUNK(_ShowFloatingWindows) { c.ret(0); }
B32_THUNK(_HideFloatingWindows) { c.ret(0); }
B32_THUNK(_SetWindowBounds) {
    CWindow *w = windowOf(c.args.ptr());
    const uint32_t region = c.args.u32() & 0xFFFF;
    setWindowBoundsNow(c, w, withBar(readRect(c, c.args.ptr()), -structureBar(w, region)));
}
namespace {
void setWindowBoundsNow(Call &c, CWindow *w, NSRect rect) {
    if (getenv("B32_TRACE_WINDOWS"))
        log("SetWindowBounds(%s): %g,%g %g x %g", w ? "a window" : "no window", rect.origin.x, rect.origin.y, rect.size.width, rect.size.height);
    // A rectangle with no width or height leaves the window as it is. Neither the header nor the 10.5 reference says
    // what Carbon did with one; Gratuitous Space Battles' Direct3D layer passes one for every windowed device (D3D's
    // width and height 0, "the window's size") and its window kept its size on a real Mac. Applied, the window was
    // 0 x 0 and nothing showed.
    if (rect.size.width <= 0 || rect.size.height <= 0) return c.ret(0);
    if (w) {
        rect = sendBoundsChanging(c, w, globalBounds(w), rect);
        NSPoint corner = guestToCocoa(rect.origin.x, NSMaxY(rect));
        NSRect cocoa = NSMakeRect(corner.x, corner.y, rect.size.width, rect.size.height);
        // On the main thread, as the other window calls are: Jetbot sizes its window from its loading thread while
        // holding a mutex its main thread waits for, and AppKit, asked on the loading thread, waited for the main
        // thread too. A main thread waiting for a guest mutex does posted work meanwhile (pthread.cpp).
        NSWindow *ns = w->window;
        NSRect before = globalBounds(w);
        runOnMainThread(^{
            programMoving = true;
            [ns setFrame:[ns frameRectForContentRect:cocoa] display:YES];
            programMoving = false;
        });
        b32::appkit::syncWindowPort(c.rt, w->handle);  // the port follows
        sendBoundsChanged(c, w, before);
        // A compositing window's views are drawn again when its size changes, as HIToolbox invalidated its content.
        // Qt 4 marks only the views it changes, and the margins Kakuro Nichiyou's window gained when a puzzle opened
        // stayed black.
        placeChanged(w, before);
    }
    c.ret(0);
}
}  // namespace
// OSStatus TransitionWindow(WindowRef, WindowTransitionEffect, WindowTransitionAction, const Rect *) and
// TransitionWindowWithOptions(WindowRef, effect, action, const HIRect *, Boolean async, TransitionWindowOptions *):
// the action (MacWindows.h: show 1, hide 2, move 3, resize 4) done at once, with no animation; the bounds, for a move
// or a resize, are the content's in global coordinates.
namespace {
void transitionWindow(Call &c, CWindow *w, uint32_t action, bool haveBounds, NSRect bounds) {
    switch (action) {
    case 1: showWindowNow(c, w); break;
    case 2: hideWindowNow(c, w); break;
    case 3: case 4:
        if (haveBounds) return setWindowBoundsNow(c, w, bounds);
        break;
    default: log("TransitionWindow: action %u isn't done here", action);
    }
    c.ret(0);
}
}  // namespace
B32_THUNK(_TransitionWindow) {
    CWindow *w = windowOf(c.args.ptr());
    c.args.u32();
    uint32_t action = c.args.u32();
    GuestAddr rect = c.args.ptr();
    transitionWindow(c, w, action, rect != 0, rect ? readRect(c, rect) : NSZeroRect);
}
B32_THUNK(_TransitionWindowWithOptions) {
    CWindow *w = windowOf(c.args.ptr());
    c.args.u32();
    uint32_t action = c.args.u32();
    GuestAddr r = c.args.ptr();
    NSRect bounds = r ? NSMakeRect(c.mem.read<float>(r), c.mem.read<float>(r + 4), c.mem.read<float>(r + 8),
                                   c.mem.read<float>(r + 12))
                      : NSZeroRect;
    transitionWindow(c, w, action, r != 0, bounds);
}
B32_THUNK(_RepositionWindow) {
    const GuestAddr handle = c.args.ptr();
    CWindow *w = windowOf(handle);
    if (!w) return c.ret(0);
    runOnMainThread(^{
        programMoving = true;
        [w->window center];
        // In a window, the desk moves up or left when its corner would cut the content: QuickDraw draws nothing above or left of it (the first rows of VISE X's
        // archive window, whose toolbar came after the desk was placed).
        NSRect content = [w->window contentRectForFrameRect:w->window.frame];
        const CGFloat h = content.origin.x - deskOffset.x, v = screenTop() - NSMaxY(content) - deskOffset.y;
        const CGFloat dx = windowedMode() ? std::min(h, 0.0) : 0, dy = windowedMode() ? std::min(v, 0.0) : 0;
        if (dx || dy) {
            deskOffset = NSMakePoint(deskOffset.x + dx, deskOffset.y + dy);
            moveAllWindowsBy(dx, -dy, w->window);
        }
        programMoving = false;
    });
    b32::appkit::syncWindowPort(c.rt, handle);
    c.ret(0);
}
B32_THUNK(_GetWindowEventTarget) {
    CWindow *w = windowOf(c.args.ptr());
    c.ret(w ? w->target : 0);
}
// A classic control's (NewControl, classicui.mm) target is made when first asked for, its window's its parent: Heat
// Stroke (REALbasic) installs its handlers on it, and was given 0.
B32_THUNK(_GetControlEventTarget) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    if (!control) {
        if (auto it = definedControlTargets.find(handle); it != definedControlTargets.end()) return c.ret(it->second);
        if (b32::appkit::classicIsControl(handle)) {
            CWindow *w = windowOf(b32::appkit::classicControlOwner(c, handle));
            GuestAddr target = makeTarget(c, w ? w->target : appTarget(c));
            definedControlTargets[handle] = target;
            return c.ret(target);
        }
    }
    c.ret(control ? control->target : 0);
}
// OSStatus CreateCustomControl(WindowRef, const Rect *, const ControlDefSpec *, Collection initData, ControlRef *): a
// control of a class RegisterToolboxObjectClass made (ControlDefSpec: defType, 1 kControlDefObjectClass, then the class),
// a ControlRecord in the window's list (classicui.mm) whose definition's messages go to the class's handler as control
// events (CarbonEvents.h): drawCntl as kEventControlDraw (4) with the part and the port, testCntl as
// kEventControlHitTest (3) with the point, the part it leaves in kEventParamControlPart the answer; initCntl as
// kEventControlInitialize (1000) with the init collection; dispCntl as kEventControlDispose (1001). Each with the
// control as its direct object. The control has an event target of its own, the window's its parent.
namespace {
constexpr uint32_t kControlPartParam = fourCC("cprt"), kGrafPortParam = fourCC("graf"), kInitCollectionParam = fourCC("icol");
uint32_t definedControlMessage(Call &c, GuestAddr target, GuestAddr control, int message, uint32_t param, GuestAddr init) {
    uint32_t kind = message == 0 ? 4 : message == 1 ? 3 : message == 3 ? 1000 : message == 4 ? 1001 : 0;
    if (!kind) return 0;
    GuestAddr event = makeEvent(c.rt, kClassControl, kind);
    setParam<uint32_t>(event, kDirectObject, control);
    if (message == 0) {
        setParam<int16_t>(event, kControlPartParam, int16_t(param));
        setParam<uint32_t>(event, kGrafPortParam, b32::appkit::currentQuickDrawPort());
    } else if (message == 1) {
        int16_t v, h;
        b32::appkit::splitPoint(param, v, h);
        const int16_t point[2] = {GuestMemory::inGuestOrder(v), GuestMemory::inGuestOrder(h)};
        setParamBytes(event, kMouseLocationParam, point, 4);
        setParam<int16_t>(event, kControlPartParam, 0);
    } else if (message == 3) {
        setParam<uint32_t>(event, kInitCollectionParam, init);
    }
    dispatchTo(event, target);
    uint32_t answer = 0;
    if (message == 1) {
        auto &part = events[event]->params[kControlPartParam];
        if (part.size() >= 2) {
            int16_t value;
            std::memcpy(&value, part.data(), 2);
            answer = uint32_t(int32_t(GuestMemory::inGuestOrder(value)));
        }
    }
    releaseEvent(c.rt, event);
    return answer;
}
}  // namespace
B32_THUNK(_CreateCustomControl) {
    GuestAddr window = c.args.ptr(), rect = c.args.ptr(), spec = c.args.ptr(), init = c.args.ptr(), out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    uint32_t type = spec ? c.mem.read<uint32_t>(spec) : 0;
    auto found = spec && type == 1 ? toolboxClasses.find(c.mem.read<uint32_t>(spec + 4)) : toolboxClasses.end();
    CWindow *w = windowOf(window);
    if (found == toolboxClasses.end() || !rect) {
        log("CreateCustomControl: definition type %u, not a registered class", type);
        return c.ret(uint32_t(-50));  // paramErr
    }
    GuestAddr target = makeTarget(c, w ? w->target : appTarget(c));
    targets[target]->handlers.push_back(new Handler{found->second.handler, found->second.user, newHandle(c), found->second.types});
    int16_t top = c.mem.read<int16_t>(rect), left = c.mem.read<int16_t>(rect + 2), bottom = c.mem.read<int16_t>(rect + 4),
            right = c.mem.read<int16_t>(rect + 6);
    GuestAddr control = b32::appkit::classicNewDefinedControl(
        c, window, top, left, bottom, right, false, [target, init](Call &call, GuestAddr ctl, int message, uint32_t param) {
            // Known by its target from its first message (initCntl, before CreateCustomControl returns).
            definedControlTargets[ctl] = target;
            return definedControlMessage(call, target, ctl, message, param, message == 3 ? init : 0);
        });
    definedControlTargets[control] = target;
    b32::appkit::classicSetControlVisible(c, control, true);
    if (out) c.mem.write<uint32_t>(out, control);
    c.ret(0);
}
bool b32::appkit::carbonControlReference(GuestAddr handle, uint32_t &refcon) {
    CControl *control = controlOf(handle);
    if (control) refcon = control->refcon;
    return control != nullptr;
}
bool b32::appkit::moveCarbonControl(GuestAddr handle, int h, int v) {
    CControl *control = controlOf(handle);
    if (!control) return false;
    NSView *view = control->view, *label = control->label;
    bool tabs = control->kind == Kind::Tabs;
    runOnMainThread(^{
        // The control's rectangle's top left: a tabs control's box is 11 points under it, and its tabs are centred
        // across it. The view and its label or box go the same distance.
        NSPoint was = tabs && label ? NSMakePoint(label.frame.origin.x, label.frame.origin.y - 11) : view.frame.origin;
        CGFloat dx = h - was.x, dy = v - was.y;
        [view setFrameOrigin:NSMakePoint(view.frame.origin.x + dx, view.frame.origin.y + dy)];
        if (label) [label setFrameOrigin:NSMakePoint(label.frame.origin.x + dx, label.frame.origin.y + dy)];
    });
    return true;
}
bool b32::appkit::sizeCarbonControl(GuestAddr handle, int width, int height) {
    CControl *control = controlOf(handle);
    if (!control) return false;
    NSView *view = control->view;
    if (control->kind == Kind::Tabs && control->label) {  // its box has the size, and the tabs keep theirs across its top
        NSView *box = control->label;
        runOnMainThread(^{
            [box setFrameSize:NSMakeSize(width, std::max(height - 11, 0))];
            [view setFrameOrigin:NSMakePoint(NSMidX(box.frame) - view.frame.size.width / 2, box.frame.origin.y - 11)];
        });
        return true;
    }
    runOnMainThread(^{ [view setFrameSize:NSMakeSize(width, height)]; });
    return true;
}
bool b32::appkit::setCarbonControlReference(GuestAddr handle, uint32_t refcon) {
    CControl *control = controlOf(handle);
    if (control) control->refcon = refcon;
    return control != nullptr;
}
bool b32::appkit::overlayPixels(GuestAddr port, void *&pixels, size_t &width, size_t &height) {
    CWindow *w = windowOf(port);
    if (!w || !w->overlay || !sizeOverlay(w)) return false;
    pixels = w->overlayPixels.data(), width = w->overlayWidth, height = w->overlayHeight;
    return true;
}
bool b32::appkit::windowIsCompositing(GuestAddr window) {
    CWindow *w = windowOf(window);
    return w && w->compositing;
}
void b32::appkit::drawCarbonControls(Call &c, GuestAddr window) {
    CWindow *w = windowOf(window);
    if (!w || w->controls.empty() || !w->content) return;
    drawUserPanes(w);
    __block NSRect all;
    NSView *content = w->content;
    runOnMainThread(^{ all = content.bounds; });
    drawWindowRect(c, w, all);
    showWindowPixels(c.rt, w);
}
namespace { void applyValue(CControl *control); }
int b32::appkit::viewControlPart(Call &c, GuestAddr handle) {
    CControl *control = controlOf(handle);
    if (!control) return 0;
    NSView *view = control->view;
    __block int part = 0;
    runOnMainThread(^{
        if (!view.window || ([view respondsToSelector:@selector(isEnabled)] && ![(NSControl *)view isEnabled])) return;
        NSEvent *press = NSApp.currentEvent;
        switch (control->kind) {
        case Kind::Button: part = 10; break;    // kControlButtonPart
        case Kind::CheckBox: part = 11; break;  // kControlCheckBoxPart
        case Kind::EditText: [view.window makeFirstResponder:view], part = 5; break;
        case Kind::Popup: [(NSPopUpButton *)view performClick:nil], part = -1; break;
        case Kind::Slider: case Kind::Arrows: case Kind::Tabs: case Kind::ScrollBar:
            if (press.type == NSEventTypeLeftMouseDown) [view mouseDown:press];  // returns as the button comes up
            part = -1;
            break;
        default: break;
        }
    });
    return part;
}
bool b32::appkit::viewControlContains(GuestAddr handle, int v, int h) {
    CControl *control = controlOf(handle);
    if (!control || !control->window) return false;
    __block bool inside = false;
    runOnMainThread(^{
        NSView *view = control->view;
        inside = view.superview && NSPointInRect([control->window->content convertPoint:NSMakePoint(h, v) toView:view.superview], view.frame);
    });
    return inside;
}
void b32::appkit::viewControlPressed(GuestAddr handle, bool pressed) {
    CControl *control = controlOf(handle);
    if (control && [control->view isKindOfClass:NSButton.class]) runOnMainThread(^{ [(NSButton *)control->view highlight:pressed]; });
}
void b32::appkit::viewControlReleased(GuestAddr handle) {
    CControl *control = controlOf(handle);
    if (!control || control->kind != Kind::CheckBox || !control->autoToggles) return;
    control->value = [control->view isKindOfClass:NSButton.class] && ((NSButton *)control->view).state == NSControlStateValueOn ? 0 : 1;
    applyValue(control);
}
void b32::appkit::classicControlHit(Call &c, GuestAddr control, int part) {
    auto it = definedControlTargets.find(control);
    CControl *view = controlOf(control);
    GuestAddr target = view ? view->target : it == definedControlTargets.end() ? 0 : it->second;
    int32_t result = kEventNotHandled;
    if (target) {
        GuestAddr event = makeEvent(c.rt, kClassControl, 1);  // kEventControlHit
        setParam<uint32_t>(event, kDirectObject, control);
        setParam<int16_t>(event, kControlPartParam, int16_t(part));
        setParam<uint32_t>(event, kModifiersParam, 0);
        result = dispatchTo(event, target);
        releaseEvent(c.rt, event);
    }
    uint32_t command = view ? view->command : b32::appkit::classicControlCommand(control);
    if (result != kEventNotHandled || !command) return;
    if (!target) {
        CWindow *w = windowOf(b32::appkit::classicControlOwner(c, control));
        target = w ? w->target : appTarget(c);
    }
    // HICommandExtended: attributes (kHICommandFromControl, 1 << 1), commandID, then the control.
    GuestAddr event = makeEvent(c.rt, kClassCommand, kCommandProcess);
    uint8_t hc[16] = {};
    const uint32_t attributes = GuestMemory::inGuestOrder(uint32_t(2)), commandGuest = GuestMemory::inGuestOrder(command),
                   controlGuest = GuestMemory::inGuestOrder(control);
    std::memcpy(hc, &attributes, 4);
    std::memcpy(hc + 4, &commandGuest, 4);
    std::memcpy(hc + 8, &controlGuest, 4);
    setParamBytes(event, kDirectObject, hc, sizeof hc);
    dispatchTo(event, target);
    releaseEvent(c.rt, event);
}
B32_THUNK(_GetMenuEventTarget) {
    const GuestAddr menu = c.args.ptr();
    if (!menus.count(menu)) return c.ret(appTarget(c));
    GuestAddr &target = menuTargets[menu];
    if (!target) target = makeTarget(c, appTarget(c));
    c.ret(target);
}
B32_THUNK(_GetApplicationEventTarget) { c.ret(appTarget(c)); }
// EventTargetRef GetEventMonitorTarget(void): a target of its own, which no event reaches: events while another
// application is in front aren't watched here (Qt 4 installs a handler on it: QtMutatris).
B32_THUNK(_GetEventMonitorTarget) {
    static GuestAddr monitor = 0;
    if (!monitor) monitor = makeTarget(c, 0);
    c.ret(monitor);
}
B32_THUNK(_GetUserFocusEventTarget) { c.ret(appTarget(c)); }
B32_THUNK(_GetEventDispatcherTarget) {
    if (!dispatcherTarget) dispatcherTarget = makeTarget(c, appTarget(c));
    c.ret(dispatcherTarget);
}
B32_THUNK(_ActiveNonFloatingWindow) {
    for (auto &[handle, window] : windows)
        if (window->window.isKeyWindow) {
            c.ret(handle);
            return;
        }
    c.ret(0);
}
// Window groups only order windows, which AppKit's levels cover for one game window.
B32_THUNK(_CreateWindowGroup) {
    c.args.u32();
    c.mem.write<uint32_t>(c.args.ptr(), newHandle(c));
    c.ret(0);
}
// OSStatus SetWindowGroupName(WindowGroupRef, CFStringRef): a name for debugging (MacWindows.h); accepted (Second Life's
// plug-in host).
B32_THUNK(_SetWindowGroupName) { c.ret(0); }
// OSStatus SetWindowGroup(WindowRef, WindowGroupRef): a window put in the group of the alert, modal or floating classes
// (1 to 5) is above the document windows, whatever its own class; in another class's group it is among them. The program's
// own groups change nothing. fishdog.net's games put each picture, an overlay window, in the modal windows' group, above
// the backdrop.
namespace {
std::map<uint32_t, GuestAddr> &classGroups() {
    static std::map<uint32_t, GuestAddr> groups;  // by window class
    return groups;
}
}  // namespace
B32_THUNK(_SetWindowGroup) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr group = c.args.ptr();
    for (auto &[windowClass, token] : classGroups()) {
        if (!w || token != group) continue;
        NSWindow *ns = w->window;
        NSInteger level = windowClass >= 1 && windowClass <= 5 ? NSFloatingWindowLevel : NSNormalWindowLevel;
        runOnMainThread(^{ ns.level = level; });
    }
    c.ret(0);
}
// OSStatus SetWindowGroupParent(WindowGroupRef, WindowGroupRef): window groups aren't kept here (SetWindowGroup).
B32_THUNK(_SetWindowGroupParent) { c.ret(0); }
// OSStatus CopyWindowGroupName(WindowGroupRef, CFStringRef *): groups have no names here (an empty string).
B32_THUNK(_CopyWindowGroupName) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, bridge(c).toGuest(@""));
    c.ret(0);
}
// ItemCount CountWindowGroupContents(WindowGroupRef, WindowGroupContentOptions), OSStatus GetWindowGroupContents(
// WindowGroupRef, options, ItemCount allowed, ItemCount *count, void **items): no group holds windows here.
B32_THUNK(_CountWindowGroupContents) {
    c.args.ptr();
    c.args.u32();
    c.ret(0);
}
B32_THUNK(_GetWindowGroupContents) {
    c.args.ptr();
    c.args.u32();
    c.args.u32();
    GuestAddr count = c.args.ptr();
    if (count) c.mem.write<uint32_t>(count, 0);
    c.ret(0);
}
// WindowGroupRef GetWindowGroup(WindowRef): the token GetWindowGroupOfClass gives; groups are not kept.
B32_THUNK(_GetWindowGroup) {
    c.args.ptr();
    static GuestAddr token = 0;
    if (!token) token = c.heap.calloc(1, 16);
    c.ret(token);
}
// Window properties (GetWindowProperty, SetWindowProperty, RemoveWindowProperty): bytes kept by window, creator
// and tag.
namespace {
std::map<std::tuple<GuestAddr, uint32_t, uint32_t>, std::vector<uint8_t>> windowProperties;
constexpr int32_t kErrWindowPropertyNotFound = -5604;
}  // namespace
// OSStatus GetWindowProperty(WindowRef, PropertyCreator, PropertyTag, ByteCount size, ByteCount *actual, void *buffer)
B32_THUNK(_GetWindowProperty) {
    GuestAddr window = c.args.ptr();
    uint32_t creator = c.args.u32(), tag = c.args.u32(), size = c.args.u32();
    GuestAddr actual = c.args.ptr(), buffer = c.args.ptr();
    auto it = windowProperties.find({window, creator, tag});
    if (it == windowProperties.end()) return c.ret(uint32_t(kErrWindowPropertyNotFound));
    uint32_t n = std::min<uint32_t>(size, uint32_t(it->second.size()));
    for (uint32_t i = 0; buffer && i < n; i++) c.mem.write<uint8_t>(buffer + i, it->second[i]);
    if (actual) c.mem.write<uint32_t>(actual, uint32_t(it->second.size()));
    c.ret(0);
}
// OSStatus GetWindowPropertySize(WindowRef, PropertyCreator, PropertyTag, ByteCount *)
B32_THUNK(_GetWindowPropertySize) {
    GuestAddr window = c.args.ptr();
    uint32_t creator = c.args.u32(), tag = c.args.u32();
    GuestAddr out = c.args.ptr();
    auto it = windowProperties.find({window, creator, tag});
    if (it == windowProperties.end()) return c.ret(uint32_t(kErrWindowPropertyNotFound));
    if (out) c.mem.write<uint32_t>(out, uint32_t(it->second.size()));
    c.ret(0);
}
// OSStatus SetWindowProperty(WindowRef, PropertyCreator, PropertyTag, ByteCount, const void *)
B32_THUNK(_SetWindowProperty) {
    GuestAddr window = c.args.ptr();
    uint32_t creator = c.args.u32(), tag = c.args.u32(), size = c.args.u32();
    GuestAddr buffer = c.args.ptr();
    std::vector<uint8_t> bytes(size);
    for (uint32_t i = 0; buffer && i < size; i++) bytes[i] = c.mem.read<uint8_t>(buffer + i);
    windowProperties[{window, creator, tag}] = std::move(bytes);
    c.ret(0);
}
// OSStatus RemoveWindowProperty(WindowRef, PropertyCreator, PropertyTag)
B32_THUNK(_RemoveWindowProperty) {
    GuestAddr window = c.args.ptr();
    uint32_t creator = c.args.u32(), tag = c.args.u32();
    c.ret(windowProperties.erase({window, creator, tag}) ? 0 : uint32_t(kErrWindowPropertyNotFound));
}
// Control properties, as the window properties: Get, GetSize, Set and Remove(ControlRef, creator, tag, ...), kept by
// control, creator and tag; controlPropertyNotFoundErr (-30715) when not there.
std::map<std::tuple<GuestAddr, uint32_t, uint32_t>, std::vector<uint8_t>> controlProperties;
B32_THUNK(_SetControlProperty) {
    GuestAddr control = c.args.ptr();
    uint32_t creator = c.args.u32(), tag = c.args.u32(), size = c.args.u32();
    GuestAddr buffer = c.args.ptr();
    std::vector<uint8_t> bytes(size);
    for (uint32_t i = 0; buffer && i < size; i++) bytes[i] = c.mem.read<uint8_t>(buffer + i);
    controlProperties[{control, creator, tag}] = std::move(bytes);
    c.ret(0);
}
B32_THUNK(_GetControlProperty) {
    GuestAddr control = c.args.ptr();
    uint32_t creator = c.args.u32(), tag = c.args.u32(), size = c.args.u32();
    GuestAddr actual = c.args.ptr(), buffer = c.args.ptr();
    auto it = controlProperties.find({control, creator, tag});
    if (it == controlProperties.end()) return c.ret(uint32_t(int32_t(-30715)));
    uint32_t n = std::min<uint32_t>(size, uint32_t(it->second.size()));
    for (uint32_t i = 0; buffer && i < n; i++) c.mem.write<uint8_t>(buffer + i, it->second[i]);
    if (actual) c.mem.write<uint32_t>(actual, uint32_t(it->second.size()));
    c.ret(0);
}
B32_THUNK(_GetControlPropertySize) {
    GuestAddr control = c.args.ptr();
    uint32_t creator = c.args.u32(), tag = c.args.u32();
    GuestAddr out = c.args.ptr();
    auto it = controlProperties.find({control, creator, tag});
    if (it == controlProperties.end()) return c.ret(uint32_t(int32_t(-30715)));
    if (out) c.mem.write<uint32_t>(out, uint32_t(it->second.size()));
    c.ret(0);
}
B32_THUNK(_RemoveControlProperty) {
    GuestAddr control = c.args.ptr();
    uint32_t creator = c.args.u32(), tag = c.args.u32();
    c.ret(controlProperties.erase({control, creator, tag}) ? 0 : uint32_t(int32_t(-30715)));
}
// void *GetNativeWindowFromWindowRef(WindowRef) and CGSSetWindowAlpha(CGSConnectionID, CGSWindowID, float), private
// calls in no SDK header: Qt 4's setWindowOpacity_sys passes the first's answer to the second as the window server's
// window number, so the window's number is given and the alpha set on the window of that number.
B32_THUNK(_GetNativeWindowFromWindowRef) {
    CWindow *w = windowOf(c.args.ptr());
    __block NSInteger number = 0;
    if (w) {
        NSWindow *ns = w->window;
        runOnMainThread(^{ number = ns.windowNumber; });
    }
    c.ret(uint32_t(number));
}
// CGError CGSSetWindowShadowAndRimParameters(CGSConnectionID, CGSWindowID, float deviation, float density, int dx, int dy,
// unsigned flags): the shape of a window's shadow. Every window has the shadow macOS gives it (Disco).
B32_THUNK(_CGSSetWindowShadowAndRimParameters) { c.ret(0); }
B32_THUNK(_CGSSetWindowAlpha) {
    c.args.u32();
    NSInteger number = NSInteger(c.args.u32());
    float alpha = c.args.f32();
    runOnMainThread(^{ [NSApp windowWithWindowNumber:number].alphaValue = alpha; });
    c.ret(0);
}
// OSStatus HIWindowChangeAvailability(WindowRef, set, clear): which Spaces and Exposé show the window (MacWindows.h)
// is the window server's here; ReshapeCustomWindow(WindowRef): a custom window definition's shape, which no window
// here has; SetWindowToolbar(WindowRef, HIToolbarRef) and ShowHideWindowToolbar(WindowRef, Boolean, Boolean): no
// toolbars here; SetWindowProxyIcon(WindowRef, IconRef): no proxy icon in the title bar. Each succeeds and changes
// nothing (Qt 4 calls them for every top-level window).
B32_THUNK(_HIWindowChangeAvailability) { c.ret(windowOf(c.args.ptr()) ? 0 : uint32_t(int32_t(-5600))); }
B32_THUNK(_ReshapeCustomWindow) { c.ret(windowOf(c.args.ptr()) ? 0 : uint32_t(int32_t(-5600))); }
B32_THUNK(_SetWindowProxyIcon) { c.ret(windowOf(c.args.ptr()) ? 0 : uint32_t(int32_t(-5600))); }
// MenuRef GetApplicationDockTileMenu(void): NULL, no menu of the program's in the Dock (SetApplicationDockTileMenu
// keeps none either).
B32_THUNK(_GetApplicationDockTileMenu) { c.ret(0); }
// OSStatus SetWindowAlpha(WindowRef, CGFloat), GetWindowAlpha(WindowRef, CGFloat *): the NSWindow's alphaValue.
B32_THUNK(_SetWindowAlpha) {
    CWindow *w = windowOf(c.args.ptr());
    float alpha = c.args.f32();
    if (!w) return c.ret(uint32_t(int32_t(-5600)));  // errInvalidWindowRef
    NSWindow *ns = w->window;
    runOnMainThread(^{ ns.alphaValue = alpha; });
    c.ret(0);
}
B32_THUNK(_GetWindowAlpha) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!w) return c.ret(uint32_t(int32_t(-5600)));
    __block float alpha = 1;
    NSWindow *ns = w->window;
    runOnMainThread(^{ alpha = float(ns.alphaValue); });
    if (out) c.mem.write<float>(out, alpha);
    c.ret(0);
}
// OSStatus HIWindowChangeFeatures(WindowRef, UInt64 set, UInt64 clear): a window's features aren't kept here.
B32_THUNK(_HIWindowChangeFeatures) {
    c.args.ptr();
    c.args.u64();
    c.args.u64();
    c.ret(0);
}
// OSStatus SetUserFocusWindow(WindowRef): the window made key; kUserFocusAuto (-1) and null leave it.
B32_THUNK(_SetUserFocusWindow) {
    GuestAddr handle = c.args.ptr();
    CWindow *w = handle && handle != 0xFFFFFFFF ? windowOf(handle) : nullptr;
    if (w) {
        NSWindow *ns = w->window;
        runOnMainThread(^{ if (ns.visible) [ns makeKeyWindow]; });
    }
    c.ret(0);
}
// WindowGroupRef GetWindowGroupOfClass(WindowClass): a token for the class; the windows in a group are not kept.
B32_THUNK(_GetWindowGroupOfClass) {
    uint32_t windowClass = c.args.u32();
    GuestAddr &token = classGroups()[windowClass];
    if (!token) token = c.heap.calloc(1, 16);
    c.ret(token);
}
// OSStatus ProcessHICommand(const HICommand *): no standard handler takes it (eventNotHandledErr).
B32_THUNK(_ProcessHICommand) { c.ret(uint32_t(int32_t(-9874))); }
B32_THUNK(_SetEventMask) {}  // which classic events are posted: all are
// OSErr AEInstallEventHandler(AEEventClass, AEEventID, AEEventHandlerUPP, refcon, Boolean isSystem): the handler kept
// for AEProcessAppleEvent. The one Apple event a guest gets is the launch's Open Application ('aevt' 'oapp'), which
// a classic program takes from WaitNextEvent as a high-level event and hands to AEProcessAppleEvent; Cythera
// opens its first window from its 'oapp' handler and waits on its splash without it (the Cythera workspace's
// systemless notes, upstream-report-oapp-handler.md). Removing one forgets it.
std::map<std::pair<uint32_t, uint32_t>, std::pair<GuestAddr, uint32_t>> appleEventHandlers;  // (class, id): handler, refcon
bool launchEventDelivered = false;
namespace {
// An Apple event's handler called, as handler(const AppleEvent *, AppleEvent *reply, refcon).
uint32_t callAppleEventHandler(Cpu &cpu, uint32_t cls, uint32_t id, GuestAddr event, GuestAddr reply, GuestAddr handler,
                               uint32_t refcon) {
    log("Apple event '%c%c%c%c' '%c%c%c%c' to its handler", char(cls >> 24), char(cls >> 16), char(cls >> 8), char(cls),
        char(id >> 24), char(id >> 16), char(id >> 8), char(id));
    GuestAddr outer = b32::appkit::setCurrentAppleEvent(event);
    uint32_t status = uint32_t(cpu.call(handler, {event, reply, refcon}));
    b32::appkit::setCurrentAppleEvent(outer);
    return status;
}
// The same for an event made here, with a reply for the handler to fill in (appleevents.mm).
uint32_t callAppleEventHandler(Runtime &rt, Cpu &cpu, uint32_t cls, uint32_t id, GuestAddr handler, uint32_t refcon) {
    GuestAddr event = b32::appkit::newAppleEvent(rt, cls, id), reply = b32::appkit::newAppleEvent(rt, 'aevt', 'ansr');
    uint32_t status = callAppleEventHandler(cpu, cls, id, event, reply, handler, refcon);
    b32::appkit::freeAppleEvent(rt, event);
    b32::appkit::freeAppleEvent(rt, reply);
    return status;
}
}  // namespace
// An event given to the program's handler for it: that of its class and ID, of its class, or of every event.
// errAEEventNotHandled (-1708) without one.
int32_t b32::appkit::dispatchAppleEvent(Call &c, uint32_t cls, uint32_t id, GuestAddr event, GuestAddr reply) {
    auto it = appleEventHandlers.find({cls, id});
    if (it == appleEventHandlers.end()) it = appleEventHandlers.find({cls, '****'});
    if (it == appleEventHandlers.end()) it = appleEventHandlers.find({'****', '****'});
    if (it == appleEventHandlers.end()) return -1708;
    return int32_t(callAppleEventHandler(c.cpu, cls, id, event, reply, it->second.first, it->second.second));
}
// What the standard application handler does with a Quit command no handler took: it sends the program a Quit
// Application Apple event, whose handler is the program's when it installed one, else the default, which ends
// RunApplicationEventLoop.
namespace {
void standardQuit(Runtime &rt) {
    auto it = appleEventHandlers.find({'aevt', 'quit'});
    if (it != appleEventHandlers.end()) {
        log("Quit: the program's Quit Application handler");
        callAppleEventHandler(rt, Runtime::threadCpu(), 'aevt', 'quit', it->second.first, it->second.second);
        return;
    }
    log("Quit: the event loop ended, as the standard handler ends it");
    [NSApp stop:nil];
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
                                       timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0]
             atStart:NO];
}
}  // namespace
// OSErr AEInteractWithUser(long timeout, NMRecPtr, AEIdleUPP): the program is in front here, so it may interact at
// once (noErr); nothing is posted and the idle routine isn't called.
B32_THUNK(_AEInteractWithUser) { c.ret(0); }
// OSErr AEGetInteractionAllowed(AEInteractAllowed *) and AESetInteractionAllowed(AEInteractAllowed): a level (an
// SInt8: self 0, local 1, all 2) kept and given back; nothing else reads it.
namespace {
std::atomic<int8_t> interactionAllowed{1};
}  // namespace
B32_THUNK(_AEGetInteractionAllowed) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint8_t>(out, uint8_t(interactionAllowed.load()));
    c.ret(0);
}
B32_THUNK(_AESetInteractionAllowed) {
    interactionAllowed = int8_t(c.args.u32());
    c.ret(0);
}
B32_THUNK(_AEInstallEventHandler) {
    uint32_t cls = c.args.u32(), id = c.args.u32();
    GuestAddr handler = c.args.ptr();
    uint32_t refcon = c.args.u32();
    if (handler) appleEventHandlers[{cls, id}] = {handler, refcon};
    c.ret(0);
}
B32_THUNK(_AERemoveEventHandler) {
    uint32_t cls = c.args.u32(), id = c.args.u32();
    appleEventHandlers.erase({cls, id});
    c.ret(0);
}
// OSErr AEGetEventHandler(AEEventClass, AEEventID, AEEventHandlerUPP *, long *refcon, Boolean isSysHandler): the
// handler AEInstallEventHandler kept, else errAEHandlerNotFound (-1717, MacErrors.h); there is no system table.
B32_THUNK(_AEGetEventHandler) {
    uint32_t cls = c.args.u32(), id = c.args.u32();
    GuestAddr handlerOut = c.args.ptr(), refconOut = c.args.ptr();
    bool system = c.args.u32() & 0xff;
    auto it = appleEventHandlers.find({cls, id});
    if (system || it == appleEventHandlers.end()) return c.ret(uint32_t(-1717));
    if (handlerOut) c.mem.write<uint32_t>(handlerOut, it->second.first);
    if (refconOut) c.mem.write<uint32_t>(refconOut, it->second.second);
    c.ret(0);
}
// The launch's high-level event, once, for WaitNextEvent and GetNextEvent to hand out before anything else when the
// program has a handler for it: what 23 (kHighLevelEvent), message the class 'aevt', where the ID 'oapp'.
bool launchEventDue() {
    if (launchEventDelivered) return false;
    for (auto &[key, value] : appleEventHandlers)
        if ((key.first == 'aevt' || key.first == '****') && (key.second == 'oapp' || key.second == '****')) return true;
    return false;
}
bool takeLaunchEvent(Call &c, GuestAddr record) {
    if (!record || !launchEventDue()) return false;
    launchEventDelivered = true;
    c.mem.write<int16_t>(record, 23);
    c.mem.write<uint32_t>(record + 2, 'aevt');
    c.mem.write<uint32_t>(record + 6, uint32_t(NSProcessInfo.processInfo.systemUptime * 60));
    c.mem.write<uint32_t>(record + 10, 'oapp');
    c.mem.write<uint16_t>(record + 14, 0);
    return true;
}
B32_THUNK(_YieldToAnyThread) { std::this_thread::yield(); c.ret(0); }
// OSErr StandardAlert(AlertType, ConstStr255Param error, ConstStr255Param explanation, const AlertStdAlertParamRec *,
// DialogItemIndex *hit): shown as an NSAlert on the main thread (B32_AUTO_OK answers it), item 1 answered.
namespace {
NSString *withParamText(NSString *text);  // below, with the dialog items
}  // namespace
B32_THUNK(_StandardAlert) {
    c.args.u32();
    GuestAddr errorText = c.args.ptr(), explanationText = c.args.ptr();
    GuestAddr params = c.args.ptr();
    GuestAddr hit = c.args.ptr();
    auto pstring = [&](GuestAddr p) -> NSString * {
        if (!p) return @"";
        return [[[NSString alloc] initWithBytes:c.mem.ptr<char>(p + 1) length:c.mem.read<uint8_t>(p)
                                       encoding:NSMacOSRomanStringEncoding] autorelease] ?: @"";
    };
    NSString *title = withParamText(pstring(errorText)), *text = withParamText(pstring(explanationText));
    log("StandardAlert: %s / %s", title.UTF8String, text.UTF8String);
    // The buttons from the AlertStdAlertParamRec (mac68k alignment: defaultText at 6, cancelText 10, otherText 14,
    // defaultButton 18, cancelButton 20), OK, Cancel and Other from the right, items 1, 2 and 3; a text of -1 is the
    // standard one (Dialogs.h). No record is OK alone. Leaving Home asks whether to go on without sound, Cancel quits.
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    std::vector<int16_t> items;
    int16_t defaultItem = 1, cancelItem = 0;
    if (!params) {
        [names addObject:@"OK"], items.push_back(1);
    } else {
        static NSString *const standard[3] = {@"OK", @"Cancel", @"Don't Save"};
        for (int16_t i = 0; i < 3; i++) {
            GuestAddr name = c.mem.read<uint32_t>(params + 6 + uint32_t(i) * 4);
            if (!name) continue;
            [names addObject:name == 0xffffffffu ? standard[i] : pstring(name)];
            items.push_back(int16_t(i + 1));
        }
        defaultItem = c.mem.read<int16_t>(params + 18), cancelItem = c.mem.read<int16_t>(params + 20);
        if (items.empty()) [names addObject:@"OK"], items.push_back(1);
    }
    __block NSInteger chosen = 0;
    runOnMainThread(^{
        NSAlert *alert = [[[NSAlert alloc] init] autorelease];
        alert.messageText = title;
        alert.informativeText = text;
        for (NSUInteger i = 0; i < names.count; i++) {
            NSButton *button = [alert addButtonWithTitle:names[i]];
            button.keyEquivalent = items[i] == defaultItem ? @"\r" : items[i] == cancelItem ? @"\e" : @"";
        }
        chosen = [alert runModal] - NSAlertFirstButtonReturn;
    });
    if (hit) c.mem.write<int16_t>(hit, chosen >= 0 && size_t(chosen) < items.size() ? items[size_t(chosen)] : items[0]);
    c.ret(0);
}
// Printing: a session, page format and settings can be made (tokens), with no printer behind them.
namespace {
GuestAddr printToken(Call &c) { return c.heap.calloc(1, 16); }
}  // namespace
B32_THUNK(_PMCreateSession) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, printToken(c));
    c.ret(0);
}
B32_THUNK(_PMCreatePageFormat) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, printToken(c));
    c.ret(0);
}
B32_THUNK(_PMCreatePrintSettings) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, printToken(c));
    c.ret(0);
}
B32_THUNK(_PMSessionDefaultPageFormat) { c.ret(0); }
B32_THUNK(_PMSessionDefaultPrintSettings) { c.ret(0); }
// Printing is not served: the print and page setup dialogs answer as if cancelled, so a program goes no further (DiskCatalogMaker).
// A document begun all the same is kPMCancel (128).
namespace {
void printDialogCancelled(Call &c, const char *name) {
    c.args.ptr(), c.args.ptr();
    if (GuestAddr accepted = c.args.ptr()) c.mem.write<uint8_t>(accepted, 0);
    log("%s: printing is not available here; answered as cancelled", name);
    c.ret(0);
}
}  // namespace
B32_THUNK(_PMSessionPrintDialog) { printDialogCancelled(c, "PMSessionPrintDialog"); }
B32_THUNK(_PMSessionPageSetupDialog) { printDialogCancelled(c, "PMSessionPageSetupDialog"); }
B32_THUNK(_PMSessionBeginDocument) { c.ret(128); }
B32_THUNK(_PMSessionBeginPage) { c.ret(128); }
B32_THUNK(_PMSessionEndPage) { c.ret(0); }
B32_THUNK(_PMSessionEndDocument) { c.ret(0); }
B32_THUNK(_PMSessionError) { c.ret(0); }
B32_THUNK(_PMSessionGetGraphicsContext) {
    c.args.ptr(), c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(128);
}
B32_THUNK(_PMSessionGetCGGraphicsContext) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(128);
}
B32_THUNK(_PMSessionBeginCGDocument) { c.ret(128); }
B32_THUNK(_PMCopyPageFormat) { c.ret(0); }
B32_THUNK(_PMSessionBeginDocumentNoDialog) { c.ret(128); }
B32_THUNK(_PMSessionBeginPageNoDialog) { c.ret(128); }
B32_THUNK(_PMSessionEndPageNoDialog) { c.ret(0); }
B32_THUNK(_PMSessionEndDocumentNoDialog) { c.ret(0); }
B32_THUNK(_PMSessionSetDestination) { c.ret(0); }
B32_THUNK(_PMSessionSetDocumentFormatGeneration) { c.ret(0); }
B32_THUNK(_PMSetJobNameCFString) { c.ret(0); }
B32_THUNK(_PMSetPageRange) { c.ret(0); }
B32_THUNK(_PMSetCopies) { c.ret(0); }
B32_THUNK(_PMSetFirstPage) { c.ret(0); }
B32_THUNK(_PMSetLastPage) { c.ret(0); }
B32_THUNK(_PMSetScale) { c.ret(0); }
B32_THUNK(_PMRelease) { c.ret(0); }
B32_THUNK(_PMRetain) {
    c.args.ptr();
    c.ret(0);
}
// The page format and settings' values are fixed: US Letter (612 by 792 points) upright at 100%, a margin of a
// quarter inch, one copy collated on one side, every page.
namespace {
void writeDouble(Call &c, GuestAddr at, double value) {
    uint64_t bits;
    std::memcpy(&bits, &value, 8);
    c.mem.write<uint64_t>(at, bits);
}
void printValue32(Call &c, uint32_t value) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    c.mem.write<uint32_t>(out, value);
    c.ret(0);
}
void printDouble(Call &c, double value) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    writeDouble(c, out, value);
    c.ret(0);
}
void printRect(Call &c, double top, double left, double bottom, double right) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    writeDouble(c, out, top);
    writeDouble(c, out + 8, left);
    writeDouble(c, out + 16, bottom);
    writeDouble(c, out + 24, right);
    c.ret(0);
}
}  // namespace
// PMOrientation is a UInt16: kPMPortrait 1.
B32_THUNK(_PMGetOrientation) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    c.mem.write<uint16_t>(out, 1);
    c.ret(0);
}
B32_THUNK(_PMGetScale) { printDouble(c, 100.0); }
B32_THUNK(_PMPaperGetWidth) { printDouble(c, 612.0); }
B32_THUNK(_PMPaperGetHeight) { printDouble(c, 792.0); }
B32_THUNK(_PMGetCopies) { printValue32(c, 1); }
B32_THUNK(_PMGetDuplex) { printValue32(c, 1); }  // kPMDuplexNone
B32_THUNK(_PMGetFirstPage) { printValue32(c, 1); }
B32_THUNK(_PMGetLastPage) { printValue32(c, 0xFFFFFFFF); }  // kPMPrintAllPages
B32_THUNK(_PMGetCollate) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    c.mem.write<uint8_t>(out, 1);
    c.ret(0);
}
// OSStatus PMGetPageRange(PMPrintSettings, UInt32 *minPage, UInt32 *maxPage).
B32_THUNK(_PMGetPageRange) {
    c.args.ptr();
    GuestAddr low = c.args.ptr(), high = c.args.ptr();
    if (low) c.mem.write<uint32_t>(low, 1);
    if (high) c.mem.write<uint32_t>(high, 0xFFFFFFFF);
    c.ret(0);
}
// PMRect is four doubles, top, left, bottom, right. The paper rect is given relative to the page rect's origin.
B32_THUNK(_PMGetAdjustedPaperRect) { printRect(c, -18, -18, 774, 594); }
B32_THUNK(_PMGetAdjustedPageRect) { printRect(c, 0, 0, 756, 576); }
// OSStatus PMPrinterGetDescriptionURL(PMPrinter, CFStringRef, CFURLRef *): there is no printer, so no PPD
// (kPMNoSuchEntry, -30874).
B32_THUNK(_PMPrinterGetDescriptionURL) {
    c.args.ptr();
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(int32_t(-30874)));
}
// ColorSync's profile objects are gone from macOS; a profile here is a host colour space made from the profile's
// ICC data, its CMProfileRef the colour space's handle, and CGColorSpaceCreateWithPlatformColorSpace gives the
// colour space back. wxWidgets 2.8 (Gridlock) opens the generic RGB profile so and draws into bitmaps with
// nothing when it fails. CMGetDefaultProfileBySpace finds none (cmProfileNotFound, -176), as before.
B32_THUNK(_CMGetDefaultProfileBySpace) {
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(int32_t(-176)));
}
namespace {
void giveProfile(Call &c, GuestAddr out, CGColorSpaceRef space) {
    if (out) c.mem.write<uint32_t>(out, space ? hostHandle(space) : 0);
    c.ret(space ? 0 : uint32_t(int32_t(-176)));
}
}  // namespace
// CMError CMOpenProfile(CMProfileRef *, const CMProfileLocation *): a CMProfileLocation (CMApplication.h, pack(2)) is
// a short locType, then its union at 2: an FSSpec (1), a Handle (2), a path of 256 bytes (5), or a buffer pointer and
// UInt32 size (6). Pointer (3) and procedure (4) profiles give no size and are not read.
B32_THUNK(_CMOpenProfile) {
    GuestAddr out = c.args.ptr(), location = c.args.ptr();
    NSData *icc = nil;
    int16_t type = location ? c.mem.read<int16_t>(location) : 0;
    GuestAddr u = location + 2;
    if (type == 1) {
        std::string path = b32::appkit::specFilePath(c, u);
        icc = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path.c_str()]];
    } else if (type == 5) {
        icc = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:c.mem.cstr(u)]];
    } else if (type == 2) {
        GuestAddr handle = c.mem.read<uint32_t>(u), block = handle ? c.mem.read<uint32_t>(handle) : 0;
        if (block) icc = [NSData dataWithBytes:c.mem.ptr<void>(block) length:c.heap.sizeOf(block)];
    } else if (type == 6) {
        GuestAddr buffer = c.mem.read<uint32_t>(u);
        uint32_t size = c.mem.read<uint32_t>(u + 4);
        if (buffer && size) icc = [NSData dataWithBytes:c.mem.ptr<void>(buffer) length:size];
    }
    CGColorSpaceRef space = icc ? CGColorSpaceCreateWithICCData((__bridge CFDataRef)icc) : nullptr;
    if (!space) log("CMOpenProfile: location type %d not read or not an ICC profile", type);
    giveProfile(c, out, space);
}
// CMError CMGetSystemProfile(CMProfileRef *): the main display's colour space (Jetbot).
B32_THUNK(_CMGetSystemProfile) {
    GuestAddr out = c.args.ptr();
    giveProfile(c, out, CGDisplayCopyColorSpace(CGMainDisplayID()));
}
// CMError CMCloneProfileRef(CMProfileRef) and CMCloseProfile(CMProfileRef): the colour space retained and released.
B32_THUNK(_CMCloneProfileRef) {
    if (void *space = hostPointer(c.args.u32())) CFRetain(space);
    c.ret(0);
}
B32_THUNK(_CMCloseProfile) {
    if (void *space = hostPointer(c.args.u32())) CFRelease(space);
    c.ret(0);
}
// CGColorSpaceRef CGColorSpaceCreateWithPlatformColorSpace(void *): the profile's colour space, retained.
B32_THUNK(_CGColorSpaceCreateWithPlatformColorSpace) {
    void *space = hostPointer(c.args.u32());
    if (space) CFRetain(space);
    c.ret(space ? bridge(c).toGuest((id)space) : 0);
}
// OSStatus PMSessionValidatePageFormat / PMSessionValidatePrintSettings(PMPrintSession, object, Boolean *changed):
// nothing to change
B32_THUNK(_PMSessionValidatePageFormat) {
    c.args.ptr();
    c.args.ptr();
    if (GuestAddr changed = c.args.ptr()) c.mem.write<uint8_t>(changed, 0);
    c.ret(0);
}
B32_THUNK(_PMSessionValidatePrintSettings) {
    c.args.ptr();
    c.args.ptr();
    if (GuestAddr changed = c.args.ptr()) c.mem.write<uint8_t>(changed, 0);
    c.ret(0);
}
// OSStatus PMSessionGetCurrentPrinter(PMPrintSession, PMPrinter *) and PMGetPageFormatPaper(PMPageFormat,
// PMPaper *): tokens; a printer's and a paper's names (PMPrinterGetName returns the string, PMPaperGetName
// writes it) say there is none.
B32_THUNK(_PMSessionGetCurrentPrinter) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, printToken(c));
    c.ret(0);
}
B32_THUNK(_PMGetPageFormatPaper) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, printToken(c));
    c.ret(0);
}
B32_THUNK(_PMPrinterGetName) { c.args.ptr(); c.ret(bridge(c).toGuest(@"No printer")); }
// OSStatus PMPrinterGetPrinterResolutionCount(PMPrinter, UInt32 *), PMPrinterGetIndexedPrinterResolution(PMPrinter,
// UInt32 index, PMResolution *): the printer here is no printer, with no hardware resolutions (an index is
// kPMValueOutOfRange, -30877, PMDefinitions.h) (Scrabble3D's Qt 4).
B32_THUNK(_PMPrinterGetPrinterResolutionCount) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_PMPrinterGetIndexedPrinterResolution) { c.ret(uint32_t(-30877)); }
B32_THUNK(_PMPaperGetName) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, bridge(c).toGuest(@"US Letter"));
    c.ret(0);
}
// void HiliteWindow(WindowRef, Boolean): the host draws a window's frame active or not
B32_THUNK(_HiliteWindow) { c.args.ptr(); c.args.u32(); }
// OSStatus PMServerCreatePrinterList(PMServer, CFArrayRef *): there are none (kPMNoPrinter's -30872 is not an
// error a caller expects here, so an empty list).
// OSStatus PMPrinterGetPaperList(PMPrinter, CFArrayRef *): no printer, so no papers: an empty list (Lazarus programs
// list them as they start; with nothing written there they read garbage and stopped).
B32_THUNK(_PMPrinterGetPaperList) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, bridge(c).toGuest([[NSArray alloc] init]));
    c.ret(0);
}
B32_THUNK(_PMServerCreatePrinterList) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, bridge(c).toGuest([[NSArray alloc] init]));
    c.ret(0);
}
B32_THUNK(_SetWindowGroupLevel) { c.ret(0); }
B32_THUNK(_ReleaseWindowGroup) { c.ret(0); }
B32_THUNK(_IsWindowContainedInGroup) { c.ret(0); }

// --- controls -----------------------------------------------------------------------------

namespace {
void refreshValue(CControl *control) {
    switch (control->kind) {
    case Kind::CheckBox: control->value = shownValue((NSButton *)control->view); break;
    case Kind::Popup: control->value = int32_t(((NSPopUpButton *)control->view).indexOfSelectedItem) + 1; break;
    case Kind::Tabs: control->value = int32_t(tabsOf(control).selectedSegment) + 1; break;
    case Kind::Arrows: control->value = ((NSStepper *)control->view).intValue; break;
    case Kind::Slider: control->value = ((NSSlider *)control->view).intValue; break;
    case Kind::RadioGroup: {
        control->value = 0;
        NSArray<NSView *> *buttons = ((NSView *)control->view).subviews;
        for (NSUInteger i = 0; i < buttons.count; i++)
            if (((NSButton *)buttons[i]).state == NSControlStateValueOn) control->value = int32_t(i + 1);
        break;
    }
    default: break;
    }
}
// A scroll bar's thumb by its value, its range and how much of the range shows (SetControlViewSize).
std::unordered_map<GuestAddr, int32_t> controlViewSizes;
void placeThumb(CControl *control) {
    NSScroller *bar = (NSScroller *)control->view;
    control->value = std::clamp(control->value, control->minimum, std::max(control->minimum, control->maximum));  // as the Control Manager keeps it
    auto size = controlViewSizes.find(control->handle);
    const double range = double(control->maximum) - control->minimum, shows = size == controlViewSizes.end() ? 0 : std::max(size->second, 0);
    const double at = range > 0 ? std::clamp((double(control->value) - control->minimum) / range, 0.0, 1.0) : 0;
    runOnMainThread(^{
        bar.enabled = range > 0;
        bar.knobProportion = range > 0 ? std::clamp(shows > 0 ? shows / (range + shows) : 0.1, 0.05, 1.0) : 1;
        bar.doubleValue = at;
    });
}
void applyValue(CControl *control) {
    switch (control->kind) {
    case Kind::CheckBox: showValue((NSButton *)control->view, control->value); break;
    case Kind::Popup:
        if (control->value >= 1 && control->value <= NSInteger(((NSPopUpButton *)control->view).numberOfItems))
            [(NSPopUpButton *)control->view selectItemAtIndex:control->value - 1];
        break;
    case Kind::Arrows: ((NSStepper *)control->view).intValue = control->value; break;
    case Kind::Tabs:
        if (control->value >= 1 && control->value <= NSInteger(tabsOf(control).segmentCount))
            tabsOf(control).selectedSegment = control->value - 1;
        showTabPane(control);
        break;
    case Kind::Slider: ((NSSlider *)control->view).intValue = control->value; break;
    case Kind::ScrollBar: placeThumb(control); break;
    case Kind::Bar: ((NSProgressIndicator *)control->view).doubleValue = control->value; break;
    case Kind::RadioGroup: {
        NSArray<NSView *> *buttons = ((NSView *)control->view).subviews;
        for (NSUInteger i = 0; i < buttons.count; i++)
            ((NSButton *)buttons[i]).state = int32_t(i + 1) == control->value ? NSControlStateValueOn : NSControlStateValueOff;
        break;
    }
    default: break;
    }
}
void setValue(Call &c) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    int32_t value = c.args.i32();
    if (control) {
        control->value = value;
        applyValue(control);
    } else if (b32::appkit::classicIsControl(handle)) {
        b32::appkit::classicSetControlValue(c, handle, 0, value);
        b32::appkit::classicDrawControl(c, handle);
    }
}
void getValue(Call &c) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    if (control) refreshValue(control);
    c.ret(control ? uint32_t(control->value) : uint32_t(b32::appkit::classicControlValue(c, handle, 0)));
}
void setMinimum(Call &c) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    int32_t value = c.args.i32();
    if (!control) b32::appkit::classicSetControlValue(c, handle, 1, value);
    if (control) {
        control->minimum = value;
        if (control->kind == Kind::Arrows) ((NSStepper *)control->view).minValue = value;
        if (control->kind == Kind::Slider) ((NSSlider *)control->view).minValue = value;
        if (control->kind == Kind::ScrollBar) placeThumb(control);
        if (control->kind == Kind::Bar) ((NSProgressIndicator *)control->view).minValue = value;
    }
}
// A tabs control's tabs centred across its box's width, just above it (CreateTabsControl's layout).
void layoutTabs(CControl *control) {
    NSSegmentedControl *tabs = tabsOf(control);
    NSView *box = control->label;
    if ([control->view isKindOfClass:B32CarbonTabs.class]) return runOnMainThread(^{ [(B32CarbonTabs *)control->view place]; });
    runOnMainThread(^{
        [tabs sizeToFit];
        NSRect under = box ? box.frame : tabs.frame;
        NSSize size = tabs.frame.size;
        tabs.frame = NSMakeRect(NSMidX(under) - size.width / 2, box ? under.origin.y - 11 : under.origin.y, size.width, size.height);
    });
}
void setMaximum(Call &c) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    int32_t value = c.args.i32();
    if (!control) b32::appkit::classicSetControlValue(c, handle, 2, value);
    // A tabs control's maximum is its number of tabs, the new ones named by SetControlData's kControlTabInfoTag
    // (HITabbedView.h); the first is chosen when there was none. REALbasic makes its tab panels' tabs so, and with none
    // the value was 0 and no page of Motor Pants!'s manager window was drawn.
    if (control && control->kind == Kind::Tabs) {
        NSSegmentedControl *tabs = tabsOf(control);
        NSInteger count = std::max(value, 0);
        runOnMainThread(^{
            tabs.segmentCount = count;
            if (count && tabs.selectedSegment < 0) tabs.selectedSegment = 0;
        });
        layoutTabs(control);
    }
    if (control) {
        control->maximum = value;
        if (control->kind == Kind::Arrows) ((NSStepper *)control->view).maxValue = value;
        if (control->kind == Kind::Slider) ((NSSlider *)control->view).maxValue = value;
        if (control->kind == Kind::ScrollBar) placeThumb(control);
        if (control->kind == Kind::Bar) ((NSProgressIndicator *)control->view).maxValue = value;
    }
}
}  // namespace

// OSStatus GetControlByID(WindowRef, const ControlID *, ControlRef *out)
B32_THUNK(_GetControlByID) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr id = c.args.ptr(), out = c.args.ptr();
    uint32_t signature = c.mem.read<uint32_t>(id);
    int32_t identifier = c.mem.read<int32_t>(id + 4);
    if (w)
        for (CControl *control : w->controls)
            if (control->signature == signature && control->identifier == identifier) {
                c.mem.write<uint32_t>(out, control->handle);
                c.ret(0);
                return;
            }
    c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(kControlNotFound));
}
// --- HIView: a window's controls as views (HIView.h) ---------------------------------------------------------------
// The root view is the window's content view, a control made for it the first time it is asked for; the others are
// the window's controls. Rects are HIRects (four floats), in the view's parent's coordinates for the frame, its own
// for the bounds. (The Great Jitters asks for the root and finds its controls by ID; Lazarus programs use more.)
namespace {
CControl *rootViewOf(Call &c, CWindow *w) {
    auto it = rootViews.find(w->handle);
    if (it != rootViews.end()) return it->second;
    auto *root = new CControl{};
    root->handle = newHandle(c);
    root->target = makeTarget(c, w->target);
    root->window = w;
    root->kind = Kind::Pane;
    root->view = w->content;
    controls[root->handle] = root;
    return rootViews[w->handle] = root;
}
void writeHIRect(Call &c, GuestAddr out, NSRect r) {
    if (!out) return;
    c.mem.write<float>(out, float(r.origin.x));
    c.mem.write<float>(out + 4, float(r.origin.y));
    c.mem.write<float>(out + 8, float(r.size.width));
    c.mem.write<float>(out + 12, float(r.size.height));
}
}  // namespace
// The HIViewIDs of a window's own views, which Carbon exports as data (const HIViewID kHIViewWindowContentID...): a
// program passes them by value to HIViewFindByID. The headers don't give their values; these are Bridge32's own,
// compared only by HIViewFindByID here. Undefined, a program read the bytes of a call stub as the ID.
constexpr uint32_t kWindowViewSignature = 'wind';
constexpr int32_t kWindowContentViewID = 1, kWindowGrowBoxViewID = 2, kWindowTitleViewID = 3;
B32_DATA(_kHIViewWindowContentID, 8) {
    rt.mem().write<uint32_t>(addr, kWindowViewSignature);
    rt.mem().write<uint32_t>(addr + 4, uint32_t(kWindowContentViewID));
}
B32_DATA(_kHIViewWindowGrowBoxID, 8) {
    rt.mem().write<uint32_t>(addr, kWindowViewSignature);
    rt.mem().write<uint32_t>(addr + 4, uint32_t(kWindowGrowBoxViewID));
}
B32_DATA(_kHIViewWindowTitleID, 8) {
    rt.mem().write<uint32_t>(addr, kWindowViewSignature);
    rt.mem().write<uint32_t>(addr + 4, uint32_t(kWindowTitleViewID));
}
// HIViewRef HIViewGetRoot(WindowRef)
B32_THUNK(_HIViewGetRoot) {
    CWindow *w = windowOf(c.args.ptr());
    c.ret(w ? rootViewOf(c, w)->handle : 0);
}
// HIViewRef HIViewGetSuperview(HIViewRef): the control whose view holds it, else its window's root view (Singleplayer).
B32_THUNK(_HIViewGetSuperview) {
    CControl *control = controlOf(c.args.ptr());
    if (!control || !control->view) return c.ret(0);
    __block NSView *parent = nil;
    NSView *view = (NSView *)control->view;
    runOnMainThread(^{ parent = view.superview; });
    for (NSView *v = parent; v; v = v.superview)
        if (auto it = controlByView.find(v); it != controlByView.end()) return c.ret(it->second->handle);
    // The root itself is in no view: Beyond Compare goes up from a control until there is none, and never came to an end.
    CControl *root = control->window ? rootViewOf(c, control->window) : nullptr;
    c.ret(root && root != control ? root->handle : 0);
}
// HIViewRef HIViewGetFirstSubview(HIViewRef), HIViewGetNextView(HIViewRef): the views made here in the view's NSView
// children, in their order, and the one after a view among its siblings (Qt 4 walks a window's views so: Kakuro
// Nichiyou).
namespace {
uint32_t controlAmong(NSArray<NSView *> *views, NSUInteger from) {
    for (NSUInteger i = from; i < views.count; i++)
        if (auto it = controlByView.find(views[i]); it != controlByView.end()) return it->second->handle;
    return 0;
}
}  // namespace
B32_THUNK(_HIViewGetFirstSubview) {
    CControl *control = controlOf(c.args.ptr());
    if (!control || !control->view) return c.ret(0);
    __block NSArray<NSView *> *children = nil;
    NSView *view = (NSView *)control->view;
    runOnMainThread(^{ children = [view.subviews copy]; });
    uint32_t first = controlAmong(children, 0);
    [children release];
    c.ret(first);
}
B32_THUNK(_HIViewGetNextView) {
    CControl *control = controlOf(c.args.ptr());
    if (!control || !control->view) return c.ret(0);
    __block NSArray<NSView *> *siblings = nil;
    NSView *view = (NSView *)control->view;
    runOnMainThread(^{ siblings = [view.superview.subviews copy]; });
    NSUInteger at = [siblings indexOfObjectIdenticalTo:view];
    uint32_t next = at == NSNotFound ? 0 : controlAmong(siblings, at + 1);
    [siblings release];
    c.ret(next);
}
B32_THUNK(_HIViewGetPreviousView) {
    CControl *control = controlOf(c.args.ptr());
    if (!control || !control->view) return c.ret(0);
    __block NSArray<NSView *> *siblings = nil;
    NSView *view = (NSView *)control->view;
    runOnMainThread(^{ siblings = [view.superview.subviews copy]; });
    uint32_t before = 0;
    for (NSView *v in siblings) {
        if (v == view) break;
        if (auto it = controlByView.find((void *)v); it != controlByView.end()) before = it->second->handle;
    }
    [siblings release];
    c.ret(before);
}
// Boolean HIViewIsVisible(HIViewRef): shown, with its window, as HIView.h has it ("the view and all its ancestors").
B32_THUNK(_HIViewIsVisible) {
    CControl *control = controlOf(c.args.ptr());
    if (!control || !control->view) return c.ret(0);
    __block bool visible = false;
    NSView *view = (NSView *)control->view;
    runOnMainThread(^{ visible = view.window && view.window.visible && !view.hiddenOrHasHiddenAncestor; });
    c.ret(visible ? 1 : 0);
}
// Boolean HIViewIsLatentlyVisible(HIViewRef): its visibility without its parents'.
B32_THUNK(_HIViewIsLatentlyVisible) {
    CControl *control = controlOf(c.args.ptr());
    c.ret(control && control->view && !((NSView *)control->view).hidden ? 1 : 0);
}
// OSStatus HIViewGetFeatures(HIViewRef, HIViewFeatures *): none, as GetControlFeatures (a UInt64 on i386).
B32_THUNK(_HIViewGetFeatures) {
    GuestAddr handle = c.args.ptr(), out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0), c.mem.write<uint32_t>(out + 4, 0);
    c.ret(controlOf(handle) || b32::appkit::classicIsControl(handle) ? 0u : uint32_t(-30599));
}
// OSStatus GetBestControlRect(ControlRef, Rect *, SInt16 *baseLineOffset): the control at AppKit's fitting size from
// its place; the baseline from the bottom, by its font (negative) (Singleplayer, AlterAeon).
B32_THUNK(_GetBestControlRect) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr(), baseline = c.args.ptr();
    if (!control || !control->view) return c.ret(uint32_t(kControlNotFound));
    NSView *view = (NSView *)control->view;
    __block NSRect frame;
    __block NSSize best;
    __block CGFloat descender = 0;
    runOnMainThread(^{
        frame = view.frame;
        best = view.fittingSize;
        if ([view isKindOfClass:[NSControl class]] && ((NSControl *)view).font) descender = ((NSControl *)view).font.descender;
    });
    if (best.width <= 0 || best.height <= 0) best = frame.size;
    if (out) {
        c.mem.write<int16_t>(out, int16_t(frame.origin.y));
        c.mem.write<int16_t>(out + 2, int16_t(frame.origin.x));
        c.mem.write<int16_t>(out + 4, int16_t(frame.origin.y + std::ceil(best.height)));
        c.mem.write<int16_t>(out + 6, int16_t(frame.origin.x + std::ceil(best.width)));
    }
    if (baseline) c.mem.write<int16_t>(baseline, int16_t(std::lround(descender)));
    c.ret(0);
}
// OSStatus HITextViewSetBackgroundColor(HIViewRef, CGColorRef) (AlterAeon): a text view's background, when the view
// is a text view or holds one.
B32_THUNK(_HITextViewSetBackgroundColor) {
    CControl *control = controlOf(c.args.ptr());
    id color = bridge(c).toHost(c.args.ptr());
    if (!control) return c.ret(uint32_t(kControlNotFound));
    NSView *view = (NSView *)control->view;
    CGColorRef cg = (__bridge CGColorRef)color;
    if (color && CFGetTypeID(cg) == CGColorGetTypeID()) {
        NSColor *ns = [NSColor colorWithCGColor:cg];
        runOnMainThread(^{
            NSTextView *text = [view isKindOfClass:[NSTextView class]] ? (NSTextView *)view
                               : [view isKindOfClass:[NSScrollView class]] && [((NSScrollView *)view).documentView isKindOfClass:[NSTextView class]]
                                   ? (NSTextView *)((NSScrollView *)view).documentView : nil;
            text.backgroundColor = ns;
        });
    }
    c.ret(0);
}
// WindowRef HIViewGetWindow(HIViewRef)
B32_THUNK(_HIViewGetWindow) {
    CControl *control = controlOf(c.args.ptr());
    c.ret(control && control->window ? control->window->handle : 0);
}
// OSStatus HIViewFindByID(HIViewRef start, HIViewID (signature, id: by value), HIViewRef *out): among the controls of
// the start view's window.
B32_THUNK(_HIViewFindByID) {
    CControl *start = controlOf(c.args.ptr());
    uint32_t signature = c.args.u32();
    int32_t identifier = c.args.i32();
    GuestAddr out = c.args.ptr();
    // kHIViewWindowContentID: the window's content view, which the root view here already is (Lazarus asks for it
    // before it puts anything in a window).
    if (start && start->window && signature == kWindowViewSignature && identifier == kWindowContentViewID) {
        if (out) c.mem.write<uint32_t>(out, rootViewOf(c, start->window)->handle);
        return c.ret(0);
    }
    if (start && start->window)
        for (CControl *control : start->window->controls)
            if (control->signature == signature && control->identifier == identifier) {
                if (out) c.mem.write<uint32_t>(out, control->handle);
                return c.ret(0);
            }
    static std::set<std::pair<uint32_t, int32_t>> said;
    if (said.insert({signature, identifier}).second)
        log("HIViewFindByID: no control '%c%c%c%c' %d in the window %s", signature >> 24, signature >> 16, signature >> 8, signature, identifier,
            start && start->window ? "of the view given" : "(the view given has none)");
    if (getenv("B32_TRACE_WINDOWS") && start && start->window) {
        std::string all;
        for (CControl *k : start->window->controls) all += " " + std::to_string(k->identifier);
        log("  '%s' has %zu:%s", start->window->window.title.UTF8String, start->window->controls.size(), all.c_str());
    }
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(kControlNotFound));
}
// OSStatus HIViewGetBounds(HIViewRef, HIRect *), HIViewGetFrame(HIViewRef, HIRect *)
B32_THUNK(_HIViewGetBounds) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!control || !control->view) return c.ret(uint32_t(kControlNotFound));
    writeHIRect(c, out, NSMakeRect(0, 0, ((NSView *)control->view).bounds.size.width, ((NSView *)control->view).bounds.size.height));
    c.ret(0);
}
// OSStatus HIViewCopyShape(HIViewRef, HIViewPartCode, HIShapeRef *): the view's bounds as a rectangle, whatever the
// part (Singleplayer).
B32_THUNK(_HIViewCopyShape) {
    CControl *control = controlOf(c.args.ptr());
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!control || !control->view) return c.ret(uint32_t(kControlNotFound));
    NSSize size = ((NSView *)control->view).bounds.size;
    CGRect r = CGRectMake(0, 0, size.width, size.height);
    HIShapeRef shape = HIShapeCreateWithRect(&r);
    if (out) c.mem.write<uint32_t>(out, shape ? bridge(c).toGuest((__bridge id)shape) : 0);
    c.ret(0);
}
B32_THUNK(_HIViewGetFrame) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!control || !control->view) return c.ret(uint32_t(kControlNotFound));
    writeHIRect(c, out, ((NSView *)control->view).frame);
    c.ret(0);
}
namespace {
NSView *deepestControlView(NSView *v, NSPoint p) {  // p in v's coordinates
    for (NSView *sub in v.subviews.reverseObjectEnumerator) {
        if (sub.hidden || !NSPointInRect(p, sub.frame)) continue;
        if (NSView *found = deepestControlView(sub, [v convertPoint:p toView:sub])) return found;
    }
    return controlByView.count((void *)v) ? v : nil;
}
}  // namespace
// OSStatus HIViewGetSubviewHit(HIViewRef, const HIPoint *, Boolean deep, HIViewRef *out): the control under the point
// (in the view's coordinates), one of its own subviews or, deep, the deepest; 0 if none (AlterAeon). A view that is no
// control is passed over: the surface of an AGL buffer rectangle lies over the canvas it belongs to, and wxWidgets gave
// the clicks on Gridlock's board to the window for finding nothing there.
B32_THUNK(_HIViewGetSubviewHit) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr point = c.args.ptr();
    bool deep = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    if (!control || !control->view || !point) return c.ret(control ? 0 : uint32_t(kControlNotFound));
    NSPoint p = NSMakePoint(c.mem.read<float>(point), c.mem.read<float>(point + 4));
    NSView *view = (NSView *)control->view;
    __block NSView *hit = nil;
    runOnMainThread(^{
        // The root view of a compositing window starts at the top of its title bar (HIViewConvertPoint), and here it is the
        // content view.
        const NSWindow *ns = view.window;
        const bool root = view == ns.contentView && control->window && control->window->compositing;
        const CGFloat bar = root ? ns.frame.size.height - [ns contentRectForFrameRect:ns.frame].size.height : 0;
        const NSPoint at = view.isFlipped ? NSMakePoint(p.x, p.y - bar) : NSMakePoint(p.x, view.bounds.size.height - p.y);
        for (NSView *sub in view.subviews.reverseObjectEnumerator) {
            if (sub.hidden || !NSPointInRect(at, sub.frame)) continue;
            if (deep) hit = deepestControlView(sub, [view convertPoint:at toView:sub]);
            else if (controlByView.count((void *)sub)) hit = sub;
            if (hit) break;
        }
    });
    auto it = hit ? controlByView.find(hit) : controlByView.end();
    if (out && it != controlByView.end()) c.mem.write<uint32_t>(out, it->second->handle);
    c.ret(0);
}
// OSStatus HIViewGetPartHit(HIViewRef, const HIPoint *, HIViewPartCode *out): the part of a view at a point in its coordinates: a
// button's (10), a check box's or radio button's (11), else 1; 0 outside it. wxWidgets reads it for the control it found
// under the mouse (Gridlock).
B32_THUNK(_HIViewGetPartHit) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr point = c.args.ptr(), out = c.args.ptr();
    if (!control || !control->view || !point) return c.ret(control ? uint32_t(-50) : uint32_t(kControlNotFound));
    const NSPoint p = NSMakePoint(c.mem.read<float>(point), c.mem.read<float>(point + 4));
    NSView *view = (NSView *)control->view;
    __block NSSize size = NSZeroSize;
    runOnMainThread(^{ size = view.bounds.size; });
    const bool inside = p.x >= 0 && p.y >= 0 && p.x < size.width && p.y < size.height;
    const int part = !inside ? 0 : control->kind == Kind::Button ? 10 : control->kind == Kind::CheckBox ? 11 : 1;
    if (out) c.mem.write<int16_t>(out, int16_t(part));
    c.ret(0);
}
// OSStatus HIViewGetViewForMouseEvent(HIViewRef, EventRef, HIViewRef *out): the deepest shown view in the given one
// under the event's mouse location (kEventParamMouseLocation, global; the mouse's place now when the event has
// none), or the given view itself. Qt 4 asks it for each click (Kakuro Nichiyou's cells).
B32_THUNK(_HIViewGetViewForMouseEvent) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr eventRef = c.args.ptr(), out = c.args.ptr();
    if (!control || !control->view) return c.ret(uint32_t(kControlNotFound));
    NSPoint where = globalMouse();
    if (auto it = events.find(eventRef); it != events.end()) {
        auto &params = it->second->params;
        if (auto p = params.find(kMouseLocationParam); p != params.end() && p->second.size() == 8) {
            uint32_t words[2];
            std::memcpy(words, p->second.data(), 8);
            float xy[2];
            for (int i = 0; i < 2; i++) {
                words[i] = GuestMemory::inGuestOrder(words[i]);
                std::memcpy(&xy[i], &words[i], 4);
            }
            where = NSMakePoint(xy[0], xy[1]);
        }
    }
    __block NSView *hit = nil;
    if (CWindow *w = control->window) {
        NSRect g = globalBounds(w);
        NSPoint inContent = NSMakePoint(where.x - g.origin.x, where.y - g.origin.y);
        NSView *view = control->view, *content = w->content;
        runOnMainThread(^{ hit = deepestControlView(view, [view convertPoint:inContent fromView:content]); });
    }
    auto it = hit ? controlByView.find((void *)hit) : controlByView.end();
    if (out) c.mem.write<uint32_t>(out, it != controlByView.end() ? it->second->handle : control->handle);
    c.ret(0);
}
// OSStatus HIViewClick(HIViewRef, EventRef): the view's response to a press. A program's mouse handler returns this result, and
// a press left alone goes on to the view under the pointer (clickView, or AppKit's view), so the result is
// eventNotHandledErr. REALbasic's HTMLViewer makes no web view without the call (Bazinga).
B32_THUNK(_HIViewClick) {
    CControl *control = controlOf(c.args.ptr());
    c.args.ptr();
    c.ret(uint32_t(control ? kEventNotHandled : kControlNotFound));
}
namespace {
// kEventControlBoundsChanged (154) to a view whose frame changed, when the program has a class or handlers for it, with the
// attributes and rectangles of the window's event (sendBoundsEvent). DiskCatalogMaker's split view places its two parts on it.
void sendControlBoundsChanged(CControl *control, NSRect before, NSRect after) {
    const uint32_t attributes = (NSEqualSizes(before.size, after.size) ? 0u : 1u << 2) | (NSEqualPoints(before.origin, after.origin) ? 0u : 1u << 3);
    auto found = targets.find(control->target);
    if (!attributes || found == targets.end()) return;
    bool heard = control->ownClass;
    for (Handler *h : found->second->handlers)
        for (auto [cls, kind] : h->types) heard = heard || (cls == kClassControl && kind == 154);
    if (!heard) return;
    auto set = [](GuestAddr event, uint32_t name, NSRect r) {
        const int16_t v[4] = {GuestMemory::inGuestOrder(int16_t(r.origin.y)), GuestMemory::inGuestOrder(int16_t(r.origin.x)),
                              GuestMemory::inGuestOrder(int16_t(NSMaxY(r))), GuestMemory::inGuestOrder(int16_t(NSMaxX(r)))};
        setParamBytes(event, name, v, sizeof v);
    };
    Runtime &rt = runtime();
    GuestAddr event = makeEvent(rt, kClassControl, 154);
    setParam<uint32_t>(event, kDirectObject, control->handle);
    setParam<uint32_t>(event, fourCC("attr"), attributes);
    set(event, fourCC("orct"), before), set(event, fourCC("prct"), before), set(event, fourCC("crct"), after);
    dispatchTo(event, control->target, false);
    releaseEvent(rt, event);
}
}  // namespace
// OSStatus HIViewSetFrame(HIViewRef, const HIRect *), HIViewSetVisible(HIViewRef, Boolean), HIViewSetNeedsDisplay(
// HIViewRef, Boolean)
static bool scrollViewFills(NSView *around, CControl *control);
B32_THUNK(_HIViewSetFrame) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr r = c.args.ptr();
    if (!control || !control->view || !r) return c.ret(uint32_t(kControlNotFound));
    NSRect frame = NSMakeRect(c.mem.read<float>(r), c.mem.read<float>(r + 4), c.mem.read<float>(r + 8), c.mem.read<float>(r + 12));
    __block NSRect before = NSZeroRect;
    // The scroll view around it lays it out, whatever the program asks for.
    if (NSView *around = ((NSView *)control->view).superview; scrollViewFills(around, control)) frame = around.bounds;
    runOnMainThread(^{ changeAndDraw(control, ^{ before = ((NSView *)control->view).frame, ((NSView *)control->view).frame = frame; }); });
    sendControlBoundsChanged(control, before, frame);
    c.ret(0);
}
// OSStatus HIViewMoveBy(HIViewRef, CGFloat dx, CGFloat dy), Boolean HIViewIsDrawingEnabled(HIViewRef), OSStatus HIViewGetAttributes(HIViewRef, OptionBits *) and
// HIViewChangeAttributes(HIViewRef, OptionBits set, OptionBits clear): no attributes are kept.
B32_THUNK(_HIViewMoveBy) {
    CControl *control = controlOf(c.args.ptr());
    const double dx = c.args.f32(), dy = c.args.f32();
    if (!control || !control->view) return c.ret(uint32_t(kControlNotFound));
    __block NSRect before = NSZeroRect, after = NSZeroRect;
    runOnMainThread(^{
        NSView *view = (NSView *)control->view;
        before = view.frame;
        after = NSOffsetRect(before, dx, !view.superview || view.superview.flipped ? dy : -dy);
        changeAndDraw(control, ^{ view.frame = after; });
    });
    sendControlBoundsChanged(control, before, after);
    c.ret(0);
}
B32_THUNK(_HIViewIsDrawingEnabled) { c.ret(controlOf(c.args.ptr()) ? 1 : 0); }
B32_THUNK(_HIViewGetAttributes) {
    CControl *control = controlOf(c.args.ptr());
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
B32_THUNK(_HIViewChangeAttributes) { c.ret(controlOf(c.args.ptr()) ? 0 : uint32_t(kControlNotFound)); }
B32_THUNK(_HIViewSetVisible) {
    CControl *control = controlOf(c.args.ptr());
    bool visible = c.args.u32() & 0xFF;
    if (control) runOnMainThread(^{ changeAndDraw(control, ^{ ((NSView *)control->view).hidden = !visible, control->label.hidden = !visible; }); });
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
B32_THUNK(_HIViewSetNeedsDisplay) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    bool needs = c.args.u32() & 0xff;
    if (!control && b32::appkit::classicIsControl(handle)) {  // drawn now, into its window's port
        if (needs) b32::appkit::classicDrawControl(c, handle);
        return c.ret(0);
    }
    if (control && needs) queueOwnDraw(control);
    if (control) runOnMainThread(^{ ((NSView *)control->view).needsDisplay = YES; });
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
// OSStatus HIViewScrollRect(HIViewRef, const HIRect *, CGFloat dx, CGFloat dy): nothing is moved; the whole view is
// drawn again, as HIViewSetNeedsDisplay (Qt 4's scrolling: Kakuro Nichiyou).
B32_THUNK(_HIViewScrollRect) {
    CControl *control = controlOf(c.args.ptr());
    if (control) {
        queueOwnDraw(control);
        runOnMainThread(^{ ((NSView *)control->view).needsDisplay = YES; });
    }
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
// OSStatus HIViewReshapeStructure(HIViewRef): a view's structure region isn't kept here, so there is nothing to
// recompute. OSStatus HIViewSetDrawingEnabled(HIViewRef, Boolean): views always draw here. Boolean
// HIViewGetNeedsDisplay(HIViewRef): false, as marked views are drawn when the run loop next turns (Qt 4: Kakuro
// Nichiyou).
B32_THUNK(_HIViewReshapeStructure) { c.ret(0); }
B32_THUNK(_HIViewSetDrawingEnabled) { c.ret(0); }
B32_THUNK(_HIViewGetNeedsDisplay) { c.ret(0); }
// OSStatus HIViewSetNeedsDisplayInRect(HIViewRef, const HIRect *, Boolean): as HIViewSetNeedsDisplay, the whole view.
B32_THUNK(_HIViewSetNeedsDisplayInRect) {
    CControl *control = controlOf(c.args.ptr());
    c.args.ptr();
    bool needs = c.args.u32() & 0xff;
    if (control && needs) queueOwnDraw(control);
    if (control && needs) runOnMainThread(^{ ((NSView *)control->view).needsDisplay = YES; });
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
// OSStatus HIViewChangeFeatures(HIViewRef, HIViewFeatures set, HIViewFeatures clear): the views here have no feature
// bits to change; noErr.
B32_THUNK(_HIViewChangeFeatures) { c.ret(0); }
// OSStatus HIViewSetText(HIViewRef, CFStringRef): the text of a text field, else the title of a view that has one.
B32_THUNK(_HIViewSetText) {
    CControl *control = controlOf(c.args.ptr());
    NSString *text = [[bridge(c).toHost(c.args.ptr()) copy] autorelease];
    if (!control) return c.ret(uint32_t(kControlNotFound));
    id view = control->view;
    runOnMainThread(^{
        if ([view isKindOfClass:[NSTextField class]]) ((NSTextField *)view).stringValue = text ?: @"";
        else if ([view respondsToSelector:@selector(setTitle:)]) [view setTitle:text ?: @""];
    });
    c.ret(0);
}
// CFStringRef HIViewCopyText(HIViewRef): the text HIViewSetText sets.
B32_THUNK(_HIViewCopyText) {
    CControl *control = controlOf(c.args.ptr());
    __block NSString *text = nil;
    id view = control ? control->view : nil;
    runOnMainThread(^{
        if ([view isKindOfClass:[NSTextField class]]) text = [((NSTextField *)view).stringValue copy];
        else if ([view respondsToSelector:@selector(title)]) text = [[view title] copy];
    });
    c.ret(text ? bridge(c).toGuest(text) : 0);
}
// OSStatus HIViewSetNeedsDisplayInRegion(HIViewRef, RgnHandle, Boolean): as HIViewSetNeedsDisplay; the region isn't
// kept, the next HIViewRender draws the whole view.
B32_THUNK(_HIViewSetNeedsDisplayInRegion) {
    GuestAddr handle = c.args.ptr();
    c.args.ptr();
    bool needs = c.args.u32() & 0xff;
    CControl *control = controlOf(handle);
    if (control && needs) queueOwnDraw(control);
    if (control && needs) runOnMainThread(^{ ((NSView *)control->view).needsDisplay = YES; });
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
namespace {
constexpr uint32_t kCGContextParam = fourCC("cntx"), kRgnHandleParam = fourCC("rgnh");
// kEventControlDraw (4) for a view with handlers of its own, with a CGContext over its place in the screen's pixels:
// origin at the view's top left, y down, as HIToolbox gives a compositing view. The context is clipped to the part to
// draw, the clip given (content coordinates) or the whole view, and the region is that part.
void drawViewWithContext(Call &c, CControl *control, NSRect clip) {
    CWindow *w = control->window;
    if (!w || !control->target) return;
    GuestMemory &mem = c.mem;
    GuestAddr map = mem.read<uint32_t>(b32::appkit::screenPixMap(c.rt));
    GuestAddr base = map ? mem.read<uint32_t>(map) : 0;
    if (!base) return;
    uint32_t rowBytes = mem.read<uint16_t>(map + 4) & 0x3FFF;
    int top = mem.read<int16_t>(map + 6), left = mem.read<int16_t>(map + 8);
    int bottom = mem.read<int16_t>(map + 10), right = mem.read<int16_t>(map + 12);
    __block NSRect frame;
    NSView *view = control->view, *content = w->content;
    runOnMainThread(^{ frame = [view convertRect:view.bounds toView:content]; });
    NSRect g = globalBounds(w);
    int vx = int(g.origin.x + frame.origin.x), vy = int(g.origin.y + frame.origin.y);
    int vw = int(frame.size.width), vh = int(frame.size.height);
    if (w->overlay && sizeOverlay(w)) {  // its pixels, from its content's top left
        vx = int(frame.origin.x), vy = int(frame.origin.y);
        left = top = 0, right = int(w->overlayWidth), bottom = int(w->overlayHeight);
    }
    int cx = std::max(vx, left), cy = std::max(vy, top);
    int cw = std::min(vx + vw, right) - cx, ch = std::min(vy + vh, bottom) - cy;
    if (cw <= 0 || ch <= 0) return;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
#if defined(B32_GUEST_BIG_ENDIAN)
    CGBitmapInfo info = kCGBitmapByteOrder32Big | CGBitmapInfo(kCGImageAlphaNoneSkipFirst);
#else
    CGBitmapInfo info = kCGBitmapByteOrder32Little | CGBitmapInfo(kCGImageAlphaNoneSkipFirst);
#endif
    // The same context for each draw, as a Mac's window has one for good: Gene Pool 6 stores the first event's and
    // draws its toolbar with it later. One for other pixels (the view moved or sized) is made anew, and the one before
    // it stays, for a program that still has it.
    void *pixels = mem.ptr<uint8_t>(base + uint32_t(cy - top) * rowBytes + uint32_t(cx - left) * 4);
    if (w->overlay) {
        pixels = w->overlayPixels.data() + size_t(cy) * w->overlayWidth + size_t(cx);
        rowBytes = uint32_t(w->overlayWidth * 4);
        info = kCGBitmapByteOrder32Little | CGBitmapInfo(kCGImageAlphaPremultipliedFirst);
    }
    CGContextRef ctx = control->drawContext;
    if (!ctx || control->drawPixels != pixels || CGBitmapContextGetWidth(ctx) != size_t(cw) || CGBitmapContextGetHeight(ctx) != size_t(ch)) {
        ctx = CGBitmapContextCreate(pixels, size_t(cw), size_t(ch), 8, rowBytes, space, info);
        control->drawContext = ctx, control->drawPixels = pixels;
    }
    CGColorSpaceRelease(space);
    if (!ctx) return;
    if (getenv("B32_TRACE_WINDOWS")) log("draw of control 0x%08x at %g,%g %gx%g, part %g,%g %gx%g", control->handle, frame.origin.x, frame.origin.y, frame.size.width, frame.size.height, clip.origin.x, clip.origin.y, clip.size.width, clip.size.height);
    CGContextSaveGState(ctx);
    CGContextResetClip(ctx);
    CGContextConcatCTM(ctx, CGAffineTransformInvert(CGContextGetCTM(ctx)));
    CGContextTranslateCTM(ctx, vx - cx, ch + (cy - vy));
    CGContextScaleCTM(ctx, 1, -1);
    // The part to draw, in the view's coordinates: the clip given (content coordinates), or the whole view.
    NSRect part = NSIsEmptyRect(clip) ? NSMakeRect(0, 0, vw, vh) : NSOffsetRect(clip, -frame.origin.x, -frame.origin.y);
    part = NSIntegralRect(NSIntersectionRect(part, NSMakeRect(0, 0, vw, vh)));
    if (NSIsEmptyRect(part)) return CGContextRestoreGState(ctx);
    CGContextClipToRect(ctx, part);
    // The windows in front are left out, since the pixels under them are theirs. Express Scribe's main window draws its status bar
    // again while its file dialog is open, and it showed along the dialog's bottom.
    if (!w->overlay) {
        std::vector<std::array<int, 4>> above;
        b32::appkit::windowsAbove(w->handle, above);
        for (const auto &a : above) {
            const CGRect cover = CGRectMake(a[1] - vx, a[0] - vy, a[3] - a[1], a[2] - a[0]);
            if (!CGRectIntersectsRect(cover, part)) continue;
            CGContextBeginPath(ctx);
            CGContextAddRect(ctx, CGRectUnion(cover, part));
            CGContextAddRect(ctx, cover);
            CGContextEOClip(ctx);
        }
    }
    GuestAddr region = c.heap.calloc(1, 10), rgn = c.heap.calloc(1, 4);
    mem.write<uint32_t>(rgn, region);
    const int16_t box[5] = {10, int16_t(NSMinY(part)), int16_t(NSMinX(part)), int16_t(NSMaxY(part)), int16_t(NSMaxX(part))};
    mem.writeArray<int16_t>(region, box, 5);
    GuestAddr guestContext = c.rt.bridge().toGuest((id)ctx);
    GuestAddr event = makeEvent(c.rt, kClassControl, 4);
    setParam<uint32_t>(event, kDirectObject, control->handle);
    setParam<uint32_t>(event, kCGContextParam, guestContext);
    setParam<uint32_t>(event, kRgnHandleParam, rgn);
    // With no kEventParamGrafPort the handler is to "draw into the current port" (CarbonEvents.h), so the view's
    // window is made current while it draws. REALbasic's views draw so: Atomic Combat's sheet, shown while the main
    // window's port was current, drew its title picture over the main window's board and stayed black.
    // Its clip is the part to draw, from the window's top left: a click in the sheet's name field drew the whole
    // background again, over the button and the label. The origin and clip the handler leaves are put back
    // (REALbasic moves both to the view).
    GuestAddr port = currentPort, handle = w->handle;
    b32::appkit::PortState before = b32::appkit::portState(handle);
    b32::appkit::setCurrentPort(c.rt, handle);
    // The program's origin stays: Revolution scrolls its menu bar out of the window with SetOrigin, and TexFinderX was drawn 20 points
    // too low, with a white strip at its top.
    const int originV = before.originV, originH = before.originH;
    // The part limits the drawing as an update's region does, and the clip region is open: REALbasic keeps the clip it finds at its first
    // drawing in a window and puts it back in each later one, so Belle Nuit Subtitler drew its lists and labels only where its splash
    // window had been.
    const std::vector<uint8_t> partRegion = b32::appkit::rectRegionRecord(int(NSMinY(part) + frame.origin.y + originV), int(NSMinX(part) + frame.origin.x + originH),
                                                                          int(NSMaxY(part) + frame.origin.y + originV), int(NSMaxX(part) + frame.origin.x + originH));
    b32::appkit::editPortState(handle, [&](b32::appkit::PortState &p) {
        p.originH = int16_t(originH), p.originV = int16_t(originV);
        p.clip.clear();
        p.updateClip = before.updateClip.empty() ? partRegion : b32::appkit::combineRegionRecords(1 /* kB32RegionSect */, before.updateClip, partRegion);
    });
    b32::appkit::syncWindowPort(c.rt, handle);
    CWindow *const outer = drawingView;
    const GuestAddr controlHandle = control->handle;
    drawingView = w, b32::appkit::portReadInDraw = false;
    // To the view alone, not on to the views around it: Beyond Compare's handler passes the event on, and the pane around its editor then drew its header row in the editor.
    const int32_t drawn = dispatchTo(event, control->target, false);
    drawingView = outer;
    // A static text or a button that the program's handler draws, and does not pass on, has no drawing of its own: SuperLab's headings were there twice, in blue and in black,
    // and Beyond Compare's large picture buttons had a plain one over them.
    if ((control->kind == Kind::StaticText || control->kind == Kind::Button) && controls.count(controlHandle)) {
        const CGFloat alpha = drawn != kEventNotHandled && !events[event]->passedOn ? 0 : 1;
        runOnMainThread(^{
            if (view.alphaValue != alpha) view.alphaValue = alpha;
        });
    }
    if (windowOf(handle) == w) {  // unless the handler closed the window
        b32::appkit::editPortState(handle, [&](b32::appkit::PortState &p) {
            p.originH = before.originH, p.originV = before.originV, p.clip = before.clip, p.updateClip = before.updateClip;
        });
        b32::appkit::syncWindowPort(c.rt, handle);
    }
    b32::appkit::setCurrentPort(c.rt, port);
    releaseEvent(c.rt, event);
    c.heap.free(rgn);
    c.heap.free(region);
    CGContextRestoreGState(ctx);
}
}  // namespace
// OSStatus HIViewRender(HIViewRef): the view and the views in it drawn now by their handlers, then shown.
B32_THUNK(_HIViewRender) {
    CControl *control = controlOf(c.args.ptr());
    if (!control) return c.ret(uint32_t(kControlNotFound));
    if (control->window) {
        drawWindowRect(c, control->window, contentRectOf(control));
        showWindowPixels(c.rt, control->window);
    }
    c.ret(0);
}
// OSErr GetRootControl(WindowRef, ControlRef *): the root view, as HIViewGetRoot.
B32_THUNK(_GetRootControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!w) return c.ret(uint32_t(kControlNotFound));
    if (out) c.mem.write<uint32_t>(out, rootViewOf(c, w)->handle);
    c.ret(0);
}
namespace {
std::vector<CControl *> subControls(CControl *parent) {
    std::vector<CControl *> out;
    if (!parent->window) return out;
    __block std::vector<NSView *> children;
    NSView *view = parent->view;
    runOnMainThread(^{
        for (NSView *child in view.subviews) children.push_back(child);
    });
    for (NSView *child : children)
        for (CControl *control : parent->window->controls)
            if (control->view == child && control != parent) out.push_back(control);
    return out;
}
}  // namespace
// OSErr CountSubControls(ControlRef, UInt16 *), GetIndexedSubControl(ControlRef, UInt16 index (from 1), ControlRef *).
B32_THUNK(_CountSubControls) {
    CControl *parent = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!parent) return c.ret(uint32_t(kControlNotFound));
    if (out) c.mem.write<uint16_t>(out, uint16_t(subControls(parent).size()));
    c.ret(0);
}
B32_THUNK(_GetIndexedSubControl) {
    CControl *parent = controlOf(c.args.ptr());
    uint16_t index = uint16_t(c.args.u32());
    GuestAddr out = c.args.ptr();
    if (!parent) return c.ret(uint32_t(kControlNotFound));
    std::vector<CControl *> children = subControls(parent);
    if (index < 1 || index > children.size()) {
        if (out) c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(kControlNotFound));
    }
    if (out) c.mem.write<uint32_t>(out, children[index - 1]->handle);
    c.ret(0);
}
// OSStatus SetThemeWindowBackground(WindowRef, ThemeBrush, Boolean): the window's own background stays.
// A dialog's, sheet's or drawer's brush (1 to 8 and 48 to 51, Appearance.h) gives a compositing window today's dialog color, as
// GetThemeBrushAsColor's answer for them is now white. Copper's wizard has text boxes with no border, which did not show on
// white.
B32_THUNK(_SetThemeWindowBackground) {
    CWindow *w = windowOf(c.args.ptr());
    const int brush = int16_t(c.args.u32());
    const bool now = c.args.u32() & 0xff;
    if (!w) return c.ret(0);
    w->themeBackground = true;
    if (w->compositing && ((brush >= 1 && brush <= 8) || (brush >= 48 && brush <= 51))) {
        __block uint32_t color = 0xFFFFFF;
        runOnMainThread(^{
            [w->window.effectiveAppearance performAsCurrentDrawingAppearance:^{
                NSColor *rgb = [NSColor.windowBackgroundColor colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
                if (rgb) color = uint32_t(lround(rgb.redComponent * 255)) << 16 | uint32_t(lround(rgb.greenComponent * 255)) << 8 | uint32_t(lround(rgb.blueComponent * 255));
            }];
        });
        w->contentColor = color;
        if (now && w->window.visible) eraseWindowPixels(w), queueWindowDraw(w->handle);
    }
    c.ret(0);
}
B32_THUNK(_GetControlID) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (control) {
        c.mem.write<uint32_t>(out, control->signature);
        c.mem.write<int32_t>(out + 4, control->identifier);
    }
    c.ret(0);
}
// OSStatus SetControlID(ControlRef, const ControlID *): signature and id, as GetControlID reads them.
B32_THUNK(_SetControlID) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr in = c.args.ptr();
    if (control && in) {
        control->signature = c.mem.read<uint32_t>(in);
        control->identifier = c.mem.read<int32_t>(in + 4);
    }
    c.ret(control ? 0 : uint32_t(-30584));  // errUnknownControl
}
B32_THUNK(_GetControlCommandID) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, control ? control->command : b32::appkit::classicControlCommand(handle));
    c.ret(0);
}
// OSStatus SetControlCommandID(ControlRef, UInt32)
B32_THUNK(_SetControlCommandID) {
    GuestAddr handle = c.args.ptr();
    uint32_t command = c.args.u32();
    if (CControl *control = controlOf(handle)) control->command = command;
    else b32::appkit::classicSetControlCommand(handle, command);
    c.ret(0);
}
// OSStatus GetControlRegion(ControlRef, ControlPartCode, RgnHandle): the control's rect, whatever the part. In a
// compositing window the rect is in the view's coordinates, its top left at 0,0; elsewhere it is the frame in
// the port. Qt 4 adds the view's place in the window to the region and subtracts it again when it clips to it, so a
// frame there clipped every view by its offset in its parent (Kakuro Nichiyou's logo).
// The content (kControlContentMetaPart, -2) of a tab control is the part under its tabs, where wxWidgets puts a notebook's page.
B32_THUNK(_GetControlRegion) {
    GuestAddr handle = c.args.ptr();
    const int part = int16_t(c.args.u32());
    GuestAddr region = c.args.ptr();
    int top = 0, left = 0, bottom = 0, right = 0;
    if (CControl *control = controlOf(handle)) {
        NSRect f = ((NSView *)control->view).frame;
        if (control->window && control->window->compositing) f.origin = NSZeroPoint;
        if (part == -2 && [control->view isKindOfClass:B32CarbonTabs.class] && f.size.height > 30)
            f = NSMakeRect(f.origin.x + 4, f.origin.y + 26, f.size.width - 8, f.size.height - 30);
        top = int(f.origin.y), left = int(f.origin.x), bottom = int(NSMaxY(f)), right = int(NSMaxX(f));
    } else if (!b32::appkit::classicControlRect(c, handle, top, left, bottom, right)) {
        return c.ret(uint32_t(-30599));  // controlHandleInvalidErr
    }
    if (region) writeRectRegion(c.mem, region, top, left, bottom, right);
    c.ret(0);
}
B32_THUNK(_GetControlOwner) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    c.ret(control ? (control->window ? control->window->handle : 0) : b32::appkit::classicControlOwner(c, handle));
}
// void SetControlViewSize(ControlRef, SInt32) and SInt32 GetControlViewSize(ControlRef): a scroll bar's visible
// span, for the length of its thumb.
B32_THUNK(_SetControlViewSize) {
    GuestAddr handle = c.args.ptr();
    const int32_t size = controlViewSizes[handle] = c.args.i32();
    CControl *control = controlOf(handle);
    if (!control) b32::appkit::classicSetControlViewSize(c, handle, size);
    else if (control->kind == Kind::ScrollBar) placeThumb(control);
}
B32_THUNK(_GetControlViewSize) {
    auto it = controlViewSizes.find(c.args.ptr());
    c.ret(it == controlViewSizes.end() ? 0 : uint32_t(it->second));
}
B32_THUNK(_GetControlValue) {
    getValue(c); 
}
B32_THUNK(_GetControl32BitValue) { getValue(c); }
B32_THUNK(_SetControlValue) {
    setValue(c); 
}
B32_THUNK(_SetControl32BitValue) { setValue(c); }
B32_THUNK(_GetControlMinimum) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    c.ret(control ? uint32_t(control->minimum) : uint32_t(b32::appkit::classicControlValue(c, handle, 1)));
}
B32_THUNK(_GetControlMaximum) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    c.ret(control ? uint32_t(control->maximum) : uint32_t(b32::appkit::classicControlValue(c, handle, 2)));
}
B32_THUNK(_SetControlMinimum) {
    setMinimum(c); 
}
B32_THUNK(_SetControlMaximum) {
    setMaximum(c); 
}
// The 32-bit minimum and maximum, as the 16-bit calls.
B32_THUNK(_GetControl32BitMinimum) { thunk__GetControlMinimum(c); }
B32_THUNK(_GetControl32BitMaximum) { thunk__GetControlMaximum(c); }
B32_THUNK(_SetControl32BitMinimum) { setMinimum(c); }
B32_THUNK(_SetControl32BitMaximum) { setMaximum(c); }
B32_THUNK(_ActivateControl) {
    GuestAddr handle = c.args.ptr();
    if (!controlOf(handle) && b32::appkit::classicIsControl(handle)) {
        if (b32::appkit::classicControlHilite(c, handle) == 255) {
            b32::appkit::classicSetControlHilite(c, handle, 0);
            b32::appkit::classicDrawControl(c, handle);
        }
        return c.ret(0);
    }
    if (CControl *control = controlOf(handle))
        if ([control->view respondsToSelector:@selector(setEnabled:)]) [(NSControl *)control->view setEnabled:YES];
    c.ret(0);
}
B32_THUNK(_DeactivateControl) {
    GuestAddr handle = c.args.ptr();
    if (!controlOf(handle) && b32::appkit::classicIsControl(handle)) {
        if (b32::appkit::classicControlHilite(c, handle) != 255) {
            b32::appkit::classicSetControlHilite(c, handle, 255);
            b32::appkit::classicDrawControl(c, handle);
        }
        return c.ret(0);
    }
    if (CControl *control = controlOf(handle))
        if ([control->view respondsToSelector:@selector(setEnabled:)]) [(NSControl *)control->view setEnabled:NO];
    c.ret(0);
}
B32_THUNK(_IsControlActive) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    if (!control && b32::appkit::classicIsControl(handle)) return c.ret(b32::appkit::classicControlHilite(c, handle) != 255 ? 1 : 0);
    c.ret(!control || ![control->view respondsToSelector:@selector(isEnabled)] || [(NSControl *)control->view isEnabled]);
}
// OSStatus EnableControl(ControlRef), DisableControl(ControlRef); Boolean IsControlEnabled(ControlRef): as
// Activate, Deactivate and IsControlActive here.
// OSErr SetTabEnabled(ControlRef, SInt16 tab, Boolean): one tab of a tab control, numbered from 1 (wxWidgets' notebooks: pgAdmin's server dialog).
B32_THUNK(_SetTabEnabled) {
    CControl *control = controlOf(c.args.ptr());
    const int tab = int16_t(c.args.u32());
    const bool enabled = c.args.u32() & 0xFF;
    NSSegmentedControl *tabs = control && control->kind == Kind::Tabs ? tabsOf(control) : nil;
    if (!tabs) return c.ret(uint32_t(-50));
    runOnMainThread(^{
        if (tab >= 1 && tab <= tabs.segmentCount) [tabs setEnabled:enabled forSegment:tab - 1];
    });
    c.ret(0);
}
B32_THUNK(_EnableControl) { thunk__ActivateControl(c); }
B32_THUNK(_DisableControl) { thunk__DeactivateControl(c); }
B32_THUNK(_IsControlEnabled) { thunk__IsControlActive(c); }
B32_THUNK(_ShowControl) {
    GuestAddr handle = c.args.ptr();
    if (CControl *control = controlOf(handle)) runOnMainThread(^{ changeAndDraw(control, ^{ ((NSView *)control->view).hidden = NO, control->label.hidden = NO; }); });
    else b32::appkit::classicSetControlVisible(c, handle, true);
}
B32_THUNK(_HideControl) {
    GuestAddr handle = c.args.ptr();
    if (CControl *control = controlOf(handle)) runOnMainThread(^{ changeAndDraw(control, ^{ ((NSView *)control->view).hidden = YES, control->label.hidden = YES; }); });
    else b32::appkit::classicSetControlVisible(c, handle, false);
}
// Boolean IsControlVisible(ControlRef)
B32_THUNK(_IsControlVisible) {
    GuestAddr handle = c.args.ptr();
    // Its effective visibility, its parents' included (Controls.h).
    if (CControl *control = controlOf(handle)) return c.ret(((NSView *)control->view).hiddenOrHasHiddenAncestor ? 0 : 1);
    c.ret(b32::appkit::classicControlVisible(c, handle) ? 1 : 0);
}
namespace {
// The control is off its window and its handle names nothing any more. Its view is hidden, not released: an action of
// that view can still be on its way.
void disposeControl(Call &c, GuestAddr handle) {
    if (CControl *control = controlOf(handle)) {
        if (CWindow *w = control->window) std::erase(w->controls, control);
        controlByView.erase(control->view);
        controls.erase(handle);
        fontStyles.erase(handle);
        runOnMainThread(^{ ((NSView *)control->view).hidden = YES, control->label.hidden = YES; });
        return;
    }
    if (!b32::appkit::classicIsControl(handle)) return;
    b32::appkit::classicDisposeControl(c, handle);
    definedControlTargets.erase(handle);
}
}  // namespace
B32_THUNK(_DisposeControl) { disposeControl(c, c.args.ptr()); }
// void KillControls(WindowRef) (Controls.h): every control of the window disposed (Addition's Go button).
B32_THUNK(_KillControls) {
    GuestAddr window = c.args.ptr();
    CWindow *w = windowOf(window);
    if (!w) return;
    std::vector<GuestAddr> handles;
    for (CControl *control : w->controls) handles.push_back(control->handle);
    for (GuestAddr handle : handles) disposeControl(c, handle);
    for (GuestAddr h : b32::appkit::classicWindowControls(c, window)) disposeControl(c, h);
}
B32_THUNK(_Draw1Control) {
    GuestAddr handle = c.args.ptr();
    if (!controlOf(handle)) b32::appkit::classicDrawControl(c, handle);
}
// void DrawControlInCurrentPort(ControlRef): as Draw1Control, the control's port being the current one here.
B32_THUNK(_DrawControlInCurrentPort) { thunk__Draw1Control(c); }
B32_THUNK(_SetControlAction) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    GuestAddr action = c.args.ptr();
    if (control) control->action = action;
    else b32::appkit::classicSetControlAction(c, handle, action);
}
// The calls below take a control that is a ControlRecord too (CreateCustomControl's, classicui.mm's NewControl).
B32_THUNK(_GetControlBounds) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    GuestAddr out = c.args.ptr();
    int top, left, bottom, right;
    if (control) {
        // From the window's corner, unless the window is compositing: then from the holding view's.
        NSView *view = (NSView *)control->view;
        const bool within = control->window && !control->window->compositing && view.superview && view.superview != control->window->content &&
                            [view isDescendantOf:control->window->content];
        writeRect(c, out, within ? [view.superview convertRect:view.frame toView:control->window->content] : view.frame);
    }
    else if (out && b32::appkit::classicControlRect(c, handle, top, left, bottom, right)) {
        const int16_t fields[4] = {int16_t(top), int16_t(left), int16_t(bottom), int16_t(right)};
        c.mem.writeArray<int16_t>(out, fields, 4);
    }
    c.ret(out);
}
// void SetControlBounds(ControlRef, const Rect *): the control's frame, as GetControlBounds reads it (Iconographer).
B32_THUNK(_SetControlBounds) {
    GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    GuestAddr rect = c.args.ptr();
    if (control && rect) {
        // With kEventControlBoundsChanged after it, as HIViewSetFrame has: Pitch Perfect places its strings from that event.
        const NSRect frame = readRect(c, rect);
        __block NSRect before = NSZeroRect;
        runOnMainThread(^{ changeAndDraw(control, ^{ before = ((NSView *)control->view).frame, ((NSView *)control->view).frame = frame; }); });
        if (!NSEqualRects(before, frame)) sendControlBoundsChanged(control, before, frame);
    }
    else if (rect && b32::appkit::classicIsControl(handle))
        b32::appkit::classicSetControlRect(c, handle, c.mem.read<int16_t>(rect), c.mem.read<int16_t>(rect + 2), c.mem.read<int16_t>(rect + 4),
                                           c.mem.read<int16_t>(rect + 6));
}
// OSErr SetControlFontStyle(ControlRef, const ControlFontStyleRec *): as SetControlData's kControlFontStyleTag.
namespace { void applyFontStyle(Call &c, CControl *control, GuestAddr rec); }
B32_THUNK(_SetControlFontStyle) {
    CControl *control = controlOf(c.args.ptr());
    applyFontStyle(c, control, c.args.ptr());
    c.ret(0);
}
B32_THUNK(_GetControlPopupMenuHandle) {
    const GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    c.ret(control && control->menu ? control->menu->handle : control ? 0 : b32::appkit::classicControlMenu(c, handle));
}
#define B32_IDENTITY_UPP(symbol) B32_THUNK(symbol) { c.ret(c.args.ptr()); }
B32_IDENTITY_UPP(_NewControlActionUPP)
B32_IDENTITY_UPP(_NewATSCubicMoveToUPP)
B32_IDENTITY_UPP(_NewATSCubicLineToUPP)
B32_IDENTITY_UPP(_NewATSCubicCurveToUPP)
B32_IDENTITY_UPP(_NewATSCubicClosePathUPP)
B32_IDENTITY_UPP(_NewSICompletionUPP)
B32_IDENTITY_UPP(_NewIOCompletionUPP)
B32_IDENTITY_UPP(_NewOTNotifyUPP)
B32_IDENTITY_UPP(_NewThreadSwitchUPP)
B32_IDENTITY_UPP(_NewControlUserPaneDrawUPP)
B32_IDENTITY_UPP(_NewEventHandlerUPP)
B32_IDENTITY_UPP(_NewWindowDefUPP)
B32_IDENTITY_UPP(_NewAEEventHandlerUPP)
B32_IDENTITY_UPP(_NewAEIdleUPP)
B32_IDENTITY_UPP(_NewControlUserPaneKeyDownUPP)
B32_IDENTITY_UPP(_NewControlUserPaneFocusUPP)
B32_IDENTITY_UPP(_NewControlUserPaneHitTestUPP)
B32_IDENTITY_UPP(_NewControlUserPaneIdleUPP)
B32_IDENTITY_UPP(_NewControlUserPaneTrackingUPP)
B32_IDENTITY_UPP(_NewNavPreviewUPP)
B32_IDENTITY_UPP(_NewNavObjectFilterUPP)  // Python 2.6's Carbon module (Ren'Py games)  // Python 2.6's _AE module makes one on import (Ren'Py games)
B32_IDENTITY_UPP(_NewDataBrowserItemDataUPP)
B32_IDENTITY_UPP(_NewDataBrowserItemNotificationUPP)
B32_IDENTITY_UPP(_NewDataBrowserDrawItemUPP)
B32_IDENTITY_UPP(_NewDeviceLoopDrawingUPP)
B32_IDENTITY_UPP(_NewDragReceiveHandlerUPP)
B32_IDENTITY_UPP(_NewDragTrackingHandlerUPP)
B32_IDENTITY_UPP(_NewDragSendDataUPP)
B32_IDENTITY_UPP(_NewDragInputUPP)
B32_IDENTITY_UPP(_NewDragDrawingUPP)
B32_IDENTITY_UPP(_NewGrowZoneUPP)
B32_IDENTITY_UPP(_NewIconActionUPP)
B32_IDENTITY_UPP(_NewNavEventUPP)
B32_IDENTITY_UPP(_NewEventLoopTimerUPP)
B32_IDENTITY_UPP(_NewEventLoopIdleTimerUPP)
B32_THUNK(_DisposeControlActionUPP) {}
B32_THUNK(_DisposeATSCubicMoveToUPP) {}
B32_THUNK(_DisposeATSCubicLineToUPP) {}
B32_THUNK(_DisposeATSCubicCurveToUPP) {}
B32_THUNK(_DisposeATSCubicClosePathUPP) {}
B32_THUNK(_DisposeControlUserPaneDrawUPP) {}
B32_THUNK(_DisposeEventHandlerUPP) {}
B32_THUNK(_DisposeDeviceLoopDrawingUPP) {}
B32_THUNK(_DisposeEventLoopTimerUPP) {}
B32_THUNK(_DisposeEventLoopIdleTimerUPP) {}
// The rest of the identity UPPs' Dispose calls: nothing was made (Subway Scramble's projector disposes of its
// window definition's as it quits).
B32_THUNK(_DisposeSICompletionUPP) {}
B32_THUNK(_DisposeIOCompletionUPP) {}
B32_THUNK(_DisposeOTNotifyUPP) {}
B32_THUNK(_DisposeWindowDefUPP) {}
B32_THUNK(_DisposeAEEventHandlerUPP) {}
B32_THUNK(_DisposeDataBrowserItemDataUPP) {}
B32_THUNK(_DisposeDataBrowserItemNotificationUPP) {}
B32_THUNK(_DisposeDataBrowserDrawItemUPP) {}
B32_THUNK(_DisposeDragReceiveHandlerUPP) {}
B32_THUNK(_DisposeDragTrackingHandlerUPP) {}
B32_THUNK(_DisposeDragSendDataUPP) {}
B32_THUNK(_DisposeDragInputUPP) {}
B32_THUNK(_DisposeDragDrawingUPP) {}
B32_THUNK(_DisposeGrowZoneUPP) {}
B32_THUNK(_DisposeIconActionUPP) {}
B32_THUNK(_DisposeNavEventUPP) {}

// OSErr SetControlData(control, part, tag, size, const void *data)
namespace {
// A ControlFontStyleRec (Controls.h: flags, font, size, style, mode and just as SInt16s, then foreColor and backColor)
// on a text field: the font, face, size, color and justification that its flags name. Other controls keep the
// system font.
void applyFontStyle(Call &c, CControl *control, GuestAddr rec) {
    if (control && rec) {
        std::vector<uint8_t> bytes(24);
        for (uint32_t i = 0; i < 24; i++) bytes[i] = c.mem.read<uint8_t>(rec + i);
        fontStyles[control->handle] = bytes;
    }
    if (!control || !rec || ![control->view isKindOfClass:[NSTextField class]]) return;
    auto word = [&](uint32_t at) { return c.mem.read<int16_t>(rec + at); };
    const int flags = uint16_t(word(0));
    constexpr int kUseFont = 0x1, kUseFace = 0x2, kUseSize = 0x4, kUseForeColor = 0x8, kUseJust = 0x40;
    NSTextField *field = (NSTextField *)control->view;
    NSFont *font = nil;
    if ((flags & kUseSize) && word(4) > 0) {
        CTFontRef made = b32::appkit::copyQuickDrawFont((flags & kUseFont) ? word(2) : 0, word(4), (flags & kUseFace) ? word(6) : 0);
        font = [(NSFont *)made autorelease];
    }
    NSColor *color = (flags & kUseForeColor) ? [NSColor colorWithSRGBRed:uint16_t(word(12)) / 65535.0 green:uint16_t(word(14)) / 65535.0
                                                                    blue:uint16_t(word(16)) / 65535.0 alpha:1] : nil;
    if (getenv("B32_TRACE_WINDOWS"))
        log("applyFontStyle(0x%08x): flags 0x%x font %d size %d style %d mode %d just %d color %04x %04x %04x back %04x %04x %04x", control->handle, flags, word(2), word(4),
            word(6), word(8), word(10), uint16_t(word(12)), uint16_t(word(14)), uint16_t(word(16)), uint16_t(word(18)), uint16_t(word(20)), uint16_t(word(22)));
    const int just = word(10);  // teJustLeft 0, teJustCenter 1, teJustRight -1, teFlushLeft -2 (TextEdit.h)
    runOnMainThread(^{
        if (font) field.font = font;
        if (color) field.textColor = color;
        if (flags & kUseJust)
            field.alignment = just == 1 ? NSTextAlignmentCenter : just == -1 ? NSTextAlignmentRight : NSTextAlignmentLeft;
    });
}
}  // namespace
// A ControlButtonContentInfo { ControlContentType (short), then a resource's ID or a handle } on a button: a color icon by
// its ID (kControlContentCIconRes, 2) or handle (130), or a CGImage (134). Others leave its title alone. Audio Overload's
// Play, Stop and the rest are six 'cicn' buttons with no titles.
namespace {
NSImage *contentPicture(Call &c, GuestAddr info, NSSize room) {
    if (!info) return nil;
    const int type = c.mem.read<int16_t>(info);
    NSImage *picture = nil;
    if (type == 2 || type == 130) {
        GuestAddr icon = type == 130 ? c.mem.read<uint32_t>(info + 2)
                                     : GuestAddr(c.cpu.call(c.rt.thunks().stubFor("_GetCIcon"), {uint32_t(c.mem.read<uint16_t>(info + 2))}));
        picture = b32::appkit::iconPicture(c, icon);
        if (type == 2 && icon) c.cpu.call(c.rt.thunks().stubFor("_DisposeCIcon"), {icon});
    } else if (type == 134) {
        id image = bridge(c).toHost(c.mem.read<uint32_t>(info + 2));
        if (image && CFGetTypeID((__bridge CFTypeRef)image) == CGImageGetTypeID())
            picture = [[[NSImage alloc] initWithCGImage:(__bridge CGImageRef)image size:NSZeroSize] autorelease];
    }
    if (type == 132)  // kControlContentIconRef: as large as the button lets it be, up to the size the icon has
        picture = b32::appkit::iconImageSized(c.mem.read<uint32_t>(info + 2), std::clamp<double>(std::min(room.width, room.height) - 6, 12, 48));
    return picture;
}
void setButtonContent(Call &c, CControl *control, GuestAddr info) {
    if (!control || !info || ![control->view isKindOfClass:NSButton.class]) return;
    NSButton *button = (NSButton *)control->view;
    NSImage *picture = contentPicture(c, info, button.frame.size);
    if (!picture) return;
    runOnMainThread(^{
        button.image = picture;
        button.imageScaling = NSImageScaleProportionallyDown;
        button.imagePosition = button.title.length ? NSImageLeft : NSImageOnly;
        fitBevelTitle(button);
    });
}
}  // namespace
// GetControlData (kEventControlGetData, 104) or SetControlData (103) on a view of the program's class: the class's handler has the
// part, the tag, the buffer and its size (CarbonEvents.h). False when no handler answers. DiskCatalogMaker's views give their
// C++ objects back for the tag 'hioi'.
namespace {
bool controlDataEvent(Call &c, CControl *control, uint32_t kind, int16_t part, uint32_t tag, uint32_t size, GuestAddr buffer, uint32_t &moved,
                      int32_t &status) {
    if (!control || !control->ownClass || !control->target) return false;
    GuestAddr event = makeEvent(c.rt, kClassControl, kind);
    setParam<uint32_t>(event, kDirectObject, control->handle);
    setParam<int16_t>(event, fourCC("cprt"), part);
    setParam<uint32_t>(event, fourCC("cdtg"), tag);
    setParam<uint32_t>(event, fourCC("cdbf"), buffer);
    setParam<uint32_t>(event, fourCC("cdbs"), size);
    status = dispatchTo(event, control->target, false);
    moved = size;
    if (auto it = events.find(event); it != events.end())
        if (auto &bytes = it->second->params[fourCC("cdbs")]; bytes.size() >= 4) {
            uint32_t value;
            std::memcpy(&value, bytes.data(), 4);
            moved = GuestMemory::inGuestOrder(value);
        }
    releaseEvent(c.rt, event);
    return status != kEventNotHandled;
}
// A password field's text by its own tags, kControlEditTextPasswordTag ('pass') and kControlEditTextPasswordCFStringTag ('pwcf'), is the text of the field here. Without them
// Meo found no password in the fields that had one.
static uint32_t plainTextTag(uint32_t tag) { return tag == fourCC("pass") ? fourCC("text") : tag == fourCC("pwcf") ? fourCC("cfst") : tag; }
}  // namespace
B32_THUNK(_SetControlData) {
    const GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    int part = int16_t(c.args.u32());
    uint32_t tag = c.args.u32();
    uint32_t size = c.args.u32();
    GuestAddr data = c.args.ptr();
    uint32_t moved = 0;
    int32_t status = 0;
    if (!control && b32::appkit::classicControlMenuData(c, handle, tag, data, size, true)) return c.ret(0);
    if (controlDataEvent(c, control, 103, int16_t(part), tag, size, data, moved, status)) return c.ret(uint32_t(status));
    // A button's picture (kControlContentTag, 'cont').
    if (control && tag == fourCC("cont") && data && size >= 6) setButtonContent(c, control, data);
    // A tab's name (kControlTabInfoTag, 'tabi'), the tab the part code: a ControlTabInfoRec (version 0, a Str255 at
    // 4) or ControlTabInfoRecV1 (version 1, a CFStringRef at 4).
    if (control && control->kind == Kind::Tabs && tag == fourCC("tabi") && data && size >= 8) {
        NSSegmentedControl *tabs = tabsOf(control);
        NSString *name = nil;
        if (c.mem.read<int16_t>(data) == 1) name = (NSString *)bridge(c).toHost(c.mem.read<uint32_t>(data + 4));
        else name = [[[NSString alloc] initWithBytes:c.mem.ptr<char>(data + 5) length:c.mem.read<uint8_t>(data + 4)
                                            encoding:NSMacOSRomanStringEncoding] autorelease];
        if ([name isKindOfClass:[NSString class]] && part >= 1) {
            runOnMainThread(^{
                if (part <= tabs.segmentCount) [tabs setLabel:name forSegment:part - 1];
            });
            layoutTabs(control);
        }
    }
    constexpr uint32_t kCFStringTag = fourCC("cfst"), kTextTag = fourCC("text"), kUserPaneDraw = fourCC("draw");
    // A text field's text, or an HITextView's, as GetControlData gives it (the summary of settings in JES Extensifier's drawer).
    if (control && ([control->view isKindOfClass:[NSTextField class]] || [control->view isKindOfClass:[NSTextView class]])) {
        NSString *text = nil;
        if (plainTextTag(tag) == kCFStringTag) text = bridge(c).toHost(c.mem.read<uint32_t>(data));
        else if (plainTextTag(tag) == kTextTag) text = [[[NSString alloc] initWithBytes:c.mem.ptr<char>(data) length:size encoding:NSMacOSRomanStringEncoding] autorelease];
        id view = control->view;
        if (text && [view isKindOfClass:[NSTextField class]]) ((NSTextField *)view).stringValue = text;
        else if (text) runOnMainThread(^{ ((NSTextView *)view).string = text; });
    }
    if (control && data && tag == fourCC("date") && size >= 28 && [control->view isKindOfClass:NSDatePicker.class])
        if (NSDate *date = readLongDate(c, data)) runOnMainThread(^{ ((NSDatePicker *)control->view).dateValue = date; });
    // kControlFontStyleTag (Addition's box for the player's name).
    if (tag == fourCC("font") && data && size >= 24) applyFontStyle(c, control, data);
    // A user pane's drawing procedure, called as the window is shown (DrawUserPanes).
    if (control && tag == kUserPaneDraw && size >= 4) control->drawProc = c.mem.read<uint32_t>(data);
    // A popup button's menu, by handle (kControlPopupButtonMenuHandleTag, 'mhan', and the owned menu, 'omrf') or by
    // ID ('mnid', an SInt16; HIPopupButton.h). wxWidgets 2.8 makes a popup with no menu and gives it its own menu this
    // way, filling the menu afterwards: its popups were empty (Bug Defender, TinyTumblers Editor).
    constexpr uint32_t kMenuHandleTag = fourCC("mhan"), kOwnedMenuTag = fourCC("omrf"), kMenuIDTag = fourCC("mnid");
    if (control && control->kind == Kind::Popup && data && (tag == kMenuHandleTag || tag == kOwnedMenuTag || tag == kMenuIDTag)) {
        CMenu *menu = nullptr;
        if (tag == kMenuIDTag && size >= 2) {
            auto found = menusById.find(c.mem.read<int16_t>(data));
            if (found != menusById.end()) menu = menuOf(found->second);
        } else if (size >= 4) {
            menu = menuOf(c.mem.read<uint32_t>(data));
        }
        if (menu) {
            control->menu = menu;
            NSPopUpButton *popup = (NSPopUpButton *)control->view;
            NSMenu *items = menu->menu;
            runOnMainThread(^{
                popup.menu = items;
                for (NSMenuItem *item in items.itemArray) item.target = nil, item.action = nil;
            });
        }
    }
    c.ret(0);
}
// OSErr GetControlData(control, part, tag, size, void *out, Size *actual)
// OSStatus CopyControlTitleAsCFString(ControlRef, CFStringRef *): a view's title, or a control record's (Mac Roman,
// the Pascal string at 40).
B32_THUNK(_CopyControlTitleAsCFString) {
    GuestAddr handle = c.args.ptr(), out = c.args.ptr();
    NSString *title = nil;
    if (CControl *control = controlOf(handle)) {
        if ([control->view respondsToSelector:@selector(title)]) title = [control->view title];
    } else if (b32::appkit::classicIsControl(handle)) {
        GuestAddr record = c.mem.read<uint32_t>(handle);
        uint8_t length = c.mem.read<uint8_t>(record + 40);
        title = [[[NSString alloc] initWithBytes:c.mem.ptr<char>(record + 41) length:length encoding:NSMacOSRomanStringEncoding] autorelease];
    } else {
        if (out) c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(-30599));  // controlHandleInvalidErr
    }
    if (out) c.mem.write<uint32_t>(out, bridge(c).toGuest([(title ?: @"") copy]));
    c.ret(0);
}
// WindowAttributes GetAvailableWindowAttributes(WindowClass): every attribute; the ones a window here can't have are
// left out when it is made.
B32_THUNK(_GetAvailableWindowAttributes) {
    c.args.u32();
    c.ret(0xFFFFFFFFu);
}
// OSErr GetControlFeatures(ControlRef, UInt32 *): no features are reported (no embedding, focus or data tags as a
// control definition would declare them); noErr for a control made here.
B32_THUNK(_GetControlFeatures) {
    GuestAddr handle = c.args.ptr(), out = c.args.ptr();
    CControl *control = controlOf(handle);
    bool known = control || b32::appkit::classicIsControl(handle);
    // wxWidgets gives a control the keyboard only with kControlSupportsFocus (4) or kControlGetsFocusOnClick (256) here, and nothing could be typed in Editra without them.
    uint32_t features = control ? control->features : 0;
    if (control && control->kind == Kind::EditText) features |= 1u << 2 | 1u << 6 | 1u << 8;
    if (out) c.mem.write<uint32_t>(out, features);
    c.ret(known ? 0u : uint32_t(-30599));  // controlHandleInvalidErr
}
// OSStatus DrawThemeFocusRect(const Rect *, Boolean hasFocus): the focus ring isn't drawn here.
B32_THUNK(_DrawThemeFocusRect) { c.ret(0); }
// OSStatus DrawThemeEditTextFrame(const Rect *, ThemeDrawState), DrawThemeListBoxFrame: a gray line just outside the rectangle.
// Brain Tease II's three answer fields could not be seen without it.
B32_THUNK(_DrawThemeEditTextFrame) {
    GuestAddr rect = c.args.ptr();
    b32::appkit::qdThemeFrame(c, rect, c.args.u32() == 1);  // kThemeStateActive
    c.ret(0);
}
B32_THUNK(_DrawThemeListBoxFrame) {
    GuestAddr rect = c.args.ptr();
    b32::appkit::qdThemeFrame(c, rect, c.args.u32() == 1);
    c.ret(0);
}
// OSStatus GetThemeButtonBackgroundBounds(const Rect *bounds, ThemeButtonKind, const ThemeButtonDrawInfo *, Rect *out):
// the bounds given; no button draws outside its rectangle here (Here Comes Launchman).
B32_THUNK(_GetThemeButtonBackgroundBounds) {
    GuestAddr in = c.args.ptr();
    c.args.u32(), c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (in && out) c.mem.writeArray<int16_t>(out, c.mem.readArray<int16_t>(in, 4).data(), 4);
    c.ret(0);
}
// SInt32 SendControlMessage(ControlRef, SInt16 message, void *param): no control definition procedure runs here, so
// every message (RBAppearancePak sends kControlMsgIdle, 18) is answered with 0.
B32_THUNK(_SendControlMessage) { c.ret(0); }
// OSStatus CopyThemeIdentifier(CFStringRef *): Aqua in the system's accent, blue or graphite (Appearance.h's
// kThemeAppearanceAquaBlue and AquaGraphite; Qt 4 asks: Scrabble3D, QtMutatris).
B32_THUNK(_CopyThemeIdentifier) {
    GuestAddr out = c.args.ptr();
    NSString *name = NSColor.currentControlTint == NSGraphiteControlTint ? @"com.apple.theme.appearance.aqua.graphite"
                                                                         : @"com.apple.theme.appearance.aqua.blue";
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([name copy]));
    c.ret(0);
}
// OSStatus SetControlTitleWithCFString(ControlRef, CFStringRef): the view's title, or a classic control's Pascal
// title (Mac Roman, at most 255 bytes) drawn again.
B32_THUNK(_SetControlTitleWithCFString) {
    GuestAddr handle = c.args.ptr();
    id value = bridge(c).toHost(c.args.ptr());
    NSString *title = [value isKindOfClass:NSString.class] ? value : @"";
    if (CControl *control = controlOf(handle)) {
        id view = control->view;
        if ([view respondsToSelector:@selector(setTitle:)]) runOnMainThread(^{ [view setTitle:title]; });
        else if ([view respondsToSelector:@selector(setStringValue:)] && ![view isKindOfClass:NSImageView.class]) runOnMainThread(^{ [view setStringValue:title]; });  // AppKit raises for an image's
    } else if (b32::appkit::classicIsControl(handle)) {
        NSData *bytes = [title dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES] ?: [NSData data];
        size_t length = std::min<size_t>(bytes.length, 255);
        GuestAddr record = c.mem.read<uint32_t>(handle);
        c.mem.write<uint8_t>(record + 40, uint8_t(length));
        if (length) std::memcpy(c.mem.ptr<char>(record + 41), bytes.bytes, length);
        b32::appkit::classicDrawControl(c, handle);
    } else {
        return c.ret(uint32_t(-30599));  // controlHandleInvalidErr
    }
    c.ret(0);
}
// OSStatus SetWindowDefaultButton(WindowRef, ControlRef) and SetWindowCancelButton: a push button made here answers
// Return (default) or Escape (cancel) as AppKit's key equivalent; others are accepted and do nothing.
namespace {
void setButtonKey(Call &c, NSString *key) {
    c.args.ptr();
    CControl *control = controlOf(c.args.ptr());
    if (control && [control->view isKindOfClass:NSButton.class]) {
        NSButton *button = control->view;
        runOnMainThread(^{ button.keyEquivalent = key; });
    }
    c.ret(0);
}
}  // namespace
B32_THUNK(_SetWindowDefaultButton) { setButtonKey(c, @"\r"); }
B32_THUNK(_SetWindowCancelButton) { setButtonKey(c, @"\e"); }
B32_THUNK(_GetControlData) {
    const GuestAddr handle = c.args.ptr();
    CControl *control = controlOf(handle);
    const int16_t part = int16_t(c.args.u32());
    uint32_t tag = c.args.u32();
    uint32_t size = c.args.u32();
    GuestAddr out = c.args.ptr(), actual = c.args.ptr();
    uint32_t moved = 0;
    int32_t status = 0;
    if (!control && b32::appkit::classicControlMenuData(c, handle, tag, out, size, false)) {
        if (actual) c.mem.write<uint32_t>(actual, tag == fourCC("mnid") ? 2 : 4);
        return c.ret(0);
    }
    if (controlDataEvent(c, control, 104, part, tag, size, out, moved, status)) {
        if (actual) c.mem.write<uint32_t>(actual, moved);
        return c.ret(uint32_t(status));
    }
    constexpr uint32_t kCFStringTag = fourCC("cfst"), kTextTag = fourCC("text");
    tag = plainTextTag(tag);
    // A popup button's menu (kControlPopupButtonMenuHandleTag; SetControlData above).
    if (control && control->kind == Kind::Popup && (tag == fourCC("mhan") || tag == fourCC("omrf"))) {
        if (out && size >= 4) c.mem.write<uint32_t>(out, control->menu ? control->menu->handle : 0);
        if (actual) c.mem.write<uint32_t>(actual, 4);
        return c.ret(0);
    }
    // The font style last given, or a record with no flags. The NCH programs read it, set the color and give it back, and what was left of the stack in it gave their labels
    // flags and sizes of chance.
    if (control && tag == fourCC("font")) {
        auto given = fontStyles.find(handle);
        const std::vector<uint8_t> bytes = given == fontStyles.end() ? std::vector<uint8_t>(24) : given->second;
        if (out) c.mem.copyIn(out, bytes.data(), std::min<uint32_t>(size, 24));
        if (actual) c.mem.write<uint32_t>(actual, 24);
        return c.ret(0);
    }
    if (control && tag == fourCC("date") && [control->view isKindOfClass:NSDatePicker.class]) {
        __block NSDate *date = nil;
        runOnMainThread(^{ date = [((NSDatePicker *)control->view).dateValue retain]; });
        if (out && size >= 28) writeLongDate(c, out, [date autorelease]);
        if (actual) c.mem.write<uint32_t>(actual, 28);
        return c.ret(0);
    }
    // A text field's text, or an HITextView's (Lazarus's memo asks its HITextView for kControlEditTextCFStringTag).
    __block NSString *text = nil;
    if (control) {
        id view = control->view;
        runOnMainThread(^{
            if ([view isKindOfClass:[NSTextField class]]) text = [((NSTextField *)view).stringValue copy];
            else if ([view isKindOfClass:[NSTextView class]]) text = [((NSTextView *)view).string copy];
        });
    }
    // The text asked of a control with none is errDataNotSupported (MacErrors.h), with nothing written: noErr left the
    // program's CFString unset, and Keyboard Drumset Fucking Werewolf's runner (Lazarus) then read a stack address as one.
    if (!text && (tag == kCFStringTag || tag == kTextTag)) {
        if (actual) c.mem.write<uint32_t>(actual, 0);
        return c.ret(uint32_t(-30581));
    }
    if (text && tag == kCFStringTag) {
        c.mem.write<uint32_t>(out, bridge(c).toGuest([text copy]));
        if (actual) c.mem.write<uint32_t>(actual, 4);
    } else if (text && tag == kTextTag) {
        NSData *bytes = [text dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
        uint32_t n = std::min(uint32_t(bytes.length), size);
        if (out) c.mem.copyIn(out, bytes.bytes, n);
        if (actual) c.mem.write<uint32_t>(actual, uint32_t(bytes.length));
    } else if (actual) {
        c.mem.write<uint32_t>(actual, 0);
    }
    c.ret(0);
}
// OSErr GetControlDataSize(ControlRef, ControlPartCode, ResType tag, Size *out): the size GetControlData would give.
B32_THUNK(_GetControlDataSize) {
    CControl *control = controlOf(c.args.ptr());
    c.args.u32();
    uint32_t tag = plainTextTag(c.args.u32());
    GuestAddr out = c.args.ptr();
    __block NSString *text = nil;
    id view = control ? control->view : nil;
    runOnMainThread(^{
        if ([view isKindOfClass:[NSTextField class]]) text = [[((NSTextField *)view).stringValue copy] autorelease];
        else if ([view isKindOfClass:[NSTextView class]]) text = [[((NSTextView *)view).string copy] autorelease];
    });
    uint32_t size = 0;
    if (text && tag == fourCC("cfst")) size = 4;
    if (text && tag == fourCC("text")) size = uint32_t([text dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES].length);
    if (out) c.mem.write<uint32_t>(out, size);
    c.ret(text && size ? 0 : uint32_t(-30581));  // errDataNotSupported
}
// For the Data Browser (databrowser.mm).
NSView *b32::appkit::carbonControlView(GuestAddr control) {
    CControl *found = controlOf(control);
    return found ? found->view : nil;
}
NSMenu *b32::appkit::carbonMenu(GuestAddr menu) {
    CMenu *found = menuOf(menu);
    return found ? found->menu : nil;
}
void b32::appkit::carbonOnMainThread(void (^work)(void)) { runOnMainThread(work); }
// OSStatus CreateScrollingTextBoxControl(window, bounds, contentID, autoScroll, delayBeforeScroll,
// delayBetween, ticksPerPixel, ControlRef *out)
B32_THUNK(_CreateScrollingTextBoxControl) {
    CWindow *w = windowOf(c.args.ptr());
    NSRect bounds = readRect(c, c.args.ptr());
    c.args.u32();
    c.args.u32();
    c.args.u32();
    c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (w) {
        auto *control = new CControl{};
        control->handle = newHandle(c);
        control->target = makeTarget(c, w->target);
        control->window = w;
        control->kind = Kind::Pane;
        control->view = [[B32CarbonPane alloc] initWithFrame:bounds];
        [w->content addSubview:control->view];
        controlByView[control->view] = control;
        controls[control->handle] = control;
        w->controls.push_back(control);
        c.mem.write<uint32_t>(out, control->handle);
    }
    c.ret(0);
}
// OSStatus CreateUserPaneControl(WindowRef, const Rect *, UInt32 features, ControlRef *): a pane as a nib's, drawn by
// the program through its draw procedure or the window's pixels (iXiangQi, AlterAeon).
// TestControl on a pane: the part its handler for kEventControlHitTest (3) answers, 0 with none. The point is the one the
// program gave, in the window's port or, when the window is compositing, in the view. REALbasic asks each of its controls this
// way after a click (SpeakToMe's text box).
int b32::appkit::paneHitTest(GuestAddr handle, int v, int h) {
    CControl *control = controlOf(handle);
    if (!control || control->kind != Kind::Pane || !control->target) return 0;
    GuestAddr event = makeEvent(runtime(), kClassControl, 3);
    setParam<uint32_t>(event, kDirectObject, handle);
    setPoint(event, kMouseLocationParam, h, v);
    setParam<uint32_t>(event, kWindowRefParam, control->window ? control->window->handle : 0);
    int16_t part = 0;
    if (dispatchTo(event, control->target, false) != kEventNotHandled)
        if (auto &bytes = events[event]->params[fourCC("cprt")]; bytes.size() >= 2) {
            std::memcpy(&part, bytes.data(), 2);
            part = int16_t(GuestMemory::inGuestOrder(part));
        }
    releaseEvent(runtime(), event);
    return part;
}
B32_THUNK(_CreateUserPaneControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    const uint32_t features = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    if (!rect) return c.ret(uint32_t(-50));
    NSRect bounds = readRect(c, rect);
    // With no window the pane is in none until HIViewAddSubview puts it in one (DiskCatalogMaker's split view).
    auto *control = new CControl{};
    control->handle = newHandle(c);
    control->target = makeTarget(c, w ? w->target : 0);
    control->window = w;
    control->kind = Kind::Pane;
    control->features = features;
    __block NSView *view = nil;
    runOnMainThread(^{
        view = [[B32CarbonUserPane alloc] initWithFrame:bounds];
        if (w) [w->content addSubview:view];
    });
    control->view = view;
    controlByView[control->view] = control;
    controls[control->handle] = control;
    if (w) w->controls.push_back(control);
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
// OSStatus ClearKeyboardFocus(WindowRef) / AdvanceKeyboardFocus(WindowRef): to the window itself,
// or on to the next control that takes the keyboard.
B32_THUNK(_ClearKeyboardFocus) {
    if (CWindow *w = windowOf(c.args.ptr())) [w->window makeFirstResponder:w->content];
    c.ret(0);
}
B32_THUNK(_AdvanceKeyboardFocus) {
    if (CWindow *w = windowOf(c.args.ptr())) [w->window selectNextKeyView:nil];
    c.ret(0);
}
// Boolean HIViewIsCompositingEnabled(HIViewRef): the window's compositing attribute, which all its views follow here.
B32_THUNK(_HIViewIsCompositingEnabled) {
    CControl *control = controlOf(c.args.ptr());
    c.ret(control && control->window && control->window->compositing ? 1 : 0);
}
namespace {
// The control's view inside the container's, where it is on the screen, and its events' next target the container's. Main thread.
void viewTree(CControl *control, std::vector<CControl *> &out);
void embedIn(CControl *control, CControl *container) {
    NSView *view = (NSView *)control->view, *into = (NSView *)container->view;
    if (!view || !into || view.superview == into || [into isDescendantOf:view]) return;
    const NSRect frame = view.superview ? [view.superview convertRect:view.frame toView:into] : view.frame;
    [view retain];
    [view removeFromSuperview];
    [into addSubview:view];
    view.frame = frame;
    [view release];
    if (auto it = targets.find(control->target); it != targets.end()) it->second->parent = container->target;
    // A view made for no window (HITextViewCreate) is in its container's window from here on, with the views inside it: GetControlOwner answered 0 for Twine's text
    // fields, and wxWidgets then set the keyboard focus of no window.
    if (!container->window || control->window == container->window) return;
    std::vector<CControl *> moved;
    viewTree(control, moved);
    for (CControl *v : moved) {
        if (v->window == container->window) continue;
        if (v->window) std::erase(v->window->controls, v);
        container->window->controls.push_back(v);
        v->window = container->window;
    }
}
}  // namespace
// OSErr EmbedControl(ControlRef, ControlRef container): a radio group takes the control into its view, and in a compositing window a pane does. Elsewhere the controls are drawn
// right as they are, beside each other in the window. wxWidgets 2.8 embeds a toolbar's tools in a pane that it hides when the window has a toolbar (Editra showed both).
@class B32RadioGroup;
namespace {
// A button embedded in a radio group. The group's value is the number of its button that is on, its maximum how many it has, and it
// switches them itself and is what a click hits (ControlDefinitions.h, "Radio Group").
void joinRadioGroup(CControl *button, CControl *group) {
    runOnMainThread(^{ ((NSButton *)button->view).action = @selector(radioFired:); });
    group->minimum = 0, group->maximum++;
    applyValue(group);
}
}  // namespace
B32_THUNK(_EmbedControl) {
    CControl *control = controlOf(c.args.ptr()), *container = controlOf(c.args.ptr());
    if (control && container && container->kind == Kind::RadioGroup && control->kind == Kind::CheckBox) {
        NSView *view = (NSView *)control->view, *group = (NSView *)container->view;
        runOnMainThread(^{
            NSRect frame = [view.superview convertRect:view.frame toView:group];
            [group addSubview:view];
            view.frame = frame;
        });
        joinRadioGroup(control, container);
    } else if (control && container && control != container && container->window && container->window->compositing &&
               [(id)container->view isKindOfClass:B32CarbonPane.class]) {
        runOnMainThread(^{ embedIn(control, container); });
    } else if (control && container && control != container && !control->window && container->window && control->view) {
        // A view made for no window, in a window that is not compositing or in a container that is no pane: it goes in the window, at the
        // place its bounds have there (Panorama Maker 5's folder list).
        CWindow *w = container->window;
        runOnMainThread(^{
            NSView *view = (NSView *)control->view;
            if (view.superview) return;
            if (w->compositing && container->view && (NSView *)container->view != (NSView *)w->content)
                view.frame = [(NSView *)container->view convertRect:view.frame toView:w->content];
            [w->content addSubview:view];
        });
        if (auto it = targets.find(control->target); it != targets.end()) it->second->parent = container->target;
        control->window = w;
        w->controls.push_back(control);
    }
    c.ret(0);
}
// OSErr AutoEmbedControl(ControlRef, WindowRef): the control goes in the deepest pane or group that it fits in (Controls.h), the
// last made of those at one place, and stays where it is on the screen. Only in a compositing window: in others a control's
// bounds count from the window, and the flat list draws right. NCH's programs make each page of a wizard as a pane, fill it so
// and show or hide the panes alone (Copper showed its four pages at the same time).
B32_THUNK(_AutoEmbedControl) {
    CControl *control = controlOf(c.args.ptr());
    CWindow *w = windowOf(c.args.ptr());
    if (!control || !w) return c.ret(uint32_t(kControlNotFound));
    if (!w->compositing || !control->view) return c.ret(0);
    NSView *view = control->view, *content = w->content;
    // One in no window yet (an HIScrollViewCreate's) joins this one at the frame it has.
    if (!view.superview) c.cpu.call(c.rt.thunks().stubFor("_HIViewAddSubview"), {rootViewOf(c, w)->handle, control->handle});
    if (!view.superview) return c.ret(0);
    __block CControl *into = nullptr;
    runOnMainThread(^{
        const NSRect place = [view convertRect:view.bounds toView:content];
        int deepest = -1;
        for (CControl *k : w->controls) {
            NSView *holder = (NSView *)k->view;
            if (k == control || !holder || ![holder isKindOfClass:B32CarbonPane.class] || [holder isDescendantOf:view]) continue;
            const NSRect room = [holder convertRect:holder.bounds toView:content];
            // A pane of the same size and place is beside it, not around it: a wizard's next page.
            if (!NSContainsRect(NSInsetRect(room, -1, -1), place) || NSEqualRects(room, place)) continue;
            int depth = 0;
            for (NSView *v = holder; v && v != content; v = v.superview) depth++;
            if (depth >= deepest) deepest = depth, into = k;
        }
        if (!into || view.superview == (NSView *)into->view) return;
        embedIn(control, into);
    });
    if (getenv("B32_TRACE_WINDOWS"))
        log("AutoEmbedControl(0x%08x %s) in 0x%08x, now at %s", control->handle, object_getClassName(view), into ? into->handle : 0, NSStringFromRect(view.frame).UTF8String);
    c.ret(0);
}
// OSErr GetKeyboardFocus(WindowRef, ControlRef *): the control SetKeyboardFocus last gave the window, else none (0).
namespace {
std::unordered_map<GuestAddr, GuestAddr> keyboardFocus;  // by window
std::unordered_map<GuestAddr, int16_t> keyboardFocusPart;  // by window: the part SetKeyboardFocus gave
GuestAddr commandTarget() {
    __block CWindow *front = nullptr;
    runOnMainThread(^{
        for (NSWindow *ns in NSApp.orderedWindows) {
            if (!ns.visible || ns.level > NSNormalWindowLevel) continue;  // floating windows leave the focus where it is
            for (auto &[handle, w] : windows)
                if (w->window == ns) front = w;
            if (front) break;
        }
    });
    if (!front || !front->target) return applicationTarget;
    if (auto it = keyboardFocus.find(front->handle); it != keyboardFocus.end())
        if (CControl *focus = controlOf(it->second); focus && focus->window == front && focus->target) return focus->target;
    return front->target;
}
}  // namespace
B32_THUNK(_GetKeyboardFocus) {
    GuestAddr window = c.args.ptr(), out = c.args.ptr();
    auto it = keyboardFocus.find(window);
    if (out) c.mem.write<uint32_t>(out, it == keyboardFocus.end() ? 0 : it->second);
    c.ret(0);
}
// Boolean HIViewSubtreeContainsFocus(HIViewRef): whether the control SetKeyboardFocus gave its window is the view or
// inside it (Plort).
B32_THUNK(_HIViewSubtreeContainsFocus) {
    CControl *control = controlOf(c.args.ptr());
    if (!control || !control->window || !control->view) return c.ret(0);
    auto it = keyboardFocus.find(control->window->handle);
    CControl *focus = it == keyboardFocus.end() ? nullptr : controlOf(it->second);
    if (!focus || !focus->view) return c.ret(0);
    __block bool inside = false;
    NSView *view = (NSView *)control->view, *focused = (NSView *)focus->view;
    runOnMainThread(^{ inside = [focused isDescendantOf:view]; });
    c.ret(inside ? 1 : 0);
}
// OSErr SetKeyboardFocus(WindowRef, ControlRef, ControlFocusPart): a view made first responder; a custom control
// (CreateCustomControl's) told by kEventControlSetFocusPart (7), the control that had the focus first with no part (0).
namespace {
void setFocusPart(Runtime &rt, GuestAddr control, int16_t part) {
    GuestAddr target = 0;
    if (auto it = definedControlTargets.find(control); it != definedControlTargets.end()) target = it->second;
    else if (CControl *own = controlOf(control)) target = own->target;
    if (!target) return;
    GuestAddr event = makeEvent(rt, kClassControl, 7);
    setParam<uint32_t>(event, kDirectObject, control);
    setParam<int16_t>(event, fourCC("cprt"), part);
    dispatchTo(event, target, false);
    releaseEvent(rt, event);
    // kEventControlFocusPartChanged (164, from 10.5) after it, with the part before and the part now. wxWidgets makes its focus events from this one.
    GuestAddr after = makeEvent(rt, kClassControl, 164);
    setParam<uint32_t>(after, kDirectObject, control);
    setParam<int16_t>(after, fourCC("copc"), part ? 0 : 1);
    setParam<int16_t>(after, fourCC("cnpc"), part);
    dispatchTo(after, target, false);
    releaseEvent(rt, after);
}
void setFocusPart(Call &c, GuestAddr control, int16_t part) { setFocusPart(c.rt, control, part); }
bool settingFocus = false;  // SetKeyboardFocus is at work, which tells the controls itself
}  // namespace
namespace {
void setKeyboardFocus(Call &c, GuestAddr window, GuestAddr handle, int16_t part) {
    CWindow *w = windowOf(window);
    CControl *control = controlOf(handle);
    if (getenv("B32_TRACE_WINDOWS")) log("SetKeyboardFocus(0x%08x, 0x%08x %s, %d)", window, handle, control ? class_getName([control->view class]) : "none", part);
    settingFocus = true;
    // A view that accepts no keys leaves AppKit's focus to the window's content, or a text field that had it before would have the typing too (Twine's passage and title).
    if (w && control) runOnMainThread(^{ [w->window makeFirstResponder:((NSView *)control->view).acceptsFirstResponder ? control->view : w->content]; });
    settingFocus = false;
    GuestAddr previous = keyboardFocus.count(window) ? keyboardFocus[window] : 0;
    if (previous && previous != handle) setFocusPart(c, previous, 0);
    if (handle && part) {
        keyboardFocus[window] = handle;
        keyboardFocusPart[window] = part;
        setFocusPart(c, handle, part);
    } else {
        keyboardFocus.erase(window);
        keyboardFocusPart.erase(window);
        if (handle) setFocusPart(c, handle, 0);
    }
}
}  // namespace
// OSStatus HIViewAdvanceFocus(HIViewRef root, EventModifiers): the focus to the next view under the root that accepts
// it, or to the one before with Shift held (shiftKey, 1 << 9). A view with a handler for kEventControlSetFocusPart (7) is
// sent it with kControlFocusNextPart (-1) or kControlFocusPrevPart (-2), and the part in the event afterwards is the one
// it focused, 0 for none (CarbonEvents.h). JUCE's window view gets its focus this way, and drops keys without it (Plort).
B32_THUNK(_HIViewAdvanceFocus) {
    CControl *root = controlOf(c.args.ptr());
    bool back = c.args.u32() & (1u << 9);
    if (!root || !root->window || !root->view) return c.ret(uint32_t(kControlNotFound));
    CWindow *w = root->window;
    auto takesFocus = [](CControl *control) {
        auto found = targets.find(control->target);
        if (found == targets.end()) return false;
        for (Handler *h : found->second->handlers)
            for (auto [cls, kind] : h->types)
                if (cls == kClassControl && kind == 7) return true;
        return false;
    };
    std::vector<CControl *> views;
    if (takesFocus(root)) views.push_back(root);
    for (CControl *control : w->controls) {
        if (control == root || !control->view || !takesFocus(control)) continue;
        __block bool inside = false;
        NSView *view = (NSView *)control->view, *rootView = (NSView *)root->view;
        runOnMainThread(^{ inside = [view isDescendantOf:rootView] && !view.hiddenOrHasHiddenAncestor; });
        if (inside) views.push_back(control);
    }
    if (back) std::reverse(views.begin(), views.end());
    GuestAddr focused = keyboardFocus.count(w->handle) ? keyboardFocus[w->handle] : 0;
    size_t first = 0;
    for (size_t i = 0; i < views.size(); i++)
        if (views[i]->handle == focused) first = i;  // its next part, then the views after it
    for (size_t i = 0; i < views.size(); i++) {
        CControl *control = views[(first + i) % views.size()];
        GuestAddr event = makeEvent(c.rt, kClassControl, 7);
        setParam<uint32_t>(event, kDirectObject, control->handle);
        setParam<int16_t>(event, fourCC("cprt"), int16_t(back ? -2 : -1));
        int32_t result = dispatchTo(event, control->target);
        int16_t part = 0;
        if (auto &bytes = events[event]->params[fourCC("cprt")]; bytes.size() == 2) {
            std::memcpy(&part, bytes.data(), 2);
            part = GuestMemory::inGuestOrder(part);
        }
        releaseEvent(c.rt, event);
        if (result != kNoErr || !part) continue;
        if (focused && focused != control->handle) {
            CControl *previous = controlOf(focused);
            if (previous && takesFocus(previous)) {
                GuestAddr lost = makeEvent(c.rt, kClassControl, 7);
                setParam<uint32_t>(lost, kDirectObject, focused);
                setParam<int16_t>(lost, fourCC("cprt"), 0);
                dispatchTo(lost, previous->target);
                releaseEvent(c.rt, lost);
            }
        }
        keyboardFocus[w->handle] = control->handle;
        keyboardFocusPart[w->handle] = part;
        return c.ret(0);
    }
    if (!views.empty()) return c.ret(uint32_t(-30585));  // errCouldntSetFocus
    NSWindow *window = w->window;
    runOnMainThread(^{
        if (back) [window selectPreviousKeyView:nil];
        else [window selectNextKeyView:nil];
    });
    c.ret(0);
}
// A click or a Tab gives an AppKit view the focus without the program: the control it belongs to has the keyboard focus from then on, and its handlers are told, as a Mac's
// controls did it. The part is the edit text's (5), the Data Browser's (24) or the next one (-1). SuperLab makes a new block, trial or event by the list that has the focus.
static void noteFirstResponder(NSWindow *window) {
    if (settingFocus) return;
    CWindow *w = nullptr;
    for (auto &[handle, each] : windows)
        if (each->window == window) w = each;
    if (!w) return;
    id responder = window.firstResponder;
    if ([responder isKindOfClass:NSText.class] && ((NSText *)responder).isFieldEditor) responder = ((NSText *)responder).delegate;
    if (![responder isKindOfClass:NSView.class] || responder == w->content) return;
    CControl *control = nullptr;
    for (NSView *view = responder; view && view != w->content && !control; view = view.superview)
        if (auto it = controlByView.find((void *)view); it != controlByView.end()) control = it->second;
    if (!control || control->window != w) return;
    const GuestAddr handle = control->handle, inWindow = w->handle, previous = keyboardFocus.count(w->handle) ? keyboardFocus[w->handle] : 0;
    if (previous == handle) return;
    const int16_t part = control->kind == Kind::EditText ? 5 : [(NSView *)control->view isKindOfClass:NSClassFromString(@"B32BrowserView")] ? 24 : -1;
    keyboardFocus[inWindow] = handle, keyboardFocusPart[inWindow] = part;
    if (getenv("B32_TRACE_WINDOWS")) log("the keyboard focus of 0x%08x: control 0x%08x (%s), part %d", inWindow, handle, class_getName([control->view class]), part);
    if (previous) setFocusPart(runtime(), previous, 0);
    if (controlOf(handle)) setFocusPart(runtime(), handle, part);
}
B32_THUNK(_SetKeyboardFocus) {
    GuestAddr window = c.args.ptr(), handle = c.args.ptr();
    int16_t part = int16_t(c.args.u32());
    setKeyboardFocus(c, window, handle, part);
    c.ret(0);
}

// OSStatus HIViewSetFocus(HIViewRef, HIViewPartCode, OptionBits): SetKeyboardFocus on the view's window.
// HIViewGetFocus(WindowRef, HIViewRef *, HIViewPartCode *): GetKeyboardFocus with its part. HIViewGetFocusPart(
// HIViewRef, HIViewPartCode *): the part when the view has the focus, else kHIViewFocusNoPart (0) (Jetbot).
B32_THUNK(_HIViewSetFocus) {
    GuestAddr handle = c.args.ptr();
    uint32_t part = c.args.u32();
    c.args.u32();
    CControl *control = controlOf(handle);
    if (!control || !control->window) return c.ret(uint32_t(kControlNotFound));
    setKeyboardFocus(c, control->window->handle, handle, int16_t(part));
    c.ret(0);
}
B32_THUNK(_HIViewGetFocus) {
    GuestAddr window = c.args.ptr(), viewOut = c.args.ptr(), partOut = c.args.ptr();
    auto it = keyboardFocus.find(window);
    if (viewOut) c.mem.write<uint32_t>(viewOut, it == keyboardFocus.end() ? 0 : it->second);
    if (partOut) c.mem.write<int16_t>(partOut, it == keyboardFocus.end() ? 0 : keyboardFocusPart[window]);
    c.ret(0);
}
B32_THUNK(_HIViewGetFocusPart) {
    GuestAddr handle = c.args.ptr(), out = c.args.ptr();
    CControl *control = controlOf(handle);
    int16_t part = 0;
    if (control && control->window) {
        GuestAddr window = control->window->handle;
        if (auto it = keyboardFocus.find(window); it != keyboardFocus.end() && it->second == handle) part = keyboardFocusPart[window];
    }
    if (out) c.mem.write<int16_t>(out, part);
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}

// --- menus --------------------------------------------------------------------------------

bool b32::appkit::isCarbonObject(uint32_t handle) {
    return controls.count(handle) || windows.count(handle) || menus.count(handle) || isToolbarObject(handle);
}
namespace {
CMenu *menuOf(GuestAddr handle) {
    auto it = menus.find(handle);
    return it == menus.end() ? nullptr : it->second;
}
// A menu of the model under a handle to a MenuInfo record (menuID 0, ..., enableFlags 10, the title at 14), known by
// its id: GetMenu's, NewMenu's.
GuestAddr registerMenu(Call &c, CMenu *menu, int16_t id, const uint8_t *infoBytes, size_t infoLength) {
    GuestAddr record = c.heap.calloc(1, 512);
    if (infoBytes) c.mem.copyIn(record, infoBytes, std::min<size_t>(infoLength, 512));
    // The id in the program's byte order: NewMenu's bytes are big-endian, and an i386 program read menu 2 as 512
    // (Walking Stick's REALbasic runtime: "sMenuIDTable[ id ]").
    c.mem.write<int16_t>(record, id);
    menu->handle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(menu->handle, record);
    menus[menu->handle] = menu;
    menusById[id] = menu->handle;
    return menu->handle;
}
// A menu from its 'MENU' resource (see GetMenu), known by its id; an empty one if there is no such resource.
GuestAddr menuFromResource(Call &c, int16_t id) {
    if (auto it = menusById.find(id); it != menusById.end()) return it->second;
    auto *menu = new CMenu;
    std::vector<uint8_t> r;
    NSString *title = @"";
    auto text = [](const uint8_t *p, size_t n) {
        return [[[NSString alloc] initWithBytes:p length:n encoding:NSMacOSRomanStringEncoding] autorelease] ?: @"";
    };
    size_t at = 14;
    bool found = b32::appkit::resourceBytes('MENU', id, r) && r.size() > 14;
    if (found && at + 1 + r[at] <= r.size()) {
        title = text(&r[at + 1], r[at]);
        at += 1 + r[at];
    }
    menu->menu = [[NSMenu alloc] initWithTitle:title];
    menu->menu.autoenablesItems = NO;
    uint32_t enabled = found ? uint32_t(r[10]) << 24 | uint32_t(r[11]) << 16 | uint32_t(r[12]) << 8 | r[13] : 0xFFFFFFFF;
    for (int index = 1; found && at < r.size() && r[at] != 0 && at + 1 + r[at] + 4 <= r.size(); index++) {
        std::string raw(reinterpret_cast<const char *>(&r[at + 1]), r[at]);
        uint8_t key = r[at + 1 + r[at] + 1];
        at += 1 + r[at] + 4;
        NSMenuItem *item = raw == "-" ? [NSMenuItem separatorItem]
                                      : [[[NSMenuItem alloc] initWithTitle:text(reinterpret_cast<const uint8_t *>(raw.data()), raw.size())
                                                                    action:nil
                                                             keyEquivalent:key > 0x20 && key < 0x7F ? [NSString stringWithFormat:@"%c", tolower(key)] : @""] autorelease];
        if (index < 32 && !(enabled & (1u << index))) item.enabled = NO;  // bit 0 is the menu's own
        [menu->menu addItem:item];
    }
    // A handle to a MenuInfo record, as programs of the time read it through the handle (menuID 0, menuWidth 2,
    // menuHeight 4, menuProc 6, enableFlags 10, menuData, the title, 14): the resource's first bytes, the title
    // included, else the id alone. StarCraft (Carbon) read a field at 0x3c through a handle that held 0.
    if (!found) log("GetMenu(%d): no 'MENU' resource; an empty menu", id);
    return registerMenu(c, menu, id, found ? r.data() : nullptr, found ? std::min<size_t>(r.size(), 14 + 1 + size_t(r[14])) : 0);
}
NSMenuItem *itemOf(CMenu *menu, int index) {  // 1-based
    return menu && index >= 1 && index <= menu->menu.numberOfItems ? [menu->menu itemAtIndex:index - 1] : nil;
}
// The (MenuRef, MenuItemIndex) a menu item call starts with, read in order: two reads in one argument list have no
// fixed order (GetPixBounds wrote to the wrong place that way).
NSMenuItem *itemArg(Call &c) {
    CMenu *menu = menuOf(c.args.ptr());
    int index = c.args.i32() & 0xffff;
    return itemOf(menu, index);
}
// The program's menu bar (SetMenuBar, InsertMenu, DeleteMenu), shown in the Mac's menu bar after the application
// menu on DrawMenuBar and InvalMenuBar. A choice there comes back as the Menu Manager gave it: the next event is a
// mouse-down in the menu bar (FindWindow answers inMenuBar for it), and MenuSelect returns the menu's id in the high
// half and the item in the low half (CrossCards waits at its title screen for File, New Game). Command keys reach the
// same items through AppKit's key equivalents.
std::vector<GuestAddr> menuBar;
std::atomic<uint32_t> pendingMenuChoice{0};  // set on the main thread when an item is chosen, taken by the next event
uint32_t lastMenuChoice = 0;                  // what MenuSelect and MenuChoice give, once the event has gone
// A classic program may enable and dim its items only as the menu bar is pressed, before MenuSelect, and leave them dim (PowerPlant's do: VISE X's menus were
// all dim after the first choice). macOS opens the menus here, so the program must have done that before. Once a program is seen to change items between the press
// and MenuSelect, the menus show what it had set at MenuSelect, and it is given such a press with no choice a moment after each thing the user did, and as the
// pointer comes to the menu bar.
bool modalDialogUp();
struct MenusByPress {
    bool on = false;
    bool pressed = false;    // the program is handling a press in the menu bar and has not called MenuSelect
    bool nothing = false;    // the press is one with no choice
    int changed = 0;         // items changed since the press
    bool stale = false;      // something happened since the last press
    double lastEvent = 0, lastPress = 0;
} menusByPress;
char kProgramEnabledKey;  // on an item: whether the program has it enabled, when the menus show an earlier state
bool itemEnabled(NSMenuItem *item) {
    NSNumber *set = menusByPress.on ? objc_getAssociatedObject(item, &kProgramEnabledKey) : nil;
    return set ? set.boolValue : item.enabled;
}
void setItemEnabled(NSMenuItem *item, bool enabled) {
    if (!item) return;
    if (menusByPress.pressed && itemEnabled(item) != enabled) menusByPress.changed++;
    if (menusByPress.on) objc_setAssociatedObject(item, &kProgramEnabledKey, @(enabled), OBJC_ASSOCIATION_RETAIN);
    else item.enabled = enabled;
}
bool menuBarShown = false;
int16_t menuIdOf(GuestAddr handle) {
    GuestAddr record = handle ? runtime().mem().read<uint32_t>(handle) : 0;
    return record ? runtime().mem().read<int16_t>(record) : 0;
}
// The application menu, as Carbon made it for a program: About, Preferences (disabled until the program enables it),
// Hide, Hide Others, Show All and Quit, with their HICommands ('abou', 'pref', 'hide', 'hido', 'shal', 'quit',
// CarbonEvents.h), so GetIndMenuItemWithCommandID finds them (REALbasic's runtime asserts "newHome" when it finds no
// 'pref' item) and EnableMenuCommand enables them. A choice there is sent to the program as that command; what it
// doesn't handle AppKit does (hiding, quitting, its About panel). Made the first time it is asked for.
CMenu *applicationMenu = nullptr;
CMenu *appMenu(Runtime &rt) {
    if (applicationMenu) return applicationMenu;
    id bundleName = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"];
    NSString *name = [bundleName isKindOfClass:NSString.class] && [bundleName length] ? bundleName : NSProcessInfo.processInfo.processName;
    auto *menu = new CMenu;
    __block NSMenu *built = nil;
    runOnMainThread(^{
        NSMenu *made = [[NSMenu alloc] initWithTitle:@""];
        made.autoenablesItems = NO;
        built = made;
        auto add = [made](NSString *title, uint32_t command, BOOL enabled) {
            NSMenuItem *item = [[[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""] autorelease];
            item.tag = NSInteger(command);
            item.enabled = enabled;
            [made addItem:item];
        };
        add([NSString stringWithFormat:@"About %@", name], 'abou', YES);
        [made addItem:[NSMenuItem separatorItem]];
        add(@"Preferences\u2026", 'pref', NO);
        [made addItem:[NSMenuItem separatorItem]];
        add([NSString stringWithFormat:@"Hide %@", name], 'hide', YES);
        add(@"Hide Others", 'hido', YES);
        add(@"Show All", 'shal', YES);
        [made addItem:[NSMenuItem separatorItem]];
        add([NSString stringWithFormat:@"Quit %@", name], 'quit', YES);
    });
    menu->menu = built;
    GuestAddr record = rt.heap().calloc(1, 512);
    menu->handle = rt.heap().calloc(1, 4);
    rt.mem().write<uint32_t>(menu->handle, record);
    menus[menu->handle] = menu;
    return applicationMenu = menu;
}
}  // namespace

@interface B32MenuBarTarget : NSObject <NSMenuDelegate>
@end
@implementation B32MenuBarTarget
- (void)chose:(NSMenuItem *)item {
    if (applicationMenu && item.menu == applicationMenu->menu) {
        uint32_t command = uint32_t(item.tag);
        GuestAddr event = makeEvent(runtime(), kClassCommand, kCommandProcess);
        uint8_t hc[16] = {};
        const uint32_t commandGuest = GuestMemory::inGuestOrder(command), menuGuest = GuestMemory::inGuestOrder(applicationMenu->handle);
        const uint16_t itemGuest = GuestMemory::inGuestOrder(uint16_t([item.menu indexOfItem:item] + 1));
        std::memcpy(hc + 4, &commandGuest, 4);
        std::memcpy(hc + 8, &menuGuest, 4);
        std::memcpy(hc + 12, &itemGuest, 2);
        setParamBytes(event, kDirectObject, hc, sizeof hc);
        int32_t result = applicationTarget ? dispatchTo(event, menuTargetFor(applicationMenu->handle, commandTarget())) : kEventNotHandled;
        releaseEvent(runtime(), event);
        if (result != kEventNotHandled) return;
        switch (command) {
        case 'abou': [NSApp orderFrontStandardAboutPanel:nil]; break;
        case 'hide': [NSApp hide:nil]; break;
        case 'hido': [NSApp hideOtherApplications:nil]; break;
        case 'shal': [NSApp unhideAllApplications:nil]; break;
        case 'quit': [NSApp terminate:nil]; break;
        default: break;
        }
        return;
    }
    for (auto &[handle, menu] : menus)
        if (menu->menu == item.menu) {
            uint32_t index = uint32_t([item.menu indexOfItem:item] + 1);
            // An item with a command ID is sent to the program as kEventCommandProcess first, from the menu
            // (kHICommandFromMenu, 1): Qt 4 runs its menu items' actions from that event alone (QtMutatris). A command
            // no handler takes is the Menu Manager's choice as before.
            if (uint32_t command = uint32_t(item.tag); command && applicationTarget) {
                GuestAddr event = makeEvent(runtime(), kClassCommand, kCommandProcess);
                uint8_t hc[16] = {};
                const uint32_t attributesGuest = GuestMemory::inGuestOrder(1u), commandGuest = GuestMemory::inGuestOrder(command),
                               menuGuest = GuestMemory::inGuestOrder(handle);
                const uint16_t itemGuest = GuestMemory::inGuestOrder(uint16_t(index));
                std::memcpy(hc, &attributesGuest, 4);
                std::memcpy(hc + 4, &commandGuest, 4);
                std::memcpy(hc + 8, &menuGuest, 4);
                std::memcpy(hc + 12, &itemGuest, 2);
                setParamBytes(event, kDirectObject, hc, sizeof hc);
                int32_t result = dispatchTo(event, menuTargetFor(handle, commandTarget()));
                releaseEvent(runtime(), event);
                if (result != kEventNotHandled) return;
            }
            pendingMenuChoice = uint32_t(uint16_t(menuIdOf(handle))) << 16 | (index & 0xFFFF);
            // WaitNextEvent may be waiting for the next AppKit event, which a choice made inside AppKit's menu isn't:
            // one of the application's own is posted to end the wait, and the program's next call gets the choice.
            [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
                                               timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0]
                     atStart:NO];
            return;
        }
}
- (void)menuNeedsUpdate:(NSMenu *)menu {  // items added since the bar was shown
    for (NSMenuItem *item in menu.itemArray)
        if (!item.isSeparatorItem && !item.submenu && !item.action) item.target = self, item.action = @selector(chose:);
}
@end

namespace {
B32MenuBarTarget *menuBarTarget() {
    static B32MenuBarTarget *target = [[B32MenuBarTarget alloc] init];
    return target;
}
void readyMenu(NSMenu *menu) { [menuBarTarget() menuNeedsUpdate:menu]; }
// macOS 27's menu bar tells the program where its titles are a moment after the bar is set. When the bar has been set again meanwhile, AppKit's search for the title
// throws a range exception and the program ends (Boris RED sets its bar several times as it starts). Such a title is none.
void guardMenuBarSearch() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SEL sel = NSSelectorFromString(@"itemInArray:withID:");
        Method method = class_getClassMethod([NSMenu class], sel);
        if (!method) return;
        auto search = reinterpret_cast<id (*)(id, SEL, id, id)>(method_getImplementation(method));
        method_setImplementation(method, imp_implementationWithBlock(^id(id me, id items, id name) {
                                     @try {
                                         return search(me, sel, items, name);
                                     } @catch (NSException *) {
                                         return nil;
                                     }
                                 }));
    });
}
void showMenuBar() {
    guardMenuBarSearch();
    appMenu(runtime());
    std::vector<CMenu *> shown;
    for (GuestAddr handle : menuBar)
        if (CMenu *menu = menuOf(handle)) shown.push_back(menu);
    runOnMainThread(^{
        if (menuBarShown)  // a menu belongs to one menu item at a time: let go of the last bar's
            for (NSMenuItem *top in NSApp.mainMenu.itemArray) top.submenu = nil;
        NSMenu *bar = [[[NSMenu alloc] initWithTitle:@""] autorelease];
        NSMenuItem *appItem = [[[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""] autorelease];
        // The application menu (see appMenu), with no key equivalents but those the program gives.
        NSMenu *application = applicationMenu->menu;
        if (application.supermenu)
            for (NSMenuItem *item in application.supermenu.itemArray)
                if (item.submenu == application) item.submenu = nil;
        [menuBarTarget() menuNeedsUpdate:application];
        appItem.submenu = application;
        [bar addItem:appItem];
        NSMutableSet *placed = [NSMutableSet set];
        for (CMenu *menu : shown) {
            // A menu is one item's submenu at a time: one inserted twice goes in once, and one that is still another
            // menu's submenu (REALbasic's, Turing Time) is taken from there ("Menu to be set as submenu is already a
            // submenu of some menu").
            if ([placed containsObject:menu->menu] || menu->menu == application) continue;
            [placed addObject:menu->menu];
            if (NSMenu *owner = menu->menu.supermenu)
                for (NSMenuItem *item in owner.itemArray)
                    if (item.submenu == menu->menu) item.submenu = nil;
            NSString *title = menu->menu.title;
            if (title.length == 1 && [title characterAtIndex:0] == 0x14) title = @"\uF8FF";  // the Apple menu's title
            NSMenuItem *top = [[[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""] autorelease];
            menu->menu.delegate = menuBarTarget();
            menu->menu.title = title;
            [menuBarTarget() menuNeedsUpdate:menu->menu];
            top.submenu = menu->menu;
            [bar addItem:top];
        }
        // AppKit adds Start Dictation and Emoji & Symbols to an Edit menu each time a menu bar is set, and a Carbon program's bar is set for every
        // change. Switch had each of them five times. A Carbon program had neither item in Mac OS X.
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            [NSUserDefaults.standardUserDefaults registerDefaults:@{@"NSDisabledDictationMenuItem" : @YES, @"NSDisabledCharacterPaletteMenuItem" : @YES}];
        });
        // Today's AppKit adds Emoji & Symbols all the same (VISE X's Edit menu had some twenty), with Writing Tools and AutoFill. The items it added go again, which also
        // keeps the program's count of a menu's items right.
        auto palette = [](NSMenu *menu) {
            for (NSMenuItem *item in [[menu.itemArray copy] autorelease])
                if (item.action == @selector(orderFrontCharacterPalette:) || item.action == NSSelectorFromString(@"startDictation:")) [menu removeItem:item];
        };
        NSMutableArray<NSArray *> *before = [NSMutableArray array];
        for (NSMenuItem *top in bar.itemArray) {
            if (top.submenu && top.submenu != application) palette(top.submenu);
            [before addObject:top.submenu.itemArray ?: @[]];
        }
        NSApp.mainMenu = bar;
        for (NSUInteger i = 0; i < before.count; i++) {
            NSMenu *menu = bar.itemArray[i].submenu;
            if (!menu || menu == application) continue;
            for (NSMenuItem *item in [[menu.itemArray copy] autorelease])
                if ([before[i] indexOfObjectIdenticalTo:item] == NSNotFound) [menu removeItem:item];
        }
        menuBarShown = true;
        // A program sets its menu bar before the application has finished launching, and the launch puts a menu
        // of its own in its place (CrossCards' six menus were gone a second later): the last bar is put back then.
        static NSMenu *lastBar = nil;
        [lastBar release];
        lastBar = [bar retain];
        static bool watching = false;
        if (!watching) {
            watching = true;
            [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil queue:nil
                                                        usingBlock:^(NSNotification *) {
                                                            if (lastBar) NSApp.mainMenu = lastBar;
                                                        }];
        }
        log("the menu bar: %zu of the program's menus", shown.size());
    });
}
// A changed menu bar shows when the main run loop next comes round, as Mac OS X's Menu Manager drew it from the event loop
// (Nestopia never calls DrawMenuBar, and had no menus). A nib's bar stays until the program sets another.
void queueMenuBar() {
    static std::atomic<bool> queued{false};
    if (menuBarFromNib || queued.exchange(true)) return;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        queued = false;
        if (!menuBarFromNib) showMenuBar();
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
}  // namespace

B32_THUNK(_CountMenuItems) {
    CMenu *menu = menuOf(c.args.ptr());
    c.ret(menu ? uint32_t(menu->menu.numberOfItems) : 0);
}
// OSStatus DeleteMenuItems(menu, first, count)
B32_THUNK(_DeleteMenuItems) {
    CMenu *menu = menuOf(c.args.ptr());
    int first = c.args.i32() & 0xffff;
    int count = c.args.i32();
    for (int i = 0; menu && i < count && first <= menu->menu.numberOfItems; i++) [menu->menu removeItemAtIndex:first - 1];
    c.ret(0);
}
// OSStatus AppendMenuItemTextWithCFString(menu, text, attributes, command, MenuItemIndex *out)
B32_THUNK(_AppendMenuItemTextWithCFString) {
    CMenu *menu = menuOf(c.args.ptr());
    NSString *text = object(c);
    c.args.u32();
    uint32_t command = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (menu) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:text ?: @"" action:nil keyEquivalent:@""];
        item.tag = NSInteger(command);
        [menu->menu addItem:item];
        if (out) c.mem.write<uint16_t>(out, uint16_t(menu->menu.numberOfItems));
    }
    c.ret(0);
}
// OSStatus AppendMenuItemText(MenuRef, ConstStr255Param): an enabled item with the text shown as it is, no
// metacharacters read (the 10.5 Menu Manager reference), Mac Roman.
B32_THUNK(_AppendMenuItemText) {
    CMenu *menu = menuOf(c.args.ptr());
    GuestAddr text = c.args.ptr();
    if (!menu) return c.ret(uint32_t(-5620));  // menuNotFoundErr
    NSString *title = text ? [[[NSString alloc] initWithBytes:c.mem.ptr<char>(text + 1) length:c.mem.read<uint8_t>(text)
                                                     encoding:NSMacOSRomanStringEncoding] autorelease] : @"";
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title ?: @"" action:nil keyEquivalent:@""];
    [menu->menu addItem:item];
    c.ret(0);
}
// OSStatus InsertMenuItemTextWithCFString(MenuRef, CFStringRef, MenuItemIndex after (0 at the top), MenuItemAttributes,
// MenuCommand)
B32_THUNK(_InsertMenuItemTextWithCFString) {
    CMenu *menu = menuOf(c.args.ptr());
    NSString *text = object(c);
    uint16_t after = uint16_t(c.args.u32());
    c.args.u32();
    uint32_t command = c.args.u32();
    if (menu) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:text ?: @"" action:nil keyEquivalent:@""];
        item.tag = NSInteger(command);
        [menu->menu insertItem:item atIndex:std::min<NSInteger>(after, menu->menu.numberOfItems)];
    }
    c.ret(0);
}
// OSStatus CopyMenuItems(MenuRef source, MenuItemIndex first, ItemCount, MenuRef destination, MenuItemIndex after): copies of the items, with their commands,
// after that one (0 at the top).
B32_THUNK(_CopyMenuItems) {
    CMenu *from = menuOf(c.args.ptr());
    const uint32_t first = c.args.u32() & 0xffff, count = c.args.u32();
    CMenu *to = menuOf(c.args.ptr());
    const uint32_t after = c.args.u32() & 0xffff;
    if (!from || !to || !first) return c.ret(uint32_t(-50));
    runOnMainThread(^{
        NSInteger at = std::min<NSInteger>(after, to->menu.numberOfItems);
        for (uint32_t i = 0; i < count && first - 1 + i < uint32_t(from->menu.numberOfItems); i++)
            [to->menu insertItem:[[[from->menu itemAtIndex:first - 1 + i] copy] autorelease] atIndex:at++];
    });
    c.ret(0);
}
// void AppendMenu(MenuRef, ConstStr255Param data): Mac Roman items separated by ';' or a return. Of the
// metacharacters, '(' first disables an item; '^', '!', '<' and '/' and the character after each (icon,
// mark, style, key) are left out. Nanosaur 2 fills its screen-size pop-up this way.
namespace {
// The items of an AppendMenu string (see AppendMenu), made into menu items in order.
std::vector<NSMenuItem *> menuItemsOf(const std::string &bytes) {
    std::vector<NSMenuItem *> out;
    size_t start = 0;
    while (start <= bytes.size()) {
        size_t end = bytes.find_first_of(";\r", start);
        std::string raw = bytes.substr(start, end == std::string::npos ? std::string::npos : end - start);
        bool disabled = false;
        std::string text;
        for (size_t i = 0; i < raw.size(); i++) {
            char ch = raw[i];
            if (ch == '(' && text.empty()) disabled = true;
            else if (ch == '^' || ch == '!' || ch == '<' || ch == '/') i++;
            else text += ch;
        }
        NSString *title = [[[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSMacOSRomanStringEncoding] autorelease];
        NSMenuItem *item = text == "-" ? [NSMenuItem separatorItem]
                                       : [[[NSMenuItem alloc] initWithTitle:title ?: @"" action:nil keyEquivalent:@""] autorelease];
        if (disabled) item.enabled = NO;
        out.push_back(item);
        if (end == std::string::npos) break;
        start = end + 1;
    }
    return out;
}
}  // namespace
// void InsertMenuItem(MenuRef, ConstStr255Param, MenuItemIndex after): AppendMenu's items, put after that item (0:
// first) (Bubble Trouble lists its levels so).
B32_THUNK(_InsertMenuItem) {
    CMenu *menu = menuOf(c.args.ptr());
    GuestAddr data = c.args.ptr();
    int after = c.args.i32() & 0xffff;
    if (!menu || !data) return;
    std::string bytes(c.mem.ptr<char>(data + 1), c.mem.read<uint8_t>(data));
    NSInteger at = std::min<NSInteger>(after, menu->menu.numberOfItems);
    for (NSMenuItem *item : menuItemsOf(bytes)) [menu->menu insertItem:item atIndex:at++];
}
B32_THUNK(_AppendMenu) {
    CMenu *menu = menuOf(c.args.ptr());
    GuestAddr data = c.args.ptr();
    if (!menu || !data) return;
    uint8_t length = c.mem.read<uint8_t>(data);
    std::string bytes(c.mem.ptr<char>(data + 1), length);
    for (NSMenuItem *item : menuItemsOf(bytes)) [menu->menu addItem:item];
}
// OSStatus GetIndMenuItemWithCommandID(MenuRef, MenuCommand, UInt32 index, MenuRef *outMenu, MenuItemIndex *outIndex):
// the index-th item (from 1) carrying that command, in the menu or, for none, in every menu; menuItemNotFoundErr
// (-5622, MacErrors.h) with the outputs 0 when there is none (StarCraft (Carbon) reads them either way).
B32_THUNK(_GetIndMenuItemWithCommandID) {
    GuestAddr handle = c.args.ptr();
    uint32_t command = c.args.u32(), wanted = c.args.u32();
    GuestAddr menuOut = c.args.ptr(), indexOut = c.args.ptr();
    appMenu(c.rt);
    if (menuOut) c.mem.write<uint32_t>(menuOut, 0);
    if (indexOut) c.mem.write<uint16_t>(indexOut, 0);
    uint32_t seen = 0;
    for (auto &[h, menu] : menus) {
        if (handle && h != handle) continue;
        for (NSInteger i = 0; i < menu->menu.numberOfItems; i++)
            if (uint32_t([menu->menu itemAtIndex:i].tag) == command && command && ++seen == std::max<uint32_t>(wanted, 1)) {
                if (menuOut) c.mem.write<uint32_t>(menuOut, h);
                if (indexOut) c.mem.write<uint16_t>(indexOut, uint16_t(i + 1));
                return c.ret(0);
            }
    }
    c.ret(uint32_t(-5622));
}
// ItemCount CountMenuItemsWithCommandID(MenuRef, MenuCommand): how many GetIndMenuItemWithCommandID finds.
B32_THUNK(_CountMenuItemsWithCommandID) {
    GuestAddr handle = c.args.ptr();
    uint32_t command = c.args.u32(), count = 0;
    appMenu(c.rt);
    for (auto &[h, menu] : menus) {
        if (handle && h != handle) continue;
        for (NSMenuItem *item in menu->menu.itemArray)
            if (command && uint32_t(item.tag) == command) count++;
    }
    c.ret(count);
}
// void DeleteMenuItem(MenuRef, MenuItemIndex)
B32_THUNK(_DeleteMenuItem) {
    CMenu *menu = menuOf(c.args.ptr());
    int index = c.args.i32() & 0xffff;
    if (itemOf(menu, index)) [menu->menu removeItemAtIndex:index - 1];
}
// void DisposeMenu(MenuRef): forgotten, with its id.
B32_THUNK(_DisposeMenu) {
    GuestAddr handle = c.args.ptr();
    for (auto it = menusById.begin(); it != menusById.end();)
        it = it->second == handle ? menusById.erase(it) : std::next(it);
    menus.erase(handle);
}
// OSStatus SetMenuItemKeyGlyph(MenuRef, MenuItemIndex, SInt16 glyph): accepted; the item's key is shown as AppKit
// draws it (AlterAeon).
B32_THUNK(_SetMenuItemKeyGlyph) {
    c.args.ptr();
    c.args.u32();
    c.args.u32();
    c.ret(0);
}
// WindowGroupRef GetWindowGroupParent(WindowGroupRef): none; groups are not kept (GetWindowGroup).
B32_THUNK(_GetWindowGroupParent) {
    c.args.ptr();
    c.ret(0);
}
// OSStatus RetainMenu(MenuRef): menus aren't counted here (see ReleaseMenu).
B32_THUNK(_RetainMenu) {
    c.args.ptr();
    c.ret(0);
}
// OSStatus ReleaseMenu(MenuRef): menus aren't counted here, so it stays (as a menu RetainMenu was given to).
B32_THUNK(_ReleaseMenu) {
    c.args.ptr();
    c.ret(0);
}
// WindowRef GetNextWindow(WindowRef): the one behind it, as GetWindowList's chain has it.
B32_THUNK(_GetNextWindow) {
    GuestAddr window = c.args.ptr();
    linkWindows(c);
    c.ret(window && windows.count(window) ? c.mem.read<uint32_t>(window + kNextWindow) : 0);
}
// Boolean IsWindowHilited(WindowRef): the key window.
B32_THUNK(_IsWindowHilited) {
    GuestAddr window = c.args.ptr();
    linkWindows(c);
    // As IsWindowActive in a test run's background application (TurboRacing reads the mouse only while both are true).
    static const bool assume = getenv("B32_ASSUME_ACTIVE") != nullptr;
    __block bool shown = false;
    if (CWindow *w = assume ? windowOf(window) : nullptr) runOnMainThread(^{ shown = w->window.visible; });
    c.ret(shown || (window && windows.count(window) && c.mem.read<uint8_t>(window + kWindowHilited)) ? 1 : 0);
}
// void DrawGrowIcon(WindowRef): the window's frame has its own resize corner.
B32_THUNK(_DrawGrowIcon) { c.args.ptr(); }
// void SetItemCmd(MenuRef, short item, CharParameter): SetMenuItemCommandKey's character key.
// void GetItemCmd(MenuRef, MenuItemIndex, CharParameter *cmdChar): the item's key equivalent, upper case as menus
// hold it, or 0.
B32_THUNK(_GetItemCmd) {
    NSMenuItem *item = itemArg(c);
    GuestAddr out = c.args.ptr();
    NSString *key = item.keyEquivalent;
    uint16_t ch = key.length == 1 ? [key characterAtIndex:0] : 0;
    if (out) c.mem.write<uint16_t>(out, ch < 0x80 ? uint16_t(toupper(ch)) : 0);
}
B32_THUNK(_SetItemCmd) {
    NSMenuItem *item = itemArg(c);
    uint8_t key = uint8_t(c.args.u32());
    if (item) item.keyEquivalent = key > 0x20 && key < 0x7F ? [NSString stringWithFormat:@"%c", tolower(key)] : @"";
}
// void AppendResMenu(MenuRef, ResType): for 'FONT' or 'FOND', the font families' names (the Font menu); other
// resource types add nothing.
B32_THUNK(_AppendResMenu) {
    GuestAddr menu = c.args.ptr();
    uint32_t type = c.args.u32();
    if (type == 'FONT' || type == 'FOND') b32::appkit::carbonAppendFontFamilies(menu);
}
void b32::appkit::carbonAppendFontFamilies(GuestAddr handle) {
    CMenu *menu = menuOf(handle);
    if (!menu) return;
    NSArray<NSString *> *families = [NSFontManager.sharedFontManager.availableFontFamilies
        sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    for (NSString *family in families)
        if (![family hasPrefix:@"."]) [menu->menu addItem:[[[NSMenuItem alloc] initWithTitle:family action:nil keyEquivalent:@""] autorelease]];
}
std::string b32::appkit::carbonMenuItemText(GuestAddr handle, int index) {
    NSMenuItem *item = itemOf(menuOf(handle), index);
    return item ? std::string(item.title.UTF8String ?: "") : std::string();
}
void b32::appkit::carbonCheckMenuItemTitled(GuestAddr handle, const std::string &title) {
    CMenu *menu = menuOf(handle);
    if (!menu) return;
    for (NSMenuItem *item in menu->menu.itemArray)
        item.state = title == (item.title.UTF8String ?: "") ? NSControlStateValueOn : NSControlStateValueOff;
}
// OSErr SetMenuItemCommandKey(MenuRef, MenuItemIndex, Boolean virtualKey, UInt16 key): a character key becomes the
// item's key equivalent; a virtual key code is left.
B32_THUNK(_SetMenuItemCommandKey) {
    NSMenuItem *item = itemArg(c);
    bool isVirtual = c.args.u32() & 0xff;
    uint16_t key = uint16_t(c.args.u32());
    if (item && !isVirtual && key > 0x20 && key < 0x7F) item.keyEquivalent = [NSString stringWithFormat:@"%c", tolower(key)];
    c.ret(0);
}
// Boolean IsMenuItemEnabled(MenuRef, MenuItemIndex): item 0 is the menu itself.
B32_THUNK(_IsMenuItemEnabled) {
    CMenu *menu = menuOf(c.args.ptr());
    int index = c.args.i32() & 0xffff;
    if (index == 0) return c.ret(menu ? 1 : 0);
    NSMenuItem *item = itemOf(menu, index);
    c.ret(item && itemEnabled(item) ? 1 : 0);
}
B32_THUNK(_CheckMenuItem) {
    NSMenuItem *item = itemArg(c);
    item.state = (c.args.u32() & 0xff) ? NSControlStateValueOn : NSControlStateValueOff;
}
// void GetItemMark(MenuRef, MenuItemIndex, CharParameter *): the check mark (0x12, checkMark) of a checked item, else
// none (SetItemMark's other marks aren't kept).
B32_THUNK(_GetItemMark) {
    NSMenuItem *item = itemArg(c);
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint16_t>(out, item.state == NSControlStateValueOn ? 0x12 : 0);
}
// OSStatus GetMenuFont(MenuRef, SInt16 *fontID, UInt16 *size), SetMenuFont(MenuRef, SInt16, UInt16) and
// GetMenuItemIndent(MenuRef, MenuItemIndex, UInt32 *), SetMenuItemIndent(MenuRef, MenuItemIndex, UInt32) (10.5
// Menus.h): the menus are AppKit's, in the system font (0, size 0, the default) and not indented; an indent is the
// item's indentation level.
B32_THUNK(_GetMenuFont) {
    c.args.ptr();
    GuestAddr font = c.args.ptr(), size = c.args.ptr();
    if (font) c.mem.write<int16_t>(font, 0);
    if (size) c.mem.write<uint16_t>(size, 0);
    c.ret(0);
}
B32_THUNK(_SetMenuFont) { c.ret(0); }
B32_THUNK(_GetMenuItemIndent) {
    NSMenuItem *item = itemArg(c);
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, item ? uint32_t(item.indentationLevel) : 0);
    c.ret(item ? 0 : uint32_t(-5620));  // menuItemNotFoundErr
}
B32_THUNK(_SetMenuItemIndent) {
    NSMenuItem *item = itemArg(c);
    uint32_t indent = c.args.u32();
    if (item) item.indentationLevel = std::min<uint32_t>(indent, 15);
    c.ret(item ? 0 : uint32_t(-5620));
}
// OSStatus DuplicateMenu(MenuRef source, MenuRef *out): a new menu with copies of the items, the same id and the
// same MenuInfo bytes.
B32_THUNK(_DuplicateMenu) {
    GuestAddr sourceHandle = c.args.ptr();
    CMenu *source = menuOf(sourceHandle);
    GuestAddr out = c.args.ptr();
    if (!source || !out) return c.ret(uint32_t(int32_t(-50)));
    auto *menu = new CMenu;
    menu->menu = [source->menu copy];
    menu->commands = source->commands;
    GuestAddr record = c.mem.read<uint32_t>(sourceHandle);
    std::vector<uint8_t> info(270, 0);
    if (record) std::memcpy(info.data(), c.mem.ptr<uint8_t>(record), info.size());  // registerMenu gives 512 bytes
    int16_t id = c.mem.read<int16_t>(record);
    GuestAddr copy = registerMenu(c, menu, id, info.data(), info.size());
    menusById[id] = sourceHandle;  // the id still finds the original
    c.mem.write<uint32_t>(out, copy);
    c.ret(0);
}
B32_THUNK(_EnableMenuItem) { setItemEnabled(itemArg(c), true); }
B32_THUNK(_DisableMenuItem) { setItemEnabled(itemArg(c), false); }
// void EnableAllMenuItems(MenuRef), DisableAllMenuItems(MenuRef): every item, the menu itself (its title) left as
// it is (Angband greys a menu's items while a dialog is up).
namespace {
void enableAllItems(Call &c, bool enabled) {
    if (CMenu *menu = menuOf(c.args.ptr()))
        for (NSMenuItem *item in menu->menu.itemArray) setItemEnabled(item, enabled);
}
}  // namespace
B32_THUNK(_EnableAllMenuItems) { enableAllItems(c, true); }
B32_THUNK(_DisableAllMenuItems) { enableAllItems(c, false); }
// void EnableMenuCommand(MenuRef, MenuCommand), DisableMenuCommand(...): the items with that command, in the menu or
// (a null one) in every menu, the application menu's among them (a program enables Preferences so).
namespace {
void enableCommand(Call &c, bool enabled) {
    GuestAddr handle = c.args.ptr();
    uint32_t command = c.args.u32();
    appMenu(c.rt);
    for (auto &[h, menu] : menus) {
        if (handle && h != handle) continue;
        for (NSMenuItem *item in menu->menu.itemArray)
            if (command && uint32_t(item.tag) == command) setItemEnabled(item, enabled);
    }
}
}  // namespace
B32_THUNK(_EnableMenuCommand) { enableCommand(c, true); }
B32_THUNK(_DisableMenuCommand) { enableCommand(c, false); }
// Boolean IsMenuCommandEnabled(MenuRef, MenuCommand): the first item carrying the command, in the menu or, for none,
// in every menu.
B32_THUNK(_IsMenuCommandEnabled) {
    GuestAddr handle = c.args.ptr();
    uint32_t command = c.args.u32();
    for (auto &[h, menu] : menus) {
        if (handle && h != handle) continue;
        for (NSMenuItem *item in menu->menu.itemArray)
            if (command && uint32_t(item.tag) == command) return c.ret(itemEnabled(item) ? 1 : 0);
    }
    c.ret(0);
}
// MenuRef GetMenuHandle(MenuID): a menu GetMenu, GetNewMBar or InsertMenu made known by its id, else 0.
B32_THUNK(_GetMenuHandle) {
    int16_t id = int16_t(c.args.u32());
    auto it = menusById.find(id);
    c.ret(it == menusById.end() ? 0 : it->second);
}
// void InsertMenu(MenuRef, MenuID before), DrawMenuBar(void), DisableItem/EnableItem(MenuRef, UInt16): the classic
// Menu Manager's menus aren't shown (see GetMenu).
// MenuRef NewMenu(MenuID, ConstStr255Param title): a handle standing for the menu, as GetMenu gives.
B32_THUNK(_NewMenu) {
    int16_t id = int16_t(c.args.u32());
    GuestAddr titlePtr = c.args.ptr();
    uint8_t info[14 + 256] = {};
    info[0] = uint8_t(uint16_t(id) >> 8), info[1] = uint8_t(id);
    info[10] = info[11] = info[12] = info[13] = 0xFF;  // every item enabled
    uint8_t length = titlePtr ? c.mem.read<uint8_t>(titlePtr) : 0;
    info[14] = length;
    if (length) std::memcpy(info + 15, c.mem.ptr<uint8_t>(titlePtr + 1), length);
    auto *menu = new CMenu;
    NSString *title = [[[NSString alloc] initWithBytes:info + 15 length:length encoding:NSMacOSRomanStringEncoding] autorelease];
    menu->menu = [[NSMenu alloc] initWithTitle:title ?: @""];
    menu->menu.autoenablesItems = NO;
    c.ret(registerMenu(c, menu, id, info, 15 + length));
}
// OSStatus CreateNewMenu(MenuID, MenuAttributes, MenuRef *): as NewMenu with no title.
B32_THUNK(_CreateNewMenu) {
    int16_t id = int16_t(c.args.u32());
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    uint8_t info[15] = {};
    info[0] = uint8_t(uint16_t(id) >> 8), info[1] = uint8_t(id);
    info[10] = info[11] = info[12] = info[13] = 0xFF;  // every item enabled
    auto *menu = new CMenu;
    menu->menu = [[NSMenu alloc] initWithTitle:@""];
    menu->menu.autoenablesItems = NO;
    c.mem.write<uint32_t>(out, registerMenu(c, menu, id, info, 15));
    c.ret(0);
}
// OSStatus CreateStandardWindowMenu(OptionBits, MenuRef *): a menu titled "Window" with AppKit's own Minimize, Zoom
// and Bring All to Front, which act on the key window as Carbon's did.
B32_THUNK(_CreateStandardWindowMenu) {
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    const char *title = "Window";
    uint8_t info[15 + 6] = {};
    info[10] = info[11] = info[12] = info[13] = 0xFF;
    info[14] = 6;
    std::memcpy(info + 15, title, 6);
    auto *menu = new CMenu;
    menu->menu = [[NSMenu alloc] initWithTitle:@"Window"];
    [menu->menu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [menu->menu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [menu->menu addItem:[NSMenuItem separatorItem]];
    [menu->menu addItemWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""];
    c.mem.write<uint32_t>(out, registerMenu(c, menu, 0, info, sizeof info));
    c.ret(0);
}
// OSStatus SetMenuItemHierarchicalID(MenuRef, MenuItemIndex, MenuID): hierarchical menus aren't shown here (above);
// the call succeeds and the item stays a plain one.
B32_THUNK(_SetMenuItemHierarchicalID) { c.ret(0); }
// Boolean IsMenuBarVisible(void)
B32_THUNK(_IsMenuBarVisible) { c.ret(NSMenu.menuBarVisible ? 1u : 0u); }
// CFTypeRef GetCFRunLoopFromEventLoop(EventLoopRef): there is one event loop here (GetMainEventLoop's and
// GetCurrentEventLoop's 1), the main thread's.
B32_THUNK(_GetCFRunLoopFromEventLoop) {
    c.args.u32();
    c.ret(bridge(c).toGuest((__bridge id)CFRunLoopGetMain()));
}
// OSStatus SetApplicationDockTileMenu(MenuRef): the Dock's menu for the program isn't added to.
B32_THUNK(_SetApplicationDockTileMenu) {
    c.args.ptr();
    c.ret(0);
}
// The root menu (AcquireRootMenu's), when there is one, has an item for each menu of the bar: InsertMenu and DeleteMenu change it
// too. NCH's programs fetch it first and then insert their menus (Express Scribe had only its Window menu).
namespace {
void rootMenuInserted(GuestAddr menu, GuestAddr before);
void rootMenuDeleted(int16_t id);
}  // namespace
// void DeleteMenu(MenuID): out of the menu bar.
B32_THUNK(_DeleteMenu) {
    int16_t id = int16_t(c.args.u32());
    menuBar.erase(std::remove_if(menuBar.begin(), menuBar.end(), [&](GuestAddr h) { return menuIdOf(h) == id; }), menuBar.end());
    rootMenuDeleted(id);
    queueMenuBar();
}
// void InsertMenu(MenuRef, MenuID before): into the menu bar before the menu of that id, at the end for 0 or an id not
// there; -1 makes it a hierarchical menu, which isn't shown.
B32_THUNK(_InsertMenu) {
    GuestAddr handle = c.args.ptr();
    int16_t before = int16_t(c.args.u32());
    if (before == -1 || !handle || std::find(menuBar.begin(), menuBar.end(), handle) != menuBar.end()) return;
    auto at = std::find_if(menuBar.begin(), menuBar.end(), [&](GuestAddr h) { return before && menuIdOf(h) == before; });
    const GuestAddr next = at == menuBar.end() ? 0 : *at;
    menuBar.insert(at, handle);
    rootMenuInserted(handle, next);
    queueMenuBar();
}
// void InvalMenuBar(void): the menu bar drawn again, as DrawMenuBar (Snake Quest).
// A nib's bar is shown already, and its menus are not among those of `menuBar` (DiskCatalogMaker lost them here).
B32_THUNK(_InvalMenuBar) {
    if (!menuBarFromNib) showMenuBar();
}
B32_THUNK(_DrawMenuBar) {
    if (!menuBarFromNib) showMenuBar();
}
B32_THUNK(_ClearMenuBar) {
    menuBar.clear();
    showMenuBar();
}
B32_THUNK(_DisableItem) {}
B32_THUNK(_EnableItem) {}
// MenuRef GetMenu(short id): the classic Menu Manager's menus aren't shown (a game's full-screen window hides the
// menu bar); a handle to an empty MenuInfo stands for one, its items' text empty and any text set dropped.
// MenuRef GetMenu(short id): the 'MENU' resource (Menus.r: id, two filler words, procID, a filler word, the enable
// flags, the title, then each item's title, icon, key, mark and style, ending with a 0 byte) as a menu of the model
// the Carbon calls here work on, known by its id for GetMenuHandle. Not shown in the menu bar yet. A menu not found
// gives an empty one, as before.
B32_THUNK(_GetMenu) {
    int16_t id = int16_t(c.args.u32());
    c.ret(menuFromResource(c, id));
}
// Help tags (MacHelp.h) aren't shown here: HMSetWindowHelpContent(WindowRef, const HMHelpContentRec *),
// HMSetControlHelpContent(ControlRef, ...) and HMSetMenuItemHelpContent(MenuRef, MenuItemIndex, ...) take the content
// and answer noErr (MrBriscola sets its window's when a hand is played).
B32_THUNK(_HMSetWindowHelpContent) { c.ret(0); }
B32_THUNK(_HMSetControlHelpContent) { c.ret(0); }
B32_THUNK(_HMGetControlHelpContent) { c.ret(uint32_t(-50)); }  // none is kept
B32_THUNK(_HMSetMenuItemHelpContent) { c.ret(0); }
// The rest of the tag settings (MacHelp.h): HMSetTagDelay(Duration) kept for HMGetTagDelay(Duration *);
// HMSetHelpTagsDisplayed(Boolean) kept for HMAreHelpTagsDisplayed(); HMDisplayTag, HMHideTag, HMHideTagWithOptions
// and the content callbacks' installers (HMInstallControlContentCallback and the window, menu title and menu item
// ones) answer noErr, nothing shown.
namespace {
int32_t helpTagDelay = 500;  // milliseconds
bool helpTagsDisplayed = true;
}  // namespace
B32_THUNK(_HMSetTagDelay) {
    helpTagDelay = c.args.i32();
    c.ret(0);
}
B32_THUNK(_HMGetTagDelay) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, helpTagDelay);
    c.ret(0);
}
B32_THUNK(_HMSetHelpTagsDisplayed) {
    helpTagsDisplayed = c.args.u32() & 0xFF;
    c.ret(0);
}
B32_THUNK(_HMAreHelpTagsDisplayed) { c.ret(helpTagsDisplayed ? 1 : 0); }
B32_THUNK(_HMDisplayTag) { c.ret(0); }
B32_THUNK(_HMHideTag) { c.ret(0); }
B32_THUNK(_HMHideTagWithOptions) { c.ret(0); }
B32_THUNK(_HMInstallControlContentCallback) { c.ret(0); }
B32_THUNK(_HMInstallWindowContentCallback) { c.ret(0); }
B32_THUNK(_HMInstallMenuTitleContentCallback) { c.ret(0); }
B32_THUNK(_HMInstallMenuItemContentCallback) { c.ret(0); }
// OSStatus HMGetHelpMenu(MenuRef *, MenuItemIndex *firstCustomItem): the Help menu (kHMHelpMenuID, -16490,
// MacHelp.h), empty, made once, for a program to add its items to (CrossCards).
B32_THUNK(_HMGetHelpMenu) {
    GuestAddr menuOut = c.args.ptr(), firstOut = c.args.ptr();
    constexpr int16_t kHelpMenuID = -16490;
    GuestAddr handle;
    if (auto it = menusById.find(kHelpMenuID); it != menusById.end()) {
        handle = it->second;
    } else {
        auto *menu = new CMenu;
        menu->menu = [[NSMenu alloc] initWithTitle:@"Help"];
        menu->menu.autoenablesItems = NO;
        const uint8_t info[19] = {0xBF, 0x96, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 4, 'H', 'e', 'l', 'p'};
        handle = registerMenu(c, menu, kHelpMenuID, info, sizeof info);
    }
    CMenu *menu = menuOf(handle);
    if (menuOut) c.mem.write<uint32_t>(menuOut, handle);
    if (firstOut) c.mem.write<uint16_t>(firstOut, uint16_t(menu ? menu->menu.numberOfItems + 1 : 1));
    c.ret(0);
}
// void GetMenuItemText(MenuRef, MenuItemIndex, Str255), SetMenuItemText(MenuRef, MenuItemIndex, ConstStr255Param):
// the item's title, in Mac Roman (CrossCards keeps its scenarios' names in a pop-up menu and reads the chosen one).
B32_THUNK(_GetMenuItemText) {
    NSMenuItem *item = itemArg(c);
    GuestAddr out = c.args.ptr();
    if (!out) return;
    NSData *bytes = [(item ? item.title : @"") dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    uint8_t length = uint8_t(std::min<NSUInteger>(bytes.length, 255));
    c.mem.write<uint8_t>(out, length);
    c.mem.copyIn(out + 1, bytes.bytes, length);
}
B32_THUNK(_SetMenuItemText) {
    NSMenuItem *item = itemArg(c);
    GuestAddr text = c.args.ptr();
    if (!item || !text) return;
    NSString *title = [[[NSString alloc] initWithBytes:c.mem.ptr<char>(text + 1) length:c.mem.read<uint8_t>(text)
                                              encoding:NSMacOSRomanStringEncoding] autorelease];
    item.title = title ?: @"";
}
@interface B32MenuChoice : NSObject {
@public
    NSInteger chosen;
}
@end
@implementation B32MenuChoice
- (void)choose:(NSMenuItem *)item { chosen = [item.menu indexOfItem:item] + 1; }
@end
namespace {
std::deque<int> scriptedMenuItems;
// A point of the program's screen on the Mac's, in AppKit's coordinates (quartzToGuest's way back).
NSPoint deskToScreen(int top, int left) {
    NSPoint quartz = NSMakePoint(left + deskOffset.x, top + deskOffset.y);
    if (NSWindow *ns = fullScreenWindow) {
        const NSRect content = [ns contentRectForFrameRect:ns.frame], from = fullScreenContentFrom;
        if (from.size.width > 0 && from.size.height > 0) {
            const CGFloat scale = std::min(content.size.width / from.size.width, content.size.height / from.size.height);
            const CGFloat x = content.origin.x + (content.size.width - from.size.width * scale) / 2;
            const CGFloat y = screenTop() - NSMaxY(content) + (content.size.height - from.size.height * scale) / 2;
            quartz = NSMakePoint(x + (quartz.x - from.origin.x) * scale, y + (quartz.y - from.origin.y) * scale);
        }
    }
    return NSMakePoint(quartz.x, screenTop() - quartz.y);
}
}  // namespace
namespace b32::appkit {
GuestAddr menuWithID(Call &c, int16_t id) { return menuFromResource(c, id); }
int menuItemCount(GuestAddr menu) {
    CMenu *m = menuOf(menu);
    return m ? int(m->menu.numberOfItems) : 0;
}
std::string menuItemTitle(GuestAddr menu, int item) {
    CMenu *m = menuOf(menu);
    if (!m || item < 1 || item > m->menu.numberOfItems) return "";
    NSData *bytes = [[m->menu itemAtIndex:item - 1].title dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    return std::string(static_cast<const char *>(bytes.bytes), bytes.length);
}
void scriptedMenuItem(int item) { scriptedMenuItems.push_back(item); }
int popUpMenu(GuestAddr handle, int top, int left, int item) {
    CMenu *m = menuOf(handle);
    if (!m || !m->menu.numberOfItems) return 0;
    if (getenv("B32_CLICKS")) {  // a run with scripted input: no menu on the screen of someone who may be using the Mac
        std::string titles;
        for (int i = 1; i <= m->menu.numberOfItems; i++) titles += " '" + menuItemTitle(handle, i) + "'";
        const int chosen = scriptedMenuItems.empty() ? 0 : scriptedMenuItems.front();
        if (!scriptedMenuItems.empty()) scriptedMenuItems.pop_front();
        log("pop-up menu with item %d at %d,%d:%s; the scripted choice is %d", item, left, top, titles.c_str(), chosen);
        return chosen >= 1 && chosen <= m->menu.numberOfItems && [m->menu itemAtIndex:chosen - 1].enabled ? chosen : 0;
    }
    __block int chosen = 0;
    runOnMainThread(^{
        // A copy, as the menu may be in the menu bar with its items' actions.
        NSMenu *shown = [[m->menu copy] autorelease];
        shown.autoenablesItems = NO;
        B32MenuChoice *choice = [[[B32MenuChoice alloc] init] autorelease];
        for (NSInteger i = 0; i < shown.numberOfItems; i++) {
            NSMenuItem *entry = [shown itemAtIndex:i];
            entry.enabled = [m->menu itemAtIndex:i].enabled;
            if (!entry.submenu) entry.target = choice, entry.action = @selector(choose:);
        }
        NSMenuItem *at = item >= 1 && item <= shown.numberOfItems ? [shown itemAtIndex:item - 1] : nil;
        [shown popUpMenuPositioningItem:at atLocation:deskToScreen(top, left) inView:nil];
        chosen = int(choice->chosen);
    });
    return chosen;
}
}  // namespace b32::appkit
namespace {
// The last pop-up or menu bar choice: the menu's id in the high word and the item in the low one.
uint32_t menuResult(GuestAddr menu, int item) { return item ? uint32_t(uint16_t(menuIdOf(menu))) << 16 | uint32_t(item) : 0; }
}  // namespace
// long PopUpMenuSelect(MenuRef, short top, short left, short popUpItem): the menu with that item's top left at the point
// (global), and what is chosen in it: the menu's id in the high word and the item in the low one, or 0.
B32_THUNK(_PopUpMenuSelect) {
    GuestAddr menu = c.args.ptr();
    const int top = int16_t(c.args.u32()), left = int16_t(c.args.u32()), item = int16_t(c.args.u32());
    c.ret(menuResult(menu, b32::appkit::popUpMenu(menu, top, left, item)));
}
// OSStatus InitContextualMenus(void); Boolean IsShowContextualMenuClick(const EventRecord *): a mouse-down (what 1) with
// the control key (0x1000 in modifiers, at 14); OSStatus ContextualMenuSelect(MenuRef, Point, Boolean reserved, UInt32
// helpType, ConstStr255Param helpString, const AEDesc *selection, UInt32 *type, SInt16 *menuID, UInt16 *item): the menu,
// with no plug-in's items added (MacMAME's game list).
B32_THUNK(_InitContextualMenus) { c.ret(0); }
B32_THUNK(_IsShowContextualMenuClick) {
    GuestAddr event = c.args.ptr();
    c.ret(event && c.mem.read<uint16_t>(event) == 1 && (c.mem.read<uint16_t>(event + 14) & 0x1000) ? 1 : 0);
}
B32_THUNK(_ContextualMenuSelect) {
    GuestAddr menu = c.args.ptr();
    const uint32_t point = c.args.u32();
    c.args.u32();
    c.args.u32();
    c.args.ptr();
    c.args.ptr();
    GuestAddr type = c.args.ptr(), menuID = c.args.ptr(), item = c.args.ptr();
#if defined(B32_GUEST_BIG_ENDIAN)
    const int top = int16_t(point >> 16), left = int16_t(point & 0xFFFF);
#else
    const int top = int16_t(point & 0xFFFF), left = int16_t(point >> 16);
#endif
    const uint32_t chosen = menuResult(menu, b32::appkit::popUpMenu(menu, top, left, 0));
    if (type) c.mem.write<uint32_t>(type, chosen & 0xFFFF ? 1 : 0);  // kCMMenuItemSelected, kCMNothingSelected
    if (menuID) c.mem.write<uint16_t>(menuID, uint16_t(chosen >> 16));
    if (item) c.mem.write<uint16_t>(item, uint16_t(chosen));
    c.ret(chosen & 0xFFFF ? 0 : uint32_t(-128));  // userCanceledErr
}
// long MenuSelect(Point): the item chosen in the Mac's menu bar that made the mouse-down being handled (menu id high,
// item low), else 0. long MenuChoice(void): the same.
namespace {
uint32_t lastMenuSelected = 0;  // what MenuSelect gave last, for MenuChoice
}  // namespace
B32_THUNK(_MenuSelect) {
    c.args.u32();
    uint32_t choice = lastMenuChoice;
    lastMenuChoice = 0;
    if (menusByPress.pressed && menusByPress.changed && !menusByPress.on) {
        menusByPress.on = true;
        log("the menus: this program enables its items as the menu bar is pressed");
    }
    if (menusByPress.on) {
        for (auto &[handle, menu] : menus)
            for (NSMenuItem *item in menu->menu.itemArray) {
                const bool enabled = itemEnabled(item);
                if (item.enabled != enabled) item.enabled = enabled;
                // The choice was made in a menu from before: an item the program has dimmed now is none.
                if (choice && !enabled && choice == menuResult(handle, uint32_t([menu->menu indexOfItem:item]) + 1)) choice = 0;
            }
    }
    menusByPress.pressed = false;
    lastMenuSelected = choice;
    c.ret(choice);
}
B32_THUNK(_MenuChoice) { c.ret(lastMenuSelected); }
// MenuID GetMenuID(MenuRef): from its MenuInfo record, as NewMenu and GetMenu wrote it.
B32_THUNK(_GetMenuID) {
    GuestAddr h = c.args.ptr();
    c.ret(uint32_t(int32_t(menuIdOf(h))));
}
// The Menu Manager's item calls REALbasic's runtime sets its menus up with (Walking Stick, Turing Time); its "newHome"
// assertion failed when GetIndMenuItemWithCommandID found no item for a command it had set.
// OSStatus SetMenuItemCommandID(MenuRef, MenuItemIndex, MenuCommand): the item's tag, as GetMenuItemCommandID reads.
B32_THUNK(_SetMenuItemCommandID) {
    NSMenuItem *item = itemArg(c);
    uint32_t command = c.args.u32();
    if (item) item.tag = NSInteger(command);
    c.ret(item ? 0 : uint32_t(-5604));  // menuItemNotFoundErr
}
// OSErr SetMenuItemRefCon(MenuRef, MenuItemIndex, UInt32) and GetMenuItemRefCon(MenuRef, MenuItemIndex, UInt32 *): the
// value kept as the item's represented object.
B32_THUNK(_SetMenuItemRefCon) {
    NSMenuItem *item = itemArg(c);
    uint32_t refCon = c.args.u32();
    if (item) item.representedObject = @(refCon);
    c.ret(item ? 0 : uint32_t(-5604));  // menuItemNotFoundErr
}
B32_THUNK(_GetMenuItemRefCon) {
    NSMenuItem *item = itemArg(c);
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, item ? uint32_t([item.representedObject unsignedIntValue]) : 0);
    c.ret(item ? 0 : uint32_t(-5604));
}
// OSErr GetMenuItemTextEncoding(MenuRef, MenuItemIndex, TextEncoding *): Mac Roman (0), the encoding the Pascal-string
// calls here use.
B32_THUNK(_GetMenuItemTextEncoding) {
    NSMenuItem *item = itemArg(c);
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(item ? 0 : uint32_t(-5604));
}
// OSStatus GetMenuTrackingData(MenuRef, MenuTrackingData *): menuNotFoundErr (MacErrors.h), which Menus.h gives when
// the menu is not open: the program's menus are shown by AppKit and are never tracked as Carbon's.
B32_THUNK(_GetMenuTrackingData) {
    c.args.ptr();
    c.args.ptr();
    c.ret(uint32_t(-5620));
}
// void SetMenuID(MenuRef, MenuID): into the MenuInfo record, where GetMenuID reads it.
B32_THUNK(_SetMenuID) {
    GuestAddr h = c.args.ptr();
    int16_t id = int16_t(c.args.u32());
    if (GuestAddr record = h ? c.mem.read<uint32_t>(h) : 0) c.mem.write<int16_t>(record, id);
}
// OSStatus SetMenuItemModifiers(MenuRef, MenuItemIndex, UInt8): kMenuShiftModifier 1, kMenuOptionModifier 2,
// kMenuControlModifier 4, kMenuNoCommandModifier 8 (Menus.h), as the key equivalent's modifiers.
namespace {
NSEventModifierFlags menuModifiers(uint8_t modifiers) {
    NSEventModifierFlags mask = (modifiers & 8) ? 0 : NSEventModifierFlagCommand;
    if (modifiers & 1) mask |= NSEventModifierFlagShift;
    if (modifiers & 2) mask |= NSEventModifierFlagOption;
    if (modifiers & 4) mask |= NSEventModifierFlagControl;
    return mask;
}
}  // namespace
B32_THUNK(_SetMenuItemModifiers) {
    NSMenuItem *item = itemArg(c);
    uint8_t modifiers = uint8_t(c.args.u32());
    if (item) item.keyEquivalentModifierMask = menuModifiers(modifiers);
    c.ret(item ? 0 : uint32_t(-5604));
}
// OSStatus GetMenuItemModifiers(MenuRef, MenuItemIndex, UInt8 *)
B32_THUNK(_GetMenuItemModifiers) {
    NSMenuItem *item = itemArg(c);
    GuestAddr out = c.args.ptr();
    uint8_t modifiers = 0;
    if (item) {
        NSEventModifierFlags mask = item.keyEquivalentModifierMask;
        if (!(mask & NSEventModifierFlagCommand)) modifiers |= 8;
        if (mask & NSEventModifierFlagShift) modifiers |= 1;
        if (mask & NSEventModifierFlagOption) modifiers |= 2;
        if (mask & NSEventModifierFlagControl) modifiers |= 4;
    }
    if (out) c.mem.write<uint8_t>(out, modifiers);
    c.ret(item ? 0 : uint32_t(-5604));
}
// void SetItemStyle(MenuRef, MenuItemIndex, StyleParameter): QuickDraw's bold (1), italic (2) and underline (4) as
// the item's attributed title.
B32_THUNK(_SetItemStyle) {
    NSMenuItem *item = itemArg(c);
    uint32_t style = c.args.u32() & 0xff;
    if (!item) return;
    if (!style) {
        item.attributedTitle = nil;
        return;
    }
    NSFont *font = [NSFont menuFontOfSize:0];
    NSFontTraitMask traits = 0;
    if (style & 1) traits |= NSBoldFontMask;
    if (style & 2) traits |= NSItalicFontMask;
    if (traits) font = [NSFontManager.sharedFontManager convertFont:font toHaveTrait:traits];
    NSMutableDictionary *attributes = [NSMutableDictionary dictionaryWithObject:font forKey:NSFontAttributeName];
    if (style & 4) attributes[NSUnderlineStyleAttributeName] = @(NSUnderlineStyleSingle);
    item.attributedTitle = [[[NSAttributedString alloc] initWithString:item.title attributes:attributes] autorelease];
}
// OSStatus SetMenuItemTextWithCFString(MenuRef, MenuItemIndex, CFStringRef), SetMenuTitleWithCFString(MenuRef,
// CFStringRef), CopyMenuItemTextAsCFString(MenuRef, MenuItemIndex, CFStringRef *)
B32_THUNK(_SetMenuItemTextWithCFString) {
    NSMenuItem *item = itemArg(c);
    id text = object(c);
    if (item) item.title = [text isKindOfClass:[NSString class]] ? (NSString *)text : @"";
    c.ret(item ? 0 : uint32_t(-5604));
}
// StringPtr GetMenuTitle(MenuRef, Str255 title) and void SetMenuTitle(MenuRef, ConstStr255Param): the title as a
// Mac Roman Pascal string (Menus.h; Mike's Marbles sets its menus' titles from strings of its own).
B32_THUNK(_GetMenuTitle) {
    CMenu *menu = menuOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(0);
    NSData *bytes = [(menu && menu->menu.title ? menu->menu.title : @"") dataUsingEncoding:NSMacOSRomanStringEncoding
                                                                    allowLossyConversion:YES];
    uint8_t length = uint8_t(std::min<NSUInteger>(bytes.length, 255));
    c.mem.write<uint8_t>(out, length);
    c.mem.copyIn(out + 1, bytes.bytes, length);
    c.ret(out);
}
B32_THUNK(_SetMenuTitle) {
    CMenu *menu = menuOf(c.args.ptr());
    GuestAddr text = c.args.ptr();
    c.ret(menu && text ? 0 : uint32_t(-50));
    if (!menu || !text) return;
    NSString *title = [[[NSString alloc] initWithBytes:c.mem.ptr<char>(text + 1) length:c.mem.read<uint8_t>(text)
                                              encoding:NSMacOSRomanStringEncoding] autorelease];
    menu->menu.title = title ?: @"";
}
B32_THUNK(_SetMenuTitleWithCFString) {
    CMenu *menu = menuOf(c.args.ptr());
    id text = object(c);
    if (menu) menu->menu.title = [text isKindOfClass:[NSString class]] ? (NSString *)text : @"";
    c.ret(menu ? 0 : uint32_t(-50));
}
B32_THUNK(_CopyMenuItemTextAsCFString) {
    NSMenuItem *item = itemArg(c);
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, item ? bridge(c).toGuest([item.title copy]) : 0);
    c.ret(item ? 0 : uint32_t(-5604));
}
// OSStatus ChangeMenuItemAttributes(MenuRef, MenuItemIndex, MenuItemAttributes set, MenuItemAttributes clear):
// kMenuItemAttrDisabled (bit 0), kMenuItemAttrHidden (5) and kMenuItemAttrSeparator (6), Menus.h; a separator item
// is replaced by NSMenuItem's own, keeping its tag.
B32_THUNK(_ChangeMenuItemAttributes) {
    CMenu *menu = menuOf(c.args.ptr());
    int index = c.args.i32() & 0xffff;
    uint32_t set = c.args.u32(), clear = c.args.u32();
    NSMenuItem *item = itemOf(menu, index);
    if (!item) return c.ret(uint32_t(-5604));
    if (set & 1) setItemEnabled(item, false);
    if (clear & 1) setItemEnabled(item, true);
    if (set & (1 << 5)) item.hidden = YES;
    if (clear & (1 << 5)) item.hidden = NO;
    if ((set & (1 << 6)) && !item.separatorItem) {
        NSMenuItem *separator = [NSMenuItem separatorItem];
        separator.tag = item.tag;
        [menu->menu removeItemAtIndex:index - 1];
        [menu->menu insertItem:separator atIndex:index - 1];
    }
    c.ret(0);
}
// Menu item properties (Get/SetMenuItemProperty, GetMenuItemPropertySize, RemoveMenuItemProperty): bytes kept by menu,
// item, creator and tag. menuPropertyNotFoundErr (-5603) for one never set.
namespace {
std::mutex menuPropertiesLock;
std::map<std::tuple<GuestAddr, int, uint32_t, uint32_t>, std::vector<uint8_t>> menuProperties;
}  // namespace
B32_THUNK(_SetMenuItemProperty) {
    GuestAddr menu = c.args.ptr();
    int item = c.args.i32() & 0xffff;
    uint32_t creator = c.args.u32(), tag = c.args.u32(), size = c.args.u32();
    GuestAddr data = c.args.ptr();
    std::vector<uint8_t> bytes(size);
    if (size && data) std::memcpy(bytes.data(), c.mem.ptr<uint8_t>(data), size);
    std::lock_guard guard(menuPropertiesLock);
    menuProperties[{menu, item, creator, tag}] = std::move(bytes);
    c.ret(0);
}
B32_THUNK(_GetMenuItemProperty) {
    GuestAddr menu = c.args.ptr();
    int item = c.args.i32() & 0xffff;
    uint32_t creator = c.args.u32(), tag = c.args.u32(), size = c.args.u32();
    GuestAddr actual = c.args.ptr(), out = c.args.ptr();
    std::lock_guard guard(menuPropertiesLock);
    auto it = menuProperties.find({menu, item, creator, tag});
    if (it == menuProperties.end()) return c.ret(uint32_t(-5603));
    uint32_t n = std::min<uint32_t>(size, uint32_t(it->second.size()));
    if (out && n) c.mem.copyIn(out, it->second.data(), n);
    if (actual) c.mem.write<uint32_t>(actual, uint32_t(it->second.size()));
    c.ret(0);
}
B32_THUNK(_GetMenuItemPropertySize) {
    GuestAddr menu = c.args.ptr();
    int item = c.args.i32() & 0xffff;
    uint32_t creator = c.args.u32(), tag = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(menuPropertiesLock);
    auto it = menuProperties.find({menu, item, creator, tag});
    if (it == menuProperties.end()) return c.ret(uint32_t(-5603));
    if (out) c.mem.write<uint32_t>(out, uint32_t(it->second.size()));
    c.ret(0);
}
B32_THUNK(_RemoveMenuItemProperty) {
    GuestAddr menu = c.args.ptr();
    int item = c.args.i32() & 0xffff;
    uint32_t creator = c.args.u32(), tag = c.args.u32();
    std::lock_guard guard(menuPropertiesLock);
    c.ret(menuProperties.erase({menu, item, creator, tag}) ? 0 : uint32_t(-5603));
}
// --- the root menu and hierarchical menus (Qt 4's menu bar, QtMutatris) ---------------------------------------------
// A menu item's hierarchical menu (SetMenuItemHierarchicalMenu) is its NSMenuItem's submenu, and its handle is kept on
// the item, since the menu bar takes a submenu away from an item to show it. SetRootMenu makes the root menu's items'
// hierarchical menus the menu bar's, in order.
namespace {
char kHierarchicalKey;
GuestAddr rootMenu = 0;
GuestAddr hierarchicalOf(NSMenuItem *item) {
    NSNumber *handle = item ? objc_getAssociatedObject(item, &kHierarchicalKey) : nil;
    return handle ? GuestAddr(handle.unsignedIntValue) : 0;
}
void setHierarchical(NSMenuItem *item, CMenu *submenu) {
    objc_setAssociatedObject(item, &kHierarchicalKey, submenu ? @(submenu->handle) : nil, OBJC_ASSOCIATION_RETAIN);
    if (!submenu) {
        item.submenu = nil;
        return;
    }
    if (NSMenu *owner = submenu->menu.supermenu)  // a menu is one item's submenu at a time
        for (NSMenuItem *other in owner.itemArray)
            if (other.submenu == submenu->menu) other.submenu = nil;
    item.submenu = submenu->menu;
}
void showRootMenu(Call &c) {
    CMenu *root = menuOf(rootMenu);
    if (!root) return;
    menuBar.clear();
    for (NSMenuItem *item in root->menu.itemArray)
        if (GuestAddr handle = hierarchicalOf(item); handle && !item.hidden) menuBar.push_back(handle);
    showMenuBar();
}
void rootMenuInserted(GuestAddr menu, GuestAddr before) {
    CMenu *root = menuOf(rootMenu), *added = menuOf(menu);
    if (!root || !added) return;
    NSInteger at = root->menu.numberOfItems;
    for (NSInteger i = 0; i < root->menu.numberOfItems; i++) {
        const GuestAddr of = hierarchicalOf([root->menu itemAtIndex:i]);
        if (of == menu) return;
        if (before && of == before) at = i;
    }
    NSMenuItem *item = [[[NSMenuItem alloc] initWithTitle:added->menu.title ?: @"" action:nil keyEquivalent:@""] autorelease];
    [root->menu insertItem:item atIndex:at];
    setHierarchical(item, added);
}
void rootMenuDeleted(int16_t id) {
    CMenu *root = menuOf(rootMenu);
    if (!root) return;
    for (NSInteger i = root->menu.numberOfItems - 1; i >= 0; i--)
        if (const GuestAddr of = hierarchicalOf([root->menu itemAtIndex:i]); of && menuIdOf(of) == id) [root->menu removeItemAtIndex:i];
}
// The item with a command ID in a menu or its hierarchical menus, or (a NULL menu) the root menu's and then any menu's:
// its menu and 1-based index.
bool findCommand(GuestAddr handle, uint32_t command, GuestAddr &menuOut, int &indexOut, int depth = 0) {
    if (!command || depth > 8) return false;
    if (!handle) {
        if (rootMenu && findCommand(rootMenu, command, menuOut, indexOut)) return true;
        for (auto &[h, menu] : menus)
            if (findCommand(h, command, menuOut, indexOut, 8)) return true;
        return false;
    }
    CMenu *menu = menuOf(handle);
    if (!menu) return false;
    NSArray<NSMenuItem *> *items = menu->menu.itemArray;
    for (NSUInteger i = 0; i < items.count; i++)
        if (uint32_t(items[i].tag) == command) return menuOut = handle, indexOut = int(i) + 1, true;
    for (NSMenuItem *item in items)
        if (GuestAddr sub = hierarchicalOf(item); sub && findCommand(sub, command, menuOut, indexOut, depth + 1)) return true;
    return false;
}
}  // namespace
// OSStatus SetRootMenu(MenuRef)
B32_THUNK(_SetRootMenu) {
    GuestAddr handle = c.args.ptr();
    if (!menuOf(handle)) return c.ret(uint32_t(-50));
    rootMenu = handle;
    showRootMenu(c);
    c.ret(0);
}
// OSStatus SetMenuItemHierarchicalMenu(MenuRef, MenuItemIndex, MenuRef or NULL)
B32_THUNK(_SetMenuItemHierarchicalMenu) {
    GuestAddr handle = c.args.ptr();
    NSMenuItem *item = itemOf(menuOf(handle), c.args.i32() & 0xffff);
    GuestAddr sub = c.args.ptr();
    if (!item) return c.ret(uint32_t(-5604));
    setHierarchical(item, menuOf(sub));
    if (handle == rootMenu) showRootMenu(c);
    c.ret(0);
}
// OSStatus GetMenuItemHierarchicalMenu(MenuRef, MenuItemIndex, MenuRef *)
B32_THUNK(_GetMenuItemHierarchicalMenu) {
    NSMenuItem *item = itemArg(c);
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, hierarchicalOf(item));
    c.ret(item ? 0 : uint32_t(-5604));
}
// OSStatus ChangeMenuAttributes(MenuRef, MenuAttributes set, clear): none of them (Menus.h: exclude the mark column,
// no auto-disable, condense separators...) changes a menu here.
B32_THUNK(_ChangeMenuAttributes) { c.ret(menuOf(c.args.ptr()) ? 0 : uint32_t(-50)); }
// OSStatus GetMenuItemAttributes(MenuRef, MenuItemIndex, MenuItemAttributes *): disabled (bit 0), hidden (5) and
// separator (6), the ones ChangeMenuItemAttributes keeps.
B32_THUNK(_GetMenuItemAttributes) {
    NSMenuItem *item = itemArg(c);
    GuestAddr out = c.args.ptr();
    uint32_t attributes = item ? (item.enabled ? 0u : 1u) | (item.hidden ? 1u << 5 : 0u) | (item.separatorItem ? 1u << 6 : 0u) : 0u;
    if (out) c.mem.write<uint32_t>(out, attributes);
    c.ret(item ? 0 : uint32_t(-5604));
}
// OSStatus SetMenuItemData(MenuRef, MenuItemID, Boolean isCommandID, const MenuItemDataRec *): the parts whichData
// (a UInt64, Menus.h) names that a menu item here has: the text (a Pascal string, or a CFString), the mark, the command
// key and its modifiers, enabled, the command ID, the hierarchical menu, the attributes and the refcon. Offsets as an
// i386 build lays the record out (tools/apple-docs/i386layout.py).
B32_THUNK(_SetMenuItemData) {
    GuestAddr handle = c.args.ptr();
    uint32_t itemId = c.args.u32();
    bool isCommand = c.args.u32() & 0xff;
    GuestAddr data = c.args.ptr();
    GuestAddr owner = handle;
    int index = int(itemId & 0xffff);
    if (isCommand && !findCommand(handle, itemId, owner, index)) return c.ret(uint32_t(-5604));
    NSMenuItem *item = itemOf(menuOf(owner), index);
    if (!item || !data) return c.ret(item ? uint32_t(-50) : uint32_t(-5604));
    uint64_t which = c.mem.read<uint32_t>(data) | uint64_t(c.mem.read<uint32_t>(data + 4)) << 32;
    if (which & (1u << 0)) {
        if (GuestAddr text = c.mem.read<uint32_t>(data + 8)) {
            NSString *title = [[[NSString alloc] initWithBytes:c.mem.ptr<uint8_t>(text + 1) length:c.mem.read<uint8_t>(text)
                                                      encoding:NSMacOSRomanStringEncoding] autorelease];
            item.title = title ?: @"";
        }
    }
    if (which & (1u << 17)) {
        id text = c.rt.bridge().toHost(c.mem.read<uint32_t>(data + 66));
        if ([text isKindOfClass:[NSString class]]) item.title = text;
    }
    if (which & (1u << 1)) item.state = c.mem.read<uint16_t>(data + 12) ? NSControlStateValueOn : NSControlStateValueOff;
    if (which & (1u << 2)) {
        uint16_t key = c.mem.read<uint16_t>(data + 14);
        item.keyEquivalent = key > 0x20 && key < 0x7F ? [NSString stringWithFormat:@"%c", tolower(key)] : @"";
    }
    if (which & (1u << 4)) item.keyEquivalentModifierMask = menuModifiers(uint8_t(c.mem.read<uint32_t>(data + 20)));
    if (which & (1u << 6)) item.enabled = c.mem.read<uint8_t>(data + 25) != 0;
    if (which & (1u << 10)) item.tag = NSInteger(c.mem.read<uint32_t>(data + 40));
    if (which & (1u << 13)) setHierarchical(item, menuOf(c.mem.read<uint32_t>(data + 50)));
    if (which & (1u << 15)) item.representedObject = @(c.mem.read<uint32_t>(data + 58));
    if (which & (1u << 16)) {
        uint32_t attributes = c.mem.read<uint32_t>(data + 62);
        item.enabled = !(attributes & 1);
        item.hidden = (attributes & (1u << 5)) != 0;
    }
    if (owner == rootMenu) showRootMenu(c);
    c.ret(0);
}
// OSStatus SetMenuCommandProperty(MenuRef, MenuCommand, creator, tag, ByteCount, const void *) and
// GetMenuCommandProperty(MenuRef, MenuCommand, creator, tag, ByteCount, ByteCount *, void *): the property of the item
// with that command (in the menu or its hierarchical menus; a NULL menu, any), kept as SetMenuItemProperty keeps it.
// Qt 4 finds a menu item's QAction so when the item is chosen.
B32_THUNK(_SetMenuCommandProperty) {
    GuestAddr handle = c.args.ptr();
    uint32_t command = c.args.u32(), creator = c.args.u32(), tag = c.args.u32(), size = c.args.u32();
    GuestAddr data = c.args.ptr();
    GuestAddr owner = 0;
    int index = 0;
    if (!findCommand(handle, command, owner, index)) return c.ret(uint32_t(-5604));
    std::vector<uint8_t> bytes(size);
    if (size && data) std::memcpy(bytes.data(), c.mem.ptr<uint8_t>(data), size);
    std::lock_guard guard(menuPropertiesLock);
    menuProperties[{owner, index, creator, tag}] = std::move(bytes);
    c.ret(0);
}
B32_THUNK(_GetMenuCommandProperty) {
    GuestAddr handle = c.args.ptr();
    uint32_t command = c.args.u32(), creator = c.args.u32(), tag = c.args.u32(), size = c.args.u32();
    GuestAddr actual = c.args.ptr(), out = c.args.ptr();
    GuestAddr owner = 0;
    int index = 0;
    if (!findCommand(handle, command, owner, index)) return c.ret(uint32_t(-5604));
    std::lock_guard guard(menuPropertiesLock);
    auto it = menuProperties.find({owner, index, creator, tag});
    if (it == menuProperties.end()) return c.ret(uint32_t(-5603));
    uint32_t n = std::min<uint32_t>(size, uint32_t(it->second.size()));
    if (out && n) c.mem.copyIn(out, it->second.data(), n);
    if (actual) c.mem.write<uint32_t>(actual, uint32_t(it->second.size()));
    c.ret(0);
}
// OSErr SetMenuItemIconHandle(MenuRef, MenuItemIndex, UInt8 type, Handle): no icons in the menus here.
B32_THUNK(_SetMenuItemIconHandle) { c.ret(0); }
// void DisableScreenUpdates(void), EnableScreenUpdates(void): the window server's own updates aren't held.
B32_THUNK(_DisableScreenUpdates) { c.ret(0); }
B32_THUNK(_EnableScreenUpdates) { c.ret(0); }
// OSStatus GetWindowClass(WindowRef, WindowClass *): CreateNewWindow's, else a document window (6).
B32_THUNK(_GetWindowClass) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, w ? w->windowClass : 6);
    c.ret(w ? 0 : uint32_t(-5600));
}
// OSStatus HIWindowChangeClass(WindowRef, WindowClass): the class GetWindowClass gives from then on; the AppKit window
// keeps its look and level (Qt 4 changes its windows' class after making them: QtMutatris).
B32_THUNK(_HIWindowChangeClass) {
    CWindow *w = windowOf(c.args.ptr());
    uint32_t windowClass = c.args.u32();
    if (!w) return c.ret(uint32_t(-5600));  // errInvalidWindowRef
    w->windowClass = windowClass;
    c.ret(0);
}
// Boolean IsWindowLatentVisible(WindowRef, WindowLatentVisibility *): whether it is on screen; no latent state (0).
B32_THUNK(_IsWindowLatentVisible) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    __block bool visible = false;
    if (w) runOnMainThread(^{ visible = w->window.visible; });
    c.ret(visible ? 1 : 0);
}
// OSStatus GetWindowAttributes(WindowRef, WindowAttributes *), ChangeWindowAttributes(WindowRef, set, clear): the close
// box (bit 0), zoom (1, 2), collapse box (3) and resizing (4), MacWindows.h, read from and made the window's style.
B32_THUNK(_GetWindowAttributes) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    uint32_t attributes = 0;
    if (w) {
        NSWindowStyleMask style = w->window.styleMask;
        if (style & NSWindowStyleMaskClosable) attributes |= 1 << 0;
        if (style & NSWindowStyleMaskMiniaturizable) attributes |= 1 << 3;
        if (style & NSWindowStyleMaskResizable) attributes |= 1 << 1 | 1 << 2 | 1 << 4;
        // kWindowCompositingAttribute and kWindowStandardHandlerAttribute (REALbasic's HTMLViewer throws an exception in a
        // window without the first: Bazinga).
        if (w->compositing) attributes |= 1 << 19;
        if (w->standardHandler) attributes |= 1 << 25;
    }
    if (out) c.mem.write<uint32_t>(out, attributes);
    c.ret(w ? 0 : uint32_t(-5600));  // errInvalidWindowRef
}
// OSStatus GetWindowFeatures(WindowRef, UInt32 *): what the window's definition can do (MacWindows.h): a title bar
// (kWindowHasTitleBar 1 << 6) on a titled window, grow (1 << 0) and zoom (1 << 1) on a resizable one, collapse (1 << 2)
// on a miniaturizable one, and regions, drag hilite, the modified bit, the title's measure and a colour port
// (1 << 4, 7, 8, 11) on every window, as the standard definitions answer. Heat Stroke (REALbasic) asks.
B32_THUNK(_GetWindowFeatures) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    uint32_t features = 0;
    if (w) {
        NSWindowStyleMask style = w->window.styleMask;
        features = 1 << 4 | 1 << 7 | 1 << 8 | 1 << 11 | 2;
        if (style & NSWindowStyleMaskTitled) features |= 1 << 6;
        if (style & NSWindowStyleMaskResizable) features |= 1 << 0 | 1 << 1;
        if (style & NSWindowStyleMaskMiniaturizable) features |= 1 << 2;
    }
    if (out) c.mem.write<uint32_t>(out, features);
    c.ret(w ? 0 : uint32_t(-5600));  // errInvalidWindowRef
}
B32_THUNK(_ChangeWindowAttributes) {
    CWindow *w = windowOf(c.args.ptr());
    uint32_t set = c.args.u32(), clear = c.args.u32();
    if (!w) return c.ret(uint32_t(-5600));
    NSWindow *window = w->window;
    runOnMainThread(^{
        NSWindowStyleMask style = window.styleMask;
        if (style & NSWindowStyleMaskTitled) {  // a borderless window takes none of these
            auto apply = [&](uint32_t bits, NSWindowStyleMask flag) {
                if (set & bits) style |= flag;
                if (clear & bits) style &= ~flag;
            };
            apply(1 << 0, NSWindowStyleMaskClosable);
            apply(1 << 3, NSWindowStyleMaskMiniaturizable);
            apply(1 << 4, NSWindowStyleMaskResizable);
            window.styleMask = style;
        }
    });
    c.ret(0);
}
B32_THUNK(_GetMenuItemCommandID) {
    NSMenuItem *item = itemArg(c);
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, item ? uint32_t(item.tag) : 0);
    c.ret(0);
}

// --- events -------------------------------------------------------------------------------

// OSStatus InstallEventHandler(target, handler, count, const EventTypeSpec *types, user, EventHandlerRef *out)
// kEventAppActivated (class 'appl', kind 1) and kEventAppDeactivated (2), to all the application target's handlers for
// them (CarbonEvents.h), when the Mac activates and deactivates the application, from the main run loop, as an event
// waits in the queue for the program's loop. The activation at the start waits for the first handler: Apeiron X's
// Sparkle bridge runs the event loop until its handler for the activation ends it. With B32_ASSUME_ACTIVE the
// application is active from the start and stays so.
namespace {
bool activationOwed = getenv("B32_ASSUME_ACTIVE") != nullptr;
bool hasActivationHandler(uint32_t kind) {
    auto at = targets.find(applicationTarget);
    if (!applicationTarget || at == targets.end()) return false;
    for (Handler *h : at->second->handlers)
        for (auto [cls, k] : h->types)
            if (cls == kClassApplication && k == kind) return true;
    return false;
}
void queueActivation(uint32_t kind) {
    if (!hasActivationHandler(kind)) {
        activationOwed = kind == 1;
        return;
    }
    activationOwed = false;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        auto at = targets.find(applicationTarget);
        if (at == targets.end()) return;
        Runtime &rt = b32::objc::Bridge::shared()->runtime();
        GuestAddr event = makeEvent(rt, kClassApplication, kind);
        static const GuestAddr callRef = rt.heap().calloc(1, 16);
        std::vector<std::pair<GuestAddr, GuestAddr>> calls;  // copied: a handler may remove itself
        for (Handler *h : at->second->handlers)
            for (auto [cls, k] : h->types)
                if (cls == kClassApplication && k == kind) calls.push_back({h->function, h->user});
        if (getenv("B32_TRACE_EVENTS")) log("kEventApp%s to %zu handlers", kind == 1 ? "Activated" : "Deactivated", calls.size());
        for (auto [function, user] : calls) Runtime::threadCpu().call(function, {callRef, event, user});
        releaseEvent(rt, event);
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
__attribute__((constructor)) void followActivation() {
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *) {
        if (NSApp.active) queueActivation(1);
    }];
    if (getenv("B32_ASSUME_ACTIVE")) return;
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidResignActiveNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *) { queueActivation(2); }];
}
}  // namespace
B32_THUNK(_InstallEventHandler) {
    GuestAddr target = c.args.ptr(), function = c.args.ptr();
    uint32_t count = c.args.u32();
    GuestAddr list = c.args.ptr(), user = c.args.u32(), out = c.args.ptr();
    // "You can only install a specific handler once": the same function and user data on a target that has them is
    // eventHandlerAlreadyInstalledErr (CarbonEventsCore.h). Torque Game Builder installs its whole set again when it
    // sets the video mode, and with both sets each press ran twice (Harmonic Convergence started two games at once).
    if (auto at = targets.find(target); at != targets.end())
        for (Handler *h : at->second->handlers)
            if (h->function == function && h->user == user) {
                if (getenv("B32_TRACE_EVENTS")) log("InstallEventHandler on 0x%x: 0x%x with 0x%x is there already", target, function, user);
                return c.ret(uint32_t(-9866));
            }
    auto *handler = new Handler{function, user, newHandle(c), {}};
    for (uint32_t i = 0; i < count; i++) handler->types.push_back({c.mem.read<uint32_t>(list + i * 8), c.mem.read<uint32_t>(list + i * 8 + 4)});
    // B32_TRACE_EVENTS=1: each handler, its target and the events it takes.
    if (getenv("B32_TRACE_EVENTS")) {
        std::string kinds;
        for (auto [cls, kind] : handler->types) {
            char text[16];
            std::snprintf(text, sizeof text, " %c%c%c%c/%u", char(cls >> 24), char(cls >> 16), char(cls >> 8), char(cls), kind);
            kinds += text;
        }
        const char *what = target == applicationTarget ? "application" : windows.count(target) ? "window" : "other";
        for (auto &[h, w] : windows) if (w->target == target) what = "window";
        log("InstallEventHandler on 0x%x (%s):%s", target, what, kinds.c_str());
    }
    auto it = targets.find(target);
    if (it != targets.end()) it->second->handlers.push_back(handler);
    if (activationOwed && target == applicationTarget && hasActivationHandler(1)) queueActivation(1);
    if (out) c.mem.write<uint32_t>(out, handler->ref);
    c.ret(0);
}
B32_THUNK(_RemoveEventHandler) {
    GuestAddr ref = c.args.ptr();
    for (auto &[address, target] : targets)
        std::erase_if(target->handlers, [ref](Handler *h) { return h->ref == ref; });
    c.ret(0);
}
namespace {
void changeTypes(Call &c, bool add) {
    GuestAddr ref = c.args.ptr();
    uint32_t count = c.args.u32();
    GuestAddr list = c.args.ptr();
    for (auto &[address, target] : targets)
        for (Handler *h : target->handlers) {
            if (h->ref != ref) continue;
            for (uint32_t i = 0; i < count; i++) {
                std::pair<uint32_t, uint32_t> type{c.mem.read<uint32_t>(list + i * 8), c.mem.read<uint32_t>(list + i * 8 + 4)};
                if (add) h->types.push_back(type);
                else std::erase(h->types, type);
            }
        }
    c.ret(0);
}
}  // namespace
B32_THUNK(_AddEventTypesToHandler) { changeTypes(c, true); }
B32_THUNK(_RemoveEventTypesFromHandler) { changeTypes(c, false); }

B32_THUNK(_GetEventClass) {
    auto it = events.find(c.args.ptr());
    c.ret(it != events.end() ? it->second->cls : 0);
}
B32_THUNK(_GetEventKind) {
    auto it = events.find(c.args.ptr());
    c.ret(it != events.end() ? it->second->kind : 0);
}
// Boolean IsShowContextualMenuEvent(EventRef): a mouse-down with the secondary button (kEventParamMouseButton 2) or
// with the control key held (controlKey, 0x1000, in kEventParamKeyModifiers), as Mac OS X opened a contextual menu
// (Real Studio's framework asks of each mouse-down: SquareBid).
B32_THUNK(_IsShowContextualMenuEvent) {
    auto it = events.find(c.args.ptr());
    if (it == events.end() || it->second->cls != fourCC("mous") || it->second->kind != 1) return c.ret(0);
    auto &params = it->second->params;
    uint16_t button = 1;
    uint32_t modifiers = 0;
    if (auto p = params.find(kMouseButtonParam); p != params.end() && p->second.size() >= 2) std::memcpy(&button, p->second.data(), 2);
    if (auto p = params.find(kModifiersParam); p != params.end() && p->second.size() >= 4) std::memcpy(&modifiers, p->second.data(), 4);
    c.ret(button == 2 || (modifiers & 0x1000) ? 1 : 0);
}
// EventTime GetEventTime(EventRef): when the event happened, in seconds since startup (CarbonEventsCore.h); Tiny
// Tumblers asks it of each key press. SetEventTime(EventRef, EventTime) sets it.
B32_THUNK(_GetEventTime) {
    auto it = events.find(c.args.ptr());
    c.retF64(it != events.end() ? it->second->when : 0.0);
}
B32_THUNK(_SetEventTime) {
    auto it = events.find(c.args.ptr());
    double when = c.args.f64();
    if (it != events.end()) it->second->when = when;
    c.ret(it != events.end() ? 0 : uint32_t(-50));  // paramErr
}
// OSStatus GetEventParameter(event, name, desired, actualType *, size, actualSize *, void *data)
// OSStatus SetEventParameter(EventRef, EventParamName, EventParamType, UInt32 size, const void *data): kept
// as the guest wrote it, for GetEventParameter to give back.
B32_THUNK(_SetEventParameter) {
    GuestAddr handle = c.args.ptr();
    uint32_t name = c.args.u32();
    c.args.u32();
    uint32_t size = c.args.u32();
    GuestAddr data = c.args.ptr();
    if (!events.count(handle)) {
        c.ret(uint32_t(-9874));  // eventNotHandledErr
        return;
    }
    std::vector<uint8_t> bytes = c.mem.readArray<uint8_t>(data, size);
    setParamBytes(handle, name, bytes.data(), bytes.size());
    c.ret(0);
}
// EventRef GetCurrentEvent(void): events reach the guest through its handlers, so none is current outside them.
B32_THUNK(_GetCurrentEvent) { c.ret(0); }
B32_THUNK(_GetEventParameter) {
    GuestAddr handle = c.args.ptr();
    uint32_t name = c.args.u32();
    uint32_t desired = c.args.u32();
    GuestAddr actualType = c.args.ptr();
    uint32_t size = c.args.u32();
    GuestAddr actualSize = c.args.ptr(), data = c.args.ptr();
    auto it = events.find(handle);
    if (it == events.end() || !it->second->params.count(name)) {
        if (getenv("B32_TRACE_EVENTS"))
            log("GetEventParameter: no '%c%c%c%c' (as '%c%c%c%c') in event 0x%08x", char(name >> 24), char(name >> 16),
                char(name >> 8), char(name), char(desired >> 24), char(desired >> 16), char(desired >> 8), char(desired), handle);
        c.ret(uint32_t(kEventParamNotFound));
        return;
    }
    auto &stored = it->second->params[name];
    if (getenv("B32_TRACE_EVENT_PARAMS"))
        log("GetEventParameter: '%c%c%c%c' as '%c%c%c%c', %zu bytes, buffer %u", char(name >> 24), char(name >> 16), char(name >> 8),
            char(name), char(desired >> 24), char(desired >> 16), char(desired >> 8), char(desired), stored.size(), size);
    // A point comes as the type asked for: an HIPoint's two floats or a QDPoint's two shorts, vertical first.
    std::vector<uint8_t> bytes = stored;
    if ((desired == kTypeQDPoint && stored.size() == 8) || (desired == kTypeHIPoint && stored.size() == 4)) {
        if (stored.size() == 8) {
            uint32_t words[2];
            std::memcpy(words, stored.data(), 8);
            float values[2];
            for (uint32_t &word : words) word = GuestMemory::inGuestOrder(word);
            std::memcpy(values, words, 8);
            const int16_t point[2] = {GuestMemory::inGuestOrder(int16_t(values[1])), GuestMemory::inGuestOrder(int16_t(values[0]))};
            bytes.assign(reinterpret_cast<const uint8_t *>(point), reinterpret_cast<const uint8_t *>(point) + 4);
        } else {
            int16_t point[2];
            std::memcpy(point, stored.data(), 4);
            const float values[2] = {float(GuestMemory::inGuestOrder(point[1])), float(GuestMemory::inGuestOrder(point[0]))};
            uint32_t words[2];
            std::memcpy(words, values, 8);
            for (uint32_t &word : words) word = GuestMemory::inGuestOrder(word);
            bytes.assign(reinterpret_cast<const uint8_t *>(words), reinterpret_cast<const uint8_t *>(words) + 8);
        }
    }
    // A rectangle too: a QuickDraw one's four shorts (top, left, bottom, right) or an HIRect's four floats (x, y, width, height). Pitch Perfect reads a
    // view's new bounds as an HIRect.
    if (desired == fourCC("hirc") && stored.size() == 8) {
        int16_t q[4];
        std::memcpy(q, stored.data(), 8);
        for (int16_t &v : q) v = GuestMemory::inGuestOrder(v);
        const float values[4] = {float(q[1]), float(q[0]), float(q[3] - q[1]), float(q[2] - q[0])};
        uint32_t words[4];
        std::memcpy(words, values, 16);
        for (uint32_t &word : words) word = GuestMemory::inGuestOrder(word);
        bytes.assign(reinterpret_cast<const uint8_t *>(words), reinterpret_cast<const uint8_t *>(words) + 16);
    } else if (desired == fourCC("qdrt") && stored.size() == 16) {
        uint32_t words[4];
        std::memcpy(words, stored.data(), 16);
        for (uint32_t &word : words) word = GuestMemory::inGuestOrder(word);
        float f[4];
        std::memcpy(f, words, 16);
        const int16_t q[4] = {GuestMemory::inGuestOrder(int16_t(f[1])), GuestMemory::inGuestOrder(int16_t(f[0])),
                              GuestMemory::inGuestOrder(int16_t(f[1] + f[3])), GuestMemory::inGuestOrder(int16_t(f[0] + f[2]))};
        bytes.assign(reinterpret_cast<const uint8_t *>(q), reinterpret_cast<const uint8_t *>(q) + 8);
    }
#if !defined(B32_GUEST_BIG_ENDIAN)
    // Typed characters as typeUTF16ExternalRepresentation have a byte-order mark before them, which that type requires
    // for little-endian text (AEDataModel.h): macOS gives FF FE 61 00 for an a. Gourmania 3 reads four bytes and uses
    // the upper two.
    if (name == kKeyUnicodesParam && desired == fourCC("ut16")) {
        const uint8_t mark[2] = {0xFF, 0xFE};
        bytes.insert(bytes.begin(), mark, mark + 2);
    }
#endif
    if (getenv("B32_TRACE_EVENT_PARAMS") && desired == kTypeQDPoint && bytes.size() == 4) {
        int16_t point[2];
        std::memcpy(point, bytes.data(), 4);
        log("  QDPoint v %d h %d", GuestMemory::inGuestOrder(point[0]), GuestMemory::inGuestOrder(point[1]));
    }
    if (actualType) c.mem.write<uint32_t>(actualType, desired);
    if (actualSize) c.mem.write<uint32_t>(actualSize, uint32_t(bytes.size()));
    if (data) c.mem.copyIn(data, bytes.data(), std::min(uint32_t(bytes.size()), size));
    c.ret(0);
}
B32_THUNK(_CreateEvent) {
    c.args.ptr();
    uint32_t cls = c.args.u32(), kind = c.args.u32();
    c.args.f64();  // when (an EventTime, a double)
    c.args.u32();
    GuestAddr out = c.args.ptr();
    c.mem.write<uint32_t>(out, makeEvent(c.rt, cls, kind));
    c.ret(0);
}
// A window's update the program's handlers leave alone gets the standard window handler's: kEventWindowDrawContent
// sent to the window. Its update region is emptied after either, as EndUpdate empties it.
// The event dispatcher target sends keyboard and text events to the user focus, the key window's target (or the
// frontmost guest window's; its chain goes on to the application's), as Carbon's does: Peggle Deluxe hands each event ReceiveNextEvent gives to the
// dispatcher and has its key handlers on its window, so no key had reached them.
B32_THUNK(_SendEventToEventTarget) {
    GuestAddr event = c.args.ptr(), target = c.args.ptr();
    auto it = events.find(event);
    if (it == events.end()) return c.ret(uint32_t(kEventNotHandled));
    bool toFocus = target && target == dispatcherTarget;
    if (toFocus && (it->second->cls == kClassKeyboard || it->second->cls == kClassTextInput)) {
        // The key window if it is the guest's, else its frontmost visible one (a click on a full-screen picture's
        // window makes that window key; Plants vs. Zombies' Return then went to the application, past its handler).
        __block GuestAddr focus = 0;
        runOnMainThread(^{
            for (NSWindow *ns in NSApp.orderedWindows)
                for (auto &[handle, window] : windows)
                    if (window->window == ns && ns.isVisible && (ns.isKeyWindow || !focus)) {
                        if (ns.isKeyWindow || !focus) focus = window->target;
                        if (ns.isKeyWindow) return;
                    }
        });
        if (focus) target = focus;
    }
    // A mouse event goes to the window under the mouse, then on to the application: pyglet's Carbon windows (Space
    // Train) take clicks with a handler on the window's target, and the application's saw them alone.
    if (toFocus && it->second->cls == kClassMouse)
        if (auto w = it->second->params.find(kWindowRefParam); w != it->second->params.end() && w->second.size() == 4)
            if (CWindow *window = windowOf(GuestMemory::inGuestOrder(*reinterpret_cast<const uint32_t *>(w->second.data()))))
                if (window->target) target = window->target;
    // The handlers on the dispatcher target itself first: Fishdom Harvest Splash takes its clicks and keys there.
    int32_t result = kEventNotHandled;
    if (toFocus && target != dispatcherTarget) result = dispatchTo(event, dispatcherTarget, false);
    if (result == kEventNotHandled) result = dispatchTo(event, target);
    // A press the handlers leave, in a window with the standard window handler: the click in the content that handler sends, as
    // for a program in RunApplicationEventLoop (SpeakToMe's text box takes the focus there). Then MLTE's turn.
    if (toFocus && result == kEventNotHandled && it->second->cls == kClassMouse && it->second->kind == kMouseDown)
        for (auto &[handle, window] : windows) {
            if (window->target != target || !window->standardHandler) continue;
            const GuestAddr pressed = handle;
            NSEvent *press = NSApp.currentEvent;
            if (press.type == NSEventTypeLeftMouseDown && press.window == window->window &&
                NSPointInRect(press.locationInWindow, window->window.contentLayoutRect) && clickContent(window->window.contentView, press, target))
                result = kNoErr;
            if (b32::appkit::mlteClick(c, pressed)) result = kNoErr;
            it = events.find(event);
            break;
        }
    // An Apple event no handler took: the standard application handler gives it to the Apple Event Manager, which
    // calls the program's handler for its class and ID.
    if (result == kEventNotHandled && it->second->cls == kClassAppleEvent && it->second->kind == 1) {
        uint32_t cls = 0, id = 0;
        if (auto p = it->second->params.find(fourCC("evcl")); p != it->second->params.end() && p->second.size() == 4)
            cls = GuestMemory::inGuestOrder(*reinterpret_cast<const uint32_t *>(p->second.data()));
        if (auto p = it->second->params.find(fourCC("evid")); p != it->second->params.end() && p->second.size() == 4)
            id = GuestMemory::inGuestOrder(*reinterpret_cast<const uint32_t *>(p->second.data()));
        auto h = appleEventHandlers.find({cls, id});
        if (h == appleEventHandlers.end()) h = appleEventHandlers.find({cls, '****'});
        if (h == appleEventHandlers.end()) h = appleEventHandlers.find({'****', '****'});
        if (h != appleEventHandlers.end()) result = int32_t(callAppleEventHandler(c.rt, c.cpu, cls, id, h->second.first, h->second.second));
    }
    if (toFocus && it->second->cls == kClassKeyboard && getenv("B32_TRACE_EVENTS"))
        log("dispatched key event %u to target 0x%08x: %d%s", it->second->kind, target, result, it->second->passedOn ? ", passed on" : "");
    // Then the Text Services Manager's turn: raw key handlers get a press "before the Text Services Manager processes
    // them" (Carbon Event Manager Programming Guide), and the press becomes text for the focus, unless a raw handler took it
    // outright. Peggle Deluxe passes every raw key down on with CallNextEventHandler, answers noErr, and has its name field's
    // characters from kEventTextInputUnicodeForKeyEvent alone. wxWidgets answers noErr for the Return it has made a new line
    // of, and the text event then made a second one (Editra). A raw handler's answer is returned; with none, the text
    // handler's: REALbasic's loop passes a key left unhandled on as an EventRecord, and each one typed went into Turing
    // Time's boxes twice.
    if (toFocus && it->second->cls == kClassKeyboard &&
        (it->second->kind == kKeyDown || it->second->kind == kKeyRepeat) && (result == kEventNotHandled || it->second->passedOn)) {
        CEvent *key = it->second;
        auto unicodes = key->params.find(kKeyUnicodesParam);
        uint32_t modifiers = 0;
        if (auto m = key->params.find(kModifiersParam); m != key->params.end() && m->second.size() == 4)
            modifiers = GuestMemory::inGuestOrder(*reinterpret_cast<const uint32_t *>(m->second.data()));
        if (unicodes != key->params.end() && !unicodes->second.empty() && !(modifiers & 0x100)) {  // cmdKey
            GuestAddr text = makeEvent(c.rt, kClassTextInput, kTextInputUnicodeForKeyEvent);
            setParamBytes(text, kTextInputTextParam, unicodes->second.data(), unicodes->second.size());
            setParam<uint32_t>(text, kTextInputKeyEventParam, event);
            int32_t textResult = dispatchTo(text, target);
            // Text the window's handlers leave alone goes to the control with the keyboard focus, as the standard window
            // handler sent it (REALbasic's text fields: Brain Tease II).
            if (textResult == kEventNotHandled)
                for (auto &[handle, window] : windows) {
                    if (window->target != target) continue;
                    auto focus = keyboardFocus.find(handle);
                    if (focus == keyboardFocus.end()) break;
                    CControl *control = controlOf(focus->second);
                    GuestAddr its = control ? control->target : 0;
                    if (auto defined = definedControlTargets.find(focus->second); !its && defined != definedControlTargets.end()) its = defined->second;
                    if (its) textResult = dispatchTo(text, its, false);
                    break;
                }
            // Then MLTE, for the text object with the focus in that window.
            if (textResult == kEventNotHandled)
                for (auto &[handle, window] : windows) {
                    if (window->target != target) continue;
                    std::vector<uint16_t> typed(unicodes->second.size() / 2);
                    std::memcpy(typed.data(), unicodes->second.data(), typed.size() * 2);
                    for (uint16_t &unit : typed) unit = GuestMemory::inGuestOrder(unit);
                    if (b32::appkit::mlteKeys(c, handle, typed)) textResult = kNoErr;
                    break;
                }
            if (getenv("B32_TRACE_EVENTS")) log("text input event for the dispatched key: %d", textResult);
            releaseEvent(c.rt, text);
            if (result == kEventNotHandled) result = textResult;
        }
    }
    CEvent *e = it->second;
    if (e->cls == kClassWindow && e->kind == kWindowUpdate) {
        GuestAddr window = 0;
        if (auto p = e->params.find(kDirectObject); p != e->params.end() && p->second.size() == 4)
            window = GuestMemory::inGuestOrder(*reinterpret_cast<const uint32_t *>(p->second.data()));
        if (CWindow *w = windowOf(window)) {
            if (result == kEventNotHandled) {
                drawUpdate(c, w, window);
                result = kNoErr;
            }
            writeRectRegion(c.mem, c.mem.read<uint32_t>(w->handle + kUpdateRgn), 0, 0, 0, 0);
        }
    }
    c.ret(uint32_t(result));
}
// OSStatus SendEventToEventTargetWithOptions(EventRef, EventTargetRef, OptionBits): the target's chain as without the options (kEventTargetDontPropagate, 1, stops at the target).
B32_THUNK(_SendEventToEventTargetWithOptions) {
    const GuestAddr event = c.args.ptr(), target = c.args.ptr();
    if (!(c.args.u32() & 1)) return c.ret(uint32_t(c.cpu.call(c.rt.thunks().stubFor("_SendEventToEventTarget"), {event, target})));
    c.ret(events.count(event) ? uint32_t(dispatchTo(event, target, false)) : uint32_t(kEventNotHandled));
}
B32_THUNK(_ReleaseEvent) {
    GuestAddr event = c.args.ptr();
    releaseEvent(c.rt, event);
}
// EventRef RetainEvent(EventRef)
B32_THUNK(_RetainEvent) {
    GuestAddr event = c.args.ptr();
    if (auto it = events.find(event); it != events.end()) it->second->references++;
    c.ret(event);
}
// EventRef CopyEvent(EventRef): a new event with the same class, kind, time and parameters (BlockAde Blitz's MDM
// projector copies the event it hands to the Flash plugin).
B32_THUNK(_CopyEvent) {
    auto it = events.find(c.args.ptr());
    if (it == events.end()) return c.ret(0);
    GuestAddr copy = makeEvent(c.rt, it->second->cls, it->second->kind);
    events[copy]->when = it->second->when;
    events[copy]->params = it->second->params;
    c.ret(copy);
}
// -[NSEvent eventRef] (10.5; Qt 4 and VATulator) and _eventRef, AppKit's private way to the Carbon event behind an NSEvent: a program built when AppKit ran on
// Carbon events (MDM Zinc's projector, which hands the Flash plugin an EventRecord made from it) gets a guest Carbon
// event made from the NSEvent, which lives as long as the NSEvent. Events with no Carbon form give NULL.
namespace {
bool isEvent(id receiver) { return [receiver isKindOfClass:[NSEvent class]]; }
char kGuestEventRefKey;
}  // namespace
@interface B32GuestEventRef : NSObject {
@public
    GuestAddr handle;
}
@end
@implementation B32GuestEventRef
- (void)dealloc {
    GuestAddr h = handle;
    runOnMainThread(^{ releaseEvent(runtime(), h); });
    [super dealloc];
}
@end
B32_OVERRIDE_WHEN(isEvent, "_eventRef", "eventRef") {
    NSEvent *event = o.receiver;
    if (B32GuestEventRef *held = objc_getAssociatedObject(event, &kGuestEventRefKey)) return o.c.ret(held->handle);
    GuestAddr carbon = 0;
    NSView *view = event.window.contentView;
    switch (event.type) {
    case NSEventTypeLeftMouseDown: case NSEventTypeRightMouseDown: case NSEventTypeOtherMouseDown:
        if (view) carbon = mouseEvent(view, event, kMouseDown);
        break;
    case NSEventTypeLeftMouseUp: case NSEventTypeRightMouseUp: case NSEventTypeOtherMouseUp:
        if (view) carbon = mouseEvent(view, event, kMouseUp);
        break;
    case NSEventTypeMouseMoved:
        if (view) carbon = mouseEvent(view, event, kMouseMoved);
        break;
    case NSEventTypeLeftMouseDragged: case NSEventTypeRightMouseDragged: case NSEventTypeOtherMouseDragged:
        if (view) carbon = mouseEvent(view, event, kMouseDragged);
        break;
    case NSEventTypeScrollWheel:
        if (view) carbon = mouseEvent(view, event, kMouseWheelMoved);
        break;
    case NSEventTypeKeyDown: carbon = keyboardEvent(event, event.isARepeat ? kKeyRepeat : kKeyDown); break;
    case NSEventTypeKeyUp: carbon = keyboardEvent(event, kKeyUp); break;
    case NSEventTypeFlagsChanged: carbon = keyboardEvent(event, kModifiersChanged); break;
    default: break;
    }
    if (carbon) {
        B32GuestEventRef *held = [[B32GuestEventRef alloc] init];
        held->handle = carbon;
        objc_setAssociatedObject(event, &kGuestEventRefKey, held, OBJC_ASSOCIATION_RETAIN);
        [held release];
    }
    o.c.ret(carbon);
}
// OSStatus CallNextEventHandler(EventHandlerCallRef, EventRef): no handler is behind the guest's here, except the base
// class of an HIObject (HIObject.h): its initialize, which a subclass passes on first and wants noErr from, has nothing
// to do.
B32_THUNK(_CallNextEventHandler) {
    c.args.ptr();
    auto it = events.find(c.args.ptr());
    bool initialize = it != events.end() && it->second->cls == kClassHIObject && it->second->kind == kHIObjectInitialize;
    if (it != events.end()) it->second->passedOn = true;
    c.ret(initialize ? uint32_t(kNoErr) : uint32_t(kEventNotHandled));
}
B32_THUNK(_GetCurrentEventLoop) { c.ret(1); }
B32_THUNK(_GetMainEventLoop) { c.ret(1); }
B32_THUNK(_RunCurrentEventLoop) {
    b32::appkit::pumpCarbonEvents(c.args.f64());
    c.ret(0);
}

// OSStatus ReceiveNextEvent(count, list, timeout (double), pull, EventRef *out)
// The events a ReceiveNextEvent with a list of types passed over: they stay in the queue, for the next pull that asks for
// them. Bubble Trouble X asks between frames for kEventAppDeactivated (2) alone and tests only the kind, and paused on the
// kEventMouseUp (2) of the click that started its game.
namespace {
std::deque<PumpedEvent> passedOver;
std::pair<uint32_t, uint32_t> classAndKind(const PumpedEvent &event) {
    if (event.mouse) {
        auto at = events.find(event.mouse);
        return at == events.end() ? std::pair<uint32_t, uint32_t>{0, 0} : std::pair<uint32_t, uint32_t>{at->second->cls, at->second->kind};
    }
    static const uint32_t kKeys[] = {kKeyDown, kKeyUp, kKeyRepeat};
    if (event.what <= 2) return {kClassMouse, event.what == 1 ? kMouseDown : kMouseUp};
    return {kClassKeyboard, event.what <= 5 ? kKeys[event.what - 3] : 0};
}
// The oldest event passed over, else the next from AppKit.
PumpedEvent pumpQueued(double seconds) {
    if (passedOver.empty()) return pumpOne(seconds);
    PumpedEvent event = passedOver.front();
    passedOver.pop_front();
    return event;
}
// The next event of the types asked (any, with none), within `seconds`.
}  // namespace
static bool takeMenuChoice(PumpedEvent &event);
static bool takeMenuPress(PumpedEvent &event, double &seconds);
namespace {
PumpedEvent pumpTyped(Call &c, const std::vector<std::pair<uint32_t, uint32_t>> &types, double seconds) {
    if (types.empty()) return pumpQueued(seconds);
    auto asked = [&](const PumpedEvent &event) { return std::find(types.begin(), types.end(), classAndKind(event)) != types.end(); };
    auto waiting = [&](PumpedEvent &event) {
        for (auto at = passedOver.begin(); at != passedOver.end(); ++at)
            if (asked(*at)) return event = *at, passedOver.erase(at), true;
        return false;
    };
    if (PumpedEvent event; waiting(event)) return event;
    const double end = NSProcessInfo.processInfo.systemUptime + seconds;
    for (int pulls = 0; pulls < 256; pulls++) {
        PumpedEvent event = pumpOne(std::max(0.0, end - NSProcessInfo.processInfo.systemUptime));
        if (!event.valid && !event.mouse) {
            if (waiting(event)) return event;  // one the program posted meanwhile (PostEventToQueue)
            if (seconds <= 0 || NSProcessInfo.processInfo.systemUptime >= end) return event;
            continue;
        }
        if (asked(event)) return event;
        // Moves are one event, the last, as the Event Manager joins them; the oldest go when nothing pulls them.
        const auto kind = classAndKind(event);
        const bool move = kind.first == kClassMouse && (kind.second == kMouseMoved || kind.second == kMouseDragged);
        if ((move && !passedOver.empty() && classAndKind(passedOver.back()) == kind)) {
            if (passedOver.back().mouse) releaseEvent(c.rt, passedOver.back().mouse);
            passedOver.back() = event;
        } else {
            passedOver.push_back(event);
        }
        if (passedOver.size() > 64) {
            if (passedOver.front().mouse) releaseEvent(c.rt, passedOver.front().mouse);
            passedOver.pop_front();
        }
    }
    return {};
}
}  // namespace
B32_THUNK(_ReceiveNextEvent) {
    b32::appkit::drawWindowText(c.rt, 0);
    b32::appkit::releaseProviderData(c);
    uint32_t typeCount = c.args.u32();
    GuestAddr typeList = c.args.ptr();
    double timeout = c.args.f64();
    // Without `pull` the event stays in the queue, for the next call (Blender's editor waits with such a look, then reads
    // what came, and with the event taken out by the look it heard nothing).
    const bool pull = c.args.u32() & 0xFF;
    GuestAddr out = c.args.ptr();
    // The launch's Open Application Apple event first, as kEventClassAppleEvent ('eppc') kEventAppleEvent (1) with its
    // class and ID ('evcl', 'evid'), when the program has a handler for it and takes that type. REALbasic converts it
    // with ConvertEventRefToEventRecord and hands it to AEProcessAppleEvent, and shows its first window from the
    // handler: Motor Pants!'s window was made and never shown, its title bar grey over a black content.
    std::vector<std::pair<uint32_t, uint32_t>> types;
    for (uint32_t i = 0; i < typeCount && typeList; i++)
        types.push_back({c.mem.read<uint32_t>(typeList + i * 8), c.mem.read<uint32_t>(typeList + i * 8 + 4)});
    auto asks = [&](uint32_t cls, uint32_t kind) {
        return types.empty() || std::find(types.begin(), types.end(), std::pair<uint32_t, uint32_t>{cls, kind}) != types.end();
    };
    const bool takesAppleEvents = asks(kClassAppleEvent, 1), takesUpdates = asks(kClassWindow, kWindowUpdate);
    if (takesAppleEvents && launchEventDue()) {
        launchEventDelivered = pull;
        if (!pull && !out) return c.ret(0);
        GuestAddr handle = makeEvent(c.rt, kClassAppleEvent, 1);
        setParam<uint32_t>(handle, fourCC("evcl"), 'aevt');
        setParam<uint32_t>(handle, fourCC("evid"), 'oapp');
        if (out) c.mem.write<uint32_t>(out, handle);
        else releaseEvent(c.rt, handle);
        return c.ret(0);
    }
    // What the user did, else a window to be updated (kEventWindowUpdate, its window the direct object: REALbasic
    // draws its windows on it), else wait.
    PumpedEvent event;
    // The Mac's menu bar, as for WaitNextEvent. REALbasic's programs read their events so and call MenuSelect.
    const bool takesPresses = pull && out && !menuBar.empty() && asks(kClassMouse, kMouseDown);
    if (takesPresses) menusByPress.pressed = false;
    if (!takesPresses || !takeMenuChoice(event)) event = pumpTyped(c, types, 0);
    if (takesPresses && !event.valid && !event.mouse) takeMenuPress(event, timeout);
    else if (takesPresses && !menusByPress.pressed) menusByPress.stale = true, menusByPress.lastEvent = NSProcessInfo.processInfo.systemUptime;
    uint32_t updating = 0;
    if (!event.valid && !event.mouse && takesUpdates && takeUpdateEvent(c, updating)) {
        GuestAddr handle = makeEvent(c.rt, kClassWindow, kWindowUpdate);
        setParam<uint32_t>(handle, kDirectObject, updating);
        if (out) c.mem.write<uint32_t>(out, handle);
        else releaseEvent(c.rt, handle);
        return c.ret(0);
    }
    // kEventDurationForever (-1) waits until something comes (Lazarus waits so in every idle moment; taken as 0, each
    // wait failed with eventLoopTimedOutErr at once and it logged an error each time). An update due ends the wait too.
    if (!event.valid && !event.mouse && timeout < 0) {
        while (!event.valid && !event.mouse) {
            event = pumpTyped(c, types, 0.1);
            if (!event.valid && !event.mouse && takesUpdates && takeUpdateEvent(c, updating)) {
                GuestAddr handle = makeEvent(c.rt, kClassWindow, kWindowUpdate);
                setParam<uint32_t>(handle, kDirectObject, updating);
                if (out) c.mem.write<uint32_t>(out, handle);
                else releaseEvent(c.rt, handle);
                return c.ret(0);
            }
        }
    }
    if (!event.valid && !event.mouse) event = pumpTyped(c, types, std::max(timeout, 0.0));
    if (event.mouse) {
        if (!pull) passedOver.push_front(event);
        if (out) c.mem.write<uint32_t>(out, event.mouse);
        else if (!pull) return c.ret(0);
        else releaseEvent(c.rt, event.mouse);
        c.ret(0);
        return;
    }
    if (!event.valid) {
        c.ret(uint32_t(kEventLoopTimedOut));
        return;
    }
    uint32_t cls = event.what <= 2 ? kClassMouse : kClassKeyboard;
    uint32_t kind = event.what == 1 ? kMouseDown : event.what == 2 ? kMouseUp : event.what == 3 ? kKeyDown : event.what == 4 ? kKeyUp : kKeyRepeat;
    GuestAddr handle = makeEvent(c.rt, cls, kind);
    if (cls == kClassKeyboard) {
        uint32_t code = (event.message >> 8) & 0xff;
        uint8_t character = event.message & 0xff;
        setParam(handle, kKeyCodeParam, code);
        setParam(handle, kMacCharParam, character);
        // kEventParamKeyUnicodes, the same character in Unicode (Mac Roman above 0x7F).
        unichar unit = character;
        if (character >= 0x80) {
            NSString *one = [[NSString alloc] initWithBytes:&character length:1 encoding:NSMacOSRomanStringEncoding];
            if (one.length) unit = [one characterAtIndex:0];
        }
        unit = GuestMemory::inGuestOrder(unit);
        setParamBytes(handle, kKeyUnicodesParam, &unit, sizeof unit);
    }
    uint32_t modifiers = event.modifiers;
    setParam(handle, kModifiersParam, modifiers);
    setPoint(handle, kMouseLocationParam, event.where.x, event.where.y);  // an HIPoint, as in every mouse event here
    setParam<uint16_t>(handle, kMouseButtonParam, 1);
    if (!pull) {
        event.mouse = handle;  // the read to come has the same event
        passedOver.push_front(event);
    }
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}

// Boolean WaitNextEvent(mask, EventRecord *, sleep ticks, RgnHandle)
// EventRecord: what (2), message (4), when (4), where {v, h} (4), modifiers (2).
// The next event for WaitNextEvent and GetNextEvent: a menu choice in the Mac's menu bar, what the user did, then an
// update event, before waiting.
bool takeActivation(PumpedEvent &event) {
    while (!activations.empty()) {
        const auto [window, active] = activations.front();
        activations.pop_front();
        if (!windowOf(window)) {
            activationTold.erase(window);
            continue;
        }
        activationTold[window] = active;
        event.valid = true, event.what = 8, event.message = window, event.where = globalMouse();
        event.modifiers = uint16_t(carbonModifiers(NSEvent.modifierFlags) | (active ? 1 : 0));
        return true;
    }
    return false;
}
// A choice in the Mac's menu bar: a mouse-down in the program's menu bar, for MenuSelect to answer.
static bool takeMenuChoice(PumpedEvent &event) {
    const uint32_t choice = pendingMenuChoice.exchange(0);
    if (!choice) return false;
    lastMenuChoice = choice;
    event.valid = true, event.what = 1, event.where = NSMakePoint(1, 1);
    menusByPress.pressed = true, menusByPress.nothing = false, menusByPress.changed = 0;
    return true;
}
// Whether a menu in the bar has items and each is dimmed. A program that enables its items as the bar is pressed may start so, and then no
// first choice shows that it does: Belle Nuit Subtitler, whose Save stayed dim.
static bool someMenuAllDim() {
    for (GuestAddr handle : menuBar) {
        auto it = menus.find(handle);
        if (it == menus.end()) continue;
        int items = 0, enabled = 0;
        for (NSMenuItem *item in it->second->menu.itemArray)
            if (!item.isSeparatorItem && !item.submenu && item.title.length) items++, enabled += item.enabled;
        if (items >= 3 && !enabled) return true;
    }
    return false;
}
// A press in the menu bar with no choice (menusByPress), when one is due. Up to three are tried on a program with a menu that is all dim.
static bool takeMenuPress(PumpedEvent &event, double &seconds) {
    static int tries = 0;
    const double now = NSProcessInfo.processInfo.systemUptime;
    if (!menusByPress.on) {
        if (tries >= 3 || now - menusByPress.lastPress < 2 || (pressedButtons() & 1) || modalDialogUp() || !NSApp.isActive ||
            !(NSApp.keyWindow ?: NSApp.mainWindow) || !someMenuAllDim())
            return false;
        tries++;
        menusByPress.stale = true, menusByPress.lastEvent = 0;
    }
    const bool atMenuBar = NSEvent.mouseLocation.y > screenTop() - 24 && NSApp.isActive && now - menusByPress.lastPress > 1;
    if (((menusByPress.stale && now - menusByPress.lastEvent > 0.3) || atMenuBar) && !(pressedButtons() & 1) && !modalDialogUp()) {
        menusByPress.stale = false, menusByPress.lastPress = now;
        menusByPress.pressed = true, menusByPress.nothing = true, menusByPress.changed = 0;
        lastMenuChoice = 0;
        if (getenv("B32_TRACE_EVENTS")) log("a press in the menu bar with no choice");
        event.valid = true, event.what = 1, event.where = NSMakePoint(1, 1);
        return true;
    }
    if (menusByPress.stale) seconds = std::min(seconds, 0.1);
    return false;
}
PumpedEvent pumpClassic(Call &c, double seconds) {
    PumpedEvent event;
    if (takeMenuChoice(event)) return event;
    if (takeActivation(event)) return event;
    // What the user did, else an update event.
    event = pumpQueued(0);
    if (event.valid || event.mouse) return event;
    if (takeMenuPress(event, seconds)) return event;
    // A window with the standard window handler has its update answered by it (kEventWindowUpdate to the window, else
    // kEventWindowDrawContent, the update region emptied as EndUpdate does), and WaitNextEvent never returns it: Jane's
    // Hotel has no BeginUpdate or EndUpdate, and its loop took the same update event 7,500 times a second and never
    // reached its game (10 December 2026).
    uint32_t message;
    while (takeUpdateEvent(c, message)) {
        CWindow *w = windowOf(message);
        // A compositing window has no update event: its views over the update region are drawn (Killing Time).
        if (w && w->compositing) {
            GuestAddr region = c.mem.read<uint32_t>(w->handle + kUpdateRgn);
            int box[4];  // top, left, bottom, right, global
            regionBox(c.mem, region, box);
            writeRectRegion(c.mem, region, 0, 0, 0, 0);
            NSRect g = globalBounds(w);
            drawWindowRect(c, w, NSMakeRect(box[1] - g.origin.x, box[0] - g.origin.y, box[3] - box[1], box[2] - box[0]));
            showWindowPixels(c.rt, w);
            continue;
        }
        if (!w || !w->standardHandler) {
            event.valid = true, event.what = 6, event.message = message, event.where = globalMouse();
            return event;
        }
        GuestAddr update = makeEvent(c.rt, kClassWindow, kWindowUpdate);
        setParam<uint32_t>(update, kDirectObject, message);
        int32_t result = dispatchTo(update, w->target);
        releaseEvent(c.rt, update);
        if (result == kEventNotHandled) drawUpdate(c, w, message);
        writeRectRegion(c.mem, c.mem.read<uint32_t>(w->handle + kUpdateRgn), 0, 0, 0, 0);
    }
    return seconds > 0 ? pumpOne(seconds) : event;
}
namespace {
// Fills an EventRecord (what 0, message 2, when 6, where 10, modifiers 14) with the next event, waiting up to the
// time given; false for a null event.
// Events the program posted itself (PostEvent), handed out before the host's.
std::deque<PumpedEvent> postedEvents;
}  // namespace
// When the program last read a classic event (WaitNextEvent, GetNextEvent...).
double lastClassicPull = -100;
// A click on a window's close button for a program that reads classic events: a mouse-down and mouse-up at the
// button's middle, in global coordinates, queued as the program's own events. False for a program that doesn't read
// them (its close is AppKit's).
bool postGoAwayClick(NSWindow *window) {
    if (NSProcessInfo.processInfo.systemUptime - lastClassicPull > 2) return false;
    NSButton *close = [window standardWindowButton:NSWindowCloseButton];
    if (!close) return false;
    NSRect box = [window convertRectToScreen:[close convertRect:close.bounds toView:nil]];
    PumpedEvent event;
    event.valid = true;
    event.where = quartzToGuest(NSMakePoint(NSMidX(box), screenTop() - NSMidY(box)));
    event.modifiers = carbonModifiers(NSEvent.modifierFlags);
    event.what = 1;
    postedEvents.push_back(event);
    event.what = 2;
    postedEvents.push_back(event);
    return true;
}
namespace {
// A key or mouse event the program pulls with WaitNextEvent goes first, as a raw keyboard Carbon event, to the handlers of the
// focused window and on up to the application's, as Carbon's event dispatcher does; one a handler takes isn't
// handed out as an EventRecord. Worms Reloaded reads its keys and pointer only from handlers on the application target
// and pulls its events with WaitNextEvent, which handed every key out as a record its loop drops.
GuestAddr focusTarget(Call &c) {
    CWindow *focus = windowOf(b32_frontWindow(c));
    return focus && focus->target ? focus->target : appTarget(c);
}
bool keyTakenByHandler(Call &c, const PumpedEvent &event) {
    uint32_t kind = event.what == 3 ? kKeyDown : event.what == 4 ? kKeyUp : kKeyRepeat;
    GuestAddr target = focusTarget(c);
    GuestAddr carbon = makeEvent(c.rt, kClassKeyboard, kind);
    uint8_t character = event.message & 0xff;
    setParam<uint32_t>(carbon, kKeyCodeParam, (event.message >> 8) & 0xff);
    setParam<uint8_t>(carbon, kMacCharParam, character);
    setParam<uint32_t>(carbon, kModifiersParam, event.modifiers);
    unichar unit = character;
    if (character >= 0x80) {
        NSString *one = [[NSString alloc] initWithBytes:&character length:1 encoding:NSMacOSRomanStringEncoding];
        if (one.length) unit = [one characterAtIndex:0];
        [one release];
    }
    unit = GuestMemory::inGuestOrder(unit);
    setParamBytes(carbon, kKeyUnicodesParam, &unit, sizeof unit);
    int32_t result = dispatchTo(carbon, target);
    releaseEvent(c.rt, carbon);
    if (getenv("B32_TRACE_EVENTS")) log("WaitNextEvent key %u (key %u) to target 0x%08x: %d", kind, (event.message >> 8) & 0xff, target, result);
    return result != kEventNotHandled;
}
bool fillEvent(Call &c, GuestAddr record, double seconds, bool highLevel = true) {
    lastClassicPull = NSProcessInfo.processInfo.systemUptime;
    menusByPress.pressed = false;
    if (highLevel && takeLaunchEvent(c, record)) return true;
    PumpedEvent event;
    // Suspend and resume (an osEvt, message suspendResumeMessage 1 in the top byte and resumeFlag in bit 0), as Mac OS X
    // gives a WaitNextEvent program when it comes to the front, at its start too, and when it goes to the background.
    // No Gravity waits in a loop of WaitNextEvent and Delay until a resume event says it is in front, and had none
    // (10 December 2026).
    // A test run in the background (B32_ASSUME_ACTIVE) counts as in front: Bubble Trouble X pauses after a suspend event.
    static bool toldActive = false;
    static const bool assumeFront = getenv("B32_ASSUME_ACTIVE") != nullptr;
    bool active = assumeFront || NSApp.isActive;
    if (active != toldActive) {
        toldActive = active;
        event.valid = true, event.what = 15, event.message = 0x01000000u | (active ? 1u : 0u), event.where = globalMouse();
    } else if (!postedEvents.empty()) {
        event = postedEvents.front();
        postedEvents.pop_front();
    } else {
        event = pumpClassic(c, seconds);
        if (event.valid && event.what >= 3 && event.what <= 5 && keyTakenByHandler(c, event)) event = PumpedEvent();
        // A mouse event (moves too) goes to the handlers the same way.
        int32_t mouseResult = event.mouse ? dispatchTo(event.mouse, focusTarget(c)) : kEventNotHandled;
        if (event.mouse && getenv("B32_TRACE_EVENTS") && events.count(event.mouse))
            log("WaitNextEvent mouse kind %u (record %d) to target 0x%08x: %d", events[event.mouse]->kind, event.valid ? event.what : 0,
                focusTarget(c), mouseResult);
        if (mouseResult != kEventNotHandled && event.valid && (event.what == 1 || event.what == 2)) {
            releaseEvent(c.rt, event.mouse);
            event = PumpedEvent();
        }
    }
    if (event.mouse) releaseEvent(c.rt, event.mouse);
    if (event.valid && !(menusByPress.pressed && menusByPress.nothing)) menusByPress.stale = true, menusByPress.lastEvent = NSProcessInfo.processInfo.systemUptime;
    NSPoint where = event.valid ? event.where : globalMouse();
    if (record) {
        c.mem.write<int16_t>(record, event.valid ? event.what : 0);
        c.mem.write<uint32_t>(record + 2, event.message);
        c.mem.write<uint32_t>(record + 6, uint32_t(NSProcessInfo.processInfo.systemUptime * 60));
        c.mem.write<int16_t>(record + 10, int16_t(where.y));
        c.mem.write<int16_t>(record + 12, int16_t(where.x));
        c.mem.write<uint16_t>(record + 14, event.modifiers);
    }
    return event.valid;
}
}  // namespace
namespace b32::appkit {
}  // namespace b32::appkit
// OSErr PostEvent(EventKind, UInt32 message): the event goes to the program's own queue, with the modifier keys held
// now and the pointer where it is (Key Caps posts a key for a key clicked on its keyboard).
B32_THUNK(_PostEvent) {
    PumpedEvent event;
    event.valid = true;
    event.what = int16_t(c.args.u32());
    event.message = c.args.u32();
    event.where = globalMouse();
    postedEvents.push_back(event);
    c.ret(0);
}
B32_THUNK(_WaitNextEvent) {
    b32::appkit::drawWindowText(c.rt, 0);
    b32::appkit::releaseProviderData(c);
    c.args.u32();
    GuestAddr record = c.args.ptr();
    uint32_t ticks = c.args.u32();
    c.ret(fillEvent(c, record, ticks / 60.0) ? 1 : 0);
}
// Boolean GetOSEvent(EventMask, EventRecord *), OSEventAvail(EventMask, EventRecord *): the user's own events (mouse,
// keys), no update, activate or high-level ones; an event of a kind outside the mask is dropped. OSEventAvail looks
// nothing ahead: a null event with where the pointer is.
B32_THUNK(_GetOSEvent) {
    uint16_t mask = uint16_t(c.args.u32());
    GuestAddr record = c.args.ptr();
    PumpedEvent event = pumpQueued(0);
    if (event.mouse) releaseEvent(c.rt, event.mouse);
    bool wanted = event.valid && (mask & (1u << event.what));
    NSPoint where = event.valid ? event.where : globalMouse();
    if (record) {
        c.mem.write<int16_t>(record, wanted ? event.what : 0);
        c.mem.write<uint32_t>(record + 2, wanted ? event.message : 0);
        c.mem.write<uint32_t>(record + 6, uint32_t(NSProcessInfo.processInfo.systemUptime * 60));
        c.mem.write<int16_t>(record + 10, int16_t(where.y));
        c.mem.write<int16_t>(record + 12, int16_t(where.x));
        c.mem.write<uint16_t>(record + 14, event.modifiers);
    }
    c.ret(wanted ? 1 : 0);
}
B32_THUNK(_OSEventAvail) {
    c.args.u32();
    GuestAddr record = c.args.ptr();
    NSPoint where = globalMouse();
    if (record) {
        for (uint32_t i = 0; i < 16; i += 2) c.mem.write<uint16_t>(record + i, 0);
        c.mem.write<uint32_t>(record + 6, uint32_t(NSProcessInfo.processInfo.systemUptime * 60));
        c.mem.write<int16_t>(record + 10, int16_t(where.y));
        c.mem.write<int16_t>(record + 12, int16_t(where.x));
    }
    c.ret(0);
}
// Boolean GetNextEvent(EventMask, EventRecord *): WaitNextEvent without waiting
namespace {
constexpr uint16_t kUpdateMask = 1 << 6, kActivMask = 1 << 8;
// An update event in an EventRecord: a window with something in its update region, for a mask with updateMask.
bool updateEventFor(Call &c, uint16_t mask, GuestAddr record) {
    uint32_t message;
    if (!(mask & kUpdateMask) || !takeUpdateEvent(c, message, true)) return false;
    if (record) {
        NSPoint where = globalMouse();
        c.mem.write<int16_t>(record, 6);
        c.mem.write<uint32_t>(record + 2, message);
        c.mem.write<uint32_t>(record + 6, uint32_t(NSProcessInfo.processInfo.systemUptime * 60));
        c.mem.write<int16_t>(record + 10, int16_t(where.y));
        c.mem.write<int16_t>(record + 12, int16_t(where.x));
        c.mem.write<uint16_t>(record + 14, uint16_t(carbonModifiers(NSEvent.modifierFlags)));
    }
    return true;
}
}  // namespace
// Boolean GetNextEvent(EventMask, EventRecord *): the next event; a mask of only update and activate events (as
// CrossCards' update handler asks, until EventAvail says none is left) takes only an update event, leaving what the
// user did for the main loop.
B32_THUNK(_GetNextEvent) {
    b32::appkit::drawWindowText(c.rt, 0);
    b32::appkit::releaseProviderData(c);
    uint16_t mask = uint16_t(c.args.u32());
    GuestAddr record = c.args.ptr();
    if (!(mask & ~(kUpdateMask | kActivMask))) {
        PumpedEvent activation;
        if ((mask & kActivMask) && record && takeActivation(activation)) {
            c.mem.write<int16_t>(record, 8);
            c.mem.write<uint32_t>(record + 2, activation.message);
            c.mem.write<uint32_t>(record + 6, uint32_t(NSProcessInfo.processInfo.systemUptime * 60));
            c.mem.write<int16_t>(record + 10, int16_t(activation.where.y));
            c.mem.write<int16_t>(record + 12, int16_t(activation.where.x));
            c.mem.write<uint16_t>(record + 14, activation.modifiers);
            return c.ret(1);
        }
        bool got = updateEventFor(c, mask, record);
        if (!got && record) c.mem.write<int16_t>(record, 0);
        c.ret(got ? 1 : 0);
        return;
    }
    c.ret(fillEvent(c, record, 0) ? 1 : 0);
}
namespace { uint32_t pressedButtons(); }
// Boolean EventAvail(EventMask, EventRecord *): whether an event waits, without taking it. An update event waits
// while a window's update region has something in it (asked for with updateMask); nothing else is looked at ahead
// here: a null event with where the pointer is and the keys held, which is what a program polling for the mouse or
// a modifier reads.
B32_THUNK(_EventAvail) {
    uint16_t mask = uint16_t(c.args.u32());
    GuestAddr record = c.args.ptr();
    if (updateEventFor(c, mask, record)) {
        c.ret(1);
        return;
    }
    NSPoint where = globalMouse();
    if (record) {
        c.mem.write<int16_t>(record, 0);
        c.mem.write<uint32_t>(record + 2, 0);
        c.mem.write<uint32_t>(record + 6, uint32_t(NSProcessInfo.processInfo.systemUptime * 60));
        c.mem.write<int16_t>(record + 10, int16_t(where.y));
        c.mem.write<int16_t>(record + 12, int16_t(where.x));
        c.mem.write<uint16_t>(record + 14, uint16_t(carbonModifiers(NSEvent.modifierFlags) | ((pressedButtons() & 1) ? 0 : 0x80)));
    }
    c.ret(0);
}
B32_THUNK(_FlushEvents) {}
// OSStatus FlushEventQueue(EventQueueRef): what was waiting is dropped; Bridge32 queues no Carbon events of its own.
B32_THUNK(_FlushEventQueue) {
    c.args.ptr();
    c.ret(0);
}
// OSStatus SetFontInfoForSelection(OSType, UInt32 count, void *styles, HIObjectRef target): what the font panel
// would show for the selection; there is no Carbon font panel here, so nothing is kept (Angband).
B32_THUNK(_SetFontInfoForSelection) { c.ret(0); }
// OSStatus FlushEventsMatchingListFromQueue(EventQueueRef, ItemCount, const EventTypeSpec *): as FlushEventQueue.
B32_THUNK(_FlushEventsMatchingListFromQueue) { c.ret(0); }
B32_THUNK(_ConvertEventRefToEventRecord) {
    GuestAddr handle = c.args.ptr(), record = c.args.ptr();
    auto it = events.find(handle);
    if (it == events.end()) {
        c.ret(0);
        return;
    }
    CEvent *event = it->second;
    // An EventRecord: what, message, when, where (v, h: global), modifiers. Mouse moves and drags are osEvt's
    // mouse-moved message; other classes have no record (false). `where` and `when` had been left as they were, and
    // Pakoon III's FindWindow then put every click in the menu bar (9 Dec 2026).
    int16_t what;
    uint32_t message = 0;
    if (event->cls == kClassKeyboard) {
        what = event->kind == kKeyDown ? 3 : event->kind == kKeyUp ? 4 : 5;
        uint32_t code = 0;
        uint8_t character = 0;
        if (event->params.count(kKeyCodeParam)) {
            std::memcpy(&code, event->params[kKeyCodeParam].data(), 4);
            code = GuestMemory::inGuestOrder(code);  // kept in the guest's byte order
        }
        if (event->params.count(kMacCharParam)) character = event->params[kMacCharParam][0];
        message = uint32_t(character) | code << 8;
    } else if (event->cls == kClassMouse && (event->kind == kMouseDown || event->kind == kMouseUp)) {
        what = event->kind == kMouseDown ? 1 : 2;
    } else if (event->cls == kClassMouse && (event->kind == kMouseMoved || event->kind == kMouseDragged)) {
        what = 15;  // osEvt
        message = 0xFA000000u;  // mouseMovedMessage
    } else if (event->cls == kClassAppleEvent && event->kind == 1) {
        // kHighLevelEvent: the event's class in the message and its ID in `where` (AEProcessAppleEvent reads both).
        uint32_t cls = 0, id = 0;
        if (auto p = event->params.find(fourCC("evcl")); p != event->params.end() && p->second.size() == 4)
            cls = GuestMemory::inGuestOrder(*reinterpret_cast<const uint32_t *>(p->second.data()));
        if (auto p = event->params.find(fourCC("evid")); p != event->params.end() && p->second.size() == 4)
            id = GuestMemory::inGuestOrder(*reinterpret_cast<const uint32_t *>(p->second.data()));
        c.mem.write<int16_t>(record, 23);
        c.mem.write<uint32_t>(record + 2, cls);
        c.mem.write<uint32_t>(record + 6, uint32_t(NSProcessInfo.processInfo.systemUptime * 60));
        c.mem.write<uint32_t>(record + 10, id);
        c.mem.write<uint16_t>(record + 14, 0);
        return c.ret(1);
    } else if (event->cls == kClassWindow && event->kind == kWindowUpdate) {
        // updateEvt, the window its message: REALbasic takes ReceiveNextEvent's update so and answers it between
        // BeginUpdate and EndUpdate (MrBriscola).
        what = 6;
        if (auto p = event->params.find(kDirectObject); p != event->params.end() && p->second.size() == 4)
            message = GuestMemory::inGuestOrder(*reinterpret_cast<const uint32_t *>(p->second.data()));
    } else {
        return c.ret(0);
    }
    NSPoint where = globalMouse();
    if (auto p = event->params.find(kMouseLocationParam); p != event->params.end() && p->second.size() == 8) {
        uint32_t words[2];
        std::memcpy(words, p->second.data(), 8);
        float xy[2];
        for (int i = 0; i < 2; i++) {
            words[i] = GuestMemory::inGuestOrder(words[i]);
            std::memcpy(&xy[i], &words[i], 4);
        }
        where = NSMakePoint(xy[0], xy[1]);
    }
    uint32_t modifiers = 0;
    if (auto m = event->params.find(kModifiersParam); m != event->params.end() && m->second.size() == 4) {
        std::memcpy(&modifiers, m->second.data(), 4);
        modifiers = GuestMemory::inGuestOrder(modifiers);
    }
    modifiers &= ~0x80u;
    if (what == 1 ? false : what == 2 ? true : NSEvent.pressedMouseButtons == 0) modifiers |= 0x80;  // btnState: up
    c.mem.write<int16_t>(record, what);
    c.mem.write<uint32_t>(record + 2, message);
    c.mem.write<uint32_t>(record + 6, uint32_t(NSProcessInfo.processInfo.systemUptime * 60));
    c.mem.write<int16_t>(record + 10, int16_t(std::lround(where.y)));
    c.mem.write<int16_t>(record + 12, int16_t(std::lround(where.x)));
    c.mem.write<uint16_t>(record + 14, uint16_t(modifiers));
    c.ret(1);
}

// B32_AUTO_OK=1 presses the OK button (the control sending kHICommandOK) of the window a loop runs for,
// or of the front visible window, a second into the loop: for running a game unattended past its
// settings window.
namespace {
void autoPressOK(CWindow *only) {
    static const bool autoOK = getenv("B32_AUTO_OK") != nullptr;
    if (!autoOK) return;
    for (auto &[handle, w] : windows) {
        if (only ? w != only : !w->window.visible) continue;
        for (CControl *control : w->controls)
            if (control->command == fourCC("ok  ") && [control->view isKindOfClass:NSButton.class]) {
                log("B32_AUTO_OK: pressing OK in \"%s\"", w->window.title.UTF8String);
                [control->view performSelector:@selector(performClick:) withObject:nil afterDelay:1
                                       inModes:@[ NSModalPanelRunLoopMode, NSDefaultRunLoopMode ]];
                return;
            }
    }
}
}  // namespace
// While RunApplicationEventLoop runs, a window's update region is answered from the main run loop, as Carbon's
// event loop sent kEventWindowUpdate (the standard window handler drawing the update and sending
// kEventWindowDrawContent when the program leaves it). Otherwise updates go out only when the program asks for an
// event (ReceiveNextEvent, WaitNextEvent). Super Nisqually polls ReceiveNextEvent while it loads and enters
// RunApplicationEventLoop after. Its window was never drawn again, so its game's handler never ran and never made the
// picture each frame is drawn into, and the window kept the loading screen.
namespace {
bool inApplicationEventLoop = false;
std::atomic<bool> applicationUpdatesQueued{false};
void deliverApplicationUpdates() {
    applicationUpdatesQueued = false;
    if (!inApplicationEventLoop) return;
    Runtime &rt = b32::objc::Bridge::shared()->runtime();
    Cpu &cpu = Runtime::threadCpu();
    Call c{rt, cpu, rt.mem(), rt.heap(), Args(cpu), "kEventWindowUpdate"};
    uint32_t message;
    for (int n = 0; n < 64 && takeUpdateEvent(c, message); n++) {
        CWindow *w = windowOf(message);
        if (!w) break;
        GuestAddr update = makeEvent(c.rt, kClassWindow, kWindowUpdate);
        setParam<uint32_t>(update, kDirectObject, message);
        int32_t result = dispatchTo(update, w->target);
        releaseEvent(c.rt, update);
        if (result == kEventNotHandled && w->standardHandler) drawUpdate(c, w, message);
        writeRectRegion(c.mem, c.mem.read<uint32_t>(w->handle + kUpdateRgn), 0, 0, 0, 0);
    }
}
void queueApplicationUpdates() {
    if (!inApplicationEventLoop || applicationUpdatesQueued.exchange(true)) return;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopDefaultMode, ^{ deliverApplicationUpdates(); });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
}  // namespace
B32_THUNK(_RunApplicationEventLoop) {
    ensureCarbonApplication();
    autoPressOK(nullptr);
    inApplicationEventLoop = true;
    queueApplicationUpdates();  // what was made invalid before the loop began
    // The launch's Open Application event, which the loop gave to the program's Apple event handler. A program opens its first
    // window from there (DiskCatalogMaker had neither a window nor menus without it).
    // It counts as delivered once it goes out: Lazarus runs a loop of its own (ReceiveNextEvent) from an event it posted, and that loop has the event instead. Beyond
    // Compare had no window.
    if (launchEventDue()) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
            if (!launchEventDue()) return;
            launchEventDelivered = true;
            Runtime &rt = b32::objc::Bridge::shared()->runtime();
            for (auto key : {std::pair<uint32_t, uint32_t>{'aevt', 'oapp'}, {'aevt', '****'}, {'****', '****'}})
                if (auto it = appleEventHandlers.find(key); it != appleEventHandlers.end()) {
                    callAppleEventHandler(rt, Runtime::threadCpu(), 'aevt', 'oapp', it->second.first, it->second.second);
                    break;
                }
        });
        CFRunLoopWakeUp(CFRunLoopGetMain());
    }
    [NSApp run];
    inApplicationEventLoop = false;
}
B32_THUNK(_QuitApplicationEventLoop) {
    [NSApp stop:nil];
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
}
// ItemCount GetNumEventsInQueue(EventQueueRef): events wait in AppKit's queue, not one the guest sees.
B32_THUNK(_GetNumEventsInQueue) { c.ret(0); }
// OSStatus QuitEventLoop(EventLoopRef): wakes a ReceiveNextEvent that waits (pyglet's Carbon loop: gw0rp).
B32_THUNK(_QuitEventLoop) {
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
    c.ret(0);
}
B32_THUNK(_RunAppModalLoopForWindow) {
    if (CWindow *w = windowOf(c.args.ptr())) {
        autoPressOK(w);
        // The panes drawn again once the loop runs: when ShowWindow drew them, the window that opened this one (in its
        // own modal loop) still counted as in front, and the part of a pane under it was left alone (Nanosaur 2's
        // calibration picture, drawn from the Video Mode dialog's Calibrate button).
        CFRunLoopPerformBlock(CFRunLoopGetMain(), (__bridge CFTypeRef)NSModalPanelRunLoopMode, ^{ drawUserPanes(w); });
        [NSApp runModalForWindow:w->window];
    }
    c.ret(0);
}
B32_THUNK(_QuitAppModalLoopForWindow) {
    [NSApp stopModal];
    c.args.ptr();
    c.ret(0);
}

// OSErr NMInstall(NMRecPtr): a request for the user's attention, logged and not shown. The record (mac68k-aligned NMRec,
// Notification.h) has nmStr at 24 and nmResp at 28, a routine called once the notification was shown, with the record.
// Programs also post an empty one to have the routine run at the next event time, so it runs from the event loop
// (Director 8.5's runtime: Sveerz). NMRemove cancels it.
namespace {
std::mutex noticeLock;
std::map<GuestAddr, uint64_t> notices;
uint64_t noticeCount = 0;
}  // namespace
B32_THUNK(_NMInstall) {
    GuestAddr record = c.args.ptr(), response = 0;
    if (!record) return c.ret(-50);
    std::string text;
    if (GuestAddr str = c.mem.read<uint32_t>(record + 24)) text.assign(c.mem.ptr<char>(str + 1), c.mem.read<uint8_t>(str));
    response = c.mem.read<uint32_t>(record + 28);
    static std::atomic<int> logged{0};
    if (logged++ < 20) log("NMInstall: a notification, not shown (text \"%s\", response routine 0x%08x)", text.c_str(), response);
    c.ret(0);
    if (!response || response == 0xFFFFFFFF) return;
    uint64_t number;
    {
        std::lock_guard guard(noticeLock);
        number = notices[record] = ++noticeCount;
    }
    __block void (^answer)(void) = nil;
    answer = [^{
        if (b32::appkit::presentPumping) {  // as an event loop timer's (InstallEventLoopTimer)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_MSEC), dispatch_get_main_queue(), answer);
            return;
        }
        {
            std::lock_guard guard(noticeLock);
            auto it = notices.find(record);
            if (it == notices.end() || it->second != number) return;
            notices.erase(it);
        }
        Runtime::threadCpu().call(response, {record});
    } copy];
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, answer);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
// OSErr NMRemove(NMRecPtr)
B32_THUNK(_NMRemove) {
    GuestAddr record = c.args.ptr();
    std::lock_guard guard(noticeLock);
    notices.erase(record);
    c.ret(0);
}
// OSStatus InstallEventLoopTimer(loop, delay, interval, upp, user, EventLoopTimerRef *out); doubles.
B32_THUNK(_InstallEventLoopTimer) {
    c.args.u32();
    double delay = c.args.f64(), interval = c.args.f64();
    GuestAddr function = c.args.ptr(), user = c.args.u32(), out = c.args.ptr();
    GuestAddr handle = newHandle(c);
    // A firing during a present's pump is put off, a timer that repeats to its next interval and one that doesn't
    // to the next pump (presentPumping).
    __block void (^fire)(NSTimer *) = nil;
    fire = [^(NSTimer *) {
        if (b32::appkit::presentPumping) {
            if (interval <= 0) {
                NSTimer *again = [NSTimer timerWithTimeInterval:0.001 repeats:NO block:fire];
                [NSRunLoop.mainRunLoop addTimer:again forMode:NSRunLoopCommonModes];
                keepTimer(handle, again);
            }
            return;
        }
        Runtime::threadCpu().call(function, {handle, user});
    } copy];
    NSTimer *timer = [NSTimer timerWithTimeInterval:std::max(interval, 0.001) repeats:interval > 0 block:fire];
    timer.fireDate = [NSDate dateWithTimeIntervalSinceNow:delay];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    keepTimer(handle, timer);
    timerBlocks[handle] = fire;
    timerIntervals[handle] = interval;
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
// OSStatus InstallEventLoopIdleTimer(loop, delay, interval, EventLoopIdleTimerUPP (timer, message, user), user, out): a
// timer for while no key or mouse button is used (CarbonEventsCore.h). `delay` after the last one its routine is
// called with message 1 (started), then each `interval` with 2 (idling), and with 3 (stopped) at the next key or
// press, which starts the delay again. Pac the Man X runs its game from one.
namespace {
struct IdleTimer {
    GuestAddr function, user;
    double delay, interval;
    bool started = false;
};
std::map<GuestAddr, IdleTimer> idleTimers;
double lastInput = 0;
void callIdle(GuestAddr handle, uint32_t message) {
    auto it = idleTimers.find(handle);
    if (it != idleTimers.end()) Runtime::threadCpu().call(it->second.function, {handle, message, it->second.user});
}
void watchInput() {
    static bool watching = false;
    if (std::exchange(watching, true)) return;
    NSEventMask mask = NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged |
                       NSEventMaskRightMouseDown | NSEventMaskRightMouseUp | NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDown |
                       NSEventMaskOtherMouseUp | NSEventMaskOtherMouseDragged | NSEventMaskScrollWheel;
    [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
        lastInput = NSProcessInfo.processInfo.systemUptime;
        for (auto &[handle, idle] : idleTimers) {
            [timers[handle] setFireDate:[NSDate dateWithTimeIntervalSinceNow:idle.delay]];
            if (!std::exchange(idle.started, false)) continue;
            GuestAddr stopped = handle;
            CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ callIdle(stopped, 3); });
        }
        return event;
    }];
}
}  // namespace
B32_THUNK(_InstallEventLoopIdleTimer) {
    c.args.u32();
    double delay = std::max(c.args.f64(), 0.0), interval = c.args.f64();
    GuestAddr function = c.args.ptr(), user = c.args.u32(), out = c.args.ptr();
    if (interval < 0) interval = 0;  // kEventDurationForever: once
    GuestAddr handle = newHandle(c);
    idleTimers[handle] = IdleTimer{function, user, delay, interval};
    runOnMainThread(^{
        watchInput();
        NSTimer *timer = [NSTimer timerWithTimeInterval:1e8 repeats:YES block:^(NSTimer *t) {
            auto it = idleTimers.find(handle);
            if (it == idleTimers.end()) return;
            double idleFor = NSProcessInfo.processInfo.systemUptime - lastInput;
            if (b32::appkit::presentPumping || idleFor < it->second.delay) {
                t.fireDate = [NSDate dateWithTimeIntervalSinceNow:std::max(0.001, it->second.delay - idleFor)];
                return;
            }
            uint32_t message = std::exchange(it->second.started, true) ? 2 : 1;
            t.fireDate = interval > 0 ? [NSDate dateWithTimeIntervalSinceNow:interval] : NSDate.distantFuture;
            callIdle(handle, message);
        }];
        timer.fireDate = [NSDate dateWithTimeIntervalSinceNow:delay];
        [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
        keepTimer(handle, timer);
    });
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
B32_THUNK(_RemoveEventLoopTimer) {
    GuestAddr handle = c.args.ptr();
    idleTimers.erase(handle);
    [timers[handle] invalidate];
    [timers[handle] release];
    timers.erase(handle);
    [timerBlocks[handle] release];
    timerBlocks.erase(handle);
    timerIntervals.erase(handle);
    c.ret(0);
}

// OSStatus SetEventLoopTimerNextFireTime(EventLoopTimerRef, EventTimerInterval): seconds from now.
B32_THUNK(_SetEventLoopTimerNextFireTime) {
    GuestAddr handle = c.args.ptr();
    double next = c.args.f64();
    NSDate *when = [NSDate dateWithTimeIntervalSinceNow:std::max(next, 0.0)];
    NSTimer *timer = timers[handle];
    if (timer && timer.valid) {
        timer.fireDate = when;
    } else if (void (^fire)(NSTimer *) = timerBlocks[handle]) {
        double interval = timerIntervals[handle];
        NSTimer *again = [NSTimer timerWithTimeInterval:std::max(interval, 0.001) repeats:interval > 0 block:fire];
        again.fireDate = when;
        [NSRunLoop.mainRunLoop addTimer:again forMode:NSRunLoopCommonModes];
        keepTimer(handle, again);
    }
    c.ret(0);
}

// Calls pyglet's Carbon window makes (gw0rp) that have nothing to do here: the standard handlers are AppKit's,
// events never wait in a guest-visible queue, and the window's zoom, collapse, limits and tracking regions are
// left to AppKit.
// OSStatus InstallStandardEventHandler(EventTargetRef): a window's updates are then answered as for a window made with
// kWindowStandardHandlerAttribute.
B32_THUNK(_InstallStandardEventHandler) {
    GuestAddr target = c.args.ptr();
    for (auto &[handle, w] : windows)
        if (target && w->target == target) w->standardHandler = true;
    c.ret(0);
}
B32_THUNK(_IsEventInQueue) { c.ret(0); }
B32_THUNK(_RemoveEventFromQueue) { c.ret(0); }
namespace {
void processAppleEvent(Call &c, uint32_t cls, uint32_t id) {
    auto it = appleEventHandlers.find({cls, id});
    if (it == appleEventHandlers.end()) it = appleEventHandlers.find({cls, '****'});
    if (it == appleEventHandlers.end()) it = appleEventHandlers.find({'****', '****'});
    if (it == appleEventHandlers.end()) return c.ret(uint32_t(int32_t(-1708)));  // errAEEventNotHandled
    c.ret(callAppleEventHandler(c.rt, c.cpu, cls, id, it->second.first, it->second.second));
}
}  // namespace
// OSErr AEProcessAppleEvent(const EventRecord *): a high-level event's handler called (callAppleEventHandler).
B32_THUNK(_AEProcessAppleEvent) {
    GuestAddr record = c.args.ptr();
    if (!record || c.mem.read<int16_t>(record) != 23) return c.ret(uint32_t(int32_t(-1708)));  // errAEEventNotHandled
    processAppleEvent(c, c.mem.read<uint32_t>(record + 2), c.mem.read<uint32_t>(record + 10));
}
// OSStatus AEProcessEvent(EventRef): the same for the Carbon event (kEventClassAppleEvent, kEventAppleEvent), else paramErr
// (AEInteraction.h, 10.5). The start code of some py2app versions waits for the launch's event with it. With the call
// missing Dinos in Space ended in "has encountered a fatal error". The other py2app programs tested don't use it.
B32_THUNK(_AEProcessEvent) {
    auto it = events.find(c.args.ptr());
    if (it == events.end() || it->second->cls != kClassAppleEvent || it->second->kind != 1) return c.ret(uint32_t(int32_t(-50)));
    auto code = [&](uint32_t name) -> uint32_t {
        auto p = it->second->params.find(name);
        if (p == it->second->params.end() || p->second.size() != 4) return 0;
        uint32_t value;
        std::memcpy(&value, p->second.data(), 4);
        return GuestMemory::inGuestOrder(value);
    };
    processAppleEvent(c, code(fourCC("evcl")), code(fourCC("evid")));
}
B32_THUNK(_SetWindowResizeLimits) { c.ret(0); }
B32_THUNK(_CollapseWindow) { c.ret(0); }
B32_THUNK(_IsWindowInStandardState) { c.ret(0); }
B32_THUNK(_ZoomWindowIdeal) { c.ret(0); }
B32_THUNK(_ZoomWindow) {}
B32_THUNK(_ChangeMouseTrackingRegion) { c.ret(0); }
B32_THUNK(_SetApplicationDockTileImage) { c.ret(0); }
B32_THUNK(_HiliteMenu) {}
// OSErr BeginFullScreen(Ptr *restoreState, GDHandle, short *width, short *height, WindowRef *newWindow, RGBColor *,
// long flags): QuickTime's full-screen switch. The display's mode isn't changed: a width and height of 0 come back as
// the display's (as CGDisplayPixelsWide answers), others as asked, and the window asked for is a borderless one that
// size, shown, which the full-screen picture (aglSetFullScreen) then keeps clear under it. pyglet 1.1 takes its
// window's size from the sizes written back, and divided by the 0 it was left with (Intestinvaders).
B32_THUNK(_BeginFullScreen) {
    GuestAddr restore = c.args.ptr();
    c.args.ptr();
    GuestAddr widthOut = c.args.ptr(), heightOut = c.args.ptr(), windowOut = c.args.ptr();
    int width = widthOut ? c.mem.read<int16_t>(widthOut) : 0, height = heightOut ? c.mem.read<int16_t>(heightOut) : 0;
    // A size asked for that is not the screen's is a mode the display would have been switched to: emulated, as
    // CGDisplaySetDisplayMode's is, with the main GDevice's gdRect that size, since a program sizes its window from it
    // (Word Challenge Extreme: SetWindowBounds to gdRect, its 640 x 480 picture in a corner of 1440 x 900).
    if (width > 0 && height > 0) {
        bool same = size_t(width) == CGDisplayPixelsWide(CGMainDisplayID()) && size_t(height) == CGDisplayPixelsHigh(CGMainDisplayID());
        log("BeginFullScreen: %d x %d asked for%s", width, height, same ? ", the screen's" : ", emulated");
        appkit::setEmulatedDisplayMode(same ? 0 : width, same ? 0 : height);
        appkit::setRequestedDisplaySize(width, height);
        appkit::setMainDeviceRect(c.rt, same ? 0 : width, same ? 0 : height);
    }
    if (width <= 0 || height <= 0) {
        if (!appkit::gameDisplaySize(width, height)) {
            width = int(CGDisplayPixelsWide(CGMainDisplayID()));
            height = int(CGDisplayPixelsHigh(CGMainDisplayID()));
        }
    }
    if (widthOut) c.mem.write<int16_t>(widthOut, int16_t(width));
    if (heightOut) c.mem.write<int16_t>(heightOut, int16_t(height));
    if (restore) c.mem.write<uint32_t>(restore, c.heap.calloc(1, 4));
    if (windowOut) {
        ensureCarbonApplication();
        GuestAddr bounds = c.heap.calloc(1, 8);
        const int16_t fields[4] = {0, 0, int16_t(height), int16_t(width)};
        c.mem.writeArray<int16_t>(bounds, fields, 4);
        CWindow *window = registerWindow(c, makeNSWindow(readRect(c, bounds), NSWindowStyleMaskBorderless));
        window->windowClass = 2;  // kPlainWindowClass
        showWindowNow(c, window);
        c.mem.write<uint32_t>(windowOut, window->handle);
    }
    c.ret(0);
}
// OSErr EndFullScreen(Ptr restoreState, long flags): an emulated mode ended, the main GDevice the screen's size again.
B32_THUNK(_EndFullScreen) {
    appkit::setEmulatedDisplayMode(0, 0);
    appkit::setMainDeviceRect(c.rt, 0, 0);
    c.ret(0);
}

// --- QuickDraw geometry and regions ---------------------------------------------------------

// void SetRect(Rect *, short left, short top, short right, short bottom): a Rect is top, left, bottom, right.
B32_THUNK(_SetRect) {
    GuestAddr rect = c.args.ptr();
    int16_t left = int16_t(c.args.u32()), top = int16_t(c.args.u32()), right = int16_t(c.args.u32()), bottom = int16_t(c.args.u32());
    const int16_t fields[4] = {top, left, bottom, right};
    c.mem.writeArray<int16_t>(rect, fields, 4);
}
// RgnHandle NewRgn(): a handle to { short rgnSize; Rect rgnBBox }, an empty rectangle.
// void ParamText(ConstStr255Param ^0, ^1, ^2, ^3): an alert's substitutions, logged so its message can be read.
B32_THUNK(_ParamText) {
    std::string text, params[4];
    for (int i = 0; i < 4; i++) {
        GuestAddr p = c.args.ptr();
        if (p && c.mem.isMapped(p)) params[i] = std::string(c.mem.ptr<char>(p + 1), c.mem.read<uint8_t>(p));
        text += (i ? " | " : "") + params[i];
    }
    std::string frames;  // where the message came from: the error's reporter and who called it
    for (uint32_t ret : c.cpu.frameChain(6)) {
        char one[12];
        std::snprintf(one, sizeof one, " %08x", ret);
        frames += one;
    }
    log("ParamText: %s (from 0x%08x; frames%s)", text.c_str(), c.cpu.returnAddress(), frames.c_str());
    b32::appkit::classicParamText(params);
}
// CursHandle GetCursor(short id): a blank 16 x 16 cursor (Cursor: data 32, mask 32, hotSpot 4), as the arrow is
// what shows.
B32_THUNK(_GetCursor) {
    c.args.u32();
    GuestAddr handle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(handle, c.heap.calloc(1, 68));
    c.ret(handle);
}
// Handle GetNewMBar(short id), void SetMenuBar(Handle): a menu bar list stands for nothing here; menus a program
// builds itself (NewMenu, InsertMenu) are the ones shown.
// MenuBarHandle GetNewMBar(short id): the 'MBAR' resource's menus (a count, then the ids), each loaded as GetMenu
// loads it; the handle holds the count and the menus' handles.
B32_THUNK(_GetNewMBar) {
    int16_t id = int16_t(c.args.u32());
    std::vector<uint8_t> bar;
    uint32_t count = 0;
    if (b32::appkit::resourceBytes('MBAR', id, bar) && bar.size() >= 2) count = uint32_t(bar[0] << 8 | bar[1]);
    count = std::min<uint32_t>(count, uint32_t((bar.size() - 2) / 2));
    GuestAddr list = c.heap.calloc(1, 4 + count * 4), handle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(list, count);
    for (uint32_t i = 0; i < count; i++)
        c.mem.write<uint32_t>(list + 4 + i * 4, menuFromResource(c, int16_t(bar[2 + i * 2] << 8 | bar[3 + i * 2])));
    c.mem.write<uint32_t>(handle, list);
    c.ret(handle);
}
// void SetMenuBar(MenuBarHandle): the bar GetNewMBar made (a count, then the menus' handles) becomes the menu bar.
// MenuBarHandle GetMenuBar(void): a new handle to the menu bar's list in the layout SetMenuBar reads (a count, then
// the menus).
B32_THUNK(_GetMenuBar) {
    uint32_t count = uint32_t(menuBar.size());
    GuestAddr list = c.heap.calloc(1, 4 + count * 4);
    c.mem.write<uint32_t>(list, count);
    for (uint32_t i = 0; i < count; i++) c.mem.write<uint32_t>(list + 4 + i * 4, menuBar[i]);
    GuestAddr handle = newHandle(c);
    c.mem.write<uint32_t>(handle, list);
    c.ret(handle);
}
// OSStatus DisposeMenuBar(MenuBarHandle): releases a handle GetMenuBar or GetNewMBar gave (Menus.h, 10.4u). The menus
// stay, as the menu bar may still hold them; the small list is left too, as the two make it in different ways.
B32_THUNK(_DisposeMenuBar) {
    c.args.ptr();
    c.ret(0);
}
// OSErr NavLoad(void), NavUnload(void): "Mac OS X: not available" (Navigation.h, 10.4u), CarbonLib's way to load
// Navigation Services ahead; a program that finds them through a weak import is told they are loaded (the Flash
// Player 10 projector: Spectre).
B32_THUNK(_NavLoad) { c.ret(0); }
// OSStatus NavGetDefaultDialogCreationOptions(NavDialogCreationOptions *): version 0, kNavDefaultNavDlogOptions (0xE4),
// location (-1, -1) (Navigation.h: "Specify (-1, -1) to use the default"), no strings, kWindowModalityAppModal (2),
// no parent. The structure is 66 bytes packed to 2 (the 10.4u SDK's i386 layout, tools/apple-docs/i386layout.py):
// flags at 2, location at 6, modality at 42 (Picture Puzzle).
B32_THUNK(_NavGetDefaultDialogCreationOptions) {
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(-50));
    std::vector<uint8_t> zero(66, 0);
    c.mem.writeArray<uint8_t>(out, zero.data(), zero.size());
    c.mem.write<uint32_t>(out + 2, 0xE4);
    c.mem.write<int16_t>(out + 6, -1);
    c.mem.write<int16_t>(out + 8, -1);
    c.mem.write<uint32_t>(out + 42, 2);
    c.ret(0);
}
B32_THUNK(_NavUnload) { c.ret(0); }
B32_THUNK(_SetMenuBar) {
    GuestAddr handle = c.args.ptr();
    GuestAddr list = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!list) return;
    menuBar.clear();
    uint32_t count = std::min<uint32_t>(c.mem.read<uint32_t>(list), 64);
    for (uint32_t i = 0; i < count; i++) menuBar.push_back(c.mem.read<uint32_t>(list + 4 + i * 4));
    menuBarFromNib = false;
    queueMenuBar();
}
// short GetWVariant(WindowRef): the window definition's variant, 0 (a document window).
B32_THUNK(_GetWVariant) {
    c.args.ptr();
    c.ret(0);
}
B32_THUNK(_NewRgn) {
    GuestAddr handle = c.heap.calloc(1, 4), region = c.heap.calloc(1, 10);
    c.mem.write<uint16_t>(region, 10);
    c.mem.write<uint32_t>(handle, region);
    c.ret(handle);
}
B32_THUNK(_SetRectRgn) {
    GuestAddr region = c.mem.read<uint32_t>(c.args.ptr());
    int16_t left = int16_t(c.args.u32()), top = int16_t(c.args.u32()), right = int16_t(c.args.u32()), bottom = int16_t(c.args.u32());
    const int16_t box[4] = {top, left, bottom, right};
    c.mem.write<uint16_t>(region, 10);
    c.mem.writeArray<int16_t>(region + 2, box, 4);
}

// --- mouse tracking, the event queue, the cursor and the About box -----------------------------

// OSStatus CreateMouseTrackingRegion(window, RgnHandle shape, clip, options, MouseTrackingRegionID id (2 words),
//                                    MouseTrackingRef *out): the mouse's events reach the window's handlers anyway.
B32_THUNK(_CreateMouseTrackingRegion) {
    for (int i = 0; i < 6; i++) c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, newHandle(c));
    c.ret(0);
}
B32_THUNK(_ReleaseMouseTrackingRegion) { c.ret(0); }
// OSStatus SetMouseCoalescingEnabled(Boolean enabled, Boolean *old)
B32_THUNK(_SetMouseCoalescingEnabled) {
    c.args.u32();
    if (GuestAddr old = c.args.ptr()) c.mem.write<uint8_t>(old, 1);
    c.ret(0);
}
B32_THUNK(_SetThemeCursor) { c.ret(0); }
// OSStatus SetAnimatedThemeCursor(ThemeCursor, UInt32 animationStep): as SetThemeCursor, which here changes nothing.
B32_THUNK(_SetAnimatedThemeCursor) { c.ret(0); }
// EventQueueRef GetCurrentEventQueue(): the same one queue.
B32_THUNK(_GetCurrentEventQueue) { c.ret(1); }
// EventQueueRef GetMainEventQueue(): the one queue.
B32_THUNK(_GetMainEventQueue) { c.ret(1); }
// OSStatus PostEventToQueue(queue, event, priority): the queue keeps its own reference and the event reaches
// the application's handlers when the event loop next runs, not before. A game that pumps the loop once a
// frame posts an event, runs the loop, and has that event's handler quit it: delivered on the spot, the quit
// would come before the loop it is meant to end.
B32_THUNK(_PostEventToQueue) {
    c.args.u32();
    GuestAddr event = c.args.ptr();
    auto it = events.find(event);
    if (it == events.end()) {
        c.ret(0);
        return;
    }
    it->second->references++;
    // kEventParamPostTarget ('ptrg', typeEventTargetRef): the target the event is sent to from the queue, else the
    // application (CarbonEvents.h). Super Nisqually's loading task posts its drawing to its game window so, and waited
    // for each while it went to the application, which has no handler for it.
    GuestAddr target = appTarget(c);
    auto post = it->second->params.find(fourCC("ptrg"));
    if (post != it->second->params.end() && post->second.size() == 4) {
        uint32_t named;
        std::memcpy(&named, post->second.data(), 4);
        named = GuestMemory::inGuestOrder(named);
        if (targets.count(named)) target = named;
    }
    Runtime *rt = &c.rt;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        if (!events.count(event)) return;
        // One that no handler takes is for the program's own wait for events, and ends it: REALbasic posts 'rbas' 'wake' when files are
        // dropped on a window, and handled the drop only at the next move of the mouse (RealConvert Encoding).
        const uint32_t cls = events[event]->cls, kind = events[event]->kind;
        bool handled = lastGuestPull <= 0;
        for (GuestAddr t = target; t && !handled;) {
            auto found = targets.find(t);
            if (found == targets.end()) break;
            for (Handler *h : found->second->handlers)
                for (auto [c1, k1] : h->types) handled |= c1 == cls && k1 == kind;
            t = found->second->parent;
        }
        if (!handled && passedOver.size() < 64) {
            PumpedEvent posted;
            posted.mouse = event;
            passedOver.push_back(posted);
            [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                             windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
            return;
        }
        dispatchTo(event, target);
        releaseEvent(*rt, event);
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
    c.ret(0);
}
B32_THUNK(_HIAboutBox) {
    ensureCarbonApplication();
    [NSApp orderFrontStandardAboutPanel:nil];
    c.ret(0);
}

// void GetKeys(KeyMap): 128 bits, a byte for every 8 key codes.
// A program on Cocoa's own event loop (a Unity player) never has its events pulled here, so the keys it sees
// through GetKeys are noted as the queue gives them out, from the first call on.
void watchKeysForGetKeys() {
    static bool watching = false;
    if (watching) return;
    watching = true;
    b32::appkit::observeDequeuedEvents(^(NSEvent *event) {
        if (event.type == NSEventTypeFlagsChanged) {
            static const struct { unsigned short key; NSEventModifierFlags flag; } kModifiers[] = {
                {55, NSEventModifierFlagCommand}, {56, NSEventModifierFlagShift}, {57, NSEventModifierFlagCapsLock},
                {58, NSEventModifierFlagOption}, {59, NSEventModifierFlagControl}};
            for (auto m : kModifiers) noteKey(m.key, event.modifierFlags & m.flag);
        } else if (event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) {
            noteKey(event.keyCode, event.type == NSEventTypeKeyDown);
        }
    });
}
B32_THUNK(_GetKeys) {
    watchKeysForGetKeys();
    c.mem.copyIn(c.args.ptr(), keyState, sizeof keyState);
}
namespace b32::appkit {
bool keyIsDown(unsigned short code) {
    watchKeysForGetKeys();
    return code < 128 && ((keyState[code >> 3] >> (code & 7)) & 1);
}
}  // namespace b32::appkit
// bool CGEventSourceKeyState(CGEventSourceStateID, CGKeyCode): from the same record of keys as GetKeys, so scripted
// keys count (Sam & Max 301 asks it each frame in play).
B32_THUNK(_CGEventSourceKeyState) {
    c.args.i32();  // state ID
    c.ret(b32::appkit::keyIsDown((unsigned short)c.args.u32()) ? 1 : 0);
}
// void GetMouse(Point *) (local to the current port), GetGlobalMouse. While a game has a full-screen picture
// (aglSetFullScreen, CGLSetFullScreen, an emulated display mode), global coordinates are those of the display it
// believes in, as a captured display's were: the point on the real screen is carried onto the picture. A port's
// window is measured from there too. Unity 3's player sets its port to a hidden window of its own (NewCWindow)
// before going full screen, and measured against the real screen, every point came 28 points (the picture's
// title bar) too low: Astroslugs' New button took clicks only above itself (9 December 2026).
namespace {
NSPoint guestGlobalMouse() {
    CGPoint game;
    if (b32::appkit::screenToGamePoint(NSPointToCGPoint(quartzMouse()), game)) return NSMakePoint(game.x, game.y);
    return globalMouse();
}
}  // namespace
B32_THUNK(_GetGlobalMouse) {
    GuestAddr out = c.args.ptr();
    NSPoint p = guestGlobalMouse();
    c.mem.write<int16_t>(out, int16_t(p.y));
    c.mem.write<int16_t>(out + 2, int16_t(p.x));
}
// OSStatus HIGetMousePosition(HICoordinateSpace, void *object, HIPoint *) (10.5): the mouse in the space asked, as
// HIPointConvert converts (AlterAeon, Tiles).
B32_THUNK(_HIGetMousePosition) {
    uint32_t space = c.args.u32();
    GuestAddr object = c.args.ptr(), out = c.args.ptr();
    NSPoint p = pointFromGlobal(guestGlobalMouse(), space, object);
    if (out) {
        c.mem.write<float>(out, float(p.x));
        c.mem.write<float>(out + 4, float(p.y));
    }
    c.ret(0);
}
B32_THUNK(_GetMouse) {
    GuestAddr out = c.args.ptr();
    NSPoint p = guestGlobalMouse();
    if (CWindow *w = windowOf(currentPort)) {
        NSRect bounds = globalBounds(w);
        b32::appkit::PortState st = b32::appkit::portState(currentPort);  // SetOrigin's origin
        p.x -= bounds.origin.x - st.originH;
        p.y -= bounds.origin.y - st.originV;
    }
    c.mem.write<int16_t>(out, int16_t(p.y));
    c.mem.write<int16_t>(out + 2, int16_t(p.x));
}
namespace {
uint32_t pressedButtons() {
    // A program that waits for the button by polling it and nothing else (Blades of Avernum's story screens) never
    // lets the main run loop turn: its dispatch queue (scripted input, timers) is serviced here, at most every 20 ms.
    // Events stay in their queue for the program's next event call.
    if (pthread_main_np()) {
        static double lastTurn = 0;
        double now = NSProcessInfo.processInfo.systemUptime;
        if (now - lastTurn > 0.02) {
            lastTurn = now;
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
        }
    }
    double x, y;
    bool down;
    uint32_t buttons = b32::appkit::scriptedPointer(x, y, down) ? (down ? 1 : 0) : uint32_t(NSEvent.pressedMouseButtons);
    if (b32::appkit::takeLatchedPress()) buttons |= 1;  // a quick click, let go before it was asked about
    return buttons;
}
}  // namespace
B32_THUNK(_Button) { c.ret(pressedButtons() & 1); }

// For classicui.mm (its bridges): GetMouse's point, StillDown's answer, EndUpdate's work, FrontWindow's window.
void b32_getMouseLocal(Call &c, GuestAddr out) {
    NSPoint p = globalMouse();
    if (CWindow *w = windowOf(currentPort)) {
        NSRect bounds = globalBounds(w);
        b32::appkit::PortState st = b32::appkit::portState(currentPort);
        p.x -= bounds.origin.x - st.originH;
        p.y -= bounds.origin.y - st.originV;
    }
    c.mem.write<int16_t>(out, int16_t(p.y));
    c.mem.write<int16_t>(out + 2, int16_t(p.x));
}
// A point of the current port on the program's screen (classicui.mm's pop-up menus).
void b32_localToGlobal(int &v, int &h) {
    CWindow *w = windowOf(currentPort);
    if (!w) return;
    const NSRect bounds = globalBounds(w);
    const b32::appkit::PortState st = b32::appkit::portState(currentPort);
    v += int(bounds.origin.y) - st.originV, h += int(bounds.origin.x) - st.originH;
}
bool b32_buttonDown(Call &) {
    if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
    return pressedButtons() & 1;
}
// OSStatus TrackMouseRegion(GrafPtr, RgnHandle, Boolean *ioWasInRgn, MouseTrackingResult *): waits for the button to
// come up (kMouseTrackingMouseUp, 2) or the pointer to leave or enter the region (kMouseTrackingMouseExited 3,
// kMouseTrackingMouseEntered 4), the region in the port's coordinates (the current port's with none); ioWasInRgn
// says where the pointer is after.
B32_THUNK(_TrackMouseRegion) {
    GuestAddr port = c.args.ptr(), region = c.args.ptr(), wasIn = c.args.ptr(), result = c.args.ptr();
    GuestAddr saved = currentPort;
    if (port) currentPort = port;
    GuestAddr point = c.heap.calloc(1, 4);
    bool was = wasIn && c.mem.read<uint8_t>(wasIn);
    uint32_t outcome = 2;
    for (;;) {
        bool down = b32_buttonDown(c);
        b32_getMouseLocal(c, point);
        bool in = region && b32::appkit::qdPointInRegion(c, region, c.mem.read<int16_t>(point), c.mem.read<int16_t>(point + 2));
        if (!down) {
            was = in, outcome = 2;
            break;
        }
        if (in != was) {
            was = in, outcome = in ? 4 : 3;
            break;
        }
        usleep(10000);
    }
    c.heap.free(point);
    currentPort = saved;
    if (wasIn) c.mem.write<uint8_t>(wasIn, was ? 1 : 0);
    if (result) c.mem.write<uint16_t>(result, uint16_t(outcome));
    c.ret(0);
}
// OSStatus TrackMouseLocationWithOptions(GrafPtr, OptionBits, EventTimeout, Point *outPt, UInt32 *outModifiers,
// MouseTrackingResult *) and TrackMouseLocation(GrafPtr, Point *, MouseTrackingResult *): wait for the button to
// go down (kMouseTrackingMouseDown 1) or up (kMouseTrackingMouseUp 2), or the pointer to move (dragged 5 with the
// button down, moved 9 without), or the timeout in seconds to pass (kMouseTrackingTimedOut 8; kEventDurationForever,
// below zero, never does); the point is in the port's coordinates (the current port's with none) (Sequoia, 10
// December 2026).
namespace {
void trackMouseLocation(Call &c, GuestAddr port, double timeout, GuestAddr outPoint, GuestAddr outModifiers,
                        GuestAddr outResult) {
    GuestAddr saved = currentPort;
    if (port) currentPort = port;
    GuestAddr point = c.heap.calloc(1, 4);
    b32_getMouseLocal(c, point);
    uint32_t start = c.mem.read<uint32_t>(point);
    // The state the button is in now, without taking a latched press (a quick click let go before anyone asked,
    // which the loop takes as a press): reading it here missed scripted clicks. A press that was only latched is
    // reported down, and up at the next call.
    static bool latchedDown = false;
    auto held = [] {
        double x, y;
        bool down = false;
        return b32::appkit::scriptedPointer(x, y, down) ? down : bool(NSEvent.pressedMouseButtons & 1);
    };
    bool wasDown = held() || latchedDown;
    latchedDown = false;
    NSTimeInterval until = NSProcessInfo.processInfo.systemUptime + timeout;
    uint16_t outcome = 8;
    for (;;) {
        // A call that doesn't wait only looks, leaving a latched press for the program's own button check (Sequoia's
        // getMouse asks for the pointer so, many times a second, and took its clicks); one that waits takes it.
        bool down;
        if (timeout == 0) {
            if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
            down = held();
        } else {
            down = b32_buttonDown(c);
            if (down && !wasDown) latchedDown = !held();
        }
        b32_getMouseLocal(c, point);
        if (down != wasDown) {
            outcome = down ? 1 : 2;
            break;
        }
        if (c.mem.read<uint32_t>(point) != start) {
            outcome = down ? 5 : 9;
            break;
        }
        if (timeout >= 0 && NSProcessInfo.processInfo.systemUptime >= until) break;
        usleep(5000);
    }
    if (outPoint) c.mem.write<uint32_t>(outPoint, c.mem.read<uint32_t>(point));
    if (outModifiers) c.mem.write<uint32_t>(outModifiers, carbonModifiers(NSEvent.modifierFlags));
    if (outResult) c.mem.write<uint16_t>(outResult, outcome);
    c.heap.free(point);
    currentPort = saved;
    c.ret(0);
}
}  // namespace
B32_THUNK(_TrackMouseLocationWithOptions) {
    GuestAddr port = c.args.ptr();
    c.args.u32();  // options (kTrackMouseLocationOptionDontConsumeMouseUp): no queue is taken from here
    double timeout = c.args.f64();
    GuestAddr outPoint = c.args.ptr(), outModifiers = c.args.ptr(), outResult = c.args.ptr();
    trackMouseLocation(c, port, timeout, outPoint, outModifiers, outResult);
}
B32_THUNK(_TrackMouseLocation) {
    GuestAddr port = c.args.ptr(), outPoint = c.args.ptr(), outResult = c.args.ptr();
    trackMouseLocation(c, port, -1, outPoint, 0, outResult);
}
void b32_endUpdate(Call &c, GuestAddr window) {
    if (CWindow *w = windowOf(window)) writeRectRegion(c.mem, c.mem.read<uint32_t>(w->handle + kUpdateRgn), 0, 0, 0, 0);
}
GuestAddr b32_frontWindow(Call &c) {
    linkWindows(c);
    for (NSWindow *ns in NSApp.orderedWindows) {
        if (!ns.visible) continue;
        for (auto &[handle, window] : windows)
            if (window->window == ns) return handle;
    }
    return 0;
}
// UInt32 GetCurrentEventButtonState(void) and GetCurrentButtonState(void): bit 0 the primary button.
B32_THUNK(_GetCurrentEventButtonState) { c.ret(pressedButtons()); }
B32_THUNK(_GetCurrentButtonState) { c.ret(pressedButtons()); }
// UInt32 GetCurrentEventKeyModifiers(void) and GetCurrentKeyModifiers(void): Carbon's modifier bits.
B32_THUNK(_GetCurrentEventKeyModifiers) { c.ret(carbonModifiers(NSEvent.modifierFlags)); }
B32_THUNK(_GetCurrentKeyModifiers) { c.ret(carbonModifiers(NSEvent.modifierFlags)); }
// WindowPartCode FindWindow(Point, WindowRef *): which window is under a point on the screen, front first, and
// which part: inMenuBar (1) above the menu bar's bottom, inContent (3) in a window's content, inDrag (4) in its title
// bar, inDesk (0) elsewhere. A Point { v, h } comes by value: one word, v the high half on PowerPC (its memory
// order), the low half on i386.
B32_THUNK(_FindWindow) {
    uint32_t packed = c.args.u32();
    GuestAddr out = c.args.ptr();
    int16_t v, h;
    b32::appkit::splitPoint(packed, v, h);
    if (out) c.mem.write<uint32_t>(out, 0);
    if (menusByPress.pressed && v == 1 && h == 1) return c.ret(1);  // inMenuBar, whatever window is at the screen's corner
    NSArray<NSWindow *> *ordered = NSApp.orderedWindows;
    NSPoint cocoa = guestToCocoa(h, v);
    for (NSWindow *ns in ordered) {
        if (!ns.visible || !NSPointInRect(cocoa, ns.frame)) continue;
        for (auto &[handle, w] : windows) {
            if (w->window != ns) continue;
            if (out) c.mem.write<uint32_t>(out, handle);
            NSRect content = [ns contentRectForFrameRect:ns.frame];
            static const bool trace = getenv("B32_TRACE_WINDOWS") != nullptr;
            int part = NSPointInRect(cocoa, content) ? 3 : 4;  // inContent, inDrag
            if (NSButton *close = [ns standardWindowButton:NSWindowCloseButton]; close && !close.hidden) {
                NSRect box = [ns convertRectToScreen:[close convertRect:close.bounds toView:nil]];
                if (NSPointInRect(cocoa, box)) part = 6;  // inGoAway
            }
            if (trace) log("FindWindow(%d, %d): 0x%08x '%s', part %d", h, v, handle, ns.title.UTF8String, part);
            return c.ret(part);
        }
    }
    if (getenv("B32_TRACE_WINDOWS")) {
        std::string frames;
        for (NSWindow *ns in ordered) frames += " '" + std::string(ns.title.UTF8String ?: "") + "' " + std::string(NSStringFromRect(ns.frame).UTF8String) + (ns.visible ? "" : " hidden");
        log("FindWindow(%d, %d): no window there;%s", h, v, frames.c_str());
    }
    c.ret(v < 22 ? 1 : 0);
}
// OSStatus HIWindowFindAtLocation(const HIPoint *, HICoordinateSpace, WindowRef start, OptionBits, WindowRef *, WindowPartCode
// *, HIPoint *inWindow) (10.5): the front window with the point in its frame, the part inContent (3) or inDrag (4), and
// the point from the window's corner; errWindowNotFound (-5603) when none is there.
B32_THUNK(_HIWindowFindAtLocation) {
    GuestAddr where = c.args.ptr();
    c.args.u32();
    c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr(), part = c.args.ptr(), local = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    if (part) c.mem.write<int16_t>(part, 0);
    if (!where) return c.ret(uint32_t(int32_t(-50)));
    float x = c.mem.read<float>(where), y = c.mem.read<float>(where + 4);
    NSPoint cocoa = guestToCocoa(x, y);
    for (NSWindow *ns in NSApp.orderedWindows) {
        if (!ns.visible || !NSPointInRect(cocoa, ns.frame)) continue;
        for (auto &[handle, w] : windows) {
            if (w->window != ns) continue;
            NSRect bounds = globalBounds(w);
            if (out) c.mem.write<uint32_t>(out, handle);
            if (part) c.mem.write<int16_t>(part, NSPointInRect(cocoa, [ns contentRectForFrameRect:ns.frame]) ? 3 : 4);
            if (local) c.mem.write<float>(local, x - float(bounds.origin.x)), c.mem.write<float>(local + 4, y - float(bounds.origin.y));
            return c.ret(0);
        }
    }
    c.ret(uint32_t(int32_t(-5603)));
}
// OSStatus FindWindowOfClass(const Point *where, WindowClass, WindowRef *out, WindowPartCode *part): FindWindow's
// answer for a point given by address (the class not checked: Lazarus asks for kAllWindowClasses);
// errWindowNotFound (-5603) when no window is there.
B32_THUNK(_FindWindowOfClass) {
    GuestAddr where = c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr(), part = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    if (part) c.mem.write<int16_t>(part, 0);
    if (!where) return c.ret(uint32_t(int32_t(-50)));
    int16_t v = c.mem.read<int16_t>(where), h = c.mem.read<int16_t>(where + 2);
    __block GuestAddr found = 0;
    __block int16_t code = 0;
    runOnMainThread(^{
        NSPoint cocoa = guestToCocoa(h, v);
        for (NSWindow *ns in NSApp.orderedWindows) {
            if (!ns.visible || !NSPointInRect(cocoa, ns.frame)) continue;
            for (auto &[handle, w] : windows)
                if (w->window == ns) {
                    found = handle;
                    code = NSPointInRect(cocoa, [ns contentRectForFrameRect:ns.frame]) ? 3 : 4;  // inContent, inDrag
                    return;
                }
        }
    });
    if (!found) return c.ret(uint32_t(int32_t(-5603)));
    if (out) c.mem.write<uint32_t>(out, found);
    if (part) c.mem.write<int16_t>(part, code);
    c.ret(0);
}
// WindowRef GetUserFocusWindow(void): the front window, as FrontNonFloatingWindow.
B32_THUNK(_GetUserFocusWindow) { c.ret(b32_frontWindow(c)); }
// Boolean IsWindowActive(WindowRef): its NSWindow is the key or main window.
B32_THUNK(_IsWindowActive) {
    CWindow *w = windowOf(c.args.ptr());
    if (!w) return c.ret(0);
    static const bool assume = getenv("B32_ASSUME_ACTIVE") != nullptr;
    __block bool active = false;
    NSWindow *ns = w->window;
    runOnMainThread(^{ active = ns.keyWindow || ns.mainWindow || (assume && ns.visible); });
    c.ret(active ? 1 : 0);
}
// OSStatus SetWindowModality(WindowRef, WindowModality, WindowRef unavailable): the window works as before, modal
// or not (nothing here blocks other windows' clicks); noErr.
namespace {
std::map<GuestAddr, std::pair<uint32_t, GuestAddr>> windowModality;  // as set: the kind and the unavailable window
}
B32_THUNK(_SetWindowModality) {
    GuestAddr window = c.args.ptr();
    uint32_t kind = c.args.u32();
    GuestAddr unavailable = c.args.ptr();
    if (!windowOf(window)) return c.ret(uint32_t(int32_t(-5600)));
    windowModality[window] = {kind, unavailable};
    c.ret(0);
}
// OSStatus GetWindowModality(WindowRef, WindowModality *, WindowRef *unavailable): what was set, else none (0).
B32_THUNK(_GetWindowModality) {
    GuestAddr window = c.args.ptr(), kind = c.args.ptr(), unavailable = c.args.ptr();
    if (!windowOf(window)) return c.ret(uint32_t(int32_t(-5600)));
    auto found = windowModality.find(window);
    if (kind) c.mem.write<uint32_t>(kind, found == windowModality.end() ? 0 : found->second.first);
    if (unavailable) c.mem.write<uint32_t>(unavailable, found == windowModality.end() ? 0 : found->second.second);
    c.ret(0);
}
// OSStatus MoveWindowStructure(WindowRef, short h, short v): the frame's top left (title bar included) to (h, v).
B32_THUNK(_MoveWindowStructure) {
    GuestAddr handle = c.args.ptr();
    int h = int16_t(c.args.u32()), v = int16_t(c.args.u32());
    CWindow *w = windowOf(handle);
    if (!w) return c.ret(uint32_t(int32_t(-5600)));
    runOnMainThread(^{
        programMoving = true;
        [w->window setFrameTopLeftPoint:guestToCocoa(h, v)];
        programMoving = false;
    });
    b32::appkit::syncWindowPort(c.rt, handle);
    c.ret(0);
}
B32_THUNK(_InitCursor) {}
// void HideCursor(void), ShowCursor(void): AppKit's hides, counted (the anaglyph calibration panel shows the cursor
// over itself by undoing as many as the program has outstanding: core/gl/anaglyph.mm).
namespace {
std::atomic<int> cursorHides{0};
}
namespace b32::appkit {
int cursorHideCount() { return cursorHides; }
}  // namespace b32::appkit
B32_THUNK(_HideCursor) {
    cursorHides++;
    [NSCursor hide];
}
B32_THUNK(_ShowCursor) {
    if (cursorHides > 0) cursorHides--;
    [NSCursor unhide];
}
// void ShieldCursor(const Rect *shieldRect, Point offsetPt): a hide that a ShowCursor undoes, as HideCursor's, here
// whether or not the pointer is in the rectangle (Real Ball shields its window's content as it starts a game).
B32_THUNK(_ShieldCursor) {
    cursorHides++;
    [NSCursor hide];
}
B32_THUNK(_SetSystemUIMode) { c.ret(0); }
// OSStatus BeginAppModalStateForWindow / EndAppModalStateForWindow(window): the alert's own run loop
// already keeps the application's other windows quiet.
B32_THUNK(_BeginAppModalStateForWindow) { c.ret(0); }
B32_THUNK(_EndAppModalStateForWindow) { c.ret(0); }
B32_THUNK(_GetSystemUIMode) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr();
    if (a) c.mem.write<uint32_t>(a, 0);
    if (b) c.mem.write<uint32_t>(b, 0);
}
B32_THUNK(_SysBeep) { NSBeep(); }
// void SndSetSysBeepState(short), SndGetSysBeepState(short *), OSErr SetSysBeepVolume(long), GetSysBeepVolume(long *): kept for the
// program. The Mac's own alert volume stays as it is. Revolution turns SysBeep off while its beep plays (sysBeepDisable 0, Enable 1).
static int16_t beepState = 1;
static uint32_t beepVolume = 0x01000100;
B32_THUNK(_SndSetSysBeepState) { beepState = int16_t(c.args.i32()); }
B32_THUNK(_SndGetSysBeepState) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, beepState);
}
B32_THUNK(_SetSysBeepVolume) {
    beepVolume = c.args.u32();
    c.ret(0);
}
B32_THUNK(_GetSysBeepVolume) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, beepVolume);
    c.ret(0);
}
// Boolean StillDown(void), WaitMouseUp(void): whether the button is still held. A program polls these in a loop
// of its own while a button is pressed (Cythera's main menu); on the main thread the main queue gets a turn each
// time, where a test run's scripted button-up waits.
B32_THUNK(_StillDown) {
    if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
    c.ret(pressedButtons() & 1);
}
B32_THUNK(_WaitMouseUp) {
    if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
    c.ret(pressedButtons() & 1);
}
// Boolean WaitMouseMoved(Point initialGlobalMouse), a Drag Manager utility (TP40001375): whether a press becomes a
// drag. Bridge32 waits while the button is held, and answers true once the mouse is more than 3 points from the
// point given, false when the button comes up first. REALbasic asks it on a click in a text field (Motor Pants!'s
// name field), and its absence ended the run.
B32_THUNK(_WaitMouseMoved) {
    int16_t v, h;
    b32::appkit::splitPoint(c.args.u32(), v, h);
    while (pressedButtons() & 1) {
        NSPoint p = guestGlobalMouse();
        if (std::abs(p.x - h) > 3 || std::abs(p.y - v) > 3) return c.ret(1);
        if (pthread_main_np()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        else std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    c.ret(0);
}
namespace {
// Where a window's port has its point 0,0 on the program's screen: the content's corner less the port's origin (SetOrigin). Presses in
// TexFinderX, whose engine scrolls its window with the origin, landed 20 points too high without it.
NSRect portOnScreen(CWindow *w) {
    const b32::appkit::PortState st = b32::appkit::portState(w->handle);
    return NSOffsetRect(globalBounds(w), -st.originH, -st.originV);
}
}  // namespace
// SInt16 GetMenuWidth(MenuRef), GetMenuHeight(MenuRef): AppKit's size of the menu.
namespace {
NSSize menuSize(GuestAddr handle) {
    CMenu *m = menuOf(handle);
    if (!m || !m->menu) return NSZeroSize;
    __block NSSize size = NSZeroSize;
    runOnMainThread(^{ size = m->menu.size; });
    return size;
}
}  // namespace
B32_THUNK(_GetMenuWidth) { c.ret(uint32_t(int32_t(std::ceil(menuSize(c.args.ptr()).width)))); }
B32_THUNK(_GetMenuHeight) { c.ret(uint32_t(int32_t(std::ceil(menuSize(c.args.ptr()).height)))); }
// void CalcMenuSize(MenuRef): AppKit sizes its menus.
B32_THUNK(_CalcMenuSize) { c.args.ptr(); }
B32_THUNK(_TickCount) { c.ret(uint32_t(NSProcessInfo.processInfo.systemUptime * 60)); }
// EventTime GetCurrentEventTime(void): seconds since the system started, a double.
B32_THUNK(_GetCurrentEventTime) { c.retF64(NSProcessInfo.processInfo.systemUptime); }
B32_THUNK(_GetDblTime) { c.ret(30); }
B32_THUNK(_LMGetDoubleTime) { c.ret(30); }  // half a second, in ticks

// void LocalToGlobal(Point *): by where the current port sits on screen.
// Rect *QDLocalToGlobalRect(CGrafPtr port, Rect *bounds): both corners, from the port's window.
B32_THUNK(_QDLocalToGlobalRect) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    if (w && rect) {
        const NSRect bounds = portOnScreen(w);
        for (uint32_t i = 0; i < 4; i++)
            c.mem.write<int16_t>(rect + i * 2, int16_t(c.mem.read<int16_t>(rect + i * 2) + (i & 1 ? bounds.origin.x : bounds.origin.y)));
    }
    c.ret(rect);
}
B32_THUNK(_LocalToGlobal) {
    GuestAddr point = c.args.ptr();
    int16_t v = c.mem.read<int16_t>(point), h = c.mem.read<int16_t>(point + 2);
    CWindow *w = windowOf(currentPort);
    if (w) {
        const NSRect bounds = portOnScreen(w);
        c.mem.write<int16_t>(point, int16_t(v + bounds.origin.y));
        c.mem.write<int16_t>(point + 2, int16_t(h + bounds.origin.x));
    }
    if (getenv("B32_TRACE_EVENT_PARAMS")) {
        GuestAddr handle = currentPort ? c.mem.read<uint32_t>(currentPort + b32::appkit::kPortPixMap) : 0;
        GuestAddr map = handle ? c.mem.read<uint32_t>(handle) : 0;
        log("LocalToGlobal: port 0x%08x (%s, PixMap bounds {%d,%d,%d,%d}) v %d h %d -> v %d h %d", currentPort,
            w ? "a window's" : "no window", map ? c.mem.read<int16_t>(map + 6) : 0, map ? c.mem.read<int16_t>(map + 8) : 0,
            map ? c.mem.read<int16_t>(map + 10) : 0, map ? c.mem.read<int16_t>(map + 12) : 0, v, h,
            c.mem.read<int16_t>(point), c.mem.read<int16_t>(point + 2));
    }
}
// Point *QDLocalToGlobalPoint(CGrafPtr, Point *), QDGlobalToLocalPoint(CGrafPtr, Point *): the same for the port given,
// and the point's address back (wxWidgets 2.8: the Swords & Soldiers launcher).
namespace {
void convertPortPoint(Call &c, int sign) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr point = c.args.ptr();
    if (w && point) {
        const NSRect bounds = portOnScreen(w);
        c.mem.write<int16_t>(point, int16_t(c.mem.read<int16_t>(point) + sign * int(bounds.origin.y)));
        c.mem.write<int16_t>(point + 2, int16_t(c.mem.read<int16_t>(point + 2) + sign * int(bounds.origin.x)));
    }
    c.ret(point);
}
}  // namespace
B32_THUNK(_QDLocalToGlobalPoint) { convertPortPoint(c, 1); }
B32_THUNK(_QDGlobalToLocalPoint) { convertPortPoint(c, -1); }
// void GlobalToLocal(Point *): from the screen's coordinates to the current window's, LocalToGlobal undone.
B32_THUNK(_GlobalToLocal) {
    GuestAddr point = c.args.ptr();
    int16_t v = c.mem.read<int16_t>(point), h = c.mem.read<int16_t>(point + 2);
    CWindow *w = windowOf(currentPort);
    if (w) {
        const NSRect bounds = portOnScreen(w);
        c.mem.write<int16_t>(point, int16_t(v - bounds.origin.y));
        c.mem.write<int16_t>(point + 2, int16_t(h - bounds.origin.x));
    }
    if (getenv("B32_TRACE_EVENT_PARAMS"))
        log("GlobalToLocal: port 0x%08x (%s) v %d h %d -> v %d h %d", currentPort, w ? "a window's" : "no window", v, h,
            c.mem.read<int16_t>(point), c.mem.read<int16_t>(point + 2));
}
// QuickDraw's current port, all games ask it to remember for them.
B32_THUNK(_SetPort) { b32::appkit::setCurrentPort(c.rt, c.args.ptr()); }
bool b32::appkit::portReadInDraw = false;
B32_THUNK(_GetPort) {
    b32::appkit::portReadInDraw = true; c.mem.write<uint32_t>(c.args.ptr(), currentPort); }
B32_THUNK(_SetPortDialogPort) { b32::appkit::setCurrentPort(c.rt, c.args.ptr()); }
B32_THUNK(_GetPortBounds) {
    GuestAddr port = c.args.ptr(), out = c.args.ptr();
    b32::appkit::syncWindowPort(c.rt, port);  // a window's: its content's size at its origin
    for (uint32_t i = 0; i < 8; i++) c.mem.write<uint8_t>(out + i, c.mem.read<uint8_t>(port + b32::appkit::kPortRect + i));
    c.ret(out);
}

// --- dialogs ------------------------------------------------------------------------------
//
// The Dialog Manager's dialogs and alerts, from their 'DLOG', 'ALRT' and 'DITL' resources: a
// window with a control for each item, laid out where the item list puts it (user items,
// pictures and icons draw nothing yet). A dialog is the window it shows in, as it was in the
// classic Mac OS. ModalDialog returns, as it did, when an enabled item is hit: a button
// pressed, or a key typed into an edit field.

namespace {
constexpr uint8_t kItemDisabled = 128, kButtonItem = 4, kCheckItem = 5, kRadioItem = 6, kControlItem = 7,
                  kStaticTextItem = 8, kEditTextItem = 16;
enum AlertIcon { kNoIcon, kStopIcon, kNoteIcon, kCautionIcon };

struct DItem {
    uint8_t type;
    NSRect rect;
    NSView *view;
    GuestAddr handle;  // what GetDialogItem hands out for the item
};
struct CDialog {
    CWindow *window;
    std::vector<DItem> items;  // item n is items[n - 1]
    GuestAddr textEdit = 0;    // the one TEHandle for whichever edit field has the focus
    int16_t hit = 0;
};
std::unordered_map<GuestAddr, CDialog *> dialogs;                          // by the dialog's window
std::unordered_map<GuestAddr, std::pair<CDialog *, int>> dialogItemHandles;  // an item's handle: its dialog and number
std::vector<CDialog *> dialogOrder;  // the most recently shown last: the one ModalDialog runs
bool modalDialogUp() {
    for (CDialog *d : dialogOrder)
        if (d->window->modalClass && d->window->window.visible) return true;
    return false;
}

CDialog *dialogOf(GuestAddr handle) {
    auto it = dialogs.find(handle);
    return it == dialogs.end() ? nullptr : it->second;
}
DItem *itemOf(CDialog *d, int item) { return d && item >= 1 && size_t(item) <= d->items.size() ? &d->items[size_t(item) - 1] : nullptr; }
DItem *itemForHandle(GuestAddr handle) {
    auto it = dialogItemHandles.find(handle);
    return it == dialogItemHandles.end() ? nullptr : itemOf(it->second.first, it->second.second);
}

// The Resource Manager flips the system's resource types to the host's byte order as it loads them.
int16_t field16(const uint8_t *p) {
    int16_t v;
    std::memcpy(&v, p, 2);
    return v;
}
NSRect resourceRect(const uint8_t *p) {  // top, left, bottom, right
    int16_t t = field16(p), l = field16(p + 2), b = field16(p + 4), r = field16(p + 6);
    return NSMakeRect(l, t, r - l, b - t);
}
NSString *pascalText(const uint8_t *p, size_t length) {
    return [[NSString alloc] initWithBytes:p length:length encoding:NSMacOSRomanStringEncoding] ?: @"";
}
NSString *guestPascal(Call &c, GuestAddr p) {
    return p ? pascalText(c.mem.ptr<uint8_t>(p + 1), c.mem.read<uint8_t>(p)) : @"";
}
}  // namespace

// Button presses and typing in a dialog end the ModalDialog that is waiting for them.
@interface B32DialogResponder : NSObject <NSTextFieldDelegate>
@end
@implementation B32DialogResponder
- (void)hitItem:(NSInteger)item inWindow:(NSWindow *)window {
    for (auto &[handle, d] : dialogs)
        if (d->window->window == window) {
            DItem *it = itemOf(d, int(item));
            if (!it || it->type & kItemDisabled) return;
            d->hit = int16_t(item);
            if (NSApp.modalWindow == window) return [NSApp stopModal];
            // One that the program runs from its own event loop, with DialogSelect: the press is a mouse-down event in the item.
            // DiskTracker's Registration window stayed after Not Yet.
            const NSRect g = globalBounds(d->window);
            PumpedEvent press;
            press.valid = true, press.what = 1, press.where = NSMakePoint(NSMinX(g) + NSMidX(it->rect), NSMinY(g) + NSMidY(it->rect));
            postedEvents.push_back(press);
            [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                             windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
            return;
        }
}
- (void)pressed:(NSButton *)sender {
    // The Dialog Manager doesn't change a check box or radio button item when it is clicked: the program does, on
    // ModalDialog's item hit, with SetControlValue. AppKit has already changed it (and a radio button's siblings), so
    // the window's check boxes and radio buttons are put back to what the program set.
    auto it = controlByView.find(sender);
    if (it != controlByView.end() && it->second->kind == Kind::CheckBox && it->second->window)
        for (CControl *other : it->second->window->controls)
            if (other->kind == Kind::CheckBox) applyValue(other);
    [self hitItem:sender.tag inWindow:sender.window];
}
- (void)controlTextDidChange:(NSNotification *)note {
    NSTextField *field = note.object;
    [self hitItem:field.tag inWindow:field.window];
}
@end

namespace {
B32DialogResponder *dialogResponder() {
    static B32DialogResponder *shared = [[B32DialogResponder alloc] init];
    return shared;
}

// ^0 to ^3 replaced by ParamText's strings, as the Dialog Manager does in static text: an alert's message, any
// dialog's static text, and StandardAlert's, which was made of static text items (CrossCards', Bubble Trouble's and
// StarCraft's start-up alerts said only "^0" without them; Turing Time's REALbasic runtime error too).
NSString *withParamText(NSString *text) {
    for (int i = 0; i < 4; i++) {
        const std::string &param = b32::appkit::classicParamTextOf(i);
        NSString *with = [[NSString alloc] initWithBytes:param.data() length:param.size() encoding:NSMacOSRomanStringEncoding];
        text = [text stringByReplacingOccurrencesOfString:[NSString stringWithFormat:@"^%d", i] withString:with ?: @""];
        [with release];
    }
    return text;
}
// A picture item: its 'PICT' (the item's data is the resource id; the host may have swapped the DITL's bytes, so the
// other order is tried when no picture has the first) drawn at the item's size, as an image (CrossCards' registration
// dialog, its About box and its end-of-trial notice keep their text in pictures, and showed only their buttons).
NSView *pictureItemView(Call &c, const uint8_t *data, NSRect rect) {
    std::vector<uint8_t> pict;
    int16_t id = int16_t(data[0] << 8 | data[1]), swapped = int16_t(data[1] << 8 | data[0]);
    if (!b32::appkit::resourceBytes('PICT', id, pict) && !b32::appkit::resourceBytes('PICT', swapped, pict)) return nil;
    int width = int(rect.size.width), height = int(rect.size.height);
    // Drawn on white and on black: how far a pixel differs is how clear the picture leaves it, with the items under it
    // shown and clicked there (Apeiron X's settings: a picture of a frame around the check boxes).
    std::vector<uint8_t> rgb, onBlack;
    if (!b32::appkit::renderPicture(c, pict, width, height, rgb) || !b32::appkit::renderPicture(c, pict, width, height, onBlack, 0)) return nil;
    NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:width pixelsHigh:height
                                                                  bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
                                                                 colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:width * 4
                                                                   bitsPerPixel:32] autorelease];
    bool clear = false;
    for (size_t i = 0; i < size_t(width) * size_t(height); i++) {
        int through = 0;
        for (size_t k = 0; k < 3; k++) through = std::max(through, rgb[i * 3 + k] - onBlack[i * 3 + k]);
        for (size_t k = 0; k < 3; k++) rep.bitmapData[i * 4 + k] = std::min<int>(onBlack[i * 3 + k], 255 - through);  // premultiplied
        rep.bitmapData[i * 4 + 3] = uint8_t(255 - through);
        clear |= through == 255;
    }
    NSImage *image = [[[NSImage alloc] initWithSize:NSMakeSize(width, height)] autorelease];
    [image addRepresentation:rep];
    NSImageView *view = clear ? [[[B32ClearPicture alloc] initWithFrame:rect] autorelease] : [NSImageView imageViewWithImage:image];
    view.image = image;
    view.imageScaling = NSImageScaleAxesIndependently;
    view.frame = rect;
    return view;
}
NSView *makeItemView(uint8_t type, NSRect rect, NSString *text, int item) {
    switch (type & ~kItemDisabled) {
    case kButtonItem: {
        // A push button's bezel has a margin around what a classic button's rectangle covered.
        NSButton *b = [NSButton buttonWithTitle:text target:dialogResponder() action:@selector(pressed:)];
        b.frame = NSInsetRect(rect, -6, -6);
        b.tag = item;
        return b;
    }
    case kCheckItem:
    case kRadioItem: {
        NSButton *b = type == kCheckItem ? [NSButton checkboxWithTitle:text target:dialogResponder() action:@selector(pressed:)]
                                         : [NSButton radioButtonWithTitle:text target:dialogResponder() action:@selector(pressed:)];
        b.frame = rect;
        b.tag = item;
        return b;
    }
    case kStaticTextItem: {
        text = withParamText(text);
        NSTextField *label = [NSTextField wrappingLabelWithString:text];
        label.font = [NSFont systemFontOfSize:12];
        label.frame = NSMakeRect(rect.origin.x, rect.origin.y, rect.size.width, rect.size.height + 4);
        return label;
    }
    case kEditTextItem: {
        // An edit item's rectangle is its text; the frame went around it, three points out.
        NSTextField *field = [NSTextField textFieldWithString:text];
        field.font = [NSFont systemFontOfSize:12];
        field.frame = NSInsetRect(rect, -3, -3);
        field.delegate = dialogResponder();
        field.tag = item;
        return field;
    }
    default:  // user items, pictures, icons and controls draw nothing of their own here
        return nil;
    }
}

// A control item's view from its 'CNTL' (the item's data is the resource id, in either byte order as for pictures; the
// resource's bytes are big-endian: rect, value, visible, max, min, procID, refCon, title). Two of the Appearance
// Manager's controls are made (ControlDefinitions.h): tabs (procID 128-135; the value is the 'tab#' id, whose
// entries are an icon suite id, a name and 6 reserved bytes), as a segmented control over a box; and the popup
// button (procID 400-415; the minimum is the 'MENU' id and the maximum the title's width, as StarCraft's CNTLs and
// MENUs pair up), as a title and a pop-up button. Others (a program's own CDEF) show nothing. `out` gets the
// control's kind and its value, minimum and maximum after creation.
NSView *controlItemView(const uint8_t *data, NSRect rect, int item, CControl *out, NSView *content) {
    out->kind = Kind::Pane;
    std::vector<uint8_t> cntl;
    int16_t id = int16_t(data[0] << 8 | data[1]), swapped = int16_t(data[1] << 8 | data[0]);
    if (!b32::appkit::resourceBytes('CNTL', id, cntl) && !b32::appkit::resourceBytes('CNTL', swapped, cntl)) return nil;
    if (cntl.size() < 22) return nil;
    auto be16 = [](const std::vector<uint8_t> &b, size_t at) { return int16_t(b[at] << 8 | b[at + 1]); };
    auto pstr = [](const std::vector<uint8_t> &b, size_t at) -> NSString * {
        if (at >= b.size()) return @"";
        size_t length = std::min<size_t>(b[at], b.size() - at - 1);
        return [[[NSString alloc] initWithBytes:b.data() + at + 1 length:length encoding:NSMacOSRomanStringEncoding] autorelease] ?: @"";
    };
    int16_t value = be16(cntl, 8), maximum = be16(cntl, 12), minimum = be16(cntl, 14), procID = be16(cntl, 16);
    NSString *title = pstr(cntl, 22);
    if (procID >= 128 && procID <= 135) {
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        std::vector<uint8_t> tabs;
        if (value && b32::appkit::resourceBytes('tab#', value, tabs) && tabs.size() >= 4) {
            size_t at = 4;
            for (int i = 0, count = be16(tabs, 2); i < count && at + 3 <= tabs.size(); i++) {
                [names addObject:pstr(tabs, at + 2)];
                at += 3 + tabs[at + 2] + 6;
            }
        }
        NSBox *box = [[[NSBox alloc] initWithFrame:NSMakeRect(rect.origin.x, rect.origin.y + 11, rect.size.width, rect.size.height - 11)] autorelease];
        box.titlePosition = NSNoTitle;
        [content addSubview:box];
        NSSegmentedControl *tabsView = [NSSegmentedControl segmentedControlWithLabels:names trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                                target:dialogResponder() action:@selector(pressed:)];
        [tabsView sizeToFit];
        NSSize size = tabsView.frame.size;
        tabsView.frame = NSMakeRect(NSMidX(rect) - size.width / 2, rect.origin.y, size.width, size.height);
        tabsView.selectedSegment = 0;
        tabsView.tag = item;
        out->kind = Kind::Tabs, out->value = 1, out->minimum = 1, out->maximum = int32_t(names.count), out->label = box;
        return tabsView;
    }
    if (procID >= 400 && procID <= 415) {
        // 'MENU': id, width, height, procID, filler, enable flags, title; then each item's text and 4 bytes, to a 0
        std::vector<uint8_t> menu;
        NSPopUpButton *popup = [[[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO] autorelease];
        if (b32::appkit::resourceBytes('MENU', minimum, menu) && menu.size() > 14) {
            size_t at = 14 + 1 + menu[14];
            while (at < menu.size() && menu[at]) {
                NSString *text = pstr(menu, at);
                if ([text isEqualToString:@"-"]) [popup.menu addItem:NSMenuItem.separatorItem];
                else [popup addItemWithTitle:text];
                at += 1 + menu[at] + 4;
            }
        }
        CGFloat titleWidth = maximum > 0 && maximum < rect.size.width ? maximum : 0;
        if (title.length) {
            NSTextField *label = [NSTextField labelWithString:title];
            label.font = [NSFont systemFontOfSize:12];
            [label sizeToFit];
            if (!titleWidth) titleWidth = label.frame.size.width + 4;
            label.frame = NSMakeRect(rect.origin.x, rect.origin.y + (rect.size.height - label.frame.size.height) / 2, titleWidth, label.frame.size.height);
            [content addSubview:label];
            out->label = label;
        }
        popup.frame = NSMakeRect(rect.origin.x + titleWidth, rect.origin.y - 2, rect.size.width - titleWidth, rect.size.height + 4);
        popup.target = dialogResponder();
        popup.action = @selector(pressed:);
        popup.tag = item;
        out->kind = Kind::Popup, out->value = 1, out->minimum = 1, out->maximum = int32_t(popup.numberOfItems);
        return popup;
    }
    return nil;
}

// A dialog from item list `ditl` in a window whose content is `size`, centered on the main screen.
CDialog *makeDialog(Call &c, NSSize size, NSString *title, int16_t ditl, AlertIcon icon) {
    Handle list = GetResource('DITL', ditl);
    if (!list || GetHandleSize(list) < 2) {
        log("Dialog Manager: no 'DITL' %d", ditl);
        return nullptr;
    }
    ensureCarbonApplication();
    B32GameWindow *ns = [[B32GameWindow alloc] initWithContentRect:NSMakeRect(0, 0, size.width, size.height)
                                                         styleMask:NSWindowStyleMaskTitled
                                                           backing:NSBackingStoreBuffered
                                                             defer:NO];
    ns.title = title ?: @"";
    [ns center];
    auto *d = new CDialog{registerWindow(c, ns)};
    d->window->dialog = true;
    c.mem.write<int16_t>(d->window->handle + kWindowKind, 2);  // dialogKind
    if (icon != kNoIcon) {
        static const OSType types[] = {0, kAlertStopIcon, kAlertNoteIcon, kAlertCautionIcon};
        NSImageView *image = [NSImageView imageViewWithImage:[NSWorkspace.sharedWorkspace iconForFileType:NSFileTypeForHFSTypeCode(types[icon])]];
        image.frame = NSMakeRect(20, 10, 32, 32);
        [d->window->content addSubview:image];
    }
    const uint8_t *p = reinterpret_cast<const uint8_t *>(*list), *end = p + GetHandleSize(list);
    int count = field16(p) + 1;
    p += 2;
    for (int i = 1; i <= count && p + 14 <= end; i++) {
        DItem item{p[12], resourceRect(p + 4), nil, c.heap.calloc(1, 8)};
        uint8_t length = p[13];
        NSString *text = (item.type & ~kItemDisabled) == kControlItem ? @"" : pascalText(p + 14, length);
        item.view = makeItemView(item.type, item.rect, text, i);
        if ((item.type & ~kItemDisabled) == 64 && length >= 2) item.view = pictureItemView(c, p + 14, item.rect);  // kPicItem
        // Buttons, check boxes, radio buttons and control items are controls, the item's handle the ControlRef, so the
        // Control Manager's calls reach them (StarCraft's Startup Options set, hide and dim them so).
        uint8_t kind = item.type & ~kItemDisabled;
        CControl *control = nullptr;
        if (kind == kControlItem && length >= 2) {
            control = new CControl{};
            item.view = controlItemView(p + 14, item.rect, i, control, d->window->content);
        } else if ((kind == kButtonItem || kind == kCheckItem || kind == kRadioItem) && item.view) {
            control = new CControl{};
            control->kind = kind == kButtonItem ? Kind::Button : Kind::CheckBox;
            control->maximum = 1;
        }
        if (control) {
            control->handle = item.handle;
            control->target = makeTarget(c, d->window->target);
            control->window = d->window;
            control->view = item.view;
            if (item.view) controlByView[item.view] = control;
            controls[item.handle] = control;
            d->window->controls.push_back(control);
        }
        if (item.view) [d->window->content addSubview:item.view];
        dialogItemHandles[item.handle] = {d, i};
        d->items.push_back(item);
        p += 14 + length + (length & 1);
    }
    ns.autorecalculatesKeyViewLoop = YES;
    for (DItem &item : d->items)  // the first edit field starts with the focus
        if ((item.type & ~kItemDisabled) == kEditTextItem) {
            [ns makeFirstResponder:item.view];
            break;
        }
    dialogs[d->window->handle] = d;
    dialogOrder.push_back(d);
    return d;
}

void setDefaultItem(CDialog *d, int item, NSString *key) {
    if (DItem *it = itemOf(d, item))
        if ([it->view isKindOfClass:NSButton.class]) ((NSButton *)it->view).keyEquivalent = key;
}

void disposeDialog(Call &c, CDialog *d) {
    CWindow *w = d->window;
    if (w->window.visible) exposeUnder(c, w);
    const bool wasKey = w->window.keyWindow;
    [w->window orderOut:nil];
    w->window.delegate = nil;
    activateNext(wasKey);
    for (DItem &item : d->items) dialogItemHandles.erase(item.handle);
    std::erase(dialogOrder, d);
    dialogs.erase(w->handle);
    windows.erase(w->handle);
    {
        std::lock_guard guard(windowOrderLock);
        std::erase(windowOrder, w);
    }
    delete d;
}

// Shows `d` modally until an enabled item is hit, and returns that item.
// A dialog's place in the screen's pixels erased to white as it comes up, as a window's content was on a Mac: the
// program's drawing in its port (user items) is shown over them, and before this the pixels were whatever the window
// behind had drawn there (CrossCards' About box showed its title picture through it).
void eraseWindowPixels(CWindow *w, NSRect part);
void eraseDialogPixels(CDialog *d) { eraseWindowPixels(d->window, NSZeroRect); }
// A window's place in the screen's pixels erased to its content colour (white unless SetWindowContentColor named
// another), but for the parts of it the windows in front cover: a
// window shown behind another (Street Cred's backdrop, behind its stage) leaves the other's picture alone. `part`, in the
// content's coordinates, is the only part erased when it is not empty.
void eraseWindowPixels(CWindow *window, NSRect part) {
    // An overlay window's pixels are its own (overlayPixels), clear where nothing is drawn. The screen's under it are the
    // windows' behind it (fishdog.net's games: the backdrop turned white under every picture).
    if (window->overlay) return;
    Runtime &rt = runtime();
    GuestMemory &mem = rt.mem();
    GuestAddr map = mem.read<uint32_t>(b32::appkit::screenPixMap(rt));
    GuestAddr base = map ? mem.read<uint32_t>(map) : 0;
    if (!base) return;
    uint32_t rowBytes = mem.read<uint16_t>(map + 4) & 0x3FFF;
    int top = mem.read<int16_t>(map + 6), left = mem.read<int16_t>(map + 8);
    int bottom = mem.read<int16_t>(map + 10), right = mem.read<int16_t>(map + 12);
    NSRect g = globalBounds(window);
    int t = std::max(int(g.origin.y), top), l = std::max(int(g.origin.x), left);
    int b = std::min(int(NSMaxY(g)), bottom), r = std::min(int(NSMaxX(g)), right);
    if (!NSIsEmptyRect(part)) {
        t = std::max(t, int(std::floor(g.origin.y + NSMinY(part)))), l = std::max(l, int(std::floor(g.origin.x + NSMinX(part))));
        b = std::min(b, int(std::ceil(g.origin.y + NSMaxY(part)))), r = std::min(r, int(std::ceil(g.origin.x + NSMaxX(part))));
    }
    if (r <= l) return;
    std::vector<std::array<int, 4>> above;
    b32::appkit::windowsAbove(window->handle, above);
    std::vector<bool> keep(size_t(r - l));
    const uint32_t pixel = GuestMemory::inGuestOrder(0xFF000000u | window->contentColor);  // xRGB, in the guest's order
    for (int y = t; y < b; y++) {
        std::fill(keep.begin(), keep.end(), false);
        for (const auto &a : above)
            if (y >= a[0] && y < a[2])
                for (int x = std::max(a[1], l); x < std::min(a[3], r); x++) keep[size_t(x - l)] = true;
        uint8_t *row = mem.ptr<uint8_t>(base + uint32_t(y - top) * rowBytes + uint32_t(l - left) * 4);
        for (int x = l; x < r;) {
            if (keep[size_t(x - l)]) { x++; continue; }
            int end = x;
            while (end < r && !keep[size_t(end - l)]) end++;
            for (int i = x; i < end; i++) std::memcpy(row + size_t(i - l) * 4, &pixel, 4);
            x = end;
        }
    }
}
int16_t runDialog(CDialog *d) {
    d->hit = 0;
    NSWindow *ns = d->window->window;
    eraseDialogPixels(d);
    // ModalDialog's standard filter: Return and Enter are a click on item 1 when the program named no default button
    // (CrossCards' New Game dialog never does).
    bool hasDefault = false;
    for (DItem &item : d->items)
        if ([item.view isKindOfClass:NSButton.class] && [((NSButton *)item.view).keyEquivalent isEqualToString:@"\r"]) hasDefault = true;
    if (!hasDefault) setDefaultItem(d, 1, @"\r");
    while (!d->hit) {
        [ns makeKeyAndOrderFront:nil];
        [NSApp runModalForWindow:ns];
        if (!ns.visible) break;  // closed some other way
    }
    return d->hit;
}

// short Alert/StopAlert/NoteAlert/CautionAlert(short alertID, ModalFilterUPP)
void runAlert(Call &c, AlertIcon icon) {
    int16_t alertID = int16_t(c.args.u32());
    GuestAddr filter = c.args.ptr();
    if (filter) log("Dialog Manager: alert %d's filter isn't called", alertID);
    Handle alert = GetResource('ALRT', alertID);
    if (!alert || GetHandleSize(alert) < 12) {
        log("Dialog Manager: no 'ALRT' %d", alertID);
        return c.ret(uint32_t(-1));
    }
    const uint8_t *p = reinterpret_cast<const uint8_t *>(*alert);
    CDialog *d = makeDialog(c, resourceRect(p).size, @"", field16(p + 8), icon);
    if (!d) return c.ret(uint32_t(-1));
    setDefaultItem(d, 1, @"\r");
    // Edit fields and checkboxes in an alert don't end it; only its buttons do.
    int16_t hit;
    do hit = runDialog(d);
    while (hit && (itemOf(d, hit)->type & ~kItemDisabled) != kButtonItem);
    disposeDialog(c, d);
    c.ret(uint32_t(hit));
}

// The field editor of a dialog's text field, if it has the focus.
NSText *editorOf(NSView *view) { return [view isKindOfClass:NSTextField.class] ? ((NSTextField *)view).currentEditor : nil; }
}  // namespace

// DialogRef GetNewDialog(short dialogID, void *storage, WindowRef behind)
B32_THUNK(_GetNewDialog) {
    int16_t dialogID = int16_t(c.args.u32());
    Handle dlog = GetResource('DLOG', dialogID);
    if (!dlog || GetHandleSize(dlog) < 21) {
        log("Dialog Manager: no 'DLOG' %d", dialogID);
        return c.ret(0);
    }
    const uint8_t *p = reinterpret_cast<const uint8_t *>(*dlog);
    log("Dialog Manager: 'DLOG' %d, items 'DITL' %d", dialogID, field16(p + 18));
    // bounds, procID, visible, goAway, refCon, items, title
    CDialog *d = makeDialog(c, resourceRect(p).size, pascalText(p + 21, p[20]), field16(p + 18), kNoIcon);
    if (!d) return c.ret(0);
    // dBoxProc, movableDBoxProc, and kWindowModalDialogProc to kWindowMovableModalGrowProc (MacWindows.h).
    const int procID = field16(p + 8);
    d->window->modalClass = procID == 1 || procID == 5 || (procID >= 1042 && procID <= 1046);
    std::memcpy(&d->window->refcon, p + 14, 4);
    c.mem.write<uint32_t>(d->window->handle + kWindowRefCon, d->window->refcon);
    if (p[10]) [d->window->window makeKeyAndOrderFront:nil];
    c.ret(d->window->handle);
}
B32_THUNK(_DisposeDialog) {
    if (CDialog *d = dialogOf(c.args.ptr())) disposeDialog(c, d);
}
// WindowRef GetDialogWindow(DialogRef): a dialog is its window. A standard alert is the host's,
// with no Carbon window behind it.
B32_THUNK(_GetDialogWindow) {
    GuestAddr dialog = c.args.ptr();
    c.ret(dialogOf(dialog) || standardSheets.count(dialog) ? dialog : 0);
}
B32_THUNK(_GetDialogFromWindow) {
    GuestAddr window = c.args.ptr();
    c.ret(dialogOf(window) ? window : 0);
}
// OSErr AppendDialogItemList(DialogRef, SInt16 ditlID, DITLMethod): the dialog stays as it is. SuperCard adds an icon to a
// standard alert with it, which is the Mac's alert here.
B32_THUNK(_AppendDialogItemList) { c.ret(0); }
// OSErr SetDialogDefaultItem(DialogRef, short) / SetDialogCancelItem(DialogRef, short)
B32_THUNK(_SetDialogDefaultItem) {
    CDialog *d = dialogOf(c.args.ptr());
    setDefaultItem(d, int16_t(c.args.u32()), @"\r");
    c.ret(0);
}
// SInt16 GetDialogDefaultItem(DialogRef); DialogItemIndexZeroBased FindDialogItem(DialogRef, Point local), -1 for none.
B32_THUNK(_GetDialogDefaultItem) {
    CDialog *d = dialogOf(c.args.ptr());
    int found = 0;
    for (size_t i = 0; d && i < d->items.size() && !found; i++)
        if ([d->items[i].view isKindOfClass:NSButton.class] && [((NSButton *)d->items[i].view).keyEquivalent isEqualToString:@"\r"]) found = int(i) + 1;
    c.ret(uint32_t(found));
}
B32_THUNK(_FindDialogItem) {
    CDialog *d = dialogOf(c.args.ptr());
    const uint32_t point = c.args.u32();
    const NSPoint at = NSMakePoint(int16_t(point >> 16), int16_t(point & 0xFFFF));
    int found = -1;
    for (size_t i = 0; d && i < d->items.size() && found < 0; i++)
        if (NSPointInRect(at, d->items[i].rect)) found = int(i);
    c.ret(uint32_t(found));
}
B32_THUNK(_SetDialogCancelItem) {
    CDialog *d = dialogOf(c.args.ptr());
    setDefaultItem(d, int16_t(c.args.u32()), @"\e");
    c.ret(0);
}
namespace {
bool hasButtonViews(CDialog *d) {
    // One outside the window does not count: VISE X's splash box has its OK button 170 points below, and its filter draws the credits and ends it.
    const NSRect window = NSMakeRect(0, 0, d->window->content.bounds.size.width, d->window->content.bounds.size.height);
    for (DItem &item : d->items)
        if (([item.view isKindOfClass:NSButton.class] || ([item.view isKindOfClass:NSTextField.class] && ((NSTextField *)item.view).editable)) &&
            NSIntersectsRect(item.rect, window))
            return true;
    return false;
}
// ModalDialog with a filter, for a dialog with no buttons or edit fields of its own, whose program draws it and finds
// what was clicked in the filter (Spiderweb's games: their DITLs hold codes such as "1_0" that their dialog engine
// reads, and the dialog is drawn from the filter's update event). As the Dialog Manager ran it: an update event for
// the dialog first, then each event to the filter, Boolean (*)(DialogRef, EventRecord *, DialogItemIndex *), until it
// answers true (another window's update events stay for the program's own loop); one it lets through ends the dialog when it is a click in an enabled item, or Return or Enter (item 1).
int16_t runFilteredDialog(Call &c, CDialog *d, GuestAddr filter) {
    GuestAddr record = c.heap.calloc(1, 16), hit = c.heap.calloc(1, 4), dialog = d->window->handle;
    auto writeUpdate = [&](uint32_t window) {
        NSPoint where = globalMouse();
        c.mem.write<int16_t>(record, 6);
        c.mem.write<uint32_t>(record + 2, window);
        c.mem.write<uint32_t>(record + 6, uint32_t(NSProcessInfo.processInfo.systemUptime * 60));
        c.mem.write<int16_t>(record + 10, int16_t(where.y));
        c.mem.write<int16_t>(record + 12, int16_t(where.x));
        c.mem.write<uint16_t>(record + 14, 0);
    };
    writeUpdate(dialog);
    int16_t result = 0;
    for (bool first = true; !result; first = false) {
        // Only the dialog's own update events: a filter that leaves another window's alone (Spiderweb's) would get it
        // again and again, its update region never emptied, and nothing else.
        if (!first) {
            if (!regionEmpty(c.mem, c.mem.read<uint32_t>(dialog + kUpdateRgn))) writeUpdate(dialog);
            else fillEvent(c, record, 1.0 / 60);
        }
        c.mem.write<int16_t>(hit, 0);
        bool answered = uint8_t(c.cpu.call(filter, {dialog, record, hit}));
        if (answered) {
            result = c.mem.read<int16_t>(hit);
            if (!result) result = -1;  // true with no item: ends with 0 below
            break;
        }
        if (dialogOrder.empty() || dialogOrder.back() != d) break;  // the filter closed it
        int16_t what = c.mem.read<int16_t>(record);
        if (what == 3 || what == 5) {
            uint8_t key = uint8_t(c.mem.read<uint32_t>(record + 2));
            if (key == '\r' || key == 3) result = 1;
        } else if (what == 1) {
            NSRect g = globalBounds(d->window);
            NSPoint local = NSMakePoint(c.mem.read<int16_t>(record + 12) - g.origin.x, c.mem.read<int16_t>(record + 10) - g.origin.y);
            for (size_t i = 0; i < d->items.size(); i++)
                if (!(d->items[i].type & kItemDisabled) && NSPointInRect(local, d->items[i].rect)) result = int16_t(i + 1);
        }
    }
    c.heap.free(record);
    c.heap.free(hit);
    return result < 0 ? 0 : result;
}
}  // namespace
bool b32::appkit::isViewDialog(GuestAddr window) { return dialogOf(window) != nullptr; }
int b32::appkit::takeViewDialogHit(GuestAddr window) {
    CDialog *d = dialogOf(window);
    return d ? std::exchange(d->hit, int16_t(0)) : 0;
}
// void ModalDialog(ModalFilterUPP, DialogItemIndex *itemHit): runs the frontmost dialog.
B32_THUNK(_ModalDialog) {
    GuestAddr filter = c.args.ptr(), hit = c.args.ptr();
    CDialog *front = dialogOrder.empty() ? nullptr : dialogOrder.back();
    if (filter && front && !hasButtonViews(front)) {
        int16_t item = runFilteredDialog(c, front, filter);
        if (hit) c.mem.write<int16_t>(hit, item);
        return;
    }
    static bool warned = false;
    if (filter && !warned) {
        warned = true;
        log("Dialog Manager: ModalDialog's filter isn't called");
    }
    int16_t item = dialogOrder.empty() ? 0 : runDialog(dialogOrder.back());
    if (hit) c.mem.write<int16_t>(hit, item);
}
// void GetDialogItem(DialogRef, short item, short *type, Handle *handle, Rect *box)
// DialogItemIndex CountDITL(DialogRef)
B32_THUNK(_CountDITL) {
    CDialog *d = dialogOf(c.args.ptr());
    c.ret(d ? uint32_t(d->items.size()) : 0);
}
// void ShortenDITL(DialogRef, DialogItemIndex count): the dialog's last count items taken off it (Blades of Avernum).
B32_THUNK(_ShortenDITL) {
    CDialog *d = dialogOf(c.args.ptr());
    int count = int16_t(c.args.u32());
    if (!d || count <= 0) return;
    while (count-- > 0 && !d->items.empty()) {
        DItem &item = d->items.back();
        if (CControl *control = controlOf(item.handle)) [control->label removeFromSuperview];
        [item.view removeFromSuperview];
        dialogItemHandles.erase(item.handle);
        d->items.pop_back();
    }
}
// HideDialogItem(DialogRef, item), ShowDialogItem, SetDialogItem(DialogRef, item, type, Handle, const Rect *), on the
// dialog's views; HiliteControl(ControlRef, part) for a control that is a view (classicui.mm's thunk asks). A hidden
// item's rect is moved 16384 to the right, as the Dialog Manager did, so GetDialogItem shows it hidden.
namespace {
void setItemHidden(DItem *item, bool hidden) {
    item->view.hidden = hidden;
    if (CControl *control = controlOf(item->handle)) control->label.hidden = hidden;
}
}  // namespace
B32_THUNK(_HideDialogItem) {
    CDialog *d = dialogOf(c.args.ptr());
    int number = int16_t(c.args.u32());
    DItem *item = itemOf(d, number);
    static const bool trace = getenv("B32_TRACE_DIALOGS") != nullptr;
    if (trace) log("HideDialogItem(%d)%s", number, item && item->rect.origin.x >= 8192 ? " (hidden)" : "");
    if (!item || item->rect.origin.x >= 8192) return;
    item->rect.origin.x += 16384;
    setItemHidden(item, true);
}
B32_THUNK(_ShowDialogItem) {
    CDialog *d = dialogOf(c.args.ptr());
    int number = int16_t(c.args.u32());
    DItem *item = itemOf(d, number);
    static const bool trace = getenv("B32_TRACE_DIALOGS") != nullptr;
    if (trace) log("ShowDialogItem(%d)%s", number, item && item->rect.origin.x >= 8192 ? " (hidden)" : "");
    if (!item || item->rect.origin.x < 8192) return;
    item->rect.origin.x -= 16384;
    setItemHidden(item, false);
}
// The item's type and rect taken; its view moved with the rect (hidden while the rect is 8192 or more to the right,
// how some programs hide an item). A new handle is only logged (B32_TRACE_DIALOGS): a user item's drawing procedure
// isn't called, and the item keeps its own handle for the calls that take it.
B32_THUNK(_SetDialogItem) {
    CDialog *d = dialogOf(c.args.ptr());
    int number = int16_t(c.args.u32());
    DItem *item = itemOf(d, number);
    int type = int16_t(c.args.u32());
    GuestAddr handle = c.args.ptr(), rect = c.args.ptr();
    static const bool trace = getenv("B32_TRACE_DIALOGS") != nullptr;
    if (trace) log("SetDialogItem(%d): type %d, handle 0x%08x (was 0x%08x)", number, type, handle, item ? item->handle : 0);
    if (!item) return;
    item->type = uint8_t(type);
    if (!rect) return;
    NSRect r = readRect(c, rect);
    if (NSEqualRects(r, item->rect)) return;
    bool hidden = r.origin.x >= 8192;
    NSPoint shift = NSMakePoint(r.origin.x - item->rect.origin.x, r.origin.y - item->rect.origin.y);
    item->rect = r;
    if (hidden) {
        setItemHidden(item, true);
        return;
    }
    if (item->view && std::abs(shift.x) < 8192) item->view.frameOrigin = NSMakePoint(item->view.frame.origin.x + shift.x, item->view.frame.origin.y + shift.y);
    setItemHidden(item, false);
}
bool b32::appkit::carbonSetControlHidden(GuestAddr handle, bool hidden) {
    CControl *control = controlOf(handle);
    if (!control) return false;
    if (getenv("B32_TRACE_WINDOWS")) log("control 0x%08x (%s) %s", handle, class_getName([control->view class]), hidden ? "hidden" : "shown");
    runOnMainThread(^{ changeAndDraw(control, ^{ ((NSView *)control->view).hidden = hidden, control->label.hidden = hidden; }); });
    return true;
}
bool b32::appkit::carbonHiliteControl(GuestAddr handle, int part) {
    CControl *control = controlOf(handle);
    if (!control) return false;
    if ([control->view respondsToSelector:@selector(setEnabled:)]) [(NSControl *)control->view setEnabled:part != 255];
    return true;
}
B32_THUNK(_GetDialogItem) {
    CDialog *d = dialogOf(c.args.ptr());
    DItem *item = itemOf(d, int16_t(c.args.u32()));
    GuestAddr type = c.args.ptr(), handle = c.args.ptr(), box = c.args.ptr();
    if (type) c.mem.write<int16_t>(type, item ? item->type : 0);
    if (handle) c.mem.write<uint32_t>(handle, item ? item->handle : 0);
    if (box) writeRect(c, box, item ? item->rect : NSZeroRect);
}
// void GetDialogItemText(Handle item, Str255 text)
// OSStatus SetDialogTracksCursor(DialogRef, Boolean): the host's text fields show their own cursor.
B32_THUNK(_SetDialogTracksCursor) {
    c.args.ptr();
    c.args.u32();
    c.ret(0);
}
// void SelectDialogItemText(DialogRef, DialogItemIndex, short start, short end): the edit item's field takes the
// focus with that range of its text selected (CrossCards' New Game dialog).
B32_THUNK(_SelectDialogItemText) {
    CDialog *d = dialogOf(c.args.ptr());
    int item = c.args.i32() & 0xffff;
    int start = int16_t(c.args.u32()), end = int16_t(c.args.u32());
    DItem *it = itemOf(d, item);
    if (!it || ![it->view isKindOfClass:NSTextField.class]) return;
    NSTextField *field = (NSTextField *)it->view;
    runOnMainThread(^{
        [field.window makeFirstResponder:field];
        if (NSText *editor = field.currentEditor) {
            NSUInteger length = editor.string.length;
            NSUInteger from = std::min<NSUInteger>(NSUInteger(std::max(start, 0)), length);
            NSUInteger to = std::min<NSUInteger>(NSUInteger(std::max(end, 0)), length);
            editor.selectedRange = NSMakeRange(from, to > from ? to - from : 0);
        }
    });
}
// DialogItemIndex GetDialogKeyboardFocusItem(DialogRef): the edit item whose field is being edited, else -1 (StarCraft
// (Carbon)'s Startup Options filter asks on every event).
B32_THUNK(_GetDialogKeyboardFocusItem) {
    CDialog *d = dialogOf(c.args.ptr());
    if (d)
        for (size_t i = 0; i < d->items.size(); i++)
            if (editorOf(d->items[i].view)) return c.ret(uint32_t(i + 1));
    c.ret(uint32_t(-1));
}
// OSErr GetDialogItemAsControl(DialogRef, DialogItemIndex, ControlRef *): a dialog's items here are the host's views,
// not Control Manager controls: errItemNotControl (-30596, MacErrors.h), the control 0 (Iconographer).
B32_THUNK(_GetDialogItemAsControl) {
    c.args.ptr();
    c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(-30596));
}
// CGrafPtr GetDialogPort(DialogRef): a dialog is its window, whose port is the window.
B32_THUNK(_GetDialogPort) { c.ret(c.args.ptr()); }
B32_THUNK(_GetDialogItemText) {
    DItem *item = itemForHandle(c.args.ptr());
    GuestAddr out = c.args.ptr();
    NSString *text = [item->view respondsToSelector:@selector(stringValue)] ? [(id)item->view stringValue] : @"";
    if (NSText *editor = item ? editorOf(item->view) : nil) text = editor.string;
    NSData *bytes = [text dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    uint8_t length = uint8_t(std::min<NSUInteger>(bytes.length, 255));
    c.mem.write<uint8_t>(out, length);
    c.mem.copyIn(out + 1, bytes.bytes, length);
}
// void SetDialogItemText(Handle item, ConstStr255Param text)
B32_THUNK(_SetDialogItemText) {
    DItem *item = itemForHandle(c.args.ptr());
    NSString *text = guestPascal(c, c.args.ptr());
    if (!item) return;
    if (NSText *editor = editorOf(item->view)) editor.string = text;
    if ([item->view isKindOfClass:NSButton.class]) ((NSButton *)item->view).title = text;
    else if ([item->view isKindOfClass:NSTextField.class]) ((NSTextField *)item->view).stringValue = text;
}
// TEHandle GetDialogTextEditHandle(DialogRef): the dialog's one TextEdit record, which the focused edit field uses: a
// handle to a TERec (TextEdit.h, 68k alignment: selStart 32, selEnd 34, active 36, teLength 60, hText 62, nLines 94)
// filled from the focused field each time it is asked for, its text in hText. StarCraft (Carbon) reads teLength
// through it.
B32_THUNK(_GetDialogTextEditHandle) {
    CDialog *d = dialogOf(c.args.ptr());
    if (!d) return c.ret(0);
    if (!d->textEdit) {
        d->textEdit = c.heap.calloc(1, 4);
        c.mem.write<uint32_t>(d->textEdit, c.heap.calloc(1, 128));
    }
    GuestAddr record = c.mem.read<uint32_t>(d->textEdit);
    NSText *editor = nil;
    for (DItem &item : d->items)
        if ((editor = editorOf(item.view))) break;
    NSData *bytes = [(editor ? editor.string : @"") dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    uint32_t length = uint32_t(std::min<NSUInteger>(bytes.length, 32767));
    GuestAddr text = c.mem.read<uint32_t>(record + 62);
    if (!text) {
        text = c.heap.calloc(1, 4);
        c.mem.write<uint32_t>(record + 62, text);
    }
    GuestAddr old = c.mem.read<uint32_t>(text), fresh = c.heap.alloc(std::max<uint32_t>(length, 1));
    c.mem.copyIn(fresh, bytes.bytes, length);
    c.mem.write<uint32_t>(text, fresh);
    if (old) c.heap.free(old);
    NSRange selection = editor ? editor.selectedRange : NSMakeRange(0, 0);
    c.mem.write<int16_t>(record + 32, int16_t(std::min<NSUInteger>(selection.location, 32767)));
    c.mem.write<int16_t>(record + 34, int16_t(std::min<NSUInteger>(NSMaxRange(selection), 32767)));
    c.mem.write<int16_t>(record + 36, editor ? 1 : 0);
    c.mem.write<int16_t>(record + 60, int16_t(length));
    c.mem.write<int16_t>(record + 94, 1);
    c.ret(d->textEdit);
}
// void TESetSelect(long start, long end, TEHandle): the selection in the focused field.
B32_THUNK(_TESetSelect) {
    int32_t start = c.args.i32(), end = c.args.i32();
    GuestAddr te = c.args.ptr();
    for (auto &[handle, d] : dialogs) {
        if (d->textEdit != te) continue;
        NSText *editor = [d->window->window.firstResponder isKindOfClass:NSText.class] ? (NSText *)d->window->window.firstResponder : nil;
        if (!editor) return;
        NSUInteger length = editor.string.length;
        NSUInteger from = std::min<NSUInteger>(NSUInteger(std::max(start, 0)), length);
        NSUInteger to = std::min<NSUInteger>(NSUInteger(std::max(end, start)), length);
        editor.selectedRange = NSMakeRange(from, std::max(from, to) - from);
        return;
    }
}
B32_THUNK(_Alert) { runAlert(c, kNoIcon); }
B32_THUNK(_StopAlert) { runAlert(c, kStopIcon); }
B32_THUNK(_NoteAlert) { runAlert(c, kNoteIcon); }
B32_THUNK(_CautionAlert) { runAlert(c, kCautionIcon); }

namespace b32::appkit {
void markOpenGLView(NSView *view, bool drawing) {
    if (!view) return;
    runOnMainThread(^{
        if (drawing) [openGLViews() addObject:view];
        else [openGLViews() removeObject:view];
    });
}
}  // namespace b32::appkit

// --- HIToolbar -------------------------------------------------------------------------------------------------------
// Carbon toolbars (HIToolbar.h) shown as an NSToolbar on the window. A toolbar and its items are HIObjects with event
// targets of their own. Items come from the toolbar's delegate (the toolbar itself unless HIToolbarSetDelegate names
// another object), asked with kEventToolbarCreateItemWithIdentifier; the standard space, flexible space and separator
// are made here when the delegate makes none. A toolbar given no items before it is first needed asks its delegate for
// the default identifiers (kEventToolbarGetDefaultIdentifiers). A click sends kEventToolbarItemPerformAction to the
// item, then, when no handler takes it, the item's command to the window. Each NSToolbar item is named after its
// Carbon item's handle, since a Carbon toolbar may hold the same identifier more than once. (Built without ARC: the
// strings and arrays kept here are owned references.)
// An item's own view (kEventToolbarItemCreateCustomView) is asked for once and shown in the first window's toolbar.
// Not done: item menus, IconRef images, saved configurations
// (kHIToolbarAutoSavesConfig) and the customization sheet.
namespace {
constexpr uint32_t kClassToolbar = fourCC("tbar"), kClassToolbarItem = fourCC("tbit");
constexpr uint32_t kToolbarGetDefaultIdentifiers = 1, kToolbarCreateItemWithIdentifier = 3, kToolbarItemCreateCustomView = 6,
                   kToolbarItemPerformAction = 8;
constexpr uint32_t kParamToolbar = fourCC("tbar"), kParamToolbarItem = fourCC("tbit"), kParamToolbarItemIdentifier = fourCC("tbii"),
                   kParamToolbarItemConfigData = fourCC("tbid"), kParamMutableArray = fourCC("marr"), kParamAttributes = fourCC("attr");
constexpr uint32_t kToolbarItemIsSeparator = 1u << 3, kToolbarItemDisabled = 1u << 6;
NSString *const kSeparatorIdentifier = @"com.apple.hitoolbox.toolbar.separator", *const kSpaceIdentifier = @"com.apple.hitoolbox.toolbar.space",
                *const kFlexibleSpaceIdentifier = @"com.apple.hitoolbox.toolbar.flexiblespace";
struct CToolbarItem {
    GuestAddr handle, target;
    NSString *identifier;
    uint32_t attributes = 0, command = 0;
    NSString *label = @"", *help = nil;
    CGImageRef image = nullptr;  // retained
    GuestAddr iconRef = 0, menu = 0, toolbar = 0;
    std::string hiClass = "com.apple.hitoolbaritem";
    bool askedForView = false;
    NSView *customView = nil;  // kEventToolbarItemCreateCustomView's control, shown in place of a button
    NSMutableArray<NSToolbarItem *> *shown = [[NSMutableArray alloc] init];  // its NSToolbar items, one a window
};
struct CToolbar {
    GuestAddr handle, target, delegate = 0;
    NSString *identifier;
    uint32_t attributes = 0, displayMode = 0, displaySize = 0;
    std::vector<CToolbarItem *> items;
    bool itemsKnown = false;  // given items or asked for its default ones
    std::vector<CWindow *> windows;
};
std::unordered_map<GuestAddr, CToolbar *> toolbars;
std::unordered_map<GuestAddr, CToolbarItem *> toolbarItems;
std::unordered_map<CWindow *, CToolbar *> windowToolbars;
CToolbar *toolbarOf(GuestAddr handle) {
    auto it = toolbars.find(handle);
    return it == toolbars.end() ? nullptr : it->second;
}
CToolbarItem *toolbarItemOf(GuestAddr handle) {
    auto it = toolbarItems.find(handle);
    return it == toolbarItems.end() ? nullptr : it->second;
}
bool isToolbarObject(GuestAddr handle) { return toolbars.count(handle) || toolbarItems.count(handle); }
// A CFString argument as an owned copy.
NSString *hostString(Call &c, GuestAddr string) {
    id text = string ? c.rt.bridge().toHost(string) : nil;
    return [text isKindOfClass:[NSString class]] ? [(NSString *)text copy] : nil;
}
uint32_t eventParam32(GuestAddr event, uint32_t name) {
    auto found = events.find(event);
    if (found == events.end()) return 0;
    auto param = found->second->params.find(name);
    if (param == found->second->params.end() || param->second.size() < 4) return 0;
    uint32_t value;
    std::memcpy(&value, param->second.data(), 4);
    return GuestMemory::inGuestOrder(value);
}
CToolbarItem *newToolbarItem(Call &c, NSString *identifier, uint32_t attributes) {
    auto *item = new CToolbarItem;
    item->handle = newHandle(c);
    item->target = makeTarget(c, 0);
    item->identifier = [(identifier ?: @"") copy];
    item->attributes = attributes;
    if ([item->identifier isEqualToString:kSeparatorIdentifier]) item->attributes |= kToolbarItemIsSeparator;
    toolbarItems[item->handle] = item;
    return item;
}
GuestAddr delegateTarget(CToolbar *toolbar) {
    if (toolbar->delegate) {
        if (CControl *control = controlOf(toolbar->delegate)) return control->target;
        if (CToolbar *other = toolbarOf(toolbar->delegate)) return other->target;
        if (CToolbarItem *item = toolbarItemOf(toolbar->delegate)) return item->target;
    }
    return toolbar->target;
}
}  // namespace
// An item's view that the program draws and that no window's content holds: an icon control with a kEventControlDraw handler (the NCH programs' buttons
// with a menu). AppKit draws it, with its context for kEventParamCGContextRef, and a press in it goes through kEventControlHitTest,
// kEventControlClick and, released inside, kEventControlHit.
@interface B32ToolbarPane : NSView
@property(nonatomic) GuestAddr control;
@property(nonatomic) int16_t pressed;
@end
@implementation B32ToolbarPane
- (BOOL)isFlipped { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
// GetControlOwner's window for it is the one with the toolbar.
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    CControl *control = controlOf(self.control);
    if (!control || !self.window) return;
    for (auto &[handle, w] : windows)
        if (w->window == self.window) control->window = w;
}
- (int32_t)send:(uint32_t)kind at:(NSPoint)where part:(int16_t *)part event:(NSEvent *)event {
    CControl *control = controlOf(self.control);
    if (!control || !control->target) return kEventNotHandled;
    Runtime &rt = runtime();
    GuestAddr sent = makeEvent(rt, kClassControl, kind);
    setParam<uint32_t>(sent, kDirectObject, control->handle);
    if (event) {
        setPoint(sent, kMouseLocationParam, where.x, where.y);
        setParam<uint32_t>(sent, kModifiersParam, carbonModifiers(event.modifierFlags));
        setParam<uint16_t>(sent, kMouseButtonParam, uint16_t(event.buttonNumber + 1));
        setParam<uint32_t>(sent, kClickCountParam, uint32_t(event.clickCount));
    }
    if (part) setParam<int16_t>(sent, fourCC("cprt"), *part);
    const int32_t result = dispatchTo(sent, control->target);
    if (part)
        if (auto &bytes = events[sent]->params[fourCC("cprt")]; bytes.size() >= 2) {
            int16_t value;
            std::memcpy(&value, bytes.data(), 2);
            *part = int16_t(GuestMemory::inGuestOrder(value));
        }
    releaseEvent(rt, sent);
    return result;
}
- (void)drawRect:(NSRect)dirty {
    CControl *control = controlOf(self.control);
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    if (!control || !control->target || !context) return;
    Runtime &rt = runtime();
    GuestAddr event = makeEvent(rt, kClassControl, 4);
    setParam<uint32_t>(event, kDirectObject, control->handle);
    setParam<uint32_t>(event, fourCC("cntx"), rt.bridge().toGuest((id)context));
    CGContextSaveGState(context);
    dispatchTo(event, control->target);
    CGContextRestoreGState(context);
    releaseEvent(rt, event);
}
// The part under a point: the program's answer, or the icon control's one part, kControlIconPart (7).
- (int16_t)partAt:(NSPoint)at event:(NSEvent *)event {
    int16_t part = 0;
    return [self send:3 at:at part:&part event:event] == kEventNotHandled || !part ? 7 : part;
}
- (void)mouseDown:(NSEvent *)event {
    const NSPoint at = [self convertPoint:event.locationInWindow fromView:nil];
    int16_t part = [self partAt:at event:event];
    self.pressed = 0;
    if ([self send:13 at:at part:&part event:event] == kEventNotHandled) self.pressed = [self partAt:at event:event];
    self.needsDisplay = YES;
}
- (void)mouseUp:(NSEvent *)event {
    const NSPoint at = [self convertPoint:event.locationInWindow fromView:nil];
    const bool pressed = self.pressed != 0;
    int16_t part = pressed ? [self partAt:at event:event] : 0;  // the program marks its button up when the pointer is off it
    self.pressed = 0;
    if (part && NSPointInRect(at, self.bounds)) [self send:1 at:at part:&part event:event];
    self.needsDisplay = YES;
}
@end
namespace {
// An item is asked once for a view of its own (kEventToolbarItemCreateCustomView, its control in
// kEventParamControlRef), on the program's thread before AppKit asks the delegate on the main thread: REALbasic's
// search field item, Zoltan!'s question box.
void askForCustomView(Call &c, CToolbarItem *item) {
    if (item->askedForView) return;
    item->askedForView = true;
    GuestAddr event = makeEvent(c.rt, kClassToolbarItem, kToolbarItemCreateCustomView);
    setParam<uint32_t>(event, kParamToolbarItem, item->handle);
    if (dispatchTo(event, item->target) == kNoErr)
        if (CControl *control = controlOf(eventParam32(event, fourCC("ctrl"))); control && control->view) {
            NSView *view = (NSView *)control->view;
            if ([view isMemberOfClass:[B32CarbonPane class]] && hasOwnDrawHandler(control)) {
                runOnMainThread(^{
                    B32ToolbarPane *pane = [[B32ToolbarPane alloc] initWithFrame:view.frame];
                    pane.control = control->handle;
                    controlByView.erase((void *)control->view);
                    controlByView[(void *)pane] = control;
                    [(NSView *)control->view release];
                    control->view = pane;
                });
            }
            item->customView = [control->view retain];
        }
    releaseEvent(c.rt, event);
}
// An item for an identifier, from the delegate or, for the standard spaces and separator, made here.
CToolbarItem *createToolbarItem(Call &c, CToolbar *toolbar, NSString *identifier, GuestAddr configData) {
    GuestAddr event = makeEvent(c.rt, kClassToolbar, kToolbarCreateItemWithIdentifier);
    setParam<uint32_t>(event, kParamToolbar, toolbar->handle);
    setParam<uint32_t>(event, kParamToolbarItemIdentifier, c.rt.bridge().toGuest(identifier));
    if (configData) setParam<uint32_t>(event, kParamToolbarItemConfigData, configData);
    int32_t result = dispatchTo(event, delegateTarget(toolbar));
    CToolbarItem *item = result == kNoErr ? toolbarItemOf(eventParam32(event, kParamToolbarItem)) : nullptr;
    releaseEvent(c.rt, event);
    if (!item && ([identifier isEqualToString:kSeparatorIdentifier] || [identifier isEqualToString:kSpaceIdentifier] ||
                  [identifier isEqualToString:kFlexibleSpaceIdentifier]))
        item = newToolbarItem(c, identifier, 0);
    if (!item) log("HIToolbar: no item made for %s", identifier.UTF8String);
    return item;
}
void loadDefaultItems(Call &c, CToolbar *toolbar) {
    if (toolbar->itemsKnown) return;
    toolbar->itemsKnown = true;
    NSMutableArray *identifiers = [[NSMutableArray alloc] init];
    GuestAddr event = makeEvent(c.rt, kClassToolbar, kToolbarGetDefaultIdentifiers);
    setParam<uint32_t>(event, kParamToolbar, toolbar->handle);
    setParam<uint32_t>(event, kParamMutableArray, c.rt.bridge().toGuest(identifiers));
    dispatchTo(event, delegateTarget(toolbar));
    releaseEvent(c.rt, event);
    NSArray *list = [identifiers copy];
    [identifiers release];
    for (id identifier in list)
        if ([identifier isKindOfClass:[NSString class]])
            if (CToolbarItem *item = createToolbarItem(c, toolbar, identifier, 0)) {
                item->toolbar = toolbar->handle;
                toolbar->items.push_back(item);
            }
    // A list with nothing in it is not the last word: the NCH programs set the toolbar first, name its items afterwards, and hide and show it to have them asked for
    // (Pitch Perfect and Meo had an empty toolbar).
    if (toolbar->items.empty()) toolbar->itemsKnown = false;
    [list release];
}
NSString *shownIdentifier(CToolbarItem *item) {
    if ([item->identifier isEqualToString:kFlexibleSpaceIdentifier]) return NSToolbarFlexibleSpaceItemIdentifier;
    if ([item->identifier isEqualToString:kSpaceIdentifier] || [item->identifier isEqualToString:kSeparatorIdentifier]) return NSToolbarSpaceItemIdentifier;
    return [NSString stringWithFormat:@"b32.toolbaritem.%u", item->handle];
}
// An owned NSImage of the item's picture, or nil.
NSImage *newItemImage(CGImageRef cg) {
    return cg ? [[NSImage alloc] initWithCGImage:cg size:NSMakeSize(CGImageGetWidth(cg), CGImageGetHeight(cg))] : nil;
}
// An item's look on every window showing it (main thread).
void refreshToolbarItem(Call &c, CToolbarItem *item) {
    NSString *label = item->label ?: @"", *help = item->help;
    NSImage *image = newItemImage(item->image) ?: [b32::appkit::iconImageSized(item->iconRef, 32) retain];
    BOOL enabled = !(item->attributes & kToolbarItemDisabled);
    NSArray *shown = [item->shown copy];
    runOnMainThread(^{
        for (NSToolbarItem *view in shown) {
            view.label = label;
            view.paletteLabel = label;
            view.toolTip = help;
            if (image) view.image = image;
            view.enabled = enabled;
        }
    });
    [image release];
    [shown release];
}
}  // namespace

@interface B32ToolbarDelegate : NSObject <NSToolbarDelegate>
@property(nonatomic) GuestAddr toolbar, window;
@end
@implementation B32ToolbarDelegate
- (NSArray<NSToolbarItemIdentifier> *)identifiers {
    NSMutableArray *list = [NSMutableArray array];
    if (CToolbar *toolbar = toolbarOf(self.toolbar))
        for (CToolbarItem *item : toolbar->items) [list addObject:shownIdentifier(item)];
    return list;
}
- (NSArray<NSToolbarItemIdentifier> *)toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar { return [self identifiers]; }
- (NSArray<NSToolbarItemIdentifier> *)toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar {
    return [[self identifiers] arrayByAddingObjectsFromArray:@[ NSToolbarSpaceItemIdentifier, NSToolbarFlexibleSpaceItemIdentifier ]];
}
- (NSToolbarItem *)toolbar:(NSToolbar *)toolbar itemForItemIdentifier:(NSToolbarItemIdentifier)name willBeInsertedIntoToolbar:(BOOL)flag {
    if (![name hasPrefix:@"b32.toolbaritem."]) return nil;
    CToolbarItem *item = toolbarItemOf(GuestAddr([name substringFromIndex:16].longLongValue));
    if (!item) return nil;
    NSToolbarItem *view = [[[NSToolbarItem alloc] initWithItemIdentifier:name] autorelease];
    view.label = item->label ?: @"";
    view.paletteLabel = view.label;
    view.toolTip = item->help;
    view.tag = NSInteger(item->handle);
    view.target = self;
    view.action = @selector(clicked:);
    view.autovalidates = NO;
    view.enabled = !(item->attributes & kToolbarItemDisabled);
    if (NSImage *image = newItemImage(item->image) ?: [b32::appkit::iconImageSized(item->iconRef, 32) retain]) {
        view.image = image;
        [image release];
    }
    if (item->customView && (!item->customView.superview || !flag)) {  // a view shows in one place: the first window's
        if (flag) view.view = item->customView;
        else view.view = [[[B32CarbonPane alloc] initWithFrame:item->customView.frame] autorelease];
    }
    if (flag) [item->shown addObject:view];
    return view;
}
- (void)toolbarDidRemoveItem:(NSNotification *)note {
    NSToolbarItem *view = note.userInfo[@"item"];
    if (CToolbarItem *item = toolbarItemOf(GuestAddr(view.tag))) [item->shown removeObject:view];
}
- (void)clicked:(NSToolbarItem *)view {
    CToolbarItem *item = toolbarItemOf(GuestAddr(view.tag));
    if (!item) return;
    Runtime &rt = runtime();
    GuestAddr event = makeEvent(rt, kClassToolbarItem, kToolbarItemPerformAction);
    setParam<uint32_t>(event, kParamToolbarItem, item->handle);
    int32_t result = dispatchTo(event, item->target);
    releaseEvent(rt, event);
    if (result != kEventNotHandled || !item->command) return;
    CWindow *window = windowOf(self.window);
    sendCommand(rt, item->command, window ? window->target : applicationTarget);
}
@end

namespace {
std::unordered_map<CWindow *, B32ToolbarDelegate *> toolbarDelegates;
// The window's NSToolbar made again from its Carbon toolbar, shown or hidden as it was.
void showToolbarOn(Call &c, CWindow *window, CToolbar *toolbar) {
    if (toolbar) loadDefaultItems(c, toolbar);
    if (toolbar)
        for (CToolbarItem *item : toolbar->items) askForCustomView(c, item);
    B32ToolbarDelegate *delegate = nil;
    if (toolbar) {
        delegate = [B32ToolbarDelegate new];
        delegate.toolbar = toolbar->handle;
        delegate.window = window->handle;
        toolbarDelegates[window] = delegate;
    } else {
        toolbarDelegates.erase(window);
    }
    NSWindow *ns = window->window;
    uint32_t mode = toolbar ? toolbar->displayMode : 0, size = toolbar ? toolbar->displaySize : 0;
    NSString *name = toolbar ? [NSString stringWithFormat:@"b32.toolbar.%u.%u", toolbar->handle, window->handle] : nil;
    runOnMainThread(^{
        BOOL visible = ns.toolbar.visible;
        if (!delegate) {
            ns.toolbar = nil;
            return;
        }
        NSToolbar *bar = [[NSToolbar alloc] initWithIdentifier:name];
        bar.delegate = delegate;
        bar.allowsUserCustomization = NO;
        bar.displayMode = mode == 1 ? NSToolbarDisplayModeIconAndLabel : mode == 2 ? NSToolbarDisplayModeIconOnly
                        : mode == 3 ? NSToolbarDisplayModeLabelOnly : NSToolbarDisplayModeDefault;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        bar.sizeMode = size == 1 ? NSToolbarSizeModeRegular : size == 2 ? NSToolbarSizeModeSmall : NSToolbarSizeModeDefault;
#pragma clang diagnostic pop
        bar.visible = visible;
        ns.toolbar = bar;
        [bar release];
    });
}
void toolbarChanged(Call &c, CToolbar *toolbar) {
    for (CWindow *window : toolbar->windows) showToolbarOn(c, window, toolbar);
}
}  // namespace

// OSStatus HIToolbarCreate(CFStringRef identifier, OptionBits attributes, HIToolbarRef *)
B32_THUNK(_HIToolbarCreate) {
    NSString *identifier = hostString(c, c.args.ptr());
    uint32_t attributes = c.args.u32();
    GuestAddr out = c.args.ptr();
    auto *toolbar = new CToolbar;
    toolbar->handle = newHandle(c);
    toolbar->target = makeTarget(c, 0);
    toolbar->identifier = identifier ?: @"";
    toolbar->attributes = attributes;
    toolbars[toolbar->handle] = toolbar;
    if (out) c.mem.write<uint32_t>(out, toolbar->handle);
    c.ret(0);
}
B32_THUNK(_HIToolbarGetAttributes) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!toolbar) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, toolbar->attributes);
    c.ret(0);
}
// OSStatus HIToolbarChangeAttributes(HIToolbarRef, OptionBits set, OptionBits clear)
B32_THUNK(_HIToolbarChangeAttributes) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    uint32_t set = c.args.u32(), clear = c.args.u32();
    if (!toolbar) return c.ret(uint32_t(-50));
    toolbar->attributes = (toolbar->attributes | set) & ~clear;
    c.ret(0);
}
B32_THUNK(_HIToolbarGetDisplayMode) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!toolbar) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, toolbar->displayMode);
    c.ret(0);
}
B32_THUNK(_HIToolbarSetDisplayMode) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    uint32_t mode = c.args.u32();
    if (!toolbar) return c.ret(uint32_t(-50));
    toolbar->displayMode = mode;
    toolbarChanged(c, toolbar);
    c.ret(0);
}
B32_THUNK(_HIToolbarGetDisplaySize) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!toolbar) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, toolbar->displaySize);
    c.ret(0);
}
B32_THUNK(_HIToolbarSetDisplaySize) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    uint32_t size = c.args.u32();
    if (!toolbar) return c.ret(uint32_t(-50));
    toolbar->displaySize = size;
    toolbarChanged(c, toolbar);
    c.ret(0);
}
// OSStatus HIToolbarCopyIdentifier(HIToolbarRef, CFStringRef *)
B32_THUNK(_HIToolbarCopyIdentifier) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!toolbar) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([toolbar->identifier copy]));
    c.ret(0);
}
// OSStatus HIToolbarSetItemsWithIdentifiers(HIToolbarRef, CFArrayRef): each element an identifier or a dictionary
// with "identifier" and perhaps "data" (kHIToolbarIdentifierKey, kHIToolbarDataKey).
B32_THUNK(_HIToolbarSetItemsWithIdentifiers) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    id list = c.rt.bridge().toHost(c.args.ptr());
    if (!toolbar || ![list isKindOfClass:[NSArray class]]) return c.ret(uint32_t(-50));
    toolbar->items.clear();
    toolbar->itemsKnown = true;
    for (id entry in (NSArray *)list) {
        NSString *identifier = [entry isKindOfClass:[NSString class]] ? entry
                             : [entry isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)entry)[@"identifier"] : nil;
        if (![identifier isKindOfClass:[NSString class]]) continue;
        id data = [entry isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)entry)[@"data"] : nil;
        if (CToolbarItem *item = createToolbarItem(c, toolbar, identifier, data ? c.rt.bridge().toGuest(data) : 0)) {
            item->toolbar = toolbar->handle;
            toolbar->items.push_back(item);
        }
    }
    toolbarChanged(c, toolbar);
    c.ret(0);
}
// OSStatus HIToolbarCopyItems(HIToolbarRef, CFArrayRef *): the items, in a new array of HIToolbarItemRefs, kept as
// plain values (the items are not CF objects here).
B32_THUNK(_HIToolbarCopyItems) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!toolbar) return c.ret(uint32_t(-50));
    loadDefaultItems(c, toolbar);
    std::vector<const void *> pointers;
    for (CToolbarItem *item : toolbar->items) pointers.push_back((const void *)uintptr_t(item->handle));
    CFArrayRef array = CFArrayCreate(nullptr, pointers.data(), CFIndex(pointers.size()), nullptr);
    b32::objc::markRawCollection((__bridge id)array, 1);
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest((__bridge id)array));  // the program's to release
    c.ret(0);
}
// OSStatus HIToolbarCreateItemWithIdentifier(HIToolbarRef, CFStringRef, CFTypeRef configData, HIToolbarItemRef *)
B32_THUNK(_HIToolbarCreateItemWithIdentifier) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    NSString *identifier = hostString(c, c.args.ptr());
    GuestAddr data = c.args.ptr(), out = c.args.ptr();
    if (!toolbar || !identifier) return c.ret(uint32_t(-50));
    CToolbarItem *item = createToolbarItem(c, toolbar, identifier, data);
    if (out) c.mem.write<uint32_t>(out, item ? item->handle : 0);
    c.ret(item ? 0u : uint32_t(-50));
}
namespace {
void insertToolbarItem(Call &c, CToolbar *toolbar, CToolbarItem *item, int32_t index) {
    toolbar->itemsKnown = true;
    if (index < 0 || size_t(index) > toolbar->items.size()) index = int32_t(toolbar->items.size());
    item->toolbar = toolbar->handle;
    toolbar->items.insert(toolbar->items.begin() + index, item);
    askForCustomView(c, item);
    NSString *name = shownIdentifier(item);
    std::vector<NSWindow *> shown;
    for (CWindow *window : toolbar->windows) shown.push_back(window->window);
    runOnMainThread(^{
        for (NSWindow *ns : shown)
            if (ns.toolbar) [ns.toolbar insertItemWithItemIdentifier:name atIndex:index];
    });
}
}  // namespace
// OSStatus HIToolbarInsertItemAtIndex(HIToolbarRef, HIToolbarItemRef, CFIndex)
B32_THUNK(_HIToolbarInsertItemAtIndex) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    int32_t index = c.args.i32();
    if (!toolbar || !item) return c.ret(uint32_t(-50));
    insertToolbarItem(c, toolbar, item, index);
    c.ret(0);
}
// OSStatus HIToolbarAppendItem(HIToolbarRef, HIToolbarItemRef)
B32_THUNK(_HIToolbarAppendItem) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    if (!toolbar || !item) return c.ret(uint32_t(-50));
    insertToolbarItem(c, toolbar, item, -1);
    c.ret(0);
}
// OSStatus HIToolbarRemoveItemAtIndex(HIToolbarRef, CFIndex)
B32_THUNK(_HIToolbarRemoveItemAtIndex) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    int32_t index = c.args.i32();
    if (!toolbar) return c.ret(uint32_t(-50));
    if (index < 0 || size_t(index) >= toolbar->items.size()) return c.ret(uint32_t(-50));
    toolbar->items[size_t(index)]->toolbar = 0;
    toolbar->items.erase(toolbar->items.begin() + index);
    std::vector<NSWindow *> shown;
    for (CWindow *window : toolbar->windows) shown.push_back(window->window);
    runOnMainThread(^{
        for (NSWindow *ns : shown)
            if (ns.toolbar && NSInteger(index) < NSInteger(ns.toolbar.items.count)) [ns.toolbar removeItemAtIndex:index];
    });
    c.ret(0);
}
// OSStatus HIToolbarSetDelegate(HIToolbarRef, HIObjectRef); HIObjectRef HIToolbarGetDelegate(HIToolbarRef)
B32_THUNK(_HIToolbarSetDelegate) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    GuestAddr delegate = c.args.ptr();
    if (!toolbar) return c.ret(uint32_t(-50));
    toolbar->delegate = delegate;
    c.ret(0);
}
B32_THUNK(_HIToolbarGetDelegate) {
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    c.ret(toolbar ? (toolbar->delegate ? toolbar->delegate : toolbar->handle) : 0);
}
// OSStatus HIToolbarItemCreate(CFStringRef identifier, OptionBits, HIToolbarItemRef *)
B32_THUNK(_HIToolbarItemCreate) {
    NSString *identifier = hostString(c, c.args.ptr());
    uint32_t options = c.args.u32();
    GuestAddr out = c.args.ptr();
    CToolbarItem *item = newToolbarItem(c, identifier, options);
    if (out) c.mem.write<uint32_t>(out, item->handle);
    c.ret(0);
}
B32_THUNK(_HIToolbarItemCopyIdentifier) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([item->identifier copy]));
    c.ret(0);
}
B32_THUNK(_HIToolbarItemGetAttributes) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, item->attributes);
    c.ret(0);
}
// OSStatus HIToolbarItemChangeAttributes(HIToolbarItemRef, OptionBits set, OptionBits clear)
B32_THUNK(_HIToolbarItemChangeAttributes) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    uint32_t set = c.args.u32(), clear = c.args.u32();
    if (!item) return c.ret(uint32_t(-50));
    item->attributes = (item->attributes | set) & ~clear;
    refreshToolbarItem(c, item);
    c.ret(0);
}
// OSStatus HIToolbarItemChangeAttributesInWindow(HIToolbarItemRef, WindowRef, OptionBits set, OptionBits clear): the
// same for every window here.
B32_THUNK(_HIToolbarItemChangeAttributesInWindow) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    c.args.ptr();
    uint32_t set = c.args.u32(), clear = c.args.u32();
    if (!item) return c.ret(uint32_t(-50));
    item->attributes = (item->attributes | set) & ~clear;
    refreshToolbarItem(c, item);
    c.ret(0);
}
// OSStatus HIToolbarItemSetLabel(HIToolbarItemRef, CFStringRef) and the help text, command ID, image and IconRef.
B32_THUNK(_HIToolbarItemSetLabel) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    NSString *label = hostString(c, c.args.ptr());
    if (!item) return c.ret(uint32_t(-50));
    item->label = label ?: @"";
    refreshToolbarItem(c, item);
    c.ret(0);
}
B32_THUNK(_HIToolbarItemCopyLabel) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([item->label copy]));
    c.ret(0);
}
// OSStatus HIToolbarItemSetHelpText(HIToolbarItemRef, CFStringRef short, CFStringRef long): the short text as the tip.
B32_THUNK(_HIToolbarItemSetHelpText) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    NSString *help = hostString(c, c.args.ptr());
    if (!item) return c.ret(uint32_t(-50));
    item->help = help;
    refreshToolbarItem(c, item);
    c.ret(0);
}
// OSStatus HIToolbarItemCopyHelpText(HIToolbarItemRef, CFStringRef *short, CFStringRef *long)
B32_THUNK(_HIToolbarItemCopyHelpText) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr outShort = c.args.ptr(), outLong = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    if (outShort) c.mem.write<uint32_t>(outShort, item->help ? c.rt.bridge().toGuest([item->help copy]) : 0);
    if (outLong) c.mem.write<uint32_t>(outLong, 0);
    c.ret(0);
}
B32_THUNK(_HIToolbarItemSetCommandID) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    uint32_t command = c.args.u32();
    if (!item) return c.ret(uint32_t(-50));
    item->command = command;
    c.ret(0);
}
B32_THUNK(_HIToolbarItemGetCommandID) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, item->command);
    c.ret(0);
}
// OSStatus HIToolbarItemSetImage(HIToolbarItemRef, CGImageRef): the image is kept (retained) and shown.
B32_THUNK(_HIToolbarItemSetImage) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr image = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    CGImageRef cg = image ? (CGImageRef)(__bridge CFTypeRef)c.rt.bridge().toHost(image) : nullptr;
    if (cg && CFGetTypeID(cg) != CGImageGetTypeID()) cg = nullptr;
    if (cg) CGImageRetain(cg);
    if (item->image) CGImageRelease(item->image);
    item->image = cg;
    refreshToolbarItem(c, item);
    c.ret(0);
}
// OSStatus HIToolbarItemCopyImage(HIToolbarItemRef, CGImageRef *)
B32_THUNK(_HIToolbarItemCopyImage) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, item->image ? c.rt.bridge().toGuest((__bridge id)item->image) : 0);
    c.ret(0);
}
// OSStatus HIToolbarItemSetIconRef(HIToolbarItemRef, IconRef): kept, not shown (no icons are served).
B32_THUNK(_HIToolbarItemSetIconRef) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr icon = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    item->iconRef = icon;
    refreshToolbarItem(c, item);
    c.ret(0);
}
B32_THUNK(_HIToolbarItemCopyIconRef) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, item->iconRef);
    c.ret(0);
}
// OSStatus HIToolbarItemSetMenu(HIToolbarItemRef, MenuRef): kept, not shown.
B32_THUNK(_HIToolbarItemSetMenu) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr menu = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    item->menu = menu;
    c.ret(0);
}
B32_THUNK(_HIToolbarItemCopyMenu) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!item) return c.ret(uint32_t(-50));
    if (out) c.mem.write<uint32_t>(out, item->menu);
    c.ret(0);
}
// HIToolbarRef HIToolbarItemGetToolbar(HIToolbarItemRef)
B32_THUNK(_HIToolbarItemGetToolbar) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    c.ret(item ? item->toolbar : 0);
}
// Boolean HIToolbarItemIsEnabled(HIToolbarItemRef); OSStatus HIToolbarItemSetEnabled(HIToolbarItemRef, Boolean)
B32_THUNK(_HIToolbarItemIsEnabled) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    c.ret(item && !(item->attributes & kToolbarItemDisabled) ? 1u : 0u);
}
B32_THUNK(_HIToolbarItemSetEnabled) {
    CToolbarItem *item = toolbarItemOf(c.args.ptr());
    bool enabled = c.args.u32() & 0xFF;
    if (!item) return c.ret(uint32_t(-50));
    if (enabled) item->attributes &= ~kToolbarItemDisabled;
    else item->attributes |= kToolbarItemDisabled;
    refreshToolbarItem(c, item);
    c.ret(0);
}
B32_THUNK(_HIToolbarItemConfigDataChanged) { c.ret(toolbarItemOf(c.args.ptr()) ? 0u : uint32_t(-50)); }
// OSStatus SetWindowToolbar(WindowRef, HIToolbarRef): the toolbar bound to the window, hidden until
// ShowHideWindowToolbar shows it (SetWindowToolbar's discussion in MacWindows.h says nothing of showing it).
B32_THUNK(_SetWindowToolbar) {
    CWindow *window = windowOf(c.args.ptr());
    CToolbar *toolbar = toolbarOf(c.args.ptr());
    if (!window) return c.ret(uint32_t(int32_t(-5600)));  // errInvalidWindowRef
    if (auto old = windowToolbars.find(window); old != windowToolbars.end())
        std::erase(old->second->windows, window);
    if (toolbar) {
        windowToolbars[window] = toolbar;
        toolbar->windows.push_back(window);
    } else {
        windowToolbars.erase(window);
    }
    showToolbarOn(c, window, toolbar);
    b32::appkit::syncWindowPort(c.rt, window->handle);
    c.ret(0);
}
// OSStatus GetWindowToolbar(WindowRef, HIToolbarRef *)
B32_THUNK(_GetWindowToolbar) {
    CWindow *window = windowOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!window) return c.ret(uint32_t(int32_t(-5600)));
    auto found = windowToolbars.find(window);
    if (out) c.mem.write<uint32_t>(out, found == windowToolbars.end() ? 0 : found->second->handle);
    c.ret(0);
}
// OSStatus ShowHideWindowToolbar(WindowRef, Boolean show, Boolean animate)
B32_THUNK(_ShowHideWindowToolbar) {
    CWindow *window = windowOf(c.args.ptr());
    bool show = c.args.u32() & 0xFF;
    if (!window) return c.ret(uint32_t(int32_t(-5600)));
    NSWindow *ns = window->window;
    if (auto found = windowToolbars.find(window); show && found != windowToolbars.end() && !found->second->itemsKnown) {
        loadDefaultItems(c, found->second);
        if (!found->second->items.empty()) showToolbarOn(c, window, found->second);
    }
    runOnMainThread(^{
        ns.toolbar.visible = show;
        [ns layoutIfNeeded];
    });
    // The content is lower or higher on the screen with it, and so are the port's pixels (RealArchiver's window was drawn a toolbar's
    // height too low, and its list took no presses).
    b32::appkit::syncWindowPort(c.rt, window->handle);
    c.ret(0);
}
// Boolean IsWindowToolbarVisible(WindowRef)
B32_THUNK(_IsWindowToolbarVisible) {
    CWindow *window = windowOf(c.args.ptr());
    if (!window) return c.ret(0);
    NSWindow *ns = window->window;
    __block BOOL visible = NO;
    runOnMainThread(^{ visible = ns.toolbar != nil && ns.toolbar.visible; });
    c.ret(visible ? 1u : 0u);
}

// --- HIObject subclasses ---------------------------------------------------------------------------------------------
// A program's own HIView classes (Lazarus's controls): HIObjectRegisterSubclass names the class and its handler, and
// HIObjectCreate makes an instance as HIObject.h describes: the handler is called directly with the construct event,
// and the instance data it leaves in kEventParamHIObjectInstance becomes the refcon its handlers are installed with on
// the new object; then the initialize event goes to the object. An object is an HIView here, a control with a view of
// its own, put in a window by HIViewAddSubview.
namespace {
struct HIClass {
    std::string name, base;
    GuestAddr handler, data, handle;
    std::vector<std::pair<uint32_t, uint32_t>> types;
};
std::unordered_map<std::string, HIClass *> hiClasses;
std::string cfText(Call &c, GuestAddr string) {
    id text = c.rt.bridge().toHost(string);
    return [text isKindOfClass:[NSString class]] ? std::string([(NSString *)text UTF8String]) : std::string();
}
}  // namespace
// OSStatus HIObjectRegisterSubclass(CFStringRef classID, CFStringRef baseClassID, OptionBits, EventHandlerUPP construct,
//     ItemCount numEvents, const EventTypeSpec *, void *constructData, HIObjectClassRef *)
B32_THUNK(_HIObjectRegisterSubclass) {
    std::string name = cfText(c, c.args.ptr()), base = cfText(c, c.args.ptr());
    c.args.u32();
    GuestAddr handler = c.args.ptr();
    uint32_t count = c.args.u32();
    GuestAddr list = c.args.ptr(), data = c.args.ptr(), out = c.args.ptr();
    if (name.empty() || !handler) return c.ret(uint32_t(-50));  // paramErr
    if (hiClasses.count(name)) return c.ret(uint32_t(-22080));  // hiObjectClassExistsErr
    auto *cls = new HIClass{name, base, handler, data, newHandle(c), {}};
    for (uint32_t i = 0; i < count; i++) cls->types.push_back({c.mem.read<uint32_t>(list + i * 8), c.mem.read<uint32_t>(list + i * 8 + 4)});
    hiClasses[name] = cls;
    if (out) c.mem.write<uint32_t>(out, cls->handle);
    c.ret(0);
}
// OSStatus HIObjectUnregisterClass(HIObjectClassRef)
B32_THUNK(_HIObjectUnregisterClass) {
    GuestAddr handle = c.args.ptr();
    std::erase_if(hiClasses, [handle](const auto &entry) { return entry.second->handle == handle; });
    c.ret(0);
}
// OSStatus HIObjectCreate(CFStringRef classID, EventRef initEvent, HIObjectRef *)
B32_THUNK(_HIObjectCreate) {
    std::string name = cfText(c, c.args.ptr());
    GuestAddr init = c.args.ptr(), out = c.args.ptr();
    auto found = hiClasses.find(name);
    if (found == hiClasses.end()) {
        log("HIObjectCreate: no class %s here", name.c_str());
        return c.ret(uint32_t(-50));  // paramErr: HIToolbox's errors have none for a class never registered
    }
    HIClass *cls = found->second;
    // A subclass of HIToolbarItem's class becomes a toolbar item, its identifier and attributes from the initialize
    // event (HIToolbar.h's "Required construction parameters").
    bool toolbarItem = false;
    for (std::string base = cls->base; !base.empty();) {
        if (base == "com.apple.hitoolbaritem") toolbarItem = true;
        auto next = hiClasses.find(base);
        base = next == hiClasses.end() ? std::string() : next->second->base;
    }
    if (toolbarItem) {
        NSString *identifier = init ? hostString(c, eventParam32(init, kParamToolbarItemIdentifier)) : nil;
        CToolbarItem *item = newToolbarItem(c, identifier, init ? eventParam32(init, kParamAttributes) : 0);
        [identifier release];
        item->hiClass = name;
        GuestAddr construct = makeEvent(c.rt, kClassHIObject, kHIObjectConstruct);
        setParam<uint32_t>(construct, kHIObjectInstanceParam, item->handle);
        int32_t result = int32_t(c.cpu.call(cls->handler, {0, construct, cls->data}));
        uint32_t instance = eventParam32(construct, kHIObjectInstanceParam);
        releaseEvent(c.rt, construct);
        if (result != kNoErr) {
            if (out) c.mem.write<uint32_t>(out, 0);
            return c.ret(uint32_t(result));
        }
        targets[item->target]->handlers.push_back(new Handler{cls->handler, instance, newHandle(c), cls->types});
        GuestAddr initialize = init;
        if (initialize && events.count(initialize)) {
            events[initialize]->cls = kClassHIObject;
            events[initialize]->kind = kHIObjectInitialize;
        } else {
            initialize = makeEvent(c.rt, kClassHIObject, kHIObjectInitialize);
        }
        result = dispatchTo(initialize, item->target);
        if (initialize != init) releaseEvent(c.rt, initialize);
        if (result != kNoErr && result != kEventNotHandled) {
            if (out) c.mem.write<uint32_t>(out, 0);
            return c.ret(uint32_t(result));
        }
        if (out) c.mem.write<uint32_t>(out, item->handle);
        return c.ret(0);
    }
    auto *control = new CControl{};
    control->handle = newHandle(c);
    control->target = makeTarget(c, 0);
    control->kind = Kind::Pane;
    control->ownClass = true;
    control->hiClass = name;
    __block NSView *view = nil;
    runOnMainThread(^{ view = [[B32HIObjectView alloc] initWithFrame:NSZeroRect]; });
    control->view = view;
    controlByView[view] = control;
    controls[control->handle] = control;

    GuestAddr construct = makeEvent(c.rt, kClassHIObject, kHIObjectConstruct);
    setParam<uint32_t>(construct, kHIObjectInstanceParam, control->handle);
    int32_t result = int32_t(c.cpu.call(cls->handler, {0, construct, cls->data}));
    uint32_t instance = 0;
    if (auto &param = events[construct]->params[kHIObjectInstanceParam]; param.size() >= 4) {
        std::memcpy(&instance, param.data(), 4);
        instance = GuestMemory::inGuestOrder(instance);
    }
    releaseEvent(c.rt, construct);
    if (result != kNoErr) {
        if (out) c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(result));
    }
    targets[control->target]->handlers.push_back(new Handler{cls->handler, instance, newHandle(c), cls->types});

    GuestAddr initialize = init;
    if (initialize && events.count(initialize)) {
        events[initialize]->cls = kClassHIObject;
        events[initialize]->kind = kHIObjectInitialize;
    } else {
        initialize = makeEvent(c.rt, kClassHIObject, kHIObjectInitialize);
    }
    result = dispatchTo(initialize, control->target);
    if (initialize != init) releaseEvent(c.rt, initialize);
    if (result != kNoErr && result != kEventNotHandled) {
        if (out) c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(result));
    }
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
// Boolean HIObjectIsOfClass(HIObjectRef, CFStringRef classID): whether the object's class is that one or comes from it
// (the registered base classes, then HIView's own "com.apple.hiview" for every view). Qt 4 tells its own widgets'
// views from others' so; the missing call's 0 said none was Qt's (QtMutatris).
B32_THUNK(_HIObjectIsOfClass) {
    GuestAddr object = c.args.ptr();
    CControl *control = controlOf(object);
    std::string wanted = cfText(c, c.args.ptr());
    if (toolbarOf(object)) return c.ret(wanted == "com.apple.hitoolbar" ? 1u : 0u);
    CToolbarItem *item = toolbarItemOf(object);
    if (!control && !item) return c.ret(0);
    std::string name = control ? control->hiClass : item->hiClass;
    for (int depth = 0; !name.empty() && depth < 16; depth++) {
        if (name == wanted) return c.ret(1);
        auto found = hiClasses.find(name);
        name = found == hiClasses.end() ? std::string() : found->second->base;
    }
    c.ret(control && wanted == "com.apple.hiview" ? 1u : 0u);
}
// void *HIObjectDynamicCast(HIObjectRef, CFStringRef classID): the instance data the class's construct handler left
// for this object, kept as the refcon of the handler HIObjectCreate installed with it; NULL when the object isn't of
// that class (REALbasic's controls, Zoltan!).
B32_THUNK(_HIObjectDynamicCast) {
    GuestAddr object = c.args.ptr();
    std::string wanted = cfText(c, c.args.ptr());
    auto cls = hiClasses.find(wanted);
    GuestAddr target = 0;
    if (CControl *control = controlOf(object)) target = control->target;
    else if (CToolbarItem *item = toolbarItemOf(object)) target = item->target;
    if (cls == hiClasses.end() || !target || !targets.count(target)) return c.ret(0);
    for (Handler *h : targets[target]->handlers)
        if (h->function == cls->second->handler) return c.ret(h->user);
    c.ret(0);
}
// EventTargetRef HIObjectGetEventTarget(HIObjectRef)
B32_THUNK(_HIObjectGetEventTarget) {
    GuestAddr object = c.args.ptr();
    if (CControl *control = controlOf(object)) return c.ret(control->target);
    if (CToolbar *toolbar = toolbarOf(object)) return c.ret(toolbar->target);
    if (CToolbarItem *item = toolbarItemOf(object)) return c.ret(item->target);
    c.ret(0);
}
// OSStatus HIViewAddSubview(HIViewRef parent, HIViewRef child): the child's view in the parent's, its window the
// parent's, and its events going on to the parent.
namespace {
// A view and the views in it, by AppKit's view tree (controlByView): the controls whose window goes with the view's.
void viewTree(CControl *top, std::vector<CControl *> &out) {
    out.push_back(top);
    __block std::vector<NSView *> children;
    NSView *view = top->view;
    runOnMainThread(^{
        for (NSView *child in view.subviews) children.push_back(child);
    });
    for (NSView *child : children)
        if (auto it = controlByView.find((__bridge void *)child); it != controlByView.end() && it->second != top)
            viewTree(it->second, out);
}
}  // namespace
// OSStatus HIViewCreateOffscreenImage(HIViewRef, OptionBits, HIRect *outFrame, CGImageRef *outImage): the control drawn into a picture
// that the caller releases, and its frame. REALbasic draws a list's disclosure triangles so (RealArchiver).
bool b32::appkit::viewOriginInContent(GuestAddr handle, int &top, int &left) {
    CControl *control = controlOf(handle);
    if (!control || !control->window) return false;
    const NSRect r = contentRectOf(control);
    top = int(r.origin.y), left = int(r.origin.x);
    return true;
}
B32_THUNK(_HIViewCreateOffscreenImage) {
    const GuestAddr handle = c.args.ptr();
    c.args.u32();
    const GuestAddr frameOut = c.args.ptr(), imageOut = c.args.ptr();
    if (imageOut) c.mem.write<uint32_t>(imageOut, 0);
    CGImageRef image = nullptr;
    __block NSRect frame = NSZeroRect;
    int top = 0, left = 0, bottom = 0, right = 0;
    if (CControl *control = controlOf(handle)) {
        NSView *view = control->view;
        __block CGImageRef made = nullptr;
        runOnMainThread(^{
            frame = view.frame;
            NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
            if (!rep) return;
            [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];
            made = CGImageRetain(rep.CGImage);
        });
        image = made;
    } else if (b32::appkit::classicControlRect(c, handle, top, left, bottom, right)) {
        frame = NSMakeRect(left, top, right - left, bottom - top);
        // A hidden one too, which REALbasic keeps for its pictures alone: contrlVis, a byte at 16 of the record.
        const GuestAddr shown = c.mem.read<uint32_t>(handle) + 16;
        const uint8_t before = c.mem.read<uint8_t>(shown);
        c.mem.write<uint8_t>(shown, 255);
        // In a compositing window a control is drawn in the port as it was made, and its place is measured there.
        const GuestAddr owner = b32::appkit::classicControlOwner(c, handle);
        const bool plain = b32::appkit::windowIsCompositing(owner);
        const b32::appkit::PortState state = b32::appkit::portState(owner);
        if (plain) {
            b32::appkit::editPortState(owner, [](b32::appkit::PortState &s) { s = b32::appkit::PortState{}; });
            b32::appkit::syncWindowPort(c.rt, owner);
        }
        const GuestAddr parent = b32::appkit::classicSetParent(handle, 0);
        image = b32::appkit::pictureOfDrawing(c, owner, top, left, bottom, right, [&] { b32::appkit::classicDrawControl(c, handle); });
        b32::appkit::classicSetParent(handle, parent);
        if (plain) {
            b32::appkit::editPortState(owner, [&](b32::appkit::PortState &s) { s = state; });
            b32::appkit::syncWindowPort(c.rt, owner);
        }
        c.mem.write<uint8_t>(shown, before);
    } else {
        return c.ret(uint32_t(kControlNotFound));
    }
    if (frameOut) {
        const float fields[4] = {float(frame.origin.x), float(frame.origin.y), float(frame.size.width), float(frame.size.height)};
        c.mem.writeArray<float>(frameOut, fields, 4);
    }
    if (!image) return c.ret(uint32_t(-50));
    if (imageOut) c.mem.write<uint32_t>(imageOut, bridge(c).toGuest((id)image));
    c.ret(0);
}
B32_THUNK(_HIViewAddSubview) {
    const GuestAddr parentHandle = c.args.ptr(), childHandle = c.args.ptr();
    CControl *parent = controlOf(parentHandle), *child = controlOf(childHandle);
    // A control drawn with QuickDraw (NewControl's, classicui.mm) keeps its place in its window, as EmbedControl leaves it. REALbasic stops
    // at an error here, for the disclosure triangles of a list with folders (RealArchiver).
    if ((!parent && b32::appkit::classicIsControl(parentHandle)) || (!child && b32::appkit::classicIsControl(childHandle))) {
        if (parent) b32::appkit::classicSetParent(childHandle, parentHandle);
        return c.ret(0);
    }
    if (!parent || !child || !parent->view || !child->view) return c.ret(uint32_t(kControlNotFound));
    if (auto it = targets.find(child->target); it != targets.end()) it->second->parent = parent->target;
    if (getenv("B32_TRACE_WINDOWS"))
        log("HIViewAddSubview(0x%08x window %p, 0x%08x window %p)", parent->handle, parent->window, child->handle, child->window);
    NSView *into = parent->view, *view = child->view;
    runOnMainThread(^{
        [view removeFromSuperview];
        [into addSubview:view];
    });
    if (parent->kind == Kind::RadioGroup && [view isKindOfClass:NSButton.class]) joinRadioGroup(child, parent);
    // The child and every view in it take the parent's window: Qt 4 builds a widget's views before its window has
    // them, and the views inside kept no window (QtMutatris's, never drawn).
    std::vector<CControl *> moved;
    viewTree(child, moved);
    for (CControl *v : moved) {
        CWindow *before = v->window;
        if (before == parent->window) continue;
        if (before) std::erase(before->controls, v);
        if (parent->window) parent->window->controls.push_back(v);
        v->window = parent->window;
        // kEventControlOwningWindowChanged (159) to each view whose window changes, as HIToolbox sends it: the view,
        // its window before ('coow') and now ('ccow'). Jetbot makes its game's Cocoa view on it. Only the view's
        // own handlers: in HIToolbox the view's class answers it, and Jetbot's handler, which reads only the two
        // windows, took the event of the HICocoaView it had just put in its view as its own, and made it again for
        // ever.
        GuestAddr event = makeEvent(c.rt, kClassControl, 159);
        setParam<uint32_t>(event, kDirectObject, v->handle);
        setParam<uint32_t>(event, 'attr', 0);
        setParam<uint32_t>(event, 'coow', before ? before->handle : 0);
        setParam<uint32_t>(event, 'ccow', v->window ? v->window->handle : 0);
        dispatchTo(event, v->target, false);
        releaseEvent(c.rt, event);
    }
    c.ret(0);
}
// OSStatus HIViewRemoveFromSuperview(HIViewRef)
B32_THUNK(_HIViewRemoveFromSuperview) {
    CControl *control = controlOf(c.args.ptr());
    if (!control) return c.ret(uint32_t(kControlNotFound));
    if (control->window) std::erase(control->window->controls, control);
    control->window = nullptr;
    NSView *view = control->view;
    runOnMainThread(^{ [view removeFromSuperview]; });
    c.ret(0);
}

// --- Lazarus's widgets: the text view, scroll view and bevel buttons of its forms (Game Maker 7's runner) ---------

namespace {
// The MLTE object of each HITextView (TXNObject handle -> its NSTextView), apart from the TextEdit-backed objects
// TXNNewObject makes for classic windows (classicui.mm).
std::unordered_map<GuestAddr, NSTextView *> hiTextObjects;
std::unordered_map<GuestAddr, GuestAddr> hiTextObjectOfView;  // HIViewRef -> TXNObject
// A view made with no window, placed by HIViewAddSubview.
CControl *newLooseControl(Call &c, NSView *(^make)(void)) {
    auto *control = new CControl{};
    control->handle = newHandle(c);
    control->target = makeTarget(c, 0);
    control->kind = Kind::Pane;
    __block NSView *view = nil;
    runOnMainThread(^{ view = make(); });
    control->view = view;
    controlByView[view] = control;
    controls[control->handle] = control;
    return control;
}
NSRect readHIRect(Call &c, GuestAddr rect) {
    if (!rect) return NSZeroRect;
    return NSMakeRect(c.mem.read<float>(rect), c.mem.read<float>(rect + 4), c.mem.read<float>(rect + 8),
                      c.mem.read<float>(rect + 12));
}
NSTextView *hiText(GuestAddr object) {
    auto it = hiTextObjects.find(object);
    return it == hiTextObjects.end() ? nil : it->second;
}
// An MLTE offset pair as a range of the text (kTXNStartOffset 0, kTXNEndOffset 0x7FFFFFFF, kTXNUseCurrentSelection
// 0xFFFFFFFF).
NSRange txnRange(NSTextView *view, uint32_t start, uint32_t end) {
    NSUInteger length = view.string.length;
    if (start == 0xFFFFFFFF) return view.selectedRange;
    NSUInteger from = std::min<NSUInteger>(start, length), to = std::min<NSUInteger>(std::max(end, start), length);
    return NSMakeRange(from, to - from);
}
constexpr int32_t kTXNInvalidTXNObjectErr = -22009;  // MacTextEditor.h
}  // namespace
NSTextView *b32::appkit::hiTextView(GuestAddr object) { return hiText(object); }

// OSStatus HICocoaViewCreate(NSView *, OptionBits, HIViewRef *out) (HICocoaView.h, 10.5): an HIView that holds a
// Cocoa view, here a container view with the program's view in it, sized with it. HICocoaViewSetView(HIViewRef,
// NSView *) puts another in its place (nil empties it), HICocoaViewGetView gives the one in it. Jetbot draws its game
// in its own NSView so held in its Carbon window; the missing call left its view 0.
namespace {
std::unordered_map<GuestAddr, GuestAddr> cocoaViewOf;  // HIViewRef -> the program's NSView
void holdCocoaView(CControl *control, GuestAddr guestView) {
    cocoaViewOf[control->handle] = guestView;
    NSView *container = control->view;
    NSView *inner = guestView ? (NSView *)b32::objc::Bridge::shared()->toHost(guestView) : nil;
    runOnMainThread(^{
        for (NSView *old in [container.subviews copy]) [old removeFromSuperview];
        if (!inner) return;
        inner.frame = container.bounds;
        inner.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [container addSubview:inner];
    });
}
}  // namespace
B32_THUNK(_HICocoaViewCreate) {
    GuestAddr guestView = c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    __block NSRect frame = NSZeroRect;
    if (guestView) {
        NSView *inner = (NSView *)c.rt.bridge().toHost(guestView);
        runOnMainThread(^{ frame = inner.frame; });
    }
    CControl *control = newLooseControl(c, ^NSView * { return [[B32HIObjectView alloc] initWithFrame:frame]; });
    holdCocoaView(control, guestView);
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
B32_THUNK(_HICocoaViewSetView) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr guestView = c.args.ptr();
    if (!control) return c.ret(uint32_t(kControlNotFound));
    holdCocoaView(control, guestView);
    c.ret(0);
}
B32_THUNK(_HICocoaViewGetView) {
    auto it = cocoaViewOf.find(c.args.ptr());
    c.ret(it == cocoaViewOf.end() ? 0 : it->second);
}
// OSStatus HITextViewCreate(const HIRect *bounds, OptionBits, TXNFrameOptions, HIViewRef *out): an NSTextView, its
// MLTE object HITextViewGetTXNObject's.
B32_THUNK(_HITextViewCreate) {
    NSRect bounds = readHIRect(c, c.args.ptr());
    c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    CControl *control = newLooseControl(c, ^NSView * {
        NSTextView *text = [[NSTextView alloc] initWithFrame:bounds];
        text.richText = NO;
        return text;
    });
    GuestAddr object = newHandle(c);
    hiTextObjects[object] = (NSTextView *)control->view;
    hiTextObjectOfView[control->handle] = object;
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
// OSStatus HISearchFieldCreate(const HIRect *bounds, OptionBits, MenuRef searchMenu, CFStringRef descriptiveText,
// HIViewRef *out) (10.5 HISearchField.h): an NSSearchField, its text the control's as an edit text control's is, the
// descriptive text its placeholder; the menu is kept but not attached (REALbasic makes one, Zoltan!).
namespace {
struct SearchField {
    uint32_t attributes = 0;
    GuestAddr menu = 0;
};
std::unordered_map<GuestAddr, SearchField> searchFields;
}  // namespace
B32_THUNK(_HISearchFieldCreate) {
    NSRect bounds = readHIRect(c, c.args.ptr());
    uint32_t attributes = c.args.u32();
    GuestAddr menu = c.args.ptr();
    id placeholder = bridge(c).toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    NSString *hint = [placeholder isKindOfClass:[NSString class]] ? (NSString *)placeholder : nil;
    CControl *control = newLooseControl(c, ^NSView * {
        NSSearchField *field = [[NSSearchField alloc] initWithFrame:bounds];
        if (hint) field.placeholderString = hint;
        return field;
    });
    control->kind = Kind::EditText;
    searchFields[control->handle] = {attributes, menu};
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
// OSStatus HISearchFieldSetDescriptiveText(HIViewRef, CFStringRef), HISearchFieldChangeAttributes(HIViewRef,
// OptionBits set, OptionBits clear), HISearchFieldGetAttributes(HIViewRef, OptionBits *), HISearchFieldSetSearchMenu(
// HIViewRef, MenuRef), HISearchFieldGetSearchMenu(HIViewRef, MenuRef *) (10.5 HISearchField.h): the attributes
// (cancel button 1, search icon 2) and the menu are kept and given back; NSSearchField shows both buttons anyway.
B32_THUNK(_HISearchFieldSetDescriptiveText) {
    CControl *control = controlOf(c.args.ptr());
    id text = bridge(c).toHost(c.args.ptr());
    if (!control || !searchFields.count(control->handle)) return c.ret(uint32_t(-30580));  // errUnknownControl
    NSString *hint = [text isKindOfClass:[NSString class]] ? [(NSString *)text copy] : nil;
    NSSearchField *field = (NSSearchField *)control->view;
    runOnMainThread(^{ field.placeholderString = hint; });
    c.ret(0);
}
B32_THUNK(_HISearchFieldChangeAttributes) {
    auto it = searchFields.find(c.args.ptr());
    uint32_t set = c.args.u32(), clear = c.args.u32();
    if (it == searchFields.end()) return c.ret(uint32_t(-30580));
    it->second.attributes = (it->second.attributes | set) & ~clear;
    c.ret(0);
}
B32_THUNK(_HISearchFieldGetAttributes) {
    auto it = searchFields.find(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (it == searchFields.end()) return c.ret(uint32_t(-30580));
    if (out) c.mem.write<uint32_t>(out, it->second.attributes);
    c.ret(0);
}
B32_THUNK(_HISearchFieldSetSearchMenu) {
    auto it = searchFields.find(c.args.ptr());
    GuestAddr menu = c.args.ptr();
    if (it == searchFields.end()) return c.ret(uint32_t(-30580));
    it->second.menu = menu;
    c.ret(0);
}
B32_THUNK(_HISearchFieldGetSearchMenu) {
    auto it = searchFields.find(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (it == searchFields.end()) return c.ret(uint32_t(-30580));
    if (out) c.mem.write<uint32_t>(out, it->second.menu);
    c.ret(0);
}
// TXNObject HITextViewGetTXNObject(HIViewRef)
B32_THUNK(_HITextViewGetTXNObject) {
    auto it = hiTextObjectOfView.find(c.args.ptr());
    c.ret(it == hiTextObjectOfView.end() ? 0 : it->second);
}
// OSStatus TXNSetData(TXNObject, TXNDataType, const void *data, ByteCount, TXNOffset start, TXNOffset end): the
// range replaced by the text, UTF-16 ('utxt') or Mac Roman ('TEXT').
B32_THUNK(_TXNSetData) {
    const GuestAddr object = c.args.ptr();
    NSTextView *view = hiText(object);
    uint32_t type = c.args.u32();
    GuestAddr data = c.args.ptr();
    uint32_t size = c.args.u32(), start = c.args.u32(), end = c.args.u32();
    NSString *text = @"";
    if (data && size) {
        NSData *bytes = [NSData dataWithBytes:c.mem.ptr<void>(data) length:size];
        if (type == 'utxt')
            text = [[NSString alloc] initWithData:bytes encoding:NSUTF16LittleEndianStringEncoding] ?: @"";
        else
            text = [[NSString alloc] initWithData:bytes encoding:NSMacOSRomanStringEncoding] ?: @"";
    }
    if (!view) return c.ret(b32::appkit::mlteSetText(c, object, start, end, text) ? 0 : uint32_t(kTXNInvalidTXNObjectErr));
    runOnMainThread(^{
        NSRange range = txnRange(view, start, end);
        [view.textStorage replaceCharactersInRange:range withString:text];
    });
    c.ret(0);
}
// OSStatus TXNGetData(TXNObject, TXNOffset, TXNOffset, Handle *): the range as UTF-16 in a new handle.
B32_THUNK(_TXNGetData) {
    const GuestAddr object = c.args.ptr();
    NSTextView *view = hiText(object);
    uint32_t start = c.args.u32(), end = c.args.u32();
    GuestAddr out = c.args.ptr();
    __block NSString *part = view ? nil : b32::appkit::mlteText(c, object, start, end);
    if (!view && !part) return c.ret(uint32_t(kTXNInvalidTXNObjectErr));
    if (view) runOnMainThread(^{ part = [view.string substringWithRange:txnRange(view, start, end)]; });
    NSData *bytes = [part dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
    GuestAddr handle = b32::appkit::newHandleOfSize(c, uint32_t(bytes.length));
    if (bytes.length) c.mem.copyIn(c.mem.read<uint32_t>(handle), bytes.bytes, bytes.length);
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
// ByteCount TXNDataSize(TXNObject): the text's size as UTF-16.
B32_THUNK(_TXNDataSize) {
    const GuestAddr object = c.args.ptr();
    NSTextView *view = hiText(object);
    __block NSUInteger length = 0;
    if (view) runOnMainThread(^{ length = view.string.length; });
    else length = b32::appkit::mlteText(c, object, 0, 0x7FFFFFFF).length;
    c.ret(uint32_t(length * 2));
}
// Boolean TXNCanUndoAction(TXNObject, CFStringRef *name), TXNCanRedoAction, void TXNUndo(TXNObject), TXNRedo, OSStatus TXNClearUndo: the text view's undo manager.
// void TXNUpdate(TXNObject): AppKit draws the view.
namespace {
void canUndo(Call &c, bool redo) {
    NSTextView *view = hiText(c.args.ptr());
    if (GuestAddr name = c.args.ptr()) c.mem.write<uint32_t>(name, 0);
    __block bool can = false;
    if (view) runOnMainThread(^{ can = redo ? view.undoManager.canRedo : view.undoManager.canUndo; });
    c.ret(can ? 1 : 0);
}
}  // namespace
B32_THUNK(_TXNCanUndoAction) { canUndo(c, false); }
B32_THUNK(_TXNCanRedoAction) { canUndo(c, true); }
B32_THUNK(_TXNUndo) {
    if (NSTextView *view = hiText(c.args.ptr())) runOnMainThread(^{ [view.undoManager undo]; });
}
B32_THUNK(_TXNRedo) {
    if (NSTextView *view = hiText(c.args.ptr())) runOnMainThread(^{ [view.undoManager redo]; });
}
B32_THUNK(_TXNClearUndo) {
    if (NSTextView *view = hiText(c.args.ptr())) runOnMainThread(^{ [view.undoManager removeAllActions]; });
    c.ret(0);
}
B32_THUNK(_TXNUpdate) {
    if (NSTextView *view = hiText(c.args.ptr())) runOnMainThread(^{ view.needsDisplay = YES; });
}
// OSStatus TXNGetLineCount(TXNObject, ItemCount *): lines as the text's line breaks divide it.
B32_THUNK(_TXNGetLineCount) {
    const GuestAddr object = c.args.ptr();
    NSTextView *view = hiText(object);
    GuestAddr out = c.args.ptr();
    NSString *plain = view ? nil : b32::appkit::mlteText(c, object, 0, 0x7FFFFFFF);
    if (!view && !plain) return c.ret(uint32_t(kTXNInvalidTXNObjectErr));
    __block uint32_t lines = 0;
    runOnMainThread(^{
        [(view ? view.string : plain) enumerateLinesUsingBlock:^(NSString *, BOOL *) { lines++; }];
    });
    if (out) c.mem.write<uint32_t>(out, std::max<uint32_t>(lines, 1));
    c.ret(0);
}
// OSStatus TXNSetSelection(TXNObject, TXNOffset, TXNOffset); void TXNGetSelection(TXNObject, TXNOffset *, TXNOffset *)
B32_THUNK(_TXNSetSelection) {
    const GuestAddr object = c.args.ptr();
    NSTextView *view = hiText(object);
    uint32_t start = c.args.u32(), end = c.args.u32();
    if (!view) return c.ret(b32::appkit::mlteSelect(c, object, start, end) ? 0 : uint32_t(kTXNInvalidTXNObjectErr));
    runOnMainThread(^{ view.selectedRange = txnRange(view, start, end); });
    c.ret(0);
}
B32_THUNK(_TXNGetSelection) {
    const GuestAddr object = c.args.ptr();
    NSTextView *view = hiText(object);
    GuestAddr startOut = c.args.ptr(), endOut = c.args.ptr();
    __block NSRange range = NSMakeRange(0, 0);
    if (view) runOnMainThread(^{ range = view.selectedRange; });
    else if (uint32_t from, to; b32::appkit::mlteSelection(c, object, from, to)) range = NSMakeRange(from, to - from);
    if (startOut) c.mem.write<uint32_t>(startOut, uint32_t(range.location));
    if (endOut) c.mem.write<uint32_t>(endOut, uint32_t(NSMaxRange(range)));
}
// OSStatus TXNEchoMode(TXNObject, UniChar, TextEncoding, Boolean): password echo isn't drawn; the text is kept.
B32_THUNK(_TXNEchoMode) { c.ret(0); }
// An HIScrollView. A text view in it fills it, as HIToolbox laid one out (wxWidgets' text fields, 0 points wide in Aria Maestosa's toolbar without this). Another view
// keeps the size the program gives it.
// A view of the program's class that answers the scroll view's questions (kEventClassScrollable) fills it as well: Lazarus makes each of its controls so, and Beyond Compare's
// were at their place twice over and in their first size.
@interface B32CarbonScrollView : B32HIObjectView
@end
namespace {
bool answersScrollView(CControl *control) {
    auto found = targets.find(control->target);
    if (found == targets.end()) return false;
    for (Handler *h : found->second->handlers)
        for (auto [cls, kind] : h->types)
            if (cls == fourCC("scrl")) return true;
    return false;
}
}  // namespace
@implementation B32CarbonScrollView
- (void)fill {
    for (NSView *view in self.subviews)
        if ([view isKindOfClass:NSTextView.class] && !NSEqualRects(view.frame, self.bounds) && self.bounds.size.width > 0) {
            ((NSTextView *)view).minSize = self.bounds.size;
            view.frame = self.bounds;
        } else if (auto it = controlByView.find((void *)view); it != controlByView.end() && !NSEqualRects(view.frame, self.bounds) && self.bounds.size.width > 0 && answersScrollView(it->second)) {
            const NSRect before = view.frame;
            view.frame = self.bounds;
            sendControlBoundsChanged(it->second, before, view.frame);
        }
}
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    [self fill];
}
- (void)didAddSubview:(NSView *)view {
    [super didAddSubview:view];
    [self fill];
}
@end
namespace {
// An HITextView and an HIScrollView of a nib, as HITextViewCreate and HIScrollViewCreate make them (JES Extensifier's messages).
NSView *nibTextView(Call &c, CControl *control, NSRect frame) {
    NSTextView *text = [[NSTextView alloc] initWithFrame:frame];
    text.richText = NO;
    const GuestAddr object = newHandle(c);
    hiTextObjects[object] = text;
    hiTextObjectOfView[control->handle] = object;
    return text;
}
NSView *nibScrollView(NSRect frame) { return [[B32CarbonScrollView alloc] initWithFrame:frame]; }
}  // namespace
static bool scrollViewFills(NSView *around, CControl *control) {
    return [around isKindOfClass:B32CarbonScrollView.class] && around.bounds.size.width > 0 && answersScrollView(control);
}
// OSStatus HIScrollViewCreate(OptionBits, HIViewRef *out): a plain container (its content view scrolls itself).
B32_THUNK(_HIScrollViewCreate) {
    c.args.u32();
    GuestAddr out = c.args.ptr();
    CControl *control = newLooseControl(c, ^NSView * { return [[B32CarbonScrollView alloc] initWithFrame:NSZeroRect]; });
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
// OSStatus HIComboBoxCreate(const HIRect *, CFStringRef text, const ControlFontStyleRec *, CFArrayRef list, OptionBits,
// HIViewRef *) and the calls for its list (HIComboBox.h): an NSComboBox (Switch).
namespace {
NSComboBox *comboOf(GuestAddr view) {
    CControl *control = controlOf(view);
    return control && [(id)control->view isKindOfClass:[NSComboBox class]] ? (NSComboBox *)control->view : nil;
}
}  // namespace
B32_THUNK(_HIComboBoxCreate) {
    NSRect bounds = readHIRect(c, c.args.ptr());
    NSString *text = bridge(c).toHost(c.args.ptr());
    c.args.ptr();
    NSArray *list = bridge(c).toHost(c.args.ptr());
    uint32_t attributes = c.args.u32();
    GuestAddr out = c.args.ptr();
    CControl *control = newLooseControl(c, ^NSView * {
        NSComboBox *box = [[NSComboBox alloc] initWithFrame:bounds];
        if ([list isKindOfClass:[NSArray class]]) [box addItemsWithObjectValues:list];
        if ([text isKindOfClass:[NSString class]]) box.stringValue = text;
        box.completes = attributes & 1;
        return box;
    });
    control->kind = Kind::EditText;
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
B32_THUNK(_HIComboBoxChangeAttributes) { c.ret(0); }
B32_THUNK(_HIComboBoxGetItemCount) { c.ret(uint32_t(comboOf(c.args.ptr()).numberOfItems)); }
B32_THUNK(_HIComboBoxAppendTextItem) {
    NSComboBox *box = comboOf(c.args.ptr());
    NSString *text = bridge(c).toHost(c.args.ptr());
    GuestAddr index = c.args.ptr();
    if (!box || !text) return c.ret(uint32_t(-50));
    runOnMainThread(^{ [box addItemWithObjectValue:text]; });
    if (index) c.mem.write<uint32_t>(index, uint32_t(box.numberOfItems - 1));
    c.ret(0);
}
B32_THUNK(_HIComboBoxInsertTextItemAtIndex) {
    NSComboBox *box = comboOf(c.args.ptr());
    NSInteger index = c.args.i32();
    NSString *text = bridge(c).toHost(c.args.ptr());
    if (!box || !text || index < 0) return c.ret(uint32_t(-50));
    runOnMainThread(^{ [box insertItemWithObjectValue:text atIndex:std::min(index, box.numberOfItems)]; });
    c.ret(0);
}
B32_THUNK(_HIComboBoxRemoveItemAtIndex) {
    NSComboBox *box = comboOf(c.args.ptr());
    NSInteger index = c.args.i32();
    if (!box || index < 0 || index >= box.numberOfItems) return c.ret(uint32_t(-50));
    runOnMainThread(^{ [box removeItemAtIndex:index]; });
    c.ret(0);
}
B32_THUNK(_HIComboBoxCopyTextItemAtIndex) {
    NSComboBox *box = comboOf(c.args.ptr());
    NSInteger index = c.args.i32();
    GuestAddr out = c.args.ptr();
    if (!box || !out || index < 0 || index >= box.numberOfItems) return c.ret(uint32_t(-50));
    c.mem.write<uint32_t>(out, bridge(c).toGuest([[[box itemObjectValueAtIndex:index] description] copy]));
    c.ret(0);
}
// OSStatus HIScrollViewSetScrollBarAutoHide(HIViewRef, Boolean)
B32_THUNK(_HIScrollViewSetScrollBarAutoHide) { c.ret(0); }
// OSStatus CreateBevelButtonControl(WindowRef, const Rect *, CFStringRef title, ControlBevelThickness,
//     ControlBevelButtonBehavior, ControlButtonContentInfoPtr, SInt16 menuID, ControlBevelButtonMenuBehavior,
//     ControlBevelButtonMenuPlacement, ControlRef *out): a push button with the title (no picture, no menu).
B32_THUNK(_CreateBevelButtonControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect bounds = rect ? readRect(c, rect) : NSZeroRect;
    NSString *title = (NSString *)bridge(c).toHost(c.args.ptr());
    c.args.u32(), c.args.u32();  // thickness, behavior
    GuestAddr info = c.args.ptr();
    for (int i = 0; i < 3; i++) c.args.u32();  // the menu
    GuestAddr out = c.args.ptr();
    NSString *label = [title isKindOfClass:[NSString class]] ? title : @"";
    auto *control = new CControl{};
    control->handle = newHandle(c);
    control->target = makeTarget(c, w ? w->target : 0);
    control->window = w;
    control->kind = Kind::Button;
    __block NSButton *button = nil;
    runOnMainThread(^{
        button = [NSButton buttonWithTitle:label target:responder() action:@selector(fire:)];
        button.bezelStyle = NSBezelStyleSmallSquare;
        bevelTitle(button);
        button.frame = bounds;
        if (w) [w->content addSubview:button];
    });
    control->view = button;
    controlByView[button] = control;
    controls[control->handle] = control;
    if (w) w->controls.push_back(control);
    setButtonContent(c, control, info);
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
// OSStatus CreatePushButtonControl(WindowRef, const Rect *, CFStringRef title, ControlRef *out): a push button
// with the title (Bug Defender).
B32_THUNK(_CreatePushButtonControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect bounds = rect ? readRect(c, rect) : NSZeroRect;
    NSString *title = (NSString *)bridge(c).toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    NSString *label = [title isKindOfClass:[NSString class]] ? title : @"";
    auto *control = new CControl{};
    control->handle = newHandle(c);
    control->target = makeTarget(c, w ? w->target : 0);
    control->window = w;
    control->kind = Kind::Button;
    __block NSButton *button = nil;
    runOnMainThread(^{
        button = [NSButton buttonWithTitle:label target:responder() action:@selector(fire:)];
        button.bezelStyle = NSBezelStyleRounded;
        button.frame = bounds;
        if (w) [w->content addSubview:button];
    });
    control->view = button;
    controlByView[button] = control;
    controls[control->handle] = control;
    if (w) w->controls.push_back(control);
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
// OSStatus CreatePopupButtonControl(WindowRef, const Rect *, CFStringRef title, MenuID, Boolean variableWidth,
// SInt16 titleWidth, SInt16 titleJustification, Style titleStyle, ControlRef *out): a popup with the menu of that
// id (menusById) and the title on its left, as a nib's popup (Bug Defender).
B32_THUNK(_CreatePopupButtonControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    NSString *title = (NSString *)bridge(c).toHost(c.args.ptr());
    int16_t menuID = int16_t(c.args.u32());
    c.args.u32();
    int16_t titleWidth = int16_t(c.args.u32());
    c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (![title isKindOfClass:[NSString class]]) title = @"";
    if (getenv("B32_TRACE_WINDOWS")) log("CreatePopupButtonControl('%s', menu %d, title width %d)", title.UTF8String, menuID, titleWidth);
    auto found = menusById.find(menuID);
    CMenu *menu = found == menusById.end() ? nullptr : menuOf(found->second);
    auto *control = new CControl{};
    control->handle = newHandle(c);
    control->target = makeTarget(c, w ? w->target : 0);
    control->window = w;
    control->kind = Kind::Popup;
    control->menu = menu;
    control->value = control->minimum = 1;
    __block NSPopUpButton *popup = nil;
    __block NSTextField *label = nil;
    runOnMainThread(^{
        NSRect popupFrame = frame;
        // A title width of 0 shows no title: Bug Defender names every popup "POPUP" with width 0, and the labels showed
        // beside its launcher's popups. (HIPopupButton.h says only "The width of the title"; a negative width is
        // measured here, as before.)
        if (title.length && titleWidth != 0) {
            CGFloat width = titleWidth > 0 ? titleWidth
                : [title sizeWithAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:NSFont.systemFontSize]}].width + 8;
            label = makeLabel(title, NSMakeRect(frame.origin.x, frame.origin.y + 2, width, frame.size.height), NO);
            if (w) [w->content addSubview:label];
            popupFrame.origin.x += width;
            popupFrame.size.width -= width;
        }
        popup = [[NSPopUpButton alloc] initWithFrame:popupFrame pullsDown:NO];
        popup.autoenablesItems = NO;
        if (menu) {
            popup.menu = menu->menu;
            for (NSMenuItem *item in menu->menu.itemArray) item.target = nil, item.action = nil;
        }
        popup.target = responder();
        popup.action = @selector(fire:);
        if (w) [w->content addSubview:popup];
    });
    control->view = popup;
    control->label = label;
    control->maximum = int32_t(popup.numberOfItems);
    controlByView[popup] = control;
    controls[control->handle] = control;
    if (w) w->controls.push_back(control);
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
// OSStatus HIWindowChangeAttributes(WindowRef, const int *set, const int *clear) (10.5): lists of attribute numbers
// ending in 0; accepted, the window's look left as it is (Jetbot).
B32_THUNK(_HIWindowChangeAttributes) {
    c.args.ptr();
    c.args.ptr();
    c.args.ptr();
    c.ret(0);
}
// The Create...Control calls of the 10.5 SDK's HIButtonViews.h, ControlDefinitions.h, HITabbedView.h and their
// neighbours: each control an AppKit view in the window's content, as a nib's control of the same kind is made
// (addSubviews). `make` runs on the main thread.
namespace {
CControl *madeControl(Call &c, CWindow *w, Kind kind, NSView * (^make)(void)) {
    auto *control = new CControl{};
    control->handle = newHandle(c);
    control->target = makeTarget(c, w ? w->target : 0);
    control->window = w;
    control->kind = kind;
    control->maximum = 1;
    __block NSView *view = nil;
    runOnMainThread(^{
        view = make();
        if (w) [w->content addSubview:view];
    });
    control->view = view;
    controlByView[view] = control;
    controls[control->handle] = control;
    if (w) w->controls.push_back(control);
    return control;
}
void giveControl(Call &c, GuestAddr out, CControl *control) {
    if (out) c.mem.write<uint32_t>(out, control->handle);
    c.ret(0);
}
NSString *titleArg(Call &c) {
    NSString *title = (NSString *)bridge(c).toHost(c.args.ptr());
    return [title isKindOfClass:[NSString class]] ? title : @"";
}
}  // namespace
GuestAddr b32::appkit::makeCarbonControl(Call &c, GuestAddr window, NSView *(^make)(void)) {
    // For no window: a view that HIViewAddSubview places later (Panorama Maker 5's folder list).
    if (!window) return newLooseControl(c, make)->handle;
    CWindow *w = windowOf(window);
    return w ? madeControl(c, w, Kind::Pane, make)->handle : 0;
}
// A 'CNTL' resource's control (GetNewControl, NewControl) in a window made by CreateNewWindow or a nib: the AppKit view
// the matching Create...Control call makes, by procID (ControlDefinitions.h, HIButtonViews.h, HITextViews.h and their
// neighbours): push buttons (0, 368), check boxes (1, 369), radio buttons (2, 370), edit text (272, 274 a password;
// 912, 914 the Unicode ones), static text (288, the title as its text), group boxes (160, 161, 164), a separator
// (144), pictures (304, 305, the value the 'PICT' id); any other kind an empty view in its place. 0 for a classic window, which keeps
// its classic controls (classicui.mm). Kill Monty's registration window (FreeRegLib) made its ten controls so, and
// none was shown or found by GetControlByID.
uint32_t b32::appkit::carbonControlFromResource(Call &c, GuestAddr window, int top, int left, int bottom, int right,
                                                const std::string &macRomanTitle, bool visible, int value, int minimum,
                                                int maximum, int procID, uint32_t refcon) {
    CWindow *w = windowOf(window);
    if (!w) return 0;
    NSRect frame = NSMakeRect(left, top, right - left, bottom - top);
    NSString *title = [[[NSString alloc] initWithBytes:macRomanTitle.data() length:macRomanTitle.size() encoding:NSMacOSRomanStringEncoding] autorelease] ?: @"";
    CControl *control = nullptr;
    switch (procID) {
    case 0: case 368:
        control = madeControl(c, w, Kind::Button, ^NSView *{
            NSButton *button = [NSButton buttonWithTitle:title target:responder() action:@selector(fire:)];
            button.bezelStyle = NSBezelStyleRounded;
            button.frame = frame;
            return button;
        });
        break;
    case 1: case 369: case 2: case 370: {
        bool radio = procID == 2 || procID == 370;
        control = madeControl(c, w, Kind::CheckBox, ^NSView *{
            NSButton *button = radio ? [NSButton radioButtonWithTitle:title target:responder() action:@selector(fire:)]
                                     : [NSButton checkboxWithTitle:title target:responder() action:@selector(fire:)];
            button.frame = frame;
            showValue(button, value);
            return button;
        });
        control->value = value ? 1 : 0;
        break;
    }
    case 272: case 274: case 912: case 914: {
        bool password = procID == 274 || procID == 914;
        control = madeControl(c, w, Kind::EditText, ^NSView *{
            NSTextField *field = password ? [NSSecureTextField textFieldWithString:title] : [NSTextField textFieldWithString:title];
            field.frame = frame;
            return field;
        });
        break;
    }
    case 288:
        control = madeControl(c, w, Kind::StaticText, ^NSView *{ return makeLabel(title, frame, NO); });
        break;
    case 160: case 161: case 164:
        control = madeControl(c, w, Kind::Box, ^NSView *{
            NSBox *box = [[[NSBox alloc] initWithFrame:frame] autorelease];
            box.title = title;
            box.titlePosition = title.length ? NSAtTop : NSNoTitle;
            return box;
        });
        break;
    case 144:
        control = madeControl(c, w, Kind::Separator, ^NSView *{
            NSBox *line = [[[NSBox alloc] initWithFrame:frame] autorelease];
            line.boxType = NSBoxSeparator;
            return line;
        });
        break;
    case 304: case 305: {
        // A picture control's value is its 'PICT' id (ControlDefinitions.h), drawn at the control's size as a dialog's
        // picture item is.
        NSImage *image = nil;
        std::vector<uint8_t> pict, rgb;
        int width = right - left, height = bottom - top;
        if (width > 0 && height > 0 && b32::appkit::resourceBytes('PICT', int16_t(value), pict) &&
            b32::appkit::renderPicture(c, pict, width, height, rgb)) {
            NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:width pixelsHigh:height
                                                                          bitsPerSample:8 samplesPerPixel:3 hasAlpha:NO isPlanar:NO
                                                                         colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:width * 3
                                                                           bitsPerPixel:24] autorelease];
            std::memcpy(rep.bitmapData, rgb.data(), rgb.size());
            image = [[[NSImage alloc] initWithSize:NSMakeSize(width, height)] autorelease];
            [image addRepresentation:rep];
        }
        control = madeControl(c, w, Kind::Image, ^NSView *{
            if (!image) return [[[B32CarbonPane alloc] initWithFrame:frame] autorelease];
            NSImageView *view = [NSImageView imageViewWithImage:image];
            view.imageScaling = NSImageScaleAxesIndependently;
            view.frame = frame;
            return view;
        });
        break;
    }
    default:
        control = madeControl(c, w, Kind::Pane, ^NSView *{ return [[[B32CarbonPane alloc] initWithFrame:frame] autorelease]; });
        break;
    }
    if (procID != 1 && procID != 369 && procID != 2 && procID != 370) {
        control->value = value;
        control->minimum = minimum;
        control->maximum = maximum;
    }
    control->refcon = refcon;
    if (!visible) {
        NSView *view = control->view;
        runOnMainThread(^{ view.hidden = YES; });
    }
    return control->handle;
}
// OSStatus CreateStaticTextControl(WindowRef, const Rect *, CFStringRef text, const ControlFontStyleRec *, ControlRef *)
// (Bug Defender): the style is not read.
B32_THUNK(_CreateStaticTextControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    NSString *text = titleArg(c);
    GuestAddr style = c.args.ptr();
    GuestAddr out = c.args.ptr();
    CControl *made = madeControl(c, w, Kind::StaticText, ^NSView *{ return makeLabel(text, frame, NO); });
    applyFontStyle(c, made, style);
    giveControl(c, out, made);
}
// The frame of a Carbon text field is outside its bounds, 3 pixels away (kThemeMetricEditTextFrameOutset), and an AppKit field's is
// inside: text in a field 16 pixels high was cut off (SpeakToMe). A field that low has no frame of AppKit's, and this view
// around it.
@interface B32FieldFrame : NSView
@end
@implementation B32FieldFrame
- (NSView *)hitTest:(NSPoint)point { return nil; }
- (void)drawRect:(NSRect)dirty {
    const NSRect outer = self.bounds, inner = NSInsetRect(outer, 3, 3);
    NSBezierPath *ring = [NSBezierPath bezierPathWithRect:outer];
    [ring appendBezierPathWithRect:inner];
    ring.windingRule = NSWindingRuleEvenOdd;
    [NSColor.textBackgroundColor set];
    [ring fill];
    [NSColor.separatorColor set];
    NSFrameRect(outer);
}
@end
// OSStatus CreateEditUnicodeTextControl(WindowRef, const Rect *, CFStringRef text, Boolean isPassword,
// const ControlFontStyleRec *, ControlRef *): a text field, a secure one for a password.
B32_THUNK(_CreateEditUnicodeTextControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    NSString *text = titleArg(c);
    bool password = c.args.u32() & 0xff;
    GuestAddr style = c.args.ptr();
    GuestAddr out = c.args.ptr();
    CControl *made = madeControl(c, w, Kind::EditText, ^NSView *{
        NSTextField *field = password ? [NSSecureTextField textFieldWithString:text] : [NSTextField textFieldWithString:text];
        field.frame = frame;
        if (frame.size.height > 0 && frame.size.height < 20) {
            field.bezeled = NO, field.bordered = NO;
            field.drawsBackground = YES;
            field.clipsToBounds = NO;
            B32FieldFrame *around = [[[B32FieldFrame alloc] initWithFrame:NSInsetRect(field.bounds, -3, -3)] autorelease];
            around.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [field addSubview:around];
        }
        return field;
    });
    applyFontStyle(c, made, style);
    giveControl(c, out, made);
}
// OSStatus CreateCheckBoxControl(WindowRef, const Rect *, CFStringRef title, SInt32 initialValue, Boolean autoToggle,
// ControlRef *) and CreateRadioButtonControl(the same): AppKit's buttons toggle themselves either way.
namespace {
void createToggle(Call &c, bool radio) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    NSString *title = titleArg(c);
    int32_t value = c.args.i32();
    const bool autoToggle = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    CControl *control = madeControl(c, w, Kind::CheckBox, ^NSView *{
        NSButton *button = radio ? [NSButton radioButtonWithTitle:title target:responder() action:@selector(fire:)]
                                 : [NSButton checkboxWithTitle:title target:responder() action:@selector(fire:)];
        button.frame = frame;
        showValue(button, value);
        return button;
    });
    control->value = value ? 1 : 0;
    control->autoToggles = autoToggle;
    giveControl(c, out, control);
}
}  // namespace
B32_THUNK(_CreateCheckBoxControl) { createToggle(c, false); }
B32_THUNK(_CreateRadioButtonControl) { createToggle(c, true); }
// OSStatus CreateRadioGroupControl(WindowRef, const Rect *, ControlRef *): an empty view, to which EmbedControl adds radio
// buttons. Its value is the number of the button that is on, from 1.
@interface B32RadioGroup : NSView
@end
@implementation B32RadioGroup
- (BOOL)isFlipped { return YES; }
@end
B32_THUNK(_CreateRadioGroupControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    GuestAddr out = c.args.ptr();
    CControl *control = madeControl(c, w, Kind::RadioGroup, ^NSView *{ return [[[B32RadioGroup alloc] initWithFrame:frame] autorelease]; });
    control->maximum = 0;
    giveControl(c, out, control);
}
// OSStatus CreateDisclosureTriangleControl(WindowRef, const Rect *, ControlDisclosureTriangleOrientation,
// CFStringRef title, SInt32 initialValue, Boolean drawTitle, Boolean autoToggles, ControlRef *): AppKit's
// disclosure button, its value 0 or 1 as a check box's.
B32_THUNK(_CreateDisclosureTriangleControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    c.args.u32();
    NSString *title = titleArg(c);
    int32_t value = c.args.i32();
    bool drawTitle = c.args.u32() & 0xff;
    c.args.u32();
    GuestAddr out = c.args.ptr();
    CControl *control = madeControl(c, w, Kind::CheckBox, ^NSView *{
        NSButton *button = [NSButton buttonWithTitle:drawTitle ? title : @"" target:responder() action:@selector(fire:)];
        button.bezelStyle = NSBezelStyleDisclosure;
        [button setButtonType:NSButtonTypePushOnPushOff];
        button.frame = frame;
        showValue(button, value);
        return button;
    });
    control->value = value ? 1 : 0;
    giveControl(c, out, control);
}
// OSStatus CreateGroupBoxControl(WindowRef, const Rect *, CFStringRef title, Boolean primary, ControlRef *) and
// CreateSeparatorControl(WindowRef, const Rect *, ControlRef *)
B32_THUNK(_CreateGroupBoxControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    NSString *title = titleArg(c);
    c.args.u32();
    GuestAddr out = c.args.ptr();
    giveControl(c, out, madeControl(c, w, Kind::Box, ^NSView *{
        NSBox *box = [[[NSBox alloc] initWithFrame:frame] autorelease];
        box.title = title;
        box.titlePosition = title.length ? NSAtTop : NSNoTitle;
        return box;
    }));
}
B32_THUNK(_CreateSeparatorControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    GuestAddr out = c.args.ptr();
    giveControl(c, out, madeControl(c, w, Kind::Separator, ^NSView *{
        NSBox *line = [[[NSBox alloc] initWithFrame:frame] autorelease];
        line.boxType = NSBoxSeparator;
        return line;
    }));
}
// OSStatus CreateImageWellControl(WindowRef, const Rect *, const ControlButtonContentInfo *, ControlRef *): a frame for a picture.
B32_THUNK(_CreateImageWellControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    giveControl(c, out, madeControl(c, w, Kind::Image, ^NSView *{
        NSImageView *well = [[[NSImageView alloc] initWithFrame:frame] autorelease];
        well.imageFrameStyle = NSImageFrameGrayBezel;
        well.imageScaling = NSImageScaleProportionallyDown;
        return well;
    }));
}
// OSStatus CreatePlacardControl(WindowRef or NULL, const Rect *, ControlRef *): a small panel for a message at a window's edge.
B32_THUNK(_CreatePlacardControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    GuestAddr out = c.args.ptr();
    giveControl(c, out, madeControl(c, w, Kind::Pane, ^NSView *{
        NSBox *box = [[[NSBox alloc] initWithFrame:frame] autorelease];
        box.boxType = NSBoxCustom;
        box.titlePosition = NSNoTitle;
        box.fillColor = NSColor.windowBackgroundColor;
        box.borderColor = NSColor.separatorColor;
        return box;
    }));
}
// HIContentBorderMetrics HIWindowGetContentBorderThickness(HIWindowRef): four floats, none set here.
B32_THUNK(_HIWindowGetContentBorderThickness) {
    StructResult out(c, 16);
    for (uint32_t i = 0; i < 4; i++) c.mem.write<float>(GuestAddr(out) + i * 4, 0);
}
// OSStatus CreatePopupArrowControl(WindowRef, const Rect *, ControlPopupArrowOrientation, ControlPopupArrowSize, ControlRef *): a
// filled triangle that points east, west, north or south (0 to 3), beside something with a menu (Copper).
B32_THUNK(_CreatePopupArrowControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    const uint32_t orientation = c.args.u32() & 0xffff;
    c.args.u32();  // the size, which the rect has too
    GuestAddr out = c.args.ptr();
    giveControl(c, out, madeControl(c, w, Kind::Pane, ^NSView *{
        NSImageView *arrow = [[[NSImageView alloc] initWithFrame:frame] autorelease];
        NSString *names[] = {@"arrowtriangle.right.fill", @"arrowtriangle.left.fill", @"arrowtriangle.up.fill", @"arrowtriangle.down.fill"};
        arrow.image = [NSImage imageWithSystemSymbolName:names[orientation & 3] accessibilityDescription:nil];
        arrow.imageScaling = NSImageScaleProportionallyUpOrDown;
        arrow.contentTintColor = NSColor.controlTextColor;
        return arrow;
    }));
}
// OSStatus CreateProgressBarControl(WindowRef, const Rect *, SInt32 value, SInt32 minimum, SInt32 maximum,
// Boolean indeterminate, ControlRef *)
B32_THUNK(_CreateProgressBarControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    int32_t value = c.args.i32(), minimum = c.args.i32(), maximum = c.args.i32();
    bool indeterminate = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    CControl *control = madeControl(c, w, Kind::Bar, ^NSView *{
        NSProgressIndicator *bar = [[[NSProgressIndicator alloc] initWithFrame:frame] autorelease];
        bar.indeterminate = indeterminate;
        bar.minValue = minimum, bar.maxValue = maximum, bar.doubleValue = value;
        if (indeterminate) [bar startAnimation:nil];
        return bar;
    });
    control->value = value, control->minimum = minimum, control->maximum = maximum;
    giveControl(c, out, control);
}
// OSStatus CreateSliderControl(WindowRef, const Rect *, SInt32 value, SInt32 minimum, SInt32 maximum,
// ControlSliderOrientation, UInt16 numTickMarks, Boolean liveTracking, ControlActionUPP, ControlRef *): vertical when
// taller than wide, as a nib's; the action routine is not called.
B32_THUNK(_CreateSliderControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    int32_t value = c.args.i32(), minimum = c.args.i32(), maximum = c.args.i32();
    c.args.u32();
    int ticks = int(c.args.u32() & 0xffff);
    bool live = c.args.u32() & 0xff;
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    CControl *control = madeControl(c, w, Kind::Slider, ^NSView *{
        NSSlider *slider = [NSSlider sliderWithValue:value minValue:minimum maxValue:maximum target:responder() action:@selector(fire:)];
        slider.frame = frame;
        slider.vertical = frame.size.height > frame.size.width;
        slider.continuous = live;
        if (ticks > 1) slider.numberOfTickMarks = ticks;
        return slider;
    });
    control->value = value, control->minimum = minimum, control->maximum = maximum;
    giveControl(c, out, control);
}
@implementation B32CarbonScroller
+ (BOOL)isCompatibleWithOverlayScrollers { return NO; }
- (void)setFrameSize:(NSSize)size {  // NSScroller takes its direction from the size it is made with, and a program may size it later
    [super setFrameSize:size];
    if (SEL set = NSSelectorFromString(@"_setIsHorizontal:"); [self respondsToSelector:set])
        reinterpret_cast<void (*)(id, SEL, BOOL)>(objc_msgSend)(self, set, size.width > size.height);
}
+ (B32CarbonScroller *)scrollerWithFrame:(NSRect)frame {
    B32CarbonScroller *bar = [[[self alloc] initWithFrame:frame] autorelease];
    bar.scrollerStyle = NSScrollerStyleLegacy;
    bar.target = bar;
    bar.action = @selector(scrolled:);
    return bar;
}
- (void)scrolled:(id)sender {
    auto it = controlByView.find(self);
    if (it == controlByView.end()) return;
    CControl *control = it->second;
    const NSScrollerPart hit = self.hitPart;
    const int part = hit == NSScrollerDecrementPage ? 22 : hit == NSScrollerIncrementPage ? 23 : 129;
    const int32_t range = control->maximum - control->minimum;
    if (part == 129) control->value = control->minimum + int32_t(std::lround(self.doubleValue * range));
    else if (!control->action) {
        auto shows = controlViewSizes.find(control->handle);
        const int32_t page = shows != controlViewSizes.end() && shows->second > 0 ? shows->second : std::max(range / 10, 1);
        control->value = std::clamp(control->value + (part == 22 ? -page : page), control->minimum, control->maximum);
        placeThumb(control);
    }
    if (control->action) Runtime::threadCpu().call(control->action, {control->handle, uint32_t(part)});
}
@end
bool b32::appkit::createViewScrollBar(Call &c, GuestAddr window, int top, int left, int bottom, int right, int32_t value, int32_t minimum, int32_t maximum, int32_t shows, GuestAddr action,
                                      GuestAddr out) {
    CWindow *w = windowOf(window);
    if (!w || !w->compositing) return false;
    CControl *control = madeControl(c, w, Kind::ScrollBar, ^NSView *{
        return [B32CarbonScroller scrollerWithFrame:NSMakeRect(left, top, std::max(right - left, 1), std::max(bottom - top, 1))];
    });
    control->value = value, control->minimum = minimum, control->maximum = maximum, control->action = action;
    controlViewSizes[control->handle] = shows;
    placeThumb(control);
    giveControl(c, out, control);
    return true;
}
// OSStatus CreateLittleArrowsControl(WindowRef, const Rect *, SInt32 value, SInt32 minimum, SInt32 maximum,
// SInt32 increment, ControlRef *)
B32_THUNK(_CreateLittleArrowsControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    int32_t value = c.args.i32(), minimum = c.args.i32(), maximum = c.args.i32(), increment = c.args.i32();
    GuestAddr out = c.args.ptr();
    CControl *control = madeControl(c, w, Kind::Arrows, ^NSView *{
        NSStepper *stepper = [[[NSStepper alloc] initWithFrame:frame] autorelease];
        stepper.minValue = minimum, stepper.maxValue = maximum, stepper.intValue = value;
        if (increment > 0) stepper.increment = increment;
        stepper.target = responder();
        stepper.action = @selector(fire:);
        return stepper;
    });
    control->value = value, control->minimum = minimum, control->maximum = maximum;
    giveControl(c, out, control);
}
// OSStatus CreateTabsControl(WindowRef, const Rect *, ControlTabSize, ControlTabDirection, UInt16 numTabs,
// const ControlTabEntry *, ControlRef *): a ControlTabEntry is 10 bytes under HITabbedView.h's pack(2) (icon
// pointer, name CFStringRef, Boolean enabled). Tabs along the top, a box under them, as a dialog's tab item here.
B32_THUNK(_CreateTabsControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    c.args.u32();
    c.args.u32();
    uint32_t count = c.args.u32() & 0xffff;
    GuestAddr entries = c.args.ptr();
    GuestAddr out = c.args.ptr();
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (uint32_t i = 0; entries && i < count; i++) {
        NSString *name = (NSString *)bridge(c).toHost(c.mem.read<uint32_t>(entries + i * 10 + 4));
        [names addObject:[name isKindOfClass:[NSString class]] ? name : @""];
    }
    __block NSBox *box = nil;
    CControl *control = madeControl(c, w, Kind::Tabs, ^NSView *{
        if (w && w->compositing) {
            auto *view = [[[B32CarbonTabs alloc] initWithFrame:frame] autorelease];
            view->box = [[NSBox alloc] initWithFrame:NSZeroRect];
            view->box.titlePosition = NSNoTitle;
            view->tabs = [[NSSegmentedControl segmentedControlWithLabels:names trackingMode:NSSegmentSwitchTrackingSelectOne target:view action:@selector(chosen:)] retain];
            if (names.count) view->tabs.selectedSegment = 0;
            [view addSubview:view->box];
            [view addSubview:view->tabs];
            [view place];
            return view;
        }
        box = [[[NSBox alloc] initWithFrame:NSMakeRect(frame.origin.x, frame.origin.y + 11, frame.size.width,
                                                       std::max<CGFloat>(frame.size.height - 11, 0))] autorelease];
        box.titlePosition = NSNoTitle;
        if (w) [w->content addSubview:box];
        NSSegmentedControl *tabs = [NSSegmentedControl segmentedControlWithLabels:names trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                           target:responder() action:@selector(fire:)];
        [tabs sizeToFit];
        NSSize size = tabs.frame.size;
        tabs.frame = NSMakeRect(NSMidX(frame) - size.width / 2, frame.origin.y, size.width, size.height);
        if (names.count) tabs.selectedSegment = 0;
        return tabs;
    });
    control->label = box;
    control->value = control->minimum = 1;
    control->maximum = int32_t(names.count);
    giveControl(c, out, control);
}
// OSStatus CreatePictureControl(WindowRef, const Rect *, const ControlButtonContentInfo *, Boolean dontTrack,
// ControlRef *) and CreateIconControl(the same arguments): an image control whose picture or icon is not drawn.
namespace {
void createImage(Call &c) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    giveControl(c, out, madeControl(c, w, Kind::Image, ^NSView *{ return [[[B32CarbonPane alloc] initWithFrame:frame] autorelease]; }));
}
}  // namespace
B32_THUNK(_CreatePictureControl) { createImage(c); }
// An icon control's view (CreateIconControl without dontTrack). Its presses go to the window's content view, as a pane's do, and one released inside it is a control hit too when
// the control has a handler for that: the Control Manager tracked an icon like a button. wxWidgets' toolbars act on the hit alone (pgAdmin).
static bool handlesHit(GuestAddr target) {
    auto found = targets.find(target);
    if (found == targets.end()) return false;
    for (Handler *h : found->second->handlers)
        for (auto [cls, kind] : h->types)
            if (cls == kClassControl && kind == 1) return true;
    return false;
}
@interface B32CarbonIconView : NSImageView {
    BOOL pressed_;
}
@end
@implementation B32CarbonIconView
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)mouseDown:(NSEvent *)event {
    pressed_ = self.enabled;
    [self.nextResponder mouseDown:event];
}
- (void)mouseDragged:(NSEvent *)event { [self.nextResponder mouseDragged:event]; }
- (void)mouseUp:(NSEvent *)event {
    const BOOL hit = pressed_ && self.enabled && NSPointInRect([self convertPoint:event.locationInWindow fromView:nil], self.bounds);
    pressed_ = NO;
    [self.nextResponder mouseUp:event];
    auto it = controlByView.find(self);
    if (!hit || it == controlByView.end() || !handlesHit(it->second->target)) return;
    B32CarbonIconView *view = [self retain];
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        [responder() fire:view];
        [view release];
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
@end
// OSStatus CreateIconControl(WindowRef, const Rect *, const ControlButtonContentInfo *, Boolean dontTrack, ControlRef *): an icon by
// its IconRef (132), or a picture of another kind as on a button (wxWidgets' toolbars have CGImages: pgAdmin), else an empty place.
B32_THUNK(_CreateIconControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    GuestAddr info = c.args.ptr();
    const bool dontTrack = c.args.u32() & 0xFF;
    GuestAddr out = c.args.ptr();
    NSImage *picture = info && c.mem.read<int16_t>(info) == 132 ? b32::appkit::iconImage(c.mem.read<uint32_t>(info + 2)) : contentPicture(c, info, frame.size);
    if (getenv("B32_TRACE_WINDOWS"))
        log("CreateIconControl: content type %d, 0x%08x, picture %s", info ? c.mem.read<int16_t>(info) : 0, info ? c.mem.read<uint32_t>(info + 2) : 0, picture ? NSStringFromSize(picture.size).UTF8String : "none");
    giveControl(c, out, madeControl(c, w, Kind::Image, ^NSView *{
        if (!picture) return [[[B32CarbonPane alloc] initWithFrame:frame] autorelease];
        NSImageView *view = [[[(dontTrack ? NSImageView.class : B32CarbonIconView.class) alloc] initWithFrame:frame] autorelease];
        view.image = picture;
        view.imageScaling = c.mem.read<int16_t>(info) == 132 ? NSImageScaleProportionallyUpOrDown : NSImageScaleProportionallyDown;
        return view;
    }));
}
// OSStatus CreateRoundButtonControl(WindowRef, const Rect *, ControlRoundButtonSize, ControlButtonContentInfo *,
// ControlRef *): a round button with no picture.
B32_THUNK(_CreateRoundButtonControl) {
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr rect = c.args.ptr();
    NSRect frame = rect ? readRect(c, rect) : NSZeroRect;
    c.args.u32();
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    giveControl(c, out, madeControl(c, w, Kind::Button, ^NSView *{
        NSButton *button = [NSButton buttonWithTitle:@"" target:responder() action:@selector(fire:)];
        button.bezelStyle = NSBezelStyleCircular;
        button.frame = frame;
        return button;
    }));
}
// OSStatus SetMenuCommandMark(MenuRef, MenuCommand, UniChar mark): the items with that command, in the menu or (a null
// one) in every menu, checked when the mark is not 0 (Bug Defender).
B32_THUNK(_SetMenuCommandMark) {
    GuestAddr handle = c.args.ptr();
    uint32_t command = c.args.u32();
    uint16_t mark = uint16_t(c.args.u32());
    for (auto &[h, menu] : menus) {
        if (handle && h != handle) continue;
        for (NSMenuItem *item in menu->menu.itemArray)
            if (command && uint32_t(item.tag) == command) item.state = mark ? NSControlStateValueOn : NSControlStateValueOff;
    }
    c.ret(0);
}
// OSStatus HIImageViewCreate(CGImageRef, HIViewRef *), HIImageViewSetImage(HIViewRef, CGImageRef),
// HIImageViewSetScaleToFit(HIViewRef, Boolean), HIImageViewSetAlpha(HIViewRef, CGFloat), HIImageViewSetOpaque(HIViewRef,
// Boolean): an NSImageView with the image, scaled to the view unless told otherwise (HIImageViews.h). Ogre's
// configuration window has its logo in one from a nib (StuntPlayground).
namespace {
NSImageView *imageViewOf(CControl *control) {
    NSView *view = control ? (NSView *)control->view : nil;
    return [view isKindOfClass:NSImageView.class] ? (NSImageView *)view : nil;
}
void setImage(NSImageView *view, CGImageRef image) {
    if (image && CFGetTypeID(image) != CGImageGetTypeID()) image = nullptr;
    NSImage *made = image ? [[[NSImage alloc] initWithCGImage:image size:NSZeroSize] autorelease] : nil;
    runOnMainThread(^{ view.image = made; });
}
}  // namespace
B32_THUNK(_HIImageViewCreate) {
    auto image = (__bridge CGImageRef)bridge(c).toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    CControl *control = madeControl(c, nullptr, Kind::Image, ^NSView *{
        NSImageView *view = [[[NSImageView alloc] initWithFrame:NSZeroRect] autorelease];
        view.imageScaling = NSImageScaleAxesIndependently;
        return [view retain];
    });
    setImage(imageViewOf(control), image);
    giveControl(c, out, control);
}
// OSStatus HIWebViewCreate(HIViewRef *) and WebView *HIWebViewGetWebView(HIViewRef) (WebKit's HIWebView.h): a WebView as a view of
// a Carbon window, which the program puts in its window and loads through the WebView itself (Freeverse's registration window
// in Sim Stapler Arena).
B32_THUNK(_HIWebViewCreate) {
    GuestAddr out = c.args.ptr();
    dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_LAZY);
    Class cls = objc_getClass("WebView");
    if (!cls) {
        if (out) c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(-50));
    }
    giveControl(c, out, madeControl(c, nullptr, Kind::Pane, ^NSView *{ return [(NSView *)[cls alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)]; }));
}
B32_THUNK(_HIWebViewGetWebView) {
    CControl *control = controlOf(c.args.ptr());
    Class cls = objc_getClass("WebView");
    NSView *view = control ? (NSView *)control->view : nil;
    c.ret(cls && [view isKindOfClass:cls] ? bridge(c).toGuest(view) : 0);
}
B32_THUNK(_HIImageViewSetImage) {
    NSImageView *view = imageViewOf(controlOf(c.args.ptr()));
    if (view) setImage(view, (__bridge CGImageRef)bridge(c).toHost(c.args.ptr()));
    c.ret(view ? 0 : uint32_t(kControlNotFound));
}
B32_THUNK(_HIImageViewSetScaleToFit) {
    NSImageView *view = imageViewOf(controlOf(c.args.ptr()));
    bool fit = c.args.u32() & 0xff;
    runOnMainThread(^{
        view.imageScaling = fit ? NSImageScaleAxesIndependently : NSImageScaleNone;
        view.imageAlignment = fit ? NSImageAlignCenter : NSImageAlignTopLeft;
    });
    c.ret(view ? 0 : uint32_t(kControlNotFound));
}
B32_THUNK(_HIImageViewSetAlpha) {
    NSImageView *view = imageViewOf(controlOf(c.args.ptr()));
    CGFloat alpha = c.args.f32();
    runOnMainThread(^{ view.alphaValue = alpha; });
    c.ret(view ? 0 : uint32_t(kControlNotFound));
}
B32_THUNK(_HIImageViewSetOpaque) { c.ret(0); }
// OSStatus HIWindowSetContentBorderThickness(HIWindowRef, const HIContentBorderMetrics *) (Jetbot): accepted; it changes
// nothing drawn here.
B32_THUNK(_HIWindowSetContentBorderThickness) {
    c.args.ptr();
    c.args.ptr();
    c.ret(0);
}
// Boolean QDSwapPort(CGrafPtr new, CGrafPtr *old): the current port set, the one before given back; true when it
// changed (iXiangQi).
B32_THUNK(_QDSwapPort) {
    GuestAddr port = c.args.ptr(), old = c.args.ptr();
    GuestAddr before = currentPort;
    if (old) c.mem.write<uint32_t>(old, before);
    b32::appkit::setCurrentPort(c.rt, port);
    c.ret(port != before ? 1 : 0);
}
// OSStatus HIViewSetLayoutInfo(HIViewRef, const HILayoutInfo *), HIViewGetLayoutInfo(HIViewRef, HILayoutInfo *): how a view follows
// the view around it, or another, when that one's frame changes (HIView.h). HILayoutInfo is 84 bytes packed to 2: the version;
// the bindings of the top, left, bottom and right sides at 4, 14, 24 and 34, each { view or NULL, kind, offset }; the scales of
// x and y at 44 and 54, each { view, kind, ratio }; the positions in x and y at 64 and 74, each { view, kind, offset }. A
// bound side moves as the side it is bound to has moved. DiskCatalogMaker's lists fill its window so.
namespace {
constexpr uint32_t kLayoutInfoSize = 84;
std::unordered_map<GuestAddr, std::vector<uint8_t>> layoutInfos;  // by view, as the program gave them
struct LayoutPart {
    GuestAddr view;
    uint16_t kind;
    float amount;
};
LayoutPart layoutPart(const std::vector<uint8_t> &info, uint32_t at) {
    LayoutPart p;
    uint32_t bits;
    std::memcpy(&p.view, &info[at], 4), std::memcpy(&p.kind, &info[at + 4], 2), std::memcpy(&bits, &info[at + 6], 4);
    p.view = GuestMemory::inGuestOrder(p.view), p.kind = GuestMemory::inGuestOrder(p.kind), bits = GuestMemory::inGuestOrder(bits);
    std::memcpy(&p.amount, &bits, 4);
    return p;
}
}  // namespace
void layoutAfterResize(NSView *holder, NSSize old) {
    if (layoutInfos.empty() || NSEqualSizes(old, holder.bounds.size)) return;
    std::vector<std::pair<CControl *, NSRect>> followers;
    std::unordered_map<void *, NSRect> was;
    for (NSView *sub in holder.subviews) {
        was[(void *)sub] = sub.frame;
        auto it = controlByView.find((void *)sub);
        if (it != controlByView.end() && layoutInfos.count(it->second->handle)) followers.push_back({it->second, sub.frame});
    }
    const NSRect before = NSMakeRect(0, 0, old.width, old.height), now = holder.bounds;
    // Twice, as a view may follow one that comes after it.
    for (int pass = 0; pass < 2; pass++)
        for (auto &[control, from] : followers) {
            auto info = layoutInfos.find(control->handle);
            if (info == layoutInfos.end()) continue;
            // The frame of what a part names, as it was and as it is: a view beside this one, or the view around it.
            auto frames = [&](const LayoutPart &p) {
                CControl *other = p.view ? controlOf(p.view) : nullptr;
                if (other) if (auto it = was.find((void *)other->view); it != was.end()) return std::pair{it->second, ((NSView *)other->view).frame};
                return std::pair{before, now};
            };
            auto axis = [&](uint32_t least, uint32_t most, uint32_t scale, uint32_t position, bool x) {
                auto lo = [&](NSRect f) { return x ? NSMinX(f) : NSMinY(f); };
                auto hi = [&](NSRect f) { return x ? NSMaxX(f) : NSMaxY(f); };
                CGFloat a = lo(from), b = hi(from);
                const CGFloat length = b - a;
                auto moved = [&](const LayoutPart &p) {
                    auto [then, after] = frames(p);
                    return p.kind == 1 ? lo(after) - lo(then) : p.kind == 2 ? hi(after) - hi(then) : 0;
                };
                const LayoutPart first = layoutPart(info->second, least), second = layoutPart(info->second, most);
                if (first.kind) a += moved(first);
                if (second.kind) b += moved(second);
                if (first.kind && !second.kind) b = a + length;
                if (second.kind && !first.kind) a = b - length;
                if (const LayoutPart p = layoutPart(info->second, scale); p.amount > 0) {
                    const NSRect after = frames(p).second;
                    b = a + (hi(after) - lo(after)) * p.amount;
                }
                if (const LayoutPart p = layoutPart(info->second, position); p.kind) {
                    const NSRect after = frames(p).second;
                    const CGFloat size = b - a;
                    a = p.kind == 1 ? (lo(after) + hi(after) - size) / 2 + p.amount : p.kind == 2 ? lo(after) + p.amount : hi(after) - size - p.amount;
                    b = a + size;
                }
                return std::pair{a, std::max<CGFloat>(b - a, 0)};
            };
            const auto [left, width] = axis(14, 34, 44, 64, true);
            const auto [top, height] = axis(4, 24, 54, 74, false);
            ((NSView *)control->view).frame = NSMakeRect(left, top, width, height);
        }
    for (auto &[control, from] : followers)
        if (controls.count(control->handle)) sendControlBoundsChanged(control, from, ((NSView *)control->view).frame);
}
B32_THUNK(_HIViewSetLayoutInfo) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr info = c.args.ptr();
    if (!control) return c.ret(uint32_t(kControlNotFound));
    if (!info) return c.ret(uint32_t(-50));
    std::vector<uint8_t> &kept = layoutInfos[control->handle];
    kept.resize(kLayoutInfoSize);
    std::memcpy(kept.data(), c.mem.ptr<uint8_t>(info), kLayoutInfoSize);
    c.ret(0);
}
B32_THUNK(_HIViewGetLayoutInfo) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!control) return c.ret(uint32_t(kControlNotFound));
    auto it = layoutInfos.find(control->handle);
    // The version stays the caller's, the rest is what was set, or nothing bound.
    const uint32_t version = out ? c.mem.read<uint32_t>(out) : 0;
    if (out) {
        std::vector<uint8_t> none(kLayoutInfoSize, 0);
        c.mem.copyIn(out, it == layoutInfos.end() ? none.data() : it->second.data(), kLayoutInfoSize);
        c.mem.write<uint32_t>(out, version);
    }
    c.ret(0);
}
// Boolean IsValidControlHandle(ControlRef)
B32_THUNK(_IsValidControlHandle) { c.ret(controlOf(c.args.ptr()) ? 1 : 0); }
// ControlRef FindControlUnderMouse(Point, WindowRef, ControlPartCode *): the frontmost control of the window under
// the point (window-local), part 0 when none.
B32_THUNK(_FindControlUnderMouse) {
    uint32_t point = c.args.u32();
    CWindow *w = windowOf(c.args.ptr());
    GuestAddr part = c.args.ptr();
    if (part) c.mem.write<int16_t>(part, 0);
    if (!w) return c.ret(0);
    int16_t v, h;
    b32::appkit::splitPoint(point, v, h);
    NSPoint p = NSMakePoint(h, v);
    // The innermost view in front there. The newest control with the point, as below, is another one where views lie in views (Beyond Compare's toolbar buttons did not press).
    if (w->compositing) {
        __block NSView *hit = nil;
        runOnMainThread(^{ hit = deepestControlView(w->content, p); });
        if (auto it = hit && hit != w->content ? controlByView.find((void *)hit) : controlByView.end(); it != controlByView.end()) {
            if (part) c.mem.write<int16_t>(part, 1);
            return c.ret(it->second->handle);
        }
    }
    for (auto it = w->controls.rbegin(); it != w->controls.rend(); ++it) {
        NSView *view = (*it)->view;
        __block bool inside = false, shown = false;
        runOnMainThread(^{
            shown = !view.hiddenOrHasHiddenAncestor && view.window;
            inside = shown && NSPointInRect([w->content convertPoint:p toView:view.superview], view.frame);
        });
        if (inside) {
            if (part) c.mem.write<int16_t>(part, 1);
            return c.ret((*it)->handle);
        }
    }
    c.ret(0);
}
// OSStatus PMSetOrientation(PMPageFormat, PMOrientation, Boolean lock): nothing is printed here.
B32_THUNK(_PMSetOrientation) { c.ret(0); }

namespace {
// A process's ProcessSerialNumber as the events carry it: {0, its pid}.
void setProcessParam(GuestAddr event, pid_t pid) {
    const uint32_t psn[2] = {GuestMemory::inGuestOrder(uint32_t(0)), GuestMemory::inGuestOrder(uint32_t(pid))};
    setParamBytes(event, 'psn ', psn, sizeof psn);  // kEventParamProcessID, typeProcessSerialNumber
}
}  // namespace

namespace b32::appkit {
// An application the program opened (LSOpenFromRefSpec), followed as Carbon followed it for the program:
// kEventAppLaunchNotification (class 'appl', kind 4) once it has started and kEventAppTerminated (6) when it quits,
// each with its process in kEventParamProcessID, to the application's handlers. While it runs this process has no
// Dock icon of its own (a launcher left to wait shows one icon, the game's), and gets it back when it quits. Subway
// Scramble's DRM wrapper handles both events, and with neither it stayed open, a second Dock icon, after the game
// had quit (8 December 2026).
void followOpenedApplication(pid_t pid) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Runtime &rt = runtime();
        GuestAddr launched = makeEvent(rt, 'appl', 4);
        setProcessParam(launched, pid);
        setParam<int32_t>(launched, 'err ', 0);    // kEventParamLaunchErr
        setParam<uint32_t>(launched, 'lref', 0);   // kEventParamLaunchRefCon
        if (applicationTarget) dispatchTo(launched, applicationTarget);
        releaseEvent(rt, launched);
        NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
        dispatch_source_t exit = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, uintptr_t(pid), DISPATCH_PROC_EXIT,
                                                        dispatch_get_main_queue());
        dispatch_source_set_event_handler(exit, ^{
            dispatch_source_cancel(exit);
            dispatch_release(exit);
            NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
            Runtime &rt = runtime();
            GuestAddr ended = makeEvent(rt, 'appl', 6);
            setProcessParam(ended, pid);
            if (applicationTarget) dispatchTo(ended, applicationTarget);
            releaseEvent(rt, ended);
            log("the application this one opened (pid %d) has quit: kEventAppTerminated sent", int(pid));
        });
        dispatch_resume(exit);
    });
}
}  // namespace b32::appkit

// --- calls applications make to menus, controls and windows ------------------------------------

namespace {
// The menu bar as one menu, whose items' submenus are the menus: SetRootMenu's, or else one made of the bar as it is.
GuestAddr rootMenuHandle(Call &c) {
    if (menuOf(rootMenu)) return rootMenu;
    auto *root = new CMenu;
    root->menu = [[NSMenu alloc] initWithTitle:@""];
    root->menu.autoenablesItems = NO;
    root->handle = newHandle(c);
    menus[root->handle] = root;
    for (GuestAddr handle : menuBar)
        if (CMenu *menu = menuOf(handle)) {
            NSMenuItem *item = [[[NSMenuItem alloc] initWithTitle:menu->menu.title ?: @"" action:nil keyEquivalent:@""] autorelease];
            [root->menu addItem:item];
            setHierarchical(item, menu);
        }
    return rootMenu = root->handle;
}
}  // namespace
// MenuRef AcquireRootMenu(void).
B32_THUNK(_AcquireRootMenu) {
    ensureCarbonApplication();
    c.ret(rootMenuHandle(c));
}
// OSStatus CreateMenuBarFromNib(IBNibRef, CFStringRef name, Handle *): a bar as GetNewMBar's, a count and the menus.
B32_THUNK(_CreateMenuBarFromNib) {
    ensureCarbonApplication();
    NSXMLDocument *doc = nibs[c.args.ptr()];
    NSString *name = object(c);
    GuestAddr out = c.args.ptr();
    NSXMLElement *e = namedObject(doc, name);
    if (out) c.mem.write<uint32_t>(out, 0);
    if (!e) return c.ret(uint32_t(kBadNib));
    appTarget(c);
    CMenu *bar = buildMenu(c, doc, e);
    std::vector<GuestAddr> list;
    for (NSMenuItem *item in bar->menu.itemArray)
        if (GuestAddr handle = hierarchicalOf(item)) list.push_back(handle);
    GuestAddr block = c.heap.calloc(1, 4 + uint32_t(list.size()) * 4), handle = newHandle(c);
    c.mem.write<uint32_t>(block, uint32_t(list.size()));
    for (size_t i = 0; i < list.size(); i++) c.mem.write<uint32_t>(block + 4 + uint32_t(i) * 4, list[i]);
    c.mem.write<uint32_t>(handle, block);
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
B32_THUNK(_IsValidMenu) { c.ret(menuOf(c.args.ptr()) ? 1 : 0); }
// OSStatus CopyMenuTitleAsCFString(MenuRef, CFStringRef *).
B32_THUNK(_CopyMenuTitleAsCFString) {
    CMenu *menu = menuOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, menu ? bridge(c).toGuest([(menu->menu.title ?: @"") copy]) : 0);
    c.ret(menu ? 0 : uint32_t(-5623));  // menuInvalidErr
}
B32_THUNK(_SetMenuTitleIcon) { c.ret(0); }
B32_THUNK(_CancelMenuTracking) { c.ret(0); }
// OSErr GetMenuItemHierarchicalID(MenuRef, MenuItemIndex, MenuID *): 0 for an item with no submenu.
B32_THUNK(_GetMenuItemHierarchicalID) {
    NSMenuItem *item = itemArg(c);
    GuestAddr out = c.args.ptr(), sub = hierarchicalOf(item);
    int16_t id = 0;
    for (auto &[known, handle] : menusById)
        if (sub && handle == sub) id = int16_t(known);
    if (out) c.mem.write<int16_t>(out, id);
    c.ret(item ? 0 : uint32_t(-5604));
}
// OSStatus GetMenuItemCommandKey(MenuRef, MenuItemIndex, Boolean virtualKey, UInt16 *): the key's character, a capital.
B32_THUNK(_GetMenuItemCommandKey) {
    NSMenuItem *item = itemArg(c);
    bool virtualKey = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    NSString *key = item.keyEquivalent.uppercaseString;
    if (out) c.mem.write<uint16_t>(out, !virtualKey && key.length && [key characterAtIndex:0] < 0x80 ? [key characterAtIndex:0] : 0);
    c.ret(item ? 0 : uint32_t(-5604));
}
B32_THUNK(_GetMenuItemKeyGlyph) {
    NSMenuItem *item = itemArg(c);
    if (GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, 0);
    c.ret(item ? 0 : uint32_t(-5604));
}

// OSErr GetSuperControl(ControlRef, ControlRef *): the control around it in a compositing window, and in any window whose root
// control the program has asked for (SpeakToMe checks a click against the bounds of each control around the one clicked).
// Elsewhere the controls of a window are one flat list, so none has one above it, errNoRootControl (-30586).
B32_THUNK(_GetSuperControl) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr(), found = 0;
    if (control && control->window && (control->window->compositing || rootViews.count(control->window->handle)) && control->view) {
        NSView *view = control->view, *content = control->window->content;
        __block NSView *above = nil;
        runOnMainThread(^{
            for (above = view.superview; above && above != content && !controlByView.count((void *)above);) above = above.superview;
        });
        if (above && above == content) found = rootViewOf(c, control->window)->handle;
        else if (above) found = controlByView[(void *)above]->handle;
    }
    if (out) c.mem.write<uint32_t>(out, found);
    c.ret(found ? 0 : uint32_t(-30586));
}
// OSStatus GetControlKind(ControlRef, ControlKind *): { signature 'appl', kind }, the kinds of ControlDefinitions.h
// and HIView.h.
B32_THUNK(_GetControlKind) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    uint32_t kind = 0;
    if (control) switch (control->kind) {
        case Kind::Button: kind = 'push'; break;
        case Kind::CheckBox: kind = 'cbox'; break;
        case Kind::StaticText: kind = 'stxt'; break;
        case Kind::EditText: kind = 'eutx'; break;
        case Kind::Popup: kind = 'popb'; break;
        case Kind::Box: kind = 'tgrp'; break;
        case Kind::Separator: kind = 'sepa'; break;
        case Kind::Bar: kind = 'prgb'; break;
        case Kind::Arrows: kind = 'larr'; break;
        case Kind::Pane: kind = 'upan'; break;
        case Kind::Image: kind = 'imag'; break;
        case Kind::RadioGroup: kind = 'rgrp'; break;
        case Kind::Slider: kind = 'sldr'; break;
        case Kind::Tabs: kind = 'tabs'; break;
        }
    if (out) c.mem.write<uint32_t>(out, control ? 'appl' : 0), c.mem.write<uint32_t>(out + 4, kind);
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
B32_THUNK(_SetControlColorProc) { c.ret(0); }
B32_THUNK(_SetUpControlBackground) { c.ret(0); }
// OSStatus HIViewSetID(HIViewRef, HIViewID), the ID by value, and HIViewGetID(HIViewRef, HIViewID *).
B32_THUNK(_HIViewSetID) {
    CControl *control = controlOf(c.args.ptr());
    uint32_t signature = c.args.u32();
    int32_t identifier = c.args.i32();
    if (control) control->signature = signature, control->identifier = identifier;
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
B32_THUNK(_HIViewGetID) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (control && out) c.mem.write<uint32_t>(out, control->signature), c.mem.write<int32_t>(out + 4, control->identifier);
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
// OSStatus HIViewSetEnabled(HIViewRef, Boolean) and Boolean HIViewIsEnabled(HIViewRef, void *reserved).
B32_THUNK(_HIViewSetEnabled) {
    GuestAddr handle = c.args.ptr();
    bool enabled = c.args.u32() & 0xff;
    c.ret(uint32_t(c.cpu.call(c.rt.thunks().stubFor(enabled ? "_ActivateControl" : "_DeactivateControl"), {handle})));
}
B32_THUNK(_HIViewIsEnabled) { thunk__IsControlActive(c); }
// OSStatus HIViewPlaceInSuperviewAt(HIViewRef, float x, float y): the origin from the superview's top left.
B32_THUNK(_HIViewPlaceInSuperviewAt) {
    CControl *control = controlOf(c.args.ptr());
    double x = c.args.f32(), y = c.args.f32();
    if (control) runOnMainThread(^{
        NSView *view = (NSView *)control->view, *above = view.superview;
        double top = !above || above.flipped ? y : above.bounds.size.height - y - view.frame.size.height;
        changeAndDraw(control, ^{ view.frameOrigin = NSMakePoint(x, top); });
    });
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
// CFIndex HIViewCountSubviews(HIViewRef): the window's controls for its content view, else 0.
namespace {
// The controls right inside a view, the one in front first, as HIViewGetFirstSubview and HIViewGetNextView go through them.
std::vector<GuestAddr> subviewsOf(CControl *control) {
    __block std::vector<GuestAddr> found;
    NSView *view = control ? (NSView *)control->view : nil;
    runOnMainThread(^{
        for (NSView *sub in view.subviews.reverseObjectEnumerator)
            if (auto it = controlByView.find((void *)sub); it != controlByView.end()) found.push_back(it->second->handle);
    });
    // A radio group's are by number, as its value is a button's index.
    if (control && control->kind == Kind::RadioGroup) std::reverse(found.begin(), found.end());
    return found;
}
}  // namespace
B32_THUNK(_HIViewCountSubviews) { c.ret(uint32_t(subviewsOf(controlOf(c.args.ptr())).size())); }
// OSStatus HIViewGetIndexedSubview(HIViewRef, CFIndex from 1, HIViewRef *) (Beyond Compare).
B32_THUNK(_HIViewGetIndexedSubview) {
    const std::vector<GuestAddr> views = subviewsOf(controlOf(c.args.ptr()));
    const uint32_t index = c.args.u32();
    const GuestAddr out = c.args.ptr();
    if (index < 1 || index > views.size()) return c.ret(uint32_t(kControlNotFound));
    if (out) c.mem.write<uint32_t>(out, views[index - 1]);
    c.ret(0);
}
// Boolean HIWindowIsDocumentModalTarget(WindowRef, WindowRef *owner): whether the window has a sheet.
B32_THUNK(_HIWindowIsDocumentModalTarget) {
    c.args.ptr();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_HIComboBoxIsListVisible) { c.ret(0); }
// The accessibility of the program's views (AXUIElement.h, HIAccessibility.h): nothing asks the guest for it, so its notices go nowhere and there are no elements (Lazarus sends one
// for each toolbar button pressed: Beyond Compare).
B32_THUNK(_AXNotificationHIObjectNotify) {}
B32_THUNK(_AXUIElementCreateWithHIObjectAndIdentifier) { c.ret(0); }
B32_THUNK(_AXUIElementGetIdentifier) {
    c.args.ptr();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<uint64_t>(out, 0);
}
B32_THUNK(_AXUIElementCopyAttributeValue) {
    c.args.ptr(), c.args.ptr();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(-25200));  // kAXErrorFailure
}
B32_THUNK(_AXValueCreate) { c.ret(0); }
B32_THUNK(_HIComboBoxSetListVisible) { c.ret(0); }
// OSStatus QDDisplayWaitCursor(Boolean forceWaitCursor): the pointer stays as it is.
B32_THUNK(_QDDisplayWaitCursor) { c.ret(0); }
// Of a printer, there being none: not the default, not remote, idle (3). The print settings and the session accept what is set.
B32_THUNK(_PMPrinterIsDefault) { c.ret(0); }
B32_THUNK(_PMPrinterIsRemote) {
    c.args.ptr();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_PMPrinterGetState) {
    c.args.ptr();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<uint16_t>(out, 3);
    c.ret(0);
}
B32_THUNK(_PMSetCollate) { c.ret(0); }
B32_THUNK(_PMSessionUseSheets) { c.ret(0); }
B32_THUNK(_PMSessionSetCurrentPMPrinter) { c.ret(0); }
// OSStatus HIViewGetOptimalBounds(HIViewRef, HIRect *, float *baseline): the size the view has.
B32_THUNK(_HIViewGetOptimalBounds) {
    CControl *control = controlOf(c.args.ptr());
    GuestAddr out = c.args.ptr(), baseline = c.args.ptr();
    if (control && out) {
        NSSize size = ((NSView *)control->view).frame.size;
        const float values[] = {0, 0, float(size.width), float(size.height)};
        c.mem.writeArray<float>(out, values, 4);
    }
    if (baseline) c.mem.write<float>(baseline, 0);
    c.ret(control ? 0 : uint32_t(kControlNotFound));
}
B32_THUNK(_HIObjectSetAuxiliaryAccessibilityAttribute) { c.ret(0); }

B32_THUNK(_SetWindowClass) { thunk__HIWindowChangeClass(c); }
B32_THUNK(_ChangeWindowGroupAttributes) { c.ret(0); }
// OSStatus GetWindowGroupLevelOfType(WindowGroupRef, UInt32 type, CGWindowLevel *): the normal level (0).
B32_THUNK(_GetWindowGroupLevelOfType) {
    c.args.ptr(), c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, 0);
    c.ret(0);
}
// Boolean IsWindowCollapsable(WindowRef): whether it has a minimize button.
B32_THUNK(_IsWindowCollapsable) {
    CWindow *w = windowOf(c.args.ptr());
    c.ret(w && (w->window.styleMask & NSWindowStyleMaskMiniaturizable) ? 1 : 0);
}
// Drawers (MacWindows.h): a drawer is a window beside its parent here, moved with it, at the edge the program prefers (1 top, 2 left, 4 bottom,
// 8 right, 0 the default). A drawer at a side is as high as its parent, less the offsets at its ends (JES Extensifier's settings).
namespace {
struct Drawer {
    GuestAddr parent = 0;
    uint32_t preferred = 0, edge = 0;
    float leading = 0, trailing = 0;
};
std::unordered_map<GuestAddr, Drawer> drawers;
constexpr uint32_t kDrawerOpen = 2, kDrawerClosed = 4;
void openDrawer(Call &c, GuestAddr handle, uint32_t edge) {
    CWindow *w = windowOf(handle);
    if (!w) return c.ret(uint32_t(-5600));  // errInvalidWindowRef
    Drawer &d = drawers[handle];
    CWindow *parent = windowOf(d.parent);
    d.edge = edge ? edge : d.preferred ? d.preferred : 8;
    if (parent) runOnMainThread(^{
            const NSRect p = parent->window.frame, content = [parent->window contentRectForFrameRect:p];
            NSRect f = w->window.frame;
            if (d.edge & (2 | 8)) {
                f.size.height = std::max<CGFloat>(40, content.size.height - d.leading - d.trailing);
                f.origin = NSMakePoint(d.edge & 2 ? NSMinX(p) - f.size.width : NSMaxX(p), NSMaxY(content) - d.leading - f.size.height);
            } else {
                f.size.width = std::max<CGFloat>(40, p.size.width - d.leading - d.trailing);
                f.origin = NSMakePoint(NSMinX(p) + d.leading, d.edge & 1 ? NSMaxY(p) : NSMinY(p) - f.size.height);
            }
            [w->window setFrame:f display:NO];
        });
    showWindowNow(c, w);
    if (parent) runOnMainThread(^{ [parent->window addChildWindow:w->window ordered:NSWindowAbove]; });
    c.ret(0);
}
void closeDrawer(Call &c, GuestAddr handle) {
    CWindow *w = windowOf(handle);
    if (!w) return c.ret(uint32_t(-5600));
    runOnMainThread(^{ [w->window.parentWindow removeChildWindow:w->window]; });
    hideWindowNow(c, w);
    c.ret(0);
}
bool drawerIsOpen(GuestAddr handle) {
    CWindow *w = windowOf(handle);
    return w && w->window.visible;
}
}  // namespace
B32_THUNK(_SetDrawerParent) {
    const GuestAddr drawer = c.args.ptr();
    drawers[drawer].parent = c.args.ptr();
    c.ret(0);
}
B32_THUNK(_GetDrawerParent) { c.ret(drawers[c.args.ptr()].parent); }
B32_THUNK(_SetDrawerPreferredEdge) {
    const GuestAddr drawer = c.args.ptr();
    drawers[drawer].preferred = c.args.u32();
    c.ret(0);
}
B32_THUNK(_GetDrawerPreferredEdge) { c.ret(drawers[c.args.ptr()].preferred); }
B32_THUNK(_GetDrawerCurrentEdge) { c.ret(drawers[c.args.ptr()].edge); }
B32_THUNK(_SetDrawerOffsets) {
    Drawer &d = drawers[c.args.ptr()];
    d.leading = std::max(0.0f, c.args.f32()), d.trailing = std::max(0.0f, c.args.f32());
    c.ret(0);
}
B32_THUNK(_GetDrawerOffsets) {
    const Drawer &d = drawers[c.args.ptr()];
    for (float value : {d.leading, d.trailing})
        if (const GuestAddr out = c.args.ptr()) c.mem.write<float>(out, value);
    c.ret(0);
}
B32_THUNK(_GetDrawerState) { c.ret(drawerIsOpen(c.args.ptr()) ? kDrawerOpen : kDrawerClosed); }
// OSStatus OpenDrawer(WindowRef, OptionBits edge, Boolean async), CloseDrawer(WindowRef, Boolean async), ToggleDrawer(WindowRef)
B32_THUNK(_OpenDrawer) {
    const GuestAddr drawer = c.args.ptr();
    openDrawer(c, drawer, c.args.u32());
}
B32_THUNK(_CloseDrawer) { closeDrawer(c, c.args.ptr()); }
B32_THUNK(_ToggleDrawer) {
    const GuestAddr drawer = c.args.ptr();
    if (drawerIsOpen(drawer)) closeDrawer(c, drawer);
    else openDrawer(c, drawer, 0);
}
// OSStatus FlushSpecificEventsFromQueue(EventQueueRef, EventComparatorUPP, void *): no event waits in a queue here.
B32_THUNK(_FlushSpecificEventsFromQueue) { c.ret(0); }
// EventRef FindSpecificEventInQueue(EventQueueRef, EventComparatorUPP, void *): none, as above. Qt 4's Cocoa builds look
// for the next key event so at each key press (3D Converter's name field).
B32_THUNK(_FindSpecificEventInQueue) { c.ret(0); }

// --- what the Drag Manager needs of the windows and controls (drag.mm) ---------------------------------------------
GuestAddr b32::appkit::dragWindowAt(double h, double v) {
    __block GuestAddr found = 0;
    runOnMainThread(^{
        const NSPoint at = guestToCocoa(h, v);
        for (NSWindow *ns in NSApp.orderedWindows) {
            if (!ns.visible || !NSPointInRect(at, ns.frame)) continue;
            for (auto &[handle, w] : windows)
                if (w->window == ns) found = handle;
            if (found) return;
        }
    });
    return found;
}
NSArray<NSWindow *> *b32::appkit::dragHostWindows(GuestAddr window) {
    NSMutableArray<NSWindow *> *list = [NSMutableArray array];
    for (auto &[handle, w] : windows)
        if ((!window || handle == window) && w->window) [list addObject:w->window];
    return list;
}
GuestAddr b32::appkit::dragControlAt(GuestAddr window, double h, double v, const std::set<GuestAddr> &among) {
    CWindow *w = among.empty() ? nullptr : windowOf(window);
    if (!w) return 0;
    __block GuestAddr found = 0;
    const std::set<GuestAddr> *wanted = &among;
    runOnMainThread(^{
        const NSPoint at = [w->window convertPointFromScreen:guestToCocoa(h, v)];
        NSView *top = w->window.contentView.superview ?: w->window.contentView;
        // The control in front whose view has the point, looked for from the views in front to the ones behind.
        NSMutableArray<NSView *> *views = [NSMutableArray arrayWithObject:top];
        while (views.count) {
            NSView *view = [[views.lastObject retain] autorelease];
            [views removeLastObject];
            if (view.hidden || !NSPointInRect([view convertPoint:at fromView:nil], view.bounds)) continue;
            if (auto it = controlByView.find(view); it != controlByView.end() && wanted->count(it->second->handle)) found = it->second->handle;
            [views removeAllObjects];
            [views addObjectsFromArray:view.subviews];  // the last is in front
            if (!views.count) return;
        }
    });
    return found;
}
GuestAddr b32::appkit::dragControlWindow(GuestAddr control) {
    CControl *found = controlOf(control);
    return found && found->window ? found->window->handle : 0;
}
int32_t b32::appkit::sendDragToControl(uint32_t kind, GuestAddr handle, GuestAddr drag, bool &accepts) {
    CControl *control = controlOf(handle);
    if (!control || !control->target) return kEventNotHandled;
    Runtime &rt = runtime();
    GuestAddr event = makeEvent(rt, kClassControl, kind);
    setParam<uint32_t>(event, kDirectObject, handle);
    setParam<uint32_t>(event, 'drag', drag);
    const int32_t result = dispatchTo(event, control->target, false);
    if (auto &bytes = events[event]->params['cldg']; kind == 18) accepts = result == 0 && !bytes.empty() && bytes[0];
    releaseEvent(rt, event);
    return result;
}
NSPoint b32::appkit::dragPointer() { return globalMouse(); }
NSPoint b32::appkit::dragPoint(NSPoint cocoa) { return quartzToGuest(NSMakePoint(cocoa.x, screenTop() - cocoa.y)); }
NSPoint b32::appkit::dragScreenPoint(NSPoint guest) { return guestToCocoa(guest.x, guest.y); }
bool b32::appkit::dragButtonDown() {
    double x, y;
    bool down = false;
    return b32::appkit::scriptedPointer(x, y, down) ? down : bool(NSEvent.pressedMouseButtons & 1);
}
uint32_t b32::appkit::dragModifiers() { return carbonModifiers(NSEvent.modifierFlags); }
