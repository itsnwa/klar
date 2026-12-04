import UniformTypeIdentifiers
import WebKit

/// Chrome's sandboxed extension pages (the manifest's `sandbox.pages`),
/// which WebKit loads as ordinary extension pages: in the extension's
/// origin, with its APIs, under its page policy, where `eval` and the
/// workers such a page makes fail (ChatGPT runs the code it writes in one,
/// in a worker made from a `blob:` URL, with `eval`).
///
/// In the views Klar makes for extension pages (offscreen documents, side
/// panels, popup windows: `ExtensionBrowserBridge.configurationForHostedPage`)
/// Klar serves them from a scheme of its own, as Chrome does: an origin of
/// their own (opaque, from the policy's `sandbox` directive) without the
/// extension's APIs, under the manifest's sandbox policy, translated for
/// WebKit (`webKitPolicy`). `klar-compat.js` points iframes of those pages
/// here (`klarSandboxPages`, set by a user script in those views). Tabs and
/// action popups are WebKit's own views and keep loading them as before.
final class ExtensionSandboxPages: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "klar-extension-sandbox"
    /// Chrome's policy for sandboxed pages when the manifest gives none
    nonisolated static let defaultPolicy =
        "sandbox allow-scripts allow-forms allow-popups allow-modals; script-src 'self' 'unsafe-inline' 'unsafe-eval'; child-src 'self';"

    let extensionID: String
    private let folder: URL
    private let pages: Set<String>
    private let policy: String

    /// Nil for an extension without sandboxed pages, or one Klar doesn't know.
    init?(context: WKWebExtensionContext) {
        let manifest = context.webExtension.manifest
        let pages = ((manifest["sandbox"] as? [String: Any])?["pages"] as? [String] ?? [])
            .map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 }
        guard !pages.isEmpty, let record = ExtensionManager.shared.record(for: context.uniqueIdentifier) else { return nil }
        extensionID = context.uniqueIdentifier
        folder = record.folderURL.standardizedFileURL.resolvingSymlinksInPath()
        self.pages = Set(pages)
        let declared = (manifest["content_security_policy"] as? [String: Any])?["sandbox"] as? String
        policy = Self.webKitPolicy(from: declared)
        super.init()
    }

    /// What pages in these views read to find the scheme: its base address
    /// for this extension
    var baseAddress: String { "\(Self.scheme)://\(extensionID)/" }

    /// A user script telling pages in these views where sandboxed pages are served
    var announcement: WKUserScript {
        let address = String(data: try! JSONEncoder().encode(baseAddress), encoding: .utf8)!
        return WKUserScript(
            source: "Object.defineProperty(globalThis, 'klarSandboxPages', { value: \(address) });",
            injectionTime: .atDocumentStart, forMainFrameOnly: false
        )
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.host == extensionID, task.request.httpMethod ?? "GET" == "GET",
              let relativePath = url.path.removingPercentEncoding.map({ String($0.drop { $0 == "/" }) }) else {
            return task.didFailWithError(URLError(.badURL))
        }
        let file = folder.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        let isPage = ["html", "htm"].contains(file.pathExtension.lowercased())
        // A document only for a sandboxed page; any of the extension's own
        // files for what such a page loads
        guard file.path.hasPrefix(folder.path + "/"), !isPage || pages.contains(relativePath),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let data = try? Data(contentsOf: file) else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }
        var headers = ["Content-Type": Self.mimeType(of: file), "Cache-Control": "no-cache",
                       // The page's origin is opaque: its module scripts are cross-origin
                       "Access-Control-Allow-Origin": "*"]
        if isPage { headers["Content-Security-Policy"] = policy }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            return task.didFailWithError(URLError(.cannotParseResponse))
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    private static func mimeType(of file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "html", "htm": "text/html; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "json": "application/json"
        case "wasm": "application/wasm"
        default: UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    // MARK: - Policy

    /// The manifest's sandbox policy as WebKit enforces it in an extension's
    /// views, where it ignores `'unsafe-eval'` but leaves `eval` allowed
    /// without a `script-src` or `default-src`, and where any `worker-src`
    /// stops `blob:` workers while `child-src` doesn't. Where the policy
    /// allows `eval`, `script-src` becomes `script-src-elem` and
    /// `script-src-attr` and `default-src` each fetch directive it stood for;
    /// `worker-src` is always given as `child-src`, frames keeping theirs in
    /// `frame-src`. The page is always sandboxed, into an opaque origin.
    nonisolated static func webKitPolicy(from declared: String?) -> String {
        var names: [String] = []
        var values: [String: String] = [:]
        for part in (declared ?? defaultPolicy).split(separator: ";") {
            let tokens = part.split(whereSeparator: \.isWhitespace)
            guard let first = tokens.first else { continue }
            let name = first.lowercased()
            guard values[name] == nil else { continue }
            names.append(name)
            values[name] = tokens.dropFirst().joined(separator: " ")
        }
        let defaultSource = values["default-src"]
        let scriptSource = values["script-src"] ?? defaultSource
        let allowsEval = scriptSource.map { $0.contains("'unsafe-eval'") } ?? true
        let evalKeywords: Set<String> = ["'unsafe-eval'", "'wasm-unsafe-eval'"]
        func withoutEval(_ source: String?) -> String? {
            source.map { source in
                let kept = source.split(separator: " ").map(String.init).filter { !evalKeywords.contains($0) }
                return kept.isEmpty ? "'none'" : kept.joined(separator: " ")
            }
        }
        let scripts = withoutEval(scriptSource)

        var policy: [(String, String)] = []
        func add(_ name: String, _ value: String?) {
            guard let value, !policy.contains(where: { $0.0 == name }) else { return }
            policy.append((name, value))
        }
        add("sandbox", values["sandbox"] ?? "allow-scripts")
        let handled: Set<String> = ["sandbox", "default-src", "script-src", "worker-src", "child-src", "frame-src"]
        for name in names where !handled.contains(name) {
            add(name, values[name])
        }
        if allowsEval {
            add("script-src-elem", scripts)
            add("script-src-attr", scripts)
            for name in ["connect-src", "font-src", "img-src", "manifest-src", "media-src", "object-src", "style-src"] {
                add(name, withoutEval(defaultSource))
            }
        } else {
            add("default-src", defaultSource)
            add("script-src", values["script-src"])
        }
        // Workers fall back from worker-src to child-src, then to the scripts'
        add("frame-src", values["frame-src"] ?? values["child-src"] ?? withoutEval(defaultSource))
        add("child-src", values["worker-src"] ?? values["child-src"] ?? scripts)
        return policy.map { $0.1.isEmpty ? $0.0 : "\($0.0) \($0.1)" }.joined(separator: "; ")
    }
}
