import Foundation
import SwiftData
import os

/// Handles the post-recording pipeline:
/// transcribe → filter → vocabulary-correct → format → word-replace → deliver → save
@MainActor
class TranscriptionPipeline {
    private let modelContext: ModelContext
    private let serviceRegistry: TranscriptionServiceRegistry
    private let delivery = TranscriptionDelivery()
    private let logger = Logger(subsystem: "com.ryoyayahagi.autokoe", category: "TranscriptionPipeline")

    init(
        modelContext: ModelContext,
        serviceRegistry: TranscriptionServiceRegistry
    ) {
        self.modelContext = modelContext
        self.serviceRegistry = serviceRegistry
    }

    func run(
        transcription: Transcription,
        audioURL: URL,
        transcriptionConfiguration: TranscriptionRuntimeConfiguration,
        session: TranscriptionSession?,
        vocabulary: RecordingVocabulary,
        screenContext: ScreenContextSnapshot? = nil,
        sendAfterPaste: Bool = false,
        onStateChange: @escaping (RecordingState) -> Void,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)? = nil,
        shouldCancel: () -> Bool,
        onCancel: @escaping () async -> Void,
        onDismiss: @escaping () async -> Void
    ) async {
        let model = transcriptionConfiguration.model
        var finalText: String?

        func finishCanceledTranscription() async {
            await onCancel()

            let canceledDuration: TimeInterval?
            if transcription.duration > 0 {
                canceledDuration = nil
            } else {
                let duration = await AudioFileMetadata.duration(for: audioURL)
                canceledDuration = duration > 0 ? duration : nil
            }

            transcription.markAsCanceledTranscription(
                duration: canceledDuration,
                modelName: transcription.transcriptionModelName ?? model.displayName
            )

            do {
                try modelContext.save()
            } catch {
                logger.error("Failed to save canceled transcription: \(error, privacy: .public)")
            }
        }

        if shouldCancel() {
            await finishCanceledTranscription()
            return
        }

        let transcriptionStart = Date()
        do {
            let result = try await serviceRegistry.transcribeRecording(
                audioURL: audioURL,
                configuration: transcriptionConfiguration,
                session: session,
                vocabulary: vocabulary,
                onProgress: onProgress,
                shouldCancel: shouldCancel
            )
            var text = TranscriptionOutputFilter.filter(result.text, language: transcriptionConfiguration.requestContext.language)
            let transcriptionDuration = Date().timeIntervalSince(transcriptionStart)

            if shouldCancel() {
                await finishCanceledTranscription()
                return
            }

            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = try await vocabulary.correctTranscription(text)
            if shouldCancel() {
                await finishCanceledTranscription()
                return
            }

            if ScreenContextSettings.isEnabled(), let screenContext {
                let sourceText = text
                text = await Task.detached(priority: .userInitiated) {
                    ScreenContextCorrector().correct(sourceText, using: screenContext)
                }.value
                if shouldCancel() {
                    await finishCanceledTranscription()
                    return
                }
            }

            if UserDefaults.standard.bool(forKey: "IsTextFormattingEnabled") {
                text = ParagraphFormatter.format(text)
            }

            text = WordReplacementService.shared.applyReplacements(to: text, using: modelContext)
            let cleanedText = text

            transcription.text = cleanedText
            transcription.transcriptionModelName = result.modelName
            transcription.transcriptionDuration = transcriptionDuration
            finalText = cleanedText
            transcription.transcriptionStatus = TranscriptionStatus.completed.rawValue
        } catch let LocalHaasError.partialTranscriptionFailed(partialText, _, _, _) {
            let filtered = TranscriptionOutputFilter.filter(partialText, language: transcriptionConfiguration.requestContext.language)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let replaced = WordReplacementService.shared.applyReplacements(to: filtered, using: modelContext)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !replaced.isEmpty {
                transcription.text = replaced
                transcription.transcriptionModelName = model.displayName
                transcription.transcriptionDuration = Date().timeIntervalSince(transcriptionStart)
                transcription.transcriptionStatus = TranscriptionStatus.partial.rawValue
                NotificationManager.shared.showNotification(
                    title: "文字起こしが途中で失敗しました。途中までの結果を履歴に保存しました。",
                    type: .warning,
                    duration: 4.5
                )
            } else {
                let errorDescription = LocalHaasError.workerFailed.errorDescription ?? "Transcription failed"
                transcription.text = String(format: String(localized: "Transcription Failed: %@"), errorDescription)
                transcription.transcriptionStatus = TranscriptionStatus.failed.rawValue
            }
        } catch {
            let errorDescription = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            transcription.text = String(format: String(localized: "Transcription Failed: %@"), errorDescription)
            transcription.transcriptionStatus = TranscriptionStatus.failed.rawValue
        }

        func saveTranscriptionAndPostCompletion() async {
            var didInsertSessionMetric = false

            // Defer AVURLAsset duration probing until after paste delivery; delivery does not consume duration.
            if transcription.duration <= 0,
               transcription.transcriptionStatus == TranscriptionStatus.completed.rawValue
                || transcription.transcriptionStatus == TranscriptionStatus.partial.rawValue
            {
                transcription.duration = await AudioFileMetadata.duration(for: audioURL)
            }

            if transcription.transcriptionStatus == TranscriptionStatus.completed.rawValue {
                do {
                    didInsertSessionMetric = try await SessionMetricRecorder.recordRecorderSession(
                        transcription: transcription,
                        model: model,
                        in: modelContext
                    )
                } catch {
                    logger.error("Failed to record session metric: \(error, privacy: .public)")
                }
            }

            do {
                try modelContext.save()
                if didInsertSessionMetric {
                    NotificationCenter.default.post(name: .sessionMetricsDidChange, object: nil)
                }
                NotificationCenter.default.post(name: .transcriptionCompleted, object: transcription)
            } catch {
                logger.error("Failed to save transcription: \(error, privacy: .public)")
            }
        }

        if shouldCancel() {
            await finishCanceledTranscription()
            return
        }

        await delivery.deliver(
            TranscriptionDelivery.Request(
                transcription: transcription,
                text: finalText,
                sendAfterPaste: sendAfterPaste
            ),
            actions: TranscriptionDelivery.Actions(
                setState: onStateChange,
                dismiss: onDismiss
            )
        )

        await saveTranscriptionAndPostCompletion()
    }
}
