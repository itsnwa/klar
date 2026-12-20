import AppKit
import Combine

/// Klar's end of the `klar` command (`CommandLineProtocol`): listens on the
/// command's socket while Settings › General › Command Line is on, and
/// answers each request with `CommandLineMethods` on the main actor.
///
/// Connections are read on threads of their own, a message at a time, so a
/// slow request (a page loading, `wait`) holds up only its own connection.
@MainActor
final class CommandLineServer {
    static let shared = CommandLineServer()

    private var listener: Listener?
    private var settingObserver: Any?

    private init() {}

    /// Follows the setting from now on: called once a window is up, so
    /// requests find the windows they act on.
    func start() {
        guard settingObserver == nil else { return }
        update()
        settingObserver = TOMLSettingsManager.shared.$commandLine
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.update() }
            }
    }

    var isListening: Bool { listener != nil }

    private func update() {
        let isOn = TOMLSettingsManager.shared.commandLine
        CommandLineLink.update(isOn: isOn)
        if isOn { KlarCLISkill.refreshInstalled() }
        if isOn, listener == nil {
            listener = Listener.start(at: CommandLineProtocol.socketPath)
            if listener != nil {
                logInfo(.commandLine, "listening")
            }
        } else if !isOn, listener != nil, stopWorkItem == nil {
            CommandLineControl.shared.releaseAll()
            CommandLineEvents.shared.commandLineTurnedOff()
            // A moment more, answering only `events.list`, so a program
            // following the events gets that last one
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.stopWorkItem = nil
                    guard !TOMLSettingsManager.shared.commandLine, let listener = self.listener else { return }
                    listener.stop()
                    self.listener = nil
                    logInfo(.commandLine, "stopped")
                }
            }
            stopWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
        } else if isOn, let item = stopWorkItem {
            // On again before it stopped: it goes on listening
            item.cancel()
            stopWorkItem = nil
        }
    }

    /// Stops the listener a moment after the setting went off
    private var stopWorkItem: DispatchWorkItem?

    /// Klar is quitting: the socket goes, so the command knows to open it
    /// again rather than wait on a socket nobody answers.
    func stopForTermination() {
        stopWorkItem?.cancel()
        stopWorkItem = nil
        listener?.stop()
        listener = nil
    }

    // MARK: - Requests

    /// Answers one request from a connection's thread: runs it on the main
    /// actor and waits for the answer.
    nonisolated fileprivate static func answer(_ message: [String: Any], client: CommandLineClient) -> [String: Any] {
        let request = UncheckedBox(message)
        let answer = UncheckedBox<[String: Any]>([:])
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            answer.value = await CommandLineMethods.shared.handle(request.value, client: client)
            done.signal()
        }
        done.wait()
        return answer.value
    }

    // MARK: - Listener

    /// The socket and the thread accepting connections on it.
    nonisolated private final class Listener: @unchecked Sendable {
        private let descriptor: Int32
        private let path: String
        private let lock = NSLock()
        private var connections: [ObjectIdentifier: CommandLineSocket] = [:]
        private var isStopped = false

        private init(descriptor: Int32, path: String) {
            self.descriptor = descriptor
            self.path = path
        }

        static func start(at path: String) -> Listener? {
            try? FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { return nil }
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            // A socket left by a Klar that didn't quit cleanly
            unlink(path)
            guard var address = CommandLineSocket.address(path) else {
                logError(.commandLine, "the socket's path is too long (\(path))")
                close(descriptor)
                return nil
            }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            // Only the user may connect; no one can before `listen`
            guard bound == 0, chmod(path, 0o600) == 0, listen(descriptor, 16) == 0 else {
                logError(.commandLine, "couldn't listen at \(path) (errno \(errno))")
                close(descriptor)
                unlink(path)
                return nil
            }
            let listener = Listener(descriptor: descriptor, path: path)
            let thread = Thread { listener.acceptConnections() }
            thread.name = "Klar command line"
            thread.start()
            return listener
        }

        func stop() {
            lock.lock()
            isStopped = true
            let open = Array(connections.values)
            lock.unlock()
            // Wakes the accepting thread, which then closes the socket
            Darwin.shutdown(descriptor, SHUT_RDWR)
            close(descriptor)
            unlink(path)
            open.forEach { $0.shutDown() }
        }

        private func acceptConnections() {
            while true {
                let client = accept(descriptor, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    return
                }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                var uid: uid_t = 0, gid: gid_t = 0
                guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                    close(client)
                    continue
                }
                let socket = CommandLineSocket(descriptor: client)
                lock.lock()
                let stopped = isStopped
                if !stopped { connections[ObjectIdentifier(socket)] = socket }
                lock.unlock()
                guard !stopped else { continue }
                let thread = Thread { [self] in
                    serve(socket)
                    lock.lock()
                    connections.removeValue(forKey: ObjectIdentifier(socket))
                    lock.unlock()
                }
                thread.name = "Klar command line connection"
                thread.start()
            }
        }

        private func serve(_ socket: CommandLineSocket) {
            var client = CommandLineClient(pid: Self.peerPID(of: socket.descriptor))
            while let message = socket.readMessage() {
                guard message["invalid"] == nil else {
                    socket.send(["error": CommandLineError("invalid_request", "That wasn't a request Klar understands.").json])
                    continue
                }
                // The command says who's running it with its first request
                if let name = message["client"] as? String, !name.isEmpty {
                    client.name = String(name.prefix(60))
                }
                let answer = CommandLineServer.answer(message, client: client)
                guard socket.send(answer) else { return }
            }
        }

        private static func peerPID(of descriptor: Int32) -> pid_t {
            var pid: pid_t = 0
            var length = socklen_t(MemoryLayout<pid_t>.size)
            return getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 ? pid : 0
        }
    }
}

/// The program at the other end of a connection: what the control bar
/// calls it ("Claude Code is controlling this tab").
nonisolated struct CommandLineClient: Sendable {
    let pid: pid_t
    var name = "The klar command"
}

/// Carries a value that isn't Sendable from one thread to another, where
/// only one of them uses it at a time.
nonisolated final class UncheckedBox<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}
