import Foundation

/// What each of Klar's methods for programs is, apart from what it does:
/// its name, a title and description written for an agent, its parameters
/// and whether it changes anything. Klar's `CommandLineMethods` runs them by
/// these names (and checks requests' parameters against them); the command's
/// process has them too, so `klar mcp` lists its tools without Klar running.
nonisolated enum CommandLineCatalog {
    static func method(named name: String) -> CommandLineMethodSpec? {
        byName[name]
    }

    /// A method by its MCP tool name (`page_scroll_into_view`)
    static func method(toolName: String) -> CommandLineMethodSpec? {
        byToolName[toolName]
    }

    private static let byName = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
    private static let byToolName = Dictionary(uniqueKeysWithValues: all.map { ($0.toolName, $0) })

    /// The parameters any command may carry (`-t`, `--window`, `--timeout`,
    /// `--no-changes`): a method that doesn't take one goes without it
    /// rather than failing
    static let globalParameters: Set<String> = ["tab", "window", "timeout", "noChanges"]

    // MARK: - Parameters used by many

    typealias Param = CommandLineMethodSpec.Param

    static let tab = Param.string("tab", "The tab to act in: a handle from tabs_list (t3), or active for the tab in front. "
                                  + "Without it, the session's own tab (the one tabs_open opened), or, for methods that only read, "
                                  + "the tab in front when the session has none.")
    static let selector = Param.string("selector", "The element: a ref from page_snapshot (e12 or @e12), CSS, text=Sign in, "
                                       + "role=button[name=\"Save\"], label=Email, placeholder=…, testid=…, alt=…, title=…, "
                                       + "or XPath (//button[2]).", required: true)
    static let optionalSelector = Param.string("selector", "Only this element (a ref like e12, or a selector, as for page_click).")
    static let nth = Param.integer("nth", "Which of several matches, from 0. Without it, the first visible one.")
    static let noChanges = Param.boolean("noChanges", "Leave out the report of what the action changed on the page "
                                         + "(its address, title, and the controls that came and went).")
    static let wait = Param.boolean("wait", "Wait for the page to load before answering (true unless false).")
    static func timeout(_ seconds: Int, _ what: String = "How long to wait") -> Param {
        .number("timeout", "\(what), in seconds (\(seconds) unless given).")
    }
    static let limit = Param.integer("limit", "At most this many characters.")

    static let pageParams = [tab]
    static let actionParams = [tab, noChanges]

    // MARK: - The methods

    static let all: [CommandLineMethodSpec] = [
        // Klar
        CommandLineMethodSpec(
            "klar.status", title: "Klar status", effect: .reads,
            summary: "Klar's version, windows and the command's session"),
        CommandLineMethodSpec(
            "windows.list", title: "List windows", effect: .reads,
            summary: "The browser windows, the one in front first"),
        CommandLineMethodSpec(
            "spaces.list", title: "List spaces", effect: .reads,
            summary: "The spaces, and which one the window in front shows"),
        CommandLineMethodSpec(
            "spaces.switch", title: "Show a space", effect: .changes,
            summary: "Show a space in the window in front (by name or number)",
            params: [.string("space", "The space's name, or its number in spaces_list.", required: true)]),
        CommandLineMethodSpec(
            "tabs.list", title: "List tabs", effect: .reads,
            summary: "A window's tabs: pinned sites, then each space's saved and open tabs",
            details: "Each tab has a handle (t3) to name it by in other tools. The session's tab is marked.",
            params: [.string("window", "The window: w1 is the one in front (windows_list)."),
                     .string("space", "Only this space's tabs, by name or number.")]),
        CommandLineMethodSpec(
            "tabs.open", title: "Open a page", effect: .changes,
            summary: "Open addresses (or searches) in new tabs, in the background unless shown",
            details: """
            The usual way to start: with reuse, the session's own tab loads the address instead, so pages don't \
            pile up. The tab opened becomes the session's tab, which the page tools act in. Waits for the page to load.
            """,
            params: [.strings("urls", "Addresses, or words to search for: a tab each.", required: true),
                     .boolean("reuse", "Load a single address in the session's own tab if it has one (true unless false: false opens another tab)."),
                     .boolean("here", "Load the address in the tab named by tab (or the session's tab), whoever's it is."),
                     .boolean("show", "Select the tab and bring Klar to the front (else it opens in the background)."),
                     .string("space", "Open in this space, by name or number."),
                     .string("window", "Open in this window (w1 is the one in front)."),
                     wait, timeout(20, "How long to wait for the page to load"), tab]),
        CommandLineMethodSpec(
            "tabs.show", title: "Show a tab", effect: .changes,
            summary: "Select a tab and bring its window to the front",
            params: [.string("tab", "The tab: a handle from tabs_list (t3).", required: true)]),
        CommandLineMethodSpec(
            "tabs.close", title: "Close tabs", effect: .destructive,
            summary: "Close tabs (the session's current tab without any named)",
            details: "Close the tabs you opened when you're done. Closing one of the person's tabs can be undone with Edit › Undo Close Tab.",
            params: [.strings("tabs", "The tabs to close, by handle (t3). Without any, the session's tab.")]),
        CommandLineMethodSpec(
            "session.use", title: "Use a tab", effect: .changes,
            summary: "Make a tab the session's current tab, which page commands act on",
            details: "To act in one of the person's own tabs: ask them first. The tab shows it's being controlled, with Stop.",
            params: [.string("tab", "The tab: a handle from tabs_list (t3), or active for the tab in front.", required: true)]),
        CommandLineMethodSpec(
            "session.info", title: "Session", effect: .reads,
            summary: "The session's current tab and the tabs it opened"),
        CommandLineMethodSpec(
            "history.search", title: "Search history", effect: .reads,
            summary: "Pages visited recently, newest first, optionally matching words",
            params: [.string("query", "Words to look for in titles and addresses."),
                     .number("days", "How many days back (7 unless given)."),
                     .integer("limit", "At most this many pages (50 unless given)."),
                     .string("space", "Only pages visited in this space's profile.")]),

        // Reading a page
        CommandLineMethodSpec(
            "page.info", title: "Page info", effect: .reads,
            summary: "The page's title and address, and whether it's loading", params: pageParams),
        CommandLineMethodSpec(
            "page.snapshot", title: "Snapshot the page", effect: .reads,
            summary: "The page's landmarks, headings, text and controls, each with a ref (e12)",
            details: """
            The way to see a page and find what to act on: act on an element by its ref (selector e12). Refs stay \
            the same while the element is on the page; after the page changes, take another snapshot (diff is cheaper).
            """,
            params: [.boolean("interactive", "Only the controls (links, buttons, fields…): shorter, for finding what to act on."),
                     optionalSelector,
                     .boolean("diff", "Only what changed since this session's last snapshot of the page."),
                     .boolean("all", "The whole page even while a modal dialog is open (else only the dialog)."),
                     .boolean("full", "Don't cut a long page short."),
                     .integer("limit", "At most this many characters (24,000 unless given)."), tab]),
        CommandLineMethodSpec(
            "page.read", title: "Read the page", effect: .reads,
            summary: "The page's readable text as Markdown, with its links",
            details: "For reading an article or docs; page_snapshot is for acting.",
            params: [optionalSelector, .integer("limit", "At most this many characters (60,000 unless given)."), tab]),
        CommandLineMethodSpec(
            "page.text", title: "Page text", effect: .reads,
            summary: "The text of the page, or of an element",
            params: [optionalSelector, limit, tab]),
        CommandLineMethodSpec(
            "page.links", title: "Page links", effect: .reads,
            summary: "The page's links, optionally those matching a pattern",
            params: [.string("pattern", "Only links whose text or address contains this."),
                     .integer("limit", "At most this many links (200 unless given)."), tab]),
        CommandLineMethodSpec(
            "page.get", title: "Get a value", effect: .reads,
            summary: "A value from the page: title, url, count, or an element's text, html, value, attr, box, styles",
            params: [.string("what", "What to get. count counts the selector's matches; attr needs name; styles takes "
                             + "CSS properties in name, separated by commas.", required: true,
                             values: ["title", "url", "count", "text", "html", "value", "attr", "box", "styles", "role", "name"]),
                     .string("selector", "The element (a ref like e12, or a selector, as for page_click): needed for all but title and url."),
                     .string("name", "The attribute for attr, or CSS properties for styles."),
                     nth, tab]),
        CommandLineMethodSpec(
            "page.is", title: "Check an element's state", effect: .reads,
            summary: "Whether an element is visible, hidden, enabled, disabled, checked, editable, focused…",
            params: [.string("state", "The state to check.", required: true,
                             values: ["visible", "hidden", "enabled", "disabled", "checked", "unchecked", "editable",
                                      "focused", "inviewport", "present"]),
                     selector, nth, tab]),
        CommandLineMethodSpec(
            "page.find", title: "Find elements", effect: .destructive,
            summary: "Elements by role and name, text, label, placeholder, alt, title or test ID; optionally act on one",
            details: "Without action it only lists the matches with their refs. With one, it acts on the only match (or first, or nth).",
            params: [.string("by", "How to find them.", required: true,
                             values: ["role", "text", "label", "placeholder", "alt", "title", "testid"]),
                     .string("value", "What to look for: a role (button, link, textbox…), or the text.", required: true),
                     .string("name", "With by role: the element's accessible name."),
                     .boolean("exact", "Match the whole text, with case, rather than a part of it."),
                     .string("action", "What to do with the element found.",
                             values: ["click", "dblclick", "hover", "fill", "check", "uncheck", "focus", "text"]),
                     .string("text", "The text for fill."),
                     .boolean("first", "Act on the first of several matches."),
                     nth, tab, noChanges]),

        // Acting in a page
        CommandLineMethodSpec(
            "page.click", title: "Click", effect: .destructive,
            summary: "Click an element as the person would (or double-click with count 2)",
            details: "The pointer moves to the element's middle and clicks there; if something else covers it, the click is refused (force clicks anyway, js clicks with a script). Reports what changed.",
            params: [selector, nth,
                     .integer("count", "Clicks: 2 for a double-click."),
                     .string("button", "The mouse button (left unless given).", values: ["left", "right", "middle"]),
                     .strings("modifiers", "Keys held while clicking.", values: ["Meta", "Shift", "Alt", "Control"]),
                     .boolean("js", "Click with a script instead of the pointer."),
                     .boolean("force", "Click even when something else covers the element.")] + actionParams),
        CommandLineMethodSpec(
            "page.hover", title: "Hover", effect: .changes,
            summary: "Move the pointer over an element", params: [selector, nth] + actionParams),
        CommandLineMethodSpec(
            "page.fill", title: "Fill in a field", effect: .destructive,
            summary: "Replace a field's text, as typed",
            params: [selector, .string("text", "The field's new text (empty clears it)."), nth] + actionParams),
        CommandLineMethodSpec(
            "page.type", title: "Type", effect: .destructive,
            summary: "Type text into a field (or the focused element) without clearing it",
            params: [.string("text", "The text to type.", required: true),
                     .string("selector", "The field: typed at its end. Without it, where the caret is."),
                     .boolean("keys", "A key press per character, for pages that listen to keys."), nth] + actionParams),
        CommandLineMethodSpec(
            "page.press", title: "Press keys", effect: .destructive,
            summary: "Press keys or shortcuts: Enter, Tab, Escape, ArrowDown, Meta+A, Shift+Tab…",
            params: [.strings("keys", "The keys, pressed in turn: Enter, Tab, Escape, Backspace, ArrowDown, PageDown, "
                              + "a character, or a chord like Meta+A or Shift+Tab.", required: true)] + actionParams),
        CommandLineMethodSpec(
            "page.select", title: "Choose in a menu", effect: .destructive,
            summary: "Choose options in a menu (<select>) by value or label, or by index",
            params: [selector, .strings("values", "The options, by value or label (by position from 0 with index).", required: true),
                     .boolean("index", "The values are positions, from 0."), nth] + actionParams),
        CommandLineMethodSpec(
            "page.check", title: "Check or uncheck", effect: .destructive,
            summary: "Check (or with checked false, uncheck) a checkbox, radio button or switch",
            params: [selector, .boolean("checked", "false to uncheck (true unless given)."), nth] + actionParams),
        CommandLineMethodSpec(
            "page.focus", title: "Focus", effect: .changes,
            summary: "Focus an element", params: [selector, nth, tab]),
        CommandLineMethodSpec(
            "page.scroll", title: "Scroll", effect: .changes,
            summary: "Scroll the page or an element: up, down, left, right, top, bottom",
            params: [.string("direction", "Which way (down unless given).", values: ["up", "down", "left", "right", "top", "bottom"]),
                     .integer("amount", "How far, in pixels (about a screenful unless given)."),
                     .string("selector", "An element that scrolls, rather than the page."), tab]),
        CommandLineMethodSpec(
            "page.scrollIntoView", title: "Scroll to an element", effect: .changes,
            summary: "Scroll an element into view", params: [selector, nth, tab]),
        CommandLineMethodSpec(
            "page.eval", title: "Run JavaScript", effect: .destructive,
            summary: "Run JavaScript in the page (an expression, or statements with return) and give its result",
            details: "An expression gives its value (document.title); statements give what they return. Promises are awaited; the result comes back as JSON.",
            params: [.string("code", "The script.", required: true),
                     .boolean("isolated", "Run it out of the page's scripts' reach, in a world of Klar's own that shares the page's DOM."),
                     tab]),
        CommandLineMethodSpec(
            "page.wait", title: "Wait", effect: .reads,
            summary: "Wait for an element, text, address, the page to load, a script to be true, or some milliseconds",
            details: "Give one of selector, text, url, fn, load or ms. Use it after an action, before reading what it brings.",
            params: [.string("selector", "Until this element is visible (or in state)."),
                     .string("state", "With selector: the state to wait for (visible unless given).",
                             values: ["visible", "hidden", "attached", "detached"]),
                     .string("text", "Until the page shows this text."),
                     .string("url", "Until the address matches: * for anything, else a part of it."),
                     .string("fn", "Until this JavaScript expression is true."),
                     .boolean("load", "Until the page has loaded."),
                     .integer("ms", "Just this many milliseconds."),
                     timeout(10), tab]),
        CommandLineMethodSpec(
            "page.navigate", title: "Go to an address", effect: .destructive,
            summary: "Load an address (or a search) in the tab",
            params: [.string("url", "The address, or words to search for.", required: true), wait, timeout(20), tab]),
        CommandLineMethodSpec(
            "page.back", title: "Go back", effect: .destructive,
            summary: "Go back in the tab's history", params: [wait, timeout(20), tab]),
        CommandLineMethodSpec(
            "page.forward", title: "Go forward", effect: .destructive,
            summary: "Go forward in the tab's history", params: [wait, timeout(20), tab]),
        CommandLineMethodSpec(
            "page.reload", title: "Reload", effect: .destructive,
            summary: "Reload the page (hard: without the cache)",
            params: [.boolean("hard", "Reload without the cache."), wait, timeout(20), tab]),
        CommandLineMethodSpec(
            "page.stop", title: "Stop loading", effect: .changes,
            summary: "Stop loading the page", params: pageParams),
        CommandLineMethodSpec(
            "page.screenshot", title: "Screenshot", effect: .reads,
            summary: "A PNG (or JPEG) of what the tab shows, or of an element",
            params: [.string("selector", "Only this element (scrolled into view first)."), nth,
                     .string("format", "The picture's format.", values: ["png", "jpeg"]),
                     .integer("quality", "A JPEG's quality, 1–100 (80 unless given)."), tab]),
        CommandLineMethodSpec(
            "page.pdf", title: "Save as PDF", effect: .reads,
            summary: "The page as a PDF", params: pageParams),

        // Dialogs, files, downloads
        CommandLineMethodSpec(
            "dialog.info", title: "Dialog", effect: .reads,
            summary: "The dialog the page is showing, if any, and the session's dialog policy",
            details: "While a page's alert, confirm, prompt, “Leave this page?” or file chooser waits, the page waits too: other page tools fail with dialog_open until it's answered.",
            params: pageParams),
        CommandLineMethodSpec(
            "dialog.accept", title: "Accept the dialog", effect: .destructive,
            summary: "Answer the page's dialog with OK (a prompt with text), or leave the page it asks about",
            params: [.string("text", "A prompt's answer (its default unless given)."), timeout(10, "How long to wait for a page it leaves to load"), tab]),
        CommandLineMethodSpec(
            "dialog.dismiss", title: "Dismiss the dialog", effect: .destructive,
            summary: "Answer the page's dialog with Cancel, stay on the page, or cancel a file chooser",
            params: [timeout(10, "How long to wait for a page to load"), tab]),
        CommandLineMethodSpec(
            "dialog.policy", title: "Dialog policy", effect: .changes,
            summary: "How the session answers pages' dialogs: hold (for dialog_accept/dismiss), accept or dismiss",
            details: "Without policy it says the current one.",
            params: [.string("policy", "hold waits for dialog_accept or dialog_dismiss; accept and dismiss answer at once.",
                             values: ["hold", "accept", "dismiss"]),
                     .string("text", "With accept: what prompts get.")]),
        CommandLineMethodSpec(
            "page.upload", title: "Upload files", effect: .destructive,
            summary: "Choose files for a file field (or the button that asks for them), or for the file chooser open",
            params: [.strings("files", "Absolute paths of the files.", required: true),
                     .string("selector", "The file field, or the button that opens the chooser. Without it, the file chooser the page has open."),
                     nth, tab]),
        CommandLineMethodSpec(
            "downloads.list", title: "List downloads", effect: .reads,
            summary: "Klar's downloads, newest first",
            params: [.integer("limit", "At most this many (20 unless given).")]),
        CommandLineMethodSpec(
            "page.download", title: "Download", effect: .changes,
            summary: "Download what an element's click or an address gives, waiting for it to finish",
            details: "Give selector (clicked) or url (downloaded with the tab's sign-ins). Answers with where the file went.",
            params: [.string("selector", "What to click to start the download."),
                     .string("url", "An address to download (relative to the page)."),
                     .string("path", "An absolute folder or file path to put it at; never replaces a file."),
                     nth, timeout(300), tab]),

        // Console and network
        CommandLineMethodSpec(
            "page.console", title: "Console messages", effect: .reads,
            summary: "The page's console messages and errors since a program began controlling the tab",
            params: [.string("level", "This level and those above it.", values: ["debug", "log", "info", "warn", "error"]),
                     .string("filter", "Only messages containing this."),
                     .integer("limit", "At most this many, the newest (200 unless given)."),
                     .integer("since", "Only those after this number (a previous answer's next)."),
                     .boolean("clear", "Forget what's recorded so far."), tab]),
        CommandLineMethodSpec(
            "page.errors", title: "Page errors", effect: .reads,
            summary: "The page's uncaught errors and unhandled rejections since a program began controlling the tab",
            params: [.string("filter", "Only errors containing this."),
                     .integer("limit", "At most this many, the newest (200 unless given)."),
                     .integer("since", "Only those after this number (a previous answer's next)."),
                     .boolean("clear", "Forget what's recorded so far."), tab]),
        CommandLineMethodSpec(
            "page.network", title: "Network requests", effect: .reads,
            summary: "The requests the page made since a program began controlling the tab",
            details: "Addresses, status, type, size and timing; no headers or bodies.",
            params: networkFilters + [
                .integer("limit", "At most this many, the newest (100 unless given)."),
                .integer("since", "Only those after this number (a previous answer's next)."),
                .boolean("clear", "Forget what's recorded so far."), tab]),
        CommandLineMethodSpec(
            "page.networkWait", title: "Wait for a request", effect: .reads,
            summary: "Wait for a request matching a pattern to finish (since the session's previous command in the tab)",
            params: [.string("pattern", "The address: * for anything, else a part of it.", required: true)]
                + networkFilters.filter { $0.name != "filter" } + [timeout(10), tab]),

        // Cookies, storage and saved sign-ins
        CommandLineMethodSpec(
            "cookies.list", title: "List cookies", effect: .reads,
            summary: "The cookies of the page's site (or another named with domain), without their values unless asked",
            details: """
            Name, domain, path, expiry, Secure, HttpOnly, SameSite and size. Values are sign-in secrets: they're left \
            out unless values is true; cookies_get gives one cookie's value.
            """,
            params: [cookieDomain, .boolean("values", "Show the cookies' values too."), tab]),
        CommandLineMethodSpec(
            "cookies.get", title: "Get a cookie", effect: .reads,
            summary: "A cookie of the page's site by name, with its value",
            params: [.string("name", "The cookie's name.", required: true), cookieDomain, tab]),
        CommandLineMethodSpec(
            "cookies.set", title: "Set a cookie", effect: .destructive,
            summary: "Set a cookie in the tab's profile, for the page's host unless a domain is given",
            params: [.string("name", "The cookie's name.", required: true),
                     .string("value", "Its value.", required: true),
                     .string("domain", "The host it's for (the page's unless given); .example.com for its subdomains too."),
                     .string("path", "Its path (/ unless given)."),
                     .number("expires", "When it expires, in seconds since 1970 (a session cookie unless given)."),
                     .boolean("secure", "Only sent over HTTPS."),
                     .boolean("httpOnly", "Out of the page's scripts' reach."),
                     .string("sameSite", "Whether other sites' requests carry it (Lax unless given).", values: ["Strict", "Lax", "None"]),
                     tab]),
        CommandLineMethodSpec(
            "cookies.clear", title: "Clear cookies", effect: .destructive,
            summary: "Delete the cookies of the page's site (or of domain), or only those with a name",
            details: "Signs the tab's profile out of the site in every tab. Reload the page afterwards.",
            params: [.string("name", "Only cookies with this name."), cookieDomain, tab]),
        CommandLineMethodSpec(
            "storage.get", title: "Read storage", effect: .reads,
            summary: "The page's localStorage or sessionStorage: every key and value, or one key's value",
            params: [storageKind, .string("key", "Only this key's value."), tab]),
        CommandLineMethodSpec(
            "storage.set", title: "Set in storage", effect: .destructive,
            summary: "Set a key in the page's localStorage or sessionStorage",
            params: [storageKind, .string("key", "The key.", required: true), .string("value", "Its value.", required: true), tab]),
        CommandLineMethodSpec(
            "storage.remove", title: "Remove from storage", effect: .destructive,
            summary: "Remove a key from the page's localStorage or sessionStorage",
            params: [storageKind, .string("key", "The key.", required: true), tab]),
        CommandLineMethodSpec(
            "storage.clear", title: "Clear storage", effect: .destructive,
            summary: "Empty the page's localStorage or sessionStorage", params: [storageKind, tab]),
        CommandLineMethodSpec(
            "state.save", title: "Save sign-ins", effect: .changes,
            summary: "Save the site's cookies and localStorage to a file (Playwright's storageState format), to sign in again later",
            details: """
            Klar writes the file itself, readable only by its owner, and answers with what it saved, never the values. \
            The site is the page's (or domain's); its localStorage is the page's origin's. Needs the session's tab, or tab. \
            Only replaces a file that's a saved state already.
            """,
            params: [.string("path", "The file's absolute path.", required: true), cookieDomain, tab]),
        CommandLineMethodSpec(
            "state.load", title: "Load sign-ins", effect: .destructive,
            summary: "Load a saved state's cookies and localStorage into the tab's profile, signing in to its sites",
            details: "Into the session's tab's profile, else the profile of the space in front. Reload or open the site afterwards.",
            params: [.string("path", "The file's absolute path.", required: true), tab]),
        CommandLineMethodSpec(
            "page.signin", title: "Sign in", effect: .destructive,
            summary: "Fill the page's sign-in form with the person's saved account (Klar's passwords or the Passwords app), or a verification code",
            details: """
            Klar fills the password or code itself: it never reaches you. The person allows each site and account the \
            first time, with Touch ID, so that sign-in waits for them. Fills the username and password (or only the \
            username, on a sign-in's first step; run it again when the password field shows), or with code the \
            verification code. Name the account when several are saved (accounts_list). While a password or code \
            Klar filled is in the page, page_eval, page_wait with fn, cdp_send, page_screenshot, page_pdf and \
            page_get html or attr are refused there: submit the form first. Refused in a page you ran scripts in \
            (page_eval, page_wait with fn, cdp_send): reload it, then sign in first.
            """,
            params: [.string("account", "The account's username (accounts_list). Without it, the only one saved, or the one typed in the form."),
                     .boolean("code", "Fill a verification code from the Passwords app (or Messages or Mail) instead of a password. "
                              + "A page that only asks for a code gets one without it."),
                     .boolean("submit", "Press Return in the last field filled, to send the form."),
                     tab, noChanges]),
        CommandLineMethodSpec(
            "accounts.list", title: "Saved accounts", effect: .reads,
            summary: "The usernames saved for the page's site (never passwords), and which the person allowed for page_signin",
            params: pageParams),

        // The DevTools protocol
        CommandLineMethodSpec(
            "cdp.send", title: "DevTools command", effect: .destructive,
            summary: "Send a Chrome DevTools Protocol command to the tab (Runtime.evaluate, DOM.getDocument, Input.dispatchMouseEvent…)",
            details: """
            The subset Klar answers with WebKit: Runtime (evaluate, callFunctionOn, getProperties, addBinding…), \
            Page (navigate, reload, captureScreenshot, getFrameTree, createIsolatedWorld, addScriptToEvaluateOnNewDocument, \
            getLayoutMetrics, history), DOM by objectId (getContentQuads, getBoxModel, describeNode, resolveNode, \
            getNodeForLocation, getDocument), Input (dispatchMouseEvent, dispatchKeyEvent, insertText), Target and \
            Browser.getVersion; the main frame only. The session's DevTools session in the tab keeps what it's given \
            (domains enabled, worlds, bindings) while a program controls the tab, a minute after the last command. \
            Prefer the page tools; this is for what they don't do. Events come with cdp_events.
            """,
            params: [.string("method", "The command, Domain.method.", required: true),
                     .object("params", "Its parameters."), tab]),
        CommandLineMethodSpec(
            "cdp.events", title: "DevTools events", effect: .reads,
            summary: "The DevTools events of the session's DevTools session in the tab (Page.loadEventFired, Runtime.bindingCalled…)",
            details: "Only after a domain is enabled (cdp_send Page.enable, Runtime.enable). Pass a previous answer's next as since for only new ones.",
            params: [.string("filter", "Only events whose name matches: Page.*, or a part of it."),
                     .integer("since", "Only those after this number (a previous answer's next, or cdp_send's)."),
                     .integer("limit", "At most this many, the newest."),
                     .boolean("full", "Don't cut long events short in the text."),
                     .boolean("clear", "Forget the events so far."), tab]),

        // Events and hooks
        CommandLineMethodSpec(
            "events.list", title: "Klar's events", effect: .reads,
            summary: "What happened in Klar: tabs opened, closed, navigated, loaded or failing, downloads ending, dialogs, control of tabs",
            details: """
            Each event has an id, a type and a time, and its own fields (tab: a handle as in tabs_list, url, title…). \
            Types: \(CommandLineEventFilter.types.map(\.name).joined(separator: ", ")). Private tabs' events are never \
            reported. The last 1,000 are kept while Command Line is on. To wait for what happens next, pass a previous \
            answer's next as since; urls, titles and messages come from pages.
            """,
            params: [.strings("type", "Only these types: tab.loaded, tab.* or tab for all of a kind, several separated by commas."),
                     eventMatch,
                     .integer("since", "Only events after this id (a previous answer's next): everything since then."),
                     .integer("limit", "Without since: at most this many of the newest (50 unless given; 0 for none, to start from now).")]),
        CommandLineMethodSpec(
            "hooks.add", title: "Add a hook", effect: .destructive,
            summary: "Run a program for every matching event, the event as a line of JSON on its standard input",
            details: """
            Klar asks the person first. Hooks are kept across launches and run only while Command Line is on, one run \
            at a time per hook, for 60 s at most; their output goes to a log, never to a page.
            """,
            params: [.string("event", "The events: tab.loaded, tab.*, download.finished…, several separated by commas.", required: true),
                     eventMatch,
                     .string("program", "The program's absolute path.", required: true),
                     .strings("arguments", "Its arguments."),
                     .string("directory", "The folder it runs in."),
                     .string("path", "The PATH it runs with (else Klar's own).")],
            isTool: false),
        CommandLineMethodSpec(
            "hooks.list", title: "List hooks", effect: .reads,
            summary: "The programs Klar runs for its events, with how often each ran and how its last run ended"),
        CommandLineMethodSpec(
            "hooks.remove", title: "Remove hooks", effect: .destructive,
            summary: "Remove hooks, and their logs",
            params: [.strings("hooks", "The hooks, by ID (h1), or all.", required: true)]),
        CommandLineMethodSpec(
            "hooks.log", title: "Hook output", effect: .reads,
            summary: "What a hook's program wrote, the newest lines, with each run's event and how it ended",
            params: [.string("hook", "The hook, by ID (h1).", required: true),
                     .integer("lines", "At most this many of the newest lines (50 unless given).")]),

        // Recording flows
        CommandLineMethodSpec(
            "record.start", title: "Record a flow", effect: .changes,
            summary: "Record what the person does in the tab (clicks, typing, choices) as a flow's steps",
            details: """
            The tab is shown and says it's recording; ask the person to do what the flow should do, then call \
            record_stop. Passwords, one-time codes and card numbers aren't kept: their steps name a variable.
            """,
            params: [.string("name", "The flow's name."),
                     .boolean("show", "Bring Klar to the front with the tab (true unless false)."), tab]),
        CommandLineMethodSpec(
            "record.stop", title: "Stop recording", effect: .changes,
            summary: "End the session's recording (or the tab's) and give its steps",
            details: "The klar command saves them as a flow (klar record stop); here they're only given.",
            params: [tab]),
        CommandLineMethodSpec(
            "record.status", title: "Recordings", effect: .reads,
            summary: "What's being recorded, and recordings stopped on the tab's bar that wait for record_stop"),
        CommandLineMethodSpec(
            "record.cancel", title: "Drop a recording", effect: .changes,
            summary: "End the session's recording (or the tab's) without keeping it", params: [tab]),

        // Userscripts
        CommandLineMethodSpec(
            "userscripts.list", title: "List userscripts", effect: .reads,
            summary: "The person's userscripts, whether each is on, and where it runs"),
        CommandLineMethodSpec(
            "userscripts.show", title: "Show a userscript", effect: .reads,
            summary: "A userscript's header, where it runs, and its file (its source with source)",
            params: [userscript, .boolean("source", "Give its source too.")]),
        CommandLineMethodSpec(
            "userscripts.add", title: "Add a userscript", effect: .destructive,
            summary: "Add a userscript (JavaScript with a // ==UserScript== header), or a new version of one",
            details: """
            It runs in every tab that isn't private whose address its @match or @include names, from each page's next \
            load. Klar asks the person first, in Klar: add one only when they asked for it. Headers: @name, @match, \
            @include, @exclude, @exclude-match, @run-at (document-start, document-end, document-idle), @noframes, \
            @inject-into (page, content), @grant (GM_addStyle, GM_info, unsafeWindow, GM_setValue/getValue/deleteValue/listValues and GM.*).
            """,
            params: [.string("source", "The script's source, header included.", required: true),
                     .string("url", "Where it came from, if from the web."),
                     .boolean("enabled", "Switched on (true unless false: false adds it switched off, without asking).")]),
        CommandLineMethodSpec(
            "userscripts.remove", title: "Remove a userscript", effect: .destructive,
            summary: "Remove a userscript and what it kept", params: [userscript]),
        CommandLineMethodSpec(
            "userscripts.enable", title: "Switch on a userscript", effect: .destructive,
            summary: "Switch a userscript on (Klar asks the person first)", params: [userscript]),
        CommandLineMethodSpec(
            "userscripts.disable", title: "Switch off a userscript", effect: .changes,
            summary: "Switch a userscript off, keeping it", params: [userscript]),

        // Settings
        CommandLineMethodSpec(
            "config.list", title: "List settings", effect: .reads,
            summary: "Klar's settings that programs can reach, with their values"),
        CommandLineMethodSpec(
            "config.get", title: "Get a setting", effect: .reads,
            summary: "A setting's value, what it does and the values it takes", params: [settingKey]),
        CommandLineMethodSpec(
            "config.set", title: "Change a setting", effect: .changes,
            summary: "Change one of Klar's settings (in config.toml)",
            details: """
            Some changes ask the person first (privacy, passwords, history, iCloud, tab closing, developer tools), \
            and some settings only they change (config_get says which). Only change settings the person asked you to.
            """,
            params: [settingKey, .string("value", "The new value: true or false, one of its choices, or text.", required: true)]),

        CommandLineMethodSpec(
            "methods", title: "List methods", effect: .reads,
            summary: "List the methods Klar answers",
            params: [.string("name", "Only methods whose names start with this; an exact name shows its parameters.")],
            isTool: false),
    ]

    private static let settingKey = Param.string("key", "The setting, as config_list names it (appearance.mode).", required: true)
    private static let cookieDomain = Param.string(
        "domain", "Another site's cookies, by domain (example.com): those for it, its subdomains, and domain cookies of the domains above it. "
            + "Without it, the site of the tab's page.")
    private static let eventMatch = Param.strings(
        "match", "Only events where each of these holds: field=pattern (url=*github.com*, tab=t3, kind=confirm), or a bare "
            + "pattern for the url. A pattern with * or ? is a glob over the whole value, else a part of it; case doesn't matter.")
    private static let userscript = Param.string("script", "The userscript: its ID or name (userscripts_list).", required: true)
    private static let storageKind = Param.string("kind", "Which storage.", required: true, values: ["local", "session"])

    private static let networkFilters: [Param] = [
        .string("filter", "Only requests whose address matches: * for anything, else a part of it."),
        .strings("type", "Only these types: document, script, stylesheet, image, font, media, fetch, xhr…"),
        .string("method", "Only this HTTP method (GET, POST…)."),
        .integer("status", "Only this status code."),
        .boolean("failed", "Only failed requests and those answered 400 or more."),
    ]
}

/// One method: what it is, what it takes, whether it changes anything
nonisolated struct CommandLineMethodSpec: Sendable {
    enum Effect: Sendable {
        /// Only reads
        case reads
        /// Changes something that's easily changed back (a tab opened, a space shown, a scroll)
        case changes
        /// Acts on a page or closes something: may lose what's there, or send it
        case destructive
    }

    struct Param: Sendable {
        enum Kind: String, Sendable {
            case string, integer, number, boolean, strings, object
        }

        let name: String
        let kind: Kind
        let description: String
        var required = false
        /// The values it takes, when there are only a few
        var values: [String] = []

        static func string(_ name: String, _ description: String, required: Bool = false, values: [String] = []) -> Param {
            Param(name: name, kind: .string, description: description, required: required, values: values)
        }

        static func strings(_ name: String, _ description: String, required: Bool = false, values: [String] = []) -> Param {
            Param(name: name, kind: .strings, description: description, required: required, values: values)
        }

        static func integer(_ name: String, _ description: String, required: Bool = false) -> Param {
            Param(name: name, kind: .integer, description: description, required: required)
        }

        static func number(_ name: String, _ description: String, required: Bool = false) -> Param {
            Param(name: name, kind: .number, description: description, required: required)
        }

        static func boolean(_ name: String, _ description: String) -> Param {
            Param(name: name, kind: .boolean, description: description)
        }

        static func object(_ name: String, _ description: String, required: Bool = false) -> Param {
            Param(name: name, kind: .object, description: description, required: required)
        }

        var schema: [String: Any] {
            var schema: [String: Any]
            switch kind {
            case .strings:
                var items: [String: Any] = ["type": "string"]
                if !values.isEmpty { items["enum"] = values }
                schema = ["type": "array", "items": items]
            default:
                schema = ["type": kind.rawValue]
                if !values.isEmpty { schema["enum"] = values }
            }
            schema["description"] = description
            return schema
        }

        /// How `klar methods <name>` shows it
        var line: String {
            let type = kind == .strings ? "[string]" : kind.rawValue
            let choices = values.isEmpty ? "" : " (\(values.joined(separator: "|")))"
            return "\(name): \(type)\(required ? ", required" : "")\(choices)  \(description)"
        }
    }

    let name: String
    let title: String
    let effect: Effect
    /// One line, for `klar methods`
    let summary: String
    /// More for an agent, after the summary in a tool's description
    let details: String
    let params: [Param]
    /// Whether `klar mcp` offers it as a tool
    let isTool: Bool

    init(_ name: String, title: String, effect: Effect, summary: String, details: String = "",
         params: [Param] = [], isTool: Bool = true) {
        self.name = name
        self.title = title
        self.effect = effect
        self.summary = summary
        self.details = details
        self.params = params
        self.isTool = isTool
    }

    var changes: Bool { effect != .reads }

    /// Whether it reaches the web (a page, or a tab loading one)
    var reachesWeb: Bool {
        name.hasPrefix("page.") || name == "tabs.open" || name == "dialog.accept" || name == "dialog.dismiss"
            || name.hasPrefix("cookies.") || name.hasPrefix("storage.") || name.hasPrefix("state.") || name.hasPrefix("cdp.")
    }

    /// The method's parameters as a JSON Schema
    var inputSchema: [String: Any] {
        var schema: [String: Any] = [
            "type": "object",
            "properties": Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.schema) }),
            "additionalProperties": false,
        ]
        let required = params.filter(\.required).map(\.name)
        if !required.isEmpty { schema["required"] = required }
        return schema
    }

    /// Its MCP name: `page.scrollIntoView` → `page_scroll_into_view`
    var toolName: String {
        var result = ""
        for character in name {
            if character == "." {
                result.append("_")
            } else if character.isUppercase {
                result.append("_")
                result.append(contentsOf: character.lowercased())
            } else {
                result.append(character)
            }
        }
        return result
    }

    var toolDescription: String {
        let summary = self.summary.hasSuffix(".") ? self.summary : self.summary + "."
        return details.isEmpty ? summary : summary + " " + details
    }

    /// Its MCP tool definition
    var tool: [String: Any] {
        [
            "name": toolName,
            "title": title,
            "description": toolDescription,
            "inputSchema": inputSchema,
            "annotations": [
                "title": title,
                "readOnlyHint": effect == .reads,
                "destructiveHint": effect == .destructive,
                "openWorldHint": reachesWeb,
            ] as [String: Any],
        ]
    }

    /// A request's parameters, checked against the method's: one it doesn't
    /// take is a mistake (a misspelling, a guess), except those any command
    /// carries, which are left out
    func checked(_ given: [String: Any]) throws -> [String: Any] {
        let names = Set(params.map(\.name))
        var accepted = given
        for key in given.keys where !names.contains(key) {
            guard CommandLineCatalog.globalParameters.contains(key) else {
                throw CommandLineError.usage(
                    "\(name) takes no parameter “\(key)”.",
                    remedy: params.isEmpty ? "It takes none." : "It takes " + params.map(\.name).joined(separator: ", ") + ".")
            }
            accepted.removeValue(forKey: key)
        }
        return accepted
    }
}
