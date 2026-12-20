import AppKit

/// Programs run for Klar's events (`klar on <event> -- <program>`): each
/// hook runs its program for every event of its types that matches, the
/// event as one line of JSON on its standard input. Added only once the
/// person allows it in Klar; kept across launches, in the command's folder
/// (`Hooks.json`, readable only by its owner); run only for events recorded
/// while Settings › General › Command Line is on (`CommandLineEvents`), and
/// for the setting turning off.
///
/// A hook runs one program at a time, for 60 s at most; events that come
/// meanwhile wait, 50 at most, and later ones are dropped (counted). What a
/// program writes goes to its log (`Hooks/<id>.log`, the newest part kept),
/// never to a page.
@MainActor
final class CommandLineHooks {
    static let shared = CommandLineHooks()

    /// How long a run may take before it's stopped
    static let timeout: TimeInterval = 60
    /// Events waiting for a hook's program, at most
    static let queueLimit = 50
    /// A log is cut back to its newest half once it's this big
    static let logLimit = 512 * 1024

    private init() {}

    struct Hook: Codable {
        var id: String
        /// Event types: `tab.loaded`, `tab.*`, `tab`, several with commas
        var event: String
        /// `field=pattern`s (or address patterns) that must all hold
        var matches: [String]
        /// The program's absolute path
        var program: String
        var arguments: [String]
        /// Where it runs: the folder `klar on` ran in
        var directory: String?
        /// The PATH of the shell that added it (Klar's own is launchd's)
        var path: String?
        var addedBy: String
        var addedAt: Date
        var runs = 0
        var dropped = 0
        var lastRunAt: Date?
        /// "exit 0", "exit 1", "stopped after 60 s", "couldn't start: …"
        var lastOutcome: String?

        var commandLine: String {
            ([program] + arguments).map(Self.quoted).joined(separator: " ")
        }

        private static func quoted(_ word: String) -> String {
            let plain = !word.isEmpty && word.allSatisfy { $0.isLetter || $0.isNumber || "-_./:=@%+,".contains($0) }
            return plain ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
    }

    private struct Stored: Codable {
        var nextNumber = 1
        var hooks: [Hook] = []
    }

    private var stored = Stored()
    private var isLoaded = false
    private var saveWorkItem: DispatchWorkItem?

    var hooks: [Hook] {
        loadIfNeeded()
        return stored.hooks
    }

    func hook(named name: String) -> Hook? {
        let name = name.lowercased()
        return hooks.first { $0.id == name || $0.id == "h" + name }
    }

    // MARK: - Files

    private static var folder: URL { CommandLineProtocol.commandFolder }
    private static var file: URL { folder.appendingPathComponent("Hooks.json") }

    func logFile(of id: String) -> URL {
        Self.folder.appendingPathComponent("Hooks", isDirectory: true).appendingPathComponent("\(id).log")
    }

    private func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true
        guard let data = try? Data(contentsOf: Self.file) else { return }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            stored = try decoder.decode(Stored.self, from: data)
        } catch {
            logError(.commandLine, "couldn't read the hooks: \(error.localizedDescription)")
        }
    }

    private func save() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            let data = try encoder.encode(stored)
            // Readable only by its owner from the start
            let temporary = Self.folder.appendingPathComponent(".Hooks-\(UUID().uuidString).json")
            guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            if rename(temporary.path, Self.file.path) != 0 {
                try? FileManager.default.removeItem(at: temporary)
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            logError(.commandLine, "couldn't save the hooks: \(error.localizedDescription)")
        }
    }

    /// Run counts change with every run: saved a moment later
    private func saveSoon() {
        guard saveWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.saveWorkItem = nil
                self?.save()
            }
        }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: item)
    }

    // MARK: - Adding and removing

    func add(event: String, matches: [String], program: String, arguments: [String], directory: String?,
             path: String?, addedBy: String) -> Hook {
        loadIfNeeded()
        let hook = Hook(id: "h\(stored.nextNumber)", event: event, matches: matches, program: program, arguments: arguments,
                        directory: directory, path: path, addedBy: addedBy, addedAt: Date())
        stored.nextNumber += 1
        stored.hooks.append(hook)
        save()
        logInfo(.commandLine, "hook \(hook.id) added for \(event) by \(addedBy): \(program)")
        return hook
    }

    /// Removes hooks (a running program finishes; what waits is dropped)
    /// and their logs
    func remove(_ ids: [String]) {
        loadIfNeeded()
        let ids = Set(ids)
        stored.hooks.removeAll { ids.contains($0.id) }
        save()
        for id in ids {
            queues.removeValue(forKey: id)
            try? FileManager.default.removeItem(at: logFile(of: id))
        }
    }

    // MARK: - Running

    private var queues: [String: [CommandLineEvents.Event]] = [:]
    private var running: [String: Process] = [:]

    /// An event was recorded: each hook it matches runs for it
    func eventDidHappen(_ event: CommandLineEvents.Event) {
        loadIfNeeded()
        guard !stored.hooks.isEmpty else { return }
        let data = event.data
        for index in stored.hooks.indices {
            let hook = stored.hooks[index]
            guard CommandLineEventFilter.typeMatches(event.type, patterns: [hook.event]),
                  CommandLineEventFilter.fieldsMatch(data, matches: hook.matches) else { continue }
            var queue = queues[hook.id] ?? []
            guard queue.count < Self.queueLimit else {
                stored.hooks[index].dropped += 1
                saveSoon()
                logWarning(.commandLine, "hook \(hook.id) is behind: \(event.type) #\(event.id) dropped")
                continue
            }
            queue.append(event)
            queues[hook.id] = queue
            runNext(hook.id)
        }
    }

    private func runNext(_ id: String) {
        guard running[id] == nil, var queue = queues[id], !queue.isEmpty else { return }
        let event = queue.removeFirst()
        queues[id] = queue.isEmpty ? nil : queue
        guard let index = stored.hooks.firstIndex(where: { $0.id == id }) else { return }
        let hook = stored.hooks[index]
        stored.hooks[index].runs += 1
        stored.hooks[index].lastRunAt = Date()
        saveSoon()

        let log = HookLog(file: logFile(of: id), limit: Self.logLimit)
        log.begin("— \(Self.logTime()) \(event.type) #\(event.id)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: hook.program)
        process.arguments = hook.arguments
        if let directory = hook.directory, FileManager.default.fileExists(atPath: directory) {
            process.currentDirectoryURL = URL(fileURLWithPath: directory)
        }
        var environment = ProcessInfo.processInfo.environment
        if let path = hook.path, !path.isEmpty { environment["PATH"] = path }
        environment["KLAR_EVENT"] = event.type
        environment["KLAR_EVENT_ID"] = String(event.id)
        environment["KLAR_HOOK"] = id
        // A `klar` command it runs has a session of its own, and its tab's
        // bar names the hook
        environment["KLAR_SESSION"] = "hook-\(id)"
        environment["KLAR_CLIENT_NAME"] = "Klar hook \(id)"
        process.environment = environment

        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        // A program that exits without reading: EPIPE, not SIGPIPE, which
        // would end Klar
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                log.write(data)
            }
        }
        process.terminationHandler = { process in
            let status = process.terminationStatus
            let wasSignal = process.terminationReason == .uncaughtSignal
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    CommandLineHooks.shared.runEnded(id, status: status, wasSignal: wasSignal, log: log)
                }
            }
        }

        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            try? input.fileHandleForWriting.close()
            let outcome = "couldn't start: \(error.localizedDescription)"
            log.end(outcome)
            stored.hooks[index].lastOutcome = outcome
            logError(.commandLine, "hook \(id) \(outcome)")
            runNext(id)
            return
        }
        running[id] = process

        let line = Data((event.line + "\n").utf8)
        let writer = input.fileHandleForWriting
        DispatchQueue.global(qos: .utility).async {
            try? writer.write(contentsOf: line)
            try? writer.close()
        }

        let pid = process.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeout) {
            MainActor.assumeIsolated {
                CommandLineHooks.shared.stopIfStillRunning(id, pid: pid)
            }
        }
    }

    /// A run that's taken too long: asked to stop, then made to
    private func stopIfStillRunning(_ id: String, pid: pid_t) {
        guard let process = running[id], process.processIdentifier == pid, process.isRunning else { return }
        timedOut.insert(id)
        process.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            MainActor.assumeIsolated {
                if let process = CommandLineHooks.shared.running[id], process.processIdentifier == pid, process.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    private var timedOut: Set<String> = []

    private func runEnded(_ id: String, status: Int32, wasSignal: Bool, log: HookLog) {
        running.removeValue(forKey: id)
        let outcome = timedOut.remove(id) != nil ? "stopped after \(Int(Self.timeout)) s"
            : wasSignal ? "ended by signal \(status)" : "exit \(status)"
        log.end(outcome)
        if let index = stored.hooks.firstIndex(where: { $0.id == id }) {
            stored.hooks[index].lastOutcome = outcome
            saveSoon()
        }
        if outcome == "exit 0" {
            logDebug(.commandLine, "hook \(id) ran: \(outcome)")
        } else {
            logWarning(.commandLine, "hook \(id) ran: \(outcome) (its output: \(logFile(of: id).path))")
        }
        runNext(id)
    }

    private static func logTime() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    /// The last `lines` lines of a hook's log
    func logTail(of id: String, lines: Int) -> String? {
        guard let data = try? Data(contentsOf: logFile(of: id)) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
    }
}

/// A hook's log, written from the thread its program's output is read on
/// and from the main actor, in order, on a queue of its own.
nonisolated private final class HookLog: @unchecked Sendable {
    private let file: URL
    private let limit: Int
    private let queue = DispatchQueue(label: "com.itsnwa.browser.command-line-hook-log")

    init(file: URL, limit: Int) {
        self.file = file
        self.limit = limit
    }

    func begin(_ header: String) {
        queue.async { [self] in
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            trimIfNeeded()
            append(Data((header + "\n").utf8))
        }
    }

    func write(_ data: Data) {
        queue.async { [self] in append(data) }
    }

    func end(_ outcome: String) {
        // After what the program wrote just before it ended, still in the pipe
        queue.asyncAfter(deadline: .now() + 0.2) { [self] in
            append(Data("  (\(outcome))\n".utf8))
        }
    }

    private func append(_ data: Data) {
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    /// The newest half, once it's grown past the limit
    private func trimIfNeeded() {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > limit,
              let data = try? Data(contentsOf: file) else { return }
        var kept = data.suffix(limit / 2)
        if let newline = kept.firstIndex(of: UInt8(ascii: "\n")) {
            kept = kept[kept.index(after: newline)...]
        }
        try? Data(kept).write(to: file, options: .atomic)
        chmod(file.path, 0o600)
    }
}
