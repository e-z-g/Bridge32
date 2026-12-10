// PEF containers: see Pef.h. Every field is big-endian, as in the guest's memory.
#include "core/loader/Pef.h"

#include "core/Log.h"

#include <cstring>
#include <fstream>
#include <iterator>

namespace b32 {

namespace {

// Read whole in one go: through istreambuf_iterator, a byte at a time, Subway Scramble's 2.2 MB DPLib took a second.
std::vector<uint8_t> readFile(const std::string &path) {
    std::ifstream in(path, std::ios::binary | std::ios::ate);
    if (!in) fatal("cannot open %s", path.c_str());
    std::vector<uint8_t> bytes(size_t(in.tellg()));
    in.seekg(0);
    in.read(reinterpret_cast<char *>(bytes.data()), std::streamsize(bytes.size()));
    return bytes;
}

struct Reader {
    const std::vector<uint8_t> &d;
    uint32_t u32(size_t at) const {
        if (at + 4 > d.size()) fatal("PEF read past the end at 0x%zx", at);
        return uint32_t(d[at]) << 24 | uint32_t(d[at + 1]) << 16 | uint32_t(d[at + 2]) << 8 | d[at + 3];
    }
    uint16_t u16(size_t at) const {
        if (at + 2 > d.size()) fatal("PEF read past the end at 0x%zx", at);
        return uint16_t(d[at] << 8 | d[at + 1]);
    }
    std::string cstr(size_t at) const {
        std::string s;
        while (at < d.size() && d[at]) s += char(d[at++]);
        return s;
    }
};

// Container header (40 bytes) and section headers (28 bytes each, from offset 40).
constexpr size_t kSectionHeaders = 40, kSectionHeaderSize = 28;
enum SectionKind { kCode = 0, kUnpackedData = 1, kPatternData = 2, kConstant = 3, kLoader = 4, kExecutableData = 6 };

struct SectionHeader {
    uint32_t totalLength, unpackedLength, containerLength, containerOffset;
    uint8_t kind, alignment;
};

SectionHeader section(const Reader &r, int i) {
    size_t at = kSectionHeaders + size_t(i) * kSectionHeaderSize;
    SectionHeader s;
    s.totalLength = r.u32(at + 8);
    s.unpackedLength = r.u32(at + 12);
    s.containerLength = r.u32(at + 16);
    s.containerOffset = r.u32(at + 20);
    s.kind = r.d[at + 24];
    s.alignment = r.d[at + 26];
    return s;
}

size_t loaderSection(const Reader &r) {
    int count = r.u16(32);
    for (int i = 0; i < count; i++) {
        SectionHeader s = section(r, i);
        if (s.kind == kLoader) return s.containerOffset;
    }
    fatal("PEF container without a loader section");
}

// A pattern-initialized data section's opcodes (Mac OS Runtime Architectures, "Pattern-Initialized Data"):
// zero fill, block copy, repeated block, interleaved repeated blocks with a common part and with zeros.
std::vector<uint8_t> expandPattern(const uint8_t *p, const uint8_t *end) {
    std::vector<uint8_t> out;
    auto count = [&]() {
        uint32_t v = 0;
        while (p < end) {
            uint8_t c = *p++;
            v = v << 7 | (c & 0x7F);
            if (!(c & 0x80)) break;
        }
        return v;
    };
    while (p < end) {
        uint8_t b = *p++;
        int op = b >> 5;
        uint32_t n = b & 0x1F;
        if (n == 0) n = count();
        switch (op) {
        case 0: out.insert(out.end(), n, 0); break;  // zero fill
        case 1: out.insert(out.end(), p, p + n); p += n; break;  // block copy
        case 2: {  // repeated block
            uint32_t reps = count() + 1;
            for (uint32_t i = 0; i < reps; i++) out.insert(out.end(), p, p + n);
            p += n;
            break;
        }
        case 3: case 4: {  // interleave: a common part (op 3) or zeros (op 4) around custom parts
            uint32_t custom = count(), reps = count();
            const uint8_t *common = p;
            if (op == 3) p += n;
            for (uint32_t i = 0; i < reps; i++) {
                if (op == 3) out.insert(out.end(), common, common + n);
                else out.insert(out.end(), n, 0);
                out.insert(out.end(), p, p + custom);
                p += custom;
            }
            if (op == 3) out.insert(out.end(), common, common + n);
            else out.insert(out.end(), n, 0);
            break;
        }
        default: fatal("unknown PEF pattern opcode %d", op);
        }
    }
    return out;
}

// The relocation program of one section (Mac OS Runtime Architectures, "Relocations"): 16-bit instructions that
// add a section's or an import's address to words of the section.
struct Relocator {
    GuestMemory &mem;
    const std::vector<GuestAddr> &sections;
    const std::vector<GuestAddr> &imports;
    GuestAddr sectionBase;
    GuestAddr address;
    GuestAddr sectionC, sectionD;
    uint32_t importIndex = 0;

    void add(GuestAddr value) {
        mem.write<uint32_t>(address, mem.read<uint32_t>(address) + value);
        address += 4;
    }
    GuestAddr importAt(uint32_t index) const {
        if (index >= imports.size()) fatal("PEF relocation of import %u of %zu", index, imports.size());
        return imports[index];
    }
    GuestAddr sectionAt(uint32_t index) const {
        if (index >= sections.size()) fatal("PEF relocation by section %u of %zu", index, sections.size());
        return sections[index];
    }

    void run(const uint16_t *ins, size_t count) {
        for (size_t i = 0; i < count;) {
            uint16_t w = ins[i++];
            auto next = [&]() -> uint32_t {
                if (i >= count) fatal("PEF relocation instruction cut short");
                return ins[i++];
            };
            if (w >> 14 == 0) {  // RelocBySectDWithSkip
                address += 4 * ((w >> 6) & 0xFF);
                for (int k = 0; k < (w & 0x3F); k++) add(sectionD);
            } else if (w >> 13 == 2) {  // RelocRun group
                uint32_t run = (w & 0x1FF) + 1;
                switch ((w >> 9) & 0xF) {
                case 0: for (uint32_t k = 0; k < run; k++) add(sectionC); break;  // RelocBySectC
                case 1: for (uint32_t k = 0; k < run; k++) add(sectionD); break;  // RelocBySectD
                case 2: for (uint32_t k = 0; k < run; k++) { add(sectionC); add(sectionD); address += 4; } break;  // TVector12
                case 3: for (uint32_t k = 0; k < run; k++) { add(sectionC); add(sectionD); } break;  // TVector8
                case 4: for (uint32_t k = 0; k < run; k++) { add(sectionD); address += 4; } break;  // VTable8
                case 5: for (uint32_t k = 0; k < run; k++) add(importAt(importIndex++)); break;  // ImportRun
                default: fatal("unknown PEF relocation run 0x%04x", w);
                }
            } else if (w >> 13 == 3) {  // RelocSmIndex group
                uint32_t index = w & 0x1FF;
                switch ((w >> 9) & 0xF) {
                case 0: add(importAt(index)); importIndex = index + 1; break;  // RelocSmByImport
                case 1: sectionC = sectionAt(index); break;
                case 2: sectionD = sectionAt(index); break;
                case 3: add(sectionAt(index)); break;  // RelocSmBySection
                default: fatal("unknown PEF relocation 0x%04x", w);
                }
            } else if (w >> 12 == 8) {  // RelocIncrPosition
                address += (w & 0xFFF) + 1;
            } else if (w >> 12 == 9) {  // RelocSmRepeat: the preceding instructions, again
                size_t block = ((w >> 8) & 0xF) + 1, reps = (w & 0xFF) + 1;
                if (block > i - 1) fatal("PEF relocation repeat before its block");
                for (size_t k = 0; k < reps; k++) run(ins + (i - 1 - block), block);
            } else if (w >> 10 == 0x28) {  // RelocSetPosition
                address = sectionBase + ((uint32_t(w & 0x3FF) << 16) | next());
            } else if (w >> 10 == 0x29) {  // RelocLgByImport
                uint32_t index = (uint32_t(w & 0x3FF) << 16) | next();
                add(importAt(index));
                importIndex = index + 1;
            } else if (w >> 10 == 0x2C) {  // RelocLgRepeat
                size_t block = ((w >> 6) & 0xF) + 1, reps = (size_t(w & 0x3F) << 16) | next();
                if (block > i - 2) fatal("PEF relocation repeat before its block");
                for (size_t k = 0; k < reps; k++) run(ins + (i - 2 - block), block);
            } else if (w >> 10 == 0x2D) {  // RelocLgSetOrBySection
                uint32_t index = (uint32_t(w & 0x3F) << 16) | next();
                switch ((w >> 6) & 0xF) {
                case 0: add(sectionAt(index)); break;
                case 1: sectionC = sectionAt(index); break;
                case 2: sectionD = sectionAt(index); break;
                default: fatal("unknown PEF relocation 0x%04x", w);
                }
            } else {
                fatal("unknown PEF relocation opcode 0x%04x", w);
            }
        }
    }
};

}  // namespace

bool PefLoader::isPef(const std::string &path) {
    std::ifstream in(path, std::ios::binary);
    char tag[12] = {};
    in.read(tag, sizeof tag);
    return in && std::memcmp(tag, "Joy!peffpwpc", 12) == 0;
}

std::vector<std::string> PefLoader::importedLibraries(const std::string &path) {
    std::vector<uint8_t> data = readFile(path);
    Reader r{data};
    size_t loader = loaderSection(r);
    uint32_t libraries = r.u32(loader + 24), strings = r.u32(loader + 40);
    std::vector<std::string> names;
    for (uint32_t i = 0; i < libraries; i++) names.push_back(r.cstr(loader + strings + r.u32(loader + 56 + i * 24)));
    return names;
}

std::vector<PefLoader::Member> PefLoader::fragmentMembers(const std::string &resourceForkPath) {
    std::vector<Member> names;
    std::ifstream in(resourceForkPath, std::ios::binary | std::ios::ate);
    if (!in) return names;
    std::vector<uint8_t> fork(size_t(std::max<std::streamoff>(in.tellg(), 0)));
    in.seekg(0);
    in.read(reinterpret_cast<char *>(fork.data()), std::streamsize(fork.size()));
    auto u32 = [&](size_t at) -> uint32_t {
        return at + 4 <= fork.size() ? uint32_t(fork[at]) << 24 | uint32_t(fork[at + 1]) << 16 | uint32_t(fork[at + 2]) << 8 | fork[at + 3] : 0;
    };
    auto u16 = [&](size_t at) -> uint16_t { return at + 2 <= fork.size() ? uint16_t(fork[at] << 8 | fork[at + 1]) : 0; };
    if (fork.size() < 16) return names;
    // Resource fork: data offset, map offset; the map's type list (offset at 24) of { type, count - 1, list offset }
    // and reference lists of { id, name offset, attributes:8 data offset:24, handle }.
    uint32_t dataAt = u32(0), mapAt = u32(4);
    uint32_t typeList = mapAt + u16(mapAt + 24);
    int types = u16(typeList) + 1;
    for (int t = 0; t < types && t < 1000; t++) {
        size_t entry = typeList + 2 + size_t(t) * 8;
        if (u32(entry) != 0x63667267) continue;  // 'cfrg'
        size_t refs = typeList + u16(entry + 6);
        uint32_t data = dataAt + (u32(refs + 4) & 0xFFFFFF) + 4;
        // cfrg 0: a 32-byte header, the member count at 28, then members (CFragResourceMember): usage 22, where 23,
        // offset 24, length 28, memberSize 40, name 42 (a Pascal string).
        uint32_t count = u32(data + 28);
        size_t member = data + 32;
        for (uint32_t m = 0; m < count && m < 64 && member + 43 <= fork.size(); m++) {
            uint8_t length = fork[member + 42];
            if (member + 43 + length > fork.size()) break;
            names.push_back({std::string(reinterpret_cast<const char *>(fork.data() + member + 43), length), fork[member + 22],
                             u32(member + 24), u32(member + 28)});
            uint16_t size = u16(member + 40);
            if (!size) break;
            member += size;
        }
    }
    return names;
}

PefFragment PefLoader::load(const std::string &path, uint32_t offset, uint32_t length) {
    std::vector<uint8_t> data = readFile(path);
    if (offset || length) {  // a container inside the file: its bytes alone, as if they were the file
        if (offset >= data.size()) fatal("PEF member at 0x%x past the end of %s", offset, path.c_str());
        size_t end = length ? std::min<size_t>(data.size(), size_t(offset) + length) : data.size();
        data = std::vector<uint8_t>(data.begin() + offset, data.begin() + long(end));
    }
    return loadBytes(std::move(data), path);
}

PefFragment PefLoader::loadBytes(std::vector<uint8_t> data, const std::string &path) {
    Reader r{data};
    if (data.size() < kSectionHeaders || std::memcmp(data.data(), "Joy!peffpwpc", 12) != 0)
        fatal("%s is not a PowerPC PEF container", path.c_str());
    PefFragment fragment;
    fragment.path = path;
    int sectionCount = r.u16(32), instantiated = r.u16(34);

    // The instantiated sections, each where the heap puts it at its alignment.
    fragment.sections.assign(size_t(sectionCount), 0);
    for (int i = 0; i < instantiated; i++) {
        SectionHeader s = section(r, i);
        uint32_t align = std::max<uint32_t>(16, 1u << std::min<uint32_t>(s.alignment, 12));
        uint32_t size = std::max<uint32_t>(s.totalLength, 4);
        GuestAddr at = heap_.alloc(size, align);
        std::memset(mem_.ptr<uint8_t>(at), 0, size);
        if (s.containerOffset + uint64_t(s.containerLength) > data.size()) fatal("PEF section %d past the end of %s", i, path.c_str());
        const uint8_t *raw = data.data() + s.containerOffset;
        if (s.kind == kPatternData) {
            std::vector<uint8_t> expanded = expandPattern(raw, raw + s.containerLength);
            if (expanded.size() > size) fatal("PEF section %d expands past its length", i);
            mem_.copyIn(at, expanded.data(), expanded.size());
        } else {
            mem_.copyIn(at, raw, std::min(s.containerLength, size));
        }
        fragment.sections[size_t(i)] = at;
        if (s.kind == kCode || s.kind == kExecutableData) fragment.code.push_back({at, size});
    }

    size_t loader = loaderSection(r);
    auto symbolAt = [&](int32_t sectionIndex, uint32_t offset) -> GuestAddr {
        if (sectionIndex < 0 || sectionIndex >= sectionCount || !fragment.sections[size_t(sectionIndex)]) return 0;
        return fragment.sections[size_t(sectionIndex)] + offset;
    };
    fragment.main = symbolAt(int32_t(r.u32(loader)), r.u32(loader + 4));
    fragment.init = symbolAt(int32_t(r.u32(loader + 8)), r.u32(loader + 12));
    fragment.term = symbolAt(int32_t(r.u32(loader + 16)), r.u32(loader + 20));
    uint32_t libraryCount = r.u32(loader + 24), symbolCount = r.u32(loader + 28), relocSections = r.u32(loader + 32);
    uint32_t relocInstructions = r.u32(loader + 36), strings = r.u32(loader + 40), hashOffset = r.u32(loader + 44);
    uint32_t hashPower = r.u32(loader + 48), exportCount = r.u32(loader + 52);

    // Imports: each library's symbols, in the imported-symbol table's order.
    size_t libraryTable = loader + 56, symbolTable = libraryTable + size_t(libraryCount) * 24;
    std::vector<GuestAddr> imports(symbolCount, 0);
    for (uint32_t l = 0; l < libraryCount; l++) {
        size_t lib = libraryTable + size_t(l) * 24;
        std::string library = r.cstr(loader + strings + r.u32(lib));
        fragment.libraries.push_back(library);
        uint32_t count = r.u32(lib + 12), first = r.u32(lib + 16);
        bool weakLibrary = r.d[lib + 20] & 0x40;
        for (uint32_t k = first; k < first + count && k < symbolCount; k++) {
            uint32_t entry = r.u32(symbolTable + size_t(k) * 4);
            std::string name = r.cstr(loader + strings + (entry & 0xFFFFFF));
            int symbolClass = (entry >> 24) & 0xF;
            bool weak = weakLibrary || ((entry >> 24) & 0x80);
            imports[k] = resolve_(library, name, symbolClass, weak);
        }
    }

    // Relocations: a header per section, { section, reserved, instruction count, first instruction's offset }.
    size_t relocHeaders = symbolTable + size_t(symbolCount) * 4;
    for (uint32_t h = 0; h < relocSections; h++) {
        size_t header = relocHeaders + size_t(h) * 12;
        uint16_t sectionIndex = r.u16(header);
        uint32_t count = r.u32(header + 4), first = r.u32(header + 8);
        if (sectionIndex >= fragment.sections.size() || !fragment.sections[sectionIndex])
            fatal("PEF relocations for section %u, which isn't instantiated", sectionIndex);
        std::vector<uint16_t> program(count);
        for (uint32_t k = 0; k < count; k++) program[k] = r.u16(loader + relocInstructions + first + size_t(k) * 2);
        GuestAddr base = fragment.sections[sectionIndex];
        Relocator relocator{mem_, fragment.sections, imports, base, base,
                            fragment.sections.size() > 0 ? fragment.sections[0] : 0,
                            fragment.sections.size() > 1 ? fragment.sections[1] : 0};
        relocator.run(program.data(), program.size());
    }

    // Exports: the hash table (2^power words), then a key per export { name length:16, hash:16 }, then the symbols
    // { class:8 name offset:24, value, section } (10 bytes each).
    size_t keys = loader + hashOffset + (size_t(1) << hashPower) * 4, exportTable = keys + size_t(exportCount) * 4;
    for (uint32_t k = 0; k < exportCount; k++) {
        uint32_t length = r.u32(keys + size_t(k) * 4) >> 16;
        size_t entry = exportTable + size_t(k) * 10;
        uint32_t classAndName = r.u32(entry), value = r.u32(entry + 4);
        int16_t sectionIndex = int16_t(r.u16(entry + 8));
        size_t nameAt = loader + strings + (classAndName & 0xFFFFFF);
        std::string name(reinterpret_cast<const char *>(data.data() + nameAt), length);
        GuestAddr address = 0;
        if (sectionIndex >= 0) address = symbolAt(sectionIndex, value);
        else if (sectionIndex == -2) address = value;                                     // absolute
        else if (sectionIndex == -3 && value < imports.size()) address = imports[value];  // re-exported import
        fragment.exports[name] = address;
    }
    std::string where;
    for (int i = 0; i < instantiated; i++) {
        char text[40];
        std::snprintf(text, sizeof text, "%s%d at 0x%08x", i ? ", " : "", i, fragment.sections[size_t(i)]);
        where += text;
    }
    log("loaded PEF %s: sections %s; %u imports from %u libraries, %u exports; init 0x%08x, main 0x%08x", path.c_str(),
        where.c_str(), symbolCount, libraryCount, exportCount, fragment.init, fragment.main);
    return fragment;
}

}  // namespace b32
