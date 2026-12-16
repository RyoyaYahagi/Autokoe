import AVFoundation
import AppKit
import Foundation
import SwiftData
import SwiftUI
import os

@MainActor
class VoiceInkEngine: NSObject, ObservableObject {
    @Published var recordingState: RecordingState = .idle {
        didSet {
            guard oldValue != recordingState else { return }
            ShortcutDiagnostics.notice("recording-state old=\(oldValue) new=\(recordingState) visible=\(recorderUIManager?.isRecorderPanelVisible ?? false) startID=\(activeRecordingStartID?.uuidString ?? "none")")
        }
    }
    @Published var shouldCancelRecording = false
    @Published var partialTranscript: String = ""
    @Published var transcriptionProgress: TranscriptionProgress? = nil
    var currentSession: TranscriptionSession?
    var activeRecordingStartID: UUID?
    var activeAutoStopID: UUID?
    private var savedCanceledAudioURL: URL?
    private var finishingRecorderCancellation = false
    var recordingSpeechGate: RecordingSpeechGate?
    var recordingGuardTask: Task<Void, Never>?
    var recordingStartedAt: Date?
    var recordingSleepObserver: NSObjectProtocol?
    var recordingScreenLockObserver: NSObjectProtocol?
    private var activePipelineTask: Task<Void, Never>?
    private var activePipelineTranscriptionID: UUID?
    private var canceledPipelineTranscriptionIDs = Set<UUID>()
    private var screenContextCaptureTask: Task<ScreenContextSnapshot?, Never>?

    let recorder = Recorder()
    var recordedFile: URL? = nil
    let recordingsDirectory: URL

    let transcriptionModelManager: TranscriptionModelManager
    weak var recorderUIManager: RecorderPanelPresenting?

    let modelContext: ModelContext
    internal let serviceRegistry: TranscriptionServiceRegistry
    private let pipeline: TranscriptionPipeline

    let logger = Logger(subsystem: "com.ryoyayahagi.autokoe", category: "VoiceInkEngine")

    init(
        modelContext: ModelContext,
        transcriptionModelManager: TranscriptionModelManager
    ) {
        self.modelContext = modelContext
        self.transcriptionModelManager = transcriptionModelManager
        self.recordingsDirectory = AppDirectories.recordings

        self.serviceRegistry = TranscriptionServiceRegistry(modelContext: modelContext)
        self.pipeline = TranscriptionPipeline(
            modelContext: modelContext,
            serviceRegistry: serviceRegistry
        )

        super.init()

        createRecordingsDirectoryIfNeeded()
        RecordingSpeechGate.preload()
    }

    private func createRecordingsDirectoryIfNeeded() {
        do {
            try FileManager.default.createDirectory(
                at: recordingsDirectory, withIntermediateDirectories: true, attributes: nil)
        } catch {
            logger.error("❌ Error creating recordings directory: \(error, privacy: .public)")
        }
    }

    // MARK: - Toggle Record

    func toggleRecord(sendAfterPaste: Bool = false) async {
        if recordingState == .starting {
            await cancelRecording()
            return
        }

        if recordingState == .recording {
            // Stopping the hardware suspends. Keep all inputs tied to this recording
            // before cancellation or a new recording can replace the shared state.
            let audioURL = recordedFile
            let session = currentSession
            let transcriptionConfiguration = currentTranscriptionConfiguration()
            let transcription = audioURL.map {
                makeRecordingTranscription(for: $0, text: "", duration: 0, transcriptionStatus: .pending)
            }
            let startedAt = recordingStartedAt
            cancelRecordingGuards()
            activeRecordingStartID = nil
            partialTranscript = ""
            transcriptionProgress = nil
            recordingState = .transcribing
            let stoppingGate = recordingSpeechGate
            let stoppingFile = recordedFile
            await recorder.stopRecording()
            guard await drainRecordingSpeechGateIfNeeded(stoppingGate: stoppingGate, stoppingFile: stoppingFile) else {
                if recordedFile == audioURL {
                    await resetStaleTranscribingStateIfNeeded()
                }
                return
            }

            guard recordedFile == audioURL else {
                session?.cancel()
                return
            }

            if let audioURL, let transcription {
                if !shouldCancelRecording {
                    let estimatedDuration = RecordingGuardPolicy.estimatedWavDurationSeconds(
                        at: audioURL,
                        fallbackElapsed: startedAt.map { Date().timeIntervalSince($0) } ?? 0
                    )
                    guard await confirmLongRecordingIfNeeded(at: audioURL, durationSeconds: estimatedDuration) else {
                        return
                    }
                    let screenContext = await resolveScreenContextSnapshot(timeoutNanoseconds: 200_000_000)
                    guard recordedFile == audioURL, recordingState == .transcribing, !shouldCancelRecording else {
                        // The cancellation owner has already dealt with the old file.
                        // Never register a stale pending row or finish a newer recording.
                        session?.cancel()
                        return
                    }
                    modelContext.insert(transcription)
                    do {
                        try modelContext.save()
                    } catch {
                        logger.error("Failed to save pending transcription: \(error, privacy: .public)")
                    }
                    NotificationCenter.default.post(name: .transcriptionCreated, object: transcription)
                    await runPipeline(
                        on: transcription,
                        audioURL: audioURL,
                        transcriptionConfiguration: transcriptionConfiguration,
                        session: session,
                        screenContext: screenContext,
                        sendAfterPaste: sendAfterPaste
                    )
                } else {
                    await finishActiveRecorderCancellation()
                }
            } else {
                cancelCurrentSession()
                if !shouldCancelRecording {
                    logger.error("❌ No recorded file found after stopping recording")
                }
                await cleanupResources()
                await resetStaleTranscribingStateIfNeeded()
            }
        } else {
            guard recordingState == .idle else {
                logger.notice("toggleRecord ignored: recordingState=\(String(describing: self.recordingState), privacy: .public)")
                return
            }
            activePipelineTranscriptionID = nil
            activeAutoStopID = nil
            savedCanceledAudioURL = nil
            shouldCancelRecording = false
            partialTranscript = ""

            let startID = UUID()
            let permanentURL = recordingsDirectory.appendingPathComponent("\(UUID().uuidString).wav")
            recordedFile = permanentURL
            activeRecordingStartID = startID
            recordingState = .starting

            requestRecordPermission { [self] granted in
                if granted {
                    Task { @MainActor [self] in
                        guard self.activeRecordingStartID == startID, !self.shouldCancelRecording else {
                            if self.activeRecordingStartID == startID {
                                await self.finishActiveRecorderCancellation()
                            }
                            return
                        }
                        guard await self.passesRecordingPreflight() else {
                            return
                        }
                        guard self.activeRecordingStartID == startID, !self.shouldCancelRecording else {
                            if self.activeRecordingStartID == startID {
                                await self.finishActiveRecorderCancellation()
                            }
                            return
                        }
                        guard self.recorderUIManager?.isRecorderPanelVisible ?? false else {
                            await self.cancelRecording()
                            return
                        }

                        do {
                            guard try await self.attachRecordingSpeechGate(
                                output: { _ in },
                                startID: startID,
                                onCancel: {}
                            ) else {
                                if self.activeRecordingStartID == startID {
                                    await self.finishActiveRecorderCancellation()
                                }
                                return
                            }

                            try await self.recorder.startRecording(toOutputFile: permanentURL)

                            guard self.activeRecordingStartID == startID,
                                self.recorderUIManager?.isRecorderPanelVisible ?? false,
                                !self.shouldCancelRecording
                            else {
                                ShortcutDiagnostics.notice("recording-start result=aborted startID=\(startID) currentStart=\(self.activeRecordingStartID == startID) visible=\(self.recorderUIManager?.isRecorderPanelVisible ?? false) cancelled=\(self.shouldCancelRecording)")
                                let shouldKeepRecordingFile = self.shouldCancelRecording
                                if self.activeRecordingStartID == startID || self.activeRecordingStartID == nil {
                                    await self.recorder.stopRecording()
                                }
                                if self.activeRecordingStartID == startID {
                                    if !shouldKeepRecordingFile {
                                        self.recordedFile = nil
                                    }
                                    self.recordingState = .idle
                                    self.activeRecordingStartID = nil
                                    self.shouldCancelRecording = false
                                    await self.cleanupResources()
                                    await self.recorderUIManager?.dismissRecorderPanel()
                                } else if self.activeRecordingStartID == nil && self.recordingState == .starting {
                                    self.recordingState = .idle
                                    self.shouldCancelRecording = false
                                    await self.cleanupResources()
                                    await self.recorderUIManager?.dismissRecorderPanel()
                                }
                                return
                            }

                            self.recordingState = .recording
                            self.startRecordingGuards(for: startID)
                            // Overlap cold worker boot (Python + HaaS + Horizon + warmup) with user speech.
                            LocalHaasRuntime.shared.prewarmIfReady()
                            self.startScreenContextCaptureIfEnabled()

                            // Only retire the previous paste session once recording has actually started.
                            if AutoLearnSettings.isEnabled {
                                await AutoLearnService.shared.recordingDidStart()
                            }
                        } catch {
                            self.logger.error("Recording failed to start: \(error, privacy: .public)")
                            let audioFailure = self.recordingAudioFailure(for: error)
                            if audioFailure == nil {
                                await self.recorder.stopRecording()
                            }
                            self.cancelCurrentSession()
                            if let recordedFile = self.recordedFile {
                                try? FileManager.default.removeItem(at: recordedFile)
                            }
                            self.recordingState = .idle
                            self.recordedFile = nil
                            self.activeRecordingStartID = nil
                            await self.cleanupResources()
                            if let failure = audioFailure {
                                NotificationManager.shared.showNotification(
                                    title: failure.title,
                                    type: .error,
                                    duration: 7.0,
                                    actionButton: (failure.actionLabel, failure.action)
                                )
                            } else {
                                NotificationManager.shared.showNotification(
                                    title: String(localized: "Recording failed to start"), type: .error)
                            }
                            await self.recorderUIManager?.dismissRecorderPanel()
                        }
                    }
                } else {
                    if activeRecordingStartID == startID {
                        activeRecordingStartID = nil
                        recordedFile = nil
                        recordingState = .idle
                    }
                    logger.error("Recording permission denied")
                }
            }
        }
    }

    private func requestRecordPermission(response: @escaping (Bool) -> Void) {
        response(true)
    }

    func currentTranscriptionConfiguration() -> TranscriptionRuntimeConfiguration? {
        guard let model = transcriptionModelManager.currentTranscriptionModel else {
            return nil
        }
        let language = UserDefaults.standard.string(forKey: "SelectedLanguage") ?? "ja"
        return TranscriptionRuntimeConfiguration(model: model, requestContext: TranscriptionRequestContext(language: language, prompt: nil))
    }

    @MainActor
    private func passesRecordingPreflight() async -> Bool {
        if transcriptionModelManager.currentTranscriptionModel == nil {
            await failRecordingPreflight(
                title: String(localized: "No transcription model selected"),
                actionLabel: String(localized: "Open Settings"),
                action: {
                    SettingsNavigation.shared.open(.transcription)
                }
            )
            return false
        }

        if !LocalHaasRuntime.shared.isReady {
            await LocalHaasRuntime.shared.refreshStatus()
        }
        if !LocalHaasRuntime.shared.isReady {
            await failRecordingPreflight(
                title: String(localized: "Local transcription model is not ready. Open Settings to download it."),
                actionLabel: String(localized: "Open Settings"),
                action: {
                    SettingsNavigation.shared.open(.transcription)
                }
            )
            return false
        }

        return true
    }

    @MainActor
    private func failRecordingPreflight(
        title: String,
        actionLabel: String,
        action: @escaping () -> Void
    ) async {
        logger.error("❌ Recording preflight failed: \(title, privacy: .public)")
        activeRecordingStartID = nil
        recordedFile = nil
        recordingState = .idle
        NotificationManager.shared.showNotification(
            title: title,
            type: .error,
            duration: 7.0,
            actionButton: (actionLabel, action)
        )
        await recorderUIManager?.dismissRecorderPanel()
    }

    // Retained for VoiceInkEngine+Fork.swift compatibility.
    func clearActiveRecordingContext() {
        screenContextCaptureTask?.cancel()
        screenContextCaptureTask = nil
    }

    private func startScreenContextCaptureIfEnabled() {
        clearActiveRecordingContext()
        guard ScreenContextSettings.isEnabled() else { return }
        let allowOCR = ScreenContextSettings.isOCRFallbackEnabled()
        screenContextCaptureTask = Task {
            await ScreenContextCaptureService.shared.captureCurrentContext(allowOCRFallback: allowOCR)
        }
    }

    private func resolveScreenContextSnapshot(timeoutNanoseconds: UInt64) async -> ScreenContextSnapshot? {
        guard let task = screenContextCaptureTask else { return nil }
        screenContextCaptureTask = nil
        return await ScreenContextAsyncTimeout.run(
            nanoseconds: timeoutNanoseconds,
            onTimeout: { task.cancel() }
        ) {
            await task.value
        }
    }

    // MARK: - Pipeline Dispatch

    private func resetStaleTranscribingStateIfNeeded() async {
        guard activeRecordingStartID == nil, activePipelineTranscriptionID == nil, recordingState != .idle else { return }
        transcriptionProgress = nil
        recordingState = .idle
        await recorderUIManager?.dismissRecorderPanel()
    }

    func runPipeline(
        on transcription: Transcription,
        audioURL: URL,
        transcriptionConfiguration: TranscriptionRuntimeConfiguration?,
        session: TranscriptionSession?,
        screenContext: ScreenContextSnapshot? = nil,
        sendAfterPaste: Bool
    ) async {
        guard let transcriptionConfiguration else {
            transcription.text = String(localized: "Transcription Failed: No model selected")
            transcription.transcriptionStatus = TranscriptionStatus.failed.rawValue
            do {
                try modelContext.save()
            } catch {
                logger.error("Failed to save failed transcription: \(error, privacy: .public)")
            }
            await resetStaleTranscribingStateIfNeeded()
            return
        }

        let transcriptionID = transcription.id
        activePipelineTranscriptionID = transcriptionID
        let shouldCancel = { [weak self] in
            guard let self else { return false }
            return self.canceledPipelineTranscriptionIDs.contains(transcriptionID)
                || (self.activePipelineTranscriptionID == transcriptionID && self.shouldCancelRecording)
        }

        let vocabulary = CustomVocabularyService.shared.loadSavedVocabulary(from: modelContext)

        let pipelineTask = Task { @MainActor [self] in
            await self.pipeline.run(
                transcription: transcription,
                audioURL: audioURL,
                transcriptionConfiguration: transcriptionConfiguration,
                session: session,
                vocabulary: vocabulary,
                screenContext: screenContext,
                sendAfterPaste: sendAfterPaste,
                onStateChange: { [weak self] state in
                    guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                    self.recordingState = state
                    if state != .transcribing {
                        self.transcriptionProgress = nil
                    }
                },
                onProgress: { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                        self.transcriptionProgress = progress
                    }
                },
                shouldCancel: shouldCancel,
                onCancel: { [weak self, session] in
                    guard let self else { return }
                    self.cancelPipelineSession(transcriptionID: transcriptionID, session: session)
                },
                onDismiss: { [weak self] in
                    guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                    await self.recorderUIManager?.dismissRecorderPanel()
                }
            )
        }
        activePipelineTask = pipelineTask
        await pipelineTask.value

        defer {
            if activePipelineTranscriptionID == transcriptionID {
                activePipelineTask = nil
            }
            canceledPipelineTranscriptionIDs.remove(transcriptionID)
        }

        guard activePipelineTranscriptionID == transcriptionID else { return }
        await cleanupResources()
        guard activePipelineTranscriptionID == transcriptionID else { return }

        activePipelineTask = nil
        activePipelineTranscriptionID = nil
        transcriptionProgress = nil
        currentSession = nil
        recordedFile = nil
        shouldCancelRecording = false

        if recordingState == .transcribing || recordingState == .enhancing || recordingState == .busy {
            recordingState = .idle
        }
    }

    // MARK: - Cancellation

    func cancelRecording() async {
        guard !finishingRecorderCancellation else { return }
        activeAutoStopID = nil
        switch recordingState {
        case .starting, .recording:
            requestRecordingCancellation()
            await finishActiveRecorderCancellation()
        case .transcribing, .enhancing:
            requestRecordingCancellation()
            if activePipelineTranscriptionID == nil {
                // Stop/VAD is still draining; no pipeline exists to own cancellation cleanup.
                await finishActiveRecorderCancellation()
            } else {
                activePipelineTranscriptionID = nil
                partialTranscript = ""
                transcriptionProgress = nil
                shouldCancelRecording = false
                recordingState = .idle
            }
        case .idle, .busy:
            if activePipelineTranscriptionID != nil {
                requestRecordingCancellation()
                activePipelineTranscriptionID = nil
            }
            partialTranscript = ""
            transcriptionProgress = nil
            shouldCancelRecording = false
            recordingState = .idle
        }
    }

    func resetRecordingSession() async {
        activeAutoStopID = nil
        activePipelineTask?.cancel()
        activePipelineTask = nil
        cancelCurrentSession()
        activeRecordingStartID = nil
        activePipelineTranscriptionID = nil
        canceledPipelineTranscriptionIDs.removeAll()
        shouldCancelRecording = false
        partialTranscript = ""
        await recorder.stopRecording()
        recordedFile = nil
        recordingState = .idle
        await cleanupResources()
    }

    private func requestRecordingCancellation() {
        shouldCancelRecording = true

        if (recordingState == .transcribing || recordingState == .enhancing),
            let activePipelineTranscriptionID
        {
            canceledPipelineTranscriptionIDs.insert(activePipelineTranscriptionID)
        }

        activePipelineTask?.cancel()
        cancelCurrentSession()
    }

    private func finishActiveRecorderCancellation() async {
        guard !finishingRecorderCancellation else { return }
        finishingRecorderCancellation = true
        defer { finishingRecorderCancellation = false }
        activeAutoStopID = nil
        activeRecordingStartID = nil
        await recorder.stopRecording()
        await saveCanceledRecording()
        recordedFile = nil
        partialTranscript = ""
        await cleanupResources()
        await recorderUIManager?.dismissRecorderPanel()
        shouldCancelRecording = false
        recordingState = .idle
    }

    private func saveCanceledRecording() async {
        guard let recordedFile else { return }

        let transcription = makeRecordingTranscription(
            for: recordedFile,
            text: Transcription.canceledTranscriptionText,
            duration: 0,
            transcriptionStatus: .canceled
        )
        await saveCanceledRecording(transcription)
    }

    func saveCanceledRecording(
        _ transcription: Transcription,
        onlyIf isCurrent: @MainActor () -> Bool = { true }
    ) async {
        guard isCurrent(), let audioFileURL = transcription.audioFileURL,
            let audioURL = URL(string: audioFileURL), savedCanceledAudioURL != audioURL,
            FileManager.default.fileExists(atPath: audioURL.path)
        else { return }

        let duration = await AudioFileMetadata.duration(for: audioURL)
        // A stop can have saved this clip while another request was reading its
        // metadata. Add one history item, not a second one on cancellation.
        guard isCurrent(), savedCanceledAudioURL != audioURL,
            FileManager.default.fileExists(atPath: audioURL.path) else { return }
        transcription.markAsCanceledTranscription(duration: duration)

        modelContext.insert(transcription)

        do {
            try modelContext.save()
            savedCanceledAudioURL = audioURL
            NotificationCenter.default.post(name: .transcriptionCreated, object: transcription)
        } catch {
            logger.error("Failed to save canceled recording: \(error, privacy: .public)")
        }
    }

    func makeRecordingTranscription(
        for audioURL: URL,
        text: String,
        duration: TimeInterval,
        transcriptionStatus: TranscriptionStatus
    ) -> Transcription {
        Transcription(
            text: text,
            duration: duration,
            audioFileURL: audioURL.absoluteString,
            transcriptionModelName: transcriptionModelManager.currentTranscriptionModel?.displayName,
            transcriptionStatus: transcriptionStatus
        )
    }

    // MARK: - Resource Cleanup

    private func cancelPipelineSession(transcriptionID: UUID, session: TranscriptionSession?) {
        session?.cancel()

        guard activePipelineTranscriptionID == transcriptionID else {
            logger.notice("Skipping stale pipeline cleanup")
            return
        }

        currentSession = nil
    }

    func cancelCurrentSession() {
        cancelRecordingGuards()
        cancelRecordingSpeechGate()
        currentSession?.cancel()
        currentSession = nil
    }

    func cleanupResources() async {
        recorder.onAudioChunk = nil
        cancelRecordingGuards()
        cancelRecordingSpeechGate()
        logger.notice("cleanupResources: releasing model resources")
        clearActiveRecordingContext()
        activeRecordingStartID = nil
        await serviceRegistry.cleanup()
        logger.notice("cleanupResources: completed")
    }
}

enum AudioFileMetadata {
    static func duration(for url: URL) async -> TimeInterval {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return 0 }
        let seconds = CMTimeGetSeconds(duration)
        return seconds.isFinite ? seconds : 0
    }
}
