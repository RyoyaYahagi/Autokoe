import ApplicationServices
import Carbon
import Foundation

/// Best-effort AX witness for a native draft. Reads happen off the delivery/main
/// queue, may miss the existing send deadline, and can never delay or send a key.
final class AutoLearnTextEditDraftProbe: @unchecked Sendable {
    struct Reading {
        let text: String
        let selection: NSRange?
    }

    struct Anchor: @unchecked Sendable {
        let processID: pid_t
        let application: AXUIElement
        let field: AXUIElement
        let window: AXUIElement
        let document: String?

        func read(requireFocus: Bool) -> Reading? {
            guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(),
                AccessibilityFocusReader.processID(of: field) == processID,
                Self.isOrdinaryTextArea(field),
                let currentWindow = Self.elementAttribute(kAXWindowAttribute as CFString, on: field),
                CFEqual(currentWindow, window),
                AccessibilityFocusReader.stringAttribute("AXDocument" as CFString, from: window) == document
            else { return nil }
            if requireFocus {
                guard isFocused() else { return nil }
            }
            // Recheck immediately before reading any value. Never use web/marker
            // fallbacks, a new focused editor, clipboard history or a sent message.
            guard !IsSecureEventInputEnabled(),
                let text = Self.textValue(of: field),
                !IsSecureEventInputEnabled()
            else { return nil }
            let selection = Self.selection(of: field)
            guard !IsSecureEventInputEnabled(), !requireFocus || isFocused() else { return nil }
            return Reading(text: text, selection: selection)
        }

        func isFocused() -> Bool {
            guard AccessibilityFocusReader.boolAttribute(kAXFrontmostAttribute as CFString, from: application) == true,
                let focused = AccessibilityFocusReader.focusedElement(in: application).element,
                CFEqual(focused, field),
                let focusedWindow = Self.elementAttribute(kAXFocusedWindowAttribute as CFString, on: application)
            else { return false }
            return CFEqual(focusedWindow, window)
        }

        static func capture(processID: pid_t) -> Anchor? {
            guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(),
                processID != ProcessInfo.processInfo.processIdentifier else { return nil }
            let application = AXUIElementCreateApplication(processID)
            AXUIElementSetMessagingTimeout(application, 0.015)
            guard AccessibilityFocusReader.boolAttribute(kAXFrontmostAttribute as CFString, from: application) == true,
                let field = AccessibilityFocusReader.focusedElement(in: application).element,
                AccessibilityFocusReader.processID(of: field) == processID else { return nil }
            AXUIElementSetMessagingTimeout(field, 0.015)
            guard Self.isOrdinaryTextArea(field),
                let window = elementAttribute(kAXWindowAttribute as CFString, on: field)
            else { return nil }
            AXUIElementSetMessagingTimeout(window, 0.015)
            let anchor = Anchor(
                processID: processID, application: application, field: field, window: window,
                document: AccessibilityFocusReader.stringAttribute("AXDocument" as CFString, from: window)
            )
            guard let reading = anchor.read(requireFocus: true),
                AutoLearnRetainedDraftPolicy.wasEmpty(fieldText: reading.text, selection: reading.selection)
            else { return nil }
            return anchor
        }

        private static func isOrdinaryTextArea(_ field: AXUIElement) -> Bool {
            AccessibilityFocusReader.stringAttribute(kAXRoleAttribute as CFString, from: field) == kAXTextAreaRole
                && AccessibilityFocusReader.stringAttribute(kAXSubroleAttribute as CFString, from: field) != kAXSecureTextFieldSubrole
                && AccessibilityFocusReader.boolAttribute("AXProtectedContent" as CFString, from: field) != true
                && AccessibilityFocusReader.boolAttribute("AXEditable" as CFString, from: field) != false
                && AccessibilityFocusReader.boolAttribute(kAXEnabledAttribute as CFString, from: field) != false
        }

        private static func elementAttribute(_ name: CFString, on element: AXUIElement) -> AXUIElement? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name, &value) == .success,
                let value, CFGetTypeID(value) == AXUIElementGetTypeID()
            else { return nil }
            return unsafeBitCast(value, to: AXUIElement.self)
        }

        private static func textValue(of element: AXUIElement) -> String? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &raw) == .success
            else { return nil }
            if let text = raw as? String { return text }
            return (raw as? NSAttributedString)?.string
        }

        private static func selection(of element: AXUIElement) -> NSRange? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &raw) == .success,
                let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            let value = unsafeBitCast(raw, to: AXValue.self)
            guard AXValueGetType(value) == .cfRange else { return nil }
            var range = CFRange(location: 0, length: 0)
            guard AXValueGetValue(value, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
            return NSRange(location: range.location, length: range.length)
        }
    }

    /// A pre-Return witness is consumed exactly once. The expected text came from
    /// this paste, not from AX or the clipboard history.
    struct Witness: Sendable {
        let anchor: Anchor
        let expectedText: String
    }

    private static let queue = DispatchQueue(label: "com.ryoyayahagi.autokoe.retained-draft", qos: .userInitiated)
    private let lock = NSLock()
    private let processID: pid_t
    private let expectedText: String
    // The lock only protects the proof state; it never encloses AX calls.
    private var proof = AutoLearnRetainedDraftProof<Anchor>()

    init(processID: pid_t, expectedText: String) {
        self.processID = processID
        self.expectedText = expectedText
        Self.queue.async { [weak self] in
            guard let self, self.lock.withLock({ self.proof.needsEmptyWitness }),
                let anchor = Anchor.capture(processID: processID) else { return }
            self.lock.withLock { self.proof.recordEmptyWitness(anchor) }
        }
    }

    /// Called *before* the paste is posted. A read still in flight is not valid
    /// evidence that the text field was empty before insertion.
    func pinBeforePaste(processID: pid_t?) -> Bool {
        let eligible = processID == self.processID && !IsSecureEventInputEnabled()
        return lock.withLock { proof.pinBeforePaste(eligible: eligible) }
    }

    func sampleAfterPaste() {
        guard lock.withLock({ proof.startSamplingInsertion() }) else { return }
        for delay in [20, 65] {
            Self.queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                guard let self, let pinned = self.lock.withLock({ self.proof.anchorForInsertion }),
                    let reading = pinned.read(requireFocus: true),
                    AutoLearnRetainedDraftPolicy.confirmsInsertedDraft(
                        expected: self.expectedText, fieldText: reading.text, selection: reading.selection
                    )
                else { return }
                let now = ProcessInfo.processInfo.systemUptime
                self.lock.withLock { self.proof.recordInsertion(observedAt: now) }
            }
        }
    }

    /// Called immediately before the already-scheduled Return, with no waiting.
    func consumeBeforeReturn(frontmostProcessID: pid_t?) -> Witness? {
        let eligible = frontmostProcessID == processID && !IsSecureEventInputEnabled()
        let now = ProcessInfo.processInfo.systemUptime
        guard let anchor = lock.withLock({ proof.consumeBeforeReturn(eligible: eligible, now: now) })
        else { return nil }
        return Witness(anchor: anchor, expectedText: expectedText)
    }
}
