import AppKit
import SwiftUI
import os

@MainActor
class NotchWindowManager {
    private var windowController: NSWindowController?
    private var panel: NotchRecorderPanel?

    private let makeView: (NotchRecorderScreenMetrics) -> AnyView
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "NotchWindowManager")

    init(
        engine: VoiceInkEngine,
        recorder: Recorder,
        onRecordButtonTapped: @escaping () -> Void
    ) {
        self.makeView = { screenMetrics in
            AnyView(
                NotchRecorderView(
                    stateProvider: engine,
                    recorder: recorder,
                    screenMetrics: screenMetrics,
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
        guard let metrics = NotchRecorderPanel.calculateWindowMetrics(screen: screen) else {
            logger.error("Notch panel not created: no screen available")
            return
        }
        let newPanel = NotchRecorderPanel(contentRect: metrics.frame)
        let view = makeView(newPanel.screenMetrics)
        let hostingController = NotchRecorderHostingController(rootView: view)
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
