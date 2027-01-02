import Foundation

/// Will the Listener's battery hold 20% to the end of the sleep it is starting
/// for? A planning estimate, not measured device runtime.
///
/// The sleep depends on the local start time. From 17:00 to 07:00 it is the
/// night, ending at the next 07:00. From 07:00 to 17:00 it is a nap, assumed to
/// last 2 hours; so is a start under 2 hours before 07:00, which a sleep then
/// will outlast. The estimate is cautious on purpose: J14 drained 6.1–7.7%/h
/// on battery with its microphone on (Nov–Dec 2026, monitoring and Standby
/// alike), and its battery died at 03:20 on 14 Dec after starting at 30% at
/// 22:12. A Start that this marks `lowUntilWakeup` becomes a deliberate hold.
struct ListenerPowerReadiness {
    enum State: Equatable { case connected, onBattery, lowUntilWakeup, unavailable }
    enum Sleep: Equatable { case night, nap }
    /// Battery to keep at the end of the sleep.
    static let reserve = 0.20
    /// Above the worst drain measured on the Listener (7.7%/h).
    static let estimatedDrainPerHour = 0.08
    /// The drain usually measured, for saying when the battery typically runs out.
    static let typicalDrainPerHour = 0.065
    /// iOS reports the level in 5% steps, so a reading can be up to 5% high.
    static let gaugeMargin = 0.05
    static let nightStartHour = 17
    static let wakeupHour = 7
    static let napDuration: TimeInterval = 2 * 3600

    let state: State
    let sleep: Sleep
    /// When the sleep is expected to end: 07:00, or 2 hours after a daytime start.
    let wakeup: Date
    let batteryLevel: Double?
    /// Cautious level at `wakeup`, including the gauge margin.
    let projectedBatteryLevel: Double?
    /// When the cautious estimate falls below the reserve.
    let belowReserveAt: Date?
    /// When the battery typically runs out at the usual drain.
    let typicalEmptyAt: Date?
    var needsPower: Bool { state == .lowUntilWakeup }

    init(batteryLevel: Double?, powerConnected: Bool?, fresh: Bool, now: Date, calendar: Calendar = .current) {
        let hour = calendar.component(.hour, from: now)
        // Use calendar arithmetic for the next local 07:00, including DST days.
        let seven = calendar.nextDate(after: now, matching: DateComponents(hour: Self.wakeupHour, minute: 0, second: 0),
                                      matchingPolicy: .nextTime, repeatedTimePolicy: .first)!
        let napEnd = now.addingTimeInterval(Self.napDuration)
        sleep = (Self.wakeupHour..<Self.nightStartHour).contains(hour) || seven < napEnd ? .nap : .night
        wakeup = sleep == .nap ? napEnd : seven
        let level = batteryLevel.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
        self.batteryLevel = level
        let hoursRemaining = wakeup.timeIntervalSince(now) / 3600
        projectedBatteryLevel = level.map { $0 - Self.gaugeMargin - hoursRemaining * Self.estimatedDrainPerHour }
        belowReserveAt = level.map { now.addingTimeInterval(max(0, $0 - Self.gaugeMargin - Self.reserve) / Self.estimatedDrainPerHour * 3600) }
        typicalEmptyAt = level.map { now.addingTimeInterval($0 / Self.typicalDrainPerHour * 3600) }
        guard fresh else { state = .unavailable; return }
        if powerConnected == true { state = .connected; return }
        guard powerConnected == false, let projected = projectedBatteryLevel else { state = .unavailable; return }
        // UIDevice reports Float values; tolerate their rounding at the boundary.
        state = projected + 1e-7 < Self.reserve ? .lowUntilWakeup : .onBattery
    }

    private var sleepEnd: String { sleep == .nap ? "the end of a 2-hour nap" : "7:00 am" }
    var title: String {
        switch state {
        case .connected: "Listener connected to power"
        case .onBattery: "Listener on battery · \(percentage)%"
        case .lowUntilWakeup: "Connect Listener power · Estimated below 20% by \(sleepEnd)"
        case .unavailable: "Listener battery status unavailable"
        }
    }
    var detail: String {
        switch state {
        case .connected: "External power is connected."
        case .onBattery: "Estimated \(projectedPercentage)% at \(sleepEnd)."
        case .lowUntilWakeup: "\(percentage)% now; estimated \(projectedPercentage)% at \(sleepEnd). Connect power."
        case .unavailable: "Refresh Listener status for current power and battery information."
        }
    }
    /// The Start gate's explanation, e.g. "On battery at 30%. It could drop
    /// below 20% by 10:45 pm and typically runs out around 2:45 am."
    /// Already under the reserve, it says when the battery typically runs out.
    func gateDetail(calendar: Calendar = .current) -> String {
        guard let level = batteryLevel, let below = belowReserveAt else { return "On battery at \(percentage)%." }
        let empty = typicalEmptyAt.flatMap { $0 < wakeup ? Self.clock($0, calendar) : nil }
        if level - Self.gaugeMargin <= Self.reserve + 1e-7 {
            return "On battery at \(percentage)%." + (empty.map { " It typically runs out around \($0)." }
                ?? " It may not keep 20% until \(sleepEnd).")
        }
        return "On battery at \(percentage)%. It could drop below 20% by \(Self.clock(below, calendar))"
            + (empty.map { " and typically runs out around \($0)" } ?? "") + "."
    }
    /// Rounded down to 5 minutes, so it never reads later than it is.
    static func clock(_ date: Date, _ calendar: Calendar = .current) -> String {
        let rounded = Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 300).rounded(.down) * 300)
        let style = Date.FormatStyle(date: .omitted, time: .shortened, timeZone: calendar.timeZone)
        return rounded.formatted(style)
    }
    private var percentage: Int { Int(((batteryLevel ?? 0) * 100).rounded()) }
    private var projectedPercentage: Int { Int(max(0, projectedBatteryLevel ?? 0) * 100 + 1e-5) }
}
