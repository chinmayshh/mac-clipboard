# MacClipboard

Windows-style clipboard history for macOS. Menu-bar app, no Dock icon, no dependencies.
Single-file Objective-C (`main.m`), built with clang — no Swift toolchain needed.

## Build and run

```bash
./build.sh
open MacClipboard.app
```

## Use

- Copy any text anywhere — it is added to history automatically (polls the pasteboard every 0.5s).
- Press **⌘⇧V** (Cmd+Shift+V, the macOS equivalent of Win+V) to open history.
- ↑↓ select, **⏎** or double-click to copy-and-paste into the previous app, **esc** to close.
- Drag the panel background to move it. No dead zone — the whole card is draggable.
- Click the **☆** beside an item to star it (**★**): starred items are kept forever.
  Click again to unstar.
- 📋 menu-bar icon: open, clear history, quit.

History (newest first, de-duplicated) is stored in
`~/Library/Application Support/MacClipboard/history.json`. Only the last 15
unstarred items are kept — older unstarred copies are deleted automatically.
Starred items never expire and do not count toward the 15.

## Permissions

Auto-paste (⏎ inserting text for you) needs **System Settings → Privacy & Security →
Accessibility** enabled for MacClipboard. Without it, selection still copies to the
clipboard — just press ⌘V yourself.

## Notes / limits

- Text only. Images, files, and rich text are not stored (v1).
- Clipboard marked transient/concealed by password managers is never stored.
- Not set to launch at login automatically — add `MacClipboard.app` in
  System Settings → General → Login Items if wanted.

## Uninstall

Quit the app, delete `MacClipboard.app`, and delete
`~/Library/Application Support/MacClipboard/` to erase stored history.

## Self-test

```bash
MacClipboard.app/Contents/MacOS/MacClipboard --selftest
```
