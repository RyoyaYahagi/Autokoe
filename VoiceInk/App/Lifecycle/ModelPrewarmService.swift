import Foundation

@MainActor
final class ModelPrewarmService: ObservableObject {
    init(
        transcriptionModelManager: TranscriptionModelManager,
        serviceRegistry: TranscriptionServiceRegistry
    ) {
        // LocalHaasRuntime pre-verifies and keeps its worker warm on demand.
        _ = transcriptionModelManager
        _ = serviceRegistry
    }
}
