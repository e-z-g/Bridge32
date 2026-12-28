#include "Thunks.h"
#include "CTable.h"

#include <dlfcn.h>
#include <algorithm>
#include <cstring>
#include <set>

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/arch/Arch.h"
#include "core/mem/Layout.h"

#include <cstdlib>
#include <cstring>

namespace b32::gl {
std::atomic<int> listPairs{0};  // display lists being compiled with a pair of glBegin and glEnd open (retina.mm)
void (*callInListPair)(const char *name) = nullptr;
}  // namespace b32::gl
namespace b32 {

std::unordered_map<std::string, ThunkFn> &ThunkRegistry::all() {
    static std::unordered_map<std::string, ThunkFn> registry;
    return registry;
}

namespace {
// $LDBL128: the 10.4 PowerPC variants of the printf and scanf families that take a 128-bit long double.
const char *const kVariantSuffixes[] = {"$UNIX2003", "$INODE64", "$NOCANCEL", "$DARWIN_EXTSN", "$1050", "$1060", "$1070", "$LDBL128"};

// Removes the variant suffixes from `symbol`, keeping $INODE64 when asked.
std::string withoutVariants(std::string symbol, bool keepInode64) {
    for (bool changed = true; changed;) {
        changed = false;
        for (const char *suffix : kVariantSuffixes) {
            if (keepInode64 && std::strcmp(suffix, "$INODE64") == 0) continue;
            size_t at = symbol.find(suffix);
            if (at == std::string::npos) continue;
            symbol.erase(at, std::strlen(suffix));
            changed = true;
        }
    }
    return symbol;
}
}  // namespace

std::string baseSymbol(const std::string &symbol) { return withoutVariants(symbol, false); }

std::vector<std::pair<std::string, ThunkFn>> &ThunkPrefix::all() {
    static std::vector<std::pair<std::string, ThunkFn>> prefixes;
    return prefixes;
}

ThunkFn ThunkRegistry::find(const std::string &symbol) {
    for (const auto &[prefix, fn] : ThunkPrefix::all())
        if (symbol.rfind(prefix, 0) == 0) return fn;
    auto &registry = all();
    auto it = registry.find(symbol);
    if (it == registry.end()) it = registry.find(withoutVariants(symbol, true));
    if (it == registry.end()) it = registry.find(baseSymbol(symbol));
    if (it != registry.end()) return it->second;
    auto &generated = fallback();
    it = generated.find(symbol);
    if (it == generated.end()) it = generated.find(baseSymbol(symbol));
    if (it != generated.end()) return it->second;
    // A universal procedure pointer is the procedure itself outside CFM: New...UPP(procedure) gives it back, and
    // Dispose...UPP frees nothing.
    size_t n = symbol.size();
    if (n > 7 && !symbol.compare(n - 3, 3, "UPP")) {
        if (!symbol.compare(0, 4, "_New")) return [](Call &c) { c.ret(c.args.ptr()); };
        if (!symbol.compare(0, 8, "_Dispose")) return [](Call &) {};
    }
    return nullptr;
}

std::unordered_map<std::string, ThunkFn> &ThunkRegistry::fallback() {
    static std::unordered_map<std::string, ThunkFn> table;
    return table;
}

StructResult::StructResult(Call &c, uint32_t size) : c_(c), inMemory_(arch::structReturnedInMemory(size)) {
    addr_ = inMemory_ ? c.args.ptr() : c.heap.calloc(1, 8);
}

StructResult::~StructResult() {
    if (inMemory_) {
        c_.cpu.popStructPointer();
        return;
    }
    c_.cpu.setResult64(c_.mem.read<uint64_t>(addr_));
    c_.heap.free(addr_);
}

ThunkTable::ThunkTable(GuestMemory &mem) : mem_(mem) {
    mem_.map(layout::kStubBase, layout::kStubRegionSize);
    // The sentinel is the first page after the stubs.
    mem_.map(layout::kSentinel, GuestMemory::kPageSize);
    arch::writeSentinel(mem_, layout::kSentinel);
}

// The GL calls that only set state or pass a vertex: a program makes hundreds for each object it draws (Unity 3 sets
// every shader value with a call: A Slower Speed of Light made 200,000 GL calls a second, half its calls). Drawing,
// uploads and queries are not here, since they can wait for the graphics processor. Only calls of the table
// (CTable.mm) count: one with a thunk written by hand may do more.
static bool glStateCall(const std::string &symbol) {
#if defined(B32_GUEST_I386)
    if (symbol.compare(0, 3, "_gl")) return false;
    static const std::set<std::string> names = {
        "ProgramLocalParameter4f", "ProgramLocalParameter4fv", "ProgramLocalParameters4fv", "ProgramEnvParameter4f",
        "ProgramEnvParameter4fv", "ProgramEnvParameters4fv", "BindProgram", "MatrixMode", "LoadMatrixf", "LoadMatrixd",
        "MultMatrixf", "MultMatrixd", "LoadIdentity", "PushMatrix", "PopMatrix", "Translatef", "Translated", "Rotatef",
        "Rotated", "Scalef", "Scaled", "ActiveTexture", "BindBuffer", "BindTexture", "Enable", "Disable", "BlendFunc",
        "BlendFuncSeparate", "BlendEquation", "DepthMask", "DepthFunc", "AlphaFunc", "ColorMask", "CullFace",
        "FrontFace", "ShadeModel", "StencilFunc", "StencilOp", "StencilMask", "PolygonOffset", "TexEnvi", "TexEnvf",
        "TexEnvfv", "TexEnviv", "TexGeni", "TexGenfv", "Materialf", "Materialfv", "Lightf", "Lightfv", "Fogf", "Fogfv",
        "Fogi", "Color3f", "Color3fv", "Color3ub", "Color4f", "Color4fv", "Color4ub", "Color4ubv", "Normal3f",
        "Normal3fv", "TexCoord2f", "TexCoord2fv", "TexCoord2i", "MultiTexCoord2f", "MultiTexCoord2fv", "Vertex2f",
        "Vertex2fv", "Vertex2i", "Vertex2d", "Vertex3f", "Vertex3fv", "Vertex3d", "Begin", "UseProgram",
        "UseProgramObject", "Uniform1f", "Uniform2f", "Uniform3f", "Uniform4f", "Uniform1i", "Uniform1fv", "Uniform2fv",
        "Uniform3fv", "Uniform4fv", "Uniform1iv", "UniformMatrix3fv", "UniformMatrix4fv", "VertexPointer",
        "TexCoordPointer", "ColorPointer", "VertexAttribPointer", "EnableVertexAttribArray", "DisableVertexAttribArray",
    };
    std::string name = symbol.substr(3);
    if (name.size() > 3 && (!name.compare(name.size() - 3, 3, "ARB") || !name.compare(name.size() - 3, 3, "EXT")))
        name.resize(name.size() - 3);
    return names.count(name) && ThunkRegistry::find(symbol) == cTableThunk();
#else
    (void)symbol;
    return false;
#endif
}

// Calls served from inside the emulator, without leaving it (arch::writeThunkStub's inHook): leaving and entering
// again cost more than the call itself, and a game makes millions a second (Shank 2's strcmp, memcmp, gettimeofday,
// memmove, malloc and free were most of its main thread's time). Only short calls that never block (a thread waiting
// there counts as running guest code, and a suspend would wait for it), never run guest code, never move the PC and
// never throw. A call that does so only at times has a check first (HookTry) and goes to its ordinary stub then.
// B32_HOOK_CALLS=0 serves every call by leaving the emulator, as before.
static bool servedInHook(const std::string &symbol) {
    static const bool on = [] {
        const char *v = getenv("B32_HOOK_CALLS");
        return !v || strcmp(v, "0") != 0;
    }();
    static const std::set<std::string> names = {
        "_strcmp", "_strncmp", "_memcmp", "_memmove", "_memcpy", "_memset", "_bzero", "_strlen", "_strchr",
        "_memchr", "_strcpy", "_strncpy", "_malloc", "_free", "_calloc", "_realloc", "_gettimeofday",
        "_mach_absolute_time", "_pthread_getspecific", "_pthread_self",
        // Torque's string table hashes each name through __tolower, a character at a time, and its mutexes ask
        // pthread_self and pthread_equal on each lock: two million calls a second in The Cat and the Coup.
        "___tolower", "___toupper", "_tolower", "_toupper", "_pthread_equal", "_atoi", "_strcat",
        // Unity's: its reference counts, its locks and its scripts' mathematics.
        "_OSAtomicAdd32", "_OSAtomicAdd32Barrier", "_OSAtomicIncrement32", "_OSAtomicIncrement32Barrier",
        "_OSAtomicDecrement32", "_OSAtomicDecrement32Barrier", "_OSAtomicAnd32", "_OSAtomicAnd32Barrier",
        "_OSAtomicOr32", "_OSAtomicOr32Barrier", "_OSAtomicCompareAndSwap32", "_OSAtomicCompareAndSwap32Barrier",
        "_OSAtomicCompareAndSwapPtr", "_OSAtomicCompareAndSwapPtrBarrier", "_OSAtomicCompareAndSwapInt",
        "_OSAtomicCompareAndSwapIntBarrier", "_OSAtomicCompareAndSwapLong", "_OSAtomicCompareAndSwapLongBarrier",
        "_OSMemoryBarrier", "_OSSpinLockTry", "_OSSpinLockUnlock", "_pthread_mutex_lock", "_pthread_mutex_trylock",
        "_pthread_mutex_unlock", "_sinf", "_cosf", "_tanf", "_asinf", "_acosf", "_atanf", "_atan2f", "_sqrtf",
        "_floorf", "_ceilf", "_powf", "_fmodf", "_expf", "_logf", "_sin", "_cos", "_tan", "_asin", "_acos", "_atan",
        "_atan2", "_sqrt", "_floor", "_ceil", "_pow", "_fmod", "_exp", "_log",
        // Python's: errno around each piece of arithmetic, its checks of a result, and the signal its interpreter lock
        // gives as it is let go. A third of the calls Intestinvaders makes in a race.
        "___error", "_modf", "_finite", "___isfinited", "___isnand", "___isinfd", "_isnan", "_isinf", "_hypot", "_ldexp",
        "_frexp", "_fabs", "_rint", "_strrchr", "_strcasecmp", "_pthread_cond_signal",
    };
    return on && arch::kServesInHook && (names.count(symbol) || glStateCall(symbol));
}

// The entry's check before it is served in the hook, for a call that can't always be.
static HookTry hookTryFor(const std::string &symbol) {
    if (symbol == "_pthread_mutex_lock") return tryMutexLockInHook;
#if defined(B32_GUEST_I386)
    if (glStateCall(symbol)) return tryGLInHook;
#endif
    return nullptr;
}

GuestAddr ThunkTable::stubFor(const std::string &symbol) {
    std::lock_guard guard(lock_);
    uint32_t count = count_.load(std::memory_order_relaxed);
    auto [it, inserted] = byName_.try_emplace(symbol, count);
    uint32_t index = it->second;
    if (inserted) {
        if ((index + 1) * arch::kThunkStubSize > layout::kStubRegionSize || index / kChunk >= kMaxChunks) fatal("out of thunk stubs");
        if (!chunks_[index / kChunk].load(std::memory_order_relaxed))
            chunks_[index / kChunk].store(new Entry[kChunk], std::memory_order_release);
        Entry *e = entry(index);
        e->name = symbol;
        e->fn = ThunkRegistry::find(symbol);
        bool inHook = e->fn && servedInHook(symbol);
        if (inHook) {
            // The ordinary stub is another entry, right after, with the same thunk. byName_ has only the first.
            uint32_t other = index + 1;
            if ((other + 1) * arch::kThunkStubSize > layout::kStubRegionSize || other / kChunk >= kMaxChunks) fatal("out of thunk stubs");
            if (!chunks_[other / kChunk].load(std::memory_order_relaxed))
                chunks_[other / kChunk].store(new Entry[kChunk], std::memory_order_release);
            Entry *o = entry(other);
            o->name = symbol;
            o->fn = e->fn;
            e->tryInHook = hookTryFor(symbol);
            e->ordinary = layout::kStubBase + other * arch::kThunkStubSize;
            arch::writeThunkStub(mem_, e->ordinary, other, false);
        }
        count_.store(index + (inHook ? 2 : 1), std::memory_order_release);
        arch::writeThunkStub(mem_, layout::kStubBase + index * arch::kThunkStubSize, index, inHook);
    }
    return layout::kStubBase + index * arch::kThunkStubSize;
}

void ThunkTable::dispatch(Runtime &rt, Cpu &cpu, uint32_t index) {
    ThunkFn fn;
    const char *name;
    GuestAddr forward = 0;
    if (index >= count_.load(std::memory_order_acquire)) fatal("trap #0x%x at 0x%08x is not a thunk", index, cpu.pc());
    Entry *e = entry(index);
    // B32_COUNT_THUNKS=n: calls are counted by import, and every n calls (default 2,000,000) the most called are
    // logged with their share: what a program that spends its time in host calls calls.
    static const uint64_t countEvery = [] {
        const char *v = getenv("B32_COUNT_THUNKS");
        return v ? std::max<uint64_t>(10000, std::strtoull(v, nullptr, 0) ? std::strtoull(v, nullptr, 0) : 2000000) : 0;
    }();
    if (countEvery) {
        e->calls.fetch_add(1, std::memory_order_relaxed);
        static std::atomic<uint64_t> total{0};
        if ((total.fetch_add(1, std::memory_order_relaxed) + 1) % countEvery == 0) {
            std::vector<std::pair<uint64_t, uint32_t>> top;
            for (uint32_t i = 0, n = count_.load(std::memory_order_acquire); i < n; i++)
                if (uint64_t c = entry(i)->calls.exchange(0, std::memory_order_relaxed)) top.push_back({c, i});
            std::sort(top.rbegin(), top.rend());
            std::string text;
            for (size_t i = 0; i < top.size() && i < 15; i++)
                text += " " + entry(top[i].second)->name + ":" + std::to_string(top[i].first * 100 / countEvery) + "%";
            log("thunk calls, last %llu:%s", (unsigned long long)countEvery, text.c_str());
        }
    }
    if (cpu.inHook()) {
        // Back to the ordinary stub, in front of the caller's return address: the hook's stub ends with a ret.
        auto leave = [&] {
            cpu.setSp(cpu.sp() - 4);
            mem_.write<uint32_t>(cpu.sp(), e->ordinary);
        };
        if (timerSignalDue()) return leave();
        if (e->tryInHook) {
            Call call{rt, cpu, rt.mem(), rt.heap(), Args(cpu), e->name.c_str(), &e->cache};
            InHook how = e->tryInHook(call);
            if (how == InHook::Leave) return leave();
            if (how == InHook::Done) return;
        }
    } else {
        deliverDueTimerSignal(cpu);
    }
    fn = e->fn;
    name = e->name.c_str();
    forward = e->forward.load(std::memory_order_relaxed);
    // An import nothing served when it was bound may be a guest library's own function: libraries built
    // for a flat namespace name no dependencies, and call into whichever of them loads later. The call
    // goes on to that function, with the stack and registers as the caller left them.
    if (!fn && !forward) {
        forward = rt.lateExport(name);
        if (forward) e->forward.store(forward, std::memory_order_relaxed);
    }
    if (!fn && forward) {
        cpu.jump(forward);
        return;
    }
    if (!fn) {
        // B32_STUB_MISSING=1 logs an unimplemented import and returns 0, to see
        // what a program reaches past its first one (the callee's arguments stay).
        static const bool stub = getenv("B32_STUB_MISSING") != nullptr;
        if (!stub) fatal("missing symbol %s (called from 0x%08x)", name, cpu.returnAddress());
        log("missing symbol %s (called from 0x%08x)", name, cpu.returnAddress());
        Call call{rt, cpu, rt.mem(), rt.heap(), Args(cpu), name};
        call.ret(0);
        return;
    }
    // B32_TRACE_THUNKS=1 logs every import called; any other value, the imports whose names contain one of its
    // comma-separated parts (Update,Inval,WaitNextEvent).
    static const char *trace = getenv("B32_TRACE_THUNKS");
    static const std::vector<std::string> traced = [] {
        std::vector<std::string> parts;
        if (const char *t = getenv("B32_TRACE_THUNKS")) {
            std::string all = t;
            for (size_t at = 0; at <= all.size();) {
                size_t comma = all.find(',', at);
                if (comma == std::string::npos) comma = all.size();
                if (comma > at) parts.push_back(all.substr(at, comma - at));
                at = comma + 1;
            }
        }
        return parts;
    }();
    if (trace) {
        bool hit = !strcmp(trace, "1");
        for (const std::string &part : traced) hit = hit || strstr(name, part.c_str());
        if (hit) log("%s from 0x%08x", name, cpu.returnAddress());
    }
    Call call{rt, cpu, rt.mem(), rt.heap(), Args(cpu), name, &e->cache};
    // B32_WATCH_HOST=address (hex): the guest word there is read before and after each import served here, and a
    // change logged with the import's name and caller: host writes into guest memory, which B32_WATCH_WRITES (the
    // CPU's) doesn't see. Katawa Shoujo's interpreter lock was overwritten this way.
    static const GuestAddr watchHost = [] {
        const char *v = getenv("B32_WATCH_HOST");
        return v ? GuestAddr(std::strtoul(v, nullptr, 16)) : GuestAddr(0);
    }();
    if (gl::listPairs.load(std::memory_order_relaxed) > 0) gl::callInListPair(name);
    if (watchHost && rt.mem().isMapped(watchHost)) {
        GuestAddr ret = cpu.returnAddress();
        uint32_t before = rt.mem().read<uint32_t>(watchHost);
        fn(call);
        uint32_t after = rt.mem().read<uint32_t>(watchHost);
        if (after != before) log("B32_WATCH_HOST: 0x%08x from 0x%08x to 0x%08x in %s from 0x%08x", watchHost, before, after, name, ret);
        return;
    }
    fn(call);
    // B32_GL_ERRORS=1: the error a GL call written by hand raises (the table's calls check theirs, CTable.mm).
    static const bool checkGL = getenv("B32_GL_ERRORS") != nullptr;
    if (checkGL && std::strncmp(name, "_gl", 3) == 0 && std::strcmp(name, "_glGetError") != 0) {
        static auto getError = reinterpret_cast<uint32_t (*)()>(dlsym(RTLD_DEFAULT, "glGetError"));
        if (uint32_t error = getError ? getError() : 0) log("GL error 0x%04x from %s (from 0x%08x)", error, name + 1, cpu.returnAddress());
    }
}

std::string ThunkTable::nameOf(uint32_t index) const {
    return index < count_.load(std::memory_order_acquire) ? entry(index)->name : "";
}

std::vector<std::string> ThunkTable::missing() const {
    std::vector<std::string> names;
    for (uint32_t i = 0, n = count_.load(std::memory_order_acquire); i < n; i++)
        if (!entry(i)->fn) names.push_back(entry(i)->name);
    return names;
}

}  // namespace b32
