import AppKit
import WebKit

/// A page's methods for the `klar` command: reading it (a snapshot of its
/// controls with refs, its text as Markdown, links, values) and acting in it
/// (clicks and keys as the person's, typing, menus, scripts, waiting,
/// navigating, screenshots). They act on the request's tab
/// (`CommandLineMethods.pageTab`), which shows it's controlled while they
/// do (`CommandLineControl`). Only a tab's main frame and the same-origin
/// frames in it.
extension CommandLineMethods {
    func registerPageMethods() {
        register("page.info", "The page's title and address, and whether it's loading", changes: false) { request in
            try await self.onPage(request, reading: true) { tab in
                Answer(self.pageData(tab), text: self.pageHeader(tab), untrusted: true)
            }
        }
        register("page.snapshot", "The page's landmarks, headings, text and controls, each with a ref (e12)", changes: false) { request in
            try await self.onPage(request, reading: true) { tab in try await self.snapshot(request, tab) }
        }
        register("page.read", "The page's readable text as Markdown, with its links", changes: false) { request in
            try await self.onPage(request, reading: true) { tab in try await self.read(request, tab) }
        }
        register("page.text", "The text of the page, or of an element", changes: false) { request in
            try await self.onPage(request, reading: true) { tab in
                let limit = request.int("limit") ?? 100_000
                let text = try await self.run("text", [orNull(request.string("selector")), limit], in: tab) as? String ?? ""
                return Answer(text, text: text, untrusted: true)
            }
        }
        register("page.links", "The page's links, optionally those matching a pattern", changes: false) { request in
            try await self.onPage(request, reading: true) { tab in
                let links = try await self.run("links", [orNull(request.string("pattern")), request.int("limit") ?? 200], in: tab)
                    as? [[String: Any]] ?? []
                let lines = links.map { "@\($0["ref"] as? String ?? "")  \($0["text"] as? String ?? "")  \($0["url"] as? String ?? "")" }
                return Answer(links, text: lines.isEmpty ? "No links." : lines.joined(separator: "\n"), untrusted: true)
            }
        }
        register("page.get", "A value from the page: title, url, count, or an element's text, html, value, attr, box, styles", changes: false) { request in
            try await self.onPage(request, reading: true) { tab in
                let what = try request.require("what", "what to get (title, url, text, html, value, attr, count, box…)")
                let value = try await self.run("get", [what, orNull(request.string("selector")), orNull(request.string("name")),
                                                       orNull(request.int("nth"))], in: tab)
                return Answer(orNull(value), text: Self.text(of: value), untrusted: true)
            }
        }
        register("page.is", "Whether an element is visible, hidden, enabled, disabled, checked, editable, focused…", changes: false) { request in
            try await self.onPage(request, reading: true) { tab in
                let state = try request.require("state", "a state (visible, hidden, enabled, disabled, checked…)")
                let selector = try request.require("selector", "an element (a ref like @e3, or a selector)")
                let value = try await self.run("is", [state.lowercased(), selector, orNull(request.int("nth"))], in: tab) as? Bool ?? false
                return Answer(value, text: value ? "true" : "false")
            }
        }
        register("page.find", "Elements by role and name, text, label, placeholder, alt, title or test ID; optionally act on one", changes: true) { request in
            try await self.onPage(request, reading: request.string("action") == nil) { tab in try await self.find(request, tab) }
        }
        register("page.click", "Click an element as the person would (or double-click with count 2)", changes: true) { request in
            try await self.onPage(request) { tab in
                try await self.reportingChanges(request, tab) { try await self.click(request, tab, selector: try self.selector(request)) }
            }
        }
        register("page.hover", "Move the pointer over an element", changes: true) { request in
            try await self.onPage(request) { tab in
                try await self.reportingChanges(request, tab) { try await self.hover(request, tab, selector: try self.selector(request)) }
            }
        }
        register("page.fill", "Replace a field's text, as typed", changes: true) { request in
            try await self.onPage(request) { tab in
                try await self.reportingChanges(request, tab) {
                    try await self.fill(request, tab, selector: try self.selector(request), text: request.string("text") ?? "")
                }
            }
        }
        register("page.type", "Type text into a field (or the focused element) without clearing it", changes: true) { request in
            try await self.onPage(request) { tab in
                try await self.reportingChanges(request, tab) { try await self.type(request, tab) }
            }
        }
        register("page.press", "Press keys or shortcuts: Enter, Tab, Escape, ArrowDown, Meta+A, Shift+Tab…", changes: true) { request in
            try await self.onPage(request) { tab in
                try await self.reportingChanges(request, tab) { try await self.press(request, tab) }
            }
        }
        register("page.select", "Choose options in a menu (<select>) by value or label, or --index", changes: true) { request in
            try await self.onPage(request) { tab in
                try await self.reportingChanges(request, tab) {
                    let values = request.strings("values")
                    guard !values.isEmpty else { throw CommandLineError.usage("Name the option to choose.") }
                    let result = try await self.run("selectOptions", [try self.selector(request), values,
                                                                      ["byIndex": request.bool("index"), "nth": orNull(request.int("nth"))]],
                                                    in: tab) as? [String: Any] ?? [:]
                    let chosen = (result["selected"] as? [String] ?? []).map { "“\($0)”" }.joined(separator: ", ")
                    return "✓ Chose \(chosen) in \(result["describe"] as? String ?? "the menu")"
                }
            }
        }
        register("page.check", "Check (or with checked false, uncheck) a checkbox, radio button or switch", changes: true) { request in
            try await self.onPage(request) { tab in
                try await self.reportingChanges(request, tab) {
                    try await self.setChecked(request, tab, selector: try self.selector(request),
                                              checked: request.params["checked"] == nil || request.bool("checked"))
                }
            }
        }
        register("page.focus", "Focus an element", changes: true) { request in
            try await self.onPage(request) { tab in
                let described = try await self.run("focusElement", [try self.selector(request), orNull(request.int("nth"))], in: tab)
                return Answer(text: "✓ Focused \(described as? String ?? "it")", untrusted: true)
            }
        }
        register("page.scroll", "Scroll the page or an element: up, down, left, right, top, bottom", changes: true) { request in
            try await self.onPage(request) { tab in
                let result = try await self.run("scrollPage", [[
                    "direction": request.string("direction") ?? "down",
                    "amount": request.int("amount") ?? 0,
                    "selector": orNull(request.string("selector")),
                ] as [String: Any]], in: tab) as? [String: Any] ?? [:]
                let top = result["top"] as? Int ?? 0, height = result["height"] as? Int ?? 0
                let edge = result["atBottom"] as? Bool == true ? " (at the bottom)" : result["atTop"] as? Bool == true ? " (at the top)" : ""
                return Answer(result, text: "✓ Scrolled to \(top) of \(height)\(edge)")
            }
        }
        register("page.scrollIntoView", "Scroll an element into view", changes: true) { request in
            try await self.onPage(request) { tab in
                let described = try await self.run("scrollIntoView", [try self.selector(request), orNull(request.int("nth"))], in: tab)
                return Answer(text: "✓ Scrolled to \(described as? String ?? "it")", untrusted: true)
            }
        }
        register("page.eval", "Run JavaScript in the page (an expression, or statements with return) and give its result", changes: true) { request in
            try await self.onPage(request) { tab in try await self.evaluate(request, tab) }
        }
        register("page.wait", "Wait for an element, text, address, the page to load, a script to be true, or some milliseconds", changes: false) { request in
            try await self.onPage(request, reading: true) { tab in try await self.wait(request, tab) }
        }
        register("page.navigate", "Load an address (or a search) in the tab", changes: true) { request in
            try await self.onPage(request) { tab in
                try self.navigate(tab, to: try request.require("url", "an address"))
                return await self.afterNavigation(request, tab)
            }
        }
        register("page.back", "Go back in the tab's history", changes: true) { request in
            try await self.onPage(request) { tab in
                let webView = try await self.webView(of: tab)
                guard webView.canGoBack else { throw CommandLineError("no_history", "There's nothing to go back to.") }
                webView.goBack()
                return await self.afterNavigation(request, tab)
            }
        }
        register("page.forward", "Go forward in the tab's history", changes: true) { request in
            try await self.onPage(request) { tab in
                let webView = try await self.webView(of: tab)
                guard webView.canGoForward else { throw CommandLineError("no_history", "There's nothing to go forward to.") }
                webView.goForward()
                return await self.afterNavigation(request, tab)
            }
        }
        register("page.reload", "Reload the page (hard: without the cache)", changes: true) { request in
            try await self.onPage(request) { tab in
                let webView = try await self.webView(of: tab)
                if request.bool("hard") { webView.reloadFromOrigin() } else { webView.reload() }
                return await self.afterNavigation(request, tab)
            }
        }
        register("page.stop", "Stop loading the page", changes: true) { request in
            try await self.onPage(request) { tab in
                try await self.webView(of: tab).stopLoading()
                return Answer(self.pageData(tab), text: "✓ Stopped \(self.pageHeader(tab))", untrusted: true)
            }
        }
        register("page.screenshot", "A PNG (or JPEG) of what the tab shows, or of an element", changes: false) { request in
            try await self.onPage(request, reading: true) { tab in try await self.screenshot(request, tab) }
        }
        register("page.pdf", "The page as a PDF", changes: false) { request in
            try await self.onPage(request, reading: true) { tab in
                let data = try await self.webView(of: tab).pdf(configuration: WKPDFConfiguration())
                return Answer(["pdf": data.base64EncodedString(), "bytes": data.count], text: "✓ PDF of \(self.pageHeader(tab))", untrusted: true)
            }
        }
    }

    // MARK: - Running in a page

    /// Runs a page command in the request's tab, which shows it's controlled
    /// meanwhile. `reading` lets it act on the tab in front when the session
    /// has none. While the page waits on a dialog it can't answer anything,
    /// so the command fails with `dialog_open` unless it `allowsDialog`.
    func onPage(_ request: Request, reading: Bool = false, allowsDialog: Bool = false,
                _ body: (BrowserTab) async throws -> Answer) async throws -> Answer {
        let tab = try pageTab(request, reading: reading)
        try CommandLineControl.shared.takeControl(of: tab, client: request.client, session: request.session)
        defer { CommandLineControl.shared.commandFinished(in: tab.id) }
        request.session.notePageCommand(in: tab.id)
        if !allowsDialog, let dialog = CommandLineDialogs.shared.blockingDialog(in: tab.id) {
            throw Self.dialogOpen(dialog)
        }
        do {
            return try await body(tab)
        } catch var error as CommandLineError {
            // Failing in a page, it may quote it: what covers an element, the
            // elements a selector matches, a menu's options, a script's error
            error.untrusted = true
            throw error
        }
    }

    /// The tab's web view, in its window unless `inWindow` is false: a
    /// controlled tab gets one (`SplitPanesView.liveTabs`) and keeps it in
    /// its window in the background (`keepsWebViewInWindow`), which takes a
    /// moment after control starts.
    func webView(of tab: BrowserTab, inWindow: Bool = true) async throws -> WKWebView {
        guard !tab.isEmpty else {
            throw CommandLineError("no_page", "\(CommandLineControl.shared.handle(for: tab.id)) has no page yet.",
                                   remedy: "Load one with `klar navigate <url>`.")
        }
        if TabWebViewCoordinator.coordinator(for: tab.id) == nil {
            BrowserWindowSession.owner(ofTab: tab.id)?.tabManager.objectWillChange.send()
        }
        for _ in 0..<80 {
            if let webView = TabWebViewCoordinator.coordinator(for: tab.id)?.webView, !inWindow || webView.window != nil {
                CommandLineRecorder.shared.attach(webView, to: tab.id)
                return webView
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CommandLineError("not_loaded", TabWebViewCoordinator.coordinator(for: tab.id) == nil
                               ? "\(CommandLineControl.shared.handle(for: tab.id)) didn't load its page."
                               : "\(CommandLineControl.shared.handle(for: tab.id)) isn't in a window.",
                               remedy: "`klar tab show \(CommandLineControl.shared.handle(for: tab.id))` brings it up.")
    }

    /// Calls one of the page helpers (`CommandLinePageScript`) in the tab
    func run(_ method: String, _ args: [Any], in tab: BrowserTab) async throws -> Any? {
        let webView = try await webView(of: tab, inWindow: false)
        return try await untilDialog(tab) {
            do {
                return try await webView.callAsyncJavaScript(CommandLinePageScript.call(method), arguments: ["args": args],
                                                             in: nil, contentWorld: CommandLinePageScript.world)
            } catch {
                throw Self.scriptError(error)
            }
        }
    }

    /// Runs a script in the tab's page, giving up on it if the page opens a
    /// dialog meanwhile (`dialog_open`): the page waits for the dialog's
    /// answer, and the script with it
    func untilDialog(_ tab: BrowserTab, _ work: @escaping () async throws -> Any?) async throws -> Any? {
        if let dialog = CommandLineDialogs.shared.blockingDialog(in: tab.id) { throw Self.dialogOpen(dialog) }
        let race = DialogRace()
        let tabID = tab.id
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Task {
                do {
                    let value = try await work()
                    race.finish { race.value = value; continuation.resume() }
                } catch {
                    race.finish { continuation.resume(throwing: error) }
                }
            }
            Task {
                while !race.isDone {
                    if let dialog = CommandLineDialogs.shared.blockingDialog(in: tabID) {
                        race.finish { continuation.resume(throwing: Self.dialogOpen(dialog)) }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        return race.value
    }

    static func dialogOpen(_ dialog: CommandLineDialogs.Dialog) -> CommandLineError {
        var error = CommandLineError("dialog_open", "The page is showing a dialog and waits for its answer: \(dialog.summary).",
                                     remedy: dialog.howToAnswer + ".")
        error.untrusted = true
        return error
    }

    /// A helper's failure (`Error("klar:<code>:<message>")`) as the
    /// command's, else the page's exception as it is
    static func scriptError(_ error: Error) -> CommandLineError {
        let nsError = error as NSError
        let message = nsError.userInfo["WKJavaScriptExceptionMessage"] as? String ?? nsError.localizedDescription
        guard let range = message.range(of: #"klar:[a-z_]+:"#, options: .regularExpression) else {
            return CommandLineError("script_error", message)
        }
        let code = String(message[range].dropFirst(5).dropLast())
        let text = String(message[range.upperBound...])
        let remedy: String? = switch code {
        case "stale_ref", "unknown_ref": "Run `klar snapshot` again for fresh refs."
        case "no_match": "Check the selector, or `klar snapshot -i` for the page's controls and their refs."
        case "not_visible": "Scroll to it, or wait for it: `klar wait <selector>`."
        case "bad_selector": "Use a ref (@e3), CSS, text=…, role=button[name=\"…\"], label=…, or //xpath."
        default: nil
        }
        return CommandLineError(code, text, remedy: remedy)
    }

    func selector(_ request: Request) throws -> String {
        try request.require("selector", "an element (a ref like @e3 from `klar snapshot`, or a selector)")
    }

    func pageData(_ tab: BrowserTab) -> [String: Any] {
        var data = tabData(tab)
        data["canGoBack"] = tab.canGoBack
        data["canGoForward"] = tab.canGoForward
        return data
    }

    func pageHeader(_ tab: BrowserTab) -> String {
        let handle = CommandLineControl.shared.handle(for: tab.id)
        return "\(handle) “\(tab.title.isEmpty ? "Untitled" : tab.title)” \(tab.url)" + (tab.isLoading ? " (loading)" : "")
    }

    static func text(of value: Any?) -> String {
        switch value {
        case nil, is NSNull: "null"
        case let string as String: string
        case let number as NSNumber: number.stringValue
        case let value?:
            (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? String(describing: value)
        }
    }

    // MARK: - Reading

    private func snapshot(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let interactive = request.bool("interactive")
        let selector = request.string("selector")
        let full = request.bool("full")
        let options: [String: Any] = [
            "interactive": interactive,
            "selector": orNull(selector),
            "all": request.bool("all"),
            "limit": full ? 0 : (request.int("limit") ?? 24_000),
        ]
        let result = try await run("snapshot", [options], in: tab) as? [String: Any] ?? [:]
        let lines = result["lines"] as? [String] ?? []
        let title = result["title"] as? String ?? tab.title
        let url = result["url"] as? String ?? tab.url
        let note = result["note"] as? String
        let session = request.session
        let previous = session.lastSnapshots[tab.id]
        let record = CommandLineSnapshotRecord(lines: lines, url: url, title: title, interactive: interactive,
                                               command: session.commandCount)
        if selector == nil { session.lastSnapshots[tab.id] = record }

        var data: [String: Any] = ["title": title, "url": url, "lines": lines]
        if let note { data["note"] = note }
        let handle = CommandLineControl.shared.handle(for: tab.id)
        var text = ["\(handle) “\(title)” \(url)"]
        if let note { text.append(note) }

        if request.bool("diff"), let previous, previous.url == url, previous.interactive == interactive, selector == nil,
           let changes = LineDiff.changes(from: previous.lines, to: lines) {
            let ago = session.commandCount - previous.command
            let unchanged = lines.count - changes.added
            text.append("Changes since your snapshot \(ago == 1 ? "1 command" : "\(ago) commands") ago: "
                        + "\(changes.added) added, \(changes.removed) removed, \(unchanged) lines unchanged (their refs still work)")
            text += changes.lines.isEmpty ? ["(nothing changed)"] : changes.lines
            data["diff"] = changes.lines
        } else {
            text += lines.isEmpty ? ["(nothing on the page)"] : lines
        }
        return Answer(data, text: text.joined(separator: "\n"), untrusted: true)
    }

    private func read(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let webView = try await webView(of: tab, inWindow: false)
        let limit = request.int("limit") ?? 60_000
        let selector = request.string("selector") ?? ""
        let result = try await untilDialog(tab) {
            do {
                return try await webView.callAsyncJavaScript(FindManager.pageTextScript,
                                                             arguments: ["limit": limit, "rootSelector": selector],
                                                             in: nil, contentWorld: CommandLinePageScript.world)
            } catch {
                throw Self.scriptError(error)
            }
        }
        guard let page = result as? [String: Any] else {
            throw CommandLineError("no_match", request.string("selector").map { "Nothing on the page matches \($0)." } ?? "The page has no text.")
        }
        var lines: [String] = []
        if let title = page["title"] as? String, !title.isEmpty { lines.append("# \(title)") }
        if let address = page["url"] as? String { lines.append("Address: \(address)") }
        if let description = page["description"] as? String, !description.isEmpty { lines.append("Description: \(description)") }
        if let selection = page["selection"] as? String, !selection.isEmpty { lines.append("Selected: \(selection)") }
        lines.append("")
        lines.append(page["content"] as? String ?? "")
        return Answer(page, text: lines.joined(separator: "\n"), untrusted: true)
    }

    private func find(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let by = try request.require("by", "how to find (role, text, label, placeholder, alt, title, testid)")
        let value = try request.require("value", "what to look for")
        let matches = try await run("find", [by.lowercased(), value, [
            "name": orNull(request.string("name")),
            "exact": request.bool("exact"),
            "limit": 50,
        ] as [String: Any]], in: tab) as? [[String: Any]] ?? []
        let found = matches.filter { $0["ref"] != nil }
        let lines = found.compactMap { $0["line"] as? String } + matches.compactMap { ($0["more"] as? Int).map { "[\($0) more]" } }
        guard let action = request.string("action")?.lowercased() else {
            return Answer(found, text: lines.isEmpty ? "No matches." : lines.joined(separator: "\n"), untrusted: true)
        }
        guard !found.isEmpty else { throw CommandLineError("no_match", "Nothing on the page matches \(by) “\(value)”.") }
        let index: Int
        if let nth = request.int("nth") {
            guard found.indices.contains(nth) else {
                throw CommandLineError("no_match", "There are \(found.count) matches, not \(nth + 1).")
            }
            index = nth
        } else if found.count == 1 || request.bool("first") {
            index = 0
        } else {
            throw CommandLineError("ambiguous", "\(found.count) elements match:\n" + lines.prefix(10).joined(separator: "\n"),
                                   remedy: "Pick one with --nth N (from 0) or --first, or act on its ref.")
        }
        let selector = "@" + (found[index]["ref"] as? String ?? "")
        return try await reportingChanges(request, tab) {
            switch action {
            case "click": return try await self.click(request, tab, selector: selector)
            case "dblclick": return try await self.click(request, tab, selector: selector, count: 2)
            case "hover": return try await self.hover(request, tab, selector: selector)
            case "fill": return try await self.fill(request, tab, selector: selector, text: request.string("text") ?? "")
            case "check": return try await self.setChecked(request, tab, selector: selector, checked: true)
            case "uncheck": return try await self.setChecked(request, tab, selector: selector, checked: false)
            case "focus": return "✓ Focused \(try await self.run("focusElement", [selector, NSNull()], in: tab) as? String ?? "it")"
            case "text": return try await self.run("get", ["text", selector, NSNull(), NSNull()], in: tab) as? String ?? ""
            default:
                throw CommandLineError.usage("find's action is click, dblclick, hover, fill, check, uncheck, focus or text.")
            }
        }
    }

    // MARK: - Acting

    /// Runs an action and reports what it changed on the page: its address
    /// and title, and the controls that came and went (`--no-changes`
    /// leaves it out),
    /// and the dialogs it opened.
    func reportingChanges(_ request: Request, _ tab: BrowserTab,
                          _ action: () async throws -> String) async throws -> Answer {
        let reports = !request.bool("noChanges")
        let dialogs = CommandLineDialogs.shared
        let dialogMark = dialogs.mark
        let before = reports ? await controls(of: tab) : nil
        let beforeURL = tab.url, beforeTitle = tab.title
        let summary: String
        do {
            summary = try await action()
        } catch let error as CommandLineError where error.code == "dialog_open" && dialogs.mark > dialogMark {
            // The action's script waits on the dialog it opened: it's done
            summary = "✓ Done"
        }
        var dialogLines = dialogs.answered(in: tab.id, after: dialogMark).map { "  dialog: \($0.summary)" }
        var data: [String: Any] = [:]
        if let open = dialogs.dialog(in: tab.id), open.number > dialogMark {
            dialogLines.append("dialog open: \(open.summary)")
            dialogLines.append("  answer it: \(open.howToAnswer)")
            data["dialog"] = open.data
        }
        guard reports else {
            return Answer(data, text: ([summary] + dialogLines).joined(separator: "\n"), untrusted: true)
        }
        if dialogs.blockingDialog(in: tab.id) == nil { await settle(tab) }
        var lines = [summary]
        var changes: [String] = []
        if tab.url != beforeURL { changes.append("  url: \(beforeURL) → \(tab.url)") }
        if tab.title != beforeTitle { changes.append("  title: “\(beforeTitle)” → “\(tab.title)”") }
        if tab.url == beforeURL, let before, let after = await controls(of: tab),
           let diff = LineDiff.changes(from: before, to: after) {
            let shown = diff.lines.prefix(30)
            changes += shown.map { "  " + $0 }
            if diff.lines.count > shown.count { changes.append("  [\(diff.lines.count - shown.count) more changes: `klar snapshot -i --diff`]") }
        }
        // A dialog that came while the page settled
        dialogLines = dialogs.answered(in: tab.id, after: dialogMark).map { "  dialog: \($0.summary)" }
        if let open = dialogs.dialog(in: tab.id), open.number > dialogMark {
            dialogLines.append("dialog open: \(open.summary)")
            dialogLines.append("  answer it: \(open.howToAnswer)")
            data["dialog"] = open.data
        }
        if !changes.isEmpty {
            lines.append("changes:")
            lines += changes
        }
        lines += dialogLines
        data["changes"] = changes
        return Answer(data, text: lines.joined(separator: "\n"), untrusted: true)
    }

    /// The page's controls, as `snapshot -i` lists them
    private func controls(of tab: BrowserTab) async -> [String]? {
        guard let result = try? await run("snapshot", [["interactive": true, "limit": 40_000] as [String: Any]], in: tab)
                as? [String: Any] else { return nil }
        return result["lines"] as? [String]
    }

    /// A moment for the page to answer an action, longer if it started
    /// loading another
    private func settle(_ tab: BrowserTab) async {
        try? await Task.sleep(for: .milliseconds(300))
        if tab.isLoading { _ = await waitForLoad(tab, timeout: 10) }
    }

    private func afterNavigation(_ request: Request, _ tab: BrowserTab) async -> Answer {
        if request.params["wait"] == nil || request.bool("wait") {
            try? await Task.sleep(for: .milliseconds(150))
            if CommandLineDialogs.shared.blockingDialog(in: tab.id) == nil {
                _ = await waitForLoad(tab, timeout: request.double("timeout") ?? 20)
            }
        }
        // The page asks before it's left (beforeunload): it stays until answered
        if let dialog = CommandLineDialogs.shared.blockingDialog(in: tab.id) {
            var data = pageData(tab)
            data["dialog"] = dialog.data
            return Answer(data, text: "\(pageHeader(tab))\ndialog open: \(dialog.summary)\n  answer it: \(dialog.howToAnswer)",
                          untrusted: true)
        }
        return Answer(pageData(tab), text: "✓ \(pageHeader(tab))", untrusted: true)
    }

    func target(_ tab: BrowserTab, selector: String, nth: Int?, allowDisabled: Bool = false) async throws -> [String: Any] {
        try await run("target", [selector, ["nth": orNull(nth), "allowDisabled": allowDisabled] as [String: Any]], in: tab)
            as? [String: Any] ?? [:]
    }

    func click(_ request: Request, _ tab: BrowserTab, selector: String, count: Int? = nil) async throws -> String {
        let nth = request.int("nth")
        let count = count ?? max(request.int("count") ?? 1, 1)
        if request.bool("js") {
            let described = try await run("clickElement", [selector, orNull(nth)], in: tab) as? String ?? "it"
            return "✓ Clicked \(described) (with a script)"
        }
        let point = try await target(tab, selector: selector, nth: nth)
        let described = point["describe"] as? String ?? selector
        if let covered = point["covered"] as? String, !request.bool("force") {
            throw CommandLineError("covered", "\(described) is covered by \(covered).",
                                   remedy: "Close or scroll away what covers it, click with --js, or --force to click there anyway.")
        }
        let button: WebViewInput.MouseButton = switch request.string("button") {
        case "right": .right
        case "middle": .middle
        default: .left
        }
        let webView = try await webView(of: tab)
        try Self.input {
            try WebViewInput.click(x: point["x"] as? Double ?? 0, y: point["y"] as? Double ?? 0, button: button, count: count,
                                   modifiers: Self.modifiers(request.strings("modifiers")), in: webView)
        }
        return "✓ \(count == 2 ? "Double-clicked" : "Clicked") \(described)"
    }

    private func hover(_ request: Request, _ tab: BrowserTab, selector: String) async throws -> String {
        let point = try await target(tab, selector: selector, nth: request.int("nth"), allowDisabled: true)
        let webView = try await webView(of: tab)
        try Self.input {
            try WebViewInput.mouse(.moved, x: point["x"] as? Double ?? 0, y: point["y"] as? Double ?? 0, in: webView)
        }
        return "✓ Pointer over \(point["describe"] as? String ?? selector)"
    }

    private func fill(_ request: Request, _ tab: BrowserTab, selector: String, text: String) async throws -> String {
        let nth = request.int("nth")
        let prepared = try await run("prepareTyping", [selector, ["replace": true, "value": text, "nth": orNull(nth)] as [String: Any]],
                                     in: tab) as? [String: Any] ?? [:]
        let described = prepared["describe"] as? String ?? selector
        if prepared["done"] as? Bool == true {
            return "✓ Set \(described) to “\(prepared["value"] as? String ?? text)”"
        }
        // A field the page wouldn't let have the focus: typing would go
        // elsewhere, so its value is set as a script would
        if prepared["focused"] as? Bool == false {
            _ = try await run("setValue", [selector, text, orNull(nth)], in: tab)
            return "✓ Set \(described) (it didn't take the focus, so its value was set directly)"
        }
        let webView = try await webView(of: tab)
        if text.isEmpty {
            WebViewInput.perform(editingCommands: ["deleteBackward"], in: webView)
        } else {
            WebViewInput.insertText(text, in: webView)
        }
        // Typing that didn't reach it at all. Not just a value other than
        // the text: a page may format what's typed (a card number in groups)
        if !text.isEmpty, try await run("fieldValueIs", [selector, "", orNull(nth)], in: tab) as? Bool == true {
            _ = try await run("setValue", [selector, text, orNull(nth)], in: tab)
            return "✓ Set \(described) (typing didn't reach it, so its value was set directly)"
        }
        return "✓ Filled \(described)"
    }

    private func type(_ request: Request, _ tab: BrowserTab) async throws -> String {
        let text = try request.require("text", "text to type")
        var described = "the focused element"
        if let selector = request.string("selector"), !selector.isEmpty {
            let prepared = try await run("prepareTyping", [selector, ["replace": false, "nth": orNull(request.int("nth"))] as [String: Any]],
                                         in: tab) as? [String: Any] ?? [:]
            described = prepared["describe"] as? String ?? selector
            guard prepared["focused"] as? Bool != false else {
                throw CommandLineError("not_focused", "\(described) didn't take the focus, so typing wouldn't reach it.",
                                       remedy: "`klar fill <selector> <text>` sets it anyway.")
            }
        } else if let focused = try await run("focusedField", [], in: tab) as? String {
            described = focused
        } else {
            throw CommandLineError("no_focus", "Nothing on the page has the focus.", remedy: "Name the field: `klar type <selector> <text>`.")
        }
        let webView = try await webView(of: tab)
        if request.bool("keys") {
            // A key event for each character, for pages that listen for keys
            for character in text {
                let key = String(character)
                try Self.input {
                    if key == "\n" {
                        try WebViewInput.press(key: "Enter", in: webView)
                    } else {
                        try WebViewInput.press(key: key, modifiers: character.isUppercase ? [.shift] : [], in: webView)
                    }
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
        } else {
            WebViewInput.insertText(text, in: webView)
        }
        return "✓ Typed \(text.count) character\(text.count == 1 ? "" : "s") into \(described)"
    }

    private func press(_ request: Request, _ tab: BrowserTab) async throws -> String {
        let chords = request.strings("keys")
        guard !chords.isEmpty else { throw CommandLineError.usage("Name a key to press: Enter, Tab, Escape, Meta+A…") }
        let webView = try await webView(of: tab)
        for chord in chords {
            let (key, modifiers) = try Self.parseChord(chord)
            if let command = Self.editingCommand(key: key, modifiers: modifiers) {
                WebViewInput.perform(editingCommands: [command], in: webView)
            } else {
                try Self.input { try WebViewInput.press(key: key, modifiers: modifiers, in: webView) }
            }
            if chords.count > 1 { try? await Task.sleep(for: .milliseconds(30)) }
        }
        return "✓ Pressed \(chords.joined(separator: ", "))"
    }

    private func setChecked(_ request: Request, _ tab: BrowserTab, selector: String, checked: Bool) async throws -> String {
        let nth = request.int("nth")
        func state() async throws -> (checked: Bool?, describe: String) {
            let result = try await run("checkState", [selector, orNull(nth)], in: tab) as? [String: Any] ?? [:]
            return (result["checked"] as? Bool, result["describe"] as? String ?? selector)
        }
        let before = try await state()
        let verb = checked ? "Checked" : "Unchecked"
        guard before.checked != checked else { return "✓ \(before.describe) was already \(checked ? "checked" : "unchecked")" }
        _ = try await click(request, tab, selector: selector)
        try? await Task.sleep(for: .milliseconds(100))
        if try await state().checked == checked { return "✓ \(verb) \(before.describe)" }
        // A control that didn't take the click (drawn over by a styled
        // stand-in): clicked with a script instead
        _ = try await run("clickElement", [selector, orNull(nth)], in: tab)
        try? await Task.sleep(for: .milliseconds(100))
        guard try await state().checked == checked else {
            throw CommandLineError("unchanged", "\(before.describe) is still \(checked ? "unchecked" : "checked") after clicking it.",
                                   remedy: "Look at it with `klar snapshot -s <selector>`: it may be checked by clicking its label.")
        }
        return "✓ \(verb) \(before.describe)"
    }

    private func evaluate(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let code = try request.require("code", "a script")
        let world: WKContentWorld = request.bool("isolated") ? CommandLinePageScript.world : .page
        let webView = try await webView(of: tab, inWindow: false)
        func body(_ inner: String) -> String {
            """
            const __klarValue = await (async () => {
            \(inner)
            })();
            if (__klarValue === undefined) return '__klar_undefined__';
            const __klarSeen = new WeakSet();
            return JSON.stringify(__klarValue, (key, value) => {
              if (typeof value === 'bigint') return value.toString();
              if (typeof value === 'function') return '[function ' + (value.name || 'anonymous') + ']';
              if (typeof Node !== 'undefined' && value instanceof Node) return value.outerHTML ? value.outerHTML.slice(0, 300) : value.nodeName;
              if (value instanceof Map) return Object.fromEntries(value);
              if (value instanceof Set) return Array.from(value);
              if (value && typeof value === 'object') {
                if (__klarSeen.has(value)) return '[circular]';
                __klarSeen.add(value);
              }
              return value;
            });
            """
        }
        let expression = body("return (\n\(code)\n);"), statements = body(code)
        let result = try await untilDialog(tab) {
            do {
                // An expression first, so `document.title` gives its value
                return try await webView.callAsyncJavaScript(expression, arguments: [:], in: nil, contentWorld: world)
            } catch {
                let message = ((error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String) ?? ""
                guard message.contains("SyntaxError") else { throw Self.scriptError(error) }
                // Statements: a value only with `return`
                do {
                    return try await webView.callAsyncJavaScript(statements, arguments: [:], in: nil, contentWorld: world)
                } catch {
                    throw Self.scriptError(error)
                }
            }
        }
        guard let json = result as? String, json != "__klar_undefined__" else {
            return Answer(NSNull(), text: "undefined", untrusted: true)
        }
        let value = (try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])) ?? json
        return Answer(value, text: Self.text(of: value), untrusted: true)
    }

    private func wait(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        if let milliseconds = request.int("ms") {
            try await Task.sleep(for: .milliseconds(min(max(milliseconds, 0), 600_000)))
            return Answer(text: "✓ Waited \(milliseconds) ms")
        }
        let selector = request.string("selector")
        let state = request.string("state") ?? "visible"
        let text = request.string("text")
        let urlPattern = request.string("url")
        let script = request.string("fn")
        let load = request.bool("load")
        guard selector != nil || text != nil || urlPattern != nil || script != nil || load else {
            throw CommandLineError.usage("Wait for what? An element, --text, --url, --load, --fn, or a number of milliseconds.")
        }
        let timeout = min(request.double("timeout") ?? 10, 600)
        let start = Date()
        var lastError: CommandLineError?
        while true {
            var met = true
            do {
                if met, let urlPattern { met = Self.matches(tab.url, pattern: urlPattern) }
                if met, load { met = !tab.isLoading && (tab.hasLoadedContent || tab.isShowingErrorPage) }
                if met, let selector { met = try await run("exists", [selector, state], in: tab) as? Bool == true }
                if met, let text { met = try await run("hasText", [text], in: tab) as? Bool == true }
                if met, let script {
                    let webView = try await webView(of: tab, inWindow: false)
                    met = try await untilDialog(tab) {
                        try await webView.callAsyncJavaScript("return !!(await (async () => (\n\(script)\n))());", arguments: [:],
                                                              in: nil, contentWorld: .page)
                    } as? Bool == true
                }
                lastError = nil
            } catch let error as CommandLineError {
                // A page that's loading another document can't answer: asked again
                if ["bad_selector", "usage", "dialog_open"].contains(error.code) { throw error }
                lastError = error
                met = false
            } catch {
                met = false
            }
            if met {
                let seconds = String(format: "%.1f", Date().timeIntervalSince(start))
                return Answer(pageData(tab), text: "✓ After \(seconds) s: \(pageHeader(tab))", untrusted: true)
            }
            guard Date().timeIntervalSince(start) < timeout else { break }
            try await Task.sleep(for: .milliseconds(150))
        }
        var what: [String] = []
        if let selector { what.append("\(selector) to be \(state)") }
        if let text { what.append("the text “\(text)”") }
        if let urlPattern { what.append("an address like \(urlPattern)") }
        if load { what.append("the page to load") }
        if script != nil { what.append("the script to be true") }
        throw CommandLineError("timeout", "Waited \(Int(timeout)) s for \(what.joined(separator: " and ")); it didn't happen."
                               + (lastError.map { " (\($0.message))" } ?? ""),
                               remedy: "Wait longer with --timeout, or look at the page with `klar snapshot`.")
    }

    /// An address against a pattern: `*` for anything, else a part of it
    static func matches(_ address: String, pattern: String) -> Bool {
        guard pattern.contains("*") else { return address.localizedCaseInsensitiveContains(pattern) }
        let expression = "^" + pattern.split(separator: "*", omittingEmptySubsequences: false)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: ".*") + "$"
        return address.range(of: expression, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func screenshot(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let webView = try await webView(of: tab)
        let configuration = WKSnapshotConfiguration()
        if let selector = request.string("selector"), !selector.isEmpty {
            _ = try await run("scrollIntoView", [selector, orNull(request.int("nth"))], in: tab)
            let box = try await run("get", ["box", selector, NSNull(), orNull(request.int("nth"))], in: tab) as? [String: Any] ?? [:]
            let zoom = webView.pageZoom * webView.magnification
            let inset = webView.obscuredContentInsets
            let rect = CGRect(x: (box["x"] as? Double ?? 0) * zoom + inset.left, y: (box["y"] as? Double ?? 0) * zoom + inset.top,
                              width: (box["width"] as? Double ?? 0) * zoom, height: (box["height"] as? Double ?? 0) * zoom)
                .intersection(webView.bounds)
            guard !rect.isNull, rect.width >= 1, rect.height >= 1 else {
                throw CommandLineError("not_visible", "\(selector) isn't on screen to take a picture of.")
            }
            configuration.rect = rect
        }
        let image = try await webView.takeSnapshot(configuration: configuration)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw CommandLineError("failed", "The tab didn't give a picture.")
        }
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        let format = request.string("format")?.lowercased() == "jpeg" || request.string("format")?.lowercased() == "jpg" ? "jpeg" : "png"
        let quality = min(max(request.double("quality") ?? 80, 1), 100)
        guard let data = format == "png"
                ? bitmap.representation(using: .png, properties: [:])
                : bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality / 100]) else {
            throw CommandLineError("failed", "The picture couldn't be encoded.")
        }
        return Answer(["image": data.base64EncodedString(), "format": format, "width": cgImage.width, "height": cgImage.height],
                      text: "✓ Picture of \(pageHeader(tab)) (\(cgImage.width)×\(cgImage.height))", untrusted: true)
    }

    // MARK: - Keys

    /// Runs input, turning its failure into the command's
    private static func input(_ body: () throws -> Void) throws {
        do {
            try body()
        } catch WebViewInput.Failure.notInWindow {
            throw CommandLineError("not_in_window", "The tab's page isn't in a window, so it can't take clicks or keys.",
                                   remedy: "Show the tab with `klar tab show <tab>` and try again.")
        }
    }

    static func modifiers(_ names: [String]) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        for name in names.flatMap({ $0.split(separator: ",") }).map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) {
            switch name {
            case "meta", "cmd", "command", "⌘": flags.insert(.command)
            case "control", "ctrl", "⌃": flags.insert(.control)
            case "alt", "option", "opt", "⌥": flags.insert(.option)
            case "shift", "⇧": flags.insert(.shift)
            default: break
            }
        }
        return flags
    }

    /// A key with its modifiers, "Meta+Shift+K" → ("K", ⌘⇧)
    static func parseChord(_ chord: String) throws -> (key: String, modifiers: NSEvent.ModifierFlags) {
        var parts = chord.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "+" itself, and "Shift++"
        if chord.hasSuffix("++") || chord == "+" {
            parts = Array(parts.dropLast(2)) + ["+"]
        }
        guard let last = parts.last, !last.isEmpty else { throw CommandLineError.usage("“\(chord)” isn't a key.") }
        let modifiers = Self.modifiers(Array(parts.dropLast()))
        guard parts.dropLast().count == Self.modifierCount(modifiers) else {
            throw CommandLineError.usage("“\(chord)” has a modifier Klar doesn't know: use Meta, Control, Alt or Shift.")
        }
        var key = Self.keyNames[last.lowercased()] ?? last
        if key.count == 1, modifiers.contains(.shift), key.lowercased() != key.uppercased() { key = key.uppercased() }
        guard key.count == 1 || WebViewInput.keyCodes[key] != nil || key == " " else {
            throw CommandLineError.usage("“\(last)” isn't a key Klar knows.",
                                         remedy: "Keys: a character, Enter, Tab, Escape, Backspace, Delete, Space, Arrow…, Home, End, PageUp, PageDown, F1–F12.")
        }
        return (key, modifiers)
    }

    private static func modifierCount(_ flags: NSEvent.ModifierFlags) -> Int {
        [NSEvent.ModifierFlags.command, .control, .option, .shift].filter { flags.contains($0) }.count
    }

    private static let keyNames: [String: String] = [
        "enter": "Enter", "return": "Enter", "tab": "Tab", "escape": "Escape", "esc": "Escape", "space": " ",
        "backspace": "Backspace", "delete": "Delete", "del": "Delete", "up": "ArrowUp", "down": "ArrowDown",
        "left": "ArrowLeft", "right": "ArrowRight", "arrowup": "ArrowUp", "arrowdown": "ArrowDown",
        "arrowleft": "ArrowLeft", "arrowright": "ArrowRight", "home": "Home", "end": "End", "pageup": "PageUp",
        "pagedown": "PageDown", "f1": "F1", "f2": "F2", "f3": "F3", "f4": "F4", "f5": "F5", "f6": "F6", "f7": "F7",
        "f8": "F8", "f9": "F9", "f10": "F10", "f11": "F11", "f12": "F12",
    ]

    /// What a Mac shortcut does in a text field, as the editing command it
    /// runs: ⌘ shortcuts go through menus, not to the page as keys
    private static func editingCommand(key: String, modifiers: NSEvent.ModifierFlags) -> String? {
        let shift = modifiers.contains(.shift)
        let others = modifiers.subtracting(.shift)
        let select = shift ? "AndModifySelection" : ""
        if others == .command {
            switch key.lowercased() {
            case "a" where !shift: return "selectAll"
            case "c" where !shift: return "copy"
            case "x" where !shift: return "cut"
            case "v": return shift ? "pasteAndMatchStyle" : "paste"
            case "z": return shift ? "redo" : "undo"
            case "arrowleft": return "moveToBeginningOfLine" + select
            case "arrowright": return "moveToEndOfLine" + select
            case "arrowup": return "moveToBeginningOfDocument" + select
            case "arrowdown": return "moveToEndOfDocument" + select
            case "backspace" where !shift: return "deleteToBeginningOfLine"
            default: return nil
            }
        }
        if others == .option {
            switch key.lowercased() {
            case "arrowleft": return "moveWordLeft" + select
            case "arrowright": return "moveWordRight" + select
            case "backspace" where !shift: return "deleteWordBackward"
            case "delete" where !shift: return "deleteWordForward"
            default: return nil
            }
        }
        return nil
    }
}

/// A value for a script's arguments, null when there's none
func orNull<Value>(_ value: Value?) -> Any {
    value.map { $0 as Any } ?? NSNull()
}

/// Which of a script and a dialog came first (`untilDialog`)
final class DialogRace {
    private(set) var isDone = false
    var value: Any?

    func finish(_ body: () -> Void) {
        guard !isDone else { return }
        isDone = true
        body()
    }
}

/// The lines added and removed between two lists of lines, in order: for
/// `snapshot --diff` and the changes an action reports.
enum LineDiff {
    struct Changes {
        /// "+ line" and "- line", in the order they come
        let lines: [String]
        let added: Int
        let removed: Int
    }

    /// Nil when the lists are too long to compare in reasonable time
    static func changes(from old: [String], to new: [String]) -> Changes? {
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let a = Array(old[prefix..<(old.count - suffix)])
        let b = Array(new[prefix..<(new.count - suffix)])
        guard a.count * b.count <= 4_000_000 else { return nil }
        if a.isEmpty || b.isEmpty {
            return Changes(lines: a.map { "- " + $0.trimmingCharacters(in: .whitespaces) }
                                + b.map { "+ " + $0.trimmingCharacters(in: .whitespaces) },
                           added: b.count, removed: a.count)
        }
        // Longest common subsequence, then walked from the start
        let width = b.count + 1
        var table = [Int32](repeating: 0, count: (a.count + 1) * width)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i * width + j] = a[i] == b[j]
                    ? table[(i + 1) * width + j + 1] + 1
                    : max(table[(i + 1) * width + j], table[i * width + j + 1])
            }
        }
        var lines: [String] = []
        var i = 0, j = 0, added = 0, removed = 0
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] {
                i += 1; j += 1
            } else if j < b.count, i == a.count || table[i * width + j + 1] >= table[(i + 1) * width + j] {
                lines.append("+ " + b[j].trimmingCharacters(in: .whitespaces))
                added += 1; j += 1
            } else {
                lines.append("- " + a[i].trimmingCharacters(in: .whitespaces))
                removed += 1; i += 1
            }
        }
        return Changes(lines: lines, added: added, removed: removed)
    }
}
