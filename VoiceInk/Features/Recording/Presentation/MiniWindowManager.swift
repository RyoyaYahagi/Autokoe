import AppKit
import SwiftUI
import os

@MainActor
class MiniWindowManager {
    private var windowController: NSWindowController?
    private var panel: MiniRecorderPanel?

    private let makeView: () -> AnyView
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "MiniWindowManager")

    init(
        engine: VoiceInkEngine,
        recorder: Recorder,
        onRecordButtonTapped: @escaping () -> Void
    ) {
        self.makeView = {
            AnyView(
                MiniRecorderView(
                    stateProvider: engine,
                    recorder: recorder,
                    onRecordButtonTapped: onRecordButtonTapped
                )
            )
        }
    }

    /// Rebuilds the panel unconditionally so a stale window after sleep/wake or display changes
    /// can never swallow future `orderFrontRegardless()` calls.
    @discardableResult
    func show(on screen: NSScreen? = nil) -> Bool {
        if panel == nil { initializeWindow(on: screen) }
        guard let panel else { return false }
        return panel.show(on: screen)
    }

    func hide() {
        deinitializeWindow()
    }

    func destroyWindow() {
        deinitializeWindow()
    }

    private func initializeWindow(on screen: NSScreen?) {
        deinitializeWindow()
        guard let metrics = MiniRecorderPanel.calculateWindowMetrics(screen: screen) else {
            logger.error("Mini panel not created: no screen available")
            return
        }
        let newPanel = MiniRecorderPanel(contentRect: metrics)
        let view = makeView()
        let hostingController = NSHostingController(rootView: view)
        newPanel.contentView = hostingController.view
        panel = newPanel
        windowController = NSWindowController(window: newPanel)
    }

    private func deinitializeWindow() {
        panel?.orderOut(nil)
        windowController?.close()
        windowController = nil
        panel = nil
    }
}
