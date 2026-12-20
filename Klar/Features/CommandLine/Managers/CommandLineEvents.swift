import AppKit

/// What happens in Klar, for `klar events` and hooks (`CommandLineHooks`):
/// tabs opened, closed, navigated and loaded, downloads ending, dialogs in
/// controlled tabs, control taken and ended, and the Command Line setting
/// turning off. The last 1,000, numbered, kept only while the setting is on
/// and Klar listens for the command; never a private tab's, and only web
/// addresses (http, https).
///
/// A regular tab is every window's, each with a page of its own: one new
/// tab is one `tab.opened` (the page made in another window for it isn't
/// reported), and one closed is one `tab.closed`, the page it was closed in.
@MainActor
final class CommandLineEvents {
    static let shared = CommandLineEvents()

    static let capacity = 1_000

    private init() {}

    struct Event {
        let id: Int
        let type: String
        let time: Date
        let fields: [String: Any]

        var data: [String: Any] {
            var data = fields
            data["id"] = id
            data["type"] = type
            data["time"] = Self.timeFormatter.string(from: time)
            return data
        }

        /// One line of JSON, as `klar events` prints it and hooks read it
        var line: String {
            JSONSafe.compact(data)
        }

        private static let timeFormatter: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
    }

    private(set) var events: [Event] = []
    /// The newest event's number: what's after it is new
    private(set) var lastID = 0
    /// Open tabs reported closed, a moment ago: their pages in other
    /// windows close after the one closed by hand
    private var closedOpenTabs: [UUID: Date] = [:]

    var isRecording: Bool {
        TOMLSettingsManager.shared.commandLine && CommandLineServer.shared.isListening
    }

    /// The events after `since` (all of those kept without it) of the types
    /// and matching what's given
    func events(after since: Int?, types: [String], matches: [String]) -> [Event] {
        events.filter { event in
            (since.map { event.id > $0 } ?? true)
                && CommandLineEventFilter.typeMatches(event.type, patterns: types)
                && CommandLineEventFilter.fieldsMatch(event.data, matches: matches)
        }
    }

    private func record(_ type: String, _ fields: [String: Any], always: Bool = false) {
        guard always || isRecording else { return }
        lastID += 1
        let event = Event(id: lastID, type: type, time: Date(), fields: fields)
        events.append(event)
        if events.count > Self.capacity {
            events.removeFirst(events.count - Self.capacity)
        }
        CommandLineHooks.shared.eventDidHappen(event)
    }

    // MARK: - Tabs

    /// A tab's handle and page, the address only when it's on the web
    private func tabFields(of tab: BrowserTab, url: String? = nil, title: String? = nil) -> [String: Any] {
        var fields: [String: Any] = ["tab": CommandLineControl.shared.handle(for: tab.id)]
        let url = url ?? tab.url
        if CommandLineMethods.isWebPage(url), url != "about:blank" {
            fields["url"] = url
            let title = title ?? tab.title
            if !title.isEmpty { fields["title"] = title }
        }
        if let client = tab.controllingCommandLine {
            fields["controlledBy"] = client
        }
        return fields
    }

    /// A new tab in a window (a link's, a script's, the palette's, Undo
    /// Close Tab's), or a saved tab's page opening in one
    func tabOpened(_ tab: BrowserTab, saved: Bool = false) {
        guard isRecording, !tab.isPrivate else { return }
        var fields = tabFields(of: tab)
        fields["saved"] = saved
        if let parentID = tab.parentTabId,
           let parent = BrowserWindowSession.allTabs.first(where: { $0.id == parentID }), !parent.isPrivate {
            fields["openedBy"] = CommandLineControl.shared.handle(for: parentID)
        }
        record("tab.opened", fields)
    }

    /// A tab closes (by hand, by the rules that close tabs, on another Mac),
    /// or a saved tab's page does (`saved`: the saved tab stays, unloaded)
    func tabClosed(_ tab: BrowserTab, saved: Bool = false) {
        guard isRecording, !tab.isPrivate else { return }
        if let openTabID = tab.openTabID {
            let now = Date()
            closedOpenTabs = closedOpenTabs.filter { now.timeIntervalSince($0.value) < 5 }
            guard closedOpenTabs[openTabID] == nil else { return }
            closedOpenTabs[openTabID] = now
        }
        var fields = tabFields(of: tab)
        fields["saved"] = saved
        record("tab.closed", fields)
    }

    /// An open tab was saved or pinned: its pages closing in other windows
    /// aren't a tab closed
    func openTabWasSaved(_ openTabID: UUID) {
        guard isRecording else { return }
        closedOpenTabs[openTabID] = Date()
    }

    /// The tab's page committed a new document
    func tabNavigated(_ tab: BrowserTab, url: String) {
        guard isRecording, !tab.isPrivate, Self.isReported(url) else { return }
        record("tab.navigated", tabFields(of: tab, url: url))
    }

    func tabLoaded(_ tab: BrowserTab, url: String, title: String?) {
        guard isRecording, !tab.isPrivate, Self.isReported(url) else { return }
        record("tab.loaded", tabFields(of: tab, url: url, title: title))
    }

    func tabFailed(_ tab: BrowserTab, url: String, error: Error) {
        guard isRecording, !tab.isPrivate, Self.isReported(url) else { return }
        var fields = tabFields(of: tab, url: url)
        fields["error"] = error.localizedDescription
        record("tab.failed", fields)
    }

    private static func isReported(_ url: String) -> Bool {
        CommandLineMethods.isWebPage(url) && url != "about:blank"
    }

    // MARK: - Downloads

    /// A download completed, failed or was cancelled
    func downloadEnded(_ item: DownloadItem) {
        guard isRecording, !item.isPrivate else { return }
        var fields: [String: Any] = [
            "download": String(item.id.uuidString.prefix(8)).lowercased(),
            "filename": item.filename,
        ]
        if ["http", "https"].contains(item.url.scheme?.lowercased() ?? "") {
            fields["url"] = item.url.absoluteString
        }
        let size = item.fileSize > 0 ? item.fileSize : item.downloadedBytes
        if size > 0 { fields["size"] = size }
        switch item.state {
        case .completed:
            if let path = item.destinationURL?.path { fields["path"] = path }
            record("download.finished", fields)
        case .failed, .cancelled:
            fields["state"] = item.state == .failed ? "failed" : "cancelled"
            if let error = item.error { fields["error"] = error.localizedDescription }
            record("download.failed", fields)
        case .downloading, .paused:
            break
        }
    }

    // MARK: - The command's own

    /// A page in a controlled tab asks for a dialog, which waits for the program
    func dialogOpened(_ dialog: CommandLineDialogs.Dialog) {
        guard isRecording else { return }
        record("dialog.opened", dialogFields(dialog))
    }

    /// `how`: "accepted", "dismissed: stayed on the page"…
    func dialogAnswered(_ dialog: CommandLineDialogs.Dialog, how: String) {
        guard isRecording else { return }
        var fields = dialogFields(dialog)
        fields["answer"] = how
        record("dialog.answered", fields)
    }

    private func dialogFields(_ dialog: CommandLineDialogs.Dialog) -> [String: Any] {
        var fields: [String: Any] = ["tab": CommandLineControl.shared.handle(for: dialog.tabID), "kind": dialog.kind.rawValue]
        if !dialog.message.isEmpty { fields["message"] = dialog.message }
        if let origin = dialog.origin { fields["origin"] = origin }
        return fields
    }

    enum ControlEnd: String {
        /// The person pressed Stop
        case stopped
        /// A minute without a command
        case idle
        /// The tab closed
        case closed
        /// The Command Line setting went off
        case off
    }

    func controlStarted(_ tab: BrowserTab, client: String, session: String) {
        guard isRecording, !tab.isPrivate else { return }
        var fields = tabFields(of: tab)
        fields["client"] = client
        fields["session"] = session
        record("control.started", fields)
    }

    func controlEnded(_ tabID: UUID, client: String, reason: ControlEnd) {
        guard isRecording || reason == .off else { return }
        record("control.ended", ["tab": CommandLineControl.shared.handle(for: tabID), "client": client, "reason": reason.rawValue],
               always: reason == .off)
    }

    /// The Command Line setting turned off: the last event until it's on
    /// again, which hooks for it still get
    func commandLineTurnedOff() {
        record("commandLine.off", [:], always: true)
    }
}

/// Which events a filter takes: by type (`tab.loaded`, `tab.*`, `tab`) and
/// by what's in them (`url=*github.com*`, `tab=t3`, or a bare pattern for
/// the address). Shared by `klar events` and hooks, and by the command,
/// which checks a hook's event types before asking Klar.
nonisolated enum CommandLineEventFilter {
    /// Every type there is, for help and for checking a filter
    static let types: [(name: String, summary: String)] = [
        ("tab.opened", "a new tab, or a saved tab's page opening (tab, url, title, saved, openedBy)"),
        ("tab.closed", "a tab closed, or a saved tab unloaded (tab, url, title, saved)"),
        ("tab.navigated", "a page committed a new document (tab, url)"),
        ("tab.loaded", "a page finished loading (tab, url, title)"),
        ("tab.failed", "a page couldn't load (tab, url, error)"),
        ("download.finished", "a download completed (download, filename, path, url, size)"),
        ("download.failed", "a download failed or was cancelled (download, filename, url, state, error)"),
        ("dialog.opened", "a page in a controlled tab asked for a dialog (tab, kind, message, origin)"),
        ("dialog.answered", "a controlled tab's dialog was answered (tab, kind, answer)"),
        ("control.started", "a program began controlling a tab (tab, client, session)"),
        ("control.ended", "control of a tab ended (tab, client, reason: stopped, idle, closed, off)"),
        ("commandLine.off", "Settings › General › Command Line turned off: the last event"),
    ]

    /// Patterns, each possibly several separated by commas: none takes any
    static func typeMatches(_ type: String, patterns: [String]) -> Bool {
        let patterns = split(patterns)
        return patterns.isEmpty || patterns.contains { typeMatches(type, pattern: $0) }
    }

    static func typeMatches(_ type: String, pattern: String) -> Bool {
        let pattern = pattern.lowercased()
        let type = type.lowercased()
        if pattern == "*" || pattern == type { return true }
        if !pattern.contains("."), !pattern.contains("*") { return type.hasPrefix(pattern + ".") }
        return glob(pattern, type)
    }

    /// The patterns that take no type there is: a misspelling
    static func unknownTypes(in patterns: [String]) -> [String] {
        split(patterns).filter { pattern in !types.contains { typeMatches($0.name, pattern: pattern) } }
    }

    static func split(_ patterns: [String]) -> [String] {
        patterns.flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Whether every match holds: `field=pattern` for a field, a bare
    /// pattern for the address. A pattern with * or ? is a glob over the
    /// whole value, else a part of it; case doesn't matter.
    static func fieldsMatch(_ data: [String: Any], matches: [String]) -> Bool {
        matches.allSatisfy { match in
            let field: String
            let pattern: String
            if let equals = match.firstIndex(of: "="), match[..<equals].allSatisfy({ $0.isLetter || $0.isNumber }),
               equals != match.startIndex {
                field = String(match[..<equals])
                pattern = String(match[match.index(after: equals)...])
            } else {
                field = "url"
                pattern = match
            }
            guard let value = data[field], !(value is NSNull) else { return false }
            let text = (value as? String) ?? JSONSafe.compact(value)
            return valueMatches(text, pattern: pattern)
        }
    }

    static func valueMatches(_ value: String, pattern: String) -> Bool {
        if pattern.contains("*") || pattern.contains("?") {
            return glob(pattern.lowercased(), value.lowercased())
        }
        return value.range(of: pattern, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private static func glob(_ pattern: String, _ text: String) -> Bool {
        fnmatch(pattern, text, 0) == 0
    }
}
