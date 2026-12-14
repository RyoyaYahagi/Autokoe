#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Tests/lib/test-sources.sh"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/voiceink-haas-runtime-tests.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library \
    "${LOCAL_HAAS_SOURCES[@]}" \
    "$ROOT/Tests/LocalHaasRuntimeTests.swift" -o "$TEMP/tests"
if [[ "${1:-}" == '--live' ]]; then
    RUNTIME="${2:-$ROOT/.local-haas-build/LocalHaas}"
    MODELS="${3:-/private/tmp/voiceink-haas-downloaded-models}"
    say -v Kyoko -o "$TEMP/ja.wav" --file-format=WAVE --data-format=LEI16@16000 --channels=1 \
        'これは日本語の音声入力のテストです。明日の会議は午前十時に始まります。'
    "$TEMP/tests" "$RUNTIME" "$MODELS" "$TEMP/ja.wav"
else
    "$TEMP/tests"
fi
