import Foundation

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case transcription = "Transcription"
    case audio = "Audio"
    case shortcuts = "Shortcuts"
    case advanced = "Advanced"

    var id: String { rawValue }
}

@MainActor
final class SettingsNavigation: ObservableObject {
    static let shared = SettingsNavigation()

    @Published var selectedTab: SettingsTab = .general

    private init() {}

    func open(_ tab: SettingsTab = .general) {
        selectedTab = tab
        NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
    }
}
