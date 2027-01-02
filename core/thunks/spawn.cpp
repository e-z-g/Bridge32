// Starting other programs: exec, fork and vfork followed by exec, posix_spawn, and waiting for them.
//
// A child is a host process. A Mach-O program for this guest's CPU runs in a new copy of this
// launcher (b32-run and the app shell both take --b32-exec <path> <argv...>); anything else, a script
// or a host tool, runs as itself. Descriptors, the working directory and the environment are the
// host's, which the guest shares, so the child inherits them as it would on a Mac.
//
// fork and vfork are both vfork. The child runs in the parent's place, on its stack, until it execs
// or exits (the CPU's half of that is in core/arch); meanwhile the dup2s and closes it makes are
// saved for the program it starts instead of done. Then the parent carries on from fork, given the
// child's pid. A child that exits without starting anything leaves a pid that only wait knows,
// which reports its status.

#include "Thunks.h"

#include "core/Log.h"
#include "core/Runtime.h"

#include <sys/stat.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach-o/dyld.h>

#include <csignal>
#include <fcntl.h>
#include <spawn.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>
#include <sstream>
#include <set>
#include <cctype>

extern char **environ;

using namespace b32;

namespace {

// B32_TRACE_SPAWN=1 logs each program started.
const bool traceSpawn = getenv("B32_TRACE_SPAWN") != nullptr;

#if defined(B32_GUEST_PPC)
constexpr uint32_t kGuestCpuType = 18;  // CPU_TYPE_POWERPC
#else
constexpr uint32_t kGuestCpuType = 7;  // CPU_TYPE_I386
#endif

const std::string &launcher() {
    static const std::string path = [] {
        char buf[PATH_MAX];
        uint32_t size = sizeof buf;
        return _NSGetExecutablePath(buf, &size) == 0 ? std::string(buf) : std::string();
    }();
    return path;
}

// Whether `path` is a Mach-O program this guest's CPU runs: thin, or fat with a slice for it.
bool runsAsGuest(const std::string &path) {
    int fd = ::open(path.c_str(), O_RDONLY);
    if (fd < 0) return false;
    uint8_t head[4096];
    ssize_t n = ::read(fd, head, sizeof head);
    ::close(fd);
    if (n < 8) return false;
    auto be32 = [&](size_t o) { return uint32_t(head[o]) << 24 | uint32_t(head[o + 1]) << 16 | uint32_t(head[o + 2]) << 8 | head[o + 3]; };
    auto le32 = [&](size_t o) { return uint32_t(head[o + 3]) << 24 | uint32_t(head[o + 2]) << 16 | uint32_t(head[o + 1]) << 8 | head[o]; };
    if (be32(0) == 0xcafebabe) {
        uint32_t count = be32(4);
        for (uint32_t i = 0; i < count && 8 + 20 * size_t(i) + 20 <= size_t(n); i++)
            if (be32(8 + 20 * size_t(i)) == kGuestCpuType) return true;
        return false;
    }
    if (le32(0) == 0xfeedface) return le32(4) == kGuestCpuType;  // little-endian: i386
    if (be32(0) == 0xfeedface) return be32(4) == kGuestCpuType;  // big-endian: PowerPC
#if defined(B32_GUEST_PPC)
    // A CFM program: a PEF container ("Joy!peff") for PowerPC ("pwpc") (the Director projector Subway Scramble's
    // DRM wrapper writes and opens).
    if (be32(0) == 0x4a6f7921 && be32(4) == 0x70656666 && be32(8) == 0x70777063) return true;
#endif
    return false;
}

// Whether macOS runs `path` only under Rosetta: a Mach-O program with x86_64 code and no arm64.
bool needsRosetta(const std::string &path) {
    int fd = ::open(path.c_str(), O_RDONLY);
    if (fd < 0) return false;
    uint8_t head[4096];
    ssize_t n = ::read(fd, head, sizeof head);
    ::close(fd);
    if (n < 8) return false;
    auto be32 = [&](size_t o) { return uint32_t(head[o]) << 24 | uint32_t(head[o + 1]) << 16 | uint32_t(head[o + 2]) << 8 | head[o + 3]; };
    constexpr uint32_t kIntel64 = 0x01000007, kArm64 = 0x0100000c;
    if (be32(0) == 0xcffaedfe) return be32(4) == 0x07000001;  // 64-bit and little-endian, as the file's bytes are
    if (be32(0) != 0xcafebabe) return false;
    bool intel = false;
    const uint32_t count = be32(4);
    for (uint32_t i = 0; i < count && 8 + 20 * size_t(i) + 20 <= size_t(n); i++) {
        const uint32_t cpu = be32(8 + 20 * size_t(i));
        if (cpu == kArm64) return false;
        intel |= cpu == kIntel64;
    }
    return intel;
}

// The words that a command of `program` prints.
std::set<std::string> printedWords(const std::string &program, const char *arguments) {
    std::set<std::string> words;
    std::string quoted = "'";
    for (char ch : program) quoted += ch == '\'' ? std::string("'\\''") : std::string(1, ch);
    FILE *out = ::popen((quoted + "' " + arguments + " 2>/dev/null </dev/null").c_str(), "r");
    if (!out) return words;
    char line[4096];
    while (std::fgets(line, sizeof line, out)) {
        std::istringstream in(line);
        for (std::string word; in >> word;) words.insert(word);
    }
    ::pclose(out);
    return words;
}

// Whether the ffmpeg or ffprobe at `program` has every option and every codec that `args` name. An option may end in a
// stream (-profile:v), and one that is on or off may begin with "no".
bool ffmpegAccepts(const std::string &program, const std::vector<std::string> &args) {
    static std::mutex lock;
    static std::map<std::string, std::pair<std::set<std::string>, std::set<std::string>>> known;
    std::lock_guard guard(lock);
    auto &[options, codecs] = known[program];
    if (options.empty()) {
        for (const std::string &word : printedWords(program, "-hide_banner -h full"))
            if (word.size() > 1 && word[0] == '-') options.insert(word.substr(1, word.find_first_of(":[<", 1) - 1));
        if (!options.empty()) options.insert({"i", "s"});  // the full help leaves these two out
        codecs = printedWords(program, "-hide_banner -encoders");
        codecs.merge(printedWords(program, "-hide_banner -decoders"));
        codecs.insert("copy");
    }
    for (size_t i = 1; i < args.size(); i++) {
        const std::string &a = args[i];
        if (a.size() < 2 || a[0] != '-' || !std::isalpha(static_cast<unsigned char>(a[1]))) continue;
        const std::string option = a.substr(1, a.find(':') == std::string::npos ? std::string::npos : a.find(':') - 1);
        if (!options.count(option) && !(option.starts_with("no") && options.count(option.substr(2)))) {
            if (traceSpawn) log("%s has no option %s", program.c_str(), a.c_str());
            return false;
        }
        const bool codec = option == "c" || option == "codec" || option == "acodec" || option == "vcodec" || option == "scodec";
        if (codec && i + 1 < args.size() && !codecs.count(args[i + 1])) {
            if (traceSpawn) log("%s has no codec %s", program.c_str(), args[i + 1].c_str());
            return false;
        }
    }
    return true;
}

// The program execvp would run for `file`: itself if it names a path, else the first executable
// file of that name in PATH; empty if there's none.
std::string findProgram(const std::string &file) {
    if (file.empty() || file.find('/') != std::string::npos) return file;
    const char *path = getenv("PATH");
    std::string dirs = path ? path : "/usr/bin:/bin";
    for (size_t start = 0;;) {
        size_t end = dirs.find(':', start);
        std::string dir = dirs.substr(start, end == std::string::npos ? std::string::npos : end - start);
        std::string candidate = (dir.empty() ? std::string(".") : dir) + "/" + file;
        if (::access(candidate.c_str(), X_OK) == 0) return candidate;
        if (end == std::string::npos) return {};
        start = end + 1;
    }
}

std::vector<std::string> guestStrings(Call &c, GuestAddr list) {
    std::vector<std::string> out;
    if (!list) return out;
    for (GuestAddr p = list;; p += 4) {
        GuestAddr s = c.mem.read<uint32_t>(p);
        if (!s) break;
        out.emplace_back(c.mem.cstr(s));
    }
    return out;
}

std::vector<char *> pointers(std::vector<std::string> &strings) {
    std::vector<char *> out;
    for (auto &s : strings) out.push_back(s.data());
    out.push_back(nullptr);
    return out;
}

// A program in the wrapper's own Contents/MacOS that isn't there is the guest's, beside its main program in
// Contents/B32Guest/MacOS (tools/make-app.sh): a launcher that starts a sibling program finds its folder from the
// main bundle's executable, which is the wrapper's Bridge32 (Crayon Physics Deluxe's launcher and its Game).
std::string guestSibling(const std::string &path) {
    if (path.empty() || ::access(path.c_str(), F_OK) == 0) return path;
    std::string shell = launcher();
    size_t slash = shell.rfind('/'), mine = path.rfind('/');
    if (slash == std::string::npos || mine == std::string::npos || path.compare(0, mine, shell, 0, slash) != 0) return path;
    std::string contents = shell.substr(0, shell.rfind('/', slash - 1));
    std::string sibling = contents + "/B32Guest/MacOS" + path.substr(mine);
    if (::access(sibling.c_str(), F_OK) != 0) return path;
    if (traceSpawn) log("%s is the guest's %s", path.c_str(), sibling.c_str());
    return sibling;
}

// The main program of an application bundle, if it is one this guest's CPU runs; empty otherwise.
std::string guestAppProgram(const std::string &bundle) {
    std::string path = bundle;
    while (path.size() > 1 && path.back() == '/') path.pop_back();
    if (path.size() < 5 || path.compare(path.size() - 4, 4, ".app") != 0) return {};
    std::string program;
    if (CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, reinterpret_cast<const UInt8 *>(path.c_str()),
                                                               CFIndex(path.size()), true)) {
        if (CFBundleRef b = CFBundleCreate(nullptr, url)) {
            if (CFURLRef exe = CFBundleCopyExecutableURL(b)) {
                char buf[PATH_MAX];
                if (CFURLGetFileSystemRepresentation(exe, true, reinterpret_cast<UInt8 *>(buf), sizeof buf)) program = buf;
                CFRelease(exe);
            }
            CFRelease(b);
        }
        CFRelease(url);
    }
    if (program.empty()) {  // no Info.plist naming it: the bundle's own name
        size_t slash = path.rfind('/');
        std::string name = path.substr(slash == std::string::npos ? 0 : slash + 1);
        program = path + "/Contents/MacOS/" + name.substr(0, name.size() - 4);
    }
    return runsAsGuest(program) ? program : std::string();
}

// The program of an application tools/make-app.sh wrapped (its Info.plist names B32GuestExecutable), which starts it
// through Bridge32 by itself; empty otherwise.
std::string wrappedAppProgram(const std::string &bundle) {
    std::string program;
    if (CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, reinterpret_cast<const UInt8 *>(bundle.c_str()),
                                                               CFIndex(bundle.size()), true)) {
        if (CFBundleRef b = CFBundleCreate(nullptr, url)) {
            if (CFBundleGetValueForInfoDictionaryKey(b, CFSTR("B32GuestExecutable")))
                if (CFURLRef exe = CFBundleCopyExecutableURL(b)) {
                    char buf[PATH_MAX];
                    if (CFURLGetFileSystemRepresentation(exe, true, reinterpret_cast<UInt8 *>(buf), sizeof buf)) program = buf;
                    CFRelease(exe);
                }
            CFRelease(b);
        }
        CFRelease(url);
    }
    return program;
}

// A TransGaming Cider app with no CiderGameOptions in its Info.plist, which copies that key's string on a Finder start
// (app/mac/main.mm: GTA Vice City's Steam copy).
bool ciderWithoutOptions(const std::string &bundle) {
    bool without = false;
    if (CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, reinterpret_cast<const UInt8 *>(bundle.c_str()),
                                                               CFIndex(bundle.size()), true)) {
        if (CFBundleRef b = CFBundleCreate(nullptr, url)) {
            without = CFBundleGetValueForInfoDictionaryKey(b, CFSTR("CiderBuild")) &&
                      !CFBundleGetValueForInfoDictionaryKey(b, CFSTR("CiderGameOptions"));
            CFRelease(b);
        }
        CFRelease(url);
    }
    return without;
}

// The words of a shell command that is one `open` and nothing more: quotes and backslashes taken as a shell takes them,
// a last & dropped. Empty for any other command, one with a variable, a pattern, a pipe or a second command among them.
// `env NAME=VALUE ... open` gives the variables in `variables` (iScreensaver Designer's four helpers).
std::vector<std::string> openWords(const std::string &command, std::vector<std::string> *variables = nullptr) {
    std::vector<std::string> words;
    std::string word;
    bool inWord = false;
    char quote = 0;
    size_t end = command.find_last_not_of(" \t\n");
    if (end == std::string::npos) return {};
    if (command[end] == '&' && end && command[end - 1] != '\\' && command[end - 1] != '&') end--;
    for (size_t i = 0; i <= end; i++) {
        char ch = command[i];
        if (quote) {
            if (ch == quote) quote = 0;
            else if (quote == '"' && (ch == '$' || ch == '`')) return {};
            else if (quote == '"' && ch == '\\' && i < end && std::strchr("\"\\$`", command[i + 1])) word += command[++i];
            else word += ch;
        } else if (ch == '\'' || ch == '"') {
            quote = ch, inWord = true;
        } else if (ch == '\\') {
            if (i == end) return {};
            word += command[++i], inWord = true;
        } else if (ch == ' ' || ch == '\t') {
            if (inWord) words.push_back(word);
            word.clear(), inWord = false;
        } else if (std::strchr("$`;|&<>*?[]{}()#!\n", ch) || (ch == '~' && !inWord)) {
            return {};
        } else {
            word += ch, inWord = true;
        }
    }
    if (quote) return {};
    if (inWord) words.push_back(word);
    if (variables) {
        size_t first = !words.empty() && (words[0] == "env" || words[0] == "/usr/bin/env") ? 1 : 0;
        while (first < words.size() && words[first].find('=') != std::string::npos && words[first][0] != '=') variables->push_back(words[first++]);
        words.erase(words.begin(), words.begin() + long(first));
    }
    if (words.size() < 2 || (words[0] != "open" && words[0] != "/usr/bin/open")) return {};
    words[0] = "/usr/bin/open";
    return words;
}

// `open X.app [--args ...]`, as a guest runs it to start another application (Mono's Process.Start with
// UseShellExecute: Anna's launcher and its two editions): when X.app is one this guest's CPU runs, macOS can't
// open it, so it runs in a new copy of this launcher instead, given the arguments after --args. False if
// `argv` is not that.
bool openedGuestApp(const std::string &path, const std::vector<std::string> &argv, std::string &program,
                    std::vector<std::string> &args, bool &wrapped) {
    if (path != "/usr/bin/open") return false;
    for (size_t i = 1; i < argv.size(); i++) {
        if (argv[i] == "--args") break;
        if (argv[i].empty() || argv[i][0] == '-') continue;
        std::string exe = wrappedAppProgram(argv[i]);
        wrapped = !exe.empty();
        if (!wrapped) exe = guestAppProgram(argv[i]);
        if (exe.empty()) continue;
        program = exe;
        args = {exe};
        bool given = false;
        for (size_t j = i + 1; j < argv.size(); j++)
            if (argv[j] == "--args") {
                args.insert(args.end(), argv.begin() + long(j) + 1, argv.end());
                given = true;
                break;
            }
        // Opened with no arguments, as from the Finder: the process serial number argument older macOS passed then,
        // as the shell gives a program it starts that way (app/mac/main.mm, with the same exception for Cider).
        // SDL 1.2's SDLMain then works from the folder the app is in: Dominic Crane's Dreamscape Mystery, which
        // MacGameStore's DRM wrapper opens, finds its pictures and its save folder there.
        if (!given && !ciderWithoutOptions(argv[i])) args.push_back("-psn_0_0");
        return true;
    }
    return false;
}

// Each guest program started here in a copy of the launcher gets the write end of a pipe as B32_STARTER_PIPE,
// on which it says that it became a daemon (noteForkChildWaits, below). The read ends, by the child's pid.
std::mutex starterLock;
std::map<pid_t, int> starterPipes;
// In the child, the inherited end moves above the descriptors a guest uses, closed on exec, as Bridge32 starts.
[[maybe_unused]] const bool starterPipeMoved = [] {
    const char *fd = getenv("B32_STARTER_PIPE");
    if (!fd) return false;
    int from = std::atoi(fd), to = ::fcntl(from, F_DUPFD_CLOEXEC, 900);
    if (to < 0) return false;
    ::close(from);
    setenv("B32_STARTER_PIPE", std::to_string(to).c_str(), 1);
    return true;
}();

// Starts `path` with `argv`, in `envp` (the guest's own environment, plus Bridge32's settings) or
// the host's environment. The pid, or -errno.
pid_t start(const std::string &path, const std::vector<std::string> &argv, const std::vector<std::string> *envp,
            const posix_spawn_file_actions_t *actions, short flags = 0) {
    std::vector<std::string> args;
    std::string program = path;
    std::string opened;
    std::vector<std::string> openedArgs;
    bool wrapped = false;
    std::vector<std::string> nativeArgs = argv;
    // A shell started for the one command (Here Comes Launchman's launcher, REALbasic's Shell class).
    std::vector<std::string> shellOpen, variables;
    if (argv.size() == 3 && argv[1] == "-c" && (path == "/bin/sh" || path == "/bin/bash" || path == "/bin/tcsh" || path == "/bin/csh" || path == "/bin/zsh"))
        shellOpen = openWords(argv[2], &variables);
    if (shellOpen.empty() ? openedGuestApp(path, argv, opened, openedArgs, wrapped)
                          : openedGuestApp(shellOpen[0], shellOpen, opened, openedArgs, wrapped)) {
        if (traceSpawn) log("open %s: run as the guest's%s", opened.c_str(), wrapped ? " (a wrapped app)" : "");
        if (wrapped) {
            // A wrapped app is a whole Bridge32 application, its window, menus and bundle its own.
            program = opened;
            args = openedArgs;
        } else {
            program = launcher();
            args = {program, "--b32-exec", opened};
            args.insert(args.end(), openedArgs.begin(), openedArgs.end());
        }
    } else if (runsAsGuest(path)) {
        program = launcher();
        args = {program, "--b32-exec", path};
    } else if (std::string native = appleSiliconProgram(path, nativeArgs); !native.empty()) {
        program = native;
        args = nativeArgs;
    }
    // open returns at once, and the shell with it: the application is started in the background by a shell of the host's,
    // away from the program's pipes, which REALbasic's Shell reads to the end (the launcher's window stayed open).
    if (!shellOpen.empty() && !opened.empty()) {
        args.insert(args.begin(), {"/bin/sh", "-c", "\"$0\" \"$@\" </dev/null >/dev/null 2>&1 &"});
        args[3] = program;
        program = "/bin/sh";
        wrapped = true;  // the environment an application it opens gets, below
    }
    if (opened.empty() && (args.empty() || program == launcher())) args.insert(args.end(), argv.begin(), argv.end());
    if (args.empty()) args.push_back(path);
    std::vector<char *> argp = pointers(args);

    std::vector<std::string> env;
    if (envp) {
        env = *envp;
        for (char **e = environ; *e; e++)
            if (!std::strncmp(*e, "B32_", 4)) env.emplace_back(*e);
    }
    // An app the guest opened gets this run's environment, and as its scripted input B32_CHILD_CLICKS, not this
    // run's B32_CLICKS (a launcher's clicks), as -[NSWorkspace launchApplication:] gives it (core/appkit/appkit.mm);
    // so does a guest program run in a copy of the launcher (Subway Scramble's projector, opened by its DRM wrapper).
    if (wrapped || program == launcher()) {
        if (!envp)
            for (char **e = environ; *e; e++) env.emplace_back(*e);
        // An exec with no fork is this process going on as another program, and keeps B32_CLICKS and
        // B32_CHILD_CLICKS as they are: Savage XR's starter becomes its updater so, and the updater's child, the
        // game, has the child's clicks.
        bool sameProcess = flags & POSIX_SPAWN_SETEXEC;
        std::vector<std::string> kept;
        for (auto &e : env) {
            if (sameProcess) kept.push_back(e);
            else if (!e.compare(0, 11, "B32_CLICKS=")) continue;
            else if (!e.compare(0, 17, "B32_CHILD_CLICKS=")) kept.push_back("B32_CLICKS=" + e.substr(17));
            else kept.push_back(e);
        }
        for (auto &v : variables) {
            std::erase_if(kept, [&](const std::string &e) { return !e.compare(0, v.find('=') + 1, v, 0, v.find('=') + 1); });
            kept.push_back(v);
        }
        env = std::move(kept);
        envp = &env;
    }
    // A guest program in a copy of the launcher is joined to this one for Mach (machlink.cpp).
    int linkChild = -1, linkParent = -1;
    if (program == launcher() && envp && !(flags & POSIX_SPAWN_SETEXEC)) linkParent = machLinkForChild(linkChild);
    if (linkParent >= 0) {
        std::vector<std::string> kept;
        for (auto &e : env)
            if (e.compare(0, 14, "B32_MACH_LINK=")) kept.push_back(e);
        kept.push_back("B32_MACH_LINK=" + std::to_string(linkChild));
        env = std::move(kept);
    }
    int starter[2] = {-1, -1};
    if (program == launcher() && envp && ::pipe(starter) == 0) {
        ::fcntl(starter[0], F_SETFD, FD_CLOEXEC);
        std::vector<std::string> kept;
        for (auto &e : env)
            if (e.compare(0, 17, "B32_STARTER_PIPE=")) kept.push_back(e);
        kept.push_back("B32_STARTER_PIPE=" + std::to_string(starter[1]));
        env = std::move(kept);
    }
    std::vector<char *> envPointers = pointers(env);

    if (traceSpawn) {
        std::string line;
        for (auto &a : argv) line += " " + a;
        log("spawn %s:%s", path.c_str(), line.c_str());
    }
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    if (flags) posix_spawnattr_setflags(&attr, flags);
    if (flags & POSIX_SPAWN_SETEXEC) {
        std::fflush(stdout);
        std::fflush(stderr);
    }
    pid_t pid = 0;
    int rc = ::posix_spawn(&pid, program.c_str(), actions, &attr, argp.data(), envp ? envPointers.data() : environ);
    posix_spawnattr_destroy(&attr);
    if (traceSpawn) log("spawned %s: %s", program.c_str(), rc ? std::strerror(rc) : std::to_string(pid).c_str());
    if (linkParent >= 0) {
        ::close(linkChild);
        if (rc) ::close(linkParent);
        else machLinkChildStarted(linkParent);
    }
    if (starter[1] >= 0) {
        ::close(starter[1]);
        if (rc) {
            ::close(starter[0]);
        } else {
            std::lock_guard guard(starterLock);
            starterPipes[pid] = starter[0];
        }
    }
    return rc ? -rc : pid;
}

// Children that exited without starting a program, by the pids they were given.
std::mutex exitedLock;
std::map<pid_t, int> exited;
pid_t nextExitedPid = 1000000;  // above any real pid

// The fork child is done: it started `pid` (or exited as it). The parent resumes from fork.
void endForkChild(Call &c, pid_t pid) {
    ForkChild *child = forkChild;
    forkChild = nullptr;
    posix_spawn_file_actions_destroy(&child->actions);
    auto resume = std::move(child->resumeParent);
    delete child;
    resume(c, uint32_t(pid));
}

void exec(Call &c, const std::string &asked, const std::vector<std::string> &argv, const std::vector<std::string> *envp) {
    machLinkNoteRuntime(c.rt);
    std::string path = guestSibling(asked);
    // A relative path is the working folder's, made absolute here, so the program's folder (its @executable_path
    // libraries) is known in the new process: Savage XR's autoupdater starts the game as "silverback" from
    // Contents/Resources, which has its GLib, SDL and FMOD.
    if (!path.empty() && path[0] != '/')
        if (char *cwd = ::getcwd(nullptr, 0)) {
            path = std::string(cwd) + "/" + path;
            std::free(cwd);
        }
    if (traceSpawn) log("exec %s (%zu arguments)", path.c_str(), argv.size());
    if (path.empty() || ::access(path.c_str(), X_OK) != 0) {
        setGuestErrno(c, path.empty() ? ENOENT : errno);
        c.ret(uint32_t(-1));
        return;
    }
    if (ForkChild *child = forkChild) {
        pid_t pid = start(path, argv, envp, &child->actions);
        if (pid < 0) {
            setGuestErrno(c, -pid);
            c.ret(uint32_t(-1));
            return;
        }
        endForkChild(c, pid);
        return;
    }
    // No fork before it: the program takes this process's place.
    pid_t result = start(path, argv, envp, nullptr, POSIX_SPAWN_SETEXEC);
    setGuestErrno(c, -result);
    c.ret(uint32_t(-1));
}

// waitpid for real children and for those that only exited.
pid_t waitFor(Call &c, pid_t pid, GuestAddr status, int options) {
    {
        std::lock_guard guard(exitedLock);
        auto it = pid == -1 ? exited.begin() : exited.find(pid);
        if (it != exited.end()) {
            pid_t done = it->first;
            if (status) c.mem.write<int32_t>(status, (it->second & 0xff) << 8);
            exited.erase(it);
            return done;
        }
    }
    // A child that said it became a daemon is reported as exited with status 0, as the half of its fork that
    // exits would have been; the process itself goes on.
    auto daemonized = [&](pid_t &which) {
        std::lock_guard guard(starterLock);
        for (auto it = starterPipes.begin(); it != starterPipes.end(); ++it) {
            if (pid != -1 && it->first != pid) continue;
            char said = 0;
            int flags = ::fcntl(it->second, F_GETFL);
            ::fcntl(it->second, F_SETFL, flags | O_NONBLOCK);
            ssize_t n = ::read(it->second, &said, 1);
            ::fcntl(it->second, F_SETFL, flags);
            if (n == 1 && said == 'd') {
                which = it->first;
                ::close(it->second);
                starterPipes.erase(it);
                return true;
            }
            if (n == 0) {  // it ended without saying so: waitpid reports it
                ::close(it->second);
                starterPipes.erase(it);
                return false;
            }
        }
        return false;
    };
    bool watched;
    {
        std::lock_guard guard(starterLock);
        watched = pid == -1 ? !starterPipes.empty() : starterPipes.count(pid) > 0;
    }
    int st = 0;
    pid_t result;
    for (;;) {
        pid_t which = 0;
        if (watched && daemonized(which)) {
            if (traceSpawn) log("waitpid: %d became a daemon, reported as exited with status 0", which);
            if (status) c.mem.write<int32_t>(status, 0);
            return which;
        }
        result = ::waitpid(pid, &st, watched ? (options | WNOHANG) : options);
        if (result != 0 || !watched || (options & WNOHANG)) break;
        ::usleep(20000);
    }
    if (result > 0) {
        std::lock_guard guard(starterLock);
        if (auto it = starterPipes.find(result); it != starterPipes.end()) {
            ::close(it->second);
            starterPipes.erase(it);
        }
    }
    if (result > 0 && status) c.mem.write<int32_t>(status, st);
    return result;
}

// posix_spawn_file_actions_t is a pointer-sized handle in the guest, for the host's.
std::mutex actionsLock;
std::unordered_map<uint32_t, posix_spawn_file_actions_t *> actionsByHandle;
uint32_t nextActions = 1;

posix_spawn_file_actions_t *hostActions(Call &c, GuestAddr guest) {
    if (!guest) return nullptr;
    std::lock_guard guard(actionsLock);
    auto it = actionsByHandle.find(c.mem.read<uint32_t>(guest));
    return it == actionsByHandle.end() ? nullptr : it->second;
}

void spawn(Call &c, bool searchPath) {
    GuestAddr pidOut = c.args.ptr();
    std::string file = c.mem.cstr(c.args.ptr());
    posix_spawn_file_actions_t *actions = hostActions(c, c.args.ptr());
    c.args.ptr();  // attributes: process groups, signal masks and the like aren't the guest's to set
    std::vector<std::string> argv = guestStrings(c, c.args.ptr());
    GuestAddr envList = c.args.ptr();
    std::vector<std::string> envp = guestStrings(c, envList);
    std::string path = guestSibling(searchPath ? findProgram(file) : file);
    if (path.empty()) return c.ret(ENOENT);
    pid_t pid = start(path, argv, envList ? &envp : nullptr, actions);
    if (pid < 0) return c.ret(uint32_t(-pid));
    if (pidOut) c.mem.write<int32_t>(pidOut, pid);
    c.ret(0);
}

// `s` in single quotes, for the shell.
std::string shellQuoted(const std::string &s) {
    std::string out = "'";
    for (char ch : s) out += ch == '\'' ? std::string("'\\''") : std::string(1, ch);
    return out + "'";
}

}  // namespace

// Opens an application as `open` would: one this guest's CPU runs in a copy of the launcher (or by itself, when
// wrapped), any other by the host. The pid, or -errno.
bool b32::openByCommand(const std::string &command) {
    std::vector<std::string> words = openWords(command), args;
    std::string program;
    bool wrapped = false;
    // One web address goes to the browser (Galcon Fusion's Buy Game button). A test run only logs it, as ICLaunchURL does.
    if (words.size() == 2 && (words[1].compare(0, 7, "http://") == 0 || words[1].compare(0, 8, "https://") == 0)) {
        if (!getenv("B32_SANDBOX")) return start(words[0], words, nullptr, nullptr) > 0;
        log("%s: not opened in a test run", words[1].c_str());
        return true;
    }
    return !words.empty() && openedGuestApp(words[0], words, program, args, wrapped) && start(words[0], words, nullptr, nullptr) > 0;
}
pid_t b32::openApplication(const std::string &bundle) {
    return start("/usr/bin/open", {"/usr/bin/open", bundle}, nullptr, nullptr);
}

// Leaves out an -an or -vn before the input file when a sound or picture codec for the output follows it. ffmpeg 3.1 had no
// use for either there, and a later one leaves the sound or the picture out (RoadMovie's exports begin with -an).
static void withoutMisplacedSwitches(std::vector<std::string> &args) {
    const auto input = std::find(args.begin(), args.end(), "-i");
    auto outputHas = [&](std::initializer_list<const char *> names) {
        return std::any_of(input, args.end(), [&](const std::string &a) { return std::find(names.begin(), names.end(), a) != names.end(); });
    };
    const bool sound = outputHas({"-acodec", "-c:a", "-codec:a"}), picture = outputHas({"-vcodec", "-c:v", "-codec:v"});
    args.erase(std::remove_if(args.begin(), input, [&](const std::string &a) { return (sound && a == "-an") || (picture && a == "-vn"); }), input);
}

// An Apple silicon program to start for `path` with `args` (its name first, changed where it needs that), or an empty string. Programs of the 2010s have
// an ffmpeg inside them that is x86_64, which macOS runs under Rosetta, and only up to macOS 27 (RoadMovie). The Mac's
// ffmpeg does the same work when it has the options and the codecs of the command. B32_OWN_FFMPEG=1 leaves the program's.
std::string b32::appleSiliconProgram(const std::string &path, std::vector<std::string> &args) {
    const std::string name = path.substr(path.rfind('/') + 1);
    if ((name != "ffmpeg" && name != "ffprobe") || !needsRosetta(path)) return {};
    if (traceSpawn) {
        std::string line;
        for (const std::string &a : args) line += " " + a;
        log("an x86_64 %s:%s", name.c_str(), line.c_str());
    }
    if (getenv("B32_OWN_FFMPEG")) return {};
    const std::string installed = "/opt/homebrew/bin/" + name;
    if (::access(installed.c_str(), X_OK) || needsRosetta(installed) || !ffmpegAccepts(installed, args)) return {};
    withoutMisplacedSwitches(args);
    if (traceSpawn) log("%s: %s is started for it", path.c_str(), installed.c_str());
    return installed;
}

bool b32::guestProgramLaunch(const std::string &path, std::string &program, std::vector<std::string> &leading) {
    if (!runsAsGuest(path)) return false;
    program = launcher();
    leading = {"--b32-exec", path, path};  // the program's argv[0] is its path, as NSTask gives it
    if (traceSpawn) log("NSTask %s: run in a copy of the launcher", path.c_str());
    return true;
}

std::string b32::hostShellCommand(const std::string &command) {
    // The next word from `i` on, unquoted as the shell would: plain, or in single or double quotes. `start` is where it begins.
    size_t i = 0, start = 0;
    auto next = [&] {
        std::string word;
        start = i = std::min(command.find_first_not_of(" \t", i), command.size());
        for (char quote = 0; i < command.size(); i++) {
            char ch = command[i];
            if (quote) {
                if (ch == quote) quote = 0;
                else if (quote == '"' && ch == '\\' && i + 1 < command.size()) word += command[++i];
                else word += ch;
            } else if (ch == '\\' && i + 1 < command.size()) {
                word += command[++i];
            } else if (ch == '\'' || ch == '"') {
                quote = ch;
            } else if (ch == ' ' || ch == '\t' || ch == ';' || ch == '|' || ch == '&' || ch == '<' || ch == '>') {
                break;
            } else {
                word += ch;
            }
        }
        return word;
    };
    std::string word = next();
    // Past env, its options and its variables, to the program it starts (DiskCatalogMaker's ThumbnailGenerator).
    if (word == "env" || word == "/usr/bin/env") {
        word = next();
        while (!word.empty() && (word[0] == '-' || word.find('=') != std::string::npos)) {
            if (word == "-u" || word == "-P" || word == "-C") next();
            word = next();
        }
    }
    if (word.empty()) return command;
    // B32_TEST_PS=path: another ps for a sandboxed test run, where /bin/ps, a setuid program, may not start (bridge32_one.py).
    if (const char *ps = getenv("B32_TEST_PS"); ps && (word == "ps" || word == "/bin/ps")) return command.substr(0, start) + shellQuoted(ps) + command.substr(i);
    // openssl enc (or openssl des and the other ciphers by name) made its key from a password with MD5 until OpenSSL 1.1 and LibreSSL 2.7, and with SHA-256
    // since then. Without the digest named, what a program encrypted then does not decrypt now (Video Ambush's texts, with des).
    if (word == "openssl" || word.ends_with("/openssl")) {
        const std::string cipher = next();
        const bool ciphers = cipher == "enc" || cipher.starts_with("des") || cipher.starts_with("aes") || cipher.starts_with("bf") || cipher.starts_with("rc") ||
                             cipher.starts_with("cast") || cipher.starts_with("base64");
        if (ciphers && command.find("-md", i) == std::string::npos) return command.substr(0, i) + " -md md5" + command.substr(i);
        return command;
    }
    std::string path = findProgram(word);
    if (path.empty() || !runsAsGuest(path)) return command;
    if (traceSpawn) log("shell runs %s", path.c_str());
    // The original word stays, as the program's argv[0].
    // B32_QUIET: Bridge32's log lines stay out of the program's stderr, which the command may read (VideoSpec's ffprobe with 2>&1).
    // The launcher under the program's name, where make-app.sh put such a link, for a script that looks for the process with ps or killall.
    std::string runner = launcher();
    const std::string named = runner.substr(0, runner.rfind('/') + 1) + path.substr(path.rfind('/') + 1);
    struct stat own{}, link{};
    if (::stat(runner.c_str(), &own) == 0 && ::stat(named.c_str(), &link) == 0 && own.st_ino == link.st_ino && own.st_dev == link.st_dev) runner = named;
    return command.substr(0, start) + "B32_QUIET=1 " + shellQuoted(runner) + " --b32-exec " + shellQuoted(path) + " " + command.substr(start);
}

// Each command of a shell script (parted by ; | & a new line or a bracket outside quotes) as hostShellCommand gives it.
std::string b32::hostShellScript(const std::string &script) {
    std::string out, piece;
    char quote = 0;
    auto flush = [&] {
        out += hostShellCommand(piece);
        piece.clear();
    };
    for (size_t i = 0; i < script.size(); i++) {
        const char ch = script[i];
        if (quote) {
            piece += ch;
            if (ch == quote) quote = 0;
            else if (quote == '"' && ch == '\\' && i + 1 < script.size()) piece += script[++i];
        } else if (ch == '\\' && i + 1 < script.size()) {
            piece += ch, piece += script[++i];
        } else if (ch == '\'' || ch == '"') {
            quote = ch, piece += ch;
        } else if (ch == ';' || ch == '|' || ch == '&' || ch == '\n' || ch == '\r' || ch == '(' || ch == ')' || ch == '`') {
            flush();
            out += ch;
        } else {
            piece += ch;
        }
    }
    flush();
    return out;
}

// The program's variables (its __DATA sections) as they are now, and a function that puts back the ones changed since. Nothing is copied
// while another guest thread runs, whose writes would be lost.
static std::function<void(Call &)> programVariables(Call &c) {
    constexpr uint32_t kMost = 32 << 20;
    if (!c.rt.imageCount() || otherGuestThreads()) return nullptr;
    std::vector<std::pair<GuestAddr, std::vector<uint8_t>>> kept;
    uint32_t total = 0;
    for (const Section &section : c.rt.imageAt(0).sections) {
        if (section.segment != "__DATA" || !section.size || !c.mem.isMapped(section.addr) || !c.mem.isMapped(section.addr + section.size - 1)) continue;
        if (section.size > kMost - total) return nullptr;
        total += section.size;
        const uint8_t *from = c.mem.base() + section.addr;
        kept.emplace_back(section.addr, std::vector<uint8_t>(from, from + section.size));
    }
    return [kept = std::move(kept)](Call &c) {
        for (const auto &[addr, bytes] : kept)
            if (std::memcmp(c.mem.base() + addr, bytes.data(), bytes.size())) std::memcpy(c.mem.base() + addr, bytes.data(), bytes.size());
    };
}

void b32::beginForkChild(Call &c, bool copiesMemory, std::function<void(Call &, uint32_t pid)> resumeParent) {
    // fork's child has a copy of the program's variables, and what it changes there is not seen by the parent. LiveCode counts its child
    // processes on both sides of fork, and the parent counted one twice (Menagerie b3).
    if (auto restore = copiesMemory ? programVariables(c) : nullptr)
        resumeParent = [restore, resume = std::move(resumeParent)](Call &c, uint32_t pid) {
            restore(c);
            resume(c, pid);
        };
    auto *child = new ForkChild;
    posix_spawn_file_actions_init(&child->actions);
    child->resumeParent = std::move(resumeParent);
    child->exited = [](Call &c, int status) {
        pid_t pid;
        {
            std::lock_guard guard(exitedLock);
            pid = nextExitedPid++;
            exited[pid] = status;
        }
        endForkChild(c, pid);
    };
    forkChild = child;
}

// int execv(const char *path, char *const argv[]), execvp(const char *file, ...) and
// execve(const char *path, char *const argv[], char *const envp[])
B32_THUNK(_execv) {
    std::string path = c.mem.cstr(c.args.ptr());
    exec(c, path, guestStrings(c, c.args.ptr()), nullptr);
}
B32_THUNK(_execvp) {
    std::string file = c.mem.cstr(c.args.ptr());
    exec(c, findProgram(file), guestStrings(c, c.args.ptr()), nullptr);
}
B32_THUNK(_execve) {
    std::string path = c.mem.cstr(c.args.ptr());
    std::vector<std::string> argv = guestStrings(c, c.args.ptr());
    std::vector<std::string> envp = guestStrings(c, c.args.ptr());
    exec(c, path, argv, &envp);
}

// int execl(const char *path, const char *arg0, ..., NULL), execlp(const char *file, ...) and execle(const char *path,
// const char *arg0, ..., NULL, char *const envp[]): the arguments listed after the path up to the NULL. Crayon Physics
// Deluxe's launcher starts its Game program with execl.
namespace {
std::vector<std::string> listedStrings(Call &c) {
    std::vector<std::string> strings;
    for (GuestAddr s = c.args.ptr(); s; s = c.args.ptr()) strings.push_back(c.mem.cstr(s));
    return strings;
}
}  // namespace
B32_THUNK(_execl) {
    GuestAddr pathAddr = c.args.ptr();
    if (traceSpawn && pathAddr) {
        char hex[3 * 32 + 1] = {};
        for (int i = 0; i < 32; i++) std::snprintf(hex + i * 3, 4, "%02x ", c.mem.read<uint8_t>(pathAddr - 12 + uint32_t(i)));
        log("execl path at 0x%08x: %s", pathAddr, hex);
    }
    std::string path = c.mem.cstr(pathAddr);
    exec(c, path, listedStrings(c), nullptr);
}
B32_THUNK(_execlp) {
    std::string file = c.mem.cstr(c.args.ptr());
    exec(c, findProgram(file), listedStrings(c), nullptr);
}
B32_THUNK(_execle) {
    std::string path = c.mem.cstr(c.args.ptr());
    std::vector<std::string> argv = listedStrings(c);
    std::vector<std::string> envp = guestStrings(c, c.args.ptr());
    exec(c, path, argv, &envp);
}

// pid_t waitpid(pid_t, int *status, int options), wait(int *status), wait3(int *, int, struct rusage *)
// and wait4(pid_t, int *, int, struct rusage *): the rusage is left alone.
B32_THUNK(_waitpid) {
    pid_t pid = c.args.i32();
    GuestAddr status = c.args.ptr();
    retErrno(c, waitFor(c, pid, status, c.args.i32()));
}
B32_THUNK(_wait) { retErrno(c, waitFor(c, -1, c.args.ptr(), 0)); }
B32_THUNK(_wait3) {
    GuestAddr status = c.args.ptr();
    retErrno(c, waitFor(c, -1, status, c.args.i32()));
}
B32_THUNK(_wait4) {
    pid_t pid = c.args.i32();
    GuestAddr status = c.args.ptr();
    retErrno(c, waitFor(c, pid, status, c.args.i32()));
}

// int waitid(idtype_t, id_t, siginfo_t *, int options): siginfo_t is six ints here (si_signo, si_errno, si_code, si_pid, si_uid,
// si_status) and si_addr, si_value, si_band and padding, 64 bytes in all (sys/signal.h). A child reported by waitFor's list comes first,
// and stays on it with WNOWAIT. Qt 5 waits for a QProcess so (MXF Converter's conversion).
B32_THUNK(_waitid) {
    const auto type = idtype_t(c.args.u32());
    const auto id = id_t(c.args.u32());
    const GuestAddr out = c.args.ptr();
    const int options = c.args.i32();
    siginfo_t info = {};
    {
        std::lock_guard guard(exitedLock);
        auto it = type == P_PID ? exited.find(pid_t(id)) : exited.begin();
        if (it != exited.end()) {
            info.si_signo = SIGCHLD, info.si_code = CLD_EXITED, info.si_pid = it->first, info.si_uid = getuid(), info.si_status = it->second & 0xff;
            if (!(options & WNOWAIT)) exited.erase(it);
        }
    }
    const int result = info.si_pid ? 0 : ::waitid(type, id, &info, options);
    if (result == 0 && out) {
        const int32_t fields[6] = {info.si_signo, info.si_errno, info.si_code, info.si_pid, int32_t(info.si_uid), info.si_status};
        c.mem.writeArray<int32_t>(out, fields, 6);
        for (uint32_t at = 24; at < 64; at += 4) c.mem.write<uint32_t>(out + at, 0);
    }
    retErrno(c, result);
}

// SIGCHLD, which a program's handler has for the end of a child process: called on a thread of its own, as each child ends, with the
// signal's number, a siginfo_t (si_signo and si_code) and no context. Qt 5 learns so that a QProcess is done, and MXF Converter's
// conversions stayed at 99 percent without it. A handler that jumps out (siglongjmp) is not provided for.
namespace b32 {
void watchChildEnds(Runtime &rt) {
    static std::once_flag once;
    std::call_once(once, [&rt] {
        std::thread([&rt] {
            const int queue = ::kqueue();
            struct kevent want, got;
            EV_SET(&want, SIGCHLD, EVFILT_SIGNAL, EV_ADD | EV_CLEAR, 0, 0, nullptr);
            if (queue < 0 || ::kevent(queue, &want, 1, nullptr, 0, nullptr) < 0) return;
            GuestAddr info = 0;
            for (;;) {
                if (::kevent(queue, nullptr, 0, &got, 1, nullptr) < 1) {
                    if (errno == EINTR) continue;
                    return;
                }
                const GuestAddr handler = Cpu::signalAction(SIGCHLD).handler;
                if (handler <= 1) continue;
                Cpu &cpu = Runtime::threadCpu();
                if (!info) info = rt.heap().calloc(1, 64);
                cpu.mem().write<int32_t>(info, SIGCHLD);
                cpu.mem().write<int32_t>(info + 8, CLD_EXITED);
                cpu.call(handler, {uint32_t(SIGCHLD), info, 0});
            }
        }).detach();
    });
}
}  // namespace b32

// int posix_spawn(pid_t *, const char *path, const posix_spawn_file_actions_t *, const posix_spawnattr_t *,
//     char *const argv[], char *const envp[]) and posix_spawnp, which searches PATH.
B32_THUNK(_posix_spawn) { spawn(c, false); }
B32_THUNK(_posix_spawnp) { spawn(c, true); }

B32_THUNK(_posix_spawn_file_actions_init) {
    GuestAddr out = c.args.ptr();
    auto *actions = new posix_spawn_file_actions_t;
    posix_spawn_file_actions_init(actions);
    std::lock_guard guard(actionsLock);
    uint32_t handle = nextActions++;
    actionsByHandle[handle] = actions;
    c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
B32_THUNK(_posix_spawn_file_actions_destroy) {
    GuestAddr guest = c.args.ptr();
    std::lock_guard guard(actionsLock);
    auto it = actionsByHandle.find(c.mem.read<uint32_t>(guest));
    if (it != actionsByHandle.end()) {
        posix_spawn_file_actions_destroy(it->second);
        delete it->second;
        actionsByHandle.erase(it);
    }
    c.ret(0);
}
B32_THUNK(_posix_spawn_file_actions_adddup2) {
    posix_spawn_file_actions_t *actions = hostActions(c, c.args.ptr());
    int fd = c.args.i32(), to = c.args.i32();
    c.ret(actions ? uint32_t(posix_spawn_file_actions_adddup2(actions, fd, to)) : EINVAL);
}
B32_THUNK(_posix_spawn_file_actions_addclose) {
    posix_spawn_file_actions_t *actions = hostActions(c, c.args.ptr());
    int fd = c.args.i32();
    c.ret(actions ? uint32_t(posix_spawn_file_actions_addclose(actions, fd)) : EINVAL);
}
B32_THUNK(_posix_spawn_file_actions_addopen) {
    posix_spawn_file_actions_t *actions = hostActions(c, c.args.ptr());
    int fd = c.args.i32();
    std::string path = c.mem.cstr(c.args.ptr());
    int flags = c.args.i32();
    mode_t mode = mode_t(c.args.u32());
    c.ret(actions ? uint32_t(posix_spawn_file_actions_addopen(actions, fd, path.c_str(), flags, mode)) : EINVAL);
}
#define B32_SPAWN_ATTRIBUTE(symbol) \
    B32_THUNK(symbol) { c.ret(0); }
B32_SPAWN_ATTRIBUTE(_posix_spawnattr_init)
B32_SPAWN_ATTRIBUTE(_posix_spawnattr_destroy)
B32_SPAWN_ATTRIBUTE(_posix_spawnattr_setflags)
B32_SPAWN_ATTRIBUTE(_posix_spawnattr_setpgroup)
B32_SPAWN_ATTRIBUTE(_posix_spawnattr_setsigmask)
B32_SPAWN_ATTRIBUTE(_posix_spawnattr_setsigdefault)
#undef B32_SPAWN_ATTRIBUTE

void b32::noteForkChildWaits() {
    ForkChild *child = forkChild;
    if (!child || !child->sessionStarted || child->toldStarter) return;
    child->toldStarter = true;
    const char *fd = getenv("B32_STARTER_PIPE");
    if (!fd) return;
    char said = 'd';
    int to = std::atoi(fd);
    if (::write(to, &said, 1) == 1) ::close(to);
    if (traceSpawn) log("a fork child that started a session now waits: told the starter it became a daemon");
}
