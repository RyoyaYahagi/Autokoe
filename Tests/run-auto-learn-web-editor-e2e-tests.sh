#!/bin/bash
# Runs Auto Learn against real WKWebView editors (the engine Muse uses).
# Needs Accessibility permission for the terminal; briefly shows a test window.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Tests/lib/test-sources.sh"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/voiceink-web-editor-e2e.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library \
    "$ROOT/VoiceInk/Infrastructure/SystemIntegration/Accessibility/AccessibilityFocusReader.swift" \
    "$ROOT/VoiceInk/Infrastructure/SystemIntegration/Accessibility/AccessibilityTextReader.swift" \
    "$ROOT/VoiceInk/Infrastructure/SystemIntegration/Accessibility/AccessibilityTextReader+Fork.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnWebFocusResolver.swift" \
    "${AUTO_LEARN_CORE_SOURCES[@]}" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnAXRuntime.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/FinalSnapshotDiffEngine.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/FinalSnapshotDiffEngine+Fork.swift" \
    "$ROOT/Tests/AutoLearnWebEditorE2ETests.swift" -o "$TEMP/tests"
"$TEMP/tests"
