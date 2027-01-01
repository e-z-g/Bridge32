// QuickTime's atom containers (QTAtomContainer, Movies.h), a tree of typed data in a Handle that programs save as it is. The bytes are those of the
// QuickTime File Format's "QT atoms and atom containers", big-endian: a header of 10 zero bytes and a 16-bit lock count, then the root atom of type 'sean'.
// An atom is a 32-bit size (with the header and contents), a type, an ID, 16 zero bits, a 16-bit count of children and 32 zero bits, and then either its
// children or its data. A QTAtom is an atom's offset in the Handle, and 0 is the root.
#include "core/appkit/atoms.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/thunks/Thunks.h"

#include <algorithm>

using b32::Call;
using b32::GuestAddr;

namespace {
// MacErrors.h
constexpr int32_t kCannotFindAtom = -2101, kNotLeafAtom = -2102, kAtomsNotOfSameType = -2103, kAtomIndexInvalid = -2104, kDuplicateTypeAndID = -2105,
                  kInvalidContainer = -2107, kCannotBeLeaf = -2109, kParamErr = -50;
constexpr uint32_t kRoot = 12, kHeader = 20;

uint32_t get32(const std::vector<uint8_t> &b, uint32_t at) { return uint32_t(b[at]) << 24 | uint32_t(b[at + 1]) << 16 | uint32_t(b[at + 2]) << 8 | b[at + 3]; }
void put32(std::vector<uint8_t> &b, uint32_t at, uint32_t v) {
    for (int i = 0; i < 4; i++) b[at + i] = uint8_t(v >> (24 - 8 * i));
}
std::vector<uint8_t> atomHeader(uint32_t type, uint32_t id, uint32_t dataSize) {
    std::vector<uint8_t> b(kHeader);
    put32(b, 0, kHeader + dataSize), put32(b, 4, type), put32(b, 8, id);
    return b;
}

// A container's bytes, read from its Handle and written back after a change.
struct Tree {
    std::vector<uint8_t> b;

    explicit Tree(Call &c, GuestAddr container) {
        const GuestAddr at = container ? c.mem.read<uint32_t>(container) : 0;
        const uint32_t size = at ? b32::appkit::handleSizeOf(c, container) : 0;
        if (size < kRoot + kHeader) return;
        b.assign(c.mem.ptr<uint8_t>(at), c.mem.ptr<uint8_t>(at) + size);
        if (this->size(kRoot) < kHeader || this->size(kRoot) > size - kRoot) b.clear();
    }
    Tree() {
        b.assign(kRoot, 0);
        const auto root = atomHeader('sean', 1, 0);
        b.insert(b.end(), root.begin(), root.end());
    }
    bool good() const { return !b.empty(); }
    void store(Call &c, GuestAddr container) const {
        b32::appkit::setHandleSize(c, container, uint32_t(b.size()));
        c.mem.copyIn(c.mem.read<uint32_t>(container), b.data(), uint32_t(b.size()));
    }

    uint32_t size(uint32_t at) const { return get32(b, at); }
    uint32_t type(uint32_t at) const { return get32(b, at + 4); }
    uint32_t id(uint32_t at) const { return get32(b, at + 8); }
    uint32_t count(uint32_t at) const { return uint32_t(b[at + 14]) << 8 | b[at + 15]; }
    void setCount(uint32_t at, uint32_t n) { b[at + 14] = uint8_t(n >> 8), b[at + 15] = uint8_t(n); }

    std::vector<uint32_t> children(uint32_t parent) const {
        std::vector<uint32_t> out;
        const uint32_t end = parent + size(parent);
        uint32_t at = parent + kHeader;
        for (uint32_t left = count(parent); left && at + kHeader <= end && size(at) >= kHeader && size(at) <= end - at; left--) out.push_back(at), at += size(at);
        return out;
    }
    // The atoms from the root to the one at an offset, or nothing when no atom starts there. 0 is the root.
    std::vector<uint32_t> path(uint32_t atom) const {
        std::vector<uint32_t> out = {kRoot};
        if (!good()) return {};
        while (atom && out.back() != atom) {
            uint32_t next = 0;
            for (uint32_t child : children(out.back()))
                if (atom >= child && atom < child + size(child)) next = child;
            if (!next) return {};
            out.push_back(next);
        }
        return out;
    }
    // Replaces `length` bytes at `at`, inside the atoms of `holders`, whose sizes change with it.
    void splice(const std::vector<uint32_t> &holders, uint32_t at, uint32_t length, const std::vector<uint8_t> &with) {
        for (uint32_t h : holders) put32(b, h, size(h) + uint32_t(with.size()) - length);
        b.erase(b.begin() + at, b.begin() + at + length);
        b.insert(b.begin() + at, with.begin(), with.end());
    }
    std::vector<uint8_t> bytes(uint32_t at, uint32_t length) const { return {b.begin() + at, b.begin() + at + length}; }
    std::vector<uint8_t> contents(uint32_t atom) const { return bytes(atom + kHeader, size(atom) - kHeader); }
    void setContents(const std::vector<uint32_t> &path, const std::vector<uint8_t> &with, uint32_t children) {
        const uint32_t atom = path.back();
        setCount(atom, children);
        splice(path, atom + kHeader, size(atom) - kHeader, with);
    }

    // Adds an atom (its header and contents) among the children of the last atom of `path`. Its index counts the atoms of its type from 1, and 0 is the end.
    int32_t insert(const std::vector<uint32_t> &path, const std::vector<uint8_t> &atom, int32_t index, uint32_t *at) {
        const uint32_t parent = path.back(), type = get32(atom, 4), id = get32(atom, 8);
        const auto now = children(parent);
        if (now.empty() && size(parent) > kHeader) return kCannotBeLeaf;
        uint32_t place = parent + size(parent);
        int32_t seen = 0;
        for (uint32_t child : now) {
            if (this->type(child) != type) continue;
            if (this->id(child) == id) return kDuplicateTypeAndID;
            if (++seen == index) place = child;
        }
        if (index < 0 || index > seen + 1) return kAtomIndexInvalid;
        setCount(parent, uint32_t(now.size()) + 1);
        splice(path, place, 0, atom);
        if (at) *at = place;
        return 0;
    }
    void remove(const std::vector<uint32_t> &path) {
        const uint32_t atom = path.back(), length = size(atom);
        std::vector<uint32_t> holders(path.begin(), path.end() - 1);
        setCount(holders.back(), count(holders.back()) - 1);
        splice(holders, atom, length, {});
    }
    uint32_t freeID(uint32_t parent, uint32_t type) const {
        uint32_t id = 1;
        for (uint32_t child : children(parent))
            if (this->type(child) == type && this->id(child) >= id) id = this->id(child) + 1;
        return id;
    }
};
std::vector<uint8_t> guestBytes(Call &c, GuestAddr at, uint32_t size) {
    return at && size ? std::vector<uint8_t>(c.mem.ptr<uint8_t>(at), c.mem.ptr<uint8_t>(at) + size) : std::vector<uint8_t>(size);
}
GuestAddr newContainer(Call &c, const Tree &tree) {
    const GuestAddr handle = b32::appkit::newHandleOfSize(c, uint32_t(tree.b.size()));
    if (handle) c.mem.copyIn(c.mem.read<uint32_t>(handle), tree.b.data(), uint32_t(tree.b.size()));
    return handle;
}
}  // namespace

namespace b32::appkit {
GuestAddr newAtomContainer(Call &c) { return newContainer(c, Tree()); }
uint32_t insertAtom(Call &c, GuestAddr container, uint32_t parent, uint32_t type, uint32_t id, const std::vector<uint8_t> &data) {
    Tree tree(c, container);
    const auto path = tree.path(parent);
    uint32_t at = 0;
    if (path.empty()) return 0;
    auto atom = atomHeader(type, id, uint32_t(data.size()));
    atom.insert(atom.end(), data.begin(), data.end());
    if (tree.insert(path, atom, 0, &at)) return 0;
    tree.store(c, container);
    return at;
}
uint32_t findAtom(Call &c, GuestAddr container, uint32_t parent, uint32_t type) {
    const Tree tree(c, container);
    const auto path = tree.path(parent);
    if (!path.empty())
        for (uint32_t child : tree.children(path.back()))
            if (tree.type(child) == type) return child;
    return 0;
}
std::vector<uint8_t> atomData(Call &c, GuestAddr container, uint32_t atom) {
    const Tree tree(c, container);
    const auto path = tree.path(atom);
    return path.empty() || tree.count(path.back()) ? std::vector<uint8_t>() : tree.contents(path.back());
}
}  // namespace b32::appkit

B32_THUNK(_QTNewAtomContainer) {
    const GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(kParamErr));
    c.mem.write<uint32_t>(out, b32::appkit::newAtomContainer(c));
    c.ret(0);
}
B32_THUNK(_QTLockContainer) { c.ret(0); }  // a Handle's block stays where it is until its size changes
B32_THUNK(_QTUnlockContainer) { c.ret(0); }

// OSErr QTInsertChild(QTAtomContainer, QTAtom parent, QTAtomType, QTAtomID, short index, long size, void *data, QTAtom *new)
B32_THUNK(_QTInsertChild) {
    const GuestAddr container = c.args.ptr();
    const uint32_t parent = c.args.u32(), type = c.args.u32();
    uint32_t id = c.args.u32();
    const int32_t index = int16_t(c.args.u32());
    const uint32_t size = c.args.u32();
    const GuestAddr data = c.args.ptr(), out = c.args.ptr();
    Tree tree(c, container);
    const auto path = tree.path(parent);
    if (!tree.good()) return c.ret(uint32_t(kInvalidContainer));
    if (path.empty()) return c.ret(uint32_t(kCannotFindAtom));
    if (!id) id = tree.freeID(path.back(), type);
    auto atom = atomHeader(type, id, size);
    const auto contents = guestBytes(c, data, size);
    atom.insert(atom.end(), contents.begin(), contents.end());
    uint32_t at = 0;
    const int32_t status = tree.insert(path, atom, index, &at);
    if (!status) tree.store(c, container);
    if (!status && out) c.mem.write<uint32_t>(out, at);
    c.ret(uint32_t(status));
}
// OSErr QTInsertChildren(QTAtomContainer, QTAtom parent, QTAtomContainer children)
B32_THUNK(_QTInsertChildren) {
    const GuestAddr container = c.args.ptr();
    const uint32_t parent = c.args.u32();
    Tree tree(c, container);
    const Tree from(c, c.args.ptr());
    if (!tree.good() || !from.good()) return c.ret(uint32_t(kInvalidContainer));
    const auto path = tree.path(parent);
    if (path.empty()) return c.ret(uint32_t(kCannotFindAtom));
    for (uint32_t child : from.children(kRoot))
        if (const int32_t status = tree.insert(path, from.bytes(child, from.size(child)), 0, nullptr)) return c.ret(uint32_t(status));
    tree.store(c, container);
    c.ret(0);
}
// short QTCountChildrenOfType(QTAtomContainer, QTAtom parent, QTAtomType): every child for type 0
B32_THUNK(_QTCountChildrenOfType) {
    const Tree tree(c, c.args.ptr());
    const auto path = tree.path(c.args.u32());
    const uint32_t type = c.args.u32();
    uint32_t n = 0;
    if (!path.empty())
        for (uint32_t child : tree.children(path.back())) n += !type || tree.type(child) == type;
    c.ret(n);
}
// QTAtomType QTGetNextChildType(QTAtomContainer, QTAtom parent, QTAtomType current): the next of the children's types, each once. 0 before the first and after the last.
B32_THUNK(_QTGetNextChildType) {
    const Tree tree(c, c.args.ptr());
    const auto path = tree.path(c.args.u32());
    const uint32_t current = c.args.u32();
    std::vector<uint32_t> types;
    if (!path.empty())
        for (uint32_t child : tree.children(path.back()))
            if (std::find(types.begin(), types.end(), tree.type(child)) == types.end()) types.push_back(tree.type(child));
    auto at = current ? std::find(types.begin(), types.end(), current) : types.begin();
    if (current && at != types.end()) ++at;
    c.ret(at == types.end() ? 0 : *at);
}
// QTAtom QTFindChildByIndex(QTAtomContainer, QTAtom parent, QTAtomType, short index, QTAtomID *), QTFindChildByID(QTAtomContainer, QTAtom parent, QTAtomType,
// QTAtomID, short *index): 0 when there is none
B32_THUNK(_QTFindChildByIndex) {
    const Tree tree(c, c.args.ptr());
    const auto path = tree.path(c.args.u32());
    const uint32_t type = c.args.u32();
    int32_t index = int16_t(c.args.u32());
    const GuestAddr out = c.args.ptr();
    if (!path.empty())
        for (uint32_t child : tree.children(path.back()))
            if (tree.type(child) == type && --index == 0) {
                if (out) c.mem.write<uint32_t>(out, tree.id(child));
                return c.ret(child);
            }
    c.ret(0);
}
B32_THUNK(_QTFindChildByID) {
    const Tree tree(c, c.args.ptr());
    const auto path = tree.path(c.args.u32());
    const uint32_t type = c.args.u32(), id = c.args.u32();
    const GuestAddr out = c.args.ptr();
    int16_t index = 0;
    if (!path.empty())
        for (uint32_t child : tree.children(path.back())) {
            if (tree.type(child) != type) continue;
            index++;
            if (tree.id(child) != id) continue;
            if (out) c.mem.write<int16_t>(out, index);
            return c.ret(child);
        }
    c.ret(0);
}
// OSErr QTNextChildAnyType(QTAtomContainer, QTAtom parent, QTAtom current, QTAtom *next): the first child after 0, and 0 after the last
B32_THUNK(_QTNextChildAnyType) {
    const Tree tree(c, c.args.ptr());
    const auto path = tree.path(c.args.u32());
    const uint32_t current = c.args.u32();
    const GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    if (!tree.good()) return c.ret(uint32_t(kInvalidContainer));
    if (path.empty()) return c.ret(uint32_t(kCannotFindAtom));
    const auto children = tree.children(path.back());
    auto at = current ? std::find(children.begin(), children.end(), current) : children.begin();
    if (current && at == children.end()) return c.ret(uint32_t(kCannotFindAtom));
    if (current) ++at;
    if (out && at != children.end()) c.mem.write<uint32_t>(out, *at);
    c.ret(0);
}
// QTAtom QTGetAtomParent(QTAtomContainer, QTAtom)
B32_THUNK(_QTGetAtomParent) {
    const Tree tree(c, c.args.ptr());
    const auto path = tree.path(c.args.u32());
    c.ret(path.size() < 3 ? 0 : path[path.size() - 2]);  // a child of the root has the container, 0
}
// OSErr QTGetAtomTypeAndID(QTAtomContainer, QTAtom, QTAtomType *, QTAtomID *), QTSetAtomID(QTAtomContainer, QTAtom, QTAtomID)
B32_THUNK(_QTGetAtomTypeAndID) {
    const Tree tree(c, c.args.ptr());
    const auto path = tree.path(c.args.u32());
    const GuestAddr type = c.args.ptr(), id = c.args.ptr();
    if (path.empty()) return c.ret(uint32_t(tree.good() ? kCannotFindAtom : kInvalidContainer));
    if (type) c.mem.write<uint32_t>(type, tree.type(path.back()));
    if (id) c.mem.write<uint32_t>(id, tree.id(path.back()));
    c.ret(0);
}
B32_THUNK(_QTSetAtomID) {
    const GuestAddr container = c.args.ptr();
    Tree tree(c, container);
    const auto path = tree.path(c.args.u32());
    const uint32_t id = c.args.u32();
    if (path.size() < 2) return c.ret(uint32_t(tree.good() ? kCannotFindAtom : kInvalidContainer));
    for (uint32_t child : tree.children(path[path.size() - 2]))
        if (child != path.back() && tree.type(child) == tree.type(path.back()) && tree.id(child) == id) return c.ret(uint32_t(kDuplicateTypeAndID));
    put32(tree.b, path.back() + 8, id);
    tree.store(c, container);
    c.ret(0);
}
// OSErr QTSetAtomData(QTAtomContainer, QTAtom, long size, void *data)
B32_THUNK(_QTSetAtomData) {
    const GuestAddr container = c.args.ptr();
    Tree tree(c, container);
    const auto path = tree.path(c.args.u32());
    const uint32_t size = c.args.u32();
    const auto data = guestBytes(c, c.args.ptr(), size);
    if (path.empty()) return c.ret(uint32_t(tree.good() ? kCannotFindAtom : kInvalidContainer));
    if (path.size() < 2 || tree.count(path.back())) return c.ret(uint32_t(kNotLeafAtom));
    tree.setContents(path, data, 0);
    tree.store(c, container);
    c.ret(0);
}
// OSErr QTGetAtomDataPtr(QTAtomContainer, QTAtom, long *size, Ptr *data), QTCopyAtomDataToHandle(QTAtomContainer, QTAtom, Handle), QTCopyAtomDataToPtr(
// QTAtomContainer, QTAtom, Boolean sizeOrLessOK, long size, void *, long *actualSize)
B32_THUNK(_QTGetAtomDataPtr) {
    const GuestAddr container = c.args.ptr();
    const Tree tree(c, container);
    const auto path = tree.path(c.args.u32());
    const GuestAddr size = c.args.ptr(), data = c.args.ptr();
    if (path.empty()) return c.ret(uint32_t(tree.good() ? kCannotFindAtom : kInvalidContainer));
    if (tree.count(path.back())) return c.ret(uint32_t(kNotLeafAtom));
    if (size) c.mem.write<uint32_t>(size, tree.size(path.back()) - kHeader);
    if (data) c.mem.write<uint32_t>(data, c.mem.read<uint32_t>(container) + path.back() + kHeader);
    c.ret(0);
}
B32_THUNK(_QTCopyAtomDataToHandle) {
    const Tree tree(c, c.args.ptr());
    const auto path = tree.path(c.args.u32());
    const GuestAddr target = c.args.ptr();
    if (path.empty()) return c.ret(uint32_t(tree.good() ? kCannotFindAtom : kInvalidContainer));
    if (tree.count(path.back())) return c.ret(uint32_t(kNotLeafAtom));
    if (!target) return c.ret(uint32_t(kParamErr));
    const auto data = tree.contents(path.back());
    b32::appkit::setHandleSize(c, target, uint32_t(data.size()));
    if (!data.empty()) c.mem.copyIn(c.mem.read<uint32_t>(target), data.data(), uint32_t(data.size()));
    c.ret(0);
}
B32_THUNK(_QTCopyAtomDataToPtr) {
    const Tree tree(c, c.args.ptr());
    const auto path = tree.path(c.args.u32());
    const bool lessOK = (c.args.u32() & 0xff) != 0;
    const uint32_t size = c.args.u32();
    const GuestAddr target = c.args.ptr(), actual = c.args.ptr();
    if (path.empty()) return c.ret(uint32_t(tree.good() ? kCannotFindAtom : kInvalidContainer));
    if (tree.count(path.back())) return c.ret(uint32_t(kNotLeafAtom));
    const auto data = tree.contents(path.back());
    if (data.size() > size || (data.size() < size && !lessOK)) return c.ret(uint32_t(kParamErr));
    if (target && !data.empty()) c.mem.copyIn(target, data.data(), uint32_t(data.size()));
    if (actual) c.mem.write<uint32_t>(actual, uint32_t(data.size()));
    c.ret(0);
}
// OSErr QTCopyAtom(QTAtomContainer, QTAtom, QTAtomContainer *): the atom with its children in a new container, or all of it for 0
B32_THUNK(_QTCopyAtom) {
    const Tree tree(c, c.args.ptr());
    const auto path = tree.path(c.args.u32());
    const GuestAddr out = c.args.ptr();
    if (path.empty()) return c.ret(uint32_t(tree.good() ? kCannotFindAtom : kInvalidContainer));
    if (!out) return c.ret(uint32_t(kParamErr));
    Tree copy;
    if (path.size() == 1) copy = tree;
    else copy.insert({kRoot}, tree.bytes(path.back(), tree.size(path.back())), 0, nullptr);
    c.mem.write<uint32_t>(out, newContainer(c, copy));
    c.ret(0);
}
// OSErr QTRemoveAtom(QTAtomContainer, QTAtom), QTRemoveChildren(QTAtomContainer, QTAtom)
B32_THUNK(_QTRemoveAtom) {
    const GuestAddr container = c.args.ptr();
    Tree tree(c, container);
    const auto path = tree.path(c.args.u32());
    if (path.size() < 2) return c.ret(uint32_t(tree.good() ? kCannotFindAtom : kInvalidContainer));
    tree.remove(path);
    tree.store(c, container);
    c.ret(0);
}
B32_THUNK(_QTRemoveChildren) {
    const GuestAddr container = c.args.ptr();
    Tree tree(c, container);
    const auto path = tree.path(c.args.u32());
    if (path.empty()) return c.ret(uint32_t(tree.good() ? kCannotFindAtom : kInvalidContainer));
    if (tree.count(path.back())) tree.setContents(path, {}, 0);
    tree.store(c, container);
    c.ret(0);
}
// OSErr QTReplaceAtom(QTAtomContainer, QTAtom, QTAtomContainer replacement, QTAtom replacement): the contents, with the atom's ID as it was
B32_THUNK(_QTReplaceAtom) {
    const GuestAddr container = c.args.ptr();
    Tree tree(c, container);
    const auto path = tree.path(c.args.u32());
    const Tree from(c, c.args.ptr());
    const auto other = from.path(c.args.u32());
    if (!tree.good() || !from.good()) return c.ret(uint32_t(kInvalidContainer));
    if (path.empty() || other.empty()) return c.ret(uint32_t(kCannotFindAtom));
    if (tree.type(path.back()) != from.type(other.back())) return c.ret(uint32_t(kAtomsNotOfSameType));
    tree.setContents(path, from.contents(other.back()), from.count(other.back()));
    tree.store(c, container);
    c.ret(0);
}
// OSErr QTSwapAtoms(QTAtomContainer, QTAtom, QTAtom): their contents, with each ID and index as it was
B32_THUNK(_QTSwapAtoms) {
    const GuestAddr container = c.args.ptr();
    Tree tree(c, container);
    auto one = tree.path(c.args.u32()), two = tree.path(c.args.u32());
    if (one.size() < 2 || two.size() < 2) return c.ret(uint32_t(tree.good() ? kCannotFindAtom : kInvalidContainer));
    if (tree.type(one.back()) != tree.type(two.back())) return c.ret(uint32_t(kAtomsNotOfSameType));
    if (one.back() > two.back()) std::swap(one, two);  // the later first, so that the earlier one's offset stands
    const auto first = tree.contents(one.back()), second = tree.contents(two.back());
    const uint32_t firstCount = tree.count(one.back()), secondCount = tree.count(two.back());
    if (one.back() != two.back() && std::find(two.begin(), two.end(), one.back()) != two.end()) return c.ret(uint32_t(kParamErr));  // one inside the other
    tree.setContents(two, first, firstCount);
    tree.setContents(one, second, secondCount);
    tree.store(c, container);
    c.ret(0);
}
