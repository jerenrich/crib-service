import Foundation
import XCTest
#if canImport(MonitorCore)
@testable import MonitorCore
#else
@testable import BabyCryMonitor
#endif

final class AlarmSharedTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let episode = UUID()

    private func payload(_ markers: [String: Any], age: Double = 0) -> [AnyHashable: Any] {
        var value: [AnyHashable: Any] = ["eventId": UUID().uuidString, "episodeId": episode.uuidString,
            "createdAt": ISO8601DateFormatter().string(from: now.addingTimeInterval(-age))]
        for (key, marker) in markers { value[key] = marker }
        return value
    }

    private func snapshot(enabled: Bool = true, extensionEnabled: Bool = true, pending: Bool = false,
                          muted: Date? = nil, stopped: Date? = nil) -> AlarmSnapshot {
        AlarmSnapshot(enabled: enabled, extensionEnabled: extensionEnabled, acknowledgementPending: pending,
                      localMutedUntil: muted, stoppedBefore: stopped, evidence: nil, snoozeDuration: 60, publishedAt: now)
    }

    func testEitherMethodMarkerIsAcceptedAndPushFlagsAreReported() throws {
        XCTAssertNotNil(SilentCryAlarmRequest(payload: payload(["alarmExtension": true]), now: now))
        XCTAssertNotNil(SilentCryAlarmRequest(payload: payload(["silentCryAlarm": true]), now: now))
        XCTAssertEqual(SilentCryAlarmRequest.payloadRejection(payload([:]), now: now), .notRequested)
        XCTAssertEqual(AlarmAttempt.flags(in: ["aps": ["content-available": 1, "mutable-content": 1]]), ["wake", "extension"])
        XCTAssertEqual(AlarmAttempt.flags(in: ["aps": ["mutable-content": 1]]), ["extension"])
        XCTAssertEqual(AlarmAttempt.flags(in: [:]), [])
    }

    @MainActor func testRearmedAlarmStopsUsingTheNewReminderAfterFirstSnooze() throws {
        let suite = "AlarmSharedTests.\(UUID())", firstID = UUID(), reminderID = UUID()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func scheduled(_ id: UUID, at time: Date) -> AlarmAttempt {
            AlarmAttempt(method: .extension, outcome: .scheduled, eventID: id, episodeID: episode,
                         isTest: false, flags: [], startedAt: time, finishedAt: time,
                         conditions: .init(lowPower: false))
        }
        let first = scheduled(firstID, at: now)
        let snooze = SilentCryAlarmSnooze(defaults: defaults)
        XCTAssertTrue(snooze.apply(eventID: firstID, duration: 60, now: now))
        defaults.set([], forKey: "silentCryAlarmPendingAcknowledgements")
        let later = now.addingTimeInterval(70)
        var records = SilentAlarmRecord.merging(first, into: [], snoozeDuration: 60)
        records = SilentAlarmRecord.merging(scheduled(reminderID, at: later), into: records, snoozeDuration: 60)
        records = SilentAlarmRecord.merging(first, into: records, snoozeDuration: 60)
        let current = try XCTUnwrap(records.first)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(current.eventID, reminderID, "Late journal entries must not restore the already handled notification")
        XCTAssertTrue(snooze.apply(eventID: current.eventID, duration: current.snoozeDuration, now: later))
        XCTAssertEqual(defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date, later.addingTimeInterval(60))
        XCTAssertFalse(snooze.apply(eventID: firstID, duration: 60, now: later), "Duplicate old actions remain idempotent")
    }

    func testExtensionStopBlocksRearmingBeforeAppConsumesTheJournal() throws {
        let request = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true]), now: now))
        let stop = AlarmAttempt(method: .extension, outcome: .stopped, eventID: UUID(), episodeID: episode,
                               isTest: false, flags: [], startedAt: now, finishedAt: now,
                               conditions: .init(lowPower: false))
        XCTAssertEqual(snapshot().stopRejection(for: request, attempts: [stop], now: now.addingTimeInterval(5)), .locallyMuted)
        XCTAssertEqual(snapshot().stopRejection(for: request, attempts: [stop], now: now.addingTimeInterval(65)), .stopped)
        var resumed = snapshot()
        resumed.handledExtensionStopKeys = [stop.key]
        XCTAssertNil(resumed.stopRejection(for: request, attempts: [stop], now: now.addingTimeInterval(5)),
                     "After the app consumes Stop, its resumed snapshot must override the journal")
        var test = stop; test.isTest = true; test.eventID = request.eventID
        XCTAssertNil(snapshot().stopRejection(for: request, attempts: [test], now: now))
    }

    /// The extension applies the app's push-only rules from the app's published state.
    func testExtensionUsesThePublishedSnapshotAndItsMethodSetting() throws {
        let request = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true], age: 2), now: now))
        XCTAssertNil(snapshot().ineligibilityReason(for: request, now: now))
        XCTAssertEqual(snapshot(extensionEnabled: false).ineligibilityReason(for: request, now: now), .methodDisabled)
        XCTAssertEqual(snapshot(enabled: false).ineligibilityReason(for: request, now: now), .disabled)
        XCTAssertEqual(snapshot(pending: true).ineligibilityReason(for: request, now: now), .acknowledgementPending)
        XCTAssertEqual(snapshot(muted: now.addingTimeInterval(60)).ineligibilityReason(for: request, now: now), .locallyMuted)
        XCTAssertEqual(snapshot(stopped: now).ineligibilityReason(for: request, now: now), .stopped)
        XCTAssertEqual(snapshot().ineligibilityReason(for: request, now: now.addingTimeInterval(61)), .stale)
    }

    func testExtensionDoesNotBlockTestPushDuringPendingRealSnooze() throws {
        let test = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true, "isTest": true]), now: now))
        let real = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true]), now: now))
        let snoozed = snapshot(pending: true, muted: now.addingTimeInterval(60), stopped: now)
        XCTAssertNil(snoozed.ineligibilityReason(for: test, now: now))
        XCTAssertEqual(snoozed.ineligibilityReason(for: real, now: now), .acknowledgementPending)
    }

    func testConnectionProblemThatEndedALongSnoozeStillRaisesTheAlarm() throws {
        func reason(_ type: String, tapped: Double, length: Double, synced: Double? = nil, serverLength: Double? = nil, pending: Bool = false) throws -> SilentCryAlarmRequest.Rejection? {
            let request = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true, "type": type]), now: now))
            let start = now.addingTimeInterval(-tapped)
            var state = snapshot(pending: pending, muted: start.addingTimeInterval(length), stopped: start)
            state.acknowledgementsSyncedAt = now.addingTimeInterval(-(synced ?? tapped))
            state.evidence = serverLength.map { .init(observedAt: now.addingTimeInterval(-30), paired: true, enabled: true, relevance: nil, mutedUntil: start.addingTimeInterval($0)) }
            return state.ineligibilityReason(for: request, now: now)
        }
        for type in ["listener_disconnected", "monitoring_failed"] {
            XCTAssertNil(try reason(type, tapped: 180, length: 900))
            XCTAssertNil(try reason(type, tapped: 180, length: 600))
            XCTAssertEqual(try reason(type, tapped: 180, length: 300), .locallyMuted, "The service keeps a short snooze")
            XCTAssertNil(try reason(type, tapped: 180, length: 300, serverLength: 1800), "Made longer on the service")
            XCTAssertEqual(try reason(type, tapped: 180, length: 300, serverLength: 300), .locallyMuted)
            XCTAssertEqual(try reason(type, tapped: 180, length: 900, synced: 1), .locallyMuted, "Already on its way when the Snooze arrived")
            XCTAssertEqual(try reason(type, tapped: 180, length: 900, synced: 400), .locallyMuted, "This Snooze has not arrived")
            XCTAssertEqual(try reason(type, tapped: 180, length: 900, pending: true), .acknowledgementPending)
        }
        XCTAssertEqual(try reason("sustained_cry", tapped: 180, length: 900), .locallyMuted)
    }

    func testScheduledOutageEndsTheSavedSnoozeForTheNextCry() throws {
        let stopped = now.addingTimeInterval(-20)
        var snoozed = snapshot(muted: stopped.addingTimeInterval(900), stopped: stopped)
        snoozed.acknowledgementsSyncedAt = stopped
        let cry = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true, "type": "sustained_cry"]), now: now))
        let oldCry = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true, "type": "sustained_cry"], age: 20), now: now))
        for type in ["listener_disconnected", "monitoring_failed"] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            try snoozed.save(to: directory)
            let outage = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true, "type": type], age: 1), now: now))
            let latest = try XCTUnwrap(AlarmSnapshot.load(from: directory))
            XCTAssertNil(latest.ineligibilityReason(for: outage, now: now))
            XCTAssertTrue(try AlarmSnapshot.clearEndedSnooze(for: outage, matching: latest, now: now, in: directory))
            let saved = try XCTUnwrap(AlarmSnapshot.load(from: directory))
            XCTAssertNil(saved.localMutedUntil)
            XCTAssertNil(saved.ineligibilityReason(for: cry, now: now), type)
            XCTAssertEqual(saved.ineligibilityReason(for: oldCry, now: now), .stopped, type)
            var republished = snoozed
            republished.publishedAt = now.addingTimeInterval(1)
            republished.extensionEnabled = false
            republished.localMutedUntil = nil
            var staleAppState = republished
            staleAppState.localMutedUntil = snoozed.localMutedUntil
            XCTAssertEqual(try staleAppState.save(to: directory), republished)
            XCTAssertEqual(AlarmSnapshot.load(from: directory), republished)
        }
    }

    @MainActor func testShorterSnoozeDoesNotInheritAnExtensionClearedDeadline() throws {
        let suite = "AlarmSharedTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let stopped = now.addingTimeInterval(-20)
        let snooze = SilentCryAlarmSnooze(defaults: defaults)
        XCTAssertTrue(snooze.apply(eventID: UUID(), duration: 900, now: stopped))
        defaults.set([], forKey: "silentCryAlarmPendingAcknowledgements")
        defaults.set(stopped, forKey: "silentCryAlarmAcknowledgementsSyncedAt")
        let muted = try XCTUnwrap(defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date)
        var snoozed = snapshot(muted: muted, stopped: stopped)
        snoozed.acknowledgementsSyncedAt = stopped
        try snoozed.save(to: directory)
        let outage = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true, "type": "listener_disconnected"]), now: now))
        XCTAssertFalse(snoozed.clearedSnooze(stoppedBefore: stopped, acknowledgementsSyncedAt: stopped, acknowledgementPending: false))
        XCTAssertTrue(try AlarmSnapshot.clearEndedSnooze(for: outage, matching: snoozed, now: now, in: directory))
        let saved = try XCTUnwrap(AlarmSnapshot.load(from: directory))
        XCTAssertFalse(saved.clearedSnooze(stoppedBefore: stopped, acknowledgementsSyncedAt: stopped, acknowledgementPending: true))
        XCTAssertFalse(saved.clearedSnooze(stoppedBefore: stopped, acknowledgementsSyncedAt: now, acknowledgementPending: false))

        if saved.clearedSnooze(stoppedBefore: defaults.object(forKey: "silentCryAlarmStoppedBefore") as? Date,
            acknowledgementsSyncedAt: defaults.object(forKey: "silentCryAlarmAcknowledgementsSyncedAt") as? Date,
            acknowledgementPending: !(defaults.stringArray(forKey: "silentCryAlarmPendingAcknowledgements") ?? []).isEmpty) {
            defaults.removeObject(forKey: "silentCryAlarmMutedUntil")
        }
        XCTAssertTrue(snooze.apply(eventID: UUID(), duration: 60, now: now))
        XCTAssertEqual(defaults.object(forKey: "silentCryAlarmMutedUntil") as? Date, now.addingTimeInterval(60))
    }

    func testOutageDoesNotClearAShortRecentlySyncedOrPendingSnooze() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stopped = now.addingTimeInterval(-20)
        let outage = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true, "type": "listener_disconnected"]), now: now))
        for (duration, synced, pending) in [(300.0, stopped, false), (900.0, now.addingTimeInterval(-5), false), (900.0, stopped, true)] {
            var state = snapshot(pending: pending, muted: stopped.addingTimeInterval(duration), stopped: stopped)
            state.acknowledgementsSyncedAt = synced
            try state.save(to: directory)
            XCTAssertFalse(try AlarmSnapshot.clearEndedSnooze(for: outage, matching: state, now: now, in: directory))
            XCTAssertEqual(AlarmSnapshot.load(from: directory), state)
        }
    }

    func testOutageClearsOnlyTheSnapshotItWasEligibleUnder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stopped = now.addingTimeInterval(-20)
        var expected = snapshot(muted: stopped.addingTimeInterval(900), stopped: stopped)
        expected.acknowledgementsSyncedAt = stopped
        let outage = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true, "type": "monitoring_failed"]), now: now))
        XCTAssertFalse(try AlarmSnapshot.clearEndedSnooze(for: outage, matching: expected, now: now, in: directory))
        XCTAssertNil(AlarmSnapshot.load(from: directory))

        try expected.save(to: directory)
        var newer = expected
        newer.publishedAt = now.addingTimeInterval(1)
        try newer.save(to: directory)
        XCTAssertFalse(try AlarmSnapshot.clearEndedSnooze(for: outage, matching: expected, now: now, in: directory))
        XCTAssertEqual(AlarmSnapshot.load(from: directory), newer)

        let lock = directory.appendingPathComponent("alarm-snapshot.json.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        XCTAssertThrowsError(try AlarmSnapshot.clearEndedSnooze(for: outage, matching: newer, now: now, in: directory))
        XCTAssertEqual(AlarmSnapshot.load(from: directory), newer)
    }

    func testSnapshotAndJournalRoundTripAndTheJournalIsBounded() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertNil(AlarmSnapshot.load(from: directory))
        try snapshot(muted: now).save(to: directory)
        XCTAssertEqual(AlarmSnapshot.load(from: directory), snapshot(muted: now))

        let journal = try XCTUnwrap(AlarmJournal.forMethod(.extension, directory: directory))
        func attempt(_ index: Int) -> AlarmAttempt {
            AlarmAttempt(method: .extension, outcome: .scheduled, reason: nil, eventID: UUID(), episodeID: episode, isTest: false,
                         flags: ["extension"], pushCreatedAt: now, startedAt: now.addingTimeInterval(Double(index) + 0.5),
                         finishedAt: now.addingTimeInterval(Double(index) + 0.75), alarmAt: now.addingTimeInterval(Double(index) + 3.75),
                         conditions: .init(charging: false, batteryLevel: 0.5, lowPower: false))
        }
        for index in 0..<(AlarmJournal.capacity + 5) { try journal.append(attempt(index)) }
        let entries = journal.read()
        XCTAssertEqual(entries.count, AlarmJournal.capacity)
        XCTAssertEqual(entries.first?.startedAt, attempt(5).startedAt)
        XCTAssertEqual(entries.last?.pushToStartMS, (AlarmJournal.capacity + 4) * 1000 + 500)
        XCTAssertEqual(entries.last?.handlerMS, 250)

        var late = attempt(0); late.outcome = .timedOut
        try journal.append(late)
        XCTAssertEqual(journal.read().last?.outcome, .timedOut)
        XCTAssertTrue(String(decoding: try Data(contentsOf: journal.url), as: UTF8.self).contains(#""outcome":"timed_out""#))
    }

    /// A `no_snapshot` rejection says why, and the extension records how old the state was.
    func testSnapshotReadReportsWhyItIsUnavailable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(AlarmSnapshot.read(from: nil).failure, .appGroupUnavailable)
        XCTAssertEqual(AlarmSnapshot.read(from: directory).failure, .missing)
        try Data("{".utf8).write(to: directory.appendingPathComponent("alarm-snapshot.json"))
        XCTAssertEqual(AlarmSnapshot.read(from: directory).failure, .undecodable)

        let request = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["alarmExtension": true], age: 2), now: now))
        var value = snapshot()
        XCTAssertFalse(value.evidenceApplies(to: request))
        value.evidence = .init(observedAt: request.createdAt.addingTimeInterval(-1), paired: true, enabled: true, relevance: nil, mutedUntil: nil)
        XCTAssertFalse(value.evidenceApplies(to: request))
        value.evidence = .init(observedAt: request.createdAt, paired: true, enabled: true, relevance: nil, mutedUntil: nil)
        XCTAssertTrue(value.evidenceApplies(to: request))
    }

    func testLockProbeReportsAvailabilityAndPreservesAnExistingProbe() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertNil(AlarmShared.protectedDataAvailable(in: nil))
        XCTAssertNil(AlarmShared.protectedDataAvailable(in: directory))

        // Exercise the shared read contract without requiring the host's Data
        // Protection keys. The iOS integration test below creates the real probe.
        let probe = directory.appendingPathComponent("lock-probe")
        let contents = Data([7])
        try contents.write(to: probe, options: .atomic)
        XCTAssertEqual(AlarmShared.protectedDataAvailable(in: directory), true)
        try AlarmShared.writeLockProbe(to: directory)
        XCTAssertEqual(try Data(contentsOf: probe), contents, "An existing probe must not be rewritten")

        try FileManager.default.removeItem(at: probe)
        try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: false)
        XCTAssertEqual(AlarmShared.protectedDataAvailable(in: directory), false, "An existing but unreadable probe is unavailable")
    }

    func testLockProbeReportsWriteFailure() throws {
        let missingDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try AlarmShared.writeLockProbe(to: missingDirectory))
        XCTAssertNil(AlarmShared.protectedDataAvailable(in: missingDirectory))
        XCTAssertNoThrow(try AlarmShared.writeLockProbe(to: nil))
    }

    #if os(iOS)
    func testLockProbeCreationUsesCompleteProtection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Throw the actual filesystem error instead of reporting only nil != true.
        try AlarmShared.writeLockProbe(to: directory)
        XCTAssertEqual(AlarmShared.protectedDataAvailable(in: directory), true)
        let probe = directory.appendingPathComponent("lock-probe")
        XCTAssertEqual(try Data(contentsOf: probe), Data([1]))
        #if !targetEnvironment(simulator)
        // Simulator storage does not report iOS Data Protection classes.
        let attributes = try FileManager.default.attributesOfItem(atPath: probe.path)
        XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .complete)
        #endif
    }
    #endif

    /// Concurrent appends keep every entry, and an unreadable journal is never replaced.
    func testJournalAppendsAreSerializedAndNeverTruncateAnUnreadableJournal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try XCTUnwrap(AlarmJournal.forMethod(.extension, directory: directory))
        let start = now
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            try? journal.append(AlarmAttempt(method: .extension, outcome: .timedOut, reason: nil, eventID: UUID(), episodeID: UUID(),
                isTest: false, flags: [], pushCreatedAt: nil, startedAt: start.addingTimeInterval(Double(index)),
                finishedAt: start.addingTimeInterval(Double(index)), alarmAt: nil, conditions: .init(lowPower: false)))
        }
        let entries = journal.read()
        XCTAssertEqual(entries.count, 40)
        XCTAssertEqual(Set(entries.map(\.key)).count, 40)

        try Data([0xFF, 0xFE]).write(to: journal.url)
        XCTAssertThrowsError(try journal.append(entries[0]))
        XCTAssertEqual(try Data(contentsOf: journal.url), Data([0xFF, 0xFE]))
    }

    func testAlarmButtonSaysItSnoozesForTheConfiguredDuration() {
        XCTAssertEqual(AlarmStopButton.title(isTest: false, snoozeDuration: 60), "Snooze 1 min")
        XCTAssertEqual(AlarmStopButton.title(isTest: false, snoozeDuration: 900), "Snooze 15 min")
        XCTAssertEqual(AlarmStopButton.title(isTest: false, snoozeDuration: 10), "Snooze 1 min")
        XCTAssertEqual(AlarmStopButton.title(isTest: true, snoozeDuration: 300), "Stop test")
        XCTAssertEqual(AlarmStopButton.systemImageName(isTest: false), "zzz")
    }

    #if !canImport(MonitorCore)
    @MainActor func testAppWakeDoesNotBlockTestPushDuringPendingRealSnooze() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("AlarmKit requires iOS 26") }
        let suite = "AlarmSharedTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = SilentCryAlarmService(defaults: defaults)
        let backend = WatchIntegrationTests.Backend(DeviceCredential(deviceId: UUID(), secret: "parent", role: .parent, registered: true))
        let snooze = SilentCryAlarmSnooze(defaults: defaults)
        let snoozed = UUID(), next = UUID()
        let test = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["silentCryAlarm": true, "isTest": true]), now: now))
        let real = try XCTUnwrap(SilentCryAlarmRequest(payload: payload(["silentCryAlarm": true]), now: now))

        let empty = await service.pendingSnoozeRejection(for: real, using: backend) { XCTFail("Nothing to flush") }
        XCTAssertNil(empty)
        XCTAssertTrue(snooze.apply(eventID: snoozed, duration: 60, now: now))
        XCTAssertTrue(snooze.apply(eventID: next, duration: 60, now: now))

        await backend.fail(true)
        let testRejection = await service.pendingSnoozeRejection(for: test, using: backend) {}
        XCTAssertNil(testRejection)
        let attemptsAfterTest = await backend.acknowledgementAttempts
        XCTAssertEqual(attemptsAfterTest, [])

        let offline = await service.pendingSnoozeRejection(for: real, using: backend) {}
        XCTAssertEqual(offline, .acknowledgementPending)
        XCTAssertEqual(snooze.actedAt(snoozed), now)

        await backend.fail(false)
        let realRejection = await service.pendingSnoozeRejection(for: real, using: backend) {}
        XCTAssertEqual(realRejection, .acknowledgementPending, "The real push stays suppressed even after sync")
        let sent = await backend.acknowledgements
        XCTAssertEqual(sent, [snoozed])
        XCTAssertNil(snooze.actedAt(snoozed))
        XCTAssertEqual(snooze.actedAt(next), now, "App wake flushes only one acknowledgement")
    }

    func testStatusDecodesAlarmMethods() throws {
        let decoder = JSONDecoder()
        let methods = try decoder.decode(ParentStatus.AlarmMethods.self, from: Data(#"{"appWake":false,"extension":true}"#.utf8))
        XCTAssertEqual(methods, ParentStatus.AlarmMethods(appWake: false, extensionMethod: true))
    }
    #endif
}

private extension Result {
    var failure: Failure? { if case .failure(let value) = self { value } else { nil } }
}
