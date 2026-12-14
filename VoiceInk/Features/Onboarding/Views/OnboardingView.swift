import AppKit
import SwiftUI

struct OnboardingView: View {
    @Binding var hasCompletedOnboardingV2: Bool
    @EnvironmentObject var transcriptionModelManager: TranscriptionModelManager
    @StateObject private var coordinator = OnboardingCoordinator()
    let contentMaxWidth: CGFloat = 560

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            OnboardingBackground()

            Group {
                switch coordinator.stage {
                case .permissions:
                    OnboardingPermissionsScreen(
                        contentMaxWidth: contentMaxWidth,
                        isComplete: coordinator.requiredPermissionsGranted,
                        activePermission: coordinator.activePermission,
                        stepNumber: { coordinator.permissions.stepNumber(for: $0) },
                        status: { coordinator.permissions.status(for: $0) },
                        isLocked: { coordinator.permissions.isLocked($0) },
                        actionTitle: { coordinator.permissions.actionTitle(for: $0) },
                        onSelect: coordinator.permissions.setActivePermission,
                        onAction: coordinator.permissions.performAction,
                        onQuit: {
                            NSApplication.shared.terminate(nil)
                        },
                        onRecheck: coordinator.permissions.refreshPermissionStatuses,
                        onContinue: coordinator.flow.goToMicrophoneStep
                    )
                    .transition(.opacity)
                case .microphone:
                    OnboardingMicrophoneScreen(
                        contentMaxWidth: contentMaxWidth,
                        onBack: coordinator.flow.goToPermissionsStep,
                        onContinue: coordinator.flow.goToModelStep
                    )
                    .transition(.opacity)
                case .model:
                    OnboardingModelScreen(
                        contentMaxWidth: contentMaxWidth,
                        isSetupReady: coordinator.isLocalHaasReady,
                        onVerificationChanged: coordinator.flow.refreshLocalHaasReadiness,
                        onBack: coordinator.flow.goToMicrophoneStep,
                        onFinish: {
                            coordinator.flow.completeOnboarding {
                                hasCompletedOnboardingV2 = true
                            }
                        }
                    )
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            OnboardingProgressBadge(
                currentStep: coordinator.currentStepNumber,
                totalSteps: coordinator.totalStepCount
            )
            .padding(.leading, 28)
            .padding(.bottom, 26)
            .allowsHitTesting(false)
        }
        .frame(minWidth: AppWindowLayout.minWidth, minHeight: AppWindowLayout.minimumHeight)
        .overlay(alignment: .topTrailing) {
            if coordinator.stage == .model && coordinator.requiredPermissionsGranted {
                Button("Skip") {
                    coordinator.flow.completeOnboarding {
                        hasCompletedOnboardingV2 = true
                    }
                }
                .buttonStyle(.borderless)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(AppTheme.Action.secondaryForeground)
                .padding(8)
                .contentShape(Rectangle())
                .help("Skip the remaining onboarding steps")
                .accessibilityLabel("Skip onboarding")
                .padding(.trailing, 28)
                .padding(.top, 20)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: coordinator.stage)
        .onAppear {
            coordinator.permissions.refreshPermissionStatuses()
            coordinator.flow.refreshLocalHaasReadiness()
            coordinator.flow.reconcileStage()
        }
        .onDisappear {
            coordinator.permissions.cancelRefreshTask()
        }
        .onReceive(LifecycleObserver.shared.publisher(for: .applicationDidBecomeActive)) { _ in
            coordinator.permissions.refreshPermissionStatuses()
            coordinator.flow.refreshLocalHaasReadiness()
            coordinator.flow.reconcileStage()
        }
    }
}

#Preview {
    OnboardingView(hasCompletedOnboardingV2: .constant(false))
}
