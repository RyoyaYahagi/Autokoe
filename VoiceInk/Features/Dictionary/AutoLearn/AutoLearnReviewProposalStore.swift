import Foundation

actor AutoLearnReviewProposalStore {
    private struct LegacyInputScope: Codable, Equatable {
        let bundleID: String
    }

    private struct ObservedOriginal: Codable, Equatable {
        var id: UUID
        var candidateID: UUID
        var text: String
        var suggestionOrder: Int?
        var originalContext: String? = nil
        var correctedContext: String? = nil
        // Legacy field decoded only to filter app-scoped dismissals during migration, then stripped.
        var inputScope: LegacyInputScope? = nil
        // Legacy destination totals cannot say how many times this pair occurred.
        var pairObservations: Set<UUID>? = nil
        var lastObservedAt: Date
        var totalObservationCount: Int

        var effectiveObservationCount: Int {
            max(totalObservationCount, pairObservations?.count ?? 0)
        }

        private enum CodingKeys: String, CodingKey {
            case id
            case candidateID
            case text
            case suggestionOrder
            case originalContext
            case correctedContext
            case inputScope
            case pairObservations
            case lastObservedAt
            case totalObservationCount
        }

        init(
            id: UUID,
            candidateID: UUID,
            text: String,
            suggestionOrder: Int?,
            originalContext: String? = nil,
            correctedContext: String? = nil,
            inputScope: LegacyInputScope? = nil,
            pairObservations: Set<UUID>? = nil,
            lastObservedAt: Date = Date(),
            totalObservationCount: Int? = nil
        ) {
            self.id = id
            self.candidateID = candidateID
            self.text = text
            self.suggestionOrder = suggestionOrder
            self.originalContext = originalContext
            self.correctedContext = correctedContext
            self.inputScope = inputScope
            self.pairObservations = pairObservations
            self.lastObservedAt = lastObservedAt
            self.totalObservationCount = totalObservationCount ?? (pairObservations?.count ?? 0)
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            candidateID = try container.decode(UUID.self, forKey: .candidateID)
            text = try container.decode(String.self, forKey: .text)
            suggestionOrder = try container.decodeIfPresent(Int.self, forKey: .suggestionOrder)
            originalContext = try container.decodeIfPresent(String.self, forKey: .originalContext)
            correctedContext = try container.decodeIfPresent(String.self, forKey: .correctedContext)
            inputScope = try container.decodeIfPresent(LegacyInputScope.self, forKey: .inputScope)
            pairObservations = try container.decodeIfPresent(Set<UUID>.self, forKey: .pairObservations)
            lastObservedAt = try container.decodeIfPresent(Date.self, forKey: .lastObservedAt) ?? Date()
            let decodedTotal = try container.decodeIfPresent(Int.self, forKey: .totalObservationCount)
            totalObservationCount = max(decodedTotal ?? 0, pairObservations?.count ?? 0)
        }

        func decision(replacementText: String) -> AutoLearnReviewDecision {
            AutoLearnReviewDecision(candidateID: candidateID, learningAction: .addReplacementOnly,
                incorrectTextToReplace: text, correctedVocabularyTerm: replacementText)
        }
    }

    private struct CountedReplacement: Codable, Equatable {
        let replacementText: String
        var count: Int
        var originals: [ObservedOriginal]
        var lastObservationID: UUID? = nil
        var observationIDs: Set<UUID>? = nil
    }

    private struct StoredState: Codable {
        let corrections: [CountedReplacement]
    }

    private struct DecodedState {
        let corrections: [CountedReplacement]
        var dismissedPairs: Set<String>? = nil
        var needsMigration = false
    }

    private struct LegacyCountedCorrection: Decodable {
        let count: Int
        let lastCandidateID: UUID
        let proposal: AutoLearnReviewProposal
    }

    private struct LegacyCountedState: Decodable {
        let proposals: [AutoLearnReviewProposal]
        let correctionCounts: [String: LegacyCountedCorrection]
        let destinationCounts: [String: Int]?
    }

    private struct LegacyProposalState: Decodable {
        let proposals: [AutoLearnReviewProposal]
        let dismissedPairs: [String]
    }

    private static let maximumTrackedPairObservations = 20
    private static let unpromotedExpirationInterval: TimeInterval = 30 * 86_400
    private static let maximumUnpromotedPairs = 200
    private static let maximumPromotedSuggestions = 50

    private let fileManager: FileManager
    private let fileURL: URL
    private let dismissedPairsFileURL: URL
    private let legacyFileURLs: [(old: URL, new: URL)]
    private var corrections: [CountedReplacement] = []
    private var dismissedPairs = Set<String>()
    private var isLoaded = false

    init(fileManager: FileManager = .default, fileURL: URL? = nil, dismissedPairsFileURL: URL? = nil) {
        self.fileManager = fileManager
        let proposalsURL = fileURL ?? AppDirectories.data
            .appendingPathComponent("auto-learn-suggestions.json")
        self.fileURL = proposalsURL
        let dismissedURL = dismissedPairsFileURL ?? proposalsURL.deletingLastPathComponent()
            .appendingPathComponent("auto-learn-dismissed-corrections.json")
        self.dismissedPairsFileURL = dismissedURL
        var legacyFiles: [(old: URL, new: URL)] = []
        if fileURL == nil {
            legacyFiles.append((proposalsURL.deletingLastPathComponent()
                .appendingPathComponent("auto-learn-review-proposals.json"), proposalsURL))
        }
        if fileURL == nil, dismissedPairsFileURL == nil {
            legacyFiles.append((dismissedURL.deletingLastPathComponent()
                .appendingPathComponent("auto-learn-dismissed-pairs.json"), dismissedURL))
        }
        legacyFileURLs = legacyFiles
    }

    func all() throws -> [AutoLearnSuggestion] {
        try loadIfNeeded()
        var visible: [(lastObservedAt: Date, count: Int, order: Int, suggestion: AutoLearnSuggestion)] = []
        for correction in corrections {
            for original in correction.originals {
                let count = original.effectiveObservationCount
                guard let order = original.suggestionOrder, count > 0,
                    AutoLearnReviewEligibility.accepts(source: original.text,
                        destination: correction.replacementText) else { continue }
                let item = AutoLearnSuggestion.Original(id: original.id, text: original.text,
                    originalContext: original.originalContext, correctedContext: original.correctedContext)
                let suggestion = AutoLearnSuggestion(replacementText: correction.replacementText,
                    originals: [item], observationCount: count)
                visible.append((original.lastObservedAt, count, order, suggestion))
            }
        }
        visible.sort { lhs, rhs in
            if lhs.lastObservedAt != rhs.lastObservedAt {
                return lhs.lastObservedAt > rhs.lastObservedAt
            }
            if lhs.count != rhs.count {
                return lhs.count > rhs.count
            }
            if lhs.order != rhs.order {
                return lhs.order > rhs.order
            }
            return lhs.suggestion.id < rhs.suggestion.id
        }
        return visible.map { $0.suggestion }
    }

    func matching(_ suggestion: AutoLearnSuggestion) throws -> AutoLearnSuggestion? {
        try all().first {
            $0.originalIDs == suggestion.originalIDs && $0.replacementText == suggestion.replacementText
                && $0.originals.map(\.text) == suggestion.originals.map(\.text)
        }
    }

    func countedSuggestions() throws -> [AutoLearnReviewDecision] {
        try loadIfNeeded()
        return corrections.flatMap { correction in
            correction.originals.map { $0.decision(replacementText: correction.replacementText) }
        }
    }

    func dataHealth() throws -> AutoLearnDataHealth {
        try AutoLearnDataRepair.health(of: dataFiles)
    }

    func repairDamagedData() throws {
        try AutoLearnDataRepair.repair(dataFiles) {
            corrections = []
            dismissedPairs = []
            isLoaded = false
        }
    }

    private var dataFiles: [AutoLearnDataRepair.File] {
        [(fileURL, false), (dismissedPairsFileURL, true)].map { url, resetsDismissals in
            let legacy = legacyFileURLs.first { $0.new == url }?.old
            let resolved = !fileManager.fileExists(atPath: url.path) ? legacy ?? url : url
            return AutoLearnDataRepair.File(url: resolved, resetsDismissals: resetsDismissals,
                initialData: {
                    resetsDismissals ? Data("[]".utf8) : try JSONEncoder().encode(StoredState(corrections: []))
                }, validate: { data in
                    if resetsDismissals {
                        _ = try JSONDecoder().decode([String].self, from: data)
                    } else {
                        _ = try Self.decodeState(from: data)
                    }
                })
        }
    }

    @discardableResult
    func update(
        decisions: [AutoLearnReviewDecision] = [],
        candidates: [AutoLearnReviewCandidate] = [],
        minimumCorrections: Int,
        eligibleDecisions: [AutoLearnReviewDecision],
        now: Date = Date()
    ) throws -> Int {
        try loadIfNeeded()
        let threshold = AutoLearnSettings.clampedMinimumCorrections(minimumCorrections)
        let candidatesByID = Dictionary(candidates.map { ($0.candidateID, $0) },
            uniquingKeysWith: { first, _ in first })
        let snapshot = corrections
        let updatedDismissedPairs = dismissedPairs
        let previousSuggestionIDs = suggestedReplacementIDs
        let eligiblePairs = Set(eligibleDecisions.map {
            Self.correctionKey(source: $0.incorrectTextToReplace, destination: $0.correctedVocabularyTerm)
        })

        for decision in decisions {
            guard decision.learningAction == .addReplacementOnly,
                let candidate = candidatesByID[decision.candidateID],
                let source = decision.incorrectTextToReplace,
                let destination = decision.correctedVocabularyTerm,
                AutoLearnReviewEligibility.accepts(source: source, destination: destination),
                eligiblePairs.contains(Self.correctionKey(source: source, destination: destination)),
                !Self.isDismissed(source: source, destination: destination, in: updatedDismissedPairs)
            else { continue }

            let replacement = WordReplacementVariants.destinationKey(for: destination)
            let key = WordReplacementVariants.key(for: source)
            let index: Int
            if let existing = corrections.firstIndex(where: { $0.replacementText == replacement }) {
                index = existing
            } else {
                index = corrections.endIndex
                corrections.append(CountedReplacement(replacementText: replacement, count: 1, originals: []))
            }
            var correction = corrections[index]
            let pairIndex: Int
            if let existing = correction.originals.firstIndex(where: {
                WordReplacementVariants.key(for: $0.text) == key
            }) {
                pairIndex = existing
            } else {
                pairIndex = correction.originals.endIndex
                correction.originals.append(ObservedOriginal(id: UUID(), candidateID: candidate.candidateID,
                    text: source.trimmingCharacters(in: .whitespacesAndNewlines)
                        .precomposedStringWithCanonicalMapping,
                    suggestionOrder: nil,
                    lastObservedAt: now,
                    totalObservationCount: 0))
            }
            var pair = correction.originals[pairIndex]
            var observations = pair.pairObservations ?? []
            // A replay of one physical observation never increases the count.
            // Each source -> destination pair has independent evidence across recordings.
            let id = candidate.observationID ?? candidate.candidateID
            if !observations.contains(id) {
                if observations.count >= Self.maximumTrackedPairObservations,
                    let evicted = observations.min(by: { $0.uuidString < $1.uuidString }) {
                    observations.remove(evicted)
                }
                observations.insert(id)
                pair.totalObservationCount = max(pair.effectiveObservationCount + 1, observations.count)
            } else {
                pair.totalObservationCount = max(pair.totalObservationCount, observations.count)
            }
            pair.pairObservations = observations
            pair.lastObservedAt = now
            pair.candidateID = candidate.candidateID
            pair.originalContext = candidate.originalText
            pair.correctedContext = candidate.correctedText
            pair.inputScope = nil
            correction.originals[pairIndex] = pair
            correction.count = max(correction.count, pair.effectiveObservationCount) // legacy decoding only
            corrections[index] = correction
        }

        var order = nextSuggestionOrder
        for index in corrections.indices {
            var correction = corrections[index]
            let destination = correction.replacementText
            correction.originals.removeAll {
                let key = Self.correctionKey(source: $0.text, destination: destination)
                return !eligiblePairs.contains(key)
                    || Self.isDismissed(source: $0.text, destination: destination, in: updatedDismissedPairs)
            }
            for originalIndex in correction.originals.indices {
                if correction.originals[originalIndex].effectiveObservationCount < threshold {
                    correction.originals[originalIndex].suggestionOrder = nil
                } else if correction.originals[originalIndex].suggestionOrder == nil {
                    correction.originals[originalIndex].suggestionOrder = order
                    order += 1
                }
            }
            corrections[index] = correction
        }
        pruneOverflowAndExpired(now: now)
        corrections.removeAll { $0.originals.isEmpty }
        guard corrections != snapshot else { return 0 }
        try saveChanges(restoring: snapshot)
        return suggestedReplacementIDs.subtracting(previousSuggestionIDs).count
    }

    private func pruneOverflowAndExpired(now: Date) {
        for index in corrections.indices {
            corrections[index].originals.removeAll { original in
                original.suggestionOrder == nil
                    && now.timeIntervalSince(original.lastObservedAt) >= Self.unpromotedExpirationInterval
            }
        }

        var unpromoted: [(id: UUID, lastObservedAt: Date, count: Int)] = []
        var promoted: [(id: UUID, count: Int, lastObservedAt: Date, order: Int)] = []
        for correction in corrections {
            for original in correction.originals {
                if let order = original.suggestionOrder {
                    promoted.append((original.id, original.effectiveObservationCount, original.lastObservedAt, order))
                } else {
                    unpromoted.append((original.id, original.lastObservedAt, original.effectiveObservationCount))
                }
            }
        }

        var idsToRemove = Set<UUID>()
        if unpromoted.count > Self.maximumUnpromotedPairs {
            unpromoted.sort { lhs, rhs in
                if lhs.lastObservedAt != rhs.lastObservedAt {
                    return lhs.lastObservedAt < rhs.lastObservedAt
                }
                if lhs.count != rhs.count {
                    return lhs.count < rhs.count
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            let excess = unpromoted.count - Self.maximumUnpromotedPairs
            for item in unpromoted.prefix(excess) {
                idsToRemove.insert(item.id)
            }
        }

        if promoted.count > Self.maximumPromotedSuggestions {
            promoted.sort { lhs, rhs in
                if lhs.count != rhs.count {
                    return lhs.count < rhs.count
                }
                if lhs.lastObservedAt != rhs.lastObservedAt {
                    return lhs.lastObservedAt < rhs.lastObservedAt
                }
                if lhs.order != rhs.order {
                    return lhs.order < rhs.order
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            let excess = promoted.count - Self.maximumPromotedSuggestions
            for item in promoted.prefix(excess) {
                idsToRemove.insert(item.id)
            }
        }

        guard !idsToRemove.isEmpty else { return }
        for index in corrections.indices {
            corrections[index].originals.removeAll { idsToRemove.contains($0.id) }
        }
    }

    /// Resolve only the exact shown pair. Competing destinations stay reviewable.
    func removeApprovedSuggestion(_ suggestion: AutoLearnSuggestion) throws {
        try resolve(suggestion, blockFuture: false)
    }

    func removeCompetingSuggestions(forOriginalKey originalKey: String) throws {
        try loadIfNeeded()
        let normalizedKey = WordReplacementVariants.key(for: originalKey)
        guard !normalizedKey.isEmpty else { return }
        let snapshot = corrections
        for index in corrections.indices {
            corrections[index].originals.removeAll {
                WordReplacementVariants.key(for: $0.text) == normalizedKey
            }
        }
        corrections.removeAll { $0.originals.isEmpty }
        guard corrections != snapshot else { return }
        try saveChanges(restoring: snapshot)
    }

    func clearPendingSuggestions() throws {
        try loadIfNeeded()
        let snapshot = corrections
        guard !corrections.isEmpty else { return }
        corrections = []
        try saveChanges(restoring: snapshot)
    }

    func dismiss(_ suggestion: AutoLearnSuggestion) throws {
        try resolve(suggestion, blockFuture: true)
    }

    private func resolve(_ suggestion: AutoLearnSuggestion, blockFuture: Bool) throws {
        guard let current = try matching(suggestion) else { return }
        let snapshot = corrections
        var updated = dismissedPairs
        if blockFuture {
            for original in current.originals {
                updated.insert(Self.correctionKey(source: original.text, destination: current.replacementText))
            }
        }
        let ids = current.originalIDs
        for index in corrections.indices {
            corrections[index].originals.removeAll { ids.contains($0.id) }
        }
        corrections.removeAll { $0.originals.isEmpty }
        try saveChanges(restoring: snapshot, dismissedPairs: updated)
    }

    private static func legacyScopedPairKey(source: String, destination: String, legacyScope: LegacyInputScope?) -> String? {
        guard let bundleID = legacyScope?.bundleID, !bundleID.isEmpty else { return nil }
        return correctionKey(source: source, destination: destination) + "\u{0}" + bundleID
    }

    private static func isDismissed(source: String, destination: String, legacyScope: LegacyInputScope? = nil,
        in pairs: Set<String>) -> Bool {
        if pairs.contains(correctionKey(source: source, destination: destination)) {
            return true
        }
        if let legacyKey = legacyScopedPairKey(source: source, destination: destination, legacyScope: legacyScope) {
            return pairs.contains(legacyKey)
        }
        return false
    }

    /// Preserve the complete old document, including vocabulary-only proposals
    /// that have no source from which a word replacement could be constructed.
    private func backUpBeforeMigration(_ url: URL) throws {
        guard fileManager.fileExists(atPath: url.path) else { return }
        let backup = url.appendingPathExtension("pre-replacement-only.backup")
        guard !fileManager.fileExists(atPath: backup.path) else { return }
        try fileManager.copyItem(at: url, to: backup)
    }

    private func loadIfNeeded() throws {
        guard !isLoaded else { return }
        for (oldURL, newURL) in legacyFileURLs
        where !fileManager.fileExists(atPath: newURL.path)
            && fileManager.fileExists(atPath: oldURL.path) {
            try backUpBeforeMigration(oldURL)
            try fileManager.copyItem(at: oldURL, to: newURL)
        }
        let decoder = JSONDecoder()
        var loadedDismissedPairs = Set<String>()
        if fileManager.fileExists(atPath: dismissedPairsFileURL.path) {
            let data = try Data(contentsOf: dismissedPairsFileURL)
            loadedDismissedPairs = Set(try decoder.decode([String].self, from: data))
        }

        var loadedCorrections: [CountedReplacement] = []
        var needsMigration = false
        if fileManager.fileExists(atPath: fileURL.path) {
            let data = try Data(contentsOf: fileURL)
            let state = try Self.decodeState(from: data)
            loadedCorrections = state.corrections
            needsMigration = state.needsMigration
            if let legacyDismissedPairs = state.dismissedPairs {
                loadedDismissedPairs.formUnion(legacyDismissedPairs)
                try backUpBeforeMigration(fileURL)
                try backUpBeforeMigration(dismissedPairsFileURL)
                try write(loadedDismissedPairs.sorted(), to: dismissedPairsFileURL)
            }
        }
        loadedCorrections = Self.validated(loadedCorrections, dismissedPairs: loadedDismissedPairs)
        if needsMigration {
            try backUpBeforeMigration(fileURL)
            try write(StoredState(corrections: loadedCorrections), to: fileURL)
        }
        corrections = loadedCorrections
        dismissedPairs = loadedDismissedPairs
        isLoaded = true
    }

    private static func decodeState(from data: Data) throws -> DecodedState {
        let decoder = JSONDecoder()
        if let state = try? decoder.decode(StoredState.self, from: data) {
            return DecodedState(corrections: state.corrections)
        }
        if let legacy = try? decoder.decode(LegacyCountedState.self, from: data) {
            return DecodedState(corrections: migrate(proposals: legacy.proposals,
                counts: legacy.correctionCounts, destinationCounts: legacy.destinationCounts), needsMigration: true)
        }
        if let legacy = try? decoder.decode(LegacyProposalState.self, from: data) {
            return DecodedState(corrections: migrate(proposals: legacy.proposals),
                dismissedPairs: Set(legacy.dismissedPairs), needsMigration: true)
        }
        let proposals = try decoder.decode([AutoLearnReviewProposal].self, from: data)
        return DecodedState(corrections: migrate(proposals: proposals), needsMigration: true)
    }

    private static func migrate(proposals: [AutoLearnReviewProposal],
        counts: [String: LegacyCountedCorrection] = [:],
        destinationCounts: [String: Int]? = nil) -> [CountedReplacement] {
        var groups: [String: CountedReplacement] = [:]
        for (key, observation) in counts.sorted(by: { $0.key < $1.key }) {
            let proposal = observation.proposal
            guard valid(proposal), key == correctionKey(proposal), observation.count > 0,
                observation.lastCandidateID == proposal.candidateID,
                let source = proposal.incorrectTextToReplace,
                let destination = proposal.correctedVocabularyTerm else { continue }
            let replacement = WordReplacementVariants.destinationKey(for: destination)
            var group = groups[replacement] ?? CountedReplacement(replacementText: replacement, count: 0, originals: [])
            group.count = AutoLearnSettings.clampedMinimumCorrections(
                group.count + AutoLearnSettings.clampedMinimumCorrections(observation.count))
            group.originals.append(ObservedOriginal(id: proposal.id, candidateID: observation.lastCandidateID,
                text: source, suggestionOrder: nil,
                originalContext: proposal.originalText, correctedContext: proposal.correctedText))
            groups[replacement] = group
        }
        for (order, proposal) in proposals.enumerated() {
            guard valid(proposal), let source = proposal.incorrectTextToReplace,
                let destination = proposal.correctedVocabularyTerm else { continue }
            let replacement = WordReplacementVariants.destinationKey(for: destination)
            var group = groups[replacement] ?? CountedReplacement(replacementText: replacement, count: 0, originals: [])
            if let index = group.originals.firstIndex(where: {
                WordReplacementVariants.key(for: $0.text) == WordReplacementVariants.key(for: source)
            }) {
                group.originals[index].id = proposal.id
                group.originals[index].suggestionOrder = order
            } else {
                group.originals.append(ObservedOriginal(id: proposal.id, candidateID: proposal.candidateID,
                    text: source, suggestionOrder: order,
                    originalContext: proposal.originalText, correctedContext: proposal.correctedText))
                group.count = 3
            }
            groups[replacement] = group
        }
        for (replacement, count) in destinationCounts ?? [:] {
            guard count > 0, replacement == WordReplacementVariants.destinationKey(for: replacement),
                AutoLearnLocalReviewPolicy.accepts(source: nil, destination: replacement) else { continue }
            var group = groups[replacement] ?? CountedReplacement(replacementText: replacement, count: 0, originals: [])
            group.count = AutoLearnSettings.clampedMinimumCorrections(count)
            groups[replacement] = group
        }
        return groups.keys.sorted().compactMap { groups[$0] }
    }

    private static func validated(_ loaded: [CountedReplacement],
        dismissedPairs: Set<String>) -> [CountedReplacement] {
        var groups: [CountedReplacement] = []
        var knownIDs = Set<UUID>()
        for correction in loaded {
            let replacement = WordReplacementVariants.destinationKey(for: correction.replacementText)
            guard correction.count > 0,
                AutoLearnLocalReviewPolicy.fitsLimits(source: nil, destination: replacement) else { continue }
            // Preserve approved names such as "Will" when loading suggestions.
            guard !correction.originals.isEmpty
                || AutoLearnLocalReviewPolicy.accepts(source: nil, destination: replacement) else { continue }
            let index: Int
            if let existing = groups.firstIndex(where: {
                $0.replacementText == replacement
            }) {
                index = existing
            } else {
                index = groups.endIndex
                groups.append(CountedReplacement(replacementText: replacement, count: 0, originals: []))
            }
            var group = groups[index]
            group.count = max(group.count, AutoLearnSettings.clampedMinimumCorrections(correction.count))
            group.lastObservationID = correction.lastObservationID ?? group.lastObservationID
            group.observationIDs = (group.observationIDs ?? []).union(correction.observationIDs
                ?? Set(correction.lastObservationID.map { [$0] } ?? []))
            var indexBySource: [String: Int] = Dictionary(
                uniqueKeysWithValues: group.originals.enumerated().map {
                    (WordReplacementVariants.key(for: $0.element.text), $0.offset)
                }
            )
            for var original in correction.originals {
                original.text = original.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .precomposedStringWithCanonicalMapping
                guard AutoLearnLocalReviewPolicy.fitsLimits(source: original.text, destination: replacement),
                    !isDismissed(source: original.text, destination: replacement, legacyScope: original.inputScope, in: dismissedPairs),
                    !knownIDs.contains(original.id) else { continue }
                knownIDs.insert(original.id)
                original.inputScope = nil
                if original.pairObservations == nil || (original.suggestionOrder ?? 0) < 0 {
                    original.suggestionOrder = nil
                }
                let sourceKey = WordReplacementVariants.key(for: original.text)
                if let existingIndex = indexBySource[sourceKey] {
                    // Merge observations previously split across different input apps by Set<UUID> union.
                    var existing = group.originals[existingIndex]
                    if let incomingObservations = original.pairObservations {
                        var merged = existing.pairObservations ?? []
                        let existingCount = existing.effectiveObservationCount
                        let incomingNewCount = incomingObservations.subtracting(merged).count
                        merged.formUnion(incomingObservations)
                        if merged.count > Self.maximumTrackedPairObservations {
                            merged = Set(merged.sorted { $0.uuidString < $1.uuidString }.suffix(Self.maximumTrackedPairObservations))
                        }
                        existing.pairObservations = merged
                        existing.totalObservationCount = max(
                            existingCount + incomingNewCount,
                            max(existing.totalObservationCount, original.totalObservationCount),
                            merged.count
                        )
                        group.count = max(group.count, existing.effectiveObservationCount)
                    } else {
                        existing.totalObservationCount = max(existing.totalObservationCount, original.totalObservationCount)
                    }
                    existing.lastObservedAt = max(existing.lastObservedAt, original.lastObservedAt)
                    if let incomingOrder = original.suggestionOrder {
                        if let existingOrder = existing.suggestionOrder {
                            existing.suggestionOrder = min(existingOrder, incomingOrder)
                        } else {
                            existing.suggestionOrder = incomingOrder
                            existing.id = original.id
                        }
                    }
                    if existing.originalContext == nil { existing.originalContext = original.originalContext }
                    if existing.correctedContext == nil { existing.correctedContext = original.correctedContext }
                    group.originals[existingIndex] = existing
                } else {
                    indexBySource[sourceKey] = group.originals.endIndex
                    group.originals.append(original)
                }
            }
            groups[index] = group
        }
        let suggested = groups.flatMap(\.originals).compactMap { original -> (id: UUID, order: Int)? in
            original.suggestionOrder.map { (original.id, $0) }
        }.sorted {
            $0.order == $1.order ? $0.id.uuidString < $1.id.uuidString : $0.order < $1.order
        }
        let orderByID = Dictionary(uniqueKeysWithValues: suggested.enumerated().map { ($0.element.id, $0.offset) })
        for index in groups.indices {
            for originalIndex in groups[index].originals.indices {
                let id = groups[index].originals[originalIndex].id
                groups[index].originals[originalIndex].suggestionOrder = orderByID[id]
            }
        }
        return groups
    }

    private static func valid(_ proposal: AutoLearnReviewProposal) -> Bool {
        guard proposal.learningAction == .addReplacementOnly || proposal.learningAction == .addReplacementAndVocabulary,
            let source = proposal.incorrectTextToReplace,
            let destination = proposal.correctedVocabularyTerm else { return false }
        return AutoLearnLocalReviewPolicy.fitsLimits(source: source, destination: destination)
    }

    private var suggestedReplacementIDs: Set<String> {
        Set(corrections.flatMap(\.originals).filter {
            $0.suggestionOrder != nil && $0.effectiveObservationCount > 0
        }.map { $0.id.uuidString })
    }

    private var nextSuggestionOrder: Int {
        (corrections.flatMap(\.originals).compactMap(\.suggestionOrder).max() ?? -1) + 1
    }

    private func saveChanges(restoring snapshot: [CountedReplacement], dismissedPairs updatedPairs: Set<String>? = nil) throws {
        let previousDismissedPairs = dismissedPairs
        var wroteDismissals = false
        do {
            if let updatedPairs, updatedPairs != dismissedPairs {
                try write(updatedPairs.sorted(), to: dismissedPairsFileURL)
                wroteDismissals = true
            }
            try save()
            if let updatedPairs { dismissedPairs = updatedPairs }
        } catch {
            corrections = snapshot
            if wroteDismissals {
                try write(previousDismissedPairs.sorted(), to: dismissedPairsFileURL)
            }
            throw error
        }
    }

    private func save() throws {
        // Protect both legacy documents and already-counted suggestions before the first rewrite.
        try backUpBeforeMigration(fileURL)
        try write(StoredState(corrections: corrections), to: fileURL)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private static func correctionKey(_ proposal: AutoLearnReviewProposal) -> String {
        correctionKey(source: proposal.incorrectTextToReplace, destination: proposal.correctedVocabularyTerm)
    }

    private static func correctionKey(source: String?, destination: String?) -> String {
        [
            WordReplacementVariants.key(for: source ?? ""),
            WordReplacementVariants.destinationKey(for: destination ?? "")
        ].joined(separator: "\u{0}")
    }
}
