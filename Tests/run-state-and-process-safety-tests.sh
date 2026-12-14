#!/bin/bash
# Offline tests for recording state guards and AutoLearn dismiss rollback.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d /tmp/voiceink-state-process-safety.XXXXXX)"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library -O \
    "$ROOT/VoiceInk/Core/Recording/RecordingState.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnTypes.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnDataRepair.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnReviewEligibility.swift" \
    "$ROOT/VoiceInk/Infrastructure/Persistence/AppDirectories.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnReviewProposalStore.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/Workflows/WordReplacementVariants.swift" \
    "$ROOT/Tests/StateAndProcessSafetyTests.swift" \
    -o "$TEMP/state-and-process-safety-tests"
"$TEMP/state-and-process-safety-tests"
