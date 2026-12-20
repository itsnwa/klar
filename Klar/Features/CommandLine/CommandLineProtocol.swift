import Foundation

/// What the `klar` command and Klar say to each other, and where.
///
/// Klar listens on a Unix socket in its Application Support folder while
/// Settings › General › Command Line is on (`CommandLineServer`). Only the
/// user's own processes reach it: the folder is the user's, the socket is
/// 0600, and Klar checks the peer's user ID. Each message is one line of
/// JSON:
///
/// - a request, `{"id": 1, "method": "tabs.list", "params": {…}, "session": "default"}`
/// - its answer, `{"id": 1, "result": {"data": …, "text": "…", "untrusted": true}}`
///   or `{"id": 1, "error": {"code": "…", "message": "…", "remedy": "…"}}`
///
/// A connection takes any number of requests, answered in order. `data` is
/// for `--json` and other programs, `text` what the command prints;
/// `untrusted` marks text that comes from a page, which the command wraps
/// in boundaries an agent can tell apart from its own instructions.
nonisolated enum CommandLineProtocol {
    static let version = 1

    #if DEBUG
    /// The command's name, which is also what Klar's executable answers to
    /// as the command (`KlarMain`): a Debug build's is its own, so it never
    /// takes the place of the installed Klar's.
    static let commandName = "klar-debug"
    static let socketName = "CommandLine-Debug.sock"
    #else
    static let commandName = "klar"
    static let socketName = "CommandLine.sock"
    #endif

    /// Run with this as its first argument, Klar's executable is the
    /// command, whatever it's called.
    static let commandArgument = "--cli"

    /// The longest message either side reads: a screenshot or PDF is the
    /// biggest thing sent.
    static let maxMessageLength = 128 << 20

    /// The user's home folder from their account, not `HOME`, which an
    /// agent's sandbox may point elsewhere.
    static var homeFolder: URL {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// `~/Library/Application Support/Klar`
    static var supportFolder: URL {
        homeFolder.appendingPathComponent("Library/Application Support/Klar", isDirectory: true)
    }

    static var socketPath: String {
        supportFolder.appendingPathComponent(socketName).path
    }

    /// Where the command's link goes: on the PATH of most developers' shells,
    /// and where coding agents' own installers put theirs.
    static var linkFolder: URL {
        homeFolder.appendingPathComponent(".local/bin", isDirectory: true)
    }

    static var linkPath: String {
        linkFolder.appendingPathComponent(commandName).path
    }

    /// The command's own files: notes, saved output
    static var commandFolder: URL {
        supportFolder.appendingPathComponent("CommandLine", isDirectory: true)
    }
}

/// A failure the command reports: a code a program can go by, a sentence
/// for the person, and what to do about it.
nonisolated struct CommandLineError: Error, Sendable {
    let code: String
    let message: String
    var remedy: String?
    /// The message may quote a page (an element's name, a script's
    /// exception), so the command marks it as it marks a page's text
    var untrusted = false

    init(_ code: String, _ message: String, remedy: String? = nil) {
        self.code = code
        self.message = message
        self.remedy = remedy
    }

    var json: [String: Any] {
        var error: [String: Any] = ["code": code, "message": message]
        if let remedy { error["remedy"] = remedy }
        if untrusted { error["untrusted"] = true }
        return error
    }

    init?(json: Any?) {
        guard let error = json as? [String: Any], let message = error["message"] as? String else { return nil }
        self.init(error["code"] as? String ?? "error", message, remedy: error["remedy"] as? String)
        untrusted = error["untrusted"] as? Bool ?? false
    }

    static func usage(_ message: String, remedy: String? = nil) -> CommandLineError {
        CommandLineError("usage", message, remedy: remedy)
    }
}

/// A connected Unix socket, read a line at a time: blocking, for the
/// command and for Klar's connection threads.
nonisolated final class CommandLineSocket: @unchecked Sendable {
    let descriptor: Int32
    private var buffer = Data()
    private let lock = NSLock()

    init(descriptor: Int32) {
        self.descriptor = descriptor
        var on: Int32 = 1
        // A peer that's gone fails the write rather than killing the process
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit {
        close(descriptor)
    }

    /// Connects to the socket at `path`, or nil with `errno` set.
    static func connect(to path: String) -> CommandLineSocket? {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        guard var address = address(path) else {
            close(descriptor)
            errno = ENAMETOOLONG
            return nil
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = errno
            close(descriptor)
            errno = error
            return nil
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        return CommandLineSocket(descriptor: descriptor)
    }

    static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    /// The next message, or nil once the other end has closed (or sent
    /// more than a message can be).
    func readMessage() -> [String: Any]? {
        while true {
            guard let line = readLine() else { return nil }
            guard !line.isEmpty else { continue }
            if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                return message
            }
            return ["invalid": true]
        }
    }

    private func readLine() -> Data? {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                return Data(line)
            }
            guard buffer.count <= CommandLineProtocol.maxMessageLength else { return nil }
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    /// Sends one message; false if the other end has gone.
    @discardableResult
    func send(_ message: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(message),
              var data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        else { return false }
        data.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        var sent = 0
        while sent < data.count {
            let result = data.withUnsafeBytes { write(descriptor, $0.baseAddress! + sent, data.count - sent) }
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { return false }
            sent += result
        }
        return true
    }

    /// Stops reading and writing, waking a thread blocked in either.
    func shutDown() {
        Darwin.shutdown(descriptor, SHUT_RDWR)
    }
}
