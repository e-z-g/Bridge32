// libSystem: the C library. Functions that only touch memory run on the host
// with guest pointers translated in place; allocation goes to the guest heap.

#include "Format.h"
#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"

#include <sys/time.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <climits>
#include <cmath>
#include <cstdio>
#include <cctype>
#include <cstring>
#include <cwchar>
#include <vector>
#include <mutex>
#include <unordered_map>
#include <dlfcn.h>

using namespace b32;

namespace {
char *hostPtr(Call &c, GuestAddr p) { return p ? c.mem.ptr<char>(p) : nullptr; }
GuestAddr guestPtr(Call &c, GuestAddr base, const char *hostBase, const char *result) {
    return result ? GuestAddr(base + (result - hostBase)) : 0;
}
}  // namespace

// --- stdio -----------------------------------------------------------------

B32_THUNK(_printf) {
    const char *format = c.mem.cstr(c.args.ptr());
    std::string s = formatGuest(c, format, c.args);
    std::fwrite(s.data(), 1, s.size(), stdout);
    c.ret(uint32_t(s.size()));
}

B32_THUNK(_puts) {
    int r = std::puts(c.mem.cstr(c.args.ptr()));
    c.ret(uint32_t(r));
}

B32_THUNK(_putchar) { c.ret(uint32_t(std::putchar(c.args.i32()))); }

B32_THUNK(_snprintf) {
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    std::string s = formatGuest(c, c.mem.cstr(c.args.ptr()), c.args);
    if (size) {
        size_t n = std::min<size_t>(s.size(), size - 1);
        c.mem.copyIn(buf, s.data(), n);
        c.mem.write<char>(buf + uint32_t(n), '\0');
    }
    c.ret(uint32_t(s.size()));
}

// int asprintf(char **ret, const char *format, ...): the string is allocated in
// guest memory, for the guest to free.
B32_THUNK(_asprintf) {
    GuestAddr out = c.args.ptr();
    std::string s = formatGuest(c, c.mem.cstr(c.args.ptr()), c.args);
    GuestAddr str = c.heap.alloc(uint32_t(s.size() + 1));
    c.mem.copyIn(str, s.c_str(), s.size() + 1);
    if (out) c.mem.write<uint32_t>(out, str);
    c.ret(uint32_t(s.size()));
}

B32_THUNK(_sprintf) {
    GuestAddr buf = c.args.ptr();
    std::string s = formatGuest(c, c.mem.cstr(c.args.ptr()), c.args);
    c.mem.copyIn(buf, s.c_str(), s.size() + 1);
    c.ret(uint32_t(s.size()));
}

// The _FORTIFY_SOURCE variants carry the destination size, which the host
// doesn't need to check again.
B32_THUNK(___sprintf_chk) {
    GuestAddr buf = c.args.ptr();
    c.args.i32();  // flag
    c.args.u32();  // destination size
    std::string s = formatGuest(c, c.mem.cstr(c.args.ptr()), c.args);
    c.mem.copyIn(buf, s.c_str(), s.size() + 1);
    c.ret(uint32_t(s.size()));
}

// --- stdlib ----------------------------------------------------------------

B32_THUNK(_malloc) { c.ret(c.heap.allocForMalloc(c.args.u32())); }
B32_THUNK(_free) { c.heap.freeFromGuest(c.args.ptr()); }
B32_THUNK(_calloc) {
    uint32_t count = c.args.u32();
    c.ret(c.heap.calloc(count, c.args.u32()));
}
B32_THUNK(_realloc) {
    GuestAddr p = c.args.ptr();
    c.ret(c.heap.realloc(p, c.args.u32()));
}
// int posix_memalign(void **out, size_t alignment, size_t size)
B32_THUNK(_posix_memalign) {
    GuestAddr out = c.args.ptr();
    uint32_t alignment = c.args.u32(), size = c.args.u32();
    if (alignment == 0 || (alignment & (alignment - 1)) != 0) {
        c.ret(EINVAL);
        return;
    }
    GuestAddr p = c.heap.alloc(size ? size : 1, alignment);
    c.mem.write<uint32_t>(out, p);
    c.ret(p ? 0 : ENOMEM);
}
B32_THUNK(_malloc_size) { c.ret(c.heap.sizeOf(c.args.ptr())); }

// int *_NSGetArgc(void) and char ***_NSGetArgv(void): the process as the
// guest sees it, launched with no arguments but its executable's path.
namespace {
GuestAddr processArgs(Call &c) {
    static GuestAddr args = [&] {
        // int argc; char **argv; then argv's two entries.
        GuestAddr block = c.heap.calloc(1, 16);
        c.mem.write<int32_t>(block, 1);
        c.mem.write<uint32_t>(block + 4, block + 8);
        c.mem.write<uint32_t>(block + 8, c.rt.internString(c.rt.image().path));
        return block;
    }();
    return args;
}
}  // namespace
B32_THUNK(__NSGetArgc) { c.ret(processArgs(c)); }
B32_THUNK(__NSGetArgv) { c.ret(processArgs(c) + 4); }
// const char **_NSGetProgname(void): the executable's name, as crt1 sets it from argv[0].
B32_THUNK(__NSGetProgname) {
    static GuestAddr holder = [&] {
        const std::string &path = c.rt.image().path;
        GuestAddr word = c.heap.calloc(1, 4);
        c.mem.write<uint32_t>(word, c.rt.internString(path.substr(path.rfind('/') + 1)));
        return word;
    }();
    c.ret(holder);
}

B32_THUNK(_exit) {
    int status = c.args.i32();
    if (ForkChild *child = forkChild) return child->exited(c, status);
    log("guest called exit(%d) from 0x%08x", status, c.cpu.returnAddress());
    c.rt.exit(status);
}
B32_THUNK(__exit) {
    int status = c.args.i32();
    if (ForkChild *child = forkChild) return child->exited(c, status);
    log("guest called _exit(%d) from 0x%08x", status, c.cpu.returnAddress());
    c.rt.exit(status);
}
B32_THUNK(_abort) { fatal("guest called abort() from 0x%08x", c.cpu.returnAddress()); }

B32_THUNK(_atol) { c.ret(uint32_t(std::atol(c.mem.cstr(c.args.ptr())))); }
B32_THUNK(_atof) { c.retF64(std::atof(c.mem.cstr(c.args.ptr()))); }

// long strtol(const char *, char **end, int base) and strtoul: long is 32-bit.
B32_THUNK(_strtol) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const char *s = c.mem.cstr(str);
    char *end;
    long long value = std::strtoll(s, &end, base);
    if (endptr) c.mem.write<uint32_t>(endptr, str + GuestAddr(end - s));
    c.ret(uint32_t(int32_t(std::clamp<long long>(value, INT32_MIN, INT32_MAX))));
}
B32_THUNK(_strtol_l) { thunk__strtol(c); }  // with a locale_t after the base, which changes nothing for the digits
static void thunk__strtoul(Call &c);
B32_THUNK(_strtoul_l) { thunk__strtoul(c); }
B32_THUNK(_strtoul) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const char *s = c.mem.cstr(str);
    char *end;
    unsigned long long value = std::strtoull(s, &end, base);
    if (endptr) c.mem.write<uint32_t>(endptr, str + GuestAddr(end - s));
    c.ret(uint32_t(std::min<unsigned long long>(value, UINT32_MAX)));
}

B32_THUNK(_strtoll) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const char *s = c.mem.cstr(str);
    char *end;
    long long value = std::strtoll(s, &end, base);
    if (endptr) c.mem.write<uint32_t>(endptr, str + GuestAddr(end - s));
    c.ret64(uint64_t(value));
}
// intmax_t strtoimax(const char *, char **, int): intmax_t is 64 bits in the guest too.
B32_THUNK(_strtoimax) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const char *s = c.mem.cstr(str);
    char *end;
    long long value = std::strtoll(s, &end, base);
    if (endptr) c.mem.write<uint32_t>(endptr, str + GuestAddr(end - s));
    c.ret64(uint64_t(value));
}
B32_THUNK(_strtoull) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const char *s = c.mem.cstr(str);
    char *end;
    unsigned long long value = std::strtoull(s, &end, base);
    if (endptr) c.mem.write<uint32_t>(endptr, str + GuestAddr(end - s));
    c.ret64(uint64_t(value));
}
B32_THUNK(_atoi) { c.ret(uint32_t(std::atoi(c.mem.cstr(c.args.ptr())))); }
B32_THUNK(_abs) { c.ret(uint32_t(std::abs(c.args.i32()))); }
B32_THUNK(_labs) { c.ret(uint32_t(std::abs(c.args.i32()))); }  // long is 32-bit in the guest

// --- string.h --------------------------------------------------------------

B32_THUNK(_strlen) {
    GuestAddr s = c.args.ptr();
    if (!c.mem.isMapped(s)) {
        std::string frames;
        for (uint32_t ret : c.cpu.frameChain(12)) frames += " " + std::to_string(ret);
        fatal("strlen(0x%08x): unmapped (from 0x%08x; frames%s)", s, c.cpu.returnAddress(), frames.c_str());
    }
    c.ret(uint32_t(std::strlen(c.mem.cstr(s))));
}

// size_t strnlen(const char *s, size_t maxlen)
B32_THUNK(_strnlen) {
    GuestAddr s = c.args.ptr();
    uint32_t most = c.args.u32();
    uint32_t n = 0;
    while (n < most && c.mem.read<uint8_t>(s + n)) n++;
    c.ret(n);
}

B32_THUNK(_strcpy) {
    GuestAddr dst = c.args.ptr();
    std::strcpy(hostPtr(c, dst), c.mem.cstr(c.args.ptr()));
    c.ret(dst);
}

// char *stpcpy(char *dst, const char *src): the end of the copy.
B32_THUNK(_stpcpy) {
    GuestAddr dst = c.args.ptr();
    const char *src = c.mem.cstr(c.args.ptr());
    size_t length = std::strlen(src);
    std::memcpy(hostPtr(c, dst), src, length + 1);
    c.ret(dst + uint32_t(length));
}

B32_THUNK(_strncpy) {
    GuestAddr dst = c.args.ptr();
    const char *src = c.mem.cstr(c.args.ptr());
    std::strncpy(hostPtr(c, dst), src, c.args.u32());
    c.ret(dst);
}

B32_THUNK(_strcmp) {
    const char *a = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(std::strcmp(a, c.mem.cstr(c.args.ptr()))));
}

B32_THUNK(_strncmp) {
    const char *a = c.mem.cstr(c.args.ptr());
    const char *b = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(std::strncmp(a, b, c.args.u32())));
}

B32_THUNK(_strchr) {
    GuestAddr s = c.args.ptr();
    const char *host = c.mem.cstr(s);
    c.ret(guestPtr(c, s, host, std::strchr(host, c.args.i32())));
}

B32_THUNK(_strrchr) {
    GuestAddr s = c.args.ptr();
    const char *host = c.mem.cstr(s);
    c.ret(guestPtr(c, s, host, std::strrchr(host, c.args.i32())));
}
// char *index(const char *, int): BSD's strchr (Globulation 2's map loading).
B32_THUNK(_index) {
    GuestAddr s = c.args.ptr();
    const char *host = c.mem.cstr(s);
    c.ret(guestPtr(c, s, host, std::strchr(host, c.args.i32())));
}
B32_THUNK(_rindex) {
    GuestAddr s = c.args.ptr();
    const char *host = c.mem.cstr(s);
    c.ret(guestPtr(c, s, host, std::strrchr(host, c.args.i32())));
}

B32_THUNK(_strstr) {
    GuestAddr s = c.args.ptr();
    const char *host = c.mem.cstr(s);
    c.ret(guestPtr(c, s, host, std::strstr(host, c.mem.cstr(c.args.ptr()))));
}

B32_THUNK(_strdup) {
    const char *s = c.mem.cstr(c.args.ptr());
    size_t n = std::strlen(s) + 1;
    GuestAddr copy = c.heap.alloc(uint32_t(n));
    c.mem.copyIn(copy, s, n);
    c.ret(copy);
}

B32_THUNK(_memcpy) {
    GuestAddr dst = c.args.ptr();
    GuestAddr src = c.args.ptr();
    uint32_t size = c.args.u32();
    std::memcpy(hostPtr(c, dst), hostPtr(c, src), size);
    c.cpu.hostWrote(dst, size);
    c.ret(dst);
}

B32_THUNK(_memmove) {
    GuestAddr dst = c.args.ptr();
    GuestAddr src = c.args.ptr();
    uint32_t size = c.args.u32();
    std::memmove(hostPtr(c, dst), hostPtr(c, src), size);
    c.cpu.hostWrote(dst, size);
    c.ret(dst);
}

B32_THUNK(_memset) {
    GuestAddr dst = c.args.ptr();
    int value = c.args.i32();
    std::memset(hostPtr(c, dst), value, c.args.u32());
    c.ret(dst);
}

B32_THUNK(_bzero) {
    GuestAddr dst = c.args.ptr();
    std::memset(hostPtr(c, dst), 0, c.args.u32());
}

// errno_t memset_s(void *s, rsize_t smax, int c, rsize_t n)
B32_THUNK(_memset_s) {
    GuestAddr dst = c.args.ptr();
    uint32_t max = c.args.u32();
    int value = c.args.i32();
    uint32_t n = c.args.u32();
    if (dst) std::memset(hostPtr(c, dst), value, std::min(max, n));
    c.ret(n > max ? EOVERFLOW : 0);
}
B32_THUNK(___memcpy_chk) {
    GuestAddr dst = c.args.ptr(), src = c.args.ptr();
    uint32_t size = c.args.u32();
    std::memcpy(hostPtr(c, dst), hostPtr(c, src), size);
    c.cpu.hostWrote(dst, size);
    c.ret(dst);
}
B32_THUNK(___memset_chk) {
    GuestAddr dst = c.args.ptr();
    int value = c.args.i32();
    std::memset(hostPtr(c, dst), value, c.args.u32());
    c.ret(dst);
}
B32_THUNK(___strcat_chk) {
    GuestAddr dst = c.args.ptr();
    std::strcat(hostPtr(c, dst), c.mem.cstr(c.args.ptr()));
    c.ret(dst);
}
B32_THUNK(_strlcat) {
    char *dst = hostPtr(c, c.args.ptr());
    const char *src = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::strlcat(dst, src, c.args.u32())));
}
B32_THUNK(_strcasestr) {
    GuestAddr s = c.args.ptr();
    const char *find = c.mem.cstr(c.args.ptr());
    c.ret(guestPtr(c, s, hostPtr(c, s), ::strcasestr(hostPtr(c, s), find)));
}
// char *strtok_r(char *str, const char *sep, char **last): *last is a guest pointer.
// wchar_t *wcstok(wchar_t *, const wchar_t *separators, wchar_t **last): a wchar_t is 4 bytes in both.
B32_THUNK(_wcstok) {
    GuestAddr str = c.args.ptr(), separators = c.args.ptr(), last = c.args.ptr();
    GuestAddr at = str ? str : last ? c.mem.read<uint32_t>(last) : 0;
    if (!at || !last) return c.ret(0);
    auto isSeparator = [&](uint32_t ch) {
        for (GuestAddr s = separators; uint32_t one = c.mem.read<uint32_t>(s); s += 4)
            if (one == ch) return true;
        return false;
    };
    while (c.mem.read<uint32_t>(at) && isSeparator(c.mem.read<uint32_t>(at))) at += 4;
    if (!c.mem.read<uint32_t>(at)) return c.mem.write<uint32_t>(last, 0), c.ret(0);
    const GuestAddr token = at;
    while (c.mem.read<uint32_t>(at) && !isSeparator(c.mem.read<uint32_t>(at))) at += 4;
    if (c.mem.read<uint32_t>(at)) c.mem.write<uint32_t>(at, 0), at += 4;
    else at = 0;
    c.mem.write<uint32_t>(last, at);
    c.ret(token);
}
B32_THUNK(_strtok_r) {
    GuestAddr str = c.args.ptr();
    const char *sep = c.mem.cstr(c.args.ptr());
    GuestAddr last = c.args.ptr();
    GuestAddr p = str ? str : c.mem.read<uint32_t>(last);
    if (!p) {
        c.ret(0);
        return;
    }
    p += GuestAddr(std::strspn(hostPtr(c, p), sep));
    if (!*hostPtr(c, p)) {
        c.mem.write<uint32_t>(last, 0);
        c.ret(0);
        return;
    }
    GuestAddr token = p;
    p += GuestAddr(std::strcspn(hostPtr(c, p), sep));
    if (*hostPtr(c, p)) {
        *hostPtr(c, p) = '\0';
        c.mem.write<uint32_t>(last, p + 1);
    } else {
        c.mem.write<uint32_t>(last, 0);
    }
    c.ret(token);
}
B32_THUNK(_ldexpf) {
    float x = c.args.f32();
    c.retF32(std::ldexp(x, c.args.i32()));
}
B32_THUNK(_scalbnf) {
    float x = c.args.f32();
    c.retF32(std::scalbn(x, c.args.i32()));
}
B32_THUNK(_scalbn) {
    double x = c.args.f64();
    c.retF64(std::scalbn(x, c.args.i32()));
}

// The _FORTIFY_SOURCE forms carry the destination's size too.
B32_THUNK(___strlcpy_chk) {
    char *dst = hostPtr(c, c.args.ptr());
    const char *src = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::strlcpy(dst, src, c.args.u32())));
}
B32_THUNK(___strlcat_chk) {
    char *dst = hostPtr(c, c.args.ptr());
    const char *src = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::strlcat(dst, src, c.args.u32())));
}
B32_THUNK(_strlcpy) {
    char *dst = hostPtr(c, c.args.ptr());
    const char *src = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::strlcpy(dst, src, c.args.u32())));
}
B32_THUNK(_strpbrk) {
    GuestAddr s = c.args.ptr();
    const char *accept = c.mem.cstr(c.args.ptr());
    c.ret(guestPtr(c, s, hostPtr(c, s), std::strpbrk(hostPtr(c, s), accept)));
}
// char *strtok(char *str, const char *sep), with its position kept per thread
// in guest terms.
B32_THUNK(_strtok) {
    static thread_local GuestAddr next = 0;
    GuestAddr str = c.args.ptr();
    const char *sep = c.mem.cstr(c.args.ptr());
    GuestAddr p = str ? str : next;
    if (!p) {
        c.ret(0);
        return;
    }
    p += GuestAddr(std::strspn(hostPtr(c, p), sep));
    if (!*hostPtr(c, p)) {
        next = 0;
        c.ret(0);
        return;
    }
    GuestAddr token = p;
    p += GuestAddr(std::strcspn(hostPtr(c, p), sep));
    if (*hostPtr(c, p)) {
        *hostPtr(c, p) = '\0';
        next = p + 1;
    } else {
        next = 0;
    }
    c.ret(token);
}
B32_THUNK(_strerror_r) {
    int err = c.args.i32();
    char *buf = hostPtr(c, c.args.ptr());
    c.ret(uint32_t(::strerror_r(err, buf, c.args.u32())));
}
B32_THUNK(_perror) {
    GuestAddr s = c.args.ptr();
    std::perror(s ? c.mem.cstr(s) : nullptr);
}
B32_THUNK(_wcscpy) {
    GuestAddr dst = c.args.ptr();
    c.mem.writeWide(dst, c.mem.readWide(c.args.ptr()));
    c.ret(dst);
}
B32_THUNK(_wcscat) {
    GuestAddr dst = c.args.ptr();
    std::wstring text = c.mem.readWide(dst);
    c.mem.writeWide(dst, text + c.mem.readWide(c.args.ptr()));
    c.ret(dst);
}
B32_THUNK(_wcsncat) {
    GuestAddr dst = c.args.ptr();
    const std::wstring more = c.mem.readWide(c.args.ptr());
    c.mem.writeWide(dst, c.mem.readWide(dst) + more.substr(0, c.args.u32()));
    c.ret(dst);
}
B32_THUNK(_wcpcpy) {  // to the end of the copy
    GuestAddr dst = c.args.ptr();
    const std::wstring text = c.mem.readWide(c.args.ptr());
    c.mem.writeWide(dst, text);
    c.ret(dst + uint32_t(text.size()) * 4);
}
B32_THUNK(_wcsdup) {
    const std::wstring text = c.mem.readWide(c.args.ptr());
    const GuestAddr copy = c.heap.alloc(uint32_t(text.size() + 1) * 4);
    c.mem.writeWide(copy, text);
    c.ret(copy);
}
B32_THUNK(_wcsnlen) {
    const GuestAddr text = c.args.ptr();
    const uint32_t most = c.args.u32();
    uint32_t n = 0;
    while (n < most && c.mem.read<uint32_t>(text + n * 4)) n++;
    c.ret(n);
}
B32_THUNK(_wcswidth) {
    const std::wstring text = c.mem.readWide(c.args.ptr());
    c.ret(uint32_t(::wcswidth(text.c_str(), c.args.u32())));
}
B32_THUNK(_wcscmp) {
    std::wstring a = c.mem.readWide(c.args.ptr());
    std::wstring b = c.mem.readWide(c.args.ptr());
    c.ret(uint32_t(std::wcscmp(a.c_str(), b.c_str())));
}

B32_THUNK(_memcmp) {
    GuestAddr a = c.args.ptr();
    GuestAddr b = c.args.ptr();
    c.ret(uint32_t(std::memcmp(hostPtr(c, a), hostPtr(c, b), c.args.u32())));
}
// int bcmp(const void *, const void *, size_t): zero when the bytes match (Boxer's DOSBox, at a launch).
B32_THUNK(_bcmp) {
    GuestAddr a = c.args.ptr();
    GuestAddr b = c.args.ptr();
    c.ret(std::memcmp(hostPtr(c, a), hostPtr(c, b), c.args.u32()) ? 1 : 0);
}

// --- math.h (doubles travel in core register pairs on iOS armv7) -----------

// double_t randomx(double_t *x) (10.4u fp.h; double_t is double for i386's SSE): x becomes (7^5 * x) mod (2^31 - 1),
// and is returned (Super GHOST).
B32_THUNK(_randomx) {
    GuestAddr x = c.args.ptr();
    if (!x) return c.retF64(0);
    double next = std::fmod(16807.0 * c.mem.read<double>(x), 2147483647.0);
    c.mem.write<double>(x, next);
    c.retF64(next);
}
B32_THUNK(_sqrt) { c.retF64(std::sqrt(c.args.f64())); }
B32_THUNK(_sin) { c.retF64(std::sin(c.args.f64())); }
B32_THUNK(_cos) { c.retF64(std::cos(c.args.f64())); }
B32_THUNK(_sqrtf) { c.retF32(std::sqrt(c.args.f32())); }
B32_THUNK(_sinf) { c.retF32(std::sin(c.args.f32())); }
B32_THUNK(_cosf) { c.retF32(std::cos(c.args.f32())); }

// --- stack protector -------------------------------------------------------

B32_DATA(___stack_chk_guard, 4) { rt.mem().write<uint32_t>(addr, 0xB32C0DE5); }
B32_THUNK(___stack_chk_fail) { fatal("guest stack smashing detected (from 0x%08x)", c.cpu.returnAddress()); }

// --- dyld (iPhone OS 2-3 binaries call these from crt1) --------------------

// Initializers already ran before the entry point, so this does nothing.
B32_THUNK(__dyld_make_delayed_module_initializer_calls) {}
B32_THUNK(__dyld_mod_term_funcs) { c.ret(0); }

// crt1 asks for names like "__dyld_mod_term_funcs", which are symbol names.
B32_THUNK(__dyld_func_lookup) {
    std::string name = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    c.mem.write<uint32_t>(out, c.rt.thunks().stubFor(name));
    c.ret(1);
}

// void _dyld_lookup_and_bind(const char *symbol, void **address, NSModule *module): what the symbol binds to, as
// NSLookupAndBindSymbol (Steam's CEG stub gets getpid, ptrace, vm_allocate and NSLinkModule this way).
B32_THUNK(__dyld_lookup_and_bind) {
    std::string name = c.mem.cstr(c.args.ptr());
    GuestAddr address = c.args.ptr(), module = c.args.ptr();
    GuestAddr found = c.rt.lookUp(name, true);
    if (!found) log("_dyld_lookup_and_bind(%s): not found", name.c_str());
    if (address) c.mem.write<uint32_t>(address, found);
    if (module) c.mem.write<uint32_t>(module, 0);
}

B32_THUNK(__dyld_lazy_symbol_binding_entry_point) {
    fatal("lazy binding requested, but every symbol pointer is bound at load time (from 0x%08x; stack %08x %08x %08x %08x)",
          c.cpu.returnAddress(), c.args.u32(), c.args.u32(), c.args.u32(), c.args.u32());
}

// --- dlfcn: system libraries resolve into the thunk table --------------------

namespace {
constexpr GuestAddr kDlHandle = 0xD1000000;  // any non-null value; never dereferenced
// dlopen(NULL) is RTLD_DEFAULT on iOS, and Mono only looks a P/Invoke up in
// its table of registered symbols when the handle is exactly that.
constexpr GuestAddr kRtldDefault = 0xFFFFFFFE;
constexpr GuestAddr kSteamHandle = 0xD1000010;  // the host's steamclient.dylib (steam.mm)
// steamclient.dylib's path as the guest opened it, and the stand-ins dlsym gave for its functions: dladdr names
// that file for them, as Steam's later CEG bundle asks (it checks Valve's signature in the file dladdr names).
std::string steamClientPath;
std::map<GuestAddr, std::string> steamClientStubs;
}  // namespace
bool b32SteamOpen(const std::string &path, const std::string &programDir);

// Guest libraries get real handles (their index in the runtime's library
// list, so they're small numbers); anything else, a system library, gets
// kDlHandle, and dlsym on it searches every symbol the loader would bind
// except the app's own.
namespace {
thread_local GuestAddr dlErrorMessage = 0;
constexpr uint32_t kMaxLibraryHandle = 0x10000;
constexpr uint32_t kRtldNext = 0xFFFFFFFF;  // RTLD_NEXT, (void *)-1 (dlfcn.h)
}  // namespace

// dyld clears the last error at the start of dlopen and dlsym, so dlerror() after a dlsym that worked is NULL even
// when an earlier dlopen failed (wormed tries GMX_mod_stdmain.dylib, then mac_modules/..., then checks dlerror()).
B32_THUNK(_dlopen) {
    dlErrorMessage = 0;
    GuestAddr path = c.args.ptr();
    if (!path) {
        c.ret(kRtldDefault);
        return;
    }
    std::string name = c.mem.cstr(path);
    if (name.find("/../..") != std::string::npos) name = hfsName(name.c_str());  // from the folder the program was built for
#if defined(B32_GUEST_MAC) && defined(B32_GUEST_I386)
    // Steam's client library, which Steam ships for 64-bit only: the host's, called through steam.mm.
    if (name.size() >= 17 && name.compare(name.size() - 17, 17, "steamclient.dylib") == 0) {
        std::string program = c.rt.imageCount() ? c.rt.imageAt(0).path : "";
        bool opened = b32SteamOpen(name, program.substr(0, program.rfind('/')));
        if (opened) steamClientPath = name;
        if (!opened) dlErrorMessage = c.rt.internString("dlopen(" + name + "): image not found");
        c.ret(opened ? kSteamHandle : 0);
        return;
    }
#endif
    if (uint32_t handle = c.rt.openGuestFramework(name, c.cpu)) {
        c.ret(handle);
        return;
    }
    if (name.rfind("/System/", 0) == 0 || name.rfind("/usr/lib/", 0) == 0) {
        log("dlopen(%s)", name.c_str());
        // A framework's Objective-C classes are there once the host has it too. Switch, a Mono program, opens WebKit so and makes a subclass
        // of WebView, which was one of NSObject while there was no WebView.
        if (name.rfind("/System/Library/Frameworks/", 0) == 0) Runtime::openHostFramework(name);
        c.ret(kDlHandle);
        return;
    }
    // The program's executable is the running program. It was loaded a second time, over the first, and LiveCode 8 found its library
    // tables empty (Menagerie b3).
    if (c.rt.imageCount()) {
        char asked[PATH_MAX], program[PATH_MAX];
        if (::realpath(name.c_str(), asked) && ::realpath(c.rt.imageAt(0).path.c_str(), program) && !std::strcmp(asked, program)) {
            log("dlopen(%s): the program itself", name.c_str());
            return c.ret(kRtldDefault);
        }
    }
    uint32_t handle = c.rt.openLibrary(name, c.cpu);
    // A system library named without its folder (Mono's DllImport("libc.dylib"): The Missing Ink) is the host's, as
    // one named by its path is, if the host has it.
    if (!handle && name.find('/') == std::string::npos) {
        void *host = ::dlopen(name.c_str(), RTLD_LAZY | RTLD_NOLOAD);
        if (!host) host = ::dlopen(("/usr/lib/" + name).c_str(), RTLD_LAZY);
        if (host) {
            log("dlopen(%s): the host's", name.c_str());
            c.ret(kDlHandle);
            return;
        }
    }
    log("dlopen(%s) -> %s", name.c_str(), handle ? "guest library" : "not found");
    if (!handle) dlErrorMessage = c.rt.internString("dlopen(" + name + "): image not found");
    c.ret(handle);
}

B32_THUNK(_dlsym) {
    dlErrorMessage = 0;
    uint32_t handle = c.args.u32();
    std::string name = std::string("_") + c.mem.cstr(c.args.ptr());
    if (handle == kSteamHandle) {
        // steamclient.dylib's functions the bridge has (steam.mm), under their names with a prefix, so they
        // never stand in for a guest library's own CreateInterface (Source games have one).
        GuestAddr stub = ThunkRegistry::find("_b32steam" + name) ? c.rt.thunks().stubFor("_b32steam" + name) : 0;
        log("dlsym(steamclient, %s) -> 0x%08x", name.c_str(), stub);
        if (stub) steamClientStubs[stub] = name;
        if (!stub) dlErrorMessage = c.rt.internString("dlsym: symbol not found: " + name);
        c.ret(stub);
        return;
    }
    GuestAddr addr = handle && handle < kMaxLibraryHandle ? c.rt.librarySymbol(handle, name)
                   : handle == kRtldNext ? c.rt.lookUpNext(c.cpu.returnAddress(), name)
                                                          : c.rt.lookUp(name, handle != kDlHandle);
    log("dlsym(%s) -> 0x%08x", name.c_str(), addr);
    if (!addr) dlErrorMessage = c.rt.internString("dlsym: symbol not found: " + name);
    c.ret(addr);
}

B32_THUNK(_dlclose) { c.ret(0); }

// libobjc's id objc_unsafeClaimAutoreleasedReturnValue(id): ARC's way of
// taking an autoreleased return value without retaining it, which here is
// the value itself.
B32_THUNK(_objc_unsafeClaimAutoreleasedReturnValue) { c.ret(c.args.ptr()); }

// int dladdr(const void *addr, Dl_info *info): answers for the app's own
// image, which is what games ask about (to find their bundle), and the guest
// libraries. Guest Dl_info is { dli_fname, dli_fbase, dli_sname, dli_saddr }.
B32_THUNK(_dladdr) {
    GuestAddr addr = c.args.ptr(), info = c.args.ptr();
    if (auto it = steamClientStubs.find(addr); info && it != steamClientStubs.end()) {
        c.mem.write<uint32_t>(info, c.rt.internString(steamClientPath));
        c.mem.write<uint32_t>(info + 4, addr & ~0xfffu);
        c.mem.write<uint32_t>(info + 8, c.rt.internString(it->second.substr(1)));
        c.mem.write<uint32_t>(info + 12, addr);
        log("dladdr(0x%08x): %s in the host's %s", addr, it->second.c_str(), steamClientPath.c_str());
        c.ret(1);
        return;
    }
    for (size_t i = 0; info && i < c.rt.imageCount(); i++) {
        const Image &image = c.rt.imageAt(i);
        if (addr < image.base || addr >= image.end) continue;
        c.mem.write<uint32_t>(info, c.rt.internString(image.path));
        c.mem.write<uint32_t>(info + 4, image.base);
        c.mem.write<uint32_t>(info + 8, 0);
        c.mem.write<uint32_t>(info + 12, 0);
        c.ret(1);
        return;
    }
    c.ret(0);
}
B32_THUNK(_dlerror) {
    c.ret(dlErrorMessage);
    dlErrorMessage = 0;
}

// --- stdio streams ------------------------------------------------------------
// A guest FILE * is a zeroed guest block (sizeof(FILE) on 32-bit iOS) that
// stands for a host FILE *. Paths need no translation: the guest builds them
// from host NSBundle and NSSearchPath results.

namespace {
constexpr uint32_t kGuestFileSize = 88;
std::mutex filesLock;
std::unordered_map<GuestAddr, FILE *> files;

GuestAddr wrapFile(Call &c, FILE *host) {
    if (!host) return 0;
    GuestAddr f = c.heap.calloc(1, kGuestFileSize);
    std::lock_guard guard(filesLock);
    files[f] = host;
    return f;
}

FILE *hostFile(Call &c, GuestAddr f) {
    std::lock_guard guard(filesLock);
    auto it = files.find(f);
    if (it == files.end()) fatal("0x%08x is not an open FILE (from 0x%08x)", f, c.cpu.returnAddress());
    return it->second;
}

void standardStream(Runtime &rt, GuestAddr variable, FILE *host) {
    GuestAddr f = rt.heap().calloc(1, kGuestFileSize);
    {
        std::lock_guard guard(filesLock);
        files[f] = host;
    }
    rt.mem().write<uint32_t>(variable, f);
}
}  // namespace

#if defined(B32_GUEST_MAC)
// Mac OS X 10.4 and earlier headers make stdin, stdout and stderr the three
// FILEs of an array, __sF, which the guest takes the addresses of.
B32_DATA(___sF, 3 * kGuestFileSize) {
    std::lock_guard guard(filesLock);
    files[addr] = stdin;
    files[addr + kGuestFileSize] = stdout;
    files[addr + 2 * kGuestFileSize] = stderr;
}
#endif
B32_DATA(___stdinp, 4) { standardStream(rt, addr, stdin); }
B32_DATA(___stdoutp, 4) { standardStream(rt, addr, stdout); }
B32_DATA(___stderrp, 4) { standardStream(rt, addr, stderr); }

B32_THUNK(_fopen) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    const char *path = hostName.c_str();
    const char *mode = c.mem.cstr(c.args.ptr());
    FILE *f = std::fopen(path, mode);
    // The guest reads errno after a failed fopen: c-ares (linked into Plobb!'s libcurl) takes ENOENT for
    // /etc/nsswitch.conf as "no such file" and anything else as an error that fails ares_init, and with it
    // curl_easy_init.
    if (!f) {
        int error = errno;
        log("fopen(%s, %s) failed: %s", path, mode, std::strerror(error));
        setGuestErrno(c, error);
    }
    if (getenv("B32_TRACE_FILES")) log("fopen(%s, %s) = %p", path, mode, (void *)f);
    c.ret(wrapFile(c, f));
}

// Closing a FILE twice (RSDKv4 does) is an error, not a crash.
B32_THUNK(_fclose) {
    GuestAddr f = c.args.ptr();
    FILE *host = nullptr;
    {
        std::lock_guard guard(filesLock);
        auto it = files.find(f);
        if (it != files.end()) {
            host = it->second;
            files.erase(it);
        }
    }
    if (!host) {
        log("fclose(0x%08x): not an open FILE (from 0x%08x)", f, c.cpu.returnAddress());
        setGuestErrno(c, EBADF);
        c.ret(uint32_t(EOF));
        return;
    }
    c.heap.free(f);
    c.ret(uint32_t(std::fclose(host)));
}

// size_t fread(void *ptr, size_t size, size_t nitems, FILE *stream)
B32_THUNK(_fread) {
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32(), count = c.args.u32();
    FILE *f = hostFile(c, c.args.ptr());
    const bool failedBefore = std::ferror(f);
    errno = 0;
    size_t got = std::fread(c.mem.ptr<void>(buf), size, count, f);
    if (got < count && !failedBefore && std::ferror(f)) {
        static int said = 0;
        if (said++ < 10) log("fread of %u x %u to 0x%08x failed after %zu: %s", size, count, buf, got, std::strerror(errno));
    }
    c.ret(uint32_t(got));
}

B32_THUNK(_fwrite) {
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32(), count = c.args.u32();
    c.ret(uint32_t(std::fwrite(c.mem.ptr<void>(buf), size, count, hostFile(c, c.args.ptr()))));
}

// int fseek(FILE *stream, long offset, int whence)
B32_THUNK(_fseek) {
    FILE *f = hostFile(c, c.args.ptr());
    long offset = c.args.i32();
    c.ret(uint32_t(std::fseek(f, offset, c.args.i32())));
}

B32_THUNK(_ftell) { c.ret(uint32_t(std::ftell(hostFile(c, c.args.ptr())))); }
// int fgetpos(FILE *, fpos_t *) and fsetpos: an i386 fpos_t is the 64-bit offset itself.
B32_THUNK(_fgetpos) {
    FILE *f = hostFile(c, c.args.ptr());
    GuestAddr pos = c.args.ptr();
    off_t at = ftello(f);
    if (at < 0) {
        c.ret(uint32_t(-1));
        return;
    }
    c.mem.write<int64_t>(pos, at);
    c.ret(0);
}
B32_THUNK(_fsetpos) {
    FILE *f = hostFile(c, c.args.ptr());
    GuestAddr pos = c.args.ptr();
    c.ret(uint32_t(fseeko(f, c.mem.read<int64_t>(pos), SEEK_SET)));
}

// int fseeko(FILE *, off_t, int) and off_t ftello(FILE *): off_t is 64-bit,
// for files past 2 GB (and engines that read big data packs with them).
B32_THUNK(_fseeko) {
    FILE *f = hostFile(c, c.args.ptr());
    off_t offset = off_t(c.args.u64());
    c.ret(uint32_t(::fseeko(f, offset, c.args.i32())));
}
B32_THUNK(_ftello) { c.ret64(uint64_t(::ftello(hostFile(c, c.args.ptr())))); }
B32_THUNK(_rewind) { std::rewind(hostFile(c, c.args.ptr())); }
B32_THUNK(_feof) { c.ret(uint32_t(std::feof(hostFile(c, c.args.ptr())))); }
B32_THUNK(_ferror) { c.ret(uint32_t(std::ferror(hostFile(c, c.args.ptr())))); }
B32_THUNK(_clearerr) { std::clearerr(hostFile(c, c.args.ptr())); }
B32_THUNK(_fflush) {
    GuestAddr f = c.args.ptr();
    c.ret(uint32_t(std::fflush(f ? hostFile(c, f) : nullptr)));
}
B32_THUNK(_fgetc) { c.ret(uint32_t(std::fgetc(hostFile(c, c.args.ptr())))); }
B32_THUNK(_getc) { c.ret(uint32_t(std::fgetc(hostFile(c, c.args.ptr())))); }

B32_THUNK(_fputc) {
    int ch = c.args.i32();
    c.ret(uint32_t(std::fputc(ch, hostFile(c, c.args.ptr()))));
}

B32_THUNK(_fputs) {
    const char *s = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(std::fputs(s, hostFile(c, c.args.ptr()))));
}

// int fputws(const wchar_t *, FILE *): the stream stays byte-oriented, in UTF-8.
B32_THUNK(_fputws) {
    GuestAddr p = c.args.ptr();
    std::string text;
    for (;; p += 4) {
        uint32_t ch = c.mem.read<uint32_t>(p);
        if (!ch) break;
        if (ch < 0x80) {
            text.push_back(char(ch));
        } else if (ch < 0x800) {
            text.push_back(char(0xC0 | ch >> 6));
            text.push_back(char(0x80 | (ch & 63)));
        } else if (ch < 0x10000) {
            text.push_back(char(0xE0 | ch >> 12));
            text.push_back(char(0x80 | (ch >> 6 & 63)));
            text.push_back(char(0x80 | (ch & 63)));
        } else {
            text.push_back(char(0xF0 | ch >> 18));
            text.push_back(char(0x80 | (ch >> 12 & 63)));
            text.push_back(char(0x80 | (ch >> 6 & 63)));
            text.push_back(char(0x80 | (ch & 63)));
        }
    }
    c.ret(uint32_t(std::fputs(text.c_str(), hostFile(c, c.args.ptr()))));
}

// char *fgets(char *str, int size, FILE *stream)
B32_THUNK(_fgets) {
    GuestAddr buf = c.args.ptr();
    int size = c.args.i32();
    char *r = std::fgets(c.mem.ptr<char>(buf), size, hostFile(c, c.args.ptr()));
    c.ret(r ? buf : 0);
}

// wchar_t *fgetws(wchar_t *ws, int n, FILE *)
B32_THUNK(_fgetws) {
    GuestAddr buf = c.args.ptr();
    int size = c.args.i32();
    FILE *f = hostFile(c, c.args.ptr());
    if (size <= 0) return c.ret(0);
    std::vector<wchar_t> line(size_t(size), L'\0');
    if (!std::fgetws(line.data(), size, f)) return c.ret(0);
    c.mem.writeWide(buf, std::wstring(line.data()));
    c.ret(buf);
}

B32_THUNK(_putc) {
    int ch = c.args.i32();
    c.ret(uint32_t(std::fputc(ch, hostFile(c, c.args.ptr()))));
}
// void setbuffer(FILE *, char *buf, int size) and setlinebuf(FILE *): the host stream keeps its own buffer.
B32_THUNK(_setbuffer) {}
B32_THUNK(_setlinebuf) { c.ret(0); }

// int __swbuf(int c, FILE *) and int __srget(FILE *): where the putc and getc macros go when the
// guest FILE's buffer counts (_w at 8, _r at 4) run out, which, as they stay zero, is every time.
B32_THUNK(___swbuf) {
    int ch = c.args.i32();
    GuestAddr f = c.args.ptr();
    c.mem.write<int32_t>(f + 8, 0);
    c.ret(uint32_t(std::fputc(ch, hostFile(c, f))));
}
B32_THUNK(___srget) {
    GuestAddr f = c.args.ptr();
    c.mem.write<int32_t>(f + 4, 0);
    c.ret(uint32_t(std::fgetc(hostFile(c, f))));
}
B32_THUNK(_ungetc) {
    int ch = c.args.i32();
    c.ret(uint32_t(std::ungetc(ch, hostFile(c, c.args.ptr()))));
}
// FILE *freopen(const char *path, const char *mode, FILE *): the guest handle stays the same.
B32_THUNK(_freopen) {
    GuestAddr path = c.args.ptr();
    const char *mode = c.mem.cstr(c.args.ptr());
    GuestAddr f = c.args.ptr();
    FILE *host = ::freopen(path ? c.mem.cstr(path) : nullptr, mode, hostFile(c, f));
    if (!host) {
        c.ret(0);
        return;
    }
    {
        std::lock_guard guard(filesLock);
        files[f] = host;
    }
    c.ret(f);
}
B32_THUNK(_fileno) { c.ret(uint32_t(::fileno(hostFile(c, c.args.ptr())))); }
// int fwide(FILE *, int mode): the host stream's orientation, set as asked if it has none yet.
B32_THUNK(_fwide) {
    FILE *f = hostFile(c, c.args.ptr());
    c.ret(uint32_t(::fwide(f, c.args.i32())));
}
// FILE *popen(const char *command, const char *mode) and int pclose(FILE *): the host's shell runs
// the command, and Bridge32 the program it starts if that's a guest's (Xcode 3 asks its gcc this
// way what it predefines).
B32_THUNK(_popen) {
    const char *command = c.mem.cstr(c.args.ptr());
    const char *mode = c.mem.cstr(c.args.ptr());
#if defined(B32_GUEST_MAC)
    std::string run = hostShellCommand(command);
#else
    std::string run = command;
#endif
    FILE *f = ::popen(run.c_str(), mode);
    if (!f) setGuestErrno(c, errno);
    c.ret(wrapFile(c, f));
}
B32_THUNK(_pclose) {
    GuestAddr f = c.args.ptr();
    FILE *host = nullptr;
    {
        std::lock_guard guard(filesLock);
        auto it = files.find(f);
        if (it != files.end()) {
            host = it->second;
            files.erase(it);
        }
    }
    if (!host) {
        setGuestErrno(c, EBADF);
        return c.ret(uint32_t(-1));
    }
    c.heap.free(f);
    retErrno(c, ::pclose(host));
}

// FILE *tmpfile(void): the host's (an unlinked file in its temporary folder), wrapped as any other FILE.
B32_THUNK(_tmpfile) { c.ret(wrapFile(c, ::tmpfile())); }
B32_THUNK(_fdopen) {
    int fd = c.args.i32();
    c.ret(wrapFile(c, ::fdopen(fd, c.mem.cstr(c.args.ptr()))));
}
// int setvbuf(FILE *, char *buf, int mode, size_t size): the buffer is guest
// memory, which never moves.
// void setbuf(FILE *, char *buf): a BUFSIZ buffer, or none.
B32_THUNK(_setbuf) {
    FILE *f = hostFile(c, c.args.ptr());
    GuestAddr buf = c.args.ptr();
    std::setvbuf(f, buf ? c.mem.ptr<char>(buf) : nullptr, buf ? _IOFBF : _IONBF, BUFSIZ);
}

// int fscanf(FILE *, const char *format, ...): scans what follows in the
// file, then leaves it positioned just after what the scan used. A scan that
// reached the end of the file (it used all there was, or found only white
// space before it) leaves the file at its end with its end-of-file flag set,
// as the C library's does: the seek back clears that flag, and a program that
// reads until feof() would go round for ever (Clandestiny's "%s %d" list).
B32_THUNK(_fscanf) {
    FILE *f = hostFile(c, c.args.ptr());
    const char *format = c.mem.cstr(c.args.ptr());
    long start = std::ftell(f);
    char chunk[4096];
    size_t got = std::fread(chunk, 1, sizeof chunk - 1, f);
    chunk[got] = '\0';
    if (got == 0) {
        c.ret(uint32_t(-1));  // EOF
        return;
    }
    bool atEnd = got < sizeof chunk - 1 && std::feof(f);
    size_t used = 0;
    int result = scanGuest(c, c.args, chunk, format, &used);
    size_t rest = used;
    while (rest < got && std::isspace(static_cast<unsigned char>(chunk[rest]))) rest++;
    if (atEnd && (used >= got || (result <= 0 && rest >= got))) {
        std::fseek(f, start + long(got), SEEK_SET);
        std::fgetc(f);  // sets the end-of-file flag
        if (result == 0 && rest >= got) result = -1;  // nothing converted before the end: EOF
    } else {
        std::fseek(f, start + long(used), SEEK_SET);
    }
    c.ret(uint32_t(result));
}

B32_THUNK(_setvbuf) {
    FILE *f = hostFile(c, c.args.ptr());
    char *buf = hostPtr(c, c.args.ptr());
    int mode = c.args.i32();
    c.ret(uint32_t(std::setvbuf(f, buf, mode, c.args.u32())));
}
// Wide characters are 4 bytes in both ABIs.
B32_THUNK(_getwc) { c.ret(uint32_t(std::getwc(hostFile(c, c.args.ptr())))); }
B32_THUNK(_putwc) {
    wchar_t ch = wchar_t(c.args.u32());
    c.ret(uint32_t(std::putwc(ch, hostFile(c, c.args.ptr()))));
}
// wint_t fputwc(wchar_t, FILE *): as putwc (Gridlock).
B32_THUNK(_fputwc) {
    wchar_t ch = wchar_t(c.args.u32());
    c.ret(uint32_t(std::fputwc(ch, hostFile(c, c.args.ptr()))));
}
// int fwprintf(FILE *, const wchar_t *format, ...), vfwprintf(FILE *, const wchar_t *, va_list), wprintf and
// vwprintf: formatted as printf in UTF-8 (the format's wide characters encoded first) and written as bytes; the
// count is the characters written (Gridlock).
namespace {
std::string utf8OfWide(Call &c, GuestAddr p) {
    std::string out;
    for (; p; p += 4) {
        uint32_t ch = c.mem.read<uint32_t>(p);
        if (!ch) break;
        if (ch < 0x80) out += char(ch);
        else if (ch < 0x800) out += char(0xC0 | ch >> 6), out += char(0x80 | (ch & 0x3F));
        else if (ch < 0x10000) out += char(0xE0 | ch >> 12), out += char(0x80 | (ch >> 6 & 0x3F)), out += char(0x80 | (ch & 0x3F));
        else out += char(0xF0 | ch >> 18), out += char(0x80 | (ch >> 12 & 0x3F)), out += char(0x80 | (ch >> 6 & 0x3F)), out += char(0x80 | (ch & 0x3F));
    }
    return out;
}
void wideWrite(Call &c, FILE *f, GuestAddr format, Args &args) {
    std::string s = formatGuest(c, utf8OfWide(c, format).c_str(), args);
    if (std::fwrite(s.data(), 1, s.size(), f) != s.size()) return c.ret(uint32_t(-1));
    uint32_t characters = 0;
    for (unsigned char ch : s) characters += (ch & 0xC0) != 0x80;
    c.ret(characters);
}
}  // namespace
B32_THUNK(_fwprintf) {
    FILE *f = hostFile(c, c.args.ptr());
    GuestAddr format = c.args.ptr();
    wideWrite(c, f, format, c.args);
}
B32_THUNK(_vfwprintf) {
    FILE *f = hostFile(c, c.args.ptr());
    GuestAddr format = c.args.ptr();
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    wideWrite(c, f, format, va);
}
B32_THUNK(_wprintf) {
    GuestAddr format = c.args.ptr();
    wideWrite(c, stdout, format, c.args);
}
B32_THUNK(_vwprintf) {
    GuestAddr format = c.args.ptr();
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    wideWrite(c, stdout, format, va);
}
B32_THUNK(_ungetwc) {
    wint_t ch = c.args.u32();
    c.ret(uint32_t(std::ungetwc(ch, hostFile(c, c.args.ptr()))));
}

B32_THUNK(_fprintf) {
    FILE *f = hostFile(c, c.args.ptr());
    std::string s = formatGuest(c, c.mem.cstr(c.args.ptr()), c.args);
    c.ret(uint32_t(std::fwrite(s.data(), 1, s.size(), f)));
}

// int vfprintf(FILE *, const char *, va_list)
B32_THUNK(_vfprintf) {
    FILE *f = hostFile(c, c.args.ptr());
    const char *format = c.mem.cstr(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    std::string s = formatGuest(c, format, va);
    c.ret(uint32_t(std::fwrite(s.data(), 1, s.size(), f)));
}

// --- misc used by games ---------------------------------------------------------

B32_THUNK(_strcat) {
    GuestAddr dst = c.args.ptr();
    std::strcat(hostPtr(c, dst), c.mem.cstr(c.args.ptr()));
    c.ret(dst);
}

// rand's sequence is the program's alone, by Mac OS X's algorithm. With the host's rand, a call from the Mac's own code
// in this process moved the sequence on: The Treasures of Mystery Island 2 uses its first rand() as an index, always
// 16807 on a Mac, and crashed when it was the second value.
namespace {
std::atomic<uint32_t> randState{1};
uint32_t nextRand(uint32_t state) {
    if (!state) state = 123459876;
    int64_t x = int64_t(16807) * (state % 127773) - int64_t(2836) * (state / 127773);
    return uint32_t(x < 0 ? x + 0x7fffffff : x);
}
}  // namespace
B32_THUNK(_srand) { randState = c.args.u32(); }
B32_THUNK(_rand) {
    uint32_t state = randState, next = nextRand(state);
    while (!randState.compare_exchange_weak(state, next)) next = nextRand(state);
    c.ret(next & 0x7fffffff);
}
// int rand_r(unsigned *seed): the seed is the caller's, read and written back (libxml2's dictionary, Number Pyramid).
B32_THUNK(_rand_r) {
    GuestAddr seed = c.args.ptr();
    unsigned value = seed ? c.mem.read<uint32_t>(seed) : 0;
    int result = ::rand_r(&value);
    if (seed) c.mem.write<uint32_t>(seed, value);
    c.ret(uint32_t(result));
}
// void sranddev(void): a seed for rand from the random device (Spec Ops: The Line).
B32_THUNK(_sranddev) { randState = arc4random(); }
B32_THUNK(_atan2f) {
    float y = c.args.f32();
    c.retF32(std::atan2(y, c.args.f32()));
}

// int gettimeofday(struct timeval *tp, void *tzp): 32-bit time_t and suseconds_t.
// int clock_gettime(clockid_t clock, struct timespec *tp): the guest's timespec is two 32-bit words.
B32_THUNK(_clock_gettime) {
    clockid_t clock = clockid_t(c.args.i32());
    GuestAddr tp = c.args.ptr();
    struct timespec now{};
    int result = ::clock_gettime(clock, &now);
    if (result == 0 && tp) {
        c.mem.write<int32_t>(tp, int32_t(now.tv_sec));
        c.mem.write<int32_t>(tp + 4, int32_t(now.tv_nsec));
    }
    c.ret(uint32_t(result));
}
// int ftime(struct timeb *): { time_t time; unsigned short millitm; short timezone, dstflag; }
B32_THUNK(_ftime) {
    struct timeval now;
    ::gettimeofday(&now, nullptr);
    struct tm local;
    ::localtime_r(&now.tv_sec, &local);
    if (GuestAddr out = c.args.ptr()) {
        c.mem.write<uint32_t>(out, uint32_t(now.tv_sec));
        c.mem.write<uint16_t>(out + 4, uint16_t(now.tv_usec / 1000));
        c.mem.write<int16_t>(out + 6, int16_t(-local.tm_gmtoff / 60 + (local.tm_isdst > 0 ? 60 : 0)));
        c.mem.write<int16_t>(out + 8, int16_t(local.tm_isdst > 0));
    }
    c.ret(0);
}
B32_THUNK(_gettimeofday) {
    GuestAddr tv = c.args.ptr();
    struct timeval now;
    ::gettimeofday(&now, nullptr);
    if (tv) {
        c.mem.write<int32_t>(tv, int32_t(now.tv_sec));
        c.mem.write<int32_t>(tv + 4, int32_t(now.tv_usec));
    }
    c.ret(0);
}

// --- stdio odds and ends --------------------------------------------------------------------------

// ssize_t getline(char **linep, size_t *capp, FILE *): the line buffer is
// guest memory, grown with the guest heap.
B32_THUNK(_getline) {
    GuestAddr linep = c.args.ptr(), capp = c.args.ptr();
    FILE *f = hostFile(c, c.args.ptr());
    std::string line;
    int ch;
    while ((ch = std::fgetc(f)) != EOF) {
        line += char(ch);
        if (ch == '\n') break;
    }
    if (line.empty()) {
        c.ret(uint32_t(-1));
        return;
    }
    GuestAddr buf = c.mem.read<uint32_t>(linep);
    uint32_t cap = c.mem.read<uint32_t>(capp);
    if (!buf || cap < line.size() + 1) {
        if (buf) c.heap.free(buf);
        cap = uint32_t(line.size() + 1);
        buf = c.heap.alloc(cap);
        c.mem.write<uint32_t>(linep, buf);
        c.mem.write<uint32_t>(capp, cap);
    }
    c.mem.copyIn(buf, line.c_str(), line.size() + 1);
    c.ret(uint32_t(line.size()));
}
B32_THUNK(_flockfile) { ::flockfile(hostFile(c, c.args.ptr())); }
B32_THUNK(_funlockfile) { ::funlockfile(hostFile(c, c.args.ptr())); }

// int vasprintf(char **ret, const char *format, va_list)
B32_THUNK(_vasprintf) {
    GuestAddr out = c.args.ptr();
    const char *format = c.mem.cstr(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    std::string s = formatGuest(c, format, va);
    GuestAddr str = c.heap.alloc(uint32_t(s.size() + 1));
    c.mem.copyIn(str, s.c_str(), s.size() + 1);
    c.mem.write<uint32_t>(out, str);
    c.ret(uint32_t(s.size()));
}

// --- atomics the compiler calls out to --------------------------------------------------------------

// int64_t OSAtomicAdd64(int64_t amount, volatile int64_t *value)
B32_THUNK(_OSAtomicAdd64) {
    uint64_t amount = c.args.u64();
    c.ret64(c.mem.atomicUpdate<uint64_t>(c.args.ptr(), [&](uint64_t v) { return v + amount; }) + amount);
}
// void __atomic_load(size_t size, void *src, void *dst, int order) and
// __atomic_store(size_t size, void *dst, void *src, int order): for sizes
// without lock-free instructions; a lock makes them atomic with each other.
namespace {
std::mutex atomicLock;
}
B32_THUNK(___atomic_load) {
    uint32_t size = c.args.u32();
    void *src = c.mem.ptr<void>(c.args.ptr()), *dst = c.mem.ptr<void>(c.args.ptr());
    std::lock_guard guard(atomicLock);
    std::memcpy(dst, src, size);
}
B32_THUNK(___atomic_store) {
    uint32_t size = c.args.u32();
    void *dst = c.mem.ptr<void>(c.args.ptr()), *src = c.mem.ptr<void>(c.args.ptr());
    std::lock_guard guard(atomicLock);
    std::memcpy(dst, src, size);
}

// --- more math ------------------------------------------------------------------------------------

B32_THUNK(___fpclassifyd) { c.ret(uint32_t(std::fpclassify(c.args.f64()))); }
B32_THUNK(___fpclassify) { c.ret(uint32_t(std::fpclassify(c.args.longDouble()))); }
B32_THUNK(___fpclassifyf) { c.ret(uint32_t(std::fpclassify(c.args.f32()))); }
B32_THUNK(_remainderf) {
    float x = c.args.f32();
    c.retF32(std::remainder(x, c.args.f32()));
}
B32_THUNK(_fmaf) {
    float x = c.args.f32(), y = c.args.f32();
    c.retF32(std::fma(x, y, c.args.f32()));
}
B32_THUNK(_nextafter) {
    double x = c.args.f64();
    c.retF64(std::nextafter(x, c.args.f64()));
}
B32_THUNK(_fmodl) {
    double x = c.args.longDouble();
    c.retF64(std::fmod(x, c.args.longDouble()));
}
