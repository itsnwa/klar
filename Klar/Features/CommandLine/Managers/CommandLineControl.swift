import AppKit

/// What Klar keeps for the `klar` command between its runs, which each
/// connect anew: short names for tabs, each session's tabs, and which tabs
/// programs are controlling.
///
/// - Tabs go by handles, `t1`, `t2`…, given as the command first sees them
///   and kept for the launch: browser tabs (a window's pages) and saved
///   tabs open in no window.
/// - A session (`--session`, `KLAR_SESSION`, else the agent's own session,
///   else "default") remembers the tabs it opened and its current tab, which
///   page commands act on when no tab is named.
/// - A tab a page command acts on is controlled by that program: its pane
///   says so with Stop (`BrowserTab.controllingCommandLine`), and its web
///   view stays in its window in the background, so clicks, keys and
///   screenshots work there. Control ends a minute after the last command,
///   on Stop, or when the tab closes.
@MainActor
final class CommandLineControl {
    static let shared = CommandLineControl()

    /// How long a tab stays controlled after a program's last command in it
    static let controlTimeout: TimeInterval = 60

    private init() {}

    // MARK: - Handles

    private var handleNumbers: [UUID: Int] = [:]
    private var handleIDs: [Int: UUID] = [:]
    private var nextHandle = 1

    func handle(for id: UUID) -> String {
        if let number = handleNumbers[id] { return "t\(number)" }
        let number = nextHandle
        nextHandle += 1
        handleNumbers[id] = number
        handleIDs[number] = id
        return "t\(number)"
    }

    /// The ID a handle (`t3`, `3`) or ID (a whole UUID, or the start of one
    /// of a tab handed out) names.
    func id(named name: String) -> UUID? {
        let trimmed = name.trimmingCharacters(in: .whitespaces).lowercased()
        let digits = trimmed.hasPrefix("t") ? String(trimmed.dropFirst()) : trimmed
        if let number = Int(digits), let id = handleIDs[number] { return id }
        if let id = UUID(uuidString: trimmed) { return id }
        guard trimmed.count >= 6 else { return nil }
        let matches = handleNumbers.keys.filter { $0.uuidString.lowercased().hasPrefix(trimmed) }
        return matches.count == 1 ? matches.first : nil
    }

    // MARK: - Sessions

    final class Session {
        let name: String
        /// What page commands act on without `--tab`
        var currentTabID: UUID?
        /// The tabs it opened, which `close` closes without asking
        var openedTabIDs: Set<UUID> = []
        /// Its last snapshot of each tab, for `snapshot --diff`
        var lastSnapshots: [UUID: CommandLineSnapshotRecord] = [:]
        /// Tabs the person pressed Stop in since this session last acted
        /// there: its next command there is refused, once, so it knows
        var stoppedTabIDs: Set<UUID> = []
        /// A command counter, for "since your snapshot 2 commands ago"
        var commandCount = 0

        init(name: String) {
            self.name = name
        }
    }

    private var sessions: [String: Session] = [:]

    func session(named name: String) -> Session {
        if let session = sessions[name] { return session }
        let session = Session(name: name)
        sessions[name] = session
        return session
    }

    // MARK: - Control

    private struct Control {
        var clientName: String
        var lastCommandAt: Date
        var sessions: Set<String>
    }

    private var controls: [UUID: Control] = [:]
    private var releaseTimer: Timer?

    /// The program running `session`'s command is about to act in `tab`:
    /// refused once if the person stopped it there, else the tab shows it's
    /// controlled from now until a minute after the last command.
    func takeControl(of tab: BrowserTab, client: CommandLineClient, session: Session) throws {
        if session.stoppedTabIDs.remove(tab.id) != nil {
            throw CommandLineError(
                "stopped", "The person pressed Stop in \(handle(for: tab.id)): they took the tab back.",
                remedy: "Ask them before acting in it again; the next command there is allowed.")
        }
        var control = controls[tab.id] ?? Control(clientName: client.name, lastCommandAt: Date(), sessions: [])
        control.clientName = client.name
        control.lastCommandAt = Date()
        control.sessions.insert(session.name)
        controls[tab.id] = control
        if tab.controllingCommandLine != client.name {
            tab.controllingCommandLine = client.name
        }
        scheduleRelease()
    }

    /// A command in the tab has finished: the minute starts again
    func commandFinished(in tabID: UUID) {
        controls[tabID]?.lastCommandAt = Date()
    }

    func isControlled(_ tabID: UUID) -> Bool {
        controls[tabID] != nil
    }

    /// Stop on the tab's bar: every program lets go of it, and each
    /// session that was acting there is told on its next command there
    func stop(_ tabID: UUID) {
        guard let control = controls[tabID] else { return }
        for name in control.sessions {
            sessions[name]?.stoppedTabIDs.insert(tabID)
        }
        release(tabID)
    }

    func release(_ tabID: UUID) {
        controls.removeValue(forKey: tabID)
        if let tab = BrowserWindowSession.allTabs.first(where: { $0.id == tabID }), tab.controllingCommandLine != nil {
            tab.controllingCommandLine = nil
        }
        if controls.isEmpty {
            releaseTimer?.invalidate()
            releaseTimer = nil
        }
    }

    /// The setting went off: no program controls anything now
    func releaseAll() {
        for tabID in Array(controls.keys) { release(tabID) }
    }

    private func scheduleRelease() {
        guard releaseTimer == nil else { return }
        releaseTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated {
                CommandLineControl.shared.releaseIdleTabs()
            }
        }
    }

    private func releaseIdleTabs() {
        let now = Date()
        let open = Set(BrowserWindowSession.allTabs.map(\.id))
        for (tabID, control) in controls
        where !open.contains(tabID) || now.timeIntervalSince(control.lastCommandAt) > Self.controlTimeout {
            release(tabID)
        }
    }
}

/// A session's last snapshot of a tab: its lines, and when it was taken
struct CommandLineSnapshotRecord {
    let lines: [String]
    let url: String
    let title: String
    /// Only the controls (`snapshot -i`)
    let interactive: Bool
    let command: Int
}
