import AppKit

/// The `klar` command: Klar's own executable, run by that name (the link in
/// ~/.local/bin, `CommandLineLink`) or with `--cli` first. It never starts
/// the app in its process: it parses the command line, asks the running
/// Klar over its socket (`CommandLineProtocol`), opening Klar first if it
/// isn't running, and prints the answer.
///
/// Output is text, or with `--json` `{"success", "data", "error"}`. Text
/// that comes from a page is wrapped in boundaries with a random nonce
/// when the output isn't a terminal (an agent reading it), so the page's
/// words can't pass for the agent's instructions; long text is cut there
/// too, the whole of it saved to a file. Exit status: 0 done, 1 Klar
/// refused or failed, 2 Klar can't be reached, 64 a mistake in the command.
nonisolated enum KlarCLI {
    enum Exit {
        static let failed: Int32 = 1
        static let unreachable: Int32 = 2
        static let usage: Int32 = 64
    }

    /// Whether this process is the command rather than the app
    static var isInvoked: Bool {
        let arguments = CommandLine.arguments
        if arguments.dropFirst().first == CommandLineProtocol.commandArgument { return true }
        let name = URL(fileURLWithPath: arguments.first ?? "").lastPathComponent
        // Case matters: the app's executable is "Klar"
        return name == "klar" || name == "klar-debug" || name == CommandLineProtocol.commandName
    }

    /// The command's whole life, in place of the app's
    static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == CommandLineProtocol.commandArgument { arguments.removeFirst() }
        do {
            var options = try GlobalOptions(parsing: &arguments)
            exit(try runCommand(arguments, options: &options))
        } catch let error as CommandLineError {
            printError(error, json: CommandLine.arguments.contains("--json"))
            exit(error.code == "usage" ? Exit.usage : error.code == "unreachable" ? Exit.unreachable : Exit.failed)
        } catch {
            printError(CommandLineError("failed", error.localizedDescription), json: CommandLine.arguments.contains("--json"))
            exit(Exit.failed)
        }
    }

    /// Runs one command line (also each line of `batch`), returning its exit
    /// status
    static func runCommand(_ arguments: [String], options: inout GlobalOptions, connection: Connection? = nil) throws -> Int32 {
        var arguments = arguments
        if options.showsVersion {
            print(versionLine)
            return 0
        }
        guard let name = arguments.first else {
            print(KlarCLICommands.help(for: nil))
            return 0
        }
        arguments.removeFirst()
        if options.showsHelp || name == "help" {
            print(KlarCLICommands.help(for: name == "help" ? arguments.first : name))
            return 0
        }
        if name == "version" {
            print(versionLine)
            return 0
        }
        if let local = KlarCLICommands.local[name] {
            return try local(&arguments, &options)
        }
        let request = try KlarCLICommands.request(for: name, arguments: &arguments, options: &options)
        let connection = try connection ?? Connection.open(launching: options.launches)
        if request.follows {
            return try follow(request, options: options, connection: connection)
        }
        let response = try connection.ask(request.method, params: request.params, options: options)
        return output(response, request: request, options: options)
    }

    /// `--follow`: asks again every half second for what's new since the
    /// last answer (its `next`), printing only that, until interrupted or
    /// `--timeout` runs out
    private static func follow(_ request: KlarCLICommands.Request, options: GlobalOptions, connection: Connection) throws -> Int32 {
        var params = request.params
        var method = request.method
        let deadline = options.timeout.map { Date().addingTimeInterval($0) }
        var isFirst = true
        while true {
            let response = try connection.ask(method, params: params, options: options)
            if let followMethod = request.followMethod, method != followMethod {
                // Sent once; from now on only what's new is asked for, with
                // what applies to any command
                let status = output(response, request: request, options: options)
                fflush(stdout)
                if status != 0 { return status }
                method = followMethod
                params = params.filter { CommandLineCatalog.globalParameters.contains($0.key) }
                let data = (response["result"] as? [String: Any])?["data"] as? [String: Any]
                if let next = data?["next"] as? Int { params["since"] = next }
                isFirst = false
                continue
            }
            let data = (response["result"] as? [String: Any])?["data"] as? [String: Any]
            let isEmpty = (data?["entries"] as? [Any])?.isEmpty ?? false
            if isFirst || !isEmpty || response["error"] != nil {
                let status = output(response, request: request, options: options)
                fflush(stdout)
                if status != 0 { return status }
            }
            isFirst = false
            if let next = data?["next"] as? Int { params["since"] = next }
            // Klar stops listening after this one: following ends with it
            if let entries = data?["entries"] as? [[String: Any]],
               entries.contains(where: { $0["type"] as? String == "commandLine.off" }) {
                return 0
            }
            if let deadline, Date() >= deadline { return 0 }
            usleep(500_000)
        }
    }

    static var versionLine: String {
        let bundle = appBundle
        let version = bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(CommandLineProtocol.commandName) \(version) (\(build)), protocol \(CommandLineProtocol.version)"
    }

    // MARK: - Options

    /// What applies to any command, wherever it is on the line
    struct GlobalOptions {
        var json = false
        var session: String
        var tab: String?
        var window: String?
        var timeout: Double?
        var outputFile: String?
        static let defaultMaxOutput = 12_000
        var maxOutput = defaultMaxOutput
        var full = false
        var boundaries: Bool
        var launches = true
        var noChanges = false
        var showsHelp = false
        var showsVersion = false
        var quiet = false

        init(parsing arguments: inout [String]) throws {
            session = Self.defaultSession
            boundaries = isatty(STDOUT_FILENO) == 0
            try apply(&arguments)
        }

        /// Takes the options out of a command line, changing only those it
        /// has (a line of `batch` keeps the batch's others)
        mutating func apply(_ arguments: inout [String]) throws {
            var parser = ArgumentParser(arguments)
            if parser.flag("--json") { json = true }
            if let value = parser.option("--session") { session = value }
            if let value = parser.option("-t", "--tab") { tab = value }
            if let value = parser.option("--window") { window = value }
            if let value = parser.option("--timeout") { timeout = try ArgumentParser.seconds(value) }
            if let value = parser.option("--out", "-o") { outputFile = value }
            if let max = parser.option("--max-output") {
                guard let value = Int(max), value > 0 else { throw CommandLineError.usage("--max-output takes a number of characters.") }
                maxOutput = value
            }
            if parser.flag("--full-output") { full = true }
            if parser.flag("--content-boundaries") { boundaries = true }
            if parser.flag("--no-content-boundaries") { boundaries = false }
            if parser.flag("--no-launch") { launches = false }
            if parser.flag("--no-changes") { noChanges = true }
            if parser.flag("-h", "--help") { showsHelp = true }
            if parser.flag("--version", "-V") { showsVersion = true }
            if parser.flag("-q", "--quiet") { quiet = true }
            arguments = parser.remaining
        }

        /// `KLAR_SESSION`, else the coding agent's own session (so each
        /// conversation has its own current tab), else "default"
        static var defaultSession: String {
            let environment = ProcessInfo.processInfo.environment
            if let session = environment["KLAR_SESSION"], !session.isEmpty { return session }
            if let claude = environment["CLAUDE_CODE_SESSION_ID"], !claude.isEmpty { return "claude-" + claude.prefix(8) }
            if let codex = environment["CODEX_THREAD_ID"] ?? environment["CODEX_SESSION_ID"], !codex.isEmpty {
                return "codex-" + codex.prefix(8)
            }
            return "default"
        }
    }

    // MARK: - Output

    /// Prints an answer: its text (wrapped, cut, or to `--out`), or JSON;
    /// writes the file a screenshot or PDF answers with
    static func output(_ response: [String: Any], request: KlarCLICommands.Request, options: GlobalOptions) -> Int32 {
        if let error = CommandLineError(json: response["error"]) {
            printError(error, json: options.json, boundaries: options.boundaries)
            return error.code == "usage" ? Exit.usage : Exit.failed
        }
        let result = response["result"] as? [String: Any] ?? [:]
        var data = result["data"] ?? NSNull()
        var text = result["text"] as? String ?? ""
        let untrusted = result["untrusted"] as? Bool ?? false

        // A picture or document: saved where asked, not printed
        if let file = request.savesFile, var answer = data as? [String: Any],
           let encoded = (answer["image"] ?? answer["pdf"]) as? String, let bytes = Data(base64Encoded: encoded) {
            let path = absolutePath(file)
            do {
                try bytes.write(to: URL(fileURLWithPath: path))
            } catch {
                printError(CommandLineError("failed", "Couldn't write \(path): \(error.localizedDescription)"), json: options.json)
                return Exit.failed
            }
            answer.removeValue(forKey: "image")
            answer.removeValue(forKey: "pdf")
            answer["path"] = path
            data = answer
            let size = (answer["width"] as? Int).map { w in " (\(w)×\(answer["height"] as? Int ?? 0))" } ?? ""
            text = "✓ Saved \(answer["format"] as? String == nil ? "PDF" : "picture") to \(path)\(size)"
        }

        if options.json {
            let envelope: [String: Any] = ["success": true, "data": data]
            let encoded = (try? JSONSerialization.data(withJSONObject: envelope, options: [.withoutEscapingSlashes, .sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{\"success\":true}"
            if let file = options.outputFile {
                return write(encoded, to: file, json: true)
            }
            print(encoded)
            return 0
        }
        if let file = options.outputFile, request.savesFile == nil {
            return write(text, to: file, json: false)
        }
        guard !options.quiet || text.hasPrefix("✗") else { return 0 }
        var shown = text
        if !options.full, isatty(STDOUT_FILENO) == 0, shown.count > options.maxOutput {
            let saved = saveWholeOutput(text)
            shown = String(text.prefix(options.maxOutput))
            printStandardError("[Cut at \(options.maxOutput) of \(text.count) characters."
                               + (saved.map { " The whole output is in \($0)." } ?? "")
                               + " Narrow it (-s <selector>, --limit), or --full-output / --max-output N for more.]")
        }
        if untrusted, options.boundaries, !shown.isEmpty {
            shown = markedUntrusted(shown)
        }
        if !shown.isEmpty { print(shown) }
        return 0
    }

    private static func write(_ text: String, to file: String, json: Bool) -> Int32 {
        let path = absolutePath(file)
        do {
            try (text + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            if !json { print("✓ Wrote \(text.count) characters to \(path)") }
            return 0
        } catch {
            printError(CommandLineError("failed", "Couldn't write \(path): \(error.localizedDescription)"), json: json)
            return Exit.failed
        }
    }

    static func saveWholeOutput(_ text: String) -> String? {
        let folder = CommandLineProtocol.commandFolder.appendingPathComponent("Output", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Only the last few are kept
        if let old = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey]),
           old.count > 20 {
            for file in old.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).prefix(old.count - 20) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let file = folder.appendingPathComponent("output-\(formatter.string(from: Date())).txt")
        return (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil ? file.path : nil
    }

    static func absolutePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(expanded).standardized.path
    }

    /// Text from a page between boundaries with a nonce it can't guess, so
    /// an agent reading it can tell the page's words from its instructions
    static func markedUntrusted(_ text: String) -> String {
        let nonce = (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        return "<<<UNTRUSTED_PAGE_CONTENT nonce=\(nonce)>>>\n\(text)\n<<<END_UNTRUSTED_PAGE_CONTENT nonce=\(nonce)>>>"
    }

    /// `boundaries`: a message that may quote a page is marked as its text
    /// is (`--json` says so with `untrusted` instead)
    static func printError(_ error: CommandLineError, json: Bool, boundaries: Bool = isatty(STDERR_FILENO) == 0) {
        if json {
            let envelope: [String: Any] = ["success": false, "error": error.json]
            if let data = try? JSONSerialization.data(withJSONObject: envelope, options: [.withoutEscapingSlashes, .sortedKeys]) {
                print(String(decoding: data, as: UTF8.self))
            }
            return
        }
        let message = error.untrusted && boundaries ? markedUntrusted(error.message) : error.message
        printStandardError("✗ \(message)" + (error.remedy.map { "\n  \($0)" } ?? ""))
    }

    static func printStandardError(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    // MARK: - Klar

    /// Klar's bundle: the app this executable is in, wherever the link to
    /// it is
    static var appBundle: Bundle? {
        guard let path = executablePath else { return nil }
        let executable = URL(fileURLWithPath: path)
        // …/Klar.app/Contents/MacOS/Klar
        return Bundle(url: executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    }

    /// This executable, links resolved
    static var executablePath: String? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0, let resolved = realpath(buffer, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A connection to the running Klar
    final class Connection {
        private let socket: CommandLineSocket
        private var nextID = 1
        /// What the control bar calls the program asking
        var client = clientName
        /// The last request never reached Klar (it had gone away since the
        /// connection opened), so asking again elsewhere can't act twice
        private(set) var lastSendFailed = false

        private init(socket: CommandLineSocket) {
            self.socket = socket
        }

        /// Connects, opening Klar first if it isn't running
        static func open(launching: Bool) throws -> Connection {
            if let socket = CommandLineSocket.connect(to: CommandLineProtocol.socketPath) {
                return Connection(socket: socket)
            }
            let isRunning = isKlarRunning
            guard launching, !isRunning else {
                throw CommandLineError(
                    "unreachable", isRunning ? "Klar is running but doesn't take commands." : "Klar isn't running.",
                    remedy: isRunning ? "Turn on Settings › General › Command Line in Klar."
                        : "Open Klar, or leave out --no-launch so the command opens it.")
            }
            try launchKlar()
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                if let socket = CommandLineSocket.connect(to: CommandLineProtocol.socketPath) {
                    return Connection(socket: socket)
                }
                usleep(200_000)
            }
            throw CommandLineError("unreachable", "Klar opened but doesn't take commands.",
                                   remedy: "Turn on Settings › General › Command Line in Klar.")
        }

        func ask(_ method: String, params: [String: Any], options: GlobalOptions) throws -> [String: Any] {
            let id = nextID
            nextID += 1
            let request: [String: Any] = [
                "id": id, "method": method, "params": params, "session": options.session, "client": client,
            ]
            lastSendFailed = !socket.send(request)
            guard !lastSendFailed, let answer = socket.readMessage() else {
                throw CommandLineError("unreachable", "Klar stopped answering.",
                                       remedy: "Check that Klar is still open and Settings › General › Command Line is on.")
            }
            return answer
        }
    }

    private static var isKlarRunning: Bool {
        guard let identifier = appBundle?.bundleIdentifier else { return false }
        return !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
    }

    /// Opens Klar in the background, as `open -g` does
    private static func launchKlar() throws {
        guard let bundle = appBundle else {
            throw CommandLineError("unreachable", "Couldn't find the Klar app this command belongs to.")
        }
        printStandardError("Opening Klar…")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", bundle.bundlePath]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw CommandLineError("unreachable", "Couldn't open Klar: \(error.localizedDescription)")
        }
    }

    // MARK: - Who's asking

    /// What the control bar calls the program running the command: the
    /// coding agent it runs in, else the terminal app, else the command
    static var clientName: String {
        let environment = ProcessInfo.processInfo.environment
        if let name = environment["KLAR_CLIENT_NAME"], !name.isEmpty { return name }
        if environment["CLAUDECODE"] != nil || environment["CLAUDE_CODE_ENTRYPOINT"] != nil { return "Claude Code" }
        if environment.keys.contains(where: { $0.hasPrefix("CODEX_") }) { return "Codex" }
        if environment["GEMINI_CLI"] != nil { return "Gemini CLI" }
        if environment["OPENCODE"] != nil { return "OpenCode" }
        if environment["CURSOR_AGENT"] != nil { return "Cursor" }
        let agents: [(String, String)] = [
            ("claude", "Claude Code"), ("codex", "Codex"), ("gemini", "Gemini CLI"), ("opencode", "OpenCode"),
            ("cursor-agent", "Cursor"), ("aider", "Aider"), ("goose", "Goose"), ("amp", "Amp"), ("droid", "Droid"),
        ]
        var pid = getppid()
        for _ in 0..<16 where pid > 1 {
            let path = executablePath(of: pid) ?? ""
            let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            if let agent = agents.first(where: { name == $0.0 || name.hasPrefix($0.0 + "-") }) { return agent.1 }
            if let range = path.range(of: ".app/Contents/MacOS/") {
                let appPath = String(path[..<range.lowerBound]) + ".app"
                let bundle = Bundle(path: appPath)
                return (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
            }
            guard let parent = parentPID(of: pid) else { break }
            pid = parent
        }
        return "The \(CommandLineProtocol.commandName) command"
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    private static func executablePath(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }
}

/// Takes flags and options out of a command line, wherever they are, and
/// leaves the rest in order. Everything after `--` is left as it is.
nonisolated struct ArgumentParser {
    private var items: [String]
    private var tail: [String] = []

    init(_ arguments: [String]) {
        if let separator = arguments.firstIndex(of: "--") {
            items = Array(arguments[..<separator])
            tail = Array(arguments[arguments.index(after: separator)...])
        } else {
            items = arguments
        }
    }

    /// What follows `--`, taken out (`klar on … -- <program>`)
    mutating func takeTail() -> [String] {
        defer { tail = [] }
        return tail
    }

    /// What's left, `--` and what follows it included
    var remaining: [String] {
        tail.isEmpty ? items : items + ["--"] + tail
    }

    /// The arguments that aren't flags, in order, after taking the flags
    /// a command knows: an unknown flag is a mistake
    mutating func positionals() throws -> [String] {
        if let unknown = items.first(where: { $0.count > 1 && $0.hasPrefix("-") && Double($0) == nil }) {
            throw CommandLineError.usage("Unknown option \(unknown).", remedy: "`klar help <command>` shows what it takes.")
        }
        let all = items + tail
        items = []
        tail = []
        return all
    }

    mutating func flag(_ names: String...) -> Bool {
        var found = false
        items.removeAll { item in
            if names.contains(item) { found = true; return true }
            return false
        }
        return found
    }

    mutating func option(_ names: String...) -> String? {
        options(names).last
    }

    mutating func options(_ names: String...) -> [String] {
        options(names)
    }

    private mutating func options(_ names: [String]) -> [String] {
        var values: [String] = []
        var index = 0
        while index < items.count {
            let item = items[index]
            if names.contains(item), index + 1 < items.count {
                values.append(items[index + 1])
                items.removeSubrange(index...(index + 1))
                continue
            }
            if let name = names.first(where: { $0.hasPrefix("--") && item.hasPrefix($0 + "=") }) {
                values.append(String(item.dropFirst(name.count + 1)))
                items.remove(at: index)
                continue
            }
            index += 1
        }
        return values
    }

    mutating func int(_ names: String...) throws -> Int? {
        guard let value = options(names).last else { return nil }
        guard let number = Int(value) else { throw CommandLineError.usage("\(names[0]) takes a number, not “\(value)”.") }
        return number
    }

    /// Seconds, as a number or with a unit: "10", "10s", "500ms", "2m"
    static func seconds(_ value: String) throws -> Double {
        let lower = value.lowercased()
        if lower.hasSuffix("ms"), let number = Double(lower.dropLast(2)) { return number / 1000 }
        if lower.hasSuffix("s"), let number = Double(lower.dropLast()) { return number }
        if lower.hasSuffix("m"), let number = Double(lower.dropLast()) { return number * 60 }
        if let number = Double(lower) { return number }
        throw CommandLineError.usage("“\(value)” isn't a time: use seconds, or 500ms, 10s, 2m.")
    }

    /// Splits a line as a shell would: words, 'single' and "double" quotes,
    /// and backslash escapes (for `batch`)
    static func split(_ line: String) throws -> [String] {
        var words: [String] = []
        var word = ""
        var hasWord = false
        var quote: Character?
        var escaped = false
        for character in line {
            if escaped {
                word.append(character)
                escaped = false
                continue
            }
            if character == "\\", quote != "'" {
                escaped = true
                hasWord = true
                continue
            }
            if let open = quote {
                if character == open { quote = nil } else { word.append(character) }
                continue
            }
            if character == "'" || character == "\"" {
                quote = character
                hasWord = true
            } else if character.isWhitespace {
                if hasWord { words.append(word) }
                word = ""
                hasWord = false
            } else {
                word.append(character)
                hasWord = true
            }
        }
        guard quote == nil else { throw CommandLineError.usage("A quote isn't closed in: \(line)") }
        if hasWord { words.append(word) }
        return words
    }
}
