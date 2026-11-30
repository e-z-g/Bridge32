---
name: Bean
platform: macos
kind: app
developer: James Hoover
reports:
  - date: 2026-11-29
    bridge32: "9074f12e"
    pr: 27
    guest: ppc
    app_version: "3.1.1"
    level: 3
    source: pr
    notes: Opens an untitled document with its toolbar, ruler and page drawn. Typing and saving aren't checked.
    screenshots:
      - url: https://github.com/user-attachments/assets/87fc9926-36ee-4933-9b8f-9c2aa95c0717
        caption: Untitled document with its ruler and page
---

Bean is a universal binary; `tools/make-app.sh` picks its i386 slice, so wrap it into the PowerPC
shell to run the PowerPC one:

```sh
B32_MAC_SHELL_APP=build/ppc/Bridge32.app tools/make-app.sh Bean.app
```
