import Foundation

final class LocalHaasTranscriptionService: TranscriptionService {
    private let localRuntime: @MainActor () -> LocalHaasRuntime

    init(localRuntime: @escaping @MainActor () -> LocalHaasRuntime = { .shared }) {
        self.localRuntime = localRuntime
    }

    func transcribe(
        audioURL: URL,
        model: any TranscriptionModel,
        context: TranscriptionRequestContext
    ) async throws -> String {
        try await transcribe(audioURL: audioURL, model: model, context: context, timeout: 120)
    }

    func transcribe(
        audioURL: URL,
        model: any TranscriptionModel,
        context: TranscriptionRequestContext,
        timeout: TimeInterval
    ) async throws -> String {
        let runtime = await localRuntime()
        return try await runtime.transcribe(audioURL: audioURL, timeout: timeout, onProgress: context.onProgress)
    }
}
