import AppKit
import WebKit

/// The dialogs a page asks for in a tab a program controls: `alert`,
/// `confirm`, `prompt`, "Leave this page?" (`beforeunload`) and the file
/// chooser. `CustomWKUIDelegate` asks here before showing its sheet; for a
/// controlled tab the dialog waits for the program instead of the person
/// (`klar dialog accept|dismiss`, `klar upload`), or is answered at once by
/// the controlling session's policy (`klar dialog policy`).
///
/// While an `alert`, `confirm`, `prompt` or "Leave this page?" waits, the
/// page's scripts wait too: page commands fail with `dialog_open` rather
/// than hang (`CommandLineMethods.untilDialog`). When control ends (the
/// minute after the last command, Stop, the setting going off), a waiting
/// dialog is shown to the person as usual, and a file chooser is cancelled.
@MainActor
final class CommandLineDialogs {
    static let shared = CommandLineDialogs()

    private init() {}

    enum Kind: String {
        case alert
        case confirm
        case prompt
        case leavePage = "leave page"
        case fileChooser = "file chooser"

        /// Whether the page's scripts wait for the answer
        var blocksPage: Bool { self != .fileChooser }
    }

    /// What a session does with a page's dialogs
    enum Policy: String {
        /// Waits for `klar dialog accept|dismiss`
        case hold
        case accept
        case dismiss
    }

    enum Reply {
        case accept(String?)
        case dismiss
        case files([URL])
    }

    final class Dialog {
        let number: Int
        let tabID: UUID
        let kind: Kind
        let message: String
        let defaultText: String?
        /// The origin of the frame that asked
        let origin: String?
        let openedAt = Date()
        let allowsMultipleFiles: Bool
        let allowsDirectories: Bool
        fileprivate let reply: (Reply) -> Void
        fileprivate let showToPerson: (() -> Void)?
        fileprivate var isAnswered = false

        fileprivate init(number: Int, tabID: UUID, kind: Kind, message: String, defaultText: String?, origin: String?,
                         allowsMultipleFiles: Bool, allowsDirectories: Bool,
                         reply: @escaping (Reply) -> Void, showToPerson: (() -> Void)?) {
            self.number = number
            self.tabID = tabID
            self.kind = kind
            self.message = message
            self.defaultText = defaultText
            self.origin = origin
            self.allowsMultipleFiles = allowsMultipleFiles
            self.allowsDirectories = allowsDirectories
            self.reply = reply
            self.showToPerson = showToPerson
        }

        /// One line: `confirm “Delete this?” (from https://example.com)`
        var summary: String {
            var text: String
            switch kind {
            case .alert, .confirm, .prompt:
                text = "\(kind.rawValue) “\(CommandLineMethods.clip(message, 300))”"
                if kind == .prompt, let defaultText, !defaultText.isEmpty { text += " (default “\(CommandLineMethods.clip(defaultText, 80))”)" }
            case .leavePage:
                text = "“Leave this page?” (changes made on it may not be saved)"
            case .fileChooser:
                text = "file chooser" + (allowsMultipleFiles ? " (several files)" : " (one file)")
                    + (allowsDirectories ? ", folders allowed" : "")
            }
            if let origin { text += " from \(origin)" }
            return text
        }

        var data: [String: Any] {
            var data: [String: Any] = ["kind": kind.rawValue, "message": message, "openedAt": openedAt]
            if let defaultText { data["defaultText"] = defaultText }
            if let origin { data["origin"] = origin }
            if kind == .fileChooser {
                data["multiple"] = allowsMultipleFiles
                data["directories"] = allowsDirectories
            }
            return data
        }

        /// How to answer it, for the command's text
        var howToAnswer: String {
            switch kind {
            case .alert: "`klar dialog accept` closes it"
            case .confirm: "`klar dialog accept` (OK) or `klar dialog dismiss` (Cancel)"
            case .prompt: "`klar dialog accept [text]` or `klar dialog dismiss`"
            case .leavePage: "`klar dialog accept` leaves the page, `klar dialog dismiss` stays on it"
            case .fileChooser: "`klar upload <file>…` chooses files, `klar dialog dismiss` cancels"
            }
        }
    }

    /// A dialog answered while a program controlled its tab
    struct Answered {
        let number: Int
        let tabID: UUID
        /// "alert “Saved” accepted (the session's dialog policy)"
        let summary: String
    }

    private var pending: [UUID: Dialog] = [:]
    private(set) var answered: [Answered] = []
    private var lastNumber = 0

    /// Files for the next file chooser in a tab (`klar upload <selector>`),
    /// and what became of them
    private var uploads: [UUID: [URL]] = [:]
    private(set) var uploadResults: [UUID: UploadResult] = [:]

    enum UploadResult {
        case chosen
        /// The chooser takes one file and several were named: it waits
        case tooMany
        /// It takes files, not the folders named: it waits
        case folders
    }

    /// The newest number now: what an action started after
    var mark: Int { lastNumber }

    func dialog(in tabID: UUID) -> Dialog? {
        pending[tabID]
    }

    /// A dialog the page's scripts wait on
    func blockingDialog(in tabID: UUID) -> Dialog? {
        pending[tabID].flatMap { $0.kind.blocksPage ? $0 : nil }
    }

    func answered(in tabID: UUID, after number: Int) -> [Answered] {
        answered.filter { $0.tabID == tabID && $0.number > number }
    }

    // MARK: - From the UI delegate

    /// A page asks for a dialog. False when its tab isn't a program's: the
    /// UI delegate then shows it to the person as usual. `reply` hands
    /// WebKit the answer; `showToPerson` shows the usual sheet, for when
    /// control ends before the program answers.
    func intercept(tabID: UUID, kind: Kind, message: String, defaultText: String? = nil, frame: WKFrameInfo?,
                   allowsMultipleFiles: Bool = false, allowsDirectories: Bool = false,
                   reply: @escaping (Reply) -> Void, showToPerson: (() -> Void)?) -> Bool {
        let control = CommandLineControl.shared
        guard TOMLSettingsManager.shared.commandLine, control.isControlled(tabID) else { return false }
        lastNumber += 1
        let origin = frame.map { CommandLineRecorder.origin($0.securityOrigin) }
        let dialog = Dialog(number: lastNumber, tabID: tabID, kind: kind, message: message, defaultText: defaultText,
                            origin: origin, allowsMultipleFiles: allowsMultipleFiles, allowsDirectories: allowsDirectories,
                            reply: reply, showToPerson: showToPerson)
        CommandLineEvents.shared.dialogOpened(dialog)
        if kind == .fileChooser, let files = uploads.removeValue(forKey: tabID) {
            if files.count > 1, !allowsMultipleFiles {
                uploadResults[tabID] = .tooMany
            } else if !allowsDirectories, files.contains(where: { $0.hasDirectoryPath }) {
                uploadResults[tabID] = .folders
            } else {
                uploadResults[tabID] = .chosen
                answer(dialog, .files(files), by: "for `klar upload`")
                return true
            }
        } else if kind != .fileChooser, let session = control.controllingSession(of: tabID), session.dialogPolicy != .hold {
            let reply: Reply = session.dialogPolicy == .accept ? .accept(session.dialogPolicyText) : .dismiss
            answer(dialog, reply, by: "by the session's dialog policy")
            return true
        }
        // One at a time: WebKit asks for the next once this is answered
        if let earlier = pending.removeValue(forKey: tabID) {
            answer(earlier, .dismiss, by: "as another came")
        }
        pending[tabID] = dialog
        return true
    }

    // MARK: - From the command

    /// Answers the tab's dialog, giving it back
    @discardableResult
    func answer(in tabID: UUID, _ reply: Reply) -> Dialog? {
        guard let dialog = pending.removeValue(forKey: tabID) else { return nil }
        answer(dialog, reply, by: nil)
        return dialog
    }

    func expectUpload(_ files: [URL], in tabID: UUID) {
        uploads[tabID] = files
        uploadResults.removeValue(forKey: tabID)
    }

    /// The files weren't asked for: the next chooser goes to the person again
    func cancelUpload(in tabID: UUID) {
        uploads.removeValue(forKey: tabID)
    }

    func takeUploadResult(in tabID: UUID) -> UploadResult? {
        uploadResults.removeValue(forKey: tabID)
    }

    /// Control of the tab has ended: a waiting dialog goes to the person
    /// (the page is still waiting for it), unless `toPerson` is false or
    /// the tab has gone; a file chooser is cancelled
    func handOver(_ tabID: UUID, toPerson: Bool) {
        uploads.removeValue(forKey: tabID)
        uploadResults.removeValue(forKey: tabID)
        guard let dialog = pending.removeValue(forKey: tabID) else { return }
        let tabIsOpen = BrowserWindowSession.allTabs.contains { $0.id == tabID }
        if toPerson, tabIsOpen, dialog.kind.blocksPage, let show = dialog.showToPerson {
            dialog.isAnswered = true
            show()
        } else {
            answer(dialog, .dismiss, by: "as control of the tab ended")
        }
    }

    private func answer(_ dialog: Dialog, _ reply: Reply, by how: String?) {
        guard !dialog.isAnswered else { return }
        dialog.isAnswered = true
        dialog.reply(reply)
        let verb: String = switch (reply, dialog.kind) {
        case (.files(let files), _): "answered with \(files.map(\.lastPathComponent).joined(separator: ", "))"
        case (.accept(let text?), .prompt): "accepted with “\(CommandLineMethods.clip(text, 80))”"
        case (.accept, .alert): "closed"
        case (.accept, .leavePage): "accepted: left the page"
        case (.accept, _): "accepted"
        case (.dismiss, .leavePage): "dismissed: stayed on the page"
        case (.dismiss, _): "dismissed"
        }
        CommandLineEvents.shared.dialogAnswered(dialog, how: verb + (how.map { " " + $0 } ?? ""))
        lastNumber += 1
        answered.append(Answered(number: lastNumber, tabID: dialog.tabID,
                                 summary: dialog.summary + " " + verb + (how.map { " " + $0 } ?? "")))
        if answered.count > 50 { answered.removeFirst(answered.count - 50) }
    }
}
