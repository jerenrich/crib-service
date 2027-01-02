import Foundation

public enum DeviceRole: String, Codable, CaseIterable, Sendable { case listener, parent }
public struct MonitoringConfiguration: Codable, Equatable, Sendable {
    public static let soundThresholds = Array(stride(from: -60.0, through: -10.0, by: 5.0))
    /// Observation-window stops offered in Settings. Any 5...3600 second value stays valid.
    public static let alertDurations: [TimeInterval] = [5, 10, 30, 60, 120, 180, 300, 600]
    public var alertDuration: TimeInterval = 5
    /// Every whole minute from 1 to 15. The Worker enforces the same set.
    public static let snoozeDurations: [TimeInterval] = (1...15).map { TimeInterval($0 * 60) }
    public static let defaultSnoozeDuration: TimeInterval = 300
    public var snoozeDuration: TimeInterval = defaultSnoozeDuration
    /// Offered only while a snooze is running, counted from the tap. Not a saved
    /// setting. The Worker accepts the same set.
    public static let snoozeExtensions: [TimeInterval] = [600, 900, 1200, 1800]
    /// The service ends a snooze this long early for a new nursery connection problem.
    /// The second of slack absorbs date rounding.
    static func endsEarly(from start: Date, until end: Date) -> Bool { end.timeIntervalSince(start) >= 600 - 1 }
    public var quietResetDuration: TimeInterval = 20
    public static let repeatIntervals: [TimeInterval] = [5, 2]
    public var repeatInterval: TimeInterval? = 5
    public var absoluteThreshold: Double = -35
    public init() {}
    private enum CodingKeys: String, CodingKey {
        case alertDuration, quietResetDuration, repeatInterval, absoluteThreshold, snoozeDuration
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        alertDuration = try values.decode(TimeInterval.self, forKey: .alertDuration)
        quietResetDuration = try values.decode(TimeInterval.self, forKey: .quietResetDuration)
        absoluteThreshold = try values.decode(Double.self, forKey: .absoluteThreshold)
        snoozeDuration = try values.decodeIfPresent(TimeInterval.self, forKey: .snoozeDuration) ?? Self.defaultSnoozeDuration
        // The server now owns reminders. Migrate the retired Off/15-second/2/5-minute choices.
        let savedRepeat = try values.decodeIfPresent(TimeInterval.self, forKey: .repeatInterval)
        repeatInterval = savedRepeat == 2 ? 2 : 5
    }
    public var isValid: Bool {
        alertDuration.isFinite && (5...3600).contains(alertDuration) && [10.0, 20, 30, 60].contains(quietResetDuration)
        && Self.repeatIntervals.contains(repeatInterval ?? 0) && Self.snoozeDurations.contains(snoozeDuration)
        && absoluteThreshold.isFinite && (-60 ... -10).contains(absoluteThreshold)
    }
}
public protocol ClockProviding: Sendable { var now: Date { get } }
public struct SystemClock: ClockProviding { public init() {}; public var now: Date { Date() } }
public struct AudioLevelSample: Sendable {
    /// Disjoint PCM coverage, independent of callback scheduling and wall time.
    /// A new capture ID starts after format changes or input-frame discontinuity.
    public struct Window: Sendable {
        public let captureID: UUID
        public let startFrame: Int64
        public let endFrame: Int64
        public let sampleRate: Double
        public init(captureID: UUID, startFrame: Int64, endFrame: Int64, sampleRate: Double) {
            self.captureID = captureID; self.startFrame = startFrame
            self.endFrame = endFrame; self.sampleRate = sampleRate
        }
        var isValid: Bool {
            sampleRate.isFinite && (1...384_000).contains(sampleRate)
                && startFrame >= 0 && endFrame > startFrame
                && endFrame - startFrame == max(1, Int64(sampleRate * 0.25))
        }
        var start: Date { Date(timeIntervalSince1970: Double(startFrame) / sampleRate) }
        var end: Date { Date(timeIntervalSince1970: Double(endFrame) / sampleRate) }
    }
    public let timestamp: Date
    public let dbFS: Double
    public let window: Window?
    public init(timestamp: Date, dbFS: Double, window: Window? = nil) {
        self.timestamp = timestamp; self.dbFS = dbFS; self.window = window
    }
    var isValid: Bool {
        timestamp.timeIntervalSinceReferenceDate.isFinite && dbFS.isFinite && (window?.isValid ?? true)
    }
}
public enum CryState: String, Codable, Sendable { case quiet, possibleCry, crying }
public struct CryEpisode: Identifiable, Codable, Sendable {
    public let id: UUID
    public internal(set) var startedAt: Date
    public var endedAt: Date?
    public var quietConfirmed: Bool?
    public var alertQueuedAt: Date?
    public var alertSentAt: Date?
    public var lastAlertQueuedAt: Date?
    /// When the Worker last rejected this episode's alert; spaces out re-alerts.
    public var alertRejectedAt: Date?
    public var maximumDBFS: Double?
    public var averageDBFS: Double?
    public var sampleCount: Int = 0
    public init(id: UUID = UUID(), startedAt: Date) { self.id = id; self.startedAt = startedAt }
    public func duration(at now: Date) -> TimeInterval { max(0, (endedAt ?? now).timeIntervalSince(startedAt)) }
}
/// Deliberately excludes sound levels and all audio-derived features.
public struct CryAlert: Identifiable, Codable, Equatable, Sendable {
    public let eventId: UUID
    public let episodeId: UUID
    public let listenerId: UUID
    public let type: String
    public let cryStartedAt: Date
    public let durationSeconds: Double
    public let createdAt: Date
    public let isRepeat: Bool
    public let isTest: Bool?
    /// Why monitoring stopped, for a monitoring-failure alert; nil for an unknown
    /// or hardware cause. Sent only to servers that advertise support.
    public let reason: String?
    // Persisted locally only. Missing on an old outbox entry preserves its old
    // second-rounded wire metadata, so an upgrade cannot break UUID deduplication.
    let wireTimestampVersion: Int?
    public var id: UUID { eventId }
    /// The Listener stopped listening without a person's Stop. The server repeats
    /// it like crying until the Listener reports monitoring again.
    public static let monitoringFailedType = "monitoring_failed"
    public var isMonitoringFailure: Bool { type == Self.monitoringFailedType }
    /// Another app or system sound is playing on the Listener, so detection is paused.
    public static let otherAudioReason = "other_audio"
    /// Heartbeat-only: capture was interrupted (a call, Siri, Find My) or stopped
    /// without a person's Stop and its stop alert is not yet uploaded. The server
    /// keeps covering the Listener, so its silence still raises a connection alert.
    public static let audioInterruptedReason = "audio_interrupted"
    public init(eventId: UUID = UUID(), episodeId: UUID, listenerId: UUID, cryStartedAt: Date, durationSeconds: Double, createdAt: Date, isRepeat: Bool, isTest: Bool? = nil, type: String = "sustained_cry", reason: String? = nil) {
        self.eventId = eventId; self.episodeId = episodeId; self.listenerId = listenerId
        self.type = type; self.cryStartedAt = cryStartedAt; self.durationSeconds = durationSeconds
        self.createdAt = createdAt; self.isRepeat = isRepeat
        self.isTest = isTest
        self.reason = reason
        self.wireTimestampVersion = 1
    }
}
/// Shared wording for a connection-loss alert. Matches the server's push text.
public enum ConnectionLossCopy {
    /// `seconds` is the alert's duration: the Parent's chosen delay (3 minutes on older servers).
    public static func body(silentFor seconds: Double) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        return "No Listener update for at least \(minutes) \(minutes == 1 ? "minute" : "minutes"). Check the nursery phone’s power, internet and monitoring."
    }
}
/// Shared wording for a monitoring-stopped alert caused by other audio on the
/// Listener. Matches the server's push text so every surface says the same thing.
public enum DetectionPauseCopy {
    public static let title = "Crying detection paused"
    public static let body = "Another sound is playing on the nursery iPhone, so crying is not being detected. Detection resumes by itself when the sound stops."
}
public struct PendingAlert: Codable, Sendable {
    public let alert: CryAlert
    public var attempts: Int = 0
    public var nextAttemptAt: Date
    public init(alert: CryAlert) { self.alert = alert; nextAttemptAt = alert.createdAt }
    public mutating func failed(at now: Date) {
        attempts += 1
        nextAttemptAt = now.addingTimeInterval(min(300, pow(2, Double(min(attempts, 9)))))
    }
}
public struct FailedAlert: Identifiable, Codable, Sendable {
    public let alert: CryAlert
    public let failedAt: Date
    public var id: UUID { alert.eventId }
    public init(alert: CryAlert, failedAt: Date) { self.alert = alert; self.failedAt = failedAt }
}
public enum EpisodeAlertStatus: Sendable { case notQueued, pending, failed, sent, acknowledged }
public struct SessionSnapshot: Codable, Sendable {
    public var configuration = MonitoringConfiguration()
    public var history: [CryEpisode] = []
    public var current: CryEpisode?
    public var pending: [PendingAlert] = []
    public var failedAlerts: [FailedAlert] = []
    /// The latest alert the server accepted, so an older failure stops being shown.
    public var lastAlertDeliveredAt: Date?
    public var lastObservedAt: Date?
    /// Latest validated audio evidence from either detector. Keep RMS continuity
    /// in lastObservedAt so classifier callbacks cannot disguise missing levels.
    public var lastDetectionAt: Date?
    public var timelineScope: String?
    public var timelineEvents: [TimelineEvent] = []
    public var pendingTimelineIDs: [String] = []
    public var wasMonitoring = false
    public init() {}
    public func alertStatus(for episode: CryEpisode) -> EpisodeAlertStatus {
        if pending.contains(where: { $0.alert.episodeId == episode.id }) { return .pending }
        let latestQueuedAt = episode.lastAlertQueuedAt ?? episode.alertQueuedAt
        if failedAlerts.contains(where: { $0.alert.episodeId == episode.id && $0.alert.createdAt == latestQueuedAt }) { return .failed }
        if episode.alertSentAt != nil { return .sent }
        return episode.alertQueuedAt == nil ? .notQueued : .acknowledged
    }
    /// The newest failure, unless a later alert has since been accepted.
    public var unresolvedFailure: FailedAlert? {
        guard let failure = failedAlerts.first else { return nil }
        if let delivered = lastAlertDeliveredAt, delivered >= failure.failedAt { return nil }
        return failure
    }
    private enum CodingKeys: String, CodingKey {
        case configuration, history, current, pending, failedAlerts, lastAlertDeliveredAt, lastObservedAt, lastDetectionAt, wasMonitoring, timelineEvents, pendingTimelineIDs, timelineScope
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        configuration = try values.decode(MonitoringConfiguration.self, forKey: .configuration)
        history = try values.decode([CryEpisode].self, forKey: .history)
        current = try values.decodeIfPresent(CryEpisode.self, forKey: .current)
        pending = try values.decode([PendingAlert].self, forKey: .pending)
        failedAlerts = try values.decodeIfPresent([FailedAlert].self, forKey: .failedAlerts) ?? []
        lastAlertDeliveredAt = try values.decodeIfPresent(Date.self, forKey: .lastAlertDeliveredAt)
        lastObservedAt = try values.decodeIfPresent(Date.self, forKey: .lastObservedAt)
        lastDetectionAt = try values.decodeIfPresent(Date.self, forKey: .lastDetectionAt)
        wasMonitoring = try values.decode(Bool.self, forKey: .wasMonitoring)
        timelineScope = try values.decodeIfPresent(String.self, forKey: .timelineScope)
        timelineEvents = try values.decodeIfPresent([TimelineEvent].self, forKey: .timelineEvents) ?? []
        pendingTimelineIDs = try values.decodeIfPresent([String].self, forKey: .pendingTimelineIDs) ?? []
    }
}
