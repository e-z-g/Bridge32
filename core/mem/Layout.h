// Fixed regions of the guest address space. The main executable loads at its
// preferred address (no slide) somewhere below kHeapBase.
#pragma once

#include "GuestMemory.h"

namespace b32::layout {

constexpr GuestAddr kLibraryBase = 0x10000000;  // guest libraries (libstdc++...), up to the heap
constexpr uint32_t kLibraryAlignment = 0x00100000;  // each library's window is whole megabytes
constexpr GuestAddr kHeapBase = 0x20000000;
constexpr GuestAddr kHeapEnd = 0xC0000000;
// The high layout, for a program that wants most of the low address space for itself: SBCL's dynamic space, 1.6 GB
// fixed at 0x10000000 (xiotank, Thopter, sanctuary), and TransGaming's Cider (Wine), which reserves 0 to 0x70000000
// and is linked at 0x80000000 (GTA Vice City). Guest libraries from 0x78000000 and the heap from 0x81000000;
// everything below 0x78000000, and 0x80000000 to 0x81000000, is the program's. Chosen with B32_HIGH_MEMORY=1 or
// B32HighMemory in the app's Info.plist (Runtime.cpp), or by app/mac/main.mm for such a program, before the Runtime
// is made.
constexpr GuestAddr kHighLibraryBase = 0x78000000;
constexpr GuestAddr kHighHeapBase = 0x81000000;
bool highMemory();
inline GuestAddr libraryBase() { return highMemory() ? kHighLibraryBase : kLibraryBase; }
inline GuestAddr heapBase() { return highMemory() ? kHighHeapBase : kHeapBase; }
// Mac OS X 10.4's shared region, where split-segment libraries were linked: read-only segments in its
// first 256 MB and writable ones in its second. It is inside the heap's range and taken from it when one loads.
constexpr GuestAddr kSharedRegionBase = 0x90000000;
constexpr uint32_t kSharedRegionSize = 0x20000000;
constexpr GuestAddr kStackBase = 0xD0000000;  // stacks grow down from the top of each slot
constexpr uint32_t kStackSize = 1 << 20;
// Stack slots, kStackBase up to the exception stack: slot 0 is the main thread, the top kHostThreadSlots are host
// threads calling into the guest (Runtime::threadCpu), and the rest are threads the guest starts. Roblox's
// ContentProvider starts a pool of 128 loader threads.
constexpr uint32_t kMaxThreads = 256;
constexpr uint32_t kHostThreadSlots = 64;
// The stack a Mach exception server's handler runs on (X86Cpu::raiseMachException), one at a time.
constexpr GuestAddr kExceptionStackBase = 0xE0000000;
constexpr uint32_t kExceptionStackSize = 0x00040000;
static_assert(kStackBase + kMaxThreads * kStackSize <= kExceptionStackBase, "the stacks run into the exception stack");
// The process's local descriptor table (i386_set_ldt: SBCL's per-thread storage, selected by %fs, and Wine's
// selectors), every CPU's LDTR.
constexpr GuestAddr kLdtBase = 0xE0040000;
constexpr uint32_t kLdtEntries = 8192;  // as many as the i386 LDT holds: Wine uses 512 to 8191
constexpr GuestAddr kStubBase = 0xF0000000;   // SVC thunk stubs, 8 bytes each
constexpr uint32_t kStubRegionSize = 0x00800000;
constexpr GuestAddr kSentinel = 0xF0800000;   // return address that stops a guest call

}  // namespace b32::layout
