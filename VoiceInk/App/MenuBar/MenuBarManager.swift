import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    static let openAutoLearnReviewWindow = Notification.Name("openAutoLearnReviewWindow")
}

@MainActor
final class MenuBarIconState: ObservableObject {
    @Published private(set) var recordingPhase: RecordingState = .idle

    private var phaseCancellable: AnyCancellable?
    private let idleImage: NSImage
    private let startingImage: NSImage
    private let recordingImage: NSImage
    private let transcribingImage: NSImage
    private let enhancingImage: NSImage

    init() {
        let idle = Self.makeIdleStatusBarImage()
        self.idleImage = idle
        self.startingImage = Self.makeSymbolStatusBarImage(name: "mic", description: "Autokoe 録音準備中") ?? idle
        self.recordingImage = Self.makeSymbolStatusBarImage(name: "record.circle", description: "Autokoe 録音中") ?? idle
        let processing = Self.makeSymbolStatusBarImage(name: "ellipsis.circle", description: "Autokoe 処理中") ?? idle
        self.transcribingImage = processing
        self.enhancingImage = processing
    }

    var statusBarImage: NSImage {
        switch recordingPhase {
        case .idle:
            return idleImage
        case .starting:
            return startingImage
        case .recording:
            return recordingImage
        case .transcribing:
            return transcribingImage
        case .enhancing, .busy:
            return enhancingImage
        }
    }

    var statusBarAccessibilityLabel: String {
        switch recordingPhase {
        case .idle:
            return "Autokoe"
        case .recording:
            return "Autokoe 録音中"
        case .starting:
            return "Autokoe 録音準備中"
        case .transcribing, .enhancing, .busy:
            return "Autokoe 処理中"
        }
    }

    @MainActor
    func configure(engine: VoiceInkEngine) {
        let currentPhase = engine.recordingState
        if recordingPhase != currentPhase {
            recordingPhase = currentPhase
        }
        phaseCancellable = engine.$recordingState
            .removeDuplicates()
            .sink { [weak self] phase in
                guard let self, self.recordingPhase != phase else { return }
                self.recordingPhase = phase
            }
    }

    private static func makeIdleStatusBarImage() -> NSImage {
        let base = NSImage(named: "menuBarIcon")
            ?? NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Autokoe")
            ?? NSImage(size: NSSize(width: 18, height: 18))
        let icon = (base.copy() as? NSImage) ?? base
        if icon.size.width > 0, icon.size.height > 0 {
            let ratio = icon.size.height / icon.size.width
            icon.size = NSSize(width: 18 / ratio, height: 18)
        } else {
            icon.size = NSSize(width: 18, height: 18)
        }
        icon.isTemplate = true
        icon.accessibilityDescription = "Autokoe"
        return icon
    }

    private static func makeSymbolStatusBarImage(name: String, description: String) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: description) else {
            return nil
        }
        let configuration = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        let configured = base.withSymbolConfiguration(configuration) ?? base
        let icon = (configured.copy() as? NSImage) ?? configured
        icon.isTemplate = true
        icon.accessibilityDescription = description
        return icon
    }
}

class MenuBarManager: ObservableObject {
    @Published var isMenuBarOnly: Bool {
        didSet {
            UserDefaults.standard.set(isMenuBarOnly, forKey: "IsMenuBarOnly")
            applyActivationPolicy()
        }
    }

    private var fallbackReviewWindow: NSWindow?

    private var configuredActivationPolicy: NSApplication.ActivationPolicy {
        isMenuBarOnly ? .accessory : .regular
    }

    init() {
        self.isMenuBarOnly = UserDefaults.standard.bool(forKey: "IsMenuBarOnly")
        applyActivationPolicy()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(userFacingWindowWillClose),
            name: NSWindow.willCloseNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOpenAutoLearnReviewWindow),
            name: .openAutoLearnReviewWindow,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleOpenAutoLearnReviewWindow(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.ensureAutoLearnReviewWindowVisible()
        }
    }

    @MainActor
    private func ensureAutoLearnReviewWindowVisible() {
        activateForPresentedWindow()
        if let existing = NSApplication.shared.windows.first(where: {
            $0.identifier?.rawValue == AutoLearnReviewWindow.windowID || $0.title == "学習候補"
        }) {
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }

        let window = fallbackReviewWindow ?? {
            let hostingController = NSHostingController(rootView: AutoLearnReviewWindow())
            let created = NSWindow(contentViewController: hostingController)
            created.identifier = NSUserInterfaceItemIdentifier(AutoLearnReviewWindow.windowID)
            created.title = "学習候補"
            created.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            created.setContentSize(NSSize(width: 700, height: 490))
            created.isReleasedWhenClosed = false
            created.center()
            return created
        }()
        fallbackReviewWindow = window
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    @objc private func userFacingWindowWillClose(_ notification: Notification) {
        guard isMenuBarOnly,
            let window = notification.object as? NSWindow,
            window.level == .normal,
            window.styleMask.contains(.titled)
        else {
            return
        }

        AppPresentationPolicy.restoreAccessoryIfNeededAfterUserFacingWindowClosed()
    }

    func toggleMenuBarOnly() {
        isMenuBarOnly.toggle()
    }

    func applyActivationPolicy() {
        let applyPolicy = { [weak self] in
            guard let self else { return }

            if self.isMenuBarOnly {
                WindowManager.shared.hideMainWindow()
                // Keep `.regular` while another user-facing window (e.g. Settings) stays open;
                // `userFacingWindowWillClose` restores `.accessory` once all titled windows close.
                if WindowDiagnostics.visibleUserFacingWindows().isEmpty {
                    NSApplication.shared.setActivationPolicy(.accessory)
                }
            } else {
                NSApplication.shared.setActivationPolicy(self.configuredActivationPolicy)
            }
        }

        if Thread.isMainThread {
            applyPolicy()
        } else {
            DispatchQueue.main.async(execute: applyPolicy)
        }
    }

    func activateForPresentedWindow() {
        let activate = {
            AppPresentationPolicy.activateForUserFacingWindow()
        }

        if Thread.isMainThread {
            activate()
        } else {
            DispatchQueue.main.async(execute: activate)
        }
    }

    static func requestOpenAutoLearnReviewWindow() {
        NotificationCenter.default.post(name: .openAutoLearnReviewWindow, object: nil)
    }

    func openQuickHistory(engine: VoiceInkEngine) {
        // Let the MenuBarExtra close before making the nonactivating panel key.
        DispatchQueue.main.async {
            QuickHistoryController.shared.show(modelContext: engine.modelContext, engine: engine)
        }
    }
}
