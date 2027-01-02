import Foundation

/// The app publishes alarm state; the extension can record an early snooze end
/// in the snapshot. Each process appends only to its own attempt journal.
enum AlarmShared {
    static let appGroup = "group.com.jordanerenrich.cribservice"
    /// Under Library so the files can be collected from a device for diagnosis.
    static var directory: URL? {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("Library/Application Support/Alarms", isDirectory: true) else { return nil }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A one-byte file with complete protection: readable only while the device is
    /// unlocked. The extension cannot ask UIKit, so it reads this to record lock state.
    private static let lockProbeName = "lock-probe"
    /// Preserve write errors so diagnostics can distinguish a failed write from a
    /// probe that has not been created yet. Never fall back to an unprotected file.
    static func writeLockProbe(to directory: URL? = directory) throws {
        guard let url = directory?.appendingPathComponent(lockProbeName),
              !FileManager.default.fileExists(atPath: url.path) else { return }
        try Data([1]).write(to: url, options: [.atomic, .completeFileProtection])
    }
    /// `nil` until the app has successfully written the probe.
    static func protectedDataAvailable(in directory: URL? = directory) -> Bool? {
        guard let url = directory?.appendingPathComponent(lockProbeName),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (try? Data(contentsOf: url)) != nil
    }
}

enum AlarmMethod: String, Codable, Sendable { case app, `extension` }

/// What the extension needs to apply the app's push-only fallback rules.
struct AlarmSnapshot: Codable, Equatable, Sendable {
    var enabled: Bool
    var extensionEnabled: Bool
    var acknowledgementPending: Bool
    var localMutedUntil: Date?
    var stoppedBefore: Date?
    var evidence: SilentCryAlarmRequest.ServerEvidence?
    var snoozeDuration: Double
    var publishedAt: Date
    /// Consumed journal Stops are governed by the app snapshot, including early Resume.
    var handledExtensionStopKeys: [String]? = nil
    /// When the last local Snooze reached the service. Missing from older snapshots.
    var acknowledgementsSyncedAt: Date? = nil

    /// Why the extension had no snapshot, recorded with its `no_snapshot` rejection.
    enum Issue: String, Error { case appGroupUnavailable = "app_group_unavailable", missing, unreadable, undecodable }

    private enum WriteFailure: Error { case busy, lockUnavailable(Int32) }
    private static let processLock = NSLock()
    private static let filename = "alarm-snapshot.json"

    static func read(from directory: URL? = AlarmShared.directory) -> Result<AlarmSnapshot, Issue> {
        guard let url = directory?.appendingPathComponent(filename) else { return .failure(.appGroupUnavailable) }
        guard FileManager.default.fileExists(atPath: url.path) else { return .failure(.missing) }
        // Unreadable before the first unlock after a restart.
        guard let data = try? Data(contentsOf: url) else { return .failure(.unreadable) }
        guard let snapshot = try? JSONDecoder().decode(Self.self, from: data) else { return .failure(.undecodable) }
        return .success(snapshot)
    }

    static func load(from directory: URL? = AlarmShared.directory) -> AlarmSnapshot? { try? read(from: directory).get() }

    /// The server state is applied only when observed after the push was created.
    func evidenceApplies(to request: SilentCryAlarmRequest) -> Bool {
        evidence.map { $0.observedAt >= request.createdAt } ?? false
    }

    /// A Stop executed in the extension must suppress subsequent pushes even
    /// before the main app consumes its journal and publishes a new snapshot.
    func stopRejection(for request: SilentCryAlarmRequest, attempts: [AlarmAttempt], now: Date) -> SilentCryAlarmRequest.Rejection? {
        for stop in attempts where stop.outcome == .stopped && !(handledExtensionStopKeys ?? []).contains(stop.key) {
            if stop.isTest {
                if request.isTest, request.eventID == stop.eventID { return .irrelevant }
            } else if !request.isTest {
                if now < stop.startedAt.addingTimeInterval(snoozeDuration) { return .locallyMuted }
                if request.createdAt <= stop.startedAt { return .stopped }
            }
        }
        return nil
    }

    @discardableResult
    func save(to directory: URL? = AlarmShared.directory) throws -> Self {
        guard let directory else { return self }
        let url = directory.appendingPathComponent(Self.filename)
        return try Self.withWriteLock(on: url) {
            var snapshot = self
            // Republishing app settings must not restore a snooze the extension
            // already cleared. A new or pending acknowledgement is a different snooze.
            if localMutedUntil != nil, Self.load(from: directory)?.clearedSnooze(stoppedBefore: stoppedBefore,
                acknowledgementsSyncedAt: acknowledgementsSyncedAt, acknowledgementPending: acknowledgementPending) == true {
                snapshot.localMutedUntil = nil
            }
            try snapshot.write(to: url)
            return snapshot
        }
    }

    func clearedSnooze(stoppedBefore: Date?, acknowledgementsSyncedAt: Date?, acknowledgementPending: Bool) -> Bool {
        guard !self.acknowledgementPending, localMutedUntil == nil, !acknowledgementPending,
              let stoppedBefore, let acknowledgementsSyncedAt else { return false }
        return self.stoppedBefore == stoppedBefore && self.acknowledgementsSyncedAt == acknowledgementsSyncedAt
    }

    @discardableResult
    static func clearEndedSnooze(for request: SilentCryAlarmRequest, matching expected: Self,
                                 now: Date, in directory: URL? = AlarmShared.directory) throws -> Bool {
        guard let directory, !expected.acknowledgementPending, let until = expected.localMutedUntil, until > now,
              request.endedSnooze(until: until, from: expected.stoppedBefore,
                  syncedAt: expected.acknowledgementsSyncedAt, evidence: expected.evidence) else { return false }
        let url = directory.appendingPathComponent(filename)
        return try withWriteLock(on: url) {
            guard var saved = load(from: directory), saved == expected else { return false }
            saved.localMutedUntil = nil
            try saved.write(to: url)
            return true
        }
    }

    private func write(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    private static func withWriteLock<T>(on url: URL, _ body: () throws -> T) throws -> T {
        try processLock.withLock {
            let descriptor = open(url.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw WriteFailure.lockUnavailable(errno) }
            defer { close(descriptor) }
            for _ in 0..<20 {
                if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                    defer { flock(descriptor, LOCK_UN) }
                    return try body()
                }
                usleep(5_000)
            }
            throw WriteFailure.busy
        }
    }

    func ineligibilityReason(for request: SilentCryAlarmRequest, now: Date) -> SilentCryAlarmRequest.Rejection? {
        guard extensionEnabled else { return .methodDisabled }
        return request.fallbackIneligibilityReason(enabled: enabled, acknowledgementPending: acknowledgementPending,
            localMutedUntil: localMutedUntil, stoppedBefore: stoppedBefore,
            syncedAt: acknowledgementsSyncedAt, evidence: evidence, now: now)
    }
}

/// One alarm attempt by either method, with the conditions it ran under, so
/// delays can be compared across charging, lock and app states.
struct AlarmAttempt: Codable, Equatable, Sendable {
    /// `timedOut`: the extension released the notification at its cut-off before the
    /// attempt finished. A later entry for the same event carries the real outcome,
    /// with reason `after_cutoff`, if iOS let the extension finish.
    enum Outcome: String, Codable, Sendable { case scheduled, duplicate, rejected, failed, stopped, timedOut = "timed_out" }
    struct Conditions: Codable, Equatable, Sendable {
        var charging: Bool?
        var batteryLevel: Double?
        var lowPower: Bool
        var appActive: Bool?
        var protectedDataAvailable: Bool?
    }
    var method: AlarmMethod
    var outcome: Outcome
    var reason: String?
    var eventID: UUID?
    var episodeID: UUID?
    var isTest: Bool
    /// Markers present in the push: `wake` (content-available) and `extension` (mutable-content).
    var flags: [String]
    var pushCreatedAt: Date?
    var startedAt: Date
    var finishedAt: Date
    var alarmAt: Date?
    var conditions: Conditions
    /// Local-only context, e.g. why there was no snapshot or a scheduling error's domain and code.
    var detail: String?
    /// Extension only: how old the app's published state was, and whether its server state was applied.
    var snapshotAgeMS: Int?
    var evidenceApplied: Bool?

    /// Cross-device: the push time comes from the service clock.
    var pushToStartMS: Int? { pushCreatedAt.map { Int(startedAt.timeIntervalSince($0) * 1000) } }
    var handlerMS: Int { Int(finishedAt.timeIntervalSince(startedAt) * 1000) }
    var pushToAlarmMS: Int? { pushCreatedAt.flatMap { created in alarmAt.map { Int($0.timeIntervalSince(created) * 1000) } } }

    /// Identifies an entry across journal rewrites, so each is merged exactly once.
    var key: String {
        "\(method.rawValue)|\(outcome.rawValue)|\(episodeID?.uuidString ?? "-")|\(startedAt.timeIntervalSince1970)|\(finishedAt.timeIntervalSince1970)"
    }

    static func flags(in payload: [AnyHashable: Any]) -> [String] {
        let aps = payload["aps"] as? [AnyHashable: Any]
        return (aps?["content-available"] as? Int == 1 ? ["wake"] : []) + (aps?["mutable-content"] as? Int == 1 ? ["extension"] : [])
    }
}

/// A bounded JSON-lines journal written by exactly one process. Appends are
/// serialized within the process and, with a file lock, across its instances.
struct AlarmJournal: Sendable {
    static let capacity = 200
    let url: URL
    private static let processLock = NSLock()

    enum Failure: Error { case unreadable, busy, lockUnavailable(Int32) }

    static func forMethod(_ method: AlarmMethod, directory: URL? = AlarmShared.directory) -> AlarmJournal? {
        directory.map { AlarmJournal(url: $0.appendingPathComponent("alarm-attempts-\(method.rawValue).jsonl")) }
    }

    func read() -> [AlarmAttempt] { (try? entries()) ?? [] }

    /// Throws only when an existing journal cannot be read.
    func entries() throws -> [AlarmAttempt] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw Failure.unreadable }
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { try? decoder.decode(AlarmAttempt.self, from: Data($0.utf8)) }
    }

    func append(_ attempt: AlarmAttempt) throws {
        try Self.processLock.withLock {
            let descriptor = open(url.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw Failure.lockUnavailable(errno) }
            defer { close(descriptor) }
            // Never wait indefinitely: a suspended holder must not stall the
            // extension, which writes its cut-off entry on the main queue.
            var locked = false
            for _ in 0..<20 {
                if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { locked = true; break }
                usleep(5_000)
            }
            guard locked else { throw Failure.busy }
            defer { flock(descriptor, LOCK_UN) }
            // An unreadable journal is left alone rather than replaced by one entry.
            let entries = Array((try entries() + [attempt]).suffix(Self.capacity))
            let encoder = JSONEncoder()
            let lines = entries.compactMap { try? encoder.encode($0) }.compactMap { String(data: $0, encoding: .utf8) }
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// The currently scheduled alarm's notification identity must advance when an
/// episode re-arms after Snooze. Old journal entries cannot replace a newer alarm.
struct SilentAlarmRecord: Codable, Equatable {
    let episodeID: UUID
    let eventID: UUID
    let snoozeDuration: Double
    let scheduledAt: Date
    var isTest: Bool? = nil
    var alarmAt: Date? = nil

    static func merging(_ attempt: AlarmAttempt, into records: [Self], snoozeDuration: Double) -> [Self] {
        guard attempt.outcome == .scheduled, let episodeID = attempt.episodeID, let eventID = attempt.eventID else { return records }
        if let current = records.first(where: { $0.episodeID == episodeID }), current.scheduledAt > attempt.finishedAt { return records }
        let record = Self(episodeID: episodeID, eventID: eventID, snoozeDuration: snoozeDuration,
                          scheduledAt: attempt.finishedAt, isTest: attempt.isTest ? true : nil, alarmAt: attempt.alarmAt)
        return Array((records.filter { $0.episodeID != episodeID } + [record]).suffix(64))
    }
}

/// The AlarmKit alarm has a single button, and for a real alert it snoozes every
/// alert for the chosen duration. Say so, so a half-asleep tap is understood.
enum AlarmStopButton {
    static func title(isTest: Bool, snoozeDuration: TimeInterval) -> String {
        guard !isTest else { return "Stop test" }
        return "Snooze \(max(1, Int((snoozeDuration / 60).rounded()))) min"
    }
    static func systemImageName(isTest: Bool) -> String { isTest ? "stop.circle" : "zzz" }
}
