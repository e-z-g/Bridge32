---
name: Xcode 2
platform: macos
kind: app
developer: Apple
reports:
  - date: 2026-11-29
    bridge32: "f19156c9"
    pr: 28
    guest: i386
    app_version: "2.5"
    level: 3
    source: pr
    notes: Opens a project into its project window, with Groups and Files, the file list and the toolbar. Building from its window isn't supported.
    screenshots:
      - url: https://github.com/user-attachments/assets/34a54077-e432-427c-be6c-1293fe3aefb0
        caption: Hello2's project window
  - date: 2026-12-10
    bridge32: "3554beb0"
    pr: 29
    guest: i386
    app_version: "2.5"
    level: 3
    source: pr
    notes: Stays up with a project open after it checks for running processes. Its file editor isn't checked, and a project that has saved state can make it abort.
    screenshots:
      - url: https://github.com/user-attachments/assets/0e4ef974-57d5-48a4-8e54-5991a6e9328a
        caption: Hello2's project window, reopened
  - date: 2026-12-10
    bridge32: "b62ab1b3"
    pr: 30
    guest: i386
    app_version: "2.5"
    level: 3
    source: pr
    notes: Opens a source file into its editor, passed at launch, with the file and symbol bars. Opening one by clicking in the project window and building aren't checked.
    screenshots:
      - url: https://github.com/user-attachments/assets/bca87ebe-55a6-4e75-9a34-c95c878e7c86
        caption: main.m in the editor
---

Xcode 2.5 (8M2558) is on the Xcode Tools disc image. Wrap its `Xcode.app` from `DeveloperTools.pkg`
with `tools/make-app.sh`, then copy that package's `Library/PrivateFrameworks/*.framework` and
`Library/Frameworks/*.framework` into the wrapper's `Contents/B32Guest/Frameworks` and its
`Library/Xcode` into the wrapper's `Contents/Library`. Its frameworks are split-segment libraries, which
load at the addresses they were linked for.

Open a project by passing its path when launching the wrapped app.
