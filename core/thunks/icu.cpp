// ICU's regular expressions (libicucore's uregex_*), which Xcode 3's editor uses to color source.
//
// A guest regex is a handle for the host's; its pattern and text are copied out of guest memory
// (UTF-16 in the guest's byte order), and the copy of the text lives as long as ICU searches it.
// Status codes go in and out through the guest's UErrorCode, as ICU's functions take it.

#include "Thunks.h"

#include "core/Log.h"
#include "core/Runtime.h"

#include <unicode/uregex.h>

#include <algorithm>
#include <cmath>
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
