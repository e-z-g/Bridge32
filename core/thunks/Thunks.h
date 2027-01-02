// Host implementations of imported symbols. Every import the loader binds gets
// a guest stub (arch::writeThunkStub) that traps to the host with its index,
// and the trap lands here.
#pragma once

#include "core/arch/Arch.h"
#include "core/cpu/Cpu.h"
#include "core/mem/GuestHeap.h"

#include <deque>
#include <functional>
#include <atomic>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

#include <fcntl.h>
#include <spawn.h>

namespace b32 {

class Runtime;

// Arguments of a thunked call, as a stream of 32-bit words: every guest passes
// every argument in 4-byte words (iOS's APCS variant in r0-r3 then the
// stack, i386's cdecl on the stack, PowerPC's r3-r10 then the stack), and
// 64-bit values take the next two words with no alignment. PowerPC's floats
// and doubles also use up their words but come in f1-f13 when the function's
// prototype is fixed; a variadic call shadows them in the words (see
// beginVarArgs).
class Args {
public:
    Args(Cpu &cpu) : cpu_(cpu) {}

    // Reads arguments from a guest va_list (a pointer to the next stack word).
    static Args fromVaList(Cpu &cpu, GuestAddr vaList) {
        Args args(cpu);
        args.vaList_ = vaList;
        return args;
    }

    uint32_t u32() {
        if (vaList_) {
            uint32_t v = cpu_.mem().read<uint32_t>(vaList_);
            vaList_ += 4;
            return v;
        }
        uint32_t v = cpu_.arg(next_);
        next_++;
        return v;
    }
    int32_t i32() { return int32_t(u32()); }
    GuestAddr ptr() { return u32(); }
    uint64_t u64() {
        uint64_t first = u32();
        uint64_t second = u32();
        return arch::kHighWordFirst ? first << 32 | second : first | second << 32;
    }
    float f32() {
        if (inFloatRegister()) {
            next_++;
            return float(cpu_.floatArg(floatRegisters_++));
        }
        uint32_t b = u32();
        float f;
        std::memcpy(&f, &b, 4);
        return f;
    }
    double f64() {
        if (inFloatRegister()) {
            next_ += 2;
            return cpu_.floatArg(floatRegisters_++);
        }
        uint64_t b = u64();
        double d;
        std::memcpy(&d, &b, 8);
        return d;
    }
    // A float that is a member of a struct passed by value (a CGRect, a CGPoint):
    // those travel in the general-purpose words, never in the float registers.
    float structFloat() {
        uint32_t b = u32();
        float f;
        std::memcpy(&f, &b, 4);
        return f;
    }
    // The rest of the arguments are variadic: a caller shadows a float or
    // double in the words that follow, and that is where the callee reads it.
    void beginVarArgs() { variadic_ = true; }
    double longDouble() {
        uint32_t words[arch::kLongDoubleWords];
        for (uint32_t &w : words) w = u32();
        return arch::longDouble(words);
    }

    // Index of the next word; varargs start where the fixed arguments end.
    int position() const { return next_; }

private:
    // Whether the next float or double is in a floating-point register: the
    // ABI has them, the call isn't variadic, and there's one left.
    bool inFloatRegister() const {
        constexpr int kFloatRegisters = 13;
        return !vaList_ && !variadic_ && floatRegisters_ < kFloatRegisters && cpu_.floatArgsInRegisters();
    }

    Cpu &cpu_;
    int next_ = 0;
    int floatRegisters_ = 0;
    bool variadic_ = false;
    GuestAddr vaList_ = 0;
};

struct Call {
    Runtime &rt;
    Cpu &cpu;
    GuestMemory &mem;
    GuestHeap &heap;
    Args args;
    const char *name;
    std::atomic<void *> *cache = nullptr;  // the import's, for what its thunk looks up by name (CTable.mm)

    void ret(uint32_t v) { cpu.setResult(v); }
    void ret64(uint64_t v) { cpu.setResult64(v); }
    void retF32(float f) { cpu.setFloatResult(f); }
    void retF64(double d) { cpu.setDoubleResult(d); }
};

// The result of a thunk standing in for a function that returns a struct of
// `size` bytes: a guest address to write it to. Declare it before reading any
// other argument, since a hidden result pointer comes first where the ABI
// uses one; when the object goes out of scope the struct is returned the way
// the ABI says, which pops that pointer or loads the result registers.
class StructResult {
public:
    StructResult(Call &c, uint32_t size);
    ~StructResult();
    StructResult(const StructResult &) = delete;
    StructResult &operator=(const StructResult &) = delete;
    operator GuestAddr() const { return addr_; }

private:
    Call &c_;
    bool inMemory_;
    GuestAddr addr_;
};

using ThunkFn = void (*)(Call &);

// What a call about to be served inside the emulator needs: Serve it as usual, nothing more when it is Done, or
// Leave, for a call that would block or run guest code now. That one goes on to the import's ordinary stub.
enum class InHook { Serve, Done, Leave };
using HookTry = InHook (*)(Call &);
// GL calls: Leave while no context is current, as finding one can run guest code (opengl.mm).
InHook tryGLInHook(Call &c);
// pthread_mutex_lock: Done when the mutex was free (pthread.cpp).
InHook tryMutexLockInHook(Call &c);

// Static registry filled by B32_THUNK definitions across the thunk files.
struct ThunkRegistry {
    static std::unordered_map<std::string, ThunkFn> &all();
    // Thunks found only when all() has none for the symbol: the calls generated from the SDK headers
    // (core/thunks/forwarded_calls.mm), which a hand-written thunk of the same name always replaces.
    static std::unordered_map<std::string, ThunkFn> &fallback();
    ThunkRegistry(const char *symbol, ThunkFn fn) { all().emplace(symbol, fn); }
    // The host implementation of `symbol`, or of its base name when the symbol
    // is a libSystem variant (see baseSymbol), or null.
    static ThunkFn find(const std::string &symbol);
};

// One host function for every import whose name starts with `prefix`: stubs made at run time with
// generated names (Steamworks' interface methods, "__b32steam$<version>$<index>": steam.mm). The
// function tells them apart by Call::name.
struct ThunkPrefix {
    static std::vector<std::pair<std::string, ThunkFn>> &all();
    ThunkPrefix(const char *prefix, ThunkFn fn) { all().emplace_back(prefix, fn); }
};

// i386 Mac binaries import libSystem's variant symbols: _fputs$UNIX2003,
// _stat$INODE64, _open$NOCANCEL, _opendir$INODE64$UNIX2003, _nanosleep$1050...
// A symbol is served by a thunk under its own name, then under its name with
// only $INODE64 kept (where the guest struct's layout differs: see posix.cpp),
// then by the base name's, since the iOS thunks already implement the UNIX2003
// semantics. baseSymbol strips every variant suffix; it returns `symbol` itself
// when there are none.
std::string baseSymbol(const std::string &symbol);

// Defines the host side of a guest import. `symbol` is the Mach-O symbol name
// with its leading underscore, e.g. B32_THUNK(_strlen).
#define B32_THUNK(symbol)                                                       \
    static void thunk_##symbol(::b32::Call &c);                                 \
    static ::b32::ThunkRegistry registry_##symbol(#symbol, thunk_##symbol);     \
    static void thunk_##symbol(::b32::Call &c)

class ThunkTable {
public:
    explicit ThunkTable(GuestMemory &mem);

    // Guest address of the stub for an imported symbol. Symbols without a
    // host implementation still get a stub, which aborts with the name.
    GuestAddr stubFor(const std::string &symbol);

    void dispatch(Runtime &rt, Cpu &cpu, uint32_t index);

    // The import whose stub's SVC immediate is `index`, or "".
    std::string nameOf(uint32_t index) const;

    // Imports bound so far that have no host implementation.
    std::vector<std::string> missing() const;

private:
    struct Entry {
        std::string name;
        ThunkFn fn = nullptr;
        std::atomic<GuestAddr> forward{0};  // a guest function found for it after it was bound (see dispatch)
        std::atomic<uint64_t> calls{0};     // with B32_COUNT_THUNKS
        std::atomic<void *> cache{nullptr};  // Call::cache
        HookTry tryInHook = nullptr;        // for a call served inside the emulator that can't always be
        GuestAddr ordinary = 0;             // the import's other stub, which leaves the emulator
    };
    // Every call from the guest reads its entry, from many threads at once, so reading takes no lock: entries are
    // filled in under lock_ and published by count_, in chunks that never move. A mutex taken for each read made
    // busy threads wait on each other in the kernel (Shank 2's four threads spent more time there than running).
    static constexpr uint32_t kChunk = 4096, kMaxChunks = 1024;
    Entry *entry(uint32_t index) const { return &chunks_[index / kChunk].load(std::memory_order_acquire)[index % kChunk]; }
    GuestMemory &mem_;
    mutable std::mutex lock_;  // binding (dlsym), from guest threads concurrently
    std::atomic<Entry *> chunks_[kMaxChunks] = {};
    std::atomic<uint32_t> count_{0};
    std::unordered_map<std::string, uint32_t> byName_;
};

// While one is in scope, the calling thread's host locale has the guest's LC_CTYPE (setlocale, locale.cpp), so the host's
// multibyte conversions are the guest's.
class GuestCtype {
public:
    GuestCtype();
    ~GuestCtype();

private:
    void *before_ = nullptr;  // locale_t
};
// Stores the host's errno in the calling guest thread's errno (libsystem.cpp).
void setGuestErrno(Call &c, int value);
// A guest's file path as HFS+ took it: unchanged when it is UTF-8, else each byte outside a valid sequence written as
// %XX (as HFS+ stores such a name; APFS refuses it with EILSEQ). Game Maker 7's Mac runner names its temporary files
// after a game's sounds in Latin-1 ("hög" as 0xF6), and quit when the first couldn't be made.
std::string hfsName(const char *path);
// The memory a guest is given to read, in bytes: 512 MB for an iPhone program. A Mac program has the Mac's, at most 3 GB
// (more than any 32-bit program asks for, and a number that 32 bits still have room for).
uint64_t reportedMemory();
// Returns a libc call's result to the guest, with the guest's errno set from the host's when it is
// negative (a failure).
void retErrno(Call &c, long result);

// A guest's fork or vfork child, until it execs or exits (spawn.cpp). It runs in the parent's place,
// and the dup2s and closes it makes wait for the program it starts.
struct ForkChild {
    posix_spawn_file_actions_t actions;
    std::function<void(Call &, uint32_t pid)> resumeParent;
    std::function<void(Call &, int status)> exited;  // it exits without starting a program
    // The descriptors its closes and dup2s have closed and opened so far. macOS's posix_spawn fails as a whole
    // (EBADF) on a close of a descriptor that isn't open, and a child that closes every descriptor up to a limit
    // before exec (Mono's Process.Start) closes many that aren't; such a close fails here as it would on a Mac.
    std::set<int> closed, opened;
    // It called setsid, and whether the process that started this one was told that it daemonized (spawn.cpp).
    bool sessionStarted = false, toldStarter = false;
    bool hasDescriptor(int fd) const {
        return opened.count(fd) || (!closed.count(fd) && fd >= 0 && ::fcntl(fd, F_GETFD) != -1);
    }
};
// The calling thread's fork child, if it is one now (libsystem.cpp).
extern thread_local ForkChild *forkChild;
// Mach between a guest process and the guest processes it starts (machlink.cpp, Mac guests): names registered,
// simple messages, and the thread and vm calls made on a port that stands for the other process's thread or task.
enum MachLinkCall : uint32_t {
    kLinkThreadSuspend = 1,
    kLinkThreadResume,
    kLinkThreadAbort,
    kLinkThreadTerminate,
    kLinkThreadGetState,
    kLinkThreadSetState,
    kLinkVmRead,
    kLinkVmWrite,
    kLinkVmRegion,
    kLinkVmProtect,
};
void machLinkNoteRuntime(Runtime &rt);
// A socket pair for a child: the parent's end is returned and the child's set in childEnd; -1 on failure.
int machLinkForChild(int &childEnd);
void machLinkChildStarted(int parentEnd);
bool machLinkRegister(const std::string &name, uint32_t port);
bool machLinkLookUp(const std::string &name, uint32_t &port);
// Each returns false when the port isn't one of the link's, and the caller goes on as before.
bool machLinkSend(Call &c, GuestAddr message, int32_t &result);
bool machLinkThreadCall(Call &c, uint32_t call, uint32_t port, uint32_t flavor, GuestAddr state, GuestAddr count);
bool machLinkTaskCall(Call &c, uint32_t call, uint32_t task, GuestAddr address, uint32_t size, GuestAddr data,
                      GuestAddr sizeOut);
// Called as the guest starts waiting in poll, select or kevent (spawn.cpp). A fork child that started a
// session and waits without having started a program is a daemon: `if (fork()) exit(0); setsid();` and
// its main loop, as Wine's server starts itself. The parent's half, which exits at once, never runs here
// (a fork child runs in the parent's place), so the Bridge32 that started this process is told instead
// and reports it exited with status 0 to its waitpid.
void noteForkChildWaits();
// A virtual or profiling interval timer the guest armed (setitimer): its signal goes to the guest's handler at the
// first library call the arming thread makes after each period ends. ThunkTable::dispatch asks before every call.
void deliverDueTimerSignal(Cpu &cpu);
bool timerSignalDue();
// A shell command for the host's shell: as given, unless its first word names a program for the
// guest's CPU, which then runs in a copy of the launcher (spawn.cpp, Mac guests).
std::string hostShellCommand(const std::string &command);
struct CGDataProvider *directProvider(Call &c, GuestAddr info, GuestAddr bytes, uint32_t size, GuestAddr releaseBytes, GuestAddr releaseInfo);  // coregraphics.mm
bool isCompanionFile(int folder, const char *name);  // "._name" beside its file, in an open folder (libsystem.cpp)
void noteHostDescriptors();     // the files that Bridge32 has open as the program starts, which the program neither sees nor closes (libsystem.cpp)
bool isHostDescriptor(int fd);
std::string withTodaysJava(const std::string &script);  // a script with the paths of Apple's Java changed to the installed one's (java.mm)
std::string hostShellScript(const std::string &script);  // every command of a script, for AppleScript's do shell script
// Opens an application bundle as `open` would, a guest's one in a copy of the launcher (spawn.cpp, Mac guests).
pid_t openApplication(const std::string &bundle);
// A shell command that is one `open` of an application this guest's CPU runs (done as openApplication) or of a web
// address; false for any other.
bool openByCommand(const std::string &command);
// The launcher and the arguments before the program's own that run `path` in a copy of it, when `path` is a program
// for the guest's CPU; false for any other (spawn.cpp, Mac guests). -[NSTask launch] uses them.
bool guestProgramLaunch(const std::string &path, std::string &launcher, std::vector<std::string> &leading);
// An Apple silicon ffmpeg or ffprobe to start for the x86_64 one at `path`, or an empty string (spawn.cpp).
// `args`, its name first, are changed where the newer program needs that.
std::string appleSiliconProgram(const std::string &path, std::vector<std::string> &args);
// Makes the calling thread a fork child; `resumeParent` returns from fork in the parent (spawn.cpp). With `copiesMemory` (fork, not
// vfork) the parent finds the program's variables as they were.
void beginForkChild(Call &c, bool copiesMemory, std::function<void(Call &, uint32_t pid)> resumeParent);
bool otherGuestThreads();  // whether a thread of the guest's other than the main one runs (pthread.cpp)

}  // namespace b32
