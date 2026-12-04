import AppKit
import Combine
import WebKit

/// Chrome's APIs for the browser's own data while WebKit lacks them:
/// history, topSites, sessions, favicon, tabGroups and bookmarks, over Klar's
/// history, recently closed tabs, icon cache, regular tab groups and saved
/// tabs. Store extensions reach them through `klar-compat.js`, on WebKit's
/// native messaging channel to `ExtensionPageCompatibility.host`, and listen
/// to their events on a port to `eventsHost(api)`.
///
/// Private tabs are never reported. History and top sites are the shared
/// profile's: spaces with a profile of their own keep theirs out.
@MainActor
final class ExtensionLibraryCompatibility {
    nonisolated static let permissions: Set<String> = ["bookmarks", "favicon", "history", "sessions", "tabGroups", "topSites"]
    nonisolated static let eventsHostPrefix = "com.itsnwa.klar.events."

    nonisolated static func eventsHost(_ api: String) -> String {
        eventsHostPrefix + api
    }

    let tabGroups = ExtensionTabGroupCompatibility()
    let bookmarks = ExtensionBookmarkCompatibility()

    private struct Listener {
        let owner: String
        let api: String
        let port: WKWebExtension.MessagePort
    }

    private var listeners: [ObjectIdentifier: Listener] = [:]
    private var cancellables: Set<AnyCancellable> = []

    init() {
        HistoryManager.shared.changes
            .sink { [weak self] change in self?.historyDidChange(change) }
            .store(in: &cancellables)
        RecentlyClosedTabs.shared.didChange
            .sink { [weak self] in self?.send("onChanged", api: "sessions") }
            .store(in: &cancellables)
        tabGroups.sendEvent = { [weak self] event, args in self?.send(event, args, api: "tabGroups") }
        bookmarks.sendEvent = { [weak self] event, args in self?.send(event, args, api: "bookmarks") }
    }

    // MARK: - Requests and events

    func receive(_ api: String, method: String, options: [String: Any],
                 context: WKWebExtensionContext, bridge: ExtensionBrowserBridge) async throws -> Any? {
        switch api {
        case "history": return try await history(method, options: options)
        case "topSites": return try await topSites(method)
        case "sessions": return try sessions(method, options: options)
        case "favicon": return try favicon(method, options: options)
        case "tabGroups": return try tabGroups.receive(method, options: options, context: context, bridge: bridge)
        case "bookmarks": return try bookmarks.receive(method, options: options)
        default: throw Self.error("Klar doesn't have that API.")
        }
    }

    /// An extension listening to an API's events; the port closes with its
    /// last listener, or as the extension stops.
    func connect(_ port: WKWebExtension.MessagePort, api: String, owner: String) {
        let key = ObjectIdentifier(port)
        listeners[key] = Listener(owner: owner, api: api, port: port)
        port.disconnectHandler = { [weak self] _ in
            self?.listeners.removeValue(forKey: key)
        }
        if api == "tabGroups" { tabGroups.startObserving() }
        if api == "bookmarks" { bookmarks.startObserving() }
    }

    func stop(owner: String) {
        let keys = listeners.filter { $0.value.owner == owner }.map(\.key)
        for key in keys {
            listeners.removeValue(forKey: key)?.port.disconnect()
        }
    }

    /// Calls the API's listeners in every extension listening, with `args`
    private func send(_ event: String, _ args: [Any] = [], api: String) {
        for listener in listeners.values where listener.api == api {
            listener.port.sendMessage(["event": event, "args": args], completionHandler: nil)
        }
    }

    // MARK: - history

    private func history(_ method: String, options: [String: Any]) async throws -> Any? {
        let history = HistoryManager.shared
        switch method {
        case "search":
            guard let text = options["text"] as? String else { throw Self.error("history.search needs text.") }
            // As in Chrome: the last 24 hours unless told otherwise, 100 at most
            let start = (options["startTime"] as? Double).map(Self.date) ?? Date().addingTimeInterval(-24 * 60 * 60)
            let end = (options["endTime"] as? Double).map(Self.date) ?? .distantFuture
            let maxResults = (options["maxResults"] as? Int).map { $0 <= 0 ? 10_000 : min($0, 10_000) } ?? 100
            return await history.entries(matching: text, visitedFrom: start, before: end, limit: maxResults)
                .map(Self.historyItem)
        case "deleteUrl":
            guard let url = options["url"] as? String, !url.isEmpty else { throw Self.error("history.deleteUrl needs a url.") }
            history.removeEntry(HistoryEntryData(url: url, title: "", visitedAt: Date(), visitCount: 0))
            return nil
        case "deleteAll":
            history.clearHistory()
            return nil
        default:
            throw Self.error("Klar doesn't support history.\(method) yet.")
        }
    }

    private func historyDidChange(_ change: HistoryChange) {
        switch change {
        case .visited(let entry):
            send("onVisited", [Self.historyItem(entry)], api: "history")
        case .removed(let url):
            send("onVisitRemoved", [["allHistory": false, "urls": [url]]], api: "history")
        case .reloaded:
            // Cleared, or expired entries removed: which isn't said
            break
        }
    }

    private static func historyItem(_ entry: HistoryEntryData) -> [String: Any] {
        ["id": HistoryEntryData.stableID(for: entry.url).uuidString, "url": entry.url, "title": entry.title,
         "lastVisitTime": entry.visitedAt.timeIntervalSince1970 * 1000, "visitCount": entry.visitCount, "typedCount": 0]
    }

    /// Chrome's times are milliseconds since 1970
    private static func date(_ milliseconds: Double) -> Date {
        Date(timeIntervalSince1970: milliseconds / 1000)
    }

    // MARK: - topSites

    private func topSites(_ method: String) async throws -> Any? {
        guard method == "get" else { throw Self.error("Klar doesn't support topSites.\(method).") }
        let since = Date().addingTimeInterval(-90 * 24 * 60 * 60)
        return await HistoryManager.shared.mostVisitedEntries(since: since, limit: 10)
            .map { ["url": $0.url, "title": $0.title] }
    }

    // MARK: - sessions

    private func sessions(_ method: String, options: [String: Any]) throws -> Any? {
        let recentlyClosed = RecentlyClosedTabs.shared
        switch method {
        case "getRecentlyClosed":
            let limit = min(max(options["maxResults"] as? Int ?? RecentlyClosedTabs.limit, 0), RecentlyClosedTabs.limit)
            return recentlyClosed.entries.prefix(limit).map(Self.session)
        case "getDevices":
            return [Any]()
        case "restore":
            let id = try (options["sessionId"] as? String).map { text in
                guard let number = Int(text) else { throw Self.error("There's no closed tab with that session ID.") }
                return number
            }
            guard let entry = recentlyClosed.restore(id) else {
                throw Self.error("There's no closed tab with that session ID.")
            }
            return Self.session(entry)
        default:
            throw Self.error("Klar doesn't support sessions.\(method).")
        }
    }

    private static func session(_ entry: RecentlyClosedTabs.Entry) -> [String: Any] {
        let tab: [String: Any] = [
            "sessionId": String(entry.id), "url": entry.url, "title": entry.title, "index": entry.index,
            "windowId": -1, "active": false, "highlighted": false, "pinned": false, "incognito": false,
            "selected": false, "discarded": false, "autoDiscardable": true, "frozen": false, "groupId": -1,
        ]
        return ["lastModified": Int(entry.closedAt.timeIntervalSince1970), "tab": tab]
    }

    // MARK: - favicon

    /// A site's icon from Klar's cache only, as Chrome's `_favicon` gives
    /// only icons it has: nothing is fetched. A PNG, base64-encoded, at the
    /// size asked for; nil without one.
    private func favicon(_ method: String, options: [String: Any]) throws -> Any? {
        guard method == "get" else { throw Self.error("Klar doesn't support that favicon method.") }
        guard let address = options["pageUrl"] as? String, let url = URL(string: address),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else { return nil }
        let size = min(max(options["size"] as? Int ?? 16, 16), 256)
        guard let image = FaviconCacheManager.shared.cachedFavicon(for: url.absoluteString) else { return nil }
        return Self.png(of: image, size: size)?.base64EncodedString()
    }

    private static func png(of image: NSImage, size: Int) -> Data? {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        bitmap.size = NSSize(width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }

    static func error(_ message: String) -> ExtensionManager.DelegateError {
        .unavailable(message)
    }
}
