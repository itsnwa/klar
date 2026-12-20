import AppKit
import WebKit

/// `klar record`: what the person does in a tab, kept as a flow's steps for
/// `klar flow run` to do again. A script in the main frame of each of the
/// tab's documents (`CommandLinePageScript.recorderScript`, in the
/// command's content world, out of the page's reach) posts their clicks,
/// what they typed once a field is done, menu choices, checkboxes and
/// Enter/Escape, each element by a selector that finds it again on a later
/// visit. A document that loads without an action just before (an address
/// typed, a bookmark) is a `goto` step; one an action brought, or a
/// redirect, isn't.
///
/// Secrets aren't kept: a password, one-time code or card field's step
/// names a variable (`password`, `code`, `card`…) that the flow is given
/// when it runs. While it records, the tab's pane says so, with Stop
/// (`BrowserTab.recordingCommandLine`); Stop ends the recording, its steps
/// kept until `klar record stop` collects them. Private tabs and pages that
/// aren't on the web are never recorded.
@MainActor
final class CommandLineFlowRecorder: NSObject, WKScriptMessageHandler {
    static let shared = CommandLineFlowRecorder()

    static let maxSteps = 2_000

    final class Recording {
        let tabID: UUID
        let name: String?
        let sessionName: String
        let clientName: String
        let startedAt = Date()
        let startURL: String
        var steps: [[String: Any]] = []
        var lastStepAt: Date?
        var lastLoadAt: Date?
        /// Until Stop, `record stop` or the tab closing
        var isActive = true
        /// Each secret field's variable, by its selector
        var variables: [String: String] = [:]
        weak var controller: WKUserContentController?
        var script: WKUserScript?

        init(tabID: UUID, name: String?, sessionName: String, clientName: String, startURL: String) {
            self.tabID = tabID
            self.name = name
            self.sessionName = sessionName
            self.clientName = clientName
            self.startURL = startURL
        }

        var data: [String: Any] {
            var data: [String: Any] = [
                "tab": CommandLineControl.shared.handle(for: tabID), "recording": isActive, "steps": steps,
                "startURL": startURL, "startedAt": startedAt.timeIntervalSince1970,
            ]
            if let name { data["name"] = name }
            return data
        }
    }

    private var recordings: [UUID: Recording] = [:]
    /// New each launch, so a page can't look for it
    private let handlerName = "klarRecord" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)

    private override init() {}

    func recording(in tabID: UUID) -> Recording? {
        recordings[tabID]
    }

    /// The session's recordings, the newest first
    func recordings(of sessionName: String) -> [Recording] {
        recordings.values.filter { $0.sessionName == sessionName }.sorted { $0.startedAt > $1.startedAt }
    }

    var allRecordings: [Recording] {
        recordings.values.sorted { $0.startedAt > $1.startedAt }
    }

    // MARK: - Starting and stopping

    func start(in tab: BrowserTab, name: String?, client: CommandLineClient, sessionName: String) throws -> Recording {
        if let existing = recordings[tab.id], existing.isActive {
            throw CommandLineError("already_recording", "\(CommandLineControl.shared.handle(for: tab.id)) is being recorded already.",
                                   remedy: "`klar record stop` saves that recording first.")
        }
        let recording = Recording(tabID: tab.id, name: name, sessionName: sessionName, clientName: client.name, startURL: tab.url)
        if CommandLineMethods.isWebPage(tab.url), tab.url != "about:blank" {
            recording.steps.append(["action": "goto", "url": tab.url])
            recording.lastLoadAt = Date()
        }
        recordings[tab.id] = recording
        tab.recordingCommandLine = client.name
        if let webView = TabWebViewCoordinator.coordinator(for: tab.id)?.webView {
            attach(webView, to: tab.id)
        }
        return recording
    }

    /// The tab's web view, as its coordinator sets one up: recorded while
    /// the tab is
    func attach(_ webView: WKWebView, to tabID: UUID) {
        guard let recording = recordings[tabID], recording.isActive else { return }
        let controller = webView.configuration.userContentController
        guard recording.controller !== controller else { return }
        removeScript(of: recording)
        let script = WKUserScript(source: CommandLinePageScript.recorderScript(handler: handlerName),
                                  injectionTime: .atDocumentStart, forMainFrameOnly: true, in: CommandLinePageScript.world)
        controller.removeScriptMessageHandler(forName: handlerName, contentWorld: CommandLinePageScript.world)
        controller.add(self, contentWorld: CommandLinePageScript.world, name: handlerName)
        let addNow = NSSelectorFromString("_addUserScriptImmediately:")
        if controller.responds(to: addNow) {
            controller.perform(addNow, with: script)
        } else {
            controller.addUserScript(script)
        }
        recording.controller = controller
        recording.script = script
    }

    /// Stop on the tab's bar, or the tab closing: nothing more is recorded,
    /// and the steps wait for `klar record stop`
    func stop(_ tabID: UUID) {
        guard let recording = recordings[tabID], recording.isActive else { return }
        recording.isActive = false
        removeScript(of: recording)
        if let tab = BrowserWindowSession.allTabs.first(where: { $0.id == tabID }), tab.recordingCommandLine != nil {
            tab.recordingCommandLine = nil
        }
    }

    /// `klar record stop` / `cancel`: the recording ends and is handed over
    func finish(_ tabID: UUID) -> Recording? {
        stop(tabID)
        return recordings.removeValue(forKey: tabID)
    }

    private func removeScript(of recording: Recording) {
        guard let controller = recording.controller else { return }
        let others = recordings.values.contains { $0 !== recording && $0.isActive && $0.controller === controller }
        if !others {
            controller.removeScriptMessageHandler(forName: handlerName, contentWorld: CommandLinePageScript.world)
        }
        let remove = NSSelectorFromString("_removeUserScript:")
        if let script = recording.script, controller.responds(to: remove) {
            controller.perform(remove, with: script)
        }
        recording.controller = nil
        recording.script = nil
    }

    // MARK: - Steps

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let webView = message.webView,
              let tab = BrowserWindowSession.allTabs.first(where: { TabWebViewCoordinator.coordinator(for: $0.id)?.webView === webView }),
              let recording = recordings[tab.id], recording.isActive,
              let body = message.body as? [String: Any] else { return }
        guard !tab.isPrivate else {
            stop(tab.id)
            return
        }
        switch body["kind"] as? String {
        case "load":
            guard let url = Self.string(body["url"], 2_000) else { return }
            guard CommandLineMethods.isWebPage(url) else {
                // Somewhere programs can't follow: the recording ends there
                stop(tab.id)
                return
            }
            documentLoaded(url, in: recording)
        case "step":
            step(body, in: recording)
        default:
            break
        }
    }

    /// A document loaded: a `goto` unless an action just before brought it,
    /// or it's a redirect from the last one
    private func documentLoaded(_ url: String, in recording: Recording) {
        let now = Date()
        defer { recording.lastLoadAt = now }
        if let last = recording.steps.last, let lastAt = recording.lastStepAt ?? recording.lastLoadAt {
            let action = last["action"] as? String
            if action == "goto" {
                if last["url"] as? String == url || now.timeIntervalSince(recording.lastLoadAt ?? lastAt) < 3 { return }
            } else if now.timeIntervalSince(lastAt) < 5 {
                return
            }
        }
        append(["action": "goto", "url": url], to: recording)
    }

    private func step(_ body: [String: Any], in recording: Recording) {
        guard let action = body["action"] as? String,
              ["click", "dblclick", "fill", "select", "check", "press"].contains(action) else { return }
        var step: [String: Any] = ["action": action]
        let selector = Self.string(body["selector"], 500)
        if let selector { step["selector"] = selector }
        switch action {
        case "click", "dblclick", "select", "check":
            guard selector != nil else { return }
        case "fill":
            guard let selector else { return }
            if let kind = Self.string(body["secret"], 20) {
                step["variable"] = variable(for: selector, kind: kind, in: recording)
            } else {
                step["value"] = Self.string(body["value"], 10_000) ?? ""
            }
        case "press":
            guard let key = Self.string(body["key"], 60) else { return }
            step["key"] = key
        default:
            break
        }
        if action == "select" {
            step["values"] = (body["values"] as? [Any] ?? []).prefix(50).compactMap { Self.string($0, 500) }
        }
        if action == "check" {
            step["checked"] = body["checked"] as? Bool ?? true
        }
        var steps = recording.steps
        if action == "dblclick", steps.last?["action"] as? String == "click", steps.last?["selector"] as? String == selector {
            // A double-click is two clicks first
            steps.removeLast()
            if steps.last?["action"] as? String == "click", steps.last?["selector"] as? String == selector { steps.removeLast() }
        }
        if action == "fill", steps.last?["action"] as? String == "fill", steps.last?["selector"] as? String == selector {
            // Typed in again: the field's text is what it ends with
            steps.removeLast()
        }
        recording.steps = steps
        append(step, to: recording)
    }

    private func append(_ step: [String: Any], to recording: Recording) {
        guard recording.steps.count < Self.maxSteps else { return }
        recording.steps.append(step)
        recording.lastStepAt = Date()
    }

    /// A secret field's variable: its kind, numbered when another field of
    /// the same kind has it already (a new password's confirmation is the
    /// same variable only when it's the same field)
    private func variable(for selector: String, kind: String, in recording: Recording) -> String {
        if let existing = recording.variables[selector] { return existing }
        let taken = Set(recording.variables.values)
        var name = kind
        var number = 2
        while taken.contains(name) {
            name = "\(kind)\(number)"
            number += 1
        }
        recording.variables[selector] = name
        return name
    }

    private static func string(_ value: Any?, _ limit: Int) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return String(text.prefix(limit))
    }
}
