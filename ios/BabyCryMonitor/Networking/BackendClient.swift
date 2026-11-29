import Foundation

/// A caregiver's pending "Resume when it's unlocked" request.
struct ResumeOnUnlockState: Codable, Sendable, Equatable { let requestedAt: Date; let expiresAt: Date }
struct ParentStatus: Codable, Sendable {
    var paired: Bool
    /// When the Listener's iOS inactivity restart is due (15-minute margin applied).
    var listenerRestartAt: Date? = nil
    var resumeOnUnlock: ResumeOnUnlockState? = nil
    var pairingID: String?
    var caregiverDuty: CaregiverDuty? = nil
    var snoozedBy: UUID? = nil
    var watchPushRegistered: Bool?
    var phonePushRegistered: Bool?
    var silentWatchAlarmsEnabled: Bool? = nil
    var alarmMethods: AlarmMethods? = nil
    struct AlarmMethods: Codable, Sendable, Equatable {
        var appWake: Bool
        var extensionMethod: Bool
        enum CodingKeys: String, CodingKey { case appWake, extensionMethod = "extension" }
    }
    var connectionAlertsEnabled: Bool?
    /// Seconds without a Listener update before the server sends a connection-loss alert.
    var connectionAlertDelay: TimeInterval? = nil
    var alertsMutedUntil: Date?
    var listenerConfiguration: MonitoringConfiguration?
    var listenerId: UUID?
    var lastHeartbeat: Date?
    var serverTime: Date?
    var nextHeartbeatExpectedAt: Date?
    var monitoringCommand: MonitoringCommand?
    var monitoring: Bool?
    var batteryLevel: Double?
    var powerConnected: Bool?
    var state: CryState?
    /// Set while the Listener's microphone runs with detection paused for other audio.
    var detectionPaused: String? = nil
    var currentEpisode: RemoteEpisode?
    var episodes: [RemoteEpisode]?
    var alerts: [RemoteAlert]?
    var configuration: MonitoringConfiguration
    var notificationRelevance: NotificationRelevance? = nil
    var microphoneActive: Bool? = nil

    /// Compare two server timestamps so the Parent's clock cannot shift polling.
    func refreshDelay() -> TimeInterval {
        guard paired, monitoring == true || microphoneActive == true, let serverTime, let nextHeartbeatExpectedAt else { return 15 }
        let remaining = nextHeartbeatExpectedAt.timeIntervalSince(serverTime)
        // Stop the one-second burst after 15 seconds of lateness. A new heartbeat
        // restores the schedule; a stopped/missing Listener uses ordinary polling.
        guard remaining.isFinite, remaining >= -15 else { return 15 }
        return min(15, max(1, remaining))
    }
}
struct CaregiverDuty: Codable, Sendable {
    struct Caregiver: Codable, Sendable, Identifiable {
        let id: UUID
        let name: String
        let secondaryEnabled: Bool
        let phoneRegistered: Bool
        let watchRegistered: Bool
    }
    let myId: UUID
    let primaryId: UUID
    let revision: Int
    let escalationSeconds: Int
    let caregivers: [Caregiver]
    var primary: Caregiver? { caregivers.first { $0.id == primaryId } }
    var secondary: Caregiver? { caregivers.first { $0.id != primaryId } }
}
struct DutyUpdate: Encodable, Sendable {
    let revision: Int
    var primaryId: UUID? = nil
    var caregiverId: UUID? = nil
    var secondaryEnabled: Bool? = nil
    var escalationSeconds: Int? = nil
}
struct MonitoringCommand: Codable, Sendable, Equatable {
    let id: UUID
    let enabled: Bool
    var status: String
    let createdAt: Date
    let expiresAt: Date
}
struct RemoteEpisode: Identifiable, Codable, Sendable {
    let id: UUID
    let startedAt: Date
    var endedAt: Date?
    var alertSentAt: Date?
    var quietConfirmed: Bool? = nil
}
struct RemoteAlert: Identifiable, Codable, Sendable {
    let eventId: UUID
    let episodeId: UUID
    let cryStartedAt: Date
    let durationSeconds: Double
    let createdAt: Date
    let status: String
    let acknowledgedAt: Date?
    let isTest: Bool?
    var resolvedAt: Date? = nil
    var deliveryTarget: String? = nil
    var type: String? = nil
    var reason: String? = nil
    var isDisconnected: Bool { type == "listener_disconnected" }
    var isMonitoringFailure: Bool { type == CryAlert.monitoringFailedType }
    var isDetectionPause: Bool { isMonitoringFailure && reason == CryAlert.otherAudioReason }
    var id: UUID { eventId }
}
struct Heartbeat: Codable, Sendable {
    let listenerId: UUID
    let timestamp: Date
    let monitoring: Bool
    let batteryLevel: Double?
    let powerConnected: Bool
    let state: CryState
    let currentEpisode: RemoteEpisode?
    let episodes: [RemoteEpisode]
    var appliedConfiguration: MonitoringConfiguration? = nil
    var timelineEvents: [TimelineEvent]? = nil
    var microphoneActive: Bool? = nil
    var detectionPaused: String? = nil
    /// When this iPhone was last seen unlocked, for predicting iOS's 72-hour
    /// inactivity restart. See `InactivityRestartTracker`.
    var inactivityRestart: InactivityRestartReport? = nil
    /// The same check-in without fields an older server would reject outright.
    func compatible(with features: ServerFeatures) -> Heartbeat {
        var value = self
        if !features.unlockTracking { value.inactivityRestart = nil }
        if detectionPaused == CryAlert.audioInterruptedReason, !features.audioInterruption { value.detectionPaused = nil }
        guard !features.detectionPause else { return value }
        value.detectionPaused = nil
        value.timelineEvents = timelineEvents?.map { event in
            var event = event
            if event.kind == "detection_paused" { event.kind = "audio_interrupted" }
            if event.kind == "detection_resumed" { event.kind = "audio_resumed" }
            return event
        }
        return value
    }
}
/// Capabilities the server advertises in `x-crib-features`. Until a response
/// arrives, new optional fields are withheld: an older server rejects unknown
/// keys, which would drop a heartbeat or a monitoring-stopped alert entirely.
final class ServerFeatures: @unchecked Sendable {
    static let shared = ServerFeatures()
    private let lock = NSLock()
    private var advertised: Set<String> = []
    var detectionPause: Bool { lock.withLock { advertised.contains("detection-pause") } }
    /// Heartbeats may report `detectionPaused: "audio_interrupted"`.
    var audioInterruption: Bool { lock.withLock { advertised.contains("audio-interruption") } }
    /// A monitoring heartbeat received after an applied Stop expires records a Start.
    var heartbeatStart: Bool { lock.withLock { advertised.contains("heartbeat-start") } }
    /// Heartbeats may report `inactivityRestart`.
    var unlockTracking: Bool { lock.withLock { advertised.contains("unlock-tracking") } }
    func observe(_ header: String?) {
        let values = Set((header ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        lock.withLock { advertised = values }
    }
}
struct PairingCode: Codable, Sendable { let code: String; let expiresAt: Date }
struct PairingResult: Codable, Sendable { let paired: Bool }
struct EmptyResponse: Codable, Sendable { var ok: Bool? }
protocol BackendServing: AlertSending {
    var credential: DeviceCredential { get }
    func register() async throws
    func inviteCaregiver(name: String) async throws -> PairingCode
    func joinCaregiver(code: String, name: String) async throws
    func updateDuty(_ update: DutyUpdate) async throws -> CaregiverDuty
    func createPairing() async throws -> PairingCode
    func claim(_ code: String) async throws
    func status() async throws -> ParentStatus
    func timeline() async throws -> TimelineResponse
    func heartbeat(_ value: Heartbeat) async throws -> MonitoringConfiguration
    func setMonitoring(_ enabled: Bool, id: UUID) async throws -> MonitoringCommand
    func resumeOnUnlock(_ enabled: Bool) async throws -> ResumeOnUnlockState?
    func completeMonitoring(_ id: UUID, succeeded: Bool) async throws
    func settings(_ configuration: MonitoringConfiguration) async throws
    /// `actedAt` is when the person tapped Snooze, for a queued/late delivery.
    func acknowledge(_ id: UUID, actedAt: Date?) async throws
    func resumeAlerts(until: Date) async throws
    func stopAlerts(eventIDs: [UUID]) async throws
    func pushToken(_ token: String) async throws
    func watchPushToken(_ token: String?) async throws
    func connectionAlerts(_ enabled: Bool) async throws
    func connectionAlertDelay(_ seconds: Int) async throws
    func requestTestPush() async throws
    func alertTest() async throws -> AlertTestResponse
    func startAlertTest(id: UUID, configuration: AlertTestConfiguration) async throws -> AlertTestResponse
    func stopAlertTest(id: UUID) async throws -> AlertTestResponse
    func sendWatchTest() async throws
    func silentWatchAlarms(_ enabled: Bool, appWake: Bool, extensionMethod: Bool) async throws
    func confirmAlarmScheduled(episodeID: UUID, eventID: UUID, cycleID: UUID) async throws
    func reportAlarmAttempts(_ attempts: [AlarmAttempt]) async throws
    func unpair() async throws
    func deleteDevice() async throws
}
extension BackendServing {
    func stopAlerts(eventIDs: [UUID]) async throws { throw BackendError.message("Stop alerts requires an updated connection service.") }
    func inviteCaregiver(name: String) async throws -> PairingCode { throw BackendError.message("Caregiver sharing requires the updated connection service.") }
    func joinCaregiver(code: String, name: String) async throws { throw BackendError.message("Caregiver sharing requires the updated connection service.") }
    func updateDuty(_ update: DutyUpdate) async throws -> CaregiverDuty { throw BackendError.message("Caregiver sharing requires the updated connection service.") }

    func acknowledge(_ id: UUID) async throws { try await acknowledge(id, actedAt: nil) }
    func alertTest() async throws -> AlertTestResponse { throw BackendError.message("Configurable tests require an updated connection service.") }
    func startAlertTest(id: UUID, configuration: AlertTestConfiguration) async throws -> AlertTestResponse { throw BackendError.message("Configurable tests require an updated connection service.") }
    func stopAlertTest(id: UUID) async throws -> AlertTestResponse { throw BackendError.message("Configurable tests require an updated connection service.") }
    func confirmAlarmScheduled(episodeID: UUID, eventID: UUID, cycleID: UUID) async throws { throw BackendError.message("Alarm scheduling receipts require an updated connection service.") }
    func silentWatchAlarms(_ enabled: Bool, appWake: Bool, extensionMethod: Bool) async throws { throw BackendError.message("Silent Watch alarms require an updated connection service.") }
    func reportAlarmAttempts(_ attempts: [AlarmAttempt]) async throws { throw BackendError.message("Alarm attempt reports require an updated connection service.") }
    func sendWatchTest() async throws { throw BackendError.message("Watch test mode requires an updated connection service.") }
    func resumeAlerts(until: Date) async throws { throw BackendError.message("Resume alerts requires an updated connection service.") }
    func setMonitoring(_ enabled: Bool, id: UUID) async throws -> MonitoringCommand { throw BackendError.message("Monitoring controls require an updated connection service.") }
    func resumeOnUnlock(_ enabled: Bool) async throws -> ResumeOnUnlockState? { throw BackendError.message("Resume on unlock requires an updated connection service.") }
    func completeMonitoring(_ id: UUID, succeeded: Bool) async throws { throw BackendError.message("Monitoring confirmation unavailable.") }
    func timeline() async throws -> TimelineResponse { throw BackendError.message("Timeline requires an updated connection service.") }
    func connectionAlerts(_ enabled: Bool) async throws { throw BackendError.message("Connection alerts unavailable.") }
    func connectionAlertDelay(_ seconds: Int) async throws { throw BackendError.message("Connection alerts unavailable.") }
    func requestTestPush() async throws { throw BackendError.message("Remote test unavailable.") }
    func unpair() async throws { throw BackendError.message("Unpairing unavailable.") }
    func deleteDevice() async throws { throw BackendError.message("Deletion unavailable.") }
}
struct BackendClient: BackendServing {
    let baseURL: URL
    let credential: DeviceCredential
    var log: DiagnosticLog? = nil
    var session: URLSession = .shared
    var requestTimeout: TimeInterval = 20
    func register() async throws {
        struct Registration: Codable { let deviceId: UUID; let role: DeviceRole; let secret: String }
        let _: EmptyResponse = try await request("/v1/device/register", body: Registration(deviceId: credential.deviceId, role: credential.role, secret: credential.secret))
    }
    func inviteCaregiver(name: String) async throws -> PairingCode { try await request("/v1/caregivers/invite", body: ["name": name]) }
    func joinCaregiver(code: String, name: String) async throws {
        let _: PairingResult = try await request("/v1/caregivers/join", body: ["code": code, "name": name])
    }
    func updateDuty(_ update: DutyUpdate) async throws -> CaregiverDuty { try await request("/v1/caregivers/duty", body: update) }
    func createPairing() async throws -> PairingCode { try await request("/v1/pairing/create", body: [String: String]()) }
    func claim(_ code: String) async throws { let _: PairingResult = try await request("/v1/pairing/claim", body: ["code": code]) }
    func status() async throws -> ParentStatus { try await request("/v1/listener/status", method: "GET", body: Optional<String>.none) }
    func timeline() async throws -> TimelineResponse { try await request("/v1/timeline", method: "GET", body: Optional<String>.none) }
    func heartbeat(_ value: Heartbeat) async throws -> MonitoringConfiguration {
        try await request("/v1/listener/heartbeat", body: value.compatible(with: .shared))
    }
    func send(_ alert: CryAlert) async throws -> AlertReceipt {
        try await request("/v1/listener/event", body: AlertUpload(alert: alert, includeReason: ServerFeatures.shared.detectionPause), eventID: alert.eventId)
    }
    func setMonitoring(_ enabled: Bool, id: UUID) async throws -> MonitoringCommand {
        struct Request: Encodable { let id: UUID; let enabled: Bool }
        return try await request("/v1/monitoring", body: Request(id: id, enabled: enabled))
    }
    func resumeOnUnlock(_ enabled: Bool) async throws -> ResumeOnUnlockState? {
        struct Request: Encodable { let enabled: Bool }
        struct Response: Decodable { let resumeOnUnlock: ResumeOnUnlockState? }
        let response: Response = try await request("/v1/monitoring/resume-on-unlock", body: Request(enabled: enabled))
        return response.resumeOnUnlock
    }
    func completeMonitoring(_ id: UUID, succeeded: Bool) async throws {
        struct Request: Encodable { let id: UUID; let succeeded: Bool }
        let _: EmptyResponse = try await request("/v1/monitoring/complete", body: Request(id: id, succeeded: succeeded))
    }
    func settings(_ configuration: MonitoringConfiguration) async throws { let _: EmptyResponse = try await request("/v1/settings", body: configuration) }
    func acknowledge(_ id: UUID, actedAt: Date?) async throws {
        var body = ["eventId": id.uuidString]
        if let actedAt { body["actedAt"] = actedAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
        let _: EmptyResponse = try await request("/v1/alert/acknowledge", body: body)
    }
    func stopAlerts(eventIDs: [UUID]) async throws {
        let _: EmptyResponse = try await request("/v1/alert/stop", body: ["eventIds": eventIDs.map(\.uuidString)])
    }
    func resumeAlerts(until: Date) async throws {
        let _: EmptyResponse = try await request("/v1/alert/resume", body: ["expectedUntil": Int64((until.timeIntervalSince1970 * 1000).rounded())])
    }
    func pushToken(_ token: String) async throws {
        struct Request: Encodable { let token: String; let alarmReceiptsVersion: Int? }
        let version: Int? = if #available(iOS 26.0, *) { 1 } else { nil }
        let _: EmptyResponse = try await request("/v1/device/push-token", body: Request(token: token, alarmReceiptsVersion: version))
    }
    func confirmAlarmScheduled(episodeID: UUID, eventID: UUID, cycleID: UUID) async throws {
        // Receipts must not consume an unbounded background execution budget.
        var bounded = self; bounded.requestTimeout = min(requestTimeout, 2)
        let _: EmptyResponse = try await bounded.request("/v1/alarm/scheduled", body: ["episodeId": episodeID.uuidString, "eventId": eventID.uuidString, "cycleId": cycleID.uuidString])
    }
    /// Diagnostics only: fixed fields and bounded numbers, never error text.
    func reportAlarmAttempts(_ attempts: [AlarmAttempt]) async throws {
        struct Item: Encodable {
            let method: String, outcome: String, reason: String?, eventId: UUID?, test: Bool, flags: [String]
            let pushToStartMs: Int?, handlerMs: Int, pushToAlarmMs: Int?, snapshotAgeMs: Int?, evidenceApplied: Bool?
            let charging: Bool?, batteryPct: Int?, lowPower: Bool, appActive: Bool?, protectedData: Bool?, startedAtMs: Int64
        }
        let items = attempts.map { a in
            Item(method: a.method.rawValue, outcome: a.outcome.rawValue, reason: a.reason, eventId: a.eventID, test: a.isTest, flags: a.flags,
                 pushToStartMs: a.pushToStartMS, handlerMs: a.handlerMS, pushToAlarmMs: a.pushToAlarmMS, snapshotAgeMs: a.snapshotAgeMS,
                 evidenceApplied: a.evidenceApplied, charging: a.conditions.charging, batteryPct: a.conditions.batteryLevel.map { Int($0 * 100) },
                 lowPower: a.conditions.lowPower, appActive: a.conditions.appActive, protectedData: a.conditions.protectedDataAvailable,
                 startedAtMs: Int64((a.startedAt.timeIntervalSince1970 * 1000).rounded()))
        }
        let _: EmptyResponse = try await request("/v1/alarm/attempts", body: ["attempts": items])
    }
    func connectionAlerts(_ enabled: Bool) async throws { let _: EmptyResponse = try await request("/v1/connection-alerts", body: ["enabled": enabled]) }
    func connectionAlertDelay(_ seconds: Int) async throws { let _: EmptyResponse = try await request("/v1/connection-alerts", body: ["delaySeconds": seconds]) }
    func alertTest() async throws -> AlertTestResponse {
        try await request("/v1/alert-test", method: "GET", body: Optional<String>.none)
    }
    func startAlertTest(id: UUID, configuration: AlertTestConfiguration) async throws -> AlertTestResponse {
        struct Request: Encodable { let id: UUID; let configuration: AlertTestConfiguration }
        return try await request("/v1/alert-test", body: Request(id: id, configuration: configuration))
    }
    func stopAlertTest(id: UUID) async throws -> AlertTestResponse {
        try await request("/v1/alert-test/stop", body: ["id": id.uuidString])
    }
    func requestTestPush() async throws { let _: AlertReceipt = try await request("/v1/test-push", body: [String:String]()) }
    func sendWatchTest() async throws {
        let _: EmptyResponse = try await request("/v1/watch-test/push", body: [String:String]())
    }
    func silentWatchAlarms(_ enabled: Bool, appWake: Bool, extensionMethod: Bool) async throws {
        let _: EmptyResponse = try await request("/v1/silent-watch-alarms", body: ["enabled": enabled, "appWake": appWake, "extension": extensionMethod])
    }
    func unpair() async throws { let _: EmptyResponse = try await request("/v1/pairing/remove", body: [String:String]()) }
    func deleteDevice() async throws {
        // A lost success response leaves a revoked credential. Retrying deletion is safe.
        do { let _: EmptyResponse = try await request("/v1/device/delete", body: [String:String]()) }
        catch BackendError.response(401, _) { return }
        catch is DeviceAuthenticationRejected { return }
    }
    func watchPushToken(_ token: String?) async throws {
        struct Token: Encodable { let token: String?; enum CodingKeys: String, CodingKey { case token }
            func encode(to encoder: Encoder) throws { var values = encoder.container(keyedBy: CodingKeys.self); if let token { try values.encode(token, forKey: .token) } else { try values.encodeNil(forKey: .token) } }
        }
        let _: EmptyResponse = try await request("/v1/device/watch-push-token", body: Token(token: token))
    }
    private func request<B: Encodable, R: Decodable>(_ path: String, method: String = "POST", body: B?, eventID: UUID? = nil) async throws -> R {
        guard baseURL.scheme == "https", baseURL.host != nil, baseURL.user == nil, baseURL.password == nil,
              baseURL.query == nil, baseURL.fragment == nil else { throw BackendError.message("Set a valid HTTPS backend URL in Settings.") }
        var request = URLRequest(url: baseURL.appendingPathComponent(String(path.dropFirst())))
        request.httpMethod = method; request.timeoutInterval = requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(credential.deviceId.uuidString.lowercased()).\(credential.secret)", forHTTPHeaderField: "Authorization")
        // Restart warnings arrive in each caregiver's own waking hours.
        request.setValue(TimeZone.current.identifier, forHTTPHeaderField: "X-Crib-Time-Zone")
        let operation = ["/v1/device/register": "register", "/v1/pairing/create": "pairing_create", "/v1/pairing/claim": "pairing_claim",
                         "/v1/alarm/scheduled": "alarm_scheduled", "/v1/alarm/attempts": "alarm_attempts", "/v1/silent-watch-alarms": "alarm_settings", "/v1/device/push-token": "push_token", "/v1/device/watch-push-token": "watch_token",
                         "/v1/listener/heartbeat": "heartbeat", "/v1/listener/event": "alert", "/v1/listener/status": "status",
                         "/v1/timeline": "timeline", "/v1/monitoring": "monitoring", "/v1/monitoring/complete": "monitoring_complete", "/v1/settings": "settings", "/v1/alert/acknowledge": "acknowledge", "/v1/test-push": "test_push", "/v1/alert-test": "test_push", "/v1/alert-test/stop": "test_push", "/v1/watch-test": "test_push", "/v1/watch-test/push": "test_push", "/v1/listener/silent-alarm-test": "test_push", "/v1/alert/resume": "resume_alerts", "/v1/alert/stop": "stop_alerts",
                         "/v1/connection-alerts": "connection_preferences", "/v1/pairing/remove": "unpair", "/v1/device/delete": "delete_device"][path].map {
                             // Test status is polled every few seconds; starting a test is not.
                             method == "GET" && path == "/v1/alert-test" ? "alert_test_status" : $0 } ?? "unknown"
        // Generated for each transport attempt, before receiving any response.
        // It is diagnostic correlation only; the event UUID remains idempotency authority.
        let clientRequestID = eventID == nil ? nil : UUID()
        if let clientRequestID {
            request.setValue(clientRequestID.uuidString.lowercased(), forHTTPHeaderField: "X-Client-Request-ID")
        }
        let started = ContinuousClock.now
        let metricsCollector = BackendMetricsCollector()
        let benchmarkAttempt = operation == "status" && credential.role == .parent ? await log?.benchmark.requestStarted() : nil
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        do { if let body { request.httpBody = try encoder.encode(body) } }
        catch {
            await log?.network(operation: operation, outcome: "encode_error",
                               elapsedMS: DiagnosticTiming.elapsedMS(since: started), error: error, eventID: eventID, benchmarkAttempt: benchmarkAttempt, metrics: metricsCollector.snapshot, monotonic: true, clientRequestID: clientRequestID)
            throw error
        }
        let data: Data, rawResponse: URLResponse
        if let eventID, let clientRequestID { await log?.alertRequestStarted(eventID: eventID, clientRequestID: clientRequestID) }
        let sentAt = Date(), networkStarted = ContinuousClock.now
        do { (data, rawResponse) = try await session.data(for: request, delegate: metricsCollector) }
        catch {
            let code = (error as? URLError)?.code.rawValue
            await log?.network(operation: operation, outcome: code == URLError.cancelled.rawValue ? "cancelled" : "transport_error",
                               status: code, elapsedMS: DiagnosticTiming.elapsedMS(since: started), error: error, eventID: eventID, benchmarkAttempt: benchmarkAttempt, metrics: metricsCollector.snapshot, monotonic: true, clientRequestID: clientRequestID)
            throw error
        }
        let receivedAt = Date(), networkElapsed = DiagnosticTiming.elapsedMS(since: networkStarted)
        guard let response = rawResponse as? HTTPURLResponse else {
            await log?.network(operation: operation, outcome: "invalid_response", elapsedMS: DiagnosticTiming.elapsedMS(since: started), eventID: eventID, benchmarkAttempt: benchmarkAttempt, metrics: metricsCollector.snapshot, monotonic: true, clientRequestID: clientRequestID)
            throw BackendError.message("Invalid server response.")
        }
        ServerFeatures.shared.observe(response.value(forHTTPHeaderField: "x-crib-features"))
        let clock = DiagnosticClockSample.estimate(localStarted: sentAt, localFinished: receivedAt, monotonicMS: networkElapsed,
            remoteReceivedMS: response.value(forHTTPHeaderField: "x-server-received-at-ms").flatMap(Int64.init),
            remoteSentMS: response.value(forHTTPHeaderField: "x-server-sent-at-ms").flatMap(Int64.init))
        await log?.observeClock(clock)
        let requestID = response.value(forHTTPHeaderField: "x-request-id").flatMap(UUID.init(uuidString:))
        let diagnosticState = response.value(forHTTPHeaderField: "x-diagnostics-status")
        let storageUnavailable = diagnosticState == "unavailable"
        let serverDiagnosticMS = response.value(forHTTPHeaderField: "x-diagnostics-elapsed-ms").flatMap(Int.init).flatMap { (0...3_600_000).contains($0) ? $0 : nil }
        guard (200..<300).contains(response.statusCode) else {
            await log?.network(operation: operation, outcome: "http_error", status: response.statusCode, requestID: requestID,
                               elapsedMS: DiagnosticTiming.elapsedMS(since: started), storageUnavailable: storageUnavailable, eventID: eventID, benchmarkAttempt: benchmarkAttempt, serverDiagnosticMS: serverDiagnosticMS, diagnosticState: diagnosticState, metrics: metricsCollector.snapshot, clock: clock, monotonic: true, clientRequestID: clientRequestID)
            let decoded = try? JSONDecoder().decode(ErrorBody.self, from: data)
            // Retire an alert only on the Worker's explicit "alert_invalid" code: no
            // later attempt can succeed. Any other 400 (an older or rolled-back Worker,
            // version skew that the next attempt's feature flags may heal, a captive
            // portal or proxy) stays a retryable BackendError.response.
            if path == "/v1/listener/event", response.statusCode == 400, requestID != nil,
               let decoded, decoded.code == AlertRejection.code {
                throw AlertRejection(message: decoded.error)
            }
            // Likewise only the Worker can say it does not know this credential.
            if response.statusCode == 401, requestID != nil, let decoded {
                throw DeviceAuthenticationRejected(message: decoded.error)
            }
            throw BackendError.response(response.statusCode, decoded?.error ?? "Backend request failed (\(response.statusCode)).")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: value) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid server timestamp."))
            }
            return date
        }
        do {
            let result = try decoder.decode(R.self, from: data)
            await log?.network(operation: operation, outcome: "ok", status: response.statusCode, requestID: requestID,
                               elapsedMS: DiagnosticTiming.elapsedMS(since: started), storageUnavailable: storageUnavailable, eventID: eventID, benchmarkAttempt: benchmarkAttempt, serverDiagnosticMS: serverDiagnosticMS, diagnosticState: diagnosticState, metrics: metricsCollector.snapshot, clock: clock, monotonic: true, clientRequestID: clientRequestID)
            return result
        } catch {
            await log?.network(operation: operation, outcome: "decode_error", status: response.statusCode, requestID: requestID,
                               elapsedMS: DiagnosticTiming.elapsedMS(since: started), storageUnavailable: storageUnavailable, error: error, eventID: eventID, benchmarkAttempt: benchmarkAttempt, serverDiagnosticMS: serverDiagnosticMS, diagnosticState: diagnosticState, metrics: metricsCollector.snapshot, clock: clock, monotonic: true, clientRequestID: clientRequestID)
            throw error
        }
    }
}
enum BackendError: LocalizedError {
    case message(String)
    case response(Int, String)
    var errorDescription: String? { switch self { case .message(let text), .response(_, let text): text } }
}

/// The Worker rejected an alert upload as invalid (HTTP 400, code "alert_invalid").
/// No later attempt can succeed, so the outbox retires it instead of retrying.
struct AlertRejection: LocalizedError, Equatable {
    /// The Worker's error code for an alert no later attempt can make acceptable.
    static let code = "alert_invalid"
    let message: String
    var errorDescription: String? { message }
}

/// The Worker rejected this device's credential (HTTP 401), for example after its
/// registration was lost. The app registers the same credential again; the server
/// never lets registration replace an existing secret.
struct DeviceAuthenticationRejected: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

private struct ErrorBody: Decodable { let error: String; let code: String? }


/// Per-task delegate keeps the shared session and its connection pool unchanged.
/// Retain only a bounded numeric summary; never retain transaction objects.
private final class BackendMetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var value: DiagnosticNetworkTiming?
    var snapshot: DiagnosticNetworkTiming? { lock.withLock { value } }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        var summary = DiagnosticNetworkTiming(transactions: metrics.transactionMetrics.count, redirects: metrics.redirectCount)
        func accumulate(_ target: inout Int?, _ start: Date?, _ end: Date?) {
            guard let start, let end else { return }
            let elapsed = end.timeIntervalSince(start) * 1000
            guard elapsed.isFinite, (0...3_600_000).contains(elapsed) else { return }
            target = min(3_600_000, (target ?? 0) + Int(elapsed.rounded()))
        }
        accumulate(&summary.taskMS, metrics.taskInterval.start, metrics.taskInterval.end)
        accumulate(&summary.taskToFetchMS, metrics.taskInterval.start, metrics.transactionMetrics.first?.fetchStartDate)
        for transaction in metrics.transactionMetrics.prefix(100) {
            if transaction.isReusedConnection { summary.reusedConnections += 1 }
            accumulate(&summary.dnsMS, transaction.domainLookupStartDate, transaction.domainLookupEndDate)
            accumulate(&summary.connectMS, transaction.connectStartDate, transaction.connectEndDate)
            accumulate(&summary.tlsMS, transaction.secureConnectionStartDate, transaction.secureConnectionEndDate)
            accumulate(&summary.requestMS, transaction.requestStartDate, transaction.requestEndDate)
            accumulate(&summary.serverWaitMS, transaction.requestEndDate, transaction.responseStartDate)
            accumulate(&summary.responseMS, transaction.responseStartDate, transaction.responseEndDate)
        }
        lock.withLock { value = summary }
    }
}
