import AppKit
import Foundation
import os

@MainActor
class RecordingShortcutManager: ObservableObject {
    @Published var primaryRecordingShortcut: ShortcutSelection {
        didSet {
            UserDefaults.standard.set(primaryRecordingShortcut.rawValue, forKey: "primaryRecordingShortcut")
            refreshShortcutMonitoring(reason: "primary-selection")
        }
    }
    @Published var secondaryRecordingShortcut: ShortcutSelection {
        didSet {
            if secondaryRecordingShortcut == .none {
                ShortcutStore.setShortcut(nil, for: .secondaryRecording)
            }
            UserDefaults.standard.set(secondaryRecordingShortcut.rawValue, forKey: "secondaryRecordingShortcut")
            refreshShortcutMonitoring(reason: "secondary-selection")
        }
    }
    @Published var primaryRecordingShortcutMode: Mode {
        didSet {
            UserDefaults.standard.set(primaryRecordingShortcutMode.rawValue, forKey: "primaryRecordingShortcutMode")
            ShortcutDiagnostics.notice("configuration action=primaryRecording mode=\(primaryRecordingShortcutMode.rawValue)")
            shortcutModeHandler.resetShortcutState(for: .primaryRecording)
            shortcutMonitor.resetShortcutStates(for: [.primaryRecording])
            updateStandaloneModifierActions()
        }
    }
    @Published var secondaryRecordingShortcutMode: Mode {
        didSet {
            UserDefaults.standard.set(secondaryRecordingShortcutMode.rawValue, forKey: "secondaryRecordingShortcutMode")
            ShortcutDiagnostics.notice("configuration action=secondaryRecording mode=\(secondaryRecordingShortcutMode.rawValue)")
            shortcutModeHandler.resetShortcutState(for: .secondaryRecording)
            shortcutMonitor.resetShortcutStates(for: [.secondaryRecording])
            updateStandaloneModifierActions()
        }
    }
    private var engine: VoiceInkEngine
    private var recorderUIManager: RecorderUIManager
    private var recorderPanelShortcutManager: RecorderPanelShortcutManager
    private let shortcutMonitor: ShortcutMonitor
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var shortcutChangeObserver: NSObjectProtocol?
    private let shortcutModeHandler: RecordingShortcutModeHandler

    enum Mode: String, CaseIterable {
        case toggle = "toggle"
        case pushToTalk = "pushToTalk"
        case hybrid = "hybrid"
        case doubleTap = "doubleTap"

        var displayName: String {
            switch self {
            case .toggle: return String(localized: "Toggle")
            case .pushToTalk: return String(localized: "Push to Talk")
            case .hybrid: return String(localized: "Hybrid")
            case .doubleTap: return String(localized: "Double Tap")
            }
        }
    }

    enum ShortcutSelection: String, CaseIterable {
        case none = "none"
        case custom = "custom"

        var displayName: String {
            switch self {
            case .none: return String(localized: "None")
            case .custom: return String(localized: "Custom")
            }
        }
    }

    private static func canHandleShortcutAction(for recordingState: RecordingState) -> Bool {
        recordingState != .transcribing && recordingState != .enhancing && recordingState != .busy
    }

    init(engine: VoiceInkEngine, recorderUIManager: RecorderUIManager) {
        ShortcutMigration.migrateLegacyShortcutsIfNeeded()

        let primaryRecordingShortcut = ShortcutMigration.migrateShortcutSelection(
            action: .primaryRecording,
            allowsNone: false
        )
        if primaryRecordingShortcut == .custom {
            ShortcutStore.seedShortcut(.rightOption, for: .primaryRecording)
        }
        self.primaryRecordingShortcut = primaryRecordingShortcut
        self.secondaryRecordingShortcut = ShortcutMigration.migrateShortcutSelection(
            action: .secondaryRecording,
            allowsNone: true
        )

        let primaryRecordingShortcutMode = ShortcutMigration.migrateShortcutMode(
            for: .primaryRecording
        )
        self.primaryRecordingShortcutMode = primaryRecordingShortcutMode
        self.secondaryRecordingShortcutMode = ShortcutMigration.migrateShortcutMode(
            for: .secondaryRecording
        )

        let shortcutModeHandler = RecordingShortcutModeHandler(
            canHandleShortcutAction: {
                Self.canHandleShortcutAction(for: engine.recordingState)
            },
            isRecorderVisible: {
                recorderUIManager.isRecorderPanelVisible
            },
            recordingState: {
                engine.recordingState
            },
            isShortcutHeld: { action in
                ShortcutStore.shortcut(for: action)?.isCurrentlyPressed == true
            },
            finishHeldRecording: {
                recorderUIManager.finishHeldShortcutRecording()
            },
            toggleRecorderPanel: {
                await recorderUIManager.toggleRecorderPanel()
            },
            cancelRecording: {
                await recorderUIManager.cancelRecording()
            }
        )

        self.engine = engine
        self.recorderUIManager = recorderUIManager
        self.recorderPanelShortcutManager = RecorderPanelShortcutManager(
            recorderUIManager: recorderUIManager,
            heldRecordingShortcut: { shortcutModeHandler.heldRecordingShortcut }
        )
        self.shortcutMonitor = ShortcutMonitor(
            owner: "recording",
            hasPendingDoubleTap: { action, eventTime in
                shortcutModeHandler.hasPendingDoubleTap(for: action, at: eventTime)
            }
        )
        self.shortcutModeHandler = shortcutModeHandler

        shortcutChangeObserver = NotificationCenter.default.addObserver(
            forName: ShortcutStore.shortcutDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let action = (notification.object as? ShortcutAction)?.storageName ?? "unknown"
            Task { @MainActor in
                self?.refreshShortcutMonitoring(reason: "store-change.\(action)")
            }
        }

        setupLifecycleDiagnostics()
        ShortcutDiagnostics.logSessionStart()
        ShortcutDiagnostics.setRecordingContext { [weak self] in
            guard let self else { return "unavailable" }
            return "state=\(self.engine.recordingState) visible=\(self.recorderUIManager.isRecorderPanelVisible) primarySelection=\(self.primaryRecordingShortcut.rawValue) primaryMode=\(self.primaryRecordingShortcutMode.rawValue) secondarySelection=\(self.secondaryRecordingShortcut.rawValue) secondaryMode=\(self.secondaryRecordingShortcutMode.rawValue) \(self.shortcutModeHandler.diagnosticSummary)"
        }
        ShortcutDiagnostics.notice("configuration primarySelection=\(self.primaryRecordingShortcut.rawValue) primaryMode=\(self.primaryRecordingShortcutMode.rawValue) secondarySelection=\(self.secondaryRecordingShortcut.rawValue) secondaryMode=\(self.secondaryRecordingShortcutMode.rawValue)")
        ShortcutDiagnostics.observeEnvironment(reason: "startup", force: true)

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 100_000_000)
            self.refreshShortcutMonitoring(reason: "startup")
        }
    }

    private func refreshShortcutMonitoring(reason: String) {
        refreshShortcutMonitor(reason: reason)
    }

    private func refreshShortcutMonitor(reason: String) {
        let primaryShortcut = primaryRecordingShortcut == .custom ? ShortcutStore.shortcut(for: .primaryRecording) : nil
        let secondaryShortcut =
            secondaryRecordingShortcut == .custom ? ShortcutStore.shortcut(for: .secondaryRecording) : nil
        var shortcuts = ShortcutStore.shortcuts(for: ShortcutAction.globalUtilityActions)
        var interruptibleRecordingActions = Set<ShortcutAction>()

        if let primaryShortcut {
            shortcuts[.primaryRecording] = primaryShortcut
            interruptibleRecordingActions.insert(.primaryRecording)
        }

        if let secondaryShortcut {
            shortcuts[.secondaryRecording] = secondaryShortcut
            interruptibleRecordingActions.insert(.secondaryRecording)
        }

        shortcutMonitor.start(
            shortcuts: shortcuts,
            interruptibleActions: interruptibleRecordingActions,
            standaloneModifierActions: standaloneModifierActions,
            doubleTapActions: doubleTapActions,
            onShortcutDown: { [weak self] action, eventTime in
                guard let self else { return }
                guard let mode = self.recordingMode(for: action) else { return }
                await self.shortcutModeHandler.handleShortcutDown(
                    action: action,
                    eventTime: eventTime,
                    mode: mode
                )
            },
            onShortcutUp: { [weak self] action, eventTime in
                guard let self else { return }
                if let mode = self.recordingMode(for: action) {
                    await self.shortcutModeHandler.handleShortcutUp(
                        action: action,
                        eventTime: eventTime,
                        mode: mode
                    )
                } else {
                    await self.handleGlobalShortcut(action)
                }
            },
            onShortcutInterrupted: { [weak self] action, pressedAt in
                guard let self, self.recordingMode(for: action) != nil else { return }
                await self.shortcutModeHandler.handleInterruption(action: action, pressedAt: pressedAt)
            },
            onStandaloneModifierChord: { [weak self] action in
                self?.shortcutModeHandler.clearPendingDoubleTap(for: action)
            },
            onMonitoringReset: { [weak self] actions in
                self?.shortcutModeHandler.resetShortcutStates(for: actions)
            },
            onMissedRelease: { [weak self] action in
                self?.shortcutModeHandler.recoverMissedRelease(for: action)
            },
            reason: reason
        )
    }

    private var standaloneModifierActions: Set<ShortcutAction> {
        var actions = Set<ShortcutAction>()
        if primaryRecordingShortcutMode == .toggle || primaryRecordingShortcutMode == .doubleTap {
            actions.insert(.primaryRecording)
        }
        if secondaryRecordingShortcutMode == .toggle || secondaryRecordingShortcutMode == .doubleTap {
            actions.insert(.secondaryRecording)
        }
        return actions
    }

    private var doubleTapActions: Set<ShortcutAction> {
        var actions = Set<ShortcutAction>()
        if primaryRecordingShortcutMode == .doubleTap {
            actions.insert(.primaryRecording)
        }
        if secondaryRecordingShortcutMode == .doubleTap {
            actions.insert(.secondaryRecording)
        }
        return actions
    }

    private func updateStandaloneModifierActions() {
        shortcutMonitor.updateStandaloneModifierActions(
            standaloneModifierActions,
            doubleTapActions: doubleTapActions
        )
    }

    private func recordingMode(for action: ShortcutAction) -> Mode? {
        switch action {
        case .primaryRecording:
            return primaryRecordingShortcutMode
        case .secondaryRecording:
            return secondaryRecordingShortcutMode
        default:
            return nil
        }
    }

    private func handleGlobalShortcut(_ action: ShortcutAction) async {
        ShortcutDiagnostics.notice("utility action=\(action.storageName) result=requested")
        switch action {
        case .pasteLastTranscription:
            LastTranscriptionService.pasteLastTranscription(from: engine.modelContext)
        case .retryLastTranscription:
            LastTranscriptionService.retryLastTranscription(
                from: engine.modelContext,
                transcriptionModelManager: engine.transcriptionModelManager,
                serviceRegistry: engine.serviceRegistry
            )
        case .openQuickHistory:
            QuickHistoryController.shared.show(modelContext: engine.modelContext, engine: engine)
        case .quickAddToDictionary:
            DictionaryQuickAddManager.shared.toggle(modelContainer: engine.modelContext.container)
        default:
            break
        }
    }

    private func removeAllMonitoring(reason: String) {
        shortcutMonitor.stop(reason: reason)
    }

    var isShortcutConfigured: Bool {
        let isPrimaryShortcutConfigured =
            primaryRecordingShortcut != .none && ShortcutStore.shortcut(for: .primaryRecording) != nil
        let isSecondaryShortcutConfigured =
            secondaryRecordingShortcut == .none || ShortcutStore.shortcut(for: .secondaryRecording) != nil
        return isPrimaryShortcutConfigured && isSecondaryShortcutConfigured
    }

    func updateShortcutStatus() {
        // Called when a shortcut changes
        refreshShortcutMonitoring(reason: "status-update")
    }

    private func setupLifecycleDiagnostics() {
        let center = NSWorkspace.shared.notificationCenter
        for (name, reason) in [
            (NSWorkspace.willSleepNotification, "sleep"),
            (NSWorkspace.didWakeNotification, "wake"),
            (NSWorkspace.sessionDidResignActiveNotification, "session-inactive"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session-active"),
        ] {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    ShortcutDiagnostics.observeEnvironment(reason: reason, force: true)
                }
            })
        }
    }

    isolated deinit {
        if let shortcutChangeObserver {
            NotificationCenter.default.removeObserver(shortcutChangeObserver)
        }

        for observer in lifecycleObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        removeAllMonitoring(reason: "deinit")
    }
}

@MainActor
final class RecordingShortcutModeHandler {
    // Tap callbacks read these snapshots without waiting for the main actor.
    private nonisolated let heldShortcut = OSAllocatedUnfairLock<Shortcut?>(initialState: nil)
    private nonisolated let pendingDoubleTaps = OSAllocatedUnfairLock<[ShortcutAction: TimeInterval]>(initialState: [:])

    nonisolated var heldRecordingShortcut: Shortcut? { heldShortcut.withLock { $0 } }

    nonisolated func hasPendingDoubleTap(for action: ShortcutAction, at eventTime: TimeInterval) -> Bool {
        pendingDoubleTaps.withLock { releaseTimes in
            guard let firstRelease = releaseTimes[action] else { return false }
            let elapsed = eventTime - firstRelease
            return elapsed >= 0 && elapsed <= Self.doubleTapThreshold
        }
    }

    private let canHandleShortcutAction: @MainActor () -> Bool
    private let isRecorderVisible: @MainActor () -> Bool
    private let recordingState: @MainActor () -> RecordingState
    private let isShortcutHeld: @MainActor (ShortcutAction) -> Bool
    private let finishHeldRecording: @MainActor () -> Void
    private let toggleRecorderPanel: @MainActor () async -> Void
    private let cancelRecording: @MainActor () async -> Void

    private var shortcutPressStartTime: TimeInterval?
    private var isShortcutPressed = false

    private var isActiveRecordingSession: Bool {
        isRecorderVisible() && recordingState().isActiveRecordingSession
    }

    // Esc 2 回・Return・AppIntent・無音終了など外部終了経路との乖離を防ぐため実状態へ一元化する。
    var isHandsFreeRecording: Bool {
        !isShortcutPressed && isActiveRecordingSession
    }
    private var activeRecordingShortcutAction: ShortcutAction?
    private var activeRecordingShortcutMode: RecordingShortcutManager.Mode?
    private var interruptedRecordingActions: [ShortcutAction: TimeInterval] = [:]
    private var activeShortcutCanCancelAccidentalStart = false
    private var activeShortcutIsDoubleTap = false
    private var activeShortcutStoppedHandsFree = false
    private var stateRevision: UInt64 = 0
    private var pendingDoubleTapReleaseTimes: [ShortcutAction: TimeInterval] = [:] {
        didSet {
            // withLock takes a @Sendable closure; snapshot here to satisfy MainActor isolation.
            let releaseTimes = pendingDoubleTapReleaseTimes
            pendingDoubleTaps.withLock { $0 = releaseTimes }
        }
    }

    private let hybridPressThreshold: TimeInterval = 0.5
    nonisolated static let doubleTapThreshold: TimeInterval = 0.7

    init(
        canHandleShortcutAction: @escaping @MainActor () -> Bool,
        isRecorderVisible: @escaping @MainActor () -> Bool,
        recordingState: @escaping @MainActor () -> RecordingState,
        isShortcutHeld: @escaping @MainActor (ShortcutAction) -> Bool,
        finishHeldRecording: @escaping @MainActor () -> Void,
        toggleRecorderPanel: @escaping @MainActor () async -> Void,
        cancelRecording: @escaping @MainActor () async -> Void
    ) {
        self.canHandleShortcutAction = canHandleShortcutAction
        self.isRecorderVisible = isRecorderVisible
        self.recordingState = recordingState
        self.isShortcutHeld = isShortcutHeld
        self.finishHeldRecording = finishHeldRecording
        self.toggleRecorderPanel = toggleRecorderPanel
        self.cancelRecording = cancelRecording
    }

    func reset() {
        heldShortcut.withLock { $0 = nil }
        stateRevision &+= 1
        isShortcutPressed = false
        shortcutPressStartTime = nil
        activeRecordingShortcutAction = nil
        activeRecordingShortcutMode = nil
        interruptedRecordingActions.removeAll()
        activeShortcutCanCancelAccidentalStart = false
        activeShortcutIsDoubleTap = false
        activeShortcutStoppedHandsFree = false
        clearPendingDoubleTaps()
    }

    func clearPendingDoubleTaps() {
        pendingDoubleTapReleaseTimes.removeAll()
    }

    func clearPendingDoubleTap(for action: ShortcutAction) {
        if pendingDoubleTapReleaseTimes.removeValue(forKey: action) != nil {
            logDecision(action, phase: "double-tap", result: "pending-cleared")
        }
    }

    func resetShortcutState(for action: ShortcutAction) {
        resetShortcutStates(for: [action])
    }

    func resetShortcutStates(for actions: Set<ShortcutAction>) {
        resetShortcutStates(for: actions, preservingRecording: false)
    }

    func recoverMissedRelease(for action: ShortcutAction) {
        logDecision(action, phase: "recovery", result: "missed-release")
        // Recover the gesture without stopping the recording.
        resetShortcutStates(for: [action], preservingRecording: true)
    }

    private func resetShortcutStates(for actions: Set<ShortcutAction>, preservingRecording: Bool) {
        for action in actions {
            pendingDoubleTapReleaseTimes.removeValue(forKey: action)
            interruptedRecordingActions.removeValue(forKey: action)
        }
        guard let activeRecordingShortcutAction, actions.contains(activeRecordingShortcutAction) else { return }
        heldShortcut.withLock { $0 = nil }
        let wasHoldMode = activeRecordingShortcutMode == .pushToTalk || activeRecordingShortcutMode == .hybrid
        // Finish held recordings when monitoring resets.
        let state = recordingState()
        let shouldFinishHeldRecording = !preservingRecording && !activeShortcutStoppedHandsFree && isRecorderVisible()
            && wasHoldMode
            && (state == .starting || state == .recording || (state == .idle && activeShortcutCanCancelAccidentalStart))
        logDecision(activeRecordingShortcutAction, phase: "reset", result: shouldFinishHeldRecording ? "finish-held-recording" : "clear-press", detail: "preservingRecording=\(preservingRecording)")
        stateRevision &+= 1
        isShortcutPressed = false
        shortcutPressStartTime = nil
        self.activeRecordingShortcutAction = nil
        activeRecordingShortcutMode = nil
        activeShortcutCanCancelAccidentalStart = false
        activeShortcutIsDoubleTap = false
        activeShortcutStoppedHandsFree = false
        if shouldFinishHeldRecording {
            finishHeldRecording()
        }
    }

    func handleShortcutDown(
        action: ShortcutAction,
        eventTime: TimeInterval,
        mode: RecordingShortcutManager.Mode
    ) async {
        if isShortcutPressed, let activeAction = activeRecordingShortcutAction {
            guard !isShortcutHeld(activeAction) else {
                logDecision(action, phase: "down", result: "ignored-held-shortcut")
                return
            }
            // Let a fresh press take over the active recording.
            resetShortcutStates(for: [activeAction], preservingRecording: true)
        }

        if interruptedRecordingActions.removeValue(forKey: action) == eventTime {
            logDecision(action, phase: "down", result: "ignored-interrupted")
            return
        }

        if mode == .doubleTap && (!canHandleShortcutAction() || recordingState() == .starting) {
            logDecision(action, phase: "down", result: "ignored-engine-state")
            clearPendingDoubleTap(for: action)
            return
        }

        let wasHandsFreeRecording = isHandsFreeRecording
        stateRevision &+= 1
        isShortcutPressed = true
        let shortcut = canHandleShortcutAction() ? ShortcutStore.shortcut(for: action) : nil
        heldShortcut.withLock { $0 = shortcut }
        activeRecordingShortcutAction = action
        activeRecordingShortcutMode = mode
        activeShortcutIsDoubleTap = mode == .doubleTap
        activeShortcutCanCancelAccidentalStart = mode != .doubleTap && canCurrentShortcutPressCancelAccidentalStart
        activeShortcutStoppedHandsFree = false
        shortcutPressStartTime = eventTime

        switch mode {
        case .toggle:
            guard canHandleShortcutAction() else {
                logDecision(action, phase: "down", result: "ignored-engine-state", detail: "mode=toggle")
                return
            }
            logDecision(action, phase: "down", result: "toggle-recorder", detail: "mode=toggle")
            await toggleRecorderPanel()

        case .hybrid:
            if wasHandsFreeRecording {
                guard canHandleShortcutAction() else {
                    logDecision(action, phase: "recording", result: "ignored-engine-state")
                    return
                }
                activeShortcutStoppedHandsFree = true
                logDecision(action, phase: "down", result: "stop-hands-free", detail: "mode=\(mode.rawValue)")
                await toggleRecorderPanel()
                return
            }

            if !isRecorderVisible() {
                guard canHandleShortcutAction() else {
                    logDecision(action, phase: "recording", result: "ignored-engine-state")
                    return
                }
                logDecision(action, phase: "down", result: "start-recording", detail: "mode=\(mode.rawValue)")
                await toggleRecorderPanel()
            } else {
                logDecision(action, phase: "down", result: "wait-for-release", detail: "mode=\(mode.rawValue)")
            }

        case .pushToTalk:
            if !isRecorderVisible() {
                guard canHandleShortcutAction() else {
                    logDecision(action, phase: "recording", result: "ignored-engine-state")
                    return
                }
                logDecision(action, phase: "down", result: "start-recording", detail: "mode=pushToTalk")
                await toggleRecorderPanel()
            } else {
                logDecision(action, phase: "down", result: "recorder-already-visible", detail: "mode=pushToTalk")
            }

        case .doubleTap:
            break
        }
    }

    func handleShortcutUp(
        action: ShortcutAction,
        eventTime: TimeInterval,
        mode: RecordingShortcutManager.Mode
    ) async {
        guard isShortcutPressed, activeRecordingShortcutAction == action else {
            logDecision(action, phase: "up", result: "ignored-no-matching-press")
            return
        }
        let pressDuration = shortcutPressStartTime.map { max(0, eventTime - $0) } ?? 0
        let stoppedHandsFree = activeShortcutStoppedHandsFree
        heldShortcut.withLock { $0 = nil }
        shortcutPressStartTime = nil
        isShortcutPressed = false
        activeRecordingShortcutAction = nil
        activeRecordingShortcutMode = nil
        activeShortcutCanCancelAccidentalStart = false
        activeShortcutIsDoubleTap = false
        activeShortcutStoppedHandsFree = false

        switch mode {
        case .toggle:
            // Release clears the toggle shortcut's pressed state.
            logDecision(action, phase: "up", result: "toggle-release", detail: "mode=toggle")

        case .pushToTalk:
            if isRecorderVisible() {
                guard canHandleShortcutAction() else {
                    logDecision(action, phase: "recording", result: "ignored-engine-state")
                    return
                }
                logDecision(action, phase: "up", result: "stop-recording", detail: "mode=pushToTalk")
                await toggleRecorderPanel()
            } else {
                logDecision(action, phase: "up", result: "recorder-hidden", detail: "mode=pushToTalk")
            }

        case .hybrid:
            if stoppedHandsFree {
                logDecision(action, phase: "up", result: "hands-free-stopped", detail: "mode=hybrid duration=\(String(format: "%.3f", pressDuration))")
            } else if pressDuration >= hybridPressThreshold && recordingState() == .recording {
                guard canHandleShortcutAction() else {
                    logDecision(action, phase: "recording", result: "ignored-engine-state")
                    return
                }
                logDecision(action, phase: "up", result: "stop-recording", detail: "mode=hybrid duration=\(String(format: "%.3f", pressDuration))")
                await toggleRecorderPanel()
            } else if isActiveRecordingSession {
                logDecision(action, phase: "up", result: "hands-free", detail: "mode=hybrid duration=\(String(format: "%.3f", pressDuration))")
            } else {
                logDecision(action, phase: "up", result: "recorder-inactive", detail: "mode=hybrid duration=\(String(format: "%.3f", pressDuration))")
            }

        case .doubleTap:
            guard canHandleShortcutAction(), recordingState() != .starting else {
                logDecision(action, phase: "up", result: "ignored-engine-state", detail: "mode=doubleTap")
                clearPendingDoubleTap(for: action)
                break
            }
            if pressDuration < 0 || pressDuration > Self.doubleTapThreshold {
                logDecision(action, phase: "up", result: "ignored-tap-duration", detail: "duration=\(String(format: "%.3f", pressDuration))")
                pendingDoubleTapReleaseTimes.removeValue(forKey: action)
            } else if let firstRelease = pendingDoubleTapReleaseTimes.removeValue(forKey: action),
                eventTime - firstRelease >= 0,
                eventTime - firstRelease <= Self.doubleTapThreshold
            {
                logDecision(action, phase: "up", result: "double-tap-triggered", detail: "interval=\(String(format: "%.3f", eventTime - firstRelease))")
                await toggleRecorderPanel()
            } else {
                logDecision(action, phase: "up", result: "waiting-second-tap")
                pendingDoubleTapReleaseTimes[action] = eventTime
            }
        }
    }

    func handleInterruption(action: ShortcutAction, pressedAt: TimeInterval) async {
        guard isShortcutPressed, activeRecordingShortcutAction == action else {
            if canCurrentShortcutPressCancelAccidentalStart {
                interruptedRecordingActions[action] = pressedAt
                logDecision(action, phase: "interrupted", result: "queued-before-press")
            } else {
                logDecision(action, phase: "interrupted", result: "ignored-inactive")
            }
            return
        }

        guard shortcutPressStartTime == pressedAt else { return }

        if activeShortcutIsDoubleTap {
            heldShortcut.withLock { $0 = nil }
            logDecision(action, phase: "interrupted", result: "clear-double-tap")
            stateRevision &+= 1
            isShortcutPressed = false
            shortcutPressStartTime = nil
            activeRecordingShortcutAction = nil
            activeRecordingShortcutMode = nil
            activeShortcutCanCancelAccidentalStart = false
            activeShortcutIsDoubleTap = false
            activeShortcutStoppedHandsFree = false
            pendingDoubleTapReleaseTimes.removeValue(forKey: action)
            return
        }

        guard activeShortcutCanCancelAccidentalStart else {
            logDecision(action, phase: "interrupted", result: "ignored-existing-recording")
            return
        }

        logDecision(action, phase: "interrupted", result: "cancel-accidental-start")
        reset()
        await cancelRecording()
    }

    private func logDecision(_ action: ShortcutAction, phase: String, result: String, detail: String = "") {
        ShortcutDiagnostics.notice("decision action=\(action.storageName) phase=\(phase) result=\(result) state=\(recordingState()) visible=\(isRecorderVisible()) active=\(activeRecordingShortcutAction?.storageName ?? "none") \(detail)")
    }

    var diagnosticSummary: String {
        "pressed=\(isShortcutPressed) handsFree=\(isHandsFreeRecording) active=\(activeRecordingShortcutAction?.storageName ?? "none") pendingDoubleTaps=\(pendingDoubleTapReleaseTimes.keys.map(\.storageName).sorted().joined(separator: ","))"
    }

    private var canCurrentShortcutPressCancelAccidentalStart: Bool {
        !isRecorderVisible() && recordingState() == .idle
    }
}
