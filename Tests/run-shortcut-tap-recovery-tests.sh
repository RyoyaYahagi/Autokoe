#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$ROOT/VoiceInk/Features/Shortcuts"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/autokoe-tap-tests.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
swiftc -swift-version 5 -module-cache-path "$TEMP/module-cache" -parse-as-library \
    "$SOURCE/Models/Shortcut.swift" \
    "$SOURCE/Models/ShortcutAction.swift" \
    "$SOURCE/Coordination/ShortcutEventTap.swift" \
    "$SOURCE/Coordination/ShortcutEventTapThread.swift" \
    "$SOURCE/Coordination/ShortcutHotpathSupport.swift" \
    "$SOURCE/Coordination/ShortcutMonitor.swift" \
    "$ROOT/Tests/ShortcutTapRecoveryTests.swift" -o "$TEMP/tests"
"$TEMP/tests"
