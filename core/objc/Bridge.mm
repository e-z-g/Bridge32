// Classes, selectors and object identity. Message dispatch is in Dispatch.mm.

#include "Bridge.h"
#include "sdkstubs.h"
#include "Blocks.h"

#include "core/Log.h"
#include "core/Runtime.h"

#include <pthread.h>

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach-o/loader.h>
#include <malloc/malloc.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <cctype>
#include <cstring>
#include <unordered_set>

using namespace b32;
using namespace b32::objc;

// Attached to every host object that has a guest side; its dealloc runs when
// the host object is destroyed, after the object's own -dealloc chain.
@interface B32Sentinel : NSObject {
@public
    Bridge *bridge;
    uint32_t handle;
    const char *className;  // set only under B32_TRACE_DEALLOC
}
@end

@implementation B32Sentinel
- (void)dealloc {
    // B32_TRACE_DEALLOC=Name: the host backtrace when an object whose class name contains Name, and which has a guest
    // half, is destroyed (who released it).
    if (className) {
        log("dealloc of %s (handle %u); host backtrace:", className, handle);
        for (NSString *frame in NSThread.callStackSymbols) log("    %s", frame.UTF8String);
    }
    if (handle != UINT32_MAX) bridge->destroyGuestHalf(handle);
    [super dealloc];
}
@end

// Guest C strings handed out for a host object (UTF8String and friends).
@interface B32GuestBuffers : NSObject {
@public
    GuestHeap *heap;
    std::vector<GuestAddr> *buffers;
}
@end

@implementation B32GuestBuffers
- (void)dealloc {
    for (GuestAddr b : *buffers) heap->free(b);
    delete buffers;
    [super dealloc];
}
@end

namespace {

char sentinelKey;
char buffersKey;

// Guest 32-bit runtime structures (objc4's class_t, class_ro_t, ...).
namespace layout32 {
constexpr uint32_t kClassIsa = 0, kClassSuper = 4, kClassData = 16, kClassSize = 20;
constexpr uint32_t kRoFlags = 0, kRoInstanceStart = 4, kRoInstanceSize = 8, kRoName = 16, kRoMethods = 20,
                   kRoProtocols = 24, kRoIvars = 28, kRoProperties = 36;
constexpr uint32_t kRoMeta = 1;
constexpr uint32_t kCategoryName = 0, kCategoryClass = 4, kCategoryInstanceMethods = 8, kCategoryClassMethods = 12;
}  // namespace layout32

bool isTaggedPointer(id object) { return (reinterpret_cast<uintptr_t>(object) & (1ull << 63)) != 0; }

}  // namespace

namespace {
Bridge *sharedBridge = nullptr;

// The current guest thread's return addresses, for error messages: iOS code
// keeps a frame chain in r7, { saved r7, saved lr }.
std::string guestFrames(GuestMemory &mem) {
    std::string frames;
    Cpu *cpu = Runtime::currentCpu();
    if (!cpu) return frames;
    uint32_t fp = cpu->reg(7);
    for (int i = 0; i < 12 && fp && (fp & 3) == 0 && mem.isMapped(fp) && mem.isMapped(fp + 7); i++) {
        char frame[16];
        std::snprintf(frame, sizeof frame, " %08x", mem.read<uint32_t>(fp + 4));
        frames += frame;
        uint32_t next = mem.read<uint32_t>(fp);
        if (next <= fp) break;
        fp = next;
    }
    return frames;
}

// -methodSignatureForSelector: for guest classes that forward with their own
// -forwardInvocation:. As on iOS, NSObject's answers for the protocols a class
// adopts too, optional methods included; guest-only protocols are empty on the
// host, so their methods are looked up in the guest's protocol_t.
NSMethodSignature *shadowMethodSignature(id self, SEL _cmd, SEL sel) {
    Bridge &bridge = *Bridge::shared();
    Class super = object_getClass(self);
    while (bridge.isShadowClass(super)) super = class_getSuperclass(super);
    struct objc_super sup{self, super};
    auto sig = reinterpret_cast<NSMethodSignature *(*)(struct objc_super *, SEL, SEL)>(objc_msgSendSuper)(&sup, _cmd, sel);
    if (sig) return sig;
    ClassInfo *cls = bridge.classOf(bridge.toGuest(self));
    std::string types = cls ? bridge.guestProtocolTypes(cls, sel_getName(sel), true) : "";
    return types.empty() ? nil : [NSMethodSignature signatureWithObjCTypes:types.c_str()];
}

// Host KVC falls back to this when a key matches no method or host ivar.
// Guest ivars live in guest memory, so outlets connected to them land here.
// +allocWithZone: of a program's class that has an +initialize: the bridge runs +initialize at the program's first message to the
// class (ensureInitialized), and the host can make an instance before that. A nib creates its objects, then sets their
// bindings, which look for a value transformer that +initialize registers (DotMatrix). The host's +initialize is no
// place for it: looking up a method sends that one while the program's classes are being set up.
id shadowAllocWithZone(Class self, SEL _cmd, NSZone *zone) {
    Bridge &bridge = *Bridge::shared();
    bridge.ensureInitialized(bridge.classOf(bridge.toGuest((id)self)));
    Class above = self;  // the first class without this method, whose allocation is the one wanted
    while (above && class_getMethodImplementation(object_getClass(above), _cmd) == reinterpret_cast<IMP>(shadowAllocWithZone))
        above = class_getSuperclass(above);
    struct objc_super super = {(id)self, object_getClass(above)};
    return ((id(*)(struct objc_super *, SEL, NSZone *))objc_msgSendSuper)(&super, _cmd, zone);
}

void shadowSetValueForUndefinedKey(id self, SEL _cmd, id value, NSString *key) {
    Bridge &bridge = *Bridge::shared();
    GuestAddr guestSelf = bridge.toGuest(self);
    ClassInfo *cls = bridge.classOf(guestSelf);
    const GuestIvar *ivar = bridge.ivarForKey(cls, [key UTF8String]);
    // A number or BOOL field is set from the number object, as KVC unboxes it (nil is left to -setNilValueForKey:). ScopeBox sets the 24 fields of its vectorscope's lines by name.
    if (ivar && !ivar->type.empty() && [value respondsToSelector:@selector(doubleValue)] && std::strchr("cCBsSiIlLqQfd", ivar->type[0])) {
        GuestMemory &mem = bridge.runtime().mem();
        const GuestAddr slot = guestSelf + mem.read<uint32_t>(ivar->offsetVar);
        switch (ivar->type[0]) {
        case 'c': case 'C': case 'B': return mem.write<uint8_t>(slot, uint8_t([value intValue]));
        case 's': case 'S': return mem.write<uint16_t>(slot, uint16_t([value intValue]));
        case 'i': case 'l': case 'I': case 'L': return mem.write<uint32_t>(slot, uint32_t([value longLongValue]));
        case 'q': case 'Q': return mem.write<uint64_t>(slot, uint64_t([value longLongValue]));
        case 'f': return mem.write<float>(slot, [value floatValue]);
        case 'd': return mem.write<double>(slot, [value doubleValue]);
        }
    }
    if (!ivar || ivar->type.empty() || ivar->type[0] != '@') {
        // Not ours: let the first real host superclass raise as usual.
        // The first class above whose method is not this one. The object's class can be KVO's own subclass of a guest
        // class, which is no shadow class and inherits this method (Annotation Transcriber ran out of stack here).
        Class super = object_getClass(self);
        IMP here = class_getMethodImplementation(super, _cmd);
        while (super && (bridge.isShadowClass(super) || class_getMethodImplementation(super, _cmd) == here)) super = class_getSuperclass(super);
        struct objc_super sup{self, super};
        reinterpret_cast<void (*)(struct objc_super *, SEL, id, NSString *)>(objc_msgSendSuper)(&sup, _cmd, value, key);
        return;
    }
    GuestMemory &mem = bridge.runtime().mem();
    GuestAddr slot = guestSelf + mem.read<uint32_t>(ivar->offsetVar);
    GuestAddr old = mem.read<uint32_t>(slot);
    GuestAddr fresh = bridge.toGuest(value);
    // KVC's direct ivar access retains the new value, as on iOS.
    [value retain];
    mem.write<uint32_t>(slot, fresh);
    if (old) [bridge.toHost(old) release];
}

// Its reading side: -valueForKey: on a guest ivar no host method or ivar answers (Latrunculi reads its board's
// buttons, outlets btn101 and on, by name). An object is given as itself, a number or BOOL boxed, as KVC does.
id shadowValueForUndefinedKey(id self, SEL _cmd, NSString *key) {
    Bridge &bridge = *Bridge::shared();
    GuestAddr guestSelf = bridge.toGuest(self);
    ClassInfo *cls = bridge.classOf(guestSelf);
    const GuestIvar *ivar = bridge.ivarForKey(cls, [key UTF8String]);
    if (!ivar || ivar->type.empty()) {
        // The first class above whose method is not this one. The object's class can be KVO's own subclass of a guest
        // class, which is no shadow class and inherits this method (Annotation Transcriber ran out of stack here).
        Class super = object_getClass(self);
        IMP here = class_getMethodImplementation(super, _cmd);
        while (super && (bridge.isShadowClass(super) || class_getMethodImplementation(super, _cmd) == here)) super = class_getSuperclass(super);
        struct objc_super sup{self, super};
        return reinterpret_cast<id (*)(struct objc_super *, SEL, NSString *)>(objc_msgSendSuper)(&sup, _cmd, key);
    }
    GuestMemory &mem = bridge.runtime().mem();
    GuestAddr slot = guestSelf + mem.read<uint32_t>(ivar->offsetVar);
    switch (ivar->type[0]) {
    case '@': case '#': return bridge.toHost(mem.read<uint32_t>(slot));
    case 'c': return @(mem.read<int8_t>(slot));
    case 'C': case 'B': return @(mem.read<uint8_t>(slot));
    case 's': return @(mem.read<int16_t>(slot));
    case 'S': return @(mem.read<uint16_t>(slot));
    case 'i': case 'l': return @(mem.read<int32_t>(slot));
    case 'I': case 'L': return @(mem.read<uint32_t>(slot));
    case 'q': return @(mem.read<int64_t>(slot));
    case 'Q': return @(mem.read<uint64_t>(slot));
    case 'f': return @(mem.read<float>(slot));
    case 'd': return @(mem.read<double>(slot));
    }
    log("-valueForKey:%s: guest ivar of type %s not given", [key UTF8String], ivar->type.c_str());
    return nil;
}
}  // namespace

Bridge *Bridge::shared() { return sharedBridge; }

bool Bridge::isShadowClass(Class c) {
    std::lock_guard guard(lock_);
    auto it = byHostClass_.find(c);
    return it != byHostClass_.end() && it->second->isGuest;
}

namespace {
// The innermost bundle directory around a library: Foo.framework/Versions/A/Foo,
// Bar.plugin/Contents/MacOS/Bar; "" for a bare dylib. A version folder is no bundle, dot or not: Adobe AIR's is
// Versions/1.0, and the runtime, given that as its bundle's path, looked for Versions/1.0/Versions/1.0/Resources.
std::string bundleDirectoryOf(const std::string &path) {
    for (size_t slash = path.rfind('/'); slash != std::string::npos && slash > 0; slash = path.rfind('/', slash - 1)) {
        std::string dir = path.substr(0, slash);
        size_t parentSlash = dir.rfind('/');
        std::string name = dir.substr(parentSlash + 1);
        if (parentSlash != std::string::npos && parentSlash >= 9 && dir.compare(parentSlash - 9, 9, "/Versions") == 0) continue;
        if (size_t dot = name.find('.'); dot != std::string::npos && dot > 0) return dir;
    }
    return {};
}
}  // namespace

std::string Bridge::guestBundlePath(Class c) {
    GuestAddr addr;
    {
        std::lock_guard guard(lock_);
        auto it = byHostClass_.find(c);
        if (it == byHostClass_.end() || !it->second->isGuest) return {};
        addr = it->second->addr;
    }
    // The app's own classes are the main bundle's, which the host already answers.
    for (size_t i = 1; i < rt_.imageCount(); i++) {
        const Image &image = rt_.imageAt(i);
        if (image.contains(addr)) return bundleDirectoryOf(image.path);
    }
    return {};
}

std::vector<std::string> Bridge::guestBundlePaths() {
    std::vector<std::string> paths;
    for (size_t i = 1; i < rt_.imageCount(); i++)
        if (std::string dir = bundleDirectoryOf(rt_.imageAt(i).path); !dir.empty()) paths.push_back(dir);
    return paths;
}

namespace {
// AppKit and Foundation find a class's resources (a window controller's nib, a framework's
// strings) through +bundleForClass:, which answers the main bundle for a shadow class, as for
// any class it made at run time. A guest framework's classes get that framework's bundle, and
// +bundleWithIdentifier: finds the guest's frameworks, which the host never loaded.
NSBundle *(*hostBundleForClass)(id, SEL, Class);
NSBundle *bundleForClass(id self, SEL _cmd, Class cls) {
    if (Bridge *bridge = Bridge::shared()) {
        std::string path = bridge->guestBundlePath(cls);
        if (!path.empty())
            if (NSBundle *bundle = [NSBundle bundleWithPath:[NSString stringWithUTF8String:path.c_str()]]) return bundle;
    }
    return hostBundleForClass(self, _cmd, cls);
}
// A framework copied without its links (no Versions/Current, no Resources at its top: Geography Drive's Adobe AIR,
// as it is on the drive) has no Info.plist NSBundle can find; the identifier is then read from the Info.plist of
// its one version folder.
NSString *versionedIdentifier(NSString *root) {
    NSString *versions = [root stringByAppendingPathComponent:@"Versions"];
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:versions error:nil];
    NSString *found = nil;
    for (NSString *name in names) {
        if ([name hasPrefix:@"."] || [name isEqualToString:@"Current"]) continue;
        NSString *plist = [versions stringByAppendingPathComponent:[name stringByAppendingPathComponent:@"Resources/Info.plist"]];
        NSString *identifier = [NSDictionary dictionaryWithContentsOfFile:plist][@"CFBundleIdentifier"];
        if (!identifier) continue;
        if (found) return nil;  // more than one version: not guessed
        found = identifier;
    }
    return found;
}
NSBundle *(*hostBundleWithIdentifier)(id, SEL, NSString *);
NSBundle *bundleWithIdentifier(id self, SEL _cmd, NSString *identifier) {
    if (NSBundle *bundle = hostBundleWithIdentifier(self, _cmd, identifier)) return bundle;
    if (Bridge *bridge = Bridge::shared())
        for (const std::string &path : bridge->guestBundlePaths()) {
            NSBundle *bundle = [NSBundle bundleWithPath:[NSString stringWithUTF8String:path.c_str()]];
            if ([bundle.bundleIdentifier isEqualToString:identifier]) return bundle;
            if (bundle && !bundle.bundleIdentifier && [versionedIdentifier(bundle.bundlePath) isEqualToString:identifier])
                return bundle;
        }
    return nil;
}

// A bundle whose code is the guest's (an app's plug-in): the host can't load it, so -load and
// friends load it as a guest library, and its principal class is one of the guest's.
char guestBundleLoadedKey;
bool isGuestCode(NSString *path) {
    if (!path) return false;
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:path];
    NSData *head = [file readDataOfLength:4096];
    [file closeFile];
    if (head.length < 8) return false;
    const uint8_t *b = static_cast<const uint8_t *>(head.bytes);
    auto be32 = [&](size_t at) { return uint32_t(b[at]) << 24 | uint32_t(b[at + 1]) << 16 | uint32_t(b[at + 2]) << 8 | b[at + 3]; };
    auto le32 = [&](size_t at) { return uint32_t(b[at + 3]) << 24 | uint32_t(b[at + 2]) << 16 | uint32_t(b[at + 1]) << 8 | b[at]; };
#if defined(B32_GUEST_PPC)
    constexpr uint32_t kGuestCpu = 18;  // CPU_TYPE_POWERPC
    if (be32(0) == 0xfeedface) return be32(4) == kGuestCpu;
#else
    constexpr uint32_t kGuestCpu = 7;  // CPU_TYPE_I386
    if (le32(0) == 0xfeedface) return le32(4) == kGuestCpu;
#endif
    if (be32(0) != 0xcafebabe) return false;
    // A universal file the host has no slice of, with one for the guest.
    bool guest = false;
    for (uint32_t i = 0, n = be32(4); i < n && 8 + i * 20 + 8 <= head.length; i++) {
        uint32_t cpu = be32(8 + i * 20);
        if (cpu == 0x0100000c) return false;  // arm64
        guest |= cpu == kGuestCpu;
    }
    return guest;
}
bool isGuestBundle(NSBundle *bundle) { return Bridge::shared() && isGuestCode(bundle.executablePath); }
bool loadGuestBundle(NSBundle *bundle) {
    if (objc_getAssociatedObject(bundle, &guestBundleLoadedKey)) return true;
    Runtime &rt = Bridge::shared()->runtime();
    uint32_t handle = rt.openLibrary(bundle.executablePath.UTF8String, Runtime::threadCpu());
    if (!handle) {
        log("can't load the guest code of bundle %s", bundle.bundlePath.UTF8String);
        return false;
    }
    objc_setAssociatedObject(bundle, &guestBundleLoadedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return true;
}
BOOL (*hostLoadAndReturnError)(NSBundle *, SEL, NSError **);
BOOL loadAndReturnError(NSBundle *self, SEL _cmd, NSError **error) {
    if (!isGuestBundle(self)) return hostLoadAndReturnError(self, _cmd, error);
    if (loadGuestBundle(self)) return YES;
    if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSExecutableLoadError userInfo:nil];
    return NO;
}
BOOL (*hostLoad)(NSBundle *, SEL);
BOOL load(NSBundle *self, SEL _cmd) { return isGuestBundle(self) ? loadGuestBundle(self) : hostLoad(self, _cmd); }
BOOL (*hostIsLoaded)(NSBundle *, SEL);
BOOL isLoaded(NSBundle *self, SEL _cmd) {
    return objc_getAssociatedObject(self, &guestBundleLoadedKey) ? YES : hostIsLoaded(self, _cmd);
}
Class (*hostPrincipalClass)(NSBundle *, SEL);
Class principalClass(NSBundle *self, SEL _cmd) {
    if (!isGuestBundle(self)) return hostPrincipalClass(self, _cmd);
    if (!loadGuestBundle(self)) return Nil;
    NSString *name = [self objectForInfoDictionaryKey:@"NSPrincipalClass"];
    return name ? NSClassFromString(name) : Nil;
}
Class (*hostClassNamed)(NSBundle *, SEL, NSString *);
Class classNamed(NSBundle *self, SEL _cmd, NSString *name) {
    if (!isGuestBundle(self)) return hostClassNamed(self, _cmd, name);
    return loadGuestBundle(self) ? NSClassFromString(name) : Nil;
}
template <typename Fn> void hookInstanceMethod(SEL sel, Fn replacement, Fn &original) {
    Method m = class_getInstanceMethod([NSBundle class], sel);
    original = reinterpret_cast<Fn>(method_getImplementation(m));
    method_setImplementation(m, reinterpret_cast<IMP>(replacement));
}

[[maybe_unused]] const bool bundleLookupsHooked = [] {
    hookInstanceMethod(@selector(loadAndReturnError:), loadAndReturnError, hostLoadAndReturnError);
    hookInstanceMethod(@selector(load), load, hostLoad);
    hookInstanceMethod(@selector(isLoaded), isLoaded, hostIsLoaded);
    hookInstanceMethod(@selector(principalClass), principalClass, hostPrincipalClass);
    hookInstanceMethod(@selector(classNamed:), classNamed, hostClassNamed);
    Method m = class_getClassMethod([NSBundle class], @selector(bundleForClass:));
    hostBundleForClass = reinterpret_cast<NSBundle *(*)(id, SEL, Class)>(method_getImplementation(m));
    method_setImplementation(m, reinterpret_cast<IMP>(bundleForClass));
    m = class_getClassMethod([NSBundle class], @selector(bundleWithIdentifier:));
    hostBundleWithIdentifier = reinterpret_cast<NSBundle *(*)(id, SEL, NSString *)>(method_getImplementation(m));
    method_setImplementation(m, reinterpret_cast<IMP>(bundleWithIdentifier));
    return true;
}();
}  // namespace

#if defined(B32_GUEST_MAC)
namespace {
// AppKit connects a nib's outlet through a setter or a real ivar, and never
// asks KVC, so an outlet that's only a guest ivar gets a made-up setter on the
// shadow class. As on the Mac, it doesn't retain an outlet: the nib owns its objects. Key-value coding finds the same
// setter for a key named as the ivar (setValue:forKey:@"_filtersArray" calls set_filtersArray:), and its direct ivar
// access retained the new value and released the old, so outside a nib's outlet connection the setter does that
// (WaveInsight DVD Creator binds an array controller's content to an ivar, and the arrays the controller set there
// were freed).
thread_local int connectingOutlets = 0;
void (*hostEstablishConnection)(id, SEL) = nullptr;
void outletEstablishConnection(id self, SEL _cmd) {
    connectingOutlets++;
    hostEstablishConnection(self, _cmd);
    connectingOutlets--;
}
[[maybe_unused]] const bool outletConnectionsHooked = [] {
    if (Class connector = NSClassFromString(@"NSNibOutletConnector"))
        if (Method m = class_getInstanceMethod(connector, sel_registerName("establishConnection"))) {
            hostEstablishConnection = reinterpret_cast<void (*)(id, SEL)>(method_getImplementation(m));
            class_replaceMethod(connector, sel_registerName("establishConnection"),
                                reinterpret_cast<IMP>(outletEstablishConnection), method_getTypeEncoding(m));
        }
    return true;
}();
void shadowOutletSetter(id self, SEL _cmd, id value) {
    Bridge &bridge = *Bridge::shared();
    std::string name = sel_getName(_cmd);  // "setWindow:"
    std::string asWritten = name.substr(3, name.size() - 4), key = asWritten;
    key[0] = char(std::tolower(key[0]));
    GuestAddr guestSelf = bridge.toGuest(self);
    ClassInfo *cls = bridge.classOf(guestSelf);
    // An ivar whose name starts with a capital (Game Maker's OGLView) is set by its name as written: lowered, the
    // key (oGLView) names nothing.
    const GuestIvar *ivar = bridge.ivarForKey(cls, asWritten);
    if (!ivar || ivar->name.empty() || std::tolower(ivar->name[ivar->name[0] == '_']) == ivar->name[ivar->name[0] == '_'])
        if (const GuestIvar *lowered = bridge.ivarForKey(cls, key)) ivar = lowered;
    if (ivar) {
        GuestMemory &mem = bridge.runtime().mem();
        GuestAddr slot = guestSelf + mem.read<uint32_t>(ivar->offsetVar);
        GuestAddr old = mem.read<uint32_t>(slot);
        if (connectingOutlets) {
            mem.write<uint32_t>(slot, bridge.toGuest(value));
            return;
        }
        [value retain];
        mem.write<uint32_t>(slot, bridge.toGuest(value));
        if (old) [bridge.toHost(old) release];
    }
}

// -mutableArrayValueForKey: gives a proxy of one kind for a key with a setter and of another for a field alone. Through a
// setter, each addition replaces the array with a changed copy, and an addition to nil throws. On a field, the array itself
// changes, and an addition to nil makes it. The setter above is no part of the program, so with it the proxy acts on the
// field. Movie Effects leaves its list of effects nil for an array controller's first addition to make, and it stayed empty.
NSMutableArray *fieldArray(id proxy, bool make) {
    static const Ivar containerIvar = class_getInstanceVariable(NSClassFromString(@"NSKeyValueSlowMutableArray"), "_container");
    static const Ivar keyIvar = class_getInstanceVariable(NSClassFromString(@"NSKeyValueSlowMutableArray"), "_key");
    id container = containerIvar ? object_getIvar(proxy, containerIvar) : nil;
    NSString *key = keyIvar ? object_getIvar(proxy, keyIvar) : nil;
    if (!container || !key.length) return nil;
    NSString *setter = [NSString stringWithFormat:@"set%@%@:", [key substringToIndex:1].uppercaseString, [key substringFromIndex:1]];
    // -class, as an observed object has a class of Foundation's over its own, with a setter of its own.
    if (class_getMethodImplementation([container class], NSSelectorFromString(setter)) != reinterpret_cast<IMP>(shadowOutletSetter)) return nil;
    Bridge &bridge = *Bridge::shared();
    const GuestAddr guest = bridge.toGuest(container);
    const GuestIvar *ivar = bridge.ivarForKey(bridge.classOf(guest), key.UTF8String);
    if (!ivar) return nil;
    GuestMemory &mem = bridge.runtime().mem();
    const GuestAddr slot = guest + mem.read<uint32_t>(ivar->offsetVar);
    id array = bridge.toHost(mem.read<uint32_t>(slot));
    if (!array && make) {
        array = [[NSMutableArray alloc] init];  // the field's
        mem.write<uint32_t>(slot, bridge.toGuest(array));
    }
    return [array isKindOfClass:[NSMutableArray class]] ? array : nil;
}
template <bool Make, typename... A>
void actOnField(const char *name) {
    Class proxy = NSClassFromString(@"NSKeyValueSlowMutableArray");
    SEL sel = sel_registerName(name);
    Method m = proxy ? class_getInstanceMethod(proxy, sel) : nullptr;
    if (!m) return;
    auto host = reinterpret_cast<void (*)(id, SEL, A...)>(method_getImplementation(m));
    class_replaceMethod(proxy, sel, imp_implementationWithBlock(^(id self, A... args) {
        if (NSMutableArray *array = fieldArray(self, Make)) return reinterpret_cast<void (*)(id, SEL, A...)>(objc_msgSend)(array, sel, args...);
        host(self, sel, args...);
    }), method_getTypeEncoding(m));
}
[[maybe_unused]] const bool fieldArraysHooked = [] {
    actOnField<true, id>("addObject:");
    actOnField<true, id, NSUInteger>("insertObject:atIndex:");
    actOnField<true, NSArray *, NSIndexSet *>("insertObjects:atIndexes:");
    actOnField<false>("removeLastObject");
    actOnField<false, NSUInteger>("removeObjectAtIndex:");
    actOnField<false, NSIndexSet *>("removeObjectsAtIndexes:");
    actOnField<false, NSUInteger, id>("replaceObjectAtIndex:withObject:");
    actOnField<false, NSIndexSet *, NSArray *>("replaceObjectsAtIndexes:withObjects:");
    return true;
}();
}  // namespace
#endif

#if defined(B32_GUEST_MAC)
namespace {
// AppKit stopped calling -lockFocus when it draws a view (10.14), and OpenGL
// views of the era override it to attach their context (Apple's own samples
// do). A guest view with a -lockFocus gets it before it first draws in a
// window: once, since calling it on every draw makes AppKit redraw forever.
char lockedWindowKey;
void shadowViewWillDraw(id self, SEL _cmd) {
    Bridge &bridge = *Bridge::shared();
    id window = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(self, sel_registerName("window"));
    if (window && objc_getAssociatedObject(self, &lockedWindowKey) != window) {
        objc_setAssociatedObject(self, &lockedWindowKey, window, OBJC_ASSOCIATION_ASSIGN);
        bridge.send(bridge.toGuest(self), "lockFocus");
        reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(self, sel_registerName("unlockFocus"));
    }
    Class super = object_getClass(self);
    while (bridge.isShadowClass(super)) super = class_getSuperclass(super);
    struct objc_super sup{self, super};
    reinterpret_cast<void (*)(struct objc_super *, SEL)>(objc_msgSendSuper)(&sup, _cmd);
}
}  // namespace
#endif

void Bridge::addViewWillDrawForLockFocus(ClassInfo *cls) {
#if defined(B32_GUEST_MAC)
    Class shadow = cls->host;
    if (Class view = NSClassFromString(@"NSView"); shadow && view && [shadow isSubclassOfClass:view] &&
                                                   cls->methods.count(guestSel("lockFocus")) &&
                                                   !cls->methods.count(guestSel("viewWillDraw")))
        class_addMethod(shadow, sel_registerName("viewWillDraw"), reinterpret_cast<IMP>(shadowViewWillDraw), "v@:");
#else
    (void)cls;
#endif
}

const GuestIvar *Bridge::ivarForKey(ClassInfo *cls, const std::string &key) {
    for (ClassInfo *c = cls; c && c->isGuest; c = c->super)
        for (const auto &ivar : c->ivars)
            if (ivar.name == key || ivar.name == "_" + key) return &ivar;
    return nullptr;
}

Bridge::Bridge(Runtime &rt) : rt_(rt) {
    sharedBridge = this;
    handleObjects_.push_back(nil);  // handle 0 is never valid
    handleGuests_.push_back(0);
    emptyCache_ = rt_.heap().calloc(1, 16);
    cfstringIsa_ = rt_.heap().calloc(1, 32);
    nsstringIsa_ = rt_.heap().calloc(1, 32);
}

// --- selectors --------------------------------------------------------------

GuestAddr Bridge::guestSel(const char *name) {
    std::lock_guard guard(lock_);
    if (auto it = selByName_.find(name); it != selByName_.end()) return it->second;
    GuestAddr addr = rt_.internString(name);
    selByName_.emplace(name, addr);
    nameBySel_.emplace(addr, name);
    return addr;
}

GuestAddr Bridge::guestSel(SEL sel) { return guestSel(sel_getName(sel)); }

const char *Bridge::selName(GuestAddr sel) {
    std::lock_guard guard(lock_);
    if (auto it = nameBySel_.find(sel); it != nameBySel_.end()) return it->second.c_str();
    // Not interned (a selector string the guest built itself): intern it now.
    return nameBySel_.find(guestSel(rt_.mem().cstr(sel)))->second.c_str();
}

const char *Bridge::internedSelName(GuestAddr sel) {
    std::lock_guard guard(lock_);
    auto it = nameBySel_.find(sel);
    return it == nameBySel_.end() ? nullptr : it->second.c_str();
}

SEL Bridge::hostSel(GuestAddr sel) { return sel_registerName(selName(sel)); }

// --- classes ----------------------------------------------------------------

GuestAddr Bridge::resolveDataSymbol(const std::string &symbol) {
    static const std::string classPrefix = "_OBJC_CLASS_$_", metaPrefix = "_OBJC_METACLASS_$_";
    if (symbol.compare(0, classPrefix.size(), classPrefix) == 0)
        return stubForName(symbol.substr(classPrefix.size()))->addr;
    if (symbol.compare(0, metaPrefix.size(), metaPrefix) == 0)
        return stubForName(symbol.substr(metaPrefix.size()))->meta->addr;
    if (symbol == "__objc_empty_cache" || symbol == "__objc_empty_vtable") return emptyCache_;
    if (symbol == "___CFConstantStringClassReference") return cfstringIsa_;
    if (symbol == "__NSConstantStringClassReference") return nsstringIsa_;
    return 0;
}

namespace {
// Whether `address` lies in a data (not code) segment of a loaded image.
bool inDataSegment(const void *address) {
    Dl_info info;
    if (!dladdr(address, &info) || !info.dli_fbase) return false;
    auto *header = static_cast<const mach_header_64 *>(info.dli_fbase);
    auto cmd = reinterpret_cast<const uint8_t *>(header + 1);
    uintptr_t slide = 0;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        auto *lc = reinterpret_cast<const load_command *>(cmd);
        if (lc->cmd == LC_SEGMENT_64) {
            auto *seg = reinterpret_cast<const segment_command_64 *>(cmd);
            if (std::strcmp(seg->segname, "__TEXT") == 0) slide = uintptr_t(header) - seg->vmaddr;
        }
        cmd += lc->cmdsize;
    }
    cmd = reinterpret_cast<const uint8_t *>(header + 1);
    auto addr = uintptr_t(address);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        auto *lc = reinterpret_cast<const load_command *>(cmd);
        if (lc->cmd == LC_SEGMENT_64) {
            auto *seg = reinterpret_cast<const segment_command_64 *>(cmd);
            if (addr >= seg->vmaddr + slide && addr < seg->vmaddr + slide + seg->vmsize)
                return std::strcmp(seg->segname, "__TEXT") != 0;
        }
        cmd += lc->cmdsize;
    }
    return false;
}

// Whether `cls` is a registered class or metaclass, decided without asking
// the runtime about it: for a non-object (C++ typeinfo, whose first word is a
// vtable) that would crash.
bool isRegisteredClass(Class cls) {
    static std::mutex lock;
    static std::unordered_set<Class> classes;
    static int known = 0;
    std::lock_guard guard(lock);
    if (classes.count(cls)) return true;
    int count = objc_getClassList(nullptr, 0);
    if (count == known) return false;
    std::vector<Class> list(size_t(count) + 64);
    count = objc_getClassList(list.data(), int(list.size()));
    for (int i = 0; i < count; i++) {
        classes.insert(list[size_t(i)]);
        classes.insert(object_getClass(list[size_t(i)]));
    }
    known = count;
    return classes.count(cls) != 0;
}

// Whether `p` is plausibly an ObjC object: a tagged pointer, or memory whose
// class the runtime knows.
bool looksLikeObject(void *p) {
    if (!p) return false;
    if (isTaggedPointer((id)p)) return true;
    if ((uintptr_t(p) & 7) != 0) return false;
    Dl_info info;
    bool inImage = dladdr(p, &info) != 0;
    if (!inImage && !malloc_zone_from_ptr(p)) return false;
    // Code (a function pointer variable such as libxml2's xmlFree) isn't an object.
    if (inImage && !inDataSegment(p)) return false;
    // The class from the isa word, masked as the arm64 runtime does, checked
    // before the runtime is asked anything about it.
    constexpr uintptr_t kIsaMask = 0x0000000ffffffff8;
    auto cls = reinterpret_cast<Class>(*static_cast<uintptr_t *>(p) & kIsaMask);
    return isRegisteredClass(cls);
}
}  // namespace

namespace {
bool endsWith(const std::string &s, const char *suffix) {
    size_t n = std::strlen(suffix);
    return s.size() >= n && s.compare(s.size() - n, n, suffix) == 0;
}
// QuickTime's functions whose names end as a string constant's do (QTMetaDataGetItemCountWithKey, QTVisualContextGetAttribute). RoadMovie called
// the first as data.
bool isQuickTimeFunction(const std::string &symbol) {
    if (symbol.compare(0, 3, "_QT") != 0) return false;
    for (const char *verb : {"MetaData", "Get", "SetAttribute", "SetName", "Register", "Unregister", "Find", "Insert", "Delete", "PostNotification", "ProcessNotification"})
        if (symbol.find(verb) != std::string::npos) return true;
    return false;
}
// QTKit's string constants (its headers' QTKIT_EXTERN NSString * const) apart from the ones ending in Attribute, Key and Notification.
// Taken for functions, their variables were a stub's code: Annotation Transcriber's aperture mode was the object 0x9090c3f4.
bool isQTKitString(const std::string &symbol) {
    for (const char *start : {"_QTMovieApertureMode", "_QTMovieChapter", "_QTMovieExport", "_QTMovieFlatten", "_QTMovieFrameImage", "_QTMediaType",
                              "_QTMediaCharacteristic", "_QTMoviePasteboardType", "_QTKitErrorDomain", "_QTAddImageCodec"})
        if (symbol.rfind(start, 0) == 0) return true;
    return symbol.compare(0, 8, "_QTMovie") == 0 &&
           (endsWith(symbol, "NotificationParameter") || endsWith(symbol, "Binding") || endsWith(symbol, "Exception") || endsWith(symbol, "Attribute"));
}
}  // namespace

GuestAddr Bridge::resolveHostConstant(const std::string &symbol) {
    if (symbol.size() < 2 || symbol[0] != '_') return 0;
    // C++ symbols (typeinfo, vtables) aren't ObjC objects, and their first
    // word would crash the runtime's class lookup.
    if (symbol.compare(0, 3, "__Z") == 0) return 0;
    if (isQuickTimeFunction(symbol)) return 0;
    void *address = dlsym(RTLD_DEFAULT, symbol.c_str() + 1);
    void *value = nullptr;
    if (address && inDataSegment(address)) {
        value = *static_cast<void **>(address);
        // CoreMIDI sets its property names at the first call of it, one with no object too (pMix's MIDI driver).
        if (!value && symbol.rfind("_kMIDI", 0) == 0) {
            using GetString = int32_t (*)(uint32_t, CFStringRef, CFStringRef *);
            if (auto get = (GetString)dlsym(RTLD_DEFAULT, "MIDIObjectGetStringProperty")) {
                CFStringRef none = nullptr;
                get(0, CFSTR("name"), &none);
                value = *static_cast<void **>(address);
            }
        }
        if (!looksLikeObject(value)) return 0;
    } else if (!address && (endsWith(symbol, "Notification") || endsWith(symbol, "Key") ||
                            (symbol.compare(0, 3, "_QT") == 0 && endsWith(symbol, "Attribute")) || isQTKitString(symbol))) {
        // Gone from the host (MPMoviePlayerContentPreloadDidFinishNotification):
        // such names have always been strings equal to the symbol's name.
        value = [[NSString alloc] initWithUTF8String:symbol.c_str() + 1];
        log("host has no %s; using a string of its name", symbol.c_str() + 1);
    } else {
        return 0;
    }
    std::lock_guard guard(lock_);
    if (auto it = hostConstants_.find(symbol); it != hostConstants_.end()) return it->second;
    GuestAddr variable = rt_.heap().calloc(1, 4);
    rt_.mem().write<uint32_t>(variable, toGuest((id)value));
    hostConstants_.emplace(symbol, variable);
    return variable;
}

ClassInfo *Bridge::stubForName(const std::string &name) {
    std::lock_guard guard(lock_);
    if (auto it = stubsByName_.find(name); it != stubsByName_.end()) return it->second;
    // A class Mac Catalyst lacks or doesn't support (UIAlertView) can have a
    // compat replacement named B32Compat_<name>, which the guest gets instead.
    Class host = objc_getClass(("B32Compat_" + name).c_str());
    if (!host) host = objc_getClass(name.c_str());
    if (!host) log("class %s doesn't exist on the host; messages to it will fail", name.c_str());
    // A name that finds a class the bridge already knows: a guest class's
    // shadow under its demangled Swift name ("Module.Class"), say.
    if (host)
        if (auto it = byHostClass_.find(host); it != byHostClass_.end()) return it->second;
    return makeStub(host, name);
}

ClassInfo *Bridge::stubFor(Class hostClass) {
    std::lock_guard guard(lock_);
    if (auto it = byHostClass_.find(hostClass); it != byHostClass_.end()) return it->second;
    return makeStub(hostClass, class_getName(hostClass));
}

ClassInfo *Bridge::makeStub(Class host, const std::string &name) {
    if (host && class_isMetaClass(host)) fatal("makeStub called with metaclass %s", name.c_str());
    ClassInfo *superInfo = nullptr;
    if (host)
        if (Class super = class_getSuperclass(host)) superInfo = stubFor(super);

    auto *cls = new ClassInfo;
    auto *meta = new ClassInfo;
    cls->name = meta->name = name;
    meta->isMeta = true;
    cls->meta = meta;
    meta->instance = cls;
    cls->host = host;
    meta->host = host ? object_getClass(host) : nullptr;
    cls->super = superInfo;
    // A root metaclass's superclass is the root class itself.
    meta->super = superInfo ? superInfo->meta : cls;

    GuestMemory &mem = rt_.mem();
    // As long as the Objective-C 1 runtime's struct objc_class (objc-class.h, 10.4u SDK: isa, super_class, name,
    // version, info, instance_size, ivars, methodLists, cache, protocols; 40 bytes on i386), with the name, info
    // (CLS_CLASS 1, CLS_META 2) and instance size filled in: code of that time reads them from the record itself
    // (PyObjC 1.x's _objc.so, cls->name, in Ren'Py's games). The modern class_t fields Bridge32 reads (isa, super)
    // are at the same offsets.
    constexpr uint32_t kLegacyClassSize = 40, kLegacyName = 8, kLegacyInfo = 16, kLegacyInstanceSize = 20;
    cls->addr = rt_.heap().calloc(1, kLegacyClassSize);
    meta->addr = rt_.heap().calloc(1, kLegacyClassSize);
    {
        GuestAddr nameString = rt_.internString(name);
        rt_.mem().write<uint32_t>(cls->addr + kLegacyName, nameString);
        rt_.mem().write<uint32_t>(meta->addr + kLegacyName, nameString);
        rt_.mem().write<uint32_t>(cls->addr + kLegacyInfo, 0x1);
        rt_.mem().write<uint32_t>(meta->addr + kLegacyInfo, 0x2);
        rt_.mem().write<uint32_t>(cls->addr + kLegacyInstanceSize, cls->instanceSize);
        rt_.mem().write<uint32_t>(meta->addr + kLegacyInstanceSize, kLegacyClassSize);
    }
    ClassInfo *rootMeta = meta;
    while (rootMeta->super && rootMeta->super->isMeta) rootMeta = rootMeta->super;
    mem.write<uint32_t>(cls->addr + layout32::kClassIsa, meta->addr);
    mem.write<uint32_t>(cls->addr + layout32::kClassSuper, superInfo ? superInfo->addr : 0);
    mem.write<uint32_t>(meta->addr + layout32::kClassIsa, rootMeta->addr);
    mem.write<uint32_t>(meta->addr + layout32::kClassSuper, meta->super->addr);

    classes_[cls->addr] = cls;
    classes_[meta->addr] = meta;
    if (host) {
        byHostClass_[host] = cls;
        byHostClass_[meta->host] = meta;
    }
    stubsByName_[name] = cls;
    return cls;
}

ClassInfo *Bridge::classNamed(const std::string &name) {
    {
        std::lock_guard guard(lock_);
        for (auto &[addr, info] : classes_)
            if (info->isGuest && !info->isMeta && info->name == name) return info;
    }
    if (!objc_getClass(name.c_str())) return nullptr;
    return stubForName(name);
}

ClassInfo *Bridge::classInfo(GuestAddr cls) {
    std::lock_guard guard(lock_);
    auto it = classes_.find(cls);
    return it == classes_.end() ? nullptr : it->second;
}

ClassInfo *Bridge::classOf(GuestAddr object) {
    GuestAddr isa = rt_.mem().read<uint32_t>(object);
    if (isa == cfstringIsa_ || isa == nsstringIsa_) return stubForName("NSString");
    return classInfo(isa);
}

bool Bridge::hostClassChanged(GuestAddr object, ClassInfo *cls) {
    std::lock_guard guard(lock_);
    auto it = handleByGuest_.find(object);
    if (it == handleByGuest_.end()) return false;
    id host = handleObjects_[it->second];
    if (!host) return false;
    Class now = object_getClass(host);
    if (now == cls->host) return false;
    // The guest wrote a subclass into the isa itself, and the host object is still of an ancestor class: Adobe AIR
    // 3.6's -[NSMenuItem swizzleIsa] stores AIR_PlayerContentMenuItem in an AppKit menu item's isa with no call to
    // object_setClass, and Fatty Maze's next arrow key sent -platformMenuItem to the host NSMenuItem. The host object
    // moves to the subclass's host class, as object_setClass moves it, when that is no larger.
    for (Class k = class_getSuperclass(cls->host); k; k = class_getSuperclass(k))
        if (k == now) {
            if (class_getInstanceSize(cls->host) > class_getInstanceSize(now)) break;
            object_setClass(host, cls->host);
            return false;
        }
    return true;
}

void Bridge::setupImage(const Image &image) {
    GuestMemory &mem = rt_.mem();
    settingUp_ = true;

    bool hasCfstrings = false;
    for (const auto &s : image.sections) {
        if (s.name == "__cfstring" || (s.segment == "__OBJC" && s.name == "__cstring_object")) {
            cfstringSections_.push_back({s.addr, s.addr + s.size});
            if (s.name == "__cfstring") hasCfstrings = true;
        }
        // Unique selector references: each points at a name string.
        if (s.name == "__objc_selrefs")
            for (uint32_t off = 0; off < s.size; off += 4)
                mem.write<uint32_t>(s.addr + off, guestSel(mem.cstr(mem.read<uint32_t>(s.addr + off))));
    }

    // An older compiler left @"..." among the image's other data: a 16-byte { isa, flags, bytes,
    // length } whose isa the loader bound to ___CFConstantStringClassReference, with 0x7c8 (bytes)
    // or 0x7d0 (UTF-16) for flags.
    if (!hasCfstrings)
        for (const auto &s : image.sections) {
            if (s.segment != "__DATA" || s.name == "__bss" || s.name == "__common") continue;
            for (uint32_t off = 0; off + 16 <= s.size; off += 4) {
                if (mem.read<uint32_t>(s.addr + off) != cfstringIsa_) continue;
                uint32_t flags = mem.read<uint32_t>(s.addr + off + 4);
                if (flags == 0x7c8 || flags == 0x7d0) looseCfstrings_.insert(s.addr + off);
            }
        }

    // Protocols (protocol_t { isa, name, ... }): by address, for converting
    // @protocol(...) to the host's protocol of the same name.
    if (const Section *list = image.section("__DATA", "__objc_protolist"))
        for (uint32_t off = 0; off < list->size; off += 4) {
            GuestAddr proto = mem.read<uint32_t>(list->addr + off);
            std::string name = mem.cstr(mem.read<uint32_t>(proto + 4));
            guestProtocols_[proto] = name;
            guestProtocolByName_.emplace(name, proto);
        }

    if (const Section *list = image.section("__DATA", "__objc_classlist"))
        for (uint32_t off = 0; off < list->size; off += 4) realizeGuestClass(mem.read<uint32_t>(list->addr + off));

    if (const Section *list = image.section("__DATA", "__objc_catlist")) {
        for (uint32_t off = 0; off < list->size; off += 4) {
            GuestAddr cat = mem.read<uint32_t>(list->addr + off);
            GuestAddr target = mem.read<uint32_t>(cat + layout32::kCategoryClass);
            ClassInfo *cls = classInfo(target);
            if (!cls) cls = realizeGuestClass(target);
            addCategoryMethods(cls, mem.cstr(mem.read<uint32_t>(cat + layout32::kCategoryName)),
                               mem.read<uint32_t>(cat + layout32::kCategoryInstanceMethods),
                               mem.read<uint32_t>(cat + layout32::kCategoryClassMethods));
        }
    }

#if defined(B32_GUEST_MAC)
    setupLegacyImage(image);
#endif

    settingUp_ = false;
    for (const auto &r : deferredResolvers_) installTrampoline(r.target, r.sel, r.method, r.owner);
    deferredResolvers_.clear();
}

void Bridge::addCategoryMethods(ClassInfo *cls, const char *category, GuestAddr instanceMethods, GuestAddr classMethods) {
    for (auto [info, methods] : {std::pair{cls, instanceMethods}, std::pair{cls->meta, classMethods}}) {
        if (!methods) continue;
        ClassInfo staging;
        addGuestMethods(&staging, methods);
        for (auto &[sel, method] : staging.methods) {
            info->methods[sel] = method;
            methodOwners_[method.entry] = {info, sel};  // not the temporary staging class
            if (selName(sel) == std::string("load") && info->isMeta) loadMethods_.push_back({info->instance, method.imp});
            // Host code must see the category too.
            // The bridge runs +initialize itself (ensureInitialized).
            if (info->host && !(info->isMeta && selName(sel) == std::string("initialize")))
                installTrampoline(info->host, sel, method, info);
        }
    }
    log("category %s(%s) loaded", cls->name.c_str(), category);
}

void Bridge::addGuestMethods(ClassInfo *info, GuestAddr list) {
    GuestMemory &mem = rt_.mem();
    uint32_t entsize = mem.read<uint32_t>(list) & ~3u;
    uint32_t count = mem.read<uint32_t>(list + 4);
    for (uint32_t i = 0; i < count; i++) {
        GuestAddr m = list + 8 + i * entsize;
        GuestAddr sel = guestSel(mem.cstr(mem.read<uint32_t>(m)));
        // Swift 4 leaves some methods' type encodings out (NULL).
        GuestAddr types = mem.read<uint32_t>(m + 4);
        info->methods[sel] = GuestMethod{mem.read<uint32_t>(m + 8), types ? mem.cstr(types) : "", m};
        methodOwners_[m] = {info, sel};
    }
}

ClassInfo *Bridge::realizeGuestClass(GuestAddr addr) {
    std::lock_guard guard(lock_);
    if (ClassInfo *existing = classInfo(addr)) return existing;
    GuestMemory &mem = rt_.mem();

    GuestAddr superAddr = mem.read<uint32_t>(addr + layout32::kClassSuper);
    // A root class of the app's own (no superclass) works between guest
    // objects; with no host ancestor it gets no shadow class.
    ClassInfo *super = superAddr ? classInfo(superAddr) : nullptr;
    if (superAddr && !super) super = realizeGuestClass(superAddr);

    GuestAddr metaAddr = mem.read<uint32_t>(addr + layout32::kClassIsa);
    GuestAddr ro = mem.read<uint32_t>(addr + layout32::kClassData) & ~3u;
    GuestAddr metaRo = mem.read<uint32_t>(metaAddr + layout32::kClassData) & ~3u;

    auto *cls = new ClassInfo;
    auto *meta = new ClassInfo;
    cls->addr = addr;
    meta->addr = metaAddr;
    cls->ro = ro;
    meta->ro = metaRo;
    cls->name = meta->name = mem.cstr(mem.read<uint32_t>(ro + layout32::kRoName));
    cls->isGuest = meta->isGuest = true;
    meta->isMeta = true;
    cls->meta = meta;
    meta->instance = cls;
    cls->super = super;
    meta->super = super ? super->meta : cls;  // a root metaclass's superclass is its class
    if (mem.read<uint32_t>(ro + layout32::kRoFlags) & layout32::kRoMeta) fatal("class list entry is a metaclass");

    // Ivars stay where the guest compiler put them (newer compilers hardcode
    // offsets past NSObject), so the guest half is the guest's instance size;
    // bytes for host superclass ivars just go unused.
    uint32_t instanceSize = mem.read<uint32_t>(ro + layout32::kRoInstanceSize);
    GuestAddr ivars = mem.read<uint32_t>(ro + layout32::kRoIvars);
    // ivar_list_t { entsize, count, ivar_t { offset *, name, type, alignment (log2), size } }
    uint32_t entsize = ivars ? mem.read<uint32_t>(ivars) : 0, count = ivars ? mem.read<uint32_t>(ivars + 4) : 0;
    // A guest superclass may be bigger than this class's compiler knew (its
    // ivars were private to its own file): slide this class's ivars past it,
    // as the iOS runtime does when it realizes the class.
    uint32_t instanceStart = mem.read<uint32_t>(ro + layout32::kRoInstanceStart);
    if (super && super->isGuest && super->instanceSize > instanceStart) {
        uint32_t align = 1;
        for (uint32_t i = 0; i < count; i++) {
            uint32_t log2 = mem.read<uint32_t>(ivars + 8 + i * entsize + 12);
            align = std::max(align, log2 == ~0u ? 4u : 1u << log2);
        }
        uint32_t slide = (super->instanceSize - instanceStart + align - 1) / align * align;
        for (uint32_t i = 0; i < count; i++)
            if (GuestAddr offset = mem.read<uint32_t>(ivars + 8 + i * entsize))
                mem.write<uint32_t>(offset, mem.read<uint32_t>(offset) + slide);
        instanceSize += slide;
    }
    cls->instanceSize = std::max(instanceSize, kObjectHeaderSize);
    if (ivars) {
        for (uint32_t i = 0; i < count; i++) {
            GuestAddr ivar = ivars + 8 + i * entsize;
            GuestAddr name = mem.read<uint32_t>(ivar + 4), type = mem.read<uint32_t>(ivar + 8);
            cls->ivars.push_back({name ? mem.cstr(name) : "", mem.read<uint32_t>(ivar), type ? mem.cstr(type) : "", ivar});
        }
    }

    if (GuestAddr methods = mem.read<uint32_t>(ro + layout32::kRoMethods)) addGuestMethods(cls, methods);
    if (GuestAddr methods = mem.read<uint32_t>(metaRo + layout32::kRoMethods)) addGuestMethods(meta, methods);
    finishGuestClass(cls);
    return cls;
}

void Bridge::finishGuestClass(ClassInfo *cls) {
    ClassInfo *meta = cls->meta;
    stubSdkClass(*this, rt_, cls);  // ads, analytics and crash reporters compiled into the app
    if (GuestAddr protocols = rt_.mem().read<uint32_t>(cls->ro + layout32::kRoProtocols))
        guestClassProtocols_[cls->addr].push_back(protocols);

    classes_[cls->addr] = cls;
    classes_[meta->addr] = meta;
    if (auto load = meta->methods.find(guestSel("load")); load != meta->methods.end())
        loadMethods_.push_back({cls, load->second.imp});

    createShadowClass(cls, cls->ro);
}

GuestAddr Bridge::allocateClassPair(ClassInfo *super, const std::string &name) {
    std::lock_guard guard(lock_);
    if (classNamed(name)) return 0;
    GuestMemory &mem = rt_.mem();
    constexpr uint32_t kRoSize = 40, kPairSize = layout32::kClassSize + kRoSize;
    GuestAddr cls = rt_.heap().calloc(2, kPairSize), meta = cls + kPairSize;
    GuestAddr ro = cls + layout32::kClassSize, metaRo = meta + layout32::kClassSize;
    GuestAddr nameAddr = rt_.internString(name);
    uint32_t start = super ? super->instanceSize : kObjectHeaderSize;
    mem.write<uint32_t>(cls + layout32::kClassIsa, meta);
    mem.write<uint32_t>(cls + layout32::kClassSuper, super ? super->addr : 0);
    mem.write<uint32_t>(cls + layout32::kClassData, ro);
    mem.write<uint32_t>(meta + layout32::kClassData, metaRo);
    mem.write<uint32_t>(ro + layout32::kRoInstanceStart, start);
    mem.write<uint32_t>(ro + layout32::kRoInstanceSize, start);
    mem.write<uint32_t>(ro + layout32::kRoName, nameAddr);
    mem.write<uint32_t>(metaRo + layout32::kRoFlags, layout32::kRoMeta);
    mem.write<uint32_t>(metaRo + layout32::kRoName, nameAddr);
    realizeGuestClass(cls);
    static const bool trace = getenv("B32_TRACE_CLASSES") != nullptr;
    if (trace) {
        ClassInfo *made = classNamed(name);
        Class host = made ? made->host : nil;
        log("objc_allocateClassPair(%s, %s): host %s of %s, %zu bytes", super ? super->name.c_str() : "none", name.c_str(), host ? class_getName(host) : "none",
            host && class_getSuperclass(host) ? class_getName(class_getSuperclass(host)) : "none", host ? class_getInstanceSize(host) : 0);
    }
    return cls;
}

bool Bridge::addIvar(ClassInfo *cls, const std::string &name, uint32_t size, uint32_t log2Align, const std::string &types) {
    std::lock_guard guard(lock_);
    if (!cls->isGuest) return false;
    for (const GuestIvar &ivar : cls->ivars)
        if (ivar.name == name) return false;
    GuestMemory &mem = rt_.mem();
    uint32_t align = 1u << log2Align, offset = (cls->instanceSize + align - 1) & ~(align - 1);
    GuestAddr offsetVar = rt_.heap().calloc(1, 4), entry = rt_.heap().calloc(1, 20);
    mem.write<uint32_t>(offsetVar, offset);
    mem.write<uint32_t>(entry, offsetVar);
    mem.write<uint32_t>(entry + 4, rt_.internString(name));
    mem.write<uint32_t>(entry + 8, rt_.internString(types));
    mem.write<uint32_t>(entry + 12, log2Align);
    mem.write<uint32_t>(entry + 16, size);
    cls->ivars.push_back({name, offsetVar, types, entry});
    cls->instanceSize = offset + size;
    return true;
}

GuestAddr Bridge::protocolData(GuestAddr protocol) {
    std::lock_guard guard(lock_);
    auto it = legacyProtocols_.find(protocol);
    return it == legacyProtocols_.end() ? protocol : it->second;
}

void Bridge::collectProtocols(GuestAddr list, std::vector<std::string> &names) {
    GuestMemory &mem = rt_.mem();
    uint32_t count = mem.read<uint32_t>(list);
    for (uint32_t i = 0; i < count; i++) {
        GuestAddr proto = mem.read<uint32_t>(list + 4 + i * 4);
        names.push_back(mem.cstr(mem.read<uint32_t>(proto + 4)));
        // protocol_t.protocols: the protocols this one adopts.
        if (GuestAddr inherited = mem.read<uint32_t>(protocolData(proto) + 8)) collectProtocols(inherited, names);
    }
}

namespace {
// The guest's declared properties (property_list_t { entsize, count,
// property_t { name, attributes }... }) on its shadow class, for host code
// that reads them: Core Data's dynamic accessors take their types from the
// @property, and without one they'd treat a scalar attribute as an object.
// The attribute strings ("Ti,N,V_count") use 32-bit type encodings, which
// mean the same here (a 32-bit long is still 'l').
void addGuestProperties(Class shadow, GuestMemory &mem, GuestAddr list) {
    uint32_t entsize = mem.read<uint32_t>(list) & ~3u, count = mem.read<uint32_t>(list + 4);
    for (uint32_t i = 0; i < count; i++) {
        GuestAddr property = list + 8 + i * entsize;
        GuestAddr name = mem.read<uint32_t>(property), attributes = mem.read<uint32_t>(property + 4);
        if (!name || !attributes) continue;
        // "T@\"NSString\",C,N" -> {T, @"NSString"}, {C, ""}, {N, ""}; commas
        // inside a quoted type name ("T@\"<P1,P2>\"") don't split. class_addProperty
        // copies the attributes, so they can be temporaries.
        std::vector<std::string> names, values;
        std::string text = mem.cstr(attributes);
        for (size_t start = 0; start < text.size();) {
            size_t end = start;
            bool quoted = false;
            for (; end < text.size() && (quoted || text[end] != ','); end++)
                if (text[end] == '"') quoted = !quoted;
            if (end > start) {
                names.push_back(text.substr(start, 1));
                values.push_back(text.substr(start + 1, end - start - 1));
            }
            start = end + 1;
        }
        std::vector<objc_property_attribute_t> attrs;
        for (size_t k = 0; k < names.size(); k++) attrs.push_back({names[k].c_str(), values[k].c_str()});
        class_addProperty(shadow, mem.cstr(name), attrs.data(), unsigned(attrs.size()));
    }
}
}  // namespace

void Bridge::createShadowClass(ClassInfo *cls, GuestAddr ro) {
    ClassInfo *super = cls->super;
    // A guest root class (the Swift runtime's SwiftObject) gets an NSObject
    // shadow, so its objects can reach the host; its own NSObject-protocol
    // methods (retain, release, isEqual:...) are installed over NSObject's.
    Class hostSuper = super ? super->host : [NSObject class];
    if (super && !super->host) {
        // No shadow class: the guest class works for guest-to-guest calls
        // only, and anything reaching the host fails with a clear message.
        log("class %s's superclass %s is missing on the host", cls->name.c_str(), super->name.c_str());
        return;
    }

    std::string name = cls->name;
    if (objc_getClass(name.c_str())) {
        // The app defines a class the host already has; nibs and
        // NSClassFromString won't find the guest one under its own name.
        name = "B32_" + name;
        log("guest class %s clashes with a host class; its shadow is %s", cls->name.c_str(), name.c_str());
    }
    Class shadow = objc_allocateClassPair(hostSuper, name.c_str(), 0);
    cls->host = shadow;
    cls->meta->host = object_getClass(shadow);
    // Register first: method lookups on an unregistered class pair abort, and
    // the trampolines look up the inherited host method's encoding.
    objc_registerClassPair(shadow);
    byHostClass_[shadow] = cls;
    byHostClass_[cls->meta->host] = cls->meta;
    if (ro)
        if (GuestAddr properties = rt_.mem().read<uint32_t>(ro + layout32::kRoProperties))
            addGuestProperties(shadow, rt_.mem(), properties);
    for (auto &[sel, method] : cls->methods) installTrampoline(shadow, sel, method, cls);
    // A guest class that counts its own references (OmniFoundation's OFObject: -retain, -release, -retainCount) gets
    // them through the host's weak loads too: the runtime retains a weakly held object with -retainWeakReference,
    // which by default counts on the host's side, and the autorelease after it sends -release to the guest, which
    // then frees the object one release early (OmniDiskSweeper's controller, during its nib's loading).
    if (auto it = cls->methods.find(guestSel("retain")); it != cls->methods.end()) {
        IMP retainsInGuest = imp_implementationWithBlock(^BOOL(id self) {
            ((id(*)(id, SEL))objc_msgSend)(self, @selector(retain));
            return YES;
        });
        class_addMethod(shadow, sel_registerName("retainWeakReference"), retainsInGuest, "c@:");
    }
    // The bridge runs +initialize itself (ensureInitialized), so the host's runtime doesn't get one.
    for (auto &[sel, method] : cls->meta->methods)
        if (selName(sel) != std::string("initialize")) installTrampoline(object_getClass(shadow), sel, method, cls->meta);
    if (cls->meta->methods.count(guestSel("initialize")) && !cls->meta->methods.count(guestSel("allocWithZone:")))
        class_addMethod(object_getClass(shadow), @selector(allocWithZone:), reinterpret_cast<IMP>(shadowAllocWithZone), "@@:^v");
    if (cls->methods.count(guestSel("forwardInvocation:")) && !cls->methods.count(guestSel("methodSignatureForSelector:")))
        class_addMethod(shadow, @selector(methodSignatureForSelector:), reinterpret_cast<IMP>(shadowMethodSignature), "@@::");
#if defined(B32_GUEST_MAC)
    addViewWillDrawForLockFocus(cls);
    // Old nibs name an outlet by its ivar ("_navigationBar"), which AppKit sets through a setter
    // named for it as it is (set_navigationBar:) or the ivar itself, which a shadow class doesn't
    // have; newer ones by the property (setNavigationBar:). Both setters store the guest's ivar.
    for (const GuestIvar &ivar : cls->ivars) {
        if (ivar.type.empty() || ivar.type[0] != '@' || ivar.name.empty()) continue;
        std::string asWritten = ivar.name;
        asWritten[0] = char(std::toupper(asWritten[0]));
        std::string key = ivar.name[0] == '_' ? ivar.name.substr(1) : ivar.name;
        if (!key.empty()) key[0] = char(std::toupper(key[0]));
        for (const std::string &name : {asWritten, key}) {
            if (name.empty()) continue;
            SEL setter = sel_registerName(("set" + name + ":").c_str());
            if (!class_getInstanceMethod(shadow, setter))
                class_addMethod(shadow, setter, reinterpret_cast<IMP>(shadowOutletSetter), "v@:@");
        }
    }
#endif
    // Subclasses of guest classes inherit this from their guest superclass.
    if ((!super || !super->isGuest) && !cls->methods.count(guestSel("setValue:forUndefinedKey:")))
        class_addMethod(shadow, @selector(setValue:forUndefinedKey:), reinterpret_cast<IMP>(shadowSetValueForUndefinedKey),
                        "v@:@@");
    if ((!super || !super->isGuest) && !cls->methods.count(guestSel("valueForUndefinedKey:")))
        class_addMethod(shadow, @selector(valueForUndefinedKey:), reinterpret_cast<IMP>(shadowValueForUndefinedKey), "@@:@");
}

namespace {
// The host encoding of a method some host protocol declares, or null.
const char *anyProtocolTypes(SEL sel, bool instance) {
    static std::mutex lock;
    static std::unordered_map<SEL, const char *> instanceTypes, classTypes;
    static bool indexed = false;
    std::lock_guard guard(lock);
    if (!indexed) {
        indexed = true;
        unsigned count = 0;
        Protocol *__unsafe_unretained *protocols = objc_copyProtocolList(&count);
        for (unsigned i = 0; i < count; i++)
            for (BOOL isInstance : {YES, NO})
                for (BOOL required : {YES, NO}) {
                    unsigned n = 0;
                    objc_method_description *methods = protocol_copyMethodDescriptionList(protocols[i], required, isInstance, &n);
                    auto &table = isInstance ? instanceTypes : classTypes;
                    for (unsigned k = 0; k < n; k++) table.emplace(methods[k].name, methods[k].types);
                    free(methods);
                }
        free(protocols);
    }
    auto &table = instance ? instanceTypes : classTypes;
    auto it = table.find(sel);
    return it == table.end() ? nullptr : it->second;
}
}  // namespace

namespace {
// Whether two encodings take the same number of arguments, with objects in
// the same places, as a protocol method and its implementation do.
bool sameShape(const char *host, const std::string &guest) {
    NSMethodSignature *h = nil, *g = nil;
    @try {
        h = [NSMethodSignature signatureWithObjCTypes:host];
        g = [NSMethodSignature signatureWithObjCTypes:guest.c_str()];
    } @catch (NSException *) {
        return true;  // an encoding Foundation can't read: trust the host's, as before
    }
    if (!h || !g) return true;
    if (h.numberOfArguments != g.numberOfArguments) return false;
    auto isObject = [](const char *type) { return type[0] == '@' || type[0] == '#'; };
    if (isObject(h.methodReturnType) != isObject(g.methodReturnType)) return false;
    // Nor is a pointer a number: a host protocol has a -gamma that returns a table, and quadrium2's -gamma is a float.
    auto isNumber = [](const char *type) { return type[0] && std::strchr("cCsSiIlLqQfdB", type[0]) != nullptr; };
    auto isPointer = [](const char *type) { return type[0] == '^' || type[0] == '*'; };
    if ((isPointer(h.methodReturnType) && isNumber(g.methodReturnType)) || (isNumber(h.methodReturnType) && isPointer(g.methodReturnType))) return false;
    for (NSUInteger i = 2; i < h.numberOfArguments; i++)
        if (isObject([h getArgumentTypeAtIndex:i]) != isObject([g getArgumentTypeAtIndex:i])) return false;
    return true;
}
}  // namespace

namespace {
std::string derivedHostTypes(const std::string &guestTypes);
bool sameScalars(const char *host, const std::string &derived, bool delegates);
// Whether a selector is one that a delegate answers, by its shape: arguments, and not only a setter's one.
bool isDelegates(const char *name) {
    const char *colon = std::strchr(name, ':');
    return colon && (colon[1] || std::strncmp(name, "set", 3) != 0);
}
}  // namespace

// A method's types when they have fewer arguments than its selector has colons, which nothing read on a Mac: REALbasic's
// HTMLViewer adds the eleven methods of its web view's delegate all as "v8@0:4" (Bazinga), and each argument was then read from
// the stack past the call. The host protocol's method gives the kinds, in their 32-bit sizes, or else every one is an object.
std::string b32::objc::completeTypes(SEL sel, bool instance, const std::string &types) {
    size_t colons = 0;
    for (const char *p = sel_getName(sel); *p; p++) colons += *p == ':';
    if (!colons || types.empty() || parseSignature(types.c_str()).args.size() >= colons + 2) return types;
    auto narrow = [](const char *type) {
        while (*type && std::strchr("rnNoORV", *type)) type++;
        switch (*type) {
        case 'q': return 'i';
        case 'Q': return 'I';
        case 'd': return 'f';
        case 'B': return 'c';
        default: return std::strchr("@#:cCsSiIlLv", *type) ? *type : '@';
        }
    };
    NSMethodSignature *known = nil;
    if (const char *host = anyProtocolTypes(sel, instance)) {
        @try {
            known = [NSMethodSignature signatureWithObjCTypes:host];
        } @catch (NSException *) {
        }
        if (known.numberOfArguments != colons + 2) known = nil;
    }
    std::string whole(1, known ? narrow(known.methodReturnType) : types[0]);
    whole += "@:";
    for (size_t i = 0; i < colons; i++) whole += known ? narrow([known getArgumentTypeAtIndex:i + 2]) : '@';
    log("the types of %s are '%s', taken as '%s'", sel_getName(sel), types.c_str(), whole.c_str());
    return whole;
}
std::string Bridge::hostTypesFor(Class lookup, SEL sel, ClassInfo *owner, const std::string &guestTypes) {
    // An override of a host method: the host's encoding is authoritative.
    if (Method m = class_getInstanceMethod(lookup, sel)) return method_getTypeEncoding(m);

    // A protocol method the host will call (delegates, data sources).
    ClassInfo *instanceInfo = owner->isMeta ? owner->instance : owner;
    for (ClassInfo *c = instanceInfo; c && c->isGuest; c = c->super) {
        for (GuestAddr list : guestClassProtocols_[c->addr]) {
            std::vector<std::string> names;
            collectProtocols(list, names);
            for (const auto &n : names) {
                Protocol *proto = objc_getProtocol(n.c_str());
                if (!proto) continue;
                for (BOOL required : {YES, NO}) {
                    objc_method_description d = protocol_getMethodDescription(proto, sel, required, !owner->isMeta);
                    if (d.types) return d.types;
                }
            }
        }
    }

    // ...or one a host superclass adopts: a UITableViewController subclass
    // gets UITableViewDelegate from it and never names it itself.
    ClassInfo *hostAncestor = instanceInfo;
    while (hostAncestor && hostAncestor->isGuest) hostAncestor = hostAncestor->super;
    for (Class k = hostAncestor ? hostAncestor->host : nil; k; k = class_getSuperclass(k)) {
        unsigned count = 0;
        Protocol *__unsafe_unretained *protocols = class_copyProtocolList(k, &count);
        const char *found = nullptr;
        for (unsigned i = 0; i < count && !found; i++)
            for (BOOL required : {YES, NO}) {
                objc_method_description d = protocol_getMethodDescription(protocols[i], sel, required, !owner->isMeta);
                if (d.types) {
                    found = d.types;
                    break;
                }
            }
        free(protocols);
        if (found) return found;
    }

    // ...or one of any host protocol: older code implements delegate methods
    // without declaring the protocol. Indexed once, by selector. A method that
    // only shares the name isn't one: Monopoly's animationTimerFired: takes
    // its NSTimer, where some host protocol's takes a double.
    // Nor is one that has a double where the guest has a float, or the other way: The Incident's -(float)opacity, which some
    // host protocol has returning a CGFloat, was boxed by key-value coding as a double, and the game asserts that
    // its value has its other values' type.
    // A method with arguments that is no plain setter is a delegate's, which AppKit calls with its CGFloats as doubles: before 10.6 there
    // were no protocols to declare, and RealPlayer Converter's -outlineView:heightOfRowByItem:, a float, gave rows of no height.
    if (const char *types = anyProtocolTypes(sel, !owner->isMeta))
        if (sameShape(types, guestTypes) && sameScalars(types, derivedHostTypes(guestTypes), isDelegates(sel_getName(sel)))) return types;
    return derivedHostTypes(guestTypes);
}

namespace {
// A method only the guest knows: derive host types from the guest's,
    // widening geometry structs to CGFloat = double, ranges to NSUInteger =
    // 64 bits (an NSRange is two registers on the host, and the arguments
    // after it follow those), and a float out-parameter to a CGFloat one
    // (NSTypesetter's -willSetLineFragmentRect:...baselineOffset:).
std::string derivedHostTypes(const std::string &guestTypes) {
    std::string out;
    std::vector<bool> geometry;  // per open struct: are its floats CGFloat?
    std::vector<bool> range;     // ...and are its integers NSUInteger?
    for (size_t i = 0; i < guestTypes.size(); i++) {
        char ch = guestTypes[i];
        if (ch == '{') {
            size_t end = guestTypes.find_first_of("=}", i + 1);
            std::string sname = guestTypes.substr(i + 1, end - i - 1);
            bool isGeometry = sname == "CGPoint" || sname == "CGSize" || sname == "CGRect" ||
                              sname == "CGAffineTransform" || sname == "UIEdgeInsets" || sname == "CGVector" ||
                              sname == "UIOffset" || sname == "_NSPoint" || sname == "_NSSize" || sname == "_NSRect";
            geometry.push_back(isGeometry || (!geometry.empty() && geometry.back()));
            range.push_back(sname == "_NSRange" || sname == "NSRange" || sname == "CFRange");
        } else if (ch == '}') {
            if (!geometry.empty()) geometry.pop_back();
            if (!range.empty()) range.pop_back();
        } else if (ch == 'f' && !geometry.empty() && geometry.back()) {
            ch = 'd';
        } else if (ch == 'f' && i > 0 && guestTypes[i - 1] == '^' && geometry.empty()) {
            ch = 'd';
        } else if (!range.empty() && range.back() && std::strchr("iIlL", ch)) {
            ch = std::isupper(ch) ? 'Q' : 'q';
        }
        out += ch;
    }
    return out;
}
// Whether a host encoding and the guest's (as derived for the host) agree on which values are floats and which
// doubles. Other differences (NSInteger for int, BOOL as B or c, a struct's name) the trampoline converts, and the
// host's types are kept for them.
bool sameScalars(const char *host, const std::string &derived, bool delegates) {
    NSMethodSignature *h = nil, *g = nil;
    @try {
        h = [NSMethodSignature signatureWithObjCTypes:host];
        g = [NSMethodSignature signatureWithObjCTypes:derived.c_str()];
    } @catch (NSException *) {
        return true;
    }
    if (!h || !g || h.numberOfArguments != g.numberOfArguments) return true;  // sameShape has judged those
    auto code = [](const char *t) {
        while (*t && std::strchr("rnNoORV", *t)) t++;  // type qualifiers
        return *t;
    };
    auto differs = [&](const char *a, const char *b) {
        char x = code(a), y = code(b);
        return (x == 'f' && y == 'd') || (!delegates && x == 'd' && y == 'f');
    };
    if (differs(h.methodReturnType, g.methodReturnType)) return false;
    for (NSUInteger i = 2; i < h.numberOfArguments; i++)
        if (differs([h getArgumentTypeAtIndex:i], [g getArgumentTypeAtIndex:i])) return false;
    return true;
}
}  // namespace

// --- objects ----------------------------------------------------------------

namespace {
// A Core Foundation object that macOS (27.2) destroys without its associated objects, so its sentinel stays: a data provider
// made with CGDataProviderCreateWithData. Such objects answer YES to -_isDeallocating from the start.
bool isUnmarkedType(id object) {
    static Class cfType = objc_getClass("__NSCFType");
    static SEL question = sel_registerName("_isDeallocating");
    return cfType && object_getClass(object) == cfType && class_respondsToSelector(cfType, question) &&
           reinterpret_cast<BOOL (*)(id, SEL)>(objc_msgSend)(object, question);
}
}  // namespace

GuestAddr Bridge::allocObject(id object, ClassInfo *isa, uint32_t size) {
    uint32_t handle;
    if (!freeHandles_.empty()) {
        handle = freeHandles_.back();
        freeHandles_.pop_back();
    } else {
        handle = uint32_t(handleObjects_.size());
        handleObjects_.push_back(nil);
        handleGuests_.push_back(0);
    }
    GuestAddr addr = rt_.heap().calloc(1, size);
    rt_.mem().write<uint32_t>(addr, isa->addr);
    handleByGuest_[addr] = handle;
    handleObjects_[handle] = object;
    handleGuests_[handle] = addr;
    guestByHost_[object] = addr;

    if (!isTaggedPointer(object)) {
        B32Sentinel *sentinel = [[B32Sentinel alloc] init];
        sentinel->bridge = this;
        sentinel->handle = handle;
        static const char *traceDealloc = getenv("B32_TRACE_DEALLOC");
        if (traceDealloc && std::strstr(object_getClassName(object), traceDealloc)) sentinel->className = object_getClassName(object);
        objc_setAssociatedObject(object, &sentinelKey, sentinel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sentinel release];
        if (isUnmarkedType(object)) unmarked_.insert(object);
    }
    // Kept, as a collector would keep what the guest refers to (an autorelease pool can't be retained;
    // the guest's -drain pops it, and its -release does nothing, as under the collector). Retained once
    // the object is known, since a guest class may answer -retain itself, and by -retain rather than
    // NSObject's own, which toll-free bridged objects such as NSFont don't count.
    if (collecting_) {
        static Class pool = [NSAutoreleasePool class];
        bool isPool = false;
        for (Class k = object_getClass(object); k && !isPool; k = class_getSuperclass(k)) isPool = k == pool;
        if (!isPool) [object retain];
    }
    return addr;
}

// A guest object of a guest class with a host ancestor that the guest
// allocated without the bridge (Swift objects such as _NSContiguousString).
// Its host half is made in place; the guest keeps owning the memory, so the
// host half lives as long as the bridge and is never freed with it.
id Bridge::adoptGuestObject(GuestAddr addr, ClassInfo *isa) {
    id object = class_createInstance(isa->host, 0);
    uint32_t handle;
    if (!freeHandles_.empty()) {
        handle = freeHandles_.back();
        freeHandles_.pop_back();
    } else {
        handle = uint32_t(handleObjects_.size());
        handleObjects_.push_back(nil);
        handleGuests_.push_back(0);
    }
    handleByGuest_[addr] = handle;
    handleObjects_[handle] = object;
    handleGuests_[handle] = addr;
    guestByHost_[object] = addr;
    adopted_[handle] = isa->addr;
    return object;
}

void Bridge::guestObjectDestroyed(GuestAddr object) {
    std::lock_guard guard(lock_);
    auto it = handleByGuest_.find(object);
    if (it == handleByGuest_.end() || !adopted_.count(it->second)) return;
    uint32_t handle = it->second;
    // The host half stays allocated (host code may still hold it); it just no
    // longer stands for this memory.
    guestByHost_.erase(handleObjects_[handle]);
    handleByGuest_.erase(it);
    handleObjects_[handle] = nil;
    handleGuests_[handle] = 0;
    freeHandles_.push_back(handle);
    adopted_.erase(handle);
}

GuestAddr Bridge::createInstance(GuestAddr cls, uint32_t extra) {
    std::unique_lock guard(lock_);
    ClassInfo *info = classInfo(cls);
    if (!info || info->isMeta || !info->host) fatal("class_createInstance(0x%08x): not a class the host has", cls);
    id object = class_createInstance(info->host, 0);
    GuestAddr guest = allocObject(object, info, (info->isGuest ? info->instanceSize : kObjectHeaderSize) + extra);
    guard.unlock();
    if (info->isGuest) constructIvars(info, guest);
    return guest;
}

void Bridge::constructIvars(ClassInfo *cls, GuestAddr object) {
    std::vector<GuestAddr> constructors;
    GuestAddr sel = guestSel(".cxx_construct");
    for (ClassInfo *c = cls; c && c->isGuest; c = c->super)
        if (auto it = c->methods.find(sel); it != c->methods.end()) constructors.push_back(it->second.imp);
    for (auto it = constructors.rbegin(); it != constructors.rend(); ++it)
        Runtime::threadCpu().call(*it, {object, sel});
}

void Bridge::disposeObject(GuestAddr object) {
    std::unique_lock guard(lock_);
    auto it = handleByGuest_.find(object);
    if (it != handleByGuest_.end() && !adopted_.count(it->second)) {
        // Swift's factory initializers dispose of the object they allocated
        // and never initialized; its sentinel goes with it and forgets the handle.
        id host = handleObjects_[it->second];
        guard.unlock();
        object_dispose(host);
        return;
    }
    guestObjectDestroyed(object);
    rt_.heap().free(object);
}

void Bridge::destroyGuestHalf(uint32_t handle) {
    GuestAddr object = 0;
    ClassInfo *cls = nullptr;
    {
        std::lock_guard guard(lock_);
        if (!adopted_.count(handle)) {
            object = handleGuests_[handle];
            cls = object ? classInfo(rt_.mem().read<uint32_t>(object)) : nullptr;
        }
    }
    if (cls && cls->isGuest) {
        GuestAddr sel = guestSel(".cxx_destruct");
        for (ClassInfo *c = cls; c && c->isGuest; c = c->super)
            if (auto it = c->methods.find(sel); it != c->methods.end()) Runtime::threadCpu().call(it->second.imp, {object, sel});
    }
    forget(handle);
}

void Bridge::forget(uint32_t handle) {
    std::lock_guard guard(lock_);
    if (!unmarked_.empty()) unmarked_.erase(handleObjects_[handle]);
    guestByHost_.erase(handleObjects_[handle]);
    handleByGuest_.erase(handleGuests_[handle]);
    if (!adopted_.erase(handle)) rt_.heap().free(handleGuests_[handle]);
    handleObjects_[handle] = nil;
    handleGuests_[handle] = 0;
    freeHandles_.push_back(handle);
}

namespace {
// Whether an object is a Protocol, decided from its class chain: a message
// (isKindOfClass:) would reach an NSProxy's forwarding, which is often the
// guest's own code, and back here.
bool isProtocolObject(id object) {
    static Class protocolClass = objc_getClass("Protocol");
    for (Class k = object_getClass(object); k; k = class_getSuperclass(k))
        if (k == protocolClass) return true;
    return false;
}
}  // namespace

void Bridge::dropRecord(id object, GuestAddr guest) {
    const uint32_t handle = handleByGuest_[guest];
    if (auto *old = (B32Sentinel *)objc_getAssociatedObject(object, &sentinelKey)) old->handle = UINT32_MAX;
    forget(handle);
}

// An instance of a guest class just allocated, whose address has a record of another class: the record is one left by an
// object destroyed without its associated objects.
void Bridge::dropLeftover(id object) {
    if (!object || object_isClass(object) || isTaggedPointer(object)) return;
    std::lock_guard guard(lock_);
    auto it = guestByHost_.find(object);
    if (it == guestByHost_.end()) return;
    ClassInfo *cls = nullptr;
    for (Class c = object_getClass(object); c && !cls; c = class_getSuperclass(c))
        if (auto known = byHostClass_.find(c); known != byHostClass_.end() && known->second->isGuest) cls = known->second;
    if (!cls) return;
    ClassInfo *has = classInfo(rt_.mem().read<uint32_t>(it->second));
    if (has == cls) return;
    log("a new %s is at the address of a %s that left its record; it gets a new one", cls->name.c_str(), has ? has->name.c_str() : "?");
    dropRecord(object, it->second);
}

GuestAddr Bridge::toGuest(id object) {
    // A number below a page is no object. AppKit calls a method of iClip's own with a BOOL where it declares an object, and on a
    // Mac the method sees the number.
    if (uintptr_t((__bridge void *)object) < 4096) return GuestAddr(uintptr_t((__bridge void *)object));
    if (!object) return 0;
    // A void * the guest handed over as is (a +beginAnimations:context: context
    // that its did-stop method declares as an object) is already its own.
    auto *p = reinterpret_cast<const uint8_t *>(object);
    if (const uint8_t *base = rt_.mem().ptr<uint8_t>(0); p >= base && p < base + GuestMemory::kSize)
        return rt_.mem().guestAddrOf(p);
    std::unique_lock guard(lock_);
    if (object_isClass(object)) {
        Class c = (Class)object;
        if (auto it = byHostClass_.find(c); it != byHostClass_.end()) return it->second->addr;
        if (class_isMetaClass(c)) return stubFor(objc_getClass(class_getName(c)))->meta->addr;
        return stubFor(c)->addr;
    }
    if (auto it = guestByHost_.find(object); it != guestByHost_.end()) {
        // An object of another class where an unmarked one was: the record is the old one's, 16 bytes. Qt's cocoa plug-in
        // makes a data provider for each icon, and a QNSView of 180 bytes made at the address of one took other blocks'
        // contents for its fields (TunesKit Video Cutter, about two runs in five).
        static Class cfType = objc_getClass("__NSCFType");
        if (unmarked_.empty() || !unmarked_.count(object) || object_getClass(object) == cfType) return it->second;
        dropRecord(object, it->second);
    }
    if (GuestAddr block = blocks::toGuest(*this, object)) return block;
    if (isProtocolObject(object)) {
        // The guest's own protocol_t by that name, or a minimal one { isa, name }.
        std::string name = protocol_getName((Protocol *)object);
        if (auto it = guestProtocolByName_.find(name); it != guestProtocolByName_.end()) return it->second;
        GuestAddr proto = rt_.heap().calloc(1, 44);
        rt_.mem().write<uint32_t>(proto + 4, rt_.internString(name));
        guestProtocols_[proto] = name;
        guestProtocolByName_.emplace(name, proto);
        return proto;
    }

    // An instance of a guest class gets its guest half (with the guest's
    // ivars) the first time it crosses over; otherwise it's a plain proxy.
    Class cls = object_getClass(object);
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        auto it = byHostClass_.find(c);
        if (it != byHostClass_.end() && it->second->isGuest) {
            if (c != cls) log("instance of %s is a host subclass of guest class %s", class_getName(cls), class_getName(c));
            ClassInfo *info = it->second;
            GuestAddr guest = allocObject(object, info, info->instanceSize);
            guard.unlock();
            constructIvars(info, guest);
            return guest;
        }
    }
    return allocObject(object, stubFor(cls), kObjectHeaderSize);
}

bool Bridge::isConstantString(GuestAddr object) const {
    for (auto [begin, end] : cfstringSections_)
        if (object >= begin && object < end) return true;
    return looseCfstrings_.count(object) != 0;
}

// The host side of one of the guest's constant strings (@"..."): an object of its own, never
// shared with another constant or tagged, so the guest's pointer comparisons between constants
// hold across the bridge (two images' @"" are different objects, as on the Mac, and the host's
// own @"" is a third). -copy answers itself, as a constant's does.
@interface B32ConstantString : NSString {
    NSString *contents;
}
- (instancetype)initWithContents:(NSString *)string;
@end
@implementation B32ConstantString
- (instancetype)initWithContents:(NSString *)string {
    if ((self = [super init])) contents = [string copy];
    return self;
}
- (NSUInteger)length { return contents.length; }
- (unichar)characterAtIndex:(NSUInteger)index { return [contents characterAtIndex:index]; }
- (void)getCharacters:(unichar *)buffer range:(NSRange)range { [contents getCharacters:buffer range:range]; }
- (const char *)UTF8String { return contents.UTF8String; }
- (BOOL)getCString:(char *)buffer maxLength:(NSUInteger)max encoding:(NSStringEncoding)encoding {
    return [contents getCString:buffer maxLength:max encoding:encoding];
}
- (const char *)cStringUsingEncoding:(NSStringEncoding)encoding { return [contents cStringUsingEncoding:encoding]; }
- (NSStringEncoding)fastestEncoding { return contents.fastestEncoding; }
- (NSStringEncoding)smallestEncoding { return contents.smallestEncoding; }
- (NSUInteger)hash { return contents.hash; }
- (BOOL)isEqual:(id)other { return self == other || [contents isEqual:other]; }
- (BOOL)isEqualToString:(NSString *)other { return self == other || [contents isEqualToString:other]; }
- (id)copyWithZone:(NSZone *)zone { return self; }
// A constant is never freed, however often it is released (Belle Nuit Subtitler releases its menus' titles).
- (id)retain { return self; }
- (oneway void)release {}
- (id)autorelease { return self; }
- (NSUInteger)retainCount { return NSUIntegerMax; }
@end

id Bridge::cfstringToHost(GuestAddr addr) {
    if (auto it = cfstrings_.find(addr); it != cfstrings_.end()) return it->second;
    GuestMemory &mem = rt_.mem();
    // struct { isa, flags, const char *bytes, long length }, or the older NSConstantString's
    // struct { isa, const char *bytes, unsigned length } (always bytes)
    uint32_t flags, length;
    GuestAddr bytes;
    if (mem.read<uint32_t>(addr) == nsstringIsa_) {
        flags = 0x7c8;
        bytes = mem.read<uint32_t>(addr + 4);
        length = mem.read<uint32_t>(addr + 8);
    } else {
        flags = mem.read<uint32_t>(addr + 4);
        bytes = mem.read<uint32_t>(addr + 8);
        length = mem.read<uint32_t>(addr + 12);
    }
    NSString *s;
    if (flags == 0x7d0) {  // UTF-16 contents
        std::vector<unichar> characters = mem.readArray<unichar>(bytes, length);
        s = [[NSString alloc] initWithCharacters:characters.data() length:length];
    } else {
        s = [[NSString alloc] initWithBytes:mem.ptr<char>(bytes) length:length encoding:NSUTF8StringEncoding];
        if (!s) s = [[NSString alloc] initWithBytes:mem.ptr<char>(bytes) length:length encoding:NSMacOSRomanStringEncoding];
    }
    // Immortal, like the constant it stands for; maps back to the constant.
    NSString *contents = s;
    s = [[B32ConstantString alloc] initWithContents:contents];
    [contents release];
    cfstrings_[addr] = s;
    guestByHost_[s] = addr;
    return s;
}

void Bridge::ensureInitialized(ClassInfo *cls) {
    // Not while images are being set up: neither before guest code starts nor while a library
    // opened later is (the host may message its classes as they appear, before they're all there).
    if (!running_ || settingUp_) return;
    if (cls && cls->isMeta) cls = cls->instance;
    if (!cls || !cls->isGuest || cls->initialized) return;
    std::lock_guard guard(initLock_);
    if (cls->initialized) return;
    ensureInitialized(cls->super);
    cls->initialized = true;  // before running it: +initialize may message its own class
    GuestAddr sel = guestSel("initialize");
    for (ClassInfo *meta = cls->meta; meta && meta->isGuest; meta = meta->super) {
        if (auto it = meta->methods.find(sel); it != meta->methods.end()) {
            Runtime::threadCpu().call(it->second.imp, {cls->addr, sel});
            return;
        }
    }
}

std::string Bridge::guestProtocolTypes(ClassInfo *cls, const char *sel, bool instance) {
    GuestMemory &mem = rt_.mem();
    // protocol_t { isa, name, protocols, instanceMethods, classMethods,
    // optionalInstanceMethods, optionalClassMethods, ... }; method lists are
    // { entsize, count, { name, types, imp }... }.
    std::vector<GuestAddr> pending;
    {
        std::lock_guard guard(lock_);
        for (ClassInfo *c = cls; c && c->isGuest; c = c->super)
            for (GuestAddr list : guestClassProtocols_[c->addr]) {
                uint32_t count = mem.read<uint32_t>(list);
                for (uint32_t i = 0; i < count; i++) pending.push_back(mem.read<uint32_t>(list + 4 + i * 4));
            }
    }
    for (size_t i = 0; i < pending.size() && i < 1000; i++) {
        GuestAddr proto = pending[i];
        for (uint32_t offset : instance ? std::initializer_list<uint32_t>{12, 20} : std::initializer_list<uint32_t>{16, 24}) {
            GuestAddr methods = mem.read<uint32_t>(protocolData(proto) + offset);
            if (!methods) continue;
            uint32_t entsize = mem.read<uint32_t>(methods) & ~3u, count = mem.read<uint32_t>(methods + 4);
            for (uint32_t m = 0; m < count; m++) {
                GuestAddr method = methods + 8 + m * entsize;
                if (std::strcmp(mem.cstr(mem.read<uint32_t>(method)), sel) == 0)
                    return mem.cstr(mem.read<uint32_t>(method + 4));
            }
        }
        if (GuestAddr inherited = mem.read<uint32_t>(protocolData(proto) + 8)) {
            uint32_t count = mem.read<uint32_t>(inherited);
            for (uint32_t k = 0; k < count; k++) pending.push_back(mem.read<uint32_t>(inherited + 4 + k * 4));
        }
    }
    return "";
}

bool Bridge::conformsTo(ClassInfo *cls, const std::string &protocol) {
    for (ClassInfo *c = cls; c; c = c->super) {
        if (!c->isGuest) {
            Protocol *p = objc_getProtocol(protocol.c_str());
            return p && c->host && class_conformsToProtocol(c->host, p);
        }
        std::vector<std::string> names;
        {
            std::lock_guard guard(lock_);
            for (GuestAddr list : guestClassProtocols_[c->addr]) collectProtocols(list, names);
        }
        if (std::find(names.begin(), names.end(), protocol) != names.end()) return true;
    }
    return false;
}

std::vector<GuestAddr> Bridge::guestClasses() {
    std::lock_guard guard(lock_);
    std::vector<GuestAddr> result;
    for (const auto &[addr, info] : classes_)
        if (info->isGuest && !info->isMeta) result.push_back(addr);
    return result;
}

void Bridge::aliasObject(GuestAddr guest, id host) {
    std::lock_guard guard(lock_);
    aliases_[guest] = host;
    guestByHost_[host] = guest;
}

// The host protocol for a guest one: the host's own by that name, or an
// empty one registered under it.
Protocol *Bridge::hostProtocol(const std::string &name) {
    if (Protocol *p = objc_getProtocol(name.c_str())) return p;
    Protocol *p = objc_allocateProtocol(name.c_str());
    if (!p) return objc_getProtocol(name.c_str());
    objc_registerProtocol(p);
    return p;
}

GuestAddr Bridge::protocolNamed(const std::string &name) {
    {
        std::lock_guard guard(lock_);
        if (auto it = guestProtocolByName_.find(name); it != guestProtocolByName_.end()) return it->second;
    }
    Protocol *host = objc_getProtocol(name.c_str());
    return host ? toGuest((id)host) : 0;
}

bool Bridge::isAlias(GuestAddr guest) {
    std::lock_guard guard(lock_);
    return aliases_.count(guest) != 0;
}

bool Bridge::knowsObject(GuestAddr addr) {
    if (!addr) return false;
    std::lock_guard guard(lock_);
    return aliases_.count(addr) || handleByGuest_.count(addr);
}

bool Bridge::isConstantString(GuestAddr addr) {
    std::lock_guard guard(lock_);
    for (auto [begin, end] : cfstringSections_)
        if (addr >= begin && addr < end) return true;
    return looseCfstrings_.count(addr) != 0;
}

id Bridge::toHost(GuestAddr addr) {
    if (!addr) return nil;
    std::unique_lock guard(lock_);
    if (auto it = aliases_.find(addr); it != aliases_.end()) return it->second;
    if (auto it = guestProtocols_.find(addr); it != guestProtocols_.end()) return (id)hostProtocol(it->second);
    if (auto it = classes_.find(addr); it != classes_.end()) {
        if (!it->second->host) fatal("class %s doesn't exist on the host", it->second->name.c_str());
        return (id)it->second->host;
    }
    for (auto [begin, end] : cfstringSections_)
        if (addr >= begin && addr < end) return cfstringToHost(addr);
    if (looseCfstrings_.count(addr)) return cfstringToHost(addr);

    auto it = handleByGuest_.find(addr);
    if (it == handleByGuest_.end()) {
        // An SVC instruction: the guest loaded a stub's code as data, so a
        // data import (a constant or variable) was bound as a function.
        // Making a host block can run guest code (a block's copy helper), so not under the lock.
        guard.unlock();
        // A stack block made by hand, as Mono does (InstaCalc), has the class __NSStackBlock for its isa and not
        // _NSConcreteStackBlock.
        if (GuestMemory &m = rt_.mem(); addr && m.isMapped(addr))
            if (ClassInfo *isa = classInfo(m.read<uint32_t>(addr)); isa && isa->name.rfind("__NSStackBlock", 0) == 0) blocks::markStackBlock(*this, addr);
        if (id block = blocks::toHost(*this, addr)) return block;
        guard.lock();
        if ((addr & 0xff000000) == 0xef000000)
            fatal("guest used the code of import %s as an object; it's a data symbol that needs a B32_DATA definition",
                  rt_.thunks().nameOf(addr & 0xffffff).c_str());
        GuestMemory &mem = rt_.mem();
        // ...or the address of its stub (SVC #index; BX LR).
        if (mem.isMapped(addr) && (mem.read<uint32_t>(addr) & 0xff000000) == 0xef000000 &&
            mem.read<uint32_t>(addr + 4) == 0xe12fff1e)
            fatal("guest used import %s as an object; it's a data symbol that needs a B32_DATA definition "
                  "(guest return addresses:%s)",
                  rt_.thunks().nameOf(mem.read<uint32_t>(addr) & 0xffffff).c_str(), guestFrames(mem).c_str());
        ClassInfo *isa = mem.isMapped(addr) ? classInfo(mem.read<uint32_t>(addr)) : nullptr;
        if (isa && isa->isGuest && !isa->isMeta && isa->host) return adoptGuestObject(addr, isa);
        // An autorelease pool drained and then released: nothing is left to do for it (PEMDAS).
        if (isa && !isa->isGuest && isa->name == "NSAutoreleasePool") {
            log("a message to a drained NSAutoreleasePool, 0x%08x, does nothing", addr);
            return nil;
        }
        if (mem.isMapped(addr))
            fatal("0x%08x is not a live object (from 0x%08x; isa %s; words %08x %08x %08x %08x)", addr,
                  Runtime::currentCpu() ? Runtime::currentCpu()->returnAddress() : 0,
                  isa ? isa->name.c_str() : "unknown", mem.read<uint32_t>(addr), mem.read<uint32_t>(addr + 4),
                  mem.read<uint32_t>(addr + 8), mem.read<uint32_t>(addr + 12));
        fatal("0x%08x is not a live object (unmapped; thread %x, from 0x%08x; guest return addresses:%s)", addr,
              pthread_mach_thread_np(pthread_self()), Runtime::currentCpu() ? Runtime::currentCpu()->returnAddress() : 0,
              guestFrames(mem).c_str());
    }
    uint32_t handle = it->second;
    if (auto adopted = adopted_.find(handle); adopted != adopted_.end()) {
        // The guest freed it and reused the memory for an object of another class.
        GuestAddr isaAddr = rt_.mem().read<uint32_t>(addr);
        if (isaAddr != adopted->second) {
            guestObjectDestroyed(addr);
            guard.unlock();
            return toHost(addr);
        }
    }
    id object = handleObjects_[handle];
    if (!mutableBuffers_.empty()) syncMutableBytes(object);
    return object;
}

// Removes an NSMutableData's guest buffer from the map when the data goes away.
@interface B32MutableBytesSentinel : NSObject {
@public
    b32::objc::Bridge *bridge;
    id data;  // not retained
}
@end
@implementation B32MutableBytesSentinel
- (void)dealloc {
    bridge->forgetMutableBytesOf(data);
    [super dealloc];
}
@end

GuestAddr Bridge::mutableBytes(id data) {
    std::lock_guard guard(lock_);
    auto *mutableData = static_cast<NSMutableData *>(data);
    uint32_t length = uint32_t(mutableData.length);
    if (auto it = mutableBuffers_.find(data); it != mutableBuffers_.end() && it->second.cls != object_getClass(data)) {
        mutableBuffers_.erase(it);  // a stale entry (see syncMutableBytes): this is another object
    }
    GuestAddr previous = 0;
    if (auto it = mutableBuffers_.find(data); it != mutableBuffers_.end()) {
        if (it->second.length == length) return it->second.guest;
        // Resized on the host: a new buffer. The one before is kept, for a program that keeps writing through the
        // pointer it had (on a Mac a growing data often stays in place); any older one is freed now. Keeping them all
        // until the data went made an inflate loop that grows its data a step at a time and asks for mutableBytes after
        // each step hold every size it passed through (The Fall Trilogy: 2.4 GB in 9,244 copies, the guest heap
        // exhausted).
        if (GuestAddr older = it->second.previous) releaseOwnedBuffer(data, older);
        previous = it->second.guest;
        mutableBuffers_.erase(it);
    } else {
        static char sentinelKey;
        B32MutableBytesSentinel *sentinel = [[B32MutableBytesSentinel alloc] init];
        sentinel->bridge = this;
        sentinel->data = data;
        objc_setAssociatedObject(data, &sentinelKey, sentinel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sentinel release];
    }
    GuestAddr guest = guestBytes(mutableData.bytes, length, data);
    mutableBuffers_[data] = {guest, length, object_getClass(data), previous};
    return guest;
}

// A buffer guestBytes made for `owner`, freed before the owner goes and taken off its list.
void Bridge::releaseOwnedBuffer(id owner, GuestAddr buffer) {
    B32GuestBuffers *buffers = objc_getAssociatedObject(owner, &buffersKey);
    if (!buffers) return;
    auto &list = *buffers->buffers;
    if (auto at = std::find(list.begin(), list.end(), buffer); at != list.end()) {
        list.erase(at);
        rt_.heap().free(buffer);
    }
}

void Bridge::syncMutableBytes(id data) {
    auto it = mutableBuffers_.find(data);
    if (it == mutableBuffers_.end()) return;
    if (it->second.cls != object_getClass(data)) {
        // The data went without its sentinel's dealloc removing it, and the address is another object's now (the
        // NSApplication of a Castaway 2 run, asked for its length): the entry is stale.
        mutableBuffers_.erase(it);
        return;
    }
    auto *mutableData = static_cast<NSMutableData *>(data);
    if (mutableData.length != it->second.length) return;
    if (it->second.length) std::memcpy(mutableData.mutableBytes, rt_.mem().ptr<void>(it->second.guest), it->second.length);
}

void Bridge::forgetMutableBytesOf(id data) {
    std::lock_guard guard(lock_);
    mutableBuffers_.erase(data);
}

GuestAddr Bridge::guestCString(const char *s, id owner) {
    if (!s) return 0;
    return guestBytes(s, uint32_t(std::strlen(s) + 1), owner);
}

GuestAddr Bridge::guestBytes(const void *bytes, uint32_t size, id owner) {
    GuestAddr buf = rt_.heap().alloc(std::max(size, 1u));
    rt_.mem().copyIn(buf, bytes, size);
    if (owner && !isTaggedPointer(owner)) {
        std::lock_guard guard(lock_);
        B32GuestBuffers *buffers = objc_getAssociatedObject(owner, &buffersKey);
        if (!buffers) {
            buffers = [[B32GuestBuffers alloc] init];
            buffers->heap = &rt_.heap();
            buffers->buffers = new std::vector<GuestAddr>;
            objc_setAssociatedObject(owner, &buffersKey, buffers, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [buffers release];
        }
        buffers->buffers->push_back(buf);
        rt_.heap().setHostOwned(buf);
    }
    return buf;
}

// --- values -----------------------------------------------------------------

namespace {
template <typename T> T load(const uint8_t *p) {
    T v;
    std::memcpy(&v, p, sizeof v);
    return v;
}
template <typename T> void store(uint8_t *p, T v) { std::memcpy(p, &v, sizeof v); }
uint32_t alignTo(uint32_t v, uint32_t a) { return (v + a - 1) / a * a; }

// Where in its word a scalar narrower than a word is.
uint32_t narrowOffset(const Type &type) {
#if defined(B32_GUEST_BIG_ENDIAN)
    uint32_t size = type.guestSize();
    if (size < 4 && !type.isStruct() && type.code != '[') return 4 - size;
#endif
    return 0;
}
}  // namespace

const uint8_t *b32::objc::argumentBytes(const Type &type, std::vector<uint32_t> &words) {
    for (uint32_t &w : words) w = GuestMemory::inGuestOrder(w);
    return reinterpret_cast<const uint8_t *>(words.data()) + narrowOffset(type);
}
uint8_t *b32::objc::argumentBuffer(const Type &type, std::vector<uint32_t> &words) {
    return reinterpret_cast<uint8_t *>(words.data()) + narrowOffset(type);
}
void b32::objc::argumentWords(std::vector<uint32_t> &words) {
    for (uint32_t &w : words) w = GuestMemory::inGuestOrder(w);
}

void Bridge::toHostValue(const Type &t, const uint8_t *g, uint8_t *h) {
    GuestMemory &mem = rt_.mem();
    switch (t.code) {
    case 'c': case 'C': case 'B': *h = *g; break;
    case 's': case 'S': store<uint16_t>(h, gload<uint16_t>(g)); break;
    case 'i': case 'I': case 'f': store<uint32_t>(h, gload<uint32_t>(g)); break;
    // NSNotFound and NSIntegerMax are 0x7fffffff in the guest; the host's are
    // its own 64-bit maximum (indexOfObject:, NSRange locations).
    case 'l': case 'q': {
        int64_t v = t.wide ? gload<int64_t>(g) : gload<int32_t>(g);
        store<int64_t>(h, !t.wide && v == INT32_MAX ? INT64_MAX : v);
        break;
    }
    // And NSUIntegerMax, all ones: NSEventMaskAny is it, and 0xffffffff left out the event types above 31, so a
    // program waiting for any event (Xojo's) never got the launch's Apple event and never finished launching.
    case 'L': case 'Q': {
        uint64_t v = t.wide ? gload<uint64_t>(g) : gload<uint32_t>(g);
        if (!t.wide && v == uint64_t(INT32_MAX)) v = uint64_t(INT64_MAX);
        else if (!t.wide && v == uint64_t(UINT32_MAX)) v = UINT64_MAX;
        store<uint64_t>(h, v);
        break;
    }
    case 'd': store<double>(h, t.cgfloat ? double(gload<float>(g)) : gload<double>(g)); break;
    case '@': case '#': store<id>(h, toHost(gload<uint32_t>(g))); break;
    case ':': {
        GuestAddr sel = gload<uint32_t>(g);
        store<SEL>(h, sel ? hostSel(sel) : nullptr);
        break;
    }
    case '*': case '^': case '?': {
        GuestAddr p = gload<uint32_t>(g);
        store<void *>(h, p ? mem.ptr<void>(p) : nullptr);
        break;
    }
    case '[':
        for (uint32_t i = 0; i < t.count; i++)
            toHostValue(t.fields[0], g + i * t.fields[0].guestSize(), h + i * t.fields[0].hostSize());
        break;
    case '{': {
        uint32_t goff = 0;
        size_t hoff = 0;
        for (const auto &f : t.fields) {
            goff = alignTo(goff, f.guestAlign());
            hoff = (hoff + f.hostAlign() - 1) / f.hostAlign() * f.hostAlign();
            toHostValue(f, g + goff, h + hoff);
            goff += f.guestSize();
            hoff += f.hostSize();
        }
        break;
    }
    default: fatal("can't convert type '%c' to the host", t.code);
    }
}

void Bridge::toGuestValue(const Type &t, const uint8_t *h, uint8_t *g) {
    GuestMemory &mem = rt_.mem();
    switch (t.code) {
    case 'c': case 'C': case 'B': *g = *h; break;
    case 's': case 'S': gstore<uint16_t>(g, load<uint16_t>(h)); break;
    case 'i': case 'I': case 'f': gstore<uint32_t>(g, load<uint32_t>(h)); break;
    case 'l': case 'q': case 'L': case 'Q':
        if (t.wide)
            gstore<uint64_t>(g, load<uint64_t>(h));
        else if (load<uint64_t>(h) == uint64_t(INT64_MAX))
            gstore<uint32_t>(g, uint32_t(INT32_MAX));  // NSNotFound / NSIntegerMax
        else
            gstore<uint32_t>(g, uint32_t(load<uint64_t>(h)));
        break;
    case 'd':
        if (t.cgfloat)
            gstore<float>(g, float(load<double>(h)));
        else
            gstore<double>(g, load<double>(h));
        break;
    case '@': case '#': gstore<uint32_t>(g, toGuest(load<id>(h))); break;
    case ':': {
        SEL sel = load<SEL>(h);
        gstore<uint32_t>(g, sel ? guestSel(sel) : 0);
        break;
    }
    case '*': case '^': case '?': {
        void *p = load<void *>(h);
        auto *bytes = static_cast<uint8_t *>(p);
        // A zone goes over as NULL, the default zone: zones have long been ignored (allocWithZone: takes any as
        // the default), and a guest method that takes one (an allocWithZone: override) only passes it on.
        if (!p || (t.code == '^' && t.pointee && t.pointee->isStruct() && t.pointee->name == "_NSZone"))
            gstore<uint32_t>(g, 0);
        else if (bytes >= mem.base() && bytes < mem.base() + GuestMemory::kSize)
            gstore<uint32_t>(g, mem.guestAddrOf(p));
        else if (t.code == '*')
            gstore<uint32_t>(g, guestCString(static_cast<const char *>(p), nil));
        // An object where the guest's method declares a plain pointer: the sender of an action in Delphi's FireMonkey
        // programs (PixelShop).
        else if (t.code == '^' && looksLikeObject(p))
            gstore<uint32_t>(g, toGuest(static_cast<id>(p)));
        else
            fatal("host pointer %p (type '%c') can't be given to the guest", p, t.code);
        break;
    }
    case '[':
        for (uint32_t i = 0; i < t.count; i++)
            toGuestValue(t.fields[0], h + i * t.fields[0].hostSize(), g + i * t.fields[0].guestSize());
        break;
    case '{': {
        uint32_t goff = 0;
        size_t hoff = 0;
        for (const auto &f : t.fields) {
            goff = alignTo(goff, f.guestAlign());
            hoff = (hoff + f.hostAlign() - 1) / f.hostAlign() * f.hostAlign();
            toGuestValue(f, h + hoff, g + goff);
            goff += f.guestSize();
            hoff += f.hostSize();
        }
        break;
    }
    default: fatal("can't convert type '%c' to the guest", t.code);
    }
}
