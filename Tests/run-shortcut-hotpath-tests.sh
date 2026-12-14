#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d /tmp/voiceink-shortcut-hotpath.XXXXXX)"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library \
    "$ROOT/VoiceInk/Features/Shortcuts/Coordination/ShortcutHotpathSupport.swift" \
    "$ROOT/VoiceInk/Features/Shortcuts/State/ShortcutStore.swift" \
    "$ROOT/Tests/ShortcutHotpathTests.swift" -o "$TEMP/tests"
"$TEMP/tests"
