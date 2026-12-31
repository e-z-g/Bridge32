// B32_SANDBOX=1: the process puts itself in a macOS sandbox before the guest is loaded, so a guest that goes wrong
// can't reach the rest of the Mac. On 5 December 2026 HTML Stripper's crash handler sent SIGKILL to garbage pids,
// one of them -1, and ended about sixty of the user's programs; a file manager under test could as easily delete
// files. The sandbox holds for every process the guest starts, too.
//
// Signals: only to this process and its children. Files: written, made, renamed or deleted only in the folder the
// app is in (the test copy), the user's Library (not its folders of the user's own data, nor LaunchAgents and the
// like), ~/Documents and the hidden items at the top of the home folder (not the shell's, ssh's, git's, Claude's and
// the like), the temporary folders and /dev, and the folders in B32_SANDBOX_WRITE (colon-separated). Everything else
// is read-only; reading isn't limited.
#pragma once

#import <Foundation/Foundation.h>
#include <pwd.h>
#include <sandbox.h>
#include <unistd.h>
#include <cstdlib>
#include <string>

#include "core/Log.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

namespace b32::app {

inline std::string sandboxQuote(NSString *path) {
    // The kernel compares real paths (/private/var, not /var).
    char real[PATH_MAX];
    std::string p = realpath(path.fileSystemRepresentation, real) ? real : path.fileSystemRepresentation;
    std::string out = "\"";
    for (char ch : p) {
        if (ch == '"' || ch == '\\') out += '\\';
        out += ch;
    }
    return out + "\"";
}

// A path as a sandbox regular expression's literal text.
inline std::string sandboxRegexQuote(NSString *path) {
    char real[PATH_MAX];
    std::string p = realpath(path.fileSystemRepresentation, real) ? real : path.fileSystemRepresentation;
    std::string out;
    for (char ch : p) {
        if (std::string("\\^$.|?*+()[]{}\"").find(ch) != std::string::npos) out += '\\';
        out += ch;
    }
    return out;
}

inline void enterSandbox(NSString *bundlePath) {
    const char *on = getenv("B32_SANDBOX");
    if (!on || !*on || std::string(on) == "0") return;
    // A program the guest opened (Subway Scramble's DRM wrapper opens its projector in a second Bridge32) is already
    // in its parent's sandbox, which holds for every process started from it, and macOS refuses a second.
    if (getenv("B32_SANDBOX_ENTERED")) {
        b32::log("B32_SANDBOX: in the sandbox of the process that started this one");
        return;
    }
    NSString *home = NSHomeDirectory();
    NSMutableArray<NSString *> *writable = [NSMutableArray arrayWithObjects:bundlePath.stringByDeletingLastPathComponent,
                                                                           NSTemporaryDirectory(), @"/private/tmp",
                                                                           @"/private/var/folders", @"/dev", nil];
    if (const char *more = getenv("B32_SANDBOX_WRITE"))
        for (NSString *dir in [@(more) componentsSeparatedByString:@":"])
            if (dir.length) [writable addObject:dir];

    std::string profile = "(version 1)\n(allow default)\n"
                          "(deny signal)\n(allow signal (target self))\n(allow signal (target children))\n"
                          "(deny file-write*)\n(allow file-write*";
    for (NSString *dir in writable) profile += "\n  (subpath " + sandboxQuote(dir) + ")";
    // The user's Library, where programs keep their data in folders of every name (Game Maker's runner in
    // ~/Library/<company>/<game>: Animosity), but not the folders that hold the user's own data or start programs
    // (the maintainer's choice, 5 December 2026).
    NSString *library = [home stringByAppendingPathComponent:@"Library"];
    profile += "\n  (require-all (subpath " + sandboxQuote(library) + ")\n    (require-not (require-any";
    for (NSString *kept in @[@"Keychains", @"Mail", @"Messages", @"Safari", @"Containers", @"Group Containers",
                             @"Mobile Documents", @"CloudStorage", @"Calendars", @"Accounts", @"LaunchAgents",
                             @"Daemon Containers", @"Application Scripts", @"Biome", @"IdentityServices", @"Photos",
                             @"Passes", @"Shortcuts", @"Developer", @"Sharing", @"Suggestions", @"Reminders",
                             @"Services", @"Application Support/AddressBook", @"Application Support/com.apple.TCC"])
        profile += "\n      (subpath " + sandboxQuote([library stringByAppendingPathComponent:kept]) + ")";
    profile += ")))";
    // ~/Documents and the hidden files and folders at the top of the home folder, where many ports keep their
    // settings and saves (~/.goonies.cfg, ~/.roadfighter/, ~/Documents/UserConfig.sav: nine programs of the triage
    // exited for want of them), but not those that hold the user's shell, keys, tools or Claude's own (the
    // maintainer's choice, 12 December 2026).
    profile += "\n  (subpath " + sandboxQuote([home stringByAppendingPathComponent:@"Documents"]) + ")";
    profile += "\n  (require-all (regex #\"^" + sandboxRegexQuote(home) + "/\\.[^/]+\")\n    (require-not (require-any";
    for (NSString *kept in @[@".ssh", @".gnupg", @".config", @".local", @".claude", @".claude.json", @".zshrc",
                             @".zprofile", @".zshenv", @".zlogin", @".zlogout", @".zsh_history", @".zsh_sessions",
                             @".bashrc", @".bash_profile", @".bash_login", @".bash_logout", @".bash_history",
                             @".bash_sessions", @".profile", @".inputrc", @".gitconfig", @".git-credentials",
                             @".gitignore_global", @".netrc", @".aws", @".azure", @".kube", @".docker", @".npmrc",
                             @".npm", @".yarnrc", @".cargo", @".rustup", @".pyenv", @".nvm", @".gem", @".bundle",
                             @".m2", @".gradle", @".vscode", @".cursor", @".oh-my-zsh", @".terminfo", @".lldbinit",
                             @".gdbinit", @".vimrc", @".vim", @".viminfo", @".emacs", @".emacs.d", @".tmux.conf",
                             @".hgrc", @".pypirc", @".condarc", @".Trash", @".CFUserTextEncoding", @".cups",
                             @".lesshst", @".python_history", @".node_repl_history", @".wget-hsts"])
        profile += "\n      (subpath " + sandboxQuote([home stringByAppendingPathComponent:kept]) + ")";
    profile += ")))";
    // The folders a program that follows the XDG layout makes for itself in ~/.config, ~/.local/share and
    // ~/.local/state (X-Moto: ~/.local/share/xmoto), and those three folders where they are missing, but none of the
    // entries other tools made there.
    // Those made by a sandboxed program before, listed by Bridge32's mkdir (core/thunks/posix.cpp), stay open.
    NSString *madeList = [home stringByAppendingPathComponent:@"Library/Application Support/Bridge32/xdg-folders.txt"];
    NSSet<NSString *> *made = [NSSet setWithArray:[[NSString stringWithContentsOfFile:madeList encoding:NSUTF8StringEncoding
                                                                                 error:nil] ?: @"" componentsSeparatedByString:@"\n"]];
    for (NSString *xdg in @[@".config", @".local/share", @".local/state"]) {
        NSString *dir = [home stringByAppendingPathComponent:xdg];
        for (NSString *made = dir; made.length > home.length; made = made.stringByDeletingLastPathComponent)
            if (![NSFileManager.defaultManager fileExistsAtPath:made]) profile += "\n  (literal " + sandboxQuote(made) + ")";
        profile += "\n  (require-all (regex #\"^" + sandboxRegexQuote(dir) + "/[^/]+\")\n    (require-not (require-any";
        profile += "\n      (literal \"/\")";  // require-any needs one filter
        for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil])
            if (![made containsObject:[xdg stringByAppendingPathComponent:entry]])
                profile += "\n      (subpath " + sandboxQuote([dir stringByAppendingPathComponent:entry]) + ")";
        profile += ")))";
    }
    profile += ")\n";
    // B32_SANDBOX_OFFLINE=1: no connections out over IP, for a test run of a program as it is with no network
    // (CountRun's score server answers with an error page the game draws as its table).
    // The Mac itself stays in reach. Without this, a program that looks for others on the local network makes macOS show
    // "Allow Bridge32 to find devices on local networks?", once for each copy the tests make.
    if (getenv("B32_SANDBOX_OFFLINE"))
        // The Mac itself last: with the resolver's line after it, 127.0.0.1 was refused too (Savage XR's tutorial, a server
        // in the game itself).
        profile += "(deny network-outbound (remote ip))\n(deny network-outbound (literal \"/private/var/run/mDNSResponder\"))\n"
                   "(allow network-outbound (remote ip \"localhost:*\"))\n";
    // B32_SANDBOX_NO_PROGRAMS=1, for test runs: none of the Mac's installed programs is started, nor the tools that
    // reach other programs or start services. Google's Music Manager entered itself with the Mac's Google updater
    // (26 December 2026). The home folder is the account's, whatever HOME is for the run.
    if (getenv("B32_SANDBOX_NO_PROGRAMS")) {
        const struct passwd *account = getpwuid(getuid());
        NSString *own = account && account->pw_dir ? @(account->pw_dir) : home;
        profile += "(deny process-exec\n  (subpath \"/Applications\")\n  (subpath \"/Library/Google\")\n  (subpath " +
                   sandboxQuote([own stringByAppendingPathComponent:@"Applications"]) + ")\n  (subpath " +
                   sandboxQuote([own stringByAppendingPathComponent:@"Library"]) +
                   ")\n  (literal \"/bin/launchctl\")\n  (literal \"/usr/bin/open\")\n  (literal \"/usr/bin/osascript\")"
                   "\n  (literal \"/usr/sbin/installer\"))\n";
    }
    // B32_SANDBOX_NO_GAME_CENTER=1, for test runs: GameKit finds no Game Center service, so a test's play adds no
    // achievements or scores to the account signed in on the Mac. Starbase Gunship signed in and read that account's
    // achievements (26 December 2026).
    // B32_SANDBOX_NO_SOUND=1: the sound server is out of reach, for a Java program's test run. Its Java replaces this process
    // and plays past B32_MUTE.
    if (getenv("B32_SANDBOX_NO_SOUND")) profile += "(deny mach-lookup (global-name \"com.apple.audio.audiohald\"))\n";
    if (getenv("B32_SANDBOX_NO_GAME_CENTER")) profile += "(deny mach-lookup (global-name \"com.apple.gamed\"))\n";
    // B32_SANDBOX_NO_SETTINGS=1, for test runs: the preferences service (cfprefsd) is out of reach, since it writes a
    // program's settings in the account's own ~/Library/Preferences whatever home folder the run has. The settings
    // then last as long as the run, or are files in the run's home folder. Open XML Converter had entered itself in
    // the settings of the Mac's Microsoft AutoUpdate (26 December 2026).
    // With the service out of reach, CoreFoundation reads the account's settings files itself, so a program found what an
    // earlier run or the user had set (Mummy's Treasure offered to overwrite a previous game). Those files are closed
    // too, but not the system's (.GlobalPreferences has the languages, com.apple.* the frameworks' settings).
    if (getenv("B32_SANDBOX_NO_SETTINGS")) {
        profile += "(deny mach-lookup (global-name \"com.apple.cfprefsd.agent\") (global-name \"com.apple.cfprefsd.daemon\"))\n";
        const struct passwd *account = getpwuid(getuid());
        if (account && account->pw_dir) {
            const std::string folder = sandboxRegexQuote(@(account->pw_dir)) + "/Library/Preferences/";
            profile += "(deny file-read-data (require-all (regex #\"^" + folder + ".*\\.plist$\")\n"
                       "  (require-not (regex #\"^" + folder + "(ByHost/)?(\\.GlobalPreferences|com\\.apple\\.)\"))))\n";
        }
    }

    // B32_SANDBOX_NO_ASKING=1, for test runs: the folders that need the user's permission in macOS (the account's Desktop,
    // Documents and Downloads, its media folders, other disks) are closed, so the question never comes up. So is
    // the automount folder /home, a network volume for macOS: Amaya's file pane opened it and stood still, and the question
    // stayed on the screen after the program had ended (29 December 2026). The folders a run may write in stay open, and
    // those of B32_SANDBOX_READ.
    if (getenv("B32_SANDBOX_NO_ASKING")) {
        const struct passwd *account = getpwuid(getuid());
        // The extended attributes too: a disk's Finder info brings the question as well (JuhOS X).
        profile += "(deny file-read-data file-read-xattr (require-all (require-any\n  (subpath \"/Volumes\")\n  (subpath \"/System/Volumes/Data/home\")"
                   "\n  (subpath \"/Network\")";
        if (account && account->pw_dir)
            for (NSString *folder in @[@"Desktop", @"Documents", @"Downloads", @"Pictures", @"Movies", @"Music", @".Trash",
                                       @"Library/Mobile Documents", @"Library/CloudStorage"])
                profile += "\n  (subpath " + sandboxQuote([@(account->pw_dir) stringByAppendingPathComponent:folder]) + ")";
        profile += ")\n  (require-not (require-any";
        for (NSString *dir in writable) profile += "\n  (subpath " + sandboxQuote(dir) + ")";
        if (const char *more = getenv("B32_SANDBOX_READ"))
            for (NSString *dir in [@(more) componentsSeparatedByString:@":"])
                if (dir.length) profile += "\n  (subpath " + sandboxQuote(dir) + ")";
        profile += "))))\n";
    }

    char *error = nullptr;
    if (sandbox_init(profile.c_str(), 0, &error) != 0) {
        // Not running the guest unprotected when protection was asked for.
        b32::log("B32_SANDBOX: the sandbox could not be entered (%s); stopping", error ? error : "no reason given");
        if (error) sandbox_free_error(error);
        std::exit(1);
    }
    setenv("B32_SANDBOX_ENTERED", "1", 1);
    b32::log("B32_SANDBOX: signals to this process and its children only; writes only in %lu folders. The profile:\n%s",
             (unsigned long)writable.count, profile.c_str());
}

}  // namespace b32::app

#pragma clang diagnostic pop
