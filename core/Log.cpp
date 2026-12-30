#include "Log.h"

#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <crt_externs.h>
#include <fcntl.h>
#include <string>
#include <unistd.h>

namespace b32 {

namespace {
// Bridge32's own copy of stderr, taken at the first line logged: before any guest code runs, and after the shell
// has sent stderr to a log file if it does. A guest's descriptors are the host's, so a guest that sends its own
// output elsewhere (Unity players dup2 a log file onto 1 and 2) would otherwise take Bridge32's log with it: PAC-MAN
// 256's crash was in ~/Library/Logs/Unity/Player.log, not in the run's log.
FILE *out() {
    static FILE *file = [] {
        int fd = -1;
        // B32_CHILD_LOGS=folder: a program started by another (--b32-exec) logs to a file there, as its stderr may lead nowhere (a script's 2>/dev/null).
        if (const char *folder = getenv("B32_CHILD_LOGS"))
            if (char **argv = *_NSGetArgv(); *_NSGetArgc() > 2 && !std::strcmp(argv[1], "--b32-exec")) {
                const char *slash = std::strrchr(argv[2], '/');
                const std::string path = std::string(folder) + "/" + (slash ? slash + 1 : argv[2]) + "-" + std::to_string(getpid()) + ".log";
                fd = open(path.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
            }
        if (fd < 0 && getenv("B32_QUIET")) fd = open("/dev/null", O_WRONLY);  // started by a shell command (hostShellCommand)
        if (fd < 0) fd = dup(STDERR_FILENO);
        FILE *f = fd >= 0 ? fdopen(fd, "w") : nullptr;
        if (!f) return stderr;
        setvbuf(f, nullptr, _IONBF, 0);
        return f;
    }();
    return file;
}
}  // namespace

void log(const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    FILE *f = out();
    std::fputs("[b32] ", f);
    std::vfprintf(f, fmt, args);
    std::fputc('\n', f);
    va_end(args);
}

void fatal(const char *fmt, ...) {
    // What the guest printed just before (an engine's own error message)
    // may still be in stdout's buffer.
    std::fflush(stdout);
    va_list args;
    va_start(args, fmt);
    FILE *f = out();
    std::fputs("[b32] fatal: ", f);
    std::vfprintf(f, fmt, args);
    std::fputc('\n', f);
    va_end(args);
    std::abort();
}

}  // namespace b32
