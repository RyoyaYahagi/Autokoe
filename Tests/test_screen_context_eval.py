import importlib.util
import json
from pathlib import Path
import unittest


REPO_ROOT = Path(__file__).resolve().parent.parent
FIXTURE_PATH = REPO_ROOT / "Tests" / "fixtures" / "screen_context_eval.json"


def load_eval_module():
    spec = importlib.util.spec_from_file_location(
        "eval_screen_context", REPO_ROOT / "scripts" / "eval-screen-context.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ScreenContextEvalTests(unittest.TestCase):
    def test_fixture_has_36_balanced_cases(self):
        data = json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))
        cases = data["cases"]
        self.assertEqual(len(cases), 36)
        positives = [c for c in cases if c["group"] == "positive"]
        negatives = [c for c in cases if c["group"] == "negative"]
        self.assertEqual(len(positives), 20)
        self.assertEqual(len(negatives), 16)

    def test_guarded_reduces_overcorrection_and_improves_positives(self):
        mod = load_eval_module()
        summary = mod.evaluate(FIXTURE_PATH)

        baseline = summary["baseline"]
        naive = summary["naive"]
        guarded = summary["guarded"]

        self.assertEqual(baseline["positive_correct"], 0)
        self.assertGreaterEqual(guarded["positive_correct"], 18)
        self.assertGreater(naive["negative_overcorrections"], 10)
        self.assertEqual(guarded["negative_overcorrections"], 0)
        self.assertGreater(guarded["overall_rate"], naive["overall_rate"])
        self.assertGreater(guarded["overall_rate"], baseline["overall_rate"])

    def test_privacy_cases_are_100_percent_skipped_by_guarded(self):
        mod = load_eval_module()
        cases = json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))["cases"]
        privacy_cases = [c for c in cases if c["category"] == "privacy_blocked"]
        self.assertGreaterEqual(len(privacy_cases), 2)
        for case in privacy_cases:
            self.assertTrue(mod.is_blocked_privacy(case["context"]))
            self.assertEqual(
                mod.apply_correction(case["asr"], case["context"], "guarded"),
                case["asr"],
            )


if __name__ == "__main__":
    unittest.main()
