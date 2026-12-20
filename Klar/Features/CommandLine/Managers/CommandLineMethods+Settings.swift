import Foundation

/// `klar config`'s methods: the settings in config.toml that programs may
/// read and change (`CommandLineSetting.all`).
extension CommandLineMethods {
    func registerSettingsMethods() {
        register("config.list") { _ in
            let settings = TOMLSettingsManager.shared
            let all = CommandLineSetting.all
            let width = all.map(\.key.count).max() ?? 0
            let lines = all.map { setting in
                let value = setting.get(settings)
                let access = setting.access == .free ? "" : "  (\(setting.access == .asks ? "asks the person" : "read-only"))"
                return setting.key.padding(toLength: width, withPad: " ", startingAt: 0)
                    + " = " + Self.shown(value) + access
            }
            return Answer(all.map { Self.settingData($0, settings) },
                          text: (lines + ["", "`\(CommandLineProtocol.commandName) config get <key>` says what one is and takes."])
                              .joined(separator: "\n"))
        }
        register("config.get") { request in
            let setting = try Self.setting(request)
            let settings = TOMLSettingsManager.shared
            var lines = ["\(setting.key) = \(Self.shown(setting.get(settings)))", setting.summary]
            if !setting.choices.isEmpty { lines.append("Takes " + setting.choices.joined(separator: ", ") + ".") }
            switch setting.access {
            case .free: lines.append("Programs may change it.")
            case .asks: lines.append("Changing it asks the person first.")
            case .readOnly: lines.append("Only the person changes it, in Settings.")
            }
            if setting.synced { lines.append("Synced with the person's other Macs while iCloud sync is on.") }
            return Answer(Self.settingData(setting, settings), text: lines.joined(separator: "\n"))
        }
        register("config.set") { request in
            let setting = try Self.setting(request)
            guard let text = request.string("value") else { throw CommandLineError.usage("Give the value to set \(setting.key) to.") }
            guard setting.access != .readOnly else {
                throw CommandLineError("read_only", "Programs can't change \(setting.key).",
                                       remedy: "The person can change it in Settings, if they want to.")
            }
            let settings = TOMLSettingsManager.shared
            let value = try setting.value(from: text)
            let old = setting.get(settings)
            guard value != old else {
                return Answer(Self.settingData(setting, settings), text: "✓ \(setting.key) is already \(Self.shown(value))")
            }
            if setting.access == .asks {
                try await Self.askPerson(
                    "Change “\(setting.summary)”?",
                    detail: "\(request.client.name) wants to change \(setting.key) from \(Self.shown(old)) to \(Self.shown(value)).",
                    button: "Change Setting",
                    declinedRemedy: "Don't ask again unless the person wants it: they can change it in Settings themselves.")
            }
            setting.set(settings, value)
            let now = setting.get(settings)
            guard now == value else {
                throw CommandLineError("failed", "\(setting.key) is still \(Self.shown(now)).")
            }
            return Answer(Self.settingData(setting, settings),
                          text: "✓ \(setting.key): \(Self.shown(old)) → \(Self.shown(now))"
                              + (setting.synced && settings.syncWithICloud ? " (on the person's other Macs too)" : ""))
        }
    }

    private static func setting(_ request: Request) throws -> CommandLineSetting {
        let key = try request.require("key", "a setting (section.key, from `klar config`)")
        guard let setting = CommandLineSetting.named(key) else {
            throw CommandLineError("unknown_setting", "Programs can't reach a setting \(key).",
                                   remedy: "`\(CommandLineProtocol.commandName) config` lists the ones they can.")
        }
        return setting
    }

    private static func shown(_ value: String) -> String {
        value.isEmpty ? "\"\"" : value
    }

    private static func settingData(_ setting: CommandLineSetting, _ settings: TOMLSettingsManager) -> [String: Any] {
        var data: [String: Any] = [
            "key": setting.key, "value": setting.get(settings), "summary": setting.summary,
            "access": setting.access.rawValue, "synced": setting.synced,
        ]
        if !setting.choices.isEmpty { data["choices"] = setting.choices }
        return data
    }
}
