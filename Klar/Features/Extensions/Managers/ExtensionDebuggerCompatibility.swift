import AppKit
import Combine
import WebKit

/// chrome.debugger while WebKit has none: the part of the Chrome DevTools
/// Protocol an extension needs to look at a page and act on it, answered
/// with WebKit's own APIs. Scripts run in the page's world or in a content
/// world of their own (`Page.createIsolatedWorld`), objects stay in a
/// registry in that world for their `objectId`, bindings call back through
/// a script message handler, input is the events a person's clicks and keys
/// would be, sent to the tab's web view, and a screenshot is a snapshot of
/// it. Only a tab's main frame. A controlled tab's web view stays in its
/// window while it's in the background, so all of this works there too.
///
/// While an extension is attached, the tab's pane says so, with Stop
/// (`BrowserTab.controllingExtension`), as Chrome's bar does. A tab is
/// checked again on every command and as it navigates: a private tab, or a
/// page that isn't on the web, detaches the extension.
///
/// Store extensions reach it through `klar-compat.js`, as Klar's other APIs;
/// a tab is named by its window's frame and index as it's attached, and by
/// the extension's tab ID afterwards.
@MainActor
final class ExtensionDebuggerCompatibility {
    nonisolated static let permission = "debugger"

    private final class Session {
        let owner: String
        let extensionName: String
        let tabID: Int
        weak var tab: BrowserTab?
        let frameID: String
        var mainContextID: Int
        /// Isolated worlds made for this document, by context ID
        var worlds: [Int: String] = [:]
        /// Worlds to make again in each new document
        var newDocumentWorlds: Set<String> = []
        /// `Page.addScriptToEvaluateOnNewDocument`'s, in order: identifier,
        /// source and world (empty for the page's)
        var newDocumentScripts: [(id: String, source: String, world: String)] = []
        /// `Runtime.addBinding`'s, by name: the world each is in
        var bindings: [String: String] = [:]
        /// The worlds the binding handler is added in, on `bindingWebView`
        var bindingWorlds: Set<String> = []
        weak var bindingWebView: WKWebView?
        var runtimeEnabled = false
        var pageEnabled = false
        /// `Page.startScreencast`'s frames, while it's on
        var screencast: Screencast?
        var lastURL: String
        var observations: Set<AnyCancellable> = []

        init(owner: String, extensionName: String, tabID: Int, tab: BrowserTab, frameID: String, mainContextID: Int) {
            self.owner = owner
            self.extensionName = extensionName
            self.tabID = tabID
            self.tab = tab
            self.frameID = frameID
            self.mainContextID = mainContextID
            lastURL = tab.url
        }

        /// The script message handler its bindings post to
        var bindingHandler: String { "klarDebugger_" + owner }
    }

    /// A screencast's options, and whether its last frame was acknowledged:
    /// as in Chrome, the next frame waits for `Page.screencastFrameAck`
    private final class Screencast {
        let format: String
        let quality: Double
        let maxSize: CGSize?
        var acknowledged = true
        var frameNumber = 0
        var task: Task<Void, Never>?

        init(_ params: [String: Any]) {
            format = params["format"] as? String ?? "jpeg"
            quality = params["quality"] as? Double ?? 80
            let width = params["maxWidth"] as? Double, height = params["maxHeight"] as? Double
            maxSize = width == nil && height == nil ? nil
                : CGSize(width: width ?? .greatestFiniteMagnitude, height: height ?? .greatestFiniteMagnitude)
        }
    }

    private var sessions: [String: [Int: Session]] = [:]
    private var ports: [ObjectIdentifier: (owner: String, port: WKWebExtension.MessagePort)] = [:]
    private var nextContextID = 1
    private var nextScriptID = 1
    /// The registry's name in each world, for this launch
    private let registryName = "__klarDebugger" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private lazy var bindingRelay = BindingRelay(owner: self)

    // MARK: - Requests and events

    func receive(_ method: String, options: [String: Any], context: WKWebExtensionContext,
                 bridge: ExtensionBrowserBridge) async throws -> Any? {
        let owner = context.uniqueIdentifier
        switch method {
        case "attach":
            guard let tabID = options["tabId"] as? Int, let target = options["tab"] as? [String: Any],
                  let window = bridge.window(matching: target, for: context), let session = window.session,
                  let index = target["index"] as? Int, window.openTabIDs.indices.contains(index),
                  let tab = session.tabManager.tabs.first(where: { $0.id == window.openTabIDs[index] }) else {
                throw Self.error("No tab with given id \(options["tabId"] ?? "").")
            }
            guard sessions[owner]?[tabID] == nil else {
                throw Self.error("Another debugger is already attached to the tab with id: \(tabID).")
            }
            guard !tab.isPrivate else { throw Self.error("Cannot access a private tab.") }
            guard Self.isWebPage(tab.url) else { throw Self.error("Cannot access contents of url \"\(tab.url)\".") }
            let attached = Session(owner: owner, extensionName: context.webExtension.displayName ?? "An extension",
                                   tabID: tabID, tab: tab, frameID: String(format: "%032lX", tabID),
                                   mainContextID: takeContextID())
            observe(attached)
            sessions[owner, default: [:]][tabID] = attached
            showControl(of: tab)
            trace(owner, "attached")
            return nil
        case "detach":
            guard let tabID = options["tabId"] as? Int, let session = sessions[owner]?[tabID] else {
                throw Self.error("Debugger is not attached to the tab with id: \(options["tabId"] ?? "").")
            }
            remove(session)
            trace(owner, "detached")
            return nil
        case "sendCommand":
            guard let tabID = options["tabId"] as? Int, let session = sessions[owner]?[tabID] else {
                throw Self.error("Debugger is not attached to the tab with id: \(options["tabId"] ?? "").")
            }
            guard let command = options["method"] as? String else { throw Self.error("Name a command.") }
            let params = options["params"] as? [String: Any] ?? [:]
            do {
                let result = try await perform(command, params: params, in: session)
                trace(owner, "\(command)\(Self.traceDetail(command, params: params, result: result)): ok")
                return result ?? [String: Any]()
            } catch {
                trace(owner, "\(command): \(error.localizedDescription)")
                throw error
            }
        default:
            throw Self.error("Klar doesn't support debugger.\(method).")
        }
    }

    func connect(_ port: WKWebExtension.MessagePort, owner: String) {
        let key = ObjectIdentifier(port)
        ports[key] = (owner, port)
        port.disconnectHandler = { [weak self] _ in self?.ports.removeValue(forKey: key) }
    }

    func stop(owner: String) {
        for session in sessions[owner]?.values.map({ $0 }) ?? [] { remove(session) }
        sessions.removeValue(forKey: owner)
        for (key, value) in ports where value.owner == owner {
            ports.removeValue(forKey: key)
            value.port.disconnect()
        }
    }

    func tabDidClose(_ id: UUID) {
        for session in allSessions where session.tab == nil || session.tab?.id == id {
            end(session, reason: "target_closed")
        }
    }

    /// A new document committed in the tab: its worlds are new, and the
    /// extension's bindings and scripts for new documents go into it
    func documentDidCommit(in tab: BrowserTab) {
        for session in allSessions where session.tab === tab {
            guard Self.isWebPage(tab.url) else {
                end(session, reason: "target_closed")
                continue
            }
            newDocument(in: session)
        }
    }

    /// Stop on the tab's bar: every extension controlling it lets go of all
    /// its tabs, as Chrome's Cancel does
    func stopControlling(_ tabID: UUID) {
        let owners = Set(allSessions.filter { $0.tab?.id == tabID }.map(\.owner))
        for session in allSessions where owners.contains(session.owner) {
            end(session, reason: "canceled_by_user")
        }
    }

    private var allSessions: [Session] {
        sessions.values.flatMap(\.values)
    }

    /// Detaches the extension, as Chrome does when the tab goes, goes
    /// somewhere it can't be debugged, or the person stops it
    private func end(_ session: Session, reason: String) {
        guard sessions[session.owner]?[session.tabID] === session else { return }
        remove(session)
        trace(session.owner, "detached: \(reason)")
        send("onDetach", [["tabId": session.tabID], reason], to: session.owner)
    }

    private func remove(_ session: Session) {
        sessions[session.owner]?.removeValue(forKey: session.tabID)
        session.observations.removeAll()
        session.screencast?.task?.cancel()
        session.screencast = nil
        if let webView = session.bindingWebView {
            let controller = webView.configuration.userContentController
            for world in session.bindingWorlds {
                controller.removeScriptMessageHandler(forName: session.bindingHandler, contentWorld: contentWorld(world, of: session))
            }
        }
        session.bindingWorlds = []
        if let tab = session.tab { showControl(of: tab) }
    }

    /// The tab's bar names the extension controlling it, while one is
    private func showControl(of tab: BrowserTab) {
        let name = allSessions.first { $0.tab === tab }?.extensionName
        if tab.controllingExtension != name { tab.controllingExtension = name }
    }

    private func send(_ event: String, _ args: [Any], to owner: String) {
        for value in ports.values where value.owner == owner {
            value.port.sendMessage(["event": event, "args": args], completionHandler: nil)
        }
    }

    private func emit(_ method: String, _ params: [String: Any], in session: Session) {
        if method != "Page.screencastFrame" { trace(session.owner, "event \(method)") }
        send("onEvent", [["tabId": session.tabID], method, params], to: session.owner)
    }

    // MARK: - Commands

    private func perform(_ method: String, params: [String: Any], in session: Session) async throws -> Any? {
        guard let tab = session.tab else { throw Self.error("Debugger is not attached to the tab.") }
        // What the tab shows now, not as it was attached: a page it went to
        // since may be one no extension may see
        guard !tab.isPrivate, Self.isWebPage(tab.url) else {
            end(session, reason: "target_closed")
            throw Self.error("Cannot access contents of url \"\(tab.url)\".")
        }
        switch method {
        case "Page.enable":
            session.pageEnabled = true
            return nil
        case "Runtime.enable":
            session.runtimeEnabled = true
            announceContexts(in: session)
            return nil
        case "Page.disable":
            session.pageEnabled = false
            return nil
        case "Runtime.disable":
            session.runtimeEnabled = false
            return nil
        case _ where Self.acceptedCommands.contains(method):
            return nil
        case "Browser.getVersion":
            return ["protocolVersion": "1.3", "product": "Chrome/\(Self.chromeVersion)", "revision": "",
                    "userAgent": ExtensionCompatibility.chromeUserAgent, "jsVersion": ""]
        case "Target.getTargetInfo":
            return ["targetInfo": targetInfo(of: session, tab: tab)]
        case "Target.getTargets":
            return ["targetInfos": [targetInfo(of: session, tab: tab)]]
        case "Page.getFrameTree":
            return ["frameTree": ["frame": frameInfo(of: session, tab: tab), "childFrames": [Any]()]]
        case "Page.getResourceTree":
            return ["frameTree": ["frame": frameInfo(of: session, tab: tab), "childFrames": [Any](), "resources": [Any]()]]
        case "Page.createIsolatedWorld":
            let name = params["worldName"] as? String ?? ""
            let id = takeContextID()
            session.worlds[id] = name
            if session.runtimeEnabled { emit("Runtime.executionContextCreated", ["context": contextInfo(id, name: name, in: session)], in: session) }
            return ["executionContextId": id]
        case "Page.addScriptToEvaluateOnNewDocument":
            let world = params["worldName"] as? String ?? ""
            if !world.isEmpty {
                session.newDocumentWorlds.insert(world)
                if !session.worlds.values.contains(world) {
                    let id = takeContextID()
                    session.worlds[id] = world
                    if session.runtimeEnabled { emit("Runtime.executionContextCreated", ["context": contextInfo(id, name: world, in: session)], in: session) }
                }
            }
            let id = String(nextScriptID)
            nextScriptID += 1
            let source = params["source"] as? String ?? ""
            session.newDocumentScripts.append((id, source, world))
            if params["runImmediately"] as? Bool == true, !source.isEmpty {
                try await runScript(source, world: world, in: session)
            }
            return ["identifier": id]
        case "Page.removeScriptToEvaluateOnNewDocument":
            session.newDocumentScripts.removeAll { $0.id == params["identifier"] as? String }
            return nil
        case "Runtime.addBinding":
            guard let name = params["name"] as? String, Self.isIdentifier(name) else { throw Self.error("Invalid binding name") }
            let world = params["executionContextName"] as? String ?? ""
            session.bindings[name] = world
            try await installBinding(name, world: world, in: session)
            return nil
        case "Runtime.removeBinding":
            guard let name = params["name"] as? String, let world = session.bindings.removeValue(forKey: name) else { return nil }
            _ = try? await webView(of: tab, onScreen: false)
                .callAsyncJavaScript("delete globalThis[name];", arguments: ["name": name], in: nil,
                                     contentWorld: contentWorld(world, of: session))
            return nil
        case "Runtime.evaluate":
            let contextID = params["contextId"] as? Int ?? session.mainContextID
            let expression = params["expression"] as? String ?? ""
            return try await run(Self.evaluateBody(splicing: expression), orElse: Self.evaluateBody(splicing: nil),
                                 in: session, contextID: contextID, arguments: [
                "expression": expression,
                "returnByValue": params["returnByValue"] as? Bool ?? false,
                "awaitPromise": params["awaitPromise"] as? Bool ?? false,
            ])
        case "Runtime.callFunctionOn":
            let objectID = params["objectId"] as? String
            let contextID = try objectID.map { try context(ofObject: $0) }
                ?? params["executionContextId"] as? Int ?? session.mainContextID
            let declaration = params["functionDeclaration"] as? String ?? ""
            return try await run(Self.callFunctionBody(splicing: declaration), orElse: Self.callFunctionBody(splicing: nil),
                                 in: session, contextID: contextID, arguments: [
                "declaration": declaration,
                "objectID": objectID.map { $0 as Any } ?? NSNull(),
                "values": params["arguments"] as? [Any] ?? [],
                "returnByValue": params["returnByValue"] as? Bool ?? false,
                "awaitPromise": params["awaitPromise"] as? Bool ?? false,
            ])
        case "Runtime.getProperties":
            guard let objectID = params["objectId"] as? String else { throw Self.error("Name an object.") }
            return try await run(Self.propertiesBody, in: session, contextID: try context(ofObject: objectID),
                                 arguments: ["objectID": objectID, "own": params["ownProperties"] as? Bool ?? false])
        case "Runtime.releaseObject":
            guard let objectID = params["objectId"] as? String else { return nil }
            _ = try? await run("registry.objects.delete(objectID); return {};", in: session,
                               contextID: try context(ofObject: objectID), arguments: ["objectID": objectID])
            return nil
        case "Runtime.releaseObjectGroup":
            return nil
        case "DOM.getContentQuads", "DOM.getBoxModel", "DOM.scrollIntoViewIfNeeded", "DOM.describeNode", "DOM.resolveNode":
            return try await node(method, params: params, in: session)
        case "DOM.getNodeForLocation":
            return try await run(Self.nodeAtPointBody, in: session, contextID: session.mainContextID,
                                 arguments: ["x": params["x"] as? Double ?? 0, "y": params["y"] as? Double ?? 0])
        case "DOM.getDocument":
            return try await run(Self.documentBody, in: session, contextID: session.mainContextID, arguments: [:])
        case "Page.getLayoutMetrics":
            return try await layoutMetrics(of: try await webView(of: tab))
        case "Page.startScreencast":
            startScreencast(params, in: session)
            return nil
        case "Page.stopScreencast":
            session.screencast?.task?.cancel()
            session.screencast = nil
            return nil
        case "Page.screencastFrameAck":
            session.screencast?.acknowledged = true
            return nil
        case "Page.captureScreenshot":
            return ["data": try await screenshot(of: try await webView(of: tab), params: params)]
        case "Page.navigate":
            guard let address = params["url"] as? String, Self.isWebPage(address), let url = URL(string: address) else {
                throw Self.error("Cannot navigate to invalid URL")
            }
            if let webView = TabWebViewCoordinator.coordinator(for: tab.id)?.webView {
                webView.load(URLRequest(url: url))
            } else {
                // A blank tab has no web view yet: given an address, it gets
                // one and loads, in the background too, once its window's
                // panes look at its tabs again
                tab.navigateToURL(address)
                BrowserWindowSession.owner(ofTab: tab.id)?.tabManager.objectWillChange.send()
            }
            return ["frameId": session.frameID, "loaderId": UUID().uuidString]
        case "Page.reload":
            try await webView(of: tab, onScreen: false).reload()
            return nil
        case "Page.stopLoading":
            try await webView(of: tab, onScreen: false).stopLoading()
            return nil
        case "Page.getNavigationHistory":
            let list = try await webView(of: tab, onScreen: false).backForwardList
            let items = list.backList + (list.currentItem.map { [$0] } ?? []) + list.forwardList
            return ["currentIndex": list.backList.count, "entries": items.enumerated().map { index, item in
                ["id": index, "url": item.url.absoluteString, "userTypedURL": item.initialURL.absoluteString,
                 "title": item.title ?? "", "transitionType": "link"] as [String: Any]
            }]
        case "Page.navigateToHistoryEntry":
            let webView = try await webView(of: tab, onScreen: false)
            let list = webView.backForwardList
            let items = list.backList + (list.currentItem.map { [$0] } ?? []) + list.forwardList
            guard let id = params["entryId"] as? Int, items.indices.contains(id) else { throw Self.error("No entry with passed id") }
            webView.go(to: items[id])
            return nil
        case "Input.dispatchMouseEvent":
            try dispatchMouse(params, to: try await webView(of: tab))
            return nil
        case "Input.dispatchKeyEvent":
            try dispatchKey(params, to: try await webView(of: tab))
            return nil
        case "Input.insertText":
            let webView = try await webView(of: tab)
            focus(webView)
            webView.insertText(params["text"] as? String ?? "")
            return nil
        default:
            throw Self.error("'\(method)' wasn't found")
        }
    }

    /// Commands Klar takes without anything to do for them
    private static let acceptedCommands: Set<String> = [
        "Network.enable", "Network.disable", "DOM.enable", "DOM.disable", "Log.enable", "Log.disable",
        "Inspector.enable", "Accessibility.enable", "CSS.enable", "Overlay.enable", "Page.setLifecycleEventsEnabled",
        "Page.setInterceptFileChooserDialog", "Emulation.setFocusEmulationEnabled", "Target.setAutoAttach",
        "Target.setDiscoverTargets", "Runtime.runIfWaitingForDebugger", "Page.setBypassCSP", "Page.setDownloadBehavior",
        "Browser.setDownloadBehavior", "Page.setAdBlockingEnabled",
        "Emulation.setDeviceMetricsOverride", "Emulation.clearDeviceMetricsOverride", "Input.setInterceptDrags",
        "Runtime.discardConsoleEntries", "Network.setCacheDisabled",
        "Emulation.setEmulatedMedia", "Page.bringToFront", "Fetch.enable", "Fetch.disable", "Page.setRPHRegistrationMode", "Page.setSPCTransactionMode",
    ]

    private static var chromeVersion: String {
        let agent = ExtensionCompatibility.chromeUserAgent
        guard let range = agent.range(of: #"Chrome/[0-9.]+"#, options: .regularExpression) else { return "0" }
        return String(agent[range].dropFirst("Chrome/".count))
    }

    // MARK: - Scripts

    /// Runs `body`, the extension's code compiled into it, or `fallback`,
    /// which evaluates the code, if it doesn't compile in place (statements
    /// rather than an expression). `eval` is the page's to allow: a page's
    /// Content-Security-Policy without 'unsafe-eval' refuses it in its world.
    private func run(_ body: String, orElse fallback: String, in session: Session, contextID: Int,
                     arguments: [String: Any]) async throws -> Any? {
        do {
            return try await run(body, in: session, contextID: contextID, arguments: arguments)
        } catch let error as WKError where error.code == .javaScriptExceptionOccurred {
            return try await run(fallback, in: session, contextID: contextID, arguments: arguments)
        }
    }

    /// Runs `body` in the context's world, with the registry and `wrap` at hand
    private func run(_ body: String, in session: Session, contextID: Int, arguments: [String: Any]) async throws -> Any? {
        guard let tab = session.tab else { throw Self.error("Debugger is not attached to the tab.") }
        guard contextID == session.mainContextID || session.worlds[contextID] != nil else {
            throw Self.error("Cannot find context with specified id")
        }
        let world = contentWorld(session.worlds[contextID] ?? "", of: session)
        var values = arguments
        values["contextID"] = contextID
        values["registryName"] = registryName
        let result = try await webView(of: tab, onScreen: false)
            .callAsyncJavaScript(Self.prelude + body, arguments: values, in: nil, contentWorld: world)
        guard let answer = result as? [String: Any] else { return result }
        if let thrown = answer["thrown"] {
            return ["result": thrown, "exceptionDetails": [
                "exceptionId": 1, "text": answer["text"] as? String ?? "Uncaught", "lineNumber": 0, "columnNumber": 0,
                "exception": thrown,
            ] as [String: Any]]
        }
        return answer
    }

    private func node(_ method: String, params: [String: Any], in session: Session) async throws -> Any? {
        if method == "DOM.resolveNode" {
            guard let backendID = params["backendNodeId"] as? Int else { throw Self.error("Name a node.") }
            let contextID = params["executionContextId"] as? Int ?? session.mainContextID
            return try await run(Self.resolveNodeBody, in: session, contextID: contextID, arguments: ["backendID": backendID])
        }
        guard let objectID = params["objectId"] as? String else {
            throw Self.error("Klar can only find a node by its objectId.")
        }
        return try await run(Self.nodeBody, in: session, contextID: try context(ofObject: objectID), arguments: [
            "objectID": objectID, "method": method, "rect": params["rect"] ?? NSNull(),
        ])
    }

    private func context(ofObject objectID: String) throws -> Int {
        guard let prefix = objectID.split(separator: ".").first, let id = Int(prefix) else {
            throw Self.error("Invalid remote object id")
        }
        return id
    }

    /// Shared by every script: the world's registry of objects handed out,
    /// and a value as CDP's RemoteObject
    private static let prelude = #"""
    const registry = globalThis[registryName] ??= { objects: new Map(), next: 1, nodes: new WeakMap(), nodeIDs: new Map(), nextNode: 1 };
    const lookup = (id) => {
      if (!registry.objects.has(id)) throw new Error("Could not find object with given id");
      return registry.objects.get(id);
    };
    const backendID = (node) => {
      let id = registry.nodes.get(node);
      if (id == null) { id = registry.nextNode++; registry.nodes.set(node, id); registry.nodeIDs.set(id, new WeakRef(node)); }
      return id;
    };
    const wrap = (value, byValue) => {
      if (value === undefined) return { type: "undefined" };
      if (value === null) return { type: "object", subtype: "null", value: null };
      const type = typeof value;
      if (type === "number") {
        if (Number.isFinite(value) && !Object.is(value, -0)) return { type, value, description: String(value) };
        const text = Object.is(value, -0) ? "-0" : String(value);
        return { type, unserializableValue: text, description: text };
      }
      if (type === "bigint") return { type, unserializableValue: `${value}n`, description: `${value}n` };
      if (type === "string" || type === "boolean") return { type, value, description: String(value) };
      if (byValue && type !== "symbol") {
        try { return { type: type === "function" ? "function" : "object", value: JSON.parse(JSON.stringify(value) ?? "null") }; }
        catch { return { type: "object", value: {} }; }
      }
      const id = `${contextID}.${registry.next++}`;
      registry.objects.set(id, value);
      let subtype;
      if (Array.isArray(value)) subtype = "array";
      else if (typeof Node !== "undefined" && value instanceof Node) subtype = "node";
      else if (value instanceof Error) subtype = "error";
      else if (value instanceof RegExp) subtype = "regexp";
      else if (value instanceof Date) subtype = "date";
      else if (value instanceof Map) subtype = "map";
      else if (value instanceof Set) subtype = "set";
      else if (value instanceof Promise) subtype = "promise";
      const className = type === "function" ? "Function" : type === "symbol" ? "Symbol" : (value.constructor?.name ?? "Object");
      const description = subtype === "node" ? (value.nodeName ?? "").toLowerCase()
        : subtype === "error" ? String(value.stack ?? value)
        : subtype === "array" ? `Array(${value.length})`
        : type === "function" || type === "symbol" ? String(value).slice(0, 200) : className;
      return { type: type === "function" ? "function" : type === "symbol" ? "symbol" : "object", subtype, className, description, objectId: id };
    };
    const thrown = (error) => ({ thrown: wrap(error, false), text: `Uncaught ${error?.name ?? "Error"}: ${error?.message ?? error}` });
    const argument = (value) => {
      if (value == null) return undefined;
      if ("objectId" in value) return lookup(value.objectId);
      if ("unserializableValue" in value) {
        const text = value.unserializableValue;
        if (text.endsWith("n")) return BigInt(text.slice(0, -1));
        return text === "-0" ? -0 : Number(text);
      }
      return value.value;
    };

    """#

    private static func evaluateBody(splicing expression: String?) -> String {
        let code = expression.map { "(\n\($0)\n)" } ?? "(0, eval)(expression)"
        return #"""
    try {
      let value = \#(code);
      if (awaitPromise) value = await value;
      return { result: wrap(value, returnByValue) };
    } catch (error) { return thrown(error); }
    """#
    }

    private static func callFunctionBody(splicing declaration: String?) -> String {
        let code = declaration.map { "(\n\($0)\n)" } ?? "(0, eval)(`(${declaration})`)"
        return #"""
    try {
      const fn = \#(code);
      const receiver = objectID == null ? undefined : lookup(objectID);
      let value = fn.apply(receiver, values.map(argument));
      if (awaitPromise) value = await value;
      return { result: wrap(value, returnByValue) };
    } catch (error) { return thrown(error); }
    """#
    }

    private static let propertiesBody = #"""
    try {
      const object = lookup(objectID);
      const names = own ? Reflect.ownKeys(object) : (() => { const all = new Set(); for (let o = object; o; o = Object.getPrototypeOf(o)) Reflect.ownKeys(o).forEach((k) => all.add(k)); return [...all]; })();
      return { result: names.filter((name) => typeof name === "string").map((name) => {
        let value; try { value = object[name]; } catch {}
        return { name, value: wrap(value, false), configurable: true, enumerable: true, isOwn: Object.hasOwn(object, name) };
      }) };
    } catch (error) { return thrown(error); }
    """#

    private static let nodeBody = #"""
    const node = lookup(objectID);
    const element = node?.nodeType === 1 ? node : node?.parentElement;
    if (!element) throw new Error("Node is not an element");
    const quad = (r) => [r.left, r.top, r.right, r.top, r.right, r.bottom, r.left, r.bottom];
    switch (method) {
      case "DOM.getContentQuads":
        return { quads: [...element.getClientRects()].filter((r) => r.width > 0 && r.height > 0).map(quad) };
      case "DOM.getBoxModel": {
        const r = element.getBoundingClientRect();
        return { model: { content: quad(r), padding: quad(r), border: quad(r), margin: quad(r), width: r.width, height: r.height } };
      }
      case "DOM.scrollIntoViewIfNeeded": {
        const r = element.getBoundingClientRect();
        if (r.bottom < 0 || r.right < 0 || r.top > innerHeight || r.left > innerWidth) {
          element.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
        }
        return {};
      }
      case "DOM.describeNode":
        return { node: { nodeId: 0, backendNodeId: backendID(node), nodeType: node.nodeType, nodeName: node.nodeName,
                         localName: node.localName ?? "", nodeValue: node.nodeValue ?? "", childNodeCount: node.childNodes.length } };
    }
    return {};
    """#

    private static let resolveNodeBody = #"""
    const node = registry.nodeIDs.get(backendID)?.deref();
    if (!node) throw new Error("No node with given id found");
    return { object: wrap(node, false) };
    """#

    private static let nodeAtPointBody = #"""
    const node = document.elementFromPoint(x, y);
    if (!node) throw new Error("No node found at given location");
    return { backendNodeId: backendID(node), frameId: "" };
    """#

    private static let documentBody = #"""
    const root = document;
    return { root: { nodeId: 1, backendNodeId: backendID(root), nodeType: 9, nodeName: "#document", localName: "",
                     nodeValue: "", childNodeCount: root.childNodes.length, documentURL: location.href, baseURL: document.baseURI } };
    """#

    // MARK: - Page

    private func layoutMetrics(of webView: WKWebView) async throws -> Any? {
        let metrics = try await webView.callAsyncJavaScript(#"""
            const v = globalThis.visualViewport;
            const root = document.documentElement;
            return {
              cssLayoutViewport: { pageX: scrollX, pageY: scrollY, clientWidth: root.clientWidth || innerWidth, clientHeight: root.clientHeight || innerHeight },
              cssVisualViewport: { offsetX: v?.offsetLeft ?? 0, offsetY: v?.offsetTop ?? 0, pageX: v?.pageLeft ?? scrollX, pageY: v?.pageTop ?? scrollY,
                                   clientWidth: v?.width ?? innerWidth, clientHeight: v?.height ?? innerHeight, scale: v?.scale ?? 1, zoom: 1 },
              cssContentSize: { x: 0, y: 0, width: Math.max(root.scrollWidth, innerWidth), height: Math.max(root.scrollHeight, innerHeight) },
            };
            """#, arguments: [:], in: nil, contentWorld: .defaultClient) as? [String: Any] ?? [:]
        var answer = metrics
        answer["layoutViewport"] = metrics["cssLayoutViewport"]
        answer["visualViewport"] = metrics["cssVisualViewport"]
        answer["contentSize"] = metrics["cssContentSize"]
        return answer
    }

    /// The viewport, or the part `clip` names, as CDP's base64 image: in the
    /// screen's pixels, or `clip.scale` pixels per CSS pixel
    private func screenshot(of webView: WKWebView, params: [String: Any]) async throws -> String {
        let zoom = webView.pageZoom * webView.magnification
        let configuration = WKSnapshotConfiguration()
        var pixelSize: CGSize?
        if let clip = params["clip"] as? [String: Any],
           let x = clip["x"] as? Double, let y = clip["y"] as? Double,
           let width = clip["width"] as? Double, let height = clip["height"] as? Double {
            let scroll = try await webView.callAsyncJavaScript("return [scrollX, scrollY]", arguments: [:], in: nil,
                                                               contentWorld: .defaultClient) as? [Double] ?? [0, 0]
            let inset = webView.obscuredContentInsets
            configuration.rect = CGRect(x: (x - scroll[0]) * zoom + inset.left, y: (y - scroll[1]) * zoom + inset.top,
                                        width: width * zoom, height: height * zoom)
            let scale = clip["scale"] as? Double ?? 1
            pixelSize = CGSize(width: (width * scale).rounded(), height: (height * scale).rounded())
        }
        let image = try await webView.takeSnapshot(configuration: configuration)
        return try Self.encode(image, format: params["format"] as? String ?? "png",
                               quality: params["quality"] as? Double ?? 80, pixelSize: pixelSize)
    }

    /// An image as CDP's base64 data, drawn at `pixelSize` if given
    private static func encode(_ image: NSImage, format: String, quality: Double, pixelSize: CGSize?) throws -> String {
        guard var cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw error("Unable to capture screenshot")
        }
        if let pixelSize, pixelSize.width >= 1, pixelSize.height >= 1,
           Int(pixelSize.width) != cgImage.width || Int(pixelSize.height) != cgImage.height,
           let context = CGContext(data: nil, width: Int(pixelSize.width), height: Int(pixelSize.height), bitsPerComponent: 8,
                                   bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            context.interpolationQuality = .high
            context.draw(cgImage, in: CGRect(origin: .zero, size: pixelSize))
            cgImage = context.makeImage() ?? cgImage
        }
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        let data = format == "png"
            ? bitmap.representation(using: .png, properties: [:])
            : bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality / 100])
        guard let data else { throw error("Unable to capture screenshot") }
        return data.base64EncodedString()
    }

    /// Frames of the page as `Page.screencastFrame` events, each once the
    /// last was acknowledged and no more often than four a second, until
    /// `Page.stopScreencast` or the extension lets go
    private func startScreencast(_ params: [String: Any], in session: Session) {
        session.screencast?.task?.cancel()
        let screencast = Screencast(params)
        session.screencast = screencast
        screencast.task = Task { [weak self, weak session, weak screencast] in
            while !Task.isCancelled {
                if let self, let session, let screencast, screencast.acknowledged, let tab = session.tab,
                   let frame = try? await self.screencastFrame(of: tab, screencast), !Task.isCancelled {
                    screencast.acknowledged = false
                    screencast.frameNumber += 1
                    var event = frame
                    event["sessionId"] = screencast.frameNumber
                    self.emit("Page.screencastFrame", event, in: session)
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func screencastFrame(of tab: BrowserTab, _ screencast: Screencast) async throws -> [String: Any] {
        let webView = try await webView(of: tab)
        let zoom = webView.pageZoom * webView.magnification
        let scroll = try await webView.callAsyncJavaScript("return [scrollX, scrollY]", arguments: [:], in: nil,
                                                           contentWorld: .defaultClient) as? [Double] ?? [0, 0]
        let image = try await webView.takeSnapshot(configuration: WKSnapshotConfiguration())
        var pixelSize: CGSize?
        if let maxSize = screencast.maxSize, let pixels = image.representations.first.map({ CGSize(width: $0.pixelsWide, height: $0.pixelsHigh) }),
           pixels.width > maxSize.width || pixels.height > maxSize.height {
            let scale = min(maxSize.width / pixels.width, maxSize.height / pixels.height)
            pixelSize = CGSize(width: (pixels.width * scale).rounded(), height: (pixels.height * scale).rounded())
        }
        let data = try Self.encode(image, format: screencast.format, quality: screencast.quality, pixelSize: pixelSize)
        return ["data": data, "metadata": [
            "offsetTop": 0, "pageScaleFactor": 1,
            "deviceWidth": webView.bounds.width / zoom, "deviceHeight": webView.bounds.height / zoom,
            "scrollOffsetX": scroll[0], "scrollOffsetY": scroll[1],
            "timestamp": Date().timeIntervalSince1970,
        ] as [String: Any]]
    }

    // MARK: - Input

    /// A point in the viewport's CSS pixels in the web view's window
    private func windowPoint(_ params: [String: Any], in webView: WKWebView) -> NSPoint {
        let zoom = webView.pageZoom * webView.magnification
        let inset = webView.obscuredContentInsets
        let x = (params["x"] as? Double ?? 0) * zoom + inset.left
        let y = (params["y"] as? Double ?? 0) * zoom + inset.top
        let point = NSPoint(x: x, y: webView.isFlipped ? y : webView.bounds.height - y)
        return webView.convert(point, to: nil)
    }

    private static func modifierFlags(_ params: [String: Any]) -> NSEvent.ModifierFlags {
        let bits = params["modifiers"] as? Int ?? 0
        var flags: NSEvent.ModifierFlags = []
        if bits & 1 != 0 { flags.insert(.option) }
        if bits & 2 != 0 { flags.insert(.control) }
        if bits & 4 != 0 { flags.insert(.command) }
        if bits & 8 != 0 { flags.insert(.shift) }
        return flags
    }

    /// The page takes keys and clicks as from the person: its web view is
    /// first responder in its window, when it's on screen. A background
    /// tab's page is never given the keyboard, which stays the person's;
    /// its focused element still gets the keys sent to it.
    private func focus(_ webView: WKWebView) {
        guard let window = webView.window, !webView.isHiddenOrHasHiddenAncestor else { return }
        if let responder = window.firstResponder as? NSView, responder === webView || responder.isDescendant(of: webView) { return }
        window.makeFirstResponder(webView)
    }

    private func dispatchMouse(_ params: [String: Any], to webView: WKWebView) throws {
        guard let window = webView.window else { throw Self.error("The tab isn't on screen.") }
        let location = windowPoint(params, in: webView)
        let flags = Self.modifierFlags(params)
        let button = params["button"] as? String ?? "none"
        let clickCount = max(params["clickCount"] as? Int ?? 1, 1)
        let held = params["buttons"] as? Int ?? 0
        let type: NSEvent.EventType
        switch params["type"] as? String {
        case "mousePressed":
            focus(webView)
            type = button == "right" ? .rightMouseDown : button == "middle" ? .otherMouseDown : .leftMouseDown
        case "mouseReleased":
            type = button == "right" ? .rightMouseUp : button == "middle" ? .otherMouseUp : .leftMouseUp
        case "mouseMoved":
            type = held & 1 != 0 ? .leftMouseDragged : held & 2 != 0 ? .rightMouseDragged : .mouseMoved
        case "mouseWheel":
            let screenPoint = window.convertPoint(toScreen: location)
            let deltaX = params["deltaX"] as? Double ?? 0
            let deltaY = params["deltaY"] as? Double ?? 0
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: Int32(-deltaY), wheel2: Int32(-deltaX), wheel3: 0) else { return }
            let screenHeight = NSScreen.screens.first?.frame.height ?? 0
            event.location = CGPoint(x: screenPoint.x, y: screenHeight - screenPoint.y)
            event.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
            if let wheel = NSEvent(cgEvent: event) { webView.scrollWheel(with: wheel) }
            return
        default:
            throw Self.error("Invalid mouse event type")
        }
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: flags,
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: clickCount, pressure: type == .leftMouseUp || type == .mouseMoved ? 0 : 1) else { return }
        switch type {
        case .leftMouseDown: webView.mouseDown(with: event)
        case .leftMouseUp: webView.mouseUp(with: event)
        case .rightMouseDown: webView.rightMouseDown(with: event)
        case .rightMouseUp: webView.rightMouseUp(with: event)
        case .otherMouseDown: webView.otherMouseDown(with: event)
        case .otherMouseUp: webView.otherMouseUp(with: event)
        case .leftMouseDragged: webView.mouseDragged(with: event)
        case .rightMouseDragged: webView.rightMouseDragged(with: event)
        default: webView.mouseMoved(with: event)
        }
    }

    private func dispatchKey(_ params: [String: Any], to webView: WKWebView) throws {
        guard let window = webView.window else { throw Self.error("The tab isn't on screen.") }
        focus(webView)
        let key = params["key"] as? String ?? ""
        let code = params["code"] as? String ?? ""
        let text = params["text"] as? String
        let flags = Self.modifierFlags(params)
        let keyCode = Self.keyCodes[code] ?? 0
        let special = Self.specialCharacters[key]
        let type = params["type"] as? String ?? "keyDown"
        if type == "char" {
            if let text, !text.isEmpty { webView.insertText(text) }
            return
        }
        // Editing commands the key would run, as on a Mac (selectAll, copy, …)
        if type != "keyUp", let commands = params["commands"] as? [String], !commands.isEmpty {
            for command in commands where Self.editingCommands.contains(command) {
                NSApp.sendAction(Selector(command + ":"), to: webView, from: nil)
            }
            return
        }
        let characters = type == "keyUp" ? (special ?? (key.count == 1 ? key : ""))
            : text.flatMap { $0.isEmpty ? nil : $0 } ?? special ?? (key.count == 1 ? key : "")
        guard let event = NSEvent.keyEvent(with: type == "keyUp" ? .keyUp : .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: special ?? (key.count == 1 ? key.lowercased() : characters),
                                           isARepeat: params["autoRepeat"] as? Bool ?? false, keyCode: keyCode) else { return }
        if type == "keyUp" { webView.keyUp(with: event) } else { webView.keyDown(with: event) }
    }

    /// The editing commands a key may run (`Input.dispatchKeyEvent`'s
    /// `commands`), NSResponder's: never any other selector
    private static let editingCommands: Set<String> = [
        "selectAll", "copy", "cut", "paste", "pasteAndMatchStyle", "undo", "redo",
        "deleteBackward", "deleteForward", "deleteWordBackward", "deleteWordForward",
        "deleteToBeginningOfLine", "deleteToEndOfLine", "deleteToBeginningOfParagraph", "deleteToEndOfParagraph",
        "insertNewline", "insertTab", "insertBacktab", "insertLineBreak", "insertParagraphSeparator",
        "moveLeft", "moveRight", "moveUp", "moveDown", "moveWordLeft", "moveWordRight",
        "moveToBeginningOfLine", "moveToEndOfLine", "moveToBeginningOfParagraph", "moveToEndOfParagraph",
        "moveToBeginningOfDocument", "moveToEndOfDocument", "moveLeftAndModifySelection", "moveRightAndModifySelection",
        "moveUpAndModifySelection", "moveDownAndModifySelection", "moveWordLeftAndModifySelection",
        "moveWordRightAndModifySelection", "moveToBeginningOfLineAndModifySelection", "moveToEndOfLineAndModifySelection",
        "moveToBeginningOfDocumentAndModifySelection", "moveToEndOfDocumentAndModifySelection",
        "scrollPageUp", "scrollPageDown", "scrollToBeginningOfDocument", "scrollToEndOfDocument",
        "pageUp", "pageDown", "transpose", "yank",
    ]

    private static let keyCodes: [String: UInt16] = {
        var codes: [String: UInt16] = [
            "Enter": 36, "NumpadEnter": 76, "Tab": 48, "Space": 49, "Backspace": 51, "Escape": 53, "Delete": 117,
            "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126, "Home": 115, "End": 119,
            "PageUp": 116, "PageDown": 121, "Minus": 27, "Equal": 24, "BracketLeft": 33, "BracketRight": 30,
            "Backslash": 42, "Semicolon": 41, "Quote": 39, "Comma": 43, "Period": 47, "Slash": 44, "Backquote": 50,
            "ShiftLeft": 56, "ShiftRight": 60, "ControlLeft": 59, "ControlRight": 62, "AltLeft": 58, "AltRight": 61,
            "MetaLeft": 55, "MetaRight": 54, "CapsLock": 57,
        ]
        let letters: [(Character, UInt16)] = [("A", 0), ("S", 1), ("D", 2), ("F", 3), ("H", 4), ("G", 5), ("Z", 6), ("X", 7),
            ("C", 8), ("V", 9), ("B", 11), ("Q", 12), ("W", 13), ("E", 14), ("R", 15), ("Y", 16), ("T", 17), ("O", 31),
            ("U", 32), ("I", 34), ("P", 35), ("L", 37), ("J", 38), ("K", 40), ("N", 45), ("M", 46)]
        for (letter, code) in letters { codes["Key\(letter)"] = code }
        let digits: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
        for (digit, code) in digits.enumerated() { codes["Digit\(digit)"] = code }
        return codes
    }()

    private static let specialCharacters: [String: String] = [
        "Enter": "\r", "Tab": "\t", "Backspace": "\u{7F}", "Escape": "\u{1B}",
        "Delete": String(UnicodeScalar(NSDeleteFunctionKey)!), "ArrowUp": String(UnicodeScalar(NSUpArrowFunctionKey)!),
        "ArrowDown": String(UnicodeScalar(NSDownArrowFunctionKey)!), "ArrowLeft": String(UnicodeScalar(NSLeftArrowFunctionKey)!),
        "ArrowRight": String(UnicodeScalar(NSRightArrowFunctionKey)!), "Home": String(UnicodeScalar(NSHomeFunctionKey)!),
        "End": String(UnicodeScalar(NSEndFunctionKey)!), "PageUp": String(UnicodeScalar(NSPageUpFunctionKey)!),
        "PageDown": String(UnicodeScalar(NSPageDownFunctionKey)!),
    ]

    // MARK: - Navigation events

    /// The page's loads and new documents, as CDP's Page and Runtime events
    /// The page's loads, as CDP's Page events; new documents come from
    /// `documentDidCommit`
    private func observe(_ session: Session) {
        guard let tab = session.tab else { return }
        tab.$isLoading.removeDuplicates().dropFirst()
            .sink { [weak self, weak session] loading in
                guard let self, let session, session.pageEnabled else { return }
                if loading {
                    self.emit("Page.frameStartedLoading", ["frameId": session.frameID], in: session)
                } else {
                    self.documentDidLoad(in: session)
                }
            }
            .store(in: &session.observations)
        tab.$url.removeDuplicates().dropFirst()
            .sink { [weak self, weak session] url in
                guard let self, let session, let tab = session.tab else { return }
                guard Self.isWebPage(url) else {
                    self.end(session, reason: "target_closed")
                    return
                }
                guard !tab.isLoading, url != session.lastURL else { return }
                session.lastURL = url
                if session.pageEnabled {
                    self.emit("Page.navigatedWithinDocument", ["frameId": session.frameID, "url": url], in: session)
                }
            }
            .store(in: &session.observations)
    }

    private func newDocument(in session: Session) {
        guard let tab = session.tab else { return }
        session.lastURL = tab.url
        session.mainContextID = takeContextID()
        session.worlds = Dictionary(uniqueKeysWithValues: session.newDocumentWorlds.map { (takeContextID(), $0) })
        if session.pageEnabled {
            emit("Page.frameNavigated", ["frame": frameInfo(of: session, tab: tab), "type": "Navigation"], in: session)
        }
        if session.runtimeEnabled {
            emit("Runtime.executionContextsCleared", [:], in: session)
            announceContexts(in: session)
        }
        // Bindings first: a script for new documents may use one
        let bindings = session.bindings
        let scripts = session.newDocumentScripts
        Task { [weak self, weak session] in
            guard let self, let session else { return }
            for (name, world) in bindings { try? await self.installBinding(name, world: world, in: session) }
            for script in scripts where !script.source.isEmpty {
                try? await self.runScript(script.source, world: script.world, in: session)
            }
        }
    }

    private func documentDidLoad(in session: Session) {
        let time = Date().timeIntervalSince1970
        emit("Page.domContentEventFired", ["timestamp": time], in: session)
        emit("Page.loadEventFired", ["timestamp": time], in: session)
        for name in ["DOMContentLoaded", "load", "networkAlmostIdle", "networkIdle"] {
            emit("Page.lifecycleEvent", ["frameId": session.frameID, "loaderId": session.frameID, "name": name, "timestamp": time], in: session)
        }
        emit("Page.frameStoppedLoading", ["frameId": session.frameID], in: session)
    }

    // MARK: - Bindings and scripts for new documents

    /// A `Runtime.addBinding` function in the world: each call comes back
    /// as `Runtime.bindingCalled`, through the session's script message
    /// handler, which is only in the worlds it has bindings in
    private func installBinding(_ name: String, world: String, in session: Session) async throws {
        guard let tab = session.tab else { return }
        let webView = try await webView(of: tab, onScreen: false)
        if session.bindingWebView !== webView {
            session.bindingWorlds = []
            session.bindingWebView = webView
        }
        let contentWorld = contentWorld(world, of: session)
        if !session.bindingWorlds.contains(world) {
            let controller = webView.configuration.userContentController
            // Adding a name twice raises
            controller.removeScriptMessageHandler(forName: session.bindingHandler, contentWorld: contentWorld)
            controller.add(bindingRelay, contentWorld: contentWorld, name: session.bindingHandler)
            session.bindingWorlds.insert(world)
        }
        _ = try await webView.callAsyncJavaScript(#"""
            const post = globalThis.webkit.messageHandlers[handler];
            globalThis[name] = (payload) => { post.postMessage({ name, payload: String(payload) }); };
            """#, arguments: ["name": name, "handler": session.bindingHandler], in: nil, contentWorld: contentWorld)
    }

    fileprivate func bindingCalled(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let name = body["name"] as? String,
              let session = allSessions.first(where: {
                  $0.bindingHandler == message.name && $0.bindingWebView === message.webView
              }),
              let world = session.bindings[name], contentWorld(world, of: session) == message.world else { return }
        let contextID = world.isEmpty ? session.mainContextID
            : session.worlds.first(where: { $0.value == world })?.key ?? session.mainContextID
        emit("Runtime.bindingCalled", ["name": name, "payload": body["payload"] as? String ?? "",
                                       "executionContextId": contextID], in: session)
    }

    /// A script the extension gave, run in the document as it is
    private func runScript(_ source: String, world: String, in session: Session) async throws {
        guard let tab = session.tab else { return }
        // Its result may be anything, which WebKit then can't hand back
        _ = try? await webView(of: tab, onScreen: false)
            .evaluateJavaScript(source, in: nil, contentWorld: contentWorld(world, of: session))
    }

    /// A world by its CDP name, the page's for none; each extension's own
    private func contentWorld(_ name: String, of session: Session) -> WKContentWorld {
        name.isEmpty ? .page : .world(name: "klar-debugger.\(session.owner).\(name)")
    }

    private static func isIdentifier(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z_$][A-Za-z0-9_$]*$"#, options: .regularExpression) != nil
    }

    private func announceContexts(in session: Session) {
        emit("Runtime.executionContextCreated", ["context": contextInfo(session.mainContextID, name: "", in: session)], in: session)
        for (id, name) in session.worlds.sorted(by: { $0.key < $1.key }) {
            emit("Runtime.executionContextCreated", ["context": contextInfo(id, name: name, in: session)], in: session)
        }
    }

    // MARK: - Helpers

    private func takeContextID() -> Int {
        defer { nextContextID += 1 }
        return nextContextID
    }

    private func contextInfo(_ id: Int, name: String, in session: Session) -> [String: Any] {
        ["id": id, "origin": Self.origin(of: session.tab?.url ?? ""), "name": name, "uniqueId": "klar-\(id)",
         "auxData": ["isDefault": name.isEmpty, "type": name.isEmpty ? "default" : "isolated", "frameId": session.frameID]]
    }

    private func frameInfo(of session: Session, tab: BrowserTab) -> [String: Any] {
        ["id": session.frameID, "loaderId": session.frameID, "url": tab.url, "domainAndRegistry": "",
         "securityOrigin": Self.origin(of: tab.url), "mimeType": "text/html", "secureContextType": "Secure",
         "crossOriginIsolatedContextType": "NotIsolated", "gatedAPIFeatures": [String]()]
    }

    private func targetInfo(of session: Session, tab: BrowserTab) -> [String: Any] {
        // A tab's main frame has its target's ID, as in Chrome
        ["targetId": session.frameID, "type": "page", "title": tab.title, "url": tab.url, "attached": true,
         "canAccessOpener": false, "browserContextId": "default"]
    }

    private static func origin(of address: String) -> String {
        guard let url = URL(string: address), let scheme = url.scheme, let host = url.host() else { return "null" }
        return url.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }

    private static func isWebPage(_ address: String) -> Bool {
        guard let scheme = URL(string: address)?.scheme?.lowercased() else { return false }
        return ["http", "https"].contains(scheme) || address == "about:blank"
    }

    /// The tab's web view. While an extension controls a tab, its web view
    /// stays in its window in the background too
    /// (`TabWebViewCoordinator.keepsWebViewInWindow`), so what needs the page
    /// in a window (input, a screenshot) works there without selecting it,
    /// as in Chrome; a moment is allowed for it to join after attaching.
    private func webView(of tab: BrowserTab, onScreen: Bool = true) async throws -> WKWebView {
        func current() -> WKWebView? {
            guard let webView = TabWebViewCoordinator.coordinator(for: tab.id)?.webView else { return nil }
            return !onScreen || webView.window != nil ? webView : nil
        }
        for attempt in 0..<20 {
            if let webView = current() { return webView }
            if attempt == 0, TabWebViewCoordinator.coordinator(for: tab.id) == nil, tab.isEmpty {
                throw Self.error("The tab has no page yet.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Self.error(TabWebViewCoordinator.coordinator(for: tab.id) == nil
                         ? "The tab isn't loaded." : "The tab isn't in a window.")
    }

    /// What a script command ran and how it ended, for the trace
    private static func traceDetail(_ command: String, params: [String: Any], result: Any?) -> String {
        guard command.hasPrefix("Runtime.") else { return "" }
        let code = (params["expression"] ?? params["functionDeclaration"]) as? String ?? ""
        let context = params["contextId"] ?? params["executionContextId"] ?? params["objectId"] ?? "main"
        let exception = ((result as? [String: Any])?["exceptionDetails"] as? [String: Any])?["text"] as? String
        let start = code.replacingOccurrences(of: "\n", with: " ").prefix(60)
        return " [\(context)] \(start)\(exception.map { " THREW \($0.prefix(80))" } ?? "")"
    }

    private func trace(_ owner: String, _ detail: String) {
        #if DEBUG
        guard ExtensionPageCompatibility.tracesChatGPT, owner == ExtensionPageCompatibility.chatGPTExtensionID else { return }
        logInfo(.extensions, "ChatGPT debugger \(detail.prefix(240))")
        #endif
    }

    private static func error(_ message: String) -> ExtensionManager.DelegateError {
        .unavailable(message)
    }
}

/// Hands a binding's call to the debugger. WebKit keeps its handlers
/// strongly; this one keeps the debugger weakly.
@MainActor
private final class BindingRelay: NSObject, WKScriptMessageHandler {
    private weak var owner: ExtensionDebuggerCompatibility?

    init(owner: ExtensionDebuggerCompatibility) {
        self.owner = owner
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.bindingCalled(message)
    }
}
