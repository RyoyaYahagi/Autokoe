import OSLog
import SwiftUI

enum ViewType: String, CaseIterable, Identifiable {
    case history = "History"
    case dictionary = "Dictionary"

    var id: String { rawValue }

    var localizedTitle: LocalizedStringKey {
        LocalizedStringKey(rawValue)
    }
}

final class MainWindowNavigation: ObservableObject {
    static let shared = MainWindowNavigation()

    @Published var selectedView: ViewType = .history
    @Published var dictionarySettingsRequested = false

    private init() {}

    func navigate(to destination: String) {
        if destination == "Settings" {
            Task { @MainActor in
                SettingsNavigation.shared.open(.general)
            }
            return
        }
        guard let viewType = ViewType(rawValue: destination) else {
            return
        }

        navigate(to: viewType)
    }

    func navigate(to destination: ViewType) {
        selectedView = destination
    }

    func openDictionarySettings() {
        dictionarySettingsRequested = true
        navigate(to: .dictionary)
    }
}

struct ContentView: View {
    private let logger = Logger(subsystem: "com.ryoyayahagi.autokoe", category: "ContentView")
    private static let detailBackgroundTintOpacity = 0.50
    @EnvironmentObject private var navigation: MainWindowNavigation

    var body: some View {
        detailContent
            .frame(minWidth: AppWindowLayout.minWidth, maxWidth: AppWindowLayout.maxWidth)
            .frame(minHeight: AppWindowLayout.minimumHeight)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Section", selection: $navigation.selectedView) {
                        ForEach(ViewType.allCases) { item in
                            Text(item.localizedTitle).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                }

                ToolbarItem(placement: .primaryAction) {
                    Button {
                        SettingsNavigation.shared.open(.general)
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .help("Settings (⌘,)")
                    .accessibilityLabel("Settings")
                }
            }
            .onAppear {
                logger.notice("ContentView appeared")
            }
            .onDisappear {
                logger.notice("ContentView disappeared")
            }
            .onReceive(NotificationCenter.default.publisher(for: .navigateToDestination)) { notification in
                if let destination = notification.userInfo?["destination"] as? String {
                    logger.notice("navigateToDestination received: \(destination, privacy: .public)")
                    navigation.navigate(to: destination)
                }
            }
    }

    @ViewBuilder
    private var detailContent: some View {
        detailView(for: navigation.selectedView)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(detailBackground)
    }

    private var detailBackground: some View {
        ZStack {
            VisualEffectView(
                material: .sidebar,
                blendingMode: .behindWindow
            )

            AppTheme.Surface.window
                .opacity(Self.detailBackgroundTintOpacity)
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder
    private func detailView(for viewType: ViewType) -> some View {
        switch viewType {
        case .history:
            HistoryView()
        case .dictionary:
            DictionarySettingsView()
        }
    }
}
