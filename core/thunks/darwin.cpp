// Darwin below the C library: atomics and spin locks, dyld's image list, and
// the Mach calls that crash reporters and analytics SDKs make at launch.
// Crash reporters (PLCrashReporter and friends) set up exception ports and
// read thread state; those calls fail with KERN_FAILURE, and the reporters
// give up quietly. Guest memory is all in one region, so vm_read_overwrite
// is a copy and vm_protect has nothing to do.

#include <pwd.h>
#include <sysdir.h>
#include "Format.h"
#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/mem/Layout.h"
#include "core/thunks/Threads.h"
#if defined(B32_GUEST_MAC) && !defined(B32_GUEST_PPC)
#include "core/arch/i386/X86Cpu.h"
#endif

#include <langinfo.h>
#include <mach/clock.h>
#include <mach/mach.h>
#include <mach/mach_error.h>
#include <mach/mach_vm.h>
#include <map>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>
#include <sys/random.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cmath>
#include <complex>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <cwctype>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace {
// The guest's words are in its byte order, so each operation goes through
// GuestMemory's atomics, which convert around the host's.
uint32_t addTo(Call &c, GuestAddr word, int32_t amount) {
    return c.mem.atomicUpdate<uint32_t>(word, [&](uint32_t v) { return v + uint32_t(amount); }) + uint32_t(amount);
}
}  // namespace

// --- OSAtomic and OSSpinLock --------------------------------------------------------------------

// int32_t OSAtomicAdd32(int32_t amount, volatile int32_t *value): returns the new value.
B32_THUNK(_OSAtomicAdd32) {
    int32_t amount = c.args.i32();
    c.ret(addTo(c, c.args.ptr(), amount));
}
B32_THUNK(_OSAtomicAdd32Barrier) {
    int32_t amount = c.args.i32();
    c.ret(addTo(c, c.args.ptr(), amount));
}
B32_THUNK(_OSAtomicIncrement32Barrier) { c.ret(addTo(c, c.args.ptr(), 1)); }
B32_THUNK(_OSAtomicDecrement32Barrier) { c.ret(addTo(c, c.args.ptr(), -1)); }
B32_THUNK(_OSAtomicIncrement32) { c.ret(addTo(c, c.args.ptr(), 1)); }
B32_THUNK(_OSAtomicDecrement32) { c.ret(addTo(c, c.args.ptr(), -1)); }
B32_THUNK(_OSAtomicAnd32Barrier) {
    uint32_t mask = c.args.u32();
    c.ret(c.mem.atomicUpdate<uint32_t>(c.args.ptr(), [&](uint32_t v) { return v & mask; }) & mask);
}
B32_THUNK(_OSAtomicOr32Barrier) {
    uint32_t mask = c.args.u32();
    c.ret(c.mem.atomicUpdate<uint32_t>(c.args.ptr(), [&](uint32_t v) { return v | mask; }) | mask);
}
B32_THUNK(_OSAtomicAnd32) {
    uint32_t mask = c.args.u32();
    c.ret(c.mem.atomicUpdate<uint32_t>(c.args.ptr(), [&](uint32_t v) { return v & mask; }) & mask);
}
B32_THUNK(_OSAtomicOr32) {
    uint32_t mask = c.args.u32();
    c.ret(c.mem.atomicUpdate<uint32_t>(c.args.ptr(), [&](uint32_t v) { return v | mask; }) | mask);
}

// bool OSAtomicCompareAndSwap32(int32_t old, int32_t new, volatile int32_t *value),
// and the pointer, int and long flavors, which are all 32-bit in the guest.
#define B32_ATOMIC_CAS(symbol)                                                           \
    B32_THUNK(symbol) {                                                                  \
        uint32_t expected = c.args.u32(), desired = c.args.u32();                        \
        c.ret(c.mem.atomicCompareExchange<uint32_t>(c.args.ptr(), expected, desired) ? 1 : 0); \
    }
B32_ATOMIC_CAS(_OSAtomicCompareAndSwap32)
B32_ATOMIC_CAS(_OSAtomicCompareAndSwap32Barrier)
B32_ATOMIC_CAS(_OSAtomicCompareAndSwapPtr)
B32_ATOMIC_CAS(_OSAtomicCompareAndSwapPtrBarrier)
B32_ATOMIC_CAS(_OSAtomicCompareAndSwapInt)
B32_ATOMIC_CAS(_OSAtomicCompareAndSwapIntBarrier)
B32_ATOMIC_CAS(_OSAtomicCompareAndSwapLong)
B32_ATOMIC_CAS(_OSAtomicCompareAndSwapLongBarrier)
// BOOL objc_atomicCompareAndSwapPtr(id predicate, id replacement, volatile id *location) and the rest:
// the same, with no collector to tell.
B32_ATOMIC_CAS(_objc_atomicCompareAndSwapPtr)
B32_ATOMIC_CAS(_objc_atomicCompareAndSwapPtrBarrier)
B32_ATOMIC_CAS(_objc_atomicCompareAndSwapGlobal)
B32_ATOMIC_CAS(_objc_atomicCompareAndSwapGlobalBarrier)
B32_ATOMIC_CAS(_objc_atomicCompareAndSwapInstanceVariable)
B32_ATOMIC_CAS(_objc_atomicCompareAndSwapInstanceVariableBarrier)

B32_THUNK(_OSMemoryBarrier) { std::atomic_thread_fence(std::memory_order_seq_cst); }

// OSSpinLock is an int32_t: 0 unlocked.
B32_THUNK(_OSSpinLockLock) {
    GuestAddr lock = c.args.ptr();
    while (!c.mem.atomicCompareExchange<uint32_t>(lock, 0, 1)) std::this_thread::yield();
}
B32_THUNK(_OSSpinLockTry) { c.ret(c.mem.atomicCompareExchange<uint32_t>(c.args.ptr(), 0, 1) ? 1 : 0); }
B32_THUNK(_OSSpinLockUnlock) { c.mem.atomicStore<uint32_t>(c.args.ptr(), 0); }
// The older names of the same spin lock (_spin_lock, _spin_unlock, _spin_lock_try: Spectre).
B32_THUNK(__spin_lock) { thunk__OSSpinLockLock(c); }
B32_THUNK(__spin_lock_try) { thunk__OSSpinLockTry(c); }
B32_THUNK(__spin_unlock) { thunk__OSSpinLockUnlock(c); }

// --- dyld's image list: the app, then the guest libraries -------------------------------------------

B32_THUNK(__dyld_image_count) { c.ret(uint32_t(c.rt.imageCount())); }
B32_THUNK(__dyld_get_image_header) {
    uint32_t i = c.args.u32();
    c.ret(i < c.rt.imageCount() ? c.rt.imageAt(i).base : 0);
}
// const struct mach_header *_dyld_get_image_header_containing_address(const void *) (10.5 dyld.h): the image whose
// range holds the address, else NULL (Lobster Petting).
B32_THUNK(__dyld_get_image_header_containing_address) {
    GuestAddr address = c.args.ptr();
    for (size_t i = 0; i < c.rt.imageCount(); i++) {
        const auto &image = c.rt.imageAt(i);
        if (address >= image.base && address < image.end) return c.ret(image.base);
    }
    c.ret(0);
}
// NSObjectFileImage and NSModule: a bundle loaded by the old calls, from a file or from memory (Steam's CEG stub
// decrypts its DRM bundle into vm_allocate memory and links it with these). Bridge32's loader reads files, so bytes
// from memory are written to ~/Library/Application Support/Bridge32/From memory/<checksum>.bundle first. An object
// file image is a number standing for its file; a module is the loader's library handle.
namespace {
std::mutex objectImagesLock;
std::map<uint32_t, std::string> objectImages;
uint32_t nextObjectImage = 1;
uint32_t lastLinkedModule = 0;
GuestAddr cegSteam = 0;
uint32_t newObjectImage(const std::string &path) {
    std::lock_guard guard(objectImagesLock);
    objectImages[nextObjectImage] = path;
    return nextObjectImage++;
}
}  // namespace
// NSObjectFileImageReturnCode NSCreateObjectFileImageFromMemory(const void *address, size_t size, NSObjectFileImage *)
B32_THUNK(_NSCreateObjectFileImageFromMemory) {
    GuestAddr address = c.args.ptr();
    uint32_t size = c.args.u32();
    GuestAddr out = c.args.ptr();
    // A universal image (big-endian fat_header and fat_arch records, fat.h) has a part for each processor: the one for the guest's. SuperCard's externals are universal bundles.
    auto big = [&](uint32_t at) {
        const uint8_t *b = c.mem.ptr<uint8_t>(address + at);
        return uint32_t(b[0]) << 24 | uint32_t(b[1]) << 16 | uint32_t(b[2]) << 8 | b[3];
    };
    if (size >= 8 && big(0) == 0xcafebabe) {
#if defined(B32_GUEST_BIG_ENDIAN)
        constexpr uint32_t kProcessor = 18;  // CPU_TYPE_POWERPC
#else
        constexpr uint32_t kProcessor = 7;  // CPU_TYPE_X86
#endif
        for (uint32_t i = 0, count = big(4); i < count && 28 + uint64_t(i) * 20 <= size; i++) {
            const uint32_t record = 8 + i * 20, offset = big(record + 8), length = big(record + 12);
            if (big(record) != kProcessor || uint64_t(offset) + length > size) continue;
            address += offset, size = length;
            break;
        }
    }
    if (size < 4 || c.mem.read<uint32_t>(address) != 0xfeedface) return c.ret(2);  // NSObjectFileImageInappropriateFile
    const uint8_t *bytes = c.mem.ptr<uint8_t>(address);
    uint64_t sum = 1469598103934665603ull;  // FNV-1a
    for (uint32_t i = 0; i < size; i++) sum = (sum ^ bytes[i]) * 1099511628211ull;
    const char *home = getenv("HOME");
    std::string folder = std::string(home ? home : "") + "/Library/Application Support/Bridge32/From memory";
    for (size_t at = 0; (at = folder.find('/', at + 1)) != std::string::npos;) mkdir(folder.substr(0, at).c_str(), 0755);
    mkdir(folder.c_str(), 0755);
    char name[40];
    snprintf(name, sizeof name, "/%016llx.bundle", (unsigned long long)sum);
    std::string path = folder + name;
    struct stat st;
    if (stat(path.c_str(), &st) != 0 || st.st_size != off_t(size)) {
        FILE *f = fopen(path.c_str(), "wb");
        if (!f || fwrite(bytes, 1, size, f) != size) {
            if (f) fclose(f);
            log("NSCreateObjectFileImageFromMemory: could not write %s", path.c_str());
            return c.ret(4);  // NSObjectFileImageAccess
        }
        fclose(f);
    }
    log("NSCreateObjectFileImageFromMemory(0x%08x, %u bytes): written to %s", address, size, path.c_str());
    if (out) c.mem.write<uint32_t>(out, newObjectImage(path));
    c.ret(1);  // NSObjectFileImageSuccess
}
// NSObjectFileImageReturnCode NSCreateObjectFileImageFromFile(const char *path, NSObjectFileImage *)
B32_THUNK(_NSCreateObjectFileImageFromFile) {
    std::string path = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (access(path.c_str(), R_OK) != 0) return c.ret(4);
    if (out) c.mem.write<uint32_t>(out, newObjectImage(path));
    c.ret(1);
}
// bool NSDestroyObjectFileImage(NSObjectFileImage)
B32_THUNK(_NSDestroyObjectFileImage) {
    std::lock_guard guard(objectImagesLock);
    objectImages.erase(c.args.u32());
    c.ret(1);
}
// NSModule NSLinkModule(NSObjectFileImage, const char *moduleName, uint32_t options)
B32_THUNK(_NSLinkModule) {
    uint32_t image = c.args.u32();
    GuestAddr moduleName = c.args.ptr();
    std::string path;
    {
        std::lock_guard guard(objectImagesLock);
        if (auto it = objectImages.find(image); it != objectImages.end()) path = it->second;
    }
    uint32_t handle = path.empty() ? 0 : c.rt.openLibrary(path, c.cpu);
    if (handle) lastLinkedModule = handle;
    log("NSLinkModule(%s as \"%s\") -> %u", path.c_str(), moduleName ? c.mem.cstr(moduleName) : "", handle);
    c.ret(handle);
}
// NSSymbol NSLookupSymbolInModule(NSModule, const char *name): the symbol is its address.
B32_THUNK(_NSLookupSymbolInModule) {
    uint32_t module = c.args.u32();
    std::string name = c.mem.cstr(c.args.ptr());
    GuestAddr found = c.rt.librarySymbol(module, name);
    // Steam's CEG stub passes 0 for the module it has just linked: the module linked last is searched then.
    if (!found && lastLinkedModule && module != lastLinkedModule) found = c.rt.librarySymbol(lastLinkedModule, name);
    if (!found) log("NSLookupSymbolInModule(%u, %s): not found", module, name.c_str());
    // The DRM bundle's entry, for a program whose symbol pointers Bridge32 kept (Runtime::restoreAfterCeg): called
    // through a stand-in that puts them back after it.
    if (found && name == "_steam" && c.rt.cegKept()) {
        cegSteam = found;
        found = c.rt.thunks().stubFor("__b32_ceg_steam");
    }
    c.ret(found);
}
// int _steam(const GlobalsAndStrings *) of Steam's CEG bundle, which decrypts the program's text and data in place:
// run, then the program's symbol pointers written back as Bridge32 bound them.
B32_THUNK(__b32_ceg_steam) {
    GuestAddr globals = c.args.ptr();
    uint32_t result = uint32_t(c.cpu.call(cegSteam, {globals}));
    c.rt.restoreAfterCeg();
    log("Steam's CEG bundle returned %d; the program's symbol pointers written back", int32_t(result));
    c.ret(result);
}
// bool NSUnLinkModule(NSModule, uint32_t options): the library stays loaded.
B32_THUNK(_NSUnLinkModule) { c.ret(1); }
// const struct mach_header *NSAddImage(const char *path, uint32_t options): the old way of loading a library
// (py2app's start-up, gw0rp's). A system library is the host's, standing as a small header of its own; any other
// goes through dlopen's loader and is answered with its image's header.
namespace {
std::map<GuestAddr, std::string> systemImages;  // a stand-in header for each system library asked for
}  // namespace
B32_THUNK(_NSAddImage) {
    std::string path = c.mem.cstr(c.args.ptr());
    if (getenv("B32_TRACE_LOOKUP")) log("NSAddImage(%s)", path.c_str());
    c.args.u32();
    GuestAddr header = 0;
    if (path.rfind("/System/", 0) == 0 || path.rfind("/usr/lib/", 0) == 0) {
        for (const auto &[at, name] : systemImages)
            if (name == path) header = at;
        if (!header) {
            header = c.heap.calloc(1, 32);
            c.mem.write<uint32_t>(header, 0xfeedface);
            c.mem.write<uint32_t>(header + 4, 7);  // CPU_TYPE_X86
            systemImages[header] = path;
        }
    } else if (c.rt.openLibrary(path, c.cpu)) {
        for (size_t i = 0; i < c.rt.imageCount(); i++)
            if (c.rt.imageAt(i).path == path || c.rt.imageAt(i).installName == path) header = c.rt.imageAt(i).base;
        if (!header && c.rt.imageCount() > 1) header = c.rt.imageAt(c.rt.imageCount() - 1).base;
    }
    log("NSAddImage(%s) -> 0x%08x", path.c_str(), header);
    c.ret(header);
}
// NSSymbol NSLookupSymbolInImage(const struct mach_header *, const char *name, uint32_t options): the symbol is
// its address. In a system library's stand-in, the host's thunks and constants; in a guest image, its exports.
// void __sinit(void): libc's stdio set-up (its streams), which a PowerPC program's C++ runtime calls first
// (REALbasic's rbframework); the host's stdio is set up already.
B32_THUNK(___sinit) {}
namespace {
// A symbol in the image whose header is given: a guest image's own export first (every REALbasic plugin exports
// REALPluginMain, and a lookup in all images gave each plugin the first one's: Walking Stick's fifteen plugins all
// ran RBQT's, and "Picture.DrawPictureMBS" was never registered); in a system library's stand-in, the host's thunks
// and constants.
GuestAddr symbolInImage(Call &c, GuestAddr header, const std::string &name) {
    for (size_t i = 0; i < c.rt.imageCount(); i++) {
        const auto &image = c.rt.imageAt(i);
        if (image.base != header) continue;
        if (auto it = image.exports.find(name); it != image.exports.end()) return it->second;
    }
    return c.rt.lookUp(name, !systemImages.count(header));
}
}  // namespace
B32_THUNK(_NSLookupSymbolInImage) {
    GuestAddr header = c.args.ptr();
    std::string name = c.mem.cstr(c.args.ptr());
    c.args.u32();
    GuestAddr found = symbolInImage(c, header, name);
    // SBCL's dlopen shim looks up "" to have an image's symbols bound.
    if (!found && !name.empty()) log("NSLookupSymbolInImage(%s): not found", name.c_str());
    c.ret(found);
}
// bool NSIsSymbolNameDefinedInImage(const struct mach_header *, const char *name)
B32_THUNK(_NSIsSymbolNameDefinedInImage) {
    GuestAddr header = c.args.ptr();
    c.ret(symbolInImage(c, header, c.mem.cstr(c.args.ptr())) ? 1u : 0u);
}
B32_THUNK(_NSAddressOfSymbol) { c.ret(c.args.ptr()); }
// bool NSIsSymbolNameDefinedWithHint(const char *, const char *libraryHint), NSIsSymbolNameDefined(const char *)
B32_THUNK(_NSIsSymbolNameDefinedWithHint) { c.ret(c.rt.lookUp(c.mem.cstr(c.args.ptr())) ? 1u : 0u); }
B32_THUNK(_NSIsSymbolNameDefined) {
    std::string name = c.mem.cstr(c.args.ptr());
    GuestAddr found = c.rt.lookUp(name);
    if (!found) log("NSIsSymbolNameDefined(%s): no", name.c_str());
    c.ret(found ? 1u : 0u);
}
// void NSLinkEditError(NSLinkEditErrors *, int *errorNumber, const char **fileName, const char **errorString): what
// the last failed call above left, which here is nothing (NSLinkEditOtherError 0, empty strings); SBCL reports it.
B32_THUNK(_NSLinkEditError) {
    GuestAddr kind = c.args.ptr(), number = c.args.ptr(), file = c.args.ptr(), message = c.args.ptr();
    static GuestAddr empty = 0;
    if (!empty) empty = c.heap.calloc(1, 4);
    if (kind) c.mem.write<uint32_t>(kind, 0);
    if (number) c.mem.write<uint32_t>(number, 0);
    if (file) c.mem.write<uint32_t>(file, empty);
    if (message) c.mem.write<uint32_t>(message, empty);
}
// NSSymbol NSLookupAndBindSymbolWithHint(const char *, const char *), NSLookupAndBindSymbol(const char *)
B32_THUNK(_NSLookupAndBindSymbolWithHint) { c.ret(c.rt.lookUp(c.mem.cstr(c.args.ptr()))); }
B32_THUNK(_NSLookupAndBindSymbol) {
    std::string name = c.mem.cstr(c.args.ptr());
    GuestAddr found = c.rt.lookUp(name);
    if (getenv("B32_TRACE_LOOKUP")) log("NSLookupAndBindSymbol(%s) -> 0x%08x (darwin.cpp)", name.c_str(), found);
    c.ret(found);
}
// NSModule NSModuleForSymbol(NSSymbol): an NSSymbol here is the symbol's address (NSAddressOfSymbol above), and the
// module is the guest image that holds it, named by its header's address. Python 2's getpath.c (2.5, WITH_NEXT_FRAMEWORK)
// finds its framework this way, NSModuleForSymbol(NSLookupAndBindSymbol("_Py_Initialize")) and then
// NSLibraryNameForModule: py2app's programs, Ren'Py's games among them. 0 for an address in no guest image (a thunk).
B32_THUNK(_NSModuleForSymbol) {
    GuestAddr symbol = c.args.ptr();
    for (size_t i = 0; i < c.rt.imageCount(); i++) {
        const auto &image = c.rt.imageAt(i);
        if (symbol >= image.base && symbol < image.end) return c.ret(image.base);
    }
    log("NSModuleForSymbol(0x%08x): in no guest image", symbol);
    c.ret(0);
}
// const char *NSLibraryNameForModule(NSModule), NSNameOfModule(NSModule): the image's path (the same for a library
// as for a module here), NULL for no image.
namespace {
GuestAddr moduleName(Call &c, GuestAddr module) {
    for (size_t i = 0; module && i < c.rt.imageCount(); i++) {
        const auto &image = c.rt.imageAt(i);
        if (image.base == module) return c.rt.internString(image.path);
    }
    return 0;
}
}  // namespace
B32_THUNK(_NSLibraryNameForModule) { c.ret(moduleName(c, c.args.ptr())); }
B32_THUNK(_NSNameOfModule) { c.ret(moduleName(c, c.args.ptr())); }
namespace {
// The section named, in the 32-bit Mach-O whose header is at `header` in guest memory: the address of its
// struct section (68 bytes: sectname, segname, addr, size, ...) among the load commands, or 0.
GuestAddr findSection(Call &c, GuestAddr header, const char *segment, const char *section) {
    if (!header || c.mem.read<uint32_t>(header) != 0xfeedface) return 0;
    uint32_t count = c.mem.read<uint32_t>(header + 16);
    GuestAddr command = header + 28;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t cmd = c.mem.read<uint32_t>(command), size = c.mem.read<uint32_t>(command + 4);
        if (cmd == 1 /* LC_SEGMENT */) {
            uint32_t sections = c.mem.read<uint32_t>(command + 48);
            for (uint32_t k = 0; k < sections; k++) {
                GuestAddr s = command + 56 + k * 68;
                if (std::strncmp(c.mem.ptr<char>(s), section, 16) == 0 && std::strncmp(c.mem.ptr<char>(s + 16), segment, 16) == 0)
                    return s;
            }
        }
        if (!size) break;
        command += size;
    }
    return 0;
}
}  // namespace
// const struct section *getsectbynamefromheader(const struct mach_header *, const char *seg, const char *sect)
B32_THUNK(_getsectbynamefromheader) {
    GuestAddr header = c.args.ptr();
    const char *segment = c.mem.cstr(c.args.ptr());
    const char *name = c.mem.cstr(c.args.ptr());
    GuestAddr s = findSection(c, header, segment, name);
    // A section smaller than a pointer is not found. It can hold no pointer, and old garbage collectors (Unity 2.x's
    // Mono) round a root's ends inward to whole words, which turns libunwind's one-byte __bss at an odd address into
    // a range running backwards, scanned as a huge one into unmapped memory.
    if (s && c.mem.read<uint32_t>(s + 36) < 4) s = 0;
    static const bool trace = getenv("B32_TRACE_GC") != nullptr;
    if (trace && s)
        log("getsectbynamefromheader(0x%08x, %s, %s): addr 0x%08x size 0x%x", header, segment, name, c.mem.read<uint32_t>(s + 32),
            c.mem.read<uint32_t>(s + 36));
    c.ret(s);
}
// const struct section *getsectbyname(const char *seg, const char *sect): in the main program
B32_THUNK(_getsectbyname) {
    const char *segment = c.mem.cstr(c.args.ptr());
    c.ret(findSection(c, c.rt.imageAt(0).base, segment, c.mem.cstr(c.args.ptr())));
}
// const struct segment_command *getsegbyname(const char *seg): the main program's LC_SEGMENT of that name among its
// load commands (segname at 8), or 0 (BlitzMax's collector reads __DATA's range from it: Invaders Corruption).
B32_THUNK(_getsegbyname) {
    const char *segment = c.mem.cstr(c.args.ptr());
    GuestAddr header = c.rt.imageAt(0).base;
    if (!header || c.mem.read<uint32_t>(header) != 0xfeedface) return c.ret(0);
    uint32_t count = c.mem.read<uint32_t>(header + 16);
    GuestAddr command = header + 28;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t cmd = c.mem.read<uint32_t>(command), size = c.mem.read<uint32_t>(command + 4);
        if (cmd == 1 /* LC_SEGMENT */ && std::strncmp(c.mem.ptr<char>(command + 8), segment, 16) == 0) return c.ret(command);
        if (!size) break;
        command += size;
    }
    c.ret(0);
}
// char *getsectdata(const char *seg, const char *sect, unsigned long *size): the main program's section's
// address, as linked, and its size
B32_THUNK(_getsectdata) {
    const char *segment = c.mem.cstr(c.args.ptr());
    const char *name = c.mem.cstr(c.args.ptr());
    GuestAddr size = c.args.ptr();
    GuestAddr s = findSection(c, c.rt.imageAt(0).base, segment, name);
    if (size) c.mem.write<uint32_t>(size, s ? c.mem.read<uint32_t>(s + 36) : 0);
    c.ret(s ? c.mem.read<uint32_t>(s + 32) : 0);
}
B32_THUNK(__dyld_get_image_name) {
    uint32_t i = c.args.u32();
    c.ret(i < c.rt.imageCount() ? c.rt.internString(c.rt.imageAt(i).path) : 0);
}
B32_THUNK(__dyld_get_image_vmaddr_slide) {
    uint32_t i = c.args.u32();
    c.ret(i < c.rt.imageCount() ? c.rt.imageAt(i).slide : 0);
}
// void _dyld_register_func_for_add_image(void (*)(const struct mach_header *, intptr_t slide)):
// called right away for the images already loaded.
B32_THUNK(__dyld_register_func_for_add_image) {
    GuestAddr fn = c.args.ptr();
    static const bool trace = getenv("B32_TRACE_GC") != nullptr;
    for (size_t i = 0; i < c.rt.imageCount(); i++) {
        if (trace) log("add-image callback: header 0x%08x slide 0x%08x %s", c.rt.imageAt(i).base, c.rt.imageAt(i).slide, c.rt.imageAt(i).path.c_str());
        c.cpu.call(fn, {c.rt.imageAt(i).base, c.rt.imageAt(i).slide});
    }
}
// uint8_t *getsectiondata(const struct mach_header *, const char *segname, const char *sectname,
//                         unsigned long *size): the section's slid address.
B32_THUNK(_getsectiondata) {
    GuestAddr header = c.args.ptr();
    std::string segname = c.mem.cstr(c.args.ptr()), sectname = c.mem.cstr(c.args.ptr());
    GuestAddr sizeOut = c.args.ptr();
    for (size_t i = 0; i < c.rt.imageCount(); i++) {
        const Image &image = c.rt.imageAt(i);
        if (image.base != header) continue;
        if (const Section *s = image.section(segname.c_str(), sectname.c_str())) {
            if (sizeOut) c.mem.write<uint32_t>(sizeOut, s->size);
            c.ret(s->addr);
            return;
        }
        break;
    }
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, 0);
    c.ret(0);
}
B32_THUNK(__dyld_register_func_for_remove_image) {}
// bool _dyld_find_unwind_sections(void *addr, struct dyld_unwind_sections *info): the image holding the address,
// with its __TEXT,__eh_frame and __TEXT,__unwind_info (five words: mh, dwarf_section, its length,
// compact_unwind_section, its length), for a guest build of libunwind throwing C++ exceptions.
B32_THUNK(__dyld_find_unwind_sections) {
    GuestAddr addr = c.args.ptr(), info = c.args.ptr();
    for (size_t i = 0; i < c.rt.imageCount(); i++) {
        const Image &image = c.rt.imageAt(i);
        if (addr < image.base || addr >= image.end) continue;
        const Section *dwarf = image.section("__TEXT", "__eh_frame");
        const Section *compact = image.section("__TEXT", "__unwind_info");
        c.mem.write<uint32_t>(info, image.base);
        c.mem.write<uint32_t>(info + 4, dwarf ? dwarf->addr : 0);
        c.mem.write<uint32_t>(info + 8, dwarf ? dwarf->size : 0);
        c.mem.write<uint32_t>(info + 12, compact ? compact->addr : 0);
        c.mem.write<uint32_t>(info + 16, compact ? compact->size : 0);
        c.ret(1);
        return;
    }
    c.ret(0);
}
B32_THUNK(_getsectdatafromheader_64) { c.ret(0); }  // the guest has no 64-bit images

// const struct mach_header *_NSGetMachExecuteHeader(void): the program's own header, where it was loaded.
B32_THUNK(__NSGetMachExecuteHeader) { c.ret(c.rt.imageCount() ? c.rt.imageAt(0).base : 0); }
// int _NSGetExecutablePath(char *buf, uint32_t *bufsize)
B32_THUNK(__NSGetExecutablePath) {
    GuestAddr buf = c.args.ptr(), size = c.args.ptr();
    const std::string &path = c.rt.image().path;
    if (c.mem.read<uint32_t>(size) < path.size() + 1) {
        c.mem.write<uint32_t>(size, uint32_t(path.size() + 1));
        c.ret(uint32_t(-1));
        return;
    }
    c.mem.copyIn(buf, path.c_str(), path.size() + 1);
    c.ret(0);
}

B32_THUNK(_getprogname) {
    const std::string &path = c.rt.image().path;
    c.ret(c.rt.internString(path.substr(path.rfind('/') + 1)));
}

// const NXArchInfo *NXGetLocalArchInfo(void): the guest's CPU, an armv7, an i386 or a PowerPC 7400.
// NXArchInfo is { name, cputype, cpusubtype, byteorder, description }.
B32_THUNK(_NXGetLocalArchInfo) {
#if defined(B32_GUEST_PPC)
    constexpr const char *kName = "ppc7400", *kDescription = "PowerPC 7400";
    constexpr uint32_t kType = 18, kSubtype = 10, kOrder = 2;  // NX_BigEndian
#elif defined(B32_GUEST_I386)
    constexpr const char *kName = "i386", *kDescription = "Intel 80x86";
    constexpr uint32_t kType = 7, kSubtype = 3, kOrder = 1;
#else
    constexpr const char *kName = "armv7", *kDescription = "arm v7";
    constexpr uint32_t kType = 12, kSubtype = 9, kOrder = 1;   // NX_LittleEndian
#endif
    static GuestAddr info = [&] {
        GuestAddr p = c.heap.calloc(1, 20);
        c.mem.write<uint32_t>(p, c.rt.internString(kName));
        c.mem.write<uint32_t>(p + 4, kType);
        c.mem.write<uint32_t>(p + 8, kSubtype);
        c.mem.write<uint32_t>(p + 12, kOrder);
        c.mem.write<uint32_t>(p + 16, c.rt.internString(kDescription));
        return p;
    }();
    c.ret(info);
}

// --- Mach ----------------------------------------------------------------------------------------

#define B32_MACH_FAILS(symbol) \
    B32_THUNK(symbol) { c.ret(KERN_FAILURE); }
B32_MACH_FAILS(_task_swap_exception_ports)
#if !defined(B32_GUEST_MAC)  // the Mac's are in macos.cpp
B32_MACH_FAILS(_task_get_exception_ports)
B32_MACH_FAILS(_task_set_exception_ports)
#endif
B32_MACH_FAILS(_thread_swap_exception_ports)
B32_MACH_FAILS(_thread_get_exception_ports)
#if !defined(B32_GUEST_MAC)  // the Mac's are in macos.cpp
B32_MACH_FAILS(_thread_set_exception_ports)
#endif
#if !defined(B32_GUEST_MAC)  // the Mac's are in macos.cpp
B32_MACH_FAILS(_mach_port_allocate)
#endif
#if !defined(B32_GUEST_MAC)  // the Mac's are in macos.cpp
B32_MACH_FAILS(_mach_port_insert_right)
#endif
B32_MACH_FAILS(_mach_port_mod_refs)
#if !defined(B32_GUEST_MAC)  // the Mac's are in macos.cpp
B32_MACH_FAILS(_mach_port_move_member)
#endif
B32_MACH_FAILS(_mach_port_request_notification)
#if !defined(B32_GUEST_MAC)  // the Mac's are in macos.cpp
B32_MACH_FAILS(_mach_msg)
#endif
B32_MACH_FAILS(_exception_raise)
B32_MACH_FAILS(_exception_raise_state)
B32_MACH_FAILS(_exception_raise_state_identity)
// kern_return_t task_info(task_t, task_flavor_t, task_info_t out, mach_msg_type_number_t *count): TASK_BASIC_INFO_32 (4,
// 8 words) and TASK_BASIC_INFO_64 (5, 10 words, packed to 4 bytes; mach/task_info.h) of this program: the memory mapped
// for it, what the host's process has resident of that, and the CPU time. SuperCard measures its free memory with it
// and gave up at start (Molecular Mayhem). Other flavors fail.
B32_THUNK(_task_info) {
    c.args.u32();
    int32_t flavor = c.args.i32();
    GuestAddr out = c.args.ptr(), count = c.args.ptr();
    const bool wide = flavor == 5;
    const uint32_t words = wide ? 10 : 8;
    if ((flavor != 4 && !wide) || !out || !count || c.mem.read<uint32_t>(count) < words) return c.ret(KERN_FAILURE);
    uint64_t mapped = 0;
    for (uint64_t at = 0; at < GuestMemory::kSize; at += GuestMemory::kPageSize)
        if (c.mem.isMapped(GuestAddr(at))) mapped += GuestMemory::kPageSize;
    mach_task_basic_info host = {};
    mach_msg_type_number_t hostCount = MACH_TASK_BASIC_INFO_COUNT;
    kern_return_t result = ::task_info(mach_task_self(), MACH_TASK_BASIC_INFO, reinterpret_cast<task_info_t>(&host), &hostCount);
    if (result != KERN_SUCCESS) return c.ret(uint32_t(result));
    const uint64_t resident = std::min<uint64_t>(host.resident_size, mapped);
    GuestAddr at = out;
    auto word = [&](uint32_t value) { c.mem.write<uint32_t>(at, value), at += 4; };
    auto size = [&](uint64_t value) {
        if (wide) c.mem.write<uint64_t>(at, value), at += 8;
        else word(uint32_t(value));
    };
    word(0);
    size(mapped);
    size(resident);
    word(uint32_t(host.user_time.seconds)), word(uint32_t(host.user_time.microseconds));
    word(uint32_t(host.system_time.seconds)), word(uint32_t(host.system_time.microseconds));
    word(uint32_t(host.policy));
    c.mem.write<uint32_t>(count, words);
    c.ret(KERN_SUCCESS);
}
B32_MACH_FAILS(_mach_make_memory_entry_64)
// Mirrored mappings (TPCircularBuffer's ring buffers) can't be made in guest
// memory; the callers give up on the buffer.
B32_MACH_FAILS(_vm_remap)
// Crash reporters walking the address space find nothing to walk.
B32_MACH_FAILS(_vm_region_recurse_64)
B32_MACH_FAILS(_vm_read)
B32_THUNK(_mach_port_deallocate) { c.ret(KERN_SUCCESS); }
// mach_port_t mach_task_self(void): the function System.framework exports beside the mach_task_self_ variable the
// macro reads (Bubble Trouble's CFM code looks it up by name and stops without it).
B32_THUNK(_mach_task_self) { c.ret(mach_task_self()); }
// kern_return_t task_get_special_port(task_t, int which, mach_port_t *): the host's own (TASK_BOOTSTRAP_PORT 4 is what
// task_get_bootstrap_port asks for). Port names are 32 bits on both sides.
B32_THUNK(_task_get_special_port) {
    c.args.u32();
    int which = c.args.i32();
    GuestAddr out = c.args.ptr();
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = task_get_special_port(mach_task_self(), which, &port);
    if (out) c.mem.write<uint32_t>(out, port);
    c.ret(uint32_t(kr));
}
// kern_return_t bootstrap_register(mach_port_t bootstrap, name_t, mach_port_t): long deprecated, so the host's
// bootstrap server isn't told; in a process another guest process started, the name goes to that process, whose
// bootstrap_look_up finds it (machlink.cpp: Cider's wineserver). Either way the answer is success. Allegro 4's osx_bootstrap_ok registers
// "bootstrap-ok-test" to learn whether it may use NSApplication (src/macosx/system.m, 4.4 branch) and won't start
// unless it can (Liquid War, Garden of Coloured Lights, Zelda Classic, Wizball and others).
B32_THUNK(_bootstrap_register) {
    c.args.u32();
    std::string name = c.mem.cstr(c.args.ptr());
    [[maybe_unused]] uint32_t port = c.args.u32();
#if defined(B32_GUEST_MAC)
    machLinkNoteRuntime(c.rt);
    if (machLinkRegister(name, port)) {
        log("bootstrap_register(%s): told the process that started this one", name.c_str());
        return c.ret(0);
    }
#endif
    log("bootstrap_register(%s): not registered; success", name.c_str());
    c.ret(0);
}
B32_THUNK(_mach_thread_self) { c.ret(mach_thread_self()); }
B32_THUNK(_mach_host_self) { c.ret(mach_host_self()); }
B32_THUNK(_mach_error_string) { c.ret(c.rt.internString(::mach_error_string(c.args.i32()))); }

// Guest threads for garbage collectors (Boehm's, in Unity's Mono), which
// stop the world with task_threads, thread_suspend and thread_get_state. The
// ports are the host threads' own, as mach_thread_self returns them.

static GuestAddr vmAllocate(Call &c, uint32_t size, uint32_t alignment = 4096);
static Cpu *guestThread(uint32_t port) { return Cpu::forThread(port); }

// kern_return_t task_threads(task_t, thread_act_array_t *list, mach_msg_type_number_t *count):
// the list is vm_allocate memory, which the caller vm_deallocates.
B32_THUNK(_task_threads) {
    c.args.u32();
    GuestAddr listOut = c.args.ptr(), countOut = c.args.ptr();
    std::vector<uint32_t> ports = Cpu::threadPorts();
    GuestAddr list = vmAllocate(c, uint32_t(ports.size()) * 4);
    for (size_t i = 0; i < ports.size(); i++) c.mem.write<uint32_t>(list + uint32_t(i) * 4, ports[i]);
    c.mem.write<uint32_t>(listOut, list);
    c.mem.write<uint32_t>(countOut, uint32_t(ports.size()));
    c.ret(KERN_SUCCESS);
}

B32_THUNK(_thread_suspend) {
    uint32_t port = c.args.u32();
#if defined(B32_GUEST_MAC)
    if (machLinkThreadCall(c, kLinkThreadSuspend, port, 0, 0, 0)) return;  // another process's thread
#endif
    Cpu *cpu = guestThread(port);
    // A guest thread that has just ended, which a collector's list still holds: there is nothing to stop. Boehm's,
    // in Unity's Mono, aborted on the failure ("thread_suspend failed": Expendabros), where on the Mac the thread
    // would still have been there, waiting for the collector's lock to take itself off the list.
    uint32_t endedSp;
    if (!cpu && Cpu::endedThread(port, endedSp)) {
        c.ret(KERN_SUCCESS);
        return;
    }
    if (!cpu || cpu == &c.cpu) {
        c.ret(cpu ? KERN_SUCCESS : KERN_INVALID_ARGUMENT);
        return;
    }
    cpu->suspend();
    c.ret(KERN_SUCCESS);
}

B32_THUNK(_thread_resume) {
    uint32_t port = c.args.u32();
#if defined(B32_GUEST_MAC)
    if (machLinkThreadCall(c, kLinkThreadResume, port, 0, 0, 0)) return;
#endif
    Cpu *cpu = guestThread(port);
    uint32_t endedSp;
    if (!cpu && Cpu::endedThread(port, endedSp)) {
        c.ret(KERN_SUCCESS);
        return;
    }
    if (!cpu) {
        // A thread pthread_create_suspended_np made, not yet started (Bink's decoder threads: Hector).
        c.ret(b32::resumeSuspendedStart(port) ? KERN_SUCCESS : KERN_INVALID_ARGUMENT);
        return;
    }
    if (cpu != &c.cpu) cpu->resume();
    c.ret(KERN_SUCCESS);
}

// kern_return_t thread_get_state(thread_act_t, thread_state_flavor_t, thread_state_t, mach_msg_type_number_t *count):
// the guest's native flavor only (ARM_THREAD_STATE or x86_THREAD_STATE32).
B32_THUNK(_thread_get_state) {
    uint32_t port = c.args.u32();
    Cpu *cpu = guestThread(port);
    int flavor = c.args.i32();
    GuestAddr state = c.args.ptr(), countOut = c.args.ptr();
#if defined(B32_GUEST_MAC)
    if (machLinkThreadCall(c, kLinkThreadGetState, port, uint32_t(flavor), state, countOut)) return;
#endif
#if defined(B32_GUEST_MAC) && !defined(B32_GUEST_PPC)
    // A thread in a Mach exception: the state it faulted in (SBCL's catch_exception_raise).
    if (machexc::getState(c.mem, port, flavor, state, countOut)) return c.ret(KERN_SUCCESS);
#endif
#if !defined(B32_GUEST_PPC)
    // An ended thread (thread_suspend above): its registers as it left, empty but for its stack pointer, so a
    // collector scans only what was left on its stack (x86_THREAD_STATE32, 16 words: esp the eighth, ebp the seventh).
    uint32_t endedSp;
    if (!cpu && flavor == 1 && Cpu::endedThread(port, endedSp) && c.mem.read<uint32_t>(countOut) >= 16) {
        for (uint32_t i = 0; i < 16; i++) c.mem.write<uint32_t>(state + i * 4, 0);
        c.mem.write<uint32_t>(state + 6 * 4, endedSp);
        c.mem.write<uint32_t>(state + 7 * 4, endedSp);
        c.mem.write<uint32_t>(countOut, 16);
        c.ret(KERN_SUCCESS);
        return;
    }
#endif
    if (!cpu || !cpu->threadState(flavor, state, countOut)) {
        c.ret(KERN_INVALID_ARGUMENT);
        return;
    }
    // B32_TRACE_GC=1: what a collector is told of each thread (eip, esp, ebp).
    static const bool trace = getenv("B32_TRACE_GC") != nullptr;
    if (trace)
        log("thread_get_state(%s): eip 0x%08x esp 0x%08x ebp 0x%08x", cpu == &c.cpu ? "self" : "other",
            c.mem.read<uint32_t>(state + 40), c.mem.read<uint32_t>(state + 28), c.mem.read<uint32_t>(state + 24));
    c.ret(KERN_SUCCESS);
}

// kern_return_t thread_info(thread_act_t, thread_flavor_t, thread_info_t, mach_msg_type_number_t *count):
// THREAD_BASIC_INFO only, for its run state and suspend count (ten integer_t
// words on both sides).
B32_THUNK(_thread_info) {
    Cpu *cpu = guestThread(c.args.u32());
    int flavor = c.args.i32();
    GuestAddr info = c.args.ptr(), countOut = c.args.ptr();
    if (!cpu || flavor != THREAD_BASIC_INFO || c.mem.read<uint32_t>(countOut) < THREAD_BASIC_INFO_COUNT) {
        c.ret(KERN_INVALID_ARGUMENT);
        return;
    }
    thread_basic_info_data_t basic = {};
    basic.suspend_count = cpu->suspendCount();
    basic.run_state = basic.suspend_count ? TH_STATE_STOPPED : TH_STATE_RUNNING;
    basic.policy = POLICY_TIMESHARE;
    static_assert(sizeof basic == THREAD_BASIC_INFO_COUNT * 4);
    c.mem.writeWords(info, &basic, sizeof basic);
    c.mem.write<uint32_t>(countOut, THREAD_BASIC_INFO_COUNT);
    c.ret(KERN_SUCCESS);
}

// kern_return_t host_statistics(host_t, host_flavor_t, host_info_t, mach_msg_type_number_t *count):
// HOST_VM_INFO only, for the memory the guest is told of (reportedMemory),
// with about half its 4 KiB pages free, so games' free-memory checks pass.
// vm_statistics_data_t is 15 natural_t words on both sides.
B32_THUNK(_host_statistics) {
    c.args.u32();
    int flavor = c.args.i32();
    GuestAddr info = c.args.ptr(), countOut = c.args.ptr();
    if (flavor != HOST_VM_INFO || !countOut || c.mem.read<uint32_t>(countOut) < HOST_VM_INFO_COUNT) {
        c.ret(KERN_FAILURE);
        return;
    }
    const uint32_t pages = uint32_t(reportedMemory() / 4096);
    vm_statistics_data_t stats = {};
    stats.free_count = pages / 2;
    stats.active_count = pages / 4;
    stats.inactive_count = pages / 8;
    stats.wire_count = pages - stats.free_count - stats.active_count - stats.inactive_count;
    c.mem.writeWords(info, &stats, sizeof stats);
    c.mem.write<uint32_t>(countOut, HOST_VM_INFO_COUNT);
    c.ret(KERN_SUCCESS);
}

B32_DATA(_vm_page_size, 4) { rt.mem().write<uint32_t>(addr, 4096); }
B32_DATA(_vm_page_mask, 4) { rt.mem().write<uint32_t>(addr, 4095); }
B32_DATA(_NDR_record, 8) {}

// kern_return_t host_page_size(host_t, vm_size_t *)
B32_THUNK(_host_page_size) {
    c.args.u32();
    c.mem.write<uint32_t>(c.args.ptr(), 4096);
    c.ret(KERN_SUCCESS);
}

// kern_return_t vm_allocate(vm_map_t, vm_address_t *address, vm_size_t size, int flags):
// page-aligned guest heap memory.
namespace {
std::mutex vmLock;
// A block of vm_allocate's. A part of it may be given back alone, so it is freed with its last page.
struct VmBlock {
    GuestAddr raw;  // the heap allocation behind it
    uint32_t size, left;
};
std::map<GuestAddr, VmBlock> vmBlocks;  // by its aligned address
// The block that was given back last stays a while. SpiderMonkey 1.8.5 lines its 1 MB chunks up by giving two of them back and asking for the
// whole one inside at its address (pMix, a Max/MSP program).
GuestAddr vmGone = 0;
VmBlock vmGoneBlock{};
void vmForgetGone(GuestHeap &heap) {
    if (vmGoneBlock.raw) heap.free(vmGoneBlock.raw);
    vmGoneBlock = {};
}
// Gives back [addr, addr + size). Under vmLock.
void vmGiveBack(GuestHeap &heap, GuestAddr addr, uint32_t size) {
    auto it = vmBlocks.upper_bound(addr);
    if (it == vmBlocks.begin()) return;
    --it;
    VmBlock &block = it->second;
    if (addr - it->first >= block.size) return;
    size = std::min((size + 4095) & ~4095u, block.size - (addr - it->first));
    if (size < block.left) {
        block.left -= size;
        return;
    }
    vmForgetGone(heap);
    vmGone = it->first, vmGoneBlock = block;
    vmBlocks.erase(it);
}
}  // namespace
static GuestAddr vmAllocate(Call &c, uint32_t size, uint32_t alignment) {
    GuestAddr raw = c.heap.calloc(1, size + alignment);
    GuestAddr aligned = (raw + alignment - 1) & ~(alignment - 1);
    std::lock_guard guard(vmLock);
    size = (size + 4095) & ~4095u;
    vmBlocks[aligned] = {raw, size, size};
    return aligned;
}
B32_THUNK(_vm_allocate) {
    c.args.u32();
    GuestAddr out = c.args.ptr();
    const uint32_t size = c.args.u32(), flags = c.args.u32();
    if (const GuestAddr at = c.mem.read<uint32_t>(out) & ~4095u; !(flags & 1) && at) {  // no VM_FLAGS_ANYWHERE: at this address
        std::lock_guard guard(vmLock);
        const uint32_t whole = (size + 4095) & ~4095u;
        if (vmGoneBlock.raw && at >= vmGone && uint64_t(at) + whole <= uint64_t(vmGone) + vmGoneBlock.size) {
            std::memset(c.mem.ptr<char>(at), 0, whole);
            vmBlocks[at] = {vmGoneBlock.raw, whole, whole};
            vmGoneBlock = {};
            c.mem.write<uint32_t>(out, at);
            return c.ret(KERN_SUCCESS);
        }
        if (whole && (c.mem.isMapped(at) || c.mem.isMapped(at + whole - 1))) return c.ret(KERN_NO_SPACE);
    }
    c.mem.write<uint32_t>(out, vmAllocate(c, size));
    c.ret(KERN_SUCCESS);
}
// kern_return_t host_processor_info(host_t, processor_flavor_t, natural_t *processors, processor_info_array_t *, mach_msg_type_number_t *count): the host's figures
// (flavor 1 basic, 2 the ticks of each processor by user, system, idle and nice), in memory the program gives back with vm_deallocate.
B32_THUNK(_host_processor_info) {
    c.args.u32();
    const int flavor = c.args.i32();
    const GuestAddr processors = c.args.ptr(), array = c.args.ptr(), count = c.args.ptr();
    natural_t number = 0;
    processor_info_array_t info = nullptr;
    mach_msg_type_number_t words = 0;
    const kern_return_t result = host_processor_info(mach_host_self(), flavor, &number, &info, &words);
    if (result != KERN_SUCCESS) return c.ret(uint32_t(result));
    const GuestAddr out = vmAllocate(c, std::max<uint32_t>(words * 4, 4));
    c.mem.writeWords(out, info, words * 4);
    vm_deallocate(mach_task_self(), vm_address_t(info), words * sizeof(int));
    if (processors) c.mem.write<uint32_t>(processors, number);
    if (array) c.mem.write<uint32_t>(array, out);
    if (count) c.mem.write<uint32_t>(count, words);
    c.ret(KERN_SUCCESS);
}
// kern_return_t vm_map(vm_map_t, vm_address_t *address, vm_size_t, vm_address_t mask, int flags,
//     mem_entry_name_port_t object, vm_offset_t, boolean_t copy, vm_prot_t cur, vm_prot_t max, vm_inherit_t): new
// zeroed memory anywhere (VM_FLAGS_ANYWHERE, no memory object), on the boundary the mask asks, as vm_allocate's
// (JavaScriptCore's 256 KB heap blocks, QtWebKit in Algodoo). A fixed address or a memory object fails as before.
B32_THUNK(_vm_map) {
    c.args.u32();
    GuestAddr out = c.args.ptr();
    uint32_t size = c.args.u32(), mask = c.args.u32();
    int flags = c.args.i32();
    uint32_t object = c.args.u32();
    uint32_t alignment = std::max(mask + 1, 4096u);
    if (!(flags & 1) || object || !out || !size || (alignment & (alignment - 1))) return c.ret(KERN_FAILURE);
    c.mem.write<uint32_t>(out, vmAllocate(c, size, alignment));
    c.ret(KERN_SUCCESS);
}
// kern_return_t map_fd(int fd, vm_offset_t offset, vm_offset_t *va, boolean_t findspace, vm_size_t size):
// a file's bytes from offset, in new memory that the caller vm_deallocates (Xcode 2 reads files so).
// The memory is always found anew.
B32_THUNK(_map_fd) {
    int fd = c.args.i32();
    uint32_t offset = c.args.u32();
    GuestAddr out = c.args.ptr();
    c.args.u32();
    uint32_t size = c.args.u32();
    GuestAddr addr = vmAllocate(c, std::max(size, 1u));
    for (uint32_t done = 0; done < size;) {
        ssize_t n = pread(fd, c.mem.ptr<char>(addr + done), size - done, off_t(offset) + done);
        if (n <= 0) {
            std::lock_guard guard(vmLock);
            vmGiveBack(c.heap, addr, 0xFFFFF000u);
            c.ret(KERN_FAILURE);
            return;
        }
        done += uint32_t(n);
    }
    c.mem.write<uint32_t>(out, addr);
    c.ret(KERN_SUCCESS);
}
B32_THUNK(_vm_deallocate) {
    c.args.u32();
    const GuestAddr addr = c.args.ptr();
    const uint32_t size = c.args.u32();
    std::lock_guard guard(vmLock);
    if (size) vmGiveBack(c.heap, addr, size);
    c.ret(KERN_SUCCESS);
}
B32_THUNK(_vm_protect) {
#if defined(B32_GUEST_MAC)
    uint32_t task = c.args.u32();
    if (machLinkTaskCall(c, kLinkVmProtect, task, 0, 0, 0, 0)) return;
#endif
    c.ret(KERN_SUCCESS);
}
namespace {
// The first run of mapped guest pages at or after `address`, split where an image's __TEXT starts and ends (read
// and execute there, read and write elsewhere), for mach_vm_region and vm_region. xnu's osfmk/man/vm_region.html:
// "begins looking at address and continues until it finds an allocated region"; KERN_INVALID_ADDRESS if "there is
// no region at or beyond the specified starting address".
kern_return_t describeRegion(Call &c, uint64_t &address, uint64_t &size, int32_t flavor, GuestAddr info,
                             GuestAddr countInOut, GuestAddr objectOut) {
    constexpr int32_t kBasicInfo64 = 9, kBasicInfo = 10;
    if (flavor != kBasicInfo64 && flavor != kBasicInfo) return KERN_INVALID_ARGUMENT;
    constexpr uint64_t kPage = GuestMemory::kPageSize, kEnd = GuestMemory::kSize;
    uint64_t start = address & ~(kPage - 1);
    while (start < kEnd && !c.mem.isMapped(GuestAddr(start))) start += kPage;
    if (start >= kEnd) return KERN_INVALID_ADDRESS;
    // Where images' __TEXT runs are: from the header to the first section outside __TEXT.
    bool inText = false;
    uint64_t cut = kEnd;
    for (size_t i = 0; i < c.rt.imageCount(); i++) {
        const Image &image = c.rt.imageAt(i);
        uint64_t textEnd = image.end;
        for (const Section &s : image.sections)
            if (s.segment != "__TEXT") textEnd = std::min<uint64_t>(textEnd, s.addr & ~(kPage - 1));
        if (start >= image.base && start < textEnd) inText = true, cut = std::min(cut, textEnd);
        else if (image.base > start) cut = std::min<uint64_t>(cut, image.base);
        else if (start >= textEnd && start < image.end) cut = std::min<uint64_t>(cut, image.end);
    }
    uint64_t end = start;
    while (end < cut && c.mem.isMapped(GuestAddr(end))) end += kPage;
    address = start;
    size = end - start;
    // vm_region_basic_info is 32 bytes on i386 and vm_region_basic_info_64 36 (its offset is 64-bit).
    uint32_t words = flavor == kBasicInfo64 ? 9 : 8;
    for (uint32_t i = 0; i < words; i++) c.mem.write<uint32_t>(info + i * 4, 0);
    c.mem.write<int32_t>(info, inText ? 5 : 3);  // protection
    c.mem.write<int32_t>(info + 4, 7);           // max_protection
    c.mem.write<int32_t>(info + 8, 1);           // inheritance: VM_INHERIT_COPY
    if (countInOut) c.mem.write<uint32_t>(countInOut, words);
    if (objectOut) c.mem.write<uint32_t>(objectOut, 0);
    return KERN_SUCCESS;
}
}  // namespace
// kern_return_t mach_vm_region(vm_map_t task, mach_vm_address_t *address, mach_vm_size_t *size,
//     vm_region_flavor_t flavor, vm_region_info_t info, mach_msg_type_number_t *count, mach_port_t *object_name)
// StarCraft 1.18 walks its address space with it.
B32_THUNK(_mach_vm_region) {
    c.args.u32();
    GuestAddr addressInOut = c.args.ptr(), sizeOut = c.args.ptr();
    int32_t flavor = c.args.i32();
    GuestAddr info = c.args.ptr(), countInOut = c.args.ptr(), objectOut = c.args.ptr();
    uint64_t address = c.mem.read<uint64_t>(addressInOut), size = 0;
    kern_return_t result = describeRegion(c, address, size, flavor, info, countInOut, objectOut);
    if (result == KERN_SUCCESS) {
        c.mem.write<uint64_t>(addressInOut, address);
        c.mem.write<uint64_t>(sizeOut, size);
    }
    c.ret(uint32_t(result));
}
// kern_return_t vm_region(vm_map_t, vm_address_t *, vm_size_t *, vm_region_flavor_t, vm_region_info_t,
//     mach_msg_type_number_t *, mach_port_t *): the same with 32-bit addresses. Virtual Programming's kernel32
// (Spec Ops: The Line) answers VirtualQuery with it for memory outside its own reservation.
B32_THUNK(_vm_region) {
    [[maybe_unused]] uint32_t task = c.args.u32();
    GuestAddr addressInOut = c.args.ptr(), sizeOut = c.args.ptr();
    int32_t flavor = c.args.i32();
    GuestAddr info = c.args.ptr(), countInOut = c.args.ptr(), objectOut = c.args.ptr();
#if defined(B32_GUEST_MAC)
    if (machLinkTaskCall(c, kLinkVmRegion, task, addressInOut, 0, info, sizeOut)) {  // another process's memory
        if (countInOut) c.mem.write<uint32_t>(countInOut, 8);
        if (objectOut) c.mem.write<uint32_t>(objectOut, 0);
        return;
    }
#endif
    uint64_t address = c.mem.read<uint32_t>(addressInOut), size = 0;
    kern_return_t result = describeRegion(c, address, size, flavor, info, countInOut, objectOut);
    if (result == KERN_SUCCESS) {
        c.mem.write<uint32_t>(addressInOut, uint32_t(address));
        c.mem.write<uint32_t>(sizeOut, uint32_t(size));
    }
    c.ret(uint32_t(result));
}
// kern_return_t mach_vm_remap(vm_map_t target, mach_vm_address_t *address, mach_vm_size_t size,
//     mach_vm_offset_t mask, int flags, vm_map_t src_task, mach_vm_address_t src_address, boolean_t copy,
//     vm_prot_t *cur_protection, vm_prot_t *max_protection, vm_inherit_t inheritance)
// StarCraft 1.18's start-up decryptor maps its image a second time (copy false) and writes the decrypted code
// through that view. Guest memory is one host reservation, so a shared view is the host's own mach_vm_remap of
// the host pages: these are 16 KB, so a new block (VM_FLAGS_ANYWHERE) is placed at the source's offset within
// one, and the whole host pages round the range are mapped (the block never goes back to the heap). A copy, or
// a fixed address at another offset, gets the bytes copied instead.
B32_THUNK(_mach_vm_remap) {
    c.args.u32();
    GuestAddr addressInOut = c.args.ptr();
    uint32_t size = uint32_t(c.args.u64());
    c.args.u64();  // mask
    int32_t flags = c.args.i32();
    c.args.u32();
    GuestAddr from = uint32_t(c.args.u64());
    int32_t copy = c.args.i32();
    GuestAddr curOut = c.args.ptr(), maxOut = c.args.ptr();
    constexpr int32_t kAnywhere = 1;
    const uint32_t hostPage = uint32_t(vm_page_size);
    uint32_t offset = from & (hostPage - 1);
    uint32_t span = (offset + size + hostPage - 1) & ~(hostPage - 1);
    GuestAddr to;
    if (flags & kAnywhere) {
        GuestAddr raw = copy ? 0 : c.heap.calloc(1, span + hostPage);
        to = copy ? vmAllocate(c, size) : ((raw + hostPage - 1) & ~(hostPage - 1)) + offset;
    } else {
        to = c.mem.read<uint32_t>(addressInOut);
    }
    if (!size || !c.mem.isMapped(from) || !c.mem.isMapped(from + size - 1) || !c.mem.isMapped(to) ||
        !c.mem.isMapped(to + size - 1)) {
        c.ret(KERN_INVALID_ADDRESS);
        return;
    }
    bool shared = false;
    if (!copy && (to & (hostPage - 1)) == offset && to != from) {
        mach_vm_address_t hostTo = mach_vm_address_t(c.mem.base() + to - offset);
        vm_prot_t cur = 0, max = 0;
        kern_return_t kr = mach_vm_remap(mach_task_self(), &hostTo, span, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                                         mach_task_self(), mach_vm_address_t(c.mem.base() + from - offset), FALSE,
                                         &cur, &max, VM_INHERIT_NONE);
        shared = kr == KERN_SUCCESS;
        if (!shared) log("mach_vm_remap: the host's remap failed (%d); copying", kr);
    }
    if (!shared && to != from) std::memmove(c.mem.ptr<void>(to), c.mem.ptr<void>(from), size);
    log("mach_vm_remap 0x%08x+0x%x to 0x%08x (%s)", from, size, to, shared ? "shared" : "copied");
    c.mem.write<uint64_t>(addressInOut, to);
    if (curOut) c.mem.write<int32_t>(curOut, 7);
    if (maxOut) c.mem.write<int32_t>(maxOut, 7);
    c.ret(KERN_SUCCESS);
}

// void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset)
// Guest memory is one fixed region, so mappings come from the guest heap:
// anonymous ones zeroed, file ones as a private copy of the file's bytes.
// Shared file mappings aren't written back.
namespace {
struct Mapping {
    GuestAddr raw;  // the heap allocation behind it
    uint32_t size;
    uint32_t shared = 0;  // bytes from the start that are the file's own pages (MAP_SHARED), to put back on munmap
};
// A MAP_SHARED file mapping as the file's own pages, mapped over guest memory at addr, when addr and the offset fall
// on host pages (16 KB): writes reach the file and other processes mapping it (Cider's wineserver and its client).
// Returns the bytes mapped (whole host pages), or 0 to copy instead.
uint32_t mapShared(Call &c, GuestAddr addr, uint32_t length, int fd, off_t offset) {
    constexpr uint32_t page = GuestMemory::kPageSize;
    if ((addr % page) || (offset % page) || !length) return 0;
    uint32_t rounded = (length + page - 1) & ~(page - 1);
    void *at = c.mem.base() + addr;
    void *got = ::mmap(at, rounded, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, fd, offset);
    if (got != at) {
        if (got != MAP_FAILED) ::munmap(got, rounded);
        return 0;
    }
    return rounded;
}
// Puts anonymous zeroed memory back where a shared file mapping was.
void unmapShared(GuestMemory &mem, GuestAddr addr, uint32_t bytes) {
    ::mmap(mem.base() + addr, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
}
std::unordered_map<GuestAddr, Mapping> mappings;  // under vmLock
}  // namespace
namespace {
// The mapping that holds [addr, addr + length), or none. Under vmLock.
const Mapping *mappingHolding(GuestAddr addr, uint32_t length) {
    for (const auto &[start, m] : mappings)
        if (addr >= start && uint64_t(addr) + length <= uint64_t(start) + m.size) return &m;
    return nullptr;
}
}  // namespace
B32_THUNK(_mmap) {
    GuestAddr addr = c.args.ptr();  // a hint, unless MAP_FIXED
    uint32_t length = c.args.u32();
    int prot = c.args.i32();  // guest memory is always read/write/execute
    int flags = c.args.i32();
    int fd = c.args.i32();
    off_t offset = off_t(c.args.u64());
    // B32_TRACE_VM=1: each mmap and munmap.
    static const bool traceVm = getenv("B32_TRACE_VM") != nullptr;
    if (traceVm)
        log("mmap(0x%08x, 0x%x, prot %d, flags 0x%x, fd %d, offset 0x%llx)", addr, length, prot, flags, fd, (long long)offset);
    // A hint without MAP_FIXED is taken, as on a Mac, when it falls below the libraries on free pages: the fixed
    // path below then maps them. In the high layout (Cider), a shared file mapping whose hint can't be taken goes to
    // the first free stretch from 0x70000000, above Wine's reservation, which no other mapping uses: Cider's server
    // maps its shared memory with a hint in Bridge32's stubs (0xf0000000), and the client maps the same memory with
    // the server's address as its hint and reads the server's pointers in it, so both must have it at one address.
    if (!(flags & MAP_FIXED) && length) {
        constexpr uint64_t kPage = GuestMemory::kPageSize;
        auto freeAt = [&](uint64_t at) {
            if (at < 0x1000 || at % kPage || at + length > b32::layout::libraryBase()) return false;
            for (uint64_t page = at; page < at + length; page += kPage)
                if (c.mem.isMapped(GuestAddr(page))) return false;
            return true;
        };
        bool sharedFile = (flags & MAP_SHARED) && !(flags & MAP_ANON) && fd >= 0;
        if (addr && freeAt(addr)) {
            flags |= MAP_FIXED;
        } else if (sharedFile && b32::layout::highMemory()) {
            for (uint64_t at = 0x70000000; at + length <= b32::layout::libraryBase(); at += kPage)
                if (freeAt(at)) {
                    addr = GuestAddr(at);
                    flags |= MAP_FIXED;
                    break;
                }
        }
        if ((flags & MAP_FIXED) && traceVm) log("mmap: placed at 0x%08x", addr);
    }
    if (flags & MAP_FIXED) {
        // Garbage collectors reserve a region with one mmap and commit pages
        // in it with MAP_FIXED. The region is already real guest memory, so
        // committing gives fresh pages at the same address. Outside one, the
        // heap gives the guest that address if nothing has it yet (Halo keeps
        // its map cache at 0x40000000).
        std::lock_guard guard(vmLock);
        // Below the guest libraries, past the main program, the address space is otherwise unused: a fixed mapping
        // there gets fresh pages if none of them is in use (SBCL maps its spaces at 0x04000000 and up: xiotank).
        uint64_t end = uint64_t(addr) + length;
        // Address 0 too for a program without __PAGEZERO (GuestMemory::allowPageZero).
        bool low = (addr >= 0x1000 || c.mem.pageZeroAllowed()) && end <= b32::layout::libraryBase();
        bool fresh = false;  // mapped just now, so already zero: SBCL's 1.5 GB dynamic space is not touched
        if (low && !mappingHolding(addr, length)) {
            // A page counts as in use if it is committed and no mapping of the program's own touches it: pages are
            // the host's 16 KB, so a mapping from 0x1000 commits the page that holds address 0 (Spec Ops: The Line
            // reserves 0x1000 up, then page zero, then commits 0 to 0x10000).
            auto ownMappingTouches = [](uint64_t page) {
                for (const auto &[start, m] : mappings)
                    if (start < page + GuestMemory::kPageSize && uint64_t(start) + m.size > page) return true;
                return false;
            };
            bool reused = false;
            for (uint64_t page = addr & ~uint64_t(GuestMemory::kPageSize - 1); page < end; page += GuestMemory::kPageSize)
                if (c.mem.isMapped(GuestAddr(page))) {
                    if (!ownMappingTouches(page)) {
                        low = false;
                        break;
                    }
                    reused = true;
                }
            if (low) {
                c.mem.map(addr, length);
                mappings[addr] = {addr, length};
                fresh = !reused;
            }
        }
        // Anonymous pages over part of a loaded image: Cider's libwine (map_dll) puts each built-in DLL's PE header
        // over a stretch the library reserves for it (`__wine_spec_pe_header`), MAP_FIXED at the address the
        // library's own descriptor gives. Those pages are the image's, so they are zeroed where they are.
        // The same for a zero-filled segment the program keeps for such mappings (Cider's WINE2 at 0x7ffe0000, where
        // Wine maps Windows' shared user data page).
        if (!mappingHolding(addr, length) && ((flags & MAP_ANON) || fd < 0) && length) {
            for (size_t i = 0; i < c.rt.imageCount(); i++) {
                const Image &image = c.rt.imageAt(i);
                bool inReserved = false;
                for (auto [start, size] : image.reserved)
                    if (start && addr >= start && uint64_t(addr) + length <= uint64_t(start) + size) inReserved = true;
                if (inReserved && !(c.mem.isMapped(addr) && c.mem.isMapped(addr + length - 1))) c.mem.map(addr, length);
                if (((addr >= image.base && uint64_t(addr) + length <= image.end) || inReserved) &&
                    c.mem.isMapped(addr) && c.mem.isMapped(addr + length - 1)) {
                    std::memset(c.mem.ptr<void>(addr), 0, length);
                    if (traceVm) log("mmap: 0x%08x+0x%x is inside a loaded image: zeroed there", addr, length);
                    c.ret(addr);
                    return;
                }
            }
        }
        if (!mappingHolding(addr, length)) {
            if (!c.heap.allocAt(addr, length)) {
                setGuestErrno(c, ENOMEM);
                c.ret(uint32_t(-1));  // MAP_FAILED
                return;
            }
            mappings[addr] = {addr, length};
        }
        if ((flags & MAP_ANON) || fd < 0) {
            if (!fresh) std::memset(c.mem.ptr<void>(addr), 0, length);
        }
        else if (uint32_t shared = (flags & MAP_SHARED) && mappings.count(addr) ? mapShared(c, addr, length, fd, offset) : 0) {
            // Only where this mapping starts its own entry, so munmap puts anonymous pages back.
            mappings[addr].shared = shared;
            if (traceVm) log("mmap: 0x%08x is the file's own pages (shared)", addr);
        }
        else if (::pread(fd, c.mem.ptr<void>(addr), length, offset) < 0) {
            setGuestErrno(c, errno);
            c.ret(uint32_t(-1));
            return;
        }
        c.ret(addr);
        return;
    }
    // A shared file mapping is placed on a host page, with room for its last page whole.
    bool sharedFile = (flags & MAP_SHARED) && !(flags & MAP_ANON) && fd >= 0 && !(offset % GuestMemory::kPageSize);
    uint32_t align = sharedFile ? GuestMemory::kPageSize : 4096;
    GuestAddr raw = c.heap.calloc(1, length + (sharedFile ? 2 * align : align));
    if (!raw) {
        setGuestErrno(c, ENOMEM);
        c.ret(uint32_t(-1));
        return;
    }
    GuestAddr aligned = (raw + align - 1) & ~(align - 1);
    if (uint32_t shared = sharedFile ? mapShared(c, aligned, length, fd, offset) : 0) {
        if (traceVm) log("mmap: 0x%08x is the file's own pages (shared)", aligned);
        std::lock_guard guard(vmLock);
        mappings[aligned] = {raw, length, shared};
        c.ret(aligned);
        return;
    }
    if (!(flags & MAP_ANON) && fd >= 0) {
        ssize_t read = ::pread(fd, c.mem.ptr<void>(aligned), length, offset);
        if (read < 0) {
            setGuestErrno(c, errno);
            c.heap.free(raw);
            c.ret(uint32_t(-1));
            return;
        }
    }
    std::lock_guard guard(vmLock);
    mappings[aligned] = {raw, length};
    c.ret(aligned);
}
// int msync(void *addr, size_t len, int flags): mappings are private copies, never written back.
B32_THUNK(_msync) { c.ret(0); }
// int munmap(void *addr, size_t len): whole mappings are freed; trimming or
// decommitting part of one leaves the memory in place.
B32_THUNK(_munmap) {
    GuestAddr addr = c.args.ptr();
    uint32_t length = c.args.u32();
    if (getenv("B32_TRACE_VM")) log("munmap(0x%08x, 0x%x)", addr, length);
    std::lock_guard guard(vmLock);
    if (auto it = mappings.find(addr); it != mappings.end() && length >= it->second.size) {
        if (it->second.shared) unmapShared(c.mem, addr, it->second.shared);
        c.heap.free(it->second.raw);
        mappings.erase(it);
    }
    c.ret(0);
}
// kern_return_t vm_read_overwrite(vm_map_t, vm_address_t address, vm_size_t size,
//                                 vm_address_t data, vm_size_t *outsize)
B32_THUNK(_vm_read_overwrite) {
    [[maybe_unused]] uint32_t task = c.args.u32();
    GuestAddr from = c.args.ptr();
    uint32_t size = c.args.u32();
    GuestAddr to = c.args.ptr(), outSize = c.args.ptr();
#if defined(B32_GUEST_MAC)
    if (machLinkTaskCall(c, kLinkVmRead, task, from, size, to, outSize)) return;  // another process's memory
#endif
    if (!c.mem.isMapped(from) || !c.mem.isMapped(from + size - 1)) {
        c.ret(KERN_INVALID_ADDRESS);
        return;
    }
    std::memmove(c.mem.ptr<void>(to), c.mem.ptr<void>(from), size);
    if (outSize) c.mem.write<uint32_t>(outSize, size);
    c.ret(KERN_SUCCESS);
}

// --- processes and threads -----------------------------------------------------------------------

#if !defined(B32_GUEST_I386) && !defined(B32_GUEST_PPC)
B32_THUNK(_fork) {  // i386's and PowerPC's are in core/arch
    setGuestErrno(c, ENOSYS);
    c.ret(uint32_t(-1));
}
B32_THUNK(_vfork) { thunk__fork(c); }
#endif
// pid_t forkpty(int *master, char *name, struct termios *, struct winsize *): no child on a terminal of its own, as a failed
// fork. REALbasic's Shell looks it up by name with 21 others, and does nothing when one is missing (Turing Time).
B32_THUNK(_forkpty) {
    setGuestErrno(c, ENOSYS);
    c.ret(uint32_t(-1));
}
// int pthread_atfork(prepare, parent, child): accepted, and the handlers are never run. A guest's fork child is a new
// launcher process that runs the child's code from the fork on (i386: core/arch), so no handler state would
// carry over. High Sierra's libcrypto (LibreSSL's arc4random, under libcurl) registers one (SuperTuxKart).
B32_THUNK(_pthread_atfork) { c.ret(0); }
B32_THUNK(_getloadavg) { c.ret(uint32_t(-1)); }
B32_THUNK(_backtrace) { c.ret(0); }
B32_THUNK(_sigaltstack) { c.ret(0); }
B32_THUNK(_pthread_setname_np) { c.ret(uint32_t(pthread_setname_np(c.mem.cstr(c.args.ptr())))); }

// --- odds and ends of the C library --------------------------------------------------------------

B32_THUNK(_srandom) { srandom(c.args.u32()); }
B32_THUNK(_random) { c.ret(uint32_t(random())); }
// char *initstate(unsigned seed, char *state, size_t size), and char *setstate(const char *state): random() works in the guest's array, and
// the answer is the array used before. The one the C library starts with has a guest block that stands for it.
namespace {
GuestAddr randomState = 0, firstRandomState = 0;
char *firstHostState = nullptr;
GuestAddr swapRandomState(Call &c, GuestAddr now, char *before) {
    if (!firstRandomState) firstRandomState = randomState = c.heap.calloc(1, 128), firstHostState = before;
    const GuestAddr was = randomState;
    randomState = now;
    return was;
}
}  // namespace
B32_THUNK(_initstate) {
    const uint32_t seed = c.args.u32();
    const GuestAddr state = c.args.ptr();
    const uint32_t size = c.args.u32();
    char *before = state && size >= 8 ? ::initstate(seed, c.mem.ptr<char>(state), size) : nullptr;
    c.ret(before ? swapRandomState(c, state, before) : 0);
}
B32_THUNK(_setstate) {
    const GuestAddr state = c.args.ptr();
    char *host = state && state == firstRandomState ? firstHostState : state ? c.mem.ptr<char>(state) : nullptr;
    char *before = host ? ::setstate(host) : nullptr;
    c.ret(before ? swapRandomState(c, state, before) : 0);
}
B32_THUNK(_arc4random_buf) {
    GuestAddr buf = c.args.ptr();
    arc4random_buf(c.mem.ptr<void>(buf), c.args.u32());
}
// int getentropy(void *buf, size_t length): the host's, at most 256 bytes (EIO above), as High Sierra's libcrypto
// (LibreSSL, a guest library for libcurl) seeds itself (SuperTuxKart).
B32_THUNK(_getentropy) {
    GuestAddr buf = c.args.ptr();
    uint32_t length = c.args.u32();
    int rc = getentropy(c.mem.ptr<void>(buf), length);
    if (rc != 0) setGuestErrno(c, errno);
    c.ret(uint32_t(rc));
}
B32_THUNK(_isdigit) { c.ret(uint32_t(std::isdigit(c.args.i32()))); }
B32_THUNK(_isalpha) { c.ret(uint32_t(std::isalpha(c.args.i32()))); }
// NSSearchPathEnumerationState NSStartSearchPathEnumeration(NSSearchPathDirectory, NSSearchPathDomainMask) and
// NSGetNextSearchPathEnumeration(state, char path[PATH_MAX]) (NSSystemDirectories.h): the host's sysdir calls, which
// take the same directory and domain numbers and keep the same unsigned state; a user path starts with "~", which the
// program expands (Enigma looks for its folders this way).
B32_THUNK(_NSStartSearchPathEnumeration) {
    uint32_t dir = c.args.u32(), domains = c.args.u32();
    c.ret(uint32_t(sysdir_start_search_path_enumeration(sysdir_search_path_directory_t(dir),
                                                        sysdir_search_path_domain_mask_t(domains))));
}
B32_THUNK(_NSGetNextSearchPathEnumeration) {
    uint32_t state = c.args.u32();
    GuestAddr out = c.args.ptr();
    char path[PATH_MAX] = {};
    uint32_t next = uint32_t(sysdir_get_next_search_path_enumeration(sysdir_search_path_enumeration_state(state), path));
    if (out && next) c.mem.copyIn(out, path, std::strlen(path) + 1);
    c.ret(next);
}
// The rest of ctype.h's classifiers (Depths of Peril calls isupper and islower for every frame's text).
// htons, ntohs, htonl, ntohl: macros in the SDK's headers, but a program that looks them up by name in System.framework
// (REALbasic's sockets, through CFBundleGetFunctionPointerForName; Zoltan!) calls them as functions. Swapped to and
// from big-endian for an i386 guest; a PowerPC guest's order is the network's already.
namespace {
uint32_t toNetwork16(uint32_t v) {
#if defined(B32_GUEST_BIG_ENDIAN)
    return v & 0xFFFF;
#else
    return __builtin_bswap16(uint16_t(v));
#endif
}
uint32_t toNetwork32(uint32_t v) {
#if defined(B32_GUEST_BIG_ENDIAN)
    return v;
#else
    return __builtin_bswap32(v);
#endif
}
}  // namespace
B32_THUNK(_htons) { c.ret(toNetwork16(c.args.u32())); }
B32_THUNK(_ntohs) { c.ret(toNetwork16(c.args.u32())); }
B32_THUNK(_htonl) { c.ret(toNetwork32(c.args.u32())); }
B32_THUNK(_ntohl) { c.ret(toNetwork32(c.args.u32())); }
B32_THUNK(_isupper) { c.ret(uint32_t(std::isupper(c.args.i32()))); }
B32_THUNK(_islower) { c.ret(uint32_t(std::islower(c.args.i32()))); }
B32_THUNK(_ispunct) { c.ret(uint32_t(std::ispunct(c.args.i32()))); }
B32_THUNK(_isprint) { c.ret(uint32_t(std::isprint(c.args.i32()))); }
B32_THUNK(_isgraph) { c.ret(uint32_t(std::isgraph(c.args.i32()))); }
B32_THUNK(_iscntrl) { c.ret(uint32_t(std::iscntrl(c.args.i32()))); }
// int getchar(void): the host's standard input, which is the guest's.
B32_THUNK(_getchar) { c.ret(uint32_t(std::getchar())); }
// char *tmpnam(char *): a name in the user's temporary folder as confstr gives it (which the sandbox lets a guest
// write), into the buffer given or one kept for it (L_tmpnam is 1024 on the Mac); NULL without one.
B32_THUNK(_tmpnam) {
    static GuestAddr kept = 0;
    GuestAddr out = c.args.ptr();
    if (!out) {
        if (!kept) kept = c.heap.calloc(1, 1024);
        out = kept;
    }
    static std::atomic<uint32_t> counter{0};
    char dir[1024] = "";
    if (!confstr(_CS_DARWIN_USER_TEMP_DIR, dir, sizeof dir)) return c.ret(0);
    std::string name = std::string(dir) + "b32tmp." + std::to_string(getpid()) + "." + std::to_string(counter++);
    if (name.size() >= 1024) return c.ret(0);
    c.mem.copyIn(out, name.c_str(), name.size() + 1);
    c.ret(out);
}
// char *getlogin(void): the user's name, in a buffer kept for it. The host's getlogin gives "root" in an application
// that the Finder or `open` started, so the name is the one of the user the program runs as. Jane's Hotel saves its
// profile in /Users/<name>/Library, and with "root" it saved nothing and showed its tips again at each Play.
B32_THUNK(_getlogin) {
    static GuestAddr kept = 0;
    const struct passwd *user = ::getpwuid(::getuid());
    const char *name = user ? user->pw_name : getlogin();
    if (!name) return c.ret(0);
    if (!kept) kept = c.heap.calloc(1, 256);
    size_t n = std::min<size_t>(std::strlen(name), 255);
    c.mem.copyIn(kept, name, n);
    c.mem.write<uint8_t>(kept + uint32_t(n), 0);
    c.ret(kept);
}
// int mblen(const char *, size_t): the C library's own (the bytes are read where they are).
B32_THUNK(_mblen) {
    GuestAddr s = c.args.ptr();
    uint32_t n = c.args.u32();
    GuestCtype ctype;
    c.ret(uint32_t(mblen(s ? c.mem.ptr<char>(s) : nullptr, n)));
}
// The compiler's helpers for 64-bit values: a shift right with the sign, and a comparison (0 less, 1 equal, 2 greater).
B32_THUNK(___ashrdi3) {
    const int64_t value = int64_t(c.args.u64());
    c.ret64(uint64_t(value >> (c.args.u32() & 63)));
}
B32_THUNK(___cmpdi2) {
    const int64_t a = int64_t(c.args.u64()), b = int64_t(c.args.u64());
    c.ret(a < b ? 0 : a == b ? 1 : 2);
}
B32_THUNK(___powisf2) {
    const float x = c.args.f32();
    c.retF32(float(std::pow(double(x), double(c.args.i32()))));
}
// double complex casinh(double complex), and its like: 16 bytes in, 16 bytes out by the hidden pointer. The float ones are 8 bytes, which
// come back in two registers.
#define B32_COMPLEX(name, function)                                                     \
    B32_THUNK(_##name) {                                                                \
        StructResult out(c, 16);                                                        \
        const double re = c.args.f64(), im = c.args.f64();                              \
        const std::complex<double> z = std::function(std::complex<double>(re, im));     \
        c.mem.write<double>(out, z.real()), c.mem.write<double>(out + 8, z.imag());     \
    }                                                                                   \
    B32_THUNK(_##name##f) {                                                             \
        const float re = c.args.f32(), im = c.args.f32();                               \
        const std::complex<float> z = std::function(std::complex<float>(re, im));       \
        const float parts[2] = {z.real(), z.imag()};                                    \
        uint64_t both;                                                                  \
        std::memcpy(&both, parts, 8);                                                   \
        c.ret64(both);                                                                  \
    }
B32_COMPLEX(casinh, asinh)
B32_COMPLEX(cacosh, acosh)
B32_COMPLEX(catanh, atanh)
// double __powidf2(double, int): compiler-rt's x to an integer power, as the compiler's own helper does it.
B32_THUNK(___powidf2) {
    double x = c.args.f64();
    int32_t n = c.args.i32();
    bool reciprocal = n < 0;
    double r = 1;
    for (int64_t m = reciprocal ? -int64_t(n) : n; m; m >>= 1, x *= x)
        if (m & 1) r *= x;
    c.retF64(reciprocal ? 1 / r : r);
}
// kern_return_t thread_stack_pcs(vm_address_t *buffer, unsigned max, unsigned *count): no frames, as backtrace.
B32_THUNK(_thread_stack_pcs) {
    c.args.ptr();
    c.args.u32();
    if (GuestAddr count = c.args.ptr()) c.mem.write<uint32_t>(count, 0);
    c.ret(0);
}
B32_THUNK(_isalnum) { c.ret(uint32_t(std::isalnum(c.args.i32()))); }
B32_THUNK(_isspace) { c.ret(uint32_t(std::isspace(c.args.i32()))); }
B32_THUNK(_iswspace) { c.ret(uint32_t(std::iswspace(wint_t(c.args.u32())))); }
// The other wide-character class and case calls (AirportMania's console registry lowers its names with towlower; with
// none, every name became empty and its duplicate-name assertion fired).
B32_THUNK(_towlower) { c.ret(uint32_t(std::towlower(wint_t(c.args.u32())))); }
B32_THUNK(_towupper) { c.ret(uint32_t(std::towupper(wint_t(c.args.u32())))); }
B32_THUNK(_iswalpha) { c.ret(uint32_t(std::iswalpha(wint_t(c.args.u32())))); }
B32_THUNK(_iswdigit) { c.ret(uint32_t(std::iswdigit(wint_t(c.args.u32())))); }
B32_THUNK(_iswalnum) { c.ret(uint32_t(std::iswalnum(wint_t(c.args.u32())))); }
B32_THUNK(_iswupper) { c.ret(uint32_t(std::iswupper(wint_t(c.args.u32())))); }
B32_THUNK(_iswlower) { c.ret(uint32_t(std::iswlower(wint_t(c.args.u32())))); }
B32_THUNK(_iswpunct) { c.ret(uint32_t(std::iswpunct(wint_t(c.args.u32())))); }
B32_THUNK(_iswprint) { c.ret(uint32_t(std::iswprint(wint_t(c.args.u32())))); }
B32_THUNK(_iswxdigit) { c.ret(uint32_t(std::iswxdigit(wint_t(c.args.u32())))); }

// char *strnstr(const char *big, const char *little, size_t len)
B32_THUNK(_strnstr) {
    GuestAddr big = c.args.ptr();
    const char *little = c.mem.cstr(c.args.ptr());
    const char *found = strnstr(c.mem.ptr<char>(big), little, c.args.u32());
    c.ret(found ? big + GuestAddr(found - c.mem.ptr<char>(big)) : 0);
}

// void *bsearch(const void *key, const void *base, size_t n, size_t size, int (*compare)(const void *, const void *))
// void *lfind(const void *key, const void *base, size_t *count, size_t width, int (*compare)(const void *, const void *))
B32_THUNK(_lfind) {
    GuestAddr key = c.args.ptr(), base = c.args.ptr(), count = c.args.ptr();
    const uint32_t width = c.args.u32();
    GuestAddr compare = c.args.ptr();
    for (uint32_t i = 0, n = count ? c.mem.read<uint32_t>(count) : 0; i < n; i++)
        if (int32_t(c.cpu.call(compare, {key, base + i * width})) == 0) return c.ret(base + i * width);
    c.ret(0);
}
B32_THUNK(_bsearch) {
    GuestAddr key = c.args.ptr(), base = c.args.ptr();
    uint32_t n = c.args.u32(), size = c.args.u32();
    GuestAddr compare = c.args.ptr();
    uint32_t lo = 0, hi = n;
    while (lo < hi) {
        uint32_t mid = lo + (hi - lo) / 2;
        GuestAddr element = base + mid * size;
        auto order = int32_t(c.cpu.call(compare, {key, element}));
        if (order == 0) {
            c.ret(element);
            return;
        }
        if (order < 0) hi = mid;
        else lo = mid + 1;
    }
    c.ret(0);
}

// tsearch, tfind, tdelete and twalk: a binary search tree in guest memory, unbalanced as BSD's is.
// A node is { const void *key; node *left; node *right; }, and the functions hand back a node, whose
// first word is its key. The comparator is the guest's.
namespace {
constexpr uint32_t kTreeLeft = 4, kTreeRight = 8;
// The link that holds `key`'s node, or the empty link where it would go.
GuestAddr treeLink(Call &c, GuestAddr key, GuestAddr link, GuestAddr compare) {
    while (GuestAddr node = c.mem.read<uint32_t>(link)) {
        auto order = int32_t(c.cpu.call(compare, {key, c.mem.read<uint32_t>(node)}));
        if (order == 0) break;
        link = node + (order < 0 ? kTreeLeft : kTreeRight);
    }
    return link;
}
void treeWalk(Call &c, GuestAddr node, GuestAddr action, uint32_t level) {
    enum { preorder, postorder, endorder, leaf };
    GuestAddr left = c.mem.read<uint32_t>(node + kTreeLeft), right = c.mem.read<uint32_t>(node + kTreeRight);
    if (!left && !right) {
        c.cpu.call(action, {node, leaf, level});
        return;
    }
    c.cpu.call(action, {node, preorder, level});
    if (left) treeWalk(c, left, action, level + 1);
    c.cpu.call(action, {node, postorder, level});
    if (right) treeWalk(c, right, action, level + 1);
    c.cpu.call(action, {node, endorder, level});
}
}  // namespace

// void *tsearch(const void *key, void **rootp, int (*compar)(const void *, const void *))
B32_THUNK(_tsearch) {
    GuestAddr key = c.args.ptr(), root = c.args.ptr(), compare = c.args.ptr();
    if (!root) return c.ret(0);
    GuestAddr link = treeLink(c, key, root, compare);
    if (GuestAddr node = c.mem.read<uint32_t>(link)) return c.ret(node);
    GuestAddr node = c.heap.calloc(1, 12);
    c.mem.write<uint32_t>(node, key);
    c.mem.write<uint32_t>(link, node);
    c.ret(node);
}
B32_THUNK(_tfind) {
    GuestAddr key = c.args.ptr(), root = c.args.ptr(), compare = c.args.ptr();
    c.ret(root ? c.mem.read<uint32_t>(treeLink(c, key, root, compare)) : 0);
}
// void *tdelete(const void *key, void **rootp, compar): the deleted node's parent (or, for the root,
// any non-null pointer), or NULL if the key isn't there.
B32_THUNK(_tdelete) {
    GuestAddr key = c.args.ptr(), link = c.args.ptr(), compare = c.args.ptr();
    if (!link || !c.mem.read<uint32_t>(link)) return c.ret(0);
    GuestAddr parent = c.mem.read<uint32_t>(link);
    for (;;) {
        GuestAddr node = c.mem.read<uint32_t>(link);
        auto order = int32_t(c.cpu.call(compare, {key, c.mem.read<uint32_t>(node)}));
        if (order == 0) break;
        parent = node;
        link = node + (order < 0 ? kTreeLeft : kTreeRight);
        if (!c.mem.read<uint32_t>(link)) return c.ret(0);
    }
    GuestAddr node = c.mem.read<uint32_t>(link);
    GuestAddr r = c.mem.read<uint32_t>(node + kTreeRight), q = c.mem.read<uint32_t>(node + kTreeLeft);
    if (!q) q = r;
    else if (r) {
        if (!c.mem.read<uint32_t>(r + kTreeLeft)) {
            c.mem.write<uint32_t>(r + kTreeLeft, q);
            q = r;
        } else {
            for (q = c.mem.read<uint32_t>(r + kTreeLeft); c.mem.read<uint32_t>(q + kTreeLeft);
                 q = c.mem.read<uint32_t>(r + kTreeLeft))
                r = q;
            c.mem.write<uint32_t>(r + kTreeLeft, c.mem.read<uint32_t>(q + kTreeRight));
            c.mem.write<uint32_t>(q + kTreeLeft, c.mem.read<uint32_t>(node + kTreeLeft));
            c.mem.write<uint32_t>(q + kTreeRight, c.mem.read<uint32_t>(node + kTreeRight));
        }
    }
    c.heap.free(node);
    c.mem.write<uint32_t>(link, q);
    c.ret(parent);
}
// void twalk(const void *root, void (*action)(const void *node, VISIT, int level))
B32_THUNK(_twalk) {
    GuestAddr root = c.args.ptr(), action = c.args.ptr();
    if (root && action) treeWalk(c, root, action, 0);
}

// void *sbrk(int increment): there's no program break, only the heap. A program that measures its
// memory with sbrk(0) sees one that doesn't move; one that asks for more is given a heap block.
B32_THUNK(_sbrk) {
    static GuestAddr base = c.heap.alloc(16);
    int32_t increment = c.args.i32();
    c.ret(increment > 0 ? c.heap.alloc(uint32_t(increment)) : base);
}

// int mkstemp(char *template): fills in the template in place.
B32_THUNK(_mkstemp) { retErrno(c, mkstemp(c.mem.ptr<char>(c.args.ptr()))); }
// int mkstemps(char *template, int suffixlen): the same, with a suffix after the X's.
B32_THUNK(_mkstemps) {
    char *path = c.mem.ptr<char>(c.args.ptr());
    retErrno(c, mkstemps(path, c.args.i32()));
}

// time_t mktime(struct tm *), timegm(struct tm *) (the same in UTC): the guest's tm is nine ints, tm_gmtoff and
// tm_zone; both normalize its fields in place.
namespace {
void normalizeTm(Call &c, time_t (*convert)(struct tm *)) {
    GuestAddr p = c.args.ptr();
    struct tm t{};
    int32_t ints[9];
    c.mem.readWords(p, ints, sizeof ints);
    t.tm_sec = ints[0], t.tm_min = ints[1], t.tm_hour = ints[2], t.tm_mday = ints[3], t.tm_mon = ints[4];
    t.tm_year = ints[5], t.tm_wday = ints[6], t.tm_yday = ints[7], t.tm_isdst = ints[8];
    time_t result = convert(&t);
    const int32_t normalized[9] = {t.tm_sec, t.tm_min, t.tm_hour, t.tm_mday, t.tm_mon, t.tm_year, t.tm_wday, t.tm_yday, t.tm_isdst};
    c.mem.writeWords(p, normalized, sizeof normalized);
    c.mem.write<int32_t>(p + 36, int32_t(t.tm_gmtoff));
    c.ret(uint32_t(int32_t(result)));
}
}  // namespace
B32_THUNK(_mktime) { normalizeTm(c, ::mktime); }
B32_THUNK(_timegm) { normalizeTm(c, ::timegm); }
B32_THUNK(_timelocal) { normalizeTm(c, ::timelocal); }

// struct lconv *localeconv(void): the C locale's, built once.
// char *nl_langinfo(nl_item): the host's answer (the items are numbered alike).
B32_THUNK(_nl_langinfo) { c.ret(c.rt.internString(nl_langinfo(nl_item(c.args.i32())))); }

B32_THUNK(_localeconv) {
    static GuestAddr lconv = [&] {
        // Ten char * fields, then fourteen chars (CHAR_MAX: not available).
        GuestAddr l = c.heap.calloc(1, 40 + 16);
        GuestAddr dot = c.rt.internString("."), empty = c.rt.internString("");
        c.mem.write<uint32_t>(l, dot);
        for (uint32_t i = 1; i < 10; i++) c.mem.write<uint32_t>(l + i * 4, empty);
        for (uint32_t i = 0; i < 14; i++) c.mem.write<uint8_t>(l + 40 + i, 127);
        return l;
    }();
    c.ret(lconv);
}

// long double sinl(long double), cosl
B32_THUNK(_sinl) { c.retF64(double(std::sin(c.args.longDouble()))); }
B32_THUNK(_cosl) { c.retF64(double(std::cos(c.args.longDouble()))); }
// long long llroundl(long double)
B32_THUNK(_llroundl) { c.ret64(uint64_t(std::llround(c.args.longDouble()))); }
// long double floorl, ceill, log10l(long double), powl(long double, long double) (architecture/i386/math.h): in
// double precision, the result in ST(0) as a long double's is (Twin Moons).
// int __signbitf(float), __signbitd(double), __signbitl(long double): signbit()'s functions in the i386 math.h.
B32_THUNK(___signbitf) { c.ret(std::signbit(c.args.f32()) ? 1 : 0); }
B32_THUNK(___signbitd) { c.ret(std::signbit(c.args.f64()) ? 1 : 0); }
B32_THUNK(___signbitl) { c.ret(std::signbit(c.args.longDouble()) ? 1 : 0); }
B32_THUNK(_floorl) { c.retF64(std::floor(c.args.longDouble())); }
B32_THUNK(_ceill) { c.retF64(std::ceil(c.args.longDouble())); }
B32_THUNK(_log10l) { c.retF64(std::log10(c.args.longDouble())); }
B32_THUNK(_powl) {
    double x = c.args.longDouble();
    c.retF64(std::pow(x, c.args.longDouble()));
}
// The rest of math.h's long double functions, in double precision as above. Torus Trooper (D, Phobos's std.math)
// imports them all and calls atan2l as its first level starts.
namespace {
// A long double stored for the guest: the x87's 80 bits (i386), a pair of doubles (PowerPC), or a double.
void storeLongDouble(Call &c, GuestAddr at, double value) {
#if defined(B32_GUEST_MAC) && !defined(B32_GUEST_PPC)
    uint8_t bytes[10];
    toFloat80(value, bytes);
    c.mem.copyIn(at, bytes, sizeof bytes);
#else
    c.mem.write<double>(at, value);
    if (arch::kLongDoubleWords == 4) c.mem.write<double>(at + 8, 0.0);
#endif
}
}  // namespace
B32_THUNK(_acosl) { c.retF64(std::acos(c.args.longDouble())); }
B32_THUNK(_asinl) { c.retF64(std::asin(c.args.longDouble())); }
B32_THUNK(_atanl) { c.retF64(std::atan(c.args.longDouble())); }
B32_THUNK(_cbrtl) { c.retF64(std::cbrt(c.args.longDouble())); }
B32_THUNK(_erfl) { c.retF64(std::erf(c.args.longDouble())); }
B32_THUNK(_erfcl) { c.retF64(std::erfc(c.args.longDouble())); }
B32_THUNK(_lgammal) { c.retF64(std::lgamma(c.args.longDouble())); }
B32_THUNK(_tgammal) { c.retF64(std::tgamma(c.args.longDouble())); }
B32_THUNK(_log1pl) { c.retF64(std::log1p(c.args.longDouble())); }
B32_THUNK(_logbl) { c.retF64(std::logb(c.args.longDouble())); }
B32_THUNK(_nearbyintl) { c.retF64(std::nearbyint(c.args.longDouble())); }
B32_THUNK(_roundl) { c.retF64(std::round(c.args.longDouble())); }
B32_THUNK(_truncl) { c.retF64(std::trunc(c.args.longDouble())); }
B32_THUNK(_ilogbl) { c.ret(uint32_t(std::ilogb(c.args.longDouble()))); }
B32_THUNK(_llrintl) { c.ret64(uint64_t(std::llrint(c.args.longDouble()))); }
B32_THUNK(_atan2l) {
    double y = c.args.longDouble();
    c.retF64(std::atan2(y, c.args.longDouble()));
}
B32_THUNK(_nextafterl) {
    double x = c.args.longDouble();
    c.retF64(std::nextafter(x, c.args.longDouble()));
}
B32_THUNK(_remainderl) {
    double x = c.args.longDouble();
    c.retF64(std::remainder(x, c.args.longDouble()));
}
// long double remquol(long double x, long double y, int *quo)
B32_THUNK(_remquol) {
    double x = c.args.longDouble(), y = c.args.longDouble();
    GuestAddr quo = c.args.ptr();
    int q = 0;
    double r = std::remquo(x, y, &q);
    if (quo) c.mem.write<int32_t>(quo, q);
    c.retF64(r);
}
// long double modfl(long double x, long double *whole)
B32_THUNK(_modfl) {
    double x = c.args.longDouble();
    GuestAddr whole = c.args.ptr();
    double w;
    double fraction = std::modf(x, &w);
    if (whole) storeLongDouble(c, whole, w);
    c.retF64(fraction);
}
// long double nanl(const char *tag)
B32_THUNK(_nanl) {
    c.args.ptr();
    c.retF64(std::nan(""));
}

// --- compiler helpers ----------------------------------------------------------------------------

// unsigned __udivmodsi4(unsigned a, unsigned b, unsigned *remainder)
B32_THUNK(___udivmodsi4) {
    uint32_t a = c.args.u32(), b = c.args.u32();
    GuestAddr remainder = c.args.ptr();
    uint32_t q = b ? a / b : 0;
    if (remainder) c.mem.write<uint32_t>(remainder, b ? a % b : a);
    c.ret(q);
}
// int __divmodsi4(int a, int b, int *remainder)
B32_THUNK(___divmodsi4) {
    int32_t a = c.args.i32(), b = c.args.i32();
    GuestAddr remainder = c.args.ptr();
    // Division by zero is undefined; INT_MIN / -1 wraps, as the ARM helpers do.
    int32_t q = b == 0 ? 0 : (b == -1 ? int32_t(0u - uint32_t(a)) : a / b);
    if (remainder) c.mem.write<int32_t>(remainder, b == 0 ? a : (b == -1 ? 0 : a % b));
    c.ret(uint32_t(q));
}
B32_THUNK(___exp10) { c.retF64(std::pow(10.0, c.args.f64())); }
B32_THUNK(___exp10f) { c.retF32(std::pow(10.0f, c.args.f32())); }
// struct { float sin, cos; } __sincosf_stret(float): 8 bytes, returned through r0.
B32_THUNK(___sincosf_stret) {
    StructResult out(c, 8);
    float x = c.args.f32();
    c.mem.write<float>(out, std::sin(x));
    c.mem.write<float>(out + 4, std::cos(x));
}
B32_THUNK(___sincos_stret) {
    StructResult out(c, 16);
    double x = c.args.f64();
    c.mem.write<double>(out, std::sin(x));
    c.mem.write<double>(out + 8, std::cos(x));
}

// --- the rest of the _FORTIFY_SOURCE family -------------------------------------------------------
// The extra size argument is the destination's, which the host needn't check again.

namespace {
char *hostChars(Call &c, GuestAddr p) { return p ? c.mem.ptr<char>(p) : nullptr; }

void writeFormatted(Call &c, GuestAddr buffer, uint32_t size, const std::string &s) {
    if (!size) return;
    size_t n = std::min<size_t>(s.size(), size - 1);
    c.mem.copyIn(buffer, s.data(), n);
    c.mem.write<char>(buffer + uint32_t(n), '\0');
}
}  // namespace

B32_THUNK(___strcpy_chk) {
    GuestAddr dst = c.args.ptr();
    std::strcpy(hostChars(c, dst), c.mem.cstr(c.args.ptr()));
    c.ret(dst);
}
B32_THUNK(___strncpy_chk) {
    GuestAddr dst = c.args.ptr();
    const char *src = c.mem.cstr(c.args.ptr());
    std::strncpy(hostChars(c, dst), src, c.args.u32());
    c.ret(dst);
}
B32_THUNK(___strncat_chk) {
    GuestAddr dst = c.args.ptr();
    const char *src = c.mem.cstr(c.args.ptr());
    std::strncat(hostChars(c, dst), src, c.args.u32());
    c.ret(dst);
}
B32_THUNK(___memmove_chk) {
    GuestAddr dst = c.args.ptr(), src = c.args.ptr();
    uint32_t size = c.args.u32();
    std::memmove(hostChars(c, dst), hostChars(c, src), size);
    c.cpu.hostWrote(dst, size);
    c.ret(dst);
}
// int __snprintf_chk(char *s, size_t maxlen, int flag, size_t slen, const char *format, ...)
B32_THUNK(___snprintf_chk) {
    GuestAddr buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    c.args.i32();
    c.args.u32();
    std::string s = formatGuest(c, c.mem.cstr(c.args.ptr()), c.args);
    writeFormatted(c, buffer, size, s);
    c.ret(uint32_t(s.size()));
}
// int __vsnprintf_chk(char *s, size_t maxlen, int flag, size_t slen, const char *format, va_list)
B32_THUNK(___vsnprintf_chk) {
    GuestAddr buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    c.args.i32();
    c.args.u32();
    const char *format = c.mem.cstr(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    std::string s = formatGuest(c, format, va);
    writeFormatted(c, buffer, size, s);
    c.ret(uint32_t(s.size()));
}
// int __vsprintf_chk(char *s, int flag, size_t slen, const char *format, va_list)
B32_THUNK(___vsprintf_chk) {
    GuestAddr buffer = c.args.ptr();
    c.args.i32();
    c.args.u32();
    const char *format = c.mem.cstr(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    std::string s = formatGuest(c, format, va);
    c.mem.copyIn(buffer, s.c_str(), s.size() + 1);
    c.ret(uint32_t(s.size()));
}

// --- system logging, notifications and extended attributes ------------------------------------

// Apple System Log: messages go to the log; there's nothing to search.
B32_THUNK(_asl_open) { c.ret(1); }
B32_THUNK(_asl_new) { c.ret(1); }
B32_THUNK(_asl_free) {}
B32_THUNK(_asl_close) {}
B32_THUNK(_asl_send) { c.ret(0); }   // int asl_send(aslclient, aslmsg)
B32_THUNK(_asl_key) { c.ret(0); }    // const char *asl_key(aslmsg, uint32_t n): a message has no keys here
B32_THUNK(_asl_set_filter) { c.ret(0); }
B32_THUNK(_asl_add_output_file) { c.ret(0); }
B32_THUNK(_asl_set) { c.ret(0); }
B32_THUNK(_asl_set_query) { c.ret(0); }
B32_THUNK(_asl_get) { c.ret(0); }
B32_THUNK(_asl_search) { c.ret(0); }
B32_THUNK(_aslresponse_next) { c.ret(0); }
B32_THUNK(_aslresponse_free) {}
// int asl_log(aslclient, aslmsg, int level, const char *format, ...)
B32_THUNK(_asl_log) {
    c.args.u32();
    c.args.u32();
    c.args.i32();
    std::string s = formatGuest(c, c.mem.cstr(c.args.ptr()), c.args);
    log("asl: %s", s.c_str());
    c.ret(0);
}

// int asl_vlog(aslclient, aslmsg, int level, const char *format, va_list)
B32_THUNK(_asl_vlog) {
    c.args.u32();
    c.args.u32();
    c.args.i32();
    const char *format = c.mem.cstr(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    log("asl: %s", formatGuest(c, format, va).c_str());
    c.ret(0);
}

// Darwin notifications aren't delivered to the guest; registering succeeds.
// uint32_t notify_register_dispatch(const char *name, int *token, dispatch_queue_t, notify_handler_t)
B32_THUNK(_notify_register_dispatch) {
    static std::atomic<int32_t> nextToken{1};
    c.args.ptr();
    if (GuestAddr token = c.args.ptr()) c.mem.write<int32_t>(token, nextToken++);
    c.ret(0);
}
B32_THUNK(_notify_cancel) { c.ret(0); }

#if !defined(B32_GUEST_MAC)  // the Mac has the calls in posix.cpp
// No extended attributes on the guest's files.
B32_THUNK(_getxattr) {
    setGuestErrno(c, ENOATTR);
    c.ret(uint32_t(-1));
}
B32_THUNK(_removexattr) { c.ret(0); }
#endif
// ssize_t fgetxattr(int, const char *name, void *value, size_t, u_int32_t position, int options), fsetxattr: an open file's, the Mac's.
B32_THUNK(_fgetxattr) {
    const int fd = c.args.i32();
    const std::string name = c.mem.cstr(c.args.ptr());
    const GuestAddr value = c.args.ptr();
    const uint32_t size = c.args.u32(), position = c.args.u32();
    const int options = c.args.i32();
    const ssize_t n = ::fgetxattr(fd, name.c_str(), value ? c.mem.ptr<void>(value) : nullptr, size, position, options);
    if (n < 0) setGuestErrno(c, errno);
    c.ret(uint32_t(int32_t(n)));
}
B32_THUNK(_fsetxattr) {
    const int fd = c.args.i32();
    const std::string name = c.mem.cstr(c.args.ptr());
    const GuestAddr value = c.args.ptr();
    const uint32_t size = c.args.u32(), position = c.args.u32();
    const int options = c.args.i32();
    const int result = ::fsetxattr(fd, name.c_str(), value ? c.mem.ptr<void>(value) : nullptr, size, position, options);
    if (result < 0) setGuestErrno(c, errno);
    c.ret(uint32_t(result));
}

// kern_return_t host_info(host_t, host_flavor_t flavor, host_info_t out, mach_msg_type_number_t *count)
// HOST_BASIC_INFO: the Mac's processors and memory, with the guest's processor type. Alawar's engine reads the number of
// processors here without a look at the result, and starts that many threads for its films. With the failure there was
// before, Alex Hunter: Lord of the Mind started none and waited for its first film without end. Callers from before
// 10.5 have room for five words only (HOST_BASIC_INFO_OLD_COUNT).
B32_THUNK(_host_info) {
    c.args.u32();
    int flavor = c.args.i32();
    GuestAddr out = c.args.ptr();
    GuestAddr count = c.args.ptr();
    uint32_t room = count ? c.mem.read<uint32_t>(count) : 0;
    if (flavor == HOST_SCHED_INFO && room >= 2) {
        c.mem.write<uint32_t>(out, 10);
        c.mem.write<uint32_t>(out + 4, 10);
        c.mem.write<uint32_t>(count, 2);
        return c.ret(KERN_SUCCESS);
    }
    struct host_basic_info host {};
    mach_msg_type_number_t size = HOST_BASIC_INFO_COUNT;
    if (flavor != HOST_BASIC_INFO || room < 5 ||
        ::host_info(mach_host_self(), HOST_BASIC_INFO, reinterpret_cast<host_info_t>(&host), &size) != KERN_SUCCESS)
        return c.ret(KERN_FAILURE);
#if defined(B32_GUEST_I386)
    const uint32_t type = CPU_TYPE_I386, subtype = CPU_SUBTYPE_486;
#else
    const uint32_t type = CPU_TYPE_POWERPC, subtype = CPU_SUBTYPE_POWERPC_7450;
#endif
    // Four at most, as MPProcessors.
    host.max_cpus = std::min(host.max_cpus, 4), host.avail_cpus = std::min(host.avail_cpus, 4);
    host.physical_cpu = std::min(host.physical_cpu, 4), host.physical_cpu_max = std::min(host.physical_cpu_max, 4);
    host.logical_cpu = std::min(host.logical_cpu, 4), host.logical_cpu_max = std::min(host.logical_cpu_max, 4);
    const uint32_t words[] = {uint32_t(host.max_cpus), uint32_t(host.avail_cpus),
                              uint32_t(std::min<uint64_t>(reportedMemory(), 0x80000000)), type, subtype, 0,
                              uint32_t(host.physical_cpu), uint32_t(host.physical_cpu_max), uint32_t(host.logical_cpu),
                              uint32_t(host.logical_cpu_max)};
    uint32_t given = room >= 12 ? 10 : 5;
    for (uint32_t i = 0; i < given; i++) c.mem.write<uint32_t>(out + i * 4, words[i]);
    if (given == 10) c.mem.write<uint64_t>(out + 40, reportedMemory());
    c.mem.write<uint32_t>(count, given == 10 ? 12 : 5);
    c.ret(KERN_SUCCESS);
}
B32_THUNK(_atoll) { c.ret64(uint64_t(std::atoll(c.mem.cstr(c.args.ptr())))); }

// Unsigned 64-bit integers to floating point.
B32_THUNK(___floatundidf) { c.retF64(double(c.args.u64())); }
B32_THUNK(___floatundisf) { c.retF32(float(c.args.u64())); }

// --- more of the C library ---------------------------------------------------------------------

// void *reallocf(void *, size_t): realloc that frees the block when it fails.
B32_THUNK(_reallocf) {
    GuestAddr p = c.args.ptr();
    uint32_t size = c.args.u32();
    GuestAddr q = c.heap.realloc(p, size);
    if (!q && p && size) c.heap.free(p);
    c.ret(q);
}
B32_THUNK(_isatty) { c.ret(uint32_t(::isatty(c.args.i32()))); }
B32_THUNK(_isxdigit) { c.ret(uint32_t(std::isxdigit(c.args.i32()))); }
B32_THUNK(_digittoint) {
    int ch = c.args.i32();
    c.ret(uint32_t(std::isdigit(ch) ? ch - '0' : std::isxdigit(ch) ? (std::tolower(ch) - 'a' + 10) : 0));
}

// int pthread_attr_getstacksize(const pthread_attr_t *, size_t *): guest threads get 1 MB.
B32_THUNK(_pthread_attr_getstacksize) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 1 << 20);
    c.ret(0);
}

// void qsort_b(void *base, size_t n, size_t size, int (^compare)(const void *, const void *))
B32_THUNK(_qsort_b) {
    GuestAddr base = c.args.ptr();
    uint32_t n = c.args.u32(), size = c.args.u32();
    GuestAddr block = c.args.ptr();
    GuestAddr invoke = c.mem.read<uint32_t>(block + 12);
    // Insertion into a sorted copy keeps the comparisons in guest memory; n is small in practice.
    std::vector<uint8_t> tmp(size);
    for (uint32_t i = 1; i < n; i++) {
        std::memcpy(tmp.data(), c.mem.ptr<void>(base + i * size), size);
        GuestAddr key = c.heap.alloc(size);
        c.mem.copyIn(key, tmp.data(), size);
        uint32_t j = i;
        while (j > 0 && int32_t(c.cpu.call(invoke, {block, base + (j - 1) * size, key})) > 0) {
            std::memmove(c.mem.ptr<void>(base + j * size), c.mem.ptr<void>(base + (j - 1) * size), size);
            j--;
        }
        c.mem.copyIn(base + j * size, tmp.data(), size);
        c.heap.free(key);
    }
}

B32_THUNK(_OSAtomicOr32Orig) {
    uint32_t mask = c.args.u32();
    c.ret(c.mem.atomicUpdate<uint32_t>(c.args.ptr(), [&](uint32_t v) { return v | mask; }));
}

// The clock service: mach_timespec_t is { unsigned tv_sec; int tv_nsec }.
B32_THUNK(_host_get_clock_service) {
    c.args.u32();
    int id = c.args.i32();
    clock_serv_t clock = 0;
    kern_return_t kr = host_get_clock_service(mach_host_self(), id, &clock);
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, clock);
    c.ret(uint32_t(kr));
}
B32_THUNK(_clock_get_time) {
    clock_serv_t clock = c.args.u32();
    GuestAddr out = c.args.ptr();
    mach_timespec_t time;
    kern_return_t kr = clock_get_time(clock, &time);
    c.mem.write<int32_t>(out, time.tv_sec);
    c.mem.write<int32_t>(out + 4, time.tv_nsec);
    c.ret(uint32_t(kr));
}

B32_DATA(_in6addr_any, 16) {}
B32_DATA(_in6addr_loopback, 16) { rt.mem().write<uint8_t>(addr + 15, 1); }
