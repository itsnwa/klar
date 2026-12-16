import AppKit
import WebKit

/// Chrome Web Store APIs that need a view owned by Klar. Requests reach
/// this coordinator on WebKit's authenticated extension messaging channel.
@MainActor
final class ExtensionPageCompatibility {
    nonisolated static let host = "com.itsnwa.klar.extension_pages"
    nonisolated static let sidePanelEventsHost = ExtensionLibraryCompatibility.eventsHost("sidePanel")
    nonisolated static let permissions: Set<String> = ["offscreen", "sidePanel"]
    /// The ChatGPT extension, from the Chrome Web Store: its side panel and
    /// worker get the account the browser is signed in with
    /// (`ChatGPTPanelCookies`, `ChatGPTWorkerSession`)
    nonisolated static let chatGPTExtensionID = "hehggadaopoacecdllhhajmbjkdcmajg"
    /// Debug builds launched with `--trace-chatgpt-extension` log how the
    /// ChatGPT extension's browser connection gets on: names, times and
    /// errors, never what it reads or sends
    nonisolated static var tracesChatGPT: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--trace-chatgpt-extension")
        #else
        false
        #endif
    }

    /// The official ChatGPT extension: its ID, from a package Klar verified
    /// as the Chrome Web Store's (an unpacked extension can claim any ID)
    static func isChatGPT(_ context: WKWebExtensionContext) -> Bool {
        context.uniqueIdentifier == chatGPTExtensionID
            && ExtensionManager.shared.record(for: context.uniqueIdentifier)?.source == .webStore
    }
    nonisolated static let offscreenReasons = [
        "TESTING", "AUDIO_PLAYBACK", "IFRAME_SCRIPTING", "DOM_SCRAPING", "BLOBS", "DOM_PARSER",
        "USER_MEDIA", "DISPLAY_MEDIA", "WEB_RTC", "CLIPBOARD", "LOCAL_STORAGE", "WORKERS",
        "BATTERY_STATUS", "MATCH_MEDIA", "GEOLOCATION",
    ]

    private struct PanelOptions {
        var path: String?
        var enabled: Bool?

        func inheriting(_ defaults: PanelOptions) -> PanelOptions {
            PanelOptions(path: path ?? defaults.path, enabled: enabled ?? defaults.enabled)
        }
    }

    private final class State {
        let context: WKWebExtensionContext
        let folder: URL
        let permissions: Set<String>
        var defaultPanel: PanelOptions
        var tabPanels: [UUID: PanelOptions] = [:]
        var opensOnAction: Bool
        var offscreen: ExtensionHostedPage?
        var panelPorts: [ObjectIdentifier: WKWebExtension.MessagePort] = [:]
        #if DEBUG
        var lastReportedPanelCount: Int?
        #endif

        init(context: WKWebExtensionContext, record: ExtensionRecord, permissions: Set<String>) {
            self.context = context
            folder = record.folderURL.standardizedFileURL.resolvingSymlinksInPath()
            self.permissions = permissions
            let panel = context.webExtension.manifest["side_panel"] as? [String: Any]
            defaultPanel = PanelOptions(path: panel?["default_path"] as? String, enabled: true)
            opensOnAction = record.sidePanelOpensOnAction ?? false
        }

        func options(for tabID: UUID?) -> PanelOptions {
            tabID.flatMap { tabPanels[$0] }?.inheriting(defaultPanel) ?? defaultPanel
        }
    }

    private struct Selection {
        let extensionID: String
        let tabID: UUID?
    }

    private var states: [String: State] = [:]
    private var selections: [UUID: Selection] = [:]
    private var shownPanels: [UUID: ExtensionHostedPage] = [:]

    /// An optional native-messaging grant still goes through WebKit's normal
    /// consent flow. Extensions declaring neither use the channel only for Klar.
    static func usesPrivateTransport(_ webExtension: WKWebExtension, source: ExtensionRecord.Source) -> Bool {
        guard source == .webStore else { return false }
        let required = ExtensionPermissionPrompt.manifestPermissions(of: webExtension)
        let optional = webExtension.manifest["optional_permissions"] as? [String] ?? []
        return !required.isDisjoint(with: transportPermissions)
            && !required.contains("nativeMessaging") && !optional.contains("nativeMessaging")
    }

    /// Every permission whose API Klar provides on this channel
    nonisolated static let transportPermissions = permissions
        .union([ExtensionDownloadCompatibility.permission])
        .union(ExtensionLibraryCompatibility.permissions)
        .union([ExtensionDebuggerCompatibility.permission, ExtensionIdentityCompatibility.permission,
                ExtensionIdleCompatibility.permission])

    /// The permissions of Klar's own APIs an extension can use, so they
    /// aren't listed as unsupported
    static func supportedPermissions(for webExtension: WKWebExtension) -> Set<String> {
        let required = ExtensionPermissionPrompt.manifestPermissions(of: webExtension)
        let optional = webExtension.manifest["optional_permissions"] as? [String] ?? []
        if optional.contains("nativeMessaging"), !required.contains("nativeMessaging") { return [] }
        var supported = permissions.union(ExtensionLibraryCompatibility.permissions)
            .union(ExtensionDownloadCompatibility.permissions)
            .union([ExtensionDebuggerCompatibility.permission, ExtensionIdleCompatibility.permission])
        // One with an `oauth2` client signs in with Chrome's own Google
        // account (identity.getAuthToken), which Klar doesn't have
        if webExtension.manifest["oauth2"] == nil {
            supported.formUnion(ExtensionIdentityCompatibility.permissions)
        }
        return supported.intersection(required)
    }

    func start(_ context: WKWebExtensionContext, record: ExtensionRecord) {
        guard record.source == .webStore else { return }
        let supported = Self.supportedPermissions(for: context.webExtension).intersection(Self.permissions)
        guard !supported.isEmpty else { return }
        states[record.id] = State(context: context, record: record, permissions: supported)
    }

    func stop(_ id: String) {
        if let state = states.removeValue(forKey: id) {
            state.offscreen?.close()
            let ports = Array(state.panelPorts.values)
            state.panelPorts.removeAll()
            for port in ports { port.disconnect() }
        }
        for session in BrowserWindowSession.all where selections[session.id]?.extensionID == id {
            closePanel(in: session)
        }
    }

    func windowDidClose(_ session: BrowserWindowSession) {
        closePanel(in: session)
    }

    func tabDidClose(_ id: UUID) {
        for state in states.values { state.tabPanels.removeValue(forKey: id) }
        for session in BrowserWindowSession.all where selections[session.id]?.tabID == id {
            closePanel(in: session)
        }
    }

    func canOpenPanel(for id: String, in session: BrowserWindowSession) -> Bool {
        guard let state = states[id], state.permissions.contains("sidePanel"),
              session.window != nil,
              session.tabManager.activeTab?.isPrivate != true else { return false }
        let options = state.options(for: session.tabManager.activeTabId)
        guard options.enabled != false, let path = options.path else { return false }
        return (try? bundledPage(path, in: state)) != nil
    }

    /// True if the extension configured the toolbar click to toggle its panel.
    func performAction(for id: String, in session: BrowserWindowSession) -> Bool {
        guard states[id]?.opensOnAction == true, canOpenPanel(for: id, in: session) else { return false }
        if selections[session.id]?.extensionID == id, shownPanels[session.id] != nil {
            closePanel(in: session)
            return true
        }
        do {
            try openPanel(for: id, in: session, tabID: session.tabManager.activeTabId)
            return true
        } catch {
            return false
        }
    }

    func openPanel(for id: String, in session: BrowserWindowSession, tabID: UUID?) throws {
        guard let state = states[id], state.permissions.contains("sidePanel"),
              session.window != nil, session.layoutView != nil,
              session.tabManager.activeTab?.isPrivate != true else {
            throw Self.error("Klar's browser window isn't open.")
        }
        let options = state.options(for: tabID)
        guard options.enabled != false, let path = options.path else {
            throw Self.error("The extension has no enabled side panel here.")
        }
        _ = try bundledPage(path, in: state)
        let specificTab = tabID.flatMap { state.tabPanels[$0]?.path == nil ? nil : $0 }
        selections[session.id] = Selection(extensionID: id, tabID: specificTab)
        refreshPanel(in: session)
        let activeTabID = session.tabManager.activeTabId
        if (specificTab == nil || specificTab == activeTabID), state.options(for: activeTabID).enabled != false,
           shownPanels[session.id]?.context !== state.context {
            closePanel(in: session)
            throw Self.error("Klar couldn't load the side panel.")
        }
    }

    func refreshPanel(in session: BrowserWindowSession) {
        guard let layout = session.layoutView, let selection = selections[session.id],
              let state = states[selection.extensionID],
              session.tabManager.activeTab?.isPrivate != true,
              selection.tabID == nil || selection.tabID == session.tabManager.activeTabId else {
            hidePanel(in: session)
            return
        }
        let options = state.options(for: session.tabManager.activeTabId)
        guard options.enabled != false, let path = options.path,
              let url = try? bundledPage(path, in: state) else {
            hidePanel(in: session)
            return
        }
        // A sign-in tab opened from the panel inherits its opener's space.
        // Use the same profile for websites loaded in the panel.
        let spaceID = session.spaceSelection.spaceIDForNewTab(parentTabId: session.tabManager.activeTabId)
        let profileID = SpaceManager.shared.profileID(ofSpace: spaceID)
        if let current = shownPanels[session.id], current.context === state.context, current.url == url,
           current.sourceProfileID == profileID { return }
        hidePanel(in: session)
        let dataStore = SpaceManager.shared.websiteDataStore(forProfile: profileID)
        guard let page = ExtensionHostedPage(context: state.context, url: url, offscreen: false,
                                             dataStore: dataStore) else { return }
        shownPanels[session.id] = page
        page.openLink = { [weak session] url in
            _ = session?.tabManager.createNewTab(url: url.absoluteString, activate: true)
        }
        page.didClose = { [weak self, weak session, weak page] in
            guard let self, let session, self.shownPanels[session.id] === page else { return }
            self.closePanel(in: session)
        }
        layout.showExtensionPanel(
            page.webView, title: state.context.webExtension.displayName ?? "Extension"
        ) { [weak self, weak session] in
            if let session { self?.closePanel(in: session) }
        }
        page.load()
        notifyPanelChanged(for: page.context)
    }

    private func hidePanel(in session: BrowserWindowSession) {
        let page = shownPanels.removeValue(forKey: session.id)
        page?.close()
        session.layoutView?.hideExtensionPanel()
        if let page { notifyPanelChanged(for: page.context) }
    }

    private func closePanel(in session: BrowserWindowSession) {
        selections.removeValue(forKey: session.id)
        hidePanel(in: session)
    }

    func connectPanelEvents(_ port: WKWebExtension.MessagePort, for context: WKWebExtensionContext) -> Bool {
        guard let state = states[context.uniqueIdentifier], state.context === context,
              state.permissions.contains("sidePanel"), context.hasPermission(.nativeMessaging) else { return false }
        let key = ObjectIdentifier(port)
        state.panelPorts[key] = port
        port.disconnectHandler = { [weak state] _ in
            state?.panelPorts.removeValue(forKey: key)
        }
        return true
    }

    private func notifyPanelChanged(for context: WKWebExtensionContext) {
        guard let state = states[context.uniqueIdentifier], state.context === context else { return }
        for port in Array(state.panelPorts.values) {
            port.sendMessage(["changed": true], completionHandler: nil)
        }
    }

    func receive(
        _ message: Any, from context: WKWebExtensionContext, bridge: ExtensionBrowserBridge,
        savePanelBehavior: (Bool) -> Void, reply: @escaping (Any?, (any Error)?) -> Void
    ) {
        guard let state = states[context.uniqueIdentifier], state.context === context,
              let request = message as? [String: Any], let api = request["api"] as? String,
              let method = request["method"] as? String, state.permissions.contains(api) else {
            return reply(nil, Self.error("This extension doesn't have access to that Klar API."))
        }
        let options = request["options"] as? [String: Any] ?? [:]
        if api == "sidePanel", method == "chatGPTSession" || method == "chatGPTRequest" {
            Task {
                do {
                    let path = method == "chatGPTSession" ? ChatGPTWorkerSession.sessionPath : options["path"] as? String ?? ""
                    reply(try await ChatGPTWorkerSession.fetch(path, query: options["query"] as? String,
                                                               headers: options["headers"] as? [String: String] ?? [:],
                                                               for: state.context), nil)
                } catch {
                    reply(nil, error)
                }
            }
            return
        }
        do {
            if api == "offscreen" {
                try offscreen(method, options: options, in: state, reply: reply)
            } else {
                let response = try sidePanel(method, options: options, target: request["target"] as? [String: Any],
                                             in: state, bridge: bridge, savePanelBehavior: savePanelBehavior)
                reply(response, nil)
            }
        } catch {
            reply(nil, error)
        }
    }

    private func sidePanel(
        _ method: String, options: [String: Any], target: [String: Any]?, in state: State,
        bridge: ExtensionBrowserBridge, savePanelBehavior: (Bool) -> Void
    ) throws -> Any? {
        switch method {
        case "getContexts":
            let windows = options["windows"] as? [[String: Any]] ?? []
            let contexts = windows.compactMap { target -> [String: Any]? in
                guard let windowID = target["id"] as? Int,
                      let window = bridge.window(matching: target, for: state.context),
                      let session = window.session,
                      let page = shownPanels[session.id], page.context === state.context else { return nil }
                var info = page.contextInfo
                info["windowId"] = windowID
                if let tabID = selections[session.id]?.tabID,
                   let index = window.openTabIDs.firstIndex(of: tabID),
                   let tabs = target["tabs"] as? [[String: Int]],
                   let tab = tabs.first(where: { $0["index"] == index }),
                   let extensionTabID = tab["id"] {
                    info["tabId"] = extensionTabID
                }
                return info
            }
            #if DEBUG
            if Self.tracesChatGPT, state.context.uniqueIdentifier == Self.chatGPTExtensionID,
               state.lastReportedPanelCount != contexts.count {
                state.lastReportedPanelCount = contexts.count
                logInfo(.extensions, "ChatGPT browser control saw \(contexts.count) visible panels")
            }
            #endif
            return contexts
        #if DEBUG
        case "reportWorkerStatus":
            guard Self.tracesChatGPT, state.context.uniqueIdentifier == Self.chatGPTExtensionID else { return nil }
            if let step = options["step"] as? String, ["tool call", "tool error", "kernel reply", "klar api"].contains(step),
               let detail = options["detail"] as? String {
                // A tool's name, or a failed call's error text, on one line
                let line = String(detail.prefix(300)).components(separatedBy: .newlines).joined(separator: " ")
                logInfo(.extensions, "ChatGPT browser control \(step): \(line)")
                return nil
            }
            guard let step = options["step"] as? String,
                  ["worker session", "tunnel registration", "tunnel polling"].contains(step),
                  let status = options["status"] as? Int,
                  status == 0 || (100...599).contains(status) else { return nil }
            var outcome = status == 0 ? "request ended before a response" : "HTTP \(status)"
            if step == "worker session", let sessionShape = options["sessionShape"] as? String,
               ["empty session", "session fields present", "unexpected payload", "unreadable payload"].contains(sessionShape) {
                outcome += " (\(sessionShape))"
            }
            logInfo(.extensions, "ChatGPT browser control \(step) \(outcome)")
            return nil
        #endif
        case "getLayout":
            return ["side": "right"]
        case "getPanelBehavior":
            return ["openPanelOnActionClick": state.opensOnAction]
        case "setPanelBehavior":
            if let enabled = options["openPanelOnActionClick"] as? Bool {
                state.opensOnAction = enabled
                savePanelBehavior(enabled)
            }
            return nil
        default:
            break
        }

        var window: ExtensionBrowserWindow?
        var tabID: UUID?
        if let target {
            window = bridge.window(matching: target, for: state.context)
            guard let window, window.session?.window != nil else {
                throw Self.error("Klar couldn't identify the extension's browser window.")
            }
            if let index = target["tabIndex"] as? Int {
                guard window.openTabIDs.indices.contains(index) else { throw Self.error("That tab has closed.") }
                tabID = window.openTabIDs[index]
            }
        }
        if options["tabId"] != nil, tabID == nil {
            throw Self.error("Klar couldn't identify the extension's tab.")
        }

        switch method {
        case "getOptions":
            let panel = state.options(for: tabID)
            var result: [String: Any] = ["enabled": panel.enabled ?? true]
            result["path"] = panel.path
            result["tabId"] = options["tabId"]
            return result
        case "setOptions":
            var panel = tabID.flatMap { state.tabPanels[$0] } ?? (tabID == nil ? state.defaultPanel : PanelOptions())
            if let path = options["path"] as? String {
                _ = try bundledPage(path, in: state)
                panel.path = path
            }
            if let enabled = options["enabled"] as? Bool { panel.enabled = enabled }
            if let tabID {
                state.tabPanels[tabID] = panel
            } else {
                state.defaultPanel = panel
            }
            for session in BrowserWindowSession.all where selections[session.id]?.extensionID == state.context.uniqueIdentifier {
                refreshPanel(in: session)
            }
            return nil
        case "open":
            guard let session = window?.session, NSApp.isActive,
                  session.window?.isKeyWindow == true, session.tabManager.activeTab?.isPrivate != true else {
                throw Self.error("The side panel can only open in the active browser window.")
            }
            let activeTab = window?.activeTab(for: state.context)
            guard options["userGesture"] as? Bool == true
                    || activeTab.map({ state.context.hasActiveUserGesture(in: $0) }) == true else {
                throw Self.error("Opening the side panel requires a user action.")
            }
            try openPanel(for: state.context.uniqueIdentifier, in: session, tabID: tabID)
            return nil
        case "close":
            guard let session = window?.session, let selection = selections[session.id],
                  selection.extensionID == state.context.uniqueIdentifier,
                  tabID == nil || selection.tabID == tabID else { return nil }
            closePanel(in: session)
            return nil
        default:
            throw Self.error("Unknown side panel method.")
        }
    }

    private func offscreen(
        _ method: String, options: [String: Any], in state: State,
        reply: @escaping (Any?, (any Error)?) -> Void
    ) throws {
        switch method {
        case "createDocument":
            guard state.offscreen == nil else { throw Self.error("Only one offscreen document can be open.") }
            guard let path = options["url"] as? String, let reasons = options["reasons"] as? [String],
                  !reasons.isEmpty, reasons.allSatisfy(Self.offscreenReasons.contains),
                  let justification = options["justification"] as? String,
                  !justification.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Self.error("An offscreen document needs a URL, reasons and justification.")
            }
            let url = try bundledPage(path, in: state, htmlOnly: true)
            #if DEBUG
            let traceControlHost = Self.tracesChatGPT
                && state.context.uniqueIdentifier == Self.chatGPTExtensionID && url.path == "/js-kernel-offscreen.html"
            if traceControlHost { logInfo(.extensions, "ChatGPT browser control requested its offscreen host") }
            #endif
            guard let page = ExtensionHostedPage(context: state.context, url: url, offscreen: true) else {
                throw Self.error("Klar couldn't create the offscreen document.")
            }
            state.offscreen = page
            page.didClose = { [weak state, weak page] in
                if state?.offscreen === page { state?.offscreen = nil }
            }
            page.didLoad = { [weak page] error in
                #if DEBUG
                if traceControlHost {
                    logInfo(.extensions, error == nil
                        ? "ChatGPT browser control offscreen host loaded"
                        : "ChatGPT browser control offscreen host failed to load")
                }
                #endif
                if let error {
                    page?.close()
                    reply(nil, error)
                } else {
                    if Set(reasons) == ["AUDIO_PLAYBACK"] { page?.watchAudio() }
                    reply(nil, nil)
                }
            }
            page.load()
        case "closeDocument":
            guard let page = state.offscreen else { throw Self.error("No offscreen document is open.") }
            page.close()
            reply(nil, nil)
        case "getContext":
            reply(state.offscreen?.contextInfo, nil)
        default:
            throw Self.error("Unknown offscreen method.")
        }
    }

    /// Resolve within the extension's own origin and installed package.
    private func bundledPage(_ path: String, in state: State, htmlOnly: Bool = false) throws -> URL {
        let base = state.context.baseURL
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL,
              url.scheme == base.scheme, url.host == base.host,
              url.user == nil, url.password == nil, url.port == nil else {
            throw Self.error("Use a page from the extension's own package.")
        }
        let resource = state.folder.appendingPathComponent(url.path).standardizedFileURL.resolvingSymlinksInPath()
        let attributes = try? resource.resourceValues(forKeys: [.isRegularFileKey])
        guard resource.path.hasPrefix(state.folder.path + "/"), attributes?.isRegularFile == true,
              !htmlOnly || ["html", "htm"].contains(resource.pathExtension.lowercased()) else {
            throw Self.error("The extension page couldn't be found.")
        }
        return url
    }

    private static func error(_ message: String) -> ExtensionManager.DelegateError {
        .unavailable(message)
    }
}

/// An extension page outside Klar's tab list, sharing WebKit's extension
/// origin and messaging but running in a separate view from the background.
@MainActor
private final class ExtensionHostedPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    let context: WKWebExtensionContext
    let url: URL
    let webView: WKWebView
    let offscreen: Bool
    let sourceProfileID: UUID?
    private let chatGPTCookies: ChatGPTPanelCookies?
    private let contextID = UUID().uuidString.lowercased()
    private let documentID = UUID().uuidString.lowercased()
    private var audioMonitor: Task<Void, Never>?
    private var pendingNavigation: WKNavigation?
    /// An offscreen document has loaded, and listens for its extension's
    /// messages: it's ready once both are true, or a second after it loaded.
    private var hasLoaded = false
    private var isListening = false
    private var listeningRelay: ScriptMessageRelay?
    private var isClosed = false
    var didLoad: ((Error?) -> Void)?
    var didClose: (() -> Void)?
    var openLink: ((URL) -> Void)?

    var contextInfo: [String: Any] {
        ["contextType": offscreen ? "OFFSCREEN_DOCUMENT" : "SIDE_PANEL", "contextId": contextID, "documentId": documentID,
         "documentOrigin": "\(url.scheme ?? "")://\(url.host ?? "")", "documentUrl": url.absoluteString,
         "frameId": 0, "incognito": false, "tabId": -1, "windowId": -1]
    }

    init?(context: WKWebExtensionContext, url: URL, offscreen: Bool, dataStore: WKWebsiteDataStore? = nil) {
        guard let configuration = ExtensionBrowserBridge.configurationForHostedPage(in: context) else { return nil }
        if let dataStore { configuration.websiteDataStore = dataStore }
        let cookies = offscreen ? nil : dataStore.flatMap {
            ChatGPTPanelCookies(context: context, panelURL: url, source: $0)
        }
        chatGPTCookies = cookies
        if let cookies {
            configuration.websiteDataStore = cookies.dataStore
            // WebKit holds every frame in an extension's view to Manifest V3's
            // rules (no 'unsafe-inline', 'unsafe-eval' or blob: workers), the
            // websites in it too, where Chrome holds only the extension's own
            // pages to them: the frames ChatGPT draws parts of its answers in
            // (cdn.platform.openai.com) failed, as "This response couldn't
            // load". The panel's page keeps the policy WebKit serves it with;
            // its frames follow their own sites'.
            let setMode = Selector(("_setContentSecurityPolicyModeForExtension:"))
            if configuration.responds(to: setMode) {
                // _WKContentSecurityPolicyModeForExtensionNone; not KVC-compliant
                typealias SetMode = @convention(c) (AnyObject, Selector, UInt) -> Void
                unsafeBitCast(configuration.method(for: setMode), to: SetMode.self)(configuration, setMode, 0)
            }
        }
        #if DEBUG
        // What goes wrong in the ChatGPT panel's frames: errors, failed loads
        // and refused content, with the frame's host, in the trace
        if cookies != nil, ExtensionPageCompatibility.tracesChatGPT {
            if configuration.userContentController === context.webViewConfiguration?.userContentController {
                configuration.userContentController = WKUserContentController()
            }
            configuration.userContentController.addUserScript(WKUserScript(
                source: Self.panelTraceScript, injectionTime: .atDocumentStart, forMainFrameOnly: false
            ))
            configuration.userContentController.add(PanelTraceRelay(), name: "klarPanelTrace")
        }
        #endif
        if offscreen {
            // Its own controller, unless it has one already (for sandboxed pages)
            if configuration.userContentController === context.webViewConfiguration?.userContentController {
                configuration.userContentController = WKUserContentController()
            }
            configuration.userContentController.addUserScript(WKUserScript(
                source: "Object.defineProperty(globalThis, 'klarOffscreenDocument', { value: true });",
                injectionTime: .atDocumentStart, forMainFrameOnly: true
            ))
        }
        self.context = context
        self.url = url
        self.offscreen = offscreen
        sourceProfileID = dataStore?.identifier
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 380, height: 600), configuration: configuration)
        super.init()
        webView.isInspectable = context.isInspectable
        webView.navigationDelegate = self
        webView.uiDelegate = self
        if offscreen {
            let relay = ScriptMessageRelay { [weak self] in self?.documentListens() }
            listeningRelay = relay
            configuration.userContentController.add(relay, name: ExtensionCompatibility.offscreenListeningHandler)
        } else {
            isListening = true
        }
    }

    #if DEBUG
    private static let panelTraceScript = #"""
        (() => {
          const post = (kind, text) => {
            try { webkit.messageHandlers.klarPanelTrace.postMessage(`${location.host || location.protocol} ${kind}: ${String(text).slice(0, 300)}`); } catch {}
          };
          const describe = (value) => value?.stack ?? value?.message ?? (typeof value === "object" ? JSON.stringify(value)?.slice(0, 200) : String(value));
          for (const level of ["error", "warn"]) {
            const original = console[level];
            console[level] = (...args) => { post(`console.${level}`, args.map(describe).join(" ")); return original.apply(console, args); };
          }
          addEventListener("error", (event) => post("error", event.message || `${event.target?.tagName ?? "?"} ${event.target?.src ?? event.target?.href ?? ""}`), true);
          addEventListener("unhandledrejection", (event) => post("rejection", describe(event.reason)));
          addEventListener("securitypolicyviolation", (event) => post("csp", `${event.violatedDirective} ${event.blockedURI}`));
        })();
        """#
    #endif

    func load() {
        pendingNavigation = webView.load(URLRequest(url: url))
        if pendingNavigation == nil {
            finishLoad(ExtensionManager.DelegateError.unavailable("Klar couldn't load the extension page."))
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        chatGPTCookies?.stop()
        audioMonitor?.cancel()
        if listeningRelay != nil {
            webView.configuration.userContentController.removeScriptMessageHandler(
                forName: ExtensionCompatibility.offscreenListeningHandler
            )
            listeningRelay = nil
        }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        didClose?()
        finishLoad(ExtensionManager.DelegateError.unavailable("The extension page closed before loading."))
    }

    func watchAudio() {
        audioMonitor = Task { [weak self] in
            let clock = ContinuousClock()
            var lastPlaying = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let webView = self?.webView else { return }
                let playing = await webView.requestMediaPlaybackState() == .playing
                if playing { lastPlaying = clock.now }
                if clock.now - lastPlaying >= .seconds(30) {
                    self?.close()
                    return
                }
            }
        }
    }

    private func finishLoad(_ error: Error?) {
        let completion = didLoad
        didLoad = nil
        pendingNavigation = nil
        completion?(error)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === pendingNavigation else { return }
        hasLoaded = true
        if isListening {
            finishLoad(nil)
        } else {
            // A document that never listens is ready a second after it loaded
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.finishLoad(nil)
            }
        }
    }

    private func documentListens() {
        guard !isListening else { return }
        isListening = true
        if hasLoaded { finishLoad(nil) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === pendingNavigation { finishLoad(error) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation === pendingNavigation { finishLoad(error) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        close()
    }

    func webViewDidClose(_ webView: WKWebView) {
        close()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // The ChatGPT panel's frames: chatgpt.com with its cookies brought up
        // to date first. The frames it puts in its answers (on hosts its own
        // policy allows) load as they would, without cookies (the panel's
        // store has only chatgpt.com's); a link clicked in one opens in a tab.
        if let chatGPTCookies, action.targetFrame?.isMainFrame == false, let destination = action.request.url {
            if chatGPTCookies.isChatGPT(destination) {
                await chatGPTCookies.refresh()
                return !isClosed && chatGPTCookies.hasSiteAccess ? .allow : .cancel
            }
            if action.navigationType == .linkActivated, ["http", "https"].contains(destination.scheme ?? "") {
                openExternalLink(destination)
                return .cancel
            }
            #if DEBUG
            if ExtensionPageCompatibility.tracesChatGPT, let host = destination.host {
                logInfo(.extensions, "ChatGPT side panel frame from \(host)")
            }
            #endif
            return .allow
        }
        guard action.targetFrame?.isMainFrame == true, let destination = action.request.url else {
            return .allow
        }
        if destination.scheme == url.scheme, destination.host == url.host {
            return .allow
        }
        if !offscreen, action.navigationType == .linkActivated { openExternalLink(destination) }
        return .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if !offscreen, let url = action.request.url { openExternalLink(url) }
        return nil
    }

    private func openExternalLink(_ url: URL) {
        guard ["http", "https"].contains(url.scheme ?? "") else { return }
        openLink?(url)
    }
}

#if DEBUG
/// Logs what the ChatGPT panel's trace script reports
private final class PanelTraceRelay: NSObject, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let line = message.body as? String else { return }
        logInfo(.extensions, "ChatGPT side panel \(line.components(separatedBy: .newlines).joined(separator: " "))")
    }
}
#endif

/// Passes a page's script message on, without the controller holding its receiver
private final class ScriptMessageRelay: NSObject, WKScriptMessageHandler {
    private let receive: @MainActor () -> Void

    init(_ receive: @escaping @MainActor () -> Void) {
        self.receive = receive
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        receive()
    }
}

/// The ChatGPT extension's background worker signs in with the browser's
/// account, as in Chrome. WebKit sends the worker's fetch from the
/// extension's origin to chatgpt.com without its SameSite=Lax session cookie,
/// so the session lookup comes back empty and the worker never connects to
/// the browser. Klar makes that one request with the shared profile's
/// chatgpt.com cookies and hands the worker the answer; its later requests
/// carry the access token from it. Nothing here is logged, and nothing is
/// written to any cookie store. Only for the official extension, with access
/// to chatgpt.com: what Chrome gives it.
@MainActor
private enum ChatGPTWorkerSession {
    static let sessionPath = "/api/auth/session"
    private static let site = URL(string: "https://chatgpt.com")!

    /// The worker's GET requests that need the account's cookies: its
    /// session lookup, and its identity for browser control
    /// (`/backend-api/aura/identity`), which the chat API's token alone
    /// doesn't sign in
    static func allows(_ path: String) -> Bool {
        path == sessionPath || (path.hasPrefix("/backend-api/aura/") && !path.contains(".."))
    }

    /// Headers the worker set that go along; never cookies, the host or
    /// the origin, which are Klar's to set
    private static let forwardedHeaders: Set<String> = [
        "authorization", "chatgpt-account-id", "accept", "accept-language", "oai-device-id", "oai-language",
        "oai-client-version", "x-openai-target-path", "x-openai-target-route",
    ]

    static func fetch(_ path: String, query: String?, headers: [String: String],
                      for context: WKWebExtensionContext) async throws -> [String: Any] {
        var components = URLComponents(url: site, resolvingAgainstBaseURL: false)!
        components.path = path
        components.percentEncodedQuery = query.flatMap { $0.isEmpty ? nil : $0 }
        guard allows(path), let url = components.url, url.host() == site.host(),
              ExtensionPageCompatibility.isChatGPT(context), context.hasAccess(to: url) else {
            throw ExtensionManager.DelegateError.unavailable("Klar can't make this request.")
        }
        let store = SpaceManager.shared.websiteDataStore(forProfile: nil)
        let cookies = await store.httpCookieStore.allCookies().filter { cookie in
            (cookie.domain == "chatgpt.com" || cookie.domain == ".chatgpt.com") && cookie.isSecure
                && cookie.path.hasPrefix("/") && (cookie.expiresDate.map { $0 > Date() } ?? true)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        for (name, value) in headers where forwardedHeaders.contains(name.lowercased()) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        for (name, value) in HTTPCookie.requestHeaderFields(with: cookies) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.setValue(WebViewConfiguration.safariUserAgent, forHTTPHeaderField: "User-Agent")
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: RefusingRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, data.count <= 1_000_000 else {
            throw ExtensionManager.DelegateError.unavailable("The request failed.")
        }
        return ["status": http.statusCode, "body": String(decoding: data, as: UTF8.self)]
    }
}

/// Answers a redirect with the redirect itself, as the worker's
/// `redirect: "error"` fetch expects.
nonisolated private final class RefusingRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The ChatGPT extension's side panel signs in with the browser's account.
/// WebKit leaves a site's SameSite=Lax cookies out of its frames in an
/// extension's page, so chatgpt.com in the panel would be signed out: the
/// panel gets a website data store of its own, in memory, with copies of the
/// secure chatgpt.com cookies of the space it opens tabs in, marked
/// SameSite=None (Strict ones left out), kept up to date as they change and
/// gone with the panel. The space's own cookies are only read.
@MainActor
private final class ChatGPTPanelCookies: NSObject, WKHTTPCookieStoreObserver {
    private static let host = "chatgpt.com"
    private static let site = URL(string: "https://chatgpt.com/")!

    private struct CookieKey: Hashable {
        let name: String
        let domain: String
        let path: String

        init(_ cookie: HTTPCookie) {
            name = cookie.name
            domain = cookie.domain
            path = cookie.path
        }
    }

    let dataStore: WKWebsiteDataStore
    private let source: WKHTTPCookieStore
    private let context: WKWebExtensionContext
    private var mirrored: [CookieKey: HTTPCookie] = [:]
    private var refreshTask: Task<Void, Never>?
    private var refreshRequested = false
    private var isStopped = false

    var hasSiteAccess: Bool { context.hasAccess(to: Self.site) }

    init?(context: WKWebExtensionContext, panelURL: URL, source: WKWebsiteDataStore) {
        guard ExtensionPageCompatibility.isChatGPT(context),
              panelURL.path == "/codex-work-sidepanel.html", source.isPersistent,
              context.hasAccess(to: Self.site) else { return nil }
        dataStore = .nonPersistent()
        self.context = context
        self.source = source.httpCookieStore
        super.init()
        self.source.add(self)
    }

    func isChatGPT(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == Self.host && (url.port == nil || url.port == 443)
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        requestRefresh()
    }

    func refresh() async {
        requestRefresh()
        await refreshTask?.value
    }

    private func requestRefresh() {
        guard !isStopped else { return }
        refreshRequested = true
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshUntilCurrent()
        }
    }

    func stop() {
        isStopped = true
        source.remove(self)
        refreshTask?.cancel()
        mirrored.removeAll()
    }

    private func refreshUntilCurrent() async {
        defer { refreshTask = nil }
        while refreshRequested && !Task.isCancelled {
            refreshRequested = false
            await refreshCopies()
        }
    }

    private func refreshCopies() async {
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            source.getAllCookies { continuation.resume(returning: $0) }
        }
        guard !isStopped else { return }
        var next: [CookieKey: HTTPCookie] = [:]
        if hasSiteAccess {
            for cookie in cookies {
                guard let copy = Self.panelCopy(of: cookie) else { continue }
                next[CookieKey(copy)] = copy
            }
        }

        let target = dataStore.httpCookieStore
        for (key, old) in mirrored where next[key] == nil {
            await target.deleteCookie(old)
            guard !isStopped else { return }
        }
        var changed: [HTTPCookie] = []
        for (key, cookie) in next {
            if let old = mirrored[key], old.value == cookie.value, old.expiresDate == cookie.expiresDate,
               old.isHTTPOnly == cookie.isHTTPOnly, old.isSessionOnly == cookie.isSessionOnly { continue }
            changed.append(cookie)
        }
        if !changed.isEmpty { await target.setCookies(changed) }
        if !isStopped { mirrored = next }
    }

    private static func panelCopy(of cookie: HTTPCookie) -> HTTPCookie? {
        guard cookie.domain == host || cookie.domain == "." + host,
              cookie.isSecure, cookie.sameSitePolicy != HTTPCookieStringPolicy.sameSiteStrict,
              cookie.expiresDate.map({ $0 > Date() }) ?? true,
              var properties = cookie.properties else { return nil }
        properties[.sameSitePolicy] = "None"
        guard let copy = HTTPCookie(properties: properties), copy.isSecure,
              copy.isHTTPOnly == cookie.isHTTPOnly, copy.isSessionOnly == cookie.isSessionOnly,
              copy.domain == cookie.domain, copy.path == cookie.path,
              copy.expiresDate == cookie.expiresDate else { return nil }
        return copy
    }
}
