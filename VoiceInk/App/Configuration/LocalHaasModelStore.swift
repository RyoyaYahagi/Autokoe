import CryptoKit
import Foundation

struct LocalHaasModelFile: Codable, Equatable, Sendable {
    let path: String
    let url: URL
    let size: Int64
    let sha256: String
}

enum LocalHaasError: LocalizedError {
    case runtimeMissing, modelsMissing, invalidDownload(String), workerFailed, insufficientSpace
    case partialTranscriptionFailed(partialText: String, completedChunks: Int, totalChunks: Int, reason: String)
    var errorDescription: String? {
        switch self {
        case .runtimeMissing: return "HaaSの実行環境がアプリに含まれていません。アプリを再インストールしてください。"
        case .modelsMissing: return "HaaSとHorizonのモデルをダウンロードしてください。"
        case .invalidDownload(let name): return "モデルの検証に失敗しました（\(name)）。再試行してください。"
        case .workerFailed: return "ローカル音声認識に失敗しました。音声ファイルとモデルを確認してください。"
        case .insufficientSpace: return "モデルの導入には約1.4GBの空き容量が必要です。"
        case .partialTranscriptionFailed(_, let completed, let total, _):
            if total > 0 {
                return "文字起こしが途中で失敗しました（\(completed)/\(total)チャンク完了）。途中までの結果を履歴に保存しました。"
            }
            return "文字起こしが途中で失敗しました。途中までの結果を履歴に保存しました。"
        }
    }
}

/// Serializes installation; downloaded bytes are never loaded as executable code.
actor LocalHaasModelStore {
    private static let maxVerificationConcurrency = 3

    let root: URL
    let files: [LocalHaasModelFile]
    private let session: URLSession

    init(root: URL, files: [LocalHaasModelFile], session: URLSession = .shared) {
        self.root = root
        self.files = files
        self.session = session
    }

    static func sha256(_ url: URL) throws -> String {
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        var hash = SHA256()
        while let bytes = try stream.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func validateManifestFile(_ file: LocalHaasModelFile) throws {
        guard !file.path.hasPrefix("/"), !file.path.split(separator: "/").contains(".."),
            file.url.scheme == "https", file.size > 0
        else { throw LocalHaasError.invalidDownload(file.path) }
    }

    private static func verifyFile(_ file: LocalHaasModelFile, root: URL) throws -> Bool {
        let destination = root.appendingPathComponent(file.path)
        guard let size = try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            Int64(size) == file.size
        else { return false }
        return try sha256(destination) == file.sha256
    }

    private func verifiedFileIndices() async throws -> Set<Int> {
        for file in files {
            try Self.validateManifestFile(file)
        }
        let root = self.root
        let files = self.files
        return try await withThrowingTaskGroup(of: (Int, Bool).self) { group in
            var verified = Set<Int>()
            var nextIndex = 0
            // Cap parallel SHA-256 hashing at 3 to saturate SSD reads without starving interactive work.
            let limit = min(Self.maxVerificationConcurrency, files.count)
            while nextIndex < limit {
                let index = nextIndex
                let file = files[index]
                group.addTask {
                    try Task.checkCancellation()
                    return (index, try Self.verifyFile(file, root: root))
                }
                nextIndex += 1
            }
            for try await (index, ok) in group {
                if ok { verified.insert(index) }
                if nextIndex < files.count {
                    let index = nextIndex
                    let file = files[index]
                    group.addTask {
                        try Task.checkCancellation()
                        return (index, try Self.verifyFile(file, root: root))
                    }
                    nextIndex += 1
                }
            }
            return verified
        }
    }

    func isReady() -> Bool {
        guard !files.isEmpty,
            let data = try? Data(contentsOf: root.appendingPathComponent("installed.json")),
            let installed = try? JSONDecoder().decode([LocalHaasModelFile].self, from: data), installed == files
        else { return false }
        return files.allSatisfy { file in
            let size = try? root.appendingPathComponent(file.path).resourceValues(forKeys: [.fileSizeKey]).fileSize
            return Int64(size ?? -1) == file.size
        }
    }

    func verifyInstalled() async throws -> Bool {
        // Never trigger downloads during background preverification; only validate already-installed files.
        guard isReady() else { return false }
        let verified = try await verifiedFileIndices()
        return verified.count == files.count
    }

    func install(progress: @escaping @Sendable (Int, Int) -> Void) async throws {
        guard !files.isEmpty else { throw LocalHaasError.runtimeMissing }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var excluded = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        if !isReady() {
            let values = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
            let filesystem = try fm.attributesOfFileSystem(forPath: root.path)
            // Important-usage capacity can report 0 even when the filesystem has free space.
            let capacity = max(values.volumeAvailableCapacityForImportantUsage ?? 0,
                max(Int64(values.volumeAvailableCapacity ?? 0),
                    (filesystem[.systemFreeSize] as? NSNumber)?.int64Value ?? 0))
            guard capacity >= files.reduce(0, { $0 + $1.size }) * 2 else { throw LocalHaasError.insufficientSpace }
        }
        let verified = try await verifiedFileIndices()
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            progress(index, files.count)
            if verified.contains(index) {
                continue
            }
            let destination = root.appendingPathComponent(file.path)
            // URLSession's temporary file is never published as an installed model until verified.
            let (temporary, response) = try await session.download(from: file.url)
            defer { try? fm.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                Int64(size) == file.size, try Self.sha256(temporary) == file.sha256
            else { throw LocalHaasError.invalidDownload(file.path) }
            try Task.checkCancellation()
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Stage on the destination filesystem, then replace atomically.
            let staged = destination.deletingLastPathComponent().appendingPathComponent(".download-\(UUID())")
            try fm.copyItem(at: temporary, to: staged)
            defer { try? fm.removeItem(at: staged) }
            try Task.checkCancellation()
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: destination)
            }
        }
        try Task.checkCancellation()
        try JSONEncoder().encode(files).write(to: root.appendingPathComponent("installed.json"), options: .atomic)
        progress(files.count, files.count)
    }
}
