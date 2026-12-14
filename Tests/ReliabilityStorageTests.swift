import Foundation

enum DictionaryImportExportService {}

@main
struct ReliabilityStorageTests {
    @MainActor static func main() throws {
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
}
