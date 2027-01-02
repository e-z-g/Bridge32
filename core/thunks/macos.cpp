// libSystem calls that only Mac apps use, or that iOS apps were kept from
// (Mono's runtime, SDL and friends on the i386 guest).

#include "Thunks.h"
#include "core/mem/Layout.h"
#if !defined(B32_GUEST_PPC)
#include "core/arch/i386/X86Cpu.h"
#endif

#include "Discs.h"
#include "Threads.h"

#include "core/Log.h"
#include "core/Runtime.h"

#include <libproc.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <mach/mach_time.h>
#include <sys/time.h>
#include <atomic>
#include <unistd.h>

#include <cmath>
#include <string>
#include <array>
#include <deque>
#include <thread>
#include <vector>
#include <functional>
#include <grp.h>
#include <iconv.h>
#include <mach/mach.h>
#include <mach/semaphore.h>
#include <servers/bootstrap.h>
#include <netdb.h>
#include <notify.h>
#include <pwd.h>
#include <signal.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/ipc.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <dirent.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#include <cerrno>
#include <cstdlib>
#include <algorithm>
#include <cstring>
#include <chrono>
#include <pthread.h>
#include <condition_variable>
#include <atomic>
#include <map>
#include <mutex>
#include <ctime>
#include <unordered_map>
#include <set>

using namespace b32;

extern char **environ;


// --- Mach: Mono's exception port. Guest faults reach it as signals instead, so
// the port is real but nothing is ever sent to it, and its thread just waits. ----

B32_THUNK(_mach_port_allocate) {
    c.args.u32();
    uint32_t right = c.args.u32();
    GuestAddr out = c.args.ptr();
    mach_port_name_t name = 0;
    kern_return_t kr = ::mach_port_allocate(mach_task_self(), right, &name);
    c.mem.write<uint32_t>(out, name);
    c.ret(kr);
}
// SBCL's exception ports (xiotank, Thopter, sanctuary): each thread gets a receive right named for its thread
// structure (mach_port_allocate_name), a send right, a place in a port set and the thread's EXC_BAD_ACCESS
// exceptions, and a thread serves the set with mach_msg_server. Guest faults reach the guest as signals here, so the
// names are the guest's alone, with no host port behind them, every call on them succeeds and nothing is ever sent:
// mach_msg_server waits for good.
std::mutex guestPortsLock;
std::set<uint32_t> guestPortNames;
bool isGuestPortName(uint32_t name) {
    std::lock_guard guard(guestPortsLock);
    return guestPortNames.count(name) != 0;
}
// kern_return_t mach_port_allocate_name(ipc_space_t, mach_port_right_t, mach_port_name_t name)
B32_THUNK(_mach_port_allocate_name) {
    c.args.u32();
    c.args.u32();
    uint32_t name = c.args.u32();
    std::lock_guard guard(guestPortsLock);
    c.ret(guestPortNames.insert(name).second ? KERN_SUCCESS : KERN_NAME_EXISTS);
}
// kern_return_t mach_port_set_attributes(ipc_space_t, mach_port_name_t, mach_port_flavor_t, mach_port_info_t, mach_msg_type_number_t): the
// length of the port's queue (MACH_PORT_LIMITS_INFO, one word) is set on the host's port. Any other is taken as set.
B32_THUNK(_mach_port_set_attributes) {
    c.args.u32();
    const uint32_t name = c.args.u32();
    const int flavor = c.args.i32();
    const GuestAddr info = c.args.ptr();
    if (flavor != MACH_PORT_LIMITS_INFO || !info || isGuestPortName(name)) return c.ret(KERN_SUCCESS);
    mach_port_limits limits{c.mem.read<uint32_t>(info)};
    c.ret(::mach_port_set_attributes(mach_task_self(), name, flavor, reinterpret_cast<mach_port_info_t>(&limits), MACH_PORT_LIMITS_INFO_COUNT));
}
B32_THUNK(_mach_port_insert_right) {
    c.args.u32();
    uint32_t name = c.args.u32(), poly = c.args.u32();
    uint32_t type = c.args.u32();
    if (isGuestPortName(name)) return c.ret(KERN_SUCCESS);
    c.ret(::mach_port_insert_right(mach_task_self(), name, poly, type));
}
// kern_return_t mach_port_move_member(ipc_space_t, mach_port_name_t member, mach_port_name_t after)
B32_THUNK(_mach_port_move_member) {
    c.args.u32();
    uint32_t member = c.args.u32(), after = c.args.u32();
    if (isGuestPortName(member)) return c.ret(KERN_SUCCESS);
    c.ret(::mach_port_move_member(mach_task_self(), member, after));
}
// kern_return_t thread_set_exception_ports(thread, mask, port, behavior, flavor): the thread's faults and invalid
// instructions in the mask go to the port's server (X86Cpu::raiseMachException) once one runs.
B32_THUNK(_thread_set_exception_ports) {
    uint32_t thread = c.args.u32(), mask = c.args.u32(), port = c.args.u32();
#if !defined(B32_GUEST_PPC)
    machexc::setThreadPort(thread, mask, port);
#else
    (void)thread, (void)mask, (void)port;
#endif
    c.ret(KERN_SUCCESS);
}
#if !defined(B32_GUEST_PPC)
// int i386_set_ldt(int start_sel, const union ldt_entry *descs, int num_sels): the descriptors go into the process's
// LDT (layout::kLdtBase), which every guest thread's LDTR points at; LDT_AUTO_ALLOC (-1) takes the first free run of
// slots from 1, and a null descs frees them. The result is the first slot. SBCL built with threads gives each thread
// a data segment based at its thread structure and loads its selector into %fs (Thopter).
namespace {
std::mutex ldtLock;
std::vector<bool> ldtUsed(layout::kLdtEntries, false);
}  // namespace
B32_THUNK(_i386_set_ldt) {
    int32_t start = c.args.i32();
    GuestAddr descs = c.args.ptr();
    int32_t count = c.args.i32();
    std::lock_guard guard(ldtLock);
    if (count <= 0 || count > int32_t(layout::kLdtEntries)) {
        setGuestErrno(c, EINVAL);
        return c.ret(uint32_t(-1));
    }
    if (!c.mem.isMapped(layout::kLdtBase)) c.mem.map(layout::kLdtBase, layout::kLdtEntries * 8);
    if (start == -1) {
        start = 0;
        for (int32_t i = 1; i + count <= int32_t(layout::kLdtEntries) && !start; i++) {
            bool free = true;
            for (int32_t j = 0; j < count && free; j++) free = !ldtUsed[i + j];
            if (free) start = i;
        }
        if (!start) {
            setGuestErrno(c, ENOMEM);
            return c.ret(uint32_t(-1));
        }
    }
    if (start < 0 || start + count > int32_t(layout::kLdtEntries)) {
        setGuestErrno(c, EINVAL);
        return c.ret(uint32_t(-1));
    }
    for (int32_t i = 0; i < count; i++) {
        uint64_t d = descs ? c.mem.read<uint64_t>(descs + i * 8) : 0;
        c.mem.write<uint64_t>(layout::kLdtBase + (start + i) * 8, d);
        ldtUsed[start + i] = descs != 0;
    }
    c.ret(uint32_t(start));
}
#endif
// mach_msg_return_t mach_msg_server(demux, max_size, rcv_name, options): with exc_server as the demux, the program's
// catch_exception_raise serves its exceptions, called on the faulting thread itself; this thread just waits.
B32_THUNK(_mach_msg_server) {
#if !defined(B32_GUEST_PPC)
    if (GuestAddr handler = c.rt.lookUp("_catch_exception_raise")) {
        machexc::setServer(handler);
        log("mach_msg_server: exceptions go to catch_exception_raise at 0x%08x", handler);
    }
#endif
    for (;;) pause();
}
// kern_return_t thread_set_state(thread, flavor, state, count): a thread whose exception is being handled goes on
// from the state given; any other thread is not changed.
B32_THUNK(_thread_set_state) {
    uint32_t thread = c.args.u32();
    int flavor = c.args.i32();
    GuestAddr state = c.args.ptr();
    uint32_t count = c.args.u32();
    if (machLinkThreadCall(c, kLinkThreadSetState, thread, uint32_t(flavor), state, count)) return;
#if !defined(B32_GUEST_PPC)
    if (machexc::setState(c.mem, thread, flavor, state, count)) return c.ret(KERN_SUCCESS);
#else
    (void)thread, (void)flavor, (void)state, (void)count;
#endif
    log("thread_set_state(0x%x, flavor %d): not a thread in an exception", thread, flavor);
    c.ret(KERN_INVALID_ARGUMENT);
}
B32_THUNK(_task_set_exception_ports) { c.ret(KERN_SUCCESS); }
// kern_return_t task_get_exception_ports(task, mask, masks[], *count, handlers[], behaviors[], flavors[]): none set
// (OmniCrashCatcher keeps them to pass exceptions on, and raises when the call fails).
B32_THUNK(_task_get_exception_ports) {
    c.args.u32();
    c.args.u32();
    c.args.ptr();
    if (GuestAddr count = c.args.ptr()) c.mem.write<uint32_t>(count, 0);
    c.ret(KERN_SUCCESS);
}
// mach_msg_return_t mach_msg(msg, option, send_size, rcv_size, rcv_name, timeout, notify). For a big-endian guest the
// header's six words are put in the host's order for the call and back after it; a body is passed as it is (a
// complex message's descriptors are not converted: no guest has sent one).
B32_THUNK(_mach_msg) {
    GuestAddr at = c.args.ptr();
    auto *msg = static_cast<mach_msg_header_t *>(c.mem.ptr<void>(at));
    uint32_t option = c.args.u32(), sendSize = c.args.u32(), receiveSize = c.args.u32(), name = c.args.u32();
    uint32_t timeout = c.args.u32(), notify = c.args.u32();
    // A message for another guest process's port (machlink.cpp).
    int32_t linked;
    if ((option & MACH_SEND_MSG) && !(option & MACH_RCV_MSG) && machLinkSend(c, at, linked)) return c.ret(uint32_t(linked));
#if defined(B32_GUEST_BIG_ENDIAN)
    auto *words = reinterpret_cast<uint32_t *>(msg);
    for (int i = 0; i < 6; i++) words[i] = __builtin_bswap32(words[i]);
    mach_msg_return_t r = ::mach_msg(msg, option, sendSize, receiveSize, name, timeout, notify);
    for (int i = 0; i < 6; i++) words[i] = __builtin_bswap32(words[i]);
    c.ret(r);
#else
    c.ret(::mach_msg(msg, option, sendSize, receiveSize, name, timeout, notify));
#endif
}
B32_THUNK(_exc_server) { c.ret(0); }
B32_THUNK(_task_for_pid) {
    c.args.u32();
    c.args.u32();
    c.mem.write<uint32_t>(c.args.ptr(), mach_task_self());
    c.ret(KERN_SUCCESS);
}
// kern_return_t semaphore_timedwait(semaphore_t, mach_timespec_t)
B32_THUNK(_semaphore_timedwait) {
    uint32_t semaphore = c.args.u32();
    mach_timespec_t wait;
    wait.tv_sec = c.args.u32();
    wait.tv_nsec = c.args.i32();
    c.ret(::semaphore_timedwait(semaphore, wait));
}

// --- odds and ends ------------------------------------------------------------------------

B32_THUNK(___bzero) {
    GuestAddr p = c.args.ptr();
    std::memset(c.mem.ptr<void>(p), 0, c.args.u32());
}
// int raise(int sig): as kill(getpid(), sig) below, so a handler of the guest's runs; logged, as a signal with no
// handler ends the process with nothing else said.
B32_THUNK(_raise) {
    int sig = c.args.i32();
    log("guest raised signal %d from 0x%08x", sig, c.cpu.returnAddress());
    if (sig > 0 && sig < 32) {
        GuestAddr handler = Cpu::signalAction(sig).handler;
        if (handler == 1 || c.cpu.deliverSignal(sig)) return c.ret(0);
    }
    c.ret(uint32_t(::raise(sig)));
}
// The guest's rounding state belongs to the emulated FPU, which stays at the default.
B32_THUNK(_fegetenv) { c.ret(0); }
B32_THUNK(_fesetenv) { c.ret(0); }
B32_THUNK(_fesetround) { c.ret(0); }
// int fetestexcept(int excepts): the guest's floating-point exception flags aren't kept (fegetenv and fesetenv above
// do nothing), so none is reported raised.
// int feclearexcept(int): the guest's floating-point flags aren't kept, as fetestexcept reports none (Gridlock).
B32_THUNK(_feclearexcept) { c.ret(0); }
B32_THUNK(_fetestexcept) { c.ret(0); }
B32_THUNK(_fegetround) { c.ret(0); }

// --- processes --------------------------------------------------------------------------

// int dup(int): in a fork child the copy is made in the program it starts, at the lowest number free there, as dup2's is. LiveCode's shell
// closes 0, 1 and 2 and puts its pipes there with dup, and the copies were the parent's: the shell had no output, and the pipe never ended.
B32_THUNK(_dup) {
    const int fd = c.args.i32();
    ForkChild *child = forkChild;
    if (!child) return retErrno(c, ::dup(fd));
    if (!child->hasDescriptor(fd)) {
        setGuestErrno(c, EBADF);
        return c.ret(uint32_t(-1));
    }
    int lowest = 0;
    while (child->hasDescriptor(lowest)) lowest++;
    child->opened.insert(lowest);
    child->closed.erase(lowest);
    c.ret(posix_spawn_file_actions_adddup2(&child->actions, fd, lowest) ? uint32_t(-1) : uint32_t(lowest));
}
B32_THUNK(_dup2) {
    int a = c.args.i32(), b = c.args.i32();
    if (ForkChild *child = forkChild) {
        if (!child->hasDescriptor(a)) {
            setGuestErrno(c, EBADF);
            return c.ret(uint32_t(-1));
        }
        if (a == b) return c.ret(uint32_t(b));
        child->opened.insert(b);
        child->closed.erase(b);
        return c.ret(posix_spawn_file_actions_adddup2(&child->actions, a, b) ? uint32_t(-1) : uint32_t(b));
    }
    retErrno(c, ::dup2(a, b));
}
// struct rlimit is two 64-bit rlim_t in the 32-bit ABI too.
B32_THUNK(_getrlimit) {
    int resource = c.args.i32();
    GuestAddr out = c.args.ptr();
    struct rlimit limit {};
    int result = ::getrlimit(resource, &limit);
    if (result == 0 && out) {
        if (resource == RLIMIT_NOFILE) limit.rlim_cur = std::min<rlim_t>(limit.rlim_cur, 10240);  // as sysconf's _SC_OPEN_MAX
        c.mem.write<uint64_t>(out, limit.rlim_cur);
        c.mem.write<uint64_t>(out + 8, limit.rlim_max);
    }
    retErrno(c, result);
}
B32_THUNK(_setrlimit) {
    int resource = c.args.i32();
    GuestAddr in = c.args.ptr();
    struct rlimit limit {c.mem.read<uint64_t>(in), c.mem.read<uint64_t>(in + 8)};
    retErrno(c, ::setrlimit(resource, &limit));
}
// A signal to this process that the guest has a handler for runs that handler (Cpu::deliverSignal) rather
// than reaching the host, where only the default action would happen.
B32_THUNK(_kill) {
    pid_t pid = c.args.i32();
    int sig = c.args.i32();
    if ((pid == getpid() || pid == 0) && sig > 0 && sig < 32) {
        GuestAddr handler = Cpu::signalAction(sig).handler;
        if (handler == 1 || c.cpu.deliverSignal(sig)) {
            c.ret(0);
            return;
        }
    }
    // Only this process and its own children are signalled on the host. kill(-1, sig) reaches every process
    // of the user and a negative pid a whole process group: HTML Stripper (Runtime Revolution) sent SIGKILL
    // to -1 on 5 December 2026 and ended Terminal, Claude and about sixty other programs. Anything else is
    // refused with EPERM and logged. kill(0, sig), the guest's own process group, goes to this process alone,
    // and signal 0 (does the process exist) to any single pid.
    if (pid == 0) pid = getpid();
    if (pid != getpid() && !(sig == 0 && pid > 0)) {
        struct proc_bsdinfo info {};
        bool child = pid > 0 &&
                     proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) == int(sizeof info) &&
                     pid_t(info.pbi_ppid) == getpid();
        if (!child) {
            log("guest kill(%d, %d) from 0x%08x refused: not this process or a child of it", pid, sig,
                c.cpu.returnAddress());
            setGuestErrno(c, EPERM);
            return c.ret(uint32_t(-1));
        }
    }
    if (pid == getpid() && sig != 0)
        log("guest kill(self, %d) from 0x%08x with no handler: the signal's own action", sig, c.cpu.returnAddress());
    // Signal 0 to another process is answered from the process table: B32_SANDBOX denies signals to other processes,
    // so kill said EPERM even for one that exists, and Steamworks then took the Steam client for dead (Fractal: "steam
    // found, but process is dead").
    if (sig == 0 && pid != getpid()) {
        struct proc_bsdinfo info {};
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) == int(sizeof info)) return c.ret(0);
        setGuestErrno(c, ESRCH);
        return c.ret(uint32_t(-1));
    }
    retErrno(c, ::kill(pid, sig));
}
// exec, posix_spawn and wait are in spawn.cpp.

// --- malloc zones: all of them the guest heap, as NSZones are ------------------------------------

// The zone record is the 10.6 SDK's malloc_zone_t (malloc/malloc.h), 64 bytes on i386, with its functions filled in:
// a guest may call them through it rather than through malloc_zone_*. SQLite (in Xojo's RBSQLiteDatabase plugin)
// asks the zone's size function for a block's size, and called through 0. The version is left 0, which the header
// gives no meaning for: a caller that checks it before using memalign or free_definite_size won't.
B32_THUNK(__b32_zone_size) {
    c.args.ptr();
    c.ret(c.heap.sizeOf(c.args.ptr()));
}
B32_THUNK(__b32_zone_malloc) {
    c.args.ptr();
    c.ret(c.heap.allocForMalloc(c.args.u32()));
}
B32_THUNK(__b32_zone_calloc) {
    c.args.ptr();
    uint32_t count = c.args.u32();
    c.ret(c.heap.calloc(count, c.args.u32()));
}
B32_THUNK(__b32_zone_valloc) {
    c.args.ptr();
    uint32_t size = c.args.u32();
    GuestAddr p = c.heap.alloc(size, 4096);
    c.ret(p);
}
B32_THUNK(__b32_zone_free) {
    c.args.ptr();
    if (GuestAddr p = c.args.ptr()) c.heap.free(p);
}
B32_THUNK(__b32_zone_realloc) {
    c.args.ptr();
    GuestAddr p = c.args.ptr();
    c.ret(c.heap.realloc(p, c.args.u32()));
}
B32_THUNK(__b32_zone_destroy) {}
B32_THUNK(__b32_zone_memalign) {
    c.args.ptr();
    uint32_t alignment = c.args.u32();
    c.ret(c.heap.alloc(c.args.u32(), std::max(alignment, 16u)));
}
B32_THUNK(__b32_zone_free_definite_size) {
    c.args.ptr();
    if (GuestAddr p = c.args.ptr()) c.heap.free(p);
}
namespace {
GuestAddr defaultZone(Call &c) {
    static GuestAddr zone = [&c] {
        GuestAddr z = c.heap.calloc(1, 64);
        auto slot = [&](uint32_t offset, const char *thunk) { c.mem.write<uint32_t>(z + offset, c.rt.thunks().stubFor(thunk)); };
        slot(8, "__b32_zone_size");
        slot(12, "__b32_zone_malloc");
        slot(16, "__b32_zone_calloc");
        slot(20, "__b32_zone_valloc");
        slot(24, "__b32_zone_free");
        slot(28, "__b32_zone_realloc");
        slot(32, "__b32_zone_destroy");
        c.mem.write<uint32_t>(z + 36, c.rt.internString("DefaultMallocZone"));
        slot(56, "__b32_zone_memalign");
        slot(60, "__b32_zone_free_definite_size");
        return z;
    }();
    return zone;
}
}  // namespace
B32_THUNK(_malloc_default_zone) { c.ret(defaultZone(c)); }
B32_THUNK(_malloc_create_zone) { c.ret(defaultZone(c)); }
B32_THUNK(_malloc_zone_from_ptr) { c.ret(defaultZone(c)); }
B32_THUNK(_malloc_destroy_zone) {}
B32_THUNK(_malloc_set_zone_name) {}
// void malloc_zone_register(malloc_zone_t *), malloc_zone_unregister(malloc_zone_t *): a zone of the guest's own
// (QtWebKit's FastMalloc describing its heap, Algodoo) isn't listed: malloc_zone_from_ptr still answers the default
// zone, as for every pointer.
B32_THUNK(_malloc_zone_register) { c.args.ptr(); }
B32_THUNK(_malloc_zone_unregister) { c.args.ptr(); }
B32_THUNK(_malloc_zone_malloc) {
    c.args.ptr();
    c.ret(c.heap.alloc(c.args.u32()));
}
B32_THUNK(_malloc_zone_calloc) {
    c.args.ptr();
    uint32_t count = c.args.u32();
    c.ret(c.heap.calloc(count, c.args.u32()));
}
B32_THUNK(_malloc_zone_realloc) {
    c.args.ptr();
    GuestAddr p = c.args.ptr();
    c.ret(c.heap.realloc(p, c.args.u32()));
}
B32_THUNK(_malloc_zone_free) {
    c.args.ptr();
    if (GuestAddr p = c.args.ptr()) c.heap.freeFromGuest(p);
}
B32_THUNK(_malloc_zone_valloc) {
    c.args.ptr();
    c.ret(c.heap.alloc(c.args.u32(), 4096));
}
B32_THUNK(_malloc_good_size) { c.ret((c.args.u32() + 15) & ~15u); }
B32_THUNK(_getpriority) {
    int which = c.args.i32();
    c.ret(uint32_t(::getpriority(which, c.args.u32())));
}
B32_THUNK(_setpriority) { c.ret(0); }
B32_THUNK(_umask) { c.ret(::umask(mode_t(c.args.u32()))); }
B32_THUNK(_madvise) { c.ret(0); }
// int posix_madvise(void *, size_t, int advice): advice only, as madvise (Royal Trouble).
B32_THUNK(_posix_madvise) { c.ret(0); }
B32_THUNK(_tcflush) { c.ret(0); }
// int setitimer(int which, const struct itimerval *value, struct itimerval *ovalue)
// ITIMER_REAL: SIGALRM is never delivered to a guest, so arming it fails (EINVAL) rather than seem to succeed. ZDoom
// (strife) then counts time by polling, where with a success it waited for SIGALRM's handler to post a semaphore,
// blocked in sem_wait where no signal could reach it, and hung.
// ITIMER_VIRTUAL and ITIMER_PROF: armed. When a period has passed (in real time, standing for the process's CPU
// time), SIGVTALRM or SIGPROF goes to the guest's handler at the next library call of the thread that armed it
// (deliverDueTimerSignal). GHC's runtime stops when its ticker (ITIMER_VIRTUAL, every 20 ms) can't be set, and its
// handler only sets flags for the scheduler (Endless Cavern). Disarming succeeds. The old value is always zero.
namespace {
std::atomic<bool> timerArmed{false};
std::atomic<uint64_t> timerNext{0};  // mach_absolute_time ticks
uint64_t timerPeriod = 0;
int timerSignal = 0;
pthread_t timerThread;
uint64_t machTicks(uint64_t micros) {
    static mach_timebase_info_data_t base = [] {
        mach_timebase_info_data_t b;
        mach_timebase_info(&b);
        return b;
    }();
    return micros * 1000 * base.denom / base.numer;
}
}  // namespace
bool b32::timerSignalDue() {
    return timerArmed.load(std::memory_order_relaxed) && pthread_equal(pthread_self(), timerThread) &&
           mach_absolute_time() >= timerNext.load(std::memory_order_relaxed);
}
void b32::deliverDueTimerSignal(Cpu &cpu) {
    if (!timerArmed.load(std::memory_order_relaxed) || !pthread_equal(pthread_self(), timerThread)) return;
    uint64_t now = mach_absolute_time(), next = timerNext.load(std::memory_order_relaxed);
    if (now < next) return;
    if (timerPeriod) timerNext.store(now + timerPeriod, std::memory_order_relaxed);
    else timerArmed.store(false, std::memory_order_relaxed);
    static int depth = 0;  // not again inside the handler's own library calls
    if (depth) return;
    ++depth;
    cpu.deliverSignal(timerSignal);
    --depth;
}
B32_THUNK(_setitimer) {
    int which = c.args.i32();
    GuestAddr value = c.args.ptr(), old = c.args.ptr();
    if (old) for (int i = 0; i < 4; ++i) c.mem.write<uint32_t>(old + 4 * i, 0);
    // struct itimerval { struct timeval it_interval, it_value; }, each two 32-bit words here.
    uint32_t interval = value ? c.mem.read<uint32_t>(value) * 1000000u + c.mem.read<uint32_t>(value + 4) : 0;
    uint32_t first = value ? c.mem.read<uint32_t>(value + 8) * 1000000u + c.mem.read<uint32_t>(value + 12) : 0;
    if (!first) {
        if (which != ITIMER_REAL) timerArmed.store(false);
        return c.ret(0);
    }
    if (which == ITIMER_REAL) {
        setGuestErrno(c, EINVAL);
        return c.ret(uint32_t(-1));
    }
    timerSignal = which == ITIMER_VIRTUAL ? SIGVTALRM : SIGPROF;
    timerPeriod = machTicks(interval);
    timerThread = pthread_self();
    timerNext.store(mach_absolute_time() + machTicks(first));
    timerArmed.store(true);
    log("setitimer(%s) every %u us: %s at the guest's library calls", which == ITIMER_VIRTUAL ? "ITIMER_VIRTUAL" : "ITIMER_PROF",
        interval, which == ITIMER_VIRTUAL ? "SIGVTALRM" : "SIGPROF");
    c.ret(0);
}
// unsigned alarm(unsigned seconds): SIGALRM is never delivered to a guest (setitimer above), and alarm can't fail,
// so nothing is armed and no earlier alarm is left: 0.
B32_THUNK(_alarm) { c.ret(0); }
B32_THUNK(_proc_name) { c.ret(0); }
// int proc_pidpath(int pid, void *buffer, uint32_t size): for this process the guest's executable, for
// another the host's answer; the path's length, or 0.
B32_THUNK(_proc_pidpath) {
    int pid = c.args.i32();
    GuestAddr buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    std::string path;
    if (pid == getpid()) {
        path = c.rt.image().path;
    } else {
        char host[PROC_PIDPATHINFO_MAXSIZE];
        if (::proc_pidpath(pid, host, sizeof host) > 0) path = host;
    }
    if (path.empty() || !buffer || path.size() + 1 > size) {
        c.ret(0);
        return;
    }
    c.mem.copyIn(buffer, path.c_str(), uint32_t(path.size() + 1));
    c.ret(uint32_t(path.size()));
}

// Environment: the host's, as guest strings, built once: a list, and a word that points at it, which
// _NSGetEnviron returns and is the environ variable libSystem exports (Cider's ntdll reads environ).
namespace {
GuestAddr environHolder(Runtime &rt) {
    static std::mutex lock;
    static GuestAddr holder = 0;
    std::lock_guard guard(lock);
    if (!holder) {
        size_t count = 0;
        while (environ[count]) count++;
        GuestAddr list = rt.heap().calloc(uint32_t(count) + 1, 4);
        for (size_t i = 0; i < count; i++) rt.mem().write<uint32_t>(list + uint32_t(i) * 4, rt.internString(environ[i]));
        holder = rt.heap().calloc(1, 4);
        rt.mem().write<uint32_t>(holder, list);
    }
    return holder;
}
}  // namespace
B32_THUNK(__NSGetEnviron) { c.ret(environHolder(c.rt)); }
B32_DATA(_environ, 4) { rt.mem().write<uint32_t>(addr, rt.mem().read<uint32_t>(environHolder(rt))); }

// int getmntinfo(struct statfs **list, int flags): the mounted volumes, in the
// plain i386 struct statfs (272 bytes; see libsystem.cpp's _statfs). Disc
// volumes (images included) are read-only, as a disc mounts: a disc check
// looks for the flag.
namespace {
// One mounted volume as the guest's plain struct statfs at e (272 bytes, zeroed by the caller).
void writeStatfs(Call &c, GuestAddr e, const struct statfs &m, const std::vector<discs::Volume> &discs) {
    c.mem.write<int32_t>(e + 4, int32_t(m.f_bsize));
    c.mem.write<int32_t>(e + 8, int32_t(m.f_iosize));
    const uint64_t counts[] = {m.f_blocks, m.f_bfree, m.f_bavail, m.f_files, m.f_ffree};
    for (int k = 0; k < 5; k++) c.mem.write<int32_t>(e + 12 + uint32_t(k) * 4, int32_t(std::min<uint64_t>(counts[k], INT32_MAX)));
    c.mem.write<int32_t>(e + 32, m.f_fsid.val[0]);
    c.mem.write<int32_t>(e + 36, m.f_fsid.val[1]);
    c.mem.write<uint32_t>(e + 40, m.f_owner);
    c.mem.write<int16_t>(e + 46, int16_t(m.f_type));
    c.mem.write<int32_t>(e + 48, int32_t(m.f_flags));
#if defined(B32_GUEST_BIG_ENDIAN)
    // A PowerPC program ran on Mac OS X 10.6 at the latest, years before APFS: an APFS volume is "hfs" to it, as
    // its volumes were then (OmniDiskSweeper 1.x counts only "hfs" and "ufs" as local drives, the rest as network).
    strlcpy(c.mem.ptr<char>(e + 60), std::strcmp(m.f_fstypename, "apfs") == 0 ? "hfs" : m.f_fstypename, 15);
#else
    strlcpy(c.mem.ptr<char>(e + 60), m.f_fstypename, 15);
#endif
    strlcpy(c.mem.ptr<char>(e + 75), m.f_mntonname, 90);
    strlcpy(c.mem.ptr<char>(e + 165), m.f_mntfromname, 90);
    for (const discs::Volume &d : discs)
        if (d.mount == m.f_mntonname) {
            c.mem.write<int32_t>(e + 48, int32_t(m.f_flags) | MNT_RDONLY);
            break;
        }
}
}  // namespace
B32_THUNK(_getmntinfo) {
    GuestAddr out = c.args.ptr();
    int flags = c.args.i32();
    struct statfs *mounts = nullptr;
    int count = ::getmntinfo(&mounts, flags);
    std::vector<discs::Volume> discs = discs::mounted();
    GuestAddr list = c.heap.calloc(uint32_t(std::max(count, 1)), 272);
    for (int i = 0; i < count; i++) writeStatfs(c, list + uint32_t(i) * 272, mounts[i], discs);
    c.mem.write<uint32_t>(out, list);
    c.ret(uint32_t(count));
}
// int getdirentries(int fd, char *buf, int nbytes, long *basep): the directory's entries as 10.4's records, a
// struct dirent packed to 4 (sys/dirent.h): d_ino (32 bits) 0, d_reclen 4, d_type 6, d_namlen 7, the name from 8,
// null-terminated and padded to 4 bytes. Read through a duplicate of the descriptor with fdopendir, kept with the
// directory's device and inode, so that a descriptor number used again for another directory starts afresh; an
// entry that doesn't fit is given next time. 0 at the end (Jetbot lists its data folders so).
namespace {
struct DirentReader {
    DIR *dir = nullptr;
    dev_t device = 0;
    ino_t inode = 0;
    long position = 0;
    bool pending = false;
    struct dirent held {};
};
std::mutex direntLock;
std::unordered_map<int, DirentReader> direntReaders;
}  // namespace
B32_THUNK(_getdirentries) {
    int fd = c.args.i32();
    GuestAddr buf = c.args.ptr();
    int32_t nbytes = c.args.i32();
    GuestAddr basep = c.args.ptr();
    struct stat st {};
    if (::fstat(fd, &st) != 0) return retErrno(c, -1);
    if (!S_ISDIR(st.st_mode)) {
        setGuestErrno(c, EINVAL);
        return c.ret(uint32_t(-1));
    }
    std::lock_guard guard(direntLock);
    DirentReader &r = direntReaders[fd];
    if (!r.dir || r.device != st.st_dev || r.inode != st.st_ino) {
        if (r.dir) closedir(r.dir);
        r = DirentReader{};
        int copy = ::dup(fd);
        if (copy < 0 || !(r.dir = fdopendir(copy))) {
            if (copy >= 0) ::close(copy);
            direntReaders.erase(fd);
            return retErrno(c, -1);
        }
        rewinddir(r.dir);
        r.device = st.st_dev;
        r.inode = st.st_ino;
    }
    if (basep) c.mem.write<int32_t>(basep, int32_t(r.position));
    uint32_t used = 0;
    while (true) {
        if (!r.pending) {
            struct dirent *e = readdir(r.dir);
            while (e && isCompanionFile(::dirfd(r.dir), e->d_name)) e = readdir(r.dir);
            if (!e) break;
            r.held = *e;
            r.pending = true;
        }
        uint32_t nameLength = uint32_t(std::min<size_t>(strlen(r.held.d_name), 255));
        uint32_t length = (8 + nameLength + 1 + 3) & ~3u;
        if (used + length > uint32_t(std::max(nbytes, 0))) break;
        GuestAddr e = buf + used;
        std::memset(c.mem.ptr<uint8_t>(e), 0, length);
        c.mem.write<uint32_t>(e, uint32_t(r.held.d_ino));
        c.mem.write<uint16_t>(e + 4, uint16_t(length));
        c.mem.write<uint8_t>(e + 6, r.held.d_type);
        c.mem.write<uint8_t>(e + 7, uint8_t(nameLength));
        std::memcpy(c.mem.ptr<char>(e + 8), r.held.d_name, nameLength);
        used += length;
        r.position++;
        r.pending = false;
    }
    if (used == 0 && r.pending) {  // one entry larger than the whole buffer
        setGuestErrno(c, EINVAL);
        return c.ret(uint32_t(-1));
    }
    c.ret(used);
}
// int getfsstat(struct statfs *buf, int bufsize, int flags): the number of mounted volumes with no buffer, else as
// many as fit written, as getmntinfo writes them (StepMania's memory-card thread asks for the count first, and
// allocated 272 times the -1 the stub gave).
B32_THUNK(_getfsstat) {
    GuestAddr buf = c.args.ptr();
    int32_t bufsize = c.args.i32();
    int flags = c.args.i32();
    int count = ::getfsstat(nullptr, 0, flags);
    if (count < 0) return retErrno(c, count);
    if (!buf) return c.ret(uint32_t(count));
    std::vector<struct statfs> mounts(size_t(count) + 4);
    count = ::getfsstat(mounts.data(), int(mounts.size() * sizeof(struct statfs)), flags);
    if (count < 0) return retErrno(c, count);
    std::vector<discs::Volume> discs = discs::mounted();
    int room = std::max(bufsize, 0) / 272, n = std::min(count, room);
    for (int i = 0; i < n; i++) {
        std::memset(c.mem.ptr<uint8_t>(buf + uint32_t(i) * 272), 0, 272);
        writeStatfs(c, buf + uint32_t(i) * 272, mounts[size_t(i)], discs);
    }
    c.ret(uint32_t(n));
}
// int fstatfs(int fd, struct statfs *): the open file's volume, as getmntinfo writes it.
B32_THUNK(_fstatfs) {
    int fd = c.args.i32();
    GuestAddr out = c.args.ptr();
    struct statfs m;
    if (::fstatfs(fd, &m) != 0) return retErrno(c, -1);
    std::memset(c.mem.ptr<uint8_t>(out), 0, 272);
    writeStatfs(c, out, m, discs::mounted());
    c.ret(0);
}

// --- things Boehm's collector asks about the image --------------------------------------

B32_THUNK(__dyld_bind_fully_image_containing_address) { c.ret(1); }  // everything is bound at load
B32_THUNK(_get_end) { c.ret(c.rt.image().end); }
B32_THUNK(_get_etext) {
    const Section *text = c.rt.image().section("__TEXT", "__text");
    c.ret(text ? text->addr + text->size : 0);
}
B32_THUNK(_backtrace_symbols) { c.ret(0); }

// div_t div(int, int)
B32_THUNK(_div) {
    StructResult out(c, 8);
    int a = c.args.i32(), b = c.args.i32();
    c.mem.write<int32_t>(out, b ? a / b : 0);
    c.mem.write<int32_t>(out + 4, b ? a % b : 0);
}
// ldiv_t ldiv(long, long): long is 32 bits in the guest, as div.
B32_THUNK(_ldiv) {
    StructResult out(c, 8);
    int a = c.args.i32(), b = c.args.i32();
    c.mem.write<int32_t>(out, b ? a / b : 0);
    c.mem.write<int32_t>(out + 4, b ? a % b : 0);
}
// const double pi (fp.h, CoreServices' CarbonCore).
B32_DATA(_pi, 8) { rt.mem().write<double>(addr, 3.14159265358979323846); }

// --- user and group databases, reentrant forms ------------------------------------------
// The guest structs hold 32-bit pointers into the caller's buffer.

namespace {
// Copies a string into the guest buffer, advancing it; 0 if it doesn't fit.
GuestAddr bufferString(Call &c, GuestAddr &buffer, uint32_t &left, const char *s) {
    size_t n = std::strlen(s ? s : "") + 1;
    if (n > left) return 0;
    c.mem.copyIn(buffer, s ? s : "", n);
    GuestAddr at = buffer;
    buffer += uint32_t(n);
    left -= uint32_t(n);
    return at;
}

// struct passwd: name, passwd, uid, gid, change, class, gecos, dir, shell, expire.
int writePasswd(Call &c, GuestAddr out, GuestAddr buffer, uint32_t left, const struct passwd *pw) {
    GuestAddr name = bufferString(c, buffer, left, pw->pw_name), pass = bufferString(c, buffer, left, "*"),
              cls = bufferString(c, buffer, left, ""), gecos = bufferString(c, buffer, left, pw->pw_gecos),
              dir = bufferString(c, buffer, left, pw->pw_dir), shell = bufferString(c, buffer, left, pw->pw_shell);
    if (!name || !pass || !cls || !gecos || !dir || !shell) return ERANGE;
    const uint32_t words[10] = {name, pass, pw->pw_uid, pw->pw_gid, 0, cls, gecos, dir, shell, 0};
    c.mem.writeWords(out, words, sizeof words);
    return 0;
}

// struct group: name, passwd, gid, members (an empty list here).
int writeGroup(Call &c, GuestAddr out, GuestAddr buffer, uint32_t left, const struct group *gr) {
    if (left < 4) return ERANGE;
    GuestAddr members = buffer;
    c.mem.write<uint32_t>(members, 0);
    buffer += 4;
    left -= 4;
    GuestAddr name = bufferString(c, buffer, left, gr->gr_name), pass = bufferString(c, buffer, left, "*");
    if (!name || !pass) return ERANGE;
    const uint32_t words[4] = {name, pass, uint32_t(gr->gr_gid), members};
    c.mem.writeWords(out, words, sizeof words);
    return 0;
}

template <typename Entry, typename Write>
void finishLookup(Call &c, const Entry *entry, GuestAddr out, GuestAddr buffer, uint32_t size, GuestAddr result, Write write) {
    c.mem.write<uint32_t>(result, 0);
    if (!entry) {
        c.ret(0);
        return;
    }
    int error = write(c, out, buffer, size, entry);
    if (!error) c.mem.write<uint32_t>(result, out);
    c.ret(uint32_t(error));
}
}  // namespace

// int getpwuid_r(uid_t, struct passwd *, char *buffer, size_t, struct passwd **result)
B32_THUNK(_getpwuid_r) {
    uid_t uid = c.args.u32();
    GuestAddr out = c.args.ptr(), buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    finishLookup(c, ::getpwuid(uid), out, buffer, size, c.args.ptr(), writePasswd);
}
B32_THUNK(_getpwnam_r) {
    const char *name = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr(), buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    finishLookup(c, ::getpwnam(name), out, buffer, size, c.args.ptr(), writePasswd);
}
B32_THUNK(_getgrgid_r) {
    gid_t gid = c.args.u32();
    GuestAddr out = c.args.ptr(), buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    finishLookup(c, ::getgrgid(gid), out, buffer, size, c.args.ptr(), writeGroup);
}
B32_THUNK(_getgrnam_r) {
    const char *name = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr(), buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    finishLookup(c, ::getgrnam(name), out, buffer, size, c.args.ptr(), writeGroup);
}
// struct group *getgrgid(gid_t) and getgrnam(const char *): one entry per thread, as libc keeps.
namespace {
void staticGroup(Call &c, const struct group *gr) {
    constexpr uint32_t kBuffer = 1024;
    static thread_local GuestAddr entry = 0;
    if (!entry) entry = c.heap.calloc(1, 16 + kBuffer);
    if (!gr || writeGroup(c, entry, entry + 16, kBuffer, gr)) {
        c.ret(0);
        return;
    }
    c.ret(entry);
}
}  // namespace
B32_THUNK(_getgrgid) { staticGroup(c, ::getgrgid(gid_t(c.args.u32()))); }
B32_THUNK(_getgrnam) { staticGroup(c, ::getgrnam(c.mem.cstr(c.args.ptr()))); }
B32_THUNK(_gethostid) { c.ret(uint32_t(::gethostid())); }
// uint32_t notify_post(const char *name): the host's notification center has the name too.
B32_THUNK(_notify_post) { c.ret(::notify_post(c.mem.cstr(c.args.ptr()))); }
B32_THUNK(_getprotobyname) { c.ret(0); }

// --- architectures (NXGetArchInfoFromCpuType and friends) -------------------------------------
// const NXArchInfo *: { const char *name; cpu_type_t cputype; cpu_subtype_t cpusubtype;
// enum NXByteOrder byteorder; const char *description; }, from a table in guest memory.

namespace {
struct ArchEntry {
    const char *name;
    int32_t cpu, subtype;
    uint32_t order;  // NX_LittleEndian 1, NX_BigEndian 2
    const char *description;
};
constexpr ArchEntry kArchs[] = {
    {"ppc", 18, 0, 2, "PowerPC"},           {"ppc750", 18, 9, 2, "PowerPC 750"},
    {"ppc7400", 18, 10, 2, "PowerPC 7400"}, {"ppc7450", 18, 11, 2, "PowerPC 7450"},
    {"ppc970", 18, 100, 2, "PowerPC 970"},  {"ppc64", 0x01000012, 0, 2, "PowerPC 64-bit"},
    {"i386", 7, 3, 1, "Intel 80x86"},       {"x86_64", 0x01000007, 3, 1, "Intel x86-64"},
    {"arm", 12, 0, 1, "ARM"},
};
constexpr uint32_t kArchCount = sizeof kArchs / sizeof kArchs[0];
GuestAddr archTable(Call &c) {
    static GuestAddr table = [&] {
        GuestAddr t = c.heap.calloc(kArchCount + 1, 20);
        for (uint32_t i = 0; i < kArchCount; i++) {
            const ArchEntry &a = kArchs[i];
            const uint32_t words[5] = {c.rt.internString(a.name), uint32_t(a.cpu), uint32_t(a.subtype), a.order,
                                       c.rt.internString(a.description)};
            c.mem.writeWords(t + i * 20, words, sizeof words);
        }
        return t;
    }();
    return table;
}
}  // namespace

// const NXArchInfo *NXGetArchInfoFromCpuType(cpu_type_t, cpu_subtype_t): the subtype's entry, or the
// type's general one for CPU_SUBTYPE_MULTIPLE (-1) or a subtype not in the table.
B32_THUNK(_NXGetArchInfoFromCpuType) {
    int32_t cpu = c.args.i32(), subtype = c.args.i32();
    GuestAddr table = archTable(c);
    int found = -1;
    for (uint32_t i = 0; i < kArchCount && found < 0; i++)
        if (kArchs[i].cpu == cpu && kArchs[i].subtype == (subtype & 0x00ffffff)) found = int(i);
    for (uint32_t i = 0; i < kArchCount && found < 0; i++)
        if (kArchs[i].cpu == cpu) found = int(i);
    c.ret(found < 0 ? 0 : table + uint32_t(found) * 20);
}
B32_THUNK(_NXGetArchInfoFromName) {
    std::string name = c.mem.cstr(c.args.ptr());
    GuestAddr table = archTable(c);
    for (uint32_t i = 0; i < kArchCount; i++)
        if (name == kArchs[i].name) return c.ret(table + i * 20);
    c.ret(0);
}
// cpu_type_t _CSGetProcessorArchitecture(void): CoreServices' name for the CPU, the guest's.
B32_THUNK(__CSGetProcessorArchitecture) {
#if defined(B32_GUEST_PPC)
    c.ret(18);  // CPU_TYPE_POWERPC
#else
    c.ret(7);   // CPU_TYPE_I386
#endif
}
B32_THUNK(_NXGetAllArchInfos) { c.ret(archTable(c)); }

// --- iconv: descriptors are 64-bit host pointers behind small guest handles -------------

namespace {
std::mutex iconvLock;
std::unordered_map<uint32_t, iconv_t> iconvs;
// For a converter from MacRoman: one from ASCII to the same encoding. The host's iconv refuses MacRoman's byte 0x7F
// (EILSEQ), the only byte of its ASCII half it refuses; that byte is ASCII's DEL, and is converted as ASCII instead
// (a choice: what the old systems' iconv did with it isn't checked). Gosu turns the forward-delete key's character,
// 0x7F, into its key name so, and threw std::out_of_range on the empty name (StarFerret, The Eternally Grey).
std::unordered_map<uint32_t, iconv_t> asciiFallback;
uint32_t nextIconv = 1;
bool isMacRoman(const char *name) {
    return !strcasecmp(name, "MacRoman") || !strcasecmp(name, "MACINTOSH") || !strcasecmp(name, "MAC") ||
           !strcasecmp(name, "CSMACINTOSH");
}
}  // namespace

B32_THUNK(_iconv_open) {
    const char *to = c.mem.cstr(c.args.ptr());
    const char *from = c.mem.cstr(c.args.ptr());
    iconv_t cd = ::iconv_open(to, from);
    if (cd == iconv_t(-1)) {
        setGuestErrno(c, errno);
        c.ret(uint32_t(-1));
        return;
    }
    std::lock_guard guard(iconvLock);
    uint32_t handle = nextIconv++;
    iconvs[handle] = cd;
    if (isMacRoman(from))
        if (iconv_t ascii = ::iconv_open(to, "ASCII"); ascii != iconv_t(-1)) asciiFallback[handle] = ascii;
    c.ret(handle);
}
B32_THUNK(_iconv_close) {
    std::lock_guard guard(iconvLock);
    auto it = iconvs.find(c.args.u32());
    if (it == iconvs.end()) {
        c.ret(uint32_t(-1));
        return;
    }
    ::iconv_close(it->second);
    if (auto ascii = asciiFallback.find(it->first); ascii != asciiFallback.end()) {
        ::iconv_close(ascii->second);
        asciiFallback.erase(ascii);
    }
    iconvs.erase(it);
    c.ret(0);
}
// size_t iconv(iconv_t, char **in, size_t *inLeft, char **out, size_t *outLeft)
B32_THUNK(_iconv) {
    iconv_t cd, ascii = nullptr;
    {
        std::lock_guard guard(iconvLock);
        uint32_t handle = c.args.u32();
        cd = iconvs.at(handle);
        if (auto it = asciiFallback.find(handle); it != asciiFallback.end()) ascii = it->second;
    }
    GuestAddr inPtr = c.args.ptr(), inLeftPtr = c.args.ptr(), outPtr = c.args.ptr(), outLeftPtr = c.args.ptr();
    GuestAddr inGuest = inPtr ? c.mem.read<uint32_t>(inPtr) : 0, outGuest = outPtr ? c.mem.read<uint32_t>(outPtr) : 0;
    char *in = inGuest ? c.mem.ptr<char>(inGuest) : nullptr, *out = outGuest ? c.mem.ptr<char>(outGuest) : nullptr;
    char *inStart = in, *outStart = out;
    size_t inLeft = inLeftPtr ? c.mem.read<uint32_t>(inLeftPtr) : 0, outLeft = outLeftPtr ? c.mem.read<uint32_t>(outLeftPtr) : 0;
    size_t result = ::iconv(cd, inPtr ? &in : nullptr, inLeftPtr ? &inLeft : nullptr, outPtr ? &out : nullptr, outLeftPtr ? &outLeft : nullptr);
    // MacRoman's 0x7F, refused, converted as ASCII and the rest after it (above).
    while (result == size_t(-1) && errno == EILSEQ && ascii && in && inLeft && *in == 0x7f && out) {
        char *one = in;
        size_t oneLeft = 1;
        if (::iconv(ascii, &one, &oneLeft, &out, &outLeft) == size_t(-1)) break;
        in++, inLeft--;
        result = inLeft ? ::iconv(cd, &in, &inLeft, &out, &outLeft) : 0;
    }
    if (result == size_t(-1)) setGuestErrno(c, errno);
    if (inPtr) c.mem.write<uint32_t>(inPtr, inGuest + uint32_t(in - inStart));
    if (outPtr) c.mem.write<uint32_t>(outPtr, outGuest + uint32_t(out - outStart));
    if (inLeftPtr) c.mem.write<uint32_t>(inLeftPtr, uint32_t(inLeft));
    if (outLeftPtr) c.mem.write<uint32_t>(outLeftPtr, uint32_t(outLeft));
    c.ret(uint32_t(result));
}
// GNU libiconv's own names for the same calls (programs linked against /usr/lib/libiconv.2 call these).
B32_THUNK(_libiconv_open) { thunk__iconv_open(c); }
B32_THUNK(_libiconv_close) { thunk__iconv_close(c); }
B32_THUNK(_libiconv) { thunk__iconv(c); }
B32_THUNK(_locale_charset) { c.ret(c.rt.internString("UTF-8")); }
// void libiconv_set_relocation_prefix(const char *orig_prefix, const char *curr_prefix): where GNU libiconv's data
// moved to; the host's iconv has no data files to find.
B32_THUNK(_libiconv_set_relocation_prefix) {}

// --- kqueue: struct kevent has a 32-bit ident and udata in the guest -------------------

B32_THUNK(_kqueue) { retErrno(c, ::kqueue()); }
// int kevent(kq, changes, nchanges, events, nevents, const struct timespec *timeout)
B32_THUNK(_kevent) {
    noteForkChildWaits();
    int kq = c.args.i32();
    GuestAddr changesAddr = c.args.ptr();
    int nchanges = c.args.i32();
    GuestAddr eventsAddr = c.args.ptr();
    int nevents = c.args.i32();
    GuestAddr timeoutAddr = c.args.ptr();
    // Guest: ident, filter(16), flags(16), fflags, data, udata: 20 bytes.
    std::vector<struct kevent> changes(size_t(nchanges > 0 ? nchanges : 0)), events(size_t(nevents > 0 ? nevents : 0));
    for (int i = 0; i < nchanges; i++) {
        GuestAddr e = changesAddr + uint32_t(i) * 20;
        changes[size_t(i)] = {c.mem.read<uint32_t>(e), c.mem.read<int16_t>(e + 4), c.mem.read<uint16_t>(e + 6),
                              c.mem.read<uint32_t>(e + 8), c.mem.read<int32_t>(e + 12), reinterpret_cast<void *>(uintptr_t(c.mem.read<uint32_t>(e + 16)))};
    }
    struct timespec timeout;
    if (timeoutAddr) timeout = {c.mem.read<int32_t>(timeoutAddr), c.mem.read<int32_t>(timeoutAddr + 4)};
    int n = ::kevent(kq, changes.data(), nchanges, events.data(), nevents, timeoutAddr ? &timeout : nullptr);
    for (int i = 0; i < n; i++) {
        GuestAddr e = eventsAddr + uint32_t(i) * 20;
        c.mem.write<uint32_t>(e, uint32_t(events[size_t(i)].ident));
        c.mem.write<int16_t>(e + 4, events[size_t(i)].filter);
        c.mem.write<uint16_t>(e + 6, events[size_t(i)].flags);
        c.mem.write<uint32_t>(e + 8, events[size_t(i)].fflags);
        c.mem.write<int32_t>(e + 12, int32_t(events[size_t(i)].data));
        c.mem.write<uint32_t>(e + 16, uint32_t(uintptr_t(events[size_t(i)].udata)));
    }
    retErrno(c, n);
}

// --- System V IPC and POSIX shared memory: Mono's cross-process handle table. Shared memory and messages fail
// (they'd leave objects behind in the system); Mono does without them. Semaphores are this process's own. -----

namespace {
void unavailable(Call &c) {
    setGuestErrno(c, ENOSYS);
    c.ret(uint32_t(-1));
}
}  // namespace

// System V semaphores, kept in this process: they only coordinate processes, and a guest is alone in its own, so
// a set here behaves as the system's would and leaves nothing in the system after. Mono 1.2 (Unity 1.x: Phoenix
// Final) can't do without them (it has no MONO_DISABLE_SHM, which later Monos are told in main.mm) and asks again
// for ever when semget fails. Numbers and layouts from the 10.4u sys/ipc.h and sys/sem.h: struct sembuf is
// {unsigned short sem_num; short sem_op; short sem_flg}, IPC_CREAT 01000, IPC_EXCL 02000, IPC_NOWAIT 04000,
// IPC_RMID 0, GETVAL 5, GETALL 6, SETVAL 8, SETALL 9.
namespace {
struct SemSet {
    int32_t key;
    std::vector<int32_t> values;
};
std::mutex semLock;
std::condition_variable semChanged;
std::map<int32_t, SemSet> semSets;  // by id
int32_t nextSemId = 1;
}  // namespace

// key_t ftok(const char *, int): the host's, from the file's inode and device.
B32_THUNK(_ftok) {
    std::string path = c.mem.cstr(c.args.ptr());
    int id = c.args.i32();
    key_t key = ::ftok(path.c_str(), id);
    if (key == -1) setGuestErrno(c, errno);
    c.ret(uint32_t(key));
}
// int semget(key_t, int nsems, int flags)
B32_THUNK(_semget) {
    int32_t key = c.args.i32(), count = c.args.i32(), flags = c.args.i32();
    std::lock_guard guard(semLock);
    if (key != 0)  // IPC_PRIVATE is always a new set
        for (auto &[id, set] : semSets)
            if (set.key == key) {
                if ((flags & 01000) && (flags & 02000)) return setGuestErrno(c, EEXIST), c.ret(uint32_t(-1));
                if (count > int32_t(set.values.size())) return setGuestErrno(c, EINVAL), c.ret(uint32_t(-1));
                return c.ret(uint32_t(id));
            }
    if (!(flags & 01000) && key != 0) return setGuestErrno(c, ENOENT), c.ret(uint32_t(-1));
    if (count <= 0 || count > 1024) return setGuestErrno(c, EINVAL), c.ret(uint32_t(-1));
    int32_t id = nextSemId++;
    semSets[id] = SemSet{key, std::vector<int32_t>(size_t(count), 0)};
    c.ret(uint32_t(id));
}
// int semop(int, struct sembuf *, size_t): all the operations at once or none, waiting unless IPC_NOWAIT. SEM_UNDO
// needs no record: the set ends with the process.
B32_THUNK(_semop) {
    int32_t id = c.args.i32();
    GuestAddr ops = c.args.ptr();
    uint32_t count = c.args.u32();
    struct Op {
        uint16_t num;
        int16_t op, flags;
    };
    std::vector<Op> list(count);
    for (uint32_t i = 0; i < count; i++)
        list[i] = {c.mem.read<uint16_t>(ops + i * 6), c.mem.read<int16_t>(ops + i * 6 + 2), c.mem.read<int16_t>(ops + i * 6 + 4)};
    std::unique_lock guard(semLock);
    for (;;) {
        auto it = semSets.find(id);
        if (it == semSets.end()) return setGuestErrno(c, EIDRM), c.ret(uint32_t(-1));
        std::vector<int32_t> &values = it->second.values;
        bool ready = true, noWait = false;
        for (const Op &o : list) {
            if (o.num >= values.size()) return setGuestErrno(c, EFBIG), c.ret(uint32_t(-1));
            if ((o.op < 0 && values[o.num] < -o.op) || (o.op == 0 && values[o.num] != 0)) {
                ready = false;
                noWait |= (o.flags & 04000) != 0;
            }
        }
        if (ready) {
            for (const Op &o : list) values[o.num] += o.op;
            semChanged.notify_all();
            return c.ret(0);
        }
        if (noWait) return setGuestErrno(c, EAGAIN), c.ret(uint32_t(-1));
        semChanged.wait(guard);
    }
}
// int semctl(int, int semnum, int cmd, ...): the fourth argument a union semun (an int or a pointer, one word).
B32_THUNK(_semctl) {
    int32_t id = c.args.i32(), num = c.args.i32(), cmd = c.args.i32();
    uint32_t arg = c.args.u32();
    std::lock_guard guard(semLock);
    auto it = semSets.find(id);
    if (it == semSets.end()) return setGuestErrno(c, EINVAL), c.ret(uint32_t(-1));
    std::vector<int32_t> &values = it->second.values;
    bool hasNum = num >= 0 && uint32_t(num) < values.size();
    switch (cmd) {
    case 0:  // IPC_RMID: waiters see EIDRM
        semSets.erase(it);
        semChanged.notify_all();
        return c.ret(0);
    case 5:  // GETVAL
        if (!hasNum) break;
        return c.ret(uint32_t(values[size_t(num)]));
    case 8:  // SETVAL
        if (!hasNum) break;
        values[size_t(num)] = int32_t(arg);
        semChanged.notify_all();
        return c.ret(0);
    case 6:  // GETALL
        for (size_t i = 0; i < values.size(); i++) c.mem.write<uint16_t>(arg + uint32_t(i) * 2, uint16_t(values[i]));
        return c.ret(0);
    case 9:  // SETALL
        for (size_t i = 0; i < values.size(); i++) values[i] = c.mem.read<uint16_t>(arg + uint32_t(i) * 2);
        semChanged.notify_all();
        return c.ret(0);
    case 3:  // GETNCNT, GETZCNT: waiters aren't counted
    case 7:
        return c.ret(0);
    case 4:  // GETPID: the last process to operate, this one
        return c.ret(uint32_t(getpid()));
    }
    setGuestErrno(c, EINVAL);  // IPC_STAT and IPC_SET (a struct semid_ds) aren't served
    c.ret(uint32_t(-1));
}
// int shm_open(const char *name, int oflag, ...): the host's; the guest's descriptors are the host's. Its mode is
// the first variadic argument, on the stack as an int. (Cider's wineserver keeps its shared memory in one.)
B32_THUNK(_shm_open) {
    std::string name = c.mem.cstr(c.args.ptr());
    int flags = c.args.i32();
    mode_t mode = mode_t(c.args.u32());
    retErrno(c, ::shm_open(name.c_str(), flags, mode));
}
B32_THUNK(_shm_unlink) { retErrno(c, ::shm_unlink(c.mem.cstr(c.args.ptr()))); }
// int socketpair(int domain, int type, int protocol, int sv[2])
B32_THUNK(_socketpair) {
    int domain = c.args.i32(), type = c.args.i32(), protocol = c.args.i32();
    GuestAddr out = c.args.ptr();
    int sv[2] = {-1, -1};
    int rc = ::socketpair(domain, type, protocol, sv);
    int error = errno;
    if (rc == 0) {
        for (int fd : sv) {
            int on = 1;
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
        }
        c.mem.write<int32_t>(out, sv[0]);
        c.mem.write<int32_t>(out + 4, sv[1]);
    }
    errno = error;
    retErrno(c, rc);
}
namespace {
// A guest's struct msghdr (i386 and PowerPC: name, namelen, iov, iovlen, control, controllen, flags, seven words)
// as the host's, its iovecs read from the guest. The control data (cmsghdr: length, level, type, then the data,
// 4-byte aligned on Darwin for both) is laid out alike, the descriptors in SCM_RIGHTS being the host's; a
// big-endian guest's words are swapped on the way through.
struct HostMessage {
    msghdr msg{};
    std::vector<iovec> iov;
    GuestAddr guest, control = 0;
    uint32_t controlLength = 0;
    HostMessage(Call &c, GuestAddr m) : guest(m) {
        msg.msg_name = c.mem.read<uint32_t>(m) ? c.mem.ptr<void>(c.mem.read<uint32_t>(m)) : nullptr;
        msg.msg_namelen = c.mem.read<uint32_t>(m + 4);
        GuestAddr vec = c.mem.read<uint32_t>(m + 8);
        uint32_t count = c.mem.read<uint32_t>(m + 12);
        for (uint32_t i = 0; i < count && i < 1024; i++) {
            GuestAddr base = c.mem.read<uint32_t>(vec + 8 * i);
            iov.push_back({base ? c.mem.ptr<void>(base) : nullptr, c.mem.read<uint32_t>(vec + 8 * i + 4)});
        }
        msg.msg_iov = iov.data();
        msg.msg_iovlen = int(iov.size());
        control = c.mem.read<uint32_t>(m + 16);
        controlLength = c.mem.read<uint32_t>(m + 20);
        msg.msg_control = control ? c.mem.ptr<void>(control) : nullptr;
        msg.msg_controllen = controlLength;
        msg.msg_flags = c.mem.read<int32_t>(m + 24);
    }
    void swapControl(Call &c, uint32_t length) {
#if defined(B32_GUEST_BIG_ENDIAN)
        for (uint32_t at = 0; control && at + 4 <= length; at += 4) {
            uint8_t *word = c.mem.ptr<uint8_t>(control + at);
            std::swap(word[0], word[3]);
            std::swap(word[1], word[2]);
        }
#else
        (void)c, (void)length;
#endif
    }
};
}  // namespace
// ssize_t sendmsg(int, const struct msghdr *, int): Cider's Wine passes descriptors to its wineserver this way.
B32_THUNK(_sendmsg) {
    int fd = c.args.i32();
    HostMessage m(c, c.args.ptr());
    int flags = c.args.i32();
    m.swapControl(c, m.controlLength);
    ssize_t rc = ::sendmsg(fd, &m.msg, flags);
    int error = errno;
    m.swapControl(c, m.controlLength);
    errno = error;
    retErrno(c, int(rc));
}
// ssize_t recvmsg(int, struct msghdr *, int)
B32_THUNK(_recvmsg) {
    int fd = c.args.i32();
    GuestAddr guest = c.args.ptr();
    HostMessage m(c, guest);
    int flags = c.args.i32();
    ssize_t rc = ::recvmsg(fd, &m.msg, flags);
    int error = errno;
    if (rc >= 0) {
        c.mem.write<uint32_t>(guest + 4, uint32_t(m.msg.msg_namelen));
        c.mem.write<uint32_t>(guest + 20, uint32_t(m.msg.msg_controllen));
        c.mem.write<int32_t>(guest + 24, m.msg.msg_flags);
        m.swapControl(c, uint32_t(m.msg.msg_controllen));
    }
    errno = error;
    retErrno(c, int(rc));
}

// --- Multiprocessing Services: critical regions and counting semaphores -----------------

namespace {
constexpr int32_t kDurationImmediate = 0, kDurationForever = 0x7FFFFFFF;
constexpr uint32_t kMPTimeoutErr = uint32_t(-29296), kMPInvalidIDErr = uint32_t(-29299);

struct Semaphore {
    std::mutex lock;
    std::condition_variable changed;
    uint32_t value, maximum;
};

std::mutex mpLock;
std::unordered_map<uint32_t, std::recursive_timed_mutex *> mpRegions;
std::unordered_map<uint32_t, Semaphore *> mpSemaphores;
uint32_t nextMpId = 0x4D500001;

// A Duration counts milliseconds, or microseconds when negative.
std::chrono::microseconds waitFor(int32_t duration) {
    return duration < 0 ? std::chrono::microseconds(-int64_t(duration)) : std::chrono::milliseconds(duration);
}
std::recursive_timed_mutex *region(uint32_t id) {
    std::lock_guard guard(mpLock);
    auto it = mpRegions.find(id);
    return it == mpRegions.end() ? nullptr : it->second;
}
Semaphore *semaphore(uint32_t id) {
    std::lock_guard guard(mpLock);
    auto it = mpSemaphores.find(id);
    return it == mpSemaphores.end() ? nullptr : it->second;
}
}  // namespace

B32_THUNK(_MPCreateCriticalRegion) {
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(mpLock);
    uint32_t id = nextMpId++;
    mpRegions[id] = new std::recursive_timed_mutex;
    c.mem.write<uint32_t>(out, id);
    c.ret(0);
}
B32_THUNK(_MPDeleteCriticalRegion) {
    uint32_t id = c.args.u32();
    std::lock_guard guard(mpLock);
    auto it = mpRegions.find(id);
    if (it == mpRegions.end()) {
        c.ret(kMPInvalidIDErr);
        return;
    }
    delete it->second;
    mpRegions.erase(it);
    c.ret(0);
}
B32_THUNK(_MPEnterCriticalRegion) {
    auto *r = region(c.args.u32());
    int32_t timeout = c.args.i32();
    if (!r) {
        c.ret(kMPInvalidIDErr);
        return;
    }
    if (timeout == kDurationForever) {
        r->lock();
    } else if (timeout == kDurationImmediate ? !r->try_lock() : !r->try_lock_for(waitFor(timeout))) {
        c.ret(kMPTimeoutErr);
        return;
    }
    c.ret(0);
}
B32_THUNK(_MPExitCriticalRegion) {
    auto *r = region(c.args.u32());
    if (!r) {
        c.ret(kMPInvalidIDErr);
        return;
    }
    r->unlock();
    c.ret(0);
}
// OSStatus MPCreateSemaphore(maximum, initial, MPSemaphoreID *out)
B32_THUNK(_MPCreateSemaphore) {
    uint32_t maximum = c.args.u32(), initial = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(mpLock);
    uint32_t id = nextMpId++;
    auto *s = new Semaphore;
    s->value = initial;
    s->maximum = maximum;
    mpSemaphores[id] = s;
    c.mem.write<uint32_t>(out, id);
    c.ret(0);
}
B32_THUNK(_MPDeleteSemaphore) {
    uint32_t id = c.args.u32();
    std::lock_guard guard(mpLock);
    auto it = mpSemaphores.find(id);
    if (it == mpSemaphores.end()) {
        c.ret(kMPInvalidIDErr);
        return;
    }
    delete it->second;
    mpSemaphores.erase(it);
    c.ret(0);
}
B32_THUNK(_MPSignalSemaphore) {
    auto *s = semaphore(c.args.u32());
    if (!s) {
        c.ret(kMPInvalidIDErr);
        return;
    }
    std::lock_guard guard(s->lock);
    if (s->value >= s->maximum) {
        c.ret(uint32_t(-29295));  // kMPInsufficientResourcesErr
        return;
    }
    s->value++;
    s->changed.notify_one();
    c.ret(0);
}
B32_THUNK(_MPWaitOnSemaphore) {
    auto *s = semaphore(c.args.u32());
    int32_t timeout = c.args.i32();
    if (!s) {
        c.ret(kMPInvalidIDErr);
        return;
    }
    std::unique_lock guard(s->lock);
    auto ready = [&] { return s->value > 0; };
    if (pthread_main_np() && timeout != kDurationImmediate) {
        // On the main thread, what other threads wait for it to do (postMainThreadWork) is done meanwhile.
        auto deadline = std::chrono::steady_clock::now() +
                        (timeout == kDurationForever ? std::chrono::microseconds(0) : waitFor(timeout));
        while (!s->changed.wait_for(guard, std::chrono::milliseconds(10), ready)) {
            guard.unlock();
            runMainThreadWork();
            guard.lock();
            if (timeout != kDurationForever && std::chrono::steady_clock::now() >= deadline && !ready()) {
                c.ret(kMPTimeoutErr);
                return;
            }
        }
    } else if (timeout == kDurationForever)
        s->changed.wait(guard, ready);
    else if (timeout == kDurationImmediate ? !ready() : !s->changed.wait_for(guard, waitFor(timeout), ready)) {
        c.ret(kMPTimeoutErr);
        return;
    }
    s->value--;
    c.ret(0);
}

// --- Multiprocessing Services: tasks, message queues, events and aligned memory -----------------------

namespace {
struct Queue {
    std::mutex lock;
    std::condition_variable changed;
    std::deque<std::array<uint32_t, 3>> messages;
};
struct Event {
    std::mutex lock;
    std::condition_variable changed;
    uint32_t flags = 0;
};
std::unordered_map<uint32_t, Queue *> mpQueues;
std::unordered_map<uint32_t, Event *> mpEvents;
thread_local uint32_t currentTask = 0;
// The task each thread MPCreateTask started is, by its pthread_t, for MPCurrentTaskID.
std::unordered_map<GuestAddr, uint32_t> &taskOfThread() {
    static std::unordered_map<GuestAddr, uint32_t> map;
    return map;
}

Queue *queue(uint32_t id) {
    std::lock_guard guard(mpLock);
    auto it = mpQueues.find(id);
    return it == mpQueues.end() ? nullptr : it->second;
}
Event *event(uint32_t id) {
    std::lock_guard guard(mpLock);
    auto it = mpEvents.find(id);
    return it == mpEvents.end() ? nullptr : it->second;
}
void notify(Queue *q, uint32_t a, uint32_t b, uint32_t c) {
    std::lock_guard guard(q->lock);
    q->messages.push_back({a, b, c});
    q->changed.notify_one();
}
}  // namespace

// OSStatus MPCreateQueue(MPQueueID *), MPDeleteQueue(MPQueueID)
B32_THUNK(_MPCreateQueue) {
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(mpLock);
    uint32_t id = nextMpId++;
    mpQueues[id] = new Queue;
    c.mem.write<uint32_t>(out, id);
    c.ret(0);
}
B32_THUNK(_MPDeleteQueue) {
    uint32_t id = c.args.u32();
    std::lock_guard guard(mpLock);
    // Kept: a task blocked on it would wake to freed memory. A deleted queue is an unknown one.
    c.ret(mpQueues.erase(id) ? 0 : kMPInvalidIDErr);
}
// OSStatus MPNotifyQueue(MPQueueID, void *param1, void *param2, void *param3)
B32_THUNK(_MPNotifyQueue) {
    Queue *q = queue(c.args.u32());
    uint32_t a = c.args.u32(), b = c.args.u32(), d = c.args.u32();
    if (!q) {
        c.ret(kMPInvalidIDErr);
        return;
    }
    notify(q, a, b, d);
    c.ret(0);
}
// OSStatus MPWaitOnQueue(MPQueueID, void **param1, void **param2, void **param3, Duration)
B32_THUNK(_MPWaitOnQueue) {
    Queue *q = queue(c.args.u32());
    GuestAddr out[3] = {c.args.ptr(), c.args.ptr(), c.args.ptr()};
    int32_t timeout = c.args.i32();
    if (!q) {
        c.ret(kMPInvalidIDErr);
        return;
    }
    std::unique_lock guard(q->lock);
    auto ready = [&] { return !q->messages.empty(); };
    if (timeout == kDurationForever)
        q->changed.wait(guard, ready);
    else if (timeout == kDurationImmediate ? !ready() : !q->changed.wait_for(guard, waitFor(timeout), ready)) {
        c.ret(kMPTimeoutErr);
        return;
    }
    std::array<uint32_t, 3> message = q->messages.front();
    q->messages.pop_front();
    for (int i = 0; i < 3; i++)
        if (out[i]) c.mem.write<uint32_t>(out[i], message[size_t(i)]);
    c.ret(0);
}

// OSStatus MPCreateEvent(MPEventID *), MPDeleteEvent(MPEventID)
B32_THUNK(_MPCreateEvent) {
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(mpLock);
    uint32_t id = nextMpId++;
    mpEvents[id] = new Event;
    c.mem.write<uint32_t>(out, id);
    c.ret(0);
}
B32_THUNK(_MPDeleteEvent) {
    uint32_t id = c.args.u32();
    std::lock_guard guard(mpLock);
    c.ret(mpEvents.erase(id) ? 0 : kMPInvalidIDErr);
}
// OSStatus MPSetEvent(MPEventID, MPEventFlags): the flags are added to the event's.
B32_THUNK(_MPSetEvent) {
    Event *e = event(c.args.u32());
    uint32_t flags = c.args.u32();
    if (!e) {
        c.ret(kMPInvalidIDErr);
        return;
    }
    std::lock_guard guard(e->lock);
    e->flags |= flags;
    e->changed.notify_all();
    c.ret(0);
}
// OSStatus MPWaitForEvent(MPEventID, MPEventFlags *flags, Duration): until some flag is set, which are then
// the caller's and cleared.
B32_THUNK(_MPWaitForEvent) {
    Event *e = event(c.args.u32());
    GuestAddr out = c.args.ptr();
    int32_t timeout = c.args.i32();
    if (!e) {
        c.ret(kMPInvalidIDErr);
        return;
    }
    std::unique_lock guard(e->lock);
    auto ready = [&] { return e->flags != 0; };
    if (timeout == kDurationForever)
        e->changed.wait(guard, ready);
    else if (timeout == kDurationImmediate ? !ready() : !e->changed.wait_for(guard, waitFor(timeout), ready)) {
        c.ret(kMPTimeoutErr);
        return;
    }
    if (out) c.mem.write<uint32_t>(out, e->flags);
    e->flags = 0;
    c.ret(0);
}

// OSStatus MPCreateTask(TaskProc entry, void *parameter, ByteCount stackSize, MPQueueID notifyQueue,
//                       void *terminationParameter1, void *terminationParameter2, MPTaskOptions, MPTaskID *):
// a guest thread running entry(parameter). When it ends, the notify queue (if any) gets the two termination
// parameters and what entry returned (or MPExit was given).
B32_THUNK(_MPCreateTask) {
    GuestAddr entry = c.args.ptr();
    uint32_t parameter = c.args.u32();
    c.args.u32();  // stack size: a guest thread's stack is the runtime's to size
    uint32_t notifyQueue = c.args.u32(), term1 = c.args.u32(), term2 = c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    uint32_t id;
    {
        std::lock_guard guard(mpLock);
        id = nextMpId++;
    }
    if (out) c.mem.write<uint32_t>(out, id);  // before it runs, as the task may look itself up
    Queue *q = notifyQueue ? queue(notifyQueue) : nullptr;
    GuestAddr thread = startGuestThread(c.rt, entry, parameter, [q, term1, term2](uint32_t result) {
        if (q) notify(q, term1, term2, result);
    });
    std::lock_guard guard(mpLock);
    taskOfThread()[thread] = id;
    c.ret(0);
}
// MPTaskID MPCurrentTaskID(void): the task a thread is; a thread MPCreateTask didn't start is a task too,
// numbered the first time it asks.
// Task-specific storage (Multiprocessing.h): MPAllocateTaskStorageIndex(TaskStorageIndex *), MPSetTaskStorageValue(index,
// value), MPGetTaskStorageValue(index), MPDeallocateTaskStorageIndex(index). Each host thread a guest runs on is a task
// here, so a value is the thread's own; an index nothing set gives 0 (Bubble Trouble keeps per-task data so).
namespace {
std::atomic<uint32_t> nextTaskStorageIndex{1};
thread_local std::unordered_map<uint32_t, uint32_t> taskStorage;
}  // namespace
B32_THUNK(_MPAllocateTaskStorageIndex) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, nextTaskStorageIndex++);
    c.ret(0);
}
B32_THUNK(_MPDeallocateTaskStorageIndex) {
    c.args.u32();
    c.ret(0);
}
B32_THUNK(_MPSetTaskStorageValue) {
    uint32_t index = c.args.u32();
    taskStorage[index] = c.args.u32();
    c.ret(0);
}
B32_THUNK(_MPGetTaskStorageValue) {
    auto it = taskStorage.find(c.args.u32());
    c.ret(it == taskStorage.end() ? 0 : it->second);
}
B32_THUNK(_MPCurrentTaskID) {
    if (!currentTask) {
        GuestAddr self = startedGuestThread();
        std::lock_guard guard(mpLock);
        auto it = taskOfThread().find(self);
        currentTask = it != taskOfThread().end() ? it->second : nextMpId++;
    }
    c.ret(currentTask);
}
// Boolean MPTaskIsPreemptive(MPTaskID; kMPNoID the current task): a task MPCreateTask made is preemptive, the
// program's main thread is not (the cooperative task, which a preemptive one reaches through MPRemoteCall). Answered
// true on the main thread, Super Nisqually went to MPRemoteCall for its loading and never opened its window.
B32_THUNK(_MPTaskIsPreemptive) {
    uint32_t task = c.args.u32();
    if (!task) return c.ret(pthread_main_np() ? 0 : 1);
    std::lock_guard guard(mpLock);
    for (auto &[thread, id] : taskOfThread())
        if (id == task) return c.ret(1);
    c.ret(0);
}
// void *MPRemoteCall(MPRemoteProcedure, void *parameter, MPRemoteContext): the routine run on the main task, which
// the calling task waits for, and its result returned. Mac OS X runs it from the main run loop in the default mode,
// and at once when the main task itself calls (Multiprocessing.h reference). Here it is the main queue, which the main
// run loop drains, or postMainThreadWork when the main thread is in a guest wait itself, whichever comes first. Super
// Nisqually's loading task draws its progress and makes its game window so; it looks the call up by name and
// loaded nothing while there was none.
B32_THUNK(_MPRemoteCall) {
    GuestAddr routine = c.args.ptr();
    uint32_t parameter = c.args.u32();
    c.args.u32();
    if (pthread_main_np()) return c.ret(uint32_t(c.cpu.call(routine, {parameter})));
    struct Remote {
        GuestAddr routine;
        uint32_t parameter, result = 0;
        std::atomic<bool> taken{false};
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
    };
    auto remote = std::make_shared<Remote>();
    remote->routine = routine, remote->parameter = parameter;
    auto run = [remote] {
        if (remote->taken.exchange(true)) return;
        remote->result = uint32_t(Runtime::threadCpu().call(remote->routine, {remote->parameter}));
        dispatch_semaphore_signal(remote->done);
    };
    postMainThreadWork(run);
    dispatch_async_f(dispatch_get_main_queue(), new std::function<void()>(run), [](void *work) {
        auto *f = static_cast<std::function<void()> *>(work);
        (*f)();
        delete f;
    });
    dispatch_semaphore_wait(remote->done, DISPATCH_TIME_FOREVER);
    c.ret(remote->result);
}
// void MPExit(OSStatus status): the task ends here, with that status for its notify queue.
B32_THUNK(_MPExit) { throw Runtime::ThreadExit{c.args.u32()}; }
// OSStatus MPSetTaskWeight(MPTaskID, MPTaskWeight): the host schedules its threads as it sees fit.
B32_THUNK(_MPSetTaskWeight) {
    c.args.u32();
    c.args.u32();
    c.ret(0);
}
// void MPYield(void)
B32_THUNK(_MPYield) { std::this_thread::yield(); }

// LogicalAddress MPAllocateAligned(ByteCount size, UInt8 alignment, MPOpaqueID options): alignment is a power
// of two by its exponent (kMPAllocateDefaultAligned, 0, being eight bytes), and the clear option (1) zeroes it.
B32_THUNK(_MPAllocateAligned) {
    uint32_t size = c.args.u32(), exponent = c.args.u32() & 0xff, options = c.args.u32();
    uint32_t alignment = 1u << std::clamp<uint32_t>(exponent ? exponent : 3, 3, 12);
    GuestAddr block = c.heap.alloc(std::max<uint32_t>(size, 1), std::max<uint32_t>(alignment, 16));
    if (block && (options & 1)) {
        std::vector<uint8_t> zeros(size, 0);
        c.mem.copyIn(block, zeros.data(), size);
    }
    c.ret(block);
}
// void MPFree(LogicalAddress)
B32_THUNK(_MPFree) {
    if (GuestAddr block = c.args.ptr()) c.heap.free(block);
}
// ByteCount MPGetAllocatedBlockSize(LogicalAddress): the block's size as the guest heap keeps it (Ruby 1.8's
// allocator asks, under Gosu's games).
B32_THUNK(_MPGetAllocatedBlockSize) { c.ret(c.heap.sizeOf(c.args.ptr())); }
// void MPBlockCopy(LogicalAddress source, LogicalAddress destination, ByteCount size): the blocks may overlap.
B32_THUNK(_MPBlockCopy) {
    GuestAddr source = c.args.ptr(), destination = c.args.ptr();
    uint32_t size = c.args.u32();
    if (size) std::memmove(c.mem.ptr<uint8_t>(destination), c.mem.ptr<uint8_t>(source), size);
}

// --- launchd and the bootstrap server ------------------------------------------------
// A guest can't reach host services by Mach message, so it finds none of them.

namespace {
constexpr uint32_t kBootstrapUnknownService = 1102;
}
// kern_return_t bootstrap_create_server(mach_port_t bp, cmd_t server_cmd, uid_t, boolean_t on_demand,
// mach_port_t *server_port) and kern_return_t bootstrap_create_service(mach_port_t bp, name_t, mach_port_t *sp):
// launchd no longer starts servers declared this way, and a guest command could not run as a host server anyway.
// Both fail with BOOTSTRAP_NOT_PRIVILEGED (1100, servers/bootstrap.h), an answer the header documents. Breakpad's
// OnDemandServer::Initialize declares its crash inspector this way and goes on without it (Roblox).
B32_THUNK(_bootstrap_create_server) {
    c.args.u32();
    std::string command = c.mem.cstr(c.args.ptr());
    c.args.u32(), c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    log("bootstrap_create_server(%s): not privileged", command.c_str());
    c.ret(1100u);
}
B32_THUNK(_bootstrap_create_service) {
    c.args.u32();
    std::string service = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    log("bootstrap_create_service(%s): not privileged", service.c_str());
    c.ret(1100u);
}
// kern_return_t bootstrap_look_up(mach_port_t bp, const name_t service_name, mach_port_t *sp)
// Steam's ipcserver is the one host service a guest reaches: its messages are simple (no descriptors),
// so they read the same in a 32-bit guest, and libsteam_api asks it for Steam's folder before loading
// steamclient.dylib (see core/thunks/steam.mm).
B32_THUNK(_bootstrap_look_up) {
    c.args.u32();
    std::string service = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    // A name a guest process this one started registered (machlink.cpp: Cider's wineserver).
    machLinkNoteRuntime(c.rt);
    uint32_t linked = 0;
    if (machLinkLookUp(service, linked)) {
        log("bootstrap_look_up(%s): registered by a process this one started", service.c_str());
        if (out) c.mem.write<uint32_t>(out, linked);
        return c.ret(0);
    }
    if (service != "com.valvesoftware.steam.ipctool") return c.ret(kBootstrapUnknownService);
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = ::bootstrap_look_up(bootstrap_port, service.c_str(), &port);
    if (out) c.mem.write<uint32_t>(out, port);
    log("bootstrap_look_up(%s) -> %d", service.c_str(), kr);
    c.ret(uint32_t(kr));
}
B32_THUNK(_launch_data_alloc) { c.ret(0); }
B32_THUNK(_launch_data_new_string) { c.ret(0); }
B32_THUNK(_launch_data_dict_insert) { c.ret(0); }
B32_THUNK(_launch_data_free) {}
B32_THUNK(_launch_msg) { c.ret(0); }

// --- CarbonCore's atomic arithmetic (DriverSynchronization.h) ----------------------------------------
// Each answers the value from before.

// SInt32 IncrementAtomic(SInt32 *), DecrementAtomic(SInt32 *), AddAtomic(SInt32 amount, SInt32 *)
B32_THUNK(_IncrementAtomic) { c.ret(uint32_t(c.mem.atomicUpdate<int32_t>(c.args.ptr(), [](int32_t v) { return v + 1; }))); }
B32_THUNK(_DecrementAtomic) { c.ret(uint32_t(c.mem.atomicUpdate<int32_t>(c.args.ptr(), [](int32_t v) { return v - 1; }))); }
B32_THUNK(_AddAtomic) {
    int32_t amount = c.args.i32();
    c.ret(uint32_t(c.mem.atomicUpdate<int32_t>(c.args.ptr(), [amount](int32_t v) { return v + amount; })));
}

// UInt32 BitAndAtomic(UInt32 mask, UInt32 *value), BitOrAtomic, BitXorAtomic: each answers the value from before
// (the 8- and 16-bit forms are not here: guest atomics are 4 or 8 bytes).
namespace {
template <typename T, typename Op>
void bitAtomic(Call &c, Op op) {
    T mask = T(c.args.u32());
    c.ret(uint32_t(c.mem.atomicUpdate<T>(c.args.ptr(), [&](T v) { return T(op(v, mask)); })));
}
}  // namespace
B32_THUNK(_BitAndAtomic) { bitAtomic<uint32_t>(c, [](auto v, auto m) { return v & m; }); }
B32_THUNK(_BitOrAtomic) { bitAtomic<uint32_t>(c, [](auto v, auto m) { return v | m; }); }
B32_THUNK(_BitXorAtomic) { bitAtomic<uint32_t>(c, [](auto v, auto m) { return v ^ m; }); }

// Boolean CompareAndSwap(UInt32 old, UInt32 new, UInt32 *value): the swap, if the value was still the old one.
B32_THUNK(_CompareAndSwap) {
    uint32_t expected = c.args.u32(), desired = c.args.u32();
    c.ret(c.mem.atomicCompareExchange<uint32_t>(c.args.ptr(), expected, desired) ? 1 : 0);
}
// Boolean TestAndSet(UInt32 bit, void *start), TestAndClear: the bit numbered from the first byte's high bit;
// the answer is whether it was set before.
namespace {
// Atomically, on the aligned word that holds the byte: the mask is laid out as the byte's place in memory.
bool changeBit(Call &c, bool set) {
    uint32_t bit = c.args.u32();
    GuestAddr byte = c.args.ptr() + bit / 8;
    uint8_t layout[4] = {0, 0, 0, 0};
    layout[byte % 4] = uint8_t(0x80 >> (bit % 8));
    uint32_t raw;
    std::memcpy(&raw, layout, 4);
    uint32_t mask = GuestMemory::inGuestOrder(raw);
    uint32_t before = c.mem.atomicUpdate<uint32_t>(byte & ~3u, [&](uint32_t v) { return set ? v | mask : v & ~mask; });
    return before & mask;
}
}  // namespace
B32_THUNK(_TestAndSet) { c.ret(changeBit(c, true)); }
B32_THUNK(_TestAndClear) { c.ret(changeBit(c, false)); }

// --- the 80-bit extended (fp.h's extended80: an exponent word, then the mantissa in four words) ------------

// void dtox80(const double *x, extended80 *out): the double exactly, with the 64-bit mantissa's integer bit.
B32_THUNK(_dtox80) {
    GuestAddr in = c.args.ptr(), out = c.args.ptr();
    double x = c.mem.read<double>(in);
    uint16_t sign = std::signbit(x) ? 0x8000 : 0, exponent = 0;
    uint64_t mantissa = 0;
    if (std::isnan(x)) {
        exponent = 0x7fff;
        mantissa = 0xC000000000000000ull;
    } else if (std::isinf(x)) {
        exponent = 0x7fff;
        mantissa = 0x8000000000000000ull;
    } else if (x != 0) {
        int e = 0;
        double fraction = std::frexp(std::fabs(x), &e);  // [0.5, 1)
        exponent = uint16_t(e - 1 + 16383);
        mantissa = uint64_t(std::ldexp(fraction, 64));
    }
    const uint16_t words[5] = {uint16_t(sign | exponent), uint16_t(mantissa >> 48), uint16_t(mantissa >> 32), uint16_t(mantissa >> 16),
                               uint16_t(mantissa)};
    c.mem.writeArray<uint16_t>(out, words, 5);
}
// double x80tod(const extended80 *)
B32_THUNK(_x80tod) {
    GuestAddr in = c.args.ptr();
    std::vector<uint16_t> words = c.mem.readArray<uint16_t>(in, 5);
    int exponent = words[0] & 0x7fff;
    uint64_t mantissa = uint64_t(words[1]) << 48 | uint64_t(words[2]) << 32 | uint64_t(words[3]) << 16 | words[4];
    double x = exponent == 0x7fff ? (mantissa << 1 ? NAN : INFINITY) : std::ldexp(double(mantissa), exponent - 16383 - 63);
    c.retF64((words[0] & 0x8000) ? -x : x);
}

// --- fp.h's decimal conversions (the old SANE interface, still in libSystem) --------------------------------

// void num2dec(const decform *format, double_t x, decimal *out).
// decform: a style byte (0 for a count of significant digits, 1 for a count of digits after the point), a
// spare byte, the count as a short. decimal: a sign byte, a spare byte, the exponent as a short, then the
// digits as a length byte and up to 36 characters. The value is the digits read as a whole number, times
// ten to the exponent. Zero is the one digit "0", an infinity is "I" and a NaN is "N".
B32_THUNK(_num2dec) {
    constexpr int kMostDigits = 36;
    GuestAddr format = c.args.ptr();
    double x = c.args.f64();
    GuestAddr out = c.args.ptr();
    bool fixed = c.mem.read<uint8_t>(format) == 1;
    int count = c.mem.read<int16_t>(format + 2);
    std::string digits;
    int exponent = 0;
    double magnitude = std::fabs(x);
    if (std::isnan(x)) {
        digits = "N";
    } else if (std::isinf(x)) {
        digits = "I";
    } else if (magnitude == 0) {
        digits = "0";
    } else {
        char text[512];
        if (fixed) {
            int places = std::max(0, std::min(count, 100));
            std::snprintf(text, sizeof text, "%.*f", places, magnitude);
            for (const char *p = text; *p; p++)
                if (*p != '.') digits += *p;
            digits.erase(0, std::min(digits.find_first_not_of('0'), digits.size()));
            exponent = -places;
            if (digits.empty()) {
                digits = "0";
                exponent = 0;
            }
        }
        // That many significant digits, which is also what a fixed form too long to hold comes down to.
        if (!fixed || int(digits.size()) > kMostDigits) {
            int significant = fixed ? kMostDigits : std::max(1, std::min(count, kMostDigits));
            std::snprintf(text, sizeof text, "%.*e", significant - 1, magnitude);
            digits.clear();
            const char *p = text;
            for (; *p && *p != 'e'; p++)
                if (*p != '.') digits += *p;
            exponent = std::atoi(p + 1) - (significant - 1);
        }
    }
    c.mem.write<uint8_t>(out, std::signbit(x) ? 1 : 0);
    c.mem.write<uint8_t>(out + 1, 0);
    c.mem.write<int16_t>(out + 2, int16_t(exponent));
    c.mem.write<uint8_t>(out + 4, uint8_t(digits.size()));
    c.mem.copyIn(out + 5, digits.data(), digits.size());
}

// char *strsep(char **stringp, const char *delim): the token at *stringp, ended at the first delimiter (which
// becomes a NUL), and *stringp moved past it, or to NULL after the last token.
B32_THUNK(_strsep) {
    GuestAddr stringp = c.args.ptr(), delim = c.args.ptr();
    GuestAddr token = stringp ? c.mem.read<uint32_t>(stringp) : 0;
    if (!token) {
        c.ret(0);
        return;
    }
    const char *delimiters = delim ? c.mem.cstr(delim) : "";
    GuestAddr p = token;
    for (;; p++) {
        char ch = char(c.mem.read<uint8_t>(p));
        if (ch && !std::strchr(delimiters, ch)) continue;
        if (ch) {
            c.mem.write<uint8_t>(p, 0);
            c.mem.write<uint32_t>(stringp, p + 1);
        } else {
            c.mem.write<uint32_t>(stringp, 0);
        }
        break;
    }
    c.ret(token);
}

// --- NSModule: finding a symbol by name ---------------------------------------------------------
// Old code finds optional functions (OpenGL's extensions, Doom 3's) with these instead of dlsym.
// Names come with their leading underscore, as the registry spells them. A symbol is the address
// of its stub, and its address is itself.

// bool NSIsSymbolNameDefined(const char *) and NSIsSymbolNameDefinedWithHint(name, libraryHint)
B32_THUNK(_NSIsSymbolNameDefined) { c.ret(ThunkRegistry::find(c.mem.cstr(c.args.ptr())) ? 1 : 0); }
B32_THUNK(_NSIsSymbolNameDefinedWithHint) { c.ret(ThunkRegistry::find(c.mem.cstr(c.args.ptr())) ? 1 : 0); }
// NSSymbol NSLookupAndBindSymbol(const char *) and NSLookupAndBindSymbolWithHint(name, libraryHint)
B32_THUNK(_NSLookupAndBindSymbol) {
    std::string name = c.mem.cstr(c.args.ptr());
    if (getenv("B32_TRACE_LOOKUP")) log("NSLookupAndBindSymbol(%s) (macos.cpp)", name.c_str());
    c.ret(ThunkRegistry::find(name) ? c.rt.thunks().stubFor(name) : 0);
}
B32_THUNK(_NSLookupAndBindSymbolWithHint) {
    std::string name = c.mem.cstr(c.args.ptr());
    c.ret(ThunkRegistry::find(name) ? c.rt.thunks().stubFor(name) : 0);
}
// void *NSAddressOfSymbol(NSSymbol)
B32_THUNK(_NSAddressOfSymbol) { c.ret(c.args.u32()); }

// --- the Thread Manager ------------------------------------------------------------------------------------------
// Its threads are cooperative, as they were: each is a guest thread of its own, but only one of them runs guest code
// at a time, the holder of "the turn", and the turn passes only where the Thread Manager passed it: when the holder
// yields (YieldToAnyThread, YieldToThread), stops itself, disposes of itself or ends. Code written for that keeps
// shared counters without atomics (Bink's lock is a counter each side increments and waits to see at 1: run truly
// alongside, two increments collided and both sides waited for ever: Zoombinis Mountain Rescue). The application's
// thread holds the turn from the first NewThread. Interrupt-time code (sound callbacks, file completions) runs outside
// it. The application's thread is kApplicationThreadID (2); the others are numbered from 3. A thread made suspended
// (kNewSuspend) waits until SetThreadState makes it ready. One disposed of by another runs on until it yields, then
// never gets the turn again.
namespace {
constexpr uint32_t kCurrentThreadID = 1, kApplicationThreadID = 2, kNewSuspend = 1;
constexpr uint16_t kReadyThreadState = 0, kStoppedThreadState = 1;
struct ManagedThread {
    bool ready = true, disposed = false;
};
std::mutex managedLock;  // guards everything below
std::condition_variable turnChanged;
std::unordered_map<uint32_t, ManagedThread *> managed;
std::unordered_map<GuestAddr, uint32_t> managedByHandle;  // a started thread's pthread_t -> its ThreadID
uint32_t nextManagedId = 3;
bool turnsTaken = false;    // the Thread Manager is in use: the turn is passed
uint32_t turnHolder = 0;    // ThreadID holding the turn, 0 for none
uint64_t turnsGiven = 0;    // how many times the turn was taken, for a yield to see that another had it
uint32_t turnWaiters = 0;
uint32_t turnTarget = 0;    // the ThreadID that YieldToThread gives the turn to, until it has it

uint32_t currentThreadIdLocked() {
    GuestAddr self = startedGuestThread();
    auto it = self ? managedByHandle.find(self) : managedByHandle.end();
    return it == managedByHandle.end() ? kApplicationThreadID : it->second;
}
uint32_t currentThreadId() {
    std::lock_guard guard(managedLock);
    return currentThreadIdLocked();
}
bool mayRun(uint32_t id) {
    if (id == kApplicationThreadID) return true;
    auto it = managed.find(id);
    return it != managed.end() && it->second->ready && !it->second->disposed;
}
// Waits for the turn and takes it (with the lock held).
// Waits on the turn's condition. The application's own thread keeps doing the work queued for it meanwhile, every
// 5 ms: another thread holding the turn may be waiting on that (Cythera's game thread makes its windows, which
// AppKit makes only on the main thread).
template <typename Pred> void waitForTurn(std::unique_lock<std::mutex> &guard, Pred pred) {
    if (!pthread_main_np()) return turnChanged.wait(guard, pred);
    while (!pred()) {
        if (turnChanged.wait_for(guard, std::chrono::milliseconds(5), pred)) return;
        guard.unlock();
        runMainThreadWork();
        guard.lock();
    }
}
void takeTurn(std::unique_lock<std::mutex> &guard, uint32_t id) {
    turnWaiters++;
    waitForTurn(guard, [&] { return turnHolder == 0 && mayRun(id) && (!turnTarget || turnTarget == id || !mayRun(turnTarget)); });
    turnWaiters--;
    turnTarget = 0;
    turnHolder = id;
    turnsGiven++;
}
void giveTurn(uint32_t id) {
    if (turnHolder == id) turnHolder = 0;
    turnChanged.notify_all();
}

// Yields the turn and takes it back once another thread has had it, or straight away if none is waiting; on the
// application's thread, its own work also runs meanwhile (at most every 5 ms): work queued for the main thread and one
// turn of its run loop (its dispatch queue: the screen's refresh), as yielding let everything else run.
// A thread's switch procedures (SetThreadSwitcher): called with (ThreadID, param) on its own thread as it gives up the
// turn (out) and once it has it back (in). Storm (StarCraft's library) keeps its thin threads' state so.
struct Switchers {
    GuestAddr in = 0, inParam = 0, out = 0, outParam = 0;
};
std::map<uint32_t, Switchers> switchers;  // by ThreadID, under managedLock
void callSwitcher(uint32_t id, bool in) {
    GuestAddr proc = 0, param = 0;
    {
        std::lock_guard guard(managedLock);
        auto it = switchers.find(id);
        if (it == switchers.end()) return;
        proc = in ? it->second.in : it->second.out;
        param = in ? it->second.inParam : it->second.outParam;
    }
    if (Cpu *cpu = proc ? Runtime::currentCpu() : nullptr) cpu->call(proc, {id, param});
}
// YieldToThread gives the turn to one thread, and does no more: REALbasic yields so until its next thread runs, and an event handled
// on the application's thread meanwhile was in the wrong thread for its stack check (Name Validator's StackOverflowException).
void yieldHere(uint32_t to = 0) {
    runDeferredHere();  // completions of this thread's asynchronous calls, while it still holds the turn
    uint32_t self;
    bool holds;
    {
        std::lock_guard guard(managedLock);
        self = currentThreadIdLocked();
        holds = turnsTaken && turnHolder == self;
    }
    if (holds) callSwitcher(self, false);
    {
        std::unique_lock guard(managedLock);
        uint32_t id = currentThreadIdLocked();
        if (turnsTaken && turnHolder == id) {
            uint64_t before = turnsGiven;
            turnTarget = to != id && to != kCurrentThreadID && mayRun(to) ? to : 0;
            giveTurn(id);
            waitForTurn(guard, [&] { return turnsGiven != before || turnWaiters == 0; });
            takeTurn(guard, id);
        } else {
            guard.unlock();
            std::this_thread::yield();
        }
    }
    if (holds) callSwitcher(self, true);
    if (!pthread_main_np() || (to && holds)) return;
    static std::chrono::steady_clock::time_point last;
    auto now = std::chrono::steady_clock::now();
    if (now - last < std::chrono::milliseconds(5)) return;
    last = now;
    // Not from inside such a turn: a run loop source of AIR's yields in its callback, each yield ran the source again a level
    // deeper, and CoreFoundation stopped the process at its limit (Incredipede's opening story, after 33 s). The outer
    // turn's place on the stack marks it, and a yield from higher up means that the turn is over, by longjmp too.
    static char *turn = nullptr;
    char here;
    if (turn && &here < turn) return;
    turn = &here;
    runMainThreadWork();
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
    turn = nullptr;
}
}  // namespace

// void Delay(unsigned long ticks, unsigned long *finalTicks): waits that many sixtieths of a second, yielding as it
// goes (the application's own work runs meanwhile on its thread); finalTicks gets TickCount at the end.
B32_THUNK(_Delay) {
    uint32_t ticks = c.args.u32();
    GuestAddr out = c.args.ptr();
    auto until = std::chrono::steady_clock::now() + std::chrono::microseconds(uint64_t(ticks) * 1000000 / 60);
    while (std::chrono::steady_clock::now() < until) {
        yieldHere();
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
    }
    if (out) {
        struct timespec ts;  // TickCount's clock (the system's uptime)
        clock_gettime(CLOCK_UPTIME_RAW, &ts);
        c.mem.write<uint32_t>(out, uint32_t((double(ts.tv_sec) + ts.tv_nsec / 1e9) * 60));
    }
}
// Fixed FixMul(Fixed, Fixed), FixDiv(Fixed, Fixed): 16.16 arithmetic; dividing by zero gives the largest value of
// the dividend's sign, as the Toolbox did.
B32_THUNK(_FixMul) {
    int64_t a = int32_t(c.args.u32()), b = int32_t(c.args.u32());
    c.ret(uint32_t(int32_t(std::clamp<int64_t>((a * b) >> 16, INT32_MIN, INT32_MAX))));
}
B32_THUNK(_FixDiv) {
    int64_t a = int32_t(c.args.u32()), b = int32_t(c.args.u32());
    if (b == 0) return c.ret(a < 0 ? 0x80000000u : 0x7FFFFFFFu);
    c.ret(uint32_t(int32_t(std::clamp<int64_t>((a << 16) / b, INT32_MIN, INT32_MAX))));
}
// Fixed FixRatio(short numer, short denom): numer / denom in 16.16, the largest value of numer's sign for 0.
B32_THUNK(_FixRatio) {
    int64_t a = int16_t(c.args.i32()), b = int16_t(c.args.i32());
    if (b == 0) return c.ret(a < 0 ? 0x80000000u : 0x7FFFFFFFu);
    c.ret(uint32_t(int32_t(std::clamp<int64_t>((a << 16) / b, INT32_MIN, INT32_MAX))));
}
// Fixed FixMulDiv(Fixed, Fixed multiplier, Fixed divisor), FixATan2(SInt32 x, SInt32 y) (radians). A Fract is 2.30: FracMul, FracDiv, FracSqrt, and FracSin and FracCos of a
// Fixed in radians.
namespace {
uint32_t clamped(double v) { return uint32_t(int32_t(std::clamp(std::round(v), double(INT32_MIN), double(INT32_MAX)))); }
constexpr double kFract = 1073741824.0;
// A `wide`: its halves in the guest's order.
int64_t readWide(Call &c, GuestAddr at) { return int64_t(c.mem.read<uint64_t>(at)); }
void writeWide(Call &c, GuestAddr at, int64_t v) { c.mem.write<uint64_t>(at, uint64_t(v)); }
}  // namespace
B32_THUNK(_FixMulDiv) {
    const double a = c.args.i32(), b = c.args.i32(), d = c.args.i32();
    c.ret(d ? clamped(a * b / d) : a * b < 0 ? 0x80000000u : 0x7FFFFFFFu);
}
B32_THUNK(_FixATan2) {
    const double x = c.args.i32(), y = c.args.i32();
    c.ret(clamped(std::atan2(y, x) * 65536));
}
B32_THUNK(_FracMul) {
    const double a = c.args.i32(), b = c.args.i32();
    c.ret(clamped(a * b / kFract));
}
B32_THUNK(_FracDiv) {
    const double a = c.args.i32(), b = c.args.i32();
    c.ret(b ? clamped(a / b * kFract) : a < 0 ? 0x80000000u : 0x7FFFFFFFu);
}
B32_THUNK(_FracSin) { c.ret(clamped(std::sin(c.args.i32() / 65536.0) * kFract)); }
B32_THUNK(_FracCos) { c.ret(clamped(std::cos(c.args.i32() / 65536.0) * kFract)); }
B32_THUNK(_FracSqrt) { c.ret(clamped(std::sqrt(c.args.u32() / kFract) * kFract)); }
// wide *WideAdd(wide *, const wide *), WideSubtract, WideMultiply(SInt32, SInt32, wide *), WideShift(wide *, SInt32 right), UInt32 WideSquareRoot(const wide *); void
// CompFixMul(wide *, Fixed, wide *): each gives its target back.
B32_THUNK(_WideAdd) {
    const GuestAddr to = c.args.ptr(), from = c.args.ptr();
    writeWide(c, to, int64_t(uint64_t(readWide(c, to)) + uint64_t(readWide(c, from))));
    c.ret(to);
}
B32_THUNK(_WideSubtract) {
    const GuestAddr to = c.args.ptr(), from = c.args.ptr();
    writeWide(c, to, int64_t(uint64_t(readWide(c, to)) - uint64_t(readWide(c, from))));
    c.ret(to);
}
B32_THUNK(_WideMultiply) {
    const int64_t a = c.args.i32(), b = c.args.i32();
    const GuestAddr to = c.args.ptr();
    writeWide(c, to, a * b);
    c.ret(to);
}
B32_THUNK(_WideShift) {  // to the right, rounded, or to the left by a negative count
    const GuestAddr to = c.args.ptr();
    const int32_t by = c.args.i32();
    int64_t v = readWide(c, to);
    if (by > 0) v = by > 63 ? 0 : (v >> by) + (v >> (by - 1) & 1);
    else if (by < 0) v = by < -63 ? 0 : int64_t(uint64_t(v) << -by);
    writeWide(c, to, v);
    c.ret(to);
}
B32_THUNK(_WideSquareRoot) { c.ret(uint32_t(std::sqrt((long double)uint64_t(readWide(c, c.args.ptr()))))); }
B32_THUNK(_CompFixMul) {
    const GuestAddr from = c.args.ptr();
    const int32_t by = c.args.i32();
    writeWide(c, c.args.ptr(), int64_t(__int128(readWide(c, from)) * by >> 16));
}
// void Enqueue(QElemPtr, QHdrPtr): the element put at the queue's tail (OSUtils.h, 68k-aligned: QHdr qFlags 0,
// qHead 2, qTail 6; an element's qLink at 0).
static std::mutex queueLock;
B32_THUNK(_Enqueue) {
    GuestAddr element = c.args.ptr(), header = c.args.ptr();
    std::lock_guard guard(queueLock);
    c.mem.write<uint32_t>(element, 0);
    if (GuestAddr tail = c.mem.read<uint32_t>(header + 6)) c.mem.write<uint32_t>(tail, element);
    else c.mem.write<uint32_t>(header + 2, element);
    c.mem.write<uint32_t>(header + 6, element);
}
// OSErr Dequeue(QElemPtr, QHdrPtr): the element out of the queue, qErr (-1) when it isn't in it.
B32_THUNK(_Dequeue) {
    GuestAddr element = c.args.ptr(), header = c.args.ptr();
    std::lock_guard guard(queueLock);
    GuestAddr before = 0;
    for (GuestAddr at = c.mem.read<uint32_t>(header + 2); at; before = at, at = c.mem.read<uint32_t>(at)) {
        if (at != element) continue;
        const GuestAddr next = c.mem.read<uint32_t>(at);
        c.mem.write<uint32_t>(before ? before : header + 2, next);
        if (c.mem.read<uint32_t>(header + 6) == element) c.mem.write<uint32_t>(header + 6, before);
        return c.ret(0);
    }
    c.ret(uint32_t(-1));
}
// void SleepQInstall(SleepQRecPtr): there are no sleep requests to pass on.
B32_THUNK(_SleepQInstall) { c.args.ptr(); }
// Boolean OTAtomicSetBit(UInt8 *, OTByteCount bit): the bit set (bit 0 the mask 0x01, OpenTransport.h), its old
// value returned.
B32_THUNK(_OTAtomicSetBit) {
    GuestAddr byte = c.args.ptr();
    uint32_t bit = c.args.u32() & 7;
    uint8_t old = __atomic_fetch_or(c.mem.ptr<uint8_t>(byte), uint8_t(1u << bit), __ATOMIC_SEQ_CST);
    c.ret((old >> bit) & 1);
}
// long BitAnd(long, long)
B32_THUNK(_BitAnd) {
    uint32_t a = c.args.u32(), b = c.args.u32();
    c.ret(a & b);
}
// short Random(void): QuickDraw's generator (randSeed times 16807 modulo 2^31 - 1), its low 16 bits as a signed
// number, -32768 turned into 0.
namespace {
std::mutex randomLock;
uint64_t randomSeed = 1;
}  // namespace
B32_THUNK(_Random) {
    std::lock_guard guard(randomLock);
    uint64_t &seed = randomSeed;
    seed = seed * 16807 % 2147483647;
    int16_t value = int16_t(seed & 0xFFFF);
    c.ret(uint32_t(int32_t(value == -32768 ? 0 : value)));
}
namespace {
// Mac Roman letters as the Toolbox compared them: case folded unless caseSens, diacritics dropped unless diacSens
// (the accented capitals and smalls of 0x80-0x9F and 0xCB-0xCF, 0xE5-0xF4 as their plain letters).
uint8_t foldMacRoman(uint8_t ch, bool caseSens, bool diacSens) {
    static const char plain[] = "AACENOUaaaaaaceeeeiiiinooooouuuu";  // 0x80-0x9F
    if (!diacSens && ch >= 0x80 && ch <= 0x9F) ch = uint8_t(plain[ch - 0x80]);
    if (!diacSens) {
        switch (ch) {
        case 0xCB: case 0xCC: case 0xE5: case 0xE7: ch = 'A'; break;
        case 0xCD: case 0xEF: case 0xF1: case 0xF4: ch = 'O'; break;
        case 0xE6: case 0xE8: case 0xE9: ch = 'E'; break;
        case 0xEA: case 0xEB: case 0xEC: case 0xED: ch = 'I'; break;
        case 0xF2: case 0xF3: ch = 'U'; break;
        default: break;
        }
    }
    if (!caseSens && ch >= 'a' && ch <= 'z') ch = uint8_t(ch - 32);
    return ch;
}
}  // namespace
// Boolean EqualString(ConstStr255Param, ConstStr255Param, Boolean caseSens, Boolean diacSens)
B32_THUNK(_EqualString) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr();
    bool caseSens = c.args.u32() & 0xFF, diacSens = c.args.u32() & 0xFF;
    uint8_t na = a ? c.mem.read<uint8_t>(a) : 0, nb = b ? c.mem.read<uint8_t>(b) : 0;
    if (na != nb) return c.ret(0);
    for (uint32_t i = 1; i <= na; i++)
        if (foldMacRoman(c.mem.read<uint8_t>(a + i), caseSens, diacSens) != foldMacRoman(c.mem.read<uint8_t>(b + i), caseSens, diacSens))
            return c.ret(0);
    c.ret(1);
}
// void UpperString(Str255, Boolean diacSens): in place.
B32_THUNK(_UpperString) {
    GuestAddr s = c.args.ptr();
    bool diacSens = c.args.u32() & 0xFF;
    if (!s) return;
    uint8_t n = c.mem.read<uint8_t>(s);
    for (uint32_t i = 1; i <= n; i++) c.mem.write<uint8_t>(s + i, foldMacRoman(c.mem.read<uint8_t>(s + i), false, diacSens));
}
// ThreadEntryUPP NewThreadEntryUPP(ThreadEntryProcPtr), and the other Thread Manager UPPs: the procedure itself.
B32_THUNK(_NewThreadEntryUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_DisposeThreadEntryUPP) { c.args.ptr(); }
// OSErr NewThread(ThreadStyle, ThreadEntryTPP entry, void *parameter, Size stackSize, ThreadOptions options,
//                 void **result, ThreadID *made)
B32_THUNK(_NewThread) {
    c.args.u32();
    GuestAddr entry = c.args.ptr(), parameter = c.args.ptr();
    c.args.u32();
    uint32_t options = c.args.u32();
    GuestAddr resultOut = c.args.ptr(), madeOut = c.args.ptr();
    auto *thread = new ManagedThread;
    thread->ready = !(options & kNewSuspend);
    uint32_t id;
    Runtime &rt = c.rt;
    {
        std::unique_lock guard(managedLock);
        if (!turnsTaken) {  // from now on the turn is passed; the caller has it
            turnsTaken = true;
            turnHolder = currentThreadIdLocked();
            turnsGiven++;
        }
        id = nextManagedId++;
        managed[id] = thread;
        // The new thread's first act is to wait for the turn; it is registered under the lock before it can ask
        // who it is.
        GuestAddr handle = startGuestThread(rt, entry, parameter, [&rt, id, resultOut](uint32_t result) {
            if (resultOut) rt.mem().write<uint32_t>(resultOut, result);
            std::lock_guard guard(managedLock);
            if (auto it = managed.find(id); it != managed.end()) it->second->disposed = true;
            giveTurn(id);
        }, [id] {
            std::unique_lock guard(managedLock);
            takeTurn(guard, id);
        });
        managedByHandle[handle] = id;
    }
    log("NewThread %u%s", id, thread->ready ? "" : " (suspended)");
    if (madeOut) c.mem.write<uint32_t>(madeOut, id);
    c.ret(0);
}
// OSErr YieldToAnyThread(void), YieldToThread(ThreadID)
// ThreadSchedulerTaskUPP SetThreadScheduler(ThreadSchedulerTaskUPP): the turns go round in order; a program's
// scheduler isn't asked.
B32_THUNK(_SetThreadScheduler) { c.ret(0); }
B32_THUNK(_YieldToAnyThread) {
    static const bool trace = getenv("B32_TRACE_YIELD") != nullptr;
    if (trace && pthread_main_np()) {
        static std::chrono::steady_clock::time_point said;
        if (std::chrono::steady_clock::now() - said > std::chrono::seconds(1)) {
            said = std::chrono::steady_clock::now();
            std::string frames;
            for (uint32_t ret : c.cpu.frameChain(8)) frames += " " + std::to_string(ret);
            log("YieldToAnyThread on the main thread from 0x%08x (frames%s)", c.cpu.returnAddress(), frames.c_str());
        }
    }
    yieldHere();
    c.ret(0);
}
B32_THUNK(_YieldToThread) {
    yieldHere(c.args.u32());
    c.ret(0);
}
// OSErr GetCurrentThread(ThreadID *)
B32_THUNK(_GetCurrentThread) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, currentThreadId());
    c.ret(0);
}
// OSErr SetThreadState(ThreadID, ThreadState, ThreadID suggested): stopped (1) waits, without the turn, until made
// ready (0) again.
B32_THUNK(_SetThreadState) {
    uint32_t id = c.args.u32();
    uint16_t state = uint16_t(c.args.u32());
    // A thread stopping itself hands over the turn, as a yield does: its asynchronous calls' completions first
    // (Storm's ReadFile starts a read, then stops its thread until the completion routine wakes it).
    c.args.u32();
    if (state == kStoppedThreadState) runDeferredHere();
    std::unique_lock guard(managedLock);
    uint32_t self = currentThreadIdLocked();
    if (id == kCurrentThreadID) id = self;
    auto it = managed.find(id);
    if (it == managed.end()) return c.ret(id == kApplicationThreadID ? 0 : uint32_t(int32_t(-618)));  // threadNotFoundErr
    it->second->ready = state != kStoppedThreadState;
    turnChanged.notify_all();
    if (!it->second->ready && id == self) {
        giveTurn(self);
        takeTurn(guard, self);  // once made ready again
    }
    c.ret(0);
}
// OSErr GetThreadState(ThreadID, ThreadState *)
B32_THUNK(_GetThreadState) {
    uint32_t id = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(managedLock);
    uint32_t self = currentThreadIdLocked();
    if (id == kCurrentThreadID) id = self;
    auto it = managed.find(id);
    uint16_t state = id == self ? 2 : it != managed.end() && !it->second->ready ? kStoppedThreadState : kReadyThreadState;
    if (out) c.mem.write<uint16_t>(out, state);
    c.ret(it != managed.end() || id == kApplicationThreadID ? 0 : uint32_t(int32_t(-618)));
}
// OSErr DisposeThread(ThreadID, void *result, Boolean recycle)
B32_THUNK(_DisposeThread) {
    uint32_t id = c.args.u32();
    c.args.ptr();
    c.args.u32();
    std::unique_lock guard(managedLock);
    uint32_t self = currentThreadIdLocked();
    if (id == kCurrentThreadID) id = self;
    auto it = managed.find(id);
    if (it == managed.end()) return c.ret(uint32_t(int32_t(-618)));
    it->second->disposed = true;
    turnChanged.notify_all();
    if (id == self) {  // a thread ending itself gives up the turn and never runs again
        giveTurn(self);
        turnChanged.wait(guard, [] { return false; });
    }
    c.ret(0);
}
// OSErr ThreadCurrentStackSpace(ThreadID, UInt32 *freeStack): the room left, as a fixed 256 KB (guest threads'
// stacks are larger than a classic thread's; Storm only checks there is some).
B32_THUNK(_ThreadCurrentStackSpace) {
    c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 256 * 1024);
    c.ret(0);
}
// The Thread Manager's other UPPs: the procedure itself.
B32_THUNK(_NewThreadTerminationUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_DisposeThreadTerminationUPP) { c.args.ptr(); }
B32_THUNK(_DisposeThreadSwitchUPP) { c.args.ptr(); }
// OSErr SetThreadTerminator(ThreadID, ThreadTerminationUPP, void *param): kept, not yet called (Storm sets one for
// the application thread, which ends with the program).
B32_THUNK(_SetThreadTerminator) {
    uint32_t id = c.args.u32();
    GuestAddr proc = c.args.ptr();
    log("SetThreadTerminator(%u, 0x%08x): not called at the thread's end", id, proc);
    c.ret(0);
}
// OSErr SetThreadSwitcher(ThreadID, ThreadSwitchUPP, void *param, Boolean inOrOut): true for the procedure called as
// the thread gets the turn, false for the one called as it gives it up.
B32_THUNK(_SetThreadSwitcher) {
    uint32_t id = c.args.u32();
    GuestAddr proc = c.args.ptr(), param = c.args.ptr();
    bool in = c.args.u32() & 0xFF;
    std::lock_guard guard(managedLock);
    if (id == kCurrentThreadID) id = currentThreadIdLocked();
    Switchers &s = switchers[id];
    if (in) s.in = proc, s.inParam = param;
    else s.out = proc, s.outParam = param;
    c.ret(0);
}
// void ThreadBeginCritical(void), ThreadEndCritical(void): only one thread has the turn anyway.
B32_THUNK(_ThreadBeginCritical) { c.ret(0); }
B32_THUNK(_ThreadEndCritical) { c.ret(0); }

// --- the Time Manager ------------------------------------------------------------------------------------------
// A TMTask { qLink 0, qType 4, tmAddr 6 (its TimerUPP), tmCount 10, tmWakeUp 14, tmReserved 18 }: PrimeTime runs
// tmAddr once with the task after the delay (milliseconds if positive, microseconds if negative), from a queue of
// its own as the interrupt-time timer ran it; a routine that wants a regular tick primes the task again (Miles' sound
// service: Zoombinis Mountain Rescue). RmvTime cancels what is pending.
namespace {
std::mutex timeLock;
std::unordered_map<GuestAddr, uint64_t> timeGeneration;  // bumped by RmvTime and each PrimeTime
dispatch_queue_t timeQueue() {
    static dispatch_queue_t queue = dispatch_queue_create("b32.time-manager", DISPATCH_QUEUE_SERIAL);
    return queue;
}
}  // namespace
B32_THUNK(_NewTimerUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_DisposeTimerUPP) { c.args.ptr(); }
// void InsTime(QElemPtr), InsXTime(QElemPtr): the task is known; nothing runs until PrimeTime.
B32_THUNK(_InsTime) {
    GuestAddr task = c.args.ptr();
    std::lock_guard guard(timeLock);
    timeGeneration[task]++;
}
B32_THUNK(_InsXTime) { thunk__InsTime(c); }
// OSErr InstallTimeTask(QElemPtr), InstallXTimeTask(QElemPtr): InsTime, with a result.
B32_THUNK(_InstallTimeTask) {
    thunk__InsTime(c);
    c.ret(0);
}
B32_THUNK(_InstallXTimeTask) {
    thunk__InsTime(c);
    c.ret(0);
}
// SInt32 OTAtomicAdd32(SInt32 amount, SInt32 *value): the sum, stored atomically.
B32_THUNK(_OTAtomicAdd32) {
    int32_t amount = c.args.i32();
    GuestAddr value = c.args.ptr();
    c.ret(c.mem.atomicUpdate<uint32_t>(value, [amount](uint32_t v) { return uint32_t(int32_t(v) + amount); }) + uint32_t(amount));
}
// void RmvTime(QElemPtr): a pending run is cancelled; tmCount gets 0.
B32_THUNK(_RmvTime) {
    GuestAddr task = c.args.ptr();
    {
        std::lock_guard guard(timeLock);
        timeGeneration[task]++;
    }
    c.mem.write<int32_t>(task + 10, 0);
}
// OSErr RemoveTimeTask(QElemPtr): RmvTime, with a result.
B32_THUNK(_RemoveTimeTask) {
    thunk__RmvTime(c);
    c.ret(0);
}
namespace {
void primeTime(Call &c, GuestAddr task, int32_t count) {
    int64_t nanos = count >= 0 ? int64_t(count) * 1000000 : -int64_t(count) * 1000;
    uint64_t generation;
    {
        std::lock_guard guard(timeLock);
        generation = ++timeGeneration[task];
    }
    c.mem.write<int32_t>(task + 10, count);
    GuestMemory *mem = &c.mem;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, nanos), timeQueue(), ^{
        {
            std::lock_guard guard(timeLock);
            if (timeGeneration[task] != generation) return;  // removed or primed again since
        }
        mem->write<int32_t>(task + 10, 0);
        if (GuestAddr routine = mem->read<uint32_t>(task + 6)) Runtime::threadCpu().call(routine, {task});
    });
}
}  // namespace
// void PrimeTime(QElemPtr, long count)
B32_THUNK(_PrimeTime) {
    GuestAddr task = c.args.ptr();
    primeTime(c, task, c.args.i32());
}
// OSErr PrimeTimeTask(QElemPtr, long count): PrimeTime with a result; it also sets qType's high bit, the task is
// active (Timer.h, 10.4u). The Flash Player 10 projector primes its tasks with it (Spectre).
B32_THUNK(_PrimeTimeTask) {
    GuestAddr task = c.args.ptr();
    int32_t count = c.args.i32();
    c.mem.write<uint16_t>(task + 4, uint16_t(c.mem.read<uint16_t>(task + 4) | 0x8000));
    primeTime(c, task, count);
    c.ret(0);
}

#if !defined(B32_GUEST_PPC)
// OSErr GetSharedLibrary(ConstStr63Param name, CFragArchitecture, CFragLoadOptions, CFragConnectionID *, Ptr *mainAddr,
// Str255 errMessage) (CodeFragments.h) in an i386 program: an Intel Mac had no Code Fragment Manager fragments to
// connect to, so cfragNoLibraryErr (-2804), which callers take as "not installed". (A PowerPC program's connects to
// Bridge32's fragments: core/thunks/cfm.cpp.)
B32_THUNK(_GetSharedLibrary) {
    GuestAddr namePtr = c.args.ptr();
    c.args.u32();
    c.args.u32();
    GuestAddr connectionOut = c.args.ptr(), mainOut = c.args.ptr(), message = c.args.ptr();
    std::string name = namePtr ? std::string(c.mem.ptr<char>(namePtr + 1), c.mem.read<uint8_t>(namePtr)) : std::string();
    log("GetSharedLibrary(%s): no fragments in an i386 program", name.c_str());
    if (connectionOut) c.mem.write<uint32_t>(connectionOut, 0);
    if (mainOut) c.mem.write<uint32_t>(mainOut, 0);
    if (message) c.mem.write<uint8_t>(message, 0);
    c.ret(uint32_t(int32_t(-2804)));
}
#endif

// long LMGetRndSeed(void) and void LMSetRndSeed(long) (LowMem.h): QuickDraw's randSeed, which Random() steps.
B32_THUNK(_LMGetRndSeed) {
    std::lock_guard guard(randomLock);
    c.ret(uint32_t(randomSeed));
}
B32_THUNK(_LMSetRndSeed) {
    uint32_t seed = c.args.u32();
    std::lock_guard guard(randomLock);
    randomSeed = seed;
}

// DNSServiceErrorType DNSServiceBrowse(DNSServiceRef *, DNSServiceFlags, uint32_t interface, const char *regtype,
// const char *domain, DNSServiceBrowseReply, void *context) (dns_sd.h): Bonjour isn't offered to guests, so
// kDNSServiceErr_Unsupported (-65544) and no service; a game's local network play finds no one.
B32_THUNK(_DNSServiceBrowse) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(int32_t(-65544)));
}
