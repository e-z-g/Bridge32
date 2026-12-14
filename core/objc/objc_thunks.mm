// libobjc and the Foundation C functions that take or return objects.

#include "Bridge.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/thunks/Format.h"

#import <Foundation/Foundation.h>
#include <cstring>
#include <vector>
#include <objc/objc-sync.h>
#include <objc/runtime.h>

using namespace b32;
using namespace b32::objc;

extern "C" void *objc_autoreleasePoolPush(void);
extern "C" void objc_autoreleasePoolPop(void *);

namespace {

Bridge &bridge(Call &c) { return c.rt.bridge(); }

// Turns the current call into a send of `sel` to the object in the first
// argument, keeping any further arguments in place (objc_alloc(cls) -> [cls alloc]).
void sendFromR0(Call &c, const char *sel) {
    c.cpu.setArg(1, bridge(c).guestSel(sel));
    bridge(c).msgSend(c, false);
}

}  // namespace

std::string b32::objc::describeObject(Call &c, GuestAddr object) {
    if (!object) return "(null)";
    id host = bridge(c).toHost(object);
    const char *s = [[host description] UTF8String];
    return s ? s : "";
}

// --- messaging -----------------------------------------------------------------

B32_THUNK(_objc_msgSend) { bridge(c).msgSend(c, false); }
B32_THUNK(_objc_msgSend_stret) { bridge(c).msgSend(c, true); }
#if defined(B32_GUEST_I386)
// Methods returning float, double or long double: a nil receiver has to leave
// 0.0 on the x87 stack, which is what makes this a separate entry point.
B32_THUNK(_objc_msgSend_fpret) { bridge(c).msgSend(c, false, Bridge::SuperKind::None, true); }
#endif
B32_THUNK(_objc_msgSendSuper) { bridge(c).msgSend(c, false, Bridge::SuperKind::Super); }
B32_THUNK(_objc_msgSendSuper_stret) { bridge(c).msgSend(c, true, Bridge::SuperKind::Super); }
B32_THUNK(_objc_msgSendSuper2) { bridge(c).msgSend(c, false, Bridge::SuperKind::Super2); }
B32_THUNK(_objc_msgSendSuper2_stret) { bridge(c).msgSend(c, true, Bridge::SuperKind::Super2); }

// --- memory management entry points (newer compilers call these directly) ----

B32_THUNK(_objc_alloc) { sendFromR0(c, "alloc"); }
B32_THUNK(_objc_allocWithZone) { sendFromR0(c, "alloc"); }
B32_THUNK(_objc_alloc_init) {
    GuestAddr cls = c.args.ptr();
    GuestAddr obj = GuestAddr(bridge(c).send(cls, "alloc"));
    c.ret(GuestAddr(bridge(c).send(obj, "init")));
}
B32_THUNK(_objc_retain) { sendFromR0(c, "retain"); }
B32_THUNK(_objc_release) { sendFromR0(c, "release"); }
B32_THUNK(_objc_autorelease) { sendFromR0(c, "autorelease"); }
// NSObject's own -autorelease, which SwiftObject's calls: into the host pool
// without a message (the shadow's -autorelease is that same guest method);
// the pool's release later reaches the guest's -release.
extern "C" id _objc_rootAutorelease(id);
B32_THUNK(__objc_rootAutorelease) {
    GuestAddr object = c.args.ptr();
    if (object) _objc_rootAutorelease(bridge(c).toHost(object));
    c.ret(object);
}
B32_THUNK(_objc_retainAutoreleasedReturnValue) { sendFromR0(c, "retain"); }
B32_THUNK(_objc_autoreleaseReturnValue) { sendFromR0(c, "autorelease"); }
B32_THUNK(_objc_retainAutorelease) {
    GuestAddr obj = c.args.ptr();
    bridge(c).send(obj, "retain");
    c.ret(GuestAddr(bridge(c).send(obj, "autorelease")));
}

namespace {
// Host pool tokens are 64-bit; the guest gets an index into its thread's list.
thread_local std::vector<void *> poolTokens;  // GCD threads run guest code with their own pools
}  // namespace

B32_THUNK(_objc_autoreleasePoolPush) {
    poolTokens.push_back(objc_autoreleasePoolPush());
    c.ret(uint32_t(poolTokens.size()));
}
B32_THUNK(_objc_autoreleasePoolPop) {
    uint32_t token = c.args.u32();
    if (token == 0 || token > poolTokens.size()) fatal("bad autorelease pool token %u", token);
    objc_autoreleasePoolPop(poolTokens[token - 1]);
    poolTokens.resize(token - 1);
}

// --- properties --------------------------------------------------------------

namespace {
void storeProperty(Call &c, GuestAddr self, uint32_t offset, GuestAddr value, int copy) {
    Bridge &b = bridge(c);
    GuestAddr slot = self + offset;
    GuestAddr old = c.mem.read<uint32_t>(slot);
    if (value) value = GuestAddr(b.send(value, copy == 2 ? "mutableCopy" : copy ? "copy" : "retain"));
    c.mem.write<uint32_t>(slot, value);
    if (old) b.send(old, "release");
}
}  // namespace

// void objc_setProperty(id self, SEL _cmd, ptrdiff_t offset, id newValue, BOOL atomic, signed char shouldCopy)
B32_THUNK(_objc_setProperty) {
    GuestAddr self = c.args.ptr();
    c.args.ptr();
    uint32_t offset = c.args.u32();
    GuestAddr value = c.args.ptr();
    c.args.u32();
    int copy = int8_t(c.args.u32());
    storeProperty(c, self, offset, value, copy);
}

// The iOS 6+ variants: (self, _cmd, newValue, offset).
#define B32_SET_PROPERTY(symbol, copy)                       \
    B32_THUNK(symbol) {                                      \
        GuestAddr self = c.args.ptr();                       \
        c.args.ptr();                                        \
        GuestAddr value = c.args.ptr();                      \
        storeProperty(c, self, c.args.u32(), value, copy);   \
    }
B32_SET_PROPERTY(_objc_setProperty_nonatomic, 0)
B32_SET_PROPERTY(_objc_setProperty_atomic, 0)
B32_SET_PROPERTY(_objc_setProperty_nonatomic_copy, 1)
B32_SET_PROPERTY(_objc_setProperty_atomic_copy, 1)

// id objc_getProperty(id self, SEL _cmd, ptrdiff_t offset, BOOL atomic)
B32_THUNK(_objc_getProperty) {
    GuestAddr self = c.args.ptr();
    c.args.ptr();
    c.ret(c.mem.read<uint32_t>(self + c.args.u32()));
}

// void objc_copyStruct(void *dest, const void *src, ptrdiff_t size, BOOL atomic, BOOL hasStrong)
B32_THUNK(_objc_copyStruct) {
    GuestAddr dst = c.args.ptr();
    GuestAddr src = c.args.ptr();
    std::memmove(c.mem.ptr<uint8_t>(dst), c.mem.ptr<uint8_t>(src), c.args.u32());
}

// --- runtime queries -----------------------------------------------------------

B32_THUNK(_objc_getClass) {
    ClassInfo *info = bridge(c).classNamed(c.mem.cstr(c.args.ptr()));
    c.ret(info ? info->addr : 0);
}
// int objc_getClassList(Class *buffer, int count): the app's own classes;
// SDKs look through them for subclasses of their own.
// int objc_getClassList(Class *buffer, int count): the guest's classes, then the host's from the public system
// frameworks (/System/Library/Frameworks), libobjc (NSObject) and Bridge32's stand-ins for system classes, names
// that start with an underscore left out, as guest stubs. PyObjC 1.x's loadBundle puts every listed class into the module it fills (Foundation, AppKit); with
// the guest's alone, pygame's `from Foundation import *` gave no NSObject (Shadow Runner 2210). The host's list is
// taken once.
B32_THUNK(_objc_getClassList) {
    GuestAddr buffer = c.args.ptr();
    int32_t count = c.args.i32();
    std::vector<GuestAddr> classes = bridge(c).guestClasses();
    static std::vector<Class> hostClasses = [] {
        std::vector<Class> found;
        const char *libobjc = class_getImageName([NSObject class]);  // NSObject's, Foundation's until 10.8
        // Bridge32's own stand-ins for the classes the system no longer has (compat.mm: NSAppleMenuController, which
        // pygame 1.7's macosx.py makes).
        const char *own = class_getImageName(objc_getClass("NSAppleMenuController")) ?: "";
        unsigned int n = 0;
        Class *all = objc_copyClassList(&n);
        for (unsigned int i = 0; i < n; i++) {
            const char *name = class_getName(all[i]), *image = class_getImageName(all[i]);
            if (name[0] == '_' || std::strchr(name, '.') || !image) continue;
            bool standIn = std::strcmp(image, own) == 0 && (std::strncmp(name, "NS", 2) == 0 || std::strncmp(name, "QT", 2) == 0);
            if (std::strncmp(image, "/System/Library/Frameworks/", 27) != 0 && std::strcmp(image, libobjc) != 0 && !standIn)
                continue;
            found.push_back(all[i]);
        }
        free(all);
        return found;
    }();
    for (Class host : hostClasses)
        if (ClassInfo *stub = bridge(c).stubFor(host)) classes.push_back(stub->addr);
    for (int32_t i = 0; buffer && i < count && size_t(i) < classes.size(); i++)
        c.mem.write<uint32_t>(buffer + uint32_t(i) * 4, classes[size_t(i)]);
    c.ret(uint32_t(classes.size()));
}

// void objc_addClass(Class): the Objective-C 1 runtime's (Bridge::addLegacyClass).
B32_THUNK(_objc_addClass) { bridge(c).addLegacyClass(c.args.ptr()); }

// BOOL class_conformsToProtocol(Class, Protocol *): a guest Protocol is a
// protocol_t { isa, name, ... }.
B32_THUNK(_class_conformsToProtocol) {
    ClassInfo *cls = bridge(c).classInfo(c.args.ptr());
    GuestAddr protocol = c.args.ptr();
    if (!cls || !protocol) {
        c.ret(0);
        return;
    }
    c.ret(bridge(c).conformsTo(cls, c.mem.cstr(c.mem.read<uint32_t>(protocol + 4))) ? 1 : 0);
}

B32_THUNK(_class_getSuperclass) {
    ClassInfo *cls = bridge(c).classInfo(c.args.ptr());
    if (cls && !cls->isGuest && cls->host && !cls->super) {
        // A host class stub: its superclass comes from the host.
        Class super = class_getSuperclass(cls->host);
        c.ret(super ? bridge(c).toGuest((id)super) : 0);
        return;
    }
    c.ret(cls && cls->super ? cls->super->addr : 0);
}

// void *objc_destructInstance(id): Swift's deallocation of its objects.
B32_THUNK(_objc_destructInstance) {
    GuestAddr object = c.args.ptr();
    if (object) bridge(c).guestObjectDestroyed(object);
    c.ret(object);
}
// id class_createInstance(Class, size_t extraBytes)
B32_THUNK(_class_createInstance) {
    GuestAddr cls = c.args.ptr();
    c.ret(bridge(c).createInstance(cls, c.args.u32()));
}
// id NSAllocateObject(Class, NSUInteger extraBytes, NSZone *): zones are ignored.
B32_THUNK(_NSAllocateObject) {
    GuestAddr cls = c.args.ptr();
    c.ret(bridge(c).createInstance(cls, c.args.u32()));
}
// id NSCopyObject(id, NSUInteger extraBytes, NSZone *): another object of the class with the same
// ivars, as bytes (nothing they point to is retained). A guest object's ivars are its guest memory.
B32_THUNK(_NSCopyObject) {
    GuestAddr object = c.args.ptr();
    uint32_t extra = c.args.u32();
    if (!object) return c.ret(0);
    ClassInfo *cls = bridge(c).classOf(object);
    if (cls && cls->isGuest) {
        GuestAddr copy = bridge(c).createInstance(cls->addr, extra);
        uint32_t size = cls->instanceSize + extra;
        if (copy && size > 4) c.mem.copyIn(copy + 4, c.mem.ptr<uint8_t>(object + 4), size - 4);
        return c.ret(copy);
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    c.ret(bridge(c).toGuest(NSCopyObject(bridge(c).toHost(object), extra, nullptr)));
#pragma clang diagnostic pop
}
B32_THUNK(_object_dispose) {
    GuestAddr object = c.args.ptr();
    if (object) bridge(c).disposeObject(object);
    c.ret(0);
}
// void NSDeallocateObject(id): as object_dispose (OmniBase's OBObject frees itself so).
B32_THUNK(_NSDeallocateObject) {
    GuestAddr object = c.args.ptr();
    if (object) bridge(c).disposeObject(object);
}
// void NSRecordAllocationEvent(int, id): the allocation history kept for debugging (NSZombie, ObjectAlloc); none here.
B32_THUNK(_NSRecordAllocationEvent) {}
// Class objc_getOrigClass(const char *): the class of that name as it was before any posing; nothing poses here.
B32_THUNK(_objc_getOrigClass) {
    ClassInfo *info = bridge(c).classNamed(c.mem.cstr(c.args.ptr()));
    c.ret(info ? info->addr : 0);
}
// Class objc_readClassPair(Class cls, const struct objc_image_info *)
B32_THUNK(_objc_readClassPair) {
    GuestAddr cls = c.args.ptr();
    ClassInfo *info = bridge(c).addGuestClass(cls);
    log("objc_readClassPair(%s)", info->name.c_str());
    c.ret(cls);
}
B32_THUNK(_objc_lookUpClass) {
    ClassInfo *info = bridge(c).classNamed(c.mem.cstr(c.args.ptr()));
    c.ret(info ? info->addr : 0);
}
B32_THUNK(_object_getClass) {
    GuestAddr obj = c.args.ptr();
    c.ret(obj ? c.mem.read<uint32_t>(obj) : 0);
}
// Class object_setClass(id, Class): the object's isa, and the host object behind it moves to the new class's host
// class when that is no larger, so its memory still holds it. Adobe AIR turns AppKit's menu items into its own
// subclass this way (its NSMenuItem(EvilIsaSwizzling) category).
B32_THUNK(_object_setClass) {
    GuestAddr obj = c.args.ptr(), cls = c.args.ptr();
    if (!obj || !cls) {
        c.ret(0);
        return;
    }
    GuestAddr old = c.mem.read<uint32_t>(obj);
    ClassInfo *info = bridge(c).classInfo(cls);
    if (info && info->host)
        if (id host = bridge(c).toHost(obj); host && object_getClass(host) != info->host &&
                                           class_getInstanceSize(info->host) <= class_getInstanceSize(object_getClass(host)))
            object_setClass(host, info->host);
    c.mem.write<uint32_t>(obj, cls);
    c.ret(old);
}
// const char *object_getClassName(id): its class's name, from the bridge's record of the class, or the host
// object's own (Dream Meanies' cocos2d asks).
B32_THUNK(_object_getClassName) {
    GuestAddr obj = c.args.ptr();
    if (!obj) {
        c.ret(c.rt.internString("nil"));
        return;
    }
    if (ClassInfo *info = bridge(c).classInfo(c.mem.read<uint32_t>(obj))) {
        c.ret(c.rt.internString(info->name));
        return;
    }
    id host = bridge(c).toHost(obj);
    c.ret(c.rt.internString(host ? object_getClassName(host) : "?"));
}
B32_THUNK(_class_getName) {
    GuestAddr cls = c.args.ptr();
    if (ClassInfo *info = bridge(c).classInfo(cls)) {
        c.ret(c.rt.internString(info->name));
        return;
    }
    // A guest class nothing has realized yet (Swift metadata the runtime
    // hasn't handed over): its name is in its class_ro_t (class_t.data and
    // class_ro_t.name are both at offset 16).
    if (!cls || !c.mem.isMapped(cls + 16)) {
        c.ret(c.rt.internString("nil"));
        return;
    }
    GuestAddr ro = c.mem.read<uint32_t>(cls + 16) & ~3u;
    GuestAddr name = ro && c.mem.isMapped(ro + 16) ? c.mem.read<uint32_t>(ro + 16) : 0;
    c.ret(name && c.mem.isMapped(name) ? name : c.rt.internString("?"));
}
B32_THUNK(_sel_registerName) { c.ret(bridge(c).guestSel(c.mem.cstr(c.args.ptr()))); }
B32_THUNK(_sel_getUid) { c.ret(bridge(c).guestSel(c.mem.cstr(c.args.ptr()))); }
B32_THUNK(_sel_getName) { c.ret(c.args.ptr()); }  // a guest SEL is its name string
// BOOL sel_isMapped(SEL): a guest SEL is a name string the bridge gave out, so any non-null one is (MonoMac checks).
B32_THUNK(_sel_isMapped) { c.ret(c.args.ptr() ? 1u : 0u); }

B32_THUNK(_objc_enumerationMutation) { fatal("collection mutated during fast enumeration (from 0x%08x)", c.cpu.returnAddress()); }

#if !defined(B32_GUEST_MAC)  // a Mac guest's are in legacy_thunks.mm
B32_THUNK(_objc_exception_throw) {
    id exception = bridge(c).toHost(c.args.ptr());
    fatal("guest threw %s: %s (exceptions are not supported yet)", [[exception description] UTF8String],
          [exception respondsToSelector:@selector(reason)] ? [[exception reason] UTF8String] : "");
}
#endif

// --- Foundation functions ---------------------------------------------------------

B32_THUNK(_NSLog) {
    NSString *format = bridge(c).toHost(c.args.ptr());
    std::string s = formatGuest(c, [format UTF8String], c.args, describeObject);
    NSLog(@"%s", s.c_str());
}

B32_THUNK(_NSStringFromClass) {
    ClassInfo *info = bridge(c).classInfo(c.args.ptr());
    c.ret(info ? bridge(c).toGuest([NSString stringWithUTF8String:info->name.c_str()]) : 0);
}
B32_THUNK(_NSClassFromString) {
    NSString *name = bridge(c).toHost(c.args.ptr());
    ClassInfo *info = name ? bridge(c).classNamed([name UTF8String]) : nullptr;
    c.ret(info ? info->addr : 0);
}
B32_THUNK(_NSStringFromSelector) {
    GuestAddr sel = c.args.ptr();
    c.ret(sel ? bridge(c).toGuest([NSString stringWithUTF8String:bridge(c).selName(sel)]) : 0);
}
B32_THUNK(_NSSelectorFromString) {
    NSString *name = bridge(c).toHost(c.args.ptr());
    c.ret(name ? bridge(c).guestSel([name UTF8String]) : 0);
}

// NSSearchPathForDirectoriesInDomains(NSSearchPathDirectory, NSSearchPathDomainMask, BOOL)
B32_THUNK(_NSSearchPathForDirectoriesInDomains) {
    NSSearchPathDirectory dir = NSSearchPathDirectory(c.args.u32());
    NSSearchPathDomainMask mask = NSSearchPathDomainMask(c.args.u32());
    BOOL expand = c.args.u32() != 0;
    c.ret(bridge(c).toGuest(NSSearchPathForDirectoriesInDomains(dir, mask, expand)));
}

// --- @synchronized ------------------------------------------------------------------

// @synchronized: the runtime keys its locks by the object's address and never looks inside it, so
// -release can leave a block that ends with objc_sync_exit(self) after [super release] freed self (Xcode 2's
// XCAttributeDictionary does). Each thread remembers the host object each enter was given, so the exit finds
// its lock without asking for an object that has gone.
namespace {
thread_local std::vector<std::pair<GuestAddr, id>> syncHeld;
}  // namespace
B32_THUNK(_objc_sync_enter) {
    GuestAddr addr = c.args.ptr();
    id host = bridge(c).toHost(addr);
    syncHeld.emplace_back(addr, host);
    c.ret(uint32_t(objc_sync_enter(host)));
}
B32_THUNK(_objc_sync_exit) {
    GuestAddr addr = c.args.ptr();
    for (auto it = syncHeld.rbegin(); it != syncHeld.rend(); ++it)
        if (it->first == addr) {
            id host = it->second;
            syncHeld.erase(std::next(it).base());
            c.ret(uint32_t(objc_sync_exit(host)));
            return;
        }
    c.ret(uint32_t(objc_sync_exit(bridge(c).toHost(addr))));
}

// --- @try/@catch support: only reached once something throws -----------------------

B32_THUNK(_objc_begin_catch) { fatal("ObjC exception caught; exceptions are not supported yet"); }
B32_THUNK(_objc_end_catch) { fatal("ObjC exception caught; exceptions are not supported yet"); }
B32_THUNK(_objc_exception_rethrow) { fatal("ObjC exception rethrown; exceptions are not supported yet"); }
B32_THUNK(___objc_personality_v0) { fatal("ObjC exception unwinding is not supported yet"); }
// struct objc_typeinfo { const void *vtable; const char *name; Class cls; }
B32_DATA(_OBJC_EHTYPE_$_NSException, 12) {}
B32_THUNK(dyld_stub_binder) { fatal("lazy binding requested, but every symbol pointer is bound at load time"); }
