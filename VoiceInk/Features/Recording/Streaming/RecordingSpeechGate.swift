import Foundation

/// Per-recording pure-Swift energy + adaptive noise-floor + ZCR VAD.
/// All mutable state stays serialized on a single private queue.
/// Input/output: signed 16-bit little-endian PCM, 16 kHz, mono.
final class RecordingSpeechGate: @unchecked Sendable {
    enum DetectionError: Error { case modelUnavailable, inferenceFailed }

    private static let frameSampleCount = 512
    private static let frameByteCount = frameSampleCount * MemoryLayout<Int16>.size
    private static let frameDurationSeconds = Double(frameSampleCount) / 16_000.0
    private static let pendingCompactionThreshold = frameByteCount * 16

    // Tuned against 16 kHz speech/noise fixtures so quiet speech (0.1x) passes while steady low-level noise and single-sample clicks are rejected.
    private static let minSpeechRMS: Float = 0.003
    private static let minSpeechPeak: Float = 0.008
    private static let minSpeechZCR: Float = 0.005
    private static let maxSpeechZCR: Float = 0.90
    private static let noiseMultiplier: Float = 2.8
    private static let initialNoiseFloor: Float = 0.001
    private static let minNoiseFloor: Float = 0.0005
    private static let noiseFloorDecayAlpha: Float = 0.15
    private static let noiseFloorRiseAlpha: Float = 0.03
    private static let requiredConsecutiveSpeechFrames = 2
    private static let hangoverFrameCount = 10
    private static let preRollFrameCount = 10

    private let queue = DispatchQueue(label: "com.voiceink.speechGate", qos: .userInitiated)
    private let output: (Data) -> Void
    private let silenceTimeoutFrames: Int
    private let onSilenceTimeout: (@Sendable (Bool) -> Void)?
    private var pending = Data()
    private var pendingOffset = 0
    private var sampleBuffer = [Float](repeating: 0, count: RecordingSpeechGate.frameSampleCount)
    private var preRoll: [Data] = []
    private var noiseFloor: Float = RecordingSpeechGate.initialNoiseFloor
    private var consecutiveSpeechFrames = 0
    private var consecutiveSilentFrames = 0
    private var hangoverFrames = 0
    private var hasSpeech = false
    private var didTriggerSilenceTimeout = false
    private var closed = false

    static func preload() {}

    static func shutdown() async {}

    static func create(
        output: @escaping (Data) -> Void,
        silenceTimeoutDuration: TimeInterval? = nil,
        onSilenceTimeout: (@Sendable (Bool) -> Void)? = nil
    ) async throws -> RecordingSpeechGate {
        RecordingSpeechGate(
            output: output,
            silenceTimeoutDuration: silenceTimeoutDuration,
            onSilenceTimeout: onSilenceTimeout
        )
    }

    private init(
        output: @escaping (Data) -> Void,
        silenceTimeoutDuration: TimeInterval?,
        onSilenceTimeout: (@Sendable (Bool) -> Void)?
    ) {
        self.output = output
        if let duration = silenceTimeoutDuration, duration > 0 {
            self.silenceTimeoutFrames = max(1, Int((duration / Self.frameDurationSeconds).rounded(.up)))
        } else {
            self.silenceTimeoutFrames = 0
        }
        self.onSilenceTimeout = onSilenceTimeout
    }

    func receive(_ data: Data) {
        queue.async { [self] in
            guard !closed else { return }
            pending.append(data)
            while pending.count - pendingOffset >= Self.frameByteCount {
                let start = pending.startIndex + pendingOffset
                let end = start + Self.frameByteCount
                let frame = pending.subdata(in: start..<end)
                pendingOffset += Self.frameByteCount
                process(frame)
            }
            compactPendingIfNeeded()
        }
    }

    /// Called after the recorder has drained its audio queue. Does not wait for the network.
    func finish() async throws -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let remaining = pending.count - pendingOffset
                if !closed, remaining > 0 {
                    let start = pending.startIndex + pendingOffset
                    var frame = Data(capacity: Self.frameByteCount)
                    frame.append(pending.subdata(in: start..<pending.endIndex))
                    if remaining < Self.frameByteCount {
                        frame.append(Data(count: Self.frameByteCount - remaining))
                    }
                    process(frame)
                }
                closed = true
                pending.removeAll()
                pendingOffset = 0
                preRoll.removeAll()
                continuation.resume(returning: hasSpeech)
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            closed = true
            pending.removeAll()
            pendingOffset = 0
            preRoll.removeAll()
        }
    }

    private func compactPendingIfNeeded() {
        // Amortize buffer compaction instead of shifting `pending` on every 32 ms frame.
        if pendingOffset == pending.count {
            pending.removeAll(keepingCapacity: true)
            pendingOffset = 0
        } else if pendingOffset >= Self.pendingCompactionThreshold {
            let start = pending.startIndex
            pending.removeSubrange(start..<(start + pendingOffset))
            pendingOffset = 0
        }
    }

    private func process(_ frame: Data) {
        let sampleCount = frame.count / 2
        guard sampleCount >= 2 else { return }
        if sampleBuffer.count != sampleCount {
            sampleBuffer = [Float](repeating: 0, count: sampleCount)
        }

        var sum: Float = 0
        frame.withUnsafeBytes { rawBytes in
            let bytes = rawBytes.bindMemory(to: UInt8.self)
            for index in 0..<sampleCount {
                let byteIndex = index * 2
                let sample = Int16(bitPattern: UInt16(bytes[byteIndex]) | UInt16(bytes[byteIndex + 1]) << 8)
                let normalized = Float(sample) / 32_768
                sampleBuffer[index] = normalized
                sum += normalized
            }
        }

        // Remove per-frame DC offset so microphone bias cannot inflate RMS or suppress zero crossings.
        let mean = sum / Float(sampleCount)
        var sumSquares: Float = 0
        var peak: Float = 0
        var zeroCrossings = 0
        var previous = sampleBuffer[0] - mean
        sumSquares += previous * previous
        peak = abs(previous)

        for index in 1..<sampleCount {
            let centered = sampleBuffer[index] - mean
            sumSquares += centered * centered
            let magnitude = abs(centered)
            if magnitude > peak { peak = magnitude }
            if previous * centered < 0 { zeroCrossings += 1 }
            previous = centered
        }

        let rms = sqrt(sumSquares / Float(sampleCount))
        let zcr = Float(zeroCrossings) / Float(sampleCount - 1)
        let threshold = max(Self.minSpeechRMS, noiseFloor * Self.noiseMultiplier)
        let isSpeech = rms >= threshold
            && peak >= Self.minSpeechPeak
            && zcr >= Self.minSpeechZCR
            && zcr <= Self.maxSpeechZCR

        // Adapt noise floor only during non-speech outside hangover so speech energy does not raise the floor.
        if !isSpeech && hangoverFrames == 0 {
            let alpha = rms < noiseFloor ? Self.noiseFloorDecayAlpha : Self.noiseFloorRiseAlpha
            let updated = (1 - alpha) * noiseFloor + alpha * rms
            noiseFloor = max(Self.minNoiseFloor, updated)
        }

        consecutiveSpeechFrames = isSpeech ? consecutiveSpeechFrames + 1 : 0
        if consecutiveSpeechFrames >= Self.requiredConsecutiveSpeechFrames {
            hasSpeech = true
            hangoverFrames = Self.hangoverFrameCount
        }

        if isSpeech || hangoverFrames > 0 {
            consecutiveSilentFrames = 0
        } else if silenceTimeoutFrames > 0, !didTriggerSilenceTimeout {
            consecutiveSilentFrames += 1
            if consecutiveSilentFrames >= silenceTimeoutFrames {
                didTriggerSilenceTimeout = true
                let detectedSpeech = hasSpeech
                if let onSilenceTimeout {
                    DispatchQueue.global(qos: .userInitiated).async {
                        onSilenceTimeout(detectedSpeech)
                    }
                }
            }
        }

        if hangoverFrames > 0 {
            for buffered in preRoll { output(buffered) }
            preRoll.removeAll(keepingCapacity: true)
            output(frame)
            hangoverFrames -= 1
        } else {
            // Keep 320 ms locally to preserve word beginnings; never send silence alone.
            preRoll.append(frame)
            if preRoll.count > Self.preRollFrameCount { preRoll.removeFirst() }
        }
    }
}
