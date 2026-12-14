import Foundation

// 旧 VoiceInk の保存先から Autokoe の保存先へ、既存データを削除せず初回引き継ぎする。
enum LegacyVoiceInkDataMigrator {
    struct MigrationReport: Equatable {
        var copiedItems: [String] = []
        var skippedExistingItems: [String] = []
    }

    private static let storePrefixes = ["default.store", "dictionary.store", "stats.store"]
    private static let directoryNames = ["Recordings", "DictionaryBackups", "LocalHaas"]

    @discardableResult
    static func migrateIfNeeded(
        applicationSupportDirectory: URL = AppDirectories.applicationSupport,
        fileManager: FileManager = .default
    ) -> MigrationReport {
        var report = MigrationReport()
        let legacyRoot = applicationSupportDirectory.appendingPathComponent(
            AppDirectories.legacyFolderName, isDirectory: true)
        let targetRoot = applicationSupportDirectory.appendingPathComponent(
            AppDirectories.folderName, isDirectory: true)

        if fileManager.fileExists(atPath: legacyRoot.path) {
            try? fileManager.createDirectory(at: targetRoot, withIntermediateDirectories: true)
            migrateStores(from: legacyRoot, to: targetRoot, fileManager: fileManager, report: &report)
            migrateDirectories(from: legacyRoot, to: targetRoot, fileManager: fileManager, report: &report)
            migrateAutoLearnJSONFiles(from: legacyRoot, to: targetRoot, fileManager: fileManager, report: &report)
        }

        let customSoundsReport = migrateCustomSoundsIfNeeded(
            applicationSupportDirectory: applicationSupportDirectory,
            fileManager: fileManager
        )
        report.copiedItems.append(contentsOf: customSoundsReport.copiedItems)
        report.skippedExistingItems.append(contentsOf: customSoundsReport.skippedExistingItems)
        return report
    }

    @discardableResult
    static func migrateCustomSoundsIfNeeded(
        applicationSupportDirectory: URL = AppDirectories.applicationSupport,
        fileManager: FileManager = .default
    ) -> MigrationReport {
        var report = MigrationReport()
        let legacyCustomSounds = applicationSupportDirectory
            .appendingPathComponent("VoiceInk", isDirectory: true)
            .appendingPathComponent("CustomSounds", isDirectory: true)
        let targetCustomSounds = applicationSupportDirectory
            .appendingPathComponent(AppDirectories.folderName, isDirectory: true)
            .appendingPathComponent("CustomSounds", isDirectory: true)

        guard fileManager.fileExists(atPath: legacyCustomSounds.path) else {
            return report
        }

        // 移行先に既にカスタム音声ファイルがある場合は上書きしない。
        if let existing = try? fileManager.contentsOfDirectory(atPath: targetCustomSounds.path),
            existing.contains(where: { !$0.hasPrefix(".") })
        {
            report.skippedExistingItems.append("CustomSounds")
            return report
        }

        try? fileManager.createDirectory(at: targetCustomSounds, withIntermediateDirectories: true)
        guard let entries = try? fileManager.contentsOfDirectory(atPath: legacyCustomSounds.path) else {
            return report
        }

        for entry in entries.sorted() where !entry.hasPrefix(".") {
            let source = legacyCustomSounds.appendingPathComponent(entry)
            let destination = targetCustomSounds.appendingPathComponent(entry)
            guard !fileManager.fileExists(atPath: destination.path) else {
                report.skippedExistingItems.append("CustomSounds/\(entry)")
                continue
            }
            if (try? fileManager.copyItem(at: source, to: destination)) != nil {
                report.copiedItems.append("CustomSounds/\(entry)")
            }
        }
        return report
    }

    private static func migrateStores(
        from legacyRoot: URL,
        to targetRoot: URL,
        fileManager: FileManager,
        report: inout MigrationReport
    ) {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: legacyRoot.path) else { return }

        for prefix in storePrefixes {
            let targetPrimary = targetRoot.appendingPathComponent(prefix)
            // 本体ストアが既に存在する場合、旧 WAL/SHM が混入すると SQLite が破損するため一式スキップする。
            if fileManager.fileExists(atPath: targetPrimary.path) {
                report.skippedExistingItems.append(prefix)
                continue
            }

            let matching = entries.filter { $0 == prefix || $0.hasPrefix("\(prefix)-") }.sorted()
            for name in matching {
                let source = legacyRoot.appendingPathComponent(name)
                let destination = targetRoot.appendingPathComponent(name)
                guard !fileManager.fileExists(atPath: destination.path) else {
                    report.skippedExistingItems.append(name)
                    continue
                }
                if (try? fileManager.copyItem(at: source, to: destination)) != nil {
                    report.copiedItems.append(name)
                }
            }
        }
    }

    private static func migrateDirectories(
        from legacyRoot: URL,
        to targetRoot: URL,
        fileManager: FileManager,
        report: inout MigrationReport
    ) {
        for name in directoryNames {
            let source = legacyRoot.appendingPathComponent(name, isDirectory: true)
            let destination = targetRoot.appendingPathComponent(name, isDirectory: true)
            guard fileManager.fileExists(atPath: source.path) else { continue }
            guard !fileManager.fileExists(atPath: destination.path) else {
                report.skippedExistingItems.append(name)
                continue
            }
            if (try? fileManager.copyItem(at: source, to: destination)) != nil {
                report.copiedItems.append(name)
            }
        }
    }

    private static func migrateAutoLearnJSONFiles(
        from legacyRoot: URL,
        to targetRoot: URL,
        fileManager: FileManager,
        report: inout MigrationReport
    ) {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: legacyRoot.path) else { return }
        let jsonFiles = entries.filter { $0.hasPrefix("auto-learn-") && $0.hasSuffix(".json") }.sorted()
        for name in jsonFiles {
            let source = legacyRoot.appendingPathComponent(name)
            let destination = targetRoot.appendingPathComponent(name)
            guard !fileManager.fileExists(atPath: destination.path) else {
                report.skippedExistingItems.append(name)
                continue
            }
            if (try? fileManager.copyItem(at: source, to: destination)) != nil {
                report.copiedItems.append(name)
            }
        }
    }
}
