import Foundation
import XCTest
#if canImport(MonitorCore)
@testable import MonitorCore
#else
@testable import BabyCryMonitor
#endif

final class WatchAlertStateTests: XCTestCase {
    private func notificationFixture() -> (WatchCryAlert, Date, WatchSnapshot) {
        let created = Date(timeIntervalSince1970: 1000)
        let alert = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: created,
                                  createdAt: created, duration: 5, isTest: false)
        let delivered = created.addingTimeInterval(1)
        let checked = created.addingTimeInterval(5)
        let snapshot = WatchSnapshot(updatedAt: checked, parentMode: true, paired: true, statusAvailable: true,
                                     notificationRelevance: NotificationRelevance(), notificationsCheckedAt: checked)
        return (alert, delivered, snapshot)
    }

    func testNotificationPresentationUpdatesOnlyFromAuthoritativeRelevance() {
        let (alert, delivered, resolved) = notificationFixture()
        var active = resolved
        active.notificationRelevance?.cryEpisodeIDs = [alert.episodeId]
        XCTAssertFalse(active.notificationIsInactive(alert, deliveredAt: delivered))
        XCTAssertTrue(resolved.notificationIsInactive(alert, deliveredAt: delivered))
        var unavailable = resolved; unavailable.statusAvailable = false
        XCTAssertFalse(unavailable.notificationIsInactive(alert, deliveredAt: delivered))
        var legacy = resolved; legacy.notificationRelevance = nil
        XCTAssertFalse(legacy.notificationIsInactive(alert, deliveredAt: delivered))
        var unchecked = resolved; unchecked.notificationsCheckedAt = nil
        XCTAssertFalse(unchecked.notificationIsInactive(alert, deliveredAt: delivered))
        var unpaired = resolved; unpaired.paired = false
        XCTAssertFalse(unpaired.notificationIsInactive(alert, deliveredAt: delivered))
        var wrongRole = resolved; wrongRole.parentMode = false
        XCTAssertFalse(wrongRole.notificationIsInactive(alert, deliveredAt: delivered))
    }

    @MainActor func testNewConnectionProblemShowsDuringALongSnoozeButCryingDoesNot() throws {
        let suite = "WatchAlertStateTests.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let state = WatchAlertState(defaults: defaults, currentTime: { now })
        state.acceptAlert(from: WatchSnapshot(statusAvailable: true, alertsMutedUntil: now.addingTimeInterval(1500), alertsMutedAt: now.addingTimeInterval(-300)))
        func alert(_ type: String?, _ offset: TimeInterval) -> WatchCryAlert {
            WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: now.addingTimeInterval(offset), createdAt: now.addingTimeInterval(offset),
                          duration: 0, isTest: false, type: type)
        }
        state.receive(alert(nil, -1)); XCTAssertNil(state.alert)
        // Sent before the snooze began, so it was snoozed too.
        state.receive(alert("listener_disconnected", -400)); XCTAssertNil(state.alert)
        for type in ["listener_disconnected", "monitoring_failed"] {
            let problem = alert(type, -1)
            state.receive(problem); XCTAssertEqual(state.alert?.eventId, problem.eventId)
            state.acknowledgeCurrent()
            state.receive(problem); XCTAssertNil(state.alert)
            state.confirmAcknowledgement(problem.eventId)
        }
    }

    @MainActor func testCryingAlertsReturnOnTheWatchOnceAConnectionProblemEndsALongSnooze() throws {
        for (length, returns) in [(1800.0, true), (300, false)] {
            let suite = "WatchAlertStateTests.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let start = Date()
            var now = start
            let state = WatchAlertState(defaults: defaults, currentTime: { now })
            func alert(_ type: String?, _ offset: TimeInterval, episode: UUID = UUID()) -> WatchCryAlert {
                WatchCryAlert(eventId: UUID(), episodeId: episode, startedAt: start, createdAt: start.addingTimeInterval(offset), duration: 0, isTest: false, type: type)
            }
            let cry = alert(nil, -1)
            state.receive(cry); state.acknowledgeCurrent(); state.confirmAcknowledgement(cry.eventId)
            let stale = WatchSnapshot(statusAvailable: true, alertsMutedUntil: start.addingTimeInterval(length), alertsMutedAt: start)
            state.acceptAlert(from: stale)
            now = start.addingTimeInterval(100)
            state.receive(alert("listener_disconnected", 100)); XCTAssertEqual(state.alert?.type, "listener_disconnected")
            // The phone has not reached the service, and the Watch app has restarted.
            state.acceptAlert(from: stale)
            let restarted = WatchAlertState(defaults: defaults, currentTime: { now })
            restarted.acceptAlert(from: stale)
            now = start.addingTimeInterval(200)
            restarted.receive(alert(nil, 90)); XCTAssertNil(restarted.alert, "Created before the snooze ended")
            let again = alert(nil, 200, episode: cry.episodeId)
            restarted.receive(again); XCTAssertEqual(restarted.alert?.eventId, returns ? again.eventId : nil)
            guard returns else { continue }
            // Snoozing that alert works, and keeps working while the phone is behind.
            restarted.acknowledgeCurrent(); XCTAssertNil(restarted.alert); XCTAssertTrue(restarted.acknowledgementPending)
            restarted.acceptAlert(from: stale)
            restarted.receive(alert(nil, 210, episode: cry.episodeId)); XCTAssertNil(restarted.alert)
        }
    }

    @MainActor func testWatchSnoozeDeadlineDisappearsWhenAnOutageEndsTheSnooze() throws {
        let suite = "WatchAlertStateTests.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let endedAt = start.addingTimeInterval(300)
        let state = WatchAlertState(defaults: defaults, currentTime: { endedAt })
        let stale = WatchSnapshot(statusAvailable: true, alertsMutedUntil: start.addingTimeInterval(900), alertsMutedAt: start)
        state.acceptAlert(from: stale)
        XCTAssertEqual(state.effectiveSnoozeDeadline(for: stale), stale.alertsMutedUntil)

        let outage = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: endedAt, createdAt: endedAt,
                                  duration: 0, isTest: false, type: "listener_disconnected")
        state.receive(outage, snapshot: stale)
        XCTAssertEqual(state.alert?.eventId, outage.eventId)
        XCTAssertNil(state.effectiveSnoozeDeadline(for: stale), "The phone's old deadline should not offer snooze controls")

        state.acceptAlert(from: stale)
        let restarted = WatchAlertState(defaults: defaults, currentTime: { endedAt })
        XCTAssertNil(restarted.effectiveSnoozeDeadline(for: stale), "The old deadline can also come from the cached phone snapshot")

        let newStart = endedAt.addingTimeInterval(60)
        let newer = WatchSnapshot(statusAvailable: true, alertsMutedUntil: newStart.addingTimeInterval(900), alertsMutedAt: newStart)
        restarted.acceptAlert(from: newer)
        XCTAssertEqual(restarted.effectiveSnoozeDeadline(for: newer), newer.alertsMutedUntil)

        let sameDeadline = WatchSnapshot(statusAvailable: true, alertsMutedUntil: stale.alertsMutedUntil, alertsMutedAt: newStart)
        restarted.acceptAlert(from: sameDeadline)
        XCTAssertEqual(restarted.effectiveSnoozeDeadline(for: sameDeadline), stale.alertsMutedUntil)
    }

    /// The connection alert came while the Watch app was closed, so it never saw the end.
    @MainActor func testWatchSnoozeWorksOnAnAlertSentAfterAnUnseenEndOfTheSnooze() throws {
        let suite = "WatchAlertStateTests.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(), episode = UUID()
        var now = start
        let state = WatchAlertState(defaults: defaults, currentTime: { now })
        func cry(_ offset: TimeInterval) -> WatchCryAlert {
            WatchCryAlert(eventId: UUID(), episodeId: episode, startedAt: start, createdAt: start.addingTimeInterval(offset), duration: 0, isTest: false)
        }
        let first = cry(-5)
        state.receive(first); state.acknowledgeCurrent(); state.confirmAcknowledgement(first.eventId)
        state.acceptAlert(from: WatchSnapshot(statusAvailable: true, alertsMutedUntil: start.addingTimeInterval(1800), alertsMutedAt: start))
        now = start.addingTimeInterval(600)
        state.handleNotification(cry(-1), acknowledging: true)
        XCTAssertFalse(state.acknowledgementPending, "An old notification must not start another snooze")
        var sent: [UUID?] = []
        state.sendAcknowledgement = { sent.append($0.eventId) }
        let again = cry(600)
        state.handleNotification(again, acknowledging: true)
        XCTAssertTrue(state.acknowledgementPending); XCTAssertEqual(sent, [again.eventId])
        state.handleNotification(cry(601), acknowledging: true)
        XCTAssertEqual(sent.count, 1, "Snoozed again from that tap")
    }

    func testStatusFetchCannotRetireAPushThatArrivesDuringTheFetch() {
        let (alert, delivered, snapshot) = notificationFixture()
        var beforeArrival = snapshot
        beforeArrival.notificationsCheckedAt = delivered.addingTimeInterval(-0.1)
        XCTAssertFalse(beforeArrival.notificationIsInactive(alert, deliveredAt: delivered))
        let newer = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: delivered,
                                  createdAt: snapshot.updatedAt.addingTimeInterval(1), duration: 5, isTest: false)
        XCTAssertFalse(snapshot.notificationIsInactive(newer, deliveredAt: delivered))
        XCTAssertFalse(snapshot.notificationIsInactive(alert, deliveredAt: nil))
        XCTAssertFalse(snapshot.notificationIsInactive(alert, deliveredAt: Date(timeIntervalSince1970: .nan)))
    }

    func testTestAlertsAreMatchedByEventAndRealRemindersByEpisode() {
        let (real, delivered, snapshot) = notificationFixture()
        let test = WatchCryAlert(eventId: UUID(), episodeId: real.episodeId, startedAt: real.startedAt,
                                 createdAt: real.createdAt, duration: 5, isTest: true)
        var relevant = snapshot
        relevant.notificationRelevance = NotificationRelevance(cryEpisodeIDs: [real.episodeId], testEventIDs: [test.eventId])
        XCTAssertFalse(relevant.notificationIsInactive(real, deliveredAt: delivered))
        XCTAssertFalse(relevant.notificationIsInactive(test, deliveredAt: delivered))
        relevant.notificationRelevance?.testEventIDs = []
        XCTAssertTrue(relevant.notificationIsInactive(test, deliveredAt: delivered))
        XCTAssertFalse(relevant.notificationIsInactive(real, deliveredAt: delivered))
    }

    @MainActor func testOpeningRetainedReminderKeepsLatestAlertInActiveEpisode() throws {
        let (old, delivered, resolved) = notificationFixture()
        let now = old.createdAt.addingTimeInterval(301)
        let current = WatchCryAlert(eventId: UUID(), episodeId: old.episodeId, startedAt: old.startedAt,
                                    createdAt: now, duration: 5, isTest: false)
        var active = resolved
        active.updatedAt = now
        active.notificationsCheckedAt = now
        active.notificationRelevance?.cryEpisodeIDs = [old.episodeId]

        for selectedFromSnapshot in [false, true] {
            let fixture = try Fixture()
            let state = fixture.makeState(currentTime: { now })
            if selectedFromSnapshot {
                active.alert = current
                state.acceptAlert(from: active)
            } else {
                state.receive(current, snapshot: active, deliveredAt: now)
            }
            XCTAssertEqual(state.alert?.eventId, current.eventId)
            XCTAssertTrue(state.handleNotification(old, acknowledging: false, snapshot: active, deliveredAt: delivered))
            XCTAssertEqual(state.alert?.eventId, current.eventId, "Selected from snapshot: \(selectedFromSnapshot)")
        }
    }

    @MainActor func testOpeningEqualTimestampOrNewerReminderUpdatesCurrentAlert() throws {
        let (initial, delivered, resolved) = notificationFixture()
        let fixture = try Fixture()
        let state = fixture.makeState()
        var active = resolved
        active.notificationRelevance?.cryEpisodeIDs = [initial.episodeId]
        state.receive(initial, snapshot: active, deliveredAt: delivered)

        for offset: TimeInterval in [0, 1] {
            let incoming = WatchCryAlert(eventId: UUID(), episodeId: initial.episodeId, startedAt: initial.startedAt,
                                         createdAt: initial.createdAt.addingTimeInterval(offset), duration: 5, isTest: false)
            XCTAssertTrue(state.handleNotification(incoming, acknowledging: false, snapshot: active,
                                                   deliveredAt: delivered.addingTimeInterval(offset)))
            XCTAssertEqual(state.alert?.eventId, incoming.eventId)
        }
    }

    @MainActor func testEmptyStatusStartedBeforeWatchPushDoesNotClearAlert() throws {
        let fixture = try Fixture()
        let state = fixture.makeState()
        let (alert, delivered, resolved) = notificationFixture()
        var slow = resolved
        slow.notificationsCheckedAt = delivered.addingTimeInterval(-0.1)
        state.receive(alert, deliveredAt: delivered)

        state.acceptAlert(from: slow)
        XCTAssertEqual(state.alert?.eventId, alert.eventId, "Publication after delivery does not make an older poll authoritative")

        state.acceptAlert(from: resolved)
        XCTAssertNil(state.alert, "A successful empty check started after delivery should clear the alert")
    }

    @MainActor func testUnavailableOrUncheckedStatusDoesNotClearWatchPush() throws {
        let fixture = try Fixture()
        let state = fixture.makeState()
        let (alert, delivered, resolved) = notificationFixture()
        state.receive(alert, deliveredAt: delivered)

        var unavailable = resolved; unavailable.statusAvailable = false
        state.acceptAlert(from: unavailable)
        XCTAssertEqual(state.alert?.eventId, alert.eventId)

        var unchecked = resolved; unchecked.notificationsCheckedAt = nil
        state.acceptAlert(from: unchecked)
        XCTAssertEqual(state.alert?.eventId, alert.eventId)
    }

    @MainActor func testResolvedNotificationCannotResurrectAnAlertOrSnoozeANewerEpisode() throws {
        let fixture = try Fixture(); fixture.activated = true
        let state = fixture.makeState()
        let (old, delivered, resolved) = notificationFixture()
        let current = fixture.alert()
        state.dismissTestNotification = { _ in XCTFail("An inactive notification must not trigger cleanup") }
        state.receive(current)
        state.receive(old, snapshot: resolved, deliveredAt: delivered)
        XCTAssertEqual(state.alert, current)
        XCTAssertFalse(state.handleNotification(old, acknowledging: false, snapshot: resolved, deliveredAt: delivered))
        XCTAssertFalse(state.handleNotification(old, acknowledging: true, snapshot: resolved, deliveredAt: delivered))
        XCTAssertEqual(state.alert, current)
        XCTAssertFalse(state.acknowledgementPending)
        XCTAssertTrue(fixture.commands.isEmpty)
        XCTAssertNil(fixture.defaults.object(forKey: "localCryAlertsMutedUntil"))
    }

    @MainActor func testOfflineUnknownNotificationStillAllowsAnAcknowledgement() throws {
        let fixture = try Fixture(); fixture.activated = true
        let state = fixture.makeState()
        let (alert, delivered, resolved) = notificationFixture()
        var unknown = resolved; unknown.statusAvailable = false
        state.receive(alert, snapshot: unknown, deliveredAt: delivered)
        XCTAssertEqual(state.alert, alert)
        XCTAssertTrue(state.handleNotification(alert, acknowledging: true, snapshot: unknown, deliveredAt: delivered))
        XCTAssertEqual(fixture.commands.last?.eventId, alert.eventId)
    }

    @MainActor func testDurableAcknowledgementsKeepRealAndTestClassification() throws {
        let fixture = try Fixture()
        var state = fixture.makeState()
        let real = fixture.alert()
        let test = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: Date(), createdAt: Date(), duration: 0, isTest: true)
        state.handleNotification(real, acknowledging: true)
        state.handleNotification(test, acknowledging: true)
        state = fixture.makeState()
        fixture.activated = true
        state.retryPendingAcknowledgement()
        XCTAssertEqual(fixture.commands.last?.isTest, false)
        state.confirmAcknowledgement(real.eventId)
        XCTAssertEqual(fixture.commands.last?.isTest, true)
        state.confirmAcknowledgement(test.eventId)
        XCTAssertTrue((fixture.defaults.dictionary(forKey: "pendingAcknowledgementTests") ?? [:]).isEmpty)
    }

    @MainActor func testQueuedSnoozeKeepsItsTapTimeAcrossRetriesAndRelaunch() throws {
        let fixture = try Fixture()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var state = fixture.makeState(currentTime: { now })
        let real = fixture.alert()
        state.handleNotification(real, acknowledging: true)
        now = now.addingTimeInterval(3600)
        state = fixture.makeState(currentTime: { now })
        fixture.activated = true
        state.retryPendingAcknowledgement()
        XCTAssertEqual(fixture.commands.last?.eventId, real.eventId)
        XCTAssertEqual(fixture.commands.last?.issuedAt, Date(timeIntervalSince1970: 1_800_000_000),
                       "The server snoozes from the tap, not from this late delivery")
        state.confirmAcknowledgement(real.eventId)
        XCTAssertTrue((fixture.defaults.dictionary(forKey: "pendingAcknowledgementTimes") ?? [:]).isEmpty)
    }

    @MainActor func testEarlyResumeAllowsNewRemindersButKeepsOldNotificationsDismissed() throws {
        let fixture = try Fixture()
        var now = Date()
        let state = WatchAlertState(defaults: fixture.defaults, currentTime: { now })
        let initial = fixture.alert()
        state.receive(initial); state.acknowledgeCurrent(); state.confirmAcknowledgement(initial.eventId)
        state.acceptAlert(from: WatchSnapshot(statusAvailable: true, alertsMutedUntil: now.addingTimeInterval(60)))
        now = now.addingTimeInterval(10)
        state.acceptAlert(from: WatchSnapshot(statusAvailable: true, alertsMutedUntil: now))
        state.receive(initial)
        XCTAssertNil(state.alert)
        let reminder = WatchCryAlert(eventId: UUID(), episodeId: initial.episodeId, startedAt: initial.startedAt,
                                     createdAt: now.addingTimeInterval(1), duration: 300, isTest: false)
        state.receive(reminder)
        XCTAssertEqual(state.alert?.eventId, reminder.eventId)
    }

    @MainActor func testDiscardedAcknowledgementAdvancesDurableQueueWithoutMutingNewAlerts() throws {
        let fixture = try Fixture()
        let deleted = fixture.alert(), current = fixture.alert()
        var state = fixture.makeState()
        state.handleNotification(deleted, acknowledging: true)
        state.handleNotification(current, acknowledging: true)
        state = fixture.makeState()
        fixture.activated = true
        let encoded = try JSONEncoder().encode(WatchSnapshot(discardedAcknowledgementEventId: deleted.eventId))
        state.resolveAcknowledgements(from: try JSONDecoder().decode(WatchSnapshot.self, from: encoded))
        XCTAssertTrue(state.acknowledgementPending)
        XCTAssertEqual(fixture.commands.last?.eventId, current.eventId)
        state.resolveAcknowledgements(from: WatchSnapshot(acknowledgedEventId: current.eventId))
        XCTAssertFalse(fixture.makeState().acknowledgementPending)
        state.acceptAlert(from: WatchSnapshot(statusAvailable: true))
        let next = fixture.alert()
        state.receive(next)
        XCTAssertEqual(state.alert, next)
    }
    @MainActor final class Fixture {
        let suite = "WatchAlertStateTests.\(UUID())"
        let defaults: UserDefaults
        var activated = false
        var commands: [WatchCommand] = []

        init() throws { defaults = try XCTUnwrap(UserDefaults(suiteName: suite)) }
        deinit { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        func makeState(currentTime: @escaping () -> Date = Date.init) -> WatchAlertState {
            let state = WatchAlertState(defaults: defaults, currentTime: currentTime)
            state.sendAcknowledgement = { [weak self] command in
                guard let self, self.activated else { return }
                self.commands.append(command)
            }
            return state
        }

        func alert(episodeID: UUID = UUID()) -> WatchCryAlert {
            WatchCryAlert(eventId: UUID(), episodeId: episodeID, startedAt: Date().addingTimeInterval(-300),
                          createdAt: Date(), duration: 300, isTest: false)
        }
    }

    @MainActor func testAcknowledgingRetainedNotificationDoesNotDismissNewAlert() throws {
        let fixture = try Fixture()
        fixture.activated = true
        let state = fixture.makeState()
        let old = fixture.alert()
        state.receive(old)
        state.acknowledgeCurrent()
        state.confirmAcknowledgement(old.eventId)
        state.acceptAlert(from: WatchSnapshot(statusAvailable: true, alertsMutedUntil: Date()))
        let current = fixture.alert()
        state.receive(current)
        var dismissals: [UUID] = []
        state.dismissTestNotification = { dismissals.append($0) }

        // Notification Center can retain an episode already acknowledged in the app.
        state.handleNotification(old, acknowledging: true)

        XCTAssertTrue(dismissals.isEmpty, "Duplicate Snooze must not remove newer real notifications")
        XCTAssertEqual(state.alert, current)
        XCTAssertEqual(fixture.commands.map(\.eventId), [old.eventId])
        XCTAssertFalse(state.acknowledgementPending)
        state.acceptAlert(from: WatchSnapshot(alert: current))
        XCTAssertEqual(state.alert, current)
    }

    @MainActor func testWatchSnoozeWithStaleStateDefersCleanupForSameEpisodeReminder() throws {
        let fixture = try Fixture()
        fixture.activated = true
        let state = fixture.makeState()
        let current = fixture.alert()
        let earlier = current.createdAt.addingTimeInterval(-120)
        let old = WatchCryAlert(eventId: UUID(), episodeId: current.episodeId, startedAt: current.startedAt,
                               createdAt: earlier, duration: current.duration, isTest: false)
        let snapshot = WatchSnapshot(parentMode: true, paired: true, statusAvailable: true,
                                     notificationRelevance: NotificationRelevance(cryEpisodeIDs: [current.episodeId]),
                                     notificationsCheckedAt: current.createdAt, alert: current)
        state.receive(current, deliveredAt: current.createdAt)
        var dismissals: [UUID] = []
        state.dismissTestNotification = { dismissals.append($0) }

        XCTAssertTrue(state.handleNotification(old, acknowledging: true, snapshot: snapshot, deliveredAt: earlier))

        XCTAssertEqual(fixture.commands.map(\.eventId), [old.eventId])
        XCTAssertTrue(dismissals.isEmpty, "A queued real Snooze must wait for server relevance before removing notifications")
    }

    @MainActor func testSnoozingOlderNotificationClearsEveryCryingEpisode() throws {
        let fixture = try Fixture()
        fixture.activated = true
        let state = fixture.makeState()
        let old = fixture.alert(), current = fixture.alert()
        state.receive(current)

        state.handleNotification(old, acknowledging: true)

        XCTAssertNil(state.alert)
        XCTAssertEqual(fixture.commands.map(\.eventId), [old.eventId])
        state.receive(fixture.alert(episodeID: old.episodeId))
        XCTAssertNil(state.alert)
        let restored = fixture.makeState()
        restored.receive(current)
        XCTAssertNil(restored.alert)
        let test = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: Date(), createdAt: Date(), duration: 5, isTest: true)
        restored.receive(test)
        XCTAssertEqual(restored.alert, test)
    }

    @MainActor func testAcknowledgementBeforeActivationIsReplayedAndWaitsForConfirmation() throws {
        let fixture = try Fixture()
        let state = fixture.makeState()
        let alert = fixture.alert()
        state.handleNotification(alert, acknowledging: true)

        XCTAssertNil(state.alert)
        XCTAssertTrue(state.acknowledgementPending)
        XCTAssertTrue(fixture.commands.isEmpty)
        XCTAssertEqual(fixture.defaults.stringArray(forKey: "pendingAcknowledgements"), [alert.eventId.uuidString])

        fixture.activated = true
        state.retryPendingAcknowledgement()
        XCTAssertEqual(fixture.commands.map(\.eventId), [alert.eventId])
        XCTAssertEqual(fixture.commands.first?.kind, .acknowledge)
        XCTAssertTrue(state.acknowledgementPending)
        state.confirmAcknowledgement(UUID())
        XCTAssertTrue(state.acknowledgementPending)
        state.confirmAcknowledgement(alert.eventId)
        XCTAssertFalse(state.acknowledgementPending)
        state.retryPendingAcknowledgement()
        XCTAssertEqual(fixture.commands.count, 1)
    }

    @MainActor func testRelaunchRestoresUnsentAcknowledgementAndSilencedEpisode() throws {
        let fixture = try Fixture()
        let alert = fixture.alert()
        fixture.makeState().handleNotification(alert, acknowledging: true)

        let restored = fixture.makeState()
        XCTAssertTrue(restored.acknowledgementPending)
        restored.receive(alert)
        XCTAssertNil(restored.alert)
        fixture.activated = true
        restored.retryPendingAcknowledgement()
        XCTAssertEqual(fixture.commands.map(\.eventId), [alert.eventId])
        restored.confirmAcknowledgement(alert.eventId)
        XCTAssertFalse(fixture.makeState().acknowledgementPending)
    }

    @MainActor func testReconnectRetriesUnconfirmedAcknowledgementWithSameEventID() throws {
        let fixture = try Fixture()
        fixture.activated = true
        let state = fixture.makeState()
        let alert = fixture.alert()
        state.handleNotification(alert, acknowledging: true)
        fixture.activated = false
        state.retryPendingAcknowledgement()
        fixture.activated = true
        state.retryPendingAcknowledgement()

        XCTAssertEqual(fixture.commands.map(\.eventId), [alert.eventId, alert.eventId])
        XCTAssertTrue(state.acknowledgementPending)
    }

    @MainActor func testMultipleOfflineAcknowledgementsSurviveRelaunchAndConfirmInOrder() throws {
        let fixture = try Fixture()
        let state = fixture.makeState()
        let first = fixture.alert(), second = fixture.alert()
        state.handleNotification(first, acknowledging: true)
        state.handleNotification(second, acknowledging: true)

        let restored = fixture.makeState()
        fixture.activated = true
        restored.retryPendingAcknowledgement()
        XCTAssertEqual(fixture.commands.map(\.eventId), [first.eventId])
        restored.confirmAcknowledgement(first.eventId)
        XCTAssertTrue(restored.acknowledgementPending)
        XCTAssertEqual(fixture.commands.map(\.eventId), [first.eventId, second.eventId])
        restored.confirmAcknowledgement(first.eventId)
        XCTAssertEqual(fixture.commands.count, 2)
        restored.confirmAcknowledgement(second.eventId)
        XCTAssertFalse(restored.acknowledgementPending)
        XCTAssertFalse(fixture.makeState().acknowledgementPending)
    }

    @MainActor func testLegacyPendingAcknowledgementMigratesWithoutBeingLostOrResurrected() throws {
        let fixture = try Fixture()
        let eventID = UUID()
        fixture.defaults.set(eventID.uuidString, forKey: "pendingAcknowledgement")
        let state = fixture.makeState()
        XCTAssertTrue(state.acknowledgementPending)
        XCTAssertNil(fixture.defaults.string(forKey: "pendingAcknowledgement"))
        fixture.activated = true
        state.retryPendingAcknowledgement()
        XCTAssertEqual(fixture.commands.map(\.eventId), [eventID])
        state.confirmAcknowledgement(eventID)
        XCTAssertFalse(fixture.makeState().acknowledgementPending)
    }

    @MainActor func testTestAcknowledgementKeepsCurrentCryingAlert() throws {
        let fixture = try Fixture(), state = fixture.makeState()
        let current = fixture.alert()
        state.receive(current)
        let test = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: Date(), createdAt: Date(), duration: 5, isTest: true)
        var dismissals: [UUID] = []
        state.dismissTestNotification = { dismissals.append($0) }
        state.handleNotification(test, acknowledging: true)
        XCTAssertEqual(dismissals, [test.eventId])
        XCTAssertEqual(state.alert, current)
    }

    @MainActor func testOpeningNotificationStillShowsAlertAndCurrentAcknowledgementSilencesRepeats() throws {
        let fixture = try Fixture()
        fixture.activated = true
        let state = fixture.makeState()
        let alert = fixture.alert()
        state.handleNotification(alert, acknowledging: false)
        XCTAssertEqual(state.alert, alert)
        XCTAssertTrue(fixture.commands.isEmpty)

        state.acknowledgeCurrent()
        XCTAssertNil(state.alert)
        XCTAssertEqual(fixture.commands.map(\.eventId), [alert.eventId])
        state.receive(fixture.alert(episodeID: alert.episodeId))
        state.acceptAlert(from: WatchSnapshot(alert: alert))
        XCTAssertNil(state.alert)
    }
    @MainActor func testSameEpisodeCanAlertAgainAfterFiveMinuteMute() throws {
        let fixture = try Fixture()
        let now = Date(timeIntervalSince1970: 1000)
        let state = WatchAlertState(defaults: fixture.defaults, currentTime: { now })
        let initial = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: now,
                                    createdAt: now, duration: 5, isTest: false)
        state.acceptAlert(from: WatchSnapshot(snoozeDuration: 300))
        state.receive(initial); state.acknowledgeCurrent()
        state.confirmAcknowledgement(initial.eventId)
        let before = WatchCryAlert(eventId: UUID(), episodeId: initial.episodeId, startedAt: now,
                                   createdAt: now.addingTimeInterval(299), duration: 5, isTest: false)
        state.receive(before); XCTAssertNil(state.alert)
        let after = WatchCryAlert(eventId: UUID(), episodeId: initial.episodeId, startedAt: now,
                                  createdAt: now.addingTimeInterval(300), duration: 5, isTest: false)
        state.receive(after); XCTAssertEqual(state.alert, after)
        // Retained pre-mute notifications never restart the old alert.
        state.receive(initial); XCTAssertEqual(state.alert, after)
    }

    @MainActor func testDefaultSnoozeIsFiveMinutesAndNewSettingsDoNotChangeExistingSnooze() throws {
        let fixture = try Fixture()
        let now = Date(timeIntervalSince1970: 1000)
        let state = WatchAlertState(defaults: fixture.defaults, currentTime: { now })
        let initial = WatchCryAlert(eventId: UUID(), episodeId: UUID(), startedAt: now, createdAt: now, duration: 5, isTest: false)
        state.receive(initial); state.acknowledgeCurrent(); state.confirmAcknowledgement(initial.eventId)
        state.acceptAlert(from: WatchSnapshot(snoozeDuration: 60))
        let before = WatchCryAlert(eventId: UUID(), episodeId: initial.episodeId, startedAt: now,
                                   createdAt: now.addingTimeInterval(299), duration: 5, isTest: false)
        state.receive(before); XCTAssertNil(state.alert)
        let after = WatchCryAlert(eventId: UUID(), episodeId: initial.episodeId, startedAt: now,
                                  createdAt: now.addingTimeInterval(300), duration: 5, isTest: false)
        state.receive(after); XCTAssertEqual(state.alert, after)
    }

}
