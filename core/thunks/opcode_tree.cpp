// The box tree builder of OPCODE (Pierre Terdiman's collision library, part of PhysX 2), served natively.
//
// Unity 3 and 4 have PhysX linked in. When a program moves an object that PhysX counts as fixed, PhysX sorts every
// fixed box of the world into a new tree at the next physics step. Slender does so 50 times a second, in its menu too,
// with three or four virtual calls for each box at each level of the tree: 0.6 s of every second under emulation.
//
// Runtime::load gives the program's code to installOpcodeTree. It looks for AABBTreeNode::_BuildHierarchy, compares it
// and the functions it calls with those of Slender (FNV-1a over the bytes, without the fields that hold addresses:
// tools/bridge32/opcode_sigs.py in the workbench prints the table), and points the one call from AABBTree::Build here.
// The program's functions stay as they are. A builder of another kind, or with other settings, runs through them.
//
// B32_NO_NATIVE_TREE=1 leaves the program's call alone. B32_CHECK_TREE=1 builds each tree both ways and compares them.

#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/loader/MachO.h"

#include <atomic>
#include <cstdlib>
#include <cstring>
#include <initializer_list>
#include <vector>

// The sums must round after each operation as SSE's do, so no fused multiply and add.
#pragma clang fp contract(off)

namespace b32 {

namespace {

// A function's size, the offsets of its 32-bit address fields, and the hash of the rest.
struct Signature {
    uint32_t size;
    std::initializer_list<uint32_t> holes;
    uint64_t hash;
};
const Signature kHierarchy{0x1a4, {0x1d, 0x158}, 0xa6987b8a4fbd34c0};
const Signature kSubdivide{0x5f8,
                           {0x6b,  0xa0,  0x149, 0x15b, 0x221, 0x22d, 0x26d, 0x2a6, 0x2c8, 0x2ee,
                            0x300, 0x31f, 0x345, 0x357, 0x35f, 0x37b, 0x3a0, 0x3f4, 0x42c, 0x497,
                            0x4b8, 0x4fa, 0x504, 0x514, 0x522, 0x52c, 0x53c, 0x55b, 0x57c},
                           0x538210bda2182f25};
const Signature kSplit{0xb0, {}, 0x4c693599c1f0ae05};
const Signature kGlobalBox{0x97, {0x80}, 0x5c5fac8fc8afb4a2};
const Signature kGrow{0x62, {}, 0xa78446abe5e5377c};
const Signature kBoxJump{0x21, {0x1d}, 0x854ae71ca3497dfd};  // GetSplittingValue(s) of one box: the same but for the jump
const Signature kCenter{0x54, {0x26}, 0x419a0a27d01b0062};
const Signature kCenterAxis{0x2f, {0x21}, 0xd97985d919546c22};
const Signature kSplitValue{0x15, {0x11}, 0x2c00b0a1b603ce60};
const Signature kValidate{0x14, {}, 0x0cfc1d2a06725af9};

bool mapped(GuestMemory &mem, GuestAddr at, uint32_t size) {
    return at && uint64_t(at) + size < GuestMemory::kSize && mem.isMapped(at) && mem.isMapped(at + size - 1);
}

bool same(GuestMemory &mem, GuestAddr at, const Signature &s) {
    if (!mapped(mem, at, s.size)) return false;
    const uint8_t *b = mem.ptr<uint8_t>(at);
    uint64_t h = 0xcbf29ce484222325;
    auto hole = s.holes.begin();
    for (uint32_t i = 0; i < s.size;) {
        if (hole != s.holes.end() && *hole == i) {
            i += 4;
            ++hole;
            continue;
        }
        h = (h ^ b[i++]) * 0x100000001b3;
    }
    return h == s.hash;
}

// Where the call or jump whose 32-bit field is at `field` goes.
GuestAddr target(GuestMemory &mem, GuestAddr field) { return field + 4 + mem.read<uint32_t>(field); }

bool constantIs(GuestMemory &mem, GuestAddr at, float value) { return mapped(mem, at, 4) && mem.read<float>(at) == value; }

std::atomic<GuestAddr> hierarchy{0};    // the program's _BuildHierarchy
std::atomic<GuestAddr> boxBuilder{0};   // the vtable of AABBTreeOfAABBsBuilder, once one has been compared

// AABBTreeOfAABBsBuilder's functions: ComputeGlobalBox (+ 8), GetSplittingValue of a box (+ 0xc), GetSplittingValues
// (+ 0x10), GetSplittingValue of a node (+ 0x14), ValidateSubdivision (+ 0x18).
bool isBoxBuilder(GuestMemory &mem, GuestAddr vtable) {
    if (vtable == boxBuilder.load(std::memory_order_relaxed)) return true;
    if (!mapped(mem, vtable, 0x1c)) return false;
    auto fn = [&](uint32_t offset) { return mem.read<uint32_t>(vtable + offset); };
    auto centerAxis = [&](GuestAddr at) {
        return same(mem, at, kCenterAxis) && constantIs(mem, at + 0x11 + mem.read<uint32_t>(at + 0x21), 0.5f);
    };
    if (!same(mem, fn(8), kGlobalBox) || !same(mem, target(mem, fn(8) + 0x80), kGrow)) return false;
    if (!same(mem, fn(0xc), kBoxJump) || !centerAxis(target(mem, fn(0xc) + 0x1d))) return false;
    if (!same(mem, fn(0x10), kBoxJump)) return false;
    GuestAddr center = target(mem, fn(0x10) + 0x1d);
    if (!same(mem, center, kCenter) || !constantIs(mem, center + 0xf + mem.read<uint32_t>(center + 0x26), 0.5f)) return false;
    if (!same(mem, fn(0x14), kSplitValue) || !centerAxis(target(mem, fn(0x14) + 0x11))) return false;
    if (!same(mem, fn(0x18), kValidate)) return false;
    boxBuilder.store(vtable, std::memory_order_relaxed);
    return true;
}

struct Box {
    float low[3], high[3];
    float center(int axis) const { return (high[axis] + low[axis]) * 0.5f; }
};
struct Node {
    uint32_t vtable;
    Box box;
    uint32_t children;  // the first of two, with bit 0 set when they come from the builder's pool
    uint32_t parent;
    uint32_t boxes;  // indices of the boxes below this node
    uint32_t count;
};
static_assert(sizeof(Node) == 0x2c);
struct Builder {
    uint32_t vtable;
    uint32_t limit;  // a node with no more boxes than this is a leaf
    uint32_t rules;  // 2: the axis on which the boxes' centers vary most; 0x20 has no part here
    float unread;
    int32_t splitAxis;  // -1, or an axis along which nodes are cut
    float inflate;
    uint32_t boxCount;
    uint32_t pool;
    Box all;
    uint8_t first;
    uint8_t pad[3];
    uint32_t total;    // the sum of the nodes' counts
    uint32_t nodes;    // nodes made
    uint32_t invalid;  // nodes cut in the middle, as no axis separated their boxes
    uint32_t array;    // the boxes
};
static_assert(sizeof(Builder) == 0x4c);

struct Build {
    GuestMemory &mem;
    Builder &b;
    const Box *boxes;
    uint32_t *visits;

    // The conversion the program makes of an unsigned count.
    static float asFloat(uint32_t n) { return float(int32_t(n >> 16)) * 65536.0f + float(int32_t(n & 0xffff)); }

    void node(GuestAddr at) {
        Node &n = *mem.ptr<Node>(at);
        ++*visits;
        uint32_t *index = mem.ptr<uint32_t>(n.boxes), count = n.count;
        if (n.boxes && count) {
            Box box = boxes[index[0]];
            for (uint32_t i = 1; i < count; i++) {
                const Box &o = boxes[index[i]];
                // minss and maxss: the second operand unless the first is strictly less (more)
                for (int k = 0; k < 3; k++) {
                    box.low[k] = box.low[k] < o.low[k] ? box.low[k] : o.low[k];
                    box.high[k] = box.high[k] > o.high[k] ? box.high[k] : o.high[k];
                }
            }
            n.box = box;
        }
        uint32_t inflateBits;
        std::memcpy(&inflateBits, &b.inflate, 4);
        if (inflateBits)
            for (int k = 0; k < 3; k++) {
                n.box.low[k] -= b.inflate;
                n.box.high[k] += b.inflate;
            }
        if (count != 1 && b.limit < count) cut(n, index, count);
        if (GuestAddr low = n.children & ~1u) {
            GuestAddr high = low + sizeof(Node);
            mem.ptr<Node>(low)->parent = at;
            mem.ptr<Node>(high)->parent = at;
            node(low);
            node(high);
        }
        b.total += count;
    }

    void cut(Node &n, uint32_t *index, uint32_t count) {
        float mean[3] = {}, spread[3] = {};
        for (uint32_t i = 0; i < count; i++)
            for (int k = 0; k < 3; k++) mean[k] += boxes[index[i]].center(k);
        float scale = 1.0f / asFloat(count);
        for (float &m : mean) m *= scale;
        for (uint32_t i = 0; i < count; i++)
            for (int k = 0; k < 3; k++) {
                float d = boxes[index[i]].center(k) - mean[k];
                spread[k] += d * d;
            }
        scale = 1.0f / asFloat(count - 1);
        for (float &s : spread) s *= scale;
        int axis = spread[1] > spread[0] ? 1 : 0;
        if (spread[2] > spread[axis]) axis = 2;

        // The boxes whose centers are past the middle of the node's box go first.
        float middle = n.box.center(axis);
        uint32_t first = 0;
        for (uint32_t i = 0; i < count; i++)
            if (boxes[index[i]].center(axis) > middle) std::swap(index[i], index[first++]);
        if (first == 0 || first == count) {
            b.invalid++;
            first = count >> 1;
        }

        GuestAddr low = b.pool + b.nodes * uint32_t(sizeof(Node));
        n.children = low | 1;
        b.nodes += 2;
        Node *child = mem.ptr<Node>(low);
        child[0].count = first;
        child[0].boxes = n.boxes;
        child[1].boxes = n.boxes + first * 4;
        child[1].count = count - first;
    }
};

// Everything a build writes, for B32_CHECK_TREE.
struct Snapshot {
    std::vector<uint8_t> nodes, index, builder;
    uint32_t visits;
};

}  // namespace

// Called with the program's __text once it is in memory. Returns at once for a program without the builder.
void installOpcodeTree(GuestMemory &mem, const Section &text, GuestAddr stub) {
    if (const char *off = getenv("B32_NO_NATIVE_TREE"); off && *off && *off != '0') return;
    static const uint8_t head[] = {0x55, 0x89, 0xe5, 0x57, 0x56, 0x53, 0xe8, 0x00, 0x00, 0x00, 0x00, 0x5b, 0x83, 0xec, 0x3c,
                                   0x8b, 0x75, 0x08, 0x8b, 0x7d, 0x0c, 0x8b, 0x4d, 0x08, 0x83, 0xc6, 0x04, 0xff, 0x83};
    if (text.size < 0x1000) return;
    const uint8_t *code = mem.ptr<uint8_t>(text.addr);
    const void *found = memmem(code, text.size - 0x800, head, sizeof head);
    if (!found) return;
    GuestAddr at = text.addr + GuestAddr(static_cast<const uint8_t *>(found) - code);
    GuestAddr subdivide = target(mem, at + 0x158);
    if (!same(mem, at, kHierarchy) || !same(mem, subdivide, kSubdivide) || !same(mem, target(mem, subdivide + 0xa0), kSplit) ||
        !constantIs(mem, subdivide + 0x14 + mem.read<uint32_t>(subdivide + 0x149), 65536.0f) ||
        !constantIs(mem, subdivide + 0x14 + mem.read<uint32_t>(subdivide + 0x15b), 1.0f)) {
        log("OPCODE's tree builder at 0x%08x is another build, left as it is", at);
        return;
    }
    GuestAddr call = 0;
    for (GuestAddr p = at + kHierarchy.size; p < at + 0x500; p++)
        if (mem.read<uint8_t>(p) == 0xE8 && target(mem, p + 1) == at) {
            if (call) return;  // one call is expected, from AABBTree::Build
            call = p;
        }
    if (!call) return;
    hierarchy.store(at, std::memory_order_release);
    mem.write<uint32_t>(call + 1, stub - (call + 5));
    log("OPCODE's tree builder at 0x%08x runs natively (called from 0x%08x)", at, call);
}

}  // namespace b32

using namespace b32;

// void AABBTreeNode::_BuildHierarchy(AABBTreeBuilder *), called for the root.
B32_THUNK(___b32_opcode_build_hierarchy) {
    GuestAddr root = c.args.ptr(), builder = c.args.ptr();
    GuestAddr original = hierarchy.load(std::memory_order_acquire);
    Builder &b = *c.mem.ptr<Builder>(builder);
    // The rules' low bits choose how to cut, tried in the order 1, 2, 8, 4, 0x10. Only 2 is here.
    if (!isBoxBuilder(c.mem, b.vtable) || (b.rules & 3) != 2 || b.splitAxis != -1 || !b.pool || (b.pool & 1) || !b.array) {
        static std::atomic<bool> logged{false};
        if (!logged.exchange(true))
            log("OPCODE's tree builder: vtable 0x%x, rules 0x%x, axis %d, left to the program", b.vtable, b.rules, b.splitAxis);
        c.cpu.call(original, {root, builder});
        return;
    }
    uint32_t *visits = c.mem.ptr<uint32_t>(original + 0xb + c.mem.read<uint32_t>(original + 0x1d));
    Build build{c.mem, b, c.mem.ptr<Box>(b.array), visits};
    static const bool check = [] { const char *e = getenv("B32_CHECK_TREE"); return e && *e && *e != '0'; }();
    if (!check) {
        build.node(root);
        return;
    }
    const Node top = *c.mem.ptr<Node>(root);
    uint8_t *nodes = c.mem.ptr<uint8_t>(b.pool), *index = c.mem.ptr<uint8_t>(top.boxes);
    auto save = [&](Snapshot &s) {
        s.nodes.assign(nodes, nodes + (2 * top.count - 1) * sizeof(Node));
        s.index.assign(index, index + top.count * 4);
        s.builder.assign(reinterpret_cast<uint8_t *>(&b), reinterpret_cast<uint8_t *>(&b) + sizeof b);
        s.visits = *visits;
    };
    Snapshot before, native, program;
    save(before);
    build.node(root);
    save(native);
    std::memcpy(nodes, before.nodes.data(), before.nodes.size());
    std::memcpy(index, before.index.data(), before.index.size());
    std::memcpy(&b, before.builder.data(), before.builder.size());
    *visits = before.visits;
    c.cpu.call(original, {root, builder});
    save(program);
    bool equal = native.nodes == program.nodes && native.index == program.index && native.builder == program.builder &&
                 native.visits == program.visits;
    static std::atomic<uint32_t> builds{0}, wrong{0};
    uint32_t n = ++builds;
    if (!equal) ++wrong;
    if (!equal ? wrong < 10 : n == 1 || n % 100 == 0)
        log("OPCODE's tree: build %u of %u boxes, %u nodes, %s; %u differed so far", n, top.count, b.nodes,
            equal ? "the same both ways" : "DIFFERENT", wrong.load());
}
