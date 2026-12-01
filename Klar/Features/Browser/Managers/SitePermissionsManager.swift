import Foundation
import AppKit
import WebKit

/// What a site has to ask for before using it.
enum SitePermission: String, CaseIterable {
    case camera
    case microphone
    case location
    /// Sending notifications (WebNotifications)
    case notifications

    var title: String {
        switch self {
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        case .location: return "Location"
        case .notifications: return "Notifications"
        }
    }

    var symbol: String {
        switch self {
        case .camera: return "camera"
        case .microphone: return "mic"
        case .location: return "location"
        case .notifications: return "bell"
        }
    }

    /// Its name in the Permissions API (`navigator.permissions.query`).
    var webPermissionName: String {
        switch self {
        case .camera: return "camera"
        case .microphone: return "microphone"
        case .location: return "geolocation"
        case .notifications: return "notifications"
        }
    }

    init?(webPermissionName: String) {
        guard let permission = Self.allCases.first(where: { $0.webPermissionName == webPermissionName }) else { return nil }
        self = permission
    }
}

enum SitePermissionDecision: String, CaseIterable {
    case ask
    case allow
    case block

    var title: String {
        switch self {
        case .ask: return "Ask"
        case .allow: return "Allow"
        case .block: return "Block"
        }
    }
}

/// Each site's answers for camera, microphone, location and notifications.
/// An answer to the prompt is kept until it's changed in the site's settings popover
/// (WebsiteSettingsView), and syncs with iCloud
/// (SitePermissionsManager+CloudSync). Keyed by the host of the page in the
/// tab, which is what the prompt and the popover name, also when a frame in
/// it asks. Shared by every profile.
@MainActor
final class SitePermissionsManager: ObservableObject {
    static let shared = SitePermissionsManager()

    private static let defaultsKey = "com.itsnwa.browser.sitePermissions"

    /// Host → its answers other than Ask.
    @Published private(set) var decisions: [String: [SitePermission: SitePermissionDecision]] {
        didSet {
            announceChanges(from: oldValue, to: decisions)
            passOnNotificationChanges(from: oldValue)
        }
    }

    /// Answers given in private tabs: kept in memory, for the private
    /// session only (SpaceManager.endPrivateSession), so the sites stay out
    /// of what Klar keeps. They count in every tab until then.
    private var privateDecisions: [String: [SitePermission: SitePermissionDecision]] = [:] {
        didSet { announceChanges(from: oldValue, to: privateDecisions) }
    }

    /// The origins whose pages asked what they may use
    /// (`permissionState(named:in:origin:)`), by the host whose answers they
    /// got, to tell them when those change. WebKit makes no
    /// `WKSecurityOrigin` for a host otherwise. In memory only.
    private var queriedOrigins: [String: [String: WKSecurityOrigin]] = [:]

    /// Prompts on screen, by host and what they ask for, with everyone
    /// waiting for the answer.
    private var pendingPrompts: [String: [(Bool) -> Void]] = [:]

    private init() {
        decisions = Self.load()
    }

    func decision(for permission: SitePermission, on host: String) -> SitePermissionDecision {
        let host = host.lowercased()
        return decisions[host]?[permission] ?? privateDecisions[host]?[permission] ?? .ask
    }

    /// The sites whose answer for `permission` is Allow.
    func hosts(allowing permission: SitePermission) -> [String] {
        decisions.compactMap { $0.value[permission] == .allow ? $0.key : nil }
    }

    func forgetPrivateDecisions() {
        guard !privateDecisions.isEmpty else { return }
        objectWillChange.send()
        privateDecisions = [:]
    }

    func setDecision(_ decision: SitePermissionDecision, for permission: SitePermission, on host: String) {
        setDecisions([permission: decision], on: host)
    }

    /// Replaces a site's answers with iCloud's, without telling sync.
    func replaceDecisionsFromSync(_ site: [SitePermission: SitePermissionDecision], on host: String) {
        let site = site.filter { $0.value != .ask }
        guard decisions[host] ?? [:] != site else { return }
        decisions[host] = site.isEmpty ? nil : site
        save()
    }

    private func setDecisions(_ changes: [SitePermission: SitePermissionDecision], on host: String) {
        let host = host.lowercased()
        var site = decisions[host] ?? [:]
        for (permission, decision) in changes {
            site[permission] = decision == .ask ? nil : decision
        }
        guard site != decisions[host] ?? [:] else { return }
        decisions[host] = site.isEmpty ? nil : site
        save()
        CloudSyncManager.localDataChanged(.sitePermissions)
        // macOS asks once whether Klar may show them
        if changes[.notifications] == .allow {
            WebNotifications.shared.requestAuthorization()
        }
    }

    /// Calls back with whether `host` may use all of `permissions`: at once
    /// when it has answers for them, otherwise once the user answers a sheet
    /// on `webView`'s window. The answer is kept. A request for what's
    /// already being asked waits for that answer instead of asking again.
    func requestAccess(
        to permissions: [SitePermission],
        on host: String,
        from webView: WKWebView,
        completion: @escaping (Bool) -> Void
    ) {
        guard let url = webView.url, Self.canAsk(from: url) else {
            completion(false)
            return
        }
        let host = host.lowercased()
        guard !permissions.contains(where: { decision(for: $0, on: host) == .block }) else {
            completion(false)
            return
        }
        let unanswered = permissions.filter { decision(for: $0, on: host) == .ask }
        guard let first = unanswered.first else {
            completion(true)
            return
        }

        // A locked private tab's page can't ask: the prompt would name its
        // site (PrivateTabLock). Refused for now, not remembered. Nor can a
        // private one ask for notifications, which would show its site in
        // Notification Center.
        if !webView.configuration.websiteDataStore.isPersistent,
           PrivateTabLock.shared.isLocked || permissions.contains(.notifications) {
            completion(false)
            return
        }

        let key = host + " " + unanswered.map(\.rawValue).joined(separator: ",")
        if pendingPrompts[key] != nil {
            pendingPrompts[key]?.append(completion)
            return
        }
        pendingPrompts[key] = [completion]
        let isPrivate = !webView.configuration.websiteDataStore.isPersistent

        let alert = NSAlert()
        alert.messageText = unanswered == [.notifications]
            ? "Allow “\(host)” to send notifications?"
            : "Allow “\(host)” to use your \(Self.describe(unanswered))?"
        alert.informativeText = isPrivate
            ? "Klar remembers your answer until your private tabs are closed."
            : "Klar remembers your answer. You can change it in the website settings, from the gear in the address bar."
        alert.icon = NSImage(systemSymbolName: first.symbol + ".circle", accessibilityDescription: first.title)
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don’t Allow")

        let answer: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            let allowed = response == .alertFirstButtonReturn
            logDebug(.webView, "\(host) \(allowed ? "allowed" : "blocked") \(Self.describe(unanswered))")
            let answers = Dictionary(uniqueKeysWithValues: unanswered.map { ($0, allowed ? SitePermissionDecision.allow : .block) })
            if isPrivate {
                self.objectWillChange.send()
                self.privateDecisions[host, default: [:]].merge(answers) { _, new in new }
            } else {
                self.setDecisions(answers, on: host)
            }
            for waiting in self.pendingPrompts.removeValue(forKey: key) ?? [] {
                waiting(allowed)
            }
        }
        if let window = webView.presentationWindow {
            alert.beginSheetModal(for: window, completionHandler: answer)
        } else {
            answer(alert.runModal())
        }
    }

    /// Whether a page may ask: a secure one, as browsers count them — HTTPS,
    /// or this Mac itself (`localhost`, `*.localhost`, a loopback address:
    /// `HostLocation.thisMac`) for local development. Answers are kept by
    /// host, so an HTTP page — which anyone on the network can change — never
    /// gets what its HTTPS site was allowed. (Location is Klar's own bridge,
    /// offered to every page.)
    nonisolated static func canAsk(from url: URL) -> Bool {
        guard url.host != nil else { return false }
        switch url.scheme {
        case "https":
            return true
        case "http":
            return HostLocation(url: url) == .thisMac
        default:
            return false
        }
    }

    // MARK: - Permissions API

    /// What `navigator.permissions.query` says the page in `webView` may
    /// use (asked by `CustomWKUIDelegate`): the answers `requestAccess`
    /// goes by, so a site that's allowed or blocked doesn't show a banner
    /// asking for what it already has, or can't have. Refused where the
    /// page can't ask, and notifications in a private tab; other
    /// permissions (screen wake lock) are "prompt", as WebKit answers
    /// without a delegate. WebKit itself reports a refusal of camera, microphone or location as "prompt"
    /// until one comes in that page, so a site can't tell it was blocked
    /// without asking.
    func permissionState(named name: String, in webView: WKWebView, origin: WKSecurityOrigin) -> WKPermissionDecision {
        guard let permission = SitePermission(webPermissionName: name) else { return .prompt }
        guard let url = webView.url, Self.canAsk(from: url), let host = url.host?.lowercased(),
              permission != .notifications || webView.configuration.websiteDataStore.isPersistent else { return .deny }
        queriedOrigins[host, default: [:]]["\(origin.protocol)://\(origin.host):\(origin.port)"] = origin
        switch decision(for: permission, on: host) {
        case .ask: return .prompt
        case .allow: return .grant
        case .block: return .deny
        }
    }

    /// Tells the pages that asked about a site whose answers changed (in
    /// its settings, a prompt, from iCloud, private tabs closing), so WebKit
    /// asks again and their `PermissionStatus` fires `change`.
    private func announceChanges(
        from old: [String: [SitePermission: SitePermissionDecision]],
        to new: [String: [SitePermission: SitePermissionDecision]]
    ) {
        guard !queriedOrigins.isEmpty else { return }
        for (host, origins) in queriedOrigins where old[host] != new[host] {
            for permission in SitePermission.allCases where old[host]?[permission] != new[host]?[permission] {
                for origin in origins.values {
                    Self.announceChange(of: permission, for: origin)
                }
            }
        }
    }

    /// A site's notifications answer changed: its open pages'
    /// `Notification.permission` follows (WebNotifications). Private tabs'
    /// answers never include notifications.
    private func passOnNotificationChanges(from old: [String: [SitePermission: SitePermissionDecision]]) {
        for host in Set(old.keys).union(decisions.keys)
        where old[host]?[.notifications] != decisions[host]?[.notifications] {
            WebNotifications.shared.decisionChanged(on: host, allowed: decisions[host]?[.notifications] == .allow)
        }
    }

    /// Private (`+[WKWebView _permissionChanged:forOrigin:]`): reaches the
    /// pages of that origin in every web process.
    private static func announceChange(of permission: SitePermission, for origin: WKSecurityOrigin) {
        let selector = NSSelectorFromString("_permissionChanged:forOrigin:")
        guard let method = class_getClassMethod(WKWebView.self, selector) else { return }
        typealias PermissionChanged = @convention(c) (AnyClass, Selector, NSString, WKSecurityOrigin) -> Void
        let permissionChanged = unsafeBitCast(method_getImplementation(method), to: PermissionChanged.self)
        permissionChanged(WKWebView.self, selector, permission.webPermissionName as NSString, origin)
    }

    /// "camera", "camera and microphone".
    private static func describe(_ permissions: [SitePermission]) -> String {
        permissions.map { $0.title.lowercased() }.joined(separator: " and ")
    }

    // MARK: - Persistence

    private static func load() -> [String: [SitePermission: SitePermissionDecision]] {
        let stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: [String: String]] ?? [:]
        var decisions: [String: [SitePermission: SitePermissionDecision]] = [:]
        for (host, values) in stored {
            var site: [SitePermission: SitePermissionDecision] = [:]
            for (key, value) in values {
                guard let permission = SitePermission(rawValue: key),
                      let decision = SitePermissionDecision(rawValue: value),
                      decision != .ask else { continue }
                site[permission] = decision
            }
            if !site.isEmpty {
                decisions[host] = site
            }
        }
        return decisions
    }

    private func save() {
        let stored = decisions.mapValues { site in
            Dictionary(uniqueKeysWithValues: site.map { ($0.key.rawValue, $0.value.rawValue) })
        }
        UserDefaults.standard.set(stored, forKey: Self.defaultsKey)
    }
}

// MARK: - Capture in use

extension WKWebView {
    /// Whether the page shares a screen or window (getDisplayMedia). There's
    /// no question of Klar's own for it: WebKit shows the system's picker,
    /// which asks every time. Private (`_displayCaptureState`, a
    /// `WKMediaCaptureState`, observable with `ScreenSharingObserver`).
    var isSharingScreen: Bool {
        guard responds(to: Self.displayCaptureStateSelector) else { return false }
        return (value(forKey: Self.displayCaptureStateKey) as? Int ?? 0) != WKMediaCaptureState.none.rawValue
    }

    /// Ends the page's screen sharing, as the system's Stop Sharing does:
    /// its tracks end.
    func stopSharingScreen() {
        let selector = NSSelectorFromString("_setDisplayCaptureState:completionHandler:")
        guard responds(to: selector) else { return }
        typealias SetState = @convention(c) (AnyObject, Selector, Int, AnyObject?) -> Void
        let setState = unsafeBitCast(method(for: selector), to: SetState.self)
        setState(self, selector, WKMediaCaptureState.none.rawValue, nil)
    }

    /// A camera, microphone or screen in use: a call or a presentation the
    /// page keeps going in the background.
    var isCapturingMedia: Bool {
        cameraCaptureState != .none || microphoneCaptureState != .none || isSharingScreen
    }

    fileprivate static let displayCaptureStateKey = "_displayCaptureState"
    fileprivate static let displayCaptureStateSelector = NSSelectorFromString(displayCaptureStateKey)
}

/// Calls back when a web view starts or stops sharing its screen, until
/// it's let go of. `_displayCaptureState` has no Swift key path.
final class ScreenSharingObserver: NSObject {
    private weak var webView: WKWebView?
    private let changed: @MainActor (WKWebView) -> Void

    init?(_ webView: WKWebView, changed: @escaping @MainActor (WKWebView) -> Void) {
        guard webView.responds(to: WKWebView.displayCaptureStateSelector) else { return nil }
        self.webView = webView
        self.changed = changed
        super.init()
        webView.addObserver(self, forKeyPath: WKWebView.displayCaptureStateKey, options: [], context: nil)
    }

    isolated deinit {
        webView?.removeObserver(self, forKeyPath: WKWebView.displayCaptureStateKey)
    }

    override nonisolated func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        MainActor.assumeIsolated {
            guard let webView else { return }
            changed(webView)
        }
    }
}
