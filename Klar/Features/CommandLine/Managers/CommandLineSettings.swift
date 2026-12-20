import Foundation

/// The settings in config.toml the `klar config` command reaches, by their
/// place there (`appearance.mode`). Each is free to change, changed only
/// once the person allows it (what weakens privacy, reaches passwords,
/// removes history or closes tabs), or only read (where a change could
/// send pages, searches or files somewhere else). The Command Line setting
/// itself, link routes, site shortcuts and feature flags aren't listed.
/// Changes go through `TOMLSettingsManager`'s properties, so they apply as
/// they would from Settings.
@MainActor
struct CommandLineSetting {
    enum Access: String {
        case free
        case asks
        case readOnly = "read-only"
    }

    enum Kind {
        case bool
        case choice([String])
        case text
    }

    let key: String
    let summary: String
    let kind: Kind
    let access: Access
    /// Reaches the person's other Macs with iCloud sync
    let synced: Bool
    let get: @MainActor (TOMLSettingsManager) -> String
    let set: @MainActor (TOMLSettingsManager, String) -> Void

    var choices: [String] {
        switch kind {
        case .bool: ["true", "false"]
        case .choice(let values): values
        case .text: []
        }
    }

    /// `text` as this setting's value, or why it can't be
    func value(from text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .bool:
            switch trimmed.lowercased() {
            case "true", "on", "yes", "1": return "true"
            case "false", "off", "no", "0": return "false"
            default: throw CommandLineError.usage("\(key) is true or false, not “\(Self.clip(text))”.")
            }
        case .choice(let values):
            guard let value = values.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
                throw CommandLineError.usage("\(key) can't be “\(Self.clip(text))”.",
                                             remedy: "It takes " + values.map { "“\($0)”" }.joined(separator: ", ") + ".")
            }
            return value
        case .text:
            guard trimmed.count <= 200, !trimmed.contains(where: \.isNewline) else {
                throw CommandLineError.usage("\(key) takes one line of up to 200 characters.")
            }
            return trimmed
        }
    }

    private static func clip(_ text: String) -> String {
        text.count > 60 ? String(text.prefix(59)) + "…" : text
    }

    // MARK: - The allowlist

    static func named(_ key: String) -> CommandLineSetting? {
        let key = key.lowercased()
        return all.first { $0.key == key }
    }

    private static func bool(_ key: String, _ summary: String, access: Access, synced: Bool,
                             _ keyPath: ReferenceWritableKeyPath<TOMLSettingsManager, Bool>) -> CommandLineSetting {
        CommandLineSetting(key: key, summary: summary, kind: .bool, access: access, synced: synced,
                           get: { $0[keyPath: keyPath] ? "true" : "false" },
                           set: { $0[keyPath: keyPath] = $1 == "true" })
    }

    private static func choice<Value: RawRepresentable & CaseIterable>(
        _ key: String, _ summary: String, access: Access, synced: Bool,
        _ keyPath: ReferenceWritableKeyPath<TOMLSettingsManager, Value>
    ) -> CommandLineSetting where Value.RawValue == String {
        CommandLineSetting(key: key, summary: summary, kind: .choice(Value.allCases.map(\.rawValue)), access: access, synced: synced,
                           get: { $0[keyPath: keyPath].rawValue },
                           set: { settings, text in
                               if let value = Value(rawValue: text) { settings[keyPath: keyPath] = value }
                           })
    }

    private static func text(_ key: String, _ summary: String, access: Access, synced: Bool,
                             _ keyPath: ReferenceWritableKeyPath<TOMLSettingsManager, String>) -> CommandLineSetting {
        CommandLineSetting(key: key, summary: summary, kind: .text, access: access, synced: synced,
                           get: { $0[keyPath: keyPath] },
                           set: { $0[keyPath: keyPath] = $1 })
    }

    static let all: [CommandLineSetting] = [
        choice("general.default_search_engine", "Where searches typed in the address field go", access: .free, synced: true,
               \.defaultSearchEngine),
        text("general.custom_search_engine", "The Custom search engine's address, with %s where the words go",
             access: .readOnly, synced: true, \.customSearchEngineURL),
        bool("general.show_link_addresses_on_hover", "Show a link's address at the bottom of the page while the pointer is on it",
             access: .free, synced: true, \.showLinkAddressesOnHover),
        bool("general.web_developer_tools", "Inspect Element in every page's menu, and Safari's Develop menu for Klar's pages",
             access: .asks, synced: false, \.webDeveloperTools),
        bool("link_routing.reuse_open_tabs", "A link from another app switches to a tab already at its page",
             access: .free, synced: true, \.reuseOpenTabsForLinks),
        choice("tabs.close_action", "When open tabs close by themselves", access: .asks, synced: true, \.tabCloseAction),
        bool("tabs.open_links_in_group", "Links opened from a tab in a group open in that group",
             access: .free, synced: true, \.openLinksInGroup),
        text("downloads.location", "The folder downloads go to", access: .readOnly, synced: false, \.downloadLocation),
        choice("appearance.mode", "Light, Dark or the system's appearance", access: .free, synced: true, \.appearanceMode),
        bool("appearance.inset_web_view", "A frame of window around the page", access: .free, synced: true, \.insetWebView),
        CommandLineSetting(
            key: "ai.provider", summary: "What answers questions in Find (auto: the first one installed)",
            kind: .choice(["auto"] + AIProvider.allCases.map(\.rawValue)), access: .free, synced: false,
            get: { $0.aiProvider?.rawValue ?? "auto" },
            set: { $0.aiProvider = AIProvider(rawValue: $1) }),
        text("ai.claude_model", "The model Claude Code answers with (empty for its own default)", access: .free, synced: false,
             \.claudeModel),
        text("ai.codex_model", "The model Codex answers with (empty for its own default)", access: .free, synced: false,
             \.codexModel),
        text("ai.model", "The Ollama model", access: .free, synced: false, \.aiModel),
        text("ai.base_url", "The Ollama server's address", access: .readOnly, synced: false, \.aiBaseURL),
        bool("passwords.offer_to_save", "Offer to save a password after signing in", access: .asks, synced: true,
             \.offerToSavePasswords),
        bool("passwords.fill_sign_ins", "Offer saved accounts under sign-in fields (and let klar signin fill them)",
             access: .asks, synced: true, \.fillSignIns),
        bool("passwords.offer_passkeys", "Sign in with passkeys", access: .asks, synced: true, \.offerPasskeys),
        bool("passwords.apple_passwords", "Use accounts and codes from the Passwords app", access: .asks, synced: true,
             \.useApplePasswords),
        bool("forms.fill_contact_details", "Offer My Card under contact fields", access: .asks, synced: true,
             \.fillContactDetails),
        bool("sync.icloud", "Sync tabs, spaces and settings with iCloud", access: .asks, synced: false, \.syncWithICloud),
        choice("history.remove_items", "How long history is kept", access: .asks, synced: false, \.historyRetention),
        bool("privacy.block_trackers", "Known trackers don't load", access: .asks, synced: true, \.blockTrackers),
        choice("privacy.fingerprinting_protection", "Which tabs get fingerprinting protection", access: .asks, synced: true,
               \.fingerprintingProtection),
        bool("privacy.lock_private_tabs", "Lock private tabs while the person is away", access: .asks, synced: true,
             \.lockPrivateTabs),
    ]
}
