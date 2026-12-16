import Foundation

/// Stand-ins for Chrome extension APIs WebKit doesn't have, so a store
/// extension that touches them still starts. Without them, a background
/// script that calls, say, `chrome.webNavigation.onHistoryStateUpdated
/// .addListener` while starting up stops there with a TypeError, before it
/// sets anything else up — iCloud Passwords never reached its Mac helper.
///
/// Klar writes `klar-compat.js` into each store extension's folder and runs
/// it before the extension's own code: first in each of its HTML pages, and
/// through a small wrapper for the background service worker (or first among
/// `background.scripts`). Unpacked extensions are left as their developer
/// wrote them.
nonisolated enum ExtensionCompatibility {
    /// Permissions whose APIs the stand-ins provide, so they aren't listed
    /// as unsupported.
    static let standInPermissions: Set<String> = ["privacy", "declarativeContent"]

    /// The Chrome Klar is to store extensions and the store's update
    /// service, which leaves out versions that need a newer Chrome.
    static let chromeVersion = "140.0.0.0"
    static let chromeUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chromeVersion) Safari/537.36"

    /// The script message handler a popup's window.close() reaches
    /// (ExtensionPopupCloser).
    static let closePopupHandler = "klarCloseExtensionPopup"

    /// The script message handler an offscreen document's first
    /// runtime.onMessage or onConnect listener reaches
    /// (`ExtensionHostedPage`): until then a message sent to it finds no one.
    static let offscreenListeningHandler = "klarOffscreenListening"

    /// What the script calls to have WebKit set runtime.lastError: it always
    /// fails, with the message it's sent.
    static let lastErrorAPI = "lastError"

    private static let scriptName = "klar-compat.js"
    private static let backgroundWrapperName = "klar-background.js"

    /// Adds the stand-ins to a store extension's folder, before WebKit reads
    /// it. Cheap once the folder has the current ones.
    static func prepare(_ folder: URL) {
        let scriptURL = folder.appendingPathComponent(scriptName)
        let current = Data(script.utf8)
        guard (try? Data(contentsOf: scriptURL)) != current else { return }
        do {
            try runBeforeBackground(in: folder)
            runBeforePages(in: folder)
            // Last, so a folder is only marked done once it's patched.
            try current.write(to: scriptURL, options: .atomic)
        } catch {
            logError(.extensions, "Couldn't add stand-ins to \(folder.path): \(error.localizedDescription)")
        }
    }

    /// Points the manifest's background at a wrapper that loads the
    /// stand-ins first; the extension's own files stay as they are.
    private static func runBeforeBackground(in folder: URL) throws {
        let manifestURL = folder.appendingPathComponent("manifest.json")
        guard var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any],
              var background = manifest["background"] as? [String: Any] else { return }
        var changed = false

        if let worker = background["service_worker"] as? String, worker != backgroundWrapperName {
            let paths = ["/\(scriptName)", "/" + worker.trimmingPrefix("./").trimmingPrefix("/")].map(javaScriptString)
            let wrapper = background["type"] as? String == "module"
                ? paths.map { "import \($0);" }.joined(separator: "\n")
                : "importScripts(\(paths.joined(separator: ", ")));"
            try Data((wrapper + "\n").utf8).write(to: folder.appendingPathComponent(backgroundWrapperName), options: .atomic)
            background["service_worker"] = backgroundWrapperName
            changed = true
        }
        if var scripts = background["scripts"] as? [String], scripts.first != scriptName {
            scripts.insert(scriptName, at: 0)
            background["scripts"] = scripts
            changed = true
        }
        guard changed else { return }

        manifest["background"] = background
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: manifestURL, options: .atomic)
    }

    /// Loads the stand-ins first in each page with scripts: the popup,
    /// options, a background page, and pages the extension opens in tabs.
    private static func runBeforePages(in folder: URL) {
        let tag = "<script src=\"/\(scriptName)\"></script>"
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in files where ["html", "htm"].contains(url.pathExtension.lowercased()) {
            guard var html = try? String(contentsOf: url, encoding: .utf8),
                  !html.contains(scriptName),
                  let firstScript = html.range(of: "<script", options: .caseInsensitive) else { continue }
            // Right after <head>, or else just before the first script.
            let head = html.range(of: #"<head(\s[^>]*)?>"#, options: [.regularExpression, .caseInsensitive])
            html.insert(contentsOf: tag, at: head?.upperBound ?? firstScript.lowerBound)
            do {
                try html.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                logError(.extensions, "Couldn't add stand-ins to \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    private static func javaScriptString(_ string: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: string, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    /// Only adds what's missing, so it does nothing once WebKit implements
    /// an API itself — but for the user agent, which says Chrome.
    private static let script = #"""
    // Added by Klar: stand-ins for Chrome extension APIs that Klar's engine
    // doesn't have, so code that uses them keeps running.
    (() => {
      "use strict";
      const roots = [...new Set([globalThis.chrome, globalThis.browser])].filter(Boolean);
      if (roots.length === 0) return;
      const manifest = roots[0].runtime?.getManifest?.() ?? {};
      const permissions = new Set(manifest.permissions ?? []);

      // Chrome's sandboxed pages (the manifest's sandbox.pages) get an origin
      // of their own, without the extension's APIs, under the sandbox policy,
      // where they can use eval and blob: workers. WebKit loads them as
      // ordinary extension pages; in the views Klar makes for extension pages
      // (offscreen documents, side panels, popup windows), Klar serves them
      // as Chrome does, and iframes of them are pointed there.
      const sandboxBase = globalThis.klarSandboxPages;
      const sandboxPages = new Set((manifest.sandbox?.pages ?? []).map((page) => String(page).replace(/^\//, "")));
      if (typeof sandboxBase === "string" && sandboxPages.size > 0 && typeof HTMLIFrameElement === "function") {
        const sandboxed = (value) => {
          let url;
          try { url = new URL(String(value), location.href); } catch { return value; }
          if (url.protocol !== location.protocol || url.host !== location.host) return value;
          let path;
          try { path = decodeURIComponent(url.pathname.slice(1)); } catch { return value; }
          return sandboxPages.has(path) ? sandboxBase + url.pathname.slice(1) + url.search + url.hash : value;
        };
        const source = Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype, "src");
        if (source?.set) {
          Object.defineProperty(HTMLIFrameElement.prototype, "src", {
            ...source,
            set(value) { source.set.call(this, sandboxed(value)); },
          });
        }
        const setAttribute = Element.prototype.setAttribute;
        Element.prototype.setAttribute = function (name, value) {
          const isSource = this instanceof HTMLIFrameElement && String(name).toLowerCase() === "src";
          return setAttribute.call(this, name, isSource ? sandboxed(value) : value);
        };
        // Iframes in the page's own markup
        if (typeof document === "object") {
          new MutationObserver((records) => {
            for (const record of records) {
              for (const node of record.addedNodes) {
                for (const frame of node instanceof HTMLIFrameElement ? [node] : node.querySelectorAll?.("iframe[src]") ?? []) {
                  const address = frame.getAttribute("src");
                  if (address && sandboxed(address) !== address) frame.setAttribute("src", address);
                }
              }
            }
          }).observe(document, { subtree: true, childList: true });
        }
      }

      // These are Chrome extensions, so they're told they're in Chrome, as
      // the store is. WebKit's own user agent names no browser: a password
      // manager's popup stopped at that, and told it's Safari, it waited on
      // the native app of its Safari version. Requests keep WebKit's.
      const userAgent = \#(javaScriptString(chromeUserAgent));
      const navigatorValues = { userAgent, appVersion: userAgent.replace(/^Mozilla\//, ""), vendor: "Google Inc." };
      for (const [name, value] of Object.entries(navigatorValues)) {
        if (!(name in navigator)) continue;
        try {
          Object.defineProperty(Object.getPrototypeOf(navigator), name, { get: () => value, configurable: true });
        } catch {}
      }

      // A popup closes when its page calls window.close(), as in Chrome.
      // WebKit only lets a script close a window it opened, or one with no
      // history, which a popup that routes within itself has: a password
      // manager's stayed open after logging out, on a page whose background was gone.
      if (typeof window === "object") {
        const close = window.close;
        window.close = function () {
          globalThis.webkit?.messageHandlers?.[\#(javaScriptString(closePopupHandler))]?.postMessage(null);
          return close.call(this);
        };
      }

      // Chrome has the symbols that `using` declarations dispose with, and
      // compiled code that has them throws without them (a password
      // manager's unlock screen). The extension's own disposable objects take theirs.
      for (const name of ["dispose", "asyncDispose"]) {
        if (typeof Symbol[name] !== "symbol") {
          Object.defineProperty(Symbol, name, { value: Symbol(`Symbol.${name}`) });
        }
      }

      // WebKit runs an extension's service worker on the main thread, where
      // opening a WebSocket waits for the main thread to set it up: the
      // worker waits on itself for good, and turning the extension off and
      // on can't stop it (a password manager froze connecting to its
      // notifications server once logged in, its popup spinning until Klar quit). There a
      // socket fails as one to a server that can't be reached does.
      const isServiceWorker = typeof ServiceWorkerGlobalScope === "function" && self instanceof ServiceWorkerGlobalScope;
      if (isServiceWorker) {
        class UnavailableWebSocket extends EventTarget {
          #readyState = 0;
          constructor(url) {
            super();
            const address = new URL(url, location.href);
            if (!["ws:", "wss:", "http:", "https:"].includes(address.protocol)) {
              throw new DOMException(`The URL's scheme must be either 'ws' or 'wss'.`, "SyntaxError");
            }
            this.url = address.href.replace(/^http/, "ws");
            setTimeout(() => {
              this.#readyState = 3;
              const error = new Event("error");
              this.dispatchEvent(error);
              this.onerror?.(error);
              const close = typeof CloseEvent === "function"
                ? new CloseEvent("close", { code: 1006, wasClean: false })
                : Object.assign(new Event("close"), { code: 1006, reason: "", wasClean: false });
              this.dispatchEvent(close);
              this.onclose?.(close);
            });
          }
          get readyState() { return this.#readyState; }
          get bufferedAmount() { return 0; }
          get protocol() { return ""; }
          get extensions() { return ""; }
          send() {
            if (this.#readyState === 0) throw new DOMException("WebSocket is still connecting.", "InvalidStateError");
          }
          close() {}
        }
        UnavailableWebSocket.prototype.binaryType = "blob";
        for (const [index, name] of ["CONNECTING", "OPEN", "CLOSING", "CLOSED"].entries()) {
          UnavailableWebSocket[name] = UnavailableWebSocket.prototype[name] = index;
        }
        globalThis.WebSocket = UnavailableWebSocket;
      }

      // WebKit hands out its API objects (chrome.scripting…) from a weak
      // cache: what's added to one is gone once it's collected, and the
      // next access makes another. The ones changed here are kept for good.
      const kept = new Set();
      Object.defineProperty(globalThis, Symbol("klar-compat"), { value: kept });
      const keep = (object) => void kept.add(object);

      const fill = (object, name, value) => {
        if (!object || object[name] != null) return;
        try {
          object[name] = value;
          keep(object);
        } catch {}
      };

      // An event that never fires.
      const event = () => {
        const listeners = new Set();
        return {
          addListener: (listener) => void listeners.add(listener),
          removeListener: (listener) => void listeners.delete(listener),
          hasListener: (listener) => listeners.has(listener),
          hasListeners: () => listeners.size > 0,
        };
      };

      // Answers through the callback when there is one, else a promise.
      const reply = (value, callback) => {
        if (typeof callback !== "function") return Promise.resolve(value);
        queueMicrotask(() => callback(value));
      };
      const callbackIn = (args) => args.find((arg) => typeof arg === "function");

      // The native channel identifies the calling extension. Capture it before
      // hiding the transport-only grant from extensions that never requested it.
      const nativeRequests = new Map(roots.map((root) =>
        [root, root.runtime?.sendNativeMessage?.bind(root.runtime)]));
      const nativeConnections = new Map(roots.map((root) =>
        [root, root.runtime?.connectNative?.bind(root.runtime)]));
      const wantsDownloads = permissions.has("downloads");
      const klarAPIs = [\#(ExtensionPageCompatibility.transportPermissions.sorted().map(javaScriptString).joined(separator: ", "))];
      const usesKlarAPIs = klarAPIs.some((name) => permissions.has(name));
      const eventsHostPrefix = \#(javaScriptString(ExtensionLibraryCompatibility.eventsHostPrefix));
      const declaresNativeMessaging = permissions.has("nativeMessaging");
      const optionalNativeMessaging = manifest.optional_permissions?.includes("nativeMessaging");
      const privateTransport = usesKlarAPIs && !declaresNativeMessaging && !optionalNativeMessaging;
      const canUseTransport = declaresNativeMessaging || !optionalNativeMessaging;
      const offscreenReasons = [\#(ExtensionPageCompatibility.offscreenReasons.map(javaScriptString).joined(separator: ", "))];
      const hostedContextLookups = new WeakSet();

      // An offscreen page uses runtime messaging to talk to its extension.
      if (globalThis.klarOffscreenDocument) {
        // createDocument resolves once the document listens: its extension
        // sends it a message right away, which would otherwise find no one.
        const listening = () => setTimeout(() =>
          globalThis.webkit?.messageHandlers?.[\#(javaScriptString(offscreenListeningHandler))]?.postMessage(null));
        for (const root of roots) {
          for (const name of ["onMessage", "onConnect"]) {
            const event = root.runtime?.[name];
            const addListener = event?.addListener;
            if (typeof addListener !== "function") continue;
            try {
              event.addListener = function (...args) {
                const result = addListener.apply(this, args);
                listening();
                return result;
              };
              keep(event);
            } catch {}
          }
        }
        for (const root of roots) {
          for (const key of Reflect.ownKeys(root)) {
            if (key === "runtime") continue;
            try { Object.defineProperty(root, key, { value: undefined, configurable: true }); } catch {}
          }
          for (const key of ["sendNativeMessage", "connectNative"]) {
            try { Object.defineProperty(root.runtime, key, { value: undefined, configurable: true }); } catch {}
          }
        }
        return;
      }

      for (const chrome of roots) {
        const events = {
          runtime: ["onSuspendCanceled", "onUpdateAvailable", "onRestartRequired"],
          tabs: ["onZoomChange"],
          windows: ["onBoundsChanged"],
          webNavigation: ["onHistoryStateUpdated", "onReferenceFragmentUpdated", "onTabReplaced", "onCreatedNavigationTarget"],
        };
        for (const [namespace, names] of Object.entries(events)) {
          for (const name of names) fill(chrome[namespace], name, event());
        }

        // ChatGPT registers these listeners before its background startup
        // completes. Accept the subscriptions so its sign-in handler can run,
        // where Klar's own debugger and downloads can't be had.
        if (isServiceWorker && !canUseTransport) {
          const workerEvents = { debugger: ["onDetach", "onEvent"], downloads: ["onCreated", "onChanged"] };
          for (const [namespace, names] of Object.entries(workerEvents)) {
            if (!permissions.has(namespace)) continue;
            fill(chrome, namespace, {});
            for (const name of names) fill(chrome[namespace], name, event());
          }
        }

        const toolbarAction = chrome.action ?? chrome.browserAction;
        fill(toolbarAction, "setBadgeTextColor", (...args) => reply(undefined, callbackIn(args)));

        // WebKit takes the world a script runs in as a plain string.
        fill(chrome.scripting, "ExecutionWorld", Object.freeze({ ISOLATED: "ISOLATED", MAIN: "MAIN" }));

        // WebKit throws for a permission it doesn't know (privacy, offscreen,
        // idle…), where Chrome answers: a password manager's popup stayed blank
        // after asking whether it may use privacy. One the manifest lists is
        // granted, as in Chrome; one it only may ask for isn't, and can't be.
        const unknownPermission = (error) => /'([^']+)' is not a valid permission/.exec(error?.message ?? "")?.[1];
        const without = (request, unknown) =>
          ({ ...request, permissions: (request.permissions ?? []).filter((permission) => permission !== unknown) });
        const permissionsAPI = chrome.permissions;
        const answerUnknown = (name, answer) => {
          const original = permissionsAPI?.[name];
          if (typeof original !== "function") return;
          try {
            permissionsAPI[name] = (request = {}, ...rest) => {
              try {
                return original.call(permissionsAPI, request, ...rest);
              } catch (error) {
                const unknown = unknownPermission(error);
                if (unknown == null) throw error;
                return answer(request, unknown, rest);
              }
            };
            keep(permissionsAPI);
          } catch {}
        };
        answerUnknown("contains", (request, unknown, rest) => permissions.has(unknown)
          ? permissionsAPI.contains(without(request, unknown), ...rest)
          : reply(false, callbackIn(rest)));
        answerUnknown("request", (request, unknown, rest) => reply(false, callbackIn(rest)));
        answerUnknown("remove", (request, unknown, rest) => permissionsAPI.remove(without(request, unknown), ...rest));

        const runtime = chrome.runtime;
        const respond = (promise, callback) => {
          if (typeof callback !== "function") return promise;
          promise.then(
            (value) => value === undefined ? callback() : callback(value),
            // Only WebKit can set runtime.lastError, which it does for the
            // callback of a call of its own that failed: one to Klar that
            // fails with this error.
            (error) => sendNative
              ? sendNative(klarHost, { api: lastErrorAPI, options: { message: String(error?.message ?? error) } }, () => callback())
              : callback(),
          );
        };

        if (privateTransport) {
          for (const name of ["sendNativeMessage", "connectNative"]) {
            try {
              Object.defineProperty(runtime, name, { value: undefined, configurable: true });
              keep(runtime);
            } catch {}
          }
          for (const name of ["contains", "request", "remove"]) {
            const original = permissionsAPI?.[name]?.bind(permissionsAPI);
            if (!original) continue;
            try {
              permissionsAPI[name] = (request, ...rest) => request?.permissions?.includes("nativeMessaging")
                ? reply(false, callbackIn(rest)) : original(request, ...rest);
              keep(permissionsAPI);
            } catch {}
          }
          const getAll = permissionsAPI?.getAll?.bind(permissionsAPI);
          if (getAll) {
            try {
              permissionsAPI.getAll = (callback) => respond(getAll().then((granted) => ({
                ...granted, permissions: (granted.permissions ?? []).filter((name) => name !== "nativeMessaging"),
              })), callback);
              keep(permissionsAPI);
            } catch {}
          }
        }

        const sendNative = canUseTransport ? nativeRequests.get(chrome) : undefined;
        const klarHost = \#(javaScriptString(ExtensionPageCompatibility.host));
        const lastErrorAPI = \#(javaScriptString(lastErrorAPI));
        // Klar's errors in its own words, which are Chrome's where an
        // extension may look for them: WebKit puts the call's name first.
        const sendToKlar = (message) => sendNative(klarHost, message).catch((error) => {
          throw new Error(String(error?.message ?? error).replace(/^Invalid call to runtime\.sendNativeMessage\(\)\. /, ""));
        });
        // The ChatGPT extension's worker, and whether a Debug build traces its
        // browser connection (ExtensionPageCompatibility.tracesChatGPT): each
        // call to Klar's APIs is logged with its time and whether it failed,
        // never what it carried.
        const isChatGPTWorker = isServiceWorker
          && runtime.id === \#(javaScriptString(ExtensionPageCompatibility.chatGPTExtensionID));
        const tracesChatGPT = isChatGPTWorker && \#(ExtensionPageCompatibility.tracesChatGPT ? "true" : "false");
        const tracesKlarCalls = tracesChatGPT;
        const traceKlarCall = (detail) => sendNative?.(klarHost, {
          api: "sidePanel", method: "reportWorkerStatus", options: { step: "klar api", detail: String(detail).slice(0, 300) },
        })?.catch?.(() => {});
        const requestKlar = async (api, method, options = {}, target) => {
          if (!sendNative) throw new Error("Klar couldn't reach the extension API.");
          // The debugger traces its commands itself (ExtensionDebuggerCompatibility)
          if (!tracesKlarCalls || api === "debugger" || (api === "sidePanel" && ["reportWorkerStatus", "getContexts", "chatGPTSession"].includes(method))) {
            return sendToKlar({ api, method, options, target });
          }
          const started = performance.now();
          let done = false;
          const slow = setTimeout(() => { if (!done) traceKlarCall(`${api}.${method} still waiting after 5 s`); }, 5000);
          try {
            const result = await sendToKlar({ api, method, options, target });
            traceKlarCall(`${api}.${method} after ${Math.round(performance.now() - started)} ms: ok`);
            return result;
          } catch (error) {
            traceKlarCall(`${api}.${method} after ${Math.round(performance.now() - started)} ms: ${error?.message ?? error}`);
            throw error;
          } finally {
            done = true;
            clearTimeout(slow);
          }
        };

        if (isChatGPTWorker && chrome === roots[0] && sendNative) {
          const fetchRequest = globalThis.fetch.bind(globalThis);
          const outcomes = new Map();
          const report = (step, status, sessionShape) => {
            if (!tracesChatGPT) return;
            const outcome = [status, sessionShape].join("/");
            if (outcomes.get(step) === outcome) return;
            outcomes.set(step, outcome);
            requestKlar("sidePanel", "reportWorkerStatus", { step, status, sessionShape }).catch(() => {});
          };
          // WebKit leaves chatgpt.com's SameSite=Lax cookies out of the worker's
          // own session lookup: Klar makes it with the browser's cookies
          // (ChatGPTWorkerSession), so the worker is signed in as in Chrome.
          const sessionFromKlar = async () => {
            const { status, body } = await requestKlar("sidePanel", "chatGPTSession");
            const empty = [101, 204, 205, 304].includes(status);
            return new Response(empty ? null : body, { status, headers: { "Content-Type": "application/json" } });
          };
          // Its identity for browser control too (/backend-api/aura/…), which
          // needs the account's cookies besides the chat API's token: Klar
          // makes the GET with the headers the worker set and the cookies.
          const isKlarRequest = (url, method) => method === "GET" && url.origin === "https://chatgpt.com"
            && url.pathname.startsWith("/backend-api/aura/");
          const requestFromKlar = async (url, input, init) => {
            const headers = Object.fromEntries(new Headers(init?.headers ?? (input instanceof Request ? input.headers : undefined)));
            const { status, body } = await requestKlar("sidePanel", "chatGPTRequest",
                                                       { path: url.pathname, query: url.search.slice(1), headers });
            const empty = [101, 204, 205, 304].includes(status);
            return new Response(empty ? null : body, { status, headers: { "Content-Type": "application/json" } });
          };
          // The tools ChatGPT calls (names only), from the tunnel's requests, and
          // the error text of a call that fails, from the answer the worker sends.
          const reportTool = (step, detail) => tracesChatGPT
            && requestKlar("sidePanel", "reportWorkerStatus", { step, detail: String(detail).slice(0, 300) }).catch(() => {});
          const reportToolCalls = (value, depth = 0) => {
            if (!value || typeof value !== "object" || depth > 6) return;
            if (value.method === "tools/call" && typeof value.params?.name === "string") {
              reportTool("tool call", value.params.name);
              return;
            }
            for (const child of Object.values(value)) reportToolCalls(child, depth + 1);
          };
          const reportToolFailure = (body) => {
            try {
              const answer = JSON.parse(body)?.resp_json;
              const result = answer?.result;
              const text = answer?.error?.message
                ?? (result?.isError ? result.content?.find?.((item) => item?.type === "text")?.text : undefined);
              if (text) reportTool("tool error", text);
            } catch {}
          };
          // How the offscreen kernel answers the worker: the reply's shape and
          // time only, never its contents.
          const sendRuntimeMessage = runtime.sendMessage?.bind(runtime);
          if (tracesChatGPT && sendRuntimeMessage) {
            try {
              runtime.sendMessage = (...args) => {
                const message = args.find((arg) => arg && typeof arg === "object" && typeof arg.type === "string");
                const result = sendRuntimeMessage(...args);
                if (message?.type.startsWith("js-kernel:") && typeof result?.then === "function") {
                  const started = performance.now();
                  const elapsed = () => `${message.type} after ${Math.round(performance.now() - started)} ms`;
                  result.then((reply) => {
                    const failure = reply?.error ? `; ${reply.error.name ?? "Error"}: ${reply.error.message ?? ""}` : "";
                    const shape = reply === undefined || reply === null ? String(reply)
                      : typeof reply !== "object" ? typeof reply
                      : `keys ${Object.keys(reply).sort().join(",")}, ${reply.id === message.id ? "same id" : "other id"}${failure}`;
                    reportTool("kernel reply", `${elapsed()}: ${shape}`);
                  }, (error) => reportTool("kernel reply", `${elapsed()}: failed, ${error?.message ?? error}`));
                }
                return result;
              };
              keep(runtime);
            } catch {}
          }
          // Ports other pages open to the worker: their names, where from and
          // when they close
          if (tracesChatGPT) {
            runtime.onConnect.addListener((port) => {
              let from = "no url";
              try { const url = new URL(port.sender?.url ?? ""); from = url.pathname + (url.searchParams.has("scopeId") ? "?scopeId" : ""); } catch {}
              traceKlarCall(`port ${String(port.name).slice(0, 40)} from ${from}${port.sender?.tab ? " (tab)" : ""}${port.sender?.frameId != null ? ` frame ${port.sender.frameId}` : ""}`);
              port.onDisconnect.addListener(() => traceKlarCall(`port ${String(port.name).slice(0, 40)} closed`));
            });
          }
          // WebKit's own tab and window calls: method, time and failure only
          if (tracesChatGPT) {
            for (const [namespace, methods] of [["tabs", ["create", "update", "remove", "get", "query", "group", "ungroup",
                                                          "sendMessage", "captureVisibleTab", "reload", "goBack", "goForward"]],
                                                ["windows", ["create", "get", "getAll", "update"]],
                                                ["scripting", ["executeScript", "insertCSS", "removeCSS"]],
                                                ["storage.session", ["get", "set", "remove"]],
                                                ["permissions", ["contains", "request", "getAll"]]]) {
              const api = namespace.split(".").reduce((object, key) => object?.[key], chrome);
              for (const name of methods) {
                const original = api?.[name];
                if (typeof original !== "function") continue;
                try {
                  api[name] = (...args) => {
                    const started = performance.now();
                    const label = `${namespace}.${name}`;
                    const slow = setTimeout(() => traceKlarCall(`${label} still waiting after 5 s`), 5000);
                    const result = original.apply(api, args);
                    if (typeof result?.then !== "function") { clearTimeout(slow); return result; }
                    return result.then((value) => {
                      clearTimeout(slow);
                      if (name === "create" || name === "update" || namespace === "scripting" || performance.now() - started > 1000) {
                        const shape = namespace === "tabs" && value && typeof value === "object" && !Array.isArray(value)
                          ? ` (status ${value.status}, ${String(value.url ?? "no url").split(":")[0]})` : "";
                        traceKlarCall(`${label} after ${Math.round(performance.now() - started)} ms: ok${shape}`);
                      }
                      return value;
                    }, (error) => {
                      clearTimeout(slow);
                      traceKlarCall(`${label} after ${Math.round(performance.now() - started)} ms: ${error?.message ?? error}`);
                      throw error;
                    });
                  };
                } catch {}
              }
              keep(api);
            }
          }
          globalThis.fetch = (input, ...args) => {
            let url;
            try {
              url = new URL(input instanceof Request ? input.url : input, location.href);
            } catch { return fetchRequest(input, ...args); }
            if (tracesChatGPT && url.protocol === "https:" && /^\/v1\/tunnels\/[^/]+\/response$/.test(url.pathname)
                && typeof args[0]?.body === "string") {
              reportToolFailure(args[0].body);
            }
            const method = (input instanceof Request ? input.method : args[0]?.method ?? "GET").toUpperCase();
            const isSessionLookup = url.origin === "https://chatgpt.com" && url.pathname === "/api/auth/session"
              && method === "GET";
            const request = isSessionLookup
              ? sessionFromKlar().catch(() => fetchRequest(input, ...args))
              : isKlarRequest(url, method)
                ? requestFromKlar(url, input, args[0]).catch(() => fetchRequest(input, ...args))
                : fetchRequest(input, ...args);
            let step;
            if (url.origin === "https://chatgpt.com" && url.pathname === "/api/auth/session") {
              step = "worker session";
            } else if (url.origin === "https://chatgpt.com" && url.pathname === "/backend-api/browser-use/sessions") {
              step = "tunnel registration";
            } else if (url.protocol === "https:" && /^\/v1\/tunnels\/[^/]+\/poll$/.test(url.pathname)) {
              step = "tunnel polling";
            }
            if (!step && tracesChatGPT) {
              // Any other request: its method, address without the query, status and time
              const started = performance.now();
              const label = `fetch ${method} ${url.host}${url.pathname.replace(/[0-9a-f-]{20,}/gi, "…")}`;
              request.then((response) => {
                const elapsed = Math.round(performance.now() - started);
                if (!response.ok || elapsed > 1000) traceKlarCall(`${label} after ${elapsed} ms: HTTP ${response.status}`);
              }, (error) => traceKlarCall(`${label} after ${Math.round(performance.now() - started)} ms: ${error?.message ?? error}`));
            }
            if (!step || !tracesChatGPT) return request;
            request.then(async (response) => {
              if (step === "tunnel polling" && response.status === 200) {
                response.clone().json().then((json) => reportToolCalls(json), () => {});
              }
              if (step !== "worker session" || !response.ok) {
                report(step, response.status);
                return;
              }
              // Inspect only the shape of a clone. The worker still reads
              // its own response and the native side receives no field values.
              let sessionShape = "unreadable payload";
              try {
                const json = await response.clone().json();
                if (json && typeof json === "object" && !Array.isArray(json) && Object.keys(json).length === 0) {
                  sessionShape = "empty session";
                } else if (json && Object.hasOwn(json, "accessToken") && Object.hasOwn(json, "user")) {
                  sessionShape = "session fields present";
                } else {
                  sessionShape = "unexpected payload";
                }
              } catch {}
              report(step, response.status, sessionShape);
            }, () => report(step, 0));
            return request;
          };
        }

        // Chrome-style events of one of Klar's APIs, from a port Klar sends
        // `{ event, args }` on, open while anything listens. `mapArgs` can
        // complete the arguments before the listeners get them.
        const klarEvents = (api, names, mapArgs) => {
          const listeners = new Map(names.map((name) => [name, new Set()]));
          let port;
          const listen = () => {
            if (port) return;
            try {
              const connection = nativeConnections.get(chrome)?.(eventsHostPrefix + api);
              if (!connection) return;
              port = connection;
              connection.onMessage.addListener(async ({ event, args = [] } = {}) => {
                const callbacks = [...(listeners.get(event) ?? [])];
                if (callbacks.length === 0) return;
                let values = args;
                if (mapArgs) {
                  try { values = await mapArgs(args, event); } catch { return; }
                }
                for (const listener of callbacks) {
                  try { listener(...values); } catch (error) { console.error(error); }
                }
              });
              connection.onDisconnect.addListener(() => { if (port === connection) port = undefined; });
            } catch {}
          };
          return Object.fromEntries([...listeners].map(([name, callbacks]) => [name, {
            addListener(listener) {
              if (typeof listener !== "function") return;
              callbacks.add(listener);
              listen();
            },
            removeListener(listener) {
              callbacks.delete(listener);
              if (!port || [...listeners.values()].some((set) => set.size > 0)) return;
              const connection = port;
              port = undefined;
              connection.disconnect();
            },
            hasListener: (listener) => callbacks.has(listener),
            hasListeners: () => callbacks.size > 0,
          }]));
        };
        const unsupported = (name) => (...args) =>
          respond(Promise.reject(new Error(`Klar doesn't support ${name} yet.`)), callbackIn(args));
        // An optional first argument before the callback
        const optional = (args, fallback) =>
          typeof args[0] === "function" ? [fallback, args[0]] : [args[0] ?? fallback, args[1]];

        // Klar's downloads, but a private tab's
        if (wantsDownloads && sendNative && chrome.downloads?.download == null) {
          const call = (method, options) => requestKlar("downloads", method, options);
          const nothing = () => undefined;
          const downloads = {
            download: (options, callback) => respond(call("download", options ?? {}), callback),
            search: (query, callback) => respond(call("search", query ?? {}), callback),
            erase: (query, callback) => respond(call("erase", query ?? {}), callback),
            getFileIcon: (id, ...args) => {
              const [options, callback] = optional(args, {});
              return respond(call("getFileIcon", { ...options, id }), callback);
            },
            showDefaultFolder: () => void call("showDefaultFolder").catch(nothing),
            setShelfEnabled: () => undefined,
            setUiOptions: (options, callback) => respond(call("setUiOptions", options ?? {}).then(nothing), callback),
            drag: unsupported("downloads.drag"),
            ...klarEvents("downloads", ["onCreated", "onChanged", "onErased", "onDeterminingFilename"]),
          };
          for (const method of ["pause", "resume", "cancel", "open", "removeFile", "acceptDanger"]) {
            downloads[method] = (id, callback) => respond(call(method, { id }).then(nothing), callback);
          }
          downloads.show = (id) => void call("show", { id }).catch(nothing);
          fill(chrome, "downloads", {});
          for (const [name, value] of Object.entries(downloads)) fill(chrome.downloads, name, value);
        }

        // Klar's browsing history: the shared profile's, never a private tab's.
        if (permissions.has("history") && sendNative && chrome.history == null) {
          fill(chrome, "history", {
            search: (query, callback) => respond(requestKlar("history", "search", query ?? {}), callback),
            deleteUrl: (details, callback) =>
              respond(requestKlar("history", "deleteUrl", details ?? {}).then(() => undefined), callback),
            deleteAll: (callback) => respond(requestKlar("history", "deleteAll").then(() => undefined), callback),
            getVisits: unsupported("history.getVisits"),
            addUrl: unsupported("history.addUrl"),
            deleteRange: unsupported("history.deleteRange"),
            ...klarEvents("history", ["onVisited", "onVisitRemoved"]),
          });
        }

        if (permissions.has("topSites") && sendNative && chrome.topSites == null) {
          fill(chrome, "topSites", { get: (callback) => respond(requestKlar("topSites", "get"), callback) });
        }

        // Tabs closed by hand, which Undo Close Tab opens again; no other devices.
        if (permissions.has("sessions") && sendNative && chrome.sessions == null) {
          const list = (method) => (...args) => {
            const [filter, callback] = optional(args, {});
            return respond(requestKlar("sessions", method, filter), callback);
          };
          fill(chrome, "sessions", {
            MAX_SESSION_RESULTS: 25,
            getRecentlyClosed: list("getRecentlyClosed"),
            getDevices: list("getDevices"),
            restore: (...args) => {
              const [sessionId, callback] = optional(args, undefined);
              return respond(requestKlar("sessions", "restore", sessionId == null ? {} : { sessionId: String(sessionId) }), callback);
            },
            setTabValue: unsupported("sessions.setTabValue"),
            getTabValue: unsupported("sessions.getTabValue"),
            removeTabValue: unsupported("sessions.removeTabValue"),
            setWindowValue: unsupported("sessions.setWindowValue"),
            getWindowValue: unsupported("sessions.getWindowValue"),
            removeWindowValue: unsupported("sessions.removeWindowValue"),
            ...klarEvents("sessions", ["onChanged"]),
          });
        }

        // Saved tabs: a Pinned Sites folder and a folder per space.
        if (permissions.has("bookmarks") && sendNative && chrome.bookmarks == null) {
          const call = (method, options) => requestKlar("bookmarks", method, options);
          const id = (value) => value == null ? undefined : String(value);
          fill(chrome, "bookmarks", {
            MAX_WRITE_OPERATIONS_PER_HOUR: 1000000,
            MAX_SUSTAINED_WRITE_OPERATIONS_PER_MINUTE: 1000000,
            get: (ids, callback) => respond(call("get", { ids: [ids].flat().map(String) }), callback),
            getChildren: (value, callback) => respond(call("getChildren", { id: id(value) }), callback),
            getSubTree: (value, callback) => respond(call("getSubTree", { id: id(value) }), callback),
            getTree: (callback) => respond(call("getTree"), callback),
            getRecent: (numberOfItems, callback) => respond(call("getRecent", { numberOfItems }), callback),
            search: (query, callback) =>
              respond(call("search", typeof query === "string" ? { query } : query ?? {}), callback),
            create: (bookmark = {}, callback) =>
              respond(call("create", { ...bookmark, parentId: id(bookmark.parentId) }), callback),
            update: (value, changes = {}, callback) => respond(call("update", { ...changes, id: id(value) }), callback),
            move: (value, destination = {}, callback) =>
              respond(call("move", { ...destination, parentId: id(destination.parentId), id: id(value) }), callback),
            remove: (value, callback) => respond(call("remove", { id: id(value) }).then(() => undefined), callback),
            removeTree: (value, callback) => respond(call("removeTree", { id: id(value) }).then(() => undefined), callback),
            ...klarEvents("bookmarks", ["onCreated", "onRemoved", "onChanged", "onMoved", "onChildrenReordered",
                                        "onImportBegan", "onImportEnded"]),
          });
        }

        // Klar's groups of regular tabs. Klar names a tab by its window's frame
        // and its index, as the side panel does: WebKit's IDs are the script's.
        if (permissions.has("tabGroups") && sendNative && chrome.tabGroups == null && chrome.tabs && chrome.windows) {
          const none = -1;
          const tabs = chrome.tabs;
          const windows = chrome.windows;
          const originals = Object.fromEntries(["get", "query", "getCurrent"]
            .map((name) => [name, tabs[name]?.bind(tabs)]));
          const frameOf = (window) => window
            ? { left: window.left, top: window.top, width: window.width, height: window.height, focused: window.focused }
            : {};
          const tabTargets = async (tabIds) => {
            const found = await Promise.all([tabIds].flat().map((tabId) => originals.get(tabId)));
            const frames = new Map();
            for (const tab of found) {
              if (!frames.has(tab.windowId)) frames.set(tab.windowId, frameOf(await windows.get(tab.windowId)));
            }
            return found.map((tab) => ({ ...frames.get(tab.windowId), index: tab.index }));
          };
          const windowID = async (value) => {
            if (value === windows.WINDOW_ID_CURRENT) return (await windows.getCurrent()).id;
            if (value != null) return value;
            // A Klar group is in every window: it's reported in the one in front.
            try { return (await windows.getLastFocused({ windowTypes: ["normal"] })).id; } catch { return none; }
          };
          const placed = async (groups, windowId) => {
            const id = await windowID(windowId);
            return groups.map((group) => ({ ...group, windowId: id }));
          };
          const one = (promise, windowId) => promise.then((group) => placed([group], windowId)).then(([group]) => group);

          // Each tab's group, as Chrome reports it
          const withGroups = async (result) => {
            const list = [result].flat().filter((tab) => tab && typeof tab === "object");
            const windowIds = [...new Set(list.map((tab) => tab.windowId))];
            if (windowIds.length === 0) return result;
            const frames = await Promise.all(windowIds.map((windowId) => windows.get(windowId).then(frameOf, () => ({}))));
            const groups = await requestKlar("tabGroups", "groupIDs", { windows: frames }).catch(() => []);
            const byWindow = new Map(windowIds.map((windowId, index) => [windowId, groups[index] ?? []]));
            for (const tab of list) {
              try { tab.groupId = byWindow.get(tab.windowId)?.[tab.index] ?? none; } catch {}
            }
            return result;
          };
          for (const [name, original] of Object.entries(originals)) {
            if (!original) continue;
            try {
              tabs[name] = (...args) => {
                const callback = typeof args.at(-1) === "function" ? args.pop() : undefined;
                return respond(Promise.resolve(original(...args)).then(withGroups), callback);
              };
            } catch {}
          }
          fill(tabs, "TAB_ID_NONE", none);
          fill(tabs, "group", (options = {}, callback) => respond((async () => {
            if (options.groupId != null && options.createProperties) {
              throw new Error("Cannot specify 'createProperties' along with a 'groupId'.");
            }
            return requestKlar("tabGroups", "group", { tabs: await tabTargets(options.tabIds), groupId: options.groupId });
          })(), callback));
          fill(tabs, "ungroup", (tabIds, callback) => respond((async () => {
            await requestKlar("tabGroups", "ungroup", { tabs: await tabTargets(tabIds) });
          })(), callback));
          keep(tabs);

          const colors = [\#(ExtensionTabGroupCompatibility.colors.map(javaScriptString).joined(separator: ", "))];
          fill(chrome, "tabGroups", {
            TAB_GROUP_ID_NONE: none,
            Color: Object.freeze(Object.fromEntries(colors.map((color) => [color.toUpperCase(), color]))),
            get: (groupId, callback) => respond(one(requestKlar("tabGroups", "get", { groupId })), callback),
            query: (...args) => {
              const [{ windowId, ...filter }, callback] = optional(args, {});
              return respond(requestKlar("tabGroups", "query", filter).then((groups) => placed(groups, windowId)), callback);
            },
            update: (groupId, properties = {}, callback) =>
              respond(one(requestKlar("tabGroups", "update", { ...properties, groupId })), callback),
            move: (groupId, { index, windowId } = {}, callback) => respond((async () => {
              const window = windowId == null ? undefined : frameOf(await windows.get(await windowID(windowId)));
              return one(requestKlar("tabGroups", "move", { groupId, index, window }), windowId);
            })(), callback),
            ...klarEvents("tabGroups", ["onCreated", "onUpdated", "onRemoved", "onMoved"],
                          async ([group]) => [(await placed([group]))[0]]),
          });
        }

        // The DevTools protocol for a tab, the part Klar has
        // (ExtensionDebuggerCompatibility). Klar names a tab by its window's
        // frame and index as it's attached, and by its ID afterwards; a tab's
        // target ID is its ID in hex, as its main frame's.
        if (permissions.has("debugger") && sendNative && chrome.debugger == null && chrome.tabs && chrome.windows) {
          const tabs = chrome.tabs;
          const windows = chrome.windows;
          const attached = new Set();
          const targetID = (tabId) => tabId.toString(16).toUpperCase().padStart(32, "0");
          const tabOf = (target) => {
            if (typeof target?.tabId === "number") return target.tabId;
            if (typeof target?.targetId === "string" && /^[0-9A-F]{32}$/.test(target.targetId)) {
              return parseInt(target.targetId, 16);
            }
            throw new Error("Klar can only debug a tab.");
          };
          const events = klarEvents("debugger", ["onEvent", "onDetach"], (args, event) => {
            if (event === "onDetach") attached.delete(args[0]?.tabId);
            return args;
          });
          // A failure before Klar has the request, in a traced Debug build
          const traced = (name, promise) => tracesKlarCalls
            ? promise.catch((error) => {
              // Detaching from every tab, as ChatGPT does every 30 s, isn't news
              if (!(name === "detach" && /not attached/.test(error?.message ?? ""))) {
                traceKlarCall(`debugger.${name} failed: ${error?.message ?? error}`);
              }
              throw error;
            })
            : promise;
          fill(chrome, "debugger", {
            attach: (target, version, callback) => respond(traced("attach", (async () => {
              const tabId = tabOf(target);
              const tab = await tabs.get(tabId);
              const window = await windows.get(tab.windowId);
              await requestKlar("debugger", "attach", { tabId, tab: {
                left: window.left, top: window.top, width: window.width, height: window.height,
                focused: window.focused, index: tab.index,
              } });
              attached.add(tabId);
            })()), callback),
            detach: (target, callback) => respond(traced("detach", (async () => {
              const tabId = tabOf(target);
              await requestKlar("debugger", "detach", { tabId });
              attached.delete(tabId);
            })()), callback),
            sendCommand: (target, method, ...args) => {
              const callback = typeof args.at(-1) === "function" ? args.pop() : undefined;
              return respond(traced(`sendCommand ${method} ${JSON.stringify(target)}`, (async () => requestKlar("debugger", "sendCommand", {
                tabId: tabOf(target), method, params: args[0] ?? {},
              }))()), callback);
            },
            getTargets: (callback) => respond(tabs.query({}).then((list) => list.filter((tab) => !tab.incognito).map((tab) => ({
              type: "page", id: targetID(tab.id), tabId: tab.id, attached: attached.has(tab.id),
              title: tab.title ?? "", url: tab.url ?? "", faviconUrl: tab.favIconUrl,
            }))), callback),
            DetachReason: Object.freeze({ CANCELED_BY_USER: "canceled_by_user", TARGET_CLOSED: "target_closed" }),
            TargetInfoType: Object.freeze({ PAGE: "page", BACKGROUND_PAGE: "background_page", WORKER: "worker", OTHER: "other" }),
            ...events,
          });
        }

        // Signing in on a service's own site (ExtensionIdentityCompatibility).
        // Chrome's own Google accounts aren't Klar's: no one is signed in to it.
        if (permissions.has("identity") && sendNative && chrome.identity == null) {
          const redirectBase = `https://${runtime.id}.chromiumapp.org/`;
          const signIn = async ({ url, interactive, abortOnLoadForNonInteractive, timeoutMsForNonInteractive } = {}) => {
            // In use meanwhile, so the worker that waits isn't unloaded
            let port;
            try { port = nativeConnections.get(chrome)?.(eventsHostPrefix + "identity"); } catch {}
            const keepAwake = setInterval(() => { try { port?.postMessage({}); } catch {} }, 30000);
            try {
              return await requestKlar("identity", "launchWebAuthFlow", {
                url, interactive, abortOnLoadForNonInteractive, timeoutMsForNonInteractive,
              });
            } finally {
              clearInterval(keepAwake);
              port?.disconnect();
            }
          };
          fill(chrome, "identity", {
            AccountStatus: Object.freeze({ SYNC: "SYNC", ANY: "ANY" }),
            getRedirectURL: (path) => redirectBase + String(path ?? "").replace(/^\//, ""),
            launchWebAuthFlow: (details, callback) => respond(signIn(details), callback),
            getAuthToken: unsupported("identity.getAuthToken"),
            removeCachedAuthToken: (details, callback) => reply(undefined, callback),
            clearAllCachedAuthTokens: (callback) => reply(undefined, callback),
            getProfileUserInfo: (...args) => reply({ email: "", id: "" }, callbackIn(args)),
            onSignInChanged: event(),
          });
        }

        // Whether the person is at the Mac (ExtensionIdleCompatibility)
        if (permissions.has("idle") && sendNative && chrome.idle == null) {
          fill(chrome, "idle", {
            IdleState: Object.freeze({ ACTIVE: "active", IDLE: "idle", LOCKED: "locked" }),
            queryState: (seconds, callback) => respond(requestKlar("idle", "queryState", { seconds }), callback),
            setDetectionInterval: (seconds) => void requestKlar("idle", "setDetectionInterval", { seconds }).catch(() => {}),
            getAutoLockDelay: (callback) => reply(0, callback),
            ...klarEvents("idle", ["onStateChanged"]),
          });
        }

        // An icon from Klar's cache for `/_favicon/?pageUrl=…&size=…`, fetched
        // or shown in an <img>, as Chrome serves it. Nothing is downloaded.
        if (permissions.has("favicon") && sendNative && chrome === roots[0]) {
          const faviconURL = (value) => {
            let url;
            try {
              url = new URL(value instanceof Request ? value.url : String(value), location.href);
            } catch { return null; }
            const isOwn = url.protocol === location.protocol && url.host === location.host;
            return isOwn && url.pathname.replace(/\/$/, "") === "/_favicon" ? url : null;
          };
          const faviconResponse = async (url) => {
            const size = Number.parseInt(url.searchParams.get("size") ?? "16", 10) || 16;
            const png = await requestKlar("favicon", "get", { pageUrl: url.searchParams.get("pageUrl") ?? "", size })
              .catch(() => null);
            if (!png) return new Response(null, { status: 404, statusText: "Not Found" });
            const bytes = Uint8Array.from(atob(png), (character) => character.charCodeAt(0));
            return new Response(new Blob([bytes], { type: "image/png" }), { headers: { "Content-Type": "image/png" } });
          };
          const fetchResource = globalThis.fetch;
          globalThis.fetch = function (input, ...rest) {
            const url = faviconURL(input);
            return url ? faviconResponse(url) : fetchResource.call(this, input, ...rest);
          };
          if (typeof document === "object" && typeof HTMLImageElement === "function") {
            const icons = new Map();
            const show = (image) => {
              const source = image.getAttribute("src");
              const url = source && faviconURL(source);
              if (!url) return;
              if (!icons.has(url.href)) {
                icons.set(url.href, faviconResponse(url)
                  .then((response) => response.ok ? response.blob().then((blob) => URL.createObjectURL(blob)) : null));
              }
              icons.get(url.href).then((objectURL) => {
                if (objectURL && image.getAttribute("src") === source) image.setAttribute("src", objectURL);
              });
            };
            const source = Object.getOwnPropertyDescriptor(HTMLImageElement.prototype, "src");
            if (source?.set) {
              Object.defineProperty(HTMLImageElement.prototype, "src", {
                ...source,
                set(value) {
                  source.set.call(this, value);
                  show(this);
                },
              });
            }
            new MutationObserver((records) => {
              for (const record of records) {
                if (record.type === "attributes") {
                  if (record.target instanceof HTMLImageElement) show(record.target);
                  continue;
                }
                for (const node of record.addedNodes) {
                  if (node instanceof HTMLImageElement) show(node);
                  else node.querySelectorAll?.("img[src]").forEach(show);
                }
              }
            }).observe(document, { subtree: true, childList: true, attributes: true, attributeFilter: ["src"] });
          }
        }

        const getPanelContexts = async () => {
          const windows = (await chrome.windows.getAll({ populate: true, windowTypes: ["normal"] }))
            .map(({ id, left, top, width, height, focused, tabs }) => ({
              id, left, top, width, height, focused,
              tabs: (tabs ?? []).filter((tab) => tab.id != null).map(({ id, index }) => ({ id, index })),
            }));
          return requestKlar("sidePanel", "getContexts", { windows });
        };

        if (permissions.has("sidePanel") && sendNative) {
          const targetWindow = async (options, required) => {
            const tab = options.tabId == null ? undefined : await chrome.tabs.get(options.tabId);
            const windowId = options.windowId ?? tab?.windowId;
            if (windowId == null) {
              if (required) throw new Error("Specify a tabId or windowId.");
              return undefined;
            }
            if (tab && tab.windowId !== windowId) throw new Error("The tab belongs to a different window.");
            const { left, top, width, height, focused, type } = await chrome.windows.get(windowId);
            if (type !== "normal") throw new Error("The side panel needs a browser window.");
            return { left, top, width, height, focused, tabIndex: tab?.index };
          };
          const panelMethod = (method, hasTarget = false, needsTarget = false, hasResult = false) =>
            (options = {}, callback) => {
              if (typeof options === "function") {
                callback = options;
                options = {};
              }
              // Resolving the window ID is asynchronous. Capture the document's
              // transient activation before making those WebKit API calls.
              if (method === "open") options = { ...options, userGesture: navigator.userActivation?.isActive === true };
              return respond((async () => {
                const target = hasTarget ? await targetWindow(options, needsTarget) : undefined;
                const result = await requestKlar("sidePanel", method, options, target);
                return hasResult ? result : undefined;
              })(), callback);
            };
          const getPanelValue = (method) => (callback) => respond(requestKlar("sidePanel", method), callback);
          fill(chrome, "sidePanel", {
            getLayout: getPanelValue("getLayout"),
            getPanelBehavior: getPanelValue("getPanelBehavior"),
            setPanelBehavior: panelMethod("setPanelBehavior"),
            getOptions: panelMethod("getOptions", true, false, true),
            setOptions: panelMethod("setOptions", true),
            open: panelMethod("open", true, true),
            close: panelMethod("close", true, true),
          });
          const panelListeners = { onOpened: new Set(), onClosed: new Set() };
          let panelPort;
          let previousPanels;
          let panelUpdates = Promise.resolve();
          const dispatchPanelEvent = (name, context) => {
            const url = new URL(context.documentUrl);
            const info = { windowId: context.windowId, path: url.pathname.slice(1) + url.search + url.hash };
            if (context.tabId >= 0) info.tabId = context.tabId;
            for (const listener of [...panelListeners[name]]) {
              try { listener(info); } catch (error) { console.error(error); }
            }
          };
          const refreshPanels = (connection) => {
            panelUpdates = panelUpdates.then(async () => {
              if (panelPort !== connection) return;
              const current = new Map((await getPanelContexts()).map((panel) => [panel.contextId, panel]));
              if (panelPort !== connection) return;
              const previous = previousPanels;
              previousPanels = current;
              if (!previous) return;
              for (const [id, panel] of previous) {
                if (!current.has(id)) dispatchPanelEvent("onClosed", panel);
              }
              for (const [id, panel] of current) {
                if (!previous.has(id)) dispatchPanelEvent("onOpened", panel);
              }
            }).catch(() => {});
          };
          const connectPanelEvents = () => {
            if (panelPort) return;
            try {
              const connection = nativeConnections.get(chrome)?.(\#(javaScriptString(ExtensionPageCompatibility.sidePanelEventsHost)));
              if (!connection) return;
              panelPort = connection;
              connection.onMessage.addListener(() => refreshPanels(connection));
              connection.onDisconnect.addListener(() => {
                if (panelPort !== connection) return;
                panelPort = undefined;
                previousPanels = undefined;
              });
              refreshPanels(connection);
            } catch {}
          };
          for (const [name, callbacks] of Object.entries(panelListeners)) {
            fill(chrome.sidePanel, name, {
              addListener(listener) {
                if (typeof listener !== "function") return;
                callbacks.add(listener);
                connectPanelEvents();
              },
              removeListener(listener) {
                callbacks.delete(listener);
                if (!panelPort || Object.values(panelListeners).some((set) => set.size > 0)) return;
                const connection = panelPort;
                panelPort = undefined;
                previousPanels = undefined;
                connection.disconnect();
              },
              hasListener: (listener) => callbacks.has(listener),
              hasListeners: () => callbacks.size > 0,
            });
          }
        }

        const needsOffscreen = permissions.has("offscreen") && sendNative && chrome.offscreen == null;
        const getOffscreenContext = () => requestKlar("offscreen", "getContext");
        if (needsOffscreen) {
          fill(chrome, "offscreen", {
            Reason: Object.freeze(Object.fromEntries(offscreenReasons.map((reason) => [reason, reason]))),
            createDocument: (options, callback) =>
              respond(requestKlar("offscreen", "createDocument", options).then(() => undefined), callback),
            closeDocument: (callback) =>
              respond(requestKlar("offscreen", "closeDocument").then(() => undefined), callback),
            hasDocument: (callback) => respond(getOffscreenContext().then(Boolean), callback),
          });
        }

        const needsPanelContexts = permissions.has("sidePanel") && sendNative;
        if ((needsOffscreen || needsPanelContexts) && !hostedContextLookups.has(runtime)) {
          const nativeGetContexts = runtime.getContexts?.bind(runtime);
          const hostedTypes = [
            ...(needsPanelContexts ? ["SIDE_PANEL"] : []),
            ...(needsOffscreen ? ["OFFSCREEN_DOCUMENT"] : []),
          ];
          const contexts = (filter = {}, callback) => respond((async () => {
            const wants = (type) => !filter.contextTypes || filter.contextTypes.includes(type);
            const nativeTypes = filter.contextTypes?.filter((type) => !hostedTypes.includes(type));
            const existing = nativeGetContexts && (!nativeTypes || nativeTypes.length)
              ? await nativeGetContexts(nativeTypes ? { ...filter, contextTypes: nativeTypes } : filter) : [];
            if (filter.incognito === true) return existing;
            const hosted = [];
            if (needsOffscreen && wants("OFFSCREEN_DOCUMENT")) {
              const offscreen = await getOffscreenContext();
              if (offscreen) hosted.push(offscreen);
            }
            if (needsPanelContexts && wants("SIDE_PANEL")) {
              hosted.push(...await getPanelContexts());
            }
            const keys = {
              contextIds: "contextId", documentIds: "documentId", documentOrigins: "documentOrigin",
              documentUrls: "documentUrl", frameIds: "frameId", tabIds: "tabId", windowIds: "windowId",
            };
            return [...existing, ...hosted.filter((context) => Object.entries(keys)
              .every(([key, property]) => !filter[key] || filter[key].includes(context[property])))];
          })(), callback);
          try {
            runtime.getContexts = contexts;
            hostedContextLookups.add(runtime);
            keep(runtime);
          } catch {}
        }

        // Browser settings read as off, and extensions can't change them.
        if (permissions.has("privacy")) {
          const setting = (value = false) => ({
            get: (...args) => reply({ value, levelOfControl: "not_controllable" }, callbackIn(args)),
            set: (...args) => reply(undefined, callbackIn(args)),
            clear: (...args) => reply(undefined, callbackIn(args)),
            onChange: event(),
          });
          const settings = (names) => Object.fromEntries(names.map((name) => [name, setting()]));
          fill(chrome, "privacy", {
            network: { networkPredictionEnabled: setting(), webRTCIPHandlingPolicy: setting("default") },
            services: settings([
              "alternateErrorPagesEnabled", "autofillAddressEnabled", "autofillCreditCardEnabled",
              "autofillEnabled", "passwordSavingEnabled", "safeBrowsingEnabled",
              "safeBrowsingExtendedReportingEnabled", "searchSuggestEnabled",
              "spellingServiceEnabled", "translationServiceEnabled",
            ]),
            websites: settings([
              "adMeasurementEnabled", "doNotTrackEnabled", "fledgeEnabled", "hyperlinkAuditingEnabled",
              "protectedContentEnabled", "referrersEnabled", "relatedWebsiteSetsEnabled",
              "thirdPartyCookiesAllowed", "topicsEnabled",
            ]),
          });
        }

        // Rules aren't evaluated: an action meant to show only on matching
        // pages shows on every page.
        if (permissions.has("declarativeContent")) {
          const Options = class { constructor(options) { Object.assign(this, options); } };
          class ShowAction extends Options {}
          fill(chrome, "declarativeContent", {
            PageStateMatcher: class extends Options {},
            ShowAction,
            ShowPageAction: ShowAction,
            SetIcon: class extends Options {},
            RequestContentScript: class extends Options {},
            onPageChanged: {
              ...event(),
              addRules: (rules = [], callback) => {
                if (rules.some((rule) => rule.actions?.some((ruleAction) => ruleAction instanceof ShowAction))) {
                  toolbarAction?.enable?.();
                }
                return reply(rules, callback);
              },
              removeRules: (...args) => reply(undefined, callbackIn(args)),
              getRules: (...args) => reply([], callbackIn(args)),
            },
          });
        }
      }
    })();
    """#
}
