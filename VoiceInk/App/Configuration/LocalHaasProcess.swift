import Darwin
import Dispatch
import Foundation

/// One ticket per recognition request: cancellation cannot terminate another request.
final class LocalHaasProcess: @unchecked Sendable {
    // No user Python configuration, shell, or network-backed model discovery.
    static let sanitizedEnvironment = [
        "PATH": "/usr/bin:/bin",
        "PYTHONDONTWRITEBYTECODE": "1",
        "HF_HUB_OFFLINE": "1",
        "TOKENIZERS_PARALLELISM": "false",
    ]

    private let lock = NSLock()
    private let process = Process()
    private var cancelled = false
    private var timedOut = false

    func cancel(timeout: Bool = false) {
        lock.lock()
        cancelled = true
        timedOut = timeout
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        lock.unlock()
    }

    func run(executable: URL, arguments: [String], output: URL, timeout: TimeInterval) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    self.lock.lock()
                    if self.cancelled {
                        self.lock.unlock()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    var outputHandle: FileHandle?
                    do {
                        FileManager.default.createFile(atPath: output.path, contents: nil,
                            attributes: [.posixPermissions: 0o600])
                        let handle = try FileHandle(forWritingTo: output)
                        outputHandle = handle
                        self.process.executableURL = executable
                        self.process.arguments = arguments
                        self.process.environment = Self.sanitizedEnvironment
                        self.process.standardInput = FileHandle.nullDevice
                        self.process.standardOutput = handle
                        self.process.standardError = FileHandle.nullDevice
                        let deadline = DispatchWorkItem { self.cancel(timeout: true) }
                        self.process.terminationHandler = { child in
                            self.process.terminationHandler = nil
                            deadline.cancel()
                            try? handle.close()
                            self.lock.lock()
                            let cancelled = self.cancelled
                            let timedOut = self.timedOut
                            self.lock.unlock()
                            if timedOut { continuation.resume(throwing: URLError(.timedOut)) }
                            else if cancelled { continuation.resume(throwing: CancellationError()) }
                            else if child.terminationStatus != 0 { continuation.resume(throwing: LocalHaasError.workerFailed) }
                            else {
                                do {
                                    let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                                    guard size <= 1024 * 1024 else { throw LocalHaasError.workerFailed }
                                    continuation.resume(returning: try Data(contentsOf: output))
                                } catch { continuation.resume(throwing: error) }
                            }
                        }
                        try self.process.run()
                        self.lock.unlock()
                        DispatchQueue.global().asyncAfter(deadline: .now() + max(1, timeout), execute: deadline)
                    } catch {
                        try? outputHandle?.close()
                        self.process.terminationHandler = nil
                        self.lock.unlock()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { self.cancel() }
    }
}

private final class LocalHaasWorkerReply<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func resolve(_ result: Result<Value, Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

private enum LocalHaasWorkerWaiter {
    case standard(CheckedContinuation<Void, Never>)
    case cancellable(id: UUID, continuation: CheckedContinuation<Void, Error>)

    var id: UUID? {
        guard case .cancellable(let id, _) = self else { return nil }
        return id
    }

    func resume() {
        switch self {
        case .standard(let continuation): continuation.resume()
        case .cancellable(_, let continuation): continuation.resume()
        }
    }

    func cancel() {
        guard case .cancellable(_, let continuation) = self else { return }
        continuation.resume(throwing: CancellationError())
    }
}


/// Tracks chunked transcription progress, EMA-smoothed ETA, and partial text for crash/timeout recovery.
struct LocalHaasProgressTracker: Sendable {
    private static let emaAlpha = 0.4

    private var previousProcessedSec: Double = 0
    private var previousElapsedSec: Double = 0
    private var smoothedRTF: Double?
    private(set) var receivedChunkTexts: [String] = []
    private(set) var lastCompletedChunks: Int = 0
    private(set) var lastTotalChunks: Int = 0

    var joinedPartialText: String {
        receivedChunkTexts.joined()
    }

    mutating func recordChunk(
        chunkIndex: Int,
        chunkCount: Int,
        processedSec: Double,
        totalSec: Double,
        elapsedSec: Double,
        chunkText: String
    ) -> TranscriptionProgress {
        if !chunkText.isEmpty {
            receivedChunkTexts.append(chunkText)
        }
        lastCompletedChunks = max(lastCompletedChunks, chunkIndex)
        lastTotalChunks = max(lastTotalChunks, chunkCount)

        let chunkAudio = max(0.001, processedSec - previousProcessedSec)
        let chunkElapsed = max(0.0, elapsedSec - previousElapsedSec)
        let rtf = chunkElapsed / chunkAudio
        if rtf.isFinite && rtf > 0 {
            if let existing = smoothedRTF {
                smoothedRTF = Self.emaAlpha * rtf + (1.0 - Self.emaAlpha) * existing
            } else {
                smoothedRTF = rtf
            }
        }
        previousProcessedSec = processedSec
        previousElapsedSec = elapsedSec

        let remainingAudio = max(0.0, totalSec - processedSec)
        let estimatedRemaining: TimeInterval?
        if chunkIndex >= chunkCount || remainingAudio <= 0.05 {
            estimatedRemaining = 0
        } else if let rtf = smoothedRTF, rtf > 0 {
            estimatedRemaining = remainingAudio * rtf
        } else {
            estimatedRemaining = nil
        }

        return TranscriptionProgress(
            completedChunks: chunkIndex,
            totalChunks: chunkCount,
            processedAudioSeconds: processedSec,
            totalAudioSeconds: totalSec,
            elapsedSeconds: elapsedSec,
            estimatedRemainingSeconds: estimatedRemaining
        )
    }
}

private enum LocalHaasTerminationReason {
    case none, cancelled, timedOut
}

private final class LocalHaasWorkerSession: @unchecked Sendable {
    private static let maxResponseBytes = 1024 * 1024
    private static let ignoreSIGPIPE: Void = { _ = signal(SIGPIPE, SIG_IGN) }()

    let id = UUID()
    private let lock = NSLock()
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let ioQueue = DispatchQueue(label: "com.voiceink.local-haas.worker-io", qos: .userInitiated)
    private var terminated = false
    private var reason: LocalHaasTerminationReason = .none
    private var activeReply: LocalHaasWorkerReply<Data>?
    private var readBuffer = Data()

    init(executable: URL, scriptURL: URL, modelsURL: URL, idleTimeoutSeconds: Int) throws {
        process.executableURL = executable
        process.arguments = [
            "-I", "-B", scriptURL.path,
            "--models", modelsURL.path,
            "--worker",
            "--idle-timeout", "\(idleTimeoutSeconds)",
            "--eager-horizon",
            "--warmup", "1",
        ]
        process.environment = LocalHaasProcess.sanitizedEnvironment
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Prevent SIGPIPE from killing the host app if the worker exits before a write completes.
        _ = Self.ignoreSIGPIPE
        // Close child-owned pipe ends in the parent so child exit immediately surfaces as EOF.
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
    }

    var isAlive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !terminated && process.isRunning
    }

    func terminate(reason: LocalHaasTerminationReason = .none) {
        lock.lock()
        if self.reason == .none { self.reason = reason }
        let effectiveReason = self.reason
        let alreadyTerminated = terminated
        terminated = true
        let running = process.isRunning
        let pid = process.processIdentifier
        let pendingReply = activeReply
        activeReply = nil
        lock.unlock()
        if !alreadyTerminated {
            if running, pid > 0 { kill(pid, SIGKILL) }
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
        }
        pendingReply?.resolve(.failure(Self.error(for: effectiveReason)))
    }

    func gracefulClose() {
        lock.lock()
        let effectiveReason = self.reason
        let alreadyTerminated = terminated
        terminated = true
        let running = process.isRunning
        let pid = process.processIdentifier
        let pendingReply = activeReply
        activeReply = nil
        lock.unlock()
        if !alreadyTerminated {
            // Closing stdin lets the worker exit cleanly via EOF and free native model memory.
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            if running, pid > 0 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                    if self.process.isRunning { kill(pid, SIGKILL) }
                }
            }
        }
        pendingReply?.resolve(.failure(Self.error(for: effectiveReason)))
    }

    func send(
        requestID: String,
        audioURL: URL,
        timeout: TimeInterval,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)? = nil
    ) async throws -> Data {
        struct Request: Encodable {
            let id: String
            let audio: String
        }
        struct ProgressEnvelope: Decodable {
            let type: String?
            let chunk_index: Int?
            let chunk_count: Int?
            let processed_sec: Double?
            let total_sec: Double?
            let elapsed_sec: Double?
            let chunk_text: String?
        }
        var payload = try JSONEncoder().encode(Request(id: requestID, audio: audioURL.path))
        payload.append(0x0A)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let reply = LocalHaasWorkerReply<Data>(continuation)
                lock.lock()
                if terminated {
                    let effectiveReason = self.reason
                    lock.unlock()
                    reply.resolve(.failure(Self.error(for: effectiveReason)))
                    return
                }
                activeReply = reply
                lock.unlock()

                ioQueue.async {
                    defer {
                        self.lock.lock()
                        if self.activeReply === reply {
                            self.activeReply = nil
                        }
                        self.lock.unlock()
                    }
                    let chunkTimeout = max(1, timeout)
                    let overallCap = max(chunkTimeout * 4, 600)
                    var chunkDeadline: DispatchWorkItem?
                    let overallDeadline = DispatchWorkItem { [weak self = self] in
                        self?.terminate(reason: .timedOut)
                    }
                    func scheduleChunkDeadline() {
                        chunkDeadline?.cancel()
                        let item = DispatchWorkItem { [weak self = self] in
                            self?.terminate(reason: .timedOut)
                        }
                        chunkDeadline = item
                        DispatchQueue.global().asyncAfter(deadline: .now() + chunkTimeout, execute: item)
                    }

                    DispatchQueue.global().asyncAfter(deadline: .now() + overallCap, execute: overallDeadline)
                    scheduleChunkDeadline()
                    defer {
                        chunkDeadline?.cancel()
                        overallDeadline.cancel()
                    }

                    var tracker = LocalHaasProgressTracker()
                    let decoder = JSONDecoder()

                    do {
                        try self.stdinPipe.fileHandleForWriting.write(contentsOf: payload)
                        while true {
                            let line = try self.readLine()
                            if let envelope = try? decoder.decode(ProgressEnvelope.self, from: line),
                               envelope.type == "progress",
                               let chunkIndex = envelope.chunk_index,
                               let chunkCount = envelope.chunk_count
                            {
                                // Reset per-chunk idle deadline so long audio never times out while making progress.
                                scheduleChunkDeadline()
                                let progress = tracker.recordChunk(
                                    chunkIndex: chunkIndex,
                                    chunkCount: chunkCount,
                                    processedSec: envelope.processed_sec ?? 0,
                                    totalSec: envelope.total_sec ?? 0,
                                    elapsedSec: envelope.elapsed_sec ?? 0,
                                    chunkText: envelope.chunk_text ?? ""
                                )
                                onProgress?(progress)
                                continue
                            }
                            reply.resolve(.success(line))
                            return
                        }
                    } catch {
                        let mapped = self.mappedError(fallback: error)
                        if mapped is CancellationError {
                            reply.resolve(.failure(mapped))
                            return
                        }
                        let partial = tracker.joinedPartialText
                        if !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            reply.resolve(.failure(LocalHaasError.partialTranscriptionFailed(
                                partialText: partial,
                                completedChunks: tracker.lastCompletedChunks,
                                totalChunks: max(tracker.lastTotalChunks, tracker.lastCompletedChunks),
                                reason: mapped.localizedDescription
                            )))
                            return
                        }
                        reply.resolve(.failure(mapped))
                    }
                }
            }
        } onCancel: {
            self.terminate(reason: .cancelled)
        }
    }

    private func readLine() throws -> Data {
        let fd = stdoutPipe.fileHandleForReading.fileDescriptor
        var scratch = [UInt8](repeating: 0, count: 4096)
        while true {
            if let newlineIndex = readBuffer.firstIndex(of: 0x0A) {
                let line = readBuffer.prefix(upTo: newlineIndex)
                readBuffer.removeSubrange(readBuffer.startIndex...newlineIndex)
                return Data(line)
            }
            guard readBuffer.count <= Self.maxResponseBytes else {
                throw LocalHaasError.workerFailed
            }
            // Use POSIX read(2) directly instead of FileHandle.read(upToCount:),
            // which blocks until the full count or EOF on macOS pipes and stalls warm workers.
            let bytesRead = scratch.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if bytesRead > 0 {
                readBuffer.append(contentsOf: scratch.prefix(bytesRead))
            } else if bytesRead < 0 && errno == EINTR {
                continue
            } else {
                throw LocalHaasError.workerFailed
            }
        }
    }

    private static func error(for reason: LocalHaasTerminationReason) -> Error {
        switch reason {
        case .timedOut: return URLError(.timedOut)
        case .cancelled: return CancellationError()
        case .none: return LocalHaasError.workerFailed
        }
    }

    private func mappedError(fallback: Error) -> Error {
        lock.lock()
        let reason = self.reason
        lock.unlock()
        return Self.error(for: reason)
    }
}

/// Allows synchronous teardown from applicationWillTerminate without awaiting the actor.
private final class LocalHaasActiveSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var session: LocalHaasWorkerSession?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    func set(_ session: LocalHaasWorkerSession?) {
        lock.lock()
        self.session = session
        lock.unlock()
    }

    func installMemoryPressureSourceIfNeeded(_ makeSource: () -> DispatchSourceMemoryPressure) {
        lock.lock()
        if memoryPressureSource != nil {
            lock.unlock()
            return
        }
        let source = makeSource()
        memoryPressureSource = source
        lock.unlock()
        source.resume()
    }

    func terminateImmediately() {
        lock.lock()
        let active = session
        session = nil
        lock.unlock()
        active?.terminate(reason: .cancelled)
    }

    func cancelMonitoringAndTerminate() {
        lock.lock()
        let active = session
        session = nil
        let source = memoryPressureSource
        memoryPressureSource = nil
        lock.unlock()
        source?.cancel()
        active?.terminate(reason: .cancelled)
    }
}

/// Keeps a warm `--worker` Python process across back-to-back dictations, releasing it on idle or memory pressure.
actor LocalHaasWorker {
    static let defaultWarmGracePeriod: Duration = .seconds(300)
    static let defaultWorkerIdleTimeoutSeconds: Int = 305

    private let executable: URL
    private let scriptURL: URL
    private let modelsURL: URL
    private let warmGracePeriod: Duration
    private let workerIdleTimeoutSeconds: Int
    private let activeSessionBox = LocalHaasActiveSessionBox()

    private var session: LocalHaasWorkerSession?
    private var operationIsActive = false
    private var operationWaiters: [LocalHaasWorkerWaiter] = []
    private var idleShutdownTask: Task<Void, Never>?
    private var idleShutdownToken: UUID?
    private var shutdownAfterOperation = false

    init(
        executable: URL,
        scriptURL: URL,
        modelsURL: URL,
        warmGracePeriod: Duration = defaultWarmGracePeriod,
        workerIdleTimeoutSeconds: Int = defaultWorkerIdleTimeoutSeconds
    ) {
        self.executable = executable
        self.scriptURL = scriptURL
        self.modelsURL = modelsURL
        self.warmGracePeriod = warmGracePeriod
        self.workerIdleTimeoutSeconds = workerIdleTimeoutSeconds
    }

    deinit {
        activeSessionBox.cancelMonitoringAndTerminate()
    }

    nonisolated func terminateImmediately() {
        activeSessionBox.terminateImmediately()
        Task { await self.clearStateAfterImmediateTermination() }
    }

    /// Spawns or refreshes the warm worker in the background (e.g. while recording) so cold boot overlaps with speech.
    func prewarm() async {
        guard !operationIsActive else { return }
        await acquireOperation()
        defer { releaseOperation() }

        cancelIdleShutdown()
        shutdownAfterOperation = false
        ensureMemoryPressureMonitoring()

        guard let (activeSession, _) = try? obtainSession() else { return }
        finishRequest(for: activeSession)
    }

    func transcribe(
        audioURL: URL,
        timeout: TimeInterval,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)? = nil
    ) async throws -> Data {
        try await acquireCancellableOperation()
        defer { releaseOperation() }

        try Task.checkCancellation()
        cancelIdleShutdown()
        shutdownAfterOperation = false
        ensureMemoryPressureMonitoring()

        let (activeSession, wasReused) = try obtainSession()
        let requestID = UUID().uuidString
        do {
            let data = try await activeSession.send(
                requestID: requestID,
                audioURL: audioURL,
                timeout: timeout,
                onProgress: onProgress
            )
            try Task.checkCancellation()
            finishRequest(for: activeSession)
            return data
        } catch {
            terminateSession(activeSession)
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            if case LocalHaasError.partialTranscriptionFailed = error {
                // Preserve already-decoded partial chunks immediately instead of discarding them for a full retry.
                throw error
            }
            if let urlError = error as? URLError, urlError.code == .timedOut {
                throw urlError
            }
            // If a reused warm worker died between dictations, transparently restart once on a fresh worker.
            guard wasReused else { throw error }
            let freshSession = try spawnFreshSession()
            do {
                let data = try await freshSession.send(
                    requestID: UUID().uuidString,
                    audioURL: audioURL,
                    timeout: timeout,
                    onProgress: onProgress
                )
                try Task.checkCancellation()
                finishRequest(for: freshSession)
                return data
            } catch {
                terminateSession(freshSession)
                if Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }
                throw error
            }
        }
    }

    func shutdown() async {
        cancelIdleShutdown()
        await acquireOperation()
        defer { releaseOperation() }
        cancelIdleShutdown()
        gracefullyCloseCurrentSession()
    }

    private func finishRequest(for activeSession: LocalHaasWorkerSession) {
        if shutdownAfterOperation {
            shutdownAfterOperation = false
            if session === activeSession {
                gracefullyCloseCurrentSession()
            }
        } else {
            scheduleIdleShutdown(for: activeSession)
        }
    }

    private func obtainSession() throws -> (LocalHaasWorkerSession, Bool) {
        if let existing = session, existing.isAlive {
            return (existing, true)
        }
        if let stale = session {
            terminateSession(stale)
        }
        return (try spawnFreshSession(), false)
    }

    private func spawnFreshSession() throws -> LocalHaasWorkerSession {
        let created = try LocalHaasWorkerSession(
            executable: executable,
            scriptURL: scriptURL,
            modelsURL: modelsURL,
            idleTimeoutSeconds: workerIdleTimeoutSeconds
        )
        session = created
        activeSessionBox.set(created)
        return created
    }

    private func terminateSession(_ target: LocalHaasWorkerSession) {
        if session === target {
            session = nil
            activeSessionBox.set(nil)
            cancelIdleShutdown()
        }
        target.terminate()
    }

    private func gracefullyCloseCurrentSession() {
        guard let active = session else { return }
        session = nil
        activeSessionBox.set(nil)
        active.gracefulClose()
    }

    private func clearStateAfterImmediateTermination() {
        cancelIdleShutdown()
        session = nil
    }

    private func ensureMemoryPressureMonitoring() {
        activeSessionBox.installMemoryPressureSourceIfNeeded {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: DispatchQueue.global(qos: .utility)
            )
            source.setEventHandler { [weak self] in
                guard let self else { return }
                Task { await self.handleMemoryPressure() }
            }
            return source
        }
    }

    private func handleMemoryPressure() {
        cancelIdleShutdown()
        if operationIsActive {
            shutdownAfterOperation = true
        } else {
            gracefullyCloseCurrentSession()
        }
    }

    private func scheduleIdleShutdown(for activeSession: LocalHaasWorkerSession) {
        guard session === activeSession else { return }
        cancelIdleShutdown()
        let token = UUID()
        idleShutdownToken = token
        let gracePeriod = warmGracePeriod

        idleShutdownTask = Task { [weak self] in
            do {
                try await Task.sleep(for: gracePeriod)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.idleShutdownTimerFired(token: token, expectedSession: activeSession)
        }
    }

    private func idleShutdownTimerFired(token: UUID, expectedSession: LocalHaasWorkerSession) async {
        guard idleShutdownToken == token else { return }
        await acquireOperation()
        defer { releaseOperation() }

        guard idleShutdownToken == token, session === expectedSession else { return }
        idleShutdownTask = nil
        idleShutdownToken = nil
        gracefullyCloseCurrentSession()
    }

    private func cancelIdleShutdown() {
        guard idleShutdownTask != nil || idleShutdownToken != nil else { return }
        idleShutdownTask?.cancel()
        idleShutdownTask = nil
        idleShutdownToken = nil
    }

    private func acquireOperation() async {
        guard operationIsActive else {
            operationIsActive = true
            return
        }
        await withCheckedContinuation { continuation in
            operationWaiters.append(.standard(continuation))
        }
    }

    private func acquireCancellableOperation() async throws {
        try Task.checkCancellation()
        guard operationIsActive else {
            operationIsActive = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                operationWaiters.append(.cancellable(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelOperationWaiter(id: waiterID) }
        }
    }

    private func cancelOperationWaiter(id: UUID) {
        guard let index = operationWaiters.firstIndex(where: { $0.id == id }) else { return }
        operationWaiters.remove(at: index).cancel()
    }

    private func releaseOperation() {
        guard !operationWaiters.isEmpty else {
            operationIsActive = false
            return
        }
        operationWaiters.removeFirst().resume()
    }
}
