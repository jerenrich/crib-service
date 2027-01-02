#if !canImport(MonitorCore)
import Foundation
import XCTest
@testable import BabyCryMonitor

final class WatchIntegrationTests: XCTestCase {
    actor Backend: BackendServing {
        nonisolated let credential: DeviceCredential
        private(set) var tokens: [String?] = []
        private(set) var acknowledgements: [UUID] = []
        private var failing = false
        private var watchUploadFailing = false
        private(set) var resumedDeadlines: [Date] = []
        var muteUntil: Date?
        func setMute(_ until: Date) { muteUntil = until }
        func resumeAlerts(until: Date) async throws {
            if failing { throw URLError(.notConnectedToInternet) }
            resumedDeadlines.append(until)
            if until == muteUntil { muteUntil = Date().addingTimeInterval(-1) }
        }
        private(set) var extensions: [TimeInterval] = []
        func extendSnooze(until: Date, duration: TimeInterval) async throws {
            extensions.append(duration)
            guard until == muteUntil else { throw BackendError.response(409, "This snooze has ended or changed.") }
            muteUntil = Date().addingTimeInterval(duration)
        }
        private var acknowledgementFailures: [UUID: Int] = [:]
        private(set) var acknowledgementAttempts: [UUID] = []
        init(_ credential: DeviceCredential) { self.credential = credential }
        func fail(_ value: Bool) { failing = value }
        func failWatchUpload(_ value: Bool) { watchUploadFailing = value }
        func failAcknowledgement(_ id: UUID, status: Int?) { acknowledgementFailures[id] = status }
        func register() async throws {}
        func createPairing() async throws -> PairingCode { PairingCode(code: "123456", expiresAt: .distantFuture) }
        func claim(_ code: String) async throws {}
        func status() async throws -> ParentStatus {
            if failing { throw URLError(.notConnectedToInternet) }
            let token = tokens.last.flatMap { $0 }
            return ParentStatus(paired: true, watchPushRegistered: token != nil,
                                watchPushTokenHash: token.map(WatchAlertSetup.pushTokenHash),
                                alertsMutedUntil: muteUntil, configuration: MonitoringConfiguration())
        }
        func heartbeat(_ value: Heartbeat) async throws -> MonitoringConfiguration { MonitoringConfiguration() }
        func settings(_ configuration: MonitoringConfiguration) async throws {}
        func send(_ alert: CryAlert) async throws -> AlertReceipt { AlertReceipt(status: "sent") }
        private(set) var acknowledgementTimes: [UUID: Date] = [:]
        func acknowledge(_ id: UUID, actedAt: Date?) async throws {
            acknowledgementAttempts.append(id)
            acknowledgementTimes[id] = actedAt
            if failing { throw URLError(.notConnectedToInternet) }
            if let status = acknowledgementFailures[id] { throw BackendError.response(status, "Test failure") }
            acknowledgements.append(id)
        }
        func pushToken(_ token: String) async throws {}
        func watchPushToken(_ token: String?) async throws {
            if failing || watchUploadFailing { throw URLError(.notConnectedToInternet) }
            tokens.append(token)
        }
    }

    @MainActor final class Fixture {
        let model: AppModel
        let backend: Backend
        let defaults: UserDefaults
        let suite = "WatchIntegrationTests.\(UUID())"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set("parent", forKey: "role")
            defaults.set("https://monitor.test", forKey: "backendURL")
            let parent = DeviceCredential(deviceId: UUID(), secret: "parent", role: .parent, registered: true)
            let listener = DeviceCredential(deviceId: UUID(), secret: "listener", role: .listener, registered: true)
            let backend = Backend(parent); self.backend = backend
            model = AppModel(defaults: defaults, metadataStore: try MetadataStore(directory: directory),
                             log: DiagnosticLog(directory: directory),
                             audio: AppModelTests.Audio(), connectivity: AppModelTests.Connectivity(),
                             notifications: AppModelTests.Notifications(),
                             keychain: AppModelTests.Credentials(listener: listener, parent: parent),
                             makeClient: { _, _ in backend }, automaticallyStart: false)
        }
        deinit {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        func command(_ command: WatchCommand) async throws -> WatchSnapshot {
            let handler = try XCTUnwrap(model.watch.onCommand)
            return await handler(command)
        }
    }

    @MainActor func testWatchResumeCarriesObservedDeadlineAndPreservesNewerSnooze() async throws {
        let fixture = try Fixture()
        let original = Date().addingTimeInterval(60), newer = Date().addingTimeInterval(120)
        await fixture.backend.setMute(newer)
        let unchanged = try await fixture.command(WatchCommand(kind: .resumeAlerts, snoozeDeadline: original))
        XCTAssertEqual(unchanged.alertsMutedUntil, newer)
        XCTAssertTrue(unchanged.message?.contains("not confirmed") == true)
        let resumed = try await fixture.command(WatchCommand(kind: .resumeAlerts, snoozeDeadline: newer))
        XCTAssertLessThan(try XCTUnwrap(resumed.alertsMutedUntil), Date())
        XCTAssertEqual(resumed.message, "Alerts resumed.")
        let sent = await fixture.backend.resumedDeadlines
        XCTAssertEqual(sent, [original, newer])
    }

    @MainActor func testWatchLongerSnoozeCarriesObservedDeadlineAndPreservesNewerSnooze() async throws {
        let fixture = try Fixture()
        let original = Date().addingTimeInterval(60), newer = Date().addingTimeInterval(120)
        await fixture.backend.setMute(newer)
        let unchanged = try await fixture.command(WatchCommand(kind: .extendSnooze, snoozeDeadline: original, snoozeDuration: 1800))
        XCTAssertEqual(unchanged.alertsMutedUntil, newer)
        XCTAssertTrue(unchanged.message?.contains("not confirmed") == true)
        let extended = try await fixture.command(WatchCommand(kind: .extendSnooze, snoozeDeadline: newer, snoozeDuration: 1800))
        XCTAssertGreaterThan(try XCTUnwrap(extended.alertsMutedUntil), Date().addingTimeInterval(1790))
        XCTAssertEqual(extended.message, "Snoozed for longer.")
        let incomplete = try await fixture.command(WatchCommand(kind: .extendSnooze, snoozeDeadline: newer))
        XCTAssertEqual(incomplete.alertsMutedUntil, extended.alertsMutedUntil)
        let sent = await fixture.backend.extensions
        XCTAssertEqual(sent, [1800, 1800])
    }

    @MainActor func testEarlyResumeClearsSilentAlarmSnoozeAndKeepsOldPushCutoff() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        let service = SilentCryAlarmService(defaults: fixture.defaults)
        let until = Date().addingTimeInterval(300)
        await fixture.backend.setMute(until)
        service.snoozeLocally(eventID: UUID(), duration: 300)
        let cutoff = try XCTUnwrap(fixture.defaults.object(forKey: "silentCryAlarmStoppedBefore") as? Date)
        // Sync the original acknowledgement before requesting an early Resume.
        await service.synchronize(using: fixture.backend, status: try await fixture.backend.status(), checkedAt: Date())
        await fixture.model.refreshParent()
        let resumed = await fixture.model.resumeAlerts(until: until)
        XCTAssertTrue(resumed)
        let checkedAt = Date(), status = try await fixture.backend.status()
        await service.synchronize(using: fixture.backend, status: status, checkedAt: checkedAt)
        XCTAssertNil(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil"))
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmStoppedBefore") as? Date, cutoff)

        let now = max(Date(), cutoff.addingTimeInterval(1)), episode = UUID()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let request = try XCTUnwrap(SilentCryAlarmRequest(payload: [
            "silentCryAlarm": true, "eventId": UUID().uuidString, "episodeId": episode.uuidString,
            "createdAt": formatter.string(from: now)
        ], now: now))
        XCTAssertNil(request.ineligibilityReason(enabled: true, serverEnabled: true, paired: true,
            relevance: NotificationRelevance(cryEpisodeIDs: [episode]), mutedUntil: status.alertsMutedUntil,
            localMutedUntil: fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date,
            stoppedBefore: cutoff, now: now))
    }

    @MainActor func testSilentAlarmResumePreservesNewerLocalAndServerSnoozes() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        let service = SilentCryAlarmService(defaults: fixture.defaults)
        let beforeSnooze = Date().addingTimeInterval(-1), until = Date().addingTimeInterval(300)
        fixture.defaults.set(Date(), forKey: "silentCryAlarmStoppedBefore")
        fixture.defaults.set(until, forKey: "silentCryAlarmMutedUntil")
        let unmuted = ParentStatus(paired: true, configuration: MonitoringConfiguration())
        await service.synchronize(using: fixture.backend, status: unmuted, checkedAt: beforeSnooze)
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date, until)
        let muted = ParentStatus(paired: true, alertsMutedUntil: until, configuration: MonitoringConfiguration())
        await service.synchronize(using: fixture.backend, status: muted, checkedAt: Date())
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date, until)
    }

    @MainActor func testSilentAlarmResumeRequiresStatusFetchedAfterAcknowledgementSync() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        let service = SilentCryAlarmService(defaults: fixture.defaults)
        service.snoozeLocally(eventID: UUID(), duration: 300)
        let until = fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date
        let checkedAt = Date(), unmuted = ParentStatus(paired: true, configuration: MonitoringConfiguration())
        await fixture.backend.fail(true)
        await service.synchronize(using: fixture.backend, status: unmuted, checkedAt: checkedAt)
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date, until)
        await fixture.backend.fail(false)
        await service.synchronize(using: fixture.backend, status: unmuted, checkedAt: checkedAt)
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date, until)
        XCTAssertTrue((fixture.defaults.stringArray(forKey: "silentCryAlarmPendingAcknowledgements") ?? []).isEmpty)
        // Reusing that old read must still preserve the mute after the queue drains.
        await service.synchronize(using: fixture.backend, status: unmuted, checkedAt: checkedAt)
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date, until)
        await service.synchronize(using: fixture.backend, status: unmuted, checkedAt: Date())
        XCTAssertNil(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil"))
    }

    @MainActor func testRealSnoozePreservesConfiguredTestAlarm() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        let now = Date()
        let records = [
            SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: now),
            SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: now, isTest: false),
            SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: now, isTest: true)
        ]
        let real = records[0], test = records[2]
        fixture.defaults.set(try JSONEncoder().encode(records), forKey: "silentCryAlarmRecords")
        var active = Set(records.map(\.episodeID))
        let service = SilentCryAlarmService(defaults: fixture.defaults,
            activeAlarmIDs: { Array(active) }, cancelAlarm: { active.remove($0) })
        service.snoozeLocally(eventID: real.eventID, duration: real.snoozeDuration)

        XCTAssertEqual(active, [test.episodeID])

        service.disableLocally(source: .user)
        XCTAssertTrue(active.isEmpty)
    }

    @MainActor func testWatchStopTestPreservesRealAlarmWithoutSnoozing() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        let real = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: Date())
        let test = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: Date(), isTest: true)
        let other = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: Date(), isTest: true)
        fixture.defaults.set(try JSONEncoder().encode([real, test, other]), forKey: "silentCryAlarmRecords")
        var active: Set = [real.episodeID, test.episodeID, other.episodeID]
        let service = SilentCryAlarmService(defaults: fixture.defaults,
            activeAlarmIDs: { Array(active) }, cancelAlarm: { active.remove($0) })
        service.receiveWatchSnooze(WatchCommand(kind: .acknowledge, eventId: test.eventID, isTest: true),
            eventID: test.eventID, duration: test.snoozeDuration)

        XCTAssertEqual(active, [real.episodeID, other.episodeID])
        XCTAssertNil(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil"))
    }

    @MainActor func testLateWatchStopTestPreservesNewerConfiguredTestAlarm() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        let now = Date(), oldEventID = UUID()
        let real = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: now)
        let newer = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: now, isTest: true)
        fixture.defaults.set(try JSONEncoder().encode([real, newer]), forKey: "silentCryAlarmRecords")
        var active: Set = [real.episodeID, newer.episodeID]
        let service = SilentCryAlarmService(defaults: fixture.defaults,
            activeAlarmIDs: { Array(active) }, cancelAlarm: { active.remove($0) })

        service.receiveWatchSnooze(
            WatchCommand(kind: .acknowledge, issuedAt: now.addingTimeInterval(-30), eventId: oldEventID, isTest: true),
            eventID: oldEventID, duration: newer.snoozeDuration)

        XCTAssertTrue(active.contains(newer.episodeID), "A stale test Snooze must not cancel the newer test alarm.")
        XCTAssertTrue(active.contains(real.episodeID))
        XCTAssertNil(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil"))
    }

    @MainActor func testWatchStopTestOnLaterRoundCancelsAlarmFromFirstRound() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        // Later rounds of one test share its episode but have new event IDs. The
        // alarm already running keeps the event of the round that scheduled it.
        let now = Date(), laterRound = UUID()
        let real = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: now.addingTimeInterval(-30))
        let test = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: now.addingTimeInterval(-30), isTest: true)
        fixture.defaults.set(try JSONEncoder().encode([real, test]), forKey: "silentCryAlarmRecords")
        var active: Set = [real.episodeID, test.episodeID]
        let service = SilentCryAlarmService(defaults: fixture.defaults,
            activeAlarmIDs: { Array(active) }, cancelAlarm: { active.remove($0) })

        service.receiveWatchSnooze(WatchCommand(kind: .acknowledge, issuedAt: now, eventId: laterRound, isTest: true),
            eventID: laterRound, duration: test.snoozeDuration)

        XCTAssertEqual(active, [real.episodeID], "Snoozing a later round must stop the test alarm, never a real one.")
        XCTAssertNil(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil"))
    }

    @MainActor func testLegacyWatchStopTestOnlyAttemptsMatchingAlarmWhenCancellationFails() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        let test = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: Date(), isTest: true)
        let other = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: Date(), isTest: true)
        fixture.defaults.set(try JSONEncoder().encode([test, other]), forKey: "silentCryAlarmRecords")
        var attempted: [UUID] = []
        let service = SilentCryAlarmService(defaults: fixture.defaults,
            activeAlarmIDs: { [other.episodeID, test.episodeID] }, cancelAlarm: {
                attempted.append($0)
                throw URLError(.unknown)
            })

        service.receiveWatchSnooze(WatchCommand(kind: .acknowledge, eventId: test.eventID),
            eventID: test.eventID, duration: test.snoozeDuration)

        XCTAssertEqual(attempted, [test.episodeID])
        XCTAssertNil(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil"))
    }

    @MainActor func testRealSnoozeKeepsMuteWhenAlarmCancellationFails() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        let real = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: Date())
        let test = SilentAlarmRecord(episodeID: UUID(), eventID: UUID(), snoozeDuration: 60, scheduledAt: Date(), isTest: true)
        fixture.defaults.set(try JSONEncoder().encode([real, test]), forKey: "silentCryAlarmRecords")
        var attempted: [UUID] = []
        let service = SilentCryAlarmService(defaults: fixture.defaults,
            activeAlarmIDs: { [test.episodeID, real.episodeID] }, cancelAlarm: {
                attempted.append($0)
                throw URLError(.unknown)
            })
        service.snoozeLocally(eventID: real.eventID, duration: real.snoozeDuration)

        XCTAssertEqual(attempted, [real.episodeID])
        XCTAssertNotNil(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil"))
        XCTAssertEqual(fixture.defaults.stringArray(forKey: "silentCryAlarmPendingAcknowledgements"), [real.eventID.uuidString])
    }

    @MainActor func testDuplicateWatchSnoozePreservesNewAlarmWorkAcrossRelaunch() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        let service = SilentCryAlarmService(defaults: fixture.defaults), first = UUID(), newer = UUID()
        service.snoozeLocally(eventID: first, duration: 60)
        await service.synchronize(using: fixture.backend,
            status: ParentStatus(paired: true, configuration: MonitoringConfiguration()), checkedAt: Date())
        service.snoozeLocally(eventID: newer, duration: 60)
        let cutoff = fixture.defaults.object(forKey: "silentCryAlarmStoppedBefore") as? Date
        let deadline = fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date
        // cancelAll() clears these receipts even when no system alarm is present.
        // A late duplicate must never reach that cancellation path.
        let receipt = try JSONSerialization.data(withJSONObject: [[
            "episodeID": UUID().uuidString, "eventID": UUID().uuidString, "cycleID": UUID().uuidString
        ]])
        fixture.defaults.set(receipt, forKey: "silentCryAlarmSchedulingReceipts")
        service.snoozeLocally(eventID: first, duration: 900)
        let relaunched = SilentCryAlarmService(defaults: fixture.defaults)
        relaunched.snoozeLocally(eventID: first, duration: 900)
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmStoppedBefore") as? Date, cutoff)
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date, deadline)
        XCTAssertEqual(fixture.defaults.stringArray(forKey: "silentCryAlarmPendingAcknowledgements"), [newer.uuidString])
        XCTAssertEqual(fixture.defaults.data(forKey: "silentCryAlarmSchedulingReceipts"), receipt)
    }

    @MainActor func testLateWatchSnoozeCountsFromTheTapAndSparesAlarmsAfterItsWindow() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Silent crying alarms require iOS 26.") }
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: "silentWatchAlarmsEnabled")
        let snoozed = UUID(), newerEpisode = UUID(), oldEpisode = UUID()
        let tapped = Date().addingTimeInterval(-600)
        let records = [
            SilentAlarmRecord(episodeID: oldEpisode, eventID: snoozed, snoozeDuration: 60, scheduledAt: tapped.addingTimeInterval(-5)),
            SilentAlarmRecord(episodeID: newerEpisode, eventID: UUID(), snoozeDuration: 60, scheduledAt: Date().addingTimeInterval(-5))
        ]
        fixture.defaults.set(try JSONEncoder().encode(records), forKey: "silentCryAlarmRecords")
        fixture.defaults.set(try JSONSerialization.data(withJSONObject: [oldEpisode, newerEpisode].map {
            ["episodeID": $0.uuidString, "eventID": UUID().uuidString, "cycleID": UUID().uuidString]
        }), forKey: "silentCryAlarmSchedulingReceipts")
        let service = SilentCryAlarmService(defaults: fixture.defaults)
        var command = WatchCommand(kind: .acknowledge, eventId: snoozed, isTest: false)
        command.issuedAt = tapped
        service.receiveWatchSnooze(command, eventID: snoozed, duration: 60)
        // The window ended nine minutes ago: nothing is muted now.
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date, tapped.addingTimeInterval(60))
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmStoppedBefore") as? Date, tapped)
        XCTAssertEqual(SilentCryAlarmSnooze(defaults: fixture.defaults).actedAt(snoozed), tapped)
        let data = try XCTUnwrap(fixture.defaults.data(forKey: "silentCryAlarmSchedulingReceipts"))
        let receipts = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: String]])
        // Either episode may still be active, so status sync decides, not this old tap.
        XCTAssertEqual(receipts.map { $0["episodeID"] }, [oldEpisode.uuidString, newerEpisode.uuidString])

        // A Snooze whose window is still running mutes only the rest of it.
        let recent = UUID(), recentTap = Date().addingTimeInterval(-30)
        command = WatchCommand(kind: .acknowledge, eventId: recent, isTest: false)
        command.issuedAt = recentTap
        service.receiveWatchSnooze(command, eventID: recent, duration: 60)
        XCTAssertEqual(fixture.defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date, recentTap.addingTimeInterval(60))
        let cleared = try XCTUnwrap(fixture.defaults.data(forKey: "silentCryAlarmSchedulingReceipts"))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: cleared) as? [Any])?.count, 0)
    }

    @MainActor func testOldQueuedTokenCannotUndoNewerRemoval() async throws {
        let fixture = try Fixture()
        let date = Date()
        _ = try await fixture.command(WatchCommand(kind: .registerToken, issuedAt: date, token: "abc"))
        _ = try await fixture.command(WatchCommand(kind: .registerToken, issuedAt: date.addingTimeInterval(2)))
        _ = try await fixture.command(WatchCommand(kind: .registerToken, issuedAt: date.addingTimeInterval(1), token: "abc"))
        let tokens = await fixture.backend.tokens
        XCTAssertEqual(tokens.count, 2)
        XCTAssertEqual(tokens.first!, "abc")
        XCTAssertNil(tokens.last!)
    }
    @MainActor func testFailedAcknowledgementRetriesAndConfirmsOnlyAfterSuccess() async throws {
        let fixture = try Fixture()
        let id = UUID()
        await fixture.backend.fail(true)
        let queued = try await fixture.command(WatchCommand(kind: .acknowledge, eventId: id))
        XCTAssertNil(queued.acknowledgedEventId)
        XCTAssertNotNil(queued.message)
        await fixture.backend.fail(false)
        let confirmed = try await fixture.command(WatchCommand(kind: .refresh))
        XCTAssertEqual(confirmed.acknowledgedEventId, id)
        let acknowledgements = await fixture.backend.acknowledgements
        XCTAssertEqual(acknowledgements, [id])
    }
    @MainActor func testListenerModeDoesNotRegisterWatchOrExposeParentStatus() async throws {
        let fixture = try Fixture()
        fixture.model.selectRole(.listener)
        let result = try await fixture.command(WatchCommand(kind: .registerToken, token: "abc"))
        XCTAssertFalse(result.parentMode)
        XCTAssertNil(result.alert)
        let tokens = await fixture.backend.tokens
        XCTAssertTrue(tokens.isEmpty)
    }
    @MainActor func testDeletedAlertIsDiscardedAndDoesNotBlockNewWatchAcknowledgements() async throws {
        let fixture = try Fixture()
        let deleted = UUID(), current = UUID()
        await fixture.backend.failAcknowledgement(deleted, status: 404)
        let resolved = try await fixture.command(WatchCommand(kind: .acknowledge, eventId: deleted))
        XCTAssertEqual(resolved.discardedAcknowledgementEventId, deleted)
        XCTAssertNil(resolved.acknowledgedEventId)
        XCTAssertNil(resolved.message)
        let next = try await fixture.command(WatchCommand(kind: .acknowledge, eventId: current))
        XCTAssertEqual(next.acknowledgedEventId, current)
        _ = try await fixture.command(WatchCommand(kind: .refresh))
        let attempts = await fixture.backend.acknowledgementAttempts
        let acknowledgements = await fixture.backend.acknowledgements
        XCTAssertEqual(attempts, [deleted, current])
        XCTAssertEqual(acknowledgements, [current])
    }

    @MainActor func testRetryableWatchAcknowledgementFailuresRemainQueued() async throws {
        for status in [401, 409, 429, 503] {
            let fixture = try Fixture()
            let first = UUID(), second = UUID()
            await fixture.backend.failAcknowledgement(first, status: status)
            _ = try await fixture.command(WatchCommand(kind: .acknowledge, eventId: first))
            let failed = try await fixture.command(WatchCommand(kind: .acknowledge, eventId: second))
            XCTAssertNil(failed.discardedAcknowledgementEventId)
            XCTAssertNil(failed.acknowledgedEventId)
            XCTAssertNotNil(failed.message)
            await fixture.backend.failAcknowledgement(first, status: nil)
            let recovered = try await fixture.command(WatchCommand(kind: .refresh))
            XCTAssertEqual(recovered.acknowledgedEventId, second)
            let acknowledgements = await fixture.backend.acknowledgements
            XCTAssertEqual(acknowledgements, [first, second])
        }
    }
    @MainActor func testWatchRegistrationFailureRemainsPendingUntilBackendRecovers() async throws {
        let fixture = try Fixture()
        await fixture.backend.fail(true)
        let failed = try await fixture.command(WatchCommand(kind: .registerToken, token: "abc"))
        XCTAssertFalse(failed.watchPushRegistered)
        XCTAssertNotNil(failed.message)
        await fixture.backend.fail(false)
        let recovered = try await fixture.command(WatchCommand(kind: .refresh))
        XCTAssertTrue(recovered.watchPushRegistered)
        let tokens = await fixture.backend.tokens
        XCTAssertEqual(tokens.count, 1)
    }

    @MainActor func testFailedReplacementCannotBeConfirmedByPreviousRegistration() async throws {
        let fixture = try Fixture()
        let setup = WatchAlertSetup()
        setup.sendRegistration = { _ in true }
        setup.updateAuthorization(true)
        setup.receivedToken("abc")
        let first = try await fixture.command(XCTUnwrap(setup.registrationCommand))
        let firstHash = try XCTUnwrap(first.watchPushTokenHash)
        XCTAssertEqual(firstHash, WatchAlertSetup.pushTokenHash("abc"))
        setup.accept(first)
        XCTAssertEqual(setup.phase, .registered)

        await fixture.backend.failWatchUpload(true)
        setup.receivedToken("new")
        let failed = try await fixture.command(XCTUnwrap(setup.registrationCommand))
        XCTAssertTrue(failed.watchPushRegistered)
        XCTAssertEqual(failed.watchPushTokenHash, firstHash)
        let message = try XCTUnwrap(failed.message)
        setup.accept(failed)
        XCTAssertEqual(setup.phase, .blocked)
        XCTAssertEqual(setup.detail, message)

        await fixture.backend.failWatchUpload(false)
        let recovered = try await fixture.command(WatchCommand(kind: .refresh))
        XCTAssertEqual(recovered.watchPushTokenHash, WatchAlertSetup.pushTokenHash("new"))
        XCTAssertNil(recovered.message)
        setup.accept(recovered)
        XCTAssertEqual(setup.phase, .registered)
    }
}
#endif
