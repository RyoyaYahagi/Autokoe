import AppKit
import Foundation
import os

// 上流の VoiceInkEngine.swift との競合を減らすため、ローカル音声ゲート連携・無音破棄・長時間録音ガードを分離する。
extension VoiceInkEngine {
    enum LongRecordingDisposition {
        case discard
        case transcribeChunked
    }

    /// 録音開始前にローカル音声ゲートを組み立て、途中でキャンセルされていれば破棄して false を返す。
    func attachRecordingSpeechGate(
        output: @escaping (Data) -> Void,
        startID: UUID,
        onCancel: () -> Void
    ) async throws -> Bool {
        recordingState = .starting
        let silenceTimeout = RecordingGuardSettings.maxSilenceDuration()
        let silenceCallback: (@Sendable (Bool) -> Void)?
        if silenceTimeout > 0 {
            silenceCallback = { [weak self] hadSpeech in
                let engine = self
                _ = Task<Void, Never> { @MainActor in
                    await engine?.handleAutoStopRecording(
                        reason: .silenceTimeout,
                        startID: startID,
                        hadSpeech: hadSpeech
                    )
                }
            }
        } else {
            silenceCallback = nil
        }
        let speechGate = try await RecordingSpeechGate.create(
            output: output,
            silenceTimeoutDuration: silenceTimeout > 0 ? silenceTimeout : nil,
            onSilenceTimeout: silenceCallback
        )
        guard activeRecordingStartID == startID, !shouldCancelRecording else {
            onCancel()
            speechGate.cancel()
            return false
        }
        recordingSpeechGate = speechGate
        recorder.onAudioChunk = speechGate.receive
        return true
    }

    /// 録音開始後に上限時間タイマーとスリープ/画面ロック監視を有効化する。通常の短時間録音では終了時に即キャンセルされる。
    func startRecordingGuards(for startID: UUID) {
        cancelRecordingGuards()
        recordingStartedAt = Date()

        let maxDuration = RecordingGuardSettings.maxRecordingDuration()
        if maxDuration > 0 {
            recordingGuardTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .seconds(maxDuration))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                await self.handleAutoStopRecording(
                    reason: .maxDurationReached,
                    startID: startID,
                    hadSpeech: nil
                )
            }
        }

        recordingSleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.handleAutoStopRecording(
                    reason: .systemSleepOrLock,
                    startID: startID,
                    hadSpeech: nil
                )
            }
        }

        recordingScreenLockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.handleAutoStopRecording(
                    reason: .systemSleepOrLock,
                    startID: startID,
                    hadSpeech: nil
                )
            }
        }
    }

    func cancelRecordingGuards() {
        recordingGuardTask?.cancel()
        recordingGuardTask = nil
        if let observer = recordingSleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            recordingSleepObserver = nil
        }
        if let observer = recordingScreenLockObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            recordingScreenLockObserver = nil
        }
        recordingStartedAt = nil
    }

    /// 録音停止後にローカル VAD の判定完了を待ち、無音または失敗時は録音を破棄して false を返す。
    func drainRecordingSpeechGateIfNeeded(
        stoppingGate: RecordingSpeechGate?,
        stoppingFile: URL?
    ) async -> Bool {
        guard recordingSpeechGate === stoppingGate, recordedFile == stoppingFile,
            recordingState == .transcribing, !shouldCancelRecording else { return false }

        // 発話がない録音を文字起こしへ送らないよう、ローカル VAD だけで判定する。
        if !shouldCancelRecording, let recordedFile, let gate = recordingSpeechGate {
            do {
                let hasSpeech = try await gate.finish()
                guard recordingSpeechGate === gate, self.recordedFile == recordedFile,
                    recordingState == .transcribing, !shouldCancelRecording else { return false }
                if !hasSpeech {
                    await finishSilentRecording(at: recordedFile)
                    return false
                }
            } catch {
                guard recordingSpeechGate === gate, self.recordedFile == recordedFile,
                    recordingState == .transcribing, !shouldCancelRecording else { return false }
                logger.error("Local speech detection failed: \(error, privacy: .public)")
                NotificationManager.shared.showNotification(
                    title: "音声の検出に失敗しました。もう一度録音してください。",
                    type: .error, duration: 7.0
                )
                await finishSilentRecording(at: recordedFile)
                return false
            }
        }
        return true
    }

    /// 手動停止時に長すぎる録音であれば分割文字起こしするか破棄するか確認する。通常長なら即 true を返す。
    func confirmLongRecordingIfNeeded(at audioURL: URL, durationSeconds: TimeInterval) async -> Bool {
        let decision = RecordingGuardPolicy.decidePostStopAction(
            durationSeconds: durationSeconds,
            hadSpeech: true,
            autoStopReason: nil,
            confirmThreshold: RecordingGuardSettings.longRecordingConfirmThreshold()
        )
        guard case .confirmLongRecording(let confirmedDuration) = decision else {
            return true
        }
        let disposition = promptLongRecordingDisposition(
            durationSeconds: confirmedDuration,
            autoStopReason: nil
        )
        switch disposition {
        case .transcribeChunked:
            return true
        case .discard:
            await finishSilentRecording(at: audioURL)
            NotificationManager.shared.showNotification(
                title: "長時間の録音を破棄しました。",
                type: .info,
                duration: 4.0
            )
            return false
        }
    }

    /// 無音タイムアウト・上限時間・スリープ/画面ロック時の自動停止ハンドラ。
    func handleAutoStopRecording(
        reason: RecordingAutoStopReason,
        startID: UUID,
        hadSpeech: Bool?
    ) async {
        guard activeRecordingStartID == startID, !shouldCancelRecording,
            recordingState == .recording || recordingState == .starting
        else { return }

        // A cancellation can suspend here and a new recording can begin before
        // hardware stop, VAD, or history I/O for this recording returns.
        let stopID = UUID()
        activeAutoStopID = stopID
        defer {
            if activeAutoStopID == stopID { activeAutoStopID = nil }
        }

        logger.notice("Auto-stopping recording reason=\(String(describing: reason), privacy: .public)")

        let audioURL = recordedFile
        let session = currentSession
        let transcriptionConfiguration = currentTranscriptionConfiguration()
        let startedAt = recordingStartedAt
        let stoppingGate = recordingSpeechGate

        cancelRecordingGuards()
        activeRecordingStartID = nil
        partialTranscript = ""
        transcriptionProgress = nil
        recordingState = .transcribing

        await recorder.stopRecording()
        guard ownsAutoStop(stopID), recordedFile == audioURL else { return }

        let detectedSpeech: Bool
        if let hadSpeech {
            stoppingGate?.cancel()
            detectedSpeech = hadSpeech
        } else if let stoppingGate {
            detectedSpeech = (try? await stoppingGate.finish()) ?? false
        } else {
            detectedSpeech = false
        }
        guard ownsAutoStop(stopID), recordedFile == audioURL else { return }
        recordingSpeechGate = nil

        guard let audioURL else {
            _ = await completeStoppedRecording { self.ownsAutoStop(stopID) }
            return
        }

        let elapsed = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        let durationSeconds = RecordingGuardPolicy.estimatedWavDurationSeconds(
            at: audioURL,
            fallbackElapsed: elapsed
        )
        let action = RecordingGuardPolicy.decidePostStopAction(
            durationSeconds: durationSeconds,
            hadSpeech: detectedSpeech,
            autoStopReason: reason,
            confirmThreshold: RecordingGuardSettings.longRecordingConfirmThreshold()
        )

        switch action {
        case .discardSilently(let notice):
            if await finishSilentRecording(at: audioURL), let notice {
                NotificationManager.shared.showNotification(title: notice, type: .info, duration: 6.0)
            }
        case .saveCanceledWithoutPaste(let notice):
            let transcription = makeRecordingTranscription(
                for: audioURL,
                text: Transcription.canceledTranscriptionText,
                duration: durationSeconds,
                transcriptionStatus: .canceled
            )
            await saveCanceledRecording(transcription) { self.ownsAutoStop(stopID) }
            if await completeStoppedRecording(whileCurrent: { self.ownsAutoStop(stopID) }) {
                NotificationManager.shared.showNotification(title: notice, type: .warning, duration: 8.0)
            }
        case .confirmLongRecording(let confirmedDuration):
            // スリープ/画面ロック直前にモーダルを出してブロックしないよう、スリープ系は履歴に保留保存する。
            if reason == .systemSleepOrLock {
                let transcription = makeRecordingTranscription(
                    for: audioURL,
                    text: Transcription.canceledTranscriptionText,
                    duration: confirmedDuration,
                    transcriptionStatus: .canceled
                )
                await saveCanceledRecording(transcription) { self.ownsAutoStop(stopID) }
                if await completeStoppedRecording(whileCurrent: { self.ownsAutoStop(stopID) }) {
                    NotificationManager.shared.showNotification(
                        title: "\(reason.noticeTitle) 履歴から再文字起こしできます。",
                        type: .warning,
                        duration: 8.0
                    )
                }
                return
            }

            let disposition = promptLongRecordingDisposition(
                durationSeconds: confirmedDuration,
                autoStopReason: reason
            )
            guard ownsAutoStop(stopID), recordedFile == audioURL else { return }
            switch disposition {
            case .discard:
                if await finishSilentRecording(at: audioURL) {
                    NotificationManager.shared.showNotification(
                        title: "長時間の録音を破棄しました。",
                        type: .info,
                        duration: 4.0
                    )
                }
            case .transcribeChunked:
                let transcription = makeRecordingTranscription(
                    for: audioURL,
                    text: "",
                    duration: 0,
                    transcriptionStatus: .pending
                )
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
                    sendAfterPaste: false
                )
            }
        case .transcribeNormally:
            _ = await completeStoppedRecording { self.ownsAutoStop(stopID) }
        }
    }

    private func ownsAutoStop(_ id: UUID) -> Bool {
        activeAutoStopID == id && recordingState == .transcribing && !shouldCancelRecording
    }

    private func completeStoppedRecording(
        whileCurrent isCurrent: @MainActor () -> Bool
    ) async -> Bool {
        guard isCurrent() else { return false }
        cancelCurrentSession()
        partialTranscript = ""
        await cleanupResources()
        guard isCurrent() else { return false }
        await recorderUIManager?.dismissRecorderPanel()
        guard isCurrent() else { return false }
        recordedFile = nil
        shouldCancelRecording = false
        recordingState = .idle
        return true
    }

    private func promptLongRecordingDisposition(
        durationSeconds: TimeInterval,
        autoStopReason: RecordingAutoStopReason?
    ) -> LongRecordingDisposition {
        let formatted = RecordingGuardPolicy.formatDurationJapanese(durationSeconds)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "長時間の録音を検出しました（約\(formatted)）"
        let prefix = autoStopReason.map { "\($0.noticeTitle)\n" } ?? ""
        alert.informativeText = "\(prefix)このまま文字起こしすると数分かかる場合があります。意図しない録音であれば破棄してください。"
        alert.addButton(withTitle: "破棄する")
        alert.addButton(withTitle: "分割して文字起こし")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        return response == .alertSecondButtonReturn ? .transcribeChunked : .discard
    }

    func cancelRecordingSpeechGate() {
        recordingSpeechGate?.cancel()
        recordingSpeechGate = nil
    }

    /// 無音の録音を、文字起こしへ渡さずに破棄する。
    @discardableResult
    func finishSilentRecording(at url: URL) async -> Bool {
        func isCurrent() -> Bool {
            recordedFile == url && recordingState == .transcribing && !shouldCancelRecording
        }
        guard isCurrent() else { return false }
        try? FileManager.default.removeItem(at: url)
        return await completeStoppedRecording(whileCurrent: isCurrent)
    }
}
