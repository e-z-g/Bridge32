// More of libSystem: system information, ctype, math, sorting, hashing and
// the parts of the BSD socket API apps touch on launch. Networking isn't
// bridged yet: sockets fail cleanly.

#include "core/GuestClock.h"
#include "Format.h"
#include "Thunks.h"
#include "core/Device.h"
#include "core/Log.h"
#include "core/Runtime.h"

#include <fcntl.h>
#include <bitset>
#include <CommonCrypto/CommonDigest.h>
#include <runetype.h>
#include <poll.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <net/if.h>
#include <mach/mach_time.h>
#include <mach/mach_error.h>
#include <sys/resource.h>
#include <sys/utsname.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cmath>
#include <complex>
#include <csignal>
#include <cstring>
#include <ctime>
#include <unistd.h>

#include <atomic>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;

// --- errno: one guest int per host thread ------------------------------------------

namespace {
thread_local GuestAddr errnoSlot = 0;
// Mac OS X 10.3 and 10.4 binaries read errno as a variable libSystem exports,
// not through __error(); it follows the thread that sets it.
std::atomic<GuestAddr> errnoVariable{0};
}  // namespace

#if defined(B32_GUEST_MAC)
B32_DATA(_errno, 4) { errnoVariable = addr; }
#endif

B32_THUNK(___error) {
    if (!errnoSlot) errnoSlot = c.heap.calloc(1, 4);
    c.ret(errnoSlot);
}

void b32::setGuestErrno(Call &c, int value) {
    if (!errnoSlot) errnoSlot = c.heap.calloc(1, 4);
    c.mem.write<int32_t>(errnoSlot, value);
    if (GuestAddr variable = errnoVariable) c.mem.write<int32_t>(variable, value);
}

thread_local ForkChild *b32::forkChild = nullptr;

void b32::retErrno(Call &c, long result) {
    if (result < 0) setGuestErrno(c, errno);
    c.ret(uint32_t(result));
}

B32_THUNK(___assert_rtn) {
    const char *function = c.mem.cstr(c.args.ptr());
    const char *file = c.mem.cstr(c.args.ptr());
    int line = c.args.i32();
    GuestAddr expr = c.args.ptr();
    fatal("guest assertion failed: %s, %s:%d: %s", function, file, line, expr ? c.mem.cstr(expr) : "");
}

// --- system information -----------------------------------------------------------------

// struct utsname is five char[256] arrays in every ABI: bytes only, so the host's
// struct can be laid over guest memory whatever its byte order.
B32_THUNK(_uname) {
    auto *u = static_cast<struct utsname *>(c.mem.ptr<void>(c.args.ptr()));
    std::memset(u, 0, sizeof *u);
    std::strcpy(u->sysname, "Darwin");
    std::strcpy(u->nodename, "Bridge32");
    std::strcpy(u->release, "11.0.0");  // the kernel of iOS 5
    std::strcpy(u->version, "Darwin Kernel Version 11.0.0");
    std::strcpy(u->machine, device::current().machine);
    c.ret(0);
}

uint64_t b32::reportedMemory() {
#if defined(B32_GUEST_MAC)
    static const uint64_t bytes = [] {
        uint64_t mem = 0;
        size_t size = sizeof mem;
        ::sysctlbyname("hw.memsize", &mem, &size, nullptr, 0);
        return std::min<uint64_t>(mem ? mem : uint64_t(3) << 30, uint64_t(3) << 30);
    }();
    return bytes;
#else
    return uint64_t(512) << 20;
#endif
}

namespace {
// The device profile's answers, by sysctl name; false when there's none.
bool sysctlAnswer(Call &c, const std::string &name, GuestAddr out, GuestAddr lenp) {
    auto reply = [&](const void *data, uint32_t size) {
        if (lenp) {
            uint32_t room = c.mem.read<uint32_t>(lenp);
            if (out) c.mem.copyIn(out, data, std::min(room, size));
            c.mem.write<uint32_t>(lenp, size);
        }
    };
    // An integer reply as the guest stores it.
    auto replyInt = [&](int32_t value) {
        int32_t guest = GuestMemory::inGuestOrder(value);
        reply(&guest, 4);
    };
    auto replyInt64 = [&](int64_t value) {
        int64_t guest = GuestMemory::inGuestOrder(value);
        reply(&guest, 8);
    };
    if (name == "hw.machine" || name == "hw.model") {
        const char *s = name == "hw.machine" ? device::current().machine : device::current().model;
        reply(s, uint32_t(std::strlen(s) + 1));
    } else if (name == "hw.ncpu" || name == "hw.physicalcpu" || name == "hw.activecpu" || name == "hw.logicalcpu") {
        replyInt(2);
    } else if (name == "hw.physmem" || name == "hw.usermem") {
        replyInt(int32_t(std::min<uint64_t>(reportedMemory(), 0x7FFFF000)));
    } else if (name == "hw.memsize") {
        replyInt64(int64_t(reportedMemory()));
    } else if (name == "hw.cputype" || name == "hw.cpusubtype") {
#if defined(B32_GUEST_PPC)
        replyInt(name == "hw.cputype" ? 18 /* CPU_TYPE_POWERPC */ : 10 /* CPU_SUBTYPE_POWERPC_7400 */);
#elif defined(B32_GUEST_I386)
        replyInt(name == "hw.cputype" ? 7 /* CPU_TYPE_I386 */ : 3 /* CPU_SUBTYPE_I386_ALL */);
#else
        replyInt(name == "hw.cputype" ? 12 /* CPU_TYPE_ARM */ : 9 /* CPU_SUBTYPE_ARM_V7 */);
#endif
    } else if (name == "hw.physicalcpu_max" || name == "hw.logicalcpu_max") {
        int32_t n = 2;
        reply(&n, 4);
    } else if (name == "kern.ostype" || name == "kern.osrelease") {
        const char *value = name == "kern.ostype" ? "Darwin" : "13.0.0";  // the kernel of iOS 6
        reply(value, uint32_t(std::strlen(value) + 1));
    } else if (name == "kern.osversion") {
        const char *build = "10B329";  // iOS 6.1.3
        reply(build, uint32_t(std::strlen(build) + 1));
    } else if (name == "hw.pagesize") {
        replyInt(4096);
#if !defined(B32_GUEST_MAC)
    } else if (name == "hw.cpufrequency") {
        replyInt(1000000000);
#else
    } else if (name == "hw.cpufrequency" || name == "hw.cpufrequency_max") {
        // Both as the clock speed (Façade reads hw.cpufrequency, and at 1 GHz said the Mac was too slow).
        // What a 2004 or 2006-era game wants to see of its Mac (a 1.25 GHz G4,
        // a 2.4 GHz Core 2); 32 or 64 bits as asked.
#if defined(B32_GUEST_PPC)
        constexpr int64_t kHz = 1250000000;
#else
        constexpr int64_t kHz = 2400000000;
#endif
        if (lenp && c.mem.read<uint32_t>(lenp) >= 8)
            replyInt64(kHz);
        else
            replyInt(int32_t(kHz));
    } else if (name == "hw.optional.altivec") {
#if defined(B32_GUEST_PPC)
        replyInt(1);
#else
        replyInt(0);
#endif
    } else if (name == "hw.cpu64bit_capable") {
        // Whether the CPU can run 64-bit code: a Core 2 can, a G4 cannot. Tiny & Big's demo stopped with an alert
        // when this went unanswered.
#if defined(B32_GUEST_PPC)
        replyInt(0);
#else
        replyInt(1);
#endif
#if defined(B32_GUEST_I386)
    } else if (name.rfind("hw.optional.", 0) == 0) {
        // The vector extensions the emulated CPU has, as a 2006-era Core 2 would answer (StarCraft 1.18 asks).
        static const char *const kHave[] = {"mmx", "sse", "sse2", "sse3", "supplementalsse3"};
        std::string feature = name.substr(std::strlen("hw.optional."));
        if (feature != "floatingpoint" &&
            std::find(std::begin(kHave), std::end(kHave), feature) == std::end(kHave) && feature.rfind("sse", 0) != 0)
            return false;
        replyInt(feature == "floatingpoint" || std::find(std::begin(kHave), std::end(kHave), feature) != std::end(kHave));
    } else if (name == "machdep.cpu.vendor" || name == "machdep.cpu.brand_string") {
        const char *value = name == "machdep.cpu.vendor" ? "GenuineIntel" : "Intel(R) Core(TM)2 Duo CPU";
        reply(value, uint32_t(std::strlen(value) + 1));
#endif
#endif
    } else if (name == "hw.byteorder") {
        // 1234 or 4321 (sys/sysctl.h HW_BYTEORDER). HGE's Mac port (Flychaser) sets GL_UNPACK_SWAP_BYTES unless it
        // reads 1234: unanswered, every texture went up byte-reversed and transparent white texels came out
        // opaque cyan.
#if defined(B32_GUEST_BIG_ENDIAN)
        replyInt(4321);
#else
        replyInt(1234);
#endif
    } else if (name == "kern.boottime") {
        // struct timeval: two 32-bit words in the guest.
        int32_t tv[2] = {GuestMemory::inGuestOrder(int32_t(std::time(nullptr) - 3600)), 0};
        reply(tv, 8);
    } else {
        return false;
    }
    return true;
}
}  // namespace

// int sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen)
B32_THUNK(_sysctlbyname) {
    std::string name = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    GuestAddr lenp = c.args.ptr();
    if (sysctlAnswer(c, name, out, lenp)) {
        c.ret(0);
        return;
    }
    log("sysctlbyname(%s) not supported", name.c_str());
    c.ret(uint32_t(-1));
}

// int sysctlnametomib(const char *name, int *mibp, size_t *sizep): the guest gets a made-up MIB, {kNamedMib, n}, that
// sysctl below turns back into the n-th name asked for, so the names sysctlbyname answers are answered this way too.
namespace {
constexpr int32_t kNamedMib = 0x0B32;
std::mutex namedMibsLock;
std::vector<std::string> namedMibs;
}  // namespace
B32_THUNK(_sysctlnametomib) {
    std::string name = c.mem.cstr(c.args.ptr());
    GuestAddr mib = c.args.ptr(), sizep = c.args.ptr();
    if (!sizep || c.mem.read<uint32_t>(sizep) < 2) {
        setGuestErrno(c, EINVAL);
        return c.ret(uint32_t(-1));
    }
    int32_t n;
    {
        std::lock_guard guard(namedMibsLock);
        auto it = std::find(namedMibs.begin(), namedMibs.end(), name);
        n = int32_t(it - namedMibs.begin());
        if (it == namedMibs.end()) namedMibs.push_back(name);
    }
    c.mem.write<int32_t>(mib, kNamedMib);
    c.mem.write<int32_t>(mib + 4, n);
    c.mem.write<uint32_t>(sizep, 2);
    c.ret(0);
}

// int sysctl(int *name, u_int namelen, void *oldp, size_t *oldlenp, void *newp, size_t newlen)
B32_THUNK(_sysctl) {
    GuestAddr mib = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr out = c.args.ptr(), lenp = c.args.ptr();
    int32_t top = length > 0 ? c.mem.read<int32_t>(mib) : 0, second = length > 1 ? c.mem.read<int32_t>(mib + 4) : 0;
    static const std::unordered_map<int64_t, const char *> names = {
        {int64_t(CTL_HW) << 32 | HW_MACHINE, "hw.machine"}, {int64_t(CTL_HW) << 32 | HW_MODEL, "hw.model"},
        {int64_t(CTL_HW) << 32 | HW_NCPU, "hw.ncpu"}, {int64_t(CTL_HW) << 32 | HW_AVAILCPU, "hw.ncpu"},
        {int64_t(CTL_HW) << 32 | HW_BYTEORDER, "hw.byteorder"}, {int64_t(CTL_HW) << 32 | HW_PHYSMEM, "hw.physmem"},
        {int64_t(CTL_HW) << 32 | HW_USERMEM, "hw.usermem"}, {int64_t(CTL_HW) << 32 | HW_MEMSIZE, "hw.memsize"},
        {int64_t(CTL_HW) << 32 | HW_PAGESIZE, "hw.pagesize"}, {int64_t(CTL_HW) << 32 | HW_CPU_FREQ, "hw.cpufrequency"},
        {int64_t(CTL_KERN) << 32 | KERN_BOOTTIME, "kern.boottime"},
        {int64_t(CTL_KERN) << 32 | KERN_OSTYPE, "kern.ostype"}, {int64_t(CTL_KERN) << 32 | KERN_OSRELEASE, "kern.osrelease"},
        {int64_t(CTL_KERN) << 32 | KERN_OSVERSION, "kern.osversion"},
    };
    if (top == kNamedMib && length == 2) {
        std::string name;
        {
            std::lock_guard guard(namedMibsLock);
            if (second >= 0 && size_t(second) < namedMibs.size()) name = namedMibs[size_t(second)];
        }
        if (!name.empty() && sysctlAnswer(c, name, out, lenp)) return c.ret(0);
        log("sysctl of %s (by sysctlnametomib) not supported", name.c_str());
        return c.ret(uint32_t(-1));
    }
    if (auto it = names.find(int64_t(top) << 32 | uint32_t(second)); it != names.end() && sysctlAnswer(c, it->second, out, lenp)) {
        c.ret(0);
        return;
    }
#if defined(B32_GUEST_MAC)
    if (top == CTL_KERN && second == KERN_PROC && length > 2 && c.mem.read<int32_t>(mib + 8) == KERN_PROC_ALL) {
        // The process list. A guest sees no other processes, just one blank
        // entry for itself: real lists are never empty, and code that searches
        // one subtracts from its length without checking.
        constexpr uint32_t kKinfoProcSize = 492;
        if (out) std::memset(c.mem.ptr<void>(out), 0, std::min(c.mem.read<uint32_t>(lenp), kKinfoProcSize));
        if (lenp) c.mem.write<uint32_t>(lenp, kKinfoProcSize);
        c.ret(0);
        return;
    }
#endif
    if (top == CTL_KERN && second == KERN_PROC) {
        // kinfo_proc, asked for to see whether a debugger is attached: all zeros
        // (not traced) in whatever size the guest's struct is.
        if (out && lenp) std::memset(c.mem.ptr<void>(out), 0, c.mem.read<uint32_t>(lenp));
        c.ret(0);
        return;
    }
    if (top == CTL_VM && second == VM_SWAPUSAGE && out && lenp && c.mem.read<uint32_t>(lenp) >= 32) {
        // xsw_usage: total, avail and used (64 bits each), the page size and whether the swap is encrypted (XBMC).
        struct xsw_usage usage{};
        size_t size = sizeof usage;
        sysctlbyname("vm.swapusage", &usage, &size, nullptr, 0);
        c.mem.write<uint64_t>(out, usage.xsu_total);
        c.mem.write<uint64_t>(out + 8, usage.xsu_avail);
        c.mem.write<uint64_t>(out + 16, usage.xsu_used);
        c.mem.write<uint32_t>(out + 24, usage.xsu_pagesize);
        c.mem.write<uint32_t>(out + 28, usage.xsu_encrypted);
        c.mem.write<uint32_t>(lenp, 32);
        return c.ret(0);
    }
    log("sysctl {%d, %d} not supported", top, second);
    setGuestErrno(c, ENOENT);
    c.ret(uint32_t(-1));
}

B32_THUNK(_getgid) { c.ret(getgid()); }
B32_THUNK(_getuid) { c.ret(getuid()); }
B32_THUNK(_getpid) { c.ret(uint32_t(getpid())); }
B32_THUNK(_getpgrp) { c.ret(uint32_t(getpgrp())); }
B32_THUNK(_getppid) { c.ret(uint32_t(getppid())); }
// pid_t setsid(void): a forked child (Xcode 2's _execChild) starts its own session before it execs a tool, and a
// daemon (Wine's server) before its main loop (noteForkChildWaits, spawn.cpp).
B32_THUNK(_setsid) {
    if (forkChild) forkChild->sessionStarted = true;
    c.ret(uint32_t(int32_t(setsid())));
}
// Games call ptrace(PT_DENY_ATTACH) to keep debuggers off (Sonic & All-Stars
// Racing Transformed, through dlsym); it succeeds and does nothing.
B32_THUNK(_ptrace) { c.ret(0); }
B32_THUNK(_getdtablesize) { c.ret(uint32_t(std::clamp(getdtablesize(), 0, 10240))); }  // as sysconf's _SC_OPEN_MAX

B32_THUNK(_time) {
    GuestAddr out = c.args.ptr();
    int32_t now = int32_t(std::time(nullptr));
    if (out) c.mem.write<int32_t>(out, now);
    c.ret(uint32_t(now));
}

#if defined(B32_GUEST_MAC)
// The guest's struct statfs (64-bit inode variant) has the host's layout: its
// 8-byte fields happen to sit at 8-byte-aligned offsets. Only little-endian
// guests have the $INODE64 symbols (PowerPC's SDKs never did), so the layout is
// never converted.
#if !defined(B32_GUEST_BIG_ENDIAN)
B32_THUNK(_statfs$INODE64) {
    const char *path = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::statfs(path, c.mem.ptr<struct statfs>(c.args.ptr()))));
}
#endif
// i386 Mac's plain struct statfs, 272 bytes: otype 0, oflags 2, bsize 4,
// iosize 8, blocks 12, bfree 16, bavail 20, files 24, ffree 28, fsid 32,
// owner 40, reserved1 44, type 46, flags 48, reserved2 52, fstypename[15] 60,
// mntonname[90] 75, mntfromname[90] 165.
B32_THUNK(_statfs) {
    const char *path = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    struct statfs st;
    int rc = ::statfs(path, &st);
    if (rc == 0) {
        std::memset(c.mem.ptr<uint8_t>(out), 0, 272);
        c.mem.write<int32_t>(out + 4, int32_t(st.f_bsize));
        c.mem.write<int32_t>(out + 8, int32_t(st.f_iosize));
        const uint64_t counts[] = {st.f_blocks, st.f_bfree, st.f_bavail, st.f_files, st.f_ffree};
        for (int i = 0; i < 5; i++) c.mem.write<int32_t>(out + 12 + i * 4, int32_t(std::min<uint64_t>(counts[i], INT32_MAX)));
        c.mem.write<int32_t>(out + 32, st.f_fsid.val[0]);
        c.mem.write<int32_t>(out + 36, st.f_fsid.val[1]);
        c.mem.write<uint32_t>(out + 40, st.f_owner);
        c.mem.write<int16_t>(out + 46, int16_t(st.f_type));
        c.mem.write<int32_t>(out + 48, int32_t(st.f_flags));
        strlcpy(c.mem.ptr<char>(out + 60), st.f_fstypename, 15);
        strlcpy(c.mem.ptr<char>(out + 75), st.f_mntonname, 90);
        strlcpy(c.mem.ptr<char>(out + 165), st.f_mntfromname, 90);
    }
    c.ret(uint32_t(rc));
}
#else
B32_THUNK(_statfs) {
    const char *path = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::statfs(path, c.mem.ptr<struct statfs>(c.args.ptr()))));
}
#endif

#if !defined(B32_GUEST_MAC)  // the Mac has the calls in posix.cpp
// Used for "don't back up" flags; nothing to back up from here.
B32_THUNK(_setxattr) { c.ret(0); }
#endif

// int sigaction(int sig, const struct sigaction *act, struct sigaction *oact):
// the guest's struct is { handler, sa_mask, sa_flags }. Handlers are only
// recorded; Cpu calls the SIGSEGV/SIGBUS one for guest faults, and SIGCHLD's is
// called as a child ends (spawn.cpp). No other signal is delivered.
namespace b32 { void watchChildEnds(Runtime &rt); }
B32_THUNK(_sigaction) {
    int sig = c.args.i32();
    GuestAddr act = c.args.ptr(), oact = c.args.ptr();
    Cpu::SignalAction old = Cpu::signalAction(sig);
    if (act) {
        Cpu::SignalAction action{c.mem.read<uint32_t>(act), c.mem.read<uint32_t>(act + 4), c.mem.read<uint32_t>(act + 8)};
        Cpu::setSignalAction(sig, action);
        if ((sig == SIGSEGV || sig == SIGBUS) && action.handler > 1)
            log("guest handles signal %d at 0x%08x", sig, action.handler);
        if (sig == SIGCHLD && action.handler > 1) b32::watchChildEnds(c.rt);
    }
    if (oact) {
        c.mem.write<uint32_t>(oact, old.handler);
        c.mem.write<uint32_t>(oact + 4, old.mask);
        c.mem.write<uint32_t>(oact + 8, old.flags);
    }
    c.ret(0);
}

// --- file descriptors -----------------------------------------------------------------------

// B32_TRACE_WRITES=N: what the program writes to descriptors N and above, logged as text (a program's own log file
// in a folder the run can't reach: Game Maker's runner writes YoYo70.log in the temporary folder).
B32_THUNK(_write) {
    int fd = c.args.i32();
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    static const char *traceFrom = getenv("B32_TRACE_WRITES");
    if (traceFrom && fd >= std::atoi(traceFrom))
        log("write(%d): %.*s", fd, int(std::min<uint32_t>(size, 2000)), c.mem.ptr<char>(buf));
    retErrno(c, ::write(fd, c.mem.ptr<void>(buf), size));
}
B32_THUNK(_read) {
    int fd = c.args.i32();
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    // A fork child runs while its parent waits (fork is vfork here, spawn.cpp), so an empty pipe stays empty: only the
    // parent could fill it. The read ends the child's input, as the parent's last close would. OpenLieroX's
    // teeStdoutInit forks a child that copies the pipe to a log until the end. Its parent then writes into the pipe
    // with no reader, and SIGPIPE is ignored so that such a write fails with EPIPE.
    if (forkChild) {
        struct stat st;
        pollfd ready = {fd, POLLIN, 0};
        if (::fstat(fd, &st) == 0 && S_ISFIFO(st.st_mode) && ::poll(&ready, 1, 0) == 0) {
            log("read(%d) in a fork child: an empty pipe the waiting parent alone can fill, read as its end", fd);
            ::signal(SIGPIPE, SIG_IGN);
            return c.ret(0);
        }
    }
    ssize_t n = ::read(fd, c.mem.ptr<void>(buf), size);
    int error = errno;
    if (getenv("B32_TRACE_FILES")) log("read(%d, %u) = %zd", fd, size, n);
    errno = error;
    retErrno(c, n);
}
// LibreOffice closes each file that is open as it starts, which were the log's and others of Bridge32's. The ones that were open before main, from the
// process that started this one, are the program's to close.
namespace {
constexpr int kMostDescriptors = 1024;
std::bitset<kMostDescriptors> openDescriptors() {
    std::bitset<kMostDescriptors> open;
    for (int fd = 3; fd < kMostDescriptors; fd++) open[size_t(fd)] = fcntl(fd, F_GETFD) != -1;
    return open;
}
const std::bitset<kMostDescriptors> inherited = openDescriptors();
std::bitset<kMostDescriptors> hosts;
}  // namespace
// A disk that is not a Mac's has the extended attributes of a file in one beside it, "._" and its name (AppleDouble, whose first word is 0x00051607). A Mac's disk
// has none unless they were copied to it from such a disk or an archive, and then they are files that no program expects in its folders. LibreOffice reads each
// file of its registry folder, and ended at the first of these. A listing leaves them out while the file they are for is there.
bool b32::isCompanionFile(int folder, const char *name) {
    if (name[0] != '.' || name[1] != '_' || !name[2]) return false;
    struct stat beside;
    if (::fstatat(folder, name + 2, &beside, AT_SYMLINK_NOFOLLOW) != 0) return false;
    const int fd = ::openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return false;
    const uint8_t magic[4] = {0x00, 0x05, 0x16, 0x07};
    uint8_t first[4] = {};
    const bool companion = ::read(fd, first, 4) == 4 && !std::memcmp(first, magic, 4);
    ::close(fd);
    return companion;
}
void b32::noteHostDescriptors() { hosts = openDescriptors() & ~inherited; }
bool b32::isHostDescriptor(int fd) { return fd >= 3 && fd < kMostDescriptors && hosts[size_t(fd)]; }
B32_THUNK(_close) {
    int fd = c.args.i32();
    if (isHostDescriptor(fd)) {
        setGuestErrno(c, EBADF);
        return c.ret(uint32_t(-1));
    }
    if (ForkChild *child = forkChild) {
        if (!child->hasDescriptor(fd)) {
            setGuestErrno(c, EBADF);
            return c.ret(uint32_t(-1));
        }
        child->closed.insert(fd);
        child->opened.erase(fd);
        return c.ret(uint32_t(posix_spawn_file_actions_addclose(&child->actions, fd) ? -1 : 0));
    }
    retErrno(c, ::close(fd));
}
// int pipe(int fds[2]): host descriptors, like every other.
B32_THUNK(_pipe) {
    GuestAddr out = c.args.ptr();
    int fds[2];
    int r = ::pipe(fds);
    if (r == 0) {
        c.mem.write<int32_t>(out, fds[0]);
        c.mem.write<int32_t>(out + 4, fds[1]);
    }
    c.ret(uint32_t(r));
}

// --- ctype ----------------------------------------------------------------------------------

B32_THUNK(___maskrune) {
    int32_t ch = c.args.i32();
    c.ret(uint32_t(__maskrune(ch, c.args.u32())));
}
B32_THUNK(___tolower) { c.ret(uint32_t(__tolower(c.args.i32()))); }
B32_THUNK(___toupper) { c.ret(uint32_t(__toupper(c.args.i32()))); }
B32_THUNK(_tolower) { c.ret(uint32_t(::tolower(c.args.i32()))); }
B32_THUNK(_toupper) { c.ret(uint32_t(::toupper(c.args.i32()))); }

// _RuneLocale for inline ctype macros, which index __runetype directly. Laid
// out for 32 bits: magic[8], encoding[32], two function pointers,
// invalid_rune, then the 256-entry runetype, maplower and mapupper tables.
namespace {
void writeRuneLocale(GuestMemory &mem, GuestAddr addr) {
    std::memcpy(mem.ptr<char>(addr), _DefaultRuneLocale.__magic, 8);
    std::memcpy(mem.ptr<char>(addr + 8), _DefaultRuneLocale.__encoding, 32);
    mem.write<int32_t>(addr + 48, _DefaultRuneLocale.__invalid_rune);
    for (int i = 0; i < 256; i++) {
        mem.write<uint32_t>(addr + 52 + i * 4, _DefaultRuneLocale.__runetype[i]);
        mem.write<int32_t>(addr + 52 + 1024 + i * 4, _DefaultRuneLocale.__maplower[i]);
        mem.write<int32_t>(addr + 52 + 2048 + i * 4, _DefaultRuneLocale.__mapupper[i]);
    }
}
} // namespace
B32_DATA(__DefaultRuneLocale, 4096) { writeRuneLocale(rt.mem(), addr); }
// _CurrentRuneLocale is a pointer to the locale in use: here a copy of the default one, kept after the pointer.
// Runtime Revolution reads through it at start (and writes into the table); bound to a function stub it read
// code bytes as a pointer and faulted (HTML Stripper, 5 December 2026).
B32_DATA(__CurrentRuneLocale, 16 + 4096) {
    rt.mem().write<uint32_t>(addr, addr + 16);
    writeRuneLocale(rt.mem(), addr + 16);
}

// --- strings ----------------------------------------------------------------------------------

B32_THUNK(_strcasecmp) {
    const char *a = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::strcasecmp(a, c.mem.cstr(c.args.ptr()))));
}
B32_THUNK(_strncasecmp) {
    const char *a = c.mem.cstr(c.args.ptr());
    const char *b = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::strncasecmp(a, b, c.args.u32())));
}
B32_THUNK(_strcspn) {
    const char *a = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(std::strcspn(a, c.mem.cstr(c.args.ptr()))));
}
B32_THUNK(_strspn) {
    const char *a = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(std::strspn(a, c.mem.cstr(c.args.ptr()))));
}
B32_THUNK(_strncat) {
    GuestAddr dst = c.args.ptr();
    const char *src = c.mem.cstr(c.args.ptr());
    std::strncat(c.mem.ptr<char>(dst), src, c.args.u32());
    c.ret(dst);
}
B32_THUNK(_bcopy) {
    GuestAddr src = c.args.ptr();
    GuestAddr dst = c.args.ptr();
    uint32_t size = c.args.u32();
    std::memmove(c.mem.ptr<void>(dst), c.mem.ptr<void>(src), size);
    c.cpu.hostWrote(dst, size);
}
B32_THUNK(_memset_pattern16) {
    GuestAddr dst = c.args.ptr();
    GuestAddr pattern = c.args.ptr();
    memset_pattern16(c.mem.ptr<void>(dst), c.mem.ptr<void>(pattern), c.args.u32());
}
B32_THUNK(_memset_pattern4) {
    GuestAddr dst = c.args.ptr();
    GuestAddr pattern = c.args.ptr();
    memset_pattern4(c.mem.ptr<void>(dst), c.mem.ptr<void>(pattern), c.args.u32());
}
B32_THUNK(_memset_pattern8) {
    GuestAddr dst = c.args.ptr();
    GuestAddr pattern = c.args.ptr();
    memset_pattern8(c.mem.ptr<void>(dst), c.mem.ptr<void>(pattern), c.args.u32());
}
B32_THUNK(_memchr) {
    GuestAddr s = c.args.ptr();
    int ch = c.args.i32();
    auto *found = static_cast<const char *>(std::memchr(c.mem.ptr<void>(s), ch, c.args.u32()));
    c.ret(found ? c.mem.guestAddrOf(found) : 0);
}

// int vfprintf(FILE *, const char *, va_list), etc.: the va_list is a pointer
// to the next stack word.
B32_THUNK(_vsnprintf) {
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    const char *format = c.mem.cstr(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    std::string s = formatGuest(c, format, va);
    if (size) {
        size_t n = std::min<size_t>(s.size(), size - 1);
        c.mem.copyIn(buf, s.data(), n);
        c.mem.write<char>(buf + uint32_t(n), '\0');
    }
    c.ret(uint32_t(s.size()));
}
// int vsnprintf_l(char *, size_t, locale_t, const char *, va_list): the locale is not used.
B32_THUNK(_vsnprintf_l) {
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    c.args.ptr();
    const char *format = c.mem.cstr(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    std::string s = formatGuest(c, format, va);
    if (size) {
        size_t n = std::min<size_t>(s.size(), size - 1);
        c.mem.copyIn(buf, s.data(), n);
        c.mem.write<char>(buf + uint32_t(n), '\0');
    }
    c.ret(uint32_t(s.size()));
}
B32_THUNK(_vsprintf) {
    GuestAddr buf = c.args.ptr();
    const char *format = c.mem.cstr(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    std::string s = formatGuest(c, format, va);
    c.mem.copyIn(buf, s.c_str(), s.size() + 1);
    c.ret(uint32_t(s.size()));
}
B32_THUNK(_vprintf) {
    const char *format = c.mem.cstr(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    std::string s = formatGuest(c, format, va);
    std::fwrite(s.data(), 1, s.size(), stdout);
    c.ret(uint32_t(s.size()));
}

// --- math (single precision in r0, doubles in r0:r1) ----------------------------------------

#define B32_MATHF1(name) \
    B32_THUNK(_##name) { c.retF32(::name(c.args.f32())); }
#define B32_MATHF2(name)               \
    B32_THUNK(_##name) {               \
        float a = c.args.f32();        \
        c.retF32(::name(a, c.args.f32())); \
    }
#define B32_MATH1(name) \
    B32_THUNK(_##name) { c.retF64(::name(c.args.f64())); }
#define B32_MATH2(name)                \
    B32_THUNK(_##name) {               \
        double a = c.args.f64();       \
        c.retF64(::name(a, c.args.f64())); \
    }
B32_MATHF1(acosf) B32_MATHF1(asinf) B32_MATHF1(atanf) B32_MATHF1(tanf) B32_MATHF1(floorf) B32_MATHF1(ceilf)
B32_MATHF1(roundf) B32_MATHF1(log10f) B32_MATHF1(logf) B32_MATHF1(expf) B32_MATHF1(fabsf) B32_MATHF1(truncf)
B32_MATHF2(powf) B32_MATHF2(fmodf) B32_MATHF2(copysignf) B32_MATHF2(fmaxf) B32_MATHF2(fminf)
B32_MATH1(floor) B32_MATH1(ceil) B32_MATH1(round) B32_MATH1(log) B32_MATH1(log10) B32_MATH1(exp) B32_MATH1(fabs)
B32_MATH1(tan) B32_MATH1(atan) B32_MATH1(acos) B32_MATH1(asin)
B32_MATH2(pow) B32_MATH2(fmod) B32_MATH2(atan2)
B32_MATHF1(log2f) B32_MATHF1(exp2f) B32_MATHF1(cbrtf) B32_MATHF1(sinhf) B32_MATHF1(coshf) B32_MATHF1(tanhf)
B32_MATHF1(log1pf) B32_MATHF1(expm1f) B32_MATHF1(rintf) B32_MATHF1(nearbyintf) B32_MATHF1(asinhf) B32_MATHF1(acoshf)
B32_MATHF1(atanhf) B32_MATHF2(hypotf)
B32_MATH1(log2) B32_MATH1(exp2) B32_MATH1(cbrt) B32_MATH1(sinh) B32_MATH1(cosh) B32_MATH1(tanh) B32_MATH1(trunc)
B32_MATH1(log1p) B32_MATH1(expm1) B32_MATH1(rint) B32_MATH1(nearbyint)
B32_MATH2(hypot) B32_MATH2(fmax) B32_MATH2(fmin) B32_MATH2(copysign)

// complex.h, on i386: a double complex comes back through a hidden pointer, a float complex in edx:eax (as clang compiles them for
// i386 Mac OS X). __mulsc3, __muldc3, __divsc3 and __divdc3 are the compiler's own multiplication and division (SpaghettiMazeMaker).
#if defined(B32_GUEST_I386)
namespace {
using Complex = std::complex<double>;
Complex complexArgument(Call &c) {
    const double real = c.args.f64();
    return {real, c.args.f64()};
}
Complex complexArgumentF(Call &c) {
    const float real = c.args.f32();
    return {real, c.args.f32()};
}
void complexResultF(Call &c, Complex z) {
    const float parts[2] = {float(z.real()), float(z.imag())};
    uint32_t words[2];
    std::memcpy(words, parts, 8);
    c.ret64(uint64_t(words[1]) << 32 | words[0]);
}
void writeComplex(Call &c, GuestAddr out, Complex z) {
    c.mem.write<double>(out, z.real());
    c.mem.write<double>(out + 8, z.imag());
}
}  // namespace
#define B32_COMPLEX(name, work)                                                   \
    B32_THUNK(_##name) {                                                          \
        StructResult out(c, 16);                                                  \
        const Complex z = complexArgument(c);                                     \
        writeComplex(c, out, work);                                               \
    }                                                                             \
    B32_THUNK(_##name##f) {                                                       \
        const Complex z = complexArgumentF(c);                                    \
        complexResultF(c, work);                                                  \
    }
B32_COMPLEX(cexp, std::exp(z)) B32_COMPLEX(clog, std::log(z)) B32_COMPLEX(csqrt, std::sqrt(z)) B32_COMPLEX(conj, std::conj(z))
B32_COMPLEX(cproj, std::proj(z)) B32_COMPLEX(csin, std::sin(z)) B32_COMPLEX(ccos, std::cos(z)) B32_COMPLEX(ctan, std::tan(z))
B32_COMPLEX(csinh, std::sinh(z)) B32_COMPLEX(ccosh, std::cosh(z)) B32_COMPLEX(ctanh, std::tanh(z)) B32_COMPLEX(casin, std::asin(z))
B32_COMPLEX(cacos, std::acos(z)) B32_COMPLEX(catan, std::atan(z))
#undef B32_COMPLEX
#define B32_COMPLEX_REAL(name, work)                                              \
    B32_THUNK(_##name) {                                                          \
        const Complex z = complexArgument(c);                                     \
        c.retF64(work);                                                           \
    }                                                                             \
    B32_THUNK(_##name##f) {                                                       \
        const Complex z = complexArgumentF(c);                                    \
        c.retF32(float(work));                                                    \
    }
B32_COMPLEX_REAL(cabs, std::abs(z)) B32_COMPLEX_REAL(carg, std::arg(z)) B32_COMPLEX_REAL(creal, z.real()) B32_COMPLEX_REAL(cimag, z.imag())
#undef B32_COMPLEX_REAL
#define B32_COMPLEX_TWO(plain, single, work)                                      \
    B32_THUNK(plain) {                                                            \
        StructResult out(c, 16);                                                  \
        const Complex z = complexArgument(c), w = complexArgument(c);             \
        writeComplex(c, out, work);                                               \
    }                                                                             \
    B32_THUNK(single) {                                                           \
        const Complex z = complexArgumentF(c), w = complexArgumentF(c);           \
        complexResultF(c, work);                                                  \
    }
B32_COMPLEX_TWO(_cpow, _cpowf, std::pow(z, w))
B32_COMPLEX_TWO(___muldc3, ___mulsc3, z * w)
B32_COMPLEX_TWO(___divdc3, ___divsc3, z / w)
#undef B32_COMPLEX_TWO
#endif

// void swab(const void *from, void *to, ssize_t length): each pair of bytes the other way round.
B32_THUNK(_swab) {
    const GuestAddr from = c.args.ptr(), to = c.args.ptr();
    const int32_t length = c.args.i32();
    for (int32_t at = 0; at + 1 < length; at += 2) {
        const uint8_t first = c.mem.read<uint8_t>(from + uint32_t(at)), second = c.mem.read<uint8_t>(from + uint32_t(at) + 1);
        c.mem.write<uint8_t>(to + uint32_t(at), second);
        c.mem.write<uint8_t>(to + uint32_t(at) + 1, first);
    }
}
B32_THUNK(_lroundf) { c.ret(uint32_t(int32_t(std::lround(c.args.f32())))); }
B32_THUNK(_lround) { c.ret(uint32_t(int32_t(std::lround(c.args.f64())))); }
B32_THUNK(_llround) { c.ret64(uint64_t(std::llround(c.args.f64()))); }
B32_THUNK(_ilogb) { c.ret(uint32_t(std::ilogb(c.args.f64()))); }
B32_THUNK(_remainder) {
    double x = c.args.f64();
    c.retF64(std::remainder(x, c.args.f64()));
}

// struct tm *localtime_r(const time_t *, struct tm *) and gmtime_r: time_t is
// 32-bit, and the guest's struct tm is nine ints, then long tm_gmtoff and
// char *tm_zone (44 bytes).
namespace {
void timeToGuestTm(Call &c, bool local) {
    time_t t = c.mem.read<int32_t>(c.args.ptr());
    GuestAddr out = c.args.ptr();
    struct tm r;
    if (!(local ? ::localtime_r(&t, &r) : ::gmtime_r(&t, &r))) {
        c.ret(0);
        return;
    }
    const int32_t ints[] = {r.tm_sec, r.tm_min, r.tm_hour, r.tm_mday, r.tm_mon, r.tm_year, r.tm_wday, r.tm_yday, r.tm_isdst};
    c.mem.writeWords(out, ints, sizeof ints);
    c.mem.write<int32_t>(out + 36, int32_t(r.tm_gmtoff));
    c.mem.write<uint32_t>(out + 40, r.tm_zone ? c.rt.internString(r.tm_zone) : 0);
    c.ret(out);
}
}  // namespace
B32_THUNK(_localtime_r) { timeToGuestTm(c, true); }
B32_THUNK(_gmtime_r) { timeToGuestTm(c, false); }
// char *asctime(const struct tm *): "Thu Nov 16 20:57:54 2026\n" from the guest's tm.
B32_THUNK(_asctime) {
    GuestAddr tm = c.args.ptr();
    struct ::tm host = {};
    const int32_t ints[9] = {c.mem.read<int32_t>(tm),         c.mem.read<int32_t>(tm + 4), c.mem.read<int32_t>(tm + 8),
                             c.mem.read<int32_t>(tm + 12),    c.mem.read<int32_t>(tm + 16), c.mem.read<int32_t>(tm + 20),
                             c.mem.read<int32_t>(tm + 24), c.mem.read<int32_t>(tm + 28), c.mem.read<int32_t>(tm + 32)};
    host.tm_sec = ints[0];  host.tm_min = ints[1];  host.tm_hour = ints[2];  host.tm_mday = ints[3];
    host.tm_mon = ints[4];  host.tm_year = ints[5]; host.tm_wday = ints[6];  host.tm_yday = ints[7];
    host.tm_isdst = ints[8];
    const char *text = ::asctime(&host);
    c.ret(text ? c.rt.internString(text) : 0);
}
// char *ctime(const time_t *): asctime of the local time, from the guest's 32-bit time_t (Tumblebugs' log).
B32_THUNK(_ctime) {
    GuestAddr clock = c.args.ptr();
    time_t t = clock ? time_t(c.mem.read<int32_t>(clock)) : 0;
    struct ::tm local = {};
    const char *text = ::localtime_r(&t, &local) ? ::asctime(&local) : nullptr;
    c.ret(text ? c.rt.internString(text) : 0);
}
B32_THUNK(_modff) {
    float x = c.args.f32();
    GuestAddr ip = c.args.ptr();
    float whole;
    float frac = std::modf(x, &whole);
    c.mem.write<float>(ip, whole);
    c.retF32(frac);
}
B32_THUNK(_modf) {
    double x = c.args.f64();
    GuestAddr ip = c.args.ptr();
    double whole;
    double frac = std::modf(x, &whole);
    c.mem.write<double>(ip, whole);
    c.retF64(frac);
}
B32_THUNK(_frexp) {
    double x = c.args.f64();
    GuestAddr exp = c.args.ptr();
    int e;
    double m = std::frexp(x, &e);
    c.mem.write<int32_t>(exp, e);
    c.retF64(m);
}
B32_THUNK(_frexpf) {
    float x = c.args.f32();
    GuestAddr exp = c.args.ptr();
    int e;
    float m = std::frexp(x, &e);
    c.mem.write<int32_t>(exp, e);
    c.retF32(m);
}
B32_THUNK(_ldexp) {
    double x = c.args.f64();
    c.retF64(std::ldexp(x, c.args.i32()));
}

B32_THUNK(_arc4random) { c.ret(arc4random()); }
B32_THUNK(_arc4random_uniform) { c.ret(arc4random_uniform(c.args.u32())); }

// --- qsort with a guest comparator -------------------------------------------------------------

// void qsort(void *base, size_t nel, size_t width, int (*compar)(const void *, const void *))
namespace {
// Sorts indexes with the guest comparing elements in place, then permutes: a stable sort.
void sortGuest(Call &c, GuestAddr base, uint32_t count, uint32_t width, GuestAddr compare) {
    if (count < 2) return;
    std::vector<uint32_t> order(count);
    for (uint32_t i = 0; i < count; i++) order[i] = i;
    std::stable_sort(order.begin(), order.end(), [&](uint32_t a, uint32_t b) {
        return int32_t(c.cpu.call(compare, {base + a * width, base + b * width})) < 0;
    });
    std::vector<uint8_t> sorted(size_t(count) * width);
    for (uint32_t i = 0; i < count; i++) std::memcpy(&sorted[i * width], c.mem.ptr<uint8_t>(base + order[i] * width), width);
    c.mem.copyIn(base, sorted.data(), sorted.size());
}
}  // namespace
B32_THUNK(_qsort) {
    GuestAddr base = c.args.ptr();
    uint32_t count = c.args.u32(), width = c.args.u32();
    sortGuest(c, base, count, width, c.args.ptr());
}
// int mergesort(void *base, size_t count, size_t width, int (*compare)(const void *, const void *)), and heapsort:
// the stable sort above; 0, or -1 with EINVAL for a width of 0, or for mergesort one smaller than half a pointer,
// 2 bytes on i386 (mergesort(3)) (QtWebKit in Algodoo).
B32_THUNK(_mergesort) {
    GuestAddr base = c.args.ptr();
    uint32_t count = c.args.u32(), width = c.args.u32();
    GuestAddr compare = c.args.ptr();
    if (width < 2) {
        setGuestErrno(c, EINVAL);
        return c.ret(uint32_t(-1));
    }
    sortGuest(c, base, count, width, compare);
    c.ret(0);
}
B32_THUNK(_heapsort) {
    GuestAddr base = c.args.ptr();
    uint32_t count = c.args.u32(), width = c.args.u32();
    GuestAddr compare = c.args.ptr();
    if (!width) {
        setGuestErrno(c, EINVAL);
        return c.ret(uint32_t(-1));
    }
    sortGuest(c, base, count, width, compare);
    c.ret(0);
}

// --- CommonCrypto digests (data and result stay in guest memory) --------------------------------

B32_THUNK(_CC_MD5) {
    GuestAddr data = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr md = c.args.ptr();
    CC_MD5(c.mem.ptr<void>(data), length, c.mem.ptr<unsigned char>(md));
    c.ret(md);
}
B32_THUNK(_CC_SHA1) {
    GuestAddr data = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr md = c.args.ptr();
    CC_SHA1(c.mem.ptr<void>(data), length, c.mem.ptr<unsigned char>(md));
    c.ret(md);
}
B32_THUNK(_CC_SHA256) {
    GuestAddr data = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr md = c.args.ptr();
    CC_SHA256(c.mem.ptr<void>(data), length, c.mem.ptr<unsigned char>(md));
    c.ret(md);
}

// Incremental digests: CC_MD5_CTX and CC_SHA256_CTX are the same size on both
// sides, and only these three thunks ever touch one, so the host works on the
// guest's context in place whatever its byte order.
#define B32_CC_DIGEST(name, Ctx)                                                           \
    B32_THUNK(_CC_##name##_Init) { c.ret(uint32_t(CC_##name##_Init(static_cast<Ctx *>(c.mem.ptr<void>(c.args.ptr()))))); } \
    B32_THUNK(_CC_##name##_Update) {                                                       \
        auto *ctx = static_cast<Ctx *>(c.mem.ptr<void>(c.args.ptr()));                     \
        GuestAddr data = c.args.ptr();                                                     \
        c.ret(uint32_t(CC_##name##_Update(ctx, c.mem.ptr<void>(data), c.args.u32())));     \
    }                                                                                      \
    B32_THUNK(_CC_##name##_Final) {                                                        \
        auto *md = c.mem.ptr<unsigned char>(c.args.ptr());                                 \
        c.ret(uint32_t(CC_##name##_Final(md, static_cast<Ctx *>(c.mem.ptr<void>(c.args.ptr()))))); \
    }
B32_CC_DIGEST(MD5, CC_MD5_CTX)
B32_CC_DIGEST(SHA256, CC_SHA256_CTX)

// --- odds and ends ---------------------------------------------------------------------------

// Page-aligned allocation from the guest heap.
B32_THUNK(_valloc) {
    uint32_t size = c.args.u32();
    c.ret(c.heap.alloc(size, 4096));
}

B32_THUNK(_lrint) { c.ret(uint32_t(int32_t(std::lrint(c.args.f64())))); }
B32_THUNK(_lrintf) { c.ret(uint32_t(int32_t(std::lrint(c.args.f32())))); }
B32_THUNK(_srandomdev) { ::srandomdev(); }

// int getrusage(int who, struct rusage *): two 32-bit timevals and fourteen longs.
B32_THUNK(_getrusage) {
    int who = c.args.i32();
    GuestAddr out = c.args.ptr();
    struct rusage usage{};
    int r = ::getrusage(who, &usage);
    if (r == 0 && out) {
        int32_t words[18] = {int32_t(usage.ru_utime.tv_sec), usage.ru_utime.tv_usec, int32_t(usage.ru_stime.tv_sec),
                             usage.ru_stime.tv_usec, int32_t(usage.ru_maxrss)};
        const long rest[] = {usage.ru_ixrss, usage.ru_idrss, usage.ru_isrss, usage.ru_minflt, usage.ru_majflt,
                             usage.ru_nswap, usage.ru_inblock, usage.ru_oublock, usage.ru_msgsnd, usage.ru_msgrcv,
                             usage.ru_nsignals, usage.ru_nvcsw, usage.ru_nivcsw};
        for (int i = 0; i < 13; i++) words[5 + i] = int32_t(rest[i]);
        c.mem.writeWords(out, words, sizeof words);
    }
    c.ret(uint32_t(r));
}

// size_t confstr(int name, char *buf, size_t len)
B32_THUNK(_confstr) {
    int name = c.args.i32();
    GuestAddr buf = c.args.ptr();
    uint32_t len = c.args.u32();
    c.ret(uint32_t(::confstr(name, buf ? c.mem.ptr<char>(buf) : nullptr, len)));
}

B32_THUNK(_mach_error) {
    const char *message = c.mem.cstr(c.args.ptr());
    log("mach_error: %s %s", message, ::mach_error_string(c.args.i32()));
}
// Scheduling hints for guest threads aren't passed on.
B32_THUNK(_thread_policy_set) { c.ret(0); }
// kern_return_t thread_policy_get(thread, flavor, policy_info, mach_msg_type_number_t *count, boolean_t *get_default):
// the defaults (RezLib looks it up beside thread_policy_set).
B32_THUNK(_thread_policy_get) {
    c.args.u32();
    c.args.u32();
    c.args.ptr();
    c.args.ptr();
    if (GuestAddr isDefault = c.args.ptr()) c.mem.write<uint32_t>(isDefault, 1);
    c.ret(0);
}
// Guest memory isn't described by host VM regions; engines asking for their
// own stack bounds fall back to pthread_get_stackaddr_np.
B32_THUNK(_vm_region_64) { c.ret(1 /* KERN_INVALID_ADDRESS */); }

// Guest threads run with the host's scheduling.
B32_THUNK(_pthread_attr_setschedpolicy) { c.ret(0); }

// bool OSAtomicTestAndSet[Barrier](uint32_t n, volatile void *address) and the
// Clear forms: bit n counts from the top bit of the first byte.
namespace {
uint32_t testAndChangeBit(Call &c, bool set) {
    uint32_t n = c.args.u32();
    GuestAddr address = c.args.ptr();
    auto *byte = c.mem.ptr<uint8_t>(address + (n >> 3));
    uint8_t mask = uint8_t(0x80u >> (n & 7));
    std::atomic_ref<uint8_t> value(*byte);
    uint8_t old = set ? value.fetch_or(mask) : value.fetch_and(uint8_t(~mask));
    return (old & mask) != 0;
}
}  // namespace
B32_THUNK(_OSAtomicTestAndSet) { c.ret(testAndChangeBit(c, true)); }
B32_THUNK(_OSAtomicTestAndSetBarrier) { c.ret(testAndChangeBit(c, true)); }
B32_THUNK(_OSAtomicTestAndClear) { c.ret(testAndChangeBit(c, false)); }
B32_THUNK(_OSAtomicTestAndClearBarrier) { c.ret(testAndChangeBit(c, false)); }

// --- more of libSystem (Angry Birds Friends) ------------------------------------------------

// int atexit_b(void (^)(void)): guest exit handlers aren't run.
B32_THUNK(_atexit_b) { c.ret(0); }
B32_THUNK(_getegid) { c.ret(getegid()); }
B32_THUNK(_srand48) { ::srand48(c.args.i32()); }
B32_THUNK(_drand48) { c.retF64(::drand48()); }
B32_THUNK(___isnand) { c.ret(std::isnan(c.args.f64()) ? 1 : 0); }
// int finite(double): the BSD name (Sam & Max 301 checks its timings with it).
B32_THUNK(_finite) { c.ret(std::isfinite(c.args.f64()) ? 1 : 0); }
B32_THUNK(___isfinited) { c.ret(std::isfinite(c.args.f64()) ? 1 : 0); }
B32_THUNK(___isnanf) { c.ret(std::isnan(c.args.f32()) ? 1 : 0); }
// The other checks of i386 math.h, for float (f), double (d) and long double (no letter). Trine stopped on __isinff.
B32_THUNK(___isinff) { c.ret(std::isinf(c.args.f32()) ? 1 : 0); }
B32_THUNK(___isinfd) { c.ret(std::isinf(c.args.f64()) ? 1 : 0); }
B32_THUNK(___isinf) { c.ret(std::isinf(c.args.longDouble()) ? 1 : 0); }
B32_THUNK(___isnan) { c.ret(std::isnan(c.args.longDouble()) ? 1 : 0); }
B32_THUNK(___isfinitef) { c.ret(std::isfinite(c.args.f32()) ? 1 : 0); }
B32_THUNK(___isfinite) { c.ret(std::isfinite(c.args.longDouble()) ? 1 : 0); }
B32_THUNK(___isnormalf) { c.ret(std::isnormal(c.args.f32()) ? 1 : 0); }
B32_THUNK(___isnormald) { c.ret(std::isnormal(c.args.f64()) ? 1 : 0); }
B32_THUNK(___isnormal) { c.ret(std::isnormal(c.args.longDouble()) ? 1 : 0); }
B32_THUNK(_logbf) { c.retF32(std::logb(c.args.f32())); }
// kern_return_t mach_wait_until(uint64_t deadline): in mach_absolute_time units.
B32_THUNK(_mach_wait_until) { c.ret(::mach_wait_until(b32::hostTime(c.args.u64()))); }
// Condition variables carry no attributes the guest can set.
B32_THUNK(_pthread_condattr_init) { c.ret(0); }
B32_THUNK(_pthread_condattr_destroy) { c.ret(0); }
// long pathconf(const char *, int): long is 32-bit in the guest.
B32_THUNK(_pathconf) {
    const char *path = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(int32_t(::pathconf(path, c.args.i32()))));
}
// char *if_indextoname(unsigned, char *name): name holds IF_NAMESIZE bytes.
B32_THUNK(_if_indextoname) {
    unsigned index = c.args.u32();
    GuestAddr name = c.args.ptr();
    c.ret(::if_indextoname(index, c.mem.ptr<char>(name)) ? name : 0);
}
// clock_t clock(void): a 32-bit count of CLOCKS_PER_SEC (1,000,000) ticks in the guest.
B32_THUNK(_clock) { c.ret(uint32_t(::clock())); }
