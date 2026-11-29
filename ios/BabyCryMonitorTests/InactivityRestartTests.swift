import Foundation
import XCTest
#if canImport(MonitorCore)
@testable import MonitorCore
#else
@testable import BabyCryMonitor
#endif

final class InactivityRestartTests: XCTestCase {
    private let zero = Date(timeIntervalSince1970: 1_795_000_000)
    private func at(_ hours: Double) -> Date { zero.addingTimeInterval(hours * 3600) }

    func testObservedUnlockPredictsRestartSeventyTwoHoursLater() {
        var tracker = InactivityRestartTracker()
        let event = tracker.unlocked(at: at(1), source: .observed)
        XCTAssertEqual(tracker.predictedRestartAt, at(73))
        XCTAssertEqual(event, .unlocked(at: at(1), source: .observed, predictedRestartAt: at(73)))
    }

    func testForegroundInsideKnownUnlockedSessionDoesNotMoveThePrediction() {
        var tracker = InactivityRestartTracker()
        _ = tracker.unlocked(at: at(1), source: .observed)
        XCTAssertNil(tracker.unlocked(at: at(2), source: .foreground), "Same session: the earlier, safer unlock stays")
        XCTAssertEqual(tracker.predictedRestartAt, at(73))
        _ = tracker.locked(at: at(3))
        // Crib then stops; a later process finds the iPhone unlocked in a session it never saw begin.
        var relaunched = try! JSONDecoder().decode(InactivityRestartTracker.self, from: JSONEncoder().encode(tracker))
        XCTAssertNotNil(relaunched.unlocked(at: at(5), source: .foreground), "A lock then foreground is a new session Crib missed")
        XCTAssertEqual(relaunched.predictedRestartAt, at(77))
        XCTAssertEqual(relaunched.lastUnlockSource, .foreground)
    }

    func testForegroundIsIgnoredOnceThisProcessReceivesLockNotifications() {
        var tracker = InactivityRestartTracker()
        XCTAssertNotNil(tracker.unlocked(at: at(1), source: .foreground))
        _ = tracker.locked(at: at(2))
        // J14, 29 Nov 08:37:12: locking with Crib open reported it active 75 ms after the lock.
        XCTAssertNil(tracker.unlocked(at: at(2).addingTimeInterval(0.075), source: .foreground))
        XCTAssertEqual(tracker.predictedRestartAt, at(73))
        XCTAssertNotNil(tracker.unlocked(at: at(3), source: .observed))
        _ = tracker.locked(at: at(4))
        XCTAssertNil(tracker.unlocked(at: at(5), source: .foreground))
        XCTAssertEqual(tracker.predictedRestartAt, at(75))
        // A new process has received nothing yet, so a foreground counts again after a lock.
        var relaunched = try! JSONDecoder().decode(InactivityRestartTracker.self, from: JSONEncoder().encode(tracker))
        XCTAssertFalse(relaunched.observingLockChanges)
        XCTAssertNotNil(relaunched.unlocked(at: at(6), source: .foreground))
    }

    func testObservedUnlockAlwaysRecords() {
        var tracker = InactivityRestartTracker()
        _ = tracker.unlocked(at: at(1), source: .foreground)
        XCTAssertNotNil(tracker.unlocked(at: at(1.01), source: .observed))
        XCTAssertEqual(tracker.lastUnlockSource, .observed)
    }

    func testFirstLaunchUsesBootAsSafeLowerBoundUntilAnUnlockIsSeen() {
        var tracker = InactivityRestartTracker()
        let events = tracker.launched(bootAt: at(-10), at: at(0))
        XCTAssertEqual(tracker.predictedRestartAt, at(62), "No unlock can predate the boot")
        XCTAssertEqual(events.count, 1, "First launch has no previous boot to compare")
        XCTAssertNotNil(tracker.unlocked(at: at(0.1), source: .foreground), "The boot placeholder is replaced by a real unlock")
        XCTAssertEqual(tracker.predictedRestartAt, at(72.1))
    }

    func testRelaunchOnSameBootIgnoresSmallClockCorrections() {
        var tracker = InactivityRestartTracker()
        _ = tracker.launched(bootAt: at(-10), at: at(0))
        _ = tracker.unlocked(at: at(1), source: .observed)
        let events = tracker.launched(bootAt: at(-10).addingTimeInterval(30), at: at(2))
        XCTAssertFalse(events.contains { if case .booted = $0 { return true } else { return false } })
        XCTAssertEqual(tracker.predictedRestartAt, at(73))
    }

    func testNewBootReportsPredictionErrorAndResetsToTheBoot() {
        var tracker = InactivityRestartTracker()
        _ = tracker.launched(bootAt: at(-10), at: at(0))
        _ = tracker.unlocked(at: at(1), source: .observed)
        _ = tracker.locked(at: at(1.1))
        // The 28 Nov restart pattern: reboot 25 s after the 72 h mark, Crib relaunches after the unlock.
        let boot = at(73).addingTimeInterval(25)
        let events = tracker.launched(bootAt: boot, at: at(73.25))
        XCTAssertEqual(events.first, .booted(bootAt: boot, previousBootAt: at(-10), lastUnlockAt: at(1),
                                             lastUnlockSource: .observed, predictedRestartAt: at(73)))
        XCTAssertTrue(events[0].logLine.contains("prediction_error_s=25"), events[0].logLine)
        XCTAssertEqual(tracker.lastUnlockAt, boot)
        XCTAssertEqual(tracker.lastUnlockSource, .boot)
        XCTAssertNil(tracker.lastLockAt)
    }

    func testLogLinesUseFixedTokensAndTimestamps() {
        var tracker = InactivityRestartTracker()
        _ = tracker.launched(bootAt: at(0), at: at(0))
        let unlock = tracker.unlocked(at: at(1), source: .observed)!
        XCTAssertEqual(unlock.logLine, "device_unlocked source=observed predicted_restart_at=2026-11-21T12:06:40.000Z remaining_s=259200")
        XCTAssertEqual(tracker.locked(at: at(2)).logLine, "device_locked predicted_restart_at=2026-11-21T12:06:40.000Z remaining_s=255600")
        let state = tracker.launched(bootAt: at(0), at: at(3)).last!
        XCTAssertEqual(state.logLine, "inactivity_restart_state boot_at=2026-11-18T11:06:40.000Z last_unlock_at=2026-11-18T12:06:40.000Z"
                       + " last_unlock_source=observed predicted_restart_at=2026-11-21T12:06:40.000Z remaining_s=252000")
        XCTAssertEqual(InactivityRestartEvent.locked(at: at(0), predictedRestartAt: nil).logLine, "device_locked predicted_restart_at=unknown")
    }

    func testReportCarriesTheLatestUnlockOnlyOnceOneIsKnown() {
        var tracker = InactivityRestartTracker()
        XCTAssertNil(tracker.report)
        _ = tracker.launched(bootAt: at(-1), at: at(0))
        XCTAssertEqual(tracker.report, InactivityRestartReport(lastUnlockAt: at(-1), lastUnlockSource: .boot, bootAt: at(-1)))
        _ = tracker.unlocked(at: at(1), source: .observed)
        XCTAssertEqual(tracker.report, InactivityRestartReport(lastUnlockAt: at(1), lastUnlockSource: .observed, bootAt: at(-1)))
    }

    #if !canImport(MonitorCore)
    func testHeartbeatSendsUnlockReportOnlyToAServerThatAcceptsIt() throws {
        let report = InactivityRestartReport(lastUnlockAt: at(1), lastUnlockSource: .observed, bootAt: at(-1))
        let beat = Heartbeat(listenerId: UUID(), timestamp: at(2), monitoring: true, batteryLevel: 1, powerConnected: true,
                             state: .quiet, currentEpisode: nil, episodes: [], inactivityRestart: report)
        let features = ServerFeatures()
        features.observe("detection-pause,audio-interruption,heartbeat-start")
        XCTAssertNil(beat.compatible(with: features).inactivityRestart, "An older server rejects unknown keys")
        features.observe("detection-pause,audio-interruption,heartbeat-start,unlock-tracking")
        XCTAssertEqual(beat.compatible(with: features).inactivityRestart, report)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(beat)) as? [String: Any])
        XCTAssertEqual(json["inactivityRestart"] as? [String: String],
                       ["lastUnlockAt": "2026-11-18T12:06:40Z", "lastUnlockSource": "observed", "bootAt": "2026-11-18T10:06:40Z"])
    }
    #endif

    func testTrackerRoundTripsThroughStorage() throws {
        var tracker = InactivityRestartTracker()
        _ = tracker.launched(bootAt: at(-1), at: at(0))
        _ = tracker.unlocked(at: at(1), source: .observed)
        _ = tracker.locked(at: at(2))
        let decoded = try JSONDecoder().decode(InactivityRestartTracker.self, from: JSONEncoder().encode(tracker))
        XCTAssertEqual(decoded.lastUnlockAt, tracker.lastUnlockAt)
        XCTAssertEqual(decoded.lastUnlockSource, tracker.lastUnlockSource)
        XCTAssertEqual(decoded.lastLockAt, tracker.lastLockAt)
        XCTAssertEqual(decoded.bootAt, tracker.bootAt)
        XCTAssertFalse(decoded.observingLockChanges)
    }
}
