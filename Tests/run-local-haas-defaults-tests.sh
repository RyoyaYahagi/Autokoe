#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Tests/lib/test-sources.sh"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/voiceink-haas-defaults.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library \
    "${LOCAL_HAAS_SOURCES[@]}" \
    "$ROOT/Tests/LocalHaasDefaultsTests.swift" -o "$TEMP/tests"
"$TEMP/tests"
