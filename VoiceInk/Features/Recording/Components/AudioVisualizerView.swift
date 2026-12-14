import SwiftUI

struct AudioVisualizer: View {
    let audioMeterProvider: () -> AudioMeter
    let color: Color
    let isActive: Bool

    private let barCount = 15
    private let barWidth: CGFloat = 3
    private let barSpacing: CGFloat = 2
    private let minHeight: CGFloat = 4
    private let maxHeight: CGFloat = 28

    private let phases: [Double]

    init(audioMeterProvider: @escaping () -> AudioMeter, color: Color, isActive: Bool) {
        self.audioMeterProvider = audioMeterProvider
        self.color = color
        self.isActive = isActive
        self.phases = (0..<barCount).map { Double($0) * 0.4 }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.016)) { context in
            let audioMeter = audioMeterProvider()

            HStack(spacing: barSpacing) {
                ForEach(0..<barCount, id: \.self) { index in
                    RoundedRectangle(cornerRadius: barWidth / 2)
                        .fill(color.opacity(0.85))
                        .frame(
                            width: barWidth,
                            height: barHeight(
                                for: index,
                                at: context.date,
                                audioMeter: audioMeter
                            )
                        )
                }
            }
        }
    }

    private func barHeight(for index: Int, at date: Date, audioMeter: AudioMeter) -> CGFloat {
        guard isActive else { return minHeight }

        let time = date.timeIntervalSince1970
        let amplitude = max(0, min(1, pow(audioMeter.averagePower, 0.7)))  // boosted for visibility
        let wave = sin(time * 8 + phases[index]) * 0.5 + 0.5
        let centerDistance = abs(Double(index) - Double(barCount) / 2) / Double(barCount / 2)
        let centerBoost = 1.0 - (centerDistance * 0.4)

        return max(minHeight, minHeight + CGFloat(amplitude * wave * centerBoost) * (maxHeight - minHeight))
    }
}

// Flat bars shown when the recorder is idle (no audio input)
struct StaticVisualizer: View {
    private let barCount = 15
    private let barWidth: CGFloat = 3
    private let barHeight: CGFloat = 4
    private let barSpacing: CGFloat = 2
    let color: Color

    var body: some View {
        HStack(spacing: barSpacing) {
            ForEach(0..<barCount, id: \.self) { _ in
                RoundedRectangle(cornerRadius: barWidth / 2)
                    .fill(color.opacity(0.5))
                    .frame(width: barWidth, height: barHeight)
            }
        }
    }
}

// MARK: - Processing Status Display

struct ProcessingStatusDisplay: View {
    enum Mode {
        case transcribing
        case enhancing
    }

    let mode: Mode
    let color: Color
    var progress: TranscriptionProgress? = nil
    var compact: Bool = false

    private var label: LocalizedStringKey {
        switch mode {
        case .transcribing: return "Transcribing"
        case .enhancing: return "Enhancing"
        }
    }

    private var animationSpeed: Double {
        switch mode {
        case .transcribing: return 0.18
        case .enhancing: return 0.22
        }
    }

    private func progressHeader(for progress: TranscriptionProgress) -> String {
        let percent = "\(progress.percentCompleted)%"
        let eta = compact ? progress.formattedRemainingCompact : progress.formattedRemainingShort
        if let eta {
            return compact ? "\(percent) · \(eta)" : "\(percent) ・ \(eta)"
        }
        return percent
    }

    var body: some View {
        if mode == .transcribing, let progress, progress.isLongAudio {
            VStack(alignment: .trailing, spacing: 4) {
                Text(progressHeader(for: progress))
                    .foregroundColor(color)
                    .font(.system(size: compact ? 10 : 11, weight: .medium).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                GeometryReader { proxy in
                    let fillWidth = max(4, proxy.size.width * progress.fractionCompleted)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(color.opacity(0.22))
                        Capsule()
                            .fill(color.opacity(0.9))
                            .frame(width: min(proxy.size.width, fillWidth))
                    }
                }
                .frame(width: compact ? 76 : 132, height: 3.5)
                .animation(.easeOut(duration: 0.25), value: progress.fractionCompleted)
            }
            .frame(height: 28)
        } else {
            VStack(spacing: 4) {
                Text(label)
                    .foregroundColor(color)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)

                ProgressAnimation(color: color, animationSpeed: animationSpeed)
            }
            .frame(height: 28)  // matches AudioVisualizer maxHeight to prevent layout shift
        }
    }
}
