import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import ScreenCaptureKit
import Vision
import os

final class ScreenContextCaptureService: @unchecked Sendable {
    static let shared = ScreenContextCaptureService()

    private let logger = Logger(subsystem: "com.ryoyayahagi.autokoe", category: "ScreenContext")
    private let axBudgetSeconds: TimeInterval = 0.15
    private let ocrTimeoutNanoseconds: UInt64 = 400_000_000
    private let ocrQueue = DispatchQueue(label: "com.ryoyayahagi.autokoe.screen-context.ocr", qos: .utility)
    private let ocrInFlight = OSAllocatedUnfairLock(initialState: false)

    private init() {}

    func captureCurrentContext(allowOCRFallback: Bool) async -> ScreenContextSnapshot? {
        guard !Task.isCancelled else { return nil }
        if IsSecureEventInputEnabled() {
            logger.debug("Screen context skipped: secure event input is enabled")
            return nil
        }

        let frontmost = await MainActor.run { () -> (pid: pid_t, name: String?, bundleID: String?)? in
            guard let app = NSWorkspace.shared.frontmostApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier
            else {
                return nil
            }
            return (app.processIdentifier, app.localizedName, app.bundleIdentifier)
        }
        guard let frontmost else { return nil }

        if ScreenContextPrivacyGuard.shouldBlock(
            bundleIdentifier: frontmost.bundleID,
            windowTitle: nil,
            isSecureInput: false
        ) {
            logger.debug("Screen context skipped: excluded bundle identifier")
            return nil
        }

        guard !Task.isCancelled else { return nil }
        let axResult = readAccessibilityContext(pid: frontmost.pid)
        if axResult.isSecureField {
            logger.debug("Screen context skipped: focused AX secure text field")
            return nil
        }

        if ScreenContextPrivacyGuard.shouldBlock(
            bundleIdentifier: frontmost.bundleID,
            windowTitle: axResult.windowTitle,
            isSecureInput: false
        ) {
            logger.debug("Screen context skipped: private window title")
            return nil
        }

        var ocrText: String?
        let axTextLength = (axResult.focusedText?.count ?? 0) + (axResult.windowTitle?.count ?? 0)
        if allowOCRFallback, axTextLength < 24, !Task.isCancelled, CGPreflightScreenCaptureAccess() {
            ocrText = await captureAndRecognizeFrontWindow(pid: frontmost.pid)
        }

        let hasAX = (axResult.windowTitle?.isEmpty == false) || (axResult.focusedText?.isEmpty == false)
        let hasOCR = (ocrText?.isEmpty == false)
        let source: ScreenContextSource
        switch (hasAX, hasOCR) {
        case (true, true): source = .accessibilityAndOCR
        case (true, false): source = .accessibility
        case (false, true): source = .ocrFallback
        case (false, false): source = .none
        }

        guard source != .none else { return nil }
        return ScreenContextSnapshot(
            appName: frontmost.name,
            bundleIdentifier: frontmost.bundleID,
            windowTitle: axResult.windowTitle,
            focusedSurroundingText: axResult.focusedText,
            ocrText: ocrText,
            source: source,
            isSecureInput: false
        )
    }

    private struct AXReadResult {
        let windowTitle: String?
        let focusedText: String?
        let isSecureField: Bool
    }

    private func readAccessibilityContext(pid: pid_t) -> AXReadResult {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.05)

        var windowTitle: String?
        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
           let rawWindow = windowRef,
           CFGetTypeID(rawWindow) == AXUIElementGetTypeID()
        {
            let windowElement = unsafeDowncast(rawWindow, to: AXUIElement.self)
            let title = AccessibilityFocusReader.stringAttribute(kAXTitleAttribute as CFString, from: windowElement)
            let doc = AccessibilityFocusReader.stringAttribute(kAXDocumentAttribute as CFString, from: windowElement)
            let parts = [title, doc].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !parts.isEmpty {
                windowTitle = parts.joined(separator: " ")
            }
        }

        let focusRead = AccessibilityFocusReader.focusedElement(in: appElement)
        if let focusedElement = focusRead.element {
            let subrole = AccessibilityFocusReader.stringAttribute(kAXSubroleAttribute as CFString, from: focusedElement)
            if subrole == (kAXSecureTextFieldSubrole as String) {
                return AXReadResult(windowTitle: windowTitle, focusedText: nil, isSecureField: true)
            }
        }

        let reader = AccessibilityTextReader(
            messagingTimeout: 0.05,
            fieldMessagingTimeout: 0.05,
            readBudget: axBudgetSeconds
        )
        defer { reader.restoreWebAccessibility(processID: pid, appElement: appElement) }

        let readings = reader.focusedReadings(processID: pid, includeSystemFocus: true)
        guard let best = readings.first, !best.fieldText.isEmpty else {
            return AXReadResult(windowTitle: windowTitle, focusedText: nil, isSecureField: false)
        }
        let surrounding = extractSurroundingText(best.fieldText, selection: best.selection)
        return AXReadResult(windowTitle: windowTitle, focusedText: surrounding, isSecureField: false)
    }

    private func extractSurroundingText(_ text: String, selection: NSRange?) -> String {
        let limit = ScreenContextSnapshot.maxFocusedSurroundingCharacters
        guard text.count > limit else { return text }
        let ns = text as NSString
        let anchor = selection?.location ?? ns.length
        let half = limit / 2
        let start = max(0, min(anchor - half, max(0, ns.length - limit)))
        let length = min(limit, ns.length - start)
        return ns.substring(with: NSRange(location: start, length: length))
    }

    private func captureAndRecognizeFrontWindow(pid: pid_t) async -> String? {
        await ScreenContextAsyncTimeout.run(nanoseconds: ocrTimeoutNanoseconds) {
            await self.performWindowOCR(pid: pid)
        }
    }

    private func performWindowOCR(pid: pid_t) async -> String? {
        guard !Task.isCancelled else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard !Task.isCancelled else { return nil }
            guard let window = content.windows.first(where: {
                $0.owningApplication?.processID == pid && $0.isOnScreen && $0.frame.width >= 100 && $0.frame.height >= 80
            }) else {
                return nil
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            config.width = min(Int(window.frame.width), 1280)
            config.height = min(Int(window.frame.height), 960)
            config.showsCursor = false

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard !Task.isCancelled else { return nil }
            return await recognizeText(in: image)
        } catch {
            logger.debug("Screen context OCR fallback skipped: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func recognizeText(in image: CGImage) async -> String? {
        guard !Task.isCancelled else { return nil }
        guard ScreenContextOCRPolicy.isValidImageSize(width: image.width, height: image.height) else {
            return nil
        }
        let acquired = ocrInFlight.withLock { inFlight -> Bool in
            guard !inFlight else { return false }
            inFlight = true
            return true
        }
        guard acquired else {
            logger.debug("Screen context OCR skipped: previous OCR request still in flight")
            return nil
        }

        return await withCheckedContinuation { continuation in
            ocrQueue.async { [self] in
                defer {
                    ocrInFlight.withLock { $0 = false }
                }
                let text = autoreleasepool { () -> String? in
                    let request = VNRecognizeTextRequest()
                    // `.fast` does not support Japanese (`ja-JP`) on macOS and hits a known
                    // TextRecognition EXC_BREAKPOINT (`__SwiftNativeNSArrayWithContiguousStorage._objectAt`)
                    // crash on macOS 15.7/26.x. Use `.accurate` and filter against supported languages.
                    request.recognitionLevel = .accurate
                    request.usesLanguageCorrection = false
                    if let supported = try? request.supportedRecognitionLanguages(),
                       let languages = ScreenContextOCRPolicy.resolveLanguages(supported: supported)
                    {
                        request.recognitionLanguages = languages
                    }

                    let handler = VNImageRequestHandler(cgImage: image, options: [:])
                    do {
                        try handler.perform([request])
                    } catch {
                        return nil
                    }

                    // Copy bridged NSArray results into a local Swift Array before iterating.
                    let observations = Array(request.results ?? [])
                    guard !observations.isEmpty else { return nil }

                    var lines: [String] = []
                    lines.reserveCapacity(observations.count)
                    for observation in observations {
                        let candidates = observation.topCandidates(1)
                        guard !candidates.isEmpty, let candidate = candidates.first else { continue }
                        let line = candidate.string
                        if !line.isEmpty {
                            lines.append(line)
                        }
                    }
                    guard !lines.isEmpty else { return nil }
                    return String(lines.joined(separator: "\n").prefix(800))
                }
                continuation.resume(returning: text)
            }
        }
    }
}
