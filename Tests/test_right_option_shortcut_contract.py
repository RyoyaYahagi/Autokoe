import pathlib
import re
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
SHORTCUT_FILE = REPO_ROOT / "VoiceInk/Features/Shortcuts/Models/Shortcut.swift"
MIGRATION_FILE = REPO_ROOT / "VoiceInk/Features/Shortcuts/State/ShortcutMigration.swift"
MANAGER_FILE = REPO_ROOT / "VoiceInk/Features/Shortcuts/Coordination/RecordingShortcutManager.swift"
MONITOR_FILE = REPO_ROOT / "VoiceInk/Features/Shortcuts/Coordination/ShortcutMonitor.swift"
APP_FILE = REPO_ROOT / "VoiceInk/App/VoiceInk.swift"
ENGINE_FILE = REPO_ROOT / "VoiceInk/Features/Recording/Workflows/VoiceInkEngine.swift"
UI_MANAGER_FILE = REPO_ROOT / "VoiceInk/Features/Recording/Presentation/RecorderUIManager.swift"


class RightOptionShortcutContractTests(unittest.TestCase):
    def test_shortcut_defines_right_option_preset(self) -> None:
        source = SHORTCUT_FILE.read_text(encoding="utf-8")
        self.assertRegex(
            source,
            r"static\s+var\s+rightOption\s*:\s*(?:Self|Shortcut)\s*\{\s*"
            r"\.modifierOnly\(\s*keyCode:\s*UInt16\(kVK_RightOption\)\s*,\s*modifierFlags:\s*\[\.option\]\s*\)\s*\}",
            "Shortcut.rightOption must be defined with kVK_RightOption and [.option]",
        )

    def test_migration_does_not_skip_recording_actions_in_legacy_preset(self) -> None:
        source = MIGRATION_FILE.read_text(encoding="utf-8")
        match = re.search(
            r"if\s+let\s+shortcut\s*=\s*legacyPresetShortcut\(for:\s*storedValue\)([^{]*)\{",
            source,
            re.DOTALL,
        )
        self.assertIsNotNone(match, "legacyPresetShortcut branch not found")
        self.assertNotIn(
            "isRecordingShortcutAction",
            match.group(1),
            "legacyPresetShortcut branch must not guard with !isRecordingShortcutAction(action)",
        )
        self.assertNotIn(
            "!isRecordingShortcutAction(action)",
            source,
            "ShortcutMigration.swift must not skip recording actions with !isRecordingShortcutAction(action)",
        )

    def test_recording_shortcut_manager_seeds_right_option_default(self) -> None:
        source = MANAGER_FILE.read_text(encoding="utf-8")
        self.assertRegex(
            source,
            r"if\s+primaryRecordingShortcut\s*==\s*\.custom\s*\{\s*"
            r"ShortcutStore\.seedShortcut\(\.rightOption,\s*for:\s*\.primaryRecording\)\s*\}",
            "RecordingShortcutManager.init must seed .rightOption for .primaryRecording when .custom",
        )

    def test_shortcut_monitor_observes_app_did_become_active(self) -> None:
        source = MONITOR_FILE.read_text(encoding="utf-8")
        self.assertIn(
            "NSApplication.didBecomeActiveNotification",
            source,
            "ShortcutMonitor must observe NSApplication.didBecomeActiveNotification for immediate tap recovery",
        )
        self.assertRegex(
            source,
            r"appLifecycleObservers[\s\S]*NSApplication\.didBecomeActiveNotification[\s\S]*recoverEventTap",
        )
        self.assertRegex(
            source,
            r"isolated\s+deinit\s*\{[\s\S]*?for\s+observer\s+in\s+appLifecycleObservers\s*\{\s*appNotificationCenter\.removeObserver\(observer\)\s*\}",
            "ShortcutMonitor.deinit must remove appLifecycleObservers",
        )

    def test_menu_bar_extra_receives_recording_shortcut_manager(self) -> None:
        source = APP_FILE.read_text(encoding="utf-8")
        match = re.search(r"MenuBarExtra\([^)]*\)\s*\{(.*?)\}\s*label:", source, re.DOTALL)
        self.assertIsNotNone(match, "MenuBarExtra block not found in VoiceInk.swift")
        self.assertIn(
            ".environmentObject(recordingShortcutManager)",
            match.group(1),
            "MenuBarExtra must inject recordingShortcutManager via environmentObject",
        )


    def test_handle_shortcut_up_always_clears_pressed_state(self) -> None:
        source = MANAGER_FILE.read_text(encoding="utf-8")
        self.assertNotIn(
            "guard let pressedAt = shortcutPressStartTime, eventTime >= pressedAt else { return }",
            source,
            "handleShortcutUp must not early-return before clearing isShortcutPressed",
        )
        self.assertIn(
            "let pressDuration = shortcutPressStartTime.map { max(0, eventTime - $0) } ?? 0",
            source,
        )

    def test_shortcut_monitor_clears_pressed_state_on_dropped_up_and_recovers_modifier(self) -> None:
        source = MONITOR_FILE.read_text(encoding="utf-8")
        self.assertRegex(
            source,
            r'guard allowsDispatch\(\) else \{[\s\S]*?if transition == "up" \{\s*onMissedRelease\?\(action\)\s*\}',
            "Dropped up transition must still invoke onMissedRelease to clear isShortcutPressed",
        )
        self.assertIn(
            "Shortcut.modifierKeyIsDown(inputCode, flags: modifierFlags, requiringDeviceBit: false)",
            source,
            "Modifier recovery must not require device bit after matchesShortcut succeeded",
        )

    def test_voiceink_engine_recovers_starting_aborts_and_clears_pipeline_id_on_cancel(self) -> None:
        source = ENGINE_FILE.read_text(encoding="utf-8")
        self.assertRegex(
            source,
            r"case \.transcribing, \.enhancing:[\s\S]*?activePipelineTranscriptionID = nil",
            "cancelRecording must clear activePipelineTranscriptionID so late pipeline callbacks cannot overwrite .idle",
        )
        self.assertRegex(
            source,
            r"private func finishActiveRecorderCancellation\(\) async \{[\s\S]*?dismissRecorderPanel\(\)[\s\S]*?shouldCancelRecording = false[\s\S]*?recordingState = \.idle",
            "finishActiveRecorderCancellation must dismiss the old panel before making a new recording possible",
        )
        self.assertRegex(
            source,
            r"if self\.activeRecordingStartID == startID \|\| self\.activeRecordingStartID == nil \{[\s\S]*?await self\.recorder\.stopRecording\(\)",
            "Aborted startRecording must stop hardware recorder even if activeRecordingStartID was cleared during await",
        )

    def test_recorder_ui_manager_resets_visibility_when_show_fails(self) -> None:
        source = UI_MANAGER_FILE.read_text(encoding="utf-8")
        self.assertRegex(
            source,
            r"if shown \{[\s\S]*?\} else \{[\s\S]*?if isRecorderPanelVisible \{\s*isRecorderPanelVisible = false\s*\}",
            "showRecorderPanel failure must reset isRecorderPanelVisible to false",
        )

    def test_hybrid_stop_hands_free_prevents_up_double_toggle(self) -> None:
        source = MANAGER_FILE.read_text(encoding="utf-8")
        self.assertRegex(
            source,
            r"if wasHandsFreeRecording \{[\s\S]*?activeShortcutStoppedHandsFree = true[\s\S]*?await toggleRecorderPanel\(\)",
            "handleShortcutDown must mark activeShortcutStoppedHandsFree before awaiting toggleRecorderPanel",
        )
        self.assertRegex(
            source,
            r"case \.hybrid:\s*if stoppedHandsFree \{[\s\S]*?result: \"hands-free-stopped\"",
            "handleShortcutUp must handle stoppedHandsFree before checking pressDuration or isActiveRecordingSession",
        )
        self.assertIn(
            "!preservingRecording && !activeShortcutStoppedHandsFree && isRecorderVisible()",
            source,
            "resetShortcutStates must not call finishHeldRecording when activeShortcutStoppedHandsFree is true",
        )

if __name__ == "__main__":
    unittest.main()
