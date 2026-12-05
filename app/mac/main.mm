#include <CoreAudio/CoreAudio.h>
// The AppKit shell for i386 and PowerPC Mac apps. tools/make-app.sh wraps a guest .app into
// a copy of this app: the guest's Resources become the shell's, so NSBundle
// mainBundle, its nibs and its Info.plist are the guest's, and its executable
// and frameworks go in Contents/B32Guest, keeping their relative layout. The
// guest's NSApplicationMain becomes the host's.

#include "app/Sandbox.h"
#include "core/Log.h"
#include "core/Runtime.h"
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
}

namespace {
std::unique_ptr<b32::Cpu> makeCpu(b32::GuestMemory &mem, b32::Cpu::SvcHandler handler) {
#if defined(B32_GUEST_PPC)
    return std::make_unique<b32::UnicornPowerCpu>(mem, std::move(handler));
#else
    return std::make_unique<b32::UnicornCpu>(mem, std::move(handler));
#endif
}

// Bridge32 --b32-exec <guest executable> <argv0> [args...]: another program the guest started (with
// exec, fork and exec, or posix_spawn), a command-line tool more often than not. It runs as b32-run
// would run it, with the wrapped app's frameworks to hand.
int runStartedProgram(int argc, char **argv) {
    static b32::Runtime &rt = *new b32::Runtime(makeCpu);
    if (const char *dirs = getenv("B32_GUEST_LIBS"))  // one folder, or several separated by colons
            for (NSString *dir in [@(dirs) componentsSeparatedByString:@":"]) if (dir.length) rt.addGuestLibraryDir(dir.fileSystemRepresentation);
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

        NSBundle *bundle = [NSBundle mainBundle];
        NSString *executable = [bundle objectForInfoDictionaryKey:@"B32GuestExecutable"];
        if (!executable) {
            std::fprintf(stderr, "Bridge32: no B32GuestExecutable in Info.plist; wrap an app with tools/make-app.sh\n");
            return 1;
        }
        NSString *guest = [bundle.bundlePath stringByAppendingPathComponent:@"Contents/B32Guest"];
        NSString *path = [[guest stringByAppendingPathComponent:@"MacOS"] stringByAppendingPathComponent:executable];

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

        // Old apps have no state to restore, and tabs and restoration both
        // change how their windows behave.
        [NSUserDefaults.standardUserDefaults registerDefaults:@{@"ApplePersistenceIgnoreState" : @YES}];
        NSWindow.allowsAutomaticWindowTabbing = NO;

        b32::appkit::startControllerMapping();

        // Never destroyed: quitting runs exit()'s static destructors while the
        // guest's threads are still running.
        static b32::Runtime &rt = *new b32::Runtime(makeCpu);
        if (const char *dirs = getenv("B32_GUEST_LIBS"))  // one folder, or several separated by colons
            for (NSString *dir in [@(dirs) componentsSeparatedByString:@":"]) if (dir.length) rt.addGuestLibraryDir(dir.fileSystemRepresentation);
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
        if ([[bundle objectForInfoDictionaryKey:@"B32GuestChdir"] boolValue]) chdir(macos.fileSystemRepresentation);
        // B32_GUEST_CWD=Resources (the bundle's Resources folder) or a path: the folder the guest starts in, for a
        // test of a program that opens its data by relative paths.
        if (const char *cwd = getenv("B32_GUEST_CWD"))
            chdir(std::strcmp(cwd, "Resources") == 0 ? bundle.resourcePath.fileSystemRepresentation : cwd);
        // No System V semaphores here (semget fails): Mono's io-layer (Unity 2.x) asks for them again for ever,
        // or aborts, unless told to keep its handles in the process.
        setenv("MONO_DISABLE_SHM", "1", 0);
        // B32_MUTE=1: nothing this process plays is heard, whichever audio path the guest uses (Sound Manager,
        // OpenAL, AudioQueue, AudioUnit, the HAL), and the Mac's own volume is left as its user set it.
        if (const char *mute = getenv("B32_MUTE"); mute && *mute && std::strcmp(mute, "0") != 0) {
            AudioObjectPropertyAddress audible{kAudioHardwarePropertyProcessIsAudible, kAudioObjectPropertyScopeGlobal,
                                               kAudioObjectPropertyElementMain};
            UInt32 no = 0;
            OSStatus status = AudioObjectSetPropertyData(kAudioObjectSystemObject, &audible, 0, nullptr, sizeof no, &no);
            b32::log("B32_MUTE: this process's audio %s", status == noErr ? "not heard" : "could not be muted");
        }
        b32::app::enterSandbox(bundle.bundlePath);
        rt.load(path.fileSystemRepresentation);
        b32::log("loaded %s", path.fileSystemRepresentation);

        std::vector<std::string> guestArgv = {path.fileSystemRepresentation};
        for (int i = 1; i < argc; i++) guestArgv.push_back(argv[i]);
        // Started from Finder or open (by launchd) with no arguments: the guest gets the process serial
        // number argument older macOS passed then, which SDL 1.2's SDLMain and others read as a Finder
        // start (it then works from the folder the app is in).
        if (argc == 1 && getppid() == 1) guestArgv.push_back("-psn_0_0");
        std::vector<std::string> envp = {std::string("HOME=") + NSHomeDirectory().fileSystemRepresentation,
                                         std::string("TMPDIR=") + NSTemporaryDirectory().fileSystemRepresentation,
                                         std::string("USER=") + NSUserName().UTF8String, "PATH=/usr/bin:/bin:/usr/sbin:/sbin"};
        // Returns only if the guest's main does (NSApplicationMain never does).
        return rt.run(guestArgv, envp);
    }
}
