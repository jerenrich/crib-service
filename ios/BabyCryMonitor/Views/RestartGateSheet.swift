import SwiftUI

/// Asked instead of a remote Start or Resume when the Listener's iOS inactivity
/// restart is under 18 hours away. The safe choice finishes the job (monitoring
/// resumes by itself when the nursery iPhone is unlocked); overriding takes a
/// deliberate 2-second hold, so it can't be tapped through by habit.
struct RestartGateSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let prompt: AppModel.RestartGatePrompt

    var body: some View {
        let clock = Self.clock(prompt.restartAt), armed = model.resumeOnUnlock != nil
        // The predicted time can pass with the iPhone still running: a wrong
        // prediction is an early one, so the restart is still ahead.
        let overdue = prompt.restartAt <= model.now
        VStack(alignment: .leading, spacing: 14) {
            Text(armed ? "Waiting for the nursery iPhone" : overdue ? "The nursery iPhone may restart at any time" : "The nursery iPhone restarts around \(clock)")
                .font(.title3.weight(.semibold))
            Text(armed ? "Monitoring resumes as soon as someone unlocks it with Face ID or its passcode, within the hour it was requested."
                 : overdue ? "iOS restarts it once it hasn’t been unlocked for about 3 days. Crib expected that around \(clock), so it could happen at any moment. Monitoring stops then and stays off until someone unlocks it."
                 : "\(Self.remaining(until: prompt.restartAt, now: model.now)) iOS restarts it because it hasn’t been unlocked for nearly 3 days. Monitoring stops then and stays off until someone unlocks it.")
                .foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
            if armed {
                Button { Task { await model.cancelResumeOnUnlock() } } label: { label("Stop waiting", filled: false) }
                    .accessibilityIdentifier("restartGateStopWaiting")
            } else {
                Button { Task { await model.armResumeOnUnlock() } } label: { label("Resume when it’s unlocked", filled: true) }
                    .accessibilityIdentifier("restartGateResumeOnUnlock")
            }
            HoldToConfirmButton(title: overdue ? "Hold to resume anyway" : "Hold to resume until \(clock)") {
                model.restartGatePrompt = nil
                Task { await model.requestMonitoring(true, ignoringRestartGate: true) }
            }
            Button("Cancel") { dismiss() }.frame(maxWidth: .infinity, minHeight: 44).foregroundStyle(Palette.muted)
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Palette.background).foregroundStyle(.white)
        .presentationDetents([.medium, .large]).presentationBackground(Palette.background)
    }

    private func label(_ title: String, filled: Bool) -> some View {
        Text(title).font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(filled ? Palette.background : Palette.lavender)
            .background(filled ? Palette.lavender : .clear, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.lavender.opacity(filled ? 0 : 0.5)))
    }
    /// Rounded down to 5 minutes, so it never reads later than it is.
    static func clock(_ date: Date) -> String {
        let rounded = Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 300).rounded(.down) * 300)
        return rounded.formatted(date: .omitted, time: .shortened)
    }
    static func remaining(until date: Date, now: Date) -> String {
        let minutes = Int(date.timeIntervalSince(now) / 60)
        guard minutes > 0 else { return "That’s due now." }
        return minutes < 60 ? "That’s in \(minutes) min." : "That’s in \(minutes / 60) h \(minutes % 60) min."
    }
}

/// A destructive action that runs only after a 2-second press. VoiceOver users
/// get it as an ordinary action, which already needs a deliberate double tap.
struct HoldToConfirmButton: View {
    let title: String
    var duration = 2.0
    let action: () -> Void
    @State private var progress: CGFloat = 0
    @State private var holding = false
    private let red = Color(red: 1, green: 0.48, blue: 0.48)

    var body: some View {
        Text(holding ? "Keep holding…" : title)
            .font(.body.weight(.semibold)).foregroundStyle(red)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(alignment: .leading) {
                GeometryReader { geometry in Rectangle().fill(red.opacity(0.22)).frame(width: geometry.size.width * progress) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(red.opacity(0.6)))
            .contentShape(RoundedRectangle(cornerRadius: 14))
            .onLongPressGesture(minimumDuration: duration, maximumDistance: 30) {
                holding = false; progress = 0; action()
            } onPressingChanged: { pressing in
                holding = pressing
                withAnimation(pressing ? .linear(duration: duration) : .easeOut(duration: 0.2)) { progress = pressing ? 1 : 0 }
            }
            .accessibilityElement().accessibilityLabel(title).accessibilityHint("Press and hold for 2 seconds.")
            .accessibilityAddTraits(.isButton).accessibilityAction { action() }
            .accessibilityIdentifier("restartGateHoldToResume")
    }
}
