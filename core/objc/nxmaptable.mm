// The Objective-C runtime's old map tables (objc/maptable.h: NXCreateMapTable, NXMapGet, NXMapInsert...),
// which Mac frameworks of the Tiger era use as their dictionaries of plain pointers: Xcode 2's do.
//
// A table is the guest's NXMapTable record, { prototype, count, nbBucketsMinusOne, buckets }, kept here
// by its address, with its count kept current for code that reads it. A prototype is { hash, isEqual,
// free, style } and comes by value; the runtime's own (NXPtrValueMapPrototype, NXStrValueMapPrototype)
// hold stubs this file knows and runs on the host, and any other's functions are the guest's, called with
// the table first as the runtime calls them.

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/cpu/Cpu.h"
#include "core/thunks/Thunks.h"

#include <algorithm>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace {

enum class Builtin { None, PtrHash, PtrEqual, StrHash, StrEqual, NoFree };
const std::pair<const char *, Builtin> kBuiltins[] = {
    {"_b32_NXPtrHash", Builtin::PtrHash}, {"_b32_NXPtrIsEqual", Builtin::PtrEqual},
    {"_b32_NXStrHash", Builtin::StrHash}, {"_b32_NXStrIsEqual", Builtin::StrEqual},
    {"_b32_NXNoEffectFree", Builtin::NoFree},
};
Builtin builtinOf(Runtime &rt, GuestAddr fn) {
    if (!fn) return Builtin::None;
    static std::once_flag once;
    static std::unordered_map<GuestAddr, Builtin> byAddr;
    std::call_once(once, [&] {
        for (auto &[name, which] : kBuiltins) byAddr[rt.thunks().stubFor(name)] = which;
    });
    auto it = byAddr.find(fn);
    return it == byAddr.end() ? Builtin::None : it->second;
}
GuestAddr stub(Runtime &rt, Builtin b) {
    for (auto &[name, which] : kBuiltins)
        if (which == b) return rt.thunks().stubFor(name);
    return 0;
}

// The runtime's string hash: each byte folded into the word.
uint32_t strHash(GuestMemory &mem, GuestAddr s) {
    uint32_t hash = 0;
    if (!s) return 0;
    for (GuestAddr p = s;; p++) {
        uint8_t ch = mem.read<uint8_t>(p);
        if (!ch) break;
        hash = (hash << 7) + (hash >> 25) + ch;
    }
    return hash;
}

struct Entry {
    GuestAddr key, value;
    uint32_t hash;
};

struct Table {
    GuestAddr self = 0;
    GuestAddr hashFn = 0, equalFn = 0, freeFn = 0;
    Builtin hash = Builtin::None, equal = Builtin::None, free = Builtin::None;
    std::vector<Entry> entries;
    std::unordered_multimap<uint32_t, size_t> byHash;  // hash -> index in entries
};

std::recursive_mutex tablesLock;
std::unordered_map<GuestAddr, Table *> tables;

Table *tableAt(GuestAddr addr) {
    std::lock_guard guard(tablesLock);
    auto it = tables.find(addr);
    return it == tables.end() ? nullptr : it->second;
}

uint32_t hashOf(Runtime &rt, Table &t, GuestAddr key) {
    switch (t.hash) {
    case Builtin::PtrHash: return key >> 2;
    case Builtin::StrHash: return strHash(rt.mem(), key);
    default: return t.hashFn ? uint32_t(Runtime::threadCpu().call(t.hashFn, {t.self, key})) : key;
    }
}
bool equal(Runtime &rt, Table &t, GuestAddr a, GuestAddr b) {
    switch (t.equal) {
    case Builtin::PtrEqual: return a == b;
    case Builtin::StrEqual: {
        if (a == b) return true;
        if (!a || !b) return false;
        for (uint32_t i = 0;; i++) {
            uint8_t x = rt.mem().read<uint8_t>(a + i), y = rt.mem().read<uint8_t>(b + i);
            if (x != y) return false;
            if (!x) return true;
        }
    }
    default: return t.equalFn ? (Runtime::threadCpu().call(t.equalFn, {t.self, a, b}) & 0xff) != 0 : a == b;
    }
}
void freeEntry(Table &t, const Entry &e) {
    if (t.free == Builtin::NoFree || !t.freeFn) return;
    Runtime::threadCpu().call(t.freeFn, {t.self, e.key, e.value});
}

// The entry with this key, or -1.
long find(Runtime &rt, Table &t, GuestAddr key, uint32_t hash) {
    auto [first, last] = t.byHash.equal_range(hash);
    for (auto it = first; it != last; ++it)
        if (equal(rt, t, t.entries[it->second].key, key)) return long(it->second);
    return -1;
}
void eraseAt(Table &t, size_t index) {
    auto unindex = [&](size_t i) {
        auto [first, last] = t.byHash.equal_range(t.entries[i].hash);
        for (auto it = first; it != last; ++it)
            if (it->second == i) {
                t.byHash.erase(it);
                return;
            }
    };
    unindex(index);
    size_t last = t.entries.size() - 1;
    if (index != last) {
        unindex(last);
        t.entries[index] = t.entries[last];
        t.byHash.emplace(t.entries[index].hash, index);
    }
    t.entries.pop_back();
}
void writeCount(Runtime &rt, Table &t) { rt.mem().write<uint32_t>(t.self + 4, uint32_t(t.entries.size())); }

// NXMapTable *NXCreateMapTable[FromZone](NXMapTablePrototype prototype, unsigned capacity[, void *zone])
GuestAddr createTable(Call &c) {
    auto *t = new Table;
    t->hashFn = c.args.ptr();
    t->equalFn = c.args.ptr();
    t->freeFn = c.args.ptr();
    uint32_t style = c.args.u32();
    t->hash = builtinOf(c.rt, t->hashFn);
    t->equal = builtinOf(c.rt, t->equalFn);
    t->free = builtinOf(c.rt, t->freeFn);
    GuestAddr prototype = c.heap.calloc(1, 16), self = c.heap.calloc(1, 16);
    const uint32_t words[4] = {t->hashFn, t->equalFn, t->freeFn, style};
    for (uint32_t i = 0; i < 4; i++) c.mem.write<uint32_t>(prototype + i * 4, words[i]);
    c.mem.write<uint32_t>(self, prototype);
    t->self = self;
    std::lock_guard guard(tablesLock);
    tables[self] = t;
    return self;
}

}  // namespace

// --- the runtime's prototypes and their functions --------------------------------------------------

B32_THUNK(_b32_NXPtrHash) {
    c.args.ptr();
    c.ret(c.args.ptr() >> 2);
}
B32_THUNK(_b32_NXPtrIsEqual) {
    c.args.ptr();
    GuestAddr a = c.args.ptr();
    c.ret(a == c.args.ptr());
}
B32_THUNK(_b32_NXStrHash) {
    c.args.ptr();
    c.ret(strHash(c.mem, c.args.ptr()));
}
B32_THUNK(_b32_NXStrIsEqual) {
    c.args.ptr();
    GuestAddr a = c.args.ptr(), b = c.args.ptr();
    Table scratch;
    scratch.equal = Builtin::StrEqual;
    c.ret(equal(c.rt, scratch, a, b));
}
B32_THUNK(_b32_NXNoEffectFree) {}

// NXMapTablePrototype: { hash, isEqual, free, style }
B32_DATA(_NXPtrValueMapPrototype, 16) {
    const uint32_t words[4] = {stub(rt, Builtin::PtrHash), stub(rt, Builtin::PtrEqual), stub(rt, Builtin::NoFree), 0};
    for (uint32_t i = 0; i < 4; i++) rt.mem().write<uint32_t>(addr + i * 4, words[i]);
}
B32_DATA(_NXStrValueMapPrototype, 16) {
    const uint32_t words[4] = {stub(rt, Builtin::StrHash), stub(rt, Builtin::StrEqual), stub(rt, Builtin::NoFree), 0};
    for (uint32_t i = 0; i < 4; i++) rt.mem().write<uint32_t>(addr + i * 4, words[i]);
}

// --- the tables ----------------------------------------------------------------------------------

B32_THUNK(_NXCreateMapTable) {
    GuestAddr table = createTable(c);
    c.args.u32();  // capacity
    c.ret(table);
}
B32_THUNK(_NXCreateMapTableFromZone) {
    GuestAddr table = createTable(c);
    c.args.u32();  // capacity
    c.args.ptr();  // zone
    c.ret(table);
}

// void NXFreeMapTable(NXMapTable *): the prototype's free runs on each pair first.
B32_THUNK(_NXFreeMapTable) {
    GuestAddr self = c.args.ptr();
    Table *t;
    {
        std::lock_guard guard(tablesLock);
        auto it = tables.find(self);
        if (it == tables.end()) return;
        t = it->second;
        tables.erase(it);
    }
    for (const Entry &e : t->entries) freeEntry(*t, e);
    c.heap.free(c.mem.read<uint32_t>(self));
    c.heap.free(self);
    delete t;
}

// void NXResetMapTable(NXMapTable *)
B32_THUNK(_NXResetMapTable) {
    Table *t = tableAt(c.args.ptr());
    if (!t) return;
    for (const Entry &e : t->entries) freeEntry(*t, e);
    t->entries.clear();
    t->byHash.clear();
    writeCount(c.rt, *t);
}

// unsigned NXCountMapTable(NXMapTable *)
B32_THUNK(_NXCountMapTable) {
    Table *t = tableAt(c.args.ptr());
    c.ret(t ? uint32_t(t->entries.size()) : 0);
}

// void *NXMapGet(NXMapTable *, const void *key)
B32_THUNK(_NXMapGet) {
    Table *t = tableAt(c.args.ptr());
    GuestAddr key = c.args.ptr();
    if (!t) return c.ret(0);
    long i = find(c.rt, *t, key, hashOf(c.rt, *t, key));
    c.ret(i < 0 ? 0 : t->entries[size_t(i)].value);
}

// void *NXMapMember(NXMapTable *, const void *key, void **value): the key as stored, or NX_MAPNOTAKEY (-1).
B32_THUNK(_NXMapMember) {
    Table *t = tableAt(c.args.ptr());
    GuestAddr key = c.args.ptr(), valueOut = c.args.ptr();
    long i = t ? find(c.rt, *t, key, hashOf(c.rt, *t, key)) : -1;
    if (i < 0) {
        if (valueOut) c.mem.write<uint32_t>(valueOut, 0);
        return c.ret(0xFFFFFFFFu);
    }
    if (valueOut) c.mem.write<uint32_t>(valueOut, t->entries[size_t(i)].value);
    c.ret(t->entries[size_t(i)].key);
}

// void *NXMapInsert(NXMapTable *, const void *key, const void *value): the value it replaces (the key
// stored first is kept), or NULL.
B32_THUNK(_NXMapInsert) {
    Table *t = tableAt(c.args.ptr());
    GuestAddr key = c.args.ptr(), value = c.args.ptr();
    if (!t) return c.ret(0);
    uint32_t hash = hashOf(c.rt, *t, key);
    if (long i = find(c.rt, *t, key, hash); i >= 0) {
        GuestAddr old = t->entries[size_t(i)].value;
        t->entries[size_t(i)].value = value;
        return c.ret(old);
    }
    t->byHash.emplace(hash, t->entries.size());
    t->entries.push_back({key, value, hash});
    writeCount(c.rt, *t);
    c.ret(0);
}

// void *NXMapRemove(NXMapTable *, const void *key): the value it held, or NULL.
B32_THUNK(_NXMapRemove) {
    Table *t = tableAt(c.args.ptr());
    GuestAddr key = c.args.ptr();
    if (!t) return c.ret(0);
    long i = find(c.rt, *t, key, hashOf(c.rt, *t, key));
    if (i < 0) return c.ret(0);
    GuestAddr value = t->entries[size_t(i)].value;
    eraseAt(*t, size_t(i));
    writeCount(c.rt, *t);
    c.ret(value);
}

// NXMapState NXInitMapState(NXMapTable *): { int index }, returned in a register. Iteration runs from the
// last entry down, as the runtime's ran from its last bucket.
B32_THUNK(_NXInitMapState) {
    Table *t = tableAt(c.args.ptr());
    c.ret(t ? uint32_t(t->entries.size()) : 0);
}

// int NXNextMapState(NXMapTable *, NXMapState *, const void **key, const void **value)
B32_THUNK(_NXNextMapState) {
    Table *t = tableAt(c.args.ptr());
    GuestAddr state = c.args.ptr(), keyOut = c.args.ptr(), valueOut = c.args.ptr();
    int32_t index = c.mem.read<int32_t>(state);
    if (!t || index <= 0) return c.ret(0);
    index = std::min<int32_t>(index, int32_t(t->entries.size())) - 1;
    c.mem.write<int32_t>(state, index);
    if (index < 0) return c.ret(0);
    const Entry &e = t->entries[size_t(index)];
    if (keyOut) c.mem.write<uint32_t>(keyOut, e.key);
    if (valueOut) c.mem.write<uint32_t>(valueOut, e.value);
    c.ret(1);
}
