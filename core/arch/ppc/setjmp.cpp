// setjmp and longjmp for the PowerPC guest, in the guest's own jmp_buf (PowerCpu::saveJmpBuf has
// the layout). The signal mask isn't saved: nothing blocks signals in a guest.

#include "PowerCpu.h"

#include "core/mem/Layout.h"
#include "core/thunks/Thunks.h"

#include <cerrno>
#include <cstring>
#include <memory>
#include <vector>

namespace b32 {
namespace {
PowerCpu &power(Call &c) { return static_cast<PowerCpu &>(c.cpu); }

void setjmpHere(Call &c) {
    power(c).saveJmpBuf(c.args.ptr());
    c.ret(0);
}
void longjmpHere(Call &c) {
    GuestAddr buf = c.args.ptr();
    c.cpu.longjmpTo(buf, c.args.u32());
}
}  // namespace

// fork and vfork, as i386's (X86Cpu.cpp, forkHere): the child is this thread from here to its exec or exit. Then fork returns
// again as the parent, as longjmp would, with the thread's stack put back as it was. REALbasic's Shell runs its commands
// with vfork and execlp (Turing Time).
namespace {
void forkHere(Call &c, bool copiesMemory) {
    if (forkChild) {  // a child's child
        setGuestErrno(c, EAGAIN);
        c.ret(uint32_t(-1));
        return;
    }
    constexpr uint32_t kJmpBuf = 192 * 4;
    GuestAddr buf = c.heap.calloc(1, kJmpBuf);
    power(c).saveJmpBuf(buf);
    std::vector<uint8_t> registers(c.mem.base() + buf, c.mem.base() + buf + kJmpBuf);
    const GuestAddr from = c.cpu.sp();
    GuestAddr to;
    if (from < layout::kStackBase) to = layout::kStackBase + layout::kStackSize;  // the main thread's extra
    else if (from < layout::kStackBase + layout::kStackSize * layout::kMaxThreads)
        to = layout::kStackBase + ((from - layout::kStackBase) / layout::kStackSize + 1) * layout::kStackSize;
    else to = from + 0x40000;  // a stack of the program's own: its next 256 KB, as far as mapped
    while (to > from && !c.mem.isMapped(to - 1)) to -= 0x1000;
    auto stack = std::make_shared<std::vector<uint8_t>>(c.mem.base() + from, c.mem.base() + to);
    beginForkChild(c, copiesMemory, [registers, buf, from, stack](Call &c, uint32_t pid) {
        std::memcpy(c.mem.base() + from, stack->data(), stack->size());
        std::memcpy(c.mem.base() + buf, registers.data(), registers.size());
        c.cpu.longjmpTo(buf, pid);
        c.heap.free(buf);
    });
    c.ret(0);
}
}  // namespace
B32_THUNK(_fork) { forkHere(c, true); }
B32_THUNK(_vfork) { forkHere(c, false); }

B32_THUNK(_setjmp) { setjmpHere(c); }
B32_THUNK(__setjmp) { setjmpHere(c); }
B32_THUNK(_sigsetjmp) { setjmpHere(c); }
B32_THUNK(_longjmp) { longjmpHere(c); }
B32_THUNK(__longjmp) { longjmpHere(c); }
B32_THUNK(_siglongjmp) { longjmpHere(c); }

}  // namespace b32
