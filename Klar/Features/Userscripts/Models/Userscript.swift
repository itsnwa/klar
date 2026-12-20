import Foundation

/// A userscript: JavaScript with a Greasemonkey-style header, which Klar
/// runs in the pages it matches (`Userscripts`).
///
///     // ==UserScript==
///     // @name        Wider articles
///     // @namespace   example
///     // @match       https://news.example.com/*
///     // @run-at      document-end
///     // @grant       GM_addStyle
///     // ==/UserScript==
///
/// Headers: `@name` (needed), `@namespace`, `@version`, `@description`,
/// `@match` and `@exclude-match` (Chrome's match patterns), `@include` and
/// `@exclude` (globs with `*`, or `/regular expressions/`), `@run-at`
/// (`document-start`, `document-end`, or `document-idle`, the default),
/// `@noframes`, `@inject-into` (`page` or `content`) and `@grant`. Only
/// web pages (http and https) are matched, never private tabs. A script
/// that's granted Greasemonkey's storage (`GM_setValue`…) runs in a content
/// world of its own, out of the page's reach, so the page can't read or
/// change what it keeps; others run in the page's world, as with
/// `@grant none`, unless `@inject-into content`.
nonisolated struct Userscript: Codable, Identifiable, Sendable, Equatable {
    enum RunAt: String, Codable, Sendable {
        case documentStart = "document-start"
        case documentEnd = "document-end"
        case documentIdle = "document-idle"
    }

    /// Its file's name, from its name; the same for a script added again
    let id: String
    var name: String
    var namespace: String
    var version: String
    var description: String
    var matches: [String]
    var excludeMatches: [String]
    var includes: [String]
    var excludes: [String]
    var runAt: RunAt
    var noFrames: Bool
    /// In a content world of its own rather than the page's
    var isolated: Bool
    var grants: [String]
    var enabled: Bool
    var addedAt: Date
    var updatedAt: Date
    /// Where it was added from, if from the web
    var sourceURL: String?

    /// Where it runs, for a line in a list
    var matchSummary: String {
        let patterns = matches + includes
        guard let first = patterns.first else { return "no pages" }
        return patterns.count == 1 ? first : "\(first) and \(patterns.count - 1) more"
    }

    var usesStorage: Bool {
        grants.contains { Self.storageGrants.contains($0) }
    }

    static let storageGrants: Set<String> = [
        "GM_setValue", "GM_getValue", "GM_deleteValue", "GM_listValues",
        "GM.setValue", "GM.getValue", "GM.deleteValue", "GM.listValues",
    ]

    /// The grants Klar has: others are left out, and the script told so
    static let supportedGrants: Set<String> = storageGrants.union([
        "none", "GM_addStyle", "GM_info", "GM.info", "unsafeWindow", "GM.addStyle",
    ])

    // MARK: - Reading a script

    /// The script's header, as a new script (its ID from its name)
    static func parse(_ source: String, sourceURL: String? = nil) throws -> Userscript {
        guard let start = source.range(of: "==UserScript=="),
              let end = source.range(of: "==/UserScript==", range: start.upperBound..<source.endIndex) else {
            throw CommandLineError.usage(
                "That isn't a userscript: it has no // ==UserScript== header.",
                remedy: "Start it with // ==UserScript==, // @name …, // @match https://example.com/*, // ==/UserScript==.")
        }
        var values: [String: [String]] = [:]
        for line in source[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
            var text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("//") else { continue }
            text = text.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("@") else { continue }
            let parts = text.dropFirst().split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let key = parts.first.map(String.init) else { continue }
            let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            values[key, default: []].append(value)
        }
        guard let name = values["name"]?.first, !name.isEmpty else {
            throw CommandLineError.usage("The userscript has no @name.", remedy: "Add // @name … to its header.")
        }
        let matches = values["match"] ?? []
        let includes = values["include"] ?? []
        guard !(matches + includes).isEmpty else {
            throw CommandLineError.usage("“\(name)” names no pages to run in.",
                                         remedy: "Add // @match https://example.com/* (or @include) to its header.")
        }
        let excludeMatches = values["exclude-match"] ?? []
        for pattern in matches + excludeMatches where !isMatchPattern(pattern) {
            throw CommandLineError.usage("“\(pattern)” isn't a match pattern.",
                                         remedy: "Write one as scheme://host/path, with * for any part: https://*.example.com/*.")
        }
        for pattern in includes + (values["exclude"] ?? []) where pattern.hasPrefix("/") && pattern.hasSuffix("/") && pattern.count > 2 {
            guard (try? NSRegularExpression(pattern: String(pattern.dropFirst().dropLast()))) != nil else {
                throw CommandLineError.usage("“\(pattern)” isn't a regular expression.")
            }
        }
        let runAt = (values["run-at"]?.first).flatMap { RunAt(rawValue: $0 == "document-body" ? "document-end" : $0) } ?? .documentIdle
        let grants = (values["grant"] ?? []).filter { !$0.isEmpty }
        let injectInto = values["inject-into"]?.first?.lowercased()
        let usesStorage = grants.contains { storageGrants.contains($0) }
        let namespace = values["namespace"]?.first ?? ""
        let id = fileName(namespace.isEmpty ? name : name + "-" + namespace)
        guard !id.isEmpty else { throw CommandLineError.usage("“\(name)” can't name a userscript's file.") }
        let now = Date()
        return Userscript(
            id: id, name: name, namespace: namespace, version: values["version"]?.first ?? "",
            description: values["description"]?.first ?? "",
            matches: matches, excludeMatches: excludeMatches, includes: includes, excludes: values["exclude"] ?? [],
            runAt: runAt, noFrames: values["noframes"] != nil,
            isolated: injectInto == "content" || (usesStorage && injectInto != "page"),
            grants: grants, enabled: true, addedAt: now, updatedAt: now, sourceURL: sourceURL)
    }

    /// Chrome's match pattern: `<all_urls>`, or scheme://host/path with `*`
    static func isMatchPattern(_ pattern: String) -> Bool {
        pattern == "<all_urls>"
            || pattern.range(of: #"^(\*|https?|file)://(\*|\*\.[^/*]+|[^/*]+)/.*$"#, options: .regularExpression) != nil
    }

    private static func fileName(_ name: String) -> String {
        let cleaned = String(name.lowercased().unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "-"
        })
        return String(cleaned.split(separator: "-").joined(separator: "-").prefix(60))
    }

    // MARK: - What runs in a page

    /// The script as the page gets it: run only on a web page it matches,
    /// when its `@run-at` says, with Greasemonkey's API around it and
    /// `values` (what it keeps, as JSON text by key) as it was when the
    /// document loaded. Its errors go to the page's console.
    func injectedSource(_ source: String, values: [String: String], handler: String, klarVersion: String) -> String {
        func json(_ value: Any) -> String {
            (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "null"
        }
        let snapshot = "{" + values.sorted { $0.key < $1.key }.map { json($0.key) + ":" + $0.value }.joined(separator: ",") + "}"
        let info: [String: Any] = [
            "scriptHandler": "Klar", "version": klarVersion,
            "script": ["name": name, "namespace": namespace, "version": version, "description": description,
                       "matches": matches, "includes": includes, "excludes": excludes, "excludeMatches": excludeMatches,
                       "runAt": runAt.rawValue, "grant": grants, "noframes": noFrames] as [String: Any],
        ]
        let start: String = switch runAt {
        case .documentStart, .documentEnd: "run();"
        case .documentIdle: "if (document.readyState === 'loading') addEventListener('DOMContentLoaded', () => setTimeout(run), { once: true }); else setTimeout(run);"
        }
        return """
        (() => {
        if (!/^https?:$/.test(location.protocol)) return;
        const escape = (text) => text.replace(/[.+?^${}()|[\\]\\\\]/g, '\\\\$&');
        const glob = (pattern) => pattern.length > 2 && pattern.startsWith('/') && pattern.endsWith('/')
          ? new RegExp(pattern.slice(1, -1), 'i') : new RegExp('^' + pattern.split('*').map(escape).join('.*') + '$', 'i');
        const matchPattern = (pattern) => {
          if (pattern === '<all_urls>') return /^https?:\\/\\//;
          const parts = /^(\\*|https?|file):\\/\\/(\\*|\\*\\.[^/*]+|[^/*]+)(\\/.*)$/.exec(pattern);
          if (!parts) return /$^/;
          const scheme = parts[1] === '*' ? 'https?' : parts[1];
          const host = parts[2] === '*' ? '[^/]*' : parts[2].startsWith('*.') ? '(?:[^/]*\\\\.)?' + escape(parts[2].slice(2)) : escape(parts[2]);
          return new RegExp('^' + scheme + ':\\\\/\\\\/' + host + '(?::\\\\d+)?' + parts[3].split('*').map(escape).join('.*') + '$', 'i');
        };
        const address = location.href.split('#')[0];
        const any = (patterns, make) => patterns.some((pattern) => make(pattern).test(address));
        if (!any(\(json(matches)), matchPattern) && !any(\(json(includes)), glob)) return;
        if (any(\(json(excludeMatches)), matchPattern) || any(\(json(excludes)), glob)) return;
        const values = \(snapshot);
        const post = (message) => { try { globalThis.webkit.messageHandlers[\(json(handler))].postMessage(message); } catch {} };
        const GM_info = \(json(info));
        const GM_getValue = (key, fallback) => Object.prototype.hasOwnProperty.call(values, String(key)) ? values[String(key)] : fallback;
        const GM_setValue = (key, value) => {
          const text = JSON.stringify(value);
          if (text === undefined) return;
          values[String(key)] = JSON.parse(text);
          post({ op: 'set', key: String(key), value: text });
        };
        const GM_deleteValue = (key) => { delete values[String(key)]; post({ op: 'delete', key: String(key) }); };
        const GM_listValues = () => Object.keys(values);
        const GM_addStyle = (css) => {
          const style = document.createElement('style');
          style.textContent = String(css);
          (document.head || document.documentElement).appendChild(style);
          return style;
        };
        const unsafeWindow = window;
        const GM = {
          info: GM_info,
          getValue: async (key, fallback) => GM_getValue(key, fallback),
          setValue: async (key, value) => GM_setValue(key, value),
          deleteValue: async (key) => GM_deleteValue(key),
          listValues: async () => GM_listValues(),
          addStyle: async (css) => GM_addStyle(css),
        };
        const run = async () => {
        try {
        \(source)
        } catch (error) { console.error('Userscript ' + \(json(name)) + ':', error); }
        };
        \(start)
        })();
        """
    }
}
