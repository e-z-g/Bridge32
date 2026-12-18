// Virtual Programming's eON (the Direct3D 9 and Win32 layer of its Mac ports: Spec Ops: The Line), served natively
// where a loop of its own costs too much under emulation. Runtime::load finds the function by name, checks its
// bytes, and points it here (Runtime.cpp, "eON's fence walk").

#include "Thunks.h"
#include "core/Runtime.h"
#include "core/arch/i386/X86Cpu.h"

#include <atomic>

namespace b32 {

namespace {
std::atomic<GuestAddr> setFence{0};
}

void setEonSetFence(GuestAddr function) { setFence.store(function, std::memory_order_release); }

}  // namespace b32

using b32::GuestAddr;
using b32::X86Cpu;

// eON_BufferWithFences::SetFence(offset, size, fence) walks the buffer's list of fenced ranges (start, size, fence,
// next) from its head past every range that ends at or before `offset` (function + 0x30 to + 0x4a, seven
// instructions a node). Spec Ops' rendering thread calls it on each draw, and one buffer's list only grows (a buffer
// fenced in small scattered ranges, never finished or forgotten), so the walk took the frame rate from 29 fps to
// 0.6 over seven minutes. The call in the padding before the loop (function + 0x21) comes here with the head in ecx
// and eax 0. The registers are left as the loop leaves them, and the return goes to the loop's exit: function + 0x52
// at the first range that ends after `offset` (ebx that range, ecx its start, edx its end, eax the one before it or
// 0), or function + 0x1c4 at the end of the list (ebx and eax the last range, ecx 0, edx its end). Neither exit reads
// the flags.
B32_THUNK(___b32_eon_SetFence_walk) {
    GuestAddr function = b32::setFence.load(std::memory_order_acquire);
    uint32_t node = c.cpu.reg(X86Cpu::ECX), before = c.cpu.reg(X86Cpu::EAX), offset = c.cpu.reg(X86Cpu::ESI);
    GuestAddr next;
    for (;;) {
        uint32_t start = c.mem.read<uint32_t>(node), end = start + c.mem.read<uint32_t>(node + 4);
        if (end > offset) {
            c.cpu.setReg(X86Cpu::EBX, node);
            c.cpu.setReg(X86Cpu::ECX, start);
            c.cpu.setReg(X86Cpu::EDX, end);
            c.cpu.setReg(X86Cpu::EAX, before);
            next = function + 0x52;
            break;
        }
        uint32_t after = c.mem.read<uint32_t>(node + 0xc);
        if (!after) {
            c.cpu.setReg(X86Cpu::EBX, node);
            c.cpu.setReg(X86Cpu::ECX, 0);
            c.cpu.setReg(X86Cpu::EDX, end);
            c.cpu.setReg(X86Cpu::EAX, node);
            next = function + 0x1c4;
            break;
        }
        before = node;
        node = after;
    }
    // The stub's ret goes on at the address the call pushed: the loop's exit in its place.
    c.mem.write<uint32_t>(c.cpu.reg(X86Cpu::ESP), next);
}
