#if !canImport(MonitorCore)
import Foundation
import XCTest
import UserNotifications
import AVFoundation
@testable import BabyCryMonitor

actor RequestGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

final class AppModelTests: XCTestCase {
    @MainActor func testLevelClampingPreservesPCMTimeThroughTheRealModelPipeline() async throws {
        var snapshot = SessionSnapshot(); snapshot.configuration.alertDuration = 30
        let fixture = try Fixture(snapshotData: JSONEncoder().encode(snapshot))
        await fixture.model.start()
        defer { fixture.model.stop() }
        let start = fixture.time.now, capture = UUID()
        var elapsed = 0.0
        for index in 1...121 {
            elapsed += index % 2 == 1 ? 0.2 : 0.3
            fixture.time.now = start.addingTimeInterval(elapsed)
            fixture.audio.emit(.init(timestamp: fixture.time.now, dbFS: index % 5 < 4 ? 3 : -70,
                window: .init(captureID: capture, startFrame: Int64(index - 1) * 12000,
                              endFrame: Int64(index) * 12000, sampleRate: 48000)))
            let consumed = await eventually { fixture.model.chartSampledAt == fixture.time.now }
            XCTAssertTrue(consumed)
        }
        XCTAssertNotNil(fixture.model.snapshot.current?.alertQueuedAt)
        let delivered = await eventually { await fixture.backend.sent.count == 1 }
        XCTAssertTrue(delivered)
    }

    @MainActor func testRelaunchCoverageUsesTheLatestPersistedClassifierInput() throws {
        var saved = SessionSnapshot()
        let now = Date()
        saved.wasMonitoring = true
        saved.lastObservedAt = now.addingTimeInterval(-60)
        saved.lastDetectionAt = now.addingTimeInterval(-5)
        let fixture = try Fixture(snapshotData: JSONEncoder().encode(saved))
        XCTAssertTrue(fixture.model.needsRestart)
        XCTAssertEqual(fixture.model.snapshot.timelineEvents.first { $0.kind == "monitoring_unverified" }?.occurredAt, saved.lastDetectionAt)
    }

    /// The Stopped hero already asks for a restart, so opening the app shows no alert.
    @MainActor func testRelaunchNeedingRestartShowsNoAlertOnForeground() async throws {
        var saved = SessionSnapshot()
        saved.wasMonitoring = true
        saved.lastObservedAt = Date().addingTimeInterval(-60)
        let fixture = try Fixture(snapshotData: JSONEncoder().encode(saved))
        XCTAssertEqual(fixture.model.role, .listener)
        fixture.model.setAppActive(true); await fixture.model.foreground()
        XCTAssertTrue(fixture.model.needsRestart)
        XCTAssertNil(fixture.model.error)
    }

    /// Opening the app keeps the reason monitoring stopped instead of a generic message.
    @MainActor func testForegroundKeepsTheSpecificFailureMessage() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        let message = "Microphone unavailable. Open the app to restart monitoring."
        fixture.audio.onStatus?(.failed(message))
        fixture.model.setAppActive(true); await fixture.model.foreground()
        XCTAssertTrue(fixture.model.needsRestart)
        XCTAssertEqual(fixture.model.error, message)
    }

    @MainActor func testVolumeLossAllowsANewClassifierAlertAndPersistsItsSuspensionTime() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        defer { fixture.model.stop() }
        let start = fixture.time.now, capture = UUID()
        fixture.audio.onClassification?(.started(id: capture, at: start, sampleRate: 48_000, voiceProcessing: false))
        for quarter in 1...24 {
            fixture.time.now = start.addingTimeInterval(Double(quarter) / 4)
            fixture.audio.emit(.init(timestamp: fixture.time.now, dbFS: -20))
            let consumed = await eventually { fixture.model.chartSampledAt == fixture.time.now }
            XCTAssertTrue(consumed)
        }
        let first = try XCTUnwrap(fixture.model.snapshot.current?.id)
        for second in 7...34 {
            fixture.time.now = start.addingTimeInterval(Double(second))
            fixture.audio.onClassification?(.result(.init(captureID: capture,
                windowStart: fixture.time.now.addingTimeInterval(-4), windowEnd: fixture.time.now,
                confidence: second <= 30 ? 0 : 0.95, observedAt: fixture.time.now, audioWindowEndAt: fixture.time.now)))
            await fixture.model.tick()
            XCTAssertTrue(fixture.model.monitoring)
        }
        let sent = await eventually { await fixture.backend.sent.count == 2 }
        XCTAssertTrue(sent)
        let alerts = await fixture.backend.sent
        XCTAssertEqual(Set(alerts.map(\.episodeId)).count, 2)
        XCTAssertNotEqual(fixture.model.snapshot.current?.id, first)
        XCTAssertEqual(fixture.model.snapshot.history.first?.quietConfirmed, false)
        fixture.model.pauseMonitoring()
        let saved = try MetadataStore(directory: fixture.directory).load()
        XCTAssertEqual(saved.history.first?.startedAt, start.addingTimeInterval(27))
        XCTAssertEqual(saved.history.first?.endedAt, start.addingTimeInterval(34))
        XCTAssertEqual(saved.lastDetectionAt, start.addingTimeInterval(34))
        XCTAssertEqual(saved.lastObservedAt, start.addingTimeInterval(6))
    }

    @MainActor func testClassifierOnlyInputSurvivesAutomaticWatchdogButStaleInputStillStopsMonitoring() async throws {
        let fixture = try Fixture(automaticallyStart: true)
        await fixture.model.start()
        defer { fixture.model.stop() }
        let start = fixture.time.now, capture = UUID()
        fixture.audio.onClassification?(.started(id: capture, at: start, sampleRate: 48_000, voiceProcessing: false))
        // No volume samples arrive. These are real input stamps, not just timely callbacks.
        for second in 4...5 {
            fixture.time.now = start.addingTimeInterval(Double(second))
            fixture.audio.onClassification?(.result(.init(captureID: capture,
                windowStart: fixture.time.now.addingTimeInterval(-4), windowEnd: fixture.time.now,
                confidence: 0.95, observedAt: fixture.time.now, audioWindowEndAt: fixture.time.now)))
        }
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertTrue(fixture.model.monitoring)
        XCTAssertEqual(fixture.model.state, .crying)
        XCTAssertFalse(fixture.model.log.export.contains("audio_stalled"))
        let sent = await eventually { await fixture.backend.sent.filter { !$0.isMonitoringFailure }.count == 1 }
        XCTAssertTrue(sent)
        // A fresh callback about stale audio must not refresh the watchdog clock.
        fixture.time.now = start.addingTimeInterval(9)
        fixture.audio.onClassification?(.result(.init(captureID: capture,
            windowStart: start.addingTimeInterval(2), windowEnd: start.addingTimeInterval(6),
            confidence: 0.95, observedAt: fixture.time.now, audioWindowEndAt: start.addingTimeInterval(5))))
        let stopped = await eventually { !fixture.model.monitoring }
        XCTAssertTrue(stopped)
        XCTAssertTrue(fixture.model.needsRestart)
        XCTAssertTrue(fixture.model.log.export.contains("audio_stalled"))
    }

    @MainActor func testQuietClassifierInputAlsoKeepsTheMicrophoneWatchdogAlive() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        defer { fixture.model.stop() }
        let start = fixture.time.now, capture = UUID()
        fixture.audio.onClassification?(.started(id: capture, at: start, sampleRate: 48_000, voiceProcessing: false))
        fixture.time.now = start.addingTimeInterval(5)
        fixture.audio.onClassification?(.result(.init(captureID: capture,
            windowStart: start.addingTimeInterval(1), windowEnd: fixture.time.now,
            confidence: 0, observedAt: fixture.time.now, audioWindowEndAt: fixture.time.now)))
        await fixture.model.tick()
        XCTAssertTrue(fixture.model.monitoring)
        XCTAssertEqual(fixture.model.state, .quiet)
        XCTAssertNil(fixture.model.snapshot.current)
        XCTAssertFalse(fixture.model.log.export.contains("audio_stalled"))
    }

    @MainActor func testClassifierRecoveryLogsRequireTheCurrentCaptureAndReachBothExports() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        defer { fixture.model.stop() }
        let start = fixture.time.now, failed = UUID(), replacement = UUID()
        fixture.audio.onClassification?(.started(id: failed, at: start, sampleRate: 48_000, voiceProcessing: false))
        fixture.time.now = start.addingTimeInterval(10)
        fixture.audio.onClassification?(.unavailable(at: fixture.time.now, failure: .init(stalledCaptureID: failed),
                                                    captureID: failed, retryAfterSeconds: 1, appActive: false))
        XCTAssertTrue(fixture.model.log.export.contains("classifier_recovery_pending"))
        fixture.time.now = start.addingTimeInterval(11)
        fixture.audio.onClassification?(.started(id: replacement, at: fixture.time.now, sampleRate: 48_000, voiceProcessing: false,
                                                reason: .afterFailure))
        fixture.time.now = start.addingTimeInterval(12)
        fixture.audio.onClassification?(.unavailable(at: fixture.time.now, failure: .init(stalledCaptureID: failed), captureID: failed))
        fixture.time.now = start.addingTimeInterval(15)
        for capture in [failed, replacement] {
            XCTAssertFalse(fixture.model.log.lines.contains { $0.contains("classifier_recovered") })
            fixture.audio.onClassification?(.result(.init(captureID: capture, windowStart: start.addingTimeInterval(11),
                windowEnd: fixture.time.now, confidence: 0, observedAt: fixture.time.now, audioWindowEndAt: fixture.time.now)))
        }
        XCTAssertEqual(fixture.model.log.lines.filter { $0.contains("classifier_recovered") }.count, 1)
        XCTAssertTrue(fixture.model.log.lines.last!.contains("outage_ms=5000"))
        XCTAssertTrue(fixture.model.log.lines.last!.contains("failure_count=1;restart_count=1"), "An obsolete failure must not extend the outage")
        XCTAssertFalse(fixture.model.log.export.contains("classifier_recovery_pending"))
        let files = try await fixture.model.log.soundAnalysis.prepareExport()
        defer { try? FileManager.default.removeItem(at: files[0].deletingLastPathComponent()) }
        let csv = try String(contentsOf: files[0], encoding: .utf8)
        XCTAssertEqual(csv.components(separatedBy: "recovery=confirmed").count - 1, 1)
        XCTAssertTrue(csv.contains("failed_capture_id=\(failed.uuidString.lowercased())"))
    }

    @MainActor func testClassifierTimeoutPreservesVolumeAlertTimingAndConfiguration() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        defer { fixture.model.stop() }
        let configuration = fixture.model.configuration, start = fixture.time.now, capture = UUID()
        fixture.audio.onClassification?(.started(id: capture, at: start, sampleRate: 48_000, voiceProcessing: false))
        fixture.audio.onClassification?(.unavailable(at: start, failure: .init(stalledCaptureID: capture), captureID: capture,
                                                    retryAfterSeconds: 1, appActive: false))
        XCTAssertTrue(fixture.model.monitoring)
        XCTAssertEqual(fixture.model.configuration, configuration)
        for quarter in 1...24 {
            fixture.time.now = start.addingTimeInterval(Double(quarter) / 4)
            fixture.audio.emit(.init(timestamp: fixture.time.now, dbFS: -20))
            let consumed = await eventually { fixture.model.chartSampledAt == fixture.time.now }
            XCTAssertTrue(consumed)
        }
        let sent = await eventually { await fixture.backend.sent.count == 1 }
        XCTAssertTrue(sent)
        let alerts = await fixture.backend.sent
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.createdAt, start.addingTimeInterval(5.25))
        XCTAssertEqual(fixture.model.configuration, configuration)
        XCTAssertTrue(fixture.model.log.export.contains("reason=result_timeout"))
    }

    @MainActor func testClassifierFailureLeavesVolumeAlertsRunningAndStopsLoggingInStandby() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        XCTAssertTrue(fixture.audio.classificationEnabled)
        let start = fixture.time.now
        let capture = UUID()
        fixture.audio.onClassification?(.started(id: capture, at: start, sampleRate: 48_000, voiceProcessing: false))
        fixture.time.now = start.addingTimeInterval(4)
        fixture.audio.onClassification?(.result(.init(captureID: capture, windowStart: start,
            windowEnd: start.addingTimeInterval(4), confidence: 1, observedAt: fixture.time.now)))
        XCTAssertEqual(fixture.model.state, .possibleCry, "One high score has not yet covered the alert duration")
        XCTAssertNil(fixture.model.snapshot.current)
        fixture.audio.onClassification?(.unavailable(at: fixture.time.now, failure: .init(
            error: NSError(domain: "com.apple.SoundAnalysis", code: 2), stage: .analysis, captureID: capture)))
        XCTAssertTrue(fixture.model.monitoring, "Classifier failure must not stop microphone monitoring")
        XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("classifier_failure") })
        for _ in 0..<32 {
            fixture.time.now = fixture.time.now.addingTimeInterval(0.25)
            fixture.audio.emit(.init(timestamp: fixture.time.now, dbFS: -20))
        }
        let crying = await eventually { fixture.model.state == .crying }; XCTAssertTrue(crying)
        let allSamplesConsumed = await eventually { fixture.model.chartSampledAt == fixture.time.now }
        XCTAssertTrue(allSamplesConsumed, "Pause only after the queued monitoring samples have been consumed")
        fixture.audio.onClassification?(.result(.init(captureID: capture, windowStart: start.addingTimeInterval(8),
            windowEnd: start.addingTimeInterval(12), confidence: 0, observedAt: fixture.time.now)))
        XCTAssertEqual(fixture.model.state, .crying, "Confidence 0 cannot suppress volume detection")
        XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("alert_threshold_reached") })
        fixture.model.pauseMonitoring()
        XCTAssertFalse(fixture.audio.classificationEnabled)
        fixture.audio.onClassification?(.result(.init(captureID: capture, windowStart: fixture.time.now,
            windowEnd: fixture.time.now.addingTimeInterval(4), confidence: 0.5, observedAt: fixture.time.now)))
        fixture.audio.emit(.init(timestamp: fixture.time.now.addingTimeInterval(0.25), dbFS: -10))
        for _ in 0..<20 { await Task.yield() }
        let export = try await fixture.model.log.soundAnalysis.prepareExport()
        defer { try? FileManager.default.removeItem(at: export[0].deletingLastPathComponent()) }
        let text = try String(contentsOf: export[0], encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: ",classification,").count - 1, 2)
        XCTAssertEqual(text.components(separatedBy: ",level,").count - 1, 32)
        XCTAssertTrue(text.contains(",crying,1,"), "Local initial alert creation is retained")
        XCTAssertTrue(text.contains("stage=analysis;reason=operation_failed"))
        XCTAssertNil(fixture.model.log.soundAnalysis.latestConfidence)
        await fixture.model.start()
        XCTAssertTrue(fixture.audio.classificationEnabled)
        fixture.model.stop()
        await fixture.model.log.soundAnalysis.flush()
    }

    @MainActor func testClassifierOnlyAlertPersistsImmediatelyAndSharesVolumeEpisodeOffline() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        fixture.connectivity.available = false
        let start = fixture.time.now, capture = UUID()
        fixture.audio.onClassification?(.started(id: capture, at: start, sampleRate: 48_000, voiceProcessing: false))
        for quarter in 1...20 {
            fixture.time.now = start.addingTimeInterval(Double(quarter) / 4)
            fixture.audio.emit(.init(timestamp: fixture.time.now, dbFS: -80))
            let consumed = await eventually { fixture.model.chartSampledAt == fixture.time.now }
            XCTAssertTrue(consumed)
            if quarter >= 16, quarter.isMultiple(of: 4) {
                fixture.audio.onClassification?(.result(.init(captureID: capture,
                    windowStart: fixture.time.now.addingTimeInterval(-4), windowEnd: fixture.time.now,
                    confidence: 0.6, observedAt: fixture.time.now, audioWindowEndAt: fixture.time.now)))
            }
        }
        let queued = try XCTUnwrap(fixture.model.snapshot.pending.first?.alert)
        XCTAssertEqual(queued.createdAt, start.addingTimeInterval(5))
        XCTAssertEqual(fixture.model.state, .crying)
        XCTAssertTrue(fixture.model.log.export.contains("classifier_alert_threshold_reached"))
        let saved = try MetadataStore(directory: fixture.directory).load()
        XCTAssertEqual(saved.pending.first?.alert.eventId, queued.eventId)
        XCTAssertEqual(saved.current?.id, queued.episodeId)
        for quarter in 21...48 {
            fixture.time.now = start.addingTimeInterval(Double(quarter) / 4)
            fixture.audio.emit(.init(timestamp: fixture.time.now, dbFS: -20))
        }
        let consumed = await eventually { fixture.model.chartSampledAt == fixture.time.now }
        XCTAssertTrue(consumed)
        XCTAssertEqual(fixture.model.snapshot.pending.count, 1)
        XCTAssertEqual(fixture.model.snapshot.current?.id, queued.episodeId)
        let export = try await fixture.model.log.soundAnalysis.prepareExport()
        defer { try? FileManager.default.removeItem(at: export[0].deletingLastPathComponent()) }
        let text = try String(contentsOf: export[0], encoding: .utf8)
        let triggering = try XCTUnwrap(text.split(separator: "\n").first { $0.contains("alert_trigger=classifier") })
        let columns = triggering.split(separator: ",", omittingEmptySubsequences: false)
        XCTAssertEqual(columns[2], "classification"); XCTAssertEqual(columns[11], "1")
        XCTAssertEqual(String(columns[12]), queued.episodeId.uuidString.lowercased())
        XCTAssertTrue(columns[18].contains("audio_window_end_at="))
        fixture.model.pauseMonitoring()
        fixture.time.now = fixture.time.now.addingTimeInterval(2)
        fixture.audio.onClassification?(.result(.init(captureID: capture, windowStart: fixture.time.now.addingTimeInterval(-4),
            windowEnd: fixture.time.now, confidence: 1, observedAt: fixture.time.now)))
        XCTAssertEqual(fixture.model.state, .quiet)
        XCTAssertEqual(fixture.model.snapshot.pending.count, 1)
        fixture.model.stop()
    }

    @MainActor func testClassifierAlertUploadsWithoutWaitingForOrdinaryTickAndReportsEpisode() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        let start = fixture.time.now, capture = UUID()
        fixture.audio.onClassification?(.started(id: capture, at: start, sampleRate: 48_000, voiceProcessing: false))
        for second in 4...5 {
            fixture.time.now = start.addingTimeInterval(Double(second))
            fixture.audio.onClassification?(.result(.init(captureID: capture,
                windowStart: fixture.time.now.addingTimeInterval(-4), windowEnd: fixture.time.now,
                confidence: 0.95, observedAt: fixture.time.now)))
        }
        let sent = await eventually { await fixture.backend.sent.count == 1 }
        XCTAssertTrue(sent)
        let sentAlerts = await fixture.backend.sent
        let event = try XCTUnwrap(sentAlerts.first)
        XCTAssertEqual(event.createdAt, start.addingTimeInterval(5))
        let reported = await eventually {
            await fixture.backend.beats.contains { $0.state == .crying && $0.currentEpisode?.id == event.episodeId }
        }
        XCTAssertTrue(reported, "Server reminders must receive the classifier episode, not quiet volume state")
        // A classifier callback can run before a queued, slightly older level.
        // Do not send its new marker in a chart frame whose timestamp predates it.
        let queuedLevel = start.addingTimeInterval(4.75)
        fixture.audio.emit(.init(timestamp: queuedLevel, dbFS: -80))
        let olderConsumed = await eventually { fixture.model.chartSampledAt == queuedLevel }
        XCTAssertTrue(olderConsumed)
        let olderFrame = try XCTUnwrap(fixture.liveSound.frames.last)
        XCTAssertTrue(olderFrame.isValid)
        XCTAssertEqual(olderFrame.notificationTimes, [])
        fixture.time.now = start.addingTimeInterval(5.25)
        fixture.audio.emit(.init(timestamp: fixture.time.now, dbFS: -80))
        let freshConsumed = await eventually { fixture.model.chartSampledAt == fixture.time.now }
        XCTAssertTrue(freshConsumed)
        let freshFrame = try XCTUnwrap(fixture.liveSound.frames.last)
        XCTAssertTrue(freshFrame.isValid)
        XCTAssertEqual(freshFrame.notificationTimes, [event.createdAt.timeIntervalSince1970])
        fixture.model.stop()
    }

    @MainActor func testRMSDeliveryGapKeepsAHealthyClassifierEpisodeAndItsSingleAlert() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        fixture.connectivity.available = false
        let start = fixture.time.now, capture = UUID()
        fixture.audio.onClassification?(.started(id: capture, at: start, sampleRate: 48_000, voiceProcessing: false))
        for quarter in 1...18 {
            fixture.time.now = start.addingTimeInterval(Double(quarter) / 4)
            fixture.audio.emit(.init(timestamp: fixture.time.now, dbFS: -80))
            let consumed = await eventually { fixture.model.chartSampledAt == fixture.time.now }
            XCTAssertTrue(consumed)
            if quarter >= 16, quarter.isMultiple(of: 4) {
                fixture.audio.onClassification?(.result(.init(captureID: capture,
                    windowStart: fixture.time.now.addingTimeInterval(-4), windowEnd: fixture.time.now,
                    confidence: 0.9, observedAt: fixture.time.now, audioWindowEndAt: fixture.time.now)))
            }
        }
        for second in [5.0, 6.0] {
            fixture.time.now = start.addingTimeInterval(second)
            fixture.audio.onClassification?(.result(.init(captureID: capture,
                windowStart: fixture.time.now.addingTimeInterval(-4), windowEnd: fixture.time.now,
                confidence: 0.9, observedAt: fixture.time.now, audioWindowEndAt: fixture.time.now)))
        }
        let event = try XCTUnwrap(fixture.model.snapshot.pending.first?.alert)
        fixture.time.now = start.addingTimeInterval(6.75)
        fixture.audio.emit(.init(timestamp: fixture.time.now, dbFS: -80))
        let consumed = await eventually { fixture.model.chartSampledAt == fixture.time.now }
        XCTAssertTrue(consumed)
        XCTAssertEqual(fixture.model.state, .crying)
        XCTAssertEqual(fixture.model.snapshot.current?.id, event.episodeId)
        XCTAssertEqual(fixture.model.snapshot.pending.count, 1)
        XCTAssertTrue(fixture.model.snapshot.history.isEmpty)
        let saved = try MetadataStore(directory: fixture.directory).load()
        XCTAssertEqual(saved.current?.id, event.episodeId)
        XCTAssertEqual(saved.pending.first?.alert.eventId, event.eventId)
        fixture.model.stop()
    }

    @MainActor func testSoundCommandLogsCorrelateBothPhonesWithoutControlTokens() async throws {
        let parent = try Fixture(); parent.model.selectRole(.parent); await parent.model.refreshParent()
        let nursery = try Fixture()
        nursery.liveSound.onNurserySoundRequest?()
        let update = try XCTUnwrap(nursery.liveSound.soundUpdates.last)
        parent.liveSound.onConnectionChange?(true); parent.liveSound.onNurserySoundUpdate?(update)
        await parent.model.changeNurserySound(.init(settings: .init(timerMinutes: 5), action: .play))
        let command = try XCTUnwrap(parent.liveSound.soundCommands.last)
        nursery.liveSound.onNurserySoundCommand?(command)
        let applied = await eventually { nursery.liveSound.soundUpdates.last?.commandID == command.id }; XCTAssertTrue(applied)
        parent.liveSound.onNurserySoundUpdate?(try XCTUnwrap(nursery.liveSound.soundUpdates.last))
        let id = command.id.uuidString.lowercased()
        for phase in ["requested", "sent", "confirmed"] {
            XCTAssertTrue(parent.model.log.lines.contains { $0.contains("nursery_sound phase=\(phase)") && $0.contains("command_id=\(id)") }, phase)
        }
        for phase in ["received", "applying", "applied"] {
            XCTAssertTrue(nursery.model.log.lines.contains { $0.contains("nursery_sound phase=\(phase)") && $0.contains("command_id=\(id)") }, phase)
        }
        for fixture in [parent, nursery] {
            let text = fixture.model.log.export.lowercased()
            XCTAssertFalse(text.contains(command.controlToken.uuidString.lowercased()))
            XCTAssertFalse(text.contains(fixture.listener.secret)); XCTAssertFalse(text.contains(fixture.listener.deviceId.uuidString.lowercased()))
        }
        nursery.model.stop()
    }
    @MainActor func testParentSoundTimeoutAndSendFailureAreLoggedWithSafeErrorDetails() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        fixture.liveSound.onConnectionChange?(true)
        fixture.liveSound.onNurserySoundUpdate?(.init(state: .init(), controlToken: UUID()))
        XCTAssertEqual(fixture.model.nurserySoundConfirmationTimeout, .seconds(8))
        fixture.model.nurserySoundConfirmationTimeout = .milliseconds(50)
        await fixture.model.changeNurserySound(.init(settings: .init(), action: .play))
        let timed = try XCTUnwrap(fixture.liveSound.soundCommands.last?.id)
        let finished = await eventually { !fixture.model.changingNurserySound }; XCTAssertTrue(finished)
        // The next command must fail on its own, not time out first on a slow Mac.
        fixture.model.nurserySoundConfirmationTimeout = .seconds(8)
        XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("phase=timed_out") && $0.contains("command_id=\(timed.uuidString.lowercased())") && $0.contains("reason=confirmation_timeout") })
        fixture.liveSound.commandError = URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://private-host/private-token"])
        fixture.liveSound.onNurserySoundUpdate?(.init(state: .init(), controlToken: UUID()))
        await fixture.model.changeNurserySound(.init(settings: .init(), action: .play))
        XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("nursery_sound phase=failed") && $0.contains("reason=transport") && $0.contains("code=-1001") })
        XCTAssertFalse(fixture.model.log.export.contains("private-token"))
    }
    @MainActor func testTimerAndPlaybackOnlyInterruptionHaveDistinctPersistentStopReasonsWithoutTickLogs() async throws {
        let driver = AudioDriver()
        var clock = ContinuousClock.now
        let audio = AudioLevelMonitor(driver: driver, currentTime: { clock })
        let fixture = try Fixture(audioService: audio)
        await fixture.model.changeNurserySound(.init(settings: .init(timerMinutes: 5), action: .play))
        let initial = fixture.model.log.lines.filter { $0.contains("nursery_sound") }.count
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(fixture.model.log.lines.filter { $0.contains("nursery_sound") }.count, initial)
        clock = clock.advanced(by: .seconds(301))
        let timed = await eventually { !fixture.model.nurserySound.playing }; XCTAssertTrue(timed)
        XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("phase=stopped") && $0.contains("reason=timer_expired") && $0.contains("playback_id=") })
        await fixture.model.changeNurserySound(.init(settings: .init(), action: .play))
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        let interrupted = await eventually { !fixture.model.nurserySound.playing }; XCTAssertTrue(interrupted)
        // The state changes before the asynchronous driver acknowledges Stop.
        let logged = await eventually { fixture.model.log.lines.contains { $0.contains("phase=stopped") && $0.contains("reason=interruption") } }; XCTAssertTrue(logged)
        XCTAssertTrue(fixture.model.log.export.contains("audio_interruption_began"))
        fixture.model.stop()
    }
    @MainActor func testPlaybackAndCaptureRestorationErrorsRetainDomainAndCode() async throws {
        let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver)
        let fixture = try Fixture(audioService: audio)
        try await audio.start()
        await fixture.model.changeNurserySound(.init(settings: .init(), action: .play))
        await driver.configure(failRestoration: true)
        await fixture.model.changeNurserySound(.init(settings: .init(), action: .stop))
        for phase in ["audio_failed", "capture_restore_failed", "failed"] {
            XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("nursery_sound phase=\(phase)") && $0.contains("domain=NSURLErrorDomain") && $0.contains("code=\(URLError.cannotOpenFile.rawValue)") }, phase)
        }
        fixture.model.stop()
    }
    @MainActor func testLockedNurseryKeepsItsConnectionWhileStartingAndStoppingSound() async throws {
        let driver = AudioDriver()
        let audio = AudioLevelMonitor(driver: driver)
        let fixture = try Fixture(audioService: audio)
        try await audio.start()
        fixture.model.setAppActive(false)
        for action in [NurserySoundRequest.Action.play, .stop] {
            fixture.liveSound.onNurserySoundRequest?()
            let token = try XCTUnwrap(fixture.liveSound.soundUpdates.last?.controlToken)
            let command = NurserySoundCommand(id: UUID(), controlToken: token, request: .init(settings: .init(), action: action))
            fixture.liveSound.onNurserySoundCommand?(command)
            let confirmed = await eventually { fixture.liveSound.soundUpdates.last?.commandID == command.id && !fixture.model.changingNurserySound }
            XCTAssertTrue(confirmed)
            XCTAssertNil(fixture.liveSound.soundUpdates.last?.failure)
            XCTAssertTrue(fixture.model.monitoring)
            XCTAssertEqual(fixture.model.nurserySound.playing, action == .play)
            XCTAssertEqual(fixture.liveSound.connectedDevice, fixture.listener.deviceId)
        }
        fixture.model.stop()
    }
    @MainActor func testOneClockSamplePerTickPreventsOrphanedPlaybackAtTheDeadline() async throws {
        let driver = AudioDriver()
        let now = ContinuousClock.now
        var ticking = false, reads = 0
        let audio = AudioLevelMonitor(driver: driver, currentTime: {
            guard ticking else { return now }
            reads += 1
            return now.advanced(by: reads == 1 ? .milliseconds(299_999) : .seconds(301))
        })
        try await audio.setNurserySound(.init(settings: .init(timerMinutes: 5), action: .play))
        ticking = true
        let stopped = await eventually { let current = await driver.current; return !current.state.playing }
        XCTAssertTrue(stopped, "Crossing the deadline must stop the driver, not just the displayed state")
        audio.stop()
    }
    @MainActor func testSettingsExpiryDuringDriverWorkRestoresCaptureBeforeReturning() async throws {
        let driver = AudioDriver(), gate = RequestGate()
        var clock = ContinuousClock.now
        let audio = AudioLevelMonitor(driver: driver, currentTime: { clock })
        var state = NurserySoundState(), activeCount = 0
        audio.onNurserySoundChange = { state = $0 }
        audio.onStatus = { if case .active = $0 { activeCount += 1 } }
        try await audio.start()
        try await audio.setNurserySound(.init(settings: .init(timerMinutes: 5), action: .play))
        await driver.configure(gate: gate)
        let editing = Task { try await audio.setNurserySound(.init(settings: .init(volume: 0.7, timerMinutes: 5), action: .updateSettings)) }
        let entered = await eventually { await driver.setAttempts == 2 }; XCTAssertTrue(entered)
        clock = clock.advanced(by: .seconds(301)); await gate.open(); try await editing.value
        XCTAssertFalse(state.playing); XCTAssertEqual(activeCount, 3)
        let current = await driver.current; XCTAssertTrue(current.capture); XCTAssertFalse(current.state.playing)
        audio.stop()
    }
    actor AudioDriver: AudioCaptureDriving {
        struct Operation: Sendable { var capture: Bool; var state: NurserySoundState }
        private var running = false
        var statusReads = 0
        var statusGate: RequestGate?
        var recoveryGate: RequestGate?
        var recoveryAttempts = 0
        var failRecovery = false
        var isRunning: Bool {
            get async {
                statusReads += 1
                let snapshot = running, gate = statusGate
                // Keep the gate installed until it opens so any second status
                // query also blocks. This reproduces competing notification reads.
                await gate?.wait()
                statusGate = nil
                return snapshot
            }
        }
        func blockNextStatusRead(_ gate: RequestGate) { statusGate = gate }
        func configureRecovery(gate: RequestGate? = nil, fail: Bool = false) { recoveryGate = gate; failRecovery = fail }
        var engineID = ObjectIdentifier(NSObject())
        var generation = 0
        var current = Operation(capture: false, state: .init())
        var operations: [Operation] = []
        var setAttempts = 0
        var nextSetGate: RequestGate?
        var failRestoration = false
        var canKeepCaptureOnStop = false
        func keepCaptureOnStop(_ enabled: Bool) { canKeepCaptureOnStop = enabled }
        func configure(gate: RequestGate? = nil, failRestoration: Bool = false) {
            nextSetGate = gate; self.failRestoration = failRestoration
        }
        func simulateEngineStopped() { running = false }
        func setEngineID(_ id: ObjectIdentifier) { engineID = id }
        func recoverConfiguration(generation requested: Int) async throws {
            recoveryAttempts += 1
            let gate = recoveryGate; recoveryGate = nil
            await gate?.wait()
            guard requested >= generation else { throw CancellationError() }; generation = requested
            if failRecovery { throw URLError(.cannotOpenFile) }
            running = current.capture || current.state.playing
        }
        var activationAttempts = 0
        var activationFailures = 0
        func failNextActivations(_ count: Int) { activationFailures = count }
        var captureTestModes: [AudioCaptureTestMode?] = []
        func setCaptureTestMode(_ mode: AudioCaptureTestMode?, generation requested: Int) throws -> AudioCaptureTestResult {
            guard requested >= generation else { throw CancellationError() }; generation = requested
            captureTestModes.append(mode)
            if failCaptureTest { failCaptureTest = false; running = false; throw URLError(.cannotOpenFile) }
            return AudioCaptureTestResult(voiceProcessing: mode != .measurement, bypassed: mode == .bypassed, rebuilt: mode == .measurement)
        }
        var failCaptureTest = false
        func failNextCaptureTest() { failCaptureTest = true }
        var restoreRequests = 0
        var restoreGate: RequestGate?
        func gateRestore(_ gate: RequestGate) { restoreGate = gate }
        var needsIdleVoiceProcessingRestore: Bool { running && current.capture && !current.state.playing }
        func restoreIdleVoiceProcessing(generation requested: Int) async throws -> Bool? {
            let gate = restoreGate; restoreGate = nil
            await gate?.wait()
            guard requested >= generation else { throw CancellationError() }; generation = requested
            restoreRequests += 1
            return true
        }
        var idleVoiceProcessingRequests: [Bool] = []
        var measurementOnlyRequests: [Bool] = []
        func activate(generation requested: Int, clearSound: Bool, idleVoiceProcessing: Bool, measurementOnly: Bool) throws -> Bool {
            activationAttempts += 1; idleVoiceProcessingRequests.append(idleVoiceProcessing)
            measurementOnlyRequests.append(measurementOnly)
            guard requested >= generation else { throw CancellationError() }; generation = requested
            if activationFailures > 0 {
                // The real driver tears down and deactivates when activation fails.
                activationFailures -= 1; running = false
                throw NSError(domain: NSOSStatusErrorDomain, code: 560557684)
            }
            current.capture = true
            if clearSound { current.state.playing = false; current.state.remainingSeconds = 0 }
            operations.append(current); running = true
            return (idleVoiceProcessing && !measurementOnly) || current.state.playing
        }
        func setSound(_ state: NurserySoundState, capture: Bool, generation requested: Int) async throws {
            setAttempts += 1
            let gate = nextSetGate; nextSetGate = nil
            await gate?.wait()
            guard requested >= generation else { throw CancellationError() }; generation = requested
            if state.playing { try Task.checkCancellation() }
            if capture, !state.playing, failRestoration { running = false; throw URLError(.cannotOpenFile) }
            current = Operation(capture: capture, state: state); operations.append(current)
            running = capture || state.playing
        }
        func stopSoundKeepingCapture(generation requested: Int) throws -> Bool {
            guard requested >= generation else { throw CancellationError() }; generation = requested
            guard canKeepCaptureOnStop, running, current.capture, current.state.playing else { return false }
            current.state.playing = false; current.state.remainingSeconds = 0
            operations.append(current)
            return true
        }
        func pause(generation requested: Int) {
            guard requested >= generation else { return }; generation = requested
            current.state.playing = false; current.state.remainingSeconds = 0; running = false
        }
        func stop(generation requested: Int) {
            guard requested >= generation else { return }; generation = requested
            current = Operation(capture: false, state: .init()); operations.append(current); running = false
        }
    }
    @MainActor func testQueuedRemotePlayCannotRunAfterLocalStopAndOldTokensAreRevoked() async throws {
        let fixture = try Fixture()
        fixture.liveSound.onNurserySoundRequest?()
        let token = try XCTUnwrap(fixture.liveSound.soundUpdates.last?.controlToken)
        let command = NurserySoundCommand(id: UUID(), controlToken: token, request: .init(settings: .init(), action: .play))
        fixture.liveSound.onNurserySoundCommand?(command)
        fixture.model.stop()
        for _ in 0..<100 { await Task.yield() }
        XCTAssertTrue(fixture.audio.soundRequests.isEmpty)
        XCTAssertFalse(fixture.model.nurserySound.playing)
        fixture.liveSound.onNurserySoundCommand?(.init(id: UUID(), controlToken: token, request: command.request))
        XCTAssertTrue(fixture.audio.soundRequests.isEmpty)
        XCTAssertEqual(fixture.liveSound.soundUpdates.last?.failure, "expired")
    }
    @MainActor func testAudioStopSupersedesAnInFlightPlayWithoutRestartingCapture() async throws {
        let driver = AudioDriver(), gate = RequestGate()
        let audio = AudioLevelMonitor(driver: driver)
        var state = NurserySoundState(); audio.onNurserySoundChange = { state = $0 }
        await driver.configure(gate: gate)
        let play = Task { try await audio.setNurserySound(.init(settings: .init(), action: .play)) }
        let started = await eventually { await driver.setAttempts == 1 }; XCTAssertTrue(started)
        audio.stop(); await gate.open()
        if case .success = await play.result { XCTFail("Superseded Play must fail") }
        XCTAssertFalse(state.playing)
        let current = await driver.current
        XCTAssertFalse(current.state.playing); XCTAssertFalse(current.capture)
    }
    @MainActor func testStoppingAndExpiringSoundRestoreCaptureAndAcknowledgeAfterRestoration() async throws {
        for timed in [false, true] {
            let driver = AudioDriver(), gate = RequestGate()
            var clock = ContinuousClock.now
            let audio = AudioLevelMonitor(driver: driver, currentTime: { clock })
            var state = NurserySoundState(), activeCount = 0
            audio.onNurserySoundChange = { state = $0 }
            audio.onStatus = { if case .active = $0 { activeCount += 1 } }
            try await audio.start()
            try await audio.setNurserySound(.init(settings: .init(timerMinutes: 5), action: .play))
            await driver.configure(gate: gate)
            var stopping: Task<Void, Error>?
            if timed { clock = clock.advanced(by: .seconds(301)) }
            else { stopping = Task { try await audio.setNurserySound(.init(settings: state.settings, action: .stop)) } }
            let restoring = await eventually { await driver.setAttempts == 2 }; XCTAssertTrue(restoring)
            XCTAssertTrue(state.playing, "Do not confirm Stop before restoration completes")
            XCTAssertEqual(activeCount, 2)
            await gate.open()
            try await stopping?.value
            let finished = await eventually { !state.playing }; XCTAssertTrue(finished)
            let current = await driver.current
            XCTAssertTrue(current.capture); XCTAssertFalse(current.state.playing)
            XCTAssertEqual(activeCount, 3)
            audio.stop()
        }
    }
    @MainActor func testStoppingAndExpiringSoundKeepAnActiveCaptureWithoutRecovery() async throws {
        for timed in [false, true] {
            let driver = AudioDriver()
            await driver.keepCaptureOnStop(true)
            var clock = ContinuousClock.now
            let audio = AudioLevelMonitor(driver: driver, currentTime: { clock })
            var state = NurserySoundState(), transitions: [String] = []
            audio.onNurserySoundChange = { state = $0 }
            audio.onStatus = { status in
                switch status {
                case .active: transitions.append("active")
                case .recovering: transitions.append("recovering")
                case .stopped: transitions.append("stopped")
                case .failed: transitions.append("failed")
                case .otherAudio: transitions.append("other")
                }
            }
            try await audio.start()
            try await audio.setNurserySound(.init(settings: .init(timerMinutes: 5), action: .play))
            let before = transitions
            if timed { clock = clock.advanced(by: .seconds(301)) }
            else { try await audio.setNurserySound(.init(settings: state.settings, action: .stop)) }
            let finished = await eventually { !state.playing }; XCTAssertTrue(finished)
            XCTAssertEqual(transitions, before, "A running microphone must not be marked interrupted or restarted")
            let current = await driver.current
            XCTAssertTrue(current.capture); XCTAssertFalse(current.state.playing)
            audio.stop()
        }
    }
    @MainActor func testTimerExpiryKeepsCurrentDetectionEpisode() async throws {
        let driver = AudioDriver()
        await driver.keepCaptureOnStop(true)
        let samples = AsyncStream<AudioLevelSample>.makeStream(bufferingPolicy: .bufferingNewest(64))
        var clock = ContinuousClock.now
        let audio = AudioLevelMonitor(driver: driver, currentTime: { clock }, sampleStream: samples.stream)
        let fixture = try Fixture(audioService: audio)
        await fixture.model.start()
        await fixture.model.changeNurserySound(.init(settings: .init(timerMinutes: 5), action: .play))
        for _ in 0..<24 {
            fixture.time.now = fixture.time.now.addingTimeInterval(0.25)
            samples.continuation.yield(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
        }
        let started = await eventually { fixture.model.snapshot.current != nil }; XCTAssertTrue(started)
        let episode = try XCTUnwrap(fixture.model.snapshot.current?.id)
        let historyCount = fixture.model.snapshot.history.count
        clock = clock.advanced(by: .seconds(301))
        let expired = await eventually { !fixture.model.nurserySound.playing }; XCTAssertTrue(expired)
        XCTAssertTrue(fixture.model.monitoring)
        XCTAssertEqual(fixture.model.snapshot.current?.id, episode)
        XCTAssertEqual(fixture.model.snapshot.history.count, historyCount)
        fixture.time.now = fixture.time.now.addingTimeInterval(0.25)
        samples.continuation.yield(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(fixture.model.snapshot.current?.id, episode)
        samples.continuation.finish(); fixture.model.stop()
    }
    @MainActor func testExpiredSoundEditDoesNotPlayAndRestorationFailureIsReported() async throws {
        let driver = AudioDriver()
        var clock = ContinuousClock.now
        let audio = AudioLevelMonitor(driver: driver, currentTime: { clock })
        var state = NurserySoundState(), failed = false
        audio.onNurserySoundChange = { state = $0 }
        audio.onStatus = { if case .failed = $0 { failed = true } }
        try await audio.start()
        try await audio.setNurserySound(.init(settings: .init(timerMinutes: 5), action: .play))
        clock = clock.advanced(by: .seconds(301))
        try await audio.setNurserySound(.init(settings: .init(volume: 0.7), action: .updateSettings))
        XCTAssertFalse(state.playing)
        let current = await driver.current; XCTAssertFalse(current.state.playing); XCTAssertTrue(current.capture)
        try await audio.setNurserySound(.init(settings: .init(), action: .play))
        await driver.configure(failRestoration: true)
        do { try await audio.setNurserySound(.init(settings: .init(), action: .stop)); XCTFail("Restoration should fail") } catch {}
        XCTAssertTrue(failed); XCTAssertFalse(state.playing)
        audio.stop()
    }
    @MainActor func testAnOldExpiryCannotStopOrCancelTheTimerOfANewerPlay() async throws {
        let driver = AudioDriver(), gate = RequestGate()
        var clock = ContinuousClock.now
        let audio = AudioLevelMonitor(driver: driver, currentTime: { clock })
        var state = NurserySoundState(); audio.onNurserySoundChange = { state = $0 }
        try await audio.setNurserySound(.init(settings: .init(timerMinutes: 5), action: .play))
        await driver.configure(gate: gate)
        clock = clock.advanced(by: .seconds(301))
        let stopping = await eventually { await driver.setAttempts == 2 }; XCTAssertTrue(stopping)
        try await audio.setNurserySound(.init(settings: .init(timerMinutes: 10), action: .play))
        await gate.open()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(state.playing); XCTAssertEqual(state.settings.timerMinutes, 10)
        clock = clock.advanced(by: .seconds(601))
        let expired = await eventually { !state.playing }; XCTAssertTrue(expired, "The newer Play must still have its own timer")
        let current = await driver.current; XCTAssertFalse(current.state.playing)
        audio.stop()
    }
    @MainActor func testConcreteSoundPlaybackSurvivesItsOwnCategoryChangeAndStopsOnInterruption() async throws {
        let audio = AudioLevelMonitor()
        var state = NurserySoundState()
        audio.onNurserySoundChange = { state = $0 }
        defer { audio.stop() }
        // Exercise the actual engine without audible output from the test host.
        try await audio.setNurserySound(.init(settings: .init(volume: 0, timerMinutes: 5), action: .play))
        XCTAssertTrue(state.playing)
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(state.playing, "Our own category change must not stop the newly started sound")
        try await audio.setNurserySound(.init(settings: .init(sound: .twinkleTwinkle, volume: 0, timerMinutes: 5), action: .updateSettings))
        XCTAssertEqual(state.settings.sound, .twinkleTwinkle)
        XCTAssertLessThan(state.remainingSeconds, 300, "Switching sound preserves the original countdown")
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        let stopped = await eventually { !state.playing }
        XCTAssertTrue(stopped)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                       AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(state.playing, "An interruption must not automatically restart nursery sound")
    }
    @MainActor func testSpeakerOverrideKeepsSoundAndMonitoringButDeviceRemovalStopsSound() async throws {
        let driver = AudioDriver()
        let audio = AudioLevelMonitor(driver: driver)
        var state = NurserySoundState()
        audio.onNurserySoundChange = { state = $0 }
        defer { audio.stop() }
        try await audio.start()
        for sound in [NurserySound.whiteNoise, .twinkleTwinkle] {
            try await audio.setNurserySound(.init(settings: .init(sound: sound), action: .play))
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.override.rawValue])
            try await Task.sleep(for: .milliseconds(100))
            let current = await driver.current
            XCTAssertTrue(state.playing)
            XCTAssertTrue(current.capture)
            XCTAssertEqual(current.state.settings.sound, sound)
        }
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        let stopped = await eventually { !state.playing }
        XCTAssertTrue(stopped)
        let current = await driver.current
        XCTAssertTrue(current.capture)
    }
    @MainActor func testConfigurationRouteChangesRecoverStoppedEngineWithoutStoppingSound() async throws {
        for capture in [false, true] {
            for reason in [AVAudioSession.RouteChangeReason.categoryChange, .routeConfigurationChange] {
                let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver)
                var state = NurserySoundState()
                audio.onNurserySoundChange = { state = $0 }
                if capture { try await audio.start() }
                try await audio.setNurserySound(.init(settings: .init(), action: .play))
                await driver.simulateEngineStopped()
                NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
                    userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
                let recovered = await eventually { await driver.isRunning }
                XCTAssertTrue(recovered)
                XCTAssertTrue(state.playing)
                let current = await driver.current
                XCTAssertEqual(current.capture, capture)
                XCTAssertTrue(current.state.playing)
                audio.stop()
            }
        }
    }
    @MainActor func testRouteNotificationDuringPlayWaitsForPublishedSoundState() async throws {
        let driver = AudioDriver(), gate = RequestGate(), audio = AudioLevelMonitor(driver: driver)
        var state = NurserySoundState()
        audio.onNurserySoundChange = { state = $0 }
        try await audio.start()
        await driver.configure(gate: gate)
        let play = Task { try await audio.setNurserySound(.init(settings: .init(), action: .play)) }
        let entered = await eventually { await driver.setAttempts == 1 }
        XCTAssertTrue(entered)
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue])
        try await Task.sleep(for: .milliseconds(50))
        await gate.open()
        try await play.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(state.playing)
        let current = await driver.current
        XCTAssertTrue(current.capture)
        XCTAssertTrue(current.state.playing)
        audio.stop()
    }
    @MainActor func testEngineConfigurationRecoveryPreservesPlaybackAndIgnoresOldEngine() async throws {
        for capture in [false, true] {
            let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver)
            let currentEngine = AVAudioEngine(), oldEngine = AVAudioEngine()
            await driver.setEngineID(ObjectIdentifier(currentEngine))
            var state = NurserySoundState()
            audio.onNurserySoundChange = { state = $0 }
            if capture { try await audio.start() }
            try await audio.setNurserySound(.init(settings: .init(), action: .play))
            await driver.simulateEngineStopped()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: oldEngine)
            try await Task.sleep(for: .milliseconds(100))
            let stillStopped = await driver.isRunning
            XCTAssertFalse(stillStopped, "A notification from a replaced engine must be ignored")
            XCTAssertTrue(state.playing)
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: currentEngine)
            let recovered = await eventually { await driver.isRunning }
            XCTAssertTrue(recovered)
            let current = await driver.current
            XCTAssertEqual(current.capture, capture)
            XCTAssertTrue(current.state.playing)
            XCTAssertTrue(state.playing)
            audio.stop()
        }
    }
    @MainActor func testInterruptionDuringPlaySupersedesThePendingStart() async throws {
        let driver = AudioDriver(), gate = RequestGate(), audio = AudioLevelMonitor(driver: driver)
        var state = NurserySoundState()
        audio.onNurserySoundChange = { state = $0 }
        try await audio.start()
        await driver.configure(gate: gate)
        let play = Task { try await audio.setNurserySound(.init(settings: .init(), action: .play)) }
        let entered = await eventually { await driver.setAttempts == 1 }
        XCTAssertTrue(entered)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        let paused = await eventually { !(await driver.isRunning) }
        XCTAssertTrue(paused)
        await gate.open()
        if case .success = await play.result { XCTFail("An interrupted start must not succeed") }
        XCTAssertFalse(state.playing)
        let current = await driver.current
        XCTAssertFalse(current.state.playing)
        audio.stop()
    }
    @MainActor func testRepeatedConfigurationFailuresStopVisiblyWithoutRebuilding() async throws {
        let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver)
        var state = NurserySoundState(), failed = false
        audio.onNurserySoundChange = { state = $0 }
        audio.onStatus = { if case .failed = $0 { failed = true } }
        try await audio.start()
        try await audio.setNurserySound(.init(settings: .init(), action: .play))
        for _ in 0..<2 {
            await driver.simulateEngineStopped()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
            let recovered = await eventually { await driver.isRunning }
            XCTAssertTrue(recovered)
        }
        await driver.simulateEngineStopped()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
        let stopped = await eventually { !state.playing }
        XCTAssertTrue(stopped)
        let reported = await eventually { failed }
        XCTAssertTrue(reported)
        let running = await driver.isRunning
        XCTAssertFalse(running)
        let current = await driver.current
        XCTAssertFalse(current.capture)
        let attempts = await driver.setAttempts
        XCTAssertEqual(attempts, 1, "The limit must not launch a fallback graph rebuild")
        XCTAssertFalse(current.state.playing)
        audio.stop()
    }
    @MainActor func testIsolatedConfigurationRecoveriesDoNotExhaustALifetimeLimit() async throws {
        let driver = AudioDriver()
        var clock = ContinuousClock.now
        let audio = AudioLevelMonitor(driver: driver, currentTime: { clock })
        var failed = false
        audio.onStatus = { if case .failed = $0 { failed = true } }
        try await audio.start()
        for attempt in 1...4 {
            await driver.simulateEngineStopped()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
            let recovered = await eventually { await driver.isRunning }; XCTAssertTrue(recovered)
            let count = await driver.recoveryAttempts
            XCTAssertEqual(count, attempt)
            XCTAssertFalse(failed)
            clock = clock.advanced(by: .seconds(61))
        }
        audio.stop()
    }
    @MainActor func testExternalEventsAreNotLostWhileConfigurationReadsDriverStatus() async throws {
        for event in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                      AVAudioSession.mediaServicesWereResetNotification] {
            let driver = AudioDriver(), gate = RequestGate(), audio = AudioLevelMonitor(driver: driver)
            var state = NurserySoundState()
            audio.onNurserySoundChange = { state = $0 }
            try await audio.start()
            try await audio.setNurserySound(.init(settings: .init(), action: .play))
            await driver.simulateEngineStopped()
            let before = await driver.statusReads
            await driver.blockNextStatusRead(gate)
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
            let reading = await eventually { await driver.statusReads > before }
            XCTAssertTrue(reading)
            NotificationCenter.default.post(name: event, object: nil, userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            let stopped = await eventually { !state.playing }
            XCTAssertTrue(stopped, "External events must not wait for configuration status reads")
            await gate.open()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertFalse(state.playing)
            let attempts = await driver.recoveryAttempts
            XCTAssertEqual(attempts, 0, "Stale configuration recovery must not resurrect playback")
            if event == AVAudioSession.interruptionNotification {
                do { try await audio.setNurserySound(.init(settings: .init(), action: .play)); XCTFail("Cannot play during interruption") }
                catch {}
            }
            audio.stop()
        }
    }
    @MainActor func testStopSoundDuringInterruptionCannotReactivateCapture() async throws {
        let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver)
        var state = NurserySoundState()
        audio.onNurserySoundChange = { state = $0 }
        try await audio.start()
        try await audio.setNurserySound(.init(settings: .init(), action: .play))
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        let stopped = await eventually { !state.playing }
        XCTAssertTrue(stopped)
        try await audio.setNurserySound(.init(settings: .init(), action: .stop))
        let running = await driver.isRunning
        XCTAssertFalse(running)
        let attempts = await driver.setAttempts
        XCTAssertEqual(attempts, 1)
        audio.stop()
    }
    @MainActor func testRecoveryAsksForVoiceProcessingEvenWhileLocked() async throws {
        let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver)
        try await audio.start(idleVoiceProcessing: true)
        func routeLost(attempts: Int) async -> Bool {
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            return await eventually { await driver.activationAttempts == attempts }
        }
        // A recovery in measurement (12 Nov, 07:34) must not keep capture there:
        // every rebuild asks again, and the driver falls back only if iOS refuses.
        let first = await routeLost(attempts: 2); XCTAssertTrue(first)
        let second = await routeLost(attempts: 3); XCTAssertTrue(second)
        audio.stop()
        // Calibration never asks for voice processing, and neither do its recoveries.
        try await audio.start()
        let calibrating = await routeLost(attempts: 5); XCTAssertTrue(calibrating)
        let requests = await driver.idleVoiceProcessingRequests
        XCTAssertEqual(requests, [true, true, true, false, false])
        audio.stop()
    }
    @MainActor func testForegroundRestoresVoiceProcessingOnlyForIdleMonitoring() async throws {
        let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver)
        var statuses: [String] = []
        audio.onStatus = { status in
            switch status {
            case .recovering: statuses.append("recovering")
            case .active: statuses.append("active")
            default: statuses.append("other")
            }
        }
        await audio.restoreIdleVoiceProcessing()
        try await audio.start(idleVoiceProcessing: true)
        statuses.removeAll()
        await audio.restoreIdleVoiceProcessing()
        // Detection is suspended for the rebuild, then resumes.
        XCTAssertEqual(statuses, ["recovering", "active"])
        try await audio.setNurserySound(.init(settings: .init(), action: .play))
        await audio.restoreIdleVoiceProcessing()
        audio.stop()
        try await audio.start()
        await audio.restoreIdleVoiceProcessing()
        let restores = await driver.restoreRequests
        XCTAssertEqual(restores, 1)
        audio.stop()
    }
    @MainActor func testCaptureTestRestoresTheStartModeAndNeverRunsUnderSound() async throws {
        let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver)
        do { _ = try await audio.setCaptureTestMode(.measurement); XCTFail("needs monitoring") } catch {}
        try await audio.start(idleVoiceProcessing: true)
        _ = try await audio.setCaptureTestMode(.bypassed)
        _ = try await audio.setCaptureTestMode(nil)
        try await audio.setNurserySound(.init(settings: .init(), action: .play))
        do { _ = try await audio.setCaptureTestMode(.measurement); XCTFail("sound playing") } catch {}
        let modes = await driver.captureTestModes
        XCTAssertEqual(modes, [.bypassed, nil])
        audio.stop()
    }
    @MainActor func testStartRecoversWhenInterruptionEndIsNeverDelivered() async throws {
        for reset in [false, true] {
            let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver)
            var active = 0
            audio.onStatus = { if case .active = $0 { active += 1 } }
            try await audio.start()
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
            let paused = await eventually { await !driver.isRunning }
            XCTAssertTrue(paused)
            if reset {
                // A media-services reset clears the interruption without a person's Start.
                NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
                let recovered = await eventually { await driver.isRunning }
                XCTAssertTrue(recovered)
            } else {
                // No interruption-ended notification: Stop, then Start must be able to reactivate.
                audio.stop()
                try await audio.start()
                let running = await driver.isRunning
                XCTAssertTrue(running)
            }
            XCTAssertEqual(active, 2)
            try await audio.setNurserySound(.init(settings: .init(), action: .play))
            audio.stop()
        }
    }
    func testCaptureAndPlaybackSessionsAreMixableSoTheyCanActivateInTheBackground() {
        // A non-mixable session cannot go active in the background ('!int'),
        // which left a locked Listener without a microphone after Find My.
        XCTAssertTrue(AudioSessionPolicy.captureOptions.contains(.mixWithOthers))
        XCTAssertTrue(AudioSessionPolicy.captureOptions.contains(.defaultToSpeaker))
        XCTAssertTrue(AudioSessionPolicy.playbackOptions.contains(.mixWithOthers))
    }
    @MainActor func testOtherAppAudioPausesDetectionUntilItStopsWithoutReleasingCapture() async throws {
        let driver = AudioDriver()
        var otherAudio = true, polls = 0, clock = ContinuousClock.now
        // Only the test moves this clock, so a slow Mac cannot stretch a gap past the resume delay.
        let audio = AudioLevelMonitor(driver: driver, currentTime: { clock }, otherAudioPlaying: { polls += 1; return otherAudio },
                                      otherAudioPollInterval: .milliseconds(10))
        func set(otherAudio playing: Bool, after gap: Duration) async -> Bool {
            otherAudio = playing; clock = clock.advanced(by: gap)
            let seen = polls
            return await eventually { polls > seen }
        }
        var statuses: [String] = []
        audio.onStatus = { status in
            switch status {
            case .active: statuses.append("active")
            case .otherAudio: statuses.append("other")
            case .recovering: statuses.append("recovering")
            case .failed: statuses.append("failed")
            case .stopped: statuses.append("stopped")
            }
        }
        defer { audio.stop() }
        // Starting while media plays must not score the speaker output.
        try await audio.start()
        XCTAssertEqual(statuses, ["other"])
        // A pulsing sound (Find My) has short gaps; they must not resume detection.
        for _ in 0..<3 {
            let gap = await set(otherAudio: false, after: .seconds(4)); XCTAssertTrue(gap)
            let pulse = await set(otherAudio: true, after: .milliseconds(500)); XCTAssertTrue(pulse)
        }
        XCTAssertEqual(statuses, ["other"], "Gaps shorter than the resume delay keep detection paused")
        XCTAssertTrue(audio.otherAudioHeardSinceLastCheck())
        let quiet = await set(otherAudio: false, after: .seconds(1)); XCTAssertTrue(quiet)
        XCTAssertFalse(audio.otherAudioHeardSinceLastCheck(), "Reports the sound stopped before detection resumes")
        XCTAssertEqual(statuses, ["other"])
        clock = clock.advanced(by: .seconds(4))
        let resumed = await eventually { statuses.last == "active" }; XCTAssertTrue(resumed)
        otherAudio = true
        let paused = await eventually { statuses.last == "other" }; XCTAssertTrue(paused)
        XCTAssertEqual(statuses, ["other", "active", "other"], "Polling reports transitions only")
        let running = await driver.isRunning
        XCTAssertTrue(running, "Other audio pauses detection; the microphone keeps running")
        // A real interruption owns the status until it ends.
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        let interrupted = await eventually { statuses.last == "recovering" }; XCTAssertTrue(interrupted)
        otherAudio = false
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(statuses.last, "recovering")
    }
    @MainActor func testOtherAudioPauseKeepsCheckInsAndAlertsWithItsReasonAfterAMinute() async throws {
        // The one-second local-state timer runs the stall check and the minute check.
        let fixture = try Fixture(automaticallyStart: true)
        await fixture.model.start()
        fixture.audio.onStatus?(.otherAudio)
        XCTAssertTrue(fixture.model.otherAudioPaused)
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertTrue(fixture.model.microphoneActive, "The microphone stays on")
        XCTAssertFalse(fixture.model.standby, "Nobody asked for this pause")
        XCTAssertTrue(fixture.model.snapshot.timelineEvents.contains { $0.kind == "detection_paused" })
        let reported = await eventually {
            await fixture.backend.beats.last.map { $0.detectionPaused == CryAlert.otherAudioReason && $0.microphoneActive == true && !$0.monitoring } ?? false
        }
        XCTAssertTrue(reported, "Check-ins continue and carry the reason")
        // Keep samples arriving so the stall check sees a healthy microphone.
        let start = fixture.time.now
        for second in stride(from: 2, through: 58, by: 2) {
            fixture.time.now = start.addingTimeInterval(Double(second))
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
            for _ in 0..<5 { await Task.yield() }
            await fixture.model.tick()
        }
        // Let the local timer observe 58 seconds before checking nothing was queued.
        try await Task.sleep(for: .milliseconds(1300))
        var failures = await fixture.backend.sent.filter(\.isMonitoringFailure)
        XCTAssertTrue(failures.isEmpty, "Under a minute: no alert")
        XCTAssertTrue(fixture.model.otherAudioPaused)
        fixture.time.now = start.addingTimeInterval(60)
        fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
        for _ in 0..<5 { await Task.yield() }
        await fixture.model.tick()
        let sent = await eventually { await fixture.backend.sent.contains { $0.isMonitoringFailure } }
        XCTAssertTrue(sent)
        failures = await fixture.backend.sent.filter(\.isMonitoringFailure)
        XCTAssertEqual(failures.first?.reason, CryAlert.otherAudioReason)
        // When the sound stops, detection resumes and the alert is withdrawn locally.
        fixture.audio.onStatus?(.active)
        XCTAssertTrue(fixture.model.monitoring)
        XCTAssertFalse(fixture.model.otherAudioPaused)
        XCTAssertTrue(fixture.model.snapshot.timelineEvents.contains { $0.kind == "detection_resumed" })
        XCTAssertTrue(fixture.model.log.export.contains("monitoring_failure_alert_cleared"))
        fixture.model.stop()
    }
    @MainActor func testOtherAudioThatAlreadyStoppedNeverAlertsWhileDetectionWaitsToResume() async throws {
        let fixture = try Fixture(automaticallyStart: true)
        await fixture.model.start()
        fixture.audio.onStatus?(.otherAudio)
        let start = fixture.time.now
        for second in stride(from: 2, through: 56, by: 2) {
            fixture.time.now = start.addingTimeInterval(Double(second))
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
            for _ in 0..<5 { await Task.yield() }
        }
        // The sound stops at 57 s; detection is still paused for its quiet period.
        fixture.audio.otherAudioPlayingNow = false
        for second in [58.0, 60, 62] {
            fixture.time.now = start.addingTimeInterval(second)
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
            for _ in 0..<5 { await Task.yield() }
            try await Task.sleep(for: .milliseconds(1100))
        }
        XCTAssertTrue(fixture.model.otherAudioPaused)
        let failures = await fixture.backend.sent.filter(\.isMonitoringFailure)
        XCTAssertTrue(failures.isEmpty, "No alert after the sound stopped")
        fixture.model.stop()
    }
    @MainActor func testOtherAudioDuringStandbyNeverAlerts() async throws {
        let fixture = try Fixture(automaticallyStart: true)
        await fixture.model.start()
        fixture.model.pauseMonitoring()
        fixture.audio.onStatus?(.otherAudio)
        XCTAssertTrue(fixture.model.standby)
        let start = fixture.time.now
        for second in stride(from: 2, through: 70, by: 2) {
            fixture.time.now = start.addingTimeInterval(Double(second))
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
            for _ in 0..<5 { await Task.yield() }
            await fixture.model.tick()
        }
        try await Task.sleep(for: .milliseconds(1300))
        let failures = await fixture.backend.sent.filter(\.isMonitoringFailure)
        XCTAssertTrue(failures.isEmpty, "A person's Standby already means detection is off")
        let lastBeat = await fixture.backend.beats.last
        XCTAssertNil(lastBeat?.detectionPaused, "Standby is reported as Standby")
        fixture.model.stop()
    }
    func testOlderServersNeverReceivePauseFields() throws {
        let alert = CryAlert(episodeId: UUID(), listenerId: UUID(), cryStartedAt: Date(), durationSeconds: 0, createdAt: Date(),
                             isRepeat: false, type: CryAlert.monitoringFailedType, reason: CryAlert.otherAudioReason)
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AlertUpload(alert: alert))) as? [String: Any]
        XCTAssertNil(plain?["reason"], "Unknown keys make older servers reject the whole alert")
        let supported = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AlertUpload(alert: alert, includeReason: true))) as? [String: Any]
        XCTAssertEqual(supported?["reason"] as? String, CryAlert.otherAudioReason)
        let beat = Heartbeat(listenerId: UUID(), timestamp: Date(), monitoring: false, batteryLevel: nil, powerConnected: true, state: .quiet,
                             currentEpisode: nil, episodes: [],
                             timelineEvents: [TimelineEvent(kind: "detection_paused", occurredAt: Date()), TimelineEvent(kind: "detection_resumed", occurredAt: Date())],
                             microphoneActive: true, detectionPaused: CryAlert.otherAudioReason)
        let features = ServerFeatures()
        let old = beat.compatible(with: features)
        XCTAssertNil(old.detectionPaused)
        XCTAssertEqual(old.timelineEvents?.map(\.kind), ["audio_interrupted", "audio_resumed"])
        features.observe("detection-pause")
        XCTAssertEqual(beat.compatible(with: features).detectionPaused, CryAlert.otherAudioReason)
        features.observe(nil)
        XCTAssertFalse(features.detectionPause, "A response without the header withdraws support")
    }
    @MainActor func testInterruptionEndRetriesBackgroundReactivationBeforeGivingUp() async throws {
        for (failures, recovers) in [(2, true), (10, false)] {
            let driver = AudioDriver()
            let audio = AudioLevelMonitor(driver: driver,
                reactivationRetryDelays: [.milliseconds(10), .milliseconds(10), .milliseconds(10)])
            var active = 0, failed = 0
            audio.onStatus = { status in
                if case .active = status { active += 1 }
                if case .failed = status { failed += 1 }
            }
            try await audio.start()
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
            let paused = await eventually { await !driver.isRunning }; XCTAssertTrue(paused)
            await driver.failNextActivations(failures)
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                           AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
            let settled = await eventually { recovers ? active == 2 : failed == 1 }
            XCTAssertTrue(settled, "failures=\(failures)")
            let attempts = await driver.activationAttempts
            // One start, the immediate attempt, then up to three retries.
            XCTAssertEqual(attempts, recovers ? 1 + 1 + failures : 1 + 1 + 3)
            XCTAssertEqual(failed, recovers ? 0 : 1)
            let running = await driver.isRunning
            XCTAssertEqual(running, recovers)
            audio.stop()
        }
    }
    @MainActor func testLaterRetriesUseMeasurementAndKeepTheStartMode() async throws {
        let driver = AudioDriver()
        let audio = AudioLevelMonitor(driver: driver, reactivationRetryDelays: [.milliseconds(1), .milliseconds(1), .milliseconds(1)])
        var active = 0
        audio.onStatus = { if case .active = $0 { active += 1 } }
        try await audio.start(idleVoiceProcessing: true)
        // The immediate attempt and two retries fail; the third succeeds.
        await driver.failNextActivations(3)
        func routeLost() {
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        }
        routeLost()
        let recovered = await eventually { active == 2 }; XCTAssertTrue(recovered)
        var measurementOnly = await driver.measurementOnlyRequests
        XCTAssertEqual(measurementOnly, [false, false, false, true, true])
        // The next recovery tries voice processing again.
        routeLost()
        let again = await eventually { active == 3 }; XCTAssertTrue(again)
        measurementOnly = await driver.measurementOnlyRequests
        XCTAssertEqual(measurementOnly, [false, false, false, true, true, false])
        let requests = await driver.idleVoiceProcessingRequests
        XCTAssertEqual(requests, Array(repeating: true, count: 6), "opening the app must still restore voice processing")
        audio.stop()
    }
    func testSessionStaysActiveWheneverMeasurementFallbackFollows() {
        let stages: [NurseryAudioFailure.Stage] = [.session, .voiceProcessing, .input, .synthesis, .player, .engine]
        let refusal = NSError(domain: NSOSStatusErrorDomain, code: 560557684), other = URLError(.cannotOpenFile)
        var plan = IdleCaptureModePlan(); plan.desired = true; plan.beginBuild()
        for stage in stages {
            for error in [refusal, other] as [any Error] {
                XCTAssertTrue(plan.keepsSession(after: error, at: stage, capturing: true, soundPlaying: false), "\(stage)")
            }
            XCTAssertFalse(plan.keepsSession(after: CancellationError(), at: stage, capturing: true, soundPlaying: false))
        }
        // A refused sound restores capture next; other sound failures release the session.
        XCTAssertTrue(plan.keepsSession(after: refusal, at: .session, capturing: true, soundPlaying: true))
        XCTAssertFalse(plan.keepsSession(after: other, at: .engine, capturing: true, soundPlaying: true))
        XCTAssertFalse(plan.keepsSession(after: refusal, at: .session, capturing: false, soundPlaying: true))
        // Nothing follows a failed measurement build, after a fallback or on its own.
        plan.fellBack()
        XCTAssertFalse(plan.fallsBack(after: other, capturing: true, soundPlaying: false))
        XCTAssertFalse(plan.keepsSession(after: refusal, at: .session, capturing: true, soundPlaying: false))
        plan.beginBuild(measurementOnly: true)
        XCTAssertFalse(plan.built)
        XCTAssertFalse(plan.keepsSession(after: other, at: .engine, capturing: true, soundPlaying: false))
        XCTAssertTrue(plan.needsRestore(capturing: true, soundPlaying: false, voiceProcessingRunning: false))
    }
    @MainActor func testStopSupersedesConfigurationRecoveryInFlight() async throws {
        let driver = AudioDriver(), gate = RequestGate(), audio = AudioLevelMonitor(driver: driver)
        var state = NurserySoundState(), active = 0
        audio.onNurserySoundChange = { state = $0 }
        audio.onStatus = { if case .active = $0 { active += 1 } }
        try await audio.start()
        try await audio.setNurserySound(.init(settings: .init(), action: .play))
        await driver.simulateEngineStopped()
        await driver.configureRecovery(gate: gate)
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
        let entered = await eventually { await driver.recoveryAttempts == 1 }
        XCTAssertTrue(entered)
        let activeBefore = active
        audio.stop()
        await gate.open()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(state.playing)
        XCTAssertEqual(active, activeBefore)
        let running = await driver.isRunning
        XCTAssertFalse(running)
    }
    @MainActor func testRecoveryFailureStopsAndReportsFailureInsteadOfRebuilding() async throws {
        let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver)
        var state = NurserySoundState(), failed = false
        audio.onNurserySoundChange = { state = $0 }
        audio.onStatus = { if case .failed = $0 { failed = true } }
        try await audio.start()
        try await audio.setNurserySound(.init(settings: .init(), action: .play))
        await driver.simulateEngineStopped()
        await driver.configureRecovery(fail: true)
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
        let reported = await eventually { failed }
        XCTAssertTrue(reported)
        XCTAssertFalse(state.playing)
        let attempts = await driver.setAttempts
        XCTAssertEqual(attempts, 1)
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
        try await Task.sleep(for: .milliseconds(80))
        let recoveries = await driver.recoveryAttempts
        XCTAssertEqual(recoveries, 1, "A failed session must not restart from a later configuration event")
        audio.stop()
    }
    @MainActor func testOtherCaregiverCannotUndoTimerChangeWithAStaleVolumeCommand() async throws {
        let fixture = try Fixture()
        await fixture.model.changeNurserySound(.init(settings: .init(timerMinutes: 60), action: .play))
        fixture.liveSound.onNurserySoundRequest?()
        let staleToken = try XCTUnwrap(fixture.liveSound.soundUpdates.last?.controlToken)
        let timerCommand = NurserySoundCommand(id: UUID(), controlToken: staleToken,
            request: .init(settings: .init(timerMinutes: 5), action: .updateSettings, restartTimer: true))
        fixture.liveSound.onNurserySoundCommand?(timerCommand)
        let changed = await eventually { fixture.liveSound.soundUpdates.last?.commandID == timerCommand.id && !fixture.model.changingNurserySound }
        XCTAssertTrue(changed)
        let staleVolume = NurserySoundCommand(id: UUID(), controlToken: staleToken,
            request: .init(settings: .init(volume: 0.7, timerMinutes: 60), action: .updateSettings))
        fixture.liveSound.onNurserySoundCommand?(staleVolume)
        XCTAssertEqual(fixture.liveSound.soundUpdates.last?.failure, "expired")
        XCTAssertEqual(fixture.model.nurserySound.settings.timerMinutes, 5)
        XCTAssertEqual(fixture.audio.soundRequests.count, 2)
        let fresh = try XCTUnwrap(fixture.liveSound.soundUpdates.last)
        var settings = fresh.state.settings; settings.volume = 0.7
        let retry = NurserySoundCommand(id: UUID(), controlToken: fresh.controlToken,
            request: .init(settings: settings, action: .updateSettings))
        fixture.liveSound.onNurserySoundCommand?(retry)
        let confirmed = await eventually { fixture.liveSound.soundUpdates.last?.commandID == retry.id && !fixture.model.changingNurserySound }
        XCTAssertTrue(confirmed)
        XCTAssertNil(fixture.liveSound.soundUpdates.last?.failure)
        XCTAssertEqual(fixture.model.nurserySound.settings.volume, 0.7)
        XCTAssertEqual(fixture.model.nurserySound.settings.timerMinutes, 5)
        XCTAssertLessThanOrEqual(fixture.model.nurserySound.remainingSeconds, 300)
        fixture.model.stop()
    }
    @MainActor func testRestartingSameTimerRevokesOlderSoundCommands() async throws {
        let fixture = try Fixture()
        await fixture.model.changeNurserySound(.init(settings: .init(timerMinutes: 5), action: .play))
        fixture.liveSound.onNurserySoundRequest?()
        let token = try XCTUnwrap(fixture.liveSound.soundUpdates.last?.controlToken)
        let reset = NurserySoundCommand(id: UUID(), controlToken: token,
            request: .init(settings: fixture.model.nurserySound.settings, action: .updateSettings, restartTimer: true))
        fixture.liveSound.onNurserySoundCommand?(reset)
        let confirmed = await eventually { fixture.liveSound.soundUpdates.last?.commandID == reset.id && !fixture.model.changingNurserySound }
        XCTAssertTrue(confirmed)
        fixture.liveSound.onNurserySoundCommand?(.init(id: UUID(), controlToken: token,
            request: .init(settings: .init(sound: .twinkleTwinkle, timerMinutes: 60), action: .play)))
        XCTAssertEqual(fixture.liveSound.soundUpdates.last?.failure, "expired")
        XCTAssertEqual(fixture.audio.soundRequests.count, 2)
        XCTAssertEqual(fixture.model.nurserySound.settings.timerMinutes, 5)
        fixture.model.stop()
    }
    @MainActor func testNurserySoundWorksInStandbyAndDuplicateRemotePlayDoesNotRestartTimer() async throws {
        let fixture = try Fixture()
        await fixture.model.start(); fixture.model.pauseMonitoring()
        fixture.liveSound.onNurserySoundRequest?()
        let token = try XCTUnwrap(fixture.liveSound.soundUpdates.last?.controlToken)
        let request = NurserySoundRequest(settings: .init(sound: .twinkleTwinkle, timerMinutes: 5), action: .play)
        let command = NurserySoundCommand(id: UUID(), controlToken: token, request: request)
        fixture.liveSound.onNurserySoundCommand?(command)
        let applied = await eventually { fixture.liveSound.soundUpdates.last?.commandID == command.id }
        XCTAssertTrue(applied)
        XCTAssertTrue(fixture.model.nurserySound.playing)
        XCTAssertTrue(fixture.model.standby)
        XCTAssertEqual(fixture.audio.stops, 0)
        fixture.liveSound.onNurserySoundCommand?(command)
        XCTAssertEqual(fixture.audio.soundRequests.count, 1)
        fixture.model.stop()
        XCTAssertFalse(fixture.model.nurserySound.playing)
    }
    @MainActor func testOpeningTheListenerRestoresVoiceProcessingForRemotePlay() async throws {
        let fixture = try Fixture()
        fixture.model.setAppActive(true)
        await fixture.model.start()
        fixture.model.setAppActive(false)
        fixture.model.setAppActive(true)
        await fixture.model.voiceProcessingRestoreTask?.value
        XCTAssertEqual(fixture.audio.restores, 1)
        // Standby keeps the microphone live, so it restores too.
        fixture.model.pauseMonitoring()
        let paused = await eventually { fixture.model.standby }
        XCTAssertTrue(paused)
        fixture.model.setAppActive(true)
        await fixture.model.voiceProcessingRestoreTask?.value
        XCTAssertEqual(fixture.audio.restores, 2)
        fixture.model.stop()
        let restoresAfterStop = fixture.audio.restores
        fixture.model.setAppActive(true)
        await fixture.model.voiceProcessingRestoreTask?.value
        XCTAssertEqual(fixture.audio.restores, restoresAfterStop)
    }
    @MainActor func testFailedCaptureTestRebuildRecoversTheMicrophone() async throws {
        let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver, reactivationRetryDelays: [.milliseconds(1)])
        var last = ""
        audio.onStatus = { status in
            if case .active = status { last = "active" } else if case .failed = status { last = "failed" } else { last = "other" }
        }
        try await audio.start(idleVoiceProcessing: true)
        await driver.failNextCaptureTest()
        do { _ = try await audio.setCaptureTestMode(.measurement); XCTFail("rebuild failed") } catch {}
        // Capture was torn down; it is reactivated rather than left deaf.
        let attempts = await driver.activationAttempts
        let running = await driver.isRunning
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(running)
        XCTAssertEqual(last, "active")
        audio.stop()
    }
    @MainActor func testSettingsUpdateDuringRestoreStillResumesDetection() async throws {
        let driver = AudioDriver(), audio = AudioLevelMonitor(driver: driver), gate = RequestGate()
        var last = ""
        audio.onStatus = { status in
            if case .recovering = status { last = "recovering" } else if case .active = status { last = "active" } else { last = "other" }
        }
        try await audio.start(idleVoiceProcessing: true)
        await driver.gateRestore(gate)
        let restore = Task { await audio.restoreIdleVoiceProcessing() }
        let rebuilding = await eventually { last == "recovering" }
        XCTAssertTrue(rebuilding)
        // A settings edit supersedes the restore without reconfiguring capture.
        let update = Task { try await audio.setNurserySound(.init(settings: .init(timerMinutes: 10), action: .updateSettings)) }
        await gate.open()
        await restore.value
        try await update.value
        XCTAssertEqual(last, "active")
        audio.stop()
    }
    func testIdleCaptureModePlanKeepsTheStartModeAcrossFallbacksAndTests() {
        var plan = IdleCaptureModePlan()
        plan.desired = true
        plan.beginBuild(); XCTAssertTrue(plan.built)
        // Locked: iOS refuses voice processing and capture falls back.
        plan.fellBack(); XCTAssertFalse(plan.built)
        XCTAssertTrue(plan.needsRestore(capturing: true, soundPlaying: false, voiceProcessingRunning: false))
        XCTAssertFalse(plan.needsRestore(capturing: true, soundPlaying: true, voiceProcessingRunning: false))
        XCTAssertFalse(plan.needsRestore(capturing: true, soundPlaying: false, voiceProcessingRunning: true))
        XCTAssertFalse(plan.needsRestore(capturing: false, soundPlaying: false, voiceProcessingRunning: false))
        // The next rebuild aims for voice processing again.
        plan.beginBuild(); XCTAssertTrue(plan.built)
        // An A/B measurement segment survives recovery rebuilds. If the test
        // could not restore it, opening the app still restores voice processing.
        plan.testOverride = false
        plan.beginBuild(); XCTAssertFalse(plan.built)
        XCTAssertTrue(plan.needsRestore(capturing: true, soundPlaying: false, voiceProcessingRunning: false))
        // Calibration never asks for voice processing.
        plan = IdleCaptureModePlan()
        plan.beginBuild(); XCTAssertFalse(plan.built)
        XCTAssertFalse(plan.needsRestore(capturing: true, soundPlaying: false, voiceProcessingRunning: false))
    }
    @MainActor func testLockedNurseryReportsBlockedRemotePlayAndStartRequestsVoiceProcessing() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        // A foreground Start prepares capture for remote sound while locked.
        XCTAssertEqual(fixture.audio.idleVoiceProcessingRequests, [true])
        fixture.audio.soundError = NurseryAudioFailure(stage: .session,
            underlying: NSError(domain: NSOSStatusErrorDomain, code: 560557684))
        fixture.liveSound.onNurserySoundRequest?()
        let token = try XCTUnwrap(fixture.liveSound.soundUpdates.last?.controlToken)
        let command = NurserySoundCommand(id: UUID(), controlToken: token,
            request: NurserySoundRequest(settings: .init(sound: .whiteNoise, timerMinutes: 5), action: .play))
        fixture.liveSound.onNurserySoundCommand?(command)
        let rejected = await eventually { fixture.liveSound.soundUpdates.last?.commandID == command.id }
        XCTAssertTrue(rejected)
        XCTAssertEqual(fixture.liveSound.soundUpdates.last?.failure, "backgroundBlocked")
        XCTAssertEqual(fixture.liveSound.soundUpdates.last?.isValid, true)
        XCTAssertTrue(fixture.model.nurserySoundError?.contains("locked") == true)
        // Other playback failures keep the generic rejection.
        fixture.audio.soundError = NurseryAudioFailure(stage: .player, underlying: URLError(.cannotOpenFile))
        fixture.liveSound.onNurserySoundRequest?()
        let retryToken = try XCTUnwrap(fixture.liveSound.soundUpdates.last?.controlToken)
        let retry = NurserySoundCommand(id: UUID(), controlToken: retryToken, request: command.request)
        fixture.liveSound.onNurserySoundCommand?(retry)
        let failed = await eventually { fixture.liveSound.soundUpdates.last?.commandID == retry.id }
        XCTAssertTrue(failed)
        XCTAssertEqual(fixture.liveSound.soundUpdates.last?.failure, "playbackFailed")
        fixture.model.stop()
    }
    @MainActor func testCaptureTestCyclesModesAndRestores() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        // Each mode change stands for one 15-second segment, however slowly the test runs.
        XCTAssertEqual(fixture.model.captureTestTiming.segment, .seconds(15))
        let start = ContinuousClock.now
        fixture.model.captureTestClock = { start.advanced(by: .seconds(15 * fixture.audio.captureTestModes.count)) }
        fixture.model.captureTestTiming.segment = .milliseconds(1)
        fixture.model.startCaptureTest()
        XCTAssertTrue(fixture.model.captureTestRunning)
        let finished = await eventually { !fixture.model.captureTestRunning }
        XCTAssertTrue(finished)
        let modes = fixture.audio.captureTestModes
        XCTAssertEqual(modes, (0..<4).flatMap { _ in [.measurement, .voiceProcessing] } + [nil])
        XCTAssertEqual(fixture.model.captureTestStatus, "Finished. Export sound analysis to compare.")
        fixture.model.stop()
    }
    func testParentExplainsALockedNurseryRejection() {
        XCTAssertNil(AppModel.nurserySoundFailureMessage(nil))
        XCTAssertTrue(AppModel.nurserySoundFailureMessage("backgroundBlocked")?.contains("Open the app on the nursery iPhone") == true)
        XCTAssertEqual(AppModel.nurserySoundFailureMessage("playbackFailed"),
                       "The nursery could not apply that sound change. Try again on the nursery iPhone.")
        XCTAssertTrue(NurseryAudioFailure(stage: .session, underlying: NSError(domain: NSOSStatusErrorDomain, code: 560557684)).blockedInBackground)
        XCTAssertFalse(NurseryAudioFailure(stage: .session, underlying: NSError(domain: NSOSStatusErrorDomain, code: 560557673)).blockedInBackground)
    }
    @MainActor func testExpiredAndLocallySupersededCommandsCannotStartSound() async throws {
        let fixture = try Fixture()
        fixture.liveSound.onNurserySoundRequest?()
        let token = try XCTUnwrap(fixture.liveSound.soundUpdates.last?.controlToken)
        fixture.time.now = fixture.time.now.addingTimeInterval(6)
        let request = NurserySoundRequest(settings: .init(), action: .play)
        fixture.liveSound.onNurserySoundCommand?(.init(id: UUID(), controlToken: token, request: request))
        XCTAssertTrue(fixture.audio.soundRequests.isEmpty)
        XCTAssertEqual(fixture.liveSound.soundUpdates.last?.failure, "expired")
        fixture.liveSound.onNurserySoundRequest?()
        let newer = try XCTUnwrap(fixture.liveSound.soundUpdates.last?.controlToken)
        await fixture.model.changeNurserySound(.init(settings: .init(timerMinutes: 10), action: .stop))
        fixture.liveSound.onNurserySoundCommand?(.init(id: UUID(), controlToken: newer, request: request))
        XCTAssertEqual(fixture.audio.soundRequests.count, 1)
        XCTAssertFalse(fixture.model.nurserySound.playing)
    }
    @MainActor func testNurserySoundAvailabilityUsesCurrentTimeAfterAnUpdateBetweenClockTicks() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        fixture.liveSound.onConnectionChange?(true)
        fixture.model.now = fixture.time.now
        fixture.time.now = fixture.time.now.addingTimeInterval(0.5)
        fixture.liveSound.onNurserySoundUpdate?(.init(state: .init(), controlToken: UUID()))
        XCTAssertTrue(fixture.model.nurserySoundIsLive)
        XCTAssertTrue(fixture.model.canControlNurserySound)
        XCTAssertEqual(fixture.model.nurserySoundConnectionText, "Plays on the nursery iPhone · Confirmed")
        fixture.time.now = fixture.time.now.addingTimeInterval(3)
        XCTAssertFalse(fixture.model.nurserySoundIsLive)
        XCTAssertFalse(fixture.model.canControlNurserySound)
        fixture.liveSound.onNurserySoundUpdate?(.init(state: .init(), controlToken: UUID()))
        fixture.liveSound.onConnectionChange?(false)
        XCTAssertFalse(fixture.model.nurserySoundIsLive)
    }
    @MainActor func testParentWaitsForMatchingNurseryConfirmationAndDisablesStaleControls() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        fixture.liveSound.onConnectionChange?(true)
        let stopped = NurserySoundUpdate(state: .init(), controlToken: UUID())
        fixture.liveSound.onNurserySoundUpdate?(stopped)
        XCTAssertTrue(fixture.model.canControlNurserySound)
        await fixture.model.changeNurserySound(.init(settings: .init(timerMinutes: 30), action: .play))
        let command = try XCTUnwrap(fixture.liveSound.soundCommands.last)
        XCTAssertTrue(fixture.model.changingNurserySound)
        XCTAssertFalse(fixture.model.displayedNurserySound.playing, "Sending is not confirmation")
        var confirmed = NurserySoundUpdate(state: .init(settings: command.request.settings, playing: true, remainingSeconds: 1800), controlToken: UUID(), commandID: UUID())
        fixture.liveSound.onNurserySoundUpdate?(confirmed)
        XCTAssertTrue(fixture.model.changingNurserySound, "A different command cannot confirm this request")
        confirmed.commandID = command.id; fixture.liveSound.onNurserySoundUpdate?(confirmed)
        XCTAssertFalse(fixture.model.changingNurserySound)
        XCTAssertNil(fixture.model.nurserySoundError)
        XCTAssertTrue(fixture.model.displayedNurserySound.playing)
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        XCTAssertFalse(fixture.model.canControlNurserySound)
        await fixture.model.changeNurserySound(.init(settings: .init(), action: .stop))
        XCTAssertEqual(fixture.liveSound.soundCommands.count, 1)
    }
    @MainActor func testParentDisconnectDoesNotConfirmOrReplayAPlayCommand() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        fixture.liveSound.onConnectionChange?(true)
        fixture.liveSound.onNurserySoundUpdate?(.init(state: .init(), controlToken: UUID()))
        await fixture.model.changeNurserySound(.init(settings: .init(), action: .play))
        fixture.liveSound.onConnectionChange?(false)
        XCTAssertFalse(fixture.model.changingNurserySound)
        XCTAssertNotNil(fixture.model.nurserySoundError)
        fixture.liveSound.onConnectionChange?(true)
        XCTAssertEqual(fixture.liveSound.soundCommands.count, 1)
        XCTAssertFalse(fixture.model.canControlNurserySound)
    }
    @MainActor func testNurseryReportsPlaybackFailureWithoutStoppingMonitoring() async throws {
        let fixture = try Fixture(); await fixture.model.start()
        fixture.audio.soundFailure = true
        fixture.liveSound.onNurserySoundRequest?()
        let token = try XCTUnwrap(fixture.liveSound.soundUpdates.last?.controlToken)
        let command = NurserySoundCommand(id: UUID(), controlToken: token, request: .init(settings: .init(), action: .play))
        fixture.liveSound.onNurserySoundCommand?(command)
        let failed = await eventually { fixture.liveSound.soundUpdates.last?.failure == "playbackFailed" }
        XCTAssertTrue(failed)
        XCTAssertEqual(fixture.liveSound.soundUpdates.last?.commandID, command.id)
        XCTAssertTrue(fixture.model.monitoring)
        XCTAssertFalse(fixture.model.nurserySound.playing)
        fixture.model.stop()
    }
    @MainActor func testGeneratedAlertUploadsWithoutNetworkTickAfterDurableSave() async throws {
        let fixture = try Fixture()
        let gate = RequestGate()
        await fixture.backend.configure(sendGate: gate)
        await fixture.model.start()
        let start = fixture.time.now
        // automaticallyStart is false: no networking tick runs in this test.
        for index in 0...44 {
            fixture.time.now = start.addingTimeInterval(Double(index) / 4)
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
        }
        let started = await eventually { await fixture.backend.sent.count == 1 }
        XCTAssertTrue(started)
        let sent = await fixture.backend.sent
        let event = try XCTUnwrap(sent.first)
        XCTAssertEqual(event.cryStartedAt, start)
        XCTAssertEqual(event.createdAt.timeIntervalSince(start), 5)
        let saved = try MetadataStore(directory: fixture.directory).load()
        XCTAssertTrue(saved.pending.contains { $0.alert.eventId == event.eventId })
        XCTAssertTrue(fixture.model.log.export.contains("alert_outbox phase=persisted event_id=\(event.eventId.uuidString.lowercased())"))
        XCTAssertTrue(fixture.model.log.export.contains("alert_outbox phase=upload_started event_id=\(event.eventId.uuidString.lowercased())"))
        let tick = Task { await fixture.model.tick() }
        await gate.open(); await tick.value
        let finished = await eventually { fixture.model.snapshot.pending.isEmpty }
        XCTAssertTrue(finished)
        let requests = await fixture.backend.sent
        XCTAssertEqual(requests.map(\.eventId), [event.eventId])
        fixture.model.stop()
    }

    private func status(latest command: MonitoringCommand?) -> ParentStatus {
        var status = ParentStatus(paired: true, configuration: MonitoringConfiguration())
        status.monitoringCommand = command
        return status
    }
    private func appliedStop(at date: Date) -> MonitoringCommand {
        MonitoringCommand(id: UUID(), enabled: false, status: "applied", createdAt: date, expiresAt: date.addingTimeInterval(30))
    }
    @MainActor func testAlertWaitsForUnsentLocalStartSoAnOlderStopCannotSilenceIt() async throws {
        let fixture = try Fixture()
        await fixture.backend.setStatus(status(latest: appliedStop(at: fixture.time.now.addingTimeInterval(-60))))
        await fixture.backend.setMonitoringFailure(true)
        await fixture.model.start()
        let start = fixture.time.now
        for index in 0...44 {
            fixture.time.now = start.addingTimeInterval(Double(index) / 4)
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
        }
        let held = await eventually { fixture.model.log.export.contains("alert_held_for_monitoring_report") }
        XCTAssertTrue(held)
        var sent = await fixture.backend.sent
        XCTAssertTrue(sent.isEmpty, "The server would judge this upload against the earlier Stop and retire it")
        XCTAssertEqual(fixture.model.snapshot.pending.count, 1)
        await fixture.backend.setMonitoringFailure(false)
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        await fixture.model.tick()
        let delivered = await eventually { fixture.model.snapshot.pending.isEmpty }
        XCTAssertTrue(delivered)
        sent = await fixture.backend.sent
        XCTAssertEqual(sent.count, 1)
        let requests = await fixture.backend.monitoringRequests
        XCTAssertEqual(requests.last?.0, true)
        XCTAssertTrue(fixture.model.log.export.contains("alert_outbox phase=receipt event_id=\(sent[0].eventId.uuidString.lowercased())"))
        XCTAssertTrue(fixture.model.log.export.contains("status=sent"))
        fixture.model.stop()
    }

    @MainActor func testFailedDurableSaveStillUploadsTheCryAndReportsTheStop() async throws {
        let fixture = try Fixture()
        let gate = RequestGate()
        await fixture.backend.configure(heartbeatGate: gate)
        await fixture.model.start()
        let start = fixture.time.now
        // Confirmation is included: the alert is due at 5 seconds, not 9.75.
        for index in 0..<20 {
            fixture.time.now = start.addingTimeInterval(Double(index) / 4)
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
        }
        let observed = await eventually { fixture.model.snapshot.lastObservedAt == fixture.time.now }
        XCTAssertTrue(observed)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        let before = await fixture.backend.sent
        XCTAssertTrue(before.isEmpty)
        // A file in place of the parent directory cannot be replaced by an
        // atomic metadata write (an empty target directory can be replaced).
        try FileManager.default.removeItem(at: fixture.directory)
        try Data("blocked directory".utf8).write(to: fixture.directory)
        fixture.time.now = start.addingTimeInterval(5)
        fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
        let failed = await eventually { fixture.model.log.export.contains("metadata_write_failed") }
        XCTAssertTrue(failed)
        XCTAssertFalse(fixture.model.monitoring)
        // The cry queued by the failing save is delivered from memory, and the
        // Parent is told monitoring stopped, instead of both being held forever.
        await fixture.model.tick()
        let uploaded = await eventually {
            let sent = await fixture.backend.sent
            return sent.contains { $0.type == "sustained_cry" } && sent.contains { $0.isMonitoringFailure }
        }
        XCTAssertTrue(uploaded)
        await gate.open()
        fixture.model.stop()
    }

    @MainActor func testParentPushTokenUploadsAtRegistrationInTheBackgroundAndPersists() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        fixture.model.setAppActive(false)
        // A background launch: iOS returns the token while the app is not active.
        fixture.notifications.onToken?("ab12")
        let uploaded = await eventually { await fixture.backend.pushTokens == ["ab12"] }
        XCTAssertTrue(uploaded)
        XCTAssertEqual(fixture.defaults.string(forKey: "parentPushToken"), "ab12")
        XCTAssertEqual(fixture.defaults.string(forKey: "parentPushTokenUploaded|https://monitor.test"), "ab12")
        // Already accepted: a refresh does not upload it again.
        await fixture.backend.setStatus(ParentStatus(paired: true, phonePushRegistered: true, configuration: MonitoringConfiguration()))
        await fixture.model.refreshParent()
        let tokens = await fixture.backend.pushTokens
        XCTAssertEqual(tokens, ["ab12"])
    }

    @MainActor func testFailedParentPushTokenUploadIsRetriedOnTheNextRefresh() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        await fixture.backend.setPushTokenFailure(true)
        fixture.notifications.onToken?("cd34")
        let attempted = await eventually { fixture.model.log.lines.contains { $0.contains("push_token_upload_failed") } }
        XCTAssertTrue(attempted)
        XCTAssertNil(fixture.defaults.string(forKey: "parentPushTokenUploaded|https://monitor.test"))
        await fixture.backend.setPushTokenFailure(false)
        await fixture.backend.setStatus(ParentStatus(paired: true, phonePushRegistered: true, configuration: MonitoringConfiguration()))
        await fixture.model.refreshParent()
        let tokens = await fixture.backend.pushTokens
        XCTAssertEqual(tokens, ["cd34"])
        XCTAssertEqual(fixture.defaults.string(forKey: "parentPushTokenUploaded|https://monitor.test"), "cd34")
    }

    @MainActor func testServerWithoutThePhoneTokenWarnsAndReregisters() async throws {
        let fixture = try Fixture(configureDefaults: { defaults, _ in
            defaults.set("ef56", forKey: "parentPushToken")
            defaults.set("ef56", forKey: "parentPushTokenUploaded|https://monitor.test")
        })
        fixture.model.role = .parent; fixture.model.paired = true
        fixture.notifications.tokenOnRegister = "ef56"
        // The Worker deleted the token after Apple rejected it.
        await fixture.backend.setStatus(ParentStatus(paired: true, watchPushRegistered: true, phonePushRegistered: false, configuration: MonitoringConfiguration()))
        await fixture.model.refreshParent()
        XCTAssertEqual(AppModel.parentPhoneRegistrationTitle, "Parent iPhone not registered for alerts")
        XCTAssertEqual(fixture.model.parentPhoneRegistrationWarning?.contains("only your Apple Watch"), true)
        let reuploaded = await eventually { await fixture.backend.pushTokens == ["ef56"] }
        XCTAssertTrue(reuploaded)
        XCTAssertGreaterThanOrEqual(fixture.notifications.registrations, 1)
        await fixture.backend.setStatus(ParentStatus(paired: true, watchPushRegistered: true, phonePushRegistered: true, configuration: MonitoringConfiguration()))
        await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.parentPhoneRegistrationWarning)
    }

    @MainActor func testPhoneRegistrationWarningUsesThisCaregiversOwnEntry() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let me = UUID(), owner = UUID()
        let duty = CaregiverDuty(myId: me, primaryId: owner, revision: 1, escalationSeconds: 60, caregivers: [
            .init(id: owner, name: "Owner", secondaryEnabled: true, phoneRegistered: false, watchRegistered: false),
            .init(id: me, name: "Partner", secondaryEnabled: true, phoneRegistered: true, watchRegistered: false)])
        // The pair-level flag describes the owner's phone, not this partner's.
        fixture.model.parentStatus = ParentStatus(paired: true, caregiverDuty: duty, phonePushRegistered: false, configuration: MonitoringConfiguration())
        XCTAssertNil(fixture.model.parentPhoneRegistrationWarning)
        // Without a duty list, the pairing ID says whose phone the flag describes.
        // The fixture keeps the credential it loaded at launch.
        let mine = fixture.listener.deviceId.uuidString.lowercased()
        fixture.model.parentStatus = ParentStatus(paired: true, pairingID: "\(owner.uuidString.lowercased())|l|1", phonePushRegistered: false, configuration: MonitoringConfiguration())
        XCTAssertNil(fixture.model.parentPhoneRegistrationWarning)
        fixture.model.parentStatus = ParentStatus(paired: true, pairingID: "\(mine)|l|1", phonePushRegistered: false, configuration: MonitoringConfiguration())
        XCTAssertNotNil(fixture.model.parentPhoneRegistrationWarning)
    }

    @MainActor func testListenerWarnsWhenTheParentPhoneIsNotRegistered() async throws {
        let fixture = try Fixture()
        await fixture.backend.setStatus(ParentStatus(paired: true, watchPushRegistered: false, phonePushRegistered: false, configuration: MonitoringConfiguration()))
        await fixture.model.tick()
        let loaded = await eventually { fixture.model.listenerPairStatus != nil }
        XCTAssertTrue(loaded)
        fixture.model.now = fixture.time.now
        XCTAssertEqual(fixture.model.parentPhoneRegistrationWarning?.contains("cannot reach the parent"), true)
        XCTAssertEqual(fixture.model.nightstandDevices.first { $0.id == "parent" }?.status, "Alerts not registered")
    }

    @MainActor func testCleanupUsesSuccessfulCompleteStatusAndFailureLeavesNotificationsAlone() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let relevance = NotificationRelevance(cryEpisodeIDs: [UUID()], testEventIDs: [UUID()])
        await fixture.backend.setStatus(ParentStatus(paired: true, configuration: MonitoringConfiguration(), notificationRelevance: relevance))
        let began = fixture.time.now
        await fixture.model.refreshParent()
        XCTAssertEqual(fixture.notifications.cleanupCalls.count, 1)
        XCTAssertEqual(fixture.notifications.cleanupCalls.first?.0, relevance)
        XCTAssertEqual(fixture.notifications.cleanupCalls.first?.1, began)
        await fixture.backend.setStatusFailure(true)
        await fixture.model.refreshParent()
        XCTAssertEqual(fixture.notifications.cleanupCalls.count, 1)
    }

    @MainActor func testTestAlertsNeverTakeOverMonitorButStillReachWatch() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let now = fixture.time.now; fixture.model.now = now
        func test(_ age: TimeInterval) -> RemoteAlert {
            RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now.addingTimeInterval(-age), durationSeconds: 5,
                        createdAt: now.addingTimeInterval(-age), status: "sent", acknowledgedAt: nil, isTest: true)
        }
        let stale = test(1860)
        let recent = [test(2), test(4)]
        let status = ParentStatus(paired: true, alerts: recent + [stale], configuration: MonitoringConfiguration())
        await fixture.backend.setStatus(status)
        await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.activeAlert, "Fresh and restored tests must not replace nursery status")
        let handler = try XCTUnwrap(fixture.model.watch.onCommand)
        let watch = await handler(WatchCommand(kind: .refresh))
        XCTAssertEqual(watch.alert?.eventId, recent[0].eventId)
        XCTAssertEqual(watch.alert?.isTest, true)
        let acknowledged = await fixture.backend.acknowledgements
        XCTAssertTrue(acknowledged.isEmpty, "Opening Monitor must not report an unobserved receipt")
        XCTAssertTrue(fixture.notifications.dismissals.isEmpty)

        var oldStatus = status; oldStatus.alerts = [stale]
        await fixture.backend.setStatus(oldStatus)
        let oldWatch = await handler(WatchCommand(kind: .refresh))
        XCTAssertNil(oldWatch.alert, "Old tests must not resurface on Watch either")
        XCTAssertNil(fixture.model.activeAlert)
    }

    @MainActor func testSnoozeClearsRealNotificationsAndTestAcknowledgementOnlyClearsItsTest() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let now = fixture.time.now
        let real = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5, createdAt: now, status: "sent", acknowledgedAt: nil, isTest: false)
        let test = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5, createdAt: now, status: "sent", acknowledgedAt: nil, isTest: true)
        fixture.model.parentStatus = ParentStatus(paired: true, alerts: [test,real], configuration: MonitoringConfiguration())
        let relevance = NotificationRelevance(testEventIDs: [test.eventId])
        await fixture.backend.setStatus(ParentStatus(paired: true, alerts: [test], configuration: MonitoringConfiguration(),
                                                     notificationRelevance: relevance))
        XCTAssertEqual(fixture.model.activeAlert?.id, real.eventId)
        _ = await fixture.model.acknowledge(real.eventId)
        XCTAssertEqual(fixture.notifications.cleanupCalls.map { $0.0 }, [relevance])
        XCTAssertEqual(fixture.notifications.cleanupCalls.first?.1, now)
        _ = await fixture.model.acknowledge(test.eventId)
        XCTAssertEqual(fixture.notifications.dismissals, [test.eventId])
        var resolved = real; resolved.resolvedAt = now
        fixture.model.parentStatus?.alerts = [resolved,test]
        XCTAssertNil(fixture.model.activeAlert)
    }

    @MainActor func testDuplicateSnoozePreservesActiveNotificationWhenAlreadyAcknowledged() async throws {
        try await checkDuplicateSnoozePreservesActiveNotification(staleStatus: false)
    }

    @MainActor func testDuplicateSnoozePreservesActiveNotificationWithStaleStatus() async throws {
        try await checkDuplicateSnoozePreservesActiveNotification(staleStatus: true)
    }

    @MainActor private func checkDuplicateSnoozePreservesActiveNotification(staleStatus: Bool) async throws {
        let fixture = try Fixture(), now = fixture.time.now
        fixture.model.role = .parent; fixture.model.paired = true
        let earlier = now.addingTimeInterval(-180)
        let old = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: earlier, durationSeconds: 5,
                              createdAt: earlier, status: "sent", acknowledgedAt: now.addingTimeInterval(-120), isTest: false)
        let active = RemoteAlert(eventId: UUID(), episodeId: staleStatus ? old.episodeId : UUID(), cryStartedAt: now, durationSeconds: 5,
                                 createdAt: now, status: "sent", acknowledgedAt: nil, isTest: false)
        let relevance = NotificationRelevance(cryEpisodeIDs: [active.episodeId])
        let status = ParentStatus(paired: true, alertsMutedUntil: now.addingTimeInterval(-60), alerts: [active, old],
                                  configuration: MonitoringConfiguration(), notificationRelevance: relevance)
        await fixture.backend.setStatus(status)
        fixture.model.parentStatus = status
        if staleStatus {
            fixture.model.parentStatus?.alerts = [
                RemoteAlert(eventId: old.eventId, episodeId: old.episodeId, cryStartedAt: earlier, durationSeconds: 5,
                            createdAt: earlier, status: "sent", acknowledgedAt: nil, isTest: false)
            ]
        }

        let succeeded = await fixture.model.acknowledge(old.eventId)

        XCTAssertTrue(succeeded)
        XCTAssertEqual(fixture.model.activeAlert?.eventId, active.eventId)
        XCTAssertEqual(fixture.model.parentStatus?.alertsMutedUntil, status.alertsMutedUntil)
        XCTAssertFalse(fixture.notifications.dismissals.contains(nil), "Duplicate Snooze must not dismiss all real notifications")
        XCTAssertEqual(fixture.notifications.cleanupCalls.map { $0.0 }, [relevance])
    }

    @MainActor func testRealSnoozeDoesNotCleanUpWithoutNotificationRelevance() async throws {
        let fixture = try Fixture(), now = fixture.time.now
        fixture.model.role = .parent; fixture.model.paired = true
        let real = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5, createdAt: now,
                               status: "sent", acknowledgedAt: nil, isTest: false)
        let status = ParentStatus(paired: true, alerts: [real], configuration: MonitoringConfiguration())
        fixture.model.parentStatus = status
        await fixture.backend.setStatus(status)

        let succeeded = await fixture.model.acknowledge(real.eventId)

        XCTAssertTrue(succeeded)
        XCTAssertTrue(fixture.notifications.dismissals.isEmpty)
        XCTAssertTrue(fixture.notifications.cleanupCalls.isEmpty)
    }

    @MainActor func testRealSnoozeDoesNotCleanUpAfterFailedAcknowledgementOrRefresh() async throws {
        for acknowledgementFails in [true, false] {
            let fixture = try Fixture(), now = fixture.time.now
            fixture.model.role = .parent; fixture.model.paired = true
            let real = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5, createdAt: now,
                                   status: "sent", acknowledgedAt: nil, isTest: false)
            fixture.model.parentStatus = ParentStatus(paired: true, alerts: [real], configuration: MonitoringConfiguration())
            await fixture.backend.setSnoozeFailure(acknowledgementFails)
            await fixture.backend.setStatusFailure(!acknowledgementFails)

            let succeeded = await fixture.model.acknowledge(real.eventId)

            XCTAssertFalse(succeeded)
            XCTAssertTrue(fixture.notifications.dismissals.isEmpty)
            XCTAssertTrue(fixture.notifications.cleanupCalls.isEmpty)
        }
    }

    @MainActor func testResumeAlertsRefreshesConfirmedDeadlineAndKeepsMonitoringActive() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let until = fixture.time.now.addingTimeInterval(60)
        let status = ParentStatus(paired: true, alertsMutedUntil: until, lastHeartbeat: fixture.time.now, monitoring: true,
                                  configuration: MonitoringConfiguration())
        await fixture.backend.setStatus(status); fixture.model.parentStatus = status
        await fixture.model.resumeAlerts()
        let deadlines = await fixture.backend.resumedDeadlines
        XCTAssertEqual(deadlines, [until])
        XCTAssertTrue(fixture.model.parentOnline)
        XCTAssertLessThan(try XCTUnwrap(fixture.model.parentStatus?.alertsMutedUntil), fixture.time.now)
        XCTAssertFalse(fixture.model.resumingAlerts)
    }

    @MainActor func testLongerSnoozeCarriesTheObservedDeadlineAndShowsTheConfirmedOne() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let until = fixture.time.now.addingTimeInterval(240)
        let status = ParentStatus(paired: true, alertsMutedUntil: until, lastHeartbeat: fixture.time.now, monitoring: true,
                                  configuration: MonitoringConfiguration())
        await fixture.backend.setStatus(status); fixture.model.parentStatus = status
        let extended = await fixture.model.extendSnooze(by: 1200)
        XCTAssertTrue(extended)
        let sent = await fixture.backend.extensions
        XCTAssertEqual(sent.map(\.until), [until]); XCTAssertEqual(sent.map(\.duration), [1200])
        XCTAssertEqual(fixture.model.parentStatus?.alertsMutedUntil, until.addingTimeInterval(1200))
        XCTAssertNil(fixture.model.extendingSnooze)
        XCTAssertTrue(fixture.model.parentOnline)
        // The saved Snooze setting is unchanged.
        XCTAssertEqual(fixture.model.configuration.snoozeDuration, MonitoringConfiguration.defaultSnoozeDuration)
    }

    @MainActor func testFailedLongerSnoozeKeepsTheShorterOne() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let until = fixture.time.now.addingTimeInterval(240)
        let status = ParentStatus(paired: true, alertsMutedUntil: until, configuration: MonitoringConfiguration())
        await fixture.backend.setStatus(status); fixture.model.parentStatus = status
        await fixture.backend.setExtensionFailure(true)
        let extended = await fixture.model.extendSnooze(by: 1800)
        XCTAssertFalse(extended)
        XCTAssertEqual(fixture.model.parentStatus?.alertsMutedUntil, until)
        XCTAssertTrue(fixture.model.error?.contains("Could not confirm the longer snooze") == true)
        XCTAssertNil(fixture.model.extendingSnooze)
    }

    @MainActor func testLongerSnoozeWhoseReplyWasLostIsConfirmedFromStatus() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let until = fixture.time.now.addingTimeInterval(240), applied = fixture.time.now.addingTimeInterval(1795)
        fixture.model.parentStatus = ParentStatus(paired: true, alertsMutedUntil: until, configuration: MonitoringConfiguration())
        await fixture.backend.setStatus(ParentStatus(paired: true, alertsMutedUntil: applied, serverTime: fixture.time.now, configuration: MonitoringConfiguration()))
        await fixture.backend.setExtensionFailure(true)
        let extended = await fixture.model.extendSnooze(by: 1800)
        XCTAssertTrue(extended)
        XCTAssertEqual(fixture.model.parentStatus?.alertsMutedUntil, applied)
        XCTAssertNil(fixture.model.error)
        // Another snooze that changed meanwhile is shown, but is not this request.
        fixture.model.parentStatus?.alertsMutedUntil = until
        let other = await fixture.model.extendSnooze(by: 600)
        XCTAssertFalse(other)
        XCTAssertEqual(fixture.model.parentStatus?.alertsMutedUntil, applied)
        XCTAssertTrue(fixture.model.error?.contains("Could not confirm the longer snooze") == true)
    }

    @MainActor func testLongerSnoozeNeedsARunningSnoozeAndAnOfferedLength() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        for (remaining, duration) in [(-1.0, 600.0), (240, 300), (240, 3600)] {
            fixture.model.parentStatus = ParentStatus(paired: true, alertsMutedUntil: fixture.time.now.addingTimeInterval(remaining), configuration: MonitoringConfiguration())
            let extended = await fixture.model.extendSnooze(by: duration)
            XCTAssertFalse(extended)
        }
        let sent = await fixture.backend.extensions
        XCTAssertTrue(sent.isEmpty)
    }

    @MainActor func testFailedResumeDoesNotPretendSnoozeEnded() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let until = fixture.time.now.addingTimeInterval(60)
        fixture.model.parentStatus = ParentStatus(paired: true, alertsMutedUntil: until, configuration: MonitoringConfiguration())
        await fixture.backend.setResumeFailure(true)
        await fixture.model.resumeAlerts()
        XCTAssertEqual(fixture.model.parentStatus?.alertsMutedUntil, until)
        XCTAssertTrue(fixture.model.error?.contains("Could not confirm") == true)
        XCTAssertFalse(fixture.model.resumingAlerts)
    }

    @MainActor func testStopAlertsWorksWithMonitoringOffAndIncludesSnoozedEpisodes() async throws {
        let fixture = try Fixture(), now = Date()
        let real = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5,
                               createdAt: now, status: "sent", acknowledgedAt: now, isTest: false)
        let test = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5,
                               createdAt: now, status: "sent", acknowledgedAt: nil, isTest: true)
        await fixture.backend.setStatus(ParentStatus(paired: true, monitoring: false, alerts: [real, test], configuration: MonitoringConfiguration()))
        await fixture.model.tick()
        let loaded = await eventually { fixture.model.listenerPairStatus != nil }
        XCTAssertTrue(loaded)
        XCTAssertEqual(fixture.model.stoppableAlertIDs, [real.eventId])
        let stops = fixture.audio.stops
        let result = await fixture.model.stopAlerts()
        XCTAssertTrue(result)
        XCTAssertTrue(fixture.model.stoppableAlertIDs.isEmpty)
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertEqual(fixture.audio.stops, stops)
        let requests = await fixture.backend.stoppedAlertIDs
        XCTAssertEqual(requests, [[real.eventId]])
        let controls = await fixture.backend.monitoringRequests
        XCTAssertTrue(controls.isEmpty)
    }

    @MainActor func testWatchRefreshPreservesPushDeliveredDuringSlowEmptyParentPoll() async throws {
        let fixture = try Fixture(), gate = RequestGate()
        fixture.model.role = .parent
        let handler = try XCTUnwrap(fixture.model.watch.onCommand)
        let startedAt = fixture.time.now
        await fixture.backend.holdNextStatus(gate)
        let poll = Task { await handler(WatchCommand(kind: .refresh)) }
        let started = await eventually { await fixture.backend.statusCalls == 1 }
        XCTAssertTrue(started)

        let deliveredAt = startedAt.addingTimeInterval(2)
        let alert = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: deliveredAt,
                                  createdAt: deliveredAt, duration: 5, isTest: false)
        let watch = WatchAlertState(defaults: fixture.defaults, currentTime: { fixture.time.now })
        fixture.time.now = deliveredAt
        watch.receive(alert, deliveredAt: deliveredAt)
        fixture.time.now = deliveredAt.addingTimeInterval(3)
        await gate.open()
        let snapshot = await poll.value
        XCTAssertTrue(snapshot.statusAvailable)
        XCTAssertNil(snapshot.alert)
        XCTAssertEqual(snapshot.notificationsCheckedAt, startedAt)
        XCTAssertEqual(snapshot.updatedAt, fixture.time.now)
        watch.acceptAlert(from: snapshot)
        XCTAssertEqual(watch.alert?.eventId, alert.eventId, "An empty poll begun before the Watch push must not clear it")
    }

    @MainActor func testOldParentPollCannotRestoreAlertsAfterStop() async throws {
        let fixture = try Fixture(), now = Date(), gate = RequestGate()
        fixture.model.role = .parent; fixture.model.paired = true
        let alert = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5,
                                createdAt: now, status: "sent", acknowledgedAt: nil, isTest: false)
        let status = ParentStatus(paired: true, monitoring: false, alerts: [alert], configuration: MonitoringConfiguration())
        fixture.model.parentStatus = status
        await fixture.backend.setStatus(status)
        await fixture.backend.holdNextStatus(gate)
        let poll = Task { await fixture.model.refreshParent() }
        let started = await eventually { await fixture.backend.statusCalls == 1 }
        XCTAssertTrue(started)
        let stop = Task { await fixture.model.stopAlerts() }
        let ended = await eventually { fixture.model.stoppableAlertIDs.isEmpty && !fixture.model.stoppingAlerts }
        await gate.open()
        let result = await stop.value
        await poll.value
        XCTAssertTrue(ended, "Stop must not wait for the older status request")
        XCTAssertTrue(result)
        XCTAssertTrue(fixture.model.stoppableAlertIDs.isEmpty)
        XCTAssertNil(fixture.model.activeAlert)
    }

    @MainActor func testFailedStopAlertsPreservesTheOutstandingAlert() async throws {
        let fixture = try Fixture(), now = Date()
        fixture.model.role = .parent; fixture.model.paired = true
        let alert = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5,
                                createdAt: now, status: "sent", acknowledgedAt: nil, isTest: false)
        fixture.model.parentStatus = ParentStatus(paired: true, monitoring: false, alerts: [alert], configuration: MonitoringConfiguration())
        await fixture.backend.setSnoozeFailure(true)
        let result = await fixture.model.stopAlerts()
        XCTAssertFalse(result)
        XCTAssertEqual(fixture.model.activeAlert?.eventId, alert.eventId)
        XCTAssertTrue(fixture.model.error?.contains("Could not confirm alerts stopped") == true)
        XCTAssertFalse(fixture.model.stoppingAlerts)
    }

    @MainActor func testNurserySnoozeAndResumeUseSharedStateWithoutStoppingTheMicrophone() async throws {
        let fixture = try Fixture()
        let now = fixture.time.now
        let alert = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5,
                                createdAt: now, status: "sent", acknowledgedAt: nil, isTest: false)
        await fixture.backend.setStatus(ParentStatus(paired: true, lastHeartbeat: now, monitoring: true, alerts: [alert],
                                                   configuration: MonitoringConfiguration()))
        await fixture.model.start()
        XCTAssertEqual(fixture.model.activeAlert?.eventId, alert.eventId)
        let stops = fixture.audio.stops
        await fixture.backend.setSnoozeResult(until: now.addingTimeInterval(60))
        let snoozed = await fixture.model.acknowledge(alert.eventId)
        XCTAssertTrue(snoozed)
        XCTAssertNil(fixture.model.activeAlert)
        XCTAssertEqual(fixture.model.listenerPairStatus?.alertsMutedUntil, now.addingTimeInterval(60))
        XCTAssertTrue(fixture.model.monitoring); XCTAssertTrue(fixture.model.microphoneActive)
        XCTAssertEqual(fixture.audio.stops, stops)
        let resumed = await fixture.model.resumeAlerts()
        XCTAssertTrue(resumed)
        XCTAssertLessThan(try XCTUnwrap(fixture.model.listenerPairStatus?.alertsMutedUntil), now)
        XCTAssertTrue(fixture.model.monitoring); XCTAssertTrue(fixture.model.microphoneActive)
        XCTAssertEqual(fixture.audio.stops, stops)
        fixture.model.stop()
    }

    @MainActor func testSlowNurseryPollCannotDelayOrUndoConfirmedSnooze() async throws {
        let fixture = try Fixture(), now = Date(), gate = RequestGate()
        let alert = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5,
                                createdAt: now, status: "sent", acknowledgedAt: nil, isTest: false)
        await fixture.backend.setStatus(ParentStatus(paired: true, alerts: [alert], configuration: MonitoringConfiguration()))
        await fixture.model.start()
        await fixture.backend.holdNextStatus(gate)
        await fixture.model.tick()
        let polling = await eventually { await fixture.backend.statusCalls >= 2 }
        XCTAssertTrue(polling)
        let until = fixture.time.now.addingTimeInterval(60)
        await fixture.backend.setSnoozeResult(until: until)
        let action = Task { await fixture.model.acknowledge(alert.eventId) }
        let confirmed = await eventually { fixture.model.listenerPairStatus?.alertsMutedUntil == until && !fixture.model.acknowledgingAlert }
        await gate.open()
        let succeeded = await action.value
        XCTAssertTrue(confirmed, "Snooze must not wait for a slow poll begun before the tap")
        XCTAssertTrue(succeeded)
        // Give the stale response a chance to finish and attempt its assignment.
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(fixture.model.listenerPairStatus?.alertsMutedUntil, until)
        XCTAssertNil(fixture.model.activeAlert)
        XCTAssertTrue(fixture.model.monitoring)
        fixture.model.stop()
    }

    @MainActor func testFailedNurserySnoozeOrResumeDoesNotShowAConfirmedChange() async throws {
        let fixture = try Fixture(), now = Date()
        let alert = RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now, durationSeconds: 5,
                                createdAt: now, status: "sent", acknowledgedAt: nil, isTest: false)
        await fixture.backend.setStatus(ParentStatus(paired: true, alerts: [alert], configuration: MonitoringConfiguration()))
        await fixture.model.start()
        await fixture.backend.setSnoozeFailure(true)
        let result = await fixture.model.acknowledge(alert.eventId)
        XCTAssertFalse(result)
        XCTAssertEqual(fixture.model.activeAlert?.eventId, alert.eventId)
        XCTAssertNil(fixture.model.listenerPairStatus?.alertsMutedUntil)
        XCTAssertTrue(fixture.model.monitoring)
        let until = fixture.time.now.addingTimeInterval(60)
        await fixture.backend.setStatus(ParentStatus(paired: true, alertsMutedUntil: until, configuration: MonitoringConfiguration()))
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        await fixture.model.tick()
        let received = await eventually { fixture.model.listenerPairStatus?.alertsMutedUntil == until }
        XCTAssertTrue(received)
        await fixture.backend.setResumeFailure(true)
        let resumed = await fixture.model.resumeAlerts()
        XCTAssertFalse(resumed)
        XCTAssertEqual(fixture.model.listenerPairStatus?.alertsMutedUntil, until)
        XCTAssertTrue(fixture.model.monitoring)
        fixture.model.stop()
    }

    @MainActor func testAlertHoldEndsOnceTheServerShowsNoStopApplies() async throws {
        let fixture = try Fixture(pending: true)
        let stop = appliedStop(at: fixture.time.now.addingTimeInterval(-60))
        await fixture.backend.setStatus(status(latest: stop))
        await fixture.backend.setMonitoringFailure(true)
        await fixture.model.start()
        // The Start report keeps failing, and the server still applies the Stop.
        for _ in 0..<3 {
            fixture.time.now = fixture.time.now.addingTimeInterval(4)
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -80))
            await fixture.model.tick()
            try await Task.sleep(for: .milliseconds(50))
        }
        var sent = await fixture.backend.sent
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(fixture.model.log.export.contains("alert_held_for_monitoring_report"))
        // The server recorded a Start (from monitoring heartbeats): send at once,
        // although the Listener's own Start report has still not landed.
        await fixture.backend.setStatus(status(latest: MonitoringCommand(id: UUID(), enabled: true, status: "applied",
            createdAt: fixture.time.now, expiresAt: fixture.time.now)))
        let delivered = await eventually {
            fixture.time.now = fixture.time.now.addingTimeInterval(4)
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -80))
            await fixture.model.tick()
            return fixture.model.snapshot.pending.isEmpty
        }
        XCTAssertTrue(delivered)
        sent = await fixture.backend.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(fixture.model.log.export.contains("alert_hold_released_server_started"))
        let requests = await fixture.backend.monitoringRequests
        XCTAssertTrue(requests.allSatisfy(\.0), "Only the unsent Start is retried")
        fixture.model.stop()
    }
    @MainActor func testAlertHoldEndsAfterAHeartbeatTheServerCountsAsStart() async throws {
        ServerFeatures.shared.observe("detection-pause,audio-interruption,heartbeat-start")
        defer { ServerFeatures.shared.observe(nil) }
        let fixture = try Fixture(pending: true)
        // The server's status read keeps failing, so only heartbeats show the Start.
        await fixture.backend.setStatusFailure(true)
        await fixture.backend.setMonitoringFailure(true)
        await fixture.model.start()
        let started = fixture.time.now
        func advance(to seconds: Double) async {
            while fixture.time.now < started.addingTimeInterval(seconds) {
                fixture.time.now = fixture.time.now.addingTimeInterval(1)
                fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -80))
                await fixture.model.tick()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        // Before the Stop could have expired, a monitoring heartbeat proves nothing.
        await advance(to: 32)
        var sent = await fixture.backend.sent
        XCTAssertTrue(sent.isEmpty)
        let beats = await fixture.backend.beats
        XCTAssertTrue(beats.contains { $0.monitoring })
        let delivered = await eventually {
            await advance(to: fixture.time.now.timeIntervalSince(started) + 1)
            return fixture.model.snapshot.pending.isEmpty
        }
        XCTAssertTrue(delivered)
        let accepted = await fixture.backend.beats.filter { $0.monitoring && $0.timestamp >= started.addingTimeInterval(35) }
        XCTAssertFalse(accepted.isEmpty)
        sent = await fixture.backend.sent
        XCTAssertEqual(sent.count, 1)
        fixture.model.stop()
    }
    @MainActor func testWithoutHeartbeatStartSupportTheHoldWaitsForTheStartReport() async throws {
        ServerFeatures.shared.observe("detection-pause")
        defer { ServerFeatures.shared.observe(nil) }
        let fixture = try Fixture(pending: true)
        await fixture.backend.setStatusFailure(true)
        await fixture.backend.setMonitoringFailure(true)
        await fixture.model.start()
        for _ in 0..<60 {
            fixture.time.now = fixture.time.now.addingTimeInterval(1)
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -80))
            await fixture.model.tick()
            try await Task.sleep(for: .milliseconds(5))
        }
        let sent = await fixture.backend.sent
        XCTAssertTrue(sent.isEmpty, "An older server would acknowledge and retire this alert against the Stop")
        fixture.model.stop()
    }
    @MainActor func testInterruptedListenerReportsCoveredRecoveryInItsHeartbeat() async throws {
        let fixture = try Fixture()
        await fixture.model.start(); await fixture.model.tick()
        fixture.audio.onStatus?(.recovering("Audio interrupted. Waiting for microphone…"))
        let reported = await eventually {
            await fixture.backend.beats.last.map {
                $0.detectionPaused == CryAlert.audioInterruptedReason && !$0.monitoring && $0.microphoneActive == false
            } ?? false
        }
        XCTAssertTrue(reported, "A recovering Listener stays covered by connection-loss alerts")
        // Recovery keeps checking in while the app runs.
        let before = await fixture.backend.beats.count
        fixture.time.now = fixture.time.now.addingTimeInterval(16)
        await fixture.model.tick()
        let continued = await eventually { await fixture.backend.beats.count > before }
        XCTAssertTrue(continued)
        // Capture resumes: an ordinary monitoring heartbeat again.
        fixture.audio.onStatus?(.active)
        let resumed = await eventually { await fixture.backend.beats.last.map { $0.monitoring && $0.detectionPaused == nil } ?? false }
        XCTAssertTrue(resumed)
        // A person's Standby is not covered, even while its audio recovers.
        fixture.model.pauseMonitoring()
        fixture.audio.onStatus?(.recovering("Audio interrupted. Waiting for microphone…"))
        let standby = await eventually { await fixture.backend.beats.last.map { !$0.monitoring && $0.detectionPaused == nil } ?? false }
        XCTAssertTrue(standby)
        fixture.model.stop()
        let stopped = await eventually { await fixture.backend.beats.last.map { !$0.monitoring && $0.detectionPaused == nil && $0.microphoneActive == false } ?? false }
        XCTAssertTrue(stopped, "A person's Stop is reported as stopped")
    }
    @MainActor func testFailedCaptureStaysCoveredUntilItsStopAlertUploads() async throws {
        let fixture = try Fixture()
        await fixture.backend.configure(sendFail: true)
        await fixture.model.start(); await fixture.model.tick()
        fixture.audio.onStatus?(.recovering("Recovering microphone…"))
        fixture.audio.onStatus?(.failed("Microphone unavailable. Open the app to restart monitoring."))
        XCTAssertTrue(fixture.model.snapshot.pending.contains { $0.alert.isMonitoringFailure })
        let covered = await eventually {
            await fixture.backend.beats.last.map { $0.detectionPaused == CryAlert.audioInterruptedReason && !$0.monitoring } ?? false
        }
        XCTAssertTrue(covered, "Until the Parent has the stop alert, the server must not treat this as a Stop")
        await fixture.backend.configure(sendFail: false)
        let uploaded = await eventually {
            fixture.time.now = fixture.time.now.addingTimeInterval(30)
            await fixture.model.tick()
            return !fixture.model.snapshot.pending.contains { $0.alert.isMonitoringFailure }
        }
        XCTAssertTrue(uploaded)
        XCTAssertFalse(fixture.model.log.export.contains("alert_held_for_monitoring_report"))
    }
    func testOlderServersNeverReceiveTheInterruptionReason() {
        let beat = Heartbeat(listenerId: UUID(), timestamp: Date(), monitoring: false, batteryLevel: nil, powerConnected: true, state: .quiet,
                             currentEpisode: nil, episodes: [], microphoneActive: false, detectionPaused: CryAlert.audioInterruptedReason)
        let features = ServerFeatures()
        XCTAssertNil(beat.compatible(with: features).detectionPaused)
        features.observe("detection-pause")
        XCTAssertNil(beat.compatible(with: features).detectionPaused, "A pause-aware server without the reason would reject the heartbeat")
        features.observe("detection-pause,audio-interruption")
        XCTAssertEqual(beat.compatible(with: features).detectionPaused, CryAlert.audioInterruptedReason)
    }
    @MainActor func testMicrophoneStallQueuesItsStopAlertBeforeReleasingAudio() async throws {
        let fixture = try Fixture(automaticallyStart: true)
        await fixture.model.start()
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        let sent = await eventually { await fixture.backend.sent.contains { $0.isMonitoringFailure } }
        XCTAssertTrue(sent)
        let log = fixture.model.log.export
        let queued = try XCTUnwrap(log.range(of: "monitoring_failure_alert_queued"))
        let released = try XCTUnwrap(log.range(of: "monitoring_stopped", range: queued.upperBound..<log.endIndex))
        XCTAssertLessThan(queued.lowerBound, released.lowerBound, "The upload starts before iOS can suspend the Listener")
        XCTAssertTrue(log.contains("monitoring_stopped source=automatic reason=audio_stalled"))
    }
    @MainActor func testWorkerRejectedCredentialIsRegisteredAgainWithoutHoldingAlerts() async throws {
        let fixture = try Fixture(pending: true)
        await fixture.backend.setSendError(DeviceAuthenticationRejected(message: "Device authentication failed."))
        await fixture.model.tick()
        var registrations = await fixture.backend.registrations
        XCTAssertEqual(registrations, 0)
        XCTAssertTrue(fixture.model.log.export.contains("device_registration_rejected"))
        XCTAssertEqual(fixture.model.snapshot.pending.count, 1, "The alert stays queued")
        // Registration itself is rate limited: a failure never blocks the upload.
        await fixture.backend.setRegisterError(BackendError.response(429, "Too many requests."))
        await fixture.backend.setSendError(nil)
        fixture.time.now = fixture.time.now.addingTimeInterval(300)
        await fixture.model.tick()
        let delivered = await eventually { fixture.model.snapshot.pending.isEmpty }
        XCTAssertTrue(delivered)
        registrations = await fixture.backend.registrations
        XCTAssertEqual(registrations, 1)
        await fixture.model.tick()
        registrations = await fixture.backend.registrations
        XCTAssertEqual(registrations, 1, "Retries wait a minute")
        await fixture.backend.setRegisterError(nil)
        fixture.time.now = fixture.time.now.addingTimeInterval(61)
        await fixture.model.tick()
        registrations = await fixture.backend.registrations
        XCTAssertEqual(registrations, 2)
        XCTAssertTrue(fixture.model.log.export.contains("device_reregistered"))
        await fixture.model.tick()
        registrations = await fixture.backend.registrations
        XCTAssertEqual(registrations, 2)
        // Only the Worker's own 401 means the credential is unknown.
        let proxy = try Fixture(pending: true)
        await proxy.backend.setSendError(BackendError.response(401, "Unauthorized"))
        await proxy.model.tick(); await proxy.model.tick()
        let proxied = await proxy.backend.registrations
        XCTAssertEqual(proxied, 0)
    }
    @MainActor final class Audio: AudioLevelProviding {
        var onClassification: ((SoundClassificationEvent) -> Void)?
        private(set) var classificationEnabled = false
        func setClassificationEnabled(_ enabled: Bool) { classificationEnabled = enabled }
        let levels: AsyncStream<AudioLevelSample>
        private let continuation: AsyncStream<AudioLevelSample>.Continuation
        var onStatus: ((AudioCaptureStatus) -> Void)?
        var onNurserySoundChange: ((NurserySoundState) -> Void)?
        var soundRequests: [NurserySoundRequest] = []
        var soundFailure = false
        var soundError: Error?
        var soundPlayback = NurserySoundPlayback()
        func setNurserySound(_ request: NurserySoundRequest, commandID: UUID? = nil) async throws {
            soundRequests.append(request)
            if soundFailure { throw URLError(.cannotOpenFile) }
            if let soundError { throw soundError }
            soundPlayback.apply(request, at: .now); onNurserySoundChange?(soundPlayback.state)
        }
        var permissionGranted = true
        var otherAudioPlayingNow = true
        func otherAudioHeardSinceLastCheck() -> Bool { otherAudioPlayingNow }
        var recoveryGate: RequestGate?
        var startFailure: Error?
        var recoveringOnStartFailure = false
        private(set) var starts = 0
        private(set) var stops = 0
        init() {
            let stream = AsyncStream<AudioLevelSample>.makeStream()
            levels = stream.stream; continuation = stream.continuation
        }
        func emit(_ sample: AudioLevelSample) { continuation.yield(sample) }
        func requestPermission() async -> Bool { permissionGranted }
        var restores = 0
        func restoreIdleVoiceProcessing() async { restores += 1 }
        var idleVoiceProcessingRequests: [Bool] = []
        func start(idleVoiceProcessing: Bool) async throws {
            starts += 1; idleVoiceProcessingRequests.append(idleVoiceProcessing)
            if let recoveryGate {
                onStatus?(.recovering("Audio route changed. Recovering microphone…"))
                await recoveryGate.wait()
            }
            if let startFailure {
                if recoveringOnStartFailure { onStatus?(.recovering("Audio route changed. Recovering microphone…")) }
                throw startFailure
            }
            onStatus?(.active)
        }
        func stop() { stops += 1; soundPlayback.stop(); onNurserySoundChange?(soundPlayback.state); onStatus?(.stopped) }
        var captureTestModes: [AudioCaptureTestMode?] = []
        func setCaptureTestMode(_ mode: AudioCaptureTestMode?) async throws -> AudioCaptureTestResult {
            captureTestModes.append(mode)
            return AudioCaptureTestResult(voiceProcessing: mode != .measurement, bypassed: mode == .bypassed, rebuilt: false)
        }
    }
    @MainActor final class Connectivity: ConnectivityProviding {
        var available = true
        var checked = true
    }
    @MainActor final class LiveSound: LiveSoundStreaming {
        var onFrame: ((SoundLevelFrame) -> Void)?
        var onConnectionChange: ((Bool) -> Void)?
        var onNurserySoundCommand: ((NurserySoundCommand) -> Void)?
        var onNurserySoundUpdate: ((NurserySoundUpdate) -> Void)?
        var onNurserySoundRequest: (() -> Void)?
        var soundUpdates: [NurserySoundUpdate] = []
        var soundCommands: [NurserySoundCommand] = []
        var commandError: (any Error)?
        func sendNurserySoundCommand(_ command: NurserySoundCommand) async throws {
            soundCommands.append(command)
            if let commandError { throw commandError }
        }
        func publishNurserySound(_ update: NurserySoundUpdate) { soundUpdates.append(update) }
        var connectedDevice: UUID?
        var frames: [SoundLevelFrame] = []
        func connect(baseURL: URL, credential: DeviceCredential) { connectedDevice = credential.deviceId }
        func disconnect() { connectedDevice = nil; onConnectionChange?(false) }
        func publish(_ frame: SoundLevelFrame) { frames.append(frame) }
    }
    @MainActor final class Notifications: NotificationProviding {
        var cleanupCalls: [(NotificationRelevance, Date)] = []
        var dismissals: [UUID?] = []
        func cleanUpAlerts(using relevance: NotificationRelevance, deliveredBefore: Date) async { cleanupCalls.append((relevance, deliveredBefore)) }
        func dismissCryingAlerts(testEventID: UUID?) async { dismissals.append(testEventID) }
        var status = "Test notifications"
        var onToken: ((String) -> Void)?
        var onAlert: (() -> Void)?
        var connectionDeadlines: [Date?] = []
        var scheduledConnectionDeadline: Date?
        var connectionWarningFails = false
        var connectionWarningGate: RequestGate?
        private(set) var registrations = 0
        /// Returned by the next registration, as iOS repeats the token each time.
        var tokenOnRegister: String?
        func register() async { registrations += 1; if let tokenOnRegister { onToken?(tokenOnRegister) } }
        func registered(_ token: Data) {}
        func failed() {}
        func simulate(_ alert: CryAlert) async throws {}
        func setParentConnectionDeadline(_ deadline: Date?) async throws {
            connectionDeadlines.append(deadline)
            await connectionWarningGate?.wait()
            if deadline != nil, connectionWarningFails { throw URLError(.notConnectedToInternet) }
            scheduledConnectionDeadline = deadline
        }
    }
    struct Credentials: CredentialStoring {
        let listener: DeviceCredential
        let parent: DeviceCredential
        func load(role: DeviceRole, environment: String) throws -> DeviceCredential? {
            role == .listener ? listener : parent
        }
        func save(_ credential: DeviceCredential, environment: String) throws {}
        func create(role: DeviceRole) throws -> DeviceCredential { role == .listener ? listener : parent }
    }
    actor Backend: BackendServing {
        nonisolated let credential: DeviceCredential
        private(set) var beats: [Heartbeat] = []
        private(set) var sent: [CryAlert] = []
        private(set) var settingsCalls = 0
        private(set) var heartbeatCompletions = 0
        var settingsFail = false
        var settingsGate: RequestGate?
        var heartbeatGate: RequestGate?
        var sendGate: RequestGate?
        var heartbeatFail = false
        var sendFail = false
        var receipt = "sent"
        private(set) var removedPair = false
        private(set) var deletedDevice = false
        private(set) var requestedTest = false
        private(set) var connectionAlertPreferences: [Bool] = []
        private(set) var connectionAlertDelays: [Int] = []
        var testRequestFails = false
        var statusValue: ParentStatus?
        var heartbeatConfiguration: MonitoringConfiguration?
        func setHeartbeatConfiguration(_ value: MonitoringConfiguration?) { heartbeatConfiguration = value }
        var statusGate: RequestGate?
        private(set) var statusCalls = 0
        var statusFails = false
        var monitoringFails = false
        private(set) var monitoringRequests: [(Bool, UUID)] = []
        private(set) var monitoringResults: [(UUID, Bool)] = []
        func setMonitoringFailure(_ value: Bool) { monitoringFails = value }
        func setMonitoring(_ enabled: Bool, id: UUID) async throws -> MonitoringCommand {
            monitoringRequests.append((enabled, id))
            if monitoringFails { throw URLError(.notConnectedToInternet) }
            return MonitoringCommand(id: id, enabled: enabled, status: "pending", createdAt: Date(), expiresAt: Date().addingTimeInterval(30))
        }
        func completeMonitoring(_ id: UUID, succeeded: Bool) async throws { monitoringResults.append((id, succeeded)) }
        init(credential: DeviceCredential) { self.credential = credential }
        func configure(settingsFail: Bool = false, settingsGate: RequestGate? = nil,
                       heartbeatGate: RequestGate? = nil, sendGate: RequestGate? = nil,
                       heartbeatFail: Bool = false, sendFail: Bool = false, receipt: String = "sent") {
            self.settingsFail = settingsFail; self.settingsGate = settingsGate
            self.heartbeatGate = heartbeatGate; self.receipt = receipt
            self.sendGate = sendGate; self.heartbeatFail = heartbeatFail; self.sendFail = sendFail
        }
        private(set) var registrations = 0
        private var registerError: Error?
        func setRegisterError(_ error: Error?) { registerError = error }
        func register() async throws {
            registrations += 1
            if let registerError { throw registerError }
        }
        func createPairing() async throws -> PairingCode { PairingCode(code: "123456", expiresAt: .distantFuture) }
        private var claimError: Error?
        func setClaimError(_ error: Error?) { claimError = error }
        func claim(_ code: String) async throws { if let claimError { throw claimError } }
        private var nextStatusGate: RequestGate?
        func holdNextStatus(_ gate: RequestGate) { nextStatusGate = gate }
        func status() async throws -> ParentStatus {
            statusCalls += 1
            if let gate = nextStatusGate {
                nextStatusGate = nil
                let captured = statusValue ?? ParentStatus(paired: true, configuration: MonitoringConfiguration())
                await gate.wait()
                return captured
            }
            await statusGate?.wait()
            if statusFails { throw URLError(.timedOut) }
            return statusValue ?? ParentStatus(paired: true, configuration: MonitoringConfiguration())
        }
        func setStatusFailure(_ fails: Bool) { statusFails = fails }
        func setStatusGate(_ gate: RequestGate?) { statusGate = gate }
        func setStatus(_ value: ParentStatus) { statusValue = value }
        var timelineValue: TimelineResponse?
        private var timelineGate: RequestGate?
        private(set) var timelineCalls = 0
        func setTimeline(_ value: TimelineResponse?, gate: RequestGate? = nil) { timelineValue = value; timelineGate = gate }
        func timeline() async throws -> TimelineResponse {
            timelineCalls += 1
            if let gate = timelineGate { timelineGate = nil; await gate.wait() }
            guard let timelineValue else { throw URLError(.notConnectedToInternet) }
            return timelineValue
        }
        func unpair() async throws { removedPair = true }
        func deleteDevice() async throws { deletedDevice = true }
        func setTestRequestFailure(_ fails: Bool) { testRequestFails = fails }
        func requestTestPush() async throws {
            if testRequestFails { throw URLError(.notConnectedToInternet) }
            requestedTest = true
        }
        private(set) var watchTestRequests = 0
        var watchTestGate: RequestGate?
        func setWatchTestGate(_ gate: RequestGate?) { watchTestGate = gate }
        func sendWatchTest() async throws {
            watchTestRequests += 1
            await watchTestGate?.wait()
            if testRequestFails { throw URLError(.notConnectedToInternet) }
        }
        func connectionAlerts(_ enabled: Bool) async throws {
            connectionAlertPreferences.append(enabled)
            statusValue?.connectionAlertsEnabled = enabled
        }
        var connectionAlertDelayGate: RequestGate?
        func setConnectionAlertDelayGate(_ gate: RequestGate?) { connectionAlertDelayGate = gate }
        func connectionAlertDelay(_ seconds: Int) async throws {
            connectionAlertDelays.append(seconds)
            let gate = connectionAlertDelayGate; connectionAlertDelayGate = nil
            await gate?.wait()
            statusValue?.connectionAlertDelay = TimeInterval(seconds)
        }
        func heartbeat(_ value: Heartbeat) async throws -> MonitoringConfiguration {
            beats.append(value)
            await heartbeatGate?.wait()
            heartbeatCompletions += 1
            if heartbeatFail { throw URLError(.timedOut) }
            return heartbeatConfiguration ?? MonitoringConfiguration()
        }
        private(set) var uploadedSettings: [MonitoringConfiguration] = []
        func settings(_ configuration: MonitoringConfiguration) async throws {
            settingsCalls += 1; uploadedSettings.append(configuration)
            await settingsGate?.wait()
            if settingsFail { throw URLError(.badServerResponse) }
        }
        func send(_ alert: CryAlert) async throws -> AlertReceipt {
            sent.append(alert)
            await sendGate?.wait()
            if sendFail { throw URLError(.notConnectedToInternet) }
            if let sendError { throw sendError }
            return AlertReceipt(status: receipt)
        }
        private var sendError: Error?
        func setSendError(_ error: Error?) { sendError = error }
        private(set) var stoppedAlertIDs: [[UUID]] = []
        func stopAlerts(eventIDs: [UUID]) async throws {
            if snoozeFails { throw URLError(.notConnectedToInternet) }
            stoppedAlertIDs.append(eventIDs)
            let episodes = Set((statusValue?.alerts ?? []).filter { eventIDs.contains($0.eventId) }.map(\.episodeId))
            let updated = statusValue?.alerts?.map { value in
                var alert = value
                if episodes.contains(alert.episodeId) { alert.resolvedAt = Date() }
                return alert
            }
            statusValue?.alerts = updated
        }
        private(set) var resumedDeadlines: [Date] = []
        var resumeFails = false
        func setResumeFailure(_ value: Bool) { resumeFails = value }
        func resumeAlerts(until: Date) async throws {
            resumedDeadlines.append(until)
            if resumeFails { throw URLError(.notConnectedToInternet) }
            statusValue?.alertsMutedUntil = Date().addingTimeInterval(-1)
        }
        private(set) var extensions: [(until: Date, duration: TimeInterval)] = []
        var extensionFails = false
        func setExtensionFailure(_ value: Bool) { extensionFails = value }
        func extendSnooze(until: Date, duration: TimeInterval) async throws {
            extensions.append((until, duration))
            if extensionFails { throw BackendError.response(409, "This snooze has ended or changed.") }
            statusValue?.alertsMutedUntil = until.addingTimeInterval(duration)
        }
        private(set) var acknowledgements: [UUID] = []
        var snoozeFails = false
        var snoozeUntil: Date?
        func setSnoozeFailure(_ value: Bool) { snoozeFails = value }
        func setSnoozeResult(until: Date) { snoozeUntil = until }
        func acknowledge(_ id: UUID, actedAt: Date?) async throws {
            if snoozeFails { throw URLError(.notConnectedToInternet) }
            acknowledgements.append(id)
            if let snoozeUntil {
                statusValue?.alertsMutedUntil = snoozeUntil
                if let index = statusValue?.alerts?.firstIndex(where: { $0.eventId == id }), let old = statusValue?.alerts?[index] {
                    statusValue?.alerts?[index] = RemoteAlert(eventId: old.eventId, episodeId: old.episodeId, cryStartedAt: old.cryStartedAt,
                        durationSeconds: old.durationSeconds, createdAt: old.createdAt, status: old.status, acknowledgedAt: Date(), isTest: old.isTest)
                }
            }
        }
        private(set) var pushTokens: [String] = []
        var pushTokenFails = false
        func setPushTokenFailure(_ value: Bool) { pushTokenFails = value }
        func pushToken(_ token: String) async throws {
            if pushTokenFails { throw URLError(.notConnectedToInternet) }
            pushTokens.append(token)
        }
        func watchPushToken(_ token: String?) async throws {}
    }
    @MainActor final class Fixture {
        let model: AppModel
        let audio = Audio()
        let liveSound = LiveSound()
        let connectivity = Connectivity()
        let notifications = Notifications()
        let backend: Backend
        let defaults: UserDefaults
        let suite: String
        let directory: URL
        let listener: DeviceCredential
        let parent: DeviceCredential
        final class Time { var now = Date() }
        let time: Time
        init(pending: Bool = false, automaticallyStart: Bool = false, logEvents: [String] = [], snapshotData: Data? = nil, heartbeatJitter: @escaping () -> Double = { 1 }, localWarnings: Bool = false, audioService: (any AudioLevelProviding)? = nil, configureDefaults: (UserDefaults, DeviceCredential) -> Void = { _, _ in }) throws {
            suite = "AppModelTests.\(UUID())"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            listener = DeviceCredential(deviceId: UUID(), secret: "test-listener", role: .listener, registered: true)
            parent = DeviceCredential(deviceId: UUID(), secret: "test-parent", role: .parent, registered: true)
            defaults.set("listener", forKey: "role")
            defaults.set(true, forKey: "safetyAccepted")
            defaults.set("https://monitor.test", forKey: "backendURL")
            defaults.set(true, forKey: "paired|https://monitor.test|listener")
            if localWarnings { defaults.set(true, forKey: "localConnectionWarningEnabled") }
            configureDefaults(defaults, parent)
            let store = try MetadataStore(directory: directory)
            var snapshot = SessionSnapshot()
            if pending {
                snapshot.pending = [PendingAlert(alert: CryAlert(episodeId: UUID(), listenerId: listener.deviceId,
                    cryStartedAt: Date().addingTimeInterval(-301), durationSeconds: 300,
                    createdAt: Date().addingTimeInterval(-1), isRepeat: false))]
            }
            try store.save(snapshot)
            if let snapshotData { try snapshotData.write(to: directory.appendingPathComponent("listener-metadata.json")) }
            let backend = Backend(credential: listener); self.backend = backend
            let time = Time(); self.time = time
            let log = DiagnosticLog(directory: directory)
            for event in logEvents { log.record(event) }
            model = AppModel(defaults: defaults, metadataStore: store, log: log, audio: audioService ?? audio, liveSound: liveSound, connectivity: connectivity,
                             notifications: notifications, keychain: Credentials(listener: listener, parent: parent),
                             makeClient: { _, _ in backend }, currentTime: { time.now }, heartbeatJitter: heartbeatJitter, automaticallyStart: automaticallyStart)
            // Tests model an iPhone with a passcode unless they say otherwise, whatever the simulator reports.
            model.passcodeSetOverride = true
        }
        deinit {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }
    @MainActor func testClaimConflictPointsAtPartnerInvitation() async throws {
        let fixture = try Fixture()
        await fixture.backend.setClaimError(BackendError.response(409, "This Listener is already paired."))
        await fixture.model.claimPairing("123456")
        XCTAssertEqual(fixture.model.pairingError, AppModel.listenerAlreadyPairedMessage)
        await fixture.backend.setClaimError(BackendError.response(400, "Code expired or already used."))
        await fixture.model.claimPairing("123456")
        XCTAssertEqual(fixture.model.pairingError, "Code expired or already used.")
    }
    @MainActor func testLiveSoundPublishesExactNurseryWindowAndStopsWithMicrophone() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        XCTAssertEqual(fixture.liveSound.connectedDevice, fixture.listener.deviceId)
        for i in 0..<40 {
            fixture.time.now = fixture.time.now.addingTimeInterval(0.25)
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -80 + Double(i)))
        }
        for _ in 0..<100 { await Task.yield() }
        let frame = try XCTUnwrap(fixture.liveSound.frames.last)
        XCTAssertEqual(frame.levels, fixture.model.meter)
        XCTAssertEqual(frame.levels, Array(repeating: -100.0, count: SoundLevelFrame.barCount - 40) + (0..<40).map { -80 + Double($0) })
        XCTAssertEqual(frame.threshold, fixture.model.threshold)
        XCTAssertEqual(frame.state, fixture.model.state)
        XCTAssertTrue(frame.isValid)
        fixture.model.stop()
        XCTAssertEqual(fixture.liveSound.connectedDevice, fixture.listener.deviceId, "Foreground sound controls stay reachable with the microphone off")
    }
    @MainActor func testParentSoundStaysCurrentWithoutMonitorVisibilityAndClearsOnUnpairing() async throws {
        let fixture = try Fixture()
        fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        XCTAssertEqual(fixture.liveSound.connectedDevice, fixture.parent.deviceId)
        let frame = SoundLevelFrame(sampledAt: 100, levels: Array(repeating: -40, count: 120),
                                   threshold: -45, state: .quiet, alertDuration: 30)
        fixture.liveSound.onFrame?(frame)
        XCTAssertTrue(fixture.model.remoteSound.isLive(at: fixture.time.now))
        // Time spent in Activity must still replace the chart with current data.
        fixture.time.now = fixture.time.now.addingTimeInterval(10)
        XCTAssertFalse(fixture.model.remoteSound.isLive(at: fixture.time.now))
        var latest = frame
        latest.sampledAt += 10; latest.levels = Array(repeating: -30, count: 120)
        fixture.liveSound.onFrame?(latest)
        XCTAssertEqual(fixture.model.remoteSound.frame, latest)
        XCTAssertTrue(fixture.model.remoteSound.isLive(at: fixture.time.now))
        fixture.model.setAppActive(false)
        XCTAssertNil(fixture.liveSound.connectedDevice)
        XCTAssertFalse(fixture.model.remoteSound.isLive(at: fixture.time.now))
        latest.sampledAt += 1
        fixture.liveSound.onFrame?(latest)
        XCTAssertFalse(fixture.model.remoteSound.isLive(at: fixture.time.now))
        fixture.model.setAppActive(true)
        XCTAssertEqual(fixture.liveSound.connectedDevice, fixture.parent.deviceId)
        XCTAssertFalse(fixture.model.remoteSound.isLive(at: fixture.time.now))
        fixture.liveSound.onFrame?(latest)
        XCTAssertEqual(fixture.model.remoteSound.frame, latest)
        XCTAssertTrue(fixture.model.remoteSound.isLive(at: fixture.time.now))
        await fixture.model.removePairing(deleteDevice: false)
        XCTAssertNil(fixture.liveSound.connectedDevice)
        XCTAssertNil(fixture.model.remoteSound.frame)
    }
    private func standbyPage(pausedAt paused: Date, now: Date) -> TimelineResponse {
        TimelineResponse(paired: true, serverTime: now, availableSince: now.addingTimeInterval(-13 * 3600), events: [
            TimelineEvent(kind: "monitoring_started", occurredAt: paused.addingTimeInterval(-60)),
            TimelineEvent(kind: "monitoring_paused", occurredAt: paused)], truncated: false)
    }
    @MainActor func testStandbyStartNeedsAPageRequestedAfterStandbyCouldHaveRestarted() async throws {
        let fixture = try Fixture()
        fixture.model.selectRole(.parent); fixture.model.paired = true
        let firstPause = fixture.time.now.addingTimeInterval(-3600)
        await fixture.backend.setTimeline(standbyPage(pausedAt: firstPause, now: fixture.time.now))
        await fixture.model.refreshStandbyStart()
        XCTAssertEqual(fixture.model.timelineStandbyStart, .at(firstPause))
        XCTAssertTrue(fixture.model.standbyStartIsCurrent)

        // Back from the background: a resume and re-pause may have happened meanwhile.
        fixture.time.now = fixture.time.now.addingTimeInterval(600)
        let secondPause = fixture.time.now.addingTimeInterval(-30)
        let gate = RequestGate()
        await fixture.backend.setTimeline(standbyPage(pausedAt: secondPause, now: fixture.time.now), gate: gate)
        let refresh = Task { await fixture.model.refreshStandbyStart() }
        let loading = await eventually { fixture.model.loadingTimeline }
        XCTAssertTrue(loading)
        XCTAssertTrue(fixture.model.standbyStartIsCurrent, "A covering request is in flight; keep the previous answer rather than blink")
        await gate.open(); await refresh.value
        XCTAssertEqual(fixture.model.timelineStandbyStart, .at(secondPause))

        // If the covering fetch fails, the old page must not be presented as current.
        fixture.time.now = fixture.time.now.addingTimeInterval(600)
        await fixture.backend.setTimeline(nil)
        await fixture.model.refreshStandbyStart()
        XCTAssertFalse(fixture.model.standbyStartIsCurrent)
    }
    @MainActor func testOverlappingTimelineRefreshesFetchAgainOnlyForANewerNeed() async throws {
        let fixture = try Fixture()
        fixture.model.selectRole(.parent); fixture.model.paired = true
        let page = standbyPage(pausedAt: fixture.time.now.addingTimeInterval(-60), now: fixture.time.now)
        var gate = RequestGate()
        await fixture.backend.setTimeline(page, gate: gate)
        var first = Task { await fixture.model.refreshTimeline() }
        _ = await eventually { fixture.model.loadingTimeline }
        // Same moment, such as Activity and Monitor both refreshing on foreground.
        await fixture.model.refreshTimeline()
        await fixture.model.refreshStandbyStart()
        await gate.open(); await first.value
        let afterSameMoment = await fixture.backend.timelineCalls
        XCTAssertEqual(afterSameMoment, 1, "A request already in flight covers callers from the same moment")

        gate = RequestGate()
        await fixture.backend.setTimeline(page, gate: gate)
        first = Task { await fixture.model.refreshTimeline() }
        _ = await eventually { fixture.model.loadingTimeline }
        fixture.time.now = fixture.time.now.addingTimeInterval(5)
        await fixture.model.refreshStandbyStart()
        await gate.open(); await first.value
        let afterNewerNeed = await fixture.backend.timelineCalls
        XCTAssertEqual(afterNewerNeed, 3, "A request that started before the caller's moment is followed by one more")
        XCTAssertTrue(fixture.model.standbyStartIsCurrent)
    }
    @MainActor func testParentTreatsAnOtherAudioPauseAsActiveNotStandby() async throws {
        let fixture = try Fixture(localWarnings: true)
        fixture.model.selectRole(.parent)
        fixture.model.paired = true
        var status = ParentStatus(paired: true, lastHeartbeat: fixture.time.now,
            monitoring: false, configuration: MonitoringConfiguration(), microphoneActive: true)
        fixture.model.parentStatus = status
        XCTAssertTrue(fixture.model.canStartMonitoringRemotely, "Real Standby offers Start")
        XCTAssertFalse(fixture.model.parentDetectionPaused)
        status.detectionPaused = CryAlert.otherAudioReason
        fixture.model.parentStatus = status
        XCTAssertTrue(fixture.model.parentDetectionPaused)
        XCTAssertFalse(fixture.model.canStartMonitoringRemotely, "A pause for other audio resumes by itself; offer Pause, not Start")
        XCTAssertEqual(fixture.model.nightstandDevices.first?.status, "Detection paused · Other sound playing")
    }
    @MainActor func testListenerTreatsAnOtherAudioPauseAsActiveUnlessInStandby() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        fixture.audio.onStatus?(.otherAudio)
        XCTAssertTrue(fixture.model.listenerDetectionPaused)
        XCTAssertEqual(fixture.model.nightstandDevices.first?.status, "Detection paused · Other sound playing")
        fixture.model.pauseMonitoring()
        XCTAssertTrue(fixture.model.standby)
        XCTAssertFalse(fixture.model.listenerDetectionPaused, "A person's Standby is Standby")
        fixture.model.stop()
    }
    @MainActor func testLiveSoundImmediatelyOffersPauseBeforeStoppedHeartbeatRefreshes() async throws {
        let fixture = try Fixture(localWarnings: true)
        fixture.model.selectRole(.parent)
        fixture.model.paired = true
        fixture.model.parentStatus = ParentStatus(paired: true, lastHeartbeat: fixture.time.now,
            monitoring: false, configuration: MonitoringConfiguration(), microphoneActive: true)
        XCTAssertTrue(fixture.model.canStartMonitoringRemotely)
        XCTAssertFalse(fixture.model.parentDisplaysMonitoring)
        let frame = SoundLevelFrame(sampledAt: 100, levels: Array(repeating: -40, count: 120),
            threshold: -45, state: .quiet, alertDuration: 30)
        fixture.liveSound.onFrame?(frame)
        XCTAssertTrue(fixture.model.parentDisplaysMonitoring)
        XCTAssertTrue(fixture.model.parentHasLiveMonitoring)
        XCTAssertFalse(fixture.model.parentOnline, "Live readings must not confirm a server heartbeat")
        XCTAssertNil(fixture.model.parentConnectionDeadline)
        XCTAssertEqual(fixture.model.parentStatus?.monitoring, false)
        fixture.model.now = fixture.time.now.addingTimeInterval(3)
        XCTAssertTrue(fixture.model.parentDisplaysMonitoring, "A short stream gap must not restore an older stopped heartbeat")
        fixture.model.now = fixture.time.now
        fixture.liveSound.onConnectionChange?(false)
        XCTAssertTrue(fixture.model.parentDisplaysMonitoring)
    }

    @MainActor func testAllParentSurfacesShareLiveLatchAndNewerStandbyEvidence() throws {
        let fixture = try Fixture()
        fixture.model.selectRole(.parent); fixture.model.paired = true
        var status = ParentStatus(paired: true, lastHeartbeat: fixture.time.now,
            monitoring: false, configuration: MonitoringConfiguration(), microphoneActive: true)
        fixture.model.parentStatus = status
        fixture.liveSound.onFrame?(SoundLevelFrame(sampledAt: 100, levels: Array(repeating: -40, count: 120),
            threshold: -45, state: .quiet, alertDuration: 30))
        fixture.time.now = fixture.time.now.addingTimeInterval(5); fixture.model.now = fixture.time.now
        fixture.liveSound.onConnectionChange?(false)
        XCTAssertTrue(fixture.model.parentDisplaysMonitoring)
        XCTAssertTrue(fixture.model.parentDisplaysActiveMicrophone)
        XCTAssertEqual(fixture.model.nurseryConnection, "Monitoring")
        XCTAssertEqual(fixture.model.nightstandDevices.first?.status, "Monitoring")
        XCTAssertFalse(fixture.model.canStartMonitoringRemotely)
        status.lastHeartbeat = fixture.time.now
        fixture.model.parentStatus = status
        XCTAssertEqual(fixture.model.parentMonitoringDisplayState, .standby)
        XCTAssertFalse(fixture.model.parentDisplaysMonitoring)
        XCTAssertTrue(fixture.model.parentDisplaysActiveMicrophone)
        XCTAssertEqual(fixture.model.nightstandDevices.first?.status, "Standby")
        XCTAssertTrue(fixture.model.canStartMonitoringRemotely)
    }

    @MainActor func testRepairedListenerCannotInheritLivePresentationAfterStatusFailure() throws {
        let fixture = try Fixture()
        fixture.model.selectRole(.parent); fixture.model.paired = true
        fixture.model.parentStatus = ParentStatus(paired: true, pairingID: "first", lastHeartbeat: fixture.time.now,
            monitoring: false, configuration: MonitoringConfiguration(), microphoneActive: true)
        fixture.liveSound.onFrame?(SoundLevelFrame(sampledAt: 100, levels: Array(repeating: -40, count: 120),
            threshold: -45, state: .quiet, alertDuration: 30))
        XCTAssertTrue(fixture.model.parentDisplaysMonitoring)
        fixture.model.parentStatus = nil
        XCTAssertTrue(fixture.model.parentDisplaysMonitoring)
        fixture.model.parentStatus = ParentStatus(paired: true, pairingID: "second", lastHeartbeat: fixture.time.now,
            monitoring: false, configuration: MonitoringConfiguration(), microphoneActive: false)
        XCTAssertEqual(fixture.model.parentMonitoringDisplayState, .stopped)
        XCTAssertFalse(fixture.model.parentHasLiveMonitoring)
    }

    @MainActor func testPauseDiscardsLiveEvidenceAndIgnoresFramesAlreadyInFlight() async throws {
        let fixture = try Fixture()
        fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        var frame = SoundLevelFrame(sampledAt: 100, levels: Array(repeating: -40, count: 120),
            threshold: -45, state: .quiet, alertDuration: 30)
        fixture.liveSound.onFrame?(frame)
        XCTAssertTrue(fixture.model.parentHasLiveMonitoring)
        await fixture.model.requestMonitoring(false)
        XCTAssertFalse(fixture.model.remoteSound.isLive(at: fixture.time.now))
        frame.sampledAt += 1
        fixture.liveSound.onFrame?(frame)
        XCTAssertFalse(fixture.model.remoteSound.isLive(at: fixture.time.now))
        XCTAssertFalse(fixture.model.parentHasLiveMonitoring)
    }

    @MainActor func testLiveSoundCannotConfirmMonitoringOrArmConnectionWarnings() async throws {
        let fixture = try Fixture(localWarnings: true)
        fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        await fixture.model.requestMonitoring(true)
        let pending = try XCTUnwrap(fixture.model.pendingMonitoringCommand)
        fixture.liveSound.onFrame?(SoundLevelFrame(sampledAt: 100, levels: Array(repeating: -40, count: 120),
            threshold: -45, state: .crying, episodeStartedAt: 95, alertDuration: 30))
        XCTAssertTrue(fixture.model.remoteSound.isLive(at: fixture.time.now))
        XCTAssertFalse(fixture.model.parentHasLiveMonitoring)
        XCTAssertFalse(fixture.model.parentDisplaysMonitoring)
        XCTAssertEqual(fixture.model.pendingMonitoringCommand?.id, pending.id)
        XCTAssertFalse(fixture.model.parentOnline)
        XCTAssertNil(fixture.model.parentConnectionDeadline)
        fixture.liveSound.onConnectionChange?(false)
        XCTAssertEqual(fixture.model.pendingMonitoringCommand?.id, pending.id)
        XCTAssertNil(fixture.model.monitoringControlError)
    }
    @MainActor func testRemoteStartNearListenerRestartNeedsTheHold() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        var status = ParentStatus(paired: true, configuration: MonitoringConfiguration())
        status.listenerRestartAt = fixture.time.now.addingTimeInterval(17 * 3600)
        await fixture.backend.setStatus(status)
        await fixture.model.refreshParent()
        XCTAssertEqual(fixture.model.restartGateAt, status.listenerRestartAt)
        let before = await fixture.backend.monitoringRequests.count
        // An ordinary Start is refused: the screen offers only the hold here.
        await fixture.model.requestMonitoring(true)
        XCTAssertNil(fixture.model.pendingMonitoringCommand)
        let gated = await fixture.backend.monitoringRequests
        XCTAssertEqual(gated.count, before, "Nothing is sent without the hold")
        // Pausing is never gated.
        await fixture.model.requestMonitoring(false)
        let paused = await fixture.backend.monitoringRequests
        XCTAssertEqual(paused.dropFirst(before).map(\.0), [false])
        await fixture.model.requestMonitoring(true, ignoringRestartGate: true)
        let resumed = await fixture.backend.monitoringRequests
        XCTAssertEqual(resumed.dropFirst(before).map(\.0), [false, true])
        let commands = fixture.model.log.lines.filter { $0.contains("monitoring_command") }.map { $0.split(separator: " ").dropFirst().prefix(4).joined(separator: " ") }
        XCTAssertEqual(commands.filter { $0.contains("phase=gated") || $0.contains("phase=requested") },
                       ["monitoring_command phase=gated role=parent enabled=true", "monitoring_command phase=requested role=parent enabled=false",
                        "monitoring_command phase=requested role=parent enabled=true"])
        for sent in resumed.dropFirst(before) {
            XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("phase=requested") && $0.contains("command_id=\(sent.1.uuidString.lowercased())") })
        }
    }
    @MainActor func testRestartGateStartsAsTimePassesWithoutANewStatus() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        var status = ParentStatus(paired: true, configuration: MonitoringConfiguration())
        status.listenerRestartAt = fixture.time.now.addingTimeInterval(18 * 3600 + 10)
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.restartGateAt)
        XCTAssertNil(fixture.model.restartGate(at: fixture.model.now))
        // Twenty seconds later, before the next poll, the restart is under 18 hours away.
        fixture.time.now = fixture.time.now.addingTimeInterval(20)
        XCTAssertEqual(fixture.model.restartGateAt, status.listenerRestartAt)
        XCTAssertEqual(fixture.model.restartGate(at: fixture.time.now), status.listenerRestartAt)
        // A Start from a screen that hasn't redrawn yet is refused, and the screen's clock catches up.
        let before = await fixture.backend.monitoringRequests.count
        await fixture.model.requestMonitoring(true)
        let after = await fixture.backend.monitoringRequests.count
        XCTAssertEqual(after, before)
        XCTAssertNil(fixture.model.pendingMonitoringCommand)
        XCTAssertEqual(fixture.model.now, fixture.time.now)
        XCTAssertEqual(fixture.model.restartGate(at: fixture.model.now), status.listenerRestartAt)
    }
    @MainActor func testUnlockingTheListenerLiftsTheRestartGate() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        var status = ParentStatus(paired: true, configuration: MonitoringConfiguration())
        status.listenerRestartAt = fixture.time.now.addingTimeInterval(3 * 3600)
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNotNil(fixture.model.restartGateAt)
        // Someone unlocks the nursery iPhone: the next status moves the restart 3 days out.
        status.listenerRestartAt = fixture.time.now.addingTimeInterval(72 * 3600)
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.restartGateAt)
        await fixture.model.requestMonitoring(true)
        XCTAssertNotNil(fixture.model.pendingMonitoringCommand)
    }
    @MainActor func testRemoteResumeWithRestartMoreThan18HoursAwayIsNotGated() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        var status = ParentStatus(paired: true, configuration: MonitoringConfiguration())
        status.listenerRestartAt = fixture.time.now.addingTimeInterval(19 * 3600)
        await fixture.backend.setStatus(status)
        await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.restartGateAt)
        await fixture.model.requestMonitoring(true)
        XCTAssertNotNil(fixture.model.pendingMonitoringCommand)
    }
    @MainActor func testParentStartOnALowListenerBatteryNeedsTheHold() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        var status = ParentStatus(paired: true, configuration: MonitoringConfiguration())
        // Standby: heartbeats arrive but monitoring is off, so `parentOnline` is false.
        status.lastHeartbeat = fixture.time.now; status.monitoring = false
        status.batteryLevel = 0.05; status.powerConnected = false
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        // 5% is short of 20% at the end of any sleep, night or nap.
        XCTAssertNotNil(fixture.model.powerGate(at: fixture.time.now))
        let before = await fixture.backend.monitoringRequests.count
        await fixture.model.requestMonitoring(true)
        XCTAssertNil(fixture.model.pendingMonitoringCommand)
        let gated = await fixture.backend.monitoringRequests.count
        XCTAssertEqual(gated, before, "Nothing is sent without the hold")
        XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("monitoring_command phase=gated role=parent enabled=true") })
        // The restart hold alone does not pass the battery gate.
        await fixture.model.requestMonitoring(true, ignoringRestartGate: true)
        XCTAssertNil(fixture.model.pendingMonitoringCommand)
        await fixture.model.requestMonitoring(true, ignoringPowerGate: true)
        let sent = await fixture.backend.monitoringRequests
        XCTAssertEqual(sent.dropFirst(before).map(\.0), [true])
    }
    @MainActor func testParentPowerGateLiftsWhenTheListenerIsPluggedInOrItsStatusIsStale() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        var status = ParentStatus(paired: true, configuration: MonitoringConfiguration())
        status.lastHeartbeat = fixture.time.now; status.monitoring = false
        status.batteryLevel = 0.05; status.powerConnected = true
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.powerGate(at: fixture.time.now), "Plugged in never gates")
        status.powerConnected = false; status.lastHeartbeat = fixture.time.now.addingTimeInterval(-600)
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.powerGate(at: fixture.time.now), "An old report is not a current battery level")
        await fixture.model.requestMonitoring(true)
        XCTAssertNotNil(fixture.model.pendingMonitoringCommand)
    }
    @MainActor func testListenerStartOnALowBatteryNeedsTheHoldButARemoteStartDoesNot() async throws {
        let fixture = try Fixture()
        fixture.model.batteryLevel = 0.05; fixture.model.powerConnected = false; fixture.model.powerObserved = true
        XCTAssertNotNil(fixture.model.powerGate(at: fixture.time.now))
        await fixture.model.start()
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("monitoring_command phase=gated role=listener enabled=true") })
        await fixture.model.start(ignoringPowerGate: true)
        XCTAssertTrue(fixture.model.monitoring)
        fixture.model.stop()

        // The Parent's command already passed the Parent's gate.
        let remote = try Fixture()
        remote.model.batteryLevel = 0.05; remote.model.powerConnected = false; remote.model.powerObserved = true
        await remote.model.start(remote: true)
        XCTAssertTrue(remote.model.monitoring)
        remote.model.stop()
    }
    @MainActor func testListenerWithUnknownPowerIsNotGated() async throws {
        let fixture = try Fixture()
        fixture.model.batteryLevel = nil; fixture.model.powerObserved = false
        XCTAssertNil(fixture.model.powerGate(at: fixture.time.now))
        fixture.model.batteryLevel = 0.05; fixture.model.powerConnected = true; fixture.model.powerObserved = true
        XCTAssertNil(fixture.model.powerGate(at: fixture.time.now))
    }
    @MainActor func testCribOpenOnAListenerWithoutAPasscodeCountsAsUnlocked() async throws {
        let fixture = try Fixture(automaticallyStart: true)
        fixture.model.passcodeSetOverride = false; fixture.model.applicationActiveOverride = true
        let lines = { (marker: String) in fixture.model.log.lines.filter { $0.contains("device_active passcode=none \(marker)") }.count }
        // Opening Crib is the sign that an iPhone without a passcode is unlocked, every time.
        fixture.model.setAppActive(true); await fixture.model.foreground()
        XCTAssertEqual(lines("opened=1"), 1)
        fixture.time.now = fixture.time.now.addingTimeInterval(600)
        await fixture.model.foreground()
        XCTAssertEqual(lines("opened=1"), 2)
        // Left on screen, it renews the unlock once an hour, not on every tick.
        fixture.time.now = fixture.time.now.addingTimeInterval(1800); await fixture.model.tick()
        XCTAssertEqual(lines("opened=0"), 0)
        fixture.time.now = fixture.time.now.addingTimeInterval(1800); await fixture.model.tick(); await fixture.model.tick()
        XCTAssertEqual(lines("opened=0"), 1)
        // Off screen nothing is known, so nothing is renewed.
        fixture.model.setAppActive(false)
        fixture.time.now = fixture.time.now.addingTimeInterval(2 * 3600); await fixture.model.tick()
        XCTAssertEqual(lines("opened=0"), 1)
        // With a passcode set, opening Crib in a session it already recorded adds nothing.
        fixture.model.passcodeSetOverride = true
        fixture.model.setAppActive(true); await fixture.model.foreground()
        XCTAssertEqual(lines("opened=1"), 2)
        fixture.time.now = fixture.time.now.addingTimeInterval(2 * 3600); await fixture.model.tick()
        XCTAssertEqual(lines("opened=0"), 1)
        XCTAssertFalse(fixture.model.log.lines.contains { $0.contains("device_unlocked source=foreground") })
    }
    @MainActor func testRemoteStartAfterAPassedRestartDeadlineIsStillGated() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        var status = ParentStatus(paired: true, configuration: MonitoringConfiguration())
        // A prediction that has passed was an early one: the restart is still ahead.
        status.listenerRestartAt = fixture.time.now.addingTimeInterval(-2 * 3600)
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertEqual(fixture.model.restartGateAt, status.listenerRestartAt)
        await fixture.model.requestMonitoring(true)
        XCTAssertNil(fixture.model.pendingMonitoringCommand)
    }
    @MainActor func testParentRequestRequiresMicrophoneConfirmationAndTimesOutProminently() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        await fixture.model.requestMonitoring(true)
        XCTAssertNotNil(fixture.model.pendingMonitoringCommand)
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertNil(fixture.model.monitoringControlError)
        fixture.time.now = fixture.time.now.addingTimeInterval(31)
        await fixture.model.tick()
        XCTAssertNil(fixture.model.pendingMonitoringCommand)
        XCTAssertTrue(fixture.model.monitoringControlError?.contains("could not be started or verified") == true)
    }
    @MainActor func testParentRequiresFreshMatchingMicrophoneHeartbeat() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent(); await fixture.model.requestMonitoring(true)
        let pending = try XCTUnwrap(fixture.model.pendingMonitoringCommand)
        let command = MonitoringCommand(id: pending.id, enabled: true, status: "applied", createdAt: fixture.time.now.addingTimeInterval(-1), expiresAt: fixture.time.now.addingTimeInterval(30))
        var status = ParentStatus(paired: true, serverTime: fixture.time.now, monitoringCommand: command, monitoring: false, configuration: MonitoringConfiguration())
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNotNil(fixture.model.pendingMonitoringCommand)
        status.monitoring = true; status.lastHeartbeat = fixture.time.now.addingTimeInterval(-45)
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNotNil(fixture.model.pendingMonitoringCommand)
        status.lastHeartbeat = fixture.time.now
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.pendingMonitoringCommand)
        XCTAssertEqual(fixture.model.monitoringControlMessage, "Monitoring confirmed on nursery phone")
        XCTAssertNil(fixture.model.monitoringControlError)
    }
    @MainActor func testParentReportsFailureOnlyIfMicrophoneRemainsUnverifiedAtDeadline() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent(); await fixture.model.requestMonitoring(true)
        var command = try XCTUnwrap(fixture.model.pendingMonitoringCommand); command.status = "failed"
        await fixture.backend.setStatus(ParentStatus(paired: true, monitoringCommand: command, configuration: MonitoringConfiguration()))
        await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.monitoringControlError, "A startup callback can fail while route recovery is still running")
        XCTAssertNotNil(fixture.model.pendingMonitoringCommand)
        fixture.time.now = fixture.time.now.addingTimeInterval(31); await fixture.model.tick()
        XCTAssertNotNil(fixture.model.monitoringControlError)
        XCTAssertNil(fixture.model.pendingMonitoringCommand)
        await fixture.backend.setMonitoringFailure(true)
        await fixture.model.requestMonitoring(false)
        XCTAssertNil(fixture.model.monitoringControlError, "A lost POST response does not prove the request failed")
        fixture.time.now = fixture.time.now.addingTimeInterval(31); await fixture.model.tick()
        XCTAssertTrue(fixture.model.monitoringControlError?.contains("Monitoring pause could not be verified") == true)
    }
    @MainActor func testFreshMicrophoneHeartbeatOverridesFailedOrPendingStartupReceipt() async throws {
        for receipt in ["failed", "pending", "expired"] {
            let fixture = try Fixture(); fixture.model.selectRole(.parent)
            await fixture.model.refreshParent(); await fixture.model.requestMonitoring(true)
            let pending = try XCTUnwrap(fixture.model.pendingMonitoringCommand)
            let command = MonitoringCommand(id: pending.id, enabled: true, status: receipt,
                createdAt: fixture.time.now.addingTimeInterval(-1), expiresAt: fixture.time.now.addingTimeInterval(30))
            await fixture.backend.setStatus(ParentStatus(paired: true, lastHeartbeat: fixture.time.now,
                serverTime: fixture.time.now, monitoringCommand: command, monitoring: true, configuration: MonitoringConfiguration()))
            await fixture.model.refreshParent()
            XCTAssertNil(fixture.model.pendingMonitoringCommand, receipt)
            XCTAssertNil(fixture.model.monitoringControlError, receipt)
            XCTAssertEqual(fixture.model.monitoringControlMessage, "Monitoring confirmed on nursery phone", receipt)
        }
    }
    @MainActor func testRemotePauseWaitsForStandbyHeartbeatDuringOtherAudio() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        var status = ParentStatus(paired: true, lastHeartbeat: fixture.time.now,
            serverTime: fixture.time.now, monitoring: false, detectionPaused: CryAlert.otherAudioReason,
            configuration: MonitoringConfiguration(), microphoneActive: true)
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        await fixture.model.requestMonitoring(false)
        let pending = try XCTUnwrap(fixture.model.pendingMonitoringCommand)
        let temporaryPauseHeartbeat = pending.createdAt.addingTimeInterval(1)
        status.monitoringCommand = pending
        status.lastHeartbeat = temporaryPauseHeartbeat
        status.serverTime = temporaryPauseHeartbeat
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertEqual(fixture.model.pendingMonitoringCommand?.id, pending.id)
        XCTAssertEqual(fixture.model.monitoringControlMessage, "Pause requested · Waiting for nursery confirmation…")

        let standbyHeartbeat = temporaryPauseHeartbeat.addingTimeInterval(1)
        status.lastHeartbeat = standbyHeartbeat
        status.serverTime = standbyHeartbeat
        status.detectionPaused = nil
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.pendingMonitoringCommand)
        XCTAssertEqual(fixture.model.monitoringControlMessage, "Standby confirmed · Nursery microphone remains active")
    }
    @MainActor func testLateMicrophoneConfirmationClearsPersistedFailure() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent(); await fixture.model.requestMonitoring(true)
        let pending = try XCTUnwrap(fixture.model.pendingMonitoringCommand)
        fixture.time.now = fixture.time.now.addingTimeInterval(31); await fixture.model.tick()
        XCTAssertNotNil(fixture.model.monitoringControlError)
        let command = MonitoringCommand(id: pending.id, enabled: true, status: "failed",
            createdAt: fixture.time.now.addingTimeInterval(-32), expiresAt: fixture.time.now.addingTimeInterval(-2))
        await fixture.backend.setStatus(ParentStatus(paired: true, lastHeartbeat: fixture.time.now,
            serverTime: fixture.time.now, monitoringCommand: command, monitoring: true, configuration: MonitoringConfiguration()))
        await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.monitoringControlError)
        XCTAssertNil(fixture.defaults.string(forKey: "paired|https://monitor.test|parent|pendingMonitoringCommand|error"))
        XCTAssertEqual(fixture.model.monitoringControlMessage, "Monitoring confirmed on nursery phone")
    }
    @MainActor func testTransientStatusFailureDoesNotPresentMonitoringFailureBeforeDeadline() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent(); await fixture.model.requestMonitoring(true)
        await fixture.backend.setStatusFailure(true); await fixture.model.refreshParent()
        XCTAssertNotNil(fixture.model.pendingMonitoringCommand)
        XCTAssertNil(fixture.model.monitoringControlError)
        fixture.time.now = fixture.time.now.addingTimeInterval(31); await fixture.model.tick()
        XCTAssertNotNil(fixture.model.monitoringControlError)
    }
    @MainActor func testRemoteStartWaitsForAudioRouteRecoveryInsteadOfReportingFalseFailure() async throws {
        let fixture = try Fixture()
        fixture.audio.startFailure = CancellationError(); fixture.audio.recoveringOnStartFailure = true
        let command = MonitoringCommand(id: UUID(), enabled: true, status: "pending", createdAt: fixture.time.now, expiresAt: fixture.time.now.addingTimeInterval(30))
        await fixture.backend.setStatus(ParentStatus(paired: true, serverTime: fixture.time.now, monitoringCommand: command, configuration: MonitoringConfiguration()))
        await fixture.model.tick()
        let recovering = await eventually { fixture.model.recoveringAudio && !fixture.model.starting }
        XCTAssertTrue(recovering)
        let beforeRecovery = await fixture.backend.monitoringResults
        XCTAssertTrue(beforeRecovery.isEmpty, "Do not turn a cancelled start callback into a terminal failure while audio recovers")
        fixture.audio.onStatus?(.active)
        fixture.time.now = fixture.time.now.addingTimeInterval(3); await fixture.model.tick()
        let confirmed = await eventually { (await fixture.backend.monitoringResults).contains { $0.0 == command.id && $0.1 } }
        XCTAssertTrue(confirmed); XCTAssertEqual(fixture.audio.starts, 1)
        fixture.model.stop()
    }
    @MainActor func testListenerPauseReportsStandbyAndAllowsRemoteResumeWithoutRestartingMicrophone() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        await fixture.model.tick()
        fixture.model.pauseMonitoring()
        XCTAssertTrue(fixture.model.standby)
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertTrue(fixture.model.microphoneActive)
        XCTAssertEqual(fixture.audio.stops, 0)
        XCTAssertNil(fixture.model.snapshot.current)
        XCTAssertEqual(fixture.model.currentDBFS, -100)
        fixture.time.now = fixture.time.now.addingTimeInterval(3)
        await fixture.model.tick()
        let requests = await fixture.backend.monitoringRequests
        XCTAssertEqual(requests.map(\.0), [true, false], "Local pause must also cancel server alert reminders")
        let reported = await eventually {
            let beat = await fixture.backend.beats.last
            return beat?.monitoring == false && beat?.microphoneActive == true
        }
        XCTAssertTrue(reported)
        fixture.model.setAppActive(false)
        try await remoteCommand(true, fixture: fixture)
        XCTAssertTrue(fixture.model.monitoring)
        XCTAssertFalse(fixture.model.standby)
        XCTAssertEqual(fixture.audio.starts, 1, "Parent resume must reuse the microphone while Listener is in the background")
        fixture.model.stop()
        XCTAssertFalse(fixture.model.microphoneActive)
        XCTAssertEqual(fixture.audio.stops, 1)
    }

    @MainActor func testRemotePauseKeepsAudioAndPublishesStandbyHeartbeat() async throws {
        let fixture = try Fixture(); await fixture.model.start()
        let command = MonitoringCommand(id: UUID(), enabled: false, status: "pending", createdAt: fixture.time.now, expiresAt: fixture.time.now.addingTimeInterval(30))
        await fixture.backend.setStatus(ParentStatus(paired: true, serverTime: fixture.time.now, monitoringCommand: command, configuration: MonitoringConfiguration()))
        await fixture.model.tick()
        let stopped = await eventually {
            let results = await fixture.backend.monitoringResults
            return !fixture.model.monitoring && results.contains { $0.0 == command.id && $0.1 }
        }
        XCTAssertTrue(stopped)
        let reported = await eventually { await fixture.backend.beats.last?.monitoring == false }
        XCTAssertTrue(reported)
        XCTAssertTrue(fixture.model.log.lines.contains { $0.hasSuffix("monitoring_started source=local") })
        XCTAssertTrue(fixture.model.log.lines.contains { $0.hasSuffix("monitoring_paused source=remote command_id=\(command.id.uuidString.lowercased())") })
    }
    @MainActor private func remoteCommand(_ enabled: Bool, fixture: Fixture) async throws {
        fixture.time.now = fixture.time.now.addingTimeInterval(3)
        let command = MonitoringCommand(id: UUID(), enabled: enabled, status: "pending",
            createdAt: fixture.time.now, expiresAt: fixture.time.now.addingTimeInterval(30))
        await fixture.backend.setStatus(ParentStatus(paired: true, serverTime: fixture.time.now,
            monitoringCommand: command, configuration: MonitoringConfiguration()))
        await fixture.model.tick()
        let applied = await eventually { (await fixture.backend.monitoringResults).contains { $0.0 == command.id && $0.1 } }
        XCTAssertTrue(applied)
    }
    @MainActor func testStandbyDiscardsSoundAndRemoteResumeReusesCaptureWithFreshDetection() async throws {
        let fixture = try Fixture(); await fixture.model.start()
        for _ in 0..<24 {
            fixture.time.now = fixture.time.now.addingTimeInterval(0.25)
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
        }
        let crying = await eventually { fixture.model.snapshot.current != nil }
        XCTAssertTrue(crying)
        try await remoteCommand(false, fixture: fixture)
        XCTAssertTrue(fixture.model.standby); XCTAssertFalse(fixture.model.monitoring)
        XCTAssertTrue(fixture.model.microphoneActive); XCTAssertEqual(fixture.audio.stops, 0)
        XCTAssertEqual(fixture.model.state, .quiet); XCTAssertNil(fixture.model.snapshot.current)
        XCTAssertEqual(fixture.liveSound.connectedDevice, fixture.listener.deviceId, "Standby keeps remote sound controls available")
        let history = fixture.model.snapshot.history.count
        let frames = fixture.liveSound.frames.count
        let pending = fixture.model.snapshot.pending.count
        for _ in 0..<160 {
            fixture.time.now = fixture.time.now.addingTimeInterval(0.25)
            fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
        }
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(fixture.model.snapshot.history.count, history)
        XCTAssertEqual(fixture.model.snapshot.pending.count, pending)
        XCTAssertNil(fixture.model.snapshot.current)
        XCTAssertEqual(fixture.liveSound.frames.count, frames)
        XCTAssertEqual(fixture.model.currentDBFS, -100)
        let pausedSampleTime = fixture.time.now
        fixture.model.setAppActive(false)
        try await remoteCommand(true, fixture: fixture)
        XCTAssertTrue(fixture.model.monitoring); XCTAssertFalse(fixture.model.standby)
        XCTAssertEqual(fixture.audio.starts, 1, "Resume must not reactivate a background audio session")
        XCTAssertEqual(fixture.model.state, .quiet)
        fixture.audio.emit(AudioLevelSample(timestamp: pausedSampleTime, dbFS: -10))
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(fixture.model.currentDBFS, -100, "Queued standby audio must be discarded after resume")
        fixture.time.now = fixture.time.now.addingTimeInterval(0.25)
        fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -10))
        let live = await eventually { fixture.liveSound.frames.count > frames }
        XCTAssertTrue(live)
        XCTAssertNil(fixture.model.snapshot.current, "Resume starts a fresh confirmation window")
        fixture.model.stop()
        XCTAssertFalse(fixture.model.microphoneActive); XCTAssertEqual(fixture.audio.stops, 1)
    }
    @MainActor func testStandbyKeepsSendingHeartbeatsAndLocalStopReleasesMicrophone() async throws {
        let fixture = try Fixture(); await fixture.model.start()
        try await remoteCommand(false, fixture: fixture)
        let settled = await eventually { await fixture.backend.beats.last?.microphoneActive == true && fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(settled)
        await fixture.backend.setStatus(ParentStatus(paired: true, configuration: MonitoringConfiguration()))
        let count = await fixture.backend.beats.count
        fixture.time.now = fixture.time.now.addingTimeInterval(16)
        await fixture.model.tick()
        let periodic = await eventually { await fixture.backend.beats.count > count }
        XCTAssertTrue(periodic)
        let beats = await fixture.backend.beats
        let beat = try XCTUnwrap(beats.last)
        XCTAssertFalse(beat.monitoring); XCTAssertEqual(beat.microphoneActive, true)
        fixture.model.stop()
        XCTAssertFalse(fixture.model.standby); XCTAssertFalse(fixture.model.microphoneActive)
        let off = await eventually { await fixture.backend.beats.last?.microphoneActive == false }
        XCTAssertTrue(off)
    }
    @MainActor func testStandbyRecoveryNeverEnablesDetectionAndCalibrationCannotTakeCapture() async throws {
        let fixture = try Fixture(); await fixture.model.start()
        try await remoteCommand(false, fixture: fixture)
        await fixture.model.beginCalibration()
        XCTAssertEqual(fixture.model.calibrationPhase, "idle")
        XCTAssertEqual(fixture.audio.starts, 1)
        fixture.audio.onStatus?(.recovering("Audio interrupted"))
        XCTAssertFalse(fixture.model.microphoneActive); XCTAssertTrue(fixture.model.recoveringAudio)
        fixture.audio.onStatus?(.active)
        XCTAssertTrue(fixture.model.standby); XCTAssertFalse(fixture.model.monitoring)
        fixture.audio.onStatus?(.failed("Microphone unavailable"))
        XCTAssertFalse(fixture.model.standby); XCTAssertFalse(fixture.model.microphoneActive)
        XCTAssertTrue(fixture.model.needsRestart)
        fixture.model.stop()
    }
    @MainActor func testNurserySoundRestartInStandbyAddsNoTimelineEntries() async throws {
        let fixture = try Fixture(); await fixture.model.start()
        try await remoteCommand(false, fixture: fixture)
        let before = fixture.model.snapshot.timelineEvents.map(\.id)
        fixture.audio.onStatus?(.recovering("Updating nursery speaker and microphone…"))
        fixture.time.now = fixture.time.now.addingTimeInterval(0.03)
        fixture.audio.onStatus?(.active)
        XCTAssertTrue(fixture.model.standby)
        fixture.time.now = fixture.time.now.addingTimeInterval(5); await fixture.model.tick()
        XCTAssertEqual(fixture.model.snapshot.timelineEvents.map(\.id), before)
        fixture.model.stop()
    }
    @MainActor func testLastingStandbyInterruptionIsReportedFromWhenItBegan() async throws {
        let fixture = try Fixture(); await fixture.model.start()
        try await remoteCommand(false, fixture: fixture)
        let known = Set(fixture.model.snapshot.timelineEvents.map(\.id))
        let lost = fixture.time.now
        fixture.audio.onStatus?(.recovering("Audio interrupted"))
        fixture.time.now = lost.addingTimeInterval(3); await fixture.model.tick()
        let reported = await eventually { await fixture.backend.beats.last?.microphoneActive == false }
        XCTAssertTrue(reported, "The server must still learn that Standby lost the microphone")
        fixture.time.now = lost.addingTimeInterval(10)
        fixture.audio.onStatus?(.active)
        let added = fixture.model.snapshot.timelineEvents.filter { !known.contains($0.id) }
        XCTAssertEqual(added.map(\.kind), ["audio_interrupted", "monitoring_paused"])
        XCTAssertEqual(added.map(\.occurredAt), [lost, lost.addingTimeInterval(10)])
        fixture.model.stop()
    }
    @MainActor func testNurserySoundRestartWhileMonitoringStillEndsAndResumesCoverage() async throws {
        let fixture = try Fixture(); await fixture.model.start()
        let known = Set(fixture.model.snapshot.timelineEvents.map(\.id))
        fixture.audio.onStatus?(.recovering("Updating nursery speaker and microphone…")); fixture.audio.onStatus?(.active)
        XCTAssertEqual(fixture.model.snapshot.timelineEvents.filter { !known.contains($0.id) }.map(\.kind), ["audio_interrupted", "audio_resumed"])
        XCTAssertTrue(fixture.model.monitoring)
        fixture.model.stop()
    }
    @MainActor func testSwappingCaregiverRolesIsLoggedOnThisPhone() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let me = UUID(), other = UUID()
        fixture.model.parentStatus = ParentStatus(paired: true, caregiverDuty: CaregiverDuty(myId: me, primaryId: me, revision: 39, escalationSeconds: 120, caregivers: [
            .init(id: me, name: "Private", secondaryEnabled: true, phoneRegistered: true, watchRegistered: true),
            .init(id: other, name: "Private", secondaryEnabled: true, phoneRegistered: true, watchRegistered: true)]), configuration: MonitoringConfiguration())
        await fixture.model.updateCaregiverDuty(primaryId: other)
        let lines = fixture.model.log.lines.filter { $0.contains("caregiver_duty phase=") }
        XCTAssertTrue(lines.first?.hasSuffix("caregiver_duty phase=requested revision=39 primary=other") == true)
        // The fixture's backend has no caregiver support, so the change fails.
        XCTAssertTrue(lines.last?.contains("caregiver_duty phase=failed revision=39 primary=other") == true)
        XCTAssertFalse(lines.contains { $0.contains(other.uuidString.lowercased()) || $0.contains("Private") })
    }
    @MainActor func testPausingAnOffListenerDoesNotStartItsMicrophone() async throws {
        let fixture = try Fixture()
        try await remoteCommand(false, fixture: fixture)
        XCTAssertFalse(fixture.model.microphoneActive); XCTAssertFalse(fixture.model.standby)
        XCTAssertEqual(fixture.audio.starts, 0)
    }
    @MainActor func testParentRemoteStartRequiresRecentStandbyAndConnectivity() throws {
        @MainActor func ready(age: TimeInterval? = 0, microphone: Bool? = true,
                              monitoring: Bool = false, network: Bool = true, paired: Bool = true) throws -> Bool {
            let fixture = try Fixture()
            fixture.model.selectRole(.parent); fixture.model.paired = paired
            fixture.connectivity.available = network
            fixture.model.parentStatus = ParentStatus(paired: paired,
                lastHeartbeat: age.map { fixture.time.now.addingTimeInterval(-$0) },
                monitoring: monitoring, configuration: MonitoringConfiguration(), microphoneActive: microphone)
            return fixture.model.canStartMonitoringRemotely
        }
        XCTAssertTrue(try ready())
        XCTAssertFalse(try ready(microphone: false))
        XCTAssertFalse(try ready(microphone: nil))
        for age in [31.0, 180, -6] { XCTAssertFalse(try ready(age: age)) }
        XCTAssertFalse(try ready(age: nil))
        XCTAssertFalse(try ready(network: false))
        XCTAssertFalse(try ready(monitoring: true))
        XCTAssertFalse(try ready(paired: false))
    }

    @MainActor func testParentDistinguishesStandbyOffAndStaleListener() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        var status = ParentStatus(paired: true, lastHeartbeat: fixture.time.now,
            serverTime: fixture.time.now, monitoring: false, configuration: MonitoringConfiguration(), microphoneActive: true)
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertEqual(fixture.model.nurseryConnection, "Standby")
        XCTAssertEqual(fixture.model.nightstandDevices.first?.status, "Standby")
        status.microphoneActive = false
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertEqual(fixture.model.nurseryConnection, "Stopped")
        fixture.time.now = fixture.time.now.addingTimeInterval(180); fixture.model.now = fixture.time.now
        status.microphoneActive = true; status.serverTime = fixture.time.now
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertEqual(fixture.model.nurseryConnection, "Connection lost")
    }
    @MainActor func testRemoteStartActivatesMicrophoneAndReportsSuccess() async throws {
        let fixture = try Fixture()
        let command = MonitoringCommand(id: UUID(), enabled: true, status: "pending", createdAt: fixture.time.now, expiresAt: fixture.time.now.addingTimeInterval(30))
        await fixture.backend.setStatus(ParentStatus(paired: true, serverTime: fixture.time.now, monitoringCommand: command, configuration: MonitoringConfiguration()))
        await fixture.model.tick()
        let started = await eventually { (await fixture.backend.monitoringResults).contains { $0.0 == command.id && $0.1 } }
        XCTAssertTrue(started); XCTAssertTrue(fixture.model.monitoring); XCTAssertEqual(fixture.audio.starts, 1)
        fixture.model.stop()
        // The command UUID ties this Listener's lines to the Parent's request.
        let id = "command_id=\(command.id.uuidString.lowercased())", lines = fixture.model.log.lines
        XCTAssertTrue(lines.contains { $0.contains("monitoring_command phase=received role=listener enabled=true \(id)") })
        XCTAssertTrue(lines.contains { $0.contains("monitoring_started source=remote \(id)") })
        XCTAssertTrue(lines.contains { $0.contains("monitoring_command phase=applied role=listener enabled=true \(id)") })
        XCTAssertTrue(lines.contains { $0.hasSuffix("monitoring_stopped source=local reason=user") })
    }
    @MainActor func testRemoteStartFailureIsReportedAndNotReplayed() async throws {
        let fixture = try Fixture(); fixture.audio.startFailure = URLError(.cannotOpenFile)
        let command = MonitoringCommand(id: UUID(), enabled: true, status: "pending", createdAt: fixture.time.now, expiresAt: fixture.time.now.addingTimeInterval(30))
        await fixture.backend.setStatus(ParentStatus(paired: true, serverTime: fixture.time.now, monitoringCommand: command, configuration: MonitoringConfiguration()))
        await fixture.model.tick()
        let failed = await eventually { (await fixture.backend.monitoringResults).contains { $0.0 == command.id && !$0.1 } }
        XCTAssertTrue(failed); XCTAssertFalse(fixture.model.monitoring)
        fixture.time.now = fixture.time.now.addingTimeInterval(4); await fixture.model.tick()
        let retried = await eventually { await fixture.backend.monitoringResults.count == 2 }
        XCTAssertTrue(retried); XCTAssertEqual(fixture.audio.starts, 1)
        XCTAssertEqual(fixture.model.log.lines.filter { $0.contains("monitoring_command phase=not_applied role=listener enabled=true") }.count, 1,
                       "A repeated report of the same command adds no line")
        XCTAssertFalse(fixture.model.log.lines.contains { $0.contains("monitoring_started") })
    }
    @MainActor func testLocalStopInvalidatesSuspendedRemoteStartRead() async throws {
        let fixture = try Fixture(); let gate = RequestGate()
        let command = MonitoringCommand(id: UUID(), enabled: true, status: "pending", createdAt: fixture.time.now, expiresAt: fixture.time.now.addingTimeInterval(30))
        await fixture.backend.setStatus(ParentStatus(paired: true, serverTime: fixture.time.now, monitoringCommand: command, configuration: MonitoringConfiguration()))
        await fixture.backend.setStatusGate(gate); await fixture.model.tick()
        let reading = await eventually { await fixture.backend.statusCalls > 0 }; XCTAssertTrue(reading)
        fixture.model.stop(); await gate.open()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(fixture.model.monitoring); XCTAssertEqual(fixture.audio.starts, 0)
    }

    @MainActor func testPhoneWatchTestIntervalChangesAndOfflineStop() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        fixture.model.startWatchTest(interval: 1)
        await fixture.model.tick()
        var requests = await fixture.backend.watchTestRequests
        XCTAssertEqual(requests, 0)
        fixture.time.now = fixture.time.now.addingTimeInterval(1)
        await fixture.model.tick()
        let first = await eventually { await fixture.backend.watchTestRequests == 1 }
        XCTAssertTrue(first)
        // Allow the completed request to install its next deadline.
        for _ in 0..<10 { await Task.yield() }
        fixture.model.setWatchTestInterval(10)
        fixture.time.now = fixture.time.now.addingTimeInterval(9)
        await fixture.model.tick()
        requests = await fixture.backend.watchTestRequests; XCTAssertEqual(requests, 1)
        fixture.time.now = fixture.time.now.addingTimeInterval(1)
        await fixture.model.tick()
        let second = await eventually { await fixture.backend.watchTestRequests == 2 }
        XCTAssertTrue(second)
        fixture.connectivity.available = false
        fixture.model.stopWatchTest()
        XCTAssertFalse(fixture.model.watchTestRunning)
        fixture.time.now = fixture.time.now.addingTimeInterval(60)
        await fixture.model.tick()
        requests = await fixture.backend.watchTestRequests; XCTAssertEqual(requests, 2)
    }
    /// iOS freezes requests when it suspends the app; the Parent must not start polls it cannot finish.
    @MainActor func testParentDoesNotPollInTheBackgroundAndResumesInTheForeground() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        let before = await fixture.backend.statusCalls
        fixture.model.setAppActive(false)
        fixture.time.now = fixture.time.now.addingTimeInterval(60)
        await fixture.model.tick()
        let background = await fixture.backend.statusCalls
        XCTAssertEqual(background, before)
        fixture.model.setAppActive(true)
        await fixture.model.tick()
        let foreground = await fixture.backend.statusCalls
        XCTAssertEqual(foreground, before + 1)
    }
    /// The app can be back in the background before `foreground()` reaches its refresh,
    /// or be launched in the background for a push: neither starts a poll or logs a foreground.
    @MainActor func testForegroundWorkThatFinishesInTheBackgroundDoesNotPoll() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        let before = await fixture.backend.statusCalls
        let foregrounds = fixture.model.log.lines.filter { $0.hasSuffix(" foreground") }.count
        fixture.model.setAppActive(false)
        await fixture.model.foreground()
        let background = await fixture.backend.statusCalls
        XCTAssertEqual(background, before)
        XCTAssertEqual(fixture.model.log.lines.filter { $0.hasSuffix(" foreground") }.count, foregrounds)
        fixture.model.setAppActive(true)
        await fixture.model.foreground()
        let foreground = await fixture.backend.statusCalls
        XCTAssertEqual(foreground, before + 1)
        XCTAssertEqual(fixture.model.log.lines.filter { $0.hasSuffix(" foreground") }.count, foregrounds + 1)
    }
    @MainActor func testPhoneWatchTestStopsOnBackgroundAndNeverAutomaticallyResumes() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        fixture.model.startWatchTest(interval: 5)
        fixture.model.setAppActive(false)
        XCTAssertFalse(fixture.model.watchTestRunning)
        fixture.time.now = fixture.time.now.addingTimeInterval(60)
        fixture.model.setAppActive(true)
        await fixture.model.tick()
        let requests = await fixture.backend.watchTestRequests
        XCTAssertEqual(requests, 0)
        XCTAssertFalse(fixture.model.watchTestRunning)
    }
    @MainActor func testPhoneWatchTestNeverOverlapsOrContinuesAfterFailure() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        let gate = RequestGate(); await fixture.backend.setWatchTestGate(gate)
        fixture.model.startWatchTest(interval: 1)
        fixture.time.now = fixture.time.now.addingTimeInterval(1)
        await fixture.model.tick()
        let sending = await eventually { await fixture.backend.watchTestRequests == 1 }
        XCTAssertTrue(sending)
        fixture.time.now = fixture.time.now.addingTimeInterval(60)
        for _ in 0..<5 { await fixture.model.tick() }
        var requests = await fixture.backend.watchTestRequests; XCTAssertEqual(requests, 1)
        await fixture.backend.setTestRequestFailure(true)
        await gate.open()
        let stopped = await eventually { !fixture.model.watchTestRunning }
        XCTAssertTrue(stopped); XCTAssertNotNil(fixture.model.watchTestError)
        fixture.time.now = fixture.time.now.addingTimeInterval(60)
        await fixture.model.tick()
        requests = await fixture.backend.watchTestRequests; XCTAssertEqual(requests, 1)
    }
    @MainActor func testPhoneWatchTestStopIgnoresLateFailureAndDoesNotPersistRunningState() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        let gate = RequestGate(); await fixture.backend.setWatchTestGate(gate)
        fixture.model.startWatchTest(interval: 1)
        fixture.time.now = fixture.time.now.addingTimeInterval(1)
        await fixture.model.tick()
        let sending = await eventually { await fixture.backend.watchTestRequests == 1 }
        XCTAssertTrue(sending)
        fixture.model.stopWatchTest()
        await fixture.backend.setTestRequestFailure(true); await gate.open()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(fixture.model.watchTestRunning); XCTAssertNil(fixture.model.watchTestError)
        let reloaded = AppModel(defaults: fixture.defaults, metadataStore: try MetadataStore(directory: fixture.directory),
                                audio: fixture.audio, notifications: fixture.notifications,
                                keychain: Credentials(listener: fixture.listener, parent: fixture.parent), automaticallyStart: false)
        XCTAssertFalse(reloaded.watchTestRunning)
    }
    @MainActor func testPhoneWatchTestStopsOnRoleChangeAndClampsInterval() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        fixture.model.startWatchTest(interval: 0)
        XCTAssertEqual(fixture.model.watchTestInterval, 1)
        fixture.model.setWatchTestInterval(99)
        XCTAssertEqual(fixture.model.watchTestInterval, 10)
        fixture.model.selectRole(.listener)
        XCTAssertFalse(fixture.model.watchTestRunning)
    }

    @MainActor func testWatchTestRequiresFreshWatchRegistration() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.backend.setStatus(ParentStatus(paired: true, watchPushRegistered: true, configuration: MonitoringConfiguration()))
        await fixture.model.refreshParent()
        XCTAssertTrue(fixture.model.canTestWatchAlert)
        // A token can be removed after the guide was opened. Recheck before sending.
        await fixture.backend.setStatus(ParentStatus(paired: true, watchPushRegistered: false, configuration: MonitoringConfiguration()))
        let sent = await fixture.model.requestParentTest(requiresWatch: true)
        XCTAssertFalse(sent)
        let requested = await fixture.backend.requestedTest
        XCTAssertFalse(requested)
        XCTAssertFalse(fixture.model.canTestWatchAlert)
        XCTAssertFalse(fixture.model.sendingTestPush)
    }

    @MainActor func testWatchTestUsesRealBackendRequest() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.backend.setStatus(ParentStatus(paired: true, watchPushRegistered: true, configuration: MonitoringConfiguration()))
        await fixture.model.refreshParent()
        let sent = await fixture.model.requestParentTest(requiresWatch: true)
        XCTAssertTrue(sent)
        let requested = await fixture.backend.requestedTest
        XCTAssertTrue(requested)
        XCTAssertTrue(fixture.model.testPushStatus?.contains("Test requested") == true)
        XCTAssertFalse(fixture.model.sendingTestPush)
        XCTAssertNil(fixture.model.recentConfirmedTest)
    }

    @MainActor func testFailedWatchTestDoesNotEnableConfirmation() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        await fixture.backend.setStatus(ParentStatus(paired: true, watchPushRegistered: true, configuration: MonitoringConfiguration()))
        await fixture.model.refreshParent()
        await fixture.backend.setTestRequestFailure(true)
        let sent = await fixture.model.requestParentTest(requiresWatch: true)
        XCTAssertFalse(sent)
        XCTAssertTrue(fixture.model.testPushStatus?.contains("could not be sent") == true)
        XCTAssertFalse(fixture.model.sendingTestPush)
    }

    @MainActor private func eventually(timeout: Duration = .seconds(20), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @MainActor func testMetadataDecodeFailureAndBlockedStartRetainTheException() async throws {
        let fixture = try Fixture(snapshotData: Data("{}".utf8))
        let model = fixture.model
        XCTAssertTrue(model.log.export.contains("metadata_load_failed operation=metadata_decode"))
        XCTAssertTrue(model.log.export.contains("error=decoding_key_not_found path=$.configuration"))
        model.error = nil
        await model.start()
        XCTAssertFalse(model.monitoring)
        XCTAssertTrue(model.log.export.contains("monitoring_start_blocked_storage operation=metadata_decode"))
        XCTAssertTrue(model.error?.contains("Local monitoring data is unavailable") == true)
        // Preserve the original file for investigation; logging must not reset local history or alerts.
        XCTAssertEqual(try Data(contentsOf: fixture.directory.appendingPathComponent("listener-metadata.json")), Data("{}".utf8))
    }
    @MainActor func testMetadataWriteFailureIsRetainedForLaterStartAttempts() async throws {
        let fixture = try Fixture()
        let file = fixture.directory.appendingPathComponent("listener-metadata.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        fixture.model.saveSettings(MonitoringConfiguration())
        XCTAssertTrue(fixture.model.log.export.contains("metadata_write_failed operation=metadata_write"))
        await fixture.model.start()
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertTrue(fixture.model.log.export.contains("monitoring_start_blocked_storage operation=metadata_write"))
    }
    @MainActor func testMissingSafetyAcceptanceHasItsOwnStartDiagnostic() async throws {
        let fixture = try Fixture()
        fixture.model.safetyAccepted = false
        await fixture.model.start()
        XCTAssertTrue(fixture.model.log.export.contains("monitoring_start_blocked_safety"))
        XCTAssertFalse(fixture.model.log.export.contains("monitoring_start_blocked_storage"))
    }
    @MainActor func testCalibrationCannotCreateLiveEpisodesOrAlerts() async throws {
        let fixture = try Fixture()
        await fixture.model.beginCalibration()
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertEqual(fixture.model.calibrationPhase, "background")
        for i in 0..<24 { fixture.audio.emit(AudioLevelSample(timestamp: Date().addingTimeInterval(Double(i) / 4), dbFS: -55)) }
        let measured = await eventually { fixture.model.calibration.background.count == 24 }
        XCTAssertTrue(measured)
        fixture.model.finishCalibrationBackground(); fixture.model.beginCalibrationSample()
        for i in 0..<20 { fixture.audio.emit(AudioLevelSample(timestamp: Date().addingTimeInterval(Double(i) / 4 + 10), dbFS: -10)) }
        let sampled = await eventually { fixture.model.calibration.sample.count == 20 }
        XCTAssertTrue(sampled); fixture.model.finishCalibrationSample()
        XCTAssertNil(fixture.model.snapshot.current); XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        XCTAssertFalse(fixture.model.monitoring); XCTAssertEqual(fixture.model.calibrationPhase, "complete")
        XCTAssertEqual(fixture.model.calibration.recommendedThreshold, -15)
        var config = fixture.model.configuration
        config.absoluteThreshold = try XCTUnwrap(fixture.model.calibration.recommendedThreshold)
        fixture.model.saveSettings(config)
        XCTAssertEqual(fixture.model.threshold, -15)
        XCTAssertEqual(fixture.model.snapshot.configuration.absoluteThreshold, -15)
        XCTAssertNil(fixture.model.snapshot.current); XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
    }
    @MainActor func testUnpairClearsLocalOutboxAndStopsMonitoring() async throws {
        let fixture = try Fixture(pending: true)
        await fixture.model.start(); await fixture.model.removePairing(deleteDevice: false)
        let removed = await fixture.backend.removedPair
        XCTAssertTrue(removed); XCTAssertFalse(fixture.model.paired); XCTAssertFalse(fixture.model.monitoring)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty); XCTAssertTrue(fixture.model.snapshot.history.isEmpty)
        XCTAssertEqual(fixture.model.role, .listener)
    }
    @MainActor func testDeletionReturnsToRoleSelection() async throws {
        let fixture = try Fixture(pending: true)
        await fixture.model.removePairing(deleteDevice: true)
        let deleted = await fixture.backend.deletedDevice
        XCTAssertTrue(deleted); XCTAssertNil(fixture.model.role); XCTAssertFalse(fixture.model.paired)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
    }
    @MainActor func testRevokedPairingStopsListenerAndClearsQueuedHistory() async throws {
        let fixture = try Fixture(pending: true)
        await fixture.model.start()
        await fixture.backend.setStatus(ParentStatus(paired: false, configuration: MonitoringConfiguration()))
        await fixture.model.tick()
        let revoked = await eventually { !fixture.model.paired }
        XCTAssertTrue(revoked)
        XCTAssertFalse(fixture.model.monitoring); XCTAssertFalse(fixture.model.paired)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        var config = fixture.model.configuration; config.alertDuration = 30
        fixture.model.saveSettings(config)
        fixture.time.now = fixture.time.now.addingTimeInterval(20)
        await fixture.model.tick()
        XCTAssertEqual(fixture.model.configuration.alertDuration, 30)
    }
    @MainActor func testSuspendedPairingRefreshDoesNotDelayQueuedAlert() async throws {
        let fixture = try Fixture(pending: true)
        let gate = RequestGate(); await fixture.backend.setStatusGate(gate)
        await fixture.model.tick()
        let sent = await fixture.backend.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        await gate.open()
    }
    @MainActor func testParentDistinguishesConnectionStatesAndSettingsAcknowledgement() async throws {
        let fixture = try Fixture(); fixture.model.selectRole(.parent)
        var status = ParentStatus(paired: true, lastHeartbeat: fixture.time.now, monitoring: false, configuration: MonitoringConfiguration())
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertEqual(fixture.model.nurseryConnection, "Stopped")
        status.monitoring = true; status.listenerConfiguration = MonitoringConfiguration()
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        fixture.time.now = fixture.time.now.addingTimeInterval(151); fixture.model.now = fixture.time.now
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertEqual(fixture.model.nurseryConnection, "Connection lost"); XCTAssertFalse(fixture.model.parentOnline)
        XCTAssertEqual(fixture.model.settingsSyncStatus, "Waiting for Listener")
    }

    @MainActor func testLocalWarningDefaultsOffWhileServerAlertsRemainEnabled() async throws {
        let fixture = try Fixture()
        await fixture.backend.setStatus(ParentStatus(paired: true, connectionAlertsEnabled: true,
            monitoring: true, configuration: MonitoringConfiguration()))
        fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        XCTAssertFalse(fixture.model.localConnectionWarningEnabled)
        XCTAssertEqual(fixture.model.parentStatus?.connectionAlertsEnabled, true)
        XCTAssertNil(fixture.model.parentConnectionDeadline)
        XCTAssertFalse(fixture.notifications.connectionDeadlines.contains { $0 != nil })
        let handler = try XCTUnwrap(fixture.model.watch.onCommand)
        let snapshot = await handler(WatchCommand(kind: .refresh))
        XCTAssertEqual(snapshot.localConnectionWarningEnabled, false)
        XCTAssertNil(snapshot.localConnectionDeadline)
        await fixture.model.setConnectionAlerts(false)
        await fixture.model.setConnectionAlerts(true)
        XCTAssertFalse(fixture.model.localConnectionWarningEnabled)
        XCTAssertNil(fixture.model.parentConnectionDeadline)
    }

    @MainActor func testConnectionAlertDelaySavesWholeMinutesOnly() async throws {
        let fixture = try Fixture()
        await fixture.backend.setStatus(ParentStatus(paired: true, connectionAlertsEnabled: true,
            monitoring: true, configuration: MonitoringConfiguration()))
        fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        XCTAssertNil(fixture.model.parentStatus?.connectionAlertDelay)
        // A server that does not report a delay cannot change it: no slider.
        XCTAssertNil(fixture.model.adjustableConnectionAlertDelay)
        await fixture.model.setConnectionAlertDelay(420)
        XCTAssertEqual(fixture.model.parentStatus?.connectionAlertDelay, 420)
        XCTAssertEqual(fixture.model.adjustableConnectionAlertDelay, 420)
        for invalid in [0.0, 30, 90, 1260] { await fixture.model.setConnectionAlertDelay(invalid) }
        let sent = await fixture.backend.connectionAlertDelays
        XCTAssertEqual(sent, [420])
        XCTAssertEqual(fixture.model.parentStatus?.connectionAlertsEnabled, true)
        // Alerts off hides the slider, keeping the saved delay.
        await fixture.model.setConnectionAlerts(false)
        XCTAssertEqual(fixture.model.parentStatus?.connectionAlertsEnabled, false)
        XCTAssertNil(fixture.model.adjustableConnectionAlertDelay)
    }

    @MainActor func testOverlappingConnectionAlertDelaySavesKeepTheLatestChoice() async throws {
        let fixture = try Fixture()
        await fixture.backend.setStatus(ParentStatus(paired: true, connectionAlertsEnabled: true,
            connectionAlertDelay: 180, monitoring: true, configuration: MonitoringConfiguration()))
        fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        let gate = RequestGate()
        await fixture.backend.setConnectionAlertDelayGate(gate)
        let first = Task { await fixture.model.setConnectionAlertDelay(300) }
        let started = await eventually { await fixture.backend.connectionAlertDelays == [300] }
        XCTAssertTrue(started)
        // A second choice while the first save runs is queued, not dropped.
        await fixture.model.setConnectionAlertDelay(600)
        await fixture.model.setConnectionAlertDelay(900)
        await gate.open(); await first.value
        let sent = await fixture.backend.connectionAlertDelays
        XCTAssertEqual(sent, [300, 900])
        XCTAssertEqual(fixture.model.parentStatus?.connectionAlertDelay, 900)
        XCTAssertFalse(fixture.model.changingConnectionAlerts)
    }

    func testSliderKeepsLatestStopUntilEverySaveEnds() {
        var tracker = SliderSaveTracker()
        tracker.begin(4); tracker.begin(6)
        tracker.end()
        XCTAssertEqual(tracker.index, 6, "A save finishing while another runs must not snap the thumb back")
        tracker.end()
        XCTAssertNil(tracker.index)
        tracker.begin(2); tracker.end()
        XCTAssertNil(tracker.index)
        tracker.end()
        tracker.begin(3)
        XCTAssertEqual(tracker.index, 3, "An extra end must not leave a later save unshown")
    }

    @MainActor func testUpgradeClearsLegacyLocalWarningWithoutOptIn() async throws {
        let deadline = Date().addingTimeInterval(180)
        let fixture = try Fixture(configureDefaults: { defaults, parent in
            defaults.set("parent", forKey: "role")
            defaults.set(true, forKey: "paired|https://monitor.test|parent")
            defaults.set(deadline, forKey: "parentConnectionWarningDeadline")
            defaults.set(deadline, forKey: "parentConnectionWarningScheduledDeadline")
            defaults.set("https://monitor.test|\(parent.deviceId.uuidString)", forKey: "parentConnectionWarningScope")
        })
        XCTAssertFalse(fixture.model.localConnectionWarningEnabled)
        XCTAssertNil(fixture.model.parentConnectionDeadline)
        let cancelled = await eventually { !fixture.notifications.connectionDeadlines.isEmpty }
        XCTAssertTrue(cancelled)
        XCTAssertNil(fixture.notifications.scheduledConnectionDeadline)
        XCTAssertNil(fixture.defaults.object(forKey: "parentConnectionWarningDeadline"))
        XCTAssertNil(fixture.defaults.object(forKey: "parentConnectionWarningScheduledDeadline"))
        let handler = try XCTUnwrap(fixture.model.watch.onCommand)
        let snapshot = await handler(WatchCommand(kind: .refresh))
        XCTAssertNil(snapshot.localConnectionDeadline)
    }

    @MainActor func testLocalOptInRequiresSuccessfulCheckAndOptOutCancelsOfflineOnPhoneAndWatch() async throws {
        let fixture = try Fixture()
        await fixture.backend.setStatus(ParentStatus(paired: true, connectionAlertsEnabled: true,
            monitoring: true, configuration: MonitoringConfiguration()))
        fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        await fixture.backend.setStatusFailure(true)
        fixture.model.setLocalConnectionWarning(true)
        await fixture.model.refreshParent()
        XCTAssertTrue(fixture.defaults.bool(forKey: "localConnectionWarningEnabled"))
        XCTAssertNil(fixture.model.parentConnectionDeadline, "Cached healthy status cannot arm the warning")
        await fixture.backend.setStatusFailure(false); await fixture.model.refreshParent()
        let armed = await eventually { fixture.notifications.scheduledConnectionDeadline != nil }
        XCTAssertTrue(armed)
        let handler = try XCTUnwrap(fixture.model.watch.onCommand)
        let enabled = await handler(WatchCommand(kind: .refresh))
        XCTAssertNotNil(enabled.localConnectionDeadline)
        fixture.connectivity.available = false
        await fixture.backend.setStatusFailure(true)
        fixture.model.setLocalConnectionWarning(false)
        let cancelled = await eventually { fixture.notifications.scheduledConnectionDeadline == nil }
        XCTAssertTrue(cancelled)
        XCTAssertFalse(fixture.defaults.bool(forKey: "localConnectionWarningEnabled"))
        let disabled = await handler(WatchCommand(kind: .refresh))
        XCTAssertEqual(disabled.localConnectionWarningEnabled, false)
        XCTAssertNil(disabled.localConnectionDeadline)
        let serverChanges = await fixture.backend.connectionAlertPreferences
        XCTAssertTrue(serverChanges.isEmpty, "Local preferences must not change server alerts")
    }

    @MainActor func testLocalOptOutWinsOverPendingSchedulingAndStatusResponse() async throws {
        let fixture = try Fixture(localWarnings: true)
        XCTAssertTrue(fixture.notifications.connectionDeadlines.isEmpty, "A fresh Listener has no OS warning to cancel")
        let scheduleGate = RequestGate(); fixture.notifications.connectionWarningGate = scheduleGate
        await fixture.backend.setStatus(ParentStatus(paired: true, monitoring: true, configuration: MonitoringConfiguration()))
        fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        let scheduling = await eventually { fixture.notifications.connectionDeadlines.contains { $0 != nil } }
        XCTAssertTrue(scheduling)
        let statusGate = RequestGate(); await fixture.backend.setStatusGate(statusGate)
        let calls = await fixture.backend.statusCalls
        let refresh = Task { await fixture.model.refreshParent() }
        let waiting = await eventually { await fixture.backend.statusCalls > calls }
        XCTAssertTrue(waiting)
        fixture.model.setLocalConnectionWarning(false)
        await statusGate.open(); await refresh.value
        await scheduleGate.open()
        let cancelled = await eventually {
            fixture.notifications.connectionDeadlines.last == .some(nil) && fixture.notifications.scheduledConnectionDeadline == nil
        }
        XCTAssertTrue(cancelled)
        XCTAssertNil(fixture.model.parentConnectionDeadline)
    }

    @MainActor func testKeepScreenAwakeDefaultsOffAndPersistsOnlyForParentMode() async throws {
        let fixture = try Fixture()
        XCTAssertFalse(fixture.model.keepScreenAwake)
        XCTAssertFalse(fixture.model.shouldKeepScreenAwake)
        fixture.model.setKeepScreenAwake(true)
        XCTAssertTrue(fixture.defaults.bool(forKey: "keepScreenAwake"))
        XCTAssertFalse(fixture.model.shouldKeepScreenAwake, "Listener retains normal screen locking")
        fixture.model.selectRole(.parent)
        XCTAssertTrue(fixture.model.shouldKeepScreenAwake)
        let restored = AppModel(defaults: fixture.defaults, metadataStore: try MetadataStore(directory: fixture.directory),
            log: DiagnosticLog(directory: fixture.directory), audio: Audio(), connectivity: fixture.connectivity,
            notifications: Notifications(), keychain: Credentials(listener: fixture.listener, parent: fixture.parent),
            makeClient: { _, _ in fixture.backend }, automaticallyStart: false)
        XCTAssertTrue(restored.keepScreenAwake)
        XCTAssertTrue(restored.shouldKeepScreenAwake)
        restored.setKeepScreenAwake(false)
        XCTAssertFalse(restored.shouldKeepScreenAwake)
        XCTAssertFalse(fixture.defaults.bool(forKey: "keepScreenAwake"))
        fixture.model.selectRole(.listener)
        XCTAssertFalse(fixture.model.shouldKeepScreenAwake)
    }

    @MainActor func testLocalConnectionWarningSurvivesBothDevicesLosingInternetAndOnlySuccessRenewsIt() async throws {
        let fixture = try Fixture(localWarnings: true)
        let status = ParentStatus(paired: true, connectionAlertsEnabled: true, lastHeartbeat: fixture.time.now,
                                  monitoring: true, configuration: MonitoringConfiguration())
        await fixture.backend.setStatus(status); fixture.model.selectRole(.parent)
        await fixture.model.refreshParent()
        let deadline = fixture.time.now.addingTimeInterval(180)
        let armed = await eventually { fixture.notifications.scheduledConnectionDeadline == deadline }
        XCTAssertTrue(armed)
        fixture.connectivity.available = false
        fixture.time.now = fixture.time.now.addingTimeInterval(181)
        await fixture.model.tick()
        XCTAssertEqual(fixture.notifications.scheduledConnectionDeadline, deadline)
        fixture.connectivity.available = true
        await fixture.backend.setStatusFailure(true); await fixture.model.refreshParent()
        XCTAssertEqual(fixture.model.parentConnectionDeadline, deadline)
        XCTAssertEqual(fixture.notifications.scheduledConnectionDeadline, deadline)
        await fixture.backend.setStatusFailure(false); await fixture.model.refreshParent()
        let renewed = fixture.time.now.addingTimeInterval(180)
        let recovered = await eventually { fixture.notifications.scheduledConnectionDeadline == renewed }
        XCTAssertTrue(recovered)
    }

    @MainActor func testSuspendedStatusRequestDoesNotDelayLocalConnectionWarning() async throws {
        let fixture = try Fixture(localWarnings: true)
        await fixture.backend.setStatus(ParentStatus(paired: true, monitoring: true, configuration: MonitoringConfiguration()))
        fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        let deadline = try XCTUnwrap(fixture.model.parentConnectionDeadline)
        let gate = RequestGate(); await fixture.backend.setStatusGate(gate)
        let calls = await fixture.backend.statusCalls
        let refresh = Task { await fixture.model.refreshParent() }
        let waiting = await eventually { await fixture.backend.statusCalls > calls }
        XCTAssertTrue(waiting)
        fixture.time.now = deadline.addingTimeInterval(1)
        XCTAssertEqual(fixture.model.parentConnectionDeadline, deadline)
        await fixture.backend.setStatusFailure(true); await gate.open(); await refresh.value
        XCTAssertEqual(fixture.model.parentConnectionDeadline, deadline)
    }

    @MainActor func testLocalWarningIsIndependentOfServerAlertsAndCrySnoozeAndCancelsForStopAndUnpair() async throws {
        let fixture = try Fixture(localWarnings: true)
        var status = ParentStatus(paired: true, connectionAlertsEnabled: true,
                                  alertsMutedUntil: fixture.time.now.addingTimeInterval(900),
                                  monitoring: true, configuration: MonitoringConfiguration())
        await fixture.backend.setStatus(status); fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        XCTAssertNotNil(fixture.model.parentConnectionDeadline)
        status.monitoring = false
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        let stopped = await eventually { fixture.notifications.scheduledConnectionDeadline == nil }
        XCTAssertTrue(stopped); XCTAssertNil(fixture.model.parentConnectionDeadline)
        status.monitoring = true; status.connectionAlertsEnabled = false
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNotNil(fixture.model.parentConnectionDeadline)
        await fixture.model.setConnectionAlerts(true)
        await fixture.model.setConnectionAlerts(false)
        XCTAssertNotNil(fixture.model.parentConnectionDeadline)
        fixture.model.setLocalConnectionWarning(false)
        let disabled = await eventually { fixture.notifications.scheduledConnectionDeadline == nil }
        XCTAssertTrue(disabled); XCTAssertNil(fixture.model.parentConnectionDeadline)
        fixture.model.setLocalConnectionWarning(true)
        await fixture.backend.setStatus(status); await fixture.model.refreshParent()
        XCTAssertNotNil(fixture.model.parentConnectionDeadline)
        await fixture.model.removePairing(deleteDevice: false)
        let unpaired = await eventually { fixture.notifications.scheduledConnectionDeadline == nil }
        XCTAssertTrue(unpaired); XCTAssertNil(fixture.model.parentConnectionDeadline)
    }

    @MainActor func testLateLocalWarningScheduleCannotUndoRoleChangeCancellation() async throws {
        let fixture = try Fixture(localWarnings: true)
        XCTAssertTrue(fixture.notifications.connectionDeadlines.isEmpty, "A fresh Listener has no OS warning to cancel")
        let gate = RequestGate(); fixture.notifications.connectionWarningGate = gate
        await fixture.backend.setStatus(ParentStatus(paired: true, monitoring: true, configuration: MonitoringConfiguration()))
        fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        let requested = await eventually { fixture.notifications.connectionDeadlines.contains { $0 != nil } }
        XCTAssertTrue(requested)
        fixture.model.selectRole(.listener)
        await gate.open()
        let cancelled = await eventually { fixture.notifications.connectionDeadlines.count >= 2 && fixture.notifications.scheduledConnectionDeadline == nil }
        XCTAssertTrue(cancelled)
        XCTAssertNil(fixture.model.parentConnectionDeadline)
    }

    @MainActor func testLocalWarningSchedulingFailureIsVisibleAndCanRecover() async throws {
        let fixture = try Fixture(localWarnings: true); fixture.notifications.connectionWarningFails = true
        await fixture.backend.setStatus(ParentStatus(paired: true, monitoring: true, configuration: MonitoringConfiguration()))
        fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        let failed = await eventually { fixture.model.parentConnectionWarningError != nil }
        XCTAssertTrue(failed)
        fixture.notifications.connectionWarningFails = false
        fixture.time.now = fixture.time.now.addingTimeInterval(15)
        await fixture.model.refreshParent()
        let recovered = await eventually { fixture.model.parentConnectionWarningError == nil && fixture.notifications.scheduledConnectionDeadline != nil }
        XCTAssertTrue(recovered)
    }

    @MainActor func testRelaunchRetainsWarningDeadlineWithoutRenewingIt() async throws {
        let fixture = try Fixture(localWarnings: true)
        await fixture.backend.setStatus(ParentStatus(paired: true, monitoring: true, configuration: MonitoringConfiguration()))
        fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        let deadline = try XCTUnwrap(fixture.model.parentConnectionDeadline)
        let scheduled = await eventually { fixture.notifications.scheduledConnectionDeadline == deadline }
        XCTAssertTrue(scheduled)
        fixture.time.now = deadline.addingTimeInterval(1)
        let restoredNotifications = Notifications()
        let restored = AppModel(defaults: fixture.defaults, metadataStore: try MetadataStore(directory: fixture.directory),
            log: DiagnosticLog(directory: fixture.directory), audio: Audio(), connectivity: fixture.connectivity,
            notifications: restoredNotifications, keychain: Credentials(listener: fixture.listener, parent: fixture.parent),
            makeClient: { _, _ in fixture.backend }, currentTime: { fixture.time.now }, automaticallyStart: false)
        XCTAssertEqual(restored.parentConnectionDeadline, deadline)
        await fixture.backend.setStatusFailure(true); await restored.refreshParent()
        XCTAssertEqual(restored.parentConnectionDeadline, deadline)
        XCTAssertTrue(restoredNotifications.connectionDeadlines.isEmpty, "Do not replay an already delivered deadline on relaunch")
    }

    @MainActor func testWatchReceivesOriginalDeadlineWhenParentServerChecksFail() async throws {
        let fixture = try Fixture(localWarnings: true)
        await fixture.backend.setStatus(ParentStatus(paired: true, monitoring: true, configuration: MonitoringConfiguration()))
        fixture.model.selectRole(.parent); await fixture.model.refreshParent()
        let deadline = try XCTUnwrap(fixture.model.parentConnectionDeadline)
        let handler = try XCTUnwrap(fixture.model.watch.onCommand)
        fixture.time.now = fixture.time.now.addingTimeInterval(120)
        await fixture.backend.setStatusFailure(true)
        let failed = await handler(WatchCommand(kind: .refresh))
        XCTAssertFalse(failed.statusAvailable)
        XCTAssertEqual(failed.localConnectionDeadline, deadline, "A new Bluetooth snapshot must not renew an unverified server check")
        fixture.model.selectRole(.listener)
        let changed = await handler(WatchCommand(kind: .refresh))
        XCTAssertNil(changed.localConnectionDeadline)
    }

    @MainActor func testLocalWarningNotificationIsTimeSensitiveOnPhoneAndWatchWithoutCryActions() throws {
        let now = Date()
        for watch in [false, true] {
            let request = ConnectionWarningNotification.request(deadline: now.addingTimeInterval(180), now: now, watch: watch)
            XCTAssertEqual(request.identifier, ConnectionWarningNotification.identifier)
            XCTAssertEqual((request.trigger as? UNTimeIntervalNotificationTrigger)?.timeInterval, 180)
            XCTAssertFalse(try XCTUnwrap(request.trigger).repeats)
            XCTAssertNotNil(request.content.sound)
            XCTAssertEqual(request.content.interruptionLevel, .timeSensitive)
            XCTAssertEqual(request.content.categoryIdentifier, "")
            XCTAssertNil(request.content.userInfo["eventId"])
            XCTAssertEqual(request.content.userInfo["localConnectionWarning"] as? Bool, true)
        }
        let expired = ConnectionWarningNotification.request(deadline: now.addingTimeInterval(-1), now: now)
        XCTAssertEqual((expired.trigger as? UNTimeIntervalNotificationTrigger)?.timeInterval, 1)
    }

    func testParentPollTimingUsesServerClockAndBoundsLateRetries() {
        let server = Date(timeIntervalSince1970: 1_000)
        var status = ParentStatus(paired: true, lastHeartbeat: server, serverTime: server.addingTimeInterval(11),
                                  nextHeartbeatExpectedAt: server.addingTimeInterval(15), monitoring: true,
                                  configuration: MonitoringConfiguration())
        XCTAssertEqual(status.refreshDelay(), 4)
        status.serverTime = server.addingTimeInterval(15)
        XCTAssertEqual(status.refreshDelay(), 1)
        status.serverTime = server.addingTimeInterval(29)
        XCTAssertEqual(status.refreshDelay(), 1)
        status.serverTime = server.addingTimeInterval(31)
        XCTAssertEqual(status.refreshDelay(), 15)
        status.serverTime = server.addingTimeInterval(-300)
        XCTAssertEqual(status.refreshDelay(), 15, "Never sleep longer than the normal interval")
        status.serverTime = server; status.monitoring = false
        XCTAssertEqual(status.refreshDelay(), 15)
        status.monitoring = true; status.nextHeartbeatExpectedAt = nil
        XCTAssertEqual(status.refreshDelay(), 15, "Older servers retain the original cadence")
        status.nextHeartbeatExpectedAt = server.addingTimeInterval(15); status.serverTime = nil
        XCTAssertEqual(status.refreshDelay(), 15)
    }

    @MainActor func testParentWaitsUntilExpectedHeartbeatThenPollsEachSecond() async throws {
        let fixture = try Fixture(), start = Date(timeIntervalSince1970: 1_000)
        fixture.time.now = start
        var status = ParentStatus(paired: true, lastHeartbeat: start, serverTime: start,
                                  nextHeartbeatExpectedAt: start.addingTimeInterval(15), monitoring: true,
                                  configuration: MonitoringConfiguration())
        await fixture.backend.setStatus(status)
        fixture.model.selectRole(.parent)
        let ready = await eventually { fixture.model.parentStatus != nil }
        XCTAssertTrue(ready)
        let initialCalls = await fixture.backend.statusCalls
        fixture.time.now = start.addingTimeInterval(14)
        await fixture.model.tick()
        let beforeDue = await fixture.backend.statusCalls
        XCTAssertEqual(beforeDue, initialCalls)
        fixture.time.now = start.addingTimeInterval(15); status.serverTime = fixture.time.now
        await fixture.backend.setStatus(status); await fixture.model.tick()
        let due = await fixture.backend.statusCalls
        XCTAssertEqual(due, initialCalls + 1)
        // At the next one-second check a new heartbeat arrives. Resume waiting.
        fixture.time.now = start.addingTimeInterval(16)
        status.lastHeartbeat = start.addingTimeInterval(15); status.serverTime = fixture.time.now
        status.nextHeartbeatExpectedAt = start.addingTimeInterval(30)
        await fixture.backend.setStatus(status); await fixture.model.tick()
        let newBeat = await fixture.backend.statusCalls
        XCTAssertEqual(newBeat, due + 1)
        fixture.time.now = start.addingTimeInterval(29); await fixture.model.tick()
        let waiting = await fixture.backend.statusCalls
        XCTAssertEqual(waiting, newBeat)
        // Explicit refreshes still bypass the predicted due time.
        await fixture.model.refreshParent()
        let explicit = await fixture.backend.statusCalls
        XCTAssertEqual(explicit, waiting + 1)
    }

    @MainActor func testParentStatusFailureBacksOffAndConcurrentRefreshDoesNotOverlap() async throws {
        let fixture = try Fixture()
        fixture.model.selectRole(.parent)
        let ready = await eventually { fixture.model.parentStatus != nil }
        XCTAssertTrue(ready)
        let gate = RequestGate(); await fixture.backend.setStatusGate(gate)
        let initialCalls = await fixture.backend.statusCalls
        let refresh = Task { await fixture.model.refreshParent() }
        let started = await eventually { await fixture.backend.statusCalls > initialCalls }
        XCTAssertTrue(started)
        let overlappingRefresh = Task { await fixture.model.refreshParent() }
        await Task.yield()
        let overlapping = await fixture.backend.statusCalls
        XCTAssertEqual(overlapping, initialCalls + 1)
        await fixture.backend.setStatusFailure(true); await gate.open(); await refresh.value; await overlappingRefresh.value
        XCTAssertNil(fixture.model.parentStatus)
        let failedCalls = await fixture.backend.statusCalls
        fixture.time.now = fixture.time.now.addingTimeInterval(1); await fixture.model.tick()
        let immediate = await fixture.backend.statusCalls
        XCTAssertEqual(immediate, failedCalls)
        fixture.time.now = fixture.time.now.addingTimeInterval(14); await fixture.model.tick()
        let retried = await fixture.backend.statusCalls
        XCTAssertEqual(retried, failedCalls + 1)
    }

    @MainActor func testStartupRouteRecoveryDoesNotPresentAnError() async throws {
        let fixture = try Fixture()
        let gate = RequestGate()
        fixture.audio.recoveryGate = gate
        let start = Task { await fixture.model.start() }
        let recovering = await eventually { fixture.model.recoveringAudio }
        XCTAssertTrue(recovering)
        XCTAssertTrue(fixture.model.starting)
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertFalse(fixture.model.snapshot.wasMonitoring)
        XCTAssertNil(fixture.model.error)
        XCTAssertFalse(fixture.model.needsRestart)
        await fixture.model.foreground()
        XCTAssertNil(fixture.model.error)
        await gate.open()
        await start.value
        XCTAssertTrue(fixture.model.monitoring)
        XCTAssertTrue(fixture.model.snapshot.wasMonitoring)
        XCTAssertFalse(fixture.model.recoveringAudio)
        XCTAssertNil(fixture.model.error)
    }
    @MainActor func testInterruptionRecoveryStaysInlineAndCanBeStopped() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        fixture.audio.onStatus?(.recovering("Audio interrupted. Waiting for microphone…"))
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertTrue(fixture.model.recoveringAudio)
        XCTAssertFalse(fixture.model.snapshot.wasMonitoring)
        XCTAssertNil(fixture.model.error)
        await fixture.model.foreground()
        await fixture.model.start()
        XCTAssertNil(fixture.model.error)
        XCTAssertEqual(fixture.audio.starts, 1)
        fixture.model.stop()
        XCTAssertFalse(fixture.model.recoveringAudio)
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertEqual(fixture.model.audioStatus, "Stopped")
    }
    @MainActor func testFailedRecoveryStillRequiresAttention() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        fixture.audio.onStatus?(.recovering("Recovering microphone…"))
        let message = "Microphone unavailable. Open the app to restart monitoring."
        fixture.audio.onStatus?(.failed(message))
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertFalse(fixture.model.recoveringAudio)
        XCTAssertFalse(fixture.model.snapshot.wasMonitoring)
        XCTAssertTrue(fixture.model.needsRestart)
        XCTAssertEqual(fixture.model.error, message)
        // An explicit retry still recovers from the failure.
        await fixture.model.start()
        XCTAssertTrue(fixture.model.monitoring)
        XCTAssertFalse(fixture.model.needsRestart)
        XCTAssertNil(fixture.model.error)
    }
    @MainActor func testDeniedPermissionAndStartupFailureStillPresentErrors() async throws {
        let fixture = try Fixture()
        fixture.audio.permissionGranted = false
        await fixture.model.start()
        XCTAssertTrue(fixture.model.error?.contains("Microphone permission denied") == true)
        XCTAssertFalse(fixture.model.monitoring)
        XCTAssertEqual(fixture.audio.starts, 0)
        fixture.audio.permissionGranted = true
        fixture.audio.startFailure = URLError(.unknown)
        await fixture.model.start()
        XCTAssertEqual(fixture.model.error, URLError(.unknown).localizedDescription)
        XCTAssertFalse(fixture.model.monitoring)
    }

    @MainActor func testWatchdogStopsCaptureWhileNetworkRequestIsSuspended() async throws {
        let fixture = try Fixture(automaticallyStart: true)
        let gate = RequestGate()
        await fixture.backend.configure(heartbeatGate: gate)
        await fixture.model.start()
        XCTAssertTrue(fixture.model.monitoring)
        let started = await eventually { await fixture.backend.beats.count == 1 }
        XCTAssertTrue(started)
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        let stopped = await eventually { !fixture.model.monitoring }
        // The request remains blocked until after these watchdog assertions.
        XCTAssertTrue(stopped)
        XCTAssertTrue(fixture.model.needsRestart)
        XCTAssertTrue(fixture.model.error?.contains("samples stopped arriving") == true)
        XCTAssertEqual(fixture.model.now, fixture.time.now)
        await gate.open()
    }
    @MainActor func testMicrophoneStallDoesNotReportAStopThatWouldRetireAlerts() async throws {
        let fixture = try Fixture(automaticallyStart: true)
        await fixture.model.start()
        let reported = await eventually { await fixture.backend.monitoringRequests.count == 1 }
        XCTAssertTrue(reported)
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        let stopped = await eventually { !fixture.model.monitoring }
        XCTAssertTrue(stopped)
        XCTAssertTrue(fixture.model.needsRestart)
        try await Task.sleep(for: .seconds(2))
        let requests = await fixture.backend.monitoringRequests
        XCTAssertEqual(requests.map(\.0), [true], "Only the person's Start is reported; the stall is not a Stop")
    }
    @MainActor func testUnexpectedMicrophoneFailureSendsOnePersistentStopAlertUntilRestart() async throws {
        let fixture = try Fixture()
        await fixture.model.start(); await fixture.model.tick()
        fixture.audio.onStatus?(.recovering("Recovering microphone…"))
        fixture.audio.onStatus?(.failed("Microphone unavailable. Open the app to restart monitoring."))
        let sent = await eventually { await fixture.backend.sent.contains { $0.isMonitoringFailure } }
        XCTAssertTrue(sent)
        let uploads = await fixture.backend.sent
        let alert = try XCTUnwrap(uploads.first { $0.isMonitoringFailure })
        XCTAssertEqual(alert.type, "monitoring_failed"); XCTAssertFalse(alert.isRepeat); XCTAssertNil(alert.isTest)
        XCTAssertEqual(alert.cryStartedAt, alert.createdAt); XCTAssertEqual(alert.durationSeconds, 0)
        fixture.audio.onStatus?(.failed("Microphone unavailable. Open the app to restart monitoring."))
        await fixture.model.tick()
        var failures = await fixture.backend.sent.filter(\.isMonitoringFailure)
        XCTAssertEqual(failures.count, 1, "One episode per unexpected stop")
        XCTAssertTrue(fixture.model.log.export.contains("monitoring_failure_alert_queued"))
        // Restarting ends the episode (the server resolves it from the monitoring heartbeat).
        await fixture.model.start()
        XCTAssertTrue(fixture.model.monitoring)
        fixture.audio.onStatus?(.failed("Microphone unavailable. Open the app to restart monitoring."))
        let again = await eventually { await fixture.backend.sent.filter(\.isMonitoringFailure).count == 2 }
        XCTAssertTrue(again, "A new stop after a restart is a new episode")
        failures = await fixture.backend.sent.filter(\.isMonitoringFailure)
        XCTAssertNotEqual(failures[0].episodeId, failures[1].episodeId)
        fixture.model.stop()
    }
    @MainActor func testPersonStopPauseAndStandbyFailureSendNoStopAlert() async throws {
        let fixture = try Fixture()
        await fixture.model.start(); await fixture.model.tick()
        fixture.model.stop(); await fixture.model.tick()
        await fixture.model.start(); await fixture.model.tick()
        fixture.model.pauseMonitoring()
        fixture.audio.onStatus?(.recovering("Audio interrupted"))
        fixture.audio.onStatus?(.failed("Microphone unavailable"))
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        await fixture.model.tick()
        try await Task.sleep(for: .milliseconds(300))
        let failures = await fixture.backend.sent.filter(\.isMonitoringFailure)
        XCTAssertTrue(failures.isEmpty)
        fixture.model.stop()
    }
    @MainActor func testMicrophoneStallSendsStopAlertWithoutReportingAStop() async throws {
        let fixture = try Fixture(automaticallyStart: true)
        await fixture.model.start()
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        let sent = await eventually { await fixture.backend.sent.contains { $0.isMonitoringFailure } }
        XCTAssertTrue(sent)
        let requests = await fixture.backend.monitoringRequests
        XCTAssertFalse(requests.contains { !$0.0 }, "The stall must not report a Stop that would retire alerts")
    }
    @MainActor func testSwitchingListenerToParentStillReportsThePersonsStop() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        await fixture.model.tick()
        var requests = await fixture.backend.monitoringRequests
        XCTAssertEqual(requests.map(\.0), [true])
        fixture.model.selectRole(.parent)
        let reported = await eventually { await fixture.backend.monitoringRequests.count == 2 }
        XCTAssertTrue(reported)
        requests = await fixture.backend.monitoringRequests
        XCTAssertEqual(requests.last?.0, false, "The Stop must reach the server before the Listener state is reset")
        // Once sent, a later relaunch as Listener must not replay it.
        let sent = await eventually { !fixture.defaults.dictionaryRepresentation().keys.contains { $0.hasSuffix("|localMonitoringReport") } }
        XCTAssertTrue(sent)
    }
    @MainActor func testRelaunchAfterTerminationDoesNotReportAStopButResendsAnUnsentLocalAction() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        await fixture.model.tick()
        var requests = await fixture.backend.monitoringRequests
        XCTAssertEqual(requests.map(\.0), [true])
        func relaunch() throws -> AppModel {
            AppModel(defaults: fixture.defaults, metadataStore: try MetadataStore(directory: fixture.directory),
                     log: DiagnosticLog(directory: fixture.directory), audio: Audio(), liveSound: LiveSound(), connectivity: fixture.connectivity,
                     notifications: Notifications(), keychain: Credentials(listener: fixture.listener, parent: fixture.parent),
                     makeClient: { _, _ in fixture.backend }, currentTime: { fixture.time.now }, automaticallyStart: false)
        }
        // Terminated while monitoring: the relaunch must leave outstanding alerts and reminders alone.
        let restored = try relaunch()
        XCTAssertTrue(restored.needsRestart)
        await restored.tick()
        requests = await fixture.backend.monitoringRequests
        XCTAssertEqual(requests.map(\.0), [true])
        // A person's Stop that was never sent is replayed with its original identity.
        await fixture.backend.setMonitoringFailure(true)
        restored.stop()
        await restored.tick()
        requests = await fixture.backend.monitoringRequests
        let stop = try XCTUnwrap(requests.last)
        XCTAssertFalse(stop.0)
        await fixture.backend.setMonitoringFailure(false)
        let again = try relaunch()
        await again.tick()
        requests = await fixture.backend.monitoringRequests
        XCTAssertEqual(requests.last?.0, false)
        XCTAssertEqual(requests.last?.1, stop.1, "Retry the same request so the server stays idempotent")
        let before = requests.count
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        await again.tick()
        requests = await fixture.backend.monitoringRequests
        XCTAssertEqual(requests.count, before, "A delivered report is not resent")
    }
    @MainActor func testFailedLocalStartDoesNotReportAStop() async throws {
        let fixture = try Fixture()
        fixture.audio.startFailure = URLError(.unknown)
        await fixture.model.start()
        XCTAssertFalse(fixture.model.monitoring)
        await fixture.model.tick()
        let reported = await eventually(timeout: .milliseconds(500)) { await !fixture.backend.monitoringRequests.isEmpty }
        XCTAssertFalse(reported, "A Stop here would retire alerts the Listener never stopped watching")
    }
    @MainActor func testEndedPairingDiscardsUnsentMonitoringReport() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        await fixture.backend.setMonitoringFailure(true)
        await fixture.backend.setStatus(ParentStatus(paired: false, configuration: MonitoringConfiguration()))
        await fixture.model.tick()
        let unpaired = await eventually { !fixture.model.paired }
        XCTAssertTrue(unpaired)
        XCTAssertFalse(fixture.model.monitoring)
        await fixture.backend.setMonitoringFailure(false)
        let attempts = await fixture.backend.monitoringRequests.count
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        await fixture.model.tick()
        let requests = await fixture.backend.monitoringRequests
        XCTAssertEqual(requests.count, attempts, "Never retry the old pairing's report")
        XCTAssertNil(fixture.defaults.string(forKey: "paired|https://monitor.test|listener|localMonitoringReport"))
    }
    @MainActor func testClippedMicrophoneLevelsCountAsLoudestSoundInsteadOfBeingDropped() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        fixture.time.now = fixture.time.now.addingTimeInterval(0.25)
        fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: 3))
        let received = await eventually { fixture.model.currentDBFS == 0 }
        XCTAssertTrue(received)
        XCTAssertEqual(fixture.model.meter.last, 0)
    }
    @MainActor func testSettingsFailureDoesNotPreventPendingAlertDeliveryAndRemainsDirty() async throws {
        let fixture = try Fixture(pending: true)
        await fixture.backend.configure(settingsFail: true)
        fixture.model.saveSettings(MonitoringConfiguration())
        await fixture.model.tick()
        let attempted = await eventually { await fixture.backend.settingsCalls == 1 }
        XCTAssertTrue(attempted)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        XCTAssertTrue(fixture.defaults.bool(forKey: "settingsDirty"))
        let sent = await fixture.backend.sent
        XCTAssertEqual(sent.count, 1)
        // The failed configuration is retried and cleared only after success.
        await fixture.backend.configure()
        let synced = await eventually {
            await fixture.model.tick()
            return !fixture.defaults.bool(forKey: "settingsDirty")
        }
        XCTAssertTrue(synced)
    }
    @MainActor func testSuspendedSettingsUploadDoesNotDelayAlertDelivery() async throws {
        let fixture = try Fixture(pending: true)
        let gate = RequestGate()
        await fixture.backend.configure(settingsGate: gate)
        fixture.model.saveSettings(MonitoringConfiguration())
        await fixture.model.tick()
        let attempted = await eventually { await fixture.backend.settingsCalls == 1 }
        XCTAssertTrue(attempted)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        XCTAssertTrue(fixture.defaults.bool(forKey: "settingsDirty"))
        await gate.open()
        let synced = await eventually { !fixture.defaults.bool(forKey: "settingsDirty") }
        XCTAssertTrue(synced)
    }
    @MainActor func testRoleChangeSendsStoppedListenerHeartbeatAfterInFlightActiveHeartbeat() async throws {
        let fixture = try Fixture()
        let gate = RequestGate()
        await fixture.backend.configure(heartbeatGate: gate)
        await fixture.model.start()
        let request = Task { await fixture.model.tick() }
        let started = await eventually { await fixture.backend.beats.count == 1 }
        XCTAssertTrue(started)
        fixture.model.selectRole(.parent)
        XCTAssertEqual(fixture.model.role, .parent)
        XCTAssertFalse(fixture.model.monitoring)
        await gate.open()
        await request.value
        let stopped = await eventually { await fixture.backend.beats.count == 2 }
        XCTAssertTrue(stopped)
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.map(\.monitoring), [true, false])
        XCTAssertEqual(beats.map(\.listenerId), [fixture.listener.deviceId, fixture.listener.deviceId])
        XCTAssertEqual(beats.last?.state, .quiet)
    }
    @MainActor func testParentSavingSettingsUploadsWithoutWaitingForTheNetworkLoop() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        var config = MonitoringConfiguration(); config.alertDuration = 45
        fixture.model.saveSettings(config)
        // No tick() call: the edit itself starts the upload.
        let synced = await eventually { await fixture.backend.settingsCalls == 1 && !fixture.defaults.bool(forKey: "settingsDirty") }
        XCTAssertTrue(synced)
        let uploaded = await fixture.backend.uploadedSettings
        XCTAssertEqual(uploaded, [config])
    }
    @MainActor func testEditDuringSettingsUploadIsSentWhenTheUploadFinishes() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        let gate = RequestGate()
        await fixture.backend.configure(settingsGate: gate)
        var first = MonitoringConfiguration(); first.alertDuration = 45
        fixture.model.saveSettings(first)
        let started = await eventually { await fixture.backend.settingsCalls == 1 }
        XCTAssertTrue(started)
        var second = first; second.snoozeDuration = 300
        fixture.model.saveSettings(second)
        await gate.open()
        let resent = await eventually { await fixture.backend.uploadedSettings == [first, second] && !fixture.defaults.bool(forKey: "settingsDirty") }
        XCTAssertTrue(resent, "The newer edit must go out without waiting for a network loop pass")
    }
    @MainActor func testParentPollsQuicklyUntilListenerConfirmsSettings() async throws {
        let fixture = try Fixture()
        fixture.model.role = .parent; fixture.model.paired = true
        var config = MonitoringConfiguration(); config.alertDuration = 45
        await fixture.backend.setStatus(ParentStatus(paired: true, listenerConfiguration: MonitoringConfiguration(), monitoring: false, configuration: config))
        fixture.model.saveSettings(config)
        let synced = await eventually { !fixture.defaults.bool(forKey: "settingsDirty") }
        XCTAssertTrue(synced)
        await fixture.model.tick()
        var calls = await fixture.backend.statusCalls
        XCTAssertEqual(calls, 1)
        // Unconfirmed: the next refresh comes 2 s later instead of 15 s.
        fixture.time.now = fixture.time.now.addingTimeInterval(2.1)
        await fixture.model.tick()
        calls = await fixture.backend.statusCalls
        XCTAssertEqual(calls, 2)
        // Confirmed: polling returns to the normal 15 s cadence.
        await fixture.backend.setStatus(ParentStatus(paired: true, listenerConfiguration: config, monitoring: false, configuration: config))
        fixture.time.now = fixture.time.now.addingTimeInterval(2.1)
        await fixture.model.tick()
        fixture.time.now = fixture.time.now.addingTimeInterval(2.1)
        await fixture.model.tick()
        calls = await fixture.backend.statusCalls
        XCTAssertEqual(calls, 3)
    }
    @MainActor func testListenerPollDoesNotApplySettingsWhileAHeartbeatIsInFlight() async throws {
        let fixture = try Fixture(pending: true)
        let gate = RequestGate()
        await fixture.backend.configure(heartbeatGate: gate)
        await fixture.model.start()
        await fixture.model.tick()
        let inFlight = await eventually { await fixture.backend.beats.count == 1 }
        XCTAssertTrue(inFlight)
        var config = MonitoringConfiguration(); config.alertDuration = 60
        await fixture.backend.setStatus(ParentStatus(paired: true, monitoring: false, configuration: config))
        await fixture.backend.setHeartbeatConfiguration(config)
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        await fixture.model.tick()
        let polled = await eventually { await fixture.backend.statusCalls >= 1 }
        XCTAssertTrue(polled)
        XCTAssertEqual(fixture.model.configuration, MonitoringConfiguration(), "The in-flight heartbeat owns this update")
        var beats = await fixture.backend.beats
        XCTAssertEqual(beats.count, 1, "The poll must not replace the in-flight heartbeat")
        await gate.open()
        let applied = await eventually { fixture.model.configuration == config }
        XCTAssertTrue(applied)
        beats = await fixture.backend.beats
        XCTAssertLessThanOrEqual(beats.count, 2)
        fixture.model.stop()
    }
    @MainActor func testIdleListenerAppliesParentSettingsFromStatusPollAndReportsThem() async throws {
        let fixture = try Fixture()
        let gate = RequestGate()
        await fixture.backend.configure(heartbeatGate: gate)
        var config = MonitoringConfiguration(); config.alertDuration = 60; config.snoozeDuration = 120
        await fixture.backend.setStatus(ParentStatus(paired: true, monitoring: false, configuration: config))
        await fixture.backend.setHeartbeatConfiguration(config)
        XCTAssertFalse(fixture.model.monitoring)
        await fixture.model.tick()
        let applied = await eventually { fixture.model.configuration == config }
        XCTAssertTrue(applied, "An idle Listener must pick up Parent settings without starting monitoring")
        let reported = await eventually { await fixture.backend.beats.last?.appliedConfiguration == config }
        XCTAssertTrue(reported, "The Listener must report applied settings so the Parent can confirm them")
        await gate.open()
        _ = await eventually { await fixture.backend.heartbeatCompletions == 1 }
        // An unchanged configuration on the next poll does not send another heartbeat.
        await fixture.backend.configure()
        fixture.time.now = fixture.time.now.addingTimeInterval(4)
        await fixture.model.tick()
        _ = await eventually { await fixture.backend.statusCalls >= 2 }
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.count, 1)
    }
    @MainActor func testOlderHeartbeatResponseDoesNotUndoSuccessfulSettingsUpload() async throws {
        let fixture = try Fixture()
        let gate = RequestGate()
        await fixture.backend.configure(heartbeatGate: gate)
        await fixture.model.start()
        var config = MonitoringConfiguration(); config.alertDuration = 5
        fixture.model.saveSettings(config)
        let request = Task { await fixture.model.tick() }
        let uploaded = await eventually {
            let beats = await fixture.backend.beats
            return beats.count == 1 && !fixture.defaults.bool(forKey: "settingsDirty")
        }
        XCTAssertTrue(uploaded)
        await gate.open()
        await request.value
        let completed = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(completed)
        XCTAssertEqual(fixture.model.configuration, config)
        fixture.model.stop()
    }
    @MainActor func testAcknowledgedServerReceiptRemovesAlertWithoutClaimingAPNsDelivery() async throws {
        let fixture = try Fixture(pending: true, logEvents: ["alert_apns_accepted"])
        let priorAccepted = fixture.model.log.lines.filter { $0.contains("alert_apns_accepted") }
        XCTAssertEqual(priorAccepted.count, 1)
        await fixture.backend.configure(receipt: "acknowledged")
        await fixture.model.tick()
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        XCTAssertEqual(fixture.model.deliveryStatus, "Alert acknowledged on Parent")
        XCTAssertEqual(fixture.model.log.lines.filter { $0.contains("alert_apns_accepted") }, priorAccepted)
    }
    @MainActor func testPendingAlertDoesNotWaitForHungHeartbeatOrQueueDuplicateHeartbeats() async throws {
        let fixture = try Fixture(pending: true)
        let gate = RequestGate()
        await fixture.backend.configure(heartbeatGate: gate)
        await fixture.model.start()
        await fixture.model.tick()
        let started = await eventually { await fixture.backend.beats.count == 1 }
        XCTAssertTrue(started)
        let sent = await fixture.backend.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        // Repeated pulses during the same suspended request must not build a backlog.
        for _ in 0..<3 { await fixture.model.tick() }
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.count, 1)
        await gate.open()
        let completed = await eventually { await fixture.backend.heartbeatCompletions == 1 }
        XCTAssertTrue(completed)
        fixture.model.stop()
    }
    @MainActor func testHeartbeatsContinueWhileAlertDeliveryIsSuspended() async throws {
        let fixture = try Fixture(pending: true, automaticallyStart: true)
        let gate = RequestGate()
        await fixture.backend.configure(sendGate: gate)
        await fixture.model.start()
        let sending = await eventually { await fixture.backend.sent.count == 1 }
        XCTAssertTrue(sending)
        let connected = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(connected)
        fixture.time.now = fixture.time.now.addingTimeInterval(16)
        fixture.audio.emit(AudioLevelSample(timestamp: fixture.time.now, dbFS: -65))
        let observed = await eventually { fixture.model.snapshot.lastObservedAt == fixture.time.now }
        XCTAssertTrue(observed)
        let refreshed = await eventually { await fixture.backend.beats.count == 2 }
        XCTAssertTrue(refreshed)
        // The second heartbeat was sent before allowing the alert request to finish.
        XCTAssertEqual(fixture.model.snapshot.pending.count, 1)
        await gate.open()
        let delivered = await eventually { fixture.model.snapshot.pending.isEmpty }
        XCTAssertTrue(delivered)
        fixture.model.stop()
    }
    @MainActor func testStoppedHeartbeatCompletionCannotSuppressHeartbeatAfterRestart() async throws {
        let fixture = try Fixture()
        let gate = RequestGate()
        await fixture.backend.configure(heartbeatGate: gate)
        await fixture.model.start()
        fixture.model.stop()
        let started = await eventually { await fixture.backend.beats.count == 1 }
        XCTAssertTrue(started)
        await fixture.model.start()
        await gate.open()
        let completed = await eventually { await fixture.backend.heartbeatCompletions >= 1 }
        XCTAssertTrue(completed)
        await fixture.model.tick()
        let refreshed = await eventually { await fixture.backend.beats.count == 2 }
        XCTAssertTrue(refreshed)
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.map(\.monitoring), [false, true])
        fixture.model.stop()
    }
    @MainActor func testFailedHeartbeatDoesNotPreventAlertDeliveryAndCanRetry() async throws {
        let fixture = try Fixture(pending: true)
        await fixture.backend.configure(heartbeatFail: true)
        await fixture.model.start()
        await fixture.model.tick()
        let failed = await eventually { fixture.model.log.lines.contains { $0.contains("heartbeat_retry_scheduled") } }
        XCTAssertTrue(failed)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        await fixture.backend.configure()
        fixture.time.now = fixture.time.now.addingTimeInterval(2)
        await fixture.model.tick()
        let reconnected = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(reconnected)
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.count, 2)
        fixture.model.stop()
    }
    @MainActor func testTerminalFailureIsPersistedAndNeverRetried() async throws {
        let fixture = try Fixture(pending: true)
        let original = try XCTUnwrap(fixture.model.snapshot.pending.first?.alert)
        await fixture.backend.configure(receipt: "failed")
        await fixture.model.tick()
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        XCTAssertEqual(fixture.model.snapshot.failedAlerts.map(\.alert), [original])
        XCTAssertEqual(fixture.model.snapshot.failedAlerts.first?.failedAt, fixture.time.now)
        let restored = try MetadataStore(directory: fixture.directory).load()
        XCTAssertTrue(restored.pending.isEmpty)
        XCTAssertEqual(restored.failedAlerts.map(\.alert), [original])
        fixture.time.now = fixture.time.now.addingTimeInterval(301)
        await fixture.model.tick()
        let requests = await fixture.backend.sent
        XCTAssertEqual(requests.count, 1)
        // A new alert can still be delivered without replaying the retired event.
        await fixture.backend.configure()
        await fixture.model.sendTestPush()
        let delivered = await fixture.backend.sent
        XCTAssertEqual(delivered.count, 2)
        XCTAssertNotEqual(delivered.last?.eventId, original.eventId)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        XCTAssertEqual(fixture.model.snapshot.failedAlerts.count, 1)
    }
    @MainActor func testServerRejectionIsSurfacedAndNeverRetried() async throws {
        // 20-24 Nov 2026: a 400 rejection was retried for days without any visible failure.
        let fixture = try Fixture(pending: true)
        let original = try XCTUnwrap(fixture.model.snapshot.pending.first?.alert)
        await fixture.backend.setSendError(AlertRejection(message: "Invalid alert."))
        await fixture.model.tick()
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        XCTAssertEqual(fixture.model.snapshot.failedAlerts.map(\.alert), [original])
        XCTAssertEqual(fixture.model.deliveryStatus, "Alert rejected by server: Invalid alert.")
        XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("alert_rejected") })
        XCTAssertTrue(fixture.model.log.lines.contains { $0.contains("phase=receipt") && $0.contains("status=rejected") })
        fixture.time.now = fixture.time.now.addingTimeInterval(301)
        await fixture.model.tick()
        let requests = await fixture.backend.sent
        XCTAssertEqual(requests.count, 1)
        // Other HTTP failures keep retrying, including a 400 that the Worker did not
        // produce (captive portal, proxy or CDN edge), as do rate limits and outages.
        for status in [400, 401, 409, 429, 503] {
            let retrying = try Fixture(pending: true)
            await retrying.backend.setSendError(BackendError.response(status, "Try again."))
            await retrying.model.tick()
            XCTAssertEqual(retrying.model.snapshot.pending.first?.attempts, 1, "\(status)")
            XCTAssertTrue(retrying.model.snapshot.failedAlerts.isEmpty, "\(status)")
        }
    }
    @MainActor func testServerRejectionStaysVisibleAfterLaterHeartbeats() async throws {
        let fixture = try Fixture()
        await fixture.backend.setSendError(AlertRejection(message: "Invalid alert."))
        await fixture.model.start()
        let start = fixture.time.now, capture = UUID()
        fixture.audio.onClassification?(.started(id: capture, at: start, sampleRate: 48_000, voiceProcessing: false))
        for second in 4...5 {
            fixture.time.now = start.addingTimeInterval(Double(second))
            fixture.audio.onClassification?(.result(.init(captureID: capture,
                windowStart: fixture.time.now.addingTimeInterval(-4), windowEnd: fixture.time.now,
                confidence: 0.95, observedAt: fixture.time.now)))
        }
        let rejected = await eventually { fixture.model.snapshot.failedAlerts.count == 1 }
        XCTAssertTrue(rejected)
        // Without the fix the next successful heartbeat replaced this with "Connected".
        let heartbeat = await eventually {
            fixture.time.now = fixture.time.now.addingTimeInterval(16); await fixture.model.tick()
            return fixture.model.deliveryStatus.hasPrefix("Connected")
        }
        XCTAssertTrue(heartbeat)
        XCTAssertEqual(fixture.model.deliveryStatus, "Connected · Last alert rejected by server: Invalid alert.")
    }
    @MainActor func testRetryableReceiptsAndTransportFailuresRemainQueued() async throws {
        for status in ["pending", "blocked", "uncertain"] {
            let fixture = try Fixture(pending: true)
            await fixture.backend.configure(receipt: status)
            await fixture.model.tick()
            XCTAssertEqual(fixture.model.snapshot.pending.count, 1, status)
            XCTAssertTrue(fixture.model.snapshot.failedAlerts.isEmpty, status)
        }
        let fixture = try Fixture(pending: true)
        await fixture.backend.configure(sendFail: true)
        await fixture.model.tick()
        XCTAssertEqual(fixture.model.snapshot.pending.first?.attempts, 1)
        XCTAssertTrue(fixture.model.snapshot.failedAlerts.isEmpty)
    }
    @MainActor func testRecoveredNetworkRetriesBackedOffAlertImmediately() async throws {
        let fixture = try Fixture(pending: true)
        await fixture.backend.configure(sendFail: true)
        // Failures are stamped with wall-clock Date(); leave margin past each 2 s and 4 s backoff.
        for delay in [0.0, 3, 5] {
            fixture.time.now = fixture.time.now.addingTimeInterval(delay)
            await fixture.model.tick()
        }
        XCTAssertEqual(fixture.model.snapshot.pending.first?.attempts, 3)
        // The next scheduled attempt is 8 seconds away. A recovered path must not wait for it.
        fixture.connectivity.available = false
        await fixture.model.tick()
        fixture.connectivity.available = true
        await fixture.backend.configure(sendFail: false)
        await fixture.model.tick()
        let delivered = await eventually { fixture.model.snapshot.pending.isEmpty }
        XCTAssertTrue(delivered)
        XCTAssertTrue(fixture.model.log.export.contains("alert_retry_after_recovery"))
    }
    @MainActor func testFixtureLogsAreIsolatedAndExistingHistoryStillLoads() async throws {
        let first = try Fixture(logEvents: ["alert_apns_accepted"])
        let second = try Fixture()
        XCTAssertEqual(second.model.log.lines.count, 1)
        XCTAssertTrue(second.model.log.lines[0].contains("nursery_sound_pipeline_ready code=1"))
        second.model.log.record("monitoring_started")
        XCTAssertFalse(first.model.log.export.contains("monitoring_started"))
        let restored = DiagnosticLog(directory: first.directory)
        XCTAssertEqual(restored.lines, first.model.log.lines)
    }

    @MainActor func testHeartbeatRetryBackoffAndSuccessReset() async throws {
        let fixture = try Fixture()
        await fixture.backend.configure(heartbeatFail: true)
        await fixture.model.start()
        let first = await eventually { fixture.model.deliveryStatus.contains("status update pending") }
        XCTAssertTrue(first)
        var count = 1
        for delay in [2.0, 4, 8, 16, 30, 30] {
            // Give each response a distinct status to wait on, ensuring its deadline is installed.
            fixture.model.deliveryStatus = "Waiting for retry"
            fixture.time.now = fixture.time.now.addingTimeInterval(delay - 0.01)
            for _ in 0..<5 { await fixture.model.tick() }
            let before = await fixture.backend.beats.count
            XCTAssertEqual(before, count)
            fixture.time.now = fixture.time.now.addingTimeInterval(0.01)
            await fixture.model.tick()
            let failed = await eventually { fixture.model.deliveryStatus.contains("status update pending") }
            XCTAssertTrue(failed)
            count += 1
            let after = await fixture.backend.beats.count
            XCTAssertEqual(after, count)
        }
        await fixture.backend.configure()
        fixture.time.now = fixture.time.now.addingTimeInterval(30)
        await fixture.model.tick()
        let connected = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(connected)
        count += 1
        fixture.time.now = fixture.time.now.addingTimeInterval(14.99)
        await fixture.model.tick()
        let beforeInterval = await fixture.backend.beats.count
        XCTAssertEqual(beforeInterval, count)
        await fixture.backend.configure(heartbeatFail: true)
        fixture.time.now = fixture.time.now.addingTimeInterval(0.01)
        await fixture.model.tick()
        let failed = await eventually { fixture.model.deliveryStatus.contains("status update pending") }
        XCTAssertTrue(failed)
        await fixture.backend.configure()
        fixture.time.now = fixture.time.now.addingTimeInterval(2)
        await fixture.model.tick()
        let reset = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(reset)
        let afterReset = await fixture.backend.beats.count
        XCTAssertEqual(afterReset, count + 2)
        fixture.model.stop()
    }

    @MainActor func testStoppedHeartbeatRetriesAndDoesNotBecomePeriodic() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        let connected = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(connected)
        await fixture.backend.configure(heartbeatFail: true)
        fixture.model.stop()
        let failed = await eventually { fixture.model.deliveryStatus.contains("status update pending") }
        XCTAssertTrue(failed)
        await fixture.backend.configure()
        fixture.time.now = fixture.time.now.addingTimeInterval(2)
        await fixture.model.tick()
        let recovered = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(recovered)
        fixture.time.now = fixture.time.now.addingTimeInterval(600)
        await fixture.model.tick()
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.map(\.monitoring), [true, false, false])
    }

    @MainActor func testConnectivityRecoveryRetriesStoppedHeartbeatImmediately() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        let connected = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(connected)
        await fixture.backend.configure(heartbeatFail: true)
        fixture.model.stop()
        let failed = await eventually { fixture.model.deliveryStatus.contains("status update pending") }
        XCTAssertTrue(failed)
        fixture.connectivity.available = false
        await fixture.model.tick()
        await fixture.backend.configure()
        fixture.connectivity.available = true
        await fixture.model.tick() // No clock advance: bypass the existing deadline once.
        let recovered = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(recovered)
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.map(\.monitoring), [true, false, false])
    }

    @MainActor func testQueuedHeartbeatUsesLatestStateAndNeverOverlaps() async throws {
        let fixture = try Fixture()
        let gate = RequestGate()
        await fixture.backend.configure(heartbeatGate: gate)
        await fixture.model.start()
        let sending = await eventually { await fixture.backend.beats.count == 1 }
        XCTAssertTrue(sending)
        fixture.model.stop()
        await fixture.model.start()
        fixture.model.stop()
        for _ in 0..<3 { await fixture.model.tick() }
        let inFlight = await fixture.backend.beats
        XCTAssertEqual(inFlight.map(\.monitoring), [true])
        await gate.open()
        let finished = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(finished)
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.map(\.monitoring), [true, false])
    }

    @MainActor func testStopAndRestartBypassOldHeartbeatBackoff() async throws {
        let fixture = try Fixture()
        await fixture.backend.configure(heartbeatFail: true)
        await fixture.model.start()
        let failed = await eventually { fixture.model.deliveryStatus.contains("status update pending") }
        XCTAssertTrue(failed)
        fixture.model.deliveryStatus = "Stopping"
        fixture.model.stop()
        let stopped = await eventually { fixture.model.deliveryStatus.contains("status update pending") }
        XCTAssertTrue(stopped)
        await fixture.backend.configure()
        await fixture.model.start()
        let restarted = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(restarted)
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.map(\.monitoring), [true, false, true])
        fixture.model.stop()
    }

    @MainActor func testStoppedHeartbeatSurvivesRoleChangeAndOfflinePeriod() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        let connected = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(connected)
        fixture.connectivity.available = false
        fixture.model.selectRole(.parent)
        await fixture.model.tick()
        let offline = await fixture.backend.beats
        XCTAssertEqual(offline.map(\.monitoring), [true])
        fixture.connectivity.available = true
        await fixture.model.tick()
        let sent = await eventually { await fixture.backend.beats.count == 2 }
        XCTAssertTrue(sent)
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.map(\.monitoring), [true, false])
        XCTAssertEqual(beats.last?.listenerId, fixture.listener.deviceId)
    }

    @MainActor func testAlertsSendDuringHeartbeatBackoff() async throws {
        let fixture = try Fixture()
        await fixture.backend.configure(heartbeatFail: true)
        await fixture.model.start()
        let failed = await eventually { fixture.model.deliveryStatus.contains("status update pending") }
        XCTAssertTrue(failed)
        // Advance only enough to make the new test alert due, not the heartbeat.
        fixture.time.now = fixture.time.now.addingTimeInterval(1)
        await fixture.model.sendTestPush()
        let sent = await fixture.backend.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(fixture.model.snapshot.pending.isEmpty)
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.count, 1)
        fixture.model.stop()
    }

    @MainActor func testHeartbeatJitterStaysBounded() async throws {
        for factor in [0.9, 1.1] {
            let fixture = try Fixture(heartbeatJitter: { factor })
            await fixture.backend.configure(heartbeatFail: true)
            await fixture.model.start()
            let failed = await eventually { fixture.model.deliveryStatus.contains("status update pending") }
            XCTAssertTrue(failed)
            var count = 1
            for base in [2.0, 4, 8, 16, 30, 30] {
                fixture.model.deliveryStatus = "Waiting"
                let due = fixture.time.now.addingTimeInterval(min(30, base * factor))
                fixture.time.now = due.addingTimeInterval(-0.01)
                await fixture.model.tick()
                let before = await fixture.backend.beats.count
                XCTAssertEqual(before, count)
                fixture.time.now = due
                await fixture.model.tick()
                let retried = await eventually { fixture.model.deliveryStatus.contains("status update pending") }
                XCTAssertTrue(retried)
                count += 1
                let after = await fixture.backend.beats
                XCTAssertEqual(after.count, count)
                XCTAssertEqual(after.last?.timestamp, due)
            }
            fixture.model.stop()
        }
    }

    @MainActor func testFailedEpisodeMessageUsesTerminalOutcome() throws {
        var simulation = CrySessionTests.Simulation(); simulation.run(306)
        let alert = try XCTUnwrap(simulation.emitted.first)
        let episode = try XCTUnwrap(simulation.engine.snapshot.current)
        XCTAssertTrue(ListenerView.alertMessage(for: episode, snapshot: simulation.engine.snapshot, now: simulation.time).contains("Waiting for delivery"))
        simulation.engine.permanentlyFailed(alert.eventId, at: simulation.time)
        let message = ListenerView.alertMessage(for: episode, snapshot: simulation.engine.snapshot, now: simulation.time)
        XCTAssertTrue(message.contains("Alert delivery failed"))
        XCTAssertTrue(message.contains("will not be retried"))
        XCTAssertFalse(message.contains("Waiting"))
        // Never clear the queue marker: doing so would create another initial event.
        simulation.run(60)
        XCTAssertEqual(simulation.emitted.count, 1)
    }

    @MainActor func testFailedStoppedHeartbeatRetriesWithListenerIdentityAfterRoleChange() async throws {
        let fixture = try Fixture()
        await fixture.model.start()
        let connected = await eventually { fixture.model.deliveryStatus == "Connected" }
        XCTAssertTrue(connected)
        await fixture.backend.configure(heartbeatFail: true)
        fixture.model.selectRole(.parent)
        let failed = await eventually { fixture.model.log.lines.contains { $0.contains("heartbeat_retry_scheduled") } }
        XCTAssertTrue(failed)
        await fixture.backend.configure()
        fixture.time.now = fixture.time.now.addingTimeInterval(2)
        await fixture.model.tick()
        let retried = await eventually { await fixture.backend.heartbeatCompletions == 3 }
        XCTAssertTrue(retried)
        let beats = await fixture.backend.beats
        XCTAssertEqual(beats.map(\.monitoring), [true, false, false])
        XCTAssertTrue(beats.allSatisfy { $0.listenerId == fixture.listener.deviceId })
    }
}
final class AudioGraphIntegrationTests: XCTestCase {
    func testCatchUpCallbacksKeepEveryPCMWindowOrderedThroughAlertQualification() async throws {
        let pair = AsyncStream<AudioLevelSample>.makeStream(), origin = Date(timeIntervalSince1970: 1000)
        let reducer = RMSReducer(continuation: pair.continuation)
        let pcm = try buffer(rate: 48000, frames: 1024, amplitude: 0.1)
        var lastArrival = origin
        for index in 1...247 {
            let elapsed = index <= 12 ? 0.5 - Double(12 - index) * 1024 / 48000
                : 0.5 + Double(index - 12) / 12000
            lastArrival = origin.addingTimeInterval(elapsed)
            reducer.consume(pcm, at: .init(sampleTime: Int64(index - 1) * 1024, atRate: 48000), capturedAt: lastArrival)
        }
        pair.continuation.finish()
        var samples: [AudioLevelSample] = []
        for await sample in pair.stream { samples.append(sample) }
        XCTAssertEqual(samples.count, 21)
        XCTAssertEqual(samples[0].timestamp.timeIntervalSince(origin), 0.494, accuracy: 1e-6)
        XCTAssertGreaterThan(samples[1].timestamp, samples[0].timestamp,
                             "Callbacks 12 and 24 previously projected 0.494 and 0.489 seconds")
        XCTAssertEqual(Set(samples.compactMap { $0.window?.captureID }).count, 1)
        var engine = CrySessionManager(), alerts: [CryAlert] = []
        let listener = UUID()
        for (index, sample) in samples.enumerated() {
            if index > 0 { XCTAssertGreaterThan(sample.timestamp, samples[index - 1].timestamp) }
            XCTAssertLessThanOrEqual(sample.timestamp, lastArrival)
            alerts += engine.consume(sample, listenerId: listener)
            XCTAssertEqual(engine.snapshot.lastObservedAt, sample.timestamp, "No valid window may be dropped")
            XCTAssertFalse(engine.detector.inputInterrupted)
            if index < 20 { XCTAssertTrue(alerts.isEmpty, "Catch-up must not shorten the PCM observation window") }
        }
        XCTAssertEqual(alerts.count, 1)
    }

    func testIdenticalArrivalDatesUseOnlyMinimalOrderingAdjustments() async throws {
        let pair = AsyncStream<AudioLevelSample>.makeStream(), arrival = Date(timeIntervalSince1970: 1000)
        let reducer = RMSReducer(continuation: pair.continuation)
        let pcm = try buffer(rate: 48000, frames: 48000, amplitude: 0.1)
        reducer.consume(pcm, at: .init(sampleTime: 0, atRate: 48000), capturedAt: arrival)
        reducer.consume(pcm, at: .init(sampleTime: 48000, atRate: 48000), capturedAt: arrival)
        pair.continuation.finish()
        var samples: [AudioLevelSample] = []
        for await sample in pair.stream { samples.append(sample) }
        XCTAssertEqual(samples.count, 8)
        for index in 1..<samples.count { XCTAssertGreaterThan(samples[index].timestamp, samples[index - 1].timestamp) }
        XCTAssertLessThan(samples.last!.timestamp.timeIntervalSince(arrival), 1e-6,
                          "Do not project queued windows a quarter-second into the future")
        XCTAssertEqual(samples.last?.window?.endFrame, 96000)
    }

    func testBackwardWallClockChangeIsNotClampedIntoFutureDatedAudio() async throws {
        let pair = AsyncStream<AudioLevelSample>.makeStream(), arrival = Date(timeIntervalSince1970: 1000)
        let reducer = RMSReducer(continuation: pair.continuation)
        let pcm = try buffer(rate: 48000, frames: 12000, amplitude: 0.1)
        reducer.consume(pcm, at: .init(sampleTime: 0, atRate: 48000), capturedAt: arrival)
        reducer.consume(pcm, at: .init(sampleTime: 12000, atRate: 48000), capturedAt: arrival.addingTimeInterval(-60))
        pair.continuation.finish()
        var samples: [AudioLevelSample] = []
        for await sample in pair.stream { samples.append(sample) }
        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(samples[1].timestamp, arrival.addingTimeInterval(-60))
        var engine = CrySessionManager(); let listener = UUID()
        _ = engine.consume(samples[0], listenerId: listener)
        _ = engine.consume(samples[1], listenerId: listener)
        XCTAssertEqual(engine.snapshot.lastObservedAt, arrival)
    }

    func testPCMReducerAndDetectorPreserveEightyPercentAcrossJitteredCallbacks() async throws {
        let pair = AsyncStream<AudioLevelSample>.makeStream(), origin = Date(timeIntervalSince1970: 1000)
        let reducer = RMSReducer(continuation: pair.continuation)
        var elapsed = 0.0
        for index in 1...121 {
            elapsed += index % 2 == 1 ? 0.2 : 0.3
            reducer.consume(try buffer(rate: 48000, frames: 12000, amplitude: index % 5 < 4 ? 0.1 : 0.00001),
                at: .init(sampleTime: Int64(index - 1) * 12000, atRate: 48000), capturedAt: origin.addingTimeInterval(elapsed))
        }
        pair.continuation.finish()
        var engine = CrySessionManager(), config = MonitoringConfiguration(), alerts: [CryAlert] = []
        config.alertDuration = 30; engine.configure(config)
        let listener = UUID()
        for await sample in pair.stream {
            XCTAssertNotNil(sample.window)
            alerts += engine.consume(sample, listenerId: listener)
        }
        XCTAssertEqual(alerts.count, 1)
    }

    func testPCMReducerTimestampsAndFramesEachWindowInABatchedBuffer() async throws {
        let pair = AsyncStream<AudioLevelSample>.makeStream(), origin = Date(timeIntervalSince1970: 1000)
        let reducer = RMSReducer(continuation: pair.continuation)
        reducer.consume(try buffer(rate: 48000, frames: 48000, amplitude: 0.1),
                        at: .init(sampleTime: 0, atRate: 48000), capturedAt: origin.addingTimeInterval(1))
        pair.continuation.finish()
        var samples: [AudioLevelSample] = []
        for await sample in pair.stream { samples.append(sample) }
        XCTAssertEqual(samples.count, 4)
        XCTAssertEqual(Set(samples.compactMap { $0.window?.captureID }).count, 1)
        for (index, sample) in samples.enumerated() {
            XCTAssertEqual(sample.window?.startFrame, Int64(index) * 12000)
            XCTAssertEqual(sample.window?.endFrame, Int64(index + 1) * 12000)
            XCTAssertEqual(sample.timestamp.timeIntervalSince(origin), Double(index + 1) / 4, accuracy: 1e-6)
        }
    }

    func testPCMReducerDoesNotJoinPartialWindowsAcrossAnInputFrameGap() async throws {
        let pair = AsyncStream<AudioLevelSample>.makeStream(), reducer = RMSReducer(continuation: pair.continuation)
        reducer.consume(try buffer(rate: 48000, frames: 6000, amplitude: 1), at: .init(sampleTime: 0, atRate: 48000))
        reducer.consume(try buffer(rate: 48000, frames: 6000, amplitude: 0.1), at: .init(sampleTime: 9000, atRate: 48000))
        reducer.consume(try buffer(rate: 48000, frames: 6000, amplitude: 0.1), at: .init(sampleTime: 15000, atRate: 48000))
        pair.continuation.finish()
        var samples: [AudioLevelSample] = []
        for await sample in pair.stream { samples.append(sample) }
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(try XCTUnwrap(samples.first).dbFS, -20, accuracy: 0.01)
        XCTAssertEqual(samples.first?.window?.startFrame, 0)
        XCTAssertEqual(samples.first?.window?.endFrame, 12000)
    }

    private func buffer(rate: Double, channels: AVAudioChannelCount = 1, frames: Int,
                        amplitude: Float, interleaved: Bool = false) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                               channels: channels, interleaved: interleaved))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let pointers = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<(interleaved ? 1 : Int(channels)) {
            pointers[channel].initialize(repeating: amplitude, count: frames * (interleaved ? Int(channels) : 1))
        }
        return buffer
    }
    func testReducerDiscardsPartialOldFormatAndMeasuresNewQuarterSecondWindow() async throws {
        for interleaved in [false, true] {
            let pair = AsyncStream<AudioLevelSample>.makeStream()
            let reducer = RMSReducer(continuation: pair.continuation)
            reducer.consume(try buffer(rate: 8000, frames: 1000, amplitude: 1))
            reducer.consume(try buffer(rate: 16000, channels: 2, frames: 4000, amplitude: 0.1, interleaved: interleaved))
            pair.continuation.finish()
            var samples: [AudioLevelSample] = []
            for await sample in pair.stream { samples.append(sample) }
            XCTAssertEqual(samples.count, 1)
            XCTAssertEqual(try XCTUnwrap(samples.first).dbFS, -20, accuracy: 0.01)
        }
    }
    func testNativeEngineRestartsInputTapAndPlayerWithoutReplacingEngine() async throws {
        let engine = AVAudioEngine(), identity = ObjectIdentifier(engine)
        let pair = AsyncStream<AudioLevelSample>.makeStream()
        let tap = AudioCaptureTap(continuation: pair.continuation)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let sound = try buffer(rate: 22050, frames: 8192, amplitude: 0.05)
        defer { AudioGraphLifecycle.tearDown(engine: engine, captureTap: tap, player: player) }
        for (rate, channels, amplitude) in [(16000.0, 1, Float(0.1)), (48000.0, 1, Float(0.2)), (48000.0, 2, Float(0.3))] {
            engine.stop()
            let inputBuffer = try buffer(rate: rate, channels: AVAudioChannelCount(channels), frames: 8192, amplitude: amplitude)
            engine.disconnectNodeOutput(engine.inputNode)
            engine.disconnectNodeOutput(player)
            engine.disableManualRenderingMode()
            try engine.enableManualRenderingMode(.offline, format: inputBuffer.format, maximumFrameCount: 1024)
            XCTAssertTrue(engine.inputNode.setManualRenderingInputPCMFormat(inputBuffer.format) { frames in
                inputBuffer.frameLength = frames
                return inputBuffer.audioBufferList
            })
            // Offline-only connection: no physical microphone or speaker opens.
            engine.connect(engine.inputNode, to: engine.mainMixerNode, format: inputBuffer.format)
            engine.connect(player, to: engine.mainMixerNode, format: sound.format)
            let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 1024))
            try AudioGraphLifecycle.restart(engine: engine, captureTap: tap) {
                player.stop(); player.scheduleBuffer(sound, at: nil, options: .loops)
            }
            player.play()
            XCTAssertTrue(engine.isRunning)
            XCTAssertEqual(ObjectIdentifier(engine), identity)
            for _ in 0..<20 {
                XCTAssertEqual(try engine.renderOffline(1024, to: output), .success)
            }
            // AVAudioMixerNode uses equal-power centre panning for a mono
            // player routed to stereo (each side receives -3 dB).
            let playbackPerChannel: Float = channels == 2 ? 0.05 / sqrt(2) : 0.05
            XCTAssertEqual(try XCTUnwrap(output.floatChannelData)[0][100], amplitude + playbackPerChannel, accuracy: 0.005)
            // The timer stops only the player: input must continue on the same
            // running graph, and a later sound must be able to start again.
            player.stop()
            XCTAssertTrue(engine.isRunning)
            XCTAssertEqual(ObjectIdentifier(engine), identity)
            XCTAssertEqual(try engine.renderOffline(1024, to: output), .success)
            XCTAssertEqual(try XCTUnwrap(output.floatChannelData)[0][100], amplitude, accuracy: 0.005)
            player.scheduleBuffer(sound, at: nil, options: .loops, completionHandler: nil); player.play()
            XCTAssertEqual(try engine.renderOffline(1024, to: output), .success)
            XCTAssertEqual(try XCTUnwrap(output.floatChannelData)[0][100], amplitude + playbackPerChannel, accuracy: 0.005)
            try await Task.sleep(for: .milliseconds(150))
            AudioGraphLifecycle.tearDown(engine: engine, captureTap: tap, player: player)
            XCTAssertNil(player.engine, "Teardown must detach the stopped player")
            engine.attach(player)
        }
        engine.stop(); tap.remove()
        pair.continuation.finish()
        var samples: [AudioLevelSample] = []
        for await sample in pair.stream { samples.append(sample) }
        XCTAssertFalse(samples.isEmpty, "The real engine must deliver microphone-tap buffers")
        for amplitude in [0.1, 0.2, 0.3] {
            let expected = 20 * log10(amplitude)
            XCTAssertTrue(samples.contains { abs($0.dbFS - expected) < 0.1 }, "Each new input format must produce correctly measured tap buffers")
        }
    }
}
#endif
