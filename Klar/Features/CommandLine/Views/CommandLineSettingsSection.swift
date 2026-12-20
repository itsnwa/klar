import SwiftUI

/// Settings › General › Command Line: whether programs may control Klar
/// with the `klar` command, where the command is, and the skill that
/// teaches coding agents to use it.
struct CommandLineSettingsSection: View {
    @ObservedObject var settingsManager: TOMLSettingsManager
    @State private var linkStatus = CommandLineLink.status
    /// Whether the login shell looks in ~/.local/bin: nil until it's said
    @State private var isOnShellPath: Bool?
    @State private var skillAgents: [KlarCLISkill.Agent] = []
    @State private var installedSkills: Set<KlarCLISkill.Agent> = []
    @State private var skillError: String?

    private var command: String { CommandLineProtocol.commandName }

    var body: some View {
        Section("Command Line") {
            Toggle(isOn: $settingsManager.commandLine) {
                Text("Let programs control Klar")
                Text("Coding agents and scripts can open pages, read them and act in them with the \(command) command. A tab a program acts in says so, with a button to stop it. Private tabs are never reachable")
            }

            if settingsManager.commandLine {
                SettingsRow(title: "The \(command) command", subtitle: linkSubtitle) {
                    if case .installed = linkStatus {
                        Button("Copy Path") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(CommandLineProtocol.linkPath, forType: .string)
                        }
                    }
                }

                SettingsRow(title: "Coding agents", subtitle: skillsSubtitle) {
                    if !skillAgents.isEmpty {
                        Button(installedSkills.isSuperset(of: skillAgents) ? "Update Skill" : "Install Skill") {
                            installSkills()
                        }
                    }
                }
            }
        }
        .task(id: settingsManager.commandLine) {
            // The server makes the link as the setting turns on
            try? await Task.sleep(for: .milliseconds(300))
            refresh()
            if settingsManager.commandLine, isOnShellPath == nil {
                isOnShellPath = await CommandLineLink.isOnShellPath()
            }
        }
    }

    private var linkSubtitle: String {
        let folder = CommandLineProtocol.linkFolder.path.replacingOccurrences(of: CommandLineProtocol.homeFolder.path, with: "~")
        switch linkStatus {
        case .installed:
            if isOnShellPath == false {
                return "In \(folder), which your shell doesn’t look in: add export PATH=\"$HOME/.local/bin:$PATH\" to your shell’s profile. Run \(command) help to see what it does"
            }
            return "In \(folder). Run \(command) help to see what it does"
        case .missing:
            return "Klar couldn’t put it in \(folder)"
        case .conflict(let path):
            return "\(CommandLineProtocol.linkPath.replacingOccurrences(of: CommandLineProtocol.homeFolder.path, with: "~")) is another program’s (\(path)), so Klar left it alone"
        }
    }

    private var skillsSubtitle: String {
        if let skillError { return skillError }
        if skillAgents.isEmpty {
            return "A skill teaches a coding agent to use the command. No agents found: run \(command) skills install --agent claude-code, codex or general"
        }
        let names = skillAgents.map(\.title).formatted(.list(type: .and))
        if installedSkills.isSuperset(of: skillAgents) {
            return "\(names) know how to use the command. Klar keeps their skill up to date"
        }
        return "Teach \(names) to use the command, with a skill in their own folder"
    }

    private func refresh() {
        linkStatus = CommandLineLink.status
        skillAgents = KlarCLISkill.Agent.allCases.filter { $0.isInstalledOnThisMac && $0 != .general }
        installedSkills = Set(KlarCLISkill.Agent.allCases.filter { KlarCLISkill.isInstalled(for: $0) })
    }

    private func installSkills() {
        skillError = nil
        do {
            for agent in skillAgents {
                try KlarCLISkill.install(for: agent)
            }
        } catch {
            skillError = "Couldn’t install the skill: \(error.localizedDescription)"
        }
        refresh()
    }
}
