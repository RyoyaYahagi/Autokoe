import Foundation

extension Notification.Name {
    static let autoLearnReviewStateChanged = Notification.Name("AutoLearnReviewStateChanged")
}

enum AutoLearnTextNormalizer {
    /// Produces a comparison-only representation of text exposed by editable
    /// web controls. The original field value remains untouched for anchoring.
    static func accessibilityComparable(_ text: String) -> String {
        let normalizedLineEndings = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200C}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .replacingOccurrences(of: "\u{2060}", with: "")
            .replacingOccurrences(of: "\u{FFFC}", with: "")

        let normalizedBlankLines = normalizedLineEndings
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let value = String(line)
                return value.trimmingCharacters(in: .whitespaces).isEmpty ? "" : value
            }
            .joined(separator: "\n")

        return normalizedBlankLines
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
    }

    /// Avoids allocating intermediate normalized strings during periodic refreshes
    /// while matching `accessibilityComparable(text).isEmpty`.
    static func isBlank(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0009...0x000D, 0x0020, 0x0085, 0x00A0, 0x200B, 0x200C, 0x200D, 0x2028, 0x2029, 0x2060, 0xFEFF, 0xFFFC:
                continue
            default:
                if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    return false
                }
            }
        }
        return true
    }
}

enum AutoLearnPasteObservationAction: Equatable, Sendable {
    case ignore
    case finalizePreviousOnly
    case finalizePreviousAndObserve
}

enum AutoLearnPasteObservationPolicy {
    /// Auto-send submits right after paste, so starting a new observation wastes
    /// Accessibility work and risks cancelling the previous session's finalization.
    static func action(
        isEnabled: Bool,
        commandPosted: Bool,
        sendKeyEnabled: Bool,
        hasProcessID: Bool
    ) -> AutoLearnPasteObservationAction {
        guard isEnabled, commandPosted else { return .ignore }
        if sendKeyEnabled {
            return .finalizePreviousOnly
        }
        return hasProcessID ? .finalizePreviousAndObserve : .finalizePreviousOnly
    }
}

/// Preserves the user's pre-paste clipboard across back-to-back pastes without
/// overwriting content the user manually copied between pastes.
struct ClipboardRestoreSessionTracker<Snapshot> {
    struct PendingSession {
        let snapshot: Snapshot
        let expectedText: String
        let sessionID: String
    }

    private(set) var pending: PendingSession?

    mutating func takePending() -> PendingSession? {
        let current = pending
        pending = nil
        return current
    }

    mutating func resolveSnapshotForNextPaste(
        pending: PendingSession?,
        shouldRestoreClipboard: Bool,
        pasteboardStillOwned: (String, String) -> Bool,
        captureCurrentClipboard: () -> Snapshot,
        emptySnapshot: Snapshot
    ) -> Snapshot {
        guard shouldRestoreClipboard else { return emptySnapshot }
        if let pending, pasteboardStillOwned(pending.expectedText, pending.sessionID) {
            return pending.snapshot
        }
        return captureCurrentClipboard()
    }

    mutating func registerScheduledRestore(
        snapshot: Snapshot,
        expectedText: String,
        sessionID: String
    ) {
        pending = PendingSession(
            snapshot: snapshot,
            expectedText: expectedText,
            sessionID: sessionID
        )
    }

    mutating func completeRestoreIfCurrent(
        sessionID: String,
        pasteboardStillOwned: (String, String) -> Bool
    ) -> Snapshot? {
        guard let current = pending, current.sessionID == sessionID else {
            return nil
        }
        pending = nil
        guard pasteboardStillOwned(current.expectedText, current.sessionID) else {
            return nil
        }
        return current.snapshot
    }
}

struct AutoLearnPasteToken: Hashable, Sendable {
    let id: UUID
}

/// Outcome of one paste observation attempt. Rejected keeps only the reason key.
enum AutoLearnCaptureOutcome: Sendable {
    case armed(AutoLearnPasteToken)
    case rejected(String)
}

/// Outcome of one observation finalization. Skipped keeps only the reason key.
enum AutoLearnSnapshotOutcome: Sendable {
    case snapshot(AutoLearnFieldSnapshot)
    case skipped(String)
}

struct AutoLearnRevision: Sendable {
    let original: String
    let corrected: String
}

struct AutoLearnFieldSnapshot: Sendable {
    let baselineFieldText: String
    let finalFieldText: String
    let pastedRange: NSRange
    let originalPastedText: String
}

struct DetectedCorrectionCandidate: Hashable, Sendable {
    let originalText: String
    let correctedText: String
}

struct AutoLearnReviewCandidate: Sendable {
    let candidateID: UUID
    let originalText: String
    let correctedText: String
    var observationID: UUID? = nil
    var inputScope: AutoLearnInputScope? = nil
}

enum AutoLearnReviewAction: String, Codable, Sendable {
    case addReplacementAndVocabulary
    case addReplacementOnly
    case addVocabularyOnly
    case rejectCorrection
}

struct AutoLearnReviewDecision: Sendable {
    let candidateID: UUID
    let learningAction: AutoLearnReviewAction
    let incorrectTextToReplace: String?
    let correctedVocabularyTerm: String?
}

enum AutoLearnSuggestionLimiter {
    static func limit(_ decisions: [AutoLearnReviewDecision], candidates: [AutoLearnReviewCandidate])
        -> [AutoLearnReviewDecision] {
        let observations = Dictionary(candidates.map {
            ($0.candidateID, $0.observationID ?? $0.candidateID)
        }, uniquingKeysWith: { first, _ in first })
        var targetsByObservation: [UUID: Set<String>] = [:]
        return decisions.filter { decision in
            guard let target = decision.correctedVocabularyTerm else { return false }
            let observation = observations[decision.candidateID] ?? decision.candidateID
            let key = WordReplacementVariants.destinationKey(for: target)
            var targets = targetsByObservation[observation, default: []]
            guard targets.contains(key) || targets.count < AutoLearnLimits.maximumSuggestionsPerObservation else { return false }
            targets.insert(key)
            targetsByObservation[observation] = targets
            return true
        }
    }
}

struct AutoLearnSuggestion: Identifiable, Equatable, Sendable {
    struct Original: Identifiable, Equatable, Sendable {
        let id: UUID
        let text: String
        var originalContext: String? = nil
        var correctedContext: String? = nil
    }

    let replacementText: String
    let originals: [Original]

    var inputScope: AutoLearnInputScope? = nil
    var observationCount: Int = 0

    var id: String { originals.first?.id.uuidString ?? replacementText }
    var originalIDs: Set<UUID> { Set(originals.map(\.id)) }

    var isValid: Bool {
        !originals.isEmpty && originals.allSatisfy {
            AutoLearnReviewEligibility.accepts(source: $0.text, destination: replacementText)
        }
    }
}

struct AutoLearnReviewProposal: Codable, Identifiable, Sendable {
    let id: UUID
    let candidateID: UUID
    let originalText: String
    let correctedText: String
    let learningAction: AutoLearnReviewAction
    let incorrectTextToReplace: String?
    let correctedVocabularyTerm: String?
}

enum AutoLearnLimits {
    static let observationDurationNanoseconds: UInt64 = 60_000_000_000
    /// 見張り中に入力欄のテキストを控え直す間隔。
    /// Web 系アプリでは確定時までに要素が読めなくなることがあるため。
    static let snapshotSamplingIntervalNanoseconds: UInt64 = 500_000_000
    /// 直前の値変化サンプリングからこの時間未満の定期ティックのみ間引く。
    static let snapshotTimerThrottleNanoseconds: UInt64 = 250_000_000
    /// 値変化通知の直後にプログラム的クリア（送信空欄化）を拾うための末尾確認遅延。
    static let valueChangeTrailingSampleDelayNanoseconds: UInt64 = 250_000_000
    static let verificationDelayNanoseconds: UInt64 = 120_000_000
    /// 初回の読み取りで貼り付けが見つからないときの再試行間隔（合計約 1 秒）。
    static let captureRetryDelaysNanoseconds: [UInt64] = [150_000_000, 300_000_000, 550_000_000]
    static let focusChangeGraceNanoseconds: UInt64 = 250_000_000
    static let accessibilityTimeoutSeconds: Float = 0.20
    static let captureAccessibilityTimeoutSeconds: Float = 0.10
    static let maximumPastedCharacters = 12_000
    static let maximumDiffSegments = 2_048
    static let maximumCandidateCharacters = 64
    static let maximumSuggestionsPerObservation = 3
    static let maximumCandidateSegments = 24
    static let reviewContextSegmentsPerSide = 3
    static let maximumUnspacedCandidateCharacters = 32
}
