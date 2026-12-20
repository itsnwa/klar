import AppKit

/// Everything the `klar` command can ask Klar, by name: each method says
/// what it does, whether it changes anything, and answers a request on the
/// main actor. The command's subcommands are these methods with friendlier
/// arguments; `klar call METHOD` asks for one directly, and `klar methods`
/// lists them. Klar's own (windows, tabs, spaces, history) are in
/// `CommandLineMethods+Klar`, a page's in `CommandLineMethods+Page`, and
/// what happens around a page (dialogs, files, downloads, console, network)
/// in `CommandLineMethods+Activity`, what sites keep (cookies, storage,
/// saved sign-ins) in `CommandLineMethods+Storage`, the DevTools
/// protocol in `CommandLineMethods+DevTools`, events and hooks in
/// `CommandLineMethods+Events`, signing in with saved accounts in
/// `CommandLineMethods+SignIn`, and settings in
/// `CommandLineMethods+Settings`.
@MainActor
final class CommandLineMethods {
    static let shared = CommandLineMethods()

    /// What a method gets: its parameters, the program asking and its session
    struct Request {
        let params: [String: Any]
        let client: CommandLineClient
        let session: CommandLineControl.Session

        func string(_ key: String) -> String? {
            switch params[key] {
            case let value as String: value
            case let value as NSNumber: value.stringValue
            default: nil
            }
        }

        func int(_ key: String) -> Int? {
            switch params[key] {
            case let value as Int: value
            case let value as Double: Int(value)
            case let value as String: Int(value)
            default: nil
            }
        }

        func double(_ key: String) -> Double? {
            switch params[key] {
            case let value as Double: value
            case let value as Int: Double(value)
            case let value as String: Double(value)
            default: nil
            }
        }

        func bool(_ key: String) -> Bool {
            switch params[key] {
            case let value as Bool: value
            case let value as String: ["true", "1", "yes"].contains(value.lowercased())
            case let value as Int: value != 0
            default: false
            }
        }

        func strings(_ key: String) -> [String] {
            switch params[key] {
            case let value as [Any]: value.compactMap { ($0 as? String) ?? ($0 as? NSNumber)?.stringValue }
            case let value as String: [value]
            default: []
            }
        }

        func require(_ key: String, _ what: String) throws -> String {
            guard let value = string(key), !value.isEmpty else {
                throw CommandLineError.usage("Missing \(what).")
            }
            return value
        }
    }

    /// A method's answer: `data` for programs (`--json`), `text` for people
    /// and agents, `untrusted` when the text comes from a page
    struct Answer {
        var data: Any
        var text: String
        var untrusted = false

        init(_ data: Any = NSNull(), text: String, untrusted: Bool = false) {
            self.data = data
            self.text = text
            self.untrusted = untrusted
        }
    }

    struct Method {
        /// What it is and takes (`CommandLineCatalog`)
        let spec: CommandLineMethodSpec
        let run: @MainActor (Request) async throws -> Answer

        var name: String { spec.name }
    }

    private(set) var methods: [String: Method] = [:]

    private init() {
        registerKlarMethods()
        registerPageMethods()
        registerActivityMethods()
        registerStorageMethods()
        registerDevToolsMethods()
        registerFlowMethods()
        registerUserscriptMethods()
        registerEventMethods()
        registerSignInMethods()
        registerSettingsMethods()
        register("methods") { [unowned self] request in
            self.listMethods(request)
        }
        #if DEBUG
        for spec in CommandLineCatalog.all where methods[spec.name] == nil {
            assertionFailure("\(spec.name) is in CommandLineCatalog but has no method")
        }
        #endif
    }

    /// Registers what a method does, under its name in `CommandLineCatalog`
    /// (which says what it is and takes)
    func register(_ name: String, _ run: @escaping @MainActor (Request) async throws -> Answer) {
        guard let spec = CommandLineCatalog.method(named: name) else {
            assertionFailure("\(name) isn't in CommandLineCatalog")
            return
        }
        methods[name] = Method(spec: spec, run: run)
    }

    /// `methods`: each method with what it does; an exact name with its
    /// parameters too
    private func listMethods(_ request: Request) -> Answer {
        let prefix = request.string("name") ?? ""
        if let method = methods[prefix] {
            let spec = method.spec
            let effect = switch spec.effect {
            case .reads: "Only reads."
            case .changes: "Changes things."
            case .destructive: "Acts on pages or closes things."
            }
            var lines = ["\(spec.name)  \(spec.title)", "", spec.toolDescription, effect, ""]
            lines += spec.params.isEmpty ? ["Takes no parameters."] : ["Parameters:"] + spec.params.map { "  " + $0.line }
            return Answer(methodData(spec), text: lines.joined(separator: "\n"))
        }
        let listed = methods.keys.filter { $0.hasPrefix(prefix) }.sorted().compactMap { methods[$0]?.spec }
        let width = listed.map(\.name.count).max() ?? 0
        return Answer(listed.map(methodData),
                      text: listed.map {
                          $0.name.padding(toLength: width, withPad: " ", startingAt: 0)
                              + "  " + ($0.changes ? "changes" : "reads  ") + "  " + $0.summary
                      }.joined(separator: "\n"))
    }

    private func methodData(_ spec: CommandLineMethodSpec) -> [String: Any] {
        ["name": spec.name, "title": spec.title, "summary": spec.summary, "description": spec.toolDescription,
         "changes": spec.changes, "destructive": spec.effect == .destructive, "params": spec.inputSchema]
    }

    // MARK: - Requests

    /// Answers one message from a connection
    func handle(_ message: [String: Any], client: CommandLineClient) async -> [String: Any] {
        var answer: [String: Any] = [:]
        if let id = message["id"] { answer["id"] = id }
        // As the setting turns off, the socket stays a moment for
        // `events --follow` to get that last event
        let isFollowingEvents = message["method"] as? String == "events.list" && CommandLineServer.shared.isListening
        guard TOMLSettingsManager.shared.commandLine || isFollowingEvents else {
            answer["error"] = CommandLineError(
                "disabled", "Klar doesn't take commands from programs right now.",
                remedy: "Turn on Settings › General › Command Line in Klar.").json
            return answer
        }
        guard let name = message["method"] as? String, let method = methods[name] else {
            answer["error"] = CommandLineError(
                "unknown_method", "Klar has no method \(message["method"].map { "“\($0)”" } ?? "named").",
                remedy: "`klar methods` lists them.").json
            return answer
        }
        let sessionName = (message["session"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(120)) } ?? "default"
        let session = CommandLineControl.shared.session(named: sessionName)
        session.commandCount += 1
        do {
            let params = try method.spec.checked(message["params"] as? [String: Any] ?? [:])
            let request = Request(params: params, client: client, session: session)
            let result = try await method.run(request)
            var payload: [String: Any] = ["data": JSONSafe.value(result.data), "text": result.text]
            if result.untrusted { payload["untrusted"] = true }
            answer["result"] = payload
        } catch let error as CommandLineError {
            answer["error"] = error.json
        } catch {
            answer["error"] = CommandLineError("failed", error.localizedDescription).json
        }
        return answer
    }

    // MARK: - Tabs

    /// The window commands act on: the browser window in front
    var frontSession: BrowserWindowSession {
        BrowserWindowSession.current
    }

    /// A browser tab by handle or ID, in any window
    func browserTab(named name: String) throws -> BrowserTab {
        let control = CommandLineControl.shared
        if name.lowercased() == "active" {
            guard let tab = frontSession.tabManager.activeTab, !tab.isEmpty else {
                throw CommandLineError("no_tab", "The window in front shows no page.")
            }
            return tab
        }
        guard let id = control.id(named: name) else {
            throw CommandLineError("unknown_tab", "There's no tab \(name).",
                                   remedy: "`klar tabs` lists them with their handles (t1, t2…).")
        }
        if let tab = BrowserWindowSession.allTabs.first(where: { $0.id == id }) {
            return tab
        }
        if SidebarStore.shared.structure.tabs[id] != nil {
            // A saved tab: its page in the window in front, else in another
            let front = frontSession
            if let pageID = front.sidebarManager.sidebarToBrowserTabMapping[id],
               let page = front.tabManager.tabs.first(where: { $0.id == pageID }) {
                return page
            }
            if let page = SpaceManager.shared.browserTabs(inSavedItem: id).first?.browserTab {
                return page
            }
            throw CommandLineError("not_loaded", "\(name) is a saved tab that isn't open in any window.",
                                   remedy: "`klar tab show \(name)` opens it.")
        }
        throw CommandLineError("unknown_tab", "\(name) has closed.", remedy: "`klar tabs` lists the open ones.")
    }

    /// The tab a page command acts on: `--tab`, else the session's current
    /// tab, else, for a command that only reads, the tab in front. Never a
    /// private or locked tab, nor a page that isn't on the web.
    func pageTab(_ request: Request, reading: Bool) throws -> BrowserTab {
        let tab: BrowserTab
        if let name = request.string("tab"), !name.isEmpty {
            tab = try browserTab(named: name)
        } else if let id = request.session.currentTabID,
                  let current = BrowserWindowSession.allTabs.first(where: { $0.id == id }) {
            tab = current
        } else if reading, let active = frontSession.tabManager.activeTab, !active.isEmpty {
            tab = active
        } else {
            throw CommandLineError(
                "no_tab", request.session.currentTabID == nil
                    ? "This session has no tab to act in." : "This session's tab has closed.",
                remedy: "Open one with `klar open <url>`, name one with --tab (see `klar tabs`), "
                    + "or take the tab in front with `klar tab active`.")
        }
        try checkReachable(tab)
        return tab
    }

    func checkReachable(_ tab: BrowserTab) throws {
        guard !tab.isPrivate else {
            throw CommandLineError("private_tab", "Programs can't reach private tabs.")
        }
        guard Self.isWebPage(tab.url) || tab.url.isEmpty else {
            throw CommandLineError("not_web_page", "\(CommandLineControl.shared.handle(for: tab.id)) shows \(tab.url), which programs can't reach.",
                                   remedy: "Navigate it to a web page first, or use another tab.")
        }
    }

    static func isWebPage(_ address: String) -> Bool {
        guard let scheme = URL(string: address)?.scheme?.lowercased() else { return false }
        return ["http", "https"].contains(scheme) || address == "about:blank"
    }

    /// One line about a tab: its handle, title and address
    func line(for tab: BrowserTab, marker: String = " ") -> String {
        let handle = CommandLineControl.shared.handle(for: tab.id)
        let title = tab.title.isEmpty ? "Untitled" : tab.title
        return "\(marker)\(handle.padding(toLength: 4, withPad: " ", startingAt: 0)) \(Self.clip(title, 60))  \(Self.clip(tab.url, 100))"
    }

    static func clip(_ text: String, _ length: Int) -> String {
        let single = text.replacingOccurrences(of: "\n", with: " ")
        return single.count > length ? String(single.prefix(length - 1)) + "…" : single
    }
}

/// Values made safe for JSON: what Foundation can write, with anything else
/// (dates, URLs, UUIDs, NaN) turned into text.
nonisolated enum JSONSafe {
    /// A value as one line of JSON (text as it is, when it isn't JSON)
    static func compact(_ value: Any?) -> String {
        let safe = self.value(value)
        if let string = safe as? String { return string }
        guard JSONSerialization.isValidJSONObject(safe),
              let data = try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return String(describing: safe) }
        return String(decoding: data, as: UTF8.self)
    }

    static func value(_ value: Any?) -> Any {
        switch value {
        case nil, is NSNull: return NSNull()
        case let string as String: return string
        case let bool as Bool: return bool
        case let int as Int: return int
        case let double as Double: return double.isFinite ? double : NSNull()
        case let number as NSNumber: return number
        case let array as [Any?]: return array.map { self.value($0) }
        case let dictionary as [String: Any?]: return dictionary.mapValues { self.value($0) }
        case let date as Date: return ISO8601DateFormatter().string(from: date)
        case let url as URL: return url.absoluteString
        case let id as UUID: return id.uuidString
        case let value?: return String(describing: value)
        }
    }
}
