// Fixed regions of the guest address space. The main executable loads at its
// preferred address (no slide) somewhere below kHeapBase.
#pragma once

#include "GuestMemory.h"

namespace b32::layout {

constexpr GuestAddr kLibraryBase = 0x10000000;  // guest libraries (libstdc++...), up to the heap
constexpr uint32_t kLibraryAlignment = 0x00100000;  // each library's window is whole megabytes
constexpr GuestAddr kHeapBase = 0x20000000;
constexpr GuestAddr kHeapEnd = 0xC0000000;
// Mac OS X 10.4's shared region, where split-segment libraries were linked: read-only segments in its
// first 256 MB and writable ones in its second. It is inside the heap's range and taken from it when one loads.
constexpr GuestAddr kSharedRegionBase = 0x90000000;
constexpr uint32_t kSharedRegionSize = 0x20000000;
constexpr GuestAddr kStackBase = 0xD0000000;  // stacks grow down from the top of each slot
constexpr uint32_t kStackSize = 1 << 20;
constexpr uint32_t kMaxThreads = 64;
constexpr GuestAddr kStubBase = 0xF0000000;   // SVC thunk stubs, 8 bytes each
constexpr uint32_t kStubRegionSize = 0x00800000;
constexpr GuestAddr kSentinel = 0xF0800000;   // return address that stops a guest call

}  // namespace b32::layout
