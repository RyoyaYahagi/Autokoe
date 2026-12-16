import AppKit
import Combine
import SwiftUI

struct MenuBarView: View {
    @Environment(\.openWindow) private var openWindow
    // Keep action-only dependencies unsubscribed so recording or model updates do not re-evaluate the menu.
    let engine: VoiceInkEngine
    let recorderUIManager: RecorderUIManager
    let transcriptionModelManager: TranscriptionModelManager
    let mainWindowNavigation: MainWindowNavigation
    @EnvironmentObject var menuBarManager: MenuBarManager
    @ObservedObject private var launchAtLoginManager = LaunchAtLoginManager.shared
    @ObservedObject var audioDeviceManager = AudioDeviceManager.shared
    @AppStorage(OnboardingSettings.completedV2Key) private var hasCompletedOnboardingV2 = false
    @State private var captureState: RecordingState = .idle

    var body: some View {
        VStack {
            if hasCompletedOnboardingV2 {
                completedOnboardingMenu
            } else {
                onboardingMenu
            }
        }
        .onReceive(engine.$recordingState.removeDuplicates()) { captureState = $0 }
    }

    private var onboardingMenu: some View {
        Group {
            Button("Complete Onboarding") {
                showMainWindow()
            }

            Divider()

            Button("Quit Autokoe") {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private var completedOnboardingMenu: some View {
        Group {
            Button(captureState == .recording ? "録音を停止" : "録音を開始") {
                recorderUIManager.handleToggleRecorderPanelNotification()
            }
            .disabled(captureState != .idle && captureState != .recording)
            if captureState != .idle {
                Button(captureState.isActiveRecordingSession ? "録音を取り消す" : "処理を取り消す") {
                    Task { @MainActor in await recorderUIManager.cancelRecording() }
                }
            }
            Button("学習候補…") {
                menuBarManager.activateForPresentedWindow()
                openWindow(id: AutoLearnReviewWindow.windowID)
            }

            Divider()

            Menu {
                ForEach(audioDeviceManager.availableDevices, id: \.id) { device in
                    Button {
                        audioDeviceManager.selectDeviceAndSwitchToCustomMode(id: device.id)
                    } label: {
                        let isActive = audioDeviceManager.getCurrentDevice() == device.id
                        Text(isActive ? "\(device.name)  ✓" : device.name)
                    }
                }

                if audioDeviceManager.availableDevices.isEmpty {
                    Text("No devices available")
                        .foregroundColor(.secondary)
                }
            } label: {
                HStack {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11, weight: .medium))
                    Text("Audio Input")
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10))
                }
            }

            Divider()

            Button("Retry Last Transcription") {
                LastTranscriptionService.retryLastTranscription(
                    from: engine.modelContext,
                    transcriptionModelManager: transcriptionModelManager,
                    serviceRegistry: engine.serviceRegistry
                )
            }

            Button("Copy Last Transcription") {
                LastTranscriptionService.copyLastTranscription(from: engine.modelContext)
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])

            Button("履歴…") {
                mainWindowNavigation.navigate(to: .history)
                showMainWindow()
            }

            Button("辞書…") {
                mainWindowNavigation.navigate(to: .dictionary)
                showMainWindow()
            }

            Button("Quick History") {
                menuBarManager.openQuickHistory()
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])

            Button(menuBarManager.isMenuBarOnly ? "Show Dock Icon" : "Hide Dock Icon") {
                let shouldShowMainWindow = menuBarManager.isMenuBarOnly
                menuBarManager.toggleMenuBarOnly()

                if shouldShowMainWindow {
                    showMainWindow()
                }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])

            Toggle(
                "Launch at Login",
                isOn: Binding(
                    get: { launchAtLoginManager.isEnabled },
                    set: { launchAtLoginManager.setEnabled($0) }
                )
            )
            .disabled(launchAtLoginManager.isUpdating)

            Divider()

            Button("Settings") {
                SettingsNavigation.shared.open(.general)
            }
            .keyboardShortcut(",", modifiers: .command)

            Button("Quit Autokoe") {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private func showMainWindow() {
        let existingWindow = WindowManager.shared.currentMainWindow()
        menuBarManager.activateForPresentedWindow()

        if existingWindow == nil {
            WindowManager.shared.prepareForUserRequestedMainWindow()
            openWindow(id: AppWindowID.main)
        } else {
            openWindow(id: AppWindowID.main)
            WindowManager.shared.showMainWindow()
        }
    }

}

/// Subscribe only to the phase; partial transcripts do not refresh the menu icon.
struct MenuBarAutokoeIcon: View {
    let engine: VoiceInkEngine
    let image: NSImage
    @State private var phase: RecordingState = .idle

    var body: some View {
        Group {
            switch phase {
            case .idle:
                Image(nsImage: image).accessibilityLabel("Autokoe")
            case .recording:
                Image(systemName: "record.circle").accessibilityLabel("Autokoe 録音中")
            case .starting:
                Image(systemName: "mic").accessibilityLabel("Autokoe 録音準備中")
            case .transcribing, .enhancing, .busy:
                Image(systemName: "ellipsis.circle").accessibilityLabel("Autokoe 処理中")
            }
        }
        .onReceive(engine.$recordingState.removeDuplicates()) { phase = $0 }
    }
}
