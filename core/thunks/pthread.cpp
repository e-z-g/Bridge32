// POSIX threads. Each guest thread is a host thread running its own CPU (see
// Runtime::runThread); synchronization objects in guest memory are backed by
// host ones, looked up by guest address. That covers objects set up with
// static initializers (PTHREAD_MUTEX_INITIALIZER) as well as *_init.

#include "core/thunks/Threads.h"
#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/mem/Layout.h"

#include <fcntl.h>
#include <pthread.h>
#include <semaphore.h>

#include <atomic>
#include <cerrno>
#include <cstdlib>
#include <chrono>
#include <deque>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <thread>
#include <unordered_map>

using namespace b32;

namespace {

struct Thread {
    uint32_t slot;
    std::thread host;
    uint32_t result = 0;
    bool detached = false;
    std::atomic<bool> finished{false};  // its guest code has returned (pthread_join on the main thread waits for it)
};

std::mutex threadsLock;
std::unordered_map<GuestAddr, Thread *> threads;  // guest pthread_t -> thread
std::unordered_map<GuestAddr, uint32_t> ports;    // guest pthread_t -> host Mach port
bool slotsUsed[layout::kMaxThreads] = {true};     // slot 0 is the main thread
thread_local GuestAddr selfHandle = 0;

// pthread_cancel's request to a thread, and what a thread that waits has to be woken from. The thread ends at its next cancellation
// point ("Cancellation Points", pthread_setcancelstate(3)): of those, pthread_testcancel, the sleeps and the condition waits.
struct Cancel {
    std::mutex lock;
    std::condition_variable asleep;
    std::condition_variable_any *waiting = nullptr;
    std::atomic<bool> asked{false}, enabled{true};
    bool due() const { return asked && enabled; }
};
std::unordered_map<GuestAddr, std::shared_ptr<Cancel>> cancels;  // guest pthread_t -> its request, while it runs; under threadsLock
thread_local std::shared_ptr<Cancel> ownCancel;

// Ends the calling thread, after the handlers pthread_cleanup_push (a macro) has put in the list at the record's second word:
// { routine, argument, next }.
[[noreturn]] void endThread(Call &c, uint32_t value) {
    if (selfHandle) {
        const GuestAddr list = selfHandle + 4;
        while (const GuestAddr handler = c.mem.read<uint32_t>(list)) {
            c.mem.write<uint32_t>(list, c.mem.read<uint32_t>(handler + 8));
            c.cpu.call(c.mem.read<uint32_t>(handler), {c.mem.read<uint32_t>(handler + 4)});
        }
    }
    throw Runtime::ThreadExit{value};
}
void cancellationPoint(Call &c) {
    if (!ownCancel || !ownCancel->due()) return;
    ownCancel->enabled = false;
    endThread(c, 1);  // PTHREAD_CANCELED
}
// While a condition wait lasts, so that pthread_cancel can end it.
struct Waiting {
    explicit Waiting(std::condition_variable_any &on) {
        if (!ownCancel) return;
        std::lock_guard guard(ownCancel->lock);
        ownCancel->waiting = &on;
    }
    ~Waiting() {
        if (!ownCancel) return;
        std::lock_guard guard(ownCancel->lock);
        ownCancel->waiting = nullptr;
    }
};

// Host threads that call into the guest without pthread_create (the main
// thread, GCD workers, audio threads) get their own pthread_t on first use.
// Garbage collectors key their thread tables by it, so no two threads may
// share one: Unity's unregistered the main thread when a worker detached.
struct HostThreadHandle {
    GuestAddr handle = 0;
    uint32_t port = 0;
    ~HostThreadHandle() {
        if (!handle) return;
        std::lock_guard guard(threadsLock);
        // The record goes with the CPU to the next host thread, which may have entered its port already.
        if (auto it = ports.find(handle); it != ports.end() && it->second == port) ports.erase(it);
    }
};
thread_local HostThreadHandle hostThreadHandle;

// Records of threads that have ended and been joined or detached, freed once 64 more have, so that a pthread_t a guest
// still compares isn't a new thread's at once. Under threadsLock.
void retireRecord(GuestHeap &heap, GuestAddr record) {
    static std::deque<GuestAddr> retired;
    retired.push_back(record);
    if (retired.size() <= 64) return;
    heap.free(retired.front());
    retired.pop_front();
}

uint32_t takeSlot() {
    std::lock_guard guard(threadsLock);
    // The top kHostThreadSlots slots belong to host threads attached by Runtime::threadCpu.
    for (uint32_t i = 1; i < layout::kMaxThreads - layout::kHostThreadSlots; i++)
        if (!slotsUsed[i]) {
            slotsUsed[i] = true;
            return i;
        }
    fatal("more than %u guest threads", layout::kMaxThreads - layout::kHostThreadSlots - 1);
}

// A guest mutex as old iOS mutexes behaved: any thread may unlock it (some
// engines hand a locked mutex from one thread to another), and only
// recursive ones may be relocked by their owner.
class GuestMutex {
public:
    explicit GuestMutex(bool recursive) : recursive_(recursive) {}

    void lock() {
        std::unique_lock guard(m_);
        auto me = std::this_thread::get_id();
        if (recursive_ && count_ && owner_ == me) {
            count_++;
            return;
        }
        auto free = [&] { return count_ == 0; };
        if (pthread_main_np()) {
            // On the main thread, what other threads wait for it to do (postMainThreadWork) is done meanwhile, as in
            // MPWaitOnSemaphore: Allegro 4's game thread holds a mutex while it makes its window, which today's AppKit
            // makes on the main thread, and the main thread waits for that mutex in applicationDidFinishLaunching
            // (Pyjamarama).
            while (!released_.wait_for(guard, std::chrono::milliseconds(10), free)) {
                guard.unlock();
                runMainThreadWork();
                guard.lock();
            }
        } else {
            released_.wait(guard, free);
        }
        owner_ = me;
        count_ = 1;
    }

    bool try_lock() {
        std::lock_guard guard(m_);
        auto me = std::this_thread::get_id();
        if (recursive_ && count_ && owner_ == me) {
            count_++;
            return true;
        }
        if (count_) return false;
        owner_ = me;
        count_ = 1;
        return true;
    }

    // False for a recursive mutex that this thread has not locked, which pthread_mutex_unlock answers with EPERM: Free Pascal unlocks a critical section until that fails before
    // it destroys it, and Beyond Compare never came out of that.
    bool unlock() {
        std::lock_guard guard(m_);
        if (count_ == 0) return !recursive_;
        if (recursive_ && owner_ != std::this_thread::get_id()) return false;
        if (--count_ == 0) {
            owner_ = {};
            released_.notify_one();
        }
        return true;
    }

private:
    std::mutex m_;
    std::condition_variable released_;
    std::thread::id owner_;
    uint32_t count_ = 0;
    bool recursive_;
};

constexpr uint32_t kRecursiveMutexSignature = 0x32AAABA2;  // PTHREAD_RECURSIVE_MUTEX_INITIALIZER
constexpr uint32_t kRecursiveMutexType = 2;  // PTHREAD_MUTEX_RECURSIVE

std::mutex objectsLock;
std::unordered_map<GuestAddr, GuestMutex *> mutexes;
std::unordered_map<GuestAddr, std::condition_variable_any *> conds;
std::unordered_map<GuestAddr, uint32_t> mutexAttrTypes;  // pthread_mutexattr_t -> type

GuestMutex &mutexAt(Call &c, GuestAddr m, bool recursive = false) {
    std::lock_guard guard(objectsLock);
    auto &slot = mutexes[m];
    // Mutexes set up by a static initializer first appear here.
    if (!slot) slot = new GuestMutex(recursive || c.mem.read<uint32_t>(m) == kRecursiveMutexSignature);
    return *slot;
}

// Read-write locks: a host std::shared_mutex per guest pthread_rwlock_t,
// created on first use (statically initialized ones included).
std::unordered_map<GuestAddr, std::shared_mutex *> rwlocks;
std::shared_mutex &rwlockAt(GuestAddr l) {
    std::lock_guard guard(objectsLock);
    auto &slot = rwlocks[l];
    if (!slot) slot = new std::shared_mutex;
    return *slot;
}
// Which way each thread holds each lock, for unlock.
thread_local std::unordered_map<GuestAddr, int> heldRwlocks;  // 1 read, 2 write

std::condition_variable_any &condAt(GuestAddr cv) {
    std::lock_guard guard(objectsLock);
    auto &slot = conds[cv];
    if (!slot) slot = new std::condition_variable_any;
    return *slot;
}

// Threads started by pthread_create_suspended_np that thread_resume has not yet let go, by host Mach port.
struct StartGate {
    std::mutex lock;
    std::condition_variable opened;
    bool open = false;
};
std::unordered_map<uint32_t, std::shared_ptr<StartGate>> startGates;

// pthread_create, and pthread_create_suspended_np ("Like pthread_create(), but leaves the thread suspended", the
// 10.4u pthread.h), whose thread runs no guest code until thread_resume of its Mach port.
// pthread_attr_t is 40 bytes in the guest (a signature word and 36 opaque bytes). pthread_attr_init clears it and
// pthread_attr_setstack writes kAttrStack, the stack's address and its size into it; the rest is ignored.
constexpr uint32_t kAttrStack = 0x42333253;  // "B32S"
GuestAddr attrStackTop(Call &c, GuestAddr attr) {
    if (!attr || c.mem.read<uint32_t>(attr + 4) != kAttrStack) return 0;
    return c.mem.read<uint32_t>(attr + 8) + c.mem.read<uint32_t>(attr + 12);
}

void createThread(Call &c, bool suspended) {
    GuestAddr out = c.args.ptr();
    GuestAddr stackTop = attrStackTop(c, c.args.ptr());  // only a stack the guest gave is used
    GuestAddr start = c.args.ptr();
    GuestAddr arg = c.args.ptr();

    // The guest's pthread_t is an opaque pointer to a record, which has the thread's pthread_getspecific slots.
    GuestAddr handle = c.heap.calloc(1, Cpu::kThreadRecord);
    auto *thread = new Thread{takeSlot(), {}, 0, false};
    static const bool trace = getenv("B32_TRACE_THREADS") != nullptr;
    if (trace) {
        // The callers above, through the i386 frame pointers (ebp, then the saved ebp and return address).
        std::string callers;
        uint32_t bp = c.cpu.reg(5);
        for (int i = 0; i < 14 && bp && c.mem.isMapped(bp) && c.mem.isMapped(bp + 7); i++) {
            char word[16];
            std::snprintf(word, sizeof word, " 0x%08x", c.mem.read<uint32_t>(bp + 4));
            callers += word;
            bp = c.mem.read<uint32_t>(bp);
        }
        log("pthread_create: slot %u, start 0x%08x, argument 0x%08x, from 0x%08x, callers%s", thread->slot, start, arg,
            c.cpu.returnAddress(), callers.c_str());
    }
    {
        std::lock_guard guard(threadsLock);
        threads[handle] = thread;
        cancels[handle] = std::make_shared<Cancel>();
    }
    std::shared_ptr<StartGate> gate = suspended ? std::make_shared<StartGate>() : nullptr;
    Runtime &rt = c.rt;
    std::lock_guard guard(threadsLock);
    thread->host = std::thread([&rt, thread, handle, start, arg, gate, stackTop, trace = trace] {
        selfHandle = handle;
        {
            std::lock_guard guard(threadsLock);
            ownCancel = cancels[handle];
        }
        if (gate) {
            std::unique_lock wait(gate->lock);
            gate->opened.wait(wait, [&] { return gate->open; });
        }
        thread->result = rt.runThread(thread->slot, start, arg, stackTop, handle);
        if (trace) log("pthread_create: slot %u finished", thread->slot);
        std::lock_guard guard(threadsLock);
        slotsUsed[thread->slot] = false;
        ports.erase(handle);
        cancels.erase(handle);
        thread->finished = true;
        if (thread->detached) retireRecord(rt.heap(), handle);
    });
    // Recorded before the creator can ask for it with pthread_mach_thread_np.
    uint32_t port = pthread_mach_thread_np(thread->host.native_handle());
    ports[handle] = port;
    if (gate) startGates[port] = gate;
    c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}

}  // namespace

// int pthread_create(pthread_t *thread, const pthread_attr_t *attr, void *(*start)(void *), void *arg)
bool b32::otherGuestThreads() {
    std::lock_guard guard(threadsLock);
    for (const auto &[handle, thread] : threads)
        if (!thread->finished) return true;
    return false;
}
B32_THUNK(_pthread_create) { createThread(c, false); }
B32_THUNK(_pthread_create_suspended_np) { createThread(c, true); }

namespace b32 {
bool resumeSuspendedStart(uint32_t port) {
    std::shared_ptr<StartGate> gate;
    {
        std::lock_guard guard(threadsLock);
        auto it = startGates.find(port);
        if (it == startGates.end()) return false;
        gate = it->second;
        startGates.erase(it);
    }
    std::lock_guard guard(gate->lock);
    gate->open = true;
    gate->opened.notify_all();
    return true;
}
}  // namespace b32

namespace b32 {
GuestAddr startedGuestThread() { return selfHandle; }
GuestAddr startGuestThread(Runtime &rt, GuestAddr fn, GuestAddr arg, std::function<void(uint32_t result)> finished,
                           std::function<void()> started) {
    GuestAddr handle = rt.heap().calloc(1, Cpu::kThreadRecord);
    uint32_t slot = takeSlot();
    std::lock_guard guard(threadsLock);
    std::thread host([&rt, handle, slot, fn, arg, finished = std::move(finished), started = std::move(started)] {
        selfHandle = handle;
        if (started) started();
        uint32_t result = rt.runThread(slot, fn, arg, 0, handle);
        if (finished) finished(result);
        std::lock_guard guard(threadsLock);
        slotsUsed[slot] = false;
        ports.erase(handle);
        retireRecord(rt.heap(), handle);
    });
    ports[handle] = pthread_mach_thread_np(host.native_handle());
    host.detach();
    return handle;
}
}  // namespace b32

// int pthread_join(pthread_t thread, void **value)
B32_THUNK(_pthread_join) {
    GuestAddr handle = c.args.ptr();
    GuestAddr value = c.args.ptr();
    Thread *thread;
    {
        std::lock_guard guard(threadsLock);
        auto it = threads.find(handle);
        if (it == threads.end()) {
            c.ret(ESRCH);
            return;
        }
        thread = it->second;
        threads.erase(it);
    }
    // On the main thread, what other threads wait for it to do (postMainThreadWork) is done meanwhile, as in a
    // mutex's lock: Worms Reloaded's main() starts its game thread and joins it for the whole game, and the game
    // thread makes its Carbon window, which today's AppKit makes on the main thread.
    if (pthread_main_np())
        while (!thread->finished) {
            if (!runMainThreadWork()) std::this_thread::sleep_for(std::chrono::milliseconds(2));
        }
    thread->host.join();
    if (value) c.mem.write<uint32_t>(value, thread->result);
    delete thread;
    {
        std::lock_guard guard(threadsLock);
        retireRecord(c.heap, handle);
    }
    c.ret(0);
}

B32_THUNK(_pthread_detach) {
    GuestAddr handle = c.args.ptr();
    std::lock_guard guard(threadsLock);
    if (auto it = threads.find(handle); it != threads.end()) {
        it->second->host.detach();
        it->second->detached = true;
        if (it->second->finished) retireRecord(c.heap, handle);
        threads.erase(it);
    }
    c.ret(0);
}

// int pthread_cancel(pthread_t). Panorama Maker 5 cancels the thread that reads a folder's pictures, and joins it, when another folder is
// selected; the thread loops on pthread_testcancel, so the program stood still there while the request was ignored.
B32_THUNK(_pthread_cancel) {
    const GuestAddr handle = c.args.ptr();
    std::shared_ptr<Cancel> cancel;
    {
        std::lock_guard guard(threadsLock);
        if (auto it = cancels.find(handle); it != cancels.end()) cancel = it->second;
    }
    if (!cancel) return c.ret(ESRCH);
    std::lock_guard guard(cancel->lock);
    cancel->asked = true;
    if (cancel->enabled) {
        cancel->asleep.notify_all();
        if (cancel->waiting) cancel->waiting->notify_all();
    }
    c.ret(0);
}

B32_THUNK(_pthread_self) {
    if (!selfHandle) {
        selfHandle = hostThreadHandle.handle = c.cpu.tsd() - Cpu::kTsdInThread;
        hostThreadHandle.port = pthread_mach_thread_np(pthread_self());
        std::lock_guard guard(threadsLock);
        ports[selfHandle] = hostThreadHandle.port;
    }
    c.ret(selfHandle);
}

// mach_port_t pthread_mach_thread_np(pthread_t thread): the thread's host port,
// which is what mach_thread_self returns on that thread and what
// thread_suspend takes; 0 once the thread has ended.
// pthread_t pthread_from_mach_thread_np(mach_port_t port): the guest thread with that host port, or 0.
B32_THUNK(_pthread_from_mach_thread_np) {
    uint32_t port = c.args.u32();
    std::lock_guard guard(threadsLock);
    for (const auto &[handle, threadPort] : ports)
        if (threadPort == port) {
            c.ret(handle);
            return;
        }
    c.ret(0);
}
// int pthread_getname_np(pthread_t thread, char *name, size_t len): guest threads have no names here, "".
B32_THUNK(_pthread_getname_np) {
    c.args.ptr();
    GuestAddr name = c.args.ptr();
    if (name && c.args.u32()) c.mem.write<uint8_t>(name, 0);
    c.ret(0);
}
B32_THUNK(_pthread_mach_thread_np) {
    GuestAddr handle = c.args.ptr();
    std::lock_guard guard(threadsLock);
    auto it = ports.find(handle);
    c.ret(it == ports.end() ? 0 : it->second);
}

// Guest threads run on host threads of their own, and the guest's main thread on the host's.
B32_THUNK(_pthread_main_np) { c.ret(uint32_t(::pthread_main_np())); }

B32_THUNK(_pthread_equal) {
    GuestAddr a = c.args.ptr();
    c.ret(a == c.args.ptr());
}

// --- mutexes ---------------------------------------------------------------------

// int pthread_mutex_init(pthread_mutex_t *, const pthread_mutexattr_t *)
B32_THUNK(_pthread_mutex_init) {
    GuestAddr m = c.args.ptr();
    GuestAddr attr = c.args.ptr();
    bool recursive;
    {
        std::lock_guard guard(objectsLock);
        recursive = attr && mutexAttrTypes[attr] == kRecursiveMutexType;
        if (auto it = mutexes.find(m); it != mutexes.end()) {
            delete it->second;
            mutexes.erase(it);
        }
    }
    mutexAt(c, m, recursive);
    c.ret(0);
}
B32_THUNK(_pthread_mutex_destroy) {
    GuestAddr m = c.args.ptr();
    std::lock_guard guard(objectsLock);
    if (auto it = mutexes.find(m); it != mutexes.end()) {
        delete it->second;
        mutexes.erase(it);
    }
    c.ret(0);
}
// B32_TRACE_LOCKS=1 logs guest mutex traffic with the calling guest code.
const bool traceLocks = getenv("B32_TRACE_LOCKS") != nullptr;

B32_THUNK(_pthread_mutex_lock) {
    GuestAddr m = c.args.ptr();
    // A mutex outside guest memory (a freed or wild pointer) is refused with EINVAL, logged, rather than read.
    if (!c.mem.isMapped(m)) {
        uint32_t bp = c.cpu.reg(5);  // the caller's frame (i386 ebp): its own caller and first argument, for finding where the pointer came from
        log("pthread_mutex_lock(0x%08x) from 0x%08x: not guest memory, EINVAL (frame 0x%08x: returns to 0x%08x, argument 0x%08x)", m,
            c.cpu.returnAddress(), bp, c.mem.isMapped(bp) ? c.mem.read<uint32_t>(bp + 4) : 0, c.mem.isMapped(bp) ? c.mem.read<uint32_t>(bp + 8) : 0);
        return c.ret(EINVAL);
    }
    if (traceLocks) log("lock 0x%08x from 0x%08x (thread %p)", m, c.cpu.returnAddress(), (void *)pthread_self());
    mutexAt(c, m).lock();
    if (traceLocks) log("locked 0x%08x (thread %p)", m, (void *)pthread_self());
    c.ret(0);
}
InHook b32::tryMutexLockInHook(Call &c) {
    GuestAddr m = c.args.ptr();
    if (traceLocks || !c.mem.isMapped(m) || !mutexAt(c, m).try_lock()) return InHook::Leave;
    c.ret(0);
    return InHook::Done;
}
B32_THUNK(_pthread_mutex_trylock) { c.ret(mutexAt(c, c.args.ptr()).try_lock() ? 0 : EBUSY); }
B32_THUNK(_pthread_mutex_unlock) {
    GuestAddr m = c.args.ptr();
    if (traceLocks) log("unlock 0x%08x from 0x%08x (thread %p)", m, c.cpu.returnAddress(), (void *)pthread_self());
    c.ret(mutexAt(c, m).unlock() ? 0 : EPERM);
}

B32_THUNK(_pthread_mutexattr_init) {
    GuestAddr attr = c.args.ptr();
    std::lock_guard guard(objectsLock);
    mutexAttrTypes[attr] = 0;
    c.ret(0);
}
B32_THUNK(_pthread_mutexattr_settype) {
    GuestAddr attr = c.args.ptr();
    uint32_t type = c.args.u32();
    std::lock_guard guard(objectsLock);
    mutexAttrTypes[attr] = type;
    c.ret(0);
}
B32_THUNK(_pthread_mutexattr_destroy) { c.ret(0); }
// Priority inheritance and priority ceilings don't matter to the guest; host mutexes don't take them.
B32_THUNK(_pthread_mutexattr_setprotocol) { c.ret(0); }
B32_THUNK(_pthread_mutexattr_setprioceiling) { c.ret(0); }
// int pthread_mutexattr_setpshared(pthread_mutexattr_t *, int): the 10.6 pthread.h says "We only support
// PTHREAD_PROCESS_PRIVATE" (2); PTHREAD_PROCESS_SHARED (1) is refused.
B32_THUNK(_pthread_mutexattr_setpshared) {
    c.args.ptr();
    int32_t pshared = c.args.i32();
    c.ret(pshared == 2 ? 0 : EINVAL);
}

// --- condition variables -------------------------------------------------------------

B32_THUNK(_pthread_cond_init) {
    condAt(c.args.ptr());
    c.ret(0);
}
B32_THUNK(_pthread_cond_destroy) { c.ret(0); }
B32_THUNK(_pthread_cond_signal) {
    condAt(c.args.ptr()).notify_one();
    c.ret(0);
}
B32_THUNK(_pthread_cond_broadcast) {
    condAt(c.args.ptr()).notify_all();
    c.ret(0);
}
B32_THUNK(_pthread_cond_wait) {
    GuestAddr cv = c.args.ptr();
    GuestMutex &m = mutexAt(c, c.args.ptr());
    cancellationPoint(c);
    {
        Waiting waiting(condAt(cv));
        condAt(cv).wait(m);
    }
    cancellationPoint(c);
    c.ret(0);
}

// int pthread_cond_timedwait(pthread_cond_t *, pthread_mutex_t *, const struct timespec *abstime)
// with a 32-bit timespec { time_t tv_sec; long tv_nsec }.
B32_THUNK(_pthread_cond_timedwait) {
    GuestAddr cv = c.args.ptr();
    GuestMutex &m = mutexAt(c, c.args.ptr());
    GuestAddr ts = c.args.ptr();
    auto since = std::chrono::seconds(c.mem.read<int32_t>(ts)) + std::chrono::nanoseconds(c.mem.read<int32_t>(ts + 4));
    auto deadline = std::chrono::system_clock::time_point(
        std::chrono::duration_cast<std::chrono::system_clock::duration>(since));
    cancellationPoint(c);
    std::cv_status status;
    {
        Waiting waiting(condAt(cv));
        status = condAt(cv).wait_until(m, deadline);
    }
    cancellationPoint(c);
    c.ret(status == std::cv_status::timeout ? ETIMEDOUT : 0);
}

// int pthread_cond_timedwait_relative_np(pthread_cond_t *, pthread_mutex_t *, const struct timespec *reltime)
B32_THUNK(_pthread_cond_timedwait_relative_np) {
    GuestAddr cv = c.args.ptr();
    GuestMutex &m = mutexAt(c, c.args.ptr());
    GuestAddr ts = c.args.ptr();
    auto wait = std::chrono::seconds(c.mem.read<int32_t>(ts)) + std::chrono::nanoseconds(c.mem.read<int32_t>(ts + 4));
    cancellationPoint(c);
    std::cv_status status;
    {
        Waiting waiting(condAt(cv));
        status = condAt(cv).wait_for(m, wait);
    }
    cancellationPoint(c);
    c.ret(status == std::cv_status::timeout ? ETIMEDOUT : 0);
}

// void *pthread_get_stackaddr_np(pthread_t): the top of the calling thread's
// guest stack. Every guest stack is one kStackSize slot from kStackBase.
B32_THUNK(_pthread_get_stackaddr_np) {
    c.args.u32();
    GuestAddr sp = c.cpu.sp();
    GuestAddr slot = (sp - layout::kStackBase) / layout::kStackSize;
    static const bool trace = getenv("B32_TRACE_GC") != nullptr;
    if (trace) log("pthread_get_stackaddr_np from esp 0x%08x -> 0x%08x", sp, layout::kStackBase + (slot + 1) * layout::kStackSize);
    c.ret(layout::kStackBase + (slot + 1) * layout::kStackSize);
}
B32_THUNK(_pthread_get_stacksize_np) { c.ret(layout::kStackSize); }

// --- named semaphores: host ones, as guest handles ------------------------------------------

namespace {
std::mutex semaphoresLock;
std::unordered_map<uint32_t, sem_t *> semaphores;
uint32_t nextSemaphore = 1;
sem_t *semaphoreAt(uint32_t handle) {
    std::lock_guard guard(semaphoresLock);
    auto it = semaphores.find(handle);
    return it == semaphores.end() ? nullptr : it->second;
}
}  // namespace

// Unnamed semaphores: sem_init. The Mac never had them (sem_init fails with ENOSYS, and sem_wait on such a sem_t
// fails at once), but programs ported from elsewhere use them anyway: Shank 2's three worker threads wait on theirs,
// and on a Mac spin round lock, unlock and a failing sem_wait. A spin costs little on the hardware, but under
// emulation each turn is three trips out of the emulator, and the spinners took the time the game's own thread
// needed (6 frames a second in play). Here they work as on other systems, kept by the guest sem_t's address, so the
// workers sleep until posted. B32_MAC_SEM_INIT=1 gives the Mac's failure back.
namespace {
struct Unnamed {
    std::mutex lock;
    std::condition_variable posted;
    uint32_t value = 0;
};
std::mutex unnamedLock;
std::unordered_map<uint32_t, std::shared_ptr<Unnamed>> unnamed;
std::shared_ptr<Unnamed> unnamedAt(uint32_t address) {
    std::lock_guard guard(unnamedLock);
    auto it = unnamed.find(address);
    return it == unnamed.end() ? nullptr : it->second;
}
}  // namespace

// int sem_init(sem_t *, int pshared, unsigned value)
B32_THUNK(_sem_init) {
    uint32_t address = c.args.ptr();
    int shared = c.args.i32();
    uint32_t value = c.args.u32();
    if (getenv("B32_TRACE_SEMAPHORES")) log("sem_init(0x%08x, %d, %u) from 0x%08x", address, shared, value, c.cpu.returnAddress());
    static const bool mac = getenv("B32_MAC_SEM_INIT") != nullptr;
    if (mac || shared) {
        errno = ENOSYS;
        retErrno(c, -1);
        return;
    }
    auto sem = std::make_shared<Unnamed>();
    sem->value = value;
    {
        std::lock_guard guard(unnamedLock);
        unnamed[address] = sem;
    }
    c.ret(0);
}
// int sem_destroy(sem_t *)
B32_THUNK(_sem_destroy) {
    uint32_t address = c.args.ptr();
    std::lock_guard guard(unnamedLock);
    if (!unnamed.erase(address)) {
        errno = EINVAL;
        retErrno(c, -1);
        return;
    }
    c.ret(0);
}
B32_THUNK(_sem_unlink) { c.ret(uint32_t(::sem_unlink(c.mem.cstr(c.args.ptr())))); }
// sem_t *sem_open(const char *name, int oflag, ...): mode and value follow with O_CREAT.
B32_THUNK(_sem_open) {
    const char *name = c.mem.cstr(c.args.ptr());
    int flags = c.args.i32();
    mode_t mode = mode_t(c.args.u32());
    unsigned value = c.args.u32();
    sem_t *sem = (flags & O_CREAT) ? ::sem_open(name, flags, mode, value) : ::sem_open(name, flags);
    // B32_TRACE_SEMAPHORES=1: named semaphores outlive the process, and one a crashed run held stays taken.
    if (getenv("B32_TRACE_SEMAPHORES")) log("sem_open(\"%s\", 0x%x, 0%o, %u) -> %s", name, flags, unsigned(mode), value, sem == SEM_FAILED ? "failed" : "open");
    if (sem == SEM_FAILED) {
        c.ret(uint32_t(-1));  // SEM_FAILED
        return;
    }
    std::lock_guard guard(semaphoresLock);
    semaphores[nextSemaphore] = sem;
    c.ret(nextSemaphore++);
}
B32_THUNK(_sem_close) {
    uint32_t handle = c.args.u32();
    sem_t *sem = semaphoreAt(handle);
    {
        std::lock_guard guard(semaphoresLock);
        semaphores.erase(handle);
    }
    c.ret(uint32_t(sem ? ::sem_close(sem) : -1));
}
B32_THUNK(_sem_post) {
    uint32_t handle = c.args.u32();
    if (auto u = unnamedAt(handle)) {
        {
            std::lock_guard guard(u->lock);
            u->value++;
        }
        u->posted.notify_one();
        c.ret(0);
        return;
    }
    sem_t *sem = semaphoreAt(handle);
    c.ret(uint32_t(sem ? ::sem_post(sem) : -1));
}
B32_THUNK(_sem_wait) {
    uint32_t handle = c.args.u32();
    if (auto u = unnamedAt(handle)) {
        std::unique_lock guard(u->lock);
        u->posted.wait(guard, [&] { return u->value > 0; });
        u->value--;
        c.ret(0);
        return;
    }
    sem_t *sem = semaphoreAt(handle);
    if (getenv("B32_TRACE_SEMAPHORES") && !sem) {
        static std::atomic<int> shown{0};
        if (shown++ < 5) log("sem_wait(0x%08x): no such semaphore (from 0x%08x)", handle, c.cpu.returnAddress());
    }
    c.ret(uint32_t(sem ? ::sem_wait(sem) : -1));
}
B32_THUNK(_sem_trywait) {
    uint32_t handle = c.args.u32();
    if (auto u = unnamedAt(handle)) {
        std::lock_guard guard(u->lock);
        if (!u->value) {
            errno = EAGAIN;
            retErrno(c, -1);
            return;
        }
        u->value--;
        c.ret(0);
        return;
    }
    sem_t *sem = semaphoreAt(handle);
    if (!sem) {
        errno = EINVAL;
        retErrno(c, -1);
        return;
    }
    retErrno(c, ::sem_trywait(sem));
}

// --- thread-specific data ------------------------------------------------------------------

// Keys index the thread's slots (Cpu::tsd), which code inlining
// pthread_getspecific reads directly. Darwin keeps the first 256 for itself.
namespace {
std::mutex keysLock;
uint32_t nextKey = 256;
}  // namespace

// int pthread_key_create(pthread_key_t *, void (*destructor)(void *)): the destructor runs when a guest thread ends
// with a value under the key (runKeyDestructors).
static GuestAddr keyDestructors[Cpu::kTsdSlots];
B32_THUNK(_pthread_key_create) {
    GuestAddr out = c.args.ptr(), destructor = c.args.ptr();
    std::lock_guard guard(keysLock);
    if (nextKey >= Cpu::kTsdSlots) {
        c.ret(uint32_t(EAGAIN));
        return;
    }
    keyDestructors[nextKey] = destructor;
    c.mem.write<uint32_t>(out, nextKey++);
    c.ret(0);
}

namespace b32 {
// When a guest thread ends, each key holding a value and having a destructor is cleared and its destructor called
// with the value, in up to four passes (PTHREAD_DESTRUCTOR_ITERATIONS), as POSIX has it. Boehm's collector in Unity's
// Mono takes a thread off its list this way; without it, Expendabros's collector later tried to suspend a thread
// that had ended ("thread_suspend failed") and aborted.
void runKeyDestructors(Runtime &rt, Cpu &cpu) {
    for (int pass = 0; pass < 4; pass++) {
        bool ran = false;
        uint32_t keys;
        {
            std::lock_guard guard(keysLock);
            keys = nextKey;
        }
        for (uint32_t key = 0; key < keys; key++) {
            GuestAddr destructor = keyDestructors[key];
            GuestAddr slot = cpu.tsd() + key * 4;
            GuestAddr value = rt.mem().read<uint32_t>(slot);
            if (!destructor || !value) continue;
            rt.mem().write<uint32_t>(slot, 0);
            try {
                cpu.call(destructor, {value});
            } catch (const Runtime::ThreadExit &) {
            }
            ran = true;
        }
        if (!ran) return;
    }
}
}  // namespace b32
B32_THUNK(_pthread_key_delete) { c.ret(0); }
B32_THUNK(_pthread_getspecific) {
    uint32_t key = c.args.u32();
    c.ret(key < Cpu::kTsdSlots ? c.mem.read<uint32_t>(c.cpu.tsd() + key * 4) : 0u);
}
B32_THUNK(_pthread_setspecific) {
    uint32_t key = c.args.u32();
    GuestAddr value = c.args.ptr();
    if (key >= Cpu::kTsdSlots) {
        c.ret(uint32_t(EINVAL));
        return;
    }
    c.mem.write<uint32_t>(c.cpu.tsd() + key * 4, value);
    c.ret(0);
}

// --- sleeping ------------------------------------------------------------------------------

// On the main thread, what other threads wait for it to do (postMainThreadWork) is done meanwhile, as in a mutex's
// lock: Building the Great Wall of China's applicationDidFinishLaunching sleeps 1 ms at a time until its loading thread
// is done, and that thread's window calls each waited out their ten seconds.
namespace {
void sleepServingMain(std::chrono::nanoseconds duration) {
    if (!pthread_main_np()) {
        // A long sleep ends when the thread is cancelled. A short one is left as precise as it was.
        if (ownCancel && duration > std::chrono::milliseconds(50)) {
            std::unique_lock guard(ownCancel->lock);
            ownCancel->asleep.wait_for(guard, duration, [] { return ownCancel->due(); });
        } else {
            std::this_thread::sleep_for(duration);
        }
        return;
    }
    const auto until = std::chrono::steady_clock::now() + duration;
    for (;;) {
        runMainThreadWork();
        auto left = until - std::chrono::steady_clock::now();
        if (left <= std::chrono::nanoseconds(0)) return;
        std::this_thread::sleep_for(std::min<std::chrono::nanoseconds>(left, std::chrono::milliseconds(2)));
    }
}
}  // namespace
B32_THUNK(_usleep) {
    cancellationPoint(c);
    sleepServingMain(std::chrono::microseconds(c.args.u32()));
    cancellationPoint(c);
    c.ret(0);
}
B32_THUNK(_sleep) {
    cancellationPoint(c);
    sleepServingMain(std::chrono::seconds(c.args.u32()));
    cancellationPoint(c);
    c.ret(0);
}
// struct timespec in the guest: two 32-bit words.
B32_THUNK(_nanosleep) {
    GuestAddr req = c.args.ptr(), rem = c.args.ptr();
    auto duration = std::chrono::seconds(c.mem.read<int32_t>(req)) + std::chrono::nanoseconds(c.mem.read<int32_t>(req + 4));
    cancellationPoint(c);
    sleepServingMain(duration);
    cancellationPoint(c);
    if (rem) {
        c.mem.write<uint32_t>(rem, 0);
        c.mem.write<uint32_t>(rem + 4, 0);
    }
    c.ret(0);
}

B32_THUNK(_pthread_testcancel) { cancellationPoint(c); }
B32_THUNK(_pthread_setcanceltype) {
    c.args.i32();
    if (GuestAddr old = c.args.ptr()) c.mem.write<uint32_t>(old, PTHREAD_CANCEL_DEFERRED);
    c.ret(0);
}
B32_THUNK(_pthread_setcancelstate) {
    const bool enable = (c.args.i32() & 1) != 0;  // PTHREAD_CANCEL_ENABLE 1, PTHREAD_CANCEL_DISABLE 0
    const bool was = !ownCancel || ownCancel->enabled;
    if (GuestAddr old = c.args.ptr()) c.mem.write<uint32_t>(old, was ? PTHREAD_CANCEL_ENABLE : PTHREAD_CANCEL_DISABLE);
    if (ownCancel) ownCancel->enabled = enable;
    c.ret(0);
}
B32_THUNK(_sched_get_priority_max) { c.ret(uint32_t(::sched_get_priority_max(c.args.i32()))); }
B32_THUNK(_sched_get_priority_min) { c.ret(uint32_t(::sched_get_priority_min(c.args.i32()))); }
// int sigprocmask(int how, const sigset_t *set, sigset_t *oset), and pthread_sigmask the same: each guest thread's
// mask (a 32-bit sigset_t) is kept and given back, so a program that checks what it blocked finds it (SBCL's
// "blockables unblocked" check: xiotank, Thopter, sanctuary). Nothing is held back by it: the only signals
// delivered are faults and the ones a thread sends itself.
thread_local uint32_t guestSignalMask = 0;
static void changeSignalMask(Call &c) {
    int how = c.args.i32();
    GuestAddr set = c.args.ptr(), old = c.args.ptr();
    uint32_t was = guestSignalMask;
    if (set) {
        uint32_t bits = c.mem.read<uint32_t>(set);
        if (how == 1 /* SIG_BLOCK */) guestSignalMask |= bits;
        else if (how == 2 /* SIG_UNBLOCK */) guestSignalMask &= ~bits;
        else if (how == 3 /* SIG_SETMASK */) guestSignalMask = bits;
        else return c.ret(uint32_t(EINVAL));
    }
    if (old) c.mem.write<uint32_t>(old, was);
    c.ret(0);
}
B32_THUNK(_sigprocmask) { changeSignalMask(c); }
B32_THUNK(_pthread_sigmask) { changeSignalMask(c); }
// int sigsetmask(int mask): the old mask.
B32_THUNK(_sigsetmask) {
    uint32_t was = guestSignalMask;
    guestSignalMask = c.args.u32();
    c.ret(was);
}

B32_THUNK(_sched_yield) {
    if (pthread_main_np()) runMainThreadWork();
    std::this_thread::yield();
    c.ret(0);
}
// void pthread_yield_np(void)
B32_THUNK(_pthread_yield_np) { std::this_thread::yield(); }

// --- the rest of the API apps touch ---------------------------------------------------------

// void pthread_exit(void *value): unwinds to Runtime::runThread.
B32_THUNK(_pthread_exit) { endThread(c, c.args.ptr()); }

namespace {
std::mutex onceLock;
std::unordered_map<GuestAddr, std::once_flag *> onces;
}  // namespace

// int pthread_once(pthread_once_t *, void (*init)(void))
B32_THUNK(_pthread_once) {
    GuestAddr control = c.args.ptr();
    GuestAddr init = c.args.ptr();
    std::once_flag *flag;
    {
        std::lock_guard guard(onceLock);
        auto &slot = onces[control];
        if (!slot) slot = new std::once_flag;
        flag = slot;
    }
    Cpu &cpu = c.cpu;
    std::call_once(*flag, [&] { cpu.call(init, {}); });
    c.ret(0);
}

// Attributes: threads get default stacks, unless given one, and are always joinable.
B32_THUNK(_pthread_attr_init) {
    if (GuestAddr attr = c.args.ptr()) std::memset(c.mem.ptr<void>(attr), 0, 40);
    c.ret(0);
}
// int pthread_attr_setstack(pthread_attr_t *, void *stackaddr, size_t stacksize): the stack's lowest address and
// size. Cider's ntdll gives each Windows thread the stack it allocated beside its TEB.
B32_THUNK(_pthread_attr_setstack) {
    GuestAddr attr = c.args.ptr(), stack = c.args.ptr();
    uint32_t size = c.args.u32();
    if (!attr || !stack || !size) return c.ret(EINVAL);
    c.mem.write<uint32_t>(attr + 4, kAttrStack);
    c.mem.write<uint32_t>(attr + 8, stack);
    c.mem.write<uint32_t>(attr + 12, size);
    c.ret(0);
}
B32_THUNK(_pthread_attr_destroy) { c.ret(0); }
B32_THUNK(_pthread_attr_setstacksize) { c.ret(0); }
B32_THUNK(_pthread_attr_setdetachstate) { c.ret(0); }
B32_THUNK(_pthread_attr_setscope) { c.ret(0); }
B32_THUNK(_pthread_attr_setschedparam) { c.ret(0); }
// int pthread_attr_getschedparam(const pthread_attr_t *, struct sched_param *)
B32_THUNK(_pthread_attr_getschedparam) {
    c.args.ptr();
    if (GuestAddr param = c.args.ptr()) c.mem.write<int32_t>(param, 31);  // the default priority
    c.ret(0);
}
B32_THUNK(_pthread_attr_getdetachstate) {
    c.args.ptr();
    c.mem.write<int32_t>(c.args.ptr(), 1);  // PTHREAD_CREATE_JOINABLE
    c.ret(0);
}
B32_THUNK(_pthread_attr_setinheritsched) { c.ret(0); }
B32_THUNK(_pthread_attr_getinheritsched) {
    c.args.ptr();
    c.mem.write<int32_t>(c.args.ptr(), 1);  // PTHREAD_INHERIT_SCHED
    c.ret(0);
}
B32_THUNK(_pthread_attr_getschedpolicy) {
    c.args.ptr();
    c.mem.write<int32_t>(c.args.ptr(), 1);  // SCHED_OTHER
    c.ret(0);
}
// int pthread_getschedparam(pthread_t, int *policy, struct sched_param *)
B32_THUNK(_pthread_getschedparam) {
    c.args.ptr();
    GuestAddr policy = c.args.ptr();
    GuestAddr param = c.args.ptr();
    if (policy) c.mem.write<int32_t>(policy, 1);  // SCHED_OTHER
    if (param) c.mem.write<int32_t>(param, 31);
    c.ret(0);
}
B32_THUNK(_pthread_setschedparam) { c.ret(0); }
B32_THUNK(_pthread_mutexattr_gettype) {
    GuestAddr attr = c.args.ptr();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(objectsLock);
    c.mem.write<int32_t>(out, int32_t(mutexAttrTypes[attr]));
    c.ret(0);
}
B32_THUNK(_pthread_kill) { c.ret(0); }

// --- read-write locks ---------------------------------------------------------------------------

B32_THUNK(_pthread_rwlock_init) {
    rwlockAt(c.args.ptr());
    c.ret(0);
}
B32_THUNK(_pthread_rwlock_destroy) { c.ret(0); }
B32_THUNK(_pthread_rwlock_rdlock) {
    GuestAddr l = c.args.ptr();
    rwlockAt(l).lock_shared();
    heldRwlocks[l] = 1;
    c.ret(0);
}
B32_THUNK(_pthread_rwlock_wrlock) {
    GuestAddr l = c.args.ptr();
    rwlockAt(l).lock();
    heldRwlocks[l] = 2;
    c.ret(0);
}
B32_THUNK(_pthread_rwlock_tryrdlock) {
    GuestAddr l = c.args.ptr();
    bool ok = rwlockAt(l).try_lock_shared();
    if (ok) heldRwlocks[l] = 1;
    c.ret(ok ? 0 : EBUSY);
}
B32_THUNK(_pthread_rwlock_trywrlock) {
    GuestAddr l = c.args.ptr();
    bool ok = rwlockAt(l).try_lock();
    if (ok) heldRwlocks[l] = 2;
    c.ret(ok ? 0 : EBUSY);
}
B32_THUNK(_pthread_rwlock_unlock) {
    GuestAddr l = c.args.ptr();
    int held = heldRwlocks[l];
    heldRwlocks.erase(l);
    if (held == 2) rwlockAt(l).unlock();
    else rwlockAt(l).unlock_shared();
    c.ret(0);
}
