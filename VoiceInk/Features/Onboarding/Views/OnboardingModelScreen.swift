import SwiftUI

struct OnboardingModelScreen: View {
    let contentMaxWidth: CGFloat
    let isSetupReady: Bool
    let onVerificationChanged: () -> Void
    let onBack: () -> Void
    let onFinish: () -> Void

    var body: some View {
        OnboardingStepScreen(
            stage: .model,
            contentMaxWidth: contentMaxWidth
        ) {
            LocalHaasSetupCard(autoDownload: true, onReady: onVerificationChanged)
        } bottomBar: {
            OnboardingBottomBar(
                leadingTitle: "Back",
                primaryTitle: "Finish",
                isPrimaryEnabled: isSetupReady,
                onLeading: onBack,
                onPrimary: onFinish
            )
        }
    }
}
