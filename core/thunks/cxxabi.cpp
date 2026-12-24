// The C++ runtime old iOS apps import from libstdc++ and libgcc_s:
// operator new/delete, static-initialization guards, the SjLj exception
// registration chain and keymgr.
//
// Throwing is not supported yet: unwinding needs a personality routine that
// reads the guest's LSDA, and the plan is to run a real armv6 C++ runtime as
// guest code for that instead of reimplementing it here.

#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"

#include <cstdlib>
#include <cstring>
#include <cxxabi.h>
#include <mutex>
#include <unordered_map>

using namespace b32;

// --- operator new / delete (size_t is unsigned long on armv6/armv7) --------

B32_THUNK(__Znwm) { c.ret(c.heap.alloc(c.args.u32())); }
B32_THUNK(__Znam) { c.ret(c.heap.alloc(c.args.u32())); }
B32_THUNK(__ZnwmRKSt9nothrow_t) { c.ret(c.heap.alloc(c.args.u32())); }
B32_THUNK(__ZnamRKSt9nothrow_t) { c.ret(c.heap.alloc(c.args.u32())); }
B32_THUNK(__ZdlPvRKSt9nothrow_t) { c.heap.freeFromGuest(c.args.ptr()); }
B32_THUNK(__ZdaPvRKSt9nothrow_t) { c.heap.freeFromGuest(c.args.ptr()); }
B32_THUNK(__ZdlPv) { c.heap.freeFromGuest(c.args.ptr()); }
B32_THUNK(__ZdaPv) { c.heap.freeFromGuest(c.args.ptr()); }

// --- function-local statics ------------------------------------------------

namespace {
// Held from a successful acquire until release/abort. Recursive because an
// initializer may itself initialize another static.
std::recursive_mutex guardLock;
}  // namespace

// The guard's first byte is nonzero once the object is initialized.
B32_THUNK(___cxa_guard_acquire) {
    GuestAddr guard = c.args.ptr();
    if (c.mem.read<uint8_t>(guard)) {
        c.ret(0);
        return;
    }
    guardLock.lock();
    if (c.mem.read<uint8_t>(guard)) {
        guardLock.unlock();
        c.ret(0);
        return;
    }
    c.ret(1);
}

B32_THUNK(___cxa_guard_release) {
    c.mem.write<uint8_t>(c.args.ptr(), 1);
    guardLock.unlock();
}

B32_THUNK(___cxa_guard_abort) { guardLock.unlock(); }

B32_THUNK(___cxa_atexit) { c.ret(0); }  // the process never runs static destructors
// void __cxa_finalize(void *dso): runs nothing, as __cxa_atexit records nothing. libSystem has it, and GCC's
// darwin-crt3.c atexit (built into programs of GCC 4.0's time) finds both through dlsym; with __cxa_finalize missing,
// its atexit failed, and Cadog Adventures exited at "atexit(...)". With one that runs nothing, that code finds the
// pair unusable and keeps its own list.
B32_THUNK(___cxa_finalize) { c.args.ptr(); }
// bool __cxa_uncaught_exception(void): no exception is ever in flight (throwing isn't supported).
B32_THUNK(___cxa_uncaught_exception) { c.ret(0); }
// char *__cxa_demangle(const char *mangled, char *buf, size_t *length, int *status): the host's demangler (the
// Itanium names are the same), the result in the guest's buffer, grown with the guest heap, or a new block.
B32_THUNK(___cxa_demangle) {
    GuestAddr mangled = c.args.ptr(), buf = c.args.ptr(), lengthOut = c.args.ptr(), statusOut = c.args.ptr();
    int status = -3;
    // A name the guest's memory doesn't hold (a caller handing over garbage) is an invalid argument, -3.
    bool readable = mangled && c.mem.isMapped(mangled);
    char *text = readable ? abi::__cxa_demangle(c.mem.cstr(mangled), nullptr, nullptr, &status) : nullptr;
    if (statusOut) c.mem.write<int32_t>(statusOut, text ? 0 : status);
    if (!text) {
        c.ret(0);
        return;
    }
    uint32_t need = uint32_t(std::strlen(text)) + 1;
    uint32_t have = buf && lengthOut ? c.mem.read<uint32_t>(lengthOut) : 0;
    GuestAddr out = buf;
    if (!buf || have < need) {
        if (buf) c.heap.free(buf);
        out = c.heap.alloc(need);
        have = need;
    }
    c.mem.writeArray<char>(out, text, need);
    if (lengthOut) c.mem.write<uint32_t>(lengthOut, have);
    std::free(text);
    c.ret(out);
}
B32_THUNK(___cxa_pure_virtual) { fatal("guest called a pure virtual function (from 0x%08x)", c.cpu.returnAddress()); }

// --- SjLj exception registration -------------------------------------------

namespace {
// Head of each guest thread's SjLj_Function_Context chain. The context's
// first word is its `prev` link.
thread_local GuestAddr sjljHead = 0;
}  // namespace

B32_THUNK(__Unwind_SjLj_Register) {
    GuestAddr context = c.args.ptr();
    c.mem.write<uint32_t>(context, sjljHead);
    sjljHead = context;
}

B32_THUNK(__Unwind_SjLj_Unregister) {
    GuestAddr context = c.args.ptr();
    sjljHead = c.mem.read<uint32_t>(context);
}

B32_THUNK(__Unwind_SjLj_Resume) { fatal("C++ exception unwinding is not supported yet (_Unwind_SjLj_Resume)"); }
B32_THUNK(__Unwind_SjLj_RaiseException) { fatal("C++ exception unwinding is not supported yet (_Unwind_SjLj_RaiseException)"); }
B32_THUNK(___gxx_personality_sj0) { fatal("C++ exception unwinding is not supported yet (__gxx_personality_sj0)"); }
B32_THUNK(___cxa_throw) {
    GuestAddr exception = c.args.ptr();
    GuestAddr typeInfo = c.args.ptr();
    // std::type_info is {vtable, const char *name}.
    GuestAddr name = typeInfo && c.mem.isMapped(typeInfo + 4) ? c.mem.read<uint32_t>(typeInfo + 4) : 0;
    // A std::exception from GCC's libstdc++ (logic_error, runtime_error) keeps its message as a reference-counted
    // string's characters at object + 4: printed when it reads as one.
    std::string message;
    GuestAddr chars = exception && c.mem.isMapped(exception + 4) ? c.mem.read<uint32_t>(exception + 4) : 0;
    if (chars && c.mem.isMapped(chars)) {
        const char *text = c.mem.cstr(chars);
        message = std::string(text, strnlen(text, 200));
    }
    std::string frames;
    for (uint32_t ret : c.cpu.frameChain(8)) {
        char text[16];
        std::snprintf(text, sizeof text, " %08x", ret);
        frames += text;
    }
    fatal("guest threw a C++ exception of type %s (type_info 0x%08x, object 0x%08x, \"%s\", from 0x%08x; frames%s); "
          "throwing is not supported yet",
          name && c.mem.isMapped(name) ? c.mem.cstr(name) : "?", typeInfo, exception, message.c_str(),
          c.cpu.returnAddress(), frames.c_str());
}

// --- keymgr (libgcc keeps its EH and atexit globals here) -------------------

namespace {
std::recursive_mutex keymgrLock;
std::unordered_map<uint32_t, GuestAddr> keymgrValues;
}  // namespace

B32_THUNK(__keymgr_get_and_lock_processwide_ptr) {
    uint32_t key = c.args.u32();
    keymgrLock.lock();
    c.ret(keymgrValues[key]);
}

B32_THUNK(__keymgr_get_and_lock_processwide_ptr_2) {
    uint32_t key = c.args.u32();
    GuestAddr out = c.args.ptr();
    keymgrLock.lock();
    c.mem.write<uint32_t>(out, keymgrValues[key]);
    c.ret(0);
}

B32_THUNK(__keymgr_set_and_unlock_processwide_ptr) {
    uint32_t key = c.args.u32();
    keymgrValues[key] = c.args.ptr();
    keymgrLock.unlock();
    c.ret(0);
}

B32_THUNK(__keymgr_unlock_processwide_ptr) {
    keymgrLock.unlock();
    c.ret(0);
}

// --- RTTI vtables -----------------------------------------------------------
// The guest's type_info objects point 8 bytes into these. Their virtual
// functions only run for exception matching and dynamic_cast across
// hierarchies, neither of which works yet, so the slots stay zero.

B32_DATA(__ZTVN10__cxxabiv117__class_type_infoE, 64) {}
B32_DATA(__ZTVN10__cxxabiv120__si_class_type_infoE, 64) {}
B32_DATA(__ZTVN10__cxxabiv121__vmi_class_type_infoE, 64) {}
B32_DATA(__ZTVN10__cxxabiv123__fundamental_type_infoE, 64) {}

// Typeinfo for fundamental types lives in the runtime: {vtable + 8, name}.
namespace {
void fundamentalTypeInfo(Runtime &rt, GuestAddr addr, const char *mangled) {
    rt.mem().write<uint32_t>(addr, rt.dataSymbol("__ZTVN10__cxxabiv123__fundamental_type_infoE") + 8);
    rt.mem().write<uint32_t>(addr + 4, rt.internString(mangled));
}
}  // namespace

B32_DATA(__ZTIi, 8) { fundamentalTypeInfo(rt, addr, "i"); }
B32_DATA(__ZTIj, 8) { fundamentalTypeInfo(rt, addr, "j"); }
B32_DATA(__ZTIf, 8) { fundamentalTypeInfo(rt, addr, "f"); }
B32_DATA(__ZTIPKc, 8) { fundamentalTypeInfo(rt, addr, "PKc"); }
B32_DATA(__ZTIPc, 8) { fundamentalTypeInfo(rt, addr, "Pc"); }
// The rest of the fundamental types and pointers to them (Telltale's reflection names its types through these).
B32_DATA(__ZTIv, 8) { fundamentalTypeInfo(rt, addr, "v"); }
B32_DATA(__ZTIb, 8) { fundamentalTypeInfo(rt, addr, "b"); }
B32_DATA(__ZTIc, 8) { fundamentalTypeInfo(rt, addr, "c"); }
B32_DATA(__ZTIa, 8) { fundamentalTypeInfo(rt, addr, "a"); }
B32_DATA(__ZTIh, 8) { fundamentalTypeInfo(rt, addr, "h"); }
B32_DATA(__ZTIs, 8) { fundamentalTypeInfo(rt, addr, "s"); }
B32_DATA(__ZTIt, 8) { fundamentalTypeInfo(rt, addr, "t"); }
B32_DATA(__ZTIl, 8) { fundamentalTypeInfo(rt, addr, "l"); }
B32_DATA(__ZTIm, 8) { fundamentalTypeInfo(rt, addr, "m"); }
B32_DATA(__ZTIx, 8) { fundamentalTypeInfo(rt, addr, "x"); }
B32_DATA(__ZTIy, 8) { fundamentalTypeInfo(rt, addr, "y"); }
B32_DATA(__ZTId, 8) { fundamentalTypeInfo(rt, addr, "d"); }
B32_DATA(__ZTIe, 8) { fundamentalTypeInfo(rt, addr, "e"); }
B32_DATA(__ZTIw, 8) { fundamentalTypeInfo(rt, addr, "w"); }
B32_DATA(__ZTIPv, 8) { fundamentalTypeInfo(rt, addr, "Pv"); }
B32_DATA(__ZTIPKv, 8) { fundamentalTypeInfo(rt, addr, "PKv"); }
B32_DATA(__ZTIPi, 8) { fundamentalTypeInfo(rt, addr, "Pi"); }
B32_DATA(__ZTIPKi, 8) { fundamentalTypeInfo(rt, addr, "PKi"); }
B32_DATA(__ZTIPj, 8) { fundamentalTypeInfo(rt, addr, "Pj"); }
B32_DATA(__ZTIPs, 8) { fundamentalTypeInfo(rt, addr, "Ps"); }
B32_DATA(__ZTIPt, 8) { fundamentalTypeInfo(rt, addr, "Pt"); }
B32_DATA(__ZTIPl, 8) { fundamentalTypeInfo(rt, addr, "Pl"); }
B32_DATA(__ZTIPm, 8) { fundamentalTypeInfo(rt, addr, "Pm"); }
B32_DATA(__ZTIPf, 8) { fundamentalTypeInfo(rt, addr, "Pf"); }
B32_DATA(__ZTIPd, 8) { fundamentalTypeInfo(rt, addr, "Pd"); }
B32_DATA(__ZTIPb, 8) { fundamentalTypeInfo(rt, addr, "Pb"); }
B32_DATA(__ZTIPh, 8) { fundamentalTypeInfo(rt, addr, "Ph"); }
B32_DATA(__ZTIPKh, 8) { fundamentalTypeInfo(rt, addr, "PKh"); }
B32_DATA(__ZTIPKw, 8) { fundamentalTypeInfo(rt, addr, "PKw"); }
B32_DATA(__ZTIPw, 8) { fundamentalTypeInfo(rt, addr, "Pw"); }

// The exception object, with room for the runtime's header in front (as libc++abi's, 0x80 bytes on i386), so that
// ___cxa_throw is reached and names the type and where it was thrown from.
B32_THUNK(___cxa_allocate_exception) {
    uint32_t size = c.args.u32();
    GuestAddr block = c.heap.calloc(1, size + 0x80);
    c.ret(block + 0x80);
}
B32_THUNK(___cxa_begin_catch) { fatal("___cxa_begin_catch without a supported throw"); }
B32_THUNK(___cxa_end_catch) { fatal("___cxa_end_catch without a supported throw"); }

// --- thread-local variables (C++11 thread_local; StarCraft 1.18's libClientSdk) -------------------
// An image's thread-local variables are descriptors { thunk, key, offset } in __thread_vars, their thunk
// bound to __tlv_bootstrap; on i386 the code calls the thunk with the descriptor in eax and gets the variable's
// address back in eax, every other register kept. Each host thread (a guest thread runs on one) has, per image,
// a block copied from the image's template: its S_THREAD_LOCAL_REGULAR sections, then the zero-filled ones.
#if defined(B32_GUEST_I386)
#include "core/arch/i386/X86Cpu.h"
#include <mach-o/loader.h>
namespace {
struct TlvTemplate {
    GuestAddr start = 0;
    uint32_t size = 0;
    std::vector<uint8_t> data;  // the initialized part, from start
};
// The template of the image holding `addr`, found from its Mach-O header in guest memory.
const TlvTemplate &tlvTemplateFor(Runtime &rt, GuestAddr addr) {
    static std::mutex lock;
    static std::unordered_map<GuestAddr, TlvTemplate> byHeader;
    GuestMemory &mem = rt.mem();
    GuestAddr header = addr & ~0xfffu;
    while (header && !(mem.isMapped(header) && mem.read<uint32_t>(header) == MH_MAGIC)) header -= 0x1000;
    std::lock_guard guard(lock);
    auto found = byHeader.find(header);
    if (found != byHeader.end()) return found->second;
    TlvTemplate t;
    uint32_t ncmds = mem.read<uint32_t>(header + 16);
    GuestAddr cmd = header + sizeof(mach_header);
    uint32_t textVm = 0;
    GuestAddr lo = 0xffffffff, hi = 0;
    std::vector<std::pair<GuestAddr, uint32_t>> regular;
    for (uint32_t i = 0; i < ncmds; i++) {
        uint32_t type = mem.read<uint32_t>(cmd), size = mem.read<uint32_t>(cmd + 4);
        if (type == LC_SEGMENT) {
            char segname[17] = {};
            for (int k = 0; k < 16; k++) segname[k] = char(mem.read<uint8_t>(cmd + 8 + k));
            if (!std::strcmp(segname, "__TEXT")) textVm = mem.read<uint32_t>(cmd + 24);
            uint32_t nsects = mem.read<uint32_t>(cmd + 48);
            for (uint32_t s = 0; s < nsects; s++) {
                GuestAddr sect = cmd + sizeof(segment_command) + s * sizeof(section);
                uint32_t saddr = mem.read<uint32_t>(sect + 32), ssize = mem.read<uint32_t>(sect + 36);
                uint32_t flags = mem.read<uint32_t>(sect + 56) & SECTION_TYPE;
                if (flags == S_THREAD_LOCAL_REGULAR || flags == S_THREAD_LOCAL_ZEROFILL) {
                    lo = std::min(lo, saddr);
                    hi = std::max(hi, saddr + ssize);
                    if (flags == S_THREAD_LOCAL_REGULAR) regular.push_back({saddr, ssize});
                }
            }
        }
        cmd += size;
    }
    uint32_t slide = header - textVm;
    if (hi > lo) {
        t.start = lo + slide;
        t.size = hi - lo;
        t.data.assign(t.size, 0);
        for (auto [a, n] : regular)
            for (uint32_t k = 0; k < n; k++) t.data[a - lo + k] = mem.read<uint8_t>(a + slide + k);
    }
    return byHeader.emplace(header, std::move(t)).first->second;
}
}  // namespace
B32_THUNK(__tlv_bootstrap) {
    GuestAddr descriptor = c.cpu.reg(X86Cpu::EAX);
    const TlvTemplate &t = tlvTemplateFor(c.rt, descriptor);
    thread_local std::unordered_map<GuestAddr, GuestAddr> blocks;  // template start -> this thread's block
    GuestAddr &block = blocks[t.start];
    if (!block) {
        block = c.heap.calloc(1, std::max(t.size, 16u));
        if (!t.data.empty()) c.mem.copyIn(block, t.data.data(), t.data.size());
    }
    c.ret(block + c.mem.read<uint32_t>(descriptor + 8));
}
#endif
