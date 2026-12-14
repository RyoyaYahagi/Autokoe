import Foundation
import SwiftData
import os

@MainActor
class TranscriptionServiceRegistry {
    private let modelContext: ModelContext
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "TranscriptionServiceRegistry")

    private(set) lazy var localHaasTranscriptionService = LocalHaasTranscriptionService()

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    func service(for provider: ModelProvider) -> TranscriptionService {
        localHaasTranscriptionService
    }

    func transcribe(
        audioURL: URL,
        model: any TranscriptionModel = LocalHaasSettings.model,
        context: TranscriptionRequestContext = .currentDefaults
    ) async throws -> String {
        let service = service(for: model.provider)
        logger.debug("Transcribing with \(model.displayName, privacy: .public)")
        let vocabulary = context.vocabulary ?? CustomVocabularyService.shared.loadSavedVocabulary(from: modelContext)
        return try await service.transcribe(
            audioURL: audioURL, model: model, context: context.withVocabulary(vocabulary).scoped(to: model)
        )
    }

    func createSession(
        for configuration: TranscriptionRuntimeConfiguration,
        onPartialTranscript: ((String) -> Void)? = nil
    ) -> TranscriptionSession {
        FileTranscriptionSession(service: service(for: configuration.model.provider))
    }

    func transcribeRecording(
        audioURL: URL,
        configuration: TranscriptionRuntimeConfiguration,
        session: TranscriptionSession?,
        vocabulary: RecordingVocabulary,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)? = nil,
        shouldCancel: () -> Bool
    ) async throws -> (text: String, modelName: String) {
        let model = configuration.model
        func checkCancellation() throws {
            try Task.checkCancellation()
            if shouldCancel() { throw CancellationError() }
        }
        try checkCancellation()
        do {
            let text: String
            if let session {
                text = try await session.transcribe(
                    audioURL: audioURL,
                    vocabulary: vocabulary,
                    onProgress: onProgress
                )
            } else {
                text = try await transcribe(
                    audioURL: audioURL, model: model,
                    context: configuration.requestContext.withVocabulary(vocabulary).withProgress(onProgress)
                )
            }
            try checkCancellation()
            return (text, model.displayName)
        } catch {
            let canceled = shouldCancel() || Task.isCancelled || error is CancellationError
                || (error as? URLError)?.code == .cancelled
            if canceled { throw CancellationError() }
            throw error
        }
    }

    func cleanup() async {
        // Keep the warm LocalHaas worker alive across consecutive dictations;
        // it shuts down automatically on idle timeout, memory pressure, or app exit.
    }
}
