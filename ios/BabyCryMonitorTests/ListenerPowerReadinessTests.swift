import Foundation
import XCTest
#if canImport(MonitorCore)
@testable import MonitorCore
#else
@testable import BabyCryMonitor
#endif

final class ListenerPowerReadinessTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Europe/London")!
        return value
    }
    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
    private func check(_ level: Double?, at time: String, powered: Bool? = false, fresh: Bool = true) -> ListenerPowerReadiness {
        ListenerPowerReadiness(batteryLevel: level, powerConnected: powered, fresh: fresh, now: date(time), calendar: calendar)
    }
    // Europe/London: BST (UTC+1) until 25 Oct 2026, then GMT.
    func testNightNeedsTwentyPercentAtSevenAtEightPercentPerHourPlusTheGaugeMargin() {
        // 22:00 BST -> 07:00 BST is nine hours: 20% + 5% + 9 × 8% = 97%.
        let edge = check(Double(Float(0.97)), at: "2026-10-23T21:00:00Z")
        XCTAssertEqual(edge.sleep, .night)
        XCTAssertEqual(edge.state, .onBattery)
        XCTAssertEqual(edge.projectedBatteryLevel!, 0.20, accuracy: 0.000001)
        XCTAssertTrue(check(0.95, at: "2026-10-23T21:00:00Z").needsPower)
        XCTAssertTrue(check(0.95, at: "2026-10-23T21:00:00Z").title.contains("7:00 am"))
        // Early evening needs more than a full battery.
        XCTAssertTrue(check(1.0, at: "2026-10-23T16:00:00Z").needsPower) // 17:00 BST
        XCTAssertTrue(check(1.0, at: "2026-10-23T20:00:00Z").needsPower) // 21:00 BST
        // Late night needs less: 03:00 -> 07:00 is 20% + 5% + 32% = 57%.
        XCTAssertEqual(check(Double(Float(0.60)), at: "2026-10-24T02:00:00Z").state, .onBattery)
        XCTAssertTrue(check(0.55, at: "2026-10-24T02:00:00Z").needsPower)
    }
    func testLastNightWouldHaveBeenGated() {
        // 14 Dec 2026: 30% and unplugged at 22:12 GMT; below 20% at 23:32, empty at 03:20.
        let value = check(Double(Float(0.30)), at: "2026-12-13T22:12:00Z")
        XCTAssertTrue(value.needsPower)
        XCTAssertEqual(value.belowReserveAt!.timeIntervalSince(date("2026-12-13T22:12:00Z")), 0.625 * 3600, accuracy: 60)
        let detail = value.gateDetail(calendar: calendar)
        XCTAssertTrue(detail.hasPrefix("On battery at 30%."), detail)
        let clock = { ListenerPowerReadiness.clock(self.date($0), self.calendar) }
        // 22:49, rounded down; and at the typical 6.5%/h, 02:49 rounded down.
        XCTAssertTrue(detail.contains("below 20% by \(clock("2026-12-13T22:45:00Z"))"), detail)
        XCTAssertTrue(detail.contains("runs out around \(clock("2026-12-14T02:45:00Z"))"), detail)
    }
    func testAnAlreadyLowBatterySaysOnlyWhenItRunsOut() {
        let value = check(Double(Float(0.10)), at: "2026-12-13T22:12:00Z")
        let empty = ListenerPowerReadiness.clock(date("2026-12-13T23:40:00Z"), calendar) // 22:12 + 1 h 32 m, rounded down
        XCTAssertEqual(value.gateDetail(calendar: calendar), "On battery at 10%. It typically runs out around \(empty).")
        // 25% reads as 20% after the gauge margin: already at the reserve.
        XCTAssertFalse(check(Double(Float(0.25)), at: "2026-12-13T22:12:00Z").gateDetail(calendar: calendar).contains("below 20%"))
    }
    func testDaytimeStartsAssumeATwoHourNap() {
        // 13:00 BST: 20% + 5% + 2 × 8% = 41%.
        let nap = check(Double(Float(0.45)), at: "2026-10-23T12:00:00Z")
        XCTAssertEqual(nap.sleep, .nap)
        XCTAssertEqual(nap.wakeup, date("2026-10-23T14:00:00Z"))
        XCTAssertEqual(nap.state, .onBattery)
        let low = check(0.40, at: "2026-10-23T12:00:00Z")
        XCTAssertTrue(low.needsPower)
        XCTAssertTrue(low.title.contains("2-hour nap"))
        XCTAssertTrue(low.detail.contains("2-hour nap"))
        // A battery that runs out after the nap says only when it drops below 20%.
        XCTAssertFalse(low.gateDetail(calendar: calendar).contains("runs out"))
    }
    func testNapAndNightBoundariesAreSevenAndFiveLocal() {
        XCTAssertEqual(check(0.9, at: "2026-10-23T03:59:00Z").sleep, .night) // 04:59 BST
        XCTAssertEqual(check(0.9, at: "2026-10-23T04:01:00Z").sleep, .nap)   // 05:01 BST: 07:00 is under 2 h away
        XCTAssertEqual(check(0.9, at: "2026-10-23T06:00:00Z").sleep, .nap)   // 07:00 BST
        XCTAssertEqual(check(0.9, at: "2026-10-23T15:59:00Z").sleep, .nap)   // 16:59 BST
        XCTAssertEqual(check(0.9, at: "2026-10-23T16:00:00Z").sleep, .night) // 17:00 BST
        // 16:59 with 45% passes as a nap; a minute later the night gates it.
        XCTAssertFalse(check(0.45, at: "2026-10-23T15:59:00Z").needsPower)
        XCTAssertTrue(check(0.45, at: "2026-10-23T16:00:00Z").needsPower)
    }
    func testConnectedLowBatteryPasses() {
        XCTAssertEqual(check(0.01, at: "2026-10-24T01:00:00Z", powered: true).state, .connected)
        XCTAssertEqual(check(nil, at: "2026-10-24T01:00:00Z", powered: true).state, .connected)
        XCTAssertEqual(check(0.01, at: "2026-10-23T12:00:00Z", powered: true).state, .connected)
    }
    func testStaleUnknownAndInvalidValuesAreNeutral() {
        XCTAssertEqual(check(0.01, at: "2026-10-24T01:00:00Z", fresh: false).state, .unavailable)
        XCTAssertEqual(check(0.01, at: "2026-10-24T01:00:00Z", powered: nil).state, .unavailable)
        for level: Double? in [nil, -1, 1.1, .nan, .infinity] {
            let value = check(level, at: "2026-10-24T01:00:00Z")
            XCTAssertEqual(value.state, .unavailable)
            XCTAssertFalse(value.needsPower)
        }
    }
    func testEarlyMorningStartsCoverATwoHourNap() {
        // 06:50 BST on 30%: 07:00 is ten minutes away, but a sleep then needs 41%.
        let value = check(Double(Float(0.30)), at: "2026-10-23T05:50:00Z")
        XCTAssertEqual(value.sleep, .nap)
        XCTAssertEqual(value.wakeup, date("2026-10-23T07:50:00Z"))
        XCTAssertTrue(value.needsPower)
    }
    func testAtTheReserveWithoutARunOutTimeItStillSaysWhy() {
        // A 25% nap: gated, but it typically lasts past the nap's end.
        let value = check(Double(Float(0.25)), at: "2026-10-23T12:00:00Z")
        XCTAssertTrue(value.needsPower)
        XCTAssertEqual(value.gateDetail(calendar: calendar), "On battery at 25%. It may not keep 20% until the end of a 2-hour nap.")
    }
    func testWakeupUsesLocalTimeAndSwitchesToNapsAtSeven() {
        XCTAssertEqual(check(0.9, at: "2026-10-24T03:59:59Z").wakeup, date("2026-10-24T06:00:00Z")) // 04:59:59 BST
        XCTAssertEqual(check(0.9, at: "2026-10-24T06:00:00Z").wakeup, date("2026-10-24T08:00:00Z"))
        XCTAssertEqual(check(0.9, at: "2026-10-24T23:00:00Z").wakeup, date("2026-10-25T07:00:00Z"))
    }
    func testDaylightSavingChangesUseElapsedHoursUntilLocalSeven() {
        // Spring: 23:00 to 07:00 is seven elapsed hours. Autumn: nine hours.
        let spring = check(0.2, at: "2026-03-28T23:00:00Z")
        let autumn = check(0.2, at: "2026-10-24T22:00:00Z")
        XCTAssertEqual(spring.wakeup.timeIntervalSince(date("2026-03-28T23:00:00Z")), 7 * 3600)
        XCTAssertEqual(autumn.wakeup.timeIntervalSince(date("2026-10-24T22:00:00Z")), 9 * 3600)
        // 01:00 BST on the autumn night has seven elapsed hours: 20% + 5% + 56% = 81%.
        XCTAssertTrue(check(0.80, at: "2026-10-25T00:00:00Z").needsPower)
        XCTAssertFalse(check(0.85, at: "2026-10-25T00:00:00Z").needsPower)
    }
}
