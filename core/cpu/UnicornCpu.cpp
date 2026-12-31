#include "UnicornCpu.h"

#include "core/Log.h"
#include "core/arch/Arch.h"
#include "core/mem/Layout.h"

#include <unicorn/unicorn.h>

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <pthread.h>
#include <algorithm>
#include <set>
#include <unordered_map>
#include <vector>
#include <string>

#include <execinfo.h>
#include <signal.h>
#include <unistd.h>

// unicorn-env.patch
extern "C" void *uc_b32_env(uc_engine *uc);
extern "C" const uint8_t *uc_b32_code_pages(uc_engine *uc);

namespace b32 {

namespace {

constexpr int kRegIds[] = {UC_X86_REG_EAX, UC_X86_REG_ECX, UC_X86_REG_EDX, UC_X86_REG_EBX, UC_X86_REG_ESP,
                           UC_X86_REG_EBP, UC_X86_REG_ESI, UC_X86_REG_EDI, UC_X86_REG_EIP, UC_X86_REG_EFLAGS};

void check(uc_err err, const char *what) {
    if (err != UC_ERR_OK) fatal("unicorn: %s: %s", what, uc_strerror(err));
}

// Each CPU's GDT: a null descriptor, flat code and data, and a data segment
// based at the thread's TSD for %gs. They live in the sentinel's page, which
// the thunk table maps before any CPU exists.
constexpr GuestAddr kGdtArena = layout::kSentinel + 0x100;
constexpr uint32_t kGdtSize = 32;
constexpr uint32_t kGdtSlots = (GuestMemory::kPageSize - 0x100) / kGdtSize;
constexpr uint16_t kCodeSelector = 0x08, kDataSelector = 0x10, kGsSelector = 0x18;
std::mutex gdtLock;
std::vector<uint32_t> freeGdts;
uint32_t nextGdt = 0;

GuestAddr allocGdt() {
    std::lock_guard guard(gdtLock);
    if (!freeGdts.empty()) {
        uint32_t slot = freeGdts.back();
        freeGdts.pop_back();
        return kGdtArena + slot * kGdtSize;
    }
    if (nextGdt >= kGdtSlots) fatal("out of GDT slots for guest threads");
    return kGdtArena + nextGdt++ * kGdtSize;
}

void freeGdt(GuestAddr gdt) {
    std::lock_guard guard(gdtLock);
    freeGdts.push_back((gdt - kGdtArena) / kGdtSize);
}

// A segment descriptor: 4 GB limit (granularity 4 KB), 32-bit, present,
// ring 0; `access` is the type byte (0x9A code, 0x92 data).
uint64_t descriptor(uint32_t base, uint8_t access) {
    const uint32_t limit = 0xFFFFF;
    uint64_t d = limit & 0xFFFF;
    d |= uint64_t(base & 0xFFFF) << 16;
    d |= uint64_t((base >> 16) & 0xFF) << 32;
    d |= uint64_t(access) << 40;
    d |= uint64_t((limit >> 16) & 0xF) << 48;
    d |= uint64_t(0xC) << 52;  // G, D/B
    d |= uint64_t(base & 0xFF000000) << 32;
    return d;
}

bool onUnmapped(uc_engine *, uc_mem_type type, uint64_t address, int, int64_t, void *user) {
    auto *cpu = static_cast<UnicornCpu *>(user);
    (void)type;
    return cpu->mapAroundForHook(address);
}

// B32_WATCH_WRITES=lo-hi (hex guest addresses) or =value:V (a 32-bit value): logs each guest write to
// that range, or of that value (any address), with the writing code's address, to find what changes
// a piece of guest state or where a value gets copied. Slow; a debugging aid.
struct WriteWatch {
    bool byValue = false;
    uint32_t lo = 0, hi = 0, value = 0;
};
WriteWatch writeWatch;
void onWatchedWrite(uc_engine *uc, uc_mem_type, uint64_t address, int size, int64_t value, void *) {
    if (writeWatch.byValue ? uint32_t(value) != writeWatch.value : false) return;
    uint32_t eip = 0, esp = 0, ebp = 0;
    uc_reg_read(uc, UC_X86_REG_EIP, &eip);
    uc_reg_read(uc, UC_X86_REG_ESP, &esp);
    uc_reg_read(uc, UC_X86_REG_EBP, &ebp);
    std::fprintf(stderr, "WATCHW thread=%p eip=%08x addr=%08x size=%d value=%08x esp=%08x ebp=%08x\n",
                 static_cast<void *>(pthread_self()), eip, uint32_t(address), size, uint32_t(value), esp, ebp);
}

// B32_DUMP_ON_SIGUSR1=1: `kill -USR1 <pid>` stops every guest thread long enough to log where it
// is (the PC, the stack pointer and the frames above), to find what a guest that has gone quiet
// is doing.
std::mutex enginesLock;
std::set<UnicornCpu *> engines;
std::atomic<bool> dumpRequested{false};
pthread_t mainThreadForDump;  // the thread that made the first engine
void onDumpSignal(int) {
    // The host's stack of the main thread first. A program that stands still inside one of Bridge32's calls runs no guest
    // code that could stop for the dump.
    if (pthread_main_np()) {
        void *frames[48];
        backtrace_symbols_fd(frames, backtrace(frames, 48), STDERR_FILENO);
    } else {
        if (mainThreadForDump) pthread_kill(mainThreadForDump, SIGUSR1);
        return;
    }
    dumpRequested = true;
    for (UnicornCpu *cpu : engines) cpu->haltForDump();
}

}  // namespace

UnicornCpu::UnicornCpu(GuestMemory &mem, SvcHandler handler)
    : X86Cpu(mem, std::move(handler)), mapped_(GuestMemory::kSize / GuestMemory::kPageSize / 8) {
    check(uc_open(UC_ARCH_X86, UC_MODE_32, &uc_), "open");
    // The Mac of the era: Penryn Core 2 (SSE4.1 and everything before it).
    check(uc_ctl_set_cpu_model(uc_, UC_CPU_X86_PENRYN), "cpu model");
    // Unicorn enables SSE (CR4.OSFXSR) only for CPU models with XSAVE, which
    // Penryn predates; Darwin's kernel always has it on.
    uint32_t cr4 = 0;
    check(uc_reg_read(uc_, UC_X86_REG_CR4, &cr4), "cr4");
    cr4 |= 0x200 | 0x400;  // OSFXSR, OSXMMEXCPT
    check(uc_reg_write(uc_, UC_X86_REG_CR4, &cr4), "cr4");
    // A Mac thread starts with the x87 control word 0x37F (64-bit precision, round to nearest, exceptions masked)
    // and MXCSR 0x1F80. Unicorn's reset leaves both 0 without recomputing its rounding state, so the first guest
    // fnstcw/fldcw pair (a compiler's float-to-int conversion) loaded 0 for real: precision control 24 bits from
    // then on, every x87 result rounded to a float. Plobb!'s pack decoder adds a 2^-24 fraction to a 29-bit
    // integer, and one byte of its splash picture came out wrong (9 December 2026).
    uint16_t fpcw = 0x37F;
    check(uc_reg_write(uc_, UC_X86_REG_FPCW, &fpcw), "fpcw");
    uint32_t mxcsr = 0x1F80;
    check(uc_reg_write(uc_, UC_X86_REG_MXCSR, &mxcsr), "mxcsr");
    findRegisters();
    codePages_ = uc_b32_code_pages(uc_);
    uc_hook sysenter;
    check(uc_hook_add(uc_, &sysenter, UC_HOOK_INSN, reinterpret_cast<void *>(onSysenter), this, 1, 0,
                      UC_X86_INS_SYSENTER),
          "sysenter hook");
    uc_hook hook;
    check(uc_hook_add(uc_, &hook, UC_HOOK_MEM_UNMAPPED, reinterpret_cast<void *>(onUnmapped), this, 1, 0),
          "unmapped hook");
    // B32_TRACE_PCS=addr,addr,...: each time guest code reaches one of these addresses (a function's first
    // instruction) it is logged with the thread, the count so far, the return address and the first stack arguments, the first 20 times and then every 100th: which
    // of a program's own functions run, and how often (Back to the Future's Lua bindings, 8 December 2026).
    if (const char *pcs = getenv("B32_TRACE_PCS")) {
        static std::mutex countsLock;
        static std::map<uint64_t, uint64_t> counts;
        for (const char *p = pcs; *p;) {
            char *end = nullptr;
            uint64_t at = std::strtoull(p, &end, 0);
            if (end == p) break;
            uc_hook pcHook;
            check(uc_hook_add(uc_, &pcHook, UC_HOOK_CODE, reinterpret_cast<void *>(+[](uc_engine *uc, uint64_t address, uint32_t, void *) {
                      // B32_TRACE_PCS_IF=index:value: only the hits where the stack word at that index (0 the
                      // return address, or at a call instruction its first argument) has that value, every one of
                      // them (which sprite draws bind Robokill's floor texture, 10 December 2026).
                      // The value may instead be learnt as the program runs: index:@pc:word takes it from stack word
                      // `word` each time `pc` (one of the traced addresses, always logged) is reached, as an object's
                      // address is taken from the call that hands it over; `word*` takes the word that stack word
                      // points to (an object passed by reference, as Telltale's Ptr<> is).
                      struct Filter {
                          int index = -1;
                          std::atomic<uint32_t> value{0};
                          uint64_t learnAt = 0;
                          int learnWord = 0;
                          bool learnThrough = false;
                      };
                      static Filter only;
                      static std::once_flag parsed;
                      std::call_once(parsed, [] {
                          const char *v = getenv("B32_TRACE_PCS_IF");
                          const char *colon = v ? std::strchr(v, ':') : nullptr;
                          if (!colon) return;
                          only.index = std::atoi(v);
                          if (colon[1] == '@') {
                              char *end = nullptr;
                              only.learnAt = std::strtoull(colon + 2, &end, 0);
                              if (end && *end == ':') {
                                  only.learnWord = std::atoi(end + 1);
                                  only.learnThrough = std::strchr(end + 1, '*') != nullptr;
                              }
                          } else {
                              only.value = uint32_t(std::strtoul(colon + 1, nullptr, 0));
                          }
                      });
                      if (only.index >= 0 && only.index < 5) {
                          uint32_t esp = 0, word = 0;
                          uc_reg_read(uc, UC_X86_REG_ESP, &esp);
                          if (only.learnAt && address == only.learnAt) {
                              if (uc_mem_read(uc, esp + 4 * only.learnWord, &word, 4) == UC_ERR_OK &&
                                  (!only.learnThrough || uc_mem_read(uc, word, &word, 4) == UC_ERR_OK))
                                  only.value = word;
                          } else if (uc_mem_read(uc, esp + 4 * only.index, &word, 4) != UC_ERR_OK || !only.value ||
                                     word != only.value) {
                              return;
                          }
                      }
                      uint64_t n;
                      {
                          std::lock_guard guard(countsLock);
                          n = ++counts[address];
                      }
                      // B32_TRACE_PCS_ALL=1: every hit, for the order of calls around one event.
                      static const bool all = getenv("B32_TRACE_PCS_ALL") != nullptr;
                      if (!all && only.index < 0 && n > 20 && n % 100) return;
                      // The return address and the first four stack arguments (a cdecl function's first
                      // instruction), each followed by the text it points to when it points to text (8 or 16 bit).
                      uint32_t esp = 0, words[5] = {};
                      uc_reg_read(uc, UC_X86_REG_ESP, &esp);
                      uc_mem_read(uc, esp, words, sizeof words);
                      std::string args;
                      for (int i = 0; i < 5; i++) {
                          char text[80] = {}, buf[160];
                          std::string shown;
                          if (i > 0 && uc_mem_read(uc, words[i], text, sizeof text - 1) == UC_ERR_OK) {
                              int len = 0;
                              while (len < 79 && text[len] >= 0x20 && text[len] < 0x7f) len++;
                              if (len >= 3 && text[len] == 0) shown = std::string(" \"") + text + "\"";
                          }
                          // UTF-16 text (Windows' wide strings, as eON's OutputDebugStringW takes), ASCII only.
                          uint16_t wide[80] = {};
                          if (i > 0 && shown.empty() &&
                              uc_mem_read(uc, words[i], wide, sizeof wide - 2) == UC_ERR_OK) {
                              std::string narrow;
                              int len = 0;
                              while (len < 79 && wide[len] >= 0x20 && wide[len] < 0x7f) narrow += char(wide[len++]);
                              if (len >= 3 && (wide[len] == 0 || len == 79)) shown = " L\"" + narrow + "\"";
                          }
                          // Otherwise the first three words it points to, when it points to memory: an
                          // argument block (RaiseException's, whose third word for a C++ throw is the ThrowInfo).
                          uint32_t inner[3];
                          if (i > 0 && shown.empty() && words[i] >= 0x1000 &&
                              uc_mem_read(uc, words[i], inner, sizeof inner) == UC_ERR_OK) {
                              char deref[48];
                              snprintf(deref, sizeof deref, " [0x%x 0x%x 0x%x]", inner[0], inner[1], inner[2]);
                              shown = deref;
                          }
                          snprintf(buf, sizeof buf, "%s0x%x%s", i ? ", " : " from ", words[i], shown.c_str());
                          args += buf;
                          if (i == 0) args += ", args";
                      }
                      // and eax, which just after a call is what the call returned
                      uint32_t eax = 0;
                      uc_reg_read(uc, UC_X86_REG_EAX, &eax);
                      log("B32_TRACE_PCS: 0x%08llx reached (%llu) on thread %p%s; eax 0x%x", (unsigned long long)address,
                          (unsigned long long)n, (void *)pthread_self(), args.c_str(), eax);
                      // B32_TRACE_STACK=lo-hi: the words of the stack above (1024 of them) that lie in that range,
                      // the candidates for return addresses into that code, where frames have no frame pointers
                      // (an optimised Windows program's: Spec Ops' road to ExitProcess).
                      static const auto stackRange = [] {
                          std::pair<uint32_t, uint32_t> r{0, 0};
                          if (const char *v = getenv("B32_TRACE_STACK")) {
                              char *dash = nullptr;
                              r.first = uint32_t(strtoul(v, &dash, 0));
                              if (dash && *dash == '-') r.second = uint32_t(strtoul(dash + 1, nullptr, 0));
                          }
                          return r;
                      }();
                      if (stackRange.second) {
                          std::vector<uint32_t> stack(1024);
                          size_t got = 0;
                          while (got < stack.size() && uc_mem_read(uc, esp + uint32_t(got) * 4, &stack[got], 4) == UC_ERR_OK) got++;
                          std::string found;
                          for (size_t k = 0; k < got; k++)
                              if (stack[k] >= stackRange.first && stack[k] < stackRange.second) {
                                  char item[32];
                                  snprintf(item, sizeof item, " +%zx:0x%x", k * 4, stack[k]);
                                  found += item;
                              }
                          log("B32_TRACE_STACK:%s", found.c_str());
                      }
                      // B32_TRACE_DUMP=lo-hi:file: at the first traced hit, the guest's memory in that range is written
                      // to the file (unmapped pages as zeros), to disassemble code a packer only unpacks in memory.
                      // B32_TRACE_DUMP_HIT=N: at the first logged hit whose count is N or more instead (a frame
                      // buffer some frames in: Clandestiny's video).
                      static const uint64_t dumpHit = getenv("B32_TRACE_DUMP_HIT") ? strtoull(getenv("B32_TRACE_DUMP_HIT"), nullptr, 0) : 0;
                      static std::atomic<bool> dumped{false};
                      if (const char *spec = getenv("B32_TRACE_DUMP"); spec && n >= dumpHit && !dumped.exchange(true)) {
                          char *rest = nullptr;
                          uint32_t lo = uint32_t(strtoul(spec, &rest, 0)), hi = 0;
                          if (rest && *rest == '-') hi = uint32_t(strtoul(rest + 1, &rest, 0));
                          if (rest && *rest == ':' && hi > lo) {
                              if (FILE *out = fopen(rest + 1, "wb")) {
                                  std::vector<uint8_t> page(0x1000);
                                  for (uint32_t at = lo; at < hi; at += 0x1000) {
                                      if (uc_mem_read(uc, at, page.data(), page.size()) != UC_ERR_OK)
                                          std::fill(page.begin(), page.end(), 0);
                                      fwrite(page.data(), 1, page.size(), out);
                                  }
                                  fclose(out);
                                  log("B32_TRACE_DUMP: 0x%x-0x%x written to %s", lo, hi, rest + 1);
                              } else {
                                  log("B32_TRACE_DUMP: %s: %s", rest + 1, strerror(errno));
                              }
                          }
                      }
                      // __cxa_throw(object, type_info *, destructor), with B32_TRACE_CXX=1 (its address is libc++abi's or libstdc++'s in the log, and the
                      // symbol's offset): the type's name, and the object's first word as text, for a const char * and for an rtl_uString of LibreOffice's
                      // { count, length, UTF-16 }, an std::string among them.
                      static const bool cxx = getenv("B32_TRACE_CXX") != nullptr;
                      if (cxx) {
                          auto text = [uc](uint32_t at, uint32_t limit) {
                              std::string out;
                              for (uint32_t k = 0; k < limit; k++) {
                                  uint8_t ch = 0;
                                  if (uc_mem_read(uc, at + k, &ch, 1) != UC_ERR_OK || !ch) break;
                                  if (ch < 0x20 || ch > 0x7E) return std::string();
                                  out += char(ch);
                              }
                              return out;
                          };
                          auto word = [uc](uint32_t at) {
                              uint32_t v = 0;
                              uc_mem_read(uc, at, &v, 4);
                              return v;
                          };
                          std::string said;
                          for (uint32_t k = 0; k < 2 && said.empty(); k++) {
                              const uint32_t at = word(words[1] + k * 4), length = word(at + 4);
                              said = text(at, 300);
                              if (said.size() > 2 || !length || length > 1000) continue;
                              said.clear();
                              for (uint32_t i = 0; i < length; i++) {
                                  uint16_t ch = 0;
                                  uc_mem_read(uc, at + 8 + i * 2, &ch, 2);
                                  if (ch < 0x20 || ch > 0x7E) { said.clear(); break; }
                                  said += char(ch);
                              }
                          }
                          log("C++ exception %s \"%s\" from 0x%x, type_info 0x%x, its base's 0x%x, the object's words %x %x %x %x %x %x", text(word(words[2] + 4), 200).c_str(), said.c_str(), words[0],
                              words[2], word(words[2] + 8), word(words[1]),
                              word(words[1] + 4), word(words[1] + 8), word(words[1] + 12), word(words[1] + 16), word(words[1] + 20));
                      }
                      // A Microsoft C++ throw (RaiseException(0xE06D7363, flags, 3, block), from a Windows
                      // program under a layer such as eON): the block holds the thrown object and its ThrowInfo,
                      // whose catchable types name what was thrown. A thrown string is shown as text.
                      if (words[1] == 0xE06D7363 && words[3] == 3) {
                          auto word = [uc](uint32_t at) {
                              uint32_t v = 0;
                              uc_mem_read(uc, at, &v, 4);
                              return v;
                          };
                          auto text = [uc](uint32_t at, bool wide) {
                              std::string out;
                              for (int k = 0; k < 120; k++) {
                                  uint16_t c = 0;
                                  if (uc_mem_read(uc, at + uint32_t(k) * (wide ? 2 : 1), &c, wide ? 2 : 1) != UC_ERR_OK || !c)
                                      break;
                                  out += c >= 0x20 && c < 0x7f ? char(c) : '?';
                              }
                              return out;
                          };
                          uint32_t object = word(words[4] + 4), info = word(words[4] + 8);
                          uint32_t types = word(info + 12), count = word(types);
                          std::string thrown;
                          for (uint32_t k = 0; k < count && k < 8; k++) {
                              uint32_t descriptor = word(word(types + 4 + 4 * k) + 4);
                              std::string name = text(descriptor + 8, false);
                              thrown += (k ? ", " : "") + name;
                              if (k == 0 && (name == ".PB_W" || name == ".PA_W"))
                                  thrown += " L\"" + text(word(object), true) + "\"";
                              else if (k == 0 && (name == ".PBD" || name == ".PAD"))
                                  thrown += " \"" + text(word(object), false) + "\"";
                          }
                          log("B32_TRACE_PCS: C++ throw of %s", thrown.c_str());
                      }
                  }), this, at, at),
                  "pc trace hook");
            p = *end == ',' ? end + 1 : end;
        }
    }
    // B32_WATCH=start-end: each guest write that touches these bytes is logged with its eip, address, size and value
    // (to find what overwrites an object). Writes from host code, a thunk's, are not seen.
    if (const char *watch = getenv("B32_WATCH")) {
        char *end = nullptr;
        uint64_t start = std::strtoull(watch, &end, 0), last = start;
        if (end && *end == '-') last = std::strtoull(end + 1, nullptr, 0);
        uc_hook watchHook;
        check(uc_hook_add(uc_, &watchHook, UC_HOOK_MEM_WRITE, reinterpret_cast<void *>(+[](uc_engine *uc, uc_mem_type, uint64_t address, int size, int64_t value, void *) {
                  uint32_t eip = 0;
                  uc_reg_read(uc, UC_X86_REG_EIP, &eip);
                  log("watch: write of %d bytes at %08llx = 0x%llx from eip %08x", size, (unsigned long long)address,
                      (unsigned long long)value, eip);
              }),
              this, start, last),
              "watch hook");
    }
    // B32_TRACE_TBGEN=n: counts the blocks translated, by 4 KB page, and every n translations (default 20000) logs the
    // pages with most: code translated again and again sits on a page the guest also writes to (each write throws the
    // page's translations away), which costs most of a core.
    if (const char *every = getenv("B32_TRACE_TBGEN")) {
        static uint64_t period = std::max<uint64_t>(1000, std::strtoull(every, nullptr, 0) ? std::strtoull(every, nullptr, 0) : 20000);
        uc_hook genHook;
        check(uc_hook_add(uc_, &genHook, UC_HOOK_EDGE_GENERATED, reinterpret_cast<void *>(+[](uc_engine *uc, uc_tb *cur, uc_tb *, void *) {
                  static std::mutex lock;
                  static std::unordered_map<uint32_t, uint64_t> pages;
                  static std::unordered_map<uc_engine *, uint64_t> engines;  // which CPUs translate
                  static uint64_t count = 0;
                  std::lock_guard guard(lock);
                  pages[uint32_t(cur->pc) >> 12]++;
                  engines[uc]++;
                  if (++count % period) return;
                  std::vector<std::pair<uint64_t, uint32_t>> top;
                  for (auto &[page, n] : pages) top.push_back({n, page});
                  std::sort(top.rbegin(), top.rend());
                  std::string text;
                  for (size_t i = 0; i < top.size() && i < 10; i++) {
                      char item[40];
                      std::snprintf(item, sizeof item, " %05x000:%llu", top[i].second, (unsigned long long)top[i].first);
                      text += item;
                  }
                  text += "; by CPU";
                  for (auto &[engine, n] : engines) {
                      char item[40];
                      std::snprintf(item, sizeof item, " %p:%llu", static_cast<void *>(engine), (unsigned long long)n);
                      text += item;
                  }
                  log("tbgen: %llu blocks;%s", (unsigned long long)count, text.c_str());
                  pages.clear();
                  engines.clear();
              }),
              this, 1, 0),
              "tbgen hook");
    }
    // B32_PEEK=addr,addr,...: each time the guest reaches one of these addresses, log eip, esp, ebp, eax, ecx,
    // edx and the words below ebp (a function's locals), to see when a value goes wrong: sixteen, or as many as
    // B32_PEEK_WORDS gives (up to 64).
    if (const char *peek = getenv("B32_PEEK")) {
        for (const char *p = peek; *p;) {
            char *end = nullptr;
            uint64_t addr = std::strtoull(p, &end, 0);
            if (end == p) break;
            uc_hook peekHook;
            check(uc_hook_add(uc_, &peekHook, UC_HOOK_CODE, reinterpret_cast<void *>(+[](uc_engine *uc, uint64_t at, uint32_t, void *user) {
                      auto *cpu = static_cast<UnicornCpu *>(user);
                      uint32_t r[6];
                      int ids[6] = {UC_X86_REG_ESP, UC_X86_REG_EBP, UC_X86_REG_EAX, UC_X86_REG_ECX, UC_X86_REG_EDX, UC_X86_REG_ESI};
                      for (int i = 0; i < 6; i++) uc_reg_read(uc, ids[i], &r[i]);
                      std::string words;
                      static const int count = [] {
                          const char *v = getenv("B32_PEEK_WORDS");
                          return v ? std::clamp(atoi(v), 1, 64) : 16;
                      }();
                      for (int i = count; i >= 1; i--) {
                          uint32_t a = r[1] - 4 * i;
                          char text[24];
                          std::snprintf(text, sizeof text, " -%x:%08x", 4 * i, cpu->mem().isMapped(a) ? cpu->mem().read<uint32_t>(a) : 0);
                          words += text;
                      }
                      log("peek eip=%08llx esp=%08x ebp=%08x eax=%08x ecx=%08x edx=%08x esi=%08x;%s", (unsigned long long)at, r[0], r[1],
                          r[2], r[3], r[4], r[5], words.c_str());
                  }),
                  this, addr, addr),
                  "peek hook");
            p = *end == ',' ? end + 1 : end;
        }
    }

    // B32_STEP=lo-hi, B32_STEP_FILE=path, B32_STEP_MAX=n (default 200000): each instruction run in [lo, hi) is
    // recorded to the file, in binary: 'I', eip, eax ecx edx ebx esp ebp esi edi, eflags, xmm0-7 (the state before
    // it), then its memory accesses, 'R' or 'W', eip, address, size, 16 bytes of value (what was there before a read
    // or a write, and for a write the value written in the first 8), kept for instructions in the range. Memory hooks
    // are added at the first instruction in the range. For checking an emulated
    // instruction against x86's rules (tools/mac/b32step_check.py); one thread's records are not told from another's.
    if (const char *range = getenv("B32_STEP")) {
        struct Step {
            FILE *out = nullptr;
            uint64_t lo = 0, hi = 0, left = 0;
            bool memHooked = false;
            uc_hook readHook = 0, writeHook = 0;
            UnicornCpu *cpu = nullptr;
        };
        static Step step;
        char *end = nullptr;
        step.lo = std::strtoull(range, &end, 0);
        step.hi = end && *end == '-' ? std::strtoull(end + 1, nullptr, 0) : step.lo + 1;
        // Opened once, by the first thread's CPU: each thread's CPU comes here, and opening it again emptied it.
        // Unbuffered: a guest that leaves through _exit (Steam's CEG bundle) would take the last records with it.
        static bool opened = false;
        if (!opened) {
            opened = true;
            step.left = getenv("B32_STEP_MAX") ? std::strtoull(getenv("B32_STEP_MAX"), nullptr, 0) : 200000;
            step.out = std::fopen(getenv("B32_STEP_FILE") ? getenv("B32_STEP_FILE") : "b32step.bin", "wb");
            if (step.out) std::setvbuf(step.out, nullptr, _IONBF, 0);
        }
        step.cpu = this;
        static auto memAccess = +[](uc_engine *uc, uc_mem_type type, uint64_t address, int size, int64_t value, void *) {
            if (!step.out) return;
            uint32_t eip = 0;
            uc_reg_read(uc, UC_X86_REG_EIP, &eip);
            if (eip < step.lo || eip >= step.hi) return;
            uint8_t rec[1 + 12 + 16] = {};
            rec[0] = type == UC_MEM_WRITE ? 'W' : 'R';
            uint32_t a = uint32_t(address), sz = uint32_t(size);
            std::memcpy(rec + 1, &eip, 4);
            std::memcpy(rec + 5, &a, 4);
            std::memcpy(rec + 9, &sz, 4);
            if (type == UC_MEM_WRITE) std::memcpy(rec + 13, &value, 8);
            else uc_mem_read(uc, address, rec + 13, std::min(size, 16));
            std::fwrite(rec, 1, sizeof rec, step.out);
        };
        uc_hook stepHook;
        check(uc_hook_add(uc_, &stepHook, UC_HOOK_CODE, reinterpret_cast<void *>(+[](uc_engine *uc, uint64_t at, uint32_t, void *) {
                  if (!step.out) return;
                  if (!step.memHooked) {
                      step.memHooked = true;
                      uc_hook_add(uc, &step.readHook, UC_HOOK_MEM_READ, reinterpret_cast<void *>(memAccess), nullptr, 1, 0);
                      uc_hook_add(uc, &step.writeHook, UC_HOOK_MEM_WRITE, reinterpret_cast<void *>(memAccess), nullptr, 1, 0);
                  }
                  uint8_t rec[1 + 4 + 32 + 4 + 128];
                  rec[0] = 'I';
                  uint32_t eip = uint32_t(at);
                  std::memcpy(rec + 1, &eip, 4);
                  int ids[8] = {UC_X86_REG_EAX, UC_X86_REG_ECX, UC_X86_REG_EDX, UC_X86_REG_EBX,
                                UC_X86_REG_ESP, UC_X86_REG_EBP, UC_X86_REG_ESI, UC_X86_REG_EDI};
                  for (int i = 0; i < 8; i++) {
                      uint32_t v = 0;
                      uc_reg_read(uc, ids[i], &v);
                      std::memcpy(rec + 5 + 4 * i, &v, 4);
                  }
                  uint32_t flags = 0;
                  uc_reg_read(uc, UC_X86_REG_EFLAGS, &flags);
                  std::memcpy(rec + 37, &flags, 4);
                  for (int i = 0; i < 8; i++) {
                      uint8_t x[16] = {};
                      uc_reg_read(uc, UC_X86_REG_XMM0 + i, x);
                      std::memcpy(rec + 41 + 16 * i, x, 16);
                  }
                  std::fwrite(rec, 1, sizeof rec, step.out);
                  if (--step.left == 0) {
                      std::fclose(step.out);
                      step.out = nullptr;
                      log("B32_STEP: recorded; the file is closed");
                  }
              }),
              this, step.lo, step.hi - 1),
              "step hook");
    }
    if (const char *watch = std::getenv("B32_WATCH_WRITES")) {
        uint64_t begin = 0, end = ~0ull;
        if (std::strncmp(watch, "value:", 6) == 0) {
            writeWatch.byValue = true;
            writeWatch.value = uint32_t(std::strtoul(watch + 6, nullptr, 16));
        } else {
            char *rest = nullptr;
            begin = std::strtoul(watch, &rest, 16);
            if (rest && *rest == '-') end = std::strtoul(rest + 1, nullptr, 16);
        }
        uc_hook writeHook;
        check(uc_hook_add(uc_, &writeHook, UC_HOOK_MEM_WRITE, reinterpret_cast<void *>(onWatchedWrite), nullptr, begin, end),
              "write watch");
    }

    // The sentinel's page, eagerly: it holds the GDT, which segment loads
    // read outside of emulation.
    uint32_t page = layout::kSentinel / GuestMemory::kPageSize;
    mapPages(page, page + 1);
    gdt_ = allocGdt();
    writeGdt();
    if (getenv("B32_DUMP_ON_SIGUSR1")) {
        static std::once_flag installed;
        std::call_once(installed, [] {
            if (pthread_main_np()) mainThreadForDump = pthread_self();
            signal(SIGUSR1, onDumpSignal);
        });
        std::lock_guard guard(enginesLock);
        engines.insert(this);
    }
}

UnicornCpu::~UnicornCpu() {
    {
        std::lock_guard guard(enginesLock);
        engines.erase(this);
    }
    freeGdt(gdt_);
    uc_close(uc_);
}

namespace {
// What __PAGEZERO covers in a Mac OS X executable: nothing below this is ever the guest's.
constexpr uint32_t kPageZero = 0x1000;
}  // namespace

bool UnicornCpu::mapAroundForHook(uint64_t address) {
    return address < GuestMemory::kSize && mapAround(GuestAddr(address));
}

void UnicornCpu::mapPages(uint32_t first, uint32_t end) {
    uint64_t start = uint64_t(first) * GuestMemory::kPageSize, size = uint64_t(end - first) * GuestMemory::kPageSize;
    // The program's own page zero stays unmapped: a Mach-O's text starts at 0x1000, in the same host page as
    // address 0, and a null pointer (a read, a write, or a call through one) must fault rather than see zeros.
    const uint32_t pageZero = mem().pageZeroAllowed() ? 0 : kPageZero;
    if (start < pageZero) {
        size -= pageZero - start;
        start = pageZero;
    }
    check(uc_mem_map_ptr(uc_, start, size, UC_PROT_ALL, mem().base() + start), "map");
    for (uint32_t p = first; p < end; p++) mapped_[p / 8] |= uint8_t(1u << (p % 8));
}

bool UnicornCpu::mapAround(GuestAddr addr) {
    constexpr uint32_t kPages = GuestMemory::kSize / GuestMemory::kPageSize;
    uint32_t page = addr / GuestMemory::kPageSize;
    if ((addr < kPageZero && !mem().pageZeroAllowed()) || !mem().isMapped(addr)) {
        fault_ = Fault{addr, false};
        return false;
    }
    if (isPageMapped(page)) return true;
    uint32_t lo = page, hi = page + 1;
    while (lo > 0 && mem().isMapped((lo - 1) * GuestMemory::kPageSize) && !isPageMapped(lo - 1)) lo--;
    while (hi < kPages && mem().isMapped(hi * GuestMemory::kPageSize) && !isPageMapped(hi)) hi++;
    mapPages(lo, hi);
    return true;
}

void UnicornCpu::writeGdt() {
    mem().write<uint64_t>(gdt_, 0);
    mem().write<uint64_t>(gdt_ + 8, descriptor(0, 0x9A));
    mem().write<uint64_t>(gdt_ + 16, descriptor(0, 0x92));
    mem().write<uint64_t>(gdt_ + 24, descriptor(tsd_, 0x92));
    uc_x86_mmr gdtr{};
    gdtr.base = gdt_;
    gdtr.limit = kGdtSize - 1;
    check(uc_reg_write(uc_, UC_X86_REG_GDTR, &gdtr), "gdtr");
    // The process's LDT (i386_set_ldt), which a selector with its TI bit set reads from; its page is mapped when
    // the first descriptor is written.
    uc_x86_mmr ldtr{};
    ldtr.selector = 0;
    ldtr.base = layout::kLdtBase;
    ldtr.limit = layout::kLdtEntries * 8 - 1;
    ldtr.flags = 0x82 << 8;  // present, type 2 (LDT)
    check(uc_reg_write(uc_, UC_X86_REG_LDTR, &ldtr), "ldtr");
    // Every segment comes from the GDT: QEMU recomputes the 32-bit code and
    // stack flags from the CS and SS descriptors on any segment load, and
    // the reset-state descriptors would make them 16-bit.
    uint16_t cs = kCodeSelector, ds = kDataSelector, gs = kGsSelector;
    check(uc_reg_write(uc_, UC_X86_REG_CS, &cs), "cs");
    check(uc_reg_write(uc_, UC_X86_REG_SS, &ds), "ss");
    check(uc_reg_write(uc_, UC_X86_REG_DS, &ds), "ds");
    check(uc_reg_write(uc_, UC_X86_REG_ES, &ds), "es");
    check(uc_reg_write(uc_, UC_X86_REG_FS, &ds), "fs");
    check(uc_reg_write(uc_, UC_X86_REG_GS, &gs), "gs");
}

void UnicornCpu::tsdChanged() { writeGdt(); }

// The general registers and EIP, read and written in place (unicorn-env.patch): every host call reads EIP, ESP and
// its arguments and writes EAX, and uc_reg_read and uc_reg_write save and restore the thread's JIT protection each
// time, which cost Shank 2 a quarter of its main thread. QEMU's x86 state starts with the sixteen general registers
// (64-bit slots, in Bridge32's order) and then EIP; that is checked here against uc_reg_read, and anything else keeps
// the uc_reg_* path. A write of EIP still goes through uc_reg_write, which also stops a running translation.
void UnicornCpu::findRegisters() {
    auto *env = static_cast<uint64_t *>(uc_b32_env(uc_));
    if (!env || getenv("B32_UC_REGS")) return;
    uint64_t saved[17];
    std::memcpy(saved, env, sizeof saved);
    bool same = true;
    for (int i = 0; i <= EIP && same; i++) {
        int slot = i == EIP ? 16 : i;
        env[slot] = 0x5A000000u + uint32_t(i) * 0x10101u;
        uint32_t value = 0;
        uc_reg_read(uc_, kRegIds[i], &value);
        same = value == uint32_t(env[slot]);
    }
    std::memcpy(env, saved, sizeof saved);
    if (same) regs_ = env;
    else log("unicorn's CPU state is not laid out as expected: registers through uc_reg_read");
}

// Algodoo Play's JavaScriptCore copies each function it compiles into place with memcpy, over older ones, and the
// engine went on with its translation of the older code.
void UnicornCpu::hostWrote(uint32_t addr, uint32_t size) {
    if (!codePages_ || !size) return;
    for (uint32_t page = addr >> 12, last = uint32_t(std::min<uint64_t>(uint64_t(addr) + size - 1, 0xFFFFFFFF) >> 12);; page++) {
        if (codePages_[page]) {
            uc_ctl_remove_cache(uc_, addr, uint64_t(addr) + size);
            return;
        }
        if (page == last) return;
    }
}

// A call served without leaving the emulator: the stub put its index in eax (arch::writeThunkStub's inHook).
// Unicorn goes on past the sysenter, to the stub's ret, with the registers the call wrote.
void UnicornCpu::onSysenter(uc_struct *, void *self) {
    auto *cpu = static_cast<UnicornCpu *>(self);
    uint32_t eax = cpu->reg(EAX);
    if ((eax & ~(arch::kHookIndexLimit - 1)) == arch::kHookTag) cpu->serveInHook(eax & (arch::kHookIndexLimit - 1));
}

uint32_t UnicornCpu::reg(int n) const {
    if (regs_ && n <= EIP) return uint32_t(regs_[n == EIP ? 16 : n]);
    uint32_t value = 0;
    check(uc_reg_read(uc_, kRegIds[n], &value), "reg read");
    return value;
}

void UnicornCpu::setReg(int n, uint32_t value) {
    if (regs_ && n < EIP) {
        regs_[n] = value;  // zero-extended, as uc_reg_write does in 32-bit mode
        return;
    }
    check(uc_reg_write(uc_, kRegIds[n], &value), "reg write");
}

// In place, as the other registers: runUntilSvc starts the engine at reg(EIP), and uc_emu_start sets the PC from
// it. Only between runs: from a hook the engine would go on from the PC it had.
void UnicornCpu::setStoppedEip(uint32_t value) {
    if (regs_) regs_[16] = value;
    else setReg(EIP, value);
}

uint16_t UnicornCpu::fpsw() const {
    uint16_t sw = 0;
    check(uc_reg_read(uc_, UC_X86_REG_FPSW, &sw), "fpsw");
    return sw;
}

uint16_t UnicornCpu::fptag() const {
    uint16_t tag = 0;
    check(uc_reg_read(uc_, UC_X86_REG_FPTAG, &tag), "fptag");
    return tag;
}

// The x87 stack grows down through the eight physical registers; TOP is
// bits 11-13 of the status word, and the tag word has two bits per physical
// register (11 = empty).
bool UnicornCpu::vectorArg(int n, uint8_t *out) const {
    return n >= 0 && n < 8 && uc_reg_read(uc_, UC_X86_REG_XMM0 + n, out) == UC_ERR_OK;
}
bool UnicornCpu::setVectorResult(const uint8_t *value) { return uc_reg_write(uc_, UC_X86_REG_XMM0, value) == UC_ERR_OK; }
void UnicornCpu::pushX87(double value) {
    uint16_t sw = fpsw();
    uint32_t top = ((sw >> 11) + 7) & 7;
    sw = uint16_t((sw & ~0x3800) | (top << 11));
    check(uc_reg_write(uc_, UC_X86_REG_FPSW, &sw), "fpsw");
    uint16_t tag = uint16_t(fptag() & ~(3u << (top * 2)));
    check(uc_reg_write(uc_, UC_X86_REG_FPTAG, &tag), "fptag");
    uint8_t bytes[10];
    toFloat80(value, bytes);
    check(uc_reg_write(uc_, UC_X86_REG_ST0, bytes), "st0");
}

double UnicornCpu::popX87() {
    uint16_t sw = fpsw();
    uint32_t top = (sw >> 11) & 7;
    uint8_t bytes[10];
    check(uc_reg_read(uc_, UC_X86_REG_ST0, bytes), "st0");
    uint16_t tag = uint16_t(fptag() | (3u << (top * 2)));
    check(uc_reg_write(uc_, UC_X86_REG_FPTAG, &tag), "fptag");
    sw = uint16_t((sw & ~0x3800) | (((top + 1) & 7) << 11));
    check(uc_reg_write(uc_, UC_X86_REG_FPSW, &sw), "fpsw");
    return fromFloat80(bytes);
}

bool UnicornCpu::x87HasResult() {
    uint32_t top = (fpsw() >> 11) & 7;
    return ((fptag() >> (top * 2)) & 3) != 3;
}

// A saved state is a uc_context, kept alive until restored; the vector holds
// its pointer.
std::vector<uint8_t> UnicornCpu::saveState() {
    uc_context *ctx = nullptr;
    check(uc_context_alloc(uc_, &ctx), "context alloc");
    check(uc_context_save(uc_, ctx), "context save");
    std::vector<uint8_t> state(sizeof ctx);
    std::memcpy(state.data(), &ctx, sizeof ctx);
    return state;
}

void UnicornCpu::restoreState(const std::vector<uint8_t> &state) {
    uc_context *ctx = nullptr;
    std::memcpy(&ctx, state.data(), sizeof ctx);
    check(uc_context_restore(uc_, ctx), "context restore");
    uc_context_free(ctx);
}

uint32_t UnicornCpu::runUntilSvc() {
    for (;;) {
        fault_.reset();
        // A call or jump through a null pointer: Unicorn would stop at once (0 is also where it's told to
        // stop) and report nothing, so it's the fetch fault it is on a Mac.
        if (reg(EIP) == 0) {
            deliverFault(0, false);
            continue;
        }
        enterGuest();
        uc_err err = uc_emu_start(uc_, reg(EIP), 0, 0, 0);
        leaveGuest();
        uint32_t eip = reg(EIP);
        switch (err) {
        case UC_ERR_OK: {
            // A hlt leaves eip just past itself; a halt request (suspend)
            // leaves it wherever the guest was.
            if (dumpRequested.exchange(false)) {  // the SIGUSR1 debug dump
                std::string frames;
                for (uint32_t ret : frameChain(12)) {
                    char text[16];
                    std::snprintf(text, sizeof text, " %08x", ret);
                    frames += text;
                }
                log("guest at eip=0x%08x esp=0x%08x ebp=0x%08x; frames%s", eip, reg(ESP), reg(EBP), frames.c_str());
                log("  eax %08x ebx %08x ecx %08x edx %08x esi %08x edi %08x", reg(EAX), reg(EBX), reg(ECX), reg(EDX),
                    reg(ESI), reg(EDI));
                // Not `continue`: the halt may have come just as the guest reached a stub's or the sentinel's
                // hlt, which the checks below still have to take (resuming there ran past the sentinel).
            }
            GuestAddr trap = eip - 1;
            if (trap == layout::kSentinel) return kSentinelSvc;
            if (trap >= layout::kStubBase && trap < layout::kStubBase + layout::kStubRegionSize &&
                (trap - layout::kStubBase) % arch::kThunkStubSize == 0)
                return (trap - layout::kStubBase) / arch::kThunkStubSize;
            continue;
        }
        case UC_ERR_READ_UNMAPPED:
        case UC_ERR_WRITE_UNMAPPED:
        case UC_ERR_FETCH_UNMAPPED:
        case UC_ERR_READ_PROT:
        case UC_ERR_WRITE_PROT:
        case UC_ERR_FETCH_PROT: {
            Fault f = fault_.value_or(Fault{0, false});
            f.write = err == UC_ERR_WRITE_UNMAPPED || err == UC_ERR_WRITE_PROT;
            deliverFault(f.addr, f.write);
            continue;
        }
        case UC_ERR_INSN_INVALID: {
            // EXC_BAD_INSTRUCTION, EXC_I386_INVOP, trap 6: SBCL's ud2 traps go to its exception server.
            if (raiseMachException(2, 1, 0, 6)) continue;
            uint8_t bytes[8] = {};
            if (mem().isMapped(eip) && mem().isMapped(eip + 7)) std::memcpy(bytes, mem().ptr<uint8_t>(eip), 8);
            // The code before it and the stack, for code a program makes as it runs, which no file has.
            std::string code, stack;
            char word[16];
            for (GuestAddr at = eip - 64; at < eip + 32; at++)
                if (mem().isMapped(at)) {
                    snprintf(word, sizeof word, at == eip ? "|%02x" : " %02x", mem().read<uint8_t>(at));
                    code += word;
                }
            for (GuestAddr at = reg(ESP) - 32; at < reg(ESP) + 96; at += 4)
                if (mem().isMapped(at)) {
                    snprintf(word, sizeof word, at == reg(ESP) ? " |%x" : " %x", mem().read<uint32_t>(at));
                    stack += word;
                }
            log("code from 0x%08x:%s", eip - 64, code.c_str());
            log("stack from esp - 32:%s; eax %x ebx %x ecx %x edx %x esi %x edi %x ebp %x", stack.c_str(), reg(EAX),
                reg(EBX), reg(ECX), reg(EDX), reg(ESI), reg(EDI), reg(EBP));
            fatal("invalid guest instruction at 0x%08x: %02x %02x %02x %02x %02x %02x %02x %02x (esp=0x%08x)", eip,
                  bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], reg(ESP));
        }
        default: {
            // The bytes from two before eip (an int instruction that trapped ends there) and the word at esp.
            uint8_t bytes[10] = {};
            if (mem().isMapped(eip - 2) && mem().isMapped(eip + 7)) std::memcpy(bytes, mem().ptr<uint8_t>(eip - 2), 10);
            uint32_t top = mem().isMapped(reg(ESP)) ? mem().read<uint32_t>(reg(ESP)) : 0;
            fatal("unicorn stopped: %s at eip=0x%08x esp=0x%08x (a software interrupt, or a misaligned locked "
                  "instruction); bytes from eip-2: %02x %02x | %02x %02x %02x %02x %02x %02x %02x %02x; word at esp 0x%08x",
                  uc_strerror(err), eip, reg(ESP), bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6],
                  bytes[7], bytes[8], bytes[9], top);
        }
        }
    }
}

void UnicornCpu::requestHalt() { uc_emu_stop(uc_); }

void UnicornCpu::haltForDump() { uc_emu_stop(uc_); }

}  // namespace b32
