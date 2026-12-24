#include "GuestHeap.h"

#include "Layout.h"
#include "core/Log.h"
#include "core/Runtime.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace b32 {

namespace {
constexpr uint32_t kGrain = 16;
constexpr uint32_t kRedzone = 16;
const bool redzones = std::getenv("B32_HEAP_REDZONE") != nullptr;
constexpr uint32_t kCommitChunk = 1 << 22;
constexpr uint32_t kTinyRegion = 1 << 20;  // the Mac's tiny region
// B32_TRACE_ALLOCS=n: each block of n bytes or more is logged as it is handed out and freed, with the guest return
// address of the call (to find which block a stray write belongs to).
const uint32_t traceAllocs = std::getenv("B32_TRACE_ALLOCS") ? uint32_t(std::strtoul(std::getenv("B32_TRACE_ALLOCS"), nullptr, 0)) : 0;
void traceBlock(const char *what, GuestAddr addr, uint32_t size) {
    if (!traceAllocs || size < traceAllocs) return;
    Cpu *cpu = Runtime::currentCpu();
    log("heap: %s %08x-%08x (%u bytes) from %08x", what, addr, addr + size, size, cpu ? cpu->returnAddress() : 0);
}

uint32_t roundUp(uint32_t v, uint32_t a) { return (v + a - 1) & ~(a - 1); }
}  // namespace

GuestHeap::GuestHeap(GuestMemory &mem)
    : mem_(mem), top_(layout::heapBase()), committed_(layout::heapBase()) {}

GuestAddr GuestHeap::alloc(uint32_t size, uint32_t align) {
    std::lock_guard guard(lock_);
    if (!redzones) return allocLocked(size, align);
    uint32_t usable = roundUp(std::max(size, 1u), kGrain);
    GuestAddr addr = allocLocked(usable + kRedzone, align);
    std::memset(mem_.ptr<uint8_t>(addr + usable), 0xfd, kRedzone);
    Cpu *cpu = Runtime::currentCpu();
    redzones_[addr] = {usable, cpu ? cpu->returnAddress() : 0};
    return addr;
}

GuestAddr GuestHeap::allocForMalloc(uint32_t size) {
    std::lock_guard guard(lock_);
    if (redzones) {
        uint32_t usable = roundUp(std::max(size, 1u), kGrain);
        GuestAddr addr = allocLocked(usable + kRedzone, kGrain, size);
        std::memset(mem_.ptr<uint8_t>(addr + usable), 0xfd, kRedzone);
        Cpu *cpu = Runtime::currentCpu();
        redzones_[addr] = {usable, cpu ? cpu->returnAddress() : 0};
        return addr;
    }
    return allocLocked(size, kGrain, size);
}

void GuestHeap::checkRedzone(GuestAddr addr) {
    auto it = redzones_.find(addr);
    if (it == redzones_.end()) return;
    const uint8_t *zone = mem_.ptr<uint8_t>(addr + it->second.size);
    for (uint32_t i = 0; i < kRedzone; i++)
        if (zone[i] != 0xfd) {
            char bytes[3 * kRedzone + 1] = {};
            for (uint32_t k = 0; k < kRedzone; k++) std::snprintf(bytes + k * 3, 4, "%02x ", zone[k]);
            fatal("guest heap block 0x%08x (%u bytes, allocated from 0x%08x) was written past its end: %s", addr,
                  it->second.size, it->second.caller, bytes);
        }
    redzones_.erase(it);
}

namespace {
// The Mac's malloc zone for a block of this size (32-bit: tiny to 496 bytes, small to 127 KB, large past that), whose
// blocks are never handed out for another zone's sizes.
uint8_t zoneOf(uint32_t size) { return size <= 496 ? 0 : size <= 127 * 1024 ? 1 : 2; }
}  // namespace

GuestAddr GuestHeap::allocLocked(uint32_t size, uint32_t align, uint32_t keep) {
    size = roundUp(std::max(size, 1u), kGrain);
    align = std::max(align, kGrain);
    // eON scales Spec Ops' 8-bit icon as 32-bit pixels into a buffer of 1,068 bytes. On a Mac the 3 KB past its end are
    // other blocks of the small zone, mostly free; here they were eON's list of memory regions, 40 bytes a node, and
    // the game stopped as it started.
    bool tiny = zoneOf(size) == 0 && align < kTinyRegion;
    FreeBlocks &blocks = tiny ? freeTiny_ : free_;

    if (uint8_t zone = zoneOf(size); keep && zone < 2 && held_[zone].size == size && held_[zone].addr % align == 0) {
        GuestAddr addr = held_[zone].addr;
        held_[zone] = {};
        freedZone_.erase(addr);
        keep = std::min(keep, size);
        std::memset(mem_.ptr<uint8_t>(addr + keep), 0, size - keep);
        live_[addr] = size;
        traceBlock("block", addr, size);
        return addr;
    }

    // The smallest free block that fits: games make millions of small blocks,
    // and walking the fragments in address order takes most of their time.
    for (auto it = blocks.bySize.lower_bound({size, 0}); it != blocks.bySize.end(); ++it) {
        auto [freeSize, start] = *it;
        GuestAddr aligned = roundUp(start, align);
        if (aligned - start + uint64_t(size) > freeSize) continue;
        blocks.bySize.erase(it);
        blocks.byStart.erase(start);
        if (aligned > start) insertFree(start, aligned - start);
        uint32_t tail = start + freeSize - (aligned + size);
        if (tail) insertFree(aligned + size, tail);
        // Cleared as it is handed out again, so a block comes back zeroed as fresh heap memory is (freeLocked); for
        // the guest's malloc, but for the first `keep` bytes (allocForMalloc), when the block starts where a freed
        // block of the same zone started. The Mac never gives a small object memory a bigger one held: The Three
        // Musketeers' font object leaves two fields unset, and here took them from zlib's freed inflate state, which
        // made a text picture 3.8 GB.
        auto freed = freedZone_.find(aligned);
        if (freed == freedZone_.end() || freed->second != zoneOf(size)) keep = 0;
        freedZone_.erase(freedZone_.lower_bound(aligned), freedZone_.lower_bound(aligned + size));
        keep = std::min(keep, size);
        std::memset(mem_.ptr<uint8_t>(aligned + keep), 0, size - keep);
        live_[aligned] = size;
        traceBlock("block", aligned, size);
        return aligned;
    }
    if (tiny) {  // another region, from the rest of the heap
        GuestAddr region = allocLocked(kTinyRegion, kTinyRegion);
        live_.erase(region);
        tinyRegions_.insert(region >> 20);
        insertFree(region, kTinyRegion);
        return allocLocked(size, align, keep);
    }

    GuestAddr aligned = roundUp(top_, align);
    if (uint64_t(aligned) + size > layout::kHeapEnd) {
        Cpu *cpu = Runtime::currentCpu();
        std::string frames;
        if (cpu)
            for (uint32_t ret : cpu->frameChain(10)) {
                char text[16];
                std::snprintf(text, sizeof text, " %08x", ret);
                frames += text;
            }
        fatal("guest heap exhausted (%u bytes, from 0x%08x; frames%s)", size, cpu ? cpu->returnAddress() : 0, frames.c_str());
    }
    if (aligned > top_) insertFree(top_, aligned - top_);
    top_ = aligned + size;
    if (top_ > committed_) {
        GuestAddr newCommitted = roundUp(top_, kCommitChunk);
        mem_.map(committed_, newCommitted - committed_);
        committed_ = newCommitted;
    }
    live_[aligned] = size;
    traceBlock("block", aligned, size);
    return aligned;
}

GuestAddr GuestHeap::allocAt(GuestAddr addr, uint32_t size) {
    std::lock_guard guard(lock_);
    size = roundUp(std::max(size, 1u), kGrain);
    uint64_t end = uint64_t(addr) + size;
    if (addr % kGrain || addr < layout::heapBase() || end > layout::kHeapEnd) return 0;
    for (Held &held : held_) {
        if (held.size) insertFree(held.addr, held.size);
        held = {};
    }
    // What is below top_ has to be one free block; what is above it is the heap's to grow into.
    if (addr < top_) {
        auto it = free_.byStart.upper_bound(addr);
        if (it == free_.byStart.begin()) return 0;
        --it;
        auto [start, freeSize] = *it;
        uint64_t freeEnd = uint64_t(start) + freeSize;
        if (freeEnd < std::min<uint64_t>(end, top_)) return 0;
        if (freeEnd != top_ && freeEnd < end) return 0;
        free_.bySize.erase({freeSize, start});
        free_.byStart.erase(it);
        if (start < addr) insertFree(start, addr - start);
        if (freeEnd > end) insertFree(GuestAddr(end), uint32_t(freeEnd - end));
        else if (freeEnd == top_) top_ = GuestAddr(end);  // the block ran up to the top: the rest is new
    } else {
        if (addr > top_) insertFree(top_, addr - top_);
        top_ = GuestAddr(end);
    }
    if (top_ > committed_) {
        GuestAddr newCommitted = roundUp(top_, kCommitChunk);
        mem_.map(committed_, newCommitted - committed_);
        committed_ = newCommitted;
    }
    std::memset(mem_.ptr<uint8_t>(addr), 0, size);  // what was freed there is cleared as it is handed out
    live_[addr] = size;
    return addr;
}

GuestAddr GuestHeap::calloc(uint32_t count, uint32_t size) {
    uint64_t total = uint64_t(count) * size;
    if (total > UINT32_MAX) return 0;
    GuestAddr addr = alloc(uint32_t(total));
    std::memset(mem_.ptr<uint8_t>(addr), 0, total);
    return addr;
}

GuestAddr GuestHeap::realloc(GuestAddr addr, uint32_t size) {
    if (!addr) return alloc(size);
    std::lock_guard guard(lock_);
    auto it = live_.find(addr);
    if (it == live_.end()) fatal("guest realloc of unknown pointer 0x%08x", addr);
    uint32_t oldSize = it->second;
    if (redzones) {
        auto zone = redzones_.find(addr);
        if (zone != redzones_.end()) oldSize = zone->second.size;
    }
    if (roundUp(size, kGrain) <= oldSize) return addr;
    GuestAddr fresh;
    if (redzones) {
        uint32_t usable = roundUp(std::max(size, 1u), kGrain);
        fresh = allocLocked(usable + kRedzone, kGrain);
        std::memset(mem_.ptr<uint8_t>(fresh + usable), 0xfd, kRedzone);
        Cpu *cpu = Runtime::currentCpu();
        redzones_[fresh] = {usable, cpu ? cpu->returnAddress() : 0};
    } else {
        fresh = allocLocked(size, kGrain);
    }
    std::memcpy(mem_.ptr<uint8_t>(fresh), mem_.ptr<uint8_t>(addr), oldSize);
    freeLocked(addr);
    return fresh;
}

void GuestHeap::free(GuestAddr addr) {
    if (!addr) return;
    std::lock_guard guard(lock_);
    freeLocked(addr);
}

void GuestHeap::setHostOwned(GuestAddr addr) {
    std::lock_guard guard(lock_);
    hostOwned_.insert(addr);
}

void GuestHeap::freeFromGuest(GuestAddr addr) {
    if (!addr) return;
    std::lock_guard guard(lock_);
    if (hostOwned_.count(addr)) {
        // Crimsonworld deletes the UTF8String of a path. Freed here, the block went to its list of textures, and was
        // freed again under it when the string went.
        Cpu *cpu = Runtime::currentCpu();
        log("guest free of 0x%08x (from 0x%08x), which belongs to an object; ignored", addr, cpu ? cpu->returnAddress() : 0);
        return;
    }
    freeLocked(addr);
}

void GuestHeap::freeLocked(GuestAddr addr) {
    if (redzones) checkRedzone(addr);
    auto it = live_.find(addr);
    if (it == live_.end()) {
#if defined(B32_GUEST_MAC)
        // The Mac's malloc complains about a bad free and carries on, and
        // shipped games have got away with them ever since.
        Cpu *cpu = Runtime::currentCpu();
        log("guest free of unknown pointer 0x%08x (from 0x%08x); ignored, as the Mac's malloc does", addr, cpu ? cpu->returnAddress() : 0);
        return;
#else
        fatal("guest free of unknown pointer 0x%08x", addr);
#endif
    }
    uint32_t size = it->second;
    live_.erase(it);
    if (!hostOwned_.empty()) hostOwned_.erase(addr);
    traceBlock("freed", addr, size);
    freedZone_[addr] = zoneOf(size);
    // A block comes back zeroed past what was asked for, padding to the grain included, as fresh heap memory is:
    // games read past what they asked for, counting on that (cocos2d-x's base64Decode leaves its result
    // unterminated, and SuShi takes its strlen). It is cleared when it is handed out again (allocLocked), not here,
    // and the guest's malloc leaves the part asked for as it was (allocForMalloc): as with the Mac's malloc, which
    // changes a freed block only for its own few words at the start, a program can still read what it has just
    // freed. Crayon Physics Deluxe's launcher returns the text of a std::string it has destroyed, and copies it into
    // a new string, given the same block: cleared either way, the launcher started "" in place of its game.
    // B32_HEAP_QUARANTINE=1, for chasing use-after-free: freed blocks are never
    // reused and are filled with 0xdeadbeef, so stale pointers fault or show it.
    static const bool quarantine = std::getenv("B32_HEAP_QUARANTINE") != nullptr;
    if (quarantine) {
        for (uint32_t i = 0; i + 4 <= size; i += 4) mem_.write<uint32_t>(addr + i, 0xdeadbeef);
        return;
    }
    // Jigsaw Boom returns the text of a std::string it has destroyed and copies it into another: joined with the free
    // block before it and given out for the copy, its first words were cleared as they were read.
    if (uint8_t zone = zoneOf(size); zone < 2) {
        Held before = held_[zone];
        held_[zone] = {addr, size};
        if (before.size) insertFree(before.addr, before.size);
        return;
    }
    insertFree(addr, size);
}

void GuestHeap::insertFree(GuestAddr addr, uint32_t size) {
    FreeBlocks &blocks = blocksAt(addr);
    auto next = blocks.byStart.lower_bound(addr);
    if (next != blocks.byStart.end() && addr + size == next->first) {
        size += next->second;
        blocks.bySize.erase({next->second, next->first});
        next = blocks.byStart.erase(next);
    }
    if (next != blocks.byStart.begin()) {
        auto prev = std::prev(next);
        if (prev->first + prev->second == addr) {
            blocks.bySize.erase({prev->second, prev->first});
            prev->second += size;
            blocks.bySize.insert({prev->second, prev->first});
            return;
        }
    }
    blocks.byStart.emplace(addr, size);
    blocks.bySize.insert({size, addr});
}

uint32_t GuestHeap::sizeOf(GuestAddr addr) const {
    std::lock_guard guard(lock_);
    auto it = live_.find(addr);
    return it == live_.end() ? 0 : it->second;
}

}  // namespace b32
