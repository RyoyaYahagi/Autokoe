#!/usr/bin/env python3
"""Compile production Swift selection/expiry code with AppKit spies (not a rendering test)."""
import argparse
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
DEFAULT = ROOT / "VoiceInk/Features/Dictionary/Views/AutoLearnSuggestionController.swift"
MODELS = ROOT / "VoiceInk/Features/Dictionary/AutoLearn/AutoLearnTypes.swift"


def take(src: str, start: str, end: str) -> str:
    begin = src.index(start)
    return src[begin:src.index(end, begin)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--swiftc", default="swiftc")
    parser.add_argument("--controller", type=Path, default=DEFAULT)
    parser.add_argument("--baseline", action="store_true")
    args = parser.parse_args()

    controller = args.controller.read_text(encoding="utf-8")
    model = take(MODELS.read_text(encoding="utf-8"), "struct AutoLearnSuggestion:", "struct AutoLearnReviewProposal:")
    budget = "" if args.baseline else take(controller, "    private var automaticToastBudget", "    init(")
    snippets = take(controller, "    var presentedSuggestion:", "    var isValidSuggestion:")
    snippets += take(controller, "    private static func toastSignature(", "    func setHovering(")
    if args.baseline:
        # Capture the original timer-expired side effects in the UI spy.
        assert "self.dismissedToastSignatures.insert(signature)" in controller
        snippets += """
    private func expirePresentedToast() {
        if let current = presentedSuggestion {
            dismissedToastSignatures.insert(Self.toastSignature(for: current))
        }
        hidePanel()
    }
    private func silenceExistingToasts() {
        expirePresentedToast()
    }
"""
    else:
        snippets += take(controller, "    private func expirePresentedToast()", "    private func hidePanel()")
        snippets += take(controller, "    private func silenceExistingToasts()", "    func resolve(")

    script = TEMPLATE.replace("{models}", model).replace("{budget}", budget).replace("{snippets}", snippets)
    script = script.replace("{seconds}", take(controller, "    static let dismissalSeconds", "    static let openReviewWindowNotification"))
    with tempfile.TemporaryDirectory(prefix="autokoe-toast-selection-") as temp:
        source = Path(temp, "main.swift")
        executable = Path(temp, "tests")
        source.write_text(script, encoding="utf-8")
        subprocess.run([args.swiftc, str(source), "-o", str(executable)], check=True)
        result = subprocess.run([str(executable)], text=True, capture_output=True)
        print(result.stdout, end="")
        if result.stderr:
            print(result.stderr, end="")
        failures = {line.removeprefix("FAIL ") for line in result.stdout.splitlines() if line.startswith("FAIL ")}
        expected = {
            "same-batch next candidate after timeout without refresh",
            "timed-out head never blocks a different unseen item on refresh",
            "explicitly opening the list quiets already seen proposals",
            "one update auto-presents no more than three and preserves the others",
            "new evidence restores the budget after a burst",
        } if args.baseline else set()
        if len(result.stdout.splitlines()) != 12 or failures != expected or result.returncode != bool(expected):
            return 1
        return 0


TEMPLATE = r"""
import Foundation
enum AutoLearnReviewEligibility {
    static func accepts(source: String?, destination: String) -> Bool { true }
}
enum AutoLearnLimits {
    static let maximumSuggestionsPerObservation = 3
}
{models}
final class AutoLearnSuggestionController {
{seconds}
    var suggestions: [AutoLearnSuggestion] = []
    var presentedSuggestionID: String?
    var errorMessage: String?
    var secondsRemaining = 0
    var isHovering = false
    var isApplying = false
    var presentsPanel = true
    var panel: Int?
    var dismissedToastSignatures = Set<String>()
    var presents = 0
    var scheduled = 0
    var resized = 0
{budget}
    func hidePanel() { panel = nil; presentedSuggestionID = nil; isHovering = false }
    func present() { presents += 1; panel = 1 }
    func resizePanel() { resized += 1 }
    func scheduleDismissal(startingFrom s: Int) { scheduled += 1 }
    func timeoutForTest() { expirePresentedToast() }
    func openListForTest() { silenceExistingToasts() }
    func markAlreadyDismissed(_ item: AutoLearnSuggestion) { dismissedToastSignatures.insert(Self.toastSignature(for: item)) }
{snippets}
}

func item(_ term: String) -> AutoLearnSuggestion {
    .init(replacementText: term, originals: [.init(id: UUID(), text: "元語")], observationCount: 1)
}
let a = item("GitHub"), b = item("DeepSeek"), c = item("Autokoe"), d = item("Horizon"), e = item("M4")
var a2 = a
a2.observationCount = 2
var fails = 0

func test(_ name: String, _ scenario: (AutoLearnSuggestionController) -> Bool) {
    let success = scenario(AutoLearnSuggestionController())
    print((success ? "PASS " : "FAIL ") + name)
    if !success { fails += 1 }
}

test("normal first presentation and 12-second timer") { x in
    x.update([a, b])
    return x.presentedSuggestionID == a.id && x.presents == 1 && x.secondsRemaining == 12 && x.scheduled == 1
}
test("same-batch next candidate after timeout without refresh") { x in
    x.update([a, b])
    x.timeoutForTest()
    return x.presentedSuggestionID == b.id && x.presents == 2 && x.suggestions == [a, b]
}
test("timed-out head never blocks a different unseen item on refresh") { x in
    x.markAlreadyDismissed(a)
    x.update([a, b])
    return x.presentedSuggestionID == b.id && x.presents == 1 && x.suggestions == [a, b]
}
test("all already dismissed signatures stay quiet") { x in
    x.markAlreadyDismissed(a)
    x.markAlreadyDismissed(b)
    x.update([a, b])
    return x.presentedSuggestionID == nil && x.presents == 0 && x.suggestions == [a, b]
}
test("increased observation count permits same ID to reappear") { x in
    x.markAlreadyDismissed(a)
    x.update([a2, b])
    return x.presentedSuggestionID == a.id && x.presents == 1 && x.presentedSuggestion?.observationCount == 2
}
test("visible candidate is not replaced or restarted on update") { x in
    x.update([a, b])
    x.update([b, a])
    return x.presentedSuggestionID == a.id && x.presents == 1 && x.scheduled == 1
}
test("empty queue clears panel and selection") { x in
    x.update([a, b])
    x.update([])
    return x.presentedSuggestionID == nil && x.panel == nil && x.suggestions.isEmpty
}
test("review-only mode never presents a panel") { x in
    x.presentsPanel = false
    x.update([a, b])
    return x.presentedSuggestionID == nil && x.panel == nil && x.suggestions == [a, b]
}
test("explicitly opening the list quiets already seen proposals") { x in
    x.update([a, b])
    x.openListForTest()
    x.update([b, a])
    return x.presentedSuggestionID == nil && x.presents == 1 && x.suggestions == [b, a]
}
test("one update auto-presents no more than three and preserves the others") { x in
    x.update([a, b, c, d])
    for _ in 0..<3 { x.timeoutForTest() }
    return x.presentedSuggestionID == nil && x.presents == 3 && x.suggestions == [a, b, c, d]
}
test("new evidence restores the budget after a burst") { x in
    x.update([a, b, c, d])
    for _ in 0..<3 { x.timeoutForTest() }
    x.update([e, a, b, c, d])
    return x.presentedSuggestionID == e.id && x.presents == 4
}
test("timing out a visible changed count does not immediately repeat it") { x in
    x.update([a])
    x.update([a2])
    x.timeoutForTest()
    x.update([a2])
    return x.presentedSuggestionID == nil && x.presents == 1
}
exit(fails > 0 ? 1 : 0)
"""

if __name__ == "__main__":
    raise SystemExit(main())
