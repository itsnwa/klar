import AppKit

/// `klar userscript`'s methods: the person's userscripts (`Userscripts`),
/// added with their source, which the command reads (a file, an address).
extension CommandLineMethods {
    func registerUserscriptMethods() {
        register("userscripts.list") { _ in
            let userscripts = Userscripts.shared
            userscripts.loadIfNeeded()
            let scripts = userscripts.scripts
            guard !scripts.isEmpty else {
                return Answer([Any](), text: "No userscripts. `\(CommandLineProtocol.commandName) userscript add <file|url>` adds one.")
            }
            let width = scripts.map(\.id.count).max() ?? 10
            let lines = scripts.map { script in
                (script.enabled ? "on   " : "off  ") + script.id.padding(toLength: width, withPad: " ", startingAt: 0)
                    + "  \(Self.clip(script.name, 50))\(script.version.isEmpty ? "" : " \(script.version)")  \(script.matchSummary)"
            }
            return Answer(scripts.map(Self.userscriptData), text: lines.joined(separator: "\n"))
        }
        register("userscripts.show") { request in
            let script = try Self.userscript(request)
            var lines = [
                "\(script.name)\(script.version.isEmpty ? "" : " \(script.version)") (\(script.id)), \(script.enabled ? "on" : "off")",
            ]
            if !script.description.isEmpty { lines.append(script.description) }
            for (label, patterns) in [("match", script.matches), ("include", script.includes),
                                      ("exclude-match", script.excludeMatches), ("exclude", script.excludes)] {
                lines += patterns.map { "  @\(label) \($0)" }
            }
            lines.append("  runs at \(script.runAt.rawValue)\(script.noFrames ? ", top frame only" : ", in frames too"), "
                         + (script.isolated ? "in a world of its own" : "in the page's world"))
            if !script.grants.isEmpty { lines.append("  @grant " + script.grants.joined(separator: ", ")) }
            if let url = script.sourceURL { lines.append("  from \(url)") }
            lines.append("  source: \(Userscripts.shared.file(of: script.id).path)")
            var data = Self.userscriptData(script)
            if request.bool("source") {
                let source = Userscripts.shared.source(of: script.id) ?? ""
                data["source"] = source
                lines += ["", source]
            }
            return Answer(data, text: lines.joined(separator: "\n"))
        }
        register("userscripts.add") { request in
            let source = try request.require("source", "the userscript's source")
            let enabled = request.params["enabled"] == nil || request.bool("enabled")
            let parsed = try Userscript.parse(source, sourceURL: request.string("url"))
            let existing = Userscripts.shared.script(named: parsed.id)
            if enabled || existing?.enabled == true {
                try await Self.askPerson(
                    existing == nil ? "Add the userscript “\(parsed.name)”?" : "Update the userscript “\(parsed.name)”?",
                    detail: "\(request.client.name) wants to \(existing == nil ? "add" : "change") a script that runs in "
                        + Self.pagesDescription(parsed) + ", where it can read and change what you see and type. "
                        + "Only add scripts you trust.",
                    button: existing == nil ? "Add Userscript" : "Update Userscript")
            }
            let (script, replaced) = try Userscripts.shared.add(source: source, sourceURL: request.string("url"), enabled: enabled)
            var lines = ["✓ \(replaced ? "Updated" : "Added") “\(script.name)” (\(script.id)) for \(script.matchSummary)"
                         + (script.enabled ? ": it runs from each matching page's next load" : ", switched off")]
            let unsupported = script.grants.filter { !Userscript.supportedGrants.contains($0) }
            if !unsupported.isEmpty {
                lines.append("  Klar doesn't have " + unsupported.joined(separator: ", ") + ": the script may not work where it uses them.")
            }
            if script.usesStorage, !script.isolated {
                lines.append("  It's in the page's world (@inject-into page), where what it keeps with GM_setValue isn't saved.")
            }
            return Answer(Self.userscriptData(script), text: lines.joined(separator: "\n"))
        }
        register("userscripts.remove") { request in
            let script = try Self.userscript(request)
            try Userscripts.shared.remove(script.id)
            return Answer(["removed": script.id], text: "✓ Removed “\(script.name)” (\(script.id)): pages loaded from now on don't run it")
        }
        register("userscripts.enable") { request in
            let script = try Self.userscript(request)
            if !script.enabled {
                try await Self.askPerson(
                    "Switch on the userscript “\(script.name)”?",
                    detail: "\(request.client.name) wants to switch on a script that runs in " + Self.pagesDescription(script)
                        + ", where it can read and change what you see and type.",
                    button: "Switch On")
            }
            try Userscripts.shared.setEnabled(true, for: script.id)
            return Answer(["id": script.id, "enabled": true], text: "✓ Switched on “\(script.name)”: it runs from each matching page's next load")
        }
        register("userscripts.disable") { request in
            let script = try Self.userscript(request)
            try Userscripts.shared.setEnabled(false, for: script.id)
            return Answer(["id": script.id, "enabled": false], text: "✓ Switched off “\(script.name)”: pages loaded from now on don't run it")
        }
    }

    /// A program wants something that reaches far more than the tabs it
    /// controls (a script in the person's pages, a hook): the person says
    /// so in Klar, on the window in front, or the request is refused
    static func askPerson(_ title: String, detail: String, button: String,
                          declinedRemedy: String = "Don't ask again unless they want it: they can add it themselves with `klar userscript add`.") async throws {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Don’t Allow")
        NSApp.activate()
        let response: NSApplication.ModalResponse
        if let window = BrowserWindowSession.current.window, window.attachedSheet == nil {
            window.makeKeyAndOrderFront(nil)
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        guard response == .alertFirstButtonReturn else {
            throw CommandLineError("declined", "The person didn't allow it.", remedy: declinedRemedy)
        }
    }

    /// “pages at https://example.com/* and 2 more”
    private static func pagesDescription(_ script: Userscript) -> String {
        let patterns = script.matches + script.includes
        if patterns.contains(where: { $0 == "<all_urls>" || $0 == "*" || $0 == "*://*/*" || $0 == "https://*/*" || $0 == "http*://*/*" }) {
            return "every website"
        }
        let shown = patterns.prefix(3).joined(separator: ", ")
        return "pages at " + shown + (patterns.count > 3 ? " and \(patterns.count - 3) more" : "")
    }

    private static func userscript(_ request: Request) throws -> Userscript {
        let name = try request.require("script", "a userscript (its ID or name, from `klar userscript list`)")
        guard let script = Userscripts.shared.script(named: name) else {
            throw CommandLineError("unknown_userscript", "There's no userscript \(name).",
                                   remedy: "`\(CommandLineProtocol.commandName) userscript list` lists them.")
        }
        return script
    }

    private static func userscriptData(_ script: Userscript) -> [String: Any] {
        var data: [String: Any] = [
            "id": script.id, "name": script.name, "namespace": script.namespace, "version": script.version,
            "description": script.description, "enabled": script.enabled, "matches": script.matches,
            "includes": script.includes, "excludes": script.excludes, "excludeMatches": script.excludeMatches,
            "runAt": script.runAt.rawValue, "noframes": script.noFrames,
            "world": script.isolated ? "isolated" : "page", "grants": script.grants,
            "path": Userscripts.shared.file(of: script.id).path,
        ]
        if let url = script.sourceURL { data["url"] = url }
        return data
    }
}
