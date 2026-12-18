// Steamworks for i386 Mac guests, through the host's own Steam client.
//
// A 32-bit game's libsteam_api.dylib is guest code. It asks Steam's ipcserver for Steam's folder (a Mach
// service a guest may reach: see _bootstrap_look_up in macos.cpp), then dlopens steamclient.dylib from
// there and takes CreateInterface, Steam_BGetCallback, Steam_FreeLastCallback and Steam_GetAPICallResult
// from it. Steam ships that library for x86_64 and arm64 only, so here it is loaded into the host process
// as it is, and the guest's dlsym on it gets the functions below, which call it. It still serves the old
// interface versions a game asks for ("SteamUser017"), so the running Steam client answers the game as
// it would answer the game run natively: ownership and everything else is Steam's own answer.
//
// The interfaces are C++ objects. A guest gets a stand-in for each host interface: a guest object whose
// vtable holds a stub per method ("__b32steam$<version>$<index>"), and each stub converts the call through
// the table of that version's methods generated from the Steamworks SDK's headers (steam_vtables_*.inc,
// by umo-workbench's tools/steam/gen_steam_vtables.py), and makes it on the host object with libffi.
// Both sides use the Itanium C++ ABI, so a method's vtable index is the same, and Steamworks' callback
// structs are packed to 4 on Mac i386 and arm64 alike, so their bytes copy across unchanged.
#include "Thunks.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/mem/GuestHeap.h"
#include "core/mem/GuestMemory.h"

#include <dlfcn.h>
#include <ffi/ffi.h>

#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace {

struct SteamMethod {
    const char *name;
    const char *sig;  // "<ret>:<args>", one letter a value, `this` left out
};
struct SteamInterface {
    const char *version;
    const char *className;
    const SteamMethod *methods;
    size_t count;
};

// One table per SDK; an interface version reads the same in every SDK that has it, so the first found is used.
namespace sdk130x {
#include "steam_vtables_130x.inc"
}
namespace sdk131 {
#include "steam_vtables_131.inc"
}
namespace sdk125 {
#include "steam_vtables_125.inc"
}
namespace sdk116 {
#include "steam_vtables_116.inc"
}
namespace sdk121 {
#include "steam_vtables_121.inc"
}
namespace sdk135 {
#include "steam_vtables_135.inc"
}
namespace sdk112 {
#include "steam_vtables_112.inc"
}
namespace sdk111 {
#include "steam_vtables_111.inc"
}
namespace sdk109 {
#include "steam_vtables_109.inc"
}

const SteamInterface *findInterface(const std::string &version) {
    // SDK 1.35 (2015) first: where an interface version is in an older SDK too, its table there is the same or a
    // shorter start of it (SteamUtils007, STEAMHTTP_INTERFACE_VERSION002 had methods added at the end). SteamClient017
    // and its fellows, which Super Time Force Ultra's libsteam_api asks for.
    for (const auto &i : sdk135::k_steamInterfaces_135)
        if (version == i.version) return &i;
    for (const auto &i : sdk131::k_steamInterfaces_131)
        if (version == i.version) return &i;
    for (const auto &i : sdk130x::k_steamInterfaces_130x)
        if (version == i.version) return &i;
    // SDK 1.25 (2012): SteamClient012, SteamUser017 and their fellows, which Superfrog HD's libsteam_api asks for.
    for (const auto &i : sdk125::k_steamInterfaces_125)
        if (version == i.version) return &i;
    // SDK 1.21 (2012): remote storage 008, which Mark of the Ninja's libsteam_api asks for with SteamUser016.
    for (const auto &i : sdk121::k_steamInterfaces_121)
        if (version == i.version) return &i;
    // SDK 1.16 (2011): SteamClient011 and its fellows, which The Walking Dead's libsteam_api asks for.
    for (const auto &i : sdk116::k_steamInterfaces_116)
        if (version == i.version) return &i;
    // SDK 1.12 (2010): SteamClient010, which the later CEG bundle asks for (Poker Night, Back to the Future).
    for (const auto &i : sdk112::k_steamInterfaces_112)
        if (version == i.version) return &i;
    // SDK 1.11 (2010) last: its interfaces in later SDKs are the same or longer there. SteamClient009 and
    // SteamUser014, which the DRM bundle of Steam's CEG asks for (Telltale's Steam episodes).
    for (const auto &i : sdk111::k_steamInterfaces_111)
        if (version == i.version) return &i;
    // SDK 1.09 (2010): SteamUser013, SteamFriends005, SteamNetworking003 and SteamContentServer002, which World of
    // Goo's 2019 Steam build asks for.
    for (const auto &i : sdk109::k_steamInterfaces_109)
        if (version == i.version) return &i;
    return nullptr;
}

std::mutex steamLock;
void *steamclient = nullptr;
struct Proxy {
    void *host;
    const SteamInterface *iface;
};
std::unordered_map<GuestAddr, Proxy> proxies;                  // guest stand-in -> host interface
std::map<std::pair<void *, std::string>, GuestAddr> standIns;  // (host interface, version) -> guest stand-in

// The guest stand-in for a host interface of a version, made once.
GuestAddr wrap(Call &c, void *host, const std::string &version) {
    if (!host) return 0;
    std::lock_guard guard(steamLock);
    if (auto it = standIns.find({host, version}); it != standIns.end()) return it->second;
    const SteamInterface *iface = findInterface(version);
    if (!iface) {
        log("steam: no table for interface %s; the game gets none", version.c_str());
        return 0;
    }
    GuestAddr vtable = c.heap.calloc(uint32_t(iface->count), 4);
    for (size_t i = 0; i < iface->count; i++)
        c.mem.write<uint32_t>(vtable + uint32_t(i) * 4,
                              c.rt.thunks().stubFor("__b32steam$" + version + "$" + std::to_string(i)));
    GuestAddr object = c.heap.calloc(2, 4);
    c.mem.write<uint32_t>(object, vtable);
    proxies[object] = {host, iface};
    standIns[{host, version}] = object;
    log("steam: %s -> stand-in 0x%08x", version.c_str(), object);
    return object;
}

void *hostPtr(Call &c, GuestAddr addr) { return addr ? c.mem.ptr<void>(addr) : nullptr; }

ffi_type *ffiFor(char code) {
    switch (code) {
    case 'v': return &ffi_type_void;
    case 'b': case 'c': return &ffi_type_uint8;
    case 'h': return &ffi_type_uint16;
    case 'i': return &ffi_type_uint32;
    case 'q': return &ffi_type_uint64;
    case 'f': return &ffi_type_float;
    case 'd': return &ffi_type_double;
    default: return &ffi_type_pointer;  // p P s I F X
    }
}

// The host functions steamclient is given for the guest's function pointers. Calling guest code from
// Steam's threads isn't done: every callback is said to be registered (Steam then posts them all, and
// the guest's RunCallbacks passes on only those it has), and results posted in process are dropped.
uint32_t allCallbacksRegistered(int) { return 1; }
void postAPIResultDropped(uint64_t call, void *, uint32_t size, int callback) {
    log("steam: in-process API result %llu (callback %d, %u bytes) not passed to the guest", call, callback, size);
}

// One method of one interface version, called on its stand-in.
void callMethod(Call &c) {
    // "__b32steam$<version>$<index>"
    std::string name = c.name;
    size_t last = name.rfind('$');
    std::string version = name.substr(11, last - 11);
    size_t index = std::stoul(name.substr(last + 1));
    GuestAddr self = c.args.ptr();
    Proxy proxy;
    {
        std::lock_guard guard(steamLock);
        auto it = proxies.find(self);
        if (it == proxies.end()) fatal("steam: %s called on 0x%08x, not a stand-in", c.name, self);
        proxy = it->second;
    }
    const SteamMethod &m = proxy.iface->methods[index];
    const char *sig = m.sig;
    char ret = sig[0];
    const char *args = sig + 2;
    static const char *trace = getenv("B32_TRACE_STEAM");
    if (trace) log("steam: %s::%s %s", proxy.iface->version, m.name, sig);

    std::string methodName = m.name;
    if (strchr(sig, 'X') || (strchr(args, 'F') && methodName.find("SteamAPI_C") == std::string::npos)) {
        log("steam: %s::%s (%s) is not converted; it returns 0", proxy.iface->version, m.name, sig);
        if (ret == 'q') c.ret64(0); else c.ret(0);
        return;
    }

    size_t n = strlen(args);
    std::vector<ffi_type *> types{&ffi_type_pointer};
    std::vector<uint64_t> values(n + 1);
    std::vector<void *> slots{&values[0]};
    std::memcpy(&values[0], &proxy.host, sizeof(void *));
    GuestAddr lastString = 0;
    for (size_t i = 0; i < n; i++) {
        char a = args[i];
        types.push_back(ffiFor(a));
        uint64_t &v = values[i + 1];
        switch (a) {
        case 'b': case 'c': v = c.args.u32() & 0xff; break;
        case 'h': v = c.args.u32() & 0xffff; break;
        case 'i': v = c.args.u32(); break;
        case 'q': v = c.args.u64(); break;
        case 'f': { float f = c.args.f32(); std::memcpy(&v, &f, 4); break; }
        case 'd': { double d = c.args.f64(); std::memcpy(&v, &d, 8); break; }
        case 'F': {
            c.args.ptr();
            void *fn = methodName.find("CheckCallbackRegistered") != std::string::npos
                           ? reinterpret_cast<void *>(allCallbacksRegistered)
                           : reinterpret_cast<void *>(postAPIResultDropped);
            std::memcpy(&v, &fn, sizeof fn);
            break;
        }
        default: {  // p P s: a guest pointer, as the host pointer to the same bytes
            GuestAddr g = c.args.ptr();
            if (a == 'p') lastString = g;
            void *h = hostPtr(c, g);
            std::memcpy(&v, &h, sizeof h);
        }
        }
        slots.push_back(&values[i + 1]);
    }
    if (strchr(args, 'P')) log("steam: %s::%s passes a struct pointer as it is", proxy.iface->version, m.name);

    ffi_cif cif;
    char r = ret == 's' || ret == 'I' ? 'p' : ret;
    if (ffi_prep_cif(&cif, FFI_DEFAULT_ABI, unsigned(types.size()), ffiFor(r), types.data()) != FFI_OK)
        fatal("steam: libffi rejected %s::%s", proxy.iface->version, m.name);
    void **vtable = *static_cast<void ***>(proxy.host);
    uint64_t result = 0;
    ffi_call(&cif, FFI_FN(vtable[index]), &result, slots.data());
    if (trace) {
        if (lastString) log("steam:   \"%s\" -> 0x%llx", c.mem.cstr(lastString), (unsigned long long)result);
        else log("steam:   -> 0x%llx", (unsigned long long)result);
    }

    switch (ret) {
    case 'v': break;
    case 'b': case 'c': c.ret(uint32_t(result & 0xff)); break;
    case 'h': c.ret(uint32_t(result & 0xffff)); break;
    case 'i': c.ret(uint32_t(result)); break;
    case 'q': c.ret64(result); break;
    case 'f': { float f; std::memcpy(&f, &result, 4); c.retF32(f); break; }
    case 'd': { double d; std::memcpy(&d, &result, 8); c.retF64(d); break; }
    case 's': {
        const char *s = reinterpret_cast<const char *>(result);
        c.ret(s ? c.rt.internString(s) : 0);
        break;
    }
    case 'I': {
        // GetISteamX(..., const char *pchVersion): the version names the stand-in's table.
        std::string want = lastString ? c.mem.cstr(lastString) : "";
        c.ret(wrap(c, reinterpret_cast<void *>(result), want));
        break;
    }
    default: c.ret(0);
    }
}

}  // namespace

static ThunkPrefix steamMethods("__b32steam$", callMethod);

// The guest's dlopen of steamclient.dylib (libc.cpp): the host's, from the path Steam gave. Steam starts a
// game with its app ID in the environment (SteamAppId), where steamclient reads it; started any other way,
// libsteam_api reads steam_appid.txt from the current folder instead, which under Bridge32 isn't the
// game's. So the ID is taken from the steam_appid.txt beside the game's program, as Steam would have set it.
bool b32SteamOpen(const std::string &path, const std::string &programDir) {
    std::lock_guard guard(steamLock);
    if (!getenv("SteamAppId")) {
        if (FILE *f = fopen((programDir + "/steam_appid.txt").c_str(), "r")) {
            unsigned id = 0;
            if (fscanf(f, "%u", &id) == 1 && id) {
                setenv("SteamAppId", std::to_string(id).c_str(), 1);
                log("steam: SteamAppId=%u, from %s/steam_appid.txt", id, programDir.c_str());
            }
            fclose(f);
        }
    }
    if (!steamclient) steamclient = ::dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (!steamclient) log("steam: dlopen(%s): %s", path.c_str(), ::dlerror());
    else log("steam: loaded the host's %s", path.c_str());
    return steamclient != nullptr;
}

namespace {
template <typename F>
F steamFunction(const char *name) {
    void *f = steamclient ? ::dlsym(steamclient, name) : nullptr;
    if (!f) fatal("steam: steamclient.dylib has no %s", name);
    return reinterpret_cast<F>(f);
}

// CallbackMsg_t: { HSteamUser m_hSteamUser; int m_iCallback; uint8 *m_pubParam; int m_cubParam; }, packed
// to 4: 16 bytes in the guest, 20 on the host. The parameter is copied into a guest buffer kept per pipe.
struct HostCallbackMsg {
    int32_t user;
    int32_t callback;
    uint8_t *param;
    int32_t size;
} __attribute__((packed, aligned(4)));
std::unordered_map<int32_t, std::pair<GuestAddr, uint32_t>> callbackBuffers;
}  // namespace

// void *CreateInterface(const char *pName, int *pReturnCode)
B32_THUNK(_b32steam_CreateInterface) {
    std::string version = c.mem.cstr(c.args.ptr());
    GuestAddr code = c.args.ptr();
    auto create = steamFunction<void *(*)(const char *, int *)>("CreateInterface");
    void *host = create(version.c_str(), static_cast<int *>(hostPtr(c, code)));
    log("steam: CreateInterface(%s) -> %p", version.c_str(), host);
    c.ret(wrap(c, host, version));
}

// bool Steam_BGetCallback(HSteamPipe, CallbackMsg_t *)
B32_THUNK(_b32steam_Steam_BGetCallback) {
    int32_t pipe = c.args.i32();
    GuestAddr out = c.args.ptr();
    HostCallbackMsg msg{};
    auto get = steamFunction<bool (*)(int32_t, HostCallbackMsg *)>("Steam_BGetCallback");
    if (!get(pipe, &msg)) return c.ret(0);
    auto &[buffer, capacity] = callbackBuffers[pipe];
    if (uint32_t(msg.size) > capacity) {
        if (buffer) c.heap.free(buffer);
        capacity = std::max<uint32_t>(uint32_t(msg.size), 256);
        buffer = c.heap.calloc(1, capacity);
    }
    if (msg.size > 0) c.mem.copyIn(buffer, msg.param, uint32_t(msg.size));
    c.mem.write<int32_t>(out, msg.user);
    c.mem.write<int32_t>(out + 4, msg.callback);
    c.mem.write<uint32_t>(out + 8, buffer);
    c.mem.write<int32_t>(out + 12, msg.size);
    static const char *trace = getenv("B32_TRACE_STEAM");
    if (trace) log("steam: callback %d (%d bytes)", msg.callback, msg.size);
    c.ret(1);
}

// bool Steam_FreeLastCallback(HSteamPipe)
B32_THUNK(_b32steam_Steam_FreeLastCallback) {
    int32_t pipe = c.args.i32();
    c.ret(steamFunction<bool (*)(int32_t)>("Steam_FreeLastCallback")(pipe) ? 1 : 0);
}

// bool Steam_GetAPICallResult(HSteamPipe, SteamAPICall_t, void *pCallback, int cubCallback,
//                             int iCallbackExpected, bool *pbFailed)
B32_THUNK(_b32steam_Steam_GetAPICallResult) {
    int32_t pipe = c.args.i32();
    uint64_t call = c.args.u64();
    void *data = hostPtr(c, c.args.ptr());
    int32_t size = c.args.i32(), expected = c.args.i32();
    bool *failed = static_cast<bool *>(hostPtr(c, c.args.ptr()));
    auto get = steamFunction<bool (*)(int32_t, uint64_t, void *, int32_t, int32_t, bool *)>("Steam_GetAPICallResult");
    c.ret(get(pipe, call, data, size, expected, failed) ? 1 : 0);
}

// Steam's crash reporting is left out: a guest crash is Bridge32's to report.
B32_THUNK(_b32steam_Breakpad_SteamMiniDumpInit) { c.ret(0); }
B32_THUNK(_b32steam_Breakpad_SteamSetAppID) {}
B32_THUNK(_b32steam_Breakpad_SteamSetSteamID) {}
B32_THUNK(_b32steam_Breakpad_SteamWriteMiniDumpSetComment) {}
B32_THUNK(_b32steam_Breakpad_SteamWriteMiniDumpUsingExceptionInfoWithBuildId) {}
