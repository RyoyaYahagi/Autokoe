#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Tests/lib/test-sources.sh"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/voiceink-correction-diff.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library \
    "$ROOT/VoiceInk/Infrastructure/SystemIntegration/Accessibility/AccessibilityFocusReader.swift" \
    "$ROOT/VoiceInk/Infrastructure/SystemIntegration/Accessibility/AccessibilityTextReader.swift" \
    "$ROOT/VoiceInk/Infrastructure/SystemIntegration/Accessibility/AccessibilityTextReader+Fork.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnWebFocusResolver.swift" \
    "${AUTO_LEARN_CORE_SOURCES[@]}" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnAXRuntime.swift" \
    "$ROOT/Tests/AutoLearnCorrectionDiffTests.swift" -o "$TEMP/tests"
"$TEMP/tests"
