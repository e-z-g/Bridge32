// GLUT, Apple's GLUT.framework as an i386 program calls it, on AppKit and NSOpenGLContext: windows (and subwindows)
// with an OpenGL context each, their callbacks, menus, timers, game mode, and glutMainLoop, which runs on the guest's
// main thread (the host's), takes AppKit's events itself, and hands them to the callbacks there. The shapes, the
// teapot and the bitmap and stroke fonts are freeglut 2.8.0's (external/freeglut, MIT license), drawn with the host's
// OpenGL into the current context. The constants are those of the 10.6 SDK's GLUT/glut.h. Written for International
// Snooker 2012, then made whole for the programs that called more (kiki, Crack Attack, Snood 4, Plasma Pong,
// FallingUp), so High Sierra's GLUT is not needed. A program that ships its own GLUT (Super Hexagon's) runs that one as
// guest code instead. GLE's tubes and the sphere-map calls of Apple's framework are not here: no program calls them.

#include "Carbon.h"

#include "core/Log.h"
#include "core/Runtime.h"

#import <AppKit/AppKit.h>
#include <objc/runtime.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>

#include "external/freeglut/b32/GL/freeglut.h"

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <climits>
#include <unistd.h>
#include <deque>
#include <map>
#include <mutex>
#include <string>
#include <vector>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

using namespace b32;

namespace b32::gl {
// core/gl/opengl.mm: the frame counter and B32_GL_SNAPSHOT, at each present.
void snapshotPresented();
// core/gl/retina.mm: a bitmap drawn on the screen, which has no scale, drops the program to scale 1.
void screenPixelsDrawn(const char *why);
}  // namespace b32::gl

@class B32GlutView;

namespace {
// glut.h
constexpr uint32_t kIndex = 1, kDouble = 2, kAccum = 4, kAlpha = 8, kDepth = 16, kStencil = 32, kMultisample = 128,
                   kStereo = 256;
constexpr int32_t kLeftButton = 0, kMiddleButton = 1, kRightButton = 2, kDown = 0, kUp = 1;
constexpr int32_t kKeyF1 = 1, kKeyLeft = 100, kKeyUp = 101, kKeyRight = 102, kKeyDown = 103, kKeyPageUp = 104,
                  kKeyPageDown = 105, kKeyHome = 106, kKeyEnd = 107, kKeyInsert = 108;
constexpr int32_t kActiveShift = 1, kActiveCtrl = 2, kActiveAlt = 4;
constexpr int32_t kLeft = 0, kEntered = 1, kMenuNotInUse = 0, kMenuInUse = 1, kNotVisible = 0, kVisible = 1,
                  kHidden = 0, kFullyRetained = 1;
constexpr int32_t kKeyRepeatOff = 0, kKeyRepeatOn = 1, kKeyRepeatDefault = 2;
constexpr int32_t kCursorNone = 101, kCursorInherit = 100;

struct Callbacks {
    GuestAddr display = 0, reshape = 0, keyboard = 0, keyboardUp = 0, special = 0, specialUp = 0, mouse = 0,
              motion = 0, passiveMotion = 0, entry = 0, visibility = 0, windowStatus = 0, wmClose = 0, joystick = 0;
};

struct Window {
    int id = 0, parent = 0;
    NSWindow *window = nil;  // the top-level window (a subwindow's is its parent's)
    B32GlutView *view = nil;
    NSOpenGLContext *context = nil;
    uint32_t mode = 0;
    Callbacks cb;
    bool redisplay = true, reshapePending = true, statusPending = true, gameMode = false, ignoreKeyRepeat = false;
    int cursor = 0;  // GLUT_CURSOR_RIGHT_ARROW
    bool bestResolution = false;  // as the view last answered: core/gl/retina.mm drops every surface to scale 1 at once
    int menus[3] = {0, 0, 0};  // the menu attached to each button
};
std::map<int, Window> windows;
int current = 0, nextWindow = 1;

struct Menu {
    GuestAddr func = 0;
    struct Item {
        std::string label;
        int value = 0, submenu = 0;
    };
    std::vector<Item> items;
};
std::map<int, Menu> menus;
int currentMenu = 0, nextMenu = 1;

GuestAddr idle = 0, menuStatus = 0, menuState = 0;
struct Timer {
    double when;
    GuestAddr fn;
    uint32_t value;
};
std::vector<Timer> timers;
uint32_t displayMode = kDouble | kDepth;
int requestedX = -1, requestedY = -1, requestedWidth = 300, requestedHeight = 300;
int keyRepeat = kKeyRepeatDefault;
int32_t modifiers = 0;  // as glutGetModifiers answers, for the event being handed over
double startTime = 0;
std::string gameModeString;
int gameModeWidth = 0, gameModeHeight = 0, gameModeDepth = 32, gameModeRate = 60;
bool cursorHidden = false;
std::vector<int> hiddenForGameMode;  // windows put away while game mode runs in a window

Window *find(int id) {
    auto it = windows.find(id);
    return it == windows.end() ? nullptr : &it->second;
}
Window *cur() { return find(current); }

// An event as the callbacks take it, queued on the main thread by the views and handed over by the main loop.
struct Event {
    enum Kind { Key, KeyUp, Special, SpecialUp, Mouse, Motion, PassiveMotion, Reshape, Entry, Status, MenuStatus,
                MenuSelect, Close } kind;
    int win = 0;
    int32_t a = 0, b = 0, x = 0, y = 0, modifiers = 0;
};
std::mutex queueLock;
std::deque<Event> queue;
void push(Event e) {
    std::lock_guard guard(queueLock);
    queue.push_back(e);
}

int32_t glutModifiers(NSEventModifierFlags flags) {
    return (flags & NSEventModifierFlagShift ? kActiveShift : 0) | (flags & NSEventModifierFlagControl ? kActiveCtrl : 0) |
           (flags & NSEventModifierFlagOption ? kActiveAlt : 0);
}
// AppKit's function-key characters as GLUT's special keys; 0 for an ordinary character.
int32_t specialKey(unichar ch) {
    if (ch >= NSF1FunctionKey && ch <= NSF12FunctionKey) return kKeyF1 + (ch - NSF1FunctionKey);
    switch (ch) {
    case NSLeftArrowFunctionKey: return kKeyLeft;
    case NSUpArrowFunctionKey: return kKeyUp;
    case NSRightArrowFunctionKey: return kKeyRight;
    case NSDownArrowFunctionKey: return kKeyDown;
    case NSPageUpFunctionKey: return kKeyPageUp;
    case NSPageDownFunctionKey: return kKeyPageDown;
    case NSHomeFunctionKey: return kKeyHome;
    case NSEndFunctionKey: return kKeyEnd;
    case NSInsertFunctionKey: return kKeyInsert;
    default: return 0;
    }
}

NSCursor *cursorFor(int cursor) {
    switch (cursor) {
    case 2: return NSCursor.pointingHandCursor;      // GLUT_CURSOR_INFO
    case 3: return NSCursor.disappearingItemCursor;  // GLUT_CURSOR_DESTROY
    case 8: return NSCursor.IBeamCursor;             // GLUT_CURSOR_TEXT
    case 9: case 102: return NSCursor.crosshairCursor;  // GLUT_CURSOR_CROSSHAIR, GLUT_CURSOR_FULL_CROSSHAIR
    case 10: case 12: case 13: return NSCursor.resizeUpDownCursor;
    case 11: case 14: case 15: return NSCursor.resizeLeftRightCursor;
    default: return NSCursor.arrowCursor;
    }
}
}  // namespace

// A menu item chosen from a menu attached to a button: its menu and value, handed to the menu's callback.
@interface B32GlutMenuTarget : NSObject
@end
@implementation B32GlutMenuTarget
- (void)choose:(NSMenuItem *)item {
    Event e;
    e.kind = Event::MenuSelect, e.a = int32_t([item.representedObject intValue]), e.b = int32_t(item.tag);
    push(e);
}
@end

namespace {
B32GlutMenuTarget *menuTarget() {
    static B32GlutMenuTarget *target = [[B32GlutMenuTarget alloc] init];
    return target;
}
NSMenu *buildMenu(int id, int depth = 0) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    auto it = menus.find(id);
    if (it == menus.end() || depth > 8) return menu;
    for (const Menu::Item &item : it->second.items) {
        NSMenuItem *entry = [[NSMenuItem alloc] initWithTitle:@(item.label.c_str()) action:nil keyEquivalent:@""];
        if (item.submenu) {
            entry.submenu = buildMenu(item.submenu, depth + 1);
        } else {
            entry.target = menuTarget();
            entry.action = @selector(choose:);
            entry.tag = item.value;
            entry.representedObject = @(id);
        }
        entry.enabled = YES;
        [menu addItem:entry];
    }
    return menu;
}
}  // namespace

// A window's view: GLUT's coordinates are the window's, from its top left, in points (the context draws at that
// size, not the display's pixels).
@interface B32GlutView : NSView
@property int glutId;
@end
@implementation B32GlutView
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (NSPoint)where:(NSEvent *)event { return [self convertPoint:event.locationInWindow fromView:nil]; }
- (void)updateTrackingAreas {
    for (NSTrackingArea *area in self.trackingAreas) [self removeTrackingArea:area];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                       options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways |
                                                               NSTrackingInVisibleRect
                                                         owner:self
                                                      userInfo:nil]];
    [super updateTrackingAreas];
}
- (void)resetCursorRects {
    Window *w = find(self.glutId);
    if (w && w->cursor != kCursorNone && w->cursor != kCursorInherit) [self addCursorRect:self.bounds cursor:cursorFor(w->cursor)];
}
- (void)key:(NSEvent *)event up:(BOOL)up {
    Window *w = find(self.glutId);
    if (!up && event.isARepeat && (keyRepeat == kKeyRepeatOff || (w && w->ignoreKeyRepeat))) return;
    NSString *chars = event.charactersIgnoringModifiers;
    if (!chars.length) return;
    unichar ch = [chars characterAtIndex:0];
    NSPoint p = [self convertPoint:[self.window mouseLocationOutsideOfEventStream] fromView:nil];
    Event e;
    e.win = self.glutId, e.x = int32_t(p.x), e.y = int32_t(p.y), e.modifiers = glutModifiers(event.modifierFlags);
    if (int32_t special = specialKey(ch)) {
        e.kind = up ? Event::SpecialUp : Event::Special;
        e.a = special;
    } else {
        // The character as typed (shift applied), as GLUT hands it over; control characters too.
        NSString *typed = event.characters.length ? event.characters : chars;
        unichar c = [typed characterAtIndex:0];
        if (c > 0xFF) return;
        e.kind = up ? Event::KeyUp : Event::Key;
        e.a = c;
    }
    push(e);
}
- (void)keyDown:(NSEvent *)event { [self key:event up:NO]; }
- (void)keyUp:(NSEvent *)event { [self key:event up:YES]; }
- (void)flagsChanged:(NSEvent *)event { modifiers = glutModifiers(event.modifierFlags); }
- (void)button:(int32_t)button state:(int32_t)state event:(NSEvent *)event {
    NSPoint p = [self where:event];
    Window *w = find(self.glutId);
    // A button with a menu attached pops the menu up instead, its choice handed to the menu's callback.
    if (w && w->menus[button]) {
        if (state != kDown) return;
        Event status;
        status.kind = Event::MenuStatus, status.win = self.glutId, status.a = kMenuInUse;
        status.x = int32_t(p.x), status.y = int32_t(p.y);
        push(status);
        [NSMenu popUpContextMenu:buildMenu(w->menus[button]) withEvent:event forView:self];
        status.a = kMenuNotInUse;
        push(status);
        return;
    }
    Event e;
    e.kind = Event::Mouse, e.win = self.glutId, e.a = button, e.b = state, e.x = int32_t(p.x), e.y = int32_t(p.y);
    e.modifiers = glutModifiers(event.modifierFlags);
    push(e);
}
- (void)mouseDown:(NSEvent *)event { [self button:kLeftButton state:kDown event:event]; }
- (void)mouseUp:(NSEvent *)event { [self button:kLeftButton state:kUp event:event]; }
- (void)rightMouseDown:(NSEvent *)event { [self button:kRightButton state:kDown event:event]; }
- (void)rightMouseUp:(NSEvent *)event { [self button:kRightButton state:kUp event:event]; }
- (void)otherMouseDown:(NSEvent *)event { [self button:kMiddleButton state:kDown event:event]; }
- (void)otherMouseUp:(NSEvent *)event { [self button:kMiddleButton state:kUp event:event]; }
- (void)moved:(NSEvent *)event pressed:(BOOL)pressed {
    NSPoint p = [self where:event];
    Event e;
    e.kind = pressed ? Event::Motion : Event::PassiveMotion, e.win = self.glutId, e.x = int32_t(p.x), e.y = int32_t(p.y);
    e.modifiers = glutModifiers(event.modifierFlags);
    push(e);
}
- (void)mouseMoved:(NSEvent *)event { [self moved:event pressed:NO]; }
- (void)mouseDragged:(NSEvent *)event { [self moved:event pressed:YES]; }
- (void)rightMouseDragged:(NSEvent *)event { [self moved:event pressed:YES]; }
- (void)otherMouseDragged:(NSEvent *)event { [self moved:event pressed:YES]; }
- (void)entered:(int32_t)state {
    Event e;
    e.kind = Event::Entry, e.win = self.glutId, e.a = state;
    push(e);
}
- (void)mouseEntered:(NSEvent *)event { [self entered:kEntered]; }
- (void)mouseExited:(NSEvent *)event { [self entered:kLeft]; }
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    Event e;
    e.kind = Event::Reshape, e.win = self.glutId, e.a = int32_t(size.width), e.b = int32_t(size.height);
    push(e);
}
@end

@interface B32GlutWindowDelegate : NSObject <NSWindowDelegate>
@property int glutId;
@end
@implementation B32GlutWindowDelegate
// Closing a GLUT window ends the program, as it did, after the window's glutWMCloseFunc callback.
- (BOOL)windowShouldClose:(NSWindow *)sender {
    Event e;
    e.kind = Event::Close, e.win = self.glutId;
    push(e);
    return NO;
}
- (void)status:(int32_t)state {
    Event e;
    e.kind = Event::Status, e.win = self.glutId, e.a = state;
    push(e);
}
- (void)windowDidMiniaturize:(NSNotification *)note { [self status:kHidden]; }
- (void)windowDidDeminiaturize:(NSNotification *)note { [self status:kFullyRetained]; }
@end

namespace {
void call(Call &c, GuestAddr fn, std::initializer_list<uint32_t> args) {
    if (fn) c.cpu.call(fn, std::vector<uint32_t>(args));
}
void makeCurrent(int id) {
    current = id;
    if (Window *w = find(id)) [w->context makeCurrentContext];
}
double now() { return NSProcessInfo.processInfo.systemUptime; }

// The pixel format for a display mode; nil when the host has none.
NSOpenGLPixelFormat *pixelFormat(uint32_t mode) {
    std::vector<NSOpenGLPixelFormatAttribute> attributes = {NSOpenGLPFAAccelerated, NSOpenGLPFAColorSize, 24};
    if (mode & kDouble) attributes.push_back(NSOpenGLPFADoubleBuffer);
    if (mode & kAlpha) attributes.insert(attributes.end(), {NSOpenGLPFAAlphaSize, 8});
    if (mode & kDepth) attributes.insert(attributes.end(), {NSOpenGLPFADepthSize, 24});
    if (mode & kStencil) attributes.insert(attributes.end(), {NSOpenGLPFAStencilSize, 8});
    if (mode & kAccum) attributes.insert(attributes.end(), {NSOpenGLPFAAccumSize, 32});
    if (mode & kMultisample) attributes.insert(attributes.end(), {NSOpenGLPFASampleBuffers, 1, NSOpenGLPFASamples, 4});
    attributes.push_back(0);
    return [[NSOpenGLPixelFormat alloc] initWithAttributes:attributes.data()];
}

// A window's content rectangle in AppKit's screen coordinates, from GLUT's position (the content's top left, from
// the screen's top left) and size; centered on the screen without a position.
NSRect contentRect(int x, int y, int width, int height) {
    NSRect screen = NSScreen.mainScreen.frame;
    if (x < 0 || y < 0) return NSMakeRect(NSMidX(screen) - width / 2.0, NSMidY(screen) - height / 2.0, width, height);
    return NSMakeRect(screen.origin.x + x, NSMaxY(screen) - y - height, width, height);
}

// A window, or a subwindow of `parent` at (x, y) in it, with a context for the display mode, made current. The
// contexts share their objects with the first window's, so game mode's window sees the textures already loaded.
int createWindow(const std::string &title, int parent, int x, int y, int width, int height, bool fullScreen) {
    b32::appkit::ensureCarbonApplication();
    NSOpenGLPixelFormat *format = pixelFormat(displayMode);
    if (!format) {
        log("GLUT: no pixel format for display mode 0x%x", displayMode);
        return 0;
    }
    NSOpenGLContext *share = windows.empty() ? nil : windows.begin()->second.context;
    NSOpenGLContext *context = [[NSOpenGLContext alloc] initWithFormat:format shareContext:share];
    if (!context) context = [[NSOpenGLContext alloc] initWithFormat:format shareContext:nil];
    Window w;
    w.id = nextWindow++, w.parent = parent, w.mode = displayMode, w.context = context;
    B32GlutView *view = [[B32GlutView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
    view.glutId = w.id;
    view.wantsBestResolutionOpenGLSurface = NO;
    w.view = view;
    if (Window *up = find(parent)) {
        w.window = up->window;
        view.frameOrigin = NSMakePoint(x, y);
        [up->view addSubview:view];
    } else {
        NSRect rect = fullScreen ? NSScreen.mainScreen.frame : contentRect(x, y, width, height);
        NSWindowStyleMask style = fullScreen ? NSWindowStyleMaskBorderless
                                             : NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                   NSWindowStyleMaskMiniaturizable;
        NSWindow *window = [[NSWindow alloc] initWithContentRect:rect styleMask:style backing:NSBackingStoreBuffered defer:NO];
        window.title = @(title.c_str());
        window.releasedWhenClosed = NO;
        window.acceptsMouseMovedEvents = YES;
        B32GlutWindowDelegate *delegate = [[B32GlutWindowDelegate alloc] init];
        delegate.glutId = w.id;
        window.delegate = delegate;
        objc_setAssociatedObject(window, "b32GlutDelegate", delegate, OBJC_ASSOCIATION_RETAIN);
        view.frameSize = rect.size;
        window.contentView = view;
        if (fullScreen) NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
        [window makeKeyAndOrderFront:nil];
        [window makeFirstResponder:view];
        [NSApp activateIgnoringOtherApps:YES];
        w.window = window;
    }
    context.view = view;
    w.bestResolution = view.wantsBestResolutionOpenGLSurface;
    windows[w.id] = w;
    makeCurrent(w.id);
    return w.id;
}

void destroyWindow(int id) {
    Window *w = find(id);
    if (!w) return;
    for (auto it = windows.begin(); it != windows.end();)  // its subwindows first
        if (it->second.parent == id) {
            int child = it->first;
            ++it;
            destroyWindow(child);
        } else {
            ++it;
        }
    w = find(id);
    [w->context clearDrawable];
    if (w->parent) {
        [w->view removeFromSuperview];
    } else {
        if (w->gameMode) {
            NSApp.presentationOptions = NSApplicationPresentationDefault;
            for (int other : hiddenForGameMode)
                if (Window *back = find(other)) [back->window orderFront:nil];
            hiddenForGameMode.clear();
        }
        w->window.delegate = nil;
        [w->window orderOut:nil];
        [w->window close];
    }
    windows.erase(id);
    if (current == id) current = 0;
}

// The queued events to their callbacks, each with its window current, then pending reshapes and window status.
void handOver(Call &c) {
    for (;;) {
        Event e;
        {
            std::lock_guard guard(queueLock);
            if (queue.empty()) break;
            e = queue.front();
            queue.pop_front();
        }
        if (e.kind == Event::MenuSelect) {
            auto menu = menus.find(e.a);
            if (menu != menus.end() && menu->second.func) {
                int saved = currentMenu;
                currentMenu = e.a;
                call(c, menu->second.func, {uint32_t(e.b)});
                currentMenu = saved;
            }
            continue;
        }
        if (e.kind == Event::MenuStatus) {
            if (menuStatus) call(c, menuStatus, {uint32_t(e.a), uint32_t(e.x), uint32_t(e.y)});
            else if (menuState) call(c, menuState, {uint32_t(e.a)});
            continue;
        }
        Window *w = find(e.win);
        if (!w) continue;
        if (e.kind == Event::Reshape) {  // a flag, for the reshape pass below: the current window stays as it is
            w->reshapePending = true;
            continue;
        }
        // An input or status callback runs with its window current, which stays current after, as in GLUT.
        makeCurrent(e.win);
        modifiers = e.modifiers;
        uint32_t x = uint32_t(e.x), y = uint32_t(e.y);
        const Callbacks &cb = w->cb;
        switch (e.kind) {
        case Event::Key: call(c, cb.keyboard, {uint32_t(e.a), x, y}); break;
        case Event::KeyUp: call(c, cb.keyboardUp, {uint32_t(e.a), x, y}); break;
        case Event::Special: call(c, cb.special, {uint32_t(e.a), x, y}); break;
        case Event::SpecialUp: call(c, cb.specialUp, {uint32_t(e.a), x, y}); break;
        case Event::Mouse: call(c, cb.mouse, {uint32_t(e.a), uint32_t(e.b), x, y}); break;
        case Event::Motion: call(c, cb.motion, {x, y}); break;
        case Event::PassiveMotion: call(c, cb.passiveMotion, {x, y}); break;
        case Event::Entry: call(c, cb.entry, {uint32_t(e.a)}); break;
        case Event::Status:
            if (cb.windowStatus) call(c, cb.windowStatus, {uint32_t(e.a)});
            else call(c, cb.visibility, {uint32_t(e.a == kHidden ? kNotVisible : kVisible)});
            break;
        case Event::Close:
            if (cb.wmClose) call(c, cb.wmClose, {});
            std::exit(0);
        default: break;
        }
    }
    // Each with its window current, and the program's current window current again after: freeglut's redraw does
    // so, and Plasma Pong, which enters game mode and then sets its first window current again, draws in that one.
    int before = current;
    std::vector<int> ids;
    for (const auto &[id, w] : windows) ids.push_back(id);
    for (int id : ids) {
        Window *w = find(id);
        if (!w) continue;
        // A surface made again at another scale (the program dropped to scale 1 drawing in another window): the
        // context follows it, and the program sizes its drawing again.
        if (bool best = w->view.wantsBestResolutionOpenGLSurface; best != w->bestResolution) {
            w->bestResolution = best;
            [w->context update];
            w->reshapePending = true;
        }
        if (w->statusPending) {
            w->statusPending = false;
            makeCurrent(id);
            if (w->cb.windowStatus) call(c, w->cb.windowStatus, {uint32_t(kFullyRetained)});
            else if (w->cb.visibility) call(c, w->cb.visibility, {uint32_t(kVisible)});
        }
        if ((w = find(id)) && w->reshapePending) {
            w->reshapePending = false;
            makeCurrent(id);
            [w->context update];
            NSSize size = w->view.bounds.size;
            // Without a reshape callback, GLUT sets the viewport to the whole window.
            if (w->cb.reshape) call(c, w->cb.reshape, {uint32_t(size.width), uint32_t(size.height)});
            else glViewport(0, 0, GLsizei(size.width), GLsizei(size.height));
            if ((w = find(id))) w->redisplay = true;
        }
    }
    if (current != before && find(before)) makeCurrent(before);
}

// The timers whose time has come, earliest first, each run once.
void runTimers(Call &c) {
    for (;;) {
        double t = now();
        auto due = std::min_element(timers.begin(), timers.end(), [](const Timer &a, const Timer &b) { return a.when < b.when; });
        if (due == timers.end() || due->when > t) return;
        Timer timer = *due;
        timers.erase(due);
        call(c, timer.fn, {timer.value});
    }
}

// One pass of the main loop: AppKit's events (waiting up to `wait` seconds for one when nothing else is to be done),
// the callbacks, the timers, the idle callback, and each window asked to redraw.
void pass(Call &c, bool mayWait) {
    @autoreleasepool {
        bool busy = idle != 0;
        for (const auto &[id, w] : windows) busy |= (w.redisplay && w.cb.display) || w.reshapePending || w.statusPending;
        double wait = busy || !mayWait ? 0 : 0.05;
        for (const Timer &t : timers) wait = std::min(wait, std::max(0.0, t.when - now()));
        NSDate *until = wait <= 0 ? [NSDate distantPast] : [NSDate dateWithTimeIntervalSinceNow:wait];
        while (NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES]) {
            [NSApp sendEvent:event];
            until = [NSDate distantPast];
        }
        handOver(c);
        runTimers(c);
        if (idle) call(c, idle, {});
        int before = current;
        std::vector<int> ids;
        for (const auto &[id, w] : windows) ids.push_back(id);
        for (int id : ids) {
            Window *w = find(id);
            if (!w || !w->redisplay || !w->cb.display) continue;
            w->redisplay = false;
            makeCurrent(id);
            call(c, w->cb.display, {});
        }
        if (current != before && find(before)) makeCurrent(before);
    }
}

// The fonts: the address of one of glut.h's data symbols (GLUT_BITMAP_9_BY_15 is &glutBitmap9By15), or the number
// freeglut gives it.
const char *const kFontSymbols[] = {"_glutStrokeRoman",       "_glutStrokeMonoRoman",   "_glutBitmap9By15",
                                    "_glutBitmap8By13",       "_glutBitmapTimesRoman10", "_glutBitmapTimesRoman24",
                                    "_glutBitmapHelvetica10", "_glutBitmapHelvetica12", "_glutBitmapHelvetica18"};
void *font(Call &c, GuestAddr address) {
    for (uintptr_t i = 0; i < std::size(kFontSymbols); i++)
        if (address == i || address == c.rt.dataSymbol(kFontSymbols[i])) return reinterpret_cast<void *>(i);
    return reinterpret_cast<void *>(uintptr_t(0xFFFF));  // none: freeglut draws nothing
}
}  // namespace

B32_DATA(_glutStrokeRoman, 4) {}
B32_DATA(_glutStrokeMonoRoman, 4) {}
B32_DATA(_glutBitmap9By15, 4) {}
B32_DATA(_glutBitmap8By13, 4) {}
B32_DATA(_glutBitmapTimesRoman10, 4) {}
B32_DATA(_glutBitmapTimesRoman24, 4) {}
B32_DATA(_glutBitmapHelvetica10, 4) {}
B32_DATA(_glutBitmapHelvetica12, 4) {}
B32_DATA(_glutBitmapHelvetica18, 4) {}

// Initialization.
// void glutInit(int *argc, char **argv). Apple's GLUT changes the working folder to the application's Resources
// folder, where Crack Attack reads "data/splash.tga": here the one beside the program's folder (in a wrapped app the
// link B32Guest/Resources).
B32_THUNK(_glutInit) {
    b32::appkit::ensureCarbonApplication();
    startTime = now();
    const std::string &image = c.rt.image().path;
    std::string folder = image.substr(0, image.rfind('/'));
    char resources[PATH_MAX];
    if (folder.size() > 6 && folder.compare(folder.size() - 6, 6, "/MacOS") == 0 &&
        realpath((folder + "/../Resources").c_str(), resources) && chdir(resources) == 0)
        log("glutInit: the working folder is %s", resources);
}
B32_THUNK(_glutInitDisplayMode) { displayMode = c.args.u32(); }
// void glutInitDisplayString(const char *string): the words of it that have a display mode bit.
B32_THUNK(_glutInitDisplayString) {
    std::string s = c.mem.cstr(c.args.ptr());
    uint32_t mode = 0;
    auto has = [&](const char *word) { return s.find(word) != std::string::npos; };
    if (has("double")) mode |= kDouble;
    if (has("alpha") || has("rgba")) mode |= kAlpha;
    if (has("depth")) mode |= kDepth;
    if (has("stencil")) mode |= kStencil;
    if (has("acc")) mode |= kAccum;
    if (has("samples")) mode |= kMultisample;
    if (has("stereo")) mode |= kStereo;
    if (has("index")) mode |= kIndex;
    displayMode = mode;
    log("glutInitDisplayString(%s) = 0x%x", s.c_str(), mode);
}
B32_THUNK(_glutInitWindowPosition) {
    requestedX = c.args.i32();
    requestedY = c.args.i32();
}
B32_THUNK(_glutInitWindowSize) {
    requestedWidth = c.args.i32();
    requestedHeight = c.args.i32();
}

// Windows.
// int glutCreateWindow(const char *title)
B32_THUNK(_glutCreateWindow) {
    std::string title = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(createWindow(title, 0, requestedX, requestedY, requestedWidth, requestedHeight, false)));
}
// int glutCreateSubWindow(int win, int x, int y, int width, int height)
B32_THUNK(_glutCreateSubWindow) {
    int parent = c.args.i32(), x = c.args.i32(), y = c.args.i32(), width = c.args.i32(), height = c.args.i32();
    c.ret(find(parent) ? uint32_t(createWindow("", parent, x, y, width, height, false)) : 0);
}
B32_THUNK(_glutDestroyWindow) { destroyWindow(c.args.i32()); }
B32_THUNK(_glutGetWindow) { c.ret(uint32_t(current)); }
B32_THUNK(_glutSetWindow) {
    int id = c.args.i32();
    if (find(id)) makeCurrent(id);
}
B32_THUNK(_glutPostRedisplay) {
    if (Window *w = cur()) w->redisplay = true;
}
B32_THUNK(_glutPostWindowRedisplay) {
    if (Window *w = find(c.args.i32())) w->redisplay = true;
}
B32_THUNK(_glutSwapBuffers) {
    b32::gl::snapshotPresented();
    if (Window *w = cur()) [w->context flushBuffer];
    else glFlush();
}
B32_THUNK(_glutSetWindowTitle) {
    std::string title = c.mem.cstr(c.args.ptr());
    if (Window *w = cur(); w && !w->parent) w->window.title = @(title.c_str());
}
B32_THUNK(_glutSetIconTitle) {
    std::string title = c.mem.cstr(c.args.ptr());
    if (Window *w = cur(); w && !w->parent) w->window.miniwindowTitle = @(title.c_str());
}
// void glutPositionWindow(int x, int y): a window's content from the screen's top left, a subwindow's from its parent's.
B32_THUNK(_glutPositionWindow) {
    int x = c.args.i32(), y = c.args.i32();
    Window *w = cur();
    if (!w) return;
    if (w->parent) {
        w->view.frameOrigin = NSMakePoint(x, y);
        return;
    }
    NSSize size = w->view.bounds.size;
    [w->window setFrame:[w->window frameRectForContentRect:contentRect(x, y, int(size.width), int(size.height))] display:YES];
}
B32_THUNK(_glutReshapeWindow) {
    int width = c.args.i32(), height = c.args.i32();
    Window *w = cur();
    if (!w || width <= 0 || height <= 0) return;
    if (w->parent) w->view.frameSize = NSMakeSize(width, height);
    else [w->window setContentSize:NSMakeSize(width, height)];
}
B32_THUNK(_glutPopWindow) {
    if (Window *w = cur(); w && !w->parent) [w->window orderFront:nil];
}
B32_THUNK(_glutPushWindow) {
    if (Window *w = cur(); w && !w->parent) [w->window orderBack:nil];
}
B32_THUNK(_glutIconifyWindow) {
    if (Window *w = cur(); w && !w->parent) [w->window miniaturize:nil];
}
B32_THUNK(_glutShowWindow) {
    Window *w = cur();
    if (!w) return;
    if (w->parent) w->view.hidden = NO;
    else [w->window makeKeyAndOrderFront:nil];
    w->statusPending = true;
}
B32_THUNK(_glutHideWindow) {
    Window *w = cur();
    if (!w) return;
    if (w->parent) w->view.hidden = YES;
    else [w->window orderOut:nil];
    Event e;
    e.kind = Event::Status, e.win = w->id, e.a = kHidden;
    push(e);
}
// void glutFullScreen(void): the window over the whole display at the normal level, with the Dock and menu bar put
// away while the application is active (never over the menu bar: see setLevel: in appkit.mm). B32_WINDOWED keeps it
// a window.
B32_THUNK(_glutFullScreen) {
    Window *w = cur();
    if (!w || w->parent || getenv("B32_WINDOWED")) return;
    NSRect screen = (w->window.screen ?: NSScreen.mainScreen).frame;
    w->window.styleMask = NSWindowStyleMaskBorderless;
    w->window.level = NSNormalWindowLevel;
    [w->window setFrame:screen display:YES];
    NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
    [w->window makeKeyAndOrderFront:nil];
    [w->window makeFirstResponder:w->view];
}
// void glutSetCursor(int cursor): GLUT_CURSOR_NONE hides it.
B32_THUNK(_glutSetCursor) {
    int cursor = c.args.i32();
    Window *w = cur();
    if (!w) return;
    w->cursor = cursor;
    if (cursor == kCursorNone) {
        if (!cursorHidden) [NSCursor hide];
        cursorHidden = true;
    } else {
        if (cursorHidden) [NSCursor unhide];
        cursorHidden = false;
        [cursorFor(cursor) set];
    }
    [w->window invalidateCursorRectsForView:w->view];
}
// void glutWarpPointer(int x, int y), in the current window's coordinates.
B32_THUNK(_glutWarpPointer) {
    int x = c.args.i32(), y = c.args.i32();
    Window *w = cur();
    if (!w) return;
    NSPoint inWindow = [w->view convertPoint:NSMakePoint(x, y) toView:nil];
    NSPoint screen = [w->window convertPointToScreen:inWindow];
    CGFloat top = NSMaxY(NSScreen.screens.firstObject.frame);
    if (!b32::appkit::scriptedPointerWarped(screen.x, top - screen.y)) CGWarpMouseCursorPosition(CGPointMake(screen.x, top - screen.y));
    CGAssociateMouseAndMouseCursorPosition(true);
}

// Callbacks: a window's, set for the current window.
#define WINDOW_CALLBACK(symbol, field)       \
    B32_THUNK(symbol) {                      \
        GuestAddr fn = c.args.ptr();         \
        if (Window *w = cur()) w->cb.field = fn; \
    }
WINDOW_CALLBACK(_glutDisplayFunc, display)
WINDOW_CALLBACK(_glutReshapeFunc, reshape)
WINDOW_CALLBACK(_glutKeyboardFunc, keyboard)
WINDOW_CALLBACK(_glutKeyboardUpFunc, keyboardUp)
WINDOW_CALLBACK(_glutSpecialFunc, special)
WINDOW_CALLBACK(_glutSpecialUpFunc, specialUp)
WINDOW_CALLBACK(_glutMouseFunc, mouse)
WINDOW_CALLBACK(_glutMotionFunc, motion)
WINDOW_CALLBACK(_glutPassiveMotionFunc, passiveMotion)
WINDOW_CALLBACK(_glutEntryFunc, entry)
WINDOW_CALLBACK(_glutVisibilityFunc, visibility)
WINDOW_CALLBACK(_glutWindowStatusFunc, windowStatus)
WINDOW_CALLBACK(_glutWMCloseFunc, wmClose)
#undef WINDOW_CALLBACK
// void glutJoystickFunc(void (*func)(unsigned int buttons, int x, int y, int z), int pollInterval): kept, never
// called, as GLUT_HAS_JOYSTICK is 0.
B32_THUNK(_glutJoystickFunc) {
    GuestAddr fn = c.args.ptr();
    if (Window *w = cur()) w->cb.joystick = fn;
}
B32_THUNK(_glutIdleFunc) { idle = c.args.ptr(); }
B32_THUNK(_glutMenuStatusFunc) { menuStatus = c.args.ptr(); }
B32_THUNK(_glutMenuStateFunc) { menuState = c.args.ptr(); }
// void glutTimerFunc(unsigned int millis, void (*func)(int value), int value)
B32_THUNK(_glutTimerFunc) {
    uint32_t millis = c.args.u32();
    GuestAddr fn = c.args.ptr();
    uint32_t value = c.args.u32();
    if (fn) timers.push_back({now() + millis / 1000.0, fn, value});
}
// Devices GLUT on a Mac never reports: their callbacks are kept by no one.
B32_THUNK(_glutSpaceballMotionFunc) {}
B32_THUNK(_glutSpaceballRotateFunc) {}
B32_THUNK(_glutSpaceballButtonFunc) {}
B32_THUNK(_glutButtonBoxFunc) {}
B32_THUNK(_glutDialsFunc) {}
B32_THUNK(_glutTabletMotionFunc) {}
B32_THUNK(_glutTabletButtonFunc) {}
B32_THUNK(_glutForceJoystickFunc) {}
B32_THUNK(_glutOverlayDisplayFunc) {}

// The main loop. void glutMainLoop(void) never returns; void glutCheckLoop(void) is one pass of it.
B32_THUNK(_glutMainLoop) {
    for (;;) pass(c, true);
}
B32_THUNK(_glutCheckLoop) { pass(c, false); }

// Menus.
B32_THUNK(_glutCreateMenu) {
    GuestAddr fn = c.args.ptr();
    int id = nextMenu++;
    menus[id].func = fn;
    currentMenu = id;
    c.ret(uint32_t(id));
}
B32_THUNK(_glutDestroyMenu) {
    int id = c.args.i32();
    menus.erase(id);
    if (currentMenu == id) currentMenu = 0;
}
B32_THUNK(_glutGetMenu) { c.ret(uint32_t(currentMenu)); }
B32_THUNK(_glutSetMenu) {
    int id = c.args.i32();
    if (menus.count(id)) currentMenu = id;
}
B32_THUNK(_glutAddMenuEntry) {
    std::string label = c.mem.cstr(c.args.ptr());
    int value = c.args.i32();
    if (auto it = menus.find(currentMenu); it != menus.end()) it->second.items.push_back({label, value, 0});
}
B32_THUNK(_glutAddSubMenu) {
    std::string label = c.mem.cstr(c.args.ptr());
    int submenu = c.args.i32();
    if (auto it = menus.find(currentMenu); it != menus.end()) it->second.items.push_back({label, 0, submenu});
}
// Items are counted from 1.
B32_THUNK(_glutChangeToMenuEntry) {
    int item = c.args.i32();
    std::string label = c.mem.cstr(c.args.ptr());
    int value = c.args.i32();
    if (auto it = menus.find(currentMenu); it != menus.end() && item >= 1 && size_t(item) <= it->second.items.size())
        it->second.items[size_t(item) - 1] = {label, value, 0};
}
B32_THUNK(_glutChangeToSubMenu) {
    int item = c.args.i32();
    std::string label = c.mem.cstr(c.args.ptr());
    int submenu = c.args.i32();
    if (auto it = menus.find(currentMenu); it != menus.end() && item >= 1 && size_t(item) <= it->second.items.size())
        it->second.items[size_t(item) - 1] = {label, 0, submenu};
}
B32_THUNK(_glutRemoveMenuItem) {
    int item = c.args.i32();
    if (auto it = menus.find(currentMenu); it != menus.end() && item >= 1 && size_t(item) <= it->second.items.size())
        it->second.items.erase(it->second.items.begin() + (item - 1));
}
B32_THUNK(_glutAttachMenu) {
    int button = c.args.i32();
    if (Window *w = cur(); w && button >= 0 && button < 3) w->menus[button] = currentMenu;
}
B32_THUNK(_glutDetachMenu) {
    int button = c.args.i32();
    if (Window *w = cur(); w && button >= 0 && button < 3) w->menus[button] = 0;
}

// Overlays and color maps, which a Mac's GLUT never had: nothing to do, and no overlay possible.
B32_THUNK(_glutEstablishOverlay) {}
B32_THUNK(_glutRemoveOverlay) {}
B32_THUNK(_glutUseLayer) {}
B32_THUNK(_glutPostOverlayRedisplay) {}
B32_THUNK(_glutPostWindowOverlayRedisplay) {}
B32_THUNK(_glutShowOverlay) {}
B32_THUNK(_glutHideOverlay) {}
B32_THUNK(_glutSetColor) {}
B32_THUNK(_glutGetColor) { c.retF32(-1.0f); }
B32_THUNK(_glutCopyColormap) {}
// int glutLayerGet(GLenum type): GLUT_TRANSPARENT_INDEX is -1, the rest 0 (no overlay, the normal layer in use).
B32_THUNK(_glutLayerGet) { c.ret(c.args.u32() == 803 ? uint32_t(-1) : 0); }
// Video resizing, which no Mac had.
B32_THUNK(_glutVideoResizeGet) { c.ret(0); }
B32_THUNK(_glutSetupVideoResizing) {}
B32_THUNK(_glutStopVideoResizing) {}
B32_THUNK(_glutVideoResize) {}
B32_THUNK(_glutVideoPan) {}
B32_THUNK(_glutSurfaceTexture) {}

// State.
B32_THUNK(_glutGetModifiers) { c.ret(uint32_t(modifiers)); }
// int glutGet(GLenum state)
B32_THUNK(_glutGet) {
    uint32_t what = c.args.u32();
    Window *w = cur();
    NSSize size = w ? w->view.bounds.size : NSMakeSize(requestedWidth, requestedHeight);
    NSRect screen = NSScreen.mainScreen.frame;
    auto attribute = [&](NSOpenGLPixelFormatAttribute a) -> uint32_t {
        if (!w) return 0;
        GLint v = 0;
        [w->context.pixelFormat getValues:&v forAttribute:a forVirtualScreen:0];
        return uint32_t(v);
    };
    uint32_t mode = w ? w->mode : displayMode;
    switch (what) {
    case 100: case 101: {  // GLUT_WINDOW_X, GLUT_WINDOW_Y: the content's top left, from the screen's
        if (!w) return c.ret(0);
        NSRect frame = [w->view convertRect:w->view.bounds toView:nil];
        frame = [w->window convertRectToScreen:frame];
        c.ret(what == 100 ? uint32_t(int32_t(frame.origin.x - screen.origin.x)) : uint32_t(int32_t(NSMaxY(screen) - NSMaxY(frame))));
        return;
    }
    case 102: c.ret(uint32_t(size.width)); return;   // GLUT_WINDOW_WIDTH
    case 103: c.ret(uint32_t(size.height)); return;  // GLUT_WINDOW_HEIGHT
    case 104: c.ret(attribute(NSOpenGLPFAColorSize) + attribute(NSOpenGLPFAAlphaSize)); return;  // GLUT_WINDOW_BUFFER_SIZE
    case 105: c.ret(attribute(NSOpenGLPFAStencilSize)); return;
    case 106: c.ret(attribute(NSOpenGLPFADepthSize)); return;
    case 107: case 108: case 109: c.ret(attribute(NSOpenGLPFAColorSize) / 3); return;  // red, green, blue
    case 110: c.ret(attribute(NSOpenGLPFAAlphaSize)); return;
    case 111: case 112: case 113: case 114: c.ret(attribute(NSOpenGLPFAAccumSize) / 4); return;
    case 115: c.ret(mode & kDouble ? 1 : 0); return;  // GLUT_WINDOW_DOUBLEBUFFER
    case 116: c.ret(1); return;                       // GLUT_WINDOW_RGBA
    case 117: c.ret(w ? uint32_t(w->parent) : 0); return;  // GLUT_WINDOW_PARENT
    case 118: {  // GLUT_WINDOW_NUM_CHILDREN
        uint32_t n = 0;
        for (const auto &[id, other] : windows) n += w && other.parent == w->id;
        c.ret(n);
        return;
    }
    case 120: c.ret(attribute(NSOpenGLPFASamples)); return;  // GLUT_WINDOW_NUM_SAMPLES
    case 122: c.ret(w ? uint32_t(w->cursor) : 0); return;    // GLUT_WINDOW_CURSOR
    case 200: c.ret(uint32_t(screen.size.width)); return;
    case 201: c.ret(uint32_t(screen.size.height)); return;
    case 202: case 203: {  // GLUT_SCREEN_WIDTH_MM, GLUT_SCREEN_HEIGHT_MM
        CGSize mm = CGDisplayScreenSize(CGMainDisplayID());
        c.ret(uint32_t(what == 202 ? mm.width : mm.height));
        return;
    }
    case 300: {  // GLUT_MENU_NUM_ITEMS
        auto it = menus.find(currentMenu);
        c.ret(it == menus.end() ? 0 : uint32_t(it->second.items.size()));
        return;
    }
    case 400: c.ret(pixelFormat(displayMode) ? 1 : 0); return;  // GLUT_DISPLAY_MODE_POSSIBLE
    case 500: c.ret(uint32_t(requestedX)); return;
    case 501: c.ret(uint32_t(requestedY)); return;
    case 502: c.ret(uint32_t(requestedWidth)); return;
    case 503: c.ret(uint32_t(requestedHeight)); return;
    case 504: c.ret(displayMode); return;
    case 700: c.ret(uint32_t((now() - startTime) * 1000)); return;  // GLUT_ELAPSED_TIME
    default: c.ret(0); return;
    }
}
// int glutDeviceGet(GLenum type): a keyboard and a three-button mouse.
B32_THUNK(_glutDeviceGet) {
    switch (c.args.u32()) {
    case 600: case 601: c.ret(1); return;  // GLUT_HAS_KEYBOARD, GLUT_HAS_MOUSE
    case 605: c.ret(3); return;            // GLUT_NUM_MOUSE_BUTTONS
    case 610: {                            // GLUT_DEVICE_IGNORE_KEY_REPEAT
        Window *w = cur();
        c.ret(w && w->ignoreKeyRepeat ? 1 : 0);
        return;
    }
    case 611: c.ret(uint32_t(keyRepeat)); return;  // GLUT_DEVICE_KEY_REPEAT
    default: c.ret(0); return;
    }
}
B32_THUNK(_glutIgnoreKeyRepeat) {
    int ignore = c.args.i32();
    if (Window *w = cur()) w->ignoreKeyRepeat = ignore != 0;
}
B32_THUNK(_glutSetKeyRepeat) {
    int mode = c.args.i32();
    if (mode == kKeyRepeatOff || mode == kKeyRepeatOn || mode == kKeyRepeatDefault) keyRepeat = mode;
}
// int glutExtensionSupported(const char *name): a whole word of the current context's extension string.
B32_THUNK(_glutExtensionSupported) {
    std::string name = c.mem.cstr(c.args.ptr());
    const char *all = reinterpret_cast<const char *>(glGetString(GL_EXTENSIONS));
    bool found = false;
    if (all && !name.empty() && name.find(' ') == std::string::npos) {
        std::string list = std::string(" ") + all + " ";
        found = list.find(" " + name + " ") != std::string::npos;
    }
    c.ret(found ? 1 : 0);
}
// void *glutGetProcAddress(const char *name): as dlsym answers it.
B32_THUNK(_glutGetProcAddress) {
    std::string name = std::string("_") + c.mem.cstr(c.args.ptr());
    c.ret(c.rt.lookUp(name, true));
}
B32_THUNK(_glutReportErrors) {
    for (GLenum error; (error = glGetError()) != GL_NO_ERROR;) log("GLUT: GL error 0x%04x", error);
}

// Game mode: a window over the whole screen at the screen's own resolution (the display's mode is never changed), or
// with B32_WINDOWED a window of the size asked for. glutGameModeString takes "WxH:depth@rate", any part left out.
B32_THUNK(_glutGameModeString) {
    gameModeString = c.mem.cstr(c.args.ptr());
    int width = 0, height = 0, depth = 0, rate = 0;
    const char *s = gameModeString.c_str();
    if (std::strchr(s, 'x')) std::sscanf(s, "%dx%d", &width, &height);
    if (const char *colon = std::strchr(s, ':')) std::sscanf(colon + 1, "%d", &depth);
    if (const char *at = std::strchr(s, '@')) std::sscanf(at + 1, "%d", &rate);
    gameModeWidth = width, gameModeHeight = height;
    if (depth) gameModeDepth = depth;
    if (rate) gameModeRate = rate;
}
B32_THUNK(_glutEnterGameMode) {
    for (const auto &[id, w] : windows)
        if (w.gameMode) {
            c.ret(uint32_t(id));
            return;
        }
    bool windowed = getenv("B32_WINDOWED") != nullptr;
    int width = gameModeWidth > 0 ? gameModeWidth : requestedWidth, height = gameModeHeight > 0 ? gameModeHeight : requestedHeight;
    // In a window, the program's other windows are put away while game mode lasts, as the screen-filling window
    // hides them on a Mac (Plasma Pong keeps its first window, drawn once, behind it), and the game mode window
    // takes the first one's title.
    std::string title;
    if (windowed)
        for (auto &[other, w] : windows)
            if (!w.parent && w.window.visible) {
                if (title.empty()) title = w.window.title.UTF8String ?: "";
                [w.window orderOut:nil];
                hiddenForGameMode.push_back(other);
            }
    int id = createWindow(title, 0, -1, -1, width, height, !windowed);
    if (Window *w = find(id)) w->gameMode = true;
    log("glutEnterGameMode(%s): window %d%s", gameModeString.c_str(), id, windowed ? ", windowed" : "");
    c.ret(uint32_t(id));
}
B32_THUNK(_glutLeaveGameMode) {
    for (const auto &[id, w] : windows)
        if (w.gameMode) {
            destroyWindow(id);
            return;
        }
}
B32_THUNK(_glutGameModeGet) {
    uint32_t what = c.args.u32();
    const Window *game = nullptr;
    for (const auto &[id, w] : windows)
        if (w.gameMode) game = &w;
    NSRect screen = NSScreen.mainScreen.frame;
    switch (what) {
    case 0: c.ret(game ? 1 : 0); return;  // GLUT_GAME_MODE_ACTIVE
    case 1: c.ret(1); return;              // GLUT_GAME_MODE_POSSIBLE
    case 2: c.ret(game ? uint32_t(game->view.bounds.size.width) : uint32_t(gameModeWidth > 0 ? gameModeWidth : screen.size.width)); return;
    case 3: c.ret(game ? uint32_t(game->view.bounds.size.height) : uint32_t(gameModeHeight > 0 ? gameModeHeight : screen.size.height)); return;
    case 4: c.ret(uint32_t(gameModeDepth)); return;
    case 5: c.ret(uint32_t(gameModeRate)); return;
    default: c.ret(0); return;  // GLUT_GAME_MODE_DISPLAY_CHANGED: the display's mode is never changed
    }
}

// Fonts (freeglut's), drawn into the current context. A bitmap is drawn on the screen with no scale, as glBitmap is,
// and with no pixel unpack buffer bound, since its bits are in Bridge32's memory.
namespace {
struct UnpackBufferUnbound {
    GLint saved = 0;
    UnpackBufferUnbound() {
        b32::gl::screenPixelsDrawn("the program draws GLUT's bitmap fonts on the screen");
        glGetIntegerv(0x88EF /* GL_PIXEL_UNPACK_BUFFER_BINDING */, &saved);
        if (saved) glBindBuffer(0x88EC /* GL_PIXEL_UNPACK_BUFFER */, 0);
    }
    ~UnpackBufferUnbound() {
        if (saved) glBindBuffer(0x88EC, GLuint(saved));
    }
};
}  // namespace
B32_THUNK(_glutBitmapCharacter) {
    void *f = font(c, c.args.ptr());
    int character = c.args.i32();
    UnpackBufferUnbound unbound;
    b32fg_glutBitmapCharacter(f, character);
}
B32_THUNK(_glutBitmapWidth) {
    void *f = font(c, c.args.ptr());
    c.ret(uint32_t(b32fg_glutBitmapWidth(f, c.args.i32())));
}
B32_THUNK(_glutBitmapLength) {
    void *f = font(c, c.args.ptr());
    std::string s = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(b32fg_glutBitmapLength(f, reinterpret_cast<const unsigned char *>(s.c_str()))));
}
B32_THUNK(_glutStrokeCharacter) {
    void *f = font(c, c.args.ptr());
    b32fg_glutStrokeCharacter(f, c.args.i32());
}
B32_THUNK(_glutStrokeWidth) {
    void *f = font(c, c.args.ptr());
    c.ret(uint32_t(b32fg_glutStrokeWidth(f, c.args.i32())));
}
B32_THUNK(_glutStrokeLength) {
    void *f = font(c, c.args.ptr());
    std::string s = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(b32fg_glutStrokeLength(f, reinterpret_cast<const unsigned char *>(s.c_str()))));
}

// Shapes (freeglut's), drawn into the current context.
B32_THUNK(_glutWireSphere) {
    double radius = c.args.f64();
    int slices = c.args.i32(), stacks = c.args.i32();
    b32fg_glutWireSphere(radius, slices, stacks);
}
B32_THUNK(_glutSolidSphere) {
    double radius = c.args.f64();
    int slices = c.args.i32(), stacks = c.args.i32();
    b32fg_glutSolidSphere(radius, slices, stacks);
}
B32_THUNK(_glutWireCone) {
    double base = c.args.f64(), height = c.args.f64();
    int slices = c.args.i32(), stacks = c.args.i32();
    b32fg_glutWireCone(base, height, slices, stacks);
}
B32_THUNK(_glutSolidCone) {
    double base = c.args.f64(), height = c.args.f64();
    int slices = c.args.i32(), stacks = c.args.i32();
    b32fg_glutSolidCone(base, height, slices, stacks);
}
B32_THUNK(_glutWireCube) { b32fg_glutWireCube(c.args.f64()); }
B32_THUNK(_glutSolidCube) { b32fg_glutSolidCube(c.args.f64()); }
B32_THUNK(_glutWireTorus) {
    double inner = c.args.f64(), outer = c.args.f64();
    int sides = c.args.i32(), rings = c.args.i32();
    b32fg_glutWireTorus(inner, outer, sides, rings);
}
B32_THUNK(_glutSolidTorus) {
    double inner = c.args.f64(), outer = c.args.f64();
    int sides = c.args.i32(), rings = c.args.i32();
    b32fg_glutSolidTorus(inner, outer, sides, rings);
}
B32_THUNK(_glutWireDodecahedron) { b32fg_glutWireDodecahedron(); }
B32_THUNK(_glutSolidDodecahedron) { b32fg_glutSolidDodecahedron(); }
B32_THUNK(_glutWireTeapot) { b32fg_glutWireTeapot(c.args.f64()); }
B32_THUNK(_glutSolidTeapot) { b32fg_glutSolidTeapot(c.args.f64()); }
B32_THUNK(_glutWireOctahedron) { b32fg_glutWireOctahedron(); }
B32_THUNK(_glutSolidOctahedron) { b32fg_glutSolidOctahedron(); }
B32_THUNK(_glutWireTetrahedron) { b32fg_glutWireTetrahedron(); }
B32_THUNK(_glutSolidTetrahedron) { b32fg_glutSolidTetrahedron(); }
B32_THUNK(_glutWireIcosahedron) { b32fg_glutWireIcosahedron(); }
B32_THUNK(_glutSolidIcosahedron) { b32fg_glutSolidIcosahedron(); }
