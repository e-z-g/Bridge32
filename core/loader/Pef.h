// Loads a PowerPC PEF container (a Code Fragment Manager fragment: a CFM application or shared library, the format
// of Mac OS 9 and of Carbon programs on Mac OS X 10.0-10.4) into guest memory, as Apple's Mac OS Runtime
// Architectures (1997), chapter 8, describes it: the instantiated sections placed in guest memory, a
// pattern-initialized data section expanded, the imports bound through a resolver, and the loader section's
// relocation program run.
//
// A CFM function pointer is a transition vector: { code address, TOC (r2) value } in the data section. The
// resolver gives an imported function as the address of such a vector; Bridge32's thunks get one of their own
// (Runtime::loadPef). Callers reach an import through glue that loads r2 from the vector and puts its own back.
#pragma once

#include "core/mem/GuestHeap.h"
#include "core/mem/GuestMemory.h"

#include <cstdint>
#include <functional>
#include <string>
#include <unordered_map>
#include <vector>

namespace b32 {

struct PefFragment {
    std::string path;
    std::vector<GuestAddr> sections;  // each section's address in guest memory; 0 for one not instantiated
    struct Range {
        GuestAddr addr;
        uint32_t size;
    };
    std::vector<Range> code;  // the code sections (kinds 0 and 6), where transition vectors point
    // The loader header's main, init and term symbols (transition vectors for code), 0 if none.
    GuestAddr main = 0, init = 0, term = 0;
    std::unordered_map<std::string, GuestAddr> exports;
    std::vector<std::string> libraries;  // the imported libraries' names, in order
};

class PefLoader {
public:
    // The address an import binds to: a transition vector for a function (class 2, kTVectorCFragSymbol, or 0, code),
    // the data's address for data (class 1). A weak import may be given 0.
    using Resolver = std::function<GuestAddr(const std::string &library, const std::string &symbol, int symbolClass, bool weak)>;

    PefLoader(GuestMemory &mem, GuestHeap &heap, Resolver resolver)
        : mem_(mem), heap_(heap), resolve_(std::move(resolver)) {}

    static bool isPef(const std::string &path);
    // The names of the libraries a container imports, read without loading it.
    static std::vector<std::string> importedLibraries(const std::string &path);
    // The members of a resource fork's 'cfrg' resource: the names programs import a fragment by, which may differ
    // from its file's (StarCraft's "Storm (Carbon)" is "StormCarbon"), its usage (0 an import library, 1 an
    // application, 3 and 4 stub libraries) and where in the data fork it is (offset, length; 0 to the end). A file
    // may hold several: Cythera carries a "ControlStripLib" after its own fragment. Empty if it has none.
    struct Member {
        std::string name;
        int usage;
        uint32_t offset, length;
    };
    static std::vector<Member> fragmentMembers(const std::string &resourceForkPath);

    // Loads the container at `offset` in the file (0: the file is the container).
    PefFragment load(const std::string &path, uint32_t offset = 0, uint32_t length = 0);
    // Loads a container held in memory (GetMemFragment: REALbasic's plugins, kept as 'PLCN' resources); `name` is
    // for messages and the fragment's path.
    PefFragment loadBytes(std::vector<uint8_t> data, const std::string &name);

private:
    GuestMemory &mem_;
    GuestHeap &heap_;
    Resolver resolve_;
};

}  // namespace b32
