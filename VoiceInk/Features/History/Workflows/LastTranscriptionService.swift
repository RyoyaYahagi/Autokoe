import Foundation
import SwiftData
import os

class LastTranscriptionService: ObservableObject {
    private static let pasteInFlight = OSAllocatedUnfairLock(initialState: false)

    static func getLastTranscription(from modelContext: ModelContext) -> Transcription? {
        var descriptor = FetchDescriptor<Transcription>(
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = 1

        do {
            let transcriptions = try modelContext.fetch(descriptor)
            return transcriptions.first
        } catch {
            let failure = error as NSError
            ShortcutDiagnostics.error("history result=fetch-failed domain=\(failure.domain) code=\(failure.code)")
            print("Error fetching last transcription: \(error)")
            return nil
        }
    }

    static func copyLastTranscription(from modelContext: ModelContext) {
        guard let lastTranscription = getLastTranscription(from: modelContext) else {
            Task { @MainActor in
                NotificationManager.shared.showNotification(
                    title: String(localized: "No transcription available"),
                    type: .error
                )
            }
            return
        }

        let textToCopy = lastTranscription.preferredHistoryText
        let success = ClipboardManager.copyToClipboard(textToCopy)

        Task { @MainActor in
            if success {
                NotificationManager.shared.showNotification(
                    title: String(localized: "Last transcription copied"),
                    type: .success
                )
            } else {
                NotificationManager.shared.showNotification(
                    title: String(localized: "Failed to copy transcription"),
                    type: .error
                )
            }
        }
    }

    static func pasteLastTranscription(from modelContext: ModelContext) {
        let acquired = pasteInFlight.withLock { inFlight -> Bool in
            guard !inFlight else { return false }
            inFlight = true
            return true
        }
        guard acquired else {
            ShortcutDiagnostics.notice("utility action=pasteLastTranscription result=ignored reason=in-flight")
            return
        }

        guard let lastTranscription = getLastTranscription(from: modelContext) else {
            pasteInFlight.withLock { $0 = false }
            ShortcutDiagnostics.notice("utility action=pasteLastTranscription result=ignored reason=no-history")
            Task { @MainActor in
                NotificationManager.shared.showNotification(
                    title: String(localized: "No transcription available"),
                    type: .error
                )
            }
            return
        }

        let textToPaste = lastTranscription.preferredHistoryText

        Task { @MainActor in
            defer { pasteInFlight.withLock { $0 = false } }
            try? await Task.sleep(nanoseconds: 150_000_000)
            let pasteTask = CursorPaster.startPasteAtCursor(textToPaste)
            _ = await pasteTask.value
        }
    }

    static func retryLastTranscription(
        from modelContext: ModelContext,
        transcriptionModelManager: TranscriptionModelManager,
        serviceRegistry: TranscriptionServiceRegistry
    ) {
        Task { @MainActor in
            guard let lastTranscription = getLastTranscription(from: modelContext),
                let audioURLString = lastTranscription.audioFileURL,
                let audioURL = URL(string: audioURLString),
                FileManager.default.fileExists(atPath: audioURL.path)
            else {
                ShortcutDiagnostics.notice("utility action=retryLastTranscription result=ignored reason=history-or-audio-unavailable")
                NotificationManager.shared.showNotification(
                    title: String(localized: "Cannot retry: Audio file not found"),
                    type: .error
                )
                return
            }

            guard let model = transcriptionModelManager.currentTranscriptionModel else {
                ShortcutDiagnostics.notice("utility action=retryLastTranscription result=ignored reason=no-model")
                NotificationManager.shared.showNotification(
                    title: String(localized: "No transcription model selected"),
                    type: .error
                )
                return
            }

            let transcriptionService = AudioTranscriptionService(
                modelContext: modelContext,
                serviceRegistry: serviceRegistry
            )
            do {
                let result = try await transcriptionService.retranscribeAudio(
                    from: audioURL,
                    using: model
                )
                _ = ClipboardManager.copyToClipboard(result.transcription.preferredHistoryText)
                NotificationManager.shared.showNotification(
                    title: String(localized: "Copied to clipboard"),
                    type: .success
                )
            } catch {
                let failure = error as NSError
                ShortcutDiagnostics.error("utility action=retryLastTranscription result=failed domain=\(failure.domain) code=\(failure.code)")
                NotificationManager.shared.showNotification(
                    title: String(format: String(localized: "Retry failed: %@"), error.localizedDescription),
                    type: .error
                )
            }
        }
    }
}
