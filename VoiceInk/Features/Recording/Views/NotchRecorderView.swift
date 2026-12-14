import SwiftUI

struct NotchRecorderView<S: RecorderStateProvider & ObservableObject>: View {
    @ObservedObject var stateProvider: S
    @ObservedObject var recorder: Recorder
    @ObservedObject var screenMetrics: NotchRecorderScreenMetrics
    let onRecordButtonTapped: () -> Void

    private enum DisplayState: Equatable {
        case collapsed
        case active
    }

    private var displayState: DisplayState {
        switch stateProvider.recordingState {
        case .recording, .transcribing, .enhancing:
            return .active
        default:
            return .collapsed
        }
    }

    private var notchWidth: CGFloat { screenMetrics.notchSize.width }
    private var notchHeight: CGFloat { screenMetrics.notchSize.height }

    private var showsLongProgress: Bool {
        stateProvider.recordingState == .transcribing
            && stateProvider.transcriptionProgress?.isLongAudio == true
    }

    private var recordingSideExpansion: CGFloat {
        showsLongProgress ? 108 : 90
    }
    private let activeHeightBonus: CGFloat = 6

    private var mainRowHeight: CGFloat { notchHeight + activeHeightBonus }

    private var pillWidth: CGFloat {
        switch displayState {
        case .collapsed: return notchWidth
        case .active: return notchWidth + recordingSideExpansion * 2
        }
    }

    private var pillHeight: CGFloat {
        switch displayState {
        case .collapsed: return 0
        case .active: return mainRowHeight
        }
    }

    private let expandAnimation = Animation.spring(response: 0.42, dampingFraction: 0.80)
    private let collapseAnimation = Animation.spring(response: 0.45, dampingFraction: 1.0)

    private var pillAnimation: Animation {
        displayState == .collapsed ? collapseAnimation : expandAnimation
    }

    var body: some View {
        GeometryReader { geo in
            pill.position(x: geo.size.width / 2, y: pillHeight / 2)
        }
        .animation(pillAnimation, value: displayState)
    }

    private var pill: some View {
        mainRow
            .frame(width: pillWidth, height: pillHeight)
            .background(Color.black)
            .clipShape(
                NotchShape(
                    topCornerRadius: 8,
                    bottomCornerRadius: 16
                )
            )
    }

    private var mainRow: some View {
        ZStack {
            Color.clear

            HStack(spacing: 14) {
                RecorderRecordButton(
                    recordingState: stateProvider.recordingState,
                    action: onRecordButtonTapped
                )
                Spacer(minLength: 0)
            }
            .padding(.leading, 16)
            .frame(width: recordingSideExpansion)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(displayState != .collapsed ? 1 : 0)
            .animation(
                displayState != .collapsed ? expandAnimation.delay(0.09) : collapseAnimation,
                value: displayState
            )

            HStack(spacing: 0) {
                Spacer(minLength: 0)
                RecorderStatusDisplay(
                    currentState: stateProvider.recordingState,
                    audioMeterProvider: recorder.audioMeterSnapshot,
                    menuBarHeight: notchHeight,
                    progress: stateProvider.transcriptionProgress,
                    compactProgress: true
                )
            }
            .padding(.trailing, 16)
            .frame(width: recordingSideExpansion)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .opacity(displayState != .collapsed ? 1 : 0)
            .animation(
                displayState != .collapsed ? expandAnimation.delay(0.09) : collapseAnimation,
                value: displayState
            )
        }
        .frame(height: mainRowHeight)
    }
}
