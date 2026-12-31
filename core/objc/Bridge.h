// The ObjC bridge: the guest's 32-bit classes and objects on one side, the
// host's 64-bit runtime on the other.
//
// Object model:
//  - Every object the guest sees is laid out as the 32-bit compiler expects:
//    isa at offset 0, the guest's own ivars at their compiled offsets. Which
//    host object it stands for is kept outside guest memory, in a map from
//    guest address to a handle.
//  - A host object reaches the guest as a 4-byte proxy whose isa is a stub
//    class_t for its host class.
//  - Each guest class gets a host "shadow" class with the same name and the
//    corresponding host superclass. Guest-implemented methods are added to it
//    as libffi trampolines into the guest, so the host (nibs, delegates,
//    -description, ...) can call them.
//  - An instance of a guest class is a host object of its shadow class plus a
//    block of guest memory with the guest's ivars. Either half's lifetime is
//    the host object's: a sentinel associated object frees the guest half.
#pragma once

#include "Encoding.h"
#include "core/loader/MachO.h"
#include "core/thunks/Thunks.h"

#include <objc/objc.h>
#include <objc/runtime.h>

#include <cstring>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace b32 {
class Runtime;
}

namespace b32::objc {

// A scalar in guest-layout bytes (guest memory, or an argument's words as the guest stores them),
// in the guest's byte order.
template <typename T> T gload(const uint8_t *p) {
    T v;
    std::memcpy(&v, p, sizeof v);
    return GuestMemory::inGuestOrder(v);
}
template <typename T> void gstore(uint8_t *p, T v) {
    v = GuestMemory::inGuestOrder(v);
    std::memcpy(p, &v, sizeof v);
}

// An argument as its words (registers and stack slots, as Cpu::arg reads them) and as the
// guest-layout bytes toHostValue and toGuestValue take. For a big-endian guest each word is in
// the guest's order, and a scalar narrower than a word is at the word's low-order end.
// argumentBytes turns the words into those bytes in place; argumentBuffer is where to write the
// bytes of an argument into zeroed words, and argumentWords turns them back into words.
const uint8_t *argumentBytes(const Type &type, std::vector<uint32_t> &words);
uint8_t *argumentBuffer(const Type &type, std::vector<uint32_t> &words);
void argumentWords(std::vector<uint32_t> &words);
// A float or double argument (not one inside a struct): where the ABI has registers for them
// (Cpu::floatArgsInRegisters), it goes in the next one.
inline bool isFloatArgument(const Type &type) { return type.code == 'f' || type.code == 'd'; }

constexpr uint32_t kObjectHeaderSize = 4;  // isa

// -description of a guest object, for %@ in guest format strings.
std::string describeObject(Call &c, GuestAddr object);

struct GuestMethod {
    GuestAddr imp;
    std::string types;  // the guest's own (32-bit) encoding
    GuestAddr entry = 0;  // its method_t { SEL, types, IMP } in guest memory
};

struct GuestIvar {
    std::string name;
    GuestAddr offsetVar;  // the guest's OBJC_IVAR_$ variable
    std::string type;
    GuestAddr entry = 0;  // its ivar_t { offset *, name, type, alignment, size }
    // The Objective-C 1 struct objc_ivar { name, type, int offset } the guest is handed (Ivar on i386 and PowerPC):
    // a legacy class's own record, else one made when first asked for (reflection.mm).
    GuestAddr legacy = 0;
};

struct ClassInfo {
    GuestAddr addr = 0;     // guest class_t
    std::string name;
    bool isMeta = false;
    bool isGuest = false;   // defined by the app, as opposed to a host-class stub
    ClassInfo *super = nullptr;
    ClassInfo *meta = nullptr;      // for classes: their metaclass
    ClassInfo *instance = nullptr;  // for metaclasses: their class
    Class host = nullptr;   // shadow class for guest classes; the host class for stubs
    uint32_t instanceSize = kObjectHeaderSize;
    GuestAddr ro = 0;       // its class_ro_t (for a legacy class, one made from it); guest classes
    std::unordered_map<GuestAddr, GuestMethod> methods;  // guest SEL -> method
    std::vector<GuestIvar> ivars;  // guest classes only
    bool initialized = false;      // +initialize has run (guest classes)
};

#if defined(B32_GUEST_MAC)
// A host exception reaching guest code, or a guest throw: Delivered means the
// guest's innermost @try on this thread is resuming (a longjmp, already done
// to the Cpu); OuterFrame that it's in guest code below host frames, so the
// exception must keep unwinding on the host; NoFrame that no @try is waiting.
enum class ExceptionDelivery { Delivered, OuterFrame, NoFrame };
ExceptionDelivery deliverGuestException(Cpu &cpu, GuestAddr exception);
#endif

std::string completeTypes(SEL sel, bool instance, const std::string &types);  // a method's types, with any missing arguments
class Bridge {
public:
    explicit Bridge(Runtime &rt);

    // Loader: ObjC data imports (_OBJC_CLASS_$_..., __objc_empty_cache,
    // ___CFConstantStringClassReference). Returns 0 for other symbols.
    GuestAddr resolveDataSymbol(const std::string &symbol);
    // A host `extern id const` (NSString notification names and keys, mostly)
    // as a guest variable holding its proxy; 0 if the symbol isn't one.
    GuestAddr resolveHostConstant(const std::string &symbol);
    // Uniques selectors, realizes classes and categories, creates shadow classes.
    void setupImage(const Image &image);
    // Calls +load on guest classes and categories, as dyld does before initializers.
    void runLoadMethods(Cpu &cpu);

    // Selectors: a guest SEL is the guest address of its interned name.
    GuestAddr guestSel(const char *name);
    GuestAddr guestSel(SEL sel);
    SEL hostSel(GuestAddr sel);
    const char *selName(GuestAddr sel);
    const char *internedSelName(GuestAddr sel);  // null for a selector string the guest built itself

    // Object conversion in both directions. Identity is preserved: the same
    // host object always maps to the same guest address and back.
    id toHost(GuestAddr object);
    // Whether the address is an object the bridge handed the guest (a handle or an alias), without toHost's checks
    // and fatal ends: an out slot's leftover contents are tested with it.
    bool knowsObject(GuestAddr object);
    // Whether the address is one of the guest's own constant CFStrings (a CFSTR in an image, or one made loose).
    bool isConstantString(GuestAddr object);
    void dropLeftover(id object);
    GuestAddr toGuest(id object);

    // Makes a guest address that isn't a bridged object (a framework's global,
    // like _dispatch_main_q) stand for a host object, both ways.
    void aliasObject(GuestAddr guest, id host);
    bool isAlias(GuestAddr guest);
    // Whether `object` is one of the app's constant strings (@"..." literals).
    bool isConstantString(GuestAddr object) const;

    // A garbage-collected app (its executable built for the collector of Mac OS X 10.5, as Xcode 3 was)
    // leaves memory to the collector: it releases what it never retained and keeps what it never
    // retained. There's no collector here, so nothing it touches is freed: -retain, -release and
    // -autorelease it sends do nothing, and every host object it's handed is kept.
    void setCollecting(bool on) { collecting_ = on; }
    bool collecting() const { return collecting_; }
    // A protocol by name as a guest protocol_t: the app's own, or one standing
    // for the host's; 0 if neither has it.
    GuestAddr protocolNamed(const std::string &name);
    // The modern protocol_t behind a guest protocol (itself, unless it's a
    // legacy image's protocol).
    GuestAddr protocolData(GuestAddr protocol);

    // Reflection (class_getInstanceMethod, method_exchangeImplementations...).
    // A Method is a guest method_t { SEL, types, IMP }: a guest class's own,
    // or for a host method one made once, whose IMP is a stub that calls the
    // host implementation the method had then (so swizzled code can call the
    // original). Setting an IMP updates guest dispatch and the host side.
    GuestAddr findMethod(ClassInfo *cls, GuestAddr sel);
    void setMethodImp(GuestAddr method, GuestAddr imp);
    // class_addMethod (replace = false: fails if the class itself has one)
    // and class_replaceMethod; returns the previous IMP (or 1 for added).
    GuestAddr addMethod(ClassInfo *cls, GuestAddr sel, GuestAddr imp, const std::string &types, bool replace);
    // A guest NSView subclass with its own -lockFocus gets a -viewWillDraw that sends it (shadowViewWillDraw), at
    // the shadow class's making or when -lockFocus is added to it later (MonoMac's classes, made at run time).
    void addViewWillDrawForLockFocus(ClassInfo *cls);
    // The host implementation behind a stub IMP made by findMethod.
    bool hostMethodFor(GuestAddr method, IMP &imp, SEL &sel);
    // Calls a host IMP directly for the guest call in progress (self in r0).
    void callHostImp(Call &c, IMP imp, SEL sel);

    // Runs a guest class's +initialize (its own or inherited, superclasses
    // first) the first time the class or an instance is messaged, as the
    // runtime does. Guest-to-guest sends never pass through the host
    // runtime, which would otherwise do it.
    void ensureInitialized(ClassInfo *cls);

    // Whether a class (guest or host) adopts the protocol named `protocol`,
    // directly, through a protocol it adopts, or through a superclass.
    bool conformsTo(ClassInfo *cls, const std::string &protocol);
    // The 32-bit type encoding of a method some guest protocol adopted by
    // `cls` (or a superclass) declares, required or optional, or "".
    std::string guestProtocolTypes(ClassInfo *cls, const char *sel, bool instance);

    // The app's own classes (not metaclasses), for objc_getClassList.
    std::vector<GuestAddr> guestClasses();

    ClassInfo *classInfo(GuestAddr cls);
    // A class the guest built at run time (objc_readClassPair: Swift's generic classes).
    ClassInfo *addGuestClass(GuestAddr cls) { return realizeGuestClass(cls); }
    // objc_allocateClassPair: a new guest class, usable at once (registering
    // it adds nothing); 0 if a class has the name. class_addIvar: false once
    // the name's taken.
    GuestAddr allocateClassPair(ClassInfo *super, const std::string &name);
    bool addIvar(ClassInfo *cls, const std::string &name, uint32_t size, uint32_t log2Align, const std::string &types);
    ClassInfo *classOf(GuestAddr object);  // via the object's isa
    // Whether the host has moved an instance of guest class `cls` off its
    // shadow class (KVO's NSKVONotifying_ subclass, object_setClass).
    bool hostClassChanged(GuestAddr object, ClassInfo *cls);
    ClassInfo *stubFor(Class hostClass);

    // The objc_msgSend family. `stret` variants take the result pointer in r0;
    // super variants take a struct objc_super * instead of self, whose class
    // is where lookup starts (Super) or the class whose superclass it starts
    // at (Super2, what the compiler emits).
    enum class SuperKind { None, Super, Super2 };
    // `fpret` variants return a floating-point value (only i386 has them).
    void msgSend(Call &c, bool stret, SuperKind kind = SuperKind::None, bool fpret = false);
    // Returns a value already in guest layout to the guest, as its ABI says;
    // `retPtr` is the hidden result pointer when guestReturnClass is Memory.
    void returnToGuest(Call &c, const Type &type, const uint8_t *guest, GuestAddr retPtr);
    // Stores what a guest function returned (`words` is Cpu::call's result)
    // in guest layout, for a type that doesn't come back through memory.
    void resultFromGuest(Cpu &cpu, const Type &type, uint64_t words, uint8_t *guest);

    // Sends a message from host code through the guest's dispatch, so guest
    // overrides run. Arguments are guest words after self and _cmd.
    uint64_t send(GuestAddr receiver, const char *sel, std::initializer_list<uint32_t> args = {});

    // -[NSMutableData mutableBytes]: one guest buffer per object (while its
    // length stays the same), whose contents are copied into the object
    // whenever it crosses back to the host, so guest writes reach it.
    GuestAddr mutableBytes(id data);

    // Guest copies of host memory, freed with `owner` (or never if nil).
    GuestAddr guestCString(const char *s, id owner);
    GuestAddr guestBytes(const void *bytes, uint32_t size, id owner);

    // Value conversion between the ABIs (see Encoding.h for the type rules).
    void toHostValue(const Type &type, const uint8_t *guest, uint8_t *host);
    void toGuestValue(const Type &type, const uint8_t *host, uint8_t *guest);

    // Called by the sentinel when a host object with a guest side deallocates.
    void forget(uint32_t handle);
    // Runs .cxx_destruct (C++ ivars, and ARC's releases of object ivars),
    // subclass first, on the guest half of a host object being destroyed,
    // as objc_destructInstance would; then forgets it.
    void destroyGuestHalf(uint32_t handle);
    // The guest is freeing an object it allocated itself (objc_destructInstance):
    // drops the host half made for it, if any.
    void guestObjectDestroyed(GuestAddr object);
    // object_dispose: a bridged object is disposed of on the host; one the
    // guest allocated itself is freed.
    void disposeObject(GuestAddr object);
    // class_createInstance: both halves without +alloc, the guest half with
    // `extra` bytes after the ivars (swift_allocError keeps the error there).
    GuestAddr createInstance(GuestAddr cls, uint32_t extra);

    // The guest ivar named `key` or `_key` in the class chain of a guest
    // object, for KVC (nib outlets connected straight to ivars).
    const GuestIvar *ivarForKey(ClassInfo *cls, const std::string &key);

    static Bridge *shared();  // the process's bridge, for host callbacks
    bool isShadowClass(Class c);
    // The bundle directory of the guest library that defines shadow class `c` (a framework,
    // a plug-in), or "" for the app's own classes and host classes.
    std::string guestBundlePath(Class c);
    // The bundle directories of the guest libraries loaded so far.
    std::vector<std::string> guestBundlePaths();

    Runtime &runtime() { return rt_; }

    // A class by name: guest classes first, then host classes.
    ClassInfo *classNamed(const std::string &name);
    ClassInfo *stubForName(const std::string &name);
    // objc_addClass: an Objective-C 1 class record made at run time (LegacyImage.mm).
    ClassInfo *addLegacyClass(GuestAddr cls);
    // class_addMethods on a record not yet added: kept for objc_addClass.
    void addPendingLegacyMethods(GuestAddr record, GuestAddr list);

private:
    ClassInfo *makeStub(Class hostClass, const std::string &name);
    ClassInfo *realizeGuestClass(GuestAddr cls);
    // What's left once a class's info is filled in: the host side of it.
    void finishGuestClass(ClassInfo *cls);
    void addCategoryMethods(ClassInfo *cls, const char *category, GuestAddr instanceMethods, GuestAddr classMethods);
    // Legacy __OBJC images (LegacyImage.mm).
    void setupLegacyImage(const Image &image);
    ClassInfo *realizeLegacyClass(GuestAddr cls, ClassInfo *knownSuper = nullptr);
    GuestAddr makeLegacyProtocolList(GuestAddr list);
    GuestAddr makeLegacyDescriptionList(GuestAddr list);
    void prepareLegacyMethods(GuestAddr list);
    GuestAddr makeLegacyRo(uint32_t flags, GuestAddr name, GuestAddr methods, GuestAddr protocols, GuestAddr ivars,
                           GuestAddr properties, uint32_t instanceStart, uint32_t instanceSize);
    void addGuestMethods(ClassInfo *info, GuestAddr methodList);
    void createShadowClass(ClassInfo *info, GuestAddr ro);
    void installTrampoline(Class target, GuestAddr sel, const GuestMethod &method, ClassInfo *owner);
    std::string hostTypesFor(Class lookup, SEL sel, ClassInfo *owner, const std::string &guestTypes);
    void collectProtocols(GuestAddr protocolList, std::vector<std::string> &names);
    GuestAddr allocObject(id object, ClassInfo *isa, uint32_t size);
    // Runs the guest classes' .cxx_construct methods (C++ ivars), superclass
    // first, on a new guest half; not under lock_, since they're guest code.
    void constructIvars(ClassInfo *cls, GuestAddr object);
    id adoptGuestObject(GuestAddr addr, ClassInfo *isa);
    id cfstringToHost(GuestAddr addr);

    // `direct`: call this IMP instead of sending the message (no overrides).
    void hostDispatch(Call &c, GuestAddr receiver, GuestAddr sel, ClassInfo *superInfo, bool stret,
                      IMP direct = nullptr);

    struct MethodOwner {
        ClassInfo *cls;
        GuestAddr sel;
    };
    std::unordered_map<GuestAddr, MethodOwner> methodOwners_;  // method_t -> its class and selector
    struct HostMethod {
        IMP imp;
        SEL sel;
    };
    std::unordered_map<GuestAddr, HostMethod> hostMethods_;  // made-up method_t -> host implementation
    std::unordered_map<void *, GuestAddr> guestMethodForHost_;  // host Method -> made-up method_t

    Runtime &rt_;
    std::recursive_mutex lock_;

    std::unordered_map<std::string, GuestAddr> selByName_;
    std::unordered_map<GuestAddr, std::string> nameBySel_;

    std::unordered_map<GuestAddr, ClassInfo *> classes_;      // guest class_t -> info
    std::unordered_map<Class, ClassInfo *> byHostClass_;       // host or shadow class -> info
    std::unordered_map<std::string, ClassInfo *> stubsByName_;
    std::unordered_map<std::string, std::vector<GuestAddr>> waitingRefs_;  // references to classes that no image had yet
    std::unordered_map<GuestAddr, std::vector<GuestAddr>> guestClassProtocols_;
    std::vector<std::pair<ClassInfo *, GuestAddr>> loadMethods_;  // (class, IMP)

    // Handle table: index -> host object and its guest address.
    std::vector<id> handleObjects_;
    void dropRecord(id object, GuestAddr guest);
    std::unordered_set<id> unmarked_;  // objects that can go without their sentinel (isUnmarkedType)
    std::vector<GuestAddr> handleGuests_;
    std::vector<uint32_t> freeHandles_;
    std::unordered_map<id, GuestAddr> guestByHost_;
    std::unordered_map<GuestAddr, uint32_t> handleByGuest_;
    // Objects the guest allocated itself (Swift's swift_allocObject) whose
    // host half was made later: handle -> the guest isa it was made for.
    std::unordered_map<uint32_t, GuestAddr> adopted_;

    // __cfstring constants: guest address -> immortal host string.
    GuestAddr cfstringIsa_ = 0;
    // The isa of the older compilers' NSConstantString { isa, bytes, length } in __OBJC,__cstring_object
    // (__NSConstantStringClassReference); those strings are listed in cfstringSections_ too.
    GuestAddr nsstringIsa_ = 0;
    std::vector<std::pair<GuestAddr, GuestAddr>> cfstringSections_;
    // Constant strings of images without a __cfstring section (before Mac OS X 10.4's compilers),
    // found in their data by their isa.
    std::unordered_set<GuestAddr> looseCfstrings_;
    std::unordered_map<GuestAddr, id> cfstrings_;

    GuestAddr emptyCache_ = 0;
    std::unordered_map<GuestAddr, id> aliases_;
    std::unordered_map<GuestAddr, std::string> guestProtocols_;  // protocol_t -> name
    std::unordered_map<std::string, GuestAddr> guestProtocolByName_;
    std::unordered_map<GuestAddr, GuestAddr> legacyProtocols_;  // the guest's protocol -> its modern protocol_t
    std::unordered_map<GuestAddr, std::vector<GuestAddr>> pendingLegacyMethods_;  // addPendingLegacyMethods
    std::unordered_map<std::string, GuestAddr> legacyClasses_;   // while reading a legacy image, by name
    Protocol *hostProtocol(const std::string &name);
    std::recursive_mutex initLock_;
    bool running_ = false;     // guest code has started (runLoadMethods)
    bool settingUp_ = false;   // inside setupImage
    bool collecting_ = false;  // see setCollecting
    struct DeferredTrampoline {
        Class target;
        GuestAddr sel;
        GuestMethod method;
        ClassInfo *owner;
    };
    std::vector<DeferredTrampoline> deferredResolvers_;
    std::unordered_map<std::string, GuestAddr> hostConstants_;
    struct MutableBuffer {
        GuestAddr guest;
        uint32_t length;
        Class cls;  // the data's class: another class at the address means the data is gone and the entry stale
        GuestAddr previous = 0;  // the buffer before the last resize, kept for a pointer held across one resize
    };
    std::unordered_map<id, MutableBuffer> mutableBuffers_;  // NSMutableData -> its guest buffer
    void syncMutableBytes(id data);
    void releaseOwnedBuffer(id owner, GuestAddr buffer);

public:
    void forgetMutableBytesOf(id data);  // for the sentinel
    // Calls a host IMP fixed earlier (methodForSelector:'s answer) with the guest's arguments: hostDispatch's `direct`.
    void sendToHostImp(Call &c, GuestAddr receiver, GuestAddr sel, IMP imp) { hostDispatch(c, receiver, sel, nullptr, false, imp); }
private:
};

}  // namespace b32::objc
