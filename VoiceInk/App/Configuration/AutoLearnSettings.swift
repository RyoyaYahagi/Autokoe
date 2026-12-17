import Foundation

enum AutoLearnSettings {
    static let isEnabledKey = "IsAutoLearnDictionaryEnabled"
    static let minimumCorrectionsKey = "AutoLearnDictionaryMinimumCorrections"
    static let defaultMinimumCorrections = 2
    static let applyApprovedRulesKey = "AutoLearnApplyApprovedRules"
    static let legacyApplyScopedRulesKey = "AutoLearnApplyApprovedInputAppRules"

    static var appliesApprovedRules: Bool {
        if let value = UserDefaults.standard.object(forKey: applyApprovedRulesKey) as? Bool {
            return value
        }
        return UserDefaults.standard.object(forKey: legacyApplyScopedRulesKey) as? Bool ?? true
    }
    static let hasFailureKey = "AutoLearnDictionaryHasFailure"
    static let failureMessageKey = "AutoLearnDictionaryFailureMessage"
    static let dataHealthFailureKey = "AutoLearnDictionaryIsDataHealthFailure"

    static func registerDefaults(defaults: UserDefaults = .standard) {
        defaults.register(defaults: [
            isEnabledKey: true,
            minimumCorrectionsKey: defaultMinimumCorrections,
        ])
    }

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: isEnabledKey)
    }

    static var minimumCorrections: Int {
        minimumCorrections(in: .standard)
    }

    static func minimumCorrections(in defaults: UserDefaults) -> Int {
        guard defaults.object(forKey: minimumCorrectionsKey) != nil else {
            return defaultMinimumCorrections
        }
        return clampedMinimumCorrections(defaults.integer(forKey: minimumCorrectionsKey))
    }

    static func clampedMinimumCorrections(_ value: Int) -> Int {
        min(3, max(1, value))
    }

    static func recordFailure(
        _ error: Error,
        defaults: UserDefaults = .standard,
        isDataHealthFailure: Bool = false
    ) {
        let nsError = error as NSError
        var details = [nsError.localizedDescription]
        if let reason = nsError.localizedFailureReason,
            !reason.isEmpty,
            !details.contains(reason)
        {
            details.append(reason)
        }
        if let suggestion = nsError.localizedRecoverySuggestion,
            !suggestion.isEmpty,
            !details.contains(suggestion)
        {
            details.append(suggestion)
        }
        let message = details
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        defaults.set(
            message.isEmpty ? String(localized: "Auto-Learn is unavailable.") : message,
            forKey: failureMessageKey
        )
        defaults.set(isDataHealthFailure || defaults.bool(forKey: dataHealthFailureKey), forKey: dataHealthFailureKey)
        defaults.set(true, forKey: hasFailureKey)
    }

    static func clearFailure(defaults: UserDefaults = .standard, includingDataHealthFailure: Bool = false) {
        guard includingDataHealthFailure || !defaults.bool(forKey: dataHealthFailureKey) else { return }
        defaults.set(false, forKey: hasFailureKey)
        defaults.removeObject(forKey: failureMessageKey)
        defaults.removeObject(forKey: dataHealthFailureKey)
    }
}
