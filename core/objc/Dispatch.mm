// Message dispatch across the bridge.
//
// Guest -> guest: objc_msgSend finds the IMP in the guest class chain and
// jumps to it with the caller's registers untouched (a tail call).
// Guest -> host: the first host ancestor's method encoding drives argument
// conversion, and libffi makes the call.
// Host -> guest: guest methods are installed on shadow classes as libffi
// closures that convert the arguments back and run the guest IMP.

#if defined(B32_GUEST_I386)
#include "core/arch/i386/X86Cpu.h"
#endif
#include "Bridge.h"
#include "Blocks.h"
#include "Dispatch.h"

#include "core/Log.h"
#include "core/mem/Layout.h"
#include "core/Runtime.h"
#if defined(B32_GUEST_PPC) || defined(B32_GUEST_MAC)
#include "core/appkit/Carbon.h"
#include "core/thunks/CTable.h"
#import <Foundation/Foundation.h>
#include <mach/message.h>
#include <objc/message.h>
#include <pthread.h>
#include <cstring>
// The AppKit shell's onMainThread (carbon_ui.mm) replaces this; a build without the shell runs the work here.
__attribute__((weak)) void b32::appkit::onMainThread(void (^work)(void)) { work(); }
namespace {
// Without a message to the class: the old root class Object answers none, and PyObjC adds a category to it (Mnemosyne).
bool inheritsFrom(Class cls, Class ancestor) {
    for (; cls; cls = class_getSuperclass(cls))
        if (cls == ancestor) return true;
    return false;
}
// A window's or view's method called from a thread of the guest's own runs on the main thread, which today's AppKit
// insists on and Mac OS X 10.4's didn't: Allegro 4 makes, sizes and shows its window from its game thread while the
// main thread waits for that thread's mutex (Pyjamarama). The main thread does the work there (postMainThreadWork,
// run while it waits for a guest mutex or semaphore). PowerPC guests always; i386 ones when asked (below). Classes looked up by name, as the build without the AppKit shell doesn't link AppKit.
// Set once AppKit has refused a call from a guest thread ("...should only be ... on the main thread"): the rule
// below then holds for the rest of the run without B32_MAIN_THREAD_WINDOWS (StepMania loads its nib from its game
// thread, Bitworld sizes its window from its Lua thread).
std::atomic<bool> mainThreadAfterRefusal{false};
bool refusedOffMainThread(id thrown) {
    if (pthread_main_np() || ![thrown isKindOfClass:[NSException class]]) return false;
    NSException *e = thrown;
    bool refused = [e.name isEqualToString:NSInternalInconsistencyException] &&
                   [e.reason rangeOfString:@"main thread" options:NSCaseInsensitiveSearch].location != NSNotFound;
    return refused;
}
// By its class alone, with no message: a program's -isKindOfClass: would come back here (iClip).
[[maybe_unused]] bool isOfClass(id host, Class cls) {
    for (Class k = object_getClass(host); k && cls; k = class_getSuperclass(k))
        if (k == cls) return true;
    return false;
}
// An NSProxy sends on every message, -isKindOfClass: too, so the overrides' conditions are not asked of one: Xee's coroutines are proxies
// that start at the first message forwarded, and each question started one again.
bool isProxy(id host) {
    static Class proxy = objc_getClass("NSProxy");
    return isOfClass(host, proxy);
}
// Made again on the main thread, a window's geometry call finds the frame already at the size asked for and does
// nothing, and the window goes on showing its old size: its frame is set a point smaller there and back, which lays
// the window out again.
void relayoutAfterRefusal(id recv) {
    static Class windowClass = objc_getClass("NSWindow");
    if (!windowClass || object_isClass(recv) || !isOfClass(recv, windowClass)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSRect frame = reinterpret_cast<NSRect (*)(id, SEL)>(objc_msgSend)(recv, sel_registerName("frame"));
        NSRect smaller = frame;
        smaller.size.height -= 1;
        auto setFrame = reinterpret_cast<void (*)(id, SEL, NSRect, BOOL)>(objc_msgSend);
        setFrame(recv, sel_registerName("setFrame:display:"), smaller, NO);
        setFrame(recv, sel_registerName("setFrame:display:"), frame, YES);
    });
}
bool hostCallOnMainThread(id recv, const char *name) {
    // NSApplication's event queue, which today's AppKit serves only on the main thread ("nextEventMatchingMask should
    // only be called from the Main Thread!"): Mark of the Ninja reads its events from its game thread, and got none.
    static Class applicationClass = objc_getClass("NSApplication");
    if (!pthread_main_np() && applicationClass && !object_isClass(recv) && isOfClass(recv, applicationClass) &&
        (!strcmp(name, "nextEventMatchingMask:untilDate:inMode:dequeue:") || !strcmp(name, "sendEvent:") ||
         !strcmp(name, "discardEventsMatchingMask:beforeEvent:") || !strcmp(name, "postEvent:atStart:")))
        return true;
    // An alert, which today's AppKit refuses on another thread with an exception (arRsync's at the end of a sync).
    static Class alertClass = objc_getClass("NSAlert");
    if (!pthread_main_np() && alertClass && !object_isClass(recv) && isOfClass(recv, alertClass) &&
        (!strcmp(name, "runModal") || !strncmp(name, "beginSheetModalForWindow:", 25)))
        return true;
#if !defined(B32_GUEST_PPC)
    // An i386 program only with B32_MAIN_THREAD_WINDOWS=1 (Penny Arcade Adventures sizes its window from another
    // thread, which today's AppKit stops with an exception), until the i386 games that run are checked with it on.
    // Allegro 4's Mac driver too (its exports looked for once, when a window or view is first called on): its window
    // calls from the game thread ("-[NSWindow center]") wait there for ever rather than throw (OpenSonic).
    static const bool wanted = getenv("B32_MAIN_THREAD_WINDOWS") != nullptr;
    static const bool allegro = [] {
        b32::Runtime &rt = b32::objc::Bridge::shared()->runtime();
        return rt.guestExports("_osx_bootstrap_ok") || rt.guestExports("_osx_event_mutex");
    }();
    // A control always. AppKit lays a list out again as the thread ends, off the main thread, and stops the program with no call left to
    // make again (ImageShow reloads its list of pictures from the thread that finds them). A button changed by another thread while
    // the main one laid it out crashed there (RealPlayer Converter, as a conversion starts).
    static Class controlClass = objc_getClass("NSControl");
    // ImageKit's browser always. A change from another thread is drawn there as the thread ends, with the OpenGL context locked and a wait
    // for the main thread, which waits for that lock (uPhoto to Movier sets the background from its thread).
    if (!wanted && !allegro && !mainThreadAfterRefusal.load()) {
        if (pthread_main_np() || object_isClass(recv)) return false;
        static std::atomic<Class> browserClass{Nil};
        if (!browserClass.load()) browserClass = objc_getClass("IKImageBrowserView");
        return (controlClass && isOfClass(recv, controlClass)) || isOfClass(recv, browserClass.load());
    }
#endif
    static Class windowClass = objc_getClass("NSWindow"), viewClass = objc_getClass("NSView");
    return !pthread_main_np() && windowClass && !object_isClass(recv) &&
           (isOfClass(recv, windowClass) || isOfClass(recv, viewClass));
}
// Runs work there, an exception it throws thrown again on this thread.
void onMainThreadRethrowing(void (^work)(void)) {
    __block id caught = nil;
    b32::appkit::onMainThread(^{
        @try {
            work();
        } @catch (id thrown) {
            caught = [thrown retain];
        }
    });
    if (caught) @throw [caught autorelease];
}
}  // namespace
#endif

#include <unordered_set>
#include <pthread.h>

#include <atomic>
#include <cstring>
#include <mutex>
#include <map>
#include <set>

#import <Foundation/Foundation.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <cctype>
#include <string>
#include <string_view>

using namespace b32;
using namespace b32::objc;

namespace {

uint32_t wordsFor(uint32_t bytes) { return (bytes + 3) / 4; }

// A guest subclass of a host class can read its superclass's ivars directly, at their 32-bit offsets
// in its own guest memory, where nothing keeps them. The ones known to be read are copied there from
// the host object whenever the guest gets control of it: when the host calls one of its methods, and
// after each message the guest sends it.
//   NSTextStorage: _editedRange at 4, _editedDelta at 12, _flags at 16 { editedMask:8, :8,
//   disabled:16 }, the nesting of -beginEditing, which Xcode 3's text storages test.
//   NSView: _frame at 8 and _bounds at 24 (NSRects of floats), _superview at 40, _window at 48 (the 10.6 SDK's
//   layout): Apple's sample OpenGL view, as Clandestiny's MyOpenGLView has it, sizes itself in -reshape with
//   [self setFrame:[_superview frame]], which read nil and made it 0 x 0, its OpenGL drawing never seen.
//   _subviews at 44: XviD4PSP's split view counts them, and laid out none.
//   The rest by umo-workbench/tools/bridge32/super_ivars.py, which looks for such reads in every program of the
//   results table (29 have some). NSTableView: _delegate at 108, _dataSource at 112. NSWindow: _frame at 8,
//   _contentView at 24, _delegate at 28. NSApplication: _running at 50, a short. NSButtonCell: _normalImage at 60.
//   NSDocument: _printInfo at 20.
// Whether `host` (the guest object `guest`) has host ivars to mirror. Asked while it's surely alive.
bool mirrorsHostIvars([[maybe_unused]] Bridge &bridge, [[maybe_unused]] id host, [[maybe_unused]] GuestAddr guest) {
#if defined(B32_GUEST_MAC)
    static Class textStorage = objc_getClass("NSTextStorage"), view = objc_getClass("NSView"), window = objc_getClass("NSWindow"),
                 application = objc_getClass("NSApplication"), buttonCell = objc_getClass("NSButtonCell"), document = objc_getClass("NSDocument");
    if (!host || !guest || object_isClass(host)) return false;
    const uint32_t needs = isOfClass(host, textStorage) ? 20 : isOfClass(host, view) ? 52 : isOfClass(host, window) ? 32 : isOfClass(host, application) ? 52
                           : isOfClass(host, buttonCell) ? 64 : isOfClass(host, document) ? 24 : 0;
    if (!needs) return false;
    ClassInfo *cls = bridge.classOf(guest);
    return cls && cls->isGuest && cls->instanceSize >= needs;
#else
    return false;
#endif
}
void mirrorHostIvars([[maybe_unused]] Bridge &bridge, [[maybe_unused]] id host, [[maybe_unused]] GuestAddr guest) {
#if defined(B32_GUEST_MAC)
    // NSTextStorage's own accessors, not the guest's overrides of them (which would come back here).
    static thread_local bool mirroring = false;
    if (mirroring) return;
    mirroring = true;
    static Class view = objc_getClass("NSView");
    if (isOfClass(host, view)) {
        auto own = [](const char *name) { return method_getImplementation(class_getInstanceMethod(view, sel_registerName(name))); };
        static IMP frame = own("frame"), bounds = own("bounds"), superview = own("superview"), window = own("window");
        GuestMemory &mem = bridge.runtime().mem();
        auto rect = [&](IMP get, const char *name, GuestAddr at) {
            NSRect r = reinterpret_cast<NSRect (*)(id, SEL)>(get)(host, sel_registerName(name));
            mem.write<float>(at, float(r.origin.x));
            mem.write<float>(at + 4, float(r.origin.y));
            mem.write<float>(at + 8, float(r.size.width));
            mem.write<float>(at + 12, float(r.size.height));
        };
        rect(frame, "frame", guest + 8);
        rect(bounds, "bounds", guest + 24);
        id above = reinterpret_cast<id (*)(id, SEL)>(superview)(host, sel_registerName("superview"));
        id in = reinterpret_cast<id (*)(id, SEL)>(window)(host, sel_registerName("window"));
        mem.write<uint32_t>(guest + 40, above ? bridge.toGuest(above) : 0);
        mem.write<uint32_t>(guest + 48, in ? bridge.toGuest(in) : 0);
        // One array for the life of the view, as AppKit's was, which keeps no reference to the views.
        static char kSubviews;
        static IMP subviews = own("subviews");
        NSArray *now = reinterpret_cast<id (*)(id, SEL)>(subviews)(host, sel_registerName("subviews"));
        auto kept = (CFMutableArrayRef)objc_getAssociatedObject(host, &kSubviews);
        const CFIndex count = CFIndex(now.count);
        if (!kept && count) {
            kept = CFArrayCreateMutable(nullptr, 0, nullptr);
            objc_setAssociatedObject(host, &kSubviews, (id)kept, OBJC_ASSOCIATION_RETAIN);
            CFRelease(kept);
        }
        if (kept) {
            bool same = CFArrayGetCount(kept) == count;
            for (CFIndex i = 0; same && i < count; i++) same = CFArrayGetValueAtIndex(kept, i) == (const void *)now[NSUInteger(i)];
            if (!same) {
                CFArrayRemoveAllValues(kept);
                for (id one in now) CFArrayAppendValue(kept, one);
            }
        }
        mem.write<uint32_t>(guest + 44, kept ? bridge.toGuest((id)kept) : 0);
        static Class table = objc_getClass("NSTableView");
        if (isOfClass(host, table) && bridge.classOf(guest)->instanceSize >= 116) {
            static IMP delegate = method_getImplementation(class_getInstanceMethod(table, sel_registerName("delegate"))),
                       source = method_getImplementation(class_getInstanceMethod(table, sel_registerName("dataSource")));
            id one = reinterpret_cast<id (*)(id, SEL)>(delegate)(host, sel_registerName("delegate"));
            id other = reinterpret_cast<id (*)(id, SEL)>(source)(host, sel_registerName("dataSource"));
            mem.write<uint32_t>(guest + 108, one ? bridge.toGuest(one) : 0);
            mem.write<uint32_t>(guest + 112, other ? bridge.toGuest(other) : 0);
        }
        mirroring = false;
        return;
    }
    static Class windowClass = objc_getClass("NSWindow"), application = objc_getClass("NSApplication"), buttonCell = objc_getClass("NSButtonCell"),
                 document = objc_getClass("NSDocument");
    auto objectOf = [&](Class cls, const char *name, GuestAddr at) {
        SEL sel = sel_registerName(name);
        id value = reinterpret_cast<id (*)(id, SEL)>(method_getImplementation(class_getInstanceMethod(cls, sel)))(host, sel);
        bridge.runtime().mem().write<uint32_t>(at, value ? bridge.toGuest(value) : 0);
    };
    if (isOfClass(host, windowClass)) {
        GuestMemory &mem = bridge.runtime().mem();
        SEL sel = sel_registerName("frame");
        static IMP frame = method_getImplementation(class_getInstanceMethod(windowClass, sel));
        const NSRect r = reinterpret_cast<NSRect (*)(id, SEL)>(frame)(host, sel);
        const float parts[4] = {float(r.origin.x), float(r.origin.y), float(r.size.width), float(r.size.height)};
        for (uint32_t i = 0; i < 4; i++) mem.write<float>(guest + 8 + i * 4, parts[i]);
        objectOf(windowClass, "contentView", guest + 24);
        objectOf(windowClass, "delegate", guest + 28);
    } else if (isOfClass(host, application)) {
        SEL sel = sel_registerName("isRunning");
        static IMP running = method_getImplementation(class_getInstanceMethod(application, sel));
        bridge.runtime().mem().write<uint16_t>(guest + 50, reinterpret_cast<BOOL (*)(id, SEL)>(running)(host, sel) ? 1 : 0);
    } else if (isOfClass(host, buttonCell)) {
        objectOf(buttonCell, "image", guest + 60);
    } else if (isOfClass(host, document)) {
        objectOf(document, "printInfo", guest + 20);
    }
    static Class storageClass = objc_getClass("NSTextStorage");
    if (!isOfClass(host, storageClass)) {
        mirroring = false;
        return;
    }
    static Class textStorage = objc_getClass("NSTextStorage");
    auto own = [](const char *name) { return method_getImplementation(class_getInstanceMethod(textStorage, sel_registerName(name))); };
    static IMP editedRange = own("editedRange"), changeInLength = own("changeInLength"), editedMask = own("editedMask"),
               isEditing = own("_isEditing");
    NSRange edited = reinterpret_cast<NSRange (*)(id, SEL)>(editedRange)(host, sel_registerName("editedRange"));
    NSInteger delta = reinterpret_cast<NSInteger (*)(id, SEL)>(changeInLength)(host, sel_registerName("changeInLength"));
    NSUInteger mask = reinterpret_cast<NSUInteger (*)(id, SEL)>(editedMask)(host, sel_registerName("editedMask"));
    bool editing = isEditing && reinterpret_cast<BOOL (*)(id, SEL)>(isEditing)(host, sel_registerName("_isEditing"));
    GuestMemory &mem = bridge.runtime().mem();
    mem.write<uint32_t>(guest + 4, edited.location == NSNotFound ? 0x7fffffff : uint32_t(edited.location));
    mem.write<uint32_t>(guest + 8, uint32_t(edited.length));
    mem.write<int32_t>(guest + 12, int32_t(delta));
    mem.write<uint8_t>(guest + 16, uint8_t(mask));
    mem.write<uint16_t>(guest + 18, editing ? 1 : 0);
    mirroring = false;
#endif
}
// Holds the object across a host call, then mirrors its ivars for the guest, if it has any to mirror.
// NSObject's -_isDeallocating, where the object has it.
bool isBeingDeallocated(id object) {
    static const SEL question = sel_registerName("_isDeallocating");
    static const IMP answer = class_getMethodImplementation([NSObject class], question);
    static const bool known = class_getInstanceMethod([NSObject class], question) != nullptr;
    if (!object || !known || object_isClass(object) || class_getMethodImplementation(object_getClass(object), question) != answer) return false;
    return reinterpret_cast<BOOL (*)(id, SEL)>(answer)(object, question);
}

struct HostIvarMirror {
    Bridge &bridge;
    id host;
    GuestAddr guest;
    HostIvarMirror(Bridge &bridge, id object, GuestAddr guest)
        : bridge(bridge), host(mirrorsHostIvars(bridge, object, guest) ? [object retain] : nil), guest(guest) {}
    ~HostIvarMirror() {
        if (!host) return;
        mirrorHostIvars(bridge, host, guest);
        [host release];
    }
};

// '^{__CFString=}' and friends: opaque CF-style struct pointers are objects.
// CGL's context and pixel format: the guest holds a handle for each (a context's record, CGLChoosePixelFormat's
// handle), and the host gets the object behind it (Quinn's +[CIContext contextWithCGLContext:pixelFormat:options:],
// whose context had been copied as the record's struct, its dispatch table of guest addresses read as a pointer).
// 1 for a context, 2 for a pixel format, 0 for neither.
int cglKind(const Type &t) {
    if (t.code != '^' || !t.pointee || !t.pointee->isStruct()) return 0;
    if (t.pointee->name == "_CGLContextObject") return 1;
    if (t.pointee->name == "_CGLPixelFormatObject") return 2;
    return 0;
}

bool isCFRef(const Type &t) {
    if (t.code != '^' || !t.pointee || !t.pointee->isStruct() || !t.pointee->fields.empty()) return false;
    const std::string &n = t.pointee->name;
    // CoreFoundation-style types from CF, CG, CoreText, Security, SystemConfiguration, CoreVideo, CoreMedia.
    for (const char *prefix : {"__CF", "CG", "__CG", "__CT", "__Sec", "__SC", "__CV", "opaqueCM"})
        if (n.rfind(prefix, 0) == 0) return true;
    return false;
}

// Pointers whose target bytes are identical in both ABIs pass straight
// through (zero copy into guest memory).
bool passesThrough(const Type &t) {
    if (t.code != '^') return true;
    const Type &p = *t.pointee;
    return p.code == 'v' || p.code == '?' || p.sameLayout();
}

struct Override {
    OverrideFn fn;
    OverrideCondition when;
    bool overGuestCategories;
};

std::unordered_multimap<std::string, Override> &overrides() {
    static std::unordered_multimap<std::string, Override> table;
    return table;
}

// Whether an override takes the place of a guest category's method for this receiver.
bool overridesGuestCategory(const char *name, id receiver) {
    for (auto [it, end] = overrides().equal_range(name); it != end; ++it)
        if (it->second.overGuestCategories && (!it->second.when || (!isProxy(receiver) && it->second.when(receiver)))) return true;
    return false;
}

}  // namespace

namespace {
std::unordered_set<OverrideFn> &superAccepting() {
    static std::unordered_set<OverrideFn> fns;
    return fns;
}
}  // namespace
OverrideAcceptsSuper::OverrideAcceptsSuper(OverrideFn fn) { superAccepting().insert(fn); }
bool b32::objc::overrideAcceptsSuper(OverrideFn fn) { return superAccepting().count(fn) != 0; }

OverrideRegistry::OverrideRegistry(std::initializer_list<const char *> selectors, OverrideFn fn,
                                   OverrideCondition when, bool overGuestCategories) {
    for (const char *s : selectors) overrides().emplace(s, Override{fn, when, overGuestCategories});
}

// --- host call descriptions ---------------------------------------------------

namespace b32::appkit {
bool isNavDialog(uint32_t handle);  // carbon_files.mm
}
__attribute__((weak)) bool b32::appkit::isNavDialog(uint32_t) { return false; }
namespace b32::objc {

int guestTerminateDepth = 0;
thread_local id controlBeingSetUp = nil;
thread_local int guestDrawDepth = 0;

struct HostCall {
    Signature sig;
    ffi_cif cif;
    std::vector<ffi_type *> argTypes;
};

// Whether a selector keyword names a value that is a double in the 32-bit
// SDK too (NSTimeInterval, dates, CLLocation values, doubleValue...) rather
// than a CGFloat, which is a float there.
static bool namesDouble(std::string_view keyword) {
    static const char *const kDoubleWords[] = {"duration", "delay", "interval", "time",     "date",
                                               "double",   "latitude", "longitude", "degrees", "distance",
                                               "accuracy", "altitude", "speed",    "course",  "heading",
                                               "seconds",  "samplerate", "latency"};
    std::string lower(keyword);
    for (char &ch : lower) ch = char(std::tolower(ch));
    for (const char *word : kDoubleWords)
        if (lower.find(word) != std::string::npos) return true;
    return false;
}

#if defined(B32_GUEST_MAC)
// The 10.6 frameworks' methods with doubles or CGFloats, which the name of -setMaxValue: or -incrementBy: does not tell apart: Vox gave its
// volume slider a range of 1.0, and it was read as a float, 0.
static const char *shapeOfDoubles(const char *selName) {
    static const std::unordered_map<std::string_view, const char *> table = {
#include "core/objc/double_methods.inc"
    };
    auto found = table.find(selName);
    return found == table.end() ? nullptr : found->second;
}
#endif

// The host encodes CGFloat as 'd' like double. Arguments and results that
// the selector doesn't name as a double are CGFloats: a float in the guest.
static void markCGFloats(Signature &sig, const char *selName) {
    std::string_view name(selName);
#if defined(B32_GUEST_MAC)
    if (const char *shape = shapeOfDoubles(selName); shape && std::strlen(shape) == sig.args.size() - 1) {
        if (sig.ret.code == 'd') sig.ret.cgfloat = shape[0] != 'd';
        for (size_t i = 2; i < sig.args.size(); i++) {
            Type &arg = sig.args[i];
            if (arg.code == 'd') arg.cgfloat = shape[i - 1] != 'd';
            if (arg.code == '^' && arg.pointee && arg.pointee->code == 'd') arg.pointee->cgfloat = true;
        }
        return;
    }
#endif
    if (sig.ret.code == 'd' && !namesDouble(name)) sig.ret.cgfloat = true;
    // NSAffineTransformStruct is six CGFloats, which the host encodes as an anonymous struct ({?=dddddd}) that its
    // name can't mark. Read as six doubles, -setTransformStruct: took its translation from past the guest's 24 bytes,
    // and every castle path Ballerburg turned with it came back millions of points away (16 December 2026).
    if (name == "transformStruct" || name == "setTransformStruct:") {
        Type &value = name == "transformStruct" ? sig.ret : sig.args[sig.args.size() - 1];
        if (value.isStruct())
            for (auto &f : value.fields)
                if (f.code == 'd') f.cgfloat = true;
    }
    size_t start = 0;
    for (size_t i = 2; i < sig.args.size(); i++) {
        size_t colon = name.find(':', start);
        std::string_view keyword = name.substr(start, colon == std::string_view::npos ? std::string_view::npos : colon - start);
        if (sig.args[i].code == 'd' && !namesDouble(keyword)) sig.args[i].cgfloat = true;
        // CGFloat out-parameters (-getWhite:alpha:, -getRed:green:blue:alpha:):
        // the guest's variable is a float, and a double written back would
        // run over what's next to it.
        Type *pointee = sig.args[i].code == '^' ? sig.args[i].pointee.get() : nullptr;
        if (pointee && pointee->code == 'd' && !namesDouble(keyword)) pointee->cgfloat = true;
        if (colon == std::string_view::npos) break;
        start = colon + 1;
    }
}

// Marks which host doubles are CGFloats from the guest's own encoding of the
// same method, where 'f' is a CGFloat and 'd' a real double.
static void markCGFloatsFromGuest(Signature &sig, const std::string &guestTypes) {
    Signature guest = parseSignature(guestTypes.c_str());
    if (sig.ret.code == 'd') sig.ret.cgfloat = guest.ret.code == 'f';
    for (size_t i = 0; i < sig.args.size() && i < guest.args.size(); i++) {
        if (sig.args[i].code == 'd') sig.args[i].cgfloat = guest.args[i].code == 'f';
        Type *pointee = sig.args[i].code == '^' ? sig.args[i].pointee.get() : nullptr;
        const Type *guestPointee = guest.args[i].code == '^' ? guest.args[i].pointee.get() : nullptr;
        if (pointee && pointee->code == 'd') pointee->cgfloat = guestPointee && guestPointee->code == 'f';
    }
}

HostCall &hostCall(const std::string &types, const char *selName, const std::string *guestTypes) {
    static std::recursive_mutex lock;
    static std::unordered_map<std::string, std::unique_ptr<HostCall>> cache;
    // Selectors that take or return long long or int64_t (encodeInt64:forKey:):
    // the only 'q's that stay 64-bit until the signature database exists.
    // And Foundation's that are unsigned long long on i386 too, whose 'Q' the name doesn't show: Adobe AIR sizes
    // its application descriptor with -seekToEndOfFile, and with half of it lost read nothing ("Application
    // descriptor could not be found").
    static const std::unordered_set<std::string> wideSelectors = {
        "seekToEndOfFile", "offsetInFile", "seekToFileOffset:", "truncateFileAtOffset:", "fileSize", "physicalMemory",
        "expectedContentLength", "expectedResourceDataSize",
#if defined(B32_GUEST_MAC)
        // The rest of the 10.6 headers' with an unsigned long long or uint64_t: NSEventMask and NSTextCheckingTypes are ones. A monitor's
        // handler was read from the mask's upper half, 0, and the first event it was for ended Annotation Transcriber.
        "addLocalMonitorForEventsMatchingMask:handler:", "addGlobalMonitorForEventsMatchingMask:handler:", "uniqueID",
        "initWithMantissa:exponent:isNegative:", "decimalNumberWithMantissa:exponent:isNegative:", "resultType", "enabledTextCheckingTypes",
        "setEnabledTextCheckingTypes:", "checkTextInRange:types:options:", "estimateLength", "estimateLengthOfTrack:",
        "calculateSizeOfFile:fork:estimating:",
        // The later headers' (umo-workbench/reference/wide64.py lists them from today's). XviD4PSP's NSActivityOptions had its reason read from the upper half.
        // NSEventMask in the methods that took an NSUInteger until the 10.12 headers is left at 32 bits.
        "beginActivityWithOptions:reason:", "performActivityWithOptions:reason:usingBlock:", "backingAlignedRect:options:",
        "progressWithTotalUnitCount:", "progressWithTotalUnitCount:parent:pendingUnitCount:", "discreteProgressWithTotalUnitCount:", "totalUnitCount",
        "setTotalUnitCount:", "completedUnitCount", "setCompletedUnitCount:", "becomeCurrentWithPendingUnitCount:", "addChild:withPendingUnitCount:",
        "performAsCurrentWithPendingUnitCount:usingBlock:", "stringFromByteCount:", "stringFromByteCount:countStyle:", "countOfBytesReceived", "countOfBytesSent",
        "countOfBytesExpectedToReceive", "countOfBytesExpectedToSend", "checkingTypes", "dataDetectorWithTypes:error:", "initWithTypes:error:",
        "seekToOffset:error:", "truncateAtOffset:error:", "initWithObjectID:withValues:version:", "updateWithValues:version:", "itemTimeForMachAbsoluteTime:",
        "stepInDecodeOrderByCount:", "stepInPresentationOrderByCount:", "fileLengthLimit", "setFileLengthLimit:", "estimatedOutputFileLength", "maxRecordedFileSize",
        "setMaxRecordedFileSize:", "minFreeDiskSpaceLimit", "setMinFreeDiskSpaceLimit:", "recordedFileSize", "totalSampleDataLength", "numberOfBytesTransferred",
#endif
    };
    // With an NSInteger among their arguments: only the unsigned ones are 64 bits.
    static const std::unordered_set<std::string> wideUnsigned = {
#if defined(B32_GUEST_MAC)
        "checkString:range:types:options:inSpellDocumentWithTag:orthography:wordCount:", "handleTextCheckingResults:forRange:types:options:orthography:wordCount:",
        "requestCheckingOfString:range:types:options:inSpellDocumentWithTag:completionHandler:",
        "requestCandidatesForSelectedRange:inString:types:options:inSpellDocumentWithTag:completionHandler:",
#endif
    };
    const bool onlyUnsigned = wideUnsigned.count(selName) != 0;
    // "ongLong" finds -longLongValue as well as -numberWithLongLong: (SimplyBurns' file sizes).
    bool wide = std::strstr(selName, "ongLong") != nullptr || std::strstr(selName, "Int64") != nullptr ||
                wideSelectors.count(selName) || onlyUnsigned;
    // Methods that answer a CF object as a plain pointer (NSFont's -ctFontRef: a CTFontRef as const void *).
    bool cfPointer = false;
    for (const char *name : {"ctFontRef", "_ctFontRef"}) cfPointer = cfPointer || std::strcmp(selName, name) == 0;
    std::string key = (onlyUnsigned ? "U" : wide ? "W" : "N") + std::string(cfPointer ? "C" : "") + types;
    // Which doubles are CGFloats depends on the guest's encoding, or else the selector.
    if (types.find('d') != std::string::npos) key += guestTypes ? "|" + *guestTypes : std::string("/") + selName;
    std::lock_guard guard(lock);
    if (auto it = cache.find(key); it != cache.end()) return *it->second;

    auto call = std::make_unique<HostCall>();
    call->sig = parseSignature(types.c_str());
    if (guestTypes) markCGFloatsFromGuest(call->sig, *guestTypes);
    else markCGFloats(call->sig, selName);
    auto markWide = [&](Type &t) {
        if (wide && ((t.code == 'q' && !onlyUnsigned) || t.code == 'Q')) t.wide = true;
    };
    markWide(call->sig.ret);
    for (auto &a : call->sig.args) {
        markWide(a);
        a.code = isCFRef(a) ? '@' : a.code;
    }
    if (isCFRef(call->sig.ret) || (cfPointer && call->sig.ret.code == '^')) call->sig.ret.code = '@';
    // A C++ class with no fields the compiler could describe, "{?=}": nothing to hand over (YoWindow Weather).
    if (call->sig.ret.code == '{' && call->sig.ret.fields.empty()) call->sig.ret = parseSignature("v8@0:4").ret;
    for (const auto &a : call->sig.args) call->argTypes.push_back(ffiType(a));
    if (ffi_prep_cif(&call->cif, FFI_DEFAULT_ABI, unsigned(call->argTypes.size()), ffiType(call->sig.ret),
                     call->argTypes.data()) != FFI_OK)
        fatal("libffi rejected the signature %s", types.c_str());
    return *cache.emplace(key, std::move(call)).first->second;
}

}  // namespace b32::objc

// --- guest -> host --------------------------------------------------------------

namespace {
// The guest encoding of the method behind a trampoline IMP, or null.
const std::string *trampolineGuestTypes(IMP imp);
// The guest IMP behind a trampoline IMP, or 0.
GuestAddr trampolineGuestImp(IMP imp);
}  // namespace

void Bridge::returnToGuest(Call &c, const Type &r, const uint8_t *guest, GuestAddr retPtr) {
    uint32_t size = r.guestSize();
    switch (guestReturnClass(r)) {
    case ReturnClass::Memory:
        if (retPtr) c.mem.copyIn(retPtr, guest, size);
        c.cpu.popStructPointer();
        return;
    case ReturnClass::Floating:
        if (size == 4)
            c.cpu.setFloatResult(gload<float>(guest));
        else
            c.cpu.setDoubleResult(gload<double>(guest));
        return;
    case ReturnClass::Integer: break;
    }
    if (size > 4) {  // the first word in the first result register (setResult64's high half on PowerPC)
        uint32_t first = gload<uint32_t>(guest), second = gload<uint32_t>(guest + 4);
        c.cpu.setResult64(arch::kHighWordFirst ? uint64_t(first) << 32 | second : first | uint64_t(second) << 32);
        return;
    }
    uint32_t value;
    switch (r.code) {
    case 'c': value = uint32_t(int32_t(int8_t(guest[0]))); break;
    case 's': value = uint32_t(int32_t(gload<int16_t>(guest))); break;
    case 'C': case 'B': value = guest[0]; break;
    case 'S': value = gload<uint16_t>(guest); break;
    default: value = gload<uint32_t>(guest); break;
    }
    c.cpu.setResult(value);
}

void Bridge::resultFromGuest(Cpu &cpu, const Type &r, uint64_t words, uint8_t *guest) {
    if (guestReturnClass(r) != ReturnClass::Floating) {
        // The first result register's word, then the second's; a narrower scalar is the low end of the first.
        uint32_t first = uint32_t(words), second = uint32_t(words >> 32);
        switch (r.guestSize()) {
        case 1: guest[0] = uint8_t(first); break;
        case 2: gstore<uint16_t>(guest, uint16_t(first)); break;
        default:
            gstore<uint32_t>(guest, first);
            gstore<uint32_t>(guest + 4, second);
            break;
        }
        return;
    }
    bool isFloat = r.guestSize() == 4;
    double value = cpu.floatingResult(isFloat);
    if (isFloat)
        gstore<float>(guest, float(value));
    else
        gstore<double>(guest, value);
}

void Bridge::msgSend(Call &c, bool stret, SuperKind kind, bool fpret) {
    Cpu &cpu = c.cpu;
    GuestMemory &mem = rt_.mem();
    int selfArg = stret ? 1 : 0;  // a struct result pointer comes first
    GuestAddr first = cpu.arg(selfArg);
    GuestAddr sel = cpu.arg(selfArg + 1);

    GuestAddr receiver;
    ClassInfo *start;
    if (kind != SuperKind::None) {
        // struct objc_super { id receiver; Class class; }
        receiver = mem.read<uint32_t>(first);
        ClassInfo *cls = classInfo(mem.read<uint32_t>(first + 4));
        if (!cls) fatal("super send of %s with an unknown class", selName(sel));
        start = kind == SuperKind::Super2 ? cls->super : cls;
    } else {
        receiver = first;
        if (!receiver) {  // messages to nil return zero
            if (fpret)
                cpu.setDoubleResult(0);
            else
                cpu.setResult64(0);
            if (stret) cpu.popStructPointer();
            return;
        }
        if (collecting_) {  // see setCollecting
            static const GuestAddr retain = guestSel("retain"), release = guestSel("release"),
                                   autorelease = guestSel("autorelease");
            if (sel == retain || sel == autorelease) {
                cpu.setResult(receiver);
                return;
            }
            if (sel == release) return;
        }
        if (!mem.isMapped(receiver) || !mem.isMapped(receiver + 3)) {
            std::string frames;
            for (uint32_t ret : cpu.frameChain(8)) frames += " " + std::to_string(ret);
            fatal("-[%s] sent to unmapped 0x%08x (from 0x%08x; frames%s)", selName(sel), receiver, cpu.returnAddress(),
                  frames.c_str());
        }
        start = classOf(receiver);
        if (!start && guestProtocols_.count(receiver)) {
            // Protocols are objects that live forever: their memory
            // management does nothing, as the runtime's does; anything else
            // goes to the host's protocol of the same name.
            const char *name = selName(sel);
            if (!std::strcmp(name, "retain") || !std::strcmp(name, "autorelease") || !std::strcmp(name, "copy")) {
                cpu.setResult(receiver);
                return;
            }
            if (!std::strcmp(name, "release")) return;
            hostDispatch(c, receiver, sel, nullptr, stret);
            return;
        }
        if (blocks::isGuestStackBlock(*this, receiver) || isConstantString(receiver)) {
            // As on iOS, -retain, -release and -autorelease do nothing to a
            // stack block or a constant string. Converting a stack block would
            // make a new autoreleased host block for each message, and a
            // -release would free that one while its pool still holds it; a
            // constant's host string is kept at +1 and a stray -release (which
            // apps get away with on iOS) would free it.
            const char *name = selName(sel);
            if (!std::strcmp(name, "retain") || !std::strcmp(name, "autorelease") || !std::strcmp(name, "release")) {
                cpu.setResult(receiver);
                return;
            }
        }
        if (!start && (blocks::isGuestBlock(*this, receiver) || isAlias(receiver))) {
            // Blocks answer copy, retain, release... as their host blocks, and
            // framework globals (&_dispatch_main_q) as the host objects they stand for.
            hostDispatch(c, receiver, sel, nullptr, stret);
            return;
        }
        // A Navigation Services dialog, which was an open or save panel inside from 10.5: a message about its look is left without effect (Beyond Compare's
        // -setTreatsFilePackagesAsDirectories:).
        if (!start && b32::appkit::isNavDialog(receiver)) {
            log("-%s to the Navigation dialog 0x%08x: no effect", selName(sel), receiver);
            cpu.setResult(0);
            return;
        }
        if (!start) {
            GuestAddr isa = mem.isMapped(receiver) ? mem.read<uint32_t>(receiver) : 0;
            ClassInfo *asClass = classInfo(receiver);
            fatal("-%s sent to 0x%08x, which is not an object (isa 0x%08x; as a class: %s; from 0x%08x)", selName(sel),
                  receiver, isa, asClass ? asClass->name.c_str() : "unknown", cpu.returnAddress());
        }
        if (!start->initialized && start->isGuest) ensureInitialized(start);
    }

#if defined(B32_GUEST_MAC)
    // Cocoa bindings depend on a setter passing through the NSKVONotifying_
    // subclass the host made for an observed object, and a guest-to-guest
    // send would skip it: such objects go by way of the host, which ends up
    // at the guest method through its trampoline.
    if (kind == SuperKind::None && start->isGuest && !start->isMeta && start->host && hostClassChanged(receiver, start)) {
        hostDispatch(c, receiver, sel, nullptr, stret);
        return;
    }
#endif
    ClassInfo *info = start;
    for (; info && info->isGuest; info = info->super) {
        auto it = info->methods.find(sel);
        if (it == info->methods.end()) continue;
        // B32_TRACE_GUEST_SENDS=1 logs every send that lands on a guest method; any other value, those whose
        // selector contains it (Fortress Under Siege's startAnimation, 6 December 2026).
        static const char *traceGuest = getenv("B32_TRACE_GUEST_SENDS");
        if (traceGuest && (!std::strcmp(traceGuest, "1") || std::strstr(selName(sel), traceGuest)))
            log("guest -> guest %c[%s %s]%s (receiver 0x%08x, from 0x%08x)", info->isMeta ? '+' : '-', info->name.c_str(),
                selName(sel), kind != SuperKind::None ? " (super)" : "", receiver, cpu.returnAddress());
        if (kind != SuperKind::None) cpu.setArg(selfArg, receiver);
        cpu.jump(it->second.imp);
        return;
    }
    if (!info) fatal("guest class %s has no host ancestor for -%s", start->name.c_str(), selName(sel));
#if defined(B32_GUEST_MAC) && defined(B32_GUEST_I386)
    // An NSProxy subclass with the old runtime's -forward:: (its selector and the frame of arguments), for a message it has no method for:
    // called in place. Its -forwardInvocation: would run under a host frame, and Xee's coroutines switch stacks in there.
    if (kind == SuperKind::None && start->isGuest && !start->isMeta && !stret && start->host && isProxy((id)start->host)) {
        static const GuestAddr forward = guestSel("forward::");
        SEL hostSel = sel_registerName(selName(sel));
        if (!class_respondsToSelector(start->host, hostSel))
            for (ClassInfo *k = start; k && k->isGuest; k = k->super)
                if (auto it = k->methods.find(forward); it != k->methods.end())
                    return static_cast<X86Cpu &>(cpu).callInPlace(it->second.imp, {receiver, forward, sel, cpu.sp() + 4},
                                                                  rt_.thunks().stubFor("_b32_calledInPlace"));
    }
#endif
    // Ordinary sends to guest-class instances also land here when no guest
    // method matched; the shadow class has nothing else of its own, so a
    // plain host send finds the inherited host method.
    hostDispatch(c, receiver, sel, kind != SuperKind::None ? info : nullptr, stret);
}

namespace {
// A word as a float, for the send trace.
std::string floatText(uint32_t w) {
    float f;
    std::memcpy(&f, &w, 4);
    char text[32];
    std::snprintf(text, sizeof text, "%g", f);
    return text;
}
}  // namespace

namespace {
// What a send to a host class came to, for the next one of the same selector: its name, whether an override is
// registered for it, the guest method behind the class's method when there is one, and the prepared call. Used only
// while the runtime gives the same implementation, so a method added, exchanged or observed since is seen. A guest class
// is made with one method list per method, and class_getInstanceMethod went through them all for every send to an
// object the host observes: DOSBox's loop in Boxer (Nam) sends its observed emulator about 18 messages a turn, and the
// search was a tenth of the program's time.
struct SendPlan {
    Class cls = nil;
    GuestAddr sel = 0;
    const char *name = nullptr;
    SEL hsel = nullptr;
    IMP imp = nullptr;
    bool overridden = false;
    GuestAddr guestImp = 0;
    HostCall *call = nullptr;
    std::string types;
    // The selector's overrides (the table is complete before the guest starts), and whether one is for a guest category's method.
    using Overrides = std::pair<std::unordered_multimap<std::string, Override>::iterator, std::unordered_multimap<std::string, Override>::iterator>;
    Overrides range;
    bool overCategories = false;
};
SendPlan *sendPlan(Bridge &bridge, Class cls, GuestAddr sel) {
    static thread_local std::vector<SendPlan> plans(1024);
    SendPlan &plan = plans[((uintptr_t(cls) >> 4) ^ (sel >> 2) ^ (sel >> 12)) & 1023];
    if (plan.cls == cls && plan.sel == sel && class_getMethodImplementation(cls, plan.hsel) == plan.imp) return &plan;
    const char *name = bridge.internedSelName(sel);
    if (!name || !cls) return nullptr;
    SEL hsel = sel_registerName(name);
    IMP imp = class_getMethodImplementation(cls, hsel);
    const SendPlan::Overrides range = overrides().equal_range(name);
    plan = SendPlan{cls, sel, name, hsel, imp, range.first != range.second, trampolineGuestImp(imp), nullptr, {}, range, false};
    for (auto it = range.first; it != range.second; ++it) plan.overCategories |= it->second.overGuestCategories;
    return &plan;
}
}  // namespace

namespace {
// How many values the pointer in argument i of a host method has at it, where it is not one. The host's method reads or writes that many,
// in a buffer made here: with room for one, a curve's three points from -[NSBezierPath elementAtIndex:associatedPoints:] went over
// the host's memory (ProVoc, stopped later by malloc), and -setLineDash:count:phase: read a dash's second length from nowhere.
// A keyword "count:", "length:" or "maxCount:" after the pointer gives the number. The rest are the methods of AppKit and Foundation
// whose headers say it otherwise. args has just read argument i.
size_t pointerElements(const char *name, id receiver, const Signature &sig, size_t i, const Args &args, const std::vector<std::vector<uint8_t>> &storage) {
    // The first word of a later argument, or its second.
    auto later = [&](size_t which, bool second = false) -> uint32_t {
        Args ahead = args;
        for (size_t k = i + 1; k < which; k++)
            for (uint32_t w = wordsFor(sig.args[k].guestSize()); w; w--) ahead.u32();
        const uint32_t first = ahead.u32();
        return second ? ahead.u32() : first;
    };
    auto limited = [](size_t n) { return std::clamp<size_t>(n, 1, 1 << 22); };
    auto is = [&](const char *selector, size_t at) { return i == at && !std::strcmp(name, selector); };
    if (is("elementAtIndex:associatedPoints:", 3) || is("setAssociatedPoints:atIndex:", 2)) return 3;
    if (is("fontWithName:matrix:", 3)) return 6;
    if (sig.args[i].count) return limited(sig.args[i].count);  // an array argument (Encoding.cpp)
    if (is("getAdvancements:forGlyphs:count:", 2) || is("getBoundingRects:forGlyphs:count:", 2) ||
        is("setLocations:startingGlyphIndexes:count:forGlyphRange:", 2))
        return limited(later(4));
    if (is("removeObjectsFromIndices:numIndices:", 2)) return limited(later(3));
    if (is("getLineDash:count:phase:", 2)) {
        NSInteger count = 0;
        reinterpret_cast<void (*)(id, SEL, CGFloat *, NSInteger *, CGFloat *)>(objc_msgSend)(receiver, sel_registerName(name), nullptr, &count, nullptr);
        return limited(size_t(count));
    }
    if (is("getIndexes:", 2) && [receiver isKindOfClass:[NSIndexPath class]]) return limited([(NSIndexPath *)receiver length]);
    if (is("initWithColors:atLocations:colorSpace:", 3)) {
        id colors = nil;
        std::memcpy((void *)&colors, storage[2].data(), sizeof colors);
        return limited([colors count]);
    }
    if (is("setLocation:withAdvancements:forStartOfGlyphRange:", 3)) return limited(later(4, true));
    if (i == 4 && !std::strncmp(name, "getGlyphsInRange:glyphs:characterIndexes:", 41)) {
        NSRange range;
        std::memcpy(&range, storage[2].data(), sizeof range);
        return limited(range.length + 1);
    }
    if ((i == 5 || i == 6) && !std::strcmp(name, "getLineFragmentInsertionPointsForCharacterAtIndex:alternatePositions:inDisplayOrder:positions:characterIndexes:")) {
        NSUInteger at;
        std::memcpy(&at, storage[2].data(), sizeof at);
        return limited(reinterpret_cast<NSUInteger (*)(id, SEL, NSUInteger, BOOL, BOOL, CGFloat *, NSUInteger *)>(objc_msgSend)(
            receiver, sel_registerName(name), at, storage[3][0] != 0, storage[4][0] != 0, nullptr, nullptr));
    }
    if (i + 1 >= sig.args.size() || !std::strchr("iIlLqQsS", sig.args[i + 1].code)) return 1;
    const char *keyword = name;
    for (size_t k = 2; keyword && k <= i; k++) keyword = std::strchr(keyword, ':') ? std::strchr(keyword, ':') + 1 : nullptr;
    if (!keyword) return 1;
    for (const char *counting : {"count:", "length:", "maxCount:"})
        if (!std::strncmp(keyword, counting, std::strlen(counting))) return limited(later(i + 1));
    return 1;
}
}  // namespace
void Bridge::hostDispatch(Call &c, GuestAddr receiver, GuestAddr sel, ClassInfo *superInfo, bool stret, IMP direct) {
    GuestMemory &mem = rt_.mem();
    id recv = toHost(receiver);
    SendPlan *plan = recv && !direct ? sendPlan(*this, superInfo ? superInfo->host : object_getClass(recv), sel) : nullptr;
    const char *name = plan ? plan->name : selName(sel);
    SEL hsel = plan ? plan->hsel : sel_registerName(name);
    blocks::HostSendScope sendScope(name);  // for a guest block argument with no signature (Blocks.mm)
    // B32_TRACE_SENDS=1 logs every guest-to-host message.
    static const bool trace = getenv("B32_TRACE_SENDS") != nullptr;
    if (trace)
        log("guest -> host %c[%s %s]%s (receiver 0x%08x host %p, thread %x, from 0x%08x)", object_isClass(recv) ? '+' : '-',
            object_getClassName(recv), name, superInfo ? " (super)" : "", receiver, (void *)recv,
            pthread_mach_thread_np(pthread_self()), c.cpu.returnAddress());

    // A guest method behind a trampoline (a guest category on a host class)
    // runs here in the guest, as the guest's own runtime would run it, rather
    // than through the host and back: that would hand it host pointers for
    // its out-parameters (NSError **).
    if (recv && (direct || (plan && !plan->overCategories) || !overridesGuestCategory(name, recv))) {
        GuestAddr guestImp = plan ? plan->guestImp
                                  : trampolineGuestImp(direct ? direct : class_getMethodImplementation(superInfo ? superInfo->host : object_getClass(recv), hsel));
        if (guestImp) {
            c.cpu.setArg(stret ? 1 : 0, receiver);
            c.cpu.jump(guestImp);
            return;
        }
    }

    Args args(c.cpu);
    GuestAddr retPtr = stret ? args.ptr() : 0;
    args.u32();  // self or objc_super
    args.u32();  // _cmd

    bool overridden = !direct && (!plan || plan->overridden);
    for (auto [it, end] = !overridden ? SendPlan::Overrides(overrides().end(), overrides().end()) : plan ? plan->range : overrides().equal_range(name);
         it != end; ++it) {
        if (it->second.when && (isProxy(recv) || !it->second.when(recv))) continue;
        if (superInfo && !overrideAcceptsSuper(it->second.fn)) {  // the host's method as it is, below
            static std::set<std::string> said;
            static std::mutex saidLock;
            std::lock_guard guard(saidLock);
            if (said.insert(name).second) log("a super send of %s goes to the host's method, past its override", name);
            continue;
        }
        OverrideCall oc{c, *this, recv, receiver, hsel, name, args, retPtr, superInfo ? superInfo->host : nil};
#if defined(B32_GUEST_PPC) || defined(B32_GUEST_MAC)
        if (hostCallOnMainThread(recv, name)) {
            OverrideFn fn = it->second.fn;
            OverrideCall *call = &oc;
            onMainThreadRethrowing(^{ fn(*call); });
        } else {
            @try {
                it->second.fn(oc);
            } @catch (id thrown) {
                // Refused off the main thread: made again there with its arguments read afresh (Bitworld's
                // -setContentSize:), and the rule kept from now on, as for a plain host call below.
                if (!refusedOffMainThread(thrown)) @throw;
                if (!mainThreadAfterRefusal.exchange(true))
                    log("%c[%s %s] was refused off the main thread (%s); it and windows' and views' calls from guest "
                        "threads are made on the main thread from now on",
                        object_isClass(recv) ? '+' : '-', object_getClassName(recv), name,
                        ((NSException *)thrown).reason.UTF8String);
                Args again(c.cpu);
                if (stret) again.ptr();
                again.u32();
                again.u32();
                OverrideCall retry{c, *this, recv, receiver, hsel, name, again, retPtr, superInfo ? superInfo->host : nil};
                OverrideFn fn = it->second.fn;
                OverrideCall *call = &retry;
                onMainThreadRethrowing(^{ fn(*call); });
                relayoutAfterRefusal(recv);
            }
        }
#else
        it->second.fn(oc);
#endif
        if (stret) c.cpu.popStructPointer();
        return;
    }

    // The class again, as an override that declined may have made the runtime's answer different: only an unchanged
    // plan has its prepared call used, and a send inside this one can take the plan's place in the table.
    Class lookup = superInfo ? superInfo->host : object_getClass(recv);
    if (plan && (plan->cls != lookup || plan->sel != sel)) plan = nullptr;
    std::string found;
    const std::string *guestTypes = nullptr;  // when the method is a guest one behind a trampoline
    if (plan && plan->call) {
        found = plan->types;
    } else if (Method m = class_getInstanceMethod(lookup, hsel)) {
        found = method_getTypeEncoding(m);
        guestTypes = trampolineGuestTypes(direct ? direct : method_getImplementation(m));
    } else if (NSMethodSignature *ms = [recv methodSignatureForSelector:hsel]) {
        found = ms.methodReturnType;
        for (NSUInteger i = 0; i < ms.numberOfArguments; i++) found += [ms getArgumentTypeAtIndex:i];
        plan = nullptr;  // answered by the object, not its class
    } else if (!recv) {
        // A receiver that is a class of neither side is nil here, and a message to nil does nothing (Opera).
        log("%s sent to 0x%08x, which stands for nothing (from 0x%08x)", name, receiver, c.cpu.returnAddress());
        if (stret) c.cpu.popStructPointer();
        c.ret(0);
        return;
    } else {
        std::string chain;
        for (ClassInfo *k = classOf(receiver); k; k = k->super) chain += " " + k->name + (k->isGuest ? "" : " (host)");
        fatal("unrecognized selector %c[%s %s] (from 0x%08x; classes:%s)", object_isClass(recv) ? '+' : '-',
              class_getName(object_getClass(recv)), name, c.cpu.returnAddress(), chain.c_str());
    }
    if (trace) log("    types %s%s", found.c_str(), guestTypes ? " (a guest method)" : "");
    const std::string &types = found;
    HostCall &hc = plan && plan->call ? *plan->call : hostCall(types, name, guestTypes);
    if (plan && !plan->call) plan->call = &hc, plan->types = types;
    const Signature &sig = hc.sig;

    struct objc_super superStruct{recv, superInfo ? superInfo->host : nil};
    void *self = superInfo ? static_cast<void *>(&superStruct) : static_cast<void *>(recv);
    std::vector<void *> values(sig.args.size());
    std::vector<std::vector<uint8_t>> storage(sig.args.size());
    values[0] = &self;
    values[1] = &hsel;

    struct OutParam {
        const Type *type;
        GuestAddr guest;
        uint8_t *host;
        size_t count;
    };
    std::vector<OutParam> outParams;
    std::vector<std::vector<uint8_t>> outStorage;

    for (size_t i = 2; i < sig.args.size(); i++) {
        const Type &t = sig.args[i];
        std::vector<uint32_t> words(wordsFor(t.guestSize()));
        const uint8_t *bytes;
        if (c.cpu.floatArgsInRegisters() && isFloatArgument(t)) {  // in f1-f13, its words only reserved
            uint8_t *out = argumentBuffer(t, words);
            if (t.guestSize() == 4)
                gstore<float>(out, args.f32());
            else
                gstore<double>(out, args.f64());
            bytes = out;
        } else {
            for (auto &w : words) w = args.u32();
            bytes = nullptr;
        }
        if (trace) {
            std::string hex;
            for (size_t k = 0; k < words.size() && k < 4; k++) hex += (k ? " " : "") + std::to_string(int32_t(words[k])) + "/" + floatText(words[k]);
            log("    arg %zu '%c'%s: %zu word(s): %s", i, t.code, t.cgfloat ? " (CGFloat)" : "", words.size(), hex.c_str());
            // A string argument's text, which names what a path lookup or a key was.
            if (t.code == '@' && words[0])
                if (id object = toHost(words[0]); [object isKindOfClass:[NSString class]])
                    log("      \"%s\"", [(NSString *)object UTF8String]);
        }
        storage[i].resize(std::max<size_t>(t.hostSize(), 8));
        if (!bytes) bytes = argumentBytes(t, words);
#if defined(B32_GUEST_PPC) || defined(B32_GUEST_MAC)
        if (int kind = cglKind(t)) {
            uint32_t handle = gload<uint32_t>(bytes);
            void *object = kind == 1 ? (void *)b32::appkit::cglFromGuest(handle) : handle ? hostPointer(handle) : nullptr;
            std::memcpy(storage[i].data(), &object, sizeof object);
            values[i] = storage[i].data();
            continue;
        }
#endif
        if (t.code == '^' && !passesThrough(t) && !isCFRef(t)) {
            // Copy in/out through a host temporary laid out for the host.
            GuestAddr p = gload<uint32_t>(bytes);
            uint8_t *temp = nullptr;
            if (p) {
                const size_t count = pointerElements(name, recv, sig, i, args, storage);
                const size_t hostSize = t.pointee->hostSize(), guestSize = t.pointee->guestSize();
                outStorage.emplace_back(std::max<size_t>(hostSize * count, 8));
                temp = outStorage.back().data();
                // Object out-params (NSError **) are outputs only, their slots often left unset, unless the
                // method's types mark them inout: -validateValue:forKey:error:'s value, which Boxer passes set and
                // then stores (as nil, Nam's frameskip, and the exception for it ended its DOS session).
                if (!t.pointee->isObject() || t.inout)
                    for (size_t k = 0; k < count; k++) toHostValue(*t.pointee, mem.ptr<uint8_t>(p + uint32_t(k * guestSize)), temp + k * hostSize);
                outParams.push_back({t.pointee.get(), p, temp, count});
            }
            std::memcpy(storage[i].data(), &temp, sizeof temp);
        } else {
            toHostValue(t, bytes, storage[i].data());
            if (trace && t.code == ':') {
                SEL value;
                std::memcpy(&value, storage[i].data(), sizeof value);
                log("    (selector %s)", value ? sel_getName(value) : "nil");
            }
            // B32_TRACE_RAW_POINTERS: pointers into a guest stack the host
            // gets as they are (void *, or a pointee laid out the same), once
            // per selector, to find host writes of host-sized values there.
            static const bool rawTrace = getenv("B32_TRACE_RAW_POINTERS") != nullptr;
            if (rawTrace && (t.code == '^' || t.code == '*') && gload<uint32_t>(bytes) >= layout::kStackBase) {
                static std::mutex seenLock;
                static std::set<std::string> seen;
                std::lock_guard guard(seenLock);
                if (seen.insert(name).second) log("raw guest stack pointer to -%s, arg %zu (%s)", name, i, types.c_str());
            }
        }
        values[i] = storage[i].data();
    }

    // Not after -dealloc: [super dealloc] from a guest -dealloc frees the object whatever the mirror retained (Stand
    // O'Food 3's views, released by an autorelease pool after its promo page closed).
    // Nor after any message to an object on its way out, since a program can have swapped -dealloc with a method of its own: CHLayoutManager's runs the host's under the name
    // chlayoutautoremove_dynamicDealloc (ScopeBox).
    HostIvarMirror mirror(*this, strcmp(name, "dealloc") == 0 || isBeingDeallocated(recv) ? nil : recv, receiver);
    // Asked before the call, which can destroy the receiver: an -init that fails does (NSImage's initWithContentsOfFile: with a folder, iDMG).
    const bool allocates = (!strcmp(name, "alloc") || !strcmp(name, "allocWithZone:") || !strcmp(name, "new")) && object_isClass(recv);
    alignas(16) uint8_t result[256] = {};
    if (sig.ret.hostSize() > sizeof result) fatal("return type of %s is too large", name);
    // The guest can't catch a host exception (no unwinding into guest
    // frames), so one thrown right here reads as the call returning zero:
    // the guest's @catch doesn't run, but code like SWRevealViewController,
    // which tries segues that may not exist, carries on.
    @try {
#if defined(B32_GUEST_PPC) || defined(B32_GUEST_MAC)
        if (hostCallOnMainThread(recv, name)) {
            ffi_cif *cif = &hc.cif;
            void (*fn)(void) = direct ? FFI_FN(direct) : superInfo ? FFI_FN(objc_msgSendSuper) : FFI_FN(objc_msgSend);
            void **argv = values.data();
            uint8_t *out = result;
            // An object the call returns is the main thread's, autoreleased into its pool, which that thread's run
            // loop can drain before this thread takes it: it is kept across, then autoreleased here. Who Is The
            // Killer's game thread took -trackingAreas this way, and Bridge32 crashed reading the freed array.
            bool objectResult = hc.sig.ret.code == '@';
            onMainThreadRethrowing(^{
                ffi_call(cif, fn, out, argv);
                if (objectResult) [*reinterpret_cast<id *>(out) retain];
            });
            if (objectResult) [*reinterpret_cast<id *>(result) autorelease];
        } else
#endif
        ffi_call(&hc.cif, direct ? FFI_FN(direct) : superInfo ? FFI_FN(objc_msgSendSuper) : FFI_FN(objc_msgSend),
                 result, values.data());
    } @catch (id thrown) {
#if defined(B32_GUEST_MAC)
        // AppKit refused the call off the main thread: made again there, and the windows' rule kept from now on.
        if (refusedOffMainThread(thrown)) {
            if (!mainThreadAfterRefusal.exchange(true))
                log("%c[%s %s] was refused off the main thread (%s); it and windows' and views' calls from guest "
                    "threads are made on the main thread from now on",
                    object_isClass(recv) ? '+' : '-', object_getClassName(recv), name,
                    ((NSException *)thrown).reason.UTF8String);
            ffi_cif *cif = &hc.cif;
            void (*fn)(void) = direct ? FFI_FN(direct) : superInfo ? FFI_FN(objc_msgSendSuper) : FFI_FN(objc_msgSend);
            void **argv = values.data();
            uint8_t *out = result;
            bool objectResult = hc.sig.ret.code == '@';
            std::memset(result, 0, sizeof result);
            @try {
                onMainThreadRethrowing(^{
                    ffi_call(cif, fn, out, argv);
                    if (objectResult) [*reinterpret_cast<id *>(out) retain];
                });
                if (objectResult) [*reinterpret_cast<id *>(result) autorelease];
                relayoutAfterRefusal(recv);
            } @catch (NSException *again) {
                log("%c[%s %s] threw %s on the main thread too: %s; returning zero to the guest",
                    object_isClass(recv) ? '+' : '-', object_getClassName(recv), name, again.name.UTF8String,
                    again.reason.UTF8String);
                std::memset(result, 0, sizeof result);
            }
            goto afterCall;
        }
        // Legacy-runtime guests do catch: a @try in the guest code that made
        // this call resumes, and one further out is reached by unwinding.
        ExceptionDelivery delivery = deliverGuestException(c.cpu, toGuest(thrown));
        if (delivery == ExceptionDelivery::Delivered) return;
        if (delivery == ExceptionDelivery::OuterFrame) @throw;
#endif
        if (![thrown isKindOfClass:[NSException class]]) @throw;
        NSException *e = thrown;
        // B32_TRACE_THROWN=1: the host's stack where the exception was thrown.
        static const bool traceThrown = getenv("B32_TRACE_THROWN") != nullptr;
        if (traceThrown)
            for (NSString *frame in e.callStackSymbols) log("    %s", frame.UTF8String);
        log("%c[%s %s] threw %s: %s; returning zero to the guest", object_isClass(recv) ? '+' : '-',
            object_getClassName(recv), name, e.name.UTF8String, e.reason.UTF8String);
        std::memset(result, 0, sizeof result);
    }
#if defined(B32_GUEST_MAC)
afterCall:
#endif

    for (const auto &out : outParams)
        for (size_t k = 0; k < out.count; k++)
            toGuestValue(*out.type, out.host + k * out.type->hostSize(), mem.ptr<uint8_t>(out.guest + uint32_t(k * out.type->guestSize())));

    const Type &r = sig.ret;
    if (r.code == 'v') return;
    if (r.code == '@') {
        // Host objects live above 4 GB on arm64 macOS (tagged pointers have the top bit).
        auto value = *reinterpret_cast<uintptr_t *>(result);
        if (value && value < (uint64_t(1) << 32))
            fatal("%c[%s %s] returned 0x%lx, which isn't an object (type %s)", object_isClass(recv) ? '+' : '-',
                  object_getClassName(recv), name, (unsigned long)value, types.c_str());
        if (allocates) dropLeftover(*reinterpret_cast<id *>(result));
    }
    // Zones have long been ignored (allocWithZone: takes any zone as the default one), and NULL is the default
    // zone, so a guest that asks an object for its zone gets that.
#if defined(B32_GUEST_PPC) || defined(B32_GUEST_MAC)
    if (int kind = cglKind(r)) {
        void *object = *reinterpret_cast<void **>(result);
        c.ret(!object ? 0 : kind == 1 ? b32::appkit::guestCGLHandle((CGLContextObj)object) : hostHandle(object));
        return;
    }
#endif
    if (r.code == '^' && r.pointee && r.pointee->isStruct() && r.pointee->name == "_NSZone") {
        c.ret(0);
        return;
    }
    // NSPrintInfo's Core Printing objects (PMPrintSession, PMPageFormat, PMPrintSettings) are host pointers; the
    // guest gets one of the print tokens the PM calls make here, kept per print info and object (Scrabble3D's Qt 4).
    if (r.code == '^' && [recv isKindOfClass:objc_getClass("NSPrintInfo")] &&
        (!strcmp(name, "PMPrintSession") || !strcmp(name, "PMPageFormat") || !strcmp(name, "PMPrintSettings"))) {
        static std::mutex lock;
        static std::map<std::pair<void *, std::string>, GuestAddr> tokens;
        std::lock_guard guard(lock);
        GuestAddr &token = tokens[{(void *)recv, name}];
        if (!token) token = rt_.heap().calloc(1, 16);
        c.ret(token);
        return;
    }
    if (r.code == '^' && !isCFRef(r)) {
        auto *p = *reinterpret_cast<uint8_t **>(result);
        uint8_t *base = mem.base();
        if (p && (p < base || p >= base + (uint64_t(1) << 32)))
            fatal("%c[%s %s] returned host pointer %p (type %s), which the guest can't use",
                  object_isClass(recv) ? '+' : '-', object_getClassName(recv), name, p, types.c_str());
    }
    if (r.code == '*') {  // C strings: copy out, owned by the receiver
        c.ret(guestCString(*reinterpret_cast<const char **>(result), recv));
        return;
    }
    uint32_t size = r.guestSize();
    alignas(8) uint8_t guest[256] = {};
    toGuestValue(r, result, guest);
    if (trace && r.isStruct()) {
        std::string text;
        for (uint32_t k = 0; k < size / 4 && k < 4; k++) {
            uint32_t w = gload<uint32_t>(guest + k * 4);
            text += (k ? " " : "") + floatText(w);
        }
        log("    returned {%s}", text.c_str());
    }
    if (guestReturnClass(r) == ReturnClass::Memory && !stret)
        fatal("%s returns a %u-byte struct but was sent with objc_msgSend", name, size);
    returnToGuest(c, r, guest, retPtr);
}

uint64_t Bridge::send(GuestAddr receiver, const char *sel, std::initializer_list<uint32_t> args) {
    Cpu *cpu = &Runtime::threadCpu();
    std::vector<uint32_t> words = {receiver, guestSel(sel)};
    words.insert(words.end(), args);
    return cpu->call(rt_.thunks().stubFor("_objc_msgSend"), words);
}

// --- host -> guest ---------------------------------------------------------------

namespace {

struct Trampoline {
    Bridge *bridge;
    GuestAddr imp;
    GuestAddr sel;
    HostCall *call;
    std::string guestTypes;
    // How many argument words the guest's own encoding gives each argument (from _cmd on), where it can be
    // read: the host's encoding of the selector can differ (Xcode 3's -imageForState: takes a struct, the
    // host's an NSInteger), and the guest method owns the argument area its encoding declares.
    std::vector<uint32_t> guestArgWords;
    bool fastEnumeration = false;  // -countByEnumeratingWithState:objects:count:
    int members = 0;               // which method that fills a buffer with members (membersKind)
    IMP hostOriginal = nullptr;    // what host callers get instead (see hostCallersKeepHostMethod)
};

// Key-value coding: a guest category that replaces it on a Foundation class
// does so for the guest's own calls, which reach it directly. Host code calls
// these too, with the usual arguments, and keeps Foundation's methods: a
// HeyZap category's -[NSUserDefaults valueForKeyPath:] takes an array of
// keys, and Foundation now sends it key path strings (SuShi). Others are kept because the guest's version
// reaches into the old runtime's layout of a host object: Xcode 2's DevToolsSupport has its own
// +isSubclassOfClass:, which walks super_class pointers the host's classes don't have, and its
// DevToolsInterface a -[NSNibConnector setDestination:] that stores into the connector's instance
// variable at offset 8, so no nib connection the host loads would get its destination.
bool hostCallersKeepHostMethod(const char *sel) {
    for (const char *name : {"valueForKey:", "valueForKeyPath:", "setValue:forKey:", "setValue:forKeyPath:", "isSubclassOfClass:",
                             "setDestination:"})
        if (std::strcmp(sel, name) == 0) return true;
    return false;
}

// Methods today's AppKit added under names a guest class of the time could use for its own: the host
// calls them for its own ends (an NSButton's -contentView is its private content view, which its visual
// provider lays out), and a guest subclass's method of that name answers something else (Xcode 3's
// XCActiveComboPopup, an NSPopUpButton, has a -contentView of its own, and AppKit lays it out without
// end). Host callers get the host class's method; the guest's own calls still reach the guest's.
struct HostOwnedMethod {
    const char *cls;
    const char *sel;
};
constexpr HostOwnedMethod kHostOwnedMethods[] = {
    {"NSButton", "contentView"},
    // Mac OS X 10.5's, asked of every view now that each has a layer: DiscLabel's views have a -shadow that gives a class of
    // the program's.
    {"NSView", "shadow"},
};
bool hostCallersKeepSuperMethod(Class target, const char *sel) {
    for (const HostOwnedMethod &m : kHostOwnedMethods)
        if (std::strcmp(sel, m.sel) == 0)
            if (Class cls = objc_getClass(m.cls); cls && inheritsFrom(target, cls)) return true;
    return false;
}

std::mutex trampolinesLock;
std::unordered_map<void *, Trampoline *> trampolines;  // closure code -> its trampoline

// A host pointer argument (a stack buffer or out-parameter) that the guest
// can't reach: the guest gets a copy in its heap, copied back after the call.
struct Bounce {
    void *host;
    GuestAddr guest;
    uint32_t size;
    const Type *pointee;  // converted value by value; null for raw bytes
};

GuestAddr bounceIn(Bridge &bridge, GuestAddr sel, const Signature &sig, void **args, size_t i,
                   std::vector<Bounce> &bounces) {
    const Type &type = sig.args[i];
    // -read:maxLength: (an NSInputStream subclass the host reads from) is the
    // one caller-supplied byte buffer typed char *, as uint8_t * encodes.
    bool streamRead = i == 2 && type.code == '*' && std::strcmp(bridge.selName(sel), "read:maxLength:") == 0;
    if (type.code != '^' && !streamRead) return 0;
    void *p = *static_cast<void **>(args[i]);
    GuestMemory &mem = bridge.runtime().mem();
    auto *bytes = static_cast<uint8_t *>(p);
    if (!p || (bytes >= mem.base() && bytes < mem.base() + GuestMemory::kSize)) return 0;
    GuestHeap &heap = bridge.runtime().heap();
    // -getCharacters:range: fills a unichar buffer as long as the range.
    if (i == 2 && sig.args.size() == 4 && std::strcmp(bridge.selName(sel), "getCharacters:range:") == 0) {
        uint32_t size = uint32_t(static_cast<NSRange *>(args[3])->length * 2);
        GuestAddr buffer = heap.alloc(size ? size : 1);
        bounces.push_back({p, buffer, size, nullptr});
        return buffer;
    }
    // -getBytes:maxLength:usedLength:encoding:options:range:remainingRange:
    // (and -getBytes:maxLength:...) and -read:maxLength: fill a byte buffer of
    // maxLength bytes.
    if (i == 2 && sig.args.size() > 3 && (streamRead || std::strncmp(bridge.selName(sel), "getBytes:maxLength:", 19) == 0)) {
        uint32_t size = uint32_t(*static_cast<NSUInteger *>(args[3]));
        GuestAddr buffer = heap.alloc(size ? size : 1);
        bounces.push_back({p, buffer, size, nullptr});
        return buffer;
    }
    const Type *pointee = type.pointee.get();
    if (!pointee || pointee->code == 'v' || pointee->code == '?' || !pointee->guestSize()) return 0;
    GuestAddr buffer = heap.calloc(1, pointee->guestSize());
    // Objects are out-parameters (NSError **): their incoming value may be garbage. The value a key-value validator
    // (-validate<Key>:error:) is handed is the exception, in and out: Key-Value Coding passes it set, and the validator
    // reads it and may replace it (Boxer's -validateFrameskip:error:, which read nil and handed nil back). So is the text a
    // formatter is given as it is typed (NLA Timecode Calculator's fields, where a digit never came up).
    static const auto isValidator = [](const char *name) {
        size_t n = std::strlen(name);
        return n > 14 && std::strncmp(name, "validate", 8) == 0 && std::strcmp(name + n - 7, ":error:") == 0 &&
               std::strchr(name, ':') == name + n - 7;
    };
    static const auto isTypedText = [](const char *name) { return std::strncmp(name, "isPartialStringValid:proposedSelectedRange:", 43) == 0; };
    if (!pointee->isObject() || type.inout || (i == 2 && (isValidator(bridge.selName(sel)) || isTypedText(bridge.selName(sel)))))
        bridge.toGuestValue(*pointee, bytes, mem.ptr<uint8_t>(buffer));
    bounces.push_back({p, buffer, pointee->guestSize(), pointee});
    return buffer;
}

void bounceOut(Bridge &bridge, const std::vector<Bounce> &bounces) {
    for (const Bounce &b : bounces) {
        uint8_t *guest = bridge.runtime().mem().ptr<uint8_t>(b.guest);
        if (b.pointee)
            bridge.toHostValue(*b.pointee, guest, static_cast<uint8_t *>(b.host));
        else
            std::memcpy(b.host, guest, b.size);
        bridge.runtime().heap().free(b.guest);
    }
}

// -countByEnumeratingWithState:objects:count: called by the host on a guest
// collection: the guest fills a 32-bit NSFastEnumerationState whose items
// are guest objects. The guest's state lives in the host state's extra[0..3]
// (32 bytes, untouched by the caller) between calls, the mutations word the
// host watches is a copy in extra[4], and the items are converted into the
// host's buffer, or a larger autoreleased one if the guest returns more.
NSUInteger fastEnumerate(Bridge &bridge, Trampoline *t, void **args) {
    id self = *static_cast<id *>(args[0]);
    auto *state = *static_cast<NSFastEnumerationState **>(args[2]);
    auto *buffer = *static_cast<__unsafe_unretained id **>(args[3]);
    auto len = uint32_t(*static_cast<NSUInteger *>(args[4]));
    Runtime &rt = bridge.runtime();
    GuestMemory &mem = rt.mem();
    GuestAddr guestState = rt.heap().calloc(1, 32);
    GuestAddr guestBuffer = rt.heap().calloc(len ? len : 1, 4);
    std::memcpy(mem.ptr<uint8_t>(guestState), state->extra, 32);
    uint32_t n = uint32_t(Runtime::threadCpu().call(
        t->imp, {bridge.toGuest(self), t->sel, guestState, guestBuffer, len}));
    std::memcpy(state->extra, mem.ptr<uint8_t>(guestState), 32);
    GuestAddr items = mem.read<uint32_t>(guestState + 4), mutations = mem.read<uint32_t>(guestState + 8);
    state->state = 1;
    state->extra[4] = mutations ? mem.read<uint32_t>(mutations) : 0;
    state->mutationsPtr = &state->extra[4];
    __unsafe_unretained id *out = buffer;
    if (n > len) out = (__unsafe_unretained id *)[NSMutableData dataWithLength:n * sizeof(id)].mutableBytes;
    for (uint32_t i = 0; i < n; i++) out[i] = bridge.toHost(mem.read<uint32_t>(items + i * 4));
    state->itemsPtr = out;
    rt.heap().free(guestState);
    rt.heap().free(guestBuffer);
    return n;
}

// A program's collection class with a method that fills a buffer with members, called by the host: the buffer the guest method
// fills has 4-byte guest objects, and the host's is filled from it. Foundation's -indexOfObject: reads a program's array so. Mellel's
// array of objects to call when idle never found the one to remove, and its next idle call went to an object already freed.
int membersKind(const char *sel) {
    if (!std::strcmp(sel, "getObjects:range:")) return 1;
    if (!std::strcmp(sel, "getObjects:count:")) return 2;
    if (!std::strcmp(sel, "getObjects:andKeys:count:")) return 3;
    return 0;
}
void fillMembers(Bridge &bridge, Trampoline *t, void **args) {
    GuestMemory &mem = bridge.runtime().mem();
    GuestHeap &heap = bridge.runtime().heap();
    const GuestAddr self = bridge.toGuest(*static_cast<id *>(args[0]));
    auto *first = *static_cast<__unsafe_unretained id **>(args[2]);
    auto *second = t->members == 3 ? *static_cast<__unsafe_unretained id **>(args[3]) : nullptr;
    const NSRange range = t->members == 1 ? *static_cast<NSRange *>(args[3])
                                          : NSMakeRange(0, *static_cast<NSUInteger *>(args[t->members == 3 ? 4 : 3]));
    const uint32_t count = uint32_t(range.length);
    const GuestAddr one = first ? heap.calloc(count + 1, 4) : 0, two = second ? heap.calloc(count + 1, 4) : 0;
    std::vector<uint32_t> words = {self, t->sel, one};
    if (t->members == 1) words.push_back(uint32_t(range.location));
    if (t->members == 3) words.push_back(two);
    words.push_back(count);
    Runtime::threadCpu().call(t->imp, words, {});
    for (uint32_t i = 0; i < count; i++) {
        if (first) first[i] = bridge.toHost(mem.read<uint32_t>(one + i * 4));
        if (second) second[i] = bridge.toHost(mem.read<uint32_t>(two + i * 4));
    }
    if (one) heap.free(one);
    if (two) heap.free(two);
}

// Today's NSOpenGLView is backed by a layer whose -display calls -[NSOpenGLContext setView:], which holds the
// context's lock while it calls the view's -update and -reshape. A guest's -reshape that waits for its own render
// thread (Funky Smugglers' GameThreadInterface::Resize) then waits for ever: that thread is in -flushBuffer,
// waiting for the same lock. setView: is replaced in AppKit with a call of the original that marks the thread
// while it runs, and trampolineEntry sends such a call again from the main queue after. The class is found by
// name: a shell without AppKit has none, and nothing is replaced.
thread_local int openGLSetViewDepth = 0;
IMP originalSetView = nullptr;
void markedSetView(id self, SEL cmd, id view) {
    openGLSetViewDepth++;
    reinterpret_cast<void (*)(id, SEL, id)>(originalSetView)(self, cmd, view);
    openGLSetViewDepth--;
}
__attribute__((constructor)) void markOpenGLSetView() {
    Class context = objc_getClass("NSOpenGLContext");
    Method m = context ? class_getInstanceMethod(context, sel_registerName("setView:")) : nullptr;
    if (m) originalSetView = method_setImplementation(m, reinterpret_cast<IMP>(markedSetView));
}

void trampolineEntry(ffi_cif *cif, void *ret, void **args, void *user) {
    auto *t = static_cast<Trampoline *>(user);
    if (t->hostOriginal) {
        ffi_call(cif, FFI_FN(t->hostOriginal), ret, args);
        return;
    }
    if (t->fastEnumeration) {
        *static_cast<ffi_arg *>(ret) = fastEnumerate(*t->bridge, t, args);
        return;
    }
    if (t->members) return fillMembers(*t->bridge, t, args);
    Bridge &bridge = *t->bridge;
    // A Mach port's delegate has the raw message, -handleMachMessage:(void *): its header is the same six words for a 32-bit program, so it is
    // copied into the program's memory for the call (Virtual ]['s timer).
    if (std::strcmp(bridge.selName(t->sel), "handleMachMessage:") == 0) {
        GuestMemory &memory = bridge.runtime().mem();
        const auto *message = *static_cast<const mach_msg_header_t **>(args[2]);
        const auto *at = reinterpret_cast<const uint8_t *>(message);
        if (message && !(at >= memory.base() && at < memory.base() + GuestMemory::kSize)) {
            const uint32_t size = std::max<uint32_t>(message->msgh_size, sizeof *message);
            const GuestAddr copy = bridge.runtime().heap().calloc(1, size + 64);  // the trailer's place too
            memory.copyIn(copy, message, size);
            for (uint32_t i = 0; i < 6; i++) memory.write<uint32_t>(copy + i * 4, reinterpret_cast<const uint32_t *>(message)[i]);
            void *given = memory.ptr<uint8_t>(copy);
            void *copied[3] = {args[0], args[1], &given};
            trampolineEntry(cif, ret, copied, user);
            bridge.runtime().heap().free(copy);
            return;
        }
    }
    // A guest NSDictionary subclass of the time can count more pairs than it enumerates (Xcode 2's
    // XCAttributeDictionary counts the pairs it was given, and two keys can share a slot). The Foundation
    // of the time copied a dictionary by enumerating it; today's trusts -count and leaves the copy a slot of
    // garbage. The host is told how many the dictionary enumerates. A keyEnumerator that asks -count itself
    // gets the guest's own answer.
    static thread_local const void *counting = nullptr;
    if (std::strcmp(bridge.selName(t->sel), "count") == 0) {
        id self = *static_cast<id *>(args[0]);
        if (self && !object_isClass(self) && self != counting && [self isKindOfClass:[NSDictionary class]]) {
            counting = (__bridge const void *)self;
            NSUInteger n = 0;
            NSEnumerator *keys = [self keyEnumerator];
            while ([keys nextObject]) n++;
            counting = nullptr;
            *static_cast<ffi_arg *>(ret) = n;
            return;
        }
    }
    // B32_TRACE_CALLS=1 logs every host-to-guest method call; any other
    // value logs the calls whose selector contains it.
    static const char *trace = getenv("B32_TRACE_CALLS");
    static const bool traceAll = trace && std::strcmp(trace, "1") == 0;
    if (trace && (traceAll || std::strstr(bridge.selName(t->sel), trace)))
        log("host -> guest %c[%s %s]", object_isClass(*static_cast<id *>(args[0])) ? '+' : '-',
            object_getClassName(*static_cast<id *>(args[0])), bridge.selName(t->sel));
    // A guest view's -update or -reshape called from inside -[NSOpenGLContext setView:] (above): sent again once
    // the main queue runs, when the context's lock is free.
    if (openGLSetViewDepth > 0 && t->call->sig.ret.code == 'v') {
        const char *name = bridge.selName(t->sel);
        if (std::strcmp(name, "reshape") == 0 || std::strcmp(name, "update") == 0) {
            id receiver = [*static_cast<id *>(args[0]) retain];
            SEL sel = sel_registerName(name);
            dispatch_async(dispatch_get_main_queue(), ^{
                reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(receiver, sel);
                [receiver release];
            });
            return;
        }
    }
    // AppKit sends an NSOpenGLView -reshape as it is added to a view that is in no window, and again when it enters one.
    // The first is left out: PixelShop's -reshape sizes a layer that it makes after -addSubview: returns.
    if (t->call->sig.ret.code == 'v' && std::strcmp(bridge.selName(t->sel), "reshape") == 0) {
        static Class openGLView = objc_getClass("NSOpenGLView");
        id view = *static_cast<id *>(args[0]);
        if (openGLView && [view isKindOfClass:openGLView] &&
            !reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(view, sel_registerName("window")))
            return;
    }
    if (controlBeingSetUp && controlBeingSetUp == *static_cast<id *>(args[0]) && t->call->sig.ret.code == '@' && t->call->sig.args.size() == 2 &&
        std::strcmp(bridge.selName(t->sel), "cell") == 0) {
        static Class control = objc_getClass("NSControl");
        static SEL cell = sel_registerName("cell");
        *static_cast<id *>(ret) = reinterpret_cast<id (*)(id, SEL)>(class_getMethodImplementation(control, cell))(controlBeingSetUp, cell);
        return;
    }
    // A guest view's -drawRect: while the guest's -[NSApplication terminate:] runs is left out: AppKit waits there
    // for the saved window state, running the run loop, which draws the windows. Sam & Max Season 3's -[MyOpenGLView
    // drawRect:] runs the game until it quits and then calls terminate: itself, so each draw there began the game
    // again and asked to quit again, and the program never quit (the maintainer, 11 Dec 2026).
    if (guestTerminateDepth > 0 && pthread_main_np() && t->call->sig.ret.code == 'v' &&
        std::strcmp(bridge.selName(t->sel), "drawRect:") == 0)
        return;
    // A guest OpenGL view's first -prepareOpenGL, which AppKit calls inside its display pass, runs just after the
    // pass instead, from the main run loop; the view's -drawRect:, -reshape and -update that come while it waits go
    // after it, in order. Sam & Max Season 3's -[MyOpenGLView prepareOpenGL] sends DoGLFullScreen, whose
    // FullScreenMessageLoop is the game's own loop and never returns: inside the pass AppKit's transaction stayed
    // open, so none of its windows reached the window server, and nothing was seen (the maintainer, 11 Dec 2026).
    // What the deferred call does itself runs as it comes.
    static thread_local int deferredDepth = 0;
    if (deferredDepth == 0 && pthread_main_np() && t->call->sig.ret.code == 'v') {
        const char *name = bridge.selName(t->sel);
        bool prepare = std::strcmp(name, "prepareOpenGL") == 0;
        bool draw = std::strcmp(name, "drawRect:") == 0;
        bool follows = draw || std::strcmp(name, "reshape") == 0 || std::strcmp(name, "update") == 0;
        static Class openGLView = objc_getClass("NSOpenGLView");
        id view = *static_cast<id *>(args[0]);
        if ((prepare || follows) && openGLView && [view isKindOfClass:openGLView]) {
            static NSHashTable *prepared = [[NSHashTable weakObjectsHashTable] retain];
            static NSHashTable *waiting = [[NSHashTable weakObjectsHashTable] retain];
            bool defer = false;
            if (prepare && ![prepared containsObject:view]) {
                [prepared addObject:view];
                [waiting addObject:view];
                defer = true;
            } else if (follows && [waiting containsObject:view]) {
                defer = true;
            }
            if (defer) {
                NSRect rect = draw ? *static_cast<NSRect *>(args[2]) : NSZeroRect;
                SEL sel = sel_registerName(name);
                [view retain];
                CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                    if (prepare) [waiting removeObject:view];
                    deferredDepth++;
                    if (draw)
                        reinterpret_cast<void (*)(id, SEL, NSRect)>(objc_msgSend)(view, sel, rect);
                    else
                        reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(view, sel);
                    deferredDepth--;
                    [view release];
                });
                CFRunLoopWakeUp(CFRunLoopGetMain());
                return;
            }
        }
    }
    struct Drawing {
        bool counts;
        explicit Drawing(bool draws) : counts(draws) { guestDrawDepth += counts; }
        ~Drawing() { guestDrawDepth -= counts; }
    } drawing(t->call->sig.ret.code == 'v' && std::strcmp(bridge.selName(t->sel), "drawRect:") == 0);
    Runtime &rt = bridge.runtime();
    Cpu *cpu = &Runtime::threadCpu();
    const Signature &sig = t->call->sig;

    std::vector<uint32_t> words;
    uint32_t retSize = sig.ret.guestSize();
    bool guestStret = guestReturnClass(sig.ret) == ReturnClass::Memory;
    GuestAddr retBuf = guestStret ? rt.heap().alloc(retSize) : 0;
    if (guestStret) words.push_back(retBuf);
    GuestAddr self = bridge.toGuest(*static_cast<id *>(args[0]));
    if (ClassInfo *cls = bridge.classOf(self); cls && cls->isGuest && !cls->initialized) bridge.ensureInitialized(cls);
    words.push_back(self);
    words.push_back(t->sel);
    std::vector<Bounce> bounces;
    std::vector<double> floats;  // for a guest with registers for them
    // Foundation's record of an object's observers, which a class that has a field for it stores and gives back: a token for the guest
    // (OmniFoundation's OFObject).
    const bool observers = sig.args.size() == 3 && !std::strcmp(bridge.selName(t->sel), "setObservationInfo:");
    for (size_t i = 2; i < sig.args.size(); i++) {
        if (observers) {
            words.push_back(hostHandle(*static_cast<void **>(args[i])));
            continue;
        }
        const Type &type = sig.args[i];
#if defined(B32_GUEST_PPC) || defined(B32_GUEST_MAC)
        // A CGL context or pixel format the host passes (a CAOpenGLLayer subclass's -copyCGLContextForPixelFormat:
        // and -drawInCGLContext:pixelFormat:forLayerTime:displayTime:, Flash Player's in Snowball) as the guest's handle.
        if (int kind = cglKind(type)) {
            void *object = *static_cast<void **>(args[i]);
            words.push_back(!object ? 0 : kind == 1 ? b32::appkit::guestCGLHandle((CGLContextObj)object) : hostHandle(object));
            continue;
        }
#endif
        if (GuestAddr buffer = bounceIn(bridge, t->sel, sig, args, i, bounces)) {
            words.push_back(buffer);
            continue;
        }
        std::vector<uint32_t> w(wordsFor(type.guestSize()));
        bridge.toGuestValue(type, static_cast<const uint8_t *>(args[i]), argumentBuffer(type, w));
        argumentWords(w);
        if (isFloatArgument(type))
            floats.push_back(type.code == 'f' ? double(*static_cast<const float *>(args[i])) : *static_cast<const double *>(args[i]));
        // A guest argument bigger than the host's gets the rest as zeros, rather than reaching past the
        // words pushed into its caller's frame.
        if (i - 2 < t->guestArgWords.size() && sig.args.size() == t->guestArgWords.size() + 2 &&
            t->guestArgWords[i - 2] > w.size())
            w.resize(t->guestArgWords[i - 2], 0);
        words.insert(words.end(), w.begin(), w.end());
    }

    if (trace && (traceAll || std::strstr(bridge.selName(t->sel), trace))) {
        std::string text;
        for (uint32_t w : words) {
            char word[12];
            std::snprintf(word, sizeof word, " %08x", w);
            text += word;
        }
        log("    imp 0x%08x, types %s, words%s", t->imp, t->guestTypes.c_str(), text.c_str());
    }
    if (mirrorsHostIvars(bridge, *static_cast<id *>(args[0]), self)) mirrorHostIvars(bridge, *static_cast<id *>(args[0]), self);
    uint64_t r = cpu->call(t->imp, words, floats);
    bounceOut(bridge, bounces);

    const Type &rt_ = sig.ret;
    if (rt_.code == 'v') return;
    alignas(8) uint8_t guest[256] = {};
    if (guestStret) {
        std::memcpy(guest, rt.mem().ptr<uint8_t>(retBuf), retSize);
        rt.heap().free(retBuf);
    } else {
        bridge.resultFromGuest(*cpu, rt_, r, guest);
    }
    // A method declared to return an object whose implementation returns
    // nothing (a block behind imp_implementationWithBlock, for an id-typed
    // setter the caller ignores) leaves whatever was in r0; that can't be
    // converted, and the host caller has no use for it, so it gets nil.
    if (rt_.code == '@' && !guestStret) {
        uint32_t value = gload<uint32_t>(guest);
        if (value && !rt.mem().isMapped(value)) {
            static std::atomic<int> logged{0};
            if (logged++ < 5)
                log("-%s returned 0x%08x, which isn't an object; the host gets nil", bridge.selName(t->sel), value);
            std::memset(guest, 0, 4);
        }
    }
#if defined(B32_GUEST_PPC) || defined(B32_GUEST_MAC)
    if (int kind = cglKind(rt_)) {
        uint32_t handle = gload<uint32_t>(guest);
        void *object = kind == 1 ? (void *)b32::appkit::cglFromGuest(handle) : handle ? hostPointer(handle) : nullptr;
        std::memcpy(ret, &object, sizeof object);
        return;
    }
#endif
    if (rt_.code == '^' && sig.args.size() == 2 && !std::strcmp(bridge.selName(t->sel), "observationInfo")) {
        const uint32_t token = gload<uint32_t>(guest);
        void *info = token && isHostHandle(token) ? hostPointer(token) : nullptr;
        std::memcpy(ret, &info, sizeof info);
        return;
    }
    alignas(16) uint8_t host[256] = {};
    bridge.toHostValue(rt_, guest, host);
    // libffi wants small integer results widened to a full ffi_arg.
    switch (rt_.code) {
    case 'c': *static_cast<ffi_sarg *>(ret) = int8_t(host[0]); break;
    case 's': *static_cast<ffi_sarg *>(ret) = *reinterpret_cast<int16_t *>(host); break;
    case 'i': *static_cast<ffi_sarg *>(ret) = *reinterpret_cast<int32_t *>(host); break;
    case 'C': case 'B': *static_cast<ffi_arg *>(ret) = host[0]; break;
    case 'S': *static_cast<ffi_arg *>(ret) = *reinterpret_cast<uint16_t *>(host); break;
    case 'I': *static_cast<ffi_arg *>(ret) = *reinterpret_cast<uint32_t *>(host); break;
    default: std::memcpy(ret, host, rt_.hostSize()); break;
    }
}

}  // namespace

namespace {
const std::string *trampolineGuestTypes(IMP imp) {
    std::lock_guard guard(trampolinesLock);
    auto it = trampolines.find(reinterpret_cast<void *>(imp));
    return it == trampolines.end() ? nullptr : &it->second->guestTypes;
}
GuestAddr trampolineGuestImp(IMP imp) {
    std::lock_guard guard(trampolinesLock);
    auto it = trampolines.find(reinterpret_cast<void *>(imp));
    return it == trampolines.end() ? 0 : it->second->imp;
}
}  // namespace

void Bridge::installTrampoline(Class target, GuestAddr sel, const GuestMethod &given, ClassInfo *owner) {
    // A run with scripted input is not the active program while someone uses the Mac, so a view that leaves the first press to
    // its window would have none at all: AppKit's answer stands, which is YES in such a run (Chicken's remote screen).
    static const bool scripted = getenv("B32_CLICKS") != nullptr;
    if (scripted && !std::strcmp(selName(sel), "acceptsFirstMouse:")) return;
    GuestMethod method = given;
    method.types = completeTypes(hostSel(sel), !owner->isMeta, given.types);
    // A guest +resolveInstanceMethod: would be called by the host runtime from
    // the method lookups that set up later classes, running guest code before
    // the image is ready; resolvers go in once setupImage is done.
    if (settingUp_ && owner->isMeta) {
        std::string name = selName(sel);
        if (name == "resolveInstanceMethod:" || name == "resolveClassMethod:") {
            deferredResolvers_.push_back({target, sel, method, owner});
            return;
        }
    }
    SEL hsel = hostSel(sel);
    std::string types = hostTypesFor(target, hsel, owner, method.types);
    HostCall &hc = hostCall(types, sel_getName(hsel), &method.types);
    void *code = nullptr;
    auto *closure = static_cast<ffi_closure *>(ffi_closure_alloc(sizeof(ffi_closure), &code));
    auto *t = new Trampoline{this, method.imp, sel, &hc, method.types};
    if (!method.types.empty()) {
        Signature guest = parseSignature(method.types.c_str());
        for (size_t i = 2; i < guest.args.size(); i++) t->guestArgWords.push_back(wordsFor(guest.args[i].guestSize()));
    }
    t->fastEnumeration = std::strcmp(selName(sel), "countByEnumeratingWithState:objects:count:") == 0;
    if (Class kind = owner->isMeta ? nullptr : objc_getClass(membersKind(selName(sel)) == 1 ? "NSArray" : membersKind(selName(sel)) == 2 ? "NSSet" : "NSDictionary");
        kind && inheritsFrom(target, kind))
        t->members = membersKind(selName(sel));
    if (!closure || ffi_prep_closure_loc(closure, &hc.cif, trampolineEntry, t, code) != FFI_OK)
        fatal("could not create a trampoline for %s", sel_getName(hsel));
    {
        std::lock_guard guard(trampolinesLock);
        trampolines[code] = t;
    }
    if (!owner->isGuest && class_getInstanceMethod(target, hsel)) {
        log("guest category replaces host method %c[%s %s]", owner->isMeta ? '+' : '-', owner->name.c_str(), sel_getName(hsel));
        if (hostCallersKeepHostMethod(sel_getName(hsel)))
            t->hostOriginal = method_getImplementation(class_getInstanceMethod(target, hsel));
    }
    if (owner->isGuest && !owner->isMeta && hostCallersKeepSuperMethod(target, sel_getName(hsel))) {
        Class host = class_getSuperclass(target);
        while (host && isShadowClass(host)) host = class_getSuperclass(host);
        if (Method m = host ? class_getInstanceMethod(host, hsel) : nullptr) t->hostOriginal = method_getImplementation(m);
    }
    class_replaceMethod(target, hsel, reinterpret_cast<IMP>(code), types.c_str());
}

void Bridge::runLoadMethods(Cpu &cpu) {
    running_ = true;  // from here on, +initialize runs as classes are first used
    for (auto [cls, imp] : loadMethods_) cpu.call(imp, {cls->addr, guestSel("load")});
    loadMethods_.clear();
}

// --- NSInvocation: argument and result buffers in the guest's layout --------------------------
// The guest hands -setArgument:atIndex: and the like a pointer to a value laid
// out for 32 bits (a 4-byte id, a float CGFloat); the host's invocation wants
// its own layout, so each value is converted by its type in the signature.

namespace {
bool isInvocation(id receiver) { return [receiver isKindOfClass:[NSInvocation class]]; }

// The invocation's signature with CGFloats marked: from the target's guest
// implementation of the selector when it has one, else from the selector's words.
const Signature &invocationSignature(OverrideCall &o) {
    NSInvocation *invocation = o.receiver;
    NSMethodSignature *ms = invocation.methodSignature;
    std::string types = ms.methodReturnType;
    for (NSUInteger i = 0; i < ms.numberOfArguments; i++) types += [ms getArgumentTypeAtIndex:i];
    SEL sel = invocation.selector;
    const std::string *guestTypes = nullptr;
    if (id target = invocation.target; target && sel) {
        GuestAddr guestSel = o.bridge.guestSel(sel);
        for (ClassInfo *k = o.bridge.classOf(o.bridge.toGuest(target)); k && k->isGuest; k = k->super)
            if (auto it = k->methods.find(guestSel); it != k->methods.end()) {
                guestTypes = &it->second.types;
                break;
            }
    }
    return hostCall(types, sel ? sel_getName(sel) : "", guestTypes).sig;
}
}  // namespace

// - (void)setArgument:(void *)buffer atIndex:(NSInteger)index, and -getArgument:atIndex:
B32_OVERRIDE_WHEN(isInvocation, "setArgument:atIndex:") {
    GuestAddr buffer = o.args.ptr();
    int32_t index = o.args.i32();
    const Signature &sig = invocationSignature(o);
    if (index < 0 || size_t(index) >= sig.args.size()) fatal("-[NSInvocation setArgument:atIndex:%d]: no such argument", index);
    alignas(16) uint8_t host[256] = {};
    o.bridge.toHostValue(sig.args[size_t(index)], o.c.mem.ptr<uint8_t>(buffer), host);
    [(NSInvocation *)o.receiver setArgument:host atIndex:index];
}
B32_OVERRIDE_WHEN(isInvocation, "getArgument:atIndex:") {
    GuestAddr buffer = o.args.ptr();
    int32_t index = o.args.i32();
    const Signature &sig = invocationSignature(o);
    if (index < 0 || size_t(index) >= sig.args.size()) fatal("-[NSInvocation getArgument:atIndex:%d]: no such argument", index);
    alignas(16) uint8_t host[256] = {};
    [(NSInvocation *)o.receiver getArgument:host atIndex:index];
    o.bridge.toGuestValue(sig.args[size_t(index)], host, o.c.mem.ptr<uint8_t>(buffer));
}
// - (void)getReturnValue:(void *)buffer and -setReturnValue:
B32_OVERRIDE_WHEN(isInvocation, "getReturnValue:") {
    GuestAddr buffer = o.args.ptr();
    const Signature &sig = invocationSignature(o);
    if (sig.ret.code == 'v') return;
    alignas(16) uint8_t host[256] = {};
    [(NSInvocation *)o.receiver getReturnValue:host];
    o.bridge.toGuestValue(sig.ret, host, o.c.mem.ptr<uint8_t>(buffer));
}
B32_OVERRIDE_WHEN(isInvocation, "setReturnValue:") {
    GuestAddr buffer = o.args.ptr();
    const Signature &sig = invocationSignature(o);
    if (sig.ret.code == 'v') return;
    alignas(16) uint8_t host[256] = {};
    o.bridge.toHostValue(sig.ret, o.c.mem.ptr<uint8_t>(buffer), host);
    [(NSInvocation *)o.receiver setReturnValue:host];
}
