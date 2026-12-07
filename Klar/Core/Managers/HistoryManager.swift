import Foundation
import Combine

/// Browsing history, in a SQLite database of its own
/// (`History.sqlite`): one row per address, with its title, visit count,
/// last visit, host and frecency (its visits, each counting less as it ages,
/// see `Frecency`). The same database keeps the command palette's picks
/// (`PalettePick`): what was chosen for what was typed.
///
/// Every read and write runs on one serial queue: page loads never wait on
/// the main thread, and writes are serialized. Titles and addresses are
/// searched through an FTS5 trigram index, which finds text anywhere in them
/// without scanning the table.
@MainActor
final class HistoryManager: ObservableObject {
    /// The history of the shared profile: every space without one of its own.
    static let shared = HistoryManager(directory: HistoryManager.historyDirectory, importsTypedHistory: true)

    /// The history of each space with a separate profile, loaded when first used.
    private static var profiles: [UUID: HistoryManager] = [:]

    /// The history of a separate profile, or the shared one for nil.
    static func forProfile(_ profileID: UUID?) -> HistoryManager {
        guard let profileID else { return shared }
        if let history = profiles[profileID] {
            return history
        }
        let history = HistoryManager(directory: profileDirectory(profileID))
        profiles[profileID] = history
        return history
    }

    /// Deletes a separate profile's history store.
    static func deleteProfile(_ profileID: UUID) {
        let history = profiles.removeValue(forKey: profileID)
        history?.cleanupTimer?.invalidate()
        let directory = profileDirectory(profileID)
        guard let history else {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        history.recentEntries = []
        history.palettePicks = []
        history.store.close {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Application Support/Klar
    private nonisolated static var historyDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Klar", isDirectory: true)
    }

    private nonisolated static func profileDirectory(_ profileID: UUID) -> URL {
        historyDirectory
            .appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
    }

    /// The most recently visited entries, newest first.
    @Published private(set) var recentEntries: [HistoryEntryData] = []

    /// What changed, for a list that holds more than `recentEntries` (the
    /// History list), so it can follow without fetching everything again.
    let changes = PassthroughSubject<HistoryChange, Never>()

    /// What was picked in the command palette for what was typed, all of
    /// them: a few hundred at most, kept here so ranking never waits on the
    /// store's queue for them.
    private(set) var palettePicks: [PalettePick] = []

    private let store: HistoryStore
    private var cleanupTimer: Timer?
    /// Numbers the refetches of `recentEntries`, so an older one landing
    /// late can't bring back an entry deleted since.
    private var recentEntriesGeneration = 0
    /// The same for `palettePicks`
    private var palettePicksGeneration = 0

    // MARK: - Initialization

    /// `importsTypedHistory`: the shared profile's, which takes in what was
    /// typed into new tabs before picks were kept (see `importTypedHistory`).
    private init(directory: URL, importsTypedHistory: Bool = false) {
        // Opened on the store's queue, ahead of anything else enqueued
        // there, so launch doesn't wait on it.
        store = HistoryStore { Self.openDatabase(in: directory) }

        let generation = nextRecentEntriesGeneration()
        store.async { [weak self] database in
            let recent = Self.fetchRecentEntries(in: database)
            Task { @MainActor [weak self] in
                self?.applyRecentEntries(recent, generation: generation)
            }
        }

        if importsTypedHistory {
            importTypedHistory()
        }
        reloadPalettePicks()

        schedulePeriodicCleanup()
    }

    // MARK: - Public API

    /// Records a visit to `url` (main public interface).
    func addHistoryEntry(url: String, title: String) {
        // Validate URL is not empty and is a valid URL
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, URL(string: trimmedURL) != nil else {
            logWarning(.history, "Skipping invalid or empty URL: '\(url)'")
            return
        }

        guard !Self.shouldIgnoreURL(trimmedURL) else {
            return
        }

        let domain = Self.extractDomainFromURL(trimmedURL)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = trimmedTitle.isEmpty ? domain ?? "Untitled" : trimmedTitle

        // Final validation - ensure we have both URL and title
        guard !finalTitle.isEmpty else {
            return
        }

        store.async { [weak self] database in
            guard let entry = Self.recordVisit(url: trimmedURL, title: finalTitle, in: database) else { return }
            Task { @MainActor [weak self] in
                self?.noteVisit(entry)
            }
        }
    }

    /// What the command palette ranks from history for `query`, searched off
    /// the main thread (see `paletteCandidates(words:hostPrefix:in:)`).
    func paletteCandidates(for query: FuzzySearch.Query) async -> PaletteHistory {
        let words = query.words
        let hostPrefix = query.hostPrefix
        return await store.perform(or: PaletteHistory()) { database in
            Self.paletteCandidates(words: words, hostPrefix: hostPrefix, in: database)
        }
    }

    /// A site's earlier searches: entries whose title or URL contain
    /// `prefix` (its address up to the words) and each of `words`, as typed
    /// or percent-encoded as in an address, most visited first. A word under
    /// three characters can't be looked up in the index, so it's left out:
    /// the caller checks the words read back from each address anyway.
    func siteSearches(prefix: String, words: [String], limit: Int) async -> [HistoryEntryData] {
        let prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !prefix.isEmpty else { return [] }

        let wordForms = words.map { word in
            [word, word.addingPercentEncoding(withAllowedCharacters: Self.unreservedCharacters)]
                .compactMap { $0 }
                .reduce(into: [String]()) { forms, form in
                    if !forms.contains(form) { forms.append(form) }
                }
        }.filter { forms in
            forms.allSatisfy { $0.unicodeScalars.count >= 3 }
        }

        return await store.perform(or: []) { database in
            guard prefix.unicodeScalars.count >= 3 else {
                return Self.searchEntries(matching: prefix, order: .mostVisited, limit: limit, in: database)
            }
            let expression = ([[prefix]] + wordForms)
                .map { forms in "(" + forms.map(Self.ftsPhrase).joined(separator: " OR ") + ")" }
                .joined(separator: " AND ")
            return Self.fetchEntries("""
                SELECT pages.url, pages.title, last_visited_at, visit_count
                FROM pages_search JOIN pages ON pages.id = pages_search.rowid
                WHERE pages_search MATCH ?
                ORDER BY \(SearchOrder.mostVisited.rawValue) LIMIT ?
                """, [expression, limit], in: database)
        }
    }

    /// What an address leaves as it is (RFC 3986's unreserved characters)
    private static let unreservedCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
    )

    /// Entries last visited before `date` (all when nil), newest first, `limit`
    /// at a time: the pages of the full History list.
    func entries(visitedBefore date: Date?, limit: Int) async -> [HistoryEntryData] {
        await store.perform(or: []) { database in
            Self.fetchEntries("""
                SELECT url, title, last_visited_at, visit_count FROM pages
                WHERE last_visited_at < ?
                ORDER BY last_visited_at DESC LIMIT ?
                """, [date ?? Date.distantFuture, limit], in: database)
        }
    }

    /// Entries whose title or URL contain `query`, newest first: the History
    /// list's search.
    func searchEntries(matching query: String, limit: Int) async -> [HistoryEntryData] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return await store.perform(or: []) { database in
            Self.searchEntries(matching: query, order: .newest, limit: limit, in: database)
        }
    }

    /// Entries last visited from `start` until before `end` whose title or
    /// URL contain each word of `text` (every entry when it has none),
    /// newest first: an extension's history.search.
    func entries(matching text: String, visitedFrom start: Date, before end: Date, limit: Int) async -> [HistoryEntryData] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        return await store.perform(or: []) { database in
            var values: [SQLiteValue?] = []
            let from: String
            var conditions: [String] = []
            // The index can't find a word under three characters: then
            // every word is looked for by scanning the table.
            if !words.isEmpty, words.allSatisfy({ $0.unicodeScalars.count >= 3 }) {
                from = "pages_search JOIN pages ON pages.id = pages_search.rowid"
                conditions.append("pages_search MATCH ?")
                values.append(words.map(Self.ftsPhrase).joined(separator: " AND "))
            } else {
                from = "pages"
                for word in words {
                    conditions.append("(pages.title LIKE ? ESCAPE '\\' OR pages.url LIKE ? ESCAPE '\\')")
                    let pattern = "%" + Self.likeEscaped(word) + "%"
                    values.append(contentsOf: [pattern, pattern])
                }
            }
            conditions.append("last_visited_at >= ?")
            conditions.append("last_visited_at < ?")
            values.append(contentsOf: [start, end, limit] as [SQLiteValue?])
            return Self.fetchEntries("""
                SELECT pages.url, pages.title, last_visited_at, visit_count FROM \(from)
                WHERE \(conditions.joined(separator: " AND "))
                ORDER BY last_visited_at DESC LIMIT ?
                """, values, in: database)
        }
    }

    /// The most visited entries of those visited since `start`: an
    /// extension's topSites.get.
    func mostVisitedEntries(since start: Date, limit: Int) async -> [HistoryEntryData] {
        await store.perform(or: []) { database in
            Self.fetchEntries("""
                SELECT url, title, last_visited_at, visit_count FROM pages
                WHERE last_visited_at >= ?
                ORDER BY \(SearchOrder.mostVisited.rawValue) LIMIT ?
                """, [start, limit], in: database)
        }
    }

    /// Clear all history
    func clearHistory() {
        recentEntries = []
        palettePicks = []
        let generation = nextRecentEntriesGeneration()
        palettePicksGeneration &+= 1
        store.async { [weak self] database in
            Self.deleteAllHistory(in: database)
            // A visit recorded just before may already have reached the list.
            let recent = Self.fetchRecentEntries(in: database)
            Task { @MainActor [weak self] in
                self?.applyRecentEntries(recent, generation: generation)
            }
        }
        // Its refetch is queued after the deletion.
        changes.send(.reloaded)
    }

    /// Removes the entry for the entry's URL, and the palette's picks of it,
    /// so a page removed from history no longer comes first for what was
    /// typed for it.
    func removeEntry(_ entry: HistoryEntryData) {
        let url = entry.url
        // Off the lists right away; the refetch below fills the gap it leaves.
        if recentEntries.contains(where: { $0.url == url }) {
            recentEntries.removeAll { $0.url == url }
        }
        changes.send(.removed(url: url))

        let target = PalettePick.target(forURL: url)
        let removesPicks = palettePicks.contains { $0.target == target }
        if removesPicks {
            palettePicks.removeAll { $0.target == target }
        }

        let generation = nextRecentEntriesGeneration()
        store.async { [weak self] database in
            Self.deleteEntry(withURL: url, in: database)
            let recent = Self.fetchRecentEntries(in: database)
            Task { @MainActor [weak self] in
                self?.applyRecentEntries(recent, generation: generation)
            }
        }
        if removesPicks {
            changePalettePicks { database in
                try database.run("DELETE FROM palette_picks WHERE target = ?", target)
            }
        }
    }

    // MARK: - Palette Picks

    /// Remembers that `target` was picked in the command palette with
    /// `input` typed (`FuzzySearch.Query.text`), so it ranks higher for that
    /// text and what starts it. Other targets picked for the same input
    /// count half as much from now on, so a new choice takes over quickly.
    /// Not for private browsing: the caller leaves it out.
    func recordPalettePick(input: String, target: String, url: String, title: String) {
        let now = Date()
        let weight = Frecency.weight(at: now, halfLife: Frecency.pickHalfLife)

        var picks = palettePicks
        for index in picks.indices where picks[index].input == input && picks[index].target != target {
            picks[index].uses *= 0.5
        }
        if let index = picks.firstIndex(where: { $0.input == input && $0.target == target }) {
            picks[index].uses += weight
            picks[index].url = url
            picks[index].title = title
            picks[index].lastUsedAt = now
        } else {
            picks.append(PalettePick(input: input, target: target, url: url, title: title, uses: weight, lastUsedAt: now))
        }
        palettePicks = picks

        changePalettePicks { database in
            try database.transaction {
                try database.run("""
                    UPDATE palette_picks SET uses = uses * 0.5 WHERE input = ?1 AND target != ?2
                    """, input, target)
                try database.run("""
                    INSERT INTO palette_picks (input, target, url, title, uses, last_used_at)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                    ON CONFLICT (input, target) DO UPDATE SET
                        url = excluded.url,
                        title = excluded.title,
                        uses = uses + excluded.uses,
                        last_used_at = excluded.last_used_at
                    """, input, target, url, title, weight, now)
            }
        }
    }

    /// Runs `change` on the store's queue, then reads the picks back, so
    /// they're the stored ones even if this came before the first read.
    private func changePalettePicks(_ change: @escaping @Sendable (SQLiteDatabase) throws -> Void) {
        palettePicksGeneration &+= 1
        let generation = palettePicksGeneration
        store.async { [weak self] database in
            do {
                try change(database)
            } catch {
                logError(.history, "Failed to change palette picks: \(error)")
            }
            let picks = Self.fetchPalettePicks(in: database)
            Task { @MainActor [weak self] in
                self?.applyPalettePicks(picks, generation: generation)
            }
        }
    }

    private func reloadPalettePicks() {
        palettePicksGeneration &+= 1
        let generation = palettePicksGeneration
        store.async { [weak self] database in
            let picks = Self.fetchPalettePicks(in: database)
            Task { @MainActor [weak self] in
                self?.applyPalettePicks(picks, generation: generation)
            }
        }
    }

    /// Applies a read of the picks unless a newer change was made since.
    private func applyPalettePicks(_ picks: [PalettePick], generation: Int) {
        guard generation == palettePicksGeneration else { return }
        palettePicks = picks
    }

    /// What was typed into new tabs and where it led, which Klar kept in
    /// UserDefaults (`TypedHistory`) before picks, brought in as picks once:
    /// what was typed is the input, its visits the uses, as of when it was
    /// last typed. Rows picked by address (their address was recorded as
    /// typed) are left out.
    private func importTypedHistory() {
        let defaults = UserDefaults.standard
        let key = "TypedHistory"
        guard let data = defaults.data(forKey: key) else { return }
        defaults.removeObject(forKey: key)

        struct TypedEntry: Decodable {
            let originalInput: String
            let finalURL: String
            let timestamp: Date
            let visitCount: Int?
        }
        guard let entries = try? JSONDecoder().decode([TypedEntry].self, from: data) else {
            logError(.history, "Failed to read typed history to import")
            return
        }

        let picks = entries.compactMap { entry -> PalettePick? in
            guard !entry.originalInput.contains("://"),
                  let query = FuzzySearch.Query(entry.originalInput),
                  URL(string: entry.finalURL) != nil else { return nil }
            let title: String
            if let search = SiteShortcuts.searchQuery(in: entry.finalURL) {
                title = "\(search.query) at \(search.siteName)"
            } else {
                title = URL(string: entry.finalURL)?.host()?.replacingOccurrences(of: "www.", with: "") ?? entry.originalInput
            }
            let weight = Frecency.weight(at: entry.timestamp, halfLife: Frecency.pickHalfLife)
            return PalettePick(
                input: query.text,
                target: PalettePick.target(forURL: entry.finalURL),
                url: entry.finalURL,
                title: title,
                uses: Double(max(entry.visitCount ?? 1, 1)) * weight,
                lastUsedAt: entry.timestamp
            )
        }
        guard !picks.isEmpty else { return }

        changePalettePicks { database in
            try database.transaction {
                for pick in picks {
                    try database.run("""
                        INSERT INTO palette_picks (input, target, url, title, uses, last_used_at)
                        VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                        ON CONFLICT (input, target) DO UPDATE SET
                            uses = uses + excluded.uses,
                            last_used_at = MAX(last_used_at, excluded.last_used_at)
                        """, pick.input, pick.target, pick.url, pick.title, pick.uses, pick.lastUsedAt)
                }
            }
            logInfo(.history, "Imported \(picks.count) typed history entries as palette picks")
        }
    }

    // MARK: - Recent Entries

    private func nextRecentEntriesGeneration() -> Int {
        recentEntriesGeneration &+= 1
        return recentEntriesGeneration
    }

    /// Applies a refetch of the recent entries unless a newer one was started.
    private func applyRecentEntries(_ entries: [HistoryEntryData], generation: Int) {
        guard generation == recentEntriesGeneration else { return }
        recentEntries = entries
    }

    /// Moves a just-visited entry to the front of `recentEntries` — the same
    /// as refetching the most recent entries, without the fetch.
    private func noteVisit(_ entry: HistoryEntryData) {
        // A reload, say: nothing the History list shows has changed.
        if let first = recentEntries.first,
           first.url == entry.url,
           first.title == entry.title,
           Calendar.current.isDate(first.visitedAt, inSameDayAs: entry.visitedAt) {
            return
        }

        var entries = recentEntries
        entries.removeAll { $0.url == entry.url }
        entries.insert(entry, at: 0)
        if entries.count > HistoryConfig.recentEntriesLimit {
            entries.removeLast(entries.count - HistoryConfig.recentEntriesLimit)
        }
        recentEntries = entries
        changes.send(.visited(entry))
    }

    // MARK: - Database (run on the store's queue)

    /// Version 1: a row per address, and the trigram index of their titles
    /// and addresses, kept up to date by triggers. Visits aren't kept one by
    /// one: nothing shows them, and an entry expires with its last visit.
    private nonisolated static let schema = """
        CREATE TABLE pages (
            id INTEGER PRIMARY KEY,
            url TEXT NOT NULL UNIQUE,
            title TEXT NOT NULL,
            visit_count INTEGER NOT NULL,
            first_visited_at REAL NOT NULL,
            last_visited_at REAL NOT NULL
        );
        CREATE INDEX pages_by_last_visit ON pages (last_visited_at);

        CREATE VIRTUAL TABLE pages_search USING fts5 (
            title, url,
            content = 'pages', content_rowid = 'id',
            tokenize = 'trigram remove_diacritics 1'
        );
        CREATE TRIGGER pages_inserted AFTER INSERT ON pages BEGIN
            INSERT INTO pages_search (rowid, title, url) VALUES (new.id, new.title, new.url);
        END;
        CREATE TRIGGER pages_deleted AFTER DELETE ON pages BEGIN
            INSERT INTO pages_search (pages_search, rowid, title, url) VALUES ('delete', old.id, old.title, old.url);
        END;
        CREATE TRIGGER pages_retitled AFTER UPDATE OF title ON pages WHEN old.title IS NOT new.title BEGIN
            INSERT INTO pages_search (pages_search, rowid, title, url) VALUES ('delete', old.id, old.title, old.url);
            INSERT INTO pages_search (rowid, title, url) VALUES (new.id, new.title, new.url);
        END;
        """

    /// Version 2: each page's host and frecency, for the command palette
    /// (the host indexed, for the sites typed text starts), and what was
    /// picked in the palette for what was typed. Filled in for the pages
    /// already there by `fillInHostsAndFrecency`.
    private nonisolated static let schemaVersion2 = """
        ALTER TABLE pages ADD COLUMN host TEXT NOT NULL DEFAULT '';
        ALTER TABLE pages ADD COLUMN frecency REAL NOT NULL DEFAULT 0;
        CREATE INDEX pages_by_host ON pages (host);

        CREATE TABLE palette_picks (
            id INTEGER PRIMARY KEY,
            input TEXT NOT NULL,
            target TEXT NOT NULL,
            url TEXT NOT NULL,
            title TEXT NOT NULL,
            uses REAL NOT NULL,
            last_used_at REAL NOT NULL,
            UNIQUE (input, target)
        );
        """

    /// Opens (or creates) the database in `directory`, bringing in what the
    /// Core Data store there had. Nil if it can't be opened: history is then
    /// off until the next launch.
    private nonisolated static func openDatabase(in directory: URL) -> SQLiteDatabase? {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let database = try SQLiteDatabase(url: directory.appendingPathComponent("History.sqlite"))
            if try database.userVersion() < 1 {
                try database.transaction {
                    try database.execute(schema)
                    try database.setUserVersion(1)
                }
            }
            if try database.userVersion() < 2 {
                try database.transaction {
                    try database.execute(schemaVersion2)
                    try fillInHostsAndFrecency(in: database)
                    try database.setUserVersion(2)
                }
            }
            importCoreDataHistory(in: directory, into: database)
            return database
        } catch {
            logError(.history, "Failed to open history: \(error)")
            return nil
        }
    }

    /// Brings in the history Klar kept with Core Data (`HistoryDataModel.sqlite`
    /// in the same folder), in one transaction, then deletes that store. Rows
    /// for the same address, left by an old per-launch hash, are merged. If
    /// it fails, the old store stays, and is tried again next launch.
    private nonisolated static func importCoreDataHistory(in directory: URL, into database: SQLiteDatabase) {
        let legacyURL = directory.appendingPathComponent("HistoryDataModel.sqlite")
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return }

        do {
            try database.run("ATTACH DATABASE ? AS legacy", legacyURL.path)
            let imported: Int
            do {
                let hasEntries = try !database.query(
                    "SELECT 1 FROM legacy.sqlite_master WHERE name = 'ZHISTORYENTRY'"
                ) { _ in true }.isEmpty
                // Oldest first, so the newest row's title and date are kept.
                imported = try !hasEntries ? 0 : database.transaction {
                    try database.run("""
                        INSERT INTO pages (url, title, visit_count, first_visited_at, last_visited_at)
                        SELECT ZURL, COALESCE(ZTITLE, ''), MAX(ZVISITCOUNT, 1),
                               COALESCE(ZCREATEDAT, ZLASTVISITEDAT), ZLASTVISITEDAT
                        FROM legacy.ZHISTORYENTRY
                        WHERE ZURL IS NOT NULL AND ZURL != '' AND ZLASTVISITEDAT IS NOT NULL
                        ORDER BY ZLASTVISITEDAT
                        ON CONFLICT (url) DO UPDATE SET
                            title = excluded.title,
                            visit_count = visit_count + excluded.visit_count,
                            first_visited_at = MIN(first_visited_at, excluded.first_visited_at),
                            last_visited_at = excluded.last_visited_at
                        """)
                }
                try database.transaction {
                    try fillInHostsAndFrecency(in: database)
                }
            } catch {
                _ = try? database.run("DETACH DATABASE legacy")
                throw error
            }
            try database.run("DETACH DATABASE legacy")

            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: legacyURL.path + suffix)
            }
            // Core Data's merge of those duplicate rows, no longer needed.
            UserDefaults.standard.removeObject(forKey: "HistoryDuplicateEntriesMerged")
            UserDefaults.standard.removeObject(forKey: "HistoryDuplicateMergeAttempts")
            logInfo(.history, "Imported \(imported) history entries from Core Data")
        } catch {
            logError(.history, "Failed to import Core Data history: \(error)")
        }
    }

    /// Gives the pages without a frecency theirs, and their host: from
    /// their visit count, spread evenly from their first visit to their last
    /// (`Frecency.estimate`). Every page when version 2 is first set up, and
    /// pages brought in from Core Data.
    private nonisolated static func fillInHostsAndFrecency(in database: SQLiteDatabase) throws {
        let pages = try database.query("""
            SELECT id, url, visit_count, first_visited_at, last_visited_at FROM pages WHERE frecency = 0
            """) { row -> (id: Int, host: String, frecency: Double)? in
            guard let url = row.string(1) else { return nil }
            let lastVisit = row.date(4) ?? Date()
            return (
                row.int(0),
                host(of: url),
                Frecency.estimate(visits: row.int(2), from: row.date(3) ?? lastVisit, to: lastVisit)
            )
        }
        for page in pages {
            try database.run("UPDATE pages SET host = ?, frecency = ? WHERE id = ?", page.host, page.frecency, page.id)
        }
        if !pages.isEmpty {
            logInfo(.history, "Set the host and frecency of \(pages.count) history entries")
        }
    }

    /// The host a page's address is grouped by: lowercased, without "www."
    /// and port. Empty for an address without one.
    private nonisolated static func host(of url: String) -> String {
        guard var host = URL(string: url)?.host()?.lowercased() else { return "" }
        if host.hasPrefix("www.") {
            host.removeFirst(4)
        }
        return host
    }

    /// One statement: a new address is inserted, a known one counted again.
    private nonisolated static func recordVisit(url: String, title: String, in database: SQLiteDatabase) -> HistoryEntryData? {
        let now = Date()
        do {
            let visitCount = try database.query("""
                INSERT INTO pages (url, title, visit_count, first_visited_at, last_visited_at, host, frecency)
                VALUES (?1, ?2, 1, ?3, ?3, ?4, ?5)
                ON CONFLICT (url) DO UPDATE SET
                    title = excluded.title,
                    visit_count = visit_count + 1,
                    last_visited_at = excluded.last_visited_at,
                    frecency = frecency + excluded.frecency
                RETURNING visit_count
                """, url, title, now, host(of: url), Frecency.weight(at: now, halfLife: Frecency.visitHalfLife)) { $0.int(0) }.first ?? 1

            return HistoryEntryData(
                id: HistoryEntryData.stableID(for: url),
                url: url,
                title: title,
                visitedAt: now,
                visitCount: visitCount
            )
        } catch {
            logError(.history, "Failed to add history visit: \(error)")
            return nil
        }
    }

    private enum SearchOrder: String {
        /// A site shortcut's earlier searches
        case mostVisited = "visit_count DESC, last_visited_at DESC"
        /// The History list
        case newest = "last_visited_at DESC"
    }

    /// Entries whose title or URL contain `query`, ignoring case and accents.
    private nonisolated static func searchEntries(matching query: String, order: SearchOrder, limit: Int, in database: SQLiteDatabase) -> [HistoryEntryData] {
        // The index is of three-character pieces, so it can't find a shorter
        // query: that scans the table, LIKE ignoring case only for ASCII.
        if query.unicodeScalars.count >= 3 {
            return fetchEntries("""
                SELECT pages.url, pages.title, last_visited_at, visit_count
                FROM pages_search JOIN pages ON pages.id = pages_search.rowid
                WHERE pages_search MATCH ?
                ORDER BY \(order.rawValue) LIMIT ?
                """, [ftsPhrase(query), limit], in: database)
        }

        return fetchEntries("""
            SELECT url, title, last_visited_at, visit_count FROM pages
            WHERE title LIKE ?1 ESCAPE '\\' OR url LIKE ?1 ESCAPE '\\'
            ORDER BY \(order.rawValue) LIMIT ?2
            """, ["%\(likeEscaped(query))%", limit], in: database)
    }

    /// Text matched as it is by LIKE … ESCAPE '\'
    private nonisolated static func likeEscaped(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// One quoted phrase: the text as typed, not FTS query syntax.
    private nonisolated static func ftsPhrase(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: Command Palette

    /// The pages the palette ranks for the words typed, each with its
    /// frecency now:
    /// - for text that can start a host name (`hostPrefix`), the most used
    ///   pages of the hosts it starts, and those hosts with their pages'
    ///   frecency together, so "y" finds youtube.com however its visits
    ///   are spread over its pages;
    /// - the most used pages with the words in their title or address,
    ///   through the trigram index (words under three characters can't be
    ///   looked up there, and are left to the palette's matching), or, if
    ///   every word is that short, pages with a title word or host part
    ///   starting with the first, scanning the table.
    private nonisolated static func paletteCandidates(words: [String], hostPrefix: String?, in database: SQLiteDatabase) -> PaletteHistory {
        let scale = Frecency.weight(at: Date(), halfLife: Frecency.visitHalfLife)
        var history = PaletteHistory()
        var urls = Set<String>()
        func add(_ entries: [HistoryEntryData]) {
            for entry in entries where urls.insert(entry.url).inserted {
                history.pages.append(entry)
            }
        }

        if let hostPrefix {
            // Every host starting with it, in the host index's order
            let end = hostPrefix + "\u{FFFF}"
            do {
                history.sites = try database.query("""
                    SELECT host, SUM(frecency) FROM pages
                    WHERE host >= ?1 AND host < ?2
                    GROUP BY host ORDER BY 2 DESC LIMIT ?3
                    """, hostPrefix, end, PaletteFetch.sites) { row in
                    row.string(0).map { PaletteHistory.Site(host: $0, frecency: row.double(1) / scale) }
                }
            } catch {
                logError(.history, "Failed to fetch sites for the palette: \(error)")
            }
            add(fetchPaletteEntries("""
                SELECT url, title, last_visited_at, visit_count, frecency FROM pages
                WHERE host >= ?1 AND host < ?2
                ORDER BY frecency DESC LIMIT ?3
                """, [hostPrefix, end, PaletteFetch.hostPages], scale: scale, in: database))
        }

        let indexedWords = words.filter { $0.unicodeScalars.count >= 3 }
        if !indexedWords.isEmpty {
            add(fetchPaletteEntries("""
                SELECT pages.url, pages.title, last_visited_at, visit_count, frecency
                FROM pages_search JOIN pages ON pages.id = pages_search.rowid
                WHERE pages_search MATCH ?
                ORDER BY frecency DESC LIMIT ?
                """, [indexedWords.map(ftsPhrase).joined(separator: " AND "), PaletteFetch.textPages], scale: scale, in: database))
        } else if let first = words.first {
            let escaped = likeEscaped(first)
            add(fetchPaletteEntries("""
                SELECT url, title, last_visited_at, visit_count, frecency FROM pages
                WHERE title LIKE ?1 ESCAPE '\\' OR title LIKE ?2 ESCAPE '\\' OR host LIKE ?3 ESCAPE '\\'
                ORDER BY frecency DESC LIMIT ?4
                """, [escaped + "%", "% " + escaped + "%", "%." + escaped + "%", PaletteFetch.textPages], scale: scale, in: database))
        }
        return history
    }

    /// How many of each the palette is given to rank
    private nonisolated enum PaletteFetch {
        static let sites = 3
        static let hostPages = 20
        static let textPages = 40
    }

    /// Runs a query selecting url, title, last_visited_at, visit_count and
    /// frecency, the frecency divided by `scale` for its value now.
    private nonisolated static func fetchPaletteEntries(_ sql: String, _ values: [SQLiteValue?], scale: Double, in database: SQLiteDatabase) -> [HistoryEntryData] {
        do {
            return try database.query(sql, values) { row in
                HistoryEntryData(row: row).map { entry in
                    var entry = entry
                    entry.frecency = row.double(4) / scale
                    return entry
                }
            }
        } catch {
            logError(.history, "Failed to fetch history for the palette: \(error)")
            return []
        }
    }

    private nonisolated static func fetchPalettePicks(in database: SQLiteDatabase) -> [PalettePick] {
        do {
            return try database.query("""
                SELECT input, target, url, title, uses, last_used_at FROM palette_picks
                """) { row in
                guard let input = row.string(0), let target = row.string(1), let url = row.string(2) else { return nil }
                return PalettePick(
                    input: input,
                    target: target,
                    url: url,
                    title: row.string(3) ?? "",
                    uses: row.double(4),
                    lastUsedAt: row.date(5) ?? Date()
                )
            }
        } catch {
            logError(.history, "Failed to fetch palette picks: \(error)")
            return []
        }
    }

    private nonisolated static func fetchRecentEntries(in database: SQLiteDatabase) -> [HistoryEntryData] {
        fetchEntries("""
            SELECT url, title, last_visited_at, visit_count FROM pages
            ORDER BY last_visited_at DESC LIMIT ?
            """, [HistoryConfig.recentEntriesLimit], in: database)
    }

    /// Runs a query selecting url, title, last_visited_at and visit_count.
    private nonisolated static func fetchEntries(_ sql: String, _ values: [SQLiteValue?], in database: SQLiteDatabase) -> [HistoryEntryData] {
        do {
            return try database.query(sql, values) { HistoryEntryData(row: $0) }
        } catch {
            logError(.history, "Failed to fetch history: \(error)")
            return []
        }
    }

    private nonisolated static func deleteEntry(withURL url: String, in database: SQLiteDatabase) {
        do {
            try database.run("DELETE FROM pages WHERE url = ?", url)
        } catch {
            logError(.history, "Failed to remove history entry: \(error)")
        }
    }

    private nonisolated static func deleteAllHistory(in database: SQLiteDatabase) {
        do {
            let deleted = try database.run("DELETE FROM pages")
            try database.run("DELETE FROM palette_picks")
            try database.execute("PRAGMA incremental_vacuum")
            logInfo(.history, "Cleared \(deleted) history entries")
        } catch {
            logError(.history, "Failed to clear history: \(error)")
        }
    }

    // MARK: - Maintenance and Cleanup

    private func schedulePeriodicCleanup() {
        // First a minute after launch: Klar is rarely open for the 24 hours
        // the interval alone takes, and history then never expired.
        let timer = Timer(
            fire: Date().addingTimeInterval(HistoryConfig.launchCleanupDelay),
            interval: HistoryConfig.cleanupInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.performMaintenance()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        cleanupTimer = timer
    }

    private func performMaintenance() {
        let generation = nextRecentEntriesGeneration()
        // Settings › General › Remove history items
        let cutoffDate = TOMLSettingsManager.shared.historyRetention.cutoffDate()
        store.async { [weak self] database in
            let removedAny = Self.removeExpiredHistory(before: cutoffDate, in: database)
            // Refetched either way: this refetch supersedes any still pending.
            let recent = Self.fetchRecentEntries(in: database)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyRecentEntries(recent, generation: generation)
                if removedAny {
                    self.changes.send(.reloaded)
                }
            }
        }
        changePalettePicks { database in
            try Self.removeExpiredPalettePicks(before: cutoffDate, in: database)
        }
    }

    /// Removes the picks last made before `cutoffDate`, as history goes with
    /// it, and those worn down to almost nothing; then the least used over
    /// the limit.
    private nonisolated static func removeExpiredPalettePicks(before cutoffDate: Date?, in database: SQLiteDatabase) throws {
        try database.transaction {
            if let cutoffDate {
                try database.run("DELETE FROM palette_picks WHERE last_used_at < ?", cutoffDate)
            }
            let leastUses = PalettePick.leastUses * Frecency.weight(at: Date(), halfLife: Frecency.pickHalfLife)
            try database.run("DELETE FROM palette_picks WHERE uses < ?", leastUses)
            try database.run("""
                DELETE FROM palette_picks WHERE id IN (
                    SELECT id FROM palette_picks ORDER BY uses DESC LIMIT -1 OFFSET ?
                )
                """, PalettePick.limit)
        }
    }

    /// Removes entries last visited before `cutoffDate` (none when it's nil:
    /// history is then only removed by hand) and the oldest over the limit.
    /// Returns whether it removed any.
    private nonisolated static func removeExpiredHistory(before cutoffDate: Date?, in database: SQLiteDatabase) -> Bool {
        do {
            let removed = try database.transaction {
                var count = 0
                if let cutoffDate {
                    count += try database.run("DELETE FROM pages WHERE last_visited_at < ?", cutoffDate)
                }
                count += try database.run("""
                    DELETE FROM pages WHERE id IN (
                        SELECT id FROM pages ORDER BY last_visited_at DESC LIMIT -1 OFFSET ?
                    )
                    """, HistoryConfig.maxHistoryEntries)
                return count
            }
            // Returns the freed pages to the file system.
            try database.execute("PRAGMA incremental_vacuum; PRAGMA optimize;")
            logInfo(.history, "History maintenance completed, removed \(removed) entries")
            return removed > 0
        } catch {
            logError(.history, "History maintenance failed: \(error)")
            return false
        }
    }

    // MARK: - Utility Methods

    private nonisolated static func shouldIgnoreURL(_ url: String) -> Bool {
        let ignoredPatterns = [
            "about:",
            "chrome:",
            "safari:",
            "data:",
            "javascript:",
            "file://",
        ]

        return ignoredPatterns.contains { url.hasPrefix($0) }
    }

    private nonisolated static func extractDomainFromURL(_ urlString: String) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        return url.host?.replacingOccurrences(of: "www.", with: "")
    }
}

/// A change to a profile's history, as `HistoryManager.changes` sends it.
nonisolated enum HistoryChange: Sendable {
    /// A page was visited: its entry is now the newest.
    case visited(HistoryEntryData)
    /// An entry was removed by hand.
    case removed(url: String)
    /// Anything else (cleared, expired): fetch again.
    case reloaded
}

/// The history database and the serial queue it's used on. The database is
/// only touched on that queue.
nonisolated private final class HistoryStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.itsnwa.browser.history", qos: .userInitiated)
    /// Nil if it couldn't be opened (logged), or once closed.
    private var database: SQLiteDatabase?

    init(open: @escaping @Sendable () -> SQLiteDatabase?) {
        queue.async { [self] in
            database = open()
        }
    }

    /// Runs `body` on the queue, if the database is open.
    func async(_ body: @escaping @Sendable (SQLiteDatabase) -> Void) {
        queue.async { [self] in
            guard let database else { return }
            body(database)
        }
    }

    /// Runs `body` on the queue and returns its result; `fallback` if the
    /// database isn't open.
    func perform<T: Sendable>(or fallback: T, _ body: @escaping @Sendable (SQLiteDatabase) -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: database.map(body) ?? fallback)
            }
        }
    }

    /// Closes the database, then runs `completion` on the queue.
    func close(then completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            database?.close()
            database = nil
            completion()
        }
    }
}

// MARK: - Configuration

nonisolated private enum HistoryConfig {
    /// A backstop, not the limit: how long history is kept is the user's
    /// setting (HistoryRetention). The 10,000 this was is under a year for
    /// anyone visiting more than 27 new pages a day.
    static let maxHistoryEntries = 100_000
    static let recentEntriesLimit = 50
    static let cleanupInterval: TimeInterval = 24 * 60 * 60 // 24 hours
    static let launchCleanupDelay: TimeInterval = 60
}

/// FNV-1a over the UTF-8 bytes: the same every launch, unlike `hashValue`,
/// which is seeded randomly per process.
nonisolated private func fnv1a(_ string: String, offsetBasis: UInt64 = 0xcbf29ce484222325) -> UInt64 {
    var hash = offsetBasis
    for byte in string.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x100000001b3
    }
    return hash
}

// MARK: - Data Models

/// History entry for UI display
nonisolated struct HistoryEntryData: Identifiable, Equatable, Sendable {
    let id: UUID
    let url: String
    let title: String
    let visitedAt: Date
    let visitCount: Int
    /// Its visits, each counting half as much a month on, as of when it was
    /// read: only for the command palette's (see `Frecency`), 0 otherwise.
    var frecency: Double = 0

    init(id: UUID = UUID(), url: String, title: String, visitedAt: Date, visitCount: Int) {
        self.id = id
        self.url = url
        self.title = title
        self.visitedAt = visitedAt
        self.visitCount = visitCount
    }

    static func == (lhs: HistoryEntryData, rhs: HistoryEntryData) -> Bool {
        return lhs.url == rhs.url
    }
}

nonisolated extension HistoryEntryData {
    /// An ID derived from the URL, so it's the same every launch (history
    /// keeps one entry per URL).
    static func stableID(for url: String) -> UUID {
        let high = fnv1a(url)
        let low = fnv1a(url, offsetBasis: 0x84222325cbf29ce4)
        return withUnsafeBytes(of: (high, low)) { UUID(uuid: $0.load(as: uuid_t.self)) }
    }

    /// From a row of url, title, last_visited_at and visit_count.
    fileprivate init?(row: SQLiteRow) {
        guard let url = row.string(0), !url.isEmpty else { return nil }
        let title = row.string(1) ?? ""
        self.init(
            id: Self.stableID(for: url),
            url: url,
            title: title.isEmpty ? "Untitled" : title,
            visitedAt: row.date(2) ?? Date(),
            visitCount: row.int(3)
        )
    }
}

// MARK: - Frecency

/// How much something's been used lately: each use counts 1 when it
/// happens and half as much every half-life after.
///
/// Stored as each use's weight, `2^(time since epoch / half-life)`, added
/// up: a new use adds its weight, the sum orders and adds up in plain SQL
/// (no logarithms needed), and its value at a given time is the sum divided
/// by that time's weight. With a month's half-life the weights stay far from
/// overflowing for 80 years.
nonisolated enum Frecency {
    /// 2026-01-01 00:00 UTC
    static let epoch = Date(timeIntervalSinceReferenceDate: 788_918_400)
    /// Visits to a page
    static let visitHalfLife: TimeInterval = 30 * 24 * 60 * 60
    /// The palette's picks (`PalettePick`)
    static let pickHalfLife: TimeInterval = 60 * 24 * 60 * 60

    /// What a use at `date` adds.
    static func weight(at date: Date, halfLife: TimeInterval) -> Double {
        pow(2, date.timeIntervalSince(epoch) / halfLife)
    }

    /// A page's frecency from its visit count alone, the visits spread evenly
    /// from the first to the last, for pages from before it was kept.
    static func estimate(visits: Int, from firstVisit: Date, to lastVisit: Date) -> Double {
        let visits = Double(max(visits, 1))
        let last = weight(at: lastVisit, halfLife: visitHalfLife)
        let span = lastVisit.timeIntervalSince(firstVisit)
        guard visits > 1, span > 0 else { return visits * last }
        // The visits after the first, on average worth this much of the last
        let halfLives = span / visitHalfLife
        let averageWorth = (1 - pow(2, -halfLives)) / (halfLives * M_LN2)
        return last * (1 + (visits - 1) * averageWorth)
    }
}

// MARK: - Palette Picks

/// Something picked in the command palette with text typed: which row
/// (`target`), for what (`input`, `FuzzySearch.Query.text`), and how much
/// lately (`uses`, see `Frecency`). The palette ranks a target higher for
/// that text and what starts it; kept in the profile's history database.
nonisolated struct PalettePick: Sendable, Equatable {
    let input: String
    /// `target(forURL:)` or `target(forSavedTab:)`
    let target: String
    /// Where it leads, and what it's called, for a target the palette has
    /// no other row for (an earlier search, say)
    var url: String
    var title: String
    /// Its uses' weights added up (see `Frecency`)
    var uses: Double
    var lastUsedAt: Date

    /// Picks worn down to fewer uses than this are removed
    static let leastUses = 0.05
    /// The most kept; the least used beyond it are removed
    static let limit = 1_000

    /// Its uses now, each counting less as it ages.
    func uses(at date: Date) -> Double {
        uses / Frecency.weight(at: date, halfLife: Frecency.pickHalfLife)
    }

    /// An address, without scheme and "www." (`URLUtilities.cleanURL`),
    /// lowercased: what rows leading to the same page share.
    static func target(forURL url: String) -> String {
        URLUtilities.cleanURL(url).lowercased()
    }

    /// A saved tab or pinned site, wherever it leads.
    static func target(forSavedTab id: UUID) -> String {
        "tab:" + id.uuidString
    }
}

/// What the command palette ranks from a profile's history for what's
/// typed (`HistoryManager.paletteCandidates(for:)`).
nonisolated struct PaletteHistory: Sendable {
    /// A host the text starts, with its pages' frecency together.
    struct Site: Sendable {
        let host: String
        let frecency: Double
    }

    /// Pages matching the text, with their frecency
    var pages: [HistoryEntryData] = []
    /// For text that can start a host name, the hosts it starts, most used first
    var sites: [Site] = []
}
