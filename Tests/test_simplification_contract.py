from pathlib import Path
import unittest


REPO_ROOT = Path(__file__).resolve().parent.parent
VOICEINK_DIR = REPO_ROOT / "VoiceInk"
PBXPROJ = REPO_ROOT / "VoiceInk.xcodeproj" / "project.pbxproj"


def iter_swift_files():
    return sorted(VOICEINK_DIR.rglob("*.swift"))


class SimplificationContractTests(unittest.TestCase):
    def test_no_paid_licensing_or_announcements(self):
        removed_paths = [
            VOICEINK_DIR / "Features" / "Licensing",
            VOICEINK_DIR / "Infrastructure" / "Licensing",
            VOICEINK_DIR / "Infrastructure" / "RemoteConfig" / "AnnouncementsService.swift",
            VOICEINK_DIR / "App" / "Updates" / "UpdaterViewModel.swift",
            REPO_ROOT / "announcements.json",
            REPO_ROOT / "appcast.xml",
        ]
        for path in removed_paths:
            self.assertFalse(path.exists(), f"Should be removed: {path.relative_to(REPO_ROOT)}")

        forbidden_tokens = [
            "PolarService",
            "LicenseViewModel",
            "LicenseManager",
            "LicenseManagementView",
            "TrialMessageView",
            "AnnouncementsService",
            "UpdaterViewModel",
        ]
        for swift_file in iter_swift_files():
            text = swift_file.read_text(encoding="utf-8")
            for token in forbidden_tokens:
                self.assertNotIn(token, text, f"Forbidden token {token} in {swift_file.relative_to(REPO_ROOT)}")

    def test_no_modes_or_power_mode(self):
        removed_paths = [
            VOICEINK_DIR / "Features" / "Modes",
            VOICEINK_DIR / "Infrastructure" / "SystemIntegration" / "Context" / "ActiveWindowService.swift",
            VOICEINK_DIR / "Infrastructure" / "SystemIntegration" / "Context" / "BrowserURLService.swift",
            VOICEINK_DIR / "Features" / "Shortcuts" / "Coordination" / "ModeShortcutManager.swift",
        ]
        for path in removed_paths:
            self.assertFalse(path.exists(), f"Should be removed: {path.relative_to(REPO_ROOT)}")

        forbidden_tokens = ["ModeManager", "ModeRuntimeResolver", "ModeView", "ModePopover", "ActiveWindowService"]
        for swift_file in iter_swift_files():
            text = swift_file.read_text(encoding="utf-8")
            for token in forbidden_tokens:
                self.assertNotIn(token, text, f"Forbidden token {token} in {swift_file.relative_to(REPO_ROOT)}")

    def test_no_cloud_providers_ai_enhancement_or_other_engines(self):
        removed_paths = [
            VOICEINK_DIR / "Infrastructure" / "Providers" / "Transcription" / "Cloud",
            VOICEINK_DIR / "Infrastructure" / "Providers" / "Transcription" / "FluidAudio",
            VOICEINK_DIR / "Infrastructure" / "Providers" / "Transcription" / "TranscribeCpp",
            VOICEINK_DIR / "Infrastructure" / "Providers" / "Transcription" / "AppleSpeech",
            VOICEINK_DIR / "Infrastructure" / "Providers" / "Transcription" / "Whisper" / "LibWhisper.swift",
            VOICEINK_DIR / "Infrastructure" / "Providers" / "Transcription" / "Whisper" / "WhisperTranscriptionService.swift",
            VOICEINK_DIR / "Infrastructure" / "Providers" / "Enhancement",
            VOICEINK_DIR / "Features" / "Assistant",
            REPO_ROOT / "VoiceInkRefineXPC",
            REPO_ROOT / "Shared",
        ]
        for path in removed_paths:
            self.assertFalse(path.exists(), f"Should be removed: {path.relative_to(REPO_ROOT)}")

        pbxproj = PBXPROJ.read_text(encoding="utf-8")
        for pkg in ("Sparkle", "LLMkit", "FluidAudio", "TranscribeCpp", "ZIPFoundation", "VoiceInkRefineXPC"):
            self.assertNotIn(pkg, pbxproj, f"Removed dependency {pkg} still referenced in project.pbxproj")

    def test_no_whisper_or_silero_vad_dependency(self):
        removed_paths = [
            VOICEINK_DIR / "Infrastructure" / "Providers" / "Transcription" / "Whisper" / "VADModelManager.swift",
            VOICEINK_DIR / "Resources" / "models" / "ggml-silero-v5.1.2.bin",
        ]
        for path in removed_paths:
            self.assertFalse(path.exists(), f"Should be removed: {path.relative_to(REPO_ROOT)}")

        pbxproj_lower = PBXPROJ.read_text(encoding="utf-8").lower()
        self.assertNotIn("whisper", pbxproj_lower, "whisper dependency still referenced in project.pbxproj")

        for swift_file in iter_swift_files():
            text = swift_file.read_text(encoding="utf-8")
            self.assertNotIn("import whisper", text, f"import whisper still present in {swift_file.relative_to(REPO_ROOT)}")

        makefile = (REPO_ROOT / "Makefile").read_text(encoding="utf-8")
        self.assertNotIn("whisper.xcframework", makefile, "whisper.xcframework still referenced in Makefile")

    def test_no_autolearn_ai_reviewer(self):
        self.assertFalse(
            (VOICEINK_DIR / "Features" / "Dictionary" / "AutoLearn" / "AutoLearnAIReviewer.swift").exists()
        )
        autolearn_dir = VOICEINK_DIR / "Features" / "Dictionary" / "AutoLearn"
        for swift_file in sorted(autolearn_dir.glob("*.swift")):
            text = swift_file.read_text(encoding="utf-8")
            for token in ("AutoLearnAIReviewer", "usesAIReviewer", "aiReviewMode"):
                self.assertNotIn(token, text, f"AI review token {token} in {swift_file.name}")

    def test_simplified_navigation_keeps_history_dictionary_and_settings_scene(self):
        content_view = (VOICEINK_DIR / "App" / "Navigation" / "ContentView.swift").read_text(encoding="utf-8")
        for kept in ("case history", "case dictionary"):
            self.assertIn(kept, content_view)
        for removed in ("case settings", "case dashboard", "case modes", "case license", "case models", "case audio", "case transcribeAudio"):
            self.assertNotIn(removed, content_view)
        app_swift = (VOICEINK_DIR / "App" / "VoiceInk.swift").read_text(encoding="utf-8")
        self.assertIn("Settings {", app_swift)
        self.assertIn("SettingsView()", app_swift)

    def test_preserved_core_features_and_data_compatibility(self):
        required_paths = [
            REPO_ROOT / "LICENSE",
            REPO_ROOT / "runtime" / "local-haas" / "transcribe.py",
            REPO_ROOT / "runtime" / "local-haas" / "horizon_punctuation.py",
            REPO_ROOT / "runtime" / "local-haas" / "models.json",
            REPO_ROOT / "runtime" / "local-haas" / "licenses" / "sources.json",
            REPO_ROOT / "runtime" / "local-haas" / "licenses" / "Haas-ja-LICENSE",
            REPO_ROOT / "runtime" / "local-haas" / "licenses" / "Haas-ja-ATTRIBUTION",
            REPO_ROOT / "runtime" / "local-haas" / "licenses" / "Horizon-LICENSE",
            REPO_ROOT / "runtime" / "local-haas" / "licenses" / "Horizon-NOTICE",
            VOICEINK_DIR / "Features" / "ModelLibrary" / "Components" / "LocalHaasSetupCard.swift",
            VOICEINK_DIR / "Features" / "Dictionary" / "AutoLearn" / "AutoLearnLocalReviewer.swift",
            VOICEINK_DIR / "Features" / "History" / "Views" / "HistoryView.swift",
            VOICEINK_DIR / "Features" / "Recording" / "Streaming" / "RecordingSpeechGate.swift",
        ]
        for path in required_paths:
            self.assertTrue(path.exists(), f"Must be preserved: {path.relative_to(REPO_ROOT)}")

        # Keep persisted SwiftData columns so existing history/dictionary databases open cleanly.
        transcription_model = (VOICEINK_DIR / "Infrastructure" / "Persistence" / "Models" / "Transcription.swift").read_text(encoding="utf-8")
        for field in ("enhancedText", "powerModeName", "powerModeEmoji", "transcriptionModelName", "aiEnhancementModelName"):
            self.assertIn(field, transcription_model)


    def test_no_icloud_or_cloudkit_sync(self):
        self.assertFalse(
            (VOICEINK_DIR / "Features" / "Dictionary" / "Workflows" / "DictionarySyncMaintenance.swift").exists(),
            "DictionarySyncMaintenance.swift should be removed",
        )
        voiceink_swift = (VOICEINK_DIR / "App" / "VoiceInk.swift").read_text(encoding="utf-8")
        self.assertNotIn("cloudKitDatabase: .private", voiceink_swift)
        self.assertNotIn("iCloud.com.", voiceink_swift)
        self.assertIn('dictionary.store', voiceink_swift)

        pbxproj = (REPO_ROOT / "VoiceInk.xcodeproj" / "project.pbxproj").read_text(encoding="utf-8")
        self.assertNotIn("CloudKit.framework", pbxproj)

        for ent_name in ("VoiceInk.entitlements", "VoiceInk.local.entitlements"):
            ent_text = (VOICEINK_DIR / ent_name).read_text(encoding="utf-8")
            for forbidden in ("icloud-services", "icloud-container-identifiers", "icloud-container-environment", "aps-environment"):
                self.assertNotIn(forbidden, ent_text, f"{forbidden} must be removed from {ent_name}")

        for swift_file in VOICEINK_DIR.rglob("*.swift"):
            text = swift_file.read_text(encoding="utf-8")
            self.assertNotIn("NSPersistentCloudKitContainer", text, f"CloudKit ref in {swift_file}")

if __name__ == "__main__":
    unittest.main()
