import Foundation
import Observation

@MainActor @Observable final class DiagnosticLog {
    static let maximumLines = 10_000
    private static let compactionSlack = 1_000
    private(set) var lines: [String] = []
    private(set) var persistenceAvailable = true
    private(set) var persistenceFailure: String?
    private(set) var latestClockSample: DiagnosticClockSample?
    private let processID = UUID()
    @ObservationIgnored private var sampledRecords = 0
    @ObservationIgnored private var deduplicatedRecords = 0
    @ObservationIgnored private var evictedRecords = 0
    @ObservationIgnored private var writeFailures = 0
    @ObservationIgnored private var readFailures = 0
    @ObservationIgnored private var writeRecoveries = 0
    private var recordsSinceCheckpoint = 0
    private let url: URL?
    private let batteryDrain: BatteryDrainLog
    #if os(iOS)
    let soundAnalysis: SoundAnalysisLog
    #endif
    let benchmark: BackgroundBenchmark
    private var recent: [String: Date] = [:]
    private var lastStates: [String: String] = [:]
    private var watchTraceKeys: Set<String> = []
    private var phoneReceiptKeys: Set<String> = []
    private var persistedLineCount = 0
    #if os(iOS)
    private var lastClassifierFailure: (fingerprint: String, at: Date)?
    private var classifierRecovery = SoundClassificationRecoveryLog()
    private var suppressedClassifierFailures = 0
    #endif
    private var storagePrepared = false
    private static let timestampStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let events: Set<String> = [
        "inactivity_restart_test_started", "inactivity_restart_test_stopped", "network_check_in_received",
        "app_terminating", "memory_warning", "thermal_state", "low_power_mode",
        "alert_pipeline_ready", "classifier_alert_pipeline_ready", "nursery_sound_pipeline_ready", "app_launched", "background_time_expired", "alarm_snapshot_failed", "alarm_snapshot_unavailable", "alarm_lock_probe_failed", "alarm_journal_failed", "alarm_attempts_upload_discarded", "monitoring_start_superseded", "foreground", "background", "monitoring_recovered_after_relaunch",
        "paired_successfully", "pairing_created", "pairing_failed", "credential_failed", "metadata_load_failed",
        "monitoring_started", "monitoring_stopped", "monitoring_paused", "monitoring_start_failed", "microphone_permission_denied",
        "test_push_queued", "audio_active", "audio_recovering", "audio_interrupted", "audio_stalled", "audio_recovery_limit",
        "audio_interruption_began", "audio_interruption_ended", "audio_other_playing", "audio_other_stopped", "audio_reactivation_recovered", "audio_reactivation_failed", "audio_route_changed", "audio_services_reset", "audio_engine_changed", "audio_capture_mode", "audio_capture_test", "audio_capture_restore_failed",
        "crying_started", "possible_cry", "crying_ended", "crying_resumed", "quiet_gap_started",
        "alert_threshold_reached", "classifier_alert_threshold_reached", "metadata_write_failed", "alert_apns_accepted", "alert_acknowledged",
        "alert_delivery_failed", "alert_rejected", "alert_uncertain", "alert_blocked", "alert_server_pending", "alert_retry_scheduled", "alert_retry_after_recovery",
        "alert_resolved", "alert_held_for_monitoring_report", "monitoring_failure_alert_queued", "monitoring_failure_alert_cleared",
        "alert_hold_released_server_started", "device_registration_rejected", "device_reregistration_failed", "device_reregistered", "credential_save_failed",
        "test_push_apns_accepted", "heartbeat_retry_scheduled", "heartbeat_recovered", "settings_synced",
        "settings_sync_failed", "parent_status_failed", "parent_status_recovered", "backend_unavailable",
        "network_available", "network_unavailable", "push_token_received", "push_token_uploaded", "push_token_upload_failed", "push_token_missing_on_server", "push_received",
        "notification_permission_allowed", "notification_permission_denied", "notification_permission_failed",
        "notification_sound_permission_before_request", "notification_alert_permission", "notification_sound_permission", "notification_time_sensitive_permission", "notification_wake_problems",
        "parent_connection_warning_armed", "parent_connection_warning_cancelled", "parent_connection_warning_failed",
        "push_registration_failed", "local_notification_scheduled", "local_notification_failed", "watch_sync_failed", "watch_token_synced",
        "watch_notification_authorization", "watch_alert_permission", "watch_sound_permission", "watch_time_sensitive_permission",
        "watch_payload_unrecognized", "watch_foreground_notification", "watch_haptic_started", "watch_haptic_requested", "watch_haptic_stopped", "watch_haptic_inactive", "watch_acknowledgement_requested",
        "watch_acknowledged", "watch_acknowledgement_discarded", "watch_activation_failed", "watch_activated", "watch_reachable", "watch_unreachable",
        "watch_snapshot_failed", "watch_snapshot_received", "watch_command_queued", "watch_command_failed", "watch_push_received",
        "monitoring_start_blocked_safety", "monitoring_start_blocked_storage", "test_push_failed",
        "acknowledgement_failed", "connection_preferences_failed", "device_removal_failed",
        "calibration_failed", "listener_status_failed", "monitoring_control_failed", "resume_alerts_failed", "stop_alerts_failed", "timeline_failed"
    ]
    init(directory: URL? = nil) {
        let folder = directory ?? (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
        url = folder?.appendingPathComponent("diagnostics.txt")
        batteryDrain = BatteryDrainLog(directory: folder)
        #if os(iOS)
        soundAnalysis = SoundAnalysisLog(directory: folder)
        #endif
        benchmark = BackgroundBenchmark(directory: folder)
        do {
            guard let folder, let url else { persistenceAvailable = false; return }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                let text = try String(contentsOf: url, encoding: .utf8)
                let saved = text.components(separatedBy: "\n").filter { !$0.isEmpty }
                persistedLineCount = saved.count
                lines = Array(saved.suffix(Self.maximumLines))
                evictedRecords = max(0, saved.count - Self.maximumLines)
                watchTraceKeys = Set(lines.compactMap(WatchAlertTrace.key(in:)))
            }
        } catch { readFailures += 1; persistenceAvailable = false; persistenceFailure = Self.errorDetails(error) }
    }
    func battery(batteryLevel: Double?, powerConnected: Bool?, monitoring: Bool, audioActive: Bool,
                 lowPowerMode: Bool, appActive: Bool, at now: Date) {
        batteryDrain.record(batteryLevel: batteryLevel, powerConnected: powerConnected, monitoring: monitoring,
                            audioActive: audioActive, lowPowerMode: lowPowerMode, appActive: appActive, at: now)
    }
    func record(_ event: String, code: Int? = nil, error: (any Error)? = nil) {
        // Enforced allowlist: callers cannot accidentally append an exception, token or URL.
        guard Self.events.contains(event) else { return }
        let repetitive: Set<String> = ["alert_retry_scheduled", "alert_uncertain", "alert_blocked", "alert_server_pending",
                                      "heartbeat_retry_scheduled", "settings_sync_failed", "parent_status_failed",
                                      "backend_unavailable", "push_token_upload_failed", "watch_sync_failed", "watch_snapshot_failed", "watch_snapshot_received",
                                      "listener_status_failed", "monitoring_start_blocked_storage", "monitoring_start_blocked_safety",
                                      "parent_connection_warning_armed", "parent_connection_warning_failed", "watch_payload_unrecognized",
                                      "alert_held_for_monitoring_report", "memory_warning"]
        // State re-read on every foreground: keep the first value and any change.
        let states: Set<String> = ["notification_sound_permission_before_request", "notification_alert_permission",
                                   "notification_sound_permission", "notification_time_sensitive_permission", "notification_wake_problems",
                                   "notification_permission_allowed", "notification_permission_denied", "push_token_uploaded",
                                   "thermal_state", "low_power_mode"]
        let details = error.map { Self.errorDetails($0) } ?? ""
        let fingerprint = "event_\(event)_\(code ?? 0)_\(details)"
        if states.contains(event) {
            let key = "state_\(event)"
            if lastStates[key] == fingerprint { deduplicatedRecords += 1; return }
            lastStates[key] = fingerprint
        }
        if repetitive.contains(event), let last = recent[fingerprint], Date().timeIntervalSince(last) < 60 { sampledRecords += 1; return }
        recent[fingerprint] = Date()
        append(event + (code.map { " code=\($0)" } ?? "") + (details.isEmpty ? "" : " " + details))
    }
    #if os(iOS)
    func inactivityRestart(_ event: InactivityRestartEvent) { append(event.logLine) }
    #endif
    /// What this process started as. iOS also launches Crib in the background for a
    /// push or refresh, and after a crash or restart; only fixed tokens and numbers.
    func launchContext(appState: String, protectedDataAvailable: Bool?, role: String?, paired: Bool,
                       monitoringInterruptedAt: Date?, lowPowerMode: Bool, thermalState: Int) {
        var entry = "launch_context app_state=\(["active", "inactive", "background"].contains(appState) ? appState : "unknown")"
        entry += " protected_data=\(protectedDataAvailable.map(String.init) ?? "unknown")"
        entry += " role=\(role.flatMap { ["listener", "parent"].contains($0) ? $0 : nil } ?? "unset") paired=\(paired)"
        // Monitoring was on when the previous process last saved its state.
        entry += " monitoring_interrupted=\(monitoringInterruptedAt != nil)"
        if let at = monitoringInterruptedAt { entry += " monitoring_last_observed_at=\(at.formatted(Self.timestampStyle))" }
        entry += " low_power=\(lowPowerMode) thermal=\((0...3).contains(thermalState) ? String(thermalState) : "unknown")"
        append(entry + " " + Self.buildFields)
    }
    /// A monitoring change on the Listener: which iPhone asked for it, and why it stopped.
    func monitoring(_ change: String, source: String, commandID: UUID? = nil, reason: String? = nil) {
        guard ["started", "paused", "stopped"].contains(change), ["local", "remote", "automatic"].contains(source) else { return }
        var entry = "monitoring_\(change) source=\(source)"
        if let commandID { entry += " command_id=\(commandID.uuidString.lowercased())" }
        if let reason, ["user", "role_change", "unpair", "pairing_changed", "audio_stalled"].contains(reason) { entry += " reason=\(reason)" }
        append(entry)
    }
    /// A remote Start or Pause. The command UUID is the same on the Parent, the
    /// server's `monitoring_commands` row and the Listener.
    func monitoringCommand(phase: String, role: String, enabled: Bool? = nil, commandID: UUID? = nil, error: (any Error)? = nil) {
        guard ["parent", "listener"].contains(role),
              ["requested", "accepted", "confirmed", "timed_out", "failed", "gated", "unpaired", "received", "applied", "not_applied"].contains(phase) else { return }
        var entry = "monitoring_command phase=\(phase) role=\(role)"
        if let enabled { entry += " enabled=\(enabled)" }
        if let commandID { entry += " command_id=\(commandID.uuidString.lowercased())" }
        if let error { entry += " " + Self.errorDetails(error) }
        append(entry)
    }
    /// A caregiver role, availability or escalation change made on this iPhone.
    /// Only the changed fields are written; `revision` matches the server's row.
    func caregiverDuty(phase: String, revision: Int, primaryIsSelf: Bool? = nil, secondaryEnabled: Bool? = nil,
                       escalationSeconds: Int? = nil, error: (any Error)? = nil) {
        guard ["requested", "confirmed", "failed"].contains(phase) else { return }
        var entry = "caregiver_duty phase=\(phase) revision=\(revision)"
        if let primaryIsSelf { entry += " primary=\(primaryIsSelf ? "self" : "other")" }
        if let secondaryEnabled { entry += " secondary_enabled=\(secondaryEnabled)" }
        if let escalationSeconds { entry += " escalation_seconds=\(escalationSeconds)" }
        if let error { entry += " " + Self.errorDetails(error) }
        append(entry)
    }
    /// The app's version and, when the build supplied one, the commit it was built from.
    private static var buildFields: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "version=\(bundleValue("CFBundleShortVersionString", "^[0-9.]{1,16}$")) build=\(bundleValue("CFBundleVersion", "^[0-9.]{1,16}$"))"
            + " build_ref=\(buildRef) os=\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    }
    /// `CRIB_BUILD_REF` at build time: a commit hash, or `unknown` when none was passed.
    private static var buildRef: String { bundleValue("CribBuildRef", "^[0-9a-f]{7,40}(-dirty)?$") }
    private static func bundleValue(_ key: String, _ pattern: String) -> String {
        guard let text = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              text.range(of: pattern, options: .regularExpression) != nil else { return "unknown" }
        return text
    }
    func alertRequestStarted(eventID: UUID, clientRequestID: UUID) {
        append("alert_upload phase=started event_id=\(eventID.uuidString.lowercased()) client_request_id=\(clientRequestID.uuidString.lowercased())")
    }
    #if os(iOS)
    func classifierFailure(_ failure: SoundClassificationFailure, appActive: Bool, at now: Date = Date()) {
        classifierEvent(.unavailable(at: now, failure: failure, captureID: failure.captureID), appActive: appActive, at: now)
    }
    func classifierRecovered(_ score: SoundClassificationObservation, appActive: Bool) {
        classifierEvent(.result(score), appActive: appActive, at: score.observedAt)
    }
    func resetClassifierRecovery() {
        classifierRecovery = .init(); lastClassifierFailure = nil; suppressedClassifierFailures = 0
    }
    func classifierEvent(_ event: SoundClassificationEvent, appActive: Bool, at now: Date = Date()) {
        // The CSV retains raw late events. A retired capture's failure must not
        // reopen/suppress the current operational recovery episode.
        if case let .unavailable(_, failure, id, _, _) = event,
           !classifierRecovery.acceptsFailure(captureID: id ?? failure?.captureID) { return }
        let recovery = classifierRecovery.consume(event, at: now)
        if case let .unavailable(at, failure?, captureID, retry, eventActive) = event {
            recordClassifierFailure(failure, captureID: captureID, retry: retry, appActive: eventActive ?? appActive, at: at)
        } else if let recovery, case .result(let score) = event {
            append("classifier_recovered capture_id=\(score.captureID.uuidString.lowercased()) app_active=\(appActive) "
                   + recovery + " suppressed_failures=\(suppressedClassifierFailures)")
            lastClassifierFailure = nil; suppressedClassifierFailures = 0
        }
    }
    private func recordClassifierFailure(_ failure: SoundClassificationFailure, captureID: UUID?, retry: Int?,
                                         appActive: Bool, at now: Date) {
        // Timing/capture counters change on every attempt; exclude them from
        // the sampling key so a persistent stall cannot flood the short log.
        let fingerprint = failure.diagnosticFingerprint + ";app_active=\(appActive)"
        if let last = lastClassifierFailure, last.fingerprint == fingerprint,
           now.timeIntervalSince(last.at) >= 0, now.timeIntervalSince(last.at) < 60 {
            suppressedClassifierFailures += 1; sampledRecords += 1; return
        }
        var entry = "classifier_failure " + failure.diagnosticDetails + " app_active=\(appActive)"
        if let id = captureID ?? failure.captureID { entry += " capture_id=\(id.uuidString.lowercased())" }
        entry += " failure_at=\(now.formatted(Self.timestampStyle))"
        if let retry { entry += " retry_after_s=\(min(30, max(0, retry)))" }
        if let pending = classifierRecovery.pendingDetails(at: now) { entry += " " + pending }
        entry += " suppressed_failures=\(suppressedClassifierFailures)"
        append(entry)
        lastClassifierFailure = (fingerprint, now); suppressedClassifierFailures = 0
    }
    #endif
    /// Fixed vocabulary and bounded values only. Never accept a control token,
    /// device identity, audio samples, raw socket message, or error description.
    func nurserySound(phase: String, role: String? = nil, origin: String? = nil,
                      commandID: UUID? = nil, playbackID: UUID? = nil, action: String? = nil,
                      sound: String? = nil, timerMinutes: Int? = nil, volume: Double? = nil,
                      playing: Bool? = nil, remainingSeconds: Double? = nil, reason: String? = nil,
                      elapsedMS: Int? = nil, captureMode: String? = nil, error: (any Error)? = nil) {
        guard ["requested", "received", "sent", "applying", "applied", "confirmed", "rejected", "duplicate",
               "timed_out", "cancelled", "failed", "audio_applying", "audio_applied", "audio_failed", "started",
               "stop_requested", "stopped", "capture_restored", "capture_restore_failed"].contains(phase) else { return }
        var entry = "nursery_sound phase=\(phase)"
        if let role, ["parent", "listener"].contains(role) { entry += " role=\(role)" }
        if let origin, ["local", "remote"].contains(origin) { entry += " origin=\(origin)" }
        if let commandID { entry += " command_id=\(commandID.uuidString.lowercased())" }
        if let playbackID { entry += " playback_id=\(playbackID.uuidString.lowercased())" }
        if let action, ["play", "stop", "updateSettings"].contains(action) { entry += " action=\(action)" }
        if let sound, ["whiteNoise", "twinkleTwinkle"].contains(sound) { entry += " sound=\(sound)" }
        if let timerMinutes, [5, 10, 20, 30, 60].contains(timerMinutes) { entry += " timer_minutes=\(timerMinutes)" }
        if let volume, volume.isFinite, (0...1).contains(volume) { entry += " volume_percent=\(Int((volume * 100).rounded()))" }
        if let playing { entry += " playing=\(playing)" }
        if let remainingSeconds, remainingSeconds.isFinite, (0...3600).contains(remainingSeconds) {
            entry += " remaining_seconds=\(Int(ceil(remainingSeconds)))"
        }
        let reasons = ["user_stop", "timer_expired", "microphone_stop", "interruption", "route_change", "media_services_reset",
                       "engine_configuration_changed", "playback_failed", "start_failed", "replaced", "expired", "unavailable",
                       "playbackFailed", "background_blocked", "backgroundBlocked", "connection_lost", "context_changed", "confirmation_timeout", "transport", "superseded", "invalid_message"]
        if let reason, reasons.contains(reason) { entry += " reason=\(reason)" }
        if let elapsedMS { entry += " elapsed_ms=\(min(3_600_000, max(0, elapsedMS))) elapsed_source=monotonic" }
        if let captureMode, ["measurement", "voiceChat", "playback", "inactive"].contains(captureMode) { entry += " capture_mode=\(captureMode)" }
        if let error { entry += " " + Self.errorDetails(error) }
        // One repeated duplicate cannot evict the useful command history.
        if phase == "duplicate" {
            let key = "nursery_duplicate_\(role ?? "")"
            if recent[key].map({ Date().timeIntervalSince($0) < 60 }) == true { sampledRecords += 1; return }
            recent[key] = Date()
        }
        append(entry)
    }
    func liveSound(phase: String, role: String, connectionID: UUID? = nil, commandID: UUID? = nil, reason: String? = nil,
                   closeCode: Int? = nil, httpStatus: Int? = nil, retrySeconds: Int? = nil,
                   elapsedMS: Int? = nil, error: (any Error)? = nil) {
        guard ["parent", "listener"].contains(role),
              ["connecting", "connected", "recovered", "peer_changed", "disconnected", "failed", "retrying", "send_failed"].contains(phase) else { return }
        var entry = "live_sound phase=\(phase) role=\(role)"
        if let connectionID { entry += " connection_id=\(connectionID.uuidString.lowercased())" }
        if let commandID { entry += " command_id=\(commandID.uuidString.lowercased())" }
        let safeReason = reason.flatMap { ["transport", "decoding", "invalid_message", "keepalive_timeout", "keepalive_send",
            "send_timeout", "levels_send", "sound_state_send", "command_send", "requested", "connection_closed",
            "frame_too_large"].contains($0) ? $0 : nil }
        if let safeReason { entry += " reason=\(safeReason)" }
        if let closeCode, (1000...4999).contains(closeCode) { entry += " close_code=\(closeCode)" }
        if let httpStatus, (100...599).contains(httpStatus) { entry += " http_status=\(httpStatus)" }
        if let retrySeconds, (1...15).contains(retrySeconds) { entry += " retry_seconds=\(retrySeconds)" }
        if let elapsedMS { entry += " elapsed_ms=\(min(86_400_000, max(0, elapsedMS))) elapsed_source=monotonic" }
        let details = error.map { Self.errorDetails($0) } ?? ""
        if !details.isEmpty { entry += " " + details }
        let failureKey = "live_sound_failure_\(role)"
        if phase == "recovered" { recent = recent.filter { !$0.key.hasPrefix("live_sound_sample_\(role)_") } }
        if ["failed", "send_failed", "connecting", "retrying"].contains(phase) || (phase == "disconnected" && safeReason != "requested") {
            let key = "live_sound_sample_\(role)_\(phase)_\(safeReason ?? "")_\(closeCode ?? 0)_\(httpStatus ?? 0)_\(retrySeconds ?? 0)_\(details)"
            if recent[key].map({ Date().timeIntervalSince($0) < 60 }) == true { sampledRecords += 1; return }
            recent[key] = Date()
        }
        // Retain the first fault and the first recovery, without heartbeat/ping rows.
        if phase == "failed" || phase == "send_failed" { recent[failureKey] = Date() }
        if phase == "recovered" { recent.removeValue(forKey: failureKey) }
        append(entry)
    }
    func network(operation: String, outcome: String, status: Int? = nil, requestID: UUID? = nil,
                 elapsedMS: Int, storageUnavailable: Bool = false, error: (any Error)? = nil, eventID: UUID? = nil, benchmarkAttempt: UUID? = nil, serverDiagnosticMS: Int? = nil, diagnosticState: String? = nil,
                 metrics: DiagnosticNetworkTiming? = nil, clock: DiagnosticClockSample? = nil, monotonic: Bool = false, clientRequestID: UUID? = nil) {
        let operations: Set<String> = ["alarm_scheduled", "alarm_attempts", "alarm_settings", "alert_test_status", "register", "pairing_create", "pairing_claim", "push_token", "watch_token", "heartbeat", "alert", "status", "timeline", "monitoring", "monitoring_complete", "caregiver_duty", "settings", "acknowledge", "test_push", "connection_preferences", "unpair", "delete_device", "resume_alerts", "stop_alerts"]
        guard operations.contains(operation), ["ok", "http_error", "transport_error", "decode_error", "encode_error", "cancelled", "invalid_response"].contains(outcome) else { return }
        if operation == "status" {
            benchmark.requestFinished(benchmarkAttempt, outcome: outcome, requestID: requestID, status: status, elapsedMS: elapsedMS)
        }
        // Routine successes are sampled; preserve a failure and its first recovery.
        let failureKey = "failure_\(operation)"
        let details = error.map { Self.errorDetails($0) } ?? ""
        let fingerprint = "network_\(operation)_\(outcome)_\(status ?? 0)_\(details)"
        let recovered = outcome == "ok" && recent.removeValue(forKey: failureKey) != nil
        if outcome != "ok" { recent[failureKey] = Date() }
        // Polls and the per-foreground token refresh: failures and slow requests are always kept.
        let routine = ["status", "heartbeat", "timeline", "alert_test_status", "push_token"].contains(operation)
        let sample = outcome == "ok" ? routine : operation != "alert"
        if sample, elapsedMS < 2000, !recovered, !storageUnavailable, (serverDiagnosticMS ?? 0) < 2000, let last = recent[fingerprint], Date().timeIntervalSince(last) < (outcome == "ok" ? 900 : 60) { sampledRecords += 1; return }
        recent[fingerprint] = Date()
        var entry = "network operation=\(operation) outcome=\(outcome) elapsed_ms=\(max(0, elapsedMS))"
        if let status { entry += " status=\(status)" }
        if let requestID { entry += " request_id=\(requestID.uuidString.lowercased())" }
        if operation == "alert", let eventID { entry += " event_id=\(eventID.uuidString.lowercased())" }
        if operation == "alert", let clientRequestID { entry += " client_request_id=\(clientRequestID.uuidString.lowercased())" }
        if storageUnavailable { entry += " server_diagnostics=unavailable" }
        else if let diagnosticState, ["queued", "sampled"].contains(diagnosticState) { entry += " server_diagnostics=\(diagnosticState)" }
        if let serverDiagnosticMS, (0...3_600_000).contains(serverDiagnosticMS) { entry += " server_diagnostic_ms=\(serverDiagnosticMS)" }
        if monotonic { entry += " elapsed_source=monotonic" }
        if let clock, clock.isValid { entry += clock.fields }
        else if monotonic { entry += " clock_sample=unavailable" }
        if elapsedMS >= 2000 || outcome != "ok" { entry += metrics?.fields ?? " network_metrics=unavailable" }
        if !details.isEmpty { entry += " " + details }
        append(entry)
    }
    func clockCalibration(_ outcome: DiagnosticClockCalibration) {
        let now = Date(), key = "clock_calibration_\(outcome.rawValue)"
        guard recent[key].map({ now.timeIntervalSince($0) >= 60 }) ?? true else { return }
        recent[key] = now
        append("clock_calibration outcome=\(outcome.rawValue)")
    }
    func observeClock(_ sample: DiagnosticClockSample?) {
        latestClockSample = sample?.isValid == true ? sample : nil
        // HTTP samples share the network row. The Watch has no such row, so
        // retain one bridge estimate per 5 minutes using bounded live exchanges.
        if let sample = latestClockSample, sample.source == .phoneBridge {
            let now = Date(),key = "watch_clock_estimate"
            if recent[key].map({ now.timeIntervalSince($0) >= 300 }) ?? true {
                recent[key] = now; append("clock_estimate" + sample.fields)
            }
        }
    }
    func notificationRemovals(_ removals: [DiagnosticNotificationRemoval]) {
        let now = Date().formatted(Self.timestampStyle)
        let entries = removals.map { removal in
            "\(now) notification_cleanup event_id=\(removal.eventID.uuidString.lowercased()) episode_id=\(removal.episodeID.uuidString.lowercased()) reason=\(removal.reason.rawValue) location=\(removal.pending ? "pending" : "delivered") action=removal_requested" + DiagnosticCorrelation.fields(reference: removal.reference, attempt: removal.attempt)
        }
        if !entries.isEmpty { appendLines(entries) }
    }
    func phoneNotification(eventID: UUID, episodeID: UUID, deliveredAt: Date, interruptionLevel: Int, phase: String,
        payloadHasSound: Bool? = nil, presentationOptions: UInt? = nil, applicationState: Int? = nil,
        protectedDataAvailable: Bool? = nil) {
        guard ["foreground", "opened", "retained"].contains(phase), (0...3).contains(interruptionLevel) else { return }
        let delivered = deliveredAt.timeIntervalSince1970 * 1000
        guard delivered.isFinite, abs(delivered) < 9e15 else { return }
        let key = "\(eventID)|\(phase)"
        guard phoneReceiptKeys.insert(key).inserted else { return }
        if phoneReceiptKeys.count > 512 { phoneReceiptKeys = [key] }
        var context = ""
        if let payloadHasSound { context += " payload_has_sound=\(payloadHasSound)" }
        if let presentationOptions { context += " presentation_options=\(presentationOptions)" }
        if let applicationState, (0...2).contains(applicationState) { context += " application_state=\(applicationState)" }
        if let protectedDataAvailable { context += " protected_data_available=\(protectedDataAvailable)" }
        append("phone_notification phase=\(phase) event_id=\(eventID.uuidString.lowercased()) episode_id=\(episodeID.uuidString.lowercased()) delivered_at_ms=\(Int64(delivered.rounded())) interruption_level=\(interruptionLevel)" + context)
    }
    private var coverageFields: String {
        "scope=process process_id=\(processID.uuidString.lowercased()) sampled_records=\(sampledRecords) deduplicated_records=\(deduplicatedRecords) evicted_records=\(evictedRecords) read_failures=\(readFailures) write_failures=\(writeFailures) write_recoveries=\(writeRecoveries)"
    }
    func checkpointCoverage() {
        recordsSinceCheckpoint = 0
        append("diagnostic_coverage " + coverageFields)
    }
    func alertPersisted(_ alert: CryAlert, at now: Date, elapsedMS: Int) {
        alertOutbox(alert, phase: "persisted", at: now, extra: " persistence_ms=\(max(0, elapsedMS))")
    }
    func alertUploadStarted(_ alert: CryAlert, attempt: Int, at now: Date) {
        alertOutbox(alert, phase: "upload_started", at: now, extra: " attempt=\(max(1, attempt))")
    }
    /// The server's decision for this event. "acknowledged" includes uploads silenced
    /// by a snooze or Stop, which then leave the outbox; keep that tied to the event.
    func alertReceipt(_ alert: CryAlert, status: String, at now: Date) {
        let known: Set<String> = ["sent", "resolved", "acknowledged", "failed", "uncertain", "blocked", "pending", "sending", "request_failed", "rejected"]
        alertOutbox(alert, phase: "receipt", at: now, extra: " status=\(known.contains(status) ? status : "other")")
    }
    private func alertOutbox(_ alert: CryAlert, phase: String, at now: Date, extra: String) {
        let created = alert.createdAt.timeIntervalSince1970 * 1000, observed = now.timeIntervalSince1970 * 1000
        guard created.isFinite, observed.isFinite, abs(created) < 9e15, abs(observed) < 9e15 else { return }
        let age = Int64(observed.rounded()) - Int64(created.rounded())
        append("alert_outbox phase=\(phase) event_id=\(alert.eventId.uuidString.lowercased()) generated_at_ms=\(Int64(created.rounded())) observed_at_ms=\(Int64(observed.rounded())) age_ms=\(age)" + extra + (age < 0 ? " clock_order=check" : ""))
    }
    func silentCryAlarm(phase: String, eventID: UUID? = nil, appActive: Bool, operation: String? = nil, error: (any Error)? = nil) {
        guard ["received", "scheduled", "ignored", "duplicate", "failed", "snoozed", "ack_pending", "acknowledged"].contains(phase) else { return }
        let operations: Set<String> = ["set_enabled", "set_methods", "setting_sync", "reconcile_cancel", "cancel_tests", "cancel_all",
                                       "test_acknowledge", "acknowledge", "receive"]
        var entry = "silent_cry_alarm phase=\(phase) app_active=\(appActive)" + (eventID.map { " event_id=\($0.uuidString.lowercased())" } ?? "")
        if let operation, operations.contains(operation) { entry += " operation=\(operation)" }
        if let error { entry += " " + Self.errorDetails(error) }
        append(entry)
    }
    /// Changes that decide whether later alarms can be scheduled at all.
    func silentCryAlarmSetting(change: String, source: String, appWake: Bool? = nil, extensionMethod: Bool? = nil, reason: String? = nil) {
        guard ["enabled", "disabled", "enable_blocked", "methods_changed", "local_mute_cleared"].contains(change),
              ["user", "server", "role_change", "backend_changed", "unpaired", "server_resume"].contains(source) else { return }
        var entry = "silent_cry_alarm_setting change=\(change) source=\(source)"
        if let appWake { entry += " app_wake=\(appWake)" }
        if let extensionMethod { entry += " extension=\(extensionMethod)" }
        if let reason, ["unauthorized", "missing_asset"].contains(reason) { entry += " reason=\(reason)" }
        append(entry)
    }
    /// Every alarm this app removes, with why, so a vanished alarm can be explained.
    func silentCryAlarmCancelled(episodeID: UUID, eventID: UUID?, reason: String) {
        guard ["snoozed", "disabled", "test_stopped", "unpaired", "server_muted", "irrelevant", "setting_changed"].contains(reason) else { return }
        append("silent_cry_alarm_cancelled episode_id=\(episodeID.uuidString.lowercased())" + (eventID.map { " event_id=\($0.uuidString.lowercased())" } ?? "") + " reason=\(reason)")
    }
    /// Stop on an alarm, logged before anything else so an ignored Stop still leaves a line.
    func silentCryAlarmStop(episodeID: UUID, eventID: UUID?, isTest: Bool?, sinceAlarmMS: Int?, appActive: Bool) {
        append("silent_cry_alarm_stop episode_id=\(episodeID.uuidString.lowercased())" + (eventID.map { " event_id=\($0.uuidString.lowercased())" } ?? " record=missing")
            + " test=\(isTest.map(String.init) ?? "unknown") since_alarm_ms=\(sinceAlarmMS.map(String.init) ?? "unknown") app_active=\(appActive)")
    }
    /// AlarmKit state for an alarm this app owns, as observed while the app runs.
    func silentCryAlarmState(episodeID: UUID, eventID: UUID?, state: String, sinceAlarmMS: Int?, appActive: Bool) {
        guard ["scheduled", "countdown", "alerting", "paused", "removed", "unknown"].contains(state) else { return }
        append("silent_cry_alarm_state episode_id=\(episodeID.uuidString.lowercased())" + (eventID.map { " event_id=\($0.uuidString.lowercased())" } ?? "")
            + " state=\(state) since_alarm_ms=\(sinceAlarmMS.map(String.init) ?? "unknown") app_active=\(appActive)")
    }
    #if os(iOS)
    /// One line per AlarmKit attempt by either method, for comparing delays.
    func alarmAttempt(_ a: AlarmAttempt) {
        func ms(_ value: Int?) -> String { value.map(String.init) ?? "unknown" }
        func flag(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "unknown" }
        let ids = (a.eventID.map { " event_id=\($0.uuidString.lowercased())" } ?? "") + (a.episodeID.map { " episode_id=\($0.uuidString.lowercased())" } ?? "")
        append("alarm_attempt method=\(a.method.rawValue) outcome=\(a.outcome.rawValue)" + (a.reason.map { " reason=\($0)" } ?? "")
            + ids + " test=\(a.isTest) flags=\(a.flags.isEmpty ? "none" : a.flags.joined(separator: "+"))"
            + " push_to_start_ms=\(ms(a.pushToStartMS)) handler_ms=\(a.handlerMS) push_to_alarm_ms=\(ms(a.pushToAlarmMS))"
            + " charging=\(flag(a.conditions.charging)) battery=\(a.conditions.batteryLevel.map { String(Int($0 * 100)) } ?? "unknown")"
            + " low_power=\(a.conditions.lowPower) app_active=\(flag(a.conditions.appActive)) protected_data=\(flag(a.conditions.protectedDataAvailable))"
            + (a.detail.map { " detail=\($0.replacingOccurrences(of: " ", with: "_"))" } ?? "")
            + (a.snapshotAgeMS.map { " snapshot_age_ms=\($0)" } ?? "") + (a.evidenceApplied.map { " evidence_applied=\($0)" } ?? "")
            + " started_at=\(ISO8601DateFormatter().string(from: a.startedAt))")
    }
    func silentCryAlarmAttempt(phase: String, stage: SilentCryAlarmRequest.Stage, source: SilentCryAlarmRequest.Source,
                               attemptID: UUID, eventID: UUID?, episodeID: UUID? = nil,
                               reason: SilentCryAlarmRequest.Rejection? = nil, elapsedMS: Int,
                               appActive: Bool, protectedDataAvailable: Bool, backgroundTimeRemaining: Double,
                               requestAgeMS: Int? = nil, callbackAt: Date? = nil,
                               executionBudgetRemainingMS: Int? = nil, error: (any Error)? = nil) {
        guard ["entered", "started", "completed", "rejected", "duplicate", "scheduled", "failed", "cancelled", "fallback"].contains(phase) else { return }
        var entry = "silent_cry_alarm_attempt phase=\(phase) stage=\(stage.rawValue) source=\(source.rawValue) attempt_id=\(attemptID.uuidString.lowercased()) elapsed_ms=\(max(0, elapsedMS)) app_active=\(appActive) protected_data_available=\(protectedDataAvailable)"
        if let eventID { entry += " event_id=\(eventID.uuidString.lowercased())" }
        if let episodeID { entry += " episode_id=\(episodeID.uuidString.lowercased())" }
        if let reason { entry += " reason=\(reason.rawValue)" }
        if let requestAgeMS { entry += " request_age_ms=\(requestAgeMS)" }
        if let executionBudgetRemainingMS {
            entry += " execution_budget_remaining_ms=\(min(5_000, max(0, executionBudgetRemainingMS)))"
        }
        if let callbackAt {
            let value = callbackAt.timeIntervalSince1970 * 1000
            if value.isFinite, abs(value) < 9e15 { entry += " callback_at_ms=\(Int64(value.rounded()))" }
        }
        // UIKit uses a very large value when no finite deadline is reported.
        if backgroundTimeRemaining.isFinite, (0...86_400).contains(backgroundTimeRemaining) {
            entry += " background_remaining_ms=\(Int(backgroundTimeRemaining * 1000))"
        } else { entry += " background_remaining_ms=unknown" }
        if let error { entry += " " + Self.errorDetails(error) }
        append(entry)
    }
    func silentCryAlarmReceipt(phase: String, episodeID: UUID, eventID: UUID, cycleID: UUID) {
        guard ["queued", "confirmed", "deferred", "discarded"].contains(phase) else { return }
        append("silent_cry_alarm_receipt phase=\(phase) scope=schedule_acceptance episode_id=\(episodeID.uuidString.lowercased()) event_id=\(eventID.uuidString.lowercased()) cycle_id=\(cycleID.uuidString.lowercased())")
    }
    func silentCryAlarmReadiness(source: SilentCryAlarmRequest.ObservationSource, enabled: Bool,
                                 authorization: SilentCryAlarmRequest.Authorization, assetAvailable: Bool,
                                 credentialsAvailable: Bool, acknowledgementPending: Bool, locallyMuted: Bool, alarmCount: Int?,
                                 appActive: Bool, protectedDataAvailable: Bool, error: (any Error)? = nil) {
        let checksPassed = enabled && authorization == .authorized && assetAvailable && credentialsAvailable && !acknowledgementPending && !locallyMuted && alarmCount != nil
        var entry = "silent_cry_alarm_readiness source=\(source.rawValue) enabled=\(enabled) authorization=\(authorization.rawValue) asset_available=\(assetAvailable) credentials_available=\(credentialsAvailable) acknowledgement_pending=\(acknowledgementPending) locally_muted=\(locallyMuted) local_checks_passed=\(checksPassed) app_active=\(appActive) protected_data_available=\(protectedDataAvailable) server_eligibility=unchecked push_execution=unverified scheduling=untested"
        entry += alarmCount.map { " alarm_count=\(max(0, $0))" } ?? " alarm_count=unknown"
        if let error { entry += " " + Self.errorDetails(error) }
        append(entry)
    }
    #endif
    func watchAlert(_ trace: WatchAlertTrace) {
        watchAlerts([trace])
    }
    func watchAlerts(_ traces: [WatchAlertTrace]) {
        var entries: [String] = []
        for trace in traces {
            guard !watchTraceKeys.contains(trace.key) else { deduplicatedRecords += 1; continue }
            guard let entry = trace.entry else { continue }
            watchTraceKeys.insert(trace.key)
            entries.append("\(trace.observedAt.formatted(Self.timestampStyle)) \(entry) process_id=\(processID.uuidString.lowercased())" + (latestClockSample?.fields(at: trace.observedAt) ?? " clock_sample=unavailable"))
        }
        // A recovered Notification Center history needs only one atomic write.
        if !entries.isEmpty { appendLines(entries) }
    }
    /// Error descriptions, debug descriptions and userInfo can contain payloads, paths or secrets.
    /// Export only known categories, numeric codes and allowlisted schema keys, with a bounded cause chain.
    private static func errorDetails(_ error: any Error, depth: Int = 0) -> String {
        #if os(iOS)
        if let failure = error as? NurseryAudioFailure {
            return "stage=\(failure.stage.rawValue) " + (depth < 3 ? errorDetails(failure.underlying, depth: depth + 1) : "underlying=truncated")
        }
        if let failure = error as? MetadataStoreError {
            return "operation=metadata_\(failure.operation.rawValue) " + errorDetails(failure.underlyingError, depth: depth)
        }
        if let failure = error as? KeychainError {
            return "error=keychain domain=NSOSStatusErrorDomain code=\(failure.status)"
        }
        if error is AlertRejection { return "error=backend_http status=400 rejection=worker_validation" }
        if let failure = error as? BackendError {
            switch failure {
            case .message: return "error=backend_configuration_or_response"
            case .response(let status, _): return "error=backend_http status=\(status)"
            }
        }
        #endif
        if error is CancellationError { return "error=cancelled" }
        let nsError = error as NSError
        let domains: Set<String> = [NSCocoaErrorDomain, NSURLErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain,
                                   "AVFoundationErrorDomain", "com.apple.coreaudio.avfaudio", "AVAudioSessionErrorDomain",
                                   "WCErrorDomain", "UNErrorDomain", "CribService.Audio"]
        let domain = domains.contains(nsError.domain) ? nsError.domain : "other"
        var result = "domain=\(domain) code=\(nsError.code)"
        var context: DecodingError.Context?
        switch error {
        case DecodingError.keyNotFound(let key, let value):
            result += " error=decoding_key_not_found path=\(schemaPath(value.codingPath + [key]))"; context = value
        case DecodingError.valueNotFound(_, let value):
            result += " error=decoding_value_not_found path=\(schemaPath(value.codingPath))"; context = value
        case DecodingError.typeMismatch(_, let value):
            result += " error=decoding_type_mismatch path=\(schemaPath(value.codingPath))"; context = value
        case DecodingError.dataCorrupted(let value):
            result += " error=decoding_data_corrupted path=\(schemaPath(value.codingPath))"; context = value
        case EncodingError.invalidValue(_, let value):
            result += " error=encoding_invalid_value path=\(schemaPath(value.codingPath))"
            if depth < 3, let underlying = value.underlyingError {
                result += " underlying={\(errorDetails(underlying, depth: depth + 1))}"
            }
        default:
            // Stable descriptions for common failures; no interpolated system exception text.
            let reasons: [Int: String] = [
                NSFileNoSuchFileError: "file_not_found", NSFileReadNoPermissionError: "file_read_permission_denied",
                NSFileReadCorruptFileError: "file_read_corrupt", NSFileReadNoSuchFileError: "file_read_not_found",
                NSFileWriteNoPermissionError: "file_write_permission_denied", NSFileWriteOutOfSpaceError: "file_write_out_of_space",
                NSFileWriteVolumeReadOnlyError: "file_write_read_only"
            ]
            if nsError.domain == NSCocoaErrorDomain, let reason = reasons[nsError.code] { result += " error=\(reason)" }
            else if nsError.domain == "CribService.Audio" { result += " error=microphone_input_unavailable" }
        }
        if depth < 3, let underlying = context?.underlyingError ?? nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            result += " underlying={\(errorDetails(underlying, depth: depth + 1))}"
        }
        return result
    }
    private static func schemaPath(_ keys: [any CodingKey]) -> String {
        let allowed: Set<String> = [
            "configuration", "history", "current", "pending", "failedAlerts", "lastObservedAt", "wasMonitoring",
            "alertDuration", "quietResetDuration", "sensitivity", "repeatInterval", "absoluteThreshold",
            "id", "startedAt", "endedAt", "alertQueuedAt", "alertSentAt", "lastAlertQueuedAt", "maximumDBFS", "averageDBFS", "sampleCount",
            "alert", "attempts", "nextAttemptAt", "failedAt", "eventId", "episodeId", "listenerId", "type", "cryStartedAt",
            "durationSeconds", "createdAt", "isRepeat", "isTest", "paired", "pairingID", "watchPushRegistered", "phonePushRegistered",
            "connectionAlertsEnabled", "connectionAlertDelay", "listenerConfiguration", "lastHeartbeat", "serverTime", "nextHeartbeatExpectedAt", "monitoring", "batteryLevel", "powerConnected",
            "state", "currentEpisode", "episodes", "alerts", "status", "acknowledgedAt", "deliveryTarget", "ok", "expiresAt",
            "deviceId", "role", "registered", "updatedAt", "parentMode", "message", "acknowledgedEventId", "kind",
            "settings", "sound", "volume", "timerMinutes", "action", "restartTimer", "playing", "remainingSeconds", "commandID", "controlToken", "requestID"
        ]
        return "$" + keys.prefix(12).map { key in
            if let index = key.intValue, index >= 0 { return "[\(index)]" }
            return "." + (allowed.contains(key.stringValue) ? key.stringValue : "<redacted>")
        }.joined() + (keys.count > 12 ? ".<truncated>" : "")
    }
    private func append(_ event: String) {
        appendLines(["\(Date().formatted(Self.timestampStyle)) \(event)"])
    }
    private func appendLines(_ entries: [String]) {
        var entries = entries
        recordsSinceCheckpoint += entries.count
        if recordsSinceCheckpoint >= 1000 {
            recordsSinceCheckpoint = 0
            entries.append("\(Date().formatted(Self.timestampStyle)) diagnostic_coverage " + coverageFields)
        }
        lines.append(contentsOf: entries)
        if lines.count > Self.maximumLines {
            evictedRecords += lines.count - Self.maximumLines
            for line in lines.prefix(lines.count - Self.maximumLines) {
                if let key = WatchAlertTrace.key(in: line) { watchTraceKeys.remove(key) }
            }
            lines = Array(lines.suffix(Self.maximumLines))
        }
        do {
            guard let url else { writeFailures += 1; persistenceAvailable = false; return }
            // Append only the new rows. Compact occasionally, rather than rewriting
            // several MB on every notification. The plain-text file stays directly
            // readable; its temporary overlap is bounded to 1,000 older rows.
            if !storagePrepared || persistedLineCount + entries.count > Self.maximumLines + Self.compactionSlack
                || !FileManager.default.fileExists(atPath: url.path) {
                let data = Data(lines.joined(separator: "\n").utf8)
            #if os(iOS) || os(watchOS)
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
                try data.write(to: url, options: .atomic)
            #endif
                var protectedURL = url
                var values = URLResourceValues(); values.isExcludedFromBackup = true
                try protectedURL.setResourceValues(values)
                persistedLineCount = lines.count
                storagePrepared = true
            } else {
                let file = try FileHandle(forWritingTo: url)
                defer { try? file.close() }
                let offset = try file.seekToEnd()
                try file.write(contentsOf: Data(((offset > 0 ? "\n" : "") + entries.joined(separator: "\n")).utf8))
                persistedLineCount += entries.count
            }
            if !persistenceAvailable { writeRecoveries += 1 }
            persistenceAvailable = true; persistenceFailure = nil
        } catch {
            // A failed append may be partial. Repair from the bounded in-memory
            // snapshot on the next write instead of appending to uncertain data.
            storagePrepared = false
            writeFailures += 1
            persistenceAvailable = false; persistenceFailure = Self.errorDetails(error)
        }
    }
    private var exportHeader: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        var classifierPending = ""
        #if os(iOS)
        if let pending = classifierRecovery.pendingDetails(at: Date()) {
            classifierPending = "classifier_recovery_pending " + pending + " suppressed_failures=\(suppressedClassifierFailures)\n"
        }
        #endif
        return "Crib Service diagnostics · app=\(version) build=\(build) build_ref=\(Self.buildRef) os=\(ProcessInfo.processInfo.operatingSystemVersionString)\npersistence=\(persistenceAvailable ? "available" : "unavailable")\n"
            + "retention_limit=\(Self.maximumLines) retained_lines=\(lines.count)\n"
            + "first_record_at=\(coverageDate(lines.first)) last_record_at=\(coverageDate(lines.last))\n"
            + "diagnostic_coverage " + coverageFields + "\n"
            + (latestClockSample?.fields(at: Date()) ?? "clock_sample=unavailable") + "\n"
            + classifierPending
            + (persistenceFailure.map { "diagnostic_storage_error \($0)\n" } ?? "")
    }
    private func coverageDate(_ line: String?) -> String {
        guard let text = line?.split(separator: " ").first else { return "none" }
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: String(text)) { return date.formatted(Self.timestampStyle) }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: String(text))?.formatted(Self.timestampStyle) ?? "unknown"
    }
    var recentExport: String { exportHeader + lines.joined(separator: "\n") }
    var previewExport: String {
        exportHeader + "Showing latest \(min(200, lines.count)) retained lines. Full history is available in the diagnostic log.\n"
            + lines.suffix(200).joined(separator: "\n")
    }
    var export: String { recentExport + "\n\n" + batteryDrain.export }
}
