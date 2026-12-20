import AppKit

/// Klar's own methods for the `klar` command: windows, spaces, tabs and
/// history, as the sidebar shows them. Private tabs are left out of every
/// list and can't be named.
extension CommandLineMethods {
    func registerKlarMethods() {
        register("klar.status", "Klar's version, windows and the command's session", changes: false) { request in
            self.status(request)
        }
        register("windows.list", "The browser windows, the one in front first", changes: false) { _ in
            self.listWindows()
        }
        register("spaces.list", "The spaces, and which one the window in front shows", changes: false) { _ in
            self.listSpaces()
        }
        register("spaces.switch", "Show a space in the window in front (by name or number)", changes: true) { request in
            let space = try self.space(named: try request.require("space", "a space's name or number"))
            self.frontSession.spaceSelection.switchTo(space.id)
            return Answer(["id": space.id.uuidString, "name": space.name], text: "✓ Showing \(space.name)")
        }
        register("tabs.list", "A window's tabs: pinned sites, then each space's saved and open tabs", changes: false) { request in
            try self.listTabs(request)
        }
        register("tabs.open", "Open addresses (or searches) in new tabs, in the background unless shown", changes: true) { request in
            try await self.open(request)
        }
        register("tabs.show", "Select a tab and bring its window to the front", changes: true) { request in
            try self.show(request)
        }
        register("tabs.close", "Close tabs (the session's current tab without any named)", changes: true) { request in
            try self.close(request)
        }
        register("session.use", "Make a tab the session's current tab, which page commands act on", changes: true) { request in
            let name = try request.require("tab", "a tab (a handle from `klar tabs`, or active)")
            let tab = try self.browserTab(named: name)
            try self.checkReachable(tab)
            request.session.currentTabID = tab.id
            let borrowed = name.lowercased() == "active" ? " (the tab in front, borrowed: `klar open` won't navigate it)" : ""
            return Answer(self.tabData(tab), text: "✓ Using \(self.line(for: tab).trimmingCharacters(in: .whitespaces))\(borrowed)",
                          untrusted: true)
        }
        register("session.info", "The session's current tab and the tabs it opened", changes: false) { request in
            self.sessionInfo(request)
        }
        register("history.search", "Pages visited recently, newest first, optionally matching words", changes: false) { request in
            await self.searchHistory(request)
        }
    }

    // MARK: - Status

    private func status(_ request: Request) -> Answer {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        #if DEBUG
        let build = "debug"
        #else
        let build = "release"
        #endif
        let windows = BrowserWindowSession.open.count
        let current = request.session.currentTabID.flatMap { id in BrowserWindowSession.allTabs.first { $0.id == id } }
        var lines = ["Klar \(version)\(build == "debug" ? " (Debug)" : "") · \(windows) window\(windows == 1 ? "" : "s")"]
        lines.append("Session: \(request.session.name) · caller: \(request.client.name)")
        if let current { lines.append("Current tab: \(line(for: current).trimmingCharacters(in: .whitespaces))") }
        return Answer([
            "version": version,
            "build": build,
            "windows": windows,
            "session": request.session.name,
            "client": request.client.name,
            "currentTab": current.map { tabData($0) } as Any,
            "protocol": CommandLineProtocol.version,
        ], text: lines.joined(separator: "\n"), untrusted: current != nil)
    }

    // MARK: - Windows and spaces

    private func listWindows() -> Answer {
        var data: [[String: Any]] = []
        var lines: [String] = []
        for (index, session) in BrowserWindowSession.open.enumerated() {
            let space = session.spaceSelection.activeSpace?.name ?? ""
            let tabCount = session.tabManager.tabs.filter { !$0.isPrivate && !session.tabManager.isEmptyPane($0) }.count
            let active = session.tabManager.activeTab
            data.append([
                "handle": "w\(index + 1)",
                "id": session.id.uuidString,
                "front": index == 0,
                "space": space,
                "tabs": tabCount,
                "activeTab": active.flatMap { $0.isPrivate ? nil : tabData($0) } as Any,
            ])
            let shown = active.map { $0.isPrivate ? "a private tab" : Self.clip($0.title.isEmpty ? $0.url : $0.title, 60) } ?? "no tab"
            lines.append("\(index == 0 ? "*" : " ")w\(index + 1)  \(space) · \(tabCount) tab\(tabCount == 1 ? "" : "s") · showing \(shown)")
        }
        return Answer(data, text: lines.isEmpty ? "No windows are open." : lines.joined(separator: "\n"), untrusted: true)
    }

    private func listSpaces() -> Answer {
        let front = frontSession
        let activeID = front.spaceSelection.activeSpaceID
        var data: [[String: Any]] = []
        var lines: [String] = []
        for (index, space) in SpaceManager.shared.spaces.enumerated() {
            let count = front.spaceSelection.tabCount(inSpace: space.id)
            data.append([
                "index": index + 1, "id": space.id.uuidString, "name": space.name,
                "active": space.id == activeID, "tabs": count, "separateProfile": space.usesSeparateProfile,
            ])
            let profile = space.usesSeparateProfile ? " · own profile" : ""
            lines.append("\(space.id == activeID ? "*" : " ")\(index + 1)  \(space.name) · \(count) tab\(count == 1 ? "" : "s")\(profile)")
        }
        return Answer(data, text: lines.joined(separator: "\n"))
    }

    /// A space by name (any case, whole or its start) or number (from 1)
    func space(named name: String) throws -> Space {
        let spaces = SpaceManager.shared.spaces
        if let number = Int(name), spaces.indices.contains(number - 1) { return spaces[number - 1] }
        let wanted = name.lowercased()
        if let space = spaces.first(where: { $0.name.lowercased() == wanted })
            ?? spaces.first(where: { $0.name.lowercased().hasPrefix(wanted) }) {
            return space
        }
        throw CommandLineError("unknown_space", "There's no space “\(name)”.",
                               remedy: "`klar spaces` lists them: \(spaces.map(\.name).joined(separator: ", ")).")
    }

    /// A window by handle (`w2`) or number; the one in front without one
    func window(named name: String?) throws -> BrowserWindowSession {
        guard let name, !name.isEmpty else { return frontSession }
        let open = BrowserWindowSession.open
        let digits = name.lowercased().hasPrefix("w") ? String(name.dropFirst()) : name
        guard let number = Int(digits), open.indices.contains(number - 1) else {
            throw CommandLineError("unknown_window", "There's no window \(name).", remedy: "`klar windows` lists them.")
        }
        return open[number - 1]
    }

    // MARK: - Tabs

    func tabData(_ tab: BrowserTab) -> [String: Any] {
        var data: [String: Any] = [
            "handle": CommandLineControl.shared.handle(for: tab.id),
            "id": tab.id.uuidString,
            "title": tab.title,
            "url": tab.url,
            "loading": tab.isLoading,
        ]
        if let space = SpaceManager.shared.space(withID: tab.spaceID) { data["space"] = space.name }
        if let controller = tab.controllingCommandLine { data["controlledBy"] = controller }
        return data
    }

    private func listTabs(_ request: Request) throws -> Answer {
        let session = try window(named: request.string("window"))
        let spaceFilter = try request.string("space").map { try space(named: $0).id }
        let structure = SidebarStore.shared.structure
        let sidebar = session.sidebarManager
        let tabManager = session.tabManager
        let pages = Dictionary(tabManager.tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let savedPages = sidebar.sidebarToBrowserTabMapping
        let mapped = Set(savedPages.values)
        let activeID = tabManager.activeTabId
        let activeSpaceID = session.spaceSelection.activeSpaceID
        let control = CommandLineControl.shared

        var data: [[String: Any]] = []
        var lines: [String] = []

        func flags(_ page: BrowserTab?) -> [String] {
            var flags: [String] = []
            if let page {
                if page.isLoading { flags.append("loading") }
                if page.isPlayingMedia { flags.append("playing") }
                if page.isSuspended { flags.append("suspended") }
                if let controller = page.controllingCommandLine { flags.append("controlled by \(controller)") }
            }
            return flags
        }

        func addSaved(_ savedID: UUID, kind: String, folder: [String], indent: String) {
            guard let saved = structure.tabs[savedID] else { return }
            let page = savedPages[savedID].flatMap { pages[$0] }
            let id = page?.id ?? savedID
            let handle = control.handle(for: id)
            var tabFlags = flags(page)
            if page == nil { tabFlags.insert(saved.isUnloaded ? "unloaded" : "open in another window", at: 0) }
            var entry: [String: Any] = [
                "handle": handle, "id": id.uuidString, "savedTabID": savedID.uuidString, "kind": kind,
                "title": page?.title ?? saved.displayTitle, "url": page?.url ?? saved.url,
                "active": page?.id == activeID, "open": page != nil, "flags": tabFlags,
            ]
            if !folder.isEmpty { entry["folder"] = folder.joined(separator: " › ") }
            if let space = SpaceManager.shared.space(withID: saved.collectionID) { entry["space"] = space.name }
            data.append(entry)
            let title = page?.title.isEmpty == false ? page!.title : saved.displayTitle
            let suffix = tabFlags.isEmpty ? "" : "  (\(tabFlags.joined(separator: ", ")))"
            lines.append("\(page?.id == activeID ? "*" : " ")\(indent)\(handle.padding(toLength: 4, withPad: " ", startingAt: 0)) "
                         + "\(Self.clip(title.isEmpty ? "Untitled" : title, 60))  \(Self.clip(page?.url ?? saved.url, 100))\(suffix)")
        }

        func addFolder(_ folderID: UUID, path: [String], indent: String) {
            guard let folder = structure.folders[folderID] else { return }
            let path = path + [folder.displayTitle]
            lines.append("  \(indent)▸ \(folder.displayTitle)")
            for child in folder.childrenIds {
                if structure.folders[child] != nil {
                    addFolder(child, path: path, indent: indent + "  ")
                } else {
                    addSaved(child, kind: "saved", folder: path, indent: indent + "  ")
                }
            }
        }

        if spaceFilter == nil, !structure.pinnedItems.isEmpty {
            lines.append("Pinned")
            for id in structure.pinnedItems { addSaved(id, kind: "pinned", folder: [], indent: "  ") }
        }

        let groups = OpenTabStore.shared.groups(ofPages: tabManager.tabs)
        for space in SpaceManager.shared.spaces where spaceFilter == nil || spaceFilter == space.id {
            let savedItems = structure.rootItems.filter {
                (structure.tabs[$0]?.collectionID ?? structure.folders[$0]?.collectionID) == space.id
            }
            let openPages = tabManager.tabs.filter {
                !mapped.contains($0.id) && !$0.isPrivate && !tabManager.isEmptyPane($0) && !$0.isEmpty && $0.spaceID == space.id
            }
            guard !savedItems.isEmpty || !openPages.isEmpty else { continue }
            lines.append(space.name + (space.id == activeSpaceID ? " (shown)" : ""))
            for item in savedItems {
                if structure.folders[item] != nil {
                    addFolder(item, path: [], indent: "")
                } else {
                    addSaved(item, kind: "saved", folder: [], indent: "  ")
                }
            }
            if !savedItems.isEmpty, !openPages.isEmpty { lines.append("  ──") }
            for page in openPages {
                var pageFlags = flags(page)
                if page.hasOpener { pageFlags.insert("opened by a page", at: 0) }
                if let group = groups[page.id] { pageFlags.insert("group \(group.title)", at: 0) }
                var entry = tabData(page)
                entry["kind"] = page.hasOpener ? "popup" : "open"
                entry["active"] = page.id == activeID
                entry["open"] = true
                entry["flags"] = pageFlags
                if let group = groups[page.id] { entry["group"] = group.title }
                data.append(entry)
                let suffix = pageFlags.isEmpty ? "" : "  (\(pageFlags.joined(separator: ", ")))"
                lines.append(line(for: page, marker: (page.id == activeID ? "*" : " ") + "  ") + suffix)
            }
        }
        let text = lines.isEmpty ? "No tabs." : lines.joined(separator: "\n")
        return Answer(data, text: text, untrusted: true)
    }

    private func open(_ request: Request) async throws -> Answer {
        let addresses = request.strings("urls")
        guard !addresses.isEmpty else { throw CommandLineError.usage("Name an address or a search to open.") }
        let show = request.bool("show")
        let session = try window(named: request.string("window"))
        let spaceID = try request.string("space").map { try space(named: $0).id }
        let timeout = request.double("timeout") ?? 20
        let shouldWait = request.params["wait"] == nil || request.bool("wait")

        // `reuse`: the session's own tab (one it opened) loads the address,
        // rather than a tab more for every page an agent goes to
        var loadsHere = request.bool("here")
        if !loadsHere, request.bool("reuse"), addresses.count == 1, !show, request.string("tab") == nil,
           request.string("window") == nil, request.string("space") == nil,
           let current = request.session.currentTabID, request.session.openedTabIDs.contains(current),
           BrowserWindowSession.allTabs.contains(where: { $0.id == current }) {
            loadsHere = true
        }
        if loadsHere {
            guard addresses.count == 1 else { throw CommandLineError.usage("--here opens one address.") }
            let tab = try pageTab(request, reading: false)
            try CommandLineControl.shared.takeControl(of: tab, client: request.client, session: request.session)
            defer { CommandLineControl.shared.commandFinished(in: tab.id) }
            try navigate(tab, to: addresses[0])
            if shouldWait { _ = await waitForLoad(tab, timeout: timeout) }
            return Answer(tabData(tab), text: "✓ \(line(for: tab).trimmingCharacters(in: .whitespaces))", untrusted: true)
        }

        var opened: [BrowserTab] = []
        for address in addresses {
            let url = URLUtilities.formatURLForNavigation(address)
            guard Self.isWebPage(url) else {
                throw CommandLineError("not_web_page", "Programs can only open web pages, not \(url).")
            }
            let id = session.tabManager.createNewTab(url: url, isExternalURL: true, activate: show && opened.isEmpty,
                                                     inSpace: spaceID)
            guard let tab = session.tabManager.tabs.first(where: { $0.id == id }) else {
                throw CommandLineError("blocked", "Klar didn't open \(url).")
            }
            request.session.openedTabIDs.insert(tab.id)
            request.session.currentTabID = tab.id
            opened.append(tab)
        }
        if show { bringForward(session) }
        if shouldWait {
            for tab in opened { _ = await waitForLoad(tab, timeout: timeout) }
        }
        let where_ = show ? "" : " in the background"
        let lines = opened.map { "✓ Opened\(where_): \(line(for: $0).trimmingCharacters(in: .whitespaces))" + ($0.isLoading ? " (still loading)" : "") }
        return Answer(opened.map { tabData($0) }, text: lines.joined(separator: "\n"), untrusted: true)
    }

    /// Loads an address (or a search) in a tab
    func navigate(_ tab: BrowserTab, to address: String) throws {
        let url = URLUtilities.formatURLForNavigation(address)
        guard Self.isWebPage(url), let target = URL(string: url) else {
            throw CommandLineError("not_web_page", "Programs can only open web pages, not \(url).")
        }
        if let webView = TabWebViewCoordinator.coordinator(for: tab.id)?.webView {
            webView.load(URLRequest(url: target))
        } else {
            // A tab without a web view gets one and loads, once its window's
            // panes look at its tabs again
            tab.navigateToURL(url)
            BrowserWindowSession.owner(ofTab: tab.id)?.tabManager.objectWillChange.send()
        }
    }

    /// Waits until the tab has loaded its page, or `timeout` seconds: false
    /// if it's still loading then
    func waitForLoad(_ tab: BrowserTab, timeout: TimeInterval) async -> Bool {
        let start = Date()
        var sawLoading = false
        while Date().timeIntervalSince(start) < timeout {
            if tab.isLoading {
                sawLoading = true
            } else if sawLoading || ((tab.hasLoadedContent || tab.isShowingErrorPage) && Date().timeIntervalSince(start) > 0.4) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return !tab.isLoading
    }

    private func bringForward(_ session: BrowserWindowSession) {
        NSApp.activate()
        session.window?.makeKeyAndOrderFront(nil)
    }

    private func show(_ request: Request) throws -> Answer {
        let name = try request.require("tab", "a tab to show")
        guard let id = CommandLineControl.shared.id(named: name) ?? (name.lowercased() == "active" ? frontSession.tabManager.activeTabId : nil) else {
            throw CommandLineError("unknown_tab", "There's no tab \(name).", remedy: "`klar tabs` lists them.")
        }
        if let tab = BrowserWindowSession.allTabs.first(where: { $0.id == id }), let owner = BrowserWindowSession.owner(ofTab: id) {
            guard !tab.isPrivate else { throw CommandLineError("private_tab", "Programs can't reach private tabs.") }
            owner.sidebarManager.selectItem(owner.sidebarManager.browserToSidebarTabMapping[id] ?? id)
            bringForward(owner)
            return Answer(tabData(tab), text: "✓ Showing \(line(for: tab).trimmingCharacters(in: .whitespaces))", untrusted: true)
        }
        guard let saved = SidebarStore.shared.structure.tabs[id] else {
            throw CommandLineError("unknown_tab", "\(name) has closed.", remedy: "`klar tabs` lists the open ones.")
        }
        let session = frontSession
        session.sidebarManager.selectItem(id)
        bringForward(session)
        return Answer(["id": id.uuidString, "title": saved.displayTitle, "url": saved.url],
                      text: "✓ Opening \(Self.clip(saved.displayTitle, 60))  \(saved.url)", untrusted: true)
    }

    private func close(_ request: Request) throws -> Answer {
        var names = request.strings("tabs")
        if names.isEmpty {
            guard let current = request.session.currentTabID else {
                throw CommandLineError.usage("Name the tabs to close.", remedy: "`klar close t3 t4`, or open a tab with `klar open` first.")
            }
            names = [current.uuidString]
        }
        var closed: [String] = []
        for name in names {
            let tab = try browserTab(named: name)
            guard !tab.isPrivate else { throw CommandLineError("private_tab", "Programs can't reach private tabs.") }
            guard let owner = BrowserWindowSession.owner(ofTab: tab.id) else { continue }
            closed.append(line(for: tab).trimmingCharacters(in: .whitespaces))
            CommandLineControl.shared.release(tab.id, dialogsToPerson: false)
            if request.session.openedTabIDs.remove(tab.id) != nil {
                // Its own: closed without asking the page or offering Undo
                owner.tabManager.closeTab(tab)
            } else {
                // The person's: as ⌘W does, so Edit › Undo Close Tab brings it back
                owner.tabManager.closeTabUndoably(tab)
            }
            if request.session.currentTabID == tab.id { request.session.currentTabID = nil }
        }
        return Answer(closed, text: closed.map { "✓ Closed \($0)" }.joined(separator: "\n"), untrusted: true)
    }

    private func sessionInfo(_ request: Request) -> Answer {
        let tabs = BrowserWindowSession.allTabs
        let current = request.session.currentTabID.flatMap { id in tabs.first { $0.id == id } }
        let opened = tabs.filter { request.session.openedTabIDs.contains($0.id) }
        var lines = ["Session \(request.session.name)"]
        lines.append(current.map { "Current tab: " + line(for: $0).trimmingCharacters(in: .whitespaces) } ?? "No current tab")
        if !opened.isEmpty {
            lines.append("Opened:")
            lines += opened.map { line(for: $0, marker: "  ") }
        }
        return Answer([
            "session": request.session.name,
            "currentTab": current.map { tabData($0) } as Any,
            "opened": opened.map { tabData($0) },
        ], text: lines.joined(separator: "\n"), untrusted: true)
    }

    // MARK: - History

    private func searchHistory(_ request: Request) async -> Answer {
        let query = request.string("query") ?? ""
        let days = max(request.double("days") ?? 7, 0.01)
        let limit = min(max(request.int("limit") ?? 50, 1), 1000)
        let spaceID = request.string("space").flatMap { try? space(named: $0).id }
        let history = spaceID.map { SpaceManager.shared.history(forSpace: $0) } ?? HistoryManager.shared
        let entries = await history.entries(matching: query, visitedFrom: Date().addingTimeInterval(-days * 86_400),
                                            before: Date().addingTimeInterval(60), limit: limit)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let lines = entries.map { entry in
            "\(formatter.string(from: entry.visitedAt))  \(Self.clip(entry.title.isEmpty ? "Untitled" : entry.title, 60))  \(Self.clip(entry.url, 120))"
        }
        let data = entries.map { entry in
            ["title": entry.title, "url": entry.url, "visitedAt": ISO8601DateFormatter().string(from: entry.visitedAt),
             "visits": entry.visitCount] as [String: Any]
        }
        let empty = query.isEmpty ? "No pages visited in that time." : "No pages matching “\(query)” in that time."
        return Answer(data, text: lines.isEmpty ? empty : lines.joined(separator: "\n"), untrusted: true)
    }
}
