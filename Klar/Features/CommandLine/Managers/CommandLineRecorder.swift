import AppKit
import WebKit

/// What the page in a tab a program controls says and fetches, for
/// `klar console`, `klar errors` and `klar network`: kept from when control
/// starts (`CommandLineControl.takeControl`) until it ends, the last 1,000
/// of each.
///
/// - Console messages, uncaught errors and unhandled rejections come from a
///   script in the page's own world (a page's `console` is its world's):
///   each console method is wrapped in a Proxy, which still looks native to
///   the page, and `error` / `unhandledrejection` listeners. It posts to a
///   script message handler whose name is new each launch, and is added to
///   the tab's frames at once (`_addUserScriptImmediately:`) and to later
///   documents as they start; it's taken away when control ends
///   (`_removeUserScript:`). At most 100 messages a second.
/// - Requests come from WebKit's private resource load delegate
///   (`-[WKWebView _setResourceLoadDelegate:]`): each one the page makes,
///   with its type, status, MIME type and whether it failed. WebKit only
///   reports them to a web view that has one, so other tabs pay nothing.
///   Headers and bodies are left out, so cookies and tokens never reach
///   the command.
///
/// Web views that share a user content controller (a popup adopted as a
/// tab shares its opener's) get the script and handler once.
@MainActor
final class CommandLineRecorder {
    static let shared = CommandLineRecorder()

    static let keptEntries = 1_000

    private init() {}

    struct ConsoleEntry {
        let number: Int
        let time: Date
        /// console, error (uncaught) or rejection (unhandled)
        let kind: String
        /// log, info, warn, error, debug
        let level: String
        let text: String
        /// Where it came from: a script's address, line and column
        let source: String?
        let stack: String?
        /// The origin of the frame it came from, when it isn't the main frame
        let frame: String?

        var isError: Bool { kind != "console" }
    }

    final class NetworkEntry {
        let number: Int
        let loadID: UInt64
        let method: String
        var url: String
        let type: String
        let isMainFrame: Bool
        let startedAt: Date
        var status: Int?
        var mimeType: String?
        var size: Int64?
        var fromCache = false
        var finishedAt: Date?
        /// Numbered again as it finishes, for following (`since`)
        var finishNumber: Int?
        var error: String?
        var redirects: [String] = []

        init(number: Int, loadID: UInt64, method: String, url: String, type: String, isMainFrame: Bool, startedAt: Date) {
            self.number = number
            self.loadID = loadID
            self.method = method
            self.url = url
            self.type = type
            self.isMainFrame = isMainFrame
            self.startedAt = startedAt
        }

        var isFinished: Bool { finishedAt != nil }
    }

    final class TabRecord {
        let tabID: UUID
        let startedAt = Date()
        weak var webView: WKWebView?
        weak var controller: WKUserContentController?
        var console: [ConsoleEntry] = []
        var network: [NetworkEntry] = []
        var networkByLoad: [UInt64: NetworkEntry] = [:]
        let loadRelay: ResourceLoadRelay

        init(tabID: UUID) {
            self.tabID = tabID
            loadRelay = ResourceLoadRelay(tabID: tabID)
        }
    }

    private var records: [UUID: TabRecord] = [:]
    /// Numbers entries of both kinds, so a cursor (`since`) is one number
    private(set) var lastNumber = 0

    /// The newest number now: what a command started after
    var mark: Int { lastNumber }

    func record(for tabID: UUID) -> TabRecord? {
        records[tabID]
    }

    // MARK: - Starting and stopping

    /// Control of the tab has started: its page is recorded from now on
    func startRecording(_ tab: BrowserTab) {
        if records[tab.id] == nil {
            records[tab.id] = TabRecord(tabID: tab.id)
        }
        if let webView = TabWebViewCoordinator.coordinator(for: tab.id)?.webView {
            attach(webView, to: tab.id)
        }
    }

    /// A controlled tab's web view, as its coordinator sets it up or a
    /// command reaches it: recorded, if it isn't already
    func attach(_ webView: WKWebView, to tabID: UUID) {
        guard let record = records[tabID], record.webView !== webView else { return }
        detachWebView(of: record)
        record.webView = webView
        let setDelegate = NSSelectorFromString("_setResourceLoadDelegate:")
        if webView.responds(to: setDelegate) {
            webView.perform(setDelegate, with: record.loadRelay)
        }
        let controller = webView.configuration.userContentController
        record.controller = controller
        addScript(to: controller, for: tabID)
    }

    /// Control has ended: nothing more is recorded, and what was is let go
    func stopRecording(_ tabID: UUID) {
        guard let record = records.removeValue(forKey: tabID) else { return }
        detachWebView(of: record)
    }

    private func detachWebView(of record: TabRecord) {
        if let webView = record.webView {
            let getDelegate = NSSelectorFromString("_resourceLoadDelegate")
            let setDelegate = NSSelectorFromString("_setResourceLoadDelegate:")
            if webView.responds(to: setDelegate),
               webView.responds(to: getDelegate),
               webView.perform(getDelegate)?.takeUnretainedValue() === record.loadRelay {
                webView.perform(setDelegate, with: nil)
            }
        }
        if let controller = record.controller {
            removeScript(from: controller, for: record.tabID)
        }
        record.webView = nil
        record.controller = nil
    }

    // MARK: - The console script

    /// A controller with the script and handler, and the tabs using it
    private final class ControllerEntry {
        weak var controller: WKUserContentController?
        let script: WKUserScript
        var tabIDs: Set<UUID> = []

        init(controller: WKUserContentController, script: WKUserScript) {
            self.controller = controller
            self.script = script
        }
    }

    private var controllers: [ObjectIdentifier: ControllerEntry] = [:]
    /// Each script added marks the documents it hooks with its own number:
    /// a document hooked by an earlier one, whose handler has gone since,
    /// is hooked again
    private var scriptGeneration = 0
    private let relay = ConsoleRelay()

    /// New each launch, so a page can't look for it
    private let handlerName = "klar" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)

    private func addScript(to controller: WKUserContentController, for tabID: UUID) {
        let key = ObjectIdentifier(controller)
        if let entry = controllers[key], entry.controller === controller {
            entry.tabIDs.insert(tabID)
            return
        }
        scriptGeneration += 1
        let script = WKUserScript(source: consoleScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        controller.add(relay, contentWorld: .page, name: handlerName)
        let addNow = NSSelectorFromString("_addUserScriptImmediately:")
        if controller.responds(to: addNow) {
            controller.perform(addNow, with: script)
        } else {
            controller.addUserScript(script)
        }
        let entry = ControllerEntry(controller: controller, script: script)
        entry.tabIDs.insert(tabID)
        controllers[key] = entry
    }

    private func removeScript(from controller: WKUserContentController, for tabID: UUID) {
        let key = ObjectIdentifier(controller)
        guard let entry = controllers[key], entry.controller === controller else { return }
        entry.tabIDs.remove(tabID)
        guard entry.tabIDs.isEmpty else { return }
        controllers.removeValue(forKey: key)
        controller.removeScriptMessageHandler(forName: handlerName, contentWorld: .page)
        // Without it, the script stays for later documents, posting to a
        // handler that's gone (which it ignores)
        let remove = NSSelectorFromString("_removeUserScript:")
        if controller.responds(to: remove) {
            controller.perform(remove, with: entry.script)
        }
    }

    // MARK: - Receiving

    fileprivate func received(_ message: WKScriptMessage) {
        guard let webView = message.webView,
              let record = records.values.first(where: { $0.webView === webView }),
              let body = message.body as? [String: Any] else { return }
        let frame: String? = message.frameInfo.isMainFrame ? nil : Self.origin(message.frameInfo.securityOrigin)
        lastNumber += 1
        let entry = ConsoleEntry(number: lastNumber, time: Date(),
                                 kind: Self.string(body["kind"], 20) ?? "console",
                                 level: Self.string(body["level"], 20) ?? "log",
                                 text: Self.string(body["text"], 4_000) ?? "",
                                 source: Self.string(body["source"], 300),
                                 stack: Self.string(body["stack"], 4_000),
                                 frame: frame)
        record.console.append(entry)
        if record.console.count > Self.keptEntries {
            record.console.removeFirst(record.console.count - Self.keptEntries)
        }
    }

    fileprivate func requestSent(_ tabID: UUID, info: NSObject, request: URLRequest) {
        guard let record = records[tabID], let loadID = Self.loadID(of: info) else { return }
        lastNumber += 1
        let typeNumber = (info.value(forKey: "resourceType") as? NSNumber)?.intValue ?? -1
        let entry = NetworkEntry(number: lastNumber, loadID: loadID,
                                 method: (info.value(forKey: "originalHTTPMethod") as? String) ?? request.httpMethod ?? "GET",
                                 url: String((request.url?.absoluteString ?? "").prefix(2_000)),
                                 type: Self.resourceTypes[typeNumber] ?? "other",
                                 isMainFrame: info.value(forKey: "parentFrame") == nil,
                                 startedAt: (info.value(forKey: "eventTimestamp") as? Date) ?? Date())
        record.network.append(entry)
        record.networkByLoad[loadID] = entry
        if record.network.count > Self.keptEntries {
            for old in record.network.prefix(record.network.count - Self.keptEntries) {
                record.networkByLoad.removeValue(forKey: old.loadID)
            }
            record.network.removeFirst(record.network.count - Self.keptEntries)
        }
    }

    fileprivate func redirected(_ tabID: UUID, info: NSObject, to request: URLRequest) {
        guard let entry = entry(tabID, info) else { return }
        entry.redirects.append(entry.url)
        entry.url = String((request.url?.absoluteString ?? entry.url).prefix(2_000))
    }

    fileprivate func responded(_ tabID: UUID, info: NSObject, response: URLResponse) {
        guard let entry = entry(tabID, info) else { return }
        apply(response, to: entry)
        entry.fromCache = (info.value(forKey: "loadedFromCache") as? Bool) ?? false
    }

    fileprivate func completed(_ tabID: UUID, info: NSObject, error: NSError?, response: URLResponse?) {
        guard let entry = entry(tabID, info) else { return }
        if let response { apply(response, to: entry) }
        lastNumber += 1
        entry.finishNumber = lastNumber
        entry.finishedAt = (info.value(forKey: "eventTimestamp") as? Date) ?? Date()
        if let error {
            entry.error = error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled
                ? "cancelled" : error.localizedDescription
        }
    }

    private func entry(_ tabID: UUID, _ info: NSObject) -> NetworkEntry? {
        guard let loadID = Self.loadID(of: info) else { return nil }
        return records[tabID]?.networkByLoad[loadID]
    }

    private func apply(_ response: URLResponse, to entry: NetworkEntry) {
        if let http = response as? HTTPURLResponse { entry.status = http.statusCode }
        if let mimeType = response.mimeType { entry.mimeType = mimeType }
        if response.expectedContentLength > 0 { entry.size = response.expectedContentLength }
    }

    // MARK: - Helpers

    private static func loadID(of info: NSObject) -> UInt64? {
        (info.value(forKey: "resourceLoadID") as? NSNumber)?.uint64Value
    }

    private static func string(_ value: Any?, _ length: Int) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text.count > length ? String(text.prefix(length - 1)) + "…" : text
    }

    static func origin(_ origin: WKSecurityOrigin) -> String {
        let port = origin.port == 0 ? "" : ":\(origin.port)"
        return "\(origin.protocol)://\(origin.host)\(port)"
    }

    /// `_WKResourceLoadInfoResourceType`
    private static let resourceTypes: [Int: String] = [
        0: "manifest", 1: "beacon", 2: "csp-report", 3: "document", 4: "image", 5: "fetch", 6: "font", 7: "media",
        8: "object", 9: "ping", 10: "script", 11: "stylesheet", 12: "xhr", 13: "xslt", -1: "other",
    ]

    private var consoleScript: String {
        Self.consoleScriptTemplate
            .replacingOccurrences(of: "__KLAR_HANDLER__", with: handlerName)
            .replacingOccurrences(of: "__KLAR_MARK__", with: handlerName + ".\(scriptGeneration)")
    }

    private static let consoleScriptTemplate = #"""
    (() => {
      const handlers = window.webkit && window.webkit.messageHandlers;
      const handler = handlers && handlers['__KLAR_HANDLER__'];
      if (!handler) return;
      const mark = Symbol.for('__KLAR_MARK__');
      if (window[mark]) return;
      Object.defineProperty(window, mark, { value: true });
      const post = (message) => { try { handler.postMessage(message); } catch (e) {} };

      // At most 100 messages a second
      let windowStart = 0, sent = 0, dropped = 0;
      const allowed = () => {
        const now = Date.now();
        if (now - windowStart > 1000) {
          if (dropped) post({ kind: 'console', level: 'warn', text: '[' + dropped + ' more messages left out: over 100 a second]' });
          windowStart = now; sent = 0; dropped = 0;
        }
        if (sent >= 100) { dropped++; return false; }
        sent++;
        return true;
      };
      const clip = (text, length) => text.length > length ? text.slice(0, length - 1) + '…' : text;
      const describe = (value) => {
        try {
          if (typeof value === 'string') return value;
          if (value === undefined) return 'undefined';
          if (value instanceof Error) return value.name + ': ' + value.message;
          if (typeof value === 'function') return '[function ' + (value.name || 'anonymous') + ']';
          if (typeof value === 'symbol' || typeof value === 'bigint') return value.toString();
          if (typeof Node !== 'undefined' && value instanceof Node) {
            if (value.nodeType !== 1) return value.nodeName;
            let tag = '<' + value.localName;
            if (value.id) tag += ' id="' + value.id + '"';
            if (typeof value.className === 'string' && value.className) tag += ' class="' + value.className + '"';
            return tag + '>';
          }
          const seen = new WeakSet();
          const json = JSON.stringify(value, (key, item) => {
            if (typeof item === 'bigint') return item.toString();
            if (typeof item === 'function') return '[function]';
            if (item && typeof item === 'object') {
              if (seen.has(item)) return '[circular]';
              seen.add(item);
            }
            return item;
          });
          return json === undefined ? String(value) : clip(json, 2000);
        } catch (e) {
          try { return String(value); } catch (e2) { return '[object]'; }
        }
      };
      const format = (args) => {
        let parts = Array.from(args);
        if (typeof parts[0] === 'string' && parts[0].includes('%')) {
          const rest = parts.slice(1);
          const first = parts[0].replace(/%[sdifoOc%]/g, (token) => {
            if (token === '%%') return '%';
            if (!rest.length) return token;
            const value = rest.shift();
            switch (token) {
              case '%c': return '';
              case '%d': case '%i': return String(parseInt(value, 10));
              case '%f': return String(parseFloat(value));
              default: return describe(value);
            }
          });
          parts = [first, ...rest];
        }
        return clip(parts.map(describe).join(' '), 4000);
      };
      // The first frame of the stack that isn't this script's or native
      const callerOf = (stack) => {
        for (const line of String(stack || '').split('\n').slice(1)) {
          const at = line.lastIndexOf('@');
          const where = at >= 0 ? line.slice(at + 1) : line;
          if (!where || where.includes('[native code]') || where.startsWith('user-script:')) continue;
          if (/:\d+:\d+$/.test(where)) return clip(where, 300);
        }
        return null;
      };
      const stackOf = (value) => value && typeof value === 'object' && value.stack ? clip(String(value.stack), 4000) : null;

      // A wrapped function prints as the one it wraps (a Proxy prints as
      // "ProxyObject"), toString itself included
      const wrapped = new WeakMap();
      const toString = Function.prototype.toString;
      const toStringProxy = new Proxy(toString, {
        apply(target, self, args) { return Reflect.apply(target, wrapped.has(self) ? wrapped.get(self) : self, args); },
      });
      wrapped.set(toStringProxy, toString);
      Function.prototype.toString = toStringProxy;

      const levels = { log: 'log', info: 'info', warn: 'warn', error: 'error', debug: 'debug', trace: 'log', dir: 'log',
                       dirxml: 'log', table: 'log', assert: 'error' };
      for (const method of Object.keys(levels)) {
        const original = console[method];
        if (typeof original !== 'function') continue;
        const proxy = new Proxy(original, {
          apply(target, self, args) {
            try {
              if (method !== 'assert' || !args[0]) {
                const shown = method === 'assert' ? ['Assertion failed:', ...Array.from(args).slice(1)] : args;
                if (allowed()) {
                  const error = Array.from(args).find((value) => value instanceof Error);
                  post({ kind: 'console', level: levels[method], text: format(shown), source: callerOf(new Error().stack),
                         stack: method === 'trace' ? clip(String(new Error().stack || ''), 4000) : stackOf(error) });
                }
              }
            } catch (e) {}
            return Reflect.apply(target, self, args);
          },
        });
        wrapped.set(proxy, original);
        console[method] = proxy;
      }
      addEventListener('error', (event) => {
        if (!(event instanceof ErrorEvent) || !allowed()) return;
        post({ kind: 'error', level: 'error', text: clip(event.message || describe(event.error), 4000),
               source: event.filename ? clip(event.filename + ':' + event.lineno + ':' + event.colno, 300) : null,
               stack: stackOf(event.error) });
      }, true);
      addEventListener('unhandledrejection', (event) => {
        if (!allowed()) return;
        post({ kind: 'rejection', level: 'error', text: clip('Unhandled rejection: ' + describe(event.reason), 4000),
               stack: stackOf(event.reason) });
      });
    })();
    """#
}

/// Hands the console script's messages to the recorder: the content
/// controller keeps it, not the recorder.
private final class ConsoleRelay: NSObject, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        CommandLineRecorder.shared.received(message)
    }
}

/// A controlled tab's resource load delegate (`_WKResourceLoadDelegate`,
/// which WebKit keeps weakly: the tab's record keeps it). Its methods are
/// WebKit's selectors; the load info is a `_WKResourceLoadInfo`, read by key.
final class ResourceLoadRelay: NSObject {
    let tabID: UUID

    init(tabID: UUID) {
        self.tabID = tabID
    }

    @objc(webView:resourceLoad:didSendRequest:)
    func webView(_ webView: WKWebView, resourceLoad info: NSObject, didSend request: URLRequest) {
        CommandLineRecorder.shared.requestSent(tabID, info: info, request: request)
    }

    @objc(webView:resourceLoad:didPerformHTTPRedirection:newRequest:)
    func webView(_ webView: WKWebView, resourceLoad info: NSObject, didPerformHTTPRedirection response: URLResponse,
                 newRequest request: URLRequest) {
        CommandLineRecorder.shared.redirected(tabID, info: info, to: request)
    }

    @objc(webView:resourceLoad:didReceiveResponse:)
    func webView(_ webView: WKWebView, resourceLoad info: NSObject, didReceive response: URLResponse) {
        CommandLineRecorder.shared.responded(tabID, info: info, response: response)
    }

    @objc(webView:resourceLoad:didCompleteWithError:response:)
    func webView(_ webView: WKWebView, resourceLoad info: NSObject, didCompleteWithError error: NSError?, response: URLResponse?) {
        CommandLineRecorder.shared.completed(tabID, info: info, error: error, response: response)
    }
}
