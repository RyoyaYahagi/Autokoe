import Foundation

enum ScreenContextPrivacyGuard {
    static let defaultExcludedBundleIdentifiers: Set<String> = [
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.dashlane.Dashlane",
        "com.lastpass.LastPass",
        "com.apple.SecurityAgent",
        "com.apple.systempreferences",
    ]

    static let privateWindowMarkers: [String] = [
        "private",
        "incognito",
        "inprivate",
        "プライベート",
        "シークレット",
    ]

    static func shouldBlock(
        bundleIdentifier: String?,
        windowTitle: String?,
        isSecureInput: Bool,
        excludedBundleIdentifiers: Set<String> = defaultExcludedBundleIdentifiers
    ) -> Bool {
        if isSecureInput {
            return true
        }
        if let bundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundleID.isEmpty,
           excludedBundleIdentifiers.contains(bundleID)
        {
            return true
        }
        if let title = windowTitle?.lowercased(), !title.isEmpty {
            if privateWindowMarkers.contains(where: { title.contains($0) }) {
                return true
            }
        }
        return false
    }
}
