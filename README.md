# FocusLock

A tiny macOS app that pins one app (e.g. ChatGPT) fullscreen and blocks switching to anything else until you enter an unlock code.

## Build

```bash
./build.sh
cp -R build/FocusLock.app ~/Applications/
```

Requires Xcode command-line tools. On first start, grant FocusLock **Accessibility** access (System Settings → Privacy & Security → Accessibility). After rebuilding, re-toggle that permission.

## Use

1. Open FocusLock, choose the app, set an unlock code, optionally an auto-unlock time.
2. Click **Start Lock**.
3. Press **⌃⌥⌘L** to enter the code and unlock.

While locked it keeps the target app fullscreen and frontmost, hides other apps, relaunches the target if it quits, and blocks ⌘Tab, ⌘Q, ⌘H, ⌘M, ⌘W, Spotlight, Force Quit, Mission Control, Launchpad and Spaces shortcuts.

Not tamper-proof: SSH, a forced restart or trackpad gestures can get around it. Meant for focus, not security.
