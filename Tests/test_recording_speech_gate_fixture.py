import array
import math
import pathlib
import re
import subprocess
import unittest
import wave


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
FIXTURE_WAV = REPO_ROOT / "Tests" / "Fixtures" / "speech-gate-sample.wav"
RUNNER_SCRIPT = REPO_ROOT / "Tests" / "run-recording-speech-gate-tests.sh"
HARNESS_SWIFT = REPO_ROOT / "Tests" / "RecordingSpeechGateTests.swift"
GATE_SWIFT = REPO_ROOT / "VoiceInk" / "Features" / "Recording" / "Streaming" / "RecordingSpeechGate.swift"


class RecordingSpeechGateFixtureTests(unittest.TestCase):
    def test_bundled_speech_fixture_is_valid_16khz_mono_pcm16(self) -> None:
        self.assertTrue(FIXTURE_WAV.is_file(), f"Missing speech fixture: {FIXTURE_WAV}")
        with wave.open(str(FIXTURE_WAV), "rb") as wav:
            self.assertEqual(wav.getnchannels(), 1)
            self.assertEqual(wav.getsampwidth(), 2)
            self.assertEqual(wav.getframerate(), 16_000)
            self.assertEqual(wav.getcomptype(), "NONE")
            nframes = wav.getnframes()
            self.assertGreaterEqual(nframes, 16_000, "Speech fixture must be at least 1 second long")
            raw = wav.readframes(nframes)

        samples = array.array("h")
        samples.frombytes(raw)
        peak = max(abs(s) for s in samples) / 32_768.0
        rms = math.sqrt(sum((s / 32_768.0) ** 2 for s in samples) / len(samples))
        self.assertGreaterEqual(peak, 0.2, "Speech fixture peak amplitude is too low for 0.1x quiet-speech test")
        self.assertGreaterEqual(rms, 0.02, "Speech fixture RMS is too low to represent audible speech")

    def test_runner_script_uses_fixture_without_headless_say_dependency(self) -> None:
        text = RUNNER_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("Tests/Fixtures/speech-gate-sample.wav", text)
        self.assertIsNone(
            re.search(r"^\s*say\b", text, flags=re.MULTILINE),
            "Runner script must not invoke macOS `say` under headless/Seatbelt test runs",
        )
        res = subprocess.run(["bash", "-n", str(RUNNER_SCRIPT)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_swift_harness_guards_against_zero_frame_wav(self) -> None:
        text = HARNESS_SWIFT.read_text(encoding="utf-8")
        self.assertIn("file.length > 0", text)

    def test_speech_gate_uses_pure_swift_vad_and_keeps_lifecycle_api(self) -> None:
        gate_text = GATE_SWIFT.read_text(encoding="utf-8")
        self.assertNotIn("import whisper", gate_text)
        self.assertRegex(gate_text, r"static\s+func\s+preload\s*\(\s*\)")
        self.assertRegex(gate_text, r"static\s+func\s+shutdown\s*\(\s*\)\s+async")
        harness_text = HARNESS_SWIFT.read_text(encoding="utf-8")
        self.assertIn("await RecordingSpeechGate.shutdown()", harness_text)


if __name__ == "__main__":
    unittest.main()
