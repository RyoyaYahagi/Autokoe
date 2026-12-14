import Foundation

@main
struct AutoLearnStorageTests {
    static func require(_ condition: Bool, _ message: String) {
        guard condition else {
            print("FAIL \(message)")
            exit(1)
        }
    }

    static func main() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceink-auto-learn-storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try await testPendingQueueLifecycle(in: tempDir)
        try await testPendingQueueBoundaryAndRepair(in: tempDir)
        try await testProposalStorePersistenceAndDismissal(in: tempDir)
        try await testProposalStoreRepair(in: tempDir)
    }

    static func testPendingQueueLifecycle(in root: URL) async throws {
        let queueURL = root.appendingPathComponent("pending-queue.json")
        let archiveURL = root.appendingPathComponent("incompatible-archive.json")

        let queue = AutoLearnPendingQueue(fileURL: queueURL, archiveFileURL: archiveURL)
        require(try await queue.pendingCount() == 0, "fresh queue must start empty")
        require(try await queue.outstandingCount() == 0, "fresh queue must have zero outstanding")
        require(try await !queue.dataHealth().needsRepair, "missing queue file must be healthy")

        let inserted = try await queue.enqueue([
            DetectedCorrectionCandidate(originalText: "   ", correctedText: "GitHub"),
            DetectedCorrectionCandidate(originalText: "ギットハブ", correctedText: ""),
            DetectedCorrectionCandidate(originalText: " ギットハブ ", correctedText: " GitHub "),
            DetectedCorrectionCandidate(originalText: "ギットハブ", correctedText: "GitHub")
        ])
        require(inserted == 1, "enqueue must ignore blanks and deduplicate within one batch")

        let reopened = AutoLearnPendingQueue(fileURL: queueURL, archiveFileURL: archiveURL)
        require(try await reopened.pendingCount() == 1, "enqueued record must persist across reopen")

        let claimed = try await reopened.claimAllPending()
        require(claimed.count == 1, "claimAllPending must claim persisted entry")
        require(claimed[0].originalText == "ギットハブ" && claimed[0].correctedText == "GitHub",
            "claimed candidate must be trimmed")
        require(try await reopened.pendingCount() == 0, "claimed entry must leave pending state")
        require(try await reopened.outstandingCount() == 1, "claimed entry must remain outstanding")

        let afterCrash = AutoLearnPendingQueue(fileURL: queueURL, archiveFileURL: archiveURL)
        try await afterCrash.recoverInterruptedReviews()
        require(try await afterCrash.pendingCount() == 1, "interrupted reviewing entries must recover to pending")

        let reclaimed = try await afterCrash.claimAllPending()
        require(reclaimed.count == 1, "recovered entry must be claimable again")
        try await afterCrash.release([reclaimed[0].candidateID])
        require(try await afterCrash.pendingCount() == 1, "release must return reviewing entry to pending")

        try await afterCrash.remove([reclaimed[0].candidateID])
        require(try await afterCrash.outstandingCount() == 0, "remove must delete persisted entry")
        print("PASS AutoLearnPendingQueue persistence, recovery, release and removal")
    }

    static func testPendingQueueBoundaryAndRepair(in root: URL) async throws {
        // Mixed array: one valid entry alongside one malformed entry must not strand the queue.
        let mixedURL = root.appendingPathComponent("mixed-queue.json")
        let validID = UUID().uuidString
        let mixedJSON = """
        [
          {"candidateID": "\(validID)", "originalText": "ギットハブ", "correctedText": "GitHub", "reviewStatus": "pending"},
          {"candidateID": "not-a-uuid", "reviewStatus": "pending"}
        ]
        """
        try Data(mixedJSON.utf8).write(to: mixedURL)
        let mixedQueue = AutoLearnPendingQueue(fileURL: mixedURL)
        require(try await mixedQueue.pendingCount() == 1, "valid queue entry must survive malformed sibling record")

        let corruptURL = root.appendingPathComponent("corrupt-queue.json")
        try Data("{not-json-array".utf8).write(to: corruptURL)
        let corruptQueue = AutoLearnPendingQueue(fileURL: corruptURL)
        require(try await corruptQueue.dataHealth().needsRepair, "corrupt queue file must report needsRepair")
        try await corruptQueue.repairDamagedData()
        require(try await !corruptQueue.dataHealth().needsRepair, "repaired queue must be healthy")
        require(try await corruptQueue.pendingCount() == 0, "repaired queue must load as empty")
        print("PASS AutoLearnPendingQueue partial-record tolerance and repair")
    }

    static func testProposalStorePersistenceAndDismissal(in root: URL) async throws {
        let storeURL = root.appendingPathComponent("suggestions.json")
        let dismissedURL = root.appendingPathComponent("dismissed.json")
        let store = AutoLearnReviewProposalStore(fileURL: storeURL, dismissedPairsFileURL: dismissedURL)

        require(try await store.all().isEmpty, "fresh proposal store must start empty")
        require(try await !store.dataHealth().needsRepair, "missing proposal files must be healthy")

        let obs1 = UUID()
        let cand1 = AutoLearnReviewCandidate(
            candidateID: UUID(), originalText: "ギットハブ", correctedText: "GitHub", observationID: obs1)
        let dec1 = AutoLearnReviewDecision(
            candidateID: cand1.candidateID, learningAction: .addReplacementOnly,
            incorrectTextToReplace: "ギットハブ", correctedVocabularyTerm: "GitHub")
        let added1 = try await store.update(
            decisions: [dec1], candidates: [cand1], minimumCorrections: 2,
            eligibleDecisions: [dec1])
        require(added1 == 0, "first observation below threshold must not surface suggestion")
        require(try await store.all().isEmpty, "suggestion must stay hidden before minimumCorrections")
        require(try await store.countedSuggestions().count == 1, "first observation must still be counted")

        // Repeating the same observationID must not double-count within a single dictation.
        let duplicateCand = AutoLearnReviewCandidate(
            candidateID: UUID(), originalText: "ギットハブ", correctedText: "GitHub", observationID: obs1)
        let duplicateDec = AutoLearnReviewDecision(
            candidateID: duplicateCand.candidateID, learningAction: .addReplacementOnly,
            incorrectTextToReplace: "ギットハブ", correctedVocabularyTerm: "GitHub")
        _ = try await store.update(
            decisions: [duplicateDec], candidates: [duplicateCand], minimumCorrections: 2,
            eligibleDecisions: [duplicateDec])
        require(try await store.all().isEmpty, "same observationID must not increment count twice")

        let cand2 = AutoLearnReviewCandidate(
            candidateID: UUID(), originalText: "ギットハブ", correctedText: "GitHub", observationID: UUID())
        let dec2 = AutoLearnReviewDecision(
            candidateID: cand2.candidateID, learningAction: .addReplacementOnly,
            incorrectTextToReplace: "ギットハブ", correctedVocabularyTerm: "GitHub")
        let added2 = try await store.update(
            decisions: [dec2], candidates: [cand2], minimumCorrections: 2,
            eligibleDecisions: [dec2])
        require(added2 == 1, "second distinct observation must promote suggestion")

        let reopened = AutoLearnReviewProposalStore(fileURL: storeURL, dismissedPairsFileURL: dismissedURL)
        let suggestions = try await reopened.all()
        require(suggestions.count == 1 && suggestions[0].replacementText == "GitHub",
            "promoted suggestion must persist across reopen")

        try await reopened.dismiss(suggestions[0])
        require(try await reopened.all().isEmpty, "dismissed suggestion must be removed")

        let afterDismiss = AutoLearnReviewProposalStore(fileURL: storeURL, dismissedPairsFileURL: dismissedURL)
        let cand3 = AutoLearnReviewCandidate(
            candidateID: UUID(), originalText: "ギットハブ", correctedText: "GitHub", observationID: UUID())
        let dec3 = AutoLearnReviewDecision(
            candidateID: cand3.candidateID, learningAction: .addReplacementOnly,
            incorrectTextToReplace: "ギットハブ", correctedVocabularyTerm: "GitHub")
        _ = try await afterDismiss.update(
            decisions: [dec3], candidates: [cand3], minimumCorrections: 1,
            eligibleDecisions: [dec3])
        require(try await afterDismiss.all().isEmpty, "dismissed pair must stay suppressed after reopen")

        // Verify approval removal separately on a fresh pair.
        let approveCand = AutoLearnReviewCandidate(
            candidateID: UUID(), originalText: "ボイスインク", correctedText: "VoiceInk", observationID: UUID())
        let approveDec = AutoLearnReviewDecision(
            candidateID: approveCand.candidateID, learningAction: .addReplacementOnly,
            incorrectTextToReplace: "ボイスインク", correctedVocabularyTerm: "VoiceInk")
        _ = try await afterDismiss.update(
            decisions: [approveDec], candidates: [approveCand], minimumCorrections: 1,
            eligibleDecisions: [approveDec])
        let pendingApproval = try await afterDismiss.all()
        require(pendingApproval.count == 1, "new pair must surface at threshold 1")
        try await afterDismiss.removeApprovedSuggestion(pendingApproval[0])
        require(try await afterDismiss.all().isEmpty, "approved suggestion must be removed")
        print("PASS AutoLearnReviewProposalStore threshold, persistence, dismissal and approval removal")
    }

    static func testProposalStoreRepair(in root: URL) async throws {
        let storeURL = root.appendingPathComponent("corrupt-suggestions.json")
        let dismissedURL = root.appendingPathComponent("corrupt-dismissed.json")
        try Data("{corrupt".utf8).write(to: storeURL)
        try Data("{corrupt".utf8).write(to: dismissedURL)

        let store = AutoLearnReviewProposalStore(fileURL: storeURL, dismissedPairsFileURL: dismissedURL)
        let health = try await store.dataHealth()
        require(health.needsRepair && health.resetsDismissals,
            "corrupt dismissed file must flag both needsRepair and resetsDismissals")

        try await store.repairDamagedData()
        let repairedHealth = try await store.dataHealth()
        require(!repairedHealth.needsRepair && !repairedHealth.resetsDismissals,
            "repaired proposal store must report healthy")
        require(try await store.all().isEmpty, "repaired proposal store must load empty")
        print("PASS AutoLearnReviewProposalStore corrupt-file detection and repair")
    }
}
