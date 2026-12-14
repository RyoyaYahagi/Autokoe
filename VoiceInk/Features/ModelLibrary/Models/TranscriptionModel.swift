import Foundation

enum ModelProvider: String, Codable, Hashable, CaseIterable {
    case localHaas = "HaaS-ja"

    init(from decoder: Decoder) throws {
        // Legacy persisted provider values fall back to the bundled local HaaS-ja runtime.
        let container = try decoder.singleValueContainer()
        _ = try container.decode(String.self)
        self = .localHaas
    }
}

protocol TranscriptionModel: Identifiable, Hashable {
    var id: UUID { get }
    var name: String { get }
    var displayName: String { get }
    var description: String { get }
    var provider: ModelProvider { get }
    var isMultilingualModel: Bool { get }
    var supportedLanguages: [String: String] { get }
    var supportsStreaming: Bool { get }
}

extension TranscriptionModel {
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    var language: String {
        isMultilingualModel ? String(localized: "Multilingual") : String(localized: "English")
    }

    var supportsStreaming: Bool { false }

    var selectionKey: String {
        "LocalHaas:\(id.uuidString)"
    }
}

struct LocalHaasModel: TranscriptionModel, Codable {
    let id: UUID
    let name: String
    let displayName: String
    let description: String
    let provider: ModelProvider = .localHaas
    let modelName: String
    let isMultilingualModel: Bool
    let supportedLanguages: [String: String]

    var selectionKey: String { LocalHaasSettings.selectionKey }

    init(
        id: UUID = LocalHaasSettings.modelID,
        name: String,
        displayName: String,
        description: String,
        modelName: String,
        isMultilingual: Bool = true,
        supportedLanguages: [String: String] = ["auto": "Auto-detect", "ja": "Japanese"]
    ) {
        self.id = id
        self.name = name
        self.displayName = displayName
        self.description = description
        self.modelName = modelName
        self.isMultilingualModel = isMultilingual
        self.supportedLanguages = supportedLanguages
    }
}
