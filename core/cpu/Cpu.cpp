#include "Cpu.h"

#include "core/Log.h"

#include <csignal>
#include <cstdlib>
#include <mach/mach.h>
#include <signal.h>

#include <atomic>
#include <unordered_map>

namespace b32 {

namespace {
std::mutex threadsLock;
std::unordered_map<uint32_t, Cpu *> threads;
// Ports of threads that ended, with their stack pointers then (endedThread).
std::unordered_map<uint32_t, uint32_t> endedThreads;  // by Mach port
}  // namespace

namespace {
std::mutex signalsLock;
Cpu::SignalAction signalActions[32];
std::atomic<bool> faultHandlers{false};

bool isHandler(GuestAddr handler) { return handler > 1; }
}  // namespace

Cpu::SignalAction Cpu::signalAction(int sig) {
    std::lock_guard guard(signalsLock);
    return sig > 0 && sig < 32 ? signalActions[sig] : SignalAction{};
}

Cpu::SignalAction Cpu::setSignalAction(int sig, SignalAction action) {
    std::lock_guard guard(signalsLock);
    if (sig <= 0 || sig >= 32) return {};
    SignalAction old = signalActions[sig];
    signalActions[sig] = action;
    faultHandlers = isHandler(signalActions[SIGSEGV].handler) || isHandler(signalActions[SIGBUS].handler);
    return old;
}

bool Cpu::guestHandlesFaults() { return faultHandlers; }

void Cpu::longjmpTo(GuestAddr buf, uint32_t value) { fatal("longjmp to 0x%08x: no setjmp on this guest", buf); }

namespace {
// A stack for the signal handler of a thread that has run out of its: without one the process ends with nothing said, which
// app/mac/main.mm sets up for the main thread (quadrium2's drawing threads).
struct HandlerStack {
    void *memory = nullptr;
    HandlerStack() {
        stack_t now = {};
        if (sigaltstack(nullptr, &now) != 0 || !(now.ss_flags & SS_DISABLE)) return;
        constexpr size_t kSize = 128 * 1024;
        memory = std::malloc(kSize);
        stack_t mine = {};
        mine.ss_sp = memory, mine.ss_size = kSize;
        if (memory) sigaltstack(&mine, nullptr);
    }
    ~HandlerStack() {
        if (!memory) return;
        stack_t none = {};
        none.ss_flags = SS_DISABLE;
        sigaltstack(&none, nullptr);
        std::free(memory);
    }
};
}  // namespace

void Cpu::bindToCurrentThread() {
    static thread_local HandlerStack handlerStack;
    (void)handlerStack;
    // mach_thread_self adds a send right each call; this one is kept while bound.
    thread_ = mach_thread_self();
    static const bool trace = getenv("B32_TRACE_THREADS") != nullptr;
    if (trace) log("thread port %u bound to cpu %p", thread_, this);
    std::lock_guard guard(threadsLock);
    threads[thread_] = this;
    endedThreads.erase(thread_);
}

void Cpu::unbindThread() {
    static const bool trace = getenv("B32_TRACE_THREADS") != nullptr;
    if (trace) log("thread port %u unbound from cpu %p", thread_, this);
    std::lock_guard guard(threadsLock);
    endedThreads[thread_] = sp();
    if (auto it = threads.find(thread_); it != threads.end() && it->second == this) threads.erase(it);
    mach_port_deallocate(mach_task_self(), thread_);
    thread_ = 0;
}

Cpu *Cpu::forThread(uint32_t port) {
    std::lock_guard guard(threadsLock);
    auto it = threads.find(port);
    return it == threads.end() ? nullptr : it->second;
}

bool Cpu::endedThread(uint32_t port, uint32_t &sp) {
    std::lock_guard guard(threadsLock);
    auto it = endedThreads.find(port);
    if (it == endedThreads.end()) return false;
    sp = it->second;
    return true;
}

std::vector<uint32_t> Cpu::threadPorts() {
    std::lock_guard guard(threadsLock);
    std::vector<uint32_t> ports;
    for (auto &[port, cpu] : threads) ports.push_back(port);
    return ports;
}

void Cpu::suspend() {
    std::unique_lock guard(suspendLock_);
    suspendCount_++;
    if (!inGuest_) return;
    guard.unlock();
    requestHalt();
    guard.lock();
    suspendChanged_.wait(guard, [this] { return !inGuest_; });
}

void Cpu::resume() {
    std::lock_guard guard(suspendLock_);
    if (suspendCount_ > 0 && --suspendCount_ == 0) suspendChanged_.notify_all();
}

int Cpu::suspendCount() {
    std::lock_guard guard(suspendLock_);
    return suspendCount_;
}

void Cpu::enterGuest() {
    std::unique_lock guard(suspendLock_);
    suspendChanged_.wait(guard, [this] { return suspendCount_ == 0; });
    inGuest_ = true;
}

void Cpu::leaveGuest() {
    std::lock_guard guard(suspendLock_);
    inGuest_ = false;
    suspendChanged_.notify_all();
}

void Cpu::run() {
    // A guest or host exception can leave through here (Bridge's throw paths).
    struct Depth {
        int &value;
        explicit Depth(int &v) : value(v) { value++; }
        ~Depth() { value--; }
    } depth(runDepth_);
    // Guest code runs below; the caller's value comes back however this returns.
    struct InLibraryCall {
        bool &value;
        bool outer;
        explicit InLibraryCall(bool &v) : value(v), outer(v) { value = false; }
        ~InLibraryCall() { value = outer; }
    } inCall(inLibraryCall_);
    while (!stopRequested_) {
        uint32_t index = runUntilSvc();
        if (index == kSentinelSvc) return;
        inLibraryCall_ = true;
        handler_(*this, index);
        inLibraryCall_ = false;
    }
}

}  // namespace b32
