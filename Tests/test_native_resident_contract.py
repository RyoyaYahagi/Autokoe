"""Static contracts for macOS UI integration (not a substitute for AppKit tests)."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]


class NativeResidentUIContractTests(unittest.TestCase):
    def source(self, name):
        return next((ROOT / "VoiceInk").rglob(name)).read_text(encoding="utf-8")

    def test_recording_only_physical_panel_does_not_end_session(self):
        source = self.source("RecorderUIManager.swift")
        begin = source.index("panelPhaseCancellable = engine.")
        end = source.index("setupNotifications()", begin)
        phase = source[begin:end]
        self.assertIn("phase == .recording", phase)
        self.assertIn("self.hideRecorderPanel()", phase)
        self.assertNotIn("dismissRecorderPanel", phase)
        self.assertNotIn("isRecorderPanelVisible = false", phase)
        self.assertIn("engine.recordingState == .recording else { return }", source)

    def test_scoped_replacement_never_uses_global_event_queue(self):
        source = self.source("CursorPaster.swift")
        begin = source.index("if let scopedProcessID {", source.index("private static func pasteFromClipboard"))
        end = source.index("let eventDelay =", begin)
        dispatch = source[begin:end]
        self.assertIn("frontmostApplication?.processIdentifier == scopedProcessID", dispatch)
        self.assertIn("!IsSecureEventInputEnabled()", dispatch)
        self.assertIn("pasteboardStillOwnedByPasteSession", dispatch)
        self.assertIn("vDown.postToPid(scopedProcessID)", dispatch)
        self.assertIn("vUp.postToPid(scopedProcessID)", dispatch)
        self.assertNotIn("cghidEventTap", dispatch)
        self.assertIn("method == .standard && shouldRestoreClipboard && !sendKey.isEnabled", source)

    def test_explicit_review_actions_and_real_windows(self):
        source = self.source("AutoLearnReviewWindow.swift")
        for tag in ("今回だけ", "このアプリだけ登録", "直前の登録を元に戻す"):
            self.assertIn(tag, source)
        self.assertIn("keepThisEditOnly", source)
        self.assertIn("approveInInputApp", source)
        self.assertNotIn("applySuggestion(", source)
        self.assertIn("AutoLearnSuggestionController(presentsPanel: false)",
                      self.source("AutoLearnSuggestionController.swift"))
        menubar = self.source("MenuBarView.swift")
        self.assertIn("mainWindowNavigation.navigate(to: .history)", menubar)
        self.assertIn("mainWindowNavigation.navigate(to: .dictionary)", menubar)
        self.assertIn("openWindow(id: AutoLearnReviewWindow.windowID)", menubar)
        self.assertIn("Window(\"学習候補\", id: AutoLearnReviewWindow.windowID)", self.source("VoiceInk.swift"))

