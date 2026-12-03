import Carbon
import Foundation

/// Only a bounded, in-memory suffix. Never stored, logged or used across focus changes.
struct ExpansionTypingBuffer: Equatable, Sendable {
    private(set) var text = ""
    private var hasBeginning = false
    mutating func reset(atBeginning: Bool = false) {
        text = ""; hasBeginning = atBeginning
    }
    mutating func append(_ committed: String) {
        guard !committed.isEmpty else { return }
        text += committed
        if text.count > 256 { text = String(text.suffix(256)); hasBeginning = false }
    }
    mutating func backspace() {
        if !text.isEmpty { text.removeLast() }
        else { hasBeginning = false }
    }
    func match(library: Library, policy: ExpansionPolicy) -> ExpansionMatch? {
        guard let match = AbbreviationMatcher.match(text: text, caret: text.utf16.count, library: library, policy: policy),
              !policy.requiresWordBoundary || match.range.location > 0 || hasBeginning else { return nil }
        return match
    }
}

/// Pure, deterministic state machine for keystroke buffering, boundary resets, and trigger matching.
/// Operates entirely in memory with zero I/O or cross-process IPC.
struct ExpansionTypingEngine: Sendable {
    struct KeyDown: Equatable, Sendable {
        let keyCode: Int64
        let characters: String
        let hasShortcutModifier: Bool
        let isAutorepeat: Bool
        let isDirectLayout: Bool
        let timestampNanos: UInt64
        let pid: pid_t
        let bundleID: String
        let isSelfEvent: Bool
        let isSecureInput: Bool
    }

    enum InputEvent: Equatable, Sendable {
        case keyDown(KeyDown)
        case flagsChanged(hasShortcutModifier: Bool, isSelfEvent: Bool)
        case pointerOrScroll(isSelfEvent: Bool)
        case appActivated(pid: pid_t?)
        case contextReset(atBeginning: Bool)
    }

    enum Decision: Equatable, Sendable {
        case ignore
        case suspendedSecureInput
        case reset
        case buffered
        case candidate(ExpansionMatch, matchedText: String, pid: pid_t, bundleID: String)
        case triggerCheckNeeded(pid: pid_t, bundleID: String)
    }

    static let nonTextKeys: Set<Int64> = Set([
        kVK_Delete, kVK_ForwardDelete, kVK_Escape, kVK_Help,
        kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
        kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ANSI_KeypadClear,
        kVK_JIS_Kana, kVK_JIS_Eisu,
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8,
        kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
        kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ].map(Int64.init))

    static func isCompositionCommit(_ key: Int64) -> Bool {
        key == kVK_Return || key == kVK_ANSI_KeypadEnter
    }

    static func isTextTrigger(key: Int64, characters: String, policy: ExpansionPolicy) -> Bool {
        guard !nonTextKeys.contains(key) else { return false }
        // Text targets remain authoritative; hardware CGEvents need not carry Unicode text.
        if policy.trigger == .immediately { return true }
        return characters.contains(where: { policy.delimiters.contains($0) }) ||
            (isCompositionCommit(key) && policy.delimiters.contains("\n")) ||
            (key == kVK_Tab && policy.delimiters.contains("\t")) ||
            (key == kVK_Space && policy.delimiters.contains(" "))
    }

    private(set) var buffer = ExpansionTypingBuffer()
    private(set) var activePID: pid_t?
    private(set) var lastEventNanoseconds: UInt64?
    var inactivityTimeoutNanoseconds: UInt64 = 5_000_000_000

    mutating func reset(atBeginning: Bool = false) {
        buffer.reset(atBeginning: atBeginning)
        activePID = nil
        lastEventNanoseconds = nil
    }

    mutating func process(
        _ event: InputEvent,
        library: Library,
        policy: ExpansionPolicy,
        selfBundleID: String?
    ) -> Decision {
        switch event {
        case let .flagsChanged(hasShortcutModifier, isSelfEvent):
            guard !isSelfEvent else { return .ignore }
            // Shift, Option, and Caps Lock are normal typing modifiers (uppercase, symbols, dead keys).
            // Only Command or Control indicates a shortcut that may move the caret or mutate text.
            guard hasShortcutModifier else { return .ignore }
            reset(atBeginning: false)
            return .reset

        case let .pointerOrScroll(isSelfEvent):
            guard !isSelfEvent else { return .ignore }
            // Clicking into a field starts a fresh typing boundary for opaque editors;
            // readable AX editors still verify the actual preceding character.
            reset(atBeginning: true)
            return .reset

        case let .appActivated(pid):
            buffer.reset(atBeginning: true)
            activePID = pid
            lastEventNanoseconds = nil
            return .reset

        case let .contextReset(atBeginning):
            reset(atBeginning: atBeginning)
            return .reset

        case let .keyDown(key):
            guard !key.isSelfEvent else { return .ignore }
            if key.isSecureInput {
                reset(atBeginning: false)
                return .suspendedSecureInput
            }
            guard !key.hasShortcutModifier,
                  !key.isAutorepeat,
                  key.bundleID != selfBundleID,
                  policy.allows(key.bundleID) else {
                reset(atBeginning: false)
                return .reset
            }
            // IME candidate keystrokes are not committed text. Inspect only after Return commits.
            guard key.isDirectLayout || Self.isCompositionCommit(key.keyCode) else {
                reset(atBeginning: false)
                return .reset
            }

            if activePID != key.pid {
                buffer.reset(atBeginning: true)
            } else if let last = lastEventNanoseconds,
                      key.timestampNanos >= last,
                      key.timestampNanos - last > inactivityTimeoutNanoseconds {
                buffer.reset(atBeginning: false)
            }
            activePID = key.pid
            lastEventNanoseconds = key.timestampNanos

            if key.keyCode == Int64(kVK_Delete) {
                buffer.backspace()
                return .buffered
            }
            guard !Self.nonTextKeys.contains(key.keyCode) else {
                buffer.reset(atBeginning: false)
                return .reset
            }

            if key.characters.isEmpty {
                buffer.reset(atBeginning: false)
                if Self.isTextTrigger(key: key.keyCode, characters: "", policy: policy) {
                    return .triggerCheckNeeded(pid: key.pid, bundleID: key.bundleID)
                }
                return .buffered
            }

            buffer.append(key.characters)

            guard Self.isTextTrigger(key: key.keyCode, characters: key.characters, policy: policy) else {
                return .buffered
            }

            if let match = buffer.match(library: library, policy: policy),
               let range = Range(match.range, in: buffer.text) {
                let matchedText = String(buffer.text[range])
                return .candidate(match, matchedText: matchedText, pid: key.pid, bundleID: key.bundleID)
            }

            // If the buffer did not match (e.g. user clicked right after partial text in a readable AX editor),
            // only schedule an AX check when the typed character could plausibly complete a snippet or delimiter.
            if Self.couldCompleteAnySnippet(characters: key.characters, library: library, policy: policy) {
                return .triggerCheckNeeded(pid: key.pid, bundleID: key.bundleID)
            }
            return .buffered
        }
    }

    private static func couldCompleteAnySnippet(characters: String, library: Library, policy: ExpansionPolicy) -> Bool {
        guard let last = characters.last else { return true }
        if policy.delimiters.contains(last) { return !library.snippets.isEmpty }
        guard policy.trigger == .immediately else { return false }
        let lastString = String(last)
        return library.snippets.contains { snippet in
            guard let end = snippet.abbreviation.last else { return false }
            if policy.caseSensitive { return end == last }
            return String(end).compare(lastString, options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
        }
    }
}

/// Privacy-safe operational counters for expansion reliability diagnostics.
/// Never stores keystrokes, typed characters, snippet content, or application text.
struct ExpansionDiagnostics: Equatable, Sendable {
    var tapDisabledByTimeoutCount = 0
    var tapDisabledByUserInputCount = 0
    var tapReenabledCount = 0
    var tapRecreatedCount = 0
    var wakeRecoveryCount = 0
    var expansionsConfirmedCount = 0
    var expansionsUnconfirmedCount = 0
    var expansionsFailedCount = 0
    var lastEventCategory: String?
}

enum ExpansionInsertionMethod: String, CaseIterable, Identifiable {
    case directText, nativePaste
    var id: Self { self }
    var title: String { self == .nativePaste ? "Native Paste (Recommended)" : "Direct Accessibility" }
    var explanation: String {
        self == .nativePaste
            ? "Works with more editors. Temporarily uses your clipboard and restores its contents unless you copy something newer. Clipboard contents stay on this Mac."
            : "Does not use the clipboard. Requires the editor to expose writable text and selection through Accessibility."
    }
}
