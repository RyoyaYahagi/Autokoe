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
        try await testScopedReview(in: tempDir)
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
    @MainActor
    static func testScopedReview(in root: URL) async throws {
        let proposals = root.appendingPathComponent("global-proposals.json")
        let store = AutoLearnReviewProposalStore(fileURL: proposals)
        let token1 = UUID()
        let token2 = UUID()
        let common = "GitHub"
        func observe(_ source: String, _ target: String, _ observation: UUID, threshold: Int = 2) async throws {
            let candidate = AutoLearnReviewCandidate(candidateID: UUID(), originalText: source,
                correctedText: target, observationID: observation)
            let decision = AutoLearnReviewDecision(candidateID: candidate.candidateID,
                learningAction: .addReplacementOnly, incorrectTextToReplace: source,
                correctedVocabularyTerm: target)
            let existing = try await store.countedSuggestions()
            _ = try await store.update(decisions: [decision], candidates: [candidate],
                minimumCorrections: threshold, eligibleDecisions: existing + [decision])
        }

        // Different source terms and replay of the same observation do not reach threshold.
        try await observe("ギットハブ", common, token1)
        try await observe("ギツトハブ", common, token2)
        try await observe("ギットハブ", common, token1)
        require(try await store.all().isEmpty, "different source and retry must not reach threshold")

        // Second distinct recording for the same pair promotes exactly one row.
        try await observe("ギットハブ", common, token2)
        let promoted = try await store.all()
        require(promoted.count == 1 && promoted[0].observationCount == 2,
            "two different dictations for same pair promote exactly one row")

        let file = root.appendingPathComponent("test-approved-rules.json")
        let rules = AutoLearnApprovedRuleStore(fileURL: file)
        require(try rules.list().isEmpty, "observation/review must not auto-approve")

        // "今回だけ" consumes current proposal without registering a rule or blocking future counts.
        try await store.removeApprovedSuggestion(promoted[0])
        require(try await store.all().isEmpty, "once removes current review row")
        require(try rules.list().isEmpty, "once must not persist a rule")
        try await observe("ギットハブ", common, UUID(), threshold: 1)
        let reappeared = try await store.all().filter { $0.originals.first?.text == "ギットハブ" }
        require(reappeared.count == 1, "once must not block future re-observation")

        // Dismiss blocks the pair globally without affecting different source pairs.
        try await store.dismiss(reappeared[0])
        try await observe("ギットハブ", common, UUID(), threshold: 1)
        require(try await store.all().filter { $0.originals.first?.text == "ギットハブ" }.isEmpty,
            "dismissal blocks the pair globally")
        require(try await store.all().contains { $0.originals.first?.text == "ギツトハブ" },
            "dismissal must not suppress a different source pair")

        // Explicit approval applies globally, respects manual dictionary precedence, avoids cascades, rejects cycles, and supports undo.
        require(try rules.approve(source: "repo", destination: "GitHub"),
            "explicit approval creates global entry")
        require(try rules.applying(to: "repo repository REPO") == "GitHub repository GitHub",
            "non-cascading matching and ASCII word boundaries")
        require(try rules.applying(to: "repo", excludingSourceKeys: ["repo"]) == "repo",
            "manual dictionary takes precedence over approved AutoLearn rule")
        require(try rules.approve(source: "GitHub", destination: "Hub"),
            "second non-cyclic entry")
        require(try rules.applying(to: "repo GitHub") == "GitHub Hub",
            "approved replacements do not feed subsequent replacements")
        do {
            _ = try rules.approve(source: "Hub", destination: "repo")
            require(false, "rule cycles must be rejected")
        } catch AutoLearnApprovedRuleStore.StoreError.invalidRule {}
        require(try rules.approve(source: "repo", destination: "Source"),
            "later explicit approval may update its pair")
        let reopened = AutoLearnApprovedRuleStore(fileURL: file)
        require(try reopened.applying(to: "repo") == "Source",
            "approved rule persists on restart")
        require(try reopened.undoLatest()?.destination == "Source", "undo persists on restart")
        require(try reopened.applying(to: "repo GitHub") == "GitHub Hub",
            "undo restores previous pair and preserves unrelated rule")

        // Legacy app-split counts merge by Set<UUID> union without double-counting same observationID.
        let legacyProposals = root.appendingPathComponent("legacy-scoped-proposals.json")
        let obsA = UUID()
        let obsB = UUID()
        let legacyProposalsJSON = """
        {
          "corrections": [
            {
              "count": 1,
              "originals": [
                {
                  "candidateID": "\(UUID().uuidString)",
                  "id": "\(UUID().uuidString)",
                  "inputScope": { "bundleID": "org.example.notes", "name": "Notes" },
                  "pairObservations": ["\(obsA.uuidString)"],
                  "text": "ギットハブ"
                },
                {
                  "candidateID": "\(UUID().uuidString)",
                  "id": "\(UUID().uuidString)",
                  "inputScope": { "bundleID": "org.example.mail", "name": "Mail" },
                  "pairObservations": ["\(obsA.uuidString)", "\(obsB.uuidString)"],
                  "text": "ギットハブ"
                }
              ],
              "replacementText": "GitHub"
            }
          ]
        }
        """
        try Data(legacyProposalsJSON.utf8).write(to: legacyProposals)
        let migratedProposals = AutoLearnReviewProposalStore(
            fileURL: legacyProposals,
            dismissedPairsFileURL: root.appendingPathComponent("legacy-dismissed.json")
        )
        let counted = try await migratedProposals.countedSuggestions()
        require(counted.count == 1, "legacy app-split counts must merge into one pair")
        _ = try await migratedProposals.update(decisions: [], candidates: [],
            minimumCorrections: 2, eligibleDecisions: counted)
        let mergedSuggestions = try await migratedProposals.all()
        require(mergedSuggestions.count == 1 && mergedSuggestions[0].observationCount == 2,
            "merged legacy pair observations deduplicate shared observationID and promote at threshold")

        // Legacy app-scoped rules migrate safely to global rules with backup, conflict resolution, and cycle guard.
        let legacyRulesURL = root.appendingPathComponent("legacy-scoped-rules-v1.json")
        let migratedRulesURL = root.appendingPathComponent("migrated-approved-rules-v1.json")
        let idOld = UUID()
        let idNew = UUID()
        let idCycle = UUID()
        let legacyRulesJSON = """
        {
          "edits": [
            {
              "after": {
                "destination": "OldDest",
                "id": "\(idOld.uuidString)",
                "scope": { "bundleID": "org.example.notes", "name": "Notes" },
                "source": "alpha"
              }
            },
            {
              "after": {
                "destination": "NewDest",
                "id": "\(idNew.uuidString)",
                "scope": { "bundleID": "org.example.mail", "name": "Mail" },
                "source": "alpha"
              }
            }
          ],
          "rules": [
            {
              "destination": "OldDest",
              "id": "\(idOld.uuidString)",
              "scope": { "bundleID": "org.example.notes", "name": "Notes" },
              "source": "alpha"
            },
            {
              "destination": "NewDest",
              "id": "\(idNew.uuidString)",
              "scope": { "bundleID": "org.example.mail", "name": "Mail" },
              "source": "alpha"
            },
            {
              "destination": "alpha",
              "id": "\(idCycle.uuidString)",
              "scope": { "bundleID": "org.example.chat", "name": "Chat" },
              "source": "NewDest"
            }
          ]
        }
        """
        try Data(legacyRulesJSON.utf8).write(to: legacyRulesURL)
        let migratedStore = AutoLearnApprovedRuleStore(fileURL: migratedRulesURL, legacyScopedFileURL: legacyRulesURL)
        require(try migratedStore.applying(to: "alpha NewDest") == "NewDest NewDest",
            "latest conflicting scoped rule wins and cross-app cycle is skipped")
        require(FileManager.default.fileExists(atPath: legacyRulesURL.appendingPathExtension("pre-global-scope.backup").path),
            "legacy scoped rules must be backed up before migration")
        require(try migratedStore.undoLatest()?.destination == "NewDest",
            "migrated edit history remains undoable")

        // Corrupt file must never be overwritten silently.
        try Data("{malformed".utf8).write(to: file)
        let unreadable = AutoLearnApprovedRuleStore(fileURL: file)
        do {
            _ = try unreadable.approve(source: "repo", destination: "Source")
            require(false, "corrupt file must never be overwritten silently")
        } catch AutoLearnApprovedRuleStore.StoreError.incompatibleData {}
        require(try String(contentsOf: file, encoding: .utf8) == "{malformed", "keep recovery material")
        print("PASS AutoLearn pair-only counting, legacy migration, consent, once, global apply, undo and corrupt storage")
    }
}
