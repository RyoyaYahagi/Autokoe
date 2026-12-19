#!/bin/bash
# Shared Swift source lists for standalone swiftc test harnesses so edits to
# AutoLearn or LocalHaas module graphs do not drift across scripts.

AUTO_LEARN_CORE_SOURCES=(
    "$ROOT/VoiceInk/Infrastructure/Persistence/AppDirectories.swift"
    "$ROOT/VoiceInk/App/Configuration/AppPaths.swift"
    "$ROOT/VoiceInk/App/Configuration/AutoLearnSettings.swift"
    "$ROOT/VoiceInk/Features/Dictionary/Workflows/WordReplacementVariants.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnLocalReviewer.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnReviewEligibility.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnApprovedRuleStore.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnTypes.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/CorrectionDiffEngine.swift"
)

AUTO_LEARN_AX_SOURCES=(
    "$ROOT/VoiceInk/Infrastructure/SystemIntegration/Accessibility/AccessibilityFocusReader.swift"
    "$ROOT/VoiceInk/Infrastructure/SystemIntegration/Accessibility/AccessibilityTextReader.swift"
    "$ROOT/VoiceInk/Infrastructure/SystemIntegration/Accessibility/AccessibilityTextReader+Fork.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnWebFocusResolver.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnRetainedDraftPolicy.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnTextEditDraftProbe.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnAXRuntime.swift"
)

AUTO_LEARN_STORAGE_SOURCES=(
    "${AUTO_LEARN_CORE_SOURCES[@]}"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnDataRepair.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnPendingQueue.swift"
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnReviewProposalStore.swift"
)

LOCAL_HAAS_SOURCES=(
    "$ROOT/VoiceInk/Infrastructure/Persistence/AppDirectories.swift"
    "$ROOT/VoiceInk/Features/ModelLibrary/Models/TranscriptionModel.swift"
    "$ROOT/VoiceInk/Features/ModelLibrary/Models/LanguageDictionary.swift"
    "$ROOT/VoiceInk/Features/Dictionary/Workflows/VocabularyPhonetics.swift"
    "$ROOT/VoiceInk/Features/Dictionary/Workflows/PhoneticVocabularyMatcher.swift"
    "$ROOT/VoiceInk/Features/Dictionary/Workflows/RecordingVocabulary.swift"
    "$ROOT/VoiceInk/Features/Recording/Workflows/TranscriptionService.swift"
    "$ROOT/VoiceInk/App/Configuration/LocalHaasSettings.swift"
    "$ROOT/VoiceInk/App/Configuration/LocalHaasModelStore.swift"
    "$ROOT/VoiceInk/App/Configuration/LocalHaasProcess.swift"
    "$ROOT/VoiceInk/App/Configuration/LocalHaasRuntime.swift"
    "$ROOT/VoiceInk/Infrastructure/Providers/Transcription/LocalHaas/LocalHaasTranscriptionService.swift"
)
