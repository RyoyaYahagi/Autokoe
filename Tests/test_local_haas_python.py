from pathlib import Path
import struct
import sys
import tempfile
import unittest
import wave

RUNTIME_DIR = Path(__file__).resolve().parent.parent / "runtime" / "local-haas"
if str(RUNTIME_DIR) not in sys.path:
    sys.path.insert(0, str(RUNTIME_DIR))

import transcribe


def _build_wav_bytes(
    *,
    audio_format: int = 1,
    channels: int = 1,
    sample_rate: int = 16000,
    bits_per_sample: int = 16,
    data: bytes = b"",
) -> bytes:
    block_align = channels * (bits_per_sample // 8)
    byte_rate = sample_rate * block_align
    fmt_body = struct.pack(
        "<HHIIHH",
        audio_format,
        channels,
        sample_rate,
        byte_rate,
        block_align,
        bits_per_sample,
    )
    riff_body = (
        b"WAVE"
        + b"fmt "
        + struct.pack("<I", len(fmt_body))
        + fmt_body
        + b"data"
        + struct.pack("<I", len(data))
        + data
    )
    return b"RIFF" + struct.pack("<I", len(riff_body)) + riff_body


class ReadWaveTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmpdir = tempfile.TemporaryDirectory(prefix="voiceink-py-test-")
        self.tmpdir = Path(self._tmpdir.name)

    def tearDown(self) -> None:
        self._tmpdir.cleanup()

    def _write_file(self, name: str, payload: bytes) -> Path:
        path = self.tmpdir / name
        path.write_bytes(payload)
        return path

    def test_valid_16khz_mono_pcm16(self) -> None:
        path = self.tmpdir / "mono16k.wav"
        raw_samples = [0, 16384, -16384, 32767]
        with wave.open(str(path), "wb") as wav:
            wav.setnchannels(1)
            wav.setsampwidth(2)
            wav.setframerate(16000)
            wav.writeframes(struct.pack("<4h", *raw_samples))

        samples, rate = transcribe.read_wave(path)

        self.assertEqual(rate, 16000)
        self.assertEqual(samples.size, 4)
        self.assertAlmostEqual(float(samples[0]), 0.0, places=6)
        self.assertAlmostEqual(float(samples[1]), 0.5, places=6)
        self.assertAlmostEqual(float(samples[2]), -0.5, places=6)
        self.assertAlmostEqual(float(samples[3]), 32767 / 32768.0, places=5)

    def test_stereo_downmixes_to_mono_float32(self) -> None:
        # Left=+0.5, Right=-0.5 should average to 0.0; Left=+0.5, Right=+0.5 -> +0.5.
        payload = _build_wav_bytes(
            channels=2,
            sample_rate=16000,
            bits_per_sample=16,
            data=struct.pack("<4h", 16384, -16384, 16384, 16384),
        )
        path = self._write_file("stereo.wav", payload)

        samples, rate = transcribe.read_wave(path)

        self.assertEqual(rate, 16000)
        self.assertEqual(samples.size, 2)
        self.assertAlmostEqual(float(samples[0]), 0.0, places=6)
        self.assertAlmostEqual(float(samples[1]), 0.5, places=6)

    def test_zero_sample_rate_raises_value_error(self) -> None:
        payload = _build_wav_bytes(
            channels=1,
            sample_rate=0,
            bits_per_sample=16,
            data=struct.pack("<2h", 0, 1000),
        )
        path = self._write_file("bad_rate.wav", payload)

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)

    def test_zero_channels_raises_value_error(self) -> None:
        payload = _build_wav_bytes(
            channels=0,
            sample_rate=16000,
            bits_per_sample=16,
            data=struct.pack("<2h", 0, 1000),
        )
        path = self._write_file("bad_channels.wav", payload)

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)

    def test_unsupported_bit_depth_raises_value_error(self) -> None:
        payload = _build_wav_bytes(
            channels=1,
            sample_rate=16000,
            bits_per_sample=8,
            data=b"\x80\x80\x80\x80",
        )
        path = self._write_file("pcm8.wav", payload)

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)

    def test_empty_file_raises_value_error(self) -> None:
        path = self._write_file("empty.wav", b"")

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)

    def test_empty_data_chunk_raises_value_error(self) -> None:
        payload = _build_wav_bytes(channels=1, sample_rate=16000, bits_per_sample=16, data=b"")
        path = self._write_file("no_samples.wav", payload)

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)

    def test_truncated_fmt_chunk_raises_value_error(self) -> None:
        # Malformed fmt chunks shorter than 16 bytes should report ValueError rather than struct.error.
        riff_body = (
            b"WAVE"
            + b"fmt "
            + struct.pack("<I", 4)
            + b"\x01\x00\x01\x00"
            + b"data"
            + struct.pack("<I", 4)
            + b"\x00\x00\x00\x00"
        )
        payload = b"RIFF" + struct.pack("<I", len(riff_body)) + riff_body
        path = self._write_file("truncated_fmt.wav", payload)

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)


if __name__ == "__main__":
    unittest.main()
