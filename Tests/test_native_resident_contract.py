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

    def test_secure_input_guard_kept_and_target_scoping_removed(self):
        paster = self.source("CursorPaster.swift")
        self.assertIn("!IsSecureEventInputEnabled()", paster)
        self.assertNotIn("AutoLearnScopedRuleStore", paster)
        self.assertNotIn("scopedProcessID", paster)
        self.assertNotIn("allowsInputAppRule", paster)
        replacement = self.source("WordReplacementService.swift")
        self.assertIn("AutoLearnApprovedRuleStore.shared.applying", replacement)
        self.assertIn("excludingSourceKeys: manualSourceKeys", replacement)

    def test_explicit_review_actions_and_real_windows(self):
        source = self.source("AutoLearnReviewWindow.swift")
        for tag in ("今回だけ", "辞書に登録", "候補に出さない", "直前の登録を元に戻す", "候補をすべてクリア"):
            self.assertIn(tag, source)
        for removed in ("このアプリだけ登録", "承認済みのアプリ別置換を使う", "登録済みのアプリ別置換", "入力先を確認できません"):
            self.assertNotIn(removed, source)
        self.assertIn("keepThisEditOnly", source)
        self.assertIn("approveSuggestion", source)
        self.assertNotIn("approveInInputApp", source)
        controller = self.source("AutoLearnSuggestionController.swift")
        self.assertIn("AutoLearnSuggestionController(presentsPanel: true)", controller)
        self.assertIn("override var canBecomeKey: Bool { false }", controller)
        self.assertIn("panel.level = .floating", controller)
        self.assertIn("dismissedToastSignatures", controller)
        hide_start = controller.index("private func hidePanel()")
        hide_end = controller.index("private func resizePanel()", hide_start)
        self.assertNotIn("suggestions = []", controller[hide_start:hide_end])
        content = self.source("AutoLearnSuggestionContent.swift")
        for label in ("出さない", "今回だけ", "辞書に登録", "すべて見る"):
            self.assertIn(label, content)
        menubar = self.source("MenuBarView.swift")
        self.assertIn("mainWindowNavigation.navigate(to: .history)", menubar)
        self.assertIn("mainWindowNavigation.navigate(to: .dictionary)", menubar)
        self.assertIn("openWindow(id: AutoLearnReviewWindow.windowID)", menubar)
        self.assertIn("Window(\"学習候補\", id: AutoLearnReviewWindow.windowID)", self.source("VoiceInk.swift"))
