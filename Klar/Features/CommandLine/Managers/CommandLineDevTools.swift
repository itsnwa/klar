import Foundation

/// `klar cdp`: the Chrome DevTools Protocol of `DevToolsProtocol`, for the
/// command. Each command line session has a DevTools session of its own in
/// each tab, made by its first `cdp.send` there, as owner `cli-<session>`
/// with the tab's handle number as target, so its frame and target ID is
/// that number in 32-digit hex. It keeps what it was given (domains
/// enabled, isolated worlds, bindings, scripts for new documents) for as
/// long as a program controls the tab (`CommandLineControl`: a minute after
/// the last command, Stop, or the tab closing), and ends with that.
///
/// Its events are kept, the last 1,000, numbered in one sequence for every
/// session, for `cdp.events` and `klar cdp --follow`. Screencasts aren't
/// offered (`klar screenshot` takes pictures), so a frame never fills it.
@MainActor
final class CommandLineDevTools: DevToolsClient {
    static let shared = CommandLineDevTools()

    static let keptEvents = 1_000

    struct Event {
        let number: Int
        let time: Date
        let method: String
        let params: [String: Any]
    }

    /// A session's events in a tab, kept past the DevTools session they
    /// came from until control of the tab ends
    private final class Record {
        let sessionName: String
        let tabID: UUID
        var devTools: DevToolsProtocol.Session?
        var events: [Event] = []

        init(sessionName: String, tabID: UUID) {
            self.sessionName = sessionName
            self.tabID = tabID
        }
    }

    private var records: [String: Record] = [:]
    /// Numbers every session's events, so a cursor (`since`) is one number
    private(set) var lastNumber = 0

    private init() {}

    private static func key(_ sessionName: String, _ tabID: UUID) -> String {
        sessionName + "\n" + tabID.uuidString
    }

    /// A command line session's name as an owner: it names content worlds
    /// and a script message handler
    private static func owner(of sessionName: String) -> String {
        "cli-" + String(sessionName.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "-"
        })
    }

    /// Runs a command in the tab, in the session's DevTools session there,
    /// attaching first if it has none
    func send(_ method: String, params: [String: Any], in tab: BrowserTab,
              session: CommandLineControl.Session) async throws -> Any? {
        guard !Self.refused.contains(method) else {
            throw CommandLineError("unsupported", "\(method) isn't offered to the command.",
                                   remedy: "`klar screenshot` takes a picture of the page.")
        }
        let record = record(session.name, tab.id)
        let devTools = try record.devTools ?? attach(record, to: tab)
        do {
            return try await DevToolsProtocol.shared.send(method, params: params, in: devTools)
        } catch let failure as DevToolsProtocol.Failure {
            throw CommandLineError("cdp_error", failure.message,
                                   remedy: "`klar help cdp` lists the commands Klar answers.")
        }
    }

    /// Whether any command line session has a DevTools session in the tab,
    /// whose scripts for new documents go into its next page too
    func isAttached(to tabID: UUID) -> Bool {
        records.values.contains { $0.tabID == tabID && $0.devTools != nil }
    }

    /// The session's events in the tab after `since`
    func events(sessionName: String, tabID: UUID, since: Int?) -> (events: [Event], attached: Bool) {
        guard let record = records[Self.key(sessionName, tabID)] else { return ([], false) }
        let events = since.map { since in record.events.filter { $0.number > since } } ?? record.events
        return (events, record.devTools != nil)
    }

    func clearEvents(sessionName: String, tabID: UUID) {
        records[Self.key(sessionName, tabID)]?.events = []
    }

    /// Control of the tab has ended: every session's DevTools session in it
    /// ends, and its events are let go
    func release(_ tabID: UUID) {
        for (key, record) in records where record.tabID == tabID {
            if let devTools = record.devTools { DevToolsProtocol.shared.detach(devTools) }
            records.removeValue(forKey: key)
        }
    }

    private func record(_ sessionName: String, _ tabID: UUID) -> Record {
        let key = Self.key(sessionName, tabID)
        if let record = records[key] { return record }
        let record = Record(sessionName: sessionName, tabID: tabID)
        records[key] = record
        return record
    }

    private func attach(_ record: Record, to tab: BrowserTab) throws -> DevToolsProtocol.Session {
        let handle = CommandLineControl.shared.handle(for: tab.id)
        let number = Int(handle.dropFirst()) ?? 0
        do {
            let devTools = try DevToolsProtocol.shared.attach(owner: Self.owner(of: record.sessionName),
                                                              targetNumber: number, tab: tab, client: self)
            record.devTools = devTools
            return devTools
        } catch let failure as DevToolsProtocol.Failure {
            throw CommandLineError("cdp_error", failure.message)
        }
    }

    private static let refused: Set<String> = ["Page.startScreencast", "Page.stopScreencast", "Page.screencastFrameAck"]

    // MARK: - DevToolsClient

    func devToolsSession(_ session: DevToolsProtocol.Session, emitted method: String, params: [String: Any]) {
        guard let record = records.values.first(where: { $0.devTools === session }) else { return }
        append(Event(number: 0, time: Date(), method: method, params: params), to: record)
    }

    func devToolsSession(_ session: DevToolsProtocol.Session, endedWith reason: String) {
        guard let record = records.values.first(where: { $0.devTools === session }) else { return }
        record.devTools = nil
        // As Chrome tells a client whose target has gone; the next command
        // attaches again
        append(Event(number: 0, time: Date(), method: "Inspector.detached", params: ["reason": reason]), to: record)
    }

    private func append(_ event: Event, to record: Record) {
        lastNumber += 1
        record.events.append(Event(number: lastNumber, time: event.time, method: event.method, params: event.params))
        if record.events.count > Self.keptEvents {
            record.events.removeFirst(record.events.count - Self.keptEvents)
        }
    }
}
