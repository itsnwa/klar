import Combine
import Foundation

/// Chrome's bookmarks, as Klar's saved tabs: the tree's root holds a
/// Pinned Sites folder (the pinned sites, in their order) and a folder per
/// space (its saved tabs and groups, at their top level in the sidebar's
/// order), groups are folders and saved tabs are bookmarks. The pinned sites'
/// and spaces' folders can't be changed here, as Chrome's root folders
/// can't. Changes go through the window in front's `SidebarManager`, so
/// every window and iCloud follow; removing a saved tab leaves its open pages
/// open as regular tabs.
@MainActor
final class ExtensionBookmarkCompatibility {
    nonisolated static let rootID = "0"
    nonisolated static let pinnedID = "pinned"

    /// An event and its listeners' arguments, for every extension listening
    var sendEvent: ((String, [Any]) -> Void)?

    private enum Container: Equatable {
        case root, pinned, space(UUID), folder(UUID)
    }

    /// Where each item is and what it shows, as last reported to listeners
    private struct Entry: Equatable {
        let parentID: String
        let index: Int
        let title: String
        let url: String?
    }

    private var reported: [String: Entry] = [:]
    private var observation: AnyCancellable?

    private var sidebar: SidebarManager { BrowserWindowSession.current.sidebarManager }
    private var structure: SidebarStructure { SidebarStore.shared.structure }

    func receive(_ method: String, options: [String: Any]) throws -> Any? {
        let structure = self.structure
        switch method {
        case "get":
            let ids = options["ids"] as? [String] ?? []
            return try ids.map { id in
                guard let found = self.node(id, in: structure, recursive: false) else { throw Self.notFound }
                return found
            }
        case "getChildren":
            guard let parent = self.container(options["id"] as? String, in: structure) else { throw Self.notFound }
            return children(of: parent, in: structure).compactMap { self.node($0, in: structure, recursive: false) }
        case "getSubTree":
            guard let id = options["id"] as? String, let tree = self.node(id, in: structure, recursive: true) else {
                throw Self.notFound
            }
            return [tree]
        case "getTree":
            return [node(Self.rootID, in: structure, recursive: true) ?? [:]]
        case "getRecent":
            let count = max(options["numberOfItems"] as? Int ?? 0, 0)
            return structure.tabs.values.sorted { $0.createdAt > $1.createdAt }.prefix(count)
                .compactMap { self.node($0.id.uuidString, in: structure, recursive: false) }
        case "search":
            return search(options, in: structure)
        case "create":
            return try create(options)
        case "update":
            return try update(options)
        case "move":
            return try move(options)
        case "remove", "removeTree":
            try remove(options["id"] as? String, recursive: method == "removeTree")
            return nil
        default:
            throw Self.error("Klar doesn't support bookmarks.\(method).")
        }
    }

    // MARK: - Reading

    /// What an ID names: the root, the pinned sites, a space or a group
    private func container(_ id: String?, in structure: SidebarStructure) -> Container? {
        guard let id else { return nil }
        if id == Self.rootID { return .root }
        if id == Self.pinnedID { return .pinned }
        guard let uuid = UUID(uuidString: id) else { return nil }
        if structure.collections[uuid] != nil { return .space(uuid) }
        if structure.folders[uuid] != nil { return .folder(uuid) }
        return nil
    }

    private func children(of container: Container, in structure: SidebarStructure) -> [String] {
        switch container {
        case .root:
            return [Self.pinnedID] + structure.orderedCollections.map(\.id.uuidString)
        case .pinned:
            return structure.pinnedItems.filter { structure.tabs[$0] != nil }.map(\.uuidString)
        case .space(let id):
            return structure.getCollectionItems(for: id).map { $0.id.uuidString }
        case .folder(let id):
            return (structure.folders[id]?.childrenIds ?? [])
                .filter { structure.tabs[$0] != nil || structure.folders[$0] != nil }
                .map(\.uuidString)
        }
    }

    /// The container a saved tab or group is in
    private func parent(of id: UUID, in structure: SidebarStructure) -> Container? {
        let parentID = structure.tabs[id]?.parentID ?? structure.folders[id]?.parentID
        if let parentID, structure.folders[parentID] != nil { return .folder(parentID) }
        if structure.pinnedItems.contains(id) { return .pinned }
        guard let spaceID = structure.tabs[id]?.collectionID ?? structure.folders[id]?.collectionID,
              structure.collections[spaceID] != nil else { return nil }
        return .space(spaceID)
    }

    private func containerID(_ container: Container) -> String {
        switch container {
        case .root: Self.rootID
        case .pinned: Self.pinnedID
        case .space(let id), .folder(let id): id.uuidString
        }
    }

    /// Chrome's BookmarkTreeNode, with its children's when `recursive`
    private func node(_ id: String, in structure: SidebarStructure, recursive: Bool,
                      parentID: String? = nil, index: Int? = nil) -> [String: Any]? {
        var node: [String: Any] = ["id": id, "syncing": false]
        let kind = self.container(id, in: structure)
        if kind == .root {
            node["title"] = ""
        } else if let uuid = UUID(uuidString: id), let tab = structure.tabs[uuid] {
            node["title"] = Self.title(of: tab)
            node["url"] = tab.url
            node["dateAdded"] = tab.createdAt.timeIntervalSince1970 * 1000
            node["dateLastUsed"] = tab.lastActiveAt.timeIntervalSince1970 * 1000
        } else {
            switch kind {
            case .pinned?:
                node["title"] = "Pinned Sites"
                node["folderType"] = "bookmarks-bar"
            case .space(let uuid)?:
                let space = structure.collections[uuid]
                node["title"] = space?.displayTitle ?? ""
                node["dateAdded"] = (space?.createdAt.timeIntervalSince1970 ?? 0) * 1000
            case .folder(let uuid)?:
                let folder = structure.folders[uuid]
                node["title"] = folder?.displayTitle ?? ""
                node["dateAdded"] = (folder?.createdAt.timeIntervalSince1970 ?? 0) * 1000
            default:
                return nil
            }
        }
        // Where it is
        if kind != .root {
            if let parentID, let index {
                node["parentId"] = parentID
                node["index"] = index
            } else if let place = location(of: id, in: structure) {
                node["parentId"] = containerID(place.parent)
                node["index"] = place.index
            }
        }
        if recursive, let kind {
            let parentID = containerID(kind)
            node["children"] = children(of: kind, in: structure).enumerated().compactMap { index, child in
                self.node(child, in: structure, recursive: true, parentID: parentID, index: index)
            }
        }
        return node
    }

    private func location(of id: String, in structure: SidebarStructure) -> (parent: Container, index: Int)? {
        let parent: Container
        if id == Self.pinnedID || UUID(uuidString: id).map({ structure.collections[$0] != nil }) == true {
            parent = .root
        } else if let uuid = UUID(uuidString: id), let found = self.parent(of: uuid, in: structure) {
            parent = found
        } else {
            return nil
        }
        guard let index = children(of: parent, in: structure).firstIndex(of: id) else { return nil }
        return (parent, index)
    }

    /// A saved tab's name as it was saved, not its page's title now
    private static func title(of tab: SidebarTab) -> String {
        tab.customTitle ?? tab.originalTitle ?? tab.title
    }

    private func search(_ options: [String: Any], in structure: SidebarStructure) -> [[String: Any]] {
        let words = (options["query"] as? String ?? "").lowercased().split(whereSeparator: \.isWhitespace)
        let url = options["url"] as? String
        let title = options["title"] as? String
        func matches(_ itemTitle: String, _ itemURL: String?) -> Bool {
            let text = (itemTitle + " " + (itemURL ?? "")).lowercased()
            return words.allSatisfy { text.contains($0) }
                && (url == nil || url == itemURL)
                && (title == nil || title == itemTitle)
        }
        let tabs = structure.tabs.values.filter { matches(Self.title(of: $0), $0.url) }.map(\.id)
        let folders = url == nil ? structure.folders.values.filter { matches($0.displayTitle, nil) }.map(\.id) : []
        return (folders + tabs).compactMap { self.node($0.uuidString, in: structure, recursive: false) }
    }

    // MARK: - Changing

    private func create(_ options: [String: Any]) throws -> Any? {
        var structure = self.structure
        let parent = try (options["parentId"] as? String).map { id in
            guard let found = self.container(id, in: structure) else { throw Self.notFound }
            return found
        } ?? .space(sidebar.collectionIDForNewItem(in: nil))
        let title = options["title"] as? String ?? ""
        let index = options["index"] as? Int
        let item: any SidebarItem
        if let address = options["url"] as? String {
            let url = try Self.webAddress(address)
            // Saved tabs are tabs: a page open here is saved itself, as Save
            // Tab does, rather than beside a copy of it
            if parent != .root, let page = openPage(at: url) {
                return try save(page, into: parent, at: index, title: title)
            }
            item = SidebarTab(title: title.isEmpty ? (URL(string: url)?.host() ?? url) : title, url: url,
                              customTitle: title.isEmpty ? nil : title, isUnloaded: true)
        } else {
            switch parent {
            case .pinned:
                throw Self.error("Pinned sites can't hold folders.")
            case .folder(let id):
                guard case .success = SidebarValidation.validateFolderOperation(.create(parentID: id), in: structure) else {
                    throw Self.error("Groups can't go that deep.")
                }
            case .root, .space:
                break
            }
            item = SidebarFolder(title: title, icon: SidebarConfiguration.defaultFolderIcon)
        }
        return try insert(item, into: parent, at: index, in: &structure)
    }

    /// A regular tab of the window in front at this address, not private
    /// and not saved yet: the one on screen first
    private func openPage(at address: String) -> BrowserTab? {
        let session = BrowserWindowSession.current
        let tabManager = session.tabManager
        let key = SavedTabCleanup.comparableKey(for: address)
        let candidates = tabManager.tabs.filter { page in
            !page.isPrivate && !page.isEmpty && !tabManager.isEmptyPane(page)
                && session.sidebarManager.browserToSidebarTabMapping[page.id] == nil
                && (page.url == address || key != nil && SavedTabCleanup.comparableKey(for: page.url) == key)
        }
        return candidates.first { $0.id == tabManager.activeTabId } ?? candidates.first
    }

    private func save(_ page: BrowserTab, into container: Container, at index: Int?, title: String) throws -> Any? {
        let sidebar = BrowserWindowSession.current.sidebarManager
        let before = Set(structure.tabs.keys)
        let oldSpaceID = page.spaceID
        switch container {
        case .root:
            throw Self.error("Can't modify the root bookmark folders.")
        case .pinned:
            sidebar.pin(itemID: page.id, at: index)
        case .space(let spaceID):
            sidebar.saveTab(page, to: nil, collectionID: spaceID)
        case .folder(let folderID):
            sidebar.saveTab(page, to: folderID, collectionID: structure.folders[folderID]?.collectionID)
        }
        guard let id = Set(structure.tabs.keys).subtracting(before).first else {
            throw Self.error("Klar couldn't save that tab.")
        }
        // Where the extension asked for it (saving puts it at the end)
        switch container {
        case .space(let spaceID) where index != nil:
            sidebar.moveItemToPosition(id, containerID: nil,
                                       index: Self.rootIndex(forSpaceIndex: index, in: spaceID, structure: structure),
                                       collectionID: spaceID)
        case .folder(let folderID) where index != nil:
            let count = structure.folders[folderID]?.childrenIds.count ?? 0
            sidebar.moveItemToPosition(id, containerID: folderID, index: Self.clamp(index, count))
        default:
            break
        }
        if !title.isEmpty, title != page.title {
            sidebar.updateCustomTitle(for: id, title: title)
        }
        // Into another space's profile its page opens anew (pinning sees to its own)
        if container != .pinned, structure.collectionID(ofItem: id) != oldSpaceID {
            SpaceManager.shared.reopenSavedItemIfProfileChanged(id, from: oldSpaceID)
        }
        return node(id.uuidString, in: structure, recursive: false)
    }

    private func insert(_ item: any SidebarItem, into container: Container, at index: Int?,
                        in structure: inout SidebarStructure) throws -> Any? {
        var item = item
        switch container {
        case .root:
            throw Self.error("Can't modify the root bookmark folders.")
        case .pinned:
            guard var tab = item as? SidebarTab else { throw Self.error("Pinned sites can't hold folders.") }
            tab.collectionID = nil
            structure.tabs[tab.id] = tab
            structure.pinnedItems.insert(tab.id, at: Self.clamp(index, structure.pinnedItems.count))
            for (order, id) in structure.pinnedItems.enumerated() { structure.tabs[id]?.order = order }
        case .space(let spaceID):
            item.parentID = nil
            store(item, collectionID: spaceID, in: &structure)
            let rootIndex = Self.rootIndex(forSpaceIndex: index, in: spaceID, structure: structure)
            structure.rootItems.insert(item.id, at: rootIndex)
        case .folder(let folderID):
            item.parentID = folderID
            store(item, collectionID: structure.folders[folderID]?.collectionID, in: &structure)
            var children = structure.folders[folderID]?.childrenIds ?? []
            children.insert(item.id, at: Self.clamp(index, children.count))
            structure.folders[folderID]?.childrenIds = children
            structure.reorderItems(children, in: folderID)
        }
        structure.lastUpdated = Date()
        let sidebar = self.sidebar
        sidebar.sidebarStructure = structure
        sidebar.saveSidebarStructure()
        return node(item.id.uuidString, in: structure, recursive: false)
    }

    private func store(_ item: any SidebarItem, collectionID: UUID?, in structure: inout SidebarStructure) {
        if var tab = item as? SidebarTab {
            tab.collectionID = collectionID
            structure.tabs[tab.id] = tab
        } else if var folder = item as? SidebarFolder {
            folder.collectionID = collectionID
            structure.folders[folder.id] = folder
        }
    }

    private func update(_ options: [String: Any]) throws -> Any? {
        let id = try item(options["id"] as? String)
        let sidebar = self.sidebar
        if let address = options["url"] as? String {
            guard structure.tabs[id] != nil else { throw Self.error("Folders don't have a URL.") }
            sidebar.updateTabURL(for: id, newURL: try Self.webAddress(address))
        }
        if let title = options["title"] as? String {
            sidebar.updateCustomTitle(for: id, title: title)
        }
        return node(id.uuidString, in: structure, recursive: false)
    }

    private func move(_ options: [String: Any]) throws -> Any? {
        let id = try item(options["id"] as? String)
        let structure = self.structure
        guard let current = parent(of: id, in: structure) else { throw Self.notFound }
        let destination = try (options["parentId"] as? String).map { parentID in
            guard let found = self.container(parentID, in: structure) else { throw Self.notFound }
            return found
        } ?? current
        let index = options["index"] as? Int
        let sidebar = self.sidebar
        let oldSpaceID = structure.collectionID(ofItem: id)
        switch destination {
        case .root:
            throw Self.error("Can't modify the root bookmark folders.")
        case .pinned:
            guard structure.tabs[id] != nil else { throw Self.error("Pinned sites can't hold folders.") }
            // Pinned sites take the index of where it ends up
            var target = index
            if current == .pinned, let index, let from = structure.pinnedItems.firstIndex(of: id), from < index {
                target = index - 1
            }
            sidebar.pin(itemID: id, at: target)
            return node(id.uuidString, in: self.structure, recursive: false)
        case .space(let spaceID):
            sidebar.moveItemToPosition(id, containerID: nil,
                                       index: Self.rootIndex(forSpaceIndex: index, in: spaceID, structure: structure),
                                       collectionID: spaceID)
        case .folder(let folderID):
            if structure.folders[id] != nil {
                guard folderID != id, sidebar.folderManager.canDropFolder(id, into: folderID) else {
                    throw Self.error("Groups can't go that deep.")
                }
            }
            let count = structure.folders[folderID]?.childrenIds.count ?? 0
            sidebar.moveItemToPosition(id, containerID: folderID, index: Self.clamp(index, count))
        }
        SpaceManager.shared.reopenSavedItemIfProfileChanged(id, from: oldSpaceID)
        return node(id.uuidString, in: self.structure, recursive: false)
    }

    private func remove(_ id: String?, recursive: Bool) throws {
        let id = try item(id)
        let sidebar = self.sidebar
        if structure.tabs[id] != nil {
            sidebar.removeTabs(withIDs: [id])
            return
        }
        let hasChildren = !children(of: .folder(id), in: structure).isEmpty
        guard recursive || !hasChildren else { throw Self.error("Can't remove non-empty folder (use recursive to force).") }
        sidebar.deleteFolder(id, includingContents: recursive)
    }

    /// A saved tab or group's ID; the root folders are refused
    private func item(_ id: String?) throws -> UUID {
        guard let id, id != Self.rootID, id != Self.pinnedID, let uuid = UUID(uuidString: id) else {
            throw id == Self.rootID || id == Self.pinnedID ? Self.error("Can't modify the root bookmark folders.") : Self.notFound
        }
        let structure = self.structure
        if structure.collections[uuid] != nil { throw Self.error("Can't modify the root bookmark folders.") }
        guard structure.tabs[uuid] != nil || structure.folders[uuid] != nil else { throw Self.notFound }
        return uuid
    }

    /// A space's `index`th item's place in `rootItems` (its end with nil or
    /// past its last), where a space's top level is its subsequence
    private static func rootIndex(forSpaceIndex index: Int?, in spaceID: UUID, structure: SidebarStructure) -> Int {
        let items = structure.getCollectionItems(for: spaceID).map(\.id)
        if let index, index >= 0, index < items.count, let rootIndex = structure.rootItems.firstIndex(of: items[index]) {
            return rootIndex
        }
        guard let last = items.last, let rootIndex = structure.rootItems.firstIndex(of: last) else {
            return structure.rootItems.count
        }
        return rootIndex + 1
    }

    private static func clamp(_ index: Int?, _ count: Int) -> Int {
        guard let index, index >= 0 else { return count }
        return min(index, count)
    }

    private static func webAddress(_ address: String) throws -> String {
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { throw error("Klar saves HTTP and HTTPS addresses.") }
        return url.absoluteString
    }

    // MARK: - Events

    /// Once an extension listens: bookmarks made, changed, moved and removed,
    /// as the saved tabs change (a moment after, together)
    func startObserving() {
        guard observation == nil else { return }
        reported = snapshot(of: structure)
        observation = SidebarStore.shared.$structure
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] structure in self?.report(structure) }
    }

    private func snapshot(of structure: SidebarStructure) -> [String: Entry] {
        var entries: [String: Entry] = [:]
        func visit(_ container: Container) {
            let parentID = containerID(container)
            for (index, id) in children(of: container, in: structure).enumerated() {
                guard let info = self.node(id, in: structure, recursive: false, parentID: parentID, index: index) else { continue }
                entries[id] = Entry(parentID: parentID, index: index, title: info["title"] as? String ?? "",
                                    url: info["url"] as? String)
                if let child = self.container(id, in: structure) { visit(child) }
            }
        }
        visit(.root)
        return entries
    }

    private func report(_ structure: SidebarStructure) {
        let current = snapshot(of: structure)
        let previous = reported
        reported = current
        guard current != previous else { return }
        for (id, entry) in previous where current[id] == nil {
            var node: [String: Any] = ["id": id, "parentId": entry.parentID, "index": entry.index, "title": entry.title]
            node["url"] = entry.url
            sendEvent?("onRemoved", [id, ["parentId": entry.parentID, "index": entry.index, "node": node]])
        }
        // Created ones in their order, so each one's index is right as it arrives
        for (id, entry) in current.filter({ previous[$0.key] == nil }).sorted(by: { $0.value.index < $1.value.index }) {
            if let info = self.node(id, in: structure, recursive: false, parentID: entry.parentID, index: entry.index) {
                sendEvent?("onCreated", [id, info])
            }
        }
        for id in movedIDs(previous: previous, current: current) {
            guard let old = previous[id], let new = current[id] else { continue }
            sendEvent?("onMoved", [id, ["parentId": new.parentID, "index": new.index,
                                        "oldParentId": old.parentID, "oldIndex": old.index]])
        }
        for (id, entry) in current {
            guard let old = previous[id], old.title != entry.title || old.url != entry.url else { continue }
            var info: [String: Any] = ["title": entry.title]
            info["url"] = entry.url
            sendEvent?("onChanged", [id, info])
        }
    }

    /// Items that changed folders, and within a folder those moved among the
    /// ones that stayed: not those only shifted by another coming or going
    /// (the ones outside the longest run still in their earlier order).
    private func movedIDs(previous: [String: Entry], current: [String: Entry]) -> [String] {
        var moved: [String] = []
        var stayed: [String: [(id: String, old: Int, new: Int)]] = [:]
        for (id, entry) in current {
            guard let old = previous[id] else { continue }
            if old.parentID != entry.parentID {
                moved.append(id)
            } else {
                stayed[entry.parentID, default: []].append((id, old.index, entry.index))
            }
        }
        for items in stayed.values {
            let ordered = items.sorted { $0.new < $1.new }
            let kept = Self.longestIncreasingRun(ordered.map(\.old))
            moved += ordered.enumerated().filter { !kept.contains($0.offset) }.map(\.element.id)
        }
        return moved
    }

    /// The positions of a longest increasing subsequence of `values`
    private static func longestIncreasingRun(_ values: [Int]) -> Set<Int> {
        var tails: [Int] = []            // positions ending each length's best run
        var previous = Array(repeating: -1, count: values.count)
        for (position, value) in values.enumerated() {
            var low = 0, high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if values[tails[middle]] < value { low = middle + 1 } else { high = middle }
            }
            if low > 0 { previous[position] = tails[low - 1] }
            if low == tails.count { tails.append(position) } else { tails[low] = position }
        }
        var run: Set<Int> = []
        var position = tails.last ?? -1
        while position >= 0 {
            run.insert(position)
            position = previous[position]
        }
        return run
    }

    private static let notFound = error("Can't find bookmark for id.")

    private static func error(_ message: String) -> ExtensionManager.DelegateError {
        .unavailable(message)
    }
}
