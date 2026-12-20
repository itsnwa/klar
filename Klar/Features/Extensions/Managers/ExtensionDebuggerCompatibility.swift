import AppKit
import WebKit

/// chrome.debugger while WebKit has none: the Chrome DevTools Protocol of
/// `DevToolsProtocol`, for store extensions. A controlled tab's web view
/// stays in its window while it's in the background, so all of it works
/// there too.
///
/// While an extension is attached, the tab's pane says so, with Stop
/// (`BrowserTab.controllingExtension`), as Chrome's bar does. A tab is
/// checked again on every command and as it navigates: a private tab, or a
/// page that isn't on the web, detaches the extension.
///
/// Store extensions reach it through `klar-compat.js`, as Klar's other APIs;
/// a tab is named by its window's frame and index as it's attached, and by
/// the extension's tab ID afterwards.
@MainActor
final class ExtensionDebuggerCompatibility: DevToolsClient {
    nonisolated static let permission = "debugger"

    private let devTools = DevToolsProtocol.shared
    /// Each attached extension's name, for the tab's bar
    private var extensionNames: [String: String] = [:]
    private var ports: [ObjectIdentifier: (owner: String, port: WKWebExtension.MessagePort)] = [:]

    // MARK: - Requests and events

    func receive(_ method: String, options: [String: Any], context: WKWebExtensionContext,
                 bridge: ExtensionBrowserBridge) async throws -> Any? {
        let owner = context.uniqueIdentifier
        switch method {
        case "attach":
            guard let tabID = options["tabId"] as? Int, let target = options["tab"] as? [String: Any],
                  let window = bridge.window(matching: target, for: context), let session = window.session,
                  let index = target["index"] as? Int, window.openTabIDs.indices.contains(index),
                  let tab = session.tabManager.tabs.first(where: { $0.id == window.openTabIDs[index] }) else {
                throw Self.error("No tab with given id \(options["tabId"] ?? "").")
            }
            guard !tab.isPrivate else { throw Self.error("Cannot access a private tab.") }
            guard DevToolsProtocol.isWebPage(tab.url) else { throw Self.error("Cannot access contents of url \"\(tab.url)\".") }
            do {
                _ = try devTools.attach(owner: owner, targetNumber: tabID, tab: tab, client: self)
            } catch let failure as DevToolsProtocol.Failure {
                throw Self.error(failure.message)
            }
            extensionNames[owner] = context.webExtension.displayName ?? "An extension"
            showControl(of: tab)
            trace(owner, "attached")
            return nil
        case "detach":
            guard let tabID = options["tabId"] as? Int, let session = devTools.session(owner: owner, targetNumber: tabID) else {
                throw Self.error("Debugger is not attached to the tab with id: \(options["tabId"] ?? "").")
            }
            devTools.detach(session)
            if let tab = session.tab { showControl(of: tab) }
            trace(owner, "detached")
            return nil
        case "sendCommand":
            guard let tabID = options["tabId"] as? Int, let session = devTools.session(owner: owner, targetNumber: tabID) else {
                throw Self.error("Debugger is not attached to the tab with id: \(options["tabId"] ?? "").")
            }
            guard let command = options["method"] as? String else { throw Self.error("Name a command.") }
            do {
                return try await devTools.send(command, params: options["params"] as? [String: Any] ?? [:], in: session)
                    ?? [String: Any]()
            } catch let failure as DevToolsProtocol.Failure {
                throw Self.error(failure.message)
            }
        default:
            throw Self.error("Klar doesn't support debugger.\(method).")
        }
    }

    func connect(_ port: WKWebExtension.MessagePort, owner: String) {
        let key = ObjectIdentifier(port)
        ports[key] = (owner, port)
        port.disconnectHandler = { [weak self] _ in self?.ports.removeValue(forKey: key) }
    }

    func stop(owner: String) {
        for session in devTools.sessions(ownedBy: owner) where session.client === self {
            devTools.detach(session)
            if let tab = session.tab { showControl(of: tab) }
        }
        extensionNames.removeValue(forKey: owner)
        for (key, value) in ports where value.owner == owner {
            ports.removeValue(forKey: key)
            value.port.disconnect()
        }
    }

    /// Stop on the tab's bar: every extension controlling it lets go of all
    /// its tabs, as Chrome's Cancel does
    func stopControlling(_ tabID: UUID) {
        let owners = Set(sessions.filter { $0.tab?.id == tabID }.map(\.owner))
        for session in sessions where owners.contains(session.owner) {
            devTools.end(session, reason: "canceled_by_user")
        }
    }

    /// The extensions' own sessions
    private var sessions: [DevToolsProtocol.Session] {
        devTools.allSessions.filter { $0.client === self }
    }

    /// The tab's bar names the extension controlling it, while one is
    private func showControl(of tab: BrowserTab) {
        let name = sessions.first { $0.tab === tab }.flatMap { extensionNames[$0.owner] }
        if tab.controllingExtension != name { tab.controllingExtension = name }
    }

    private func send(_ event: String, _ args: [Any], to owner: String) {
        for value in ports.values where value.owner == owner {
            value.port.sendMessage(["event": event, "args": args], completionHandler: nil)
        }
    }

    // MARK: - DevToolsClient

    func devToolsSession(_ session: DevToolsProtocol.Session, emitted method: String, params: [String: Any]) {
        if method != "Page.screencastFrame" { trace(session.owner, "event \(method)") }
        send("onEvent", [["tabId": session.targetNumber], method, params], to: session.owner)
    }

    func devToolsSession(_ session: DevToolsProtocol.Session, endedWith reason: String) {
        if let tab = session.tab { showControl(of: tab) }
        trace(session.owner, "detached: \(reason)")
        send("onDetach", [["tabId": session.targetNumber], reason], to: session.owner)
    }

    func devToolsSession(_ session: DevToolsProtocol.Session, traced detail: String) {
        trace(session.owner, detail)
    }

    private func trace(_ owner: String, _ detail: String) {
        #if DEBUG
        guard ExtensionPageCompatibility.tracesChatGPT, owner == ExtensionPageCompatibility.chatGPTExtensionID else { return }
        logInfo(.extensions, "ChatGPT debugger \(detail.prefix(240))")
        #endif
    }

    private static func error(_ message: String) -> ExtensionManager.DelegateError {
        .unavailable(message)
    }
}
