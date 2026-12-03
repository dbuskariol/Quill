import AppKit
import ApplicationServices
import Carbon
import Combine
import Observation
import OSLog

@MainActor @Observable final class ExpansionController {
    enum TapRecoveryOutcome: Equatable, Sendable {
        case reenabled
        case recreated
        case pausedPermissionRevoked
        case failed
    }

    private static let logger = Logger(subsystem: "com.dbuskariol.quill", category: "expansion")

    var policy: ExpansionPolicy {
        didSet {
            resetTyping()
            persistPolicy()
            pending?.cancel(); pending = nil
            prompt.cancel(); awaitingFields = false; formTransaction = nil
            if isEnabled && !policy.hasApplicationScope {
                pause()
                status = "Paused. Choose an application or select All Applications."
            }
        }
    }
    var duration: ExpansionDuration {
        didSet {
            defaults.set(duration.rawValue, forKey: "expansionDuration")
            if isEnabled { configureDuration() }
        }
    }
    var insertionMethod: ExpansionInsertionMethod {
        didSet {
            defaults.set(insertionMethod.rawValue, forKey: "expansionInsertionMethod")
            pending?.cancel(); pending = nil
            prompt.cancel(); awaitingFields = false; formTransaction = nil
            resetTyping()
        }
    }

    private(set) var endsAt: Date?
    private(set) var isEnabled = false
    private(set) var accessibilityGranted = false
    private(set) var inputGranted = false
    private(set) var status = "Paused. Set up permissions and choose where expansion runs."
    private(set) var diagnostics = ExpansionDiagnostics()

    private let store: LibraryStore
    private let defaults: UserDefaults
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var expiration: Task<Void, Never>?
    private var permissionRefreshTask: Task<Void, Never>?
    private let prompt = ExpansionPrompt()
    private var awaitingFields = false
    private var formTransaction: UUID?
    private var pending: Task<Void, Never>?
    private var engine = ExpansionTypingEngine()
    private var inserting = false
    private var frontmostPID: pid_t?
    private var frontmostBundleID: String?
    private var frontmostAppName: String?
    private var observers = Set<AnyCancellable>()

    private func resetTyping(atBeginning: Bool = false) {
        engine.reset(atBeginning: atBeginning)
    }

    init(store: LibraryStore, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        insertionMethod = defaults.string(forKey: "expansionInsertionMethod")
            .flatMap(ExpansionInsertionMethod.init(rawValue:)) ?? .directText
        policy = defaults.data(forKey: "expansionPolicy")
            .flatMap { try? JSONDecoder().decode(ExpansionPolicy.self, from: $0) } ?? ExpansionPolicy()
        duration = defaults.string(forKey: "expansionDuration")
            .flatMap(ExpansionDuration.init(rawValue:)) ?? .untilQuit

        updateFrontmostApplication(NSWorkspace.shared.frontmostApplication)
        installSystemObservers()
        refreshPermissions()

        // Resuming is opt-in: a successful explicit Enable with Across Launches arms this.
        if duration == .always && defaults.bool(forKey: "expansionAcrossLaunches") { enable() }
    }

    private func installSystemObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter

        workspaceCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let app = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
                        ?? NSWorkspace.shared.frontmostApplication
                    self.updateFrontmostApplication(app)
                    _ = self.engine.process(
                        .appActivated(pid: app?.processIdentifier),
                        library: self.store.library,
                        policy: self.policy,
                        selfBundleID: Bundle.main.bundleIdentifier
                    )
                    if !self.inserting {
                        self.pending?.cancel()
                        self.pending = nil
                    }
                }
            }
            .store(in: &observers)

        let wakeNotifications: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ]
        for name in wakeNotifications {
            workspaceCenter.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.handleSystemWakeOrSessionResume()
                    }
                }
                .store(in: &observers)
        }

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.refreshPermissions()
                    if self.isEnabled { self.ensureTapHealthy(reason: "app_activated") }
                }
            }
            .store(in: &observers)

        DistributedNotificationCenter.default()
            .publisher(for: Notification.Name("com.apple.accessibility.api"))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.permissionRefreshTask?.cancel()
                    self.permissionRefreshTask = Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                        guard let self, !Task.isCancelled else { return }
                        self.refreshPermissions()
                        if self.isEnabled { self.ensureTapHealthy(reason: "accessibility_changed") }
                    }
                }
            }
            .store(in: &observers)
    }

    private func updateFrontmostApplication(_ app: NSRunningApplication?) {
        frontmostPID = app?.processIdentifier
        frontmostBundleID = app?.bundleIdentifier
        frontmostAppName = app?.localizedName
    }

    private func handleSystemWakeOrSessionResume() {
        resetTyping(atBeginning: true)
        pending?.cancel(); pending = nil
        updateFrontmostApplication(NSWorkspace.shared.frontmostApplication)
        refreshPermissions()
        guard isEnabled else { return }
        diagnostics.wakeRecoveryCount += 1
        ensureTapHealthy(reason: "wake")
    }

    func refreshPermissions() {
        accessibilityGranted = AXIsProcessTrusted()
        inputGranted = CGPreflightListenEventAccess()
        if isEnabled && (!accessibilityGranted || !inputGranted) {
            pause()
            status = "Permission was revoked. Expansion is paused."
            diagnostics.lastEventCategory = "permission_revoked"
            Self.logger.notice("Expansion paused: permission revoked")
        } else if !isEnabled && accessibilityGranted && inputGranted
                    && duration == .always && defaults.bool(forKey: "expansionAcrossLaunches")
                    && policy.hasApplicationScope {
            // User previously armed Across Launches and permissions just became available.
            enable()
        }
    }

    // These are called only by separate user-initiated setup buttons, never during launch or enablement.
    func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        openPermissionSettings("Privacy_Accessibility")
        refreshPermissions()
        if !accessibilityGranted {
            status = "Allow Quill in the Accessibility settings, then return here to enable expansion."
        }
    }

    func requestInputMonitoring() {
        _ = CGRequestListenEventAccess()
        openPermissionSettings("Privacy_ListenEvent")
        refreshPermissions()
        if !inputGranted {
            status = "Allow Quill in Input Monitoring. If Quill is missing, click + and choose Quill in Applications. Quit and reopen Quill if macOS asks."
        }
    }

    private func openPermissionSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    func enable() {
        refreshPermissions()
        guard accessibilityGranted, inputGranted else {
            status = "Grant both permissions through Setup, then refresh. No monitoring started."
            return
        }
        guard policy.hasApplicationScope else {
            status = "Choose an application or select All Applications first."
            return
        }
        if let tap, CGEvent.tapIsEnabled(tap: tap) {
            configureDuration()
            return
        }
        teardownEventTap()
        guard installEventTap() else {
            status = "macOS could not start input monitoring. Refresh permissions or restart Quill."
            return
        }
        isEnabled = true
        resetTyping(atBeginning: true)
        configureDuration()
        diagnostics.lastEventCategory = "enabled"
        status = "Expansion is enabled. Excluded apps, secure input and unsupported editors are skipped."
    }

    private func installEventTap() -> Bool {
        let mask = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .flagsChanged]
            .reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            // The source is installed exclusively in the main run loop.
            MainActor.assumeIsolated {
                Unmanaged<ExpansionController>.fromOpaque(context).takeUnretainedValue().receive(type, event: event)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                          eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            return false
        }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return CGEvent.tapIsEnabled(tap: tap)
    }

    private func teardownEventTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        source = nil
        tap = nil
    }

    private func configureDuration() {
        expiration?.cancel(); expiration = nil
        defaults.set(duration == .always, forKey: "expansionAcrossLaunches")
        endsAt = duration.interval.map { Date.now.addingTimeInterval($0) }
        if let interval = duration.interval {
            expiration = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.pause()
                self.status = "Timer ended. Expansion is paused."
            }
        }
    }

    func pause() {
        expiration?.cancel(); expiration = nil; endsAt = nil
        defaults.set(false, forKey: "expansionAcrossLaunches")
        pending?.cancel(); pending = nil
        resetTyping()
        prompt.cancel(); awaitingFields = false; formTransaction = nil
        teardownEventTap()
        isEnabled = false
        diagnostics.lastEventCategory = "paused"
        status = "Paused. No input monitoring is active."
    }

    /// Pure decision helper for tap recovery, kept testable without a live CGEventTap.
    nonisolated static func evaluateTapRecovery(
        permissionsGranted: Bool,
        reenable: () -> Bool,
        recreate: () -> Bool
    ) -> TapRecoveryOutcome {
        guard permissionsGranted else { return .pausedPermissionRevoked }
        if reenable() { return .reenabled }
        if recreate() { return .recreated }
        return .failed
    }

    @discardableResult
    private func ensureTapHealthy(reason: String) -> TapRecoveryOutcome {
        guard isEnabled else { return .failed }
        if let tap, CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap) {
            return .reenabled
        }
        return recoverTap(reason: reason)
    }

    @discardableResult
    private func recoverTap(reason: String) -> TapRecoveryOutcome {
        accessibilityGranted = AXIsProcessTrusted()
        inputGranted = CGPreflightListenEventAccess()
        let outcome = Self.evaluateTapRecovery(
            permissionsGranted: accessibilityGranted && inputGranted,
            reenable: {
                guard let tap, CFMachPortIsValid(tap) else { return false }
                CGEvent.tapEnable(tap: tap, enable: true)
                return CGEvent.tapIsEnabled(tap: tap)
            },
            recreate: {
                teardownEventTap()
                return installEventTap()
            }
        )
        switch outcome {
        case .reenabled:
            diagnostics.tapReenabledCount += 1
            diagnostics.lastEventCategory = "tap_reenabled_\(reason)"
            Self.logger.info("Re-enabled event tap after \(reason, privacy: .public)")
        case .recreated:
            diagnostics.tapRecreatedCount += 1
            diagnostics.lastEventCategory = "tap_recreated_\(reason)"
            Self.logger.info("Recreated event tap after \(reason, privacy: .public)")
        case .pausedPermissionRevoked:
            pause()
            status = "Permission was revoked. Expansion is paused."
            diagnostics.lastEventCategory = "permission_revoked"
            Self.logger.notice("Paused expansion after \(reason, privacy: .public): permission revoked")
        case .failed:
            pause()
            status = "macOS stopped monitoring. Enable again after reviewing permissions."
            diagnostics.lastEventCategory = "tap_recovery_failed"
            Self.logger.error("Failed to recover event tap after \(reason, privacy: .public)")
        }
        return outcome
    }

    /// Hot-path event tap callback. Performs zero synchronous AX IPC or disk I/O
    /// so macOS never disables the tap for timeout.
    private func receive(_ type: CGEventType, event: CGEvent) {
        let isSelfEvent = event.getIntegerValueField(.eventSourceUserData) == PasteExpansionTarget.eventMarker
        if isSelfEvent { return }

        if type == .tapDisabledByTimeout {
            diagnostics.tapDisabledByTimeoutCount += 1
            guard isEnabled else { return }
            recoverTap(reason: "timeout")
            return
        }
        if type == .tapDisabledByUserInput {
            diagnostics.tapDisabledByUserInputCount += 1
            guard isEnabled else { return }
            recoverTap(reason: "user_input")
            return
        }

        guard isEnabled, !awaitingFields else { return }
        if inserting {
            if type == .keyDown { resetTyping() }
            return
        }

        let input: ExpansionTypingEngine.InputEvent
        switch type {
        case .flagsChanged:
            let hasShortcut = !event.flags.intersection([.maskCommand, .maskControl]).isEmpty
            input = .flagsChanged(hasShortcutModifier: hasShortcut, isSelfEvent: false)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            input = .pointerOrScroll(isSelfEvent: false)
        case .keyDown:
            if frontmostPID == nil || frontmostBundleID == nil {
                updateFrontmostApplication(NSWorkspace.shared.frontmostApplication)
            }
            guard let pid = frontmostPID, let bundleID = frontmostBundleID else {
                resetTyping()
                return
            }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let hasShortcut = !event.flags.intersection([.maskCommand, .maskControl]).isEmpty
            let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let characters = hasShortcut ? "" : ExpansionKeyboardText.characters(for: event)
            input = .keyDown(.init(
                keyCode: keyCode,
                characters: characters,
                hasShortcutModifier: hasShortcut,
                isAutorepeat: isAutorepeat,
                isDirectLayout: isDirectKeyboardLayout(),
                timestampNanos: event.timestamp,
                pid: pid,
                bundleID: bundleID,
                isSelfEvent: false,
                isSecureInput: IsSecureEventInputEnabled()
            ))
        default:
            return
        }

        let decision = engine.process(
            input,
            library: store.library,
            policy: policy,
            selfBundleID: Bundle.main.bundleIdentifier
        )

        switch decision {
        case .ignore:
            return
        case .suspendedSecureInput:
            pending?.cancel(); pending = nil
            status = "Suspended while secure input is active."
        case .reset, .buffered:
            pending?.cancel(); pending = nil
        case let .candidate(match, matchedText, pid, bundleID):
            scheduleExpansionCheck(
                pid: pid,
                bundleID: bundleID,
                appName: frontmostAppName,
                bufferedMatch: match,
                bufferedText: matchedText
            )
        case let .triggerCheckNeeded(pid, bundleID):
            scheduleExpansionCheck(
                pid: pid,
                bundleID: bundleID,
                appName: frontmostAppName,
                bufferedMatch: nil,
                bufferedText: nil
            )
        }
    }

    private func scheduleExpansionCheck(
        pid: pid_t,
        bundleID: String,
        appName: String?,
        bufferedMatch: ExpansionMatch?,
        bufferedText: String?
    ) {
        pending?.cancel()
        let method = insertionMethod
        pending = Task { [weak self] in
            // Short settle window so the target app commits the triggering keystroke into its editor.
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
            guard let self, !Task.isCancelled, self.isEnabled, !self.store.isBusy,
                  !IsSecureEventInputEnabled(),
                  self.policy.allows(bundleID),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }

            let destination: ExpansionDestination?
            switch method {
            case .directText: destination = AccessibilityTextTarget.capture(pid: pid).map(ExpansionDestination.direct)
            case .nativePaste: destination = PasteExpansionTarget.capture(pid: pid).map(ExpansionDestination.paste)
            }

            guard let target = destination else {
                // Only surface an editor compatibility error when an abbreviation actually matched.
                if bufferedMatch != nil {
                    self.resetTyping()
                    self.status = method == .directText
                        ? "\(appName ?? "This editor") does not expose writable text. Choose Native Paste in Expansion settings for broader compatibility."
                        : "\(appName ?? "This editor") does not expose a safe editable field, or its input is protected."
                }
                return
            }

            let match: ExpansionMatch
            let suffix: String
            if let text = target.text, let caret = target.caret {
                guard let axMatch = AbbreviationMatcher.match(text: text, caret: caret, library: self.store.library, policy: self.policy),
                      let range = Range(axMatch.range, in: text) else { return }
                match = axMatch
                suffix = String(text[range])
            } else {
                guard let bufferedMatch, let bufferedText else { return }
                match = bufferedMatch
                suffix = bufferedText
            }

            guard let snippet = self.store.library.snippets.first(where: { $0.id == match.snippetID }) else { return }
            do {
                let rendered = try TemplateRenderer.render(snippet, library: self.store.library)
                if rendered.fields.isEmpty {
                    try await self.insert(rendered, target: target, match: match, suffix: suffix, snippet: snippet)
                } else {
                    let anchor = try target.insertionBounds()
                    self.awaitingFields = true
                    let transactionID = UUID()
                    self.formTransaction = transactionID
                    self.status = "Complete the fill-ins to expand \(snippet.title)."
                    self.prompt.show(snippet: snippet, library: self.store.library, anchor: anchor) { [weak self] result in
                        guard let self, self.formTransaction == transactionID else { return }
                        guard let result else {
                            self.awaitingFields = false; self.formTransaction = nil
                            self.status = "Expansion cancelled. Your abbreviation was kept."
                            return
                        }
                        guard self.isEnabled, self.policy.allows(bundleID), self.formTransaction == transactionID else {
                            throw LibraryError.invalid("Expansion was paused or its application settings changed.")
                        }
                        // The editor remains active while the nonactivating panel accepts fields.
                        try await target.awaitKeyboardReturn()
                        guard self.isEnabled, self.policy.allows(bundleID), self.formTransaction == transactionID else {
                            throw LibraryError.invalid("Expansion was paused or its application settings changed.")
                        }
                        do {
                            try await self.insert(result, target: target, match: match, suffix: suffix, snippet: snippet)
                            self.awaitingFields = false; self.formTransaction = nil
                        } catch {
                            self.status = error.localizedDescription
                            throw error
                        }
                    }
                }
            } catch {
                self.diagnostics.expansionsFailedCount += 1
                self.diagnostics.lastEventCategory = "expansion_failed"
                self.status = error.localizedDescription
            }
        }
    }

    private func insert(_ result: RenderResult, target: ExpansionDestination, match: ExpansionMatch, suffix: String, snippet: Snippet) async throws {
        // Accessibility insertion and cursor preview share the exact visible-text projection.
        let output = try result.plainTextResult()
        inserting = true
        defer { inserting = false; resetTyping(atBeginning: false) }
        let inserted = try await target.replace(match, suffix: suffix, with: output)
        if inserted.confirmed {
            diagnostics.expansionsConfirmedCount += 1
            diagnostics.lastEventCategory = "expansion_confirmed"
            store.statistics.recordExpansion(outputCharacters: output.text.count, abbreviationCharacters: snippet.abbreviation.count)
            status = inserted.cursorPlaced
                ? "Expanded \(snippet.title)."
                : "Expanded \(snippet.title), but this editor could not position the cursor."
        } else {
            diagnostics.expansionsUnconfirmedCount += 1
            diagnostics.lastEventCategory = "expansion_unconfirmed"
            status = "Sent \(snippet.title) using native paste. This editor does not confirm its text; check the result."
        }
    }

    static func isTextTrigger(key: Int64, characters: String, policy: ExpansionPolicy) -> Bool {
        ExpansionTypingEngine.isTextTrigger(key: key, characters: characters, policy: policy)
    }

    private func isDirectKeyboardLayout() -> Bool {
        guard let input = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let type = TISGetInputSourceProperty(input, kTISPropertyInputSourceType) else { return false }
        return CFEqual(Unmanaged<CFString>.fromOpaque(type).takeUnretainedValue(), kTISTypeKeyboardLayout)
    }

    private func persistPolicy() {
        if let data = try? JSONEncoder().encode(policy) { defaults.set(data, forKey: "expansionPolicy") }
    }
}
