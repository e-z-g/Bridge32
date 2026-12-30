#!/usr/bin/env python3
"""Writes the Info.plist for a wrapped Mac app: the guest's own keys (bundle id,
name, NSMainNibFile, NSPrincipalClass, document types) with the shell's
executable and the keys that describe the original binary replaced.

usage: merge-mac-plist.py GUEST_INFO_PLIST SHELL_INFO_PLIST OUT_INFO_PLIST [GUEST_EXECUTABLE]

GUEST_EXECUTABLE overrides the guest's CFBundleExecutable, for launcher scripts.
"""
import os
import plistlib
import subprocess
import sys

# Keys about the original binary or the systems it ran on.
DROP = {
    "LSMinimumSystemVersion", "LSMinimumSystemVersionByArchitecture", "LSArchitecturePriority", "LSRequiresCarbon",
    "LSRequiresNativeExecution", "NSJavaNeeded", "NSJavaPath", "NSJavaRoot", "DTPlatformBuild", "DTPlatformVersion",
    "DTSDKBuild", "DTSDKName", "DTCompiler", "DTXcode", "DTXcodeBuild", "BuildMachineOSBuild",
    # Signing rules of the original (ResourceRules.plist), which today's codesign refuses ("invalid resource
    # specification rule(s)": The Missing Ink could not be wrapped).
    "CFBundleResourceSpecification",
}
FROM_SHELL = {"CFBundleExecutable", "NSRequiresAquaSystemAppearance"}


def load_lenient(path):
    """A plist as macOS reads it: plistlib first, else through plutil, whose reader takes what plistlib refuses
    (Rocky The Monkey 1.0's Info.plist has <key>APPL</key> where a <string> belongs)."""
    try:
        with open(path, "rb") as f:
            return plistlib.load(f)
    except Exception:
        xml = subprocess.run(["plutil", "-convert", "xml1", "-o", "-", path], check=True, capture_output=True).stdout
        return plistlib.loads(xml)


def main():
    guest_path, shell_path, out_path = sys.argv[1:4]
    guest = load_lenient(guest_path)
    with open(shell_path, "rb") as f:
        shell = plistlib.load(f)
    merged = {k: v for k, v in guest.items() if k not in DROP}
    merged["B32GuestExecutable"] = sys.argv[4] if len(sys.argv) > 4 else guest["CFBundleExecutable"]
    # A bundle with no CFBundleName has its executable's name as the application's name on a Mac, so the wrapper's
    # CFBundleName is set to it, in place of the shell's Bridge32 (Kiss Me's application menu, "Mirror Stage").
    if "CFBundleName" not in guest and guest.get("CFBundleExecutable"):
        merged["CFBundleName"] = guest["CFBundleExecutable"]
    if "LSMinimumSystemVersion" in guest:
        merged["B32GuestSDKVersion"] = guest["LSMinimumSystemVersion"]
    # An old Apple application keeps its com.apple. identifier, which today's Launch Services knows and refuses to
    # open at an old version (kLSIncompatibleApplicationVersionErr, -10664: Mac OS X 10.1's Calculator, Chess and
    # Stickies). The wrapper gets one of its own, which also keeps the old app's preferences apart from today's;
    # the original is kept.
    identifier = guest.get("CFBundleIdentifier", "")
    if identifier.lower().startswith("com.apple."):
        merged["B32GuestBundleIdentifier"] = identifier
        merged["CFBundleIdentifier"] = "local.bridge32." + identifier
    # An empty identifier, as in a REALbasic program made without one, leaves today's AppKit without open and save panels:
    # +[NSSavePanel savePanel] is nil in a native program with such an Info.plist too (RealArchiver).
    if "CFBundleIdentifier" in guest and not identifier.strip():
        name = str(guest.get("CFBundleName") or guest.get("CFBundleExecutable") or "program")
        plain = "".join(c if c.isascii() and c.isalnum() else "-" for c in name).strip("-")
        merged["CFBundleIdentifier"] = "local.bridge32." + (plain or "program")
    merged.update({k: shell[k] for k in FROM_SHELL if k in shell})
    merged.setdefault("NSPrincipalClass", "NSApplication")
    # Retina for what macOS draws (menus, title bar, dialogs), scale 1 for what the program sees unless it says it
    # supports high-resolution displays: the wrapper is always marked NSHighResolutionCapable, and the program's own
    # answer goes in B32GuestHighResolution, by which Bridge32 tells a program that doesn't a backing scale of 1
    # (core/appkit/appkit.mm). StarCraft 1.18 set its content size to its view's size in backing pixels from its
    # frame-change notification, which at a scale of 2 doubled the window without end. B32_HIGH_RESOLUTION=1 when
    # wrapping lets the program see the real scale all the same (The Island: Castaway 2 draws at full resolution).
    guest_high = bool(merged.get("NSHighResolutionCapable", False)) or os.environ.get("B32_HIGH_RESOLUTION") == "1"
    merged["NSHighResolutionCapable"] = True
    merged["B32GuestHighResolution"] = guest_high
    with open(out_path, "wb") as f:
        plistlib.dump(merged, f)


if __name__ == "__main__":
    main()
