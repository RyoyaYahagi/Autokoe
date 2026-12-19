"""Source seam checks; the native Accessibility result is not simulated here."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]


def source(name):
    return next((ROOT / "VoiceInk").rglob(name)).read_text(encoding="utf-8")


class AutoLearnRetainedDraftContracts(unittest.TestCase):
    def test_preflight_never_delays_paste_or_widens_ordinary_observation(self):
        paster = source("CursorPaster.swift")
        self.assertIn("standardPaste: method == .standard, plainReturn: sendKey == .enter", paster)
        self.assertIn("secureInput: IsSecureEventInputEnabled()", paster)
        self.assertIn("shouldObserve: !sendKey.isEnabled && !IsSecureEventInputEnabled()", paster)
        self.assertLess(paster.index("retainedDraftProbe = AutoLearnTextEditDraftProbe("), paster.index("await wait(smartPunctuation ? 0.05 : prePasteDelay)"))
        self.assertLess(paster.index("retainedDraftProbe?.pinBeforePaste"), paster.index("let pasteResult = await deliverText"))
        self.assertLess(paster.index("let pasteResult = await deliverText"), paster.index("retainedDraftProbe?.sampleAfterPaste()"))

    def test_existing_send_is_not_conditional_on_learning_or_async_ax(self):
        delivery = source("TranscriptionDelivery.swift")
        begin = delivery.index("if sendKey.isEnabled && pasteOutcome.result.didPostPasteCommand")
        end = delivery.index("if sentReturn,", begin)
        sending = delivery[begin:end]
        self.assertIn("Task.sleep(nanoseconds: 150_000_000)", sending)
        self.assertIn("consumeBeforeReturn", sending)
        self.assertIn("CursorPaster.performSendKey(sendKey)", sending)
        self.assertEqual(sending.count("await"), 1)
        self.assertEqual(delivery.count("CursorPaster.performSendKey(sendKey)"), 1)

    def test_native_reads_check_same_window_target_and_secure_input(self):
        probe = source("AutoLearnTextEditDraftProbe.swift")
        self.assertIn("CFEqual(currentWindow, window)", probe)
        self.assertIn("CFEqual(focused, field)", probe)
        self.assertIn("CFEqual(focusedWindow, window)", probe)
        self.assertIn("AccessibilityFocusReader.processID(of: field) == processID", probe)
        self.assertIn('AccessibilityFocusReader.stringAttribute("AXDocument" as CFString, from: window) == document', probe)
        self.assertIn("!= kAXSecureTextFieldSubrole", probe)
        self.assertIn('"AXProtectedContent"', probe)
        self.assertIn("!IsSecureEventInputEnabled()", probe)
        self.assertNotIn("AXUIElementSetAttributeValue", probe)
        self.assertNotIn("AXWebArea", probe)

    def test_postreturn_is_fresh_same_generation_and_strict_not_cached(self):
        service = source("AutoLearnService.swift")
        retained = service[
            service.index("func observeRetainedDraftAfterReturn"):service.index("func shutdown()")
        ]
        self.assertIn("pendingRetainedDraftGeneration == generation", retained)
        self.assertGreaterEqual(retained.count("lifecycleGeneration == generation"), 3)
        self.assertIn("await accessibilityRuntime.discard(token: token)", retained)
        runtime = source("AutoLearnAXRuntime.swift")
        strict = runtime[
            runtime.index("func captureRetainedDraft"):runtime.index("static func shouldDiscardLastReadableTextOnBlank")
        ]
        self.assertIn("anchor.read(requireFocus: true), isFresh()", strict)
        self.assertIn("confirmsReturnRetainedDraft", strict)
        self.assertIn("guard !active.retainedDraftBecameInvalid", runtime)
        self.assertIn("active.retainedDraftBecameInvalid = true", runtime)

    def test_bundle_and_system_path_are_both_required(self):
        policy = source("AutoLearnRetainedDraftPolicy.swift")
        self.assertIn('"/System/Applications/TextEdit.app"', policy)
        self.assertIn('"com.apple.TextEdit"', policy)
        self.assertIn("bundleID == systemEditorBundleID && bundlePath == systemEditorPath", policy)


if __name__ == "__main__":
    unittest.main()
