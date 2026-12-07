import Foundation

/// How well what's typed fits a tab, history entry or Reading List item: a
/// match from 0 to 1, by where each word typed is found (see `Tier`).
///
/// Text is compared without case or accents. A candidate's fields are
/// prepared once, when it's indexed, and a query once per search, so
/// matching a candidate allocates nothing unless it looks for a typo.
nonisolated enum FuzzySearch {

    /// What a word typed scores by where it's found, best first. A query's
    /// match is its words' average, and every word has to be found.
    enum Tier {
        /// The address without scheme and "www." starts with it: the host
        /// typed ("you" → youtube.com), or more of the address.
        static let addressPrefix = 1.0
        static let titlePrefix = 0.9
        /// A part of the host other than its top-level domain
        /// ("google" → mail.google.com)
        static let hostPart = 0.85
        static let titleWord = 0.8
        static let pathPart = 0.65
        static let folderWord = 0.6
        /// Within a word, from `minimumInsideLength` characters typed
        static let insideTitle = 0.5
        static let insideAddress = 0.4
        static let insideFolder = 0.35
        /// A title word or host part a letter or two away, from
        /// `minimumTypoLength` characters typed
        static let typo = 0.3
    }

    /// Shorter words typed only match where a word starts: a letter or two
    /// is inside almost everything.
    static let minimumInsideLength = 3
    static let minimumTypoLength = 4

    /// Text as it's compared: lowercased, without accents.
    static func normalize(_ text: String) -> String {
        var folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        folded.makeContiguousUTF8()
        return folded
    }

    // MARK: - Query

    /// What was typed, prepared for matching.
    struct Query: Sendable {
        /// The words typed, normalized, one space apart: what an earlier
        /// pick's input is compared with (`PalettePick`).
        let text: String
        fileprivate let terms: [Term]
        /// The text as the start of a host name ("you", "github.co"), for a
        /// single word that can be one.
        let hostPrefix: String?

        /// The words typed, normalized
        var words: [String] { terms.map(\.text) }

        /// Nil for text with no words. A scheme or "www." in front of a word
        /// is left out, as addresses are matched without them.
        init?(_ searchText: String) {
            let words = FuzzySearch.normalize(searchText)
                .split(whereSeparator: \.isWhitespace)
                .map { FuzzySearch.withoutSchemeAndWWW(String($0)) }
                .filter { !$0.isEmpty }
            guard !words.isEmpty else { return nil }
            terms = words.map(Term.init)
            text = words.joined(separator: " ")
            hostPrefix = words.count == 1 && FuzzySearch.canStartHost(words[0]) ? words[0] : nil
        }
    }

    // MARK: - Candidate

    /// A tab's, history entry's or Reading List item's title, address and
    /// folder path, prepared for matching.
    struct Candidate: Sendable {
        fileprivate let title: Field
        /// The address without scheme, "www.", query and fragment
        fileprivate let address: String
        /// The host's parts but its top-level domain
        fileprivate let hostParts: [String]
        fileprivate let pathParts: [String]
        fileprivate let folder: Field?
        /// The host without "www." and port, normalized: what a site's
        /// pages share.
        let host: String

        init(displayTitle: String, url: String, breadcrumb: String?) {
            title = Field(FuzzySearch.normalize(displayTitle))

            let cleaned = FuzzySearch.normalize(URLUtilities.cleanURL(url))
            var address = String(cleaned.prefix { $0 != "?" && $0 != "#" })
            address.makeContiguousUTF8()
            self.address = address

            let hostEnd = address.firstIndex(of: "/") ?? address.endIndex
            let hostAndPort = address[..<hostEnd]
            var host = String(hostAndPort.prefix { $0 != ":" })
            host.makeContiguousUTF8()
            self.host = host
            var hostParts = host.split(whereSeparator: { $0 == "." || $0 == "-" }).map(String.init)
            if hostParts.count > 1 {
                hostParts.removeLast()
            }
            self.hostParts = hostParts
            pathParts = FuzzySearch.words(in: address[hostEnd...])

            if let breadcrumb, !breadcrumb.isEmpty {
                folder = Field(FuzzySearch.normalize(breadcrumb))
            } else {
                folder = nil
            }
        }
    }

    // MARK: - Matching

    /// How well the query fits the candidate, from 0 to 1; nil unless every
    /// word typed is found in it.
    static func match(_ query: Query, _ candidate: Candidate) -> Double? {
        var total = 0.0
        for term in query.terms {
            let score = score(term, in: candidate)
            guard score > 0 else { return nil }
            total += score
        }
        let match = total / Double(query.terms.count)
        // Words typed in the order the title starts with
        if query.terms.count > 1, match < Tier.titlePrefix, hasPrefix(candidate.title.text, query.text) {
            return Tier.titlePrefix
        }
        return match
    }

    /// The best place the word typed is found in, or 0.
    private static func score(_ term: Term, in candidate: Candidate) -> Double {
        let text = term.text
        if hasPrefix(candidate.address, text) {
            return Tier.addressPrefix
        }
        if hasPrefix(candidate.title.text, text) || candidate.title.words.first.map({ hasPrefix($0, text) }) == true {
            return Tier.titlePrefix
        }
        if candidate.hostParts.contains(where: { hasPrefix($0, text) }) {
            return Tier.hostPart
        }
        if candidate.title.words.contains(where: { hasPrefix($0, text) }) {
            return Tier.titleWord
        }
        if candidate.pathParts.contains(where: { hasPrefix($0, text) }) {
            return Tier.pathPart
        }
        if let folder = candidate.folder, folder.words.contains(where: { hasPrefix($0, text) }) {
            return Tier.folderWord
        }
        if term.length >= minimumInsideLength {
            if contains(candidate.title.text, text) {
                return Tier.insideTitle
            }
            if contains(candidate.address, text) {
                return Tier.insideAddress
            }
            if let folder = candidate.folder, contains(folder.text, text) {
                return Tier.insideFolder
            }
        }
        if term.length >= minimumTypoLength,
           isTypo(term, ofAnyOf: candidate.title.words) || isTypo(term, ofAnyOf: candidate.hostParts) {
            return Tier.typo
        }
        return 0
    }

    // MARK: - Prepared Text

    fileprivate struct Term: Sendable {
        let text: String
        /// In Characters
        let length: Int
        let isASCII: Bool

        init(_ text: String) {
            var text = text
            text.makeContiguousUTF8()
            self.text = text
            isASCII = text.utf8.allSatisfy { $0 < 0x80 }
            length = isASCII ? text.utf8.count : text.count
        }
    }

    /// Normalized text and its words.
    fileprivate struct Field: Sendable {
        let text: String
        /// Its letters and digits, split at everything else, then the
        /// space-separated pieces that have more in them ("node.js", "c++").
        let words: [String]

        init(_ normalizedText: String) {
            var text = normalizedText
            text.makeContiguousUTF8()
            self.text = text
            var words = FuzzySearch.words(in: text[...])
            for piece in text.split(whereSeparator: \.isWhitespace)
            where piece.contains(where: { !$0.isLetter && !$0.isNumber }) {
                var word = String(piece)
                word.makeContiguousUTF8()
                words.append(word)
            }
            self.words = words
        }
    }

    /// The runs of letters and digits.
    private static func words(in text: Substring) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { piece in
            var word = String(piece)
            word.makeContiguousUTF8()
            return word
        }
    }

    private static func withoutSchemeAndWWW(_ word: String) -> String {
        var word = word
        for scheme in ["https://", "http://"] where word.hasPrefix(scheme) {
            word.removeFirst(scheme.count)
            break
        }
        if word.hasPrefix("www.") {
            word.removeFirst(4)
        }
        return word
    }

    /// Whether a host name can start with the word: letters, digits, dots
    /// and hyphens, not starting with a dot or hyphen.
    private static func canStartHost(_ word: String) -> Bool {
        guard let first = word.utf8.first, first != UInt8(ascii: "."), first != UInt8(ascii: "-") else { return false }
        return word.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "."), UInt8(ascii: "-"):
                return true
            default:
                return false
            }
        }
    }

    // MARK: - Primitives

    /// Compared byte by byte: both sides are normalized the same way.
    private static func hasPrefix(_ text: String, _ prefix: String) -> Bool {
        text.utf8.starts(with: prefix.utf8)
    }

    private static func contains(_ text: String, _ part: String) -> Bool {
        let found: Bool?? = text.utf8.withContiguousStorageIfAvailable { textBytes in
            part.utf8.withContiguousStorageIfAvailable { partBytes in
                guard partBytes.count <= textBytes.count else { return false }
                guard let textBase = textBytes.baseAddress, let partBase = partBytes.baseAddress else {
                    return partBytes.isEmpty
                }
                return memmem(textBase, textBytes.count, partBase, partBytes.count) != nil
            }
        }
        return (found ?? nil) ?? text.contains(part)
    }

    /// Whether a word is the term with a letter or two wrong, missing, extra
    /// or swapped: one from four characters typed, two from seven. Compared
    /// with the word's start too, as the term may be part of it typed.
    private static func isTypo(_ term: Term, ofAnyOf words: [String]) -> Bool {
        let allowed = term.length >= 7 ? 2 : 1
        for word in words {
            if term.isASCII && word.utf8.allSatisfy({ $0 < 0x80 }) {
                let found: Bool?? = term.text.utf8.withContiguousStorageIfAvailable { termBytes in
                    word.utf8.withContiguousStorageIfAvailable { wordBytes in
                        isNear(termBytes, wordBytes, allowed: allowed)
                    }
                }
                if let found = found ?? nil {
                    if found { return true }
                    continue
                }
            }
            let termScalars = term.text.unicodeScalars.map(\.value)
            let wordScalars = word.unicodeScalars.map(\.value)
            let found = termScalars.withUnsafeBufferPointer { termBuffer in
                wordScalars.withUnsafeBufferPointer { wordBuffer in
                    isNear(termBuffer, wordBuffer, allowed: allowed)
                }
            }
            if found { return true }
        }
        return false
    }

    /// Whether the word, or its start as long as the term or a letter
    /// shorter (one left out) or longer (one extra), is within `allowed`
    /// edits of the term.
    private static func isNear<Element: Equatable>(_ term: UnsafeBufferPointer<Element>, _ word: UnsafeBufferPointer<Element>, allowed: Int) -> Bool {
        let termLength = term.count
        let wordLength = word.count
        guard termLength > 1, wordLength + allowed >= termLength else { return false }
        for length in (termLength - 1)...(termLength + 1) where length < wordLength {
            if editDistance(term, UnsafeBufferPointer(rebasing: word[0..<length])) <= allowed {
                return true
            }
        }
        return abs(wordLength - termLength) <= allowed && editDistance(term, word) <= allowed
    }

    /// The optimal string alignment distance: insertions, deletions,
    /// substitutions and swaps of neighbors, each counting one. Three rows of
    /// the matrix, on the stack.
    private static func editDistance<Element: Equatable>(_ first: UnsafeBufferPointer<Element>, _ second: UnsafeBufferPointer<Element>) -> Int {
        let firstCount = first.count
        let secondCount = second.count
        if firstCount == 0 { return secondCount }
        if secondCount == 0 { return firstCount }

        let rowLength = secondCount + 1
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: rowLength * 3) { buffer in
            var twoBefore = UnsafeMutableBufferPointer(rebasing: buffer[0..<rowLength])
            var previous = UnsafeMutableBufferPointer(rebasing: buffer[rowLength..<(rowLength * 2)])
            var current = UnsafeMutableBufferPointer(rebasing: buffer[(rowLength * 2)..<(rowLength * 3)])
            for column in 0...secondCount {
                previous[column] = column
                twoBefore[column] = column
            }
            for row in 1...firstCount {
                current[0] = row
                for column in 1...secondCount {
                    let cost = first[row - 1] == second[column - 1] ? 0 : 1
                    var distance = min(
                        previous[column] + 1,       // deletion
                        current[column - 1] + 1,    // insertion
                        previous[column - 1] + cost // substitution
                    )
                    if row > 1, column > 1, first[row - 1] == second[column - 2], first[row - 2] == second[column - 1] {
                        distance = min(distance, twoBefore[column - 2] + 1) // swap
                    }
                    current[column] = distance
                }
                (twoBefore, previous, current) = (previous, current, twoBefore)
            }
            return previous[secondCount]
        }
    }
}
