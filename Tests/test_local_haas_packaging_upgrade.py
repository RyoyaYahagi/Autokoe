"""An offline fixture for replacing an older generated HaaS runtime."""
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest import mock
import zipfile

REPO_ROOT = Path(__file__).resolve().parents[1]


def load_prepare_runtime():
    path = REPO_ROOT / "scripts" / "prepare-local-haas-runtime.py"
    spec = importlib.util.spec_from_file_location("prepare_local_haas_runtime", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class LocalHaasPackagingUpgradeTests(unittest.TestCase):
    def test_rebuild_excludes_legacy_runtime_files_and_leaves_user_models_untouched(self):
        preparer = load_prepare_runtime()
        with tempfile.TemporaryDirectory(prefix="autokoe-runtime-fixture-") as tmp:
            root = Path(tmp)
            cache = root / "build-download-cache"
            cache.mkdir()
            assets = root / "synthetic-python"
            (assets / "python" / "bin").mkdir(parents=True)
            (assets / "python" / "lib" / "python3.13").mkdir(parents=True)
            python = assets / "python" / "bin" / "python3.13"
            # Stub the target executable: temporary file systems may be mounted noexec.
            python.write_bytes(b"synthetic target python")
            python.chmod(0o755)
            real_run = subprocess.run

            def staged_python(args, **kwargs):
                self.assertEqual(Path(args[0]).name, "python3.13")
                if args[1:4] == ["-I", "-m", "compileall"]:
                    # Actually compile the generated source with the test interpreter.
                    return real_run([sys.executable, *args[1:]], **kwargs)
                self.assertIn(args[1:4], (["-I", "-m", "pip"], ["-I", "-B", "-c"]))
                return subprocess.CompletedProcess(args, 0)

            python_archive = cache / "python.tar.gz"
            with tarfile.open(python_archive, "w:gz") as archive:
                archive.add(assets / "python", arcname="python")
            speech_archive = cache / "speech.zip"
            with zipfile.ZipFile(speech_archive, "w") as archive:
                archive.writestr("libspeech.4.dylib", b"synthetic, not loadable")
            pinned_assets = {
                path.name: ("fixture:" + path.name, preparer.digest(path))
                for path in (python_archive, speech_archive)
            }

            destination = root / "generated-build" / "LocalHaas"
            legacy_runtime_files = [
                "horizon_punctuation.py",
                "__pycache__/horizon_punctuation.fixture.pyc",
                "Licenses/Horizon-LICENSE",
                "Licenses/Horizon-NOTICE",
                "python/lib/python3.13/site-packages/onnxruntime/datasets/model.onnx",
                "python/lib/python3.13/site-packages/tokenizers/__init__.py",
            ]
            for name in legacy_runtime_files:
                path = destination / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"stale generated build artifact")
            (destination / "runtime.json").write_text('{"fingerprint":"older-build"}\n', encoding="utf-8")
            legacy_user_cache = root / "user-data" / "LocalHaas" / "Models-v1" / "Horizon" / "old-model.fixture"
            legacy_user_cache.parent.mkdir(parents=True)
            legacy_user_cache.write_bytes(b"do not delete this fixture")

            with (
                mock.patch.object(preparer.platform, "machine", return_value="arm64"),
                mock.patch.object(preparer, "ASSETS", pinned_assets),
                mock.patch.object(preparer.subprocess, "run", side_effect=staged_python),
                mock.patch.object(preparer.urllib.request, "urlretrieve", side_effect=AssertionError("unexpected download")),
            ):
                for phase in ("rebuild", "matching-fingerprint"):
                    with self.subTest(phase=phase):
                        preparer.prepare(destination, cache)
                        self.assertFalse(any((destination / name).exists() for name in legacy_runtime_files))
                        self.assertTrue(list((destination / "__pycache__").glob("transcribe.*.pyc")))
                        self.assertTrue((destination / "Licenses" / "Haas-ja-LICENSE").is_file())
                        self.assertTrue((destination / "Licenses" / "speech-LICENSE").is_file())
                        self.assertEqual(json.loads((destination / "runtime.json").read_text())["assets"].keys(), pinned_assets.keys())
                        self.assertEqual(legacy_user_cache.read_bytes(), b"do not delete this fixture")


if __name__ == "__main__":
    unittest.main()
