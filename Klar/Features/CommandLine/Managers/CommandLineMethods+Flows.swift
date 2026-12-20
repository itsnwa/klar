import AppKit

/// `klar record`'s methods: recording what the person does in a tab
/// (`CommandLineFlowRecorder`). The command keeps the flows themselves and
/// runs them with the page methods (`KlarCLIFlows`).
extension CommandLineMethods {
    func registerFlowMethods() {
        register("record.start") { request in
            let tab = try self.pageTab(request, reading: true)
            guard !tab.isEmpty, Self.isWebPage(tab.url), tab.url != "about:blank" else {
                throw CommandLineError("no_page", "\(CommandLineControl.shared.handle(for: tab.id)) has no web page to record in.",
                                       remedy: "Open the page the flow starts at first: `klar open <url>`.")
            }
            let name = request.string("name").map(CommandLineFlow.fileName)
            let recording = try CommandLineFlowRecorder.shared.start(in: tab, name: name, client: request.client,
                                                                     sessionName: request.session.name)
            request.session.currentTabID = tab.id
            // The person acts in it: it's shown
            if let owner = BrowserWindowSession.owner(ofTab: tab.id) {
                owner.sidebarManager.selectItem(owner.sidebarManager.browserToSidebarTabMapping[tab.id] ?? tab.id)
                if request.params["show"] == nil || request.bool("show") { self.bringForward(owner) }
            }
            let text = "● Recording \(self.line(for: tab).trimmingCharacters(in: .whitespaces))\n"
                + "  Do it in Klar: the tab's bar says it's recording. Then `\(CommandLineProtocol.commandName) record stop` "
                + "saves the flow (Stop on the bar ends the recording too). Passwords and codes aren't kept."
            return Answer(recording.data, text: text, untrusted: true)
        }
        register("record.stop") { request in
            let recording = try self.recording(request)
            _ = CommandLineFlowRecorder.shared.finish(recording.tabID)
            return Answer(recording.data, text: CommandLineFlow.stepLines(recording.steps).joined(separator: "\n"), untrusted: true)
        }
        register("record.cancel") { request in
            let recording = try self.recording(request)
            _ = CommandLineFlowRecorder.shared.finish(recording.tabID)
            return Answer(text: "✓ Dropped the recording of \(CommandLineControl.shared.handle(for: recording.tabID)) (\(recording.steps.count) steps)")
        }
        register("record.status") { request in
            let recordings = CommandLineFlowRecorder.shared.allRecordings
            guard !recordings.isEmpty else { return Answer([Any](), text: "Nothing is being recorded.") }
            let lines = recordings.map { recording in
                let handle = CommandLineControl.shared.handle(for: recording.tabID)
                let state = recording.isActive ? "recording" : "stopped, waiting for `record stop`"
                let mine = recording.sessionName == request.session.name ? "" : " (session \(recording.sessionName))"
                return "\(handle)  \(recording.name ?? "unnamed")  \(recording.steps.count) steps  \(state)\(mine)"
            }
            return Answer(recordings.map(\.data), text: lines.joined(separator: "\n"), untrusted: true)
        }
    }

    /// The recording a request means: its tab's, else the session's newest,
    /// else the only one
    private func recording(_ request: Request) throws -> CommandLineFlowRecorder.Recording {
        let recorder = CommandLineFlowRecorder.shared
        if let name = request.string("tab"), !name.isEmpty {
            let id = CommandLineControl.shared.id(named: name)
            guard let id, let recording = recorder.recording(in: id) else {
                throw CommandLineError("not_recording", "\(name) isn't being recorded.", remedy: "`klar record status` lists the recordings.")
            }
            return recording
        }
        if let recording = recorder.recordings(of: request.session.name).first { return recording }
        let all = recorder.allRecordings
        guard all.count == 1, let only = all.first else {
            throw CommandLineError("not_recording", all.isEmpty ? "Nothing is being recorded." : "This session isn't recording; others are.",
                                   remedy: all.isEmpty ? "`klar record start` starts." : "Name the tab with -t (`klar record status`).")
        }
        return only
    }
}
