import pathlib
import re
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
APP_FILE = REPO_ROOT / "VoiceInk/App/VoiceInk.swift"
MENUBAR_MANAGER_FILE = REPO_ROOT / "VoiceInk/App/MenuBar/MenuBarManager.swift"
MENUBAR_VIEW_FILE = REPO_ROOT / "VoiceInk/App/MenuBar/MenuBarView.swift"
SETTINGS_VIEW_FILE = REPO_ROOT / "VoiceInk/Features/Settings/Views/SettingsView.swift"
AUTO_LEARN_SERVICE_FILE = REPO_ROOT / "VoiceInk/Features/Dictionary/AutoLearn/AutoLearnService.swift"
PROPOSAL_STORE_FILE = REPO_ROOT / "VoiceInk/Features/Dictionary/AutoLearn/AutoLearnReviewProposalStore.swift"
SUGGESTION_CONTROLLER_FILE = REPO_ROOT / "VoiceInk/Features/Dictionary/Views/AutoLearnSuggestionController.swift"


class MenuBarFillerAutoLearnContractTests(unittest.TestCase):
    def test_menubar_extra_label_is_pure_image_without_bridge_or_helper_view(self) -> None:
        app_source = APP_FILE.read_text(encoding="utf-8")
        match = re.search(
            r"MenuBarExtra\([^)]*\)\s*\{.*?\}\s*label:\s*\{(.*?)\}\s*\.menuBarExtraStyle",
            app_source,
            re.DOTALL,
        )
        self.assertIsNotNone(match, "MenuBarExtra label block not found in VoiceInk.swift")
        label_body = match.group(1)
        self.assertIn("Image(nsImage: menuBarIconState.statusBarImage)", label_body)
        self.assertNotIn("MenuBarAutokoeIcon", label_body)
        self.assertNotIn("MainWindowRequestBridge", label_body)
        self.assertNotIn("MenuBarAutokoeIcon", MENUBAR_VIEW_FILE.read_text(encoding="utf-8"))
        self.assertIn("MainWindowRequestBridge(menuBarManager: menuBarManager)", app_source)

    def test_menubar_icon_state_isolation_and_review_window_notification_seam(self) -> None:
        manager_source = MENUBAR_MANAGER_FILE.read_text(encoding="utf-8")
        self.assertRegex(
            manager_source,
            r"@MainActor\s+final\s+class\s+MenuBarIconState:\s*ObservableObject",
        )
        manager_class_start = manager_source.index("class MenuBarManager: ObservableObject")
        manager_class_body = manager_source[manager_class_start:]
        self.assertNotRegex(
            manager_class_body,
            r"@Published\b[^\n]*\brecordingPhase\b",
            "MenuBarManager must not own a @Published recordingPhase property",
        )
        self.assertIn('static let openAutoLearnReviewWindow = Notification.Name("openAutoLearnReviewWindow")', manager_source)
        self.assertIn("NotificationCenter.default.post(name: .openAutoLearnReviewWindow, object: nil)", manager_source)
        self.assertIn("ensureAutoLearnReviewWindowVisible", manager_source)

        controller_source = SUGGESTION_CONTROLLER_FILE.read_text(encoding="utf-8")
        self.assertIn("MenuBarManager.requestOpenAutoLearnReviewWindow()", controller_source)
        self.assertNotIn('Notification.Name("AutokoeOpenAutoLearnReviewWindow")', controller_source)

    def test_settings_view_includes_filler_section_and_dock_icon_description(self) -> None:
        settings_source = SETTINGS_VIEW_FILE.read_text(encoding="utf-8")
        self.assertIn("FillerWordsSettingsSection()", settings_source)
        self.assertIn('Toggle("Hide Dock Icon", isOn: $menuBarManager.isMenuBarOnly)', settings_source)
        self.assertIn(
            'Text("Keep Autokoe in the menu bar and hide its Dock icon when all windows are closed.")',
            settings_source,
        )

    def test_autolearn_excludes_approved_rules_and_bounds_proposal_store(self) -> None:
        service_source = AUTO_LEARN_SERVICE_FILE.read_text(encoding="utf-8")
        update_start = service_source.index("private func updateSuggestions(")
        update_end = service_source.index("func approveSuggestion(", update_start)
        update_body = service_source[update_start:update_end]
        self.assertIn("AutoLearnApprovedRuleStore.shared.list()", update_body)
        self.assertIn("!approvedSourceKeys.contains(WordReplacementVariants.key(for: source))", update_body)

        store_source = PROPOSAL_STORE_FILE.read_text(encoding="utf-8")
        self.assertIn("unpromotedExpirationInterval", store_source)
        self.assertIn("maximumUnpromotedPairs", store_source)
        self.assertIn("maximumPromotedSuggestions", store_source)
        self.assertIn("pruneOverflowAndExpired", store_source)


if __name__ == "__main__":
    unittest.main()
