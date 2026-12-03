import AppKit
import Carbon
import Foundation
import Testing
@testable import Quill

struct ExpansionStateMachineTests {
    private let selfBundle = "com.dbuskariol.quill"
    private let allowedBundle = "com.tinyspeck.slackmacgap"
    private let excludedBundle = "com.apple.Terminal"

    private func makePolicy(
        trigger: ExpansionPolicy.Trigger = .immediately,
        caseSensitive: Bool = true,
        requiresWordBoundary: Bool = true
    ) -> ExpansionPolicy {
        var policy = ExpansionPolicy()
        policy.applicationScope = .all
        policy.trigger = trigger
        policy.caseSensitive = caseSensitive
        policy.requiresWordBoundary = requiresWordBoundary
        return policy
    }

    private func makeLibrary(_ pairs: [(String, String)]) -> Library {
        let group = SnippetGroup(name: "Test")
        let snippets = pairs.map { abbr, body in
            Snippet(groupID: group.id, title: abbr, abbreviation: abbr, body: body)
        }
        return Library(groups: [group], snippets: snippets)
    }

    private func keyEvent(
        keyCode: Int64 = 0,
        characters: String,
        hasShortcutModifier: Bool = false,
        isAutorepeat: Bool = false,
        isDirectLayout: Bool = true,
        timestampNanos: UInt64 = 1_000_000_000,
        pid: pid_t = 42,
        bundleID: String? = nil,
        isSelfEvent: Bool = false,
        isSecureInput: Bool = false
    ) -> ExpansionTypingEngine.InputEvent {
        .keyDown(.init(
            keyCode: keyCode,
            characters: characters,
            hasShortcutModifier: hasShortcutModifier,
            isAutorepeat: isAutorepeat,
            isDirectLayout: isDirectLayout,
            timestampNanos: timestampNanos,
            pid: pid,
            bundleID: bundleID ?? allowedBundle,
            isSelfEvent: isSelfEvent,
            isSecureInput: isSecureInput
        ))
    }

    @Test func typingAndBackspaceCorrectionMatchesReliably() throws {
        var engine = ExpansionTypingEngine()
        let library = makeLibrary([(";sig", "Best regards,")])
        let policy = makePolicy(trigger: .immediately)

        #expect(engine.process(keyEvent(characters: ";", timestampNanos: 100), library: library, policy: policy, selfBundleID: selfBundle) == .buffered)
        #expect(engine.process(keyEvent(characters: "s", timestampNanos: 200), library: library, policy: policy, selfBundleID: selfBundle) == .buffered)
        #expect(engine.process(keyEvent(characters: "o", timestampNanos: 300), library: library, policy: policy, selfBundleID: selfBundle) == .buffered)
        // Fix typo with Backspace
        #expect(engine.process(keyEvent(keyCode: Int64(kVK_Delete), characters: "", timestampNanos: 400), library: library, policy: policy, selfBundleID: selfBundle) == .buffered)
        #expect(engine.process(keyEvent(characters: "i", timestampNanos: 500), library: library, policy: policy, selfBundleID: selfBundle) == .buffered)
        let decision = engine.process(keyEvent(characters: "g", timestampNanos: 600), library: library, policy: policy, selfBundleID: selfBundle)
        guard case let .candidate(match, matchedText, pid, bundleID) = decision else {
            Issue.record("Expected candidate match, got \(decision)")
            return
        }
        #expect(matchedText == ";sig")
        #expect(match.delimiter.isEmpty)
        #expect(pid == 42)
        #expect(bundleID == allowedBundle)
    }

    @Test func selfEventsAreSuppressedWithoutCorruptingBuffer() {
        var engine = ExpansionTypingEngine()
        let library = makeLibrary([(";ty", "Thank you!")])
        let policy = makePolicy(trigger: .immediately)

        _ = engine.process(keyEvent(characters: ";", timestampNanos: 100), library: library, policy: policy, selfBundleID: selfBundle)
        _ = engine.process(keyEvent(characters: "t", timestampNanos: 200), library: library, policy: policy, selfBundleID: selfBundle)

        // Synthetic self-events (e.g. Backspace, Cmd+V, flagsChanged, mouse) must be completely ignored.
        #expect(engine.process(keyEvent(keyCode: Int64(kVK_Delete), characters: "", timestampNanos: 250, isSelfEvent: true), library: library, policy: policy, selfBundleID: selfBundle) == .ignore)
        #expect(engine.process(.flagsChanged(hasShortcutModifier: true, isSelfEvent: true), library: library, policy: policy, selfBundleID: selfBundle) == .ignore)
        #expect(engine.process(.pointerOrScroll(isSelfEvent: true), library: library, policy: policy, selfBundleID: selfBundle) == .ignore)
        #expect(engine.buffer.text == ";t")

        // Completing the abbreviation still matches cleanly.
        let decision = engine.process(keyEvent(characters: "y", timestampNanos: 300), library: library, policy: policy, selfBundleID: selfBundle)
        if case let .candidate(_, matchedText, _, _) = decision {
            #expect(matchedText == ";ty")
        } else {
            Issue.record("Expected candidate match after ignored self-events, got \(decision)")
        }
    }

    @Test func shiftAndOptionModifiersDoNotResetBufferWhileCommandDoes() {
        var engine = ExpansionTypingEngine()
        let library = makeLibrary([(";café", "Coffee")])
        let policy = makePolicy(trigger: .immediately)

        _ = engine.process(keyEvent(characters: ";", timestampNanos: 100), library: library, policy: policy, selfBundleID: selfBundle)
        _ = engine.process(keyEvent(characters: "c", timestampNanos: 200), library: library, policy: policy, selfBundleID: selfBundle)
        // Shift / Option flagsChanged (hasShortcutModifier == false) must NOT clear buffer.
        #expect(engine.process(.flagsChanged(hasShortcutModifier: false, isSelfEvent: false), library: library, policy: policy, selfBundleID: selfBundle) == .ignore)
        _ = engine.process(keyEvent(characters: "a", timestampNanos: 300), library: library, policy: policy, selfBundleID: selfBundle)
        _ = engine.process(keyEvent(characters: "f", timestampNanos: 400), library: library, policy: policy, selfBundleID: selfBundle)
        let decision = engine.process(keyEvent(characters: "é", timestampNanos: 500), library: library, policy: policy, selfBundleID: selfBundle)
        if case let .candidate(_, matchedText, _, _) = decision {
            #expect(matchedText == ";café")
        } else {
            Issue.record("Expected ;café to match across Option/Shift modifier transitions, got \(decision)")
        }

        // Command/Control modifier MUST reset the buffer.
        #expect(engine.process(.flagsChanged(hasShortcutModifier: true, isSelfEvent: false), library: library, policy: policy, selfBundleID: selfBundle) == .reset)
        #expect(engine.buffer.text.isEmpty)
    }

    @Test func arrowKeysMouseClicksAppSwitchAndInactivityTimeoutResetBuffer() {
        var engine = ExpansionTypingEngine()
        engine.inactivityTimeoutNanoseconds = 5_000_000_000
        let library = makeLibrary([(";sig", "Signature")])
        let policy = makePolicy(trigger: .immediately)

        // Arrow key resets buffer
        _ = engine.process(keyEvent(characters: ";si", timestampNanos: 1_000), library: library, policy: policy, selfBundleID: selfBundle)
        #expect(engine.process(keyEvent(keyCode: Int64(kVK_LeftArrow), characters: "", timestampNanos: 2_000), library: library, policy: policy, selfBundleID: selfBundle) == .reset)
        #expect(engine.buffer.text.isEmpty)

        // Mouse click resets buffer to fresh beginning so opaque editors can immediately expand
        _ = engine.process(.pointerOrScroll(isSelfEvent: false), library: library, policy: policy, selfBundleID: selfBundle)
        let afterClick = engine.process(keyEvent(characters: ";sig", timestampNanos: 3_000), library: library, policy: policy, selfBundleID: selfBundle)
        if case let .candidate(_, matchedText, _, _) = afterClick {
            #expect(matchedText == ";sig")
        } else {
            Issue.record("Expected immediate match after clicking into a fresh field, got \(afterClick)")
        }

        // App activation resets buffer
        _ = engine.process(.appActivated(pid: 99), library: library, policy: policy, selfBundleID: selfBundle)
        #expect(engine.buffer.text.isEmpty)
        #expect(engine.activePID == 99)

        // Inactivity timeout (> 5s) resets buffer without beginning guarantee
        _ = engine.process(keyEvent(characters: ";si", timestampNanos: 1_000_000_000, pid: 99), library: library, policy: policy, selfBundleID: selfBundle)
        let afterTimeout = engine.process(keyEvent(characters: "g", timestampNanos: 7_000_000_000, pid: 99), library: library, policy: policy, selfBundleID: selfBundle)
        #expect(engine.buffer.text == "g")
        if case .candidate = afterTimeout {
            Issue.record("Should not match after inactivity timeout cleared prefix")
        }
    }

    @Test func secureInputExcludedAppsAndSelfAppNeverBufferOrExpand() {
        var engine = ExpansionTypingEngine()
        let library = makeLibrary([(";sig", "Signature")])
        let policy = makePolicy(trigger: .immediately)

        #expect(engine.process(keyEvent(characters: ";sig", isSecureInput: true), library: library, policy: policy, selfBundleID: selfBundle) == .suspendedSecureInput)
        #expect(engine.buffer.text.isEmpty)

        #expect(engine.process(keyEvent(characters: ";sig", bundleID: excludedBundle), library: library, policy: policy, selfBundleID: selfBundle) == .reset)
        #expect(engine.process(keyEvent(characters: ";sig", bundleID: selfBundle), library: library, policy: policy, selfBundleID: selfBundle) == .reset)
    }

    @Test func overlappingAbbreviationsPreferLongestMatchAndRejectTrueTies() throws {
        let library = makeLibrary([("sig", "Short"), (";sig", "Prefixed")])
        let policy = makePolicy(trigger: .immediately)
        let match = try #require(AbbreviationMatcher.match(text: ";sig", caret: 4, library: library, policy: policy))
        let matchedSnippet = try #require(library.snippets.first { $0.id == match.snippetID })
        #expect(matchedSnippet.abbreviation == ";sig")
        #expect(match.range == NSRange(location: 0, length: 4))

        // True same-length case-insensitive tie is still rejected deterministically.
        let tieLibrary = makeLibrary([("sig", "Lower"), ("SIG", "Upper")])
        let ciPolicy = makePolicy(trigger: .delimiter, caseSensitive: false)
        #expect(AbbreviationMatcher.match(text: "sig ", caret: 4, library: tieLibrary, policy: ciPolicy) == nil)
    }

    @Test func delimiterTriggerPreservesDelimiterAndIgnoresNonDelimiterCharacters() {
        var engine = ExpansionTypingEngine()
        let library = makeLibrary([(";hi", "Hello")])
        let policy = makePolicy(trigger: .delimiter)

        for ch in [";", "h", "i"] {
            #expect(engine.process(keyEvent(characters: ch, timestampNanos: 100), library: library, policy: policy, selfBundleID: selfBundle) == .buffered)
        }
        let decision = engine.process(keyEvent(keyCode: Int64(kVK_Space), characters: " ", timestampNanos: 200), library: library, policy: policy, selfBundleID: selfBundle)
        if case let .candidate(match, matchedText, _, _) = decision {
            #expect(match.delimiter == " ")
            #expect(matchedText == ";hi ")
        } else {
            Issue.record("Expected delimiter-triggered candidate, got \(decision)")
        }
    }

    @Test func unicodeAndEmojiBackspacingTracksGraphemeClustersAccurately() {
        var engine = ExpansionTypingEngine()
        let library = makeLibrary([(";👋", "Hello!")])
        let policy = makePolicy(trigger: .immediately)

        _ = engine.process(keyEvent(characters: ";", timestampNanos: 100), library: library, policy: policy, selfBundleID: selfBundle)
        _ = engine.process(keyEvent(characters: "👨‍👩‍👧‍👦", timestampNanos: 200), library: library, policy: policy, selfBundleID: selfBundle)
        _ = engine.process(keyEvent(keyCode: Int64(kVK_Delete), characters: "", timestampNanos: 300), library: library, policy: policy, selfBundleID: selfBundle)
        let decision = engine.process(keyEvent(characters: "👋", timestampNanos: 400), library: library, policy: policy, selfBundleID: selfBundle)
        if case let .candidate(_, matchedText, _, _) = decision {
            #expect(matchedText == ";👋")
        } else {
            Issue.record("Expected emoji abbreviation match after ZWJ backspace, got \(decision)")
        }
    }
}

struct TapRecoveryTests {
    @Test func tapDisabledRecoveryHandlesReenableRecreateRevocationAndFailure() {
        // Re-enable succeeds immediately
        var recreateCalled = false
        let reenabled = ExpansionController.evaluateTapRecovery(
            permissionsGranted: true,
            reenable: { true },
            recreate: { recreateCalled = true; return true }
        )
        #expect(reenabled == .reenabled)
        #expect(!recreateCalled)

        // Re-enable fails (e.g. invalidated after wake), recreate succeeds
        let recreated = ExpansionController.evaluateTapRecovery(
            permissionsGranted: true,
            reenable: { false },
            recreate: { true }
        )
        #expect(recreated == .recreated)

        // Permissions revoked -> pauses immediately without trying to re-enable or recreate
        var attempted = false
        let revoked = ExpansionController.evaluateTapRecovery(
            permissionsGranted: false,
            reenable: { attempted = true; return true },
            recreate: { attempted = true; return true }
        )
        #expect(revoked == .pausedPermissionRevoked)
        #expect(!attempted)

        // Both re-enable and recreate fail -> fails cleanly
        let failed = ExpansionController.evaluateTapRecovery(
            permissionsGranted: true,
            reenable: { false },
            recreate: { false }
        )
        #expect(failed == .failed)
    }
}

@MainActor struct PasteSynthesisAndClipboardReliabilityTests {
    @Test func deletionCountUsesExtendedGraphemeClusters() {
        #expect(PasteExpansionTarget.deletionCount(for: ";sig") == 4)
        #expect(PasteExpansionTarget.deletionCount(for: ";café ") == 6)
        #expect(PasteExpansionTarget.deletionCount(for: ";👋👨‍👩‍👧‍👦 ") == 4)
    }

    @Test func pasteSequenceReleasesHeldModifiersAndSynthesizesCleanBackspacesAndCmdV() throws {
        // User is still physically holding Shift and Option right after typing a symbol abbreviation
        let steps = PasteExpansionTarget.buildPasteKeySequence(
            deleteCount: 3,
            heldModifiers: [.maskShift, .maskAlternate]
        )

        // First 4 steps release Shift (L/R) and Option (L/R) with empty flags
        let releases = Array(steps.prefix(4))
        #expect(releases.allSatisfy { !$0.keyDown && $0.flags.isEmpty })
        #expect(releases.map(\.keyCode) == [
            CGKeyCode(kVK_Shift), CGKeyCode(kVK_RightShift),
            CGKeyCode(kVK_Option), CGKeyCode(kVK_RightOption)
        ])

        // Next 6 steps are 3 Backspace down/up pairs with empty flags and pacing
        let deletes = Array(steps[4..<10])
        #expect(deletes.allSatisfy { $0.keyCode == CGKeyCode(kVK_Delete) && $0.flags.isEmpty })
        #expect(deletes.map(\.keyDown) == [true, false, true, false, true, false])
        #expect(deletes.last?.delayAfterMillis == 15)

        // Final 4 steps are explicit Cmd down -> V down -> V up -> Cmd up with clean .maskCommand
        let paste = Array(steps[10...])
        #expect(paste.count == 4)
        #expect(paste[0].keyCode == CGKeyCode(kVK_Command) && paste[0].keyDown && paste[0].flags == .maskCommand)
        #expect(paste[1].keyCode == CGKeyCode(kVK_ANSI_V) && paste[1].keyDown && paste[1].flags == .maskCommand)
        #expect(paste[2].keyCode == CGKeyCode(kVK_ANSI_V) && !paste[2].keyDown && paste[2].flags == .maskCommand)
        #expect(paste[3].keyCode == CGKeyCode(kVK_Command) && !paste[3].keyDown && paste[3].flags.isEmpty)

        // Materialized CGEvents all carry Quill's self-event suppression marker
        let materialized = try PasteExpansionTarget.materialize(steps)
        #expect(materialized.count == steps.count)
        for (event, _) in materialized {
            #expect(event.getIntegerValueField(.eventSourceUserData) == PasteExpansionTarget.eventMarker)
        }
    }

    @Test func cursorLeftSequenceReleasesHeldModifiersAndUsesEmptyFlags() {
        let steps = PasteExpansionTarget.buildCursorLeftSequence(steps: 2, heldModifiers: [.maskShift])
        #expect(steps.count == 6)
        #expect(steps[0].keyCode == CGKeyCode(kVK_Shift) && !steps[0].keyDown)
        #expect(steps[1].keyCode == CGKeyCode(kVK_RightShift) && !steps[1].keyDown)
        let arrows = Array(steps.dropFirst(2))
        #expect(arrows.allSatisfy { $0.keyCode == CGKeyCode(kVK_LeftArrow) && $0.flags.isEmpty })
    }

    @Test func clipboardMarksTransientWriteAndRespectsDelayedRestoreChangeCountGuard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("User Original", forType: .string)

        let tx1 = try ExpansionClipboard(board: board)
        try tx1.write("Expanded Snippet")
        #expect(board.string(forType: .string) == "Expanded Snippet")
        #expect(board.types?.contains(ExpansionClipboard.transientType) == true)
        #expect(board.types?.contains(ExpansionClipboard.autoGeneratedType) == true)

        tx1.scheduleRestore(after: .milliseconds(30))
        try await Task.sleep(for: .milliseconds(80))
        #expect(board.string(forType: .string) == "User Original")

        // If user copies something new during the delayed restore window, newer copy MUST win.
        let tx2 = try ExpansionClipboard(board: board)
        try tx2.write("Second Expansion")
        tx2.scheduleRestore(after: .milliseconds(40))
        board.clearContents()
        board.setString("User Newer Copy", forType: .string)
        try await Task.sleep(for: .milliseconds(90))
        #expect(board.string(forType: .string) == "User Newer Copy")
    }

    @Test func macroPlaceholderCursorAndZendeskExpansionIsDeterministic() throws {
        let group = SnippetGroup(name: "Support")
        let macro = CustomMacro(name: "SignOff", body: "Thanks,\nSupport Team")
        let snippet = Snippet(
            groupID: group.id,
            title: "Reply",
            abbreviation: ";rep",
            body: "Hi {{ticket.requester.first_name}}, follow up on {{date:yyyy-MM-dd|3}}: {{cursor}}\n\n{{macro:SignOff}}"
        )
        let library = Library(groups: [group], snippets: [snippet], macros: [macro])
        var components = DateComponents()
        components.year = 2026; components.month = 12; components.day = 3
        let utc = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = utc
        let date = try #require(calendar.date(from: components))

        let result = try TemplateRenderer.render(snippet, library: library, context: .init(date: date, timeZone: utc))
        #expect(result.text == "Hi {{ticket.requester.first_name}}, follow up on 2026-12-06: \n\nThanks,\nSupport Team")
        #expect(result.zendeskPlaceholders == ["ticket.requester.first_name"])
        #expect(result.cursorUTF16Offset == "Hi {{ticket.requester.first_name}}, follow up on 2026-12-06: ".utf16.count)
    }
}
