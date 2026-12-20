import Foundation

/// A flow: steps `klar record` kept of what the person did in a tab, which
/// `klar flow run` does again. Kept by the command as JSON in its folder
/// (`CommandLine/Flows/<name>.json`, readable only by the user):
///
///     {"version": 1, "name": "sign-in", "createdAt": "…", "startURL": "https://…",
///      "steps": [{"action": "goto", "url": "https://…"},
///                {"action": "fill", "selector": "label=\"Email\"", "value": "me@example.com"},
///                {"action": "fill", "selector": "label=\"Password\"", "variable": "password"},
///                {"action": "click", "selector": "role=button[name=\"Sign in\"]"}]}
///
/// Steps: `goto` (url), `click` / `dblclick` (selector), `fill` (selector,
/// value or variable), `select` (selector, values), `check` (selector,
/// checked), `press` (key, and the field it was pressed in). A step's
/// variable, and `${name}` in a value or address, is what `--var name=…`
/// gives when it runs: secrets are never recorded, and any value can be
/// made one by editing the file.
nonisolated enum CommandLineFlow {
    static var folder: URL {
        CommandLineProtocol.commandFolder.appendingPathComponent("Flows", isDirectory: true)
    }

    /// A flow's name as a file's: letters, digits, dots, dashes
    static func fileName(_ name: String) -> String {
        let cleaned = String(name.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "." || $0 == "-" || $0 == "_" ? Character($0) : "-"
        })
        return String(cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ".-")).prefix(80))
    }

    static func file(named name: String) -> URL {
        folder.appendingPathComponent(fileName(name) + ".json")
    }

    // MARK: - Files

    /// A flow by name, or by a file's path
    static func load(_ nameOrPath: String) throws -> [String: Any] {
        let isPath = nameOrPath.contains("/") || nameOrPath.hasSuffix(".json")
        let url = isPath ? URL(fileURLWithPath: KlarCLI.absolutePath(nameOrPath)) : file(named: nameOrPath)
        guard let data = try? Data(contentsOf: url) else {
            throw CommandLineError("unknown_flow", "There's no flow \(nameOrPath).",
                                   remedy: "`\(CommandLineProtocol.commandName) flow list` lists them.")
        }
        guard let flow = try? JSONSerialization.jsonObject(with: data) as? [String: Any], flow["steps"] is [Any] else {
            throw CommandLineError("bad_flow", "\(url.path) isn't a flow (JSON with steps).")
        }
        return flow
    }

    /// Writes a flow, readable only by its owner; never replaces another
    /// flow unless `replacing`
    @discardableResult
    static func save(_ flow: [String: Any], name: String, replacing: Bool) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = file(named: name)
        if !replacing, FileManager.default.fileExists(atPath: url.path) {
            throw CommandLineError("exists", "There's a flow \(fileName(name)) already.",
                                   remedy: "Name this one otherwise (`record stop <name>`), or remove that one: `flow remove \(fileName(name))`.")
        }
        let data = try JSONSerialization.data(withJSONObject: flow, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).json")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CommandLineError("failed", "Couldn't write \(url.path).")
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
        return url
    }

    /// The saved flows' names, the newest first
    static func list() -> [(name: String, flow: [String: Any], modified: Date)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let flow = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return (url.deletingPathExtension().lastPathComponent, flow, modified)
        }.sorted { $0.modified > $1.modified }
    }

    // MARK: - Steps

    static func steps(of flow: [String: Any]) -> [[String: Any]] {
        flow["steps"] as? [[String: Any]] ?? []
    }

    /// The variables a flow needs: its steps' and `${name}`s
    static func variables(of flow: [String: Any]) -> [String] {
        var names: [String] = []
        for step in steps(of: flow) {
            if let variable = step["variable"] as? String, isVariableName(variable), !names.contains(variable) {
                names.append(variable)
            }
            for key in ["value", "url"] {
                guard let text = step[key] as? String else { continue }
                for name in placeholders(in: text) where !names.contains(name) { names.append(name) }
            }
            for value in step["values"] as? [String] ?? [] {
                for name in placeholders(in: value) where !names.contains(name) { names.append(name) }
            }
        }
        return names
    }

    /// A name `${name}` can stand for: letters, digits and underscores
    static func isVariableName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z_][A-Za-z0-9_]{0,63}$"#, options: .regularExpression) != nil
    }

    private static func placeholders(in text: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: #"\$\{([A-Za-z_][A-Za-z0-9_]*)\}"#) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// `${name}`s in `text` replaced with their values
    static func substitute(_ text: String, _ variables: [String: String]) -> String {
        var result = text
        for (name, value) in variables {
            result = result.replacingOccurrences(of: "${\(name)}", with: value)
        }
        return result
    }

    /// A flow's steps, a line each
    static func stepLines(_ steps: [[String: Any]]) -> [String] {
        guard !steps.isEmpty else { return ["No steps."] }
        return steps.enumerated().map { "\($0.offset + 1). " + describe($0.element) }
    }

    static func describe(_ step: [String: Any]) -> String {
        let action = step["action"] as? String ?? "?"
        let selector = step["selector"] as? String ?? ""
        switch action {
        case "goto":
            return "goto \(step["url"] as? String ?? "")"
        case "fill":
            if let variable = step["variable"] as? String { return "fill \(selector) ${\(variable)}" }
            return "fill \(selector) “\(clip(step["value"] as? String ?? "", 80))”"
        case "select":
            return "select \(selector) " + (step["values"] as? [String] ?? []).map { "“\($0)”" }.joined(separator: ", ")
        case "check":
            return (step["checked"] as? Bool ?? true ? "check " : "uncheck ") + selector
        case "press":
            return "press \(step["key"] as? String ?? "")" + (selector.isEmpty ? "" : " in \(selector)")
        default:
            return "\(action) \(selector)"
        }
    }

    /// The flow as a `klar script`, to change by hand: variables come from
    /// its arguments (`name=value`)
    static func script(of flow: [String: Any], name: String) -> String {
        func quoted(_ text: String) -> String {
            (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        }
        // What a flow holds came from a page and a file: it's only ever in
        // the script as JSON strings, its ${name}s replaced as it runs
        func value(_ text: String) -> String {
            text.contains("${") ? "fill(\(quoted(text)))" : quoted(text)
        }
        let variables = variables(of: flow)
        var lines = ["// The flow as a script: \(CommandLineProtocol.commandName) script <this file>"
                     + variables.map { " \($0)=…" }.joined()]
        lines.append("const vars = Object.fromEntries(args.map((arg) => [arg.split('=')[0], arg.slice(arg.indexOf('=') + 1)]));")
        lines.append("const fill = (text) => text.replace(/\\$\\{([A-Za-z_][A-Za-z0-9_]*)\\}/g, (all, name) => Object.hasOwn(vars, name) ? vars[name] : all);")
        if !variables.isEmpty {
            lines.append("for (const name of \(quoted(variables.joined(separator: ","))).split(',')) assert(Object.hasOwn(vars, name), 'Give ' + name + '=… after the file.');")
        }
        for step in steps(of: flow) {
            let selector = quoted(step["selector"] as? String ?? "")
            switch step["action"] as? String {
            case "goto":
                lines.append("page.goto(\(value(step["url"] as? String ?? "")));")
            case "click":
                lines.append("page.wait(\(selector)); page.click(\(selector));")
            case "dblclick":
                lines.append("page.wait(\(selector)); page.dblclick(\(selector));")
            case "fill":
                let variable = (step["variable"] as? String).flatMap { isVariableName($0) ? $0 : nil }
                let text = variable.map { "vars[\(quoted($0))]" } ?? value(step["value"] as? String ?? "")
                lines.append("page.wait(\(selector)); page.fill(\(selector), \(text));")
            case "select":
                let values = (step["values"] as? [String] ?? []).map(value).joined(separator: ", ")
                lines.append("page.wait(\(selector)); page.select(\(selector), \(values));")
            case "check":
                lines.append("page.wait(\(selector)); page.\(step["checked"] as? Bool ?? true ? "check" : "uncheck")(\(selector));")
            case "press":
                lines.append("page.press(\(quoted(step["key"] as? String ?? "Enter")));")
            default:
                continue
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func clip(_ text: String, _ length: Int) -> String {
        let single = text.replacingOccurrences(of: "\n", with: " ")
        return single.count > length ? String(single.prefix(length - 1)) + "…" : single
    }
}
