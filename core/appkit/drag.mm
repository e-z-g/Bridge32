// The Drag Manager (Drag.h). A drag that a program starts is followed here until the button comes up, and files dropped from the
// Finder come as a drag with an 'hfs ' flavor for each. Either way the window under the pointer has its tracking and receive
// handlers called, or the control there its drag events (CarbonEvents.h). A program's own drag does not leave the program.
// Before 29 December 2026 no drag reached a program, and one that started a drag ended (Illumination Software Creator).
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/Drag.h"
#include "core/appkit/Pasteboard.h"
#include "core/objc/Bridge.h"
#include "core/objc/Dispatch.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <CoreServices/CoreServices.h>
#import <objc/runtime.h>

#include <algorithm>
#include <cstring>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;
using namespace b32::appkit;
using b32::objc::OverrideCall;

namespace {

// MacErrors.h.
constexpr int32_t kBadDrag = -1850, kBadItem = -1851, kBadFlavor = -1852, kDuplicateFlavor = -1853, kCantGetFlavor = -1854,
                  kDuplicateHandler = -1855, kHandlerNotFound = -1856, kNotAccepted = -1857;
constexpr uint32_t kPromised = 1 << 9;           // flavorDataPromised
constexpr uint32_t kLeftSender = 1, kInsideApplication = 2, kInsideWindow = 4;  // DragAttributes

using Flavor = PasteFlavor;
using Item = PasteItem;
struct Drag {
    GuestAddr handle = 0;
    B32Pasteboard *board = nil;  // its items (GetDragPasteboard)
    GuestAddr sendProc = 0, sendRefcon = 0, source = 0;
    NSPoint origin = NSZeroPoint, pinned = NSZeroPoint;
    uint32_t attributes = 0, allowed = 0xFFFFFFFF, action = 0, place = 'unkn';
    // Where the drag is: its window, its control, and whether that control accepts it.
    GuestAddr window = 0, control = 0;
    bool controlAccepts = false;
    std::set<std::pair<GuestAddr, GuestAddr>> entered;  // the tracking handlers told of it (procedure, refcon)
};
struct DragHandler {
    GuestAddr procedure, window, refcon;  // window 0: every window
};
std::unordered_map<GuestAddr, Drag *> drags;
std::vector<DragHandler> trackers, receivers;
std::set<GuestAddr> trackingControls;

Drag *dragOf(GuestAddr handle) {
    auto it = drags.find(handle);
    return it == drags.end() ? nullptr : it->second;
}
Item *itemOf(Drag *drag, uint32_t reference, bool make = false) { return boardItem(drag->board, reference, make); }
Flavor *flavorOf(Item *item, uint32_t type) { return boardFlavor(item, type); }
Drag *makeDrag(Runtime &rt) {
    auto *drag = new Drag;
    drag->handle = rt.heap().calloc(1, 16);
    drag->board = [B32Pasteboard new];
    drag->board->name = "com.apple.pasteboard.drag";
    drags[drag->handle] = drag;
    return drag;
}
void freeDrag(Runtime &rt, Drag *drag) {
    drags.erase(drag->handle);
    rt.heap().free(drag->handle);
    [drag->board release];
    delete drag;
}

// --- following a drag ---------------------------------------------------------------------------------------------

void track(Drag *drag, int message, GuestAddr window) {
    const std::vector<DragHandler> handlers = trackers;
    for (const DragHandler &h : handlers) {
        if (h.window && h.window != window) continue;
        if (message == 1 && !drag->entered.insert({h.procedure, h.refcon}).second) continue;
        Runtime::threadCpu().call(h.procedure, {uint32_t(message), window, h.refcon, drag->handle});
    }
}
void leave(Drag *drag) {
    if (drag->control && drag->controlAccepts) {
        bool ignored = false;
        sendDragToControl(20, drag->control, drag->handle, ignored);  // kEventControlDragLeave
    }
    drag->control = 0, drag->controlAccepts = false;
    if (drag->window) track(drag, 4, drag->window);  // kDragTrackingLeaveWindow
    drag->window = 0;
}
// The drag at a point of the program's screen.
void moveTo(Drag *drag, NSPoint at) {
    drag->pinned = at;
    const GuestAddr window = dragWindowAt(at.x, at.y);
    if (window != drag->window) {
        leave(drag);
        if (window) {
            if (drag->source && window != drag->source) drag->attributes |= kLeftSender;
            drag->attributes = drag->source && window == drag->source ? drag->attributes | kInsideWindow : drag->attributes & ~kInsideWindow;
            drag->window = window;
            track(drag, 1, window);  // kDragTrackingEnterHandler
            track(drag, 2, window);  // kDragTrackingEnterWindow
        } else {
            drag->attributes = (drag->attributes | (drag->source ? kLeftSender : 0)) & ~kInsideWindow;
        }
    }
    if (!window) return;
    const GuestAddr control = dragControlAt(window, at.x, at.y, trackingControls);
    if (control != drag->control) {
        bool ignored = false;
        if (drag->control && drag->controlAccepts) sendDragToControl(20, drag->control, drag->handle, ignored);
        drag->control = control, drag->controlAccepts = false;
        if (control) sendDragToControl(18, control, drag->handle, drag->controlAccepts);  // kEventControlDragEnter
    } else if (control && drag->controlAccepts) {
        bool ignored = false;
        sendDragToControl(19, control, drag->handle, ignored);  // kEventControlDragWithin
    }
    track(drag, 3, window);  // kDragTrackingInWindow
}
bool drop(Drag *drag) {
    const GuestAddr window = drag->window, control = drag->controlAccepts ? drag->control : 0;
    bool taken = false;
    if (control) {
        bool ignored = false;
        taken = sendDragToControl(21, control, drag->handle, ignored) == 0;  // kEventControlDragReceive
    }
    const std::vector<DragHandler> handlers = receivers;
    if (window && !taken)
        for (auto h = handlers.rbegin(); h != handlers.rend() && !taken; ++h)
            if (!h->window || h->window == window)
                taken = int16_t(Runtime::threadCpu().call(h->procedure, {window, h->refcon, drag->handle})) == 0;
    if (window && !taken) taken = dataBrowserDrop(window, drag->pinned.x, drag->pinned.y, drag->handle);
    leave(drag);
    for (const DragHandler &h : std::vector<DragHandler>(trackers))
        if (drag->entered.count({h.procedure, h.refcon})) Runtime::threadCpu().call(h.procedure, {5, 0, h.refcon, drag->handle});
    drag->entered.clear();
    return taken;
}

// --- files from the Finder ----------------------------------------------------------------------------------------

Drag *fileDrag = nullptr;  // the one over a window now

void addText(Item &item, uint32_t type, NSData *data) {
    const auto *bytes = static_cast<const uint8_t *>(data.bytes);
    if (data.length) item.flavors.push_back(Flavor{type, identifierForType(type), 0, std::vector<uint8_t>(bytes, bytes + data.length), {}, false});
}
Drag *dragFrom(NSPasteboard *board) {
    Drag *drag = makeDrag(b32::objc::Bridge::shared()->runtime());
    uint32_t number = 0;
    for (NSURL *url in [board readObjectsForClasses:@[ NSURL.class ] options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}]) {
        Item item{++number, {}, {}};
        item.flavors.push_back(Flavor{'hfs ', identifierForType('hfs '), 0, {}, url.fileSystemRepresentation, false});
        addText(item, 'furl', [url.absoluteString dataUsingEncoding:NSUTF8StringEncoding]);
        // One more after the URL, as the Finder's drags have (com.apple.finder.node). RatHole goes through the flavors by a number one too low, and looks at all but the last.
        item.flavors.push_back(Flavor{'fndr', "com.apple.finder.node", 0, std::vector<uint8_t>(4), {}, false});
        drag->board->items.push_back(std::move(item));
    }
    if (NSString *text = number ? nil : [board stringForType:NSPasteboardTypeString]) {
        Item item{1, {}, {}};
        addText(item, 'TEXT', [text dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES]);
        std::vector<uint8_t> units;
        for (NSUInteger i = 0; i < text.length; i++) {
            const uint16_t unit = GuestMemory::inGuestOrder(uint16_t([text characterAtIndex:i]));
            const auto *bytes = reinterpret_cast<const uint8_t *>(&unit);
            units.insert(units.end(), bytes, bytes + 2);
        }
        item.flavors.push_back(Flavor{'utxt', identifierForType('utxt'), 0, units, {}, false});
        drag->board->items.push_back(std::move(item));
    }
    return drag;
}
void endFileDrag() {
    if (fileDrag) freeDrag(b32::objc::Bridge::shared()->runtime(), fileDrag);
    fileDrag = nullptr;
}
NSPoint pointOf(id<NSDraggingInfo> info) { return dragPoint([info.draggingDestinationWindow convertPointToScreen:info.draggingLocation]); }
// The NSDraggingDestination methods, added to the window classes a Carbon program's windows are of.
NSDragOperation draggingUpdated(id, SEL, id<NSDraggingInfo> info) {
    if (!fileDrag) fileDrag = dragFrom(info.draggingPasteboard), fileDrag->origin = pointOf(info);
    if (fileDrag->board->items.empty()) return NSDragOperationNone;
    moveTo(fileDrag, pointOf(info));
    const NSDragOperation offered = info.draggingSourceOperationMask;
    return offered & NSDragOperationCopy ? NSDragOperationCopy : offered & NSDragOperationGeneric ? NSDragOperationGeneric : offered;
}
void draggingExited(id, SEL, id<NSDraggingInfo>) {
    if (fileDrag) leave(fileDrag);
    endFileDrag();
}
BOOL prepareForDrag(id, SEL, id<NSDraggingInfo>) { return YES; }
BOOL performDrag(id, SEL, id<NSDraggingInfo> info) {
    if (!fileDrag) return NO;
    moveTo(fileDrag, pointOf(info));
    log("%zu item(s) dropped on a window", fileDrag->board->items.size());
    const BOOL taken = drop(fileDrag);
    if (!taken) log("  no handler accepted the drop");
    endFileDrag();
    return taken;
}
void concludeDrag(id, SEL, id<NSDraggingInfo>) {}
void acceptDrops(GuestAddr window) {
    onMainThread(^{
        for (NSWindow *w in dragHostWindows(window)) {
            Class cls = object_getClass(w);
            // Only on the classes made here, never on AppKit's.
            if (std::strncmp(class_getName(cls), "B32", 3) != 0 && std::strncmp(class_getName(cls), "NSKVONotifying_B32", 18) != 0) continue;
            class_addMethod(cls, @selector(draggingEntered:), IMP(draggingUpdated), "Q@:@");
            class_addMethod(cls, @selector(draggingUpdated:), IMP(draggingUpdated), "Q@:@");
            class_addMethod(cls, @selector(draggingExited:), IMP(draggingExited), "v@:@");
            class_addMethod(cls, @selector(prepareForDragOperation:), IMP(prepareForDrag), "c@:@");
            class_addMethod(cls, @selector(performDragOperation:), IMP(performDrag), "c@:@");
            class_addMethod(cls, @selector(concludeDragOperation:), IMP(concludeDrag), "v@:@");
            [w registerForDraggedTypes:@[ NSPasteboardTypeFileURL, NSPasteboardTypeString ]];
        }
    });
}

}  // namespace

// A window that came up after a handler for every window was installed.
void b32::appkit::dragWindowMade(GuestAddr window) {
    if (std::any_of(receivers.begin(), receivers.end(), [](const DragHandler &h) { return h.window == 0; })) acceptDrops(window);
}

// --- a drop in tests ----------------------------------------------------------------------------------------------

@interface B32TestDrop : NSObject <NSDraggingInfo>
@property(nonatomic, retain) NSWindow *window;
@property(nonatomic, retain) NSPasteboard *board;
@property(nonatomic) NSPoint at;
@property NSDraggingFormation draggingFormation;
@property BOOL animatesToDestination;
@property NSInteger numberOfValidItemsForDrop;
@property(nonatomic) NSDragOperation last;
@property(nonatomic, retain) id source;
@end
@implementation B32TestDrop
- (NSDragOperation)_lastDragDestinationOperation { return self.last; }  // asked for by NSView's own draggingUpdated:
- (NSWindow *)draggingDestinationWindow { return self.window; }
- (NSDragOperation)draggingSourceOperationMask { return NSDragOperationCopy | NSDragOperationGeneric | NSDragOperationLink; }
- (NSPoint)draggingLocation { return self.at; }
- (NSPoint)draggedImageLocation { return self.at; }
- (NSImage *)draggedImage { return nil; }
- (NSPasteboard *)draggingPasteboard { return self.board; }
- (id)draggingSource { return self.source; }
- (NSInteger)draggingSequenceNumber { return 32; }
- (void)slideDraggedImageTo:(NSPoint)point {}
- (NSArray<NSString *> *)namesOfPromisedFilesDroppedAtDestination:(NSURL *)destination { return @[]; }
- (void)enumerateDraggingItemsWithOptions:(NSDraggingItemEnumerationOptions)options forView:(NSView *)view classes:(NSArray<Class> *)classes
                            searchOptions:(NSDictionary<NSPasteboardReadingOptionKey, id> *)search
                               usingBlock:(void (^)(NSDraggingItem *, NSInteger, BOOL *))block {}
- (NSSpringLoadingHighlight)springLoadingHighlight { return NSSpringLoadingHighlightNone; }
- (void)resetSpringLoading {}
- (void)dealloc {
    [_window release];
    [_board release];
    [_source release];
    [super dealloc];
}
@end

// -[NSView dragImage:at:offset:event:pasteboard:source:slideBack:] and the window's in a test run: the drag follows the scripted
// pointer inside the program. AppKit's follows the Mac's real pointer, which someone may be using (KidsSynth).
namespace {
id<NSDraggingDestination> destinationAt(NSWindow *window, NSPoint at, NSArray<NSPasteboardType> *types) {
    NSView *top = window.contentView.superview ?: window.contentView;
    for (NSView *v = [top hitTest:at]; v; v = v.superview)
        for (NSPasteboardType type in v.registeredDraggedTypes)
            if ([types containsObject:type]) return (id<NSDraggingDestination>)v;
    // A window registers types as a view does (Qt 4.8), though AppKit's header has no way to read them back.
    if (NSPointInRect(at, NSMakeRect(0, 0, window.frame.size.width, window.frame.size.height)) && [window respondsToSelector:@selector(registeredDraggedTypes)])
        for (NSPasteboardType type in [(id)window registeredDraggedTypes])
            if ([types containsObject:type]) return (id<NSDraggingDestination>)window;
    return nil;
}
bool testDrag(id receiver) {
    static const bool test = getenv("B32_CLICKS") != nullptr;
    return test && !object_isClass(receiver) && ([receiver isKindOfClass:NSView.class] || [receiver isKindOfClass:NSWindow.class]);
}
}  // namespace
B32_OVERRIDE_WHEN(testDrag, "dragImage:at:offset:event:pasteboard:source:slideBack:") {
    NSImage *image = o.bridge.toHost(o.args.ptr());
    for (int i = 0; i < 4; i++) o.args.f32();  // where it starts, and an offset without a meaning since 10.4
    o.args.ptr();
    B32TestDrop *info = [[B32TestDrop new] autorelease];
    info.board = o.bridge.toHost(o.args.ptr());
    info.source = o.bridge.toHost(o.args.ptr());
    info.numberOfValidItemsForDrop = 1;
    NSArray<NSPasteboardType> *types = info.board.types;
    id source = info.source;
    if ([source respondsToSelector:@selector(draggedImage:beganAt:)]) [source draggedImage:image beganAt:NSZeroPoint];
    id<NSDraggingDestination> over = nil;
    NSPoint screen = NSZeroPoint;
    for (int turn = 0; turn < 6000 && dragButtonDown(); turn++) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
        while ([NSApp nextEventMatchingMask:NSEventMaskLeftMouseDragged untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES]) {}
        screen = dragScreenPoint(dragPointer());
        NSWindow *window = nil;
        for (NSWindow *w in NSApp.orderedWindows)
            if (!window && w.visible && NSPointInRect(screen, w.frame)) window = w;
        info.window = window;
        info.at = [window convertPointFromScreen:screen];
        id<NSDraggingDestination> now = window ? destinationAt(window, info.at, types) : nil;
        if (now != over) {
            if (over && [over respondsToSelector:@selector(draggingExited:)]) [over draggingExited:info];
            over = now;
            info.last = over && [over respondsToSelector:@selector(draggingEntered:)] ? [over draggingEntered:info] : NSDragOperationNone;
        } else if (over && [over respondsToSelector:@selector(draggingUpdated:)]) {
            info.last = [over draggingUpdated:info];
        }
    }
    [NSApp nextEventMatchingMask:NSEventMaskLeftMouseUp untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES];
    NSDragOperation done = NSDragOperationNone;
    if (over && info.last != NSDragOperationNone) {
        if ((![over respondsToSelector:@selector(prepareForDragOperation:)] || [over prepareForDragOperation:info]) && [over performDragOperation:info]) {
            done = info.last;
            if ([over respondsToSelector:@selector(concludeDragOperation:)]) [over concludeDragOperation:info];
        }
    } else if (over && [over respondsToSelector:@selector(draggingExited:)]) {
        [over draggingExited:info];
    }
    log("a drag in a test run ended over %s, operation %lu", over ? object_getClassName(over) : "nothing", (unsigned long)done);
    if (!over && info.window) {
        NSView *top = info.window.contentView.superview ?: info.window.contentView, *hit = [top hitTest:info.at];
        log("  over the window '%s' and its view %s, which takes %s; the drag has %s", info.window.title.UTF8String, hit ? object_getClassName(hit) : "none",
            [hit.registeredDraggedTypes componentsJoinedByString:@" "].UTF8String, [types componentsJoinedByString:@" "].UTF8String);
    }
    if ([source respondsToSelector:@selector(draggedImage:endedAt:operation:)]) [source draggedImage:image endedAt:screen operation:done];
}

void b32::appkit::testFileDrop(NSWindow *window, NSPoint at, NSArray<NSString *> *paths) {
    B32TestDrop *info = [[B32TestDrop new] autorelease];
    info.window = window;
    info.board = [NSPasteboard pasteboardWithUniqueName];
    info.at = at;
    info.numberOfValidItemsForDrop = NSInteger(paths.count);
    NSPasteboardType names = @"NSFilenamesPboardType";
    // As URLs, as the Finder puts them: AppKit then gives the older file name type in every form, the property list as text too.
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSString *path in paths) [urls addObject:[NSURL fileURLWithPath:path]];
    [info.board clearContents];
    [info.board writeObjects:urls];
    // The deepest view at the point that is registered for files, as AppKit finds it, else the window.
    NSView *top = window.contentView.superview ?: window.contentView;
    id<NSDraggingDestination> target = nil;
    for (NSView *v = [top hitTest:at]; v && !target; v = v.superview)
        for (NSPasteboardType type in v.registeredDraggedTypes)
            if ([type isEqualToString:names] || [type isEqualToString:NSPasteboardTypeFileURL] || [type isEqualToString:@"NSURLPboardType"] ||
                [type isEqualToString:@"public.item"] || [type isEqualToString:@"public.data"])
                target = (id<NSDraggingDestination>)v;
    if (!target && [window respondsToSelector:@selector(performDragOperation:)]) target = (id<NSDraggingDestination>)window;
    if (!target) return log("scripted drop: nothing at the point accepts files");
    log("scripted drop on %s of %s", object_getClassName(target), [paths componentsJoinedByString:@", "].UTF8String);
    NSDragOperation operation = [target respondsToSelector:@selector(draggingEntered:)] ? [target draggingEntered:info] : NSDragOperationCopy;
    info.last = operation;
    if ([target respondsToSelector:@selector(draggingUpdated:)]) operation = [target draggingUpdated:info];
    if (operation == NSDragOperationNone) {
        log("  the drop was not accepted");
        if ([target respondsToSelector:@selector(draggingExited:)]) [target draggingExited:info];
    } else if ((![target respondsToSelector:@selector(prepareForDragOperation:)] || [target prepareForDragOperation:info]) &&
               [target performDragOperation:info] && [target respondsToSelector:@selector(concludeDragOperation:)]) {
        [target concludeDragOperation:info];
    }
    if ([target respondsToSelector:@selector(draggingEnded:)]) [target draggingEnded:info];
    [info.board releaseGlobally];
}

// --- the calls ----------------------------------------------------------------------------------------------------

namespace {
void install(Call &c, std::vector<DragHandler> &list) {
    const GuestAddr procedure = c.args.ptr(), window = c.args.ptr(), refcon = c.args.ptr();
    for (const DragHandler &h : list)
        if (h.procedure == procedure && h.window == window) return c.ret(uint32_t(kDuplicateHandler));
    list.push_back({procedure, window, refcon});
    acceptDrops(window);
    c.ret(0);
}
void uninstall(Call &c, std::vector<DragHandler> &list) {
    const GuestAddr procedure = c.args.ptr(), window = c.args.ptr();
    auto at = std::find_if(list.begin(), list.end(), [&](const DragHandler &h) { return h.procedure == procedure && h.window == window; });
    if (at == list.end()) return c.ret(uint32_t(kHandlerNotFound));
    list.erase(at);
    c.ret(0);
}
// The drag, item and flavor that a call's first arguments name. Without one the call's result is set.
Drag *dragArgument(Call &c) {
    Drag *drag = dragOf(c.args.ptr());
    if (!drag) c.ret(uint32_t(kBadDrag));
    return drag;
}
Item *itemArgument(Call &c, Drag *drag) {
    Item *item = drag ? itemOf(drag, c.args.u32()) : nullptr;
    if (drag && !item) c.ret(uint32_t(kBadItem));
    return item;
}
Flavor *flavorArgument(Call &c, Item *item) {
    Flavor *flavor = item ? flavorOf(item, c.args.u32()) : nullptr;
    if (item && !flavor) c.ret(uint32_t(kBadFlavor));
    return flavor;
}
void putPoint(Call &c, GuestAddr out, NSPoint p) {
    if (out) c.mem.write<int16_t>(out, int16_t(p.y)), c.mem.write<int16_t>(out + 2, int16_t(p.x));
}
// A flavor's data made when it is first asked for: a file's HFSFlavor (type, creator, Finder flags, FSSpec; 80 bytes), or what
// the program's send procedure promised. False when it can't be had.
bool fillFlavor(Call &c, Drag *drag, uint32_t reference, uint32_t type) {
    Flavor *flavor = flavorOf(itemOf(drag, reference), type);
    if (!flavor->file.empty() && flavor->data.empty()) {
        GuestAddr made = c.heap.calloc(1, 80);
        FSRef ref;
        Boolean directory = false;
        FSCatalogInfo info = {};
        if (FSPathMakeRef(reinterpret_cast<const UInt8 *>(flavor->file.c_str()), &ref, &directory) == noErr &&
            FSGetCatalogInfo(&ref, kFSCatInfoFinderInfo, &info, nullptr, nullptr, nullptr) == noErr) {
            const auto *finder = reinterpret_cast<const FileInfo *>(info.finderInfo);
            c.mem.write<uint32_t>(made, directory ? 'fold' : finder->fileType);
            c.mem.write<uint32_t>(made + 4, directory ? 'MACS' : finder->fileCreator);
            c.mem.write<uint16_t>(made + 8, finder->finderFlags);
        }
        writeFileSpec(c, made + 10, flavor->file);
        flavor->data.assign(c.mem.ptr<uint8_t>(made), c.mem.ptr<uint8_t>(made) + 80);
        c.heap.free(made);
    }
    if (!flavor->promised) return true;
    if (!drag->sendProc) return keepPromise(c, drag->board, reference, flavor->identifier);
    // DragSendDataProcPtr(FlavorType, void *refcon, DragItemRef, DragRef), which calls SetDragItemFlavorData.
    if (int16_t(c.cpu.call(drag->sendProc, {type, drag->sendRefcon, reference, drag->handle})) != 0) return false;
    flavor = flavorOf(itemOf(drag, reference), type);
    return flavor && !flavor->promised;
}
}  // namespace

B32_THUNK(_InstallTrackingHandler) { install(c, trackers); }
B32_THUNK(_InstallReceiveHandler) { install(c, receivers); }
B32_THUNK(_RemoveTrackingHandler) { uninstall(c, trackers); }
B32_THUNK(_RemoveReceiveHandler) { uninstall(c, receivers); }
// OSStatus SetControlDragTrackingEnabled(ControlRef, Boolean): the control's drag events are sent. The window's setting
// (SetAutomaticControlDragTrackingEnabledForWindow) says that the system follows drags for its controls, as it always does here.
B32_THUNK(_SetControlDragTrackingEnabled) {
    const GuestAddr control = c.args.ptr();
    if (c.args.u32() & 0xff) {
        trackingControls.insert(control);
        if (GuestAddr window = dragControlWindow(control)) acceptDrops(window);
    } else {
        trackingControls.erase(control);
    }
    c.ret(0);
}
B32_THUNK(_IsControlDragTrackingEnabled) {
    const GuestAddr control = c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, trackingControls.count(control) ? 1 : 0);
    c.ret(0);
}
B32_THUNK(_SetAutomaticControlDragTrackingEnabledForWindow) {
    acceptDrops(c.args.ptr());
    c.ret(0);
}

B32_THUNK(_NewDrag) {
    GuestAddr out = c.args.ptr();
    Drag *drag = makeDrag(c.rt);
    drag->attributes = kInsideApplication;
    if (out) c.mem.write<uint32_t>(out, drag->handle);
    c.ret(0);
}
B32_THUNK(_DisposeDrag) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    if (drag != fileDrag) freeDrag(c.rt, drag);
    c.ret(0);
}
// OSErr AddDragItemFlavor(DragRef, DragItemRef, FlavorType, const void *, Size, FlavorFlags): with no data, the send procedure
// gives it when it is asked for.
B32_THUNK(_AddDragItemFlavor) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    Item *item = itemOf(drag, c.args.u32(), true);
    const uint32_t type = c.args.u32();
    const GuestAddr data = c.args.ptr();
    const uint32_t size = c.args.u32(), flags = c.args.u32();
    if (flavorOf(item, type)) return c.ret(uint32_t(kDuplicateFlavor));
    Flavor flavor{type, identifierForType(type), flags, {}, {}, data == 0};
    if (data && size) flavor.data.assign(c.mem.ptr<uint8_t>(data), c.mem.ptr<uint8_t>(data) + size);
    item->flavors.push_back(std::move(flavor));
    c.ret(0);
}
B32_THUNK(_SetDragItemFlavorData) {
    Drag *drag = dragArgument(c);
    Flavor *flavor = flavorArgument(c, itemArgument(c, drag));
    if (!flavor) return;
    const GuestAddr data = c.args.ptr();
    const uint32_t size = c.args.u32(), offset = c.args.u32();
    if (flavor->data.size() < size_t(offset) + size) flavor->data.resize(size_t(offset) + size);
    if (data && size) std::memcpy(flavor->data.data() + offset, c.mem.ptr<uint8_t>(data), size);
    flavor->promised = false;
    c.ret(0);
}
B32_THUNK(_SetDragSendProc) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    drag->sendProc = c.args.ptr(), drag->sendRefcon = c.args.ptr();
    c.ret(0);
}
// The drag's picture and its drawing are the program's to give and are not shown.
B32_THUNK(_SetDragInputProc) { c.ret(0); }
B32_THUNK(_SetDragDrawingProc) { c.ret(0); }
B32_THUNK(_SetDragImage) { c.ret(0); }
B32_THUNK(_SetDragImageWithCGImage) { c.ret(0); }
B32_THUNK(_ChangeDragBehaviors) { c.ret(0); }
B32_THUNK(_DragPreScroll) { c.ret(0); }
B32_THUNK(_DragPostScroll) { c.ret(0); }
B32_THUNK(_ShowDragHilite) { c.ret(0); }
B32_THUNK(_HideDragHilite) { c.ret(0); }
B32_THUNK(_UpdateDragHilite) { c.ret(0); }
B32_THUNK(_ZoomRects) { c.ret(0); }
B32_THUNK(_ZoomRegion) { c.ret(0); }
// OSErr GetDragHiliteColor(WindowRef, RGBColor *): the Mac's selection color.
B32_THUNK(_GetDragHiliteColor) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    std::vector<uint16_t> parts = {0, 0, 0x8000};
    std::vector<uint16_t> *to = &parts;
    onMainThread(^{
        if (NSColor *color = [NSColor.selectedContentBackgroundColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace])
            *to = {uint16_t(color.redComponent * 65535), uint16_t(color.greenComponent * 65535), uint16_t(color.blueComponent * 65535)};
    });
    for (int i = 0; i < 3 && out; i++) c.mem.write<uint16_t>(out + 2 * uint32_t(i), parts[size_t(i)]);
    c.ret(0);
}

// OSErr TrackDrag(DragRef, const EventRecord *, RgnHandle): followed until the button comes up, then dropped. dragNotAcceptedErr
// when no handler took it.
B32_THUNK(_TrackDrag) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    drag->origin = dragPointer();
    drag->source = dragWindowAt(drag->origin.x, drag->origin.y);
    drag->attributes = kInsideApplication | (drag->source ? kInsideWindow : 0);
    const GuestAddr handle = drag->handle;
    NSPoint last = NSMakePoint(-1e6, -1e6);
    while (dragButtonDown()) {
        if (NSThread.isMainThread) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
            // The moves of the drag are not the program's to read afterwards.
            while ([NSApp nextEventMatchingMask:NSEventMaskLeftMouseDragged untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES]) {}
        } else {
            usleep(10000);
        }
        const NSPoint at = dragPointer();
        if (!NSEqualPoints(at, last)) moveTo(drag, at), last = at;
        if (!dragOf(handle)) return c.ret(uint32_t(kBadDrag));
    }
    if (NSThread.isMainThread) [NSApp nextEventMatchingMask:NSEventMaskLeftMouseUp untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES];
    moveTo(drag, dragPointer());
    const bool taken = drop(drag);
    static const bool trace = getenv("B32_TRACE_EVENTS") != nullptr;
    if (trace) log("a drag of %zu item(s) ended, %s", drag->board->items.size(), taken ? "accepted" : "not accepted");
    c.ret(taken ? 0 : uint32_t(kNotAccepted));
}

B32_THUNK(_CountDragItems) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint16_t>(out, uint16_t(drag->board->items.size()));
    c.ret(0);
}
B32_THUNK(_GetDragItemReferenceNumber) {  // OSErr GetDragItemReferenceNumber(DragRef, UInt16 index from 1, DragItemRef *)
    Drag *drag = dragArgument(c);
    if (!drag) return;
    const uint32_t index = c.args.u32() & 0xffff;
    GuestAddr out = c.args.ptr();
    if (index < 1 || index > drag->board->items.size()) return c.ret(uint32_t(kBadItem));
    if (out) c.mem.write<uint32_t>(out, drag->board->items[index - 1].number);
    c.ret(0);
}
B32_THUNK(_CountDragItemFlavors) {
    Item *item = itemArgument(c, dragArgument(c));
    if (!item) return;
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint16_t>(out, uint16_t(item->flavors.size()));
    c.ret(0);
}
B32_THUNK(_GetFlavorType) {  // OSErr GetFlavorType(DragRef, DragItemRef, UInt16 index from 1, FlavorType *)
    Item *item = itemArgument(c, dragArgument(c));
    if (!item) return;
    const uint32_t index = c.args.u32() & 0xffff;
    GuestAddr out = c.args.ptr();
    if (index < 1 || index > item->flavors.size()) return c.ret(uint32_t(kBadFlavor));
    if (out) c.mem.write<uint32_t>(out, item->flavors[index - 1].type);
    c.ret(0);
}
B32_THUNK(_GetFlavorFlags) {
    Flavor *flavor = flavorArgument(c, itemArgument(c, dragArgument(c)));
    if (!flavor) return;
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, flavor->flags | (flavor->promised ? kPromised : 0));
    c.ret(0);
}
B32_THUNK(_GetFlavorDataSize) {
    Drag *drag = dragArgument(c);
    Item *item = itemArgument(c, drag);
    if (!item) return;
    const uint32_t reference = item->number, type = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!flavorOf(item, type)) return c.ret(uint32_t(kBadFlavor));
    if (!fillFlavor(c, drag, reference, type)) return c.ret(uint32_t(kCantGetFlavor));
    if (out) c.mem.write<uint32_t>(out, uint32_t(flavorOf(itemOf(drag, reference), type)->data.size()));
    c.ret(0);
}
// OSErr GetFlavorData(DragRef, DragItemRef, FlavorType, void *data, Size *size, UInt32 offset): the size is the room given, then
// what was written.
B32_THUNK(_GetFlavorData) {
    Drag *drag = dragArgument(c);
    Item *item = itemArgument(c, drag);
    if (!item) return;
    const uint32_t reference = item->number, type = c.args.u32();
    const GuestAddr data = c.args.ptr(), size = c.args.ptr();
    const uint32_t offset = c.args.u32();
    if (!flavorOf(item, type)) return c.ret(uint32_t(kBadFlavor));
    if (!fillFlavor(c, drag, reference, type)) return c.ret(uint32_t(kCantGetFlavor));
    const std::vector<uint8_t> &bytes = flavorOf(itemOf(drag, reference), type)->data;
    const uint32_t left = offset < bytes.size() ? uint32_t(bytes.size()) - offset : 0;
    const uint32_t copied = size ? std::min(left, c.mem.read<uint32_t>(size)) : 0;
    if (data && copied) c.mem.copyIn(data, bytes.data() + offset, copied);
    if (size) c.mem.write<uint32_t>(size, copied);
    c.ret(0);
}
B32_THUNK(_GetDragItemBounds) {
    Item *item = itemArgument(c, dragArgument(c));
    if (!item) return;
    GuestAddr out = c.args.ptr();
    for (uint32_t i = 0; i < 4 && out; i++) c.mem.write<int16_t>(out + 2 * i, item->bounds[i]);
    c.ret(0);
}
B32_THUNK(_SetDragItemBounds) {
    Item *item = itemArgument(c, dragArgument(c));
    if (!item) return;
    GuestAddr in = c.args.ptr();
    for (uint32_t i = 0; i < 4 && in; i++) item->bounds[i] = c.mem.read<int16_t>(in + 2 * i);
    c.ret(0);
}
B32_THUNK(_GetDragAttributes) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, drag->attributes);
    c.ret(0);
}
B32_THUNK(_GetDragMouse) {  // OSErr GetDragMouse(DragRef, Point *mouse, Point *pinned)
    Drag *drag = dragArgument(c);
    if (!drag) return;
    const NSPoint at = drag == fileDrag ? drag->pinned : dragPointer();
    putPoint(c, c.args.ptr(), at);
    putPoint(c, c.args.ptr(), drag->pinned);
    c.ret(0);
}
B32_THUNK(_SetDragMouse) { c.ret(0); }
B32_THUNK(_GetDragOrigin) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    putPoint(c, c.args.ptr(), drag->origin);
    c.ret(0);
}
B32_THUNK(_GetDragModifiers) {  // OSErr GetDragModifiers(DragRef, SInt16 *now, SInt16 *mouseDown, SInt16 *mouseUp)
    if (!dragArgument(c)) return;
    for (int i = 0; i < 3; i++)
        if (GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, int16_t(dragModifiers()));
    c.ret(0);
}
B32_THUNK(_GetDragAllowableActions) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, drag->allowed);
    c.ret(0);
}
B32_THUNK(_SetDragAllowableActions) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    drag->allowed = c.args.u32();
    c.ret(0);
}
B32_THUNK(_GetDragDropAction) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, drag->action);
    c.ret(0);
}
B32_THUNK(_SetDragDropAction) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    drag->action = c.args.u32();
    c.ret(0);
}
// OSErr GetDropLocation(DragRef, AEDesc *): a null descriptor, as no Finder folder takes a program's drag here.
B32_THUNK(_GetDropLocation) {
    if (!dragArgument(c)) return;
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 'null'), c.mem.write<uint32_t>(out + 4, 0);
    c.ret(0);
}
B32_THUNK(_SetDropLocation) { c.ret(0); }
B32_THUNK(_GetStandardDropLocation) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, drag->place);
    c.ret(0);
}
B32_THUNK(_SetStandardDropLocation) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    drag->place = c.args.u32();
    c.ret(0);
}
// OSStatus NewDragWithPasteboard(PasteboardRef, DragRef *), OSStatus GetDragPasteboard(DragRef, PasteboardRef *): the board is the
// drag's, not a copy to release.
B32_THUNK(_NewDragWithPasteboard) {
    id board = c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (![board isKindOfClass:B32Pasteboard.class]) return c.ret(uint32_t(-50));
    Drag *drag = makeDrag(c.rt);
    [drag->board release];
    drag->board = [board retain];
    drag->attributes = kInsideApplication;
    if (out) c.mem.write<uint32_t>(out, drag->handle);
    c.ret(0);
}
B32_THUNK(_GetDragPasteboard) {
    Drag *drag = dragArgument(c);
    if (!drag) return;
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest(drag->board));
    c.ret(0);
}
