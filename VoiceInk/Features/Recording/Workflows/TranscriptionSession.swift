import Foundation

@MainActor
protocol TranscriptionSession: AnyObject {
    func prepare(
        configuration: TranscriptionRuntimeConfiguration,
        vocabulary: RecordingVocabulary
    ) async throws -> ((Data) -> Void)?

    func transcribe(
        audioURL: URL,
        vocabulary: RecordingVocabulary,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> String

    func cancel()
}

extension TranscriptionSession {
    func transcribe(audioURL: URL, vocabulary: RecordingVocabulary) async throws -> String {
        try await transcribe(audioURL: audioURL, vocabulary: vocabulary, onProgress: nil)
    }
}

@MainActor
final class FileTranscriptionSession: TranscriptionSession {
    private let service: TranscriptionService
    private var model: (any TranscriptionModel)?
    private var context: TranscriptionRequestContext = .currentDefaults

    init(service: TranscriptionService) {
        self.service = service
    }

    func prepare(
        configuration: TranscriptionRuntimeConfiguration,
        vocabulary: RecordingVocabulary
    ) async throws -> ((Data) -> Void)? {
        self.model = configuration.model
        self.context = configuration.requestContext.withVocabulary(vocabulary).scoped(to: configuration.model)
        return nil
    }

    func transcribe(
        audioURL: URL,
        vocabulary: RecordingVocabulary,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)? = nil
    ) async throws -> String {
        guard let model else {
            throw VoiceInkEngineError.transcriptionFailed
        }
        return try await service.transcribe(
            audioURL: audioURL,
            model: model,
            context: context.withVocabulary(vocabulary).withProgress(onProgress)
        )
    }

    func cancel() {}
}
