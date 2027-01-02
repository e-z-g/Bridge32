#include <sys/ucontext.h>
#include <CoreAudio/CoreAudio.h>
// The AppKit shell for i386 and PowerPC Mac apps. tools/make-app.sh wraps a guest .app into
// a copy of this app: the guest's Resources become the shell's, so NSBundle
// mainBundle, its nibs and its Info.plist are the guest's, and its executable
// and frameworks go in Contents/B32Guest, keeping their relative layout. The
// guest's NSApplicationMain becomes the host's.

#include "app/Sandbox.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/mem/Layout.h"
#include "core/thunks/Thunks.h"
#include "core/arch/Arch.h"
#include "core/objc/Bridge.h"
#include <dlfcn.h>
#include <csignal>
#include <execinfo.h>
#include <set>
#if defined(B32_GUEST_PPC)
#include "core/cpu/UnicornPowerCpu.h"
#else
#include "core/cpu/UnicornCpu.h"
#endif

#import <AppKit/AppKit.h>
#include <unistd.h>

#include <cstring>
#include <string>

namespace b32::appkit {
void startControllerMapping();  // core/appkit/controller.mm
void registerLocaleDefaults();  // core/appkit/macsys.mm
void startTestPanels();  // core/appkit/testpanels.mm
}

namespace {
std::unique_ptr<b32::Cpu> makeCpu(b32::GuestMemory &mem, b32::Cpu::SvcHandler handler) {
#if defined(B32_GUEST_PPC)
    return std::make_unique<b32::UnicornPowerCpu>(mem, std::move(handler));
#else
    return std::make_unique<b32::UnicornCpu>(mem, std::move(handler));
#endif
}

// The high layout (libraries from 0x78000000, the heap from 0x81000000), unless B32_HIGH_MEMORY says otherwise, for
// a program that wants the low address space: one with an SBCL core saved into it (its last four bytes are the core's
// magic, "LCBS": xiotank, Thopter, sanctuary), whose 1.5 GB dynamic space is fixed at 0x10000000, and one whose i386
// slice has a segment that ends past 0x10000000, where the libraries go in the low layout, or a zero-filled one from 0
// other than __PAGEZERO (TransGaming's Cider: GTA Vice City).
static bool wantsLowMemory(FILE *f) {
    char tail[4] = {};
    if (std::fseek(f, -4, SEEK_END) == 0 && std::fread(tail, 1, 4, f) == 4 && std::memcmp(tail, "LCBS", 4) == 0)
        return true;
    auto word = [f](long at, bool big) -> uint32_t {
        uint32_t w = 0;
        if (std::fseek(f, at, SEEK_SET) != 0 || std::fread(&w, 4, 1, f) != 1) return 0;
        return big ? OSSwapBigToHostInt32(w) : w;
    };
    long base = 0;
    if (word(0, true) == 0xcafebabe) {  // fat: the i386 slice
        uint32_t n = word(4, true);
        for (uint32_t i = 0; i < n && i < 16 && !base; i++)
            if (word(8 + i * 20, true) == 7 /* CPU_TYPE_X86 */) base = long(word(8 + i * 20 + 8, true));
        if (!base) return false;
    }
    if (word(base, false) != 0xfeedface) return false;
    uint32_t ncmds = word(base + 16, false);
    bool executable = word(base + 12, false) == 2 /* MH_EXECUTE */, pageZero = false;
    long cmd = base + 28;
    for (uint32_t i = 0; i < ncmds && i < 256; i++) {
        uint32_t kind = word(cmd, false), size = word(cmd + 4, false);
        if (kind == 1 /* LC_SEGMENT */) {
            char name[17] = {};
            std::fseek(f, cmd + 8, SEEK_SET);
            if (std::fread(name, 1, 16, f) != 16) return false;
            if (std::strcmp(name, "__PAGEZERO") == 0) pageZero = true;
            uint32_t vmaddr = word(cmd + 24, false), vmsize = word(cmd + 28, false), filesize = word(cmd + 36, false);
            // Data of hundreds of megabytes (Cryptic Sea EP's 866, from 0x1c8000) reaches into the libraries' and the heap's
            // places of the low layout.
            if (std::strcmp(name, "__PAGEZERO") != 0 && uint64_t(vmaddr) + vmsize > b32::layout::kLibraryBase) return true;
            if (vmaddr == 0 && filesize == 0 && vmsize > 0x10000000 && std::strcmp(name, "__PAGEZERO") != 0) return true;
        }
        if (size < 8) return false;
        cmd += size;
    }
    // An executable without __PAGEZERO keeps the low addresses for itself (Virtual Programming's kernel32 reserves
    // 0 to its text at 0x6a000000 in Spec Ops: The Line).
    return executable && !pageZero;
}
static void chooseLayoutFor(const char *executable) {
    if (getenv("B32_HIGH_MEMORY")) return;
    FILE *f = std::fopen(executable, "rb");
    if (!f) return;
    bool wants = wantsLowMemory(f);
    std::fclose(f);
    if (wants) setenv("B32_HIGH_MEMORY", "1", 0);
}

// The guest libraries (GCC's libstdc++, OpenSSL and the like, i386 builds the host lacks): the folders B32_GUEST_LIBS
// names, one or several separated by colons; else those an app exported to run on its own carries in
// Contents/B32GuestLibs (lib, i386, x11 and frameworks, as in the opener's GuestLibs folder).
static void addGuestLibraries(b32::Runtime &rt) {
    if (const char *dirs = getenv("B32_GUEST_LIBS")) {
        for (NSString *dir in [@(dirs) componentsSeparatedByString:@":"]) if (dir.length) rt.addGuestLibraryDir(dir.fileSystemRepresentation);
        return;
    }
    NSString *carried = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/B32GuestLibs"];
    for (NSString *sub in @[@"lib", @"i386", @"x11", @"frameworks"]) {
        NSString *dir = [carried stringByAppendingPathComponent:sub];
        BOOL isDir = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:dir isDirectory:&isDir] && isDir)
            rt.addGuestLibraryDir(dir.fileSystemRepresentation);
    }
}

// Bridge32 --b32-exec <guest executable> <argv0> [args...]: another program the guest started (with
// exec, fork and exec, or posix_spawn), a command-line tool more often than not. It runs as b32-run
// would run it, with the wrapped app's frameworks to hand.
int runStartedProgram(int argc, char **argv) {
    // This process's own arguments (--b32-exec, the program's path and the guest's argv) are not files to open:
    // AppKit sends application:openFile: for each path among them, and SDLMain adds those to the program's
    // arguments (Savage XR's game, started with its starter's path as argv[0], read that path as console commands).
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"NSTreatUnknownArgumentsAsOpen" : @"NO"}];
    chooseLayoutFor(argv[2]);
    static b32::Runtime &rt = *new b32::Runtime(makeCpu);
    addGuestLibraries(rt);
    NSString *guest = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/B32Guest"];
    rt.addGuestLibraryDir([guest stringByAppendingPathComponent:@"Frameworks"].fileSystemRepresentation);
    rt.load(argv[2]);
    std::vector<std::string> guestArgv(argv + 3, argv + argc);
    std::vector<std::string> envp = {std::string("HOME=") + NSHomeDirectory().fileSystemRepresentation,
                                     std::string("TMPDIR=") + NSTemporaryDirectory().fileSystemRepresentation};
    return rt.run(guestArgv, envp);
}
}  // namespace

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc >= 4 && std::strcmp(argv[1], "--b32-exec") == 0) return runStartedProgram(argc, argv);
        // --b32-list-symbols: every import this build serves, one a line: functions as they are, name prefixes
        // with a * after them, data symbols with "data " before them (tools/mac/bridge32_census.py reads it).
        // --b32-unresolved FILE: of the lines "symbol<TAB>library" in FILE, prints the symbols this build would bind to
        // a stub that fails when called, after loading each named host framework: the same routes Runtime::resolve
        // takes (thunks, data symbols, Objective-C data, guest-native functions, constants the host exports).
        if (argc == 3 && std::strcmp(argv[1], "--b32-unresolved") == 0) {
            static b32::Runtime &rt = *new b32::Runtime(makeCpu);
            std::vector<std::pair<std::string, std::string>> wanted;
            std::set<std::string> libraries;
            if (FILE *f = std::fopen(argv[2], "r")) {
                char line[4096];
                while (std::fgets(line, sizeof line, f)) {
                    std::string text(line);
                    while (!text.empty() && (text.back() == '\n' || text.back() == '\r')) text.pop_back();
                    size_t tab = text.find('\t');
                    std::string symbol = text.substr(0, tab), library = tab == std::string::npos ? "" : text.substr(tab + 1);
                    if (!symbol.empty()) wanted.push_back({symbol, library});
                    if (!library.empty()) libraries.insert(library);
                }
                std::fclose(f);
            }
            for (const std::string &library : libraries) {
                std::string path = "/System/Library/Frameworks/" + library + ".framework/" + library;
                dlopen(path.c_str(), RTLD_LAZY | RTLD_GLOBAL);
            }
            for (const auto &[symbol, library] : wanted) {
                bool served = b32::ThunkRegistry::find(symbol) || b32::DataSymbolRegistry::all().count(symbol) ||
                              b32::DataSymbolRegistry::all().count(b32::baseSymbol(symbol)) ||
                              rt.bridge().resolveDataSymbol(symbol) ||
                              b32::arch::nativeFunction(rt.mem(), rt.heap(), symbol) ||
                              rt.bridge().resolveHostConstant(symbol);
                if (!served) std::printf("%s\n", symbol.c_str());
            }
            return 0;
        }
        if (argc == 2 && std::strcmp(argv[1], "--b32-list-symbols") == 0) {
            for (const auto &[name, fn] : b32::ThunkRegistry::all()) std::printf("%s\n", name.c_str());
            for (const auto &[prefix, fn] : b32::ThunkPrefix::all()) std::printf("%s*\n", prefix.c_str());
            for (const auto &[name, entry] : b32::DataSymbolRegistry::all()) std::printf("data %s\n", name.c_str());
            return 0;
        }

        NSBundle *bundle = [NSBundle mainBundle];
        NSString *executable = [bundle objectForInfoDictionaryKey:@"B32GuestExecutable"];
        if (!executable) {
            std::fprintf(stderr, "Bridge32: no B32GuestExecutable in Info.plist; wrap an app with tools/make-app.sh\n");
            return 1;
        }
        NSString *guest = [bundle.bundlePath stringByAppendingPathComponent:@"Contents/B32Guest"];
        NSString *path = [[guest stringByAppendingPathComponent:@"MacOS"] stringByAppendingPathComponent:executable];
        // Started from its link in Contents/MacOS when the wrapper has one (tools/make-app.sh, since 12 December
        // 2026): the program's path is then the one it has on a Mac, which every report of it follows (argv[0],
        // _NSGetExecutablePath, the bundle's executable, the Process Manager's file). An older wrapper has none.
        NSString *macPath = [bundle.bundlePath stringByAppendingPathComponent:[@"Contents/MacOS" stringByAppendingPathComponent:executable]];
        if ([[NSFileManager.defaultManager attributesOfItemAtPath:macPath error:nil].fileType isEqualToString:NSFileTypeSymbolicLink] &&
            [NSFileManager.defaultManager fileExistsAtPath:macPath])
            path = macPath;

        // Launched from Finder there's no terminal: log to a file, unless
        // B32_LOG_TO_STDERR is set.
        if (!isatty(STDERR_FILENO) && !getenv("B32_LOG_TO_STDERR")) {
            NSString *logs = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Bridge32"];
            [[NSFileManager defaultManager] createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *log = [logs stringByAppendingPathComponent:[executable stringByAppendingPathExtension:@"log"]];
            std::fclose(std::fopen(log.fileSystemRepresentation, "w"));
            std::freopen(log.fileSystemRepresentation, "a", stderr);
            std::freopen(log.fileSystemRepresentation, "a", stdout);
        }
        setvbuf(stdout, nullptr, _IOLBF, 0);
        setvbuf(stderr, nullptr, _IONBF, 0);

        // B32_SANDBOX_NO_SETTINGS (app/Sandbox.h): the system's libraries have opened their connection to the
        // preferences service before main, and the sandbox does not cut off an open one. The process starts itself
        // again in the sandbox, with the same number and no connections.
        bool again = getenv("B32_SANDBOX_NO_SETTINGS") && !getenv("B32_SANDBOX_ENTERED");
        b32::app::enterSandbox(bundle.bundlePath);
        if (again && getenv("B32_SANDBOX_ENTERED")) {
            execv(bundle.executablePath.fileSystemRepresentation, argv);
            b32::log("could not start again in the sandbox: %s", std::strerror(errno));
            return 1;
        }

        // Old apps have no state to restore, and tabs and restoration both
        // change how their windows behave.
        [NSUserDefaults.standardUserDefaults registerDefaults:@{@"ApplePersistenceIgnoreState" : @YES}];
        NSWindow.allowsAutomaticWindowTabbing = NO;

        b32::appkit::startControllerMapping();
        b32::appkit::registerLocaleDefaults();
        b32::appkit::startTestPanels();

        chooseLayoutFor(path.fileSystemRepresentation);
        // Never destroyed: quitting runs exit()'s static destructors while the
        // guest's threads are still running.
        static b32::Runtime &rt = *new b32::Runtime(makeCpu);
        addGuestLibraries(rt);
        // A guest's libraries: its Frameworks folder and, for apps that set
        // DYLD_LIBRARY_PATH in a launcher script, folders beside the executable.
        rt.addGuestLibraryDir([guest stringByAppendingPathComponent:@"Frameworks"].fileSystemRepresentation);
        NSString *macos = [guest stringByAppendingPathComponent:@"MacOS"];
        rt.addGuestLibraryDir(macos.fileSystemRepresentation);
        for (NSString *entry in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:macos error:nil]) {
            BOOL isDirectory = NO;
            NSString *full = [macos stringByAppendingPathComponent:entry];
            if ([[NSFileManager defaultManager] fileExistsAtPath:full isDirectory:&isDirectory] && isDirectory)
                rt.addGuestLibraryDir(full.fileSystemRepresentation);
        }
        // A launcher script usually cd's there first.
        if ([[bundle objectForInfoDictionaryKey:@"B32GuestChdir"] boolValue])
            chdir(path.stringByDeletingLastPathComponent.fileSystemRepresentation);
        // B32_GUEST_CWD=Resources (the bundle's Resources folder) or a path: the folder the guest starts in, for a
        // test of a program that opens its data by relative paths.
        if (const char *cwd = getenv("B32_GUEST_CWD"))
            chdir(std::strcmp(cwd, "Resources") == 0 ? bundle.resourcePath.fileSystemRepresentation : cwd);
        // PWD names the folder the guest starts in, as a shell's cd sets it: the guest's getenv reads this process's
        // environment, and Blender 2.49's player makes a relative .blend path absolute from PWD before getcwd (Dead
        // Cyborg's level, started from data/ by its script).
        if (char *here = getcwd(nullptr, 0)) {
            setenv("PWD", here, 1);
            std::free(here);
        }
        // A Steam game started other than by Steam: the app ID Steam would have put in the environment (SteamAppId),
        // from a steam_appid.txt in the bundle. libsteam_api looks for that file only in the current folder, which
        // here isn't the game's, and SteamAPI_Init then fails with "no appID found" before it reaches the Steam
        // client. Unity players keep it in Contents/Plugins (Fractal), others beside the program.
        if (!getenv("SteamAppId")) {
            NSString *contents = [bundle.bundlePath stringByAppendingPathComponent:@"Contents"];
            for (NSString *dir in @[ macos, [guest stringByAppendingPathComponent:@"Plugins"],
                                     [contents stringByAppendingPathComponent:@"Plugins"], bundle.resourcePath ?: @"",
                                     bundle.bundlePath.stringByDeletingLastPathComponent ]) {
                NSString *text = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"steam_appid.txt"]
                                                           encoding:NSUTF8StringEncoding error:nil];
                long long id = text ? [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].longLongValue : 0;
                if (id <= 0) continue;
                setenv("SteamAppId", std::to_string(id).c_str(), 1);
                b32::log("SteamAppId=%lld, from %s/steam_appid.txt", id, dir.fileSystemRepresentation);
                break;
            }
        }
        // No System V semaphores here (semget fails): Mono's io-layer (Unity 2.x) asks for them again for ever,
        // or aborts, unless told to keep its handles in the process.
        setenv("MONO_DISABLE_SHM", "1", 0);
        // Apple's OpenSSL 0.9.8 (libcrypto run as guest code) asks the Trust Evaluation Agent for a certificate
        // chain it cannot build itself (TEACertificateChainCreate), which isn't here; this switch of Apple's build
        // turns that off, and a receipt check then fails or passes on OpenSSL's own (XLarn, 10 December 2026).
        setenv("OPENSSL_X509_TEA_DISABLE", "1", 0);
        // B32_MUTE=1: nothing this process plays is heard, whichever audio path the guest uses (Sound Manager,
        // OpenAL, AudioQueue, AudioUnit, the HAL), and the Mac's own volume is left as its user set it.
        if (const char *mute = getenv("B32_MUTE"); mute && *mute && std::strcmp(mute, "0") != 0) {
            AudioObjectPropertyAddress audible{kAudioHardwarePropertyProcessIsAudible, kAudioObjectPropertyScopeGlobal,
                                               kAudioObjectPropertyElementMain};
            UInt32 no = 0;
            OSStatus status = AudioObjectSetPropertyData(kAudioObjectSystemObject, &audible, 0, nullptr, sizeof no, &no);
            b32::log("B32_MUTE: this process's audio %s", status == noErr ? "not heard" : "could not be muted");
        }
        // A fault in the host's own code (Bridge32's, AppKit's) is logged with the host's stack before the process
        // dies as it would have: macOS parses such a crash and often keeps no report (TouchFly's segfault in
        // showWindowPixels, Spec Ops at 41 s, 8 December 2026), and the run's log said nothing.
        // The handler has a stack of its own, for a main thread that has run out of its: without one the process ends
        // with nothing said (Annotation Transcriber).
        static char handlerStack[256 * 1024];
        stack_t alternate = {};
        alternate.ss_sp = handlerStack;
        alternate.ss_size = sizeof handlerStack;
        sigaltstack(&alternate, nullptr);
        // B32_TRACE_EXIT=1: the host's stack when something ends the process by exit(), for a run that stops with nothing said.
        if (getenv("B32_TRACE_EXIT")) std::atexit([] {
            void *frames[64];
            int n = backtrace(frames, 64);
            char **names = backtrace_symbols(frames, n);
            b32::log("exit(): the host's stack:");
            for (int i = 0; i < n; i++) b32::log("  %s", names ? names[i] : "?");
        });
        // SIGTRAP is how the host's libraries stop on a failed check of theirs. It and the four after it ended a run with no
        // line in the log.
        for (int sig : {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP, SIGSYS, SIGPIPE, SIGXCPU, SIGXFSZ}) {
            struct sigaction sa = {};
            sa.sa_sigaction = [](int sig, siginfo_t *info, void *context) {
                void *frames[64];
                int n = backtrace(frames, 64);
                // The faulting address against this thread's stack: a fault just below the stack's
                // low end is the stack running out, anything else a bad pointer.
                pthread_t self = pthread_self();
                char *top = static_cast<char *>(pthread_get_stackaddr_np(self));
                size_t size = pthread_get_stacksize_np(self);
                int here = 0;
                b32::log("host signal %d (%s) at address %p; this thread's stack %p-%p (%zu KB), now at %p", sig,
                         strsignal(sig), info ? info->si_addr : nullptr, static_cast<void *>(top - size),
                         static_cast<void *>(top), size / 1024, static_cast<void *>(&here));
#if defined(__arm64__)
                if (auto *uc = static_cast<ucontext_t *>(context); uc && uc->uc_mcontext) {
                    std::string registers;
                    char text[32];
                    for (int i = 0; i < 29; i++) std::snprintf(text, sizeof text, " x%d=%llx", i, uc->uc_mcontext->__ss.__x[i]), registers += text;
                    b32::log("registers:%s", registers.c_str());
                }
#endif
                b32::log("the host's stack:");
                char **names = backtrace_symbols(frames, n);
                for (int i = 0; i < n; i++) b32::log("  %s", names ? names[i] : "?");
                ::signal(sig, SIG_DFL);
                ::raise(sig);
            };
            sa.sa_flags = SA_ONSTACK | SA_SIGINFO;
            sigaction(sig, &sa, nullptr);
        }
        rt.load(path.fileSystemRepresentation);
        b32::log("loaded %s", path.fileSystemRepresentation);

        std::vector<std::string> guestArgv = {path.fileSystemRepresentation};
        for (int i = 1; i < argc; i++) guestArgv.push_back(argv[i]);
        // Started from Finder or open (by launchd) with no arguments: the guest gets the process serial
        // number argument older macOS passed then, which SDL 1.2's SDLMain and others read as a Finder
        // start (it then works from the folder the app is in).
        // Not for a TransGaming Cider app with no CiderGameOptions in its Info.plist (GTA Vice City's Steam copy):
        // on a Finder start Cider copies that key's string with strdup, NULL when it is missing, and Steam started
        // the game with no arguments.
        NSDictionary *info = bundle.infoDictionary;
        bool ciderWithoutOptions = info[@"CiderBuild"] && !info[@"CiderGameOptions"];
        // B32_GUEST_ARGS: the arguments a launcher script gave the program, separated by spaces, in place of the
        // serial number (Pingus 0.7.2's AppleScript Studio launcher ran "./pingus -g" from Resources, so SDLMain's
        // Finder start, which works from the app's folder, never happened; with B32_GUEST_CWD=Resources: 10 December
        // 2026).
        const char *guestArgs = getenv("B32_GUEST_ARGS");
        if (guestArgs) {
            for (NSString *arg in [@(guestArgs) componentsSeparatedByString:@" "])
                if (arg.length) guestArgv.push_back(arg.UTF8String);
        } else if (argc == 1 && getppid() == 1 && !ciderWithoutOptions) {
            guestArgv.push_back("-psn_0_0");
        }
        // macOS has not passed it since 10.9, so a program that does not look for it is better without it. Summoning Wars
        // takes any first argument for a saved game, opened its world without a player and never wrote a new character.
        if (!guestArgs && !std::string(path.fileSystemRepresentation).ends_with("/LaunchCFMApp") && !rt.imagesHaveText("-psn") && !rt.imagesHaveText("psn_")) {
            const size_t before = guestArgv.size();
            std::erase(guestArgv, "-psn_0_0");
            if (guestArgv.size() != before) b32::log("no -psn argument, as nothing the program loaded looks for one");
        }
        std::vector<std::string> envp = {std::string("HOME=") + NSHomeDirectory().fileSystemRepresentation,
                                         std::string("TMPDIR=") + NSTemporaryDirectory().fileSystemRepresentation,
                                         std::string("USER=") + NSUserName().UTF8String, "PATH=/usr/bin:/bin:/usr/sbin:/sbin"};
        // Returns only if the guest's main does (NSApplicationMain never does).
        return rt.run(guestArgv, envp);
    }
}
