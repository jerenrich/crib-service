import Foundation
import XCTest
#if canImport(MonitorCore)
@testable import MonitorCore
#else
@testable import BabyCryMonitor
#endif

final class CrySessionTests: XCTestCase {
    struct FixedClock: ClockProviding { let now: Date }
    struct Simulation {
        var engine: CrySessionManager = {
            var snapshot = SessionSnapshot()
            snapshot.configuration.alertDuration = 300
            return CrySessionManager(snapshot: snapshot, clock: FixedClock(now: Date(timeIntervalSince1970: 1000)))
        }()
        var time = Date(timeIntervalSince1970: 1000)
        let listener = UUID()
        var emitted: [CryAlert] = []
        mutating func run(_ seconds: Double, loud: Bool = true, level: Double? = nil) {
            for _ in 0..<Int(seconds * 4) {
                time = time.addingTimeInterval(0.25)
                emitted += engine.consume(AudioLevelSample(timestamp: time, dbFS: level ?? (loud ? -20 : -65)), listenerId: listener)
            }
        }
    }
    func testQuietConfirmationSurvivesPersistenceAndInterruptionsDoNotConfirmQuiet() throws {
        var settled = Simulation(); settled.run(306); settled.run(25, loud: false)
        let encoded = try JSONEncoder().encode(settled.engine.snapshot)
        let restored = try JSONDecoder().decode(SessionSnapshot.self, from: encoded)
        XCTAssertEqual(restored.history.first?.quietConfirmed, true)
        var interrupted = Simulation(); interrupted.run(306); interrupted.engine.suspend()
        XCTAssertEqual(interrupted.engine.snapshot.history.first?.quietConfirmed, false)
        var stalled = Simulation(); stalled.run(306)
        _ = stalled.engine.consume(AudioLevelSample(timestamp: stalled.time.addingTimeInterval(10), dbFS: -65), listenerId: stalled.listener)
        XCTAssertEqual(stalled.engine.snapshot.history.first?.quietConfirmed, false)
    }
    func testBriefNoiseDoesNotCreateEpisode() {
        var s = Simulation(); s.run(2); s.run(30, loud: false)
        XCTAssertNil(s.engine.snapshot.current); XCTAssertTrue(s.engine.snapshot.history.isEmpty); XCTAssertTrue(s.emitted.isEmpty)
    }
    func testCryShorterThanThreshold() {
        var s = Simulation(); s.run(180); s.run(25, loud: false)
        XCTAssertEqual(s.engine.snapshot.history.count, 1); XCTAssertTrue(s.emitted.isEmpty)
        XCTAssertEqual(s.engine.snapshot.history[0].duration(at: s.time), 180, accuracy: 0.001)
    }
    func testExactlyOneInitialAlertAndTimerStartsAtFirstLoudSample() {
        var s = Simulation(); s.run(300); XCTAssertTrue(s.emitted.isEmpty)
        s.run(0.25); XCTAssertEqual(s.emitted.count, 1)
        XCTAssertEqual(s.emitted[0].durationSeconds, 300, accuracy: 0.25)
        s.run(600); XCTAssertEqual(s.emitted.count, 1)
    }
    func testFiveSecondAlertIncludesConfirmationAndDoesNotRepeat() throws {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 5
        s.engine.configure(config)
        s.run(5)
        let episode = try XCTUnwrap(s.engine.snapshot.current)
        XCTAssertTrue(s.emitted.isEmpty)
        XCTAssertEqual(episode.startedAt, Date(timeIntervalSince1970: 1000.25))
        s.run(0.25)
        let alert = try XCTUnwrap(s.emitted.first)
        XCTAssertEqual(alert.cryStartedAt, episode.startedAt)
        XCTAssertEqual(alert.durationSeconds, 5, accuracy: 0.001)
        s.run(30)
        XCTAssertEqual(s.emitted.count, 1)
    }
    func testWarmDetectorUsesNewSoundOnsetWithoutAnAdditionalWait() throws {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 5
        s.engine.configure(config); s.run(30, loud: false)
        let onset = s.time.addingTimeInterval(0.25)
        s.run(2.75)
        XCTAssertNil(s.engine.snapshot.current)
        XCTAssertTrue(s.emitted.isEmpty)
        s.run(2.25)
        XCTAssertEqual(s.engine.snapshot.current?.startedAt, onset)
        XCTAssertTrue(s.emitted.isEmpty)
        s.run(0.25)
        let alert = try XCTUnwrap(s.emitted.first)
        XCTAssertEqual(alert.cryStartedAt, onset)
        XCTAssertEqual(alert.createdAt.timeIntervalSince(onset), 5)
    }
    func testRejectedNoiseDoesNotStartNextAlertTimer() throws {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 5
        s.engine.configure(config)
        s.run(2); s.run(2, loud: false)
        XCTAssertNil(s.engine.snapshot.current)
        let onset = s.time.addingTimeInterval(0.25)
        s.run(5)
        XCTAssertTrue(s.emitted.isEmpty)
        s.run(0.25)
        XCTAssertEqual(try XCTUnwrap(s.emitted.first).cryStartedAt, onset)
    }
    func testSubsecondPauseDuringConfirmationPreservesSoundOnset() throws {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 5
        s.engine.configure(config)
        let onset = s.time.addingTimeInterval(0.25)
        s.run(2); s.run(0.5, loud: false); s.run(2.5)
        XCTAssertTrue(s.emitted.isEmpty)
        s.run(0.25)
        XCTAssertEqual(try XCTUnwrap(s.emitted.first).cryStartedAt, onset)
    }
    func testQuietResetStartsNextTimerFromNewSound() throws {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 5
        s.engine.configure(config); s.run(6); s.run(21, loud: false)
        XCTAssertEqual(s.emitted.count, 1)
        let onset = s.time.addingTimeInterval(0.25)
        s.run(5)
        XCTAssertEqual(s.emitted.count, 1)
        s.run(0.25)
        XCTAssertEqual(s.emitted.count, 2)
        XCTAssertEqual(try XCTUnwrap(s.emitted.last).cryStartedAt, onset)
    }
    func testCaptureGapDiscardsUnconfirmedSoundOnset() throws {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 5
        s.engine.configure(config); s.run(2)
        s.time = s.time.addingTimeInterval(10)
        let onset = s.time.addingTimeInterval(0.25)
        s.run(5)
        XCTAssertTrue(s.emitted.isEmpty)
        s.run(0.25)
        XCTAssertEqual(try XCTUnwrap(s.emitted.first).cryStartedAt, onset)
    }
    func testAlertDurationBounds() {
        var config = MonitoringConfiguration()
        for duration in [5.0, 15, 30, 3600] {
            config.alertDuration = duration
            XCTAssertTrue(config.isValid, "Expected \(duration) seconds to be accepted")
        }
        for duration in [0.0, 4.99, 3600.01, .infinity, .nan] {
            config.alertDuration = duration
            XCTAssertFalse(config.isValid, "Expected \(duration) seconds to be rejected")
        }
    }
    func testBriefPausesPreserveEpisode() {
        var s = Simulation(); s.run(120); let id = s.engine.snapshot.current?.id
        s.run(10, loud: false); s.run(180)
        XCTAssertEqual(s.engine.snapshot.current?.id, id); XCTAssertEqual(s.emitted.count, 1)
        XCTAssertTrue(s.engine.snapshot.history.isEmpty)
    }
    func testSettlesJustBeforeThresholdDoesNotAlertDuringTrailingGap() {
        var s = Simulation(); s.run(300); s.run(30, loud: false)
        XCTAssertTrue(s.emitted.isEmpty); XCTAssertEqual(s.engine.snapshot.history.count, 1)
    }
    func testQuietGapCrossesThresholdButResumptionNeedsRecentSustainedActivity() {
        var s = Simulation(); s.run(300); s.run(10, loud: false)
        XCTAssertTrue(s.emitted.isEmpty); s.run(1)
        XCTAssertTrue(s.emitted.isEmpty, "A short resumption cannot cash in an old timer")
        s.run(3)
        XCTAssertEqual(s.emitted.count, 1); XCTAssertGreaterThan(s.emitted[0].durationSeconds, 300)
    }

    func testSparseSpikesCannotPreserveVolumeTimerOrEpisode() throws {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 60
        s.engine.configure(config); s.run(6)
        let id = try XCTUnwrap(s.engine.snapshot.current?.id)
        for _ in 0..<6 { s.run(14.75, loud: false); s.run(0.25) }
        XCTAssertTrue(s.emitted.isEmpty)
        XCTAssertNil(s.engine.snapshot.current)
        XCTAssertEqual(s.engine.snapshot.history.first?.id, id)
        s.run(2, loud: false)
        s.run(60)
        XCTAssertTrue(s.emitted.isEmpty, "A new sustained sound must wait a complete window")
        s.run(0.25)
        XCTAssertEqual(s.emitted.count, 1)
    }

    func testSparseSpikesCannotKeepAnAlreadyAlertedVolumeEpisodeOpen() {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 5
        s.engine.configure(config); s.run(6)
        XCTAssertEqual(s.emitted.count, 1)
        for _ in 0..<4 { s.run(14.75, loud: false); s.run(0.25) }
        XCTAssertNil(s.engine.snapshot.current)
        XCTAssertEqual(s.engine.snapshot.history.count, 1)
        s.run(6)
        XCTAssertEqual(s.emitted.count, 2, "The old episode cannot swallow a new sustained cry")
    }

    func testVolumeRequiresEightyPercentOfCompleteWindow() {
        for quietFrames in [4, 5] {
            var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 5
            s.engine.configure(config)
            s.run(2)
            s.run(Double(quietFrames) / 4, loud: false)
            s.run(Double(21 - 8 - quietFrames) / 4)
            XCTAssertEqual(s.emitted.count, quietFrames == 4 ? 1 : 0,
                           "Exactly 80% qualifies; 75% does not")
        }
    }

    func testThirtySecondWindowNeedsSeventyFivePercent() {
        // Loud, a quiet gap, then loud to the end of the first complete window.
        for (quietFrames, alerts) in [(30, 1), (31, 0)] {
            var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 30
            s.engine.configure(config)
            s.run(6); s.run(Double(quietFrames) / 4, loud: false)
            s.run(Double(121 - 24 - quietFrames) / 4)
            XCTAssertEqual(s.emitted.count, alerts, "\(quietFrames) of 120 readings quiet")
        }
    }

    /// The nursery readings of a real 2.5-minute cry that raised no alert at 80%.
    /// `#`/`.` is a 250 ms level at/below the volume threshold; `C`/`q` is a
    /// one-second cry score at/below 0.60. No sound is recorded here.
    func testRecordedBurstyCryAlerts() throws {
        let recording = """
            ...#q#...q....q###.q....q##..q....q.###q#...q#.##q####q####C###.C.###C..#.C.###q####q####C.#..C....q
            .##.q...#q####q#...q.###q####C####C##..C####C####C####C####C####C#...C....q....q###.q..##q..##q####q
            ####C###.C..##C####C####C####C.###C####C####C#.##C..##C##..q....q..##q####q####C##..C....q.###C####C
            ####C#..#C...#C####q.#..q#..#q####C####C####C####C...#C.###C####C####C##.#C.###C##..C#..#q####C####C
            ###.C....C....C....q....q....q....q....q####C####C####q##..C.###q####C####C#..#C..##C####C####C#...C
            ....C###.q....q....q....q...#q####C####C#...C....C....C....q....q.###C#.##C....C..##C####q#...q....q
            ..##q..#.q....q..##q#...q..##q#...q....q...#q###.q....q####q####q####C###.C..#.C####C####C####C##..C
            ....C#..#q####C####C####C##..C.###q####C####C####C##..C....q...#q####C####C####C....C..##C....q..##q
            ####q###.q.##.q....q.###q....q....q....q##..q..#.q....q....q....q....q....q....q....q....q....q....q
            ....q....q....q....q...
            """.filter { !$0.isWhitespace }
        var engine = CrySessionManager(), config = MonitoringConfiguration()
        config.alertDuration = 30; engine.configure(config)
        let origin = Date(timeIntervalSince1970: 1000), capture = UUID(), listener = UUID()
        var alerts: [CryAlert] = [], frame = 0, end = 4.0
        _ = engine.consumeClassification(.started(id: capture, at: origin.addingTimeInterval(-10), sampleRate: 48_000,
            voiceProcessing: false), at: origin, listenerId: listener)
        for reading in recording {
            let now = origin.addingTimeInterval(Double(frame) / 4)
            if reading == "#" || reading == "." {
                frame += 1
                alerts += engine.consume(.init(timestamp: origin.addingTimeInterval(Double(frame) / 4),
                    dbFS: reading == "#" ? -15 : -60, window: .init(captureID: capture, startFrame: Int64(frame - 1) * 12000,
                    endFrame: Int64(frame) * 12000, sampleRate: 48000)), listenerId: listener)
            } else {
                alerts += engine.consumeClassification(.result(.init(captureID: capture,
                    windowStart: origin.addingTimeInterval(end - 4), windowEnd: origin.addingTimeInterval(end),
                    confidence: reading == "C" ? 0.9 : 0.1, observedAt: now, audioWindowEndAt: now)), at: now, listenerId: listener)
                end += 1
            }
        }
        let alert = try XCTUnwrap(alerts.first)
        XCTAssertEqual(alerts.count, 1)
        // The cry starts about 7 s in and lasts until about 158 s.
        XCTAssertEqual(alert.createdAt.timeIntervalSince(origin), 51, accuracy: 2)
    }

    func testMissingRMSReadingsDoNotDonatePositiveTime() {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 5
        s.engine.configure(config); s.run(3)
        s.time = s.time.addingTimeInterval(1.25)
        s.run(1.5)
        XCTAssertTrue(s.emitted.isEmpty, "A sub-watchdog gap still cannot count as loud audio")
        s.run(5)
        XCTAssertEqual(s.emitted.count, 1)
    }

    func testPCMFrameCoverageMakesEightyPercentIndependentOfCallbackJitter() {
        for jitter in [false, true] {
            for positivePerFive in [3, 4] {
                var engine = CrySessionManager(), config = MonitoringConfiguration()
                config.alertDuration = 30; engine.configure(config)
                let origin = Date(timeIntervalSince1970: 1000), capture = UUID(), listener = UUID()
                var elapsed = 0.0, alerts: [CryAlert] = []
                for index in 1...121 {
                    elapsed += jitter ? (index % 2 == 1 ? 0.2 : 0.3) : 0.25
                    let window = AudioLevelSample.Window(captureID: capture, startFrame: Int64(index - 1) * 12000,
                                                         endFrame: Int64(index) * 12000, sampleRate: 48000)
                    alerts += engine.consume(.init(timestamp: origin.addingTimeInterval(elapsed),
                        dbFS: index % 5 < positivePerFive ? -20 : -70, window: window), listenerId: listener)
                }
                XCTAssertEqual(alerts.count, positivePerFive == 4 ? 1 : 0, "jitter=\(jitter); positive=\(positivePerFive)/5")
            }
        }
    }

    func testDroppedPCMWindowRestartsQualificationEvenWithTimelyDelivery() {
        var engine = CrySessionManager()
        let capture = UUID(), listener = UUID(), origin = Date(timeIntervalSince1970: 1000)
        var alerts: [CryAlert] = []
        for index in 1...37 {
            // One unobserved 250 ms window after four seconds of sound.
            let frameIndex = index <= 16 ? index : index + 1
            let window = AudioLevelSample.Window(captureID: capture, startFrame: Int64(frameIndex - 1) * 12000,
                                                 endFrame: Int64(frameIndex) * 12000, sampleRate: 48000)
            alerts += engine.consume(.init(timestamp: origin.addingTimeInterval(Double(index) / 4), dbFS: -20, window: window), listenerId: listener)
            if index < 37 { XCTAssertTrue(alerts.isEmpty) }
        }
        XCTAssertEqual(alerts.count, 1)
    }

    func testCaptureReplacementClosesOldVolumeEpisodeAsAnInterruption() throws {
        var engine = CrySessionManager(), config = MonitoringConfiguration()
        config.alertDuration = 30; engine.configure(config)
        let listener = UUID(), capture = UUID(), replacement = UUID(), origin = Date(timeIntervalSince1970: 1000)
        for index in 1...24 {
            _ = engine.consume(.init(timestamp: origin.addingTimeInterval(Double(index) / 4), dbFS: -20,
                window: .init(captureID: capture, startFrame: Int64(index - 1) * 12000, endFrame: Int64(index) * 12000, sampleRate: 48000)), listenerId: listener)
        }
        let previous = try XCTUnwrap(engine.snapshot.current?.id)
        _ = engine.consume(.init(timestamp: origin.addingTimeInterval(6.25), dbFS: -20,
            window: .init(captureID: replacement, startFrame: 0, endFrame: 12000, sampleRate: 48000)), listenerId: listener)
        XCTAssertNil(engine.snapshot.current)
        XCTAssertEqual(engine.snapshot.history.first?.id, previous)
        XCTAssertEqual(engine.snapshot.history.first?.quietConfirmed, false)
        XCTAssertTrue(engine.snapshot.pending.isEmpty)
    }

    func testDuplicateAndInvalidPCMWindowsCannotAdvanceOrRefreshEvidence() {
        var engine = CrySessionManager()
        let origin = Date(timeIntervalSince1970: 1000), listener = UUID(), capture = UUID()
        let first = AudioLevelSample.Window(captureID: capture, startFrame: 0, endFrame: 12000, sampleRate: 48000)
        _ = engine.consume(.init(timestamp: origin, dbFS: -20, window: first), listenerId: listener)
        for index in 1...30 {
            _ = engine.consume(.init(timestamp: origin.addingTimeInterval(Double(index)), dbFS: -20, window: first), listenerId: listener)
        }
        for rate in [Double.nan, .infinity, 0, 1e30] {
            _ = engine.consume(.init(timestamp: origin.addingTimeInterval(50), dbFS: -20,
                window: .init(captureID: capture, startFrame: 0, endFrame: 12000, sampleRate: rate)), listenerId: listener)
        }
        XCTAssertEqual(engine.snapshot.lastObservedAt, origin)
        XCTAssertTrue(engine.snapshot.pending.isEmpty)
    }

    func testChangingVolumeThresholdDiscardsOldThresholdEvidence() {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 30
        s.engine.configure(config); s.run(29)
        config.absoluteThreshold = -10; s.engine.configure(config)
        s.run(2, level: -5)
        XCTAssertTrue(s.emitted.isEmpty)
        s.run(28, level: -5)
        XCTAssertEqual(s.emitted.count, 1)
    }

    func testEvidenceUsesTimeRatherThanObservationCountAndNeverFillsHoles() {
        let start = Date(timeIntervalSince1970: 1000)
        func date(_ t: Double) -> Date { start.addingTimeInterval(t) }
        var evidence = SoundEvidenceWindow()
        evidence.append(from: date(0), to: date(1.25), positive: false)
        // Many short positive updates still represent only 75% of five seconds.
        for frame in 6...20 {
            evidence.append(from: date(Double(frame - 1) / 4), to: date(Double(frame) / 4), positive: true)
        }
        XCTAssertFalse(evidence.qualifies(at: date(5), duration: 5, onset: start))
        evidence.append(from: date(5), to: date(5.25), positive: true)
        XCTAssertTrue(evidence.qualifies(at: date(5.25), duration: 5, onset: start))
        evidence = SoundEvidenceWindow()
        evidence.append(from: date(0), to: date(2), positive: true)
        evidence.append(from: date(3.25), to: date(5), positive: true)
        XCTAssertFalse(evidence.qualifies(at: date(5), duration: 5, onset: start), "Unobserved time is not positive")
        evidence.append(from: date(4), to: date(5), positive: true)
        XCTAssertFalse(evidence.qualifies(at: date(5), duration: 5, onset: start), "Duplicate overlapping time cannot fill a hole")
    }

    func testLongestSupportedWaitStillRequiresAFullFreshWindow() {
        let start = Date(timeIntervalSince1970: 1000)
        var evidence = SoundEvidenceWindow()
        evidence.append(from: start, to: start.addingTimeInterval(3599), positive: true)
        XCTAssertFalse(evidence.qualifies(at: start.addingTimeInterval(3599), duration: 3600, onset: start))
        evidence.append(from: start.addingTimeInterval(3599), to: start.addingTimeInterval(10_000), positive: true)
        XCTAssertTrue(evidence.qualifies(at: start.addingTimeInterval(10_000), duration: 3600, onset: start))
        evidence.append(from: start.addingTimeInterval(10_000), to: start.addingTimeInterval(13_601), positive: false)
        XCTAssertFalse(evidence.qualifies(at: start.addingTimeInterval(13_601), duration: 3600, onset: start))
    }
    func testLongPauseEndsEpisode() {
        var s = Simulation(); s.run(120); let id = s.engine.snapshot.current?.id
        s.run(30, loud: false); s.run(180)
        XCTAssertEqual(s.engine.snapshot.history.count, 1); XCTAssertNotEqual(s.engine.snapshot.current?.id, id); XCTAssertTrue(s.emitted.isEmpty)
    }
    func testQuietResetBoundary() {
        var s = Simulation(); s.run(10); s.run(20, loud: false)
        XCTAssertNotNil(s.engine.snapshot.current)
        s.run(0.25, loud: false); XCTAssertNil(s.engine.snapshot.current)
    }
    func testOutagePersistsStableUUIDAndBackoff() throws {
        var s = Simulation(); s.run(306)
        let id = try XCTUnwrap(s.emitted.first?.eventId)
        s.engine.failed(id, at: s.time)
        let restored = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(s.engine.snapshot))
        var recovered = CrySessionManager(snapshot: restored); recovered.recoverAfterRelaunch()
        XCTAssertEqual(recovered.snapshot.pending[0].alert.eventId, id)
        XCTAssertEqual(recovered.snapshot.pending[0].attempts, 1)
        XCTAssertEqual(recovered.snapshot.pending[0].nextAttemptAt.timeIntervalSince(s.time), 2)
        recovered.delivered(id, at: s.time); recovered.delivered(id, at: s.time)
        XCTAssertTrue(recovered.snapshot.pending.isEmpty); XCTAssertNotNil(recovered.snapshot.history[0].alertSentAt)
    }
    func testListenerQueuesOnlyInitialAlertsAndServerOwnsRepeats() {
        var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 30
        s.engine.configure(config); s.run(280)
        XCTAssertEqual(s.emitted.count, 1); XCTAssertFalse(s.emitted[0].isRepeat)
        s.run(30, loud: false); s.run(40)
        XCTAssertEqual(s.emitted.count, 2); XCTAssertFalse(s.emitted[1].isRepeat)
    }
    func testNewInstallDefaultsAndLegacyReminderMigration() throws {
        let fresh = MonitoringConfiguration()
        XCTAssertEqual(fresh.alertDuration, 5)
        XCTAssertEqual(fresh.repeatInterval, 5)
        XCTAssertEqual(fresh.snoozeDuration, 300)
        for legacy in ["null", "15", "120", "300"] {
            let data = Data("{\"alertDuration\":300,\"quietResetDuration\":20,\"repeatInterval\":\(legacy),\"absoluteThreshold\":-35}".utf8)
            let restored = try JSONDecoder().decode(MonitoringConfiguration.self, from: data)
            XCTAssertEqual(restored.alertDuration, 300)
            XCTAssertEqual(restored.repeatInterval, 5)
            XCTAssertEqual(restored.snoozeDuration, 300)
            XCTAssertTrue(restored.isValid)
        }
    }
    func testFrequentReminderSettingSurvivesRoundTrip() throws {
        var config = MonitoringConfiguration()
        config.repeatInterval = 2
        XCTAssertTrue(config.isValid)
        let restored = try JSONDecoder().decode(MonitoringConfiguration.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(restored, config)
        config.repeatInterval = 1
        XCTAssertFalse(config.isValid)
        config.repeatInterval = nil
        XCTAssertFalse(config.isValid)
    }
    func testMissingSamplesDoNotCountAsCrying() {
        var s = Simulation(); s.run(60); s.time = s.time.addingTimeInterval(300); s.run(1)
        XCTAssertTrue(s.emitted.isEmpty); XCTAssertNil(s.engine.snapshot.current); XCTAssertEqual(s.engine.snapshot.history.count, 1)
    }
    func testSilenceNaNAndOutOfOrderSamples() {
        var detector = CryDetector(); let config = MonitoringConfiguration(); let start = Date(timeIntervalSince1970: 100)
        for i in 0..<1000 { _ = detector.consume(.init(timestamp: start.addingTimeInterval(Double(i) / 4), dbFS: -100), configuration: config) }
        _ = detector.consume(.init(timestamp: start, dbFS: -10), configuration: config)
        _ = detector.consume(.init(timestamp: start.addingTimeInterval(1000), dbFS: .nan), configuration: config)
        XCTAssertEqual(detector.state, .quiet)
    }
    func testAbsoluteThresholdIsIndependentOfPreviousRoomNoise() {
        for background in [-80.0, -36] {
            var s = Simulation(); var config = MonitoringConfiguration(); config.alertDuration = 5
            s.engine.configure(config)
            s.run(180, level: background)
            XCTAssertNil(s.engine.snapshot.current)
            XCTAssertTrue(s.emitted.isEmpty)
            s.run(10, level: -35)
            XCTAssertEqual(s.engine.detector.state, .crying)
            XCTAssertEqual(s.emitted.count, 1, "Expected an alert after background at \(background) dBFS")
        }
    }
    func testSelectedAbsoluteThresholdControlsDetectionAndAlertDelivery() {
        for threshold in [-60.0, -50, -35, -20, -10] {
            var s = Simulation(); var config = MonitoringConfiguration()
            config.absoluteThreshold = threshold; config.alertDuration = 5
            s.engine.configure(config)
            s.run(30, level: threshold - 0.01)
            XCTAssertNil(s.engine.snapshot.current)
            XCTAssertTrue(s.emitted.isEmpty)
            s.run(10, level: threshold)
            XCTAssertEqual(s.emitted.count, 1, "Expected detection at \(threshold) dBFS")
            XCTAssertEqual(s.emitted.first?.durationSeconds, 5)
            // Continued sound never creates a competing Listener reminder.
            s.engine.configure(config)
            s.run(119 - s.time.timeIntervalSince(s.emitted[0].createdAt), level: threshold)
            s.run(2, level: threshold - 0.01)
            XCTAssertEqual(s.emitted.count, 1)
            s.run(0.25, level: threshold)
            XCTAssertEqual(s.emitted.count, 1)
        }
    }
    func testAbsoluteThresholdValidationAndPersistence() throws {
        var config = MonitoringConfiguration()
        for threshold in [-60.0, -47.5, -35, -10] {
            config.absoluteThreshold = threshold
            XCTAssertTrue(config.isValid)
            XCTAssertEqual(try JSONDecoder().decode(MonitoringConfiguration.self, from: JSONEncoder().encode(config)), config)
        }
        for threshold in [-60.01, -9.99, .infinity, -.infinity, .nan] {
            config.absoluteThreshold = threshold
            XCTAssertFalse(config.isValid)
            var engine = CrySessionManager(); engine.configure(config)
            XCTAssertEqual(engine.snapshot.configuration.absoluteThreshold, -35)
        }
    }
    func testLegacySensitivityIsIgnoredWhenRestoringSavedSessions() throws {
        var s = Simulation(); s.run(306)
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(s.engine.snapshot)) as? [String: Any])
        var config = try XCTUnwrap(saved["configuration"] as? [String: Any])
        config["sensitivity"] = "high"; saved["configuration"] = config
        let restored = try JSONDecoder().decode(SessionSnapshot.self, from: JSONSerialization.data(withJSONObject: saved))
        XCTAssertEqual(restored.configuration.absoluteThreshold, -35)
        XCTAssertEqual(restored.pending.map(\.alert), s.engine.snapshot.pending.map(\.alert))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(restored), as: UTF8.self).contains("sensitivity"))
    }
    func testHistoryBoundAndConfigValidation() {
        var s = Simulation()
        for _ in 0..<105 { s.run(6); s.run(25, loud: false) }
        XCTAssertEqual(s.engine.snapshot.history.count, 100)
        var config = MonitoringConfiguration(); config.alertDuration = -1; s.engine.configure(config)
        XCTAssertEqual(s.engine.snapshot.configuration.alertDuration, 300)
    }
    func testStopUsesInjectableClock() {
        var s = Simulation(); s.run(10); s.engine.end()
        XCTAssertEqual(s.engine.snapshot.history[0].endedAt, s.engine.snapshot.history[0].startedAt)
    }
    func testAcknowledgmentRemovesOnlyMatchingEventWithoutMarkingItSent() throws {
        var s = Simulation(); s.run(306)
        let first = try XCTUnwrap(s.emitted.first)
        s.engine.suspend(); s.run(306)
        let second = try XCTUnwrap(s.emitted.last)
        XCTAssertNotEqual(first.eventId, second.eventId)
        s.engine.acknowledged(first.eventId)
        s.engine.acknowledged(first.eventId)
        XCTAssertEqual(s.engine.snapshot.pending.map { $0.alert.eventId }, [second.eventId])
        XCTAssertNil(s.engine.snapshot.history.first?.alertSentAt)
        XCTAssertNil(s.engine.snapshot.current?.alertSentAt)
    }
    func testRemoteTestQueuesWithoutStartingMonitoring() throws {
        var engine = CrySessionManager(clock: FixedClock(now: Date(timeIntervalSince1970: 1000)))
        let listener = UUID()
        let first = engine.queueTestAlert(listenerId: listener)
        let second = engine.queueTestAlert(listenerId: listener)
        XCTAssertEqual(first.isTest, true)
        XCTAssertEqual(first.listenerId, listener)
        XCTAssertEqual(first.durationSeconds, 5)
        XCTAssertEqual(first.createdAt.timeIntervalSince(first.cryStartedAt), 5)
        XCTAssertNotEqual(first.eventId, second.eventId)
        XCTAssertNotEqual(first.episodeId, second.episodeId)
        XCTAssertFalse(engine.snapshot.wasMonitoring)
        XCTAssertNil(engine.snapshot.current)
        XCTAssertTrue(engine.snapshot.history.isEmpty)
        XCTAssertEqual(engine.detector.state, .quiet)
        let saved = try JSONEncoder().encode(engine.snapshot)
        let restored = try JSONDecoder().decode(SessionSnapshot.self, from: saved)
        XCTAssertEqual(restored.pending.map(\.alert), [first, second])
    }
    func testRemoteTestDoesNotChangeActiveEpisodeOrDelayRealAlert() throws {
        var s = Simulation(); s.run(60)
        let episode = try XCTUnwrap(s.engine.snapshot.current)
        let test = s.engine.queueTestAlert(listenerId: s.listener)
        XCTAssertEqual(s.engine.snapshot.current?.id, episode.id)
        XCTAssertEqual(s.engine.snapshot.current?.startedAt, episode.startedAt)
        XCTAssertNil(s.engine.snapshot.current?.alertQueuedAt)
        XCTAssertEqual(s.engine.detector.state, .crying)
        s.engine.delivered(test.eventId, at: s.time)
        XCTAssertNil(s.engine.snapshot.current?.alertSentAt)
        s.run(246)
        XCTAssertEqual(s.emitted.count, 1)
        XCTAssertEqual(s.emitted.first?.episodeId, episode.id)
        XCTAssertNil(s.emitted.first?.isTest)
    }
    func testOldAlertsDecodeWithoutTestFlag() throws {
        var s = Simulation(); s.run(306)
        let encoded = try JSONEncoder().encode(s.engine.snapshot)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("isTest"))
        let restored = try JSONDecoder().decode(SessionSnapshot.self, from: encoded)
        XCTAssertNil(restored.pending.first?.alert.isTest)
    }
    func testPermanentFailureRetiresOnlyMatchingAlertAndSurvivesRelaunch() throws {
        var s = Simulation(); s.run(306)
        let alert = try XCTUnwrap(s.emitted.first)
        let other = s.engine.queueTestAlert(listenerId: s.listener)
        s.engine.suspend()
        s.engine.permanentlyFailed(alert.eventId, at: s.time)
        s.engine.permanentlyFailed(alert.eventId, at: s.time)
        s.engine.permanentlyFailed(UUID(), at: s.time)
        XCTAssertEqual(s.engine.snapshot.pending.map { $0.alert.eventId }, [other.eventId])
        XCTAssertEqual(s.engine.snapshot.failedAlerts.map(\.alert), [alert])
        XCTAssertNil(s.engine.snapshot.history.first?.alertSentAt)
        let data = try JSONEncoder().encode(s.engine.snapshot)
        var restored = CrySessionManager(snapshot: try JSONDecoder().decode(SessionSnapshot.self, from: data))
        restored.recoverAfterRelaunch()
        XCTAssertEqual(restored.snapshot.failedAlerts.first?.failedAt, s.time)
        XCTAssertEqual(restored.snapshot.failedAlerts.map(\.alert), [alert])
        XCTAssertEqual(restored.snapshot.pending.map { $0.alert.eventId }, [other.eventId])
    }
    func testRejectedAlertLetsAStillCryingEpisodeAlertAgainAfterAMinute() throws {
        var s = Simulation(); s.run(306)
        let first = try XCTUnwrap(s.emitted.first)
        s.engine.rejected(first.eventId, at: s.time)
        XCTAssertTrue(s.engine.snapshot.pending.isEmpty)
        XCTAssertEqual(s.engine.snapshot.failedAlerts.map(\.alert), [first])
        s.run(30)
        XCTAssertEqual(s.emitted.count, 1, "Re-alerts after a rejection are spaced out")
        s.run(31)
        XCTAssertEqual(s.emitted.count, 2)
        let second = try XCTUnwrap(s.emitted.last)
        XCTAssertNotEqual(second.eventId, first.eventId)
        XCTAssertEqual(second.episodeId, first.episodeId)
        XCTAssertFalse(second.isRepeat)
        XCTAssertEqual(second.durationSeconds, second.createdAt.timeIntervalSince(second.cryStartedAt), accuracy: 0.001)
        // A failure the server stored (its own reminders apply) never re-alerts.
        var stored = Simulation(); stored.run(306)
        stored.engine.permanentlyFailed(try XCTUnwrap(stored.emitted.first).eventId, at: stored.time)
        stored.run(120)
        XCTAssertEqual(stored.emitted.count, 1)
    }
    func testLaterAcceptedAlertClearsTheShownFailureButKeepsItsHistory() throws {
        var s = Simulation(); s.run(306)
        let first = try XCTUnwrap(s.emitted.first)
        s.engine.rejected(first.eventId, at: s.time)
        XCTAssertEqual(s.engine.snapshot.unresolvedFailure?.id, first.eventId)
        s.run(61)
        let second = try XCTUnwrap(s.emitted.last)
        s.engine.delivered(second.eventId, at: s.time)
        XCTAssertNil(s.engine.snapshot.unresolvedFailure)
        XCTAssertEqual(s.engine.snapshot.failedAlerts.map(\.alert), [first])
        let restored = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(s.engine.snapshot))
        XCTAssertNil(restored.unresolvedFailure)
    }
    func testPermanentFailureHistoryIsBoundedAndKeepsNewestFailures() {
        var engine = CrySessionManager()
        let listener = UUID()
        var newest: UUID?
        for index in 0..<105 {
            let alert = engine.queueTestAlert(listenerId: listener)
            engine.permanentlyFailed(alert.eventId, at: Date(timeIntervalSince1970: Double(index)))
            newest = alert.eventId
        }
        XCTAssertTrue(engine.snapshot.pending.isEmpty)
        XCTAssertEqual(engine.snapshot.failedAlerts.count, 100)
        XCTAssertEqual(engine.snapshot.failedAlerts.first?.id, newest)
        XCTAssertEqual(engine.snapshot.failedAlerts.last?.failedAt, Date(timeIntervalSince1970: 5))
    }
    func testLegacySnapshotsWithoutFailureHistoryPreservePendingAlerts() throws {
        var s = Simulation(); s.run(306)
        let data = try JSONEncoder().encode(s.engine.snapshot)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "failedAlerts")
        let restored = try JSONDecoder().decode(SessionSnapshot.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(restored.failedAlerts.isEmpty)
        XCTAssertEqual(restored.pending.map(\.alert), s.engine.snapshot.pending.map(\.alert))
        XCTAssertEqual(restored.current?.id, s.engine.snapshot.current?.id)
        XCTAssertEqual(restored.configuration, s.engine.snapshot.configuration)
        XCTAssertThrowsError(try JSONDecoder().decode(SessionSnapshot.self, from: Data("{}".utf8)))
    }

    func testEpisodeAlertStatusTracksTerminalFailureAcrossPersistence() throws {
        var s = Simulation(); s.run(306)
        let episode = try XCTUnwrap(s.engine.snapshot.current)
        let alert = try XCTUnwrap(s.emitted.first)
        XCTAssertEqual(s.engine.snapshot.alertStatus(for: episode), .pending)
        s.engine.permanentlyFailed(alert.eventId, at: s.time)
        XCTAssertEqual(s.engine.snapshot.alertStatus(for: episode), .failed)
        let restored = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(s.engine.snapshot))
        XCTAssertEqual(restored.alertStatus(for: episode), .failed)
        var other = CryEpisode(startedAt: s.time)
        XCTAssertEqual(restored.alertStatus(for: other), .notQueued)
        other.alertQueuedAt = s.time
        XCTAssertEqual(restored.alertStatus(for: other), .acknowledged)
        other.alertSentAt = s.time
        XCTAssertEqual(restored.alertStatus(for: other), .sent)
    }
    func testDeliveryDoesNotCreateListenerRepeats() throws {
        var s = Simulation(); s.run(306)
        s.engine.delivered(try XCTUnwrap(s.emitted.first?.eventId), at: s.time)
        s.run(600)
        XCTAssertEqual(s.emitted.count, 1)
        XCTAssertTrue(s.engine.snapshot.pending.isEmpty)
        XCTAssertEqual(s.engine.snapshot.alertStatus(for: try XCTUnwrap(s.engine.snapshot.current)), .sent)
    }
    func testSnoozeSelectionValidationAndPersistence() throws {
        XCTAssertEqual(MonitoringConfiguration.snoozeDurations.count, 15)
        XCTAssertEqual(MonitoringConfiguration.snoozeDurations.first, 60)
        XCTAssertEqual(MonitoringConfiguration.snoozeDurations.last, 900)
        for duration in MonitoringConfiguration.snoozeDurations {
            var config = MonitoringConfiguration(); config.snoozeDuration = duration
            XCTAssertTrue(config.isValid)
            XCTAssertEqual(try JSONDecoder().decode(MonitoringConfiguration.self, from: JSONEncoder().encode(config)).snoozeDuration, duration)
        }
        for duration in [0.0, 30, 61, 90, 960, .infinity, .nan] {
            var config = MonitoringConfiguration(); config.snoozeDuration = duration
            XCTAssertFalse(config.isValid)
        }
    }

}
