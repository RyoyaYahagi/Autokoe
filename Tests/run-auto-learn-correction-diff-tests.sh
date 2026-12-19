#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Tests/lib/test-sources.sh"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/voiceink-correction-diff.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library \
    "${AUTO_LEARN_AX_SOURCES[@]}" \
    "${AUTO_LEARN_CORE_SOURCES[@]}" \
    "$ROOT/Tests/AutoLearnCorrectionDiffTests.swift" -o "$TEMP/tests"
"$TEMP/tests"
