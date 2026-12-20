import Foundation

/// The Chrome DevTools Protocol for the `klar` command (`klar cdp`): raw
/// commands through `DevToolsProtocol`, in the session's DevTools session
/// in the tab (`CommandLineDevTools`), and its events.
extension CommandLineMethods {
    func registerDevToolsMethods() {
        register("cdp.send") { request in
            try await self.onPage(request) { tab in
                let method = try request.require("method", "a DevTools command (Runtime.evaluate, Page.navigate…)")
                let params = try Self.objectParameter(request.params["params"], "params")
                try await self.willRunScript(in: tab, "cdp")
                // Events the command brings come after this
                let mark = CommandLineDevTools.shared.lastNumber
                let result = JSONSafe.value(try await CommandLineDevTools.shared.send(method, params: params, in: tab,
                                                                                       session: request.session)
                    ?? [String: Any]())
                return Answer(["result": result, "next": mark], text: Self.text(of: result), untrusted: true)
            }
        }
        register("cdp.events") { request in
            try await self.onPage(request, reading: true, allowsDialog: true) { tab in
                let devTools = CommandLineDevTools.shared
                if request.bool("clear") {
                    devTools.clearEvents(sessionName: request.session.name, tabID: tab.id)
                    return Answer(["entries": [Any](), "next": devTools.lastNumber], text: "✓ Forgot the DevTools events so far")
                }
                let (all, attached) = devTools.events(sessionName: request.session.name, tabID: tab.id,
                                                      since: request.int("since"))
                var events = all
                if let filter = request.string("filter"), !filter.isEmpty {
                    events = events.filter { Self.method($0.method, matches: filter) }
                }
                if let limit = request.int("limit"), events.count > limit { events = Array(events.suffix(limit)) }
                let entries: [[String: Any]] = events.map {
                    ["number": $0.number, "time": $0.time.timeIntervalSince1970, "method": $0.method, "params": JSONSafe.value($0.params)]
                }
                let next = all.last?.number ?? request.int("since") ?? devTools.lastNumber
                let text: String
                if events.isEmpty {
                    text = request.int("since") != nil ? ""
                        : attached ? "No DevTools events yet."
                        : "No DevTools session in \(CommandLineControl.shared.handle(for: tab.id)): `klar cdp Page.enable` starts one."
                } else {
                    let full = request.bool("full")
                    text = events.map { event in
                        let params = JSONSafe.compact(event.params)
                        let line = "#\(event.number) \(event.method) \(params)"
                        return full ? line : Self.clip(line, 400)
                    }.joined(separator: "\n")
                }
                return Answer(["entries": entries, "next": next], text: text, untrusted: true)
            }
        }
    }

    /// A parameter that's a JSON object, given as one or as its text
    static func objectParameter(_ value: Any?, _ name: String) throws -> [String: Any] {
        switch value {
        case nil, is NSNull: return [:]
        case let object as [String: Any]: return object
        case let text as String where text.trimmingCharacters(in: .whitespaces).isEmpty: return [:]
        case let text as String:
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                throw CommandLineError.usage("\(name) isn't a JSON object: \(Self.clip(text, 200))")
            }
            return object
        default:
            throw CommandLineError.usage("\(name) must be a JSON object.")
        }
    }

    /// `Page.*`, `*Event*`, or a part of the name
    static func method(_ name: String, matches pattern: String) -> Bool {
        guard pattern.contains("*") else { return name.localizedCaseInsensitiveContains(pattern) }
        let expression = "^" + pattern.split(separator: "*", omittingEmptySubsequences: false)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: ".*") + "$"
        return name.range(of: expression, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
