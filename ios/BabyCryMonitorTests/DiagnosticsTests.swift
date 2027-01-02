#if !canImport(MonitorCore)
import Foundation
import XCTest
@testable import BabyCryMonitor

extension DiagnosticsTests {
    @MainActor func testLaunchContextAndMonitoringProvenanceUseFixedVocabulary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory), id = UUID(), interrupted = Date(timeIntervalSince1970: 1_800_000_000)
        log.launchContext(appState: "background", protectedDataAvailable: false, role: "listener", paired: true,
                          monitoringInterruptedAt: interrupted, lowPowerMode: false, thermalState: 1)
        let launch = try XCTUnwrap(log.lines.last)
        XCTAssertTrue(launch.contains("launch_context app_state=background protected_data=false role=listener paired=true monitoring_interrupted=true monitoring_last_observed_at=2027-01-15T08:00:00.000Z low_power=false thermal=1 version="))
        XCTAssertNotNil(launch.range(of: " build=[0-9.]+ build_ref=(unknown|[0-9a-f]{7,40}(-dirty)?) os=[0-9]+\\.[0-9]+\\.[0-9]+$", options: .regularExpression),
                        "A commit when the build passed one, otherwise unknown")
        log.launchContext(appState: "private state", protectedDataAvailable: nil, role: "private role", paired: false,
                          monitoringInterruptedAt: nil, lowPowerMode: true, thermalState: 99)
        XCTAssertTrue(log.lines.last!.contains("launch_context app_state=unknown protected_data=unknown role=unset paired=false monitoring_interrupted=false low_power=true thermal=unknown"))
        log.monitoring("started", source: "remote", commandID: id)
        XCTAssertTrue(log.lines.last!.hasSuffix("monitoring_started source=remote command_id=\(id.uuidString.lowercased())"))
        log.monitoring("stopped", source: "automatic", reason: "audio_stalled")
        XCTAssertTrue(log.lines.last!.hasSuffix("monitoring_stopped source=automatic reason=audio_stalled"))
        log.monitoring("stopped", source: "local", reason: "private reason")
        XCTAssertTrue(log.lines.last!.hasSuffix("monitoring_stopped source=local"))
        let count = log.lines.count
        log.monitoring("exploded", source: "local"); log.monitoring("started", source: "someone")
        log.monitoringCommand(phase: "private", role: "parent"); log.monitoringCommand(phase: "requested", role: "stranger")
        XCTAssertEqual(log.lines.count, count, "Unknown values are dropped, never written")
        log.monitoringCommand(phase: "failed", role: "parent", enabled: true, commandID: id,
                              error: URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "private-description"]))
        XCTAssertTrue(log.lines.last!.contains("monitoring_command phase=failed role=parent enabled=true command_id=\(id.uuidString.lowercased()) domain=NSURLErrorDomain code=-1001"))
        XCTAssertFalse(log.export.contains("private"))
        XCTAssertTrue(DiagnosticLog(directory: directory).lines.contains { $0.contains("monitoring_command phase=failed") }, "The lines are saved")
    }
    @MainActor func testLifecycleAndDeviceConditionLinesKeepChangesAndSampleRepeats() {
        let log = DiagnosticLog(directory: URL(fileURLWithPath: "/dev/null"))
        for code in [0, 0, 2, 2, 0] { log.record("thermal_state", code: code) }
        XCTAssertEqual(log.lines.filter { $0.contains("thermal_state") }.map { String($0.split(separator: " ").last!) }, ["code=0", "code=2", "code=0"])
        for code in [1, 1, 0] { log.record("low_power_mode", code: code) }
        XCTAssertEqual(log.lines.filter { $0.contains("low_power_mode") }.count, 2)
        for _ in 0..<5 { log.record("memory_warning") }
        XCTAssertEqual(log.lines.filter { $0.contains("memory_warning") }.count, 1, "A burst of warnings is one line a minute")
        log.record("app_terminating")
        XCTAssertTrue(log.lines.last!.hasSuffix("app_terminating"))
    }

    @MainActor func testLockProbeFailureKeepsErrorCodeWithoutPrivatePaths() {
        let log = DiagnosticLog(directory: URL(fileURLWithPath: "/dev/null"))
        let secret = "/private/lock-probe-path"
        let error = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteNoPermission.rawValue,
                            userInfo: [NSLocalizedDescriptionKey: secret, NSFilePathErrorKey: secret])
        log.record("alarm_lock_probe_failed", error: error)
        XCTAssertTrue(log.export.contains("alarm_lock_probe_failed"))
        XCTAssertTrue(log.export.contains("domain=NSCocoaErrorDomain code=513"))
        XCTAssertFalse(log.export.contains(secret))
    }

    @MainActor func testClassifierFailuresSampleRepeatedCapturesButPreserveContextChangesAndCounts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory), now = Date()
        let error = NSError(domain: "com.apple.SoundAnalysis", code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "private-exception-description"])
        for index in 0..<10 {
            log.classifierFailure(.init(error: error, stage: .analysis, captureID: UUID()), appActive: false,
                                  at: now.addingTimeInterval(Double(index)))
        }
        XCTAssertEqual(log.lines.filter { $0.contains("classifier_failure") }.count, 1)
        log.classifierRecovered(.init(captureID: UUID(), windowStart: now, windowEnd: now.addingTimeInterval(5),
                                      confidence: 0.5, observedAt: now.addingTimeInterval(12)), appActive: true)
        XCTAssertFalse(log.lines.contains { $0.contains("classifier_recovered") },
                       "Even sampled failures must prevent an older audio window from declaring recovery")
        log.classifierFailure(.init(error: error, stage: .analysis), appActive: false, at: now.addingTimeInterval(61))
        XCTAssertEqual(log.lines.filter { $0.contains("classifier_failure") }.count, 2)
        XCTAssertTrue(log.lines.last!.contains("suppressed_failures=9"))
        log.classifierFailure(.init(error: error, stage: .analysis), appActive: true, at: now.addingTimeInterval(62))
        XCTAssertEqual(log.lines.filter { $0.contains("classifier_failure") }.count, 3)
        XCTAssertTrue(log.lines.last!.contains("app_active=true"))
        log.classifierFailure(.init(error: error, stage: .setup), appActive: true, at: now.addingTimeInterval(63))
        XCTAssertEqual(log.lines.filter { $0.contains("classifier_failure") }.count, 4)
        XCTAssertFalse(log.export.contains("private-exception-description"))
        XCTAssertTrue(DiagnosticLog(directory: directory).export.contains("stage=setup"))
        let capture = UUID()
        log.classifierEvent(.started(id: capture, at: now.addingTimeInterval(63), sampleRate: 48_000, voiceProcessing: false),
                            appActive: true, at: now.addingTimeInterval(63))
        let stale = SoundClassificationObservation(captureID: capture, windowStart: now,
            windowEnd: now.addingTimeInterval(2), confidence: 0.5, observedAt: now.addingTimeInterval(65))
        log.classifierRecovered(stale, appActive: true)
        XCTAssertFalse(log.lines.contains { $0.contains("classifier_recovered") }, "Late delivery of an old audio window is not recovery")
        let recovered = SoundClassificationObservation(captureID: capture, windowStart: now.addingTimeInterval(63),
            windowEnd: now.addingTimeInterval(67), confidence: 0.5, observedAt: now.addingTimeInterval(67),
            audioWindowEndAt: now.addingTimeInterval(67))
        log.classifierRecovered(recovered, appActive: true)
        log.classifierRecovered(recovered, appActive: true)
        XCTAssertEqual(log.lines.filter { $0.contains("classifier_recovered") }.count, 1)
        log.classifierFailure(.init(error: error, stage: .setup), appActive: true, at: now.addingTimeInterval(68))
        XCTAssertEqual(log.lines.filter { $0.contains("classifier_failure") }.count, 5,
                       "A new failure after a real result must not be hidden by previous sampling")
    }
    @MainActor func testStallSnapshotsStaySampledAndRecoveryReportsTheCompleteOutage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory), now = Date()
        for index in 0..<10 {
            let capture = UUID(), at = now.addingTimeInterval(Double(index))
            log.classifierEvent(.started(id: capture, at: at, sampleRate: 48_000, voiceProcessing: false), appActive: false, at: at)
            let context = SoundClassificationFailure.StallContext(timeout: .seconds(10), sessionAge: .seconds(10 + index),
                noProgress: .seconds(10), receivedAudio: Double(10 + index), inputBuffers: 400 + index, lastResultWindowEnd: nil)
            log.classifierEvent(.unavailable(at: at, failure: .init(stalledCaptureID: capture, context: context), captureID: capture,
                                             retryAfterSeconds: 30, appActive: false), appActive: false, at: at)
        }
        XCTAssertEqual(log.lines.filter { $0.contains("classifier_failure") }.count, 1,
                       "Changing snapshot counters must not defeat 60-second sampling")
        XCTAssertTrue(log.export.contains("classifier_recovery_pending"))
        XCTAssertTrue(log.export.contains("failure_count=10;restart_count=9"))
        XCTAssertTrue(log.lines.last!.contains("retry_after_s=30"))
        XCTAssertTrue(log.lines.last!.contains("no_progress_ms=10000"))
        let capture = UUID(), at = now.addingTimeInterval(10)
        log.classifierEvent(.started(id: capture, at: at, sampleRate: 48_000, voiceProcessing: false), appActive: false, at: at)
        let score = SoundClassificationObservation(captureID: capture, windowStart: at, windowEnd: at.addingTimeInterval(4),
            confidence: 0, observedAt: at.addingTimeInterval(4), audioWindowEndAt: at.addingTimeInterval(4))
        log.classifierEvent(.result(score), appActive: false, at: score.observedAt)
        XCTAssertEqual(log.lines.filter { $0.contains("classifier_recovered") }.count, 1)
        XCTAssertTrue(log.lines.last!.contains("failure_count=10;restart_count=10"))
        XCTAssertTrue(log.lines.last!.contains("suppressed_failures=9"))
        XCTAssertTrue(log.lines.last!.contains("outage_ms=14000"))
        XCTAssertLessThan(log.lines.joined(separator: "\n").utf8.count, 1536,
                          "One sampled failure and recovery must remain compact")
        XCTAssertFalse(log.export.contains("classifier_recovery_pending"))
        XCTAssertTrue(DiagnosticLog(directory: directory).export.contains("classifier_recovered"))
        log.classifierFailure(.init(stalledCaptureID: capture), appActive: false, at: at.addingTimeInterval(5))
        log.resetClassifierRecovery()
        XCTAssertFalse(log.export.contains("classifier_recovery_pending"))
    }

    @MainActor func testNurseryDiagnosticsKeepCorrelationAndSafeErrorsButRejectPrivateFields() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory), command = UUID(), playback = UUID()
        let secret = "private-url-token-recording"
        let underlying = NSError(domain: NSURLErrorDomain, code: -1009, userInfo: [NSLocalizedDescriptionKey: secret, NSURLErrorFailingURLStringErrorKey: secret])
        let error = NurseryAudioFailure(stage: .engine, underlying: underlying)
        log.nurserySound(phase: "requested", role: "parent", origin: "remote", commandID: command, playbackID: playback,
            action: "play", sound: "whiteNoise", timerMinutes: 5, volume: 0.29, playing: false, remainingSeconds: 0, elapsedMS: 42)
        log.nurserySound(phase: "audio_failed", role: "listener", commandID: command, reason: "playback_failed", error: error)
        log.nurserySound(phase: "requested", role: secret, origin: secret, action: secret, sound: secret, timerMinutes: 15,
                         volume: .nan, remainingSeconds: .infinity, reason: secret, captureMode: secret)
        let count = log.lines.count
        log.nurserySound(phase: secret)
        XCTAssertEqual(log.lines.count, count)
        let text = log.export
        for value in ["command_id=\(command.uuidString.lowercased())", "playback_id=\(playback.uuidString.lowercased())", "volume_percent=29",
                      "elapsed_ms=42 elapsed_source=monotonic", "stage=engine domain=NSURLErrorDomain code=-1009"] { XCTAssertTrue(text.contains(value), value) }
        for value in [secret, "timer_minutes=15", "nan", "inf", "control_token"] { XCTAssertFalse(text.contains(value), value) }
        let restored = DiagnosticLog(directory: directory)
        XCTAssertTrue(restored.export.contains("command_id=\(command.uuidString.lowercased())"))
    }
    @MainActor func testLiveSoundFailureSamplingKeepsFirstFailureAndRecoveryWithoutMessagesOrURLs() {
        let log = DiagnosticLog(directory: URL(fileURLWithPath: "/dev/null")), id = UUID(), command = UUID()
        let error = URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://private-host/private-token"])
        for _ in 0..<100 {
            log.liveSound(phase: "failed", role: "listener", connectionID: id, commandID: command, reason: "transport", closeCode: 1011, httpStatus: 503, error: error)
            log.liveSound(phase: "retrying", role: "listener", connectionID: UUID(), retrySeconds: 15)
        }
        XCTAssertEqual(log.lines.filter { $0.contains("live_sound phase=failed") }.count, 1)
        XCTAssertEqual(log.lines.filter { $0.contains("live_sound phase=retrying") }.count, 1)
        for _ in 0..<10 { log.liveSound(phase: "send_failed", role: "listener", connectionID: id, reason: "frame_too_large") }
        XCTAssertEqual(log.lines.filter { $0.contains("phase=send_failed") && $0.contains("reason=frame_too_large") }.count, 1)
        log.liveSound(phase: "disconnected", role: "listener", reason: "connection_closed", elapsedMS: 5_800_000)
        XCTAssertTrue(log.lines.last!.contains("elapsed_ms=5800000"), "Long-lived connections must not be reported as one hour")
        log.liveSound(phase: "recovered", role: "listener", connectionID: UUID(), elapsedMS: 100)
        log.liveSound(phase: "failed", role: "listener", connectionID: UUID(), reason: "transport", closeCode: 1011, httpStatus: 503, error: error)
        XCTAssertEqual(log.lines.filter { $0.contains("live_sound phase=failed") }.count, 2)
        let text = log.export
        for value in ["command_id=\(command.uuidString.lowercased())", "close_code=1011", "http_status=503", "code=-1001", "phase=recovered"] { XCTAssertTrue(text.contains(value), value) }
        XCTAssertFalse(text.contains("private-host")); XCTAssertFalse(text.contains("private-token"))
        let before = log.lines.count
        log.liveSound(phase: "failed", role: "Bearer secret")
        log.liveSound(phase: "private-message", role: "listener")
        XCTAssertEqual(log.lines.count, before)
        log.liveSound(phase: "disconnected", role: "listener", reason: "private-reason", closeCode: -1, httpStatus: 999)
        XCTAssertFalse(log.lines.last!.contains("private-reason")); XCTAssertFalse(log.lines.last!.contains("close_code")); XCTAssertFalse(log.lines.last!.contains("http_status"))
    }
}

private final class DiagnosticsURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        if path.contains("client-correlation"), UUID(uuidString: request.value(forHTTPHeaderField: "X-Client-Request-ID") ?? "") == nil {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse));return
        }
        if path.contains("transport") {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://private-host/private-token"]))
            return
        }
        let status = path.contains("http-error") ? 503 : 200
        let requestID = path.contains("invalid-id") ? "private-token" : "6705ae24-2863-49df-8dc5-5fa15b2d0418"
        var headers = ["x-request-id": requestID, "x-diagnostics-status": "unavailable",
                       "x-diagnostics-elapsed-ms": path.contains("bad-timing") ? "-999" : "2750"]
        if path.contains("queued-diagnostics") { headers["x-diagnostics-status"] = "queued" }
        if path.contains("sampled-diagnostics") { headers["x-diagnostics-status"] = "sampled" }
        if path.contains("clock") {
            let remote = Int64((Date().timeIntervalSince1970 * 1000).rounded()) + 1000
            headers["x-server-received-at-ms"] = path.contains("bad-clock") ? "private-header" : String(remote)
            headers["x-server-sent-at-ms"] = String(remote)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        let body: String
        if path.contains("schema-error") { body = "{\"quietResetDuration\":20,\"sensitivity\":\"medium\",\"absoluteThreshold\":-35}" }
        else if path.contains("date-error") { body = "{\"code\":\"private-pairing-code\",\"expiresAt\":\"private-invalid-timestamp\"}" }
        else if path.contains("client-correlation") { body = "{\"status\":\"\(request.value(forHTTPHeaderField: "X-Client-Request-ID")!)\"}" }
        else if path.hasSuffix("/v1/listener/event") { body = "{\"status\":\"sent\"}" }
        else { body = path.contains("decode-error") ? "private-response-body" : (status == 503 ? "{\"error\":\"private-server-message\"}" : "{\"ok\":true}") }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class RejectionURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        // "/worker" answers like the Worker's validator; "/legacy" like a Worker
        // without rejection codes (before 25 Nov 2026, or rolled back); "/edge"
        // like a proxy or portal.
        let path = request.url!.path, worker = !path.hasPrefix("/edge")
        let headers = worker ? ["x-request-id": "6705ae24-2863-49df-8dc5-5fa15b2d0418", "content-type": "application/json"] : ["content-type": "text/html"]
        let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: headers)!
        let body = path.hasPrefix("/worker") ? "{\"error\":\"Invalid alert.\",\"code\":\"alert_invalid\"}"
            : worker ? "{\"error\":\"Inconsistent alert duration.\"}" : "<html>Bad Request</html>"
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class DiagnosticsTests: XCTestCase {
    @MainActor func testOnlyTheWorkersOwnAlertRejectionIsTerminal() async throws {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [RejectionURLProtocol.self]
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        let credential = DeviceCredential(deviceId: UUID(), secret: "private-credential", role: .listener, registered: true)
        let alert = CryAlert(episodeId: UUID(), listenerId: credential.deviceId, cryStartedAt: Date(),
                             durationSeconds: 0, createdAt: Date(), isRepeat: false)
        do {
            _ = try await BackendClient(baseURL: URL(string: "https://private-host/worker")!, credential: credential, log: log, session: session).send(alert)
            XCTFail("Expected a rejection")
        } catch let rejection as AlertRejection { XCTAssertEqual(rejection.message, "Invalid alert.") }
        do {
            _ = try await BackendClient(baseURL: URL(string: "https://private-host/edge")!, credential: credential, log: log, session: session).send(alert)
            XCTFail("Expected a failure")
        } catch BackendError.response(400, _) {
            // Retryable: nothing proves the Worker saw this upload.
        }
        // A Worker 400 without the explicit code stays retryable: a deploy or the
        // next attempt's feature flags may make the same alert acceptable.
        do {
            _ = try await BackendClient(baseURL: URL(string: "https://private-host/legacy")!, credential: credential, log: log, session: session).send(alert)
            XCTFail("Expected a failure")
        } catch BackendError.response(400, let message) { XCTAssertEqual(message, "Inconsistent alert duration.") }
        // Other endpoints keep their existing 400 handling.
        do {
            try await BackendClient(baseURL: URL(string: "https://private-host/worker")!, credential: credential, log: log, session: session).register()
            XCTFail("Expected a failure")
        } catch BackendError.response(400, let message) { XCTAssertEqual(message, "Invalid alert.") }
    }
    @MainActor func testAlarmCallbackCanDrainOnePendingSnoozeWithoutDrainingTheQueue() async throws {
        guard #available(iOS 26.0, *) else { return }
        let suite = "AlarmAcknowledgementBudgetTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = UUID(), second = UUID()
        defaults.set([first.uuidString, second.uuidString], forKey: "silentCryAlarmPendingAcknowledgements")
        let service = SilentCryAlarmService(defaults: defaults)
        let backend = AppModelTests.Backend(credential: DeviceCredential(
            deviceId: UUID(), secret: "test", role: .parent, registered: true))
        await service.flushAcknowledgements(using: backend, limit: 1)
        let acknowledged = await backend.acknowledgements
        XCTAssertEqual(acknowledged, [first])
        XCTAssertEqual(defaults.stringArray(forKey: "silentCryAlarmPendingAcknowledgements"), [second.uuidString])
        XCTAssertTrue(defaults.bool(forKey: "silentCryAlarmSnoozed|\(first.uuidString)"))
    }

    @MainActor func testAlarmFallbackLogsAppBudgetSeparatelyFromReportedSystemTime() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.silentCryAlarmAttempt(phase: "fallback", stage: .status, source: .remoteNotification,
            attemptID: UUID(), eventID: UUID(), elapsedMS: 2_000, appActive: false,
            protectedDataAvailable: false, backgroundTimeRemaining: .infinity,
            executionBudgetRemainingMS: 3_000, error: URLError(.timedOut))
        let row = log.lines.last ?? ""
        XCTAssertTrue(row.contains("phase=fallback stage=status"))
        XCTAssertTrue(row.contains("execution_budget_remaining_ms=3000"))
        XCTAssertTrue(row.contains("background_remaining_ms=unknown"))
        XCTAssertTrue(row.contains("code=-1001"))
        XCTAssertFalse(SilentCryAlarmRequest.allowsStatusFallback(for: BackendError.response(403, "private-response")))
        XCTAssertFalse(SilentCryAlarmRequest.allowsStatusFallback(for: BackendError.response(503, "private-response")))
    }

    @MainActor func testSchedulingReceiptsLogAcceptanceScopeAndNetworkOutcome() async throws {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [DiagnosticsURLProtocol.self]
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory), episode = UUID(), event = UUID(), cycle = UUID()
        log.silentCryAlarmReceipt(phase: "confirmed", episodeID: episode, eventID: event, cycleID: cycle)
        log.silentCryAlarmReceipt(phase: "private-payload", episodeID: episode, eventID: event, cycleID: cycle)
        let client = BackendClient(baseURL: URL(string: "https://private-host")!,
            credential: DeviceCredential(deviceId: UUID(), secret: "private-credential", role: .parent, registered: true), log: log, session: session)
        try await client.confirmAlarmScheduled(episodeID: episode, eventID: event, cycleID: cycle)
        XCTAssertTrue(log.lines.contains { $0.contains("scope=schedule_acceptance") && $0.contains(cycle.uuidString.lowercased()) })
        XCTAssertTrue(log.lines.contains { $0.contains("network operation=alarm_scheduled outcome=ok") })
        XCTAssertFalse(log.lines.joined().contains("private-payload")); XCTAssertFalse(log.lines.joined().contains("private-credential"))
    }
    @MainActor func testAlarmAttemptDiagnosticsRetainFailureStageAndRejectPrivateErrorDetails() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory), attempt = UUID(), event = UUID()
        log.silentCryAlarmAttempt(phase: "failed", stage: .status, source: .remoteNotification,
            attemptID: attempt, eventID: event, reason: .stale, elapsedMS: 8100,
            appActive: false, protectedDataAvailable: false, backgroundTimeRemaining: .greatestFiniteMagnitude,
            requestAgeMS: 61000, error: URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "private-url-token"]))
        let row = log.lines.last!
        XCTAssertTrue(row.contains("phase=failed stage=status source=remote_notification"))
        XCTAssertTrue(row.contains("attempt_id=\(attempt.uuidString.lowercased())"))
        XCTAssertTrue(row.contains("event_id=\(event.uuidString.lowercased())"))
        XCTAssertTrue(row.contains("reason=stale")); XCTAssertTrue(row.contains("request_age_ms=61000"))
        XCTAssertTrue(row.contains("background_remaining_ms=unknown")); XCTAssertTrue(row.contains("code=-1001"))
        XCTAssertFalse(log.export.contains("private-url-token"))
        log.silentCryAlarmAttempt(phase: "private-phase", stage: .callback, source: .foregroundNotification,
            attemptID: attempt, eventID: nil, elapsedMS: 0, appActive: true,
            protectedDataAvailable: true, backgroundTimeRemaining: .nan)
        XCTAssertEqual(log.lines.count, 1)
    }
    @MainActor func testLocalAlarmChecksDoNotClaimPushExecutionOrSchedulingWasVerified() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        func observe(authorization: SilentCryAlarmRequest.Authorization = .authorized, count: Int? = 0, muted: Bool = false) {
            log.silentCryAlarmReadiness(source: .backgroundRefresh, enabled: true, authorization: authorization,
                assetAvailable: true, credentialsAvailable: true, acknowledgementPending: false, locallyMuted: muted,
                alarmCount: count, appActive: false, protectedDataAvailable: false)
        }
        observe()
        XCTAssertTrue(log.lines.last!.contains("local_checks_passed=true"))
        XCTAssertTrue(log.lines.last!.contains("push_execution=unverified scheduling=untested"))
        observe(authorization: .denied)
        XCTAssertTrue(log.lines.last!.contains("local_checks_passed=false"))
        observe(count: nil)
        XCTAssertTrue(log.lines.last!.contains("local_checks_passed=false"))
        XCTAssertTrue(log.lines.last!.contains("alarm_count=unknown"))
        observe(muted: true)
        XCTAssertTrue(log.lines.last!.contains("local_checks_passed=false"))
    }
    /// Foreground re-reads keep only the first value and changes; routine poll successes are sampled, failures kept.
    @MainActor func testUnchangedForegroundStateAndRoutinePollsAreNotRepeated() {
        let log = DiagnosticLog(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        for _ in 0..<3 { log.record("notification_alert_permission", code: 2); log.record("push_token_uploaded") }
        log.record("notification_alert_permission", code: 1)
        log.record("notification_alert_permission", code: 2)
        XCTAssertEqual(log.lines.filter { $0.contains("notification_alert_permission") }.map { $0.components(separatedBy: " ").last! },
                       ["code=2", "code=1", "code=2"])
        XCTAssertEqual(log.lines.filter { $0.contains("push_token_uploaded") }.count, 1)
        for _ in 0..<3 {
            log.network(operation: "alert_test_status", outcome: "ok", status: 200, elapsedMS: 100)
            log.network(operation: "push_token", outcome: "ok", status: 200, elapsedMS: 100)
        }
        log.network(operation: "alert_test_status", outcome: "transport_error", elapsedMS: 100)
        XCTAssertEqual(log.lines.filter { $0.contains("operation=alert_test_status outcome=ok") }.count, 1)
        XCTAssertEqual(log.lines.filter { $0.contains("operation=push_token outcome=ok") }.count, 1)
        XCTAssertEqual(log.lines.filter { $0.contains("operation=alert_test_status outcome=transport_error") }.count, 1)
    }
    @MainActor func testPhoneReceiptRetainsOSDateAndPriorityWithoutInventingDeliveryOrRepeatingHistory() {
        let log = DiagnosticLog(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let event = UUID(), episode = UUID(), delivered = Date(timeIntervalSince1970: 1_700_000_000)
        log.phoneNotification(eventID: event, episodeID: episode, deliveredAt: delivered, interruptionLevel: 2, phase: "retained")
        log.phoneNotification(eventID: event, episodeID: episode, deliveredAt: delivered, interruptionLevel: 2, phase: "retained")
        log.phoneNotification(eventID: event, episodeID: episode, deliveredAt: delivered, interruptionLevel: 2, phase: "private-phase")
        log.phoneNotification(eventID: event, episodeID: episode, deliveredAt: delivered, interruptionLevel: 99, phase: "opened")
        let entries = log.lines.filter { $0.contains("phone_notification") }
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries[0].contains("delivered_at_ms=1700000000000 interruption_level=2"))
        XCTAssertFalse(log.export.contains("private-phase"))
    }
    @MainActor func testPhoneForegroundReceiptRecordsSoundDecisionAndAppContext() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.phoneNotification(eventID: UUID(), episodeID: UUID(), deliveredAt: Date(), interruptionLevel: 2,
            phase: "foreground", payloadHasSound: true, presentationOptions: 26,
            applicationState: 0, protectedDataAvailable: true)
        XCTAssertTrue(log.export.contains("payload_has_sound=true presentation_options=26 application_state=0 protected_data_available=true"))
    }
    @MainActor func testBackendClockHeadersAreConsumedAndInvalidSamplesClearTheEstimate() async throws {
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [DiagnosticsURLProtocol.self]
        let session = URLSession(configuration: config);defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory),credential = DeviceCredential(deviceId: UUID(), secret: "private-credential", role: .parent, registered: true)
        try await BackendClient(baseURL: URL(string: "https://private-host/clock")!, credential: credential, log: log, session: session).register()
        let sample = try XCTUnwrap(log.latestClockSample)
        XCTAssertEqual(Double(sample.offsetMS), 1000, accuracy: 500);XCTAssertTrue(log.lines.last!.contains("clock_source=http"))
        try await BackendClient(baseURL: URL(string: "https://private-host/bad-clock")!, credential: credential, log: log, session: session).register()
        XCTAssertNil(log.latestClockSample);XCTAssertTrue(log.lines.last!.contains("clock_sample=unavailable"))
        XCTAssertFalse(log.export.contains("private-header"))
        log.observeClock(DiagnosticClockSample(offsetMS: 10, uncertaintyMS: 5, sampledAt: Date(), source: .phoneBridge))
        log.observeClock(DiagnosticClockSample(offsetMS: 11, uncertaintyMS: 6, sampledAt: Date(), source: .phoneBridge))
        XCTAssertEqual(log.lines.filter { $0.contains("clock_estimate") }.count, 1)
    }
    @MainActor func testStatusJournalStatesRemainExplicitAndRejectArbitraryHeaderText() async throws {
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [DiagnosticsURLProtocol.self]
        let session = URLSession(configuration: config);defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory),credential = DeviceCredential(deviceId: UUID(), secret: "private", role: .parent, registered: true)
        for state in ["queued", "sampled"] {
            let client = BackendClient(baseURL: URL(string: "https://private-host/\(state)-diagnostics")!, credential: credential, log: log, session: session)
            try await client.register()
            XCTAssertTrue(log.lines.last!.contains("server_diagnostics=\(state)"))
        }
        log.network(operation: "status", outcome: "ok", elapsedMS: 2000, diagnosticState: "private-header")
        XCTAssertFalse(log.export.contains("private-header"))
    }
    @MainActor func testCoverageCountsSamplingDeduplicationEvictionAndStorageRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.network(operation: "status", outcome: "ok", elapsedMS: 10)
        log.network(operation: "status", outcome: "ok", elapsedMS: 10)
        let now = Date(),alert = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: now, createdAt: now, duration: 5, isTest: false)
        let trace = WatchAlertTrace(alert: alert, phase: .retained)
        log.watchAlerts([trace,trace])
        XCTAssertTrue(log.recentExport.contains("sampled_records=1 deduplicated_records=1"))
        for code in 0..<10_001 { log.record("background", code: code) }
        XCTAssertEqual(log.lines.count, 10_000)
        let currentCoverage = try XCTUnwrap(log.recentExport.split(separator: "\n").first { $0.hasPrefix("diagnostic_coverage ") })
        XCTAssertFalse(currentCoverage.contains("evicted_records=0 "))
        XCTAssertTrue(log.recentExport.contains("first_record_at="));XCTAssertTrue(log.recentExport.contains("scope=process process_id="))
        let url = directory.appendingPathComponent("diagnostics.txt")
        try FileManager.default.removeItem(at: url);try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        log.record("foreground");XCTAssertTrue(log.recentExport.contains("write_failures=1"))
        try FileManager.default.removeItem(at: url);log.record("background")
        XCTAssertTrue(log.recentExport.contains("write_recoveries=1"))
        let restored = DiagnosticLog(directory: directory)
        XCTAssertTrue(restored.recentExport.contains("sampled_records=0 deduplicated_records=0"), "Current-process counters must not pretend to be lifetime counts")
    }
    @MainActor func testSlowNetworkDetailsShareTheRequestRowAndFastRequestsOmitThem() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory),metrics = DiagnosticNetworkTiming(transactions: 1, dnsMS: 20, serverWaitMS: 2400)
        log.network(operation: "alert", outcome: "ok", elapsedMS: 2500, metrics: metrics, monotonic: true)
        log.network(operation: "alert", outcome: "ok", elapsedMS: 10, metrics: metrics, monotonic: true)
        XCTAssertEqual(log.lines.count, 2);XCTAssertTrue(log.lines[0].contains("dns_ms=20 server_wait_ms=2400"))
        XCTAssertFalse(log.lines[1].contains("network_metrics="));XCTAssertTrue(log.lines[0].contains("elapsed_source=monotonic"))
    }
    @MainActor func testSlowRoutineRequestsBypassSamplingWithoutAddingFastRequestRows() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.network(operation: "status", outcome: "ok", elapsedMS: 50)
        log.network(operation: "status", outcome: "ok", elapsedMS: 60)
        log.network(operation: "status", outcome: "ok", elapsedMS: 2500)
        log.network(operation: "status", outcome: "ok", elapsedMS: 3000)
        XCTAssertEqual(log.lines.count, 3)
        XCTAssertTrue(log.lines[1].contains("elapsed_ms=2500"))
        log.network(operation: "status", outcome: "ok", elapsedMS: 50, serverDiagnosticMS: 2100)
        XCTAssertEqual(log.lines.count, 4)
        XCTAssertTrue(log.lines.last!.contains("server_diagnostic_ms=2100"))
    }
    @MainActor func testResumeAndTimelineErrorsAreRetainedAndUntrustedEventsStayExcluded() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.record("resume_alerts_failed", error: URLError(.timedOut))
        log.record("timeline_failed", error: URLError(.notConnectedToInternet))
        log.record("private-new-event")
        log.network(operation: "resume_alerts", outcome: "ok", elapsedMS: 50)
        XCTAssertEqual(log.lines.count, 3)
        XCTAssertTrue(log.lines[0].contains("resume_alerts_failed"))
        XCTAssertTrue(log.lines[1].contains("timeline_failed"))
        XCTAssertTrue(log.lines[2].contains("operation=resume_alerts"))
    }
    @MainActor func testBackendJournalTimingIsParsedAndInvalidHeaderIsExcluded() async throws {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [DiagnosticsURLProtocol.self]
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        let credential = DeviceCredential(deviceId: UUID(), secret: "private-token", role: .listener, registered: true)
        for scenario in ["ok", "bad-timing"] {
            let client = BackendClient(baseURL: URL(string: "https://private-host/\(scenario)")!, credential: credential, log: log, session: session)
            try await client.register()
        }
        XCTAssertEqual(log.lines.count, 2)
        XCTAssertTrue(log.lines[0].contains("server_diagnostic_ms=2750"))
        XCTAssertFalse(log.lines[1].contains("server_diagnostic_ms="))
        XCTAssertFalse(log.export.contains("private-token"))
    }
    @MainActor func testAppendsPreserveExistingFileAndProtection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.record("foreground")
        let url = directory.appendingPathComponent("diagnostics.txt")
        let first = try Data(contentsOf: url)
        let inode = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
        let protection = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType
        #if !targetEnvironment(simulator)
        XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
        #endif
        log.record("background")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber, inode,
                       "Routine records must append instead of replacing the whole file")
        let appended = try Data(contentsOf: url)
        XCTAssertEqual(appended.prefix(first.count), first)
        XCTAssertEqual(DiagnosticLog(directory: directory).lines, log.lines)
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType, protection,
                       "Appending must retain protection; the simulator does not expose hardware protection classes")
    }
    @MainActor func testTenThousandLineRetentionCompactsBoundedDiskOverlap() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("diagnostics.txt")
        let seed = (0..<10_000).map { "2027-01-15T08:00:00Z foreground code=\($0)" }.joined(separator: "\n")
        try Data(seed.utf8).write(to: url)
        let log = DiagnosticLog(directory: directory)
        XCTAssertEqual(log.lines.count, 10_000)
        log.record("background", code: 10_000) // First write prepares protection and the bounded snapshot.
        let originalInode = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
        for code in 10_001...11_000 { log.record("background", code: code) }
        XCTAssertNotEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber, originalInode)
        XCTAssertEqual(log.lines.count, 10_000)
        XCTAssertLessThanOrEqual(try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count, 11_000)
        log.record("background", code: 11_001)
        XCTAssertLessThanOrEqual(try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count, 11_000)
        XCTAssertTrue(log.lines.last?.hasSuffix("code=11001") == true)
        XCTAssertEqual(DiagnosticLog(directory: directory).lines, log.lines)
    }
    @MainActor func testFailedAppendRepairsSnapshotWithoutLosingInMemoryRecords() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.record("foreground")
        let url = directory.appendingPathComponent("diagnostics.txt")
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        log.record("background")
        XCTAssertFalse(log.persistenceAvailable)
        XCTAssertEqual(log.lines.count, 2)
        try FileManager.default.removeItem(at: url)
        log.record("foreground")
        XCTAssertTrue(log.persistenceAvailable)
        XCTAssertEqual(log.lines.count, 3)
        XCTAssertEqual(DiagnosticLog(directory: directory).lines, log.lines)
    }
    @MainActor func testDiagnosticPreviewStaysSmallWhileExportsKeepHistory() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        for code in 0..<250 { log.record("foreground", code: code) }
        XCTAssertTrue(log.recentExport.contains("foreground code=0\n"))
        XCTAssertFalse(log.previewExport.contains("foreground code=0\n"))
        XCTAssertTrue(log.previewExport.contains("foreground code=249"))
        XCTAssertTrue(log.previewExport.contains("Showing latest 200 retained lines"))
        XCTAssertTrue(log.recentExport.contains("retention_limit=10000 retained_lines=250"))
    }
    @MainActor func testWatchHistoryPreservesBothCopiesButDeduplicatesRescansAcrossRelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let alert = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: created, createdAt: created, duration: 5, isTest: false)
        let phone = WatchAlertTrace(alert: alert, phase: .retained, deliveredAt: created, collapseScope: .phoneEvent)
        let watch = WatchAlertTrace(alert: alert, phase: .retained, deliveredAt: created.addingTimeInterval(0.007), collapseScope: .watchEvent)
        let log = DiagnosticLog(directory: directory)
        log.watchAlerts([phone, watch, phone, watch])
        XCTAssertEqual(log.lines.count, 2)
        let restored = DiagnosticLog(directory: directory)
        restored.watchAlerts([phone, watch])
        XCTAssertEqual(restored.lines.count, 2)
        XCTAssertTrue(restored.lines.contains { $0.contains("collapse_scope=phone_event") })
        XCTAssertTrue(restored.lines.contains { $0.contains("collapse_scope=watch_event") })
    }
    @MainActor func testWatchTraceDeduplicatesAcrossCallbacksAndRelaunchButPreservesDistinctPhases() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let alert = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: created,
                                  createdAt: created, duration: 5, isTest: false)
        let trace = WatchAlertTrace(alert: alert, phase: .retained,
                                   deliveredAt: created.addingTimeInterval(1.125), observedAt: created.addingTimeInterval(30.625))
        let log = DiagnosticLog(directory: directory)
        for _ in 0..<100 { log.watchAlert(trace) }
        XCTAssertEqual(log.lines.count, 1)
        XCTAssertTrue(log.lines[0].hasPrefix("2027-01-15T08:00:30.625Z "))
        XCTAssertTrue(log.lines[0].contains("history_observation_lag_ms=29500"))
        let restored = DiagnosticLog(directory: directory)
        restored.watchAlert(trace)
        XCTAssertEqual(restored.lines, log.lines)
        restored.watchAlert(WatchAlertTrace(alert: alert, phase: .opened, deliveredAt: trace.deliveredAt, observedAt: trace.observedAt))
        XCTAssertEqual(restored.lines.count, 2)
        restored.watchAlerts([trace, trace])
        XCTAssertEqual(restored.lines.count, 2, "Repeated foreground history scans must not grow the log")
        for _ in 0..<DiagnosticLog.maximumLines { restored.record("foreground") }
        XCTAssertEqual(restored.lines.count, DiagnosticLog.maximumLines)
        restored.watchAlert(trace)
        XCTAssertEqual(restored.lines.count, DiagnosticLog.maximumLines)
        XCTAssertTrue(restored.lines.last?.contains("watch_alert phase=retained") == true, "Evicted keys must not accumulate forever")
    }
    @MainActor func testAlertNetworkLogLinksWatchEventToBackendRequest() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiagnosticsURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        let credential = DeviceCredential(deviceId: UUID(), secret: "private-credential", role: .listener, registered: true)
        let client = BackendClient(baseURL: URL(string: "https://private-host")!, credential: credential, log: log, session: session)
        let alert = CryAlert(episodeId: UUID(), listenerId: credential.deviceId, cryStartedAt: Date(),
                             durationSeconds: 5, createdAt: Date(), isRepeat: false)
        let receipt = try await client.send(alert)
        XCTAssertEqual(receipt.status, "sent")
        XCTAssertEqual(log.lines.count, 2, "Start correlation must survive a missing response")
        XCTAssertTrue(log.lines[0].contains("event_id=\(alert.eventId.uuidString.lowercased())"))
        XCTAssertTrue(log.lines[1].contains("request_id=6705ae24-2863-49df-8dc5-5fa15b2d0418"))
        let clientID = log.lines[0].components(separatedBy: "client_request_id=").last!
        XCTAssertNotNil(UUID(uuidString: clientID))
        XCTAssertTrue(log.lines[1].contains("client_request_id=\(clientID)"))
        XCTAssertFalse(log.export.contains(credential.deviceId.uuidString.lowercased()))
        XCTAssertFalse(log.export.contains("private-credential"))
        XCTAssertFalse(log.export.contains("private-host"))
        log.network(operation: "status", outcome: "ok", elapsedMS: 1, eventID: alert.eventId)
        XCTAssertFalse(log.lines.last!.contains("event_id="), "Only alert operations may add event identifiers")
    }
    @MainActor func testAlertTimeoutsRetainDistinctAttemptIDsBeforeAnyServerResponse() async throws {
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [DiagnosticsURLProtocol.self]
        let session = URLSession(configuration: config);defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory),credential = DeviceCredential(deviceId: UUID(), secret: "private-credential", role: .listener, registered: true)
        let alert = CryAlert(episodeId: UUID(), listenerId: credential.deviceId, cryStartedAt: Date(), durationSeconds: 5, createdAt: Date(), isRepeat: false)
        let client = BackendClient(baseURL: URL(string: "https://private-host/client-correlation-transport")!, credential: credential, log: log, session: session)
        for _ in 0..<2 {
            do { _ = try await client.send(alert);XCTFail("Expected timeout") }
            catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        }
        let starts = log.lines.filter { $0.contains("alert_upload phase=started") }
        let ends = log.lines.filter { $0.contains("network operation=alert") }
        XCTAssertEqual(starts.count, 2);XCTAssertEqual(ends.count, 2)
        let ids = starts.map { $0.components(separatedBy: "client_request_id=").last! }
        XCTAssertEqual(Set(ids).count, 2)
        for (id, end) in zip(ids, ends) {
            XCTAssertNotNil(UUID(uuidString: id));XCTAssertTrue(end.contains("client_request_id=\(id)"))
            XCTAssertFalse(end.contains(" request_id="))
        }
        let ok = BackendClient(baseURL: URL(string: "https://private-host/client-correlation")!, credential: credential, log: log, session: session)
        let response = try await ok.send(alert)
        XCTAssertTrue(log.lines.last!.contains("client_request_id=\(response.status)"), "Header and logged correlation must agree")
        XCTAssertFalse(log.export.contains("private-credential"));XCTAssertFalse(log.export.contains("private-host"))
    }
    @MainActor func testBatteryHistorySurvivesDiagnosticRingAndRelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.battery(batteryLevel: 0.65, powerConnected: false, monitoring: true, audioActive: true,
                    lowPowerMode: false, appActive: false, at: Date())
        for _ in 0..<(DiagnosticLog.maximumLines + 100) { log.record("foreground") }
        XCTAssertEqual(log.lines.count, DiagnosticLog.maximumLines)
        let restored = DiagnosticLog(directory: directory)
        XCTAssertTrue(restored.export.contains("Battery drain samples"))
        XCTAssertTrue(restored.export.contains(",65.00,0,1,1,0,0"))
        XCTAssertTrue(restored.export.contains("sampled_at,run_id,battery_percent"))
    }
    @MainActor func testBoundedPersistentLogAndPrivacyAllowlist() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.record("Bearer secret-token")
        log.record("https://private-url")
        XCTAssertTrue(log.lines.isEmpty)
        for _ in 0..<(DiagnosticLog.maximumLines + 10) { log.record("foreground") }
        XCTAssertEqual(log.lines.count, DiagnosticLog.maximumLines)
        XCTAssertTrue(log.persistenceAvailable)
        XCTAssertEqual(DiagnosticLog(directory: directory).lines, log.lines)
        let url = directory.appendingPathComponent("diagnostics.txt")
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertTrue(log.export.contains("build="))
        XCTAssertFalse(log.export.contains("secret-token"))
    }
    @MainActor func testPersistenceFailureKeepsExportAvailable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.record("metadata_write_failed")
        XCTAssertFalse(log.persistenceAvailable)
        XCTAssertTrue(log.export.contains("metadata_write_failed"))
        XCTAssertTrue(log.export.contains("persistence=unavailable"))
        XCTAssertTrue(log.export.contains("diagnostic_storage_error domain=NSCocoaErrorDomain code="))
    }
    @MainActor func testRoutineNetworkSamplingPreservesFirstRecovery() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.network(operation: "status", outcome: "ok", elapsedMS: 1)
        log.network(operation: "status", outcome: "ok", elapsedMS: 1)
        XCTAssertEqual(log.lines.count, 1)
        log.network(operation: "status", outcome: "http_error", status: 503, elapsedMS: 1)
        log.network(operation: "status", outcome: "http_error", status: 503, elapsedMS: 1)
        XCTAssertEqual(log.lines.count, 2)
        log.network(operation: "status", outcome: "ok", elapsedMS: 1)
        XCTAssertEqual(log.lines.count, 3)
        log.network(operation: "private-url", outcome: "ok", elapsedMS: 1)
        XCTAssertEqual(log.lines.count, 3)
        log.network(operation: "alert", outcome: "ok", elapsedMS: 1)
        log.network(operation: "alert", outcome: "ok", elapsedMS: 1)
        log.network(operation: "alert", outcome: "http_error", status: 503, elapsedMS: 1)
        log.network(operation: "alert", outcome: "http_error", status: 503, elapsedMS: 1)
        XCTAssertEqual(log.lines.count, 7, "Every alert attempt must retain its request reference")
    }
    private struct Key: CodingKey {
        let stringValue: String
        let intValue: Int?
        init(_ value: String) { stringValue = value; intValue = nil }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { stringValue = "Index \(intValue)"; self.intValue = intValue }
    }
    @MainActor func testExceptionDetailsIncludeSchemaPathAndRedactUntrustedText() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: 13, userInfo: [NSLocalizedDescriptionKey: "private-token"])
        let context = DecodingError.Context(codingPath: [Key("history"), Key(intValue: 0)!],
            debugDescription: "private-response-body", underlyingError: underlying)
        log.record("metadata_load_failed", error: MetadataStoreError(operation: .decode,
            underlyingError: DecodingError.keyNotFound(Key("sampleCount"), context)))
        log.record("metadata_write_failed", error: NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError,
            userInfo: [NSFilePathErrorKey: "/private/secret", NSLocalizedDescriptionKey: "private-description", NSUnderlyingErrorKey: underlying]))
        let privateContext = DecodingError.Context(codingPath: [Key("private-key"), Key("token")], debugDescription: "private-debug")
        log.record("watch_snapshot_failed", error: DecodingError.typeMismatch(String.self, privateContext))
        log.record("credential_failed", error: KeychainError(status: -25308))
        log.record("backend_unavailable", error: BackendError.response(503, "private-server-message"))
        log.record("audio_interrupted", error: CancellationError())
        log.record("pairing_failed", error: NSError(domain: "private-domain", code: 42))
        let exported = log.export
        for value in ["operation=metadata_decode", "error=decoding_key_not_found", "path=$.history[0].sampleCount",
                      "domain=NSPOSIXErrorDomain code=13", "error=file_write_out_of_space", "underlying={",
                      "path=$.<redacted>.<redacted>", "error=keychain domain=NSOSStatusErrorDomain code=-25308",
                      "error=backend_http status=503", "error=cancelled", "domain=other code=42"] {
            XCTAssertTrue(exported.contains(value), value)
        }
        for value in ["private-token", "private-response-body", "/private/secret", "private-description",
                      "private-key", "private-debug", "private-server-message", "private-domain"] {
            XCTAssertFalse(exported.contains(value), value)
        }
        XCTAssertEqual(DiagnosticLog(directory: directory).lines, log.lines)
    }
    @MainActor func testEncodingAndOtherDecodingFailuresAreClassifiedAndBounded() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        let context = DecodingError.Context(codingPath: [Key("configuration"), Key("alertDuration")], debugDescription: "secret")
        log.record("metadata_write_failed", error: EncodingError.invalidValue(Double.nan, .init(codingPath: context.codingPath, debugDescription: "secret")))
        log.record("metadata_load_failed", error: DecodingError.valueNotFound(Double.self, context))
        log.record("metadata_load_failed", error: DecodingError.dataCorrupted(context))
        var nested = NSError(domain: NSPOSIXErrorDomain, code: 1)
        for code in 2...10 { nested = NSError(domain: NSPOSIXErrorDomain, code: code, userInfo: [NSUnderlyingErrorKey: nested]) }
        log.record("metadata_load_failed", error: nested)
        XCTAssertTrue(log.export.contains("error=encoding_invalid_value path=$.configuration.alertDuration"))
        XCTAssertTrue(log.export.contains("error=decoding_value_not_found"))
        XCTAssertTrue(log.export.contains("error=decoding_data_corrupted"))
        XCTAssertEqual(log.lines.last?.components(separatedBy: "underlying={").count, 4)
        XCTAssertFalse(log.export.contains("secret"))
    }
    @MainActor func testThrottlingPreservesDifferentExceptionCauses() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        for code in [NSFileReadNoPermissionError, NSFileReadNoPermissionError, NSFileReadCorruptFileError] {
            log.record("monitoring_start_blocked_storage", error: NSError(domain: NSCocoaErrorDomain, code: code))
        }
        XCTAssertEqual(log.lines.count, 2)
        for field in ["history", "history", "configuration"] {
            let error = DecodingError.keyNotFound(Key(field), .init(codingPath: [], debugDescription: "secret"))
            log.network(operation: "heartbeat", outcome: "decode_error", status: 200, elapsedMS: 1, error: error)
        }
        XCTAssertEqual(log.lines.count, 4)
        log.network(operation: "heartbeat", outcome: "ok", status: 200, elapsedMS: 1)
        XCTAssertEqual(log.lines.count, 5)
    }
    @MainActor func testBackendSerializationFailuresIncludeTheFieldAndRequestReference() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiagnosticsURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        let credential = DeviceCredential(deviceId: UUID(), secret: "private-credential", role: .listener, registered: true)
        let heartbeat = Heartbeat(listenerId: credential.deviceId, timestamp: Date(), monitoring: true,
            batteryLevel: nil, powerConnected: false, state: .quiet, currentEpisode: nil, episodes: [])
        let client = BackendClient(baseURL: URL(string: "https://private-host/schema-error")!, credential: credential, log: log, session: session)
        do { _ = try await client.heartbeat(heartbeat); XCTFail("Expected a missing field") } catch { }
        XCTAssertTrue(log.export.contains("error=decoding_key_not_found path=$.alertDuration"))
        XCTAssertTrue(log.export.contains("request_id=6705ae24-2863-49df-8dc5-5fa15b2d0418"))
        let dateClient = BackendClient(baseURL: URL(string: "https://private-host/date-error")!, credential: credential, log: log, session: session)
        do { _ = try await dateClient.createPairing(); XCTFail("Expected an invalid timestamp") } catch { }
        XCTAssertTrue(log.export.contains("error=decoding_data_corrupted path=$.expiresAt"))
        var invalidConfig = MonitoringConfiguration(); invalidConfig.alertDuration = .nan
        do { try await client.settings(invalidConfig); XCTFail("Expected a non-finite encoding error") } catch { }
        XCTAssertTrue(log.export.contains("operation=settings outcome=encode_error"))
        XCTAssertTrue(log.export.contains("error=encoding_invalid_value path=$.alertDuration"))
        for value in ["private-credential", "private-host", "private-pairing-code", "private-invalid-timestamp"] {
            XCTAssertFalse(log.export.contains(value), value)
        }
    }
    @MainActor func testParentStatusBenchmarkRecordsEachAttemptAndRedactsPayloads() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiagnosticsURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        log.benchmark.start()
        let credential = DeviceCredential(deviceId: UUID(), secret: "private-credential", role: .parent, registered: true)
        let client = BackendClient(baseURL: URL(string: "https://private-host/decode-error")!, credential: credential, log: log, session: session)
        for _ in 0..<3 { do { _ = try await client.status() } catch { } }
        XCTAssertEqual(log.benchmark.entries.filter { $0.kind == .requestStart }.count, 3)
        XCTAssertEqual(log.benchmark.entries.filter { $0.kind == .requestEnd && $0.outcome == "decode_error" }.count, 3)
        let report = log.benchmark.report
        XCTAssertTrue(report.lowercased().contains("6705ae24-2863-49df-8dc5-5fa15b2d0418"))
        for value in ["private-host", "private-credential", "private-response-body", credential.deviceId.uuidString] {
            XCTAssertFalse(report.contains(value), value)
        }
    }
    @MainActor func testBackendDiagnosticsExcludeCredentialsURLsAndResponseBodies() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiagnosticsURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        let credential = DeviceCredential(deviceId: UUID(), secret: "private-credential", role: .listener, registered: true)
        for scenario in ["ok", "http-error", "transport", "decode-error", "invalid-id"] {
            let client = BackendClient(baseURL: URL(string: "https://private-host/\(scenario)")!, credential: credential, log: log, session: session)
            do { try await client.register() } catch { /* Expected errors must still produce safe diagnostics. */ }
        }
        let exported = log.export
        for value in ["private-host", "private-credential", "private-token", "private-server-message", "private-response-body", credential.deviceId.uuidString] {
            XCTAssertFalse(exported.contains(value), value)
        }
        for value in ["outcome=ok", "outcome=http_error", "outcome=transport_error", "outcome=decode_error", "status=503", "status=-1001",
                      "request_id=6705ae24-2863-49df-8dc5-5fa15b2d0418", "server_diagnostics=unavailable",
                      "domain=NSURLErrorDomain code=-1001", "error=decoding_data_corrupted path=$"] {
            XCTAssertTrue(exported.contains(value), value)
        }
    }
}
#endif
