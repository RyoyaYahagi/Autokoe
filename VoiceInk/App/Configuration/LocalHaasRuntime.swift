import Combine
import Foundation

@MainActor
final class LocalHaasRuntime: ObservableObject {
    static let shared = LocalHaasRuntime()
    @Published private(set) var isReady = false
    @Published private(set) var isDownloading = false
    @Published private(set) var completedFiles = 0
    @Published private(set) var totalFiles = 6
    @Published private(set) var errorMessage: String?
    let runtimeURL: URL
    let modelsURL: URL
    private let store: LocalHaasModelStore
    private let worker: LocalHaasWorker
    private var verifiedThisLaunch = false
    private var installTask: Task<Void, Error>?
    private var preverifyTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?

    init(
        runtimeURL: URL? = nil,
        modelsURL: URL? = nil,
        session: URLSession = .shared,
        warmGracePeriod: Duration = LocalHaasWorker.defaultWarmGracePeriod
    ) {
        self.runtimeURL = runtimeURL ?? Bundle.main.resourceURL!.appendingPathComponent("LocalHaas")
        self.modelsURL = modelsURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "VoiceInk")
            .appendingPathComponent("LocalHaas/Models-v1")
        let manifest = try? Data(contentsOf: self.runtimeURL.appendingPathComponent("models.json"))
        let files = manifest.flatMap { try? JSONDecoder().decode([LocalHaasModelFile].self, from: $0) } ?? []
        self.store = LocalHaasModelStore(root: self.modelsURL, files: files, session: session)
        self.worker = LocalHaasWorker(
            executable: self.runtimeURL.appendingPathComponent("python/bin/python3.13"),
            scriptURL: self.runtimeURL.appendingPathComponent("transcribe.py"),
            modelsURL: self.modelsURL,
            warmGracePeriod: warmGracePeriod
        )
        totalFiles = files.count
    }

    var hasBundledRuntime: Bool {
        FileManager.default.isExecutableFile(atPath: runtimeURL.appendingPathComponent("python/bin/python3.13").path)
            && FileManager.default.fileExists(atPath: runtimeURL.appendingPathComponent("libspeech.4.dylib").path)
    }

    func refreshStatus() async {
        let installed = await store.isReady()
        if !isDownloading { isReady = hasBundledRuntime && installed }
    }

    /// Pre-hashes installed models in the background after launch so the first dictation skips SHA-256 latency.
    func preverifyIfSelected(defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: "CurrentTranscriptionModel") == LocalHaasSettings.selectionKey,
            hasBundledRuntime, !verifiedThisLaunch, preverifyTask == nil, installTask == nil
        else { return }
        let store = self.store
        preverifyTask = Task.detached(priority: .utility) { [weak self] in
            let verified = (try? await store.verifyInstalled()) ?? false
            await MainActor.run {
                guard let self else { return }
                self.preverifyTask = nil
                if verified {
                    self.isReady = true
                    self.verifiedThisLaunch = true
                }
            }
        }
    }

    func prepare() async throws {
        // Reuse an in-flight background preverification instead of hashing the same files twice.
        if let preverifyTask { await preverifyTask.value }
        if let installTask { try await installTask.value; return }
        guard hasBundledRuntime else {
            errorMessage = LocalHaasError.runtimeMissing.localizedDescription
            throw LocalHaasError.runtimeMissing
        }
        if isReady && verifiedThisLaunch { return }
        isDownloading = true
        errorMessage = nil
        let store = self.store
        let task = Task { [weak self] in
            try await store.install { [weak self] completed, total in
                Task { @MainActor in
                    self?.completedFiles = completed
                    self?.totalFiles = total
                }
            }
        }
        installTask = task
        defer { installTask = nil; isDownloading = false }
        do {
            try await task.value
            isReady = true
            verifiedThisLaunch = true
        } catch {
            let wasCancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            errorMessage = wasCancelled ? "ダウンロードを中止しました。再試行できます。" : error.localizedDescription
            throw error
        }
    }

    /// Spawns or refreshes the warm worker in the background when verified models are already present.
    /// Never initiates downloads or mutates UI error state.
    func prewarmIfReady() {
        guard hasBundledRuntime, !isDownloading, installTask == nil else { return }
        if isReady && verifiedThisLaunch {
            let worker = self.worker
            prewarmTask?.cancel()
            prewarmTask = Task {
                await worker.prewarm()
            }
            return
        }
        guard let pendingPreverify = preverifyTask else { return }
        prewarmTask?.cancel()
        prewarmTask = Task { @MainActor [weak self] in
            await pendingPreverify.value
            guard let self, !Task.isCancelled,
                  self.hasBundledRuntime, !self.isDownloading,
                  self.isReady, self.verifiedThisLaunch
            else { return }
            await self.worker.prewarm()
        }
    }

    func cancelDownload() { installTask?.cancel() }

    func stopAll() {
        cancelDownload()
        preverifyTask?.cancel()
        preverifyTask = nil
        prewarmTask?.cancel()
        prewarmTask = nil
        worker.terminateImmediately()
    }

    func shutdown() async {
        await worker.shutdown()
    }

    func transcribe(
        audioURL: URL,
        timeout: TimeInterval,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)? = nil
    ) async throws -> String {
        try await prepare()
        try Task.checkCancellation()
        let data = try await worker.transcribe(audioURL: audioURL, timeout: timeout, onProgress: onProgress)
        struct Result: Decodable {
            let text: String?
            let punctuation: String?
            let error: String?
            let partial_text: String?
            let completed_chunks: Int?
            let chunk_count: Int?
        }
        let result = try JSONDecoder().decode(Result.self, from: data)
        if let errorName = result.error {
            if let partial = result.partial_text,
               !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                throw LocalHaasError.partialTranscriptionFailed(
                    partialText: partial,
                    completedChunks: result.completed_chunks ?? 0,
                    totalChunks: result.chunk_count ?? 0,
                    reason: errorName
                )
            }
            throw LocalHaasError.workerFailed
        }
        guard let text = result.text,
            let punctuation = result.punctuation,
            ["applied", "unchanged"].contains(punctuation)
        else { throw LocalHaasError.workerFailed }
        return text
    }
}
