import AppKit

/// ⌘K's sections, in the order they're listed.
enum PaletteActionSection: Equatable {
    /// The page on screen, titled with its title
    case page
    case areas
    case spaces
    case app

    /// The section's title; the page's is the page's own (`PaletteActions.pageTitle`)
    var title: String {
        switch self {
        case .page: return "Page"
        case .app: return "App"
        case .areas: return "Areas"
        case .spaces: return "Spaces"
        }
    }
}

/// A row of ⌘K's list: what can be done with the page on screen, the app,
/// the sidebar's areas, and the spaces to switch to.
enum PaletteAction: Equatable, Identifiable {
    // The page
    case reload
    case goBack(isEnabled: Bool)
    case goForward(isEnabled: Bool)
    /// Find on the page, as ⌘F
    case find(isEnabled: Bool)
    case zoomIn
    case zoomOut
    /// `zoom`: the page's zoom now, 1 at actual size
    case actualSize(zoom: CGFloat)
    /// A new pane beside the page, as ⌘D
    case splitView(isEnabled: Bool)
    case removeFromSplitView
    case saveOrMove(isAlreadySaved: Bool, currentParentTitle: String?, isEnabled: Bool)
    /// Into the pinned sites, or out of them
    case pin(isPinned: Bool)
    case saveToReadingList(isAlreadySaved: Bool, isEnabled: Bool)
    case copyLink(cleanedURL: String, isEnabled: Bool)
    /// The page again in a new tab beside it
    case duplicate
    /// Into private browsing or out of it. A saved tab stays, and its page
    /// opens in a new private tab.
    case privateBrowsing(isPrivate: Bool, isSaved: Bool, isEnabled: Bool)
    /// For a page with sound or video
    case mute(isMuted: Bool)
    /// The gear's popover in the URL bar
    case siteSettings
    /// Questions about the page the AI answers from the web (`ExplorePage`).
    /// `reason`: why it can't, when it can't.
    case explore(reason: String?, isEnabled: Bool)
    case closeTab

    // The app
    case newWindow
    case newPrivateTab
    /// `isEnabled`: while private tabs are open and unlocked
    case lockPrivateTabs(isEnabled: Bool)
    case about
    case whatsNew
    case checkForUpdates(isEnabled: Bool)
    case restartToUpdate(AppUpdater.Update)
    /// Switches to `mode`: the other of light and dark, or back to the system's
    case appearance(AppearanceMode)
    case sidebar(isVisible: Bool)
    case insetPages(isOn: Bool)
    case settings

    // Areas
    case overview
    case library(SidebarLibraryList)

    // Spaces
    /// `index`: its place in the space bar, for ⌃1–9
    case space(Space, index: Int, isCurrent: Bool)
    case newSpace
    /// Settings › Spaces, at the current space
    case spaceSettings

    var id: String {
        switch self {
        case .reload: return "reload"
        case .goBack: return "go-back"
        case .goForward: return "go-forward"
        case .find: return "find"
        case .zoomIn: return "zoom-in"
        case .zoomOut: return "zoom-out"
        case .actualSize: return "actual-size"
        case .splitView: return "split-view"
        case .removeFromSplitView: return "remove-from-split-view"
        case .saveOrMove: return "save-or-move"
        case .pin: return "pin"
        case .duplicate: return "duplicate"
        case .mute: return "mute"
        case .siteSettings: return "site-settings"
        case .closeTab: return "close-tab"
        case .newWindow: return "new-window"
        case .newPrivateTab: return "new-private-tab"
        case .lockPrivateTabs: return "lock-private-tabs"
        case .newSpace: return "new-space"
        case .spaceSettings: return "space-settings"
        case .saveToReadingList: return "save-to-reading-list"
        case .copyLink: return "copy-link"
        case .privateBrowsing: return "private-browsing"
        case .explore: return "explore"
        case .about: return "about"
        case .whatsNew: return "whats-new"
        case .checkForUpdates: return "check-for-updates"
        case .restartToUpdate: return "restart-to-update"
        case .appearance(let mode): return "appearance-\(mode.rawValue)"
        case .sidebar: return "sidebar"
        case .insetPages: return "inset-pages"
        case .settings: return "settings"
        case .overview: return "overview"
        case .library(let list): return "library-\(list.rawValue)"
        case .space(let space, _, _): return "space-\(space.id)"
        }
    }

    var section: PaletteActionSection {
        switch self {
        case .reload, .goBack, .goForward, .find, .zoomIn, .zoomOut, .actualSize, .splitView, .removeFromSplitView,
             .saveOrMove, .pin, .saveToReadingList, .copyLink, .duplicate, .privateBrowsing, .mute, .siteSettings,
             .explore, .closeTab:
            return .page
        case .newWindow, .newPrivateTab, .lockPrivateTabs, .about, .whatsNew, .checkForUpdates, .restartToUpdate,
             .appearance, .sidebar, .insetPages, .settings:
            return .app
        case .overview, .library:
            return .areas
        case .space, .newSpace, .spaceSettings:
            return .spaces
        }
    }

    var title: String {
        switch self {
        case .reload:
            return "Reload Page"
        case .goBack:
            return "Go Back"
        case .goForward:
            return "Go Forward"
        case .find:
            return "Find on Page..."
        case .zoomIn:
            return "Zoom In"
        case .zoomOut:
            return "Zoom Out"
        case .actualSize:
            return "Actual Size"
        case .splitView:
            return "Split View"
        case .removeFromSplitView:
            return "Remove from Split View"
        case .saveOrMove(let isAlreadySaved, _, _):
            return isAlreadySaved ? "Move Tab" : "Save Tab..."
        case .pin(let isPinned):
            return isPinned ? "Unpin Tab" : "Pin Tab"
        case .saveToReadingList(let isAlreadySaved, _):
            return isAlreadySaved ? "Remove from Reading List" : "Save to Reading List"
        case .copyLink:
            return "Copy Link"
        case .duplicate:
            return "Duplicate Tab"
        case .privateBrowsing(let isPrivate, let isSaved, _):
            if isPrivate { return "Turn Off Private Browsing" }
            return isSaved ? "Open in Private Tab" : "Turn On Private Browsing"
        case .mute(let isMuted):
            return isMuted ? "Unmute Tab" : "Mute Tab"
        case .siteSettings:
            return "Site Settings..."
        case .explore:
            return "Explore with AI..."
        case .closeTab:
            return "Close Tab"
        case .newWindow:
            return "New Window"
        case .newPrivateTab:
            return "New Private Tab..."
        case .lockPrivateTabs:
            return "Lock Private Tabs"
        case .about:
            return "About Klar"
        case .whatsNew:
            return "What’s New"
        case .checkForUpdates:
            return "Check for Updates"
        case .restartToUpdate:
            return "Restart to Update"
        case .appearance(let mode):
            switch mode {
            case .light: return "Light Appearance"
            case .dark: return "Dark Appearance"
            case .system: return "Use System Appearance"
            }
        case .sidebar(let isVisible):
            return isVisible ? "Hide Sidebar" : "Show Sidebar"
        case .insetPages(let isOn):
            return isOn ? "Remove Page Inset" : "Inset Web Pages"
        case .settings:
            return "Settings..."
        case .overview:
            return "Overview"
        case .library(let list):
            return list.title
        case .space(let space, _, _):
            return space.name
        case .newSpace:
            return "New Space"
        case .spaceSettings:
            return "Space Settings..."
        }
    }

    var subtitle: String? {
        switch self {
        case .splitView:
            return "Open another page beside this one"
        case .saveOrMove(let isAlreadySaved, let currentParentTitle, _):
            guard isAlreadySaved else { return nil }
            return currentParentTitle.map { "in \($0)" } ?? "in Saved"
        case .saveToReadingList(let isAlreadySaved, _):
            return isAlreadySaved ? "Already in Safari Reading List" : nil
        case .copyLink(let cleanedURL, _):
            return cleanedURL.isEmpty ? nil : cleanedURL
        case .privateBrowsing(let isPrivate, let isSaved, _):
            if isPrivate { return "Reloads the page in a regular tab" }
            return isSaved
                ? "Signed out, and kept out of history"
                : "Reloads the page in a private tab, signed out and kept out of history"
        case .actualSize(let zoom):
            return zoom == 1 ? nil : "Now \(Int((zoom * 100).rounded()))%"
        case .siteSettings:
            return "Permissions, trackers, connection and zoom"
        case .lockPrivateTabs(let isEnabled):
            return isEnabled ? nil : "No unlocked private tabs"
        case .explore(let reason, _):
            return reason ?? "Sites like this, discussions, other sources"
        case .restartToUpdate(let update):
            return update.name
        case .insetPages(let isOn):
            return isOn ? nil : "Leave a small frame around the page"
        case .space(_, _, let isCurrent):
            return isCurrent ? "Current space" : nil
        default:
            return nil
        }
    }

    /// An SF Symbol, a brand icon's name or an emoji; a space draws its own icon
    var systemIcon: String {
        switch self {
        case .reload:
            return "arrow.clockwise"
        case .goBack:
            return "arrow.left"
        case .goForward:
            return "arrow.right"
        case .find:
            return "magnifyingglass"
        case .zoomIn:
            return "plus.magnifyingglass"
        case .zoomOut:
            return "minus.magnifyingglass"
        case .actualSize:
            return "1.magnifyingglass"
        case .splitView:
            return "rectangle.split.2x1"
        case .removeFromSplitView:
            return "rectangle"
        case .saveOrMove(let isAlreadySaved, _, _):
            return isAlreadySaved ? "folder.fill" : "folder.badge.plus.fill"
        case .pin(let isPinned):
            return isPinned ? "pin.slash" : "pin"
        case .saveToReadingList(let isAlreadySaved, _):
            return isAlreadySaved ? "eyeglasses.slash" : "eyeglasses"
        case .copyLink:
            return "link"
        case .duplicate:
            return "plus.square.on.square"
        case .privateBrowsing(let isPrivate, _, _):
            return isPrivate ? "sunglasses" : "sunglasses.fill"
        case .mute(let isMuted):
            return isMuted ? "speaker.wave.2" : "speaker.slash"
        case .siteSettings:
            return "gear"
        case .explore:
            return "sparkles"
        case .closeTab:
            return "xmark"
        case .newWindow:
            return "macwindow.badge.plus"
        case .newPrivateTab:
            return "sunglasses.fill"
        case .lockPrivateTabs:
            return "lock"
        case .about:
            return "info.circle"
        case .whatsNew:
            return "gift"
        case .checkForUpdates:
            return "arrow.down.circle"
        case .restartToUpdate:
            return "arrow.clockwise.circle"
        case .appearance(let mode):
            switch mode {
            case .light: return "sun.max"
            case .dark: return "moon"
            case .system: return "circle.lefthalf.filled"
            }
        case .sidebar:
            return "sidebar.left"
        case .insetPages(let isOn):
            return isOn ? "rectangle" : "rectangle.inset.filled"
        case .settings:
            return "gearshape"
        case .overview:
            return "square.grid.2x2"
        case .library(let list):
            return list.symbol
        case .space:
            return "square.stack"
        case .newSpace:
            return "plus"
        case .spaceSettings:
            return "slider.horizontal.3"
        }
    }

    var isEnabled: Bool {
        switch self {
        case .goBack(let isEnabled), .goForward(let isEnabled), .find(let isEnabled), .splitView(let isEnabled),
             .checkForUpdates(let isEnabled), .lockPrivateTabs(let isEnabled):
            return isEnabled
        case .saveOrMove(_, _, let isEnabled): return isEnabled
        case .saveToReadingList(_, let isEnabled): return isEnabled
        case .copyLink(_, let isEnabled): return isEnabled
        case .privateBrowsing(_, _, let isEnabled): return isEnabled
        case .explore(_, let isEnabled): return isEnabled
        case .actualSize(let zoom): return zoom != 1
        default: return true
        }
    }

    /// User-visible keyboard shortcut hint as discrete key labels (e.g. ["⌘", "⇧", "C"]).
    /// Nil for actions without a global shortcut.
    var keyboardShortcut: [String]? {
        switch self {
        case .reload: return ["⌘", "R"]
        case .goBack: return ["⌘", "["]
        case .goForward: return ["⌘", "]"]
        case .find: return ["⌘", "F"]
        case .zoomIn: return ["⌘", "+"]
        case .zoomOut: return ["⌘", "-"]
        case .actualSize: return ["⌘", "0"]
        case .closeTab: return ["⌘", "W"]
        case .newWindow: return ["⌘", "N"]
        case .newPrivateTab: return ["⌘", "⇧", "T"]
        case .splitView: return ["⌘", "D"]
        case .copyLink: return ["⌘", "⇧", "C"]
        case .sidebar: return ["⌘", "S"]
        case .settings: return ["⌘", ","]
        case .overview: return ["⌘", "⇧", "O"]
        case .library(let list):
            switch list {
            case .downloads: return ["⌘", "⌥", "L"]
            case .readingList: return ["⌘", "⌃", "2"]
            case .history: return ["⌘", "Y"]
            case .explore: return nil
            }
        case .space(_, let index, _):
            return index < 9 ? ["⌃", "\(index + 1)"] : nil
        default: return nil
        }
    }

    /// Whether `filter` (lowercased) finds this row: its title, its
    /// subtitle, or its section's name ("spaces" lists the spaces)
    func matches(_ filter: String) -> Bool {
        if title.lowercased().contains(filter) { return true }
        if let subtitle, subtitle.lowercased().contains(filter) { return true }
        return section != .page && section.title.lowercased().hasPrefix(filter)
    }
}

/// ⌘K's rows, built as it opens and as what they show changes.
@MainActor
enum PaletteActions {
    /// The page section's title: the page's title, else its host. Nil when
    /// there's no page to act on (an empty tab, a locked private tab), and
    /// the section's left out.
    static func pageTitle(for activeTab: BrowserTab?) -> String? {
        guard let activeTab, hasUsablePage(activeTab) else { return nil }
        let title = activeTab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        return URL(string: activeTab.url)?.host() ?? activeTab.url
    }

    static func actions(for tabManager: TabManager) -> [PaletteAction] {
        pageActions(for: tabManager) + areaActions() + spaceActions(for: tabManager) + appActions(for: tabManager)
    }

    // MARK: - The page

    private static func hasUsablePage(_ tab: BrowserTab) -> Bool {
        // A locked private tab's page isn't to be copied, saved or moved
        !tab.isLocked && !tab.url.isEmpty && tab.url != "about:blank"
    }

    private static func pageActions(for tabManager: TabManager) -> [PaletteAction] {
        guard let activeTab = tabManager.activeTab, hasUsablePage(activeTab) else { return [] }
        let sidebarManager = tabManager.sidebarManager

        let savedInfo = savedTabInfo(for: activeTab, sidebarManager: sidebarManager)
        let saveOrMoveEnabled = sidebarManager != nil && sidebarManager?.isInitializing == false
        let cleanedURL = URLUtilities.removeTrackingParameters(from: activeTab.url).cleanURL

        let readingList = SafariReadingListManager.shared
        let isInReadingList = readingList.contains(url: activeTab.url)
        // Adding needs no Full Disk Access; removing only shows for pages in the list.
        let readingListEnabled = isInReadingList || SafariReadingListManager.canAdd(url: activeTab.url)

        let splitViews = tabManager.splitViews
        let paneCount = splitViews.split(containing: activeTab.id)?.root.tabIDs.count ?? 1
        let zoom = TabWebViewCoordinator.coordinator(for: activeTab.id)?.webView.pageZoom ?? 1
        let isPinned = sidebarManager?.isPinnedSite(browserTabID: activeTab.id) == true
        let media = MediaControlManager.shared.tabMediaStates[activeTab.id]

        // Going places, then seeing the page, laying it out, keeping it,
        // what it is (private, muted, its settings), asking about it, and closing it
        var actions: [PaletteAction] = [
            .reload,
            .goBack(isEnabled: activeTab.canGoBack),
            .goForward(isEnabled: activeTab.canGoForward),
            .find(isEnabled: activeTab.hasLoadedContent),
            .zoomIn,
            .zoomOut,
            .actualSize(zoom: zoom),
            .splitView(isEnabled: paneCount < SplitViewManager.maximumPanes)
        ]
        if splitViews.contains(activeTab.id) {
            actions.append(.removeFromSplitView)
        }
        // A pinned site is in no space or group to move it to
        if !isPinned {
            actions.append(.saveOrMove(
                isAlreadySaved: savedInfo.isSaved,
                currentParentTitle: savedInfo.parentTitle,
                isEnabled: saveOrMoveEnabled
            ))
        }
        if sidebarManager != nil {
            actions.append(.pin(isPinned: isPinned))
        }
        actions += [
            .saveToReadingList(isAlreadySaved: isInReadingList, isEnabled: readingListEnabled),
            .copyLink(cleanedURL: cleanedURL, isEnabled: true),
            .duplicate,
            .privateBrowsing(isPrivate: activeTab.isPrivate, isSaved: savedInfo.isSaved, isEnabled: true)
        ]
        if let media, media.hasActiveMedia {
            actions.append(.mute(isMuted: media.isMediaMuted))
        }
        actions += [
            .siteSettings,
            explore(for: activeTab),
            .closeTab
        ]
        return actions
    }

    /// Only for a web page, not a private tab's, and with an AI that can search the web
    private static func explore(for activeTab: BrowserTab) -> PaletteAction {
        if activeTab.isPrivate {
            return .explore(reason: "Not in private tabs", isEnabled: false)
        }
        if TOMLSettingsManager.shared.aiProvider == .ollama {
            return .explore(reason: "Needs Claude or Codex in Settings › AI, to search the web", isEnabled: false)
        }
        return .explore(reason: nil, isEnabled: ExplorePage.canAsk(about: activeTab))
    }

    private struct SavedInfo {
        let isSaved: Bool
        let parentTitle: String?
    }

    private static func savedTabInfo(for activeTab: BrowserTab, sidebarManager: SidebarManager?) -> SavedInfo {
        guard let sidebarManager,
              let sidebarTabID = sidebarManager.browserToSidebarTabMapping[activeTab.id],
              let sidebarTab = sidebarManager.sidebarStructure.tabs[sidebarTabID] else {
            return SavedInfo(isSaved: false, parentTitle: nil)
        }

        let parentTitle: String? = {
            guard let parentID = sidebarTab.parentID else { return nil }
            return sidebarManager.sidebarStructure.folders[parentID]?.displayTitle
        }()

        return SavedInfo(isSaved: true, parentTitle: parentTitle)
    }

    // MARK: - The app

    private static func appActions(for tabManager: TabManager) -> [PaletteAction] {
        let canLock = !PrivateTabLock.shared.isLocked && BrowserWindowSession.allTabs.contains(where: \.isPrivate)
        var actions: [PaletteAction] = [
            .newWindow,
            .newPrivateTab,
            .lockPrivateTabs(isEnabled: canLock),
            .about
        ]
        if WhatsNew.menuNotes != nil {
            actions.append(.whatsNew)
        }
        let updater = AppUpdater.shared
        if let update = updater.readyUpdate {
            actions.append(.restartToUpdate(update))
        } else {
            actions.append(.checkForUpdates(isEnabled: updater.canCheckForUpdates))
        }

        // The other of light and dark, and the system's once one is picked
        let settings = TOMLSettingsManager.shared
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        actions.append(.appearance(isDark ? .light : .dark))
        if settings.appearanceMode != .system {
            actions.append(.appearance(.system))
        }

        actions.append(.sidebar(isVisible: tabManager.sidebarStateManager?.isVisible == true))
        actions.append(.insetPages(isOn: settings.insetWebView))
        actions.append(.settings)
        return actions
    }

    // MARK: - Areas

    private static func areaActions() -> [PaletteAction] {
        [.overview] + [SidebarLibraryList.downloads, .readingList, .history, .explore].map(PaletteAction.library)
    }

    // MARK: - Spaces

    private static func spaceActions(for tabManager: TabManager) -> [PaletteAction] {
        let currentID = tabManager.spaceSelection?.currentSpaceID
        let spaces: [PaletteAction] = SpaceManager.shared.spaces.enumerated().map { index, space in
            .space(space, index: index, isCurrent: space.id == currentID)
        }
        return spaces + [.newSpace, .spaceSettings]
    }
}

extension PaletteAction {
    /// A space's row, which draws the space's icon
    var space: Space? {
        if case .space(let space, _, _) = self { return space }
        return nil
    }
}
