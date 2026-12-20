import AppKit

/// `klar events`, `klar on` and `klar hooks`: what happens in Klar
/// (`CommandLineEvents`), and programs run for it (`CommandLineHooks`).
extension CommandLineMethods {
    func registerEventMethods() {
        register("events.list") { request in
            let types = request.strings("type")
            let matches = request.strings("match")
            try Self.checkEventTypes(types)
            let events = CommandLineEvents.shared
            let since = request.int("since")
            var found = events.events(after: since, types: types, matches: matches)
            // Without since, the newest few; following, everything new
            if since == nil {
                let limit = request.int("limit") ?? 50
                found = limit <= 0 ? [] : Array(found.suffix(limit))
            }
            let data: [String: Any] = ["entries": found.map(\.data), "next": events.lastID]
            guard !found.isEmpty else {
                let quiet = since != nil || (request.int("limit") ?? 1) <= 0
                return Answer(data, text: quiet ? "" : "No events\(types.isEmpty && matches.isEmpty ? "" : " like that") yet: "
                              + "they're kept from when Command Line was turned on (or Klar opened), the last \(CommandLineEvents.capacity).")
            }
            return Answer(data, text: found.map(\.line).joined(separator: "\n"), untrusted: true)
        }

        register("hooks.add") { request in
            let event = try request.require("event", "the events to run it for (tab.loaded, tab.*, download.finished…)")
            try Self.checkEventTypes([event])
            let matches = request.strings("match")
            let program = try request.require("program", "the program to run")
            let arguments = request.strings("arguments")
            guard program.hasPrefix("/") else {
                throw CommandLineError.usage("The program has to be an absolute path, not “\(program)”.",
                                             remedy: "`klar on` finds it on your PATH; with `call`, give its whole path.")
            }
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: program, isDirectory: &isFolder), !isFolder.boolValue,
                  FileManager.default.isExecutableFile(atPath: program) else {
                throw CommandLineError("not_executable", "\(program) isn't a program Klar can run.",
                                       remedy: "Name an executable file (chmod +x a script, with a #! line).")
            }
            let hook = CommandLineHooks.Hook(id: "", event: event, matches: matches, program: program, arguments: arguments,
                                             directory: nil, path: nil, addedBy: request.client.name, addedAt: Date())
            let which = matches.isEmpty ? "" : " matching " + matches.map { "“\($0)”" }.joined(separator: ", ")
            try await Self.askPerson(
                "Run a program for Klar’s events?",
                detail: "\(request.client.name) wants Klar to run “\(hook.commandLine)” for every \(event) event\(which), "
                    + "while Settings › General › Command Line is on. The program gets each event, with the addresses and "
                    + "titles of your pages, and can do anything you can on this Mac. Only allow programs you trust.",
                button: "Add Hook",
                declinedRemedy: "Don't ask again unless they want it: they can add it themselves with `klar on`.")
            let added = CommandLineHooks.shared.add(
                event: event, matches: matches, program: program, arguments: arguments,
                directory: request.string("directory"), path: request.string("path"), addedBy: request.client.name)
            return Answer(Self.hookData(added),
                          text: "✓ Added hook \(added.id): \(added.commandLine) for \(event)\(which). "
                              + "Its output goes to \(CommandLineHooks.shared.logFile(of: added.id).path)")
        }

        register("hooks.list") { _ in
            let hooks = CommandLineHooks.shared.hooks
            guard !hooks.isEmpty else {
                return Answer([Any](), text: "No hooks. `\(CommandLineProtocol.commandName) on <event> -- <program>` adds one.")
            }
            return Answer(hooks.map(Self.hookData), text: hooks.map(Self.hookLine).joined(separator: "\n"))
        }

        register("hooks.remove") { request in
            let names = request.strings("hooks")
            guard !names.isEmpty else { throw CommandLineError.usage("Name the hooks to remove (h1), or all.") }
            let hooks = CommandLineHooks.shared
            var ids: [String] = []
            if names.contains(where: { $0.lowercased() == "all" }) {
                ids = hooks.hooks.map(\.id)
            } else {
                for name in names {
                    guard let hook = hooks.hook(named: name) else {
                        throw CommandLineError("unknown_hook", "There's no hook \(name).", remedy: "`klar hooks` lists them.")
                    }
                    ids.append(hook.id)
                }
            }
            hooks.remove(ids)
            return Answer(["removed": ids], text: ids.isEmpty ? "No hooks to remove." : "✓ Removed " + ids.joined(separator: ", "))
        }

        register("hooks.log") { request in
            let name = try request.require("hook", "a hook (h1, from `klar hooks`)")
            guard let hook = CommandLineHooks.shared.hook(named: name) else {
                throw CommandLineError("unknown_hook", "There's no hook \(name).", remedy: "`klar hooks` lists them.")
            }
            let lines = max(request.int("lines") ?? 50, 1)
            let path = CommandLineHooks.shared.logFile(of: hook.id).path
            guard let tail = CommandLineHooks.shared.logTail(of: hook.id, lines: lines), !tail.isEmpty else {
                return Answer(["hook": hook.id, "path": path, "log": ""], text: "\(hook.id) hasn't run yet.")
            }
            // What a program wrote may quote the pages it was told about
            return Answer(["hook": hook.id, "path": path, "log": tail], text: tail, untrusted: true)
        }
    }

    private static func checkEventTypes(_ patterns: [String]) throws {
        let unknown = CommandLineEventFilter.unknownTypes(in: patterns)
        guard !unknown.isEmpty else { return }
        throw CommandLineError.usage(
            "No events are “\(unknown.joined(separator: "”, “"))”.",
            remedy: "Events: " + CommandLineEventFilter.types.map(\.name).joined(separator: ", ")
                + ". tab.* or tab takes all of a kind.")
    }

    private static func hookData(_ hook: CommandLineHooks.Hook) -> [String: Any] {
        var data: [String: Any] = [
            "id": hook.id, "event": hook.event, "matches": hook.matches, "program": hook.program,
            "arguments": hook.arguments, "addedBy": hook.addedBy, "addedAt": hook.addedAt,
            "runs": hook.runs, "dropped": hook.dropped, "log": CommandLineHooks.shared.logFile(of: hook.id).path,
        ]
        if let directory = hook.directory { data["directory"] = directory }
        if let lastRunAt = hook.lastRunAt { data["lastRunAt"] = lastRunAt }
        if let outcome = hook.lastOutcome { data["lastOutcome"] = outcome }
        return data
    }

    private static func hookLine(_ hook: CommandLineHooks.Hook) -> String {
        let matches = hook.matches.isEmpty ? "" : " " + hook.matches.joined(separator: " ")
        var line = "\(hook.id)  \(hook.event)\(matches)  → \(clip(hook.commandLine, 80))"
        var stats = hook.runs == 1 ? "1 run" : "\(hook.runs) runs"
        if let lastRunAt = hook.lastRunAt {
            stats += ", last " + RelativeDateTimeFormatter().localizedString(for: lastRunAt, relativeTo: Date())
            if let outcome = hook.lastOutcome { stats += " (\(outcome))" }
        }
        if hook.dropped > 0 { stats += ", \(hook.dropped) dropped while it was busy" }
        line += "  [\(stats)]"
        return line
    }
}
