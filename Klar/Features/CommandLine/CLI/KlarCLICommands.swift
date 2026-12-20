import Foundation

/// The `klar` command's commands: how each command line becomes a request
/// to Klar (a method and its parameters), and the help that lists them.
/// Commands the command answers itself (`batch`, `call`, `notes`, `skills`)
/// are `local`.
nonisolated enum KlarCLICommands {
    struct Request {
        let method: String
        var params: [String: Any] = [:]
        /// Where to write the picture or PDF the answer carries
        var savesFile: String?
        /// Asked again and again for what's new (`--follow`), the answer's
        /// `next` as the next `since`, until interrupted or `--timeout`
        var follows = false
        /// What's asked again when following, if not the method itself:
        /// `cdp <Method> --follow` sends once, then follows the events
        var followMethod: String?
    }

    enum Group: String, CaseIterable, Sendable {
        case tabs = "Tabs and spaces"
        case reading = "Reading a page"
        case acting = "Acting in a page"
        case navigating = "Waiting and going places"
        case activity = "Dialogs, files, console and network"
        case storage = "Cookies, storage and sign-ins"
        case pictures = "Pictures"
        case automation = "Scripts, flows, userscripts and DevTools"
        case events = "Events and hooks"
        case more = "More"
    }

    struct Command: Sendable {
        let names: [String]
        let usage: String
        let summary: String
        let group: Group
        /// Extra lines for `klar help <command>`
        var details: String = ""
        /// The usage in `klar help`'s list, when the usage without its
        /// options is too long
        var brief: String?
        let build: @Sendable (inout ArgumentParser, KlarCLI.GlobalOptions) throws -> Request
    }

    static func command(named name: String) -> Command? {
        all.first { $0.names.contains(name) }
    }

    /// The request for a command line, with what applies to any command
    /// (`-t`, `--timeout`, `--no-changes`) added
    static func request(for name: String, arguments: inout [String], options: inout KlarCLI.GlobalOptions) throws -> Request {
        guard let command = command(named: name) else {
            let suggestion = closest(to: name).map { " Did you mean `\($0)`?" } ?? ""
            throw CommandLineError.usage("“\(name)” isn't a command.\(suggestion)", remedy: "`\(CommandLineProtocol.commandName) help` lists them.")
        }
        var parser = ArgumentParser(arguments)
        var request = try command.build(&parser, options)
        arguments = []
        if let tab = options.tab, request.params["tab"] == nil { request.params["tab"] = tab }
        if let window = options.window, request.params["window"] == nil { request.params["window"] = window }
        if let timeout = options.timeout, request.params["timeout"] == nil { request.params["timeout"] = timeout }
        if options.noChanges { request.params["noChanges"] = true }
        return request
    }

    private static func closest(to name: String) -> String? {
        let names = all.flatMap(\.names) + Array(local.keys)
        return names.min { distance($0, name) < distance($1, name) }.flatMap { distance($0, name) <= 2 ? $0 : nil }
    }

    private static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in 1...max(a.count, 1) where !a.isEmpty {
            var previous = row[0]
            row[0] = i
            for j in 1...max(b.count, 1) where !b.isEmpty {
                let current = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (a[i - 1] == b[j - 1] ? 0 : 1))
                previous = current
            }
        }
        return row[b.count]
    }

    // MARK: - Building requests

    private static func positionals(_ parser: inout ArgumentParser, _ range: ClosedRange<Int>, _ usage: String) throws -> [String] {
        let values = try parser.positionals()
        guard range.contains(values.count) else {
            throw CommandLineError.usage(values.count < range.lowerBound ? "Missing arguments." : "Too many arguments.",
                                         remedy: "Usage: \(CommandLineProtocol.commandName) \(usage)")
        }
        return values
    }

    /// A program's absolute path, as the shell would find it: a path
    /// (relative to here), else the first executable of that name on PATH
    private static func executablePath(_ program: String) throws -> String {
        let manager = FileManager.default
        if program.contains("/") {
            let path = KlarCLI.absolutePath(program)
            guard manager.isExecutableFile(atPath: path) else {
                throw CommandLineError.usage("\(path) isn't a program that can run.", remedy: "chmod +x it (a script needs a #! line).")
            }
            return path
        }
        let folders = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":")
        for folder in folders {
            let path = URL(fileURLWithPath: String(folder)).appendingPathComponent(program).path
            var isFolder: ObjCBool = false
            if manager.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue, manager.isExecutableFile(atPath: path) {
                return path
            }
        }
        throw CommandLineError.usage("There's no program “\(program)” on your PATH.", remedy: "Give its path (./script.sh, /usr/local/bin/tool).")
    }

    private static func element(_ parser: inout ArgumentParser, _ params: inout [String: Any]) throws {
        if let nth = try parser.int("--nth") { params["nth"] = nth }
    }

    /// Where a picture or PDF goes when no path is given: the temporary
    /// folder, which an agent reading it can reach
    private static func defaultFile(_ prefix: String, _ ext: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("klar", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(prefix)-\(formatter.string(from: Date())).\(ext)").path
    }

    /// A userscript's source: a file, an address (fetched here, so Klar
    /// gets only the text), or standard input
    private static func userscriptSource(_ place: String) throws -> String {
        let data: Data
        if place == "-" {
            data = FileHandle.standardInput.readDataToEndOfFile()
        } else if place.hasPrefix("https://") || place.hasPrefix("http://") {
            guard let url = URL(string: place), let fetched = try? Data(contentsOf: url) else {
                throw CommandLineError("failed", "Couldn't fetch \(place).")
            }
            data = fetched
        } else {
            let path = KlarCLI.absolutePath(place)
            guard let read = FileManager.default.contents(atPath: path) else {
                throw CommandLineError.usage("Couldn't read \(path).")
            }
            data = read
        }
        guard data.count <= 5 << 20 else { throw CommandLineError.usage("That's more than 5 MB: not a userscript.") }
        let source = String(decoding: data, as: UTF8.self)
        guard source.contains("==UserScript==") else {
            throw CommandLineError.usage("\(place) isn't a userscript: it has no // ==UserScript== header.")
        }
        return source
    }

    /// A line from standard input, without its line break
    private static func standardInputLine() -> String {
        var text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        while text.hasSuffix("\n") || text.hasSuffix("\r") { text.removeLast() }
        return text
    }

    /// When a cookie expires, in seconds since 1970: a time from now (30d,
    /// 12h, 90m, 45s), a date (2027-01-31), or seconds since 1970 already
    private static func expiry(_ text: String) throws -> Double {
        let lower = text.lowercased()
        let units: [(String, Double)] = [("d", 86_400), ("h", 3_600), ("m", 60), ("s", 1)]
        for (unit, seconds) in units where lower.hasSuffix(unit) {
            if let number = Double(lower.dropLast()) { return (Date().timeIntervalSince1970 + number * seconds).rounded() }
        }
        if let number = Double(lower) { return number }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        if let date = formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text) { return date.timeIntervalSince1970 }
        throw CommandLineError.usage("--expires takes a time from now (30d, 12h), a date (2027-01-31) or seconds since 1970, not “\(text)”.")
    }

    // MARK: - The commands

    static let all: [Command] = [
        // Tabs and spaces
        Command(names: ["open"], usage: "open <url|search>… [--new] [--show] [--space S] [--window W] [--no-wait]",
                summary: "Load a page in the session's tab, opening one in the background if it has none", group: .tabs,
                details: """
                The session's tab is one `open` made: it loads the next address you open, so pages don't pile up.
                --new opens another tab anyway; several addresses open a tab each. --show selects it and brings
                Klar to the front. Waits for the page to load (--no-wait doesn't, --timeout to wait longer).
                """) { parser, _ in
            var params: [String: Any] = ["show": parser.flag("--show"), "reuse": !parser.flag("--new")]
            if parser.flag("--no-wait") { params["wait"] = false }
            if let space = parser.option("--space") { params["space"] = space }
            params["urls"] = try positionals(&parser, 1...50, "open <url>…")
            return Request(method: "tabs.open", params: params)
        },
        Command(names: ["tabs"], usage: "tabs [--space S] [--window W]",
                summary: "List the window's tabs, each with a handle (t3) to name it by", group: .tabs) { parser, _ in
            var params: [String: Any] = [:]
            if let space = parser.option("--space") { params["space"] = space }
            _ = try positionals(&parser, 0...0, "tabs")
            return Request(method: "tabs.list", params: params)
        },
        Command(names: ["tab"], usage: "tab [<tab> | new <url>… | show <tab> | close [<tab>…] | list]",
                summary: "Show the session's tab, or make another its tab (the person's too: it shows it's controlled)", group: .tabs,
                details: """
                tab            the session's tab and the tabs it opened
                tab t3         page commands act on t3 from now on (`active` is the tab in front)
                tab new <url>  open a new tab (as `open --new`)
                tab show t3    select t3 and bring its window to the front
                tab close      close the session's tab, or the tabs named
                """, brief: "tab [<tab>|new|show|close]") { parser, options in
            let show = parser.flag("--show")
            let noWait = parser.flag("--no-wait")
            let space = parser.option("--space")
            var values = try parser.positionals()
            guard let first = values.first else { return Request(method: "session.info") }
            values.removeFirst()
            switch first {
            case "new":
                var params: [String: Any] = ["show": show, "reuse": false, "urls": values.isEmpty ? ["about:blank"] : values]
                if noWait { params["wait"] = false }
                if let space { params["space"] = space }
                return Request(method: "tabs.open", params: params)
            case "show", "select":
                guard let tab = values.first ?? options.tab else { throw CommandLineError.usage("Name the tab to show.") }
                return Request(method: "tabs.show", params: ["tab": tab])
            case "close":
                return Request(method: "tabs.close", params: ["tabs": values.isEmpty ? (options.tab.map { [$0] } ?? []) : values])
            case "list", "ls":
                return Request(method: "tabs.list", params: space.map { ["space": $0] } ?? [:])
            case "info":
                return Request(method: "session.info")
            default:
                guard values.isEmpty else { throw CommandLineError.usage("Name one tab.", remedy: "Usage: \(CommandLineProtocol.commandName) tab <tab>") }
                return Request(method: "session.use", params: ["tab": first])
            }
        },
        Command(names: ["close"], usage: "close [<tab>…]", summary: "Close the session's tab, or the tabs named", group: .tabs) { parser, options in
            let values = try parser.positionals()
            return Request(method: "tabs.close", params: ["tabs": values.isEmpty ? (options.tab.map { [$0] } ?? []) : values])
        },
        Command(names: ["windows"], usage: "windows", summary: "List the browser windows (w1 is the one in front)", group: .tabs) { parser, _ in
            _ = try positionals(&parser, 0...0, "windows")
            return Request(method: "windows.list")
        },
        Command(names: ["spaces"], usage: "spaces", summary: "List the spaces", group: .tabs) { parser, _ in
            _ = try positionals(&parser, 0...0, "spaces")
            return Request(method: "spaces.list")
        },
        Command(names: ["space"], usage: "space <name|number>", summary: "Show a space in the window in front", group: .tabs) { parser, _ in
            let values = try positionals(&parser, 1...20, "space <name>")
            return Request(method: "spaces.switch", params: ["space": values.joined(separator: " ")])
        },
        Command(names: ["history"], usage: "history [words] [--days N] [--limit N] [--space S]",
                summary: "Pages visited lately, newest first", group: .tabs) { parser, _ in
            var params: [String: Any] = [:]
            if let days = parser.option("--days") { params["days"] = Double(days) ?? 7 }
            if let limit = try parser.int("--limit", "-n") { params["limit"] = limit }
            if let space = parser.option("--space") { params["space"] = space }
            params["query"] = try parser.positionals().joined(separator: " ")
            return Request(method: "history.search", params: params)
        },

        // Reading a page
        Command(names: ["snapshot", "snap"], usage: "snapshot [-i] [-s <selector>] [--diff] [--all] [--full] [--limit N]",
                summary: "The page as an outline of landmarks, headings, text and controls, each with a ref (@e12)", group: .reading,
                details: """
                -i          only the controls (links, buttons, fields…): shorter, for finding what to act on
                -s <sel>    only a part of the page
                --diff      only what changed since this session's last snapshot of the page (refs stay the same)
                --all       the whole page even while a modal dialog is open
                --full      don't cut a long page short (24,000 characters by default; --limit N)
                Act on an element by its ref: `click @e12`, `fill @e7 "text"`.
                """) { parser, _ in
            var params: [String: Any] = [
                "interactive": parser.flag("-i", "--interactive"),
                "diff": parser.flag("-d", "--diff"),
                "all": parser.flag("--all"),
                "full": parser.flag("--full"),
            ]
            if let selector = parser.option("-s", "--selector") { params["selector"] = selector }
            if let limit = try parser.int("--limit") { params["limit"] = limit }
            _ = try positionals(&parser, 0...0, "snapshot [-i] [-s <selector>] [--diff]")
            return Request(method: "page.snapshot", params: params)
        },
        Command(names: ["read"], usage: "read [-s <selector>] [--limit N]",
                summary: "The page's readable text as Markdown, its links included", group: .reading) { parser, _ in
            var params: [String: Any] = [:]
            if let selector = parser.option("-s", "--selector") { params["selector"] = selector }
            if let limit = try parser.int("--limit") { params["limit"] = limit }
            _ = try positionals(&parser, 0...0, "read")
            return Request(method: "page.read", params: params)
        },
        Command(names: ["text"], usage: "text [<selector>] [--limit N]", summary: "The text of the page, or of an element", group: .reading) { parser, _ in
            var params: [String: Any] = [:]
            if let limit = try parser.int("--limit") { params["limit"] = limit }
            if let selector = try positionals(&parser, 0...1, "text [<selector>]").first { params["selector"] = selector }
            return Request(method: "page.text", params: params)
        },
        Command(names: ["links"], usage: "links [<pattern>] [--limit N]", summary: "The page's links, or those matching a pattern", group: .reading) { parser, _ in
            var params: [String: Any] = [:]
            if let limit = try parser.int("--limit") { params["limit"] = limit }
            if let pattern = try positionals(&parser, 0...1, "links [<pattern>]").first { params["pattern"] = pattern }
            return Request(method: "page.links", params: params)
        },
        Command(names: ["get"], usage: "get <title|url|count|text|html|value|attr|box|styles|role|name> [<selector>] [<attribute>]",
                summary: "A value from the page or an element", group: .reading, brief: "get <what> [<selector>]") { parser, _ in
            var params: [String: Any] = [:]
            try element(&parser, &params)
            let values = try positionals(&parser, 1...3, "get <what> [<selector>] [<attribute>]")
            params["what"] = values[0]
            if values.count > 1 { params["selector"] = values[1] }
            if values.count > 2 { params["name"] = values[2] }
            return Request(method: "page.get", params: params)
        },
        Command(names: ["is"], usage: "is <visible|hidden|enabled|disabled|checked|unchecked|editable|focused|inviewport|present> <selector>",
                summary: "Whether an element is in a state (prints true or false)", group: .reading, brief: "is <state> <selector>") { parser, _ in
            var params: [String: Any] = [:]
            try element(&parser, &params)
            let values = try positionals(&parser, 2...2, "is <state> <selector>")
            params["state"] = values[0]
            params["selector"] = values[1]
            return Request(method: "page.is", params: params)
        },
        Command(names: ["find"], usage: "find <role|text|label|placeholder|alt|title|testid> <value> [<action> [<text>]] [--name N] [--exact]",
                summary: "Elements by what they are or say; optionally act on the one found", group: .reading,
                details: """
                find role button --name "Sign in"       list the matching buttons with their refs
                find label "Email" fill "me@site.com"   fill the field labelled Email
                find text "Accept" click --first        click the first of several matches (--nth N picks another)
                Actions: click, dblclick, hover, fill, check, uncheck, focus, text.
                """, brief: "find <by> <value> [<action>]") { parser, _ in
            var params: [String: Any] = ["exact": parser.flag("--exact"), "first": parser.flag("--first")]
            if let name = parser.option("--name") { params["name"] = name }
            try element(&parser, &params)
            let values = try positionals(&parser, 2...4, "find <by> <value> [<action> [<text>]]")
            params["by"] = values[0]
            params["value"] = values[1]
            if values.count > 2 { params["action"] = values[2] }
            if values.count > 3 { params["text"] = values[3] }
            return Request(method: "page.find", params: params)
        },

        // Acting in a page
        Command(names: ["click"], usage: "click <selector> [--count N] [--button right] [--modifiers Meta,Shift] [--js] [--force]",
                summary: "Click an element as the person would", group: .acting,
                details: """
                The pointer moves to the element's middle and clicks there: if something else covers it,
                the click is refused (--force clicks anyway, --js clicks with a script instead).
                Selectors: a ref (@e12), CSS, text=Sign in, role=button[name="Save"], label=Email,
                placeholder=…, testid=…, alt=…, title=…, or XPath (//button[2]). --nth N picks a match (from 0).
                """) { parser, _ in
            var params: [String: Any] = ["js": parser.flag("--js"), "force": parser.flag("--force")]
            if let count = try parser.int("--count") { params["count"] = count }
            if let button = parser.option("--button") { params["button"] = button }
            params["modifiers"] = parser.options("--modifiers")
            try element(&parser, &params)
            params["selector"] = try positionals(&parser, 1...1, "click <selector>")[0]
            return Request(method: "page.click", params: params)
        },
        Command(names: ["dblclick"], usage: "dblclick <selector>", summary: "Double-click an element", group: .acting) { parser, _ in
            var params: [String: Any] = ["count": 2, "force": parser.flag("--force")]
            try element(&parser, &params)
            params["selector"] = try positionals(&parser, 1...1, "dblclick <selector>")[0]
            return Request(method: "page.click", params: params)
        },
        Command(names: ["hover"], usage: "hover <selector>", summary: "Move the pointer over an element", group: .acting) { parser, _ in
            var params: [String: Any] = [:]
            try element(&parser, &params)
            params["selector"] = try positionals(&parser, 1...1, "hover <selector>")[0]
            return Request(method: "page.hover", params: params)
        },
        Command(names: ["fill"], usage: "fill <selector> <text>", summary: "Replace what's in a field with text, as typed", group: .acting) { parser, _ in
            var params: [String: Any] = [:]
            try element(&parser, &params)
            let values = try positionals(&parser, 1...2, "fill <selector> <text>")
            params["selector"] = values[0]
            params["text"] = values.count > 1 ? values[1] : ""
            return Request(method: "page.fill", params: params)
        },
        Command(names: ["type"], usage: "type [<selector>] <text> [--keys]",
                summary: "Type text where the caret is, or at the end of a field (--keys: a key press per character)", group: .acting) { parser, _ in
            var params: [String: Any] = ["keys": parser.flag("--keys")]
            try element(&parser, &params)
            let values = try positionals(&parser, 1...2, "type [<selector>] <text>")
            if values.count == 2 { params["selector"] = values[0] }
            params["text"] = values.last ?? ""
            return Request(method: "page.type", params: params)
        },
        Command(names: ["press", "key"], usage: "press <key>…", summary: "Press keys: Enter, Tab, Escape, ArrowDown, Meta+A, Shift+Tab…", group: .acting) { parser, _ in
            Request(method: "page.press", params: ["keys": try positionals(&parser, 1...50, "press <key>…")])
        },
        Command(names: ["select"], usage: "select <selector> <option>… [--index]",
                summary: "Choose options in a menu by value or label (--index: by position, from 0)", group: .acting) { parser, _ in
            var params: [String: Any] = ["index": parser.flag("--index")]
            try element(&parser, &params)
            let values = try positionals(&parser, 2...100, "select <selector> <option>…")
            params["selector"] = values[0]
            params["values"] = Array(values.dropFirst())
            return Request(method: "page.select", params: params)
        },
        Command(names: ["check"], usage: "check <selector>", summary: "Check a checkbox, radio button or switch", group: .acting) { parser, _ in
            var params: [String: Any] = ["checked": true]
            try element(&parser, &params)
            params["selector"] = try positionals(&parser, 1...1, "check <selector>")[0]
            return Request(method: "page.check", params: params)
        },
        Command(names: ["uncheck"], usage: "uncheck <selector>", summary: "Uncheck a checkbox or switch", group: .acting) { parser, _ in
            var params: [String: Any] = ["checked": false]
            try element(&parser, &params)
            params["selector"] = try positionals(&parser, 1...1, "uncheck <selector>")[0]
            return Request(method: "page.check", params: params)
        },
        Command(names: ["focus"], usage: "focus <selector>", summary: "Focus an element", group: .acting) { parser, _ in
            var params: [String: Any] = [:]
            try element(&parser, &params)
            params["selector"] = try positionals(&parser, 1...1, "focus <selector>")[0]
            return Request(method: "page.focus", params: params)
        },
        Command(names: ["scroll"], usage: "scroll [up|down|left|right|top|bottom] [<pixels>] [-s <selector>]",
                summary: "Scroll the page, or an element that scrolls", group: .acting, brief: "scroll [<direction>] [<pixels>]") { parser, _ in
            var params: [String: Any] = [:]
            if let selector = parser.option("-s", "--selector") { params["selector"] = selector }
            let values = try positionals(&parser, 0...2, "scroll [direction] [pixels]")
            if let direction = values.first { params["direction"] = direction }
            if values.count > 1 {
                guard let amount = Int(values[1]) else { throw CommandLineError.usage("Scroll by a number of pixels, not “\(values[1])”.") }
                params["amount"] = amount
            }
            return Request(method: "page.scroll", params: params)
        },
        Command(names: ["scrollintoview", "scrollto"], usage: "scrollintoview <selector>", summary: "Scroll an element into view", group: .acting) { parser, _ in
            var params: [String: Any] = [:]
            try element(&parser, &params)
            params["selector"] = try positionals(&parser, 1...1, "scrollintoview <selector>")[0]
            return Request(method: "page.scrollIntoView", params: params)
        },
        Command(names: ["eval"], usage: "eval <script|-> [--isolated]",
                summary: "Run JavaScript in the page and print its result (- reads the script from standard input)", group: .acting,
                details: """
                An expression gives its value (`eval document.title`); statements give what they return
                (`eval 'const n = document.links.length; return n'`). Promises are awaited. --isolated runs it
                out of the page's scripts' reach, in a world of Klar's own that shares the page's DOM.
                """) { parser, _ in
            let isolated = parser.flag("--isolated")
            let values = try positionals(&parser, 1...1, "eval <script>")
            var code = values[0]
            if code == "-" {
                code = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            }
            return Request(method: "page.eval", params: ["code": code, "isolated": isolated])
        },

        // Waiting and going places
        Command(names: ["wait"], usage: "wait [<selector>|<ms>] [--state visible|hidden|attached|detached] [--text T] [--url U] [--load] [--fn JS]",
                summary: "Wait for an element, text, an address, the page to load, a script to be true, or some time", group: .navigating,
                details: """
                wait @e5                       until it's visible (--state hidden: until it's gone)
                wait --text "Order placed"     until the page says it
                wait --url "*/checkout*"       until the address matches (* for anything, else a part of it)
                wait --load                    until the page has loaded
                wait --fn "window.ready"       until the script is true
                wait 500                       half a second
                10 seconds at most unless --timeout says otherwise.
                """) { parser, _ in
            var params: [String: Any] = ["load": parser.flag("--load")]
            if let state = parser.option("--state") { params["state"] = state }
            if let text = parser.option("--text") { params["text"] = text }
            if let url = parser.option("--url") { params["url"] = url }
            if let script = parser.option("--fn") { params["fn"] = script }
            if let value = try positionals(&parser, 0...1, "wait [<selector>|<ms>]").first {
                if let milliseconds = Int(value) { params["ms"] = milliseconds } else { params["selector"] = value }
            }
            return Request(method: "page.wait", params: params)
        },
        Command(names: ["navigate", "goto"], usage: "navigate <url|search> [--no-wait]",
                summary: "Load an address in the session's tab (the person's too, once it's the session's)", group: .navigating) { parser, _ in
            var params: [String: Any] = [:]
            if parser.flag("--no-wait") { params["wait"] = false }
            params["url"] = try positionals(&parser, 1...1, "navigate <url>")[0]
            return Request(method: "page.navigate", params: params)
        },
        Command(names: ["back"], usage: "back", summary: "Go back", group: .navigating) { parser, _ in
            _ = try positionals(&parser, 0...0, "back")
            return Request(method: "page.back")
        },
        Command(names: ["forward"], usage: "forward", summary: "Go forward", group: .navigating) { parser, _ in
            _ = try positionals(&parser, 0...0, "forward")
            return Request(method: "page.forward")
        },
        Command(names: ["reload"], usage: "reload [--hard]", summary: "Reload the page (--hard: without the cache)", group: .navigating) { parser, _ in
            let hard = parser.flag("--hard")
            _ = try positionals(&parser, 0...0, "reload")
            return Request(method: "page.reload", params: ["hard": hard])
        },
        Command(names: ["stop"], usage: "stop", summary: "Stop loading the page", group: .navigating) { parser, _ in
            _ = try positionals(&parser, 0...0, "stop")
            return Request(method: "page.stop")
        },
        Command(names: ["info", "url", "title"], usage: "info", summary: "The page's title and address", group: .navigating) { parser, _ in
            _ = try positionals(&parser, 0...0, "info")
            return Request(method: "page.info")
        },

        // Dialogs, files, console and network
        Command(names: ["dialog"], usage: "dialog [accept [<text>] | dismiss | policy [hold|accept|dismiss] [--text T]]",
                summary: "The dialog the page shows (alert, confirm, prompt, “Leave this page?”, a file chooser), and answer it", group: .activity,
                details: """
                dialog                 the dialog open in the tab, if any, and the session's policy
                dialog accept [text]   OK (a prompt gets the text, else its default); “Leave this page?”: leave
                dialog dismiss         Cancel; “Leave this page?”: stay; a file chooser: cancel
                dialog policy accept   answer dialogs in this session's tabs at once (accept or dismiss);
                                       hold (the default) waits for `dialog accept|dismiss`
                While a dialog waits, the page waits too: page commands fail with dialog_open until it's answered.
                Actions say when they open one. When control of the tab ends, a waiting dialog goes to the person.
                """, brief: "dialog [accept|dismiss|policy]") { parser, _ in
            let text = parser.option("--text")
            var values = try parser.positionals()
            guard let action = values.first?.lowercased() else { return Request(method: "dialog.info") }
            values.removeFirst()
            switch action {
            case "accept", "ok":
                guard values.count <= 1 else { throw CommandLineError.usage("Quote the prompt's text as one argument.") }
                var params: [String: Any] = [:]
                if let answer = values.first ?? text { params["text"] = answer }
                return Request(method: "dialog.accept", params: params)
            case "dismiss", "cancel":
                guard values.isEmpty else { throw CommandLineError.usage("dialog dismiss takes nothing more.") }
                return Request(method: "dialog.dismiss")
            case "policy":
                var params: [String: Any] = [:]
                if let policy = values.first { params["policy"] = policy }
                if let text { params["text"] = text }
                return Request(method: "dialog.policy", params: params)
            case "info", "show":
                return Request(method: "dialog.info")
            default:
                throw CommandLineError.usage("dialog takes accept, dismiss or policy.", remedy: "`\(CommandLineProtocol.commandName) help dialog`")
            }
        },
        Command(names: ["upload"], usage: "upload [<selector>] <file>… [--nth N]",
                summary: "Choose files for a file field or the button that asks for them (without a selector: the file chooser open)",
                group: .activity,
                details: """
                upload @e9 ~/Desktop/photo.jpg     the field (a hidden input[type=file] too) or the button that opens the chooser
                upload a.pdf b.pdf                 the file chooser the page has open (an action reported it)
                Only the files named, and only files that are there. Several only where the field takes several.
                """, brief: "upload [<selector>] <file>…") { parser, _ in
            var params: [String: Any] = [:]
            try element(&parser, &params)
            var values = try positionals(&parser, 1...200, "upload [<selector>] <file>…")
            // A first argument that's a file on disk is a file, not a selector
            let first = values[0]
            let firstIsFile = !first.hasPrefix("@") && FileManager.default.fileExists(atPath: KlarCLI.absolutePath(first))
            if !firstIsFile {
                guard values.count > 1 else {
                    throw CommandLineError("no_file", "There's no file at \(KlarCLI.absolutePath(first)).",
                                           remedy: "Usage: \(CommandLineProtocol.commandName) upload [<selector>] <file>…")
                }
                params["selector"] = values.removeFirst()
            }
            params["files"] = values.map(KlarCLI.absolutePath)
            return Request(method: "page.upload", params: params)
        },
        Command(names: ["downloads"], usage: "downloads [--limit N]", summary: "Klar's downloads, newest first, with where each went", group: .activity) { parser, _ in
            var params: [String: Any] = [:]
            if let limit = try parser.int("--limit", "-n") { params["limit"] = limit }
            _ = try positionals(&parser, 0...0, "downloads")
            return Request(method: "downloads.list", params: params)
        },
        Command(names: ["download"], usage: "download <selector|url> [--path P] [--nth N]",
                summary: "Click what downloads a file, or download an address, wait for it, and print where it went", group: .activity,
                details: """
                download @e4                       click it and wait for the download it starts
                download https://x.com/a.zip       download the address with the tab's sign-ins (a relative one: the page's)
                --path ~/Desktop/                  put it there (a folder, or a file name); never replaces a file
                Waits up to 5 minutes unless --timeout says otherwise.
                """, brief: "download <selector|url>") { parser, _ in
            var params: [String: Any] = [:]
            if let path = parser.option("--path", "-p") { params["path"] = KlarCLI.absolutePath(path) }
            if let url = parser.option("--url") { params["url"] = url }
            try element(&parser, &params)
            let values = try positionals(&parser, params["url"] == nil ? 1...1 : 0...0, "download <selector|url>")
            if let target = values.first {
                if target.contains("://") { params["url"] = target } else { params["selector"] = target }
            }
            return Request(method: "page.download", params: params)
        },
        Command(names: ["console"], usage: "console [--level debug|log|warn|error] [--filter T] [--limit N] [--follow] [--clear]",
                summary: "The page's console messages and errors, since a program began controlling the tab", group: .activity,
                details: """
                --level warn     warnings and errors only (each level and those above it)
                --filter T       messages containing T
                --follow         keep printing new ones until interrupted or --timeout (`--timeout 30s`)
                --clear          forget what's recorded so far
                Recorded from when a program begins acting in the tab until a minute after its last command.
                """) { parser, _ in
            var params: [String: Any] = ["clear": parser.flag("--clear")]
            let follows = parser.flag("-f", "--follow")
            if let level = parser.option("--level", "-l") { params["level"] = level }
            if let filter = parser.option("--filter") { params["filter"] = filter }
            if let limit = try parser.int("--limit", "-n") { params["limit"] = limit }
            _ = try positionals(&parser, 0...0, "console")
            return Request(method: "page.console", params: params, follows: follows)
        },
        Command(names: ["errors"], usage: "errors [--limit N] [--follow]",
                summary: "The page's uncaught errors and unhandled promise rejections, with their stacks", group: .activity) { parser, _ in
            var params: [String: Any] = [:]
            let follows = parser.flag("-f", "--follow")
            if let limit = try parser.int("--limit", "-n") { params["limit"] = limit }
            _ = try positionals(&parser, 0...0, "errors")
            return Request(method: "page.errors", params: params, follows: follows)
        },
        Command(names: ["network", "requests"],
                usage: "network [wait <pattern>] [--filter P] [--type fetch,xhr…] [--method M] [--status N] [--failed] [--limit N] [--follow] [--clear]",
                summary: "The requests the page made, with status, type and timing (or wait for one)", group: .activity,
                details: """
                network                        the page's requests since a program began controlling the tab
                network --filter "*/api/*"     those whose address matches (* for anything, else a part of it)
                network --type fetch,xhr       by type: document, script, stylesheet, image, font, media, fetch, xhr…
                network --failed               failed ones and those answered 400 or more
                network --follow               keep printing requests as they finish, until interrupted or --timeout
                network wait "/api/save"       until a request like it finishes (since your previous command in the
                                               tab, so `click` then `network wait` doesn't miss a quick one);
                                               --status 200, --method POST narrow it
                No headers or bodies: addresses, status, type, size and timing only.
                """, brief: "network [wait <pattern>]") { parser, _ in
            var params: [String: Any] = ["clear": parser.flag("--clear"), "failed": parser.flag("--failed")]
            let follows = parser.flag("-f", "--follow")
            if let filter = parser.option("--filter") { params["filter"] = filter }
            if let type = parser.option("--type") { params["type"] = type }
            if let method = parser.option("--method") { params["method"] = method }
            if let status = try parser.int("--status") { params["status"] = status }
            if let limit = try parser.int("--limit", "-n") { params["limit"] = limit }
            let values = try positionals(&parser, 0...2, "network [wait <pattern>]")
            if values.first == "wait" {
                guard values.count == 2 else { throw CommandLineError.usage("Name the address to wait for: network wait <pattern>") }
                params["pattern"] = values[1]
                for key in ["filter", "clear", "limit"] { params.removeValue(forKey: key) }
                return Request(method: "page.networkWait", params: params)
            }
            if let pattern = values.first {
                guard values.count == 1 else { throw CommandLineError.usage("network takes one pattern, or wait <pattern>.") }
                params["filter"] = pattern
            }
            return Request(method: "page.network", params: params, follows: follows)
        },

        // Cookies, storage and sign-ins
        Command(names: ["cookies", "cookie"],
                usage: "cookies [get <name> | set <name> <value> | clear [<name>]] [--domain D] [--values]",
                summary: "The cookies of the page's site (values only when asked); get, set or clear them", group: .storage,
                details: """
                cookies                      the site's cookies: name, domain, path, expiry, flags, size, no values
                cookies --values             with their values (sign-in secrets: only when you need them)
                cookies get <name>           one cookie's value
                cookies set <name> <value>   for the page's host (`-` reads the value from standard input);
                                             --domain .example.com for its subdomains too, --path /, --secure,
                                             --http-only, --same-site Strict|Lax|None, --expires 30d|12h|<seconds since 1970>
                cookies clear [<name>]       delete the site's cookies (or those named): signs out of it in every tab
                The site is the page's (gist.github.com: github.com and its subdomains); --domain names another.
                The cookies are the tab's profile's: every tab of its space shares them.
                """, brief: "cookies [get|set|clear]") { parser, _ in
            var params: [String: Any] = [:]
            if let domain = parser.option("--domain") { params["domain"] = domain }
            let showValues = parser.flag("--values")
            let path = parser.option("--path")
            let expires = parser.option("--expires")
            let secure = parser.flag("--secure")
            let httpOnly = parser.flag("--http-only", "--httponly")
            let sameSite = parser.option("--same-site", "--samesite")
            var values = try parser.positionals()
            let action = values.first?.lowercased() ?? "list"
            if !values.isEmpty { values.removeFirst() }
            switch action {
            case "list", "ls":
                guard values.isEmpty else { throw CommandLineError.usage("cookies list takes no more arguments.") }
                params["values"] = showValues
                return Request(method: "cookies.list", params: params)
            case "get":
                guard values.count == 1 else { throw CommandLineError.usage("Name one cookie: cookies get <name>") }
                params["name"] = values[0]
                return Request(method: "cookies.get", params: params)
            case "set":
                guard values.count == 2 else {
                    throw CommandLineError.usage("cookies set takes a name and a value.", remedy: "Usage: \(CommandLineProtocol.commandName) cookies set <name> <value>")
                }
                params["name"] = values[0]
                params["value"] = values[1] == "-" ? standardInputLine() : values[1]
                if let path { params["path"] = path }
                if let expires { params["expires"] = try expiry(expires) }
                if secure { params["secure"] = true }
                if httpOnly { params["httpOnly"] = true }
                if let sameSite {
                    guard let policy = ["strict": "Strict", "lax": "Lax", "none": "None"][sameSite.lowercased()] else {
                        throw CommandLineError.usage("--same-site takes Strict, Lax or None.")
                    }
                    params["sameSite"] = policy
                }
                return Request(method: "cookies.set", params: params)
            case "clear", "delete", "remove", "rm":
                guard values.count <= 1 else { throw CommandLineError.usage("cookies clear takes one name at most.") }
                if let name = values.first { params["name"] = name }
                return Request(method: "cookies.clear", params: params)
            default:
                throw CommandLineError.usage("cookies takes get, set or clear.", remedy: "`\(CommandLineProtocol.commandName) help cookies`")
            }
        },
        Command(names: ["storage"], usage: "storage <local|session> [get [<key>] | set <key> <value> | remove <key> | clear]",
                summary: "The page's localStorage or sessionStorage; get, set, remove or clear keys", group: .storage,
                details: """
                storage local                every key and value in the page's localStorage
                storage local get <key>      one key's value (whole)
                storage local set <key> <v>  set it (`-` reads the value from standard input)
                storage session remove <key> remove a key from sessionStorage
                storage local clear          empty it
                The page's own origin's storage, as its scripts see it.
                """, brief: "storage <local|session> […]") { parser, _ in
            var values = try positionals(&parser, 1...4, "storage <local|session> [get|set|remove|clear]")
            let kind = values.removeFirst().lowercased()
            guard kind == "local" || kind == "session" else {
                throw CommandLineError.usage("storage takes local or session first.", remedy: "Usage: \(CommandLineProtocol.commandName) storage local [get <key>]")
            }
            var params: [String: Any] = ["kind": kind]
            let action = values.first?.lowercased() ?? "get"
            if !values.isEmpty { values.removeFirst() }
            switch (action, values.count) {
            case ("get", 0), ("list", 0):
                return Request(method: "storage.get", params: params)
            case ("get", 1):
                params["key"] = values[0]
                return Request(method: "storage.get", params: params)
            case ("set", 2):
                params["key"] = values[0]
                params["value"] = values[1] == "-" ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) : values[1]
                return Request(method: "storage.set", params: params)
            case ("remove", 1), ("delete", 1), ("rm", 1):
                params["key"] = values[0]
                return Request(method: "storage.remove", params: params)
            case ("clear", 0):
                return Request(method: "storage.clear", params: params)
            default:
                throw CommandLineError.usage("That isn't a storage command.", remedy: "`\(CommandLineProtocol.commandName) help storage`")
            }
        },
        Command(names: ["state"], usage: "state <save|load> <file> [--domain D]",
                summary: "Save the site's sign-ins (cookies and localStorage) to a file, or load them to sign in again", group: .storage,
                details: """
                state save gh.json           the site's cookies and the page's localStorage (Playwright's storageState
                                             format), written by Klar, readable only by you; prints counts, not values
                state save gh.json --domain github.com    another site's
                state load gh.json           into the session's tab's profile (else the space in front's); then
                                             `open` or `reload` the site
                Saving needs the session's tab (`open`, or `tab t3` for one of the person's). The file holds sign-ins:
                keep it out of repositories and don't print it. Saving again replaces a saved state, never another file.
                """, brief: "state <save|load> <file>") { parser, _ in
            var params: [String: Any] = [:]
            if let domain = parser.option("--domain") { params["domain"] = domain }
            let values = try positionals(&parser, 2...2, "state <save|load> <file>")
            params["path"] = KlarCLI.absolutePath(values[1])
            switch values[0].lowercased() {
            case "save":
                return Request(method: "state.save", params: params)
            case "load":
                guard params["domain"] == nil else { throw CommandLineError.usage("state load loads every site in the file: it takes no --domain.") }
                return Request(method: "state.load", params: params)
            default:
                throw CommandLineError.usage("state takes save or load.", remedy: "Usage: \(CommandLineProtocol.commandName) state <save|load> <file>")
            }
        },

        Command(names: ["signin", "login"], usage: "signin [--account <username>] [--code] [--submit]",
                summary: "Sign in with the person's saved account, or a verification code, without seeing the password", group: .storage,
                details: """
                signin                       fill the page's sign-in form: the only account saved for the site, or the
                                             one typed in the form (`accounts` lists them)
                signin --account me@x.com    that account
                signin --submit              and press Return to send the form
                signin --code                a verification code from the Passwords app (or Messages or Mail); a page
                                             that only asks for a code gets one without --code
                Klar fills the password or code itself: it never reaches the command. The person allows each site and
                account the first time, with Touch ID, so that sign-in waits for them (they can take it back in Settings).
                On a sign-in's first step (a username field alone) it fills the username: run it again for the password.
                While a password or code Klar filled is in the page, eval, wait --fn, cdp, screenshot, pdf and
                get html|attr are refused there: send the form first. It's refused in a page you ran scripts in
                (eval, wait --fn, cdp): reload it, then sign in first.
                """, brief: "signin [--account A] [--code]") { parser, _ in
            var params: [String: Any] = [:]
            if let account = parser.option("--account") { params["account"] = account }
            if parser.flag("--code") { params["code"] = true }
            if parser.flag("--submit") { params["submit"] = true }
            _ = try positionals(&parser, 0...0, "signin [--account <username>] [--code] [--submit]")
            return Request(method: "page.signin", params: params)
        },
        Command(names: ["accounts"], usage: "accounts",
                summary: "The usernames saved for the page's site (never passwords)", group: .storage) { parser, _ in
            _ = try positionals(&parser, 0...0, "accounts")
            return Request(method: "accounts.list")
        },

        // Pictures
        Command(names: ["screenshot"], usage: "screenshot [<path>] [-s <selector>] [--format png|jpeg] [--quality N]",
                summary: "Save a picture of what the tab shows, or of an element (to a temporary file without a path)", group: .pictures) { parser, _ in
            var params: [String: Any] = [:]
            if let selector = parser.option("-s", "--selector") { params["selector"] = selector }
            if let format = parser.option("--format") { params["format"] = format }
            if let quality = try parser.int("--quality") { params["quality"] = quality }
            try element(&parser, &params)
            let values = try positionals(&parser, 0...1, "screenshot [<path>]")
            let jpeg = ["jpeg", "jpg"].contains((params["format"] as? String)?.lowercased() ?? "")
                || values.first.map { $0.lowercased().hasSuffix(".jpg") || $0.lowercased().hasSuffix(".jpeg") } == true
            if jpeg { params["format"] = "jpeg" }
            return Request(method: "page.screenshot", params: params,
                           savesFile: values.first ?? defaultFile("screenshot", jpeg ? "jpg" : "png"))
        },
        Command(names: ["pdf"], usage: "pdf [<path>]", summary: "Save the page as a PDF", group: .pictures) { parser, _ in
            let values = try positionals(&parser, 0...1, "pdf [<path>]")
            return Request(method: "page.pdf", savesFile: values.first ?? defaultFile("page", "pdf"))
        },

        // Scripts, flows, userscripts and DevTools
        Command(names: ["cdp"], usage: "cdp <Domain.method> [<json>|-] [--follow] | cdp events [--filter Page.*] [--limit N] [--follow] [--full] [--clear]",
                summary: "Send a Chrome DevTools Protocol command to the tab, or read its events", group: .automation,
                details: """
                cdp Runtime.evaluate '{"expression":"document.title","returnByValue":true}'
                cdp Page.enable --follow       send, then print its events as they come (Ctrl-C or --timeout to stop)
                cdp events --filter 'Page.*'   the events so far
                The session's DevTools session in the tab keeps what it's given (domains, worlds, bindings,
                scripts for new documents) while the tab is controlled: a minute after the last command.
                Klar answers a subset with WebKit, in the main frame only: Runtime (evaluate, callFunctionOn,
                getProperties, releaseObject, addBinding), Page (navigate, reload, stopLoading, captureScreenshot,
                getFrameTree, getLayoutMetrics, createIsolatedWorld, addScriptToEvaluateOnNewDocument,
                getNavigationHistory, navigateToHistoryEntry), DOM by objectId (getContentQuads, getBoxModel,
                scrollIntoViewIfNeeded, describeNode, resolveNode, getNodeForLocation, getDocument), Input
                (dispatchMouseEvent, dispatchKeyEvent, insertText), Target.getTargetInfo and Browser.getVersion.
                """, brief: "cdp <Domain.method> [<json>] | cdp events") { parser, _ in
            let follows = parser.flag("-f", "--follow")
            var params: [String: Any] = [:]
            if let filter = parser.option("--filter") { params["filter"] = filter }
            if let limit = try parser.int("--limit") { params["limit"] = limit }
            let full = parser.flag("--full")
            let clear = parser.flag("--clear")
            let values = try positionals(&parser, 1...2, "cdp <Domain.method> [<json>]")
            if values[0] == "events" {
                guard values.count == 1 else { throw CommandLineError.usage("cdp events takes no other arguments.") }
                if full { params["full"] = true }
                if clear { params["clear"] = true }
                return Request(method: "cdp.events", params: params, follows: follows)
            }
            let method = values[0]
            guard method.split(separator: ".").count == 2 else {
                throw CommandLineError.usage("“\(method)” isn't a DevTools command: name one as Domain.method (Runtime.evaluate).")
            }
            var send: [String: Any] = ["method": method]
            if values.count == 2 {
                let text = values[1] == "-" ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) : values[1]
                guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                    throw CommandLineError.usage("The parameters aren't a JSON object: \(text)")
                }
                send["params"] = object
            }
            var request = Request(method: "cdp.send", params: send, follows: follows)
            if follows { request.followMethod = "cdp.events" }
            return request
        },

        Command(names: ["userscript", "userscripts"],
                usage: "userscript [list | add <file|url|-> [--disabled] | show <script> [--source] | remove <script> | enable <script> | disable <script>]",
                summary: "Add, list and switch userscripts, which run in the pages they match", group: .automation,
                details: """
                userscript add wider.user.js       add a script (or a new version of one): Klar asks the person first
                userscript add https://…/x.user.js  from the web
                userscript list                    each with whether it's on and where it runs
                userscript disable <script>        switch it off (enable asks the person again)
                A userscript is JavaScript with a // ==UserScript== header: @name, @match https://example.com/*
                (or @include globs), @exclude, @run-at document-start|document-end|document-idle, @noframes,
                @inject-into page|content, @grant GM_addStyle, GM_setValue/getValue/deleteValue/listValues (kept
                by Klar), GM_info, unsafeWindow. It runs in every tab that isn't private, from each matching
                page's next load; Settings › General lists them too. Kept in Klar's support folder (Userscripts).
                """, brief: "userscript [list|add|show|remove|enable|disable]") { parser, _ in
            let disabled = parser.flag("--disabled")
            let showsSource = parser.flag("--source")
            var values = try positionals(&parser, 0...2, "userscript [list|add <file|url>|show|remove|enable|disable <script>]")
            let action = values.isEmpty ? "list" : values.removeFirst()
            switch action {
            case "list", "ls":
                guard values.isEmpty else { throw CommandLineError.usage("userscript list takes no arguments.") }
                return Request(method: "userscripts.list")
            case "add", "install", "update":
                guard let place = values.first else { throw CommandLineError.usage("Name the script's file or address: userscript add <file|url>") }
                var params: [String: Any] = ["source": try userscriptSource(place)]
                if place.hasPrefix("https://") || place.hasPrefix("http://") { params["url"] = place }
                if disabled { params["enabled"] = false }
                return Request(method: "userscripts.add", params: params)
            case "show", "remove", "rm", "enable", "disable":
                guard let name = values.first else { throw CommandLineError.usage("Name the userscript: userscript \(action) <script>") }
                let method = action == "rm" ? "userscripts.remove" : "userscripts." + action
                var params: [String: Any] = ["script": name]
                if action == "show", showsSource { params["source"] = true }
                return Request(method: method, params: params)
            default:
                throw CommandLineError.usage("userscript takes list, add, show, remove, enable or disable.")
            }
        },

        // Events and hooks
        Command(names: ["events"], usage: "events [<type>] [--type T,…] [--match M]… [--limit N] [--follow]",
                summary: "What happens in Klar, as JSON lines: tabs opened, closed, navigated, loaded; downloads, dialogs, control", group: .events,
                details: """
                events --follow                     print events as they happen, until interrupted, --timeout or Command Line turning off
                events tab.loaded --match github.com  only pages loading on GitHub (a bare --match is part of the url, or a glob)
                --type tab.*,download.finished      several types; tab or tab.* takes all of a kind
                --match tab=t3 --match url=*/login*  field=pattern, every one must hold
                --limit N                           without --follow, the newest N (50 unless given); with it, N from before too
                Each line is one event: {"id","type","time", and its fields}. Text from pages (urls, titles) is marked as
                untrusted when the output isn't a terminal: --no-content-boundaries for a program reading the lines (jq).
                Events (never a private tab's):
                \(CommandLineEventFilter.types.map { "  " + $0.name.padding(toLength: 18, withPad: " ", startingAt: 0) + $0.summary }.joined(separator: "\n"))
                """, brief: "events [--type T] [--match M] [--follow]") { parser, _ in
            let follows = parser.flag("-f", "--follow")
            var types = parser.options("--type")
            let matches = parser.options("--match", "-m")
            var params: [String: Any] = [:]
            if let limit = try parser.int("--limit", "-n") {
                params["limit"] = limit
            } else if follows {
                // From now on
                params["limit"] = 0
            }
            types += try positionals(&parser, 0...1, "events [<type>] [--type T] [--match M] [--follow]")
            if !types.isEmpty { params["type"] = types }
            if !matches.isEmpty { params["match"] = matches }
            return Request(method: "events.list", params: params, follows: follows)
        },
        Command(names: ["on"], usage: "on <event> [--match M]… -- <program> [<arg>…]",
                summary: "Run a program for each matching event, the event as a line of JSON on its standard input", group: .events,
                details: """
                on download.finished -- /usr/bin/say "Download finished"
                on tab.loaded --match github.com -- ./notify.sh
                on 'tab.*' -- logger -t klar           every tab event, into the system log
                Klar asks the person before adding it. Hooks are kept across launches and run only while Settings ›
                General › Command Line is on, in the folder `on` ran in, with this shell's PATH, and KLAR_EVENT,
                KLAR_EVENT_ID, KLAR_HOOK and KLAR_SESSION (hook-<id>: `klar` commands it runs have a session of their
                own). One run at a time per hook, 60 s at most; what it writes goes to its log (`klar hooks log <id>`).
                The event's urls and titles come from pages: don't run what they say.
                Events: \(CommandLineEventFilter.types.map(\.name).joined(separator: ", "))
                """, brief: "on <event> -- <program>") { parser, _ in
            let matches = parser.options("--match", "-m")
            let command = parser.takeTail()
            let values = try positionals(&parser, 1...1, "on <event> [--match M] -- <program> [<arg>…]")
            guard let program = command.first, !program.isEmpty else {
                throw CommandLineError.usage("Name the program after --: on \(values[0]) -- <program> [<arg>…]")
            }
            let unknown = CommandLineEventFilter.unknownTypes(in: values)
            guard unknown.isEmpty else {
                throw CommandLineError.usage("No events are “\(unknown.joined(separator: "”, “"))”.",
                                             remedy: "Events: " + CommandLineEventFilter.types.map(\.name).joined(separator: ", "))
            }
            var params: [String: Any] = [
                "event": values[0],
                "program": try executablePath(program),
                "arguments": Array(command.dropFirst()),
                "directory": FileManager.default.currentDirectoryPath,
            ]
            if !matches.isEmpty { params["match"] = matches }
            if let path = ProcessInfo.processInfo.environment["PATH"], !path.isEmpty { params["path"] = path }
            return Request(method: "hooks.add", params: params)
        },
        Command(names: ["hooks", "hook"], usage: "hooks [list | remove <id>…|all | log <id> [--lines N]]",
                summary: "List and remove the programs Klar runs for its events, and read what they wrote", group: .events,
                details: """
                hooks                  each with its events, program, runs and how its last run ended
                hooks remove h2        remove one (all: every one), its log too
                hooks log h1           the newest lines it wrote, each run headed by its event
                """, brief: "hooks [list|remove|log]") { parser, _ in
            let lines = try parser.int("--lines", "-n")
            var values = try positionals(&parser, 0...16, "hooks [list | remove <id>…|all | log <id>]")
            let action = values.isEmpty ? "list" : values.removeFirst()
            switch action {
            case "list", "ls":
                guard values.isEmpty else { throw CommandLineError.usage("hooks list takes no arguments.") }
                return Request(method: "hooks.list")
            case "remove", "rm", "delete":
                guard !values.isEmpty else { throw CommandLineError.usage("Name the hooks: hooks remove <id>… (or all)") }
                return Request(method: "hooks.remove", params: ["hooks": values])
            case "log", "logs":
                guard values.count == 1 else { throw CommandLineError.usage("Name one hook: hooks log <id>") }
                var params: [String: Any] = ["hook": values[0]]
                if let lines { params["lines"] = lines }
                return Request(method: "hooks.log", params: params)
            default:
                throw CommandLineError.usage("hooks takes list, remove or log.")
            }
        },

        // More
        Command(names: ["config", "settings"], usage: "config [list | get <key> | set <key> <value>]",
                summary: "Read Klar's settings, and change the ones programs may", group: .more,
                details: """
                config                          the settings programs can reach, with their values
                config get appearance.mode      one, with what it does and the values it takes
                config set appearance.mode Dark
                Some changes ask the person first (privacy, passwords, history, iCloud, tab closing, developer
                tools), and some settings only they change (the download folder, the Ollama and custom search
                addresses). Only change settings the person asked you to.
                """, brief: "config [get|set]") { parser, _ in
            var values = try positionals(&parser, 0...3, "config [list | get <key> | set <key> <value>]")
            let action = values.isEmpty ? "list" : values.removeFirst()
            switch (action.lowercased(), values.count) {
            case ("list", 0), ("ls", 0):
                return Request(method: "config.list")
            case ("get", 1):
                return Request(method: "config.get", params: ["key": values[0]])
            case ("set", 2):
                return Request(method: "config.set", params: ["key": values[0], "value": values[1]])
            case (_, 0) where action.contains("."):
                return Request(method: "config.get", params: ["key": action])
            default:
                throw CommandLineError.usage("config takes list, get <key> or set <key> <value>.",
                                             remedy: "`\(CommandLineProtocol.commandName) help config`")
            }
        },
        Command(names: ["status"], usage: "status", summary: "Klar's version and windows, and this session", group: .more) { parser, _ in
            _ = try positionals(&parser, 0...0, "status")
            return Request(method: "klar.status")
        },
        Command(names: ["methods"], usage: "methods [<prefix>|<method>]",
                summary: "List the methods Klar answers, for `call` (a method's name: what it takes)", group: .more,
                brief: "methods [<method>]") { parser, _ in
            let values = try positionals(&parser, 0...1, "methods [<prefix>|<method>]")
            return Request(method: "methods", params: values.first.map { ["name": $0] } ?? [:])
        },
    ]

    // MARK: - Local commands

    typealias LocalCommand = @Sendable (inout [String], inout KlarCLI.GlobalOptions) throws -> Int32

    static let local: [String: LocalCommand] = [
        "batch": { arguments, options in try batch(arguments, options: &options) },
        "call": { arguments, options in try call(arguments, options: &options) },
        "notes": { arguments, options in try KlarCLINotes.run(arguments, options: &options) },
        "skills": { arguments, options in try KlarCLISkill.run(arguments, options: options) },
        "mcp": { arguments, options in try KlarMCP.run(arguments, options: options) },
        "script": { arguments, options in try KlarCLIScript.run(arguments, options: &options) },
        "record": { arguments, options in try KlarCLIFlows.record(arguments, options: &options) },
        "flow": { arguments, options in try KlarCLIFlows.flow(arguments, options: &options) },
    ]

    private static let localHelp: [(usage: String, brief: String, summary: String, group: Group)] = [
        ("batch [--bail] [<command>…]", "batch [<command>…]",
         "Run commands one after another, from the arguments or a line each on standard input", .more),
        ("call <method> [<json>|-]", "call <method> [<json>]",
         "Call one of Klar's methods with parameters as JSON (`methods <method>` shows what it takes)", .more),
        ("mcp [install|remove|status|config] [--agent claude-code|codex] [--project]", "mcp [install|status]",
         "Serve Klar's methods as MCP tools on standard input and output, or add that server to an agent", .more),
        ("notes [add <text> | remove <n> | clear | --all] [--site S]", "notes [add|remove|clear]", "Notes you keep about a site, for next time", .more),
        ("skills [install|remove|status|show] [--agent claude-code|codex|general] [--project]", "skills [install|status]",
         "Teach a coding agent to use this command", .more),
        (KlarCLIScript.usage, "script <file.js>",
         "Run JavaScript that drives the page step by step (page.goto, page.click, page.fill…)", .automation),
        (KlarCLIFlows.recordUsage, "record [start|stop|status]",
         "Record what the person does in the tab as a flow to run again", .automation),
        (KlarCLIFlows.flowUsage, "flow [list|show|run|remove]", "List, show and run recorded flows", .automation),
    ]

    /// More for `klar help <command>` about a local command
    private static let localDetails: [String: String] = [
        "script": """
        The script is the body of an async function: `await` and `return` work, and what it returns is printed.
        Each call waits for Klar and gives its value, or throws an Error with .code and .remedy.

          page.goto(url)                 load it in the session's tab (opens one if it has none)
          page.snapshot({interactive})   text, with refs to act on: page.click('@e3')
          page.click(s) .dblclick(s) .hover(s) .fill(s, text) .type([s,] text) .press('Enter', 'Meta+A')
          page.select(s, ...options) .check(s) .uncheck(s) .focus(s) .scroll('down') .scrollIntoView(s)
          page.text([s]) .read() .links([pattern]) .get(what, s) .is(state, s) .count(s) .info() .url() .title()
          page.wait(s | ms | {text, url, fn, load}) .waitForText(t) .waitForURL(u) .back() .forward() .reload()
          page.eval(code | fn, ...args)  run in the page; a function is called with the arguments (JSON)
          page.screenshot([path]) .pdf([path]) → the file's path; .console() .errors() .network() .cdp(method, params)
          page.upload(s, ...files) .download(s | url) .dialog() .acceptDialog([text]) .dismissDialog()
          tabs.open(url) → a page of a new tab; tabs.list(), tabs.use(page), tabs.close(page)
          klar.call(method, params) → its data; klar.run('snapshot -i') → its text
          console.log(...), sleep(ms), assert(value, message), args, file.write(path, text)

        Actions skip the report of what changed unless given {changes: true}. Selectors are as for the
        commands (@e3, CSS, text=…, role=button[name="…"], label=…). It runs in the command's process, with
        nothing but this API: no network, no files but what it writes. The session and -t apply to `page`.
        """,
        "record": """
          record start [<name>]   record the session's tab (or -t's, else the tab in front): it's shown, and its bar
                                  says it's recording; the person does what the flow should do
          record stop [<name>]    end it and save the flow (named after the site and time unless named)
          record start --wait     wait until the person presses Stop on the tab's bar (or --timeout), then save
          record status | cancel  what's being recorded; drop a recording without saving it
        Recorded: clicks, what's typed once a field is done, menu choices, checkboxes, Enter and Escape, and
        addresses loaded without a click. Each element by a selector that finds it on a later visit (a test ID,
        its role and name, its label…). Passwords, one-time codes and card numbers aren't kept: the step names a
        variable (${password}) for `flow run --var password=…`.
        """,
        "flow": """
          flow list                    the saved flows
          flow show <flow> [--script]  its steps, or the flow as a `script` to change by hand
          flow run <flow|file.json>    do it again: each step waits for its element (--timeout, 15 s) first
            --var name=value           a variable's value (name=- reads it from standard input)
            --slow <ms>                wait between steps
          flow remove <flow>
        Flows are JSON in Klar's support folder (CommandLine/Flows), readable only by you: edit a step's
        selector there, or put ${name} in a value or address to make it a variable.
        """,
    ]

    /// Runs commands over one connection, stopping at the first failure
    /// with `--bail`
    private static func batch(_ arguments: [String], options: inout KlarCLI.GlobalOptions) throws -> Int32 {
        var parser = ArgumentParser(arguments)
        let bails = parser.flag("--bail")
        var lines = try parser.positionals()
        if lines.isEmpty {
            let input = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            lines = input.components(separatedBy: .newlines)
        }
        let commands = try lines.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            .map { try ArgumentParser.split($0) }
        guard !commands.isEmpty else { throw CommandLineError.usage("No commands to run.", remedy: "`klar batch \"open example.com\" \"snapshot -i\"`") }
        let connection = try KlarCLI.Connection.open(launching: options.launches)
        var status: Int32 = 0
        for (index, words) in commands.enumerated() {
            var words = words
            if words.first == CommandLineProtocol.commandName || words.first == "klar" { words.removeFirst() }
            if !options.json { print("[\(index + 1)/\(commands.count)] \(words.joined(separator: " "))") }
            var lineOptions = options
            let result: Int32
            do {
                try lineOptions.apply(&words)
                guard words.first != "batch" else { throw CommandLineError.usage("A batch can't run another batch.") }
                result = try KlarCLI.runCommand(words, options: &lineOptions, connection: connection)
            } catch let error as CommandLineError {
                KlarCLI.printError(error, json: options.json, boundaries: lineOptions.boundaries)
                result = error.code == "usage" ? KlarCLI.Exit.usage : KlarCLI.Exit.failed
            }
            if result != 0 {
                status = KlarCLI.Exit.failed
                if bails {
                    if !options.json { KlarCLI.printStandardError("Stopped: \(commands.count - index - 1) command(s) not run.") }
                    break
                }
            }
        }
        return status
    }

    private static func call(_ arguments: [String], options: inout KlarCLI.GlobalOptions) throws -> Int32 {
        var parser = ArgumentParser(arguments)
        let values = try parser.positionals()
        guard let method = values.first, values.count <= 2 else {
            throw CommandLineError.usage("Usage: \(CommandLineProtocol.commandName) call <method> [<json>|-]", remedy: "`klar methods` lists them.")
        }
        var params: [String: Any] = [:]
        if values.count == 2 {
            let text = values[1] == "-" ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) : values[1]
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                throw CommandLineError.usage("The parameters aren't a JSON object: \(text)")
            }
            params = object
        }
        var request = Request(method: method, params: params)
        if let tab = options.tab, request.params["tab"] == nil { request.params["tab"] = tab }
        if let timeout = options.timeout, request.params["timeout"] == nil { request.params["timeout"] = timeout }
        let connection = try KlarCLI.Connection.open(launching: options.launches)
        let response = try connection.ask(method, params: request.params, options: options)
        return KlarCLI.output(response, request: request, options: options)
    }

    // MARK: - Help

    static func help(for name: String?) -> String {
        let command = CommandLineProtocol.commandName
        if let name {
            if let found = Self.command(named: name) {
                var lines = ["Usage: \(command) \(found.usage)", "", found.summary + "."]
                if !found.details.isEmpty { lines += ["", found.details] }
                if found.names.count > 1 { lines += ["", "Also: " + found.names.dropFirst().joined(separator: ", ")] }
                return lines.joined(separator: "\n")
            }
            if let found = localHelp.first(where: { $0.usage.hasPrefix(name + " ") || $0.usage == name }) {
                return "Usage: \(command) \(found.usage)\n\n\(found.summary)." + (localDetails[name].map { "\n\n" + $0 } ?? "")
            }
            return "“\(name)” isn't a command. `\(command) help` lists them."
        }
        var lines = [
            "\(command): control Klar from the command line, in the person's own browser.",
            "",
            "  \(command) open example.com        load a page in this session's tab (opened in the background)",
            "  \(command) snapshot -i             its controls, each with a ref",
            "  \(command) click @e3               act on them",
            "  \(command) snapshot -i --diff      see what changed",
            "",
        ]
        // The usage without its options: "click <selector>"
        func brief(_ command: Command) -> String {
            if let brief = command.brief { return brief }
            guard let range = command.usage.range(of: " [-") else { return command.usage }
            return String(command.usage[..<range.lowerBound])
        }
        let width = (all.map { brief($0).count } + localHelp.map(\.brief.count)).max() ?? 30
        func row(_ usage: String, _ summary: String) -> String {
            "  " + usage.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + summary
        }
        for group in Group.allCases {
            lines.append(group.rawValue + ":")
            lines += all.filter { $0.group == group }.map { row(brief($0), $0.summary) }
            lines += localHelp.filter { $0.group == group }.map { row($0.brief, $0.summary) }
            lines.append("")
        }
        lines += [
            "Options for any command:",
            "  -t, --tab <tab>            act on this tab (a handle from `tabs`, or `active`) instead of the session's",
            "  --session <name>           whose tab: each session has its own (default: $KLAR_SESSION, or the agent's)",
            "  --json                     answer as JSON: {\"success\", \"data\", \"error\"}",
            "  --timeout <time>           how long to wait (10s, 500ms, 2m)",
            "  -o, --out <file>           write the answer to a file",
            "  --no-changes               don't report what an action changed on the page",
            "  --max-output <n>           cut text longer than n characters (12,000 when not a terminal)",
            "  --full-output              never cut it",
            "  --no-content-boundaries    don't mark text from pages (marked when not a terminal)",
            "  --no-launch                fail rather than open Klar",
            "",
            "Selectors: a ref from a snapshot (@e12), CSS, text=…, role=button[name=\"…\"], label=…, placeholder=…,",
            "testid=…, alt=…, title=…, or XPath (//…). `\(command) help <command>` says more about one.",
            "Klar must allow it: Settings › General › Command Line. A tab a program acts in says so, with Stop.",
        ]
        return lines.joined(separator: "\n")
    }
}

/// Notes about sites, kept by the command for the agents that use it: what
/// worked, where things are. In the command's folder, by site.
nonisolated enum KlarCLINotes {
    private static var file: URL {
        CommandLineProtocol.commandFolder.appendingPathComponent("Notes.json")
    }

    private static func load() -> [String: [String]] {
        guard let data = try? Data(contentsOf: file),
              let notes = try? JSONSerialization.jsonObject(with: data) as? [String: [String]] else { return [:] }
        return notes
    }

    private static func save(_ notes: [String: [String]]) throws {
        try FileManager.default.createDirectory(at: CommandLineProtocol.commandFolder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: notes, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: file, options: .atomic)
    }

    static func run(_ arguments: [String], options: inout KlarCLI.GlobalOptions) throws -> Int32 {
        var parser = ArgumentParser(arguments)
        let showsAll = parser.flag("--all")
        var site = parser.option("--site")
        var values = try parser.positionals()
        var notes = load()
        if showsAll {
            let lines = notes.keys.sorted().flatMap { host in [host + ":"] + (notes[host] ?? []).enumerated().map { "  \($0.offset + 1). \($0.element)" } }
            print(options.json ? json(notes) : (lines.isEmpty ? "No notes." : lines.joined(separator: "\n")))
            return 0
        }
        if site == nil {
            site = try currentSite(options: options)
        }
        guard let host = site.map(normalized), !host.isEmpty else {
            throw CommandLineError.usage("Which site? The session has no page.", remedy: "Name one with --site example.com.")
        }
        let action = values.first
        if action == "add" || action == "remove" || action == "clear" { values.removeFirst() }
        switch action {
        case "add":
            let text = values.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw CommandLineError.usage("Write the note: notes add <text>") }
            notes[host, default: []].append(text)
            try save(notes)
            print(options.json ? json(["site": host, "notes": notes[host] ?? []]) : "✓ Noted for \(host)")
        case "remove":
            guard let number = values.first.flatMap(Int.init), var list = notes[host], list.indices.contains(number - 1) else {
                throw CommandLineError.usage("Name the note's number: notes remove <n>")
            }
            list.remove(at: number - 1)
            notes[host] = list.isEmpty ? nil : list
            try save(notes)
            print(options.json ? json(["site": host, "notes": notes[host] ?? []]) : "✓ Removed note \(number) for \(host)")
        case "clear":
            notes[host] = nil
            try save(notes)
            print(options.json ? json(["site": host, "notes": [String]()]) : "✓ No notes for \(host)")
        default:
            guard values.isEmpty else { throw CommandLineError.usage("notes takes add, remove or clear.") }
            let list = notes[host] ?? []
            print(options.json ? json(["site": host, "notes": list])
                  : list.isEmpty ? "No notes for \(host)." : ([host + ":"] + list.enumerated().map { "  \($0.offset + 1). \($0.element)" }).joined(separator: "\n"))
        }
        return 0
    }

    private static func normalized(_ site: String) -> String {
        let host = URL(string: site.contains("://") ? site : "https://" + site)?.host() ?? site
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host.lowercased()
    }

    /// The site of the session's page, asked of Klar
    private static func currentSite(options: KlarCLI.GlobalOptions) throws -> String? {
        let connection = try KlarCLI.Connection.open(launching: false)
        var params: [String: Any] = [:]
        if let tab = options.tab { params["tab"] = tab }
        let response = try connection.ask("page.info", params: params, options: options)
        let data = (response["result"] as? [String: Any])?["data"] as? [String: Any]
        return (data?["url"] as? String).flatMap { URL(string: $0)?.host() }
    }

    private static func json(_ value: Any) -> String {
        let envelope: [String: Any] = ["success": true, "data": value]
        return (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
