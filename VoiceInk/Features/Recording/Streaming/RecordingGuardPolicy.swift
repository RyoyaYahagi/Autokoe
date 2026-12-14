import Foundation

enum RecordingGuardSettings {
    static let maxRecordingDurationKey = "VoiceInkMaxRecordingDurationSeconds"
    static let maxSilenceDurationKey = "VoiceInkMaxSilenceDurationSeconds"
    static let longRecordingConfirmThresholdKey = "VoiceInkLongRecordingConfirmThresholdSeconds"

    // 10 min hard cap prevents multi-hour overnight recordings even under continuous background noise.
    static let defaultMaxRecordingDuration: TimeInterval = 600
    // 3 min continuous silence auto-stop avoids interfering with normal thinking pauses.
    static let defaultMaxSilenceDuration: TimeInterval = 180
    // 3 min confirmation threshold leaves everyday short dictations completely untouched.
    static let defaultLongRecordingConfirmThreshold: TimeInterval = 180

    static func registerDefaults(in defaults: UserDefaults = .standard) {
        defaults.register(defaults: [
            maxRecordingDurationKey: defaultMaxRecordingDuration,
            maxSilenceDurationKey: defaultMaxSilenceDuration,
            longRecordingConfirmThresholdKey: defaultLongRecordingConfirmThreshold,
        ])
    }

    static func maxRecordingDuration(in defaults: UserDefaults = .standard) -> TimeInterval {
        guard defaults.object(forKey: maxRecordingDurationKey) != nil else {
            return defaultMaxRecordingDuration
        }
        return max(0, defaults.double(forKey: maxRecordingDurationKey))
    }

    static func maxSilenceDuration(in defaults: UserDefaults = .standard) -> TimeInterval {
        guard defaults.object(forKey: maxSilenceDurationKey) != nil else {
            return defaultMaxSilenceDuration
        }
        return max(0, defaults.double(forKey: maxSilenceDurationKey))
    }

    static func longRecordingConfirmThreshold(in defaults: UserDefaults = .standard) -> TimeInterval {
        guard defaults.object(forKey: longRecordingConfirmThresholdKey) != nil else {
            return defaultLongRecordingConfirmThreshold
        }
        return max(0, defaults.double(forKey: longRecordingConfirmThresholdKey))
    }
}

enum RecordingAutoStopReason: Equatable, Sendable {
    case silenceTimeout
    case maxDurationReached
    case systemSleepOrLock

    var noticeTitle: String {
        switch self {
        case .silenceTimeout:
            return "無音が続いたため録音を自動停止しました。"
        case .maxDurationReached:
            return "録音の上限時間に達したため録音を自動停止しました。"
        case .systemSleepOrLock:
            return "画面ロックまたはスリープのため録音を自動停止しました。"
        }
    }
}

enum RecordingPostStopAction: Equatable {
    case transcribeNormally
    case confirmLongRecording(durationSeconds: TimeInterval)
    case discardSilently(notice: String?)
    case saveCanceledWithoutPaste(notice: String)
}

enum RecordingGuardPolicy {
    // 16 kHz, 16-bit mono PCM WAV = 32,000 bytes/sec after the 44-byte header.
    private static let pcm16Mono16kBytesPerSecond: Double = 32_000.0
    private static let wavHeaderBytes: UInt64 = 44

    /// Decides what should happen after recording stops without adding latency to short manual dictations.
    static func decidePostStopAction(
        durationSeconds: TimeInterval,
        hadSpeech: Bool,
        autoStopReason: RecordingAutoStopReason?,
        confirmThreshold: TimeInterval
    ) -> RecordingPostStopAction {
        let clampedDuration = max(0, durationSeconds)
        if !hadSpeech {
            return .discardSilently(notice: autoStopReason?.noticeTitle)
        }

        if confirmThreshold > 0, clampedDuration >= confirmThreshold {
            return .confirmLongRecording(durationSeconds: clampedDuration)
        }

        if let autoStopReason {
            // Unattended auto-stops must not auto-paste into whichever window happens to be focused later.
            return .saveCanceledWithoutPaste(
                notice: "\(autoStopReason.noticeTitle) 履歴から再文字起こしできます。"
            )
        }

        return .transcribeNormally
    }

    /// Estimates 16 kHz mono 16-bit WAV duration in O(1) via file size so short recordings pay zero AVURLAsset overhead.
    static func estimatedWavDurationSeconds(at url: URL, fallbackElapsed: TimeInterval) -> TimeInterval {
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            let fileSize = (attributes[.size] as? NSNumber)?.uint64Value,
            fileSize > wavHeaderBytes
        {
            return Double(fileSize - wavHeaderBytes) / pcm16Mono16kBytesPerSecond
        }
        return max(0, fallbackElapsed)
    }

    static func formatDurationJapanese(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let remSeconds = total % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)時間\(minutes)分" : "\(hours)時間"
        }
        if minutes > 0 {
            return remSeconds > 0 ? "\(minutes)分\(remSeconds)秒" : "\(minutes)分"
        }
        return "\(remSeconds)秒"
    }
}
