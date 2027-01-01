// Java applications: Apple's JavaApplicationStub, whose launchJavaApplication starts the program's Java classes.
//
// A Java application bundle of the 2000s is Apple's stub program and the program's jars (Contents/Resources/Java),
// described by the Info.plist's Java dictionary. The stub runs here as guest code; launchJavaApplication then runs the
// installed Java (Oracle's Java 8 on the maintainer's Mac, x86_64, under Rosetta) as the program itself, by exec:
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

// The installed Java's program: java_home's answer, then bin/java. B32_JAVA_HOME names another Java's home folder.
std::string javaProgram() {
    if (const char *given = getenv("B32_JAVA_HOME"); given && *given) {
        const std::string java = std::string(given) + "/bin/java";
        if (access(java.c_str(), X_OK) == 0) return java;
        log("B32_JAVA_HOME: no bin/java in %s", given);
    }
    FILE *p = popen("/usr/libexec/java_home 2>/dev/null", "r");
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
        static const std::string java = javaProgram();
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
    std::string program = javaProgram();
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
    if ([[classPath componentsJoinedByString:@":"] rangeOfString:@"lwjgl" options:NSCaseInsensitiveSearch].length &&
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
