import Foundation

enum DictionaryImportExportService {}

@main
struct ReliabilityStorageTests {
    @MainActor static func main() throws {
        try testDictionaryBackupArchive()
        try testLegacyVoiceInkDataMigration()
    }

    @MainActor private static func testDictionaryBackupArchive() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = DictionaryArchive(
            vocabulary: [DictionaryVocabularyEntry(term: "テスト語", createdAt: date)],
            replacements: [DictionaryReplacementEntry(sources: ["ごにんしき"], replacement: "誤認識", createdAt: date)]
        )
        let data = try DictionaryImportExportService.encodeArchive(archive)
        var latest: URL!
        for _ in 0..<35 { latest = try DictionaryBackupArchiveWriter.write(data, to: folder) }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        print("archive count=\(files.count), newest exists=\(FileManager.default.fileExists(atPath: latest.path))")
        precondition(files.count == 30 && FileManager.default.fileExists(atPath: latest.path))
        let restored = try DictionaryImportExportService.decodeArchiveData(Data(contentsOf: latest))
        precondition(restored.archive.vocabulary[0].term == "テスト語")
        precondition(restored.archive.replacements[0].replacement == "誤認識")
        let unrelated = folder.appendingPathComponent("unrelated.json")
        try Data("keep".utf8).write(to: unrelated)
        do {
            _ = try DictionaryBackupArchiveWriter.write(Data("invalid".utf8), to: folder)
            preconditionFailure("Corrupt backup must fail")
        } catch {}
        let afterFailure = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(afterFailure.count == 31)
        _ = try DictionaryBackupArchiveWriter.write(data, to: folder)
        precondition(FileManager.default.fileExists(atPath: unrelated.path))
        print("PASS archive round trip, 30-generation retention, newest preserved, invalid writes and unrelated files")
    }

    private static func testLegacyVoiceInkDataMigration() throws {
        let fm = FileManager.default
        let appSupport = fm.temporaryDirectory.appendingPathComponent("autokoe-migration-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: appSupport) }

        let legacyRoot = appSupport.appendingPathComponent("com.ryoyayahagi.VoiceInk", isDirectory: true)
        let targetRoot = appSupport.appendingPathComponent("com.ryoyayahagi.Autokoe", isDirectory: true)
        let legacySounds = appSupport.appendingPathComponent("VoiceInk/CustomSounds", isDirectory: true)

        try fm.createDirectory(at: legacyRoot.appendingPathComponent("Recordings"), withIntermediateDirectories: true)
        try fm.createDirectory(at: legacyRoot.appendingPathComponent("DictionaryBackups"), withIntermediateDirectories: true)
        try fm.createDirectory(at: legacyRoot.appendingPathComponent("LocalHaas/Models-v1"), withIntermediateDirectories: true)
        try fm.createDirectory(at: legacySounds, withIntermediateDirectories: true)

        try Data("legacy-default".utf8).write(to: legacyRoot.appendingPathComponent("default.store"))
        try Data("legacy-wal".utf8).write(to: legacyRoot.appendingPathComponent("default.store-wal"))
        try Data("legacy-dict".utf8).write(to: legacyRoot.appendingPathComponent("dictionary.store"))
        try Data("legacy-stats".utf8).write(to: legacyRoot.appendingPathComponent("stats.store"))
        try Data("clip".utf8).write(to: legacyRoot.appendingPathComponent("Recordings/clip.wav"))
        try Data("{}".utf8).write(to: legacyRoot.appendingPathComponent("DictionaryBackups/backup.json"))
        try Data("[]".utf8).write(to: legacyRoot.appendingPathComponent("auto-learn-pending-queue.json"))
        try Data("weights".utf8).write(to: legacyRoot.appendingPathComponent("LocalHaas/Models-v1/model.bin"))
        try Data("wav".utf8).write(to: legacySounds.appendingPathComponent("CustomStartSound.wav"))

        let firstReport = LegacyVoiceInkDataMigrator.migrateIfNeeded(applicationSupportDirectory: appSupport, fileManager: fm)
        precondition(firstReport.copiedItems.contains("default.store"))
        precondition(firstReport.copiedItems.contains("default.store-wal"))
        precondition(firstReport.copiedItems.contains("LocalHaas"))
        precondition(firstReport.copiedItems.contains("auto-learn-pending-queue.json"))
        precondition(firstReport.copiedItems.contains("CustomSounds/CustomStartSound.wav"))

        // Legacy data must remain untouched (non-destructive copy).
        precondition(fm.fileExists(atPath: legacyRoot.appendingPathComponent("default.store").path))
        precondition(fm.fileExists(atPath: legacySounds.appendingPathComponent("CustomStartSound.wav").path))
        let copiedWeights = try Data(contentsOf: targetRoot.appendingPathComponent("LocalHaas/Models-v1/model.bin"))
        precondition(copiedWeights == Data("weights".utf8))

        // Existing destination files must never be overwritten, and legacy WAL must not mix with a newer store.
        try Data("new-default".utf8).write(to: targetRoot.appendingPathComponent("default.store"))
        try fm.removeItem(at: targetRoot.appendingPathComponent("default.store-wal"))
        let secondReport = LegacyVoiceInkDataMigrator.migrateIfNeeded(applicationSupportDirectory: appSupport, fileManager: fm)
        let preservedDefault = try Data(contentsOf: targetRoot.appendingPathComponent("default.store"))
        precondition(preservedDefault == Data("new-default".utf8))
        precondition(!fm.fileExists(atPath: targetRoot.appendingPathComponent("default.store-wal").path))
        precondition(secondReport.skippedExistingItems.contains("default.store"))
        precondition(secondReport.skippedExistingItems.contains("CustomSounds"))
        print("PASS legacy VoiceInk non-destructive data migration and no-overwrite guards")
    }
}
