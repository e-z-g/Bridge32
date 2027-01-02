// i386 calling convention, stubs and shims (see X86Cpu.h and Arch.h).

#include "X86Cpu.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/arch/Arch.h"
#include "core/mem/GuestHeap.h"
#include "core/mem/Layout.h"
#include "core/thunks/Thunks.h"

#include <signal.h>
#include <unistd.h>

#include <atomic>
#include <unordered_map>
#include <mutex>
#include <mach/mach.h>
#include <cmath>
#include <cstring>
#include <string>

namespace b32 {

void X86Cpu::setResult64(uint64_t value) {
    setReg(EAX, uint32_t(value));
    setReg(EDX, uint32_t(value >> 32));
}

// Frames are { saved ebp, return address } at ebp.
std::vector<uint32_t> X86Cpu::frameChain(int max) const {
    std::vector<uint32_t> frames;
    uint32_t fp = reg(EBP);
    for (int i = 0; i < max && fp && (fp & 3) == 0 && mem().isMapped(fp) && mem().isMapped(fp + 7); i++) {
        frames.push_back(mem().read<uint32_t>(fp + 4));
        uint32_t next = mem().read<uint32_t>(fp);
        if (next <= fp) break;
        fp = next;
    }
    return frames;
}

// x86_THREAD_STATE32 (1): { eax, ebx, ecx, edx, edi, esi, ebp, esp, ss,
// eflags, eip, cs, ds, es, fs, gs }.
bool X86Cpu::threadState(int flavor, GuestAddr state, GuestAddr countOut) {
    constexpr int kX86ThreadState32 = 1;
    constexpr uint32_t kCount = 16;
    if (flavor != kX86ThreadState32 || mem().read<uint32_t>(countOut) < kCount) return false;
    const uint32_t words[kCount] = {reg(EAX), reg(EBX), reg(ECX), reg(EDX), reg(EDI), reg(ESI), reg(EBP), reg(ESP),
                                    0x10,     reg(EFLAGS), reg(EIP), 0x08, 0x10, 0x10, 0x10, 0x18};
    for (uint32_t i = 0; i < kCount; i++) mem().write<uint32_t>(state + i * 4, words[i]);
    mem().write<uint32_t>(countOut, kCount);
    return true;
}

// Arguments are pushed right to left; the stack is 16-byte aligned at the
// call, so the callee sees esp = 12 mod 16 after the return address.
uint64_t X86Cpu::call(GuestAddr fn, const std::vector<uint32_t> &args) {
    // From a library call (qsort's comparator, a Carbon event handler, a timer): the guest called a function, so
    // it expects only what a cdecl callee preserves, which the guest function called here preserves too. The
    // general registers and EIP are enough (the flags aren't kept across a call), where the whole engine state
    // took a copy of several kilobytes and two allocations each time (NERO's battle spent a fifth of its time so,
    // in 3,000 sorts of 37 a second).
    if (inLibraryCall_) {
        uint32_t regs[EIP + 1];
        for (int r = EAX; r <= EIP; r++) regs[r] = reg(r);
        auto restore = [&] {
            for (int r = EAX; r < EIP; r++) setReg(r, regs[r]);
            setStoppedEip(regs[EIP]);
        };
        uint32_t sp = (regs[ESP] - uint32_t(args.size()) * 4) & ~15u;
        for (size_t i = 0; i < args.size(); i++) mem().write<uint32_t>(sp + uint32_t(i) * 4, args[i]);
        sp -= 4;
        mem().write<uint32_t>(sp, layout::kSentinel);
        setReg(ESP, sp);
        setStoppedEip(fn);
        try {
            run();
        } catch (...) {
            restore();
            throw;
        }
        uint64_t result = this->result();
        lastX87Result_ = x87HasResult() ? popX87() : 0;
        restore();
        return result;
    }
    std::vector<uint8_t> saved = saveState();
    uint32_t sp = (reg(ESP) - uint32_t(args.size()) * 4) & ~15u;
    for (size_t i = 0; i < args.size(); i++) mem().write<uint32_t>(sp + uint32_t(i) * 4, args[i]);
    sp -= 4;
    mem().write<uint32_t>(sp, layout::kSentinel);
    setReg(ESP, sp);
    setReg(EIP, fn);
    try {
        run();
    } catch (...) {  // a throw on its way through host frames (legacy_thunks.mm)
        restoreState(saved);
        throw;
    }
    uint64_t result = this->result();
    lastX87Result_ = x87HasResult() ? popX87() : 0;
    restoreState(saved);
    return result;
}

void X86Cpu::popStructPointer() {
    uint32_t sp = reg(ESP);
    mem().write<uint32_t>(sp + 4, mem().read<uint32_t>(sp));
    setReg(ESP, sp + 4);
}

// The i386 Mac layouts: ucontext { uc_onstack, uc_sigmask, uc_stack { ss_sp,
// ss_size, ss_flags }, uc_link, uc_mcsize, uc_mcontext } (32 bytes) pointing at
// mcontext { __es { trapno, cpu, err, faultvaddr }, __ss (x86_thread_state32),
// __fs (x86_float_state32, 524 bytes) } (600 bytes), and a 64-byte siginfo
// { si_signo, si_errno, si_code, si_pid, si_uid, si_status, si_addr, si_value,
// si_band, pad }. Only the control words of __fs are filled in; the floating
// point state the handler runs with is the faulting code's, and is put back
// when it returns, so a handler can't change it through the context.
namespace machexc {
namespace {
std::mutex portsLock;
std::unordered_map<uint32_t, std::pair<uint32_t, uint32_t>> exceptionPorts;  // thread -> mask, port
std::atomic<GuestAddr> server{0};
std::mutex handlerLock;  // the one exception stack
bool stackMapped = false;
// The exception being handled on this host thread: x86_thread_state32 and x86_exception_state32.
struct Active {
    uint32_t thread;
    uint32_t regs[16];
    uint32_t exception[3];
};
thread_local Active *active = nullptr;
constexpr uint32_t kThreadStateCount = 16, kFloatStateCount = 131, kExceptionStateCount = 3;
}  // namespace
void setThreadPort(uint32_t thread, uint32_t mask, uint32_t port) {
    std::lock_guard guard(portsLock);
    exceptionPorts[thread] = {mask, port};
}
void setServer(GuestAddr demux) { server = demux; }
// x86_THREAD_STATE32 (1), x86_FLOAT_STATE32 (2: the defaults, fcw and mxcsr), x86_EXCEPTION_STATE32 (3).
bool getState(GuestMemory &mem, uint32_t thread, int flavor, GuestAddr state, GuestAddr countOut) {
    if (!active || active->thread != thread) return false;
    uint32_t room = mem.read<uint32_t>(countOut);
    if (flavor == 1 && room >= kThreadStateCount) {
        for (uint32_t i = 0; i < kThreadStateCount; i++) mem.write<uint32_t>(state + i * 4, active->regs[i]);
        mem.write<uint32_t>(countOut, kThreadStateCount);
    } else if (flavor == 2 && room >= kFloatStateCount) {
        for (uint32_t i = 0; i < kFloatStateCount; i++) mem.write<uint32_t>(state + i * 4, 0);
        mem.write<uint16_t>(state + 8, 0x037F);
        mem.write<uint32_t>(state + 32, 0x1F80);
        mem.write<uint32_t>(countOut, kFloatStateCount);
    } else if (flavor == 3 && room >= kExceptionStateCount) {
        for (uint32_t i = 0; i < kExceptionStateCount; i++) mem.write<uint32_t>(state + i * 4, active->exception[i]);
        mem.write<uint32_t>(countOut, kExceptionStateCount);
    } else {
        return false;
    }
    return true;
}
bool setState(GuestMemory &mem, uint32_t thread, int flavor, GuestAddr state, uint32_t count) {
    if (!active || active->thread != thread) return false;
    if (flavor == 1 && count >= kThreadStateCount)
        for (uint32_t i = 0; i < kThreadStateCount; i++) active->regs[i] = mem.read<uint32_t>(state + i * 4);
    return flavor >= 1 && flavor <= 3;
}
}  // namespace machexc

// The exception goes where exc_server would take it: the program's own catch_exception_raise(exception_port, thread,
// task, exception, code, codeCnt), called on the faulting thread on the exception stack (its handler builds frames
// on the thread's own stack and moves the thread there with thread_set_state).
bool X86Cpu::raiseMachException(int exception, uint32_t code0, uint32_t code1, uint32_t trapno) {
    using namespace machexc;
    GuestAddr demux = server;
    if (!demux || active) return false;
    uint32_t thread = mach_thread_self();
    mach_port_deallocate(mach_task_self(), thread);  // the thread holds its own reference
    uint32_t port = 0;
    {
        std::lock_guard guard(portsLock);
        auto it = exceptionPorts.find(thread);
        if (it == exceptionPorts.end() || !(it->second.first & (1u << exception))) return false;
        port = it->second.second;
    }
    std::lock_guard handling(handlerLock);
    if (!stackMapped) {
        mem().map(layout::kExceptionStackBase, layout::kExceptionStackSize);
        stackMapped = true;
    }
    Active a{thread, {reg(EAX), reg(EBX), reg(ECX), reg(EDX), reg(EDI), reg(ESI), reg(EBP), reg(ESP), 0x10, reg(EFLAGS),
                      reg(EIP), 0x08, 0x10, 0x10, 0x10, 0x18},
             {trapno, 0, code1}};
    GuestAddr top = layout::kExceptionStackBase + layout::kExceptionStackSize;
    GuestAddr code = top - 64;
    mem().write<uint32_t>(code, code0);
    mem().write<uint32_t>(code + 4, code1);
    active = &a;
    setReg(ESP, top - 128);
    int32_t result = int32_t(call(demux, {port, thread, mach_task_self(), uint32_t(exception), code, 2}));
    active = nullptr;
    // B32_TRACE_MACH_EXC=1: every exception, the bytes at eip and where the thread goes on.
    static const bool trace = getenv("B32_TRACE_MACH_EXC") != nullptr;
    static std::atomic<int> logged{0};
    if (trace || logged.fetch_add(1) < 4 || result != 0) {
        uint32_t at = reg(EIP);
        uint64_t bytes = mem().isMapped(at) && mem().isMapped(at + 7) ? mem().read<uint64_t>(at) : 0;
        log("Mach exception %d (0x%x, 0x%08x) at eip 0x%08x (bytes %016llx) to port 0x%x: result %d; on at 0x%08x esp "
            "0x%08x eax 0x%08x",
            exception, code0, code1, at, (unsigned long long)bytes, port, result, a.regs[10], a.regs[7], a.regs[0]);
    }
    // The state to go on from: the one thread_set_state left, or the faulting one as it was.
    static constexpr Reg kOrder[] = {EAX, EBX, ECX, EDX, EDI, ESI, EBP, ESP};
    for (uint32_t i = 0; i < 8; i++) setReg(kOrder[i], a.regs[i]);
    setReg(EFLAGS, a.regs[9]);
    setReg(EIP, a.regs[10]);
    return result == 0;
}

void X86Cpu::deliverFault(uint32_t addr, bool write) {
    // KERN_PROTECTION_FAILURE (2) for a page that is there, KERN_INVALID_ADDRESS (1) for one that isn't; trap 14.
    if (raiseMachException(1, mem().isMapped(addr) ? 2 : 1, addr, 14)) return;
    int sig = signalAction(SIGSEGV).handler > 1 ? SIGSEGV : SIGBUS;
    SignalAction action = signalAction(sig);
    std::string frames;
    for (uint32_t ret : frameChain(16)) {
        char text[16];
        std::snprintf(text, sizeof text, " %08x", ret);
        frames += text;
    }
    // The code that faulted, as bytes: code decrypted or generated at run time has no copy on disk to read.
    std::string code;
    for (uint32_t i = 0; i < 16 && mem().isMapped(reg(EIP) + i); i++) {
        char text[4];
        std::snprintf(text, sizeof text, "%02x", mem().read<uint8_t>(reg(EIP) + i));
        code += text;
    }
    // A game's own crash handler often quits without a word (DEFCON's), so the fault is logged first.
    if (action.handler > 1)
        log("guest %s of unmapped 0x%08x (eip=0x%08x, code %s; frames%s), to the guest's handler at 0x%08x",
            write ? "write" : "read", addr, reg(EIP), code.c_str(), frames.c_str(), action.handler);
    if (action.handler > 1)
        log("  eax %08x ebx %08x ecx %08x edx %08x esi %08x edi %08x ebp %08x esp %08x", reg(EAX), reg(EBX), reg(ECX),
            reg(EDX), reg(ESI), reg(EDI), reg(EBP), reg(ESP));
    if (action.handler <= 1) {
        log("  code %s; eax %08x ebx %08x ecx %08x edx %08x esi %08x edi %08x ebp %08x esp %08x", code.c_str(), reg(EAX),
            reg(EBX), reg(ECX), reg(EDX), reg(ESI), reg(EDI), reg(EBP), reg(ESP));
        // B32_FAULT_DUMP=<file>: the mapped memory from 64 KB before eip to 64 KB after, for code decrypted at run
        // time (Steam's CEG); the file starts with the address of its first byte, a 32-bit little-endian word.
        if (const char *path = getenv("B32_FAULT_DUMP")) {
            if (FILE *out = std::fopen(path, "wb")) {
                uint32_t from = (reg(EIP) & ~0xFFFu) - 0x10000, to = (reg(EIP) & ~0xFFFu) + 0x10000;
                while (from < reg(EIP) && !mem().isMapped(from)) from += 0x1000;
                std::fwrite(&from, 4, 1, out);
                for (uint32_t a = from; a < to && mem().isMapped(a); a++) {
                    uint8_t b = mem().read<uint8_t>(a);
                    std::fwrite(&b, 1, 1, out);
                }
                std::fclose(out);
            }
        }
        fatal("guest %s of unmapped 0x%08x (eip=0x%08x esp=0x%08x, word there 0x%08x; frames%s)", write ? "write" : "read",
              addr, reg(EIP), reg(ESP), mem().isMapped(reg(ESP)) ? mem().read<uint32_t>(reg(ESP)) : 0, frames.c_str());
    }

    // The first few go in the log: a guest whose handler resumes where it faulted can otherwise spin there
    // unseen. For a call through a null pointer, the word at esp is the caller.
    static std::atomic<int> logged{0};
    if (logged.fetch_add(1) < 8)
        log("guest %s fault at 0x%08x (eip=0x%08x, word at esp 0x%08x) goes to its signal handler",
            write ? "write" : "read", addr, reg(EIP), mem().isMapped(reg(ESP)) ? mem().read<uint32_t>(reg(ESP)) : 0);

    constexpr uint32_t kUcontext = 32, kMcontext = 600, kSiginfo = 64;
    constexpr uint32_t kSs = 12, kFs = kSs + 64;
    constexpr uint32_t kPageFault = 14, kUserAccess = 4, kWriteAccess = 2;
    // x86_thread_state32's order; ss, cs, ds, es, fs and gs are fixed here.
    static constexpr Reg kStateOrder[] = {EAX, EBX, ECX, EDX, EDI, ESI, EBP, ESP};
    constexpr uint32_t kEflagsSlot = 9, kEipSlot = 10;

    GuestAddr frame = (reg(ESP) - (kUcontext + kMcontext + kSiginfo)) & ~15u;
    GuestAddr uc = frame, mc = frame + kUcontext, si = mc + kMcontext;
    if (!mem().isMapped(frame)) {
        std::string frames;
        for (uint32_t ret : frameChain(24)) {
            char text[16];
            std::snprintf(text, sizeof text, " %08x", ret);
            frames += text;
        }
        fatal("guest stack overflow: fault at 0x%08x with esp=0x%08x, eip=0x%08x (frames%s)", addr, reg(ESP), reg(EIP), frames.c_str());
    }
    std::memset(mem().ptr<void>(frame), 0, kUcontext + kMcontext + kSiginfo);
    mem().write<uint32_t>(uc + 24, kMcontext);
    mem().write<uint32_t>(uc + 28, mc);
    mem().write<uint16_t>(mc, kPageFault);
    mem().write<uint32_t>(mc + 4, kUserAccess | (write ? kWriteAccess : 0));
    mem().write<uint32_t>(mc + 8, addr);
    for (uint32_t i = 0; i < 8; i++) mem().write<uint32_t>(mc + kSs + i * 4, reg(kStateOrder[i]));
    const uint32_t segments[] = {0x10, 0x08, 0x10, 0x10, 0x10, 0x18};  // ss, then cs ds es fs gs (see UnicornCpu)
    mem().write<uint32_t>(mc + kSs + 8 * 4, segments[0]);
    mem().write<uint32_t>(mc + kSs + kEflagsSlot * 4, reg(EFLAGS));
    mem().write<uint32_t>(mc + kSs + kEipSlot * 4, reg(EIP));
    for (uint32_t i = 1; i < 6; i++) mem().write<uint32_t>(mc + kSs + (10 + i) * 4, segments[i]);
    mem().write<uint16_t>(mc + kFs + 8, 0x037F);    // fcw, the default
    mem().write<uint32_t>(mc + kFs + 32, 0x1F80);   // mxcsr, the default
    mem().write<uint32_t>(si, uint32_t(sig));
    mem().write<uint32_t>(si + 8, SEGV_MAPERR);
    mem().write<uint32_t>(si + 12, uint32_t(getpid()));
    mem().write<uint32_t>(si + 24, addr);

    setReg(ESP, frame);
    call(action.handler, {uint32_t(sig), si, uc});

    // sigreturn: the state the handler left in the context.
    for (uint32_t i = 0; i < 8; i++) setReg(kStateOrder[i], mem().read<uint32_t>(mc + kSs + i * 4));
    setReg(EFLAGS, mem().read<uint32_t>(mc + kSs + kEflagsSlot * 4));
    setReg(EIP, mem().read<uint32_t>(mc + kSs + kEipSlot * 4));
}

// A signal the guest sent itself goes to its handler at once, as the kernel delivers one sent to the calling
// thread before kill() returns. SBCL's runtime tests its handler this way at start (SIGUSR1 in interrupt_init,
// then a wait for the flag the handler sets): Thopter, sanctuary, xiotank. The context is the caller's state at
// the thunk; what the handler changes in it is not put back.
bool X86Cpu::deliverSignal(int sig) {
    SignalAction action = signalAction(sig);
    if (action.handler <= 1) return false;
    constexpr uint32_t kUcontext = 32, kMcontext = 600, kSiginfo = 64;
    constexpr uint32_t kSs = 12, kFs = kSs + 64;
    static constexpr Reg kStateOrder[] = {EAX, EBX, ECX, EDX, EDI, ESI, EBP, ESP};
    constexpr uint32_t kEflagsSlot = 9, kEipSlot = 10;
    uint32_t esp = reg(ESP);
    GuestAddr frame = (esp - 256 - (kUcontext + kMcontext + kSiginfo)) & ~15u;
    if (!mem().isMapped(frame)) return false;
    GuestAddr uc = frame, mc = frame + kUcontext, si = mc + kMcontext;
    std::memset(mem().ptr<void>(frame), 0, kUcontext + kMcontext + kSiginfo);
    mem().write<uint32_t>(uc + 4, action.mask);
    mem().write<uint32_t>(uc + 24, kMcontext);
    mem().write<uint32_t>(uc + 28, mc);
    for (uint32_t i = 0; i < 8; i++) mem().write<uint32_t>(mc + kSs + i * 4, reg(kStateOrder[i]));
    const uint32_t segments[] = {0x10, 0x08, 0x10, 0x10, 0x10, 0x18};
    mem().write<uint32_t>(mc + kSs + 8 * 4, segments[0]);
    mem().write<uint32_t>(mc + kSs + kEflagsSlot * 4, reg(EFLAGS));
    mem().write<uint32_t>(mc + kSs + kEipSlot * 4, reg(EIP));
    for (uint32_t i = 1; i < 6; i++) mem().write<uint32_t>(mc + kSs + (10 + i) * 4, segments[i]);
    mem().write<uint16_t>(mc + kFs + 8, 0x037F);
    mem().write<uint32_t>(mc + kFs + 32, 0x1F80);
    mem().write<uint32_t>(si, uint32_t(sig));
    mem().write<uint32_t>(si + 8, 0x10001);  // SI_USER
    mem().write<uint32_t>(si + 12, uint32_t(getpid()));
    static std::atomic<int> logged{0};
    if (logged.fetch_add(1) < 8) log("signal %d the guest sent itself goes to its handler at 0x%08x", sig, action.handler);
    setReg(ESP, frame);
    call(action.handler, {uint32_t(sig), si, uc});
    setReg(ESP, esp);
    return true;
}

// --- x87 extended precision -------------------------------------------------------

void toFloat80(double value, uint8_t out[10]) {
    uint64_t bits;
    std::memcpy(&bits, &value, 8);
    uint16_t sign = uint16_t(bits >> 63) << 15;
    uint64_t mantissa = 0;
    uint16_t exponent = 0;
    if (std::isnan(value) || std::isinf(value)) {
        exponent = 0x7FFF;
        mantissa = std::isnan(value) ? 0xC000000000000000ull : 0x8000000000000000ull;
    } else if (value != 0) {
        int e;
        double m = std::frexp(std::fabs(value), &e);  // value = m * 2^e, 0.5 <= m < 1
        mantissa = uint64_t(std::ldexp(m, 64));
        exponent = uint16_t(e - 1 + 16383);
    }
    std::memcpy(out, &mantissa, 8);
    uint16_t top = exponent | sign;
    std::memcpy(out + 8, &top, 2);
}

double fromFloat80(const uint8_t in[10]) {
    uint64_t mantissa;
    uint16_t top;
    std::memcpy(&mantissa, in, 8);
    std::memcpy(&top, in + 8, 2);
    bool negative = top & 0x8000;
    int exponent = top & 0x7FFF;
    double value;
    if (exponent == 0x7FFF)
        value = (mantissa << 1) ? NAN : INFINITY;
    else if (exponent == 0 && mantissa == 0)
        value = 0;
    else
        value = std::ldexp(double(mantissa), exponent - 16383 - 63);
    return negative ? -value : value;
}

// --- stubs and shims ----------------------------------------------------------

namespace arch {

const char *name() { return "i386"; }

// pthread_getspecific as Apple's i386 libSystem has it, so a thread key is a
// plain %gs-relative load: Mono reads these instructions to learn how to
// inline it (the third word is the displacement it adds to key * 4), and
// it's by far the most called import of anything built on TLS.
//     mov 4(%esp), %eax
//     mov %gs:0(,%eax,4), %eax
//     ret
GuestAddr nativeFunction(GuestMemory &mem, GuestHeap &heap, const std::string &symbol) {
    if (symbol != "_pthread_getspecific") return 0;
    static const uint8_t code[] = {0x8B, 0x44, 0x24, 0x04, 0x65, 0x8B, 0x04, 0x85, 0, 0, 0, 0, 0xC3};
    GuestAddr addr = heap.alloc(sizeof code);
    mem.copyIn(addr, code, sizeof code);
    return addr;
}

double longDouble(const uint32_t *words) {
    uint8_t bytes[10];
    std::memcpy(bytes, words, sizeof bytes);
    return fromFloat80(bytes);
}

// `hlt; ret`, padded: the hlt traps to the host with the stub's index (from
// its address); the ret runs when the guest resumes. A thunk that tail-calls
// guest code moves eip instead, skipping the ret.
// In a hook, `mov $(0xB3200000 | index), %eax; sysenter; ret`: Unicorn calls the
// sysenter hook (UnicornCpu::onSysenter) from inside the running code, which
// serves the call with the index from eax (scratch in every calling convention),
// and goes on. The tag tells these from a guest's own sysenter (a system call,
// eax its number), which stays the no-op Unicorn makes it (unicorn-sysenter.patch).
void writeThunkStub(GuestMemory &mem, GuestAddr stub, uint32_t index, bool inHook) {
    if (inHook && index < kHookIndexLimit) {
        uint8_t code[kThunkStubSize] = {0xB8, 0, 0, 0, 0, 0x0F, 0x34, 0xC3};
        uint32_t tagged = kHookTag | index;
        std::memcpy(code + 1, &tagged, 4);
        mem.copyIn(stub, code, sizeof code);
        return;
    }
    const uint8_t code[kThunkStubSize] = {0xF4, 0xC3, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90};
    mem.copyIn(stub, code, sizeof code);
}

// hlt, then leave and ret, never reached: REALbasic's frame walker scans forward from each return address for leave
// (0xC9) or pop %ebp; ret (0x5D 0xC3), and from a guest call's return here it ran off the page through the GDTs
// (Heat Stroke's Preferences OK button, its kEventControlHit handler).
void writeSentinel(GuestMemory &mem, GuestAddr addr) {
    mem.write<uint8_t>(addr, 0xF4);
    mem.write<uint8_t>(addr + 1, 0xC9);
    mem.write<uint8_t>(addr + 2, 0xC3);
}

// Nothing returns `this` in the i386 C++ ABI.
GuestAddr thisReturningShim(GuestMemory &mem, GuestHeap &heap, GuestAddr target) { return target; }

//     mov $context, %ecx
//     jmp target
void writeMethodStub(GuestMemory &mem, GuestAddr stub, uint32_t context, GuestAddr target) {
    uint8_t code[kMethodStubSize] = {0xB9, 0, 0, 0, 0, 0xE9, 0, 0, 0, 0, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC};
    std::memcpy(code + 1, &context, 4);
    int32_t rel = int32_t(target - (stub + 10));
    std::memcpy(code + 6, &rel, 4);
    mem.copyIn(stub, code, sizeof code);
}

}  // namespace arch

// --- setjmp / longjmp -----------------------------------------------------------
// The guest jmp_buf (18 words, sigjmp_buf 19) holds what we choose: ebx,
// esi, edi, ebp, the caller's esp after setjmp returns, and its return
// address. longjmp resumes there with eax = value.

namespace {
X86Cpu &x86(Call &c) { return static_cast<X86Cpu &>(c.cpu); }

// Where each register goes in a jmp_buf. A Mac guest's is Darwin's (18 ints laid out as struct sigcontext,
// i386/signal.h: onstack 0, mask 4, eax 8, ebx 12, ecx 16, edx 20, edi 24, esi 28, ebp 32, esp 36, ss 40,
// eflags 44, eip 48), because programs write into it themselves: libpcl's coroutines (Flychaser) make a new one's
// context by setting esp at 36 and eip at 48 after setjmp. Bridge32 kept its own order (ebx, esi, edi, ebp, esp,
// eip from 0) until 6 Dec 2026, and Flychaser's first coroutine jumped to its stack.
#if defined(B32_GUEST_MAC)
constexpr uint32_t kJbEbx = 12, kJbEsi = 28, kJbEdi = 24, kJbEbp = 32, kJbEsp = 36, kJbEip = 48;
#else
constexpr uint32_t kJbEbx = 0, kJbEsi = 4, kJbEdi = 8, kJbEbp = 12, kJbEsp = 16, kJbEip = 20;
#endif
void saveContext(Call &c, GuestAddr buf) {
    X86Cpu &cpu = x86(c);
    c.mem.write<uint32_t>(buf + kJbEbx, cpu.reg(X86Cpu::EBX));
    c.mem.write<uint32_t>(buf + kJbEsi, cpu.reg(X86Cpu::ESI));
    c.mem.write<uint32_t>(buf + kJbEdi, cpu.reg(X86Cpu::EDI));
    c.mem.write<uint32_t>(buf + kJbEbp, cpu.reg(X86Cpu::EBP));
    c.mem.write<uint32_t>(buf + kJbEsp, cpu.reg(X86Cpu::ESP) + 4);
    c.mem.write<uint32_t>(buf + kJbEip, cpu.returnAddress());
}
}  // namespace

void X86Cpu::longjmpTo(GuestAddr buf, uint32_t value) {
    setReg(EBX, mem().read<uint32_t>(buf + kJbEbx));
    setReg(ESI, mem().read<uint32_t>(buf + kJbEsi));
    setReg(EDI, mem().read<uint32_t>(buf + kJbEdi));
    setReg(EBP, mem().read<uint32_t>(buf + kJbEbp));
    setReg(ESP, mem().read<uint32_t>(buf + kJbEsp));
    setReg(EAX, value ? value : 1);
    jump(mem().read<uint32_t>(buf + kJbEip));
}

// The caller's ebx and return address are kept under the thunk's return address, and ebx, which every function preserves, points at them.
void X86Cpu::callInPlace(GuestAddr target, const std::vector<uint32_t> &args, GuestAddr landing) {
    const GuestAddr kept = reg(ESP) - 8;
    mem().write<uint32_t>(kept, reg(EBX));
    const uint32_t back = returnAddress();
    mem().write<uint32_t>(kept + 4, back);
    GuestAddr at = (kept - uint32_t(args.size()) * 4) & ~15u;
    for (size_t i = 0; i < args.size(); i++) mem().write<uint32_t>(at + uint32_t(i) * 4, args[i]);
    mem().write<uint32_t>(at - 4, landing);
    setReg(EBX, kept);
    setReg(ESP, at - 4);
    jump(target);
}
B32_THUNK(_b32_calledInPlace) {
    X86Cpu &cpu = x86(c);
    const GuestAddr kept = cpu.reg(X86Cpu::EBX);
    cpu.setReg(X86Cpu::EBX, c.mem.read<uint32_t>(kept));
    cpu.setReg(X86Cpu::ESP, kept + 12);
    cpu.jump(c.mem.read<uint32_t>(kept + 4));
}
// id objc_msgSendv(id self, SEL op, size_t arg_size, marg_list arg_frame): the message with the arguments of a frame, self and op in place of
// the frame's first two words. arg_size counts those two.
B32_THUNK(_objc_msgSendv) {
    const GuestAddr self = c.args.ptr(), op = c.args.ptr();
    const uint32_t size = c.args.u32();
    const GuestAddr frame = c.args.ptr();
    std::vector<uint32_t> words = {self, op};
    for (uint32_t i = 8; i + 4 <= size && frame; i += 4) words.push_back(c.mem.read<uint32_t>(frame + i));
    x86(c).callInPlace(c.rt.thunks().stubFor("_objc_msgSend"), words, c.rt.thunks().stubFor("_b32_calledInPlace"));
}

// pid_t fork(void) and vfork(void): both as vfork (spawn.cpp). The child is this thread from here
// to its exec or exit; then fork returns again, as the parent, as longjmp would. The thread's stack from the stack
// pointer to its top is kept at the fork and put back for the parent, as a fork's child has a copy of its own: a child
// that runs on before its exec returns through, and calls over, the frames the parent comes back to. Python's
// subprocess child (Katawa Shoujo's Ren'Py) runs interpreter code between fork and execv, and its parent came back
// with the interpreter's frame overwritten and its lock pointer garbage (0x03000000). The parent of a
// fork also finds the program's variables as they were (beginForkChild). The heap the child changes stays changed.
namespace {
void forkHere(Call &c, bool copiesMemory) {
    if (forkChild) {  // a child's child
        setGuestErrno(c, EAGAIN);
        c.ret(uint32_t(-1));
        return;
    }
    X86Cpu &cpu = x86(c);
    uint32_t saved[6] = {cpu.reg(X86Cpu::EBX), cpu.reg(X86Cpu::ESI), cpu.reg(X86Cpu::EDI),
                         cpu.reg(X86Cpu::EBP), cpu.reg(X86Cpu::ESP) + 4, cpu.returnAddress()};
    GuestAddr from = cpu.reg(X86Cpu::ESP), to;
    if (from < layout::kStackBase) to = layout::kStackBase + layout::kStackSize;  // the main thread's extra
    else if (from < layout::kStackBase + layout::kStackSize * layout::kMaxThreads)
        to = layout::kStackBase + ((from - layout::kStackBase) / layout::kStackSize + 1) * layout::kStackSize;
    else to = from + 0x40000;  // a stack of the program's own: its next 256 KB, as far as mapped
    while (to > from && !c.mem.isMapped(to - 1)) to -= 0x1000;
    auto stack = std::make_shared<std::vector<uint8_t>>(c.mem.base() + from, c.mem.base() + to);
    beginForkChild(c, copiesMemory, [saved, from, stack](Call &c, uint32_t pid) {
        std::memcpy(c.mem.base() + from, stack->data(), stack->size());
        X86Cpu &cpu = x86(c);
        cpu.setReg(X86Cpu::EBX, saved[0]);
        cpu.setReg(X86Cpu::ESI, saved[1]);
        cpu.setReg(X86Cpu::EDI, saved[2]);
        cpu.setReg(X86Cpu::EBP, saved[3]);
        cpu.setReg(X86Cpu::ESP, saved[4]);
        cpu.setReg(X86Cpu::EAX, pid);
        cpu.jump(saved[5]);
    });
    c.ret(0);
}
}  // namespace
B32_THUNK(_fork) { forkHere(c, true); }
B32_THUNK(_vfork) { forkHere(c, false); }

B32_THUNK(_setjmp) {
    saveContext(c, c.args.ptr());
    c.ret(0);
}
B32_THUNK(__setjmp) {
    saveContext(c, c.args.ptr());
    c.ret(0);
}
B32_THUNK(_sigsetjmp) {
    saveContext(c, c.args.ptr());
    c.ret(0);
}
B32_THUNK(_longjmp) {
    GuestAddr buf = c.args.ptr();
    x86(c).longjmpTo(buf, c.args.u32());
}
B32_THUNK(__longjmp) {
    GuestAddr buf = c.args.ptr();
    x86(c).longjmpTo(buf, c.args.u32());
}
B32_THUNK(_siglongjmp) {
    GuestAddr buf = c.args.ptr();
    x86(c).longjmpTo(buf, c.args.u32());
}

}  // namespace b32
