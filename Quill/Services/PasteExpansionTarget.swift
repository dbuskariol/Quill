import AppKit
import ApplicationServices
import Carbon

/// A single synthetic keyboard event in a paced, modifier-clean expansion sequence.
struct SyntheticKeyStep: Equatable, Sendable {
    let keyCode: CGKeyCode
    let keyDown: Bool
    let flags: CGEventFlags
    let delayAfterMillis: Int
}

/// Does not require AX text setters or a complete document value.
@MainActor struct PasteExpansionTarget {
    static let eventMarker: Int64 = 0x5155494C4C
    static let opaqueClipboardRestoreDelay: Duration = .milliseconds(450)

    private static let nonTextControlRoles: Set<String> = [
        kAXButtonRole, kAXMenuButtonRole, kAXMenuItemRole, kAXMenuRole,
        kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
        kAXSliderRole, kAXTabGroupRole, kAXToolbarRole, kAXImageRole
    ]

    let pid: pid_t
    let element: AXUIElement
    let window: AXUIElement?
    let text: String?
    let selection: CFRange?

    var matchingText: String? {
        guard let text, let selection, selection.location <= text.utf16.count else { return nil }
        return text
    }

    static func capture(pid: pid_t) -> Self? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let element = AccessibilityTextTarget.focusedElement(pid: pid) else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.15)
        guard let role = AccessibilityTextTarget.attribute(element, kAXRoleAttribute) as? String else { return nil }
        let editable = AccessibilityTextTarget.attribute(element, "AXEditable") as? Bool
        let enabled = AccessibilityTextTarget.attribute(element, kAXEnabledAttribute) as? Bool
        let subrole = AccessibilityTextTarget.attribute(element, kAXSubroleAttribute) as? String
        let protectedContent = AccessibilityTextTarget.attribute(element, "AXProtectedContent") as? Bool
        guard enabled != false,
              role != "AXSecureTextField",
              subrole != kAXSecureTextFieldSubrole,
              protectedContent != true,
              editable != false else { return nil }

        let selection = selectedRange(element)
        let hasTextAttributes = selection != nil
            || AccessibilityTextTarget.attribute(element, kAXInsertionPointLineNumberAttribute) != nil
            || isAttributeSettable(element, kAXValueAttribute)
        guard isEditableRole(role, editable: editable)
                || (!nonTextControlRoles.contains(role) && hasTextAttributes) else { return nil }
        guard selection?.length ?? 0 == 0 else { return nil }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.15)
        let window: AXUIElement?
        if let windowValue = AccessibilityTextTarget.attribute(appElement, kAXFocusedWindowAttribute),
           CFGetTypeID(windowValue) == AXUIElementGetTypeID() {
            window = (windowValue as! AXUIElement)
        } else {
            window = nil
        }

        let rawText = AccessibilityTextTarget.attribute(element, kAXValueAttribute) as? String
        let text = rawText.flatMap { $0.utf16.count <= 1_000_000 ? $0 : nil }
        return Self(pid: pid, element: element, window: window, text: text, selection: selection)
    }

    static func isEditableRole(_ role: String, editable: Bool?) -> Bool {
        if editable == false { return false }
        return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role) || editable == true
    }

    static func deletionCount(for suffix: String) -> Int {
        suffix.count
    }

    /// Synthesizes key-up events for any physically held modifiers so Shift/Option/Control/Command
    /// cannot corrupt synthetic Backspace or Cmd+V into unintended shortcuts (e.g. Cmd+Shift+V or Option+Delete).
    static func modifierReleaseSteps(for heldFlags: CGEventFlags) -> [SyntheticKeyStep] {
        var steps: [SyntheticKeyStep] = []
        if heldFlags.contains(.maskShift) {
            steps.append(.init(keyCode: CGKeyCode(kVK_Shift), keyDown: false, flags: [], delayAfterMillis: 0))
            steps.append(.init(keyCode: CGKeyCode(kVK_RightShift), keyDown: false, flags: [], delayAfterMillis: 0))
        }
        if heldFlags.contains(.maskAlternate) {
            steps.append(.init(keyCode: CGKeyCode(kVK_Option), keyDown: false, flags: [], delayAfterMillis: 0))
            steps.append(.init(keyCode: CGKeyCode(kVK_RightOption), keyDown: false, flags: [], delayAfterMillis: 0))
        }
        if heldFlags.contains(.maskControl) {
            steps.append(.init(keyCode: CGKeyCode(kVK_Control), keyDown: false, flags: [], delayAfterMillis: 0))
            steps.append(.init(keyCode: CGKeyCode(kVK_RightControl), keyDown: false, flags: [], delayAfterMillis: 0))
        }
        if heldFlags.contains(.maskCommand) {
            steps.append(.init(keyCode: CGKeyCode(kVK_Command), keyDown: false, flags: [], delayAfterMillis: 0))
            steps.append(.init(keyCode: CGKeyCode(kVK_RightCommand), keyDown: false, flags: [], delayAfterMillis: 0))
        }
        if let last = steps.popLast() {
            steps.append(.init(keyCode: last.keyCode, keyDown: last.keyDown, flags: last.flags, delayAfterMillis: 2))
        }
        return steps
    }

    /// Builds a paced, modifier-clean sequence: release held modifiers -> N Backspaces -> Cmd+V.
    static func buildPasteKeySequence(deleteCount: Int, heldModifiers: CGEventFlags) -> [SyntheticKeyStep] {
        var steps = modifierReleaseSteps(for: heldModifiers)
        if deleteCount > 0 {
            for index in 0..<deleteCount {
                let isLast = index == deleteCount - 1
                steps.append(.init(keyCode: CGKeyCode(kVK_Delete), keyDown: true, flags: [], delayAfterMillis: 0))
                steps.append(.init(keyCode: CGKeyCode(kVK_Delete), keyDown: false, flags: [], delayAfterMillis: isLast ? 15 : 2))
            }
        }
        steps.append(.init(keyCode: CGKeyCode(kVK_Command), keyDown: true, flags: .maskCommand, delayAfterMillis: 0))
        steps.append(.init(keyCode: CGKeyCode(kVK_ANSI_V), keyDown: true, flags: .maskCommand, delayAfterMillis: 0))
        steps.append(.init(keyCode: CGKeyCode(kVK_ANSI_V), keyDown: false, flags: .maskCommand, delayAfterMillis: 0))
        steps.append(.init(keyCode: CGKeyCode(kVK_Command), keyDown: false, flags: [], delayAfterMillis: 10))
        return steps
    }

    static func buildCursorLeftSequence(steps count: Int, heldModifiers: CGEventFlags) -> [SyntheticKeyStep] {
        guard count > 0 else { return [] }
        var steps = modifierReleaseSteps(for: heldModifiers)
        for _ in 0..<count {
            steps.append(.init(keyCode: CGKeyCode(kVK_LeftArrow), keyDown: true, flags: [], delayAfterMillis: 0))
            steps.append(.init(keyCode: CGKeyCode(kVK_LeftArrow), keyDown: false, flags: [], delayAfterMillis: 2))
        }
        return steps
    }

    static func materialize(_ steps: [SyntheticKeyStep]) throws -> [(event: CGEvent, delayAfterMillis: Int)] {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        return try steps.map { step in
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: step.keyCode, keyDown: step.keyDown) else {
                throw LibraryError.invalid("macOS could not prepare the paste command.")
            }
            event.flags = step.flags
            event.setIntegerValueField(.eventSourceUserData, value: Self.eventMarker)
            return (event, step.delayAfterMillis)
        }
    }

    func validate() throws {
        guard !Task.isCancelled, let current = Self.capture(pid: pid) else {
            throw LibraryError.invalid("The active editor, text or insertion point changed. Your abbreviation was kept.")
        }
        if let window, let currentWindow = current.window, !CFEqual(currentWindow, window) {
            throw LibraryError.invalid("The active editor, text or insertion point changed. Your abbreviation was kept.")
        }
        if let text {
            guard CFEqual(current.element, element), current.text == text, Self.sameRange(current.selection, selection) else {
                throw LibraryError.invalid("The active editor, text or insertion point changed. Your abbreviation was kept.")
            }
        }
    }

    func awaitKeyboardReturn() async throws {
        for _ in 0..<20 {
            if (try? validate()) != nil { return }
            guard !Task.isCancelled, !IsSecureEventInputEnabled(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        try validate()
    }

    func insertionBounds() -> NSRect {
        if let selection {
            let direct = AccessibilityTextTarget(pid: pid, element: element, text: text ?? "", selection: selection)
            if let bounds = try? direct.insertionBounds() { return bounds }
        }
        // An editor without caret geometry still gets the same compact, nonactivating form.
        return NSRect(origin: NSEvent.mouseLocation, size: NSSize(width: 1, height: 18))
    }

    func replace(_ match: ExpansionMatch, suffix: String, with result: RenderResult) async throws -> ExpansionInsertionResult {
        try validate()
        guard !suffix.isEmpty, suffix.count <= 256 else {
            throw LibraryError.invalid("The abbreviation could not be verified.")
        }
        if let text = matchingText, let selection {
            guard selection.location == NSMaxRange(match.range),
                  let range = Range(match.range, in: text),
                  String(text[range]) == suffix else {
                throw LibraryError.invalid("The abbreviation changed. No text was inserted.")
            }
        }

        // Prepare every synthetic event before touching the clipboard or target.
        let heldFlags = CGEventSource.flagsState(.hidSystemState)
        let steps = Self.buildPasteKeySequence(deleteCount: Self.deletionCount(for: suffix), heldModifiers: heldFlags)
        let preparedEvents = try Self.materialize(steps)

        let clipboard = try ExpansionClipboard()
        try clipboard.write(result.text + match.delimiter)

        var pastePosted = false
        defer {
            if !pastePosted { clipboard.restore() }
        }

        guard !Task.isCancelled, !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw LibraryError.invalid("The active editor changed. Your abbreviation was kept.")
        }

        pastePosted = true
        for (event, delay) in preparedEvents {
            event.post(tap: .cghidEventTap)
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(delay))
            }
        }

        // Readable targets acknowledge insertion; opaque editors get a decoupled restore window
        // so the user can immediately resume typing while slow Electron/browser apps finish pasting.
        let expected: String? = text.flatMap { value in
            guard selection?.location == NSMaxRange(match.range),
                  let range = Range(match.range, in: value),
                  String(value[range]) == suffix else { return nil }
            return (value as NSString).replacingCharacters(in: match.range, with: result.text + match.delimiter)
        }

        var confirmed = false
        if let expected {
            for _ in 0..<20 {
                if Task.isCancelled || !isTargetFocused() { break }
                try? await Task.sleep(for: .milliseconds(20))
                if AccessibilityTextTarget.attribute(element, kAXValueAttribute) as? String == expected {
                    confirmed = true
                    break
                }
            }
            if confirmed {
                clipboard.restore()
            } else {
                clipboard.scheduleRestore(after: .milliseconds(250))
            }
        } else {
            try? await Task.sleep(for: .milliseconds(25))
            clipboard.scheduleRestore(after: Self.opaqueClipboardRestoreDelay)
        }

        var cursorPlaced = result.cursorUTF16Offset == nil
        if confirmed, let cursor = result.cursorUTF16Offset, isTargetFocused(),
           AccessibilityTextTarget.attribute(element, kAXValueAttribute) as? String == expected {
            var position = CFRange(location: match.range.location + cursor, length: 0)
            if let value = AXValueCreate(.cfRange, &position) {
                cursorPlaced = AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
            }
            if !cursorPlaced, let current = Self.selectedRange(element), current.length == 0,
               current.location == match.range.location + result.text.utf16.count + match.delimiter.utf16.count,
               let count = Self.cursorSteps(text: result.text, offset: cursor, delimiter: match.delimiter) {
                let moveSteps = Self.buildCursorLeftSequence(steps: count, heldModifiers: CGEventSource.flagsState(.hidSystemState))
                if let preparedMoves = try? Self.materialize(moveSteps) {
                    for (event, delay) in preparedMoves {
                        event.post(tap: .cghidEventTap)
                        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                    }
                    cursorPlaced = true
                }
            }
        }
        return .init(confirmed: confirmed, cursorPlaced: cursorPlaced)
    }

    private func isTargetFocused() -> Bool {
        !IsSecureEventInputEnabled() && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            && AccessibilityTextTarget.focusedElement(pid: pid).map { CFEqual($0, element) } == true
    }

    static func cursorSteps(text: String, offset: Int, delimiter: String) -> Int? {
        guard offset >= 0, offset <= text.utf16.count else { return nil }
        let index = String.Index(utf16Offset: offset, in: text)
        guard index == text.endIndex || text.indices.contains(index) else { return nil }
        return text[index...].count + delimiter.count
    }

    private static func selectedRange(_ element: AXUIElement) -> CFRange? {
        guard let value = AccessibilityTextTarget.attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        return AXValueGetValue(value as! AXValue, .cfRange, &range) && range.location >= 0 && range.length >= 0 ? range : nil
    }

    private static func isAttributeSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var value: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, name as CFString, &value) == .success && value.boolValue
    }

    private static func sameRange(_ lhs: CFRange?, _ rhs: CFRange?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): lhs.location == rhs.location && lhs.length == rhs.length
        default: false
        }
    }
}

@MainActor enum ExpansionDestination {
    case direct(AccessibilityTextTarget), paste(PasteExpansionTarget)
    var text: String? { switch self { case .direct(let target): target.text; case .paste(let target): target.matchingText } }
    var caret: Int? { switch self { case .direct(let target): target.selection.location; case .paste(let target): target.selection?.location } }
    var element: AXUIElement { switch self { case .direct(let target): target.element; case .paste(let target): target.element } }
    func insertionBounds() throws -> NSRect { switch self { case .direct(let target): try target.insertionBounds(); case .paste(let target): target.insertionBounds() } }
    func awaitKeyboardReturn() async throws { switch self { case .direct(let target): try await target.awaitKeyboardReturn(); case .paste(let target): try await target.awaitKeyboardReturn() } }
    func replace(_ match: ExpansionMatch, suffix: String, with result: RenderResult) async throws -> ExpansionInsertionResult {
        switch self {
        case .direct(let target): try target.replace(match, with: result); return .init(confirmed: true, cursorPlaced: true)
        case .paste(let target): return try await target.replace(match, suffix: suffix, with: result)
        }
    }
}

struct ExpansionInsertionResult {
    let confirmed: Bool
    let cursorPlaced: Bool
}
