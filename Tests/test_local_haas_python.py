from pathlib import Path
import struct
import sys
import tempfile
import threading
import unittest
import wave

RUNTIME_DIR = Path(__file__).resolve().parent.parent / "runtime" / "local-haas"
if str(RUNTIME_DIR) not in sys.path:
    sys.path.insert(0, str(RUNTIME_DIR))

import horizon_punctuation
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


class HorizonPunctuationTests(unittest.TestCase):
    def test_prepare_strips_marks_but_preserves_numeric_separators(self) -> None:
        text = "価格は1,200円で、3.14時に10:30開始。"
        cleaned, positions = horizon_punctuation.prepare(text)

        self.assertEqual(cleaned, "価格は1,200円で3.14時に10:30開始")
        self.assertEqual(len(cleaned), len(positions))
        self.assertEqual("".join(text[i] for i in positions), cleaned)

    def test_prepare_empty_and_marks_only(self) -> None:
        self.assertEqual(horizon_punctuation.prepare(""), ("", []))
        self.assertEqual(horizon_punctuation.prepare("。、！？"), ("", []))

    def test_insert_predictions_japanese_sentence(self) -> None:
        text = "明日の会議は午前十時に始まります"
        cleaned, positions = horizon_punctuation.prepare(text)
        labels = {6: ",", len(cleaned): "."}

        result = horizon_punctuation.insert_predictions(text, cleaned, positions, labels)

        self.assertEqual(result, "明日の会議は、午前十時に始まります。")

    def test_insert_predictions_does_not_duplicate_existing_marks(self) -> None:
        text = "明日の会議は、午前十時に始まります。"
        cleaned, positions = horizon_punctuation.prepare(text)
        labels = {6: ",", len(cleaned): "."}

        result = horizon_punctuation.insert_predictions(text, cleaned, positions, labels)

        self.assertEqual(result, text)

    def test_insert_predictions_skips_mid_latin_word_and_zero_label(self) -> None:
        text = "hello world"
        cleaned, positions = horizon_punctuation.prepare(text)
        # Position 2 is inside "hello" (next char 'l' is not whitespace and 'e' is not CJK).
        labels = {2: ",", 5: ",", len(cleaned): "0"}

        result = horizon_punctuation.insert_predictions(text, cleaned, positions, labels)

        self.assertEqual(result, "hello、 world")

    def test_insert_predictions_empty_labels_or_empty_text(self) -> None:
        self.assertEqual(horizon_punctuation.insert_predictions("", "", [], {}), "")
        text = "テスト"
        cleaned, positions = horizon_punctuation.prepare(text)
        self.assertEqual(horizon_punctuation.insert_predictions(text, cleaned, positions, {}), text)

    def test_insert_predictions_rejects_out_of_bounds_or_unknown_label(self) -> None:
        text = "テスト"
        cleaned, positions = horizon_punctuation.prepare(text)

        with self.assertRaises(ValueError):
            horizon_punctuation.insert_predictions(text, cleaned, positions, {0: "."})
        with self.assertRaises(ValueError):
            horizon_punctuation.insert_predictions(text, cleaned, positions, {len(cleaned) + 1: "."})
        with self.assertRaises(ValueError):
            horizon_punctuation.insert_predictions(text, cleaned, positions, {1: "!"})

    def test_punctuator_call_handles_empty_whitespace_and_length_cap_without_model(self) -> None:
        # Bypass ONNX/tokenizer initialization to verify pure Python guardrails offline.
        punctuator = horizon_punctuation.Punctuator.__new__(horizon_punctuation.Punctuator)
        punctuator.lock = threading.Lock()
        called = []

        def fake_labels(cleaned: str) -> dict[int, str]:
            called.append(cleaned)
            return {len(cleaned): "."}

        punctuator._labels = fake_labels

        self.assertEqual(punctuator(""), "")
        self.assertEqual(punctuator("   "), "   ")
        self.assertEqual(punctuator("。、"), "。、")
        over_limit = "あ" * 16001
        self.assertEqual(punctuator(over_limit), over_limit)
        self.assertEqual(called, [])

        self.assertEqual(punctuator("音声入力テスト"), "音声入力テスト。")
        self.assertEqual(called, ["音声入力テスト"])

    def test_insert_predictions_blocks_mid_katakana_period(self) -> None:
        text = "ホライゾンを使う"
        cleaned, positions = horizon_punctuation.prepare(text)
        # Position 3 is inside the katakana word "ホライ|ゾン".
        result = horizon_punctuation.insert_predictions(
            text, cleaned, positions, {3: ".", len(cleaned): "."}
        )
        self.assertEqual(result, "ホライゾンを使う。")

    def test_insert_predictions_blocks_period_before_small_kana_and_prolonged_mark(self) -> None:
        for text, bad_pos in [
            ("やってみよう", 1),
            ("コードを書く", 1),
            ("きょうは晴れ", 1),
        ]:
            cleaned, positions = horizon_punctuation.prepare(text)
            result = horizon_punctuation.insert_predictions(
                text, cleaned, positions, {bad_pos: ".", len(cleaned): "."}
            )
            self.assertEqual(result, text + "。")

    def test_insert_predictions_blocks_period_after_sokuon_or_non_terminal_particle(self) -> None:
        for text, bad_pos in [
            ("明日を確認する", 3),
            ("学校へ行く", 3),
            ("やってみよう", 2),
            ("「テスト」", 1),
        ]:
            cleaned, positions = horizon_punctuation.prepare(text)
            result = horizon_punctuation.insert_predictions(
                text, cleaned, positions, {bad_pos: ".", len(cleaned): "."}
            )
            self.assertEqual(result, text + "。")

    def test_insert_predictions_allows_period_at_sentence_end_and_before_closing_quote(self) -> None:
        text = "テスト"
        cleaned, positions = horizon_punctuation.prepare(text)
        self.assertEqual(
            horizon_punctuation.insert_predictions(text, cleaned, positions, {len(cleaned): "."}),
            "テスト。",
        )

        quoted = "「テスト」"
        q_cleaned, q_positions = horizon_punctuation.prepare(quoted)
        self.assertEqual(
            horizon_punctuation.insert_predictions(quoted, q_cleaned, q_positions, {4: "."}),
            "「テスト。」",
        )

    def test_prepare_collapses_newlines_and_repeated_whitespace_preserving_positions(self) -> None:
        text = "今日は\n\n  晴れ   です"
        cleaned, positions = horizon_punctuation.prepare(text)
        self.assertEqual(cleaned, "今日は 晴れ です")
        self.assertEqual(len(cleaned), len(positions))
        result = horizon_punctuation.insert_predictions(
            text, cleaned, positions, {len(cleaned): "."}
        )
        self.assertEqual(result, "今日は\n\n  晴れ   です。")

    def test_labels_gates_low_confidence_mid_sentence_period(self) -> None:
        import numpy as np

        class FakeEncoded:
            def __init__(self, n: int) -> None:
                self.ids = list(range(10, 10 + n))
                self.offsets = [(i, i + 1) for i in range(n)]

        class FakeTokenizer:
            def encode(self, text: str, add_special_tokens: bool = False) -> FakeEncoded:
                return FakeEncoded(len(text))

        class FakeSession:
            def run(self, _out, feed):
                # 4 content tokens + <bos>/<eos>:
                # tok 0: low-confidence '.' with strong ',' -> should demote to ','
                # tok 1: low-confidence '.' with weak ','  -> should suppress to '0'
                # tok 2: high-confidence '.'               -> should remain '.'
                # tok 3 (final token): low-confidence '.'  -> sentence-end allowed as '.'
                logits = np.array(
                    [[
                        [0.0, 0.0, 0.0],
                        [0.8, 1.0, 0.7],
                        [0.9, 1.0, -2.0],
                        [0.0, 5.0, 0.0],
                        [0.8, 1.0, 0.7],
                        [0.0, 0.0, 0.0],
                    ]],
                    dtype=np.float32,
                )
                return [logits]

        punctuator = horizon_punctuation.Punctuator.__new__(horizon_punctuation.Punctuator)
        punctuator.np = np
        punctuator.tokenizer = FakeTokenizer()
        punctuator.session = FakeSession()
        punctuator._input_names = ("input_ids", "attention_mask")
        punctuator.id2label = {"0": "0", "1": ".", "2": ","}
        punctuator.bos = 2
        punctuator.eos = 1

        labels = punctuator._labels("abcd")
        self.assertEqual(labels[1], ",")
        self.assertEqual(labels[2], "0")
        self.assertEqual(labels[3], ".")
        self.assertEqual(labels[4], ".")

    def test_labels_long_text_chunking_uses_left_context_overlap(self) -> None:
        import numpy as np

        total = 450

        class FakeEncoded:
            def __init__(self, n: int) -> None:
                self.ids = list(range(10, 10 + n))
                self.offsets = [(i, i + 1) for i in range(n)]

        class FakeTokenizer:
            def encode(self, text: str, add_special_tokens: bool = False) -> FakeEncoded:
                return FakeEncoded(len(text))

        class FakeSession:
            def __init__(self) -> None:
                self.windows: list[int] = []

            def run(self, _out, feed):
                ids = feed["input_ids"][0]
                content_len = len(ids) - 2
                self.windows.append(int(ids[1]) - 10)
                logits = np.zeros((1, len(ids), 3), dtype=np.float32)
                logits[:, :, 0] = 5.0
                # Simulate unstable model predicting '.' near the start of any chunk (idx < 50).
                for idx in range(min(50, content_len)):
                    logits[0, idx + 1, 0] = 0.0
                    logits[0, idx + 1, 1] = 5.0
                return [logits]

        punctuator = horizon_punctuation.Punctuator.__new__(horizon_punctuation.Punctuator)
        punctuator.np = np
        punctuator.tokenizer = FakeTokenizer()
        punctuator.session = FakeSession()
        punctuator._input_names = ("input_ids", "attention_mask")
        punctuator.id2label = {"0": "0", "1": ".", "2": ","}
        punctuator.bos = 2
        punctuator.eos = 1

        labels = punctuator._labels("あ" * total)
        # Second window must start with left overlap (300, not 350), so tokens 350..399 are not at chunk start.
        self.assertEqual(punctuator.session.windows[0], 0)
        self.assertLessEqual(punctuator.session.windows[1], 300)
        for pos in range(351, 401):
            self.assertEqual(labels[pos], "0")

    def test_prepare_preserves_structured_spans_urls_versions_and_filenames(self) -> None:
        text = "詳細は https://example.com/v1.2.3 と README.md を確認。"
        cleaned, positions = horizon_punctuation.prepare(text)

        self.assertEqual(cleaned, "詳細は https://example.com/v1.2.3 と README.md を確認")
        self.assertEqual(len(cleaned), len(positions))
        self.assertEqual("".join(text[i] for i in positions), cleaned)

    def test_insert_predictions_blocks_period_before_auxiliary_verbs_after_te_de(self) -> None:
        cases = [
            ("確認してください", 4),
            ("やっています", 3),
            ("読んでおきます", 3),
        ]
        for text, bad_pos in cases:
            with self.subTest(text=text):
                cleaned, positions = horizon_punctuation.prepare(text)
                result = horizon_punctuation.insert_predictions(
                    text, cleaned, positions, {bad_pos: ".", len(cleaned): "."}
                )
                self.assertEqual(result, text + "。")

    def test_insert_predictions_blocks_period_before_conjunctive_and_functional_words(self) -> None:
        cases = [
            ("確認したので送ります", 4),
            ("さっきの件なんですけど確認できますか", 9),
            ("明日行くと思います", 4),
            ("行ったことがあります", 3),
            ("確認するというか修正する", 4),
        ]
        for text, bad_pos in cases:
            with self.subTest(text=text):
                cleaned, positions = horizon_punctuation.prepare(text)
                result = horizon_punctuation.insert_predictions(
                    text, cleaned, positions, {bad_pos: ".", len(cleaned): "."}
                )
                self.assertEqual(result, text + "。")

    def test_insert_predictions_blocks_period_before_sentence_final_particles_without_breaking_next_sentence(
        self,
    ) -> None:
        # Sentence-final particle attached to the clause must not be split by a period.
        for text, bad_pos in [
            ("もう大丈夫ですよ", 7),
            ("そうですか", 4),
        ]:
            with self.subTest(text=text):
                cleaned, positions = horizon_punctuation.prepare(text)
                result = horizon_punctuation.insert_predictions(
                    text, cleaned, positions, {bad_pos: ".", len(cleaned): "."}
                )
                self.assertEqual(result, text + "。")
                self.assertNotIn("？", result)

        # Legitimate sentence boundaries before next sentences starting with よ/か/と must stay intact.
        for text, split_pos, expected in [
            ("終了しましたよく寝ました", 6, "終了しました。よく寝ました。"),
            ("完了ですかなり早いです", 4, "完了です。かなり早いです。"),
            ("到着しました東京は晴れです", 6, "到着しました。東京は晴れです。"),
        ]:
            with self.subTest(text=text):
                cleaned, positions = horizon_punctuation.prepare(text)
                result = horizon_punctuation.insert_predictions(
                    text, cleaned, positions, {split_pos: ".", len(cleaned): "."}
                )
                self.assertEqual(result, expected)

    def test_insert_predictions_blocks_period_after_closing_bracket_before_particle_and_prevents_double_period(
        self,
    ) -> None:
        for text, bad_pos, expected in [
            ("「設定」と言った", 4, "「設定」と言った。"),
            ("（仮）の仕様", 3, "（仮）の仕様。"),
        ]:
            with self.subTest(text=text):
                cleaned, positions = horizon_punctuation.prepare(text)
                result = horizon_punctuation.insert_predictions(
                    text, cleaned, positions, {bad_pos: ".", len(cleaned): "."}
                )
                self.assertEqual(result, expected)

        # Existing terminal period inside quotes must not produce a double period after the closing quote.
        quoted = "「テスト。」"
        q_cleaned, q_positions = horizon_punctuation.prepare(quoted)
        self.assertEqual(
            horizon_punctuation.insert_predictions(quoted, q_cleaned, q_positions, {len(q_cleaned): "."}),
            quoted,
        )

        # Existing mark separated by whitespace must not be duplicated.
        spaced = "今日は晴れ 。"
        s_cleaned, s_positions = horizon_punctuation.prepare(spaced)
        self.assertEqual(
            horizon_punctuation.insert_predictions(spaced, s_cleaned, s_positions, {len(s_cleaned): "."}),
            spaced,
        )

    def test_insert_predictions_blocks_period_on_ascii_space_and_bullet_boundaries(self) -> None:
        cases = [
            ("バージョン 3.14 を確認する", 10),
            ("MacBook Pro を使う", 7),
            ("1 まず確認します", 1),
        ]
        for text, bad_pos in cases:
            with self.subTest(text=text):
                cleaned, positions = horizon_punctuation.prepare(text)
                result = horizon_punctuation.insert_predictions(
                    text, cleaned, positions, {bad_pos: ".", len(cleaned): "."}
                )
                self.assertEqual(result, text + "。")

    def test_insert_predictions_blocks_period_at_incomplete_terminal_or_standalone_url(self) -> None:
        for text in ("明日の会議を", "学校へ", "https://example.com"):
            with self.subTest(text=text):
                cleaned, positions = horizon_punctuation.prepare(text)
                result = horizon_punctuation.insert_predictions(
                    text, cleaned, positions, {len(cleaned): "."}
                )
                self.assertEqual(result, text)

        # Nominal endings, ASCII endings, and short multi-sentence utterances remain allowed.
        for text, labels, expected in [
            ("明日の買い物リスト", {9: "."}, "明日の買い物リスト。"),
            ("APIはOK", {6: "."}, "APIはOK。"),
            ("はいわかりましたすぐ対応します", {2: ".", 8: ".", 15: "."}, "はい。わかりました。すぐ対応します。"),
        ]:
            with self.subTest(text=text):
                cleaned, positions = horizon_punctuation.prepare(text)
                result = horizon_punctuation.insert_predictions(text, cleaned, positions, labels)
                self.assertEqual(result, expected)

    def test_labels_demotes_period_to_comma_before_conjunctive_particle_when_comma_prob_supports_it(
        self,
    ) -> None:
        import numpy as np

        text = "確認したので送ります"

        class FakeEncoded:
            def __init__(self, n: int) -> None:
                self.ids = list(range(10, 10 + n))
                self.offsets = [(i, i + 1) for i in range(n)]

        class FakeTokenizer:
            def encode(self, value: str, add_special_tokens: bool = False) -> FakeEncoded:
                return FakeEncoded(len(value))

        class FakeSession:
            def run(self, _out, feed):
                n = len(feed["input_ids"][0]) - 2
                logits = np.zeros((1, n + 2, 3), dtype=np.float32)
                logits[:, :, 0] = 5.0
                # Index 3 ('た' right before 'ので'): high '.' prob + meaningful ',' prob -> demote to ','.
                logits[0, 4, 0] = -2.0
                logits[0, 4, 1] = 2.0
                logits[0, 4, 2] = 1.2
                # Final token: '.'
                logits[0, n, 0] = -2.0
                logits[0, n, 1] = 5.0
                return [logits]

        punctuator = horizon_punctuation.Punctuator.__new__(horizon_punctuation.Punctuator)
        punctuator.np = np
        punctuator.tokenizer = FakeTokenizer()
        punctuator.session = FakeSession()
        punctuator._input_names = ("input_ids", "attention_mask")
        punctuator.id2label = {"0": "0", "1": ".", "2": ","}
        punctuator.bos = 2
        punctuator.eos = 1

        labels = punctuator._labels(text)
        self.assertEqual(labels[4], ",")
        self.assertEqual(labels[len(text)], ".")

    def test_no_heuristic_question_mark_insertion_on_interrogative_utterances(self) -> None:
        interrogative_cases = (
            "明日の会議は何時ですか",
            "これで大丈夫でしょうか",
            "もう確認は終わりましたか",
            "本当にこれで合ってる",
            "それっていつだっけ",
            "今日は雨が降るかな",
        )
        for text in interrogative_cases:
            with self.subTest(text=text):
                cleaned, positions = horizon_punctuation.prepare(text)
                out_period = horizon_punctuation.insert_predictions(
                    text, cleaned, positions, {len(cleaned): "."}
                )
                self.assertEqual(out_period, text + "。")
                self.assertNotIn("？", out_period)
                self.assertNotIn("?", out_period)

                out_zero = horizon_punctuation.insert_predictions(
                    text, cleaned, positions, {len(cleaned): "0"}
                )
                self.assertEqual(out_zero, text)
                self.assertNotIn("？", out_zero)
                self.assertNotIn("?", out_zero)

    def test_decode_label_never_promotes_period_or_zero_to_question_mark(self) -> None:
        import numpy as np

        punctuator = horizon_punctuation.Punctuator.__new__(horizon_punctuation.Punctuator)
        punctuator.id2label = {"0": "0", "1": ".", "2": ",", "3": "?"}
        candidates = (
            np.array([0.20, 0.45, 0.05, 0.30], dtype=np.float32),
            np.array([0.40, 0.35, 0.05, 0.20], dtype=np.float32),
            np.array([0.10, 0.55, 0.10, 0.25], dtype=np.float32),
        )
        for is_final in (False, True):
            for probs in candidates:
                label = punctuator._decode_label(
                    probs, is_final_token=is_final, comma_idx=2, zero_idx=0
                )
                self.assertNotEqual(label, "?")
                self.assertIn(label, {"0", ".", ","})

    def test_join_chunks_inserts_space_only_between_ascii_alnum_boundaries(self) -> None:
        self.assertEqual(transcribe._join_chunks(["MacBook", "Pro"]), "MacBook Pro")
        self.assertEqual(transcribe._join_chunks(["今日は", "晴れ"]), "今日は晴れ")
        self.assertEqual(transcribe._join_chunks(["API", "を使う"]), "APIを使う")
        self.assertEqual(transcribe._join_chunks(["", "テスト", ""]), "テスト")


    def test_labels_rescues_missing_final_period_on_long_utterance_with_supporting_prob(self) -> None:
        import numpy as np

        utterance = "またここに書いてあるこのスペースの内容も古くなっていないか定期的に検査するようにして"

        class FakeEncoded:
            def __init__(self, n: int) -> None:
                self.ids = list(range(10, 10 + n))
                self.offsets = [(i, i + 1) for i in range(n)]

        class FakeTokenizer:
            def encode(self, value: str, add_special_tokens: bool = False) -> FakeEncoded:
                return FakeEncoded(len(value))

        class FakeSession:
            def run(self, _out, feed):
                n = len(feed["input_ids"][0]) - 2
                logits = np.zeros((1, n + 2, 3), dtype=np.float32)
                logits[:, :, 0] = 5.0
                # Final token: '0' narrowly beats '.', but '.' prob (~0.35) supports terminal period rescue.
                logits[0, n, 0] = 1.0
                logits[0, n, 1] = 0.5
                logits[0, n, 2] = -2.0
                return [logits]

        punctuator = horizon_punctuation.Punctuator.__new__(horizon_punctuation.Punctuator)
        punctuator.np = np
        punctuator.tokenizer = FakeTokenizer()
        punctuator.session = FakeSession()
        punctuator._input_names = ("input_ids", "attention_mask")
        punctuator.id2label = {"0": "0", "1": ".", "2": ","}
        punctuator.bos = 2
        punctuator.eos = 1

        labels = punctuator._labels(utterance)
        self.assertEqual(labels[len(utterance)], ".")

        # Short utterances (< 18 chars) must NOT force a period when '0' wins.
        short_labels = punctuator._labels("確認して")
        self.assertEqual(short_labels[4], "0")

    def test_labels_suppresses_dense_low_confidence_commas_while_keeping_high_confidence_lists(self) -> None:
        import numpy as np

        utterance = "構成とかいろんなそういうところまaiに考えてもらう"

        class FakeEncoded:
            def __init__(self, n: int) -> None:
                self.ids = list(range(10, 10 + n))
                self.offsets = [(i, i + 1) for i in range(n)]

        class FakeTokenizer:
            def encode(self, value: str, add_special_tokens: bool = False) -> FakeEncoded:
                return FakeEncoded(len(value))

        class FakeSession:
            def run(self, _out, feed):
                n = len(feed["input_ids"][0]) - 2
                logits = np.zeros((1, n + 2, 3), dtype=np.float32)
                logits[:, :, 0] = 5.0
                # Pos 4 ('か' after '構成とか'): strong comma (prob > 0.90) -> keep.
                logits[0, 4, 0] = -1.0
                logits[0, 4, 2] = 3.0
                # Pos 8 ('な' after 'いろんな', gap=4): moderate comma (prob ~0.58) -> suppress dense comma.
                logits[0, 8, 0] = 0.7
                logits[0, 8, 1] = -2.0
                logits[0, 8, 2] = 1.1
                # Pos 16 ('ま', gap=8 from pos 4): strong comma -> keep.
                logits[0, 16, 0] = -1.0
                logits[0, 16, 2] = 3.0
                # Pos 18 ('i', gap=2 from pos 16): high-confidence comma (prob > 0.90) -> keep.
                logits[0, 18, 0] = -1.0
                logits[0, 18, 2] = 3.0
                return [logits]

        punctuator = horizon_punctuation.Punctuator.__new__(horizon_punctuation.Punctuator)
        punctuator.np = np
        punctuator.tokenizer = FakeTokenizer()
        punctuator.session = FakeSession()
        punctuator._input_names = ("input_ids", "attention_mask")
        punctuator.id2label = {"0": "0", "1": ".", "2": ","}
        punctuator.bos = 2
        punctuator.eos = 1

        labels = punctuator._labels(utterance)
        self.assertEqual(labels[4], ",")
        self.assertEqual(labels[8], "0")
        self.assertEqual(labels[16], ",")
        self.assertEqual(labels[18], ",")

    def test_insert_predictions_blocks_comma_immediately_after_adnominal_modifier(self) -> None:
        text = "いろんなそういうところ"
        cleaned, positions = horizon_punctuation.prepare(text)
        result = horizon_punctuation.insert_predictions(
            text, cleaned, positions, {4: ",", len(cleaned): "."}
        )
        self.assertEqual(result, "いろんなそういうところ。")


if __name__ == "__main__":
    unittest.main()
