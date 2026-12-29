// Programs packed by MPRESS or UPX (Invaders Corruption, Blobbit, Sea Defender). The file is a static program: a stub and
// the packed data, with an LC_UNIXTHREAD entry and no dynamic linker. The stub makes Darwin's system calls itself
// (sysenter with the user stack in ecx and the return point in edx, or int 0x80; the number in eax, an error in the carry
// flag), maps memory for the program's segments, unpacks them there, and opens /usr/lib/dyld to start it. Here the stub
// runs in an engine of its own as far as that open. Then each segment of the program is written back at its file offset,
// which gives the file it was packed from (tools/mac/unpack_stub.py of e-z-g-disassembly, the same method).

#include "MachO.h"

#include "core/Log.h"

#include <mach-o/loader.h>
#include <unicorn/unicorn.h>

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <map>
#include <set>
#include <string>

namespace b32 {
namespace {

constexpr uint32_t kPage = 0x1000, kStackTop = 0xC0000000, kStackBytes = 0x100000;

uint32_t word(const std::vector<uint8_t> &bytes, size_t at) {
    uint32_t value = 0;
    if (at + 4 <= bytes.size()) std::memcpy(&value, bytes.data() + at, 4);
    return value;
}

class Stub {
public:
    Stub(const std::string &path, const std::vector<uint8_t> &file) : path_(path), file_(file) {}
    ~Stub() {
        for (auto &[fd, f] : files_) std::fclose(f);
        if (uc_) uc_close(uc_);
    }

    std::vector<uint8_t> unpack() {
        if (uc_open(UC_ARCH_X86, UC_MODE_32, &uc_) != UC_ERR_OK) return {};
        uint32_t entry = 0;
        for (size_t at = sizeof(mach_header), i = 0; i < word(file_, 16); i++, at += word(file_, at + 4)) {
            if (word(file_, at) == LC_SEGMENT) {
                const uint32_t address = word(file_, at + 24), size = word(file_, at + 28), offset = word(file_, at + 32),
                               bytes = word(file_, at + 36);
                if (!size) continue;
                map(address, size);
                if (size_t(offset) + bytes <= file_.size()) uc_mem_write(uc_, address, file_.data() + offset, bytes);
                if (offset == 0 && bytes) packedHeader_ = address;
            } else if (word(file_, at) == LC_UNIXTHREAD) {
                entry = word(file_, at + 16 + 10 * 4);  // eip, the eleventh register of i386_thread_state_t
            }
        }
        // The stack as the kernel leaves it for a static program: argc, argv, 0, envp, 0, apple, 0.
        map(kStackTop - kStackBytes, kStackBytes);
        const uint32_t name = kStackTop - kPage, sp = kStackTop - 2 * kPage;
        uc_mem_write(uc_, name, path_.c_str(), std::min<size_t>(path_.size() + 1, kPage - 1));
        const uint32_t start[7] = {1, name, 0, 0, name, 0, 0};
        uc_mem_write(uc_, sp, start, sizeof start);
        set(UC_X86_REG_ESP, sp);
        uc_hook interrupt, sysenter;
        uc_hook_add(uc_, &interrupt, UC_HOOK_INTR, reinterpret_cast<void *>(+[](uc_engine *, uint32_t number, void *self) {
                        auto *stub = static_cast<Stub *>(self);
                        if (number != 0x80) return stub->stop();
                        stub->serve(stub->get(UC_X86_REG_ESP));
                    }), this, 1, 0);
        uc_hook_add(uc_, &sysenter, UC_HOOK_INSN, reinterpret_cast<void *>(+[](uc_engine *, void *self) {
                        auto *stub = static_cast<Stub *>(self);
                        stub->serve(stub->get(UC_X86_REG_ECX));
                        // The engine adds the instruction's two bytes after this.
                        stub->set(UC_X86_REG_EIP, stub->get(UC_X86_REG_EDX) - 2);
                    }), this, 1, 0, UC_X86_INS_SYSENTER);
        const uc_err error = uc_emu_start(uc_, entry, 0xFFFFFFFF, 60 * UC_SECOND_SCALE, 0);
        if (!reachedDyld_) {
            log("the stub of a packed program stopped at 0x%08x (%s)", get(UC_X86_REG_EIP), uc_strerror(error));
            return {};
        }
        return program();
    }

private:
    uint32_t get(int id) {
        uint32_t value = 0;
        uc_reg_read(uc_, id, &value);
        return value;
    }
    void set(int id, uint32_t value) { uc_reg_write(uc_, id, &value); }
    void stop() { uc_emu_stop(uc_); }

    // The pages of the range that are not mapped yet.
    void map(uint32_t address, uint32_t size) {
        const uint64_t end = (uint64_t(address) + size + kPage - 1) & ~uint64_t(kPage - 1);
        for (uint64_t page = address & ~(kPage - 1); page < end;) {
            uint64_t run = page;
            while (run < end && pages_.insert(uint32_t(run)).second) run += kPage;
            if (run > page) uc_mem_map(uc_, page, run - page, UC_PROT_ALL);
            page = std::max(run, page + kPage);
        }
    }

    // One system call, its arguments after the return address at `stack`.
    void serve(uint32_t stack) {
        uint32_t a[8] = {};
        uc_mem_read(uc_, stack, a, sizeof a);
        const uint32_t *arg = a + 1, number = get(UC_X86_REG_EAX);
        uint32_t result = 0;
        int error = 0;
        std::vector<uint8_t> bytes;
        auto file = [&](uint32_t fd) -> FILE * {
            auto it = files_.find(fd);
            if (it == files_.end()) error = EBADF;
            return it == files_.end() ? nullptr : it->second;
        };
        auto readInto = [&](FILE *f, uint32_t to, uint32_t count) {
            bytes.resize(count);
            const size_t got = std::fread(bytes.data(), 1, count, f);
            uc_mem_write(uc_, to, bytes.data(), got);
            return uint32_t(got);
        };
        switch (number) {
        case 3:      // read
        case 153: {  // pread
            FILE *f = file(arg[0]);
            if (!f) break;
            if (number == 153) std::fseek(f, long(arg[3]), SEEK_SET);
            result = readInto(f, arg[1], arg[2]);
            break;
        }
        case 5: {  // open
            char name[1024] = {};
            for (size_t i = 0; i + 1 < sizeof name; i++)
                if (uc_mem_read(uc_, arg[0] + i, name + i, 1) != UC_ERR_OK || !name[i]) break;
            if (std::strstr(name, "dyld")) {
                reachedDyld_ = true;
                return stop();
            }
            // Only its packed file, which it reads itself from.
            FILE *f = path_ == name ? std::fopen(path_.c_str(), "rb") : nullptr;
            if (!f) {
                error = ENOENT;
                break;
            }
            files_[result = nextFile_++] = f;
            break;
        }
        case 6:  // close
            if (FILE *f = file(arg[0])) {
                std::fclose(f);
                files_.erase(arg[0]);
            }
            break;
        case 199:  // lseek
            if (FILE *f = file(arg[0])) {
                std::fseek(f, long(arg[1]), int(arg[3]));
                result = uint32_t(std::ftell(f));
                set(UC_X86_REG_EDX, 0);
            }
            break;
        case 197: {  // mmap(address, size, protection, flags, file, offset)
            uint32_t address = arg[0];
            if (!(arg[3] & 0x10)) {  // MAP_FIXED
                address = nextFree_;
                nextFree_ = ((nextFree_ + arg[1] + kPage - 1) & ~(kPage - 1)) + kPage;
            }
            map(address, arg[1]);
            bytes.assign(arg[1], 0);
            uc_mem_write(uc_, address, bytes.data(), bytes.size());
            if (!(arg[3] & 0x1000) && arg[4] != 0xFFFFFFFF)  // MAP_ANON
                if (FILE *f = file(arg[4])) {
                    std::fseek(f, long(arg[5]), SEEK_SET);
                    readInto(f, address, arg[1]);
                }
            result = address;
            break;
        }
        case 20:   // getpid
        case 46:   // sigaction
        case 48:   // sigprocmask
        case 73:   // munmap
        case 74:   // mprotect
        case 75:   // madvise
        case 202:  // sysctl
            break;
        default:
            log("the stub of a packed program made system call %u", number);
            return stop();
        }
        const uint32_t flags = get(UC_X86_REG_EFLAGS);
        set(UC_X86_REG_EAX, error ? uint32_t(error) : result);
        set(UC_X86_REG_EFLAGS, error ? flags | 1 : flags & ~1u);
    }

    // The file the unpacked segments came from.
    std::vector<uint8_t> program() {
        for (uint32_t page : pages_) {
            uint32_t header[7] = {};
            if (page == packedHeader_ || uc_mem_read(uc_, page, header, sizeof header) != UC_ERR_OK) continue;
            if (header[0] != MH_MAGIC || header[3] != MH_EXECUTE) continue;
            std::vector<uint8_t> commands(sizeof header + header[5]), out;
            uc_mem_read(uc_, page, commands.data(), commands.size());
            for (size_t at = sizeof header, i = 0; i < header[4]; i++, at += word(commands, at + 4)) {
                if (word(commands, at) != LC_SEGMENT) continue;
                const uint32_t address = word(commands, at + 24), offset = word(commands, at + 32), bytes = word(commands, at + 36);
                if (!bytes) continue;
                if (out.size() < size_t(offset) + bytes) out.resize(size_t(offset) + bytes);
                uc_mem_read(uc_, address, out.data() + offset, bytes);
            }
            return out;
        }
        return {};
    }

    std::string path_;
    const std::vector<uint8_t> &file_;
    uc_engine *uc_ = nullptr;
    std::set<uint32_t> pages_;
    std::map<uint32_t, FILE *> files_;
    uint32_t nextFile_ = 3, nextFree_ = 0x40000000, packedHeader_ = 0xFFFFFFFF;
    bool reachedDyld_ = false;
};

}  // namespace

// The program a packed file has in it, or nothing for any other file. A static program is one: Bridge32 has no other use
// for a program without a dynamic linker.
std::vector<uint8_t> unpackedProgram(const std::string &path, const std::vector<uint8_t> &file) {
    if (word(file, 0) != MH_MAGIC || word(file, 12) != MH_EXECUTE) return {};
    bool thread = false;
    for (size_t at = sizeof(mach_header), i = 0; i < word(file, 16) && at + 8 <= file.size(); i++) {
        const uint32_t command = word(file, at), size = word(file, at + 4);
        if (command == LC_LOAD_DYLINKER || size < 8) return {};
        if (command == LC_UNIXTHREAD) thread = true;
        at += size;
    }
    if (!thread) return {};
    std::vector<uint8_t> program = Stub(path, file).unpack();
    if (!program.empty()) log("%s is packed: %zu bytes unpacked to %zu", path.c_str(), file.size(), program.size());
    return program;
}

}  // namespace b32
