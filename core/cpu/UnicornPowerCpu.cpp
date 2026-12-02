#include "UnicornPowerCpu.h"

#include "core/Log.h"
#include "core/arch/Arch.h"
#include "core/mem/Layout.h"

#include <unicorn/unicorn.h>

#include <signal.h>

#include <atomic>
#include <cstring>
#include <mutex>
#include <set>

namespace b32 {

namespace {

// MSR bits Mac OS X leaves on for a process: floating point and AltiVec.
constexpr uint32_t kMsrFp = 1u << 13, kMsrVec = 1u << 25;
// QEMU's exception number for `sc`.
constexpr int kSyscallException = 8;
// What __PAGEZERO covers in a Mac OS X executable: nothing below this is ever the guest's.
constexpr uint32_t kPageZero = 0x1000;

void check(uc_err err, const char *what) {
    if (err != UC_ERR_OK) fatal("unicorn: %s: %s", what, uc_strerror(err));
}

int ucReg(int n) {
    switch (n) {
    case PowerCpu::PC: return UC_PPC_REG_PC;
    case PowerCpu::LR: return UC_PPC_REG_LR;
    case PowerCpu::CTR: return UC_PPC_REG_CTR;
    case PowerCpu::CR: return UC_PPC_REG_CR;
    case PowerCpu::XER: return UC_PPC_REG_XER;
    case PowerCpu::MSR: return UC_PPC_REG_MSR;
    default: return UC_PPC_REG_0 + n;
    }
}

// B32_DUMP_ON_SIGUSR1=1: `kill -USR1 <pid>` stops every guest thread long enough to log where it is (the PC,
// the stack pointer and the frames above), to find what a guest that has gone quiet is doing.
std::mutex enginesLock;
std::set<UnicornPowerCpu *> engines;
std::atomic<bool> dumpRequested{false};
void onDumpSignal(int) {
    dumpRequested = true;
    for (UnicornPowerCpu *cpu : engines) cpu->haltForDump();
}

bool onUnmapped(uc_engine *, uc_mem_type, uint64_t address, int, int64_t, void *user) {
    return static_cast<UnicornPowerCpu *>(user)->mapAroundForHook(address);
}

// Every exception comes here: `sc` is a thunk trap, anything else (a program
// check, an unavailable unit) is a fault the run loop reports. QEMU has
// already moved the PC past the instruction.
void onInterrupt(uc_engine *uc, uint32_t number, void *user) {
    static_cast<UnicornPowerCpu *>(user)->interrupted(number);
    uc_emu_stop(uc);
}

}  // namespace

UnicornPowerCpu::UnicornPowerCpu(GuestMemory &mem, SvcHandler handler)
    : PowerCpu(mem, std::move(handler)), mapped_(GuestMemory::kSize / GuestMemory::kPageSize / 8) {
    check(uc_open(UC_ARCH_PPC, uc_mode(UC_MODE_PPC32 | UC_MODE_BIG_ENDIAN), &uc_), "open");
    // The Mac of the era: a 7447A, the G4 of the last PowerBooks (AltiVec
    // included; the 7400 and 7450 differ only in details no app depends on).
    check(uc_ctl_set_cpu_model(uc_, UC_CPU_PPC32_7447A_V1_2), "cpu model");
    uint32_t msr = reg(MSR) | kMsrFp | kMsrVec;
    setReg(MSR, msr);
    uc_hook hook;
    check(uc_hook_add(uc_, &hook, UC_HOOK_MEM_UNMAPPED, reinterpret_cast<void *>(onUnmapped), this, 1, 0),
          "unmapped hook");
    check(uc_hook_add(uc_, &hook, UC_HOOK_INTR, reinterpret_cast<void *>(onInterrupt), this, 1, 0), "interrupt hook");
    if (getenv("B32_DUMP_ON_SIGUSR1")) {
        static std::once_flag installed;
        std::call_once(installed, [] { signal(SIGUSR1, onDumpSignal); });
        std::lock_guard guard(enginesLock);
        engines.insert(this);
    }
}

UnicornPowerCpu::~UnicornPowerCpu() {
    {
        std::lock_guard guard(enginesLock);
        engines.erase(this);
    }
    uc_close(uc_);
}

void UnicornPowerCpu::haltForDump() { uc_emu_stop(uc_); }

bool UnicornPowerCpu::mapAroundForHook(uint64_t address) {
    return address < GuestMemory::kSize && mapAround(GuestAddr(address));
}

void UnicornPowerCpu::mapPages(uint32_t first, uint32_t end) {
    uint64_t start = uint64_t(first) * GuestMemory::kPageSize, size = uint64_t(end - first) * GuestMemory::kPageSize;
    // The program's own page zero stays unmapped: a Mach-O's text starts at 0x1000, in the same host page as
    // address 0, and a null pointer must fault rather than read zeros.
    if (start < kPageZero) {
        size -= kPageZero - start;
        start = kPageZero;
    }
    check(uc_mem_map_ptr(uc_, start, size, UC_PROT_ALL, mem().base() + start), "map");
    for (uint32_t p = first; p < end; p++) mapped_[p / 8] |= uint8_t(1u << (p % 8));
}

bool UnicornPowerCpu::mapAround(GuestAddr addr) {
    constexpr uint32_t kPages = GuestMemory::kSize / GuestMemory::kPageSize;
    uint32_t page = addr / GuestMemory::kPageSize;
    if (addr < kPageZero || !mem().isMapped(addr)) {
        fault_ = Fault{addr, false};
        return false;
    }
    if (isPageMapped(page)) return true;
    uint32_t lo = page, hi = page + 1;
    while (lo > 0 && mem().isMapped((lo - 1) * GuestMemory::kPageSize) && !isPageMapped(lo - 1)) lo--;
    while (hi < kPages && mem().isMapped(hi * GuestMemory::kPageSize) && !isPageMapped(hi)) hi++;
    mapPages(lo, hi);
    return true;
}

uint32_t UnicornPowerCpu::reg(int n) const {
    if (!running_ && n >= 0 && n < kCached) {
        if (!(valid_ & (1ull << n))) {
            check(uc_reg_read(uc_, ucReg(n), &cache_[n]), "reg read");
            valid_ |= 1ull << n;
        }
        return cache_[n];
    }
    uint32_t value = 0;
    check(uc_reg_read(uc_, ucReg(n), &value), "reg read");
    return value;
}

void UnicornPowerCpu::setReg(int n, uint32_t value) {
    if (!running_ && n >= 0 && n < kCached) {
        cache_[n] = value;
        valid_ |= 1ull << n;
        dirty_ |= 1ull << n;
        return;
    }
    check(uc_reg_write(uc_, ucReg(n), &value), "reg write");
}

// The registers a call into the host reads (the PC, r1 to r10, LR), in one batch.
void UnicornPowerCpu::fillCache() const {
    static const int wanted[] = {PowerCpu::PC, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, PowerCpu::LR};
    constexpr int count = int(sizeof wanted / sizeof wanted[0]);
    int ids[count];
    void *values[count];
    for (int i = 0; i < count; i++) ids[i] = ucReg(wanted[i]), values[i] = &cache_[wanted[i]];
    check(uc_reg_read_batch(uc_, ids, values, count), "reg read batch");
    valid_ = 0;
    for (int n : wanted) valid_ |= 1ull << n;
    dirty_ = 0;
}

// The registers written while the guest was stopped, back into the engine in one batch.
void UnicornPowerCpu::flushCache() {
    if (!dirty_) return;
    int ids[kCached];
    void *values[kCached];
    int count = 0;
    for (int n = 0; n < kCached; n++)
        if (dirty_ & (1ull << n)) ids[count] = ucReg(n), values[count] = &cache_[n], count++;
    check(uc_reg_write_batch(uc_, ids, values, count), "reg write batch");
    dirty_ = 0;
}

double UnicornPowerCpu::fpr(int n) const {
    uint64_t bits = 0;
    check(uc_reg_read(uc_, UC_PPC_REG_FPR0 + n, &bits), "fpr read");
    double value;
    std::memcpy(&value, &bits, 8);
    return value;
}

void UnicornPowerCpu::setFpr(int n, double value) {
    uint64_t bits;
    std::memcpy(&bits, &value, 8);
    check(uc_reg_write(uc_, UC_PPC_REG_FPR0 + n, &bits), "fpr write");
}

void UnicornPowerCpu::vr(int n, uint8_t out[16]) const { check(uc_reg_read(uc_, UC_PPC_REG_VR0 + n, out), "vr read"); }

void UnicornPowerCpu::setVr(int n, const uint8_t in[16]) { check(uc_reg_write(uc_, UC_PPC_REG_VR0 + n, in), "vr write"); }

// A saved state is a uc_context, kept alive until restored; the vector holds
// its pointer.
std::vector<uint8_t> UnicornPowerCpu::saveState() {
    flushCache();
    uc_context *ctx = nullptr;
    check(uc_context_alloc(uc_, &ctx), "context alloc");
    check(uc_context_save(uc_, ctx), "context save");
    std::vector<uint8_t> state(sizeof ctx);
    std::memcpy(state.data(), &ctx, sizeof ctx);
    return state;
}

void UnicornPowerCpu::restoreState(const std::vector<uint8_t> &state) {
    uc_context *ctx = nullptr;
    std::memcpy(&ctx, state.data(), sizeof ctx);
    flushCache();
    check(uc_context_restore(uc_, ctx), "context restore");
    uc_context_free(ctx);
    valid_ = 0;
}

void UnicornPowerCpu::codeChanged(uint32_t addr, uint32_t size) {
    if (size) uc_ctl_remove_cache(uc_, addr, uint64_t(addr) + size);
}

uint32_t UnicornPowerCpu::runUntilSvc() {
    for (;;) {
        fault_.reset();
        interrupt_ = -1;
        enterGuest();
        uint32_t start = reg(PC);
        flushCache();
        running_ = true;
        uc_err err = uc_emu_start(uc_, start, 0, 0, 0);
        running_ = false;
        fillCache();
        leaveGuest();
        uint32_t pc = reg(PC);
        switch (err) {
        case UC_ERR_OK: {
            // A dump request arrives as a halt, but a guest sitting in thunk after thunk never stops for one:
            // so it is answered at the next thunk too.
            if (dumpRequested.exchange(false)) {
                std::string frames;
                for (uint32_t ret : frameChain(12)) {
                    char text[16];
                    std::snprintf(text, sizeof text, " %08x", ret);
                    frames += text;
                }
                log("guest at pc=0x%08x lr=0x%08x ctr=0x%08x cr=0x%08x; frames%s", pc, reg(LR), reg(CTR), reg(CR), frames.c_str());
                for (int base = 0; base < 32; base += 8)
                    log("  r%-2d %08x %08x %08x %08x %08x %08x %08x %08x", base, reg(base), reg(base + 1), reg(base + 2), reg(base + 3),
                        reg(base + 4), reg(base + 5), reg(base + 6), reg(base + 7));
            }
            if (interrupt_ < 0) continue;  // a halt request (suspend, or a dump): the guest stopped wherever it was
            // The PC is past the instruction that raised the exception.
            GuestAddr trap = pc - 4;
            if (interrupt_ != kSyscallException)
                fatal("guest exception %d at 0x%08x (r1=0x%08x, msr=0x%08x)", interrupt_, trap, reg(SP), reg(MSR));
            if (trap == layout::kSentinel) return kSentinelSvc;
            if (trap >= layout::kStubBase && trap < layout::kStubBase + layout::kStubRegionSize &&
                (trap - layout::kStubBase) % arch::kThunkStubSize == 0)
                return (trap - layout::kStubBase) / arch::kThunkStubSize;
            fatal("guest system call at 0x%08x (r0=%u): Mac OS X programs call libSystem, not the kernel", trap, reg(R0));
        }
        case UC_ERR_READ_UNMAPPED:
        case UC_ERR_WRITE_UNMAPPED:
        case UC_ERR_FETCH_UNMAPPED:
        case UC_ERR_READ_PROT:
        case UC_ERR_WRITE_PROT:
        case UC_ERR_FETCH_PROT: {
            Fault f = fault_.value_or(Fault{0, false});
            f.write = err == UC_ERR_WRITE_UNMAPPED || err == UC_ERR_WRITE_PROT;
            deliverFault(f.addr, f.write);
            continue;
        }
        default:
            fatal("unicorn stopped: %s at pc=0x%08x r1=0x%08x", uc_strerror(err), pc, reg(SP));
        }
    }
}

void UnicornPowerCpu::requestHalt() { uc_emu_stop(uc_); }

}  // namespace b32
