#!/bin/bash
# Offline integration tests with bundled 16 kHz mono speech fixture; no API keys/network required.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Headless/Seatbelt runs cannot rely on macOS `say` (it can emit a 0-frame WAV), so default to a deterministic repo fixture.
SPEECH_WAV="${SPEECH_WAV:-$ROOT/Tests/Fixtures/speech-gate-sample.wav}"
if [[ ! -s "$SPEECH_WAV" ]]; then
    echo "error: missing or empty speech fixture: $SPEECH_WAV" >&2
    exit 1
fi
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/voiceink-speech-gate.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
swiftc -parse-as-library -O \
    "$ROOT/VoiceInk/Features/Recording/Streaming/RecordingSpeechGate.swift" \
    "$ROOT/VoiceInk/Features/Recording/Streaming/RecordingGuardPolicy.swift" \
    "$ROOT/Tests/RecordingSpeechGateTests.swift" \
    -o "$TEMP/gate-tests"
"$TEMP/gate-tests" "$SPEECH_WAV"
