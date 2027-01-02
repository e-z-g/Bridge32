#!/bin/sh
# Wraps a decrypted 32-bit iOS app (.app directory or .ipa) into a Mac
# Catalyst app that runs it through Bridge32.
#
#   tools/make-app.sh [--orientation landscape-right|landscape-left|portrait] [--guest-libs DIR]
#                     [--controller tilt|swipe] [--fps] [--device iphone|ipad] Game.ipa [Out.app]
#
# --fps shows a frame rate counter and logs slow frames (or run with
# B32_SHOW_FPS=1).
#
# --controller maps a game controller's right stick and D-pad: "tilt" fakes
# the accelerometer (racing games), "swipe" swipes from the middle of the
# screen (maze games like PAC-MAN); see core/uikit/Controller.mm.
#
# --guest-libs (or $B32_GUEST_LIBS) names a folder of armv6/armv7 builds of
# libstdc++, libgcc_s, libc++, libc++abi and libxml2, such as an old iPhoneOS
# SDK's /usr/lib; they're copied into the app and run as guest code for the
# games that link them.
#
# The guest's files go in Out.app/Contents/Resources, so the game's
# NSBundle mainBundle, nibs and resources resolve as on the device.
#
# Given an i386 or PowerPC Mac app (Foo.app/Contents/...) instead, it wraps that
# into the AppKit shell for its architecture (build/i386/Bridge32.app, or
# build/ppc/Bridge32.app for an app with no i386 slice, from -DB32_MAC=ON; the options above
# don't apply): the app's Resources become the shell's, and its executable and
# Frameworks go to Contents/B32Guest with their relative layout intact.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
shell_app="${B32_SHELL_APP:-$root/build/catalyst/Bridge32.app}"
orientation=""
guest_libs="${B32_GUEST_LIBS:-}"
controller=""
device=""
fps=""
while :; do
    case "${1:-}" in
    --orientation) orientation=$2; shift 2 ;;
    --guest-libs) guest_libs=$2; shift 2 ;;
    --controller) controller=$2; shift 2 ;;
    --device) device=$2; shift 2 ;;
    --fps) fps=1; shift ;;
    *) break ;;
    esac
done
input=$1

if [ -d "$input/Contents" ]; then
    guest=${input%/}
    # With no CFBundleExecutable (Rocky The Monkey 1.0's Info.plist has none), macOS runs the file in Contents/MacOS
    # named as the bundle, and failing that the only file there.
    executable=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$guest/Contents/Info.plist" 2>/dev/null) || {
        executable=$(basename "$guest" .app)
        [ -f "$guest/Contents/MacOS/$executable" ] || executable=$(ls "$guest/Contents/MacOS" | head -1)
    }
    # The guest's architectures: an i386 slice wins over a PowerPC one in a
    # universal binary, since the Intel guest is the better tested.
    guest_archs() { python3 -I "$here/macho-archs.py" "$1" 2>/dev/null; }
    runs_here() { guest_archs "$1" | grep -qwE 'i386|ppc'; }
    # A launcher script (TowerFall's starts a Mono kickstart binary) isn't what
    # runs: its Mach-O beside it is, from the same folder.
    chdir_flag=""
    if ! runs_here "$guest/Contents/MacOS/$executable"; then
        for candidate in "$guest"/Contents/MacOS/*; do
            [ -f "$candidate" ] && runs_here "$candidate" || continue
            executable=$(basename "$candidate")
            chdir_flag=1
            break
        done
    fi
    if guest_archs "$guest/Contents/MacOS/$executable" | grep -qw i386; then
        guest_arch=i386
    elif guest_archs "$guest/Contents/MacOS/$executable" | grep -qw ppc; then
        guest_arch=ppc
    else
        echo "$guest has no i386 or PowerPC code to run" >&2
        exit 1
    fi
    shell_app="${B32_MAC_SHELL_APP:-$root/build/$guest_arch/Bridge32.app}"
    [ -d "$shell_app" ] || { echo "build the AppKit shell first: cmake -S . -B build/$guest_arch -DB32_GUEST_ARCH=$guest_arch -DB32_MAC=ON" >&2; exit 1; }
    name=$(basename "$guest" .app)
    out=${2:-$root/build/apps/$name.app}
    mkdir -p "$(dirname "$out")"
    rm -rf "$out"
    cp -R "$shell_app" "$out"
    # B32_LINK_GUEST=1: the guest isn't copied. Its folders are linked from the wrapper after signing (below), so the
    # wrapper is the shell and a plist, made in a moment whatever the guest's size, and the guest runs from where it
    # is (the Bridge32 Launcher's way: a program's own files, resource forks and Finder info are read in place).
    link=${B32_LINK_GUEST:-}
    if [ -z "$link" ]; then
    mkdir -p "$out/Contents/B32Guest/MacOS" "$out/Contents/Resources"
    # Clones where the disk can: guests are often gigabytes.
    clone() { cp -cR "$1" "$2" 2>/dev/null || cp -R "$1" "$2"; }
    clone "$guest/Contents/MacOS/." "$out/Contents/B32Guest/MacOS/"
    [ -d "$guest/Contents/Resources" ] && clone "$guest/Contents/Resources/." "$out/Contents/Resources/"
    # An i386 or PowerPC app inside the Resources (a launcher's game: Trine's TrineGame.app) is wrapped too, in
    # place; -[NSWorkspace launchApplication:] on it starts it through Bridge32 (core/appkit/appkit.mm).
    find "$out/Contents/Resources" -maxdepth 2 -type d -name '*.app' | while IFS= read -r nested; do
        nested_exec=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$nested/Contents/Info.plist" 2>/dev/null) || continue
        runs_here "$nested/Contents/MacOS/$nested_exec" || continue
        mv "$nested" "$nested.b32guest"
        sh "$here/make-app.sh" "$nested.b32guest" "$nested" > /dev/null
        rm -rf "$nested.b32guest"
    done
    # and are found beside the executable too (openFrameworks reads "../Resources/data" from it: Super Hexagon).
    ln -s ../Resources "$out/Contents/B32Guest/Resources"
    [ -d "$guest/Contents/Frameworks" ] && clone "$guest/Contents/Frameworks" "$out/Contents/B32Guest/Frameworks"
    # Whatever else sits beside the executable's folder goes with it: a game may keep its libraries in a
    # folder of its own (Contents/PhysX) and load them by a path relative to the executable.
    for dir in "$guest/Contents"/*/; do
        case "$(basename "$dir")" in
        MacOS | Resources | Frameworks | _CodeSignature) ;;
        *) clone "${dir%/}" "$out/Contents/B32Guest/$(basename "$dir")"
           # and is found through the bundle too: Unity players look for [NSBundle mainBundle]'s Contents/Data.
           [ -e "$out/Contents/$(basename "$dir")" ] || ln -s "B32Guest/$(basename "$dir")" "$out/Contents/$(basename "$dir")" ;;
        esac
    done
    # and so do loose files there but the bundle's own (Titanium Desktop reads Contents/manifest and tiapp.xml from
    # the bundle: Number Pyramid).
    for file in "$guest/Contents"/* "$guest/Contents"/.[!.]*; do
        [ -f "$file" ] && [ ! -L "$file" ] || continue
        name=$(basename "$file")
        case "$name" in
        # .DS_Store too: only the Finder's view of the folder, and codesign refuses one that is a link (Gold Miner Joe).
        [Ii]nfo.[Pp]list | PkgInfo | CodeResources | version.plist | .DS_Store) ;;  # Info.Plist: Dreamscape Mystery
        *) clone "$file" "$out/Contents/B32Guest/$name"
           [ -e "$out/Contents/$name" ] || ln -s "B32Guest/$name" "$out/Contents/$name" ;;
        esac
    done
    # The program's Info.plist goes there unchanged as well. Bridge32 gives it to the program when it reads its
    # bundle's Contents/Info.plist as a file (core/objc/overrides.mm), since the wrapper's is a merged one: a GameSalad
    # game's publishing license is a signature over the bytes of its Info.plist (Bass Cat).
    [ -f "$guest/Contents/Info.plist" ] && cp "$guest/Contents/Info.plist" "$out/Contents/B32Guest/Info.plist"
    # A program in the copy that lost its execute bit gets it back: a Steam download made with DepotDownloader
    # leaves them off, and Wine (TransGaming's Cider: GTA Vice City) checks Frameworks/wineserver with access(X_OK)
    # before starting it.
    find "$out/Contents/B32Guest" -type f ! -perm -u+x -size -64M 2>/dev/null | while IFS= read -r file; do
        case "$(file -b "$file")" in *Mach-O*executable*) chmod +x "$file" ;; esac
    done
    fi
    python3 -I "$here/merge-mac-plist.py" "$guest/Contents/Info.plist" "$root/app/mac/Info.plist" "$out/Contents/Info.plist" "$executable"
    [ -n "$chdir_flag" ] && /usr/libexec/PlistBuddy -c "Add :B32GuestChdir bool true" "$out/Contents/Info.plist"
    # Where the app came from: a Mac App Store app checks its own bundle against "anchor apple generic" before its
    # receipt (The Island: Castaway 2), and the wrapper is signed ad hoc, so Bridge32 checks the original instead.
    # B32_KEEP_ORIGINAL=1 (an app that is to run on its own, away from the original): an untouched copy of an App
    # Store original goes inside, in Contents/B32Original, and is the one checked.
    if [ -n "${B32_KEEP_ORIGINAL:-}" ] && [ -d "$guest/Contents/_MASReceipt" ]; then
        mkdir -p "$out/Contents/B32Original"
        ditto "$guest" "$out/Contents/B32Original/$(basename "$guest")"
        # plutil, as PlistBuddy reads an apostrophe in a name as an opening quote (Dominic Crane's Dreamscape Mystery).
        plutil -replace B32OriginalApp -string "Contents/B32Original/$(basename "$guest")" "$out/Contents/Info.plist"
    else
        original=$(cd "$guest" 2>/dev/null && pwd -P) && plutil -replace B32OriginalApp -string "$original" "$out/Contents/Info.plist"
    fi
    if [ -z "$link" ]; then
    # Resource forks go alongside as plain files, since signing can't take them.
    (cd "$guest/Contents" && find . -type f -xattrname com.apple.ResourceFork) | while IFS= read -r file; do
        relative=${file#./}
        mkdir -p "$out/Contents/B32Guest/Forks/$(dirname "$relative")"
        cat "$guest/Contents/$relative/..namedfork/rsrc" > "$out/Contents/B32Guest/Forks/$relative"
    done
    # So does Finder info (type, creator, flags), which classic programs look for their files by: 32 bytes a file in
    # B32Guest/FinderInfo (CrossCards lists its Scenarios folder for files of type 'CCsc').
    (cd "$guest/Contents" && find . -type f -xattrname com.apple.FinderInfo) | while IFS= read -r file; do
        relative=${file#./}
        mkdir -p "$out/Contents/B32Guest/FinderInfo/$(dirname "$relative")"
        xattr -px com.apple.FinderInfo "$guest/Contents/$relative" | xxd -r -p > "$out/Contents/B32Guest/FinderInfo/$relative"
    done
    # The guest's own code signatures come off the copy: Bridge32 runs that code itself and needs none, and macOS
    # moves a bundle holding code signed with a certificate since revoked to the Trash as malware (Celestial
    # Mechanica's Flash Player projector, 11 Dec 2026). A Mac App Store app's own check looks at the original
    # (B32OriginalApp, above).
    find "$out/Contents/B32Guest" -type f -perm -u+x -size -256M 2>/dev/null | while IFS= read -r file; do
        case "$(file -b "$file")" in *Mach-O*) codesign --remove-signature "$file" 2>/dev/null || true ;; esac
    done
    fi
    # The program's own files are found in Contents/MacOS too, beside the shell's executable, linked: Bridge32 starts
    # the program from there (app/mac/main.mm), so it sees the path it has on a Mac. Programs that take their folder
    # from their own path (StepMania's three folders up, Jetbot's ".app/Contents/MacOS" test) reach the bundle's
    # folder and Resources as they would there. A name that is the shell's own executable's is left out (the program
    # then runs from B32Guest/MacOS, as before). Made after signing, as the other links.
    mac_links() {
        shell_exec=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$out/Contents/Info.plist" 2>/dev/null)
        for file in "$out/Contents/B32Guest/MacOS"/*; do
            { [ -e "$file" ] || [ -L "$file" ]; } || continue
            name=$(basename "$file")
            [ "$name" = "$shell_exec" ] && continue
            { [ -e "$out/Contents/MacOS/$name" ] || [ -L "$out/Contents/MacOS/$name" ]; } && continue
            ln -s "../B32Guest/MacOS/$name" "$out/Contents/MacOS/$name"
        done
        # An AppleScript Studio program starts its tools with shell commands, and Bridge32 runs them (hostShellCommand).
        # A hard link to the shell's executable with the tool's name gives the process that name, which such scripts
        # look for with ps and killall (Video Ambush's mplayer).
        grep -qsa AppleScriptKit "$out/Contents/B32Guest/MacOS"/* || return 0
        find -L "$out/Contents/Resources" -maxdepth 2 -type f -perm -u+x 2>/dev/null | while IFS= read -r file; do
            case "$(file -b "$file")" in *Mach-O*executable*) ;; *) continue ;; esac
            name=$(basename "$file")
            [ -e "$out/Contents/MacOS/$name" ] || ln "$out/Contents/MacOS/$shell_exec" "$out/Contents/MacOS/$name" || true
        done
    }
    # Signing fails on a bundle with extended attributes, which old apps have. Removing them from a read-only file
    # fails too (Super Splatters' Cg library), so the copy is made writable first.
    chmod -R u+w "$out"
    xattr -crs "$out"  # -s: on links themselves (a Steam copy's dangling data link: DEFCON)
    codesign --force --sign - "$out"
    if [ -n "$link" ]; then
        # Linked after signing (a link out of the bundle is something codesign refuses to seal): the guest's MacOS,
        # Resources (the wrapper's own: the shell has none), Frameworks and any other folder beside them, laid out as
        # the copies would be, and whatever sits beside Contents.
        g=$(cd "$guest" && pwd -P)
        mkdir -p "$out/Contents/B32Guest"
        ln -s "$g/Contents/MacOS" "$out/Contents/B32Guest/MacOS"
        [ -d "$g/Contents/Resources" ] && ln -s "$g/Contents/Resources" "$out/Contents/Resources"
        ln -s ../Resources "$out/Contents/B32Guest/Resources"
        if [ -d "$g/Contents/Frameworks" ]; then
            ln -s "$g/Contents/Frameworks" "$out/Contents/B32Guest/Frameworks"
            ln -s B32Guest/Frameworks "$out/Contents/Frameworks"
        fi
        for dir in "$g/Contents"/*/; do
            name=$(basename "$dir")
            case "$name" in
            MacOS | Resources | Frameworks | _CodeSignature) ;;
            *) ln -s "${dir%/}" "$out/Contents/B32Guest/$name"
               [ -e "$out/Contents/$name" ] || ln -s "B32Guest/$name" "$out/Contents/$name" ;;
            esac
        done
        for file in "$g/Contents"/* "$g/Contents"/.[!.]*; do
            [ -f "$file" ] && [ ! -L "$file" ] || continue
            name=$(basename "$file")
            case "$name" in
            # .DS_Store too: only the Finder's view of the folder, and codesign refuses one that is a link (Gold Miner Joe).
            [Ii]nfo.[Pp]list | PkgInfo | CodeResources | version.plist | .DS_Store) ;;  # Info.Plist: Dreamscape Mystery
            *) ln -s "$file" "$out/Contents/B32Guest/$name"
               [ -e "$out/Contents/$name" ] || ln -s "B32Guest/$name" "$out/Contents/$name" ;;
            esac
        done
        [ -f "$g/Contents/Info.plist" ] && ln -s "$g/Contents/Info.plist" "$out/Contents/B32Guest/Info.plist"
        for item in "$g"/*; do
            [ "$(basename "$item")" = Contents ] || ln -s "$item" "$out/$(basename "$item")"
        done
        mac_links
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$out"
        echo "$out"
        exit 0
    fi
    # The guest's Frameworks are found through the bundle too (an Adobe AIR app's launcher looks for its runtime at
    # [NSBundle mainBundle]'s Frameworks/Adobe AIR.framework: Osada); after signing, which would check the code in it.
    [ -d "$out/Contents/B32Guest/Frameworks" ] && [ ! -e "$out/Contents/Frameworks" ] && ln -s B32Guest/Frameworks "$out/Contents/Frameworks"
    mac_links
    # Folders at the bundle's top level, beside Contents (dim3 games keep theirs in Foo.app/Data), go to the
    # same place, after signing, since codesign refuses a bundle root holding anything but Contents. The
    # seal doesn't cover them, which only matters to Gatekeeper for a quarantined copy.
    for item in "$guest"/*; do
        [ "$(basename "$item")" = Contents ] || clone "$item" "$out/$(basename "$item")"
    done
    # Re-wrapping leaves LaunchServices remembering the old signature.
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$out"
    echo "$out"
    exit 0
fi

[ -d "$shell_app" ] || { echo "build the Catalyst shell first: cmake --build build/catalyst" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

case "$input" in
*.ipa)
    unzip -q "$input" -d "$work/ipa"
    guest=$(ls -d "$work"/ipa/Payload/*.app | head -1)
    ;;
*)
    guest=$input
    ;;
esac
[ -f "$guest/Info.plist" ] || { echo "$input has no Info.plist" >&2; exit 1; }

name=$(basename "$guest" .app)
out=${2:-$root/build/apps/$name.app}
mkdir -p "$(dirname "$out")"
rm -rf "$out"
cp -R "$shell_app" "$out"

# Guest files, minus its iOS signature and FairPlay leftovers.
resources="$out/Contents/Resources"
mkdir -p "$resources"
(cd "$guest" && tar cf - --exclude _CodeSignature --exclude SC_Info --exclude embedded.mobileprovision \
    --exclude CodeResources --exclude ResourceRules.plist .) | (cd "$resources" && tar xf -)

# Nibs compiled for iOS 7 and 8 are folders of objects-<version>+.nib and
# runtime.nib; today's UIKit reads keyedobjects.nib from such a folder. The
# newest of the old archives goes in under that name.
find "$resources" -type d -name '*.nib' | while IFS= read -r nib; do
    [ -f "$nib/keyedobjects.nib" ] && continue
    archive=$(ls "$nib"/objects-*.nib 2>/dev/null | sort -t- -k2 -V | tail -1)
    [ -n "$archive" ] || archive="$nib/runtime.nib"
    [ -f "$archive" ] && cp "$archive" "$nib/keyedobjects.nib"
done

if [ -n "$guest_libs" ]; then
    mkdir -p "$resources/B32GuestLibraries"
    for lib in "$guest_libs"/libstdc++*.dylib "$guest_libs"/libgcc_s*.dylib "$guest_libs"/libxml2*.dylib \
               "$guest_libs"/libc++*.dylib; do
        [ -f "$lib" ] && cp "$lib" "$resources/B32GuestLibraries/"
    done
fi

python3 -I "$here/merge-plist.py" "$guest/Info.plist" "$root/app/Info.plist" "$out/Contents/Info.plist" "$(basename "$guest")" $orientation

# The device the guest sees, when its UIDeviceFamily says otherwise (iPad
# builds relabelled for iPhone).
case "$device" in
iphone) family=1 ;;
ipad) family=2 ;;
"") family="" ;;
*) echo "--device is iphone or ipad" >&2; exit 1 ;;
esac
if [ -n "$family" ]; then
    /usr/libexec/PlistBuddy -c "Delete :B32GuestDeviceFamily" -c "Add :B32GuestDeviceFamily array" \
        -c "Add :B32GuestDeviceFamily:0 integer $family" "$out/Contents/Info.plist"
fi

[ -n "$controller" ] && /usr/libexec/PlistBuddy -c "Add :B32Controller string $controller" "$out/Contents/Info.plist"
[ -n "$fps" ] && /usr/libexec/PlistBuddy -c "Add :B32ShowFPS bool true" "$out/Contents/Info.plist"

"$here/sign-app.sh" "$out"
echo "$out"
