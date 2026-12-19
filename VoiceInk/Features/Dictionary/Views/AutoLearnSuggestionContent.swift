import AppKit
import SwiftUI

struct AutoLearnSuggestionContent: View {
    let originalText: String?
    let correctedText: String
    var observationCount = 0
    var remainingCount = 0
    let secondsRemaining: Int
    var dismissalDeadline: ContinuousClock.Instant?
    var dismissalSeconds = AutoLearnSuggestionController.dismissalSeconds
    var isApplying = false
    var isValid = true
    var errorMessage: String?
    let onApprove: () -> Void
    let onKeepThisEditOnly: () -> Void
    let onDismiss: () -> Void
    var onShowAll: (() -> Void)? = nil
    var onHoverChange: ((Bool) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 8) {
                Text("辞書に登録しますか？")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if observationCount >= 2 {
                    Text("\(observationCount)回修正")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.primary.opacity(0.08), in: Capsule())
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                if let originalText {
                    ViewThatFits(in: .vertical) {
                        originalTerms(originalText)
                        ScrollView {
                            originalTerms(originalText)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 104)
                    }
                    .frame(maxHeight: 104, alignment: .topLeading)
                }

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if originalText != nil {
                        Text("→")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("置換後")
                    }
                    Text(correctedText)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if isApplying {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer(minLength: 4)
                Button(action: onDismiss) {
                    Text("出さない")
                }
                .buttonStyle(.bordered)
                Button(action: onKeepThisEditOnly) {
                    Text("今回だけ")
                }
                .buttonStyle(.bordered)
                Button(action: onApprove) {
                    Text("辞書に登録")
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.accentColor)
                .environment(\.controlActiveState, .key)
                .disabled(!isValid)
            }
            .font(.system(size: 13, weight: .medium))
            .buttonBorderShape(.capsule)
            .controlSize(.regular)
            .disabled(isApplying)

            if remainingCount > 0, let onShowAll {
                HStack(spacing: 8) {
                    Text("ほか \(remainingCount) 件の候補")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("すべて見る", action: onShowAll)
                        .buttonStyle(.link)
                        .font(.system(size: 12, weight: .medium))
                        .disabled(isApplying)
                }
            }
        }
        .padding(16)
        .frame(width: 400)
        .modifier(AutoLearnSuggestionSurface())
        .overlay(alignment: .bottom) {
            AutoLearnCountdownView(
                secondsRemaining: secondsRemaining,
                dismissalSeconds: dismissalSeconds,
                deadline: dismissalDeadline
            )
            .frame(maxHeight: .infinity, alignment: .bottom)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .allowsHitTesting(false)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onHover { hovering in
            onHoverChange?(hovering)
        }
    }

    private func originalTerms(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct AutoLearnSuggestionSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Color(nsColor: .windowBackgroundColor), in: shape)
        } else if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background {
                AutoLearnSuggestionBackdrop()
                    .clipShape(shape)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct AutoLearnSuggestionBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct AutoLearnCountdownView: View {
    let secondsRemaining: Int
    let dismissalSeconds: Int
    let deadline: ContinuousClock.Instant?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion || deadline == nil || secondsRemaining == 0)) { _ in
            let remainingProgress = progress
            GeometryReader { geometry in
                Rectangle()
                    .fill(.primary.opacity(0.08))
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(.primary.opacity(0.4))
                            .frame(width: geometry.size.width * remainingProgress)
                    }
            }
        }
        .transaction { $0.animation = nil }
        .frame(height: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("自動で閉じます")
        .accessibilityValue(Text(Duration.seconds(max(0, secondsRemaining)).formatted(.units(allowed: [.seconds]))))
    }

    private var progress: CGFloat {
        AutoLearnCountdownProgress.value(secondsRemaining: secondsRemaining, dismissalSeconds: dismissalSeconds,
            deadline: deadline, reduceMotion: reduceMotion)
    }
}

enum AutoLearnCountdownProgress {
    static func value(secondsRemaining: Int, dismissalSeconds: Int, deadline: ContinuousClock.Instant?,
        reduceMotion: Bool, now: ContinuousClock.Instant = ContinuousClock().now) -> CGFloat {
        let remainingSeconds: Double
        if !reduceMotion, let deadline {
            let remaining = now.duration(to: deadline).components
            remainingSeconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        } else {
            remainingSeconds = Double(secondsRemaining)
        }
        return CGFloat(min(1, max(0, remainingSeconds / Double(max(1, dismissalSeconds)))))
    }
}
