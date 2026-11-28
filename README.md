# FocusLock

A tiny macOS app that pins one app (e.g. ChatGPT) fullscreen and blocks switching to anything else until you enter an unlock code.

## Build

```bash
./build.sh
cp -R build/FocusLock.app ~/Applications/
```

Requires Xcode command-line tools. On first start, grant FocusLock **Accessibility** and **Screen & System Audio Recording** access (System Settings → Privacy & Security).

## Use

1. Open FocusLock, choose the app, set an unlock code, optionally an auto-unlock time.
2. Click **Start Lock**.
3. Press **⌃⌥⌘L** to enter the code and unlock.

While locked it keeps the target app fullscreen and frontmost, relaunches the target if it quits, and blocks ⌘Tab, ⌘Q, ⌘H, ⌘M, ⌘W, Spotlight, ⌥Space, Force Quit, Mission Control, Launchpad and Spaces shortcuts.

Start Lock quits every other app (Finder and Apple's system agents excepted), including third-party menu-bar apps and helpers such as ChatGPT Computer Use; anything opened during the lock is quit too, and force-quit after 5 seconds. Apps that were open before the lock are reopened in the background on unlock. Only one copy of FocusLock can run.

## Recording

While a lock is running (from Start Lock until unlock), FocusLock saves a 1280 px wide JPEG screenshot of the main display every 15 seconds (4 per minute, no audio). Each lock gets its own folder: `~/Movies/FocusLock/YYYY-MM-DD_session-NN/HH-mm-ss.jpg`. Images older than 7 days are deleted. Settings are in `Recorder.swift`. Needs Screen Recording permission.

`build.sh` signs with a local self-signed certificate named "FocusLock Signing" so permissions survive rebuilds; create one in Keychain Access (or change the `codesign` line to `--sign -` and re-grant permissions after each build).

## Protection (recommended)

One-time setup, and again after every `./build.sh` (needs your admin password):

```bash
sudo ./install-focuslock.sh
```

This installs, owned by root so they can't be changed without an admin password:

- the app at `/Library/Application Support/FocusLock/FocusLock.app` (`~/Applications/FocusLock.app` links to it);
- `focuslock-helper`, which stores the running lock and ends it **only with the correct code** (or after the auto-unlock time), and blocks YouTube, game sites, Twitch, TikTok, Roblox and Netflix via `/etc/hosts` during a lock;
- `focuslock-watchdog`, a LaunchDaemon that reopens FocusLock, still locked, within a few seconds if it is stopped or force-quit, and after a restart or log-out.

While locked, FocusLock also ignores `kill`/`killall`. The site list is in `focuslock-helper`. `sudo ./install-focuslock.sh --uninstall` removes it all.

Leaving both code fields empty uses the default code from `main.swift`.

Not tamper-proof: SSH, a forced restart or trackpad gestures can get around it. Meant for focus, not security.
