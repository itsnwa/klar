import AppKit
import LocalAuthentication
import WebKit

/// `klar signin` and `klar accounts`: a program signs in to a site with the
/// person's saved accounts, Klar's own passwords and the Passwords app's
/// (and its verification codes), filled by Klar's autofill script
/// (`__klarAutofill.fillSignIn`), so the password or code never passes
/// through the command. The person allows each site and account once, with
/// Touch ID (`CommandLineSignIns`); `accounts` lists usernames, never
/// passwords.
extension CommandLineMethods {
    func registerSignInMethods() {
        register("page.signin") { request in
            try await self.onPage(request) { tab in
                var details: [String: Any] = [:]
                var answer = try await self.reportingChanges(request, tab) {
                    let (summary, data) = try await self.signIn(request, tab)
                    details = data
                    return summary
                }
                if var data = answer.data as? [String: Any] {
                    data.merge(details) { current, _ in current }
                    answer.data = data
                }
                return answer
            }
        }
        register("accounts.list") { request in
            try await self.onPage(request, reading: true) { tab in try await self.listAccounts(request, tab) }
        }
    }

    // MARK: - Guarding what Klar filled

    /// Refuses a command that could read a password or code `klar signin`
    /// filled (a script, DevTools, a picture, a field's HTML) while one is
    /// still in the page, or in a page this one reaches through
    /// `window.opener`
    func checkNoFilledSecret(in tab: BrowserTab, _ what: String) async throws {
        let signIns = CommandLineSignIns.shared
        var holder: BrowserTab?
        for id in signIns.tabsThatMayHoldSecrets(among: signIns.relatedTabIDs(of: tab.id)) {
            guard let candidate = BrowserWindowSession.allTabs.first(where: { $0.id == id }) else {
                signIns.secretIsGone(from: id)
                continue
            }
            let holds: Bool
            do {
                holds = (try await run("filledSecrets", [], in: candidate) as? Int ?? 0) > 0
            } catch {
                // A page that can't answer may still have it
                holds = true
            }
            if holds {
                holder = candidate
                break
            }
            signIns.secretIsGone(from: id)
        }
        guard let holder else { return }
        let place = holder.id == tab.id ? "the page" : "\(CommandLineControl.shared.handle(for: holder.id)), which this page can reach"
        throw CommandLineError(
            "secret_on_page", "A password or code Klar filled is still in \(place), so \(what) can't run here yet.",
            remedy: "Submit the sign-in form first (`klar press Enter`, or click its button), or empty the field "
                + "(`klar fill <field> \"\"`).")
    }

    /// A command is about to run a script of its own in the tab's page,
    /// where it could read a password filled later: checked for a secret
    /// filled already, and remembered until the page goes
    func willRunScript(in tab: BrowserTab, _ what: String) async throws {
        try await checkNoFilledSecret(in: tab, what)
        CommandLineSignIns.shared.commandRanScript(in: tab.id)
    }

    // MARK: - Accounts

    private struct Account {
        enum Source {
            case klar(SavedCredential)
            case apple(ApplePasswordsLogin)
        }

        let username: String
        let source: Source

        var sourceName: String {
            switch source {
            case .klar: "klar"
            case .apple: "passwords"
            }
        }

        var sourceTitle: String {
            switch source {
            case .klar: "Klar's passwords"
            case .apple: "the Passwords app"
            }
        }
    }

    /// The accounts saved for a site, Klar's own first, and why the
    /// Passwords app's aren't there if they aren't
    private func savedAccounts(for host: String) async -> (accounts: [Account], note: String?) {
        let saved = (try? await PasswordManager.shared.credentials(for: host)) ?? []
        var accounts = saved.sorted { ($0.lastUsedAt ?? .distantPast) > ($1.lastUsedAt ?? .distantPast) }
            .map { Account(username: $0.username, source: .klar($0)) }
        guard TOMLSettingsManager.shared.useApplePasswords else { return (accounts, nil) }
        let apple = ApplePasswordsManager.shared
        _ = await apple.connect()
        guard apple.state == .paired else {
            return (accounts, "The Passwords app isn't connected to Klar, so its accounts aren't here: the person connects it "
                        + "once, from the key in a sign-in field or Settings › Passwords.")
        }
        do {
            for login in try await apple.logins(forHost: host)
            where !accounts.contains(where: { $0.username.caseInsensitiveCompare(login.username) == .orderedSame }) {
                accounts.append(Account(username: login.username, source: .apple(login)))
            }
        } catch {
            return (accounts, "The Passwords app didn't answer: \(error.localizedDescription)")
        }
        return (accounts, nil)
    }

    private func listAccounts(_ request: Request, _ tab: BrowserTab) async throws -> Answer {
        guard let url = URL(string: tab.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host()?.lowercased(), !host.isEmpty else {
            throw CommandLineError("no_page", "\(CommandLineControl.shared.handle(for: tab.id)) shows no website.",
                                   remedy: "Open the site first: `klar open <url>`.")
        }
        let site = PasswordManager.normalize(host: host)
        let (accounts, note) = await savedAccounts(for: host)
        let signIns = CommandLineSignIns.shared
        let data: [[String: Any]] = accounts.map {
            ["username": $0.username, "source": $0.sourceName, "allowed": signIns.isApproved(host: host, account: $0.username)]
        }
        var lines: [String]
        if accounts.isEmpty {
            lines = ["No accounts are saved for \(site)."]
        } else {
            let width = accounts.map(\.username.count).max() ?? 0
            lines = ["Accounts saved for \(site):"] + accounts.map { account in
                "  " + account.username.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + account.sourceTitle
                    + (signIns.isApproved(host: host, account: account.username) ? ", allowed" : "")
            }
            lines.append("`\(CommandLineProtocol.commandName) signin --account <username>` fills one; the person allows each the first time.")
        }
        if let note { lines.append(note) }
        return Answer(["site": site, "accounts": data, "note": orNull(note)], text: lines.joined(separator: "\n"))
    }

    // MARK: - Signing in

    private func signIn(_ request: Request, _ tab: BrowserTab) async throws -> (String, [String: Any]) {
        let settings = TOMLSettingsManager.shared
        guard settings.fillSignIns else {
            throw CommandLineError("signins_off", "Klar's Fill sign-ins setting is off.",
                                   remedy: "Ask the person: it's in Settings › Passwords.")
        }
        let signIns = CommandLineSignIns.shared
        if signIns.isScripted(tab.id) {
            // Their scripts for new documents would be in the next page too
            for id in signIns.relatedTabIDs(of: tab.id) { CommandLineDevTools.shared.release(id) }
            throw CommandLineError(
                "scripted_page", "A command ran its own scripts in this page, or in a page that opened it or that it "
                    + "opened (eval, wait --fn or cdp), which could read a password, so Klar won't fill one in it.",
                remedy: "Reload the page (`klar reload`), or the one that ran scripts, and sign in before running scripts. "
                    + "Klar ended the tab's DevTools sessions.")
        }
        let webView = try await webView(of: tab)
        guard let url = webView.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host()?.lowercased(), !host.isEmpty else {
            throw CommandLineError("no_form", "The tab shows no website to sign in to.")
        }
        let site = PasswordManager.normalize(host: host)
        let form = try await callAutofill("signInForm", nil, in: tab, webView: webView)
        let hasPassword = form["password"] as? Bool == true
        let hasUsername = form["username"] as? Bool == true
        let hasCode = form["code"] as? Bool == true
        if request.bool("code") || (hasCode && !hasPassword && !hasUsername) {
            guard hasCode else {
                throw CommandLineError("no_form", "The page has no verification code field Klar can fill.",
                                       remedy: "Look with `klar snapshot -i`: if the site asks for the code next, run this again then.")
            }
            return try await fillCode(request, tab, webView: webView, host: host, site: site, url: url)
        }
        guard hasPassword || hasUsername else {
            throw CommandLineError("no_form", "The page has no sign-in form Klar can fill.",
                                   remedy: "Open the site's sign-in page (`klar snapshot -i` shows the page's fields). "
                                       + "A form for a new password isn't filled, nor one in a frame from another site.")
        }

        let (accounts, note) = await savedAccounts(for: host)
        let account = try chooseAccount(accounts, wanted: request.string("account"),
                                        typed: form["typedUsername"] as? String ?? "", site: site, note: note)
        if !signIns.isApproved(host: host, account: account.username) {
            try await Self.askPersonToSignIn(
                client: request.client.name, site: site, account: account.username,
                title: "Let \(request.client.name) sign in to \(site) as \(account.username)?",
                detail: "Klar fills the password from \(account.sourceTitle) without showing it to \(request.client.name), "
                    + "now and whenever it signs in to \(site) as \(account.username). You can take this back in "
                    + "Settings › General › Command Line.",
                reason: "allow \(request.client.name) to sign in to \(site) as \(account.username)")
            signIns.approve(host: host, account: account.username, client: request.client.name)
        }

        var password: String?
        if hasPassword {
            switch account.source {
            case .klar(let credential):
                do {
                    password = try await PasswordManager.shared.reveal(credential)
                } catch {
                    throw CommandLineError("failed", "Klar couldn't read the password: \(error.localizedDescription)")
                }
                await PasswordManager.shared.markUsed(credential)
            case .apple(let login):
                // Passwords asks for Touch ID itself
                guard let fetched = try? await ApplePasswordsManager.shared.password(for: login) else {
                    throw CommandLineError("declined", "The Passwords app didn't give the password (the person may have cancelled).",
                                           remedy: "Ask the person, then try again.")
                }
                password = fetched
            }
        }
        var payload: [String: Any] = ["host": host, "username": account.username]
        if let password { payload["password"] = password }
        let filled = try await fillSignIn(payload, in: tab, webView: webView)
        if filled.contains("password") {
            signIns.didFillSecret(in: tab.id)
            AutofillCoordinator.shared.didFillFromCommandLine(host: host)
        }
        let submitted = try await submitIfAsked(request, webView: webView)

        var summary: String
        if filled.contains("password") {
            summary = "✓ Filled \(filled.contains("username") ? "the username and password" : "the password") for "
                + "\(account.username) on \(site), from \(account.sourceTitle)"
        } else {
            summary = "✓ Filled the username \(account.username) on \(site): the password comes next. Run "
                + "`klar signin\(request.string("account").map { " --account \($0)" } ?? "")` again once the site asks for it"
        }
        if submitted { summary += ", and pressed Return" }
        return (summary, ["site": site, "account": account.username, "source": account.sourceName,
                          "filled": filled, "submitted": submitted])
    }

    private func chooseAccount(_ accounts: [Account], wanted: String?, typed: String, site: String, note: String?) throws -> Account {
        let notice = note.map { " " + $0 } ?? ""
        guard !accounts.isEmpty else {
            throw CommandLineError("no_account", "No account is saved for \(site).\(notice)",
                                   remedy: "Ask the person to sign in themselves, or to save the account in Klar (Settings › Passwords).")
        }
        let usernames = accounts.map(\.username).joined(separator: ", ")
        if let wanted, !wanted.isEmpty {
            guard let account = accounts.first(where: { $0.username.caseInsensitiveCompare(wanted) == .orderedSame }) else {
                throw CommandLineError("no_account", "There's no account \(wanted) saved for \(site).\(notice)",
                                       remedy: "Saved there: \(usernames).")
            }
            return account
        }
        if accounts.count == 1 { return accounts[0] }
        let typed = typed.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty, let account = accounts.first(where: { $0.username.caseInsensitiveCompare(typed) == .orderedSame }) {
            return account
        }
        throw CommandLineError("ambiguous", "\(accounts.count) accounts are saved for \(site): \(usernames).",
                               remedy: "Name one: `klar signin --account <username>`.")
    }

    private func fillCode(_ request: Request, _ tab: BrowserTab, webView: WKWebView, host: String, site: String,
                          url: URL) async throws -> (String, [String: Any]) {
        guard TOMLSettingsManager.shared.useApplePasswords else {
            throw CommandLineError("codes_off", "Klar doesn't use the Passwords app, where verification codes come from.",
                                   remedy: "Ask the person to type the code, or to turn on Passwords in Settings › Passwords.")
        }
        let apple = ApplePasswordsManager.shared
        _ = await apple.connect()
        guard apple.state == .paired else {
            throw CommandLineError("not_connected", "The Passwords app isn't connected to Klar, so it has no codes for it.",
                                   remedy: "Ask the person to connect it once (the key in a sign-in field, or Settings › "
                                       + "Passwords), or to type the code.")
        }
        let frameURLs = [url.absoluteString]
        let codes: [OneTimeCode]
        do {
            codes = try await apple.oneTimeCodes(frameURLs: frameURLs)
        } catch {
            throw CommandLineError("failed", "The Passwords app didn't answer: \(error.localizedDescription)")
        }
        let code = try chooseCode(codes, wanted: request.string("account"), site: site)

        let signIns = CommandLineSignIns.shared
        if !signIns.isApproved(host: host, account: "") {
            try await Self.askPersonToSignIn(
                client: request.client.name, site: site, account: "",
                title: "Let \(request.client.name) fill verification codes on \(site)?",
                detail: "Klar fills codes from the Passwords app, and those that arrive in Messages or Mail, without "
                    + "showing them to \(request.client.name), now and whenever it signs in to \(site). You can take this "
                    + "back in Settings › General › Command Line.",
                reason: "allow \(request.client.name) to fill verification codes on \(site)")
            signIns.approve(host: host, account: "", client: request.client.name)
        }
        let value: String
        do {
            guard let fetched = try await apple.codeToFill(code, frameURLs: frameURLs) else {
                throw CommandLineError("no_code", "The Passwords app gave no code.", remedy: "Try again in a moment.")
            }
            value = fetched
        } catch let error as CommandLineError {
            throw error
        } catch {
            throw CommandLineError("failed", "The Passwords app didn't give the code: \(error.localizedDescription)")
        }
        let filled = try await fillSignIn(["host": host, "code": value], in: tab, webView: webView)
        signIns.didFillSecret(in: tab.id)
        let submitted = try await submitIfAsked(request, webView: webView)
        let source = code.isTOTP ? "the Passwords app" : "a code that arrived in Messages or Mail"
        return ("✓ Filled the verification code on \(site), from \(source)" + (submitted ? ", and pressed Return" : ""),
                ["site": site, "account": orNull(code.username), "source": code.isTOTP ? "passwords" : "delivered",
                 "filled": filled, "submitted": submitted])
    }

    /// The code to fill: the one for `wanted`'s account, else a code that
    /// arrived by message, else the only account's
    private func chooseCode(_ codes: [OneTimeCode], wanted: String?, site: String) throws -> OneTimeCode {
        guard !codes.isEmpty else {
            throw CommandLineError("no_code", "The Passwords app has no verification code for \(site) right now.",
                                   remedy: "If the site sends one by text or email, wait a moment and run `klar signin --code` "
                                       + "again; else ask the person for it.")
        }
        if let wanted, !wanted.isEmpty {
            guard let code = codes.first(where: { $0.username?.caseInsensitiveCompare(wanted) == .orderedSame }) else {
                throw CommandLineError("no_code", "The Passwords app has no code for \(wanted) on \(site).")
            }
            return code
        }
        if let delivered = codes.first(where: { !$0.isTOTP }) { return delivered }
        let usernames = Set(codes.compactMap { $0.username?.lowercased() })
        guard usernames.count <= 1 else {
            throw CommandLineError("ambiguous", "The Passwords app has codes for \(usernames.count) accounts on \(site): "
                                       + codes.compactMap(\.username).joined(separator: ", ") + ".",
                                   remedy: "Name one: `klar signin --code --account <username>`.")
        }
        return codes[0]
    }

    /// Fills through the autofill script and gives what it filled. What the
    /// page says back is kept to the names Klar knows, and its errors aren't
    /// passed on: the page has the secret.
    private func fillSignIn(_ payload: [String: Any], in tab: BrowserTab, webView: WKWebView) async throws -> [String] {
        // Touch ID and the Passwords app take a while: the tab may have
        // gone elsewhere meanwhile (checked again in the page)
        guard let host = payload["host"] as? String, webView.url?.host()?.lowercased() == host else {
            throw CommandLineError("navigated", "The page went to another site before Klar could fill it.",
                                   remedy: "Run `klar signin` again on the sign-in page.")
        }
        let result: [String: Any]
        do {
            result = try await callAutofill("fillSignIn", payload, in: tab, webView: webView)
        } catch let error as CommandLineError where error.code == "dialog_open" {
            throw error
        } catch {
            throw CommandLineError("failed", "Klar couldn't fill the form.", remedy: "Reload the page and try again.")
        }
        switch result["error"] as? String {
        case "navigated":
            throw CommandLineError("navigated", "The page went to another site before Klar could fill it.",
                                   remedy: "Run `klar signin` again on the sign-in page.")
        case .some:
            throw CommandLineError("no_form", "The sign-in form went away before Klar could fill it.",
                                   remedy: "Look with `klar snapshot -i`, and run `klar signin` again once the form shows.")
        case nil:
            let known = ["username", "password", "code"]
            return (result["filled"] as? [Any] ?? []).compactMap { $0 as? String }.filter { known.contains($0) }
        }
    }

    /// Calls a function of the autofill script's in the tab's main frame,
    /// in sign-in's own world (`CommandLineSignIns.world`), the script run
    /// there first if this document doesn't have it in that world yet.
    /// Nothing the page's scripts define takes part: in the page's world, a
    /// page of another site the tab went to during Touch ID could replace
    /// `__klarAutofill`, a builtin the check uses, or the payload's `host`
    /// (WebKit assigns the arguments' properties, so a getter on
    /// `Object.prototype` wins).
    private func callAutofill(_ function: String, _ payload: [String: Any]?, in tab: BrowserTab,
                              webView: WKWebView) async throws -> [String: Any] {
        let script = """
            if (!window.__klarAutofillInstalled) {
            \(WebViewConfiguration.autofillScript)
            }
            if (payload && payload.host && window.location.hostname !== payload.host) return { error: 'navigated' };
            return window.__klarAutofill.\(function)(payload);
            """
        let arguments: [String: Any] = ["payload": payload ?? NSNull()]
        let result = try await untilDialog(tab) {
            do {
                return try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil,
                                                             contentWorld: CommandLineSignIns.world)
            } catch {
                throw CommandLineError("script_error", "The page didn't run Klar's autofill.")
            }
        }
        guard let answer = result as? [String: Any] else {
            throw CommandLineError("no_form", "Klar's autofill isn't in this page yet.", remedy: "Wait for it to load (`klar wait --load`), or reload it.")
        }
        return answer
    }

    /// Return in the field filled last, which has focus, as a person presses it
    private func submitIfAsked(_ request: Request, webView: WKWebView) async throws -> Bool {
        guard request.bool("submit") else { return false }
        try Self.input { try WebViewInput.press(key: "Enter", in: webView) }
        return true
    }

    /// The first time a program signs in to a site as an account: the
    /// person says so in Klar, then confirms it's them with Touch ID or the
    /// Mac's password, so a program clicking can't allow it
    private static func askPersonToSignIn(client: String, site: String, account: String, title: String, detail: String,
                                          reason: String) async throws {
        let declined = "Don't ask again unless the person wants it: they can sign in themselves in the tab."
        try await askPerson(title, detail: detail, button: "Allow…", declinedRemedy: declined)
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            throw CommandLineError("declined", "This Mac can't confirm it's the person allowing it: it has no password or Touch ID.")
        }
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
                throw CommandLineError("declined", "The person didn't confirm it.", remedy: declined)
            }
        } catch let failure as CommandLineError {
            throw failure
        } catch {
            throw CommandLineError("declined", "The person didn't confirm it.", remedy: declined)
        }
    }
}
