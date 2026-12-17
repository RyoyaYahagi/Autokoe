import re
from pathlib import Path
import unittest


REPO_ROOT = Path(__file__).resolve().parent.parent
VOICEINK_DIR = REPO_ROOT / "VoiceInk"


class DesignAContractTests(unittest.TestCase):
    def test_compact_window_layout_and_onboarding_bounds(self):
        window_manager = (VOICEINK_DIR / "App" / "Windows" / "WindowManager.swift").read_text(encoding="utf-8")
        width_match = re.search(r"static let width:\s*CGFloat\s*=\s*(\d+)", window_manager)
        height_match = re.search(r"static let minimumHeight:\s*CGFloat\s*=\s*(\d+)", window_manager)
        self.assertIsNotNone(width_match, "AppWindowLayout.width not found")
        self.assertIsNotNone(height_match, "AppWindowLayout.minimumHeight not found")
        width = int(width_match.group(1))
        height = int(height_match.group(1))
        self.assertGreaterEqual(width, 680)
        self.assertLessEqual(width, 740)
        self.assertEqual(height, 560)

        onboarding = (VOICEINK_DIR / "Features" / "Onboarding" / "Views" / "OnboardingView.swift").read_text(
            encoding="utf-8"
        )
        self.assertNotIn("minWidth: 820", onboarding)
        self.assertNotIn("minHeight: 680", onboarding)

    def test_sidebar_removed_and_toolbar_switcher_added(self):
        self.assertFalse(
            (VOICEINK_DIR / "App" / "Navigation" / "AppSidebar.swift").exists(),
            "AppSidebar.swift should be removed in Design A",
        )
        content_view = (VOICEINK_DIR / "App" / "Navigation" / "ContentView.swift").read_text(encoding="utf-8")
        self.assertIn("case history", content_view)
        self.assertIn("case dictionary", content_view)
        self.assertNotIn("case settings", content_view)
        self.assertNotIn("AppSidebar", content_view)
        self.assertIn(".toolbar", content_view)
        self.assertIn(".pickerStyle(.segmented)", content_view)

    def test_standard_settings_scene_and_navigation_flows(self):
        app_swift = (VOICEINK_DIR / "App" / "VoiceInk.swift").read_text(encoding="utf-8")
        self.assertIn("Settings {", app_swift)
        self.assertIn("SettingsView()", app_swift)
        self.assertIn("@Environment(\\.openSettings)", app_swift)
        self.assertIn(".openSettingsRequested", app_swift)
        self.assertIn("activateForPresentedWindow()", app_swift)

        notifications = (VOICEINK_DIR / "App" / "Notifications" / "AppNotifications.swift").read_text(encoding="utf-8")
        self.assertIn("openSettingsRequested", notifications)

        engine = (VOICEINK_DIR / "Features" / "Recording" / "Workflows" / "VoiceInkEngine.swift").read_text(
            encoding="utf-8"
        )
        self.assertNotIn('userInfo: ["destination": "Settings"]', engine)
        self.assertIn("SettingsNavigation.shared.open(", engine)

        audio_failure = (
            VOICEINK_DIR / "Features" / "Recording" / "Workflows" / "VoiceInkEngine+AudioInputFailure.swift"
        ).read_text(encoding="utf-8")
        self.assertNotIn('userInfo: ["destination": "Settings"]', audio_failure)
        self.assertIn("SettingsNavigation.shared.open(", audio_failure)
        self.assertNotIn("VoiceInk needs to restart macOS audio", audio_failure)

        menu_bar = (VOICEINK_DIR / "App" / "MenuBar" / "MenuBarView.swift").read_text(encoding="utf-8")
        self.assertNotIn('showMainWindowAndNavigate(to: "Settings")', menu_bar)
        self.assertIn("SettingsNavigation.shared.open(", menu_bar)

    def test_dictionary_cleanup_removes_ai_enhancement_and_upstream_links(self):
        targets = [
            VOICEINK_DIR / "Features" / "Dictionary" / "Views" / "DictionarySettingsView.swift",
            VOICEINK_DIR / "Features" / "Dictionary" / "Views" / "DictionarySettingsPanel.swift",
            VOICEINK_DIR / "Features" / "Dictionary" / "Views" / "VocabularyView.swift",
            VOICEINK_DIR / "Features" / "Dictionary" / "Views" / "WordReplacementView.swift",
            VOICEINK_DIR / "Features" / "Dictionary" / "QuickAdd" / "DictionaryQuickAddPanel.swift",
        ]
        for path in targets:
            text = path.read_text(encoding="utf-8")
            self.assertNotIn("AI enhancement", text, f"AI enhancement copy remains in {path.name}")
            self.assertNotIn("tryvoiceink.com", text, f"Upstream URL remains in {path.name}")

        recording_vocab = (
            VOICEINK_DIR / "Features" / "Dictionary" / "Workflows" / "RecordingVocabulary.swift"
        ).read_text(encoding="utf-8")
        self.assertNotIn("var enhancementSection", recording_vocab)

        self.assertFalse(
            (VOICEINK_DIR / "Features" / "Settings" / "Support" / "EmailSupport.swift").exists(),
            "Unused upstream EmailSupport.swift should be removed",
        )

    def test_transcription_info_panel_removes_enhancement_fields(self):
        info_panel = (
            VOICEINK_DIR / "Features" / "History" / "Views" / "TranscriptionInfoPanel.swift"
        ).read_text(encoding="utf-8")
        for forbidden in (
            "aiEnhancementModelName",
            "enhancementDuration",
            "promptName",
            "modeName",
            "aiRequestSection",
            "aiRequestSystemMessage",
            "aiRequestUserMessage",
            "Enhancement Model",
            "Enhancement Time",
        ):
            self.assertNotIn(forbidden, info_panel, f"Residual enhancement field {forbidden} in TranscriptionInfoPanel")

        for kept in ('label: "Date"', 'label: "Duration"', 'label: "Transcription Model"', 'label: "Transcription Time"'):
            self.assertIn(kept, info_panel)

    def test_no_duplicate_gear_icons_on_dictionary_and_history_screens(self):
        import json

        content_view = (VOICEINK_DIR / "App" / "Navigation" / "ContentView.swift").read_text(encoding="utf-8")
        self.assertIn('Image(systemName: "gearshape")', content_view)

        dict_view = (
            VOICEINK_DIR / "Features" / "Dictionary" / "Views" / "DictionarySettingsView.swift"
        ).read_text(encoding="utf-8")
        self.assertNotIn("gearshape", dict_view)
        self.assertIn('"Dictionary & Auto-Learn"', dict_view)
        self.assertIn('systemImage: "slider.horizontal.3"', dict_view)

        history_view = (
            VOICEINK_DIR / "Features" / "History" / "Views" / "HistoryView.swift"
        ).read_text(encoding="utf-8")
        self.assertNotIn("gearshape", history_view)
        self.assertIn('HistoryCommandButton("History Settings", systemImage: "slider.horizontal.3")', history_view)

        xcstrings = json.loads((VOICEINK_DIR / "Localizable.xcstrings").read_text(encoding="utf-8"))
        strings = xcstrings.get("strings", {})
        self.assertEqual(
            strings["Dictionary & Auto-Learn"]["localizations"]["ja"]["stringUnit"]["value"],
            "辞書・自動学習設定",
        )
        self.assertEqual(
            strings["History Settings"]["localizations"]["ja"]["stringUnit"]["value"],
            "履歴の設定",
        )
        self.assertEqual(
            strings["Settings (⌘,)"]["localizations"]["ja"]["stringUnit"]["value"],
            "アプリ設定 (⌘,)",
        )


if __name__ == "__main__":
    unittest.main()
