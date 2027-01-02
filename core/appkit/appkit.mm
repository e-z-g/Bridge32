// AppKit's C functions for i386 Mac apps, and the NSApp global. The classes
// need nothing here: the bridge reaches them as it does any host class, and
// guest subclasses are visible to nibs through their shadow classes.
//
// NSRect and friends are CGFloats (float on i386) passed by value in argument
// words; NSPoint and NSSize come back in EAX:EDX and NSRect through a hidden
// pointer, which StructResult sorts out.

#include "core/Log.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/Drag.h"
#include "core/appkit/ClassicUI.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/objc/Dispatch.h"
#include "core/thunks/Format.h"
#include "core/thunks/CTable.h"

#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <vector>
#include <objc/message.h>
#include <objc/runtime.h>
#include <crt_externs.h>
#include <mach-o/dyld.h>
#include <cmath>
#include <spawn.h>
#include <unordered_map>
#include <mutex>
#include <atomic>

using namespace b32;
using namespace b32::objc;

namespace {
Bridge &bridge(Call &c) { return c.rt.bridge(); }

NSRect rectArg(Call &c) {
    float x = c.args.structFloat(), y = c.args.structFloat(), w = c.args.structFloat(), h = c.args.structFloat();
    return NSMakeRect(x, y, w, h);
}
NSPoint pointArg(Call &c) {
    float x = c.args.structFloat();
    return NSMakePoint(x, c.args.structFloat());
}
NSSize sizeArg(Call &c) {
    float w = c.args.structFloat();
    return NSMakeSize(w, c.args.structFloat());
}
void writeRect(Call &c, GuestAddr out, NSRect r) {
    c.mem.write<float>(out, float(r.origin.x));
    c.mem.write<float>(out + 4, float(r.origin.y));
    c.mem.write<float>(out + 8, float(r.size.width));
    c.mem.write<float>(out + 12, float(r.size.height));
}
void writePoint(Call &c, GuestAddr out, NSPoint p) {
    c.mem.write<float>(out, float(p.x));
    c.mem.write<float>(out + 4, float(p.y));
}

// The guest's NSApp variable follows the host's.
void updateNSApp(Bridge &b) {
    if (GuestAddr variable = b.runtime().dataSymbol("_NSApp")) b.runtime().mem().write<uint32_t>(variable, b.toGuest(NSApp));
}

bool isApplicationClass(id receiver) { return object_isClass(receiver) && [(Class)receiver isSubclassOfClass:[NSApplication class]]; }
}  // namespace

B32_DATA(_NSApp, 4) {}
// const float *NSFontIdentityMatrix (NSFont.h): six floats, the identity transform {1, 0, 0, 1, 0, 0}. A data import
// with no entry here is bound to a function stub, which a caller reads as the pointer (PyObjC's _AppKit.so read the
// stub's code, 0x9090c3f4, as the matrix's address: Ren'Py's games).
B32_DATA(_NSFontIdentityMatrix, 4) {
    GuestAddr matrix = rt.heap().calloc(6, 4);
    rt.mem().write<float>(matrix, 1.0f);
    rt.mem().write<float>(matrix + 12, 1.0f);
    rt.mem().write<uint32_t>(addr, matrix);
}

// The window of a view that asked for full screen in B32_WINDOWED (-enterFullScreenMode:withOptions:). A borderless window
// has no keyboard unless its class says so.
@interface B32FullViewWindow : NSWindow
@end
@implementation B32FullViewWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end
// B32_CLICKS="seconds:x,y seconds:x,y-x2,y2 seconds:@x,y seconds:kCODE seconds:mN,I ...": input for a test run with no one at the
// screen, posted into the application's own event queue (nothing outside it is moved or pressed). A point is
// in the frontmost window's content, from its top left, in points (a negative y is above it, in a toolbar): a click there, or a drag between two
// points over a quarter second (x,y*SECONDS holds the button that long); @x,y is a click at a point of the screen, in whichever window is there, and @x,y-x2,y2 a drag; rx,y (and rx,y*SECONDS) is a press of the right button; bTITLE presses the button of that title (an underscore for a space); w+N or w-N turns the wheel by N lines at the pointer; ~x,y only moves the pointer to a point of the content, with no press; kCODE presses and lets go of the key with that virtual key code (36 Return,
// kCODE*SECONDS holds it that long;
// 49 Space, 53 Escape, 123-126 the arrows). Times count from the application's start.
namespace {
NSWindow *screenClickWindow = nil;  // set while a click given in screen coordinates (@x,y) is posted to its window
// The application's visible windows, front to back: those of -orderedWindows, then visible ones it leaves out (Adobe
// AIR's full-screen window, AIR_FullScreenContentWindow, is not in it, and a click went to AIR's hidden window).
// AppKit's own windows are left out: macOS 26 keeps an _NSGlassEffectWindow (Swift's AppKit._NSGlassEffectWindow)
// of the application's in front of the others, and Otis's clicks went to it.
bool isAppKitsOwn(NSWindow *w) {
    NSString *name = NSStringFromClass(w.class);
    return [name hasPrefix:@"_NS"] || [name containsString:@"._NS"];
}
NSArray<NSWindow *> *visibleWindows() {
    NSMutableArray<NSWindow *> *found = [NSMutableArray array];
    for (NSWindow *w in NSApp.orderedWindows)
        if (w.isVisible && w.contentView && !isAppKitsOwn(w)) [found addObject:w];
    for (NSWindow *w in NSApp.windows)
        if (w.isVisible && w.contentView && !isAppKitsOwn(w) && ![found containsObject:w]) [found addObject:w];
    return found;
}
NSWindow *inputWindow() {
    if (screenClickWindow) return screenClickWindow;
    // A modal alert or panel takes the input while it is up. Its window may be AppKit's own class (left out above),
    // and the windows behind it take no events (Rocky The Monkey's "Play Fullscreen?").
    if (NSWindow *modal = NSApp.modalWindow; modal.isVisible) return modal;
    // A panel is not in -orderedWindows, so visibleWindows has it last. While it is the key window it is the one in front
    // (HexAddict's Preferences, whose button starts a game).
    if (NSWindow *key = NSApp.keyWindow; [key isKindOfClass:[NSPanel class]] && key.isVisible && !isAppKitsOwn(key)) return key;
    // A sheet covers its window, and is not the key window while another program is the active one (arRsync).
    for (NSWindow *w in visibleWindows())
        if (NSWindow *sheet = w.attachedSheet; sheet.isVisible) return sheet;
    return visibleWindows().firstObject ?: NSApp.windows.firstObject;
}
// The button of a sheet or a modal panel at a point of its content (from the top left), or nil. While another program is
// the active one, AppKit drops the first press on such a window, so a scripted press of a button there is done directly.
NSButton *panelButtonAt(CGPoint topLeft) {
    NSWindow *w = inputWindow();
    if (NSApp.active || (w != NSApp.modalWindow && !w.sheetParent)) return nil;
    NSView *content = w.contentView, *frameView = content.superview ?: content;
    NSPoint at = [content convertPoint:NSMakePoint(topLeft.x, content.isFlipped ? topLeft.y : content.bounds.size.height - topLeft.y) toView:nil];
    NSView *hit = [frameView hitTest:[frameView convertPoint:at fromView:nil]];
    while (hit && ![hit isKindOfClass:NSButton.class]) hit = hit.superview;
    return static_cast<NSButton *>(hit);
}
// The window a scripted click goes to: the input window, past any that lets clicks through (a guest window drawn clear
// over a full-screen picture, carbon_ui.mm's ShowWindow), as the user's click would pass it.
NSWindow *mouseInputWindow() {
    NSWindow *w = inputWindow();
    if (!w.ignoresMouseEvents) return w;
    for (NSWindow *other in visibleWindows())
        if (!other.ignoresMouseEvents) return other;
    return w;
}
// Whether a window shows nothing at a point of its content: borderless, not opaque, with a clear background, and only a
// plain view there. The window server gives a click there to the window below it. Nevosoft's games (Mysteryville 2)
// lay such a window, for their advertisement and buttons, over the game's.
bool isClearAt(NSWindow *w, NSPoint at) {
    if (w.isOpaque || (w.styleMask & NSWindowStyleMaskTitled) || w.backgroundColor.alphaComponent > 0) return false;
    NSView *frameView = w.contentView.superview ?: w.contentView;
    NSView *hit = [frameView hitTest:[frameView convertPoint:at fromView:nil]];
    return !hit || (hit == w.contentView && hit.class == [NSView class] && !hit.layer.contents);
}
bool scripted = false, scriptedDown = false;
// The menu that is open, apart from the menu bar's, in a run with scripted input.
NSMenu *openMenu = nil;
[[maybe_unused]] const bool openMenusFollowed = [] {
    if (!getenv("B32_CLICKS")) return false;
    [NSNotificationCenter.defaultCenter addObserverForName:NSMenuDidBeginTrackingNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        if (note.object != NSApp.mainMenu) openMenu = [note.object retain];
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSMenuDidEndTrackingNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        if (note.object == openMenu) [openMenu autorelease], openMenu = nil;
    }];
    return true;
}();
NSPoint scriptedAt;  // on the screen, from the main display's top left
NSPoint scriptedContent;  // in the window's content, from its top left
NSPoint scriptedAsked;    // the point last asked for, where scriptedContent is where the program put the pointer since
NSPoint contentCorner;    // the content's top left on the screen, at the last scripted event
// Set when the program moved the pointer itself (CGWarpMouseCursorPosition): a program that then moves a pointer of
// its own by each event's movement keeps it where it read the pointer last, before the warp (PTK's captured mouse in
// full screen, Avernum 6: read before its display was up, on the Mac's screen). The next scripted event first sends
// the still movement such a program throws away after its warp (as the warp's own jump), then a long one up and left
// that its pointer stops at the corner, and goes on from the corner: its pointer and the scripted one then agree.
bool warpPending = false;
// The mouse buttons' state as a system-defined event of subtype 7 (NX_SUBTYPE_AUX_MOUSE_BUTTONS), data1 the buttons
// that changed and data2 the buttons down, which the window server sent with each press and release. Quake 3's Mac
// input reads the buttons from these alone and drops the mouse-down and mouse-up events (Ants, at 0x182c80). One is
// posted after each scripted press and release, and after each real one until the host is seen sending its own.
NSInteger buttonsPosted = 0;  // the buttons down in the last one posted here
int ownButtonEvents = 0;      // posted here and not yet taken from the queue
bool hostSendsButtons = false;
void postButtons(NSInteger windowNumber, NSPoint at, NSInteger buttons) {
    NSInteger changed = buttons ^ buttonsPosted;
    if (!changed) return;
    buttonsPosted = buttons;
    NSEvent *e = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:at modifierFlags:0
                                   timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:windowNumber context:nil
                                     subtype:7 data1:changed data2:buttons];
    if (!e) return;
    ownButtonEvents++;
    [NSApp postEvent:e atStart:NO];
}
// WebKit's older web view (WebHTMLView) has an -acceptsFirstMouse: too, and it is NO over a link. The application of a test
// run is in the background, so Play Now on G5's start pages did nothing. As in firstMouseWhenAssumedActive, it is YES
// with B32_ASSUME_ACTIVE. The class comes with WebKit, which may be loaded late.
void webViewTakesFirstClick() {
    static bool done = !getenv("B32_ASSUME_ACTIVE");
    if (done) return;
    Class view = objc_getClass("WebHTMLView");
    if (!view) return;
    done = true;
    if (Method m = class_getInstanceMethod(view, @selector(acceptsFirstMouse:)))
        method_setImplementation(m, imp_implementationWithBlock(^BOOL(NSView *, NSEvent *) { return YES; }));
}
// On a window that toggleFullScreen: grew to the screen's size in a B32_WINDOWED run, its frame before that.
char frameBeforeFullScreen;
// Whether one of the program's classes is behind an object. A class made at run time comes from no image on disk.
bool isProgramsObject(id object) {
    for (Class c = object_getClass(object); c; c = class_getSuperclass(c))
        if (!class_getImageName(c) && strncmp(class_getName(c), "NSKVONotifying_", 15)) return true;
    return false;
}
// The window server's pointer fills a view's tracking areas, and a scripted one is not the window server's. Zen Stones HD
// follows the pointer by such an area alone, and its pointer stayed in the corner. The program's own areas get
// -mouseEntered:, -mouseExited: and -mouseMoved: here. One whose window gives its first responder the movements already
// gets them from the queue.
void fillTrackingAreas(NSWindow *w, NSPoint at, NSEvent *moved) {
    static NSHashTable<NSTrackingArea *> *inside = [[NSHashTable weakObjectsHashTable] retain];
    NSMutableArray<NSView *> *views = [NSMutableArray arrayWithObject:w.contentView.superview ?: w.contentView];
    while (views.count) {
        NSView *v = views.lastObject;
        [views removeLastObject];
        if (v.isHiddenOrHasHiddenAncestor) continue;
        [views addObjectsFromArray:v.subviews];
        for (NSTrackingArea *area in [[v.trackingAreas copy] autorelease]) {
            id owner = area.owner;
            if (!owner || !isProgramsObject(owner)) continue;
            NSRect rect = (area.options & NSTrackingInVisibleRect) ? v.visibleRect : NSIntersectionRect(area.rect, v.visibleRect);
            const bool within = NSMouseInRect([v convertPoint:at fromView:nil], rect, v.isFlipped);
            const bool was = [inside containsObject:area];
            if (within != was) {
                if (within) [inside addObject:area];
                else [inside removeObject:area];
                const SEL call = within ? @selector(mouseEntered:) : @selector(mouseExited:);
                if ((area.options & NSTrackingMouseEnteredAndExited) && [owner respondsToSelector:call]) {
                    NSEvent *crossed = [NSEvent enterExitEventWithType:within ? NSEventTypeMouseEntered : NSEventTypeMouseExited location:at
                                                         modifierFlags:0 timestamp:moved.timestamp windowNumber:w.windowNumber context:nil
                                                           eventNumber:0 trackingNumber:NSInteger(area) userData:nil];
                    [owner performSelector:call withObject:crossed];
                }
            }
            if (within && (area.options & NSTrackingMouseMoved) && !(w.acceptsMouseMovedEvents && w.firstResponder == owner) &&
                [owner respondsToSelector:@selector(mouseMoved:)])
                [owner performSelector:@selector(mouseMoved:) withObject:moved];
        }
    }
}
void postMouse(NSEventType type, CGPoint topLeft, const NSPoint *givenDelta = nullptr);
void postMouse(NSEventType type, CGPoint topLeft, const NSPoint *givenDelta) {
    // From a press to its release the events stay with the window pressed, as the window server's do. FLTK's menus are windows
    // that come up in front at the press, and a release at 20,9 in the menu chose its first item.
    static NSWindow *pressed = nil;
    NSWindow *w = scriptedDown && [NSApp.windows containsObject:pressed] && pressed.isVisible ? pressed : mouseInputWindow();
    if (type == NSEventTypeLeftMouseDown) pressed = w;
    if (!w) return;
    if (warpPending) {
        warpPending = false;
        const NSPoint still = NSZeroPoint, toCorner = NSMakePoint(-20000, -20000);
        postMouse(NSEventTypeMouseMoved, CGPointMake(scriptedContent.x, scriptedContent.y), &still);
        postMouse(NSEventTypeMouseMoved, CGPointZero, &toCorner);
    }
    NSPoint delta = givenDelta ? *givenDelta
                    : scripted  ? NSMakePoint(topLeft.x - scriptedContent.x, topLeft.y - scriptedContent.y)
                                : NSZeroPoint;
    NSRect content = [w contentRectForFrameRect:w.frame];
    NSPoint at = NSMakePoint(topLeft.x, content.size.height - topLeft.y);
    // A point on a sheet in front of the window goes to the sheet (Otis's New Game sheet, not in -orderedWindows),
    // in its own coordinates: the window under it takes no clicks while it is up.
    if (NSWindow *sheet = w.attachedSheet) {
        NSPoint onScreen = [w convertPointToScreen:at];
        if (NSPointInRect(onScreen, sheet.frame)) {
            w = sheet;
            at = [sheet convertPointFromScreen:onScreen];
        }
    }
    if (isClearAt(w, at)) {
        NSPoint onScreen = [w convertPointToScreen:at];
        for (NSWindow *below in visibleWindows())
            if (below != w && !below.ignoresMouseEvents && NSPointInRect(onScreen, below.frame)) {
                NSPoint there = [below convertPointFromScreen:onScreen];
                if (isClearAt(below, there)) continue;
                w = below;
                at = there;
                break;
            }
    }
    scripted = true;
    scriptedContent = scriptedAsked = NSMakePoint(topLeft.x, topLeft.y);
    contentCorner = NSMakePoint(content.origin.x, NSScreen.screens.firstObject.frame.size.height - NSMaxY(content));
    // A window grown in place of full screen has its content under a title bar, and the program places it at the screen's corner.
    if (objc_getAssociatedObject(w, &frameBeforeFullScreen)) contentCorner = NSZeroPoint;
    scriptedAt = NSMakePoint(contentCorner.x + topLeft.x, contentCorner.y + topLeft.y);
    // B32_TRACE_EVENTS=1: each scripted mouse event, and each place the program puts the pointer.
    if (getenv("B32_TRACE_EVENTS")) log("scripted mouse event %d at %.0f,%.0f, moved %.0f,%.0f", int(type), topLeft.x, topLeft.y, delta.x, delta.y);
    if (type == NSEventTypeLeftMouseDown) scriptedDown = true;
    if (type == NSEventTypeLeftMouseUp) scriptedDown = false;
    // As the window server numbers them: one more for each press, the same for its release.
    static NSInteger pressNumber = 1000;
    if (type == NSEventTypeLeftMouseDown || type == NSEventTypeRightMouseDown || type == NSEventTypeOtherMouseDown) pressNumber++;
    // A press soon after another at the same place is the second of a double-click, as the window server counts them.
    static NSInteger clicks = 1;
    static NSTimeInterval lastPress = 0;
    static NSPoint lastPlace = NSZeroPoint;
    if (type == NSEventTypeLeftMouseDown) {
        const NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        const bool again = now - lastPress < NSEvent.doubleClickInterval && fabs(at.x - lastPlace.x) < 4 && fabs(at.y - lastPlace.y) < 4;
        clicks = again ? clicks + 1 : 1;
        lastPress = now, lastPlace = at;
    }
    NSEvent *e = [NSEvent mouseEventWithType:type location:at modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                                windowNumber:w.windowNumber context:nil eventNumber:pressNumber clickCount:clicks pressure:type == NSEventTypeLeftMouseUp ? 0 : 1];
    // The movement goes in the event itself, where -deltaX and -deltaY read it.
    if (CGEventRef cg = e.CGEvent ? CGEventCreateCopy(e.CGEvent) : nullptr) {
        CGEventSetIntegerValueField(cg, kCGMouseEventDeltaX, int64_t(delta.x));
        CGEventSetIntegerValueField(cg, kCGMouseEventDeltaY, int64_t(delta.y));
        // SDL 1.2 reads the button from -buttonNumber, which is 0 for a right press made by +mouseEventWithType:.
        if (type == NSEventTypeRightMouseDown || type == NSEventTypeRightMouseUp || type == NSEventTypeRightMouseDragged)
            CGEventSetIntegerValueField(cg, kCGMouseEventButtonNumber, kCGMouseButtonRight);
        if (NSEvent *withDelta = [NSEvent eventWithCGEvent:cg]) {
            static bool once = false;
            if (!once && (once = true))
                log("scripted events carry their movement (window %ld, given %ld; delta %g,%g)", (long)withDelta.windowNumber,
                    (long)w.windowNumber, withDelta.deltaX, withDelta.deltaY);
            if (withDelta.windowNumber == w.windowNumber) e = withDelta;
        }
        CFRelease(cg);
    }
    if (type == NSEventTypeLeftMouseDown) webViewTakesFirstClick();
    // B32_TRACE_EVENTS=1: the view a scripted press lands on, and the views above it, and whether the window is key.
    static const bool traceEvents = getenv("B32_TRACE_EVENTS") != nullptr;
    if (traceEvents && type == NSEventTypeLeftMouseDown) {
        NSView *frameView = w.contentView.superview ?: w.contentView;
        NSView *hit = [frameView hitTest:[frameView convertPoint:at fromView:nil]];
        NSMutableString *chain = [NSMutableString string];
        for (NSView *v = hit; v; v = v.superview) [chain appendFormat:@" %s", object_getClassName(v)];
        log("scripted press at %.0f,%.0f of '%s' (key %d, main %d, app active %d) hits%s", at.x, at.y, w.title.UTF8String,
            w.isKeyWindow, w.isMainWindow, NSApp.isActive, chain.UTF8String);
        for (NSWindow *other in NSApp.orderedWindows)
            log("    window %s '%s' frame %s visible %d onscreen %d level %ld alpha %.2f", object_getClassName(other),
                other.title.UTF8String, NSStringFromRect(other.frame).UTF8String, other.isVisible, other.isOnActiveSpace,
                (long)other.level, other.alphaValue);
        if (NSApp.modalWindow) log("    an application-modal session is running for '%s'", NSApp.modalWindow.title.UTF8String);
        // The text in the windows in front (an alert's message and buttons).
        for (NSWindow *other in NSApp.orderedWindows) {
            if (other == w || !other.isVisible) continue;
            NSMutableArray<NSView *> *todo = [NSMutableArray arrayWithObject:other.contentView ?: [NSView new]];
            NSMutableString *texts = [NSMutableString string];
            while (todo.count) {
                NSView *v = todo.lastObject;
                [todo removeLastObject];
                [todo addObjectsFromArray:v.subviews];
                if ([v isKindOfClass:[NSTextField class]] && ((NSTextField *)v).stringValue.length)
                    [texts appendFormat:@" [%@]", ((NSTextField *)v).stringValue];
                if ([v isKindOfClass:[NSButton class]] && ((NSButton *)v).title.length) [texts appendFormat:@" <%@>", ((NSButton *)v).title];
            }
            log("    text in %s:%s", object_getClassName(other), texts.UTF8String);
        }
    }
    [NSApp postEvent:e atStart:NO];
    if (type == NSEventTypeMouseMoved) fillTrackingAreas(w, at, e);
    if (type == NSEventTypeLeftMouseDown || type == NSEventTypeLeftMouseUp)
        postButtons(w.windowNumber, at, type == NSEventTypeLeftMouseDown ? (buttonsPosted | 1) : (buttonsPosted & ~NSInteger(1)));
    if (type == NSEventTypeRightMouseDown || type == NSEventTypeRightMouseUp)
        postButtons(w.windowNumber, at, type == NSEventTypeRightMouseDown ? (buttonsPosted | 2) : (buttonsPosted & ~NSInteger(2)));
}
void postKey(NSEventType type, uint16_t code) {
    NSWindow *w = inputWindow();
    // A sheet over the window takes the keys, as it is the key window (Ballerburg's cannon sheet, whose Fire is its
    // Return button: the key went to the castle window under it).
    while (w.attachedSheet) w = w.attachedSheet;
    // A modifier key (Command 55, Shift 56, Caps Lock 57, Option 58, Control 59) alone is a flags-changed event, with
    // its flag set while held, as AppKit gives it.
    static const NSEventModifierFlags kModifierFlags[] = {NSEventModifierFlagCommand, NSEventModifierFlagShift,
                                                          NSEventModifierFlagCapsLock, NSEventModifierFlagOption,
                                                          NSEventModifierFlagControl};
    if (code >= 55 && code <= 59) {
        NSEventModifierFlags flags = type == NSEventTypeKeyDown ? kModifierFlags[code - 55] : 0;
        NSEvent *e = [NSEvent keyEventWithType:NSEventTypeFlagsChanged location:NSZeroPoint modifierFlags:flags
                                     timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber context:nil
                                    characters:@"" charactersIgnoringModifiers:@"" isARepeat:NO keyCode:code];
        [NSApp postEvent:e atStart:NO];
        return;
    }
    // The characters a US keyboard gives for the key: programs reading -characters (Unity) see the key.
    static NSDictionary<NSNumber *, NSString *> *byCode = [@{
        @36 : @"\r", @49 : @" ", @53 : @"\x1b", @48 : @"\t", @51 : @"\x7f",
        @123 : [NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey],
        @124 : [NSString stringWithFormat:@"%C", (unichar)NSRightArrowFunctionKey],
        @125 : [NSString stringWithFormat:@"%C", (unichar)NSDownArrowFunctionKey],
        @126 : [NSString stringWithFormat:@"%C", (unichar)NSUpArrowFunctionKey],
        @0 : @"a", @1 : @"s", @2 : @"d", @3 : @"f", @4 : @"h", @5 : @"g", @6 : @"z", @7 : @"x", @8 : @"c", @9 : @"v",
        @11 : @"b", @12 : @"q", @13 : @"w", @14 : @"e", @15 : @"r", @16 : @"y", @17 : @"t", @31 : @"o", @32 : @"u",
        @34 : @"i", @35 : @"p", @37 : @"l", @38 : @"j", @40 : @"k", @45 : @"n", @46 : @"m"} retain];
    NSString *chars = byCode[@(code)] ?: @"";
    NSEvent *e = [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                              windowNumber:w.windowNumber context:nil characters:chars charactersIgnoringModifiers:chars isARepeat:NO keyCode:code];
    // A posted Return didn't reach a Carbon dialog's default button (CrossCards' New Game: the dialog the key and modal
    // window, a name field focused), so a scripted key that a button of the window has as its key equivalent clicks
    // that button, as the user's key would; a key no button has goes to the queue as before.
    if (type == NSEventTypeKeyDown && w && chars.length) {
        NSMutableArray<NSView *> *views = [NSMutableArray arrayWithObject:w.contentView];
        while (views.count) {
            NSView *v = views.lastObject;
            [views removeLastObject];
            [views addObjectsFromArray:v.subviews];
            if (![v isKindOfClass:NSButton.class]) continue;
            NSButton *button = (NSButton *)v;
            if (button.enabled && !button.hidden && [button.keyEquivalent isEqualToString:chars] && !button.keyEquivalentModifierMask) {
                log("scripted key %u clicks '%s' in '%s'", code, button.title.UTF8String, w.title.UTF8String);
                // From the run loop and not in this block of the main queue: a button may run the whole program (Marble
                // Arena 2's Play), and the queue gives out no other block, and no other input, until this one is over.
                [button retain];
                CFRunLoopPerformBlock(CFRunLoopGetMain(), (__bridge CFArrayRef)@[(__bridge NSString *)kCFRunLoopCommonModes, NSModalPanelRunLoopMode], ^{
                    [button performClick:nil];
                    [button release];
                });
                CFRunLoopWakeUp(CFRunLoopGetMain());
                return;
            }
        }
    }
    [NSApp postEvent:e atStart:NO];
}
void after(double seconds, void (^block)()) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}
void scheduleInput(NSString *spec);
// B32_CLICKS_LIVE=FILE, with B32_CLICKS: lines added to the file while the program runs are input of the same form, their
// times counted from when they are read, so a test can look at a page before it presses anything there.
void followLiveInput(const char *path) {
    static NSUInteger read = 0;
    NSString *file = [@(path) retain];
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 5, NSEC_PER_SEC / 20);
    dispatch_source_set_event_handler(timer, ^{
        NSData *data = [NSData dataWithContentsOfFile:file];
        if (data.length <= read) return;
        NSData *fresh = [data subdataWithRange:NSMakeRange(read, data.length - read)];
        const char *bytes = static_cast<const char *>(fresh.bytes);
        NSUInteger whole = fresh.length;
        while (whole && bytes[whole - 1] != '\n') whole--;  // a line being written waits for its end
        if (!whole) return;
        read += whole;
        scheduleInput([[[NSString alloc] initWithBytes:bytes length:whole encoding:NSUTF8StringEncoding] autorelease]);
    });
    dispatch_resume(timer);
}
void scheduleScriptedInput() {
    static bool done = false;
    const char *spec = getenv("B32_CLICKS");
    if (done || !spec) return;
    done = true;
    // A press on a list in a program that is not the active one only brings it to the front (NSTableView looks for itself, past
    // -acceptsFirstMouse:). A test's program is not the active one while someone uses the Mac, so in a run with scripted
    // input the press goes through (Audio Overload's list of files).
    if (Method m = class_getInstanceMethod(NSTableView.class, NSSelectorFromString(@"_shouldAllowClickThroughForEvent:")))
        method_setImplementation(m, imp_implementationWithBlock(^BOOL(id, NSEvent *) { return YES; }));
    // The controls look at -acceptsFirstMouse:, and a matrix in list mode answers NO (Bones' row numbers).
    for (Class cls : {NSControl.class, NSButton.class, NSMatrix.class, NSSlider.class, NSSegmentedControl.class, NSTextField.class, NSTextView.class})
        class_replaceMethod(cls, @selector(acceptsFirstMouse:), imp_implementationWithBlock(^BOOL(id, NSEvent *) { return YES; }), "c@:@");
    // B32_TRACE_EVENTS=1: each press and release as the application is about to send it on.
    if (getenv("B32_TRACE_EVENTS"))
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp
                                              handler:^NSEvent *(NSEvent *e) {
                                                  log("event %s for '%s' at %.0f,%.0f, taken from the queue",
                                                      e.type == NSEventTypeLeftMouseDown ? "press" : "release", e.window.title.UTF8String ?: "",
                                                      e.locationInWindow.x, e.locationInWindow.y);
                                                  // Who is asked in turn, and whose method answers.
                                                  SEL sel = e.type == NSEventTypeLeftMouseDown ? @selector(mouseDown:) : @selector(mouseUp:);
                                                  NSResponder *r = [e.window.contentView.superview hitTest:e.locationInWindow];
                                                  for (int i = 0; r && i < 8; i++, r = r.nextResponder) {
                                                      Dl_info info = {};
                                                      dladdr(reinterpret_cast<void *>(class_getMethodImplementation(object_getClass(r), sel)), &info);
                                                      log("    %s: %s", object_getClassName(r), info.dli_sname ?: "(the program's)");
                                                  }
                                                  return e;
                                              }];
    scheduleInput(@(spec));
    if (const char *live = getenv("B32_CLICKS_LIVE")) followLiveInput(live);
}
void scheduleInput(NSString *spec) {
    for (NSString *entry in [spec componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        NSArray<NSString *> *parts = [entry componentsSeparatedByString:@":"];
        if (parts.count != 2) continue;
        double when = parts[0].doubleValue;
        NSString *what = parts[1];
        if ([what hasPrefix:@"k"]) {
            NSArray<NSString *> *held = [[what substringFromIndex:1] componentsSeparatedByString:@"*"];
            uint16_t code = uint16_t(held[0].intValue);
            double hold = held.count > 1 ? held[1].doubleValue : 0.1;
            after(when, ^{
                log("scripted key %u for %.1f s (to %p '%s'; key window %p; modal %p; active %d)", code, hold, inputWindow(),
                    inputWindow().title.UTF8String, NSApp.keyWindow, NSApp.modalWindow, NSApp.active);
                postKey(NSEventTypeKeyDown, code);
                after(hold, ^{ postKey(NSEventTypeKeyUp, code); });
            });
            continue;
        }
        // mN,I: item I (from 1) of the menu bar's Nth menu (the application menu is 0) chosen, as a click there would,
        // through the menu's own action (a program's menus in the Mac's menu bar: core/appkit/carbon_ui.mm); the bar's
        // titles are logged.
        if ([what hasPrefix:@"p"]) {  // pN: item N of the next pop-up menu the program shows
            const int item = [what substringFromIndex:1].intValue;
            after(when, ^{ b32::appkit::scriptedMenuItem(item); });
            continue;
        }
        if ([what hasPrefix:@"m"]) {
            NSArray<NSString *> *at = [[what substringFromIndex:1] componentsSeparatedByString:@","];
            if (at.count < 2) continue;
            NSInteger menuIndex = at[0].integerValue, itemIndex = at.lastObject.integerValue;
            after(when, ^{
                NSMutableString *titles = [NSMutableString string];
                for (NSMenuItem *top in NSApp.mainMenu.itemArray) [titles appendFormat:@" '%@'", top.submenu.title ?: top.title];
                log("scripted menu choice %ld,%ld; the menu bar:%s", long(menuIndex), long(itemIndex), titles.UTF8String);
                if (menuIndex < 0 || menuIndex >= NSApp.mainMenu.numberOfItems) return;
                NSMenu *menu = [NSApp.mainMenu itemAtIndex:menuIndex].submenu;
                // mN,I,J: item J of the submenu of item I.
                for (NSUInteger i = 1; menu && i + 1 < at.count; i++) {
                    if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
                    const NSInteger inner = at[i].integerValue;
                    menu = inner >= 1 && inner <= menu.numberOfItems ? [menu itemAtIndex:inner - 1].submenu : nil;
                }
                if (!menu) return;
                if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
                if (itemIndex < 1 || itemIndex > menu.numberOfItems) {
                    // An item it doesn't have: the menu's items listed, to number the next run's choice.
                    NSMutableString *items = [NSMutableString string];
                    for (NSMenuItem *item in menu.itemArray) [items appendFormat:item.enabled || item.isSeparatorItem ? @" '%@'" : @" ('%@')", item.title];  // a dimmed one in brackets
                    log("  no item %ld; the menu:%s", long(itemIndex), items.UTF8String);
                    return;
                }
                log("  choosing '%s'", [menu itemAtIndex:itemIndex - 1].title.UTF8String);
                // From a run-loop block, as macOS 26's menu bar delivers a choice, not from inside this main-queue
                // block: a program that drains the main queue while it quits (Castaway 2) can't from inside one.
                CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ [menu performActionForItemAtIndex:itemIndex - 1]; });
                CFRunLoopWakeUp(CFRunLoopGetMain());
            });
            continue;
        }
        // @x,y: a click at that point of the screen (from the main display's top left), posted to the frontmost window
        // of the application there, whichever is in front of the others: a program with several windows, which
        // move about (Cythera's menu over its backdrop).
        if ([what hasPrefix:@"@"]) {
            // @x,y-x2,y2 is a drag between two points of the screen, in the window at the first (Motor Pants! has four).
            NSArray<NSString *> *points = [[what substringFromIndex:1] componentsSeparatedByString:@"-"];
            NSArray<NSString *> *xy = [points[0] componentsSeparatedByString:@","];
            NSArray<NSString *> *xy2 = [points.lastObject componentsSeparatedByString:@","];
            if (xy.count != 2 || xy2.count != 2) continue;
            CGPoint screenPoint = CGPointMake(xy[0].doubleValue, xy[1].doubleValue);
            CGPoint across = CGPointMake(xy2[0].doubleValue - screenPoint.x, xy2[1].doubleValue - screenPoint.y);
            const bool drag = points.count == 2;
            after(when, ^{
                CGFloat height = NSScreen.screens.firstObject.frame.size.height;
                NSPoint cocoa = NSMakePoint(screenPoint.x, height - screenPoint.y);
                NSWindow *target = nil;
                static const bool traceClicks = getenv("B32_TRACE_EVENTS") != nullptr;
                for (NSWindow *w in visibleWindows())
                    if (NSPointInRect(cocoa, w.frame) && !w.ignoresMouseEvents) {
                        // A clear window is passed over where it is transparent, as the window server passes it.
                        CGImageRef picture = w.opaque ? nullptr : (CGImageRef)w.contentView.layer.contents;
                        if (picture && CFGetTypeID(picture) == CGImageGetTypeID()) {
                            uint8_t pixel[4] = {};
                            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
                            CGContextRef one = CGBitmapContextCreate(pixel, 1, 1, 8, 4, space, uint32_t(kCGImageAlphaPremultipliedLast));
                            CGColorSpaceRelease(space);
                            CGContextDrawImage(one, CGRectMake(w.frame.origin.x - cocoa.x, w.frame.origin.y - cocoa.y, w.frame.size.width, w.frame.size.height), picture);
                            CGContextRelease(one);
                            if (traceClicks) log("    over a clear window %s: alpha %d there", NSStringFromRect(w.frame).UTF8String, pixel[3]);
                            if (!pixel[3]) continue;
                        }
                        target = w;
                        break;
                    }
                // An open drawer's window says it is not visible (Fish has three).
                if (!target)
                    for (NSWindow *w in NSApp.windows)
                        if ([NSStringFromClass(w.class) isEqualToString:@"NSDrawerWindow"] && w.windowNumber > 0 && NSPointInRect(cocoa, w.frame)) target = w;
                if (!target) {
                    log("scripted click at screen %.0f,%.0f: no visible window there; the application's windows:", screenPoint.x, screenPoint.y);
                    for (NSWindow *w in NSApp.windows)
                        log("    %s '%s' frame %s visible %d level %ld", object_getClassName(w), w.title.UTF8String,
                            NSStringFromRect(w.frame).UTF8String, w.visible, (long)w.level);
                    return;
                }
                // On a title bar button (close, minimize, zoom): the button is pressed, as a click there does; a posted
                // event never reaches it.
                for (NSWindowButton kind : {NSWindowCloseButton, NSWindowMiniaturizeButton, NSWindowZoomButton}) {
                    NSButton *button = [target standardWindowButton:kind];
                    if (!button || button.hidden) continue;
                    if (NSPointInRect(cocoa, [target convertRectToScreen:[button convertRect:button.bounds toView:nil]])) {
                        log("scripted click at screen %.0f,%.0f: '%s', its title bar button %ld", screenPoint.x, screenPoint.y,
                            target.title.UTF8String, (long)kind);
                        [button performClick:nil];
                        return;
                    }
                }
                NSRect content = [target contentRectForFrameRect:target.frame];
                CGPoint local = CGPointMake(cocoa.x - content.origin.x, NSMaxY(content) - cocoa.y);
                log("scripted click at screen %.0f,%.0f: '%s' at %.0f,%.0f", screenPoint.x, screenPoint.y, target.title.UTF8String, local.x, local.y);
                // A button in a drawer is pressed itself: its tracking there ends without the action on a posted release.
                if ([NSStringFromClass(target.class) isEqualToString:@"NSDrawerWindow"]) {
                    NSView *frameView = target.contentView.superview ?: target.contentView;
                    NSView *hit = [frameView hitTest:[frameView convertPoint:[target convertPointFromScreen:cocoa] fromView:nil]];
                    if ([hit isKindOfClass:NSButton.class]) return [(NSButton *)hit performClick:nil];
                }
                screenClickWindow = target;
                postMouse(NSEventTypeMouseMoved, local);
                after(0.15, ^{ screenClickWindow = target; postMouse(NSEventTypeMouseMoved, local); });
                after(0.3, ^{ screenClickWindow = target; postMouse(NSEventTypeLeftMouseDown, local); });
                CGPoint end = drag ? CGPointMake(local.x + across.x, local.y + across.y) : local;
                for (int i = 1; drag && i <= 10; i++) {
                    CGPoint p = CGPointMake(local.x + across.x * i / 10, local.y + across.y * i / 10);
                    after(0.3 + 0.025 * i, ^{ screenClickWindow = target; postMouse(NSEventTypeLeftMouseDragged, p); });
                }
                after(0.6, ^{ screenClickWindow = target; postMouse(NSEventTypeLeftMouseUp, end); screenClickWindow = nil; });
            });
            continue;
        }
        // ~x,y: the pointer moves there and nothing is pressed.
        if ([what hasPrefix:@"~"]) {
            NSArray<NSString *> *xy = [[what substringFromIndex:1] componentsSeparatedByString:@","];
            if (xy.count != 2) continue;
            CGPoint to = CGPointMake(xy[0].doubleValue, xy[1].doubleValue);
            after(when, ^{
                log("scripted move to %.0f,%.0f", to.x, to.y);
                // With the button held by a press before it, a move is a drag, so a press and moves draw any path.
                postMouse(scriptedDown ? NSEventTypeLeftMouseDragged : NSEventTypeMouseMoved, to);
            });
            continue;
        }
        // wN: the wheel turned by N lines, up when positive, at the pointer.
        if ([what hasPrefix:@"w"]) {
            const int lines = [what substringFromIndex:1].intValue;
            after(when, ^{
                NSWindow *w = mouseInputWindow();
                NSRect content = [w contentRectForFrameRect:w.frame];
                CGEventRef turn = CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitLine, 1, lines);
                if (!turn) return;
                CGEventSetLocation(turn, CGPointMake(content.origin.x + scriptedContent.x,
                                                     NSScreen.screens.firstObject.frame.size.height - NSMaxY(content) + scriptedContent.y));
                CGEventSetIntegerValueField(turn, kCGMouseEventWindowUnderMousePointer, w.windowNumber);
                CGEventSetIntegerValueField(turn, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, w.windowNumber);
                log("scripted wheel %d", lines);
                [NSApp postEvent:[NSEvent eventWithCGEvent:turn] atStart:NO];
                CFRelease(turn);
            });
            continue;
        }
        // WTITLE: the window with that title (an underscore for a space) brought to the front, for the presses after it.
        if ([what hasPrefix:@"W"]) {
            NSString *title = [[what substringFromIndex:1] stringByReplacingOccurrencesOfString:@"_" withString:@" "];
            after(when, ^{
                NSWindow *found = nil;
                for (NSWindow *w in NSApp.windows)
                    if (!found && w.visible && [w.title hasPrefix:title]) found = w;
                log("scripted window '%s'%s", title.UTF8String, found ? "" : ": none by that title");
                [found makeKeyAndOrderFront:nil];
                // While another program is the active one no window becomes key, and the notice is posted all the same.
                if (found && !found.keyWindow) [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeKeyNotification object:found];
            });
            continue;
        }
        // bTITLE: the button with that title in the input window, an underscore for a space (bRun_Sync), pressed directly.
        if ([what hasPrefix:@"b"]) {
            NSString *title = [[what substringFromIndex:1] stringByReplacingOccurrencesOfString:@"_" withString:@" "];
            after(when, ^{
                NSMutableArray<NSWindow *> *windows = [NSMutableArray arrayWithObject:inputWindow() ?: [[NSWindow new] autorelease]];
                [windows addObjectsFromArray:visibleWindows()];  // a panel's button, when the program is not the active one
                for (NSWindow *w in windows) {
                    NSView *top = w.contentView.superview ?: w.contentView;
                    NSMutableArray<NSView *> *views = top ? [NSMutableArray arrayWithObject:top] : [NSMutableArray array];
                    for (NSUInteger i = 0; i < views.count; i++) {
                        NSButton *button = (NSButton *)views[i];
                        if ([button isKindOfClass:NSButton.class] && [button.title isEqualToString:title] && button.enabled && !button.hiddenOrHasHiddenAncestor) {
                            log("scripted press of the button '%s' in '%s'", title.UTF8String, w.title.UTF8String ?: "");
                            // From a run-loop block, not from inside this main-queue one, which an alert that the press opens
                            // would hold up with all the input after it (Copper).
                            CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ [button performClick:nil]; });
                            return CFRunLoopWakeUp(CFRunLoopGetMain());
                        }
                        [views addObjectsFromArray:views[i].subviews];
                    }
                }
                log("scripted press: no button '%s' in the application's %lu windows", title.UTF8String, (unsigned long)windows.count - 1);
            });
            continue;
        }
        // fX,Y: the files of B32_DROP_FILE (more than one with a line break between) dropped there, as from the Finder. fX,Y*N: only
        // the Nth of them. fX,Y,C: in the window's child window C (1 is the first), such as a drawer.
        if ([what hasPrefix:@"f"]) {
            NSArray<NSString *> *xy = [[what substringFromIndex:1] componentsSeparatedByString:@","];
            const char *files = getenv("B32_DROP_FILE");
            if (xy.count < 2 || !files) continue;
            NSArray<NSString *> *paths = [@(files) componentsSeparatedByString:@"\n"];
            if (NSRange star = [what rangeOfString:@"*"]; star.location != NSNotFound) {
                const NSInteger which = [what substringFromIndex:star.location + 1].integerValue;
                if (which < 1 || which > NSInteger(paths.count)) continue;
                paths = @[ paths[NSUInteger(which - 1)] ];
            }
            after(when, ^{
                NSWindow *w = inputWindow();
                if (xy.count == 3 && xy[2].integerValue >= 1 && xy[2].integerValue <= NSInteger(w.childWindows.count)) w = w.childWindows[NSUInteger(xy[2].integerValue - 1)];
                b32::appkit::testFileDrop(w, NSMakePoint(xy[0].doubleValue, NSMaxY(w.contentLayoutRect) - xy[1].doubleValue), paths);
            });
            continue;
        }
        // sN: item N of the menu of the program's item in the menu bar (NSStatusItem), sN,M item M of its submenu. s99 only lists it.
        if ([what hasPrefix:@"s"]) {
            NSArray<NSString *> *at = [[what substringFromIndex:1] componentsSeparatedByString:@","];
            after(when, ^{
                for (NSWindow *w in NSApp.windows) {
                    if (std::strcmp(object_getClassName(w), "NSStatusBarWindow")) continue;
                    NSStatusItem *item = [w valueForKey:@"statusItem"];
                    NSMenu *menu = item.menu;
                    for (NSUInteger i = 0; menu && i < at.count; i++) {
                        if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
                        [menu update];
                        const NSInteger index = at[i].integerValue - 1;
                        if (index < 0 || index >= menu.numberOfItems) {
                            NSMutableString *items = [NSMutableString string];
                            for (NSMenuItem *one in menu.itemArray) [items appendFormat:one.enabled || one.isSeparatorItem ? @" '%@'" : @" ('%@')", one.title];
                            log("the menu bar item '%s': no item %ld; its menu:%s", (item.button.title ?: @"").UTF8String, long(index + 1), items.UTF8String);
                            return;
                        }
                        if (i + 1 < at.count) {
                            menu = [menu itemAtIndex:index].submenu;
                            continue;
                        }
                        log("the menu bar item: choosing '%s'", [menu itemAtIndex:index].title.UTF8String);
                        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ [menu performActionForItemAtIndex:index]; });
                        return CFRunLoopWakeUp(CFRunLoopGetMain());
                    }
                    if (!menu) log("the menu bar item '%s' has no menu", (item.button.title ?: @"").UTF8String);
                    return;
                }
                log("no item of the program's in the menu bar");
            });
            continue;
        }
        // v: the window's views, logged.
        if ([what isEqualToString:@"v"]) {
            after(when, ^{
                NSWindow *w = inputWindow();
                SEL describe = NSSelectorFromString(@"_subtreeDescription");
                NSView *all = w.contentView.superview ?: w.contentView;  // the title bar and toolbar too
                if ([all respondsToSelector:describe]) log("views of '%s':\n%s", w.title.UTF8String, [[all performSelector:describe] UTF8String]);
            });
            continue;
        }
        // oTITLE: the item with that title chosen in the first pop-up menu that has it, as bTITLE. An open menu takes no scripted
        // keys or presses. With no such pop-up button, the item of the menu that is open (iFileX draws its pop-ups and opens a menu).
        if ([what hasPrefix:@"o"]) {
            NSString *title = [[what substringFromIndex:1] stringByReplacingOccurrencesOfString:@"_" withString:@" "];
            after(when, ^{
                for (NSWindow *w in visibleWindows()) {
                    NSMutableArray<NSView *> *views = [NSMutableArray arrayWithObject:w.contentView.superview ?: w.contentView];
                    for (NSUInteger i = 0; i < views.count; i++) {
                        NSPopUpButton *popUp = (NSPopUpButton *)views[i];
                        NSInteger at = -1;  // spaces at the ends of a title left out: Hewbo's converter indents its formats
                        if ([popUp isKindOfClass:NSPopUpButton.class])
                            for (NSInteger n = 0; n < popUp.numberOfItems && at < 0; n++)
                                if ([[[popUp itemAtIndex:n].title stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] isEqualToString:title]) at = n;
                        if (at >= 0 && popUp.enabled && !popUp.hiddenOrHasHiddenAncestor) {
                            log("scripted choice of '%s' in a pop-up menu of '%s'", title.UTF8String, w.title.UTF8String ?: "");
                            CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                                NSMenuItem *item = [popUp itemAtIndex:at];
                                [popUp selectItemAtIndex:at];
                                if (item.action) [NSApp sendAction:item.action to:item.target from:item];
                                else [popUp sendAction:popUp.action to:popUp.target];
                            });
                            return CFRunLoopWakeUp(CFRunLoopGetMain());
                        }
                        [views addObjectsFromArray:views[i].subviews];
                    }
                }
                if (NSMenu *menu = openMenu)
                    for (NSInteger n = 0; n < menu.numberOfItems; n++)
                        if ([[[menu itemAtIndex:n].title stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] isEqualToString:title]) {
                            log("scripted choice of '%s' in the open menu", title.UTF8String);
                            [menu cancelTracking];
                            CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ [menu performActionForItemAtIndex:n]; });
                            return CFRunLoopWakeUp(CFRunLoopGetMain());
                        }
                log("scripted choice: no pop-up menu with '%s'", title.UTF8String);
            });
            continue;
        }
        // rx,y: the right button.
        const bool right = [what hasPrefix:@"r"];
        if (right) what = [what substringFromIndex:1];
        const NSEventType down = right ? NSEventTypeRightMouseDown : NSEventTypeLeftMouseDown,
                          up = right ? NSEventTypeRightMouseUp : NSEventTypeLeftMouseUp,
                          dragged = right ? NSEventTypeRightMouseDragged : NSEventTypeLeftMouseDragged;
        // x,y*SECONDS: the button is held that long before it is let go (a slow program reads the button's state some
        // frames after the press: Adobe AIR).
        double held = 0.3;
        if (NSRange star = [what rangeOfString:@"*"]; star.location != NSNotFound) {
            held = std::max(0.05, [what substringFromIndex:star.location + 1].doubleValue);
            what = [what substringToIndex:star.location];
        }
        // The drag's two ends are parted by a '-' after a digit; a '-' after the comma is a negative number: a point
        // above the content, in the window's toolbar (Zoltan!'s question box at 150,-34).
        NSMutableArray<NSString *> *ends = [NSMutableArray arrayWithObject:what];
        for (NSUInteger i = 1; i < what.length; i++)
            if ([what characterAtIndex:i] == '-' && isdigit([what characterAtIndex:i - 1])) {
                ends = [NSMutableArray arrayWithObjects:[what substringToIndex:i], [what substringFromIndex:i + 1], nil];
                break;
            }
        NSArray<NSString *> *xy = [ends[0] componentsSeparatedByString:@","];
        NSArray<NSString *> *xy2 = ends.count > 1 ? [ends[1] componentsSeparatedByString:@","] : xy;
        if (xy.count != 2 || xy2.count != 2) continue;
        CGPoint from = CGPointMake(xy[0].doubleValue, xy[1].doubleValue), to = CGPointMake(xy2[0].doubleValue, xy2[1].doubleValue);
        after(when, ^{
            log("scripted %s%s at %.0f,%.0f", right ? "right " : "", ends.count > 1 ? "drag" : "click", from.x, from.y);
            if (!right && ends.count == 1)
                if (NSButton *button = panelButtonAt(from)) {
                    log("  its button '%s' pressed directly", button.title.UTF8String ?: "");
                    return [button performClick:nil];
                }
            // The pointer rests on the spot for a moment first: UIs that pick their control from the pointer's
            // place each frame (Unity's) see it there before the press.
            postMouse(NSEventTypeMouseMoved, from);
            after(0.15, ^{ postMouse(NSEventTypeMouseMoved, from); });
            after(0.3, ^{ postMouse(down, from); });
            const int steps = 10;
            for (int i = 1; i <= steps; i++) {
                CGPoint p = CGPointMake(from.x + (to.x - from.x) * i / steps, from.y + (to.y - from.y) * i / steps);
                after(0.3 + 0.025 * i, ^{ postMouse(ends.count > 1 ? dragged : NSEventTypeMouseMoved, p); });
            }
            after(0.3 + held, ^{ postMouse(up, to); });
        });
    }
}
}  // namespace
// A Unity player with its cursor locked puts the pointer in the middle once, disconnects it from the mouse and turns the
// view by the movement. It has no pointer to find again, and the jump to the corner turned the view of Jason vs. Zombies
// upside down.
bool b32::appkit::scriptedPointerWarped(double x, double y) {
    // Without scripted input the Mac's pointer moves. A test run never moves it, as someone may be using the Mac.
    static const bool scriptedRun = getenv("B32_CLICKS") != nullptr;
    if (!scriptedRun) return false;
    static const bool unity = [] {
        // B32_CLICKS_NO_CORNER=1: no jump for other programs that turn a view by the movement (Destination: Treasure Island).
        if (getenv("B32_CLICKS_NO_CORNER")) return true;
        NSString *contents = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents"];
        for (NSString *data in @[ @"Data/mainData", @"Resources/Data/mainData" ])
            if ([NSFileManager.defaultManager fileExistsAtPath:[contents stringByAppendingPathComponent:data]]) return true;
        return false;
    }();
    if (unity) return true;
    warpPending = true;
    if (scripted) {
        scriptedAt = NSMakePoint(x, y);
        scriptedContent = NSMakePoint(x - contentCorner.x, y - contentCorner.y);
    }
    if (getenv("B32_TRACE_EVENTS")) log("the program put the pointer at %.0f,%.0f", x, y);
    return true;
}
bool b32::appkit::scriptedContentPoint(double &x, double &y) {
    if (!scripted) return false;
    x = scriptedAsked.x;
    y = scriptedAsked.y;
    return true;
}
// A press of the primary button, latched as the application takes it from its queue (a local monitor) until the next
// button-state query: Adobe AIR's player reads GetCurrentEventButtonState some frames after the press, and under
// emulation a click of a tenth of a second was over by then (Offspring Fling's PLAY! took a 2 s press).
namespace {
std::atomic<bool> pressLatched{false};
void latchPresses() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^NSEvent *(NSEvent *event) {
            pressLatched = true;
            return event;
        }];
        NSEventMask presses = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp | NSEventMaskRightMouseDown |
                              NSEventMaskRightMouseUp | NSEventMaskOtherMouseDown | NSEventMaskOtherMouseUp;
        [NSEvent addLocalMonitorForEventsMatchingMask:presses | NSEventMaskSystemDefined handler:^NSEvent *(NSEvent *event) {
            if (event.type == NSEventTypeSystemDefined) {
                if (event.subtype == 7) {
                    if (ownButtonEvents > 0) ownButtonEvents--;
                    else hostSendsButtons = true;
                }
            } else if (!scripted && !hostSendsButtons) {
                postButtons(event.windowNumber, event.locationInWindow, NSInteger(NSEvent.pressedMouseButtons));
            }
            return event;
        }];
    });
}
}  // namespace
bool b32::appkit::takeLatchedPress() { return pressLatched.exchange(false); }
bool b32::appkit::scriptedPointer(double &x, double &y, bool &down) {
    if (!scripted) return false;
    x = scriptedAt.x;
    y = scriptedAt.y;
    down = scriptedDown;
    return true;
}
namespace {
// Scheduled when the shell starts; the main queue runs once the guest's event loop does.
__attribute__((constructor)) void scheduleAtStart() { scheduleScriptedInput(); }
// NSGrayFrame, the frame view of 10.4's utility and HUD panels, is gone from AppKit; a guest frame view built on it
// (iLifeControls' NFHUDFrame, which its NFHUDWindow returns from +frameViewClassForStyleMask:, in HexAddict) gets
// NSThemeFrame, the frame view of every titled window today, under the name B32Compat_NSGrayFrame that the bridge
// looks up first for a class the host lacks.
__attribute__((constructor)) void grayFrameStandIn() {
    Class theme = objc_getClass("NSThemeFrame");
    if (!theme || objc_getClass("B32Compat_NSGrayFrame")) return;
    if (Class gray = objc_allocateClassPair(theme, "B32Compat_NSGrayFrame", 0)) objc_registerClassPair(gray);
}
// B32_ASSUME_ACTIVE=1: a click on a window of the application, which is in the background during a test run, is
// a click for the view under it too, not only the one that would bring the application forward (SDL 2.0.3's view
// doesn't take that first click: Tales from the Borderlands never heard a scripted click).
__attribute__((constructor)) void firstMouseWhenAssumedActive() {
    if (!getenv("B32_ASSUME_ACTIVE")) return;
    Method m = class_getInstanceMethod([NSView class], @selector(acceptsFirstMouse:));
    method_setImplementation(m, imp_implementationWithBlock(^BOOL(NSView *, NSEvent *) { return YES; }));
}
// B32_AUTO_OK=1 (as for Carbon dialogs, core/appkit/carbon_ui.mm): -[NSAlert runModal] logs the alert and answers
// its first button without showing it, for a test run with no one at the screen, where scripted input doesn't
// reach a modal alert of an inactive application. Replaced in AppKit itself, since a guest may run it through
// an NSInvocation (StarCraft 1.18).
__attribute__((constructor)) void autoAnswerAlerts() {
    if (!getenv("B32_AUTO_OK")) return;
    Method m = class_getInstanceMethod([NSAlert class], @selector(runModal));
    method_setImplementation(m, imp_implementationWithBlock(^NSModalResponse(NSAlert *alert) {
        b32::log("B32_AUTO_OK: answering \"%s\" (%s) with its first button", alert.messageText.UTF8String,
                 alert.informativeText.UTF8String);
        return NSAlertFirstButtonReturn;
    }));
}
}  // namespace

namespace {
void startWindowDumps();
void latchPresses();
}
// Also where window dumps start for a program that makes its application itself, not through NSApplicationMain (Adobe
// AIR's runtime).
// A guest subclass's [super sharedApplication] (OmniAppKit's OAApplication) runs NSApplication's, on the subclass.
B32_OVERRIDE_WHEN_SUPER(isApplicationClass, "sharedApplication") {
    id application;
    if (o.superClass) {
        Class lookup = class_isMetaClass(o.superClass) ? o.superClass : object_getClass(o.superClass);
        application = ((id(*)(id, SEL))class_getMethodImplementation(lookup, o.sel))(o.receiver, o.sel);
    } else {
        application = [(Class)o.receiver sharedApplication];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        startWindowDumps();
        latchPresses();
    });
    static bool watching = false;
    if (getenv("B32_TRACE_WINDOWS") && !watching) {
        watching = true;
        for (NSNotificationName name in @[ NSApplicationWillFinishLaunchingNotification, NSApplicationDidFinishLaunchingNotification ])
            [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
                log("%s (delegate %s)", note.name.UTF8String, object_getClassName(NSApp.delegate));
            }];
    }
    updateNSApp(o.bridge);
    o.c.ret(o.bridge.toGuest(application));
}

// -[NSApplication terminate:] sent by the guest: AppKit's own, with the guest's views left undrawn while it runs
// (guestTerminateDepth, Dispatch.mm). If it returns, the quit was cancelled, and they are drawn again.
namespace {
bool isApplication(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSApplication class]]; }
}  // namespace
B32_OVERRIDE_WHEN_SUPER(isApplication, "terminate:") {
    id sender = o.bridge.toHost(o.args.u32());
    Class lookup = o.superClass ? o.superClass : object_getClass(o.receiver);
    auto terminate = (void (*)(id, SEL, id))class_getMethodImplementation(lookup, o.sel);
    b32::objc::guestTerminateDepth++;
    terminate(o.receiver, o.sel, sender);
    b32::objc::guestTerminateDepth--;
}

// B32_ASSUME_ACTIVE=1: the application says it is active though another one is in front. A program started
// for a test without taking the screen stays inactive, and a Unity player then pauses itself (it asks
// isActive on every tick and draws nothing).
namespace {
bool assumeActive(id receiver) {
    static const bool on = getenv("B32_ASSUME_ACTIVE") != nullptr;
    return on && !object_isClass(receiver) && [receiver isKindOfClass:[NSApplication class]];
}
}  // namespace
B32_OVERRIDE_WHEN(assumeActive, "isActive") { o.c.ret(1u); }
// The application does become active for a moment when it starts and then resigns, as another is in front. Each
// resign is answered with a new NSApplicationDidBecomeActiveNotification: BlitzMax's application delegate turns the
// resign into EVENT_APPSUSPEND, and CounterStrike2D took no clicks while suspended.
namespace {
__attribute__((constructor)) void reactivateAfterResign() {
    if (!getenv("B32_ASSUME_ACTIVE")) return;
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidResignActiveNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (NSApp.active) return;
            [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidBecomeActiveNotification object:NSApp];
        });
    }];
}
}  // namespace
// With it, the frontmost visible window says it is key and main, as it would be in the active application: G5's KD
// layer (Stand O'Food 3) waits while its window isn't key, and PTK while it isn't main.
namespace {
bool assumeKeyWindow(id receiver) {
    static const bool on = getenv("B32_ASSUME_ACTIVE") != nullptr;
    if (!on || object_isClass(receiver) || ![receiver isKindOfClass:[NSWindow class]] || NSApp.isActive) return false;
    for (NSWindow *w in NSApp.orderedWindows)
        if (w.isVisible && !w.ignoresMouseEvents && w.alphaValue > 0) return w == receiver;
    return false;
}
}  // namespace
B32_OVERRIDE_WHEN_SUPER(assumeKeyWindow, "isKeyWindow", "isMainWindow") { o.c.ret(1u); }
// With it, a window that hides while another application is in front stays. Deep Voyage's was gone ten seconds into a test
// run, though it went on drawing.
namespace {
bool assumeStaysVisible(id receiver) {
    static const bool on = getenv("B32_ASSUME_ACTIVE") != nullptr;
    return on && !object_isClass(receiver) && [receiver isKindOfClass:[NSWindow class]];
}
}  // namespace
B32_OVERRIDE_WHEN_SUPER(assumeStaysVisible, "setHidesOnDeactivate:") { ((NSWindow *)o.receiver).hidesOnDeactivate = NO; }
// The events the queue gives out, for the record of keys (GetKeys, the HID keyboard) and the HID mouse. A local monitor sees
// an event only in -[NSApplication sendEvent:], and Unity 1.x's application class keeps a key press in play from its super's
// (Phoenix Final's menu did not answer Return).
namespace {
NSMutableArray *dequeueObservers = nil;
NSEvent *(*hostNextEvent)(id, SEL, NSEventMask, NSDate *, NSRunLoopMode, BOOL);
NSEvent *observedNextEvent(id self, SEL _cmd, NSEventMask mask, NSDate *until, NSRunLoopMode mode, BOOL dequeue) {
    NSEvent *event = hostNextEvent(self, _cmd, mask, until, mode, dequeue);
    if (event && dequeue)
        for (void (^see)(NSEvent *) in dequeueObservers) see(event);
    return event;
}
}  // namespace
void b32::appkit::observeDequeuedEvents(void (^see)(NSEvent *event)) {
    void (^kept)(NSEvent *) = [see copy];
    void (^install)() = ^{
        if (!dequeueObservers) {
            dequeueObservers = [[NSMutableArray alloc] init];
            Method m = class_getInstanceMethod([NSApplication class], @selector(nextEventMatchingMask:untilDate:inMode:dequeue:));
            hostNextEvent = reinterpret_cast<decltype(hostNextEvent)>(method_getImplementation(m));
            method_setImplementation(m, reinterpret_cast<IMP>(observedNextEvent));
        }
        // A new array, as an observer may be added while the last event is being shown.
        NSMutableArray *next = [dequeueObservers mutableCopy];
        [next addObject:kept];
        dequeueObservers = next;
        [kept release];
    };
    if (NSThread.isMainThread) install();
    else dispatch_async(dispatch_get_main_queue(), install);
}
// A release in the content of a window with a title bar goes on to the window, as the press did. Today's
// -[NSTitledFrame mouseUp:] can keep it (the frame is in the responder chain between the views and the window), and a
// program whose window class handles the mouse then has its button held for good: no button of G5's games could be
// pressed in a window (KDMainWindow: Stand O'Food 3, Supermarket Management).
namespace {
void (*hostFrameMouseUp)(id, SEL, NSEvent *);
void frameMouseUp(id self, SEL _cmd, NSEvent *event) {
    NSWindow *window = ((NSView *)self).window;
    bool guest = false;
    for (Class k = object_getClass(window); k && k != [NSWindow class] && !guest; k = class_getSuperclass(k))
        guest = Bridge::shared() && Bridge::shared()->isShadowClass(k);
    if (guest && window.contentView && NSPointInRect(event.locationInWindow, window.contentView.frame)) return [window mouseUp:event];
    hostFrameMouseUp(self, _cmd, event);
}
[[maybe_unused]] const bool releasesReachWindows = [] {
    Class frame = objc_getClass("NSTitledFrame");
    Method m = frame ? class_getInstanceMethod(frame, @selector(mouseUp:)) : nullptr;
    if (!m) return false;
    hostFrameMouseUp = reinterpret_cast<void (*)(id, SEL, NSEvent *)>(method_getImplementation(m));
    class_replaceMethod(frame, @selector(mouseUp:), reinterpret_cast<IMP>(frameMouseUp), "v@:@");
    return true;
}();
}  // namespace
// +[NSEvent pressedMouseButtons] in a scripted run is the scripted button: the host's is the real mouse's, up all the
// while, and G5's engine reads it at each movement and drops the press (Stand O'Food 3, Supermarket Management).
namespace {
bool isEventClassInScript(id receiver) { return scripted && object_isClass(receiver) && [(Class)receiver isSubclassOfClass:[NSEvent class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isEventClassInScript, "pressedMouseButtons") { o.c.ret(scriptedDown ? 1u : 0u); }
// With it, a key event the guest passes to -[NSApplication sendEvent:] goes to the window it was made for: AppKit gives
// it to the key window, and the application in the background has none (GLFW 2's event loop, Pax Britannica).
B32_OVERRIDE_WHEN_SUPER(assumeActive, "sendEvent:") {
    NSEvent *event = (NSEvent *)o.bridge.toHost(o.args.ptr());
    NSEventType type = event ? event.type : NSEventTypeApplicationDefined;
    bool key = type == NSEventTypeKeyDown || type == NSEventTypeKeyUp || type == NSEventTypeFlagsChanged;
    if (key && !NSApp.keyWindow && event.window) {
        [event.window sendEvent:event];
        return;
    }
    Class lookup = o.superClass ? o.superClass : object_getClass(o.receiver);
    ((void (*)(id, SEL, id))class_getMethodImplementation(lookup, o.sel))(o.receiver, o.sel, event);
}
// -[NSView getRectsBeingDrawn:(const NSRect **)rects count:(NSInteger *)count]: the host's list of rects is its own
// memory, in doubles; the guest gets them as its own NSRects (four floats each) in a block of its memory kept for
// the purpose, valid until the next call, as the real list is valid during -drawRect:. Adobe AIR's view asks.
namespace {
bool isView(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSView class]]; }
}  // namespace
// -[NSView addCursorRect:cursor:]: an early SDL 2 hides the pointer from -windowDidUpdate:, which AppKit sends after every
// event, with a new cursor each time that is allocated and never initialized. Today's AppKit answers each new area under
// the pointer with another event, and SDL's loop over the events never came to an end (Sacra Terra: Kiss of Death, with
// the pointer over its window). A repeat of such an area within a quarter of a second is left out. A cursor with an
// image is added every time, as a view's -resetCursorRects needs.
B32_OVERRIDE_WHEN_SUPER(isView, "addCursorRect:cursor:") {
    CGFloat v[4];
    for (CGFloat &each : v) each = o.args.f32();
    NSRect rect = NSMakeRect(v[0], v[1], v[2], v[3]);
    NSCursor *cursor = (NSCursor *)o.bridge.toHost(o.args.ptr());
    if (cursor && !cursor.image) {
        static NSView *lastView = nil;  // not retained, only compared
        static NSRect lastRect;
        static NSTimeInterval lastTime = 0;
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        if (lastView == o.receiver && NSEqualRects(lastRect, rect) && now - lastTime < 0.25) return;
        lastView = o.receiver;
        lastRect = rect;
        lastTime = now;
    }
    Class lookup = o.superClass ? o.superClass : object_getClass(o.receiver);
    ((void (*)(id, SEL, NSRect, NSCursor *))class_getMethodImplementation(lookup, o.sel))(o.receiver, o.sel, rect, cursor);
}
// -[NSAffineTransform set] while a view draws: the transform put in place of the current one, over the window's coordinates as when a
// window's views all drew on the window. Today a view draws on a layer, its own or that of a view around it, and the transform is
// taken over that. SpaghettiMazeMaker puts its maze where the view is in the window, and it came up and to the right by as much.
namespace {
bool isAffineTransform(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSAffineTransform class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isAffineTransform, "set") {
    auto *transform = (NSAffineTransform *)o.receiver;
    NSView *drawn = NSView.focusView;
    while (drawn && !drawn.layer && drawn.superview) drawn = drawn.superview;
    if (!drawn.window || !NSGraphicsContext.currentContextDrawingToScreen) return [transform set];
    const NSPoint corner = [drawn convertRect:drawn.bounds toView:nil].origin;
    NSAffineTransform *moved = [[transform copy] autorelease], *back = [NSAffineTransform transform];
    [back translateXBy:-corner.x yBy:-corner.y];
    [moved appendTransform:back];
    [moved set];
}
// -[NSView setFrame:] with a negative width or height: an empty view at the origin asked for. Today's AppKit turns the rectangle
// over instead, which moves the view. iconCompo gives a list the height of the pane around it less its toolbar's, -20 when the
// pane is small, each time the list's frame changes, and never came to an end.
B32_OVERRIDE_WHEN_SUPER(isView, "setFrame:") {
    NSRect r;
    r.origin.x = o.args.f32(), r.origin.y = o.args.f32();
    r.size.width = std::max(0.f, o.args.f32()), r.size.height = std::max(0.f, o.args.f32());
    if (Class superClass = o.superClass) reinterpret_cast<void (*)(id, SEL, NSRect)>(class_getMethodImplementation(superClass, o.sel))(o.receiver, o.sel, r);
    else [(NSView *)o.receiver setFrame:r];
}
B32_OVERRIDE_WHEN_SUPER(isView, "getRectsBeingDrawn:count:") {
    GuestAddr rectsOut = o.args.ptr(), countOut = o.args.ptr();
    const NSRect *rects = nullptr;
    NSInteger count = 0;
    // To super too: Mandelbrot's FireMonkey view has its own method, which starts with NSView's.
    const Class lookup = o.superClass ? o.superClass : object_getClass(o.receiver);
    reinterpret_cast<void (*)(id, SEL, const NSRect **, NSInteger *)>(class_getMethodImplementation(lookup, o.sel))(o.receiver, o.sel, &rects, &count);
    static std::mutex lock;
    static GuestAddr block = 0;
    static uint32_t capacity = 0;
    std::lock_guard guard(lock);
    if (count > 0 && uint32_t(count) > capacity) {
        if (block) o.c.heap.free(block);
        capacity = uint32_t(count) + 16;
        block = o.c.heap.alloc(capacity * 16);
    }
    for (NSInteger i = 0; i < count; i++) {
        const float r[4] = {float(rects[i].origin.x), float(rects[i].origin.y), float(rects[i].size.width), float(rects[i].size.height)};
        o.c.mem.writeArray<float>(block + uint32_t(i) * 16, r, 4);
    }
    if (rectsOut) o.c.mem.write<uint32_t>(rectsOut, count > 0 ? block : 0);
    if (countOut) o.c.mem.write<uint32_t>(countOut, uint32_t(count));
}
// +[NSColor colorWithColorSpace:(NSColorSpace *) components:(const CGFloat *) count:(NSInteger)] and
// -[NSColor getComponents:(CGFloat *)]: arrays of CGFloats, floats in the guest. The generic path widens a single
// CGFloat behind a pointer, so the host read the guest's four floats as two doubles and every color was garbage
// (StarCraft Launcher's labels, drawn white, came out invisible).
namespace {
bool isColorClass(id receiver) { return object_isClass(receiver) && [(Class)receiver isSubclassOfClass:[NSColor class]]; }
bool isColor(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSColor class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isColorClass, "colorWithColorSpace:components:count:") {
    id space = o.bridge.toHost(o.args.ptr());
    GuestAddr components = o.args.ptr();
    int32_t count = o.args.i32();
    std::vector<CGFloat> values(size_t(std::clamp(count, 0, 64)));
    for (size_t i = 0; i < values.size(); i++) values[i] = components ? o.c.mem.read<float>(components + uint32_t(i) * 4) : 0;
    NSColor *color = [space isKindOfClass:[NSColorSpace class]]
                         ? [(Class)o.receiver colorWithColorSpace:space components:values.data() count:NSInteger(values.size())]
                         : nil;
    o.c.ret(o.bridge.toGuest(color));
}
B32_OVERRIDE_WHEN(isColor, "getComponents:") {
    GuestAddr out = o.args.ptr();
    NSColor *color = (NSColor *)o.receiver;
    NSInteger count = 0;
    @try {
        count = color.numberOfComponents;
    } @catch (NSException *) {
        count = 0;
    }
    if (!out || count <= 0 || count > 64) return;
    std::vector<CGFloat> values(static_cast<size_t>(count), 0.0);
    [color getComponents:values.data()];
    for (NSInteger i = 0; i < count; i++) o.c.mem.write<float>(out + uint32_t(i) * 4, float(values[size_t(i)]));
}
// NSModalSession is a pointer to AppKit's record. The guest has a handle for it (VATulator, Find my Font, RegExRX and Qt's
// dialogs run their first windows so).
namespace {
bool isApplicationObject(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSApplication class]]; }
}  // namespace
B32_OVERRIDE_WHEN_SUPER(isApplicationObject, "beginModalSessionForWindow:", "beginModalSessionForWindow:relativeToWindow:") {
    NSWindow *window = o.bridge.toHost(o.args.ptr());
    NSModalSession session = window ? [(NSApplication *)o.receiver beginModalSessionForWindow:window] : nullptr;
    o.c.ret(session ? hostHandle(session) : 0);
}
B32_OVERRIDE_WHEN_SUPER(isApplicationObject, "runModalSession:") {
    auto session = static_cast<NSModalSession>(hostPointer(o.args.u32()));
    o.c.ret(uint32_t(session ? [(NSApplication *)o.receiver runModalSession:session] : NSModalResponseStop));
}
B32_OVERRIDE_WHEN_SUPER(isApplicationObject, "endModalSession:") {
    if (auto session = static_cast<NSModalSession>(hostPointer(o.args.u32()))) [(NSApplication *)o.receiver endModalSession:session];
}
// +[NSString availableStringEncodings]: a list of numbers ending with 0, 32-bit for the guest and made once.
namespace {
bool isStringClass(id receiver) { return object_isClass(receiver) && [(Class)receiver isSubclassOfClass:[NSString class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isStringClass, "availableStringEncodings") {
    static GuestAddr list = 0;
    if (!list) {
        const NSStringEncoding *host = [NSString availableStringEncodings];
        uint32_t count = 0;
        while (host[count]) count++;
        list = o.c.heap.calloc(count + 1, 4);
        for (uint32_t i = 0; i < count; i++) o.c.mem.write<uint32_t>(list + i * 4, uint32_t(host[i]));
    }
    o.c.ret(list);
}
// -[NSNib initWithContentsOfURL:] (deprecated in 10.8) now throws "Deprecated in 10.8." The nib's data, flat or a
// nib folder's keyedobjects.nib, goes to -initWithNibData:bundle: with the bundle the nib is in. Adobe AIR's runtime
// loads its MainMenu.nib this way.
namespace {
bool isNibBeingMade(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSNib class]]; }
}  // namespace
B32_OVERRIDE_WHEN_SUPER(isNibBeingMade, "initWithContentsOfURL:") {
    NSURL *url = o.bridge.toHost(o.args.ptr());
    NSString *path = url.path;
    BOOL folder = NO;
    if (!path || ![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&folder]) {
        [(NSNib *)o.receiver release];
        o.c.ret(0u);
        return;
    }
    NSData *data = [NSData dataWithContentsOfFile:folder ? [path stringByAppendingPathComponent:@"keyedobjects.nib"] : path];
    NSBundle *bundle = nil;
    for (NSString *dir = path.stringByDeletingLastPathComponent; dir.length > 1; dir = dir.stringByDeletingLastPathComponent)
        if ([@[ @"app", @"framework", @"bundle", @"plugin" ] containsObject:dir.pathExtension]) {
            bundle = [NSBundle bundleWithPath:dir];
            break;
        }
    o.c.ret(o.bridge.toGuest(data ? [(NSNib *)o.receiver initWithNibData:data bundle:bundle] : nil));
}
// -[NSApplication isRunning] for a guest's own subclass (GLUT's GLUTApplication): the guest marks itself running
// by writing NSApplication's _running ivar where 10.5's AppKit kept it, which today's never reads, and GLUT's
// main loop ran once and returned (Super Hexagon). It is running until it is told to stop.
namespace {
std::atomic<bool> guestAppStopped{false};
// -[NSApplication setRunning], private, which AppKit of the day kept for programs with a loop of their own: SDL 1.3
// sends it and then pumps events only while -isRunning says yes (Giana's Return never took one, and its window
// never came up). Today's AppKit doesn't answer -isRunning with it, so it is kept here, for AppKit's own class too.
std::atomic<bool> guestAppMarkedRunning{false};
bool isGuestApplication(id receiver) {
    if (object_isClass(receiver) || ![receiver isKindOfClass:[NSApplication class]]) return false;
    if (guestAppMarkedRunning) return true;
    // AppKit's own classes are NS... or _.... An object that something observes has a class NSKVONotifying_..., and -class gives the one
    // before: with an open panel shown, Qt's application was taken for AppKit's, and not running (MXF Converter's Add File).
    const char *name = class_getName([receiver class]);
    return std::strncmp(name, "NS", 2) != 0 && name[0] != '_';
}
bool isApplicationInstance(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSApplication class]]; }
}  // namespace
// The main bundle's executable, as the guest asks for it, is the guest's own program (Contents/B32Guest/MacOS/<name>,
// its argv[0]), not the wrapper's Bridge32: Allegro 4 changes into Resources/<the program's name> when that folder
// exists, where Pyjamarama keeps data.dat. PowerPC guests first; i386 ones too since 11 December 2026 (Liquid War
// keeps liquidwar.dat in Resources/Liquid War and stopped without it).
namespace {
NSString *guestExecutablePath(id receiver) {
    if (object_isClass(receiver) || receiver != NSBundle.mainBundle) return nil;
    NSString *name = NSBundle.mainBundle.infoDictionary[@"B32GuestExecutable"];
    if (!name) return nil;
    return [@(b32::appkit::guestProgramFolder().c_str()) stringByAppendingPathComponent:name];
}
bool isWrappedMainBundle(id receiver) { return guestExecutablePath(receiver) != nil; }
}  // namespace
B32_OVERRIDE_WHEN(isWrappedMainBundle, "executablePath") { o.c.ret(o.bridge.toGuest(guestExecutablePath(o.receiver))); }
B32_OVERRIDE_WHEN(isWrappedMainBundle, "executableURL") {
    o.c.ret(o.bridge.toGuest([NSURL fileURLWithPath:guestExecutablePath(o.receiver)]));
}
// The process's name, as the guest asks for it, is its program's (B32GuestExecutable), as on a Mac, not the
// wrapper's Bridge32. SDL 1.2's SDLMain names the application menu and the window after it when the bundle has no
// CFBundleName: Kiss Me's menu read "About Bridge32" and its window "Bridge32", for "Mirror Stage".
namespace {
bool isWrappedProcessInfo(id receiver) {
    return !object_isClass(receiver) && [receiver isKindOfClass:[NSProcessInfo class]] &&
           NSBundle.mainBundle.infoDictionary[@"B32GuestExecutable"] != nil;
}
}  // namespace
B32_OVERRIDE_WHEN(isWrappedProcessInfo, "processName") {
    o.c.ret(o.bridge.toGuest(NSBundle.mainBundle.infoDictionary[@"B32GuestExecutable"]));
}
// -[NSWorkspace launchApplication:] and -openFile: on an app tools/make-app.sh wrapped (a launcher's game inside its
// Resources: Trine's TrineGame.app) start its Bridge32 program directly, as a child with this run's environment
// (B32_GUEST_LIBS, B32_WINDOWED, the log), which LaunchServices wouldn't pass on. Anything else is the host's.
namespace {
bool isWorkspace(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSWorkspace class]]; }
// The wrapped apps started here, by pid: -launchedApplications lists each under its own name (below).
std::mutex startedAppsLock;
std::unordered_map<pid_t, NSString *> &startedApps() {
    static auto *apps = new std::unordered_map<pid_t, NSString *>;
    return *apps;
}
bool launchWrapped(NSString *path) {
    // The program inside a bundle (Foo.app/Contents/MacOS/Foo, Trine's launcher's way) stands for the bundle.
    NSRange contents = [path rangeOfString:@".app/Contents/MacOS/" options:NSBackwardsSearch];
    if (contents.location != NSNotFound) path = [path substringToIndex:contents.location + 4];
    if (![path.pathExtension isEqualToString:@"app"]) return false;
    if (!path.isAbsolutePath) path = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:path];
    NSBundle *bundle = [NSBundle bundleWithPath:path];
    if (!bundle.infoDictionary[@"B32GuestExecutable"] || !bundle.executablePath) return false;
    const char *program = bundle.executablePath.fileSystemRepresentation;
    char *argv[] = {const_cast<char *>(program), nullptr};
    // The child's scripted input is B32_CHILD_CLICKS, not this run's B32_CLICKS (a launcher's clicks).
    std::vector<std::string> env;
    for (char **e = *_NSGetEnviron(); *e; e++) {
        if (std::strncmp(*e, "B32_CLICKS=", 11) == 0) continue;
        if (std::strncmp(*e, "B32_CHILD_CLICKS=", 17) == 0) env.push_back(std::string("B32_CLICKS=") + (*e + 17));
        else env.push_back(*e);
    }
    std::vector<char *> envp;
    for (std::string &e : env) envp.push_back(e.data());
    envp.push_back(nullptr);
    pid_t pid = 0;
    int rc = posix_spawn(&pid, program, nullptr, nullptr, argv, envp.data());
    b32::log("started the wrapped app %s (pid %d, %s)", path.UTF8String, pid, rc ? strerror(rc) : "ok");
    if (rc == 0) {
        std::lock_guard guard(startedAppsLock);
        startedApps()[pid] = [path copy];
    }
    return rc == 0;
}
}  // namespace
// -[NSWorkspace iconForFile:] and its like: the icon in the sizes Mac OS X 10.5 had, 512 pixels at the most. Today's have up
// to 2048, and iconCompo makes its pictures in the largest size of an icon.
namespace {
void giveIconUpTo512(OverrideCall &o, NSImage *icon) {
    if (icon) {
        icon = [[icon copy] autorelease];
        for (NSImageRep *rep in icon.representations)
            if (rep.pixelsWide > 512) [icon removeRepresentation:rep];
    }
    o.c.ret(o.bridge.toGuest(icon));
}
}  // namespace
B32_OVERRIDE_WHEN(isWorkspace, "iconForFile:") { giveIconUpTo512(o, [(NSWorkspace *)o.receiver iconForFile:o.bridge.toHost(o.args.ptr())]); }
B32_OVERRIDE_WHEN(isWorkspace, "iconForFileType:") { giveIconUpTo512(o, [(NSWorkspace *)o.receiver iconForFileType:o.bridge.toHost(o.args.ptr())]); }
// -[NSWorkspace launchedApplications]: a wrapped app started here runs as a Bridge32 process, which the host lists
// under Bridge32's name and path. The list gives it the guest app's name, path and identifier, as Mac OS X gave the
// app itself: Freeverse's Locksmith launcher (Sim Stapler Arena) starts the game inside its Resources, then looks
// for it here by name and pid each second, and gave up with "An error occurred while launching the program".
B32_OVERRIDE_WHEN(isWorkspace, "launchedApplications") {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSMutableArray *list = [[(NSWorkspace *)o.receiver launchedApplications] mutableCopy] ?: [NSMutableArray array];
#pragma clang diagnostic pop
    std::lock_guard guard(startedAppsLock);
    for (auto it = startedApps().begin(); it != startedApps().end();) {
        pid_t pid = it->first;
        if (kill(pid, 0) != 0 && errno == ESRCH) {
            it = startedApps().erase(it);
            continue;
        }
        NSString *path = it->second;
        NSBundle *bundle = [NSBundle bundleWithPath:path];
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[@"NSApplicationName"] = path.lastPathComponent.stringByDeletingPathExtension;
        entry[@"NSApplicationPath"] = path;
        entry[@"NSApplicationProcessIdentifier"] = @(pid);
        if (bundle.bundleIdentifier) entry[@"NSApplicationBundleIdentifier"] = bundle.bundleIdentifier;
        NSUInteger at = [list indexOfObjectPassingTest:^BOOL(NSDictionary *app, NSUInteger, BOOL *) {
            return [app[@"NSApplicationProcessIdentifier"] intValue] == pid;
        }];
        if (at != NSNotFound) {
            for (NSString *key in @[ @"NSApplicationProcessSerialNumberHigh", @"NSApplicationProcessSerialNumberLow" ])
                if (id value = list[at][key]) entry[key] = value;
            list[at] = entry;
        } else {
            [list addObject:entry];
        }
        ++it;
    }
    o.c.ret(o.bridge.toGuest(list));
}
// +[NSBundle loadNibNamed:owner:] with the name's ".nib" given (OmniDiskSweeper's "FileTreeDisplay.nib"), which Mac OS
// X 10.1 found and today's AppKit refuses (it answers NO): the name without it.
namespace {
bool isBundleClass(id receiver) { return object_isClass(receiver) && [(Class)receiver isSubclassOfClass:[NSBundle class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isBundleClass, "loadNibNamed:owner:") {
    NSString *name = (NSString *)o.bridge.toHost(o.args.ptr());
    id owner = o.bridge.toHost(o.args.ptr());
    if ([name isKindOfClass:[NSString class]] && [name.pathExtension isEqualToString:@"nib"]) name = name.stringByDeletingPathExtension;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    BOOL ok = [(Class)o.receiver loadNibNamed:name owner:owner];
#pragma clang diagnostic pop
    o.c.ret(ok ? 1u : 0u);
}
// A sandboxed test run (B32_SANDBOX) only logs a web address, so that a scripted click on a link opens no browser.
bool b32::appkit::webLinkHeldBack(NSURL *url) {
    static const bool sandboxed = getenv("B32_SANDBOX") != nullptr;
    if (!sandboxed || !url || url.fileURL) return false;
    log("%s: not opened in a test run", url.absoluteString.UTF8String);
    return true;
}
B32_OVERRIDE_WHEN(isWorkspace, "openURL:") {
    id url = o.bridge.toHost(o.args.ptr());
    if (b32::appkit::webLinkHeldBack(url)) return o.c.ret(1u);
    o.c.ret([(NSWorkspace *)o.receiver openURL:url] ? 1u : 0u);
}
B32_OVERRIDE_WHEN(isWorkspace, "launchApplication:", "openFile:") {
    NSString *path = (NSString *)o.bridge.toHost(o.args.ptr());
    if ([path isKindOfClass:[NSString class]] && launchWrapped(path)) {
        o.c.ret(1u);
        return;
    }
    BOOL ok = std::strcmp(o.name, "openFile:") == 0 ? [(NSWorkspace *)o.receiver openFile:path]
                                                     : [(NSWorkspace *)o.receiver launchApplication:path];
    o.c.ret(ok ? 1u : 0u);
}
// A window or view rect whose size no window can have (negative, not finite, or over 100,000 points) is the main
// screen's. SDL 1.2's full-screen path (Sword & Sworcery's, Trine's build) makes its window and view from a rect it
// never filled in, so its size is whatever was on the stack: here a negative width, which AppKit turns into an
// origin 9.7e9 points away, and every pointer position SDL converts through the view is lost (no click lands).
namespace {
bool isWindowInstance(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSWindow class]]; }
bool isViewInstance(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSView class]]; }
NSRect guestRect(OverrideCall &o) {
    NSRect rect;
    rect.origin.x = o.args.structFloat();
    rect.origin.y = o.args.structFloat();
    rect.size.width = o.args.structFloat();
    rect.size.height = o.args.structFloat();
    if (getenv("B32_TRACE_WINDOWS")) log("-%s rect {%g %g %g %g}", o.name, rect.origin.x, rect.origin.y, rect.size.width, rect.size.height);
    auto bad = [](CGFloat v) { return !std::isfinite(v) || std::fabs(v) > 100000; };
    // A view may be made a little less than nothing wide, as its container's width less the views beside it, before the container has a size (XviD4PSP's
    // right side, which was then a screen too wide and out of its window).
    const CGFloat least = isViewInstance(o.receiver) ? -4000 : 0;
    if (bad(rect.origin.x) || bad(rect.origin.y) || bad(rect.size.width) || bad(rect.size.height) || rect.size.width < least ||
        rect.size.height < least) {
        NSRect screen = NSScreen.mainScreen.frame;
        log("-%s given the rect {%g %g %g %g}; the main screen's size instead", o.name, rect.origin.x, rect.origin.y,
            rect.size.width, rect.size.height);
        rect = NSMakeRect(0, 0, screen.size.width, screen.size.height);
    }
    return rect;
}
}  // namespace
// NSTextAlignment: an i386 program's right is 1 and centre 2 (the Mac's own order until the arm64 SDK), the
// host's centre 1 and right 2 (iOS's order, which arm64 macOS took up); left 0, justified 3, natural 4 in both.
// So every alignment passing through NSCell, NSControl, NSText, NSParagraphStyle and NSTextTab is turned round
// (Otis's buttons, centred in its nib, drew their titles at the right).
namespace {
NSUInteger swapAlignment(NSUInteger a) { return a == 1 ? 2 : a == 2 ? 1 : a; }
bool hasTextAlignment(id receiver) {
    if (object_isClass(receiver)) return false;
    for (Class c : {[NSCell class], [NSControl class], [NSText class], [NSParagraphStyle class], [NSTextTab class]})
        if ([receiver isKindOfClass:c]) return true;
    return false;
}
bool isAttributedTextWithAlignment(id receiver) {
    return !object_isClass(receiver) && ([receiver isKindOfClass:[NSMutableAttributedString class]] || [receiver isKindOfClass:[NSText class]]);
}
}  // namespace
B32_OVERRIDE_WHEN_SUPER(hasTextAlignment, "alignment") {
    auto get = o.superClass ? (NSUInteger(*)(id, SEL))class_getMethodImplementation(o.superClass, o.sel)
                            : (NSUInteger(*)(id, SEL))objc_msgSend;
    o.c.ret(uint32_t(swapAlignment(get(o.receiver, o.sel))));
}
B32_OVERRIDE_WHEN_SUPER(hasTextAlignment, "setAlignment:") {
    NSUInteger a = swapAlignment(o.args.u32());
    auto set = o.superClass ? (void (*)(id, SEL, NSUInteger))class_getMethodImplementation(o.superClass, o.sel)
                            : (void (*)(id, SEL, NSUInteger))objc_msgSend;
    set(o.receiver, o.sel, a);
}
B32_OVERRIDE_WHEN_SUPER(isAttributedTextWithAlignment, "setAlignment:range:") {
    NSUInteger a = swapAlignment(o.args.u32());
    NSRange range;
    range.location = o.args.u32();
    range.length = o.args.u32();
    auto set = o.superClass ? (void (*)(id, SEL, NSUInteger, NSRange))class_getMethodImplementation(o.superClass, o.sel)
                            : (void (*)(id, SEL, NSUInteger, NSRange))objc_msgSend;
    set(o.receiver, o.sel, a, range);
}

B32_OVERRIDE_WHEN_SUPER(isWindowInstance, "initWithContentRect:styleMask:backing:defer:") {
    NSRect rect = guestRect(o);
    NSWindowStyleMask style = o.args.u32();
    NSBackingStoreType backing = NSBackingStoreType(o.args.u32());
    BOOL defer = (o.args.u32() & 0xff) != 0;
    using Init = id (*)(id, SEL, NSRect, NSWindowStyleMask, NSBackingStoreType, BOOL);
    // The guest's NSApp, if it is still nil though the application exists: PyObjC calls +sharedApplication's
    // implementation directly, past the overrides that set it, and SDL 1.2 then sent its event poll to nil, so its
    // window was never shown (Ren'Py's games). A program makes its window before it asks for events.
    auto fillNSApp = [&o] {
        GuestAddr variable = o.bridge.runtime().dataSymbol("_NSApp");
        if (variable && NSApp && !o.bridge.runtime().mem().read<uint32_t>(variable)) updateNSApp(o.bridge);
    };
    fillNSApp();
    // On the main thread, which today's AppKit insists on: Allegro 4's Mac port runs the game, which makes its
    // window, on a thread of its own (Pyjamarama).
    __block id result = nil;
    Class superClass = o.superClass;
    id receiver = o.receiver;
    SEL sel = o.sel;
    b32::appkit::onMainThread(^{
        result = superClass ? ((Init)class_getMethodImplementation(superClass, sel))(receiver, sel, rect, style, backing, defer)
                            : [(NSWindow *)receiver initWithContentRect:rect styleMask:style backing:backing defer:defer];
    });
    fillNSApp();  // AppKit may have made the application during the window's init
    // B32_TRACE_WINDOWS=1: each later change of the window's size, with the guest code it came from.
    if (getenv("B32_TRACE_WINDOWS") && result)
        [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidResizeNotification object:result queue:nil
                                                    usingBlock:^(NSNotification *note) {
            Cpu *cpu = Runtime::currentCpu();
            log("window %p resized to %s (main thread %d, guest return address 0x%08x)", note.object,
                NSStringFromRect(((NSWindow *)note.object).frame).UTF8String, NSThread.isMainThread, cpu ? cpu->returnAddress() : 0);
        }];
    o.c.ret(o.bridge.toGuest(result));
}
B32_OVERRIDE_WHEN_SUPER(isViewInstance, "initWithFrame:") {
    NSRect rect = guestRect(o);
    using Init = id (*)(id, SEL, NSRect);
    __block id result = nil;
    Class superClass = o.superClass;
    id receiver = o.receiver;
    SEL sel = o.sel;
    b32::appkit::onMainThread(^{
        result = superClass ? ((Init)class_getMethodImplementation(superClass, sel))(receiver, sel, rect)
                            : [(NSView *)receiver initWithFrame:rect];
    });
    o.c.ret(o.bridge.toGuest(result));
}
B32_OVERRIDE_WHEN(isGuestApplication, "isRunning") { o.c.ret(guestAppStopped ? 0u : 1u); }
// SDL 1.3 defines -setRunning itself, in a category on NSApplication that writes the old _running ivar: this takes its
// place.
B32_OVERRIDE_OVER_GUEST(isApplicationInstance, "setRunning") {
    guestAppMarkedRunning = true;
    guestAppStopped = false;
}
B32_OVERRIDE_WHEN(isGuestApplication, "stop:") {
    guestAppStopped = true;
    [(NSApplication *)o.receiver stop:o.bridge.toHost(o.args.ptr())];
}
// -[NSColor colorUsingColorSpaceName:] and -colorUsingColorSpace: keep the colour they make for as long as the colour
// they were asked of. The named colours of 10.4-10.6 (blackColor, greenColor, ...) were calibrated RGB already, and a
// conversion to that space handed back the shared colour itself, which lived on; programs counted on it and kept the
// result unretained. Today's named colours are in other spaces and the conversion is a new autoreleased colour:
// TeraFractal keeps [[NSColor greenColor] colorUsingColorSpaceName:NSCalibratedRGBColorSpace] in an RSTransform
// without a retain, the colour was freed, a path made at its address, and -colorWithAlphaComponent: went to the path
// (9 December 2026).
namespace {
bool isColorInstance(id r) { return !object_isClass(r) && [r isKindOfClass:[NSColor class]]; }
char keptConversionsKey;
NSColor *keptConversion(NSColor *from, id space, NSColor *made) {
    if (!made || made == from) return made;
    // One kept conversion per space, on the colour converted.
    NSMutableDictionary *kept = objc_getAssociatedObject(from, &keptConversionsKey);
    if (!kept) {
        kept = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(from, &keptConversionsKey, kept, OBJC_ASSOCIATION_RETAIN);
    }
    id key = space ?: NSNull.null;
    if (NSColor *before = kept[key]) return before;
    kept[key] = made;
    return made;
}
}  // namespace
B32_OVERRIDE_WHEN(isColorInstance, "colorUsingColorSpaceName:") {
    NSColor *color = (NSColor *)o.receiver;
    NSString *space = (NSString *)o.bridge.toHost(o.args.ptr());
    o.c.ret(o.bridge.toGuest(keptConversion(color, space, [color colorUsingColorSpaceName:space])));
}
B32_OVERRIDE_WHEN(isColorInstance, "colorUsingColorSpace:") {
    NSColor *color = (NSColor *)o.receiver;
    NSColorSpace *space = (NSColorSpace *)o.bridge.toHost(o.args.ptr());
    o.c.ret(o.bridge.toGuest(keptConversion(color, space, [color colorUsingColorSpace:space])));
}
// ... and a window the guest brings forward is told it became key, though a background application's window never
// does: SDL 1.2 takes input focus from windowDidBecomeKey:, and dropped every click without it (Sword & Sworcery).
namespace {
bool assumeActiveWindow(id receiver) {
    static const bool on = getenv("B32_ASSUME_ACTIVE") != nullptr;
    return on && !object_isClass(receiver) && [receiver isKindOfClass:[NSWindow class]];
}
// A window that does become key for a moment and then resigns, as the background application is passed over, would
// leave SDL 1.2 without input focus whenever the resign came after the announcement (Mouse House's clicks were taken
// in one run of three). Each resign is answered with a new announcement.
void reannounceAfterResign() {
    static std::once_flag once;
    std::call_once(once, [] {
        [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidResignKeyNotification object:nil queue:nil
                                                    usingBlock:^(NSNotification *note) {
            NSWindow *window = note.object;
            if (!window.visible) return;
            // Only while the application is in the background: an active one's resign is real (another of its
            // windows became key).
            dispatch_async(dispatch_get_main_queue(), ^{
                if (NSApp.active) return;
                [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeKeyNotification object:window];
            });
        }];
    });
}
void announceKey(NSWindow *window) {
    reannounceAfterResign();
    __block NSWindow *announced = window;  // not retained: it may be on its way out
    dispatch_async(dispatch_get_main_queue(), ^{
        // Closed and gone since: posted with it, the notification crashed the run (Building the Great Wall of China).
        bool there = false;
        for (NSWindow *each in NSApp.windows) there = there || each == announced;
        if (!there) return;
        [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeKeyNotification object:announced];
    });
}
}  // namespace
void b32::appkit::announceKeyWindowsOnce() {
    static const bool on = getenv("B32_ASSUME_ACTIVE") != nullptr;
    static std::atomic<bool> done{false};
    if (!on || done.exchange(true)) return;
    reannounceAfterResign();
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSWindow *window in NSApp.windows)
            [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeKeyNotification object:window];
    });
}
// Both also take a guest subclass's send to super (a MonoMac window's: The Missing Ink), calling the host method from there.
B32_OVERRIDE_WHEN_SUPER(assumeActiveWindow, "makeKeyAndOrderFront:") {
    NSWindow *window = (NSWindow *)o.receiver;
    id sender = o.bridge.toHost(o.args.ptr());
    if (o.superClass)
        ((void (*)(id, SEL, id))class_getMethodImplementation(o.superClass, o.sel))(window, o.sel, sender);
    else
        [window makeKeyAndOrderFront:sender];
    announceKey(window);
}
B32_OVERRIDE_WHEN_SUPER(assumeActiveWindow, "makeKeyWindow") {
    NSWindow *window = (NSWindow *)o.receiver;
    if (o.superClass)
        ((void (*)(id, SEL))class_getMethodImplementation(o.superClass, o.sel))(window, o.sel);
    else
        [window makeKeyWindow];
    announceKey(window);
}

// WindowRef -[NSWindow windowRef]: there is no Carbon window behind a host window, so it is a handle the Carbon
// layer knows (Unity 3 players attach their AGL context to it with aglSetDrawable).
namespace {
bool isWindow(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSWindow class]]; }
}  // namespace
// -[NSWindow graphicsContext] is nil for a layer-backed window, which every window is now; inside -drawRect: the context
// to draw in is the current one, which AppKit sets up for the view. Adobe AIR's view draws its frame into the
// window's context and drew nothing.
B32_OVERRIDE_WHEN(isWindow, "graphicsContext") {
    NSGraphicsContext *context = [(NSWindow *)o.receiver graphicsContext];
    if (!context) context = NSGraphicsContext.currentContext;
    o.c.ret(o.bridge.toGuest(context));
}
// +[NSEvent mouseLocation] and -[NSWindow mouseLocationOutsideOfEventStream] follow the scripted pointer during a
// B32_CLICKS run (SDL 1.2 places a click where these say, not where its event does). An NSPoint of two floats
// comes back in eax and edx on i386. On PowerPC it goes where GPR3 points (the OS X ABI Function Call Guide,
// "Returning Results": composite values at the location GPR3 gives), the message having been sent with
// objc_msgSend_stret. Jammin Racer (SDL 1.2) took no click, its pointer always outside its window.
namespace {
bool isEventClass(id receiver) { return receiver == [NSEvent class]; }
bool scriptedOn(id) {
    double x, y;
    bool down;
    return b32::appkit::scriptedPointer(x, y, down);
}
void retPoint(OverrideCall &o, NSPoint p) {
    if (o.retPtr) {
        o.c.mem.write<float>(o.retPtr, float(p.x));
        o.c.mem.write<float>(o.retPtr + 4, float(p.y));
        return;
    }
    float x = float(p.x), y = float(p.y);
    uint32_t xb, yb;
    std::memcpy(&xb, &x, 4);
    std::memcpy(&yb, &y, 4);
    o.c.ret64(uint64_t(yb) << 32 | xb);
}
NSPoint scriptedScreenPoint() {  // bottom-left origin, as AppKit's
    double x, y;
    bool down;
    b32::appkit::scriptedPointer(x, y, down);
    return NSMakePoint(x, NSScreen.screens.firstObject.frame.size.height - y);
}
bool scriptedWindow(id r) { return isWindow(r) && scriptedOn(r) && r != b32::appkit::emulatedDisplayWindow(); }
}  // namespace
// A game with a full-screen picture in a window, or scaled to the real screen, is told where the pointer is on the
// display it believes in (The Walking Dead reads +mouseLocation and measures it on its own 1024 x 768 screen: its
// cursor sat off from the pointer by the window's place).
bool gameDisplayEventClass(id r) {
    CGPoint p;
    return isEventClass(r) && b32::appkit::gameMouseLocation(p);
}
bool scriptedEventClass(id r) { return isEventClass(r) && (scriptedOn(r) || gameDisplayEventClass(r)); }
B32_OVERRIDE_WHEN(scriptedEventClass, "mouseLocation") {
    CGPoint p;
    retPoint(o, b32::appkit::gameMouseLocation(p) ? NSPointFromCGPoint(p) : scriptedScreenPoint());
}
B32_OVERRIDE_WHEN(scriptedWindow, "mouseLocationOutsideOfEventStream") {
    NSPoint p = scriptedScreenPoint();
    NSRect frame = ((NSWindow *)o.receiver).frame;
    retPoint(o, NSMakePoint(p.x - frame.origin.x, p.y - frame.origin.y));
}
// An emulated display mode (appkit::setEmulatedDisplayMode): a borderless window given the mode's size fills the real
// screen instead and stands for the emulated display; the guest is told it has the mode's size, its origin stays
// at the screen's, and pointer positions in it are scaled to the mode.
namespace {
bool isEmulatedDisplayWindow(id r) { return isWindow(r) && r == b32::appkit::emulatedDisplayWindow(); }
// A window that is the child of another one with content of the mode's size is part of that one's picture, not the
// display: E.P.I.C.: Wishmaster Adventures lays a web page of 1024 x 768 over the content of its titled window.
bool coversParent(NSWindow *window, int width, int height) {
    NSWindow *parent = window.parentWindow;
    if (!parent || parent == b32::appkit::emulatedDisplayWindow()) return false;
    NSSize content = [parent contentRectForFrameRect:parent.frame].size;
    return int(content.width) == width && int(content.height) == height;
}
bool isEventInEmulatedDisplay(id r) {
    NSWindow *window = b32::appkit::emulatedDisplayWindow();
    return window && !object_isClass(r) && [r isKindOfClass:[NSEvent class]] && ((NSEvent *)r).window == window;
}
}  // namespace
// Each of these also takes a guest subclass's send to super, and calls the host method from there.
B32_OVERRIDE_WHEN_SUPER(isWindow, "setContentSize:") {
    NSWindow *window = (NSWindow *)o.receiver;
    NSSize size;
    size.width = o.args.structFloat();
    size.height = o.args.structFloat();
    int width, height;
    if (b32::appkit::emulatedDisplaySize(width, height) && int(size.width) == width && int(size.height) == height &&
        (window.styleMask & NSWindowStyleMaskTitled) == 0 && !coversParent(window, width, height)) {
        b32::appkit::setEmulatedDisplayWindow(window);
        [window setFrame:(window.screen ?: NSScreen.mainScreen).frame display:YES];
        log("window %p stands for the emulated %d x %d display", window, width, height);
        return;
    }
    if (window == b32::appkit::emulatedDisplayWindow()) b32::appkit::setEmulatedDisplayWindow(nil);
    // The size it already has changes nothing. Today's AppKit lays the views out again even so, and StarCraft 1.18
    // sets its content size again from its view's frame-change notification: the two went round until AppKit stopped
    // the process (a re-entered -[NSView resizeSubviewsWithOldSize:]).
    static const bool trace = getenv("B32_TRACE_WINDOWS") != nullptr;
    NSSize now = [window contentRectForFrameRect:window.frame].size;
    if (trace) log("setContentSize: %g x %g (now %g x %g)", size.width, size.height, now.width, now.height);
    if (NSEqualSizes(now, size)) return;
    if (o.superClass)
        ((void (*)(id, SEL, NSSize))class_getMethodImplementation(o.superClass, o.sel))(window, o.sel, size);
    else
        [window setContentSize:size];
}
// The same for a borderless window given the mode's size as its frame: Destination Treasure Island switches to 1280 x
// 800 with CGDisplaySwitchToMode and sets its window's frame to the main screen's.
B32_OVERRIDE_WHEN_SUPER(isWindow, "setFrame:display:") {
    NSWindow *window = (NSWindow *)o.receiver;
    NSRect frame;
    frame.origin.x = o.args.structFloat();
    frame.origin.y = o.args.structFloat();
    frame.size.width = o.args.structFloat();
    frame.size.height = o.args.structFloat();
    BOOL display = BOOL(o.args.u32() & 0xFF);
    int width, height;
    if (b32::appkit::emulatedDisplaySize(width, height) && int(frame.size.width) == width &&
        int(frame.size.height) == height && (window.styleMask & NSWindowStyleMaskTitled) == 0 &&
        !coversParent(window, width, height)) {
        if (window != b32::appkit::emulatedDisplayWindow()) log("window %p stands for the emulated %d x %d display", window, width, height);
        b32::appkit::setEmulatedDisplayWindow(window);
        frame = (window.screen ?: NSScreen.mainScreen).frame;
    } else if (window == b32::appkit::emulatedDisplayWindow()) {
        b32::appkit::setEmulatedDisplayWindow(nil);
    }
    if (o.superClass)
        ((void (*)(id, SEL, NSRect, BOOL))class_getMethodImplementation(o.superClass, o.sel))(window, o.sel, frame, display);
    else
        [window setFrame:frame display:display];
}
B32_OVERRIDE_WHEN_SUPER(isEmulatedDisplayWindow, "setFrameOrigin:", "setFrameTopLeftPoint:", "center") {}
B32_OVERRIDE_WHEN_SUPER(isEmulatedDisplayWindow, "frame") {
    int width, height;
    b32::appkit::emulatedDisplaySize(width, height);
    float rect[4] = {0, 0, float(width), float(height)};
    for (int i = 0; i < 4; i++) o.c.mem.write<float>(o.retPtr + 4 * i, rect[i]);
}
B32_OVERRIDE_WHEN_SUPER(isEmulatedDisplayWindow, "mouseLocationOutsideOfEventStream") {
    NSWindow *window = (NSWindow *)o.receiver;
    NSPoint point = o.superClass ? ((NSPoint(*)(id, SEL))class_getMethodImplementation(o.superClass, o.sel))(window, o.sel)
                                 : window.mouseLocationOutsideOfEventStream;
    if (scriptedOn(window)) {  // a B32_CLICKS run's pointer, as for any other window
        NSPoint screen = scriptedScreenPoint();
        point = NSMakePoint(screen.x - window.frame.origin.x, screen.y - window.frame.origin.y);
    }
    retPoint(o, b32::appkit::toEmulatedWindowPoint(point));
}
// Retina for the host, scale 1 for the guest. A wrapper is always marked NSHighResolutionCapable, so what macOS draws
// for the program (its menus, title bar, dialogs, system text) is sharp; a program whose own Info.plist doesn't say it
// supports high-resolution displays (B32GuestHighResolution, written by tools/merge-mac-plist.py) is told a backing
// scale of 1, as macOS told it in 2012; its OpenGL is drawn at the screen's scale behind its back (core/gl/retina.mm). StarCraft 1.18 set
// its window's size to its view's size in backing pixels and doubled it without end at a scale of 2 (6 Dec 2026);
// The Island: Castaway 2 read the screen as 2880 x 1800 at 2 (10 Dec 2026). A program that says it supports them, or
// one wrapped with B32_HIGH_RESOLUTION=1, sees the real scale.
namespace b32::appkit {
bool guestHighResolution() {
    static const bool high = [] {
        NSDictionary *info = NSBundle.mainBundle.infoDictionary;
        id said = info[@"B32GuestHighResolution"] ?: info[@"NSHighResolutionCapable"];
        return [said respondsToSelector:@selector(boolValue)] ? [said boolValue] : true;
    }();
    return high;
}
}  // namespace b32::appkit
namespace {
bool isScaledForGuest(id receiver) {
    if (b32::appkit::guestHighResolution() || object_isClass(receiver)) return false;
    return [receiver isKindOfClass:[NSWindow class]] || [receiver isKindOfClass:[NSScreen class]] ||
           [receiver isKindOfClass:[NSView class]];
}
}  // namespace
B32_OVERRIDE_WHEN_SUPER(isScaledForGuest, "backingScaleFactor", "userSpaceScaleFactor") { o.c.retF32(1.0f); }
// The base coordinates of 10.5 and 10.6 (-[NSView convertRectToBase:]) are pixels today as well. MIDITrail sets its viewport from them,
// and a quarter of its scene showed.
B32_OVERRIDE_WHEN_SUPER(isScaledForGuest, "convertRectToBacking:", "convertRectFromBacking:", "convertRectToBase:", "convertRectFromBase:") {
    for (int i = 0; i < 4; i++) o.c.mem.write<float>(o.retPtr + 4 * i, float(o.args.structFloat()));
}
B32_OVERRIDE_WHEN_SUPER(isScaledForGuest, "convertPointToBacking:", "convertPointFromBacking:", "convertSizeToBacking:",
                        "convertSizeFromBacking:", "convertPointToBase:", "convertPointFromBase:", "convertSizeToBase:", "convertSizeFromBase:") {
    CGFloat x = o.args.structFloat(), y = o.args.structFloat();
    retPoint(o, NSMakePoint(x, y));
}
B32_OVERRIDE_WHEN(isEventInEmulatedDisplay, "locationInWindow") {
    retPoint(o, b32::appkit::toEmulatedWindowPoint(((NSEvent *)o.receiver).locationInWindow));
}
// A mouse event's movement in the emulated display's window is scaled to the mode, as its positions are.
namespace {
bool isEventWithOwnDelta(id r) {
    if (object_isClass(r) || ![r isKindOfClass:[NSEvent class]]) return false;
    NSWindow *window = b32::appkit::emulatedDisplayWindow();
    return window && ((NSEvent *)r).type != NSEventTypeKeyDown && ((NSEvent *)r).type != NSEventTypeKeyUp &&
           ((NSEvent *)r).window == window;
}
}  // namespace
B32_OVERRIDE_WHEN(isEventWithOwnDelta, "deltaX", "deltaY") {
    NSEvent *event = (NSEvent *)o.receiver;
    bool x = std::strcmp(o.name, "deltaX") == 0;
    double delta = x ? event.deltaX : event.deltaY;
    NSWindow *window = b32::appkit::emulatedDisplayWindow();
    if (window && event.window == window) {
        CGPoint scaled = b32::appkit::toEmulatedWindowPoint(CGPointMake(delta, delta));
        delta = x ? scaled.x : scaled.y;
    }
    o.c.retF32(float(delta));
}
// No guest window goes over the Dock and the menu bar. Fortress Under Siege makes a borderless window the size of the
// screen at CGWindowLevelForKey(kCGMainMenuWindowLevelKey), over the menu bar and every other program; a test run
// that hung with it there left nothing on the screen to click, and the Mac was restarted (6 December 2026). A level at
// the Dock's or above is lowered to the normal level, and the menu bar and Dock are hidden instead, which macOS does
// only while the application is active: switching away (or Force Quit) always finds the desktop. Levels below the
// Dock's (floating palettes, modal panels) are kept.
// B32_WINDOWED=1 (or B32Windowed in the app's Info.plist), as for Carbon and GLUT: a Cocoa game's own full screen stays
// an ordinary window that other programs' windows can go over. Every level above NSNormalWindowLevel is lowered to it,
// nothing is hidden, -[NSWindow toggleFullScreen:] does nothing and -[NSView enterFullScreenMode:withOptions:] answers NO.
namespace {
bool windowedRun() {
    static const bool windowed = getenv("B32_WINDOWED") || [[NSBundle.mainBundle objectForInfoDictionaryKey:@"B32Windowed"] boolValue];
    return windowed;
}
bool isWindowWhenWindowed(id receiver) { return windowedRun() && isWindow(receiver); }
bool isViewWhenWindowed(id receiver) {
    return windowedRun() && !object_isClass(receiver) && [receiver isKindOfClass:[NSView class]];
}
// Lowered, a raised window would lose its place over the game's other windows (Fortress Under Siege's titled window
// came in front of its full-screen one and took the clicks), so it is ordered in front of them again whenever one of
// them becomes key or main, or the application becomes active.
NSHashTable<NSWindow *> *raisedWindows() {
    static NSHashTable<NSWindow *> *windows = [[NSHashTable weakObjectsHashTable] retain];
    return windows;
}
void keepRaisedInFront() {
    static bool watching = false;
    if (watching) return;
    watching = true;
    void (^front)(NSNotification *) = ^(NSNotification *note) {
        NSWindow *changed = [note.object isKindOfClass:[NSWindow class]] ? note.object : nil;
        if (changed && [raisedWindows() containsObject:changed]) return;
        for (NSWindow *w in raisedWindows().allObjects)
            if (w.isVisible) [w orderFront:nil];
    };
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[NSWindowDidBecomeKeyNotification, NSWindowDidBecomeMainNotification,
                                      NSApplicationDidBecomeActiveNotification])
        [center addObserverForName:name object:nil queue:nil usingBlock:front];
}
}  // namespace
// Also a guest NSWindow subclass's own -setLevel: that sends it to super (Solar 2's, a Mono game): that ends in
// NSWindow's, not through the receiver, whose -setLevel: is the guest's.
B32_OVERRIDE_WHEN_SUPER(isWindow, "setLevel:") {
    NSInteger level = o.args.i32();
    NSWindow *window = o.receiver;
    bool windowed = windowedRun();
    if (level >= NSDockWindowLevel || (windowed && level > NSNormalWindowLevel)) {
        static bool said = false;
        if (!said) log("window level %ld lowered to the normal level%s", (long)level, windowed ? " (B32_WINDOWED)" : "; menu bar and Dock hidden while active");
        said = true;
        level = NSNormalWindowLevel;
        [raisedWindows() addObject:window];
        keepRaisedInFront();
        if (!windowed) NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
    } else if ([raisedWindows() containsObject:window]) {
        [raisedWindows() removeObject:window];
        if (!windowed && raisedWindows().allObjects.count == 0) NSApp.presentationOptions = NSApplicationPresentationDefault;
    }
    if (o.superClass)
        ((void (*)(id, SEL, NSInteger))class_getMethodImplementation(o.superClass, o.sel))(window, o.sel, level);
    else
        window.level = level;
}
// A guest subclass's [super toggleFullScreen:] too (Boxer's window: Earthworm Jim 2).
// The window grows to the screen's size in its place, and a second message brings the first size back. The Novelist (a Unity
// 4 player) goes on to draw 1440 x 900 whatever the window's size is, and in the window left at 800 x 600 its menu and the
// places it read from the pointer did not match. The player looks for the full-screen bit in -styleMask and sends the
// message again without it.
namespace {
bool isGrownWindow(id receiver) { return isWindowWhenWindowed(receiver) && objc_getAssociatedObject(receiver, &frameBeforeFullScreen); }
void sendFullScreenNote(NSWindow *window, NSNotificationName name) {
    [NSNotificationCenter.defaultCenter postNotificationName:name object:window];
}
}  // namespace
B32_OVERRIDE_WHEN_SUPER(isWindowWhenWindowed, "toggleFullScreen:") {
    NSWindow *window = o.receiver;
    NSValue *old = objc_getAssociatedObject(window, &frameBeforeFullScreen);
    NSRect frame = old ? old.rectValue : [window frameRectForContentRect:window.screen ? window.screen.frame : NSScreen.screens.firstObject.frame];
    log("B32_WINDOWED: -toggleFullScreen: left out, the window's frame %s", NSStringFromRect(frame).UTF8String);
    sendFullScreenNote(window, old ? NSWindowWillExitFullScreenNotification : NSWindowWillEnterFullScreenNotification);
    objc_setAssociatedObject(window, &frameBeforeFullScreen, old ? nil : [NSValue valueWithRect:window.frame], OBJC_ASSOCIATION_RETAIN);
    // AppKit shortens a titled window to the screen's room, and the program draws for the whole screen.
    static NSRect (*constrain)(id, SEL, NSRect, NSScreen *) = nullptr;
    if (!constrain) {
        Method m = class_getInstanceMethod(NSWindow.class, @selector(constrainFrameRect:toScreen:));
        constrain = (NSRect(*)(id, SEL, NSRect, NSScreen *))method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^NSRect(NSWindow *w, NSRect asked, NSScreen *screen) {
            return objc_getAssociatedObject(w, &frameBeforeFullScreen) ? asked : constrain(w, @selector(constrainFrameRect:toScreen:), asked, screen);
        }));
    }
    [window setFrame:frame display:YES];
    const bool entered = !old;
    [window retain];
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        sendFullScreenNote(window, entered ? NSWindowDidEnterFullScreenNotification : NSWindowDidExitFullScreenNotification);
        [window release];
    });
}
B32_OVERRIDE_WHEN(isGrownWindow, "styleMask") { o.c.ret(uint32_t(((NSWindow *)o.receiver).styleMask | NSWindowStyleMaskFullScreen)); }
namespace {
const char windowForFullView = 0, superviewBeforeFull = 0, frameBeforeFull = 0;
bool isViewShownFull(id receiver) {
    return !object_isClass(receiver) && [receiver isKindOfClass:[NSView class]] && objc_getAssociatedObject(receiver, &windowForFullView);
}
}  // namespace
B32_OVERRIDE_WHEN(isViewWhenWindowed, "enterFullScreenMode:withOptions:") {
    NSView *view = o.receiver;
    if (view.window.visible) {
        log("B32_WINDOWED: -enterFullScreenMode:withOptions: answered NO");
        o.c.ret(0);
        return;
    }
    // A view in no window, or in a hidden one, would never show (Realms). It fills a window, as it would the screen.
    NSRect screen = NSScreen.screens.firstObject.frame;
    NSWindow *window = [[B32FullViewWindow alloc] initWithContentRect:screen styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    window.backgroundColor = NSColor.blackColor;
    window.acceptsMouseMovedEvents = YES;
    objc_setAssociatedObject(view, &windowForFullView, window, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(view, &superviewBeforeFull, view.superview, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(view, &frameBeforeFull, [NSValue valueWithRect:view.frame], OBJC_ASSOCIATION_RETAIN);
    [window release];
    [view removeFromSuperview];
    view.frame = NSMakeRect(0, 0, screen.size.width, screen.size.height);
    [window.contentView addSubview:view];
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:view];
    log("B32_WINDOWED: -enterFullScreenMode:withOptions: of a view in no visible window: shown in a window of %gx%g", screen.size.width, screen.size.height);
    o.c.ret(1u);
}
// ImageKit's browser draws nothing when it was filled while hidden and is then shown, until it is filled again. The view shown has each
// browser in it drawn again (MagicShow's templates).
static void browsersIn(NSView *view, void (^each)(NSView *)) {
    static Class browser = Nil;
    if (!browser) browser = NSClassFromString(@"IKImageBrowserView");
    if (!browser) return;
    if ([view isKindOfClass:browser]) return each(view);
    for (NSView *inner in [[view.subviews copy] autorelease]) browsersIn(inner, each);
}
static bool isHiddenView(id view) { return !object_isClass(view) && [view isKindOfClass:NSView.class] && [(NSView *)view isHidden]; }
B32_OVERRIDE_WHEN(isHiddenView, "setHidden:") {
    NSView *view = (NSView *)o.receiver;
    const bool hidden = (o.args.u32() & 0xFF) != 0;
    [view setHidden:hidden];
    if (hidden || view.hiddenOrHasHiddenAncestor) return;
    browsersIn(view, ^(NSView *browser) {
        [browser setNeedsDisplay:YES];
    });
}
B32_OVERRIDE_WHEN(isViewShownFull, "isInFullScreenMode") { o.c.ret(1u); }
B32_OVERRIDE_WHEN(isViewShownFull, "exitFullScreenModeWithOptions:") {
    NSView *view = o.receiver;
    NSWindow *window = [[objc_getAssociatedObject(view, &windowForFullView) retain] autorelease];
    NSView *before = objc_getAssociatedObject(view, &superviewBeforeFull);
    const NSRect frame = [objc_getAssociatedObject(view, &frameBeforeFull) rectValue];
    [view retain];
    [view removeFromSuperview];
    view.frame = frame;
    [before addSubview:view];
    [view release];
    for (const char *key : {&windowForFullView, &superviewBeforeFull, &frameBeforeFull}) objc_setAssociatedObject(view, key, nil, OBJC_ASSOCIATION_RETAIN);
    [window orderOut:nil];
}
B32_OVERRIDE_WHEN(isWindow, "windowRef") { o.c.ret(b32::appkit::windowRefForCocoaWindow(o.c.rt, (NSWindow *)o.receiver)); }
// -[NSScreen setFrame:]: SDL 1.2's own category, which stores a full-screen mode's size straight into NSScreen's
// private _frame (4 bytes into the object) so that -frame reports the mode. Run on the guest's 16-byte proxy of the
// host screen, it wrote past the proxy into the next heap block: Super Crate Box's new NSOpenGLContext proxy got the
// mode's height (640.0) as its isa. The screen keeps its frame: a mode here is a view of that size, never a display
// change. -setOutdatedFrame: is the same store in Destination Treasure Island's NSScreen (TigerBugFixAdditions)
// category (0x7397f), and it overwrote the isa of the borderless window's proxy beside the screen's with 800.0.
namespace {
bool isScreen(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSScreen class]]; }
}  // namespace
B32_OVERRIDE_OVER_GUEST(isScreen, "setFrame:", "setOutdatedFrame:") {}
// +[NSScreen mainScreen] for the guest: the primary display (the menu bar's, the origin of the global coordinates),
// not the screen of the key window. Unity 4's player turns CGEventGetLocation's point, measured from the primary
// display's top left, into window coordinates with the height of +mainScreen (Sokoban for Beginners, 4.1.3f3, at
// 0x9df060): with its window on a second display of another height, every click landed 180 points off the pointer.
// Programs of that time took the two for the same screen.
namespace {
bool isScreenClass(id receiver) { return object_isClass(receiver) && [(Class)receiver isSubclassOfClass:[NSScreen class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isScreenClass, "mainScreen") { o.c.ret(o.bridge.toGuest(NSScreen.screens.firstObject)); }
// -[NSScreen frame] and -visibleFrame of the main screen while a game has a full-screen picture: the display it
// believes it has, as a real display switched to the mode would report. Irrlicht's Mac device in full screen (Puzzle
// Moppet, CGLSetFullScreen at 1024 x 768) turns +[NSEvent mouseLocation] into its own coordinates against the screen's
// frame: with the real screen's 900 points every click landed 132 points below the pointer.
namespace {
bool isMainScreenOfGame(id receiver) {
    int width, height;
    return isScreen(receiver) && (receiver == NSScreen.mainScreen || receiver == NSScreen.screens.firstObject) &&
           b32::appkit::gameDisplaySize(width, height);
}
}  // namespace
B32_OVERRIDE_WHEN(isMainScreenOfGame, "frame", "visibleFrame") {
    int width = 0, height = 0;
    b32::appkit::gameDisplaySize(width, height);
    float rect[4] = {0, 0, float(width), float(height)};
    for (int i = 0; i < 4; i++) o.c.mem.write<float>(o.retPtr + 4 * i, rect[i]);
}

// B32_DUMP_WINDOW=1: every 5 seconds the app's frontmost visible window is drawn into b32-window.png in the
// temporary folder, so a Mac app can be checked without a screen (or a window the system won't capture), as UIKit
// apps can. B32_DUMP_WINDOW=/path/to/file.png writes there instead. The view tree goes beside it as a .txt file.
namespace {
// Kept as a C++ string: an NSString made once here would be autoreleased and gone by the next dump.
NSString *windowDumpPath() {
    static const std::string path = [] {
        const char *asked = getenv("B32_DUMP_WINDOW");
        if (!asked) return std::string();
        if (std::strchr(asked, '/')) return std::string(asked);
        return std::string([NSTemporaryDirectory() stringByAppendingPathComponent:@"b32-window.png"].UTF8String);
    }();
    return path.empty() ? nil : @(path.c_str());
}
// Draws the window given, or the frontmost visible one, into the dump file, at most once every 5 seconds.
void dumpWindow(NSWindow *window) {
    static CFAbsoluteTime last = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last < 4.9) return;
    if (!window)
        for (NSWindow *w in NSApp.orderedWindows)
            if (w.isVisible) {
                window = w;
                break;
            }
    NSView *frame = window.contentView.superview ?: window.contentView;
    if (!frame) {
        static bool told = false;
        if (!told) log("window dump: no visible window yet (%lu ordered)", (unsigned long)NSApp.orderedWindows.count);
        told = true;
        return;
    }
    last = now;
    NSBitmapImageRep *rep = [frame bitmapImageRepForCachingDisplayInRect:frame.bounds];
    @try {
        [frame cacheDisplayInRect:frame.bounds toBitmapImageRep:rep];
    } @catch (NSException *e) {
        log("window dump: drawing threw %s", e.reason.UTF8String);
    }
    [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:windowDumpPath() atomically:YES];
    if ([frame respondsToSelector:@selector(_subtreeDescription)]) {
        NSString *tree = [NSString stringWithFormat:@"%@ opaque %d, background %@\n%@\n", window, window.opaque, window.backgroundColor,
                          [frame performSelector:@selector(_subtreeDescription)]];
        for (NSView *v in @[frame, window.contentView])
            tree = [tree stringByAppendingFormat:@"%@: isOpaque %d, layer opaque %d, format %@, contents %@, color %@\n", v.className, v.opaque, v.layer.opaque,
                                                 v.layer.contentsFormat, v.layer.contents, (id)v.layer.backgroundColor];
        [tree writeToFile:[windowDumpPath().stringByDeletingPathExtension stringByAppendingPathExtension:@"txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    // The other visible windows (a drawer is one: XShelf's) go to the same name with -2, -3 and so on.
    int number = 1;
    for (NSWindow *other in NSApp.windows) {
        if (other == window || !other.visible || number >= 6) continue;
        NSView *view = other.contentView.superview ?: other.contentView;
        NSBitmapImageRep *picture = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
        if (!picture) continue;
        [view cacheDisplayInRect:view.bounds toBitmapImageRep:picture];
        NSString *path = [NSString stringWithFormat:@"%@-%d.png", windowDumpPath().stringByDeletingPathExtension, ++number];
        [[picture representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
    }
    static unsigned count = 0;
    if (++count <= 3)
        log("window dump %u: \"%s\" %.0fx%.0f", count, window.title.UTF8String, frame.bounds.size.width, frame.bounds.size.height);
}
void startWindowDumps() {
    static bool started = false;
    if (!windowDumpPath() || started) return;
    started = true;
    log("window dumps every 5 s to %s", windowDumpPath().UTF8String);
    NSTimer *timer = [NSTimer timerWithTimeInterval:5 repeats:YES block:^(NSTimer *) { dumpWindow(nil); }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
}
// A program that keeps the main thread to itself never lets the timer fire (Adobe AIR's runtime, which has its window
// drawn each frame with -displayIfNeeded), so a window's own display calls dump it too.
bool isDumpedWindow(id receiver) { return windowDumpPath() && isWindow(receiver); }
}  // namespace
B32_OVERRIDE_WHEN(isDumpedWindow, "displayIfNeeded", "display") {
    NSWindow *window = (NSWindow *)o.receiver;
    if (o.sel == @selector(display))
        [window display];
    else
        [window displayIfNeeded];
    if (window.isVisible) dumpWindow(window);
}

// int NSApplicationMain(int argc, const char *argv[]): the host's, on the
// host's arguments; the Info.plist it reads is the guest's.
B32_THUNK(_NSApplicationMain) {
    startWindowDumps();
    latchPresses();
    NSString *principal = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPrincipalClass"];
    Class cls = principal ? NSClassFromString(principal) : Nil;
    [cls ?: [NSApplication class] sharedApplication];
    updateNSApp(bridge(c));
    c.ret(uint32_t(NSApplicationMain(*_NSGetArgc(), const_cast<const char **>(*_NSGetArgv()))));
}

B32_THUNK(_NSApplicationLoad) {
    BOOL loaded = NSApplicationLoad();
    latchPresses();
    updateNSApp(bridge(c));
    c.ret(loaded);
}

B32_THUNK(_NSBeep) { NSBeep(); }

// void _NSSetWindowOpacity(int windowNumber, BOOL opaque): AppKit's private call of the 10.2 era, from before
// -[NSWindow setOpaque:]; the window with that number made opaque or not (NekoOnDesktop's see-through window).
B32_THUNK(__NSSetWindowOpacity) {
    NSInteger number = c.args.i32();
    BOOL opaque = (c.args.u32() & 0xFF) != 0;
    void (^work)(void) = ^{
        if (NSWindow *w = [NSApp windowWithWindowNumber:number]) w.opaque = opaque;
    };
    if (pthread_main_np()) work();
    else dispatch_sync(dispatch_get_main_queue(), work);
}
// void NSDisableScreenUpdates(void), NSEnableScreenUpdates(void): window updates aren't held back here (AppKit has
// done nothing with them since 10.11's deprecation); Adobe AIR 3.5 brackets its full-screen switch with them.
B32_THUNK(_NSDisableScreenUpdates) {}
B32_THUNK(_NSEnableScreenUpdates) {}

// AppKit's private artwork of the Aqua theme, which this AppKit no longer has: a plain light strip
// stands in for any of it, so the guest has an image of some size to draw with (Xcode's status bars,
// buttons and table headers).
//   NSImage *_NSGetThemePartImages(int part, int state, int flags)
//   NSImage *_NSGetThemeImage(int which)
//   NSImage *_NSReadThemeImageFromRsrc(int resourceID)
namespace {
GuestAddr themeImage(Call &c) {
    static NSImage *image = [[NSImage imageWithSize:NSMakeSize(1, 22) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [[NSColor colorWithCalibratedWhite:0.88 alpha:1] setFill];
        NSRectFill(rect);
        return YES;
    }] retain];
    return bridge(c).toGuest(image);
}
}  // namespace
B32_THUNK(__NSGetThemePartImages) { c.ret(themeImage(c)); }
B32_THUNK(__NSGetThemeImage) { c.ret(themeImage(c)); }
B32_THUNK(__NSReadThemeImageFromRsrc) { c.ret(themeImage(c)); }

// void NSSetFocusRingStyle(NSFocusRingPlacement): the next drawing's focus ring, as today's AppKit
// still has it.
B32_THUNK(_NSSetFocusRingStyle) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSSetFocusRingStyle(NSFocusRingPlacement(c.args.u32()));
#pragma clang diagnostic pop
}
// void NSShowSystemInfoPanel(NSDictionary *options): the About panel, as -orderFrontStandardAboutPanelWithOptions: shows it.
B32_THUNK(_NSShowSystemInfoPanel) {
    NSDictionary *options = bridge(c).toHost(c.args.ptr());
    [NSApp orderFrontStandardAboutPanelWithOptions:options ?: @{}];
}
// NSDictionary *_NSDictionaryWithAdditionalKeyAndObject(NSDictionary *, id key, id object): a copy with
// one more entry.
B32_THUNK(__NSDictionaryWithAdditionalKeyAndObject) {
    NSDictionary *dictionary = bridge(c).toHost(c.args.ptr());
    id key = bridge(c).toHost(c.args.ptr()), object = bridge(c).toHost(c.args.ptr());
    NSMutableDictionary *copy = dictionary ? [[dictionary mutableCopy] autorelease] : [NSMutableDictionary dictionary];
    if (key && object) copy[key] = object;
    c.ret(bridge(c).toGuest(copy));
}

// NSControlTint _NSDefaultControlTint(void): the tint controls draw in, blue as it was by default.
B32_THUNK(__NSDefaultControlTint) { c.ret(uint32_t(NSBlueControlTint)); }

// -[NSImage lockFocus] throws for an image it can't draw into (one of size zero), and a guest that
// carries on then sends -unlockFocus, which pops a graphics context that was never pushed and stops
// the app. An image the guest couldn't lock isn't unlocked.
namespace {
char lockedFocusKey;
bool isImage(id receiver) { return [receiver isKindOfClass:[NSImage class]]; }
}  // namespace
// -[NSImage TIFFRepresentation] of a picture drawn between -lockFocus and -unlockFocus: one pixel a point, 8 bits a sample with the
// alpha last, as before Retina screens. Today's is the screen's own form, two pixels a point in 16-bit floats, which a program that
// reads or copies the pixels takes for bytes. iconCompo draws a picture again from its pixels three times over, which came to 4096
// pixels a side for one of 512, half a minute each, and then to no picture at all.
namespace {
NSData *drawnImageTIFF(NSImage *image, NSTIFFCompression compression, float factor) {
    static Class snapshot = objc_getClass("NSCGImageSnapshotRep");
    NSMutableArray<NSImageRep *> *reps = [NSMutableArray array];
    bool drawn = false;
    for (NSImageRep *rep in image.representations) {
        const NSInteger w = std::lround(rep.size.width), h = std::lround(rep.size.height);
        if (!snapshot || ![rep isKindOfClass:snapshot] || w < 1 || h < 1) {
            if ([rep isKindOfClass:NSBitmapImageRep.class]) [reps addObject:rep];
            continue;
        }
        NSBitmapImageRep *plain = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:w pixelsHigh:h bitsPerSample:8 samplesPerPixel:4
                                                                             hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
                                                                          bytesPerRow:w * 4 bitsPerPixel:32] autorelease];
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:plain];
        NSGraphicsContext.currentContext = context;
        context.imageInterpolation = NSImageInterpolationHigh;
        [rep drawInRect:NSMakeRect(0, 0, w, h) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1 respectFlipped:NO hints:nil];
        [context flushGraphics];
        [NSGraphicsContext restoreGraphicsState];
        plain.size = rep.size;
        [reps addObject:plain];
        drawn = true;
    }
    if (!drawn) return nil;
    return [NSBitmapImageRep TIFFRepresentationOfImageRepsInArray:reps usingCompression:compression factor:factor];
}
}  // namespace
B32_OVERRIDE_WHEN(isImage, "TIFFRepresentation") {
    auto *image = (NSImage *)o.receiver;
    o.c.ret(o.bridge.toGuest(drawnImageTIFF(image, NSTIFFCompressionNone, 0) ?: image.TIFFRepresentation));
}
B32_OVERRIDE_WHEN(isImage, "TIFFRepresentationUsingCompression:factor:") {
    auto *image = (NSImage *)o.receiver;
    const auto compression = NSTIFFCompression(o.args.u32());
    const float factor = o.args.f32();
    o.c.ret(o.bridge.toGuest(drawnImageTIFF(image, compression, factor) ?: [image TIFFRepresentationUsingCompression:compression factor:factor]));
}
B32_OVERRIDE_WHEN(isImage, "lockFocus") {
    NSImage *image = o.receiver;
    @try {
        [image lockFocus];
    } @catch (NSException *e) {
        log("-[NSImage lockFocus] threw %s: %s; the guest draws nowhere", e.name.UTF8String, e.reason.UTF8String);
        return;
    }
    NSUInteger depth = [objc_getAssociatedObject(image, &lockedFocusKey) unsignedIntegerValue];
    objc_setAssociatedObject(image, &lockedFocusKey, @(depth + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
B32_OVERRIDE_WHEN(isImage, "unlockFocus") {
    NSImage *image = o.receiver;
    NSUInteger depth = [objc_getAssociatedObject(image, &lockedFocusKey) unsignedIntegerValue];
    if (!depth) return;
    objc_setAssociatedObject(image, &lockedFocusKey, depth > 1 ? @(depth - 1) : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [image unlockFocus];
}

// -copy and -copyWithZone: of an instance of a program's NSImage subclass: the host's copy, with the subclass's
// variables copied byte for byte, nothing they point to retained, as NSCopyObject copies. Ballerburg's BallerImage
// keeps its bitmap in a variable of its own, adds no copy method, and tests for hits in copies of its images: with the
// variable left at zero in the copy, the first cannon shot read pixels at address 2 (16 December 2026).
B32_OVERRIDE_WHEN(isImage, "copy", "copyWithZone:") {
    if (!std::strcmp(o.name, "copyWithZone:")) o.args.ptr();
    NSImage *copy = [o.receiver copy];
    GuestAddr guestCopy = o.bridge.toGuest(copy);
    ClassInfo *cls = o.bridge.classOf(o.guestReceiver);
    if (guestCopy && cls && cls->isGuest && o.bridge.classOf(guestCopy) == cls) {
        uint32_t first = cls->instanceSize;
        for (ClassInfo *k = cls; k && k->isGuest; k = k->super)
            for (const GuestIvar &ivar : k->ivars)
                if (ivar.offsetVar) first = std::min(first, o.c.mem.read<uint32_t>(ivar.offsetVar));
        if (first < cls->instanceSize)
            o.c.mem.copyIn(guestCopy + first, o.c.mem.ptr<uint8_t>(o.guestReceiver + first), cls->instanceSize - first);
    }
    o.c.ret(guestCopy);
}

// -[NSView lockFocus] outside drawing: on Mac OS X before 10.14 a program could draw into a view whenever it liked,
// between -lockFocus and -unlockFocus, and the drawing stayed in the window's backing store. Today's views have no
// such store, and that drawing never reaches the screen (Chess 1.1 puts each piece on its board so, after the
// board's -drawRect:). A guest view that locks focus with no drawing under way gets a store of its own, a bitmap of
// its size: made with what its own -drawRect: draws, drawn into between -lockFocus and -unlockFocus, and shown in
// place of the view. Its -drawRect: runs into the store again only for a redraw the program or AppKit asks for
// (-setNeedsDisplay:, -display, a resize), not for showing what was drawn between locks.
namespace {
struct ViewStore {
    CGContextRef bitmap = nullptr;
    NSSize size{};
    CGFloat scale = 1;
    bool showOnly = false;  // the next draw shows the store as it is
};
std::unordered_map<NSView *, ViewStore> viewStores;     // main thread
std::unordered_map<NSView *, std::vector<char>> locks;  // each -lockFocus not yet unlocked: Store, Nested or Host
std::unordered_map<Class, IMP> wrappedDrawRect;         // a guest view class's own -drawRect:, wrapped
std::vector<NSView *> drawingViews;                      // views whose -drawRect: is running, innermost last
bool isGuestView(id receiver) {
    return [receiver isKindOfClass:[NSView class]] && b32::objc::Bridge::shared()->isShadowClass(object_getClass(receiver));
}
bool isStoreView(id receiver) { return isGuestView(receiver) && viewStores.count((NSView *)receiver); }
IMP originalDrawRect(id view) {
    for (Class cls = object_getClass(view); cls; cls = class_getSuperclass(cls))
        if (auto it = wrappedDrawRect.find(cls); it != wrappedDrawRect.end()) return it->second;
    return nullptr;
}
void callDrawRect(NSView *view, IMP drawRect, NSRect rect) {
    drawingViews.push_back(view);
    reinterpret_cast<void (*)(id, SEL, NSRect)>(drawRect)(view, @selector(drawRect:), rect);
    drawingViews.pop_back();
}
// The view's coordinates in the store's bitmap (a -drawRect: can run into it while the program has it locked).
void storeTransform(NSView *view, ViewStore &store) {
    CGContextRef g = store.bitmap;
    // From the bitmap's own coordinates, whatever a -lockFocus still open has set.
    CGContextConcatCTM(g, CGAffineTransformInvert(CGContextGetCTM(g)));
    CGContextScaleCTM(g, store.scale, store.scale);
    if (view.isFlipped) {
        CGContextTranslateCTM(g, 0, store.size.height);
        CGContextScaleCTM(g, 1, -1);
    }
    CGContextTranslateCTM(g, -view.bounds.origin.x, -view.bounds.origin.y);
}
// Runs the view's -drawRect: for `rect` into its store.
void drawIntoStore(NSView *view, ViewStore &store, NSRect rect) {
    IMP drawRect = originalDrawRect(view);
    if (!drawRect) return;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:store.bitmap flipped:view.isFlipped];
    CGContextSaveGState(store.bitmap);
    storeTransform(view, store);
    CGContextClipToRect(store.bitmap, rect);
    // What is under a view that is not opaque was drawn again before it, over the view's last drawing (the knob of NicePlayer's slider
    // stayed at each place it had been).
    if (!view.opaque) CGContextClearRect(store.bitmap, rect);
    callDrawRect(view, drawRect, rect);
    CGContextRestoreGState(store.bitmap);
    [NSGraphicsContext restoreGraphicsState];
}
// A store of the view's present size, made and filled by -drawRect: when there's none or the size changed; true then.
bool ensureStore(NSView *view, ViewStore &store) {
    NSSize size = view.bounds.size;
    CGFloat scale = view.window ? view.window.backingScaleFactor : 1;
    if (store.bitmap && NSEqualSizes(size, store.size) && scale == store.scale) return false;
    if (store.bitmap) CGContextRelease(store.bitmap);
    store.size = size, store.scale = scale;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    store.bitmap = CGBitmapContextCreate(nullptr, size_t(std::max(1.0, size.width * scale)), size_t(std::max(1.0, size.height * scale)),
                                         8, 0, space, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    drawIntoStore(view, store, view.bounds);
    return true;
}
// The wrapper: a view with a store draws into it (unless only showing it) and shows it; any other runs as it was.
void wrappedViewDrawRect(id self, SEL _cmd, NSRect rect) {
    NSView *view = self;
    IMP original = originalDrawRect(view);
    auto it = viewStores.find(view);
    if (it == viewStores.end()) {
        if (original) callDrawRect(view, original, rect);
        return;
    }
    ViewStore &store = it->second;
    if (!ensureStore(view, store) && !store.showOnly) drawIntoStore(view, store, rect);
    store.showOnly = false;
    CGImageRef image = CGBitmapContextCreateImage(store.bitmap);
    if (!image) return;
    NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithCGImage:image] autorelease];
    CGImageRelease(image);
    [rep drawInRect:view.bounds fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1 respectFlipped:YES hints:nil];
}
void wrapDrawRect(Class cls) {
    if (wrappedDrawRect.count(cls)) return;
    Method m = class_getInstanceMethod(cls, @selector(drawRect:));
    if (!m) return;
    wrappedDrawRect[cls] = method_getImplementation(m);
    if (!class_addMethod(cls, @selector(drawRect:), reinterpret_cast<IMP>(wrappedViewDrawRect), method_getTypeEncoding(m)))
        method_setImplementation(m, reinterpret_cast<IMP>(wrappedViewDrawRect));
}
// The host's own -lockFocus and -unlockFocus (past the guest's classes).
void superSend(NSView *view, SEL sel) {
    Class super = object_getClass(view);
    while (b32::objc::Bridge::shared()->isShadowClass(super)) super = class_getSuperclass(super);
    struct objc_super sup{view, super};
    reinterpret_cast<void (*)(struct objc_super *, SEL)>(objc_msgSendSuper)(&sup, sel);
}
}  // namespace
// The guest's own -lockFocus calling [super lockFocus] (an NSView subclass that attaches its OpenGL context after it,
// as Apple's samples do: Fortress Under Siege's MyOpenGLView) gets this too: for a guest view, this is NSView's.
// -lockFocusIfCanDraw is this with an answer, YES for a view in a window and not hidden (Rawker's histogram was empty).
B32_OVERRIDE_WHEN_SUPER(isGuestView, "lockFocus", "lockFocusIfCanDraw") {
    NSView *view = o.receiver;
    if (std::strcmp(o.name, "lockFocusIfCanDraw") == 0) {
        const bool can = view.window && !view.hiddenOrHasHiddenAncestor;
        o.c.ret(can ? 1 : 0);
        if (!can) return;
    }
    std::vector<char> &held = locks[view];
    // In the view's own drawing: on in the context it draws in.
    if (std::find(drawingViews.begin(), drawingViews.end(), view) != drawingViews.end()) {
        [NSGraphicsContext saveGraphicsState];
        held.push_back('N');
        return;
    }
    // No window, or a view that draws with OpenGL (one that answers -openGLContext, as GLUT's GLUTView and
    // NSOpenGLView do), which has no use for a store: AppKit's lockFocus. A store's first -drawRect: ran GLUT's
    // during glutCreateWindow, which locks and unlocks its new view, and spent the window's one reshape before the
    // program had set its callback (FallingUp's projection stayed the identity, and its blocks were never seen).
    if (!view.window || [view respondsToSelector:@selector(openGLContext)]) {
        superSend(view, @selector(lockFocus));
        held.push_back('H');
        return;
    }
    wrapDrawRect(object_getClass(view));
    auto it = viewStores.find(view);
    if (it == viewStores.end()) {
        static bool said = false;
        if (!said) log("-[%s lockFocus] with no drawing under way: the view keeps a store of what's drawn", object_getClassName(view));
        said = true;
        it = viewStores.emplace(view, ViewStore{}).first;
    }
    ViewStore &store = it->second;
    ensureStore(view, store);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:store.bitmap flipped:view.isFlipped];
    CGContextSaveGState(store.bitmap);
    storeTransform(view, store);
    held.push_back('S');
}
B32_OVERRIDE_WHEN_SUPER(isGuestView, "unlockFocus") {
    NSView *view = o.receiver;
    auto it = locks.find(view);
    if (it == locks.end() || it->second.empty()) return superSend(view, @selector(unlockFocus));
    char kind = it->second.back();
    it->second.pop_back();
    if (kind == 'H') return superSend(view, @selector(unlockFocus));
    if (kind == 'S') {
        ViewStore &store = viewStores[view];
        CGContextRestoreGState(store.bitmap);
        store.showOnly = true;
        view.needsDisplay = YES;
    }
    [NSGraphicsContext restoreGraphicsState];
}
// A redraw the program asks for runs -drawRect: into the store again.
B32_OVERRIDE_WHEN(isStoreView, "setNeedsDisplay:") {
    NSView *view = o.receiver;
    bool flag = o.args.u32() & 0xFF;
    if (flag) viewStores[view].showOnly = false;
    view.needsDisplay = flag;
}
B32_OVERRIDE_WHEN(isStoreView, "setNeedsDisplayInRect:") {
    NSView *view = o.receiver;
    float x = o.args.structFloat(), y = o.args.structFloat(), w = o.args.structFloat(), h = o.args.structFloat();
    NSRect r = NSMakeRect(x, y, w, h);
    viewStores[view].showOnly = false;
    [view setNeedsDisplayInRect:r];
}
B32_OVERRIDE_WHEN(isStoreView, "display") {
    NSView *view = o.receiver;
    viewStores[view].showOnly = false;
    [view display];
}

// void PSWait(void): waited until what was drawn had reached the screen. A program drawing between -lockFocus and
// -unlockFocus in a loop of its own (Chess dragging a piece) calls it to show each step, and AppKit shows nothing
// until that loop ends; each view with a store shows it now, as it stands.
B32_THUNK(_PSWait) {
    for (auto &[view, store] : viewStores) {
        auto held = locks.find(view);
        bool open = held != locks.end() && std::count(held->second.begin(), held->second.end(), 'S');
        if (open) store.showOnly = true, view.needsDisplay = YES;
        if (view.needsDisplay) [view displayIfNeeded];
    }
    if (CGContextRef g = NSGraphicsContext.currentContext.CGContext) CGContextFlush(g);
}

// -[NSGraphicsContext graphicsPort] is declared void *; it's the context's CGContext, which the guest's
// Quartz calls take as the object it is.
namespace {
bool isGraphicsContext(id receiver) { return [receiver isKindOfClass:[NSGraphicsContext class]]; }
}  // namespace
// +[NSGraphicsContext graphicsContextWithWindow:]: drawing straight into a window outside -drawRect: (SDL 1.2's
// software surfaces blit there each frame) no longer reaches the screen. The window gets a bitmap of its content's
// size instead, and each CGContextFlush of it puts the picture on the content view's layer.
namespace b32 {
extern void (*contextFlushHook)(CGContextRef);
}
namespace {
bool isGraphicsContextClass(id receiver) { return receiver == [NSGraphicsContext class]; }
std::mutex windowBitmapsLock;
std::unordered_map<CGContextRef, NSWindow *> windowOfBitmap;
char windowBitmapKey;
void showWindowBitmap(CGContextRef ctx) {
    NSWindow *window = nil;
    {
        std::lock_guard guard(windowBitmapsLock);
        auto it = windowOfBitmap.find(ctx);
        if (it == windowOfBitmap.end()) return;
        window = it->second;
    }
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    if (!image) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSView *view = window.contentView;
        view.wantsLayer = YES;
        view.layer.contents = (__bridge id)image;
        CGImageRelease(image);
    });
}
}  // namespace
B32_OVERRIDE_WHEN(isGraphicsContextClass, "graphicsContextWithWindow:") {
    NSWindow *window = (NSWindow *)o.bridge.toHost(o.args.ptr());
    NSSize size = window.contentView.bounds.size;
    NSGraphicsContext *existing = objc_getAssociatedObject(window, &windowBitmapKey);
    if (existing && CGBitmapContextGetWidth(existing.CGContext) == size_t(size.width) &&
        CGBitmapContextGetHeight(existing.CGContext) == size_t(size.height)) {
        o.c.ret(o.bridge.toGuest(existing));
        return;
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef bitmap = CGBitmapContextCreate(nullptr, size_t(size.width), size_t(size.height), 8, 0, space,
                                                kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithCGContext:bitmap flipped:NO];
    CGContextRelease(bitmap);
    objc_setAssociatedObject(window, &windowBitmapKey, context, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    {
        std::lock_guard guard(windowBitmapsLock);
        windowOfBitmap[context.CGContext] = window;
    }
    b32::contextFlushHook = showWindowBitmap;
    o.c.ret(o.bridge.toGuest(context));
}
// +[NSGraphicsContext graphicsContextWithGraphicsPort:flipped:] takes the CGContext as void *, so it comes as the
// guest's reference to it, not a host pointer (Otis draws its pieces into bitmap contexts this way).
B32_OVERRIDE_WHEN(isGraphicsContextClass, "graphicsContextWithGraphicsPort:flipped:") {
    auto ctx = (CGContextRef)o.bridge.toHost(o.args.ptr());
    bool flipped = o.args.u32() & 0xff;
    o.c.ret(ctx ? o.bridge.toGuest([NSGraphicsContext graphicsContextWithCGContext:ctx flipped:flipped]) : 0);
}
// +[CIPlugIn loadPlugIn:allowNonExecutable:], +loadPlugIn: with an image unit of the program's (i386 code, which the host's loader does
// not open): its principal class is loaded as a bundle's, and each filter in its Description.plist (CIPlugInFilterList) is registered
// under its name, made from the class of that name (Rawker's grayscale filter).
@interface B32FilterMaker : NSObject <CIFilterConstructor>
@end
@implementation B32FilterMaker
- (CIFilter *)filterWithName:(NSString *)name { return [[[NSClassFromString(name) alloc] init] autorelease]; }
@end
namespace {
bool isPlugInClass(id r) { return r == objc_getClass("CIPlugIn"); }
}  // namespace
B32_OVERRIDE_WHEN(isPlugInClass, "loadPlugIn:allowNonExecutable:", "loadPlugIn:") {
    NSURL *url = o.bridge.toHost(o.args.ptr());
    NSBundle *bundle = [url isKindOfClass:NSURL.class] ? [NSBundle bundleWithURL:url] : nil;
    if (!bundle) return;
    if (!bundle.executablePath) {  // kernels only
        reinterpret_cast<void (*)(id, SEL, NSURL *, BOOL)>(objc_msgSend)(o.receiver, sel_registerName("loadPlugIn:allowNonExecutable:"), url, YES);
        return;
    }
    id plugIn = [[bundle.principalClass alloc] init];
    if ([plugIn respondsToSelector:@selector(load:)]) reinterpret_cast<BOOL (*)(id, SEL, void *)>(objc_msgSend)(plugIn, @selector(load:), nullptr);
    NSDictionary *description = [NSDictionary dictionaryWithContentsOfFile:[bundle pathForResource:@"Description" ofType:@"plist"]];
    static B32FilterMaker *maker = [[B32FilterMaker alloc] init];
    for (NSString *name in description[@"CIPlugInFilterList"])
        if (NSClassFromString(name)) [CIFilter registerFilterName:name constructor:maker classAttributes:@{kCIAttributeFilterDisplayName: name}];
    log("image unit %s: its class %s, %lu filters", bundle.bundlePath.lastPathComponent.UTF8String, class_getName(bundle.principalClass),
        (unsigned long)[description[@"CIPlugInFilterList"] count]);
}
B32_OVERRIDE_WHEN(isGraphicsContext, "graphicsPort") {
    o.c.ret(o.bridge.toGuest((id)static_cast<NSGraphicsContext *>(o.receiver).CGContext));
}

// -[CALayer setLayoutManager:] of the layer that AppKit makes for a view with wantsLayer. Today's AppKit throws for its own layers. Before,
// a CAConstraintLayoutManager there placed the sublayers, and Soundboard's tiles are placed so.
namespace {
bool isLayer(id receiver) { return [receiver isKindOfClass:[CALayer class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isLayer, "setLayoutManager:") {
    id manager = o.bridge.toHost(o.args.ptr());
    static const auto set = reinterpret_cast<void (*)(id, SEL, id)>(class_getMethodImplementation([CALayer class], @selector(setLayoutManager:)));
    set(o.receiver, @selector(setLayoutManager:), manager);
    [static_cast<CALayer *>(o.receiver) setNeedsLayout];
}

// SFAuthorizationView, the lock button that asks for an administrator's password. A guest is given no privileges (core/thunks/security.mm), so
// the view stays locked and disabled and shows no password box. Its rights are an AuthorizationRights structure of 32-bit pointers, which the
// view would read as 64-bit ones, and Pref Setter stopped there with its first document window.
namespace {
bool isAuthorizationView(id receiver) {
    static Class const view = objc_getClass("SFAuthorizationView");
    return view && [receiver isKindOfClass:view];
}
}  // namespace
B32_OVERRIDE_WHEN(isAuthorizationView, "setAuthorizationRights:") {
    o.args.ptr();
    [static_cast<NSControl *>(o.receiver) setEnabled:NO];
}
B32_OVERRIDE_WHEN(isAuthorizationView, "setString:") {
    o.args.ptr();
    [static_cast<NSControl *>(o.receiver) setEnabled:NO];
}
B32_OVERRIDE_WHEN(isAuthorizationView, "setEnabled:") { o.args.u32(); }
B32_OVERRIDE_WHEN(isAuthorizationView, "authorizationRights") { o.c.ret(0u); }
B32_OVERRIDE_WHEN(isAuthorizationView, "authorization") { o.c.ret(0u); }
B32_OVERRIDE_WHEN(isAuthorizationView, "authorizationState") { o.c.ret(1u); }  // SFAuthorizationViewLockedState
B32_OVERRIDE_WHEN(isAuthorizationView, "authorize:") {
    o.args.ptr();
    o.c.ret(0u);
}
B32_OVERRIDE_WHEN(isAuthorizationView, "updateStatus:") {
    o.args.ptr();
    o.c.ret(0u);
}

// -[NSImageView setImageScaling:] marks the view for drawing whether the scaling changes or not. zonViewer's view keeps a new picture
// itself, with no word to AppKit, and sends this after it. Its first picture was not drawn until the size was changed.
namespace {
bool isImageView(id receiver) { return [receiver isKindOfClass:[NSImageView class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isImageView, "setImageScaling:") {
    NSImageView *view = o.receiver;
    view.imageScaling = NSImageScaling(o.args.u32());
    view.needsDisplay = YES;
}

// NSBitmapImageRep's planes: -initWithBitmapDataPlanes:... takes an array of up to five plane pointers
// (or NULL, for the rep to allocate them), and -getBitmapDataPlanes: fills one in, neither of which the
// type encoding (unsigned char **) describes. The planes live in guest memory, so the guest can write
// them (SDL 1.2 builds its cursors this way); the host rep gets their host addresses. Planes the host
// allocated itself (reps made from data or an image) are copied to guest memory to be read.
namespace {
bool isBitmapRep(id receiver) { return [receiver isKindOfClass:[NSBitmapImageRep class]]; }
char guestPlanesKey;
struct GuestPlanes {
    GuestAddr planes[5] = {};
};
GuestPlanes *guestPlanes(id rep) {
    NSValue *v = objc_getAssociatedObject(rep, &guestPlanesKey);
    return v ? static_cast<GuestPlanes *>(v.pointerValue) : nullptr;
}
void initBitmapRep(OverrideCall &o, bool withFormat) {
    GuestAddr planesIn = o.args.ptr();
    int32_t w = int32_t(o.args.u32()), h = int32_t(o.args.u32());
    int32_t bps = int32_t(o.args.u32()), spp = int32_t(o.args.u32());
    BOOL alpha = o.args.u32() & 0xff, planar = o.args.u32() & 0xff;
    NSString *space = o.bridge.toHost(o.args.ptr());
    NSBitmapFormat format = withFormat ? NSBitmapFormat(o.args.u32()) : NSBitmapFormat(0);
    int32_t rowBytes = int32_t(o.args.u32()), bpp = int32_t(o.args.u32());
    int count = planar ? std::max(spp, 1) : 1;
    int32_t pixelBits = planar ? bps : (bpp ? bpp : bps * spp);
    int32_t row = rowBytes ? rowBytes : (w * pixelBits + 7) / 8;
    auto *g = new GuestPlanes;
    unsigned char *host[5] = {};
    for (int i = 0; i < count && i < 5; i++) {
        GuestAddr p = planesIn ? o.c.mem.read<uint32_t>(planesIn + 4 * i) : 0;
        if (!p && !planesIn) p = o.c.heap.calloc(1, uint32_t(std::max(row * h, 1)));
        if (!p) continue;
        g->planes[i] = p;
        host[i] = o.c.mem.ptr<unsigned char>(p);
    }
    NSBitmapImageRep *rep = static_cast<NSBitmapImageRep *>(o.receiver);
    rep = withFormat ? [rep initWithBitmapDataPlanes:host pixelsWide:w pixelsHigh:h bitsPerSample:bps
                                     samplesPerPixel:spp hasAlpha:alpha isPlanar:planar colorSpaceName:space
                                        bitmapFormat:format bytesPerRow:rowBytes bitsPerPixel:bpp]
                     : [rep initWithBitmapDataPlanes:host pixelsWide:w pixelsHigh:h bitsPerSample:bps
                                     samplesPerPixel:spp hasAlpha:alpha isPlanar:planar colorSpaceName:space
                                         bytesPerRow:rowBytes bitsPerPixel:bpp];
    if (!rep) {
        delete g;
        return o.c.ret(0);
    }
    // The planes stay with the guest heap for the rep's life and after it (no hook on its dealloc).
    objc_setAssociatedObject(rep, &guestPlanesKey, [NSValue valueWithPointer:g], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    o.c.ret(o.bridge.toGuest(rep));
}
GuestPlanes *planesFor(OverrideCall &o) {
    NSBitmapImageRep *rep = o.receiver;
    if (GuestPlanes *g = guestPlanes(rep)) {
        // Asked for again, the planes are about to be written: the rep drops the picture it made of them for drawing. Virtual ][ writes each
        // frame of its screen so, and showed the first for ever.
        [rep bitmapData];
        return g;
    }
    auto *g = new GuestPlanes;
    unsigned char *host[5] = {};
    [rep getBitmapDataPlanes:host];
    uint32_t size = uint32_t(rep.bytesPerPlane);
    for (int i = 0; i < 5 && host[i]; i++) {
        g->planes[i] = o.c.heap.alloc(std::max(size, 1u));
        std::memcpy(o.c.mem.ptr<unsigned char>(g->planes[i]), host[i], size);
    }
    log("-[NSBitmapImageRep %s]: host planes copied to guest memory; guest writes won't reach the rep", o.name);
    objc_setAssociatedObject(rep, &guestPlanesKey, [NSValue valueWithPointer:g], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return g;
}
}  // namespace
B32_OVERRIDE_WHEN(isBitmapRep,
                  "initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:"
                  "colorSpaceName:bytesPerRow:bitsPerPixel:") {
    initBitmapRep(o, false);
}
B32_OVERRIDE_WHEN(isBitmapRep,
                  "initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:"
                  "colorSpaceName:bitmapFormat:bytesPerRow:bitsPerPixel:") {
    initBitmapRep(o, true);
}
B32_OVERRIDE_WHEN(isBitmapRep, "getBitmapDataPlanes:") {
    GuestAddr out = o.args.ptr();
    GuestPlanes *g = planesFor(o);
    for (int i = 0; i < 5 && out; i++) o.c.mem.write<uint32_t>(out + 4 * i, g->planes[i]);
}
B32_OVERRIDE_WHEN(isBitmapRep, "bitmapData") { o.c.ret(planesFor(o)->planes[0]); }
// -[NSBitmapImageRep getPixel:atX:y:] and -setPixel:atX:y: of the plain 8-bit formats, read and written here. A program that goes
// over a picture one pixel at a time sends millions of these (iconCompo), and the usual way to a host method is much slower.
namespace {
uint8_t *plainPixel(NSBitmapImageRep *rep, NSInteger x, NSInteger y) {
    if (rep.bitsPerSample != 8 || rep.isPlanar || (rep.bitmapFormat & ~NSBitmapFormatAlphaNonpremultiplied) || rep.bitsPerPixel != rep.samplesPerPixel * 8 ||
        x < 0 || y < 0 || x >= rep.pixelsWide || y >= rep.pixelsHigh)
        return nullptr;
    uint8_t *data = rep.bitmapData;
    return data ? data + y * rep.bytesPerRow + x * rep.samplesPerPixel : nullptr;
}
}  // namespace
B32_OVERRIDE_WHEN(isBitmapRep, "getPixel:atX:y:") {
    auto *rep = (NSBitmapImageRep *)o.receiver;
    const GuestAddr out = o.args.ptr();
    const NSInteger x = o.args.i32(), y = o.args.i32();
    if (!out) return;
    if (const uint8_t *at = plainPixel(rep, x, y)) {
        for (NSInteger i = 0; i < rep.samplesPerPixel; i++) o.c.mem.write<uint32_t>(out + 4 * uint32_t(i), at[i]);
        return;
    }
    NSUInteger samples[8] = {};
    [rep getPixel:samples atX:x y:y];
    for (NSInteger i = 0; i < std::min<NSInteger>(8, rep.samplesPerPixel); i++) o.c.mem.write<uint32_t>(out + 4 * uint32_t(i), uint32_t(samples[i]));
}
B32_OVERRIDE_WHEN(isBitmapRep, "setPixel:atX:y:") {
    auto *rep = (NSBitmapImageRep *)o.receiver;
    const GuestAddr from = o.args.ptr();
    const NSInteger x = o.args.i32(), y = o.args.i32();
    // A NULL pixel (iconCompo clears its new picture with one) leaves the picture as it is.
    if (!from) return;
    if (uint8_t *at = plainPixel(rep, x, y)) {
        for (NSInteger i = 0; i < rep.samplesPerPixel; i++) at[i] = uint8_t(o.c.mem.read<uint32_t>(from + 4 * uint32_t(i)));
        return;
    }
    NSUInteger samples[8] = {};
    for (NSInteger i = 0; i < std::min<NSInteger>(8, rep.samplesPerPixel); i++) samples[i] = o.c.mem.read<uint32_t>(from + 4 * uint32_t(i));
    [rep setPixel:samples atX:x y:y];
}
// -[NSBitmapImageRep initWithFocusedViewRect:]: what the focused view or image holds in the rect, as the AppKit
// of 10.6 gave it: one pixel a point, 8-bit RGBA with the alpha last. Today's is the backing's own (two pixels
// a point on a Retina screen, 16-bit floats), which a program reading bytes itself takes apart wrongly
// (cocos2d for Mac reads every fourth byte as a label's alpha: its text came out on black boxes). In a flipped
// context 10.13 gave the rows top first, as they are seen, and today's AppKit gives them bottom first; they are
// turned over (Destination Treasure Island's menu words, drawn in an image set flipped, came out upside down).
B32_OVERRIDE_WHEN(isBitmapRep, "initWithFocusedViewRect:") {
    bool flipped = NSGraphicsContext.currentContext.isFlipped;
    NSRect rect;
    rect.origin.x = o.args.structFloat();
    rect.origin.y = o.args.structFloat();
    rect.size.width = o.args.structFloat();
    rect.size.height = o.args.structFloat();
    NSBitmapImageRep *backing = [[(NSBitmapImageRep *)o.receiver initWithFocusedViewRect:rect] autorelease];
    NSInteger w = std::max<NSInteger>(1, NSInteger(rect.size.width + 0.5)), h = std::max<NSInteger>(1, NSInteger(rect.size.height + 0.5));
    if (!backing) return o.c.ret(0);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:w pixelsHigh:h bitsPerSample:8
                                                               samplesPerPixel:4 hasAlpha:YES isPlanar:NO
                                                                colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:w * 4 bitsPerPixel:32];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    NSGraphicsContext.currentContext = context;
    context.imageInterpolation = NSImageInterpolationHigh;
    if (flipped) {
        NSAffineTransform *turn = [NSAffineTransform transform];
        [turn translateXBy:0 yBy:h];
        [turn scaleXBy:1 yBy:-1];
        [turn concat];
    }
    [backing drawInRect:NSMakeRect(0, 0, w, h) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1 respectFlipped:NO hints:nil];
    [context flushGraphics];
    [NSGraphicsContext restoreGraphicsState];
    o.c.ret(o.bridge.toGuest(rep));
}

// NSArray *_NSUniqueMenuItemNamesForFullPaths(NSArray *paths): AppKit's private names for a menu of
// files (Xcode 3's Window menu), gone from today's AppKit: each file's name, with its folder's after
// it where two files share a name.
B32_THUNK(__NSUniqueMenuItemNamesForFullPaths) {
    NSArray *paths = bridge(c).toHost(c.args.ptr());
    NSCountedSet *names = [NSCountedSet set];
    for (NSString *path in paths) [names addObject:path.lastPathComponent];
    NSMutableArray *unique = [NSMutableArray arrayWithCapacity:paths.count];
    for (NSString *path in paths) {
        NSString *name = path.lastPathComponent;
        if ([names countForObject:name] > 1)
            name = [NSString stringWithFormat:@"%@ \u2014 %@", name, path.stringByDeletingLastPathComponent.lastPathComponent];
        [unique addObject:name];
    }
    c.ret(bridge(c).toGuest(unique));
}

// void NSCountWindows(NSInteger *count) and void NSWindowList(NSInteger size, NSInteger list[]):
// the app's windows, front to back, by number.
B32_THUNK(_NSCountWindows) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, int32_t([NSWindow windowNumbersWithOptions:0].count));
}
B32_THUNK(_NSWindowList) {
    int32_t size = c.args.i32();
    GuestAddr list = c.args.ptr();
    NSArray<NSNumber *> *numbers = [NSWindow windowNumbersWithOptions:0];
    for (int32_t i = 0; list && i < size && i < int32_t(numbers.count); i++)
        c.mem.write<int32_t>(list + uint32_t(i) * 4, int32_t(numbers[NSUInteger(i)].integerValue));
}

// --- drawing --------------------------------------------------------------------------------

// --- Display PostScript's client calls (PSmoveto, PSstroke, ...) ---------------------------------------------------
// Mac OS X 10.0-10.3 programs still drew with them (Stickies its note's corner, Chess its board), into the focused
// view. They go to the current context's Core Graphics state: its path, colours, line width and transform. Floats
// are passed as floats.
namespace {
CGContextRef psContext() {
    NSGraphicsContext *g = NSGraphicsContext.currentContext;
    return g ? g.CGContext : nullptr;
}
}  // namespace
B32_THUNK(_PSmoveto) {
    float x = c.args.f32(), y = c.args.f32();
    if (CGContextRef g = psContext()) CGContextMoveToPoint(g, x, y);
}
B32_THUNK(_PSlineto) {
    float x = c.args.f32(), y = c.args.f32();
    if (CGContextRef g = psContext()) CGContextAddLineToPoint(g, x, y);
}
B32_THUNK(_PSrlineto) {
    float dx = c.args.f32(), dy = c.args.f32();
    if (CGContextRef g = psContext(); g && !CGContextIsPathEmpty(g)) {
        CGPoint p = CGContextGetPathCurrentPoint(g);
        CGContextAddLineToPoint(g, p.x + dx, p.y + dy);
    }
}
B32_THUNK(_PSnewpath) {
    if (CGContextRef g = psContext()) CGContextBeginPath(g);
}
B32_THUNK(_PSclosepath) {
    if (CGContextRef g = psContext()) CGContextClosePath(g);
}
B32_THUNK(_PSstroke) {
    if (CGContextRef g = psContext()) CGContextStrokePath(g);
}
B32_THUNK(_PSfill) {
    if (CGContextRef g = psContext()) CGContextFillPath(g);
}
B32_THUNK(_PSclip) {
    if (CGContextRef g = psContext()) CGContextClip(g);
}
// The clipping path as the current path: its bounding box (Core Graphics keeps no clip path to read back).
B32_THUNK(_PSclippath) {
    if (CGContextRef g = psContext()) {
        CGContextBeginPath(g);
        CGContextAddRect(g, CGContextGetClipBoundingBox(g));
    }
}
B32_THUNK(_PSgsave) {
    if (CGContextRef g = psContext()) CGContextSaveGState(g);
}
B32_THUNK(_PSgrestore) {
    if (CGContextRef g = psContext()) CGContextRestoreGState(g);
}
B32_THUNK(_PSsetgray) {
    float gray = c.args.f32();
    if (CGContextRef g = psContext()) {
        CGContextSetGrayFillColor(g, gray, 1);
        CGContextSetGrayStrokeColor(g, gray, 1);
    }
}
B32_THUNK(_PSsetlinewidth) {
    float width = c.args.f32();
    if (CGContextRef g = psContext()) CGContextSetLineWidth(g, width);
}
B32_THUNK(_PStranslate) {
    float x = c.args.f32(), y = c.args.f32();
    if (CGContextRef g = psContext()) CGContextTranslateCTM(g, x, y);
}
B32_THUNK(_PSrotate) {  // degrees, counterclockwise
    float angle = c.args.f32();
    if (CGContextRef g = psContext()) CGContextRotateCTM(g, angle * M_PI / 180);
}
B32_THUNK(_PSrectfill) {
    float x = c.args.f32(), y = c.args.f32(), w = c.args.f32(), h = c.args.f32();
    if (CGContextRef g = psContext()) CGContextFillRect(g, CGRectMake(x, y, w, h));
}
B32_THUNK(_PSrectstroke) {
    float x = c.args.f32(), y = c.args.f32(), w = c.args.f32(), h = c.args.f32();
    if (CGContextRef g = psContext()) CGContextStrokeRect(g, CGRectMake(x, y, w, h));
}
// void PScompositerect(float x, float y, float w, float h, int op): the current colour with an NSCompositingOperation.
B32_THUNK(_PScompositerect) {
    float x = c.args.f32(), y = c.args.f32(), w = c.args.f32(), h = c.args.f32();
    int op = c.args.i32();
    // A fill with plus-darker had a black colour leave what's under it as it was: Chess 1.1 tints its pieces so, with
    // black as the shipped colour for both sides, and its pieces show in their own shades. Today's plus-darker
    // (source + destination - 1) turns them black; plus-lighter (source + destination) is what leaves them. Inferred
    // from Chess's defaults, not seen on Mac OS X 10.1.
    if (op == NSCompositingOperationPlusDarker) op = NSCompositingOperationPlusLighter;
    if (psContext()) NSRectFillUsingOperation(NSMakeRect(x, y, w, h), NSCompositingOperation(op));
}
// void PScomposite(float x, float y, float w, float h, int gstate, float dx, float dy, int op): copies from another
// graphics state's device (a window's), which has no counterpart here: logged once, nothing drawn.
B32_THUNK(_PScomposite) {
    static bool said = false;
    if (!said) log("PScomposite: copying from another graphics state isn't done (nothing drawn)");
    said = true;
}

// A window's views and its background were one picture, so a view filled with the clear color cleared the background too, and
// a window that is not opaque was seen through there. Each view has a layer now. The background is made clear when such a fill
// is of the whole window (PixelConduit's labels, in a window over its node view).
void b32::appkit::clearedInView(NSRect rect) {
    NSView *view = NSView.focusView;
    NSWindow *window = view.window;
    if (!window || window.opaque || (window.styleMask & NSWindowStyleMaskTitled) || window.backgroundColor.alphaComponent == 0) return;
    NSRect all = window.contentView.bounds, filled = [view convertRect:NSIntersectionRect(rect, view.bounds) toView:window.contentView];
    if (NSContainsRect(NSInsetRect(filled, -1, -1), all)) window.backgroundColor = NSColor.clearColor;
}
void b32::appkit::clearedInContext(CGContextRef context, CGRect rect) {
    if (context && context == NSGraphicsContext.currentContext.CGContext) clearedInView(rect);
}
static bool fillIsClear() {
    using Get = CGColorRef (*)(CGContextRef);
    static Get get = (Get)dlsym(RTLD_DEFAULT, "CGContextGetFillColorAsColor");
    CGContextRef g = NSGraphicsContext.currentContext.CGContext;
    CGColorRef color = get && g ? get(g) : nullptr;
    return color && CGColorGetAlpha(color) == 0;
}
B32_THUNK(_NSRectFill) {
    NSRect r = rectArg(c);
    NSRectFill(r);
    if (fillIsClear()) b32::appkit::clearedInView(r);
}
// The window's opaque background was under all that a view drew, so "source atop" and "source in" drew the whole picture. Each view has a clear
// layer of its own now, and nothing is drawn there with either. In a view of an opaque window both are a plain drawing (DMG Architect's
// background picture).
static NSCompositingOperation overWindow(uint32_t operation) {
    const auto asked = NSCompositingOperation(operation);
    if (asked != NSCompositingOperationSourceAtop && asked != NSCompositingOperationSourceIn) return asked;
    return b32::appkit::isViewContext(NSGraphicsContext.currentContext.CGContext) && NSView.focusView.window.opaque ? NSCompositingOperationSourceOver : asked;
}
static bool isImageForView(id receiver) { return [receiver isKindOfClass:[NSImage class]] && NSView.focusView; }
static NSRect rectOf(OverrideCall &o) {
    const float x = o.args.f32(), y = o.args.f32(), w = o.args.f32(), h = o.args.f32();
    return NSMakeRect(x, y, w, h);
}
static NSPoint pointOf(OverrideCall &o) {
    const float x = o.args.f32(), y = o.args.f32();
    return NSMakePoint(x, y);
}
B32_OVERRIDE_WHEN(isImageForView, "drawInRect:fromRect:operation:fraction:") {
    const NSRect to = rectOf(o), from = rectOf(o);
    const uint32_t operation = o.args.u32();
    [(NSImage *)o.receiver drawInRect:to fromRect:from operation:overWindow(operation) fraction:o.args.f32()];
}
B32_OVERRIDE_WHEN(isImageForView, "drawAtPoint:fromRect:operation:fraction:") {
    const NSPoint to = pointOf(o);
    const NSRect from = rectOf(o);
    const uint32_t operation = o.args.u32();
    [(NSImage *)o.receiver drawAtPoint:to fromRect:from operation:overWindow(operation) fraction:o.args.f32()];
}
B32_THUNK(_NSRectFillUsingOperation) {
    NSRect r = rectArg(c);
    const auto operation = overWindow(c.args.u32());
    NSRectFillUsingOperation(r, operation);
    if (operation == NSCompositingOperationClear || (operation == NSCompositingOperationCopy && fillIsClear())) b32::appkit::clearedInView(r);
}
B32_THUNK(_NSFrameRect) { NSFrameRect(rectArg(c)); }
// void NSDrawLightBezel(NSRect, NSRect clipRect): two rects of four floats (Ballerburg's castle pictures).
B32_THUNK(_NSDrawLightBezel) {
    NSRect r = rectArg(c);
    NSDrawLightBezel(r, rectArg(c));
}
// void NSRectFillList(const NSRect *, NSInteger count): the guest's rects are four floats each.
B32_THUNK(_NSRectFillList) {
    GuestAddr rects = c.args.ptr();
    int32_t count = c.args.i32();
    std::vector<NSRect> list;
    for (int32_t i = 0; i < count; i++) {
        GuestAddr r = rects + uint32_t(i) * 16;
        list.push_back(NSMakeRect(c.mem.read<float>(r), c.mem.read<float>(r + 4), c.mem.read<float>(r + 8), c.mem.read<float>(r + 12)));
    }
    if (!list.empty()) NSRectFillList(list.data(), NSInteger(list.size()));
}
B32_THUNK(_NSDrawWindowBackground) { NSDrawWindowBackground(rectArg(c)); }
// void NSDrawBitmap(NSRect, NSInteger width, height, bitsPerSample, samplesPerPixel, bitsPerPixel, bytesPerRow, BOOL isPlanar,
// BOOL hasAlpha, NSString *colorSpaceName, const unsigned char *const data[5]): a bitmap in the program's memory, drawn
// during the call (Chicken's remote screen).
B32_THUNK(_NSDrawBitmap) {
    const NSRect r = rectArg(c);
    int32_t n[6];
    for (int32_t &v : n) v = c.args.i32();
    const bool planar = c.args.u32() & 0xff, alpha = c.args.u32() & 0xff;
    NSString *space = c.rt.bridge().toHost(c.args.ptr());
    GuestAddr planes = c.args.ptr();
    if (!planes || !space || n[0] <= 0 || n[1] <= 0) return;
    const unsigned char *data[5] = {};
    for (uint32_t i = 0; i < 5; i++) {
        if (i && (!planar || int32_t(i) >= n[3])) break;
        if (GuestAddr plane = c.mem.read<uint32_t>(planes + i * 4)) data[i] = c.mem.ptr<unsigned char>(plane);
    }
    if (data[0]) NSDrawBitmap(r, n[0], n[1], n[2], n[3], n[4], n[5], planar, alpha, space, data);
}
B32_THUNK(_NSFrameRectWithWidth) {
    NSRect r = rectArg(c);
    NSFrameRectWithWidth(r, c.args.f32());
}
B32_THUNK(_NSFrameRectWithWidthUsingOperation) {
    NSRect r = rectArg(c);
    CGFloat width = c.args.f32();
    NSFrameRectWithWidthUsingOperation(r, width, NSCompositingOperation(c.args.u32()));
}
// The other bezels and the groove: a rect and a clip rect, as NSDrawLightBezel.
#define B32_BEZEL_THUNK(name)            \
    B32_THUNK(_##name) {                 \
        NSRect r = rectArg(c);           \
        name(r, rectArg(c));             \
    }
B32_BEZEL_THUNK(NSDrawGrayBezel)
B32_BEZEL_THUNK(NSDrawWhiteBezel)
B32_BEZEL_THUNK(NSDrawDarkBezel)
B32_BEZEL_THUNK(NSDrawGroove)
#undef B32_BEZEL_THUNK
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
B32_THUNK(_NSHighlightRect) { NSHighlightRect(rectArg(c)); }
// NSInterfaceStyle NSInterfaceStyleForKey(NSString *, NSResponder *): NSMacintoshInterfaceStyle (3), the only one a Mac
// has. TextEdit of 10.1 calls it as a nib loads for its first document, and stopped there.
B32_THUNK(_NSInterfaceStyleForKey) { c.ret(3u); }
#pragma clang diagnostic pop
B32_THUNK(_NSEraseRect) { NSEraseRect(rectArg(c)); }
B32_THUNK(_NSRectClip) { NSRectClip(rectArg(c)); }

// --- geometry -------------------------------------------------------------------------------

B32_THUNK(_NSInsetRect) {
    StructResult out(c, 16);
    NSRect r = rectArg(c);
    float dx = c.args.f32();
    writeRect(c, out, NSInsetRect(r, dx, c.args.f32()));
}
B32_THUNK(_NSOffsetRect) {
    StructResult out(c, 16);
    NSRect r = rectArg(c);
    float dx = c.args.f32();
    writeRect(c, out, NSOffsetRect(r, dx, c.args.f32()));
}
B32_THUNK(_NSIntegralRect) {
    StructResult out(c, 16);
    writeRect(c, out, NSIntegralRect(rectArg(c)));
}
B32_THUNK(_NSUnionRect) {
    StructResult out(c, 16);
    NSRect a = rectArg(c);
    writeRect(c, out, NSUnionRect(a, rectArg(c)));
}
B32_THUNK(_NSIntersectionRect) {
    StructResult out(c, 16);
    NSRect a = rectArg(c);
    writeRect(c, out, NSIntersectionRect(a, rectArg(c)));
}
// void NSDivideRect(NSRect, NSRect *slice, NSRect *rem, CGFloat amount, NSRectEdge edge)
B32_THUNK(_NSDivideRect) {
    NSRect r = rectArg(c);
    GuestAddr slice = c.args.ptr(), remainder = c.args.ptr();
    float amount = c.args.f32();
    NSRect s, rem;
    NSDivideRect(r, &s, &rem, amount, NSRectEdge(c.args.u32()));
    writeRect(c, slice, s);
    writeRect(c, remainder, rem);
}
B32_THUNK(_NSPointInRect) {
    NSPoint p = pointArg(c);
    c.ret(NSPointInRect(p, rectArg(c)));
}
B32_THUNK(_NSMouseInRect) {
    NSPoint p = pointArg(c);
    NSRect r = rectArg(c);
    c.ret(NSMouseInRect(p, r, c.args.u32() & 0xff));
}
B32_THUNK(_NSContainsRect) {
    NSRect a = rectArg(c);
    c.ret(NSContainsRect(a, rectArg(c)));
}
B32_THUNK(_NSIntersectsRect) {
    NSRect a = rectArg(c);
    c.ret(NSIntersectsRect(a, rectArg(c)));
}
B32_THUNK(_NSEqualRects) {
    NSRect a = rectArg(c);
    c.ret(NSEqualRects(a, rectArg(c)));
}
B32_THUNK(_NSEqualPoints) {
    NSPoint a = pointArg(c);
    c.ret(NSEqualPoints(a, pointArg(c)));
}
B32_THUNK(_NSEqualSizes) {
    NSSize a = sizeArg(c);
    c.ret(NSEqualSizes(a, sizeArg(c)));
}
B32_THUNK(_NSIsEmptyRect) { c.ret(NSIsEmptyRect(rectArg(c))); }

B32_THUNK(_NSStringFromRect) { c.ret(bridge(c).toGuest(NSStringFromRect(rectArg(c)))); }
B32_THUNK(_NSStringFromPoint) { c.ret(bridge(c).toGuest(NSStringFromPoint(pointArg(c)))); }
B32_THUNK(_NSStringFromSize) { c.ret(bridge(c).toGuest(NSStringFromSize(sizeArg(c)))); }
B32_THUNK(_NSRectFromString) {
    StructResult out(c, 16);
    writeRect(c, out, NSRectFromString(bridge(c).toHost(c.args.ptr())));
}
B32_THUNK(_NSPointFromString) {
    StructResult out(c, 8);
    writePoint(c, out, NSPointFromString(bridge(c).toHost(c.args.ptr())));
}
B32_THUNK(_NSSizeFromString) {
    StructResult out(c, 8);
    NSSize s = NSSizeFromString(bridge(c).toHost(c.args.ptr()));
    writePoint(c, out, NSMakePoint(s.width, s.height));
}

// --- alert panels: the message is a format with its arguments after the buttons -------------

namespace {
NSString *formatted(Call &c, GuestAddr format) {
    if (!format) return nil;
    NSString *host = bridge(c).toHost(format);
    std::string text = formatGuest(c, host.UTF8String, c.args, describeObject);
    return [NSString stringWithUTF8String:b32::asText(text).c_str()];
}

// title, message format, default button, alternate button, other button, arguments...
struct AlertText {
    NSString *title, *message, *defaultButton, *alternate, *other;
};
AlertText alertText(Call &c) {
    AlertText t;
    t.title = bridge(c).toHost(c.args.ptr());
    GuestAddr format = c.args.ptr();
    t.defaultButton = bridge(c).toHost(c.args.ptr());
    t.alternate = bridge(c).toHost(c.args.ptr());
    t.other = bridge(c).toHost(c.args.ptr());
    t.message = formatted(c, format);
    return t;
}
// B32_AUTO_OK=1: the panel is logged and answered with its default button without being shown, as -[NSAlert
// runModal] is (Sparkle's "Check for updates on startup?" in Otis held every scripted click).
bool autoAnswered(const AlertText &t) {
    static const bool autoOk = getenv("B32_AUTO_OK") != nullptr;
    if (autoOk) b32::log("B32_AUTO_OK: answering the panel \"%s\" (%s) with \"%s\"", t.title.UTF8String, t.message.UTF8String,
                         t.defaultButton.UTF8String ?: "OK");
    return autoOk;
}
}  // namespace

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
// On the main thread, where AppKit runs a modal panel: Allegro's allegro_message comes from its game thread.
B32_THUNK(_NSRunAlertPanel) {
    AlertText t = alertText(c);
    if (autoAnswered(t)) return c.ret(uint32_t(NSAlertDefaultReturn));
    __block NSInteger answer = 0;
    b32::appkit::onMainThread(^{ answer = NSRunAlertPanel(t.title, @"%@", t.defaultButton, t.alternate, t.other, t.message); });
    c.ret(uint32_t(answer));
}
B32_THUNK(_NSRunCriticalAlertPanel) {
    AlertText t = alertText(c);
    if (autoAnswered(t)) return c.ret(uint32_t(NSAlertDefaultReturn));
    __block NSInteger answer = 0;
    b32::appkit::onMainThread(^{ answer = NSRunCriticalAlertPanel(t.title, @"%@", t.defaultButton, t.alternate, t.other, t.message); });
    c.ret(uint32_t(answer));
}
B32_THUNK(_NSRunInformationalAlertPanel) {
    AlertText t = alertText(c);
    if (autoAnswered(t)) return c.ret(uint32_t(NSAlertDefaultReturn));
    __block NSInteger answer = 0;
    b32::appkit::onMainThread(^{ answer = NSRunInformationalAlertPanel(t.title, @"%@", t.defaultButton, t.alternate, t.other, t.message); });
    c.ret(uint32_t(answer));
}
B32_THUNK(_NSGetAlertPanel) {
    AlertText t = alertText(c);
    c.ret(bridge(c).toGuest(NSGetAlertPanel(t.title, @"%@", t.defaultButton, t.alternate, t.other, t.message)));
}
B32_THUNK(_NSReleaseAlertPanel) { NSReleaseAlertPanel(bridge(c).toHost(c.args.ptr())); }
// title, default, alternate, other, window, delegate, didEnd:, didDismiss:, contextInfo, message format,
// arguments... The delegate is the guest's, so the selectors reach its methods; contextInfo goes over as
// a pointer into guest memory, which the bridge turns back into the guest's address.
// NSColor *NSReadPixel(NSPoint): the host's, from the view that has the focus (an i386 NSPoint is two floats).
B32_THUNK(_NSReadPixel) {
    float x = c.args.f32(), y = c.args.f32();
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSColor *color = NSReadPixel(NSMakePoint(x, y));
#pragma clang diagnostic pop
    c.ret(c.rt.bridge().toGuest(color));
}

// The private window-server transitions (CGSNewTransition, CGSInvokeTransition, CGSReleaseTransition, on the
// connection from _CGSDefaultConnection): a fade, cube or flip over a window while its contents change (Otis
// between its screens). Each succeeds and draws nothing, so the window changes at once, without the effect.
B32_THUNK(__CGSDefaultConnection) { c.ret(1); }
B32_THUNK(_CGSNewTransition) {
    c.args.u32(); c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 1);
    c.ret(0);
}
B32_THUNK(_CGSInvokeTransition) { c.ret(0); }
B32_THUNK(_CGSReleaseTransition) { c.ret(0); }

// NSString *NSFileTypeForHFSTypeCode(OSType), OSType NSHFSTypeCodeFromFileType(NSString *): the host's (a type code
// as a quoted string, "'TEXT'").
B32_THUNK(_NSFileTypeForHFSTypeCode) {
    OSType type = c.args.u32();
    c.ret(c.rt.bridge().toGuest(NSFileTypeForHFSTypeCode(type)));
}
// NSString *NSHFSTypeOfFile(NSString *path): the file's type in the same form.
B32_THUNK(_NSHFSTypeOfFile) {
    NSString *path = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    c.ret(c.rt.bridge().toGuest(path ? NSHFSTypeOfFile(path) : nil));
}
B32_THUNK(_NSHFSTypeCodeFromFileType) {
    NSString *s = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    c.ret(uint32_t(s ? NSHFSTypeCodeFromFileType(s) : 0));
}

// NSBeginAlertSheet and its critical and informational forms (Ballerburg's) take the same arguments.
namespace {
using AlertSheetFunction = void (*)(NSString *, NSString *, NSString *, NSString *, NSWindow *, id, SEL, SEL, void *,
                                    NSString *, ...);
void beginAlertSheet(Call &c, AlertSheetFunction begin) {
    Bridge &b = bridge(c);
    NSString *title = b.toHost(c.args.ptr());
    NSString *defaultButton = b.toHost(c.args.ptr());
    NSString *alternate = b.toHost(c.args.ptr());
    NSString *other = b.toHost(c.args.ptr());
    NSWindow *window = b.toHost(c.args.ptr());
    id delegate = b.toHost(c.args.ptr());
    GuestAddr didEnd = c.args.ptr(), didDismiss = c.args.ptr(), context = c.args.ptr();
    NSString *message = formatted(c, c.args.ptr());
    begin(title, defaultButton, alternate, other, window, delegate, didEnd ? b.hostSel(didEnd) : nullptr,
          didDismiss ? b.hostSel(didDismiss) : nullptr, context ? c.mem.ptr<void>(context) : nullptr, @"%@", message);
}
}  // namespace
B32_THUNK(_NSBeginAlertSheet) { beginAlertSheet(c, NSBeginAlertSheet); }
B32_THUNK(_NSBeginCriticalAlertSheet) { beginAlertSheet(c, NSBeginCriticalAlertSheet); }
B32_THUNK(_NSBeginInformationalAlertSheet) { beginAlertSheet(c, NSBeginInformationalAlertSheet); }
#pragma clang diagnostic pop

// WebKit's local storage is set up as soon as WebKit is loaded, from the main run loop. A guest's page that reads
// localStorage from script makes the main thread wait for WebKit's LocalStorage thread to open its database, and that
// thread first sets up SQLite through the main thread (WebCore's initializeSQLiteIfNecessary,
// callOnMainThreadAndWait): if that set-up hasn't happened yet, the two wait on each other for good (G5's promo page in
// Red Crow Mysteries: Legion, 9 Dec 2026). Asking for the storage manager early starts the set-up while the main
// thread is free to answer it. Turning local storage off instead left the page's script without it, and the page
// empty.
namespace {
void startWebStorage() {
    // That starts the storage thread's import of the origins, whose SQLite set-up the main run loop then answers.
    // WebKit's own main-thread set-up (WTF's main RunLoop) is done in +[WebView initialize]: without it, the storage
    // thread's call to the main thread crashes in WTF::RunLoop::dispatch (Mousie, which links WebKit and makes no web
    // view before this). Any message runs +initialize.
    if (Class webView = objc_getClass("WebView")) ((Class (*)(id, SEL))objc_msgSend)(webView, sel_registerName("class"));
    Class storage = objc_getClass("WebStorageManager");
    ((id (*)(id, SEL))objc_msgSend)(storage, sel_registerName("sharedWebStorageManager"));
    // That only marks the tracker to be set up; the import (and the SQLite set-up in it) starts when the tracker is
    // first asked for, usually by the first web view, which can come while the main thread is busy in the game (Where
    // Angels Cry, 9 Dec 2026). Setting the idle interval asks for the tracker and only stores a value, so the import
    // starts now, and nothing here waits on it. (A background -origins, tried for the same thing, crashed WebKit's
    // start-up in other programs; -syncFileSystemAndTrackerDatabase here could wait on the import.)
    SEL idle = sel_registerName("setStorageDatabaseIdleInterval:");
    if ([storage respondsToSelector:idle]) ((void (*)(id, SEL, double))objc_msgSend)(storage, idle, 300.0);
    // The game's own start-up can keep the main thread from its run loop until a page script reads localStorage
    // (Legion's), so the loop is turned here, briefly, for the storage thread's request to be answered now.
    CFAbsoluteTime until = CFAbsoluteTimeGetCurrent() + 0.5;
    while (CFAbsoluteTimeGetCurrent() < until) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
    log("WebKit loaded: its local storage set up");
}
std::atomic<bool> webStorageStarted{false};
void startWebStorageOnce() {
    if (!webStorageStarted.exchange(true)) startWebStorage();
}
}  // namespace

// Runtime calls this after loading a host framework a guest image links, once dlopen has returned and the framework's
// initializers have run. For WebKit the storage set-up starts at once, on the main thread, before the program's own
// code can keep the main thread from its run loop (Legion's start-up).
// Only then: AppKit itself loads WebKit inside -[NSApplication finishLaunching] (soft-linking the menu bar agent's
// library, which links it), and a start for that load, from dyld's add-image callback or queued from it, crashed
// WebKit's storage thread on a main RunLoop that wasn't made (Solar 2, a Mono game that makes no web view, 9 Dec
// 2026). Legion links WebKit through its own fb_wrapper and xpromo_wrapper frameworks.
extern "C" void (*b32HostLibraryLoaded)(const char *path);
namespace {
void webKitLoaded(const char *path) {
    if (!std::strstr(path, "/WebKit.framework/") || !objc_getClass("WebStorageManager")) return;
    if (pthread_main_np()) startWebStorageOnce();
    else dispatch_async(dispatch_get_main_queue(), ^{ startWebStorageOnce(); });
}
__attribute__((constructor)) void watchForWebKit() { b32HostLibraryLoaded = webKitLoaded; }
}  // namespace

// In-app purchases never reach the host's StoreKit: a guest's payment would be made with the Apple Account of whoever
// runs Bridge32 (Mahjong World Contest asked for a sign-in to buy stars, 9 Dec 2026). A payment, a restore and a
// receipt refresh are dropped with a log line, so the guest's observer hears nothing back; product requests, which
// only read prices, still go through.
namespace {
bool isKindOfNamed(id receiver, const char *name) {
    Class cls = objc_getClass(name);
    return cls && !object_isClass(receiver) && [receiver isKindOfClass:cls];
}
bool isPaymentQueue(id receiver) { return isKindOfNamed(receiver, "SKPaymentQueue"); }
bool isReceiptRefresh(id receiver) { return isKindOfNamed(receiver, "SKReceiptRefreshRequest"); }
}  // namespace
B32_OVERRIDE_WHEN(isPaymentQueue, "addPayment:", "restoreCompletedTransactions",
                  "restoreCompletedTransactionsWithApplicationUsername:") {
    log("in-app purchase refused: -[SKPaymentQueue %s] (Bridge32 never buys or restores purchases)", o.name);
}
B32_OVERRIDE_WHEN(isReceiptRefresh, "start") {
    log("in-app purchase refused: -[SKReceiptRefreshRequest start] (Bridge32 never signs in to the App Store)");
}

// A window the guest releases while it is visible, faded to nothing or just taken off its parent window, is ordered
// out first. On the 10.4-10.8 AppKit such a release was the last and took the window off the screen; today's AppKit
// keeps a visible window alive (and Bridge32 holds references of its own), so it stayed in front, taking the clicks.
// G5's april engine fades its loading overlay and ends with [[overlay parentWindow] removeChildWindow:overlay] and
// [overlay release], with no -orderOut: (Red Crow Mysteries: Legion, Where Angels Cry: their promo pages' Play Now,
// 9 Dec 2026). Its movie player does the same with its windows unfaded: the black window behind each intro movie of
// The Island: Castaway 2 stayed over the main menu, which played on unseen (10 Dec 2026). Only a child window taken
// off counts unfaded, so a window a program still shows while it holds another reference stays.
namespace {
char removedChildKey;
}  // namespace
B32_OVERRIDE_WHEN(isWindowInstance, "removeChildWindow:") {
    NSWindow *child = o.bridge.toHost(o.args.ptr());
    [(NSWindow *)o.receiver removeChildWindow:child];
    if (child) objc_setAssociatedObject(child, &removedChildKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
// +[NSImage imageNamed:]: one reference more is kept on the image for each time it is found. An image released once too often while it had
// a name left the name table quietly on the systems of the time, and today's AppKit throws "Over-release of NSImage"
// (Incremental, which autoreleases its pictures each time it finds them).
namespace {
bool isImageClass(id receiver) { return object_isClass(receiver) && [(Class)receiver isSubclassOfClass:[NSImage class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isImageClass, "imageNamed:") {
    NSString *name = o.bridge.toHost(o.args.ptr());
    NSImage *image = name ? [(Class)o.receiver imageNamed:name] : nil;
    [image retain];
    o.c.ret(o.bridge.toGuest(image));
}
// +[NSSound soundNamed:]: a sound found by name stays, as the name table of the systems of the time held one, once for each sound. Hot Spot X
// stores its sounds in globals and never retains them, and the sound was freed by the time a tile was placed.
namespace {
bool isSoundClass(id receiver) { return object_isClass(receiver) && [(Class)receiver isSubclassOfClass:[NSSound class]]; }
char namedSoundKey;
}  // namespace
B32_OVERRIDE_WHEN(isSoundClass, "soundNamed:") {
    NSString *name = o.bridge.toHost(o.args.ptr());
    NSSound *sound = name ? [(Class)o.receiver soundNamed:name] : nil;
    if (sound && !objc_getAssociatedObject(sound, &namedSoundKey)) {
        objc_setAssociatedObject(sound, &namedSoundKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sound retain];
    }
    o.c.ret(o.bridge.toGuest(sound));
}
// -[CATextLayer setFont:] and -font: a CFTypeRef, declared const void *, which the general path would pass as an address in guest
// memory. A CTFont, CGFont, NSFont or the font's name (Soundboard).
namespace {
bool isTextLayer(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[CATextLayer class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isTextLayer, "setFont:") {
    id font = o.bridge.toHost(o.args.ptr());
    ((CATextLayer *)o.receiver).font = (CFTypeRef)font;
}
B32_OVERRIDE_WHEN(isTextLayer, "font") { o.c.ret(o.bridge.toGuest((id)((CATextLayer *)o.receiver).font)); }
namespace {
bool isFadedVisibleWindow(id receiver) {
    if (object_isClass(receiver) || ![receiver isKindOfClass:[NSWindow class]]) return false;
    NSWindow *w = (NSWindow *)receiver;
    if (!w.isVisible) return false;
    return w.alphaValue < 0.05 || (!w.parentWindow && objc_getAssociatedObject(w, &removedChildKey));
}
}  // namespace
B32_OVERRIDE_WHEN(isFadedVisibleWindow, "release") {
    NSWindow *w = (NSWindow *)o.receiver;
    if (getenv("B32_TRACE_WINDOWS"))
        log("a window released while visible ('%s' %s, alpha %.2f): ordered out", w.title.UTF8String, object_getClassName(w), w.alphaValue);
    [w orderOut:nil];
    [w release];
}

// Security-scoped bookmarks, with which a sandboxed program returns to a folder the user chose. macOS makes them only for a
// program with the entitlement, and Bridge32 is not in the App Sandbox: the bookmark is a plain one, and a resource's access
// is granted from the start (Easy CHM to PDF Converter's output folder).
static bool isURL(id receiver) { return [receiver isKindOfClass:NSURL.class]; }
static bool isURLClass(id receiver) { return object_isClass(receiver) && [(Class)receiver isSubclassOfClass:NSURL.class]; }
constexpr NSUInteger kScopedCreation = NSURLBookmarkCreationWithSecurityScope | NSURLBookmarkCreationSecurityScopeAllowOnlyReadAccess;

B32_OVERRIDE_WHEN(isURL, "bookmarkDataWithOptions:includingResourceValuesForKeys:relativeToURL:error:") {
    const NSUInteger options = o.args.u32();
    NSArray *keys = o.bridge.toHost(o.args.ptr());
    NSURL *relative = o.bridge.toHost(o.args.ptr());
    const b32::GuestAddr errorOut = o.args.ptr();
    // A scoped bookmark's relative URL is the document it is for, and a plain one's is a folder above the file.
    if (options & kScopedCreation) relative = nil;
    NSError *error = nil;
    NSData *data = [(NSURL *)o.receiver bookmarkDataWithOptions:options & ~kScopedCreation includingResourceValuesForKeys:keys relativeToURL:relative error:&error];
    if (!data && errorOut) o.c.mem.write<uint32_t>(errorOut, o.bridge.toGuest(error));
    o.c.ret(o.bridge.toGuest(data));
}
static NSURL *resolveBookmark(b32::objc::OverrideCall &o) {
    NSData *data = o.bridge.toHost(o.args.ptr());
    const NSUInteger options = o.args.u32();
    NSURL *relative = o.bridge.toHost(o.args.ptr());
    const b32::GuestAddr staleOut = o.args.ptr(), errorOut = o.args.ptr();
    if (options & NSURLBookmarkResolutionWithSecurityScope) relative = nil;
    BOOL stale = NO;
    NSError *error = nil;
    NSURL *url = data ? [NSURL URLByResolvingBookmarkData:data options:options & ~NSUInteger(NSURLBookmarkResolutionWithSecurityScope)
                                            relativeToURL:relative bookmarkDataIsStale:&stale error:&error] : nil;
    if (staleOut) o.c.mem.write<uint8_t>(staleOut, stale ? 1 : 0);
    if (!url && errorOut) o.c.mem.write<uint32_t>(errorOut, o.bridge.toGuest(error));
    return url;
}
B32_OVERRIDE_WHEN(isURLClass, "URLByResolvingBookmarkData:options:relativeToURL:bookmarkDataIsStale:error:") {
    o.c.ret(o.bridge.toGuest(resolveBookmark(o)));
}
B32_OVERRIDE_WHEN(isURL, "initByResolvingBookmarkData:options:relativeToURL:bookmarkDataIsStale:error:") {
    o.c.ret(o.bridge.toGuest([resolveBookmark(o) retain]));
}
B32_OVERRIDE_WHEN(isURL, "startAccessingSecurityScopedResource") {
    [(NSURL *)o.receiver startAccessingSecurityScopedResource];
    o.c.ret(1);
}

// +[NSBundle allFrameworks]: macOS's, which are the host's, and the ones loaded with the program. OmniDazzle's plug-ins need its
// OmniDazzle framework to be in the list.
B32_OVERRIDE_WHEN(isBundleClass, "allFrameworks") {
    NSMutableArray<NSBundle *> *all = [NSMutableArray array];
    b32::Runtime &rt = o.bridge.runtime();
    for (size_t i = 1; i < rt.imageCount(); i++) {
        NSString *path = @(rt.imageAt(i).path.c_str()).stringByStandardizingPath;
        const NSRange end = [path rangeOfString:@".framework/" options:NSBackwardsSearch];
        NSBundle *bundle = end.length ? [NSBundle bundleWithPath:[path substringToIndex:NSMaxRange(end) - 1]] : nil;
        if (bundle && ![all containsObject:bundle]) [all addObject:bundle];
    }
    for (NSBundle *bundle in NSBundle.allFrameworks)
        if (![all containsObject:bundle]) [all addObject:bundle];
    o.c.ret(o.bridge.toGuest(all));
}

// -[NSControl setCell:]: a control that makes its cell in an override of -cell, and stores it from there, was asked for it again inside
// -setCell:, without end (quadrium2's expander buttons).
static bool isControl(id receiver) { return [receiver isKindOfClass:NSControl.class]; }
B32_OVERRIDE_WHEN_SUPER(isControl, "setCell:") {
    NSCell *cell = o.bridge.toHost(o.args.ptr());
    id before = b32::objc::controlBeingSetUp;
    b32::objc::controlBeingSetUp = o.receiver;
    SEL sel = @selector(setCell:);
    Class from = o.superClass ?: NSControl.class;
    if (o.superClass) reinterpret_cast<void (*)(id, SEL, id)>(class_getMethodImplementation(from, sel))(o.receiver, sel, cell);
    else [(NSControl *)o.receiver setCell:cell];
    b32::objc::controlBeingSetUp = before;
}

// A view marked for display from a -drawRect:, as programs do that draw without end, was drawn again in the pass after. Today's AppKit
// draws it again in the same pass, until it throws "more Display Window passes than there are views in the window" and ends the program
// (Metadata Hootenanny, Tuna Pitch). The mark waits for the pass to end.
static bool isMarkedWhileDrawing(id receiver) {
    return b32::objc::guestDrawDepth > 0 && pthread_main_np() && [receiver isKindOfClass:NSView.class];
}
static void afterThisPass(dispatch_block_t block) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, block);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
B32_OVERRIDE_WHEN(isMarkedWhileDrawing, "setNeedsDisplay:") {
    const bool needs = o.args.u32() & 0xff;
    NSView *view = o.receiver;
    if (needs) afterThisPass(^{ view.needsDisplay = YES; });
    else view.needsDisplay = NO;
}
B32_OVERRIDE_WHEN(isMarkedWhileDrawing, "setNeedsDisplayInRect:") {
    const float x = o.args.structFloat(), y = o.args.structFloat(), w = o.args.structFloat(), h = o.args.structFloat();
    NSView *view = o.receiver;
    afterThisPass(^{ [view setNeedsDisplayInRect:NSMakeRect(x, y, w, h)]; });
}

// A window of the textured style with a slider in its toolbar never comes to rest in today's AppKit: to size the texture's strips it measures the
// opaque views, a slider brings its parts up to date as it is measured, and that marks it for display again, until AppKit throws (Tuna
// Pitch). What is marked while the strips are measured is left unmarked.
static thread_local int measuringTexture = 0;
[[maybe_unused]] static const bool textureMeasured = [] {
    Class frame = objc_getClass("NSThemeFrame");
    SEL measure = sel_registerName("_texturedComputeHeightOfTop:bottom:"), mark = @selector(setNeedsDisplayInRect:);
    Method m = frame ? class_getInstanceMethod(frame, measure) : nullptr, n = class_getInstanceMethod(NSView.class, mark);
    if (!m || !n || std::strcmp(method_getTypeEncoding(m), "v24@0:8B16B20") != 0) return false;
    static IMP measureHost = method_getImplementation(m), markHost = method_getImplementation(n);
    method_setImplementation(m, imp_implementationWithBlock(^(id self, bool top, bool bottom) {
        measuringTexture++;
        reinterpret_cast<void (*)(id, SEL, bool, bool)>(measureHost)(self, measure, top, bottom);
        measuringTexture--;
    }));
    method_setImplementation(n, imp_implementationWithBlock(^(NSView *self, NSRect rect) {
        if (!measuringTexture) reinterpret_cast<void (*)(id, SEL, NSRect)>(markHost)(self, mark, rect);
    }));
    return true;
}();

bool b32::appkit::isViewContext(CGContextRef context) {
    return context && NSView.focusView && NSGraphicsContext.currentContext.CGContext == context;
}
