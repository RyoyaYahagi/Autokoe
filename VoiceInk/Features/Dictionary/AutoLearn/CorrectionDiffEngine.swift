import Foundation

enum CorrectionDiffEngine {
    private static let maximumWholeReplacementSegments = 4
    private static let maximumWholeReplacementCharacters = 20

    struct ReplacementMatch {
        let source: String
        let destination: String
        let originalText: String
        let correctedText: String
        let sourceRange: Range<String.Index>
        let destinationRange: Range<String.Index>
    }

    static func replacementPair(from revision: AutoLearnRevision) -> (source: String, destination: String)? {
        guard let match = replacementMatch(from: revision) else { return nil }
        return (match.source, match.destination)
    }

    static func replacementMatch(from revision: AutoLearnRevision) -> ReplacementMatch? {
        let original = revision.original.precomposedStringWithCanonicalMapping
        let corrected = revision.corrected.precomposedStringWithCanonicalMapping
        let originalSegments = segments(in: original)
        let correctedSegments = segments(in: corrected)
        guard originalSegments.count <= AutoLearnLimits.maximumDiffSegments,
            correctedSegments.count <= AutoLearnLimits.maximumDiffSegments
        else { return nil }

        let hunks = segmentHunks(from: originalSegments, to: correctedSegments)
        guard isPlausibleCorrectionRevision(
            original: original,
            corrected: corrected,
            originalSegments: originalSegments,
            correctedSegments: correctedSegments,
            hunks: hunks
        ) else { return nil }
        guard hunks.count == 1, let hunk = hunks.first,
            !hunkSpansBoundary(hunk, originalSegments: originalSegments, correctedSegments: correctedSegments),
            hunk.originalRange.count <= AutoLearnLimits.maximumCandidateSegments,
            hunk.correctedRange.count <= AutoLearnLimits.maximumCandidateSegments,
            let rawSourceRange = textRange(segments: originalSegments, segmentRange: hunk.originalRange),
            let rawDestinationRange = textRange(segments: correctedSegments, segmentRange: hunk.correctedRange),
            let source = fragment(from: original, segments: originalSegments,
                segmentRange: hunk.originalRange),
            let destination = fragment(from: corrected, segments: correctedSegments,
                segmentRange: hunk.correctedRange),
            let pair = cleanedPair(source: source, destination: destination)
        else { return nil }

        let sourceRange = original.range(of: pair.source, range: rawSourceRange) ?? rawSourceRange
        let destinationRange = corrected.range(of: pair.destination, range: rawDestinationRange) ?? rawDestinationRange
        return ReplacementMatch(
            source: pair.source,
            destination: pair.destination,
            originalText: original,
            correctedText: corrected,
            sourceRange: sourceRange,
            destinationRange: destinationRange
        )
    }

    private static func textRange(
        segments: [TextSegment],
        segmentRange: Range<Int>
    ) -> Range<String.Index>? {
        guard let firstIndex = segmentRange.first,
            let lastIndex = segmentRange.last,
            segments.indices.contains(firstIndex),
            segments.indices.contains(lastIndex)
        else {
            return nil
        }
        return segments[firstIndex].range.lowerBound..<segments[lastIndex].range.upperBound
    }

    private struct TextSegment: Equatable {
        let text: String
        let range: Range<String.Index>
        let isBoundary: Bool

        static func == (lhs: TextSegment, rhs: TextSegment) -> Bool {
            lhs.text == rhs.text
        }
    }

    private struct SegmentHunk {
        let originalRange: Range<Int>
        let correctedRange: Range<Int>
    }

    private static let trailingSentencePunctuation: Set<Character> = [
        ".", ",", "!", "?", ";", ":", "…", "。", "、", "！", "？",
    ]
    private static let leadingWrappers: Set<Character> = [
        "\"", "“", "‘", "(", "[", "{", "「", "『", "（", "【",
    ]
    private static let trailingWrappers: Set<Character> = [
        "\"", "”", "’", ")", "]", "}", "」", "』", "）", "】",
    ]
    private static let structuralSeparators: Set<Character> = [
        ",", "!", "?", ";", ":", "…", "(", ")", "[", "]", "{", "}", "\"", "“", "”",
        "「", "」", "『", "』", "（", "）", "【", "】",
    ]

    static func candidates(from revision: AutoLearnRevision) -> [DetectedCorrectionCandidate] {
        let original = revision.original.precomposedStringWithCanonicalMapping
        let corrected = revision.corrected.precomposedStringWithCanonicalMapping
        guard original != corrected else { return [] }

        let originalSegments = segments(in: original)
        let correctedSegments = segments(in: corrected)
        guard originalSegments.count <= AutoLearnLimits.maximumDiffSegments,
            correctedSegments.count <= AutoLearnLimits.maximumDiffSegments
        else {
            return []
        }

        let hunks = segmentHunks(from: originalSegments, to: correctedSegments)
        guard isPlausibleCorrectionRevision(
            original: original,
            corrected: corrected,
            originalSegments: originalSegments,
            correctedSegments: correctedSegments,
            hunks: hunks
        ) else {
            return []
        }
        var seen = Set<String>()
        var extracted: [(candidate: DetectedCorrectionCandidate, pair: (source: String, destination: String))] = []

        for (hunkIndex, hunk) in hunks.enumerated() {
            guard !hunk.originalRange.isEmpty,
                !hunk.correctedRange.isEmpty,
                !hunkSpansBoundary(hunk, originalSegments: originalSegments, correctedSegments: correctedSegments),
                hunk.originalRange.count <= AutoLearnLimits.maximumCandidateSegments,
                hunk.correctedRange.count <= AutoLearnLimits.maximumCandidateSegments
            else {
                continue
            }

            guard
                let source = fragment(
                    from: original,
                    segments: originalSegments,
                    segmentRange: hunk.originalRange
                ),
                let destination = fragment(
                    from: corrected,
                    segments: correctedSegments,
                    segmentRange: hunk.correctedRange
                ),
                let pair = cleanedPair(source: source, destination: destination)
            else {
                continue
            }

            let previousHunk = hunkIndex > 0 ? hunks[hunkIndex - 1] : nil
            let nextHunk = hunkIndex + 1 < hunks.count ? hunks[hunkIndex + 1] : nil
            let reviewOriginalRange = reviewRange(
                around: hunk.originalRange,
                lowerLimit: previousHunk?.originalRange.upperBound ?? originalSegments.startIndex,
                upperLimit: nextHunk?.originalRange.lowerBound ?? originalSegments.endIndex,
                segments: originalSegments
            )
            let reviewCorrectedRange = reviewRange(
                around: hunk.correctedRange,
                lowerLimit: previousHunk?.correctedRange.upperBound ?? correctedSegments.startIndex,
                upperLimit: nextHunk?.correctedRange.lowerBound ?? correctedSegments.endIndex,
                segments: correctedSegments
            )
            guard let originalSnippet = fragment(
                from: original,
                segments: originalSegments,
                segmentRange: reviewOriginalRange
            ),
                let correctedSnippet = fragment(
                    from: corrected,
                    segments: correctedSegments,
                    segmentRange: reviewCorrectedRange
                )
            else {
                continue
            }

            let eligible = AutoLearnLocalReviewPolicy.accepts(source: pair.source, destination: pair.destination)
            guard pair.source != pair.destination, eligible,
                !pair.source.contains(","),
                pair.source.count <= AutoLearnLimits.maximumCandidateCharacters,
                pair.destination.count <= AutoLearnLimits.maximumCandidateCharacters,
                isWithinUnspacedPrivacyLimit(pair.source, pair.destination),
                !containsControlCharacter(pair.source),
                !containsControlCharacter(pair.destination)
            else {
                continue
            }

            let deduplicationKey = pair.source + "\u{0}" + pair.destination
            guard seen.insert(deduplicationKey).inserted else { continue }
            extracted.append((DetectedCorrectionCandidate(originalText: originalSnippet,
                correctedText: correctedSnippet), pair))
        }
        var results: [DetectedCorrectionCandidate] = []
        var destinations = Set<String>()
        for (candidate, pair) in extracted {
            let key = WordReplacementVariants.destinationKey(for: pair.destination)
            if !destinations.contains(key) {
                guard destinations.count < AutoLearnLimits.maximumSuggestionsPerObservation else { continue }
                destinations.insert(key)
            }
            results.append(candidate)
        }
        return results
    }

    private static func segments(in text: String) -> [TextSegment] {
        var results: [TextSegment] = []
        var segmentStart: String.Index?
        var index = text.startIndex

        while index < text.endIndex {
            let character = text[index]
            if character.isWhitespace {
                if let start = segmentStart {
                    let range = start..<index
                    results.append(
                        TextSegment(text: String(text[range]), range: range, isBoundary: false)
                    )
                    segmentStart = nil
                }
            } else if isStructuralSeparator(at: index, in: text) {
                if let start = segmentStart {
                    let range = start..<index
                    results.append(
                        TextSegment(text: String(text[range]), range: range, isBoundary: false)
                    )
                    segmentStart = nil
                }

                let end = text.index(after: index)
                let range = index..<end
                results.append(
                    TextSegment(text: String(text[range]), range: range, isBoundary: true)
                )
            } else {
                if let start = segmentStart, index > start {
                    let previous = text[text.index(before: index)]
                    if isJapaneseScriptBoundary(previous, character) {
                        let range = start..<index
                        results.append(TextSegment(text: String(text[range]), range: range, isBoundary: false))
                        segmentStart = index
                    }
                } else {
                    segmentStart = index
                }
            }
            index = text.index(after: index)
        }

        if let start = segmentStart {
            let range = start..<text.endIndex
            results.append(
                TextSegment(text: String(text[range]), range: range, isBoundary: false)
            )
        }
        return results
    }

    /// Whitespace alone treats an entire Japanese clause as one changed word.
    /// Split script runs so kana/Latin name corrections are bounded local edits,
    /// without increasing the existing limit on unspaced text sent for review.
    private static func isJapaneseScriptBoundary(_ previous: Character, _ current: Character) -> Bool {
        let left = japaneseScriptGroup(previous)
        let right = japaneseScriptGroup(current)
        return left != right && (left != nil || right != nil)
    }

    private static func japaneseScriptGroup(_ character: Character) -> Int? {
        guard let scalar = character.unicodeScalars.first else { return nil }
        switch scalar.value {
        case 0x3041...0x3096, 0x309D...0x309F: return 1 // Hiragana
        case 0x30A1...0x30FA, 0x30FC...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F:
            return 2 // Katakana, including prolonged sound marks
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3134F:
            return 3 // Han characters
        default: return nil
        }
    }

    private static func isStructuralSeparator(
        at index: String.Index,
        in text: String
    ) -> Bool {
        let character = text[index]
        if structuralSeparators.contains(character)
            || character == "、" || character == "。" || character == "？" || character == "！"
        {
            return true
        }

        if character == "." {
            let next = text.index(after: index)
            return next == text.endIndex || text[next].isWhitespace
        }

        if character == "'" || character == "’" || character == "‘" {
            guard index > text.startIndex else { return true }
            let previous = text.index(before: index)
            let next = text.index(after: index)
            guard next < text.endIndex else { return true }
            return text[previous].isWhitespace || text[next].isWhitespace
        }

        return false
    }

    private static func segmentHunks(
        from original: [TextSegment],
        to corrected: [TextSegment]
    ) -> [SegmentHunk] {
        let difference = corrected.difference(from: original)
        let removedOffsets = Set(difference.removals.compactMap { change -> Int? in
            guard case let .remove(offset, _, _) = change else { return nil }
            return offset
        })
        let insertedOffsets = Set(difference.insertions.compactMap { change -> Int? in
            guard case let .insert(offset, _, _) = change else { return nil }
            return offset
        })

        var hunks: [SegmentHunk] = []
        var originalIndex = 0
        var correctedIndex = 0
        var hunkStart: (original: Int, corrected: Int)?

        func finishHunk() {
            guard let hunkStart else { return }
            hunks.append(
                SegmentHunk(
                    originalRange: hunkStart.original..<originalIndex,
                    correctedRange: hunkStart.corrected..<correctedIndex
                ))
        }

        while originalIndex < original.count || correctedIndex < corrected.count {
            let originalWasRemoved = originalIndex < original.count
                && removedOffsets.contains(originalIndex)
            let correctedWasInserted = correctedIndex < corrected.count
                && insertedOffsets.contains(correctedIndex)
            let isUnchangedSegment = originalIndex < original.count
                && correctedIndex < corrected.count
                && !originalWasRemoved
                && !correctedWasInserted
                && original[originalIndex] == corrected[correctedIndex]

            if isUnchangedSegment {
                finishHunk()
                hunkStart = nil
                originalIndex += 1
                correctedIndex += 1
                continue
            }

            if hunkStart == nil {
                hunkStart = (originalIndex, correctedIndex)
            }

            var advanced = false
            if originalWasRemoved {
                originalIndex += 1
                advanced = true
            }
            if correctedWasInserted {
                correctedIndex += 1
                advanced = true
            }

            if !advanced {
                if originalIndex < original.count { originalIndex += 1 }
                if correctedIndex < corrected.count { correctedIndex += 1 }
            }
        }

        finishHunk()
        return hunks
    }

    private static func fragment(
        from text: String,
        segments: [TextSegment],
        segmentRange: Range<Int>
    ) -> String? {
        guard let firstIndex = segmentRange.first,
            let lastIndex = segmentRange.last,
            segments.indices.contains(firstIndex),
            segments.indices.contains(lastIndex)
        else {
            return nil
        }

        let range = segments[firstIndex].range.lowerBound..<segments[lastIndex].range.upperBound
        let value = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func reviewRange(
        around range: Range<Int>,
        lowerLimit: Int,
        upperLimit: Int,
        segments: [TextSegment]
    ) -> Range<Int> {
        var lowerBound = range.lowerBound
        var upperBound = range.upperBound
        var leadingCount = 0
        var trailingCount = 0

        while lowerBound > lowerLimit,
            leadingCount < AutoLearnLimits.reviewContextSegmentsPerSide
        {
            let candidate = lowerBound - 1
            guard !segments[candidate].isBoundary else { break }
            lowerBound = candidate
            leadingCount += 1
        }

        while upperBound < upperLimit,
            trailingCount < AutoLearnLimits.reviewContextSegmentsPerSide
        {
            guard !segments[upperBound].isBoundary else { break }
            upperBound += 1
            trailingCount += 1
        }

        return lowerBound..<upperBound
    }

    private static func cleanedPair(
        source: String,
        destination: String
    ) -> (source: String, destination: String)? {
        let sourceCharacters = cleanedEdgeCharacters(Array(source))
        let destinationCharacters = cleanedEdgeCharacters(Array(destination))

        let cleanedSource = String(sourceCharacters).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedDestination = String(destinationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedSource.isEmpty, !cleanedDestination.isEmpty else { return nil }
        return (cleanedSource, cleanedDestination)
    }

    private static func cleanedEdgeCharacters(_ characters: [Character]) -> [Character] {
        var result = characters
        while let first = result.first, leadingWrappers.contains(first) {
            result.removeFirst()
        }
        while let last = result.last,
              trailingSentencePunctuation.contains(last) || trailingWrappers.contains(last) {
            result.removeLast()
        }
        return result
    }

    private static func containsControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            CharacterSet.controlCharacters.contains(scalar)
        }
    }

    // Reject wholesale rewrites of unrelated messages (for example when a chat send
    // is missed and a later message occupies the same field) while still allowing
    // standalone single-word or short proper-noun replacements.
    private static func isPlausibleCorrectionRevision(
        original: String,
        corrected: String,
        originalSegments: [TextSegment],
        correctedSegments: [TextSegment],
        hunks: [SegmentHunk]
    ) -> Bool {
        guard !hunks.isEmpty else { return false }
        let contentOriginalCount = originalSegments.filter { !$0.isBoundary }.count
        let contentCorrectedCount = correctedSegments.filter { !$0.isBoundary }.count
        guard contentOriginalCount > 0, contentCorrectedCount > 0 else { return false }

        let changedContentOriginal = hunks.reduce(0) { count, hunk in
            count + originalSegments[hunk.originalRange].filter { !$0.isBoundary }.count
        }
        let changedContentCorrected = hunks.reduce(0) { count, hunk in
            count + correctedSegments[hunk.correctedRange].filter { !$0.isBoundary }.count
        }
        let unchangedContentOriginal = contentOriginalCount - changedContentOriginal
        let unchangedContentCorrected = contentCorrectedCount - changedContentCorrected

        // Boundary punctuation (e.g. a shared trailing "。") must not count as shared content.
        if unchangedContentOriginal == 0 || unchangedContentCorrected == 0 {
            guard !hasNonTrailingBoundary(originalSegments),
                !hasNonTrailingBoundary(correctedSegments)
            else { return false }
            return contentOriginalCount <= maximumWholeReplacementSegments
                && contentCorrectedCount <= maximumWholeReplacementSegments
                && original.count <= maximumWholeReplacementCharacters
                && corrected.count <= maximumWholeReplacementCharacters
        }

        // Reject disproportionate rewrites where either side retains less than a third of content.
        if max(contentOriginalCount, contentCorrectedCount) >= 6,
            unchangedContentOriginal * 3 < contentOriginalCount
                || unchangedContentCorrected * 3 < contentCorrectedCount
        {
            return false
        }
        return true
    }

    private static func hasNonTrailingBoundary(_ segments: [TextSegment]) -> Bool {
        guard !segments.isEmpty else { return false }
        for (index, segment) in segments.enumerated() where segment.isBoundary {
            if index != segments.count - 1 {
                return true
            }
        }
        return false
    }

    private static func hunkSpansBoundary(
        _ hunk: SegmentHunk,
        originalSegments: [TextSegment],
        correctedSegments: [TextSegment]
    ) -> Bool {
        originalSegments[hunk.originalRange].contains(where: \.isBoundary)
            || correctedSegments[hunk.correctedRange].contains(where: \.isBoundary)
    }

    private static func isWithinUnspacedPrivacyLimit(
        _ source: String,
        _ destination: String
    ) -> Bool {
        isTermWithinUnspacedPrivacyLimit(source)
            && isTermWithinUnspacedPrivacyLimit(destination)
    }

    private static func isTermWithinUnspacedPrivacyLimit(_ term: String) -> Bool {
        guard !term.contains(where: { $0.isWhitespace }),
            term.unicodeScalars.contains(where: { isCompactScriptScalar($0) })
        else {
            return true
        }

        return term.count <= AutoLearnLimits.maximumUnspacedCandidateCharacters
    }

    private static func isCompactScriptScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0EFF, // Thai and Lao
            0x1000...0x109F, // Myanmar
            0x1780...0x17FF, // Khmer
            0x1100...0x11FF, // Hangul Jamo
            0x3040...0x30FF, // Hiragana and Katakana
            0x3130...0x318F, // Hangul Compatibility Jamo
            0x3400...0x4DBF, // CJK Extension A
            0x4E00...0x9FFF, // CJK Unified Ideographs
            0xAC00...0xD7AF, // Hangul Syllables
            0x20000...0x2FA1F: // Additional CJK ideographs
            return true
        default:
            return false
        }
    }
}
