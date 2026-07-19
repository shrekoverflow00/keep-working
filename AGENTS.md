# AGENTS.md — KeepWorking

Menu bar app (Swift, AppKit, SwiftPM) that keeps a MacBook awake with the lid
closed so agents (Claude Code / Codex) can keep working headless, viewable
over Screen Sharing/VNC. Single executable target, no external dependencies.

## Layout

```
Sources/KeepWorking/main.swift           # everything: CLI modes, menu app, power, hooks
Sources/KeepWorking/VirtualDisplay.swift # vendored from ~/usb-display-mode TBDisplayCore
build.sh                                 # release build + .app assembly + signing
Info.plist                               # bundle id: dev.shrekoverflow.keepworking
```

`VirtualDisplay.swift` is vendored (not a path dependency) so the repo builds
standalone for sharing. Upstream lives at
`~/usb-display-mode/mac-app/TBDisplayCore/Sources/TBDisplayCore/Display/VirtualDisplay.swift`
— if that improves, re-vendor.

## Build / run / test

```bash
swift build                               # debug
./build.sh && open KeepWorking.app        # release .app in project root
.build/debug/KeepWorking --test           # create+verify+destroy a virtual display
.build/debug/KeepWorking --detect claude  # what process detection sees
echo '{"session_id":"t1"}' | .build/debug/KeepWorking --hook claude start  # marker test
```

Restart the app after rebuilding: `osascript -e 'quit app "KeepWorking"'; open KeepWorking.app`.

## Core design (hard-won facts — don't re-litigate)

- **`pmset -a disablesleep 1` is the ONLY software way to survive a lid
  close.** caffeinate/IOPM assertions block idle sleep only; clamshell sleep
  ignores them. Confirmed by Caffeinated's own docs.
- **Lid close cannot be pre-empted.** `AppleClamshellState` (ioreg) flips
  only as sleep is already committed — arm in advance; never try to
  enable-on-close. Lid *reopen* detection is fine and used for auto-disarm.
- **Virtual display is lazy**: created via the private `CGVirtualDisplay`
  API only when the last *real* display goes offline, cloning the built-in
  panel's remembered resolution (UserDefaults). Destroyed when a real
  display returns. Docked/clamshell with external monitor = no virtual
  display needed.
- **caffeinate runs with `-dis`**: `-d` keeps the display awake so
  computer-use agents don't capture black frames. It carries duration
  semantics: `-t` (timed), `-w pid` (process-tied).
- **Process detection**: `pgrep -ax NAME`, then drop matches whose
  executable path contains `.app/Contents/`. Both flags matter:
  `-a` because BSD pgrep silently excludes the caller's *ancestors* (a
  claude session that launched us would be invisible); the bundle filter
  because **ChatGPT.app ships an embedded `codex` app-server** that would
  otherwise read as "codex is running" whenever the desktop app is open.
- **Claude Code = lifecycle hooks; Codex = polling only.** Claude
  SessionStart/SessionEnd hooks (in `~/.claude/settings.json`) call
  `KeepWorking --hook claude start|end` → marker files in
  `~/Library/Application Support/KeepWorking/sessions/` + distributed
  notification (`dev.shrekoverflow… "com.abe.keepworking.sessions-changed"`).
  Codex's single `notify` config slot is occupied by the ChatGPT desktop
  integration and only signals turn-ends — do not clobber it.
- **Marker GC**: a crashed agent never runs SessionEnd; markers whose agent
  has no live process are deleted every 15s tick.
- **Unattended arm/disarm needs passwordless pmset**: optional sudoers rule
  at `/etc/sudoers.d/keepworking`, scoped to exactly
  `pmset -a disablesleep 1|0`, validated with `visudo -cf` before install.
  Fallback is an osascript admin prompt.
- **In-app installers**: "Install Claude Code Hooks" menu item merges hooks
  into `~/.claude/settings.json` pointing at `Bundle.main.executablePath`
  (path-correct on any machine, dedupes stale KeepWorking entries). Hidden
  when installed. Same pattern for the sudoers item.

## Release / signing (for sharing builds)

- `build.sh` auto-detects a **Developer ID Application** identity and signs
  with hardened runtime + timestamp; falls back to ad-hoc (recipients then
  need right-click → Open). "Apple Development" certs are useless for
  distribution — Developer ID only.
- Notarization (creds stored as keychain profile `keepworking`, team
  `9AK3KERCDP`):
  ```bash
  ditto -c -k --keepParent KeepWorking.app KeepWorking.zip
  xcrun notarytool submit KeepWorking.zip --keychain-profile keepworking --wait
  xcrun stapler staple KeepWorking.app
  ditto -c -k --keepParent KeepWorking.app KeepWorking-vX.Y.Z.zip   # final artifact
  ```
- Verify: `spctl -a -vv -t exec KeepWorking.app` → `Notarized Developer ID`.
- Distribute the **zip**, never the bare .app (bundles are folders).
  Every update needs the full submit→staple→zip cycle again.

## Privacy

- Git identity is intentionally pseudonymous (`Kanalo Shrek`, noreply
  email). Keep it that way; don't commit with a real identity.
- The signed .app necessarily embeds the real cert name — that's fine for
  direct sharing, but `.gitignore` keeps `*.zip` and `KeepWorking.app/` out
  of the repo.

## Gotchas

- `set -euo pipefail` + `grep` with no match kills scripts silently — the
  identity probe in build.sh needs its `|| true`.
- Apple Silicon's linker auto-ad-hoc-signs binaries, so a missing codesign
  step can go unnoticed — check `codesign -dv` when in doubt.
- Changing CFBundleIdentifier resets UserDefaults (prefs are keyed by it).
- macOS may cache the menu bar app; always quit before replacing the bundle.
