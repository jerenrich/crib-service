import Foundation

/// iOS restarts an iPhone that has not been unlocked for about 72 hours (its
/// "inactivity reboot"). Until the first unlock after that restart the iPhone
/// joins no Wi-Fi and Crib cannot run, so the Listener stays offline until
/// someone enters the passcode. The 28 Nov 2026 23:10 outage was one.
///
/// iOS exposes neither the timer nor its deadline. This tracks the unlocks Crib
/// observes and predicts the restart as the latest observed unlock plus 72 h.
/// An unlock Crib misses (it was not running) only makes the prediction early.
/// A `foreground` unlock is recorded when Crib is first opened during an
/// unlocked session Crib did not see begin, so it can be later than the real
/// unlock by however long the iPhone was already unlocked. The source is
/// logged so analysis can tell. `device_booted` logs how far the restart was
/// from the prediction.
struct InactivityRestartTracker: Codable, Equatable, Sendable {
    static let interval: TimeInterval = 72 * 60 * 60
    /// `kern.boottime` moves slightly when the wall clock is corrected after a
    /// boot. A real restart moves it by far more.
    static let bootTolerance: TimeInterval = 120

    enum UnlockSource: String, Codable, Sendable {
        /// iOS reported protected data becoming available while Crib ran.
        case observed
        /// Crib became active, which needs an unlocked iPhone. Launch-time
        /// protected-data checks are not used: data stays available for a few
        /// seconds after locking, which could count a locked iPhone.
        case foreground
        /// Placeholder after a new boot: any unlock since then came no earlier
        /// than the boot, so it is a safe lower bound until one is seen.
        case boot
    }

    private(set) var lastUnlockAt: Date?
    private(set) var lastUnlockSource: UnlockSource?
    private(set) var lastLockAt: Date?
    private(set) var bootAt: Date?
    /// Set once this process has received an iOS lock or unlock notification.
    /// From then on those notifications are complete, so `foreground` adds
    /// nothing, and it can be wrong: locking J14 with Crib open briefly reports
    /// the app active right after the lock (29 Nov 2026 08:37:12 on J14).
    /// Not stored: a new process has seen nothing yet.
    private(set) var observingLockChanges = false
    /// Set once this process has recorded an unlock. A stored unlock with no
    /// later lock may be long over: the previous process can have ended while
    /// the iPhone was unlocked and missed the lock that followed.
    /// Not stored, like `observingLockChanges`.
    private var unlockRecordedByThisProcess = false
    /// How long a new process trusts a stored unlocked session to be the
    /// current one. Within it the earlier unlock stays (Crib relaunched in the
    /// same session, say after an update). Beyond it the session has probably
    /// ended unseen, and keeping its unlock would predict hours early. Either
    /// way the error is small: early by at most this long, or late only when
    /// the iPhone had stayed unlocked for longer than this before the relaunch.
    static let storedSessionTrust: TimeInterval = 15 * 60
    private enum CodingKeys: String, CodingKey { case lastUnlockAt, lastUnlockSource, lastLockAt, bootAt }

    var predictedRestartAt: Date? { lastUnlockAt?.addingTimeInterval(Self.interval) }

    /// Whether the latest unlock Crib knows about is still the current one.
    private func inKnownUnlockedSession(at now: Date) -> Bool {
        guard let lastUnlockAt, lastUnlockSource != .boot, lastLockAt.map({ $0 < lastUnlockAt }) ?? true else { return false }
        return unlockRecordedByThisProcess || now.timeIntervalSince(lastUnlockAt) <= Self.storedSessionTrust
    }

    /// Records an unlock. Returns nil when it adds nothing: a foreground
    /// inside an unlocked session Crib already recorded.
    mutating func unlocked(at now: Date, source: UnlockSource) -> InactivityRestartEvent? {
        if source == .observed { observingLockChanges = true }
        else if observingLockChanges || inKnownUnlockedSession(at: now) { return nil }
        lastUnlockAt = now; lastUnlockSource = source; unlockRecordedByThisProcess = true
        return .unlocked(at: now, source: source, predictedRestartAt: now.addingTimeInterval(Self.interval))
    }

    /// How often Crib staying open on an iPhone without a passcode renews the unlock.
    static let activeRenewal: TimeInterval = 60 * 60

    /// Crib is on screen on an iPhone that has no passcode. iOS reports no
    /// locks or unlocks there, so the rules above would keep the first
    /// foreground forever and warn about an iPhone that is plainly in use.
    /// Crib being on screen is the one sign that such an iPhone is unlocked:
    /// opening it always counts, and staying open counts again every
    /// `activeRenewal`. Use outside Crib is invisible, so the prediction can
    /// still be early. Sent as `foreground`, which servers already accept.
    mutating func activeWithoutPasscode(at now: Date, opened: Bool) -> InactivityRestartEvent? {
        if !opened, lastUnlockSource != .boot, let lastUnlockAt,
           (0..<Self.activeRenewal).contains(now.timeIntervalSince(lastUnlockAt)) { return nil }
        lastUnlockAt = now; lastUnlockSource = .foreground; unlockRecordedByThisProcess = true
        return .active(at: now, opened: opened, predictedRestartAt: now.addingTimeInterval(Self.interval))
    }

    mutating func locked(at now: Date) -> InactivityRestartEvent {
        lastLockAt = now; observingLockChanges = true
        return .locked(at: now, predictedRestartAt: predictedRestartAt)
    }

    /// Call once per process launch with `kern.boottime`.
    mutating func launched(bootAt boot: Date?, at now: Date) -> [InactivityRestartEvent] {
        var events: [InactivityRestartEvent] = []
        if let boot {
            if let previous = bootAt, abs(boot.timeIntervalSince(previous)) > Self.bootTolerance {
                events.append(.booted(bootAt: boot, previousBootAt: previous, lastUnlockAt: lastUnlockAt,
                                      lastUnlockSource: lastUnlockSource, predictedRestartAt: predictedRestartAt))
                // Unlocks before the restart no longer count; the first one since is unseen.
                lastUnlockAt = boot; lastUnlockSource = .boot; lastLockAt = nil
            } else if bootAt == nil, lastUnlockAt == nil {
                // First run with tracking: no unlock seen, but none can predate the boot.
                lastUnlockAt = boot; lastUnlockSource = .boot
            }
            bootAt = boot
        }
        events.append(.state(at: now, bootAt: bootAt, lastUnlockAt: lastUnlockAt, lastUnlockSource: lastUnlockSource,
                             predictedRestartAt: predictedRestartAt))
        return events
    }
}

/// The tracker's state as sent in Listener heartbeats.
struct InactivityRestartReport: Codable, Equatable, Sendable {
    let lastUnlockAt: Date
    let lastUnlockSource: InactivityRestartTracker.UnlockSource
    let bootAt: Date?
}

extension InactivityRestartTracker {
    var report: InactivityRestartReport? {
        guard let lastUnlockAt, let lastUnlockSource else { return nil }
        return InactivityRestartReport(lastUnlockAt: lastUnlockAt, lastUnlockSource: lastUnlockSource, bootAt: bootAt)
    }
}

enum InactivityRestartEvent: Equatable, Sendable {
    case unlocked(at: Date, source: InactivityRestartTracker.UnlockSource, predictedRestartAt: Date)
    case locked(at: Date, predictedRestartAt: Date?)
    /// Crib was opened (or is still open) on an iPhone with no passcode.
    case active(at: Date, opened: Bool, predictedRestartAt: Date)
    case booted(bootAt: Date, previousBootAt: Date?, lastUnlockAt: Date?,
                lastUnlockSource: InactivityRestartTracker.UnlockSource?, predictedRestartAt: Date?)
    case state(at: Date, bootAt: Date?, lastUnlockAt: Date?,
               lastUnlockSource: InactivityRestartTracker.UnlockSource?, predictedRestartAt: Date?)

    private static let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static func time(_ date: Date?) -> String { date.map { $0.formatted(style) } ?? "unknown" }
    private static func seconds(_ interval: TimeInterval) -> String { String(Int(interval.rounded())) }

    /// One diagnostics line. Contains only timestamps and fixed tokens.
    var logLine: String {
        switch self {
        case let .unlocked(at, source, predicted):
            return "device_unlocked source=\(source.rawValue) predicted_restart_at=\(Self.time(predicted))"
                + " remaining_s=\(Self.seconds(predicted.timeIntervalSince(at)))"
        case let .locked(at, predicted):
            return "device_locked predicted_restart_at=\(Self.time(predicted))"
                + (predicted.map { " remaining_s=\(Self.seconds($0.timeIntervalSince(at)))" } ?? "")
        case let .active(_, opened, predicted):
            return "device_active passcode=none opened=\(opened ? 1 : 0) predicted_restart_at=\(Self.time(predicted))"
        case let .booted(boot, previous, unlock, source, predicted):
            // Positive error: the restart came after the predicted time.
            return "device_booted boot_at=\(Self.time(boot)) previous_boot_at=\(Self.time(previous))"
                + " last_unlock_at=\(Self.time(unlock)) last_unlock_source=\(source?.rawValue ?? "unknown")"
                + " predicted_restart_at=\(Self.time(predicted))"
                + (predicted.map { " prediction_error_s=\(Self.seconds(boot.timeIntervalSince($0)))" } ?? "")
        case let .state(at, boot, unlock, source, predicted):
            return "inactivity_restart_state boot_at=\(Self.time(boot)) last_unlock_at=\(Self.time(unlock))"
                + " last_unlock_source=\(source?.rawValue ?? "unknown") predicted_restart_at=\(Self.time(predicted))"
                + (predicted.map { " remaining_s=\(Self.seconds($0.timeIntervalSince(at)))" } ?? "")
        }
    }
}
