// Locales, collation, number parsing and wide characters: what GCC's
// libstdc++ needs from libSystem for its "generic" locale model, and the
// xlocale (*_l) functions LLVM's libc++ calls instead. The guest always runs
// in the C locale but for setlocale's LC_CTYPE: newlocale hands out a token, and every *_l function runs
// as its plain counterpart. wchar_t, wint_t and mbstate_t (128 bytes)
// have the same layout in both ABIs, so their buffers pass straight through.

#include "Format.h"
#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"

#include <algorithm>
#include <atomic>
#include <clocale>
#include <fnmatch.h>
#include <memory>
#include <mutex>
#include <regex.h>
#include <unordered_map>
#include <cstdlib>
#include <cstring>
#include <cwchar>
#include <ctype.h>
#include <wctype.h>
#include <runetype.h>
#include <xlocale.h>
#include <string>

using namespace b32;

namespace {
char *hostPtr(Call &c, GuestAddr p) { return p ? c.mem.ptr<char>(p) : nullptr; }
#if defined(B32_GUEST_BIG_ENDIAN)
// A big-endian guest's wide strings can't be read in place by the host's wcs
// functions, and converting each of the thunks below is work no PowerPC app has
// asked for yet: they stop the guest, saying why, rather than misread it.
[[noreturn]] wchar_t *hostWide(Call &c, GuestAddr) {
    fatal("%s was called (from 0x%08x); the wide-character libc functions aren't converted for big-endian guests yet", c.name,
          c.cpu.returnAddress());
}
#else
wchar_t *hostWide(Call &c, GuestAddr p) { return p ? c.mem.ptr<wchar_t>(p) : nullptr; }
#endif
GuestAddr guestWide(GuestAddr base, const wchar_t *hostBase, const wchar_t *result) {
    return result ? GuestAddr(base + (result - hostBase) * sizeof(wchar_t)) : 0;
}

// Writes *endptr for the strto* family.
void setEnd(Call &c, GuestAddr endptr, GuestAddr str, const char *hostStr, const char *hostEnd) {
    if (endptr) c.mem.write<uint32_t>(endptr, str + GuestAddr(hostEnd - hostStr));
}
}  // namespace

// --- locale ---------------------------------------------------------------------------

// The C locale has one-byte multibyte characters.
namespace {
GuestAddr mbCurMax = 0;
std::mutex localeLock;
std::string categoryNames[6] = {"C", "C", "C", "C", "C", "C"};  // LC_COLLATE (1) to LC_MESSAGES (6)
std::atomic<locale_t> guestCtype{nullptr};                      // null for "C"

bool isC(const std::string &name) { return name.empty() || name == "C" || name == "POSIX"; }
}  // namespace
namespace b32 {
GuestCtype::GuestCtype() {
    if (locale_t chosen = guestCtype.load(std::memory_order_acquire)) before_ = ::uselocale(chosen);
}
GuestCtype::~GuestCtype() {
    if (before_) ::uselocale(static_cast<locale_t>(before_));
}
}  // namespace b32
B32_DATA(___mb_cur_max, 4) { rt.mem().write<int32_t>(mbCurMax = addr, 1); }
B32_THUNK(____mb_cur_max) { c.ret(mbCurMax ? c.mem.read<uint32_t>(mbCurMax) : 1); }

// char *setlocale(int category, const char *locale): the locales this Mac has. LC_CTYPE's encoding goes for the multibyte
// conversions (3D Converter turns its plug-ins' names into bytes under en_US.UTF-8, and with that refused it opened files
// with no name). The other categories have the name only: numbers, dates and sorting stay as in "C". "" is "C", as an
// application from the Finder has no LANG. The name for LC_ALL is the six names with slashes where they differ, and is
// taken so too.
B32_THUNK(_setlocale) {
    const int category = c.args.i32();
    GuestAddr name = c.args.ptr();
    if (category < 0 || category > 6) return c.ret(0);
    std::lock_guard guard(localeLock);
    if (name) {
        const std::string requested = c.mem.cstr(name);
        std::string names[6];
        if (category == 0 && requested.find('/') != std::string::npos) {
            size_t at = 0;
            for (std::string &one : names) {
                size_t end = requested.find('/', at);
                one = requested.substr(std::min(at, requested.size()), end == std::string::npos ? end : end - at);
                at = end == std::string::npos ? requested.size() : end + 1;
            }
        } else {
            for (std::string &one : names) one = requested;
        }
        locale_t ctype = nullptr;
        for (int i = 0; i < 6; i++) {
            if (category && i != category - 1) continue;
            if (isC(names[i])) {
                names[i] = "C";
                continue;
            }
            locale_t found = ::newlocale(LC_ALL_MASK, names[i].c_str(), nullptr);
            if (!found) return c.ret(0);
            if (i == LC_CTYPE - 1) ctype = found;  // kept: another thread may be in a conversion with the one before
            else ::freelocale(found);
        }
        for (int i = 0; i < 6; i++)
            if (!category || i == category - 1) categoryNames[i] = names[i];
        if (!category || category == LC_CTYPE) {
            guestCtype.store(ctype, std::memory_order_release);
            if (mbCurMax) c.mem.write<int32_t>(mbCurMax, ctype ? int32_t(MB_CUR_MAX_L(ctype)) : 1);
        }
    }
    std::string answer = categoryNames[category ? category - 1 : 0];
    if (!category && std::any_of(categoryNames, categoryNames + 6, [&](const std::string &one) { return one != answer; }))
        for (int i = 1; i < 6; i++) answer += "/" + categoryNames[i];
    c.ret(c.rt.internString(answer.c_str()));
}

B32_THUNK(_strcoll) {
    const char *a = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(std::strcmp(a, c.mem.cstr(c.args.ptr()))));
}

// size_t strxfrm(char *dst, const char *src, size_t n): the identity in C.
B32_THUNK(_strxfrm) {
    char *dst = hostPtr(c, c.args.ptr());
    const char *src = c.mem.cstr(c.args.ptr());
    size_t n = c.args.u32(), len = std::strlen(src);
    if (dst && n) std::memcpy(dst, src, std::min(len + 1, n));
    c.ret(uint32_t(len));
}

B32_THUNK(_wcscoll) {
    const wchar_t *a = hostWide(c, c.args.ptr());
    c.ret(uint32_t(std::wcscmp(a, hostWide(c, c.args.ptr()))));
}

B32_THUNK(_wcsxfrm) {
    wchar_t *dst = hostWide(c, c.args.ptr());
    const wchar_t *src = hostWide(c, c.args.ptr());
    size_t n = c.args.u32(), len = std::wcslen(src);
    if (dst && n) std::wmemcpy(dst, src, std::min(len + 1, n));
    c.ret(uint32_t(len));
}

// --- numbers ---------------------------------------------------------------------------

B32_THUNK(_strtod) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    const char *s = c.mem.cstr(str);
    char *end;
    double value = std::strtod(s, &end);
    setEnd(c, endptr, str, s, end);
    c.retF64(value);
}

B32_THUNK(_strtof) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    const char *s = c.mem.cstr(str);
    char *end;
    float value = std::strtof(s, &end);
    setEnd(c, endptr, str, s, end);
    c.retF32(value);
}

// The locale is always the C locale.
B32_THUNK(_strtod_l) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    const char *s = c.mem.cstr(str);
    char *end;
    double value = ::strtod_l(s, &end, LC_C_LOCALE);
    setEnd(c, endptr, str, s, end);
    c.retF64(value);
}
// float strtof_l(const char *, char **, locale_t): in the C locale, as strtod_l (Royal Trouble).
B32_THUNK(_strtof_l) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    const char *s = c.mem.cstr(str);
    char *end;
    float value = ::strtof_l(s, &end, LC_C_LOCALE);
    setEnd(c, endptr, str, s, end);
    c.retF32(value);
}

// long double is double on 32-bit iOS.
B32_THUNK(_strtold) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    const char *s = c.mem.cstr(str);
    char *end;
    double value = std::strtod(s, &end);
    setEnd(c, endptr, str, s, end);
    c.retF64(value);
}

// --- wide characters -------------------------------------------------------------------

B32_THUNK(_btowc) { GuestCtype ctype; c.ret(uint32_t(std::btowc(c.args.i32()))); }
B32_THUNK(_wctob) { GuestCtype ctype; c.ret(uint32_t(std::wctob(wint_t(c.args.u32())))); }

// The character functions of ctype.h and wctype.h that a program calls rather than has inline (isascii: 3D Converter's
// FFmpeg), the rest are in darwin.cpp and below.
B32_THUNK(_isascii) { c.ret(uint32_t(::isascii(c.args.i32()))); }
B32_THUNK(_toascii) { c.ret(uint32_t(::toascii(c.args.i32()))); }
B32_THUNK(_ishexnumber) { c.ret(uint32_t(::ishexnumber(c.args.i32()))); }
B32_THUNK(_isideogram) { c.ret(uint32_t(::isideogram(c.args.i32()))); }
B32_THUNK(_isnumber) { c.ret(uint32_t(::isnumber(c.args.i32()))); }
B32_THUNK(_isphonogram) { c.ret(uint32_t(::isphonogram(c.args.i32()))); }
B32_THUNK(_isrune) { c.ret(uint32_t(::isrune(c.args.i32()))); }
B32_THUNK(_isspecial) { c.ret(uint32_t(::isspecial(c.args.i32()))); }
B32_THUNK(_iswascii) { GuestCtype ctype; c.ret(uint32_t(::iswascii(wint_t(c.args.u32())))); }
B32_THUNK(_iswblank) { GuestCtype ctype; c.ret(uint32_t(::iswblank(wint_t(c.args.u32())))); }
B32_THUNK(_iswcntrl) { GuestCtype ctype; c.ret(uint32_t(::iswcntrl(wint_t(c.args.u32())))); }
B32_THUNK(_iswgraph) { GuestCtype ctype; c.ret(uint32_t(::iswgraph(wint_t(c.args.u32())))); }
B32_THUNK(_iswhexnumber) { GuestCtype ctype; c.ret(uint32_t(::iswhexnumber(wint_t(c.args.u32())))); }
B32_THUNK(_iswideogram) { GuestCtype ctype; c.ret(uint32_t(::iswideogram(wint_t(c.args.u32())))); }
B32_THUNK(_iswnumber) { GuestCtype ctype; c.ret(uint32_t(::iswnumber(wint_t(c.args.u32())))); }
B32_THUNK(_iswphonogram) { GuestCtype ctype; c.ret(uint32_t(::iswphonogram(wint_t(c.args.u32())))); }
B32_THUNK(_iswrune) { GuestCtype ctype; c.ret(uint32_t(::iswrune(wint_t(c.args.u32())))); }
B32_THUNK(_iswspecial) { GuestCtype ctype; c.ret(uint32_t(::iswspecial(wint_t(c.args.u32())))); }
B32_THUNK(_iswctype) {
    wint_t ch = wint_t(c.args.u32());
    GuestCtype ctype;
    c.ret(uint32_t(::iswctype(ch, wctype_t(c.args.u32()))));
}
B32_THUNK(_wctype) { c.ret(uint32_t(::wctype(c.mem.cstr(c.args.ptr())))); }
B32_THUNK(_wctrans) { c.ret(uint32_t(::wctrans(c.mem.cstr(c.args.ptr())))); }
B32_THUNK(_towctrans) {
    wint_t ch = wint_t(c.args.u32());
    GuestCtype ctype;
    c.ret(uint32_t(::towctrans(ch, wctrans_t(c.args.i32()))));
}
B32_THUNK(_wcwidth) { GuestCtype ctype; c.ret(uint32_t(::wcwidth(wchar_t(c.args.u32())))); }

// size_t mbrtowc(wchar_t *pwc, const char *s, size_t n, mbstate_t *ps)
B32_THUNK(_mbrtowc) {
    wchar_t *pwc = hostWide(c, c.args.ptr());
    const char *s = hostPtr(c, c.args.ptr());
    size_t n = c.args.u32();
    auto *ps = reinterpret_cast<mbstate_t *>(hostPtr(c, c.args.ptr()));
    GuestCtype ctype;
    c.ret(uint32_t(std::mbrtowc(pwc, s, n, ps)));
}

// size_t wcrtomb(char *s, wchar_t wc, mbstate_t *ps)
B32_THUNK(_wcrtomb) {
    char *s = hostPtr(c, c.args.ptr());
    wchar_t wc = wchar_t(c.args.u32());
    auto *ps = reinterpret_cast<mbstate_t *>(hostPtr(c, c.args.ptr()));
    GuestCtype ctype;
    c.ret(uint32_t(std::wcrtomb(s, wc, ps)));
}

// int Tcl_UniCharToUtf(int ch, char *buf) (Tcl.framework, tcl.h): the character in UTF-8 with no terminator, and the
// count of bytes. As Mac OS X's Tcl 8.5 does it, 0 is C0 80 and a character past FFFF is FFFD. Fishdom 3 reads each
// letter typed for a name with it.
B32_THUNK(_Tcl_UniCharToUtf) {
    uint32_t ch = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (ch > 0xFFFF) ch = 0xFFFD;
    uint8_t bytes[3];
    uint32_t count = 0;
    if (ch && ch < 0x80) {
        bytes[count++] = uint8_t(ch);
    } else if (ch < 0x800) {
        bytes[count++] = uint8_t(0xC0 | ch >> 6);
        bytes[count++] = uint8_t(0x80 | (ch & 0x3F));
    } else {
        bytes[count++] = uint8_t(0xE0 | ch >> 12);
        bytes[count++] = uint8_t(0x80 | (ch >> 6 & 0x3F));
        bytes[count++] = uint8_t(0x80 | (ch & 0x3F));
    }
    c.mem.copyIn(out, bytes, count);
    c.ret(count);
}

B32_THUNK(_wcslen) { c.ret(uint32_t(std::wcslen(hostWide(c, c.args.ptr())))); }

B32_THUNK(_wmemchr) {
    GuestAddr s = c.args.ptr();
    wchar_t ch = wchar_t(c.args.u32());
    size_t n = c.args.u32();
    c.ret(guestWide(s, hostWide(c, s), std::wmemchr(hostWide(c, s), ch, n)));
}

B32_THUNK(_wmemcmp) {
    const wchar_t *a = hostWide(c, c.args.ptr());
    const wchar_t *b = hostWide(c, c.args.ptr());
    c.ret(uint32_t(std::wmemcmp(a, b, c.args.u32())));
}

// wmemcpy, wmemmove and wmemset return their destination.
B32_THUNK(_wmemcpy) {
    GuestAddr dst = c.args.ptr();
    const wchar_t *src = hostWide(c, c.args.ptr());
    std::wmemcpy(hostWide(c, dst), src, c.args.u32());
    c.ret(dst);
}

B32_THUNK(_wmemmove) {
    GuestAddr dst = c.args.ptr();
    const wchar_t *src = hostWide(c, c.args.ptr());
    std::wmemmove(hostWide(c, dst), src, c.args.u32());
    c.ret(dst);
}

B32_THUNK(_wmemset) {
    GuestAddr dst = c.args.ptr();
    wchar_t ch = wchar_t(c.args.u32());
    std::wmemset(hostWide(c, dst), ch, c.args.u32());
    c.ret(dst);
}

// --- xlocale (libc++) ------------------------------------------------------------------

namespace {
// The guest's only locale. LC_GLOBAL_LOCALE is (locale_t)-1, and 0 means failure.
constexpr uint32_t kCLocale = 0xC10CA1E0;

}  // namespace

B32_THUNK(_newlocale) { c.ret(kCLocale); }
B32_THUNK(_freelocale) { c.ret(0); }
// locale_t uselocale(locale_t): the thread's locale before, LC_GLOBAL_LOCALE (-1) for a thread that set none, and
// the new one kept unless it is NULL. GNU libintl's _nl_locale_name_thread_unsafe (AssaultCube's INTL.framework)
// skips LC_GLOBAL_LOCALE and otherwise reads Apple's locale_t structure at the address, which the token isn't.
B32_THUNK(_uselocale) {
    static thread_local uint32_t current = 0xFFFFFFFF;
    uint32_t locale = c.args.u32();
    uint32_t before = current;
    if (locale) current = locale;
    c.ret(before);
}
B32_THUNK(_duplocale) { c.ret(kCLocale); }
B32_THUNK(____mb_cur_max_l) { c.ret(1); }

B32_THUNK(____tolower_l) { c.ret(uint32_t(__tolower(c.args.i32()))); }
B32_THUNK(____toupper_l) { c.ret(uint32_t(__toupper(c.args.i32()))); }
B32_THUNK(___maskrune_l) {
    int32_t ch = c.args.i32();
    c.ret(uint32_t(__maskrune(ch, c.args.u32())));
}

// struct lconv for the C locale: ten char * fields, then fourteen chars.
B32_THUNK(_localeconv_l) {
    static GuestAddr conv = 0;
    if (!conv) {
        conv = c.heap.calloc(1, 56);
        GuestAddr empty = c.rt.internString("");
        for (int i = 0; i < 10; i++) c.mem.write<uint32_t>(conv + i * 4, empty);
        c.mem.write<uint32_t>(conv, c.rt.internString("."));
        for (int i = 0; i < 14; i++) c.mem.write<uint8_t>(conv + 40 + i, CHAR_MAX);
    }
    c.ret(conv);
}

B32_THUNK(_strcoll_l) {
    const char *a = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(std::strcmp(a, c.mem.cstr(c.args.ptr()))));
}
B32_THUNK(_strxfrm_l) {
    char *dst = hostPtr(c, c.args.ptr());
    const char *src = c.mem.cstr(c.args.ptr());
    size_t n = c.args.u32(), len = std::strlen(src);
    if (dst && n) std::memcpy(dst, src, std::min(len + 1, n));
    c.ret(uint32_t(len));
}
B32_THUNK(_wcscoll_l) {
    const wchar_t *a = hostWide(c, c.args.ptr());
    c.ret(uint32_t(std::wcscmp(a, hostWide(c, c.args.ptr()))));
}
B32_THUNK(_wcsxfrm_l) {
    wchar_t *dst = hostWide(c, c.args.ptr());
    const wchar_t *src = hostWide(c, c.args.ptr());
    size_t n = c.args.u32(), len = std::wcslen(src);
    if (dst && n) std::wmemcpy(dst, src, std::min(len + 1, n));
    c.ret(uint32_t(len));
}

B32_THUNK(_btowc_l) { c.ret(uint32_t(std::btowc(c.args.i32()))); }
B32_THUNK(_wctob_l) { c.ret(uint32_t(std::wctob(wint_t(c.args.u32())))); }

// int mbtowc_l(wchar_t *, const char *, size_t, locale_t)
B32_THUNK(_mbtowc_l) {
    wchar_t *pwc = hostWide(c, c.args.ptr());
    const char *s = hostPtr(c, c.args.ptr());
    c.ret(uint32_t(std::mbtowc(pwc, s, c.args.u32())));
}
// size_t mbrlen_l(const char *, size_t, mbstate_t *, locale_t)
B32_THUNK(_mbrlen_l) {
    const char *s = hostPtr(c, c.args.ptr());
    size_t n = c.args.u32();
    auto *ps = reinterpret_cast<mbstate_t *>(hostPtr(c, c.args.ptr()));
    c.ret(uint32_t(std::mbrlen(s, n, ps)));
}
// size_t mbrtowc_l(wchar_t *, const char *, size_t, mbstate_t *, locale_t)
B32_THUNK(_mbrtowc_l) {
    wchar_t *pwc = hostWide(c, c.args.ptr());
    const char *s = hostPtr(c, c.args.ptr());
    size_t n = c.args.u32();
    auto *ps = reinterpret_cast<mbstate_t *>(hostPtr(c, c.args.ptr()));
    c.ret(uint32_t(std::mbrtowc(pwc, s, n, ps)));
}
// size_t wcrtomb_l(char *, wchar_t, mbstate_t *, locale_t)
B32_THUNK(_wcrtomb_l) {
    char *s = hostPtr(c, c.args.ptr());
    wchar_t wc = wchar_t(c.args.u32());
    auto *ps = reinterpret_cast<mbstate_t *>(hostPtr(c, c.args.ptr()));
    c.ret(uint32_t(std::wcrtomb(s, wc, ps)));
}

// The string conversions advance *src, a guest pointer to a guest string.
// size_t mbsnrtowcs_l(wchar_t *, const char **src, size_t nms, size_t len, mbstate_t *, locale_t)
B32_THUNK(_mbsnrtowcs_l) {
    wchar_t *dst = hostWide(c, c.args.ptr());
    GuestAddr src = c.args.ptr();
    size_t nms = c.args.u32(), len = c.args.u32();
    auto *ps = reinterpret_cast<mbstate_t *>(hostPtr(c, c.args.ptr()));
    GuestAddr start = c.mem.read<uint32_t>(src);
    const char *p = hostPtr(c, start), *begin = p;
    size_t r = ::mbsnrtowcs(dst, &p, nms, len, ps);
    c.mem.write<uint32_t>(src, p ? start + GuestAddr(p - begin) : 0);
    c.ret(uint32_t(r));
}
// size_t mbsrtowcs_l(wchar_t *, const char **src, size_t len, mbstate_t *, locale_t)
B32_THUNK(_mbsrtowcs_l) {
    wchar_t *dst = hostWide(c, c.args.ptr());
    GuestAddr src = c.args.ptr();
    size_t len = c.args.u32();
    auto *ps = reinterpret_cast<mbstate_t *>(hostPtr(c, c.args.ptr()));
    GuestAddr start = c.mem.read<uint32_t>(src);
    const char *p = hostPtr(c, start), *begin = p;
    size_t r = std::mbsrtowcs(dst, &p, len, ps);
    c.mem.write<uint32_t>(src, p ? start + GuestAddr(p - begin) : 0);
    c.ret(uint32_t(r));
}
// size_t wcsnrtombs_l(char *, const wchar_t **src, size_t nwc, size_t len, mbstate_t *, locale_t)
B32_THUNK(_wcsnrtombs_l) {
    char *dst = hostPtr(c, c.args.ptr());
    GuestAddr src = c.args.ptr();
    size_t nwc = c.args.u32(), len = c.args.u32();
    auto *ps = reinterpret_cast<mbstate_t *>(hostPtr(c, c.args.ptr()));
    GuestAddr start = c.mem.read<uint32_t>(src);
    const wchar_t *p = hostWide(c, start), *begin = p;
    size_t r = ::wcsnrtombs(dst, &p, nwc, len, ps);
    c.mem.write<uint32_t>(src, p ? start + GuestAddr((p - begin) * sizeof(wchar_t)) : 0);
    c.ret(uint32_t(r));
}

// --- numbers with a locale, and from wide strings ------------------------------------------

B32_THUNK(_strtold_l) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    const char *s = c.mem.cstr(str);
    char *end;
    double value = std::strtod(s, &end);  // long double is double on 32-bit iOS
    setEnd(c, endptr, str, s, end);
    c.retF64(value);
}
B32_THUNK(_strtoll_l) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const char *s = c.mem.cstr(str);
    char *end;
    long long value = std::strtoll(s, &end, base);
    setEnd(c, endptr, str, s, end);
    c.ret64(uint64_t(value));
}
B32_THUNK(_strtoull_l) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const char *s = c.mem.cstr(str);
    char *end;
    unsigned long long value = std::strtoull(s, &end, base);
    setEnd(c, endptr, str, s, end);
    c.ret64(value);
}

namespace {
void setWideEnd(Call &c, GuestAddr endptr, GuestAddr str, const wchar_t *hostStr, const wchar_t *hostEnd) {
    if (endptr) c.mem.write<uint32_t>(endptr, str + GuestAddr((hostEnd - hostStr) * sizeof(wchar_t)));
}
}  // namespace

B32_THUNK(_wcstod) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    const wchar_t *s = hostWide(c, str);
    wchar_t *end;
    double value = std::wcstod(s, &end);
    setWideEnd(c, endptr, str, s, end);
    c.retF64(value);
}
B32_THUNK(_wcstold) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    const wchar_t *s = hostWide(c, str);
    wchar_t *end;
    double value = std::wcstod(s, &end);
    setWideEnd(c, endptr, str, s, end);
    c.retF64(value);
}
// long is 32-bit in the guest.
B32_THUNK(_wcstol) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const wchar_t *s = hostWide(c, str);
    wchar_t *end;
    long long value = std::wcstoll(s, &end, base);
    setWideEnd(c, endptr, str, s, end);
    c.ret(uint32_t(int32_t(std::clamp<long long>(value, INT32_MIN, INT32_MAX))));
}
B32_THUNK(_wcstoul) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const wchar_t *s = hostWide(c, str);
    wchar_t *end;
    unsigned long long value = std::wcstoull(s, &end, base);
    setWideEnd(c, endptr, str, s, end);
    c.ret(uint32_t(std::min<unsigned long long>(value, UINT32_MAX)));
}
B32_THUNK(_wcstoll) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const wchar_t *s = hostWide(c, str);
    wchar_t *end;
    long long value = std::wcstoll(s, &end, base);
    setWideEnd(c, endptr, str, s, end);
    c.ret64(uint64_t(value));
}
B32_THUNK(_wcstoull) {
    GuestAddr str = c.args.ptr(), endptr = c.args.ptr();
    int base = c.args.i32();
    const wchar_t *s = hostWide(c, str);
    wchar_t *end;
    unsigned long long value = std::wcstoull(s, &end, base);
    setWideEnd(c, endptr, str, s, end);
    c.ret64(value);
}

// --- formatting with a locale ----------------------------------------------------------------

// int snprintf_l(char *, size_t, locale_t, const char *format, ...)
B32_THUNK(_snprintf_l) {
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    c.args.ptr();
    std::string s = formatGuest(c, c.mem.cstr(c.args.ptr()), c.args);
    if (size) {
        size_t n = std::min<size_t>(s.size(), size - 1);
        c.mem.copyIn(buf, s.data(), n);
        c.mem.write<char>(buf + uint32_t(n), '\0');
    }
    c.ret(uint32_t(s.size()));
}
// int sprintf_l(char *, locale_t, const char *format, ...)
B32_THUNK(_sprintf_l) {
    GuestAddr buf = c.args.ptr();
    c.args.ptr();
    std::string s = formatGuest(c, c.mem.cstr(c.args.ptr()), c.args);
    c.mem.copyIn(buf, s.c_str(), s.size() + 1);
    c.ret(uint32_t(s.size()));
}
// int asprintf_l(char **ret, locale_t, const char *format, ...)
B32_THUNK(_asprintf_l) {
    GuestAddr out = c.args.ptr();
    c.args.ptr();
    std::string s = formatGuest(c, c.mem.cstr(c.args.ptr()), c.args);
    GuestAddr str = c.heap.alloc(uint32_t(s.size() + 1));
    c.mem.copyIn(str, s.c_str(), s.size() + 1);
    c.mem.write<uint32_t>(out, str);
    c.ret(uint32_t(s.size()));
}

// int swprintf(wchar_t *, size_t, const wchar_t *format, ...): libc++ formats
// numbers with it, so the format is plain ASCII; it runs as printf and the
// result is widened.
// The wide printf family formats in UTF-8 and converts: the format string and the result are the guest's wchar_t.
namespace {
void wideFormat(Call &c, GuestAddr buffer, uint32_t size, const std::wstring &format, Args &args) {
    std::wstring result = utf8ToWide(formatGuest(c, wideToUTF8(format).c_str(), args));
    if (!size || result.size() >= size) {
        if (size) c.mem.write<uint32_t>(buffer, 0);
        c.ret(uint32_t(-1));
        return;
    }
    c.mem.writeWide(buffer, result);
    c.ret(uint32_t(result.size()));
}
}  // namespace

// int swprintf(wchar_t *, size_t, const wchar_t *format, ...)
B32_THUNK(_swprintf) {
    GuestAddr buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    std::wstring format = c.mem.readWide(c.args.ptr());
    wideFormat(c, buffer, size, format, c.args);
}

// int vswprintf(wchar_t *, size_t, const wchar_t *format, va_list)
B32_THUNK(_vswprintf) {
    GuestAddr buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    std::wstring format = c.mem.readWide(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    wideFormat(c, buffer, size, format, va);
}

// --- message catalogs: none, so std::messages returns its defaults -------------------------

B32_THUNK(_catopen) { c.ret(uint32_t(-1)); }
B32_THUNK(_catclose) { c.ret(0); }
// char *catgets(nl_catd, int set, int msg, const char *default)
B32_THUNK(_catgets) {
    c.args.u32();
    c.args.i32();
    c.args.i32();
    c.ret(c.args.ptr());
}

// --- more wide strings -------------------------------------------------------------------

B32_THUNK(_wcsncmp) {
    const wchar_t *a = hostWide(c, c.args.ptr());
    const wchar_t *b = hostWide(c, c.args.ptr());
    c.ret(uint32_t(std::wcsncmp(a, b, c.args.u32())));
}
B32_THUNK(_wcscasecmp) {
    const wchar_t *a = hostWide(c, c.args.ptr());
    c.ret(uint32_t(::wcscasecmp(a, hostWide(c, c.args.ptr()))));
}
B32_THUNK(_wcsncasecmp) {
    const wchar_t *a = hostWide(c, c.args.ptr());
    const wchar_t *b = hostWide(c, c.args.ptr());
    c.ret(uint32_t(::wcsncasecmp(a, b, c.args.u32())));
}
B32_THUNK(_wcsstr) {
    GuestAddr s = c.args.ptr();
    const wchar_t *find = hostWide(c, c.args.ptr());
    c.ret(guestWide(s, hostWide(c, s), std::wcsstr(hostWide(c, s), find)));
}
B32_THUNK(_wcslcpy) {
    wchar_t *dst = hostWide(c, c.args.ptr());
    const wchar_t *src = hostWide(c, c.args.ptr());
    c.ret(uint32_t(::wcslcpy(dst, src, c.args.u32())));
}
B32_THUNK(_wcslcat) {
    wchar_t *dst = hostWide(c, c.args.ptr());
    const wchar_t *src = hostWide(c, c.args.ptr());
    c.ret(uint32_t(::wcslcat(dst, src, c.args.u32())));
}

B32_THUNK(_wcschr) {
    GuestAddr s = c.args.ptr();
    wchar_t ch = wchar_t(c.args.u32());
    c.ret(guestWide(s, hostWide(c, s), std::wcschr(hostWide(c, s), ch)));
}
// wchar_t *wcspbrk(const wchar_t *, const wchar_t *set), wcsrchr(const wchar_t *, wchar_t); size_t wcsspn and wcscspn
// (Gridlock's Python)
B32_THUNK(_wcspbrk) {
    GuestAddr s = c.args.ptr();
    const wchar_t *set = hostWide(c, c.args.ptr());
    c.ret(guestWide(s, hostWide(c, s), std::wcspbrk(hostWide(c, s), set)));
}
B32_THUNK(_wcsrchr) {
    GuestAddr s = c.args.ptr();
    wchar_t ch = wchar_t(c.args.u32());
    c.ret(guestWide(s, hostWide(c, s), std::wcsrchr(hostWide(c, s), ch)));
}
B32_THUNK(_wcsspn) {
    const wchar_t *s = hostWide(c, c.args.ptr());
    c.ret(uint32_t(std::wcsspn(s, hostWide(c, c.args.ptr()))));
}
B32_THUNK(_wcscspn) {
    const wchar_t *s = hostWide(c, c.args.ptr());
    c.ret(uint32_t(std::wcscspn(s, hostWide(c, c.args.ptr()))));
}
B32_THUNK(_wcsncpy) {
    GuestAddr dst = c.args.ptr();
    const wchar_t *src = hostWide(c, c.args.ptr());
    std::wcsncpy(hostWide(c, dst), src, c.args.u32());
    c.ret(dst);
}
// size_t mbstowcs(wchar_t *, const char *, size_t) and wcstombs.
B32_THUNK(_mbstowcs) {
    wchar_t *dst = hostWide(c, c.args.ptr());
    const char *src = c.mem.cstr(c.args.ptr());
    GuestCtype ctype;
    c.ret(uint32_t(std::mbstowcs(dst, src, c.args.u32())));
}
B32_THUNK(_wcstombs) {
    char *dst = hostPtr(c, c.args.ptr());
    const wchar_t *src = hostWide(c, c.args.ptr());
    GuestCtype ctype;
    c.ret(uint32_t(std::wcstombs(dst, src, c.args.u32())));
}

// int fnmatch(const char *pattern, const char *string, int flags)
B32_THUNK(_fnmatch) {
    const char *pattern = c.mem.cstr(c.args.ptr());
    const char *string = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::fnmatch(pattern, string, c.args.i32())));
}

// POSIX regular expressions (regcomp, regexec, regerror, regfree). An i386 regex_t is 16 bytes: re_magic, re_nsub,
// re_endp and a pointer to the library's private parts, where the host's is 32. The compiled expression is the
// host's, kept here under a number written in that last field; regmatch_t (two 64-bit offsets) and the flag values
// are the same in both. PlaneShift's launcher compiles one at its start.
namespace {
struct GuestRegex {
    regex_t host;
    bool noSub;
};
std::mutex regexLock;
std::unordered_map<uint32_t, std::unique_ptr<GuestRegex>> regexes;
uint32_t nextRegex = 1;
GuestRegex *findRegex(b32::Call &c, GuestAddr preg) {
    if (!preg) return nullptr;
    std::lock_guard<std::mutex> guard(regexLock);
    auto it = regexes.find(c.mem.read<uint32_t>(preg + 12));
    return it == regexes.end() ? nullptr : it->second.get();
}
}  // namespace

// int regcomp(regex_t *preg, const char *pattern, int cflags)
B32_THUNK(_regcomp) {
    GuestAddr preg = c.args.ptr(), pattern = c.args.ptr();
    int flags = c.args.i32();
    auto r = std::make_unique<GuestRegex>();
    r->noSub = flags & REG_NOSUB;
    const char *text = c.mem.cstr(pattern);
    if (flags & REG_PEND) r->host.re_endp = text + (c.mem.read<uint32_t>(preg + 8) - pattern);
    int error = ::regcomp(&r->host, text, flags);
    if (error == 0) {
        c.mem.write<uint32_t>(preg, uint32_t(r->host.re_magic));
        c.mem.write<uint32_t>(preg + 4, uint32_t(r->host.re_nsub));
        std::lock_guard<std::mutex> guard(regexLock);
        uint32_t id = nextRegex++;
        c.mem.write<uint32_t>(preg + 12, id);
        regexes.emplace(id, std::move(r));
    }
    c.ret(uint32_t(error));
}
// int regexec(const regex_t *preg, const char *string, size_t nmatch, regmatch_t pmatch[], int eflags)
B32_THUNK(_regexec) {
    GuestAddr preg = c.args.ptr(), string = c.args.ptr();
    uint32_t count = c.args.u32();
    GuestAddr matches = c.args.ptr();
    int flags = c.args.i32();
    GuestRegex *r = findRegex(c, preg);
    if (!r) return c.ret(uint32_t(REG_BADPAT));
    bool wanted = !r->noSub && matches && count;
    std::vector<regmatch_t> found(std::max<uint32_t>(count, 1));
    // REG_STARTEND: the string runs from pmatch[0].rm_so to rm_eo and need not end in a zero.
    if ((flags & REG_STARTEND) && matches)
        found[0] = {c.mem.read<int64_t>(matches), c.mem.read<int64_t>(matches + 8)};
    const char *text = (flags & REG_STARTEND) ? c.mem.ptr<const char>(string) : c.mem.cstr(string);
    int error = ::regexec(&r->host, text, wanted ? count : 0, wanted ? found.data() : nullptr, flags);
    if (error == 0 && wanted)
        for (uint32_t i = 0; i < count; i++) {
            c.mem.write<int64_t>(matches + 16 * i, found[i].rm_so);
            c.mem.write<int64_t>(matches + 16 * i + 8, found[i].rm_eo);
        }
    c.ret(uint32_t(error));
}
// size_t regerror(int errcode, const regex_t *preg, char *errbuf, size_t errbuf_size)
B32_THUNK(_regerror) {
    int error = c.args.i32();
    GuestRegex *r = findRegex(c, c.args.ptr());
    GuestAddr buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    char *out = buffer && size ? c.mem.ptr<char>(buffer) : nullptr;
    c.ret(uint32_t(::regerror(error, r ? &r->host : nullptr, out, out ? size : 0)));
}
// void regfree(regex_t *preg)
B32_THUNK(_regfree) {
    GuestAddr preg = c.args.ptr();
    if (!preg) return;
    std::unique_ptr<GuestRegex> r;
    {
        std::lock_guard<std::mutex> guard(regexLock);
        auto it = regexes.find(c.mem.read<uint32_t>(preg + 12));
        if (it == regexes.end()) return;
        r = std::move(it->second);
        regexes.erase(it);
    }
    ::regfree(&r->host);
    c.mem.write<uint32_t>(preg, 0);
}

// char *ecvt(double, int ndigit, int *decpt, int *sign) and fcvt: the digits
// go in a static buffer, here one in guest memory per thread.
namespace {
void convertDigits(Call &c, char *(*convert)(double, int, int *, int *)) {
    static thread_local GuestAddr buffer = 0;
    if (!buffer) buffer = c.heap.alloc(512);
    double value = c.args.f64();
    int digits = c.args.i32();
    GuestAddr decpt = c.args.ptr(), sign = c.args.ptr();
    int point = 0, negative = 0;
    const char *s = convert(value, digits, &point, &negative);
    size_t n = std::min<size_t>(std::strlen(s), 511);
    c.mem.copyIn(buffer, s, n);
    c.mem.write<char>(buffer + uint32_t(n), '\0');
    if (decpt) c.mem.write<int32_t>(decpt, point);
    if (sign) c.mem.write<int32_t>(sign, negative);
    c.ret(buffer);
}
}  // namespace
B32_THUNK(_ecvt) { convertDigits(c, ::ecvt); }
B32_THUNK(_fcvt) { convertDigits(c, ::fcvt); }
// char *gcvt(double, int ndigit, char *buf) (stdlib.h, "LEGACY"): the digits written into the caller's buffer,
// which is returned.
B32_THUNK(_gcvt) {
    double value = c.args.f64();
    int digits = std::clamp(c.args.i32(), 1, 64);
    GuestAddr buf = c.args.ptr();
    char text[128];
    ::gcvt(value, digits, text);
    c.mem.copyIn(buf, text, std::strlen(text) + 1);
    c.ret(buf);
}
