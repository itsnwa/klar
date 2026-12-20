import SwiftUI

/// Settings › General › Userscripts: the person's userscripts (`Userscripts`),
/// each with a switch and Remove. Shown once there's one: they're added
/// with `klar userscript add`.
struct UserscriptsSettingsSection: View {
    @ObservedObject private var userscripts = Userscripts.shared
    @State private var removing: Userscript?
    @State private var error: String?

    var body: some View {
        Group {
            if !userscripts.scripts.isEmpty {
                Section {
                    ForEach(userscripts.scripts) { script in
                        SettingsRow(title: title(of: script), subtitle: subtitle(of: script)) {
                            HStack(spacing: 8) {
                                Button("Remove") { removing = script }
                                Toggle("", isOn: enabled(script))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                            }
                        }
                    }
                } header: {
                    Text("Userscripts")
                } footer: {
                    Text(error ?? "Scripts that run in the pages they match, in tabs that aren’t private. Add them with \(CommandLineProtocol.commandName) userscript add.")
                        .foregroundStyle(error == nil ? .secondary : Color.red)
                }
            }
        }
        .onAppear { userscripts.loadIfNeeded() }
        .confirmationDialog(removing.map { "Remove “\($0.name)”?" } ?? "", isPresented: isRemoving, presenting: removing) { script in
            Button("Remove", role: .destructive) { remove(script) }
        } message: { _ in
            Text("Pages loaded from now on won’t run it, and what it kept is deleted.")
        }
    }

    private var isRemoving: Binding<Bool> {
        Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
    }

    private func enabled(_ script: Userscript) -> Binding<Bool> {
        Binding(get: { script.enabled }, set: { value in
            do {
                try userscripts.setEnabled(value, for: script.id)
                error = nil
            } catch {
                self.error = "Couldn’t save the change: \(error.localizedDescription)"
            }
        })
    }

    private func remove(_ script: Userscript) {
        do {
            try userscripts.remove(script.id)
            error = nil
        } catch {
            self.error = "Couldn’t remove it: \(error.localizedDescription)"
        }
    }

    private func title(of script: Userscript) -> String {
        script.version.isEmpty ? script.name : "\(script.name) \(script.version)"
    }

    private func subtitle(of script: Userscript) -> String {
        let pages = "On " + script.matchSummary
        guard !script.description.isEmpty else { return pages }
        let description = script.description.hasSuffix(".") ? script.description : script.description + "."
        return "\(description) \(pages)"
    }
}
