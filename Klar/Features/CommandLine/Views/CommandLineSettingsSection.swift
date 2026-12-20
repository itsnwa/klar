import SwiftUI

/// Settings › General › Command Line: whether programs may control Klar
/// with the `klar` command, where the command is, the skill that teaches
/// coding agents to use it, and its MCP server for agents that prefer tools.
struct CommandLineSettingsSection: View {
    @ObservedObject var settingsManager: TOMLSettingsManager
    @State private var linkStatus = CommandLineLink.status
    /// Whether the login shell looks in ~/.local/bin: nil until it's said
    @State private var isOnShellPath: Bool?
    @State private var skillAgents: [KlarCLISkill.Agent] = []
    @State private var installedSkills: Set<KlarCLISkill.Agent> = []
    @State private var skillError: String?
    @State private var mcpAgents: [KlarMCP.Installer.Agent] = []
    @State private var addedMCP: Set<KlarMCP.Installer.Agent> = []
    @State private var mcpError: String?
    @State private var isAddingMCP = false

    private var command: String { CommandLineProtocol.commandName }
    private var signIns: CommandLineSignIns { .shared }

    /// Who may sign in with it, and since when: Klar fills it for programs
    /// without asking until it's removed
    private func signInSubtitle(_ approval: CommandLineSignIns.Approval) -> String {
        let what = approval.isForCodes ? "fill its verification codes" : "sign in as this account"
        return "Programs may \(what) with \(command) signin without asking again. \(approval.client) was allowed on "
            + approval.approvedAt.formatted(date: .abbreviated, time: .omitted)
    }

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

                SettingsRow(title: "MCP server", subtitle: mcpSubtitle) {
                    if !mcpAgents.isEmpty, !addedMCP.isSuperset(of: mcpAgents) {
                        Button("Add Server") {
                            addMCPServer()
                        }
                        .disabled(isAddingMCP)
                    }
                }
            }

            // Shown with the setting off too, so they can still be taken back
            ForEach(signIns.approvals) { approval in
                SettingsRow(title: approval.isForCodes ? "Verification codes on \(approval.host)" : "\(approval.account) on \(approval.host)",
                            subtitle: signInSubtitle(approval)) {
                    Button("Remove") {
                        signIns.revoke(approval)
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

    private var mcpSubtitle: String {
        if let mcpError { return mcpError }
        let others = "Other apps: run \(command) mcp config for the settings to add"
        if mcpAgents.isEmpty {
            return "For agents and apps that call tools rather than run commands. \(others)"
        }
        let names = mcpAgents.map(\.title).formatted(.list(type: .and))
        if addedMCP.isSuperset(of: mcpAgents) {
            return "\(names) can use Klar’s tools. \(others)"
        }
        return "Add Klar’s tools to \(names), for agents that call tools rather than run commands. \(others)"
    }

    private func refresh() {
        linkStatus = CommandLineLink.status
        skillAgents = KlarCLISkill.Agent.allCases.filter { $0.isInstalledOnThisMac && $0 != .general }
        installedSkills = Set(KlarCLISkill.Agent.allCases.filter { KlarCLISkill.isInstalled(for: $0) })
        let installer = KlarMCP.Installer(environment: ProcessInfo.processInfo.environment)
        mcpAgents = KlarMCP.Installer.Agent.allCases.filter(\.isInstalledOnThisMac)
        addedMCP = Set(mcpAgents.filter { installer.isInstalled(for: $0) })
    }

    /// Adds the server to the agents that don't have it, with their own
    /// commands (`claude mcp add`), found on the shell's PATH
    private func addMCPServer() {
        mcpError = nil
        isAddingMCP = true
        let agents = mcpAgents.filter { !addedMCP.contains($0) }
        Task {
            let environment = await AICommandLine.environment()
            let failure = await Self.addServer(to: agents, environment: environment)
            if let failure { mcpError = "Couldn’t add the server: \(failure)" }
            isAddingMCP = false
            refresh()
        }
    }

    @concurrent
    private static func addServer(to agents: [KlarMCP.Installer.Agent], environment: [String: String]) async -> String? {
        let installer = KlarMCP.Installer(environment: environment)
        for agent in agents {
            do {
                try installer.install(for: agent)
            } catch let error as CommandLineError {
                return error.message + (error.remedy.map { " \($0)" } ?? "")
            } catch {
                return error.localizedDescription
            }
        }
        return nil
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
