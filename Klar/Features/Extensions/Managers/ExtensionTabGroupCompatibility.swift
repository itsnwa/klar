import Combine
import Foundation
import WebKit

/// Chrome's tab groups, as Klar's groups of regular tabs (`OpenTabGroup`):
/// tabGroups, tabs.group and tabs.ungroup, and each tab's groupId. A Klar
/// group is in every window, as its tabs are: the script reports it in the
/// window in front. Saved tabs, pinned sites and private tabs can't be in
/// one. Group IDs are numbers for this launch; colors are only remembered
/// for it, as Klar's groups have none, and whether one is collapsed is the
/// window in front's.
///
/// WebKit's tab and window IDs are only known to the script, which names a
/// tab by its window's frame and its index there, as
/// `ExtensionBrowserBridge.window(matching:for:)` reads them.
@MainActor
final class ExtensionTabGroupCompatibility {
    nonisolated static let colors = ["grey", "blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"]

    /// An event and its listeners' arguments, for every extension listening
    var sendEvent: ((String, [Any]) -> Void)?

    private var numbers: [UUID: Int] = [:]
    private var groupIDs: [Int: UUID] = [:]
    private var nextNumber = 1
    private var colors: [UUID: String] = [:]
    /// The groups as last reported to listeners, by number
    private var reported: [Int: [String: AnyHashable]] = [:]
    private var observation: AnyCancellable?

    private var store: OpenTabStore { .shared }

    func receive(_ method: String, options: [String: Any], context: WKWebExtensionContext,
                 bridge: ExtensionBrowserBridge) throws -> Any? {
        switch method {
        case "groupIDs":
            // Each window's tabs' groups, by index
            let windows = options["windows"] as? [[String: Any]] ?? []
            return windows.map { target -> [Int] in
                guard let window = bridge.window(matching: target, for: context),
                      let tabManager = window.session?.tabManager else { return [] }
                let groups = store.groups(ofPages: tabManager.tabs)
                return window.openTabIDs.map { id in groups[id].map { number(for: $0.id) } ?? -1 }
            }
        case "group":
            let pages = try resolveTabs(options, context: context, bridge: bridge)
            let tabManager = pages.session.tabManager
            guard pages.tabs.allSatisfy({ store.canGroup($0, in: tabManager) }) else {
                throw Self.error("Only regular tabs can be in a group: not saved tabs, pinned sites or private tabs.")
            }
            guard Set(pages.tabs.map(\.spaceID)).count <= 1 else {
                throw Self.error("The tabs must be in one space.")
            }
            let moving = Set(pages.tabs.map(\.id))
            if let number = options["groupId"] as? Int {
                let group = try existingGroup(numbered: number)
                let members = pages.session.sidebarManager.pages(inRegularGroup: group.id)
                guard members.allSatisfy({ $0.spaceID == pages.tabs[0].spaceID }) else {
                    throw Self.error("The tabs must be in the group's space.")
                }
                // At the group's end, as in Chrome
                let memberIDs = Set(members.map(\.id))
                let after = tabManager.tabs.lastIndex { memberIDs.contains($0.id) }.flatMap { last in
                    tabManager.tabs[(last + 1)...].first { !moving.contains($0.id) }?.id
                }
                store.movePages(pages.tabs.map(\.id), before: after, into: group, in: tabManager)
                return number
            }
            let group = OpenTabGroup(id: UUID(), title: OpenTabGroup.defaultTitle, icon: "")
            store.movePages(pages.tabs.map(\.id), before: pages.tabs[0].id, into: group, in: tabManager)
            pages.session.sidebarManager.expandedFolders.insert(group.id)
            return number(for: group.id)
        case "ungroup":
            let pages = try resolveTabs(options, context: context, bridge: bridge)
            for tab in pages.tabs where store.group(ofPage: tab) != nil {
                pages.session.sidebarManager.removeFromGroup(tab.id)
            }
            return nil
        case "get":
            return info(try existingGroup(numbered: options["groupId"] as? Int))
        case "query":
            return store.groups.map { info($0) }.filter { group in
                (options["collapsed"] as? Bool).map { group["collapsed"] as? Bool == $0 } ?? true
                    && (options["color"] as? String).map { group["color"] as? String == $0 } ?? true
                    && (options["title"] as? String).map { pattern in
                        NSPredicate(format: "SELF LIKE %@", pattern).evaluate(with: group["title"] as? String ?? "")
                    } ?? true
            }
        case "update":
            let group = try existingGroup(numbered: options["groupId"] as? Int)
            if let color = options["color"] as? String {
                guard Self.colors.contains(color) else { throw Self.error("That isn't a tab group color.") }
                colors[group.id] = color
            }
            if let title = options["title"] as? String {
                // Klar's groups always have a name: an empty one keeps it
                BrowserWindowSession.current.sidebarManager.renameRegularGroup(group.id, to: title)
            }
            if let collapsed = options["collapsed"] as? Bool {
                let sidebar = BrowserWindowSession.current.sidebarManager
                if collapsed {
                    sidebar.expandedFolders.remove(group.id)
                } else {
                    sidebar.expandedFolders.insert(group.id)
                }
            }
            report()
            return info(store.group(withID: group.id) ?? group)
        case "move":
            let group = try existingGroup(numbered: options["groupId"] as? Int)
            let target = options["window"] as? [String: Any]
            let window = try target.map { target in
                guard let found = bridge.window(matching: target, for: context) else {
                    throw Self.error("Klar couldn't identify that window.")
                }
                return found
            }
            let session = window?.session ?? BrowserWindowSession.current
            guard let index = options["index"] as? Int else { throw Self.error("tabGroups.move needs an index.") }
            let members = Set(session.sidebarManager.pages(inRegularGroup: group.id).map(\.id))
            let ids = (window?.openTabIDs ?? session.tabManager.tabs.filter { !$0.isPrivate }.map(\.id))
                .filter { !members.contains($0) }
            let before = index >= 0 && index < ids.count ? ids[index] : nil
            session.sidebarManager.moveRegularGroup(group.id, before: before)
            return info(store.group(withID: group.id) ?? group)
        default:
            throw Self.error("Klar doesn't support tabGroups.\(method).")
        }
    }

    // MARK: - Events

    /// Once an extension listens: groups made, changed and gone, as the open
    /// tabs change
    func startObserving() {
        guard observation == nil else { return }
        reported = snapshot()
        observation = store.didChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.report() }
    }

    private func report() {
        guard observation != nil else { return }
        let current = snapshot()
        let previous = reported
        reported = current
        for (number, group) in previous where current[number] == nil {
            sendEvent?("onRemoved", [group])
        }
        for (number, group) in current.sorted(by: { $0.key < $1.key }) {
            if let before = previous[number] {
                if before != group { sendEvent?("onUpdated", [group]) }
            } else {
                sendEvent?("onCreated", [group])
            }
        }
    }

    private func snapshot() -> [Int: [String: AnyHashable]] {
        Dictionary(store.groups.map { (number(for: $0.id), info($0)) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Helpers

    private func number(for id: UUID) -> Int {
        if let number = numbers[id] { return number }
        let number = nextNumber
        nextNumber += 1
        numbers[id] = number
        groupIDs[number] = id
        return number
    }

    private func existingGroup(numbered number: Int?) throws -> OpenTabGroup {
        guard let number, let id = groupIDs[number], let group = store.group(withID: id) else {
            throw Self.error("No group with id: \(number.map(String.init) ?? "none").")
        }
        return group
    }

    /// Chrome's TabGroup, but for its window, which the script adds
    private func info(_ group: OpenTabGroup) -> [String: AnyHashable] {
        let collapsed = !BrowserWindowSession.current.sidebarManager.expandedFolders.contains(group.id)
        return ["id": number(for: group.id), "title": group.title, "color": colors[group.id] ?? "grey",
                "collapsed": collapsed, "shared": false]
    }

    /// The tabs a request names, all in one window: `tabs`, each its
    /// window's frame and its index there
    private func resolveTabs(_ options: [String: Any], context: WKWebExtensionContext,
                       bridge: ExtensionBrowserBridge) throws -> (session: BrowserWindowSession, tabs: [BrowserTab]) {
        let targets = options["tabs"] as? [[String: Any]] ?? []
        guard !targets.isEmpty else { throw Self.error("Name at least one tab.") }
        var session: BrowserWindowSession?
        var tabs: [BrowserTab] = []
        for target in targets {
            guard let window = bridge.window(matching: target, for: context), let owner = window.session,
                  let index = target["index"] as? Int, window.openTabIDs.indices.contains(index),
                  let tab = owner.tabManager.tabs.first(where: { $0.id == window.openTabIDs[index] }) else {
                throw Self.error("That tab has closed.")
            }
            guard session == nil || session === owner else { throw Self.error("The tabs must be in one window.") }
            session = owner
            if !tabs.contains(where: { $0 === tab }) { tabs.append(tab) }
        }
        return (session!, tabs)
    }

    private static func error(_ message: String) -> ExtensionManager.DelegateError {
        .unavailable(message)
    }
}
