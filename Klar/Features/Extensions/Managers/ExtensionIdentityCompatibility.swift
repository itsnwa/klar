import AppKit
import WebKit

/// Chrome's identity API while WebKit lacks it: signing in to a service on
/// its own website (`launchWebAuthFlow`), which ends as the site redirects to
/// the extension's address at chromiumapp.org (`getRedirectURL`). That
/// address isn't a real site: Klar stops the navigation and hands the
/// extension the address, with the service's answer in it.
///
/// An interactive sign-in is a tab like any other, so saved passwords,
/// passkeys and the site's own popups work, closed once it's done. One that
/// isn't runs out of sight, for a service the person is signed in to already.
/// Both use the profile of the space in front, never a private tab's.
///
/// Google accounts signed in to the browser itself (`getAuthToken`) are
/// Chrome's alone: there are none, as in a Chrome no one signed in to.
@MainActor
final class ExtensionIdentityCompatibility {
    nonisolated static let permission = "identity"
    /// What a manifest may list for the rest of the API
    nonisolated static let permissions: Set<String> = ["identity", "identity.email"]

    /// Chrome's words, which extensions tell the failures apart by
    fileprivate enum Failure: String, LocalizedError {
        case pageLoad = "Authorization page could not be loaded."
        case timedOut = "Authorization page load timed out."
        case interactionRequired = "User interaction required. Try setting `abortOnLoadForNonInteractive` and `timeoutMsForNonInteractive` if multiple navigations are required to reach the final redirect URL."
        case rejected = "The user did not approve access."

        var errorDescription: String? { rawValue }
    }

    /// An interactive sign-in, by the tab it's in
    private struct TabFlow {
        let owner: String
        let finish: (Result<URL, any Error>) -> Void
    }

    private var tabFlows: [UUID: TabFlow] = [:]
    private var hiddenFlows: [ObjectIdentifier: HiddenAuthFlow] = [:]
    private var ports: [ObjectIdentifier: (owner: String, port: WKWebExtension.MessagePort)] = [:]

    /// Chrome's longest, and what it is unless the extension says
    private static let longestTimeout: TimeInterval = 60

    func receive(_ method: String, options: [String: Any], context: WKWebExtensionContext) async throws -> Any? {
        guard method == "launchWebAuthFlow" else {
            throw ExtensionManager.DelegateError.unavailable("Klar doesn't support identity.\(method).")
        }
        guard let address = options["url"] as? String, let url = URL(string: address),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host()?.isEmpty == false else {
            throw Failure.pageLoad
        }
        let owner = context.uniqueIdentifier
        let redirect = if options["interactive"] as? Bool == true {
            try await signInInTab(url, owner: owner)
        } else {
            try await signInHidden(
                url, owner: owner,
                failsOnLoad: options["abortOnLoadForNonInteractive"] as? Bool ?? true,
                timeout: (options["timeoutMsForNonInteractive"] as? Double).map { min(max($0 / 1000, 0), Self.longestTimeout) }
                    ?? Self.longestTimeout
            )
        }
        return redirect.absoluteString
    }

    /// Where an extension's sign-ins end: any page of its chromiumapp.org address
    fileprivate static func isRedirect(_ url: URL, for owner: String) -> Bool {
        url.scheme?.lowercased() == "https" && url.host()?.lowercased() == "\(owner).chromiumapp.org"
    }

    // MARK: - In a tab

    private func signInInTab(_ url: URL, owner: String) async throws -> URL {
        let session = BrowserWindowSession.current
        guard session.window != nil else {
            throw ExtensionManager.DelegateError.unavailable("Klar's browser window isn't open.")
        }
        // Asked for by the person, as a link from another app is
        let tabID = session.tabManager.createNewTab(url: url.absoluteString, isExternalURL: true, isPrivate: false)
        return try await withCheckedThrowingContinuation { continuation in
            tabFlows[tabID] = TabFlow(owner: owner) { continuation.resume(with: $0) }
        }
    }

    /// A tab's page is about to go to `url`: true if that ends a sign-in an
    /// extension started in it, which closes the tab instead.
    func finishSignIn(in tab: BrowserTab, at url: URL?, tabManager: TabManager?) -> Bool {
        guard let flow = tabFlows[tab.id], let url, Self.isRedirect(url, for: flow.owner) else { return false }
        tabFlows.removeValue(forKey: tab.id)
        flow.finish(.success(url))
        tabManager?.closeTab(tab)
        return true
    }

    func tabDidClose(_ id: UUID) {
        tabFlows.removeValue(forKey: id)?.finish(.failure(Failure.rejected))
    }

    // MARK: - Out of sight

    private func signInHidden(_ url: URL, owner: String, failsOnLoad: Bool, timeout: TimeInterval) async throws -> URL {
        let session = BrowserWindowSession.current
        let spaceID = session.spaceSelection.spaceIDForNewTab(parentTabId: nil)
        let profileID = SpaceManager.shared.profileID(ofSpace: spaceID)
        let flow = HiddenAuthFlow(owner: owner, failsOnLoad: failsOnLoad,
                                  dataStore: SpaceManager.shared.websiteDataStore(forProfile: profileID))
        let key = ObjectIdentifier(flow)
        hiddenFlows[key] = flow
        defer { hiddenFlows.removeValue(forKey: key) }
        return try await flow.run(url, timeout: timeout)
    }

    // MARK: - Keeping the extension running

    /// Open while an extension waits for a sign-in, which can take longer than
    /// WebKit keeps a worker that's doing nothing: the answer would find no
    /// one. WebKit leaves one running for two minutes after it last sent
    /// something on a port, which `klar-compat.js` does every 30 seconds.
    func connect(_ port: WKWebExtension.MessagePort, owner: String) {
        let key = ObjectIdentifier(port)
        ports[key] = (owner, port)
        port.disconnectHandler = { [weak self] _ in
            self?.ports.removeValue(forKey: key)
        }
    }

    func stop(owner: String) {
        for (key, entry) in ports where entry.owner == owner {
            ports.removeValue(forKey: key)
            entry.port.disconnect()
        }
        for (id, flow) in tabFlows where flow.owner == owner {
            tabFlows.removeValue(forKey: id)
            flow.finish(.failure(Failure.rejected))
        }
        for flow in hiddenFlows.values where flow.owner == owner {
            flow.cancel()
        }
    }
}

/// A sign-in no one sees, in a web view of its own: it ends at the
/// extension's redirect address, or fails once it can't get there by itself.
@MainActor
private final class HiddenAuthFlow: NSObject, WKNavigationDelegate {
    typealias Failure = ExtensionIdentityCompatibility.Failure

    let owner: String
    private let failsOnLoad: Bool
    private let webView: WKWebView
    private var hasLoaded = false
    private var continuation: CheckedContinuation<URL, any Error>?

    init(owner: String, failsOnLoad: Bool, dataStore: WKWebsiteDataStore) {
        self.owner = owner
        self.failsOnLoad = failsOnLoad
        let configuration = WebViewConfiguration.shared.createConfiguration(allowAutoplay: false, dataStore: dataStore)
        // Not a page in a tab: extensions have nothing to do in it
        configuration.webExtensionController = nil
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        webView = WebViewConfiguration.shared.createWebView(with: configuration)
        webView.frame = CGRect(x: 0, y: 0, width: 500, height: 700)
        super.init()
        webView.navigationDelegate = self
    }

    func run(_ url: URL, timeout: TimeInterval) async throws -> URL {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self else { return }
            self.finish(.failure(self.hasLoaded ? Failure.interactionRequired : Failure.timedOut))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            webView.load(URLRequest(url: url))
        }
    }

    func cancel() {
        finish(.failure(Failure.rejected))
    }

    private func finish(_ result: Result<URL, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        continuation.resume(with: result)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        guard action.targetFrame?.isMainFrame == true else {
            return decisionHandler(action.targetFrame == nil ? .cancel : .allow, preferences)
        }
        if let url = action.request.url, ExtensionIdentityCompatibility.isRedirect(url, for: owner) {
            decisionHandler(.cancel, preferences)
            finish(.success(url))
            return
        }
        TrackerBlocker.shared.setProtections(on: preferences, for: action.request.url, isPrivate: false)
        TrackerBlocker.shared.prepare(webView, for: action.request.url) {
            decisionHandler(.allow, preferences)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        hasLoaded = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hasLoaded = true
        if failsOnLoad { finish(.failure(Failure.interactionRequired)) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        loadFailed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(Failure.pageLoad))
    }

    /// Not a page that went on to another before it had loaded
    private func loadFailed(_ error: any Error) {
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", error.code == 102 { return }
        finish(.failure(Failure.pageLoad))
    }
}
