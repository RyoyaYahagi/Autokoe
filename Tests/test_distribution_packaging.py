import hashlib
import importlib.util
import json
import subprocess
import tarfile
import tempfile
from pathlib import Path
import unittest


REPO_ROOT = Path(__file__).resolve().parent.parent
VOICEINK_DIR = REPO_ROOT / "VoiceInk"


def load_prepare_distribution():
    spec = importlib.util.spec_from_file_location(
        "prepare_distribution", REPO_ROOT / "scripts" / "prepare-distribution.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def git_init_commit(repo: Path, files: dict[str, str]) -> str:
    repo.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.com"], check=True)
    subprocess.run(["git", "-C", str(repo), "config", "user.name", "Test"], check=True)
    for rel, content in files.items():
        path = repo / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
    subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)
    return subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()


class DistributionPackagingTests(unittest.TestCase):
    def test_package_resolved_and_distribution_dependencies_are_clean(self):
        resolved_path = (
            REPO_ROOT / "VoiceInk.xcodeproj" / "project.xcworkspace" / "xcshareddata" / "swiftpm" / "Package.resolved"
        )
        pins = json.loads(resolved_path.read_text(encoding="utf-8"))["pins"]
        identities = {p["identity"] for p in pins}
        expected = {"mediaremote-adapter", "networkimage", "swift-atomics", "swift-cmark", "swift-markdown-ui"}
        self.assertEqual(identities, expected)

        catalog = json.loads((REPO_ROOT / "scripts" / "distribution-dependencies.json").read_text(encoding="utf-8"))
        self.assertEqual(set(catalog.keys()), {"speech"})

        sources = json.loads(
            (REPO_ROOT / "runtime" / "local-haas" / "licenses" / "sources.json").read_text(encoding="utf-8")
        )
        speech_entries = [entry for entry in sources if "speech" in entry.get("file", "").lower()]
        self.assertTrue(speech_entries, "speech entry missing from runtime/local-haas/licenses/sources.json")
        self.assertIn(catalog["speech"]["revision"], json.dumps(speech_entries))

    def test_prepare_distribution_e2e_outputs_autokoe_notices_and_wheel_licenses(self):
        mod = load_prepare_distribution()
        with tempfile.TemporaryDirectory(prefix="autokoe-dist-test-") as tmp:
            base = Path(tmp)
            mock_root = base / "repo"
            checkouts = base / "checkouts"
            cache = base / "cache"
            output = base / "output"
            app = base / "Autokoe.app"

            atomics_sha = git_init_commit(
                checkouts / "swift-atomics",
                {"LICENSE.txt": "Apache License 2.0\n", "Package.swift": "// swift-tools-version:5.9\n"},
            )
            speech_sha = git_init_commit(
                cache / "speech",
                {"LICENSE": "MIT License\n", "README.md": "speech.cpp\n"},
            )
            package_resolved = {
                "pins": [
                    {
                        "identity": "swift-atomics",
                        "kind": "remoteSourceControl",
                        "location": "https://github.com/apple/swift-atomics.git",
                        "state": {"revision": atomics_sha, "version": "1.3.1"},
                    }
                ],
                "version": 3,
            }
            catalog = {
                "speech": {
                    "url": "https://github.com/nyosegawa/speech.cpp",
                    "revision": speech_sha,
                }
            }
            git_init_commit(
                mock_root,
                {
                    "LICENSE": "GNU GENERAL PUBLIC LICENSE Version 3\n",
                    "NOTICE": "Autokoe derived from Beingpax/VoiceInk\n",
                    "VoiceInk.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved": json.dumps(
                        package_resolved
                    ),
                    "scripts/distribution-dependencies.json": json.dumps(catalog),
                },
            )

            runtime_dir = app / "Contents" / "Resources" / "LocalHaas"
            (runtime_dir / "Licenses").mkdir(parents=True)
            (runtime_dir / "Licenses" / "Haas-ja-LICENSE").write_text("Apache-2.0\n", encoding="utf-8")
            (runtime_dir / "runtime.json").write_text('{"python":"3.13"}\n', encoding="utf-8")
            (runtime_dir / "requirements.txt").write_text("numpy==2.5.4\n", encoding="utf-8")
            wheel_lic = runtime_dir / "python" / "lib" / "python3.13" / "site-packages" / "numpy.dist-info" / "licenses" / "LICENSE.txt"
            wheel_lic.parent.mkdir(parents=True)
            wheel_lic.write_text("BSD-3-Clause\n", encoding="utf-8")

            mod.build(mock_root, checkouts, cache, output, app)

            deps = json.loads((output / "DEPENDENCIES.json").read_text(encoding="utf-8"))
            self.assertEqual(deps["excluded_models"], ["HaaS-ja"])
            self.assertEqual(deps["components"][0]["name"], "Autokoe")
            self.assertEqual(deps["components"][0]["source"], "https://github.com/RyoyaYahagi/Autokoe")

            notices_md = (output / "第三者ソフトウェアの告知.md").read_text(encoding="utf-8")
            self.assertIn("## Autokoe", notices_md)
            self.assertNotIn("RyoyaYahagi/VoiceInk", notices_md)
            self.assertIn("numpy.dist-info/licenses/LICENSE.txt", notices_md)
            self.assertNotIn("Horizon", notices_md)

            howto_md = (output / "ソースの利用方法.md").read_text(encoding="utf-8")
            self.assertIn("Sources/Autokoe", howto_md)
            for stale in ("Sources/VoiceInk", "Sparkle", "Sources/transcribe", "Sources/nemo"):
                self.assertNotIn(stale, howto_md)

            with tarfile.open(output / "CorrespondingSource.tar.gz", "r:gz") as tar:
                names = set(tar.getnames())
            self.assertIn("Sources/Autokoe", names)
            self.assertFalse(any("Horizon-" in name or "horizon_punctuation" in name for name in names))
            self.assertNotIn("Sources/VoiceInk", names)

            sha_lines = (output / "SHA256SUMS").read_text(encoding="utf-8").splitlines()
            self.assertGreater(len(sha_lines), 0)
            for line in sha_lines:
                expected_hash, rel_path = line.split("  ", 1)
                actual_hash = hashlib.sha256((output / rel_path).read_bytes()).hexdigest()
                self.assertEqual(actual_hash, expected_hash, f"SHA256 mismatch for {rel_path}")

    def test_package_dmg_and_build_personal_dmg_autokoe_env_and_syntax(self):
        for script in ("scripts/package-dmg.sh", "scripts/build-personal-dmg.sh"):
            res = subprocess.run(["bash", "-n", str(REPO_ROOT / script)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr)

        pkg = (REPO_ROOT / "scripts" / "package-dmg.sh").read_text(encoding="utf-8")
        self.assertIn("AUTOKOE_DISTRIBUTION_DIR", pkg)
        self.assertIn("AUTOKOE_DMG_SIGN_IDENTITY", pkg)
        self.assertIn("CFBundleIdentifier", pkg)
        self.assertIn("com.ryoyayahagi.Autokoe", pkg)

        bld = (REPO_ROOT / "scripts" / "build-personal-dmg.sh").read_text(encoding="utf-8")
        self.assertIn("AUTOKOE_TEAM_ID", bld)
        self.assertIn("AUTOKOE_NOTARY_PROFILE", bld)
        self.assertIn("AUTOKOE_DISTRIBUTION_DIR", bld)
        self.assertIn("MAX_NOTARY_POLLS", bld)

    def test_gpl_about_section_and_manual_update_link(self):
        settings = (VOICEINK_DIR / "Features" / "Settings" / "Views" / "SettingsView.swift").read_text(encoding="utf-8")
        self.assertIn("GPL-3.0", settings)
        self.assertIn("Beingpax/VoiceInk", settings)
        self.assertIn("https://github.com/RyoyaYahagi/Autokoe/releases", settings)
        self.assertIn("CFBundleShortVersionString", settings)

        info_plist = (VOICEINK_DIR / "Info.plist").read_text(encoding="utf-8")
        for forbidden in ("SUFeedURL", "SUPublicEDKey", "SUEnableAutomaticChecks"):
            self.assertNotIn(forbidden, info_plist)

        pbxproj = (REPO_ROOT / "VoiceInk.xcodeproj" / "project.pbxproj").read_text(encoding="utf-8")
        self.assertIn("Copyright (C) 2026 RyoyaYahagi", pbxproj)

    def test_onboarding_and_preflight_model_download_guards(self):
        flow = (
            VOICEINK_DIR / "Features" / "Onboarding" / "State" / "OnboardingFlowController.swift"
        ).read_text(encoding="utf-8")
        self.assertIn("refreshStatus()", flow)
        self.assertNotIn("LocalHaasRuntime.shared.prepare()", flow)

        engine = (
            VOICEINK_DIR / "Features" / "Recording" / "Workflows" / "VoiceInkEngine.swift"
        ).read_text(encoding="utf-8")
        self.assertIn("LocalHaasRuntime.shared.isReady", engine)

        card = (
            VOICEINK_DIR / "Features" / "ModelLibrary" / "Components" / "LocalHaasSetupCard.swift"
        ).read_text(encoding="utf-8")
        self.assertIn("modelsURL", card)

    def test_makefile_and_building_doc_autokoe_hygiene(self):
        makefile = (REPO_ROOT / "Makefile").read_text(encoding="utf-8")
        self.assertNotIn("setup-release-notarization.sh", makefile)
        self.assertIn("package-dmg", makefile.split("help:", 1)[1])
        self.assertIn("personal-dmg", makefile.split("help:", 1)[1])

        building = (REPO_ROOT / "BUILDING.md").read_text(encoding="utf-8")
        self.assertNotIn("Beingpax/VoiceInk", building)
        self.assertNotIn("whisper.xcframework", building)
        self.assertIn("RyoyaYahagi/Autokoe", building)
        self.assertIn("make personal-dmg", building)


if __name__ == "__main__":
    unittest.main()
