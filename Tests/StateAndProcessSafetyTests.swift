import Foundation

// AutoLearnReviewProposalStore を単体コンパイルするための最小スタブ。
enum AutoLearnSettings {
    static func clampedMinimumCorrections(_ value: Int) -> Int {
        min(max(value, 1), 3)
    }
}

enum AutoLearnLocalReviewPolicy {
    static func fitsLimits(source: String?, destination: String) -> Bool {
        !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func accepts(source: String?, destination: String) -> Bool {
        !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@main
struct StateAndProcessSafetyTests {
    static func require(_ condition: Bool, _ message: String) {
        guard condition else {
            fputs("FAIL \(message)\n", stderr)
            exit(1)
        }
    }

    static func main() async throws {
        testRecordingStateGuards()
        try await testAutoLearnDismissRollback()
        print("PASS all state and process safety tests")
    }

    private static func testRecordingStateGuards() {
        require(RecordingState.idle.allowsStartingRecordingWhenPanelHidden, ".idle must allow starting when panel hidden")
        for blockedState: RecordingState in [.starting, .recording, .transcribing, .enhancing, .busy] {
            require(
                !blockedState.allowsStartingRecordingWhenPanelHidden,
                "\(blockedState) must block starting when panel hidden"
            )
        }

        require(RecordingState.starting.isActiveRecordingSession, ".starting must be active recording session")
        require(RecordingState.recording.isActiveRecordingSession, ".recording must be active recording session")
        for inactiveState: RecordingState in [.idle, .transcribing, .enhancing, .busy] {
            require(
                !inactiveState.isActiveRecordingSession,
                "\(inactiveState) must not be active recording session"
            )
        }

        var isShortcutPressed = false
        var isPanelVisible = true
        var state: RecordingState = .recording
        let isHandsFree = { !isShortcutPressed && isPanelVisible && state.isActiveRecordingSession }

        require(isHandsFree(), "active visible recording without held key must be hands-free")
        isPanelVisible = false
        state = .idle
        require(!isHandsFree(), "external dismissal must immediately clear hands-free state")
        require(state.allowsStartingRecordingWhenPanelHidden, "next hybrid press after dismissal must start recording")
        print("PASS recording state guards and hands-free state synchronization")
    }

    private static func testAutoLearnDismissRollback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voiceink-dismiss-test-\(UUID().uuidString)")
        let proposalsDir = root.appendingPathComponent("proposals", isDirectory: true)
        let dismissedDir = root.appendingPathComponent("dismissed", isDirectory: true)
        try FileManager.default.createDirectory(at: proposalsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dismissedDir, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: proposalsDir.path)
            try? FileManager.default.removeItem(at: root)
        }

        let proposalsURL = proposalsDir.appendingPathComponent("auto-learn-suggestions.json")
        let dismissedURL = dismissedDir.appendingPathComponent("auto-learn-dismissed-corrections.json")
        let store = AutoLearnReviewProposalStore(fileURL: proposalsURL, dismissedPairsFileURL: dismissedURL)

        let candidateID = UUID()
        let candidate = AutoLearnReviewCandidate(
            candidateID: candidateID,
            originalText: "おんせい にゅうりょく",
            correctedText: "音声入力"
        )
        let decision = AutoLearnReviewDecision(
            candidateID: candidateID,
            learningAction: .addReplacementOnly,
            incorrectTextToReplace: "おんせい",
            correctedVocabularyTerm: "音声"
        )

        let added = try await store.update(
            decisions: [decision],
            candidates: [candidate],
            minimumCorrections: 1,
            eligibleDecisions: [decision]
        )
        require(added == 1, "expected 1 suggestion to be created")
        let before = try await store.all()
        require(before.count == 1, "expected 1 suggestion before dismiss")

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: proposalsDir.path)

        var didThrow = false
        do {
            try await store.dismiss(before[0])
        } catch {
            didThrow = true
        }
        require(didThrow, "dismiss must throw when saving suggestions fails")

        let afterFailure = try await store.all()
        require(afterFailure == before, "in-memory suggestions must roll back when dismiss save fails")

        if FileManager.default.fileExists(atPath: dismissedURL.path) {
            let persistedDismissed = try JSONDecoder().decode([String].self, from: Data(contentsOf: dismissedURL))
            require(persistedDismissed.isEmpty, "dismissedPairs file must roll back to empty when save fails")
        }
        print("PASS AutoLearnReviewProposalStore.dismiss rolls back memory and disk on save failure")
    }
}
