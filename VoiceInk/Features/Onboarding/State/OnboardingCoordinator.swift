import SwiftUI

@MainActor
final class OnboardingCoordinator: ObservableObject {
    @Published var storedStage: String {
        didSet {
            defaults.set(storedStage, forKey: OnboardingStorageKeys.stage)
        }
    }

    @Published var storedActivePermission: String {
        didSet {
            defaults.set(storedActivePermission, forKey: OnboardingStorageKeys.activePermission)
        }
    }

    @Published var permissionStatuses: [OnboardingPermissionKind: OnboardingPermissionStatus] = [:]
    @Published var isLocalHaasReady = false

    let defaults: UserDefaults
    var refreshTask: Task<Void, Never>?
    lazy var flow = OnboardingFlowController(coordinator: self)
    lazy var permissions = OnboardingPermissionController(coordinator: self)

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.storedStage = defaults.string(forKey: OnboardingStorageKeys.stage) ?? OnboardingStage.permissions.rawValue
        self.storedActivePermission =
            defaults.string(forKey: OnboardingStorageKeys.activePermission)
            ?? OnboardingPermissionKind.microphone.rawValue
    }

    deinit {
        refreshTask?.cancel()
    }

    var stage: OnboardingStage {
        OnboardingStage(rawValue: storedStage) ?? .permissions
    }

    var activePermission: OnboardingPermissionKind {
        OnboardingPermissionKind(rawValue: storedActivePermission) ?? .microphone
    }

    var requiredPermissionsGranted: Bool {
        OnboardingPermissionKind.required.allSatisfy { permissions.status(for: $0).isGranted }
    }

    var hasSelectedOnboardingMicrophone: Bool {
        defaults.audioInputModeRawValue == AudioInputMode.custom.rawValue && defaults.selectedAudioDeviceUID != nil
    }

    var currentStepNumber: Int {
        stage.stepNumber
    }

    var totalStepCount: Int {
        OnboardingStage.totalSteps
    }
}

enum OnboardingStorageKeys {
    static let stage = "onboardingStage"
    static let activePermission = "onboardingActivePermission"

    static let onboardingKeys = [
        stage,
        activePermission,
        "onboardingRequestedScreenRecording",
        "onboardingAIProvider",
        "onboardingTranscriptionSetupKind",
        "onboardingTranscriptionProvider",
        "onboardingSkippedAPISetup",
        "onboardingExperienceIndex",
        "onboardingStarterModeIndex",
    ]
}
