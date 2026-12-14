import Foundation
import SwiftUI

@MainActor
class TranscriptionModelManager: ObservableObject {
    @Published var currentTranscriptionModel: (any TranscriptionModel)? = LocalHaasSettings.model
    @Published var allAvailableModels: [any TranscriptionModel] = [LocalHaasSettings.model]

    init() {
        loadCurrentTranscriptionModel()
    }

    var usableModels: [any TranscriptionModel] {
        allAvailableModels
    }

    func loadCurrentTranscriptionModel() {
        let model = LocalHaasSettings.model
        allAvailableModels = [model]
        currentTranscriptionModel = model
        // Recover automatically when an older install pointed to a removed engine.
        if UserDefaults.standard.string(forKey: "CurrentTranscriptionModel") != model.selectionKey {
            UserDefaults.standard.set(model.selectionKey, forKey: "CurrentTranscriptionModel")
        }
        ensureSelectedLanguageIsSupported(by: model)
    }

    func setDefaultTranscriptionModel(_ model: any TranscriptionModel) {
        currentTranscriptionModel = model
        UserDefaults.standard.set(model.selectionKey, forKey: "CurrentTranscriptionModel")
        ensureSelectedLanguageIsSupported(by: model)
        NotificationCenter.default.post(name: .didChangeModel, object: nil, userInfo: ["modelName": model.name])
        NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
    }

    private func ensureSelectedLanguageIsSupported(by model: any TranscriptionModel) {
        let currentLanguage = UserDefaults.standard.string(forKey: "SelectedLanguage")
        if let currentLanguage, model.supportedLanguages[currentLanguage] == nil {
            UserDefaults.standard.set("auto", forKey: "SelectedLanguage")
            NotificationCenter.default.post(name: .languageDidChange, object: nil)
        }
    }

    func refreshAllAvailableModels() {
        loadCurrentTranscriptionModel()
    }
}
