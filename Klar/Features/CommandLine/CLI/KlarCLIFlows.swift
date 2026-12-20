import Foundation

/// `klar record` and `klar flow`: recording what the person does in a tab
/// (Klar's `record.*` methods, `CommandLineFlowRecorder`), keeping it as a
/// flow (`CommandLineFlow`), and running a flow again with the page
/// methods, each step waiting for its element first.
nonisolated enum KlarCLIFlows {
    static let recordUsage = "record [start [<name>] [--wait] [--no-show] | stop [<name>] | status | cancel]"
    static let flowUsage = "flow [list | show <flow> [--script] | run <flow|file> [--var name=value]… [--slow ms] | remove <flow>]"

    // MARK: - record

    static func record(_ arguments: [String], options: inout KlarCLI.GlobalOptions) throws -> Int32 {
        var parser = ArgumentParser(arguments)
        let waits = parser.flag("--wait")
        let noShow = parser.flag("--no-show")
        var values = try parser.positionals()
        let action = values.isEmpty ? "status" : values.removeFirst()
        let connection = try KlarCLI.Connection.open(launching: options.launches)
        var params: [String: Any] = [:]
        if let tab = options.tab { params["tab"] = tab }
        switch action {
        case "start":
            guard values.count <= 1 else { throw CommandLineError.usage("Usage: \(CommandLineProtocol.commandName) record start [<name>]") }
            if let name = values.first {
                guard !CommandLineFlow.fileName(name).isEmpty else { throw CommandLineError.usage("“\(name)” can't name a flow.") }
                params["name"] = name
            }
            if noShow { params["show"] = false }
            let response = try connection.ask("record.start", params: params, options: options)
            guard waits else {
                return KlarCLI.output(response, request: KlarCLICommands.Request(method: "record.start"), options: options)
            }
            if CommandLineError(json: response["error"]) != nil {
                return KlarCLI.output(response, request: KlarCLICommands.Request(method: "record.start"), options: options)
            }
            let data = (response["result"] as? [String: Any])?["data"] as? [String: Any]
            guard let tab = data?["tab"] as? String else { throw CommandLineError("failed", "Klar didn't say which tab it records.") }
            if !options.json {
                KlarCLI.printStandardError("● Recording \(tab): do it in Klar, then press Stop on the tab's bar"
                                           + (options.timeout.map { " (or wait \(Int($0)) s)" } ?? "") + ".")
            }
            // Until the person presses Stop, or the time runs out
            let deadline = options.timeout.map { Date().addingTimeInterval($0) }
            while true {
                usleep(500_000)
                let status = try connection.ask("record.status", params: [:], options: options)
                let recordings = (status["result"] as? [String: Any])?["data"] as? [[String: Any]] ?? []
                let recording = recordings.first { $0["tab"] as? String == tab }
                if recording?["recording"] as? Bool != true { break }
                if let deadline, Date() >= deadline { break }
            }
            return try stop(connection: connection, tab: tab, name: values.first, options: options)
        case "stop":
            guard values.count <= 1 else { throw CommandLineError.usage("Usage: \(CommandLineProtocol.commandName) record stop [<name>]") }
            return try stop(connection: connection, tab: options.tab, name: values.first, options: options)
        case "status", "cancel":
            guard values.isEmpty else { throw CommandLineError.usage("record \(action) takes no arguments.") }
            let method = "record." + action
            let response = try connection.ask(method, params: params, options: options)
            return KlarCLI.output(response, request: KlarCLICommands.Request(method: method), options: options)
        default:
            throw CommandLineError.usage("record takes start, stop, status or cancel.", remedy: "Usage: \(CommandLineProtocol.commandName) \(recordUsage)")
        }
    }

    /// Ends the recording and keeps its steps as a flow
    private static func stop(connection: KlarCLI.Connection, tab: String?, name: String?,
                             options: KlarCLI.GlobalOptions) throws -> Int32 {
        var params: [String: Any] = [:]
        if let tab { params["tab"] = tab }
        let response = try connection.ask("record.stop", params: params, options: options)
        if let error = CommandLineError(json: response["error"]) {
            KlarCLI.printError(error, json: options.json, boundaries: options.boundaries)
            return KlarCLI.Exit.failed
        }
        let data = (response["result"] as? [String: Any])?["data"] as? [String: Any] ?? [:]
        let steps = data["steps"] as? [[String: Any]] ?? []
        guard steps.contains(where: { $0["action"] as? String != "goto" }) else {
            KlarCLI.printError(CommandLineError("nothing_recorded", "Nothing was done in the tab while it recorded, so no flow was saved.",
                                                remedy: "`\(CommandLineProtocol.commandName) record start` and act in the page before stopping."),
                               json: options.json)
            return KlarCLI.Exit.failed
        }
        let startURL = data["startURL"] as? String ?? ""
        let flowName = name.map(CommandLineFlow.fileName) ?? (data["name"] as? String).map(CommandLineFlow.fileName)
            ?? defaultName(for: startURL)
        let flow: [String: Any] = [
            "version": 1, "name": flowName, "startURL": startURL, "steps": steps,
            "createdAt": ISO8601DateFormatter().string(from: Date()),
        ]
        let url = try CommandLineFlow.save(flow, name: flowName, replacing: name != nil || data["name"] != nil)
        let variables = CommandLineFlow.variables(of: flow)
        if options.json {
            print(json(["name": flowName, "path": url.path, "steps": steps, "variables": variables]))
            return 0
        }
        var lines = ["✓ Saved the flow \(flowName) (\(steps.count) steps) to \(url.path)"]
        lines += CommandLineFlow.stepLines(steps).map { "  " + $0 }
        lines.append("Run it: \(CommandLineProtocol.commandName) flow run \(flowName)" + variables.map { " --var \($0)=…" }.joined())
        printMarked(lines.joined(separator: "\n"), options: options)
        return 0
    }

    /// `example.com-20261220-2130`, numbered if that's taken
    private static func defaultName(for address: String) -> String {
        var host = URL(string: address)?.host() ?? "flow"
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let base = CommandLineFlow.fileName(host + "-" + formatter.string(from: Date()))
        var name = base
        var number = 2
        while FileManager.default.fileExists(atPath: CommandLineFlow.file(named: name).path) {
            name = "\(base)-\(number)"
            number += 1
        }
        return name
    }

    // MARK: - flow

    static func flow(_ arguments: [String], options: inout KlarCLI.GlobalOptions) throws -> Int32 {
        var parser = ArgumentParser(arguments)
        let asScript = parser.flag("--script")
        let assignments = parser.options("--var")
        let slow = try parser.int("--slow")
        var values = try parser.positionals()
        let action = values.isEmpty ? "list" : values.removeFirst()
        switch action {
        case "list", "ls":
            guard values.isEmpty else { throw CommandLineError.usage("flow list takes no arguments.") }
            let flows = CommandLineFlow.list()
            if options.json {
                print(json(flows.map { ["name": $0.name, "steps": CommandLineFlow.steps(of: $0.flow).count,
                                        "startURL": $0.flow["startURL"] as? String ?? "",
                                        "variables": CommandLineFlow.variables(of: $0.flow)] as [String: Any] }))
                return 0
            }
            guard !flows.isEmpty else {
                print("No flows. `\(CommandLineProtocol.commandName) record start` records one.")
                return 0
            }
            let width = flows.map(\.name.count).max() ?? 10
            print(flows.map { entry in
                let steps = CommandLineFlow.steps(of: entry.flow).count
                return entry.name.padding(toLength: width, withPad: " ", startingAt: 0)
                    + "  \(steps) step\(steps == 1 ? "" : "s")  \(entry.flow["startURL"] as? String ?? "")"
            }.joined(separator: "\n"))
            return 0
        case "show", "cat":
            guard let name = values.first, values.count == 1 else { throw CommandLineError.usage("Name the flow: flow show <flow>") }
            let flow = try CommandLineFlow.load(name)
            let flowName = flow["name"] as? String ?? name
            if options.json {
                print(json(flow))
                return 0
            }
            if asScript {
                printMarked(CommandLineFlow.script(of: flow, name: flowName), options: options)
                return 0
            }
            var lines = ["\(flowName): \(CommandLineFlow.steps(of: flow).count) steps"]
            lines += CommandLineFlow.stepLines(CommandLineFlow.steps(of: flow)).map { "  " + $0 }
            let variables = CommandLineFlow.variables(of: flow)
            if !variables.isEmpty { lines.append("Needs: " + variables.map { "--var \($0)=…" }.joined(separator: " ")) }
            printMarked(lines.joined(separator: "\n"), options: options)
            return 0
        case "remove", "rm", "delete":
            guard let name = values.first, values.count == 1 else { throw CommandLineError.usage("Name the flow: flow remove <flow>") }
            let url = CommandLineFlow.file(named: name)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw CommandLineError("unknown_flow", "There's no flow \(name).", remedy: "`\(CommandLineProtocol.commandName) flow list` lists them.")
            }
            try FileManager.default.removeItem(at: url)
            print(options.json ? json(["removed": CommandLineFlow.fileName(name)]) : "✓ Removed the flow \(CommandLineFlow.fileName(name))")
            return 0
        case "run":
            guard let name = values.first, values.count == 1 else { throw CommandLineError.usage("Name the flow: flow run <flow>") }
            let flow = try CommandLineFlow.load(name)
            let variables = try variableValues(assignments, needed: CommandLineFlow.variables(of: flow))
            return try run(flow, name: flow["name"] as? String ?? name, variables: variables, slow: slow, options: options)
        default:
            throw CommandLineError.usage("flow takes list, show, run or remove.", remedy: "Usage: \(CommandLineProtocol.commandName) \(flowUsage)")
        }
    }

    /// `--var name=value`s (`name=-` reads the value from standard input),
    /// checked against what the flow needs
    private static func variableValues(_ assignments: [String], needed: [String]) throws -> [String: String] {
        var values: [String: String] = [:]
        var readInput = false
        for assignment in assignments {
            guard let equals = assignment.firstIndex(of: "="), equals != assignment.startIndex else {
                throw CommandLineError.usage("--var takes name=value, not “\(assignment)”.")
            }
            let name = String(assignment[..<equals])
            var value = String(assignment[assignment.index(after: equals)...])
            if value == "-" {
                guard !readInput else { throw CommandLineError.usage("Only one --var can read standard input.") }
                readInput = true
                value = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                while value.hasSuffix("\n") || value.hasSuffix("\r") { value.removeLast() }
            }
            values[name] = value
        }
        let missing = needed.filter { values[$0] == nil }
        guard missing.isEmpty else {
            throw CommandLineError.usage(
                "The flow needs " + missing.map { "${\($0)}" }.joined(separator: ", ") + ", which weren't recorded.",
                remedy: "Give " + missing.map { "--var \($0)=…" }.joined(separator: " ")
                    + " (--var \(missing[0])=- reads it from standard input, so it stays out of your shell's history).")
        }
        return values
    }

    /// Does each step again, its element waited for first, stopping at the
    /// first that fails
    private static func run(_ flow: [String: Any], name: String, variables: [String: String], slow: Int?,
                            options: KlarCLI.GlobalOptions) throws -> Int32 {
        let steps = CommandLineFlow.steps(of: flow)
        guard !steps.isEmpty else { throw CommandLineError("bad_flow", "The flow \(name) has no steps.") }
        let connection = try KlarCLI.Connection.open(launching: options.launches)
        let collects = options.json || options.boundaries
        var lines: [String] = []
        func say(_ line: String) {
            if collects { lines.append(line) } else { print(line); fflush(stdout) }
        }
        let waitTimeout = options.timeout ?? 15
        var tabParams: [String: Any] = [:]
        if let tab = options.tab { tabParams["tab"] = tab }

        func ask(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
            let response = try connection.ask(method, params: params.merging(tabParams) { mine, _ in mine }, options: options)
            if let error = CommandLineError(json: response["error"]) { throw error }
            return (response["result"] as? [String: Any]) ?? [:]
        }

        for (index, step) in steps.enumerated() {
            let action = step["action"] as? String ?? ""
            let selector = step["selector"] as? String ?? ""
            let described = CommandLineFlow.describe(step)
            say("[\(index + 1)/\(steps.count)] \(described)")
            do {
                if ["click", "dblclick", "fill", "select", "check"].contains(action) {
                    guard !selector.isEmpty else { throw CommandLineError("bad_flow", "Step \(index + 1) names no element.") }
                    _ = try ask("page.wait", ["selector": selector, "state": "visible", "timeout": waitTimeout])
                }
                switch action {
                case "goto":
                    let url = CommandLineFlow.substitute(step["url"] as? String ?? "", variables)
                    if options.tab != nil {
                        _ = try ask("page.navigate", ["url": url])
                    } else {
                        _ = try ask("tabs.open", ["urls": [url], "reuse": true])
                    }
                case "click", "dblclick":
                    _ = try ask("page.click", ["selector": selector, "count": action == "dblclick" ? 2 : 1, "noChanges": true])
                case "fill":
                    let text = (step["variable"] as? String).flatMap { variables[$0] }
                        ?? CommandLineFlow.substitute(step["value"] as? String ?? "", variables)
                    _ = try ask("page.fill", ["selector": selector, "text": text, "noChanges": true])
                case "select":
                    let values = (step["values"] as? [String] ?? []).map { CommandLineFlow.substitute($0, variables) }
                    _ = try ask("page.select", ["selector": selector, "values": values, "noChanges": true])
                case "check":
                    _ = try ask("page.check", ["selector": selector, "checked": step["checked"] as? Bool ?? true, "noChanges": true])
                case "press":
                    _ = try ask("page.press", ["keys": [step["key"] as? String ?? "Enter"], "noChanges": true])
                default:
                    throw CommandLineError("bad_flow", "Step \(index + 1) is “\(action)”, which flows don't have.")
                }
            } catch var error as CommandLineError {
                let file = CommandLineFlow.file(named: name).path
                error = CommandLineError(error.code, "Step \(index + 1) (\(described)) failed: \(error.message)",
                                         remedy: error.code == "timeout" || error.code == "no_match"
                                            ? "The page may have changed since it was recorded: check it with `\(CommandLineProtocol.commandName) snapshot -i`, "
                                                + "and change the step's selector in \(file) (or record the flow again)."
                                            : error.remedy)
                error.untrusted = true
                finish(lines, options: options, result: ["name": name, "steps": steps.count, "completed": index])
                KlarCLI.printError(error, json: options.json, boundaries: options.boundaries)
                return error.code == "usage" ? KlarCLI.Exit.usage : KlarCLI.Exit.failed
            }
            if let slow, slow > 0 { usleep(useconds_t(min(slow, 60_000)) * 1000) }
        }
        say("✓ Ran the flow \(name): \(steps.count) steps")
        finish(lines, options: options, result: ["name": name, "steps": steps.count, "completed": steps.count])
        return 0
    }

    private static func finish(_ lines: [String], options: KlarCLI.GlobalOptions, result: [String: Any]) {
        if options.json {
            var data = result
            data["log"] = lines
            print(json(data))
        } else if !lines.isEmpty {
            printMarked(lines.joined(separator: "\n"), options: options)
        }
    }

    /// Text with selectors, values and addresses that came from pages:
    /// marked as a page's text is when the output isn't a terminal
    private static func printMarked(_ text: String, options: KlarCLI.GlobalOptions) {
        print(options.boundaries ? KlarCLI.markedUntrusted(text) : text)
    }

    private static func json(_ value: Any) -> String {
        let envelope: [String: Any] = ["success": true, "data": JSONSafe.value(value)]
        return (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
