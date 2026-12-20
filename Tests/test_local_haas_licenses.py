import hashlib
import json
import pathlib
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
LICENSES_DIR = REPO_ROOT / "runtime" / "local-haas" / "licenses"
SETUP_CARD = (
    REPO_ROOT
    / "VoiceInk"
    / "Features"
    / "ModelLibrary"
    / "Components"
    / "LocalHaasSetupCard.swift"
)
README = REPO_ROOT / "README.md"
PREPARE_RUNTIME = REPO_ROOT / "scripts" / "prepare-local-haas-runtime.py"
PREPARE_DIST = REPO_ROOT / "scripts" / "prepare-distribution.py"

APACHE_2_0_SHA256 = "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"


def _sha256(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class LocalHaasLicensesTests(unittest.TestCase):
    def test_sources_json_hashes_match_bundled_files(self) -> None:
        sources = json.loads((LICENSES_DIR / "sources.json").read_text(encoding="utf-8"))
        by_file = {entry["file"]: entry for entry in sources}

        self.assertEqual(set(by_file), {"speech-LICENSE", "Haas-ja-LICENSE"})
        for required in ("speech-LICENSE", "Haas-ja-LICENSE"):
            self.assertIn(required, by_file, f"{required} missing from sources.json")
            target = LICENSES_DIR / required
            self.assertTrue(target.is_file(), f"{required} file missing")
            self.assertEqual(
                _sha256(target),
                by_file[required]["sha256"],
                f"SHA-256 mismatch for {required}",
            )

        self.assertEqual(by_file["Haas-ja-LICENSE"]["sha256"], APACHE_2_0_SHA256)

    def test_haas_ja_license_and_attribution_present(self) -> None:
        license_text = (LICENSES_DIR / "Haas-ja-LICENSE").read_text(encoding="utf-8")
        self.assertIn("Apache License", license_text)
        self.assertIn("Version 2.0, January 2004", license_text)
        self.assertIn("END OF TERMS AND CONDITIONS", license_text)

        attribution = (LICENSES_DIR / "Haas-ja-ATTRIBUTION").read_text(encoding="utf-8")
        self.assertIn("Third Intelligence", attribution)
        self.assertIn("https://huggingface.co/third-intelligence/Haas-ja-v1.5", attribution)
        self.assertIn("sakasegawa", attribution)
        self.assertIn("https://huggingface.co/sakasegawa/Haas-ja-v1.5-GGUF", attribution)
        self.assertIn("Haas-ja-LICENSE", attribution)

    def test_history_points_to_previous_notices_without_shipping_them(self) -> None:
        notice = (REPO_ROOT / "NOTICE").read_text(encoding="utf-8")
        self.assertIn("Earlier", notice)
        self.assertIn("HaaS-ja / Horizon", notice)
        self.assertIn("bd85fe39b3e15a812d023ae28a12cf274bc5f9ac/runtime/local-haas/licenses", notice)
        for name in ("Horizon-LICENSE", "Horizon-NOTICE"):
            self.assertFalse((LICENSES_DIR / name).exists())

    def test_in_app_setup_card_attributes_current_haas_model(self) -> None:
        card = SETUP_CARD.read_text(encoding="utf-8")
        self.assertIn("Third Intelligence", card)
        self.assertIn("https://huggingface.co/third-intelligence/Haas-ja-v1.5", card)
        self.assertIn("https://huggingface.co/sakasegawa/Haas-ja-v1.5-GGUF", card)
        self.assertNotIn("Horizon", card)
        self.assertIn("Apache-2.0", card)

    def test_readme_and_distribution_scripts_cover_current_haas_notices(self) -> None:
        readme = README.read_text(encoding="utf-8")
        self.assertIn("Third Intelligence", readme)
        self.assertIn("https://huggingface.co/third-intelligence/Haas-ja-v1.5", readme)
        self.assertNotIn("Horizon", readme)

        runtime_script = PREPARE_RUNTIME.read_text(encoding="utf-8")
        self.assertIn("Third Intelligence", runtime_script)
        self.assertNotIn("Horizon Labs", runtime_script)

        dist_script = PREPARE_DIST.read_text(encoding="utf-8")
        self.assertIn("local-haas-runtime", dist_script)
        self.assertIn("Haas-ja", dist_script)
        self.assertNotIn("Horizon Labs", dist_script)


if __name__ == "__main__":
    unittest.main()
