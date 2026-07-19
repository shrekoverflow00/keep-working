# KeepWorking

Finally you can shut the laptop, and Claude / Codex / Agent will keep working.

Menu bar app that lets a MacBook keep working with the lid closed. Point it at your agents 
and the Mac stays up while they work, then goes back to sleep when they're done.

Don't keep your laptop ajar.

## How it works

Arming does three things (any off-path undoes all three):

1. Stands by to create a **virtual display** (`CGVirtualDisplay` private
   API) the moment the last real display goes offline — cloning the built-in
   panel's exact resolution — so Screen Sharing always has a desktop. It
   disappears again when a real display returns.
2. Runs **`pmset -a disablesleep 1`** — the only thing that survives a lid
   close; caffeinate can't block clamshell sleep.
3. Spawns **`caffeinate`** to carry time limits / process-watching.

## Build & run

Self-contained Swift package — needs only Xcode command line tools,
Apple Silicon, macOS 14+.

```bash
git clone <this repo> && cd keep-working
./build.sh && open KeepWorking.app
```

First-run setup lives in the menu: **Install Claude Code Hooks** (instant
agent detection) and **Allow Toggling Without Password** (sudoers rule for
unattended arm/disarm).

## Usage

1. Enable Screen Sharing once (menu has a shortcut to the setting).
2. Either turn on **Auto** (arms while Claude Code / Codex sessions run) or
   pick a manual duration: until turned off, 1/4/8 hours, or while a
   specific agent runs.
3. Close the lid, VNC in from the other machine.

Claude Code sessions are detected instantly via SessionStart/SessionEnd
hooks in `~/.claude/settings.json` calling `KeepWorking --hook`. Codex is
detected by process polling (it has no lifecycle hooks). Reopening the lid
disarms manual/timed sessions (toggle in menu).

For unattended arm/disarm without password prompts, the app offers a sudoers
rule scoped to exactly `pmset -a disablesleep 0/1`
(`/etc/sudoers.d/keepworking`; remove with `sudo rm`).

## Debugging

```bash
.build/debug/KeepWorking --test           # create/destroy a test virtual display
.build/debug/KeepWorking --detect claude  # what the process watcher sees
```

## Caveats

- While armed, the Mac won't sleep at all — even in a bag on battery.
- If the app crashes while armed, sleep stays disabled; the menu offers
  "Re-enable" on next launch.
- Private API + sudoers rule: personal tool, not App-Store-able.
