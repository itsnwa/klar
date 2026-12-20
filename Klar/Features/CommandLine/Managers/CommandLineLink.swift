import Foundation

/// The `klar` command in ~/.local/bin: a link to Klar's own executable,
/// which answers as the command when it's called by that name (`KlarMain`).
/// Made while Settings › General › Command Line is on, pointed again at
/// this copy of Klar at each launch (an update keeps the path, a move
/// doesn't), and removed when the setting goes off. Only ever a link to a
/// Klar: a file of someone else's there is left alone.
nonisolated enum CommandLineLink {
    enum Status: Equatable {
        /// The link points at this copy of Klar
        case installed
        case missing
        /// Something else is at the link's path: another program's file,
        /// or a link to a Klar elsewhere this one couldn't replace
        case conflict(String)
    }

    /// This copy of Klar's executable, unless it runs from somewhere it
    /// won't stay (a quarantined download macOS translocated).
    private static var executablePath: String? {
        guard let path = Bundle.main.executablePath, !path.contains("/AppTranslocation/") else { return nil }
        return path
    }

    static var status: Status {
        let path = CommandLineProtocol.linkPath
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
            return FileManager.default.fileExists(atPath: path) ? .conflict(path) : .missing
        }
        return destination == executablePath ? .installed : .conflict(destination)
    }

    static func update(isOn: Bool) {
        if isOn { install() } else { remove() }
    }

    private static func install() {
        guard let executable = executablePath else { return }
        let path = CommandLineProtocol.linkPath
        let manager = FileManager.default
        if let destination = try? manager.destinationOfSymbolicLink(atPath: path) {
            guard destination != executable else { return }
            // Another copy of Klar's, or one that's gone: this one's now
            guard isKlarExecutable(destination) || !manager.fileExists(atPath: destination) else {
                logError(.commandLine, "\(path) links to \(destination), not Klar: left alone")
                return
            }
            try? manager.removeItem(atPath: path)
        } else if manager.fileExists(atPath: path) {
            logError(.commandLine, "\(path) is another program's: left alone")
            return
        }
        do {
            try manager.createDirectory(at: CommandLineProtocol.linkFolder, withIntermediateDirectories: true)
            try manager.createSymbolicLink(atPath: path, withDestinationPath: executable)
            logInfo(.commandLine, "linked \(path) to \(executable)")
        } catch {
            logError(.commandLine, "couldn't link \(path): \(error.localizedDescription)")
        }
    }

    private static func remove() {
        let path = CommandLineProtocol.linkPath
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path),
              isKlarExecutable(destination) else { return }
        try? FileManager.default.removeItem(atPath: path)
        logInfo(.commandLine, "removed \(path)")
    }

    /// A Klar app's executable, by where it is in its bundle
    private static func isKlarExecutable(_ path: String) -> Bool {
        path.hasSuffix(".app/Contents/MacOS/Klar")
    }

    /// Whether the user's login shell finds commands in ~/.local/bin; nil if
    /// it didn't say.
    static func isOnShellPath() async -> Bool? {
        guard let directories = await AICommandLine.shellDirectories() else { return nil }
        let folder = CommandLineProtocol.linkFolder.path
        let home = CommandLineProtocol.homeFolder.path
        return directories.contains { directory in
            let expanded = directory.replacingOccurrences(of: "~", with: home)
            return (expanded as NSString).standardizingPath == folder
        }
    }
}
