import Foundation

@main
struct AutoLearnPasteOptimizationTests {
    static func main() {
        testIsBlankEquivalence()
        testClipboardRestoreCarryForward()
        testClipboardRestoreRespectsManualCopy()
        testAutoSendObservationPolicy()
    }

    private static func testIsBlankEquivalence() {
        let blankSamples = [
            "",
            " ",
            "   \t  ",
            "\u{000B}\u{000C}",
            "\n",
            "\r",
            "\r\n",
            "\u{0085}",
            "\u{2028}\u{2029}",
            "\u{00A0}",
            "\u{3000}",
            "\u{200B}",
            "\u{FEFF}",
            "\u{FEFF}\u{200B} \t\r\n\u{00A0}\u{3000}\u{2028}\u{2029}",
        ]

        for sample in blankSamples {
            let expected = AutoLearnTextNormalizer.accessibilityComparable(sample).isEmpty
            let actual = AutoLearnTextNormalizer.isBlank(sample)
            precondition(expected == true, "Expected blank for sample: \(sample.debugDescription)")
            precondition(actual == expected, "isBlank mismatch for blank sample: \(sample.debugDescription)")
        }

        let nonBlankSamples = [
            "a",
            "  hello  ",
            "こんにちは",
            "\u{200B}a",
            "\u{FEFF}テスト",
            " \u{0301}",
            "\n  \u{200B}x\r\n",
            "👍",
        ]

        for sample in nonBlankSamples {
            let expected = AutoLearnTextNormalizer.accessibilityComparable(sample).isEmpty
            let actual = AutoLearnTextNormalizer.isBlank(sample)
            precondition(expected == false, "Expected non-blank for sample: \(sample.debugDescription)")
            precondition(actual == expected, "isBlank mismatch for non-blank sample: \(sample.debugDescription)")
        }

        print("PASS isBlank matches accessibilityComparable.isEmpty")
    }

    private static func testClipboardRestoreCarryForward() {
        var tracker = ClipboardRestoreSessionTracker<String>()
        var captureCount = 0

        let firstPending = tracker.takePending()
        precondition(firstPending == nil)
        let firstSaved = tracker.resolveSnapshotForNextPaste(
            pending: firstPending,
            shouldRestoreClipboard: true,
            pasteboardStillOwned: { _, _ in preconditionFailure("No pending session expected") },
            captureCurrentClipboard: {
                captureCount += 1
                return "user-original"
            },
            emptySnapshot: ""
        )
        precondition(firstSaved == "user-original")
        precondition(captureCount == 1)
        tracker.registerScheduledRestore(snapshot: firstSaved, expectedText: "paste-1", sessionID: "s1")

        let secondPending = tracker.takePending()
        let secondSaved = tracker.resolveSnapshotForNextPaste(
            pending: secondPending,
            shouldRestoreClipboard: true,
            pasteboardStillOwned: { text, sessionID in text == "paste-1" && sessionID == "s1" },
            captureCurrentClipboard: {
                captureCount += 1
                return "paste-1"
            },
            emptySnapshot: ""
        )
        precondition(secondSaved == "user-original")
        precondition(captureCount == 1)
        tracker.registerScheduledRestore(snapshot: secondSaved, expectedText: "paste-2", sessionID: "s2")

        let thirdPending = tracker.takePending()
        let thirdSaved = tracker.resolveSnapshotForNextPaste(
            pending: thirdPending,
            shouldRestoreClipboard: true,
            pasteboardStillOwned: { text, sessionID in text == "paste-2" && sessionID == "s2" },
            captureCurrentClipboard: {
                captureCount += 1
                return "paste-2"
            },
            emptySnapshot: ""
        )
        precondition(thirdSaved == "user-original")
        precondition(captureCount == 1)
        tracker.registerScheduledRestore(snapshot: thirdSaved, expectedText: "paste-3", sessionID: "s3")

        // Stale sessions must never restore after a newer paste replaced them.
        precondition(tracker.completeRestoreIfCurrent(sessionID: "s1", pasteboardStillOwned: { _, _ in true }) == nil)
        precondition(tracker.completeRestoreIfCurrent(sessionID: "s2", pasteboardStillOwned: { _, _ in true }) == nil)

        let restored = tracker.completeRestoreIfCurrent(
            sessionID: "s3",
            pasteboardStillOwned: { text, sessionID in text == "paste-3" && sessionID == "s3" }
        )
        precondition(restored == "user-original")
        precondition(tracker.pending == nil)

        print("PASS clipboard restore carries forward initial snapshot across back-to-back pastes")
    }

    private static func testClipboardRestoreRespectsManualCopy() {
        var tracker = ClipboardRestoreSessionTracker<String>()
        tracker.registerScheduledRestore(snapshot: "user-original", expectedText: "paste-1", sessionID: "s1")

        // Manual copy between pastes breaks ownership, so the next paste snapshots
        // the user's new clipboard instead of reviving the stale initial snapshot.
        let pending = tracker.takePending()
        let saved = tracker.resolveSnapshotForNextPaste(
            pending: pending,
            shouldRestoreClipboard: true,
            pasteboardStillOwned: { _, _ in false },
            captureCurrentClipboard: { "user-manual-copy" },
            emptySnapshot: ""
        )
        precondition(saved == "user-manual-copy")
        tracker.registerScheduledRestore(snapshot: saved, expectedText: "paste-2", sessionID: "s2")

        // Manual copy after the final paste must skip restore without overwriting.
        let skipped = tracker.completeRestoreIfCurrent(
            sessionID: "s2",
            pasteboardStillOwned: { _, _ in false }
        )
        precondition(skipped == nil)
        precondition(tracker.pending == nil)

        // Disabled restore returns the empty snapshot without capturing.
        let disabled = tracker.resolveSnapshotForNextPaste(
            pending: nil,
            shouldRestoreClipboard: false,
            pasteboardStillOwned: { _, _ in true },
            captureCurrentClipboard: { preconditionFailure("Should not capture when disabled") },
            emptySnapshot: ""
        )
        precondition(disabled == "")

        print("PASS clipboard restore preserves user manual copy interruptions")
    }

    private static func testAutoSendObservationPolicy() {
        precondition(
            AutoLearnPasteObservationPolicy.action(
                isEnabled: false,
                commandPosted: true,
                sendKeyEnabled: false,
                hasProcessID: true
            ) == .ignore
        )
        precondition(
            AutoLearnPasteObservationPolicy.action(
                isEnabled: true,
                commandPosted: false,
                sendKeyEnabled: false,
                hasProcessID: true
            ) == .ignore
        )
        precondition(
            AutoLearnPasteObservationPolicy.action(
                isEnabled: true,
                commandPosted: true,
                sendKeyEnabled: true,
                hasProcessID: true
            ) == .finalizePreviousOnly
        )
        precondition(
            AutoLearnPasteObservationPolicy.action(
                isEnabled: true,
                commandPosted: true,
                sendKeyEnabled: true,
                hasProcessID: false
            ) == .finalizePreviousOnly
        )
        precondition(
            AutoLearnPasteObservationPolicy.action(
                isEnabled: true,
                commandPosted: true,
                sendKeyEnabled: false,
                hasProcessID: true
            ) == .finalizePreviousAndObserve
        )
        precondition(
            AutoLearnPasteObservationPolicy.action(
                isEnabled: true,
                commandPosted: true,
                sendKeyEnabled: false,
                hasProcessID: false
            ) == .finalizePreviousOnly
        )

        print("PASS auto-send suppresses new observation while finalizing previous session")
    }
}
