// KeepWorking - menu bar app to keep a MacBook usable with the lid closed.
//
// One switch: "Keep Mac Up When Lid Closed". Turning it on does three things:
//  1. Creates a virtual display (TBDisplayCore's CGVirtualDisplay wrapper) so
//     Screen Sharing/VNC has a real desktop once the built-in panel goes away.
//  2. Runs `pmset -a disablesleep 1` — the only thing that actually survives a
//     lid close; caffeinate alone cannot block clamshell sleep.
//  3. Spawns `caffeinate` to hold an idle-sleep assertion and carry the
//     duration: `-t` for time limits, `-w <pid>` when tied to a process.
//
// Agent integration: Claude Code SessionStart/SessionEnd hooks invoke this
// binary with `--hook claude start|end`, which maintains marker files and
// pings the running menu app via distributed notification. With "Auto" mode
// enabled, the app arms itself the moment a session starts and stands down
// when the last one ends. Codex has no lifecycle hooks (and its single
// `notify` slot is taken by the ChatGPT desktop integration), so codex
// presence rides on process polling.
//
// Lid: closing can be detected (AppleClamshellState) but NOT pre-empted —
// clamshell sleep is committed before userspace could flip disablesleep, so
// arming must happen in advance. The lid watcher handles the reverse:
// reopening the lid auto-disarms manual/timed sessions.

import AppKit

// MARK: - Shell helpers

enum Shell {
    @discardableResult
    static func run(_ path: String, _ args: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    static func output(_ path: String, _ args: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Runs a shell command with admin rights (standard macOS auth prompt).
    @discardableResult
    static func runPrivileged(_ command: String) -> Bool {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        return error == nil
    }

    /// Pids of CLI processes named exactly `name`.
    /// -a includes our own ancestors (BSD pgrep skips them by default, which
    /// would hide a session this binary was launched under). Matches whose
    /// executable lives inside an .app bundle are dropped: ChatGPT.app ships
    /// an embedded `codex` app-server that would otherwise pin the Mac awake
    /// whenever the desktop app is open.
    static func pids(of name: String) -> [Int32] {
        output("/usr/bin/pgrep", ["-ax", name])
            .split(separator: "\n")
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            .filter { pid in
                let comm = output("/bin/ps", ["-p", String(pid), "-o", "comm="])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return !comm.contains(".app/Contents/")
            }
    }
}

// MARK: - Agent session markers (written by --hook, read by the menu app)

enum Sessions {
    static let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/KeepWorking/sessions")
    static let notificationName = Notification.Name("com.abe.keepworking.sessions-changed")

    static func start(agent: String, id: String) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? Data().write(to: dir.appendingPathComponent("\(agent)-\(id)"))
        post()
    }

    static func end(agent: String, id: String) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(agent)-\(id)"))
        post()
    }

    static func post() {
        DistributedNotificationCenter.default().postNotificationName(
            notificationName, object: nil, userInfo: nil, deliverImmediately: true)
    }

    static func markers() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    /// Drop markers whose agent has no live process — a crashed agent never
    /// runs its SessionEnd hook, and a stale marker would pin the Mac awake.
    static func garbageCollect() {
        for marker in markers() {
            let agent = marker.split(separator: "-").first.map(String.init) ?? marker
            if Shell.pids(of: agent).isEmpty {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(marker))
            }
        }
    }
}

// MARK: - Claude Code hook installation (self-service, path-correct)

enum ClaudeHooks {
    static let settingsURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/settings.json")

    static var binaryPath: String {
        Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    static func installed() -> Bool {
        guard let data = try? Data(contentsOf: settingsURL),
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains(binaryPath)
    }

    /// Merge SessionStart/SessionEnd hooks into ~/.claude/settings.json,
    /// replacing any stale KeepWorking entries (e.g. from an old install path).
    /// Rewrites the file pretty-printed; other settings are preserved.
    static func install() -> Bool {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            root = json
        }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for (event, phase) in [("SessionStart", "start"), ("SessionEnd", "end")] {
            var entries = hooks[event] as? [[String: Any]] ?? []
            entries.removeAll { entry in
                ((entry["hooks"] as? [[String: Any]]) ?? []).contains { hook in
                    (hook["command"] as? String)?.contains("KeepWorking") == true
                }
            }
            entries.append([
                "hooks": [[
                    "type": "command",
                    "command": binaryPath,
                    "args": ["--hook", "claude", phase],
                    "timeout": 10,
                ] as [String: Any]],
            ])
            hooks[event] = entries
        }
        root["hooks"] = hooks
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return false
        }
        try? FileManager.default.createDirectory(
            at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: settingsURL)) != nil
    }
}

// MARK: - Lid state

enum Clamshell {
    /// True when the lid is closed. Readable, but not pre-emptable: by the
    /// time this flips, clamshell sleep is already committed, so it is only
    /// useful for reacting to the lid re-opening.
    static func isClosed() -> Bool {
        Shell.output("/usr/sbin/ioreg", ["-r", "-k", "AppleClamshellState", "-d", "1"])
            .contains("\"AppleClamshellState\" = Yes")
    }
}

// MARK: - CLI modes (run before any GUI setup)

// `--hook <agent> <start|end>`: invoked by Claude Code SessionStart/SessionEnd
// hooks. Reads the hook's stdin JSON for session_id, updates markers, pings
// the menu app, exits.
if let flagIndex = CommandLine.arguments.firstIndex(of: "--hook"),
   CommandLine.arguments.indices.contains(flagIndex + 2) {
    let agent = CommandLine.arguments[flagIndex + 1]
    let phase = CommandLine.arguments[flagIndex + 2]
    var id = "unknown"
    if isatty(0) == 0 {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let sessionID = json["session_id"] as? String {
            id = sessionID
        }
    }
    phase == "start" ? Sessions.start(agent: agent, id: id) : Sessions.end(agent: agent, id: id)
    exit(0)
}

// `--detect <name>`: print the pids the process watcher would match.
if let flagIndex = CommandLine.arguments.firstIndex(of: "--detect"),
   CommandLine.arguments.indices.contains(flagIndex + 1) {
    let name = CommandLine.arguments[flagIndex + 1]
    let pids = Shell.pids(of: name)
    print(pids.isEmpty ? "\(name): not running" : "\(name): \(pids)")
    exit(0)
}

// `--test`: create a virtual display, verify it comes online, tear down.
if CommandLine.arguments.contains("--test") {
    let mgr = VirtualDisplayManager.shared
    guard mgr.isSupported else {
        print("FAIL: CGVirtualDisplay API unavailable")
        exit(1)
    }
    guard let did = mgr.createDisplay(id: 99, name: "KeepWorking Test", width: 1920, height: 1080, hiDPI: true) else {
        print("FAIL: createDisplay returned nil")
        exit(1)
    }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetOnlineDisplayList(16, &ids, &count)
    let online = Array(ids.prefix(Int(count)))
    print("Online displays: \(online)")
    let ok = online.contains(did)
    mgr.destroyDisplay(id: 99)
    print(ok ? "OK: virtual display \(did) came online" : "FAIL: \(did) not in online list")
    exit(ok ? 0 : 1)
}

enum DefaultsKey {
    static let autoAgents = "autoAgents"
    static let lidAutoOff = "lidAutoOff"
    // Last-seen built-in panel mode, so the virtual display can match it
    // even when created while the panel is already offline.
    static let builtinWidth = "builtinWidth"
    static let builtinHeight = "builtinHeight"
    static let builtinHiDPI = "builtinHiDPI"
}

let watchedAgents = ["claude", "codex"]

// MARK: - Power (pmset disablesleep)

enum Power {
    static let sudoersPath = "/etc/sudoers.d/keepworking"

    static func sleepDisabled() -> Bool {
        for line in Shell.output("/usr/bin/pmset", ["-g"]).split(separator: "\n")
        where line.contains("SleepDisabled") {
            return line.trimmingCharacters(in: .whitespaces).hasSuffix("1")
        }
        return false
    }

    /// True when the scoped sudoers rule lets us flip disablesleep silently.
    static func passwordlessAvailable() -> Bool {
        Shell.run("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "1"]) == 0
    }

    @discardableResult
    static func setSleepDisabled(_ on: Bool) -> Bool {
        let value = on ? "1" : "0"
        if Shell.run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", value]) == 0 {
            return true
        }
        return Shell.runPrivileged("pmset -a disablesleep \(value)")
    }

    /// Installs a sudoers rule scoped to exactly `pmset -a disablesleep 0|1`,
    /// validated with visudo before it takes effect. One admin prompt.
    @discardableResult
    static func installPasswordlessRule() -> Bool {
        let rule = "\(NSUserName()) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0"
        let command = "/bin/echo '\(rule)' > \(sudoersPath) && chmod 440 \(sudoersPath) && (visudo -cf \(sudoersPath) || (rm -f \(sudoersPath); exit 1))"
        return Shell.runPrivileged(command) && passwordlessAvailable()
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    enum Mode {
        case untilTurnedOff
        case timed(until: Date)
        case whileProcess(name: String)
        case whileAgents
    }

    private var statusItem: NSStatusItem!
    private let virtualDisplayID: UInt32 = 1
    private var mode: Mode?
    private var virtualDisplayActive = false
    private var caffeinate: Process?
    private var offTimer: Timer?
    private var tickTimer: Timer?
    private var watchMisses = 0
    private var lidWasClosed = false

    private var autoAgents: Bool { UserDefaults.standard.bool(forKey: DefaultsKey.autoAgents) }
    private var lidAutoOff: Bool { UserDefaults.standard.bool(forKey: DefaultsKey.lidAutoOff) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: [DefaultsKey.lidAutoOff: true])

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        lidWasClosed = Clamshell.isClosed()

        // Instant reaction to `--hook` invocations from agent lifecycle hooks.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(sessionsChanged),
            name: Sessions.notificationName,
            object: nil
        )

        // Slow path: agent presence polling, marker GC, lid transitions.
        tickTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.tick()
        }

        // Display topology changes (lid close/open, dock/undock) drive the
        // lazy virtual display: it exists only while no real display is online.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        rememberBuiltinPanel()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if mode != nil { deactivate() }
    }

    private func updateIcon() {
        let name = mode == nil ? "display" : "display.badge.checkmark"
        statusItem.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "KeepWorking")
            ?? NSImage(systemSymbolName: "display", accessibilityDescription: "KeepWorking")
    }

    // MARK: Lazy virtual display (only while no real display is online)

    private func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// Snapshot the built-in panel's current mode whenever it's visible, so
    /// the virtual display can clone it after the panel goes offline.
    private func rememberBuiltinPanel() {
        guard let builtin = onlineDisplays().first(where: { CGDisplayIsBuiltin($0) != 0 }),
              let displayMode = CGDisplayCopyDisplayMode(builtin) else { return }
        let defaults = UserDefaults.standard
        defaults.set(displayMode.width, forKey: DefaultsKey.builtinWidth)
        defaults.set(displayMode.height, forKey: DefaultsKey.builtinHeight)
        defaults.set(displayMode.pixelWidth > displayMode.width, forKey: DefaultsKey.builtinHiDPI)
    }

    private func builtinPanelSize() -> (width: Int, height: Int, hiDPI: Bool) {
        let defaults = UserDefaults.standard
        let width = defaults.integer(forKey: DefaultsKey.builtinWidth)
        let height = defaults.integer(forKey: DefaultsKey.builtinHeight)
        guard width > 0, height > 0 else { return (1920, 1080, true) }
        return (width, height, defaults.bool(forKey: DefaultsKey.builtinHiDPI))
    }

    @objc private func displaysChanged() {
        rememberBuiltinPanel()

        let realDisplays = onlineDisplays().filter {
            !(virtualDisplayActive && VirtualDisplayManager.shared.getDisplayID(for: virtualDisplayID) == $0)
        }

        if mode != nil && realDisplays.isEmpty && !virtualDisplayActive {
            // Headless (lid closed, no external): stand in for the built-in.
            let panel = builtinPanelSize()
            if VirtualDisplayManager.shared.createDisplay(
                id: virtualDisplayID,
                name: "KeepWorking Display",
                width: panel.width,
                height: panel.height,
                hiDPI: panel.hiDPI
            ) != nil {
                virtualDisplayActive = true
            } else {
                print("KeepWorking: virtual display creation failed while headless")
            }
        } else if !realDisplays.isEmpty && virtualDisplayActive {
            // A real display is back: the stand-in is no longer needed.
            destroyVirtualDisplay()
        }
    }

    private func destroyVirtualDisplay() {
        guard virtualDisplayActive else { return }
        VirtualDisplayManager.shared.destroyDisplay(id: virtualDisplayID)
        virtualDisplayActive = false
    }

    // MARK: Agent + lid watching

    private func agentsActive() -> Bool {
        if !Sessions.markers().isEmpty { return true }
        return watchedAgents.contains { !Shell.pids(of: $0).isEmpty }
    }

    @objc private func sessionsChanged() {
        DispatchQueue.main.async { [self] in
            guard autoAgents else { return }
            if agentsActive() {
                if mode == nil { activate(.whileAgents) }
            } else if case .whileAgents = mode {
                // SessionEnd is authoritative — no grace needed on the event path.
                deactivate()
            }
        }
    }

    private func tick() {
        Sessions.garbageCollect()

        // Agent presence (poll fallback for hookless agents like codex).
        if autoAgents {
            if agentsActive() {
                watchMisses = 0
                if mode == nil { activate(.whileAgents) }
            } else if case .whileAgents = mode {
                watchMisses += 1
                if watchMisses >= 2 { deactivate() }
            }
        }

        if case .whileProcess(let name) = mode {
            if Shell.pids(of: name).isEmpty {
                watchMisses += 1
                if watchMisses >= 2 { deactivate() }
            } else {
                watchMisses = 0
            }
        }

        // Backstop for missed screen-parameter notifications.
        displaysChanged()

        // Lid reopened: manual/timed sessions stand down. Agent-tied modes
        // stay up — the agent is still working regardless of the lid.
        let closed = Clamshell.isClosed()
        if lidWasClosed && !closed && lidAutoOff {
            switch mode {
            case .untilTurnedOff, .timed:
                deactivate()
            default:
                break
            }
        }
        lidWasClosed = closed
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: headerTitle(), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        if mode != nil {
            let off = NSMenuItem(title: "Turn Off — Let Mac Sleep Again", action: #selector(turnOff), keyEquivalent: "")
            off.target = self
            menu.addItem(off)
        } else {
            let keepUp = NSMenuItem(title: "Keep Mac Up When Lid Closed", action: nil, keyEquivalent: "")
            let submenu = NSMenu()

            let indefinite = NSMenuItem(title: "Until Turned Off", action: #selector(startIndefinite), keyEquivalent: "")
            indefinite.target = self
            submenu.addItem(indefinite)

            for hours in [1, 4, 8] {
                let item = NSMenuItem(title: "For \(hours) Hour\(hours > 1 ? "s" : "")", action: #selector(startTimed(_:)), keyEquivalent: "")
                item.target = self
                item.tag = hours
                submenu.addItem(item)
            }

            submenu.addItem(.separator())
            for (title, process) in [("While Codex Is Running", "codex"), ("While Claude Code Is Running", "claude")] {
                let item = NSMenuItem(title: title, action: #selector(startWhileProcess(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = process
                submenu.addItem(item)
            }

            keepUp.submenu = submenu
            menu.addItem(keepUp)

            // Stale disablesleep left behind by a crash or another tool.
            if Power.sleepDisabled() {
                let stale = NSMenuItem(title: "Sleep Is Disabled System-Wide — Re-enable", action: #selector(reenableSleep), keyEquivalent: "")
                stale.target = self
                menu.addItem(stale)
            }
        }

        menu.addItem(.separator())

        let auto = NSMenuItem(title: "Auto: Keep Up While Claude / Codex Run", action: #selector(toggleAutoAgents), keyEquivalent: "")
        auto.target = self
        auto.state = autoAgents ? .on : .off
        menu.addItem(auto)

        let lid = NSMenuItem(title: "Turn Off When Lid Reopens", action: #selector(toggleLidAutoOff), keyEquivalent: "")
        lid.target = self
        lid.state = lidAutoOff ? .on : .off
        menu.addItem(lid)

        menu.addItem(.separator())

        let panel = builtinPanelSize()
        let vdTitle = virtualDisplayActive
            ? "Virtual Display: \(panel.width) × \(panel.height)\(panel.hiDPI ? " HiDPI" : "") (cloning built-in)"
            : "Virtual Display: standby — appears if all displays go away"
        let vdStatus = NSMenuItem(title: vdTitle, action: nil, keyEquivalent: "")
        vdStatus.isEnabled = false
        menu.addItem(vdStatus)

        if !ClaudeHooks.installed() {
            let hooksItem = NSMenuItem(title: "Install Claude Code Hooks…", action: #selector(installClaudeHooks), keyEquivalent: "")
            hooksItem.target = self
            menu.addItem(hooksItem)
        }

        if !Power.passwordlessAvailable() {
            let install = NSMenuItem(title: "Allow Toggling Without Password…", action: #selector(installPasswordless), keyEquivalent: "")
            install.target = self
            menu.addItem(install)
        }

        let sharing = NSMenuItem(title: "Open Screen Sharing Settings…", action: #selector(openSharingSettings), keyEquivalent: "")
        sharing.target = self
        menu.addItem(sharing)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit KeepWorking", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func headerTitle() -> String {
        guard let mode else { return "KeepWorking — Off" }
        switch mode {
        case .untilTurnedOff:
            return "Keeping Mac up until turned off"
        case .timed(let until):
            let formatter = DateComponentsFormatter()
            formatter.allowedUnits = [.hour, .minute]
            formatter.unitsStyle = .abbreviated
            let remaining = formatter.string(from: Date(), to: until) ?? "?"
            return "Keeping Mac up — \(remaining) left"
        case .whileProcess(let name):
            return "Keeping Mac up while \(name) runs"
        case .whileAgents:
            let sessions = Sessions.markers().count
            return sessions > 0
                ? "Keeping Mac up — \(sessions) agent session\(sessions > 1 ? "s" : "")"
                : "Keeping Mac up while agents run"
        }
    }

    // MARK: Activation lifecycle

    @objc private func startIndefinite() {
        activate(.untilTurnedOff)
    }

    @objc private func startTimed(_ sender: NSMenuItem) {
        let seconds = TimeInterval(sender.tag * 3600)
        offerPasswordlessIfNeeded(reason: "The timer turns sleep back on unattended")
        activate(.timed(until: Date(timeIntervalSinceNow: seconds)))
    }

    @objc private func startWhileProcess(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        guard !Shell.pids(of: name).isEmpty else {
            alert("\(name) isn't running", "Start \(name) first, then choose this again.")
            return
        }
        offerPasswordlessIfNeeded(reason: "Sleep is turned back on unattended when \(name) exits")
        activate(.whileProcess(name: name))
    }

    private func activate(_ newMode: Mode) {
        guard mode == nil else { return }

        guard Power.setSleepDisabled(true) else { return } // user cancelled auth

        startCaffeinate(for: newMode)
        watchMisses = 0

        if case .timed(let until) = newMode {
            offTimer = Timer.scheduledTimer(withTimeInterval: until.timeIntervalSinceNow, repeats: false) { [weak self] _ in
                self?.deactivate()
            }
        }

        mode = newMode
        updateIcon()

        // Already headless (armed over VNC/SSH with the lid closed)? Then the
        // virtual display is needed right now, not at the next lid event.
        displaysChanged()
    }

    @objc private func turnOff() {
        // Manual off during auto mode also disables auto, or the next tick
        // would just re-arm while the agent is still running.
        if case .whileAgents = mode {
            UserDefaults.standard.set(false, forKey: DefaultsKey.autoAgents)
        }
        deactivate()
    }

    private func deactivate() {
        offTimer?.invalidate()
        offTimer = nil

        caffeinate?.terminate()
        caffeinate = nil

        destroyVirtualDisplay()
        Power.setSleepDisabled(false)

        mode = nil
        updateIcon()
    }

    private func startCaffeinate(for mode: Mode) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        // -d keeps the display awake too: computer-use agents capture black
        // frames (and VNC shows a curtain) once the display sleeps.
        switch mode {
        case .untilTurnedOff, .whileAgents:
            process.arguments = ["-dis"]
        case .timed(let until):
            process.arguments = ["-dis", "-t", String(Int(until.timeIntervalSinceNow))]
        case .whileProcess(let name):
            if let pid = Shell.pids(of: name).first {
                process.arguments = ["-dis", "-w", String(pid)]
            } else {
                process.arguments = ["-dis"]
            }
        }
        do {
            try process.run()
            caffeinate = process
        } catch {
            caffeinate = nil
        }
    }

    // MARK: Small actions

    @objc private func toggleAutoAgents() {
        let enabling = !autoAgents
        UserDefaults.standard.set(enabling, forKey: DefaultsKey.autoAgents)
        if enabling {
            offerPasswordlessIfNeeded(reason: "Auto mode arms and disarms unattended whenever agent sessions start and end")
            sessionsChanged()
        } else if case .whileAgents = mode {
            deactivate()
        }
    }

    @objc private func toggleLidAutoOff() {
        UserDefaults.standard.set(!lidAutoOff, forKey: DefaultsKey.lidAutoOff)
    }

    @objc private func reenableSleep() {
        Power.setSleepDisabled(false)
    }

    @objc private func installClaudeHooks() {
        if ClaudeHooks.install() {
            alert("Claude Code hooks installed", "New claude sessions will arm KeepWorking automatically when Auto mode is on. Existing sessions pick this up on restart.")
        } else {
            alert("Couldn't install hooks", "Failed to update \(ClaudeHooks.settingsURL.path).")
        }
    }

    @objc private func installPasswordless() {
        if !Power.installPasswordlessRule() {
            alert("Couldn't install sudoers rule", "The rule in \(Power.sudoersPath) failed to install or validate.")
        }
    }

    private func offerPasswordlessIfNeeded(reason: String) {
        guard !Power.passwordlessAvailable() else { return }
        let alert = NSAlert()
        alert.messageText = "Allow toggling sleep without a password?"
        alert.informativeText = "\(reason) — without this, macOS shows a password prompt that nobody may be there to answer. Installs a sudoers rule scoped to exactly 'pmset -a disablesleep 0/1'."
        alert.addButton(withTitle: "Install (asks once)")
        alert.addButton(withTitle: "Skip")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            installPasswordless()
        }
    }

    @objc private func openSharingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func alert(_ message: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
