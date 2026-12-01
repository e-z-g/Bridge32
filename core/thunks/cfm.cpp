// The Code Fragment Manager's calls a CFM program makes itself (Miles Carbon Library finds Sound Manager functions
// this way): connections by name to the fragments Runtime loaded (core/loader/Pef.h) and to the system libraries
// Bridge32's own functions stand in for, and symbols through them.
#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"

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
    uint32_t connection = c.rt.cfmConnect(name);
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

// long CallUniversalProc(UniversalProcPtr, ProcInfoType, ...): on PowerPC a routine descriptor is the procedure
// itself (NewRoutineDescriptor), so it is called with the arguments that follow, up to eight words.
B32_THUNK(_CallUniversalProc) {
    GuestAddr proc = c.args.ptr();
    c.args.u32();
    std::vector<uint32_t> words;
    for (int i = 0; i < 8; i++) words.push_back(c.args.u32());
    c.ret(proc ? uint32_t(c.cpu.call(proc, words)) : 0);
}
// Boolean NavServicesCanRun(void): Navigation Services' dialogs aren't here.
B32_THUNK(_NavServicesCanRun) { c.ret(0); }
// InputSprocket: not here, so a program falls back to the keyboard and mouse. OSStatus ISpInit(...), and the
// element calls a program makes before it.
B32_THUNK(_ISpInit) { c.ret(uint32_t(int32_t(-30440))); }  // kISpInternalErr
B32_THUNK(_ISpElement_NewVirtualFromNeeds) { c.ret(uint32_t(int32_t(-30440))); }
B32_THUNK(_ISpElementList_New) { c.ret(uint32_t(int32_t(-30440))); }
