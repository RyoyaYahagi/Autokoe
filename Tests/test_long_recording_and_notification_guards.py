import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


class NotificationPanelClickabilityTests(unittest.TestCase):
    def test_notification_manager_uses_keyable_panel_and_first_mouse_hosting_view(self):
        src = (ROOT / "VoiceInk/App/Notifications/NotificationManager.swift").read_text(encoding="utf-8")
        self.assertIn("private final class NotificationPanel: NSPanel", src)
        self.assertIn("override var canBecomeKey: Bool { true }", src)
        self.assertIn("override var canBecomeMain: Bool { false }", src)
        self.assertIn("override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }", src)
        self.assertIn("panel.hidesOnDeactivate = false", src)
        self.assertIn("panel.becomesKeyOnlyIfNeeded = true", src)
        self.assertIn("panel.orderFrontRegardless()", src)
        self.assertNotIn("hostingController.view", src)
        self.assertNotIn("makeKeyAndOrderFront", src)

    def test_notification_view_close_button_hit_area_and_non_blocking_overlays(self):
        src = (ROOT / "VoiceInk/App/Notifications/Views/AppNotificationView.swift").read_text(encoding="utf-8")
        self.assertIn(".frame(width: 24, height: 24)", src)
        self.assertIn(".contentShape(Rectangle())", src)
        self.assertGreaterEqual(src.count(".allowsHitTesting(false)"), 2)
        self.assertIn("OptionalTapGestureModifier", src)

    def test_autolearn_capture_failure_notice_is_gated(self):
        src = (ROOT / "VoiceInk/Features/Dictionary/AutoLearn/AutoLearnService+Fork.swift").read_text(encoding="utf-8")
        self.assertIn("captureFailureNoticeGate.shouldNotify(reason: reason, appID: app.appID, health: health)", src)


class LongRecordingGuardContractTests(unittest.TestCase):
    def test_recording_guard_policy_defaults_and_autokoe_subsystem_hygiene(self):
        policy_src = (ROOT / "VoiceInk/Features/Recording/Streaming/RecordingGuardPolicy.swift").read_text(encoding="utf-8")
        self.assertIn("defaultMaxRecordingDuration: TimeInterval = 600", policy_src)
        self.assertIn("defaultMaxSilenceDuration: TimeInterval = 180", policy_src)
        self.assertIn("defaultLongRecordingConfirmThreshold: TimeInterval = 180", policy_src)
        self.assertNotIn("com.prakashjoshipax.voiceink", policy_src)

    def test_engine_wires_guards_and_long_recording_confirmation(self):
        engine_src = (ROOT / "VoiceInk/Features/Recording/Workflows/VoiceInkEngine.swift").read_text(encoding="utf-8")
        fork_src = (ROOT / "VoiceInk/Features/Recording/Workflows/VoiceInkEngine+Fork.swift").read_text(encoding="utf-8")
        self.assertIn("self.startRecordingGuards(for: startID)", engine_src)
        self.assertIn("confirmLongRecordingIfNeeded(at: audioURL, durationSeconds: estimatedDuration)", engine_src)
        self.assertIn("NSWorkspace.willSleepNotification", fork_src)
        self.assertIn("com.apple.screenIsLocked", fork_src)
        self.assertIn("分割して文字起こし", fork_src)
        self.assertIn("破棄する", fork_src)
        self.assertNotIn("com.prakashjoshipax.voiceink", fork_src)


if __name__ == "__main__":
    unittest.main()
