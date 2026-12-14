import SwiftUI

/// Shared by both phones so the scale, bars, threshold, and accessibility match.
struct SoundLevelChart: View {
    let levels: [Double]
    let trigger: Double
    let currentLevel: Double
    let monitoring: Bool
    var height: CGFloat = 88
    var color: Color = Palette.mint
    var notificationPositions: [CGFloat] = []
    /// One baby-cry score (0…1) per bar, nil where none was fresh. Nil hides the cry lane.
    var cryScores: [Double?]? = nil
    var cryThreshold: Double = CryConfidenceDetector.threshold

    private var barSpacing: CGFloat { levels.count > 60 ? 1 : 4 }
    /// The cry lane shares the chart's height and time axis; a very short chart drops it.
    private var laneHeight: CGFloat {
        guard cryScores != nil, height >= 44 else { return 0 }
        return min(32, max(10, (height * 0.26).rounded()))
    }
    private static let laneGap: CGFloat = 4

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let triggerHeight = levelHeight(trigger, in: geometry.size.height)
                ZStack(alignment: .bottom) {
                    HStack(alignment: .bottom, spacing: barSpacing) {
                        ForEach(Array(levels.enumerated()), id: \.offset) { index, level in
                            let barHeight = max(3, levelHeight(level, in: geometry.size.height))
                            // The newest reading is brightest, so new sound is easy to spot.
                            Capsule()
                                .fill(color.opacity(monitoring ? (index == levels.count - 1 ? 1 : 0.65) : 0.2))
                                .overlay(alignment: .top) {
                                    if monitoring, level >= trigger {
                                        Rectangle()
                                            .fill(Palette.amber.opacity(0.8))
                                            .frame(height: max(0, barHeight - triggerHeight))
                                    }
                                }
                                .clipShape(Capsule())
                                .frame(maxWidth: .infinity)
                                .frame(height: barHeight)
                        }
                    }
                    ForEach(Array(notificationPositions.enumerated()), id: \.offset) { _, position in
                        let x = min(geometry.size.width - 8, max(8, position * geometry.size.width))
                        VStack(spacing: 2) {
                            Image(systemName: "bell.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Rectangle().fill(Palette.amber).frame(width: 1)
                        }
                        .foregroundStyle(Palette.amber)
                        .position(x: x, y: geometry.size.height / 2)
                        .accessibilityHidden(true)
                    }
                    thresholdLine(trigger, color: Palette.amber, dash: [6, 4], size: geometry.size)
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottom)
                .clipped()
            }
            .frame(height: laneHeight > 0 ? height - laneHeight - Self.laneGap : height)
            if let cryScores, laneHeight > 0 {
                cryLane(cryScores)
                    .padding(.top, Self.laneGap)
                    .frame(height: laneHeight + Self.laneGap)
            }
        }
        // Keep the accessibility frame equal to the plot, even when bars are flat.
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("soundLevelChart")
        .accessibilityLabel("Live sound level")
        .accessibilityValue("\(monitoring ? levelText(currentLevel) : "Inactive"). Trigger \(levelText(trigger)).\(cryAccessibilityText)")
    }

    /// The newest score is brightest, like the newest bar. A score at or above
    /// the classifier's alert threshold turns amber, as loud bars do.
    private func cryLane(_ scores: [Double?]) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                HStack(alignment: .bottom, spacing: barSpacing) {
                    ForEach(Array(scores.enumerated()), id: \.offset) { index, score in
                        let recent = index >= scores.count - 4
                        RoundedRectangle(cornerRadius: 1)
                            .fill((score.map { $0 >= cryThreshold } == true ? Palette.amber : Palette.rose)
                                .opacity(monitoring ? (recent ? 1 : 0.65) : 0.2))
                            .frame(maxWidth: .infinity)
                            .frame(height: score.map { max(2, CGFloat($0) * geometry.size.height) } ?? 0)
                    }
                }
                Path { path in
                    let y = min(geometry.size.height - 0.5, max(0.5, geometry.size.height * (1 - cryThreshold)))
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: geometry.size.width, y: y))
                }
                .stroke(Palette.rose.opacity(monitoring ? 0.7 : 0.4), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottom)
            .overlay(alignment: .top) {
                Rectangle().fill(.white.opacity(0.08)).frame(height: 1).offset(y: -Self.laneGap / 2 - 0.5)
            }
        }
    }

    private var cryAccessibilityText: String {
        guard monitoring, let cryScores else { return "" }
        return (cryScores.last ?? nil).map { " Cry score \(Int(($0 * 100).rounded())) percent." } ?? " Cry score unavailable."
    }

    // Bars and guides share a bottom-aligned, full microphone scale of -100…0 dBFS.
    private func levelHeight(_ level: Double, in height: CGFloat) -> CGFloat {
        let clamped = min(0, max(-100, level.isFinite ? level : -100))
        return CGFloat((clamped + 100) / 100) * height
    }

    private func thresholdLine(_ level: Double, color: Color, dash: [CGFloat], size: CGSize) -> some View {
        Path { path in
            let y = min(size.height - 0.5, max(0.5, size.height - levelHeight(level, in: size.height)))
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: size.width, y: y))
        }
        .stroke(color.opacity(monitoring ? 0.65 : 0.4), style: StrokeStyle(lineWidth: 1, dash: dash))
    }

    private func levelText(_ level: Double) -> String {
        String(format: "%.0f dBFS", level)
    }
}
