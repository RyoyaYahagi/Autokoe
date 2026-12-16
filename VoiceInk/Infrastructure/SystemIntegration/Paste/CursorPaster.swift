import AppKit
import Carbon
import Foundation
import os

class CursorPaster {
    private typealias ClipboardItemSnapshot = [(NSPasteboard.PasteboardType, Data)]
    private typealias ClipboardSnapshot = [ClipboardItemSnapshot]
    private static let logger = Logger(subsystem: "com.ryoyayahagi.autokoe", category: "CursorPaster")

    enum PasteResult: Equatable {
        case commandPosted
        case commandNotPosted
        case commandPartiallyPosted

        var didPostPasteCommand: Bool {
            self == .commandPosted
        }
    }

    struct PasteOutcome {
        let result: PasteResult
        let autoLearnGeneration: UInt64?
    }

    private static let prePasteDelay: TimeInterval = 0.20
    private static let pasteShortcutEventDelay: TimeInterval = 0.01
    private static let minimumClipboardRestoreDelay: TimeInterval = 0.25
    private static let cgEventPasteQueue = DispatchQueue(
        label: "com.autokoe.paste.cgevent",
        qos: .userInteractive
    )

    @MainActor
    private static var pasteQueueTask: Task<Void, Never>?
    @MainActor
    private static var clipboardRestoreTracker = ClipboardRestoreSessionTracker<ClipboardSnapshot>()
    @MainActor
    private static var clipboardRestoreTask: Task<Void, Never>?
    private static let textContextReader = PasteTextContextReader()

    static func pasteAtCursor(_ text: String) {
        Task {
            let pasteTask = await MainActor.run {
                startPasteAtCursor(text)
            }
            _ = await pasteTask.value
        }
    }

    @MainActor
    @discardableResult
    static func startPasteAtCursor(_ text: String, sendKey: FinishAndSendKey = .none) -> Task<PasteOutcome, Never> {
        let requestedAt = ProcessInfo.processInfo.systemUptime
        let previousPasteTask = pasteQueueTask
        let sessionTask = Task { @MainActor in
            await previousPasteTask?.value
            return await performPasteSession(text, sendKey: sendKey, requestedAt: requestedAt)
        }

        // Serialize only the paste itself so back-to-back pastes do not stall
        // behind the previous session's delayed clipboard restore.
        pasteQueueTask = Task { @MainActor in
            _ = await sessionTask.value
        }

        return sessionTask
    }

    @MainActor
    private static func performPasteSession(_ text: String, sendKey: FinishAndSendKey, requestedAt: TimeInterval) async -> PasteOutcome {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let queueWaitMs = elapsedMilliseconds(since: requestedAt)
        let sessionID = UUID().uuidString
        let method = PasteMethod.current()
        let initialProcessID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let originalText = method.usesClipboard ? text : DirectTextTyper.normalizedText(text)
        var textToDeliver = originalText
        let smartPunctuation = UserDefaults.standard.bool(forKey: SmartPunctuation.settingsKey)
        let pasteboard: NSPasteboard? = method.usesClipboard ? NSPasteboard.general : nil
        let pendingRestore: ClipboardRestoreSessionTracker<ClipboardSnapshot>.PendingSession?
        if pasteboard != nil {
            // Stop the delayed restore before this paste touches the pasteboard
            // so the original user snapshot can be carried forward to the final paste.
            clipboardRestoreTask?.cancel()
            clipboardRestoreTask = nil
            pendingRestore = clipboardRestoreTracker.takePending()
        } else {
            pendingRestore = nil
        }
        if smartPunctuation {
            // Settle focus before reading, rather than retaining context across the paste delay.
            if method.usesClipboard || method == .remoteTyping { await wait(prePasteDelay) }
            if let processID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                let snapshot = await textContextReader.read(processID: processID) {
                let adjusted = SmartPunctuation.adjusted(originalText, context: snapshot.context)
                if adjusted != originalText {
                    let current = await textContextReader.read(processID: processID)
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
                        PasteTextContextReader.matches(snapshot, current) {
                        textToDeliver = adjusted
                    }
                }
            }
        }
        if method == .remoteTyping, let prepared = RemoteTextTyper.textForTyping(textToDeliver) {
            // Auto Learn should observe what was actually typed, while history
            // keeps the original transcript unchanged.
            textToDeliver = prepared
        }
        let shouldRestoreClipboard = pasteboard != nil
            && UserDefaults.standard.bool(forKey: "restoreClipboardAfterPaste")
        // App-scoped changes use the stock clipboard flow and its existing consent.
        // Remote/direct typing and immediate send do not have the same target guarantee.
        let allowsInputAppRule = method == .standard && shouldRestoreClipboard && !sendKey.isEnabled
            && !IsSecureEventInputEnabled()
        var scopedProcessID: pid_t?
        if allowsInputAppRule && AutoLearnSettings.appliesScopedRules,
            let target = NSWorkspace.shared.frontmostApplication,
            target.processIdentifier == initialProcessID,
            let changed = try? AutoLearnScopedRuleStore.shared.applying(to: textToDeliver,
                bundleID: target.bundleIdentifier),
            changed != textToDeliver
        {
            textToDeliver = changed
            scopedProcessID = target.processIdentifier
        }
        let savedContents: ClipboardSnapshot
        if let pasteboard {
            savedContents = clipboardRestoreTracker.resolveSnapshotForNextPaste(
                pending: pendingRestore,
                shouldRestoreClipboard: shouldRestoreClipboard,
                pasteboardStillOwned: { expectedText, pendingSessionID in
                    pasteboardStillOwnedByPasteSession(
                        pasteboard,
                        expectedText: expectedText,
                        sessionID: pendingSessionID
                    )
                },
                captureCurrentClipboard: {
                    snapshotClipboard(from: pasteboard)
                },
                emptySnapshot: []
            )

            guard
                ClipboardManager.setClipboard(
                    textToDeliver,
                    transient: shouldRestoreClipboard,
                    sessionID: shouldRestoreClipboard ? sessionID : nil
                )
            else {
                if let pendingRestore {
                    scheduleClipboardRestore(
                        pendingRestore.snapshot,
                        expectedText: pendingRestore.expectedText,
                        sessionID: pendingRestore.sessionID,
                        on: pasteboard
                    )
                }
                logger.error("Failed to prepare clipboard for paste id=\(sessionID, privacy: .public)")
                return PasteOutcome(result: .commandNotPosted, autoLearnGeneration: nil)
            }

            await wait(smartPunctuation ? 0.05 : prePasteDelay)
        } else {
            savedContents = []
            if method == .remoteTyping && !smartPunctuation { await wait(prePasteDelay) }
        }

        let application = NSWorkspace.shared.frontmostApplication
        if let scopedProcessID, let pasteboard,
            application?.processIdentifier != scopedProcessID
                || !pasteboardStillOwnedByPasteSession(pasteboard, expectedText: textToDeliver, sessionID: sessionID)
        {
            // Do not type a scoped replacement into a different application or
            // overwrite anything copied by the user. History retains the unscoped text.
            scheduleClipboardRestore(savedContents, expectedText: textToDeliver, sessionID: sessionID, on: pasteboard)
            logger.notice("Scoped learning paste skipped: destination or clipboard changed")
            return PasteOutcome(result: .commandNotPosted, autoLearnGeneration: nil)
        }
        let appIdentifier = application?.bundleIdentifier ?? "unknown"
        let appName = application?.localizedName ?? appIdentifier
        let appVersion = application?.bundleURL
            .flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
        let focusDiagnostics = PasteFocusDiagnostics(sessionID: sessionID)
        focusDiagnostics.captureAroundPaste(processID: application?.processIdentifier, appIdentifier: appIdentifier)
        let pasteResult = await deliverText(textToDeliver, method: method, sendKey: sendKey,
            sessionID: sessionID, scopedProcessID: scopedProcessID)
        focusDiagnostics.captureAfterPaste(
            commandPosted: pasteResult.didPostPasteCommand,
            commandProcessID: application?.processIdentifier
        )
        logger.notice(
            "Paste id=\(sessionID, privacy: .public) app=\(appIdentifier, privacy: .public) method=\(method.rawValue, privacy: .public) commandPosted=\(pasteResult.didPostPasteCommand, privacy: .public) queueMs=\(queueWaitMs, privacy: .public) elapsedMs=\(elapsedMilliseconds(since: startedAt), privacy: .public)"
        )
        let autoLearnGeneration: UInt64?
        if AutoLearnSettings.isEnabled {
            autoLearnGeneration = await AutoLearnService.shared.pasteDidFinish(
                text: textToDeliver,
                processID: application?.processIdentifier,
                app: AutoLearnAppIdentity(appID: appIdentifier, appName: appName, appVersion: appVersion,
                    allowsInputAppRule: allowsInputAppRule && !IsSecureEventInputEnabled()
                        && application?.processIdentifier == initialProcessID),
                commandPosted: pasteResult.didPostPasteCommand,
                shouldObserve: !sendKey.isEnabled
            )
        } else {
            autoLearnGeneration = nil
        }
        if shouldRestoreClipboard, let pasteboard {
            scheduleClipboardRestore(
                savedContents,
                expectedText: textToDeliver,
                sessionID: sessionID,
                on: pasteboard
            )
        }

        return PasteOutcome(result: pasteResult, autoLearnGeneration: autoLearnGeneration)
    }

    private static func snapshotClipboard(from pasteboard: NSPasteboard) -> ClipboardSnapshot {
        (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                if let data = item.data(forType: type) {
                    return (type, data)
                }
                return nil
            }
        }
    }

    @MainActor
    private static func deliverText(
        _ text: String, method: PasteMethod, sendKey: FinishAndSendKey, sessionID: String,
        scopedProcessID: pid_t?
    ) async -> PasteResult {
        switch method {
        case .appleScript:
            return pasteUsingAppleScript(sessionID: sessionID) ? .commandPosted : .commandNotPosted
        case .standard:
            return await pasteFromClipboard(sessionID: sessionID,
                scopedProcessID: scopedProcessID, expectedText: text)
        case .remoteTyping:
            switch await RemoteTextTyper.type(text, sendKey: sendKey) {
            case .posted:
                return .commandPosted
            case .notPosted:
                if !text.isEmpty {
                    NotificationManager.shared.showNotification(
                        title: String(localized: "Remote typing could not start. Check Accessibility access and keyboard layout."),
                        type: .error
                    )
                }
                return .commandNotPosted
            case .unsupportedCharacters:
                NotificationManager.shared.showNotification(
                    title: String(localized: "Remote typing could not find any characters it can type."),
                    type: .error
                )
                return .commandNotPosted
            case .partiallyPosted:
                NotificationManager.shared.showNotification(
                    title: String(localized: "Remote typing was interrupted. Check the destination before retrying."),
                    type: .error
                )
                return .commandPartiallyPosted
            }
        case .directTyping:
            // Never retry partial typing: a retry could duplicate text.
            let result: PasteResult
            switch await DirectTextTyper.type(text) {
            case .posted: result = .commandPosted
            case .notPosted: result = .commandNotPosted
            case .partiallyPosted: result = .commandPartiallyPosted
            }
            return result
        }
    }

    @MainActor
    private static func scheduleClipboardRestore(
        _ savedContents: ClipboardSnapshot,
        expectedText: String,
        sessionID: String,
        on pasteboard: NSPasteboard
    ) {
        clipboardRestoreTask?.cancel()
        clipboardRestoreTracker.registerScheduledRestore(
            snapshot: savedContents,
            expectedText: expectedText,
            sessionID: sessionID
        )
        let delay = min(
            max(
                UserDefaults.standard.double(forKey: "clipboardRestoreDelay"),
                minimumClipboardRestoreDelay
            ),
            5.0
        )
        clipboardRestoreTask = Task { @MainActor in
            await wait(delay)
            guard !Task.isCancelled else { return }
            guard let snapshotToRestore = clipboardRestoreTracker.completeRestoreIfCurrent(
                sessionID: sessionID,
                pasteboardStillOwned: { expectedText, activeSessionID in
                    pasteboardStillOwnedByPasteSession(
                        pasteboard,
                        expectedText: expectedText,
                        sessionID: activeSessionID
                    )
                }
            ) else {
                if clipboardRestoreTracker.pending == nil {
                    clipboardRestoreTask = nil
                }
                logger.notice("Clipboard restore skipped: clipboard changed id=\(sessionID, privacy: .public)")
                return
            }
            clipboardRestoreTask = nil
            pasteboard.clearContents()
            if !snapshotToRestore.isEmpty, !pasteboard.writeObjects(pasteboardItems(from: snapshotToRestore)) {
                logger.error("Clipboard restore failed id=\(sessionID, privacy: .public)")
                return
            }
            logger.notice("Clipboard restored id=\(sessionID, privacy: .public)")
        }
    }

    private static func pasteboardStillOwnedByPasteSession(
        _ pasteboard: NSPasteboard,
        expectedText: String,
        sessionID: String
    ) -> Bool {
        pasteboard.string(forType: .string) == expectedText
            && pasteboard.string(forType: ClipboardManager.pasteSessionType) == sessionID
    }

    private static func pasteboardItems(from snapshot: ClipboardSnapshot) -> [NSPasteboardItem] {
        snapshot.map { itemSnapshot in
            let item = NSPasteboardItem()
            for (type, data) in itemSnapshot {
                item.setData(data, forType: type)
            }
            return item
        }
    }

    // MARK: - AppleScript paste

    // "X – QWERTY ⌘" layouts remap to QWERTY when Command is held, so keystroke "v" resolves
    // the wrong key code. key code 9 (physical V) bypasses layout translation for those layouts.
    private static func makeScript(_ source: String) -> NSAppleScript? {
        let script = NSAppleScript(source: source)
        var error: NSDictionary?
        script?.compileAndReturnError(&error)
        return script
    }

    private static let pasteScriptKeystroke = makeScript(
        "tell application \"System Events\" to keystroke \"v\" using command down")
    private static let pasteScriptKeyCode = makeScript(
        "tell application \"System Events\" to key code 9 using command down")

    @MainActor
    private static var layoutSwitchesToQWERTYOnCommand: Bool {
        let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        guard let nameRef = TISGetInputSourceProperty(source, kTISPropertyLocalizedName) else { return false }
        return (Unmanaged<CFString>.fromOpaque(nameRef).takeUnretainedValue() as String).hasSuffix("⌘")
    }

    @MainActor
    private static func pasteUsingAppleScript(sessionID: String) -> Bool {
        guard let script = layoutSwitchesToQWERTYOnCommand ? pasteScriptKeyCode : pasteScriptKeystroke else {
            logger.error("AppleScript paste script is unavailable id=\(sessionID, privacy: .public)")
            return false
        }

        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error {
            logger.error("AppleScript paste failed id=\(sessionID, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        return error == nil
    }

    // MARK: - CGEvent paste

    // Posts Cmd+V via CGEvent without modifying the active input source.
    @MainActor
    private static func pasteFromClipboard(
        sessionID: String, scopedProcessID: pid_t?, expectedText: String
    ) async -> PasteResult {
        guard AXIsProcessTrusted() else {
            logger.error("Accessibility permission is required to paste with simulated key events id=\(sessionID, privacy: .public)")
            return .commandNotPosted
        }

        let source = CGEventSource(stateID: .privateState)

        guard let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true),
            let vDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true),
            let vUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false),
            let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false)
        else {
            logger.error("Failed to create Cmd+V keyboard events id=\(sessionID, privacy: .public)")
            return .commandNotPosted
        }

        cmdDown.flags = .maskCommand
        vDown.flags = .maskCommand
        vUp.flags = .maskCommand
        cmdUp.flags = []

        if let scopedProcessID {
            // Re-check on the main thread immediately before enqueueing events,
            // then address only the verified process, never the global paste route.
            guard !IsSecureEventInputEnabled(),
                NSWorkspace.shared.frontmostApplication?.processIdentifier == scopedProcessID,
                pasteboardStillOwnedByPasteSession(NSPasteboard.general,
                    expectedText: expectedText, sessionID: sessionID)
            else { return .commandNotPosted }
            vDown.postToPid(scopedProcessID)
            vUp.postToPid(scopedProcessID)
            return .commandPosted
        }

        let eventDelay = pasteShortcutEventDelay
        return await withCheckedContinuation { continuation in
            cgEventPasteQueue.async {
                cmdDown.post(tap: .cghidEventTap)
                Thread.sleep(forTimeInterval: eventDelay)
                vDown.post(tap: .cghidEventTap)
                Thread.sleep(forTimeInterval: eventDelay)
                vUp.post(tap: .cghidEventTap)
                Thread.sleep(forTimeInterval: eventDelay)
                cmdUp.post(tap: .cghidEventTap)
                continuation.resume(returning: .commandPosted)
            }
        }
    }

    private static func elapsedMilliseconds(since start: TimeInterval) -> Int {
        Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
    }

    private static func wait(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        let nanoseconds = UInt64(seconds * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    // MARK: - Send Key

    static func performSendKey(_ key: FinishAndSendKey) {
        guard key.isEnabled else { return }
        guard AXIsProcessTrusted() else { return }

        let source = CGEventSource(stateID: .privateState)
        let enterDown = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: true)
        let enterUp = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: false)

        switch key {
        case .none: return
        case .enter: break
        case .shiftEnter:
            enterDown?.flags = .maskShift
            enterUp?.flags = .maskShift
        case .commandEnter:
            enterDown?.flags = .maskCommand
            enterUp?.flags = .maskCommand
        }

        enterDown?.post(tap: .cghidEventTap)
        enterUp?.post(tap: .cghidEventTap)
    }
}
