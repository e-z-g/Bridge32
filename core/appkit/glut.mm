// GLUT, Apple's GLUT.framework as an i386 program calls it, on AppKit and NSOpenGLContext: one window with an OpenGL
// context, its callbacks, and glutMainLoop, which runs on the guest's main thread (the host's), takes AppKit's events
// itself, and hands them to the callbacks there. Written for International Snooker 2012; the constants are those of
// the 10.6 SDK's GLUT/glut.h. A program that ships its own GLUT (Super Hexagon's) runs that one as guest code instead.

#include "Carbon.h"

#include "core/Log.h"
#include "core/Runtime.h"

#import <AppKit/AppKit.h>
#include <OpenGL/OpenGL.h>

#include <cstdlib>
#include <deque>
#include <mutex>
#include <string>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

using namespace b32;

namespace b32::gl {
// core/gl/opengl.mm: the frame counter and B32_GL_SNAPSHOT, at each present.
void snapshotPresented();
}

namespace {
// glut.h
constexpr uint32_t kDouble = 2, kAlpha = 8, kDepth = 16, kStencil = 32, kMultisample = 128;
constexpr int32_t kLeftButton = 0, kMiddleButton = 1, kRightButton = 2, kDown = 0, kUp = 1;
constexpr int32_t kKeyF1 = 1, kKeyLeft = 100, kKeyUp = 101, kKeyRight = 102, kKeyDown = 103, kKeyPageUp = 104,
                  kKeyPageDown = 105, kKeyHome = 106, kKeyEnd = 107, kKeyInsert = 108;
constexpr int32_t kActiveShift = 1, kActiveCtrl = 2, kActiveAlt = 4;
constexpr uint32_t kWindowWidth = 102, kWindowHeight = 103, kScreenWidth = 200, kScreenHeight = 201, kElapsedTime = 700;

struct Callbacks {
    GuestAddr display = 0, reshape = 0, idle = 0, keyboard = 0, keyboardUp = 0, special = 0, specialUp = 0, mouse = 0,
              motion = 0, passiveMotion = 0;
};
Callbacks callbacks;
uint32_t displayMode = kDouble | kDepth;
int requestedWidth = 640, requestedHeight = 480;
NSWindow *window = nil;
NSOpenGLContext *context = nil;
bool redisplay = true, reshapePending = true;
int32_t modifiers = 0;  // as glutGetModifiers answers, for the event being handed over
double startTime = 0;

// An event as the callbacks take it, queued on the main thread by the view and handed over by glutMainLoop.
struct Event {
    enum Kind { Key, KeyUp, Special, SpecialUp, Mouse, Motion, PassiveMotion, Reshape } kind;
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
}  // namespace

// The window's view: GLUT's coordinates are the window's, from its top left, in points (the context draws at that
// size, not the display's pixels).
@interface B32GlutView : NSView
@end
@implementation B32GlutView
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (NSPoint)where:(NSEvent *)event { return [self convertPoint:event.locationInWindow fromView:nil]; }
- (void)key:(NSEvent *)event up:(BOOL)up {
    NSString *chars = event.charactersIgnoringModifiers;
    if (!chars.length) return;
    unichar ch = [chars characterAtIndex:0];
    NSPoint p = [self convertPoint:[self.window mouseLocationOutsideOfEventStream] fromView:nil];
    Event e;
    e.x = int32_t(p.x), e.y = int32_t(p.y), e.modifiers = glutModifiers(event.modifierFlags);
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
    Event e;
    e.kind = Event::Mouse, e.a = button, e.b = state, e.x = int32_t(p.x), e.y = int32_t(p.y);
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
    e.kind = pressed ? Event::Motion : Event::PassiveMotion, e.x = int32_t(p.x), e.y = int32_t(p.y);
    e.modifiers = glutModifiers(event.modifierFlags);
    push(e);
}
- (void)mouseMoved:(NSEvent *)event { [self moved:event pressed:NO]; }
- (void)mouseDragged:(NSEvent *)event { [self moved:event pressed:YES]; }
- (void)rightMouseDragged:(NSEvent *)event { [self moved:event pressed:YES]; }
- (void)otherMouseDragged:(NSEvent *)event { [self moved:event pressed:YES]; }
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    Event e;
    e.kind = Event::Reshape, e.a = int32_t(size.width), e.b = int32_t(size.height);
    push(e);
}
@end

@interface B32GlutWindowDelegate : NSObject <NSWindowDelegate>
@end
@implementation B32GlutWindowDelegate
// Closing GLUT's window ends the program, as it did.
- (void)windowWillClose:(NSNotification *)note { std::exit(0); }
@end

namespace {
void call(Call &c, GuestAddr fn, std::initializer_list<uint32_t> args) {
    if (fn) c.cpu.call(fn, std::vector<uint32_t>(args));
}
// The queued events to their callbacks, then a pending reshape.
void handOver(Call &c) {
    for (;;) {
        Event e;
        {
            std::lock_guard guard(queueLock);
            if (queue.empty()) break;
            e = queue.front();
            queue.pop_front();
        }
        modifiers = e.modifiers;
        uint32_t x = uint32_t(e.x), y = uint32_t(e.y);
        switch (e.kind) {
        case Event::Key: call(c, callbacks.keyboard, {uint32_t(e.a), x, y}); break;
        case Event::KeyUp: call(c, callbacks.keyboardUp, {uint32_t(e.a), x, y}); break;
        case Event::Special: call(c, callbacks.special, {uint32_t(e.a), x, y}); break;
        case Event::SpecialUp: call(c, callbacks.specialUp, {uint32_t(e.a), x, y}); break;
        case Event::Mouse: call(c, callbacks.mouse, {uint32_t(e.a), uint32_t(e.b), x, y}); break;
        case Event::Motion: call(c, callbacks.motion, {x, y}); break;
        case Event::PassiveMotion: call(c, callbacks.passiveMotion, {x, y}); break;
        case Event::Reshape:
            reshapePending = true;
            break;
        }
    }
    if (reshapePending && window) {
        reshapePending = false;
        [context update];
        NSSize size = window.contentView.bounds.size;
        if (callbacks.reshape) call(c, callbacks.reshape, {uint32_t(size.width), uint32_t(size.height)});
        redisplay = true;
    }
}
}  // namespace

// void glutInit(int *argc, char **argv)
B32_THUNK(_glutInit) {
    b32::appkit::ensureCarbonApplication();
    startTime = NSProcessInfo.processInfo.systemUptime;
}
// void glutInitDisplayMode(unsigned int mode), glutInitWindowSize(int width, int height)
B32_THUNK(_glutInitDisplayMode) { displayMode = c.args.u32(); }
B32_THUNK(_glutInitWindowSize) {
    requestedWidth = c.args.i32();
    requestedHeight = c.args.i32();
}
// int glutCreateWindow(const char *title): the one window, with a context made for the display mode and current.
B32_THUNK(_glutCreateWindow) {
    std::string title = c.mem.cstr(c.args.ptr());
    b32::appkit::ensureCarbonApplication();
    std::vector<NSOpenGLPixelFormatAttribute> attributes = {NSOpenGLPFAAccelerated, NSOpenGLPFAColorSize, 24};
    if (displayMode & kDouble) attributes.push_back(NSOpenGLPFADoubleBuffer);
    if (displayMode & kAlpha) attributes.insert(attributes.end(), {NSOpenGLPFAAlphaSize, 8});
    if (displayMode & kDepth) attributes.insert(attributes.end(), {NSOpenGLPFADepthSize, 24});
    if (displayMode & kStencil) attributes.insert(attributes.end(), {NSOpenGLPFAStencilSize, 8});
    if (displayMode & kMultisample) attributes.insert(attributes.end(), {NSOpenGLPFASampleBuffers, 1, NSOpenGLPFASamples, 4});
    attributes.push_back(0);
    NSOpenGLPixelFormat *format = [[NSOpenGLPixelFormat alloc] initWithAttributes:attributes.data()];
    if (!format) {
        log("glutCreateWindow: no pixel format for display mode 0x%x", displayMode);
        c.ret(0);
        return;
    }
    context = [[NSOpenGLContext alloc] initWithFormat:format shareContext:nil];
    window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, requestedWidth, requestedHeight)
                                         styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
    window.title = @(title.c_str());
    window.releasedWhenClosed = NO;
    window.acceptsMouseMovedEvents = YES;
    window.delegate = [[B32GlutWindowDelegate alloc] init];
    B32GlutView *view = [[B32GlutView alloc] initWithFrame:NSMakeRect(0, 0, requestedWidth, requestedHeight)];
    view.wantsBestResolutionOpenGLSurface = NO;
    window.contentView = view;
    [window center];
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:view];
    [NSApp activateIgnoringOtherApps:YES];
    context.view = view;
    [context makeCurrentContext];
    reshapePending = redisplay = true;
    c.ret(1);
}
// void glutFullScreen(void): the window over the whole display at the normal level, with the Dock and menu bar put
// away while the application is active (never over the menu bar: see setLevel: in appkit.mm). B32_WINDOWED keeps it
// a window.
B32_THUNK(_glutFullScreen) {
    if (!window || getenv("B32_WINDOWED")) return;
    NSRect screen = (window.screen ?: NSScreen.mainScreen).frame;
    window.styleMask = NSWindowStyleMaskBorderless;
    window.level = NSNormalWindowLevel;
    [window setFrame:screen display:YES];
    NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:window.contentView];
}
// void glutReshapeWindow(int width, int height)
B32_THUNK(_glutReshapeWindow) {
    int width = c.args.i32(), height = c.args.i32();
    if (window && width > 0 && height > 0) [window setContentSize:NSMakeSize(width, height)];
}
B32_THUNK(_glutDisplayFunc) { callbacks.display = c.args.ptr(); }
B32_THUNK(_glutReshapeFunc) { callbacks.reshape = c.args.ptr(); }
B32_THUNK(_glutIdleFunc) { callbacks.idle = c.args.ptr(); }
B32_THUNK(_glutKeyboardFunc) { callbacks.keyboard = c.args.ptr(); }
B32_THUNK(_glutKeyboardUpFunc) { callbacks.keyboardUp = c.args.ptr(); }
B32_THUNK(_glutSpecialFunc) { callbacks.special = c.args.ptr(); }
B32_THUNK(_glutSpecialUpFunc) { callbacks.specialUp = c.args.ptr(); }
B32_THUNK(_glutMouseFunc) { callbacks.mouse = c.args.ptr(); }
B32_THUNK(_glutMotionFunc) { callbacks.motion = c.args.ptr(); }
B32_THUNK(_glutPassiveMotionFunc) { callbacks.passiveMotion = c.args.ptr(); }
B32_THUNK(_glutPostRedisplay) { redisplay = true; }
B32_THUNK(_glutGetModifiers) { c.ret(uint32_t(modifiers)); }
// int glutGet(GLenum state): the window's and screen's sizes and the time since glutInit, in milliseconds.
B32_THUNK(_glutGet) {
    uint32_t what = c.args.u32();
    NSSize size = window ? window.contentView.bounds.size : NSMakeSize(requestedWidth, requestedHeight);
    NSRect screen = NSScreen.mainScreen.frame;
    switch (what) {
    case kWindowWidth: c.ret(uint32_t(size.width)); return;
    case kWindowHeight: c.ret(uint32_t(size.height)); return;
    case kScreenWidth: c.ret(uint32_t(screen.size.width)); return;
    case kScreenHeight: c.ret(uint32_t(screen.size.height)); return;
    case kElapsedTime: c.ret(uint32_t((NSProcessInfo.processInfo.systemUptime - startTime) * 1000)); return;
    default: c.ret(0); return;
    }
}
// void glutSwapBuffers(void)
B32_THUNK(_glutSwapBuffers) {
    b32::gl::snapshotPresented();
    [context flushBuffer];
}
// void glutMainLoop(void): never returns. Each pass takes AppKit's events (waiting for one when there is no idle
// callback and nothing to draw), hands them to the callbacks, runs the idle callback and draws when asked to.
B32_THUNK(_glutMainLoop) {
    for (;;) {
        @autoreleasepool {
            bool busy = callbacks.idle || redisplay || reshapePending;
            NSDate *until = busy ? [NSDate distantPast] : [NSDate dateWithTimeIntervalSinceNow:0.05];
            while (NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES]) {
                [NSApp sendEvent:event];
                until = [NSDate distantPast];
            }
            handOver(c);
            if (callbacks.idle) call(c, callbacks.idle, {});
            if (redisplay && callbacks.display) {
                redisplay = false;
                [context makeCurrentContext];
                call(c, callbacks.display, {});
            }
        }
    }
}
