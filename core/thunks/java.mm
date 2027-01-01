// Java applications: Apple's JavaApplicationStub, whose launchJavaApplication starts the program's Java classes.
//
// A Java application bundle of the 2000s is Apple's stub program and the program's jars (Contents/Resources/Java),
// described by the Info.plist's Java dictionary. The stub runs here as guest code; launchJavaApplication then runs the
// installed Java (an Apple silicon Java 8, or an x86_64 one for a program with Intel libraries) as the program itself, by exec:
// the Java classes and their x86_64 native libraries (LWJGL in Puppy Games' games) run natively, with nothing
// emulated. The maintainer chose this on 11 December 2026 for the 14 such programs on ADDL6TB.
//
// The dictionary is read as Apple's sample launcher reads it (JavaSplashScreen's JavaAppLauncher.m, 2003): ClassPath
// a string or an array of strings, VMOptions a string or an array, Properties as -Dkey=value, WorkingDirectory (given
// as user.dir too), Arguments a string or an array, MainClass; $APP_PACKAGE is the bundle,
// $JAVAROOT the Java dictionary's own $JAVAROOT or Contents/Resources/Java in the bundle. JVMVersion is not checked:
// whichever Java is installed is used. A VMOptions string is split at spaces, as a command line needs.

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/thunks/CTable.h"

#import <Foundation/Foundation.h>
#include <unistd.h>

#include <cstring>

#include <set>
#include <string>
#include <vector>

using namespace b32;

namespace {
NSString *expand(NSString *s, NSDictionary *java, NSString *bundle) {
    if (![s isKindOfClass:[NSString class]]) return nil;
    NSString *root = java[@"$JAVAROOT"];
    root = [root isKindOfClass:[NSString class]] ? [root stringByReplacingOccurrencesOfString:@"$APP_PACKAGE" withString:bundle]
                                                 : [bundle stringByAppendingPathComponent:@"Contents/Resources/Java"];
    s = [s stringByReplacingOccurrencesOfString:@"$JAVAROOT" withString:root];
    return [s stringByReplacingOccurrencesOfString:@"$APP_PACKAGE" withString:bundle];
}

// A string or an array of strings, as a list.
NSArray<NSString *> *strings(id value) {
    if ([value isKindOfClass:[NSString class]]) return @[ value ];
    if (![value isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *out = [NSMutableArray array];
    for (id item in value)
        if ([item isKindOfClass:[NSString class]]) [out addObject:item];
    return out;
}

// Whether the Mach-O file at `path` has arm64 code.
bool hasArm64(NSString *path) {
    FILE *f = fopen(path.fileSystemRepresentation, "rb");
    if (!f) return false;
    uint8_t head[1024];
    const size_t n = fread(head, 1, sizeof head, f);
    fclose(f);
    auto be32 = [&](size_t o) { return o + 4 <= n ? uint32_t(head[o]) << 24 | uint32_t(head[o + 1]) << 16 | uint32_t(head[o + 2]) << 8 | head[o + 3] : 0; };
    if (be32(0) == 0xcffaedfe) return be32(4) == 0x0c000001;  // little-endian, as the file's bytes are
    if (be32(0) != 0xcafebabe) return false;
    for (uint32_t i = 0; i < be32(4) && 8 + 20 * size_t(i) + 20 <= n; i++)
        if (be32(8 + 20 * size_t(i)) == 0x0100000c) return true;
    return false;
}

// Adds the Mac libraries in a jar, from the names in its central directory (Blocks That Matter's natives-mac.jar). One with
// arm64 or aarch64 in its path is for Apple silicon and does not count.
void addJarLibraries(NSString *path, std::set<std::string> &found) {
    NSData *jar = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedAlways error:nil];
    const uint8_t *b = static_cast<const uint8_t *>(jar.bytes);
    const size_t size = jar.length;
    if (size < 22) return;
    auto le16 = [&](size_t o) { return uint32_t(b[o]) | uint32_t(b[o + 1]) << 8; };
    auto le32 = [&](size_t o) { return le16(o) | le16(o + 2) << 16; };
    size_t end = size - 22;  // the end record, before a comment of up to 65535 bytes
    while (end > 0 && size - end < 65557 && le32(end) != 0x06054b50) end--;
    if (le32(end) != 0x06054b50) return;
    size_t at = le32(end + 16);
    for (uint32_t left = le16(end + 10); left && at + 46 <= size && le32(at) == 0x02014b50; left--) {
        const size_t length = le16(at + 28);
        if (at + 46 + length > size) break;
        const std::string name(reinterpret_cast<const char *>(b + at + 46), length);
        if ((name.ends_with(".jnilib") || name.ends_with(".dylib")) && name.find("arm64") == std::string::npos && name.find("aarch64") == std::string::npos)
            found.insert(name.substr(name.rfind('/') + 1));
        at += 46 + length + le16(at + 30) + le16(at + 32);
    }
}

// Adds the names of the Mac libraries in a folder of the program's that have no arm64 code, which an Apple silicon Java cannot
// load. Folders inside the bundle are read to the bottom, and others only at their top, as one can be a folder of many programs.
void addIntelLibraries(NSString *folder, NSString *bundle, std::set<std::string> &found) {
    NSFileManager *files = NSFileManager.defaultManager;
    folder = folder.stringByStandardizingPath;
    if ([folder hasPrefix:@"/System/"] || [folder hasPrefix:@"/Library/"]) return;
    const bool inside = [[folder stringByAppendingString:@"/"] hasPrefix:[bundle.stringByStandardizingPath stringByAppendingString:@"/"]];
    folder = folder.stringByResolvingSymlinksInPath;  // the opener's copies have links to the program's folders
    NSDirectoryEnumerator *names = [files enumeratorAtPath:folder];
    int left = 20000;
    for (NSString *name in names) {
        if (!left--) {
            found.insert("(too many files)");
            return;
        }
        if (!inside) [names skipDescendants];
        NSString *kind = name.pathExtension.lowercaseString, *path = [folder stringByAppendingPathComponent:name];
        if (([kind isEqual:@"jnilib"] || [kind isEqual:@"dylib"]) && !hasArm64(path)) found.insert(name.lastPathComponent.UTF8String);
        if ([kind isEqual:@"jar"]) addJarLibraries(path, found);
    }
}

// bin/java in the folder that java_home prints with `options`, or an empty string.
std::string javaHomeProgram(const char *options) {
    FILE *p = popen((std::string("/usr/libexec/java_home ") + options + " 2>/dev/null").c_str(), "r");
    if (!p) return "";
    char line[1024] = "";
    bool got = fgets(line, sizeof line, p) != nullptr;
    pclose(p);
    if (!got) return "";
    std::string home = line;
    while (!home.empty() && (home.back() == '\n' || home.back() == '\r')) home.pop_back();
    std::string java = home + "/bin/java";
    return access(java.c_str(), X_OK) == 0 ? java : "";
}

// The Java for a program. One with Intel libraries has an x86_64 Java, under Rosetta. Any other has Java 8 for Apple silicon,
// from B32_ARM64_JAVA_HOME (the opener's) or as installed, and needs no Rosetta. Without the one that fits, it is the Java that
// java_home prints. B32_JAVA_HOME sets another Java's home folder for every program.
std::string javaProgram(bool intelLibraries) {
    for (const char *setting : {"B32_JAVA_HOME", "B32_ARM64_JAVA_HOME"}) {
        const char *home = getenv(setting);
        if (!home || !*home || (intelLibraries && !std::strcmp(setting, "B32_ARM64_JAVA_HOME"))) continue;
        const std::string java = std::string(home) + "/bin/java";
        if (access(java.c_str(), X_OK) == 0) return java;
        log("%s: no bin/java in %s", setting, home);
    }
    const std::string fitting = javaHomeProgram(intelLibraries ? "-F -a x86_64" : "-F -v 1.8 -a arm64");
    return fitting.empty() ? javaHomeProgram("") : fitting;
}

// The folder of LWJGL 2 for Apple silicon when a program's Intel libraries are all LWJGL's, or an empty string. Its jars and
// libraries (2.9.4) have the classes of the games' 2.7 and 2.8. B32_OWN_LWJGL=1 leaves the game's.
std::string appleSiliconLwjgl(const std::set<std::string> &found) {
    static const std::set<std::string> parts = {"liblwjgl.jnilib", "liblwjgl.dylib", "openal.dylib", "libopenal.dylib", "libjinput-osx.jnilib", "libjinput-osx.dylib"};
    const char *home = getenv("B32_JAVA_HOME") ?: getenv("B32_ARM64_JAVA_HOME");
    if (!home || !*home || getenv("B32_OWN_LWJGL")) return "";
    if (!found.count("liblwjgl.jnilib") && !found.count("liblwjgl.dylib")) return "";
    for (const std::string &name : found)
        if (!parts.count(name)) return "";
    const std::string folder = std::string(home) + "/lib/lwjgl";
    for (const char *file : {"/lwjgl.jar", "/lwjgl_util.jar", "/liblwjgl.dylib", "/openal.dylib"})
        if (access((folder + file).c_str(), R_OK)) return "";
    return folder;
}

// Whether the program of a script has Intel libraries: the folder of the jar after -jar, in the bundle's Resources, beside
// the bundle or in a folder beside it (the eAdventure programs). A jar that is not found counts as one that has.
bool scriptHasIntelLibraries(const std::string &script) {
    const size_t option = script.find("-jar ");
    if (option == std::string::npos) return true;
    size_t from = option + 5, to = from;
    while (to < script.size() && !std::strchr(" \t\r\n\"';&|()", script[to])) to++;
    NSString *jar = @(script.substr(from, to - from).c_str()).lastPathComponent, *bundle = NSBundle.mainBundle.bundlePath;
    if (!jar.length) return true;
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *beside = bundle.stringByDeletingLastPathComponent;
    NSMutableArray *folders = [NSMutableArray arrayWithObjects:[bundle stringByAppendingPathComponent:@"Contents/Resources"], beside, nil];
    for (NSString *name in [files contentsOfDirectoryAtPath:beside error:nil]) [folders addObject:[beside stringByAppendingPathComponent:name]];
    for (NSString *folder in folders)
        if ([files fileExistsAtPath:[folder stringByAppendingPathComponent:jar]]) {
            std::set<std::string> found;
            addIntelLibraries(folder, bundle, found);
            return !found.empty();
        }
    return true;
}
}  // namespace

// Apple's Java was in JavaVM.framework, by version (Versions/1.6/Home/bin/java), and its last ones are gone. The eAdventure programs are scripts in a small
// launcher (Platypus) that name it so.
std::string b32::withTodaysJava(const std::string &script) {
    static const std::string old = "/System/Library/Frameworks/JavaVM.framework/";
    std::string out;
    size_t at = 0;
    for (size_t found; (found = script.find(old, at)) != std::string::npos;) {
        size_t end = found;
        while (end < script.size() && !std::strchr(" \t\r\n\"';&|()", script[end])) end++;
        const std::string path = script.substr(found, end - found);
        out += script.substr(at, found - at);
        at = end;
        static const std::string java = javaProgram(scriptHasIntelLibraries(script));
        if (java.empty() || path.size() < 5 || path.substr(path.size() - 5) != "/java" || access(path.c_str(), X_OK) == 0) {
            out += path;
            continue;
        }
        const char before = found ? script[found - 1] : ' ';
        if (before == '"' || before == '\'') {
            out += java;
            continue;
        }
        for (const char ch : java) {
            if (ch == ' ') out += '\\';
            out += ch;
        }
    }
    return out + script.substr(at);
}

// int launchJavaApplication(int argc, const char **argv, CFDictionaryRef infoDictionary) (JavaApplicationLauncher,
// a private framework; the arguments as JavaApplicationStub passes them: main's argc and argv and the main bundle's
// Info.plist, whose Java dictionary it has found). Returns only if Java can't be started.
B32_THUNK(_launchJavaApplication) {
    int argc = c.args.i32();
    GuestAddr argv = c.args.ptr();
    NSDictionary *info = (NSDictionary *)c.rt.bridge().toHost(c.args.ptr());
    NSDictionary *java = [info isKindOfClass:[NSDictionary class]] ? info[@"Java"] : nil;
    NSString *bundle = NSBundle.mainBundle.bundlePath;
    NSString *mainClass = java[@"MainClass"];
    if (![java isKindOfClass:[NSDictionary class]] || ![mainClass isKindOfClass:[NSString class]]) {
        log("launchJavaApplication: no Java dictionary with a MainClass in the Info.plist");
        return c.ret(1);
    }
    // The folders with the program's Java classes and libraries.
    NSMutableSet *folders = [NSMutableSet setWithObject:[bundle stringByAppendingPathComponent:@"Contents/Resources"]];
    for (NSString *entry in strings(java[@"ClassPath"]))
        for (NSString *part in [expand(entry, java, bundle) componentsSeparatedByString:@":"])
            if (part.absolutePath) [folders addObject:part.pathExtension.length ? part.stringByDeletingLastPathComponent : part];
    NSMutableArray *options = [NSMutableArray array];
    for (NSString *option in strings(java[@"VMOptions"]))
        [options addObjectsFromArray:[expand(option, java, bundle) componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
    if ([java[@"Properties"] isKindOfClass:[NSDictionary class]] && [java[@"Properties"][@"java.library.path"] isKindOfClass:[NSString class]])
        [options addObject:[@"-Djava.library.path=" stringByAppendingString:expand(java[@"Properties"][@"java.library.path"], java, bundle)]];
    for (NSString *option in options)
        if ([option hasPrefix:@"-Djava.library.path="])
            for (NSString *part in [[option substringFromIndex:20] componentsSeparatedByString:@":"])
                if (part.absolutePath) [folders addObject:part];
    std::set<std::string> found;
    for (NSString *folder in folders) addIntelLibraries(folder, bundle, found);
    // The arm64 Java's folder can have LWJGL 2 for Apple silicon (lib/lwjgl), which takes the place of a game's.
    const std::string lwjgl = found.empty() ? "" : appleSiliconLwjgl(found);
    const bool intelLibraries = !found.empty() && lwjgl.empty();
    std::string names;
    for (const std::string &name : found) names += " " + name;
    log("launchJavaApplication: Intel libraries:%s%s", names.empty() ? " none" : names.c_str(), lwjgl.empty() ? "" : ", with LWJGL for Apple silicon in their place");
    std::string program = javaProgram(intelLibraries);
    if (program.empty()) {
        log("launchJavaApplication: no Java installed (/usr/libexec/java_home found none)");
        return c.ret(1);
    }
    std::vector<std::string> args{program};
    NSString *name = info[@"CFBundleName"];
    if ([name isKindOfClass:[NSString class]]) args.push_back(std::string("-Xdock:name=") + name.UTF8String);
    for (NSString *option in strings(java[@"VMOptions"]))
        for (NSString *word in [expand(option, java, bundle) componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet])
            // -d32 asks for a 32-bit Java, which today's has not (Zipeg, Blocks That Matter's launcher).
            if (word.length && ![word isEqualToString:@"-d32"]) args.push_back(word.UTF8String);
    NSMutableArray *classPath = [NSMutableArray array];
    for (NSString *entry in strings(java[@"ClassPath"])) [classPath addObject:expand(entry, java, bundle)];
    if (!lwjgl.empty()) {
        args.push_back("-Dorg.lwjgl.librarypath=" + lwjgl);
        args.push_back("-Dnet.java.games.input.librarypath=" + lwjgl);
        [classPath insertObject:@((lwjgl + "/lwjgl_util.jar").c_str()) atIndex:0];
        [classPath insertObject:@((lwjgl + "/lwjgl.jar").c_str()) atIndex:0];
    }
    if (classPath.count) {
        args.push_back("-cp");
        args.push_back([classPath componentsJoinedByString:@":"].UTF8String);
    }
    // With no WorkingDirectory, the com.apple.mrj.application.workingdirectory property, else $APP_PACKAGE/.., the
    // folder that contains the bundle, as Apple's JavaApplicationLauncher.framework (10.13.6) does; the sample launcher
    // above used the bundle. Project; Orbit loads media/*.png from a folder beside its bundle.
    NSString *mrjCwd = [java[@"Properties"] isKindOfClass:NSDictionary.class]
                           ? java[@"Properties"][@"com.apple.mrj.application.workingdirectory"] : nil;
    NSString *cwd = java[@"WorkingDirectory"] ? expand(java[@"WorkingDirectory"], java, bundle)
                  : mrjCwd ? expand(mrjCwd, java, bundle)
                           : bundle.stringByDeletingLastPathComponent;
    args.push_back(std::string("-Duser.dir=") + cwd.UTF8String + "/");
    NSDictionary *properties = java[@"Properties"];
    if ([properties isKindOfClass:[NSDictionary class]])
        for (NSString *key in properties) {
            id value = properties[key];
            if ([key isKindOfClass:[NSString class]] && [value isKindOfClass:[NSString class]])
                args.push_back(std::string("-D") + key.UTF8String + "=" + expand(value, java, bundle).UTF8String);
        }
    // A game with LWJGL has a view to draw in, which its library looks for and today's Java does not give (app/mac/java_view.m).
    NSString *view = [NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"libB32JavaView.dylib"];
    if (lwjgl.empty() && [[classPath componentsJoinedByString:@":"] rangeOfString:@"lwjgl" options:NSCaseInsensitiveSearch].length &&
        [NSFileManager.defaultManager fileExistsAtPath:view])
        args.push_back(std::string("-agentpath:") + view.fileSystemRepresentation);
    args.push_back(mainClass.UTF8String);
    for (NSString *argument in strings(java[@"Arguments"])) args.push_back(expand(argument, java, bundle).UTF8String);
    // The program's own arguments, but for the process serial number Finder once passed.
    for (int i = 1; i < argc; i++) {
        std::string a = c.mem.cstr(c.mem.read<uint32_t>(argv + uint32_t(i) * 4));
        if (a.rfind("-psn_", 0) != 0) args.push_back(a);
    }
    // A muted run (B32_MUTE) stays muted past the exec: the games bundle OpenAL Soft (LWJGL's openal.dylib), whose
    // "null" backend outputs nothing (ALSOFT_DRIVERS). Java's own javax.sound is not reached by this.
    if (const char *mute = getenv("B32_MUTE"); mute && *mute && std::strcmp(mute, "0") != 0) setenv("ALSOFT_DRIVERS", "null", 1);
    if (chdir(cwd.fileSystemRepresentation) != 0) log("launchJavaApplication: can't change to %s", cwd.UTF8String);
    std::string line;
    for (const auto &a : args) line += " " + a;
    log("launchJavaApplication: exec%s", line.c_str());
    std::fflush(nullptr);
    std::vector<char *> raw;
    for (auto &a : args) raw.push_back(a.data());
    raw.push_back(nullptr);
    execv(program.c_str(), raw.data());
    log("launchJavaApplication: exec %s failed: %s", program.c_str(), strerror(errno));
    c.ret(1);
}
