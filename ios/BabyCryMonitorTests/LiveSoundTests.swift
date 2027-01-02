import XCTest
#if canImport(MonitorCore)
@testable import MonitorCore
#else
@testable import BabyCryMonitor
#endif

final class LiveSoundTests: XCTestCase {
    private func frame(at time: TimeInterval = 100) -> SoundLevelFrame {
        SoundLevelFrame(sampledAt: time, levels: (0..<120).map { -80 + Double($0 % 20) },
                        threshold: -45, state: .crying, episodeStartedAt: 95, alertDuration: 30)
    }
    func testFramePreservesNurseryWindowAndAppliedThresholdThroughTransport() throws {
        let value = frame()
        let received = try JSONDecoder().decode(SoundLevelFrame.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(received, value)
        XCTAssertTrue(received.isValid)
        XCTAssertEqual(received.episodeDuration, 5)
        XCTAssertEqual(received.levels.count, 120)
    }
    func testInvalidLevelsThresholdsAndEpisodeDatesAreRejected() {
        var value = frame(); value.levels[0] = .nan; XCTAssertFalse(value.isValid)
        value = frame(); value.levels[0] = 1; XCTAssertFalse(value.isValid)
        value = frame(); value.levels.removeLast(); XCTAssertFalse(value.isValid)
        value = frame(); value.threshold = -100; XCTAssertFalse(value.isValid)
        value = frame(); value.episodeStartedAt = 101; XCTAssertFalse(value.isValid)
        value = frame(); value.alertDuration = .infinity; XCTAssertFalse(value.isValid)
    }
    func testFrozenReplayedAndDisconnectedReadingsCannotRemainLive() {
        let now = Date(timeIntervalSince1970: 1_000)
        var state = RemoteSoundState()
        XCTAssertFalse(state.isLive(at: now))
        state.receive(frame(), at: now)
        XCTAssertTrue(state.isLive(at: now.addingTimeInterval(2.9)))
        XCTAssertFalse(state.isLive(at: now.addingTimeInterval(3)))
        XCTAssertFalse(state.isLive(at: now.addingTimeInterval(-1)))
        state.receive(frame(), at: now.addingTimeInterval(10))
        state.receive(frame(at: 99), at: now.addingTimeInterval(10))
        XCTAssertEqual(state.receivedAt, now)
        state.receive(frame(at: 101), at: now.addingTimeInterval(11))
        XCTAssertTrue(state.isLive(at: now.addingTimeInterval(11)))
        state.disconnected()
        XCTAssertFalse(state.isLive(at: now.addingTimeInterval(11)))
        XCTAssertEqual(state.frame?.sampledAt, 101)
    }
    func testDelayedPacketsCannotBecomeLiveEvenWithDifferentDeviceClocks() {
        var requests = LiveSoundRequests()
        let now = Date(timeIntervalSince1970: 10_000)
        var value = frame(at: 100)
        XCTAssertFalse(requests.accepts(value, at: now))
        value.requestID = requests.issue(at: now)
        XCTAssertTrue(requests.accepts(value, at: now.addingTimeInterval(2.9)))
        XCTAssertFalse(requests.accepts(value, at: now.addingTimeInterval(3)))
        XCTAssertFalse(requests.accepts(value, at: now.addingTimeInterval(-1)))
        value.requestID = UUID().uuidString
        XCTAssertFalse(requests.accepts(value, at: now))
    }

    func testTwoCaregiversAcceptTheSameReadingWithTheirOwnFreshnessDeadlines() {
        let now = Date(timeIntervalSince1970: 10_000)
        var first = LiveSoundRequests(), second = LiveSoundRequests(), nursery = LiveSoundRequests()
        let a = first.issue(at: now), b = second.issue(at: now.addingTimeInterval(1))
        nursery.include(a, at: now); nursery.include(b, at: now.addingTimeInterval(1))
        var value = frame()
        value.requestID = b; value.requestIDs = nursery.activeIDs(at: now.addingTimeInterval(2))
        XCTAssertTrue(value.isValid)
        XCTAssertTrue(first.accepts(value, at: now.addingTimeInterval(2)))
        XCTAssertTrue(second.accepts(value, at: now.addingTimeInterval(2)))
        XCTAssertFalse(first.accepts(value, at: now.addingTimeInterval(3)))
        XCTAssertTrue(second.accepts(value, at: now.addingTimeInterval(3)))
        XCTAssertFalse(second.accepts(value, at: now.addingTimeInterval(4)))
        XCTAssertFalse(LiveSoundRequests().accepts(value, at: now.addingTimeInterval(2)))
    }

    func testRepeatedChallengeDoesNotExtendItsLifetimeAndTheEchoListIsBounded() {
        let now = Date(timeIntervalSince1970: 10_000), id = UUID().uuidString.lowercased()
        var nursery = LiveSoundRequests()
        nursery.include(id, at: now); nursery.include(id, at: now.addingTimeInterval(2))
        XCTAssertTrue(nursery.activeIDs(at: now.addingTimeInterval(3)).isEmpty)
        for _ in 0..<30 { nursery.include(UUID().uuidString, at: now) }
        XCTAssertEqual(nursery.activeIDs(at: now).count, 16)
        var value = frame(); value.requestIDs = Array(repeating: id, count: 17)
        XCTAssertFalse(value.isValid)
        value.requestIDs = ["invalid"]
        XCTAssertFalse(value.isValid)
    }

    func testEpisodeTimerAdvancesBetweenFramesUsingTheReceivingClock() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        var state = RemoteSoundState()
        state.receive(frame(), at: now)
        XCTAssertEqual(try XCTUnwrap(state.episodeDuration(at: now)), 5)
        XCTAssertEqual(try XCTUnwrap(state.episodeDuration(at: now.addingTimeInterval(0.125))), 5.125, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(state.episodeDuration(at: now.addingTimeInterval(2.9))), 7.9, accuracy: 0.001)
        XCTAssertEqual(state.frame?.episodeDuration, 5, "Extrapolation must not change the reported sound state")
    }

    func testLateFramesDoNotRewindTheLiveEpisodeTimer() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        var state = RemoteSoundState()
        state.receive(frame(), at: now)
        // A quarter-second reading arrives three quarters of a second later.
        state.receive(frame(at: 100.25), at: now.addingTimeInterval(0.75))
        XCTAssertEqual(try XCTUnwrap(state.episodeDuration(at: now.addingTimeInterval(0.75))), 5.75, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(state.episodeDuration(at: now.addingTimeInterval(0.875))), 5.875, accuracy: 0.001)
        // A faster reading can correct the estimate forwards.
        state.receive(frame(at: 101), at: now.addingTimeInterval(0.9))
        XCTAssertEqual(try XCTUnwrap(state.episodeDuration(at: now.addingTimeInterval(0.9))), 6, accuracy: 0.001)
    }

    func testEpisodeTimerResetsForQuietAndANewEpisode() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        var state = RemoteSoundState()
        state.receive(frame(), at: now)
        var quiet = frame(at: 101)
        quiet.state = .quiet; quiet.episodeStartedAt = nil
        state.receive(quiet, at: now.addingTimeInterval(1))
        XCTAssertNil(state.episodeDuration(at: now.addingTimeInterval(1)))
        var next = frame(at: 102)
        next.episodeStartedAt = 101.5
        state.receive(next, at: now.addingTimeInterval(2))
        XCTAssertEqual(try XCTUnwrap(state.episodeDuration(at: now.addingTimeInterval(2))), 0.5)
        // Even without an intervening quiet frame, a new start replaces the anchor.
        next.sampledAt = 103; next.episodeStartedAt = 102.75
        state.receive(next, at: now.addingTimeInterval(3))
        XCTAssertEqual(try XCTUnwrap(state.episodeDuration(at: now.addingTimeInterval(3))), 0.25)
    }

    func testEpisodeTimerStopsWithStaleOrDisconnectedDataAndResyncs() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        var state = RemoteSoundState()
        XCTAssertNil(state.episodeDuration(at: now))
        state.receive(frame(), at: now)
        XCTAssertNil(state.episodeDuration(at: now.addingTimeInterval(-1)))
        XCTAssertNil(state.episodeDuration(at: now.addingTimeInterval(3)))
        // Recovery uses the new reading, not the extrapolation across the gap.
        state.receive(frame(at: 101), at: now.addingTimeInterval(4))
        XCTAssertEqual(try XCTUnwrap(state.episodeDuration(at: now.addingTimeInterval(4))), 6)
        state.disconnected()
        XCTAssertNil(state.episodeDuration(at: now.addingTimeInterval(4)))
        state.receive(frame(at: 102), at: now.addingTimeInterval(4.5))
        XCTAssertEqual(try XCTUnwrap(state.episodeDuration(at: now.addingTimeInterval(4.5))), 7)
    }
}

final class ParentMonitoringEvidenceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testLiveStartSupersedesCachedStandbyWithoutFlickerAndEventuallyExpires() {
        var evidence = ParentMonitoringEvidence()
        evidence.receiveHeartbeat(monitoring: false, microphoneActive: true, version: now, observedAt: now)
        evidence.receiveLive(at: now.addingTimeInterval(1))
        // Re-fetching the same cached heartbeat is not a new pause.
        evidence.receiveHeartbeat(monitoring: false, microphoneActive: true, version: now, observedAt: now)
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(5), statusAvailable: true), .monitoring)
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(50), statusAvailable: true), .monitoring)
        XCTAssertFalse(evidence.canResume(at: now.addingTimeInterval(5), statusAvailable: true))
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(152), statusAvailable: true), .connectionLost)
    }
    func testNewerStopSupersedesLiveAfterInFlightWindowAndOlderResponsesCannotUndoIt() {
        var evidence = ParentMonitoringEvidence()
        evidence.receiveHeartbeat(monitoring: false, microphoneActive: true, version: now, observedAt: now)
        evidence.receiveLive(at: now.addingTimeInterval(1))
        evidence.receiveHeartbeat(monitoring: false, microphoneActive: false,
            version: now.addingTimeInterval(2), observedAt: now.addingTimeInterval(2))
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(2), statusAvailable: true), .monitoring)
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(4), statusAvailable: true), .stopped)
        evidence.receiveHeartbeat(monitoring: true, microphoneActive: true, version: now, observedAt: now)
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(5), statusAvailable: true), .stopped)
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(6), statusAvailable: false), .unavailable)
    }
    func testContinuingLiveReadingsSupersedeAnOlderStopAndNewStandbyAllowsResume() {
        var evidence = ParentMonitoringEvidence()
        evidence.receiveLive(at: now)
        evidence.receiveHeartbeat(monitoring: false, microphoneActive: true,
            version: now.addingTimeInterval(1), observedAt: now.addingTimeInterval(1))
        evidence.receiveLive(at: now.addingTimeInterval(2))
        XCTAssertFalse(evidence.acceptsLive(at: now.addingTimeInterval(2)), "An in-flight frame cannot undo a newly reported pause")
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(3), statusAvailable: true), .standby)
        evidence.receiveLive(at: now.addingTimeInterval(4))
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(6), statusAvailable: true), .monitoring)
        evidence.receiveHeartbeat(monitoring: false, microphoneActive: true,
            version: now.addingTimeInterval(7), observedAt: now.addingTimeInterval(7))
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(7), statusAvailable: true), .standby)
        XCTAssertTrue(evidence.canResume(at: now.addingTimeInterval(7), statusAvailable: true))
        XCTAssertFalse(evidence.canResume(at: now.addingTimeInterval(38), statusAvailable: true))
    }
    func testRepeatedCachedHeartbeatNeverRenewsFreshness() {
        var evidence = ParentMonitoringEvidence()
        evidence.receiveHeartbeat(monitoring: false, microphoneActive: true, version: now, observedAt: now)
        evidence.receiveHeartbeat(monitoring: false, microphoneActive: true, version: now, observedAt: now.addingTimeInterval(120))
        XCTAssertFalse(evidence.canResume(at: now.addingTimeInterval(120), statusAvailable: true))
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(151), statusAvailable: true), .connectionLost)
    }
    func testPauseBlocksAlreadyIssuedLiveChallengesButAllowsGenuineLaterResume() {
        var evidence = ParentMonitoringEvidence()
        evidence.receiveLive(at: now)
        evidence.receiveHeartbeat(monitoring: false, microphoneActive: true, version: now, observedAt: now)
        evidence.pause(at: now)
        evidence.receiveLive(at: now.addingTimeInterval(2.99))
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(2.99), statusAvailable: true), .standby)
        XCTAssertFalse(evidence.acceptsLive(at: now.addingTimeInterval(2.99)))
        evidence.receiveLive(at: now.addingTimeInterval(3))
        XCTAssertEqual(evidence.state(at: now.addingTimeInterval(3), statusAvailable: true), .monitoring)
    }

}

/// The cry lane beside the sound bars: the scores each reading carries to the Parent.
final class CryScoreTrackTests: XCTestCase {
    private func frame() -> SoundLevelFrame {
        SoundLevelFrame(sampledAt: 100, levels: (0..<120).map { -80 + Double($0 % 20) },
                        threshold: -45, state: .crying, episodeStartedAt: 95, alertDuration: 30)
    }

    private func score(_ confidence: Double, observedAt: Date, capture: UUID = UUID()) -> SoundClassificationEvent {
        .result(SoundClassificationObservation(captureID: capture, windowStart: observedAt.addingTimeInterval(-4.5),
                                               windowEnd: observedAt.addingTimeInterval(-0.5), confidence: confidence, observedAt: observedAt))
    }

    func testFrameCarriesOneCryScorePerReading() throws {
        var value = frame()
        value.cryScores = (0..<120).map { $0 < 4 ? nil : Double($0) / 120 }
        let received = try JSONDecoder().decode(SoundLevelFrame.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(received, value)
        XCTAssertTrue(received.isValid)
        XCTAssertNil(received.cryScores?[0] ?? nil)

        value.cryScores = Array(repeating: 0.5, count: 119)
        XCTAssertFalse(value.isValid)
        value.cryScores = Array(repeating: 1.01, count: 120)
        XCTAssertFalse(value.isValid)
        value.cryScores = Array(repeating: Double.nan, count: 120)
        XCTAssertFalse(value.isValid)
    }

    func testFrameFromAnOlderListenerHasNoCryLane() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(frame())) as? [String: Any])
        XCTAssertNil(json["cryScores"], "Frames without scores must not send the key")
        json.removeValue(forKey: "cryScores")
        let received = try JSONDecoder().decode(SoundLevelFrame.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(received.cryScores)
        XCTAssertTrue(received.isValid)
    }

    func testCryTrackPairsEachReadingWithTheLatestFreshScore() {
        let now = Date(timeIntervalSince1970: 1_000)
        var track = CryScoreTrack()
        XCTAssertEqual(track.scores.count, SoundLevelFrame.barCount)
        track.append(readingAt: now)
        XCTAssertNil(track.current)

        track.receive(score(0.8734, observedAt: now), at: now)
        track.append(readingAt: now.addingTimeInterval(0.25))
        XCTAssertEqual(track.current, 0.87)
        // The same score stands beside readings until it is older than the limit.
        track.append(readingAt: now.addingTimeInterval(CryScoreTrack.maximumAge))
        XCTAssertEqual(track.current, 0.87)
        track.append(readingAt: now.addingTimeInterval(CryScoreTrack.maximumAge + 0.25))
        XCTAssertNil(track.current)
        XCTAssertEqual(track.scores.count, SoundLevelFrame.barCount)
        XCTAssertEqual(track.scores.suffix(4), [nil, 0.87, 0.87, nil])
    }

    func testCryTrackIgnoresInvalidOrStaleScoresAndClearsOnNewCapture() {
        let now = Date(timeIntervalSince1970: 1_000)
        var track = CryScoreTrack()
        track.receive(score(1.2, observedAt: now), at: now)
        track.receive(score(.nan, observedAt: now), at: now)
        track.receive(score(0.9, observedAt: now.addingTimeInterval(-4)), at: now)
        track.append(readingAt: now)
        XCTAssertNil(track.current)

        let old = UUID(), capture = UUID()
        track.receive(score(0.9, observedAt: now, capture: old), at: now)
        track.receive(.started(id: capture, at: now, sampleRate: 48_000, voiceProcessing: false), at: now)
        track.append(readingAt: now)
        XCTAssertNil(track.current, "A new capture must not inherit the old score")
        track.receive(score(0.9, observedAt: now, capture: old), at: now)
        track.append(readingAt: now)
        XCTAssertNil(track.current, "A late result from the old capture is not shown")

        // A fresh callback for audio captured long ago is not a current score.
        var lagging = SoundClassificationObservation(captureID: capture, windowStart: now.addingTimeInterval(-10),
            windowEnd: now.addingTimeInterval(-6), confidence: 0.9, observedAt: now)
        lagging.audioWindowEndAt = now.addingTimeInterval(-6)
        track.receive(.result(lagging), at: now)
        track.append(readingAt: now)
        XCTAssertNil(track.current)

        track.receive(score(0.4, observedAt: now, capture: capture), at: now)
        track.receive(.droppedBuffers(count: 2, at: now), at: now)
        track.append(readingAt: now)
        XCTAssertEqual(track.current, 0.4)
        track.reset()
        XCTAssertEqual(track.scores, CryScoreTrack().scores)
        track.append(readingAt: now)
        XCTAssertNil(track.current, "A reset clears the latest score")
        track.receive(score(0.5, observedAt: now, capture: capture), at: now)
        track.append(readingAt: now)
        XCTAssertEqual(track.current, 0.5, "A reset keeps the running capture")
    }

    func testRelayKeepsTheCryLaneWithinTheWorkerLimit() throws {
        var value = frame()
        value.cryScores = (0..<120).map { _ in Double(Int.random(in: 0...100)) / 100 }
        // A normal frame is sent exactly as encoded.
        XCTAssertEqual(try JSONDecoder().decode(SoundLevelFrame.self, from: XCTUnwrap(value.relayData())), value)

        // The busiest frame: unrounded levels, every challenge and marker.
        value.levels = (0..<120).map { _ in Double.random(in: -99.9 ... -0.1) }
        value.requestIDs = (0..<16).map { _ in UUID().uuidString }
        value.requestID = value.requestIDs?.last
        value.notificationTimes = (0..<32).map { 100 - Double($0) * 0.937 - 0.123456789 }
        XCTAssertGreaterThan(try JSONEncoder().encode(value).count, SoundLevelFrame.maximumRelayBytes)
        let data = try XCTUnwrap(value.relayData())
        XCTAssertLessThanOrEqual(data.count, SoundLevelFrame.maximumRelayBytes)
        let sent = try JSONDecoder().decode(SoundLevelFrame.self, from: data)
        XCTAssertEqual(sent.cryScores, value.cryScores, "Rounding levels comes before dropping the lane")
        XCTAssertTrue(sent.isValid)
        for (sentLevel, level) in zip(sent.levels, value.levels) { XCTAssertEqual(sentLevel, level, accuracy: 0.005) }
    }

    func testCryTrackNeverRoundsUpToTheAlertThreshold() {
        let now = Date(timeIntervalSince1970: 1_000)
        var track = CryScoreTrack()
        track.receive(score(0.597, observedAt: now), at: now)
        track.append(readingAt: now)
        XCTAssertEqual(track.current, 0.59)
        XCTAssertLessThan(try XCTUnwrap(track.current), 0.6)
        track.receive(score(0.6, observedAt: now), at: now)
        track.append(readingAt: now)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(track.current), 0.6)
        for exact in [0.29, 0.57, 0.58] {
            track.receive(score(exact, observedAt: now), at: now)
            track.append(readingAt: now)
            XCTAssertEqual(track.current, exact, "An exact hundredth must not read 1% low")
        }
    }

    func testCryTrackHistoryEndsAtTheNewestReading() {
        let track = CryScoreTrack(scores: [0.1, 0.2])
        XCTAssertEqual(track.scores.count, SoundLevelFrame.barCount)
        XCTAssertEqual(track.scores.suffix(3), [nil, 0.1, 0.2])
        XCTAssertEqual(track.current, 0.2)
    }
}
