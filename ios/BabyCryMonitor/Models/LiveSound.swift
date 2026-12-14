import Foundation

/// The same 120 quarter-second RMS readings displayed by the nursery chart.
/// This transient frame is never included in persisted history or alert payloads.
public struct SoundLevelFrame: Codable, Equatable, Sendable {
    public static let barCount = 120
    public static let windowDuration: TimeInterval = 30
    public var type = "levels"
    public var sampledAt: TimeInterval
    public var levels: [Double]
    public var threshold: Double
    public var state: CryState
    public var episodeStartedAt: TimeInterval?
    public var alertDuration: TimeInterval
    public var requestID: String?
    /// Recent challenges from both caregivers, echoed together in one reading.
    public var requestIDs: [String]?
    /// Unix timestamps of alert notifications created within the visible chart window.
    public var notificationTimes: [TimeInterval]?
    /// The baby-cry score (0…1) that was current at each reading in `levels`,
    /// nil where none was fresh. Absent from older Listeners.
    public var cryScores: [Double?]? = nil

    public var isValid: Bool {
        type == "levels" && sampledAt.isFinite && (0...32_503_680_000).contains(sampledAt) && levels.count == Self.barCount
        && levels.allSatisfy { $0.isFinite && (-100...0).contains($0) }
        && threshold.isFinite && (-60 ... -10).contains(threshold)
        && alertDuration.isFinite && (5...3600).contains(alertDuration)
        && (notificationTimes?.count ?? 0) <= 32
        && (notificationTimes ?? []).allSatisfy { $0.isFinite && $0 >= sampledAt - Self.windowDuration && $0 <= sampledAt }
        && (episodeStartedAt.map { $0.isFinite && $0 >= 0 && $0 <= sampledAt } ?? true)
        && (requestID.map { UUID(uuidString: $0) != nil } ?? true)
        && (requestIDs?.count ?? 0) <= 16
        && (requestIDs ?? []).allSatisfy { UUID(uuidString: $0) != nil }
        && (cryScores.map { scores in
            scores.count == Self.barCount && scores.allSatisfy { $0.map { $0.isFinite && (0...1).contains($0) } ?? true }
        } ?? true)
    }
    public var episodeDuration: TimeInterval? { episodeStartedAt.map { max(0, sampledAt - $0) } }

    /// The Worker's per-message limit, in bytes (the JSON is ASCII). It closes
    /// the socket on a larger message.
    public static let maximumRelayBytes = 4096
    /// JSON for the relay, within the Worker's limit. A frame that is too big
    /// first has its levels rounded to 0.01 dB, finer than either phone shows,
    /// so the Parent keeps its cry lane; only then is the optional lane dropped.
    /// Nil if it still doesn't fit.
    public func relayData() -> Data? {
        let encoder = JSONEncoder()
        var frame = self
        for shrink in 0...2 {
            if shrink == 1 { frame.levels = levels.map { ($0 * 100).rounded() / 100 } }
            if shrink == 2 { guard frame.cryScores != nil else { return nil }; frame.cryScores = nil }
            guard let data = try? encoder.encode(frame) else { return nil }
            if data.count <= Self.maximumRelayBytes { return data }
        }
        return nil
    }
}

/// The classifier's baby-cry score beside each chart reading, so the cry lane
/// lines up with the sound bars without mapping the model's clock onto wall
/// time. Each reading takes the latest score received no more than
/// `maximumAge` before it. Presentation only: detection never reads this.
public struct CryScoreTrack: Sendable, Equatable {
    public static let maximumAge: TimeInterval = 3
    public private(set) var scores: [Double?] = Array(repeating: nil, count: SoundLevelFrame.barCount)
    private var latest: Double?
    private var latestAt: Date?
    /// The current capture, once seen: late results from an earlier one are not shown.
    private var captureID: UUID?
    public init() {}
    /// A fixed history ending at the newest reading, for UI tests.
    init(scores: [Double?]) {
        self.scores = Array((Array(repeating: nil, count: SoundLevelFrame.barCount) + scores).suffix(SoundLevelFrame.barCount))
    }

    /// The score beside the newest reading.
    public var current: Double? { scores.last ?? nil }

    mutating func receive(_ event: SoundClassificationEvent, at now: Date) {
        switch event {
        case .result(let score):
            // The callback stamp is always fresh; bound the audio's own capture
            // time too, as the detector does, so a lagging reply is not "now".
            let capturedEnd = score.audioWindowEndAt ?? score.windowEnd
            guard captureID.map({ score.captureID == $0 }) ?? true,
                  score.confidence.isFinite, (0...1).contains(score.confidence),
                  (-1...Self.maximumAge).contains(now.timeIntervalSince(score.observedAt)),
                  (-1...Self.maximumAge).contains(now.timeIntervalSince(capturedEnd)) else { return }
            // Two decimals are all the chart can show and keep frames small.
            // Round down, so a score below the alert threshold never reads as at it.
            // The epsilon keeps an exact 0.29 (28.999… after scaling) at 29%.
            latest = (score.confidence * 100 + 1e-9).rounded(.down) / 100; latestAt = now
        case .started(let id, _, _, _, _):
            captureID = id
            latest = nil; latestAt = nil
        case .stopped, .unavailable, .droppedEvents:
            // A new or lost capture must not lend its last score to later sound.
            latest = nil; latestAt = nil
        case .droppedBuffers, .unmappedResult:
            break
        }
    }

    mutating func append(readingAt time: Date) {
        let fresh = latestAt.map { (-1...Self.maximumAge).contains(time.timeIntervalSince($0)) } ?? false
        scores.append(fresh ? latest : nil)
        scores.removeFirst(scores.count - SoundLevelFrame.barCount)
    }

    /// Clears the lane with the meter. The capture itself carries on.
    mutating func reset() { let id = captureID; self = CryScoreTrack(); captureID = id }
}

/// A Parent-issued challenge bounds end-to-end age without requiring the two
/// phones' clocks to agree. Delayed TCP packets cannot revive an old chart.
public struct LiveSoundRequests: Sendable {
    private var issued: [String: Date] = [:]
    public init() {}
    public mutating func issue(at now: Date) -> String {
        let id = UUID().uuidString.lowercased(); include(id, at: now)
        return id
    }
    public mutating func include(_ id: String, at now: Date) {
        issued = issued.filter { (0..<3).contains(now.timeIntervalSince($0.value)) }
        guard UUID(uuidString: id) != nil else { return }
        // Receiving a duplicate never extends that challenge's lifetime.
        issued[id] = issued[id] ?? now
        if issued.count > 16, let oldest = issued.min(by: { $0.value < $1.value })?.key { issued.removeValue(forKey: oldest) }
    }
    public func activeIDs(at now: Date) -> [String] {
        issued.filter { (0..<3).contains(now.timeIntervalSince($0.value)) }.keys.sorted()
    }
    public func accepts(_ frame: SoundLevelFrame, at now: Date) -> Bool {
        accepts(requestID: frame.requestID, requestIDs: frame.requestIDs, at: now)
    }
    public func accepts(requestID: String?, requestIDs: [String]? = nil, at now: Date) -> Bool {
        let ids = (requestID.map { [$0] } ?? []) + (requestIDs ?? [])
        return ids.contains { id in issued[id].map { (0..<3).contains(now.timeIntervalSince($0)) } ?? false }
    }
}

public struct RemoteSoundState: Sendable {
    public private(set) var frame: SoundLevelFrame?
    public private(set) var receivedAt: Date?
    private var localEpisodeStartedAt: Date?
    public init() {}
    public mutating func receive(_ value: SoundLevelFrame, at now: Date) {
        guard value.isValid, frame.map({ value.sampledAt > $0.sampledAt }) ?? true else { return }
        if let duration = value.episodeDuration {
            let start = now.addingTimeInterval(-duration)
            // Map the Listener's elapsed time onto this phone's clock. Within a
            // live episode, slower packets must not make the timer run backwards.
            if isLive(at: now), frame?.episodeStartedAt == value.episodeStartedAt,
               let previous = localEpisodeStartedAt {
                localEpisodeStartedAt = min(previous, start)
            } else {
                localEpisodeStartedAt = start
            }
        } else {
            localEpisodeStartedAt = nil
        }
        frame = value; receivedAt = now
    }
    public mutating func disconnected() { receivedAt = nil; localEpisodeStartedAt = nil }
    public func isLive(at now: Date) -> Bool {
        guard let receivedAt else { return false }
        return (0..<3).contains(now.timeIntervalSince(receivedAt))
    }
    /// Presentation only: assume the current episode continues between live
    /// readings, without comparing the two phones' wall clocks or extending freshness.
    public func episodeDuration(at now: Date) -> TimeInterval? {
        guard isLive(at: now), let localEpisodeStartedAt else { return nil }
        return max(0, now.timeIntervalSince(localEpisodeStartedAt))
    }
}

/// One presentation state for every Parent screen. This is deliberately separate
/// from server confirmation of commands, notification delivery and warning timers.
public enum ParentMonitoringDisplayState: String, Codable, Sendable {
    case monitoring = "Monitoring", standby = "Standby", stopped = "Stopped"
    case unavailable = "Status unavailable", connectionLost = "Connection lost"
    case unpaired = "Not paired", starting = "Starting…", pausing = "Pausing…"
    case unverified = "Monitoring unverified"
}

public struct ParentMonitoringEvidence: Sendable {
    private struct Heartbeat: Sendable {
        var state: ParentMonitoringDisplayState
        var version: Date
        var observedAt: Date
    }
    private var heartbeat: Heartbeat?
    private var liveAt: Date?
    private var heartbeatBeforeLive: Date?
    private var ignoreLiveUntil: Date?
    public init() {}

    public mutating func receiveHeartbeat(monitoring: Bool, microphoneActive: Bool,
                                         version: Date, observedAt: Date, receivedAt: Date? = nil) {
        guard heartbeat.map({ version >= $0.version }) ?? true else { return }
        if !monitoring, liveAt != nil, version > (heartbeatBeforeLive ?? .distantPast),
           heartbeat.map({ version > $0.version }) ?? true {
            // A local Listener pause can race a level packet already on the wire.
            // Wait out its challenge lifetime before accepting a later local restart.
            ignoreLiveUntil = (receivedAt ?? observedAt).addingTimeInterval(3)
        }
        // Re-reading a cached heartbeat must never renew its freshness.
        let time = heartbeat.flatMap { $0.version == version ? min($0.observedAt, observedAt) : nil } ?? observedAt
        heartbeat = Heartbeat(state: monitoring ? .monitoring : microphoneActive ? .standby : .stopped,
                              version: version, observedAt: time)
    }
    public func acceptsLive(at now: Date) -> Bool {
        ignoreLiveUntil.map { now >= $0 } ?? true
    }
    public mutating func receiveLive(at now: Date) {
        guard acceptsLive(at: now) else { return }
        liveAt = now
        // A previously known stopped heartbeat cannot undo this newer reading,
        // even if a subsequent status fetch returns that same cached heartbeat.
        heartbeatBeforeLive = heartbeat?.version
    }
    public mutating func pause(at now: Date) {
        liveAt = nil; heartbeatBeforeLive = nil
        // All challenges issued before confirmation expire within three seconds.
        ignoreLiveUntil = now.addingTimeInterval(3)
    }
    public func state(at now: Date, statusAvailable: Bool) -> ParentMonitoringDisplayState {
        if let liveAt {
            let age = now.timeIntervalSince(liveAt)
            let newerStop = heartbeat.map {
                $0.state != .monitoring && $0.version > (heartbeatBeforeLive ?? .distantPast)
            } ?? false
            // Let the bounded lifetime of any in-flight level packet pass before
            // accepting a newer stopped heartbeat. Continuing levels supersede it.
            if newerStop && age >= 3 { return heartbeatState(at: now, available: statusAvailable) }
            if (0...150).contains(age) { return .monitoring }
            // Do not resurrect the old Standby/Stopped state when live evidence expires.
            if heartbeat?.state != .monitoring { return statusAvailable ? .connectionLost : .unavailable }
        }
        return heartbeatState(at: now, available: statusAvailable)
    }
    private func heartbeatState(at now: Date, available: Bool) -> ParentMonitoringDisplayState {
        guard available, let heartbeat else { return .unavailable }
        return (-5...150).contains(now.timeIntervalSince(heartbeat.observedAt)) ? heartbeat.state : .connectionLost
    }
    public func canResume(at now: Date, statusAvailable: Bool) -> Bool {
        state(at: now, statusAvailable: statusAvailable) == .standby &&
        heartbeat.map { (-5...30).contains(now.timeIntervalSince($0.observedAt)) } == true
    }
    public var lastObservationAt: Date? {
        [liveAt, heartbeat?.observedAt].compactMap { $0 }.max()
    }
}
