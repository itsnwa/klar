import AppKit
import WebKit

/// What happens around a page, for the `klar` command: the dialogs it asks
/// for (`CommandLineDialogs`), files it asks for, downloads, and its console
/// messages, errors and requests (`CommandLineRecorder`). All of it from the
/// request's tab, as a page's other methods; what a page wrote is untrusted.
extension CommandLineMethods {
    func registerActivityMethods() {
        // Dialogs
        register("dialog.info", "The dialog the page is showing, if any, and the session's dialog policy", changes: false) { request in
            try await self.onPage(request, reading: true, allowsDialog: true) { tab in self.dialogInfo(request, tab) }
        }
        register("dialog.accept", "Answer the page's dialog with OK (a prompt with text), or leave the page it asks about", changes: true) { request in
            try await self.onPage(request, allowsDialog: true) { tab in
                try await self.answerDialog(request, tab, .accept(request.string("text")))
            }
        }
        register("dialog.dismiss", "Answer the page's dialog with Cancel, stay on the page, or cancel a file chooser", changes: true) { request in
            try await self.onPage(request, allowsDialog: true) { tab in try await self.answerDialog(request, tab, .dismiss) }
        }
        register("dialog.policy", "How the session answers pages' dialogs: hold (for dialog.accept/dismiss), accept or dismiss", changes: true) { request in
            try self.dialogPolicy(request)
        }

        // Files
        register("page.upload", "Choose files for a file field (or the button that asks for them), or for the file chooser open", changes: true) { request in
            try await self.onPage(request) { tab in try await self.upload(request, tab) }
        }
        register("downloads.list", "Klar's downloads, newest first", changes: false) { request in
            self.downloads(request)
        }
        register("page.download", "Download what an element's click or an address gives, waiting for it to finish", changes: true) { request in
            try await self.onPage(request) { tab in try await self.download(request, tab) }
        }

        // Console and network
        register("page.console", "The page's console messages and errors since a program began controlling the tab", changes: false) { request in
            try await self.onPage(request, reading: true, allowsDialog: true) { tab in self.console(request, tab, errorsOnly: false) }
        }
        register("page.errors", "The page's uncaught errors and unhandled rejections since a program began controlling the tab", changes: false) { request in
            try await self.onPage(request, reading: true, allowsDialog: true) { tab in self.console(request, tab, errorsOnly: true) }
        }
        register("page.network", "The requests the page made since a program began controlling the tab", changes: false) { request in
            try await self.onPage(request, reading: true, allowsDialog: true) { tab in self.network(request, tab) }
        }
        register("page.networkWait", "Wait for a request matching a pattern to finish (since the session's previous command in the tab)", changes: false) { request in
            try await self.onPage(request, reading: true, allowsDialog: true) { tab in try await self.waitForRequest(request, tab) }
        }
    }

    // MARK: - Dialogs

    private func dialogInfo(_ request: Request, _ tab: BrowserTab) -> Answer {
        let session = request.session
        let policy = "Dialog policy: \(session.dialogPolicy.rawValue)" + (session.dialogPolicyText.map { " (prompts get “\($0)”)" } ?? "")
        let handle = CommandLineControl.shared.handle(for: tab.id)
        var data: [String: Any] = ["policy": session.dialogPolicy.rawValue, "open": false]
        if let text = session.dialogPolicyText { data["policyText"] = text }
        let recent = CommandLineDialogs.shared.answered(in: tab.id, after: 0).suffix(5).map { "  " + $0.summary }
        guard let dialog = CommandLineDialogs.shared.dialog(in: tab.id) else {
            var lines = ["No dialog open in \(handle).", policy]
            if !recent.isEmpty { lines += ["Answered lately:"] + recent }
            return Answer(data, text: lines.joined(separator: "\n"), untrusted: !recent.isEmpty)
        }
        data["open"] = true
        data["dialog"] = dialog.data
        var lines = ["\(handle) shows \(dialog.summary)", "Answer it: \(dialog.howToAnswer)", policy]
        if dialog.kind == .prompt || dialog.kind == .alert || dialog.kind == .confirm, dialog.message.count > 300 {
            lines += ["Message:", dialog.message]
        }
        return Answer(data, text: lines.joined(separator: "\n"), untrusted: true)
    }

    private func answerDialog(_ request: Request, _ tab: BrowserTab, _ reply: CommandLineDialogs.Reply) async throws -> Answer {
        let dialogs = CommandLineDialogs.shared
        let handle = CommandLineControl.shared.handle(for: tab.id)
        guard let dialog = dialogs.dialog(in: tab.id) else {
            throw CommandLineError("no_dialog", "\(handle) isn't showing a dialog.",
                                   remedy: "An action reports a dialog it opens; `klar dialog` shows the one open, if any.")
        }
        if dialog.kind == .fileChooser, case .accept = reply {
            throw CommandLineError.usage("A file chooser is answered with files: `klar upload <file>…`.")
        }
        let mark = dialogs.mark
        let beforeURL = tab.url, beforeTitle = tab.title
        dialogs.answer(in: tab.id, reply)
        let verb = switch reply {
        case .dismiss: "Dismissed"
        default: "Accepted"
        }
        var lines = ["✓ \(verb) \(dialog.summary)"]
        try? await Task.sleep(for: .milliseconds(300))
        if dialogs.blockingDialog(in: tab.id) == nil, tab.isLoading {
            _ = await waitForLoad(tab, timeout: request.double("timeout") ?? 10)
        }
        if tab.url != beforeURL { lines.append("  url: \(beforeURL) → \(tab.url)") }
        if tab.title != beforeTitle { lines.append("  title: “\(beforeTitle)” → “\(tab.title)”") }
        // Answered, it may ask again (a prompt after a confirm)
        lines += dialogs.answered(in: tab.id, after: mark).dropFirst().map { "  dialog: \($0.summary)" }
        var data: [String: Any] = ["answered": dialog.data]
        if let next = dialogs.dialog(in: tab.id), next.number > mark {
            lines.append("dialog open: \(next.summary)")
            lines.append("  answer it: \(next.howToAnswer)")
            data["dialog"] = next.data
        }
        return Answer(data, text: lines.joined(separator: "\n"), untrusted: true)
    }

    private func dialogPolicy(_ request: Request) throws -> Answer {
        let session = request.session
        if let name = request.string("policy"), !name.isEmpty {
            guard let policy = CommandLineDialogs.Policy(rawValue: name.lowercased()) else {
                throw CommandLineError.usage("The dialog policy is hold, accept or dismiss, not “\(name)”.")
            }
            session.dialogPolicy = policy
            session.dialogPolicyText = policy == .accept ? request.string("text") : nil
        }
        let explanation = switch session.dialogPolicy {
        case .hold: "dialogs wait for `klar dialog accept` or `klar dialog dismiss`; page commands fail with dialog_open meanwhile"
        case .accept: "dialogs are answered OK at once" + (session.dialogPolicyText.map { ", prompts with “\($0)”" } ?? ", prompts with their default")
            + ", and “Leave this page?” leaves"
        case .dismiss: "dialogs are answered Cancel at once, and “Leave this page?” stays"
        }
        var data: [String: Any] = ["policy": session.dialogPolicy.rawValue]
        if let text = session.dialogPolicyText { data["text"] = text }
        return Answer(data, text: "Dialog policy for session \(session.name): \(session.dialogPolicy.rawValue): \(explanation). "
                      + "Actions report the dialogs they open either way.")
    }

    // MARK: - Uploads

    private func upload(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let files = try request.strings("files").map(Self.fileToUpload)
        guard !files.isEmpty else {
            throw CommandLineError.usage("Name the files to choose.", remedy: "Usage: \(CommandLineProtocol.commandName) upload <selector> <file>…")
        }
        let names = files.map(\.lastPathComponent).joined(separator: ", ")
        let dialogs = CommandLineDialogs.shared
        guard let selector = request.string("selector"), !selector.isEmpty else {
            // The file chooser the page has open
            guard let chooser = dialogs.dialog(in: tab.id), chooser.kind == .fileChooser else {
                throw CommandLineError("no_file_chooser", "The page isn't asking for files.",
                                       remedy: "Name the file field or the button that asks for them: `klar upload <selector> <file>…`.")
            }
            try Self.check(files, multiple: chooser.allowsMultipleFiles, directories: chooser.allowsDirectories, for: "The file chooser")
            return try await reportingChanges(request, tab) {
                dialogs.answer(in: tab.id, .files(files))
                return "✓ Chose \(names) in the file chooser"
            }
        }
        let nth = request.int("nth")
        let field = try await run("fileInput", [selector, orNull(nth)], in: tab) as? [String: Any] ?? [:]
        let described = field["describe"] as? String ?? selector
        let isFileField = field["isFile"] as? Bool == true
        if field["disabled"] as? Bool == true {
            throw CommandLineError("disabled", "\(described) is disabled.")
        }
        if isFileField {
            try Self.check(files, multiple: field["multiple"] as? Bool == true, directories: field["directories"] as? Bool == true,
                           for: described)
        }
        return try await reportingChanges(request, tab) {
            dialogs.expectUpload(files, in: tab.id)
            defer { dialogs.cancelUpload(in: tab.id) }
            if isFileField {
                // A file field is often hidden behind a styled button: a
                // script's click opens its chooser all the same
                _ = try await self.run("clickElement", [selector, orNull(nth)], in: tab)
            } else {
                _ = try await self.click(request, tab, selector: selector)
            }
            for _ in 0..<60 {
                switch dialogs.takeUploadResult(in: tab.id) {
                case .chosen?:
                    try? await Task.sleep(for: .milliseconds(100))
                    if isFileField, let chosen = try? await self.run("fileNames", [selector, orNull(nth)], in: tab) as? [String] {
                        return "✓ Chose \(chosen.isEmpty ? names : chosen.joined(separator: ", ")) for \(described)"
                    }
                    return "✓ Chose \(names) for \(described)"
                case .tooMany?:
                    throw CommandLineError("one_file", "The file chooser \(described) opened takes one file, not \(files.count). It's still open.",
                                           remedy: "`klar upload <file>` with one file answers it, `klar dialog dismiss` cancels it.")
                case .folders?:
                    throw CommandLineError("folders", "The file chooser \(described) opened takes files, not folders. It's still open.",
                                           remedy: "`klar upload <file>…` answers it, `klar dialog dismiss` cancels it.")
                case nil:
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            throw CommandLineError("no_file_chooser", "Clicking \(described) didn't ask for files.",
                                   remedy: "Name the page's file field (`input[type=file]`, a button in `klar snapshot`) "
                                       + "or the button that opens the file chooser.")
        }
    }

    /// A file the command named: there, readable, by its whole path (the
    /// command makes paths absolute, since Klar's folder isn't the shell's)
    private static func fileToUpload(_ path: String) throws -> URL {
        guard path.hasPrefix("/") else {
            throw CommandLineError.usage("\(path) isn't a whole path.", remedy: "Name files by their path from /.")
        }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else {
            throw CommandLineError("no_file", "There's no file at \(path).")
        }
        guard FileManager.default.isReadableFile(atPath: path) else {
            throw CommandLineError("unreadable", "Klar can't read \(path).")
        }
        return URL(fileURLWithPath: path, isDirectory: isFolder.boolValue).standardizedFileURL
    }

    private static func check(_ files: [URL], multiple: Bool, directories: Bool, for what: String) throws {
        if files.count > 1, !multiple {
            throw CommandLineError("one_file", "\(what) takes one file, not \(files.count).")
        }
        if !directories, let folder = files.first(where: \.hasDirectoryPath) {
            throw CommandLineError("folders", "\(what) takes files, and \(folder.path) is a folder.")
        }
    }

    // MARK: - Downloads

    private func downloads(_ request: Request) -> Answer {
        let limit = max(request.int("limit") ?? 20, 1)
        let items = DownloadManager.shared.downloads.filter { !$0.isPrivate }.prefix(limit)
        guard !items.isEmpty else {
            return Answer([Any](), text: "No downloads since Klar opened.")
        }
        return Answer(items.map(downloadData), text: items.map(downloadLine).joined(separator: "\n"), untrusted: true)
    }

    private func downloadData(_ item: DownloadItem) -> [String: Any] {
        var data: [String: Any] = [
            "id": String(item.id.uuidString.prefix(8)).lowercased(),
            "filename": item.filename,
            "state": Self.stateName(item.state),
            "url": item.url,
            "startedAt": item.startedAt,
            "bytes": item.downloadedBytes,
        ]
        if item.fileSize > 0 { data["size"] = item.fileSize }
        if item.state == .downloading { data["progress"] = item.progress }
        if let path = (item.state == .completed ? item.destinationURL : item.partialURL ?? item.destinationURL)?.path {
            data["path"] = path
        }
        if let error = item.error { data["error"] = error.localizedDescription }
        return data
    }

    private func downloadLine(_ item: DownloadItem) -> String {
        let size = item.fileSize > 0 ? item.fileSize : item.downloadedBytes
        let host = item.url.host().map { "from \($0)" }
        let ago = RelativeDateTimeFormatter().localizedString(for: item.startedAt, relativeTo: Date())
        switch item.state {
        case .completed:
            return "✓ \(item.filename)  \(Self.bytes(size))  \(item.destinationURL?.path ?? "")  (\([host, ago].compactMap { $0 }.joined(separator: ", ")))"
        case .downloading:
            let percent = item.fileSize > 0 ? " \(Int(item.progress * 100))%" : ""
            return "↓ \(item.filename)\(percent)  \(Self.bytes(item.downloadedBytes))\(item.fileSize > 0 ? " of " + Self.bytes(item.fileSize) : "")  (\(host ?? ago))"
        case .paused:
            return "‖ \(item.filename)  paused at \(Self.bytes(item.downloadedBytes))  (\(host ?? ago))"
        case .failed, .cancelled:
            let why = item.error.map { ": \($0.localizedDescription)" } ?? ""
            return "✗ \(item.filename)  \(Self.stateName(item.state))\(why)  (\(host ?? ago))"
        }
    }

    private static func stateName(_ state: DownloadItem.DownloadState) -> String {
        switch state {
        case .downloading: "downloading"
        case .paused: "paused"
        case .completed: "completed"
        case .failed: "failed"
        case .cancelled: "cancelled"
        }
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private func download(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let manager = DownloadManager.shared
        let timeout = min(request.double("timeout") ?? 300, 3_600)
        let start = Date()
        let destination = try request.string("path").map(Self.downloadDestination)
        let webView = try await webView(of: tab)
        let before = Set(manager.downloads.map(\.id))
        var started: WKDownload?
        var what: String
        if let address = request.string("url"), !address.isEmpty {
            guard let url = URL(string: address, relativeTo: URL(string: tab.url))?.absoluteURL,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                throw CommandLineError.usage("Programs can only download web addresses, not \(address).")
            }
            let download = await webView.startDownload(using: URLRequest(url: url))
            manager.setupWKDownload(download, fromTabId: tab.id)
            started = download
            what = url.absoluteString
        } else {
            let selector = try selector(request)
            what = try await click(request, tab, selector: selector).replacingOccurrences(of: "✓ ", with: "")
        }

        // Its item comes once WebKit knows where it goes
        var item: DownloadItem?
        while item == nil {
            item = manager.downloads.first { candidate in
                guard !before.contains(candidate.id), let download = candidate.wkDownload else { return false }
                return started.map { download === $0 } ?? (download.webView === webView)
            }
            if item != nil { break }
            if let dialog = CommandLineDialogs.shared.blockingDialog(in: tab.id) { throw Self.dialogOpen(dialog) }
            guard Date().timeIntervalSince(start) < min(timeout, 20) else {
                throw CommandLineError("no_download", started == nil ? "\(what) didn't start a download." : "\(what) didn't download.",
                                       remedy: started == nil
                                           ? "Check what the click did with `klar snapshot -i --diff`, or download the link's address: `klar download <url>`."
                                           : "Open it with `klar open` to see what the server answers.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let item else { throw CommandLineError("no_download", "\(what) didn't start a download.") }
        while item.state == .downloading || item.state == .paused {
            guard Date().timeIntervalSince(start) < timeout else {
                throw CommandLineError("timeout", "\(item.filename) is still downloading after \(Int(timeout)) s"
                                       + (item.fileSize > 0 ? " (\(Int(item.progress * 100))%)." : "."),
                                       remedy: "`klar downloads` shows how it's going; --timeout waits longer.")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        guard item.state == .completed, var file = item.destinationURL else {
            throw CommandLineError("download_failed", "Downloading \(item.filename) \(Self.stateName(item.state))"
                                   + (item.error.map { ": \($0.localizedDescription)" } ?? "."))
        }
        if let destination {
            let target = destination.hasDirectoryPath ? destination.appendingPathComponent(file.lastPathComponent) : destination
            guard !FileManager.default.fileExists(atPath: target.path) else {
                throw CommandLineError("exists", "Downloaded to \(file.path), but there's already a file at \(target.path), so it stayed.",
                                       remedy: "Move it yourself, or name another --path.")
            }
            do {
                try FileManager.default.moveItem(at: file, to: target)
            } catch {
                throw CommandLineError("failed", "Downloaded to \(file.path), but it couldn't be moved to \(target.path): \(error.localizedDescription)")
            }
            file = target
            item.destinationURL = target
            item.filename = target.lastPathComponent
        }
        var data = downloadData(item)
        data["path"] = file.path
        return Answer(data, text: "✓ Downloaded \(item.filename) (\(Self.bytes(item.fileSize > 0 ? item.fileSize : item.downloadedBytes))) to \(file.path)",
                      untrusted: true)
    }

    /// Where `--path` says: a folder that's there, or a file whose folder is
    private static func downloadDestination(_ path: String) throws -> URL {
        guard path.hasPrefix("/") else {
            throw CommandLineError.usage("\(path) isn't a whole path.", remedy: "Name it by its path from /.")
        }
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) {
            guard isFolder.boolValue else {
                throw CommandLineError("exists", "There's already a file at \(path).", remedy: "Name another --path, or a folder.")
            }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let folder = (path as NSString).deletingLastPathComponent
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
            throw CommandLineError("no_folder", "There's no folder \(folder) to download into.")
        }
        return URL(fileURLWithPath: path, isDirectory: false)
    }

    // MARK: - Console

    private static let levelRank = ["debug": 0, "log": 1, "info": 1, "warn": 2, "warning": 2, "error": 3]

    private func console(_ request: Request, _ tab: BrowserTab, errorsOnly: Bool) -> Answer {
        let handle = CommandLineControl.shared.handle(for: tab.id)
        guard let record = CommandLineRecorder.shared.record(for: tab.id) else {
            return Answer(text: "Nothing is recorded in \(handle).")
        }
        if request.bool("clear") {
            record.console.removeAll()
            return Answer(text: "✓ Cleared \(handle)'s console messages")
        }
        let since = request.int("since")
        let minimum = request.string("level").flatMap { Self.levelRank[$0.lowercased()] } ?? 0
        let filter = request.string("filter")
        var entries = record.console.filter { entry in
            (since.map { entry.number > $0 } ?? true)
                && (!errorsOnly || entry.isError)
                && (Self.levelRank[entry.level] ?? 1) >= minimum
                && (filter.map { entry.text.localizedCaseInsensitiveContains($0) } ?? true)
        }
        let limit = max(request.int("limit") ?? 200, 1)
        let leftOut = max(entries.count - limit, 0)
        entries = Array(entries.suffix(limit))
        let next = CommandLineRecorder.shared.lastNumber
        let data: [String: Any] = [
            "entries": entries.map(Self.consoleData),
            "next": next,
            "recordingSince": record.startedAt,
        ]
        guard !entries.isEmpty else {
            // Following: nothing new is nothing to print
            if since != nil { return Answer(data, text: "") }
            let what = errorsOnly ? "uncaught errors" : "console messages"
            return Answer(data, text: "No \(what) in \(handle) since recording started at \(Self.time(record.startedAt)) "
                          + "(when a program began controlling the tab).")
        }
        var lines = leftOut > 0 ? ["[\(leftOut) earlier left out: --limit N for more]"] : []
        lines += entries.map(Self.consoleLine)
        return Answer(data, text: lines.joined(separator: "\n"), untrusted: true)
    }

    private static func consoleData(_ entry: CommandLineRecorder.ConsoleEntry) -> [String: Any] {
        var data: [String: Any] = ["n": entry.number, "time": entry.time, "kind": entry.kind, "level": entry.level, "text": entry.text]
        if let source = entry.source { data["source"] = source }
        if let stack = entry.stack { data["stack"] = stack }
        if let frame = entry.frame { data["frame"] = frame }
        return data
    }

    private static func consoleLine(_ entry: CommandLineRecorder.ConsoleEntry) -> String {
        let label = entry.kind == "console" ? entry.level : entry.kind == "rejection" ? "rejection" : "uncaught"
        var line = "\(time(entry.time)) \(label.padding(toLength: 9, withPad: " ", startingAt: 0)) "
            + entry.text.replacingOccurrences(of: "\n", with: "\n" + String(repeating: " ", count: 23))
        var details: [String] = []
        if let source = entry.source { details.append(source) }
        if let frame = entry.frame { details.append("in frame \(frame)") }
        if !details.isEmpty { line += "  (\(details.joined(separator: ", ")))" }
        if let stack = entry.stack {
            let frames = stack.split(separator: "\n").prefix(6).map { String(repeating: " ", count: 23) + "at " + $0 }
            line += "\n" + frames.joined(separator: "\n")
        }
        return line
    }

    private static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: date)
    }

    // MARK: - Network

    private func network(_ request: Request, _ tab: BrowserTab) -> Answer {
        let handle = CommandLineControl.shared.handle(for: tab.id)
        guard let record = CommandLineRecorder.shared.record(for: tab.id) else {
            return Answer(text: "Nothing is recorded in \(handle).")
        }
        if request.bool("clear") {
            record.network.removeAll()
            record.networkByLoad.removeAll()
            return Answer(text: "✓ Cleared \(handle)'s requests")
        }
        let since = request.int("since")
        let following = since != nil
        var entries = record.network.filter { entry in
            // Following, a request is printed once, as it finishes
            if let since, (entry.finishNumber ?? 0) <= since { return false }
            return Self.networkEntry(entry, matches: request)
        }
        let limit = max(request.int("limit") ?? 100, 1)
        let leftOut = max(entries.count - limit, 0)
        entries = Array(entries.suffix(limit))
        let data: [String: Any] = [
            "entries": entries.map(Self.networkData),
            "next": CommandLineRecorder.shared.lastNumber,
            "recordingSince": record.startedAt,
        ]
        guard !entries.isEmpty else {
            if following { return Answer(data, text: "") }
            return Answer(data, text: "No requests in \(handle)\(request.string("filter") != nil || request.string("type") != nil ? " that match" : "") "
                          + "since recording started at \(Self.time(record.startedAt)) (when a program began controlling the tab).")
        }
        var lines = leftOut > 0 ? ["[\(leftOut) earlier left out: --limit N for more]"] : []
        lines += entries.map(Self.networkLine)
        return Answer(data, text: lines.joined(separator: "\n"), untrusted: true)
    }

    private static func networkEntry(_ entry: CommandLineRecorder.NetworkEntry, matches request: Request) -> Bool {
        if let pattern = request.string("filter"), !pattern.isEmpty, !matches(entry.url, pattern: pattern) { return false }
        let types = request.strings("type").flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        if !types.isEmpty, !types.contains(entry.type) { return false }
        if let method = request.string("method"), !method.isEmpty, entry.method.uppercased() != method.uppercased() { return false }
        if let status = request.int("status"), entry.status != status { return false }
        if request.bool("failed"), entry.error == nil, (entry.status ?? 0) < 400 { return false }
        return true
    }

    private static func networkData(_ entry: CommandLineRecorder.NetworkEntry) -> [String: Any] {
        var data: [String: Any] = [
            "n": entry.number, "method": entry.method, "url": entry.url, "type": entry.type,
            "mainFrame": entry.isMainFrame, "startedAt": entry.startedAt, "fromCache": entry.fromCache,
            "state": entry.error != nil ? "failed" : entry.isFinished ? "finished" : "pending",
        ]
        if let status = entry.status { data["status"] = status }
        if let mimeType = entry.mimeType { data["mimeType"] = mimeType }
        if let size = entry.size { data["size"] = size }
        if let finishedAt = entry.finishedAt { data["ms"] = Int(finishedAt.timeIntervalSince(entry.startedAt) * 1000) }
        if let error = entry.error { data["error"] = error }
        if !entry.redirects.isEmpty { data["redirects"] = entry.redirects }
        return data
    }

    private static func networkLine(_ entry: CommandLineRecorder.NetworkEntry) -> String {
        let status = entry.error != nil ? "✗" : entry.status.map(String.init) ?? (entry.isFinished ? "—" : "…")
        var line = "\(entry.method.padding(toLength: 6, withPad: " ", startingAt: 0)) \(status.padding(toLength: 3, withPad: " ", startingAt: 0)) "
            + "\(entry.type.padding(toLength: 10, withPad: " ", startingAt: 0)) \(clip(entry.url, 200))"
        var details: [String] = []
        if let mimeType = entry.mimeType, !mimeType.isEmpty { details.append(mimeType) }
        if let size = entry.size { details.append(bytes(size)) }
        if entry.fromCache { details.append("cache") }
        if let finishedAt = entry.finishedAt { details.append("\(Int(finishedAt.timeIntervalSince(entry.startedAt) * 1000)) ms") }
        if !entry.isFinished { details.append("pending") }
        if !entry.redirects.isEmpty { details.append("redirected from \(clip(entry.redirects[0], 80))") }
        if let error = entry.error { details.append(error) }
        if !details.isEmpty { line += "  " + details.joined(separator: ", ") }
        return line
    }

    private func waitForRequest(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let pattern = try request.require("pattern", "an address pattern to wait for (* for anything, else a part of it)")
        let timeout = min(request.double("timeout") ?? 10, 600)
        // Since the session's previous command in the tab, so a click's
        // request that finished before this command came isn't missed
        let mark = request.session.previousCommandMark(in: tab.id) ?? 0
        let start = Date()
        var params = request.params
        params["filter"] = pattern
        let filters = Request(params: params, client: request.client, session: request.session)
        while true {
            if let record = CommandLineRecorder.shared.record(for: tab.id) {
                let candidates = record.network.filter { $0.number > mark && Self.networkEntry($0, matches: filters) }
                if let done = candidates.first(where: \.isFinished) {
                    let seconds = String(format: "%.1f", Date().timeIntervalSince(start))
                    return Answer(Self.networkData(done), text: "✓ After \(seconds) s: \(Self.networkLine(done))", untrusted: true)
                }
                if Date().timeIntervalSince(start) >= timeout {
                    let pending = candidates.count
                    throw CommandLineError("timeout", "Waited \(Int(timeout)) s for a request like \(pattern) to finish; "
                                           + (pending > 0 ? "\(pending) started but hadn't finished." : "none came."),
                                           remedy: "`klar network` lists the page's requests; wait longer with --timeout.")
                }
            } else if Date().timeIntervalSince(start) >= timeout {
                throw CommandLineError("timeout", "Waited \(Int(timeout)) s for a request like \(pattern); none came.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
