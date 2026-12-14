import Foundation

enum ScreenContextSettings {
    static let enabledKey = "screenContextEnabled"
    static let ocrFallbackEnabledKey = "screenContextOCRFallbackEnabled"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }

    static func isOCRFallbackEnabled(in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(in: defaults) && defaults.bool(forKey: ocrFallbackEnabledKey)
    }

    static func setOCRFallbackEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: ocrFallbackEnabledKey)
    }
}
