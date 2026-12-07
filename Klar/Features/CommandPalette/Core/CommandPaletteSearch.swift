import Foundation

// MARK: - Palette Tabs

/// What kind of tab a palette tab is: what it's worth before anything else
/// counts (see `CommandPaletteSearch.Weight`).
nonisolated enum PaletteTabKind: Sendable, Equatable {
    case pinned
    case saved
    /// A regular tab (or private tab, or page a script opened)
    case open
}

/// A tab as the palette lists it — an open tab or an unloaded saved tab —
/// as a plain value holding what its row shows.
nonisolated struct PaletteTab: Identifiable, Equatable, Sendable {
    /// The browser tab's ID, or the saved tab's for an unloaded saved tab.
    let id: UUID
    let url: String
    /// A saved tab's display title (its custom title, if it has one).
    let title: String
    /// The URL without scheme and "www.".
    let displayURL: String
    /// A saved tab's folder path, e.g. "News / Tech".
    let breadcrumb: String?
    let kind: PaletteTabKind
    /// The saved tab or pinned site it is, or was loaded from
    let savedTabID: UUID?

    var isSaved: Bool { kind != .open }
}

/// A palette tab plus what searching and ordering it needs.
nonisolated struct IndexedPaletteTab: Sendable {
    let tab: PaletteTab
    let searchKey: FuzzySearch.Candidate
    /// The "/"-separated folder path searches match.
    let folderPath: String?
    /// An open tab, as opposed to an unloaded saved tab.
    let isOpen: Bool
    let createdAt: Date
    /// When an unloaded saved tab was last active; open tabs' is read live.
    let savedLastActiveAt: Date?
    /// When it was last active, as the tab list is ordered (set as it's
    /// ordered, `CommandPaletteState.rankTabs`)
    var lastActiveAt: Date = .distantPast
}

/// A Reading List item prepared for searching.
nonisolated struct IndexedReadingListItem: Sendable {
    let item: ReadingListItem
    /// `PalettePick.target(forURL:)`
    let key: String
    let searchKey: FuzzySearch.Candidate
}

// MARK: - Search Results

nonisolated enum SearchResult: Identifiable, Equatable, Sendable {
    case tab(PaletteTab, score: Double)
    case history(HistoryEntryData, score: Double)
    case readingList(ReadingListItem, score: Double)
    /// A site's front page, by host: one whose pages were visited (counted
    /// together), or a popular one (see `PopularSites`) not visited yet.
    case site(host: String, isVisited: Bool, score: Double)

    var id: String {
        switch self {
        case .tab(let tab, _):
            return "tab-\(tab.id.uuidString)"
        case .history(let entry, _):
            return "history-\(entry.id.uuidString)"
        case .readingList(let item, _):
            return "readinglist-\(item.id.uuidString)"
        case .site(let host, _, _):
            return "site-\(host)"
        }
    }

    var score: Double {
        switch self {
        case .tab(_, let score), .history(_, let score), .readingList(_, let score), .site(_, _, let score):
            return score
        }
    }

    var url: String {
        switch self {
        case .tab(let tab, _):
            return tab.url
        case .history(let entry, _):
            return entry.url
        case .readingList(let item, _):
            return item.url
        case .site(let host, _, _):
            return "https://\(host)"
        }
    }

    static func == (lhs: SearchResult, rhs: SearchResult) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Ranking

/// Ranks what matches the text typed among tabs, history, popular sites, the
/// Reading List and earlier picks, on one scale:
///
///     score = match × (base + usage) + learned
///
/// - match: how well the text fits, 0 to 1 (`FuzzySearch`); the host typed
///   is 1.
/// - base: what kind of row it is, as the user curated it: pinned sites, then
///   saved tabs and popular sites, open tabs, and history and the Reading
///   List.
/// - usage: how much it's been used lately, whatever its kind: a page's or
///   site's visits (`Frecency`) or when a tab was last active; a popular
///   site counts as somewhat used. A site used every day passes a saved tab
///   never opened, and a tab just used.
/// - learned: how often it was picked lately for this text or text it starts
///   (`PalettePick`). Strong on purpose: what's picked for "y" two or three
///   times comes first for it.
///
/// Pure, so it runs off the main thread.
nonisolated enum CommandPaletteSearch {
    enum Weight {
        static let pinned = 0.5
        static let saved = 0.4
        /// A popular site's front page, and tabs on it, are worth as much as
        /// a saved tab and count as this used
        static let popularSite = 0.4
        static let popularUsage = 0.2
        static let openTab = 0.3
        static let history = 0.1
        static let readingList = 0.1

        /// Usage approaches this as frecency grows: about half of it for a
        /// page visited weekly, all of it for one visited daily.
        static let usage = 0.6
        static let usageFrecency = 8.0
        /// A tab's usage from when it was last active: this much just now,
        /// half of it a week later
        static let tabRecency = 0.3
        static let tabRecencyHalfLife: TimeInterval = 7 * 24 * 60 * 60

        /// Learned approaches this as picks add up: half of it for one pick
        /// just made, 80% for two or three.
        static let learned = 1.5

        /// A site counted only once its visits add up to this many lately
        static let siteFrecency = 1.0
        /// What a pick's exact input matches it by when its text no longer
        /// does (a tab since renamed)
        static let pickedMatch = 0.5
        /// The active tab ranks this much lower: picking it does nothing
        static let activeTab = 0.25
        /// A first row learned this much is the top hit, whatever it matched
        static let topHitLearned = 0.3
    }

    /// What's ranked.
    struct Sources: Sendable {
        var tabs: [IndexedPaletteTab]
        var history: PaletteHistory
        var readingList: [IndexedReadingListItem]
        /// The best-ranked popular site the text is the start of, unless
        /// it's all of it (the Navigate row opens that)
        var popularSite: String?
        var picks: [PalettePick]
        /// The active tab's ID and that of the saved tab it was loaded from
        var activeTabIDs: Set<UUID>
        var now: Date
    }

    struct Ranking: Sendable {
        var results: [SearchResult]
        /// The first result is what the text is most likely for: its host,
        /// or what was picked for it lately. Return opens it.
        var hasTopHit: Bool

        static let empty = Ranking(results: [], hasTopHit: false)
    }

    /// The best `limit` results, best first; nil if the task was cancelled.
    /// Equal scores keep the order the rows are made in: tabs (most recently
    /// active first), then history (most used first) and the rest.
    static func rank(_ query: FuzzySearch.Query, in sources: Sources, limit: Int) -> Ranking? {
        let learned = Learned(query: query, picks: sources.picks, now: sources.now)
        var rows: [Row] = []
        /// Rows by address (`PalettePick.target(forURL:)`), or by host for a site
        var rowsByKey: [String: [Int]] = [:]

        func add(_ row: Row) {
            rowsByKey[row.key, default: []].append(rows.count)
            rows.append(row)
        }

        // Tabs, each its own row
        for (index, entry) in sources.tabs.enumerated() {
            if index % 64 == 0 && Task.isCancelled { return nil }
            let tab = entry.tab
            let key = PalettePick.target(forURL: tab.url)
            var targets = [key]
            if let savedTabID = tab.savedTabID {
                targets.append(PalettePick.target(forSavedTab: savedTabID))
            }
            guard let match = FuzzySearch.match(query, entry.searchKey) ?? learned.match(forAnyOf: targets) else { continue }
            let isActive = sources.activeTabIDs.contains(tab.id) || tab.savedTabID.map(sources.activeTabIDs.contains) == true
            add(Row(
                item: .tab(tab),
                key: key,
                host: entry.searchKey.host,
                match: match,
                base: base(of: tab.kind),
                usage: tabUsage(lastActive: entry.lastActiveAt, now: sources.now),
                learned: learned.uses(forAnyOf: targets),
                isActive: isActive
            ))
        }

        // History: a page a tab is at gives the tab its visits
        for (index, page) in sources.history.pages.enumerated() {
            if index % 64 == 0 && Task.isCancelled { return nil }
            let key = PalettePick.target(forURL: page.url)
            let usage = usage(frecency: page.frecency)
            if let indices = rowsByKey[key] {
                for index in indices {
                    rows[index].usage = max(rows[index].usage, usage)
                }
                continue
            }
            let candidate = FuzzySearch.Candidate(displayTitle: page.title, url: page.url, breadcrumb: nil)
            guard let match = FuzzySearch.match(query, candidate) ?? learned.match(forAnyOf: [key]) else { continue }
            add(Row(
                item: .history(page),
                key: key,
                host: candidate.host,
                match: match,
                base: Weight.history,
                usage: usage,
                learned: learned.uses(forAnyOf: [key])
            ))
        }

        // Sites the text starts the host of: their tabs and front page get
        // the site's visits, or it gets a row of its own
        for site in sources.history.sites {
            let usage = usage(frecency: site.frecency)
            for index in rows.indices where rows[index].host == site.host && rows[index].isTab {
                rows[index].usage = max(rows[index].usage, usage)
            }
            if let frontPage = rowsByKey[site.host] {
                for index in frontPage {
                    rows[index].usage = max(rows[index].usage, usage)
                }
            } else if site.frecency >= Weight.siteFrecency {
                add(Row(
                    item: .site(host: site.host, isVisited: true),
                    key: site.host,
                    host: site.host,
                    match: FuzzySearch.Tier.addressPrefix,
                    base: Weight.history,
                    usage: usage,
                    learned: learned.uses(forAnyOf: [site.host])
                ))
            }
        }

        // The popular site: its front page and tabs on it are worth as much
        // as it; without a front page, it gets a row of its own
        if let host = sources.popularSite {
            var hasFrontPage = false
            for index in rows.indices where rows[index].host == host {
                let isFrontPage = rows[index].key == host
                guard isFrontPage || rows[index].isTab else { continue }
                rows[index].base = max(rows[index].base, Weight.popularSite)
                rows[index].usage = max(rows[index].usage, Weight.popularUsage)
                hasFrontPage = hasFrontPage || isFrontPage
            }
            if !hasFrontPage {
                add(Row(
                    item: .site(host: host, isVisited: false),
                    key: host,
                    host: host,
                    match: FuzzySearch.Tier.addressPrefix,
                    base: Weight.popularSite,
                    usage: Weight.popularUsage,
                    learned: learned.uses(forAnyOf: [host])
                ))
            }
        }

        // The Reading List, for pages nothing else leads to
        for (index, entry) in sources.readingList.enumerated() {
            if index % 64 == 0 && Task.isCancelled { return nil }
            guard rowsByKey[entry.key] == nil,
                  let match = FuzzySearch.match(query, entry.searchKey) ?? learned.match(forAnyOf: [entry.key]) else { continue }
            add(Row(
                item: .readingList(entry.item),
                key: entry.key,
                host: entry.searchKey.host,
                match: match,
                base: Weight.readingList,
                usage: 0,
                learned: learned.uses(forAnyOf: [entry.key])
            ))
        }

        // Earlier picks with no row of their own (a search, a page since
        // gone from the history fetched): a row from what was picked
        for pick in learned.picksWithoutRows(rowKeys: rowsByKey) {
            let candidate = FuzzySearch.Candidate(displayTitle: pick.title, url: pick.url, breadcrumb: nil)
            guard let match = FuzzySearch.match(query, candidate) ?? learned.match(forAnyOf: [pick.target]) else { continue }
            let entry = HistoryEntryData(
                id: HistoryEntryData.stableID(for: pick.url),
                url: pick.url,
                title: pick.title,
                visitedAt: pick.lastUsedAt,
                visitCount: 0
            )
            add(Row(
                item: .history(entry),
                key: pick.target,
                host: candidate.host,
                match: match,
                base: Weight.history,
                usage: 0,
                learned: learned.uses(forAnyOf: [pick.target])
            ))
        }

        if Task.isCancelled { return nil }
        let scores = rows.map(\.score)
        let order = rows.indices.sorted { lhs, rhs in
            scores[lhs] != scores[rhs] ? scores[lhs] > scores[rhs] : lhs < rhs
        }
        let results = order.prefix(limit).map { rows[$0].result(score: scores[$0]) }
        let hasTopHit = order.first.map { rows[$0].isTopHit } ?? false
        return Ranking(results: results, hasTopHit: hasTopHit)
    }

    // MARK: - Scores

    private static func base(of kind: PaletteTabKind) -> Double {
        switch kind {
        case .pinned: return Weight.pinned
        case .saved: return Weight.saved
        case .open: return Weight.openTab
        }
    }

    /// From a page's or site's frecency: 0 to `Weight.usage`.
    static func usage(frecency: Double) -> Double {
        Weight.usage * (1 - exp(-max(frecency, 0) / Weight.usageFrecency))
    }

    private static func tabUsage(lastActive: Date, now: Date) -> Double {
        let age = max(now.timeIntervalSince(lastActive), 0)
        return Weight.tabRecency * pow(2, -age / Weight.tabRecencyHalfLife)
    }

    /// From picks' uses: 0 to `Weight.learned`.
    static func learned(uses: Double) -> Double {
        Weight.learned * (1 - exp(-max(uses, 0) / Weight.learned))
    }

    /// A row being ranked.
    private struct Row {
        enum Item {
            case tab(PaletteTab)
            case history(HistoryEntryData)
            case readingList(ReadingListItem)
            case site(host: String, isVisited: Bool)
        }

        let item: Item
        /// Its address (`PalettePick.target(forURL:)`), or a site's host
        let key: String
        /// The host its pages share (`FuzzySearch.Candidate.host`)
        let host: String
        let match: Double
        var base: Double
        var usage: Double
        /// Its picks' uses (`Learned`)
        let learned: Double
        var isActive = false

        var learnedScore: Double { CommandPaletteSearch.learned(uses: learned) }

        var isTab: Bool {
            if case .tab = item { return true }
            return false
        }

        var score: Double {
            let score = match * (base + usage) + learnedScore
            return isActive ? score * Weight.activeTab : score
        }

        var isTopHit: Bool {
            !isActive && (match >= FuzzySearch.Tier.addressPrefix || learnedScore >= Weight.topHitLearned)
        }

        func result(score: Double) -> SearchResult {
            switch item {
            case .tab(let tab):
                return .tab(tab, score: score)
            case .history(let entry):
                return .history(entry, score: score)
            case .readingList(let item):
                return .readingList(item, score: score)
            case .site(let host, let isVisited):
                return .site(host: host, isVisited: isVisited, score: score)
            }
        }
    }

    // MARK: - Learned

    /// The picks that apply to what's typed: those made for it, for text it
    /// starts (counting as much of them as is typed: "y" a third of "you"),
    /// or for text it goes on from ("yo" all of "y", if the row matches it).
    private struct Learned {
        /// Each target's uses now, weighed by how much of their input is typed
        private var uses: [String: Double] = [:]
        /// Targets picked for exactly this text
        private var exact: Set<String> = []
        /// Each target's most used pick, for a row of its own
        private var picks: [String: PalettePick] = [:]

        init(query: FuzzySearch.Query, picks: [PalettePick], now: Date) {
            let text = query.text
            let textLength = Double(text.count)
            for pick in picks {
                let share: Double
                if pick.input == text {
                    share = 1
                    exact.insert(pick.target)
                } else if pick.input.hasPrefix(text) {
                    share = textLength / Double(max(pick.input.count, 1))
                } else if text.hasPrefix(pick.input) {
                    share = 1
                } else {
                    continue
                }
                let uses = pick.uses(at: now) * share
                guard uses > 0 else { continue }
                self.uses[pick.target, default: 0] += uses
                if let best = self.picks[pick.target], best.uses >= pick.uses {
                    continue
                }
                self.picks[pick.target] = pick
            }
        }

        func uses(forAnyOf targets: [String]) -> Double {
            targets.reduce(0) { $0 + (uses[$1] ?? 0) }
        }

        /// What a row matches by for having been picked for exactly this
        /// text, when its own text doesn't match it.
        func match(forAnyOf targets: [String]) -> Double? {
            targets.contains(where: exact.contains) ? Weight.pickedMatch : nil
        }

        /// The picks leading to an address no row leads to, most used first.
        /// Saved tabs' picks only count through their tab's row.
        func picksWithoutRows(rowKeys: [String: [Int]]) -> [PalettePick] {
            picks.values
                .filter { rowKeys[$0.target] == nil && !$0.target.hasPrefix("tab:") }
                .sorted { (uses[$0.target] ?? 0) > (uses[$1.target] ?? 0) }
        }
    }
}
