#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Tests/lib/test-sources.sh"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/voiceink-auto-learn-storage.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library \
    "${AUTO_LEARN_STORAGE_SOURCES[@]}" \
    "$ROOT/Tests/AutoLearnStorageTests.swift" -o "$TEMP/tests"
"$TEMP/tests"
