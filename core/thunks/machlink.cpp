// Mach between two guest processes. Each runs in its own Bridge32, whose guest threads are host threads with guest
// registers no host Mach call can read, so a port right passed from one to the other can't be used as a Mac would:
// another process's thread_get_state, thread_suspend or vm_read_overwrite would reach the host's threads and memory,
// not the guest's. Instead each guest program started in a copy of the launcher is joined to the Bridge32 that
// started it by a socket (B32_MACH_LINK), and on that link:
//
// - a name the child registers with bootstrap_register is told to the parent, whose bootstrap_look_up finds it;
// - a simple message the parent's guest sends to such a name is sent on the link and delivered, in the child, to
//   the port it registered; a port right the message carries (its reply port) arrives as a proxy, a port of the
//   child's own that stands for the parent's thread or task;
// - the child's thread and vm calls on a proxy are asked of the parent, which makes them on its own guest's thread
//   or memory and answers.
//
// TransGaming's Cider (Wine) needs it: wineserver, which the game starts, registers com.transgaming.server:<pid>,
// and each of the game's threads sends it its thread port, which the server suspends, reads and sets the registers
// of (Grand Theft Auto: Vice City and its other ports). Only the parent's look-ups reach the child's names, and only
// the calls Cider's server makes are carried.

#include "Thunks.h"

#include "core/Log.h"
#include "core/Runtime.h"

#include <mach/mach.h>
#include <sys/socket.h>
#include <unistd.h>

#include <condition_variable>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

using namespace b32;

namespace {

enum Frame : uint32_t {
    kRegister = 1,  // child to parent: name, port
    kMessage = 2,   // parent to child: target port, id, reply token, body
    kRequest = 3,   // child to parent: serial, call, token, arguments
    kReply = 4,     // parent to child: serial, result, data
};
enum TokenKind : uint32_t { kNone = 0, kTask = 1, kThread = 2, kOther = 3 };
constexpr uint32_t kThreadSuspend = kLinkThreadSuspend, kThreadResume = kLinkThreadResume,
                   kThreadAbort = kLinkThreadAbort, kThreadTerminate = kLinkThreadTerminate,
                   kThreadGetState = kLinkThreadGetState, kThreadSetState = kLinkThreadSetState, kVmRead = kLinkVmRead,
                   kVmWrite = kLinkVmWrite, kVmRegion = kLinkVmRegion, kVmProtect = kLinkVmProtect;

const bool traceLink = getenv("B32_TRACE_MACHLINK") != nullptr;

// Frames: a 32-bit length of what follows, then 32-bit words and byte strings.
struct Writer {
    std::vector<uint8_t> bytes = std::vector<uint8_t>(4);
    Writer &u32(uint32_t v) {
        bytes.insert(bytes.end(), reinterpret_cast<uint8_t *>(&v), reinterpret_cast<uint8_t *>(&v) + 4);
        return *this;
    }
    Writer &data(const void *p, uint32_t n) {
        u32(n);
        bytes.insert(bytes.end(), static_cast<const uint8_t *>(p), static_cast<const uint8_t *>(p) + n);
        return *this;
    }
    Writer &str(const std::string &s) { return data(s.data(), uint32_t(s.size())); }
};
struct Reader {
    std::vector<uint8_t> bytes;
    size_t at = 0;
    uint32_t u32() {
        uint32_t v = 0;
        if (at + 4 <= bytes.size()) std::memcpy(&v, bytes.data() + at, 4);
        at += 4;
        return v;
    }
    std::vector<uint8_t> data() {
        uint32_t n = u32();
        if (at + n > bytes.size()) n = at < bytes.size() ? uint32_t(bytes.size() - at) : 0;
        std::vector<uint8_t> out(bytes.begin() + long(at), bytes.begin() + long(at + n));
        at += n;
        return out;
    }
    std::string str() {
        auto d = data();
        return std::string(d.begin(), d.end());
    }
};

bool sendAll(int fd, const void *p, size_t n) {
    auto *b = static_cast<const uint8_t *>(p);
    while (n) {
        ssize_t w = ::send(fd, b, n, 0);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            return false;
        }
        b += w;
        n -= size_t(w);
    }
    return true;
}
bool readAll(int fd, void *p, size_t n) {
    auto *b = static_cast<uint8_t *>(p);
    while (n) {
        ssize_t r = ::recv(fd, b, n, 0);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            return false;
        }
        b += r;
        n -= size_t(r);
    }
    return true;
}

struct Link {
    int fd;
    std::mutex sendLock;
    bool send(Writer &w) {
        uint32_t n = uint32_t(w.bytes.size() - 4);
        std::memcpy(w.bytes.data(), &n, 4);
        std::lock_guard guard(sendLock);
        return sendAll(fd, w.bytes.data(), w.bytes.size());
    }
    bool receive(Reader &r) {
        uint32_t n = 0;
        if (!readAll(fd, &n, 4) || n > (64u << 20)) return false;
        r.bytes.resize(n);
        r.at = 0;
        return readAll(fd, r.bytes.data(), n);
    }
};

std::mutex lock;
std::condition_variable changed;
Runtime *runtime = nullptr;

// The parent's side: names its children registered, and the port names its guest was given for them.
struct Remote {
    Link *link;
    uint32_t port;  // the child's
};
std::map<std::string, Remote> registered;
std::map<uint32_t, Remote> remotes;  // by the name the parent's guest holds

// The child's side: the link to the parent, its proxies and the requests waiting for an answer.
Link *parentLink = nullptr;
std::map<std::pair<uint32_t, uint32_t>, uint32_t> proxyByToken;
std::map<uint32_t, std::pair<uint32_t, uint32_t>> tokenByProxy;
struct Pending {
    bool done = false;
    uint32_t result = 0;
    std::vector<uint8_t> data;
};
std::map<uint32_t, Pending *> pending;
uint32_t nextSerial = 1;

mach_port_t newPortName() {
    mach_port_name_t name = MACH_PORT_NULL;
    ::mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &name);
    return name;
}

// --- the parent's guest, as the child asks ------------------------------------------------------------------

uint32_t threadCall(uint32_t call, uint32_t port, Reader &args, Writer &out) {
    Cpu *cpu = Cpu::forThread(port);
    uint32_t endedSp;
    bool ended = !cpu && Cpu::endedThread(port, endedSp);
    switch (call) {
    case kThreadSuspend:
        if (cpu) cpu->suspend();
        return cpu || ended ? KERN_SUCCESS : KERN_INVALID_ARGUMENT;
    case kThreadResume:
        if (cpu) cpu->resume();
        return cpu || ended ? KERN_SUCCESS : KERN_INVALID_ARGUMENT;
    case kThreadAbort:
        return cpu || ended ? KERN_SUCCESS : KERN_INVALID_ARGUMENT;
    case kThreadTerminate:
        log("machlink: thread_terminate(0x%x) asked by the child: left running", port);
        return cpu || ended ? KERN_SUCCESS : KERN_INVALID_ARGUMENT;
    case kThreadGetState: {
        int flavor = int(args.u32());
        uint32_t count = args.u32();
        if (!cpu || !runtime) return KERN_INVALID_ARGUMENT;
        GuestMemory &mem = cpu->mem();
        GuestAddr scratch = runtime->heap().calloc(1, 4 + count * 4 + 4);
        mem.write<uint32_t>(scratch, count);
        bool ok = cpu->threadState(flavor, scratch + 4, scratch);
        uint32_t got = ok ? mem.read<uint32_t>(scratch) : 0;
        std::vector<uint32_t> words(got);
        for (uint32_t i = 0; i < got; i++) words[i] = mem.read<uint32_t>(scratch + 4 + i * 4);
        runtime->heap().free(scratch);
        if (!ok) return KERN_INVALID_ARGUMENT;
        out.data(words.data(), got * 4);
        return KERN_SUCCESS;
    }
    case kThreadSetState:
        log("machlink: thread_set_state(0x%x) asked by the child: not carried", port);
        return KERN_FAILURE;
    }
    return KERN_INVALID_ARGUMENT;
}

uint32_t taskCall(uint32_t call, Reader &args, Writer &out) {
    if (!runtime) return KERN_FAILURE;
    GuestMemory &mem = runtime->mem();
    switch (call) {
    case kVmRead: {
        GuestAddr from = args.u32();
        uint32_t size = args.u32();
        if (!size || !mem.isMapped(from) || !mem.isMapped(from + size - 1)) return KERN_INVALID_ADDRESS;
        out.data(mem.ptr<void>(from), size);
        return KERN_SUCCESS;
    }
    case kVmWrite: {
        GuestAddr to = args.u32();
        std::vector<uint8_t> bytes = args.data();
        if (bytes.empty()) return KERN_SUCCESS;
        if (!mem.isMapped(to) || !mem.isMapped(to + uint32_t(bytes.size()) - 1)) return KERN_INVALID_ADDRESS;
        std::memcpy(mem.ptr<void>(to), bytes.data(), bytes.size());
        return KERN_SUCCESS;
    }
    case kVmRegion: {
        // The mapped run of pages at or after the address, read and write (the guest's memory is one reservation
        // whose protections the guest doesn't see).
        constexpr uint64_t kPage = 4096;
        uint64_t start = args.u32() & ~(kPage - 1);
        while (start < (1ull << 32) && !mem.isMapped(GuestAddr(start))) start += kPage;
        if (start >= (1ull << 32)) return KERN_INVALID_ADDRESS;
        uint64_t end = start;
        while (end < (1ull << 32) && mem.isMapped(GuestAddr(end))) end += kPage;
        out.u32(uint32_t(start)).u32(uint32_t(end - start));
        return KERN_SUCCESS;
    }
    case kVmProtect:
        return KERN_SUCCESS;
    }
    return KERN_INVALID_ARGUMENT;
}

void serveChild(Link *link) {
    Reader r;
    while (link->receive(r)) {
        uint32_t type = r.u32();
        if (type == kRegister) {
            std::string name = r.str();
            uint32_t port = r.u32();
            if (traceLink) log("machlink: the child registered %s (its port 0x%x)", name.c_str(), port);
            std::lock_guard guard(lock);
            registered[name] = {link, port};
            changed.notify_all();
        } else if (type == kRequest) {
            uint32_t serial = r.u32(), call = r.u32(), kind = r.u32(), value = r.u32();
            Writer data;
            uint32_t result = kind == kThread ? threadCall(call, value, r, data)
                              : kind == kTask ? taskCall(call, r, data)
                                              : uint32_t(KERN_INVALID_ARGUMENT);
            if (traceLink) log("machlink: call %u on %u:0x%x for the child -> %d", call, kind, value, int(result));
            Writer w;
            w.u32(kReply).u32(serial).u32(result);
            w.bytes.insert(w.bytes.end(), data.bytes.begin() + 4, data.bytes.end());
            link->send(w);
        }
    }
    if (traceLink) log("machlink: a child's link closed");
}

// --- the child: messages from the parent, and the parent's answers ------------------------------------------

void serveParent(Link *link) {
    Reader r;
    while (link->receive(r)) {
        uint32_t type = r.u32();
        if (type == kMessage) {
            uint32_t target = r.u32(), id = r.u32(), kind = r.u32(), value = r.u32();
            std::vector<uint8_t> body = r.data();
            uint32_t proxy = MACH_PORT_NULL;
            if (kind != kNone) {
                std::lock_guard guard(lock);
                auto key = std::make_pair(kind, value);
                auto it = proxyByToken.find(key);
                if (it != proxyByToken.end()) {
                    proxy = it->second;
                } else {
                    proxy = newPortName();
                    proxyByToken[key] = proxy;
                    tokenByProxy[proxy] = key;
                }
            }
            std::vector<uint8_t> buffer(sizeof(mach_msg_header_t) + body.size());
            auto *header = reinterpret_cast<mach_msg_header_t *>(buffer.data());
            header->msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, proxy ? MACH_MSG_TYPE_MAKE_SEND : 0);
            header->msgh_size = mach_msg_size_t(buffer.size());
            header->msgh_remote_port = target;
            header->msgh_local_port = proxy;
            header->msgh_id = mach_msg_id_t(id);
            std::memcpy(buffer.data() + sizeof(mach_msg_header_t), body.data(), body.size());
            kern_return_t kr = ::mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, header->msgh_size, 0,
                                          MACH_PORT_NULL, 5000, MACH_PORT_NULL);
            if (traceLink)
                log("machlink: message %d for port 0x%x, reply port %u:0x%x as 0x%x -> 0x%x", int(id), target, kind,
                    value, proxy, kr);
        } else if (type == kReply) {
            uint32_t serial = r.u32(), result = r.u32();
            std::lock_guard guard(lock);
            auto it = pending.find(serial);
            if (it != pending.end()) {
                it->second->result = result;
                it->second->data.assign(r.bytes.begin() + long(r.at), r.bytes.end());
                it->second->done = true;
                changed.notify_all();
            }
        }
    }
    // The parent has gone: nothing waiting will be answered.
    std::lock_guard guard(lock);
    for (auto &[serial, p] : pending) {
        p->result = KERN_FAILURE;
        p->done = true;
    }
    parentLink = nullptr;
    changed.notify_all();
}

// The link to the parent, set up as this Bridge32 starts, its end moved above the guest's descriptors.
[[maybe_unused]] const bool joined = [] {
    const char *fd = getenv("B32_MACH_LINK");
    if (!fd) return false;
    int from = std::atoi(fd), to = ::fcntl(from, F_DUPFD_CLOEXEC, 901);
    unsetenv("B32_MACH_LINK");
    if (to < 0) return false;
    ::close(from);
    parentLink = new Link{to};
    std::thread(serveParent, parentLink).detach();
    return true;
}();

// Asks the parent; KERN_FAILURE when there is no parent to ask.
uint32_t ask(uint32_t call, std::pair<uint32_t, uint32_t> token, Writer &args, Reader &answer) {
    Pending p;
    uint32_t serial;
    Link *link;
    {
        std::lock_guard guard(lock);
        link = parentLink;
        if (!link) return KERN_FAILURE;
        serial = nextSerial++;
        pending[serial] = &p;
    }
    Writer w;
    w.u32(kRequest).u32(serial).u32(call).u32(token.first).u32(token.second);
    w.bytes.insert(w.bytes.end(), args.bytes.begin() + 4, args.bytes.end());
    if (link->send(w)) {
        std::unique_lock guard(lock);
        changed.wait(guard, [&] { return p.done; });
    } else {
        p.result = KERN_FAILURE;
    }
    std::lock_guard guard(lock);
    pending.erase(serial);
    answer.bytes = std::move(p.data);
    answer.at = 0;
    return p.result;
}

bool proxyToken(uint32_t port, std::pair<uint32_t, uint32_t> &token) {
    std::lock_guard guard(lock);
    auto it = tokenByProxy.find(port);
    if (it == tokenByProxy.end()) return false;
    token = it->second;
    return true;
}

}  // namespace

// --- what spawn.cpp and the thunks call -----------------------------------------------------------------------

void b32::machLinkNoteRuntime(Runtime &rt) { runtime = &rt; }

int b32::machLinkForChild(int &childEnd) {
    int pair[2];
    if (::socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) return -1;
    ::fcntl(pair[0], F_SETFD, FD_CLOEXEC);
    childEnd = pair[1];
    return pair[0];
}

void b32::machLinkChildStarted(int parentEnd) { std::thread(serveChild, new Link{parentEnd}).detach(); }

bool b32::machLinkRegister(const std::string &name, uint32_t port) {
    Link *link;
    {
        std::lock_guard guard(lock);
        link = parentLink;
    }
    if (!link) return false;
    Writer w;
    w.u32(kRegister).str(name).u32(port);
    return link->send(w);
}

bool b32::machLinkLookUp(const std::string &name, uint32_t &port) {
    std::unique_lock guard(lock);
    // A child registers as it starts, which may be a moment after the parent goes on.
    if (!changed.wait_for(guard, std::chrono::seconds(5), [&] { return registered.count(name) != 0; })) return false;
    Remote remote = registered[name];
    port = newPortName();
    remotes[port] = remote;
    return true;
}

bool b32::machLinkSend(Call &c, GuestAddr at, int32_t &result) {
    uint32_t remotePort = c.mem.read<uint32_t>(at + 8);
    Remote remote;
    {
        std::lock_guard guard(lock);
        auto it = remotes.find(remotePort);
        if (it == remotes.end()) return false;
        remote = it->second;
    }
    uint32_t size = c.mem.read<uint32_t>(at + 4), reply = c.mem.read<uint32_t>(at + 12);
    int32_t id = c.mem.read<int32_t>(at + 20);
    uint32_t kind = reply == MACH_PORT_NULL               ? kNone
                    : reply == mach_task_self()           ? kTask
                    : Cpu::forThread(reply) != nullptr    ? kThread
                                                          : kOther;
    uint32_t bodySize = size > 24 ? size - 24 : 0;
    Writer w;
    w.u32(kMessage).u32(remote.port).u32(uint32_t(id)).u32(kind).u32(reply);
    w.data(bodySize ? c.mem.ptr<void>(at + 24) : "", bodySize);
    result = remote.link->send(w) ? MACH_MSG_SUCCESS : MACH_SEND_INVALID_DEST;
    if (traceLink) log("machlink: sent message %d to the child's 0x%x, reply port 0x%x (%u)", id, remote.port, reply, kind);
    return true;
}

bool b32::machLinkThreadCall(Call &c, uint32_t call, uint32_t port, uint32_t flavor, GuestAddr state,
                             GuestAddr count) {
    std::pair<uint32_t, uint32_t> token;
    if (!proxyToken(port, token)) return false;
    Writer args;
    Reader answer;
    if (call == kThreadGetState) {
        args.u32(flavor).u32(c.mem.read<uint32_t>(count));
        uint32_t result = ask(call, token, args, answer);
        if (result == KERN_SUCCESS) {
            std::vector<uint8_t> bytes = answer.data();
            uint32_t words = uint32_t(bytes.size() / 4);
            for (uint32_t i = 0; i < words; i++) {
                uint32_t word;
                std::memcpy(&word, bytes.data() + i * 4, 4);
                c.mem.write<uint32_t>(state + i * 4, word);
            }
            c.mem.write<uint32_t>(count, words);
        }
        c.ret(result);
        return true;
    }
    if (call == kThreadSetState) {
        args.u32(flavor).data(c.mem.ptr<void>(state), count * 4);
    }
    c.ret(ask(call, token, args, answer));
    return true;
}

bool b32::machLinkTaskCall(Call &c, uint32_t call, uint32_t task, GuestAddr address, uint32_t size, GuestAddr data,
                           GuestAddr sizeOut) {
    std::pair<uint32_t, uint32_t> token;
    if (!proxyToken(task, token)) return false;
    Writer args;
    Reader answer;
    uint32_t result;
    switch (call) {
    case kVmRead: {
        args.u32(address).u32(size);
        result = ask(call, token, args, answer);
        if (result == KERN_SUCCESS) {
            std::vector<uint8_t> bytes = answer.data();
            std::memcpy(c.mem.ptr<void>(data), bytes.data(), bytes.size());
            if (sizeOut) c.mem.write<uint32_t>(sizeOut, uint32_t(bytes.size()));
        }
        break;
    }
    case kVmWrite:
        args.u32(address).data(c.mem.ptr<void>(data), size);
        result = ask(call, token, args, answer);
        break;
    case kVmRegion:
        // address and sizeOut are the caller's in-out address and its size; data the basic info (8 words).
        args.u32(c.mem.read<uint32_t>(address));
        result = ask(call, token, args, answer);
        if (result == KERN_SUCCESS) {
            uint32_t start = answer.u32(), length = answer.u32();
            c.mem.write<uint32_t>(address, start);
            c.mem.write<uint32_t>(sizeOut, length);
            for (uint32_t i = 0; i < 8; i++) c.mem.write<uint32_t>(data + i * 4, 0);
            c.mem.write<int32_t>(data, 3);      // protection: read and write
            c.mem.write<int32_t>(data + 4, 7);  // max_protection
            c.mem.write<int32_t>(data + 8, 1);  // inheritance
        }
        break;
    default:
        result = ask(call, token, args, answer);
    }
    c.ret(result);
    return true;
}

// --- thunks the Mac's libSystem has that Bridge32 had none of ---------------------------------------------------

// kern_return_t thread_abort(thread_act_t) and thread_terminate(thread_act_t): a proxy's are asked of the parent;
// this process's own threads aren't aborted or ended from outside.
B32_THUNK(_thread_abort) {
    uint32_t port = c.args.u32();
    if (!machLinkThreadCall(c, kThreadAbort, port, 0, 0, 0)) c.ret(KERN_SUCCESS);
}
B32_THUNK(_thread_terminate) {
    uint32_t port = c.args.u32();
    if (machLinkThreadCall(c, kThreadTerminate, port, 0, 0, 0)) return;
    log("thread_terminate(0x%x): left running", port);
    c.ret(KERN_SUCCESS);
}
// kern_return_t vm_write(vm_map_t, vm_address_t address, vm_offset_t data, mach_msg_type_number_t count)
B32_THUNK(_vm_write) {
    uint32_t task = c.args.u32();
    GuestAddr to = c.args.ptr(), from = c.args.ptr();
    uint32_t count = c.args.u32();
    if (machLinkTaskCall(c, kVmWrite, task, to, count, from, 0)) return;
    if (!count) return c.ret(KERN_SUCCESS);
    if (!c.mem.isMapped(to) || !c.mem.isMapped(to + count - 1)) return c.ret(KERN_INVALID_ADDRESS);
    std::memmove(c.mem.ptr<void>(to), c.mem.ptr<void>(from), count);
    c.ret(KERN_SUCCESS);
}
// kern_return_t mach_port_destroy(ipc_space_t, mach_port_name_t)
B32_THUNK(_mach_port_destroy) {
    c.args.u32();
    c.ret(::mach_port_destroy(mach_task_self(), c.args.u32()));
}
