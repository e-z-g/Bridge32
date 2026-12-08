// The Code Fragment Manager's calls a CFM program makes itself (Miles Carbon Library finds Sound Manager functions
// this way): connections by name to the fragments Runtime loaded (core/loader/Pef.h) and to the system libraries
// Bridge32's own functions stand in for, and symbols through them.
#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/arch/ppc/PowerCpu.h"
#include "core/mem/Layout.h"

#include <string>
#include <vector>

using namespace b32;

namespace {
constexpr int32_t kCfragNoLibraryErr = -2804, kCfragNoSymbolErr = -2805;

std::string pascal(Call &c, GuestAddr p) {
    if (!p) return {};
    return std::string(c.mem.ptr<char>(p + 1), c.mem.read<uint8_t>(p));
}
}  // namespace

// OSErr GetSharedLibrary(ConstStr63Param name, CFragArchitecture, CFragLoadOptions, CFragConnectionID *connection,
//                        Ptr *mainAddr, Str255 errorMessage)
B32_THUNK(_GetSharedLibrary) {
    std::string name = pascal(c, c.args.ptr());
    c.args.u32();
    c.args.u32();
    GuestAddr connectionOut = c.args.ptr(), mainOut = c.args.ptr(), message = c.args.ptr();
    uint32_t connection = c.rt.cfmConnect(c.cpu, name);
    log("GetSharedLibrary(%s): %s", name.c_str(), connection ? "found" : "none");
    if (mainOut) c.mem.write<uint32_t>(mainOut, 0);
    if (message) c.mem.write<uint8_t>(message, 0);
    if (!connection) return c.ret(uint32_t(kCfragNoLibraryErr));
    if (connectionOut) c.mem.write<uint32_t>(connectionOut, connection);
    c.ret(0);
}
// OSErr FindSymbol(CFragConnectionID, ConstStr255Param name, Ptr *address, CFragSymbolClass *symbolClass)
B32_THUNK(_FindSymbol) {
    uint32_t connection = c.args.u32();
    std::string name = pascal(c, c.args.ptr());
    GuestAddr addressOut = c.args.ptr(), classOut = c.args.ptr();
    int symbolClass = 2;
    GuestAddr address = c.rt.cfmSymbol(connection, name, &symbolClass);
    if (addressOut) c.mem.write<uint32_t>(addressOut, address);
    if (classOut) c.mem.write<uint8_t>(classOut, uint8_t(symbolClass));
    c.ret(address ? 0 : uint32_t(kCfragNoSymbolErr));
}
// OSErr CloseConnection(CFragConnectionID *): connections stay.
B32_THUNK(_CloseConnection) {
    c.args.ptr();
    c.ret(0);
}
// NumVersion SndSoundManagerVersion(void): 3.6, the version of Mac OS 9 and Carbon. NumVersion is a 4-byte struct,
// returned through a hidden pointer on PowerPC (JumpStart 6th Grade read garbage and said Sound Manager 3.0 wasn't
// there).
B32_THUNK(_SndSoundManagerVersion) {
    StructResult out(c, 4);
    c.mem.write<uint32_t>(out, 0x03600000);
}

// long CallUniversalProc(UniversalProcPtr, ProcInfoType, ...). A UniversalProcPtr is one of two things here: a
// PowerPC procedure (NewRoutineDescriptor gives the transition vector itself), called with the arguments that
// follow, up to eight words; or, as on a PowerPC Mac where the Mixed Mode Manager ran it, 68K code. There is no 68K
// processor here, so the 68K routines programs are known to run are recognised by their bytes and their effect
// given: Cythera's sound mixer turns interrupts off and back on around its work by copying two to its stack (the
// Cythera workspace's doc/functions/unnamed.md, sub_0B8D20 and sub_0B8D68): 40C0 007C 0700 4E75 (MOVE SR,D0;
// ORI #$0700,SR; RTS), which gives back the status register as it was (0x2000: supervisor, no interrupts masked),
// and 46C0 4E75 (MOVE D0,SR; RTS), which does nothing that can be seen here. Any other 68K routine is logged once
// and given 0.
B32_THUNK(_CallUniversalProc) {
    GuestAddr proc = c.args.ptr();
    uint32_t procInfo = c.args.u32();
    std::vector<uint32_t> words;
    for (int i = 0; i < 8; i++) words.push_back(c.args.u32());
    if (!proc) return c.ret(0);
    uint32_t first = c.mem.read<uint32_t>(proc);
    bool tvector = PowerCpu::isCfmCode(first) ||  // the program's code, or a thunk's stub
                   (first >= layout::kStubBase && first < layout::kStubBase + layout::kStubRegionSize);
    if (tvector) return c.ret(uint32_t(c.cpu.call(proc, words)));
    uint16_t op0 = c.mem.read<uint16_t>(proc), op1 = c.mem.read<uint16_t>(proc + 2);
    if (op0 == 0x40C0 && op1 == 0x007C && c.mem.read<uint16_t>(proc + 4) == 0x0700 && c.mem.read<uint16_t>(proc + 6) == 0x4E75)
        return c.ret(0x2000);
    if (op0 == 0x46C0 && op1 == 0x4E75) return c.ret(0);
    static bool told = false;
    if (!told) {
        told = true;
        log("CallUniversalProc: 68K code at 0x%08x (%04x %04x ...; procInfo 0x%x) not run", proc, op0, op1, procInfo);
    }
    c.ret(0);
}
// Boolean NavServicesCanRun(void): Navigation Services' dialogs aren't here.
B32_THUNK(_NavServicesCanRun) { c.ret(0); }
// InputSprocket: not here, so a program falls back to the keyboard and mouse. OSStatus ISpInit(...), and the
// element calls a program makes before it.
B32_THUNK(_ISpInit) { c.ret(uint32_t(int32_t(-30440))); }  // kISpInternalErr
B32_THUNK(_ISpElement_NewVirtualFromNeeds) { c.ret(uint32_t(int32_t(-30440))); }
B32_THUNK(_ISpElementList_New) { c.ret(uint32_t(int32_t(-30440))); }
