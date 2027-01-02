#include "CTable.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/objc/Dispatch.h"

#include <dlfcn.h>
#include <pthread.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <ffi/ffi.h>

#include <cstring>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace b32 {

namespace {

struct Description {
    const CFunction *function;
    LibraryLoader library;
};

std::unordered_map<std::string, Description> &descriptions() {
    static std::unordered_map<std::string, Description> table;
    return table;
}

BufferBoundQuery bufferBound = nullptr;

ffi_type *ffiFor(char code) {
    switch (code) {
    case 'v': return &ffi_type_void;
    case 'i': return &ffi_type_sint32;
    case 'u': return &ffi_type_uint32;
    case 'f': return &ffi_type_float;
    case 'd': return &ffi_type_double;
    case 'z': return &ffi_type_sint64;
    case 'B': return &ffi_type_uint8;
    case 'c': return &ffi_type_sint8;
    case 'C': return &ffi_type_uint8;
    case 'w': return &ffi_type_sint16;
    case 'W': return &ffi_type_uint16;
    case 'Z': return &ffi_type_uint64;
    case 'F': return &ffi_type_double;
    case 'q': return &ffi_type_sint64;
    case 'p': case 'a': case 'e': case 'h': case 's': case 'S': case 'o': case 'O': case 'H': return &ffi_type_pointer;
    default: fatal("bad C signature code '%c'", code);
    }
}

struct Prepared {
    void *fn;
    char ret;
    std::string args;
    ffi_cif cif;
    std::vector<ffi_type *> types;
    bool registers = false;  // called through callInRegisters
    bool coreFoundation = false;  // a CF function, which works on a collection of plain pointers as it is
};

#if defined(__arm64__)
// On arm64 a function's integer and pointer arguments go in x0 to x7 and its floats in s0 to s7, each counted by
// itself, and a function ignores the registers it has no argument for. So one call with six of each serves every
// signature that fits, without libffi building a frame from its description: most of GL's, many thousand times a frame.
constexpr size_t kInts = 6, kFloats = 6;
bool fitsRegisters(char ret, const std::string &args) {
    static const bool off = getenv("B32_NO_DIRECT_CALLS") != nullptr;
    if (off || !std::strchr("viuC", ret)) return false;
    size_t ints = 0, floats = 0;
    for (char a : args) {
        if (a == 'f') floats++;
        else if (std::strchr("iuCpae", a)) ints++;
        else return false;
    }
    return ints <= kInts && floats <= kFloats;
}
uint64_t callInRegisters(void *fn, const uint64_t *x, const float *s) {
    using Fn = uint64_t (*)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, float, float, float, float, float, float);
    return reinterpret_cast<Fn>(fn)(x[0], x[1], x[2], x[3], x[4], x[5], s[0], s[1], s[2], s[3], s[4], s[5]);
}
#endif

std::mutex lock;
std::unordered_map<const char *, Prepared *> preparedByName;  // keyed by the thunk entry's name pointer

Prepared &prepare(Call &c) {
    if (void *known = c.cache ? c.cache->load(std::memory_order_acquire) : nullptr) return *static_cast<Prepared *>(known);
    std::lock_guard guard(lock);
    if (auto it = preparedByName.find(c.name); it != preparedByName.end()) {
        if (c.cache) c.cache->store(it->second, std::memory_order_release);
        return *it->second;
    }
    const Description &d = descriptions().at(c.name);
    auto *p = new Prepared;
    p->ret = d.function->sig[0];
    p->args = d.function->sig + 2;
    p->coreFoundation = std::strncmp(d.function->name, "CF", 2) == 0;
    p->fn = dlsym(d.library(), d.function->name);
    if (!p->fn) fatal("the host library has no %s", d.function->name);
    for (char a : p->args) p->types.push_back(ffiFor(a));
    if (ffi_prep_cif(&p->cif, FFI_DEFAULT_ABI, unsigned(p->types.size()), ffiFor(p->ret), p->types.data()) != FFI_OK)
        fatal("libffi rejected %s", d.function->name);
#if defined(__arm64__)
    p->registers = fitsRegisters(p->ret, p->args);
#endif
    preparedByName[c.name] = p;
    if (c.cache) c.cache->store(p, std::memory_order_release);
    return *p;
}

std::mutex handlesLock;
std::vector<void *> handles = {nullptr};
std::unordered_map<void *, uint32_t> handleOf;

void *pointerOrOffset(Call &c, uint32_t word, char code) {
    if (!word) return nullptr;
    if (bufferBound && bufferBound(code)) return reinterpret_cast<void *>(uintptr_t(word));
    return c.mem.ptr<void>(word);
}

BeforeGLCall beforeGL = nullptr;
AroundGLDraw aroundDraw = nullptr;

thread_local uint32_t glCalls = 0;
void cThunk(Call &c) {
    if (c.name[0] == '_' && c.name[1] == 'g' && c.name[2] == 'l') {
        glCalls++;
        if (beforeGL) beforeGL();
    }
    Prepared &p = prepare(c);
#if defined(__arm64__)
    static const bool debugging = getenv("B32_TRACE_ARGS") || getenv("B32_GL_ERRORS") || getenv("B32_TRACE_GL_DRAWS");
    if (p.registers && !debugging) {
        uint64_t x[kInts] = {};
        float s[kFloats] = {};
        size_t ints = 0, floats = 0;
        for (char a : p.args) {
            if (a == 'f') {
                s[floats++] = c.args.f32();
                continue;
            }
            uint32_t word = c.args.u32();
            switch (a) {
            case 'C': x[ints++] = uint8_t(word); break;
            case 'p': x[ints++] = word ? uint64_t(c.mem.ptr<void>(word)) : 0; break;
            case 'a': case 'e': x[ints++] = uint64_t(pointerOrOffset(c, word, a)); break;
            default: x[ints++] = word; break;
            }
        }
        uint64_t result = callInRegisters(p.fn, x, s);
        if (p.ret == 'C') c.ret(uint8_t(result));
        else if (p.ret != 'v') c.ret(uint32_t(result));
        return;
    }
#endif
    union Value {
        int32_t i;
        uint32_t u;
        float f;
        int64_t z;
        uint64_t uz;
        int8_t c8;
        uint8_t u8;
        int16_t s16;
        uint16_t u16;
        double d;
        void *ptr;
    };
    Value values[16];
    void *slots[16];
    std::vector<const char *> strings;  // for 'S'
    void *outs[16] = {};                 // for 'O' and 'H': the host's slot
    GuestAddr outSlots[16] = {};
    for (size_t k = 0; k < p.args.size(); k++) {
        Value &v = values[k];
        // Floating-point arguments go through Args, which knows where the
        // guest's ABI puts them (PowerPC's are in registers of their own).
        if (p.args[k] == 'f') {
            v.f = c.args.f32();
            slots[k] = &v;
            continue;
        }
        if (p.args[k] == 'd') {
            v.d = c.args.f64();
            slots[k] = &v;
            continue;
        }
        if (p.args[k] == 'F') {
            v.d = double(c.args.f32());
            slots[k] = &v;
            continue;
        }
        if (p.args[k] == 'q') {
            v.z = int64_t(c.args.u64());
            slots[k] = &v;
            continue;
        }
        uint32_t word = c.args.u32();
        // B32_TRACE_ARGS=name logs the integer arguments of the table's functions whose name contains it.
        static const char *traceArgs = getenv("B32_TRACE_ARGS");
        if (traceArgs && std::strstr(c.name, traceArgs)) log("%s arg %zu = 0x%08x (%d)", c.name, k + 1, word, int32_t(word));
        switch (p.args[k]) {
        case 'i': v.i = int32_t(word); break;
        case 'u': v.u = word; break;
        case 'z': v.z = int32_t(word); break;
        case 'Z': v.uz = word; break;
        case 'c': v.c8 = int8_t(word); break;
        case 'C': v.u8 = uint8_t(word); break;
        case 'w': v.s16 = int16_t(word); break;
        case 'W': v.u16 = uint16_t(word); break;
        case 'p': v.ptr = word ? c.mem.ptr<void>(word) : nullptr; break;
        case 'a': case 'e': v.ptr = pointerOrOffset(c, word, p.args[k]); break;
        case 'h':
            // A value the library never handed out (games pass -1 as "none"
            // to alcDestroyContext): the libraries behind these thunks
            // validate their handles and report an error, as they would on
            // the device, so it passes through as is.
            if (isHostHandle(word)) {
                v.ptr = hostPointer(word);
            } else {
                static std::once_flag warned;
                std::call_once(warned, [&] { log("%s: argument %zu is %u, not a handle it handed out", c.name, k + 1, word); });
                v.ptr = reinterpret_cast<void *>(uintptr_t(word));
            }
            break;
        case 'o': {
            id object = c.rt.bridge().toHost(word);
            v.ptr = (void *)(p.coreFoundation ? object : b32::objc::asObjects(c.rt.bridge(), object));
            break;
        }
        case 'O': case 'H': {
            outSlots[k] = word;
            if (word) {
                uint32_t current = c.mem.read<uint32_t>(word);
                // Most such slots are out-only and hold whatever the stack had (wxWidgets' HIThemeBrushCreateCGColor
                // in MooPuu): only an object the bridge handed out is passed in.
                outs[k] = !current ? nullptr
                          : p.args[k] == 'O' ? (c.rt.bridge().knowsObject(current) ? (void *)c.rt.bridge().toHost(current) : nullptr)
                          : isHostHandle(current) ? hostPointer(current) : nullptr;
            }
            v.ptr = word ? &outs[k] : nullptr;
            break;
        }
        case 'S': {
            uint32_t count = k ? values[k - 1].u : 0;
            strings.resize(count);
            for (uint32_t i = 0; i < count; i++) {
                GuestAddr s = c.mem.read<uint32_t>(word + i * 4);
                strings[i] = s ? c.mem.cstr(s) : nullptr;
            }
            v.ptr = word ? strings.data() : nullptr;
            break;
        }
        }
        slots[k] = &v;
    }

    // B32_GL_ERRORS=1 names the GL call that raises each error, or the guest
    // call it was pending at when something else raised it (which hides it
    // from the guest's own glGetError).
    static const bool checkGL = getenv("B32_GL_ERRORS") != nullptr;
    bool isGL = checkGL && std::strncmp(c.name, "_gl", 3) == 0 && std::strcmp(c.name, "_glGetError") != 0;
    static auto getError = [] {
#if defined(B32_GUEST_MAC)
        // A Mac guest's GL is the desktop's.
        void *gl = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_NOW);
#else
        // OpenGL ES's, not macOS's own libGL (which RTLD_DEFAULT would find).
        void *gl = dlopen("/System/iOSSupport/System/Library/Frameworks/OpenGLES.framework/OpenGLES", RTLD_NOW);
#endif
        auto fn = reinterpret_cast<uint32_t (*)()>(dlsym(gl, "glGetError"));
        if (checkGL) log("checking GL errors (%s)", fn ? "on" : "glGetError not found");
        return fn;
    }();
    if (isGL && getError) {
        if (uint32_t error = getError()) log("GL error 0x%04x pending before %s", error, c.name + 1);
#if !defined(B32_GUEST_MAC)
        static Class contextClass = objc_getClass("EAGLContext");
        if (!((id (*)(id, SEL))objc_msgSend)(contextClass, sel_registerName("currentContext")))
            log("%s called with no current GL context (thread %x)", c.name + 1, pthread_mach_thread_np(pthread_self()));
#endif
    }

    alignas(16) uint8_t result[16] = {};
    if (aroundDraw && !std::strncmp(c.name, "_glDraw", 7)) {
        const size_t at = std::strstr(c.name, "Range") ? 3 : std::strstr(c.name, "Arrays") ? 2 : 1;
        aroundDraw(c.name, at < p.args.size() ? values[at].i : 0, [&] { ffi_call(&p.cif, FFI_FN(p.fn), result, slots); });
    } else {
        ffi_call(&p.cif, FFI_FN(p.fn), result, slots);
    }

    if (isGL && getError)
        if (uint32_t error = getError()) log("GL error 0x%04x from %s", error, c.name + 1);

    for (size_t k = 0; k < p.args.size(); k++)
        if ((p.args[k] == 'O' || p.args[k] == 'H') && outSlots[k])
            c.mem.write<uint32_t>(outSlots[k], !outs[k]               ? 0
                                               : p.args[k] == 'O' ? c.rt.bridge().toGuest((__bridge id)outs[k])
                                                                  : hostHandle(outs[k]));


    switch (p.ret) {
    case 'v': break;
    case 'i': case 'u': c.ret(*reinterpret_cast<uint32_t *>(result)); break;
    case 'f': c.retF32(*reinterpret_cast<float *>(result)); break;
    case 'B': c.ret(result[0]); break;
    case 'h': c.ret(hostHandle(*reinterpret_cast<void **>(result))); break;
    case 'o': c.ret(c.rt.bridge().toGuest(*reinterpret_cast<id *>(result))); break;
    case 'z': c.ret(uint32_t(*reinterpret_cast<int64_t *>(result))); break;
    case 'd': c.retF64(*reinterpret_cast<double *>(result)); break;
    case 'F': c.retF32(float(*reinterpret_cast<double *>(result))); break;
    case 'q': c.ret64(*reinterpret_cast<uint64_t *>(result)); break;
    // libffi widens results narrower than a register to a whole ffi_arg.
    case 'c': c.ret(uint32_t(int32_t(int8_t(*reinterpret_cast<ffi_arg *>(result))))); break;
    case 'C': c.ret(uint32_t(uint8_t(*reinterpret_cast<ffi_arg *>(result)))); break;
    case 'w': c.ret(uint32_t(int32_t(int16_t(*reinterpret_cast<ffi_arg *>(result))))); break;
    case 'W': c.ret(uint32_t(uint16_t(*reinterpret_cast<ffi_arg *>(result)))); break;
    case 's': {
        // Guest threads call this at once.
        static std::mutex stringsLock;
        static std::unordered_map<std::string, GuestAddr> strings;
        const char *s = *reinterpret_cast<const char **>(result);
        if (!s) {
            c.ret(0);
            break;
        }
        // By content: an object's address is reused once it is freed, and its string can differ.
        std::string key = std::string(c.name) + "#" + s;
        std::lock_guard<std::mutex> guard(stringsLock);
        auto it = strings.find(key);
        if (it == strings.end()) it = strings.emplace(key, c.rt.bridge().guestCString(s, nil)).first;
        c.ret(it->second);
        break;
    }
    default: fatal("bad return code '%c' for %s", p.ret, c.name);
    }
}

}  // namespace

void registerCFunctions(const CFunction *functions, size_t count, LibraryLoader library, bool fallback) {
    for (size_t i = 0; i < count; i++) {
        std::string symbol = std::string("_") + functions[i].name;
        descriptions().emplace(symbol, Description{&functions[i], library});
        (fallback ? ThunkRegistry::fallback() : ThunkRegistry::all()).emplace(symbol, cThunk);
    }
}

ThunkFn cTableThunk() { return cThunk; }
uint32_t glCallsHere() { return glCalls; }
void setAroundGLDraw(AroundGLDraw hook) { aroundDraw = hook; }
void setBufferBoundQuery(BufferBoundQuery query) { bufferBound = query; }
void setBeforeGLCall(BeforeGLCall hook) { beforeGL = hook; }

uint32_t hostHandle(void *p) {
    if (!p) return 0;
    std::lock_guard guard(handlesLock);
    auto [it, inserted] = handleOf.emplace(p, uint32_t(handles.size()));
    if (inserted) handles.push_back(p);
    return it->second;
}

bool isHostHandle(uint32_t h) {
    std::lock_guard guard(handlesLock);
    return h < handles.size();
}

void *hostPointer(uint32_t h) {
    std::lock_guard guard(handlesLock);
    if (h >= handles.size()) fatal("bad host handle %u", h);
    return handles[h];
}

void forgetHostHandle(void *p) {
    std::lock_guard guard(handlesLock);
    if (auto it = handleOf.find(p); it != handleOf.end()) {
        handles[it->second] = nullptr;
        handleOf.erase(it);
    }
}

void objcConstant(Runtime &rt, GuestAddr addr, const char *name) {
    auto *value = static_cast<id *>(dlsym(RTLD_DEFAULT, name));
    if (!value) log("host has no constant %s", name);
    rt.mem().write<uint32_t>(addr, value ? rt.bridge().toGuest(*value) : 0);
}

}  // namespace b32
