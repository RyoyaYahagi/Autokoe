import Foundation

@main
struct LocalHaasDefaultsTests {
    @MainActor static func main() async throws {
        let suite = "VoiceInkTests.HaasDefaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        LocalHaasSettings.registerDefaults(defaults: defaults)
        let model = LocalHaasSettings.model
        precondition(model.selectionKey == defaults.string(forKey: "CurrentTranscriptionModel"))
        precondition(!model.supportsStreaming)
        precondition(model.supportedLanguages["auto"] != nil)

        defaults.set("user-chosen-model", forKey: "CurrentTranscriptionModel")
        LocalHaasSettings.registerDefaults(defaults: defaults)
        precondition(defaults.string(forKey: "CurrentTranscriptionModel") == "user-chosen-model")
        print("PASS: clean defaults, bundled model metadata, non-streaming, saved selection preserved")
    }
}
