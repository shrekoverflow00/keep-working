# CLAUDE.md

@AGENTS.md

All project knowledge lives in AGENTS.md (single source of truth — update it
there, not here). Quick orientation:

- One-file app: `Sources/KeepWorking/main.swift`; vendored private-API
  wrapper in `VirtualDisplay.swift`.
- Verify changes with `.build/debug/KeepWorking --test` and `--detect`, then
  `./build.sh` + restart the app.
- The "Core design" section of AGENTS.md records decisions that look wrong
  but aren't (pgrep flags, lazy virtual display, why caffeinate isn't
  enough). Read it before "fixing" any of them.
