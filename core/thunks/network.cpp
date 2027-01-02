// BSD sockets and name lookup on the host's network stack.
//
// Most structures look the same to both ABIs, so guest pointers pass straight
// through: sockaddr and its variants (they carry their own length),
// socklen_t, fd_set (32 32-bit words), struct linger, struct in_addr. The rest
// is converted:
//  - struct timeval: two 32-bit words in the guest, a 64-bit tv_sec on the host
//  - hostent, addrinfo and ifaddrs, which are full of pointers: built in
//    guest memory from the host's results
// Sockets never raise SIGPIPE (SO_NOSIGPIPE), which would end the whole app.
//
// None of this is converted for big-endian guests yet: socklen_t pointers,
// fd_set's bit words, socket option values and the structs built for the guest
// all have a byte order the host doesn't share, and no PowerPC app has needed
// them. The thunks aren't there, so an app that imports one is told at load; select alone is at the end.

#if !defined(B32_GUEST_BIG_ENDIAN)

#include "Thunks.h"
#include "core/Runtime.h"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netdb.h>
#include <netinet/in.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include <cerrno>
#include <cstring>
#include <vector>

using namespace b32;

namespace {

void *hostPtr(Call &c, GuestAddr p) { return p ? c.mem.ptr<void>(p) : nullptr; }
socklen_t *hostLen(Call &c, GuestAddr p) { return p ? c.mem.ptr<socklen_t>(p) : nullptr; }

// Returns a socket call's result, setting the guest's errno on failure.
void result(Call &c, long value) {
    if (value < 0) setGuestErrno(c, errno);
    c.ret(uint32_t(int32_t(value)));
}

void noSigpipe(int fd) {
    int on = 1;
    if (fd >= 0) ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
}

struct timeval readTimeval(Call &c, GuestAddr p) {
    return {c.mem.read<int32_t>(p), c.mem.read<int32_t>(p + 4)};
}

void writeTimeval(Call &c, GuestAddr p, const struct timeval &tv) {
    c.mem.write<int32_t>(p, int32_t(tv.tv_sec));
    c.mem.write<int32_t>(p + 4, tv.tv_usec);
}

bool isTimeout(int level, int name) { return level == SOL_SOCKET && (name == SO_RCVTIMEO || name == SO_SNDTIMEO); }

// Copies bytes into a fresh guest allocation.
GuestAddr guestCopy(Call &c, const void *data, size_t size) {
    GuestAddr p = c.heap.alloc(uint32_t(size));
    c.mem.copyIn(p, data, size);
    return p;
}
GuestAddr guestString(Call &c, const char *s) { return s ? guestCopy(c, s, std::strlen(s) + 1) : 0; }
GuestAddr guestSockaddr(Call &c, const struct sockaddr *sa) { return sa ? guestCopy(c, sa, sa->sa_len) : 0; }

}  // namespace

// --- sockets -------------------------------------------------------------------------------

B32_THUNK(_socket) {
    int domain = c.args.i32(), type = c.args.i32();
    int fd = ::socket(domain, type, c.args.i32());
    noSigpipe(fd);
    result(c, fd);
}

B32_THUNK(_bind) {
    int fd = c.args.i32();
    auto *addr = static_cast<sockaddr *>(hostPtr(c, c.args.ptr()));
    result(c, ::bind(fd, addr, c.args.u32()));
}

B32_THUNK(_connect) {
    int fd = c.args.i32();
    auto *addr = static_cast<sockaddr *>(hostPtr(c, c.args.ptr()));
    result(c, ::connect(fd, addr, c.args.u32()));
}

B32_THUNK(_listen) {
    int fd = c.args.i32();
    result(c, ::listen(fd, c.args.i32()));
}

B32_THUNK(_accept) {
    int fd = c.args.i32();
    auto *addr = static_cast<sockaddr *>(hostPtr(c, c.args.ptr()));
    int client = ::accept(fd, addr, hostLen(c, c.args.ptr()));
    noSigpipe(client);
    result(c, client);
}

B32_THUNK(_shutdown) {
    int fd = c.args.i32();
    result(c, ::shutdown(fd, c.args.i32()));
}

B32_THUNK(_send) {
    int fd = c.args.i32();
    void *buf = hostPtr(c, c.args.ptr());
    size_t len = c.args.u32();
    result(c, ::send(fd, buf, len, c.args.i32()));
}

B32_THUNK(_recv) {
    int fd = c.args.i32();
    void *buf = hostPtr(c, c.args.ptr());
    size_t len = c.args.u32();
    result(c, ::recv(fd, buf, len, c.args.i32()));
}

// ssize_t sendto(int, const void *, size_t, int flags, const struct sockaddr *, socklen_t)
B32_THUNK(_sendto) {
    int fd = c.args.i32();
    void *buf = hostPtr(c, c.args.ptr());
    size_t len = c.args.u32();
    int flags = c.args.i32();
    auto *to = static_cast<sockaddr *>(hostPtr(c, c.args.ptr()));
    result(c, ::sendto(fd, buf, len, flags, to, c.args.u32()));
}

// ssize_t recvfrom(int, void *, size_t, int flags, struct sockaddr *, socklen_t *)
B32_THUNK(_recvfrom) {
    int fd = c.args.i32();
    void *buf = hostPtr(c, c.args.ptr());
    size_t len = c.args.u32();
    int flags = c.args.i32();
    auto *from = static_cast<sockaddr *>(hostPtr(c, c.args.ptr()));
    result(c, ::recvfrom(fd, buf, len, flags, from, hostLen(c, c.args.ptr())));
}

B32_THUNK(_getsockname) {
    int fd = c.args.i32();
    auto *addr = static_cast<sockaddr *>(hostPtr(c, c.args.ptr()));
    result(c, ::getsockname(fd, addr, hostLen(c, c.args.ptr())));
}

B32_THUNK(_getpeername) {
    int fd = c.args.i32();
    auto *addr = static_cast<sockaddr *>(hostPtr(c, c.args.ptr()));
    result(c, ::getpeername(fd, addr, hostLen(c, c.args.ptr())));
}

// int setsockopt(int, int level, int name, const void *value, socklen_t)
B32_THUNK(_setsockopt) {
    int fd = c.args.i32(), level = c.args.i32(), name = c.args.i32();
    GuestAddr value = c.args.ptr();
    socklen_t len = c.args.u32();
    if (isTimeout(level, name) && value) {
        struct timeval tv = readTimeval(c, value);
        result(c, ::setsockopt(fd, level, name, &tv, sizeof tv));
        return;
    }
    result(c, ::setsockopt(fd, level, name, hostPtr(c, value), len));
}

// int getsockopt(int, int level, int name, void *value, socklen_t *len)
B32_THUNK(_getsockopt) {
    int fd = c.args.i32(), level = c.args.i32(), name = c.args.i32();
    GuestAddr value = c.args.ptr(), len = c.args.ptr();
    if (isTimeout(level, name) && value) {
        struct timeval tv{};
        socklen_t size = sizeof tv;
        int r = ::getsockopt(fd, level, name, &tv, &size);
        if (r == 0) {
            writeTimeval(c, value, tv);
            if (len) c.mem.write<uint32_t>(len, 8);
        }
        result(c, r);
        return;
    }
    result(c, ::getsockopt(fd, level, name, hostPtr(c, value), hostLen(c, len)));
}

// int select(int, fd_set *, fd_set *, fd_set *, struct timeval *)
B32_THUNK(_select) {
    noteForkChildWaits();
    int n = c.args.i32();
    auto *readSet = static_cast<fd_set *>(hostPtr(c, c.args.ptr()));
    auto *writeSet = static_cast<fd_set *>(hostPtr(c, c.args.ptr()));
    auto *errorSet = static_cast<fd_set *>(hostPtr(c, c.args.ptr()));
    GuestAddr timeout = c.args.ptr();
    struct timeval tv{};
    if (timeout) tv = readTimeval(c, timeout);
    int r = ::select(n, readSet, writeSet, errorSet, timeout ? &tv : nullptr);
    if (timeout) writeTimeval(c, timeout, tv);  // like Linux, Darwin leaves it; harmless either way
    result(c, r);
}

// --- interfaces ---------------------------------------------------------------------------------

B32_THUNK(_if_nametoindex) { c.ret(::if_nametoindex(c.mem.cstr(c.args.ptr()))); }

// int getifaddrs(struct ifaddrs **): each guest node
//   { ifa_next, ifa_name, ifa_flags, ifa_addr, ifa_netmask, ifa_dstaddr, ifa_data }
// is its own allocation, with its name and addresses in separate ones.
B32_THUNK(_getifaddrs) {
    GuestAddr out = c.args.ptr();
    struct ifaddrs *list = nullptr;
    if (::getifaddrs(&list) != 0) {
        result(c, -1);
        return;
    }
    GuestAddr first = 0, previous = 0;
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        GuestAddr node = c.heap.calloc(1, 28);
        c.mem.write<uint32_t>(node + 4, guestString(c, i->ifa_name));
        c.mem.write<uint32_t>(node + 8, i->ifa_flags);
        c.mem.write<uint32_t>(node + 12, guestSockaddr(c, i->ifa_addr));
        c.mem.write<uint32_t>(node + 16, guestSockaddr(c, i->ifa_netmask));
        c.mem.write<uint32_t>(node + 20, guestSockaddr(c, i->ifa_dstaddr));
        if (previous) c.mem.write<uint32_t>(previous, node);
        else first = node;
        previous = node;
    }
    ::freeifaddrs(list);
    c.mem.write<uint32_t>(out, first);
    c.ret(0);
}

B32_THUNK(_freeifaddrs) {
    for (GuestAddr node = c.args.ptr(); node;) {
        GuestAddr next = c.mem.read<uint32_t>(node);
        for (uint32_t offset : {4u, 12u, 16u, 20u})
            if (GuestAddr p = c.mem.read<uint32_t>(node + offset)) c.heap.free(p);
        c.heap.free(node);
        node = next;
    }
}

// struct if_nameindex *if_nameindex(void): an array of guest { if_index, if_name } pairs, 8 bytes
// each, ending in a zero pair, with each name in its own allocation.
B32_THUNK(_if_nameindex) {
    struct if_nameindex *list = ::if_nameindex();
    if (!list) {
        setGuestErrno(c, errno);
        c.ret(0);
        return;
    }
    size_t count = 0;
    while (list[count].if_index) count++;
    GuestAddr array = c.heap.calloc(count + 1, 8);
    for (size_t i = 0; i < count; i++) {
        c.mem.write<uint32_t>(array + 8 * i, list[i].if_index);
        c.mem.write<uint32_t>(array + 8 * i + 4, guestString(c, list[i].if_name));
    }
    ::if_freenameindex(list);
    c.ret(array);
}

B32_THUNK(_if_freenameindex) {
    GuestAddr array = c.args.ptr();
    if (!array) return;
    for (GuestAddr entry = array; c.mem.read<uint32_t>(entry); entry += 8)
        if (GuestAddr name = c.mem.read<uint32_t>(entry + 4)) c.heap.free(name);
    c.heap.free(array);
}

// --- addresses --------------------------------------------------------------------------------

B32_THUNK(_inet_addr) { c.ret(::inet_addr(c.mem.cstr(c.args.ptr()))); }

// int inet_aton(const char *, struct in_addr *)
B32_THUNK(_inet_aton) {
    const char *s = c.mem.cstr(c.args.ptr());
    auto *addr = static_cast<in_addr *>(hostPtr(c, c.args.ptr()));
    c.ret(uint32_t(::inet_aton(s, addr)));
}

// char *inet_ntoa(struct in_addr): the result lives in a per-thread buffer.
B32_THUNK(_inet_ntoa) {
    static thread_local GuestAddr buffer = 0;
    if (!buffer) buffer = c.heap.calloc(1, 16);
    struct in_addr addr = {c.args.u32()};
    const char *s = ::inet_ntoa(addr);
    c.mem.copyIn(buffer, s, std::strlen(s) + 1);
    c.ret(buffer);
}

// int inet_pton(int af, const char *src, void *dst)
B32_THUNK(_inet_pton) {
    int af = c.args.i32();
    const char *src = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::inet_pton(af, src, hostPtr(c, c.args.ptr()))));
}

// const char *inet_ntop(int af, const void *src, char *dst, socklen_t size)
B32_THUNK(_inet_ntop) {
    int af = c.args.i32();
    void *src = hostPtr(c, c.args.ptr());
    GuestAddr dst = c.args.ptr();
    socklen_t size = c.args.u32();
    c.ret(::inet_ntop(af, src, static_cast<char *>(hostPtr(c, dst)), size) ? dst : 0);
}

// --- name lookup -----------------------------------------------------------------------------

namespace {
// struct hostent { char *h_name; char **h_aliases; int h_addrtype, h_length; char **h_addr_list; },
// rebuilt per thread for each lookup.
GuestAddr guestHostent(Call &c, const struct hostent *h) {
    static thread_local std::vector<GuestAddr> previous;
    for (GuestAddr p : previous) c.heap.free(p);
    previous.clear();
    if (!h) return 0;
    auto keep = [&](GuestAddr p) { previous.push_back(p); return p; };
    auto pointerList = [&](char **items, size_t itemSize) {
        size_t count = 0;
        while (items && items[count]) count++;
        GuestAddr list = keep(c.heap.calloc(uint32_t(count + 1), 4));
        for (size_t i = 0; i < count; i++) {
            size_t size = itemSize ? itemSize : std::strlen(items[i]) + 1;
            c.mem.write<uint32_t>(list + uint32_t(i) * 4, keep(guestCopy(c, items[i], size)));
        }
        return list;
    };
    GuestAddr out = keep(c.heap.calloc(1, 20));
    c.mem.write<uint32_t>(out, keep(guestString(c, h->h_name)));
    c.mem.write<uint32_t>(out + 4, pointerList(h->h_aliases, 0));
    c.mem.write<int32_t>(out + 8, h->h_addrtype);
    c.mem.write<int32_t>(out + 12, h->h_length);
    c.mem.write<uint32_t>(out + 16, pointerList(h->h_addr_list, size_t(h->h_length)));
    return out;
}
}  // namespace

// int h_errno: the resolver's last error, which a guest reads after gethostbyname or gethostbyaddr failed.
namespace {
GuestAddr hErrnoVariable = 0;
void keepHErrno(Call &c) {
    if (hErrnoVariable) c.mem.write<int32_t>(hErrnoVariable, h_errno);
}
}  // namespace
B32_DATA(_h_errno, 4) { hErrnoVariable = addr; }
// void herror(const char *s) (netdb.h): "s: " and the resolver error in h_errno, on stderr (Galcon Legends, offline).
B32_THUNK(_herror) {
    GuestAddr s = c.args.ptr();
    const int error = hErrnoVariable ? c.mem.read<int32_t>(hErrnoVariable) : h_errno;
    std::fprintf(stderr, "%s%s%s\n", s ? c.mem.cstr(s) : "", s ? ": " : "", ::hstrerror(error));
}
B32_THUNK(_gethostbyname) {
    struct hostent *h = ::gethostbyname(c.mem.cstr(c.args.ptr()));
    if (!h) keepHErrno(c);
    c.ret(guestHostent(c, h));
}

// struct hostent *gethostbyaddr(const void *addr, socklen_t len, int type)
B32_THUNK(_gethostbyaddr) {
    void *addr = hostPtr(c, c.args.ptr());
    socklen_t len = c.args.u32();
    struct hostent *h = ::gethostbyaddr(addr, len, c.args.i32());
    if (!h) keepHErrno(c);
    c.ret(guestHostent(c, h));
}

// int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints,
//                 struct addrinfo **res)
// Guest addrinfo: { ai_flags, ai_family, ai_socktype, ai_protocol, ai_addrlen,
//                   ai_canonname, ai_addr, ai_next }, 32 bytes.
B32_THUNK(_getaddrinfo) {
    GuestAddr node = c.args.ptr(), service = c.args.ptr(), hintsAddr = c.args.ptr(), out = c.args.ptr();
    struct addrinfo hints{};
    if (hintsAddr) {
        hints.ai_flags = c.mem.read<int32_t>(hintsAddr);
        hints.ai_family = c.mem.read<int32_t>(hintsAddr + 4);
        hints.ai_socktype = c.mem.read<int32_t>(hintsAddr + 8);
        hints.ai_protocol = c.mem.read<int32_t>(hintsAddr + 12);
    }
    struct addrinfo *list = nullptr;
    int r = ::getaddrinfo(node ? c.mem.cstr(node) : nullptr, service ? c.mem.cstr(service) : nullptr,
                          hintsAddr ? &hints : nullptr, &list);
    if (r != 0) {
        c.ret(uint32_t(r));
        return;
    }
    GuestAddr first = 0, previous = 0;
    for (struct addrinfo *i = list; i; i = i->ai_next) {
        GuestAddr info = c.heap.calloc(1, 32);
        c.mem.write<int32_t>(info, i->ai_flags);
        c.mem.write<int32_t>(info + 4, i->ai_family);
        c.mem.write<int32_t>(info + 8, i->ai_socktype);
        c.mem.write<int32_t>(info + 12, i->ai_protocol);
        c.mem.write<uint32_t>(info + 16, i->ai_addrlen);
        c.mem.write<uint32_t>(info + 20, guestString(c, i->ai_canonname));
        c.mem.write<uint32_t>(info + 24, i->ai_addr ? guestCopy(c, i->ai_addr, i->ai_addrlen) : 0);
        if (previous) c.mem.write<uint32_t>(previous + 28, info);
        else first = info;
        previous = info;
    }
    ::freeaddrinfo(list);
    c.mem.write<uint32_t>(out, first);
    c.ret(0);
}

B32_THUNK(_freeaddrinfo) {
    for (GuestAddr info = c.args.ptr(); info;) {
        GuestAddr next = c.mem.read<uint32_t>(info + 28);
        for (uint32_t offset : {20u, 24u})
            if (GuestAddr p = c.mem.read<uint32_t>(info + offset)) c.heap.free(p);
        c.heap.free(info);
        info = next;
    }
}

B32_THUNK(_gai_strerror) { c.ret(c.rt.internString(::gai_strerror(c.args.i32()))); }

// int getnameinfo(const struct sockaddr *, socklen_t, char *host, socklen_t hostlen,
//                 char *serv, socklen_t servlen, int flags)
B32_THUNK(_getnameinfo) {
    auto *sa = static_cast<sockaddr *>(hostPtr(c, c.args.ptr()));
    socklen_t salen = c.args.u32();
    auto *host = static_cast<char *>(hostPtr(c, c.args.ptr()));
    socklen_t hostlen = c.args.u32();
    auto *serv = static_cast<char *>(hostPtr(c, c.args.ptr()));
    socklen_t servlen = c.args.u32();
    c.ret(uint32_t(::getnameinfo(sa, salen, host, hostlen, serv, servlen, c.args.i32())));
}

#endif  // !B32_GUEST_BIG_ENDIAN

#if defined(B32_GUEST_BIG_ENDIAN)
// select for big-endian guests, the one call here a PowerPC program has needed: Allegro 4's timer thread sleeps
// in it with no descriptors (Pyjamarama). fd_set is an array of 32-bit words, bit fd % 32 of word fd / 32, the
// same on both sides, so each word is only put in the other byte order.
#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/select.h>
#include <sys/time.h>

#include <atomic>
#include <cerrno>
#include <cstring>

using namespace b32;

// Sockets for a big-endian guest: none, as for a Mac with no network, since their calls aren't converted (above).
// socket fails with ENETDOWN, so no descriptor is ever a socket and the calls on one fail with ENOTSOCK; host lookups
// find nothing. inet_addr and inet_ntoa convert as the host's do, network order being the guest's own. Super
// Sleuth's Director network Xtra looks all of these up by name in System.framework once its game starts, and called
// the first null it got.
// The first socket call is logged, so a program's missing network shows in its log.
B32_THUNK(_socket) {
    static std::atomic<bool> told{false};
    if (!told.exchange(true)) log("socket: no network for a big-endian guest, so socket fails with ENETDOWN");
    setGuestErrno(c, ENETDOWN);
    c.ret(uint32_t(-1));
}
#define B32_NOT_A_SOCKET(name)          \
    B32_THUNK(name) {                   \
        setGuestErrno(c, ENOTSOCK);     \
        c.ret(uint32_t(-1));            \
    }
B32_NOT_A_SOCKET(_accept)
B32_NOT_A_SOCKET(_bind)
B32_NOT_A_SOCKET(_connect)
B32_NOT_A_SOCKET(_getpeername)
B32_NOT_A_SOCKET(_getsockname)
B32_NOT_A_SOCKET(_getsockopt)
B32_NOT_A_SOCKET(_listen)
B32_NOT_A_SOCKET(_recv)
B32_NOT_A_SOCKET(_recvfrom)
B32_NOT_A_SOCKET(_send)
B32_NOT_A_SOCKET(_sendto)
B32_NOT_A_SOCKET(_setsockopt)
B32_NOT_A_SOCKET(_shutdown)
#undef B32_NOT_A_SOCKET
// struct hostent *gethostbyname(const char *), gethostbyaddr(const void *, socklen_t, int): none found.
B32_THUNK(_gethostbyname) { c.ret(0); }
B32_THUNK(_gethostbyaddr) { c.ret(0); }
// in_addr_t inet_addr(const char *): the address in network order, which is the guest's.
B32_THUNK(_inet_addr) {
    GuestAddr text = c.args.ptr();
    c.ret(text ? ntohl(::inet_addr(c.mem.cstr(text))) : uint32_t(INADDR_NONE));
}
// char *inet_ntoa(struct in_addr): the dotted text in one buffer, used again by the next call as the host's is.
B32_THUNK(_inet_ntoa) {
    struct in_addr address;
    address.s_addr = htonl(c.args.u32());
    static GuestAddr buffer = 0;
    if (!buffer) buffer = c.heap.alloc(16);
    const char *text = ::inet_ntoa(address);
    c.mem.copyIn(buffer, text, std::strlen(text) + 1);
    c.ret(buffer);
}

// int select(int, fd_set *, fd_set *, fd_set *, struct timeval *)
B32_THUNK(_select) {
    noteForkChildWaits();
    int n = c.args.i32();
    GuestAddr sets[3] = {c.args.ptr(), c.args.ptr(), c.args.ptr()};
    GuestAddr timeout = c.args.ptr();
    if (n < 0 || n > FD_SETSIZE) n = FD_SETSIZE;
    uint32_t words = uint32_t(n + 31) / 32;
    fd_set host[3];
    for (int i = 0; i < 3; i++) {
        FD_ZERO(&host[i]);
        for (uint32_t w = 0; sets[i] && w < words; w++)
            reinterpret_cast<uint32_t *>(&host[i])[w] = c.mem.read<uint32_t>(sets[i] + w * 4);
    }
    struct timeval tv{};
    if (timeout) tv = {c.mem.read<int32_t>(timeout), c.mem.read<int32_t>(timeout + 4)};
    int r = ::select(n, sets[0] ? &host[0] : nullptr, sets[1] ? &host[1] : nullptr, sets[2] ? &host[2] : nullptr,
                     timeout ? &tv : nullptr);
    if (r < 0) {
        setGuestErrno(c, errno);
    } else {
        for (int i = 0; i < 3; i++)
            for (uint32_t w = 0; sets[i] && w < words; w++)
                c.mem.write<uint32_t>(sets[i] + w * 4, reinterpret_cast<uint32_t *>(&host[i])[w]);
    }
    c.ret(uint32_t(r));
}
#endif  // B32_GUEST_BIG_ENDIAN

// --- Open Transport, with no network --------------------------------------------------------------------------
// Open Transport went with 10.4's SDK, and today's Mac has none of it. A program that opens an endpoint is told the
// configuration is bad (kOTBadConfigurationErr), and every call on an endpoint, which can only be the null one,
// fails with kOTBadReferenceErr. Flash Player 8's plugin (in MDM Zinc projectors such as BlockAde Blitz) opens one
// whether or not Gestalt reports Open Transport, and on the failure removes its notifier and unbinds before going
// on without it.
namespace {
constexpr int32_t kOTBadReferenceErr = -3153, kOTBadConfigurationErr = -3282, kOTNotFoundErr = -3201;
}  // namespace
// OSStatus InitOpenTransportInContext(OTInitializationFlags, OTClientContextPtr *)
B32_THUNK(_InitOpenTransportInContext) {
    c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.heap.calloc(1, 16));
    c.ret(0);
}
B32_THUNK(_CloseOpenTransportInContext) {
    if (const GuestAddr context = c.args.ptr()) c.heap.free(context);
}
// OSStatus OTInetGetInterfaceInfo(InetInterfaceInfo *, SInt32 which): the Mac itself (127.0.0.1) as the one interface, and none after it. The record has 552 bytes:
// the address, net mask, broadcast, gateway and name server addresses, the version and the hardware address (all 0 but the first two), and more. Bryce ends when
// Open Transport does not start or has no interface.
B32_THUNK(_OTInetGetInterfaceInfo) {
    const GuestAddr info = c.args.ptr();
    const int32_t which = c.args.i32();
    if (!info || which > 0) return c.ret(uint32_t(kOTNotFoundErr));
    std::memset(c.mem.ptr<char>(info), 0, 552);
    c.mem.write<uint32_t>(info, 0x7F000001);
    c.mem.write<uint32_t>(info + 4, 0xFF000000);
    c.ret(0);
}
// void OTInetHostToString(InetHost, char *): "127.0.0.1". OSStatus OTInetStringToHost(const char *, InetHost *). An InetHost is the number itself.
B32_THUNK(_OTInetHostToString) {
    const uint32_t host = c.args.u32();
    char text[16];
    std::snprintf(text, sizeof text, "%u.%u.%u.%u", host >> 24, host >> 16 & 255, host >> 8 & 255, host & 255);
    if (const GuestAddr out = c.args.ptr()) c.mem.copyIn(out, text, uint32_t(std::strlen(text) + 1));
}
B32_THUNK(_OTInetStringToHost) {
    const GuestAddr text = c.args.ptr(), out = c.args.ptr();
    unsigned part[4];
    if (!text || std::sscanf(c.mem.cstr(text), "%3u.%3u.%3u.%3u", &part[0], &part[1], &part[2], &part[3]) != 4) return c.ret(uint32_t(-3150));  // kOTBadNameErr
    if (out) c.mem.write<uint32_t>(out, part[0] << 24 | (part[1] & 255) << 16 | (part[2] & 255) << 8 | (part[3] & 255));
    c.ret(0);
}
// void OTInitInetAddress(InetAddress *, InetPort, InetHost): the type AF_INET (2), the port, the host, 8 unused bytes. void OTMemcpy(void *, const void *, size).
B32_THUNK(_OTInitInetAddress) {
    const GuestAddr address = c.args.ptr();
    const uint32_t port = c.args.u32(), host = c.args.u32();
    if (!address) return;
    std::memset(c.mem.ptr<char>(address), 0, 16);
    c.mem.write<uint16_t>(address, 2), c.mem.write<uint16_t>(address + 2, uint16_t(port)), c.mem.write<uint32_t>(address + 4, host);
}
B32_THUNK(_OTMemcpy) {
    const GuestAddr to = c.args.ptr(), from = c.args.ptr();
    if (const uint32_t size = c.args.u32(); size && to && from) std::memmove(c.mem.ptr<char>(to), c.mem.ptr<char>(from), size);
}
// OTConfigurationRef OTCreateConfiguration(const char *path)
B32_THUNK(_OTCreateConfiguration) { c.ret(0); }
// EndpointRef OTOpenEndpointInContext(OTConfigurationRef, OTOpenFlags, TEndpointInfo *, OSStatus *err, context)
B32_THUNK(_OTOpenEndpointInContext) {
    c.args.u32(), c.args.u32(), c.args.ptr();
    if (GuestAddr err = c.args.ptr()) c.mem.write<uint32_t>(err, uint32_t(kOTBadConfigurationErr));
    c.ret(0);
}
// OTByteCount OTInitDNSAddress(DNSAddress *, char *): no address written.
B32_THUNK(_OTInitDNSAddress) { c.ret(0); }
// Calls on an endpoint: void ones do nothing, the others fail.
B32_THUNK(_OTRemoveNotifier) {}
B32_THUNK(_OTUseSyncIdleEvents) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTCancelSynchronousCalls) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTInstallNotifier) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTSetBlocking) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTSetNonBlocking) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTSetSynchronous) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTCloseProvider) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTBind) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTUnbind) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTConnect) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTListen) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTAccept) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTGetProtAddress) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTOptionManagement) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTLook) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTCountDataBytes) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTRcv) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTSnd) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTRcvUData) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTSndUData) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTRcvDisconnect) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTRcvOrderlyDisconnect) { c.ret(uint32_t(kOTBadReferenceErr)); }
B32_THUNK(_OTSndOrderlyDisconnect) { c.ret(uint32_t(kOTBadReferenceErr)); }
