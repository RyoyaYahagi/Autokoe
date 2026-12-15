#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/autokoe-screen-context.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library \
    "$ROOT/VoiceInk/Features/ScreenContext/ScreenContextPrivacyGuard.swift" \
    "$ROOT/VoiceInk/Features/ScreenContext/ScreenContextSnapshot.swift" \
    "$ROOT/VoiceInk/Features/ScreenContext/ScreenContextCorrector.swift" \
    "$ROOT/Tests/ScreenContextTests.swift" -o "$TEMP/tests"
"$TEMP/tests"
