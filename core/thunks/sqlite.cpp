// SQLite on the host's libsqlite3. Database and statement pointers are guest
// handles; text read from a statement is copied into guest memory that stays
// valid until the statement steps, resets or is finalized, as SQLite promises.

#include "CTable.h"
#include "Thunks.h"
#include "core/Log.h"
#include "core/Runtime.h"

#include <dlfcn.h>
#include <sqlite3.h>

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace {

std::mutex lock;
std::unordered_map<sqlite3_stmt *, std::vector<GuestAddr>> columnText;  // guest copies per statement

uint32_t handleFor(void *p) { return hostHandle(p); }
template <typename T> T *object(uint32_t h) { return static_cast<T *>(hostPointer(h)); }

void releaseText(Call &c, sqlite3_stmt *stmt) {
    std::lock_guard guard(lock);
    auto it = columnText.find(stmt);
    if (it == columnText.end()) return;
    for (GuestAddr a : it->second) c.heap.free(a);
    columnText.erase(it);
}

void forget(void *p) { forgetHostHandle(p); }

}  // namespace

// int sqlite3_open(const char *filename, sqlite3 **ppDb)
B32_THUNK(_sqlite3_open) {
    const char *path = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    sqlite3 *db = nullptr;
    int rc = sqlite3_open(path, &db);
    c.mem.write<uint32_t>(out, handleFor(db));
    if (rc != SQLITE_OK) log("sqlite3_open(%s) failed: %s", path, db ? sqlite3_errmsg(db) : "?");
    c.ret(uint32_t(rc));
}

// int sqlite3_open_v2(const char *filename, sqlite3 **ppDb, int flags, const char *zVfs)
B32_THUNK(_sqlite3_open_v2) {
    const char *path = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    int flags = c.args.i32();
    GuestAddr vfs = c.args.ptr();
    sqlite3 *db = nullptr;
    int rc = sqlite3_open_v2(path, &db, flags, vfs ? c.mem.cstr(vfs) : nullptr);
    c.mem.write<uint32_t>(out, handleFor(db));
    if (rc != SQLITE_OK) log("sqlite3_open_v2(%s) failed: %s", path, db ? sqlite3_errmsg(db) : "?");
    c.ret(uint32_t(rc));
}

B32_THUNK(_sqlite3_close) {
    sqlite3 *db = object<sqlite3>(c.args.u32());
    int rc = sqlite3_close(db);
    if (rc == SQLITE_OK) forget(db);
    c.ret(uint32_t(rc));
}

// int sqlite3_prepare_v2(sqlite3 *, const char *sql, int nByte, sqlite3_stmt **, const char **tail),
// and the legacy sqlite3_prepare with the same arguments.
namespace {
using Prepare = int (*)(sqlite3 *, const char *, int, sqlite3_stmt **, const char **);
void prepare(Call &c, Prepare function, const char *name) {
    sqlite3 *db = object<sqlite3>(c.args.u32());
    GuestAddr sql = c.args.ptr();
    int bytes = c.args.i32();
    GuestAddr outStmt = c.args.ptr();
    GuestAddr outTail = c.args.ptr();
    sqlite3_stmt *stmt = nullptr;
    const char *tail = nullptr;
    int rc = function(db, c.mem.cstr(sql), bytes, &stmt, &tail);
    if (outStmt) c.mem.write<uint32_t>(outStmt, handleFor(stmt));
    // The tail points into the guest's own SQL string.
    if (outTail) c.mem.write<uint32_t>(outTail, tail ? c.mem.guestAddrOf(tail) : 0);
    if (rc != SQLITE_OK) log("%s failed: %s", name, sqlite3_errmsg(db));
    c.ret(uint32_t(rc));
}
}  // namespace
B32_THUNK(_sqlite3_prepare_v2) { prepare(c, sqlite3_prepare_v2, "sqlite3_prepare_v2"); }
B32_THUNK(_sqlite3_prepare) { prepare(c, sqlite3_prepare, "sqlite3_prepare"); }

B32_THUNK(_sqlite3_step) {
    sqlite3_stmt *stmt = object<sqlite3_stmt>(c.args.u32());
    releaseText(c, stmt);
    c.ret(uint32_t(sqlite3_step(stmt)));
}

B32_THUNK(_sqlite3_reset) {
    sqlite3_stmt *stmt = object<sqlite3_stmt>(c.args.u32());
    releaseText(c, stmt);
    c.ret(uint32_t(sqlite3_reset(stmt)));
}

B32_THUNK(_sqlite3_finalize) {
    sqlite3_stmt *stmt = object<sqlite3_stmt>(c.args.u32());
    releaseText(c, stmt);
    forget(stmt);
    c.ret(uint32_t(sqlite3_finalize(stmt)));
}

// const unsigned char *sqlite3_column_text(sqlite3_stmt *, int iCol)
B32_THUNK(_sqlite3_column_text) {
    sqlite3_stmt *stmt = object<sqlite3_stmt>(c.args.u32());
    int column = c.args.i32();
    const unsigned char *text = sqlite3_column_text(stmt, column);
    if (!text) {
        c.ret(0);
        return;
    }
    int length = sqlite3_column_bytes(stmt, column);
    GuestAddr copy = c.heap.alloc(uint32_t(length + 1));
    c.mem.copyIn(copy, text, uint32_t(length + 1));
    {
        std::lock_guard guard(lock);
        columnText[stmt].push_back(copy);
    }
    c.ret(copy);
}

// int sqlite3_bind_text(sqlite3_stmt *, int, const char *, int n, void (*destructor)(void *))
// SQLite gets its own copy; a guest destructor runs as soon as it's done.
B32_THUNK(_sqlite3_bind_text) {
    sqlite3_stmt *stmt = object<sqlite3_stmt>(c.args.u32());
    int index = c.args.i32();
    GuestAddr text = c.args.ptr();
    int length = c.args.i32();
    GuestAddr destructor = c.args.ptr();
    int rc = sqlite3_bind_text(stmt, index, text ? c.mem.cstr(text) : nullptr, length, SQLITE_TRANSIENT);
    if (destructor && destructor != 0xffffffff) c.cpu.call(destructor, {text});
    c.ret(uint32_t(rc));
}

// const void *sqlite3_column_blob(sqlite3_stmt *, int): copied like text.
B32_THUNK(_sqlite3_column_blob) {
    sqlite3_stmt *stmt = object<sqlite3_stmt>(c.args.u32());
    int column = c.args.i32();
    const void *blob = sqlite3_column_blob(stmt, column);
    if (!blob) {
        c.ret(0);
        return;
    }
    int length = sqlite3_column_bytes(stmt, column);
    GuestAddr copy = c.heap.alloc(uint32_t(std::max(length, 1)));
    c.mem.copyIn(copy, blob, uint32_t(length));
    {
        std::lock_guard guard(lock);
        columnText[stmt].push_back(copy);
    }
    c.ret(copy);
}

B32_THUNK(_sqlite3_column_int64) {
    sqlite3_stmt *stmt = object<sqlite3_stmt>(c.args.u32());
    c.ret64(uint64_t(sqlite3_column_int64(stmt, c.args.i32())));
}

// int sqlite3_bind_int64(sqlite3_stmt *, int, sqlite3_int64)
B32_THUNK(_sqlite3_bind_int64) {
    sqlite3_stmt *stmt = object<sqlite3_stmt>(c.args.u32());
    int index = c.args.i32();
    c.ret(uint32_t(sqlite3_bind_int64(stmt, index, int64_t(c.args.u64()))));
}

// int sqlite3_bind_blob(sqlite3_stmt *, int, const void *, int n, void (*destructor)(void *))
B32_THUNK(_sqlite3_bind_blob) {
    sqlite3_stmt *stmt = object<sqlite3_stmt>(c.args.u32());
    int index = c.args.i32();
    GuestAddr blob = c.args.ptr();
    int length = c.args.i32();
    GuestAddr destructor = c.args.ptr();
    int rc = sqlite3_bind_blob(stmt, index, blob ? c.mem.ptr<void>(blob) : nullptr, length, SQLITE_TRANSIENT);
    if (destructor && destructor != 0xffffffff) c.cpu.call(destructor, {blob});
    c.ret(uint32_t(rc));
}

// void *sqlite3_trace(sqlite3 *, void (*xTrace)(void *, const char *), void *arg) (10.5 sqlite3.h): the guest's
// function is called with each statement's text, copied into guest memory for the call; the previous arg is
// returned (X-Moto sets one).
namespace {
struct Trace {
    GuestAddr function = 0, arg = 0;
    Runtime *rt = nullptr;
};
std::unordered_map<sqlite3 *, Trace> traces;
void traceStatement(void *data, const char *sql) {
    auto *db = static_cast<sqlite3 *>(data);
    Trace t;
    {
        std::lock_guard guard(lock);
        auto it = traces.find(db);
        if (it == traces.end()) return;
        t = it->second;
    }
    if (!t.function || !sql) return;
    GuestHeap &heap = t.rt->heap();
    uint32_t length = uint32_t(std::strlen(sql) + 1);
    GuestAddr copy = heap.alloc(length);
    t.rt->mem().copyIn(copy, sql, length);
    Runtime::threadCpu().call(t.function, {t.arg, copy});
    heap.free(copy);
}
}  // namespace
B32_THUNK(_sqlite3_trace) {
    sqlite3 *db = object<sqlite3>(c.args.u32());
    GuestAddr function = c.args.ptr(), arg = c.args.ptr();
    GuestAddr previous = 0;
    {
        std::lock_guard guard(lock);
        previous = traces[db].arg;
        if (function) traces[db] = {function, arg, &c.rt};
        else traces.erase(db);
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (db) sqlite3_trace(db, function ? traceStatement : nullptr, db);
#pragma clang diagnostic pop
    c.ret(previous);
}
// int sqlite3_exec(sqlite3 *, const char *sql, int (*callback)(void *, int, char **, char **),
//                  void *arg, char **errmsg): each row's strings are copied into
// guest memory for the guest callback.
B32_THUNK(_sqlite3_exec) {
    sqlite3 *db = object<sqlite3>(c.args.u32());
    const char *sql = c.mem.cstr(c.args.ptr());
    struct Exec {
        Call *c;
        GuestAddr callback, arg;
    } exec{&c, c.args.ptr(), c.args.ptr()};
    GuestAddr errmsgOut = c.args.ptr();
    auto row = [](void *data, int count, char **values, char **names) -> int {
        auto *e = static_cast<Exec *>(data);
        if (!e->callback) return 0;
        Call &c = *e->c;
        std::vector<GuestAddr> copies;
        auto copy = [&](const char *s) {
            if (!s) return GuestAddr(0);
            GuestAddr g = c.heap.alloc(uint32_t(std::strlen(s) + 1));
            c.mem.copyIn(g, s, std::strlen(s) + 1);
            copies.push_back(g);
            return g;
        };
        GuestAddr guestValues = c.heap.calloc(uint32_t(std::max(count, 1)), 4);
        GuestAddr guestNames = c.heap.calloc(uint32_t(std::max(count, 1)), 4);
        for (int i = 0; i < count; i++) {
            c.mem.write<uint32_t>(guestValues + uint32_t(i) * 4, copy(values[i]));
            c.mem.write<uint32_t>(guestNames + uint32_t(i) * 4, copy(names[i]));
        }
        auto result = int32_t(c.cpu.call(e->callback, {e->arg, uint32_t(count), guestValues, guestNames}));
        for (GuestAddr g : copies) c.heap.free(g);
        c.heap.free(guestValues);
        c.heap.free(guestNames);
        return result;
    };
    char *errmsg = nullptr;
    int rc = sqlite3_exec(db, sql, row, &exec, errmsgOut ? &errmsg : nullptr);
    if (errmsgOut) {
        // Freed by the guest with sqlite3_free, which frees guest heap memory.
        GuestAddr copy = 0;
        if (errmsg) {
            copy = c.heap.alloc(uint32_t(std::strlen(errmsg) + 1));
            c.mem.copyIn(copy, errmsg, std::strlen(errmsg) + 1);
            sqlite3_free(errmsg);
        }
        c.mem.write<uint32_t>(errmsgOut, copy);
    }
    c.ret(uint32_t(rc));
}

B32_THUNK(_sqlite3_free) { c.heap.free(c.args.ptr()); }

// char *sqlite3_mprintf(const char *format, ...): printf with SQLite's conversions too, %q (a string with each '
// doubled), %Q (the same in quotes) and %w (each " doubled), (NULL) for a null %q or %w and NULL for %Q as the host's
// gives, and %z (a string, then freed). The result is on the guest heap, freed by the guest with sqlite3_free
// (Treble Cat's scores). Width and precision apply to the plain conversions only.
B32_THUNK(_sqlite3_mprintf) {
    const char *format = c.mem.cstr(c.args.ptr());
    c.args.beginVarArgs();
    std::string out;
    auto append = [&](const std::string &spec, auto value) {
        int n = std::snprintf(nullptr, 0, spec.c_str(), value);
        if (n <= 0) return;
        std::string piece(size_t(n) + 1, '\0');
        std::snprintf(piece.data(), piece.size(), spec.c_str(), value);
        out.append(piece.c_str(), size_t(n));
    };
    for (const char *p = format; *p;) {
        if (*p != '%') {
            out += *p++;
            continue;
        }
        p++;
        std::string spec = "%";
        while (*p && std::strchr("-+ #0!,", *p)) {
            if (*p != '!' && *p != ',') spec += *p;  // SQLite's own flags: alternate float form, thousands
            p++;
        }
        auto number = [&] {
            if (*p == '*') {
                p++;
                spec += std::to_string(c.args.i32());
                return;
            }
            while (*p >= '0' && *p <= '9') spec += *p++;
        };
        number();
        if (*p == '.') {
            spec += *p++;
            number();
        }
        bool wide = false;
        while (*p && std::strchr("hlqjztL", *p)) {
            if (*p == 'q' || *p == 'j' || (*p == 'l' && p[1] == 'l')) {
                wide = true;
                if (*p == 'l') p++;
            }
            p++;
        }
        char conv = *p ? *p++ : '\0';
        switch (conv) {
        case '%': out += '%'; break;
        case 'd': case 'i': case 'u': case 'x': case 'X': case 'o':
            if (wide) append(spec + "ll" + conv, (long long)c.args.u64());
            else append(spec + conv, c.args.i32());
            break;
        case 'c': append(spec + 'c', c.args.i32()); break;
        case 'f': case 'e': case 'E': case 'g': case 'G': append(spec + conv, c.args.f64()); break;
        case 'p': append("%#x", c.args.u32()); break;
        case 's': case 'z': {
            GuestAddr s = c.args.ptr();
            append(spec + 's', s ? c.mem.cstr(s) : "");
            if (conv == 'z' && s) c.heap.free(s);
            break;
        }
        case 'q': case 'Q': case 'w': {
            GuestAddr s = c.args.ptr();
            if (!s) {
                out += conv == 'Q' ? "NULL" : "(NULL)";
                break;
            }
            char quote = conv == 'w' ? '"' : '\'';
            if (conv == 'Q') out += '\'';
            for (const char *t = c.mem.cstr(s); *t; t++) {
                out += *t;
                if (*t == quote) out += quote;
            }
            if (conv == 'Q') out += '\'';
            break;
        }
        case 'n': c.args.ptr(); break;
        default: break;
        }
    }
    GuestAddr result = c.heap.alloc(uint32_t(out.size() + 1));
    c.mem.copyIn(result, out.c_str(), out.size() + 1);
    c.ret(result);
}

// const char *sqlite3_column_name(sqlite3_stmt *, int): copied like text.
B32_THUNK(_sqlite3_column_name) {
    sqlite3_stmt *stmt = object<sqlite3_stmt>(c.args.u32());
    const char *name = sqlite3_column_name(stmt, c.args.i32());
    if (!name) {
        c.ret(0);
        return;
    }
    GuestAddr copy = c.heap.alloc(uint32_t(std::strlen(name) + 1));
    c.mem.copyIn(copy, name, std::strlen(name) + 1);
    {
        std::lock_guard guard(lock);
        columnText[stmt].push_back(copy);
    }
    c.ret(copy);
}

B32_THUNK(_sqlite3_last_insert_rowid) { c.ret64(uint64_t(sqlite3_last_insert_rowid(object<sqlite3>(c.args.u32())))); }
B32_THUNK(_sqlite3_libversion) { c.ret(c.rt.internString(sqlite3_libversion())); }

// sqlite3_stmt *sqlite3_next_stmt(sqlite3 *, sqlite3_stmt *)
B32_THUNK(_sqlite3_next_stmt) {
    sqlite3 *db = object<sqlite3>(c.args.u32());
    uint32_t after = c.args.u32();
    sqlite3_stmt *next = sqlite3_next_stmt(db, after ? object<sqlite3_stmt>(after) : nullptr);
    c.ret(next ? handleFor(next) : 0);
}

// Guest SQL functions (X-Moto registers its own): sqlite3_create_function(sqlite3 *, const char *name, int nArg,
// int encoding, void *userData, xFunc, xStep, xFinal). A scalar function (xFunc) is called through a host function
// with the context and the argument values as handles, which sqlite3_value_* and sqlite3_result_* take; text read
// from a value is copied into guest memory that lasts until the function returns. Aggregates (xStep, xFinal) are
// not bridged: registering one reports success and a query that uses it fails.
namespace {
struct GuestFunction {
    Runtime *rt;
    GuestAddr function, userData;
};
thread_local std::vector<GuestAddr> *valueText = nullptr;  // the copies made during the guest function running now
void callGuestFunction(sqlite3_context *context, int count, sqlite3_value **values) {
    auto *f = static_cast<GuestFunction *>(sqlite3_user_data(context));
    Runtime &rt = *f->rt;
    GuestAddr array = rt.heap().calloc(uint32_t(std::max(count, 1)), 4);
    for (int i = 0; i < count; i++) rt.mem().write<uint32_t>(array + uint32_t(i) * 4, hostHandle(values[i]));
    std::vector<GuestAddr> copies, *outer = valueText;
    valueText = &copies;
    Runtime::threadCpu().call(f->function, {hostHandle(context), uint32_t(count), array});
    valueText = outer;
    for (GuestAddr g : copies) rt.heap().free(g);
    for (int i = 0; i < count; i++) forgetHostHandle(values[i]);
    forgetHostHandle(context);
    rt.heap().free(array);
}
}  // namespace
B32_THUNK(_sqlite3_create_function) {
    sqlite3 *db = object<sqlite3>(c.args.u32());
    std::string name = c.mem.cstr(c.args.ptr());
    int count = c.args.i32(), encoding = c.args.i32();
    GuestAddr userData = c.args.ptr(), function = c.args.ptr(), step = c.args.ptr(), final = c.args.ptr();
    if (!function) {
        if (step || final) log("sqlite3_create_function(%s): guest aggregate functions aren't supported", name.c_str());
        else sqlite3_create_function(db, name.c_str(), count, encoding, nullptr, nullptr, nullptr, nullptr);
        return c.ret(SQLITE_OK);
    }
    auto *f = new GuestFunction{&c.rt, function, userData};
    c.ret(uint32_t(sqlite3_create_function_v2(db, name.c_str(), count, encoding, f, callGuestFunction, nullptr, nullptr,
                                              [](void *p) { delete static_cast<GuestFunction *>(p); })));
}
// void *sqlite3_user_data(sqlite3_context *): the guest's own pointer.
B32_THUNK(_sqlite3_user_data) {
    auto *context = object<sqlite3_context>(c.args.u32());
    auto *f = context ? static_cast<GuestFunction *>(sqlite3_user_data(context)) : nullptr;
    c.ret(f ? f->userData : 0);
}
// const unsigned char *sqlite3_value_text(sqlite3_value *)
B32_THUNK(_sqlite3_value_text) {
    auto *value = object<sqlite3_value>(c.args.u32());
    const unsigned char *text = value ? sqlite3_value_text(value) : nullptr;
    if (!text) return c.ret(0);
    uint32_t length = uint32_t(std::strlen(reinterpret_cast<const char *>(text)) + 1);
    GuestAddr copy = c.heap.alloc(length);
    c.mem.copyIn(copy, text, length);
    if (valueText) valueText->push_back(copy);
    c.ret(copy);
}
// void sqlite3_result_text(sqlite3_context *, const char *, int n, void (*destructor)(void *)): SQLite takes a copy;
// a guest destructor runs at once.
B32_THUNK(_sqlite3_result_text) {
    auto *context = object<sqlite3_context>(c.args.u32());
    GuestAddr text = c.args.ptr();
    int n = c.args.i32();
    GuestAddr destructor = c.args.ptr();
    if (!context) return;
    if (!text) sqlite3_result_null(context);
    else sqlite3_result_text(context, c.mem.ptr<char>(text), n, SQLITE_TRANSIENT);
    if (destructor && destructor != 0xffffffff) c.cpu.call(destructor, {text});
}
// int sqlite3_get_table(sqlite3 *, const char *sql, char ***result, int *rows, int *columns, char **errmsg) and
// sqlite3_free_table(char **): the table copied into one guest block, the column count before the pointers, the
// strings after them.
B32_THUNK(_sqlite3_get_table) {
    sqlite3 *db = object<sqlite3>(c.args.u32());
    const char *sql = c.mem.cstr(c.args.ptr());
    GuestAddr resultOut = c.args.ptr(), rowsOut = c.args.ptr(), columnsOut = c.args.ptr(), errmsgOut = c.args.ptr();
    char **table = nullptr, *errmsg = nullptr;
    int rows = 0, columns = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    int rc = sqlite3_get_table(db, sql, &table, &rows, &columns, errmsgOut ? &errmsg : nullptr);
#pragma clang diagnostic pop
    GuestAddr guest = 0;
    if (table) {
        uint32_t cells = uint32_t((rows + 1) * columns), bytes = 4 + cells * 4;
        for (uint32_t i = 0; i < cells; i++) if (table[i]) bytes += uint32_t(std::strlen(table[i]) + 1);
        GuestAddr block = c.heap.calloc(1, bytes);
        guest = block + 4;
        uint32_t text = guest + cells * 4;
        for (uint32_t i = 0; i < cells; i++) {
            if (!table[i]) continue;
            uint32_t length = uint32_t(std::strlen(table[i]) + 1);
            c.mem.copyIn(text, table[i], length);
            c.mem.write<uint32_t>(guest + i * 4, text);
            text += length;
        }
        sqlite3_free_table(table);
    }
    if (resultOut) c.mem.write<uint32_t>(resultOut, guest);
    if (rowsOut) c.mem.write<int32_t>(rowsOut, rows);
    if (columnsOut) c.mem.write<int32_t>(columnsOut, columns);
    if (errmsgOut) {
        GuestAddr copy = 0;
        if (errmsg) {
            copy = c.heap.alloc(uint32_t(std::strlen(errmsg) + 1));
            c.mem.copyIn(copy, errmsg, std::strlen(errmsg) + 1);
            sqlite3_free(errmsg);
        }
        c.mem.write<uint32_t>(errmsgOut, copy);
    }
    c.ret(uint32_t(rc));
}
B32_THUNK(_sqlite3_free_table) {
    GuestAddr table = c.args.ptr();
    if (table) c.heap.free(table - 4);
}

B32_THUNK(_sqlite3_errmsg) {
    sqlite3 *db = object<sqlite3>(c.args.u32());
    c.ret(c.rt.internString(sqlite3_errmsg(db)));
}

namespace {
void *sqliteLibrary() { return RTLD_DEFAULT; }

constexpr CFunction kSqlite[] = {
    {"sqlite3_column_int", "i:hi"}, {"sqlite3_column_double", "d:hi"}, {"sqlite3_column_count", "i:h"},
    {"sqlite3_column_type", "i:hi"}, {"sqlite3_column_bytes", "i:hi"}, {"sqlite3_bind_int", "i:hii"},
    {"sqlite3_bind_double", "i:hid"}, {"sqlite3_bind_null", "i:hi"}, {"sqlite3_clear_bindings", "i:h"},
    {"sqlite3_changes", "i:h"}, {"sqlite3_errcode", "i:h"},
    {"sqlite3_bind_parameter_count", "i:h"}, {"sqlite3_bind_parameter_index", "i:hp"},
    {"sqlite3_busy_timeout", "i:hi"}, {"sqlite3_data_count", "i:h"}, {"sqlite3_threadsafe", "i:"},
    // A guest SQL function's values and result (see sqlite3_create_function).
    {"sqlite3_value_int", "i:h"}, {"sqlite3_value_double", "d:h"}, {"sqlite3_value_int64", "q:h"},
    {"sqlite3_value_type", "i:h"}, {"sqlite3_value_bytes", "i:h"}, {"sqlite3_result_int", "v:hi"},
    {"sqlite3_result_double", "v:hd"}, {"sqlite3_result_int64", "v:hq"}, {"sqlite3_result_null", "v:h"},
};
}  // namespace

B32_C_FUNCTIONS(kSqlite, sqliteLibrary);
