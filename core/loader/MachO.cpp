#include "MachO.h"

#include "core/Log.h"
#include "core/arch/Arch.h"

#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach-o/reloc.h>
#include <libkern/OSByteOrder.h>

#include <algorithm>
#include <cstring>
#include <fstream>
#include <iterator>
#include <unordered_map>
#include <unordered_set>

namespace b32 {

bool Image::contains(GuestAddr addr) const {
    if (addr < base || addr >= end) return false;
    for (const Section &s : sections)
        if (addr >= s.addr && addr - s.addr < s.size) return true;
    return false;
}

const Section *Image::section(const char *segment, const char *name) const {
    for (const auto &s : sections)
        if (s.segment == segment && s.name == name) return &s;
    return nullptr;
}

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

std::string fixedName(const char *name, size_t len) { return std::string(name, strnlen(name, len)); }

#if defined(B32_GUEST_ARM)
constexpr cpu_type_t kGuestCpuType = CPU_TYPE_ARM;
// armv7 over armv6.
int sliceRank(uint32_t subtype) { return subtype == CPU_SUBTYPE_ARM_V7 ? 2 : subtype == CPU_SUBTYPE_ARM_V6 ? 1 : 0; }
#elif defined(B32_GUEST_PPC)
constexpr cpu_type_t kGuestCpuType = CPU_TYPE_POWERPC;
// A G4 (7400, 7450) over a G3 (750) over code for any PowerPC; a G5's 970 slice
// needs 64-bit hardware.
int sliceRank(uint32_t subtype) {
    switch (subtype) {
    case CPU_SUBTYPE_POWERPC_7400:
    case CPU_SUBTYPE_POWERPC_7450: return 3;
    case CPU_SUBTYPE_POWERPC_750: return 2;
    case CPU_SUBTYPE_POWERPC_970: return -1;
    default: return 1;
    }
}
#else
constexpr cpu_type_t kGuestCpuType = CPU_TYPE_I386;
int sliceRank(uint32_t) { return 1; }
#endif

// Fat headers are always big-endian; so are a PowerPC image's own headers, load
// commands, symbols and relocations, where every other guest's are the host's.
// fetch<T> reads one such structure from the file in the host's byte order.
#if defined(B32_GUEST_BIG_ENDIAN)
inline uint32_t be32(uint32_t value) { return OSSwapBigToHostInt32(value); }
void swapWords(void *structure, size_t first, size_t count) {
    uint32_t *words = static_cast<uint32_t *>(structure) + first;
    for (size_t i = 0; i < count; i++) words[i] = be32(words[i]);
}
inline void fix(uint32_t &value) { value = be32(value); }
inline void fix(mach_header &h) { swapWords(&h, 0, 7); }
inline void fix(load_command &c) { swapWords(&c, 0, 2); }
// cmd and cmdsize, then (past the 16-byte name) vmaddr to flags.
inline void fix(segment_command &s) { swapWords(&s, 0, 2); swapWords(&s, 6, 8); }
// Past the two 16-byte names: addr to reserved2.
inline void fix(section &s) { swapWords(&s, 8, 9); }
inline void fix(routines_command &r) { swapWords(&r, 0, 10); }
inline void fix(symtab_command &c) { swapWords(&c, 0, 6); }
inline void fix(dysymtab_command &c) { swapWords(&c, 0, 20); }
inline void fix(dyld_info_command &c) { swapWords(&c, 0, 12); }
inline void fix(dylib_command &c) { swapWords(&c, 0, 6); }
inline void fix(rpath_command &c) { swapWords(&c, 0, 3); }
inline void fix(encryption_info_command &c) { swapWords(&c, 0, 5); }
inline void fix(entry_point_command &c) {
    swapWords(&c, 0, 2);
    c.entryoff = OSSwapBigToHostInt64(c.entryoff);
    c.stacksize = OSSwapBigToHostInt64(c.stacksize);
}
inline void fix(struct nlist &n) {
    n.n_un.n_strx = be32(n.n_un.n_strx);
    n.n_desc = int16_t(OSSwapBigToHostInt16(uint16_t(n.n_desc)));
    n.n_value = be32(n.n_value);
}
// A relocation's bitfields are laid out from the other end on a big-endian
// machine, so they're decoded by hand: { address, symbolnum:24 pcrel:1
// length:2 extern:1 type:4 }, or, when the top bit of the first word is set,
// { scattered:1 pcrel:1 length:2 type:4 address:24, value }.
inline void fix(relocation_info &r) {
    uint32_t words[2];
    std::memcpy(words, &r, 8);
    uint32_t w0 = be32(words[0]), w1 = be32(words[1]);
    if (w0 & R_SCATTERED) {
        scattered_relocation_info s{};
        s.r_scattered = 1;
        s.r_pcrel = (w0 >> 30) & 1;
        s.r_length = (w0 >> 28) & 3;
        s.r_type = (w0 >> 24) & 0xF;
        s.r_address = w0 & 0xFFFFFF;
        s.r_value = int32_t(w1);
        std::memcpy(&r, &s, 8);
    } else {
        r.r_address = int32_t(w0);
        r.r_symbolnum = w1 >> 8;
        r.r_pcrel = (w1 >> 7) & 1;
        r.r_length = (w1 >> 5) & 3;
        r.r_extern = (w1 >> 4) & 1;
        r.r_type = w1 & 0xF;
    }
}
#else
template <typename T> inline void fix(T &) {}
#endif

template <typename T> T fetch(const uint8_t *p) {
    T value;
    std::memcpy(&value, p, sizeof value);
    fix(value);
    return value;
}

// Picks the guest architecture's slice of a fat binary.
std::pair<size_t, size_t> pickSlice(const std::vector<uint8_t> &file) {
    uint32_t magic;
    std::memcpy(&magic, file.data(), 4);
    if (magic != OSSwapHostToBigInt32(FAT_MAGIC)) return {0, file.size()};
    fat_header header;
    std::memcpy(&header, file.data(), sizeof header);
    uint32_t count = OSSwapBigToHostInt32(header.nfat_arch);
    std::pair<size_t, size_t> best{0, 0};
    int bestRank = -1;
    for (uint32_t i = 0; i < count; i++) {
        fat_arch arch;
        std::memcpy(&arch, file.data() + sizeof header + i * sizeof arch, sizeof arch);
        if (cpu_type_t(OSSwapBigToHostInt32(arch.cputype)) != kGuestCpuType) continue;
        int rank = sliceRank(OSSwapBigToHostInt32(arch.cpusubtype));
        if (rank > bestRank) {
            bestRank = rank;
            best = {OSSwapBigToHostInt32(arch.offset), OSSwapBigToHostInt32(arch.size)};
        }
    }
    if (bestRank < 0) fatal("fat binary has no %s slice", arch::name());
    return best;
}

uint64_t readUleb(const uint8_t *&p, const uint8_t *end) {
    uint64_t result = 0;
    int shift = 0;
    while (p < end) {
        uint8_t byte = *p++;
        result |= uint64_t(byte & 0x7f) << shift;
        shift += 7;
        if (!(byte & 0x80)) break;
    }
    return result;
}

int64_t readSleb(const uint8_t *&p, const uint8_t *end) {
    int64_t result = 0;
    int shift = 0;
    uint8_t byte = 0;
    while (p < end) {
        byte = *p++;
        result |= int64_t(byte & 0x7f) << shift;
        shift += 7;
        if (!(byte & 0x80)) break;
    }
    if (shift < 64 && (byte & 0x40)) result |= -(int64_t(1) << shift);
    return result;
}

}  // namespace

uint32_t MachOLoader::span(const std::string &path) {
    std::vector<uint8_t> file = readFile(path);
    auto [sliceOffset, sliceSize] = pickSlice(file);
    const uint8_t *slice = file.data() + sliceOffset;
    mach_header header;
    header = fetch<decltype(header)>(slice);
    uint32_t start = UINT32_MAX, end = 0;
    const uint8_t *cmd = slice + sizeof header;
    for (uint32_t i = 0; i < header.ncmds; i++) {
        load_command lc;
        lc = fetch<decltype(lc)>(cmd);
        if (lc.cmd == LC_SEGMENT) {
            segment_command seg;
            seg = fetch<decltype(seg)>(cmd);
            if (seg.vmsize) {
                start = std::min(start, seg.vmaddr);
                end = std::max(end, seg.vmaddr + seg.vmsize);
            }
        }
        cmd += lc.cmdsize;
    }
    return end > start ? end - start : 0;
}

std::vector<MachOLoader::Segment> MachOLoader::segments(const std::string &path, bool *splitSegments) {
    std::vector<uint8_t> file = readFile(path);
    auto [sliceOffset, sliceSize] = pickSlice(file);
    const uint8_t *slice = file.data() + sliceOffset;
    mach_header header;
    header = fetch<decltype(header)>(slice);
    if (splitSegments) *splitSegments = header.flags & MH_SPLIT_SEGS;
    std::vector<Segment> out;
    const uint8_t *cmd = slice + sizeof header;
    for (uint32_t i = 0; i < header.ncmds; i++) {
        load_command lc;
        lc = fetch<decltype(lc)>(cmd);
        if (lc.cmd == LC_SEGMENT) {
            segment_command seg;
            seg = fetch<decltype(seg)>(cmd);
            if (seg.vmsize) out.push_back({seg.vmaddr, seg.vmsize});
        }
        cmd += lc.cmdsize;
    }
    return out;
}

bool MachOLoader::isStub(const std::string &path) {
    FILE *f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    uint32_t words[2 + 5 * 8] = {};
    size_t got = std::fread(words, 4, sizeof words / 4, f);
    uint32_t headerAt = 0;
    bool found = got >= 4;
    if (found && words[0] == 0xbebafeca) {  // fat, big-endian
        found = false;
        uint32_t count = __builtin_bswap32(words[1]);
        for (uint32_t i = 0; i < count && i < 8 && 2 + i * 5 + 2 < got; i++)
            if (__builtin_bswap32(words[2 + i * 5]) == uint32_t(kGuestCpuType)) {
                headerAt = __builtin_bswap32(words[2 + i * 5 + 2]);
                found = true;
                break;
            }
    }
    uint32_t header[4] = {};
    if (found) found = std::fseek(f, long(headerAt), SEEK_SET) == 0 && std::fread(header, 4, 4, f) == 4;
    std::fclose(f);
    if (!found) return false;
    if (header[0] == 0xfeedface) return header[3] == MH_DYLIB_STUB;
    if (header[0] == 0xcefaedfe) return __builtin_bswap32(header[3]) == MH_DYLIB_STUB;  // a big-endian (PowerPC) header
    return false;
}

bool MachOLoader::hasGuestSlice(const std::string &path) {
    std::vector<uint8_t> file = readFile(path);
    if (file.size() < sizeof(fat_header)) return false;
    uint32_t magic;
    std::memcpy(&magic, file.data(), 4);
    if (magic != OSSwapHostToBigInt32(FAT_MAGIC)) return true;
    fat_header header;
    std::memcpy(&header, file.data(), sizeof header);
    uint32_t count = OSSwapBigToHostInt32(header.nfat_arch);
    for (uint32_t i = 0; i < count && sizeof header + (i + 1) * sizeof(fat_arch) <= file.size(); i++) {
        fat_arch arch;
        std::memcpy(&arch, file.data() + sizeof header + i * sizeof arch, sizeof arch);
        if (cpu_type_t(OSSwapBigToHostInt32(arch.cputype)) == kGuestCpuType) return true;
    }
    return false;
}

std::vector<std::string> MachOLoader::requiredDylibs(const std::string &path) {
    std::vector<uint8_t> file = readFile(path);
    auto [sliceOffset, sliceSize] = pickSlice(file);
    const uint8_t *slice = file.data() + sliceOffset;
    mach_header header;
    header = fetch<decltype(header)>(slice);
    std::vector<std::string> out;
    const uint8_t *cmd = slice + sizeof header;
    for (uint32_t i = 0; i < header.ncmds; i++) {
        load_command lc;
        lc = fetch<decltype(lc)>(cmd);
        if (lc.cmd == LC_LOAD_DYLIB || lc.cmd == LC_REEXPORT_DYLIB) {
            dylib_command dc;
            dc = fetch<decltype(dc)>(cmd);
            if (dc.dylib.name.offset < lc.cmdsize)
                out.emplace_back(reinterpret_cast<const char *>(cmd + dc.dylib.name.offset),
                                 strnlen(reinterpret_cast<const char *>(cmd + dc.dylib.name.offset), lc.cmdsize - dc.dylib.name.offset));
        }
        cmd += lc.cmdsize;
    }
    return out;
}

Image MachOLoader::load(const std::string &path, GuestAddr dylibBase) {
    std::vector<uint8_t> file = readFile(path);
#if defined(B32_GUEST_I386)
    if (std::vector<uint8_t> program = unpackedProgram(path, file); !program.empty()) file = std::move(program);
#endif
    auto [sliceOffset, sliceSize] = pickSlice(file);
    const uint8_t *slice = file.data() + sliceOffset;

    mach_header header;
    header = fetch<decltype(header)>(slice);
    if (header.magic != MH_MAGIC || header.cputype != kGuestCpuType) fatal("%s is not a %s Mach-O", path.c_str(), arch::name());
    // A bundle (a plug-in, loaded with NSBundle) loads the way a dylib does.
    if (header.filetype != MH_EXECUTE && header.filetype != MH_DYLIB && header.filetype != MH_BUNDLE)
        fatal("%s is not an executable, a dylib or a bundle", path.c_str());

    Image image;
    image.path = path;
    image.cpuSubtype = header.cpusubtype;
    const bool isDylib = header.filetype == MH_DYLIB || header.filetype == MH_BUNDLE;
    if (isDylib) {
        // Slide so the first segment starts at dylibBase.
        const uint8_t *c = slice + sizeof header;
        for (uint32_t i = 0; i < header.ncmds; i++) {
            load_command lc;
            lc = fetch<decltype(lc)>(c);
            if (lc.cmd == LC_SEGMENT) {
                segment_command seg;
                seg = fetch<decltype(seg)>(c);
                image.slide = dylibBase - seg.vmaddr;
                break;
            }
            c += lc.cmdsize;
        }
    }
    const uint32_t slide = image.slide;

    std::vector<segment_command> segments;
    symtab_command symtab{};
    dysymtab_command dysymtab{};
    dyld_info_command dyldInfo{};
    bool haveDyldInfo = false;
    uint32_t routine = 0;  // LC_ROUTINES' init_address, unslid

    // Pass 1: map segments and collect the other load commands.
    const uint8_t *cmd = slice + sizeof header;
    for (uint32_t i = 0; i < header.ncmds; i++) {
        load_command lc;
        lc = fetch<decltype(lc)>(cmd);
        switch (lc.cmd) {
        case LC_SEGMENT: {
            segment_command seg;
            seg = fetch<decltype(seg)>(cmd);
            seg.vmaddr += slide;
            segments.push_back(seg);
            image.end = std::max(image.end, seg.vmaddr + seg.vmsize);
            if (fixedName(seg.segname, 16) == "__TEXT") image.base = seg.vmaddr;
            // The 2019 Steam build of World of Goo keeps the stub in a segment of its own, __STEAM.
            if ((fixedName(seg.segname, 16) == "__LINKEDIT" && (seg.initprot & VM_PROT_EXECUTE)) || fixedName(seg.segname, 16) == "__STEAM")
                image.executableLinkedit = true;
            // A zero-filled segment from address 0 other than __PAGEZERO is a reservation: Cider's WINE (0 to
            // 0x70000000), which Wine maps into later with fixed mmaps. It is left unmapped for those to take.
            bool reservation = seg.vmaddr == 0 && seg.filesize == 0 && fixedName(seg.segname, 16) != "__PAGEZERO";
            if (reservation) log("segment %s: 0x0-0x%08x reserved for the program, left unmapped",
                                 fixedName(seg.segname, 16).c_str(), seg.vmsize);
            if (seg.filesize == 0 && seg.vmsize && fixedName(seg.segname, 16) != "__PAGEZERO")
                image.reserved.emplace_back(seg.vmaddr, seg.vmsize);
            if (seg.vmsize && seg.initprot && !reservation) {
                // A main program whose __TEXT starts at address 0 has no __PAGEZERO, which only shows here, before
                // the check below the commands (Goban, linked so in 2007 for i386 and PowerPC).
                if (seg.vmaddr < 0x1000 && header.filetype == MH_EXECUTE && fixedName(seg.segname, 16) != "__PAGEZERO") {
                    log("segment %s at 0x%08x: the program has page zero", fixedName(seg.segname, 16).c_str(), seg.vmaddr);
                    mem_.allowPageZero();
                }
                mem_.map(seg.vmaddr, seg.vmsize);
                if (seg.filesize) mem_.copyIn(seg.vmaddr, slice + seg.fileoff, seg.filesize);
            }
            for (uint32_t s = 0; s < seg.nsects; s++) {
                section sect;
                sect = fetch<decltype(sect)>(cmd + sizeof seg + s * sizeof sect);
                image.sections.push_back(
                    {fixedName(sect.segname, 16), fixedName(sect.sectname, 16), sect.addr + slide, sect.size,
                     sect.flags & SECTION_TYPE});
            }
            break;
        }
        case LC_SYMTAB: symtab = fetch<decltype(symtab)>(cmd); break;
        case LC_DYSYMTAB: dysymtab = fetch<decltype(dysymtab)>(cmd); break;
        case LC_DYLD_INFO:
        case LC_DYLD_INFO_ONLY:
            dyldInfo = fetch<decltype(dyldInfo)>(cmd);
            haveDyldInfo = true;
            break;
        case LC_MAIN: {
            entry_point_command ep;
            ep = fetch<decltype(ep)>(cmd);
            image.hasMain = true;
            image.entry = uint32_t(ep.entryoff);  // made absolute below
            break;
        }
        // An image's own initialization routine, which dyld runs before its __mod_init_func entries: StarCraft
        // 1.18's decrypts its code (in __TEXT,__INIT0).
        case LC_ROUTINES: {
            routines_command rc;
            rc = fetch<decltype(rc)>(cmd);
            routine = rc.init_address;
            break;
        }
        case LC_UNIXTHREAD: {
            // thread_command, flavor, count, then the thread state.
            const uint8_t *state = cmd + sizeof(thread_command) + 8;
#if defined(B32_GUEST_ARM)
            // arm_thread_state: r0-r12, sp, lr, pc, cpsr.
            uint32_t pc, cpsr;
            std::memcpy(&pc, state + 15 * 4, 4);
            std::memcpy(&cpsr, state + 16 * 4, 4);
            image.entry = pc | ((cpsr & (1u << 5)) ? 1 : 0);
#elif defined(B32_GUEST_PPC)
            // ppc_thread_state: srr0 (the entry point), srr1, r0-r31, cr, xer, lr, ctr, mq, vrsave.
            image.entry = fetch<uint32_t>(state);
#else
            // x86_thread_state32: eax ebx ecx edx edi esi ebp esp ss eflags eip ...
            std::memcpy(&image.entry, state + 10 * 4, 4);
#endif
            break;
        }
        case LC_ID_DYLIB: {
            dylib_command dc;
            dc = fetch<decltype(dc)>(cmd);
            image.installName = reinterpret_cast<const char *>(cmd) + dc.dylib.name.offset;
            break;
        }
        case LC_LOAD_DYLIB:
        case LC_LOAD_WEAK_DYLIB:
        case LC_LOAD_UPWARD_DYLIB:  // StarCraft 1.18 loads its libClientSdk this way
        case LC_REEXPORT_DYLIB: {
            dylib_command dc;
            dc = fetch<decltype(dc)>(cmd);
            image.dylibs.push_back(reinterpret_cast<const char *>(cmd) + dc.dylib.name.offset);
            break;
        }
        case LC_RPATH: {
            rpath_command rc;
            rc = fetch<decltype(rc)>(cmd);
            image.rpaths.push_back(reinterpret_cast<const char *>(cmd) + rc.path.offset);
            break;
        }
        case LC_ENCRYPTION_INFO: {
            encryption_info_command enc;
            enc = fetch<decltype(enc)>(cmd);
            if (enc.cryptid) fatal("%s is FairPlay-encrypted; decrypt it first", path.c_str());
            break;
        }
        default: break;
        }
        cmd += lc.cmdsize;
    }

    if (image.hasMain) {
        // entryoff is a file offset; turn it into the address in __TEXT.
        for (const auto &seg : segments)
            if (fixedName(seg.segname, 16) == "__TEXT") image.entry += seg.vmaddr - seg.fileoff;
    }

    auto symbolName = [&](uint32_t index) -> std::string {
        struct nlist sym;
        sym = fetch<decltype(sym)>(slice + symtab.symoff + index * sizeof sym);
        return reinterpret_cast<const char *>(slice + symtab.stroff + sym.n_un.n_strx);
    };
    // The image's own external definitions. Weak and coalesced symbols (C++
    // template instantiations, inline functions) are bound like imports but
    // resolve to the image itself.
    std::unordered_map<std::string, GuestAddr> &defined = image.exports;
    std::unordered_set<std::string> &weak = image.weakExports;
    for (uint32_t i = 0; i < symtab.nsyms; i++) {
        struct nlist sym;
        sym = fetch<decltype(sym)>(slice + symtab.symoff + i * sizeof sym);
        if ((sym.n_type & N_STAB) || (sym.n_type & N_TYPE) != N_SECT) continue;
        if (!(sym.n_type & N_EXT)) {
            // SBCL's gencgc write-protects its core's pages at start whatever enable_page_protection says
            // (Runtime::run makes it return at once).
            static const char *const kWantedLocals[] = {"_write_protect_generation_pages", "___glutDefaultDisplay"};
            const char *name = reinterpret_cast<const char *>(slice + symtab.stroff + sym.n_un.n_strx);
            for (const char *wanted : kWantedLocals)
                if (std::strcmp(name, wanted) == 0) image.locals.emplace(name, sym.n_value + slide);
            continue;
        }
        GuestAddr addr = sym.n_value + slide;
#if defined(B32_GUEST_ARM)
        if (sym.n_desc & N_ARM_THUMB_DEF) addr |= 1;
#endif
        const char *name = reinterpret_cast<const char *>(slice + symtab.stroff + sym.n_un.n_strx);
        defined.emplace(name, addr);
        if (sym.n_desc & N_WEAK_DEF) weak.insert(name);
    }
    // The export trie, which dyld reads (10.6 on): a library stripped of its symbol table has its definitions only here
    // (DAZ Studio 4's libdzcore). Symbols re-exported from another library are left to that library.
    if (haveDyldInfo && dyldInfo.export_size) {
        const uint8_t *trie = slice + dyldInfo.export_off, *trieEnd = trie + dyldInfo.export_size;
        GuestAddr base = 0;
        for (const auto &seg : segments)
            if (fixedName(seg.segname, 16) == "__TEXT") base = GuestAddr(seg.vmaddr);
        std::vector<std::pair<uint32_t, std::string>> nodes{{0, ""}};
        std::unordered_set<uint32_t> visited;
        while (!nodes.empty()) {
            auto [offset, prefix] = std::move(nodes.back());
            nodes.pop_back();
            if (offset >= dyldInfo.export_size || !visited.insert(offset).second) continue;
            const uint8_t *p = trie + offset;
            uint64_t size = readUleb(p, trieEnd);
            const uint8_t *children = p + size;
            if (size) {
                uint64_t flags = readUleb(p, trieEnd);
                if (!(flags & EXPORT_SYMBOL_FLAGS_REEXPORT)) {
                    bool absolute = (flags & EXPORT_SYMBOL_FLAGS_KIND_MASK) == EXPORT_SYMBOL_FLAGS_KIND_ABSOLUTE;
                    GuestAddr addr = GuestAddr(readUleb(p, trieEnd)) + (absolute ? 0 : base);
                    if (defined.emplace(prefix, addr).second && (flags & EXPORT_SYMBOL_FLAGS_WEAK_DEFINITION)) weak.insert(prefix);
                }
            }
            if (children >= trieEnd) continue;
            p = children;
            for (uint32_t count = *p++; count && p < trieEnd; count--) {
                const void *stop = memchr(p, 0, size_t(trieEnd - p));
                if (!stop) break;
                std::string label = prefix + reinterpret_cast<const char *>(p);
                p = static_cast<const uint8_t *>(stop) + 1;
                nodes.emplace_back(uint32_t(readUleb(p, trieEnd)), std::move(label));
            }
        }
    }
    // dyld coalesces weak definitions in load order, the main program first, so its copies are registered before its
    // libraries load and bind. A library's strong definition still wins (Runtime::makeLoader).
    if (header.filetype == MH_EXECUTE && onWeakDefinition)
        for (const std::string &name : weak) onWeakDefinition(name, defined.at(name));
    if (onDylibs) onDylibs(image.dylibs, image.rpaths, path);

    // A slid image's own pointers move with it: rebase opcodes (iOS 4+) or
    // local relocations (older images).
    if (slide) {
        auto rebase = [&](GuestAddr where) { mem_.write<uint32_t>(where, mem_.read<uint32_t>(where) + slide); };
        if (haveDyldInfo) {
            const uint8_t *p = slice + dyldInfo.rebase_off, *end = p + dyldInfo.rebase_size;
            uint64_t segOffset = 0;
            int segIndex = 0;
            auto address = [&] { return GuestAddr(segments.at(segIndex).vmaddr + segOffset); };
            while (p < end) {
                uint8_t byte = *p++;
                uint8_t imm = byte & REBASE_IMMEDIATE_MASK;
                switch (byte & REBASE_OPCODE_MASK) {
                case REBASE_OPCODE_DONE: p = end; break;
                case REBASE_OPCODE_SET_TYPE_IMM: break;  // always pointers in 32-bit images
                case REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB:
                    segIndex = imm;
                    segOffset = readUleb(p, end);
                    break;
                case REBASE_OPCODE_ADD_ADDR_ULEB: segOffset += readUleb(p, end); break;
                case REBASE_OPCODE_ADD_ADDR_IMM_SCALED: segOffset += imm * 4; break;
                case REBASE_OPCODE_DO_REBASE_IMM_TIMES:
                    for (int k = 0; k < imm; k++, segOffset += 4) rebase(address());
                    break;
                case REBASE_OPCODE_DO_REBASE_ULEB_TIMES:
                    for (uint64_t k = 0, n = readUleb(p, end); k < n; k++, segOffset += 4) rebase(address());
                    break;
                case REBASE_OPCODE_DO_REBASE_ADD_ADDR_ULEB:
                    rebase(address());
                    segOffset += 4 + readUleb(p, end);
                    break;
                case REBASE_OPCODE_DO_REBASE_ULEB_TIMES_SKIPPING_ULEB: {
                    uint64_t count = readUleb(p, end), skip = readUleb(p, end);
                    for (uint64_t k = 0; k < count; k++, segOffset += 4 + skip) rebase(address());
                    break;
                }
                default: fatal("unknown rebase opcode 0x%02x in %s", byte, path.c_str());
                }
            }
        } else {
            // A local relocation's address counts from the first segment, or in a split-segment image
            // from the first writable one.
            GuestAddr base = segments.empty() ? 0 : segments.front().vmaddr;
            if (header.flags & MH_SPLIT_SEGS)
                for (const auto &seg : segments)
                    if (seg.initprot & VM_PROT_WRITE) {
                        base = seg.vmaddr;
                        break;
                    }
            for (uint32_t i = 0; i < dysymtab.nlocrel; i++) {
                relocation_info rel;
                rel = fetch<decltype(rel)>(slice + dysymtab.locreloff + i * sizeof rel);
                // As dyld does: only 4-byte vanilla relocations move a pointer;
                // absolute ones don't, and a prebound lazy pointer is bound below.
                if (uint32_t(rel.r_address) & R_SCATTERED) {
                    scattered_relocation_info srel;
                    std::memcpy(&srel, &rel, sizeof srel);  // the same entry, already converted
                    if (srel.r_length == 2 && srel.r_type == GENERIC_RELOC_VANILLA) rebase(base + srel.r_address);
                } else if (rel.r_length == 2 && rel.r_type == GENERIC_RELOC_VANILLA && rel.r_symbolnum != R_ABS) {
                    rebase(base + uint32_t(rel.r_address));
                }
            }
        }
    }

    // A main program without __PAGEZERO may map address 0 itself, as on a Mac (Spec Ops: The Line's kernel32).
    if (header.filetype == MH_EXECUTE &&
        std::none_of(segments.begin(), segments.end(), [](const segment_command &s) { return fixedName(s.segname, 16) == "__PAGEZERO"; })) {
        log("no __PAGEZERO: the program may map page zero");
        mem_.allowPageZero();
    }

    // A weak definition is bound to the copy every image shares (onWeakDefinition): ClanLib's CL_Error type_info is
    // defined in ClanCore and again in each program built on it, and a catch in the program matched the exception
    // ClanCore threw only when both were one object (Paddle Wars' FileExists).
    // Each undefined symbol's library ordinal, in a two-level image: the library (from 1, in load command order)
    // the static linker found it in.
    std::unordered_map<std::string, uint32_t> ordinalOf;
    if ((header.flags & MH_TWOLEVEL) && resolveFrom)
        for (uint32_t i = 0; i < symtab.nsyms; i++) {
            struct nlist sym;
            sym = fetch<decltype(sym)>(slice + symtab.symoff + i * sizeof sym);
            if ((sym.n_type & N_STAB) || (sym.n_type & N_TYPE) != N_UNDF || !(sym.n_type & N_EXT)) continue;
            uint32_t ordinal = GET_LIBRARY_ORDINAL(sym.n_desc);
            if (ordinal >= 1 && ordinal <= image.dylibs.size()) ordinalOf.emplace(symbolName(i), ordinal);
        }
    // The names imported weakly (N_WEAK_REF): null where nothing defines them, and a program tests that before a call. SuperLab's plug-in for a license server
    // compares three functions of KeyAccess.framework with null, and called one that no library here has.
    std::unordered_set<std::string> weakReferences;
    if (unserved)
        for (uint32_t i = 0; i < symtab.nsyms; i++) {
            struct nlist sym;
            sym = fetch<decltype(sym)>(slice + symtab.symoff + i * sizeof sym);
            if (!(sym.n_type & N_STAB) && (sym.n_type & N_TYPE) == N_UNDF && (sym.n_type & N_EXT) && !sym.n_value && (sym.n_desc & N_WEAK_REF)) weakReferences.insert(symbolName(i));
        }
    auto targetOf = [&](const std::string &symbol) {
        auto own = defined.find(symbol);
        if (own == defined.end()) {
            if (auto it = ordinalOf.find(symbol); it != ordinalOf.end())
                if (GuestAddr from = resolveFrom(symbol, image.dylibs[it->second - 1], path)) return from;
            return resolve_(symbol);
        }
        if (onWeakDefinition && weak.count(symbol)) return onWeakDefinition(symbol, own->second);
        return own->second;
    };
    // An import is one the image doesn't define itself.
    auto noteImport = [&](const std::string &symbol, GuestAddr target, GuestAddr where, int64_t addend, bool jump) {
        if (onImport && !defined.count(symbol)) onImport(symbol, target, where, addend, jump);
    };
    auto bind = [&](GuestAddr where, const std::string &symbol, int64_t addend, bool lazy = false) {
        GuestAddr target = targetOf(symbol);
        const bool absent = !lazy && weakReferences.count(symbol) && unserved(symbol, target);
        mem_.write<uint32_t>(where, absent ? 0 : uint32_t(target + addend));
        noteImport(symbol, target, where, addend, false);
        image.bindCount++;
    };

    // Pass 2: symbol pointer sections through the indirect symbol table.
    const uint8_t *sectCmd = slice + sizeof header;
    for (uint32_t i = 0; i < header.ncmds; i++) {
        load_command lc;
        lc = fetch<decltype(lc)>(sectCmd);
        if (lc.cmd == LC_SEGMENT) {
            segment_command seg;
            seg = fetch<decltype(seg)>(sectCmd);
            for (uint32_t s = 0; s < seg.nsects; s++) {
                section sect;
                sect = fetch<decltype(sect)>(sectCmd + sizeof seg + s * sizeof sect);
                uint32_t type = sect.flags & SECTION_TYPE;
#if defined(B32_GUEST_I386)
                // Mac OS X 10.4-era __IMPORT,__jump_table: five-byte entries of
                // hlt that dyld overwrites with `jmp target`.
                constexpr uint32_t kJumpTableEntry = 5;
                if (type == S_SYMBOL_STUBS && (sect.flags & S_ATTR_SELF_MODIFYING_CODE) &&
                    sect.reserved2 == kJumpTableEntry) {
                    for (uint32_t k = 0; k < sect.size / kJumpTableEntry; k++) {
                        uint32_t indirect;
                        std::memcpy(&indirect, slice + dysymtab.indirectsymoff + (sect.reserved1 + k) * 4, 4);
                        if (indirect & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) continue;
                        GuestAddr entry = sect.addr + slide + k * kJumpTableEntry;
                        // A symbol the linker made private to this image (Pingus's libSDL 1.2.11 calls its own
                        // SDL_GetErrBuf through the table): the jump goes to it, where the image now is.
                        struct nlist own;
                        own = fetch<decltype(own)>(slice + symtab.symoff + indirect * sizeof own);
                        if ((own.n_type & N_TYPE) == N_SECT && !(own.n_type & N_EXT)) {
                            GuestAddr target = own.n_value + slide;
                            mem_.write<uint8_t>(entry, 0xE9);
                            mem_.write<uint32_t>(entry + 1, target - (entry + kJumpTableEntry));
                            continue;
                        }
                        std::string symbol = symbolName(indirect);
                        GuestAddr target = targetOf(symbol);
                        mem_.write<uint8_t>(entry, 0xE9);
                        mem_.write<uint32_t>(entry + 1, target - (entry + kJumpTableEntry));
                        noteImport(symbol, target, entry, 0, true);
                        image.bindCount++;
                    }
                    continue;
                }
#endif
                if (type != S_NON_LAZY_SYMBOL_POINTERS && type != S_LAZY_SYMBOL_POINTERS) continue;
                for (uint32_t k = 0; k < sect.size / 4; k++) {
                    uint32_t indirect = fetch<uint32_t>(slice + dysymtab.indirectsymoff + (sect.reserved1 + k) * 4);
                    // A non-lazy pointer to one of the image's own symbols holds that symbol's address as
                    // linked, which no relocation entry covers in an image without LC_DYLD_INFO: dyld moves
                    // it with the image, and so does this.
                    if (indirect == INDIRECT_SYMBOL_LOCAL && type == S_NON_LAZY_SYMBOL_POINTERS && slide && !haveDyldInfo) {
                        GuestAddr where = sect.addr + slide + k * 4;
                        mem_.write<uint32_t>(where, mem_.read<uint32_t>(where) + slide);
                        continue;
                    }
                    if (indirect & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) continue;
                    // A symbol the linker made private to this image (a template
                    // instantiation): the pointer already holds its address.
                    struct nlist sym;
                    sym = fetch<decltype(sym)>(slice + symtab.symoff + indirect * sizeof sym);
                    // If the image was moved and no relocation entry moved the pointer with it (an image without
                    // LC_DYLD_INFO, prebound: Allegro 4.1.16's lazy pointers to its own libgcc helpers, linked at
                    // 0x30000000), it still holds the address as linked, and moves now.
                    if ((sym.n_type & N_TYPE) == N_SECT && !(sym.n_type & N_EXT)) {
                        GuestAddr where = sect.addr + slide + k * 4;
                        uint32_t stored = mem_.read<uint32_t>(where);
                        if (slide && !haveDyldInfo && (stored & ~1u) == sym.n_value)
                            mem_.write<uint32_t>(where, stored + slide);
                        // A lazy pointer can still lead to the stub that binds it, with the symbol's address nowhere
                        // but in the symbol table (Audacity's wxWidgets, stripped of its private symbols' names).
                        else if (type == S_LAZY_SYMBOL_POINTERS && sym.n_value && (stored & ~1u) != sym.n_value + slide)
                            mem_.write<uint32_t>(where, (sym.n_value + slide) | (sym.n_desc & N_ARM_THUMB_DEF ? 1u : 0u));
                        continue;
                    }
                    bind(sect.addr + slide + k * 4, symbolName(indirect), 0, type == S_LAZY_SYMBOL_POINTERS);
                }
            }
        }
        sectCmd += lc.cmdsize;
    }

    // External relocations (pre-iOS 4 data imports). For 32-bit images the
    // addresses are relative to the first segment, and the addend is already
    // stored at the target. A prebound image (Mac OS X 10.3 and before) stores
    // the address it was bound to instead, which its undefined symbol's value
    // records, so the addend is what's stored beyond that.
    const bool prebound = header.flags & MH_PREBOUND;
    // As with local relocations, a split-segment image counts from its first writable segment.
    GuestAddr relocBase = segments.empty() ? 0 : segments.front().vmaddr;
    if (header.flags & MH_SPLIT_SEGS)
        for (const auto &seg : segments)
            if (seg.initprot & VM_PROT_WRITE) {
                relocBase = seg.vmaddr;
                break;
            }
    for (uint32_t i = 0; i < dysymtab.nextrel; i++) {
        relocation_info rel;
        rel = fetch<decltype(rel)>(slice + dysymtab.extreloff + i * sizeof rel);
        if (uint32_t(rel.r_address) & R_SCATTERED) continue;
        if (!rel.r_extern || rel.r_length != 2 || rel.r_type != GENERIC_RELOC_VANILLA) {
            log("skipping unsupported external relocation type %u at 0x%08x", rel.r_type, rel.r_address);
            continue;
        }
        GuestAddr where = relocBase + rel.r_address;
        uint32_t stored = mem_.read<uint32_t>(where);
        struct nlist sym;
        sym = fetch<decltype(sym)>(slice + symtab.symoff + rel.r_symbolnum * sizeof sym);
        // A symbol the linker made private to this image, as with the symbol pointers above: the image's own. Fish
        // Fillets' SDL_mixer has MikMod built in, its driver table's VC1_Init and VC_* among its external relocations.
        if ((sym.n_type & N_TYPE) == N_SECT && !(sym.n_type & N_EXT)) {
            if (prebound) stored -= sym.n_value;
            mem_.write<uint32_t>(where, uint32_t(sym.n_value + slide + stored));
            continue;
        }
        if (prebound) stored -= sym.n_value;
        bind(where, symbolName(rel.r_symbolnum), int32_t(stored));
    }

    // LC_DYLD_INFO bind and lazy-bind opcodes (iOS 4+).
    auto runBindOpcodes = [&](uint32_t offset, uint32_t size, bool lazy) {
        const uint8_t *p = slice + offset, *end = p + size;
        std::string symbol;
        int64_t addend = 0;
        uint64_t segOffset = 0;
        int segIndex = 0;
        uint8_t type = BIND_TYPE_POINTER;
        // A jump or call in i386 code (BIND_TYPE_TEXT_PCREL32) has the distance from its end.
        auto bindHere = [&](GuestAddr where, const std::string &name, int64_t plus, bool isLazy) {
            bind(where, name, plus, isLazy);
            if (type == BIND_TYPE_TEXT_PCREL32) mem_.write<uint32_t>(where, mem_.read<uint32_t>(where) - (where + 4));
        };
        auto address = [&] { return GuestAddr(segments.at(segIndex).vmaddr + segOffset); };
        while (p < end) {
            uint8_t byte = *p++;
            uint8_t imm = byte & BIND_IMMEDIATE_MASK;
            switch (byte & BIND_OPCODE_MASK) {
            case BIND_OPCODE_DONE: break;  // ends one lazy entry; keep going
            case BIND_OPCODE_SET_DYLIB_ORDINAL_IMM: break;
            case BIND_OPCODE_SET_DYLIB_ORDINAL_ULEB: readUleb(p, end); break;
            case BIND_OPCODE_SET_DYLIB_SPECIAL_IMM: break;
            case BIND_OPCODE_SET_SYMBOL_TRAILING_FLAGS_IMM:
                symbol = reinterpret_cast<const char *>(p);
                p += symbol.size() + 1;
                break;
            case BIND_OPCODE_SET_TYPE_IMM: type = imm; break;
            case BIND_OPCODE_SET_ADDEND_SLEB: addend = readSleb(p, end); break;
            case BIND_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB:
                segIndex = imm;
                segOffset = readUleb(p, end);
                break;
            case BIND_OPCODE_ADD_ADDR_ULEB: segOffset += readUleb(p, end); break;
            case BIND_OPCODE_DO_BIND:
                bindHere(address(), symbol, addend, lazy);
                segOffset += 4;
                break;
            case BIND_OPCODE_DO_BIND_ADD_ADDR_ULEB:
                bindHere(address(), symbol, addend, lazy);
                segOffset += 4 + readUleb(p, end);
                break;
            case BIND_OPCODE_DO_BIND_ADD_ADDR_IMM_SCALED:
                bindHere(address(), symbol, addend, lazy);
                segOffset += 4 + imm * 4;
                break;
            case BIND_OPCODE_DO_BIND_ULEB_TIMES_SKIPPING_ULEB: {
                uint64_t count = readUleb(p, end), skip = readUleb(p, end);
                for (uint64_t k = 0; k < count; k++) {
                    bindHere(address(), symbol, addend, false);
                    segOffset += 4 + skip;
                }
                break;
            }
            default: fatal("unknown bind opcode 0x%02x in %s", byte, path.c_str());
            }
        }
    };
    if (haveDyldInfo) {
        runBindOpcodes(dyldInfo.bind_off, dyldInfo.bind_size, false);
        runBindOpcodes(dyldInfo.lazy_bind_off, dyldInfo.lazy_bind_size, true);
        // The pointers in the image's data to its weak definitions, which go to the shared copies. Without them the base in a type_info was the image's copy, and no
        // catch in another library matched the exception by it (LibreOffice).
        runBindOpcodes(dyldInfo.weak_bind_off, dyldInfo.weak_bind_size, false);
    }

    if (routine) image.initializers.push_back(routine + slide);
    for (const auto &s : image.sections) {
        // By the section's type, as dyld does, and not its name: Marmalade's .s86 programs have a __mod_init_func of
        // another type, which the engine runs itself once its functions are bound (Eternal Journey, House of 1,000 Doors).
        if (s.type == S_MOD_INIT_FUNC_POINTERS)
            for (uint32_t k = 0; k < s.size / 4; k++) image.initializers.push_back(mem_.read<uint32_t>(s.addr + k * 4));
        if (s.segment == "__DATA" && s.name == "__dyld") image.dyldSection = s.addr, image.dyldSectionSize = s.size;
    }
    return image;
}

}  // namespace b32
