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
    merged.update({k: shell[k] for k in FROM_SHELL if k in shell})
    merged.setdefault("NSPrincipalClass", "NSApplication")
    # A program that doesn't say it supports high-resolution displays ran on a Retina Mac at a backing scale of 1
    # (magnified); the shell, built against today's SDK, would be given 2. StarCraft 1.18 sets its content size to its
    # view's size in backing pixels from its frame-change notification, which at 2 doubled the window without end.
    merged.setdefault("NSHighResolutionCapable", False)
    # B32_HIGH_RESOLUTION=1 when wrapping: marked as supporting them all the same, for a program whose menus and text
    # are otherwise blurred (its own drawing may stay at a backing scale of 1, as an OpenGL view does unless it asks).
    if os.environ.get("B32_HIGH_RESOLUTION") == "1":
        merged["NSHighResolutionCapable"] = True
    with open(out_path, "wb") as f:
        plistlib.dump(merged, f)


if __name__ == "__main__":
    main()
