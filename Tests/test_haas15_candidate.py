"""Integration contract for the pinned Haas 1.5 replacement."""
import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parent.parent
RUNTIME = ROOT / "runtime/local-haas"
SOURCES = "f1e4765a8d2d4c73f5393df331561af8be32b3f4"
WEIGHTS = "ddee7137f2df76c246607664c136d2a29aba30a2"
GGUF = "HaaS/Haas-629M-ja-v1.5-Q4_K.gguf"


class Haas15Contract(unittest.TestCase):
    def test_pinned_archive_c_api_and_source_are_from_same_release(self):
        prep = (ROOT / "scripts/prepare-local-haas-runtime.py").read_text()
        sources = json.loads((ROOT / "scripts/distribution-dependencies.json").read_text())
        licenses = json.loads((RUNTIME / "licenses/sources.json").read_text())
        self.assertIn("/v0.20.0/speech-0.20.0-macos-arm64-metal.zip", prep)
        self.assertIn("51a42cc2b0ad5e084de9f82d9d382af9b777bfeb4f7f058c7fcbc1607940be3a", prep)
        self.assertIn("speech_api_version_minor()) == (4, 8)", prep)
        self.assertEqual(sources["speech"]["revision"], SOURCES)
        self.assertIn(f"/{SOURCES}/LICENSE", next(f["url"] for f in licenses if f["file"]=="speech-LICENSE"))

    def test_manifest_and_worker_select_same_q4_weight(self):
        files = json.loads((RUNTIME / "models.json").read_text())
        files = [file for file in files if file["path"].startswith("HaaS/")]
        self.assertEqual(len(files), 1)
        self.assertEqual(files[0]["path"], GGUF)
        self.assertIn(f"/{WEIGHTS}/{Path(GGUF).name}", files[0]["url"])
        self.assertEqual(files[0]["size"], 379360544)
        self.assertEqual(files[0]["sha256"], "7b3070e07c37450d1d66a9bf90d7edb7d753e653aa2f40038f57bb9fed594daf")
        script = (RUNTIME / "transcribe.py").read_text()
        self.assertIn(f"haas_model = args.models / '{GGUF}'", script)

    def test_old_model_directory_and_selected_model_id_do_not_change(self):
        config = ROOT / "VoiceInk/App/Configuration"
        runtime = (config / "LocalHaasRuntime.swift").read_text()
        settings = (config / "LocalHaasSettings.swift").read_text()
        self.assertRegex(runtime, r'"LocalHaas/Models-v15"')
        self.assertIn('UUID(uuidString: "53C63B57-9BC8-4CD8-A536-4D7358C8A003")', settings)
        self.assertIn('"CurrentTranscriptionModel": selectionKey', settings)
        self.assertIn('static let modelName = "Haas-ja-v1.5"', settings)

    def test_native_punctuation_does_not_ship_horizon_models_or_wheels(self):
        files = json.loads((RUNTIME / "models.json").read_text())
        self.assertEqual(len(files), 1)
        self.assertTrue(files[0]["path"].startswith("HaaS/"))
        self.assertEqual((RUNTIME / "requirements.txt").read_text().splitlines(), ["numpy==2.5.4"])
        process = (ROOT / "VoiceInk/App/Configuration/LocalHaasProcess.swift").read_text()
        worker = (RUNTIME / "transcribe.py").read_text()
        for flag in ("--comparison-horizon", "--eager-horizon"):
            self.assertNotIn(flag, process)
            self.assertNotIn(flag, worker)
        self.assertNotIn("TOKENIZERS_PARALLELISM", process)
        self.assertNotIn("horizon_punctuation", worker)
        self.assertFalse((RUNTIME / "horizon_punctuation.py").exists())
        self.assertIn('"--warmup", "1"', process)

    def test_no_rewriting_or_speaker_mode_in_product_worker(self):
        script = (RUNTIME / "transcribe.py").read_text()
        self.assertNotRegex(script, r"(?i)\bintended\b|transcript.mode|focus.mode|speech_voice")
        self.assertIn("default verbatim mode", script)
        self.assertIn("filler ON/OFF", script)
        wrappers = ROOT / "VoiceInk/Features/Recording/Processing/TranscriptionOutputFilter.swift"
        self.assertIn("FillerWordManager.shared", wrappers.read_text())


if __name__ == "__main__":
    unittest.main()
