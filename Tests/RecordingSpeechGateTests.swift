// Standalone integration harness: compile with RecordingSpeechGate.swift.
import AVFoundation
import Foundation

private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []
    func append(_ data: Data) { lock.lock(); frames.append(data); lock.unlock() }
    var bytes: Int { lock.lock(); defer { lock.unlock() }; return frames.reduce(0) { $0 + $1.count } }
}

@main
struct RecordingSpeechGateTests {
    static func pcm(_ samples: [Float]) -> Data {
        let integers = samples.map { Int16(max(-32_768, min(32_767, $0 * 32_767))) }
        return integers.withUnsafeBytes { Data($0) }
    }

    static func run(_ name: String, data: Data, expected: Bool, sends: Bool) async throws -> Int {
        let output = Output()
        let gate = try await RecordingSpeechGate.create(output: output.append)
        // Deliberately use odd chunk lengths to test sample/frame boundaries.
        var offset = 0
        while offset < data.count {
            let end = min(offset + 777, data.count)
            gate.receive(data.subdata(in: offset..<end))
            offset = end
        }
        let detected = try await gate.finish()
        precondition(detected == expected, "\(name): wrong speech verdict")
        precondition((output.bytes > 0) == sends, "\(name): unexpected transmission")
        let bytes = output.bytes
        gate.receive(Data(count: 2_048))
        _ = try await gate.finish()
        precondition(output.bytes == bytes, "\(name): audio sent after finish")
        print("PASS \(name): speech=\(detected), sent=\(bytes) bytes / input=\(data.count) bytes")
        return bytes
    }

    static func main() async throws {
        RecordingSpeechGate.preload()
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[1]))
        precondition(file.processingFormat.sampleRate == 16_000 && file.processingFormat.channelCount == 1)
        // Guard against 0-frame WAV inputs before AVAudioFile.read(into:) throws opaque AVFAudio Code=-50.
        precondition(file.length > 0, "Input speech WAV has no audio frames: \(CommandLine.arguments[1])")
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let speechSamples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        let speech = pcm(speechSamples)
        let silence = Data(count: 32_000 * 3)
        _ = try await run("empty", data: Data(), expected: false, sends: false)
        _ = try await run("silence", data: silence, expected: false, sends: false)
        _ = try await run("short silence", data: Data(count: 100), expected: false, sends: false)
        var click = [Float](repeating: 0, count: 48_000)
        click[16_000] = 0.8
        _ = try await run("click only", data: pcm(click), expected: false, sends: false)
        // Deterministic low-level noise.
        let noise = (0..<48_000).map { Float(($0 * 7919 % 2001) - 1000) / 1_000_000 }
        _ = try await run("quiet noise", data: pcm(noise), expected: false, sends: false)
        let speechBytes = try await run("speech", data: speech, expected: true, sends: true)
        // Verify a preloaded gate following speech carries no RNN state.
        _ = try await run("silence after speech", data: silence, expected: false, sends: false)
        _ = try await run("quiet speech", data: pcm(speechSamples.map { $0 * 0.1 }), expected: true, sends: true)
        let delayedBytes = try await run("speech after 3 seconds silence", data: silence + speech + silence, expected: true, sends: true)
        precondition(delayedBytes < speechBytes + 32_000, "Too much silence transmitted")
        let twiceBytes = try await run("speech, pause, speech", data: speech + silence + speech, expected: true, sends: true)
        precondition(twiceBytes > speechBytes, "Second utterance missing")
        let output = Output()
        let canceled = try await RecordingSpeechGate.create(output: output.append)
        canceled.cancel()
        canceled.receive(speech)
        let canceledHasSpeech = try await canceled.finish()
        precondition(!canceledHasSpeech)
        precondition(output.bytes == 0)
        print("PASS canceled gate sends nothing")
        // Silence auto-stop regression tests
        final class TimeoutBox: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [Bool] = []
            func record(_ hadSpeech: Bool) { lock.lock(); events.append(hadSpeech); lock.unlock() }
            var snapshot: [Bool] { lock.lock(); defer { lock.unlock() }; return events }
        }

        // 1) Continuous silence triggers timeout exactly once with hadSpeech == false.
        let silentEvents = TimeoutBox()
        let silentGate = try await RecordingSpeechGate.create(
            output: { _ in },
            silenceTimeoutDuration: 0.5,
            onSilenceTimeout: { silentEvents.record($0) }
        )
        silentGate.receive(Data(count: 32_000 * 2))
        let silentHasSpeech = try await silentGate.finish()
        try await Task.sleep(for: .milliseconds(50))
        precondition(!silentHasSpeech, "pure silence should not detect speech")
        precondition(silentEvents.snapshot == [false], "continuous silence must fire timeout once with hadSpeech=false, got \(silentEvents.snapshot)")
        print("PASS silence timeout fires once on continuous silence")

        // 2) Speech resets silence counter; short pause does not fire; prolonged trailing silence fires with hadSpeech == true.
        let trailingEvents = TimeoutBox()
        let trailingGate = try await RecordingSpeechGate.create(
            output: { _ in },
            silenceTimeoutDuration: 1.0,
            onSilenceTimeout: { trailingEvents.record($0) }
        )
        let shortPause = Data(count: 32_000 / 2)
        trailingGate.receive(shortPause + speech + shortPause + speech)
        try await Task.sleep(for: .milliseconds(50))
        precondition(trailingEvents.snapshot.isEmpty, "short pauses must not trigger silence timeout")
        trailingGate.receive(Data(count: 32_000 * 2))
        let trailingHasSpeech = try await trailingGate.finish()
        try await Task.sleep(for: .milliseconds(50))
        precondition(trailingHasSpeech, "speech followed by silence must keep hasSpeech=true")
        precondition(trailingEvents.snapshot == [true], "prolonged trailing silence must fire once with hadSpeech=true, got \(trailingEvents.snapshot)")
        print("PASS speech resets silence counter and prolonged trailing silence fires once")

        // 3) Policy tests: normal short dictations are untouched; long or unattended recordings are guarded.
        precondition(
            RecordingGuardPolicy.decidePostStopAction(
                durationSeconds: 12,
                hadSpeech: true,
                autoStopReason: nil,
                confirmThreshold: 180
            ) == .transcribeNormally,
            "short manual recording must transcribe normally"
        )
        precondition(
            RecordingGuardPolicy.decidePostStopAction(
                durationSeconds: 240,
                hadSpeech: true,
                autoStopReason: nil,
                confirmThreshold: 180
            ) == .confirmLongRecording(durationSeconds: 240),
            "long manual recording must prompt for discard or chunked transcription"
        )
        precondition(
            RecordingGuardPolicy.decidePostStopAction(
                durationSeconds: 180,
                hadSpeech: false,
                autoStopReason: .silenceTimeout,
                confirmThreshold: 180
            ) == .discardSilently(notice: RecordingAutoStopReason.silenceTimeout.noticeTitle),
            "silent auto-stop must discard silently"
        )
        precondition(
            RecordingGuardPolicy.decidePostStopAction(
                durationSeconds: 45,
                hadSpeech: true,
                autoStopReason: .systemSleepOrLock,
                confirmThreshold: 180
            ) == .saveCanceledWithoutPaste(notice: "\(RecordingAutoStopReason.systemSleepOrLock.noticeTitle) 履歴から再文字起こしできます。"),
            "unattended sleep/lock auto-stop with speech must not auto-paste"
        )
        precondition(
            RecordingGuardPolicy.decidePostStopAction(
                durationSeconds: 600,
                hadSpeech: true,
                autoStopReason: .maxDurationReached,
                confirmThreshold: 180
            ) == .confirmLongRecording(durationSeconds: 600),
            "max-duration auto-stop with speech must prompt for discard or chunked transcription"
        )
        precondition(
            RecordingGuardPolicy.decidePostStopAction(
                durationSeconds: 400,
                hadSpeech: true,
                autoStopReason: nil,
                confirmThreshold: 0
            ) == .transcribeNormally,
            "disabled confirmation threshold must transcribe normally"
        )
        let tempWav = FileManager.default.temporaryDirectory.appendingPathComponent("guard-policy-\(UUID().uuidString).wav")
        try Data(count: 44 + 32_000 * 10).write(to: tempWav)
        defer { try? FileManager.default.removeItem(at: tempWav) }
        let estimated = RecordingGuardPolicy.estimatedWavDurationSeconds(at: tempWav, fallbackElapsed: 1)
        precondition(abs(estimated - 10.0) < 0.01, "WAV duration estimate should be 10.0s, got \(estimated)")
        precondition(RecordingGuardPolicy.formatDurationJapanese(195) == "3分15秒", "Japanese duration format mismatch")
        print("PASS recording guard policy and WAV duration estimator")

        // Drain background VAD preload before `@main` exits and triggers ggml C++ static destructors.
        await RecordingSpeechGate.shutdown()
    }
}
