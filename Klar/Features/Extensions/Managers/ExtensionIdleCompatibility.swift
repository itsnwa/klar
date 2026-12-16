import AppKit
import WebKit

/// Chrome's idle API while WebKit lacks it: whether the person is at the Mac
/// (`active`), hasn't touched it for a while (`idle`), or has locked the
/// screen or let the screen saver start (`locked`).
///
/// `onStateChanged` is mostly listened to by an extension's background worker,
/// which WebKit unloads when it has nothing to do: just as the person leaves.
/// A password manager locks itself on it, so an extension that listened stays
/// registered while its worker is gone, and the worker is started again to
/// hear of a change.
@MainActor
final class ExtensionIdleCompatibility {
    nonisolated static let permission = "idle"

    enum IdleState: String {
        case active, idle, locked
    }

    /// An extension that listens to `onStateChanged`
    private final class Listener {
        weak var context: WKWebExtensionContext?
        var ports: [ObjectIdentifier: WKWebExtension.MessagePort] = [:]
        var state: IdleState
        /// The latest change, for a worker that's started to hear of it
        var missedState: IdleState?
        var waking: Task<Void, Never>?

        init(context: WKWebExtensionContext, state: IdleState) {
            self.context = context
            self.state = state
        }
    }

    /// Chrome's, in seconds: the interval until an extension sets one, and
    /// the shortest it can set
    private static let defaultInterval = 60
    private static let shortestInterval = 15
    /// How long a worker started for a change has to listen again
    private static let wakeTimeout: Duration = .seconds(15)

    private var listeners: [String: Listener] = [:]
    private var intervals: [String: Int] = [:]
    private var monitor: Task<Void, Never>?
    private var isScreenLocked = false
    private var isScreenSaverRunning = false

    init() {
        isScreenLocked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        let distributed = DistributedNotificationCenter.default()
        for (name, change) in [
            "com.apple.screenIsLocked": { $0.isScreenLocked = true },
            "com.apple.screenIsUnlocked": { $0.isScreenLocked = false },
            "com.apple.screensaver.didstart": { $0.isScreenSaverRunning = true },
            "com.apple.screensaver.didstop": { $0.isScreenSaverRunning = false },
        ] as [String: @MainActor (ExtensionIdleCompatibility) -> Void] {
            distributed.addMainObserver(forName: Notification.Name(name)) { [weak self] _ in
                guard let self else { return }
                change(self)
                self.startMonitoring()
            }
        }
    }

    // MARK: - Requests

    func receive(_ method: String, options: [String: Any], context: WKWebExtensionContext) throws -> Any? {
        switch method {
        case "queryState":
            return state(after: try interval(in: options)).rawValue
        case "setDetectionInterval":
            intervals[context.uniqueIdentifier] = try interval(in: options)
            startMonitoring()
            return nil
        default:
            throw ExtensionManager.DelegateError.unavailable("Klar doesn't support idle.\(method).")
        }
    }

    private func interval(in options: [String: Any]) throws -> Int {
        guard let seconds = options["seconds"] as? Int else {
            throw ExtensionManager.DelegateError.unavailable("The idle API needs an interval in seconds.")
        }
        return max(seconds, Self.shortestInterval)
    }

    // MARK: - The state

    /// Since the last key, click, scroll or pointer move in any app
    private static var secondsSinceInput: TimeInterval {
        // kCGAnyInputEventType
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    private func state(after interval: Int) -> IdleState {
        if isScreenLocked || isScreenSaverRunning { return .locked }
        return Self.secondsSinceInput >= TimeInterval(interval) ? .idle : .active
    }

    private func interval(for id: String) -> Int {
        intervals[id] ?? Self.defaultInterval
    }

    // MARK: - onStateChanged

    func connect(_ port: WKWebExtension.MessagePort, for context: WKWebExtensionContext) {
        let id = context.uniqueIdentifier
        let key = ObjectIdentifier(port)
        let listener = listeners[id] ?? Listener(context: context, state: state(after: interval(for: id)))
        listeners[id] = listener
        listener.context = context
        listener.ports[key] = port
        port.disconnectHandler = { [weak listener] _ in
            listener?.ports.removeValue(forKey: key)
        }
        listener.waking?.cancel()
        listener.waking = nil
        if let missed = listener.missedState {
            listener.missedState = nil
            // Once the connection is made: WebKit drops what's sent before
            DispatchQueue.main.async { Self.send(missed, on: port) }
        }
        startMonitoring()
    }

    func stop(owner: String) {
        intervals.removeValue(forKey: owner)
        guard let listener = listeners.removeValue(forKey: owner) else { return }
        listener.waking?.cancel()
        for port in Array(listener.ports.values) { port.disconnect() }
    }

    /// Checks now, then whenever the state could next change, while any
    /// extension listens: nothing runs otherwise, nor while the screen is
    /// locked, which ends with a notification.
    private func startMonitoring() {
        monitor?.cancel()
        monitor = nil
        guard !listeners.isEmpty else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = self?.check() else { return }
                try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(min(delay / 10, 1)))
            }
        }
    }

    /// Tells the extensions whose state changed. Returns the seconds until
    /// the next check, nil for none.
    private func check() -> TimeInterval? {
        var next: TimeInterval?
        for (id, listener) in listeners {
            let interval = interval(for: id)
            let state = state(after: interval)
            if state != listener.state {
                listener.state = state
                report(state, to: listener, id: id)
            }
            let delay: TimeInterval? = switch state {
            case .active: max(TimeInterval(interval) - Self.secondsSinceInput, 1)
            case .idle: 2
            case .locked: nil
            }
            if let delay { next = min(next ?? delay, delay) }
        }
        return next
    }

    /// An open port doesn't mean its worker is running: once another of the
    /// worker's ports has closed, WebKit unloads it without closing this one.
    /// So it's started each time, which does nothing for one that runs; one
    /// that didn't gets the change as it listens again.
    private func report(_ state: IdleState, to listener: Listener, id: String) {
        for port in listener.ports.values { Self.send(state, on: port) }
        guard let context = listener.context else { return }
        listener.missedState = state
        listener.waking?.cancel()
        listener.waking = Task { [weak self, weak listener] in
            do {
                try await context.loadBackgroundContent()
            } catch {
                logError(.extensions, "Couldn't start \(id) for an idle change: \(error.localizedDescription)")
            }
            try? await Task.sleep(for: Self.wakeTimeout)
            guard !Task.isCancelled, let self, let listener, self.listeners[id] === listener else { return }
            listener.waking = nil
            listener.missedState = nil
            // Running without listening again: it no longer does
            if listener.ports.isEmpty { self.listeners.removeValue(forKey: id) }
        }
    }

    private static func send(_ state: IdleState, on port: WKWebExtension.MessagePort) {
        port.sendMessage(["event": "onStateChanged", "args": [state.rawValue]], completionHandler: nil)
    }
}
