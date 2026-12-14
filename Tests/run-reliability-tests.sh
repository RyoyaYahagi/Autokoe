#!/bin/bash
# Offline tests against production dictionary backup archive and legacy data migration code.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/voiceink-reliability.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
swiftc -parse-as-library -O \
    "$ROOT/VoiceInk/Infrastructure/Persistence/AppDirectories.swift" \
    "$ROOT/VoiceInk/Infrastructure/Persistence/LegacyVoiceInkDataMigrator.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/Workflows/DictionaryArchive.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/Workflows/DictionaryBackupArchiveWriter.swift" \
    "$ROOT/Tests/ReliabilityStorageTests.swift" -o "$TEMP/storage-tests"
"$TEMP/storage-tests"
