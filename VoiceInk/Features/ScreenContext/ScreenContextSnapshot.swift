import Foundation

enum ScreenContextSource: String, Sendable, Equatable {
    case accessibility
    case accessibilityAndOCR
    case ocrFallback
    case none
}

/// Memory-only snapshot of the active screen context. Never persisted to disk or SwiftData.
struct ScreenContextSnapshot: Sendable, Equatable {
    static let defaultTTL: TimeInterval = 45
    static let maxFocusedSurroundingCharacters = 400

    let appName: String?
    let bundleIdentifier: String?
    let windowTitle: String?
    let focusedSurroundingText: String?
    let ocrText: String?
    let source: ScreenContextSource
    let isSecureInput: Bool
    let capturedAt: Date
    let ttl: TimeInterval

    init(
        appName: String? = nil,
        bundleIdentifier: String? = nil,
        windowTitle: String? = nil,
        focusedSurroundingText: String? = nil,
        ocrText: String? = nil,
        source: ScreenContextSource = .accessibility,
        isSecureInput: Bool = false,
        capturedAt: Date = Date(),
        ttl: TimeInterval = ScreenContextSnapshot.defaultTTL
    ) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.focusedSurroundingText = focusedSurroundingText.map {
            String($0.prefix(Self.maxFocusedSurroundingCharacters))
        }
        self.ocrText = ocrText
        self.source = source
        self.isSecureInput = isSecureInput
        self.capturedAt = capturedAt
        self.ttl = ttl
    }

    func isValid(at now: Date = Date()) -> Bool {
        guard ttl > 0 else { return false }
        let elapsed = now.timeIntervalSince(capturedAt)
        return elapsed >= 0 && elapsed <= ttl
    }

    var isBlockedByPrivacy: Bool {
        ScreenContextPrivacyGuard.shouldBlock(
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle,
            isSecureInput: isSecureInput
        )
    }
}
