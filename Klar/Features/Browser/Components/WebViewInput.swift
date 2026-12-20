import AppKit
import WebKit

/// Clicks, keys and scrolling sent to a web view as a person's would be:
/// NSEvents handed to the web view itself, so the page sees trusted events,
/// also while its tab is in the background (its web view has to be in a
/// window, `TabWebViewCoordinator.keepsWebViewInWindow`). Points are in the
/// viewport's CSS pixels. Used by the extension debugger
/// (`ExtensionDebuggerCompatibility`) and the `klar` command.
@MainActor
enum WebViewInput {
    enum Failure: Error {
        /// The web view isn't in a window, so it can't take events
        case notInWindow
    }

    enum MouseButton {
        case left, right, middle
    }

    enum MouseAction {
        case pressed, released, moved
    }

    enum KeyAction {
        case down, up
    }

    /// A point in the viewport's CSS pixels in the web view's window
    static func windowPoint(x: Double, y: Double, in webView: WKWebView) -> NSPoint {
        let zoom = webView.pageZoom * webView.magnification
        let inset = webView.obscuredContentInsets
        let viewX = x * zoom + inset.left
        let viewY = y * zoom + inset.top
        let point = NSPoint(x: viewX, y: webView.isFlipped ? viewY : webView.bounds.height - viewY)
        return webView.convert(point, to: nil)
    }

    /// The page takes keys and clicks as from the person: its web view is
    /// first responder in its window, when it's on screen. A background
    /// tab's page is never given the keyboard, which stays the person's;
    /// its focused element still gets the keys sent to it.
    static func focus(_ webView: WKWebView) {
        guard let window = webView.window, !webView.isHiddenOrHasHiddenAncestor else { return }
        if let responder = window.firstResponder as? NSView, responder === webView || responder.isDescendant(of: webView) { return }
        window.makeFirstResponder(webView)
    }

    /// One mouse event. `buttonsHeld` is CDP's bitmask (1 left, 2 right),
    /// which makes a move a drag.
    static func mouse(_ action: MouseAction, x: Double, y: Double, button: MouseButton = .left, buttonsHeld: Int = 0,
                      clickCount: Int = 1, modifiers: NSEvent.ModifierFlags = [], in webView: WKWebView) throws {
        guard let window = webView.window else { throw Failure.notInWindow }
        let location = windowPoint(x: x, y: y, in: webView)
        let type: NSEvent.EventType
        switch action {
        case .pressed:
            focus(webView)
            type = button == .right ? .rightMouseDown : button == .middle ? .otherMouseDown : .leftMouseDown
        case .released:
            type = button == .right ? .rightMouseUp : button == .middle ? .otherMouseUp : .leftMouseUp
        case .moved:
            type = buttonsHeld & 1 != 0 ? .leftMouseDragged : buttonsHeld & 2 != 0 ? .rightMouseDragged : .mouseMoved
        }
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: modifiers,
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: max(clickCount, 1),
                                             pressure: type == .leftMouseUp || type == .mouseMoved ? 0 : 1) else { return }
        switch type {
        case .leftMouseDown: webView.mouseDown(with: event)
        case .leftMouseUp: webView.mouseUp(with: event)
        case .rightMouseDown: webView.rightMouseDown(with: event)
        case .rightMouseUp: webView.rightMouseUp(with: event)
        case .otherMouseDown: webView.otherMouseDown(with: event)
        case .otherMouseUp: webView.otherMouseUp(with: event)
        case .leftMouseDragged: webView.mouseDragged(with: event)
        case .rightMouseDragged: webView.rightMouseDragged(with: event)
        default: webView.mouseMoved(with: event)
        }
    }

    /// A whole click, or `count` of them in a row (2 for a double click):
    /// the pointer moves there, then presses and lets go
    static func click(x: Double, y: Double, button: MouseButton = .left, count: Int = 1,
                      modifiers: NSEvent.ModifierFlags = [], in webView: WKWebView) throws {
        try mouse(.moved, x: x, y: y, modifiers: modifiers, in: webView)
        for number in 1...max(count, 1) {
            try mouse(.pressed, x: x, y: y, button: button, clickCount: number, modifiers: modifiers, in: webView)
            try mouse(.released, x: x, y: y, button: button, clickCount: number, modifiers: modifiers, in: webView)
        }
    }

    /// A scroll wheel's turn at a point, in CSS pixels (positive goes down
    /// and right, as `deltaY` does in the page)
    static func scroll(deltaX: Double, deltaY: Double, x: Double, y: Double,
                       modifiers: NSEvent.ModifierFlags = [], in webView: WKWebView) throws {
        guard let window = webView.window else { throw Failure.notInWindow }
        let screenPoint = window.convertPoint(toScreen: windowPoint(x: x, y: y, in: webView))
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                  wheel1: Int32(-deltaY), wheel2: Int32(-deltaX), wheel3: 0) else { return }
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        event.location = CGPoint(x: screenPoint.x, y: screenHeight - screenPoint.y)
        event.flags = CGEventFlags(rawValue: UInt64(modifiers.rawValue))
        if let wheel = NSEvent(cgEvent: event) { webView.scrollWheel(with: wheel) }
    }

    /// One key going down or up, by the DOM's `key` and `code` ("Enter",
    /// "KeyA"); `text` is what it types, if anything
    static func key(_ action: KeyAction, key: String, code: String, text: String? = nil,
                    modifiers: NSEvent.ModifierFlags = [], autoRepeat: Bool = false, in webView: WKWebView) throws {
        guard let window = webView.window else { throw Failure.notInWindow }
        focus(webView)
        let keyCode = keyCodes[code] ?? 0
        let special = specialCharacters[key]
        let characters = action == .up ? (special ?? (key.count == 1 ? key : ""))
            : text.flatMap { $0.isEmpty ? nil : $0 } ?? special ?? (key.count == 1 ? key : "")
        guard let event = NSEvent.keyEvent(with: action == .up ? .keyUp : .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: special ?? (key.count == 1 ? key.lowercased() : characters),
                                           isARepeat: autoRepeat, keyCode: keyCode) else { return }
        if action == .up { webView.keyUp(with: event) } else { webView.keyDown(with: event) }
    }

    /// A key pressed and let go
    static func press(key: String, code: String? = nil, text: String? = nil,
                      modifiers: NSEvent.ModifierFlags = [], in webView: WKWebView) throws {
        let code = code ?? Self.code(forKey: key)
        let text = text ?? (modifiers.isDisjoint(with: [.command, .control]) ? typedText(forKey: key) : nil)
        try self.key(.down, key: key, code: code, text: text, modifiers: modifiers, in: webView)
        try self.key(.up, key: key, code: code, modifiers: modifiers, in: webView)
    }

    /// Text typed into the focused element: input events as from the
    /// keyboard, without a key event for each character
    static func insertText(_ text: String, in webView: WKWebView) {
        focus(webView)
        webView.insertText(text)
    }

    /// Editing commands a key would run, as on a Mac (selectAll, copy, …):
    /// NSResponder's from `editingCommands`, never any other selector
    static func perform(editingCommands commands: [String], in webView: WKWebView) {
        focus(webView)
        for command in commands where editingCommands.contains(command) {
            NSApp.sendAction(Selector(command + ":"), to: webView, from: nil)
        }
    }

    /// The DOM `code` of a key named by its `key` ("a" → "KeyA")
    static func code(forKey key: String) -> String {
        if keyCodes[key] != nil { return key }
        guard key.count == 1, let character = key.uppercased().first else { return key }
        if character.isLetter, character.isASCII { return "Key\(character)" }
        if character.isNumber, character.isASCII { return "Digit\(character)" }
        return punctuationCodes[character] ?? key
    }

    /// What a key types without ⌘ or ⌃: a character key itself, Enter a
    /// return, Tab a tab
    private static func typedText(forKey key: String) -> String? {
        if key.count == 1 { return key }
        switch key {
        case "Enter", "NumpadEnter": return "\r"
        case "Tab": return "\t"
        case "Space": return " "
        default: return nil
        }
    }

    static let editingCommands: Set<String> = [
        "selectAll", "copy", "cut", "paste", "pasteAndMatchStyle", "undo", "redo",
        "deleteBackward", "deleteForward", "deleteWordBackward", "deleteWordForward",
        "deleteToBeginningOfLine", "deleteToEndOfLine", "deleteToBeginningOfParagraph", "deleteToEndOfParagraph",
        "insertNewline", "insertTab", "insertBacktab", "insertLineBreak", "insertParagraphSeparator",
        "moveLeft", "moveRight", "moveUp", "moveDown", "moveWordLeft", "moveWordRight",
        "moveToBeginningOfLine", "moveToEndOfLine", "moveToBeginningOfParagraph", "moveToEndOfParagraph",
        "moveToBeginningOfDocument", "moveToEndOfDocument", "moveLeftAndModifySelection", "moveRightAndModifySelection",
        "moveUpAndModifySelection", "moveDownAndModifySelection", "moveWordLeftAndModifySelection",
        "moveWordRightAndModifySelection", "moveToBeginningOfLineAndModifySelection", "moveToEndOfLineAndModifySelection",
        "moveToBeginningOfDocumentAndModifySelection", "moveToEndOfDocumentAndModifySelection",
        "scrollPageUp", "scrollPageDown", "scrollToBeginningOfDocument", "scrollToEndOfDocument",
        "pageUp", "pageDown", "transpose", "yank",
    ]

    static let keyCodes: [String: UInt16] = {
        var codes: [String: UInt16] = [
            "Enter": 36, "NumpadEnter": 76, "Tab": 48, "Space": 49, "Backspace": 51, "Escape": 53, "Delete": 117,
            "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126, "Home": 115, "End": 119,
            "PageUp": 116, "PageDown": 121, "Minus": 27, "Equal": 24, "BracketLeft": 33, "BracketRight": 30,
            "Backslash": 42, "Semicolon": 41, "Quote": 39, "Comma": 43, "Period": 47, "Slash": 44, "Backquote": 50,
            "ShiftLeft": 56, "ShiftRight": 60, "ControlLeft": 59, "ControlRight": 62, "AltLeft": 58, "AltRight": 61,
            "MetaLeft": 55, "MetaRight": 54, "CapsLock": 57,
            "F1": 122, "F2": 120, "F3": 99, "F4": 118, "F5": 96, "F6": 97, "F7": 98, "F8": 100, "F9": 101,
            "F10": 109, "F11": 103, "F12": 111,
        ]
        let letters: [(Character, UInt16)] = [("A", 0), ("S", 1), ("D", 2), ("F", 3), ("H", 4), ("G", 5), ("Z", 6), ("X", 7),
            ("C", 8), ("V", 9), ("B", 11), ("Q", 12), ("W", 13), ("E", 14), ("R", 15), ("Y", 16), ("T", 17), ("O", 31),
            ("U", 32), ("I", 34), ("P", 35), ("L", 37), ("J", 38), ("K", 40), ("N", 45), ("M", 46)]
        for (letter, code) in letters { codes["Key\(letter)"] = code }
        let digits: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
        for (digit, code) in digits.enumerated() { codes["Digit\(digit)"] = code }
        return codes
    }()

    private static let punctuationCodes: [Character: String] = [
        "-": "Minus", "=": "Equal", "[": "BracketLeft", "]": "BracketRight", "\\": "Backslash", ";": "Semicolon",
        "'": "Quote", ",": "Comma", ".": "Period", "/": "Slash", "`": "Backquote", " ": "Space",
    ]

    static let specialCharacters: [String: String] = [
        "Enter": "\r", "Tab": "\t", "Backspace": "\u{7F}", "Escape": "\u{1B}",
        "Delete": String(UnicodeScalar(NSDeleteFunctionKey)!), "ArrowUp": String(UnicodeScalar(NSUpArrowFunctionKey)!),
        "ArrowDown": String(UnicodeScalar(NSDownArrowFunctionKey)!), "ArrowLeft": String(UnicodeScalar(NSLeftArrowFunctionKey)!),
        "ArrowRight": String(UnicodeScalar(NSRightArrowFunctionKey)!), "Home": String(UnicodeScalar(NSHomeFunctionKey)!),
        "End": String(UnicodeScalar(NSEndFunctionKey)!), "PageUp": String(UnicodeScalar(NSPageUpFunctionKey)!),
        "PageDown": String(UnicodeScalar(NSPageDownFunctionKey)!),
        "F1": String(UnicodeScalar(NSF1FunctionKey)!), "F2": String(UnicodeScalar(NSF2FunctionKey)!),
        "F3": String(UnicodeScalar(NSF3FunctionKey)!), "F4": String(UnicodeScalar(NSF4FunctionKey)!),
        "F5": String(UnicodeScalar(NSF5FunctionKey)!), "F6": String(UnicodeScalar(NSF6FunctionKey)!),
        "F7": String(UnicodeScalar(NSF7FunctionKey)!), "F8": String(UnicodeScalar(NSF8FunctionKey)!),
        "F9": String(UnicodeScalar(NSF9FunctionKey)!), "F10": String(UnicodeScalar(NSF10FunctionKey)!),
        "F11": String(UnicodeScalar(NSF11FunctionKey)!), "F12": String(UnicodeScalar(NSF12FunctionKey)!),
    ]
}
