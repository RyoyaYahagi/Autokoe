import AppKit
import Carbon.HIToolbox
import Combine
import Foundation

@MainActor
final class RecorderPanelShortcutManager: ObservableObject {
    private var recorderUIManager: RecorderUIManager
    private var visibilityTask: Task<Void, Never>?
    private var shortcutChangeObserver: NSObjectProtocol?
    private var settingsChangeObserver: NSObjectProtocol?
    private var recordingStateCancellable: AnyCancellable?
    private var observedSendKey: FinishAndSendKey
    private let visibleRecorderMonitor: ShortcutMonitor
    private var registrationCache = RecorderPanelRegistrationCache()

    // Double-tap Escape handling
    private var firstEscapePressTime: Date? = nil
    private let escapeDoublePressThreshold: TimeInterval = 1.5
    private var escapeTimeoutTask: Task<Void, Never>?
    private var activeEscapePressID: UUID?
    private var isEscapeConfirmationHintVisible = false

    private static let escapeConfirmationHintShownKey = "hasShownEscapeCancelConfirmationHint"

    static func resetEscapeConfirmationHint() {
        UserDefaults.standard.removeObject(forKey: escapeConfirmationHintShownKey)
    }

    init(
        recorderUIManager: RecorderUIManager,
        heldRecordingShortcut: @escaping @Sendable () -> Shortcut? = { nil }
    ) {
        self.recorderUIManager = recorderUIManager
        self.visibleRecorderMonitor = ShortcutMonitor(owner: "recorder-panel", heldRecordingShortcut: heldRecordingShortcut)
        self.observedSendKey = FinishAndSendSettings.selectedKey
        setupShortcutChangeObserver()
        settingsChangeObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let sendKey = FinishAndSendSettings.selectedKey
                guard sendKey != self.observedSendKey else { return }
                self.observedSendKey = sendKey
                self.refreshVisibleShortcuts(reason: "send-key-changed")
            }
        }
        setupVisibilityObserver()
        recordingStateCancellable = recorderUIManager.recordingStatePublisher?.sink { [weak self] state in
            Task { @MainActor in self?.refreshVisibleShortcuts(reason: "recording-state.\(state)") }
        }
    }

    private func setupShortcutChangeObserver() {
        shortcutChangeObserver = NotificationCenter.default.addObserver(
            forName: ShortcutStore.shortcutDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let action = notification.object as? ShortcutAction else {
                return
            }

            // Any shortcut can reserve a cancellation chord.
            Task { @MainActor in
                if action == .cancelRecorder {
                    self?.resetEscapeState()
                }
                self?.refreshVisibleShortcuts(reason: "store-change.\(action.storageName)")
            }
        }
    }

    private func setupVisibilityObserver() {
        let visibilityChanges = recorderUIManager.$isRecorderPanelVisible.values
        visibilityTask = Task { @MainActor [weak self] in
            for await isVisible in visibilityChanges {
                guard let self else { return }
                if isVisible {
                    self.refreshVisibleShortcuts(reason: "panel-visible")
                } else {
                    self.stopVisibleMonitorIfNeeded(reason: "panel-hidden")
                    self.resetEscapeState()
                }
            }
        }
    }

    private func resetEscapeState() {
        firstEscapePressTime = nil
        activeEscapePressID = nil
        escapeTimeoutTask?.cancel()
        escapeTimeoutTask = nil

        if isEscapeConfirmationHintVisible {
            isEscapeConfirmationHintVisible = false
            NotificationManager.shared.dismissNotification()
        }
    }

    private func stopVisibleMonitorIfNeeded(reason: String) {
        guard registrationCache.lastRegistered != nil else { return }
        visibleRecorderMonitor.stop(reason: reason)
        registrationCache.clear()
    }

    private func refreshVisibleShortcuts(reason: String) {
        guard recorderUIManager.isRecorderPanelVisible else {
            stopVisibleMonitorIfNeeded(reason: "panel-hidden")
            resetEscapeState()
            return
        }

        var shortcuts = ShortcutStore.shortcuts(for: ShortcutAction.recorderPanelStoredActions)

        if ShortcutStore.shortcut(for: .cancelRecorder) == nil {
            shortcuts[.recorderPanelEscape] = .key(keyCode: UInt16(kVK_Escape), modifierFlags: [])
        }

        if FinishAndSendSettings.selectedKey.isEnabled && recorderUIManager.isActivelyRecording {
            shortcuts[.recorderPanelReturn] = .key(keyCode: UInt16(kVK_Return), modifierFlags: [])
        }

        // Exact assignments take priority over cancellation with recording modifiers.
        let reservedActions = [ShortcutAction.primaryRecording, .secondaryRecording]
            + ShortcutAction.globalUtilityActions
        let reservedShortcuts = Array(ShortcutStore.shortcuts(for: reservedActions).values)
            + shortcuts.filter { $0.key != .cancelRecorder && $0.key != .recorderPanelEscape }.map(\.value)

        let candidate = RecorderPanelShortcutRegistration(
            shortcuts: shortcuts,
            reservedShortcuts: Set(reservedShortcuts)
        )
        // Skip synchronous tap-thread re-registration when state changes do not alter bindings.
        guard registrationCache.needsRegistration(for: candidate) else { return }

        let started = visibleRecorderMonitor.start(
            shortcuts: shortcuts,
            reservedShortcuts: reservedShortcuts,
            onShortcutDown: { [weak self] action, _ in
                await self?.handleRecorderPanelShortcut(action)
            },
            onShortcutUp: { _, _ in },
            reason: reason
        )
        registrationCache.recordRegistered(started ? candidate : nil)
    }

    private func handleRecorderPanelShortcut(_ action: ShortcutAction) async {
        guard recorderUIManager.isRecorderPanelVisible else {
            ShortcutDiagnostics.notice("panel action=\(action.storageName) result=ignored reason=panel-hidden")
            return
        }

        switch action {
        case .cancelRecorder:
            guard ShortcutStore.shortcut(for: .cancelRecorder) != nil else {
                ShortcutDiagnostics.notice("panel action=cancelRecorder result=ignored reason=shortcut-cleared")
                return
            }
            ShortcutDiagnostics.notice("panel action=cancelRecorder result=cancel-requested")
            await recorderUIManager.cancelRecording()
        case .recorderPanelEscape:
            await handleEscapeShortcut()
        case .recorderPanelReturn:
            if FinishAndSendSettings.selectedKey.isEnabled {
                ShortcutDiagnostics.notice("panel action=recorderPanelReturn result=finish-and-send-requested")
                await recorderUIManager.finishRecordingAndSend()
            } else {
                ShortcutDiagnostics.notice("panel action=recorderPanelReturn result=ignored reason=send-key-disabled")
            }
        default:
            break
        }
    }

    private func handleEscapeShortcut() async {
        guard ShortcutStore.shortcut(for: .cancelRecorder) == nil else {
            ShortcutDiagnostics.notice("panel action=recorderPanelEscape result=ignored reason=custom-cancel-shortcut")
            return
        }

        let now = Date()
        if let firstTime = firstEscapePressTime,
            now.timeIntervalSince(firstTime) <= escapeDoublePressThreshold
        {
            ShortcutDiagnostics.notice("panel action=recorderPanelEscape result=cancel-confirmed")
            resetEscapeState()
            await recorderUIManager.cancelRecording()
            return
        }

        ShortcutDiagnostics.notice("panel action=recorderPanelEscape result=waiting-confirmation")
        let escapePressID = UUID()
        firstEscapePressTime = now
        activeEscapePressID = escapePressID
        showEscapeConfirmationHintIfNeeded()
        escapeTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(
                    nanoseconds: UInt64((self?.escapeDoublePressThreshold ?? 1.5) * 1_000_000_000)
                )
            } catch {
                return
            }

            await MainActor.run {
                guard self?.activeEscapePressID == escapePressID else { return }
                self?.firstEscapePressTime = nil
                self?.activeEscapePressID = nil
                self?.escapeTimeoutTask = nil
                self?.isEscapeConfirmationHintVisible = false
            }
        }
    }

    private func showEscapeConfirmationHintIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.escapeConfirmationHintShownKey) else { return }

        defaults.set(true, forKey: Self.escapeConfirmationHintShownKey)
        isEscapeConfirmationHintVisible = true
        NotificationManager.shared.showNotification(
            title: String(localized: "Press Esc again to cancel"),
            type: .info,
            duration: escapeDoublePressThreshold
        )
    }

    isolated deinit {
        if let shortcutChangeObserver {
            NotificationCenter.default.removeObserver(shortcutChangeObserver)
        }
        if let settingsChangeObserver {
            NotificationCenter.default.removeObserver(settingsChangeObserver)
        }

        visibilityTask?.cancel()
        recordingStateCancellable?.cancel()
        visibleRecorderMonitor.stop(reason: "deinit")
        registrationCache.clear()
        resetEscapeState()
    }
}
