import Carbon.HIToolbox
import Cocoa
import CoreGraphics
import SwiftUI

@MainActor
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var menuBarManager: MenuBarManager
    @EnvironmentObject private var recordingShortcutManager: RecordingShortcutManager
    @EnvironmentObject private var recorderUIManager: RecorderUIManager
    @EnvironmentObject private var settingsNavigation: SettingsNavigation
    @ObservedObject private var launchAtLoginManager = LaunchAtLoginManager.shared
    @AppStorage(OnboardingSettings.completedV2Key) private var hasCompletedOnboardingV2 = true
    @AppStorage("restoreClipboardAfterPaste") private var restoreClipboardAfterPaste = true
    @AppStorage("clipboardRestoreDelay") private var clipboardRestoreDelay = 2.0
    @AppStorage(SmartPunctuation.settingsKey) private var smartPunctuationEnabled = false
    @AppStorage(PasteMethod.userDefaultsKey) private var pasteMethodRawValue = PasteMethod.standard.rawValue
    @AppStorage(AppAppearancePreference.userDefaultsKey) private var appAppearancePreference = AppAppearancePreference
        .system
    @AppStorage(AppLanguagePreference.userDefaultsKey) private var appLanguagePreference = AppLanguagePreference
        .systemValue
    @AppStorage(FinishAndSendSettings.key) private var finishAndSendKey = FinishAndSendKey.none.rawValue
    @AppStorage(ScreenContextSettings.enabledKey) private var screenContextEnabled = false
    @AppStorage(ScreenContextSettings.ocrFallbackEnabledKey) private var screenContextOCRFallbackEnabled = false
    @State private var showResetOnboardingAlert = false
    @State private var showLanguageRestartAlert = false
    @State private var cancelRecordingShortcutRecorderResetID = 0

    @State private var isRestoreClipboardExpanded = false

    var body: some View {
        TabView(selection: $settingsNavigation.selectedTab) {
            generalTab
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }
                .tag(SettingsTab.general)

            transcriptionTab
                .tabItem {
                    Label("Transcription", systemImage: "waveform")
                }
                .tag(SettingsTab.transcription)

            audioTab
                .tabItem {
                    Label("Audio", systemImage: "mic")
                }
                .tag(SettingsTab.audio)

            shortcutsTab
                .tabItem {
                    Label("Shortcuts", systemImage: "command")
                }
                .tag(SettingsTab.shortcuts)

            advancedTab
                .tabItem {
                    Label("Advanced", systemImage: "slider.horizontal.3")
                }
                .tag(SettingsTab.advanced)
        }
        .frame(width: 580, height: 480)
        .alert("Reset Onboarding", isPresented: $showResetOnboardingAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) {
                DispatchQueue.main.async {
                    hasCompletedOnboardingV2 = false
                    dismiss()
                    NotificationCenter.default.post(name: .showMainWindowRequested, object: nil)
                }
            }
        } message: {
            Text("You'll see the introduction screens again the next time you launch the app.")
        }
        .alert("Restart Autokoe to Apply Language", isPresented: $showLanguageRestartAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your language change will take full effect after you quit and reopen Autokoe.")
        }
    }

    private var generalTab: some View {
        Form {
            Section("Interface") {
                Picker("Appearance", selection: $appAppearancePreference) {
                    ForEach(AppAppearancePreference.allCases) { preference in
                        Text(preference.displayName).tag(preference)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: appAppearancePreference) { _, newValue in
                    newValue.apply()
                }

                Picker("Language", selection: $appLanguagePreference) {
                    ForEach(AppLanguagePreference.availableOptions) { option in
                        Text(option.displayName).tag(option.id)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: appLanguagePreference) { oldValue, newValue in
                    guard oldValue != newValue else { return }
                    let normalizedValue = AppLanguagePreference.normalizedRawValue(newValue)
                    if normalizedValue != newValue {
                        appLanguagePreference = normalizedValue
                        return
                    }
                    AppLanguagePreference.apply(rawValue: normalizedValue)
                    showLanguageRestartAlert = true
                }

                Picker("Recorder Style", selection: $recorderUIManager.recorderPanelStyle) {
                    ForEach(RecorderPanelStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .pickerStyle(.menu)
            }

            Section("General") {
                Toggle("Hide Dock Icon", isOn: $menuBarManager.isMenuBarOnly)
                Text("Keep Autokoe in the menu bar and hide its Dock icon when all windows are closed.")
                    .settingsDescription()

                Toggle(
                    String(localized: "Launch at Login"),
                    isOn: Binding(
                        get: { launchAtLoginManager.isEnabled },
                        set: { launchAtLoginManager.setEnabled($0) }
                    )
                )
                .disabled(launchAtLoginManager.isUpdating)

                Button("Reset Onboarding") {
                    showResetOnboardingAlert = true
                }
            }
        }
        .formStyle(.grouped)
    }

    private var transcriptionTab: some View {
        Form {
            Section("Local Transcription") {
                LocalHaasSetupCard()
            }

            Section("Screen Context") {
                Toggle("ローカル画面文脈による同音異義語・誤変換補正", isOn: $screenContextEnabled)
                Text("録音開始時の前面ウィンドウからオンデバイスで文脈を読み取り、同音異義語や専門用語の変換精度を高めます。内容はメモリ内のみに保持し、保存・外部送信は一切行いません。パスワード管理アプリやプライベートウィンドウは自動的に除外されます。")
                    .settingsDescription()

                if screenContextEnabled {
                    Toggle("アクセシビリティで取得できない場合に画面キャプチャ＋OCR を使用", isOn: $screenContextOCRFallbackEnabled)
                    let hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
                    LabeledContent("画面収録権限") {
                        HStack(spacing: 8) {
                            Label(
                                hasScreenRecordingPermission ? "許可済み" : "未許可",
                                systemImage: hasScreenRecordingPermission ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                            )
                            .foregroundStyle(hasScreenRecordingPermission ? .green : .secondary)
                            Button("システム設定を開く") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                    }
                }
            }

            FillerWordsSettingsSection()
        }
        .formStyle(.grouped)
    }

    private var audioTab: some View {
        Form {
            AudioSetupView(embeddedInForm: true)
        }
        .formStyle(.grouped)
    }

    private var shortcutsTab: some View {
        Form {
            Section {
                LabeledContent("Primary Shortcut") {
                    HStack(spacing: 8) {
                        Spacer()
                        shortcutModePicker(binding: $recordingShortcutManager.primaryRecordingShortcutMode)
                        ShortcutRecorder(action: .primaryRecording) {
                            recordingShortcutManager.primaryRecordingShortcut = .custom
                            recordingShortcutManager.updateShortcutStatus()
                        }
                        .controlSize(.small)
                    }
                }

                if recordingShortcutManager.secondaryRecordingShortcut != .none {
                    LabeledContent("Secondary Shortcut") {
                        HStack(spacing: 8) {
                            Spacer()
                            shortcutModePicker(binding: $recordingShortcutManager.secondaryRecordingShortcutMode)
                            ShortcutRecorder(action: .secondaryRecording) {
                                recordingShortcutManager.secondaryRecordingShortcut = .custom
                                recordingShortcutManager.updateShortcutStatus()
                            }
                            .controlSize(.small)
                            Button {
                                withAnimation { recordingShortcutManager.secondaryRecordingShortcut = .none }
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if recordingShortcutManager.secondaryRecordingShortcut == .none {
                    Button("Add Second Shortcut") {
                        withAnimation { recordingShortcutManager.secondaryRecordingShortcut = .custom }
                    }
                }

            } header: {
                HStack(spacing: 4) {
                    Text("Shortcuts")
                    InfoTip("Supports keyboard combinations and mouse buttons.")
                }
            }

            Section("Additional Shortcuts") {
                LabeledContent("Paste Last Transcription") {
                    ShortcutRecorder(action: .pasteLastTranscription) {
                        recordingShortcutManager.updateShortcutStatus()
                    }
                    .controlSize(.small)
                }

                LabeledContent("Retry Last Transcription") {
                    ShortcutRecorder(action: .retryLastTranscription) {
                        recordingShortcutManager.updateShortcutStatus()
                    }
                    .controlSize(.small)
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        ShortcutRecorder(
                            action: .cancelRecorder,
                            defaultShortcut: Self.defaultCancelRecordingShortcut
                        )
                        .id(cancelRecordingShortcutRecorderResetID)
                        .controlSize(.small)

                        Button {
                            RecorderPanelShortcutManager.resetEscapeConfirmationHint()
                            ShortcutStore.setShortcut(nil, for: .cancelRecorder)
                            cancelRecordingShortcutRecorderResetID += 1
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                        }
                        .buttonStyle(.plain)
                        .help("Reset to default")
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text("Cancel Recording")
                        InfoTip(
                            "The assigned shortcut cancels the recording. Resetting restores the default double-Escape behavior."
                        )
                    }
                }
            }

            Section("Pasting") {
                Picker(selection: $finishAndSendKey) {
                    ForEach(FinishAndSendKey.allCases, id: \.self) { key in
                        Text(key.displayName).tag(key.rawValue)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("Auto Send")
                        InfoTip("Press Return while recording to stop and deliver the result. Autokoe will then paste the result and press the selected key to send it. Choose None to disable this feature.")
                    }
                }

                ExpandableSettingsRow(
                    isExpanded: $isRestoreClipboardExpanded,
                    isEnabled: $restoreClipboardAfterPaste,
                    label: "Keep Clipboard Content",
                    infoMessage:
                        "Default and AppleScript temporarily use the clipboard to paste transcription. When enabled, this restores your previous clipboard content after the selected delay. Both typing methods leave the clipboard unchanged."
                ) {
                    Picker("Restore Delay", selection: $clipboardRestoreDelay) {
                        Text("250ms").tag(0.25)
                        Text("500ms").tag(0.5)
                        Text("1s").tag(1.0)
                        Text("2s").tag(2.0)
                        Text("3s").tag(3.0)
                        Text("4s").tag(4.0)
                        Text("5s").tag(5.0)
                    }
                }
                .disabled(!(PasteMethod(rawValue: pasteMethodRawValue)?.usesClipboard ?? true))

                Toggle(isOn: $smartPunctuationEnabled) {
                    HStack(spacing: 4) {
                        Text("Smart Punctuation")
                        InfoTip(LocalizedStringKey("Adjust capitalization, punctuation, and spacing to fit the surrounding text when pasting. If context is unavailable, your text is pasted unchanged."))
                    }
                }

                Picker(selection: $pasteMethodRawValue) {
                    ForEach(PasteMethod.allCases) { method in
                        Text(method.displayName).tag(method.rawValue)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("Paste Method")
                        InfoTip(
                            "Default uses Cmd+V. AppleScript offers another way to paste. Direct Typing enters text without using the clipboard and may not work in every app. Remote Desktop Typing is for remote desktops and virtual machines. Characters it cannot type are simplified or skipped."
                        )
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: pasteMethodRawValue) { _, newValue in
                    guard let method = PasteMethod(rawValue: newValue) else {
                        pasteMethodRawValue = PasteMethod.standard.rawValue
                        return
                    }
                    PasteMethod.setCurrent(method)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var advancedTab: some View {
        Form {
            ForkSettingsSections()

            SettingsBackupSection(
                recordingShortcutManager: recordingShortcutManager,
                menuBarManager: menuBarManager,
                recorderUIManager: recorderUIManager
            )

            Section("Diagnostics") {
                DiagnosticsSettingsView()
            }

            Section("About & License") {
                let shortVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
                let buildVersion = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
                LabeledContent("Version", value: buildVersion.isEmpty ? shortVersion : "\(shortVersion) (\(buildVersion))")
                LabeledContent("License", value: "GNU GPL-3.0")
                Text("Copyright (C) 2026 RyoyaYahagi. Derived from Beingpax/VoiceInk.")
                    .settingsDescription()
                Link("Source Code (GitHub)", destination: URL(string: "https://github.com/RyoyaYahagi/Autokoe")!)
                Link("Check for Updates (Releases)", destination: URL(string: "https://github.com/RyoyaYahagi/Autokoe/releases")!)
            }
        }
        .formStyle(.grouped)
    }

    private static let defaultCancelRecordingShortcut = Shortcut.key(
        keyCode: UInt16(kVK_Escape),
        modifierFlags: []
    )

    @ViewBuilder
    private func shortcutModePicker(binding: Binding<RecordingShortcutManager.Mode>) -> some View {
        Picker("", selection: binding) {
            ForEach(RecordingShortcutManager.Mode.allCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .labelsHidden()
        .fixedSize()
    }
}

// Isolate backup-only ObservableObject subscriptions from the main SettingsView form.
@MainActor
private struct SettingsBackupSection: View {
    @Environment(\.modelContext) private var modelContext
    let recordingShortcutManager: RecordingShortcutManager
    let menuBarManager: MenuBarManager
    let recorderUIManager: RecorderUIManager
    @State private var isImportingSettings = false

    var body: some View {
        Section {
            LabeledContent("Export Settings") {
                Button("Export") {
                    Task {
                        await ImportExportService.shared.exportSettings(
                            recordingShortcutManager: recordingShortcutManager,
                            menuBarManager: menuBarManager,
                            mediaController: MediaController.shared,
                            playbackController: PlaybackController.shared,
                            recorderUIManager: recorderUIManager,
                            modelContext: modelContext
                        )
                    }
                }
            }

            LabeledContent("Import Settings") {
                Button("Import") {
                    guard !isImportingSettings else { return }
                    isImportingSettings = true
                    Task { @MainActor in
                        defer { isImportingSettings = false }
                        await ImportExportService.shared.importSettings(
                            recordingShortcutManager: recordingShortcutManager,
                            menuBarManager: menuBarManager,
                            mediaController: MediaController.shared,
                            playbackController: PlaybackController.shared,
                            recorderUIManager: recorderUIManager,
                            modelContext: modelContext
                        )
                    }
                }
                .disabled(isImportingSettings)
            }
        } header: {
            Text("Backup")
        } footer: {
            Text("Export all settings, or choose specific categories when importing a backup.")
        }
    }
}

extension Text {
    func settingsDescription() -> some View {
        self
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
