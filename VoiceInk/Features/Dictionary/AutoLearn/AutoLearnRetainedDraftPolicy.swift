import Foundation

/// Auto-send never starts general AX observation. This is the narrowly proven
/// exception for an empty draft retained by system TextEdit after plain Return.
enum AutoLearnRetainedDraftPolicy {
    static let systemEditorBundleID = "com.apple.TextEdit"
    static let systemEditorPath = "/System/Applications/TextEdit.app"
    static let postReturnDelayNanoseconds: UInt64 = 250_000_000
    static let maximumPostReturnAge: TimeInterval = 1.0
    static let maximumPreReturnAge: TimeInterval = 0.22
    private static let maximumDraftUTF16Length = 12_000

    static func isEligible(
        bundleID: String?, bundlePath: String?, standardPaste: Bool,
        plainReturn: Bool, secureInput: Bool
    ) -> Bool {
        bundleID == systemEditorBundleID && bundlePath == systemEditorPath
            && standardPaste && plainReturn && !secureInput
    }

    static func permitsTranscript(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.utf16.count <= maximumDraftUTF16Length
            && !text.unicodeScalars.contains(where: {
                CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0)
            })
    }

    static func wasEmpty(fieldText: String, selection: NSRange?) -> Bool {
        fieldText.isEmpty && selection == NSRange(location: 0, length: 0)
    }

    static func confirmsInsertedDraft(
        expected: String, fieldText: String, selection: NSRange?
    ) -> Bool {
        permitsTranscript(expected)
            && exact(fieldText, expected)
            && selection == NSRange(location: expected.utf16.count, length: 0)
    }

    static func confirmsReturnRetainedDraft(
        expected: String, fieldText: String, selection: NSRange?
    ) -> Bool {
        guard permitsTranscript(expected) else { return false }
        let retained = expected + "\n"
        return exact(fieldText, retained) && selection == NSRange(location: retained.utf16.count, length: 0)
    }

    static func remainsOneDraftLine(_ fieldText: String) -> Bool {
        guard fieldText.utf16.last == 0x000A else { return false }
        // Remove exactly the LF code unit, not the CRLF grapheme as a whole.
        return permitsTranscript(String(decoding: fieldText.utf16.dropLast(), as: UTF16.self))
    }

    static func isFresh(observedAt: TimeInterval, now: TimeInterval, maxAge: TimeInterval) -> Bool {
        observedAt.isFinite && now.isFinite && now >= observedAt && now - observedAt <= maxAge
    }

    private static func exact(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf16.elementsEqual(rhs.utf16)
    }
}

/// Single-use proof sequencing. The caller serializes this value, and supplies
/// the real field/window binding and verified AX data separately.
struct AutoLearnRetainedDraftProof<Anchor> {
    private enum Phase {
        case awaitingEmpty
        case foundEmpty(Anchor)
        case pinnedBeforePaste(Anchor)
        case samplingInsertion(Anchor)
        case foundInsertion(Anchor, TimeInterval)
        case closed
    }

    private var phase: Phase = .awaitingEmpty

    var needsEmptyWitness: Bool {
        if case .awaitingEmpty = phase { return true }
        return false
    }

    mutating func recordEmptyWitness(_ anchor: Anchor) {
        guard needsEmptyWitness else { return }
        phase = .foundEmpty(anchor)
    }

    mutating func pinBeforePaste(eligible: Bool) -> Bool {
        guard case .foundEmpty(let anchor) = phase, eligible else {
            phase = .closed
            return false
        }
        phase = .pinnedBeforePaste(anchor)
        return true
    }

    mutating func startSamplingInsertion() -> Bool {
        guard case .pinnedBeforePaste(let anchor) = phase else { return false }
        phase = .samplingInsertion(anchor)
        return true
    }

    var anchorForInsertion: Anchor? {
        if case .samplingInsertion(let anchor) = phase { return anchor }
        return nil
    }

    mutating func recordInsertion(observedAt: TimeInterval) {
        guard case .samplingInsertion(let anchor) = phase else { return }
        phase = .foundInsertion(anchor, observedAt)
    }

    mutating func consumeBeforeReturn(eligible: Bool, now: TimeInterval) -> Anchor? {
        defer { phase = .closed }
        guard case let .foundInsertion(anchor, observedAt) = phase, eligible,
            AutoLearnRetainedDraftPolicy.isFresh(
                observedAt: observedAt, now: now, maxAge: AutoLearnRetainedDraftPolicy.maximumPreReturnAge
            )
        else { return nil }
        return anchor
    }
}
