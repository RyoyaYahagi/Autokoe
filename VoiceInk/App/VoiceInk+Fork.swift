import Foundation
import SwiftData

// Autokoe 固有の起動時移行と辞書保守を分離する。
extension VoiceInkApp {
    static func migrateUserDefaultsIfNeeded() {
        let defaults = UserDefaults.standard
        let migrationKey = "AutokoeDidMigrateLegacyBundleDefaults"
        let legacyDomains = ["com.ryoyayahagi.VoiceInk", "com.prakashjoshipax.VoiceInk"]
        guard let currentDomain = Bundle.main.bundleIdentifier else { return }
        let currentValues = defaults.persistentDomain(forName: currentDomain) ?? [:]
        guard currentValues[migrationKey] == nil else { return }

        var writtenKeys = Set(currentValues.keys)
        for legacyDomain in legacyDomains where legacyDomain != currentDomain {
            let legacyDefaults = UserDefaults(suiteName: legacyDomain)
            var legacyValues = legacyDefaults?.persistentDomain(forName: legacyDomain) ?? [:]

            // defaults ドメインから読めない環境でも旧設定を引き継ぐため plist を直接参照する。
            if legacyValues.isEmpty {
                let legacyPlistURL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Preferences/\(legacyDomain).plist")
                if let data = try? Data(contentsOf: legacyPlistURL),
                    let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                    let values = plist as? [String: Any]
                {
                    legacyValues = values
                }
            }

            for (key, value) in legacyValues where !writtenKeys.contains(key) {
                defaults.set(value, forKey: key)
                writtenKeys.insert(key)
            }
        }
        defaults.set(true, forKey: migrationKey)
    }

    static func startForkDictionaryMaintenance(container: ModelContainer) {
        DictionaryAutomaticBackup.shared.start(context: container.mainContext)
    }
}
