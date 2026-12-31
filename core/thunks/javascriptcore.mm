// JavaScriptCore's C API for i386 Mac guests (dim3, the engine of Scruffy3D,
// runs its game scripts through it). The host's JavaScriptCore does the work;
// the guest sees its references (contexts, values, objects, strings, classes,
// property name arrays) as 32-bit handles from a table here.
//
// Garbage collection: the collector scans host stacks, not guest memory, so a
// value the guest holds only in its own memory (a local on the guest stack)
// would be collected. Every value handed to the guest is therefore protected
// when it first enters the table, and stays so.
//
// Classes: a guest JSClassDefinition's static values, static functions and
// the constructor of JSObjectMakeConstructor are host libffi closures that
// call the guest's functions. Other class callbacks are not bridged (dim3
// leaves them null); a class with one is logged.

#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/objc/Dispatch.h"

#include <JavaScriptCore/JavaScriptCore.h>
#include <ffi/ffi.h>
#include <objc/message.h>

#include <cstring>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace {

// --- handles -------------------------------------------------------------------

constexpr uint32_t kHandleBase = 0x4a530000;  // 'JS': stands out in a trace, never a small integer
std::mutex handlesLock;
std::vector<const void *> handles;
std::unordered_map<const void *, uint32_t> handleOf;

uint32_t handle(const void *p, bool *inserted = nullptr) {
    if (!p) return 0;
    std::lock_guard guard(handlesLock);
    auto [it, added] = handleOf.emplace(p, kHandleBase + uint32_t(handles.size()));
    if (added) handles.push_back(p);
    if (inserted) *inserted = added;
    return it->second;
}
const void *pointer(uint32_t h) {
    if (!h) return nullptr;
    std::lock_guard guard(handlesLock);
    uint32_t i = h - kHandleBase;
    if (h < kHandleBase || i >= handles.size()) fatal("JavaScriptCore: 0x%08x is not a handle the bridge gave out", h);
    return handles[i];
}

template <typename T> T ref(uint32_t h) { return static_cast<T>(const_cast<void *>(pointer(h))); }
JSContextRef ctxOf(uint32_t h) { return ref<JSContextRef>(h); }
JSValueRef valueOf(uint32_t h) { return ref<JSValueRef>(h); }
JSObjectRef objectOf(uint32_t h) { return ref<JSObjectRef>(h); }
JSStringRef stringOf(uint32_t h) { return ref<JSStringRef>(h); }

// A value for the guest: protected the first time it's seen.
uint32_t guestValue(JSContextRef ctx, JSValueRef v) {
    bool added = false;
    uint32_t h = handle(v, &added);
    if (added && ctx) JSValueProtect(ctx, v);
    return h;
}

// An exception out-parameter: the host writes a local, which goes to the guest's slot if it has one.
struct ExceptionOut {
    Call &c;
    JSContextRef ctx;
    GuestAddr slot;
    JSValueRef value = nullptr;
    ExceptionOut(Call &c, JSContextRef ctx, GuestAddr slot) : c(c), ctx(ctx), slot(slot) {}
    JSValueRef *ptr() { return &value; }
    ~ExceptionOut() {
        if (value) {
            if (slot) c.mem.write<uint32_t>(slot, guestValue(ctx, value));
            else log("JavaScriptCore: %s raised an exception the guest doesn't take", c.name);
        }
    }
};

// A guest array of value handles, as host values.
std::vector<JSValueRef> hostValues(Call &c, uint32_t count, GuestAddr array) {
    std::vector<JSValueRef> values(count);
    for (uint32_t i = 0; i < count; i++) values[i] = valueOf(c.mem.read<uint32_t>(array + 4 * i));
    return values;
}

// --- guest callbacks -------------------------------------------------------------

Runtime &runtime() { return objc::Bridge::shared()->runtime(); }

struct GuestCallback {
    enum Kind { Function, GetProperty, SetProperty, Constructor, Initialize, HasProperty, DeleteProperty, GetPropertyNames,
                HasInstance, ConvertToType } kind;
    GuestAddr fn;
    ffi_cif cif;
    ffi_type *args[6];
};

// Guest memory for the arguments of one callback, freed after it.
struct GuestScratch {
    GuestHeap &heap;
    std::vector<GuestAddr> blocks;
    explicit GuestScratch(GuestHeap &heap) : heap(heap) {}
    GuestAddr alloc(uint32_t size) {
        GuestAddr a = heap.calloc(1, std::max(size, 4u));
        blocks.push_back(a);
        return a;
    }
    ~GuestScratch() {
        for (GuestAddr a : blocks) heap.free(a);
    }
};

void callGuest(ffi_cif *, void *ret, void **args, void *data) {
    auto *cb = static_cast<GuestCallback *>(data);
    Runtime &rt = runtime();
    GuestMemory &mem = rt.mem();
    Cpu &cpu = Runtime::threadCpu();
    GuestScratch scratch(rt.heap());
    auto ptrArg = [&](int i) { return *static_cast<void **>(args[i]); };
    auto ctx = static_cast<JSContextRef>(ptrArg(0));
    uint32_t gctx = handle(ctx);
    // The guest's exception slot, and what it holds afterwards for the host's.
    auto exceptionBack = [&](GuestAddr slot, int hostIndex) {
        uint32_t e = mem.read<uint32_t>(slot);
        auto *hostSlot = *static_cast<JSValueRef **>(args[hostIndex]);
        if (e && hostSlot) *hostSlot = valueOf(e);
    };
    auto argvToGuest = [&](size_t argc, const JSValueRef *argv) {
        GuestAddr a = scratch.alloc(uint32_t(argc * 4));
        for (size_t i = 0; i < argc; i++) mem.write<uint32_t>(a + uint32_t(4 * i), guestValue(ctx, argv[i]));
        return a;
    };
    switch (cb->kind) {
    case GuestCallback::Function: {
        // JSValueRef (ctx, JSObjectRef function, JSObjectRef thisObject, size_t argc, const JSValueRef argv[], JSValueRef *exception)
        size_t argc = *static_cast<size_t *>(args[3]);
        GuestAddr argv = argvToGuest(argc, *static_cast<const JSValueRef **>(args[4]));
        GuestAddr exc = scratch.alloc(4);
        uint32_t r = uint32_t(cpu.call(cb->fn, {gctx, guestValue(ctx, (JSValueRef)ptrArg(1)), guestValue(ctx, (JSValueRef)ptrArg(2)),
                                                uint32_t(argc), argv, exc}));
        exceptionBack(exc, 5);
        *static_cast<JSValueRef *>(ret) = r ? valueOf(r) : JSValueMakeUndefined(ctx);
        break;
    }
    case GuestCallback::GetProperty: {
        // JSValueRef (ctx, JSObjectRef object, JSStringRef propertyName, JSValueRef *exception)
        GuestAddr exc = scratch.alloc(4);
        uint32_t r = uint32_t(cpu.call(cb->fn, {gctx, guestValue(ctx, (JSValueRef)ptrArg(1)), handle(ptrArg(2)), exc}));
        exceptionBack(exc, 3);
        *static_cast<JSValueRef *>(ret) = valueOf(r);
        break;
    }
    case GuestCallback::SetProperty: {
        // bool (ctx, JSObjectRef object, JSStringRef propertyName, JSValueRef value, JSValueRef *exception)
        GuestAddr exc = scratch.alloc(4);
        uint32_t r = uint32_t(cpu.call(cb->fn, {gctx, guestValue(ctx, (JSValueRef)ptrArg(1)), handle(ptrArg(2)),
                                                guestValue(ctx, (JSValueRef)ptrArg(3)), exc}));
        exceptionBack(exc, 4);
        *static_cast<ffi_arg *>(ret) = uint8_t(r);
        break;
    }
    case GuestCallback::Constructor: {
        // JSObjectRef (ctx, JSObjectRef constructor, size_t argc, const JSValueRef argv[], JSValueRef *exception)
        size_t argc = *static_cast<size_t *>(args[2]);
        GuestAddr argv = argvToGuest(argc, *static_cast<const JSValueRef **>(args[3]));
        GuestAddr exc = scratch.alloc(4);
        uint32_t r = uint32_t(cpu.call(cb->fn, {gctx, guestValue(ctx, (JSValueRef)ptrArg(1)), uint32_t(argc), argv, exc}));
        exceptionBack(exc, 4);
        *static_cast<JSObjectRef *>(ret) = r ? objectOf(r) : JSObjectMake(ctx, nullptr, nullptr);
        break;
    }
    case GuestCallback::Initialize:
        // void (ctx, JSObjectRef object)
        cpu.call(cb->fn, {gctx, guestValue(ctx, (JSValueRef)ptrArg(1))});
        break;
    case GuestCallback::HasProperty: {
        // bool (ctx, JSObjectRef object, JSStringRef propertyName)
        uint32_t r = uint32_t(cpu.call(cb->fn, {gctx, guestValue(ctx, (JSValueRef)ptrArg(1)), handle(ptrArg(2))}));
        *static_cast<ffi_arg *>(ret) = uint8_t(r);
        break;
    }
    case GuestCallback::DeleteProperty: {
        // bool (ctx, JSObjectRef object, JSStringRef propertyName, JSValueRef *exception)
        GuestAddr exc = scratch.alloc(4);
        uint32_t r = uint32_t(cpu.call(cb->fn, {gctx, guestValue(ctx, (JSValueRef)ptrArg(1)), handle(ptrArg(2)), exc}));
        exceptionBack(exc, 3);
        *static_cast<ffi_arg *>(ret) = uint8_t(r);
        break;
    }
    case GuestCallback::GetPropertyNames:
        // void (ctx, JSObjectRef object, JSPropertyNameAccumulatorRef)
        cpu.call(cb->fn, {gctx, guestValue(ctx, (JSValueRef)ptrArg(1)), handle(ptrArg(2))});
        break;
    case GuestCallback::HasInstance: {
        // bool (ctx, JSObjectRef constructor, JSValueRef possibleInstance, JSValueRef *exception)
        GuestAddr exc = scratch.alloc(4);
        uint32_t r = uint32_t(cpu.call(cb->fn, {gctx, guestValue(ctx, (JSValueRef)ptrArg(1)), guestValue(ctx, (JSValueRef)ptrArg(2)), exc}));
        exceptionBack(exc, 3);
        *static_cast<ffi_arg *>(ret) = uint8_t(r);
        break;
    }
    case GuestCallback::ConvertToType: {
        // JSValueRef (ctx, JSObjectRef object, JSType type, JSValueRef *exception)
        GuestAddr exc = scratch.alloc(4);
        uint32_t r = uint32_t(cpu.call(cb->fn, {gctx, guestValue(ctx, (JSValueRef)ptrArg(1)), *static_cast<uint32_t *>(args[2]), exc}));
        exceptionBack(exc, 3);
        *static_cast<JSValueRef *>(ret) = r ? valueOf(r) : nullptr;
        break;
    }
    }
}

std::mutex callbacksLock;
std::unordered_map<uint64_t, void *> callbacks;  // (kind, guest fn) -> host function

void *hostCallback(GuestAddr fn, GuestCallback::Kind kind) {
    if (!fn) return nullptr;
    std::lock_guard guard(callbacksLock);
    uint64_t key = (uint64_t(kind) << 32) | fn;
    if (auto it = callbacks.find(key); it != callbacks.end()) return it->second;
    auto *cb = new GuestCallback{kind, fn, {}, {}};
    ffi_type *p = &ffi_type_pointer, *z = &ffi_type_uint64;
    unsigned argc = 0;
    ffi_type *result = p;
    switch (kind) {
    case GuestCallback::Function:
        argc = 6;
        cb->args[0] = p, cb->args[1] = p, cb->args[2] = p, cb->args[3] = z, cb->args[4] = p, cb->args[5] = p;
        break;
    case GuestCallback::GetProperty:
        argc = 4;
        cb->args[0] = p, cb->args[1] = p, cb->args[2] = p, cb->args[3] = p;
        break;
    case GuestCallback::SetProperty:
        argc = 5, result = &ffi_type_uint8;
        cb->args[0] = p, cb->args[1] = p, cb->args[2] = p, cb->args[3] = p, cb->args[4] = p;
        break;
    case GuestCallback::Constructor:
        argc = 5;
        cb->args[0] = p, cb->args[1] = p, cb->args[2] = z, cb->args[3] = p, cb->args[4] = p;
        break;
    case GuestCallback::Initialize:
        argc = 2, result = &ffi_type_void;
        cb->args[0] = p, cb->args[1] = p;
        break;
    case GuestCallback::HasProperty:
        argc = 3, result = &ffi_type_uint8;
        cb->args[0] = p, cb->args[1] = p, cb->args[2] = p;
        break;
    case GuestCallback::DeleteProperty:
    case GuestCallback::HasInstance:
        argc = 4, result = &ffi_type_uint8;
        cb->args[0] = p, cb->args[1] = p, cb->args[2] = p, cb->args[3] = p;
        break;
    case GuestCallback::GetPropertyNames:
        argc = 3, result = &ffi_type_void;
        cb->args[0] = p, cb->args[1] = p, cb->args[2] = p;
        break;
    case GuestCallback::ConvertToType:
        argc = 4;
        cb->args[0] = p, cb->args[1] = p, cb->args[2] = &ffi_type_uint32, cb->args[3] = p;
        break;
    }
    void *code = nullptr;
    auto *closure = static_cast<ffi_closure *>(ffi_closure_alloc(sizeof(ffi_closure), &code));
    if (!closure || ffi_prep_cif(&cb->cif, FFI_DEFAULT_ABI, argc, result, cb->args) != FFI_OK ||
        ffi_prep_closure_loc(closure, &cb->cif, callGuest, cb, code) != FFI_OK)
        fatal("JavaScriptCore: can't make a host callback for guest function 0x%08x", fn);
    callbacks[key] = code;
    return code;
}

const char *copyString(Call &c, GuestAddr s) { return s ? strdup(c.mem.cstr(s)) : nullptr; }

}  // namespace

// --- contexts ----------------------------------------------------------------------

B32_THUNK(_JSContextGroupCreate) { c.ret(handle(JSContextGroupCreate())); }
B32_THUNK(_JSContextGroupRelease) { JSContextGroupRelease(ref<JSContextGroupRef>(c.args.u32())); }
// JSGlobalContextRef JSGlobalContextCreateInGroup(JSContextGroupRef, JSClassRef globalObjectClass)
B32_THUNK(_JSGlobalContextCreateInGroup) {
    auto group = ref<JSContextGroupRef>(c.args.u32());
    auto cls = ref<JSClassRef>(c.args.u32());
    c.ret(handle(JSGlobalContextCreateInGroup(group, cls)));
}
B32_THUNK(_JSGlobalContextCreate) { c.ret(handle(JSGlobalContextCreate(ref<JSClassRef>(c.args.u32())))); }
B32_THUNK(_JSGlobalContextRetain) {
    uint32_t h = c.args.u32();
    JSGlobalContextRetain(ref<JSGlobalContextRef>(h));
    c.ret(h);
}
B32_THUNK(_JSGlobalContextRelease) { JSGlobalContextRelease(ref<JSGlobalContextRef>(c.args.u32())); }
B32_THUNK(_JSContextGetGlobalObject) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(guestValue(ctx, JSContextGetGlobalObject(ctx)));
}
B32_THUNK(_JSContextGetGroup) { c.ret(handle(JSContextGetGroup(ctxOf(c.args.u32())))); }
B32_THUNK(_JSGarbageCollect) { JSGarbageCollect(ctxOf(c.args.u32())); }
// JSValueRef JSEvaluateScript(ctx, JSStringRef script, JSObjectRef thisObject, JSStringRef sourceURL, int line, JSValueRef *exception)
B32_THUNK(_JSEvaluateScript) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSStringRef script = stringOf(c.args.u32());
    JSObjectRef self = objectOf(c.args.u32());
    JSStringRef url = stringOf(c.args.u32());
    int line = c.args.i32();
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(guestValue(ctx, JSEvaluateScript(ctx, script, self, url, line, e.ptr())));
}
// bool JSCheckScriptSyntax(ctx, JSStringRef script, JSStringRef sourceURL, int line, JSValueRef *exception)
B32_THUNK(_JSCheckScriptSyntax) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSStringRef script = stringOf(c.args.u32());
    JSStringRef url = stringOf(c.args.u32());
    int line = c.args.i32();
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(JSCheckScriptSyntax(ctx, script, url, line, e.ptr()));
}

// --- classes -------------------------------------------------------------------------

// JSClassRef JSClassCreate(const JSClassDefinition *): the guest's definition (i386: 17 words: version,
// attributes, className, parentClass, staticValues, staticFunctions, then eleven callbacks) as the host's.
B32_THUNK(_JSClassCreate) {
    GuestAddr d = c.args.ptr();
    auto word = [&](int i) { return c.mem.read<uint32_t>(d + 4 * i); };
    JSClassDefinition def = kJSClassDefinitionEmpty;
    def.version = int(word(0));
    def.attributes = word(1);
    def.className = copyString(c, word(2));
    def.parentClass = ref<JSClassRef>(word(3));
    if (GuestAddr values = word(4)) {
        std::vector<JSStaticValue> list;
        for (GuestAddr v = values; c.mem.read<uint32_t>(v); v += 16)
            list.push_back({copyString(c, c.mem.read<uint32_t>(v)),
                            (JSObjectGetPropertyCallback)hostCallback(c.mem.read<uint32_t>(v + 4), GuestCallback::GetProperty),
                            (JSObjectSetPropertyCallback)hostCallback(c.mem.read<uint32_t>(v + 8), GuestCallback::SetProperty),
                            c.mem.read<uint32_t>(v + 12)});
        list.push_back({nullptr, nullptr, nullptr, 0});
        auto *copy = new JSStaticValue[list.size()];
        std::copy(list.begin(), list.end(), copy);
        def.staticValues = copy;
    }
    if (GuestAddr functions = word(5)) {
        std::vector<JSStaticFunction> list;
        for (GuestAddr f = functions; c.mem.read<uint32_t>(f); f += 12)
            list.push_back({copyString(c, c.mem.read<uint32_t>(f)),
                            (JSObjectCallAsFunctionCallback)hostCallback(c.mem.read<uint32_t>(f + 4), GuestCallback::Function),
                            c.mem.read<uint32_t>(f + 8)});
        list.push_back({nullptr, nullptr, 0});
        auto *copy = new JSStaticFunction[list.size()];
        std::copy(list.begin(), list.end(), copy);
        def.staticFunctions = copy;
    }
    // The class callbacks (Titanium Desktop's bound objects: Number Pyramid). finalize is left out: the collector may
    // run it on a thread with no guest CPU, and what it frees is the guest's; the object's guest data stays.
    using K = GuestCallback;
    def.initialize = (JSObjectInitializeCallback)hostCallback(word(6), K::Initialize);
    if (word(7)) log("JavaScriptCore: class %s's finalize callback isn't called (its objects' guest data stays)",
                     def.className ? def.className : "?");
    def.hasProperty = (JSObjectHasPropertyCallback)hostCallback(word(8), K::HasProperty);
    def.getProperty = (JSObjectGetPropertyCallback)hostCallback(word(9), K::GetProperty);
    def.setProperty = (JSObjectSetPropertyCallback)hostCallback(word(10), K::SetProperty);
    def.deleteProperty = (JSObjectDeletePropertyCallback)hostCallback(word(11), K::DeleteProperty);
    def.getPropertyNames = (JSObjectGetPropertyNamesCallback)hostCallback(word(12), K::GetPropertyNames);
    def.callAsFunction = (JSObjectCallAsFunctionCallback)hostCallback(word(13), K::Function);
    def.callAsConstructor = (JSObjectCallAsConstructorCallback)hostCallback(word(14), K::Constructor);
    def.hasInstance = (JSObjectHasInstanceCallback)hostCallback(word(15), K::HasInstance);
    def.convertToType = (JSObjectConvertToTypeCallback)hostCallback(word(16), K::ConvertToType);
    c.ret(handle(JSClassCreate(&def)));
}
B32_THUNK(_JSClassRelease) { JSClassRelease(ref<JSClassRef>(c.args.u32())); }

// --- objects -------------------------------------------------------------------------

// JSObjectRef JSObjectMake(ctx, JSClassRef, void *data): the private data is a guest pointer.
B32_THUNK(_JSObjectMake) {
    JSContextRef ctx = ctxOf(c.args.u32());
    auto cls = ref<JSClassRef>(c.args.u32());
    GuestAddr data = c.args.ptr();
    c.ret(guestValue(ctx, JSObjectMake(ctx, cls, reinterpret_cast<void *>(uintptr_t(data)))));
}
B32_THUNK(_JSObjectGetPrivate) { c.ret(uint32_t(uintptr_t(JSObjectGetPrivate(objectOf(c.args.u32()))))); }
B32_THUNK(_JSObjectSetPrivate) {
    JSObjectRef o = objectOf(c.args.u32());
    GuestAddr data = c.args.ptr();
    c.ret(JSObjectSetPrivate(o, reinterpret_cast<void *>(uintptr_t(data))));
}
// JSObjectRef JSObjectMakeConstructor(ctx, JSClassRef, JSObjectCallAsConstructorCallback)
B32_THUNK(_JSObjectMakeConstructor) {
    JSContextRef ctx = ctxOf(c.args.u32());
    auto cls = ref<JSClassRef>(c.args.u32());
    auto fn = (JSObjectCallAsConstructorCallback)hostCallback(c.args.ptr(), GuestCallback::Constructor);
    c.ret(guestValue(ctx, JSObjectMakeConstructor(ctx, cls, fn)));
}
// JSObjectRef JSObjectMakeArray(ctx, size_t argc, const JSValueRef args[], JSValueRef *exception), and MakeError
B32_THUNK(_JSObjectMakeArray) {
    JSContextRef ctx = ctxOf(c.args.u32());
    uint32_t argc = c.args.u32();
    std::vector<JSValueRef> values = hostValues(c, argc, c.args.ptr());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(guestValue(ctx, JSObjectMakeArray(ctx, argc, values.data(), e.ptr())));
}
B32_THUNK(_JSObjectMakeError) {
    JSContextRef ctx = ctxOf(c.args.u32());
    uint32_t argc = c.args.u32();
    std::vector<JSValueRef> values = hostValues(c, argc, c.args.ptr());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(guestValue(ctx, JSObjectMakeError(ctx, argc, values.data(), e.ptr())));
}
// JSValueRef JSObjectCallAsFunction(ctx, object, thisObject, size_t argc, const JSValueRef argv[], JSValueRef *exception)
B32_THUNK(_JSObjectCallAsFunction) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSObjectRef fn = objectOf(c.args.u32());
    JSObjectRef self = objectOf(c.args.u32());
    uint32_t argc = c.args.u32();
    std::vector<JSValueRef> values = hostValues(c, argc, c.args.ptr());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(guestValue(ctx, JSObjectCallAsFunction(ctx, fn, self, argc, values.data(), e.ptr())));
}
B32_THUNK(_JSObjectCallAsConstructor) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSObjectRef fn = objectOf(c.args.u32());
    uint32_t argc = c.args.u32();
    std::vector<JSValueRef> values = hostValues(c, argc, c.args.ptr());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(guestValue(ctx, JSObjectCallAsConstructor(ctx, fn, argc, values.data(), e.ptr())));
}
B32_THUNK(_JSObjectIsFunction) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(JSObjectIsFunction(ctx, objectOf(c.args.u32())));
}
B32_THUNK(_JSObjectIsConstructor) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(JSObjectIsConstructor(ctx, objectOf(c.args.u32())));
}
B32_THUNK(_JSObjectHasProperty) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSObjectRef o = objectOf(c.args.u32());
    c.ret(JSObjectHasProperty(ctx, o, stringOf(c.args.u32())));
}
// JSValueRef JSObjectGetProperty(ctx, object, JSStringRef name, JSValueRef *exception)
B32_THUNK(_JSObjectGetProperty) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSObjectRef o = objectOf(c.args.u32());
    JSStringRef name = stringOf(c.args.u32());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(guestValue(ctx, JSObjectGetProperty(ctx, o, name, e.ptr())));
}
B32_THUNK(_JSObjectGetPropertyAtIndex) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSObjectRef o = objectOf(c.args.u32());
    unsigned index = c.args.u32();
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(guestValue(ctx, JSObjectGetPropertyAtIndex(ctx, o, index, e.ptr())));
}
// void JSObjectSetProperty(ctx, object, JSStringRef name, JSValueRef value, JSPropertyAttributes, JSValueRef *exception)
B32_THUNK(_JSObjectSetProperty) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSObjectRef o = objectOf(c.args.u32());
    JSStringRef name = stringOf(c.args.u32());
    JSValueRef v = valueOf(c.args.u32());
    JSPropertyAttributes attributes = c.args.u32();
    ExceptionOut e(c, ctx, c.args.ptr());
    JSObjectSetProperty(ctx, o, name, v, attributes, e.ptr());
}
B32_THUNK(_JSObjectSetPropertyAtIndex) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSObjectRef o = objectOf(c.args.u32());
    unsigned index = c.args.u32();
    JSValueRef v = valueOf(c.args.u32());
    ExceptionOut e(c, ctx, c.args.ptr());
    JSObjectSetPropertyAtIndex(ctx, o, index, v, e.ptr());
}
B32_THUNK(_JSObjectDeleteProperty) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSObjectRef o = objectOf(c.args.u32());
    JSStringRef name = stringOf(c.args.u32());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(JSObjectDeleteProperty(ctx, o, name, e.ptr()));
}
B32_THUNK(_JSObjectCopyPropertyNames) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(handle(JSObjectCopyPropertyNames(ctx, objectOf(c.args.u32()))));
}
B32_THUNK(_JSPropertyNameArrayGetCount) { c.ret(uint32_t(JSPropertyNameArrayGetCount(ref<JSPropertyNameArrayRef>(c.args.u32())))); }
B32_THUNK(_JSPropertyNameArrayGetNameAtIndex) {
    auto names = ref<JSPropertyNameArrayRef>(c.args.u32());
    c.ret(handle(JSPropertyNameArrayGetNameAtIndex(names, c.args.u32())));
}
B32_THUNK(_JSPropertyNameArrayRelease) { JSPropertyNameArrayRelease(ref<JSPropertyNameArrayRef>(c.args.u32())); }
B32_THUNK(_JSPropertyNameArrayRetain) {
    uint32_t h = c.args.u32();
    JSPropertyNameArrayRetain(ref<JSPropertyNameArrayRef>(h));
    c.ret(h);
}
// void JSPropertyNameAccumulatorAddName(JSPropertyNameAccumulatorRef, JSStringRef): inside a getPropertyNames callback.
B32_THUNK(_JSPropertyNameAccumulatorAddName) {
    auto accumulator = ref<JSPropertyNameAccumulatorRef>(c.args.u32());
    JSPropertyNameAccumulatorAddName(accumulator, stringOf(c.args.u32()));
}
B32_THUNK(_JSObjectGetPrototype) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(guestValue(ctx, JSObjectGetPrototype(ctx, objectOf(c.args.u32()))));
}
B32_THUNK(_JSObjectSetPrototype) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSObjectRef o = objectOf(c.args.u32());
    JSObjectSetPrototype(ctx, o, valueOf(c.args.u32()));
}
// JSObjectRef JSObjectMakeFunctionWithCallback(ctx, JSStringRef name, JSObjectCallAsFunctionCallback)
B32_THUNK(_JSObjectMakeFunctionWithCallback) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSStringRef name = stringOf(c.args.u32());
    auto fn = (JSObjectCallAsFunctionCallback)hostCallback(c.args.ptr(), GuestCallback::Function);
    c.ret(guestValue(ctx, JSObjectMakeFunctionWithCallback(ctx, name, fn)));
}

// JSObjectRef JSObjectMakeFunction(ctx, JSStringRef name, unsigned count, const JSStringRef names[], JSStringRef body, JSStringRef url, int line,
// JSValueRef *exception)
B32_THUNK(_JSObjectMakeFunction) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSStringRef name = stringOf(c.args.u32());
    const uint32_t count = c.args.u32();
    const GuestAddr namesAt = c.args.ptr();
    JSStringRef body = stringOf(c.args.u32()), url = stringOf(c.args.u32());
    const int line = c.args.i32();
    ExceptionOut e(c, ctx, c.args.ptr());
    std::vector<JSStringRef> names(count);
    for (uint32_t i = 0; i < count; i++) names[i] = stringOf(c.mem.read<uint32_t>(namesAt + i * 4));
    c.ret(guestValue(ctx, JSObjectMakeFunction(ctx, name, count, names.data(), body, url, line, e.ptr())));
}
B32_THUNK(_JSClassRetain) {
    const uint32_t h = c.args.u32();
    JSClassRetain(ref<JSClassRef>(h));
    c.ret(h);
}
B32_THUNK(_JSValueIsInstanceOfConstructor) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSValueRef value = valueOf(c.args.u32());
    JSObjectRef constructor = objectOf(c.args.u32());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(JSValueIsInstanceOfConstructor(ctx, value, constructor, e.ptr()));
}

// const JSClassDefinition kJSClassDefinitionEmpty: a version and an attributes word, a name, a parent and 13 more pointers, all 0
B32_DATA(_kJSClassDefinitionEmpty, 68) {}

// --- strings -------------------------------------------------------------------------

B32_THUNK(_JSStringCreateWithUTF8CString) {
    GuestAddr s = c.args.ptr();
    c.ret(handle(JSStringCreateWithUTF8CString(s ? c.mem.cstr(s) : "")));
}
// JSStringRef JSStringCreateWithCharacters(const JSChar *chars, size_t numChars): UTF-16 in guest memory
B32_THUNK(_JSStringCreateWithCharacters) {
    GuestAddr chars = c.args.ptr();
    uint32_t count = c.args.u32();
    c.ret(handle(JSStringCreateWithCharacters(chars ? c.mem.ptr<JSChar>(chars) : nullptr, count)));
}
// JSStringRef JSStringCreateWithCFString(CFStringRef), and CFStringRef JSStringCopyCFString(CFAllocatorRef, JSStringRef)
B32_THUNK(_JSStringCreateWithCFString) {
    CFStringRef text = (CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    c.ret(handle(JSStringCreateWithCFString(text ?: CFSTR(""))));
}
B32_THUNK(_JSStringCopyCFString) {
    c.args.ptr();
    JSStringRef s = stringOf(c.args.u32());
    c.ret(s ? c.rt.bridge().toGuest((id)JSStringCopyCFString(nullptr, s)) : 0);
}
// const JSChar *JSStringGetCharactersPtr(JSStringRef): a copy in guest memory, kept with the string's handle.
B32_THUNK(_JSStringGetCharactersPtr) {
    static std::mutex lock;
    static std::unordered_map<uint32_t, std::pair<GuestAddr, std::u16string>> copies;
    const uint32_t h = c.args.u32();
    JSStringRef s = stringOf(h);
    if (!s) return c.ret(0);
    std::u16string text(reinterpret_cast<const char16_t *>(JSStringGetCharactersPtr(s)), JSStringGetLength(s));
    std::lock_guard guard(lock);
    auto &copy = copies[h];
    if (!copy.first || copy.second != text) {
        if (copy.first) c.heap.free(copy.first);
        copy.first = c.heap.calloc(1, uint32_t(text.size() * 2 + 2));
        for (size_t i = 0; i < text.size(); i++) c.mem.write<uint16_t>(copy.first + uint32_t(i) * 2, uint16_t(text[i]));
        copy.second = std::move(text);
    }
    c.ret(copy.first);
}
B32_THUNK(_JSStringRetain) {
    uint32_t h = c.args.u32();
    JSStringRetain(stringOf(h));
    c.ret(h);
}
B32_THUNK(_JSStringRelease) { JSStringRelease(stringOf(c.args.u32())); }
B32_THUNK(_JSStringGetLength) { c.ret(uint32_t(JSStringGetLength(stringOf(c.args.u32())))); }
B32_THUNK(_JSStringGetMaximumUTF8CStringSize) { c.ret(uint32_t(JSStringGetMaximumUTF8CStringSize(stringOf(c.args.u32())))); }
// size_t JSStringGetUTF8CString(JSStringRef, char *buffer, size_t bufferSize)
B32_THUNK(_JSStringGetUTF8CString) {
    JSStringRef s = stringOf(c.args.u32());
    GuestAddr buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    c.ret(buffer && size ? uint32_t(JSStringGetUTF8CString(s, c.mem.ptr<char>(buffer), size)) : 0);
}
B32_THUNK(_JSStringIsEqualToUTF8CString) {
    JSStringRef s = stringOf(c.args.u32());
    GuestAddr text = c.args.ptr();
    c.ret(JSStringIsEqualToUTF8CString(s, text ? c.mem.cstr(text) : ""));
}
B32_THUNK(_JSStringIsEqual) {
    JSStringRef a = stringOf(c.args.u32());
    c.ret(JSStringIsEqual(a, stringOf(c.args.u32())));
}

// --- values --------------------------------------------------------------------------

B32_THUNK(_JSValueGetType) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(uint32_t(JSValueGetType(ctx, valueOf(c.args.u32()))));
}
#define B32_JS_VALUE_TEST(name)                         \
    B32_THUNK(_##name) {                                \
        JSContextRef ctx = ctxOf(c.args.u32());         \
        c.ret(uint32_t(name(ctx, valueOf(c.args.u32())))); \
    }
B32_JS_VALUE_TEST(JSValueIsUndefined)
B32_JS_VALUE_TEST(JSValueIsNull)
B32_JS_VALUE_TEST(JSValueIsBoolean)
B32_JS_VALUE_TEST(JSValueIsNumber)
B32_JS_VALUE_TEST(JSValueIsString)
B32_JS_VALUE_TEST(JSValueIsObject)
B32_JS_VALUE_TEST(JSValueToBoolean)
B32_THUNK(_JSValueIsObjectOfClass) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSValueRef v = valueOf(c.args.u32());
    c.ret(JSValueIsObjectOfClass(ctx, v, ref<JSClassRef>(c.args.u32())));
}
B32_THUNK(_JSValueIsEqual) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSValueRef a = valueOf(c.args.u32()), b = valueOf(c.args.u32());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(JSValueIsEqual(ctx, a, b, e.ptr()));
}
B32_THUNK(_JSValueIsStrictEqual) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSValueRef a = valueOf(c.args.u32()), b = valueOf(c.args.u32());
    c.ret(JSValueIsStrictEqual(ctx, a, b));
}
B32_THUNK(_JSValueMakeUndefined) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(guestValue(ctx, JSValueMakeUndefined(ctx)));
}
B32_THUNK(_JSValueMakeNull) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(guestValue(ctx, JSValueMakeNull(ctx)));
}
B32_THUNK(_JSValueMakeBoolean) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(guestValue(ctx, JSValueMakeBoolean(ctx, (c.args.u32() & 0xff) != 0)));
}
B32_THUNK(_JSValueMakeNumber) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(guestValue(ctx, JSValueMakeNumber(ctx, c.args.f64())));
}
B32_THUNK(_JSValueMakeString) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(guestValue(ctx, JSValueMakeString(ctx, stringOf(c.args.u32()))));
}
B32_THUNK(_JSValueMakeFromJSONString) {
    JSContextRef ctx = ctxOf(c.args.u32());
    c.ret(guestValue(ctx, JSValueMakeFromJSONString(ctx, stringOf(c.args.u32()))));
}
// JSStringRef JSValueCreateJSONString(ctx, JSValueRef, unsigned indent, JSValueRef *exception)
B32_THUNK(_JSValueCreateJSONString) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSValueRef v = valueOf(c.args.u32());
    unsigned indent = c.args.u32();
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(handle(JSValueCreateJSONString(ctx, v, indent, e.ptr())));
}
// double JSValueToNumber(ctx, JSValueRef, JSValueRef *exception)
B32_THUNK(_JSValueToNumber) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSValueRef v = valueOf(c.args.u32());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.retF64(JSValueToNumber(ctx, v, e.ptr()));
}
B32_THUNK(_JSValueToStringCopy) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSValueRef v = valueOf(c.args.u32());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(handle(JSValueToStringCopy(ctx, v, e.ptr())));
}
B32_THUNK(_JSValueToObject) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSValueRef v = valueOf(c.args.u32());
    ExceptionOut e(c, ctx, c.args.ptr());
    c.ret(guestValue(ctx, JSValueToObject(ctx, v, e.ptr())));
}
B32_THUNK(_JSValueProtect) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSValueProtect(ctx, valueOf(c.args.u32()));
}
B32_THUNK(_JSValueUnprotect) {
    JSContextRef ctx = ctxOf(c.args.u32());
    JSValueUnprotect(ctx, valueOf(c.args.u32()));
}

// --- WebKit ------------------------------------------------------------------------

// WebKit's methods that hand out JavaScriptCore references give the guest handles from the table above, as the C
// calls do: -[WebFrame globalContext] (Titanium Desktop binds its objects into each page's context: Number Pyramid)
// and -[WebScriptObject JSObject].
namespace {
bool isWebFrame(id receiver) {
    static Class cls = NSClassFromString(@"WebFrame");
    return cls && [receiver isKindOfClass:cls];
}
bool isWebScriptObject(id receiver) {
    static Class cls = NSClassFromString(@"WebScriptObject");
    return cls && [receiver isKindOfClass:cls];
}
}  // namespace
B32_OVERRIDE_WHEN(isWebFrame, "globalContext") {
    auto ctx = reinterpret_cast<JSGlobalContextRef (*)(id, SEL)>(objc_msgSend)(o.receiver, o.sel);
    o.c.ret(handle(ctx));
}
B32_OVERRIDE_WHEN(isWebScriptObject, "JSObject") {
    auto object = reinterpret_cast<JSObjectRef (*)(id, SEL)>(objc_msgSend)(o.receiver, o.sel);
    o.c.ret(guestValue(nullptr, object));
}

