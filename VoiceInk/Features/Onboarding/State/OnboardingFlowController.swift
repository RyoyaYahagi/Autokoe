import SwiftUI

@MainActor
final class OnboardingFlowController {
    private unowned let coordinator: OnboardingCoordinator

    init(coordinator: OnboardingCoordinator) {
        self.coordinator = coordinator
    }

    func goToPermissionsStep() {
        coordinator.storedStage = OnboardingStage.permissions.rawValue
    }

    func goToMicrophoneStep() {
        guard coordinator.requiredPermissionsGranted else { return }
        coordinator.storedStage = OnboardingStage.microphone.rawValue
    }

    func goToModelStep() {
        guard coordinator.requiredPermissionsGranted,
            coordinator.hasSelectedOnboardingMicrophone
        else { return }
        coordinator.storedStage = OnboardingStage.model.rawValue
    }

    func reconcileStage() {
        if coordinator.stage == .microphone && !coordinator.requiredPermissionsGranted {
            goToPermissionsStep()
        }

        if coordinator.stage == .model
            && (!coordinator.requiredPermissionsGranted || !coordinator.hasSelectedOnboardingMicrophone)
        {
            if !coordinator.requiredPermissionsGranted {
                coordinator.storedStage = OnboardingStage.permissions.rawValue
            } else {
                coordinator.storedStage = OnboardingStage.microphone.rawValue
            }
        }
    }

    func refreshLocalHaasReadiness() {
        Task { @MainActor [weak self] in
            let ready: Bool
            do {
                try await LocalHaasRuntime.shared.prepare()
                ready = true
            } catch {
                ready = false
            }
            self?.coordinator.isLocalHaasReady = ready
        }
    }

    func completeOnboarding(onComplete: () -> Void) {
        guard coordinator.requiredPermissionsGranted else { return }
        OnboardingStorageKeys.onboardingKeys.forEach {
            coordinator.defaults.removeObject(forKey: $0)
        }
        onComplete()
    }
}
