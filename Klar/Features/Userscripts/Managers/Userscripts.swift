import AppKit
import WebKit

/// Userscripts (`Userscript`): added with `klar userscript add`, listed in
/// Settings › General with a switch each, and run in every tab that isn't
/// private, whatever the Command Line setting.
///
/// Kept in `Application Support/Klar/Userscripts`: `userscripts.json` (each
/// script's header and whether it's on), `<id>.user.js` (its source) and
/// `<id>.values.json` (what it keeps with `GM_setValue`, as JSON text by
/// key, at most a megabyte).
///
/// Each enabled script is one `WKUserScript`, the same object in every
/// non-private configuration's controller (`install(on:)`, from
/// `WebViewConfiguration.createConfiguration`), which checks the page's
/// address itself. A change (added, removed, switched, a value kept)
/// replaces it in every controller (`_removeUserScript:`), so it applies
/// from each page's next load. A script granted storage runs in a content
/// world of its own, where its values reach Klar through a script message
/// handler that only that world has; a page can't reach it.
@MainActor
final class Userscripts: NSObject, ObservableObject, WKScriptMessageHandler {
    static let shared = Userscripts()

    /// The most a script keeps with `GM_setValue`, in characters of JSON
    static let maxValuesSize = 1 << 20

    @Published private(set) var scripts: [Userscript] = []

    private var sources: [String: String] = [:]
    private var values: [String: [String: String]] = [:]
    /// Each enabled script's `WKUserScript`, as every controller has it
    private var built: [String: WKUserScript] = [:]
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()
    private var isLoaded = false
    private var pendingRebuilds: Set<String> = []
    private var rebuildTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?

    static let handlerName = "klarUserscript"
    private static let worldPrefix = "klar-userscript-"

    private override init() {}

    static var folder: URL {
        CommandLineProtocol.supportFolder.appendingPathComponent("Userscripts", isDirectory: true)
    }

    private static var indexFile: URL { folder.appendingPathComponent("userscripts.json") }
    private static func sourceFile(_ id: String) -> URL { folder.appendingPathComponent(id + ".user.js") }
    private static func valuesFile(_ id: String) -> URL { folder.appendingPathComponent(id + ".values.json") }

    // MARK: - Pages

    /// A new configuration for a tab that isn't private: it runs the
    /// enabled scripts, and gets later changes
    func install(on configuration: WKWebViewConfiguration) {
        loadIfNeeded()
        let controller = configuration.userContentController
        controllers.add(controller)
        for script in scripts where script.enabled {
            guard let userScript = built[script.id] else { continue }
            if script.usesStorage, script.isolated { addHandler(to: controller, for: script) }
            controller.addUserScript(userScript)
        }
    }

    private func addHandler(to controller: WKUserContentController, for script: Userscript) {
        let world = Self.world(of: script)
        controller.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: world)
        controller.add(self, contentWorld: world, name: Self.handlerName)
    }

    private static func world(of script: Userscript) -> WKContentWorld {
        script.isolated ? .world(name: worldPrefix + script.id) : .page
    }

    /// The script's `WKUserScript` with its values as they are now
    private func build(_ script: Userscript) -> WKUserScript? {
        guard let source = sources[script.id] else { return nil }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let code = script.injectedSource(source, values: values[script.id] ?? [:], handler: Self.handlerName, klarVersion: version)
        let time: WKUserScriptInjectionTime = script.runAt == .documentStart ? .atDocumentStart : .atDocumentEnd
        return WKUserScript(source: code, injectionTime: time, forMainFrameOnly: script.noFrames, in: Self.world(of: script))
    }

    /// Puts the script's current version in every controller, or takes it
    /// out when it's off or gone
    private func rebuild(_ id: String) {
        let remove = NSSelectorFromString("_removeUserScript:")
        let old = built.removeValue(forKey: id)
        let script = scripts.first { $0.id == id }
        let new = script.flatMap { $0.enabled ? build($0) : nil }
        if let new { built[id] = new }
        for controller in controllers.allObjects {
            if let old, controller.responds(to: remove) {
                controller.perform(remove, with: old)
            }
            if let new, let script {
                if script.usesStorage, script.isolated { addHandler(to: controller, for: script) }
                controller.addUserScript(new)
            }
        }
    }

    // MARK: - Changing them

    /// Adds a script, or a new version of one added before (same name and
    /// namespace), keeping whether it's on and what it kept
    @discardableResult
    func add(source: String, sourceURL: String?, enabled: Bool) throws -> (script: Userscript, replaced: Bool) {
        loadIfNeeded()
        var script = try Userscript.parse(source, sourceURL: sourceURL)
        let existing = scripts.firstIndex { $0.id == script.id }
        if let existing {
            script.addedAt = scripts[existing].addedAt
            script.enabled = scripts[existing].enabled
            script.sourceURL = sourceURL ?? scripts[existing].sourceURL
        } else {
            script.enabled = enabled
        }
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data(source.utf8).write(to: Self.sourceFile(script.id), options: .atomic)
        sources[script.id] = source
        if let existing { scripts[existing] = script } else { scripts.append(script) }
        try saveIndex()
        rebuild(script.id)
        return (script, existing != nil)
    }

    func remove(_ id: String) throws {
        loadIfNeeded()
        guard let index = scripts.firstIndex(where: { $0.id == id }) else { return }
        scripts.remove(at: index)
        sources.removeValue(forKey: id)
        values.removeValue(forKey: id)
        try saveIndex()
        try? FileManager.default.removeItem(at: Self.sourceFile(id))
        try? FileManager.default.removeItem(at: Self.valuesFile(id))
        rebuild(id)
    }

    func setEnabled(_ enabled: Bool, for id: String) throws {
        loadIfNeeded()
        guard let index = scripts.firstIndex(where: { $0.id == id }), scripts[index].enabled != enabled else { return }
        scripts[index].enabled = enabled
        try saveIndex()
        rebuild(id)
    }

    /// A script by its ID, or its name, ignoring case
    func script(named name: String) -> Userscript? {
        loadIfNeeded()
        let lower = name.lowercased()
        return scripts.first { $0.id == lower } ?? scripts.first { $0.name.lowercased() == lower }
    }

    func source(of id: String) -> String? {
        loadIfNeeded()
        return sources[id]
    }

    func file(of id: String) -> URL {
        Self.sourceFile(id)
    }

    // MARK: - Values

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // The world says which script it is: a page, or another script,
        // can't post for one
        let worldName = message.world.name ?? ""
        guard worldName.hasPrefix(Self.worldPrefix),
              let script = scripts.first(where: { $0.id == String(worldName.dropFirst(Self.worldPrefix.count)) }),
              script.isolated, script.usesStorage, !(message.webView?.configuration.websiteDataStore.isPersistent == false),
              let body = message.body as? [String: Any], let key = body["key"] as? String, key.count <= 500 else { return }
        var kept = values[script.id] ?? [:]
        switch body["op"] as? String {
        case "set":
            guard let text = body["value"] as? String,
                  (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) != nil else { return }
            kept[key] = text
            let size = kept.reduce(0) { $0 + $1.key.count + $1.value.count }
            guard size <= Self.maxValuesSize else {
                logWarning(.general, "Userscript \(script.id) keeps more than a megabyte: \(key) wasn't kept")
                return
            }
        case "delete":
            kept.removeValue(forKey: key)
        default:
            return
        }
        values[script.id] = kept
        scheduleSave(of: script.id)
    }

    /// Kept a second later, and the script rebuilt so new documents get the
    /// values (the document that set them has them already)
    private func scheduleSave(of id: String) {
        pendingRebuilds.insert(id)
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            for id in self.pendingRebuilds {
                self.saveValues(of: id)
                self.rebuild(id)
            }
            self.pendingRebuilds = []
        }
    }

    private func saveValues(of id: String) {
        let kept = values[id] ?? [:]
        do {
            if kept.isEmpty {
                try? FileManager.default.removeItem(at: Self.valuesFile(id))
                return
            }
            let data = try JSONSerialization.data(withJSONObject: kept, options: [.sortedKeys])
            try data.write(to: Self.valuesFile(id), options: .atomic)
        } catch {
            logError(.general, "Couldn't keep userscript \(id)'s values: \(error.localizedDescription)")
        }
    }

    // MARK: - Files

    /// Reads the scripts from disk, once (Settings, the first tab)
    func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true
        guard let data = try? Data(contentsOf: Self.indexFile) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let loaded = try? decoder.decode([Userscript].self, from: data) else {
            logError(.general, "Couldn't read \(Self.indexFile.path)")
            return
        }
        for script in loaded {
            guard let source = try? String(contentsOf: Self.sourceFile(script.id), encoding: .utf8) else { continue }
            scripts.append(script)
            sources[script.id] = source
            if let data = try? Data(contentsOf: Self.valuesFile(script.id)),
               let kept = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                values[script.id] = kept
            }
            if script.enabled, let userScript = build(script) { built[script.id] = userScript }
        }
    }

    private func saveIndex() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try encoder.encode(scripts).write(to: Self.indexFile, options: .atomic)
    }
}
