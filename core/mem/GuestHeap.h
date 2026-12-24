// malloc for the guest: every allocation the guest can see lives in guest
// memory, so this manages [heapBase(), kHeapEnd) on the host side (heapBase() is kHeapBase, or kHighHeapBase in the
// high layout).
#pragma once

#include "GuestMemory.h"

#include <map>
#include <mutex>
#include <set>
#include <unordered_map>
#include <unordered_set>
#include <utility>

namespace b32 {

class GuestHeap {
public:
    explicit GuestHeap(GuestMemory &mem);

    GuestAddr alloc(uint32_t size, uint32_t align = 16);
    // The guest's malloc: as alloc, but a block used before keeps what was in its first `size` bytes, as the Mac's
    // malloc leaves it; only the padding past them comes back zeroed.
    GuestAddr allocForMalloc(uint32_t size);
    GuestAddr calloc(uint32_t count, uint32_t size);
    // The block at exactly `addr`, for a guest that maps memory at a fixed address; 0 if any of it
    // is taken or outside the heap.
    GuestAddr allocAt(GuestAddr addr, uint32_t size);
    GuestAddr realloc(GuestAddr addr, uint32_t size);
    void free(GuestAddr addr);
    // The guest's free. A block that belongs to a host object (setHostOwned: the text UTF8String gives out) stays until
    // the object goes, as on a Mac, where such a pointer is inside the object and malloc ignores the free.
    void freeFromGuest(GuestAddr addr);
    void setHostOwned(GuestAddr addr);
    // Usable size of a live allocation, 0 for anything else.
    uint32_t sizeOf(GuestAddr addr) const;

private:
    GuestAddr allocLocked(uint32_t size, uint32_t align, uint32_t keep = 0);
    void freeLocked(GuestAddr addr);
    void insertFree(GuestAddr addr, uint32_t size);

    GuestMemory &mem_;
    mutable std::mutex lock_;
    GuestAddr top_;       // first never-allocated address
    GuestAddr committed_; // memory below this is mapped
    struct FreeBlocks {
        std::map<GuestAddr, uint32_t> byStart;  // start -> size, coalesced
        std::set<std::pair<uint32_t, GuestAddr>> bySize;  // the same blocks, smallest first
    };
    // Blocks of the Mac's tiny zone (zoneOf) are in regions of their own, tinyRegions_ by address >> 20, as on a Mac:
    // a program's write past the end of a bigger block doesn't reach them.
    FreeBlocks free_, freeTiny_;
    // The block freed last in the tiny and the small zone, out of the free lists until the next free there, as the Mac's
    // malloc keeps it: only a request of its exact size takes it, and until then what was in it can still be read.
    struct Held { GuestAddr addr = 0; uint32_t size = 0; } held_[2];
    std::unordered_set<uint32_t> tinyRegions_;
    FreeBlocks &blocksAt(GuestAddr addr) { return tinyRegions_.count(addr >> 20) ? freeTiny_ : free_; }
    std::unordered_map<GuestAddr, uint32_t> live_;  // start -> size
    std::unordered_set<GuestAddr> hostOwned_;
    // Where a freed block started, and the Mac malloc zone its size belongs to (zoneOf): the guest's malloc keeps what
    // was there only for a block of the same zone handed out at the same start (allocLocked).
    std::map<GuestAddr, uint8_t> freedZone_;

    // B32_HEAP_REDZONE=1: 16 bytes of 0xfd after each block (past its 16-byte
    // rounding), checked when it's freed, to find writes past the end.
    struct Redzone {
        uint32_t size;      // rounded size the caller can use
        GuestAddr caller;   // guest return address of the allocating call
    };
    std::unordered_map<GuestAddr, Redzone> redzones_;
    void checkRedzone(GuestAddr addr);
};

}  // namespace b32
