import AppKit
import Combine
import WebKit

/// Chrome's downloads API while WebKit lacks it, over Klar's downloads
/// (`DownloadManager`). An extension sees every download but a private
/// tab's, as in Chrome, numbered for this launch. What it starts runs in a
/// data store of its own that keeps nothing, so no site's cookies go with
/// it; it lands in the download folder (a path below it, or a file picked in
/// a save panel with `saveAs`). Danger checks don't exist in Klar (every
/// download is `safe`), `drag` isn't supported, and `onDeterminingFilename`
/// never fires.
@MainActor
final class ExtensionDownloadCompatibility {
    nonisolated static let permission = "downloads"
    /// What a manifest may list for the rest of the API
    nonisolated static let permissions: Set<String> = ["downloads", "downloads.open", "downloads.ui", "downloads.shelf"]

    private final class Subscription {
        let owner: String
        let port: WKWebExtension.MessagePort
        var visible: [Int: [String: AnyHashable]]
        var observation: AnyCancellable?

        init(owner: String, port: WKWebExtension.MessagePort, visible: [Int: [String: AnyHashable]]) {
            self.owner = owner
            self.port = port
            self.visible = visible
        }
    }

    private var subscriptions: [ObjectIdentifier: Subscription] = [:]
    private var numbers: [UUID: Int] = [:]
    private var nextNumber = 1
    private var manager: DownloadManager { .shared }

    /// Headers a request can't set, as in Chrome
    private static let forbiddenHeaders: Set<String> = [
        "accept-charset", "accept-encoding", "access-control-request-headers", "access-control-request-method",
        "connection", "content-length", "cookie", "cookie2", "date", "dnt", "expect", "host", "keep-alive",
        "origin", "referer", "te", "trailer", "transfer-encoding", "upgrade", "via",
    ]

    func receive(_ method: String, options: [String: Any], context: WKWebExtensionContext) async throws -> Any? {
        let owner = context.uniqueIdentifier
        switch method {
        case "download":
            return try await start(options, owner: owner)
        case "search":
            return try search(options).map(details)
        case "pause", "resume", "cancel", "show", "open", "removeFile":
            let item = try item(options["id"])
            switch method {
            case "pause":
                guard item.state == .downloading, item.canPause, item.wkDownload != nil else {
                    throw error("Download must be in progress and resumable to be paused.")
                }
                manager.pauseDownload(item)
            case "resume":
                guard item.resumeData != nil, item.state == .paused || item.state == .failed else {
                    throw error("Download must be paused or interrupted to be resumed.")
                }
                manager.resumeDownload(item)
            case "cancel":
                manager.cancelDownload(item)
            case "show":
                guard item.state == .completed else { throw error("Download file not found.") }
                manager.revealInFinder(item)
            case "open":
                guard ExtensionPermissionPrompt.manifestPermissions(of: context.webExtension).contains("downloads.open") else {
                    throw error("The \"downloads.open\" permission is required.")
                }
                // As in Chrome, only right after the person did something
                // with the extension (WebKit's own record, not the script's)
                guard let tab = ExtensionManager.shared.bridge.activeTab, context.hasActiveUserGesture(in: tab) else {
                    throw error("downloads.open may only be called in response to a user action.")
                }
                guard item.state == .completed, var file = item.destinationURL,
                      FileManager.default.fileExists(atPath: file.path) else {
                    throw error("Download must be complete to be opened.")
                }
                // Gatekeeper checks what's opened only while it's quarantined:
                // WebKit's downloads are, a page's saved data isn't yet
                if (try? file.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties == nil {
                    var values = URLResourceValues()
                    values.quarantineProperties = [
                        kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                        kLSQuarantineAgentNameKey as String: "Klar",
                    ]
                    try file.setResourceValues(values)
                }
                NSWorkspace.shared.open(file)
            default:
                // To the Trash, so it can be put back
                guard item.state == .completed, let file = item.destinationURL,
                      FileManager.default.fileExists(atPath: file.path) else {
                    throw error("Download file not found.")
                }
                try FileManager.default.trashItem(at: file, resultingItemURL: nil)
                item.objectWillChange.send()
            }
            return nil
        case "erase":
            // From the list, never a file; one in progress stays
            let erased = try search(options).filter { $0.state != .downloading && $0.state != .paused }
            for item in erased { manager.removeDownload(item) }
            return erased.map(number)
        case "getFileIcon":
            let item = try item(options["id"])
            let size = (options["size"] as? Int) == 32 ? 32 : 16
            let icon = item.destinationURL.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? item.systemIcon
            return Self.pngDataURL(of: icon, size: size)
        case "showDefaultFolder":
            NSWorkspace.shared.open(manager.downloadDirectory)
            return nil
        case "acceptDanger", "setShelfEnabled", "setUiOptions":
            // Klar warns of no download and has no shelf
            return nil
        default:
            throw error("Klar doesn't support downloads.\(method).")
        }
    }

    // MARK: - Events

    func connect(_ port: WKWebExtension.MessagePort, owner: String) {
        let key = ObjectIdentifier(port)
        let subscription = Subscription(owner: owner, port: port, visible: snapshot())
        subscriptions[key] = subscription
        port.disconnectHandler = { [weak self] _ in
            self?.subscriptions.removeValue(forKey: key)
        }
        subscription.observation = manager.$downloads
            .map { items in
                Publishers.MergeMany(items.filter { !$0.isPrivate }.map(\.objectWillChange))
                    .prepend(())
            }
            .switchToLatest()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak subscription] in
                if let subscription { self?.publish(to: subscription) }
            }
    }

    func stop(owner: String) {
        let keys = subscriptions.filter { $0.value.owner == owner }.map(\.key)
        for key in keys {
            subscriptions.removeValue(forKey: key)?.port.disconnect()
        }
    }

    private func publish(to subscription: Subscription) {
        let latest = snapshot()
        let before = subscription.visible
        subscription.visible = latest
        for (id, current) in latest.sorted(by: { $0.key < $1.key }) {
            guard let previous = before[id] else {
                subscription.port.sendMessage(["event": "onCreated", "args": [current]], completionHandler: nil)
                continue
            }
            let properties = ["url", "finalUrl", "filename", "mime", "state", "paused", "canResume", "totalBytes",
                              "fileSize", "exists", "error", "endTime"]
            var delta: [String: Any] = ["id": id]
            for key in properties where previous[key] != current[key] {
                var change: [String: AnyHashable] = [:]
                change["previous"] = previous[key]
                change["current"] = current[key]
                delta[key] = change
            }
            if delta.count > 1 {
                subscription.port.sendMessage(["event": "onChanged", "args": [delta]], completionHandler: nil)
            }
        }
        for id in before.keys.sorted() where latest[id] == nil {
            subscription.port.sendMessage(["event": "onErased", "args": [id]], completionHandler: nil)
        }
    }

    private func snapshot() -> [Int: [String: AnyHashable]] {
        Dictionary(uniqueKeysWithValues: visibleItems.map { (number($0), details($0)) })
    }

    // MARK: - Starting one

    private func start(_ options: [String: Any], owner: String) async throws -> Int {
        guard let address = options["url"] as? String, let url = URL(string: address),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw error("Use an HTTP or HTTPS download URL without credentials.")
        }
        let filename = try (options["filename"] as? String).map(Self.relativePath)
        if options["filename"] != nil, filename == nil { throw error("Invalid filename.") }

        let conflictAction = options["conflictAction"] as? String ?? "uniquify"
        guard ["uniquify", "overwrite", "prompt"].contains(conflictAction) else {
            throw error("Invalid conflictAction.")
        }
        var request = URLRequest(url: url)
        let method = (options["method"] as? String ?? "GET").uppercased()
        guard ["GET", "POST"].contains(method) else { throw error("Invalid method.") }
        request.httpMethod = method
        if let body = options["body"] as? String {
            guard method == "POST" else { throw error("A body needs the POST method.") }
            request.httpBody = Data(body.utf8)
        }
        for header in options["headers"] as? [[String: Any]] ?? [] {
            guard let name = header["name"] as? String, let value = header["value"] as? String else {
                throw error("Invalid header.")
            }
            let lowered = name.lowercased()
            guard !Self.forbiddenHeaders.contains(lowered), !lowered.hasPrefix("proxy-"), !lowered.hasPrefix("sec-") else {
                throw error("Unsafe request header name: \(name).")
            }
            request.setValue(value, forHTTPHeaderField: name)
        }

        // A save panel for `saveAs` (and `prompt`), as in Chrome
        var destination: URL?
        if options["saveAs"] as? Bool == true || conflictAction == "prompt" {
            let suggested = filename.map { ($0 as NSString).lastPathComponent } ?? url.lastPathComponent
            guard let picked = await Self.pickDestination(suggesting: suggested.isEmpty ? "download" : suggested,
                                                          in: manager.downloadDirectory) else {
                throw error("Download canceled by the user.")
            }
            destination = picked
        }
        let item = manager.startExtensionDownload(
            request, filename: filename, overwrites: conflictAction == "overwrite", destination: destination, owner: owner
        )
        return number(item)
    }

    /// A path below the download folder: no absolute path, no `..`, no
    /// empty or hidden component, nothing a file name can't hold
    private static func relativePath(_ path: String) throws -> String {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"),
              components.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
              path.rangeOfCharacter(from: CharacterSet(charactersIn: "\\:").union(.controlCharacters)) == nil else {
            throw ExtensionManager.DelegateError.unavailable("Invalid filename.")
        }
        return path
    }

    private static func pickDestination(suggesting name: String, in folder: URL) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.directoryURL = folder
        if let window = BrowserWindowSession.current.window {
            let response = await panel.beginSheetModal(for: window)
            return response == .OK ? panel.url : nil
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: - Finding them

    /// Every download but a private tab's, newest first
    private var visibleItems: [DownloadItem] {
        manager.downloads.filter { !$0.isPrivate }
    }

    /// Its ID for extensions, the same for the launch: older downloads get
    /// lower numbers as they're first seen
    private func number(_ item: DownloadItem) -> Int {
        if let number = numbers[item.id] { return number }
        for unnumbered in visibleItems.reversed() where numbers[unnumbered.id] == nil {
            numbers[unnumbered.id] = nextNumber
            nextNumber += 1
        }
        if let number = numbers[item.id] { return number }
        numbers[item.id] = nextNumber
        nextNumber += 1
        return nextNumber - 1
    }

    private func item(_ id: Any?) throws -> DownloadItem {
        guard let id = id as? Int, let item = visibleItems.first(where: { number($0) == id }) else {
            throw error("Invalid download id \(id.map { "\($0)" } ?? "")")
        }
        return item
    }

    /// Chrome's DownloadQuery
    private func search(_ query: [String: Any]) throws -> [DownloadItem] {
        func regex(_ key: String) throws -> NSRegularExpression? {
            guard let pattern = query[key] as? String else { return nil }
            do {
                return try NSRegularExpression(pattern: pattern)
            } catch {
                throw self.error("Invalid \(key).")
            }
        }
        func date(_ key: String) -> Date? {
            if let milliseconds = query[key] as? Double { return Date(timeIntervalSince1970: milliseconds / 1000) }
            guard let text = query[key] as? String else { return nil }
            return try? Date(text, strategy: .iso8601)
        }
        func matches(_ expression: NSRegularExpression?, _ text: String) -> Bool {
            guard let expression else { return true }
            return expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
        let urlRegex = try regex("urlRegex")
        let filenameRegex = try regex("filenameRegex")
        let terms = (query["query"] as? [String] ?? []).map { $0.lowercased() }
        let startedBefore = date("startedBefore"), startedAfter = date("startedAfter")
        let endedBefore = date("endedBefore"), endedAfter = date("endedAfter")
        let fields: [String] = ["id", "url", "finalUrl", "filename", "mime", "state", "paused", "error", "danger",
                                "exists", "totalBytes", "fileSize", "bytesReceived", "startTime", "endTime"]

        var items = visibleItems.filter { item in
            let info = details(item)
            let text = ((info["url"] as? String ?? "") + " " + (info["filename"] as? String ?? "")).lowercased()
            for term in terms {
                if term.hasPrefix("-") {
                    if text.contains(term.dropFirst()) { return false }
                } else if !text.contains(term) {
                    return false
                }
            }
            for field in fields {
                guard let wanted = query[field] else { continue }
                guard Self.same(wanted, info[field]) else { return false }
            }
            if let limit = query["totalBytesGreater"] as? Int, (info["totalBytes"] as? Int64 ?? -1) <= Int64(limit) { return false }
            if let limit = query["totalBytesLess"] as? Int, (info["totalBytes"] as? Int64 ?? -1) >= Int64(limit) { return false }
            if let startedBefore, item.startedAt >= startedBefore { return false }
            if let startedAfter, item.startedAt <= startedAfter { return false }
            if let endedBefore, (item.endedAt.map { $0 >= endedBefore } ?? true) { return false }
            if let endedAfter, (item.endedAt.map { $0 <= endedAfter } ?? true) { return false }
            return matches(urlRegex, item.url.absoluteString)
                && matches(filenameRegex, item.destinationURL?.path ?? "")
        }

        // Newest first unless asked otherwise
        let order = query["orderBy"] as? [String] ?? ["-startTime"]
        for key in order.reversed() where !key.isEmpty {
            let descending = key.hasPrefix("-")
            let name = descending ? String(key.dropFirst()) : key
            items.sort { left, right in
                let (a, b) = (Self.sortValue(details(left)[name]), Self.sortValue(details(right)[name]))
                return descending ? a > b : a < b
            }
        }
        let limit = query["limit"] as? Int ?? 1000
        guard limit >= 0 else { throw error("Invalid limit.") }
        return limit == 0 ? items : Array(items.prefix(limit))
    }

    /// A query's value against a download's, by type: JavaScript's numbers
    /// and booleans both arrive as NSNumber
    private static func same(_ wanted: Any, _ value: AnyHashable?) -> Bool {
        switch value {
        case let flag as Bool: return (wanted as? Bool) == flag
        case let number as Int: return (wanted as? Int) == number
        case let number as Int64: return (wanted as? Int).map(Int64.init) == number
        case let text as String: return (wanted as? String) == text
        default: return false
        }
    }

    /// Numbers before text, numbers by value, text by its order
    private static func sortValue(_ value: AnyHashable?) -> SortValue {
        switch value {
        case let number as Int: .number(Double(number))
        case let number as Int64: .number(Double(number))
        case let flag as Bool: .number(flag ? 1 : 0)
        case let text as String: .text(text)
        default: .text("")
        }
    }

    private enum SortValue: Comparable {
        case number(Double)
        case text(String)
    }

    // MARK: - What they look like

    private static func state(of item: DownloadItem) -> String {
        switch item.state {
        case .downloading, .paused: "in_progress"
        case .completed: "complete"
        case .failed, .cancelled: "interrupted"
        }
    }

    /// Chrome's DownloadItem
    private func details(_ item: DownloadItem) -> [String: AnyHashable] {
        let path = item.destinationURL?.path
        var details: [String: AnyHashable] = [
            "id": number(item), "url": item.url.absoluteString, "finalUrl": (item.responseURL ?? item.url).absoluteString,
            "referrer": "", "filename": path ?? "", "incognito": false, "danger": "safe",
            "mime": item.responseMIMEType, "startTime": item.startedAt.ISO8601Format(),
            "state": Self.state(of: item), "paused": item.state == .paused,
            "canResume": item.resumeData != nil, "bytesReceived": item.downloadedBytes,
            "totalBytes": item.hasKnownSize ? item.fileSize : -1, "fileSize": item.state == .completed ? item.fileSize : -1,
            "exists": item.state == .completed && path.map { FileManager.default.fileExists(atPath: $0) } == true,
        ]
        details["endTime"] = item.endedAt?.ISO8601Format()
        details["byExtensionId"] = item.extensionRequest?.owner
        if item.state == .cancelled { details["error"] = "USER_CANCELED" }
        if item.state == .failed {
            let error = item.error.map { $0 as NSError }
            details["error"] = error?.domain == NSURLErrorDomain ? "NETWORK_FAILED" : "FILE_FAILED"
        }
        return details
    }

    private static func pngDataURL(of image: NSImage, size: Int) -> String? {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:]).map { "data:image/png;base64,\($0.base64EncodedString())" }
    }

    private func error(_ message: String) -> ExtensionManager.DelegateError {
        .unavailable(message)
    }
}
