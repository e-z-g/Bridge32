#pragma once

#include "core/arch/ppc/PowerCpu.h"

#include <optional>

struct uc_struct;

namespace b32 {

// PowerCpu backed by Unicorn's PowerPC engine (QEMU's TCG, a G4 model). One
// engine per guest thread, all over the same guest memory: committed pages are
// mapped into an engine the first time it touches them. The guest runs with
// the FPU and AltiVec enabled, as Mac OS X leaves them for a process.
class UnicornPowerCpu final : public PowerCpu {
public:
    UnicornPowerCpu(GuestMemory &mem, SvcHandler handler);
    ~UnicornPowerCpu() override;

    uint32_t reg(int n) const override;
    void setReg(int n, uint32_t value) override;
    double fpr(int n) const override;
    void setFpr(int n, double value) override;
    void vr(int n, uint8_t out[16]) const override;
    void setVr(int n, const uint8_t in[16]) override;
    std::vector<uint8_t> saveState() override;
    void restoreState(const std::vector<uint8_t> &state) override;

    // For the engine's hooks.
    bool mapAroundForHook(uint64_t address);
    void interrupted(uint32_t number) { interrupt_ = int(number); }
    void haltForDump();  // for the SIGUSR1 debug dump (B32_DUMP_ON_SIGUSR1)

protected:
    uint32_t runUntilSvc() override;
    void codeChanged(uint32_t addr, uint32_t size) override;
    void requestHalt() override;

private:
    struct Fault {
        uint32_t addr;
        bool write;
    };

    // Maps the committed pages around `addr` into the engine; false (with the
    // fault recorded) if the guest never mapped `addr`.
    bool mapAround(GuestAddr addr);
    void mapPages(uint32_t first, uint32_t end);
    bool isPageMapped(uint32_t page) const { return mapped_[page / 8] & (1u << (page % 8)); }

    // The integer and special registers (PowerCpu's numbering, 0-37) while the guest is stopped: each Unicorn register
    // call saves and restores the JIT memory's write protection, which a thunk's several reads made the costliest part
    // of a call into the host. So they are read in one batch when the guest stops, written back in one before it runs,
    // and only touched one by one while it runs (from the engine's hooks).
    static constexpr int kCached = 38;
    mutable uint32_t cache_[kCached] = {};
    mutable uint64_t valid_ = 0, dirty_ = 0;
    bool running_ = false;
    // The last of the code changes every engine shares (codeChanged) that this engine has dropped from its
    // translations; catchUpCode drops the newer ones before the guest runs.
    uint64_t codeSeen_ = 0;
    void catchUpCode();
    void fillCache() const;
    void flushCache();

    uc_struct *uc_ = nullptr;
    std::vector<uint8_t> mapped_;  // one bit per host page mapped into this engine
    std::optional<Fault> fault_;
    int interrupt_ = -1;  // the exception that stopped the engine, if one did
};

}  // namespace b32
