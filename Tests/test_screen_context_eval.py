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
    def test_fixture_has_86_cases_covering_baseline_weaknesses_adversarial_and_sol_review(self):
        data = json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))
        cases = data["cases"]
        self.assertEqual(len(cases), 86)
        positives = [c for c in cases if c["group"] == "positive"]
        negatives = [c for c in cases if c["group"] == "negative"]
        self.assertEqual(len(positives), 38)
        self.assertEqual(len(negatives), 48)

    def test_guarded_reduces_overcorrection_to_zero_and_fixes_all_weaknesses(self):
        mod = load_eval_module()
        summary = mod.evaluate(FIXTURE_PATH)

        baseline = summary["baseline"]
        naive = summary["naive"]
        guarded = summary["guarded"]

        self.assertEqual(baseline["positive_correct"], 0)
        self.assertGreaterEqual(guarded["positive_correct"], 37)
        self.assertGreater(naive["negative_overcorrections"], 15)
        self.assertEqual(guarded["negative_overcorrections"], 0)
        self.assertGreater(guarded["overall_rate"], naive["overall_rate"])
        self.assertGreater(guarded["overall_rate"], baseline["overall_rate"])
        self.assertLess(guarded["latency_ms_per_case"], 5.0)

        by_cat = guarded["by_category"]
        self.assertEqual(by_cat["ambiguous_context_resolved"]["ok"], by_cat["ambiguous_context_resolved"]["total"])
        self.assertEqual(by_cat["phonetic_reading_shift"]["ok"], by_cat["phonetic_reading_shift"]["total"])
        self.assertEqual(by_cat["katakana_to_tech"]["ok"], by_cat["katakana_to_tech"]["total"])
        self.assertEqual(by_cat["sol_review_boundary"]["ok"], by_cat["sol_review_boundary"]["total"])
        for adv_cat in (
            "adversarial_ocr_repetition",
            "adversarial_dual_homophone",
            "adversarial_near_homophone",
            "adversarial_compound_guard",
            "adversarial_script_and_chrome",
            "sol_review_overcorrection",
        ):
            self.assertEqual(by_cat[adv_cat]["ok"], by_cat[adv_cat]["total"], f"overcorrection in {adv_cat}")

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
