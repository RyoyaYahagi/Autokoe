import ApplicationServices
import Foundation

struct AccessibilityTextReading {
    let appElement: AXUIElement
    let targetElement: AXUIElement
    let fieldText: String
    let selection: NSRange?
    let source: String
    let focusSource: String
}

struct AccessibilityTextValue {
    let text: String
    let source: String
}

/// Reads editable text through macOS Accessibility only. Web accessibility is
/// activated on demand; no keyboard event tap or Input Monitoring is involved.
final class AccessibilityTextReader {
    static let maximumFieldUTF16Length = 100_000
    private let messagingTimeout: Float
    private let fieldMessagingTimeout: Float?
    private let readBudget: TimeInterval?
    private var readDeadline: TimeInterval?

    private var canRead: Bool {
        readDeadline.map { ProcessInfo.processInfo.systemUptime < $0 } ?? true
    }

    init(messagingTimeout: Float = 0.10, fieldMessagingTimeout: Float? = nil, readBudget: TimeInterval? = nil) {
        self.messagingTimeout = messagingTimeout
        self.fieldMessagingTimeout = fieldMessagingTimeout
        self.readBudget = readBudget
    }

    private struct MarkerSnapshot {
        let text: String
        let selection: NSRange
    }

    private static let manualAccessibilityAttribute = "AXManualAccessibility" as CFString
    private static let enhancedUserInterfaceAttribute = "AXEnhancedUserInterface" as CFString
    static let selectedMarkerRangeAttribute = "AXSelectedTextMarkerRange" as CFString
    private static let documentStartMarkerAttribute = "AXStartTextMarker" as CFString
    private static let documentEndMarkerAttribute = "AXEndTextMarker" as CFString
    static let startMarkerForRangeAttribute = "AXStartTextMarkerForTextMarkerRange" as CFString
    private static let endMarkerForRangeAttribute = "AXEndTextMarkerForTextMarkerRange" as CFString
    private static let rangeForMarkersAttribute = "AXTextMarkerRangeForUnorderedTextMarkers" as CFString
    private static let stringForMarkerRangeAttribute = "AXStringForTextMarkerRange" as CFString

    private var webAccessibilityHoldCounts: [pid_t: Int] = [:]

    func applyFieldTimeout(to element: AXUIElement) {
        if let fieldMessagingTimeout {
            AXUIElementSetMessagingTimeout(element, fieldMessagingTimeout)
        }
    }

    @discardableResult
    func acquireWebAccessibility(processID: pid_t, appElement: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(appElement, messagingTimeout)
        if let count = webAccessibilityHoldCounts[processID], count > 0 {
            webAccessibilityHoldCounts[processID] = count + 1
            return true
        }
        let allowBackoff = messagingTimeout >= 0.08
        let acquired = AccessibilityWebAccess.shared.acquire(
            processID: processID,
            allowBackoff: allowBackoff
        ) {
            var manualValue: CFTypeRef?
            let manualRead = AXUIElementCopyAttributeValue(appElement, Self.manualAccessibilityAttribute, &manualValue)
            let prevManual = (manualRead == .success ? (manualValue as? NSNumber)?.boolValue : nil) ?? false
            let manualWrite = AXUIElementSetAttributeValue(appElement, Self.manualAccessibilityAttribute, kCFBooleanTrue)
            if manualWrite == .success {
                return .enabled(AccessibilityWebAccess.PreviousState(manualPrevious: prevManual, enhancedPrevious: nil))
            }

            var enhancedValue: CFTypeRef?
            let enhancedRead = AXUIElementCopyAttributeValue(appElement, Self.enhancedUserInterfaceAttribute, &enhancedValue)
            let prevEnhanced = (enhancedRead == .success ? (enhancedValue as? NSNumber)?.boolValue : nil) ?? false
            let enhancedWrite = AXUIElementSetAttributeValue(appElement, Self.enhancedUserInterfaceAttribute, kCFBooleanTrue)
            if enhancedWrite == .success {
                return .enabled(AccessibilityWebAccess.PreviousState(manualPrevious: nil, enhancedPrevious: prevEnhanced))
            }
            return .failed(enhancedWrite == .cannotComplete ? enhancedWrite : manualWrite)
        }
        if acquired {
            webAccessibilityHoldCounts[processID] = 1
        }
        return acquired
    }

    func focusedReadings(processID: pid_t, includeSystemFocus: Bool = true) -> [AccessibilityTextReading] {
        readDeadline = readBudget.map { ProcessInfo.processInfo.systemUptime + $0 }
        defer { readDeadline = nil }
        let appElement = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(
            appElement,
            messagingTimeout
        )
        let acquiredHere = webAccessibilityHoldCounts[processID, default: 0] == 0
            && acquireWebAccessibility(processID: processID, appElement: appElement)

        var candidates: [(element: AXUIElement, source: String)] = []
        if let appFocused = AccessibilityFocusReader.focusedElement(in: appElement).element {
            appendUnique(appFocused, source: "application-focus", to: &candidates)
        }

        if includeSystemFocus {
            let systemWide = AXUIElementCreateSystemWide()
            if let systemFocused = AccessibilityFocusReader.focusedElement(in: systemWide).element,
                AccessibilityFocusReader.processID(of: systemFocused) == processID
            {
                appendUnique(systemFocused, source: "system-focus", to: &candidates)
            }
        }

        var readings: [AccessibilityTextReading] = []
        for candidate in candidates {
            if let fieldMessagingTimeout {
                AXUIElementSetMessagingTimeout(candidate.element, fieldMessagingTimeout)
            }
            guard isEditable(candidate.element) else { continue }

            let candidateReadings = makeReadings(
                from: candidate.element,
                appElement: appElement,
                focusSource: candidate.source
            )
            readings.append(contentsOf: candidateReadings)
        }
        if readings.isEmpty {
            readings = webSelectionFallbackReadings(
                candidates: candidates,
                appElement: appElement,
                processID: processID
            )
        }
        if readings.isEmpty, acquiredHere {
            restoreWebAccessibility(processID: processID, appElement: appElement)
        }
        return readings
    }

    func restoreWebAccessibility(processID: pid_t, appElement: AXUIElement) {
        guard let count = webAccessibilityHoldCounts[processID], count > 0 else { return }
        if count > 1 {
            webAccessibilityHoldCounts[processID] = count - 1
            return
        }
        webAccessibilityHoldCounts.removeValue(forKey: processID)
        AccessibilityWebAccess.shared.release(processID: processID) { previous in
            if let manualPrevious = previous.manualPrevious {
                _ = AXUIElementSetAttributeValue(
                    appElement,
                    Self.manualAccessibilityAttribute,
                    manualPrevious ? kCFBooleanTrue : kCFBooleanFalse
                )
            }
            if let enhancedPrevious = previous.enhancedPrevious {
                _ = AXUIElementSetAttributeValue(
                    appElement,
                    Self.enhancedUserInterfaceAttribute,
                    enhancedPrevious ? kCFBooleanTrue : kCFBooleanFalse
                )
            }
        }
    }

    func isEditable(_ element: AXUIElement) -> Bool {
        guard copyString(kAXSubroleAttribute as CFString, from: element) != kAXSecureTextFieldSubrole,
            copyBool("AXProtectedContent" as CFString, from: element) != true else { return false }
        return AccessibilityFocusReader.editableState(of: element) == true
    }

    func textValue(from element: AXUIElement) -> AccessibilityTextValue? {
        let parameterizedAttributes = parameterizedAttributeNames(of: element)
        if let nativeValue = nativeTextValue(
            from: element,
            parameterizedAttributes: parameterizedAttributes
        ) {
            return nativeValue
        }
        guard let markerSnapshot = markerSnapshot(
            from: element,
            parameterizedAttributes: parameterizedAttributes
        ) else {
            return nil
        }
        return AccessibilityTextValue(text: markerSnapshot.text, source: "text-markers")
    }

    func markerReading(for reading: AccessibilityTextReading) -> AccessibilityTextReading? {
        guard let fallback = markerReading(
            from: reading.targetElement,
            appElement: reading.appElement,
            focusSource: reading.focusSource
        ) else {
            return nil
        }
        if reading.selection == fallback.selection,
            reading.fieldText.utf16.elementsEqual(fallback.fieldText.utf16)
        {
            return nil
        }
        return fallback
    }

    private func nativeTextValue(
        from element: AXUIElement,
        parameterizedAttributes: Set<String>
    ) -> AccessibilityTextValue? {
        let attributes = attributeNames(of: element)

        if parameterizedAttributes.contains(kAXStringForRangeParameterizedAttribute as String),
            attributes.contains(kAXNumberOfCharactersAttribute as String),
            let documentLength = copyInteger(kAXNumberOfCharactersAttribute as CFString, from: element),
            documentLength >= 0,
            documentLength <= Self.maximumFieldUTF16Length,
            let text = copyStringForRange(
                NSRange(location: 0, length: documentLength),
                from: element
            ),
            documentLength == 0 || !text.isEmpty
        {
            return AccessibilityTextValue(text: text, source: "string-for-range")
        }

        guard let value = copyString(kAXValueAttribute as CFString, from: element),
            value.utf16.count <= Self.maximumFieldUTF16Length
        else {
            return nil
        }
        return AccessibilityTextValue(text: value, source: "value")
    }

    func makeReadings(
        from element: AXUIElement,
        appElement: AXUIElement,
        focusSource: String
    ) -> [AccessibilityTextReading] {
        var result: [AccessibilityTextReading] = []
        let parameterizedAttributes = parameterizedAttributeNames(of: element)
        var hasCompleteNativeReading = false

        if let textValue = nativeTextValue(
            from: element,
            parameterizedAttributes: parameterizedAttributes
        ) {
            let reportedSelection = copyRange(
                kAXSelectedTextRangeAttribute as CFString,
                from: element
            )
            let selection = reportedSelection.flatMap {
                isValid($0, inUTF16Length: textValue.text.utf16.count) ? $0 : nil
            }
            result.append(
                AccessibilityTextReading(
                    appElement: appElement,
                    targetElement: element,
                    fieldText: textValue.text,
                    selection: selection,
                    source: "native-\(textValue.source)",
                    focusSource: focusSource
                )
            )
            hasCompleteNativeReading = !textValue.text.isEmpty && selection != nil
        }

        // Defer expensive marker IPC when native text and selection are already
        // available; callers fall back to `markerReading(for:)` only if matching fails.
        if !hasCompleteNativeReading,
            let markerReading = markerReading(
                from: element,
                appElement: appElement,
                focusSource: focusSource,
                parameterizedAttributes: parameterizedAttributes
            )
        {
            let isDuplicate = result.contains {
                $0.selection == markerReading.selection
                    && $0.fieldText.utf16.elementsEqual(markerReading.fieldText.utf16)
            }
            if !isDuplicate {
                result.append(markerReading)
            }
        }

        return result
    }

    private func markerReading(
        from element: AXUIElement,
        appElement: AXUIElement,
        focusSource: String,
        parameterizedAttributes: Set<String>? = nil
    ) -> AccessibilityTextReading? {
        guard let snapshot = markerSnapshot(
            from: element,
            parameterizedAttributes: parameterizedAttributes
        ) else { return nil }
        return AccessibilityTextReading(
            appElement: appElement,
            targetElement: element,
            fieldText: snapshot.text,
            selection: snapshot.selection,
            source: "text-markers",
            focusSource: focusSource
        )
    }

    private func markerSnapshot(
        from element: AXUIElement,
        parameterizedAttributes: Set<String>? = nil
    ) -> MarkerSnapshot? {
        let parameterizedAttributes = parameterizedAttributes ?? parameterizedAttributeNames(of: element)
        guard parameterizedAttributes.contains(Self.startMarkerForRangeAttribute as String),
            parameterizedAttributes.contains(Self.endMarkerForRangeAttribute as String),
            parameterizedAttributes.contains(Self.rangeForMarkersAttribute as String),
            parameterizedAttributes.contains(Self.stringForMarkerRangeAttribute as String),
            let selectedRange = copyOpaque(Self.selectedMarkerRangeAttribute, from: element),
            let documentStart = copyOpaque(Self.documentStartMarkerAttribute, from: element),
            let documentEnd = copyOpaque(Self.documentEndMarkerAttribute, from: element),
            let selectionStart = copyOpaqueParameterized(
                Self.startMarkerForRangeAttribute,
                parameter: selectedRange,
                from: element
            ),
            let selectionEnd = copyOpaqueParameterized(
                Self.endMarkerForRangeAttribute,
                parameter: selectedRange,
                from: element
            ),
            let beforeRange = markerRange(from: documentStart, to: selectionStart, on: element),
            let beforeText = stringForMarkerRange(beforeRange, on: element)
        else {
            return nil
        }

        guard let selectedText = stringForMarkerRange(selectedRange, on: element) else { return nil }
        let afterText: String
        if let afterRange = markerRange(from: selectionEnd, to: documentEnd, on: element),
            let text = stringForMarkerRange(afterRange, on: element)
        {
            afterText = text
        } else { return nil }

        let fieldText = beforeText + selectedText + afterText
        guard fieldText.utf16.count <= Self.maximumFieldUTF16Length else {
            return nil
        }

        return MarkerSnapshot(
            text: fieldText,
            selection: NSRange(
                location: beforeText.utf16.count,
                length: selectedText.utf16.count
            )
        )
    }



    private func appendUnique(
        _ element: AXUIElement,
        source: String,
        to candidates: inout [(element: AXUIElement, source: String)]
    ) {
        guard !candidates.contains(where: { CFEqual($0.element, element) }) else { return }
        candidates.append((element, source))
    }

    private func attributeNames(of element: AXUIElement) -> Set<String> {
        guard canRead else { return [] }
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(element, &names) == .success,
            let values = names as? [String]
        else {
            return []
        }
        return Set(values)
    }

    private func parameterizedAttributeNames(of element: AXUIElement) -> Set<String> {
        guard canRead else { return [] }
        var names: CFArray?
        guard AXUIElementCopyParameterizedAttributeNames(element, &names) == .success,
            let values = names as? [String]
        else {
            return []
        }
        return Set(values)
    }

    func copyBool(_ attribute: CFString, from element: AXUIElement) -> Bool? {
        (copyOpaque(attribute, from: element) as? NSNumber)?.boolValue
    }

    private func copyInteger(_ attribute: CFString, from element: AXUIElement) -> Int? {
        (copyOpaque(attribute, from: element) as? NSNumber)?.intValue
    }

    func copyString(_ attribute: CFString, from element: AXUIElement) -> String? {
        let value = copyOpaque(attribute, from: element)
        if let text = value as? String {
            return text
        }
        if let attributedText = value as? NSAttributedString {
            return attributedText.string
        }
        return nil
    }

    private func copyRange(_ attribute: CFString, from element: AXUIElement) -> NSRange? {
        guard let value = copyOpaque(attribute, from: element),
            CFGetTypeID(value) == AXValueGetTypeID(),
            AXValueGetType(value as! AXValue) == .cfRange
        else {
            return nil
        }

        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(value as! AXValue, .cfRange, &range),
            range.location != kCFNotFound,
            range.location >= 0,
            range.length >= 0
        else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }

    private func copyStringForRange(_ range: NSRange, from element: AXUIElement) -> String? {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return nil }
        guard let value = copyOpaqueParameterized(
            kAXStringForRangeParameterizedAttribute as CFString,
            parameter: rangeValue,
            from: element
        ) else {
            return nil
        }
        if let text = value as? String {
            return text
        }
        if let attributedText = value as? NSAttributedString {
            return attributedText.string
        }
        return nil
    }

    private func markerRange(
        from start: CFTypeRef,
        to end: CFTypeRef,
        on element: AXUIElement
    ) -> CFTypeRef? {
        copyOpaqueParameterized(
            Self.rangeForMarkersAttribute,
            parameter: [start, end] as CFArray,
            from: element
        )
    }

    private func stringForMarkerRange(_ range: CFTypeRef, on element: AXUIElement) -> String? {
        let value = copyOpaqueParameterized(
            Self.stringForMarkerRangeAttribute,
            parameter: range,
            from: element
        )
        if let text = value as? String {
            return text
        }
        if let attributedText = value as? NSAttributedString {
            return attributedText.string
        }
        return nil
    }

    func copyOpaque(_ attribute: CFString, from element: AXUIElement) -> CFTypeRef? {
        guard canRead else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value
    }

    func copyOpaqueParameterized(
        _ attribute: CFString,
        parameter: CFTypeRef,
        from element: AXUIElement
    ) -> CFTypeRef? {
        guard canRead else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            attribute,
            parameter,
            &value
        ) == .success else {
            return nil
        }
        return value
    }

    private func isValid(_ range: NSRange, inUTF16Length length: Int) -> Bool {
        range.location != NSNotFound
            && range.location >= 0
            && range.length >= 0
            && range.location <= length
            && range.length <= length - range.location
    }
}

/// Browser accessibility stays enabled until every reader has finished using it.
final class AccessibilityWebAccess: @unchecked Sendable {
    struct PreviousState {
        let manualPrevious: Bool?
        let enhancedPrevious: Bool?
    }

    enum EnableResult {
        case enabled(PreviousState)
        case failed(AXError)
    }

    static let shared = AccessibilityWebAccess()
    private let lock = NSLock()
    private var processes: [pid_t: (readers: Int, previous: PreviousState)] = [:]
    private var retryAfter: [pid_t: TimeInterval] = [:]

    func acquire(processID: pid_t, allowBackoff: Bool = true, enable: () -> EnableResult) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if var state = processes[processID] {
            state.readers += 1
            processes[processID] = state
            return true
        }
        let now = ProcessInfo.processInfo.systemUptime
        retryAfter = retryAfter.filter { $0.value > now }
        guard retryAfter[processID] == nil else { return false }
        switch enable() {
        case .enabled(let previous):
            processes[processID] = (readers: 1, previous: previous)
            return true
        case .failed(let error):
            if allowBackoff, error != .cannotComplete {
                let delay: TimeInterval = error == .attributeUnsupported || error == .notImplemented ? 60 : 1
                retryAfter[processID] = now + delay
            }
            return false
        }
    }

    func release(processID: pid_t, restore: (PreviousState) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard var state = processes[processID] else { return }
        state.readers -= 1
        if state.readers == 0 {
            processes.removeValue(forKey: processID)
            restore(state.previous)
        } else {
            processes[processID] = state
        }
    }
}
