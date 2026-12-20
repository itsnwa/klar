import Foundation
import Observation
import WebKit

/// What keeps `klar signin` from handing a program the secrets it fills.
///
/// - Approvals: the person allows a program to sign in to a site as an
///   account once (or to fill a site's verification codes), with Touch ID
///   or the Mac's password; Klar fills that account there from then on
///   without asking. Listed in Settings › General › Command Line, where
///   they're taken back. Each Mac's own (UserDefaults), not synced.
/// - Scripted pages: a page a command ran its own scripts in (`eval`,
///   `wait --fn`, `cdp`) could read a password the moment it's filled, so
///   Klar fills none there until it loads a new document. A DevTools
///   session's scripts for new documents carry over, so a tab with one
///   stays scripted. A page reaches the pages it opened with a script, and
///   the one that opened it, through `window.opener` and the window
///   `window.open` gave it, so both checks take in those tabs too
///   (`relatedTabIDs`).
/// - Filled secrets: while a password or code Klar filled is still in a
///   page, commands that could read it there (scripts, DevTools,
///   screenshots, a field's HTML) wait, checked in the page
///   (`CommandLinePageScript`'s `filledSecrets`).
@MainActor
@Observable
final class CommandLineSignIns {
    static let shared = CommandLineSignIns()

    /// Where `klar signin` finds and fills the form: a world of its own,
    /// with the autofill script run again in it, which the page's scripts
    /// can't reach (its builtins, the payload carrying the password, the
    /// check of where the page is) and commands can't run scripts in
    static let world = WKContentWorld.world(name: "klar-signin")

    struct Approval: Codable, Hashable, Identifiable {
        /// The site's host, without `www.` (`PasswordManager.normalize`)
        let host: String
        /// The account's username; empty for the site's verification codes
        let account: String
        /// The program the person allowed, as it named itself then
        let client: String
        let approvedAt: Date

        var id: String { host + "\n" + account.lowercased() }
        var isForCodes: Bool { account.isEmpty }
    }

    /// Newest first
    private(set) var approvals: [Approval] = []

    @ObservationIgnored private var scriptedTabs: Set<UUID> = []
    @ObservationIgnored private var tabsWithSecrets: Set<UUID> = []

    private static let defaultsKey = "CommandLineSignInApprovals"

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([Approval].self, from: data) {
            approvals = saved
        }
    }

    // MARK: - Approvals

    func isApproved(host: String, account: String) -> Bool {
        let id = Self.id(host: host, account: account)
        return approvals.contains { $0.id == id }
    }

    func approve(host: String, account: String, client: String) {
        let approval = Approval(host: PasswordManager.normalize(host: host), account: account, client: client, approvedAt: Date())
        approvals.removeAll { $0.id == approval.id }
        approvals.insert(approval, at: 0)
        save()
    }

    func revoke(_ approval: Approval) {
        approvals.removeAll { $0.id == approval.id }
        save()
    }

    private static func id(host: String, account: String) -> String {
        PasswordManager.normalize(host: host) + "\n" + account.lowercased()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(approvals) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
    }

    // MARK: - Scripted pages

    /// A command ran a script of its own in the tab's page
    func commandRanScript(in tabID: UUID) {
        scriptedTabs.insert(tabID)
    }

    /// Whether a command ran a script in the tab's page, or in a page
    /// related to it by `window.opener`
    func isScripted(_ tabID: UUID) -> Bool {
        !scriptedTabs.isDisjoint(with: relatedTabIDs(of: tabID))
    }

    /// The tab and the tabs whose pages can reach its page through
    /// `window.opener`, theirs and so on: the tabs a page opened with a
    /// script (`BrowserTab.hasOpener`) and the tab that opened it, in any
    /// window
    func relatedTabIDs(of tabID: UUID) -> Set<UUID> {
        let tabs = BrowserWindowSession.allTabs
        var related: Set<UUID> = [tabID]
        var queue = [tabID]
        while let id = queue.popLast() {
            var neighbours = tabs.filter { $0.hasOpener && $0.parentTabId == id }.map(\.id)
            if let tab = tabs.first(where: { $0.id == id }), tab.hasOpener, let opener = tab.parentTabId {
                neighbours.append(opener)
            }
            for neighbour in neighbours where related.insert(neighbour).inserted {
                queue.append(neighbour)
            }
        }
        return related
    }

    /// The tab has a new document: what ran in the old one is gone, unless
    /// a DevTools session puts its scripts in every new one
    func documentDidCommit(in tabID: UUID) {
        guard scriptedTabs.contains(tabID), !CommandLineDevTools.shared.isAttached(to: tabID) else { return }
        scriptedTabs.remove(tabID)
    }

    func tabDidClose(_ tabID: UUID) {
        scriptedTabs.remove(tabID)
        tabsWithSecrets.remove(tabID)
    }

    // MARK: - Filled secrets

    /// `klar signin` filled a password or code in the tab's page
    func didFillSecret(in tabID: UUID) {
        tabsWithSecrets.insert(tabID)
    }

    /// The tabs that may still hold a secret Klar filled among `tabIDs`
    func tabsThatMayHoldSecrets(among tabIDs: Set<UUID>) -> Set<UUID> {
        tabsWithSecrets.intersection(tabIDs)
    }

    /// The tab's page no longer holds a secret Klar filled
    func secretIsGone(from tabID: UUID) {
        tabsWithSecrets.remove(tabID)
    }
}
