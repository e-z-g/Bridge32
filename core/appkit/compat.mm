// AppKit classes the 64-bit frameworks dropped, which 32-bit apps used. They
// exist here under their own names, since a nib looks its classes up by name
// on the host, and stand in as views and objects that show nothing.

#include "core/Log.h"

#import <objc/objc-exception.h>
#import <AppKit/AppKit.h>
#include <objc/runtime.h>
#import <AVFoundation/AVFoundation.h>

// "A new flipped, non-opaque view" (AppKit's release notes for Mac OS X 10.1, in reference/apple-docs): SDL 1.2.11
// turns the pointer into its own top-down coordinates with -convertPoint:fromView: on one, and with an unflipped
// view Pingus 0.7.2's clicks landed upside down (10 December 2026).
@interface NSQuickDrawView : NSView
@end
@implementation NSQuickDrawView
- (BOOL)isFlipped {
    return YES;
}
- (BOOL)isOpaque {
    return NO;
}
@end

@interface NSMovieView : NSView {
    id movie_;
    float rate_, volume_;
    BOOL muted_, controller_, editable_;
}
@end
@implementation NSMovieView
- (void)dealloc {
    [movie_ release];
    [super dealloc];
}
// A movie is held and not shown. MPEG Streamclip's own drawing goes through QuickTime.
- (void)setMovie:(id)movie {
    [movie retain];
    [movie_ release];
    movie_ = movie;
}
- (id)movie { return movie_; }
- (void *)movieController { return nullptr; }
- (NSRect)movieRect { return self.bounds; }
- (void)start:(id)sender {}
- (void)stop:(id)sender {}
- (BOOL)isPlaying { return NO; }
- (void)gotoPosterFrame:(id)sender {}
- (void)gotoBeginning:(id)sender {}
- (void)gotoEnd:(id)sender {}
- (void)stepForward:(id)sender {}
- (void)stepBack:(id)sender {}
- (void)setRate:(float)rate { rate_ = rate; }
- (float)rate { return rate_; }
- (void)setVolume:(float)volume { volume_ = volume; }
- (float)volume { return volume_; }
- (void)setMuted:(BOOL)muted { muted_ = muted; }
- (BOOL)isMuted { return muted_; }
- (void)setLoopMode:(NSInteger)mode {}
- (NSInteger)loopMode { return 0; }
- (void)setPlaysSelectionOnly:(BOOL)flag {}
- (BOOL)playsSelectionOnly { return NO; }
- (void)setPlaysEveryFrame:(BOOL)flag {}
- (BOOL)playsEveryFrame { return NO; }
- (void)showController:(BOOL)show adjustingSize:(BOOL)adjust { controller_ = show; }
- (BOOL)isControllerVisible { return controller_; }
- (void)resizeWithMagnification:(float)magnification {}
- (NSSize)sizeForMagnification:(float)magnification { return self.bounds.size; }
- (void)setEditable:(BOOL)editable { editable_ = editable; }
- (BOOL)isEditable { return editable_; }
@end

// AppKit's private controller of the application menu in Mac OS X 10.0-10.2, which early SDLMain.m makes and hands
// the menu to (Eternal Lands): today the menu is the application's main menu's first item, so nothing is done here.
@interface NSAppleMenuController : NSObject
- (void)controlMenu:(NSMenu *)menu;
@end
@implementation NSAppleMenuController
- (void)controlMenu:(NSMenu *)menu {
}
@end

// QTKit is gone altogether. QTMovieView shows a movie with a picture that the guest's QTMovie (B32Compat_QTMovie,
// core/appkit/movies.mm) plays on an AVPlayer, in an AVPlayerLayer filling the view; a nib can hold one. No
// controller bar is drawn. The QTMovie class below is the one the host's own code would see, which plays nothing.
@interface QTMovieView : NSView {
    id movie_;
    AVPlayerLayer *playerLayer_;
    BOOL preservesAspectRatio_;
    id delegate_;
    NSColor *fillColor_;
    BOOL controllerHidden_;  // the program asked for no controller, and the keys do nothing then
}
@end
@implementation QTMovieView
// What a nib stores of the view (its keys as Interface Builder 3 wrote them, in QTAmateur's MyDocument.nib).
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder]) && coder.allowsKeyedCoding) {
        // Number objects, not plain booleans.
        id visible = [coder decodeObjectForKey:@"kCoderControllerVisible"], preserves = [coder decodeObjectForKey:@"kCoderPreservesAspectRatio"];
        if ([visible respondsToSelector:@selector(boolValue)]) controllerHidden_ = ![visible boolValue];
        if ([preserves respondsToSelector:@selector(boolValue)]) preservesAspectRatio_ = [preserves boolValue];
    }
    return self;
}
// The controller's keys, which work with no bar shown (QuickTime's documentation of media skins: "The space bar starts and stops a linear movie"; What's New in QuickTime 5: the left
// and right arrow keys step). QTAmateur has no other way to start a movie here.
- (BOOL)acceptsFirstResponder { return !controllerHidden_ && movie_; }
- (void)keyDown:(NSEvent *)event {
    const unichar key = event.charactersIgnoringModifiers.length ? [event.charactersIgnoringModifiers characterAtIndex:0] : 0;
    if (controllerHidden_ || !movie_) return [super keyDown:event];
    if (key == ' ') {
        if ([[movie_ valueForKey:@"rate"] floatValue] != 0) [self pause:self];
        else [self play:self];
    } else if (key == NSRightArrowFunctionKey && [movie_ respondsToSelector:NSSelectorFromString(@"stepForward")]) {
        [self stepForward:self];
    } else if (key == NSLeftArrowFunctionKey && [movie_ respondsToSelector:NSSelectorFromString(@"stepBackward")]) {
        [self stepBackward:self];
    } else {
        [super keyDown:event];
    }
}
- (void)dealloc {
    [playerLayer_ removeFromSuperlayer];
    [playerLayer_ release];
    [movie_ release];
    [fillColor_ release];
    [super dealloc];
}
- (id)movie { return movie_; }
- (void)setMovie:(id)movie {
    if (movie == movie_) return;
    [movie retain];
    [movie_ release];
    movie_ = movie;
    [playerLayer_ removeFromSuperlayer];
    [playerLayer_ release];
    playerLayer_ = nil;
    AVPlayer *player = [movie respondsToSelector:@selector(b32VideoPlayer)] ? [movie performSelector:@selector(b32VideoPlayer)] : nil;
    if (!player) return;
    self.wantsLayer = YES;
    playerLayer_ = [[AVPlayerLayer playerLayerWithPlayer:player] retain];
    playerLayer_.frame = self.bounds;
    playerLayer_.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    playerLayer_.videoGravity = preservesAspectRatio_ ? AVLayerVideoGravityResizeAspect : AVLayerVideoGravityResize;
    [self.layer addSublayer:playerLayer_];
}
- (void)play:(id)sender { [movie_ performSelector:@selector(play)]; }
- (void)pause:(id)sender { [movie_ performSelector:@selector(stop)]; }
- (void)gotoBeginning:(id)sender { [movie_ performSelector:@selector(gotoBeginning)]; }
- (void)gotoEnd:(id)sender { if ([movie_ respondsToSelector:@selector(gotoEnd)]) [movie_ performSelector:@selector(gotoEnd)]; }
- (void)stepForward:(id)sender { [movie_ performSelector:NSSelectorFromString(@"stepForward")]; }
- (void)stepBackward:(id)sender { [movie_ performSelector:NSSelectorFromString(@"stepBackward")]; }
- (NSRect)movieBounds { return self.bounds; }
- (NSRect)movieControllerBounds { return NSZeroRect; }
- (float)controllerBarHeight { return 0; }
- (NSColor *)fillColor { return fillColor_ ?: NSColor.blackColor; }
- (BOOL)preservesAspectRatio { return preservesAspectRatio_; }
- (void)setPreservesAspectRatio:(BOOL)preserves {
    preservesAspectRatio_ = preserves;
    playerLayer_.videoGravity = preserves ? AVLayerVideoGravityResizeAspect : AVLayerVideoGravityResize;
}
- (BOOL)isControllerVisible { return NO; }
- (void)setControllerVisible:(BOOL)visible { controllerHidden_ = !visible; }
- (BOOL)isEditable { return NO; }
- (void)setEditable:(BOOL)editable {}
- (void)setFillColor:(NSColor *)color {
    [color retain];
    [fillColor_ release];
    fillColor_ = color;
}
- (void)setShowsResizeIndicator:(BOOL)shows {}
- (id)delegate { return delegate_; }
- (void)setDelegate:(id)delegate { delegate_ = delegate; }
// The movie's selection and its editing, which the movie here does not have. Annotation Transcriber sends -selectNone: to each new one.
- (void)gotoNextSelectionPoint:(id)sender { [self gotoEnd:sender]; }
- (void)gotoPreviousSelectionPoint:(id)sender { [self gotoBeginning:sender]; }
- (void)gotoPosterFrame:(id)sender { [self gotoBeginning:sender]; }
- (void)cut:(id)sender {}
- (void)copy:(id)sender {}
- (void)paste:(id)sender {}
- (void)selectAll:(id)sender {}
- (void)selectNone:(id)sender {}
- (void)delete:(id)sender {}
- (void)add:(id)sender {}
- (void)addScaled:(id)sender {}
- (void)replace:(id)sender {}
- (void)trim:(id)sender {}
// The controller bar's buttons, with no bar here.
- (void)setBackButtonVisible:(BOOL)visible {}
- (void)setCustomButtonVisible:(BOOL)visible {}
- (void)setHotSpotButtonVisible:(BOOL)visible {}
- (void)setStepButtonsVisible:(BOOL)visible {}
- (void)setTranslateButtonVisible:(BOOL)visible {}
- (void)setVolumeButtonVisible:(BOOL)visible {}
- (void)setZoomButtonsVisible:(BOOL)visible {}
- (BOOL)isBackButtonVisible { return NO; }
- (BOOL)isCustomButtonVisible { return NO; }
- (BOOL)isHotSpotButtonVisible { return NO; }
- (BOOL)areStepButtonsVisible { return NO; }
- (BOOL)isTranslateButtonVisible { return NO; }
- (BOOL)isVolumeButtonVisible { return NO; }
- (BOOL)areZoomButtonsVisible { return NO; }
@end

// B32_TRACE_THROWN=1 logs each Objective-C exception as it is raised, those that AppKit catches itself among them (a nib that cannot be read).
namespace {
objc_exception_preprocessor nextPreprocessor = nullptr;
// B32_TRACE_NEEDS=n: the host's stack at each request after the n-th to display a window again, for a window that never comes to rest.
[[maybe_unused]] const bool needsTraced = [] {
    const char *after = getenv("B32_TRACE_NEEDS");
    Method m = after ? class_getInstanceMethod(NSWindow.class, sel_registerName("_postWindowNeedsDisplay")) : nullptr;
    if (!m) return false;
    static const int from = atoi(after);
    static IMP original = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(NSWindow *window) {
        static int count = 0;
        if (++count > from) {
            b32::log("window '%s' needs display, request %d:", window.title.UTF8String, count);
            NSArray<NSString *> *frames = NSThread.callStackSymbols;
            for (NSUInteger i = 1; i < frames.count && i < 20; i++) b32::log("    %s", frames[i].UTF8String);
        }
        reinterpret_cast<void (*)(id, SEL)>(original)(window, sel_registerName("_postWindowNeedsDisplay"));
    }));
    return true;
}();
[[maybe_unused]] const bool exceptionsTraced = [] {
    if (!getenv("B32_TRACE_THROWN")) return false;
    nextPreprocessor = objc_setExceptionPreprocessor([](id exception) -> id {
        if ([exception isKindOfClass:NSException.class])
            b32::log("exception raised: %s: %s", ((NSException *)exception).name.UTF8String, ((NSException *)exception).reason.UTF8String);
        // For "more Display Window passes than there are views": the views still marked, which is where the passes come from.
        if ([[exception description] containsString:@"Display Window pass"])
            for (NSWindow *window in NSApp.windows) {
                NSMutableArray<NSView *> *views = [NSMutableArray array];
                if (NSView *top = window.contentView.superview ?: window.contentView) [views addObject:top];
                for (NSUInteger i = 0; i < views.count; i++) {
                    [views addObjectsFromArray:views[i].subviews];
                    if (views[i].needsDisplay) b32::log("  marked: %s %s in '%s', superview %s", object_getClassName(views[i]),
                                                   NSStringFromRect(views[i].frame).UTF8String, window.title.UTF8String, object_getClassName(views[i].superview));
                }
            }
        return nextPreprocessor ? nextPreprocessor(exception) : exception;
    });
    return true;
}();
}  // namespace

// The views inside a QTMovieView, which a nib of Interface Builder 3 stores with it. They show nothing and leave the mouse to the movie view. Without the classes the nib could
// not be read, and QTAmateur's documents had no window.
@interface B32QTInnerView : NSView
@end
@implementation B32QTInnerView
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) self.hidden = YES;
    return self;
}
- (NSView *)hitTest:(NSPoint)point { return nil; }
@end
@interface QTMovieContentView : B32QTInnerView
@end
@implementation QTMovieContentView
@end
@interface QTMovieControllerView : B32QTInnerView
@end
@implementation QTMovieControllerView
@end

// Today's AppKit follows the application's mainWindow by key-value observing as a document is made. A delegate whose
// -application:delegateHandlesKey: is YES for every key is given that key too, and one with no such property raises
// (Annotation Edit, Annotation Transcriber, zeitAnker Teletext). The application answers for its own windows.
namespace {
id (*hostApplicationValueForKey)(id, SEL, NSString *);
id applicationValueForKey(id self, SEL _cmd, NSString *key) {
    if (([key isEqualToString:@"mainWindow"] || [key isEqualToString:@"keyWindow"]) &&
        ![((NSApplication *)self).delegate respondsToSelector:NSSelectorFromString(key)])
        return [key isEqualToString:@"mainWindow"] ? ((NSApplication *)self).mainWindow : ((NSApplication *)self).keyWindow;
    return hostApplicationValueForKey(self, _cmd, key);
}
[[maybe_unused]] const bool applicationAnswers = [] {
    Method m = class_getInstanceMethod([NSApplication class], @selector(valueForKey:));
    hostApplicationValueForKey = reinterpret_cast<id (*)(id, SEL, NSString *)>(method_getImplementation(m));
    class_replaceMethod([NSApplication class], @selector(valueForKey:), reinterpret_cast<IMP>(applicationValueForKey), "@@:@");
    return true;
}();
}  // namespace

// QTKit's camera view, which a nib can hold (Transcriva). There is no capture here, so it stays empty.
@interface QTCaptureView : NSView {
    id session_, delegate_;
    NSColor *color_;
}
@end
@implementation QTCaptureView
- (void)dealloc {
    [session_ release];
    [color_ release];
    [super dealloc];
}
- (id)captureSession { return session_; }
- (void)setCaptureSession:(id)session {
    [session retain];
    [session_ release];
    session_ = session;
}
- (id)delegate { return delegate_; }
- (void)setDelegate:(id)delegate { delegate_ = delegate; }
- (NSColor *)fillColor { return color_; }
- (void)setFillColor:(NSColor *)color {
    [color retain];
    [color_ release];
    color_ = color;
}
- (BOOL)preservesAspectRatio { return YES; }
- (void)setPreservesAspectRatio:(BOOL)preserves {}
- (NSArray *)availableVideoPreviewConnections { return @[]; }
- (id)videoPreviewConnection { return nil; }
- (void)setVideoPreviewConnection:(id)connection {}
- (NSRect)previewBounds { return self.bounds; }
@end

@interface QTMovie : NSObject
@end
@implementation QTMovie
- (id)initWithFile:(NSString *)path error:(NSError **)error {
    if (error) *error = nil;
    [self release];
    return nil;
}
@end

// A nib from before keyed archives (objects.nib, read by NSUnarchiver) decodes a connector's
// source and destination with plain stores into what are __weak ivars now, so the connector
// reads them back as nil and the nib's outlets and actions never connect. Each is stored again
// as the weak reference it is meant to be.

#include "core/Log.h"

#include <cstring>
#include <initializer_list>

namespace {
id (*hostConnectorInitWithCoder)(id, SEL, NSCoder *);
id connectorInitWithCoder(id self, SEL _cmd, NSCoder *coder) {
    id connector = hostConnectorInitWithCoder(self, _cmd, coder);
    if (!connector || coder.allowsKeyedCoding) return connector;
    Class cls = objc_getClass("NSNibConnector");
    for (const char *name : {"_source", "_destination"}) {
        Ivar ivar = class_getInstanceVariable(cls, name);
        if (!ivar) continue;
        id *slot = reinterpret_cast<id *>(reinterpret_cast<uint8_t *>(connector) + ivar_getOffset(ivar));
        id value = *slot;
        *slot = nil;
        objc_storeWeak(slot, value);
    }
    return connector;
}
[[maybe_unused]] const bool connectorsRepaired = [] {
    if (Method m = class_getInstanceMethod(objc_getClass("NSNibConnector"), @selector(initWithCoder:))) {
        hostConnectorInitWithCoder = reinterpret_cast<id (*)(id, SEL, NSCoder *)>(method_getImplementation(m));
        method_setImplementation(m, reinterpret_cast<IMP>(connectorInitWithCoder));
    }
    return true;
}();
}  // namespace

// Today's controls tell their cell when they move to a window (-_controlViewDidMoveToWindow:), which
// only button and segmented cells answer; a control of the time could hold any cell (Xcode 3 puts a
// table header cell in a button). Other cells take it and do nothing.
namespace {
void cellControlViewDidMoveToWindow(id, SEL, id) {}
[[maybe_unused]] const bool cellsTakeControlViewMoves = [] {
    class_addMethod([NSCell class], sel_registerName("_controlViewDidMoveToWindow:"),
                    reinterpret_cast<IMP>(cellControlViewDidMoveToWindow), "v@:@");
    return true;
}();
}  // namespace

// Interface Builder's text view placeholder of Mac OS X 10.0-10.1 nibs, NSTextTemplate (version 454) < NSViewTemplate
// (46) < NSView (41), which today's AppKit lacks: Chess's and MacJanitor's nibs stopped loading ("class error for
// 'NSTextTemplate': class not loaded"). Its archive, read with tools/mac/typedstream.py from Chess's objects.nib:
// NSView's seven groups, then NSViewTemplate's class name ("NSText") and one more object, then NSTextTemplate's text
// colour, font, alignment (i), background colour, minimum and maximum sizes (ff, ff), one object and eleven one-byte
// flags. The template decodes NSView's part itself, reads the rest in that order, and an NSTextView made with its
// frame, resizing, font and colours takes its place in the archive (replaceObject:withObject:) and in its superview.
namespace {
id textTemplateInitWithCoder(id self, SEL _cmd, NSCoder *coder) {
    static auto viewInit = reinterpret_cast<id (*)(id, SEL, NSCoder *)>(class_getMethodImplementation([NSView class], @selector(initWithCoder:)));
    self = viewInit(self, _cmd, coder);
    if (!self) return nil;
    NSInteger version = [coder versionForClassName:@"NSTextTemplate"];
    if (version != 454) b32::log("NSTextTemplate version %ld, not the 454 this was read from; read as that", long(version));
    id className = nil, other = nil, textColor = nil, font = nil, background = nil, delegate = nil;
    int alignment = 0;
    float minWidth = 0, minHeight = 0, maxWidth = 0, maxHeight = 0;
    char flags[11] = {};
    [coder decodeValueOfObjCType:@encode(id) at:&className];
    [coder decodeValueOfObjCType:@encode(id) at:&other];
    [coder decodeValueOfObjCType:@encode(id) at:&textColor];
    [coder decodeValueOfObjCType:@encode(id) at:&font];
    [coder decodeValueOfObjCType:"i" at:&alignment];
    [coder decodeValueOfObjCType:@encode(id) at:&background];
    [coder decodeValuesOfObjCTypes:"ff", &minWidth, &minHeight];
    [coder decodeValuesOfObjCTypes:"ff", &maxWidth, &maxHeight];
    [coder decodeValueOfObjCType:@encode(id) at:&delegate];
    for (char &flag : flags) [coder decodeValueOfObjCType:"c" at:&flag];
    NSView *placeholder = (NSView *)self;
    NSTextView *text = [[NSTextView alloc] initWithFrame:placeholder.frame];
    text.autoresizingMask = placeholder.autoresizingMask;
    text.minSize = NSMakeSize(minWidth, minHeight);
    text.maxSize = NSMakeSize(maxWidth, maxHeight);
    text.verticallyResizable = YES;
    if ([font isKindOfClass:[NSFont class]]) text.font = font;
    if ([textColor isKindOfClass:[NSColor class]]) text.textColor = textColor;
    if ([background isKindOfClass:[NSColor class]]) text.backgroundColor = background;
    text.alignment = alignment == 1 ? NSTextAlignmentRight : alignment == 2 ? NSTextAlignmentCenter : NSTextAlignmentLeft;
    text.editable = flags[0] != 0;
    text.selectable = flags[1] != 0;
    text.richText = flags[2] != 0;
    if ([coder respondsToSelector:@selector(replaceObject:withObject:)]) [(NSUnarchiver *)coder replaceObject:self withObject:text];
    // The archive gave the placeholder its superview (the superview's own list of subviews is still being decoded,
    // and will hold the text view): the text view is put in the superview, and the placeholder's link to it cleared,
    // as AppKit won't free a view that still has one.
    if (NSView *superview = placeholder.superview) {
        [superview addSubview:text];
        if (Ivar link = class_getInstanceVariable([NSView class], "_superview")) object_setIvar(placeholder, link, nil);
    }
    [className release], [other release], [textColor release], [font release], [background release], [delegate release];
    [self release];
    return text;
}
[[maybe_unused]] const bool textTemplatesKnown = [] {
    if (objc_getClass("NSTextTemplate")) return true;
    Class viewTemplate = objc_getClass("NSViewTemplate");
    if (!viewTemplate) {
        viewTemplate = objc_allocateClassPair([NSView class], "NSViewTemplate", 0);
        objc_registerClassPair(viewTemplate);
    }
    Class textTemplate = objc_allocateClassPair(viewTemplate, "NSTextTemplate", 0);
    class_addMethod(textTemplate, @selector(initWithCoder:), reinterpret_cast<IMP>(textTemplateInitWithCoder), "@@:@");
    objc_registerClassPair(textTemplate);
    return true;
}();
}  // namespace

// An NSBrowser of version 60 (Interface Builder of Mac OS X 10.1; OmniDiskSweeper's FileTreeDisplay.nib), which
// today's AppKit can't read: after NSControl's part it has two objects, an int and eight bytes before the
// "@@@::#sssi" group today's reader expects first ("file inconsistency: read 'i', expecting '@@@::#sssi'"). As read
// with tools/mac/typedstream.py: None, None, 8, [8c] {6 0 0 0 0 0 0 0}; then the cell prototype (an NSBrowserCell),
// the path separator ("/"), another string ("/"), two selectors (none), the matrix class (NSMatrix), three shorts (1,
// 2, 2) and an int of flags. The placeholder decodes NSView's and NSControl's parts as a plain NSControl, the rest is
// read in that order, and an NSBrowser made with the frame takes its place in the archive and in its superview, with
// the frame's resizing, the cell prototype, the path separator and the matrix class. The shorts and flags are not
// applied (their meaning was not read; OmniDiskSweeper sets its browser's cell class, target, actions and column
// count itself after loading). Other versions go to AppKit's own reader.
namespace {
id (*hostBrowserInitWithCoder)(id, SEL, NSCoder *);
id browserInitWithCoder(id self, SEL _cmd, NSCoder *coder) {
    if (coder.allowsKeyedCoding || [coder versionForClassName:@"NSBrowser"] != 60) return hostBrowserInitWithCoder(self, _cmd, coder);
    static auto controlInit = reinterpret_cast<id (*)(id, SEL, NSCoder *)>(class_getMethodImplementation([NSControl class], @selector(initWithCoder:)));
    object_setClass(self, [NSControl class]);
    self = controlInit(self, _cmd, coder);
    if (!self) return nil;
    id first = nil, second = nil, prototype = nil, separator = nil, other = nil;
    int count = 0, flags = 0;
    char bytes[8] = {};
    SEL action = nullptr, doubleAction = nullptr;
    Class matrixClass = Nil;
    short a = 0, b = 0, c = 0;
    [coder decodeValueOfObjCType:@encode(id) at:&first];
    [coder decodeValueOfObjCType:@encode(id) at:&second];
    [coder decodeValueOfObjCType:"i" at:&count];
    [coder decodeArrayOfObjCType:"c" count:8 at:bytes];
    [coder decodeValuesOfObjCTypes:"@@@::#sssi", &prototype, &separator, &other, &action, &doubleAction, &matrixClass, &a, &b, &c, &flags];
    NSView *placeholder = (NSView *)self;
    NSBrowser *browser = [[NSBrowser alloc] initWithFrame:placeholder.frame];
    browser.autoresizingMask = placeholder.autoresizingMask;
    if ([prototype isKindOfClass:[NSCell class]]) browser.cellPrototype = prototype;
    if ([separator isKindOfClass:[NSString class]]) browser.pathSeparator = separator;
    if (matrixClass && [matrixClass isSubclassOfClass:[NSMatrix class]]) browser.matrixClass = matrixClass;
    if ([coder respondsToSelector:@selector(replaceObject:withObject:)]) [(NSUnarchiver *)coder replaceObject:self withObject:browser];
    if (NSView *superview = placeholder.superview) {  // as for NSTextTemplate above
        [superview addSubview:browser];
        if (Ivar link = class_getInstanceVariable([NSView class], "_superview")) object_setIvar(placeholder, link, nil);
    }
    [first release], [second release], [prototype release], [separator release], [other release];
    [self release];
    return browser;
}
[[maybe_unused]] const bool oldBrowsersRead = [] {
    if (Method m = class_getInstanceMethod([NSBrowser class], @selector(initWithCoder:))) {
        hostBrowserInitWithCoder = reinterpret_cast<id (*)(id, SEL, NSCoder *)>(method_getImplementation(m));
        method_setImplementation(m, reinterpret_cast<IMP>(browserInitWithCoder));
    }
    return true;
}();
}  // namespace

// -[NSButtonCell setMouseIsOver:], private in the AppKit of the time and gone since, which Plants vs. Zombies' own
// button cells call on their superclass: taken and ignored (the hover look is the cell's own drawing).
namespace {
// So with -setDisabledImage:, the image a cell of the time showed when disabled: kept with the cell, not drawn.
void buttonCellSetMouseIsOver(id, SEL, BOOL) {}
char disabledImageKey;
void buttonCellSetDisabledImage(id self, SEL, id image) { objc_setAssociatedObject(self, &disabledImageKey, image, OBJC_ASSOCIATION_RETAIN); }
id buttonCellDisabledImage(id self, SEL) { return objc_getAssociatedObject(self, &disabledImageKey); }
[[maybe_unused]] const bool buttonCellsTakeMouseIsOver = [] {
    class_addMethod([NSButtonCell class], sel_registerName("setMouseIsOver:"), reinterpret_cast<IMP>(buttonCellSetMouseIsOver), "v@:c");
    class_addMethod([NSButtonCell class], sel_registerName("setDisabledImage:"), reinterpret_cast<IMP>(buttonCellSetDisabledImage), "v@:@");
    class_addMethod([NSButtonCell class], sel_registerName("disabledImage"), reinterpret_cast<IMP>(buttonCellDisabledImage), "@@:");
    return true;
}();
}  // namespace

// A table column from a nib of Interface Builder 2 and 3 carries a number as its identifier (NSIdentifier 0), and
// today's AppKit takes identifiers for strings: -[NSComboBoxCell _migrateTableViewToViewBasedIfNeeded] sends the
// combo box's column identifier -isEqualToString:, and the main nib failed to load (BlockAde Blitz, Movie Effects,
// Destination Insemination, 11 December 2026). The number becomes its string; -intValue on it still gives the number.
namespace {
id (*hostTableColumnInitWithCoder)(id, SEL, NSCoder *);
id tableColumnInitWithCoder(id self, SEL _cmd, NSCoder *coder) {
    NSTableColumn *column = hostTableColumnInitWithCoder(self, _cmd, coder);
    id identifier = column.identifier;
    if ([identifier isKindOfClass:NSNumber.class]) column.identifier = [identifier stringValue];
    return column;
}
[[maybe_unused]] const bool tableColumnsTakeNumbers = [] {
    if (Method m = class_getInstanceMethod([NSTableColumn class], @selector(initWithCoder:))) {
        hostTableColumnInitWithCoder = reinterpret_cast<id (*)(id, SEL, NSCoder *)>(method_getImplementation(m));
        method_setImplementation(m, reinterpret_cast<IMP>(tableColumnInitWithCoder));
    }
    return true;
}();
}  // namespace

// -[NSWindow _setHasShadow:], private in Mac OS X 10.1's AppKit and gone since, which Stickies calls on its windows:
// -setHasShadow:.
namespace {
void windowSetHasShadowPrivate(id self, SEL, BOOL flag) { [(NSWindow *)self setHasShadow:flag]; }
[[maybe_unused]] const bool windowsTakeOldShadowCall = [] {
    class_addMethod([NSWindow class], sel_registerName("_setHasShadow:"), reinterpret_cast<IMP>(windowSetHasShadowPrivate), "v@:c");
    return true;
}();
}  // namespace

// NSBundle objects lived as long as the process on the systems of the time: Foundation kept every one it
// made, and frameworks took one without retaining it and released it later (Xcode 3's smart group
// bindings hold their bundle so). Today's Foundation can free a bundle nothing else holds, so every one
// made is held here, as Foundation held it then.
namespace {
id (*hostBundleInitWithPath)(id, SEL, NSString *);
id bundleInitWithPath(id self, SEL _cmd, NSString *path) {
    static NSMutableSet *bundles = [[NSMutableSet alloc] init];
    static NSLock *lock = [[NSLock alloc] init];
    id bundle = hostBundleInitWithPath(self, _cmd, path);
    if (bundle) {
        [lock lock];
        [bundles addObject:bundle];
        [lock unlock];
    }
    return bundle;
}
[[maybe_unused]] const bool bundlesKept = [] {
    if (Method m = class_getInstanceMethod([NSBundle class], @selector(initWithPath:))) {
        hostBundleInitWithPath = reinterpret_cast<id (*)(id, SEL, NSString *)>(method_getImplementation(m));
        method_setImplementation(m, reinterpret_cast<IMP>(bundleInitWithPath));
    }
    return true;
}();
}  // namespace

// An NSViewController made with a nil nib name loaded, before 10.10, whatever nib its bundle found
// for a nil name: the first one, top-level resources before localized ones, in the file system's
// (alphabetical) order. Apps relied on it; Bean makes its page layout's controller with -init and
// gets its view from BEANAutoAlignView.nib that way. Today's AppKit looks for a nib named after the
// class instead, and with none makes an empty view, so a controller with neither gets the old nib.
// Its top-level objects live as long as the controller, as the old one kept them. Only the guest's
// controllers get it.
namespace {
void (*hostViewControllerLoadView)(id, SEL);
char topLevelObjectsKey;
NSString *nilNamedNib(NSBundle *bundle) {
    NSString *resources = [[bundle resourcePath] stringByStandardizingPath];
    NSArray<NSString *> *paths = [[bundle pathsForResourcesOfType:@"nib" inDirectory:nil]
        sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *path in paths)
        if ([[[path stringByDeletingLastPathComponent] stringByStandardizingPath] isEqualToString:resources]) return path;
    return paths.firstObject;
}
// The guest's classes are made at run time, so they come from no image; the host's own controllers (the
// text input system makes some with -init) keep today's behavior. KVO's subclasses are made at run time too.
bool isGuestController(NSViewController *controller) {
    for (Class cls = object_getClass(controller); cls && cls != [NSViewController class]; cls = class_getSuperclass(cls))
        if (!class_getImageName(cls) && strncmp(class_getName(cls), "NSKVONotifying_", 15) != 0) return true;
    return false;
}
void viewControllerLoadView(NSViewController *self, SEL _cmd) {
    if (!isGuestController(self)) return hostViewControllerLoadView(self, _cmd);
    NSBundle *bundle = self.nibBundle ?: [NSBundle mainBundle];
    NSString *name = NSStringFromClass([self class]);
    NSString *trimmed = [name hasSuffix:@"Controller"] ? [name substringToIndex:name.length - 10] : name;
    NSString *path = nil;
    if (!self.nibName && ![bundle pathForResource:name ofType:@"nib"] && ![bundle pathForResource:trimmed ofType:@"nib"])
        path = nilNamedNib(bundle);
    NSArray *objects = nil;
    if (path) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        NSNib *nib = data ? [[[NSNib alloc] initWithNibData:data bundle:bundle] autorelease] : nil;
        if ([nib instantiateWithOwner:self topLevelObjects:&objects] && self.view) {
            objc_setAssociatedObject(self, &topLevelObjectsKey, objects, OBJC_ASSOCIATION_RETAIN);
            return;
        }
    }
    hostViewControllerLoadView(self, _cmd);
}
[[maybe_unused]] const bool viewControllersLoadNilNamedNibs = [] {
    if (Method m = class_getInstanceMethod([NSViewController class], @selector(loadView))) {
        hostViewControllerLoadView = reinterpret_cast<void (*)(id, SEL)>(method_getImplementation(m));
        method_setImplementation(m, reinterpret_cast<IMP>(viewControllerLoadView));
    }
    return true;
}();
}  // namespace

// +[NSWorkspace sharedWorkspace] sent to a program's subclass gives an instance of the subclass, as AppKit did then.
// Today's gives the plain NSWorkspace, which has none of the subclass's methods or variables (AppLaunch's ALWorkSpace).
namespace {
id (*hostSharedWorkspace)(id, SEL);
id sharedWorkspaceOf(id self, SEL _cmd) {
    Class cls = self;
    if (cls == NSWorkspace.class || class_getImageName(cls)) return hostSharedWorkspace(self, _cmd);
    static NSMutableDictionary<NSString *, id> *shared = [[NSMutableDictionary alloc] init];
    @synchronized(shared) {
        NSString *name = NSStringFromClass(cls);
        if (!shared[name]) shared[name] = [[[cls alloc] init] autorelease];
        return shared[name];
    }
}
[[maybe_unused]] const bool workspacesOfSubclasses = [] {
    if (Method m = class_getClassMethod([NSWorkspace class], @selector(sharedWorkspace))) {
        hostSharedWorkspace = reinterpret_cast<id (*)(id, SEL)>(method_getImplementation(m));
        method_setImplementation(m, reinterpret_cast<IMP>(sharedWorkspaceOf));
    }
    return true;
}();
}  // namespace

// Apps of the time named their document types by CFBundleTypeName ("Xcode Project File") when they asked
// for a document class (Xcode 2's -makeDocumentWithContentsOfFile:ofType:). A type that lists
// LSItemContentTypes is known to today's AppKit by those UTIs alone, so it finds no class for the old name.
// One it can't find is looked up by name in the app's CFBundleDocumentTypes.
namespace {
Class (*hostDocumentClassForType)(id, SEL, NSString *);
Class documentClassForType(id self, SEL _cmd, NSString *typeName) {
    if (Class cls = hostDocumentClassForType(self, _cmd, typeName)) return cls;
    for (NSDictionary *type in [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDocumentTypes"]) {
        if (![type isKindOfClass:[NSDictionary class]] || ![type[@"CFBundleTypeName"] isEqual:typeName]) continue;
        if (NSString *name = type[@"NSDocumentClass"]) return NSClassFromString(name);
    }
    return Nil;
}
[[maybe_unused]] const bool documentTypesFoundByName = [] {
    if (Method m = class_getInstanceMethod([NSDocumentController class], @selector(documentClassForType:))) {
        hostDocumentClassForType = reinterpret_cast<Class (*)(id, SEL, NSString *)>(method_getImplementation(m));
        method_setImplementation(m, reinterpret_cast<IMP>(documentClassForType));
    }
    return true;
}();
}  // namespace

// NSProcList and NSProcInfo came from Apple's private vmutils framework (Xcode 2's debugger and build
// tools list running processes with them), which today's macOS doesn't have. A guest that hands the
// class over needs one on the host; these answer nil to any message, as a system with no processes to
// list would.
namespace {
id answerNil(id, SEL) { return nil; }
}  // namespace
@interface NSProcList : NSObject
@end
@implementation NSProcList
+ (BOOL)resolveClassMethod:(SEL)sel {
    class_addMethod(object_getClass(self), sel, reinterpret_cast<IMP>(answerNil), "@@:");
    return YES;
}
+ (BOOL)resolveInstanceMethod:(SEL)sel {
    class_addMethod(self, sel, reinterpret_cast<IMP>(answerNil), "@@:");
    return YES;
}
@end
@interface NSProcInfo : NSObject
@end
@implementation NSProcInfo
+ (BOOL)resolveClassMethod:(SEL)sel {
    class_addMethod(object_getClass(self), sel, reinterpret_cast<IMP>(answerNil), "@@:");
    return YES;
}
+ (BOOL)resolveInstanceMethod:(SEL)sel {
    class_addMethod(self, sel, reinterpret_cast<IMP>(answerNil), "@@:");
    return YES;
}
@end

// A box in a nib from before keyed archives has a byte of its border (two bits) and its type (NSBoxType times 4), then its title
// position. Today's -[NSBox initWithCoder:] takes the type for a title position and drops it: separator lines came out as
// boxes, and groups with no title showed the default "Title" (Pseudo and Launcher on Mac OS X 10.1). In that system's nibs
// each of the 31 boxes with 11 there (a separator with a groove) is at most 5 points thick, and none of the others.
// The byte is read here as AppKit decodes it, the type bits are taken out, and the type is set afterwards.
#include <cstdarg>
namespace {
struct OldBox {
    int depth = 0;
    int type = -1, position = 0;
};
thread_local OldBox oldBox;
void (*hostDecodeValues)(id, SEL, const char *, ...);
void decodeValues(id self, SEL _cmd, const char *types, ...) {
    // Every argument is a pointer, on the stack. More of them than the types name are passed on unread.
    void *at[24];
    va_list args;
    va_start(args, types);
    for (void *&one : at) one = va_arg(args, void *);
    va_end(args);
    hostDecodeValues(self, _cmd, types, at[0], at[1], at[2], at[3], at[4], at[5], at[6], at[7], at[8], at[9], at[10], at[11], at[12], at[13],
                     at[14], at[15], at[16], at[17], at[18], at[19], at[20], at[21], at[22], at[23]);
    if (oldBox.depth && oldBox.type < 0 && std::strcmp(types, "ff@@ccc") == 0) {
        auto *first = static_cast<unsigned char *>(at[4]), *second = static_cast<unsigned char *>(at[5]);
        oldBox.type = *first >> 2;
        oldBox.position = *second;
        *first &= 3;
    }
}
id (*hostBoxInitWithCoder)(id, SEL, NSCoder *);
id boxInitWithCoder(id self, SEL _cmd, NSCoder *coder) {
    if (coder.allowsKeyedCoding) return hostBoxInitWithCoder(self, _cmd, coder);
    const OldBox outer = oldBox;  // a box in a box is decoded as part of the outer one
    oldBox = OldBox{outer.depth + 1};
    NSBox *box = hostBoxInitWithCoder(self, _cmd, coder);
    const OldBox read = oldBox;
    oldBox = outer;
    if (box && read.type > 0 && read.type <= NSBoxCustom) box.boxType = NSBoxType(read.type);
    if (box && read.type >= 0 && read.position <= NSBelowBottom && box.titlePosition != NSTitlePosition(read.position))
        box.titlePosition = NSTitlePosition(read.position);
    return box;
}
[[maybe_unused]] const bool boxesRead = [] {
    Method values = class_getInstanceMethod(NSUnarchiver.class, @selector(decodeValuesOfObjCTypes:));
    Method init = class_getInstanceMethod(NSBox.class, @selector(initWithCoder:));
    if (!values || !init) return false;
    hostDecodeValues = reinterpret_cast<void (*)(id, SEL, const char *, ...)>(method_getImplementation(values));
    if (!class_addMethod(NSUnarchiver.class, @selector(decodeValuesOfObjCTypes:), reinterpret_cast<IMP>(decodeValues), method_getTypeEncoding(values)))
        method_setImplementation(values, reinterpret_cast<IMP>(decodeValues));
    hostBoxInitWithCoder = reinterpret_cast<id (*)(id, SEL, NSCoder *)>(method_getImplementation(init));
    method_setImplementation(init, reinterpret_cast<IMP>(boxInitWithCoder));
    return true;
}();
}  // namespace
