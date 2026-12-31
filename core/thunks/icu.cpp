// ICU's regular expressions (libicucore's uregex_*), which Xcode 3's editor uses to color source.
//
// A guest regex is a handle for the host's; its pattern and text are copied out of guest memory
// (UTF-16 in the guest's byte order), and the copy of the text lives as long as ICU searches it.
// Status codes go in and out through the guest's UErrorCode, as ICU's functions take it.

#include "Thunks.h"
#include "CTable.h"

#include "core/Log.h"
#include "core/Runtime.h"

#include <unicode/uregex.h>

#include <algorithm>
#include <cmath>
#include <dlfcn.h>
#include <vector>
#include <mutex>
#include <string>
#include <unordered_map>

using namespace b32;

namespace {
struct GuestRegex {
    URegularExpression *host = nullptr;
    std::u16string text;
};
std::mutex regexesLock;
std::unordered_map<GuestAddr, GuestRegex *> regexes;

GuestRegex *regexAt(GuestAddr handle) {
    std::lock_guard guard(regexesLock);
    auto it = regexes.find(handle);
    return it == regexes.end() ? nullptr : it->second;
}

// UTF-16 from guest memory: `length` units, or up to a NUL for -1.
std::u16string guestUChars(Call &c, GuestAddr text, int32_t length) {
    std::u16string out;
    if (!text) return out;
    if (length < 0)
        for (GuestAddr p = text; uint16_t ch = c.mem.read<uint16_t>(p); p += 2) out += char16_t(ch);
    else
        for (int32_t i = 0; i < length; i++) out += char16_t(c.mem.read<uint16_t>(text + uint32_t(i) * 2));
    return out;
}

// The guest's UErrorCode in and out around a call.
struct Status {
    Call &c;
    GuestAddr guest;
    UErrorCode code;
    Status(Call &c, GuestAddr guest) : c(c), guest(guest), code(guest ? UErrorCode(c.mem.read<int32_t>(guest)) : U_ZERO_ERROR) {}
    ~Status() {
        if (guest) c.mem.write<int32_t>(guest, int32_t(code));
    }
};
}  // namespace

// URegularExpression *uregex_open(const UChar *pattern, int32_t patternLength, uint32_t flags,
//     UParseError *pe, UErrorCode *status)
B32_THUNK(_uregex_open) {
    GuestAddr pattern = c.args.ptr();
    int32_t length = c.args.i32();
    uint32_t flags = c.args.u32();
    GuestAddr parseError = c.args.ptr();
    Status status(c, c.args.ptr());
    if (U_FAILURE(status.code)) return c.ret(0);
    std::u16string text = guestUChars(c, pattern, length);
    UParseError pe{};
    URegularExpression *re = uregex_open(reinterpret_cast<const UChar *>(text.data()), int32_t(text.size()), flags, &pe,
                                         &status.code);
    if (parseError) {  // { int32_t line, offset; UChar preContext[16], postContext[16]; }
        c.mem.write<int32_t>(parseError, pe.line);
        c.mem.write<int32_t>(parseError + 4, pe.offset);
        for (int i = 0; i < U_PARSE_CONTEXT_LEN; i++) {
            c.mem.write<uint16_t>(parseError + 8 + uint32_t(i) * 2, pe.preContext[i]);
            c.mem.write<uint16_t>(parseError + 40 + uint32_t(i) * 2, pe.postContext[i]);
        }
    }
    if (!re) return c.ret(0);
    GuestAddr handle = c.heap.calloc(1, 4);
    std::lock_guard guard(regexesLock);
    regexes[handle] = new GuestRegex{re, {}};
    c.ret(handle);
}

B32_THUNK(_uregex_close) {
    GuestAddr handle = c.args.ptr();
    GuestRegex *r;
    {
        std::lock_guard guard(regexesLock);
        auto it = regexes.find(handle);
        if (it == regexes.end()) return;
        r = it->second;
        regexes.erase(it);
    }
    uregex_close(r->host);
    delete r;
    c.heap.free(handle);
}

// void uregex_setText(URegularExpression *, const UChar *text, int32_t textLength, UErrorCode *)
B32_THUNK(_uregex_setText) {
    GuestRegex *r = regexAt(c.args.ptr());
    GuestAddr text = c.args.ptr();
    int32_t length = c.args.i32();
    Status status(c, c.args.ptr());
    if (!r) {
        status.code = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    r->text = guestUChars(c, text, length);
    uregex_setText(r->host, reinterpret_cast<const UChar *>(r->text.data()), int32_t(r->text.size()), &status.code);
}

// UBool uregex_find(URegularExpression *, int32_t startIndex, UErrorCode *)
B32_THUNK(_uregex_find) {
    GuestRegex *r = regexAt(c.args.ptr());
    int32_t start = c.args.i32();
    Status status(c, c.args.ptr());
    c.ret(r ? uregex_find(r->host, start, &status.code) : 0);
}

// int32_t uregex_start / uregex_end(URegularExpression *, int32_t groupNum, UErrorCode *)
B32_THUNK(_uregex_start) {
    GuestRegex *r = regexAt(c.args.ptr());
    int32_t group = c.args.i32();
    Status status(c, c.args.ptr());
    c.ret(uint32_t(r ? uregex_start(r->host, group, &status.code) : -1));
}
B32_THUNK(_uregex_end) {
    GuestRegex *r = regexAt(c.args.ptr());
    int32_t group = c.args.i32();
    Status status(c, c.args.ptr());
    c.ret(uint32_t(r ? uregex_end(r->host, group, &status.code) : -1));
}

// void uregex_reset(URegularExpression *, int32_t index, UErrorCode *)
B32_THUNK(_uregex_reset) {
    GuestRegex *r = regexAt(c.args.ptr());
    int32_t index = c.args.i32();
    Status status(c, c.args.ptr());
    if (r) uregex_reset(r->host, index, &status.code);
}

// int32_t uregex_groupCount(URegularExpression *, UErrorCode *)
B32_THUNK(_uregex_groupCount) {
    GuestRegex *r = regexAt(c.args.ptr());
    Status status(c, c.args.ptr());
    c.ret(uint32_t(r ? uregex_groupCount(r->host, &status.code) : 0));
}

namespace {
void putUChars(Call &c, GuestAddr out, const UChar *text, int32_t count) {
    for (int32_t i = 0; i < count && out; i++) c.mem.write<uint16_t>(out + uint32_t(i) * 2, uint16_t(text[i]));
}
// A result put in the program's buffer of `capacity` units, by a call that has it from a host one of that size.
template <typename Make> void textResult(Call &c, GuestAddr out, int32_t capacity, UErrorCode &code, Make make) {
    std::u16string buffer(size_t(std::max(capacity, 0)) + 1, 0);
    const int32_t needed = make(capacity > 0 ? reinterpret_cast<UChar *>(buffer.data()) : nullptr, std::max(capacity, 0), &code);
    putUChars(c, out, reinterpret_cast<const UChar *>(buffer.data()), std::min(needed + 1, std::max(capacity, 0)));
    c.ret(uint32_t(needed));
}
}  // namespace

// UBool uregex_findNext(URegularExpression *, UErrorCode *), uregex_matches and uregex_lookingAt(…, int32_t startIndex, UErrorCode *)
B32_THUNK(_uregex_findNext) {
    GuestRegex *r = regexAt(c.args.ptr());
    Status status(c, c.args.ptr());
    c.ret(r ? uregex_findNext(r->host, &status.code) : 0);
}
B32_THUNK(_uregex_matches) {
    GuestRegex *r = regexAt(c.args.ptr());
    int32_t start = c.args.i32();
    Status status(c, c.args.ptr());
    c.ret(r ? uregex_matches(r->host, start, &status.code) : 0);
}
B32_THUNK(_uregex_lookingAt) {
    GuestRegex *r = regexAt(c.args.ptr());
    int32_t start = c.args.i32();
    Status status(c, c.args.ptr());
    c.ret(r ? uregex_lookingAt(r->host, start, &status.code) : 0);
}
// URegularExpression *uregex_clone(const URegularExpression *, UErrorCode *): the same pattern, with no text of its own yet.
B32_THUNK(_uregex_clone) {
    GuestRegex *r = regexAt(c.args.ptr());
    Status status(c, c.args.ptr());
    URegularExpression *copy = r ? uregex_clone(r->host, &status.code) : nullptr;
    if (!copy) return c.ret(0);
    GuestAddr handle = c.heap.calloc(1, 4);
    std::lock_guard guard(regexesLock);
    regexes[handle] = new GuestRegex{copy, {}};
    c.ret(handle);
}
// int32_t uregex_flags(const URegularExpression *, UErrorCode *)
B32_THUNK(_uregex_flags) {
    GuestRegex *r = regexAt(c.args.ptr());
    Status status(c, c.args.ptr());
    c.ret(uint32_t(r ? uregex_flags(r->host, &status.code) : 0));
}
// int32_t uregex_group(URegularExpression *, int32_t group, UChar *dest, int32_t capacity, UErrorCode *)
B32_THUNK(_uregex_group) {
    GuestRegex *r = regexAt(c.args.ptr());
    int32_t group = c.args.i32();
    GuestAddr out = c.args.ptr();
    int32_t capacity = c.args.i32();
    Status status(c, c.args.ptr());
    if (!r) return c.ret(0);
    textResult(c, out, capacity, status.code, [&](UChar *to, int32_t room, UErrorCode *code) { return uregex_group(r->host, group, to, room, code); });
}
// int32_t uregex_replaceAll / uregex_replaceFirst(URegularExpression *, const UChar *replacement, int32_t length, UChar *dest,
//     int32_t capacity, UErrorCode *)
namespace {
void replaceIn(Call &c, bool all) {
    GuestRegex *r = regexAt(c.args.ptr());
    GuestAddr text = c.args.ptr();
    const std::u16string replacement = guestUChars(c, text, c.args.i32());
    GuestAddr out = c.args.ptr();
    int32_t capacity = c.args.i32();
    Status status(c, c.args.ptr());
    if (!r) return c.ret(0);
    textResult(c, out, capacity, status.code, [&](UChar *to, int32_t room, UErrorCode *code) {
        return (all ? uregex_replaceAll : uregex_replaceFirst)(r->host, reinterpret_cast<const UChar *>(replacement.data()),
                                                               int32_t(replacement.size()), to, room, code);
    });
}
// The rest of an append: its place and room are the program's variables, moved on by what was written.
template <typename Make> void append(Call &c, GuestAddr place, GuestAddr room, GuestAddr statusAt, Make make) {
    Status status(c, statusAt);
    const GuestAddr out = place ? c.mem.read<uint32_t>(place) : 0;
    const int32_t capacity = room ? std::max(c.mem.read<int32_t>(room), 0) : 0;
    std::u16string buffer(size_t(capacity) + 1, 0);
    UChar *start = reinterpret_cast<UChar *>(buffer.data()), *at = start;
    int32_t left = capacity;
    const int32_t needed = make(&at, &left, &status.code);
    putUChars(c, out, start, std::min(int32_t(at - start) + (left > 0 ? 1 : 0), capacity));
    if (place && out) c.mem.write<uint32_t>(place, out + uint32_t(at - start) * 2);
    if (room) c.mem.write<int32_t>(room, left);
    c.ret(uint32_t(needed));
}
}  // namespace
B32_THUNK(_uregex_replaceAll) { replaceIn(c, true); }
B32_THUNK(_uregex_replaceFirst) { replaceIn(c, false); }
// int32_t uregex_appendReplacement(URegularExpression *, const UChar *replacement, int32_t length, UChar **dest, int32_t *capacity,
//     UErrorCode *), and uregex_appendTail(URegularExpression *, UChar **dest, int32_t *capacity, UErrorCode *)
B32_THUNK(_uregex_appendReplacement) {
    GuestRegex *r = regexAt(c.args.ptr());
    GuestAddr text = c.args.ptr();
    const std::u16string replacement = guestUChars(c, text, c.args.i32());
    GuestAddr place = c.args.ptr(), room = c.args.ptr(), status = c.args.ptr();
    if (!r) return c.ret(0);
    append(c, place, room, status, [&](UChar **to, int32_t *left, UErrorCode *code) {
        return uregex_appendReplacement(r->host, reinterpret_cast<const UChar *>(replacement.data()), int32_t(replacement.size()), to, left, code);
    });
}
B32_THUNK(_uregex_appendTail) {
    GuestRegex *r = regexAt(c.args.ptr());
    GuestAddr place = c.args.ptr(), room = c.args.ptr(), status = c.args.ptr();
    if (!r) return c.ret(0);
    append(c, place, room, status, [&](UChar **to, int32_t *left, UErrorCode *code) { return uregex_appendTail(r->host, to, left, code); });
}
// int32_t u_strlen(const UChar *)
B32_THUNK(_u_strlen) {
    const GuestAddr text = c.args.ptr();
    uint32_t n = 0;
    while (text && c.mem.read<uint16_t>(text + n * 2)) n++;
    c.ret(n);
}

// vDSP_meanv(const float *A, vDSP_Stride, float *mean, vDSP_Length), vDSP_zvabs(const DSPSplitComplex *A, stride, float *C, stride, length)
B32_THUNK(_vDSP_meanv) {
    const GuestAddr a = c.args.ptr();
    const int32_t stride = c.args.i32();
    const GuestAddr out = c.args.ptr();
    const uint32_t count = c.args.u32();
    double sum = 0;
    for (uint32_t i = 0; i < count; i++) sum += double(c.mem.read<float>(a + int32_t(i) * stride * 4));
    if (out) c.mem.write<float>(out, float(sum / count));
}
B32_THUNK(_vDSP_zvabs) {
    const GuestAddr a = c.args.ptr();
    const int32_t from = c.args.i32();
    const GuestAddr out = c.args.ptr();
    const int32_t to = c.args.i32();
    const uint32_t count = c.args.u32();
    const GuestAddr real = c.mem.read<uint32_t>(a), imaginary = c.mem.read<uint32_t>(a + 4);
    for (uint32_t i = 0; i < count; i++) {
        const int32_t at = int32_t(i) * from * 4;
        c.mem.write<float>(out + int32_t(i) * to * 4, std::hypot(c.mem.read<float>(real + at), c.mem.read<float>(imaginary + at)));
    }
}

// const char *u_errorName(UErrorCode)
B32_THUNK(_u_errorName) { c.ret(c.rt.internString(u_errorName(UErrorCode(c.args.i32())))); }

// ICU's converters, as Apple's libxml2 calls them for an encoding it has no table of (Easy CHM to PDF Converter's pages in
// CP1252). The SDK has no ucnv.h; the declarations are ICU's.
extern "C" {
struct UConverter;
UConverter *ucnv_open(const char *name, UErrorCode *status);
void ucnv_close(UConverter *converter);
void ucnv_convertEx(UConverter *to, UConverter *from, char **target, const char *targetLimit, const char **source, const char *sourceLimit,
                    UChar *pivotStart, UChar **pivotSource, UChar **pivotTarget, const UChar *pivotLimit, UBool reset, UBool flush,
                    UErrorCode *status);
void ucnv_setToUCallBack(UConverter *converter, void (*action)(), const void *context, void (**oldAction)(), const void **oldContext, UErrorCode *status);
void ucnv_setFromUCallBack(UConverter *converter, void (*action)(), const void *context, void (**oldAction)(), const void **oldContext, UErrorCode *status);
void UCNV_TO_U_CALLBACK_STOP();
void UCNV_FROM_U_CALLBACK_STOP();
}

namespace {
std::unordered_map<GuestAddr, UConverter *> converters;
UConverter *converterAt(GuestAddr handle) {
    std::lock_guard guard(regexesLock);
    auto it = converters.find(handle);
    return it == converters.end() ? nullptr : it->second;
}
}  // namespace

B32_THUNK(_ucnv_open) {
    const GuestAddr name = c.args.ptr();
    Status status(c, c.args.ptr());
    UConverter *made = ucnv_open(name ? c.mem.cstr(name) : nullptr, &status.code);
    if (!made) return c.ret(0);
    const GuestAddr handle = c.heap.calloc(1, 16);
    std::lock_guard guard(regexesLock);
    converters[handle] = made;
    c.ret(handle);
}
B32_THUNK(_ucnv_close) {
    const GuestAddr handle = c.args.ptr();
    UConverter *converter = converterAt(handle);
    if (!converter) return;
    ucnv_close(converter);
    std::lock_guard guard(regexesLock);
    converters.erase(handle);
    c.heap.free(handle);
}
// void ucnv_setToUCallBack(UConverter *, UConverterToUCallback, const void *context, UConverterToUCallback *old, const void **oldContext,
// UErrorCode *): libxml2 gives ICU's function that stops at a character with no equivalent, which is the one set here.
namespace {
void stopAtUnmapped(Call &c, bool toUnicode) {
    UConverter *converter = converterAt(c.args.ptr());
    c.args.ptr(), c.args.ptr();
    const GuestAddr oldAction = c.args.ptr(), oldContext = c.args.ptr();
    Status status(c, c.args.ptr());
    if (oldAction) c.mem.write<uint32_t>(oldAction, 0);
    if (oldContext) c.mem.write<uint32_t>(oldContext, 0);
    if (!converter) return;
    void (*was)() = nullptr;
    const void *wasContext = nullptr;
    if (toUnicode) ucnv_setToUCallBack(converter, UCNV_TO_U_CALLBACK_STOP, nullptr, &was, &wasContext, &status.code);
    else ucnv_setFromUCallBack(converter, UCNV_FROM_U_CALLBACK_STOP, nullptr, &was, &wasContext, &status.code);
}
}  // namespace
B32_THUNK(_ucnv_setToUCallBack) { stopAtUnmapped(c, true); }
B32_THUNK(_ucnv_setFromUCallBack) { stopAtUnmapped(c, false); }
B32_THUNK(_ucnv_convertEx) {
    UConverter *to = converterAt(c.args.ptr()), *from = converterAt(c.args.ptr());
    const GuestAddr targetAt = c.args.ptr(), targetLimit = c.args.ptr(), sourceAt = c.args.ptr(), sourceLimit = c.args.ptr();
    const GuestAddr pivotStart = c.args.ptr(), pivotSourceAt = c.args.ptr(), pivotTargetAt = c.args.ptr(), pivotLimit = c.args.ptr();
    const UBool reset = UBool(c.args.u32()), flush = UBool(c.args.u32());
    Status status(c, c.args.ptr());
    if (!to || !from || !targetAt || !sourceAt) {
        status.code = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    auto host = [&](GuestAddr at) { return at ? c.mem.ptr<char>(at) : nullptr; };
    auto held = [&](GuestAddr at) { return at ? host(c.mem.read<uint32_t>(at)) : nullptr; };
    char *target = held(targetAt);
    const char *source = held(sourceAt);
    auto *pivotSource = reinterpret_cast<UChar *>(held(pivotSourceAt)), *pivotTarget = reinterpret_cast<UChar *>(held(pivotTargetAt));
    ucnv_convertEx(to, from, &target, host(targetLimit), &source, host(sourceLimit), reinterpret_cast<UChar *>(host(pivotStart)),
                   pivotSourceAt ? &pivotSource : nullptr, pivotTargetAt ? &pivotTarget : nullptr,
                   reinterpret_cast<const UChar *>(host(pivotLimit)), reset, flush, &status.code);
    auto give = [&](GuestAddr at, const void *p) {
        if (at) c.mem.write<uint32_t>(at, p ? c.mem.guestAddrOf(static_cast<const uint8_t *>(p)) : 0);
    };
    give(targetAt, target), give(sourceAt, source), give(pivotSourceAt, pivotSource), give(pivotTargetAt, pivotTarget);
}

// PCRE 8 (libpcre.dylib), which macOS still has and its SDK has no header for: a compiled pattern is a handle, and the text and the offsets
// of the matches are in guest memory. The Mac's default tables are used whatever tables a program gives, and pcre_study adds nothing.
// Mandelbrot, a Delphi program, looks each of these up by name as it starts, and ends when one is missing.
namespace {
void *pcre(const char *name) {
    static void *library = dlopen("/usr/lib/libpcre.dylib", RTLD_NOW);
    return library ? dlsym(library, name) : nullptr;
}
void compilePattern(Call &c, bool withCode) {
    using Compile = void *(*)(const char *, int, int *, const char **, int *, const unsigned char *);
    static auto compile = reinterpret_cast<Compile>(pcre("pcre_compile2"));
    const GuestAddr pattern = c.args.ptr();
    const int options = c.args.i32();
    const GuestAddr codeOut = withCode ? c.args.ptr() : 0, errorOut = c.args.ptr(), offsetOut = c.args.ptr();
    int code = 0, offset = 0;
    const char *error = nullptr;
    void *made = compile && pattern ? compile(c.mem.cstr(pattern), options, &code, &error, &offset, nullptr) : nullptr;
    if (codeOut) c.mem.write<int32_t>(codeOut, code);
    if (errorOut) c.mem.write<uint32_t>(errorOut, error ? c.rt.internString(error) : 0);
    if (offsetOut) c.mem.write<int32_t>(offsetOut, offset);
    c.ret(made ? hostHandle(made) : 0);
}
void *patternAt(uint32_t handle) { return handle && isHostHandle(handle) ? hostPointer(handle) : nullptr; }
}  // namespace
B32_THUNK(_pcre_compile) { compilePattern(c, false); }
B32_THUNK(_pcre_compile2) { compilePattern(c, true); }
B32_THUNK(_pcre_study) {
    c.args.u32(), c.args.u32();
    if (const GuestAddr error = c.args.ptr()) c.mem.write<uint32_t>(error, 0);
    c.ret(0);
}
B32_THUNK(_pcre_free_study) {}
// int pcre_exec(const pcre *, const pcre_extra *, const char *subject, int length, int start, int options, int *offsets, int count)
B32_THUNK(_pcre_exec) {
    using Exec = int (*)(const void *, const void *, const char *, int, int, int, int *, int);
    static auto exec = reinterpret_cast<Exec>(pcre("pcre_exec"));
    void *pattern = patternAt(c.args.u32());
    c.args.u32();
    const GuestAddr subject = c.args.ptr();
    const int length = c.args.i32(), start = c.args.i32(), options = c.args.i32();
    const GuestAddr offsetsAt = c.args.ptr();
    const int count = std::clamp(c.args.i32(), 0, 65536);
    if (!exec || !pattern || !subject) return c.ret(uint32_t(-2));  // PCRE_ERROR_NULL
    std::vector<int> offsets(size_t(count) + 1, -1);
    const int result = exec(pattern, nullptr, c.mem.ptr<char>(subject), length, start, options, offsets.data(), offsetsAt ? count : 0);
    for (int i = 0; offsetsAt && i < count; i++) c.mem.write<int32_t>(offsetsAt + uint32_t(i) * 4, offsets[size_t(i)]);
    c.ret(uint32_t(result));
}
// int pcre_fullinfo(const pcre *, const pcre_extra *, int what, void *where): an int for most, 8 bytes on the host for the options (0), the
// sizes (1, 10) and the tables, and a pointer into the pattern for the names (9), which are copied.
B32_THUNK(_pcre_fullinfo) {
    using Info = int (*)(const void *, const void *, int, void *);
    static auto info = reinterpret_cast<Info>(pcre("pcre_fullinfo"));
    void *pattern = patternAt(c.args.u32());
    c.args.u32();
    const int what = c.args.i32();
    const GuestAddr out = c.args.ptr();
    if (!info || !pattern || !out) return c.ret(uint32_t(-2));
    uint64_t value = 0;
    const int result = info(pattern, nullptr, what, &value);
    if (result == 0 && what == 9) {
        int32_t size = 0, names = 0;
        info(pattern, nullptr, 7, &size), info(pattern, nullptr, 8, &names);
        const uint32_t bytes = uint32_t(size * names);
        const GuestAddr copy = c.heap.calloc(1, bytes + 1);
        if (bytes) c.mem.copyIn(copy, reinterpret_cast<const void *>(value), bytes);
        c.mem.write<uint32_t>(out, copy);
    } else if (result == 0) {
        c.mem.write<uint32_t>(out, uint32_t(value));
    }
    c.ret(uint32_t(result));
}
B32_THUNK(_pcre_config) {
    using Config = int (*)(int, void *);
    static auto config = reinterpret_cast<Config>(pcre("pcre_config"));
    const int what = c.args.i32();
    const GuestAddr out = c.args.ptr();
    uint64_t value = 0;
    const int result = config ? config(what, &value) : -3;
    if (out && result == 0) c.mem.write<uint32_t>(out, uint32_t(value));
    c.ret(uint32_t(result));
}
B32_THUNK(_pcre_version) {
    static auto version = reinterpret_cast<const char *(*)()>(pcre("pcre_version"));
    c.ret(version ? c.rt.internString(version()) : 0);
}
B32_THUNK(_pcre_maketables) { c.ret(c.heap.calloc(1, 1088)); }
B32_THUNK(_pcre_get_stringnumber) {
    static auto number = reinterpret_cast<int (*)(const void *, const char *)>(pcre("pcre_get_stringnumber"));
    void *pattern = patternAt(c.args.u32());
    const GuestAddr name = c.args.ptr();
    c.ret(uint32_t(number && pattern && name ? number(pattern, c.mem.cstr(name)) : -7));
}
// The substrings of a match (pcreapi(3), "Extracting captured substrings by number"): number n is between offsets 2n and 2n + 1. The copies
// end with a zero, and a result is the length, or -6 (PCRE_ERROR_NOMEMORY) or -7 (PCRE_ERROR_NOSUBSTRING).
namespace {
int substringLength(Call &c, GuestAddr offsets, int count, int number, GuestAddr &start) {
    if (!offsets || number < 0 || number >= count) return -7;
    const int32_t from = c.mem.read<int32_t>(offsets + uint32_t(number) * 8), to = c.mem.read<int32_t>(offsets + uint32_t(number) * 8 + 4);
    start += from < 0 ? 0 : uint32_t(from);
    return from < 0 ? 0 : std::max(0, to - from);
}
int stringNumber(uint32_t handle, const char *name) {
    static auto number = reinterpret_cast<int (*)(const void *, const char *)>(pcre("pcre_get_stringnumber"));
    void *pattern = patternAt(handle);
    return number && pattern ? number(pattern, name) : -7;
}
void copySubstring(Call &c, bool named) {
    const uint32_t pattern = named ? c.args.u32() : 0;
    GuestAddr text = c.args.ptr();
    const GuestAddr offsets = c.args.ptr();
    const int count = c.args.i32(), number = named ? stringNumber(pattern, c.mem.cstr(c.args.ptr())) : c.args.i32();
    const GuestAddr buffer = c.args.ptr();
    const int size = c.args.i32(), length = substringLength(c, offsets, count, number, text);
    if (length < 0) return c.ret(uint32_t(length));
    if (!buffer || size < length + 1) return c.ret(uint32_t(-6));
    std::memmove(c.mem.ptr<char>(buffer), c.mem.ptr<char>(text), size_t(length));
    c.mem.write<uint8_t>(buffer + uint32_t(length), 0);
    c.ret(uint32_t(length));
}
void getSubstring(Call &c, bool named) {
    const uint32_t pattern = named ? c.args.u32() : 0;
    GuestAddr text = c.args.ptr();
    const GuestAddr offsets = c.args.ptr();
    const int count = c.args.i32(), number = named ? stringNumber(pattern, c.mem.cstr(c.args.ptr())) : c.args.i32();
    const GuestAddr out = c.args.ptr();
    const int length = substringLength(c, offsets, count, number, text);
    if (length < 0) return c.ret(uint32_t(length));
    const GuestAddr copy = c.heap.calloc(1, uint32_t(length) + 1);
    std::memcpy(c.mem.ptr<char>(copy), c.mem.ptr<char>(text), size_t(length));
    if (out) c.mem.write<uint32_t>(out, copy);
    c.ret(uint32_t(length));
}
void freeCopy(Call &c) {
    if (const GuestAddr copy = c.args.ptr()) c.heap.freeFromGuest(copy);
}
}  // namespace
B32_THUNK(_pcre_copy_substring) { copySubstring(c, false); }
B32_THUNK(_pcre_copy_named_substring) { copySubstring(c, true); }
B32_THUNK(_pcre_get_substring) { getSubstring(c, false); }
B32_THUNK(_pcre_get_named_substring) { getSubstring(c, true); }
B32_THUNK(_pcre_free_substring) { freeCopy(c); }
B32_THUNK(_pcre_free_substring_list) { freeCopy(c); }
// int pcre_get_substring_list(const char *subject, int *offsets, int count, const char ***list): the pointers, a null one, then the texts, in
// one block.
B32_THUNK(_pcre_get_substring_list) {
    const GuestAddr subject = c.args.ptr(), offsets = c.args.ptr();
    const int count = std::clamp(c.args.i32(), 0, 65536);
    const GuestAddr out = c.args.ptr();
    uint32_t size = uint32_t(count + 1) * 4;
    for (int i = 0; i < count; i++) {
        GuestAddr text = subject;
        size += uint32_t(std::max(0, substringLength(c, offsets, count, i, text))) + 1;
    }
    const GuestAddr list = c.heap.calloc(1, size);
    GuestAddr at = list + uint32_t(count + 1) * 4;
    for (int i = 0; i < count; i++) {
        GuestAddr text = subject;
        const int length = std::max(0, substringLength(c, offsets, count, i, text));
        c.mem.write<uint32_t>(list + uint32_t(i) * 4, at);
        std::memcpy(c.mem.ptr<char>(at), c.mem.ptr<char>(text), size_t(length));
        at += uint32_t(length) + 1;
    }
    if (out) c.mem.write<uint32_t>(out, list);
    c.ret(0);
}
// int pcre_get_stringtable_entries(const pcre *, const char *name, char **first, char **last): not served, as if there were no such name.
B32_THUNK(_pcre_get_stringtable_entries) { c.ret(uint32_t(-7)); }
// int pcre_info(const pcre *, int *options, int *firstChar): the older form, which gives the number of groups.
B32_THUNK(_pcre_info) {
    static auto info = reinterpret_cast<int (*)(const void *, const void *, int, void *)>(pcre("pcre_fullinfo"));
    void *pattern = patternAt(c.args.u32());
    const GuestAddr optionsOut = c.args.ptr(), firstOut = c.args.ptr();
    if (!info || !pattern) return c.ret(uint32_t(-2));
    uint64_t options = 0;
    int32_t groups = 0, first = -1;
    info(pattern, nullptr, 0, &options), info(pattern, nullptr, 2, &groups), info(pattern, nullptr, 4, &first);
    if (optionsOut) c.mem.write<uint32_t>(optionsOut, uint32_t(options));
    if (firstOut) c.mem.write<int32_t>(firstOut, first);
    c.ret(uint32_t(groups));
}
// int pcre_refcount(pcre *, int change): the count itself is in the host's pattern.
B32_THUNK(_pcre_refcount) {
    static auto change = reinterpret_cast<int (*)(void *, int)>(pcre("pcre_refcount"));
    void *pattern = patternAt(c.args.u32());
    c.ret(uint32_t(change && pattern ? change(pattern, c.args.i32()) : -2));
}
// int pcre_dfa_exec(const pcre *, const pcre_extra *, const char *, int length, int start, int options, int *offsets, int count, int *workspace,
//                   int workspaceCount)
B32_THUNK(_pcre_dfa_exec) {
    using Exec = int (*)(const void *, const void *, const char *, int, int, int, int *, int, int *, int);
    static auto exec = reinterpret_cast<Exec>(pcre("pcre_dfa_exec"));
    void *pattern = patternAt(c.args.u32());
    c.args.u32();
    const GuestAddr subject = c.args.ptr();
    const int length = c.args.i32(), start = c.args.i32(), options = c.args.i32();
    const GuestAddr offsetsAt = c.args.ptr();
    const int count = std::clamp(c.args.i32(), 0, 65536);
    c.args.ptr();
    std::vector<int> offsets(size_t(count) + 1, -1), workspace(size_t(std::clamp(c.args.i32(), 1000, 1 << 20)));
    if (!exec || !pattern || !subject) return c.ret(uint32_t(-2));
    const int result = exec(pattern, nullptr, c.mem.ptr<char>(subject), length, start, options, offsets.data(), offsetsAt ? count : 0,
                            workspace.data(), int(workspace.size()));
    for (int i = 0; offsetsAt && i < count; i++) c.mem.write<int32_t>(offsetsAt + uint32_t(i) * 4, offsets[size_t(i)]);
    c.ret(uint32_t(result));
}
// void (*pcre_free)(void *) and void *(*pcre_malloc)(size_t), variables: a program frees a pattern through the first.
B32_THUNK(__b32_pcre_free) {
    const uint32_t handle = c.args.u32();
    if (void *pattern = patternAt(handle)) {
        static auto release = reinterpret_cast<void (**)(void *)>(pcre("pcre_free"));
        forgetHostHandle(pattern);
        if (release && *release) (*release)(pattern);
    } else if (handle && c.mem.isMapped(handle)) {
        c.heap.freeFromGuest(handle);
    }
}
B32_DATA(_pcre_free, 4) { rt.mem().write<uint32_t>(addr, rt.thunks().stubFor("__b32_pcre_free")); }
B32_DATA(_pcre_malloc, 4) { rt.mem().write<uint32_t>(addr, rt.thunks().stubFor("_malloc")); }
B32_DATA(_pcre_callout, 4) {}
B32_DATA(_pcre_stack_malloc, 4) { rt.mem().write<uint32_t>(addr, rt.thunks().stubFor("_malloc")); }
B32_DATA(_pcre_stack_free, 4) { rt.mem().write<uint32_t>(addr, rt.thunks().stubFor("_free")); }
