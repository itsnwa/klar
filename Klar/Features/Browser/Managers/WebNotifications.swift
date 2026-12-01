import AppKit
import UserNotifications
import WebKit

/// Websites' notifications, shown in Notification Center, for the sites
/// allowed to send them (`SitePermission.notifications`).
///
/// WebKit hands them over two ways. A page's own (`new Notification(…)`)
/// go to the notification provider of Klar's process pool, a private C
/// client (`WebKitNotificationAPI`); its clicks and closes go back to the
/// page (`onclick`, `onclose`) by WebKit's ID for it. A service worker's
/// (`registration.showNotification`, which a site can send with the page
/// closed) go to the data store's private delegate
/// (`WebsiteDataStoreNotifications`); a click is handed to the worker
/// (`notificationclick`), which may open a tab (`clients.openWindow`) or
/// bring one forward (`client.focus()`, `CustomWKUIDelegate`). What a click
/// needs is in the notification's `userInfo`, so it works after Klar opens
/// again too. Never from private tabs.
///
/// Also the data store side of badges (the Badging API): a worker's goes to
/// its site's tabs (`BrowserTab.appBadge`).
final class WebNotifications: NSObject, ObservableObject {
    static let shared = WebNotifications()

    /// Whether macOS lets Klar show notifications (System Settings ›
    /// Notifications). Not yet asked counts as yes: Klar asks once a site
    /// is first allowed. The website settings popover says when it's no.
    @Published private(set) var isAllowedByMacOS = true

    private let center = UNUserNotificationCenter.current()
    private let storeDelegate = WebsiteDataStoreNotifications()
    private let storesWithDelegate = NSHashTable<WKWebsiteDataStore>.weakObjects()

    /// The process pool's notification manager, where the pages' go
    private var manager: OpaquePointer?

    /// Each page notification on screen that WebKit still knows, by its
    /// identifier in Notification Center: WebKit's ID for it, to pass on a
    /// click or close.
    private var pageNotificationIDs: [String: UInt64] = [:]

    /// The origins that asked this session, by the host whose answer they
    /// go by: with a port, which the answer kept by host doesn't say. With
    /// `https://<host>`, they're the origins WebKit is told may notify.
    private var originsByHost: [String: Set<String>] = [:]

    /// A worker handling a click opened a tab or brought one forward;
    /// otherwise a tab of its site is shown once it's done.
    private var workerShowedPage = false

    private static let category = "website"

    private enum Key {
        static let kind = "kind"
        static let origin = "origin"
        static let tab = "tab"
        static let store = "store"
        static let notification = "notification"
        static let page = "page"
        static let worker = "worker"
    }

    // MARK: - Starting

    /// At launch, before a page or a click on a notification needs it.
    func start() {
        center.delegate = self
        center.setNotificationCategories([
            // Dismissing one is reported, to fire the page's `close`
            UNNotificationCategory(identifier: Self.category, actions: [], intentIdentifiers: [],
                                   options: [.customDismissAction])
        ])
        if let pool = WebViewConfiguration.shared.processPool,
           let manager = WebKitNotificationAPI.manager(ofProcessPool: pool) {
            self.manager = manager
            WebKitNotificationAPI.setProvider(on: manager)
        } else {
            logError(.webView, "Websites' notifications are off: WebKit's notification provider is missing")
        }
        attach(to: .default())
        // Changed in System Settings meanwhile
        _ = NotificationCenter.default.addMainObserver(forName: NSApplication.didBecomeActiveNotification) { _ in
            WebNotifications.shared.refreshAuthorization()
        }
        refreshAuthorization()
    }

    /// The data store's service workers' notifications and badges come
    /// here (`WebViewConfiguration.createConfiguration`). Not a private
    /// one's.
    func attach(to store: WKWebsiteDataStore) {
        guard store.isPersistent, !storesWithDelegate.contains(store) else { return }
        let selector = NSSelectorFromString("set_delegate:")
        guard store.responds(to: selector) else { return }
        store.perform(selector, with: storeDelegate)
        storesWithDelegate.add(store)
    }

    // MARK: - Permission

    /// The origins WebKit is told may notify, as each web process starts
    /// (the provider's and the data stores' permission lists). Only the
    /// allowed: a `false` reads as "default" to the page all the same, and
    /// asking then gets Klar's answer at once.
    var allowedOrigins: [String] {
        SitePermissionsManager.shared.hosts(allowing: .notifications).flatMap { origins(of: $0) }
    }

    private func origins(of host: String) -> Set<String> {
        originsByHost[host, default: []].union(["https://\(host)"])
    }

    /// A page asked (`CustomWKUIDelegate`): its origin, with its port, is
    /// told when the site's answer changes.
    func pageAsked(from origin: WKSecurityOrigin, host: String) {
        guard origin.host.lowercased() == host.lowercased() else { return }
        originsByHost[host.lowercased(), default: []].insert(Self.string(of: origin))
    }

    /// The site's answer changed (`SitePermissionsManager`): its open pages'
    /// `Notification.permission` follows.
    func decisionChanged(on host: String, allowed: Bool) {
        guard let manager else { return }
        for origin in origins(of: host) {
            if allowed {
                WebKitNotificationAPI.allow(origin, on: manager)
            } else {
                WebKitNotificationAPI.forget(origin, on: manager)
            }
        }
        if !allowed {
            removeDelivered(fromHost: host)
        }
    }

    /// Asks macOS to let Klar show notifications, once a site is allowed to
    /// send them. macOS asks only the first time.
    func requestAuthorization() {
        Task {
            _ = await ensureAuthorization()
        }
    }

    /// Whether notifications can be shown: asking macOS first if it hasn't
    /// been.
    private func ensureAuthorization() async -> Bool {
        var status = await center.notificationSettings().authorizationStatus
        if status == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            status = await center.notificationSettings().authorizationStatus
        }
        setAllowedByMacOS(status != .denied)
        return status == .authorized || status == .provisional
    }

    private func refreshAuthorization() {
        Task {
            let status = await center.notificationSettings().authorizationStatus
            setAllowedByMacOS(status != .denied)
        }
    }

    private func setAllowedByMacOS(_ allowed: Bool) {
        if isAllowedByMacOS != allowed {
            isAllowedByMacOS = allowed
        }
    }

    /// System Settings › Notifications › Klar
    static func openSystemSettings() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.itsnwa.browser"
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundleID)") else { return }
        NSWorkspace.shared.open(url)
    }

    private func isAllowed(_ origin: String) -> Bool {
        guard let host = URL(string: origin)?.host else { return false }
        return SitePermissionsManager.shared.decision(for: .notifications, on: host) == .allow
    }

    // MARK: - Showing

    /// A page's notification (the provider's show). Only from a tab's page
    /// that isn't private: a page found in no tab (a popup's) isn't known to
    /// be either, and private pages share the permission list.
    fileprivate func pageWantsToShow(_ notification: OpaquePointer?, page: OpaquePointer?) {
        guard let manager, let notification,
              let dictionary = WebKitNotificationAPI.dictionary(of: notification),
              let content = WebNotification(dictionary) else { return }
        guard let coordinator = TabWebViewCoordinator.coordinator(showingPage: page), !coordinator.tab.isPrivate,
              isAllowed(content.origin) else {
            logDebug(.webView, "Not showing a notification from \(content.origin)")
            return
        }
        let webKitID = WebKitNotificationAPI.id(of: notification)
        WebKitNotificationAPI.didShow(webKitID, on: manager)
        pageNotificationIDs[content.identifier] = webKitID
        post(content, userInfo: [
            Key.kind: Key.page,
            Key.origin: content.origin,
            Key.tab: coordinator.tab.id.uuidString
        ], pageNotificationID: webKitID)
    }

    /// The page closed it (`notification.close()`).
    fileprivate func pageClosed(_ notification: OpaquePointer?) {
        guard let notification else { return }
        let webKitID = WebKitNotificationAPI.id(of: notification)
        guard let identifier = pageNotificationIDs.first(where: { $0.value == webKitID })?.key else { return }
        pageNotificationIDs[identifier] = nil
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    /// WebKit let go of them (their page closed or went elsewhere): they
    /// stay in Notification Center, and a click shows their tab.
    fileprivate func pageForgot(_ webKitIDs: [UInt64]) {
        let forgotten = Set(webKitIDs)
        pageNotificationIDs = pageNotificationIDs.filter { !forgotten.contains($0.value) }
    }

    /// A service worker's (the data store delegate's).
    fileprivate func workerWantsToShow(_ notification: NSObject, in store: WKWebsiteDataStore) {
        guard store.isPersistent,
              let dictionary = notification.value(forKey: "dictionaryRepresentation") as? NSDictionary,
              let content = WebNotification(dictionary), isAllowed(content.origin),
              let data = try? PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
        else { return }
        var userInfo: [String: Any] = [
            Key.kind: Key.worker,
            Key.origin: content.origin,
            Key.notification: data
        ]
        if let storeID = store.identifier {
            userInfo[Key.store] = storeID.uuidString
        }
        post(content, userInfo: userInfo, pageNotificationID: nil)
    }

    /// The worker's notifications still in Notification Center
    /// (`registration.getNotifications()`).
    fileprivate func workerNotifications(from origin: WKSecurityOrigin, in store: WKWebsiteDataStore,
                                         completion: @escaping @MainActor ([NSDictionary]) -> Void) {
        let origin = Self.string(of: origin)
        let storeID = store.identifier?.uuidString
        Task {
            let delivered = await center.deliveredNotifications()
            completion(delivered.compactMap { notification in
                let userInfo = notification.request.content.userInfo
                guard userInfo[Key.kind] as? String == Key.worker, userInfo[Key.origin] as? String == origin,
                      userInfo[Key.store] as? String == storeID,
                      let data = userInfo[Key.notification] as? Data else { return nil }
                return try? PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary
            })
        }
    }

    /// In Notification Center: the site's name under the title, grouped by
    /// site, replacing the site's last one with the same tag. Its icon, if
    /// it has one, else the site's, as the picture beside it.
    private func post(_ content: WebNotification, userInfo: [String: Any], pageNotificationID: UInt64?) {
        let notification = UNMutableNotificationContent()
        notification.title = content.title
        notification.subtitle = content.siteName
        notification.body = content.body
        notification.threadIdentifier = content.origin
        notification.categoryIdentifier = Self.category
        notification.userInfo = userInfo
        if !content.isSilent {
            notification.sound = .default
        }
        let identifier = content.identifier
        Task {
            guard await ensureAuthorization() else { return }
            if let attachment = await Self.picture(for: content) {
                notification.attachments = [attachment]
            }
            // The page closed it meanwhile
            if let pageNotificationID, pageNotificationIDs[identifier] != pageNotificationID { return }
            let request = UNNotificationRequest(identifier: identifier, content: notification, trigger: nil)
            do {
                try await center.add(request)
            } catch {
                logError(.webView, "Couldn't show a website's notification: \(error.localizedDescription)")
            }
        }
    }

    /// The site's no longer allowed: what it sent goes.
    private func removeDelivered(fromHost host: String) {
        Task {
            let delivered = await center.deliveredNotifications()
            let identifiers = delivered.compactMap { notification -> String? in
                guard let origin = notification.request.content.userInfo[Key.origin] as? String,
                      URL(string: origin)?.host?.lowercased() == host.lowercased() else { return nil }
                return notification.request.identifier
            }
            guard !identifiers.isEmpty else { return }
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }

    /// The notification's icon, else the site's favicon, as a PNG file for
    /// Notification Center, which takes only a few image types. Fetched
    /// without cookies, given up on after a few seconds.
    private static func picture(for content: WebNotification) async -> UNNotificationAttachment? {
        var image: NSImage?
        if let url = content.iconURL, ["https", "http", "data"].contains(url.scheme?.lowercased()) {
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 3)
            if let (data, response) = try? await iconSession.data(for: request),
               (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
               data.count < 5_000_000 {
                image = NSImage(data: data)
            }
        }
        if image == nil {
            image = FaviconCacheManager.shared.cachedFavicon(for: content.origin)
        }
        guard let image, let png = pngData(of: image) else { return nil }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("klar-notification-\(UUID().uuidString).png")
        do {
            try png.write(to: file)
            // Notification Center moves the file into its own store
            return try UNNotificationAttachment(identifier: "icon", url: file)
        } catch {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
    }

    private static let iconSession = URLSession(configuration: .ephemeral)

    private static func pngData(of image: NSImage) -> Data? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }

    // MARK: - Clicks

    fileprivate func handle(_ response: NotificationResponse) {
        if response.isDismissal {
            if let webKitID = pageNotificationIDs.removeValue(forKey: response.identifier), let manager {
                WebKitNotificationAPI.didClose([webKitID], on: manager)
            } else if response.isWorker, let dictionary = response.workerNotification,
                      let store = dataStore(for: response) {
                store.processPersistentNotification(dictionary, clicked: false) { _ in }
            }
            return
        }

        NSApp.activate()
        if response.isWorker {
            // The worker decides; if it opens or focuses nothing, a tab of
            // its site is shown
            guard let dictionary = response.workerNotification, let store = dataStore(for: response) else {
                showTab(at: response.origin, preferring: nil)
                return
            }
            workerShowedPage = false
            store.processPersistentNotification(dictionary, clicked: true) { [weak self] _ in
                guard let self, !self.workerShowedPage else { return }
                self.showTab(at: response.origin, preferring: nil)
            }
        } else {
            let webKitID = pageNotificationIDs.removeValue(forKey: response.identifier)
            showTab(at: response.origin, preferring: response.tabID)
            if let webKitID, let manager {
                WebKitNotificationAPI.didClick(webKitID, on: manager)
            }
        }
    }

    /// The store a worker's notification came from: the shared one, or a
    /// space's separate profile that's still there.
    private func dataStore(for response: NotificationResponse) -> WKWebsiteDataStore? {
        let spaces = SpaceManager.shared
        if let storeID = response.storeID {
            guard spaces.spaces.contains(where: { $0.usesSeparateProfile && $0.profileID == storeID }) else { return nil }
        }
        let store = spaces.websiteDataStore(forProfile: response.storeID)
        attach(to: store)
        return store
    }

    /// The tab that sent it, else a tab of its site (the window in front's
    /// first), else the site in a new tab.
    private func showTab(at origin: String, preferring tabID: UUID?) {
        if let tabID, let session = BrowserWindowSession.owner(ofTab: tabID),
           let tab = session.tabManager.tabs.first(where: { $0.id == tabID }) {
            show(tab, in: session)
            return
        }
        let current = BrowserWindowSession.current
        for session in [current] + BrowserWindowSession.all.filter({ $0 !== current }) {
            if let tab = session.tabManager.tabs.first(where: { !$0.isPrivate && Self.origin(of: $0.url) == origin }) {
                show(tab, in: session)
                return
            }
        }
        guard let url = URL(string: origin) else { return }
        bringForward(current)
        current.tabManager.createNewTab(url: url.absoluteString, isExternalURL: true)
    }

    private func show(_ tab: BrowserTab, in session: BrowserWindowSession) {
        bringForward(session)
        session.tabManager.switchToTab(tab)
    }

    private func bringForward(_ session: BrowserWindowSession) {
        guard let window = session.window else {
            BrowserWindow.show()
            return
        }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }

    /// A worker brought one of its site's tabs forward (`client.focus()`),
    /// handling a click.
    func workerFocusedPage() {
        workerShowedPage = true
    }

    /// `clients.openWindow`, from a worker handling a click: a new tab in
    /// the window in front, in a space of the worker's profile. WebKit takes
    /// its web view as the worker's new client once it's loading.
    fileprivate func workerOpens(_ url: URL, from store: WKWebsiteDataStore,
                                 completion: @escaping @MainActor (WKWebView?) -> Void) {
        workerShowedPage = true
        let session = BrowserWindowSession.current
        bringForward(session)
        let tabID = session.tabManager.createNewTab(url: url.absoluteString, isExternalURL: true,
                                                     inSpace: spaceID(for: store, in: session))
        waitForWebView(of: tabID, attempts: 20, completion: completion)
    }

    private func waitForWebView(of tabID: UUID, attempts: Int, completion: @escaping @MainActor (WKWebView?) -> Void) {
        if let coordinator = TabWebViewCoordinator.coordinator(for: tabID) {
            completion(coordinator.webView)
        } else if attempts > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                MainActor.assumeIsolated {
                    self.waitForWebView(of: tabID, attempts: attempts - 1, completion: completion)
                }
            }
        } else {
            completion(nil)
        }
    }

    /// The window's active space if it uses the store's profile, else the
    /// first space that does.
    private func spaceID(for store: WKWebsiteDataStore, in session: BrowserWindowSession) -> UUID? {
        let spaces = SpaceManager.shared
        let active = session.spaceSelection.activeSpaceID
        if spaces.profileID(ofSpace: active) == store.identifier {
            return active
        }
        return spaces.spaces.first { spaces.profileID(ofSpace: $0.id) == store.identifier }?.id ?? active
    }

    /// An address from a declarative push's action: in a new tab.
    fileprivate func open(_ url: URL) {
        workerShowedPage = true
        let session = BrowserWindowSession.current
        bringForward(session)
        session.tabManager.createNewTab(url: url.absoluteString, isExternalURL: true)
    }

    // MARK: - Badges

    /// A worker's badge (`self.navigator.setAppBadge` in a service worker):
    /// on its site's tabs in that store.
    fileprivate func workerUpdatedBadge(_ badge: NSNumber?, origin: WKSecurityOrigin, in store: WKWebsiteDataStore) {
        let origin = Self.string(of: origin)
        let appBadge = AppBadge(badge)
        for coordinator in TabWebViewCoordinator.all
        where coordinator.webView.configuration.websiteDataStore === store
            && Self.origin(of: coordinator.webView.url?.absoluteString ?? coordinator.tab.url) == origin {
            coordinator.tab.appBadge = appBadge
        }
    }

    // MARK: - Origins

    /// As WebKit writes an origin: `https://example.com`, a port only when
    /// it isn't the scheme's own.
    static func string(of origin: WKSecurityOrigin) -> String {
        "\(origin.protocol)://\(origin.host)" + (origin.port == 0 ? "" : ":\(origin.port)")
    }

    static func origin(of address: String) -> String? {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        let isDefaultPort = url.port == nil || (scheme == "https" && url.port == 443) || (scheme == "http" && url.port == 80)
        return "\(scheme)://\(host)" + (isDefaultPort ? "" : ":\(url.port!)")
    }
}

// MARK: - Notification Center

extension WebNotifications: UNUserNotificationCenterDelegate {
    /// Shown while Klar is in front too: the site decides whether to send
    /// one while it's on screen.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard let response = NotificationResponse(response) else { return }
        await MainActor.run {
            WebNotifications.shared.handle(response)
        }
    }
}

/// What a click on (or dismissal of) a website's notification needs, read
/// off Notification Center's response.
private nonisolated struct NotificationResponse: Sendable {
    let identifier: String
    let isDismissal: Bool
    let isWorker: Bool
    let origin: String
    let tabID: UUID?
    let storeID: UUID?
    let workerNotificationData: Data?

    init?(_ response: UNNotificationResponse) {
        let request = response.notification.request
        let userInfo = request.content.userInfo
        guard request.content.categoryIdentifier == "website",
              let origin = userInfo["origin"] as? String else { return nil }
        identifier = request.identifier
        isDismissal = response.actionIdentifier == UNNotificationDismissActionIdentifier
        isWorker = userInfo["kind"] as? String == "worker"
        self.origin = origin
        tabID = (userInfo["tab"] as? String).flatMap(UUID.init(uuidString:))
        storeID = (userInfo["store"] as? String).flatMap(UUID.init(uuidString:))
        workerNotificationData = userInfo["notification"] as? Data
    }

    /// The worker's notification as WebKit described it, to hand back
    var workerNotification: NSDictionary? {
        workerNotificationData.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? NSDictionary }
    }
}

/// A notification as WebKit describes it (`dictionaryRepresentation`, the
/// same for a page's and a worker's).
private struct WebNotification {
    let title: String
    let body: String
    let tag: String
    let origin: String
    let uuid: String
    let iconURL: URL?
    let isSilent: Bool

    init?(_ dictionary: NSDictionary) {
        guard let origin = dictionary["WebNotificationOriginKey"] as? String, !origin.isEmpty,
              let uuid = dictionary["WebNotificationUUIDStringKey"] as? String else { return nil }
        self.origin = origin
        self.uuid = uuid
        title = dictionary["WebNotificationTitleKey"] as? String ?? ""
        body = dictionary["WebNotificationBodyKey"] as? String ?? ""
        tag = dictionary["WebNotificationTagKey"] as? String ?? ""
        iconURL = (dictionary["WebNotificationIconURLKey"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        isSilent = (dictionary["WebNotificationSilentKey"] as? NSNumber)?.boolValue ?? false
    }

    /// In Notification Center: one with a tag replaces the site's last one
    /// with that tag, as the page means it to.
    var identifier: String {
        tag.isEmpty ? uuid : "\(origin) \(tag)"
    }

    /// The host, without `www.`
    var siteName: String {
        let host = URL(string: origin)?.host ?? origin
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

// MARK: - Badges

/// What a page's badge says (the Badging API, `navigator.setAppBadge`): a
/// number, or a dot when it sets one without.
nonisolated enum AppBadge: Equatable {
    case dot
    case count(UInt64)

    /// WebKit's: nil for a dot, 0 for none.
    init?(_ number: NSNumber?) {
        guard let number else {
            self = .dot
            return
        }
        guard number.uint64Value > 0 else { return nil }
        self = .count(number.uint64Value)
    }

    var text: String? {
        switch self {
        case .dot: return nil
        case .count(let count): return count > 99 ? "99+" : "\(count)"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .dot: return "New activity"
        case .count(let count): return "\(count) unread"
        }
    }
}

extension Notification.Name {
    /// A tab's badge changed (`BrowserTab.appBadge`); the object is its ID.
    static let tabAppBadgeDidChange = Notification.Name("TabAppBadgeDidChange")
}

// MARK: - Data store delegate

/// The private `_WKWebsiteDataStoreDelegate` methods for service workers'
/// notifications and badges, on every persistent data store
/// (`WebNotifications.attach(to:)`). WebKit asks which it implements as
/// it's set.
final class WebsiteDataStoreNotifications: NSObject {
    @objc(websiteDataStore:showNotification:)
    func websiteDataStore(_ store: WKWebsiteDataStore, showNotification notification: NSObject) {
        WebNotifications.shared.workerWantsToShow(notification, in: store)
    }

    @objc(notificationPermissionsForWebsiteDataStore:)
    func notificationPermissions(for store: WKWebsiteDataStore) -> NSDictionary {
        var permissions: [String: NSNumber] = [:]
        for origin in WebNotifications.shared.allowedOrigins {
            permissions[origin] = true
        }
        return permissions as NSDictionary
    }

    @objc(websiteDataStore:getDisplayedNotificationsForWorkerOrigin:completionHandler:)
    func websiteDataStore(_ store: WKWebsiteDataStore, displayedNotificationsFor origin: WKSecurityOrigin,
                          completionHandler: @escaping @MainActor ([NSDictionary]) -> Void) {
        WebNotifications.shared.workerNotifications(from: origin, in: store, completion: completionHandler)
    }

    @objc(websiteDataStore:openWindow:fromServiceWorkerOrigin:completionHandler:)
    func websiteDataStore(_ store: WKWebsiteDataStore, openWindow url: URL, fromServiceWorkerOrigin origin: WKSecurityOrigin,
                          completionHandler: @escaping @MainActor (WKWebView?) -> Void) {
        WebNotifications.shared.workerOpens(url, from: store, completion: completionHandler)
    }

    @objc(websiteDataStore:navigateToNotificationActionURL:)
    func websiteDataStore(_ store: WKWebsiteDataStore, navigateToNotificationActionURL url: URL) {
        WebNotifications.shared.open(url)
    }

    @objc(websiteDataStore:workerOrigin:updatedAppBadge:)
    func websiteDataStore(_ store: WKWebsiteDataStore, workerOrigin origin: WKSecurityOrigin, updatedAppBadge badge: NSNumber?) {
        WebNotifications.shared.workerUpdatedBadge(badge, origin: origin, in: store)
    }
}

private extension WKWebsiteDataStore {
    /// Hands a worker's notification back to it, clicked or closed
    /// (`_processPersistentNotificationClick:` / `…Close:`, private): its
    /// `notificationclick` or `notificationclose`, starting it if it isn't
    /// running.
    func processPersistentNotification(_ notification: NSDictionary, clicked: Bool,
                                       completion: @escaping @MainActor (Bool) -> Void) {
        let selector = NSSelectorFromString(clicked ? "_processPersistentNotificationClick:completionHandler:"
                                                    : "_processPersistentNotificationClose:completionHandler:")
        guard responds(to: selector) else {
            completion(false)
            return
        }
        typealias Process = @convention(c) (AnyObject, Selector, NSDictionary, @escaping @MainActor @convention(block) (Bool) -> Void) -> Void
        let process = unsafeBitCast(method(for: selector), to: Process.self)
        process(self, selector, notification, completion)
    }
}

extension TabWebViewCoordinator {
    /// The coordinator of the tab whose page WebKit's C API names
    /// (`-[WKWebView _pageRefForTransitionToWKWebView]`, private).
    static func coordinator(showingPage page: OpaquePointer?) -> TabWebViewCoordinator? {
        guard let page else { return nil }
        let selector = NSSelectorFromString("_pageRefForTransitionToWKWebView")
        return all.first { coordinator in
            let webView = coordinator.webView
            guard webView.responds(to: selector) else { return false }
            typealias PageRef = @convention(c) (AnyObject, Selector) -> OpaquePointer?
            let pageRef = unsafeBitCast(webView.method(for: selector), to: PageRef.self)
            return pageRef(webView, selector) == page
        }
    }
}

// MARK: - WebKit's C notification API

/// WebKit's notification provider: exported by WebKit.framework, not in its
/// headers. Klar's process pool's notification manager gets a provider
/// whose callbacks are the functions below; WebKit copies it as it's set.
@MainActor
private enum WebKitNotificationAPI {
    typealias Ref = OpaquePointer

    /// `WKNotificationProviderBase` and `WKNotificationProviderV0`
    struct ProviderBase {
        var version: Int32
        var clientInfo: UnsafeRawPointer?
    }

    struct ProviderV0 {
        var base: ProviderBase
        var show: (@convention(c) (Ref?, Ref?, UnsafeRawPointer?) -> Void)?
        var cancel: (@convention(c) (Ref?, UnsafeRawPointer?) -> Void)?
        var didDestroyNotification: (@convention(c) (Ref?, UnsafeRawPointer?) -> Void)?
        var addNotificationManager: (@convention(c) (Ref?, UnsafeRawPointer?) -> Void)?
        var removeNotificationManager: (@convention(c) (Ref?, UnsafeRawPointer?) -> Void)?
        var notificationPermissions: (@convention(c) (UnsafeRawPointer?) -> Ref?)?
        var clearNotifications: (@convention(c) (Ref?, UnsafeRawPointer?) -> Void)?
    }

    private static let handle = dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW)

    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        guard let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }

    private static let setProviderFunction = function("WKNotificationManagerSetProvider",
        as: (@convention(c) (Ref?, UnsafeRawPointer?) -> Void).self)
    private static let copyDictionary = function("WKNotificationCopyDictionaryRepresentation",
        as: (@convention(c) (Ref?) -> Unmanaged<NSDictionary>?).self)
    private static let getID = function("WKNotificationGetID", as: (@convention(c) (Ref?) -> UInt64).self)
    private static let didShowFunction = function("WKNotificationManagerProviderDidShowNotification",
        as: (@convention(c) (Ref?, UInt64) -> Void).self)
    private static let didClickFunction = function("WKNotificationManagerProviderDidClickNotification",
        as: (@convention(c) (Ref?, UInt64) -> Void).self)
    private static let didCloseFunction = function("WKNotificationManagerProviderDidCloseNotifications",
        as: (@convention(c) (Ref?, Ref?) -> Void).self)
    private static let didUpdatePolicy = function("WKNotificationManagerProviderDidUpdateNotificationPolicy",
        as: (@convention(c) (Ref?, Ref?, Bool) -> Void).self)
    private static let didRemovePolicies = function("WKNotificationManagerProviderDidRemoveNotificationPolicies",
        as: (@convention(c) (Ref?, Ref?) -> Void).self)
    private static let originFromString = function("WKSecurityOriginCreateFromString",
        as: (@convention(c) (Ref?) -> Ref?).self)
    private static let stringCreate = function("WKStringCreateWithCFString",
        as: (@convention(c) (CFString) -> Ref?).self)
    private static let booleanCreate = function("WKBooleanCreate", as: (@convention(c) (Bool) -> Ref?).self)
    private static let uint64Create = function("WKUInt64Create", as: (@convention(c) (UInt64) -> Ref?).self)
    private static let uint64Value = function("WKUInt64GetValue", as: (@convention(c) (Ref?) -> UInt64).self)
    private static let arrayCreate = function("WKArrayCreate",
        as: (@convention(c) (UnsafePointer<Ref?>?, Int) -> Ref?).self)
    private static let arraySize = function("WKArrayGetSize", as: (@convention(c) (Ref?) -> Int).self)
    private static let arrayItem = function("WKArrayGetItemAtIndex", as: (@convention(c) (Ref?, Int) -> Ref?).self)
    private static let dictionaryCreate = function("WKDictionaryCreate",
        as: (@convention(c) (UnsafePointer<Ref?>?, UnsafePointer<Ref?>?, Int) -> Ref?).self)
    private static let release = function("WKRelease", as: (@convention(c) (Ref?) -> Void).self)

    /// `-[WKProcessPool _notificationManagerForTesting]`, private: the
    /// pool's `WKNotificationManagerRef`.
    static func manager(ofProcessPool pool: NSObject) -> Ref? {
        let selector = NSSelectorFromString("_notificationManagerForTesting")
        guard pool.responds(to: selector) else { return nil }
        typealias Manager = @convention(c) (AnyObject, Selector) -> Ref?
        return unsafeBitCast(pool.method(for: selector), to: Manager.self)(pool, selector)
    }

    static func setProvider(on manager: Ref) {
        guard let setProviderFunction, copyDictionary != nil, getID != nil else { return }
        var provider = ProviderV0(
            base: ProviderBase(version: 0, clientInfo: nil),
            show: providerShow,
            cancel: providerCancel,
            didDestroyNotification: providerDidDestroy,
            addNotificationManager: nil,
            removeNotificationManager: nil,
            notificationPermissions: providerPermissions,
            clearNotifications: providerClear
        )
        withUnsafePointer(to: &provider) { setProviderFunction(manager, UnsafeRawPointer($0)) }
    }

    static func dictionary(of notification: Ref) -> NSDictionary? {
        copyDictionary?(notification)?.takeRetainedValue()
    }

    static func id(of notification: Ref) -> UInt64 {
        getID?(notification) ?? 0
    }

    static func didShow(_ id: UInt64, on manager: Ref) {
        didShowFunction?(manager, id)
    }

    static func didClick(_ id: UInt64, on manager: Ref) {
        didClickFunction?(manager, id)
    }

    static func didClose(_ ids: [UInt64], on manager: Ref) {
        guard let didCloseFunction, let uint64Create else { return }
        let items = ids.map { uint64Create($0) }
        withArray(items) { didCloseFunction(manager, $0) }
        items.forEach { release?($0) }
    }

    /// Pages of the origin may notify from now on.
    static func allow(_ origin: String, on manager: Ref) {
        guard let didUpdatePolicy, let ref = securityOrigin(origin) else { return }
        didUpdatePolicy(manager, ref, true)
        release?(ref)
    }

    /// Pages of the origin are back to "default".
    static func forget(_ origin: String, on manager: Ref) {
        guard let didRemovePolicies, let ref = securityOrigin(origin) else { return }
        withArray([ref]) { didRemovePolicies(manager, $0) }
        release?(ref)
    }

    /// The allowed origins, for a web process as it starts: a
    /// `WKDictionaryRef` WebKit takes over.
    static func permissions(_ origins: [String]) -> Ref? {
        guard let dictionaryCreate, let stringCreate, let booleanCreate else { return nil }
        let keys = origins.map { stringCreate($0 as CFString) }
        let values = origins.map { _ in booleanCreate(true) }
        let dictionary = keys.withUnsafeBufferPointer { keys in
            values.withUnsafeBufferPointer { values in
                dictionaryCreate(keys.baseAddress, values.baseAddress, origins.count)
            }
        }
        (keys + values).forEach { release?($0) }
        return dictionary
    }

    static func values(of array: Ref?) -> [UInt64] {
        guard let array, let arraySize, let arrayItem, let uint64Value else { return [] }
        return (0..<arraySize(array)).map { uint64Value(arrayItem(array, $0)) }
    }

    private static func securityOrigin(_ origin: String) -> Ref? {
        guard let originFromString, let stringCreate, let string = stringCreate(origin as CFString) else { return nil }
        defer { release?(string) }
        return originFromString(string)
    }

    private static func withArray(_ items: [Ref?], _ body: (Ref?) -> Void) {
        guard let arrayCreate else { return }
        let array = items.withUnsafeBufferPointer { arrayCreate($0.baseAddress, items.count) }
        body(array)
        release?(array)
    }
}

// The provider's callbacks, called by WebKit on the main thread. The
// pointers WebKit hands over go into the main actor's closure as their
// addresses: an `OpaquePointer` isn't Sendable.

private nonisolated func address(_ pointer: OpaquePointer?) -> Int {
    pointer.map { Int(bitPattern: $0) } ?? 0
}

private nonisolated func providerShow(_ page: OpaquePointer?, _ notification: OpaquePointer?, _ clientInfo: UnsafeRawPointer?) {
    let page = address(page), notification = address(notification)
    MainActor.assumeIsolated {
        WebNotifications.shared.pageWantsToShow(OpaquePointer(bitPattern: notification), page: OpaquePointer(bitPattern: page))
    }
}

private nonisolated func providerCancel(_ notification: OpaquePointer?, _ clientInfo: UnsafeRawPointer?) {
    let notification = address(notification)
    MainActor.assumeIsolated {
        WebNotifications.shared.pageClosed(OpaquePointer(bitPattern: notification))
    }
}

private nonisolated func providerDidDestroy(_ notification: OpaquePointer?, _ clientInfo: UnsafeRawPointer?) {
    let notification = address(notification)
    MainActor.assumeIsolated {
        guard let notification = OpaquePointer(bitPattern: notification) else { return }
        WebNotifications.shared.pageForgot([WebKitNotificationAPI.id(of: notification)])
    }
}

private nonisolated func providerPermissions(_ clientInfo: UnsafeRawPointer?) -> OpaquePointer? {
    // As its address: a pointer can't leave the closure
    let address = MainActor.assumeIsolated {
        WebKitNotificationAPI.permissions(WebNotifications.shared.allowedOrigins).map { Int(bitPattern: $0) } ?? 0
    }
    return OpaquePointer(bitPattern: address)
}

private nonisolated func providerClear(_ ids: OpaquePointer?, _ clientInfo: UnsafeRawPointer?) {
    let ids = address(ids)
    MainActor.assumeIsolated {
        WebNotifications.shared.pageForgot(WebKitNotificationAPI.values(of: OpaquePointer(bitPattern: ids)))
    }
}
