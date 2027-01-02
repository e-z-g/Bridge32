// POSIX and Mach odds and ends: files and directories, time, Mach timing and
// semaphores, zlib and sscanf (setjmp/longjmp are in core/arch). Structures whose 32-bit
// layout differs from the host's (stat, statvfs, tm, z_stream) are converted
// field by field.

#include "core/GuestClock.h"
#include "Format.h"
#include "Thunks.h"

#include <list>
#include <getopt.h>
#include <sys/xattr.h>
#include <sys/attr.h>
#include "core/Log.h"
#include "core/Runtime.h"

#include <netdb.h>
#include <glob.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <fts.h>
#include <fcntl.h>
#include <filesystem>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/semaphore.h>
#include <poll.h>
#include <pwd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <malloc/malloc.h>
#include <arpa/inet.h>
#include <sys/times.h>
#include <libgen.h>
#include <sys/file.h>
#include <sys/uio.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <uuid/uuid.h>
#include <utime.h>
#include <zlib.h>

#include <cerrno>
#include <cstdio>
#include <algorithm>
#include <cstring>
#include <mach-o/dyld.h>
#include <ctime>
#include <cwchar>
#include <map>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;

// --- files ------------------------------------------------------------------------------

// B32_TRACE_FILES=1 logs file system calls.
const bool traceFiles = getenv("B32_TRACE_FILES") != nullptr;
#define B32_FILE_LOG(...) \
    do {                  \
        if (traceFiles) log(__VA_ARGS__); \
    } while (0)

B32_THUNK(_open) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    const char *path = hostName.c_str();
    int flags = c.args.i32();
    int mode = c.args.i32();
    int fd = ::open(path, flags, mode);
    int error = errno;
    B32_FILE_LOG("open(%s, 0x%x) = %d", path, flags, fd);
    errno = error;
    retErrno(c, fd);
}

// int creat(const char *path, mode_t mode): open(path, O_CREAT | O_TRUNC | O_WRONLY, mode) (Chuzzle's demo).
B32_THUNK(_creat) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    const char *path = hostName.c_str();
    int mode = c.args.i32();
    int fd = ::open(path, O_CREAT | O_TRUNC | O_WRONLY, mode);
    int error = errno;
    B32_FILE_LOG("creat(%s, 0%o) = %d", path, mode, fd);
    errno = error;
    retErrno(c, fd);
}

// off_t lseek(int fd, off_t offset, int whence): off_t is 64-bit.
B32_THUNK(_lseek) {
    int fd = c.args.i32();
    off_t offset = off_t(c.args.u64());
    int whence = c.args.i32();
    off_t result = ::lseek(fd, offset, whence);
    B32_FILE_LOG("lseek(%d, %lld, %d) = %lld", fd, (long long)offset, whence, (long long)result);
    c.ret64(uint64_t(result));
}

B32_THUNK(_fcntl) {
    int fd = c.args.i32();
    int cmd = c.args.i32();
    // The commands whose argument is an address. Handed on as a number, each failed with EFAULT: Second Life took its own
    // marker file for one locked by another copy.
    switch (cmd) {
    case F_GETLK:
    case F_SETLK:
    case F_SETLKW: {  // struct flock { off_t l_start, l_len; pid_t l_pid; short l_type, l_whence; }
        GuestAddr at = c.args.ptr();
        if (!at) break;
        struct flock lock {};
        lock.l_start = off_t(c.mem.read<int64_t>(at)), lock.l_len = off_t(c.mem.read<int64_t>(at + 8));
        lock.l_pid = c.mem.read<int32_t>(at + 16);
        lock.l_type = c.mem.read<int16_t>(at + 20), lock.l_whence = c.mem.read<int16_t>(at + 22);
        int rc = ::fcntl(fd, cmd, &lock);
        if (rc == 0 && cmd == F_GETLK) {
            c.mem.write<int64_t>(at, lock.l_start), c.mem.write<int64_t>(at + 8, lock.l_len);
            c.mem.write<int32_t>(at + 16, lock.l_pid);
            c.mem.write<int16_t>(at + 20, lock.l_type), c.mem.write<int16_t>(at + 22, lock.l_whence);
        }
        return retErrno(c, rc);
    }
    case F_PREALLOCATE: {  // fstore_t { u_int32_t fst_flags; int fst_posmode; off_t fst_offset, fst_length, fst_bytesalloc; }
        GuestAddr at = c.args.ptr();
        if (!at) break;
        fstore_t store {};
        store.fst_flags = c.mem.read<uint32_t>(at), store.fst_posmode = c.mem.read<int32_t>(at + 4);
        store.fst_offset = off_t(c.mem.read<int64_t>(at + 8)), store.fst_length = off_t(c.mem.read<int64_t>(at + 16));
        int rc = ::fcntl(fd, cmd, &store);
        c.mem.write<int64_t>(at + 24, store.fst_bytesalloc);
        return retErrno(c, rc);
    }
    case F_GETPATH: {  // char[PATH_MAX]
        GuestAddr at = c.args.ptr();
        char path[PATH_MAX] = "";
        int rc = ::fcntl(fd, cmd, path);
        if (rc == 0 && at) c.mem.copyIn(at, path, std::strlen(path) + 1);
        return retErrno(c, rc);
    }
    case F_RDADVISE: {  // struct radvisory { off_t ra_offset; int ra_count; }
        GuestAddr at = c.args.ptr();
        if (!at) break;
        struct radvisory advice {off_t(c.mem.read<int64_t>(at)), c.mem.read<int32_t>(at + 8)};
        return retErrno(c, ::fcntl(fd, cmd, &advice));
    }
    default: return retErrno(c, ::fcntl(fd, cmd, c.args.i32()));
    }
    errno = EFAULT;
    retErrno(c, -1);
}

namespace b32 {
std::string hfsName(const char *path) {
    // A null path of the program's is the start of its 4 GB here, which nothing backs. Its Mac answers -1 (EFAULT), and
    // the empty name gives -1 (ENOENT). Free Pascal's FileExists passes one to access for an empty name (Scrabble3D).
    if ((reinterpret_cast<uintptr_t>(path) & 0xFFFFFFFF) < 0x1000) return "";
    // A path that climbs two folders or more from the program's folder in a wrapped app climbs from Contents/MacOS, where the
    // program was built to be, as climbFromContents does for chdir: B32Guest is the one level more. Eclipse looks for its
    // plugins at Contents/MacOS/../../../plugins from its resolved path.
    static constexpr char kInside[] = "/Contents/B32Guest/MacOS/../..";
    if (const char *climb = std::strstr(path, kInside); climb && (climb[sizeof kInside - 1] == '/' || !climb[sizeof kInside - 1]))
        return hfsName((std::string(path, size_t(climb - path)) + "/Contents/MacOS/" + (climb + sizeof "/Contents/B32Guest/MacOS/" - 1)).c_str());
    const unsigned char *p = reinterpret_cast<const unsigned char *>(path);
    size_t n = std::strlen(path);
    auto validAt = [&](size_t i) -> size_t {  // the length of a valid UTF-8 sequence at i, else 0
        unsigned char b = p[i];
        if (b < 0x80) return 1;
        size_t len = b >= 0xC2 && b <= 0xDF ? 2 : b >= 0xE0 && b <= 0xEF ? 3 : b >= 0xF0 && b <= 0xF4 ? 4 : 0;
        if (!len || i + len > n) return 0;
        for (size_t k = 1; k < len; k++)
            if ((p[i + k] & 0xC0) != 0x80) return 0;
        if (b == 0xE0 && p[i + 1] < 0xA0) return 0;  // overlong
        if (b == 0xED && p[i + 1] >= 0xA0) return 0;  // surrogates
        if (b == 0xF0 && p[i + 1] < 0x90) return 0;  // overlong
        if (b == 0xF4 && p[i + 1] >= 0x90) return 0;  // past U+10FFFF
        return len;
    };
    std::string out;
    out.reserve(n);
    // A run with another home folder (HOME, as bridge32_one.py sets it) uses it for a path a program builds from the user's
    // name too: /Users/<name>/Library is HOME's Library (Jane's Hotel).
    static const std::pair<std::string, std::string> homes = [] {
        const char *set = getenv("HOME");
        const struct passwd *user = ::getpwuid(::getuid());
        if (!set || !*set || !user || !std::strcmp(set, user->pw_dir)) return std::pair<std::string, std::string>{};
        return std::pair<std::string, std::string>{std::string(user->pw_dir) + "/Library/", std::string(set) + "/Library/"};
    }();
    if (!homes.first.empty() && !std::strncmp(path, homes.first.c_str(), homes.first.size())) {
        out = homes.second;
        path += homes.first.size(), p += homes.first.size(), n -= homes.first.size();
    }
    for (size_t i = 0; i < n;) {
        size_t len = validAt(i);
        if (len) {
            out.append(path + i, len);
            i += len;
        } else {
            char hex[4];
            std::snprintf(hex, sizeof hex, "%%%02X", p[i]);
            out += hex;
            i++;
        }
    }
    return out;
}
}  // namespace b32
// int nice(int increment): the program's priority, the new one returned. -1 is a value too, so errno is cleared first.
B32_THUNK(_nice$UNIX2003) {
    errno = 0;
    const int value = ::nice(c.args.i32());
    if (value == -1 && errno) return retErrno(c, -1);
    c.ret(uint32_t(value));
}
B32_THUNK(_nice) { thunk__nice$UNIX2003(c); }
#define B32_PATH_CALL(symbol, call)                       \
    B32_THUNK(symbol) {                                   \
        std::string hostName = hfsName(c.mem.cstr(c.args.ptr())); \
        const char *path = hostName.c_str();              \
        retErrno(c, call);                                \
    }
B32_PATH_CALL(_unlink, ::unlink(path))
B32_PATH_CALL(_remove, std::remove(path))
B32_PATH_CALL(_rmdir, ::rmdir(path))
namespace {
// A program that finds its folder by looking for ".app/Contents/MacOS/" in its own path (BlitzMax's AppDir: the
// folder that holds the .app) doesn't find it in a wrapped app's Contents/B32Guest/MacOS, and changes into its
// program's folder instead (Rocky The Monkey then opened media/*.png there). Such a program's change into that
// folder goes to the folder that holds the wrapped app, as its own search would have found on a Mac.
std::string appFolderFor(const Runtime &rt, const char *path) {
    static const std::string marker = ".app/Contents/MacOS/", guestDir = "/Contents/B32Guest/MacOS";
    const std::string &image = rt.image().path;
    std::string::size_type slash = image.rfind('/');
    if (slash == std::string::npos) return {};
    std::string folder = image.substr(0, slash);
    if (folder.size() < guestDir.size() || folder.compare(folder.size() - guestDir.size(), guestDir.size(), guestDir)) return {};
    char wanted[PATH_MAX], own[PATH_MAX];
    if (!realpath(path, wanted) || !realpath(folder.c_str(), own) || std::strcmp(wanted, own)) return {};
    // Whether the program holds the marker, read once from the file (mapped, not read whole).
    static int holds = -1;
    if (holds < 0) {
        holds = 0;
        int fd = ::open(image.c_str(), O_RDONLY);
        struct stat st {};
        if (fd >= 0 && fstat(fd, &st) == 0 && st.st_size > 0) {
            void *data = mmap(nullptr, size_t(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0);
            if (data != MAP_FAILED) {
                holds = memmem(data, size_t(st.st_size), marker.data(), marker.size()) != nullptr;
                munmap(data, size_t(st.st_size));
            }
        }
        if (fd >= 0) ::close(fd);
    }
    if (!holds) return {};
    std::string app = folder.substr(0, folder.size() - guestDir.size());
    return app.substr(0, app.rfind('/'));
}
// A relative path that climbs two folders or more from the program's own folder in a wrapped app, climbed as from
// the Contents/MacOS folder the program was built to be in: B32Guest is the one level more. SDL 1.2's SDLMain changes
// into its program's folder and then into "../../../" to reach the folder that holds the app (toycars, FIDRIS), and
// reached the app itself. One level up stays B32Guest, which holds the program's Frameworks.
std::string climbFromContents(const Runtime &rt, const char *path) {
    static const std::string guestDir = "/Contents/B32Guest/MacOS";
    if (std::strncmp(path, "../..", 5) || (path[5] && path[5] != '/')) return {};
    const std::string &image = rt.image().path;
    std::string folder = image.substr(0, image.rfind('/'));
    if (folder.size() < guestDir.size() || folder.compare(folder.size() - guestDir.size(), guestDir.size(), guestDir)) return {};
    char here[PATH_MAX], own[PATH_MAX];
    if (!::getcwd(here, sizeof here) || !realpath(folder.c_str(), own) || std::strcmp(here, own)) return {};
    std::string app = folder.substr(0, folder.size() - guestDir.size());
    return app + "/Contents/MacOS/" + path;
}
}  // namespace
B32_THUNK(_chdir) {
    const char *path = c.mem.cstr(c.args.ptr());
    std::string appFolder = appFolderFor(c.rt, path);
    if (!appFolder.empty()) {
        log("chdir(%s): to the folder that holds the app, %s", path, appFolder.c_str());
        path = appFolder.c_str();
    }
    std::string climbed = climbFromContents(c.rt, path);
    if (!climbed.empty()) {
        log("chdir(%s): climbed from Contents/MacOS, %s", path, climbed.c_str());
        path = climbed.c_str();
    }
    int rc = ::chdir(path), error = errno;
    B32_FILE_LOG("chdir(%s) = %d", path, rc);
    errno = error;
    retErrno(c, rc);
}
namespace {
// A folder a sandboxed program makes for itself directly in ~/.config, ~/.local/share or ~/.local/state, listed in
// ~/Library/Application Support/Bridge32/xdg-folders.txt ("<folder>/<name>" a line), where the sandbox's next
// run reads it: those folders stay open to programs, the ones other tools made stay closed (app/Sandbox.h).
void noteXdgFolder(const char *path) {
    if (!getenv("B32_SANDBOX_ENTERED")) return;
    const char *home = getenv("HOME");
    if (!home) return;
    std::filesystem::path made(path);
    std::error_code error;
    if (made.is_relative()) made = std::filesystem::current_path(error) / made;
    made = made.lexically_normal();
    if (made.filename().empty()) made = made.parent_path();
    std::string parent = std::filesystem::weakly_canonical(made.parent_path(), error).string();
    for (const char *xdg : {".config", ".local/share", ".local/state"}) {
        std::string dir = std::filesystem::weakly_canonical(std::filesystem::path(home) / xdg, error).string();
        if (parent != dir) continue;
        std::filesystem::path list = std::filesystem::path(home) / "Library/Application Support/Bridge32";
        std::filesystem::create_directories(list, error);
        if (FILE *f = std::fopen((list / "xdg-folders.txt").c_str(), "a")) {
            std::fprintf(f, "%s/%s\n", xdg, made.filename().c_str());
            std::fclose(f);
        }
        log("mkdir(%s): a folder of the program's own in ~/%s, listed for the sandbox's next runs", path, xdg);
    }
}
}  // namespace
B32_THUNK(_mkdir) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    const char *path = hostName.c_str();
    int rc = ::mkdir(path, mode_t(c.args.u32())), error = errno;
    B32_FILE_LOG("mkdir(%s) = %d", path, rc);
    if (rc == 0) noteXdgFolder(path);
    errno = error;
    retErrno(c, rc);
}
B32_THUNK(_chmod) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    const char *path = hostName.c_str();
    retErrno(c, ::chmod(path, mode_t(c.args.u32())));
}
B32_THUNK(_rename) {
    std::string from = hfsName(c.mem.cstr(c.args.ptr()));
    retErrno(c, std::rename(from.c_str(), hfsName(c.mem.cstr(c.args.ptr())).c_str()));
}
#if defined(B32_GUEST_MAC)
// The extended attributes of a file by its path, and the lists of them: ssize_t getxattr(const char *path, const char *name,
// void *value, size_t, u_int32_t position, int options), ssize_t listxattr(const char *path, char *names, size_t, int
// options), and the same for an open file (Lossless Photo Squeezer copies a picture's to the one it makes).
B32_THUNK(_getxattr) {
    const std::string path = hfsName(c.mem.cstr(c.args.ptr())), name = c.mem.cstr(c.args.ptr());
    const GuestAddr value = c.args.ptr();
    const uint32_t size = c.args.u32(), position = c.args.u32();
    const int options = c.args.i32();
    retErrno(c, int(::getxattr(path.c_str(), name.c_str(), value ? c.mem.ptr<void>(value) : nullptr, size, position, options)));
}
B32_THUNK(_setxattr) {
    const std::string path = hfsName(c.mem.cstr(c.args.ptr())), name = c.mem.cstr(c.args.ptr());
    const GuestAddr value = c.args.ptr();
    const uint32_t size = c.args.u32(), position = c.args.u32();
    const int options = c.args.i32();
    retErrno(c, ::setxattr(path.c_str(), name.c_str(), value ? c.mem.ptr<void>(value) : nullptr, size, position, options));
}
B32_THUNK(_listxattr) {
    const std::string path = hfsName(c.mem.cstr(c.args.ptr()));
    const GuestAddr names = c.args.ptr();
    const uint32_t size = c.args.u32();
    const int options = c.args.i32();
    retErrno(c, int(::listxattr(path.c_str(), names ? c.mem.ptr<char>(names) : nullptr, size, options)));
}
B32_THUNK(_flistxattr) {
    const int file = c.args.i32();
    const GuestAddr names = c.args.ptr();
    const uint32_t size = c.args.u32();
    const int options = c.args.i32();
    retErrno(c, int(::flistxattr(file, names ? c.mem.ptr<char>(names) : nullptr, size, options)));
}
B32_THUNK(_removexattr) {
    const std::string path = hfsName(c.mem.cstr(c.args.ptr())), name = c.mem.cstr(c.args.ptr());
    retErrno(c, ::removexattr(path.c_str(), name.c_str(), c.args.i32()));
}
B32_THUNK(_fremovexattr) {
    const int file = c.args.i32();
    const std::string name = c.mem.cstr(c.args.ptr());
    retErrno(c, ::fremovexattr(file, name.c_str(), c.args.i32()));
}
#endif
B32_THUNK(_truncate) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    const char *path = hostName.c_str();
    retErrno(c, ::truncate(path, off_t(c.args.u64())));
}
B32_THUNK(_access) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    const char *path = hostName.c_str();
    int mode = c.args.i32();
    int r = ::access(path, mode);
    B32_FILE_LOG("access(%s, %d) = %d", path, mode, r);
    retErrno(c, r);
}

// The guest's struct stat comes in two layouts, each with 32-bit time_t and long.
//
// 64-bit inode (iOS always; i386 Mac as _stat$INODE64 and _stat64), 108 bytes:
//   dev 0, mode 4, nlink 6, ino 8, uid 16, gid 20, rdev 24, atime 28, mtime 36,
//   ctime 44, birthtime 52, size 60, blocks 68, blksize 76, flags 80, gen 84
// 32-bit inode (i386 Mac's plain _stat, all that existed before 10.5), 96 bytes:
//   dev 0, ino 4, mode 8, nlink 10, uid 12, gid 16, rdev 20, atime 24, mtime 32,
//   ctime 40, size 48, blocks 56, blksize 64, flags 68, gen 72
namespace {
#if defined(B32_GUEST_MAC)
constexpr bool kPlainInode64 = false;
#else
constexpr bool kPlainInode64 = true;
#endif

void writeStat32(GuestMemory &mem, GuestAddr out, const struct stat &st) {
    std::memset(mem.ptr<uint8_t>(out), 0, 96);
    mem.write<int32_t>(out, int32_t(st.st_dev));
    mem.write<uint32_t>(out + 4, uint32_t(st.st_ino));
    mem.write<uint16_t>(out + 8, st.st_mode);
    mem.write<uint16_t>(out + 10, st.st_nlink);
    mem.write<uint32_t>(out + 12, st.st_uid);
    mem.write<uint32_t>(out + 16, st.st_gid);
    mem.write<int32_t>(out + 20, int32_t(st.st_rdev));
    const struct timespec *times[] = {&st.st_atimespec, &st.st_mtimespec, &st.st_ctimespec};
    for (int i = 0; i < 3; i++) {
        mem.write<int32_t>(out + 24 + i * 8, int32_t(times[i]->tv_sec));
        mem.write<int32_t>(out + 28 + i * 8, int32_t(times[i]->tv_nsec));
    }
    mem.write<int64_t>(out + 48, st.st_size);
    mem.write<int64_t>(out + 56, st.st_blocks);
    mem.write<int32_t>(out + 64, st.st_blksize);
    mem.write<uint32_t>(out + 68, st.st_flags);
    mem.write<uint32_t>(out + 72, st.st_gen);
}

void writeStat(GuestMemory &mem, GuestAddr out, const struct stat &st) {
    std::memset(mem.ptr<uint8_t>(out), 0, 108);
    mem.write<int32_t>(out, int32_t(st.st_dev));
    mem.write<uint16_t>(out + 4, st.st_mode);
    mem.write<uint16_t>(out + 6, st.st_nlink);
    mem.write<uint64_t>(out + 8, st.st_ino);
    mem.write<uint32_t>(out + 16, st.st_uid);
    mem.write<uint32_t>(out + 20, st.st_gid);
    mem.write<int32_t>(out + 24, int32_t(st.st_rdev));
    const struct timespec *times[] = {&st.st_atimespec, &st.st_mtimespec, &st.st_ctimespec, &st.st_birthtimespec};
    for (int i = 0; i < 4; i++) {
        mem.write<int32_t>(out + 28 + i * 8, int32_t(times[i]->tv_sec));
        mem.write<int32_t>(out + 32 + i * 8, int32_t(times[i]->tv_nsec));
    }
    mem.write<int64_t>(out + 60, st.st_size);
    mem.write<int64_t>(out + 68, st.st_blocks);
    mem.write<int32_t>(out + 76, st.st_blksize);
    mem.write<uint32_t>(out + 80, st.st_flags);
    mem.write<uint32_t>(out + 84, st.st_gen);
}
}  // namespace

namespace {
// A link the wrapping made (tools/make-app.sh): one directly in a wrapped bundle's Contents, Contents/MacOS or
// Contents/B32Guest, a bundle with a Contents/B32Guest folder (the program's executables linked into MacOS beside the
// shell's, its folders into Contents, in place the original's). The program sees its bundle as on a Mac, where these
// are the files and folders themselves: lstat follows them and readlink says they aren't links. py2app's launcher
// (Digital, Katawa Shoujo) sets PYTHONHOME only when lstat finds Contents/MacOS/python not a link, and without it
// Python 2.5 never finds lib-dynload and its zlib.
bool wrappingLink(const char *path) {
    std::string p = path;
    size_t contents = p.rfind(".app/Contents/");
    if (contents == std::string::npos) return false;
    std::string bundle = p.substr(0, contents + 4), rest = p.substr(contents + 14);
    size_t slash = rest.find('/');
    if (slash != std::string::npos) {
        std::string top = rest.substr(0, slash);
        if ((top != "MacOS" && top != "B32Guest") || rest.find('/', slash + 1) != std::string::npos) return false;
    }
    struct stat st;
    if (::lstat(path, &st) != 0 || !S_ISLNK(st.st_mode)) return false;
    return ::stat((bundle + "/Contents/B32Guest").c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}
// The file a wrapping link stands for: what the program had at `path`, which may be a link of its bundle (Amaya's program
// is one into Amaya11.4.4/wx/bin, and it finds its folder by reading it). Any other path is given back as it is.
std::string unwrapped(std::string path) {
    for (int i = 0; i < 8 && wrappingLink(path.c_str()); i++) {
        char target[PATH_MAX];
        ssize_t n = ::readlink(path.c_str(), target, sizeof target);
        if (n <= 0) break;
        std::string to(target, size_t(n));
        path = to[0] == '/' ? to : path.substr(0, path.rfind('/') + 1) + to;
    }
    return path;
}
void statPath(Call &c, int (*host)(const char *, struct stat *), bool inode64) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    if (host == ::lstat) hostName = unwrapped(hostName);
    const char *path = hostName.c_str();
    GuestAddr out = c.args.ptr();
    struct stat st;
    int rc = host(path, &st), error = errno;
    // Since macOS 11 the system's libraries and framework programs are only in the dyld shared cache, not files;
    // a guest that checks one exists before loading it (pyglet's find_framework: gw0rp) is told it's a file.
    if (rc != 0 && (std::strncmp(path, "/System/Library/", 16) == 0 || std::strncmp(path, "/usr/lib/", 9) == 0) &&
        (_dyld_shared_cache_contains_path(path) ||
         // Gone from macOS; Bridge32 stands in for the calls games make (QuickTime: pyglet's Carbon window).
         std::strcmp(path, "/System/Library/Frameworks/QuickTime.framework/QuickTime") == 0)) {
        std::memset(&st, 0, sizeof st);
        st.st_mode = S_IFREG | 0755;
        st.st_nlink = 1;
        rc = 0;
    }
    if (rc == 0) (inode64 ? writeStat : writeStat32)(c.mem, out, st);
    B32_FILE_LOG("stat(%s) = %d", path, rc);
    errno = error;
    retErrno(c, rc);
}
void statDescriptor(Call &c, bool inode64) {
    int fd = c.args.i32();
    GuestAddr out = c.args.ptr();
    struct stat st;
    int rc = ::fstat(fd, &st);
    if (rc == 0) (inode64 ? writeStat : writeStat32)(c.mem, out, st);
    retErrno(c, rc);
}
}  // namespace

#if defined(B32_GUEST_MAC) && !defined(B32_GUEST_BIG_ENDIAN)  // a big-endian guest's buffer would need converting
// int getattrlist(const char *path, struct attrlist *, void *buffer, size_t size, unsigned int options): the host's,
// when the attributes asked for are laid out alike in a 32-bit guest (struct attrlist is, and so are the 32-bit
// counts, attrreference_t and the fixed-size attributes); the common times, a struct timespec (16 bytes on the host, 8
// in the guest), fail with EINVAL. Cider's ntdll asks for ATTR_CMN_NAME, the name as the volume spells it.
namespace {
int getAttributes(Call &c, std::string path, GuestAddr list, GuestAddr buffer, uint32_t size, uint32_t options) {
    constexpr uint32_t kCommonTimes = ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME | ATTR_CMN_ACCTIME |
                                      ATTR_CMN_BKUPTIME;
    auto *attrs = c.mem.ptr<struct attrlist>(list);
    if (attrs->commonattr & kCommonTimes) {
        log("getattrlist(%s): attributes 0x%x with times not carried", path.c_str(), attrs->commonattr);
        errno = EINVAL;
        return -1;
    }
    return ::getattrlist(hfsName(path.c_str()).c_str(), attrs, c.mem.ptr<void>(buffer), size, options);
}
}  // namespace
B32_THUNK(_getattrlist) {
    std::string path = c.mem.cstr(c.args.ptr());
    GuestAddr list = c.args.ptr(), buffer = c.args.ptr();
    uint32_t size = c.args.u32(), options = c.args.u32();
    retErrno(c, getAttributes(c, path, list, buffer, size, options));
}
B32_THUNK(_getattrlist$UNIX2003) {
    std::string path = c.mem.cstr(c.args.ptr());
    GuestAddr list = c.args.ptr(), buffer = c.args.ptr();
    uint32_t size = c.args.u32(), options = c.args.u32();
    retErrno(c, getAttributes(c, path, list, buffer, size, options));
}
#endif
B32_THUNK(_stat) { statPath(c, ::stat, kPlainInode64); }
B32_THUNK(_lstat) { statPath(c, ::lstat, kPlainInode64); }
B32_THUNK(_fstat) { statDescriptor(c, kPlainInode64); }
#if defined(B32_GUEST_MAC)
B32_THUNK(_stat$INODE64) { statPath(c, ::stat, true); }
B32_THUNK(_lstat$INODE64) { statPath(c, ::lstat, true); }
B32_THUNK(_fstat$INODE64) { statDescriptor(c, true); }
B32_THUNK(_stat64) { statPath(c, ::stat, true); }
B32_THUNK(_lstat64) { statPath(c, ::lstat, true); }
B32_THUNK(_fstat64) { statDescriptor(c, true); }
#endif

// struct statvfs is eleven 32-bit fields in the guest.
B32_THUNK(_statvfs) {
    const char *path = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    struct statvfs st;
    int rc = ::statvfs(path, &st);
    if (rc == 0) {
        uint32_t fields[] = {uint32_t(st.f_bsize), uint32_t(st.f_frsize), uint32_t(st.f_blocks), uint32_t(st.f_bfree),
                             uint32_t(st.f_bavail), uint32_t(st.f_files), uint32_t(st.f_ffree), uint32_t(st.f_favail),
                             uint32_t(st.f_fsid), uint32_t(st.f_flag), uint32_t(st.f_namemax)};
        c.mem.writeWords(out, fields, sizeof fields);
    }
    c.ret(uint32_t(rc));
}

// --- directories: DIR * is a guest block; the 64-bit-inode struct dirent matches the host's,
// and i386 Mac's plain one (d_ino 0, d_reclen 4, d_type 6, d_namlen 7, d_name 8) is older ----

namespace {
std::mutex dirsLock;
struct GuestDir {
    DIR *host;
    GuestAddr entry;  // guest copy of the last dirent
};
std::unordered_map<GuestAddr, GuestDir> dirs;
}  // namespace

B32_THUNK(_opendir) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    const char *path = hostName.c_str();
    DIR *d = ::opendir(path);
    const int error = errno;
    B32_FILE_LOG("opendir(%s) = %p", path, (void *)d);
    if (!d) {
        setGuestErrno(c, error);  // LibreOffice goes on without a folder that is not there (ENOENT) and ends at any other error
        c.ret(0);
        return;
    }
    GuestAddr handle = c.heap.calloc(1, 16);
    std::lock_guard guard(dirsLock);
    dirs[handle] = {d, c.heap.calloc(1, sizeof(struct dirent))};
    c.ret(handle);
}

namespace {
// The next entry of the guest's directory written at `into` (the directory's own entry for readdir, the caller's for
// readdir_r): false at the end.
bool nextEntry(Call &c, GuestAddr handle, bool inode64, GuestAddr *into) {
    GuestDir d;
    {
        std::lock_guard guard(dirsLock);
        d = dirs.at(handle);
    }
    if (!*into) *into = d.entry;
    GuestAddr entry = *into;
    struct dirent *e = ::readdir(d.host);
    while (e && isCompanionFile(::dirfd(d.host), e->d_name)) e = ::readdir(d.host);
    if (!e) return false;
    if (inode64) {
        c.mem.copyIn(entry, e, sizeof *e);
    } else {
        constexpr uint32_t kOldNameMax = 255;
        uint32_t length = std::min<uint32_t>(e->d_namlen, kOldNameMax);
        c.mem.write<uint32_t>(entry, uint32_t(e->d_ino));
        c.mem.write<uint16_t>(entry + 4, uint16_t(((8 + length + 1) + 3) & ~3u));
        c.mem.write<uint8_t>(entry + 6, e->d_type);
        c.mem.write<uint8_t>(entry + 7, uint8_t(length));
        c.mem.copyIn(entry + 8, e->d_name, length);
        c.mem.write<uint8_t>(entry + 8 + length, 0);
    }
    return true;
}
void readDirectory(Call &c, bool inode64) {
    GuestAddr handle = c.args.ptr(), entry = 0;
    c.ret(nextEntry(c, handle, inode64, &entry) ? entry : 0);
}
// int readdir_r(DIR *, struct dirent *entry, struct dirent **result): into the caller's entry; *result is it, or
// NULL at the end; 0 (Mirror Stage lists its chapters so, and asked for ever when it was missing).
void readDirectoryInto(Call &c, bool inode64) {
    GuestAddr handle = c.args.ptr(), entry = c.args.ptr(), result = c.args.ptr();
    bool more = entry && nextEntry(c, handle, inode64, &entry);
    if (result) c.mem.write<uint32_t>(result, more ? entry : 0);
    c.ret(0);
}
}  // namespace

B32_THUNK(_readdir) { readDirectory(c, kPlainInode64); }
B32_THUNK(_readdir_r) { readDirectoryInto(c, kPlainInode64); }
#if defined(B32_GUEST_MAC) && !defined(B32_GUEST_BIG_ENDIAN)  // its entry is the host's struct, copied as it is
B32_THUNK(_readdir$INODE64) { readDirectory(c, true); }
B32_THUNK(_readdir_r$INODE64) { readDirectoryInto(c, true); }
#endif

// int scandir(const char *dir, struct dirent ***names, int (*select)(struct dirent *),
//             int (*compar)(const void *, const void *)): the entries in the layout of the symbol called (with
// $INODE64 the host's own, the name at 21; else the old 32-bit one, the name at 8), in a guest array the caller frees;
// the callbacks are guest functions. Alawar's games call scandir$INODE64, and with the old layout for it they read every
// name from the wrong place and found none of their files (Stray Souls, The Lake House).
namespace {
GuestAddr guestDirent(Call &c, const struct dirent &e, bool inode64) {
    if (inode64) {
        uint32_t size = std::max<uint32_t>(e.d_reclen, uint32_t(offsetof(struct dirent, d_name)) + e.d_namlen + 1);
        GuestAddr entry = c.heap.calloc(1, size);
        c.mem.copyIn(entry, &e, offsetof(struct dirent, d_name) + e.d_namlen + 1);
        return entry;
    }
    constexpr uint32_t kOldNameMax = 255;
    uint32_t length = std::min<uint32_t>(e.d_namlen, kOldNameMax);
    uint32_t size = ((8 + length + 1) + 3) & ~3u;
    GuestAddr entry = c.heap.calloc(1, std::max(size, 12u));
    c.mem.write<uint32_t>(entry, uint32_t(e.d_ino));
    c.mem.write<uint16_t>(entry + 4, uint16_t(size));
    c.mem.write<uint8_t>(entry + 6, e.d_type);
    c.mem.write<uint8_t>(entry + 7, uint8_t(length));
    c.mem.copyIn(entry + 8, e.d_name, length);
    return entry;
}
void scanDirectory(Call &c, bool inode64) {
    const char *path = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr(), select = c.args.ptr(), compar = c.args.ptr();
    DIR *dir = ::opendir(path);
    if (!dir) {
        setGuestErrno(c, errno);
        c.ret(uint32_t(-1));
        return;
    }
    std::vector<GuestAddr> entries;
    while (struct dirent *e = ::readdir(dir)) {
        if (isCompanionFile(::dirfd(dir), e->d_name)) continue;
        GuestAddr entry = guestDirent(c, *e, inode64);
        if (select && !uint32_t(c.cpu.call(select, {entry}))) {
            c.heap.free(entry);
            continue;
        }
        entries.push_back(entry);
    }
    ::closedir(dir);
    if (compar) {
        // qsort hands the comparison pointers to the array's elements.
        GuestAddr scratch = c.heap.calloc(2, 4);
        std::stable_sort(entries.begin(), entries.end(), [&](GuestAddr a, GuestAddr b) {
            c.mem.write<uint32_t>(scratch, a);
            c.mem.write<uint32_t>(scratch + 4, b);
            return int32_t(c.cpu.call(compar, {scratch, scratch + 4})) < 0;
        });
        c.heap.free(scratch);
    }
    GuestAddr array = c.heap.calloc(uint32_t(std::max<size_t>(entries.size(), 1)), 4);
    for (size_t i = 0; i < entries.size(); i++) c.mem.write<uint32_t>(array + uint32_t(i) * 4, entries[i]);
    c.mem.write<uint32_t>(out, array);
    c.ret(uint32_t(entries.size()));
}
// int alphasort(const void *, const void *): the elements are pointers to dirent pointers.
void alphaSort(Call &c, bool inode64) {
    GuestAddr a = c.mem.read<uint32_t>(c.args.ptr()), b = c.mem.read<uint32_t>(c.args.ptr());
    uint32_t name = inode64 ? uint32_t(offsetof(struct dirent, d_name)) : 8;
    c.ret(uint32_t(std::strcmp(c.mem.cstr(a + name), c.mem.cstr(b + name))));
}
}  // namespace
B32_THUNK(_scandir) { scanDirectory(c, false); }
B32_THUNK(_alphasort) { alphaSort(c, false); }
#if defined(B32_GUEST_MAC) && !defined(B32_GUEST_BIG_ENDIAN)
B32_THUNK(_scandir$INODE64) { scanDirectory(c, true); }
B32_THUNK(_alphasort$INODE64) { alphaSort(c, true); }
#endif

// --- fts: walking a file hierarchy ------------------------------------------------------------
//
// The host's fts does the walk; each FTSENT it returns gets a guest copy in the guest's layout,
// one per host entry (so a directory's preorder and postorder visits are the same guest entry,
// as the guest expects), with its own copies of the paths and the stat. The guest's fts_number
// and fts_pointer are carried over to the host entry before each step, so they survive for as
// long as the host keeps the entry. The walk never changes directory (FTS_NOCHDIR), so an access
// path is always one the guest can use as it is.
//
// The guest's FTSENT, 32-bit: cycle 0, parent 4, link 8, number 12, pointer 16, accpath 20,
// path 24, errno 28, symfd 32, pathlen 36, namelen 38, then with a 32-bit inode (the plain
// _fts_open on the i386 Mac) ino 40, dev 44, nlink 48, level 50, info 52, flags 54, instr 56,
// statp 60, name 64; with a 64-bit one (iOS, _fts_open$INODE64) ino 40, dev 48, nlink 52,
// level 54, info 56, flags 58, instr 60, statp 64, name 68.
namespace {
struct GuestFtsEntry {
    GuestAddr entry = 0, path = 0, stat = 0;
    uint32_t nameCapacity = 0, pathCapacity = 0;
};
struct GuestFts {
    FTS *host = nullptr;
    bool inode64 = false;
    std::unordered_map<FTSENT *, GuestFtsEntry> entries;
    std::unordered_map<GuestAddr, FTSENT *> hostOf;
    FTSENT *current = nullptr;
};
std::mutex ftsLock;
std::unordered_map<GuestAddr, GuestFts *> walks;

struct FtsOffsets {
    uint32_t ino, dev, nlink, level, info, flags, instr, statp, name;
};
constexpr FtsOffsets kFts32{40, 44, 48, 50, 52, 54, 56, 60, 64};
constexpr FtsOffsets kFts64{40, 48, 52, 54, 56, 58, 60, 64, 68};

// The guest copy of a host entry, made or brought up to date (and its parents').
GuestAddr guestEntry(Call &c, GuestFts &w, FTSENT *e, int depth = 0) {
    if (!e) return 0;
    const FtsOffsets &o = w.inode64 ? kFts64 : kFts32;
    GuestFtsEntry &g = w.entries[e];
    if (!g.entry || g.nameCapacity < e->fts_namelen + 1u) {
        if (g.entry) {
            w.hostOf.erase(g.entry);
            c.heap.free(g.entry);
        }
        g.nameCapacity = std::max<uint32_t>(e->fts_namelen + 1u, 32);
        g.entry = c.heap.calloc(1, o.name + g.nameCapacity);
    }
    w.hostOf[g.entry] = e;
    if (!g.path || g.pathCapacity < e->fts_pathlen + 1u) {
        if (g.path) c.heap.free(g.path);
        g.pathCapacity = std::max<uint32_t>(e->fts_pathlen + 1u, 64);
        g.path = c.heap.alloc(g.pathCapacity);
    }
    c.mem.copyIn(g.path, e->fts_path, e->fts_pathlen);
    c.mem.write<uint8_t>(g.path + e->fts_pathlen, 0);

    GuestAddr a = g.entry;
    // A parent is the one up the chain the walk is in; a deep one is filled in when it's current.
    c.mem.write<uint32_t>(a + 4, depth < 64 && e->fts_level > 0 ? guestEntry(c, w, e->fts_parent, depth + 1) : 0);
    c.mem.write<uint32_t>(a + 12, uint32_t(e->fts_number));
    c.mem.write<uint32_t>(a + 16, uint32_t(reinterpret_cast<uintptr_t>(e->fts_pointer)));
    c.mem.write<uint32_t>(a + 20, g.path);  // the access path is the path (FTS_NOCHDIR)
    c.mem.write<uint32_t>(a + 24, g.path);
    c.mem.write<int32_t>(a + 28, e->fts_errno);
    c.mem.write<int32_t>(a + 32, -1);
    c.mem.write<uint16_t>(a + 36, e->fts_pathlen);
    c.mem.write<uint16_t>(a + 38, e->fts_namelen);
    if (w.inode64) c.mem.write<uint64_t>(a + o.ino, e->fts_ino);
    else c.mem.write<uint32_t>(a + o.ino, uint32_t(e->fts_ino));
    c.mem.write<int32_t>(a + o.dev, int32_t(e->fts_dev));
    c.mem.write<uint16_t>(a + o.nlink, uint16_t(e->fts_nlink));
    c.mem.write<int16_t>(a + o.level, e->fts_level);
    c.mem.write<uint16_t>(a + o.info, e->fts_info);
    c.mem.write<uint16_t>(a + o.flags, 0);
    c.mem.write<uint16_t>(a + o.instr, 0);
    GuestAddr stat = 0;
    if (e->fts_statp && e->fts_info != FTS_NS && e->fts_info != FTS_NSOK) {
        if (!g.stat) g.stat = c.heap.calloc(1, 112);
        (w.inode64 ? writeStat : writeStat32)(c.mem, g.stat, *e->fts_statp);
        stat = g.stat;
    }
    c.mem.write<uint32_t>(a + o.statp, stat);
    c.mem.copyIn(a + o.name, e->fts_name, e->fts_namelen);
    c.mem.write<uint8_t>(a + o.name + e->fts_namelen, 0);
    return a;
}

// The guest's own fields, fts_number and fts_pointer, back onto the host entries still alive.
void keepUserFields(Call &c, GuestFts &w) {
    for (FTSENT *e = w.current; e && e->fts_level >= 0; e = e->fts_parent) {
        auto it = w.entries.find(e);
        if (it == w.entries.end()) break;
        e->fts_number = long(c.mem.read<int32_t>(it->second.entry + 12));
        e->fts_pointer = reinterpret_cast<void *>(uintptr_t(c.mem.read<uint32_t>(it->second.entry + 16)));
        if (e->fts_level == 0) break;
    }
}

GuestFts *walkAt(GuestAddr handle) {
    std::lock_guard guard(ftsLock);
    auto it = walks.find(handle);
    return it == walks.end() ? nullptr : it->second;
}

// FTS *fts_open(char * const *paths, int options, int (*compar)(const FTSENT **, const FTSENT **))
void openWalk(Call &c, bool inode64) {
    GuestAddr list = c.args.ptr();
    int options = c.args.i32();
    if (GuestAddr compar = c.args.ptr()) log("fts_open: ignoring the guest's sort function 0x%08x", compar);
    std::vector<std::string> paths;
    for (GuestAddr p; list && (p = c.mem.read<uint32_t>(list)); list += 4) paths.push_back(c.mem.cstr(p));
    std::vector<char *> argv;
    for (auto &p : paths) argv.push_back(p.data());
    argv.push_back(nullptr);
    FTS *host = ::fts_open(argv.data(), options | FTS_NOCHDIR, nullptr);
    B32_FILE_LOG("fts_open(%s...) = %p", paths.empty() ? "" : paths[0].c_str(), (void *)host);
    if (!host) {
        setGuestErrno(c, errno);
        c.ret(0);
        return;
    }
    auto *w = new GuestFts;
    w->host = host;
    w->inode64 = inode64;
    GuestAddr handle = c.heap.calloc(1, 48);
    std::lock_guard guard(ftsLock);
    walks[handle] = w;
    c.ret(handle);
}
}  // namespace

B32_THUNK(_fts_open) { openWalk(c, kPlainInode64); }
#if defined(B32_GUEST_MAC)
B32_THUNK(_fts_open$INODE64) { openWalk(c, true); }
#endif

B32_THUNK(_fts_read) {
    GuestFts *w = walkAt(c.args.ptr());
    if (!w) return c.ret(0);
    keepUserFields(c, *w);
    errno = 0;
    FTSENT *e = ::fts_read(w->host);
    while (e && e->fts_level > 0 && e->fts_name[0] == '.' && e->fts_name[1] == '_') {
        const int folder = ::open(e->fts_parent && e->fts_parent->fts_accpath ? std::string(e->fts_path, e->fts_pathlen - e->fts_namelen).c_str() : ".", O_RDONLY | O_DIRECTORY);
        const bool companion = folder >= 0 && isCompanionFile(folder, e->fts_name);
        if (folder >= 0) ::close(folder);
        if (!companion) break;
        e = ::fts_read(w->host);
    }
    if (!e) {
        setGuestErrno(c, errno);
        w->current = nullptr;
        return c.ret(0);
    }
    w->current = e;
    c.ret(guestEntry(c, *w, e));
}

// int fts_set(FTS *, FTSENT *, int instr): FTS_AGAIN, FTS_FOLLOW, FTS_SKIP.
B32_THUNK(_fts_set) {
    GuestFts *w = walkAt(c.args.ptr());
    GuestAddr entry = c.args.ptr();
    int instr = c.args.i32();
    auto it = w ? w->hostOf.find(entry) : decltype(w->hostOf)::iterator{};
    if (!w || it == w->hostOf.end()) {
        setGuestErrno(c, EINVAL);
        return c.ret(uint32_t(-1));
    }
    c.ret(uint32_t(::fts_set(w->host, it->second, instr)));
}

B32_THUNK(_fts_close) {
    GuestAddr handle = c.args.ptr();
    GuestFts *w;
    {
        std::lock_guard guard(ftsLock);
        auto it = walks.find(handle);
        if (it == walks.end()) return c.ret(uint32_t(-1));
        w = it->second;
        walks.erase(it);
    }
    int rc = ::fts_close(w->host);
    for (auto &[e, g] : w->entries) {
        c.heap.free(g.entry);
        if (g.path) c.heap.free(g.path);
        if (g.stat) c.heap.free(g.stat);
    }
    delete w;
    c.heap.free(handle);
    c.ret(uint32_t(rc));
}

// void rewinddir(DIR *)
B32_THUNK(_rewinddir) {
    GuestAddr handle = c.args.ptr();
    std::lock_guard guard(dirsLock);
    if (auto it = dirs.find(handle); it != dirs.end()) ::rewinddir(it->second.host);
}
B32_THUNK(_closedir) {
    GuestAddr handle = c.args.ptr();
    std::lock_guard guard(dirsLock);
    auto it = dirs.find(handle);
    if (it == dirs.end()) {
        c.ret(uint32_t(-1));
        return;
    }
    int rc = ::closedir(it->second.host);
    c.heap.free(it->second.entry);
    c.heap.free(handle);
    dirs.erase(it);
    c.ret(uint32_t(rc));
}

// --- environment and errors -----------------------------------------------------------------

B32_THUNK(_getenv) {
    const char *name = c.mem.cstr(c.args.ptr());
    const char *value = ::getenv(name);
    // LANG and LC_*: none, as for a program the Finder started on Mac OS X 10.4 to 10.6, whose environment had no
    // locale. The libstdc++ of the time (its generic locale model) takes no name but "C" for std::locale(""), and
    // throws "_S_create_c_locale name not valid" at today's LANG=en_US.UTF-8 (BlobVaders and other Niall Moody
    // games). B32_KEEP_LANG=1 passes them on.
    static const bool keepLang = ::getenv("B32_KEEP_LANG") != nullptr;
    if (!keepLang && (!std::strcmp(name, "LANG") || !std::strncmp(name, "LC_", 3))) value = nullptr;
    // B32_TRACE_GETENV=1 logs every variable the guest asks for and what it gets.
    static const bool trace = ::getenv("B32_TRACE_GETENV") != nullptr;
    if (trace) log("getenv(%s) -> %s", name, value ? value : "(none)");
    c.ret(value ? c.rt.internString(value) : 0);
}
// struct servent *getservbyname(name, proto): no services database is consulted; callers fall back to their port.
B32_THUNK(_getservbyname) { c.ret(0); }
// struct mstats mstats(void): five size_t of the malloc zone's totals, returned through a hidden pointer. The
// host's, which is what the guest's heap lives in.
B32_THUNK(_mstats) {
    StructResult out(c, 20);
    struct mstats m = ::mstats();
    const uint32_t fields[5] = {uint32_t(m.bytes_total), uint32_t(m.chunks_used), uint32_t(m.bytes_used), uint32_t(m.chunks_free), uint32_t(m.bytes_free)};
    for (int i = 0; i < 5; i++) c.mem.write<uint32_t>(out + 4 * i, fields[i]);
}
// int inet_net_pton(int af, const char *, void *dst, size_t): the host's, into guest memory.
B32_THUNK(_inet_net_pton) {
    int af = c.args.i32();
    GuestAddr text = c.args.ptr(), dst = c.args.ptr();
    uint32_t size = c.args.u32();
    c.ret(uint32_t(::inet_net_pton(af == 30 ? AF_INET6 : af, c.mem.cstr(text), c.mem.ptr<void>(dst), size)));
}
B32_THUNK(_strerror) { c.ret(c.rt.internString(std::strerror(c.args.i32()))); }
// char *strsignal(int)
B32_THUNK(_strsignal) { c.ret(c.rt.internString(::strsignal(c.args.i32()))); }
// void setpwent(void), endpwent(void): the host's user database, which getpwuid and the like read.
B32_THUNK(_setpwent) { ::setpwent(); }
B32_THUNK(_endpwent) { ::endpwent(); }
// const char *hstrerror(int) (netdb.h): the resolver error h_errno names.
B32_THUNK(_hstrerror) { c.ret(c.rt.internString(::hstrerror(c.args.i32()))); }
// char *basename(char *): the last part of a path, in a buffer of its own that the next call reuses.
B32_THUNK(_basename) {
    GuestAddr path = c.args.ptr();
    char buffer[PATH_MAX];
    strlcpy(buffer, path ? c.mem.cstr(path) : "", sizeof buffer);
    const char *base = ::basename(buffer);
    static GuestAddr out = 0;
    if (!out) out = c.heap.alloc(PATH_MAX);
    size_t length = std::min(std::strlen(base), size_t(PATH_MAX - 1));
    c.mem.writeArray<uint8_t>(out, reinterpret_cast<const uint8_t *>(base), length);
    c.mem.write<uint8_t>(out + length, 0);
    c.ret(out);
}
// char *dirname(char *): the path's folder, in a buffer of its own as basename's (Giana's Return finds its data from
// its program's folder so).
B32_THUNK(_dirname) {
    GuestAddr path = c.args.ptr();
    char buffer[PATH_MAX];
    strlcpy(buffer, path ? c.mem.cstr(path) : "", sizeof buffer);
    const char *dir = ::dirname(buffer);
    static GuestAddr out = 0;
    if (!out) out = c.heap.alloc(PATH_MAX);
    size_t length = std::min(std::strlen(dir), size_t(PATH_MAX - 1));
    c.mem.writeArray<uint8_t>(out, reinterpret_cast<const uint8_t *>(dir), length);
    c.mem.write<uint8_t>(out + length, 0);
    c.ret(out);
}
// clock_t times(struct tms *): four clock_t, 32-bit on i386, in CLK_TCK units.
B32_THUNK(_times) {
    GuestAddr out = c.args.ptr();
    struct tms t;
    clock_t now = ::times(&t);
    if (out) {
        c.mem.write<uint32_t>(out, uint32_t(t.tms_utime));
        c.mem.write<uint32_t>(out + 4, uint32_t(t.tms_stime));
        c.mem.write<uint32_t>(out + 8, uint32_t(t.tms_cutime));
        c.mem.write<uint32_t>(out + 12, uint32_t(t.tms_cstime));
    }
    c.ret(uint32_t(now));
}
B32_THUNK(_gethostname) {
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    std::strncpy(c.mem.ptr<char>(buf), "iPhone", size);
    c.ret(0);
}
B32_THUNK(_getdomainname) {
    GuestAddr buf = c.args.ptr();
    if (c.args.u32()) c.mem.write<char>(buf, '\0');
    c.ret(0);
}
B32_THUNK(_atexit) { c.ret(0); }     // the process exits without running guest atexit handlers
// void (*signal(int, void (*)(int)))(int): the handler is recorded as sigaction records it, for a signal the program sends
// itself (SpeakToMe raises SIGUSR1 to run its handler) and for the end of a child (spawn.cpp). One for a crash is left out
// and answers SIG_DFL, so that the crash is reported here.
namespace b32 { void watchChildEnds(Runtime &rt); }
B32_THUNK(_signal) {
    const int sig = c.args.i32();
    const GuestAddr handler = c.args.ptr();
    if (sig == SIGSEGV || sig == SIGBUS) return c.ret(0);
    const auto old = Cpu::setSignalAction(sig, {handler, 0, 0});
    if (sig == SIGCHLD && handler > 1) b32::watchChildEnds(c.rt);
    c.ret(old.handler);
}
// int siginterrupt(int sig, int flag): whether the signal interrupts a system call. No guest signal arrives during a
// host call here, so either way holds (GHC's runtime, Endless Cavern).
B32_THUNK(_siginterrupt) { c.ret(0); }
B32_THUNK(_sigignore) { c.ret(0); }  // int sigignore(int): as signal(sig, SIG_IGN), which has no effect here either
B32_THUNK(___fixunsdfdi) {
    double d = c.args.f64();
    c.ret64(d <= 0 ? 0 : d >= 18446744073709551615.0 ? UINT64_MAX : uint64_t(d));
}

// --- time ----------------------------------------------------------------------------------

B32_THUNK(_tzset) { ::tzset(); }

// struct tm in the guest: nine ints, then long tm_gmtoff and char *tm_zone.
namespace {
thread_local GuestAddr tmBuffer = 0;
GuestAddr guestTm(Call &c, const struct tm &t) {
    if (!tmBuffer) tmBuffer = c.heap.calloc(1, 44);
    int32_t ints[] = {t.tm_sec, t.tm_min, t.tm_hour, t.tm_mday, t.tm_mon, t.tm_year, t.tm_wday, t.tm_yday, t.tm_isdst};
    c.mem.writeWords(tmBuffer, ints, sizeof ints);
    c.mem.write<int32_t>(tmBuffer + 36, int32_t(t.tm_gmtoff));
    c.mem.write<uint32_t>(tmBuffer + 40, t.tm_zone ? c.rt.internString(t.tm_zone) : 0);
    return tmBuffer;
}
}  // namespace

namespace {
struct tm hostTm(Call &c, GuestAddr p) {
    struct tm t{};
    int32_t ints[9];
    c.mem.readWords(p, ints, sizeof ints);
    t.tm_sec = ints[0], t.tm_min = ints[1], t.tm_hour = ints[2], t.tm_mday = ints[3], t.tm_mon = ints[4];
    t.tm_year = ints[5], t.tm_wday = ints[6], t.tm_yday = ints[7], t.tm_isdst = ints[8];
    t.tm_gmtoff = c.mem.read<int32_t>(p + 36);
    if (GuestAddr zone = c.mem.read<uint32_t>(p + 40)) t.tm_zone = const_cast<char *>(c.mem.cstr(zone));
    return t;
}
}  // namespace

// size_t strftime(char *s, size_t max, const char *format, const struct tm *tm)
B32_THUNK(_strftime) {
    char *out = c.mem.ptr<char>(c.args.ptr());
    size_t max = c.args.u32();
    const char *format = c.mem.cstr(c.args.ptr());
    struct tm t = hostTm(c, c.args.ptr());
    c.ret(uint32_t(std::strftime(out, max, format, &t)));
}

// size_t strftime_l(char *, size_t, const char *, const struct tm *, locale_t):
// always the C locale.
B32_THUNK(_strftime_l) {
    char *out = c.mem.ptr<char>(c.args.ptr());
    size_t max = c.args.u32();
    const char *format = c.mem.cstr(c.args.ptr());
    struct tm t = hostTm(c, c.args.ptr());
    c.ret(uint32_t(std::strftime(out, max, format, &t)));
}

// char *strptime(const char *buf, const char *format, struct tm *tm): fills in only
// the fields the format names, so it starts from the guest's tm.
B32_THUNK(_strptime) {
    GuestAddr buf = c.args.ptr();
    const char *format = c.mem.cstr(c.args.ptr());
    GuestAddr p = c.args.ptr();
    struct tm t = hostTm(c, p);
    const char *in = c.mem.cstr(buf);
    const char *end = ::strptime(in, format, &t);
    if (!end) return c.ret(0);
    int32_t ints[] = {t.tm_sec, t.tm_min, t.tm_hour, t.tm_mday, t.tm_mon, t.tm_year, t.tm_wday, t.tm_yday, t.tm_isdst};
    c.mem.writeWords(p, ints, sizeof ints);
    c.mem.write<int32_t>(p + 36, int32_t(t.tm_gmtoff));
    c.ret(buf + uint32_t(end - in));
}

// size_t wcsftime(wchar_t *s, size_t max, const wchar_t *format, const struct tm *tm)
B32_THUNK(_wcsftime) {
    GuestAddr out = c.args.ptr();
    size_t max = c.args.u32();
    std::wstring format = c.mem.readWide(c.args.ptr());
    struct tm t = hostTm(c, c.args.ptr());
    std::vector<wchar_t> text(max + 1);
    size_t n = std::wcsftime(text.data(), max, format.c_str(), &t);
    if (n) c.mem.writeWide(out, std::wstring(text.data(), n));
    c.ret(uint32_t(n));
}

B32_THUNK(_localtime) {
    time_t t = c.mem.read<int32_t>(c.args.ptr());
    struct tm result;
    ::localtime_r(&t, &result);
    c.ret(guestTm(c, result));
}
B32_THUNK(_gmtime) {
    time_t t = c.mem.read<int32_t>(c.args.ptr());
    struct tm result;
    ::gmtime_r(&t, &result);
    c.ret(guestTm(c, result));
}

// char *tzname[2]: the standard and daylight saving names of the host's time
// zone, copied into guest memory (Marmalade reads tzname[0] for the device's
// time zone).
B32_DATA(_tzname, 8) {
    ::tzset();
    for (uint32_t i = 0; i < 2; i++) {
        const char *name = ::tzname[i] ? ::tzname[i] : "";
        GuestAddr copy = rt.heap().alloc(uint32_t(std::strlen(name) + 1));
        rt.mem().copyIn(copy, name, std::strlen(name) + 1);
        rt.mem().write<uint32_t>(addr + 4 * i, copy);
    }
}

// --- Command-line options ---------------------------------------------------------------------
// getopt, getopt_long and getopt_long_only by the host's, over copies of the program's arguments that stay from call to call (getopt
// keeps its place inside a group of letters). Its variables are the program's: optarg points into the program's string, and the
// arguments are put in getopt's order there too. RealPlayer Converter's helper reads its input and output so.
B32_DATA(_optarg, 4) { rt.mem().write<uint32_t>(addr, 0); }
B32_DATA(_optind, 4) { rt.mem().write<int32_t>(addr, 1); }
B32_DATA(_opterr, 4) { rt.mem().write<int32_t>(addr, 1); }
B32_DATA(_optopt, 4) { rt.mem().write<int32_t>(addr, '?'); }
B32_DATA(_optreset, 4) { rt.mem().write<int32_t>(addr, 0); }
namespace {
void readOptions(Call &c, int kind) {
    struct Argument { GuestAddr guest; std::string text; };
    static std::list<Argument> kept;
    static std::vector<char *> host;
    static GuestAddr last = 0;
    static std::string letters;
    GuestMemory &mem = c.mem;
    const int argc = c.args.i32();
    const GuestAddr argv = c.args.ptr(), lettersAt = c.args.ptr(), table = kind ? c.args.ptr() : 0, indexOut = kind ? c.args.ptr() : 0;
    if (argc < 0 || !argv) return c.ret(uint32_t(-1));
    const GuestAddr reset = c.rt.dataSymbol("_optreset"), index = c.rt.dataSymbol("_optind");
    if (argv != last || int(host.size()) != argc + 1 || mem.read<int32_t>(reset)) {
        kept.clear(), host.clear(), last = argv;
        for (int i = 0; i < argc; i++) {
            const GuestAddr text = mem.read<uint32_t>(argv + uint32_t(i) * 4);
            kept.push_back({text, text ? mem.cstr(text) : std::string()});
            host.push_back(kept.back().text.data());
        }
        host.push_back(nullptr);
        ::optreset = 1;
    }
    letters = lettersAt ? mem.cstr(lettersAt) : std::string();
    ::optind = mem.read<int32_t>(index), ::opterr = mem.read<int32_t>(c.rt.dataSymbol("_opterr")), ::optarg = nullptr;
    // struct option: { const char *name; int has_arg; int *flag; int val; }, the last with no name.
    constexpr int kLong = 0x10000;
    std::list<std::string> names;
    std::vector<struct option> options;
    for (GuestAddr at = table; at && mem.read<uint32_t>(at); at += 16) {
        names.push_back(mem.cstr(mem.read<uint32_t>(at)));
        options.push_back({names.back().c_str(), mem.read<int32_t>(at + 4), nullptr, kLong + int(options.size())});
    }
    options.push_back({nullptr, 0, nullptr, 0});
    int result = kind == 0 ? ::getopt(argc, host.data(), letters.c_str())
                 : kind == 1 ? ::getopt_long(argc, host.data(), letters.c_str(), options.data(), nullptr)
                             : ::getopt_long_only(argc, host.data(), letters.c_str(), options.data(), nullptr);
    if (result >= kLong) {
        const uint32_t which = uint32_t(result - kLong);
        const GuestAddr entry = table + which * 16, flag = mem.read<uint32_t>(entry + 8);
        if (indexOut) mem.write<int32_t>(indexOut, int32_t(which));
        result = mem.read<int32_t>(entry + 12);
        if (flag) mem.write<int32_t>(flag, result), result = 0;
    }
    GuestAddr value = 0;
    for (const Argument &a : kept)
        if (::optarg && ::optarg >= a.text.data() && ::optarg <= a.text.data() + a.text.size()) value = a.guest + uint32_t(::optarg - a.text.data());
    for (int i = 0; i < argc; i++)
        for (const Argument &a : kept)
            if (host[size_t(i)] == a.text.data()) mem.write<uint32_t>(argv + uint32_t(i) * 4, a.guest);
    mem.write<uint32_t>(c.rt.dataSymbol("_optarg"), value);
    mem.write<int32_t>(index, ::optind);
    mem.write<int32_t>(c.rt.dataSymbol("_optopt"), ::optopt);
    mem.write<int32_t>(reset, 0);
    c.ret(uint32_t(result));
}
}  // namespace
// int mkfifo(const char *, mode_t)
B32_THUNK(_mkfifo) {
    const std::string path = c.mem.cstr(c.args.ptr());
    const int result = ::mkfifo(path.c_str(), mode_t(c.args.u32()));
    if (result < 0) setGuestErrno(c, errno);
    c.ret(uint32_t(result));
}
B32_THUNK(_getopt) { readOptions(c, 0); }
B32_THUNK(_getopt_long) { readOptions(c, 1); }
B32_THUNK(_getopt_long_only) { readOptions(c, 2); }

// --- Mach -----------------------------------------------------------------------------------

B32_DATA(_mach_task_self_, 4) { rt.mem().write<uint32_t>(addr, mach_task_self()); }
B32_THUNK(_mach_absolute_time) { c.ret64(b32::guestNow()); }
B32_THUNK(_mach_approximate_time) { c.ret64(b32::guestTime(mach_approximate_time())); }
// struct mach_timebase_info is { uint32_t numer, denom }.
B32_THUNK(_mach_timebase_info) {
    GuestAddr out = c.args.ptr();
    mach_timebase_info_data_t info = b32::guestTimebase();
    c.mem.write<uint32_t>(out, info.numer);
    c.mem.write<uint32_t>(out + 4, info.denom);
    c.ret(0);
}

// Semaphores are Mach port names, the same 32-bit values in both.
B32_THUNK(_semaphore_create) {
    task_t task = c.args.u32();
    GuestAddr out = c.args.ptr();
    int policy = c.args.i32();
    int value = c.args.i32();
    semaphore_t s = 0;
    kern_return_t kr = semaphore_create(task, &s, policy, value);
    c.mem.write<uint32_t>(out, s);
    c.ret(uint32_t(kr));
}
B32_THUNK(_semaphore_destroy) {
    task_t task = c.args.u32();
    c.ret(uint32_t(semaphore_destroy(task, c.args.u32())));
}
B32_THUNK(_semaphore_signal) { c.ret(uint32_t(semaphore_signal(c.args.u32()))); }
B32_THUNK(_semaphore_wait) { c.ret(uint32_t(semaphore_wait(c.args.u32()))); }

// --- zlib ------------------------------------------------------------------------------------
// Guest z_stream (32-bit): next_in 0, avail_in 4, total_in 8, next_out 12,
// avail_out 16, total_out 20, msg 24, state 28, zalloc 32, zfree 36,
// opaque 40, data_type 44, adler 48, reserved 52. Each guest stream has a
// host z_stream; the buffers stay in guest memory.

namespace {
std::mutex zLock;
std::unordered_map<GuestAddr, z_stream *> zstreams;

z_stream *hostStream(GuestAddr strm) {
    std::lock_guard guard(zLock);
    auto it = zstreams.find(strm);
    return it == zstreams.end() ? nullptr : it->second;
}

void loadStream(Call &c, GuestAddr g, z_stream *z) {
    GuestAddr in = c.mem.read<uint32_t>(g), out = c.mem.read<uint32_t>(g + 12);
    z->next_in = in ? c.mem.ptr<Bytef>(in) : nullptr;
    z->avail_in = c.mem.read<uint32_t>(g + 4);
    z->next_out = out ? c.mem.ptr<Bytef>(out) : nullptr;
    z->avail_out = c.mem.read<uint32_t>(g + 16);
}

void storeStream(Call &c, GuestAddr g, z_stream *z) {
    c.mem.write<uint32_t>(g, z->next_in ? c.mem.guestAddrOf(z->next_in) : 0);
    c.mem.write<uint32_t>(g + 4, z->avail_in);
    c.mem.write<uint32_t>(g + 8, uint32_t(z->total_in));
    c.mem.write<uint32_t>(g + 12, z->next_out ? c.mem.guestAddrOf(z->next_out) : 0);
    c.mem.write<uint32_t>(g + 16, z->avail_out);
    c.mem.write<uint32_t>(g + 20, uint32_t(z->total_out));
    c.mem.write<uint32_t>(g + 24, 0);
    c.mem.write<uint32_t>(g + 44, uint32_t(z->data_type));
    c.mem.write<uint32_t>(g + 48, uint32_t(z->adler));
}

int startInflate(Call &c, GuestAddr g, int windowBits) {
    auto *z = new z_stream{};
    loadStream(c, g, z);
    int rc = inflateInit2(z, windowBits);
    {
        std::lock_guard guard(zLock);
        zstreams[g] = z;
    }
    storeStream(c, g, z);
    return rc;
}
}  // namespace

// int inflateInit_(z_streamp, const char *version, int stream_size)
B32_THUNK(_inflateInit_) { c.ret(uint32_t(startInflate(c, c.args.ptr(), MAX_WBITS))); }
// int inflateInit2_(z_streamp, int windowBits, const char *version, int stream_size)
B32_THUNK(_inflateInit2_) {
    GuestAddr g = c.args.ptr();
    c.ret(uint32_t(startInflate(c, g, c.args.i32())));
}

B32_THUNK(_inflate) {
    GuestAddr g = c.args.ptr();
    int flush = c.args.i32();
    z_stream *z = hostStream(g);
    if (!z) {
        c.ret(uint32_t(Z_STREAM_ERROR));
        return;
    }
    loadStream(c, g, z);
    int rc = ::inflate(z, flush);
    storeStream(c, g, z);
    c.ret(uint32_t(rc));
}

B32_THUNK(_inflateEnd) {
    GuestAddr g = c.args.ptr();
    z_stream *z = hostStream(g);
    int rc = z ? ::inflateEnd(z) : Z_STREAM_ERROR;
    {
        std::lock_guard guard(zLock);
        zstreams.erase(g);
    }
    delete z;
    c.ret(uint32_t(rc));
}

B32_THUNK(_inflateReset) {
    z_stream *z = hostStream(c.args.ptr());
    c.ret(uint32_t(z ? ::inflateReset(z) : Z_STREAM_ERROR));
}
// int inflateReset2(z_streamp, int windowBits)
B32_THUNK(_inflateReset2) {
    z_stream *z = hostStream(c.args.ptr());
    int windowBits = c.args.i32();
    c.ret(uint32_t(z ? ::inflateReset2(z, windowBits) : Z_STREAM_ERROR));
}

// --- sscanf ------------------------------------------------------------------------------------
// Each conversion runs through the host's sscanf on its own (with %n to see
// how much it consumed) and the result is stored through the guest pointer.

// Scans `input` by `format`, storing through the guest pointers `args`
// supplies; returns sscanf's result, and how much input it used in *consumed.
namespace {
// UTF-8 bytes as the guest's wchar_t (UTF-32), each read as one character; a bad byte stays as it is.
std::u32string decodeUtf8(const char *s, size_t n) {
    std::u32string out;
    for (size_t i = 0; i < n;) {
        unsigned char b = (unsigned char)s[i];
        int extra = b >= 0xf0 ? 3 : b >= 0xe0 ? 2 : b >= 0xc0 ? 1 : 0;
        char32_t ch = extra ? b & (0x3f >> extra) : b;
        if (extra && i + extra >= n) extra = 0, ch = b;
        for (int k = 1; k <= extra; k++) ch = ch << 6 | ((unsigned char)s[i + k] & 0x3f);
        out.push_back(ch);
        i += 1 + extra;
    }
    return out;
}
void writeUtf32(Call &c, GuestAddr out, const std::u32string &text, bool terminate) {
    for (size_t i = 0; i < text.size(); i++) c.mem.write<uint32_t>(out + GuestAddr(i * 4), uint32_t(text[i]));
    if (terminate) c.mem.write<uint32_t>(out + GuestAddr(text.size() * 4), 0);
}
}  // namespace

int b32::scanGuest(Call &c, Args &args, const char *input, const char *format, size_t *consumed) {
    const char *pos = input;
    int assigned = 0;

    for (const char *f = format; *f;) {
        // Copy literal text and whitespace up to the next conversion into the piece.
        std::string piece;
        while (*f && *f != '%') piece += *f++;
        if (*f == '%' && f[1] == '%') {
            piece += "%%";
            f += 2;
            int used = -1;
            std::sscanf(pos, (piece + "%n").c_str(), &used);
            if (used < 0) break;
            pos += used;
            continue;
        }
        if (!*f) {
            // Literal text after the last conversion is consumed too: fscanf leaves the file after it (Sudoku Adept's
            // ":ps=%d:$:", after which its compressed puzzles begin; they were read three bytes early).
            int used = -1;
            std::sscanf(pos, (piece + "%n").c_str(), &used);
            if (used >= 0) pos += used;
            break;
        }

        // The conversion: flags, width, length, type (and [...] sets).
        std::string spec = "%";
        f++;
        bool suppress = *f == '*';
        if (suppress) spec += *f++;
        while (*f >= '0' && *f <= '9') spec += *f++;
        std::string length;
        while (*f && std::strchr("hlqjztL", *f)) length += *f++;
        char conv = *f;
        spec += length;
        if (conv == '[') {
            // A ']' first in the set (after '[' or '[^') is one of its characters, not its end: iniparser's
            // section pattern "[%[^]]" (Gratuitous Tank Battles read no section, and so no text, without this).
            spec += *f++;
            if (*f == '^') spec += *f++;
            if (*f == ']') spec += *f++;
            while (*f && *f != ']') spec += *f++;
            if (*f == ']') spec += *f++;
        } else {
            spec += *f++;
        }
        piece += spec;

        int used = -1, matched;
        union {
            int i;
            long long ll;
            float fl;
            double d;
            char buf[4096];
        } value{};
        bool wide = length == "ll" || length == "q" || length == "j";
        if (suppress) {
            std::sscanf(pos, (piece + "%n").c_str(), &used);
            matched = used >= 0 ? 0 : -1;
        } else if (conv == 'n') {
            // The literal text and white space before it are consumed first: Kartofel's "Dot %d %d %d %n" checks
            // that the count reaches the line's end, past its newline.
            if (!piece.empty()) {
                std::sscanf(pos, (piece + "%n").c_str(), &used);
                if (used < 0) break;
                pos += used;
            }
            c.mem.write<int32_t>(args.ptr(), int32_t(pos - input));
            continue;
        } else {
            matched = std::sscanf(pos, (piece + "%n").c_str(), &value, &used);
        }
        if (matched < 1 && !suppress) break;
        if (used < 0) break;
        pos += used;
        if (suppress) continue;

        GuestAddr out = args.ptr();
        switch (conv) {
        case 'd': case 'i': case 'u': case 'x': case 'X': case 'o':
            if (wide)
                c.mem.write<int64_t>(out, value.ll);
            else if (length == "hh")
                c.mem.write<int8_t>(out, int8_t(value.i));
            else if (length == "h")
                c.mem.write<int16_t>(out, int16_t(value.i));
            else
                c.mem.write<int32_t>(out, value.i);
            break;
        case 'f': case 'e': case 'g': case 'E': case 'G': case 'a':
            if (length == "l" || length == "L")
                c.mem.write<double>(out, value.d);
            else
                c.mem.write<float>(out, value.fl);
            break;
        case 's': case '[':
            if (length == "l") writeUtf32(c, out, decodeUtf8(value.buf, std::strlen(value.buf)), true);
            else c.mem.copyIn(out, value.buf, std::strlen(value.buf) + 1);
            break;
        case 'c':
            if (length == "l") writeUtf32(c, out, decodeUtf8(value.buf, size_t(used)).substr(0, 1), false);
            else c.mem.copyIn(out, value.buf, 1);
            break;
        case 'p': c.mem.write<uint32_t>(out, uint32_t(value.ll)); break;
        default: fatal("sscanf conversion %%%c is not supported", conv);
        }
        assigned++;
    }
    if (consumed) *consumed = size_t(pos - input);
    return assigned == 0 && *pos == '\0' && *input == '\0' ? -1 : assigned;
}

B32_THUNK(_sscanf) {
    const char *input = c.mem.cstr(c.args.ptr());
    const char *format = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(scanGuest(c, c.args, input, format)));
}

// int swscanf(const wchar_t *, const wchar_t *format, ...): the input and format as UTF-8 through the narrow scanner.
// As in C, %s, %[ and %c store chars there (Robots vs Zombies' %s into a char buffer, 9 Dec 2026), and %ls, %l[ and
// %lc wide characters. Widths count bytes, so a width over characters past ASCII stops early.
namespace {
std::string narrowWide(Call &c, GuestAddr p) {
        std::string out;
        for (;; p += 4) {
            uint32_t ch = c.mem.read<uint32_t>(p);
            if (!ch) return out;
            if (ch < 0x80) out.push_back(char(ch));
            else if (ch < 0x800) out += {char(0xc0 | ch >> 6), char(0x80 | (ch & 0x3f))};
            else if (ch < 0x10000) out += {char(0xe0 | ch >> 12), char(0x80 | (ch >> 6 & 0x3f)), char(0x80 | (ch & 0x3f))};
            else out += {char(0xf0 | ch >> 18), char(0x80 | (ch >> 12 & 0x3f)), char(0x80 | (ch >> 6 & 0x3f)), char(0x80 | (ch & 0x3f))};
        }
}
}  // namespace
B32_THUNK(_swscanf) {
    GuestAddr in = c.args.ptr(), fmt = c.args.ptr();
    std::string input = narrowWide(c, in), format = narrowWide(c, fmt);
    c.ret(uint32_t(scanGuest(c, c.args, input.c_str(), format.c_str())));
}
// int vswscanf(const wchar_t *, const wchar_t *format, va_list): as swscanf (wxWidgets 2.8's wxString::ToLong and the
// like: Gridlock).
B32_THUNK(_vswscanf) {
    GuestAddr in = c.args.ptr(), fmt = c.args.ptr();
    std::string input = narrowWide(c, in), format = narrowWide(c, fmt);
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    c.ret(uint32_t(scanGuest(c, va, input.c_str(), format.c_str())));
}

// int vsscanf(const char *, const char *format, va_list)
B32_THUNK(_vsscanf) {
    const char *input = c.mem.cstr(c.args.ptr());
    const char *format = c.mem.cstr(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    c.ret(uint32_t(scanGuest(c, va, input, format)));
}

// int sscanf_l(const char *, locale_t, const char *format, ...): always the C locale.
B32_THUNK(_sscanf_l) {
    const char *input = c.mem.cstr(c.args.ptr());
    c.args.ptr();
    const char *format = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(scanGuest(c, c.args, input, format)));
}

// --- memory and descriptors ------------------------------------------------------------------

// Guest memory is always readable, writable and executable.
B32_THUNK(_mprotect) { c.ret(0); }
B32_THUNK(_getpagesize) { c.ret(4096); }

// Only the int-argument requests sockets and streams use: non-blocking mode
// (FIONBIO) and bytes waiting (FIONREAD). Both have the same values on both.
B32_THUNK(_ioctl) {
    int fd = c.args.i32();
    unsigned long request = c.args.u32();
    GuestAddr arg = c.args.ptr();
    if ((request == FIONBIO || request == FIONREAD) && arg) {
        int value = c.mem.read<int32_t>(arg);
        int r = ::ioctl(fd, request, &value);
        if (r < 0)
            setGuestErrno(c, errno);
        else
            c.mem.write<int32_t>(arg, value);
        c.ret(uint32_t(r));
        return;
    }
    setGuestErrno(c, ENOTTY);
    c.ret(uint32_t(-1));
}

// struct pollfd { int fd; short events, revents; }: 8 bytes in the guest, whose
// byte order the host's isn't.
B32_THUNK(_poll) {
    noteForkChildWaits();
    GuestAddr guestFds = c.args.ptr();
    nfds_t count = c.args.u32();
    int timeout = c.args.i32();
    std::vector<struct pollfd> fds(count);
    for (nfds_t i = 0; i < count; i++) {
        fds[i].fd = c.mem.read<int32_t>(guestFds + i * 8);
        fds[i].events = c.mem.read<int16_t>(guestFds + i * 8 + 4);
        fds[i].revents = 0;
    }
    int r = ::poll(fds.data(), count, timeout);
    for (nfds_t i = 0; i < count; i++) c.mem.write<int16_t>(guestFds + i * 8 + 6, fds[i].revents);
    c.ret(uint32_t(r));
}

// ssize_t writev(int fd, const struct iovec *iov, int count): guest iovecs
// are pairs of 32-bit words.
B32_THUNK(_writev) {
    int fd = c.args.i32();
    GuestAddr iov = c.args.ptr();
    int count = c.args.i32();
    std::vector<struct iovec> host(size_t(std::max(count, 0)));
    for (int i = 0; i < count; i++) {
        GuestAddr base = c.mem.read<uint32_t>(iov + i * 8);
        host[size_t(i)] = {base ? c.mem.ptr<void>(base) : nullptr, c.mem.read<uint32_t>(iov + i * 8 + 4)};
    }
    c.ret(uint32_t(::writev(fd, host.data(), count)));
}
B32_THUNK(_readv) {
    int fd = c.args.i32();
    GuestAddr iov = c.args.ptr();
    int count = c.args.i32();
    std::vector<struct iovec> host(size_t(std::max(count, 0)));
    for (int i = 0; i < count; i++) {
        GuestAddr base = c.mem.read<uint32_t>(iov + i * 8);
        host[size_t(i)] = {base ? c.mem.ptr<void>(base) : nullptr, c.mem.read<uint32_t>(iov + i * 8 + 4)};
    }
    retErrno(c, ::readv(fd, host.data(), count));
}
B32_THUNK(_ffs) {
    const int32_t value = c.args.i32();
    c.ret(uint32_t(__builtin_ffs(value)));
}
B32_THUNK(_issetugid) { c.ret(0); }

// --- Mach-O ------------------------------------------------------------------------------------

// char *getsectdatafromheader(const struct mach_header *mhp, const char *segname,
//                             const char *sectname, uint32_t *size)
// Walks a guest image's 32-bit load commands; like the original, it returns
// the section's unslid address.
B32_THUNK(_getsectdatafromheader) {
    GuestAddr header = c.args.ptr();
    std::string segname = c.mem.cstr(c.args.ptr()), sectname = c.mem.cstr(c.args.ptr());
    GuestAddr sizeOut = c.args.ptr();
    uint32_t ncmds = c.mem.read<uint32_t>(header + 16);
    GuestAddr cmd = header + 28;  // sizeof(struct mach_header)
    for (uint32_t i = 0; i < ncmds; i++) {
        uint32_t type = c.mem.read<uint32_t>(cmd), size = c.mem.read<uint32_t>(cmd + 4);
        if (type == 0x1 /* LC_SEGMENT */) {
            uint32_t nsects = c.mem.read<uint32_t>(cmd + 48);
            for (uint32_t k = 0; k < nsects; k++) {
                GuestAddr sect = cmd + 56 + k * 68;  // section: sectname[16], segname[16], addr, size...
                if (strncmp(c.mem.cstr(sect), sectname.c_str(), 16) == 0 &&
                    strncmp(c.mem.cstr(sect + 16), segname.c_str(), 16) == 0) {
                    if (sizeOut) c.mem.write<uint32_t>(sizeOut, c.mem.read<uint32_t>(sect + 36));
                    c.ret(c.mem.read<uint32_t>(sect + 32));
                    return;
                }
            }
        }
        cmd += size;
    }
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, 0);
    c.ret(0);
}

// --- paths and terminals ------------------------------------------------------------------------

B32_THUNK(_getcwd) {
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    if (!buf) {
        // The BSD form: a NULL buffer is allocated, from the guest heap so free() takes it back.
        char path[PATH_MAX];
        if (!::getcwd(path, sizeof path)) {
            setGuestErrno(c, errno);
            c.ret(0);
            return;
        }
        GuestAddr copy = c.heap.alloc(uint32_t(std::max<size_t>(std::strlen(path) + 1, size)));
        c.mem.copyIn(copy, path, std::strlen(path) + 1);
        c.ret(copy);
        return;
    }
    char *got = ::getcwd(c.mem.ptr<char>(buf), size);
    B32_FILE_LOG("getcwd() = %s", got ? got : "(failed)");
    c.ret(got ? buf : 0);
}

// size_t mbsrtowcs(wchar_t *dst, const char **src, size_t len, mbstate_t *): wchar_t is four bytes on both sides;
// the state is the host's own (a guest's is left as it is).
B32_THUNK(_mbsrtowcs) {
    GuestCtype ctype;
    GuestAddr dst = c.args.ptr(), srcp = c.args.ptr();
    uint32_t len = c.args.u32();
    c.args.ptr();
    GuestAddr src = c.mem.read<uint32_t>(srcp);
    const char *text = c.mem.cstr(src);
    const char *p = text;
    mbstate_t state{};
    if (!dst) {
        c.ret(uint32_t(::mbsrtowcs(nullptr, &p, 0, &state)));
        return;
    }
    std::vector<wchar_t> out(len + 1);
    size_t n = ::mbsrtowcs(out.data(), &p, len, &state);
    if (n != size_t(-1))
        for (size_t i = 0; i < n + (p ? 0 : 1) && i < len; i++) c.mem.write<uint32_t>(dst + uint32_t(i) * 4, uint32_t(out[i]));
    c.mem.write<uint32_t>(srcp, p ? src + GuestAddr(p - text) : 0);
    c.ret(uint32_t(n));
}
// size_t wcsrtombs(char *dst, const wchar_t **src, size_t len, mbstate_t *)
B32_THUNK(_wcsrtombs) {
    GuestCtype ctype;
    GuestAddr dst = c.args.ptr(), srcp = c.args.ptr();
    uint32_t len = c.args.u32();
    c.args.ptr();
    GuestAddr src = c.mem.read<uint32_t>(srcp);
    std::wstring wide;
    for (GuestAddr q = src;; q += 4) {
        uint32_t ch = c.mem.read<uint32_t>(q);
        if (!ch) break;
        wide.push_back(wchar_t(ch));
    }
    const wchar_t *p = wide.c_str();
    mbstate_t state{};
    if (!dst) {
        c.ret(uint32_t(::wcsrtombs(nullptr, &p, 0, &state)));
        return;
    }
    std::vector<char> out(len + 1);
    size_t n = ::wcsrtombs(out.data(), &p, len, &state);
    if (n != size_t(-1)) c.mem.copyIn(dst, out.data(), std::min<size_t>(len, p ? n : n + 1));
    c.mem.write<uint32_t>(srcp, p ? src + GuestAddr((p - wide.c_str()) * 4) : 0);
    c.ret(uint32_t(n));
}
// size_t wcsnrtombs(char *dst, const wchar_t **src, size_t nwc, size_t len, mbstate_t *): as wcsrtombs, of at most
// nwc wide characters (4 bytes on both sides). The state isn't carried between calls, as for wcsrtombs above.
B32_THUNK(_wcsnrtombs) {
    GuestCtype ctype;
    GuestAddr dst = c.args.ptr(), srcp = c.args.ptr();
    uint32_t nwc = c.args.u32(), len = c.args.u32();
    c.args.ptr();
    GuestAddr src = c.mem.read<uint32_t>(srcp);
    std::wstring wide;
    bool ended = false;
    for (uint32_t i = 0; i < nwc; i++) {
        uint32_t ch = c.mem.read<uint32_t>(src + 4 * i);
        if (!ch) {
            ended = true;
            break;
        }
        wide.push_back(wchar_t(ch));
    }
    size_t count = wide.size() + (ended ? 1 : 0);
    const wchar_t *p = wide.c_str();
    mbstate_t state{};
    if (!dst) return c.ret(uint32_t(::wcsnrtombs(nullptr, &p, count, 0, &state)));
    std::vector<char> out(len + 1);
    size_t n = ::wcsnrtombs(out.data(), &p, count, len, &state);
    if (n != size_t(-1)) c.mem.copyIn(dst, out.data(), std::min<size_t>(len, p ? n : n + 1));
    c.mem.write<uint32_t>(srcp, p ? src + GuestAddr((p - wide.c_str()) * 4) : 0);
    c.ret(uint32_t(n));
}
// char *realpath(const char *path, char *resolved): resolved holds PATH_MAX
// (1024) bytes, or is allocated when NULL.
// int seteuid(uid_t) and setegid: already that user is fine; another is refused (EPERM) as for a normal program.
B32_THUNK(_seteuid) {
    uint32_t uid = c.args.u32();
    if (uid == ::geteuid()) {
        c.ret(0);
        return;
    }
    setGuestErrno(c, EPERM);
    c.ret(uint32_t(-1));
}
B32_THUNK(_setegid) {
    uint32_t gid = c.args.u32();
    if (gid == ::getegid()) {
        c.ret(0);
        return;
    }
    setGuestErrno(c, EPERM);
    c.ret(uint32_t(-1));
}
static void thunk__realpath$DARWIN_EXTSN(::b32::Call &c);
B32_THUNK(_realpath) { thunk__realpath$DARWIN_EXTSN(c); }
B32_THUNK(_realpath$DARWIN_EXTSN) {
    const char *path = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    char resolved[PATH_MAX];
    if (!::realpath(path, resolved)) {
        c.ret(0);
        return;
    }
    if (!out) out = c.heap.alloc(uint32_t(std::strlen(resolved) + 1));
    c.mem.copyIn(out, resolved, std::strlen(resolved) + 1);
    c.ret(out);
}

// No terminal behind the guest's descriptors.
B32_THUNK(_tcgetattr) {
    errno = ENOTTY;
    c.ret(uint32_t(-1));
}
B32_THUNK(_tcsetattr) {
    errno = ENOTTY;
    c.ret(uint32_t(-1));
}

// --- environment and syslog --------------------------------------------------------------------

// With B32_TRACE_GETENV, setenv and unsetenv are logged as well.
B32_THUNK(_setenv) {
    const char *name = c.mem.cstr(c.args.ptr());
    const char *value = c.mem.cstr(c.args.ptr());
    int overwrite = c.args.i32();
    if (::getenv("B32_TRACE_GETENV")) log("setenv(%s, %s, %d)", name, value, overwrite);
    c.ret(uint32_t(::setenv(name, value, overwrite)));
}
// int putenv(char *string): "NAME=value", copied, so the guest's string needn't live on.
B32_THUNK(_putenv) {
    std::string entry = c.mem.cstr(c.args.ptr());
    size_t equals = entry.find('=');
    if (equals == std::string::npos || equals == 0) {
        setGuestErrno(c, EINVAL);
        return c.ret(uint32_t(-1));
    }
    retErrno(c, ::setenv(entry.substr(0, equals).c_str(), entry.c_str() + equals + 1, 1));
}
B32_THUNK(_unsetenv) {
    const char *name = c.mem.cstr(c.args.ptr());
    if (::getenv("B32_TRACE_GETENV")) log("unsetenv(%s)", name);
    c.ret(uint32_t(::unsetenv(name)));
}

// syslog goes to Bridge32's log.
B32_THUNK(_openlog) {}
B32_THUNK(_closelog) {}
B32_THUNK(_syslog) {
    c.args.i32();  // priority
    log("syslog: %s", formatGuest(c, c.mem.cstr(c.args.ptr()), c.args).c_str());
}

// --- process and system -------------------------------------------------------------------------

B32_THUNK(__Exit) {
    int status = c.args.i32();
    if (ForkChild *child = forkChild) return child->exited(c, status);
    log("guest called _Exit(%d) from 0x%08x", status, c.cpu.returnAddress());
    c.rt.exit(status);
}

// long sysconf(int): long is 32-bit in the guest, and pages are 4 KB there.
B32_THUNK(_sysconf) {
    int name = c.args.i32();
    long value = name == _SC_PAGESIZE ? 4096 : ::sysconf(name);
    // The most open files, 10240 (OPEN_MAX, sys/syslimits.h) where the Mac has no limit now: LibreOffice looks at each number up to it as it starts, and a process
    // that it started again had two thousand million.
    if (name == _SC_OPEN_MAX && (value < 0 || value > 10240)) value = 10240;
    c.ret(uint32_t(int32_t(std::min<long>(value, INT32_MAX))));
}

// double difftime(time_t, time_t): time_t is 32-bit in the guest.
B32_THUNK(_difftime) {
    int32_t end = c.args.i32();
    c.retF64(double(end) - double(c.args.i32()));
}

// int utime(const char *, const struct utimbuf *): { time_t actime, modtime } of 32-bit words.
B32_THUNK(_utime) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    const char *path = hostName.c_str();
    GuestAddr times = c.args.ptr();
    struct utimbuf host = {};
    if (times) host = {c.mem.read<int32_t>(times), c.mem.read<int32_t>(times + 4)};
    c.ret(uint32_t(::utime(path, times ? &host : nullptr)));
}

// bool __availability_version_check(uint32_t count, dyld_build_version_t versions[]):
// behind @available. Each { platform, version } is checked against the iOS
// the guest was built for (B32GuestSDKVersion): code needing anything newer
// was compiled out of it, so taking those branches would only reach
// half-built paths (SDL then names controllers in a way its own mapping
// database doesn't know). Without the key, everything is available.
namespace {
uint32_t guestIOSVersion() {
    static uint32_t version = [] {
        CFStringRef value = static_cast<CFStringRef>(
            CFBundleGetValueForInfoDictionaryKey(CFBundleGetMainBundle(), CFSTR("B32GuestSDKVersion")));
        char text[32] = {};
        if (!value || CFGetTypeID(value) != CFStringGetTypeID() ||
            !CFStringGetCString(value, text, sizeof text, kCFStringEncodingUTF8))
            return UINT32_MAX;
        unsigned major = 0, minor = 0, patch = 0;
        std::sscanf(text, "%u.%u.%u", &major, &minor, &patch);
        return (major << 16) | (minor << 8) | patch;  // dyld's packed xxxx.yy.zz
    }();
    return version;
}
constexpr uint32_t kPlatformIOS = 2;
}  // namespace

B32_THUNK(__availability_version_check) {
    uint32_t count = c.args.u32();
    GuestAddr versions = c.args.ptr();
    for (uint32_t i = 0; i < count; i++) {
        uint32_t platform = c.mem.read<uint32_t>(versions + i * 8), version = c.mem.read<uint32_t>(versions + i * 8 + 4);
        if (platform == kPlatformIOS && version > guestIOSVersion()) {
            c.ret(0);
            return;
        }
    }
    c.ret(1);
}

// --- more files ----------------------------------------------------------------------------------

// ssize_t pread(int, void *, size_t, off_t) and pwrite: off_t is 64-bit.
B32_THUNK(_pread) {
    int fd = c.args.i32();
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    off_t offset = off_t(c.args.u64());
    c.ret(uint32_t(::pread(fd, c.mem.ptr<void>(buf), size, offset)));
}
B32_THUNK(_pwrite) {
    int fd = c.args.i32();
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    off_t offset = off_t(c.args.u64());
    c.ret(uint32_t(::pwrite(fd, c.mem.ptr<void>(buf), size, offset)));
}

// POSIX AIO, as Sonic & SEGA All-Stars Racing streams its data: the read is
// done at once, and its result kept for aio_error and aio_return. Guest
// struct aiocb: { int aio_fildes; off_t aio_offset (4-aligned);
// volatile void *aio_buf; size_t aio_nbytes; ... }.
namespace {
struct AioResult {
    int32_t result;
    int error;
};
std::mutex aioLock;
std::unordered_map<GuestAddr, AioResult> aioResults;  // by guest aiocb
}  // namespace

B32_THUNK(_aio_read) {
    GuestAddr cb = c.args.ptr();
    int fd = c.mem.read<int32_t>(cb);
    off_t offset = off_t(c.mem.read<uint64_t>(cb + 4));
    GuestAddr buf = c.mem.read<uint32_t>(cb + 12);
    uint32_t size = c.mem.read<uint32_t>(cb + 16);
    ssize_t n = ::pread(fd, c.mem.ptr<void>(buf), size, offset);
    AioResult result{int32_t(n), n < 0 ? errno : 0};
    std::lock_guard guard(aioLock);
    aioResults[cb] = result;
    c.ret(0);
}
B32_THUNK(_aio_error) {
    GuestAddr cb = c.args.ptr();
    std::lock_guard guard(aioLock);
    auto it = aioResults.find(cb);
    c.ret(uint32_t(it == aioResults.end() ? EINVAL : it->second.error));
}
B32_THUNK(_aio_return) {
    GuestAddr cb = c.args.ptr();
    std::lock_guard guard(aioLock);
    auto it = aioResults.find(cb);
    AioResult result = it == aioResults.end() ? AioResult{-1, EINVAL} : it->second;
    if (it != aioResults.end()) aioResults.erase(it);
    if (result.result < 0) setGuestErrno(c, result.error);
    c.ret(uint32_t(result.result));
}
B32_THUNK(_ftruncate) {
    int fd = c.args.i32();
    c.ret(uint32_t(::ftruncate(fd, off_t(c.args.u64()))));
}
B32_THUNK(_fsync) { c.ret(uint32_t(::fsync(c.args.i32()))); }
// int fchdir(int fd): the guest's descriptors are the host's (toycars returns to a folder it opened).
B32_THUNK(_fchdir) { retErrno(c, ::fchdir(c.args.i32())); }
B32_THUNK(_fchmod) {
    int fd = c.args.i32();
    c.ret(uint32_t(::fchmod(fd, mode_t(c.args.u32()))));
}
B32_THUNK(_fchown) {
    int fd = c.args.i32();
    uid_t owner = c.args.u32();
    retErrno(c, ::fchown(fd, owner, c.args.u32()));
}
B32_THUNK(_flock) {
    int fd = c.args.i32();
    c.ret(uint32_t(::flock(fd, c.args.i32())));
}
// ssize_t readlink(const char *, char *, size_t)
B32_THUNK(_readlink) {
    const char *path = c.mem.cstr(c.args.ptr());
    GuestAddr buf = c.args.ptr();
    uint32_t size = c.args.u32();
    retErrno(c, ::readlink(unwrapped(path).c_str(), c.mem.ptr<char>(buf), size));  // EINVAL where a Mac had no link
}
B32_THUNK(_symlink) {
    const char *target = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::symlink(target, c.mem.cstr(c.args.ptr()))));
}
// int link(const char *existing, const char *new) (Algodoo)
B32_THUNK(_link) {
    const char *existing = c.mem.cstr(c.args.ptr());
    retErrno(c, ::link(existing, c.mem.cstr(c.args.ptr())));
}
// char *mkdtemp(char *template): fills in the guest's template in place.
B32_THUNK(_mkdtemp) {
    GuestAddr path = c.args.ptr();
    c.ret(::mkdtemp(c.mem.ptr<char>(path)) ? path : 0);
}

namespace {
// Two guest timevals (atime, mtime), or none for "now".
bool readTimes(Call &c, GuestAddr times, struct timeval out[2]) {
    if (!times) return false;
    for (int i = 0; i < 2; i++) out[i] = {c.mem.read<int32_t>(times + i * 8), c.mem.read<int32_t>(times + i * 8 + 4)};
    return true;
}
}  // namespace

B32_THUNK(_utimes) {
    std::string hostName = hfsName(c.mem.cstr(c.args.ptr()));
    const char *path = hostName.c_str();
    struct timeval times[2];
    c.ret(uint32_t(::utimes(path, readTimes(c, c.args.ptr(), times) ? times : nullptr)));
}
B32_THUNK(_futimes) {
    int fd = c.args.i32();
    struct timeval times[2];
    c.ret(uint32_t(::futimes(fd, readTimes(c, c.args.ptr(), times) ? times : nullptr)));
}

// File system details (struct statfs differs between the ABIs) aren't
// offered; callers fall back to statvfs, which is converted.
#if !defined(B32_GUEST_MAC)  // the Mac's are in macos.cpp
B32_THUNK(_fstatfs) {
    setGuestErrno(c, ENOTSUP);
    c.ret(uint32_t(-1));
}
B32_THUNK(_getfsstat) {
    setGuestErrno(c, ENOTSUP);
    c.ret(uint32_t(-1));
}
#endif
B32_THUNK(_fsctl) {
    setGuestErrno(c, ENOTSUP);
    c.ret(uint32_t(-1));
}

// --- users and processes --------------------------------------------------------------------------

B32_THUNK(_geteuid) { c.ret(::geteuid()); }

// struct passwd *getpwuid(uid_t): the guest's is ten words { pw_name, pw_passwd,
// pw_uid, pw_gid, pw_change, pw_class, pw_gecos, pw_dir, pw_shell, pw_expire },
// built once from the host's entry, with the app's own home directory.
namespace {
GuestAddr currentUserEntry(Call &c) {
    static GuestAddr entry = 0;
    if (!entry) {
        const struct passwd *pw = ::getpwuid(::getuid());
        entry = c.heap.calloc(1, 40);
        GuestAddr empty = c.rt.internString("");
        uint32_t words[10] = {c.rt.internString(pw ? pw->pw_name : "mobile"), empty, ::getuid(), ::getgid(), 0,
                              empty, c.rt.internString(pw ? pw->pw_gecos : "Mobile User"),
                              c.rt.internString(getenv("HOME") ? getenv("HOME") : "/"), c.rt.internString("/bin/sh"), 0};
        c.mem.writeWords(entry, words, sizeof words);
    }
    return entry;
}
}  // namespace

B32_THUNK(_getpwuid) {
    c.args.u32();
    c.ret(currentUserEntry(c));
}
// Only the current user exists as far as the guest can tell.
B32_THUNK(_getpwnam) {
    const char *name = c.mem.cstr(c.args.ptr());
    const struct passwd *pw = ::getpwuid(::getuid());
    c.ret(pw && std::strcmp(name, pw->pw_name) == 0 ? currentUserEntry(c) : 0);
}
// A guest is the user it runs as; dropping privileges has nothing to do.
B32_THUNK(_setuid) { c.ret(0); }
B32_THUNK(_setgid) { c.ret(0); }
B32_THUNK(_mktemp) {
    GuestAddr path = c.args.ptr();
    ::mktemp(c.mem.ptr<char>(path));
    c.ret(path);
}

#if !defined(B32_GUEST_MAC)
// An iOS guest can't start other programs (a Mac guest can: spawn.cpp).
B32_THUNK(_execv) {
    setGuestErrno(c, ENOTSUP);
    c.ret(uint32_t(-1));
}
B32_THUNK(_execvp) {
    setGuestErrno(c, ENOTSUP);
    c.ret(uint32_t(-1));
}
#endif
// The paths of a command HEAD PATH... whose paths are each in double or single quotes or plain words with nothing a
// shell would expand but a leading "~/" (the home folder, as the shell reads it), or false for any other command.
static bool plainPaths(const std::string &command, const std::string &head, std::vector<std::string> &paths) {
    if (command.compare(0, head.size(), head) != 0) return false;
    size_t i = head.size();
    while (i < command.size()) {
        if (command[i] == ' ') { ++i; continue; }
        std::string path;
        if (command[i] == '"' || command[i] == '\'') {
            char quote = command[i];
            size_t end = command.find(quote, i + 1);
            if (end == std::string::npos) return false;
            path = command.substr(i + 1, end - i - 1);
            if (quote == '"' && path.find_first_of("$`\\") != std::string::npos) return false;
            i = end + 1;
        } else {
            size_t end = command.find(' ', i);
            if (end == std::string::npos) end = command.size();
            path = command.substr(i, end - i);
            if (path.compare(0, 2, "~/") == 0)
                if (const char *home = getenv("HOME")) path = home + path.substr(1);
            if (path.find_first_of("$`\\\"'*?[]{}~;&|<>()!#") != std::string::npos) return false;
            i = end;
        }
        if (path.empty()) return false;
        paths.push_back(path);
    }
    return !paths.empty();
}

// int system(const char *command): no shell either; system(NULL) asks whether there is one. A plain "mkdir -p",
// "mkdir" or "chmod OCTAL" of such paths is done here, as the shell would: Playground SDK games make their save
// folders that way (Making Mr. Right's ~/Library/GameBrains/<game>/user, whose prefsdb.dat could not be written
// without it), and Rats and Spears makes ~/Library/Rats-and-Spears with "mkdir" and "chmod 777".
B32_THUNK(_system) {
    GuestAddr command = c.args.ptr();
    if (!command) {
        c.ret(0);
        return;
    }
    std::string text = c.mem.cstr(command);
    std::vector<std::string> paths;
    bool parents = plainPaths(text, "mkdir -p ", paths);
    if (parents || plainPaths(text, "mkdir ", paths)) {
        bool ok = true;
        for (const std::string &path : paths) {
            std::error_code error;
            if (parents) std::filesystem::create_directories(path, error);
            else if (!std::filesystem::create_directory(path, error)) ok = false;
            if (error) ok = false;
        }
        log("system(\"%s\") done here (%s)", text.c_str(), ok ? "made" : "failed");
        c.ret(ok ? 0 : uint32_t(1 << 8));  // the exit status as wait() reports it
        return;
    }
    // chmod with an octal mode: the mode's digits, then the paths.
    if (text.compare(0, 6, "chmod ") == 0) {
        size_t end = text.find(' ', 6);
        std::string mode = end == std::string::npos ? "" : text.substr(6, end - 6);
        if (!mode.empty() && mode.size() <= 4 && mode.find_first_not_of("01234567") == std::string::npos &&
            plainPaths(text, text.substr(0, end + 1), paths)) {
            bool ok = true;
            for (const std::string &path : paths)
                if (chmod(path.c_str(), mode_t(std::stoul(mode, nullptr, 8))) != 0) ok = false;
            log("system(\"%s\") done here (%s)", text.c_str(), ok ? "changed" : "failed");
            c.ret(ok ? 0 : uint32_t(1 << 8));
            return;
        }
    }
    if (openByCommand(text)) {
        log("system(\"%s\"): opened", text.c_str());
        return c.ret(0);
    }
    log("system(\"%s\") ignored", text.c_str());
    c.ret(uint32_t(-1));
}

// --- logging: os_log goes nowhere -----------------------------------------------------------------
// os_log_type_enabled says no, so code that checks first skips building messages.

B32_DATA(__os_log_default, 4) {}
// os_log_t os_log_create(const char *subsystem, const char *category): any
// non-NULL value works, since every os_log call ignores it.
B32_THUNK(_os_log_create) { c.ret(c.rt.dataSymbol("__os_log_default")); }
B32_THUNK(_os_log_type_enabled) { c.ret(0); }
B32_THUNK(__os_log_impl) {}
// size_t _os_log_pack_size(size_t os_log_format_size): a header plus the arguments.
B32_THUNK(__os_log_pack_size) { c.ret(c.args.u32() + 32); }
// uint8_t *_os_log_pack_fill(os_log_pack_t pack, size_t size, int errno, const void *dso, const char *fmt):
// the arguments go right after the header.
B32_THUNK(__os_log_pack_fill) {
    GuestAddr pack = c.args.ptr();
    c.ret(pack + 32);
}
B32_THUNK(_os_log_pack_send) { c.ret(0); }

// --- UUIDs (uuid_t is 16 bytes in both) -------------------------------------------------------------

B32_THUNK(_uuid_generate) { ::uuid_generate(c.mem.ptr<unsigned char>(c.args.ptr())); }
B32_THUNK(_uuid_generate_time) { ::uuid_generate_time(c.mem.ptr<unsigned char>(c.args.ptr())); }
B32_THUNK(_uuid_generate_random) { ::uuid_generate_random(c.mem.ptr<unsigned char>(c.args.ptr())); }
B32_THUNK(_uuid_unparse) {
    const unsigned char *uu = c.mem.ptr<unsigned char>(c.args.ptr());
    ::uuid_unparse(uu, c.mem.ptr<char>(c.args.ptr()));
}
B32_THUNK(_uuid_unparse_lower) {
    const unsigned char *uu = c.mem.ptr<unsigned char>(c.args.ptr());
    ::uuid_unparse_lower(uu, c.mem.ptr<char>(c.args.ptr()));
}
B32_THUNK(_uuid_unparse_upper) {
    const unsigned char *uu = c.mem.ptr<unsigned char>(c.args.ptr());
    ::uuid_unparse_upper(uu, c.mem.ptr<char>(c.args.ptr()));
}
B32_THUNK(_uuid_clear) { ::uuid_clear(c.mem.ptr<unsigned char>(c.args.ptr())); }
B32_THUNK(_uuid_is_null) { c.ret(uint32_t(::uuid_is_null(c.mem.ptr<unsigned char>(c.args.ptr())))); }
B32_THUNK(_uuid_copy) {
    unsigned char *dst = c.mem.ptr<unsigned char>(c.args.ptr());
    ::uuid_copy(dst, c.mem.ptr<unsigned char>(c.args.ptr()));
}
B32_THUNK(_uuid_compare) {
    const unsigned char *a = c.mem.ptr<unsigned char>(c.args.ptr());
    c.ret(uint32_t(::uuid_compare(a, c.mem.ptr<unsigned char>(c.args.ptr()))));
}
B32_THUNK(_uuid_parse) {
    const char *in = c.mem.cstr(c.args.ptr());
    c.ret(uint32_t(::uuid_parse(in, c.mem.ptr<unsigned char>(c.args.ptr()))));
}

// int glob(const char *pattern, int flags, int (*errfunc)(const char *, int), glob_t *g) and
// void globfree(glob_t *g): the host's glob, its matches copied into guest memory. The i386 glob_t is
// { gl_pathc, gl_matchc, gl_offs, gl_flags, gl_pathv, gl_errfunc, then five directory function pointers }
// (44 bytes). GLOB_ALTDIRFUNC's functions and the error callback are guest code and aren't called; GLOB_APPEND
// keeps the guest's earlier matches, and GLOB_DOOFFS leaves gl_offs empty slots in front. (Trine lists its data
// files with it.)
B32_THUNK(_glob) {
    const char *pattern = c.mem.cstr(c.args.ptr());
    int flags = c.args.i32();
    c.args.ptr();  // errfunc
    GuestAddr g = c.args.ptr();
    constexpr int kAppend = 0x1, kDoOffs = 0x2, kAltDirFunc = 0x40;
    std::vector<GuestAddr> earlier;
    uint32_t offs = (flags & kDoOffs) ? c.mem.read<uint32_t>(g + 8) : 0;
    GuestAddr oldPathv = c.mem.read<uint32_t>(g + 16);
    if ((flags & kAppend) && oldPathv) {
        uint32_t count = c.mem.read<uint32_t>(g);
        for (uint32_t i = 0; i < count; i++) earlier.push_back(c.mem.read<uint32_t>(oldPathv + (offs + i) * 4));
        c.heap.free(oldPathv);
    }
    glob_t host{};
    int rc = ::glob(pattern, flags & ~(kAppend | kDoOffs | kAltDirFunc), nullptr, &host);
    std::vector<GuestAddr> paths = earlier;
    for (size_t i = 0; rc == 0 && i < host.gl_pathc; i++) {
        size_t n = std::strlen(host.gl_pathv[i]) + 1;
        GuestAddr copy = c.heap.alloc(uint32_t(n));
        c.mem.copyIn(copy, host.gl_pathv[i], n);
        paths.push_back(copy);
    }
    uint32_t matched = rc == 0 ? uint32_t(host.gl_matchc) : 0;
    globfree(&host);
    // As the system's: with nothing matched (and nothing kept), gl_pathv stays NULL, which callers test (Trine).
    GuestAddr pathv = 0;
    if (!paths.empty() || offs) {
        pathv = c.heap.calloc(offs + uint32_t(paths.size()) + 1, 4);
        for (size_t i = 0; i < paths.size(); i++) c.mem.write<uint32_t>(pathv + uint32_t(offs + i) * 4, paths[i]);
    }
    c.mem.write<uint32_t>(g, uint32_t(paths.size()));
    c.mem.write<uint32_t>(g + 4, matched);
    c.mem.write<uint32_t>(g + 8, offs);  // 0 without GLOB_DOOFFS, as the system's sets it
    c.mem.write<uint32_t>(g + 12, uint32_t(flags));
    c.mem.write<uint32_t>(g + 16, pathv);
    c.ret(uint32_t(rc));
}
B32_THUNK(_globfree) {
    GuestAddr g = c.args.ptr();
    if (!g) return;
    GuestAddr pathv = c.mem.read<uint32_t>(g + 16);
    if (!pathv) return;
    uint32_t count = c.mem.read<uint32_t>(g);
    uint32_t offs = (c.mem.read<uint32_t>(g + 12) & 0x2) ? c.mem.read<uint32_t>(g + 8) : 0;  // GLOB_DOOFFS
    for (uint32_t i = 0; i < count; i++)
        if (GuestAddr p = c.mem.read<uint32_t>(pathv + (offs + i) * 4)) c.heap.free(p);
    c.heap.free(pathv);
    c.mem.write<uint32_t>(g, 0);
    c.mem.write<uint32_t>(g + 16, 0);
}

// System V shared memory, within this process: a segment is a block of guest memory, made at its first shmat
// and the same block at every later one. Nothing else attaches to it, as nothing else runs the guest's code. Adobe
// AIR's runtime asks for one at start.
namespace {
struct ShmSegment {
    uint32_t size = 0;
    GuestAddr block = 0;
    uint32_t attached = 0;
    bool removed = false;
};
std::mutex shmLock;
std::map<int32_t, ShmSegment> shmSegments;
std::map<int32_t, int32_t> shmByKey;
int32_t nextShmId = 0x5100;
}  // namespace
// int shmget(key_t, size_t, int flags): IPC_PRIVATE (0) is always new; another key finds its segment unless
// IPC_CREAT | IPC_EXCL (01000 | 02000) asks for a new one.
B32_THUNK(_shmget) {
    int32_t key = c.args.i32();
    uint32_t size = c.args.u32();
    int32_t flags = c.args.i32();
    std::lock_guard guard(shmLock);
    if (key != 0)
        if (auto it = shmByKey.find(key); it != shmByKey.end()) {
            if ((flags & 03000) == 03000) {
                c.ret(uint32_t(-1));
                return;
            }
            c.ret(uint32_t(it->second));
            return;
        }
    if (key != 0 && !(flags & 01000)) {
        c.ret(uint32_t(-1));
        return;
    }
    int32_t id = nextShmId++;
    shmSegments[id].size = size;
    if (key != 0) shmByKey[key] = id;
    c.ret(uint32_t(id));
}
// void *shmat(int, const void *, int): the segment's block, zeroed when first made.
B32_THUNK(_shmat) {
    int32_t id = c.args.i32();
    std::lock_guard guard(shmLock);
    auto it = shmSegments.find(id);
    if (it == shmSegments.end()) {
        c.ret(uint32_t(-1));
        return;
    }
    ShmSegment &segment = it->second;
    if (!segment.block) segment.block = c.heap.calloc(1, std::max(segment.size, 1u));
    segment.attached++;
    c.ret(segment.block);
}
// int shmdt(const void *): a segment marked removed goes when nothing has it attached.
B32_THUNK(_shmdt) {
    GuestAddr addr = c.args.ptr();
    std::lock_guard guard(shmLock);
    for (auto it = shmSegments.begin(); it != shmSegments.end(); ++it)
        if (it->second.block == addr) {
            if (it->second.attached) it->second.attached--;
            if (it->second.removed && !it->second.attached) {
                c.heap.free(addr);
                shmSegments.erase(it);
            }
            c.ret(0);
            return;
        }
    c.ret(uint32_t(-1));
}
// int shmctl(int, int cmd, struct shmid_ds *): IPC_RMID (0) marks the segment to go at its last shmdt; IPC_STAT (2)
// gives its size and attach count. The struct is i386's older one for shmctl (48 bytes: shm_segsz at 16, shm_nattch at
// 28) and the newer one for shmctl$UNIX2003 (56: 24 and 36), as the 10.6 SDK's sys/shm.h lays them out. Written as 64
// bytes, it ran over Adobe AIR's own on its stack and took a register it had saved there.
namespace {
void shmControl(Call &c, bool unix2003) {
    int32_t id = c.args.i32(), cmd = c.args.i32();
    GuestAddr buf = c.args.ptr();
    std::lock_guard guard(shmLock);
    auto it = shmSegments.find(id);
    if (it == shmSegments.end()) {
        c.ret(uint32_t(-1));
        return;
    }
    if (cmd == 0) {
        it->second.removed = true;
        if (!it->second.attached) {
            if (it->second.block) c.heap.free(it->second.block);
            shmSegments.erase(it);
        }
    } else if (cmd == 2 && buf) {
        const uint32_t size = unix2003 ? 56 : 48, segsz = unix2003 ? 24 : 16, nattch = unix2003 ? 36 : 28;
        for (uint32_t i = 0; i < size; i += 4) c.mem.write<uint32_t>(buf + i, 0);
        c.mem.write<uint32_t>(buf + segsz, it->second.size);
        c.mem.write<uint16_t>(buf + nattch, uint16_t(it->second.attached));
    }
    c.ret(0);
}
}  // namespace
B32_THUNK(_shmctl) { shmControl(c, false); }
B32_THUNK(_shmctl$UNIX2003) { shmControl(c, true); }

// int tgetent(char *bp, const char *name), tgetnum(const char *id), tgetflag, char *tgetstr(const char *id, char **area), tgoto, int tputs(const char *, int, int
// (*)(int)) (termcap in libncurses): no terminal is described, -1 for "no database". A guest's output is a pipe or a log (VideoSpec's mplayer).
B32_THUNK(_tgetent) { c.ret(uint32_t(-1)); }
B32_THUNK(_tgetnum) { c.ret(uint32_t(-1)); }
B32_THUNK(_tgetflag) { c.ret(0); }
B32_THUNK(_tgetstr) { c.ret(0); }
B32_THUNK(_tgoto) { c.ret(0); }
B32_THUNK(_tputs) { c.ret(0); }
// void *memccpy(void *to, const void *from, int byte, size_t count): copied up to and with the byte, and the place after it, or 0.
B32_THUNK(_memccpy) {
    const GuestAddr to = c.args.ptr(), from = c.args.ptr();
    const uint8_t byte = uint8_t(c.args.u32());
    const uint32_t count = c.args.u32();
    for (uint32_t i = 0; i < count; i++) {
        const uint8_t v = c.mem.read<uint8_t>(from + i);
        c.mem.write<uint8_t>(to + i, v);
        if (v == byte) return c.ret(to + i + 1);
    }
    c.ret(0);
}
