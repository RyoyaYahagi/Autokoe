import pathlib
import re
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
ENGINE_FILE = REPO_ROOT / "VoiceInk/Features/Recording/Workflows/VoiceInkEngine.swift"
CAPTURE_FILE = REPO_ROOT / "VoiceInk/Features/ScreenContext/ScreenContextCaptureService.swift"
PIPELINE_FILE = REPO_ROOT / "VoiceInk/Features/Recording/Workflows/TranscriptionPipeline.swift"
PASTER_FILE = REPO_ROOT / "VoiceInk/Infrastructure/SystemIntegration/Paste/CursorPaster.swift"
QUICK_HISTORY_FILE = REPO_ROOT / "VoiceInk/Features/History/Presentation/QuickHistoryController.swift"
LAST_TRANSCRIPTION_FILE = REPO_ROOT / "VoiceInk/Features/History/Workflows/LastTranscriptionService.swift"


class ScreenContextLatencyAndDoublePasteContractTests(unittest.TestCase):
    def test_engine_revalidates_after_screen_context_and_guards_idle_before_start(self) -> None:
        source = ENGINE_FILE.read_text(encoding="utf-8")
        self.assertRegex(
            source,
            r"resolveScreenContextSnapshot\(timeoutNanoseconds:\s*200_000_000\)\s*"
            r"guard\s+recordedFile\s*==\s*audioURL,\s*"
            r"recordingState\s*==\s*\.transcribing,\s*!shouldCancelRecording\s+else",
        )
        self.assertRegex(
            source,
            r"\}\s*else\s*\{\s*guard\s+recordingState\s*==\s*\.idle\s+else",
        )
        self.assertNotIn("withTaskGroup", source)

    def test_capture_service_uses_non_blocking_timeout_without_task_group(self) -> None:
        source = CAPTURE_FILE.read_text(encoding="utf-8")
        self.assertNotIn("withTaskGroup", source)
        self.assertIn("ScreenContextAsyncTimeout.run", source)
        self.assertIn('label: "com.ryoyayahagi.autokoe.screen-context.ocr"', source)
        self.assertIn("ocrInFlight", source)
        self.assertIn("request.recognitionLevel = .accurate", source)
        self.assertNotIn("recognitionLevel = .fast", source)
        self.assertIn("supportedRecognitionLanguages()", source)
        self.assertIn("ScreenContextOCRPolicy.resolveLanguages", source)
        self.assertIn("Array(request.results ?? [])", source)
        self.assertIn("guard !candidates.isEmpty, let candidate = candidates.first", source)
        self.assertIn("guard !Task.isCancelled else { return nil }", source)

    def test_mac_subscript_and_force_unwrap_crash_guards(self) -> None:
        notification = (REPO_ROOT / "VoiceInk/App/Notifications/NotificationManager.swift").read_text(encoding="utf-8")
        self.assertNotIn("NSScreen.screens[0]", notification)
        self.assertIn("NSScreen.screens.first", notification)

        audio = (REPO_ROOT / "VoiceInk/Infrastructure/Audio/AudioFileProcessor.swift").read_text(encoding="utf-8")
        self.assertNotIn("int16Buffer.baseAddress!", audio)
        self.assertNotIn("buffer.int16ChannelData![0]", audio)

        app = (REPO_ROOT / "VoiceInk/App/VoiceInk.swift").read_text(encoding="utf-8")
        self.assertNotIn('NSImage(named: "menuBarIcon")!', app)

        menu_bar_manager = (REPO_ROOT / "VoiceInk/App/MenuBar/MenuBarManager.swift").read_text(encoding="utf-8")
        self.assertNotIn('NSImage(named: "menuBarIcon")!', menu_bar_manager)
        self.assertIn("if icon.size.width > 0, icon.size.height > 0", menu_bar_manager)

    def test_pipeline_runs_screen_context_corrector_off_main_actor(self) -> None:
        source = PIPELINE_FILE.read_text(encoding="utf-8")
        self.assertRegex(
            source,
            r"Task\.detached\(priority:\s*\.userInitiated\)\s*\{\s*"
            r"ScreenContextCorrector\(\)\.correct\(",
        )

    def test_cursor_paster_posts_cgevent_on_serial_background_queue(self) -> None:
        source = PASTER_FILE.read_text(encoding="utf-8")
        self.assertIn('DispatchQueue(\n        label: "com.autokoe.paste.cgevent"', source)
        self.assertRegex(
            source,
            r"cgEventPasteQueue\.async\s*\{[\s\S]*?vDown\.post\(tap:\s*\.cghidEventTap\)[\s\S]*?"
            r"Thread\.sleep\(forTimeInterval:\s*eventDelay\)[\s\S]*?vUp\.post\(tap:\s*\.cghidEventTap\)",
        )
        self.assertIn("await wait(smartPunctuation ? 0.05 : prePasteDelay)", source)

    def test_quick_history_and_last_transcription_guard_inflight_paste(self) -> None:
        qh = QUICK_HISTORY_FILE.read_text(encoding="utf-8")
        self.assertRegex(qh, r"private func performPaste\([^)]*\)\s*\{\s*guard !isPasting else \{ return \}")
        lt = LAST_TRANSCRIPTION_FILE.read_text(encoding="utf-8")
        self.assertIn("pasteInFlight.withLock", lt)

    def test_screen_context_corrector_safety_locality_and_weakness_fix_contracts(self) -> None:
        corrector = (REPO_ROOT / "VoiceInk/Features/ScreenContext/ScreenContextCorrector.swift").read_text(encoding="utf-8")
        # Zero external network or disk persistence
        for forbidden in ("URLSession", "URLRequest", "FileManager", "UserDefaults", "as!", "try!"):
            self.assertNotIn(forbidden, corrector)
        # OCR cap must remain strictly below minimumSalienceScore (1.5)
        self.assertIn("private static let ocrTextCap: Double = 1.1", corrector)
        self.assertIn("static let minimumSalienceScore: Double = 1.5", corrector)
        # Stage 1.5, Tier 2 phonetic mora distance, compound katakana split, fixed reranker window
        self.assertIn("private func resolveStage1_5(", corrector)
        self.assertIn("private func resolveTier2Phonetic(", corrector)
        self.assertIn("private func resolveKatakanaPrefixSplit(", corrector)
        self.assertIn("private func moraDistance(", corrector)
        self.assertIn("rerankerContextWindowUTF16: Int = 64", corrector)
        self.assertIn("isBoundSuffixCompound(", corrector)
        self.assertIn("isOkuriganaMixed(", corrector)
        # UTF-16 safe non-overlapping range replacement
        self.assertIn("nonOverlapping.reversed()", corrector)


if __name__ == "__main__":
    unittest.main()
