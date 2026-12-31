// Loads a 32-bit Mach-O executable (armv6/armv7 or i386, per the build's
// guest architecture) into guest memory at its preferred address, or a dylib
// at a given base (sliding it), and binds its imports. Handles both eras of
// binaries:
//  - iPhone OS 2-3 and Mac OS X 10.4-10.5: LC_UNIXTHREAD, a __dyld section,
//    external relocations
//  - iOS 4+ and Mac OS X 10.6+: LC_MAIN and LC_DYLD_INFO bind opcodes
// Lazy and non-lazy symbol pointers are bound eagerly through the indirect
// symbol table.
#pragma once

#include "core/mem/GuestMemory.h"

#include <functional>
#include <unordered_map>
#include <unordered_set>
#include <string>
#include <vector>

namespace b32 {

struct Section {
    std::string segment, name;
    GuestAddr addr;
    uint32_t size;
    uint32_t type = 0;  // flags & SECTION_TYPE
};

struct Image {
    std::string path;
    std::string installName;  // LC_ID_DYLIB, for dylibs
    uint32_t slide = 0;
    GuestAddr base = 0;       // where the Mach-O header is (__TEXT's start)
    GuestAddr end = 0;        // first address past the image
    uint32_t cpuSubtype = 0;
    std::vector<Section> sections;
    // Zero-filled segments other than __PAGEZERO (start, size): space the program keeps for its fixed mappings, as
    // Cider's WINE (0 to 0x70000000) and WINE2 (0x7ffe0000, Windows' shared user data page).
    std::vector<std::pair<GuestAddr, uint32_t>> reserved;
    std::vector<std::string> dylibs;
    std::vector<std::string> rpaths;  // LC_RPATH, as written (@loader_path and @executable_path unresolved)
    // LC_MAIN binaries are entered at main(argc, argv, envp, apple); older
    // ones at crt1's start with the argc/argv block on the stack.
    bool hasMain = false;
    GuestAddr entry = 0;
    GuestAddr dyldSection = 0;  // __DATA,__dyld if present
    uint32_t dyldSectionSize = 0;
    // __LINKEDIT mapped executable, or a __STEAM segment: Steam's executable protection (CEG) keeps its stub there
    // (Runtime::load).
    bool executableLinkedit = false;
    std::vector<GuestAddr> initializers;  // __mod_init_func contents
    uint32_t bindCount = 0;
    // External definitions (slid), which other images bind to.
    std::unordered_map<std::string, GuestAddr> exports;
    // The external definitions marked N_WEAK_DEF, which a strong definition of the same name in another image wins over.
    std::unordered_set<std::string> weakExports;
    // The few local (non-external) functions Bridge32 changes in a program, by name (kWantedLocals in MachO.cpp).
    std::unordered_map<std::string, GuestAddr> locals;

    const Section *section(const char *segment, const char *name) const;
    // Whether an address is in one of the image's sections. A split-segment image's base-to-end range also
    // spans the 256 MB between its read-only and writable segments, where other libraries are.
    bool contains(GuestAddr addr) const;
};

class MachOLoader {
public:
    // Maps an imported symbol name (with its leading underscore) to the guest
    // address it should bind to.
    using Resolver = std::function<GuestAddr(const std::string &symbol)>;

    MachOLoader(GuestMemory &mem, Resolver resolver) : mem_(mem), resolve_(std::move(resolver)) {}

    // Executables load at their own addresses; dylibs (linked at 0 on iOS)
    // are slid to `dylibBase`.
    Image load(const std::string &path, GuestAddr dylibBase = 0);

    // The address space a dylib spans (its segments from the first to the
    // end of the last), read without loading it.
    static uint32_t span(const std::string &path);

    // A dylib's segments (address and size, as linked), and whether it was built with split segments
    // (MH_SPLIT_SEGS): Mac OS X 10.4's system and developer libraries, linked at fixed addresses in the
    // shared region with their writable segments 256 MB above the rest.
    struct Segment {
        GuestAddr addr;
        uint32_t size;
    };
    static std::vector<Segment> segments(const std::string &path, bool *splitSegments);
    // The libraries an image links and cannot run without (LC_LOAD_DYLIB, LC_REEXPORT_DYLIB; not the weak ones), as
    // their install names give them.
    static std::vector<std::string> requiredDylibs(const std::string &path);
    // Whether the file has code for the guest's architecture: a thin file, or a fat one with its slice.
    static bool hasGuestSlice(const std::string &path);
    // Whether the file's slice for the guest (or the file, if thin) is a stub library (MH_DYLIB_STUB: an SDK's
    // link-time copy, with no code), which dyld does not load. Reads only the headers.
    static bool isStub(const std::string &path);

    // Called with the image's linked libraries after its load commands are
    // read and before anything is bound, with the image's run-path search
    // paths and its own path (what @loader_path is relative to).
    std::function<void(const std::vector<std::string> &dylibs, const std::vector<std::string> &rpaths, const std::string &path)> onDylibs;

    // Called for each import as it is bound: the symbol, the address it got, and where that went, which is
    // either a pointer (the address plus `addend`) or, with `jump`, an i386 jump table entry. Whoever
    // listens can bind the place again when a better answer for the symbol turns up.
    std::function<void(const std::string &symbol, GuestAddr target, GuestAddr where, int64_t addend, bool jump)> onImport;
    // Whether the address found for a symbol is only a stand-in, with nothing behind it.
    std::function<bool(const std::string &symbol, GuestAddr target)> unserved;

    // Called for a weak definition (N_WEAK_DEF: C++ type_info, vtables, inline functions, template instantiations)
    // that the image binds a reference to, with the image's address for it: answers the address every image is to
    // use, the first definition of that name loaded, as dyld coalesces them. Unset, each image keeps its copy.
    std::function<GuestAddr(const std::string &symbol, GuestAddr definition)> onWeakDefinition;

    // For a two-level image (MH_TWOLEVEL): the address of `symbol` in the library the image links as `dylib` (the
    // install name its library ordinal gives) and loaded from `loader`'s folder, or 0 for the search by name. Two
    // loaded libraries can export one name (OpenSSL 0.9.7's and LibreSSL's EVP_DigestFinal, with different contexts).
    std::function<GuestAddr(const std::string &symbol, const std::string &dylib, const std::string &loader)> resolveFrom;

private:
    GuestMemory &mem_;
    Resolver resolve_;
};

// The program that a packed file (MPRESS, UPX) has in it, or nothing for any other file (Packed.cpp, i386 only).
std::vector<uint8_t> unpackedProgram(const std::string &path, const std::vector<uint8_t> &file);

}  // namespace b32
