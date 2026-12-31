// Host methods that need hand-written argument handling.

#include "Dispatch.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/thunks/Format.h"
#include "core/thunks/CTable.h"
#include "core/thunks/Thunks.h"
#include "core/appkit/Carbon.h"

#import <Foundation/Foundation.h>
#include <cstring>
#include <map>
#include <mutex>
#include <vector>
#include <objc/message.h>

#include <algorithm>
#include <objc/runtime.h>

using namespace b32;
using namespace b32::objc;

namespace {

NSString *formatted(OverrideCall &o) {
    NSString *format = o.bridge.toHost(o.args.ptr());
    std::string s = formatGuest(o.c, [format UTF8String], o.args, describeObject);
    return [NSString stringWithUTF8String:b32::asText(s).c_str()];
}

// Guest objects up to a nil terminator, as host objects.
NSMutableArray *nilTerminated(OverrideCall &o) {
    NSMutableArray *objects = [NSMutableArray array];
    for (GuestAddr obj = o.args.ptr(); obj; obj = o.args.ptr()) [objects addObject:o.bridge.toHost(obj)];
    return objects;
}

std::vector<id> guestIdArray(OverrideCall &o, GuestAddr array, uint32_t count) {
    std::vector<id> objects(count);
    for (uint32_t i = 0; i < count; i++) objects[i] = o.bridge.toHost(o.c.mem.read<uint32_t>(array + i * 4));
    return objects;
}

template <typename... Args> id send(OverrideCall &o, Args... args) {
    return reinterpret_cast<id (*)(id, SEL, Args...)>(objc_msgSend)(o.receiver, o.sel, args...);
}
template <typename... Args> id sendSel(OverrideCall &o, SEL sel, Args... args) {
    return reinterpret_cast<id (*)(id, SEL, Args...)>(objc_msgSend)(o.receiver, sel, args...);
}

void returnObject(OverrideCall &o, id result) { o.c.ret(o.bridge.toGuest(result)); }

}  // namespace

// --- printf-style formats -------------------------------------------------------
// The format is rendered in the guest's calling convention, then handed to
// the host method as "%@" so the host never sees guest varargs.

B32_OVERRIDE("stringWithFormat:", "initWithFormat:", "stringByAppendingFormat:", "localizedStringWithFormat:") {
    NSString *text = formatted(o);
    returnObject(o, reinterpret_cast<id (*)(id, SEL, NSString *, ...)>(objc_msgSend)(o.receiver, o.sel, @"%@", text));
}

// -initWithFormat:arguments: and friends take a va_list: a guest pointer to
// the next stack word. The locale versions render the same way.
B32_OVERRIDE("initWithFormat:arguments:") {
    NSString *format = o.bridge.toHost(o.args.ptr());
    Args va = Args::fromVaList(o.c.cpu, o.args.ptr());
    std::string s = formatGuest(o.c, [format UTF8String], va, describeObject);
    returnObject(o, [static_cast<NSString *>(o.receiver) initWithString:[NSString stringWithUTF8String:b32::asText(s).c_str()]]);
}
B32_OVERRIDE("initWithFormat:locale:arguments:") {
    NSString *format = o.bridge.toHost(o.args.ptr());
    o.args.ptr();  // locale
    Args va = Args::fromVaList(o.c.cpu, o.args.ptr());
    std::string s = formatGuest(o.c, [format UTF8String], va, describeObject);
    returnObject(o, [static_cast<NSString *>(o.receiver) initWithString:[NSString stringWithUTF8String:b32::asText(s).c_str()]]);
}
B32_OVERRIDE("initWithFormat:locale:", "stringWithFormat:locale:") {
    NSString *format = o.bridge.toHost(o.args.ptr());
    o.args.ptr();  // locale
    std::string s = formatGuest(o.c, [format UTF8String], o.args, describeObject);
    NSString *text = [NSString stringWithUTF8String:b32::asText(s).c_str()];
    returnObject(o, o.sel == @selector(stringWithFormat:locale:)
                        ? [static_cast<Class>(o.receiver) stringWithString:text]
                        : [static_cast<NSString *>(o.receiver) initWithString:text]);
}

// +[NSString stringWithString:] given one of the guest's constant strings: the constant itself. Robokill names each
// object's layer with [NSString stringWithString:@""] and finds the layer again by comparing names with ==, which on a
// Mac finds the room's floor layer, so there the call gave back the constant. The host made a new string, no layer
// matched, and every room's floor and walls were added to no layer and never drawn (10 December 2026). Subclasses
// (NSMutableString) and every other argument make a new string as before.
namespace {
bool isStringClass(id receiver) { return receiver == [NSString class]; }
}  // namespace
B32_OVERRIDE_WHEN(isStringClass, "stringWithString:") {
    GuestAddr argument = o.args.ptr();
    if (o.bridge.isConstantString(argument)) return o.c.ret(argument);  // immortal: nothing to retain or release
    returnObject(o, [NSString stringWithString:o.bridge.toHost(argument)]);
}

// +[NSException raise:format:] and +raise:format:arguments: build the reason from the guest's
// arguments, then throw it to the guest, as an exception from any host call is.
namespace {
bool isExceptionClass(id receiver) {
    return object_isClass(receiver) && [static_cast<Class>(receiver) isSubclassOfClass:[NSException class]];
}
void raiseFormatted(OverrideCall &o, NSString *name, NSString *format, Args &args) {
    std::string reason = format ? formatGuest(o.c, format.UTF8String, args, describeObject) : "";
    NSException *e = [static_cast<Class>(o.receiver) exceptionWithName:name
                                                              reason:[NSString stringWithUTF8String:reason.c_str()]
                                                            userInfo:nil];
#if defined(B32_GUEST_MAC)
    ExceptionDelivery delivery = deliverGuestException(o.c.cpu, o.bridge.toGuest(e));
    if (delivery == ExceptionDelivery::Delivered) return;
    if (delivery == ExceptionDelivery::OuterFrame) @throw e;
#endif
    log("+[%s %s] raised %s: %s; returning to the guest", class_getName(static_cast<Class>(o.receiver)), o.name,
        name.UTF8String, reason.c_str());
}
}  // namespace
B32_OVERRIDE_WHEN(isExceptionClass, "raise:format:") {
    NSString *name = o.bridge.toHost(o.args.ptr());
    NSString *format = o.bridge.toHost(o.args.ptr());
    raiseFormatted(o, name, format, o.args);
}
B32_OVERRIDE_WHEN(isExceptionClass, "raise:format:arguments:") {
    NSString *name = o.bridge.toHost(o.args.ptr());
    NSString *format = o.bridge.toHost(o.args.ptr());
    Args va = Args::fromVaList(o.c.cpu, o.args.ptr());
    raiseFormatted(o, name, format, va);
}

// The host's call stack is the emulator's, which a guest can't symbolicate or make sense of
// (frameworks' assertion handlers look its addresses up in the Symbolication framework), so a
// guest sees an empty one.
namespace {
bool isThreadClass(id receiver) {
    return object_isClass(receiver) && [static_cast<Class>(receiver) isSubclassOfClass:[NSThread class]];
}
}  // namespace
B32_OVERRIDE_WHEN(isThreadClass, "callStackReturnAddresses", "callStackSymbols") { returnObject(o, @[]); }

// +[NSAlert alertWithMessageText:defaultButton:alternateButton:otherButton:informativeTextWithFormat:], ...
B32_OVERRIDE("alertWithMessageText:defaultButton:alternateButton:otherButton:informativeTextWithFormat:") {
    NSString *texts[4];
    for (NSString *&text : texts) text = o.bridge.toHost(o.args.ptr());
    NSString *format = o.bridge.toHost(o.args.ptr());
    const std::string s = format ? formatGuest(o.c, format.UTF8String, o.args, describeObject) : "";
    returnObject(o, reinterpret_cast<id (*)(id, SEL, NSString *, NSString *, NSString *, NSString *, NSString *, ...)>(objc_msgSend)(
                        o.receiver, o.sel, texts[0], texts[1], texts[2], texts[3], @"%@", [NSString stringWithUTF8String:b32::asText(s).c_str()] ?: @""));
}
// -[NSAssertionHandler handleFailureInMethod:object:file:lineNumber:description:], ... and handleFailureInFunction:file:lineNumber:
// description:, ...: NSAssert's and NSCAssert's. Each raises NSInternalInconsistencyException.
B32_OVERRIDE("handleFailureInMethod:object:file:lineNumber:description:") {
    const SEL method = o.bridge.hostSel(o.args.ptr());
    id object = o.bridge.toHost(o.args.ptr());
    NSString *file = o.bridge.toHost(o.args.ptr());
    const NSInteger line = o.args.i32();
    NSString *format = o.bridge.toHost(o.args.ptr());
    const std::string s = format ? formatGuest(o.c, format.UTF8String, o.args, describeObject) : "";
    reinterpret_cast<void (*)(id, SEL, SEL, id, NSString *, NSInteger, NSString *, ...)>(objc_msgSend)(o.receiver, o.sel, method, object, file, line, @"%@",
                                                                                                        [NSString stringWithUTF8String:b32::asText(s).c_str()] ?: @"");
}
B32_OVERRIDE("handleFailureInFunction:file:lineNumber:description:") {
    NSString *function = o.bridge.toHost(o.args.ptr()), *file = o.bridge.toHost(o.args.ptr());
    const NSInteger line = o.args.i32();
    NSString *format = o.bridge.toHost(o.args.ptr());
    const std::string s = format ? formatGuest(o.c, format.UTF8String, o.args, describeObject) : "";
    reinterpret_cast<void (*)(id, SEL, NSString *, NSString *, NSInteger, NSString *, ...)>(objc_msgSend)(o.receiver, o.sel, function, file, line, @"%@",
                                                                                                           [NSString stringWithUTF8String:b32::asText(s).c_str()] ?: @"");
}
// -[NSGradient initWithColorsAndLocations:], ...: a colour and a CGFloat (a double among variable arguments) for each stop, to nil, in
// the generic RGB space (NSGradient.h).
B32_OVERRIDE("initWithColorsAndLocations:") {
    NSMutableArray *colors = [NSMutableArray array];
    std::vector<CGFloat> locations;
    for (GuestAddr color = o.args.ptr(); color; color = o.args.ptr()) {
        [colors addObject:o.bridge.toHost(color)];
        locations.push_back(CGFloat(o.args.f64()));
    }
    id space = [objc_getClass("NSColorSpace") performSelector:sel_registerName("genericRGBColorSpace")];
    returnObject(o, sendSel(o, sel_registerName("initWithColors:atLocations:colorSpace:"), colors, locations.data(), space));
}
// Core Image's lists of keys and values, to nil: +[CIFilter filterWithName:keysAndValues:], +[CISampler samplerWithImage:keysAndValues:],
// -[CISampler initWithImage:keysAndValues:]. Passed on without them each gave a filter with no input, and nil for its output (Rawker).
namespace {
NSDictionary *keysAndValues(OverrideCall &o) {
    NSMutableDictionary *all = [NSMutableDictionary dictionary];
    for (GuestAddr key = o.args.ptr(); key; key = o.args.ptr())
        if (id value = o.bridge.toHost(o.args.ptr())) all[o.bridge.toHost(key)] = value;
    return all;
}
bool isFilter(id r) { return !object_isClass(r) && objc_getClass("CIFilter") && [r isKindOfClass:objc_getClass("CIFilter")]; }
}  // namespace
B32_OVERRIDE("filterWithName:keysAndValues:") {
    NSString *name = o.bridge.toHost(o.args.ptr());
    returnObject(o, sendSel(o, sel_registerName("filterWithName:withInputParameters:"), name, keysAndValues(o)));
}
B32_OVERRIDE("samplerWithImage:keysAndValues:", "initWithImage:keysAndValues:") {
    id image = o.bridge.toHost(o.args.ptr());
    const char *sel = std::strncmp(o.name, "init", 4) == 0 ? "initWithImage:options:" : "samplerWithImage:options:";
    returnObject(o, sendSel(o, sel_registerName(sel), image, keysAndValues(o)));
}
// -[CIFilter apply:(CIKernel *), ...]: the kernel's arguments, then options as a key (a string, which is never an argument) and value each.
B32_OVERRIDE_WHEN(isFilter, "apply:") {
    id kernel = o.bridge.toHost(o.args.ptr());
    NSMutableArray *arguments = [NSMutableArray array];
    NSMutableDictionary *options = [NSMutableDictionary dictionary];
    for (GuestAddr next = o.args.ptr(); next; next = o.args.ptr()) {
        id value = o.bridge.toHost(next);
        if (![value isKindOfClass:[NSString class]]) [arguments addObject:value];
        else if (id option = o.bridge.toHost(o.args.ptr())) options[value] = option;
    }
    returnObject(o, sendSel(o, sel_registerName("apply:arguments:options:"), kernel, arguments, options));
}

B32_OVERRIDE("appendFormat:") {
    NSString *text = formatted(o);
    reinterpret_cast<void (*)(id, SEL, NSString *, ...)>(objc_msgSend)(o.receiver, o.sel, @"%@", text);
}

// --- nil-terminated object lists --------------------------------------------------

B32_OVERRIDE("arrayWithObjects:") { returnObject(o, sendSel(o, @selector(arrayWithArray:), nilTerminated(o))); }
B32_OVERRIDE("setWithObjects:") { returnObject(o, sendSel(o, @selector(setWithArray:), nilTerminated(o))); }

// An array the guest made with CFArrayCreateMutable and callbacks that aren't objects' holds plain guest
// values (core/thunks/corefoundation.mm: Xcode 2's bookmarks). Handed to a method that copies it, the
// host would retain the values as pointers, so the copy is made of the objects they stand for.
B32_OVERRIDE("arrayWithArray:", "initWithArray:") {
    id array = o.bridge.toHost(o.args.ptr());
    if (array && (rawCollectionFlags(array) & 1)) {
        NSMutableArray *objects = [NSMutableArray array];
        for (CFIndex i = 0, n = CFArrayGetCount((CFArrayRef)array); i < n; i++)
            [objects addObject:o.bridge.toHost(GuestAddr(uintptr_t(CFArrayGetValueAtIndex((CFArrayRef)array, i))))];
        array = objects;
    }
    returnObject(o, sendSel(o, o.sel, array));
}
B32_OVERRIDE("initWithObjects:") { returnObject(o, sendSel(o, @selector(initWithArray:), nilTerminated(o))); }

B32_OVERRIDE("dictionaryWithObjectsAndKeys:", "initWithObjectsAndKeys:") {
    NSMutableArray *values = [NSMutableArray array], *keys = [NSMutableArray array];
    for (GuestAddr value = o.args.ptr(); value; value = o.args.ptr()) {
        [values addObject:o.bridge.toHost(value)];
        [keys addObject:o.bridge.toHost(o.args.ptr())];
    }
    SEL sel = std::strncmp(o.name, "init", 4) == 0 ? @selector(initWithObjects:forKeys:)
                                                   : @selector(dictionaryWithObjects:forKeys:);
    returnObject(o, sendSel(o, sel, values, keys));
}

// --- id buffers with a count --------------------------------------------------------

B32_OVERRIDE("arrayWithObjects:count:", "initWithObjects:count:", "setWithObjects:count:") {
    GuestAddr array = o.args.ptr();
    uint32_t count = o.args.u32();
    std::vector<id> objects = guestIdArray(o, array, count);
    returnObject(o, send(o, objects.data(), NSUInteger(count)));
}

B32_OVERRIDE("dictionaryWithObjects:forKeys:count:", "initWithObjects:forKeys:count:") {
    GuestAddr values = o.args.ptr();
    GuestAddr keys = o.args.ptr();
    uint32_t count = o.args.u32();
    std::vector<id> hostValues = guestIdArray(o, values, count), hostKeys = guestIdArray(o, keys, count);
    returnObject(o, send(o, hostValues.data(), hostKeys.data(), NSUInteger(count)));
}

// --- fast enumeration ----------------------------------------------------------------
// The guest's NSFastEnumerationState is 32-bit: {state, itemsPtr,
// mutationsPtr, extra[5]}. The host collection is snapshotted on the first
// call and handed out in chunks of guest pointers.

namespace {
// The host's items are kept for the guest until the enumeration ends, and then autoreleased: an enumerator makes
// each as it goes (NSFileManager's enumeratorAtURL:, whose NSURLs were freed by the time Boxer's loop in Nam read
// the first).
struct Snapshot {
    std::vector<GuestAddr> items;
    NSMutableArray *held = nil;
    size_t next = 0;
};
std::unordered_map<GuestAddr, Snapshot> snapshots;
GuestAddr mutationsWord = 0;
}  // namespace

B32_OVERRIDE("countByEnumeratingWithState:objects:count:") {
    GuestMemory &mem = o.c.mem;
    GuestAddr state = o.args.ptr();
    GuestAddr buffer = o.args.ptr();
    uint32_t length = o.args.u32();
    if (!mutationsWord) mutationsWord = o.c.heap.calloc(1, 4);

    if (mem.read<uint32_t>(state) == 0) {
        Snapshot s;
        s.held = [[NSMutableArray alloc] init];
        if ([o.receiver isKindOfClass:NSArray.class] && (rawCollectionFlags(o.receiver) & 1)) {
            for (CFIndex i = 0, n = CFArrayGetCount((CFArrayRef)o.receiver); i < n; i++)
                s.items.push_back(GuestAddr(uintptr_t(CFArrayGetValueAtIndex((CFArrayRef)o.receiver, i))));
        } else {
            for (id item in (id<NSFastEnumeration>)o.receiver) {
                if (item) [s.held addObject:item];
                s.items.push_back(o.bridge.toGuest(item));
            }
        }
        if (auto old = snapshots.find(state); old != snapshots.end()) [old->second.held autorelease];
        snapshots[state] = std::move(s);
        mem.write<uint32_t>(state, 1);
        mem.write<uint32_t>(state + 8, mutationsWord);
    }
    Snapshot &s = snapshots[state];
    uint32_t n = uint32_t(std::min<size_t>(length, s.items.size() - s.next));
    for (uint32_t i = 0; i < n; i++) mem.write<uint32_t>(buffer + i * 4, s.items[s.next + i]);
    s.next += n;
    mem.write<uint32_t>(state + 4, buffer);
    if (n == 0) {
        [s.held autorelease];
        snapshots.erase(state);
    }
    o.c.ret(n);
}

// --- NSData's bytes --------------------------------------------------------------------------
// The guest gets a copy in guest memory, freed with the data. An immutable
// object's bytes never change, so its copy is made once; a mutable one's is
// its mutableBytes buffer (see Bridge::mutableBytes).

namespace {
bool isData(id receiver) { return [receiver isKindOfClass:[NSData class]]; }
char immutableCopyKey;

GuestAddr guestCopyOfBytes(OverrideCall &o) {
    NSData *data = o.receiver;
    bool isMutable = [data isKindOfClass:[NSMutableData class]];
    // Bytes the guest is writing through mutableBytes: the same buffer.
    if (isMutable) return o.bridge.mutableBytes(data);
    if (!isMutable)
        if (NSNumber *cached = objc_getAssociatedObject(data, &immutableCopyKey)) return cached.unsignedIntValue;
    GuestAddr copy = o.bridge.guestBytes(data.bytes, uint32_t(data.length), data);
    if (!isMutable) objc_setAssociatedObject(data, &immutableCopyKey, @(copy), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return copy;
}
}  // namespace

B32_OVERRIDE_WHEN(isData, "bytes") { o.c.ret(guestCopyOfBytes(o)); }
B32_OVERRIDE_WHEN(isData, "mutableBytes") { o.c.ret(o.bridge.mutableBytes(o.receiver)); }

// - (const uint8_t *)decodeBytesForKey:(NSString *)key returnedLength:(NSUInteger *)length, and
// - (void *)decodeBytesWithReturnedLength:(NSUInteger *)length: a copy in guest memory, freed with the coder. The type of
// the first is written as a C string's ('*'), and a copy of one stops at the first zero byte: The Incident's fonts begin
// with zeros, and the game had no text.
namespace {
bool isHostCoder(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSCoder class]]; }
void returnDecoded(OverrideCall &o, const void *bytes, NSUInteger length, GuestAddr out) {
    if (out) o.c.mem.write<uint32_t>(out, uint32_t(length));
    o.c.ret(bytes && length ? o.bridge.guestBytes(bytes, uint32_t(length), o.receiver) : 0);
}
}  // namespace
B32_OVERRIDE_WHEN(isHostCoder, "decodeBytesForKey:returnedLength:") {
    NSString *key = o.bridge.toHost(o.args.ptr());
    GuestAddr out = o.args.ptr();
    NSUInteger length = 0;
    const uint8_t *bytes = key ? [(NSCoder *)o.receiver decodeBytesForKey:key returnedLength:&length] : nullptr;
    returnDecoded(o, bytes, length, out);
}
B32_OVERRIDE_WHEN(isHostCoder, "decodeBytesWithReturnedLength:") {
    GuestAddr out = o.args.ptr();
    NSUInteger length = 0;
    const void *bytes = [(NSCoder *)o.receiver decodeBytesWithReturnedLength:&length];
    returnDecoded(o, bytes, length, out);
}

// - (void)enumerateByteRangesUsingBlock:(void (^)(const void *bytes, NSRange, BOOL *stop))
// Host data (dispatch_data from NSURLSession) may be in several pieces, but
// the guest's copy is contiguous: one range, the whole of it.
B32_OVERRIDE_WHEN(isData, "enumerateByteRangesUsingBlock:") {
    GuestAddr block = o.args.ptr();
    NSData *data = o.receiver;
    if (!block || data.length == 0) return;
    GuestAddr stop = o.c.heap.alloc(1);
    o.c.mem.write<uint8_t>(stop, 0);
    Runtime::threadCpu().call(o.c.mem.read<uint32_t>(block + 12),
                              {block, guestCopyOfBytes(o), 0, uint32_t(data.length), stop});
    o.c.heap.free(stop);
}

// --- method lookup ------------------------------------------------------------------------------
// An IMP the guest can call: a guest class's own method, or else a host class's method as that class has it.
// The second is a stub of its own, "__b32imp$<n>", whose thunk sends the message as a super send starting at that
// class: wxWidgets asks [NSView instanceMethodForSelector:@selector(drawRect:)] and calls it on its wxNSView, whose
// own drawRect: is wx's. objc_msgSend, handed out before, sent it from the view's class again, to wx's method, which
// called it again, until the stack ran out (MooPuu). A method returning a struct keeps objc_msgSend, as before:
// whether the guest returns it in memory isn't known from the host's types.
// The stub calls the host's implementation as it was when the IMP was asked for, as the runtime's IMP is: PyObjC 1.x
// takes [NSBundle methodForSelector:@selector(bundleForClass:)], then adds its own +bundleForClass: to NSBundle and calls
// the first from it; a send starting at NSBundle reached the new method again, until the stack ran out (Ren'Py's
// games, 11 December 2026).

namespace {
struct HostImp {
    GuestAddr cls, sel;
    bool fpret;
    IMP imp;  // the host's, when asked for
};
std::mutex hostImpsLock;
std::vector<HostImp> hostImps;
std::map<std::tuple<GuestAddr, GuestAddr, IMP>, GuestAddr> hostImpStubs;

void callHostImp(Call &c) {
    HostImp imp;
    {
        std::lock_guard guard(hostImpsLock);
        imp = hostImps.at(std::strtoul(std::strchr(c.name, '$') + 1, nullptr, 10));
    }
    Bridge &bridge = c.rt.bridge();
    GuestAddr receiver = c.cpu.arg(0);
    if (!receiver) {  // a message to nil
        c.cpu.setResult64(0);
        return;
    }
    bridge.sendToHostImp(c, receiver, imp.sel, imp.imp);
}
ThunkPrefix hostImpThunks("__b32imp$", callHostImp);

GuestAddr hostImp(Bridge &bridge, ClassInfo *cls, GuestAddr sel) {
    GuestAddr send = bridge.runtime().thunks().stubFor("_objc_msgSend");
    if (!cls || !cls->host) return send;
    SEL hostSel = sel_registerName(bridge.selName(sel));
    Method method = cls->isMeta ? class_getClassMethod(cls->instance ? cls->instance->host : nil, hostSel)
                                : class_getInstanceMethod(cls->host, hostSel);
    const char *types = method ? method_getTypeEncoding(method) : nullptr;
    if (!types) return send;
    while (*types && std::strchr("rnNoORV", *types)) types++;
    if (*types == '{' || *types == '(') return send;
    std::lock_guard guard(hostImpsLock);
    IMP impl = method_getImplementation(method);
    auto key = std::make_tuple(cls->addr, sel, impl);
    if (auto it = hostImpStubs.find(key); it != hostImpStubs.end()) return it->second;
    hostImps.push_back({cls->addr, sel, *types == 'f' || *types == 'd', impl});
    GuestAddr stub = bridge.runtime().thunks().stubFor("__b32imp$" + std::to_string(hostImps.size() - 1));
    hostImpStubs[key] = stub;
    return stub;
}

GuestAddr guestImp(Bridge &bridge, ClassInfo *cls, GuestAddr sel) {
    ClassInfo *c = cls;
    for (; c && c->isGuest; c = c->super)
        if (auto it = c->methods.find(sel); it != c->methods.end()) return it->second.imp;
    return hostImp(bridge, c, sel);
}
}  // namespace

// - (IMP)methodForSelector:(SEL)
B32_OVERRIDE("methodForSelector:") {
    GuestAddr sel = o.args.u32();
    ClassInfo *cls = o.bridge.classOf(o.guestReceiver);
    o.c.ret(guestImp(o.bridge, cls, sel));
}

// + (IMP)instanceMethodForSelector:(SEL)
B32_OVERRIDE("instanceMethodForSelector:") {
    GuestAddr sel = o.args.u32();
    ClassInfo *cls = o.bridge.classInfo(o.guestReceiver);
    o.c.ret(guestImp(o.bridge, cls, sel));
}

// IMP class_getMethodImplementation(Class, SEL)
B32_THUNK(_class_getMethodImplementation) {
    ClassInfo *cls = c.rt.bridge().classInfo(c.args.ptr());
    c.ret(guestImp(c.rt.bridge(), cls, c.args.u32()));
}

// --- NSPredicate formats -----------------------------------------------------------------------
// The format's arguments are read in the guest's calling convention and
// handed to the host as an argument array: %@ and %K are objects, integer
// conversions numbers, floating point doubles.

namespace {
NSArray *predicateArguments(OverrideCall &o, NSString *format, Args &args) {
    NSMutableArray *values = [NSMutableArray array];
    const char *p = format.UTF8String;
    while (p && *p) {
        if (*p++ != '%') continue;
        if (*p == '%') {
            p++;
            continue;
        }
        bool wide = false;
        while (*p == 'l' || *p == 'h' || *p == 'q') {
            if (*p == 'q' || (p[0] == 'l' && p[1] == 'l')) wide = true;
            p += (p[0] == 'l' && p[1] == 'l') ? 2 : 1;
        }
        switch (*p++) {
        case '@': case 'K': {
            id value = o.bridge.toHost(args.ptr());
            [values addObject:value ?: [NSNull null]];
            break;
        }
        case 'd': case 'i': case 'c':
            [values addObject:wide ? @(int64_t(args.u64())) : @(args.i32())];
            break;
        case 'u': case 'x': case 'X': case 'o':
            [values addObject:wide ? @(args.u64()) : @(args.u32())];
            break;
        case 'f': case 'e': case 'g': case 'E': case 'G':
            [values addObject:@(args.f64())];
            break;
        case 's': {
            GuestAddr str = args.ptr();
            [values addObject:str ? @(o.c.mem.cstr(str)) : [NSNull null]];
            break;
        }
        default: break;
        }
    }
    return values;
}
}  // namespace

// + (NSPredicate *)predicateWithFormat:(NSString *)format, ...
B32_OVERRIDE("predicateWithFormat:") {
    NSString *format = o.bridge.toHost(o.args.ptr());
    NSArray *values = predicateArguments(o, format, o.args);
    returnObject(o, [NSPredicate predicateWithFormat:format argumentArray:values]);
}
// + (NSPredicate *)predicateWithFormat:(NSString *)format arguments:(va_list)
B32_OVERRIDE("predicateWithFormat:arguments:") {
    NSString *format = o.bridge.toHost(o.args.ptr());
    Args va = Args::fromVaList(o.c.cpu, o.args.ptr());
    returnObject(o, [NSPredicate predicateWithFormat:format argumentArray:predicateArguments(o, format, va)]);
}
// + (NSExpression *)expressionWithFormat:(NSString *)format, ...
B32_OVERRIDE("expressionWithFormat:") {
    NSString *format = o.bridge.toHost(o.args.ptr());
    NSArray *values = predicateArguments(o, format, o.args);
    returnObject(o, [NSExpression expressionWithFormat:format argumentArray:values]);
}

// --- conformsToProtocol: ------------------------------------------------------------------------
// The protocols a guest class adopts are in its guest metadata (shadow
// classes don't adopt them on the host).

// - (BOOL)conformsToProtocol:(Protocol *) and the class method
B32_OVERRIDE("conformsToProtocol:") {
    GuestAddr protocol = o.args.ptr();
    ClassInfo *cls = o.bridge.classOf(o.guestReceiver);
    if (cls && cls->isMeta) cls = cls->instance;
    bool conforms = false;
    if (cls && protocol) conforms = o.bridge.conformsTo(cls, o.c.mem.cstr(o.c.mem.read<uint32_t>(protocol + 4)));
    if (!conforms && protocol)
        conforms = reinterpret_cast<BOOL (*)(id, SEL, id)>(objc_msgSend)(o.receiver, o.sel, o.bridge.toHost(protocol));
    o.c.ret(conforms ? 1 : 0);
}

// --- performSelector: -------------------------------------------------------------------------
// Run as an ordinary guest message send: the result comes back as the
// guest's raw r0, as on iOS, where callers cast performSelector: results
// that aren't objects (the host would try to bridge them as objects).
// A method with more arguments than were given has zeros for the rest. On a Mac it had the stack's leftovers, which a method like
// -selectNone: does not read, but every argument of a host method is converted here (Annotation Transcriber).

B32_OVERRIDE("performSelector:") {
    GuestAddr sel = o.args.u32();
    o.c.ret(uint32_t(o.bridge.send(o.guestReceiver, o.bridge.selName(sel), {0, 0, 0, 0})));
}
B32_OVERRIDE("performSelector:withObject:") {
    GuestAddr sel = o.args.u32(), a = o.args.ptr();
    o.c.ret(uint32_t(o.bridge.send(o.guestReceiver, o.bridge.selName(sel), {a, 0, 0, 0})));
}
B32_OVERRIDE("performSelector:withObject:withObject:") {
    GuestAddr sel = o.args.u32(), a = o.args.ptr(), b = o.args.ptr();
    o.c.ret(uint32_t(o.bridge.send(o.guestReceiver, o.bridge.selName(sel), {a, b, 0, 0})));
}

// --- buffers the guest hands over (bytesNoCopy) ------------------------------------------------------
// Host NSData and NSString keep pointing at the guest's bytes, with no copy;
// when they're done (freeWhenDone, the default) the bytes go back to the
// guest heap, not to the host's free(), which doesn't know them.

namespace {
id dataNoCopy(OverrideCall &o, NSData *allocated, bool hasFreeArg) {
    GuestAddr bytes = o.args.ptr();
    NSUInteger length = o.args.u32();
    bool freeWhenDone = hasFreeArg ? o.args.u32() != 0 : true;
    void *host = bytes ? o.c.mem.ptr<void>(bytes) : nullptr;
    if (!freeWhenDone) return [allocated initWithBytesNoCopy:host length:length freeWhenDone:NO];
    GuestHeap *heap = &o.c.heap;
    return [allocated initWithBytesNoCopy:host length:length deallocator:^(void *, NSUInteger) {
        if (bytes) heap->free(bytes);
    }];
}
}  // namespace

B32_OVERRIDE("dataWithBytesNoCopy:length:") {
    returnObject(o, [dataNoCopy(o, [static_cast<Class>(o.receiver) alloc], false) autorelease]);
}
B32_OVERRIDE("dataWithBytesNoCopy:length:freeWhenDone:") {
    returnObject(o, [dataNoCopy(o, [static_cast<Class>(o.receiver) alloc], true) autorelease]);
}
B32_OVERRIDE("initWithBytesNoCopy:length:") { returnObject(o, dataNoCopy(o, static_cast<NSData *>(o.receiver), false)); }
B32_OVERRIDE("initWithBytesNoCopy:length:freeWhenDone:") {
    returnObject(o, dataNoCopy(o, static_cast<NSData *>(o.receiver), true));
}

// - (instancetype)initWithBytesNoCopy:(void *)bytes length:(NSUInteger)len
//       encoding:(NSStringEncoding)encoding freeWhenDone:(BOOL)freeBuffer
B32_OVERRIDE("initWithBytesNoCopy:length:encoding:freeWhenDone:") {
    GuestAddr bytes = o.args.ptr();
    NSUInteger length = o.args.u32();
    NSStringEncoding encoding = o.args.u32();
    bool freeWhenDone = o.args.u32() != 0;
    void *host = bytes ? o.c.mem.ptr<void>(bytes) : nullptr;
    auto *str = static_cast<NSString *>(o.receiver);
    if (!freeWhenDone) {
        returnObject(o, [str initWithBytesNoCopy:host length:length encoding:encoding freeWhenDone:NO]);
        return;
    }
    GuestHeap *heap = &o.c.heap;
    returnObject(o, [str initWithBytesNoCopy:host length:length encoding:encoding deallocator:^(void *, NSUInteger) {
        if (bytes) heap->free(bytes);
    }]);
}

// --- Core Data: iCloud stores open as local ones ---------------------------------------------------
// The ubiquitous-store options (iOS 5–9 iCloud Core Data) are gone from
// today's Core Data, which refuses a store that asks for them. Without iCloud
// the store was local anyway, so it opens without them.

namespace {
bool isStoreCoordinator(id receiver) { return [receiver isKindOfClass:NSClassFromString(@"NSPersistentStoreCoordinator")]; }
}  // namespace

// - (NSPersistentStore *)addPersistentStoreWithType:(NSString *)type configuration:(NSString *)configuration
//       URL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error
B32_OVERRIDE_WHEN(isStoreCoordinator, "addPersistentStoreWithType:configuration:URL:options:error:") {
    NSString *type = o.bridge.toHost(o.args.ptr());
    NSString *configuration = o.bridge.toHost(o.args.ptr());
    NSURL *url = o.bridge.toHost(o.args.ptr());
    NSDictionary *options = o.bridge.toHost(o.args.ptr());
    GuestAddr errorOut = o.args.ptr();
    NSMutableDictionary *local = [[options mutableCopy] autorelease];
    for (NSString *key : {@"NSPersistentStoreUbiquitousContentNameKey", @"NSPersistentStoreUbiquitousContentURLKey",
                          @"NSPersistentStoreUbiquitousPeerTokenOption", @"NSPersistentStoreUbiquitousContainerIdentifierKey",
                          @"NSPersistentStoreRebuildFromUbiquitousContentOption",
                          @"NSPersistentStoreRemoveUbiquitousMetadataOption"})
        [local removeObjectForKey:key];
    NSError *error = nil;
    id store = reinterpret_cast<id (*)(id, SEL, NSString *, NSString *, NSURL *, NSDictionary *, NSError **)>(objc_msgSend)(
        o.receiver, o.sel, type, configuration, url, local, &error);
    if (!store && errorOut) o.c.mem.write<uint32_t>(errorOut, o.bridge.toGuest(error));
    returnObject(o, store);
}

// --- NSMapTable with non-object sides (NSPointerFunctions personalities) --------------------------
// A side configured for opaque pointers, integers, C strings or structs holds
// plain guest values, not objects: the host table keeps them as opaque
// pointers and these overrides pass them through unconverted. Struct values
// with copy-in are copied into the guest heap, sized by the guest's own size
// function. The guest's callbacks (size, hash, description...) are kept here
// and never handed to the host, which would call guest code natively.

namespace {

constexpr NSUInteger kPersonalityMask = 0xFF00, kMemoryMask = 0xFF;
constexpr NSUInteger kObjectPersonality = 0, kObjectPointerPersonality = 0x200, kStructPersonality = 0x400;
constexpr NSUInteger kCopyIn = 0x10000;

char kOptionsKey, kSizeFunctionKey, kTableSidesKey;

bool isPointerFunctions(id receiver) {
    return [receiver isKindOfClass:objc_getClass("NSPointerFunctions")] ||
           receiver == (id)objc_getClass("NSPointerFunctions");
}
bool isMapTable(id receiver) {
    return [receiver isKindOfClass:objc_getClass("NSMapTable")] || receiver == (id)objc_getClass("NSMapTable");
}

bool holdsObjects(NSUInteger options) {
    NSUInteger personality = options & kPersonalityMask;
    return personality == kObjectPersonality || personality == kObjectPointerPersonality;
}

// How one side of a guest map table holds its values.
struct Side {
    bool raw = false;            // plain guest values, not objects
    GuestAddr copyStructSize = 0;  // a struct personality with copy-in: the guest's size function
};
struct Sides {
    Side key, value;
};

Side sideFor(NSPointerFunctions *functions) {
    NSUInteger options = [objc_getAssociatedObject(functions, &kOptionsKey) unsignedIntegerValue];
    Side side;
    side.raw = !holdsObjects(options);
    if ((options & kPersonalityMask) == kStructPersonality && (options & kCopyIn))
        side.copyStructSize = GuestAddr([objc_getAssociatedObject(functions, &kSizeFunctionKey) unsignedIntValue]);
    return side;
}

// Host pointer functions for a side: raw ones become opaque pointers kept as they are.
NSPointerFunctions *hostFunctions(NSPointerFunctions *functions, const Side &side) {
    if (!side.raw) return functions;
    return [NSPointerFunctions pointerFunctionsWithOptions:NSPointerFunctionsOpaquePersonality |
                                                           NSPointerFunctionsOpaqueMemory];
}

const Sides *sidesOf(id table) {
    NSValue *value = objc_getAssociatedObject(table, &kTableSidesKey);
    return value ? static_cast<const Sides *>(value.pointerValue) : nullptr;
}

const void *hostKeyOrValue(OverrideCall &o, const Side &side, GuestAddr value) {
    if (!side.raw) return (const void *)o.bridge.toHost(value);
    if (side.copyStructSize && value) {
        uint32_t size = uint32_t(Runtime::threadCpu().call(side.copyStructSize, {value}));
        GuestAddr copy = o.c.heap.alloc(std::max(size, 1u));
        o.c.mem.copyIn(copy, o.c.mem.ptr<void>(value), size);
        value = copy;
    }
    return reinterpret_cast<const void *>(uintptr_t(value));
}
GuestAddr guestKeyOrValue(OverrideCall &o, const Side &side, const void *value) {
    return side.raw ? GuestAddr(uintptr_t(value)) : o.bridge.toGuest((id)value);
}

bool isRawMapTable(id receiver) { return isMapTable(receiver) && sidesOf(receiver); }

}  // namespace

// + (NSPointerFunctions *)pointerFunctionsWithOptions:(NSPointerFunctionsOptions)options
// - (instancetype)initWithOptions:(NSPointerFunctionsOptions)options: the options are remembered.
B32_OVERRIDE_WHEN(isPointerFunctions, "pointerFunctionsWithOptions:") {
    NSUInteger options = o.args.u32();
    NSPointerFunctions *functions = [NSPointerFunctions pointerFunctionsWithOptions:options];
    objc_setAssociatedObject(functions, &kOptionsKey, @(options), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    returnObject(o, functions);
}
B32_OVERRIDE_WHEN(isPointerFunctions, "initWithOptions:") {
    NSUInteger options = o.args.u32();
    NSPointerFunctions *functions = [static_cast<NSPointerFunctions *>(o.receiver) initWithOptions:options];
    objc_setAssociatedObject(functions, &kOptionsKey, @(options), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    returnObject(o, functions);
}
// The size function is kept for struct copy-in; the guest's other callbacks
// have nothing to do on a side the host holds as opaque pointers.
B32_OVERRIDE_WHEN(isPointerFunctions, "setSizeFunction:") {
    objc_setAssociatedObject(o.receiver, &kSizeFunctionKey, @(o.args.ptr()), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
B32_OVERRIDE_WHEN(isPointerFunctions, "setHashFunction:", "setIsEqualFunction:", "setDescriptionFunction:",
                  "setAcquireFunction:", "setRelinquishFunction:") {
    o.args.ptr();
}

// - (instancetype)initWithKeyPointerFunctions:(NSPointerFunctions *)keyFunctions
//       valuePointerFunctions:(NSPointerFunctions *)valueFunctions capacity:(NSUInteger)capacity
B32_OVERRIDE_WHEN(isMapTable, "initWithKeyPointerFunctions:valuePointerFunctions:capacity:") {
    NSPointerFunctions *keys = o.bridge.toHost(o.args.ptr());
    NSPointerFunctions *values = o.bridge.toHost(o.args.ptr());
    NSUInteger capacity = o.args.u32();
    Side keySide = sideFor(keys), valueSide = sideFor(values);
    NSMapTable *table = [static_cast<NSMapTable *>(o.receiver) initWithKeyPointerFunctions:hostFunctions(keys, keySide)
                                                                    valuePointerFunctions:hostFunctions(values, valueSide)
                                                                                 capacity:capacity];
    if (table && (keySide.raw || valueSide.raw))
        objc_setAssociatedObject(table, &kTableSidesKey, [NSValue valueWithPointer:new Sides{keySide, valueSide}],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    returnObject(o, table);
}

// - (instancetype)initWithKeyOptions:(NSPointerFunctionsOptions)keyOptions
//       valueOptions:(NSPointerFunctionsOptions)valueOptions capacity:(NSUInteger)capacity
// + (NSMapTable *)mapTableWithKeyOptions:(NSPointerFunctionsOptions)keyOptions valueOptions:(NSPointerFunctionsOptions)valueOptions
// The same, from the options themselves.
namespace {
NSPointerFunctionsOptions hostOptions(NSUInteger options) {
    return holdsObjects(options) ? options : NSPointerFunctionsOpaquePersonality | NSPointerFunctionsOpaqueMemory;
}
NSMapTable *rememberSides(NSMapTable *table, NSUInteger keyOptions, NSUInteger valueOptions) {
    Side keySide{!holdsObjects(keyOptions), 0}, valueSide{!holdsObjects(valueOptions), 0};
    if (table && (keySide.raw || valueSide.raw))
        objc_setAssociatedObject(table, &kTableSidesKey, [NSValue valueWithPointer:new Sides{keySide, valueSide}],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return table;
}
}  // namespace
B32_OVERRIDE_WHEN(isMapTable, "initWithKeyOptions:valueOptions:capacity:") {
    NSUInteger keyOptions = o.args.u32(), valueOptions = o.args.u32(), capacity = o.args.u32();
    NSMapTable *table = [static_cast<NSMapTable *>(o.receiver) initWithKeyOptions:hostOptions(keyOptions)
                                                                     valueOptions:hostOptions(valueOptions)
                                                                         capacity:capacity];
    returnObject(o, rememberSides(table, keyOptions, valueOptions));
}
B32_OVERRIDE_WHEN(isMapTable, "mapTableWithKeyOptions:valueOptions:") {
    NSUInteger keyOptions = o.args.u32(), valueOptions = o.args.u32();
    NSMapTable *table = [static_cast<Class>(o.receiver) mapTableWithKeyOptions:hostOptions(keyOptions)
                                                                  valueOptions:hostOptions(valueOptions)];
    returnObject(o, rememberSides(table, keyOptions, valueOptions));
}

B32_OVERRIDE_WHEN(isRawMapTable, "setObject:forKey:") {
    const Sides *sides = sidesOf(o.receiver);
    const void *value = hostKeyOrValue(o, sides->value, o.args.ptr());
    const void *key = hostKeyOrValue(o, Side{sides->key.raw, 0}, o.args.ptr());
    [static_cast<NSMapTable *>(o.receiver) setObject:(id)value forKey:(id)key];
}
B32_OVERRIDE_WHEN(isRawMapTable, "objectForKey:") {
    const Sides *sides = sidesOf(o.receiver);
    const void *key = hostKeyOrValue(o, Side{sides->key.raw, 0}, o.args.ptr());
    o.c.ret(guestKeyOrValue(o, sides->value, (const void *)[static_cast<NSMapTable *>(o.receiver) objectForKey:(id)key]));
}
B32_OVERRIDE_WHEN(isRawMapTable, "removeObjectForKey:") {
    const Sides *sides = sidesOf(o.receiver);
    const void *key = hostKeyOrValue(o, Side{sides->key.raw, 0}, o.args.ptr());
    [static_cast<NSMapTable *>(o.receiver) removeObjectForKey:(id)key];
}

// --- bundles live as long as the process ------------------------------------------------------------
// As on the systems of the time (and core/appkit/compat.mm keeps every bundle made), a guest's -release
// of an NSBundle does nothing: frameworks then took a bundle without retaining it and released it later,
// several holders the same one.
namespace {
bool isBundle(id receiver) { return [receiver isKindOfClass:[NSBundle class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isBundle, "release") {}

// --- URL strings that are no URL -------------------------------------------------------------------
// Before macOS 14's SDK (NSURL.h), +URLWithString: and -initWithString: answered nil for a string with a space or another character that no
// URL has. For Bridge32, linked against today's, NSURL escapes them and answers a URL. Annotation Transcriber makes one from its own path,
// which has a space in it, and keeps the URL without a retain. The characters are RFC 1738's unsafe ones, less those with a use in a URL.
namespace {
bool isURLOrItsClass(id receiver) {
    return object_isClass(receiver) ? [static_cast<Class>(receiver) isSubclassOfClass:[NSURL class]] : [receiver isKindOfClass:[NSURL class]];
}
bool noURL(NSString *string) {
    static NSCharacterSet *unsafe = [] {
        NSMutableCharacterSet *set = [[NSCharacterSet characterSetWithRange:NSMakeRange(0x21, 0x5E)] mutableCopy];
        [set removeCharactersInString:@"<>\"{}|\\^`"];
        [set invert];
        return set;
    }();
    return string && [string rangeOfCharacterFromSet:unsafe].location != NSNotFound;
}
}  // namespace
B32_OVERRIDE_WHEN(isURLOrItsClass, "URLWithString:", "URLWithString:relativeToURL:", "initWithString:", "initWithString:relativeToURL:") {
    NSString *string = o.bridge.toHost(o.args.ptr());
    if (noURL(string)) return o.c.ret(0);
    if (std::strstr(o.name, "relativeToURL:")) {
        NSURL *base = o.bridge.toHost(o.args.ptr());
        return returnObject(o, sendSel(o, sel_registerName(o.name), string, base));
    }
    returnObject(o, sendSel(o, sel_registerName(o.name), string));
}

// --- file URLs' "localhost" ------------------------------------------------------------------------
// Foundation's release notes for OS X v10.9 (reference/apple-docs/type7/TP40016592.txt): file URLs made from paths
// no longer hold the host "localhost", and -host answers nil. On macOS 10.13 (the 2011 MacBook) a test program
// still got "file://localhost/Users/" from -absoluteString and "localhost" from -host, built against the 10.6 SDK
// as i386 or x86_64, with its SDK field set to 10.13 and with 10.9's Foundation and CoreFoundation versions in its
// load commands; only the system's own Python got "file:///Users/". Monster Shooter The Lost Levels cuts its intro
// movie's path from -absoluteString after "localhost", without checking the search, and threw NSRangeException
// here. The guest gets the old form from those two messages; the URL itself is not changed.
namespace {
bool isHostlessFileURL(id receiver) {
    if (![receiver isKindOfClass:[NSURL class]]) return false;
    NSURL *url = receiver;
    return url.isFileURL && !url.host.length && [url.absoluteString hasPrefix:@"file:///"];
}
}  // namespace
B32_OVERRIDE_WHEN(isHostlessFileURL, "absoluteString") {
    NSString *string = [static_cast<NSURL *>(o.receiver) absoluteString];
    returnObject(o, [@"file://localhost/" stringByAppendingString:[string substringFromIndex:8]]);
}
B32_OVERRIDE_WHEN(isHostlessFileURL, "host") { returnObject(o, @"localhost"); }

#if defined(B32_GUEST_I386) && defined(B32_GUEST_MAC)
// --- a search from past the end --------------------------------------------------------------------
// -[NSString rangeOfString:options:range:] with a range whose end wraps in 32 bits to one inside the string, as a program makes by going on
// from NSNotFound + 1 to the end. The old Foundation found the end in bounds and nothing there. Today's throws, and zonViewer never went on.
namespace {
bool isString(id receiver) { return [receiver isKindOfClass:[NSString class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isString, "rangeOfString:options:range:") {
    NSString *string = o.receiver, *wanted = o.bridge.toHost(o.args.ptr());
    const NSStringCompareOptions options = o.args.u32();
    const uint32_t location = o.args.u32(), length = o.args.u32();
    NSRange found = NSMakeRange(NSNotFound, 0);
    if (!(location > string.length && uint32_t(location + length) <= string.length))
        found = [string rangeOfString:wanted options:options range:NSMakeRange(location, length)];
    o.c.ret64(uint64_t(found.length) << 32 | (found.location == NSNotFound ? 0x7fffffffu : uint32_t(found.location)));
}
#endif

// --- sorting with a guest comparison function -------------------------------------------------------
// -sortedArrayUsingFunction:context: and friends take an NSInteger (*)(id, id, void *), which here is
// guest code: it's called on the guest's CPU with the two objects and the context as they are.

namespace {
bool isArray(id receiver) { return [receiver isKindOfClass:[NSArray class]]; }
NSComparator guestComparator(OverrideCall &o, GuestAddr function, GuestAddr context) {
    Bridge *bridge = &o.bridge;
    return [[^NSComparisonResult(id a, id b) {
        uint32_t result = uint32_t(Runtime::threadCpu().call(function, {bridge->toGuest(a), bridge->toGuest(b), context}));
        int32_t order = int32_t(result);
        return order < 0 ? NSOrderedAscending : order > 0 ? NSOrderedDescending : NSOrderedSame;
    } copy] autorelease];
}
}  // namespace

// -[NSString cStringUsingEncoding:] in an encoding of two or four bytes for a character (NSUnicodeStringEncoding, 10, and the UTF-16 and UTF-32 ones): the program reads as
// many characters as the string's length, but the ordinary way back to it copies bytes up to the first zero one, which is the second byte of a Latin letter. MixMeister BPM
// Analyzer opened "/" for each path so.
namespace {
int characterBytes(NSStringEncoding encoding) {
    switch (encoding) {
    case NSUnicodeStringEncoding: case NSUTF16BigEndianStringEncoding: case NSUTF16LittleEndianStringEncoding: return 2;
    case NSUTF32StringEncoding: case NSUTF32BigEndianStringEncoding: case NSUTF32LittleEndianStringEncoding: return 4;
    default: return 0;
    }
}
bool isTextObject(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:NSString.class]; }
}  // namespace
B32_OVERRIDE_WHEN(isTextObject, "cStringUsingEncoding:") {
    const auto encoding = NSStringEncoding(o.args.u32());
    auto *string = static_cast<NSString *>(o.receiver);
    const int wide = characterBytes(encoding);
    if (!wide) {
        const char *bytes = [string cStringUsingEncoding:encoding];
        return o.c.ret(bytes ? o.bridge.guestCString(bytes, string) : 0);
    }
    // In the program's byte order when the encoding names none, with no mark before the text.
#if defined(B32_GUEST_BIG_ENDIAN)
    const bool big = encoding != NSUTF16LittleEndianStringEncoding && encoding != NSUTF32LittleEndianStringEncoding;
#else
    const bool big = encoding == NSUTF16BigEndianStringEncoding || encoding == NSUTF32BigEndianStringEncoding;
#endif
    NSMutableData *data = [[[string dataUsingEncoding:wide == 2 ? (big ? NSUTF16BigEndianStringEncoding : NSUTF16LittleEndianStringEncoding)
                                                                : (big ? NSUTF32BigEndianStringEncoding : NSUTF32LittleEndianStringEncoding)] mutableCopy] autorelease];
    [data increaseLengthBy:NSUInteger(wide)];
    o.c.ret(o.bridge.guestBytes(data.bytes, data.length, string));
}

// -[NSArray getObjects:], -getObjects:range:, -[NSSet getObjects:count:], -[NSDictionary getObjects:andKeys:] and
// -getObjects:andKeys:count:: a collection's members written to the program's buffers, which have a word for each. The host's
// method writes 8-byte pointers, and past the end of the room made for one it corrupted the host's memory (DiskCatalogMaker's
// Cover Flow panel with a folder of three files open).
namespace {
bool isSet(id receiver) { return [receiver isKindOfClass:[NSSet class]]; }
bool isDictionary(id receiver) { return [receiver isKindOfClass:[NSDictionary class]]; }
void putMember(OverrideCall &o, GuestAddr buffer, NSUInteger index, id member, bool raw) {
    if (buffer) o.c.mem.write<uint32_t>(buffer + uint32_t(index) * 4, raw ? uint32_t(uintptr_t(member)) : o.bridge.toGuest(member));
}
void putDictionary(OverrideCall &o, GuestAddr objects, GuestAddr keys, NSUInteger most) {
    CFDictionaryRef dictionary = (__bridge CFDictionaryRef)o.receiver;
    const NSUInteger count = NSUInteger(CFDictionaryGetCount(dictionary));
    const int raw = rawCollectionFlags(o.receiver);
    std::vector<const void *> k(count), v(count);
    CFDictionaryGetKeysAndValues(dictionary, k.data(), v.data());
    for (NSUInteger i = 0; i < count && i < most; i++) {
        putMember(o, objects, i, (__bridge id)v[i], raw & 1);
        putMember(o, keys, i, (__bridge id)k[i], raw & 2);
    }
}
}  // namespace
B32_OVERRIDE_WHEN(isArray, "getObjects:") {
    GuestAddr buffer = o.args.ptr();
    CFArrayRef array = (__bridge CFArrayRef)o.receiver;
    const bool raw = rawCollectionFlags(o.receiver) & 1;
    for (CFIndex i = 0, count = CFArrayGetCount(array); i < count; i++) putMember(o, buffer, NSUInteger(i), (__bridge id)CFArrayGetValueAtIndex(array, i), raw);
}
B32_OVERRIDE_WHEN(isArray, "getObjects:range:") {
    GuestAddr buffer = o.args.ptr();
    const uint32_t location = o.args.u32(), length = o.args.u32();
    CFArrayRef array = (__bridge CFArrayRef)o.receiver;
    const bool raw = rawCollectionFlags(o.receiver) & 1;
    if (uint64_t(location) + length > uint64_t(CFArrayGetCount(array)))
        [NSException raise:NSRangeException format:@"-[NSArray getObjects:range:]: range {%u, %u} beyond count %ld", location, length, CFArrayGetCount(array)];
    for (uint32_t i = 0; i < length; i++) putMember(o, buffer, i, (__bridge id)CFArrayGetValueAtIndex(array, CFIndex(location) + i), raw);
}
B32_OVERRIDE_WHEN(isSet, "getObjects:count:") {
    GuestAddr buffer = o.args.ptr();
    const uint32_t most = o.args.u32();
    const bool raw = rawCollectionFlags(o.receiver) & 1;
    std::vector<const void *> members(size_t(CFSetGetCount((__bridge CFSetRef)o.receiver)));
    CFSetGetValues((__bridge CFSetRef)o.receiver, members.data());
    for (size_t i = 0; i < members.size() && i < most; i++) putMember(o, buffer, i, (__bridge id)members[i], raw);
}
B32_OVERRIDE_WHEN(isDictionary, "getObjects:andKeys:") {
    GuestAddr objects = o.args.ptr(), keys = o.args.ptr();
    putDictionary(o, objects, keys, NSUIntegerMax);
}
B32_OVERRIDE_WHEN(isDictionary, "getObjects:andKeys:count:") {
    GuestAddr objects = o.args.ptr(), keys = o.args.ptr();
    putDictionary(o, objects, keys, o.args.u32());
}
B32_OVERRIDE_WHEN(isArray, "sortedArrayUsingFunction:context:", "sortedArrayUsingFunction:context:hint:") {
    GuestAddr function = o.args.ptr(), context = o.args.ptr();
    returnObject(o, [static_cast<NSArray *>(o.receiver) sortedArrayUsingComparator:guestComparator(o, function, context)]);
}
B32_OVERRIDE_WHEN(isArray, "sortUsingFunction:context:") {
    GuestAddr function = o.args.ptr(), context = o.args.ptr();
    [static_cast<NSMutableArray *>(o.receiver) sortUsingComparator:guestComparator(o, function, context)];
}
// -[NSView sortSubviewsUsingFunction:context:] has no comparator form, so the host gets a host function whose
// context is the comparator (Hero Academy, a cocos2d game, sorts its views so at its start: the guest function
// called as host code was a bus error, 10 December 2026).
@protocol B32SortsSubviews
- (void)sortSubviewsUsingFunction:(NSComparisonResult (*)(id, id, void *))compare context:(void *)context;
@end
namespace {
bool isView(id receiver) {
    static Class view = NSClassFromString(@"NSView");  // this file has Foundation only
    return view && [receiver isKindOfClass:view];
}
NSComparisonResult byGuestComparator(id a, id b, void *comparator) { return ((NSComparator)comparator)(a, b); }
}  // namespace
B32_OVERRIDE_WHEN(isView, "sortSubviewsUsingFunction:context:") {
    GuestAddr function = o.args.ptr(), context = o.args.ptr();
    [(id<B32SortsSubviews>)o.receiver sortSubviewsUsingFunction:byGuestComparator
                                                        context:(void *)guestComparator(o, function, context)];
}

// --- -keyValueBindingForKey:typeMask: on a guest object ------------------------------------------
// Foundation's old private key-value bindings, which Xcode 3's project unarchiver reads and writes
// through: on 10.5 they went to an object's private setter (_setKey:) or else its instance variable,
// not its public setter (whose side effects need the whole object, and unarchiving fills it in a key
// at a time). Today's Foundation hands back a public setter binding, and a guest object's ivars
// aren't the host's to find, so for a guest object with a _setKey: or an ivar named key or _key, the
// guest gets a binding to that.

@interface B32GuestIvarBinding : NSObject {
@public
    b32::objc::Bridge *bridge;
    Class targetClass;
    NSString *key;
    SEL setter;  // the private setter, or null for the ivar
    b32::GuestAddr offsetVar;
    std::string type;
}
@end
@implementation B32GuestIvarBinding
- (void)dealloc {
    [key release];
    [super dealloc];
}
- (NSString *)key { return key; }
- (Class)targetClass { return targetClass; }
- (BOOL)isScalarProperty { return type.empty() || type[0] != '@'; }
- (b32::GuestAddr)slotIn:(id)object {
    b32::GuestMemory &mem = bridge->runtime().mem();
    return bridge->toGuest(object) + mem.read<uint32_t>(offsetVar);
}
- (void)setValue:(id)value inObject:(id)object {
    if (setter) {
        // A scalar setter gets the value unboxed, as key-value coding unboxes it (Xcode 2's
        // _setActiveArgIndex: takes an unsigned int); a value that can't be (a string for an unsigned
        // int) raises, as it does there, and the key is left.
        NSMethodSignature *signature = [object methodSignatureForSelector:setter];
        const char *arg = signature.numberOfArguments == 3 ? [signature getArgumentTypeAtIndex:2] : "@";
        while (*arg && std::strchr("rnNoORV", *arg)) arg++;
        auto unbox = [&](const char *getter) { return NSSelectorFromString(@(getter)); };
        auto call = [&](auto v) { reinterpret_cast<void (*)(id, SEL, decltype(v))>(objc_msgSend)(object, setter, v); };
        switch (*arg) {
        case 'c': return call(reinterpret_cast<char (*)(id, SEL)>(objc_msgSend)(value, unbox("charValue")));
        case 'C': return call(reinterpret_cast<unsigned char (*)(id, SEL)>(objc_msgSend)(value, unbox("unsignedCharValue")));
        case 'B': return call(reinterpret_cast<bool (*)(id, SEL)>(objc_msgSend)(value, unbox("boolValue")));
        case 's': return call(reinterpret_cast<short (*)(id, SEL)>(objc_msgSend)(value, unbox("shortValue")));
        case 'S': return call(reinterpret_cast<unsigned short (*)(id, SEL)>(objc_msgSend)(value, unbox("unsignedShortValue")));
        case 'i': return call(reinterpret_cast<int (*)(id, SEL)>(objc_msgSend)(value, unbox("intValue")));
        case 'I': return call(reinterpret_cast<unsigned (*)(id, SEL)>(objc_msgSend)(value, unbox("unsignedIntValue")));
        case 'l': return call(reinterpret_cast<int (*)(id, SEL)>(objc_msgSend)(value, unbox("intValue")));
        case 'L': return call(reinterpret_cast<unsigned (*)(id, SEL)>(objc_msgSend)(value, unbox("unsignedIntValue")));
        case 'q': return call(reinterpret_cast<long long (*)(id, SEL)>(objc_msgSend)(value, unbox("longLongValue")));
        case 'Q': return call(reinterpret_cast<unsigned long long (*)(id, SEL)>(objc_msgSend)(value, unbox("unsignedLongLongValue")));
        case 'f': return call(reinterpret_cast<float (*)(id, SEL)>(objc_msgSend)(value, unbox("floatValue")));
        case 'd': return call(reinterpret_cast<double (*)(id, SEL)>(objc_msgSend)(value, unbox("doubleValue")));
        default: return call(value);
        }
    }
    b32::GuestMemory &mem = bridge->runtime().mem();
    b32::GuestAddr slot = [self slotIn:object];
    switch (type.empty() ? '@' : type[0]) {
    case '@': case '#': {
        b32::GuestAddr old = mem.read<uint32_t>(slot);
        [value retain];
        mem.write<uint32_t>(slot, bridge->toGuest(value));
        if (old) [bridge->toHost(old) release];
        return;
    }
    case 'c': case 'C': case 'B': mem.write<uint8_t>(slot, uint8_t([value intValue])); return;
    case 's': case 'S': mem.write<uint16_t>(slot, uint16_t([value intValue])); return;
    case 'q': case 'Q': mem.write<int64_t>(slot, [value longLongValue]); return;
    case 'f': mem.write<float>(slot, [value floatValue]); return;
    case 'd': mem.write<double>(slot, [value doubleValue]); return;
    default: mem.write<uint32_t>(slot, uint32_t([value longLongValue])); return;
    }
}
- (id)getValueFromObject:(id)object {
    return [self valueInObject:object];
}
- (id)valueInObject:(id)object {
    // A getter first, private then public (lastKnownFileType's ivar holds the file type object, its
    // getter the identifier that's archived), then the ivar.
    for (NSString *name : {[@"_" stringByAppendingString:key], key}) {
        SEL getter = NSSelectorFromString(name);
        if (![object respondsToSelector:getter]) continue;
        NSMethodSignature *signature = [object methodSignatureForSelector:getter];
        if (signature.numberOfArguments != 2 || signature.methodReturnType[0] != '@') continue;
        return reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(object, getter);
    }
    if (!offsetVar) return [object valueForKey:key];
    b32::GuestMemory &mem = bridge->runtime().mem();
    b32::GuestAddr slot = [self slotIn:object];
    switch (type.empty() ? '@' : type[0]) {
    case '@': case '#': return bridge->toHost(mem.read<uint32_t>(slot));
    case 'c': return @(int8_t(mem.read<uint8_t>(slot)));
    case 'C': case 'B': return @(mem.read<uint8_t>(slot));
    case 's': return @(int16_t(mem.read<uint16_t>(slot)));
    case 'S': return @(mem.read<uint16_t>(slot));
    case 'q': case 'Q': return @(mem.read<int64_t>(slot));
    case 'f': return @(mem.read<float>(slot));
    case 'd': return @(mem.read<double>(slot));
    case 'I': case 'L': return @(mem.read<uint32_t>(slot));
    default: return @(int32_t(mem.read<uint32_t>(slot)));
    }
}
@end

namespace {
bool isGuestInstance(id receiver) {
    if (!receiver || object_isClass(receiver)) return false;
    Bridge *bridge = Bridge::shared();
    return bridge && bridge->isShadowClass(object_getClass(receiver));
}
}  // namespace
B32_OVERRIDE_WHEN(isGuestInstance, "keyValueBindingForKey:typeMask:") {
    NSString *key = o.bridge.toHost(o.args.ptr());
    uint32_t mask = o.args.u32();
    const GuestIvar *ivar = key.length ? o.bridge.ivarForKey(o.bridge.classOf(o.guestReceiver), key.UTF8String) : nullptr;
    SEL setter = nil;
    if (key.length) {
        NSString *name = [NSString stringWithFormat:@"_set%@%@:", [key substringToIndex:1].uppercaseString, [key substringFromIndex:1]];
        SEL candidate = NSSelectorFromString(name);
        if ([o.receiver respondsToSelector:candidate] && (!ivar || ivar->type.empty() || ivar->type[0] == '@')) setter = candidate;
    }
    if (setter || ivar) {
        B32GuestIvarBinding *binding = [[[B32GuestIvarBinding alloc] init] autorelease];
        binding->bridge = &o.bridge;
        binding->targetClass = object_getClass(o.receiver);
        binding->key = [key copy];
        binding->setter = setter;
        binding->offsetVar = ivar ? ivar->offsetVar : 0;
        binding->type = ivar ? ivar->type : "@";
        return returnObject(o, binding);
    }
    returnObject(o, reinterpret_cast<id (*)(id, SEL, NSString *, NSUInteger)>(objc_msgSend)(o.receiver, o.sel, key, mask));
}

// --- NSHashTable with a non-object personality ---------------------------------------------------
// The same for a hash table made with options for opaque pointers, integers or C strings: the host
// holds the guest's values as they are, which the guest adds and looks up as if they were objects.

namespace {
char kRawHashTableKey;
bool isHashTable(id receiver) {
    return [receiver isKindOfClass:[NSHashTable class]] || receiver == (id)[NSHashTable class];
}
NSHashTable *rememberRawness(NSHashTable *table, NSUInteger options) {
    if (table && !holdsObjects(options))
        objc_setAssociatedObject(table, &kRawHashTableKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return table;
}
bool isRawHashTableReceiver(id receiver) { return isHashTable(receiver) && isRawHashTable(receiver); }
}  // namespace

bool b32::objc::isRawHashTable(id table) {
    return [table isKindOfClass:[NSHashTable class]] && objc_getAssociatedObject(table, &kRawHashTableKey);
}

// + (NSHashTable *)hashTableWithOptions:(NSPointerFunctionsOptions)options
// - (instancetype)initWithOptions:(NSPointerFunctionsOptions)options capacity:(NSUInteger)capacity
B32_OVERRIDE_WHEN(isHashTable, "hashTableWithOptions:") {
    NSUInteger options = o.args.u32();
    returnObject(o, rememberRawness([static_cast<Class>(o.receiver) hashTableWithOptions:options], options));
}
B32_OVERRIDE_WHEN(isHashTable, "initWithOptions:capacity:") {
    NSUInteger options = o.args.u32();
    NSUInteger capacity = o.args.u32();
    returnObject(o, rememberRawness([static_cast<NSHashTable *>(o.receiver) initWithOptions:options capacity:capacity],
                                    options));
}
B32_OVERRIDE_WHEN(isRawHashTableReceiver, "addObject:") {
    [static_cast<NSHashTable *>(o.receiver) addObject:(id)uintptr_t(o.args.ptr())];
}
B32_OVERRIDE_WHEN(isRawHashTableReceiver, "removeObject:") {
    [static_cast<NSHashTable *>(o.receiver) removeObject:(id)uintptr_t(o.args.ptr())];
}
B32_OVERRIDE_WHEN(isRawHashTableReceiver, "member:") {
    o.c.ret(GuestAddr(uintptr_t([static_cast<NSHashTable *>(o.receiver) member:(id)uintptr_t(o.args.ptr())])));
}
B32_OVERRIDE_WHEN(isRawHashTableReceiver, "containsObject:") {
    o.c.ret([static_cast<NSHashTable *>(o.receiver) containsObject:(id)uintptr_t(o.args.ptr())]);
}
B32_OVERRIDE_WHEN(isRawHashTableReceiver, "anyObject") {
    o.c.ret(GuestAddr(uintptr_t([static_cast<NSHashTable *>(o.receiver) anyObject])));
}

// --- NSPointerArray holding objects -------------------------------------------------------------
// Its pointers are void *, which the bridge passes through as plain guest
// values, but an array made for objects (weak or strong) needs host objects:
// a weak one hands the guest address to the host's weak references, which
// crashes (AIDA64). Arrays made for objects are marked, and their pointers
// converted both ways; opaque ones are left as they are.

namespace {

char kObjectArrayKey;

bool isPointerArray(id receiver) {
    return [receiver isKindOfClass:objc_getClass("NSPointerArray")] || receiver == (id)objc_getClass("NSPointerArray");
}
bool isObjectArray(id receiver) {
    return isPointerArray(receiver) && objc_getAssociatedObject(receiver, &kObjectArrayKey);
}

void returnPointerArray(OverrideCall &o, NSPointerArray *array, bool objects) {
    if (array && objects) objc_setAssociatedObject(array, &kObjectArrayKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    returnObject(o, array);
}

}  // namespace

B32_OVERRIDE_WHEN(isPointerArray, "weakObjectsPointerArray") { returnPointerArray(o, [NSPointerArray weakObjectsPointerArray], true); }
B32_OVERRIDE_WHEN(isPointerArray, "strongObjectsPointerArray") {
    returnPointerArray(o, [NSPointerArray strongObjectsPointerArray], true);
}
// + (NSPointerArray *)pointerArrayWithOptions:(NSPointerFunctionsOptions)options
// - (instancetype)initWithOptions:(NSPointerFunctionsOptions)options
B32_OVERRIDE_WHEN(isPointerArray, "pointerArrayWithOptions:") {
    NSUInteger options = o.args.u32();
    returnPointerArray(o, [NSPointerArray pointerArrayWithOptions:options], holdsObjects(options));
}
B32_OVERRIDE_WHEN(isPointerArray, "initWithOptions:") {
    NSUInteger options = o.args.u32();
    returnPointerArray(o, [static_cast<NSPointerArray *>(o.receiver) initWithOptions:options], holdsObjects(options));
}
// + (NSPointerArray *)pointerArrayWithPointerFunctions:(NSPointerFunctions *)functions
// - (instancetype)initWithPointerFunctions:(NSPointerFunctions *)functions
B32_OVERRIDE_WHEN(isPointerArray, "pointerArrayWithPointerFunctions:") {
    NSPointerFunctions *functions = o.bridge.toHost(o.args.ptr());
    Side side = sideFor(functions);
    returnPointerArray(o, [NSPointerArray pointerArrayWithPointerFunctions:hostFunctions(functions, side)], !side.raw);
}
B32_OVERRIDE_WHEN(isPointerArray, "initWithPointerFunctions:") {
    NSPointerFunctions *functions = o.bridge.toHost(o.args.ptr());
    Side side = sideFor(functions);
    returnPointerArray(o, [static_cast<NSPointerArray *>(o.receiver) initWithPointerFunctions:hostFunctions(functions, side)],
                       !side.raw);
}

B32_OVERRIDE_WHEN(isObjectArray, "addPointer:") {
    [static_cast<NSPointerArray *>(o.receiver) addPointer:o.bridge.toHost(o.args.ptr())];
}
B32_OVERRIDE_WHEN(isObjectArray, "insertPointer:atIndex:") {
    id object = o.bridge.toHost(o.args.ptr());
    [static_cast<NSPointerArray *>(o.receiver) insertPointer:object atIndex:o.args.u32()];
}
B32_OVERRIDE_WHEN(isObjectArray, "replacePointerAtIndex:withPointer:") {
    NSUInteger index = o.args.u32();
    [static_cast<NSPointerArray *>(o.receiver) replacePointerAtIndex:index withPointer:o.bridge.toHost(o.args.ptr())];
}
B32_OVERRIDE_WHEN(isObjectArray, "pointerAtIndex:") {
    o.c.ret(o.bridge.toGuest((id)[static_cast<NSPointerArray *>(o.receiver) pointerAtIndex:o.args.u32()]));
}

// --- NSProcessInfo ------------------------------------------------------------------------------
// - (unsigned long long)physicalMemory: what the guest is told
// everywhere else (hw.memsize, host_statistics), not the Mac's (AIDA64
// showed it as 256 GB).
B32_OVERRIDE_WHEN([](id receiver) { return [receiver isKindOfClass:[NSProcessInfo class]]; }, "physicalMemory") {
    o.c.ret64(b32::reportedMemory());
}

// B32_TRACE_FILES=1 also logs -[NSFileManager fileExistsAtPath:] and its answer, which file thunks don't see.
namespace {
bool tracingFileManager(id receiver) {
    static const bool on = getenv("B32_TRACE_FILES") != nullptr;
    return on && !object_isClass(receiver) && [receiver isKindOfClass:[NSFileManager class]];
}
}  // namespace
B32_OVERRIDE_WHEN(tracingFileManager, "fileExistsAtPath:") {
    NSString *path = (NSString *)o.bridge.toHost(o.args.ptr());
    BOOL exists = [(NSFileManager *)o.receiver fileExistsAtPath:path];
    b32::log("fileExistsAtPath(%s) = %d", [path description].UTF8String, exists);
    o.c.ret(exists ? 1u : 0u);
}

// A wrapped bundle's Contents/Info.plist, read as a file through a stream or as data, is the one the program came
// with, which tools/make-app.sh keeps as Contents/B32Guest/Info.plist, not the wrapper's (its executable Bridge32, the
// B32Guest keys added). A GameSalad game checks its publishing_license, a signature over those bytes read with an
// NSInputStream, and stopped at "Validation Failed" with the wrapper's (Bass Cat, 20 December 2026).
namespace {
bool readsWholeFiles(id receiver) {
    for (Class c : {[NSInputStream class], [NSData class]})
        if (object_isClass(receiver) ? [receiver isSubclassOfClass:c] : [receiver isKindOfClass:c]) return true;
    return false;
}
NSString *programInfoPlist(NSString *path) {
    if (![path isKindOfClass:[NSString class]] || ![path hasSuffix:@".app/Contents/Info.plist"]) return path;
    NSString *kept = [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"B32Guest/Info.plist"];
    return [NSFileManager.defaultManager fileExistsAtPath:kept] ? kept : path;
}
}  // namespace
B32_OVERRIDE_WHEN(readsWholeFiles, "inputStreamWithFileAtPath:", "initWithFileAtPath:", "dataWithContentsOfFile:",
                  "initWithContentsOfFile:") {
    returnObject(o, sendSel(o, o.sel, programInfoPlist(o.bridge.toHost(o.args.ptr()))));
}

// --- the listings of NSFileManager -------------------------------------------------------------------------------
// They leave out the companion files of a disk that is not a Mac's, as readdir does here (isCompanionFile, core/thunks/libsystem.cpp).
namespace {
bool isFileManager(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSFileManager class]]; }
bool isCompanionPath(NSString *path) {
    NSString *name = path.lastPathComponent;
    if (![name hasPrefix:@"._"]) return false;
    const int folder = ::open(path.stringByDeletingLastPathComponent.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    const bool companion = folder >= 0 && b32::isCompanionFile(folder, name.fileSystemRepresentation);
    if (folder >= 0) ::close(folder);
    return companion;
}
NSArray *withoutCompanions(NSArray *names, NSString *folder) {
    if (![names isKindOfClass:[NSArray class]]) return names;
    NSMutableArray *left = nil;
    for (NSUInteger i = names.count; i-- > 0;) {
        id name = names[i];
        NSString *path = [name isKindOfClass:[NSURL class]] ? [name path] : [name isKindOfClass:[NSString class]] ? [folder stringByAppendingPathComponent:name] : nil;
        if (!path || !isCompanionPath(path)) continue;
        if (!left) left = [[names mutableCopy] autorelease];
        [left removeObjectAtIndex:i];
    }
    return left ?: names;
}
}  // namespace
B32_OVERRIDE_WHEN(isFileManager, "contentsOfDirectoryAtPath:error:", "subpathsOfDirectoryAtPath:error:") {
    NSString *path = (NSString *)o.bridge.toHost(o.args.ptr());
    const GuestAddr errorOut = o.args.ptr();
    NSError *error = nil;
    NSFileManager *files = (NSFileManager *)o.receiver;
    NSArray *names = !std::strcmp(o.name, "contentsOfDirectoryAtPath:error:") ? [files contentsOfDirectoryAtPath:path error:&error]
                                                                              : [files subpathsOfDirectoryAtPath:path error:&error];
    if (errorOut && !names) o.c.mem.write<uint32_t>(errorOut, error ? o.bridge.toGuest(error) : 0);
    returnObject(o, withoutCompanions(names, path));
}
B32_OVERRIDE_WHEN(isFileManager, "subpathsAtPath:", "directoryContentsAtPath:") {
    NSString *path = (NSString *)o.bridge.toHost(o.args.ptr());
    returnObject(o, withoutCompanions(sendSel(o, o.sel, path), path));
}

// --- NSTask -----------------------------------------------------------------------------------------------------
// A task whose launch path is a program for the guest's CPU runs it in a copy of the launcher, as posix_spawn does
// (core/thunks/spawn.cpp): macOS can't start an i386 or PowerPC program. Goban talks to GNU Go, the gnugo beside it in
// Contents/MacOS, through an NSTask's pipes, and the task never started.
#if defined(B32_GUEST_MAC)
// java.mm's, which the i386 build has.
__attribute__((weak)) std::string b32::withTodaysJava(const std::string &script) { return script; }
namespace {
bool isTask(id receiver) { return [receiver isKindOfClass:[NSTask class]]; }
// Bridge32's settings for a program the task starts, in an environment that the program made without them (Wings3D's launcher).
void giveSettings(NSTask *task) {
    // The child's scripted input is B32_CHILD_CLICKS, not this run's B32_CLICKS (a launcher's clicks), as for
    // posix_spawn and -[NSWorkspace launchApplication:] (AssaultCube's launcher starts its game so).
    NSMutableDictionary *environment = [([task environment] ?: NSProcessInfo.processInfo.environment) mutableCopy];
    for (NSString *key in NSProcessInfo.processInfo.environment)
        if ([key hasPrefix:@"B32_"] && !environment[key]) environment[key] = NSProcessInfo.processInfo.environment[key];
    [environment removeObjectForKey:@"B32_CLICKS"];
    if (NSString *child = environment[@"B32_CHILD_CLICKS"]) {
        environment[@"B32_CLICKS"] = child;
        [environment removeObjectForKey:@"B32_CHILD_CLICKS"];
    }
    [task setEnvironment:environment];
    [environment release];
}
void routeTaskToLauncher(id task) {
    NSString *path = [task launchPath];
    if (!path) return;
    std::string launcher;
    std::vector<std::string> leading;
    if (!b32::guestProgramLaunch(path.UTF8String, launcher, leading)) {
        // A shell with -c and a script: each command as system() has it (Video Ambush's openssl).
        NSArray *given = [task arguments];
        std::vector<std::string> words = {path.UTF8String};
        for (id word in given)
            if ([word isKindOfClass:[NSString class]]) words.push_back([word UTF8String]);
        if (const std::string native = b32::appleSiliconProgram(path.UTF8String, words); !native.empty()) {
            NSMutableArray *arguments = [NSMutableArray array];
            for (size_t i = 1; i < words.size(); i++) [arguments addObject:@(words[i].c_str())];
            [task setLaunchPath:@(native.c_str())];
            return [task setArguments:arguments];
        }
        if (![@[@"sh", @"bash", @"zsh", @"csh", @"tcsh"] containsObject:path.lastPathComponent]) return;
        for (NSUInteger i = 0; i + 1 < given.count; i++) {
            if (![given[i] isEqual:@"-c"] || ![given[i + 1] isKindOfClass:[NSString class]]) continue;
            const std::string script = [given[i + 1] UTF8String], changed = b32::hostShellScript(script);
            if (changed == script) return;
            NSMutableArray *arguments = [[given mutableCopy] autorelease];
            arguments[i + 1] = @(changed.c_str());
            [task setArguments:arguments];
            return giveSettings(task);
        }
        // A shell with a script's file: the same for its text, which is given with -c when something in it changes, and the file's name as $0.
        NSString *file = given.count && [given[0] isKindOfClass:[NSString class]] && ![given[0] hasPrefix:@"-"] ? given[0] : nil;
        NSString *text = file ? [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil] : nil;
        if (!text.length || text.length > 65536) return;
        const std::string script = text.UTF8String, changed = b32::withTodaysJava(b32::hostShellScript(script));
        if (changed == script) return;
        NSMutableArray *arguments = [[given mutableCopy] autorelease];
        [arguments insertObject:@(changed.c_str()) atIndex:0];
        [arguments insertObject:@"-c" atIndex:0];
        [task setArguments:arguments];
        return giveSettings(task);
    }
    NSMutableArray *arguments = [NSMutableArray array];
    for (const std::string &a : leading) [arguments addObject:@(a.c_str())];
    if (NSArray *given = [task arguments]) [arguments addObjectsFromArray:given];
    [task setLaunchPath:@(launcher.c_str())];
    [task setArguments:arguments];
    giveSettings(task);
}
}  // namespace
B32_OVERRIDE_WHEN(isTask, "launch") {
    routeTaskToLauncher(o.receiver);
    send(o);
}
B32_OVERRIDE_WHEN(isTask, "launchAndReturnError:") {
    routeTaskToLauncher(o.receiver);
    GuestAddr errorOut = o.args.ptr();
    NSError *error = nil;
    BOOL ok = [o.receiver launchAndReturnError:&error];
    if (errorOut) o.c.mem.write<uint32_t>(errorOut, error ? o.bridge.toGuest(error) : 0);
    o.c.ret(ok ? 1u : 0u);
}
#endif

// --- CGL objects across the bridge ------------------------------------------------------------------------------
// A guest holds a CGL context or pixel format as the handle the CGL thunks gave it (core/appkit/agl.mm: hostHandle),
// not as a pointer; these AppKit methods take the CGL object itself, so the handle is turned into it (the getters that
// give one, -CGLContextObj and -CGLPixelFormatObj, are core/gl/opengl.mm's).
// Unity 5 players make their context with CGLCreateContext and wrap it so: -initWithCGLContextObj: given the handle as
// a pointer made a context with no pixel format, and its -setView: crashed the process (PAC-MAN 256).
// CGLCreateContext gives the guest a context record rather than a handle (core/appkit/agl.mm), which
// cglFromGuest turns back into the context as it does a handle (Waterblast Smash, ReignMaker, Cabals: Unity 4).
// The AppKit shell's agl.mm replaces this; a build without the shell (the PowerPC core) has handles only.
__attribute__((weak)) CGLContextObj b32::appkit::cglFromGuest(uint32_t handle) {
    return handle ? (CGLContextObj)b32::hostPointer(handle) : nullptr;
}
__attribute__((weak)) uint32_t b32::appkit::guestCGLHandle(CGLContextObj context) {
    return context ? b32::hostHandle(context) : 0;
}
B32_OVERRIDE("initWithCGLContextObj:") {
    void *object = b32::appkit::cglFromGuest(o.args.u32());
    returnObject(o, send(o, object));
}
B32_OVERRIDE("initWithCGLPixelFormatObj:") {
    void *object = b32::hostPointer(o.args.u32());
    returnObject(o, send(o, object));
}
