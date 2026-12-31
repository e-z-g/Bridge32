// A guest process: memory, heap, thunks, the loaded executable and its main
// thread's CPU.
#pragma once
#include <cstring>

#include "core/cpu/Cpu.h"
#include "core/loader/MachO.h"
#if defined(B32_GUEST_PPC)
#include "core/loader/Pef.h"
#include <map>
#include <set>
#endif
#include "core/mem/GuestHeap.h"
#include "core/thunks/Thunks.h"

#include <atomic>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <chrono>
#include <unordered_map>
#include <vector>

namespace b32 {

// Work a guest thread needs done on the host's main thread (AppKit's windows), for when the main thread is itself
// held in a guest's wait for that thread: posted here, and run by such waits on the main thread
// (MPWaitOnSemaphore) as well as through the main dispatch queue, whichever comes first.
void postMainThreadWork(std::function<void()> work);
// On the main thread: runs what is waiting. False if there was nothing.
bool runMainThreadWork();
// Work that stands for an interrupt-time routine (an asynchronous call's completion), held for the guest thread that
// made the call and run there at its next Thread Manager yield, while it holds the turn, so no guest thread runs
// between its parts; if that thread hasn't yielded within the delay, `late` runs it from elsewhere. The work is told
// whether it is on the thread that made the call.
void deferToYield(std::function<void(bool onCaller)> work, std::chrono::milliseconds delay);
// At a yield: the calling thread's deferred work.
void runDeferredHere();


namespace objc {
class Bridge;
}

class Runtime;
#if defined(B32_GUEST_PPC)
// An FSSpec for a file at spec, for a CFM fragment's init block (the AppKit shell's File Manager).
void pefFileSpec(Runtime &rt, Cpu &cpu, GuestAddr spec, const std::string &path);
#endif
// Opens a program's resource fork and its bundle's resource files as the application's resource files (the AppKit
// shell's Resource Manager).
void openProgramResources(Runtime &rt, const std::string &path);

class Runtime {
public:
    using CpuFactory = std::function<std::unique_ptr<Cpu>(GuestMemory &, Cpu::SvcHandler)>;

    explicit Runtime(CpuFactory makeCpu);
    ~Runtime();

    GuestMemory &mem() { return *mem_; }
    GuestHeap &heap() { return *heap_; }
    ThunkTable &thunks() { return *thunks_; }
    const Image &image() const { return image_; }
    // dyld's image list: the app (0), then the guest libraries in load order.
    // Loads the Mac's framework a program opens with dlopen, once, as those it links are loaded.
    static void openHostFramework(const std::string &path);
    size_t imageCount() const { return 1 + libraries_.size(); }
    // Steam's CEG decrypts the program's data sections in place, symbol pointers included, which Bridge32 bound at
    // load where dyld leaves lazy ones to be bound later: the bound pointers are kept at load and written back once
    // the decryption is done (darwin.cpp's stand-in for the DRM bundle's _steam).
    bool cegKept() const { return !cegKept_.empty(); }
    void restoreAfterCeg() {
        for (auto &[addr, bytes] : cegKept_) std::memcpy(mem_->ptr<uint8_t>(addr), bytes.data(), bytes.size());
    }
    const Image &imageAt(size_t i) const { return i == 0 ? image_ : libraries_[i - 1]; }
    bool imagesHaveText(const char *text) const;  // among the C strings of the program and its libraries
    Cpu &mainCpu() { return *cpu_; }
    objc::Bridge &bridge() { return *bridge_; }

    // The CPU of the guest thread running on this host thread, if any.
    static Cpu *currentCpu();
    // The current thread's CPU, attaching one (with its own guest stack) to
    // a host thread that hasn't run guest code before: callbacks from
    // AudioToolbox's or GCD's threads into guest functions.
    static Cpu &threadCpu();
    // Hands an attached thread's CPU back for reuse when the thread exits.
    void detachThreadCpu(Cpu *cpu, GuestAddr stackTop);

    // Runs fn(arg) as a new guest thread on the calling host thread, with
    // its own CPU and a guest stack in `slot` (1..kMaxThreads-1); returns
    // fn's result. exit() from the thread ends the process.
    // stackTop: the top of a stack the guest gave the thread (pthread_attr_setstack), or 0 for the slot's own.
    uint32_t runThread(uint32_t slot, GuestAddr fn, GuestAddr arg, GuestAddr stackTop = 0, GuestAddr record = 0);

    // Thrown by pthread_exit; runThread catches it and returns `value`.
    struct ThreadExit {
        uint32_t value;
    };

    // Directories holding guest (armv6/armv7) builds of system libraries the
    // host can't stand in for, such as GCC's libstdc++: a library the guest
    // links that is found here is loaded and run as guest code.
    void addGuestLibraryDir(const std::string &dir) { guestLibraryDirs_.push_back(dir); }
#if defined(B32_GUEST_PPC)
    // The Code Fragment Manager's calls (core/thunks/cfm.cpp): a connection to a fragment by name, one the program
    // loaded or a system library Bridge32 stands in for, and a symbol through it (its class: 2 a transition vector,
    // 1 data). 0 for none.
    uint32_t cfmConnect(Cpu &cpu, const std::string &name);
    GuestAddr cfmSymbol(uint32_t connection, const std::string &symbol, int *symbolClass);
    // GetDiskFragment: the PEF container at offset (length 0: to the end) of the file's data fork, loaded once and
    // its init routine run on the calling thread; a connection for cfmSymbol, 0 if it isn't one. *main gets its main.
    uint32_t cfmLoadFile(Cpu &cpu, const std::string &path, uint32_t offset, uint32_t length, GuestAddr *main);
    // GetMemFragment: the PEF container at `address` (length bytes) in guest memory, loaded once (by its address)
    // and its init routine run; a connection, 0 if it isn't one.
    uint32_t cfmLoadMemory(Cpu &cpu, GuestAddr address, uint32_t length, const std::string &name, GuestAddr *main);
    // A fragment's init routine, given a CFragSystem7InitBlock that locates it in the file (or, with `address`, in
    // memory: kMemoryCFragLocator); its result.
    int32_t runPefInit(Cpu &cpu, GuestAddr init, const std::string &file, GuestAddr address = 0, uint32_t length = 0);
    // The init routines of fragments loaded since the last call (a library's imports, loaded with it after start:
    // GetDiskFragment's DPLib, which opens its own resource file there), each once, dependencies first.
    void runPendingPefInits(Cpu &cpu);
#endif
    // A function the app or a guest library loaded so far exports under this name, or 0: for an import that
    // found nothing when its image was bound.
    GuestAddr lateExport(const std::string &symbol);

    // Loads the executable and binds every import. Doesn't run anything.
    void load(const std::string &path);

    // Loads a dylib and binds its imports without running anything, for
    // b32-inspect (thunks().missing() then lists what it needs).
    void inspectLibrary(const std::string &path) { loadGuestLibrary(path); }

    // Runs initializers and the entry point; returns the exit status.
    int run(const std::vector<std::string> &argv, const std::vector<std::string> &envp);

    // Called by exit() and friends: unwinds back out of run().
    [[noreturn]] void exit(int status);

    // dlsym: a symbol as the loader would bind it (the app's own, a guest
    // library's, a data symbol, ObjC data, a host constant or a thunk), or 0.
    // Without `inApp` the app's own exports are skipped, as for a dlsym on a
    // system library: an app that defines malloc looks the real one up there.
    GuestAddr lookUp(const std::string &symbol, bool inApp = true);
    GuestAddr lookUpOwn(const std::string &symbol, bool inApp);
    GuestAddr sharedDefinition(const std::string &symbol, GuestAddr found);  // the copy that the images share, of a weak definition
    // dlsym's RTLD_NEXT from code at `caller`: in the libraries its image links, then the host's. A plug-in loaded
    // beside it with a function of the same name is not among them (Building Academy's OpenGL stubs).
    GuestAddr lookUpNext(GuestAddr caller, const std::string &symbol);
    // Whether the program or a guest library loaded with it exports this symbol (nothing resolved or logged).
    bool guestExports(const std::string &symbol) const { return image_.exports.count(symbol) || libraryExports_.count(symbol); }

    // dlopen of a guest library (a path in the app, as engines load their
    // renderers and game code): loads it and any libraries it needs, runs
    // their initializers on `cpu`, and returns a handle, or 0 if there's no
    // such library. Opening one again returns the same handle.
    uint32_t openLibrary(const std::string &path, Cpu &cpu);
    std::string guestFrameworkBuild(const std::string &systemPath) const;
    uint32_t openGuestFramework(const std::string &systemPath, Cpu &cpu);
    // dlsym on such a handle: the library's own export, or 0.
    GuestAddr librarySymbol(uint32_t handle, const std::string &symbol);

    // Guest address of an imported data symbol (___stderrp etc.), or 0.
    GuestAddr dataSymbol(const std::string &symbol);
    // Copies a host string into guest memory that lives as long as the process.
    GuestAddr internString(const std::string &s);

private:
    GuestAddr resolve(const std::string &symbol);
    GuestAddr thisReturning(GuestAddr target);
    MachOLoader makeLoader();
    std::unordered_map<std::string, GuestAddr> nativeFunctions_;  // see arch::nativeFunction
    void loadLinkedLibraries(const std::vector<std::string> &dylibs, const std::vector<std::string> &rpaths, const std::string &loader);
    // The run-path search folders of the images being loaded, the innermost last: an image's @rpath is
    // searched in its own LC_RPATH entries and those of the images that loaded it, as dyld does.
    std::vector<std::vector<std::string>> rpathStack_;
    // Loads the guest library at `path` into the next window; its index in libraries_.
    size_t loadGuestLibrary(const std::string &path);
    void skipGlutDefaultDisplay(size_t index);
    // A loaded library that `path` is a copy of (see Runtime.cpp), or -1.
    long copyOfLoadedLibrary(const std::string &path) const;
    std::string findGuestLibrary(const std::string &installName, const std::string &loader = {}) const;
    // A CPU for a new guest thread, with its pthread slots (Cpu::tsd).
    std::unique_ptr<Cpu> newCpu();
    GuestAddr buildProcessStack(GuestAddr stackTop, const std::vector<std::string> &argv,
                                const std::vector<std::string> &envp, GuestAddr *argvOut, GuestAddr *envpOut,
                                GuestAddr *appleOut);

    std::unique_ptr<GuestMemory> mem_;
    // Keeps the comm page's approximate time current; stopped and joined before mem_ goes.
    std::thread commClock_;
    std::atomic<bool> commClockStop_{false};
    std::unique_ptr<GuestHeap> heap_;
    std::vector<std::pair<GuestAddr, std::vector<uint8_t>>> cegKept_;
    std::unique_ptr<ThunkTable> thunks_;
    CpuFactory makeCpu_;
    std::mutex attachLock_;
    std::vector<std::unique_ptr<Cpu>> attachedCpus_;  // never freed, but reused:
    std::vector<std::pair<Cpu *, GuestAddr>> idleCpus_;  // ...those whose threads have exited, with their stack tops
    std::unique_ptr<Cpu> cpu_;
    std::unique_ptr<objc::Bridge> bridge_;
    Image image_;
    std::vector<std::string> guestLibraryDirs_;
    std::string mainDir_;  // the executable's folder, for @rpath and @executable_path
    std::vector<Image> libraries_;  // guest libraries, dependencies first
    std::unordered_map<std::string, bool> librariesSeen_;  // by install name
    std::unordered_map<std::string, size_t> librariesByPath_;  // index in libraries_
    std::recursive_mutex openLock_;
    std::unordered_map<std::string, GuestAddr> libraryExports_;
    std::unordered_map<std::string, GuestAddr> weakDefinitions_;  // the first image's copy of each, which all bind to
    // Imports that found nothing when their image was bound, by symbol: where each went. A library built
    // for a flat namespace names no dependencies and counts on whichever image loads later to define what
    // it imports, so these are bound again as images arrive (bindPendingImports).
    struct PendingImport {
        GuestAddr where;
        int64_t addend;
        bool jump;  // an i386 jump table entry rather than a pointer
    };
    std::unordered_map<std::string, std::vector<PendingImport>> pendingImports_;
    void bindPendingImports(const std::unordered_map<std::string, GuestAddr> &exports);
    void writeDyldSection(const Image &image);
    std::unordered_map<GuestAddr, GuestAddr> thisShims_;  // library constructor -> shim returning this
    GuestAddr nextLibraryBase_;
    bool sharedRegionReserved_ = false;  // split-segment libraries' addresses, taken from the heap
    std::unordered_map<std::string, GuestAddr> data_;
#if defined(B32_GUEST_PPC)
    // A CFM program (a PEF container) and the fragments it imports from its own folder (core/loader/Pef.h).
    bool pef_ = false;
    std::map<std::string, PefFragment> pefLibraries_;  // by the name the program imports them by
    // Names no file in those folders provides (CarbonLib and the other system libraries), so the folders are searched
    // once a name, not once an imported symbol: 535 searches for IMLLib alone, each opening every file of its folder.
    std::set<std::string> pefNotFound_;
    // The folders of fragments loaded by GetDiskFragment from outside the program's folder, searched after it for
    // their libraries: Director's projectors unpack MacromediaRuntimeLib, IMLLib, DPLib and ProjLib into the
    // temporary folder, and ProjLib imports the other three from there (Super Sleuth, Street Cred).
    std::vector<std::string> pefFolders_;
    std::vector<std::pair<GuestAddr, std::string>> pefInits_;  // the fragments' init routines and files, dependencies first
    size_t pefInitsRun_ = 0;  // how many of them have run
    std::unordered_map<std::string, GuestAddr> thunkVectors_;  // a thunk's transition vector, by symbol
    void loadPef(const std::string &path, uint32_t offset = 0, uint32_t length = 0);
    GuestAddr thunkVector(const std::string &symbol);
    const PefFragment *pefLibrary(const std::string &name);
    PefLoader makePefLoader();
    std::vector<std::string> cfmConnections_;  // GetSharedLibrary's connections, by number - 1
#endif
    std::unordered_map<std::string, GuestAddr> strings_;
};

// Runs a guest thread's pthread key destructors as it ends (core/thunks/pthread.cpp).
void runKeyDestructors(Runtime &rt, Cpu &cpu);

// Imported data symbols (variables rather than functions). `init` fills the
// variable's guest memory once, when the import is first bound.
struct DataSymbolRegistry {
    using Init = void (*)(Runtime &, GuestAddr);
    struct Entry {
        uint32_t size;
        Init init;
    };
    static std::unordered_map<std::string, Entry> &all();
    DataSymbolRegistry(const char *symbol, uint32_t size, Init init) { all().emplace(symbol, Entry{size, init}); }
};

#define B32_DATA(symbol, size)                                                          \
    static void datainit_##symbol(::b32::Runtime &rt, ::b32::GuestAddr addr);           \
    static ::b32::DataSymbolRegistry dataregistry_##symbol(#symbol, size, datainit_##symbol); \
    static void datainit_##symbol([[maybe_unused]] ::b32::Runtime &rt, [[maybe_unused]] ::b32::GuestAddr addr)

}  // namespace b32
