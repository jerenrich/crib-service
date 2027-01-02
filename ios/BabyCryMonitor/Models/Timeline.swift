import Foundation

public struct TimelineEvent: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var occurredAt: Date
    public var endAt: Date?
    public var episodeID: String?
    public var target: String?
    public var count: Int?
    public var status: String?
    public init(id: String = UUID().uuidString.lowercased(), kind: String, occurredAt: Date,
                endAt: Date? = nil, episodeID: String? = nil, target: String? = nil, count: Int? = nil, status: String? = nil) {
        self.id = id; self.kind = kind; self.occurredAt = occurredAt; self.endAt = endAt
        self.episodeID = episodeID; self.target = target; self.count = count; self.status = status
    }
    public var category: TimelineCategory {
        switch kind {
        case "cry_started", "cry_ended": .crying
        case "alert", "alert_acknowledged", "test_alert", "test_acknowledged", "connection_alert": .alerts
        case "heartbeat_missing", "connection_restored", "network_lost", "network_restored": .connection
        case "power_connected", "power_disconnected", "battery_low": .device
        default: .monitoring
        }
    }
    /// The backend rejected this alert upload, so no notification was sent. Stored
    /// as a failed `alert` (crying) or `connection_alert` (monitoring stopped) so
    /// Parent apps that predate this row still show "Alert delivery failed".
    public var isServerRejection: Bool { id.hasPrefix("rejected:") && (kind == "alert" || kind == "connection_alert") }
    public var isObservation: Bool { kind == "coverage_active" || kind == "coverage_stopped" || kind == "coverage_standby" }
    public var coverageState: TimelineCoverage.State? {
        switch kind {
        case "monitoring_started", "audio_resumed", "detection_resumed", "monitoring_observed", "coverage_active": .monitoring
        case "monitoring_paused", "standby_observed", "coverage_standby": .standby
        case "monitoring_stopped", "audio_interrupted", "detection_paused", "detection_paused_observed", "stopped_observed", "coverage_stopped": .stopped
        case "heartbeat_missing": .updatesMissing
        case "monitoring_unverified": .unverified
        // Only the fresh monitoring observation establishes active capture on reconnect.
        default: nil
        }
    }
    /// How long heartbeats were missing before this gap was recorded (`occurredAt - endAt`),
    /// when `kind == "heartbeat_missing"` and `endAt` precedes `occurredAt`.
    public var missingThreshold: TimeInterval? {
        guard kind == "heartbeat_missing", let last = endAt else { return nil }
        let seconds = occurredAt.timeIntervalSince(last)
        return seconds > 0 ? seconds : nil
    }
    /// Human-readable threshold for missing-heartbeat detail text (e.g. "1 minute", "3 minutes").
    public static func missingThresholdText(_ seconds: TimeInterval) -> String {
        let rounded = Int(seconds.rounded())
        if rounded > 0 && rounded % 60 == 0 {
            let minutes = rounded / 60
            return "\(minutes) \(minutes == 1 ? "minute" : "minutes")"
        }
        return "\(max(1, rounded)) \(rounded == 1 ? "second" : "seconds")"
    }
}
public enum TimelineCategory: String, CaseIterable, Sendable {
    case all = "All events", crying = "Crying-like sound", alerts = "Alerts", connection = "Connection", monitoring = "Monitoring", device = "Power & device"
}
public struct TimelineResponse: Codable, Sendable {
    public var paired: Bool
    public var serverTime: Date
    public var availableSince: Date
    public var events: [TimelineEvent]
    public var truncated: Bool
    public var lastHeartbeat: Date? = nil
}
public enum StandbyStart: Equatable, Sendable {
    /// Standby began at this server time.
    case at(Date)
    /// Standby was already under way at this server time, the oldest state the
    /// fetched history knows (the server's window boundary, or where logging began).
    case before(Date)
}
extension TimelineResponse {
    /// When the current Standby run began, using the same coverage rules as
    /// Activity. A connection gap or relaunch between two Standby stretches is
    /// treated as one pause. Nil when the newest state is not Standby or the
    /// history is truncated.
    public func standbyStart() -> StandbyStart? {
        let from = availableSince.addingTimeInterval(-1)
        // End just after the response time so an event stamped exactly then still counts.
        let segments = TimelineCoverage.segments(events: events, from: from, to: serverTime.addingTimeInterval(1),
                                                 availableSince: availableSince, historyTruncated: truncated)
        guard var index = segments.indices.last, segments[index].state == .standby else { return nil }
        // segments merges equal neighbours, so the walk only needs to bridge gaps.
        while index >= 2, [.updatesMissing, .unverified].contains(segments[index - 1].state), segments[index - 2].state == .standby {
            index -= 2
        }
        let start = segments[index].start
        return index > 0 && segments[index - 1].state == .noHistory ? .before(start) : .at(start)
    }
}
public struct TimelineCoverage: Identifiable, Equatable, Sendable {
    public enum State: String, CaseIterable, Sendable {
        case monitoring, standby, stopped, noHistory, updatesMissing, unavailable, unverified

        public var title: String {
            switch self {
            case .monitoring: "Monitoring reported"
            case .standby: "Standby"
            case .stopped: "Stopped"
            case .noHistory: "No history recorded"
            case .updatesMissing: "Listener updates missing"
            case .unavailable: "Status unavailable"
            case .unverified: "Monitoring unverified"
            }
        }
    }
    public var id: Date { start }
    public let start: Date
    public let end: Date
    public let state: State

    /// A backend outage cannot establish a Listener disconnection. Preserve the
    /// fetched history and mark only time since that fetch as unavailable.
    public static func segments(events: [TimelineEvent], from start: Date, to end: Date, availableSince: Date,
                                statusUnavailableSince: Date? = nil, historyTruncated: Bool = false) -> [Self] {
        guard end > start else { return [] }
        var transitions = historyTruncated ? [] : events.compactMap { e -> (Date, State, String)? in
            guard let state = e.coverageState else { return nil }
            let date = e.kind == "heartbeat_missing" ? e.endAt ?? e.occurredAt : e.occurredAt
            guard date >= availableSince else { return nil }
            return (date, state, e.id)
        }
        // Keep the history boundary explicit, even if the first known state
        // arrives later. Events before logging began cannot fill that history.
        transitions.append((availableSince, .noHistory, "history-boundary"))
        transitions.sort {
            if $0.0 != $1.0 { return $0.0 < $1.0 }
            func priority(_ state: State) -> Int {
                switch state {
                case .noHistory: 0
                case .monitoring: 1
                case .standby: 2
                case .stopped: 3
                case .unverified: 4
                case .updatesMissing: 5
                case .unavailable: 6
                }
            }
            if $0.1 != $1.1 { return priority($0.1) < priority($1.1) }
            return $0.2 < $1.2
        }
        if let unavailable = statusUnavailableSince {
            transitions.removeAll { $0.0 >= unavailable }
            transitions.append((unavailable, .unavailable, "refresh-unavailable"))
        }
        transitions.append((end, .noHistory, "end"))
        var result: [Self] = [], cursor = start, state: State = .noHistory
        for (date, next, _) in transitions {
            if date <= start { state = next; continue }
            let boundary = min(end, date)
            if boundary > cursor {
                if let previous = result.last, previous.state == state {
                    result[result.count - 1] = Self(start: previous.start, end: boundary, state: state)
                } else {
                    result.append(Self(start: cursor, end: boundary, state: state))
                }
                cursor = boundary
            }
            state = next
            if cursor >= end { break }
        }
        return result
    }
}
