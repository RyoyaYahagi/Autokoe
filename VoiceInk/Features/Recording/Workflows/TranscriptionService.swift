import Foundation

struct TranscriptionProgress: Equatable, Sendable {
    let completedChunks: Int
    let totalChunks: Int
    let processedAudioSeconds: Double
    let totalAudioSeconds: Double
    let elapsedSeconds: Double
    let estimatedRemainingSeconds: TimeInterval?

    var isLongAudio: Bool { totalChunks > 1 }

    var fractionCompleted: Double {
        if totalAudioSeconds > 0 {
            return min(1.0, max(0.0, processedAudioSeconds / totalAudioSeconds))
        }
        guard totalChunks > 0 else { return 0 }
        return min(1.0, max(0.0, Double(completedChunks) / Double(totalChunks)))
    }

    var percentCompleted: Int {
        Int((fractionCompleted * 100).rounded())
    }

    var formattedRemainingShort: String? {
        guard let remaining = estimatedRemainingSeconds else { return nil }
        let rounded = Self.roundedRemainingSeconds(remaining)
        if rounded <= 0 { return "まもなく完了" }
        if rounded < 60 { return "残 約\(rounded)秒" }
        let minutes = rounded / 60
        let seconds = rounded % 60
        if seconds == 0 || minutes >= 3 {
            return "残 約\(minutes)分"
        }
        return "残 約\(minutes)分\(seconds)秒"
    }

    var formattedRemainingCompact: String? {
        guard let remaining = estimatedRemainingSeconds else { return nil }
        let rounded = Self.roundedRemainingSeconds(remaining)
        if rounded <= 0 { return "~0s" }
        if rounded < 60 { return "~\(rounded)s" }
        let minutes = Int((Double(rounded) / 60.0).rounded())
        return "~\(max(1, minutes))m"
    }

    static func roundedRemainingSeconds(_ raw: TimeInterval) -> Int {
        guard raw.isFinite, raw > 0 else { return 0 }
        if raw < 5 { return max(1, Int(raw.rounded())) }
        if raw < 60 { return Int((raw / 5.0).rounded()) * 5 }
        return Int((raw / 10.0).rounded()) * 10
    }
}

struct TranscriptionRequestContext {
    let language: String?
    let prompt: String?
    var vocabulary: RecordingVocabulary? = nil
    var onProgress: (@Sendable (TranscriptionProgress) -> Void)? = nil

    static var currentDefaults: TranscriptionRequestContext {
        let language = UserDefaults.standard.string(forKey: "SelectedLanguage") ?? "auto"
        return TranscriptionRequestContext(language: language, prompt: nil)
    }

    func withVocabulary(_ vocabulary: RecordingVocabulary) -> TranscriptionRequestContext {
        var context = self
        context.vocabulary = vocabulary
        return context
    }

    func withProgress(_ onProgress: (@Sendable (TranscriptionProgress) -> Void)?) -> TranscriptionRequestContext {
        var context = self
        context.onProgress = onProgress
        return context
    }

    func scoped(to model: any TranscriptionModel) -> TranscriptionRequestContext {
        TranscriptionRequestContext(language: language, prompt: nil, vocabulary: vocabulary, onProgress: onProgress)
    }
}

struct TranscriptionRuntimeConfiguration {
    let model: any TranscriptionModel
    let requestContext: TranscriptionRequestContext

    static func current(
        model: any TranscriptionModel = LocalHaasSettings.model
    ) -> TranscriptionRuntimeConfiguration {
        TranscriptionRuntimeConfiguration(
            model: model,
            requestContext: .currentDefaults
        )
    }
}

protocol TranscriptionService {
    func transcribe(audioURL: URL, model: any TranscriptionModel, context: TranscriptionRequestContext) async throws
        -> String
}

extension TranscriptionService {
    func transcribe(audioURL: URL, model: any TranscriptionModel) async throws -> String {
        let context = TranscriptionRequestContext.currentDefaults.scoped(to: model)
        return try await transcribe(audioURL: audioURL, model: model, context: context)
    }
}
