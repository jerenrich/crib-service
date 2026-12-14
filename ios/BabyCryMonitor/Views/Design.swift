import SwiftUI

enum Palette {
    static let background = Color(red: 0.047, green: 0.067, blue: 0.133)
    static let panel = Color(red: 0.106, green: 0.133, blue: 0.208)
    static let lavender = Color(red: 0.706, green: 0.698, blue: 0.929)
    static let mint = Color(red: 0.55, green: 0.86, blue: 0.76)
    static let muted = Color(red: 0.64, green: 0.73, blue: 0.79)
    static let amber = Color(red: 1, green: 0.75, blue: 0.44)
    /// The classifier's baby-cry score, apart from the lavender sound level.
    static let rose = Color(red: 0.933, green: 0.561, blue: 0.69)
}
func durationText(_ seconds: Double) -> String {
    let value = max(0, Int(seconds)); return String(format: "%02d:%02d", value / 60, value % 60)
}
func spokenDuration(_ seconds: Double) -> String {
    let value = max(0, Int(seconds))
    if value < 60 { return "\(value) sec" }
    return value % 60 == 0 ? "\(value / 60) min" : "\(value / 60) min \(value % 60) sec"
}
struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { VStack(alignment: .leading, spacing: 16) { content }.padding(22).frame(maxWidth: .infinity, alignment: .leading).background(Palette.panel, in: RoundedRectangle(cornerRadius: 24)) }
}
struct Caption: View {
    let text: String
    var body: some View { Text(text.uppercased()).font(.system(.caption, design: .rounded).weight(.semibold)).tracking(2).foregroundStyle(Palette.muted) }
}
struct StatusPill: View {
    let text: String; let active: Bool
    var body: some View { HStack(spacing: 8) { Circle().fill(active ? Palette.mint : Palette.amber).frame(width: 7, height: 7); Text(text).font(.subheadline.weight(.medium)) }.padding(.horizontal, 14).padding(.vertical, 9).background(.white.opacity(0.06), in: Capsule()).accessibilityElement(children: .combine) }
}
struct PrimaryButton: View {
    let title: String; var destructive = false; var action: () -> Void
    var body: some View { Button(action: action) { Text(title).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 18).background(destructive ? Palette.panel : Palette.mint, in: RoundedRectangle(cornerRadius: 18)).foregroundStyle(destructive ? Color.white : Palette.background) }.buttonStyle(.plain) }
}

/// A task for the other phone, presented as guidance rather than a local control.
struct NurseryMonitoringInstruction: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "iphone")
                .font(.title3).foregroundStyle(Palette.amber)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Use the nursery iPhone")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Palette.amber)
                Text("Open Crib Service and tap **Start Monitoring**.")
                    .font(.caption).foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("nurseryMonitoringInstruction")
    }
}

/// A slider over fixed stops that saves once per gesture. Dragging only updates
/// the displayed value; `commit` runs when the drag ends, or immediately for a
/// VoiceOver adjustment, so settings sync is not flooded mid-drag. The chosen stop
/// stays shown while `commit` runs; afterwards `value` (saved or not) is shown. A
/// saved value that is not a stop stays displayed until the slider is moved.
struct SteppedSlider: View {
    let title: String
    let stops: [Double]
    let value: Double
    let label: (Double) -> String
    var lowLabel: String? = nil
    var highLabel: String? = nil
    var identifier: String
    let commit: (Double) async -> Void
    @State private var draft: Int?
    @State private var saving = SliderSaveTracker()
    @State private var editing = false

    private var nearest: Int {
        stops.indices.min { abs(stops[$0] - value) < abs(stops[$1] - value) } ?? 0
    }
    private var shownIndex: Int? { draft ?? saving.index }
    private var shown: Double { shownIndex.map { stops[$0] } ?? value }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(label(shown)).monospacedDigit().foregroundStyle(.secondary)
            }.accessibilityHidden(true)
            Slider(value: Binding(get: { Double(shownIndex ?? nearest) }, set: { raw in
                let index = min(max(Int(raw.rounded()), 0), stops.count - 1)
                draft = index
                if !editing { finish() }
            }), in: 0...Double(max(stops.count - 1, 1)), step: 1) {
                Text(title)
            } onEditingChanged: { active in
                editing = active
                if !active { finish() }
            }
            .disabled(stops.count < 2)
            .accessibilityValue(label(shown))
            .accessibilityIdentifier(identifier)
            if lowLabel != nil || highLabel != nil {
                HStack {
                    Text(lowLabel ?? ""); Spacer(); Text(highLabel ?? "")
                }.font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
    }

    private func finish() {
        guard let draft else { return }
        let chosen = stops[draft]
        self.draft = nil
        guard chosen != value else { return }
        saving.begin(draft)
        Task {
            await commit(chosen)
            saving.end()
        }
    }
}

/// The stop a slider shows while saves run: the latest choice, until every save
/// has finished. An earlier save finishing, or a later one returning at once
/// because a running save will apply it, cannot snap the thumb back.
struct SliderSaveTracker {
    private(set) var index: Int?
    private var running = 0
    mutating func begin(_ index: Int) {
        running += 1; self.index = index
    }
    mutating func end() {
        running = max(running - 1, 0)
        if running == 0 { index = nil }
    }
}
