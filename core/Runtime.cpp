#include "core/GuestClock.h"
#include "Runtime.h"

#include "core/Log.h"
#include "core/arch/Arch.h"
#include "core/mem/Layout.h"
#include "core/objc/Bridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <atomic>
#include <dirent.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <map>
#include <memory>
#include <pthread.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <fcntl.h>
#include <cctype>
#include <string_view>
#if defined(B32_GUEST_PPC)
#include "core/arch/ppc/PowerCpu.h"
#endif

#include <algorithm>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <set>
#include <exception>
#include <mach/mach_time.h>
#include <chrono>
#include <thread>

extern "C" void *objc_autoreleasePoolPush(void);
extern "C" void objc_autoreleasePoolPop(void *);

namespace b32 {

#if defined(B32_GUEST_I386)
void setEonSetFence(GuestAddr function);  // core/thunks/eon.cpp
void installOpcodeTree(GuestMemory &mem, const Section &text, GuestAddr stub);  // core/thunks/opcode_tree.cpp
#endif

namespace {
std::mutex mainWorkLock;
std::vector<std::function<void()>> mainWork;
}  // namespace
void postMainThreadWork(std::function<void()> work) {
    std::lock_guard guard(mainWorkLock);
    mainWork.push_back(std::move(work));
}
namespace {
struct Deferred {
    std::function<void(bool)> work;
    std::shared_ptr<std::atomic<bool>> taken;
};
std::mutex deferredLock;
std::map<pthread_t, std::vector<Deferred>> deferred;  // by the thread that made the call
}  // namespace
void deferToYield(std::function<void(bool)> work, std::chrono::milliseconds delay) {
    auto taken = std::make_shared<std::atomic<bool>>(false);
    {
        std::lock_guard guard(deferredLock);
        deferred[pthread_self()].push_back({work, taken});
    }
    static dispatch_queue_t late = dispatch_queue_create("b32.deferred-late", DISPATCH_QUEUE_SERIAL);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(delay.count()) * NSEC_PER_MSEC), late, ^{
        if (!taken->exchange(true)) work(false);
    });
}
void runDeferredHere() {
    std::vector<Deferred> now;
    {
        std::lock_guard guard(deferredLock);
        auto it = deferred.find(pthread_self());
        if (it == deferred.end()) return;
        now.swap(it->second);
        deferred.erase(it);
    }
    for (auto &d : now)
        if (!d.taken->exchange(true)) d.work(true);
}
bool runMainThreadWork() {
    std::vector<std::function<void()>> now;
    {
        std::lock_guard guard(mainWorkLock);
        now.swap(mainWork);
    }
    for (auto &work : now) work();
    return !now.empty();
}


namespace {
// Thrown by Runtime::exit from inside a thunk. SVCs are dispatched outside the
// JIT, so this only unwinds host frames.
struct ExitRequest {
    int status;
};

thread_local Cpu *currentCpuForThread = nullptr;
Runtime *instance = nullptr;

// A guest that calls exit() from code a host callback started (SDL's main runs from AppKit's
// applicationDidFinishLaunching: Chuzzle's demo after its "No Thanks!") throws ExitRequest where no handler
// can catch it, and the C++ runtime calls std::terminate: an abort, a crash report, and a Dock icon left behind.
// Terminating on an ExitRequest exits with the guest's status instead.
std::terminate_handler previousTerminate = nullptr;
[[noreturn]] void terminateOnExitRequest() {
    if (std::exception_ptr pending = std::current_exception()) {
        try {
            std::rethrow_exception(pending);
        } catch (const ExitRequest &request) {
            std::fflush(nullptr);
            std::_Exit(request.status);
        } catch (...) {
        }
    }
    if (previousTerminate) previousTerminate();
    std::abort();
}

// exit() from a thread other than the main one. std::exit ran the host's static destructors on that thread while the
// main thread was still in guest code: The Island: Castaway 2's game thread exits as its main thread closes the
// window, and AppKit's search for the next key window called through tables already torn down (a crash report on
// every quit that lost the race). Guest atexit handlers are never run (posix.cpp, cxxabi.cpp), so nothing is lost by
// ending at once, output flushed, as terminateOnExitRequest does.
[[noreturn]] void exitFromOtherThread(int status) {
    std::fflush(nullptr);
    std::_Exit(status);
}

// An attached host thread's CPU, handed back when the thread exits. GCD
// retires its worker threads and starts new ones all the time, and each
// that calls into the guest would otherwise keep a stack slot for good
// (AIDA64 ran out after ten minutes of timers).
struct AttachedCpu {
    Cpu *cpu = nullptr;
    GuestAddr stackTop = 0;
    ~AttachedCpu() {
        if (cpu) instance->detachThreadCpu(cpu, stackTop);
    }
};
thread_local AttachedCpu attachedCpu;
}  // namespace

Cpu *Runtime::currentCpu() { return currentCpuForThread; }

Cpu &Runtime::threadCpu() {
    if (currentCpuForThread) return *currentCpuForThread;
    Runtime &rt = *instance;
    std::lock_guard guard(rt.attachLock_);
    if (!rt.idleCpus_.empty()) {
        auto [cpu, stackTop] = rt.idleCpus_.back();
        rt.idleCpus_.pop_back();
        cpu->setSp(stackTop);
        currentCpuForThread = cpu;
        cpu->bindToCurrentThread();
        attachedCpu.cpu = cpu, attachedCpu.stackTop = stackTop;
        return *cpu;
    }
    // Attached threads take stack slots from the top down; guest threads
    // created with pthread_create take them from the bottom up.
    uint32_t slot = layout::kMaxThreads - 1 - uint32_t(rt.attachedCpus_.size());
    if (slot < layout::kMaxThreads - layout::kHostThreadSlots) fatal("too many host threads calling into the guest");
    auto cpu = rt.newCpu();
    GuestAddr stackBottom = layout::kStackBase + slot * layout::kStackSize;
    rt.mem_->map(stackBottom, layout::kStackSize);
    cpu->setSp(stackBottom + layout::kStackSize - 16);
    currentCpuForThread = cpu.get();
    cpu->bindToCurrentThread();
    attachedCpu.cpu = cpu.get(), attachedCpu.stackTop = stackBottom + layout::kStackSize - 16;
    rt.attachedCpus_.push_back(std::move(cpu));
    return *currentCpuForThread;
}

void Runtime::detachThreadCpu(Cpu *cpu, GuestAddr stackTop) {
    // A host thread that ran guest code ends as a guest thread does: its key destructors run first, on it (Unity's
    // Mono registers such a thread with its collector when a callback reaches managed code, and takes it off its list
    // only through a destructor).
    cpu->setSp(stackTop);
    try {
        runKeyDestructors(*this, *cpu);
    } catch (const ExitRequest &request) {
        exitFromOtherThread(request.status);
    }
    cpu->unbindThread();
    // The next thread to take the CPU starts with empty pthread slots.
    std::memset(mem_->ptr<uint8_t>(cpu->tsd()), 0, Cpu::kTsdSlots * 4);
    std::lock_guard guard(attachLock_);
    idleCpus_.emplace_back(cpu, stackTop);
}

std::unordered_map<std::string, DataSymbolRegistry::Entry> &DataSymbolRegistry::all() {
    static std::unordered_map<std::string, Entry> registry;
    return registry;
}

namespace layout {
bool highMemory() {
    static const bool high = [] {
        if (const char *e = getenv("B32_HIGH_MEMORY")) return e[0] && e[0] != '0';
        CFBundleRef bundle = CFBundleGetMainBundle();
        CFTypeRef value = bundle ? CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("B32HighMemory")) : nullptr;
        return value && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)value);
    }();
    return high;
}
}  // namespace layout

Runtime::Runtime(CpuFactory makeCpu)
    : mem_(std::make_unique<GuestMemory>()),
      heap_(std::make_unique<GuestHeap>(*mem_)),
      thunks_(std::make_unique<ThunkTable>(*mem_)),
      makeCpu_(std::move(makeCpu)),
      nextLibraryBase_(layout::libraryBase()) {
    instance = this;
    if (!previousTerminate) previousTerminate = std::set_terminate(terminateOnExitRequest);
    bridge_ = std::make_unique<objc::Bridge>(*this);
    cpu_ = newCpu();
}

std::unique_ptr<Cpu> Runtime::newCpu() {
    auto cpu = makeCpu_(*mem_, [this](Cpu &c, uint32_t imm) { thunks_->dispatch(*this, c, imm); });
    if (cpu) cpu->setTsd(heap_->calloc(1, Cpu::kThreadRecord) + Cpu::kTsdInThread);  // b32-inspect has no CPU
    return cpu;
}

uint32_t Runtime::runThread(uint32_t slot, GuestAddr fn, GuestAddr arg, GuestAddr stackTop, GuestAddr record) {
    if (slot == 0 || slot >= layout::kMaxThreads) fatal("bad guest thread slot %u", slot);
    std::unique_ptr<Cpu> cpu = newCpu();
    if (record) {  // the pthread_t its creator has already
        heap_->free(cpu->tsd() - Cpu::kTsdInThread);
        cpu->setTsd(record + Cpu::kTsdInThread);
    }
    GuestAddr stackBottom = layout::kStackBase + slot * layout::kStackSize;
    if (!mem_->isMapped(stackBottom)) mem_->map(stackBottom, layout::kStackSize);
    cpu->setSp(stackTop ? ((stackTop & ~15u) - 16) : stackBottom + layout::kStackSize - 16);
    currentCpuForThread = cpu.get();
    cpu->bindToCurrentThread();
    void *pool = objc_autoreleasePoolPush();
    uint32_t result = 0;
    try {
        result = uint32_t(cpu->call(fn, {arg}));
    } catch (const ThreadExit &exit) {
        result = exit.value;
    } catch (const ExitRequest &request) {
        exitFromOtherThread(request.status);
    }
    try {
        runKeyDestructors(*this, *cpu);
    } catch (const ExitRequest &request) {
        exitFromOtherThread(request.status);
    }
    objc_autoreleasePoolPop(pool);
    cpu->unbindThread();
    if (!record) heap_->free(cpu->tsd() - Cpu::kTsdInThread);
    currentCpuForThread = nullptr;
    return result;
}

Runtime::~Runtime() {
    // The clock thread writes guest memory, which goes with mem_.
    commClockStop_ = true;
    if (commClock_.joinable()) commClock_.join();
}

// Old binaries reach dyld through two pointers at the start of __dyld: the lazy binding entry point and
// _dyld_func_lookup, each written only where the section has room for it. An empty __dyld shares its address with
// what follows: REALbasic's AlphaPicturePlugin keeps its cached PluginRegisterMethod there, and with
// _dyld_func_lookup's stub in its place the plugin registered nothing (Atomic Combat 2.0).
void Runtime::writeDyldSection(const Image &image) {
    if (!image.dyldSection) return;
    if (image.dyldSectionSize >= 4) mem_->write<uint32_t>(image.dyldSection, thunks_->stubFor("__dyld_lazy_symbol_binding_entry_point"));
    if (image.dyldSectionSize >= 8) mem_->write<uint32_t>(image.dyldSection + 4, thunks_->stubFor("__dyld_func_lookup"));
}
GuestAddr Runtime::dataSymbol(const std::string &symbol) {
    if (auto it = data_.find(symbol); it != data_.end()) return it->second;
    auto &registry = DataSymbolRegistry::all();
    auto entry = registry.find(symbol);
    if (entry == registry.end()) entry = registry.find(baseSymbol(symbol));
    if (entry == registry.end()) return 0;
    GuestAddr addr = heap_->calloc(1, entry->second.size);
    data_.emplace(symbol, addr);
    entry->second.init(*this, addr);
    return addr;
}

GuestAddr Runtime::internString(const std::string &s) {
    if (auto it = strings_.find(s); it != strings_.end()) return it->second;
    GuestAddr addr = heap_->alloc(uint32_t(s.size() + 1));
    mem_->copyIn(addr, s.c_str(), s.size() + 1);
    strings_.emplace(s, addr);
    return addr;
}

namespace {
// Itanium-mangled complete and base constructors and destructors (C1, C2,
// D1, D2): the ones Apple's armv7 C++ ABI has return `this`.
bool isConstructorOrDestructor(const std::string &symbol) {
    if (symbol.rfind("__Z", 0) != 0) return false;
    for (size_t i = 0; i + 2 < symbol.size(); i++) {
        if (symbol[i + 2] != 'E') continue;
        if ((symbol[i] == 'C' || symbol[i] == 'D') && (symbol[i + 1] == '1' || symbol[i + 1] == '2')) return true;
    }
    return false;
}
}  // namespace

// Where the guest ABI has constructors and destructors return `this` (arm),
// apps bind to a shim around the library's that keeps the result
// (arch::thisReturningShim); elsewhere the shim is the target itself.
GuestAddr Runtime::thisReturning(GuestAddr target) {
    std::lock_guard guard(attachLock_);
    if (auto it = thisShims_.find(target); it != thisShims_.end()) return it->second;
    GuestAddr shim = arch::thisReturningShim(*mem_, *heap_, target);
    thisShims_[target] = shim;
    return shim;
}

GuestAddr Runtime::resolve(const std::string &symbol) {
    if (auto it = libraryExports_.find(symbol); it != libraryExports_.end())
        return isConstructorOrDestructor(symbol) ? thisReturning(it->second) : it->second;
    if (GuestAddr data = dataSymbol(symbol)) return data;
    if (GuestAddr objcData = bridge_->resolveDataSymbol(symbol)) return objcData;
    if (auto it = nativeFunctions_.find(symbol); it != nativeFunctions_.end()) return it->second;
    if (GuestAddr code = arch::nativeFunction(*mem_, *heap_, symbol)) return nativeFunctions_[symbol] = code;
    // Object constants (notification names, keys...) the host exports.
    if (!ThunkRegistry::find(symbol))
        if (GuestAddr constant = bridge_->resolveHostConstant(symbol)) return constant;
    return thunks_->stubFor(symbol);
}

GuestAddr Runtime::lateExport(const std::string &symbol) {
    std::lock_guard guard(openLock_);
    if (auto it = libraryExports_.find(symbol); it != libraryExports_.end())
        return isConstructorOrDestructor(symbol) ? thisReturning(it->second) : it->second;
    if (auto it = image_.exports.find(symbol); it != image_.exports.end()) return it->second;
    return 0;
}

// A weak definition's address is the copy that the images share, for dlsym too: LibreOffice throws an exception with the type_info that dlsym gives, and with an
// image's copy no catch matched it.
GuestAddr Runtime::sharedDefinition(const std::string &symbol, GuestAddr found) {
    std::lock_guard guard(openLock_);
    auto it = found ? weakDefinitions_.find(symbol) : weakDefinitions_.end();
    return it == weakDefinitions_.end() ? found : it->second;
}
GuestAddr Runtime::lookUp(const std::string &symbol, bool inApp) { return sharedDefinition(symbol, lookUpOwn(symbol, inApp)); }

GuestAddr Runtime::lookUpOwn(const std::string &symbol, bool inApp) {
    if (auto it = image_.exports.find(symbol); inApp && it != image_.exports.end()) return it->second;
    if (libraryExports_.count(symbol) || dataSymbol(symbol) || ThunkRegistry::find(symbol)) return resolve(symbol);
    if (GuestAddr objcData = bridge_->resolveDataSymbol(symbol)) return objcData;
    return bridge_->resolveHostConstant(symbol);
}

// Set by core/appkit/appkit.mm where the build has it (WebKit's storage set-up): called after a host framework a guest
// image links is loaded.
extern "C" void (*b32HostLibraryLoaded)(const char *path);
void (*b32HostLibraryLoaded)(const char *path) = nullptr;

namespace {
// Loads the host's copy of a framework the guest links, preferring the
// iOSSupport (Mac Catalyst) variant, so its classes and constants exist.
void loadHostLibrary(const std::string &path) {
    for (std::string candidate : {"/System/iOSSupport" + path, path})
        if (dlopen(candidate.c_str(), RTLD_NOW | RTLD_GLOBAL)) {
            if (b32HostLibraryLoaded) b32HostLibraryLoaded(candidate.c_str());
            return;
        }
    log("no host library for %s", path.c_str());
}
}  // namespace

bool Runtime::imagesHaveText(const char *text) const {
    for (size_t i = 0; i < imageCount(); i++)
        for (const Section &section : imageAt(i).sections)
            if (section.type == 2 && section.size &&  // S_CSTRING_LITERALS
                memmem(mem_->ptr<char>(section.addr), section.size, text, std::strlen(text)))
                return true;
    return false;
}

void Runtime::openHostFramework(const std::string &path) {
    static std::mutex lock;
    static std::set<std::string> opened;
    std::lock_guard guard(lock);
    if (opened.insert(path).second) loadHostLibrary(path);
}

std::string Runtime::findGuestLibrary(const std::string &installName, const std::string &loader) const {
    auto readable = [](const std::string &path) { return access(path.c_str(), R_OK) == 0; };
    // A copy of an app that lost its symbolic links (on ADDL6TB: Vertigo's Cg.framework has only Versions/1.0/Cg,
    // Adanaxis only libSDL-1.2.0.11.0.dylib where it links libSDL-1.2.0.dylib) has the file the link pointed at:
    // a framework's one version, or the one file named as the library with more version numbers. dyld would stop
    // on such a copy; here the file is used, and logged.
    auto relinked = [&](const std::string &path) -> std::string {
        size_t slash = path.rfind('/');
        if (slash == std::string::npos) return {};
        std::string dir = path.substr(0, slash), leaf = path.substr(slash + 1), found;
        int count = 0;
        size_t framework = path.rfind("/" + leaf + ".framework/");
        if (framework != std::string::npos) {
            std::string versions = path.substr(0, framework) + "/" + leaf + ".framework/Versions";
            if (DIR *d = opendir(versions.c_str())) {
                while (dirent *e = readdir(d)) {
                    std::string name = e->d_name;
                    if (name == "." || name == ".." || name == "Current") continue;
                    if (readable(versions + "/" + name + "/" + leaf)) found = versions + "/" + name + "/" + leaf, count++;
                }
                closedir(d);
            }
        } else if (leaf.size() > 6 && leaf.compare(leaf.size() - 6, 6, ".dylib") == 0) {
            std::string stem = leaf.substr(0, leaf.size() - 6) + ".";
            if (DIR *d = opendir(dir.c_str())) {
                while (dirent *e = readdir(d)) {
                    std::string name = e->d_name;
                    if (name.size() > stem.size() + 6 && name.compare(0, stem.size(), stem) == 0 &&
                        name.compare(name.size() - 6, 6, ".dylib") == 0)
                        found = dir + "/" + name, count++;
                }
                closedir(d);
            }
        }
        if (count != 1) {
            // A framework's link in the middle of the path, X.framework/Resources for X.framework/Versions/A/Resources
            // (Secret Maryo Chronicles' CEGUI plug-in links its expat through CEGUI.framework/Resources), read through
            // the framework's one version.
            std::string rebuilt;
            size_t from = 0;
            bool changed = false;
            for (size_t at; (at = path.find(".framework/", from)) != std::string::npos;) {
                size_t compStart = at + std::strlen(".framework/"), compEnd = path.find('/', compStart);
                if (compEnd == std::string::npos) break;
                std::string framework = rebuilt + path.substr(from, compStart - from);
                std::string comp = path.substr(compStart, compEnd - compStart);
                rebuilt = framework + comp;
                from = compEnd;
                if (comp == "Versions" || access((framework + comp).c_str(), F_OK) == 0) continue;
                std::string versions = framework + "Versions", only;
                int withComp = 0;
                if (DIR *d = opendir(versions.c_str())) {
                    while (dirent *e = readdir(d)) {
                        std::string name = e->d_name;
                        if (name == "." || name == ".." || name == "Current") continue;
                        if (access((versions + "/" + name + "/" + comp).c_str(), F_OK) == 0) only = name, withComp++;
                    }
                    closedir(d);
                }
                if (withComp != 1) return {};
                rebuilt = versions + "/" + only + "/" + comp;
                changed = true;
            }
            rebuilt += path.substr(from);
            if (!changed || !readable(rebuilt)) return {};
            log("%s is missing (a lost link?): %s used", path.c_str(), rebuilt.c_str());
            return rebuilt;
        }
        log("%s is missing (a lost link?): %s used", path.c_str(), found.c_str());
        return found;
    };
    std::string loaderDir = loader.empty() ? mainDir_ : loader.substr(0, loader.rfind('/'));
    // DYLD_FRAMEWORK_PATH as the guest set it, searched first for a framework, from Name.framework on, as dyld does
    // (an @executable_path name too): Titanium Desktop's starter points it at its runtime folder, which holds
    // Growl.framework (Number Pyramid).
    std::string leaf = installName.substr(installName.rfind('/') + 1);
    if (const char *paths = getenv("DYLD_FRAMEWORK_PATH"))
        if (size_t framework = installName.rfind("/" + leaf + ".framework/"); framework != std::string::npos) {
            std::string rest = installName.substr(framework + 1), list = paths;
            for (size_t start = 0; start <= list.size();) {
                size_t end = list.find(':', start);
                if (end == std::string::npos) end = list.size();
                std::string dir = list.substr(start, end - start);
                if (!dir.empty() && readable(dir + "/" + rest)) return dir + "/" + rest;
                start = end + 1;
            }
        }
    // @loader_path is the folder of the image naming the library; @executable_path the program's.
    if (installName.rfind("@loader_path/", 0) == 0) {
        std::string path = loaderDir + installName.substr(std::strlen("@loader_path"));
        if (readable(path)) return path;
        if (std::string found = relinked(path); !found.empty()) return found;
    }
    if (installName.rfind("@executable_path/", 0) == 0) {
        std::string path = mainDir_ + installName.substr(std::strlen("@executable_path"));
        if (readable(path)) return path;
        if (std::string found = relinked(path); !found.empty()) return found;
    }
    // @rpath, in the run-path folders of the images loading it, innermost first.
    if (installName.rfind("@rpath/", 0) == 0) {
        std::string rest = installName.substr(std::strlen("@rpath/"));
        for (auto level = rpathStack_.rbegin(); level != rpathStack_.rend(); ++level)
            for (const std::string &dir : *level)
                if (readable(dir + "/" + rest)) return dir + "/" + rest;
    }
    // Libraries the app ships itself, beside its executable or in its
    // Frameworks folder: SDL2.framework, or the Swift runtime of Swift apps
    // from before iOS 12.2. A wrapped Mac app's run paths point outside its
    // bundle, so its frameworks are looked for in the guest library folders too.
    for (const char *prefix : {"@rpath/", "@executable_path/", "@loader_path/"}) {
        if (installName.rfind(prefix, 0) != 0) continue;
        std::string rest = installName.substr(std::strlen(prefix));
        for (const std::string &dir : {mainDir_, mainDir_ + "/Frameworks"})
            if (readable(dir + "/" + rest)) return dir + "/" + rest;
        for (const std::string &dir : guestLibraryDirs_)
            if (readable(dir + "/" + rest)) return dir + "/" + rest;
        return {};
    }
    std::string base = installName.substr(installName.rfind('/') + 1);
    // A relative install name is the working folder's, as dyld opens it: Savage XR's game links ./libfmodex.dylib and
    // is started from Contents/Resources, where that file is.
    if (!installName.empty() && installName[0] != '/' && installName[0] != '@' && readable(installName))
        if (char *full = ::realpath(installName.c_str(), nullptr)) {
            std::string found = full;
            std::free(full);
            return found;
        }
    // DYLD_LIBRARY_PATH as the guest set it (setenv goes to this process's environment), searched by the leaf name as
    // dyld does: Titanium Desktop's starter points it at its runtime folder, whose Poco libraries name the build
    // machine's folders (Number Pyramid).
    if (const char *paths = getenv("DYLD_LIBRARY_PATH")) {
        std::string list = paths;
        for (size_t start = 0; start <= list.size();) {
            size_t end = list.find(':', start);
            if (end == std::string::npos) end = list.size();
            std::string dir = list.substr(start, end - start);
            if (!dir.empty() && readable(dir + "/" + base)) return dir + "/" + base;
            start = end + 1;
        }
    }
    // A framework named by where it was installed (Xcode 2's in /Developer/Library/PrivateFrameworks) may
    // come with the app instead: its bundle, from Name.framework on, in a guest library folder.
    if (size_t framework = installName.rfind("/" + base + ".framework/"); framework != std::string::npos) {
        std::string rest = installName.substr(framework + 1);
        for (const auto &dir : guestLibraryDirs_)
            if (readable(dir + "/" + rest)) return dir + "/" + rest;
    }
    // A system library named by an older name that Mac OS X 10.6 kept as a link (its SDK's usr/lib): BZFlag links
    // libcurl.3.dylib, and the guest library folders have libcurl.4.dylib.
    static const std::unordered_map<std::string, std::string> systemLinks = {
        {"libcurl.2.dylib", "libcurl.4.dylib"}, {"libcurl.3.dylib", "libcurl.4.dylib"}};
    if (installName.rfind("/usr/lib/", 0) == 0)
        if (auto link = systemLinks.find(base); link != systemLinks.end()) {
            bool shipped = false;
            for (const auto &dir : guestLibraryDirs_) shipped = shipped || (readable(dir + "/" + base) && !MachOLoader::isStub(dir + "/" + base));
            if (!shipped) base = link->second;
        }
    // libstdc++.6.dylib may be there as its versioned file, libstdc++.6.0.9.dylib.
    std::string stem = base.substr(0, base.rfind(".dylib")) + ".";
    for (const auto &dir : guestLibraryDirs_) {
        std::string exact = dir + "/" + base;
        // A stub library (MH_DYLIB_STUB, an SDK's link-time copy with no code), which dyld does not load, is passed
        // over: BZFlag's copy has stubs of libcurl.3 and libcrypto.0.9.7 in its Frameworks folder.
        if (access(exact.c_str(), R_OK) == 0 && MachOLoader::isStub(exact)) {
            log("%s is a stub library, with no code; passed over", exact.c_str());
            continue;
        }
        if (access(exact.c_str(), R_OK) == 0) return exact;
        if (DIR *d = opendir(dir.c_str())) {
            std::string found;
            while (dirent *e = readdir(d))
                if (std::strncmp(e->d_name, stem.c_str(), stem.size()) == 0) found = dir + "/" + e->d_name;
            closedir(d);
            if (!found.empty()) return found;
        }
    }
    return {};
}

MachOLoader Runtime::makeLoader() {
    MachOLoader loader(*mem_, [this](const std::string &s) { return resolve(s); });
    // dyld binds every weak copy of a name to a loaded library's strong definition of it, where one exists, and
    // otherwise to the first weak copy in load order, the main program's (MachOLoader::load registers its copies
    // first). A program built with GCC's headers defines std::out_of_range's type_info weakly, libc++abi defines it
    // too (weakly in Apple's build, strongly in LLVM's) and throws with the copy it is bound to, and a catch matches
    // by address.
    loader.onWeakDefinition = [this](const std::string &symbol, GuestAddr definition) {
        for (const Image &lib : libraries_)
            if (auto it = lib.exports.find(symbol); it != lib.exports.end() && !lib.weakExports.count(symbol))
                return it->second;
        return weakDefinitions_.emplace(symbol, definition).first->second;
    };
    loader.onDylibs = [this](const std::vector<std::string> &dylibs, const std::vector<std::string> &rpaths, const std::string &path) {
        loadLinkedLibraries(dylibs, rpaths, path);
    };
    loader.resolveFrom = [this](const std::string &symbol, const std::string &dylib, const std::string &loaderPath) -> GuestAddr {
        std::string path = findGuestLibrary(dylib, loaderPath);
        if (path.empty()) return 0;
        auto lib = librariesByPath_.find(path);
        if (lib == librariesByPath_.end()) return 0;
        const auto &exports = libraries_[lib->second].exports;
        auto it = exports.find(symbol);
        if (it == exports.end()) return 0;
        // A weak definition is bound where every copy of it is (onWeakDefinition): libstdc++ throws std::out_of_range
        // with the type_info it imports from Apple's libc++abi, which defines it weakly, as the program does.
        if (libraries_[lib->second].weakExports.count(symbol))
            if (auto shared = weakDefinitions_.find(symbol); shared != weakDefinitions_.end()) return shared->second;
        return isConstructorOrDestructor(symbol) ? thisReturning(it->second) : it->second;
    };
    // An import that got a stub nothing stands behind is remembered, for the image that defines it.
    loader.onImport = [this](const std::string &symbol, GuestAddr target, GuestAddr where, int64_t addend, bool jump) {
        bool stub = target >= layout::kStubBase && target - layout::kStubBase < layout::kStubRegionSize;
        if (stub && !ThunkRegistry::find(symbol)) pendingImports_[symbol].push_back({where, addend, jump});
    };
    loader.unserved = [](const std::string &symbol, GuestAddr target) {
        return target >= layout::kStubBase && target - layout::kStubBase < layout::kStubRegionSize && !ThunkRegistry::find(symbol);
    };
    return loader;
}

void Runtime::bindPendingImports(const std::unordered_map<std::string, GuestAddr> &exports) {
    if (pendingImports_.empty()) return;
    for (const auto &[symbol, address] : exports) {
        auto pending = pendingImports_.find(symbol);
        if (pending == pendingImports_.end()) continue;
        GuestAddr target = isConstructorOrDestructor(symbol) ? thisReturning(address) : address;
        for (const PendingImport &import : pending->second) {
            constexpr uint32_t kJumpTableEntry = 5;  // jmp rel32
            if (import.jump) mem_->write<uint32_t>(import.where + 1, target - (import.where + kJumpTableEntry));
            else mem_->write<uint32_t>(import.where, uint32_t(target + import.addend));
        }
        pendingImports_.erase(pending);
    }
}

// Before an image is bound: host frameworks are loaded so their classes and
// constants exist, and guest builds of libraries are loaded (dependencies
// first) so the image binds to them.
void Runtime::loadLinkedLibraries(const std::vector<std::string> &dylibs, const std::vector<std::string> &rpaths, const std::string &loader) {
    // This image's run paths, resolved, for it and the libraries it loads.
    std::string loaderDir = loader.substr(0, loader.rfind('/'));
    std::vector<std::string> resolved;
    for (const std::string &rpath : rpaths) {
        if (rpath.rfind("@loader_path", 0) == 0) resolved.push_back(loaderDir + rpath.substr(std::strlen("@loader_path")));
        else if (rpath.rfind("@executable_path", 0) == 0) resolved.push_back(mainDir_ + rpath.substr(std::strlen("@executable_path")));
        else resolved.push_back(rpath);
    }
    rpathStack_.push_back(std::move(resolved));
    struct Pop {
        std::vector<std::vector<std::string>> &stack;
        ~Pop() { stack.pop_back(); }
    } pop{rpathStack_};
    for (const auto &d : dylibs) {
        if (d.rfind("/System/Library/Frameworks/", 0) == 0) {
            // A system framework whose i386 build is in a guest library folder (Name.framework/... there) runs as
            // guest code instead: High Sierra's GLUT, which also has GLE's tubes and the sphere-map calls that
            // core/appkit/glut.mm leaves out (it has the rest of the API, with freeglut's shapes and fonts). Its exports
            // come before the thunks (resolve).
            std::string base = d.substr(d.rfind('/') + 1), copy;
            if (size_t framework = d.rfind("/" + base + ".framework/"); framework != std::string::npos)
                for (const auto &dir : guestLibraryDirs_)
                    if (access((dir + "/" + d.substr(framework + 1)).c_str(), R_OK) == 0) {
                        copy = dir + "/" + d.substr(framework + 1);
                        break;
                    }
            // Only for a program that names one of the framework's calls Bridge32 has no thunk for (its symbols begin
            // with the framework's name in small letters: _glut...), so no program met so far uses it. International
            // Snooker 2012, which glut.mm was written for, stopped under High Sierra's GLUT ("redisplay needed for
            // window 1, but no display callback": the window is drawn before glutMainLoop here).
            // A framework macOS no longer has at all, Python 2.5 (Blender 2.49's player, Dead Cyborg), runs from its
            // guest copy whatever the program calls.
            if (!copy.empty() && !dlopen(d.c_str(), RTLD_LAZY | RTLD_GLOBAL)) {
                if (librariesSeen_.count(d)) continue;
                librariesSeen_[d] = true;
                if (!librariesByPath_.count(copy)) {
                    log("%s: not on this Mac, so the guest's build, %s", d.c_str(), copy.c_str());
                    loadGuestLibrary(copy);
                }
                continue;
            }
            if (!copy.empty()) {
                std::string prefix = "_" + base;
                for (char &ch : prefix) ch = char(std::tolower((unsigned char)ch));
                bool wanted = false;
                if (int fd = open(loader.c_str(), O_RDONLY); fd >= 0) {
                    struct stat st {};
                    if (fstat(fd, &st) == 0 && st.st_size > 0) {
                        void *map = mmap(nullptr, size_t(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0);
                        if (map != MAP_FAILED) {
                            std::string_view bytes(static_cast<const char *>(map), size_t(st.st_size));
                            for (size_t at = bytes.find(prefix); at != std::string_view::npos && !wanted;
                                 at = bytes.find(prefix, at + 1)) {
                                size_t end = at + 1;
                                while (end < bytes.size() && std::isalnum((unsigned char)bytes[end])) end++;
                                if (end < bytes.size() && bytes[end] == 0 && at > 0 && bytes[at - 1] == 0 &&
                                    !ThunkRegistry::find(std::string(bytes.substr(at, end - at)))) {
                                    wanted = true;
                                    log("%s: %s has no thunk, so the guest's build is used",
                                        d.c_str(), std::string(bytes.substr(at, end - at)).c_str());
                                }
                            }
                            munmap(map, size_t(st.st_size));
                        }
                    }
                    close(fd);
                }
                if (!wanted) copy.clear();
            }
            if (copy.empty()) {
                loadHostLibrary(d);
                continue;
            }
            if (librariesSeen_.count(d)) continue;
            librariesSeen_[d] = true;
            if (!librariesByPath_.count(copy)) {
                log("%s: the guest's build, %s", d.c_str(), copy.c_str());
                loadHostLibrary(d);  // its classes' host side, as for any framework the guest links
                skipGlutDefaultDisplay(loadGuestLibrary(copy));
            }
            continue;
        }
        // libSystem is the host's, but a guest build of its unwinder, where one is in the guest library
        // folders, stands in for that part of it, so a guest libc++abi throws C++ exceptions through it.
        if (d == "/usr/lib/libSystem.B.dylib" && !librariesSeen_.count("/usr/lib/system/libunwind.dylib")) {
            librariesSeen_["/usr/lib/system/libunwind.dylib"] = true;
            std::string unwinder = findGuestLibrary("/usr/lib/system/libunwind.dylib", loader);
            if (!unwinder.empty() && !librariesByPath_.count(unwinder)) loadGuestLibrary(unwinder);
        }
        if (librariesSeen_.count(d)) continue;
        librariesSeen_[d] = true;
        std::string path = findGuestLibrary(d, loader);
        // A system framework named by the folder it was built in, found nowhere else, is the system's, as dyld's
        // fallback framework path gives it: Titanium Desktop links its build machine's WebKit and JavaScriptCore.
        if (path.empty()) {
            std::string base = d.substr(d.rfind('/') + 1);
            size_t framework = d.rfind("/" + base + ".framework/");
            if (framework != std::string::npos) {
                std::string system = "/System/Library/Frameworks/" + d.substr(framework + 1);
                if (dlopen(system.c_str(), RTLD_NOLOAD | RTLD_LAZY) || access(("/System/Library/Frameworks/" + base + ".framework").c_str(), F_OK) == 0) {
                    log("%s: the system's %s.framework", d.c_str(), base.c_str());
                    loadHostLibrary(system);
                }
            }
            continue;
        }
        if (librariesByPath_.count(path)) continue;
        if (long copy = copyOfLoadedLibrary(path); copy >= 0) {
            librariesByPath_[path] = size_t(copy);
            continue;
        }
        loadGuestLibrary(path);
    }
}

// A framework whose links were turned into copies of the files they point to (Choice Chamber's Adobe AIR, as Steam's
// depot gives it: Adobe AIR.framework/Adobe AIR beside Versions/1.0/Adobe AIR) would have its code loaded twice,
// two runtimes side by side, where the links made it one. A file of the same name and size as a loaded library,
// with the same bytes, is taken for that library.
long Runtime::copyOfLoadedLibrary(const std::string &path) const {
    struct stat st;
    if (stat(path.c_str(), &st) != 0) return -1;
    std::string name = path.substr(path.rfind('/') + 1);
    for (const auto &[loaded, index] : librariesByPath_) {
        if (loaded.substr(loaded.rfind('/') + 1) != name) continue;
        struct stat other;
        if (stat(loaded.c_str(), &other) != 0 || other.st_size != st.st_size) continue;
        FILE *a = fopen(path.c_str(), "rb"), *b = fopen(loaded.c_str(), "rb");
        bool same = a && b;
        static char bufA[1 << 16], bufB[1 << 16];
        while (same) {
            size_t n = fread(bufA, 1, sizeof bufA, a), m = fread(bufB, 1, sizeof bufB, b);
            if (n != m || std::memcmp(bufA, bufB, n) != 0) same = false;
            if (n == 0) break;
        }
        if (a) fclose(a);
        if (b) fclose(b);
        if (same) {
            log("%s is a copy of %s; not loaded again", path.c_str(), loaded.c_str());
            return long(index);
        }
    }
    return -1;
}

size_t Runtime::loadGuestLibrary(const std::string &path) {
    // Each library gets its window before it loads, since its own
    // dependencies load (and take the next windows) part way through. A
    // window fits the library, in whole megabytes.
    // A split-segment library (Mac OS X 10.4's, Xcode 2's frameworks) was linked at its place in the shared
    // region, its writable segments 256 MB above the rest: far more than a window. It goes where it was
    // linked, as the shared region put it. The region is the heap's range, so the first such library takes
    // the whole of it from the heap, before anything is allocated in the gaps between libraries.
    bool splitSegments = false;
    std::vector<MachOLoader::Segment> segments = MachOLoader::segments(path, &splitSegments);
    GuestAddr base = 0;
    if (splitSegments && !segments.empty()) {
        if (!sharedRegionReserved_ && !heap_->allocAt(layout::kSharedRegionBase, layout::kSharedRegionSize))
            fatal("%s: the shared region's addresses are already in use", path.c_str());
        sharedRegionReserved_ = true;
        for (const auto &seg : segments)
            if (seg.addr < layout::kSharedRegionBase || uint64_t(seg.addr) + seg.size > uint64_t(layout::kSharedRegionBase) + layout::kSharedRegionSize)
                fatal("%s: its segment at 0x%08x is outside the shared region", path.c_str(), seg.addr);
        base = segments.front().addr;
    } else {
        uint32_t window = (MachOLoader::span(path) + layout::kLibraryAlignment - 1) & ~(layout::kLibraryAlignment - 1);
        window = std::max(window, layout::kLibraryAlignment);
        if (nextLibraryBase_ + window <= layout::heapBase()) {
            base = nextLibraryBase_;
            nextLibraryBase_ += window;
        } else {
            // A program with more than 256 MB of libraries (Aiseesoft's players, PixelConduit): the rest go among the
            // heap's blocks.
            base = heap_->alloc(window, layout::kLibraryAlignment);
            if (!base) fatal("guest libraries have used up their address space");
        }
    }
    Image lib = makeLoader().load(path, base);
    for (const auto &[name, addr] : lib.exports) libraryExports_.emplace(name, addr);
    bindPendingImports(lib.exports);
    // A library opened after the program, built for a flat namespace, may import the program's own data: a function
    // is found at its first call (lateExport), but a pointer to data is bound only here. GameMaker's runner opens
    // libYoYoGamepad.dylib, which reads GMGamePad::ms_ppGamePads, a common symbol of the runner (WizardWizard).
    if (!image_.exports.empty()) bindPendingImports(image_.exports);
    writeDyldSection(lib);
    // Its ObjC classes, categories and selectors (SDL2's app delegate...).
    bridge_->setupImage(lib);
    log("loaded guest library %s at 0x%08x", path.c_str(), lib.slide);
#if !defined(B32_GUEST_PPC)
    // OpenSSL 0.9.7 and 0.9.8: CRYPTO_lock and CRYPTO_thread_id jump to Bridge32's (core/thunks/libcrypto.cpp), so the
    // library's locks are real ones even where the program sets no callbacks (Final Fury).
    if (std::string_view(path).substr(path.rfind('/') + 1).rfind("libcrypto.0.9.", 0) == 0) {
        for (const char *name : {"_CRYPTO_lock", "_CRYPTO_thread_id"}) {
            auto fn = lib.exports.find(name);
            if (fn == lib.exports.end() || !mem_->isMapped(fn->second + 6)) continue;
            GuestAddr stub = thunks_->stubFor(std::string("___b32") + name);
            uint8_t code[7] = {0xB8, 0, 0, 0, 0, 0xFF, 0xE0};  // mov eax, stub; jmp eax
            std::memcpy(code + 1, &stub, 4);
            mem_->copyIn(fn->second, code, sizeof code);
        }
        log("OpenSSL: %s locks through Bridge32's mutexes", path.c_str());
    }
#endif
    libraries_.push_back(std::move(lib));
    librariesByPath_[path] = libraries_.size() - 1;
    return libraries_.size() - 1;
}

// GLUT's stand-in display callback, until the program sets its own, stops the program ("redisplay needed for window 1,
// but no display callback"). The window is drawn during glutCreateWindow here, before the program has called
// glutDisplayFunc (Crack Attack, Snood 4), where a Mac draws it from the main loop: that early drawing is skipped.
void Runtime::skipGlutDefaultDisplay(size_t index) {
    if (auto stand = libraries_[index].locals.find("___glutDefaultDisplay"); stand != libraries_[index].locals.end()) {
        mem_->write<uint8_t>(stand->second, 0xC3);  // ret
        log("GLUT: __glutDefaultDisplay at 0x%08x returns at once", stand->second);
    }
}

// The i386 build of a system framework in a guest library folder (Name.framework/... there), or "".
std::string Runtime::guestFrameworkBuild(const std::string &systemPath) const {
    if (systemPath.rfind("/System/Library/Frameworks/", 0) != 0) return "";
    std::string base = systemPath.substr(systemPath.rfind('/') + 1);
    size_t framework = systemPath.rfind("/" + base + ".framework/");
    if (framework == std::string::npos) return "";
    for (const auto &dir : guestLibraryDirs_) {
        std::string copy = dir + "/" + systemPath.substr(framework + 1);
        if (access(copy.c_str(), R_OK) == 0) return copy;
    }
    return "";
}

// dlopen of a system framework whose i386 build is in a guest library folder: that build, as guest code, with its
// classes' host side, as loadLinkedLibraries loads one a program links. A program that opens GLUT at run time asks for
// its calls by name (PyOpenGL: Gridlock's glutSolidCube), most of which have no thunk.
uint32_t Runtime::openGuestFramework(const std::string &systemPath, Cpu &cpu) {
    std::string copy = guestFrameworkBuild(systemPath);
    if (copy.empty()) return 0;
    bool fresh = false;
    {
        std::lock_guard guard(openLock_);
        char resolved[PATH_MAX];
        fresh = !librariesByPath_.count(realpath(copy.c_str(), resolved) ? std::string(resolved) : copy) &&
                !librariesByPath_.count(copy);
        if (fresh) loadHostLibrary(systemPath);
    }
    size_t before = libraries_.size();
    uint32_t handle = openLibrary(copy, cpu);
    if (handle && fresh && handle - 1 >= before) {
        std::lock_guard guard(openLock_);
        skipGlutDefaultDisplay(handle - 1);
    }
    log("dlopen(%s): the guest's build, %s", systemPath.c_str(), copy.c_str());
    return handle;
}

uint32_t Runtime::openLibrary(const std::string &requested, Cpu &cpu) {
    std::lock_guard guard(openLock_);
    // As given, then relative to the app's folder (where its libraries ship).
    std::string base = requested.substr(requested.rfind('/') + 1);
    std::string path;
    // Also the bundle's Frameworks folder beside MacOS, with the path as given (wormed's GameMaker runner opens
    // "mac_modules/GMX_mod_stdmain.dylib", which ships in Contents/Frameworks/mac_modules).
    // A file only: a framework's folder (SBCL's xiotank opens one by its folder) stands for the binary of its name
    // inside it, and any other folder is passed over (read as an empty file, it stopped the loader).
    // A framework whose links were lost in copying (xiotank's, on the drive: Versions/A alone) is opened through
    // Versions/A or Versions/Current, where the link pointed.
    auto file = [](std::string candidate) -> std::string {
        struct stat st;
        if (candidate.empty()) return "";
        if (stat(candidate.c_str(), &st) != 0) {
            size_t at = candidate.find(".framework/");
            if (at == std::string::npos) at = candidate.find(".Framework/");
            if (at == std::string::npos || candidate.find("/Versions/", at) != std::string::npos) return "";
            at += 11;
            bool found = false;
            for (const char *version : {"Versions/A/", "Versions/Current/"}) {
                std::string inside = candidate.substr(0, at) + version + candidate.substr(at);
                if (stat(inside.c_str(), &st) == 0) {
                    candidate = inside;
                    found = true;
                    break;
                }
            }
            if (!found) return "";
        }
        if (S_ISDIR(st.st_mode)) {
            while (!candidate.empty() && candidate.back() == '/') candidate.pop_back();
            std::string name = candidate.substr(candidate.rfind('/') + 1);
            if (name.size() <= 10 || name.compare(name.size() - 10, 10, ".framework") != 0) return "";
            candidate += "/" + name.substr(0, name.size() - 10);
            if (stat(candidate.c_str(), &st) != 0) return "";
        }
        return S_ISREG(st.st_mode) && access(candidate.c_str(), R_OK) == 0 ? candidate : "";
    };
    for (const std::string &candidate : {requested, mainDir_ + "/" + requested, mainDir_ + "/" + base,
                                         mainDir_ + "/Frameworks/" + base, mainDir_ + "/../Frameworks/" + requested,
                                         mainDir_ + "/../Frameworks/" + base})
        if (std::string found = file(candidate); !found.empty()) {
            path = found;
            break;
        }
    if (path.empty()) path = findGuestLibrary(requested);
    if (path.empty()) return 0;
    // Only a Mach-O file (thin or fat) is loaded; anything else is not found, as dlopen and NSAddImage say.
    {
        uint32_t magic = 0;
        FILE *f = std::fopen(path.c_str(), "rb");
        size_t got = f ? std::fread(&magic, 4, 1, f) : 0;
        if (f) std::fclose(f);
        if (got != 1 || (magic != 0xfeedface && magic != 0xcefaedfe && magic != 0xbebafeca && magic != 0xcafebabe)) {
            log("openLibrary(%s): %s is not a Mach-O file", requested.c_str(), path.c_str());
            return 0;
        }
    }
    // A fat library with no slice for the guest is not opened, and dlopen fails, as with dyld: World of Goo's 2019
    // Steam build opens Steam's libraries, which today are 64-bit only.
    if (!MachOLoader::hasGuestSlice(path)) {
        log("openLibrary(%s): %s has no code for this guest; not opened, as with dyld", requested.c_str(), path.c_str());
        return 0;
    }
    char resolved[PATH_MAX];
    if (realpath(path.c_str(), resolved)) path = resolved;
    if (auto it = librariesByPath_.find(path); it != librariesByPath_.end()) return uint32_t(it->second + 1);
    if (long copy = copyOfLoadedLibrary(path); copy >= 0) {
        librariesByPath_[path] = size_t(copy);
        return uint32_t(copy + 1);
    }

    // dyld fails to open an image when a library it links beside itself is missing ("Library not loaded"), and the
    // program goes on without it: Unity raises DllNotFoundException for a plug-in. A Steam copy of A Valley Without
    // Wind 2 lacks the libsteam_api.dylib its AVWWST.bundle links by @loader_path, and loaded anyway the plug-in
    // stopped on SteamAPI_Init.
    {
        std::string dir = path.substr(0, path.rfind('/'));
        for (const std::string &d : MachOLoader::requiredDylibs(path)) {
            std::string near;
            if (d.rfind("@loader_path/", 0) == 0) near = dir + d.substr(12);
            else if (d.rfind("@executable_path/", 0) == 0) near = mainDir_ + d.substr(16);
            else continue;
            if (access(near.c_str(), R_OK) == 0 || !findGuestLibrary(d, path).empty()) continue;
            log("openLibrary(%s): %s links %s, which isn't there; not opened, as with dyld", requested.c_str(),
                path.c_str(), d.c_str());
            return 0;
        }
    }

    size_t first = libraries_.size();
    size_t index = loadGuestLibrary(path);
    // Their classes' +load first, then their initializers: dependencies loaded first and come
    // before it, and are initialized in that order, as dyld does.
    bridge_->runLoadMethods(cpu);
    for (size_t i = first; i < libraries_.size(); i++) {
        std::vector<GuestAddr> inits = libraries_[i].initializers;
        for (GuestAddr init : inits) cpu.call(init, {});
    }
    return uint32_t(index + 1);
}

GuestAddr Runtime::lookUpNext(GuestAddr caller, const std::string &symbol) {
    {
        std::lock_guard guard(openLock_);
        auto leaf = [](const std::string &path) { return path.substr(path.rfind('/') + 1); };
        const Image *from = nullptr;
        for (const Image &library : libraries_)
            if (library.contains(caller)) from = &library;
        if (from) {
            for (const std::string &linked : from->dylibs)
                for (const Image &library : libraries_) {
                    if (&library == from || leaf(library.path) != leaf(linked)) continue;
                    if (auto it = library.exports.find(symbol); it != library.exports.end()) return it->second;
                }
            if (ThunkRegistry::find(symbol)) return thunks_->stubFor(symbol);
        }
    }
    return lookUp(symbol, true);
}

GuestAddr Runtime::librarySymbol(uint32_t handle, const std::string &symbol) {
    std::lock_guard guard(openLock_);
    if (handle == 0 || handle > libraries_.size()) return 0;
    const auto &exports = libraries_[handle - 1].exports;
    auto it = exports.find(symbol);
    return it == exports.end() ? 0 : sharedDefinition(symbol, it->second);
}

#if defined(B32_GUEST_PPC)
namespace {
// A file's 'cfrg' members, read from the wrapped copy's plain-file copy of its resource fork (B32Guest/Forks beside
// MacOS; for the program run from its link in the wrapper's Contents/MacOS, still B32Guest's) or from the fork itself.
std::vector<PefLoader::Member> cfrgMembers(const std::string &file) {
    std::string dir = file.substr(0, file.rfind('/')), leaf = file.substr(file.rfind('/') + 1);
    std::string forks = dir.substr(0, dir.rfind('/')) + "/Forks/" + dir.substr(dir.rfind('/') + 1) + "/" + leaf;
    static const std::string macos = "/Contents/MacOS";
    if (dir.size() > macos.size() && dir.compare(dir.size() - macos.size(), macos.size(), macos) == 0)
        forks = dir.substr(0, dir.size() - 6) + "/B32Guest/Forks/MacOS/" + leaf;
    for (const std::string &fork : {forks, file + "/..namedfork/rsrc"}) {
        std::vector<PefLoader::Member> members = PefLoader::fragmentMembers(fork);
        if (!members.empty()) return members;
    }
    return {};
}
// A file holding PowerPC code: a PEF container at its start, or one its 'cfrg' places in its data fork after
// something else (a Director projector's fragments follow the projector's own header: Sveerz).
bool holdsPef(const std::string &file) { return PefLoader::isPef(file) || !cfrgMembers(file).empty(); }
}  // namespace
#endif

void Runtime::load(const std::string &path) {
    mainDir_ = path.substr(0, path.rfind('/'));
#if defined(B32_GUEST_PPC)
    if (PefLoader::isPef(path)) {
        loadPef(path);
        return;
    }
    // Else the application member of its 'cfrg' (usage 1), where the data fork holds it.
    for (const PefLoader::Member &member : cfrgMembers(path)) {
        if (member.usage != 1) continue;
        log("the program's fragment \"%s\" at %u in its data fork, %u bytes", member.name.c_str(), member.offset, member.length);
        loadPef(path, member.offset, member.length);
        return;
    }
#endif
    image_ = makeLoader().load(path);
    bindPendingImports(image_.exports);  // a library may call back into the program that loaded it
    writeDyldSection(image_);
    bridge_->setupImage(image_);
#if defined(B32_GUEST_I386)
    // Steam's executable protection (CEG): a stub in the program's own __LINKEDIT, mapped executable there (an
    // ordinary __LINKEDIT is read-only), which reads dyld's Mach-O header where 10.4 to 10.6 loaded it, 0x8fe00000, walks its load commands to
    // the symbol table and takes _dyld_func_lookup from it (Telltale's Steam episodes). A page there stands in for
    // dyld: a header, __TEXT and __LINKEDIT, and a symbol table whose _dyld_func_lookup is Bridge32's.
    if (image_.executableLinkedit) {
        constexpr GuestAddr kDyld = 0x8fe00000;
        mem_->map(kDyld, GuestMemory::kPageSize);
        GuestAddr at = kDyld;
        auto put = [&](uint32_t v) { mem_->write<uint32_t>(at, v); at += 4; };
        auto name16 = [&](const char *n) {
            char buf[16] = {};
            std::strncpy(buf, n, 16);
            std::memcpy(mem_->ptr<char>(at), buf, 16);
            at += 16;
        };
        const char *names[] = {"__dyld_func_lookup", "_dyld_func_lookup"};
        constexpr uint32_t kLinkedit = 0x1000, nsyms = 2;
        uint32_t strsize = 1;
        for (const char *n : names) strsize += uint32_t(std::strlen(n)) + 1;
        put(0xfeedface); put(7); put(3); put(7);  // MH_MAGIC, CPU_TYPE_I386, CPU_SUBTYPE_I386_ALL, MH_DYLINKER
        put(3); put(56 + 56 + 24); put(0);        // three load commands
        put(1); put(56); name16("__TEXT"); put(kDyld); put(kLinkedit); put(0); put(kLinkedit); put(5); put(5); put(0); put(0);
        put(1); put(56); name16("__LINKEDIT"); put(kDyld + kLinkedit); put(0x1000); put(kLinkedit); put(0x1000);
        put(1); put(1); put(0); put(0);
        put(2); put(24); put(kLinkedit); put(nsyms); put(kLinkedit + nsyms * 12); put(strsize);  // LC_SYMTAB
        GuestAddr sym = kDyld + kLinkedit, str = sym + nsyms * 12;
        uint32_t strx = 1;
        GuestAddr lookup = thunks_->stubFor("__dyld_func_lookup");
        for (const char *n : names) {
            mem_->write<uint32_t>(sym, strx);
            mem_->write<uint8_t>(sym + 4, 0x0f);  // N_SECT | N_EXT
            mem_->write<uint8_t>(sym + 5, 1);
            mem_->write<uint16_t>(sym + 6, 0);
            mem_->write<uint32_t>(sym + 8, lookup);
            std::memcpy(mem_->ptr<char>(str + strx), n, std::strlen(n) + 1);
            strx += uint32_t(std::strlen(n)) + 1;
            sym += 12;
        }
        log("__LINKEDIT is executable (Steam's CEG): a stand-in dyld at 0x%08x", kDyld);
        for (const auto &[segment, name] : {std::pair{"__DATA", "__la_symbol_ptr"}, {"__DATA", "__nl_symbol_ptr"},
                                            {"__DATA", "__dyld"}, {"__IMPORT", "__pointers"}, {"__IMPORT", "__jump_table"}})
            if (const Section *kept = image_.section(segment, name); kept && kept->size) {
                const uint8_t *from = mem_->ptr<uint8_t>(kept->addr);
                cegKept_.push_back({kept->addr, std::vector<uint8_t>(from, from + kept->size)});
            }
    }
#endif
    // A Mach-O program in a bundle had Resources/<program>.rsrc opened for it at launch too (Key Caps' pictures).
    openProgramResources(*this, path);
#if defined(B32_GUEST_PPC)
    // GCC's Objective-C for PowerPC (10.4 and later) sends messages with `bla 0xfffeff00`: objc_msgSend at a
    // fixed address in the runtime's own page, near the top of the address space. A jump there reaches ours.
    //     lis r11, target@h;  ori r11, r11, target@l;  mtctr r11;  bctr
    constexpr GuestAddr kRuntimePageMsgSend = 0xfffeff00;
    mem_->map(kRuntimePageMsgSend & ~(GuestMemory::kPageSize - 1), GuestMemory::kPageSize);
    GuestAddr msgSend = resolve("_objc_msgSend");
    const uint32_t jump[4] = {0x3D600000u | (msgSend >> 16), 0x616B0000u | (msgSend & 0xFFFF), 0x7D6903A6, 0x4E800420};
    for (uint32_t i = 0; i < 4; i++) mem_->write<uint32_t>(kRuntimePageMsgSend + i * 4, jump[i]);
#endif
#if defined(B32_GUEST_MAC)
    // An executable built for the garbage collector (image info flags: 2 supports it, 4 requires it) ran
    // with it: see Bridge::setCollecting.
    const Section *info = image_.section("__OBJC", "__image_info");
    if (!info) info = image_.section("__DATA", "__objc_imageinfo");
    if (info && info->size >= 8 && (mem_->read<uint32_t>(info->addr + 4) & 6)) {
        log("%s was built for garbage collection; nothing it uses is freed", image_.path.c_str());
        bridge_->setCollecting(true);
    }
#endif
}

// The program's resource files, opened by the AppKit shell's Resource Manager (carbon_files.mm); without it, none.
__attribute__((weak)) void openProgramResources(Runtime &, const std::string &) {}

#if defined(B32_GUEST_PPC)
// An FSSpec for a file, as the AppKit shell's File Manager makes them (carbon_files.mm); without the shell, zeros.
__attribute__((weak)) void pefFileSpec(Runtime &, Cpu &, GuestAddr, const std::string &) {}

// A thunk as a CFM import: a transition vector { the thunk's stub, no TOC }.
GuestAddr Runtime::thunkVector(const std::string &symbol) {
    std::lock_guard guard(openLock_);
    if (auto it = thunkVectors_.find(symbol); it != thunkVectors_.end()) return it->second;
    // Code only: a function Bridge32 lacks gets its stub (which reports it when called), never resolve()'s guess at a
    // host constant of that name.
    GuestAddr code;
    if (auto it = nativeFunctions_.find(symbol); it != nativeFunctions_.end()) code = it->second;
    else if (GuestAddr native = arch::nativeFunction(*mem_, *heap_, symbol)) code = nativeFunctions_[symbol] = native;
    else code = thunks_->stubFor(symbol);
    GuestAddr vector = heap_->calloc(1, 8);
    mem_->write<uint32_t>(vector, code);
    return thunkVectors_[symbol] = vector;
}

PefLoader Runtime::makePefLoader() {
    return PefLoader(*mem_, *heap_, [this](const std::string &library, const std::string &symbol, int symbolClass, bool weak) -> GuestAddr {
        // A library that comes with the program (Zoombinis Mountain Rescue's Miles and Bink Carbon Libraries) is
        // loaded as guest code; anything else (CarbonLib, InterfaceLib...) is Bridge32's own.
        if (const PefFragment *fragment = pefLibrary(library)) {
            if (auto it = fragment->exports.find(symbol); it != fragment->exports.end()) return it->second;
            if (!weak) log("%s doesn't export %s", library.c_str(), symbol.c_str());
            return 0;
        }
        std::string name = "_" + symbol;
        // Mac OS X has no InputSprocket, and a weak import of a missing library is null. A program tests that before a call
        // (MacMAME), so a stub would pass its test. Weak imports of CarbonLib keep their stubs: a Mac has those calls,
        // and MacMAME calls ClockGetTime with no test.
        if (weak && library == "InputSprocketLib") return 0;
        if (symbolClass == 1) return resolve(name);  // data
        if (symbolClass == 0) return resolve(name);  // a code address itself
        return thunkVector(name);
    });
}

// A fragment the program imports by name: a PEF file of that name in the program's folder, a GetDiskFragment
// fragment's folder or a guest library folder, loaded (its own imports first) the first time; null for a system library.
const PefFragment *Runtime::pefLibrary(const std::string &name) {
    if (auto it = pefLibraries_.find(name); it != pefLibraries_.end()) return &it->second;
    if (pefNotFound_.count(name)) return nullptr;
    std::vector<std::string> dirs = {mainDir_};
    dirs.insert(dirs.end(), pefFolders_.begin(), pefFolders_.end());
    dirs.insert(dirs.end(), guestLibraryDirs_.begin(), guestLibraryDirs_.end());
    // A fragment already on its way in (its own imports name it) is left alone here.
    static thread_local std::vector<std::string> loading;
    if (std::find(loading.begin(), loading.end(), name) != loading.end()) return nullptr;
    // By file name first; else by a library member of that name in a file's 'cfrg' resource, read from the file's
    // resource fork or the wrapped copy's plain-file copy of it (B32Guest/Forks, beside MacOS), loaded from where in
    // the data fork the member says (never an application member: a program isn't its own library). The program's
    // own file is searched too: it may carry a library beside itself (Bubble Trouble's RezLib is the second member
    // of its 'cfrg', at 657504 in its data fork).
    struct Found {
        std::string file;
        uint32_t offset = 0, length = 0;
    };
    auto byFragmentName = [&](const std::string &dir) -> Found {
        Found found;
        DIR *d = opendir(dir.c_str());
        if (!d) return found;
        while (dirent *e = readdir(d)) {
            std::string file = dir + "/" + e->d_name;
            if (e->d_name[0] == '.' || !holdsPef(file)) continue;
            for (const PefLoader::Member &member : cfrgMembers(file))
                if (member.name == name && member.usage != 1 && found.file.empty()) found = {file, member.offset, member.length};
        }
        closedir(d);
        return found;
    };
    for (const std::string &dir : dirs) {
        Found found{dir + "/" + name};
        if (access(found.file.c_str(), R_OK) != 0 || !PefLoader::isPef(found.file)) found = byFragmentName(dir);
        if (found.file.empty()) continue;
        std::string file = found.file;
        loading.push_back(name);
        PefFragment fragment = makePefLoader().load(file, found.offset, found.length);
        loading.pop_back();
        for (const auto &range : fragment.code) PowerCpu::addCfmCode(range.addr, range.size);
        if (fragment.init) pefInits_.push_back({fragment.init, file});
        return &(pefLibraries_[name] = std::move(fragment));
    }
    pefNotFound_.insert(name);
    return nullptr;
}

uint32_t Runtime::cfmConnect(Cpu &cpu, const std::string &name) {
    // System libraries a program may ask for by name, which Bridge32's own functions stand in for.
    static const char *const kSystem[] = {"CarbonLib", "InterfaceLib", "SoundLib", "QuickTimeLib", "MathLib", "StdCLib",
                                          "ObjectSupportLib", "AppearanceLib", "DriverServicesLib", "NameRegistryLib",
                                          "ControlStripLib", "Apple;Carbon;Multimedia", "Apple;Carbon;Core", "QuickTimeMusicLib"};
    bool known = pefLibrary(name) != nullptr;
    runPendingPefInits(cpu);
    for (const char *system : kSystem) known = known || name == system;
    if (!known) return 0;
    std::lock_guard guard(openLock_);
    for (size_t i = 0; i < cfmConnections_.size(); i++)
        if (cfmConnections_[i] == name) return uint32_t(i + 1);
    cfmConnections_.push_back(name);
    return uint32_t(cfmConnections_.size());
}

void Runtime::runPendingPefInits(Cpu &cpu) {
    for (;;) {
        std::pair<GuestAddr, std::string> next;
        {
            std::lock_guard guard(openLock_);
            if (pefInitsRun_ >= pefInits_.size()) return;
            next = pefInits_[pefInitsRun_++];
        }
        runPefInit(cpu, next.first, next.second);
    }
}

int32_t Runtime::runPefInit(Cpu &cpu, GuestAddr init, const std::string &file, GuestAddr address, uint32_t length) {
    GuestAddr block = heap_->calloc(1, 40);
    std::string leaf = file.substr(file.rfind('/') + 1);
    GuestAddr name = heap_->calloc(1, 256);
    mem_->write<uint8_t>(name, uint8_t(std::min<size_t>(leaf.size(), 255)));
    mem_->copyIn(name + 1, leaf.data(), std::min<size_t>(leaf.size(), 255));
    if (address) {  // CFragSystem7MemoryLocator: { address, length, inPlace }
        mem_->write<uint32_t>(block + 12, 0);  // kMemoryCFragLocator
        mem_->write<uint32_t>(block + 16, address);
        mem_->write<uint32_t>(block + 20, length);
    } else {
        GuestAddr spec = heap_->calloc(1, 70);
        pefFileSpec(*this, cpu, spec, file);
        struct stat st{};
        ::stat(file.c_str(), &st);
        mem_->write<uint32_t>(block + 12, 1);  // kDataForkCFragLocator
        mem_->write<uint32_t>(block + 16, spec);
        mem_->write<uint32_t>(block + 24, uint32_t(st.st_size));
    }
    mem_->write<uint32_t>(block + 28, name);
    int32_t error = int32_t(cpu.call(init, {block}));
    if (error) log("%s's init routine returned %d", leaf.c_str(), error);
    return error;
}

uint32_t Runtime::cfmLoadFile(Cpu &cpu, const std::string &path, uint32_t offset, uint32_t length, GuestAddr *main) {
    // Known by its file and place, so asking again gives the same connection and runs nothing twice.
    std::string key = "file:" + path + "@" + std::to_string(offset);
    const PefFragment *fragment = nullptr;
    GuestAddr init = 0;
    {
        std::lock_guard guard(openLock_);
        if (auto it = pefLibraries_.find(key); it != pefLibraries_.end()) {
            fragment = &it->second;
        } else {
            if (access(path.c_str(), R_OK) != 0 || !PefLoader::isPef(path)) return 0;
            // Its folder is searched for its libraries from now on; names not found before are looked for again.
            std::string folder = path.substr(0, path.rfind('/'));
            if (folder != mainDir_ && std::find(pefFolders_.begin(), pefFolders_.end(), folder) == pefFolders_.end()) {
                pefFolders_.push_back(folder);
                pefNotFound_.clear();
            }
            PefFragment loaded = makePefLoader().load(path, offset, length);
            for (const auto &range : loaded.code) PowerCpu::addCfmCode(range.addr, range.size);
            init = loaded.init;
            fragment = &(pefLibraries_[key] = std::move(loaded));
        }
    }
    runPendingPefInits(cpu);
    if (init) runPefInit(cpu, init, path);
    if (main) *main = fragment->main;
    std::lock_guard guard(openLock_);
    for (size_t i = 0; i < cfmConnections_.size(); i++)
        if (cfmConnections_[i] == key) return uint32_t(i + 1);
    cfmConnections_.push_back(key);
    return uint32_t(cfmConnections_.size());
}

uint32_t Runtime::cfmLoadMemory(Cpu &cpu, GuestAddr address, uint32_t length, const std::string &name, GuestAddr *main) {
    char keyText[32];
    std::snprintf(keyText, sizeof keyText, "memory:%08x", address);
    std::string key = keyText;
    const PefFragment *fragment = nullptr;
    GuestAddr init = 0;
    {
        std::lock_guard guard(openLock_);
        if (auto it = pefLibraries_.find(key); it != pefLibraries_.end()) {
            fragment = &it->second;
        } else {
            if (length < 40 || std::memcmp(mem_->ptr<uint8_t>(address), "Joy!peffpwpc", 12) != 0) return 0;
            std::vector<uint8_t> bytes(length);
            std::memcpy(bytes.data(), mem_->ptr<uint8_t>(address), length);
            PefFragment loaded = makePefLoader().loadBytes(std::move(bytes), name);
            for (const auto &range : loaded.code) PowerCpu::addCfmCode(range.addr, range.size);
            init = loaded.init;
            fragment = &(pefLibraries_[key] = std::move(loaded));
        }
    }
    runPendingPefInits(cpu);
    if (init) runPefInit(cpu, init, name, address, length);
    if (main) *main = fragment->main;
    std::lock_guard guard(openLock_);
    for (size_t i = 0; i < cfmConnections_.size(); i++)
        if (cfmConnections_[i] == key) return uint32_t(i + 1);
    cfmConnections_.push_back(key);
    return uint32_t(cfmConnections_.size());
}

GuestAddr Runtime::cfmSymbol(uint32_t connection, const std::string &symbol, int *symbolClass) {
    std::string library;
    {
        std::lock_guard guard(openLock_);
        if (!connection || connection > cfmConnections_.size()) return 0;
        library = cfmConnections_[connection - 1];
    }
    if (symbolClass) *symbolClass = 2;  // kTVectorCFragSymbol
    if (const PefFragment *fragment = pefLibrary(library)) {
        auto it = fragment->exports.find(symbol);
        return it == fragment->exports.end() ? 0 : it->second;
    }
    return thunkVector("_" + symbol);
}

void Runtime::loadPef(const std::string &path, uint32_t offset, uint32_t length) {
    pef_ = true;
    image_.path = path;  // known while its imports are resolved
    PefFragment program = makePefLoader().load(path, offset, length);
    bool interfaceLib = false, carbonLib = false;
    for (const std::string &library : program.libraries) {
        interfaceLib = interfaceLib || library == "InterfaceLib";
        carbonLib = carbonLib || library == "CarbonLib";
    }
    // A classic program (InterfaceLib, not CarbonLib) reads the Toolbox's records in its own memory; that classic mode is
    // on the cfm branch (systemless runs classic programs). CFM Carbon programs run here.
    if (interfaceLib && !carbonLib)
        fatal("%s is a classic program (InterfaceLib): Bridge32 runs Carbon and Cocoa programs; classic mode is on the cfm branch", path.c_str());
    for (const auto &range : program.code) PowerCpu::addCfmCode(range.addr, range.size);
    if (program.init) pefInits_.push_back({program.init, path});
    if (!program.main) fatal("%s has no main symbol", path.c_str());
    image_.path = path;
    image_.entry = program.main;
    image_.hasMain = true;
    image_.exports = program.exports;
    openProgramResources(*this, path);
}
#endif

GuestAddr Runtime::buildProcessStack(GuestAddr top, const std::vector<std::string> &argv,
                                     const std::vector<std::string> &envp, GuestAddr *argvOut,
                                     GuestAddr *envpOut, GuestAddr *appleOut) {
    std::vector<std::string> apple = {"executable_path=" + (argv.empty() ? image_.path : argv[0])};

    // Strings first, at the top of the stack.
    GuestAddr p = top;
    auto pushString = [&](const std::string &s) {
        p -= uint32_t(s.size() + 1);
        mem_->copyIn(p, s.c_str(), s.size() + 1);
        return p;
    };
    std::vector<GuestAddr> argvAddrs, envpAddrs, appleAddrs;
    for (const auto &s : argv) argvAddrs.push_back(pushString(s));
    for (const auto &s : envp) envpAddrs.push_back(pushString(s));
    for (const auto &s : apple) appleAddrs.push_back(pushString(s));

    // Then the block crt1's start expects at sp: argc, argv[], 0, envp[], 0, apple[], 0.
    uint32_t words = 1 + uint32_t(argvAddrs.size() + 1 + envpAddrs.size() + 1 + appleAddrs.size() + 1);
    GuestAddr sp = (p - words * 4) & ~15u;
    GuestAddr w = sp;
    auto put = [&](uint32_t v) { mem_->write<uint32_t>(w, v); w += 4; };
    put(uint32_t(argvAddrs.size()));
    *argvOut = w;
    for (auto a : argvAddrs) put(a);
    put(0);
    *envpOut = w;
    for (auto a : envpAddrs) put(a);
    put(0);
    *appleOut = w;
    for (auto a : appleAddrs) put(a);
    put(0);
    return sp;
}

int Runtime::run(const std::vector<std::string> &argv, const std::vector<std::string> &envp) {
    noteHostDescriptors();
    GuestAddr stackBottom = layout::kStackBase;
    mem_->map(stackBottom, layout::kStackSize);
#if defined(B32_GUEST_MAC)
    // A Mac main thread has 8 MB, and runtimes like Mono use it. The extra
    // goes below the first stack slot, which is the main thread's.
    constexpr uint32_t kMainStackExtra = 7 * 1024 * 1024;
    mem_->map(stackBottom - kMainStackExtra, kMainStackExtra);
#endif
#if defined(B32_GUEST_I386)
    // The i386 commpage, which code built against libSystem's inlined time and CPU calls reads directly
    // (StarCraft 1.18's mach_approximate_time, which spins while the time data is unset). The signature,
    // version and CPU description are filled in, and the approximate time (mach_absolute_time's units, which
    // the guest's mach_timebase_info gives) is kept current by a host thread, every millisecond; the
    // nanotime fields stay 0.
    {
        constexpr GuestAddr kCommPage = 0xffff0000;
        mem_->map(kCommPage, 0x1000);
        std::memcpy(mem_->ptr<char>(kCommPage), "commpage 32-bit", 16);
        mem_->write<uint16_t>(kCommPage + 0x1e, 13);                         // _COMM_PAGE_VERSION
        mem_->write<uint32_t>(kCommPage + 0x20, 0x1 | 0x2 | 0x4 | 0x8 | 0x100 | 2u << 16);  // MMX-SSSE3, 2 CPUs
        mem_->write<uint16_t>(kCommPage + 0x26, 64);                         // _COMM_PAGE_CACHE_LINESIZE
        for (uint32_t at : {0x34u, 0x35u, 0x36u}) mem_->write<uint8_t>(kCommPage + at, 2);  // active, physical, logical
        mem_->write<uint64_t>(kCommPage + 0x38, uint64_t(512) << 20);       // _COMM_PAGE_MEMORY_SIZE
        mem_->write<uint64_t>(kCommPage + 0x80, guestNow());      // _COMM_PAGE_APPROX_TIME
        mem_->write<uint8_t>(kCommPage + 0x88, 1);                           // ..._SUPPORTED
        commClock_ = std::thread([this, mem = mem_.get()] {
            while (!commClockStop_.load(std::memory_order_relaxed)) {
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
                mem->atomicStore<uint64_t>(kCommPage + 0x80, guestNow());
            }
        });
    }
#endif
#if defined(B32_GUEST_I386)
    // SBCL's generational collector (xiotank, Thopter, sanctuary) write-protects older pages with mprotect, marks
    // them so in its page table and scans only those whose write fault cleared the mark. Guest memory is never
    // protected here, so no write clears it: a collection skipped the core's pages and freed objects they still held
    // (a type cache's lines: "Object is not of type SIMPLE-VECTOR" at start). With enable_page_protection off it
    // marks no page after a collection, and write_protect_generation_pages, which marks the core's pages at start
    // whatever that says, returns at once: every older page is scanned.
    if (auto flag = image_.exports.find("_enable_page_protection");
        flag != image_.exports.end() && image_.exports.count("_gencgc_handle_wp_violation")) {
        mem_->write<uint32_t>(flag->second, 0);
        auto marking = image_.locals.find("_write_protect_generation_pages");
        if (marking != image_.locals.end()) mem_->write<uint8_t>(marking->second, 0xC3);  // ret
        log("SBCL runtime: page protection off (enable_page_protection at 0x%08x, write_protect_generation_pages %s)",
            flag->second, marking != image_.locals.end() ? "returns at once" : "not found");
    }
    // eON's fence walk: Virtual Programming's eON_BufferWithFences::SetFence walks a list that grows without end in
    // Spec Ops: The Line, on every draw (core/thunks/eon.cpp). Where the function's bytes from + 0x12 to + 0x4b are
    // those of Spec Ops' build (the head from 0x20(%edi), eax cleared, the padding and the loop with its two exits),
    // a call in the padding before the loop runs the walk natively. Any other build is left as it is.
    if (auto fn = image_.exports.find("__ZN20eON_BufferWithFences8SetFenceEmmm"); fn != image_.exports.end()) {
        static const uint8_t expected[] = {
            0x8b, 0x4f, 0x20, 0x31, 0xc0, 0x85, 0xc9, 0x74, 0x30, 0x8d, 0x14, 0x32, 0x89, 0x55, 0xf0,  // + 0x12
            0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x2e, 0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00,  // + 0x21
            0x89, 0xcb, 0x8b, 0x0b, 0x8b, 0x53, 0x04, 0x01, 0xca, 0x39, 0xf2, 0x77, 0x15, 0x8b, 0x4b,  // + 0x30
            0x0c, 0x85, 0xc9, 0x89, 0xd8, 0x75, 0xea, 0xe9, 0x79, 0x01, 0x00, 0x00};
        GuestAddr at = fn->second;
        bool same = mem_->isMapped(at) && mem_->isMapped(at + 0x12 + sizeof expected - 1) &&
                    !std::memcmp(mem_->ptr<uint8_t>(at + 0x12), expected, sizeof expected);
        if (same) {
            setEonSetFence(at);
            GuestAddr call = at + 0x21, stub = thunks_->stubFor("___b32_eon_SetFence_walk");
            uint8_t code[5] = {0xE8};
            int32_t rel = int32_t(stub - (call + 5));
            std::memcpy(code + 1, &rel, 4);
            mem_->copyIn(call, code, sizeof code);
        }
        log("eON: SetFence at 0x%08x %s", at, same ? "walks its fence list natively" : "is another build, left as it is");
    }
    // PhysX's box trees in Unity 3 and 4, built natively (core/thunks/opcode_tree.cpp).
    if (const Section *text = image_.section("__TEXT", "__text"))
        installOpcodeTree(*mem_, *text, thunks_->stubFor("___b32_opcode_build_hierarchy"));
#endif
#if !defined(B32_GUEST_PPC)
    // B32_TEST_RECEIPT_PASS=1, for development test runs only (bridge32_one.py sets it; Universal Mac Opener, the
    // launcher and exported apps never do: the maintainer's choice, 12 December 2026): a Mac App Store program's
    // receipt check is made to pass in memory, the file untouched. Most checks end in exit(173) behind a call to a
    // function that returns a bool: "call V; test al,al; j(n)e ...; movl $173,(%esp)". Each such V is made to return
    // the answer that skips the exit (mov al,1 / xor eax,eax; ret). Unity 4's player calls its ValidateReceipt as
    // "cmpb $0,N(%eax); je; call V; test al,al; je fail", with the exit further off (tools/mac/unity_mas_unlock.py).
    if (const char *e = getenv("B32_TEST_RECEIPT_PASS"); e && *e && *e != '0')
        if (const Section *text = image_.section("__TEXT", "__text"); text && text->size > 16) {
            const uint8_t *code = mem_->ptr<uint8_t>(text->addr);
            uint32_t size = text->size;
            std::set<GuestAddr> done;
            int jumpsKept = 0;
            auto patch = [&](uint32_t callAt, bool answer, const char *form) {
                int32_t rel;
                std::memcpy(&rel, code + callAt + 1, 4);
                GuestAddr target = text->addr + callAt + 5 + uint32_t(rel);
                if (target < text->addr || target >= text->addr + size - 3 || !done.insert(target).second) return;
                static const uint8_t yes[] = {0xB0, 0x01, 0xC3}, no[] = {0x31, 0xC0, 0xC3};
                std::memcpy(mem_->ptr<uint8_t>(target), answer ? yes : no, 3);
                log("B32_TEST_RECEIPT_PASS: 0x%08x (called from 0x%08x, %s) now returns %d", target,
                    text->addr + callAt, form, answer ? 1 : 0);
            };
            static const uint8_t store173[] = {0xC7, 0x04, 0x24, 0xAD, 0x00, 0x00, 0x00};
            for (uint32_t s = 16; s + sizeof store173 <= size; s++) {
                if (std::memcmp(code + s, store173, sizeof store173)) continue;
                bool found = false;
                for (uint32_t q = s >= 48 ? s - 48 : 0; q + 7 < s; q++) {
                    if (code[q] != 0xE8) continue;
                    // Unity 3.5's unoptimised form: call V; mov cl,al; cmp cl,0; sete cl; ... then the store.
                    if (q + 13 <= s && !std::memcmp(code + q + 5, "\x88\xc1\x80\xf9\x00\x0f\x94\xc1", 8)) {
                        patch(q, true, "sete");
                        found = true;
                        break;
                    }
                    // test al,al, or test eax,eax (Velvet Assassin).
                    if ((code[q + 5] != 0x84 && code[q + 5] != 0x85) || code[q + 6] != 0xC0) continue;
                    uint32_t j = q + 7, after, jEnd;
                    bool jumpIfTrue;
                    if (code[j] == 0x75 || code[j] == 0x74) {
                        jumpIfTrue = code[j] == 0x75, jEnd = j + 2, after = jEnd + uint32_t(int8_t(code[j + 1]));
                    } else if (code[j] == 0x0F && (code[j + 1] == 0x85 || code[j + 1] == 0x84)) {
                        int32_t rel;
                        std::memcpy(&rel, code + j + 2, 4);
                        jumpIfTrue = code[j + 1] == 0x85, jEnd = j + 6, after = jEnd + uint32_t(rel);
                    } else {
                        continue;
                    }
                    // A jump that lands between itself and the store reaches the exit when taken; one anywhere else
                    // (past the store, or back: DoodleDrops' "jne ok" goes back 0xEB bytes) skips it.
                    bool jumpSkips = after < jEnd || after > s;
                    patch(q, jumpSkips == jumpIfTrue, jumpIfTrue ? "jne" : "je");
                    found = true;
                    break;
                }
                // The exit as a block of its own after a ret or jmp, reached only by jumps (The Incident, QuadBreak,
                // Velvet Assassin, Armado): the conditional jumps up to 16 KB before it that land on it never jump.
                bool ownBlock = code[s - 1] == 0xC3 || code[s - 5] == 0xE9 || code[s - 2] == 0xEB;
                if (found || !ownBlock) continue;
                for (uint32_t k = s >= 16384 ? s - 16384 : 0; k + 2 <= s; k++) {
                    uint32_t length = 0;
                    if (code[k] >= 0x70 && code[k] <= 0x7F && k + 2 + uint32_t(int8_t(code[k + 1])) == s) {
                        length = 2;
                    } else if (k + 6 <= s && code[k] == 0x0F && code[k + 1] >= 0x80 && code[k + 1] <= 0x8F) {
                        int32_t rel;
                        std::memcpy(&rel, code + k + 2, 4);
                        if (k + 6 + uint32_t(rel) == s) length = 6;
                    }
                    if (!length) continue;
                    // Bytes that look like a jump inside a call's or jump's rel32 are not one (Velvet Assassin's
                    // "call" at 0x200070f5 held such bytes at 0x200070f7 and was broken by the first version).
                    bool inside = false;
                    for (uint32_t back = 1; back <= 4 && back <= k; back++)
                        if (code[k - back] == 0xE8 || code[k - back] == 0xE9) inside = true;
                    if (inside) continue;
                    std::memset(mem_->ptr<uint8_t>(text->addr + k), 0x90, length);
                    jumpsKept++;
                    log("B32_TEST_RECEIPT_PASS: the jump at 0x%08x to the exit(173) at 0x%08x never jumps",
                        text->addr + k, text->addr + s);
                }
            }
            for (uint32_t i = 0; i + 22 <= size; i++)
                if (code[i] == 0x80 && code[i + 1] == 0xB8 && !std::memcmp(code + i + 4, "\x00\x00\x00\x74", 4) &&
                    code[i + 9] == 0xE8 && code[i + 14] == 0x84 && code[i + 15] == 0xC0 && code[i + 16] == 0x0F &&
                    code[i + 17] == 0x84)
                    patch(i + 9, true, "Unity 4");
            if (done.empty() && !jumpsKept) log("B32_TEST_RECEIPT_PASS: no receipt check of a known form found");
        }
#endif
    // B32_POKE=address=value,...: words written into guest memory before the program starts (a runtime's debug
    // switches: SBCL's gencgc_verbose).
    if (const char *pokes = getenv("B32_POKE")) {
        std::string list = pokes;
        for (size_t at = 0; at < list.size();) {
            size_t comma = list.find(',', at);
            std::string one = list.substr(at, comma == std::string::npos ? std::string::npos : comma - at);
            size_t eq = one.find('=');
            if (eq != std::string::npos) {
                GuestAddr where = GuestAddr(std::stoul(one.substr(0, eq), nullptr, 0));
                uint32_t value = uint32_t(std::stoul(one.substr(eq + 1), nullptr, 0));
                if (mem_->isMapped(where)) mem_->write<uint32_t>(where, value);
                log("B32_POKE: 0x%08x = 0x%x", where, value);
            }
            if (comma == std::string::npos) break;
            at = comma + 1;
        }
    }
    GuestAddr argvAddr, envpAddr, appleAddr;
    GuestAddr sp = buildProcessStack(stackBottom + layout::kStackSize, argv, envp, &argvAddr, &envpAddr, &appleAddr);
    cpu_->setSp(sp);
    currentCpuForThread = cpu_.get();
    cpu_->bindToCurrentThread();
    // Catches host objects autoreleased outside any guest pool.
    void *pool = objc_autoreleasePoolPush();
    struct PoolPop {
        void *pool;
        ~PoolPop() { objc_autoreleasePoolPop(pool); }
    } popOnExit{pool};

    try {
#if defined(B32_GUEST_PPC)
        // A CFM program: each fragment's init routine, given a CFragSystem7InitBlock, then main, which the
        // runtime's start routine stands behind and which takes no arguments. The block: contextID, closureID,
        // connectionID, then the locator { where (1, the data fork), FSSpec *, offset, length } (16 bytes), then
        // libName (a Pascal string) and a reserved word (Miles Carbon Library reads its FSSpec at +16).
        if (pef_) {
            runPendingPefInits(*cpu_);
            return int32_t(cpu_->call(image_.entry, {}));
        }
#endif
        // dyld initializes libraries first, then runs the app's +load and
        // initializers, before the entry point.
        for (const Image &lib : libraries_)
            for (GuestAddr init : lib.initializers)
                cpu_->call(init, {uint32_t(argv.size()), argvAddr, envpAddr, appleAddr});
        bridge_->runLoadMethods(*cpu_);
        for (GuestAddr init : image_.initializers)
            cpu_->call(init, {uint32_t(argv.size()), argvAddr, envpAddr, appleAddr});

        if (image_.hasMain) {
            uint64_t status = cpu_->call(image_.entry, {uint32_t(argv.size()), argvAddr, envpAddr, appleAddr});
            return int32_t(status);
        }
        // crt1's start never returns; it calls exit().
        cpu_->enterAt(image_.entry);
        cpu_->run();
        fatal("guest start routine returned");
    } catch (const ExitRequest &request) {
        return request.status;
    }
}

// exit(173) is how a Mac App Store program says its receipt is missing or wrong; macOS answers a process that ends with
// it by asking for an App Store sign-in to fetch a new receipt, a dialog the user has to dismiss. That never helps a
// program run here (the receipt the wrapped copy holds is the original's), so the status becomes 1 and is logged.
// A triage of 600 programs on 11 December 2026 left a sign-in dialog for each of 91 App Store programs.
void Runtime::exit(int status) {
    if ((status & 0xff) == 173) {  // the byte the parent sees; Marmalade's programs exit with -83
        log("exit(173): the program's App Store receipt check failed; exiting with 1 instead, so that macOS doesn't "
            "ask for an App Store sign-in");
        status = 1;
    }
    throw ExitRequest{status};
}

}  // namespace b32
