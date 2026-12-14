import SwiftUI

/// The Parent's Start near the Listener's iOS inactivity restart
/// (`AppModel.restartGateAt`): a notice says why, and Start becomes a
/// deliberate 2-second hold that names when monitoring will stop. Unlocking the
/// nursery iPhone first lifts the gate, and the ordinary Start comes back.
enum RestartGate {
    static let red = Color(red: 1, green: 0.48, blue: 0.48)

    /// Rounded down to 5 minutes, so it never reads later than it is.
    static func clock(_ date: Date) -> String {
        let rounded = Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 300).rounded(.down) * 300)
        return rounded.formatted(date: .omitted, time: .shortened)
    }
    /// The predicted time can pass with the iPhone still running: a wrong
    /// prediction is an early one, so the restart is still ahead.
    static func holdTitle(restartAt: Date, now: Date) -> String {
        restartAt <= now ? "Hold to start anyway" : "Hold to start now, until \(clock(restartAt))"
    }
}

struct RestartGateNotice: View {
    let restartAt: Date
    let now: Date
    /// Already monitoring: the restart would stop it, and an unlock postpones the restart.
    var monitoring = false

    var body: some View {
        let overdue = restartAt <= now
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.fill").font(.title3).foregroundStyle(RestartGate.red)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(overdue ? "The nursery iPhone needs unlocking. iOS may restart it at any time."
                     : "The nursery iPhone needs unlocking. iOS restarts it around \(RestartGate.clock(restartAt)).")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                Text(monitoring ? "Unlock it so monitoring doesn't stop then." : "Unlock it first, then start monitoring here.")
                    .font(.subheadline).foregroundStyle(Color(red: 1, green: 0.8, blue: 0.8))
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(RestartGate.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(RestartGate.red.opacity(0.35)))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("restartGateNotice")
    }
}

/// The battery Start gate (`AppModel.powerGate(at:)`): a notice says the
/// Listener may not last the sleep, and Start becomes a 2-second hold.
enum PowerGate {
    static let holdTitle = "Hold to start on battery"
    /// The hold names the more serious gate when both apply.
    static func holdTitle(restartAt: Date?, now: Date) -> String {
        restartAt.map { RestartGate.holdTitle(restartAt: $0, now: now) } ?? holdTitle
    }
}

struct PowerGateNotice: View {
    let readiness: ListenerPowerReadiness
    /// True on the Listener itself, which names "this iPhone".
    let listener: Bool
    /// Already monitoring on battery: plug in now, not before starting.
    var monitoring = false

    /// One paragraph, so the notice stays short enough for Start to fit on an iPhone SE.
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "battery.25percent").font(.body).foregroundStyle(Palette.amber)
                .accessibilityHidden(true)
            let title = Text((listener ? "Plug in this iPhone" : "Plug in the nursery iPhone") + (monitoring ? "." : " first."))
                .fontWeight(.semibold).foregroundStyle(.white)
            let detail = Text(readiness.gateDetail()).foregroundStyle(Color(red: 1, green: 0.87, blue: 0.69))
            Text("\(title) \(detail)")
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Palette.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.amber.opacity(0.4)))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("powerGateNotice")
    }
}

/// The Listener's battery notice on a short screen, in the activity summary's
/// one line. VoiceOver reads the full notice.
struct PowerGateLine: View {
    let readiness: ListenerPowerReadiness

    var body: some View {
        let percent = Int(((readiness.batteryLevel ?? 0) * 100).rounded())
        let empty = readiness.typicalEmptyAt.flatMap { $0 < readiness.wakeup ? ListenerPowerReadiness.clock($0) : nil }
        Label(empty.map { "Plug in first · \(percent)% · runs out ~\($0)" } ?? "Plug in first · on battery at \(percent)%",
              systemImage: "battery.25percent")
            .font(.footnote.weight(.semibold)).foregroundStyle(Palette.amber)
            .lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 28)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Plug in this iPhone first. " + readiness.gateDetail())
            .accessibilityIdentifier("powerGateNotice")
    }
}

/// A destructive action that runs only after a 2-second press. VoiceOver users
/// get it as an ordinary action, which already needs a deliberate double tap.
struct HoldToConfirmButton: View {
    let title: String
    var tint = RestartGate.red
    var duration = 2.0
    var accessibilityID = "holdToConfirm"
    let action: () -> Void
    @State private var progress: CGFloat = 0
    @State private var holding = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Text(holding ? "Keep holding…" : title)
            .font(.headline).foregroundStyle(tint)
            .multilineTextAlignment(.center)
            .lineLimit(typeSize.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.8)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(alignment: .leading) {
                GeometryReader { geometry in Rectangle().fill(tint.opacity(0.22)).frame(width: geometry.size.width * progress) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(tint.opacity(0.6)))
            .contentShape(RoundedRectangle(cornerRadius: 18))
            .onLongPressGesture(minimumDuration: duration, maximumDistance: 30) {
                holding = false; progress = 0; if isEnabled { action() }
            } onPressingChanged: { pressing in
                holding = pressing
                withAnimation(pressing ? .linear(duration: duration) : .easeOut(duration: 0.2)) { progress = pressing ? 1 : 0 }
            }
            .opacity(isEnabled ? 1 : 0.4)
            .accessibilityElement().accessibilityLabel(title).accessibilityHint("Press and hold for 2 seconds.")
            .accessibilityAddTraits(.isButton).accessibilityAction { if isEnabled { action() } }
            .accessibilityIdentifier(accessibilityID)
    }
}
