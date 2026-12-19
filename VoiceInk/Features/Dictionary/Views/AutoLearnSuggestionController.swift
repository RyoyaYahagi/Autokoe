import AppKit
import SwiftUI

@MainActor
private final class AutoLearnSuggestionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AutoLearnSuggestionController: ObservableObject {
    enum ResolutionAction {
        case approve
        case keepThisEditOnly
        case dismiss
    }

    static let shared = AutoLearnSuggestionController(presentsPanel: true)
    static let dismissalSeconds = 12
    static let openReviewWindowNotification = Notification.Name.openAutoLearnReviewWindow

    @Published private(set) var suggestions: [AutoLearnSuggestion] = []
    @Published private(set) var presentedSuggestionID: String?
    @Published private(set) var isApplying = false
    @Published private(set) var isHovering = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var secondsRemaining = AutoLearnSuggestionController.dismissalSeconds
    @Published private(set) var dismissalDeadline: ContinuousClock.Instant?

    private let presentsPanel: Bool
    private let service: AutoLearnService
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var dismissedToastSignatures: Set<String> = []
    private var automaticToastBudget = 0
    private static let automaticToastLimit = AutoLearnLimits.maximumSuggestionsPerObservation

    init(presentsPanel: Bool = true, service: AutoLearnService = .shared) {
        self.presentsPanel = presentsPanel
        self.service = service
    }

    var presentedSuggestion: AutoLearnSuggestion? {
        guard let presentedSuggestionID else { return nil }
        return suggestions.first(where: { $0.id == presentedSuggestionID })
    }

    var isValidSuggestion: Bool {
        guard let suggestion = presentedSuggestion else { return false }
        return Self.isApprovable(suggestion)
    }

    static func isApprovable(_ suggestion: AutoLearnSuggestion) -> Bool {
        suggestion.isValid && suggestion.originals.count == 1
    }

    private static func toastSignature(for suggestion: AutoLearnSuggestion) -> String {
        "\(suggestion.id):\(suggestion.observationCount)"
    }

    func update(_ suggestions: [AutoLearnSuggestion]) {
        let previousPresented = presentedSuggestion
        let previousSignatures = Set(self.suggestions.map(Self.toastSignature(for:)))
        if suggestions.contains(where: { !previousSignatures.contains(Self.toastSignature(for: $0)) }) {
            automaticToastBudget = Self.automaticToastLimit
        }
        self.suggestions = suggestions

        guard !suggestions.isEmpty else {
            automaticToastBudget = 0
            hidePanel()
            return
        }
        guard presentsPanel else { return }

        if let currentID = presentedSuggestionID,
           let current = suggestions.first(where: { $0.id == currentID }) {
            if current != previousPresented {
                resizePanel()
            }
            if panel == nil {
                present()
                resizePanel()
            }
            return
        }

        // A visible candidate might have been removed by the review window.
        hidePanel()
        presentNextToastIfAvailable()
    }

    private func presentNextToastIfAvailable() {
        guard presentsPanel, !isApplying, presentedSuggestionID == nil, automaticToastBudget > 0,
            let next = suggestions.first(where: {
                !dismissedToastSignatures.contains(Self.toastSignature(for: $0))
            })
        else { return }

        automaticToastBudget -= 1
        presentedSuggestionID = next.id
        errorMessage = nil
        secondsRemaining = Self.dismissalSeconds
        if !isHovering && !isApplying {
            scheduleDismissal(startingFrom: Self.dismissalSeconds)
        }
        if panel == nil {
            present()
        }
        resizePanel()
    }

    func setHovering(_ hovering: Bool) {
        guard isHovering != hovering else { return }
        isHovering = hovering
        guard presentsPanel, panel != nil, presentedSuggestion != nil else { return }
        if hovering {
            pauseDismissalTimer()
        } else if !isApplying, errorMessage == nil, secondsRemaining > 0 {
            scheduleDismissal(startingFrom: max(1, secondsRemaining))
        }
    }

    func openReviewWindow() {
        silenceExistingToasts()
        MenuBarManager.requestOpenAutoLearnReviewWindow()
    }

    private func silenceExistingToasts() {
        // The user chose the list; leave the candidates there without also
        // offering them in the floating panel until fresh evidence arrives.
        dismissedToastSignatures.formUnion(suggestions.map(Self.toastSignature(for:)))
        automaticToastBudget = 0
        hidePanel()
    }

    func resolve(suggestionID: String, action: ResolutionAction) {
        guard !isApplying,
              let suggestion = suggestions.first(where: { $0.id == suggestionID }) else { return }
        if action == .approve, !Self.isApprovable(suggestion) { return }

        isApplying = true
        errorMessage = nil
        pauseDismissalTimer()

        let signature = Self.toastSignature(for: suggestion)
        Task {
            do {
                switch action {
                case .approve:
                    let approved = try await service.approveSuggestion(suggestion)
                    if approved {
                        dismissedToastSignatures.insert(signature)
                        if presentedSuggestionID == suggestionID {
                            hidePanel()
                        }
                    } else if presentedSuggestionID == suggestionID {
                        errorMessage = "候補が変わりました。最新の内容を確認してください。"
                    }
                case .keepThisEditOnly:
                    dismissedToastSignatures.insert(signature)
                    let kept = try await service.keepThisEditOnly(suggestion)
                    if kept {
                        if presentedSuggestionID == suggestionID {
                            hidePanel()
                        }
                    } else if presentedSuggestionID == suggestionID {
                        errorMessage = "候補が変わりました。最新の内容を確認してください。"
                    }
                case .dismiss:
                    dismissedToastSignatures.insert(signature)
                    try await service.dismissSuggestion(suggestion)
                    if presentedSuggestionID == suggestionID {
                        hidePanel()
                    }
                }
            } catch {
                if presentedSuggestionID == suggestionID {
                    errorMessage = error.localizedDescription
                }
            }
            isApplying = false
            if presentedSuggestionID == nil {
                presentNextToastIfAvailable()
            }
            resizePanel()
            if panel != nil,
               presentedSuggestion != nil,
               errorMessage == nil,
               !isHovering {
                if secondsRemaining > 0 {
                    scheduleDismissal(startingFrom: max(1, secondsRemaining))
                } else {
                    expirePresentedToast()
                }
            }
        }
    }

    private func pauseDismissalTimer() {
        dismissTask?.cancel()
        dismissTask = nil
        dismissalDeadline = nil
    }

    private func scheduleDismissal(startingFrom durationSeconds: Int = AutoLearnSuggestionController.dismissalSeconds) {
        dismissTask?.cancel()
        guard let suggestion = presentedSuggestion else { return }
        let clampedSeconds = max(1, durationSeconds)
        secondsRemaining = clampedSeconds
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(clampedSeconds))
        dismissalDeadline = deadline
        let pinnedID = suggestion.id

        dismissTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await clock.sleep(until: min(deadline, clock.now.advanced(by: .seconds(1))))
                } catch { return }
                guard let self,
                      !Task.isCancelled,
                      self.presentedSuggestionID == pinnedID else { return }
                if self.isHovering || self.isApplying {
                    self.dismissalDeadline = nil
                    return
                }
                let remaining = clock.now.duration(to: deadline).components
                self.secondsRemaining = max(0, Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0))
                if self.secondsRemaining == 0 {
                    if self.errorMessage == nil {
                        self.expirePresentedToast()
                    }
                    return
                }
            }
        }
    }

    private func expirePresentedToast() {
        if let current = presentedSuggestion {
            // Use the currently displayed count, which may have changed while
            // the timer kept running for this same candidate ID.
            dismissedToastSignatures.insert(Self.toastSignature(for: current))
        }
        hidePanel()
        presentNextToastIfAvailable()
    }

    private func hidePanel() {
        dismissTask?.cancel()
        dismissTask = nil
        dismissalDeadline = nil
        errorMessage = nil
        isHovering = false
        presentedSuggestionID = nil
        panel?.close()
        panel = nil
    }

    private func resizePanel() {
        guard presentsPanel else { return }
        DispatchQueue.main.async { [weak self] in
            guard let panel = self?.panel, let view = panel.contentView else { return }
            view.layoutSubtreeIfNeeded()
            panel.setContentSize(view.fittingSize)
            if let metrics = MiniRecorderPanel.calculateWindowMetrics(size: panel.frame.size, screen: panel.screen)?.offsetBy(dx: 0, dy: 48) {
                panel.setFrameOrigin(metrics.origin)
            }
        }
    }

    private func present() {
        let view = AutoLearnSuggestionView(controller: self)
        let hostingView = NSHostingView(rootView: view)
        guard let metrics = MiniRecorderPanel.calculateWindowMetrics(size: hostingView.fittingSize)?.offsetBy(dx: 0, dy: 48) else { return }
        let panel = AutoLearnSuggestionPanel(
            contentRect: metrics,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hostingView
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.appearance = nil
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.panel = panel
        // Offer the correction without taking keyboard focus from the editor.
        panel.orderFrontRegardless()
    }
}

private struct AutoLearnSuggestionView: View {
    @ObservedObject var controller: AutoLearnSuggestionController

    var body: some View {
        if let suggestion = controller.presentedSuggestion {
            let suggestionID = suggestion.id
            AutoLearnSuggestionContent(
                originalText: suggestion.originals.map(\.text).joined(separator: ", "),
                correctedText: suggestion.replacementText,
                observationCount: suggestion.observationCount,
                remainingCount: max(0, controller.suggestions.count - 1),
                secondsRemaining: controller.secondsRemaining,
                dismissalDeadline: controller.dismissalDeadline,
                dismissalSeconds: AutoLearnSuggestionController.dismissalSeconds,
                isApplying: controller.isApplying,
                isValid: AutoLearnSuggestionController.isApprovable(suggestion),
                errorMessage: controller.errorMessage,
                onApprove: { controller.resolve(suggestionID: suggestionID, action: .approve) },
                onKeepThisEditOnly: { controller.resolve(suggestionID: suggestionID, action: .keepThisEditOnly) },
                onDismiss: { controller.resolve(suggestionID: suggestionID, action: .dismiss) },
                onShowAll: { controller.openReviewWindow() },
                onHoverChange: { controller.setHovering($0) }
            )
        }
    }
}
