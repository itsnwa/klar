import Darwin
import WebKit

/// What a site keeps in a tab's profile, for the `klar` command: its
/// cookies (the tab's data store's `httpCookieStore`), its page's local and
/// session storage, and its sign-ins saved to a file and loaded again
/// (Playwright's storageState format), to sign an agent's browser in again.
///
/// Cookie values are sign-in secrets: listings leave them out unless asked
/// (`values`, or a cookie asked for by name), and only the site of the tab's
/// page is reached unless another is named (`domain`). A saved state is
/// written by Klar itself, owner-only, and the answer says only what it
/// holds, so the secrets never go through the command's output.
extension CommandLineMethods {
    func registerStorageMethods() {
        register("cookies.list") { request in
            try await self.onPage(request, reading: true, allowsDialog: true) { tab in
                try await self.listCookies(request, tab, name: nil, showValues: request.bool("values"))
            }
        }
        register("cookies.get") { request in
            try await self.onPage(request, reading: true, allowsDialog: true) { tab in
                try await self.listCookies(request, tab, name: try request.require("name", "the cookie's name"), showValues: true)
            }
        }
        register("cookies.set") { request in
            try await self.onPage(request, allowsDialog: true) { tab in try await self.setCookie(request, tab) }
        }
        register("cookies.clear") { request in
            try await self.onPage(request, allowsDialog: true) { tab in try await self.clearCookies(request, tab) }
        }
        register("storage.get") { request in
            try await self.onPage(request, reading: true) { tab in try await self.storage("get", request, tab) }
        }
        register("storage.set") { request in
            try await self.onPage(request) { tab in try await self.storage("set", request, tab) }
        }
        register("storage.remove") { request in
            try await self.onPage(request) { tab in try await self.storage("remove", request, tab) }
        }
        register("storage.clear") { request in
            try await self.onPage(request) { tab in try await self.storage("clear", request, tab) }
        }
        register("state.save") { request in
            try await self.onPage(request) { tab in try await self.saveState(request, tab) }
        }
        register("state.load") { request in
            try await self.loadState(request)
        }
    }

    // MARK: - Sites

    /// The cookies a command reaches: those of a site (a registrable
    /// domain and its subdomains) or of a host and what it's sent
    struct CookieScope {
        /// `github.com`, `app.example.com`, `127.0.0.1`
        let domain: String

        /// The cookie is for the domain, one under it, or a domain cookie of
        /// one above it (which the domain is sent too)
        func contains(_ cookie: HTTPCookie) -> Bool {
            let cookieDomain = cookie.domain.lowercased()
            let bare = cookieDomain.hasPrefix(".") ? String(cookieDomain.dropFirst()) : cookieDomain
            return bare == domain || bare.hasSuffix("." + domain)
                || cookieDomain.hasPrefix(".") && domain.hasSuffix("." + bare)
        }

        func contains(host: String) -> Bool {
            let host = host.lowercased()
            return host == domain || host.hasSuffix("." + domain)
        }
    }

    /// `domain` as given (a host, `.host`, or an address), else the site of
    /// the tab's page
    func cookieScope(_ request: Request, _ tab: BrowserTab) throws -> CookieScope {
        if let given = request.string("domain"), !given.isEmpty {
            guard let domain = Self.host(fromDomain: given) else {
                throw CommandLineError.usage("“\(given)” isn't a domain.", remedy: "Name it like example.com.")
            }
            return CookieScope(domain: domain)
        }
        guard let host = URL(string: tab.url)?.host?.lowercased(), !host.isEmpty else {
            throw CommandLineError("no_page", "\(CommandLineControl.shared.handle(for: tab.id)) shows no website.",
                                   remedy: "Open one with `klar open <url>`, or name a site with --domain.")
        }
        return CookieScope(domain: Self.site(ofHost: host))
    }

    /// A domain's host: `example.com`, `.example.com`, `https://example.com/x`
    static func host(fromDomain text: String) -> String? {
        var text = text.trimmingCharacters(in: .whitespaces).lowercased()
        if text.contains("://") { text = URL(string: text)?.host?.lowercased() ?? "" }
        while text.hasPrefix(".") { text.removeFirst() }
        if text.hasSuffix(".") { text.removeLast() }
        guard !text.isEmpty, !text.contains("/"), !text.contains(" ") else { return nil }
        return text
    }

    /// A host's site: its registrable domain (`github.com` for
    /// `gist.github.com`), or the host itself for an IP address or a name of
    /// one label (`localhost`)
    static func site(ofHost host: String) -> String {
        let isAddress = host.contains(":") || host.split(separator: ".").allSatisfy { $0.allSatisfy(\.isNumber) }
        guard !isAddress, host.contains(".") else { return host }
        return URLUtilities.baseDomain(of: "https://\(host)/") ?? host
    }

    func dataStore(of tab: BrowserTab) -> WKWebsiteDataStore {
        SpaceManager.shared.websiteDataStore(for: tab)
    }

    /// Which profile a tab's cookies are in, for answers
    func profileName(of tab: BrowserTab) -> String {
        SpaceManager.shared.profileID(of: tab) == nil
            ? "the shared profile"
            : "\(SpaceManager.shared.space(withID: tab.spaceID)?.name ?? "its space")'s profile"
    }

    // MARK: - Cookies

    private func listCookies(_ request: Request, _ tab: BrowserTab, name: String?, showValues: Bool) async throws -> Answer {
        let scope = try cookieScope(request, tab)
        let cookies = await dataStore(of: tab).httpCookieStore.allCookies()
            .filter { scope.contains($0) && (name == nil || $0.name == name) }
            .sorted { ($0.domain, $0.name, $0.path) < ($1.domain, $1.name, $1.path) }
        if let name, cookies.isEmpty {
            throw CommandLineError("no_cookie", "\(scope.domain) has no cookie named \(name).",
                                   remedy: "`klar cookies` lists its cookies.")
        }
        let data = cookies.map { Self.cookieData($0, value: showValues) }
        guard !cookies.isEmpty else {
            return Answer(data, text: "\(scope.domain) has no cookies in \(profileName(of: tab)).")
        }
        let nameWidth = min(cookies.map(\.name.count).max() ?? 0, 32)
        let domainWidth = min(cookies.map(\.domain.count).max() ?? 0, 32)
        var lines = cookies.map { cookie in
            var line = Self.clip(cookie.name, 32).padding(toLength: nameWidth, withPad: " ", startingAt: 0) + "  "
                + Self.clip(cookie.domain, 32).padding(toLength: domainWidth, withPad: " ", startingAt: 0) + "  "
                + Self.cookieSummary(cookie)
            if showValues { line += "\n    " + cookie.value }
            return line
        }
        let count = cookies.count == 1 ? "1 cookie" : "\(cookies.count) cookies"
        lines.insert("\(scope.domain): \(count) in \(profileName(of: tab))"
                     + (showValues ? "" : " (values left out: `klar cookies get <name>`, or --values)"), at: 0)
        // Sites choose cookies' names and values
        return Answer(data, text: lines.joined(separator: "\n"), untrusted: true)
    }

    /// A cookie in Playwright's shape, its value only when asked
    static func cookieData(_ cookie: HTTPCookie, value: Bool) -> [String: Any] {
        var data: [String: Any] = [
            "name": cookie.name,
            "domain": cookie.domain,
            "path": cookie.path,
            "expires": cookie.expiresDate.map { $0.timeIntervalSince1970.rounded() } ?? -1,
            "httpOnly": cookie.isHTTPOnly,
            "secure": cookie.isSecure,
            "sameSite": sameSite(of: cookie),
            "size": cookie.name.utf8.count + cookie.value.utf8.count,
        ]
        if value { data["value"] = cookie.value }
        return data
    }

    static func sameSite(of cookie: HTTPCookie) -> String {
        switch cookie.sameSitePolicy?.rawValue.lowercased() {
        case "lax": "Lax"
        case "strict": "Strict"
        default: "None"
        }
    }

    /// Its path, when it expires and its flags
    private static func cookieSummary(_ cookie: HTTPCookie) -> String {
        let expires = cookie.expiresDate.map { date in
            date < Date() ? "expired" : "until " + date.formatted(.iso8601.year().month().day())
        } ?? "session"
        var flags = [cookie.path, expires]
        if cookie.isSecure { flags.append("Secure") }
        if cookie.isHTTPOnly { flags.append("HttpOnly") }
        flags.append("SameSite=\(sameSite(of: cookie))")
        flags.append("\(cookie.name.utf8.count + cookie.value.utf8.count) bytes")
        return flags.joined(separator: "  ")
    }

    private func setCookie(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let name = try request.require("name", "the cookie's name")
        let value = request.string("value") ?? ""
        // Host-only for the page's host unless a domain is given
        // (`.example.com` for its subdomains too)
        let domain: String
        if let given = request.string("domain"), !given.isEmpty {
            guard let host = Self.host(fromDomain: given) else {
                throw CommandLineError.usage("“\(given)” isn't a domain.", remedy: "Name it like example.com, or .example.com for its subdomains too.")
            }
            domain = given.trimmingCharacters(in: .whitespaces).hasPrefix(".") ? "." + host : host
        } else {
            guard let host = URL(string: tab.url)?.host?.lowercased(), !host.isEmpty else {
                throw CommandLineError("no_page", "\(CommandLineControl.shared.handle(for: tab.id)) shows no website to set a cookie for.",
                                       remedy: "Open one with `klar open <url>`, or name the domain with --domain.")
            }
            domain = host
        }
        let cookie = try Self.makeCookie([
            "name": name, "value": value, "domain": domain, "path": request.string("path") ?? "/",
            "expires": request.double("expires") ?? -1, "secure": request.bool("secure"),
            "httpOnly": request.bool("httpOnly"), "sameSite": request.string("sameSite") ?? "Lax",
        ])
        await dataStore(of: tab).httpCookieStore.setCookie(cookie)
        return Answer(Self.cookieData(cookie, value: false),
                      text: "✓ Set \(name) for \(domain) in \(profileName(of: tab)): \(Self.cookieSummary(cookie))", untrusted: true)
    }

    /// A cookie from Playwright's shape (`expires` in seconds since 1970, -1
    /// for the session)
    static func makeCookie(_ data: [String: Any]) throws -> HTTPCookie {
        guard let name = data["name"] as? String, !name.isEmpty, let domain = data["domain"] as? String, !domain.isEmpty else {
            throw CommandLineError.usage("A cookie needs a name and a domain.")
        }
        guard !name.contains(where: { ";=,".contains($0) || $0.isWhitespace }) else {
            throw CommandLineError.usage("A cookie's name can't have spaces, ;, = or , in it.")
        }
        let value = data["value"] as? String ?? ""
        guard !value.contains(";"), !value.contains(where: \.isNewline) else {
            throw CommandLineError.usage("A cookie's value can't have ; or line breaks in it.")
        }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: data["path"] as? String ?? "/",
        ]
        let expires = (data["expires"] as? NSNumber)?.doubleValue ?? -1
        if expires > 0 { properties[.expires] = Date(timeIntervalSince1970: expires) }
        if (data["secure"] as? Bool) == true { properties[.secure] = "TRUE" }
        if (data["httpOnly"] as? Bool) == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        switch (data["sameSite"] as? String)?.lowercased() {
        case "strict": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict.rawValue
        case "none": properties[.sameSitePolicy] = "none"
        default: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax.rawValue
        }
        guard let cookie = HTTPCookie(properties: properties) else {
            throw CommandLineError.usage("That isn't a cookie WebKit takes (\(name) for \(domain)).")
        }
        return cookie
    }

    private func clearCookies(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let scope = try cookieScope(request, tab)
        let name = request.string("name").flatMap { $0.isEmpty ? nil : $0 }
        let store = dataStore(of: tab).httpCookieStore
        let cookies = await store.allCookies().filter { scope.contains($0) && (name == nil || $0.name == name) }
        for cookie in cookies {
            await store.deleteCookie(cookie)
        }
        let what = name.map { "\(cookies.count == 1 ? "the" : "\(cookies.count)") cookie\(cookies.count == 1 ? "" : "s") named \($0)" }
            ?? (cookies.count == 1 ? "1 cookie" : "\(cookies.count) cookies")
        let text = cookies.isEmpty
            ? "\(scope.domain) had no \(name.map { "cookie named \($0)" } ?? "cookies") in \(profileName(of: tab))."
            : "✓ Cleared \(what) for \(scope.domain) in \(profileName(of: tab)). Reload the page for it to notice: `klar reload`."
        return Answer(["cleared": cookies.count, "domain": scope.domain], text: text, untrusted: name != nil)
    }

    // MARK: - Storage

    /// Local or session storage in the tab's page (Klar's content world
    /// shares it with the page's scripts)
    private func storage(_ action: String, _ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let kind = request.string("kind")?.lowercased() == "session" ? "session" : "local"
        let key = request.string("key")
        if action == "set" || action == "remove", key?.isEmpty != false {
            throw CommandLineError.usage("Name the key.")
        }
        let webView = try await webView(of: tab, inWindow: false)
        let script = """
        const area = kind === 'session' ? sessionStorage : localStorage;
        switch (action) {
        case 'get':
          if (key !== null) return { found: area.getItem(key) !== null, value: area.getItem(key) };
          const items = [];
          for (let i = 0; i < area.length; i++) { const k = area.key(i); items.push([k, area.getItem(k)]); }
          return { items, origin: location.origin };
        case 'set': area.setItem(key, value); return { count: area.length };
        case 'remove': const had = area.getItem(key) !== null; area.removeItem(key); return { had };
        case 'clear': const count = area.length; area.clear(); return { count };
        }
        """
        let arguments: [String: Any] = ["action": action, "kind": kind, "key": orNull(key), "value": request.string("value") ?? ""]
        let result = try await untilDialog(tab) {
            do {
                return try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: CommandLinePageScript.world)
            } catch {
                throw Self.scriptError(error)
            }
        } as? [String: Any] ?? [:]
        let area = "\(kind)Storage"
        switch action {
        case "get" where key != nil:
            guard result["found"] as? Bool == true, let value = result["value"] as? String else {
                throw CommandLineError("no_key", "The page's \(area) has no \(key ?? "").",
                                       remedy: "`klar storage \(kind)` lists its keys.")
            }
            return Answer(value, text: value, untrusted: true)
        case "get":
            let items = (result["items"] as? [[Any]] ?? []).compactMap { pair -> (String, String)? in
                guard pair.count == 2, let key = pair[0] as? String else { return nil }
                return (key, pair[1] as? String ?? "")
            }.sorted { $0.0 < $1.0 }
            let origin = result["origin"] as? String ?? tab.url
            let data = Dictionary(items, uniquingKeysWith: { first, _ in first })
            guard !items.isEmpty else { return Answer(data, text: "\(origin) has nothing in \(area).", untrusted: true) }
            let lines = ["\(origin): \(items.count) in \(area)"]
                + items.map { "\(Self.clip($0.0, 60)) = \(Self.clip($0.1, 200))" + ($0.1.count > 200 ? "  (\($0.1.count) characters)" : "") }
            return Answer(data, text: lines.joined(separator: "\n"), untrusted: true)
        case "set":
            return Answer(result, text: "✓ Set \(key ?? "") in the page's \(area)", untrusted: true)
        case "remove":
            return Answer(result, text: result["had"] as? Bool == true
                          ? "✓ Removed \(key ?? "") from the page's \(area)" : "The page's \(area) had no \(key ?? "").", untrusted: true)
        default:
            let count = result["count"] as? Int ?? 0
            return Answer(result, text: "✓ Cleared the page's \(area) (\(count) item\(count == 1 ? "" : "s"))")
        }
    }

    // MARK: - Saved state

    /// `state.save`: the site's cookies and its page's localStorage, written
    /// by Klar to the file, owner-only
    private func saveState(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        let path = try Self.statePath(request)
        try Self.checkReplaceable(path)
        let scope = try cookieScope(request, tab)
        let store = dataStore(of: tab)
        let cookies = await store.httpCookieStore.allCookies()
            .filter { scope.contains($0) && ($0.expiresDate.map { $0 > Date() } ?? true) }
            .sorted { ($0.domain, $0.name) < ($1.domain, $1.name) }

        // The page's own origin when it's on the site; else the site's front
        // page's, read without loading it
        var origins: [[String: Any]] = []
        let page = URL(string: tab.url)
        let origin: URL?
        if let page, let host = page.host, scope.contains(host: host), let pageOrigin = Self.origin(of: page) {
            origin = pageOrigin
            let items = try await pageLocalStorage(tab)
            if !items.isEmpty { origins.append(Self.originData(pageOrigin, items)) }
        } else {
            origin = URL(string: "https://\(scope.domain)")
            if let origin {
                let items = try await CommandLineOriginStorage.localStorage(of: origin, in: store)
                if !items.isEmpty { origins.append(Self.originData(origin, items)) }
            }
        }

        let state: [String: Any] = ["cookies": cookies.map { Self.cookieData($0, value: true) }, "origins": origins]
        let json = try JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try Self.writePrivately(json, to: path)

        let itemCount = origins.reduce(0) { $0 + (($1["localStorage"] as? [Any])?.count ?? 0) }
        let domains = Array(Set(cookies.map { $0.domain.hasPrefix(".") ? String($0.domain.dropFirst()) : $0.domain })).sorted()
        var text = "✓ Saved \(cookies.count) cookie\(cookies.count == 1 ? "" : "s") for \(scope.domain)"
        if let origin {
            text += itemCount == 0 ? " (no localStorage at \(origin.absoluteString))"
                : " and \(itemCount) localStorage item\(itemCount == 1 ? "" : "s") of \(origin.absoluteString)"
        }
        text += " to \(path) (only you can read it). It holds sign-ins: keep it private. `klar state load \(path)` signs in again."
        return Answer(["path": path, "cookies": cookies.count, "domains": domains, "site": scope.domain,
                       "origins": origins.map { ["origin": $0["origin"] ?? "", "items": ($0["localStorage"] as? [Any])?.count ?? 0] }],
                      text: text)
    }

    /// `state.load`: a saved state's cookies and localStorage into the
    /// profile of the session's tab, else of the space in front
    private func loadState(_ request: Request) async throws -> Answer {
        let path = try Self.statePath(request)
        let tab: BrowserTab?
        do {
            tab = try pageTab(request, reading: false)
        } catch let error as CommandLineError where error.code == "no_tab" && request.string("tab") == nil {
            tab = nil
        }
        if let tab {
            try CommandLineControl.shared.takeControl(of: tab, client: request.client, session: request.session)
        }
        defer { if let tab { CommandLineControl.shared.commandFinished(in: tab.id) } }
        let front = frontSession
        let store = tab.map(dataStore) ?? SpaceManager.shared.websiteDataStore(
            forProfile: SpaceManager.shared.profileID(ofSpace: front.spaceSelection.activeSpaceID))
        let profile = tab.map(profileName) ?? (SpaceManager.shared.profileID(ofSpace: front.spaceSelection.activeSpaceID) == nil
            ? "the shared profile" : "\(front.spaceSelection.activeSpace?.name ?? "the space in front")'s profile")

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            throw CommandLineError("no_file", "There's no file at \(path).")
        }
        guard (attributes[.size] as? Int ?? 0) <= 20_000_000, let data = FileManager.default.contents(atPath: path),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              state["cookies"] is [Any] || state["origins"] is [Any] else {
            throw CommandLineError("not_state", "\(path) isn't a saved state.",
                                   remedy: "Use a file `klar state save` wrote (Playwright's storageState format).")
        }

        var loaded = 0, skipped = 0
        var domains = Set<String>()
        for case let entry as [String: Any] in state["cookies"] as? [Any] ?? [] {
            let expires = (entry["expires"] as? NSNumber)?.doubleValue ?? -1
            guard expires <= 0 || expires > Date().timeIntervalSince1970, let cookie = try? Self.makeCookie(entry) else {
                skipped += 1
                continue
            }
            await store.httpCookieStore.setCookie(cookie)
            loaded += 1
            domains.insert(cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain)
        }

        var origins: [String] = []
        for case let entry as [String: Any] in state["origins"] as? [Any] ?? [] {
            guard let text = entry["origin"] as? String, let url = URL(string: text), let origin = Self.origin(of: url) else { continue }
            let items: [(String, String)] = (entry["localStorage"] as? [Any] ?? []).compactMap { item in
                guard let item = item as? [String: Any], let name = item["name"] as? String else { return nil }
                return (name, item["value"] as? String ?? "")
            }
            guard !items.isEmpty else { continue }
            if let tab, let page = URL(string: tab.url), Self.origin(of: page) == origin {
                try await setPageLocalStorage(items, in: tab)
            } else {
                try await CommandLineOriginStorage.setLocalStorage(items, of: origin, in: store)
            }
            origins.append(origin.absoluteString)
        }

        var text = "✓ Loaded \(loaded) cookie\(loaded == 1 ? "" : "s")"
        if !domains.isEmpty { text += " for " + domains.sorted().prefix(5).joined(separator: ", ") + (domains.count > 5 ? "…" : "") }
        if !origins.isEmpty { text += " and the localStorage of " + origins.joined(separator: ", ") }
        text += " into \(profile)."
        if skipped > 0 { text += " Left out \(skipped) expired or malformed cookie\(skipped == 1 ? "" : "s")." }
        text += tab.flatMap { URL(string: $0.url)?.host }.map { _ in " Reload the page for the site to see them: `klar reload`." }
            ?? " Open the site now: `klar open <url>`."
        return Answer(["cookies": loaded, "skipped": skipped, "domains": domains.sorted(), "origins": origins], text: text)
    }

    private func pageLocalStorage(_ tab: BrowserTab) async throws -> [(String, String)] {
        let webView = try await webView(of: tab, inWindow: false)
        let result = try await untilDialog(tab) {
            do {
                return try await webView.callAsyncJavaScript(CommandLineOriginStorage.readScript, arguments: [:], in: nil,
                                                             contentWorld: CommandLinePageScript.world)
            } catch {
                throw Self.scriptError(error)
            }
        }
        return CommandLineOriginStorage.items(from: result)
    }

    private func setPageLocalStorage(_ items: [(String, String)], in tab: BrowserTab) async throws {
        let webView = try await webView(of: tab, inWindow: false)
        _ = try await untilDialog(tab) {
            do {
                return try await webView.callAsyncJavaScript(CommandLineOriginStorage.writeScript,
                                                             arguments: ["items": items.map { [$0.0, $0.1] }], in: nil,
                                                             contentWorld: CommandLinePageScript.world)
            } catch {
                throw Self.scriptError(error)
            }
        }
    }

    static func origin(of url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host?.lowercased() else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = url.port
        return components.url
    }

    private static func originData(_ origin: URL, _ items: [(String, String)]) -> [String: Any] {
        ["origin": origin.absoluteString, "localStorage": items.map { ["name": $0.0, "value": $0.1] }]
    }

    // MARK: - The file

    private static func statePath(_ request: Request) throws -> String {
        let given = try request.require("path", "the file's path")
        let path = (given as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else {
            throw CommandLineError.usage("Give the file's absolute path, not \(given).")
        }
        return (path as NSString).standardizingPath
    }

    /// A file that's there is replaced only if it's a saved state too
    private static func checkReplaceable(_ path: String) throws {
        var isFolder: ObjCBool = false
        let folder = (path as NSString).deletingLastPathComponent
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
            throw CommandLineError("no_folder", "There's no folder \(folder).")
        }
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { return }
        guard !isFolder.boolValue, let data = FileManager.default.contents(atPath: path),
              let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any], existing["cookies"] is [Any] else {
            throw CommandLineError("file_exists", "\(path) is there and isn't a saved state, so it's left as it is.",
                                   remedy: "Save to another path.")
        }
    }

    /// Writes a file only its owner can read (0600 from the start, swapped
    /// into place whole)
    private static func writePrivately(_ data: Data, to path: String) throws {
        let folder = (path as NSString).deletingLastPathComponent
        let temporary = (folder as NSString).appendingPathComponent(".klar-state-\(UUID().uuidString).tmp")
        let descriptor = Darwin.open(temporary, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else {
            throw CommandLineError("failed", "Couldn't write in \(folder): \(String(cString: strerror(errno))).")
        }
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        Darwin.close(descriptor)
        guard written == data.count, Darwin.rename(temporary, path) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.unlink(temporary)
            throw CommandLineError("failed", "Couldn't write \(path): \(reason).")
        }
    }
}

/// An origin's localStorage in a data store without a tab at it: a hidden
/// web view on the store loads the origin's address without the network
/// (`loadSimulatedRequest`), so the document has its origin, and reads or
/// writes its storage, which the store keeps for every tab.
@MainActor
enum CommandLineOriginStorage {
    static let readScript = """
    const items = [];
    for (let i = 0; i < localStorage.length; i++) { const k = localStorage.key(i); items.push([k, localStorage.getItem(k)]); }
    return items;
    """

    static let writeScript = """
    for (const [k, v] of items) localStorage.setItem(k, v);
    return items.length;
    """

    static func items(from result: Any?) -> [(String, String)] {
        (result as? [[Any]] ?? []).compactMap { pair in
            guard pair.count == 2, let key = pair[0] as? String else { return nil }
            return (key, pair[1] as? String ?? "")
        }
    }

    static func localStorage(of origin: URL, in store: WKWebsiteDataStore) async throws -> [(String, String)] {
        items(from: try await run(readScript, [:], at: origin, in: store))
    }

    static func setLocalStorage(_ items: [(String, String)], of origin: URL, in store: WKWebsiteDataStore) async throws {
        _ = try await run(writeScript, ["items": items.map { [$0.0, $0.1] }], at: origin, in: store)
    }

    private static func run(_ script: String, _ arguments: [String: Any], at origin: URL, in store: WKWebsiteDataStore) async throws -> Any? {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100), configuration: configuration)
        let loader = Loader()
        webView.navigationDelegate = loader
        defer { webView.navigationDelegate = nil }
        let address = URL(string: origin.absoluteString + "/") ?? origin
        let response = HTTPURLResponse(url: address, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/html; charset=utf-8"])!
        try await loader.load {
            webView.loadSimulatedRequest(URLRequest(url: address), response: response,
                                         responseData: Data("<!doctype html><title></title>".utf8))
        }
        do {
            return try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .defaultClient)
        } catch {
            throw CommandLineError("failed", "Couldn't reach \(origin.absoluteString)'s storage: \(error.localizedDescription)")
        }
    }

    /// Waits for the hidden web view's document, 10 s at most
    private final class Loader: NSObject, WKNavigationDelegate {
        private var continuation: CheckedContinuation<Void, Error>?

        func load(_ start: () -> Void) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.continuation = continuation
                start()
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    self?.finish(CommandLineError("timeout", "The site's storage didn't open in time."))
                }
            }
        }

        private func finish(_ error: Error?) {
            guard let continuation else { return }
            self.continuation = nil
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finish(nil)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            finish(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish(error)
        }
    }
}
