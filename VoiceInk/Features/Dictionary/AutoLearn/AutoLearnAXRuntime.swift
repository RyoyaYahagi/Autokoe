import ApplicationServices
import Foundation
import OSLog

final class AutoLearnAXRuntime: @unchecked Sendable {
    struct SnapshotState {
        let baselineFieldText: String
        private(set) var lastReadableText: String?
        private(set) var isLockedAfterBlank = false

        init(baselineFieldText: String) {
            self.baselineFieldText = baselineFieldText
            self.lastReadableText = baselineFieldText
        }

        // Chat editors clear the field on send; locking on the first blank prevents
        // a subsequent message typed into the same field from overwriting this session.
        @discardableResult
        mutating func recordObservedFieldText(_ text: String?) -> Bool {
            guard !isLockedAfterBlank, let text else { return false }
            if !AutoLearnTextNormalizer.isBlank(text) {
                lastReadableText = text
                return false
            }
            isLockedAfterBlank = true
            if let lastReadableText,
                AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
                    lastReadableText: lastReadableText,
                    baselineFieldText: baselineFieldText
                )
            {
                self.lastReadableText = nil
            }
            return true
        }

        func resolveFinalFieldText(
            currentFieldText: String?
        ) -> (text: String, recoveredFromCache: Bool)? {
            if isLockedAfterBlank {
                if let lastReadableText, !AutoLearnTextNormalizer.isBlank(lastReadableText) {
                    return (lastReadableText, true)
                }
                return ("", false)
            }
            if let currentFieldText, !AutoLearnTextNormalizer.isBlank(currentFieldText) {
                return (currentFieldText, false)
            }
            if let lastReadableText, !AutoLearnTextNormalizer.isBlank(lastReadableText) {
                if currentFieldText != nil,
                    AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
                        lastReadableText: lastReadableText,
                        baselineFieldText: baselineFieldText
                    )
                {
                    return ("", false)
                }
                return (lastReadableText, true)
            }
            if let currentFieldText {
                return (currentFieldText, false)
            }
            return nil
        }
    }

    private struct Session {
        let token: AutoLearnPasteToken
        let appElement: AXUIElement
        let targetElement: AXUIElement
        let baselineFieldText: String
        let pastedRange: NSRange
        let pastedText: String
        var snapshotState: SnapshotState
        var retainedDraft: AutoLearnTextEditDraftProbe.Anchor? = nil
        var retainedDraftBecameInvalid = false
    }

    private let queue = DispatchQueue(label: "com.ryoyayahagi.autokoe.auto-learn.accessibility")
    private let logger = Logger(
        subsystem: "com.ryoyayahagi.autokoe",
        category: "AutoLearnCapture"
    )
    private let textReader = AccessibilityTextReader(messagingTimeout: AutoLearnLimits.captureAccessibilityTimeoutSeconds)
    private var session: Session?

    func beginWebAccessibilityHold(processID: pid_t) async {
        await perform { [self] in
            guard AXIsProcessTrusted(), processID != ProcessInfo.processInfo.processIdentifier else { return }
            textReader.acquireWebAccessibility(
                processID: processID,
                appElement: AXUIElementCreateApplication(processID)
            )
        }
    }

    func endWebAccessibilityHold(processID: pid_t) async {
        await perform { [self] in
            textReader.restoreWebAccessibility(
                processID: processID,
                appElement: AXUIElementCreateApplication(processID)
            )
        }
    }

    func capturePastedText(
        text: String,
        processID: pid_t,
        keepWebAccessibilityOnFailure: Bool = false
    ) async -> AutoLearnCaptureOutcome {
        await perform { [self] in
            session = nil
            logger.notice(
                "Auto Learn capture attempt pid=\(processID, privacy: .public) chars=\(text.count, privacy: .public)"
            )

            guard AXIsProcessTrusted() else { return rejectCapture("accessibility-not-trusted") }
            guard processID != ProcessInfo.processInfo.processIdentifier else {
                return rejectCapture("target-is-voiceink")
            }
            guard !text.isEmpty else { return rejectCapture("empty-pasted-text") }
            guard text.count <= AutoLearnLimits.maximumPastedCharacters else {
                return rejectCapture("pasted-text-too-large")
            }

            var matchedReading: AccessibilityTextReading?
            var pastedRange: NSRange?
            var lastReading: AccessibilityTextReading?

            let readings = textReader.focusedReadings(processID: processID)
            for reading in readings {
                lastReading = reading
                if let resolvedRange = Self.resolvedPastedRange(
                    for: text,
                    selectionAfterPaste: reading.selection,
                    fieldText: reading.fieldText
                ) {
                    matchedReading = reading
                    pastedRange = resolvedRange
                    break
                }
                if reading.source.hasPrefix("native-"),
                    reading.selection != nil,
                    let markerReading = textReader.markerReading(for: reading)
                {
                    lastReading = markerReading
                    if let resolvedRange = Self.resolvedPastedRange(
                        for: text,
                        selectionAfterPaste: markerReading.selection,
                        fieldText: markerReading.fieldText
                    ) {
                        matchedReading = markerReading
                        pastedRange = resolvedRange
                        break
                    }
                }
            }

            guard let reading = matchedReading, let pastedRange else {
                if !keepWebAccessibilityOnFailure {
                    textReader.restoreWebAccessibility(processID: processID, appElement: AXUIElementCreateApplication(processID))
                }
                return rejectCapture(
                    lastReading == nil ? "focused-text-reading-unavailable" : "pasted-range-invalid"
                )
            }

            let fieldText = reading.fieldText
            let observedPastedText = (fieldText as NSString).substring(with: pastedRange)

            AXUIElementSetMessagingTimeout(
                reading.appElement,
                AutoLearnLimits.accessibilityTimeoutSeconds
            )
            let token = AutoLearnPasteToken(id: UUID())
            session = Session(
                token: token,
                appElement: reading.appElement,
                targetElement: reading.targetElement,
                baselineFieldText: fieldText,
                pastedRange: pastedRange,
                pastedText: observedPastedText,
                snapshotState: SnapshotState(baselineFieldText: fieldText)
            )
            logger.notice(
                "Auto Learn observation armed fieldChars=\(fieldText.utf16.count, privacy: .public) pastedChars=\(observedPastedText.count, privacy: .public) focusSource=\(reading.focusSource, privacy: .public) textSource=\(reading.source, privacy: .public)"
            )
            return .armed(token)
        }
    }

    func captureRetainedDraft(
        _ witness: AutoLearnTextEditDraftProbe.Witness, returnPostedAt: TimeInterval
    ) async -> AutoLearnPasteToken? {
        await perform { [self] in
            let anchor = witness.anchor
            func isFresh() -> Bool {
                AutoLearnRetainedDraftPolicy.isFresh(
                    observedAt: returnPostedAt, now: ProcessInfo.processInfo.systemUptime,
                    maxAge: AutoLearnRetainedDraftPolicy.maximumPostReturnAge
                )
            }
            guard session == nil, isFresh(),
                let reading = anchor.read(requireFocus: true), isFresh(),
                AutoLearnRetainedDraftPolicy.confirmsReturnRetainedDraft(
                    expected: witness.expectedText, fieldText: reading.text, selection: reading.selection
                )
            else {
                logger.notice("Auto Learn retained draft not proven after Return")
                return nil
            }
            let token = AutoLearnPasteToken(id: UUID())
            session = Session(
                token: token, appElement: anchor.application, targetElement: anchor.field,
                baselineFieldText: reading.text,
                pastedRange: NSRange(location: 0, length: witness.expectedText.utf16.count),
                pastedText: witness.expectedText,
                snapshotState: SnapshotState(baselineFieldText: reading.text), retainedDraft: anchor
            )
            logger.notice("Auto Learn observation armed for retained native draft")
            return token
        }
    }

    /// Backspace 長押し等で貼り付け文を全消しした直前の残り接頭辞を、
    /// チャット送信後の空欄と区別して破棄すべきか判定する。
    static func shouldDiscardLastReadableTextOnBlank(
        lastReadableText: String,
        baselineFieldText: String
    ) -> Bool {
        let last = AutoLearnTextNormalizer.accessibilityComparable(lastReadableText)
        let baseline = AutoLearnTextNormalizer.accessibilityComparable(baselineFieldText)
        guard !last.isEmpty, last.count < baseline.count, baseline.hasPrefix(last) else {
            return false
        }
        return last.count <= 2 || last.count * 2 <= baseline.count
    }

    /// 見張り中に定期的に呼び、読めた入力欄のテキストを控えておく。
    /// 送信等で入力欄が初めて空欄になってロックされた場合は true を返す。
    @discardableResult
    func refreshSnapshot(token: AutoLearnPasteToken) async -> Bool {
        await perform { [self] in
            guard var active = session, active.token == token else { return false }
            if let anchor = active.retainedDraft {
                // No cached recovery or subsequent-line learning on this path.
                let stillOneDraft = anchor.read(requireFocus: false).map {
                    AutoLearnRetainedDraftPolicy.remainsOneDraftLine($0.text)
                } ?? false
                if !stillOneDraft {
                    active.retainedDraftBecameInvalid = true
                    session = active
                }
                return !stillOneDraft
            }
            let value = textReader.textValue(from: active.targetElement)
            let didLockAfterBlank = active.snapshotState.recordObservedFieldText(value?.text)
            session = active
            return didLockAfterBlank
        }
    }

    func finishSnapshot(token: AutoLearnPasteToken) async -> AutoLearnSnapshotOutcome {
        await perform { [self] in
            guard let active = session, active.token == token else {
                logger.notice("Auto Learn snapshot skipped: no active session")
                return .skipped("snapshot-no-session")
            }
            session = nil

            defer {
                if active.retainedDraft == nil {
                    textReader.restoreWebAccessibility(processID: AXProcessID(active.appElement), appElement: active.appElement)
                }
            }
            let finalFieldText: String
            if let anchor = active.retainedDraft {
                guard !active.retainedDraftBecameInvalid,
                    let observed = anchor.read(requireFocus: false),
                    AutoLearnRetainedDraftPolicy.remainsOneDraftLine(observed.text)
                else {
                    logger.notice("Auto Learn snapshot skipped: retained draft invalidated")
                    return .skipped("retained-draft-invalidated")
                }
                finalFieldText = observed.text
            } else {
                let finalTextValue = textReader.textValue(from: active.targetElement)
                guard let resolved = active.snapshotState.resolveFinalFieldText(
                    currentFieldText: finalTextValue?.text
                ) else {
                    logger.notice("Auto Learn snapshot skipped: target text unreadable")
                    return .skipped("target-text-unreadable")
                }
                if resolved.recoveredFromCache {
                    let finalState = active.snapshotState.isLockedAfterBlank
                        ? "locked-after-blank"
                        : (finalTextValue == nil ? "unreadable" : "blank")
                    logger.notice(
                        "Auto Learn snapshot recovered from the last readable value finalState=\(finalState, privacy: .public)"
                    )
                }
                finalFieldText = resolved.text
            }
            guard finalFieldText.utf16.count <= AccessibilityTextReader.maximumFieldUTF16Length else {
                logger.notice("Auto Learn snapshot skipped: field too large")
                return .skipped("field-too-large")
            }
            guard !Self.textIsExactlyEqual(finalFieldText, active.baselineFieldText) else {
                logger.notice("Auto Learn snapshot skipped: field text unchanged")
                return .skipped("field-text-unchanged")
            }
            logger.notice(
                "Auto Learn snapshot captured baselineChars=\(active.baselineFieldText.utf16.count, privacy: .public) finalChars=\(finalFieldText.utf16.count, privacy: .public)"
            )

            return .snapshot(
                AutoLearnFieldSnapshot(
                    baselineFieldText: active.baselineFieldText,
                    finalFieldText: finalFieldText,
                    pastedRange: active.pastedRange,
                    originalPastedText: active.pastedText
                )
            )
        }
    }

    func targetIsFocused(token: AutoLearnPasteToken) async -> Bool {
        await perform { [self] in
            guard let active = session, active.token == token else { return false }
            if let anchor = active.retainedDraft { return anchor.isFocused() }
            return focusedElementMatches(active.targetElement, in: active.appElement)
        }
    }

    func discard(token: AutoLearnPasteToken? = nil) async {
        await perform { [self] in
            guard token == nil || session?.token == token else { return }
            if let active = session, active.retainedDraft == nil {
                textReader.restoreWebAccessibility(processID: AXProcessID(active.appElement), appElement: active.appElement)
            }
            session = nil
        }
    }

    private func AXProcessID(_ element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        _ = AXUIElementGetPid(element, &pid)
        return pid
    }

    private static func textIsExactlyEqual(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf16.elementsEqual(rhs.utf16)
    }

    private func rejectCapture(_ reason: String) -> AutoLearnCaptureOutcome {
        logger.notice(
            "Auto Learn capture rejected reason=\(reason, privacy: .public)"
        )
        return .rejected(reason)
    }

    private func focusedElementMatches(_ targetElement: AXUIElement, in appElement: AXUIElement) -> Bool {
        guard copyBoolAttribute(kAXFrontmostAttribute, from: appElement) != false else {
            return false
        }

        if let appFocusedElement = copyAXElementAttribute(
            kAXFocusedUIElementAttribute,
            from: appElement
        ), CFEqual(appFocusedElement, targetElement) {
            return true
        }

        let systemWideElement = AXUIElementCreateSystemWide()
        if let systemFocusedElement = copyAXElementAttribute(
            kAXFocusedUIElementAttribute,
            from: systemWideElement
        ), CFEqual(systemFocusedElement, targetElement) {
            return true
        }

        return copyBoolAttribute(kAXFocusedAttribute, from: targetElement) == true
    }

    private func copyAXElementAttribute(_ attribute: String, from element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
            let value,
            CFGetTypeID(value) == AXUIElementGetTypeID()
        else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func copyBoolAttribute(_ attribute: String, from element: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return (value as? NSNumber)?.boolValue
    }

    private static func pastedRange(
        for pastedText: String,
        selectionAfterPaste: NSRange,
        fieldUTF16Length: Int
    ) -> NSRange? {
        guard isValid(selectionAfterPaste, inUTF16Length: fieldUTF16Length) else { return nil }

        let pastedLength = pastedText.utf16.count
        if selectionAfterPaste.length == pastedLength {
            return selectionAfterPaste
        }

        guard selectionAfterPaste.length == 0,
            selectionAfterPaste.location >= pastedLength
        else {
            return nil
        }

        return NSRange(
            location: selectionAfterPaste.location - pastedLength,
            length: pastedLength
        )
    }

    static func resolvedPastedRange(
        for pastedText: String,
        selectionAfterPaste: NSRange?,
        fieldText: String
    ) -> NSRange? {
        let field = fieldText as NSString
        let normalizedPastedText = AutoLearnTextNormalizer.accessibilityComparable(pastedText)

        if let selectionAfterPaste {
            if let inferredRange = pastedRange(
                for: pastedText,
                selectionAfterPaste: selectionAfterPaste,
                fieldUTF16Length: field.length
            ) {
                let observedText = field.substring(with: inferredRange)
                if textIsExactlyEqual(observedText, pastedText) {
                    return inferredRange
                }
                if !normalizedPastedText.isEmpty,
                    AutoLearnTextNormalizer.accessibilityComparable(observedText)
                        == normalizedPastedText
                {
                    return inferredRange
                }
            }
        }

        let exactMatches = exactMatches(for: pastedText, in: fieldText)
        if exactMatches.count == 1 {
            return exactMatches[0]
        }

        guard let selectionAfterPaste else {
            if let boundaryMatch = uniqueBoundaryWhitespaceMatch(
                for: pastedText,
                in: fieldText
            ) {
                return boundaryMatch
            }
            return normalizedMappedMatch(
                for: normalizedPastedText,
                in: fieldText,
                selectionAfterPaste: nil
            )
        }

        if let exactMatch = nearestMatch(
            in: exactMatches,
            near: selectionAfterPaste.location,
            pastedLength: pastedText.utf16.count
        ) {
            return exactMatch
        }

        if selectionAfterPaste.length == 0, !normalizedPastedText.isEmpty {
            let expectedLength = pastedText.utf16.count
            let maximumLengthAdjustment = min(max(expectedLength / 4, 8), 128)
            let caretLocation = min(max(selectionAfterPaste.location, 0), field.length)

            // Browser editors can expose the caret immediately before their own
            // trailing whitespace. Search only the closest boundaries around it.
            for endOffset in symmetricOffsets(upTo: 8) {
                let candidateEnd = caretLocation + endOffset
                guard candidateEnd >= 0, candidateEnd <= field.length else { continue }

                for lengthOffset in symmetricOffsets(upTo: maximumLengthAdjustment) {
                    let candidateLength = expectedLength + lengthOffset
                    guard candidateLength >= 0, candidateLength <= candidateEnd else { continue }

                    let candidateRange = NSRange(
                        location: candidateEnd - candidateLength,
                        length: candidateLength
                    )
                    let candidateText = field.substring(with: candidateRange)
                    if AutoLearnTextNormalizer.accessibilityComparable(candidateText)
                        == normalizedPastedText
                    {
                        return candidateRange
                    }
                }
            }
        }

        return normalizedMappedMatch(
            for: normalizedPastedText,
            in: fieldText,
            selectionAfterPaste: selectionAfterPaste
        )
    }

    private static func normalizedMappedMatch(
        for normalizedPastedText: String,
        in fieldText: String,
        selectionAfterPaste: NSRange?
    ) -> NSRange? {
        guard !normalizedPastedText.isEmpty else { return nil }
        var normUnits: [UInt16] = []
        var origStarts: [Int] = []
        var origEnds: [Int] = []
        normUnits.reserveCapacity(fieldText.utf16.count)
        origStarts.reserveCapacity(fieldText.utf16.count)
        origEnds.reserveCapacity(fieldText.utf16.count)

        var utf16Offset = 0
        for char in fieldText {
            let charLen = char.utf16.count
            let charStart = utf16Offset
            let charEnd = utf16Offset + charLen
            utf16Offset = charEnd

            let normalizedChar = String(char)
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
                .precomposedStringWithCanonicalMapping
            for unit in normalizedChar.utf16 {
                normUnits.append(unit)
                origStarts.append(charStart)
                origEnds.append(charEnd)
            }
        }
        guard !normUnits.isEmpty else { return nil }

        let normNS = String(utf16CodeUnits: normUnits, count: normUnits.count) as NSString
        var searchRange = NSRange(location: 0, length: normNS.length)
        var mappedMatches: [NSRange] = []
        while searchRange.length > 0 {
            let match = normNS.range(of: normalizedPastedText, options: [], range: searchRange)
            guard match.location != NSNotFound, match.length > 0 else { break }
            let origStart = origStarts[match.location]
            let origEnd = origEnds[match.location + match.length - 1]
            mappedMatches.append(NSRange(location: origStart, length: origEnd - origStart))
            let nextLocation = match.location + 1
            guard nextLocation < normNS.length else { break }
            searchRange = NSRange(location: nextLocation, length: normNS.length - nextLocation)
        }

        if mappedMatches.count == 1 {
            return mappedMatches[0]
        }
        if let selectionAfterPaste {
            return nearestMatch(
                in: mappedMatches,
                near: selectionAfterPaste.location,
                pastedLength: normalizedPastedText.utf16.count
            )
        }
        return nil
    }

    /// Web editors may turn pasted boundary whitespace into their own leading
    /// space or trailing newline. Match the unchanged core exactly and leave
    /// the editor-owned whitespace outside the observed pasted range.
    private static func uniqueBoundaryWhitespaceMatch(
        for pastedText: String,
        in fieldText: String
    ) -> NSRange? {
        let coreText = pastedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !coreText.isEmpty, !textIsExactlyEqual(coreText, pastedText) else {
            return nil
        }

        let matches = exactMatches(for: coreText, in: fieldText)
        return matches.count == 1 ? matches[0] : nil
    }

    private static func symmetricOffsets(upTo maximum: Int) -> [Int] {
        guard maximum > 0 else { return [0] }
        var offsets = [0]
        offsets.reserveCapacity(maximum * 2 + 1)
        for offset in 1...maximum {
            offsets.append(offset)
            offsets.append(-offset)
        }
        return offsets
    }

    private static func exactMatches(for pastedText: String, in fieldText: String) -> [NSRange] {
        let field = fieldText as NSString
        var searchRange = NSRange(location: 0, length: field.length)
        var matches: [NSRange] = []

        while searchRange.length > 0 {
            let match = field.range(of: pastedText, options: [], range: searchRange)
            guard match.location != NSNotFound else { break }
            matches.append(match)

            // Advance by one UTF-16 unit so overlapping occurrences are not skipped.
            let nextLocation = match.location + 1
            guard nextLocation < field.length else { break }
            searchRange = NSRange(location: nextLocation, length: field.length - nextLocation)
        }

        return matches
    }

    private static func nearestMatch(
        in matches: [NSRange],
        near location: Int,
        pastedLength: Int
    ) -> NSRange? {
        let maximumDistance = max(pastedLength, 128)
        return matches.min {
            abs(NSMaxRange($0) - location) < abs(NSMaxRange($1) - location)
        }.flatMap {
            abs(NSMaxRange($0) - location) <= maximumDistance ? $0 : nil
        }
    }

    private static func isValid(_ range: NSRange, inUTF16Length length: Int) -> Bool {
        range.location != NSNotFound
            && range.location >= 0
            && range.length >= 0
            && range.location <= length
            && range.length <= length - range.location
    }

    private func perform<T>(_ operation: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: operation())
            }
        }
    }
}
