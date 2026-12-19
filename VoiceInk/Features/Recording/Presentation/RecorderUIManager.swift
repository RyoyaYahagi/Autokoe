import AppKit
import Combine
import Foundation
import SwiftUI
import os

enum RecorderPanelStyle: String, CaseIterable, Identifiable {
    case notch
    case mini

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .notch:
            return String(localized: "Notch")
        case .mini:
            return String(localized: "Mini")
        }
    }

    static var stored: RecorderPanelStyle {
        let rawValue = UserDefaults.standard.string(forKey: "RecorderType") ?? RecorderPanelStyle.mini.rawValue
        return RecorderPanelStyle(rawValue: rawValue) ?? .mini
    }
}

@MainActor
protocol RecorderPanelPresenting: AnyObject {
    var isRecorderPanelVisible: Bool { get }
    func dismissRecorderPanel() async
}

@MainActor
class RecorderUIManager: ObservableObject, RecorderPanelPresenting {
    @Published var recorderPanelStyle: RecorderPanelStyle = .stored {
        didSet {
            guard oldValue != recorderPanelStyle else { return }
            rebuildVisiblePanel(previousStyle: oldValue)
            UserDefaults.standard.set(recorderPanelStyle.rawValue, forKey: "RecorderType")
        }
    }

    var recorderType: String {
        get { recorderPanelStyle.rawValue }
        set { recorderPanelStyle = RecorderPanelStyle(rawValue: newValue) ?? .mini }
    }

    @Published var isRecorderPanelVisible = false {
        didSet {
            guard oldValue != isRecorderPanelVisible else { return }
            recorderPresentationID = UUID()

            if isRecorderPanelVisible {
                recorderScreenSelection.reset()
                showRecorderPanel()
            } else {
                hideRecorderPanel()
            }
        }
    }

    private var notchWindowManager: NotchWindowManager?
    private var miniWindowManager: MiniWindowManager?
    private var panelInvalidationTask: Task<Void, Never>?
    private var didSetupNotifications = false
    private var lifecycleCancellable: AnyCancellable?
    private var panelPhaseCancellable: AnyCancellable?
    private var recorderPresentationID = UUID()
    private var recorderScreenSelection = RecorderScreenSelection()

    private weak var engine: VoiceInkEngine?
    private var recorder: Recorder?

    private let logger = Logger(subsystem: "com.ryoyayahagi.autokoe", category: "RecorderUIManager")

    init() {}

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Call after VoiceInkEngine is created to break the circular init dependency.
    func configure(engine: VoiceInkEngine, recorder: Recorder) {
        self.engine = engine
        self.recorder = recorder
        panelPhaseCancellable = engine.$recordingState.removeDuplicates().sink { [weak self] phase in
            Task { @MainActor [weak self] in
                guard let self, self.engine?.recordingState == phase else { return }
                if phase == .recording {
                    if self.isRecorderPanelVisible { self.showRecorderPanel() }
                } else {
                    // Keep the logical session intact while no physical panel
                    // is needed: start, cancellation, recognition, and cleanup.
                    self.hideRecorderPanel()
                }
            }
        }
        setupNotifications()
    }

    // MARK: - Recorder Panel Management

    private func showRecorderPanel() {
        guard let engine = engine, let recorder = recorder,
            engine.recordingState == .recording else { return }
        let screen = recorderScreenSelection.resolve()

        let shown: Bool

        switch recorderPanelStyle {
        case .notch:
            if notchWindowManager == nil {
                notchWindowManager = NotchWindowManager(
                    engine: engine,
                    recorder: recorder,
                    onRecordButtonTapped: { [weak self] in
                        Task { @MainActor in
                            await self?.toggleRecorderPanel()
                        }
                    }
                )
            }
            shown = notchWindowManager?.show(on: screen) ?? false
        case .mini:
            if miniWindowManager == nil {
                miniWindowManager = MiniWindowManager(
                    engine: engine,
                    recorder: recorder,
                    onRecordButtonTapped: { [weak self] in
                        Task { @MainActor in
                            await self?.toggleRecorderPanel()
                        }
                    }
                )
            }
            shown = miniWindowManager?.show(on: screen) ?? false
        }

        if shown {
            logger.notice("Showed recorder panel style=\(self.recorderPanelStyle.rawValue, privacy: .public)")
        } else {
            logger.error("Recorder panel could not be shown style=\(self.recorderPanelStyle.rawValue, privacy: .public) screens=\(NSScreen.screens.count, privacy: .public)")
            if isRecorderPanelVisible {
                isRecorderPanelVisible = false
            }
        }
    }

    private func hideRecorderPanel() {
        recorderScreenSelection.reset()
        logger.debug("Hiding recorder panel style=\(self.recorderPanelStyle.rawValue, privacy: .public)")
        switch recorderPanelStyle {
        case .notch:
            notchWindowManager?.hide()
        case .mini:
            miniWindowManager?.hide()
        }
    }

    // MARK: - Panel Invalidation

    private func invalidatePanels(reason: String) {
        panelInvalidationTask?.cancel()
        panelInvalidationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            self.applyPanelInvalidation(reason: reason)
        }
    }

    private func applyPanelInvalidation(reason: String) {
        guard isRecorderPanelVisible else {
            logger.notice("Discarding idle recorder panels (\(reason, privacy: .public))")
            notchWindowManager?.destroyWindow()
            notchWindowManager = nil
            miniWindowManager?.destroyWindow()
            miniWindowManager = nil
            return
        }

        logger.notice("Repositioning visible recorder panel (\(reason, privacy: .public))")
        showRecorderPanel()
    }

    private func rebuildVisiblePanel(previousStyle: RecorderPanelStyle) {
        guard isRecorderPanelVisible else { return }

        switch previousStyle {
        case .notch:
            notchWindowManager?.destroyWindow()
            notchWindowManager = nil
        case .mini:
            miniWindowManager?.destroyWindow()
            miniWindowManager = nil
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard self.isRecorderPanelVisible else { return }
            self.showRecorderPanel()
        }
    }

    // MARK: - Recorder Panel Management

    func toggleRecorderPanel() async {
        guard let engine = engine else {
            ShortcutDiagnostics.error("recorder-toggle result=rejected reason=engine-unavailable")
            return
        }
        ShortcutDiagnostics.notice("recorder-toggle state=\(engine.recordingState) visible=\(isRecorderPanelVisible)")

        if isRecorderPanelVisible {
            switch engine.recordingState {
            case .recording:
                await engine.toggleRecord()
            case .starting, .transcribing, .enhancing:
                await cancelRecording()
            case .idle, .busy:
                await dismissRecorderPanel()
            }
        } else {
            // パネル非表示時に処理中パイプラインを上書き開始しないよう .idle のみ許可する。
            guard engine.recordingState.allowsStartingRecordingWhenPanelHidden else {
                ShortcutDiagnostics.notice("recorder-toggle result=ignored reason=engine-not-idle state=\(engine.recordingState)")
                return
            }
            SoundManager.shared.playStartSound()
            isRecorderPanelVisible = true
            await engine.toggleRecord()
        }
    }

    func finishRecordingAndSend() async {
        guard isRecorderPanelVisible, let engine, engine.recordingState == .recording else {
            ShortcutDiagnostics.notice("finish-and-send result=ignored visible=\(isRecorderPanelVisible) state=\(engine.map { String(describing: $0.recordingState) } ?? "unavailable")")
            return
        }
        await engine.toggleRecord(sendAfterPaste: true)
    }

    func finishHeldShortcutRecording() {
        guard isRecorderPanelVisible, let engine,
            let recordingStartID = engine.activeRecordingStartID
        else { return }
        let presentationID = recorderPresentationID

        Task { @MainActor [weak self, weak engine] in
            guard let self, let engine,
                self.isRecorderPanelVisible,
                self.recorderPresentationID == presentationID,
                engine.activeRecordingStartID == recordingStartID
            else {
                ShortcutDiagnostics.notice("held-recording result=dropped reason=recording-or-panel-changed")
                return
            }

            switch engine.recordingState {
            case .recording:
                await engine.toggleRecord()
            case .idle, .starting:
                await self.cancelRecording()
            case .transcribing, .enhancing, .busy:
                break
            }
        }
    }

    var isActivelyRecording: Bool {
        isRecorderPanelVisible && engine?.recordingState == .recording
    }

    var recordingStatePublisher: AnyPublisher<RecordingState, Never>? {
        engine?.$recordingState.eraseToAnyPublisher()
    }

    func dismissRecorderPanel() async {
        guard engine != nil else { return }

        // isRecorderPanelVisible の didSet が hideRecorderPanel() を呼ぶため二重閉鎖を防ぐ。
        if isRecorderPanelVisible {
            isRecorderPanelVisible = false
        } else {
            hideRecorderPanel()
        }
    }

    func resetOnLaunch() async {
        guard let engine = engine else { return }
        logger.notice("Resetting recording state on launch")
        await engine.resetRecordingSession()
        if isRecorderPanelVisible {
            isRecorderPanelVisible = false
        } else {
            hideRecorderPanel()
        }
    }

    func cancelRecording() async {
        guard let engine = engine else { return }
        let presentationID = recorderPresentationID
        await engine.cancelRecording()
        guard recorderPresentationID == presentationID, engine.recordingState == .idle else { return }
        await dismissRecorderPanel()
    }

    // MARK: - Notification Handling

    private func setupNotifications() {
        guard !didSetupNotifications else { return }
        didSetupNotifications = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleToggleRecorderPanelNotification),
            name: .toggleRecorderPanel,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDismissRecorderPanelNotification),
            name: .dismissRecorderPanel,
            object: nil
        )
        lifecycleCancellable = LifecycleObserver.shared.publisher(
            for: [.systemDidWake, .displaysDidWake, .screenConfigurationChanged]
        ).sink { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                switch event {
                case .systemDidWake:
                    self.invalidatePanels(reason: "system wake")
                case .displaysDidWake:
                    self.invalidatePanels(reason: "displays wake")
                case .screenConfigurationChanged:
                    self.invalidatePanels(reason: "screen parameters changed")
                default:
                    break
                }
            }
        }
    }

    @objc public func handleToggleRecorderPanelNotification() {
        Task {
            await toggleRecorderPanel()
        }
    }

    @objc public func handleDismissRecorderPanelNotification() {
        Task {
            switch engine?.recordingState {
            case .starting, .recording, .transcribing, .enhancing:
                await cancelRecording()
            case .idle, .busy, nil:
                await dismissRecorderPanel()
            }
        }
    }
}
