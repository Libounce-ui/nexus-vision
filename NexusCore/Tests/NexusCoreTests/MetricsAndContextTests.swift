import XCTest
@testable import NexusCore

final class MetricsTests: XCTestCase {

    func testPercentileLinearInterpolation() {
        var s = RollingStats(capacity: 10)
        XCTAssertNil(s.mean)
        XCTAssertNil(s.p50)
        for v in [10.0, 20, 30, 40] { s.add(v) }
        XCTAssertEqual(s.count, 4)
        XCTAssertEqual(s.mean ?? 0, 25, accuracy: 1e-12)
        XCTAssertEqual(s.percentile(0) ?? 0, 10, accuracy: 1e-12)
        XCTAssertEqual(s.percentile(100) ?? 0, 40, accuracy: 1e-12)
        // rang = 0,5 × 3 = 1,5 → entre 20 et 30
        XCTAssertEqual(s.p50 ?? 0, 25, accuracy: 1e-12)
        // rang = 0,95 × 3 = 2,85 → 30 + 0,85 × 10
        XCTAssertEqual(s.p95 ?? 0, 38.5, accuracy: 1e-12)
        // Hors bornes → bornée.
        XCTAssertEqual(s.percentile(150) ?? 0, 40, accuracy: 1e-12)
        XCTAssertEqual(s.percentile(-5) ?? 0, 10, accuracy: 1e-12)
    }

    func testPercentileSingleValueAndUnsortedInput() {
        var s = RollingStats()
        s.add(7)
        XCTAssertEqual(s.p95, 7)
        s.reset()
        for v in [5.0, 1, 4, 2, 3] { s.add(v) }
        XCTAssertEqual(s.p50 ?? 0, 3, accuracy: 1e-12)
        s.add(.nan)
        XCTAssertEqual(s.count, 5, "les valeurs non finies sont ignorées")
    }

    func testRollingCapacityKeepsMostRecent() {
        var s = RollingStats(capacity: 3)
        for v in [100.0, 1, 2, 3] { s.add(v) }
        XCTAssertEqual(s.count, 3)
        XCTAssertEqual(s.mean ?? 0, 2, accuracy: 1e-12)
        XCTAssertEqual(s.maximum, 3)
        s.reset()
        XCTAssertEqual(s.count, 0)
    }

    func testRateMeter() {
        var r = RateMeter(window: 1.0)
        XCTAssertEqual(r.rate(at: 0), 0)
        for i in 0..<30 { r.tick(at: Double(i) / 30) }      // 30 évènements entre 0 et 0,967 s
        XCTAssertEqual(r.rate(at: 0.99), 30, accuracy: 1e-9)
        // Plus tard sans évènement : la fenêtre ]0,51 ; 1,51] ne contient que 16/30 … 29/30, soit 14 ticks.
        XCTAssertEqual(r.rate(at: 1.51), 14, accuracy: 1e-9)
        XCTAssertEqual(r.rate(at: 3), 0)
        r.reset()
        XCTAssertEqual(r.rate(at: 0.5), 0)
    }

    func testRateMeterHalfWindow() {
        var r = RateMeter(window: 0.5)
        for i in 0..<20 { r.tick(at: Double(i) * 0.1) }      // 10 Hz
        XCTAssertEqual(r.rate(at: 1.95), 10, accuracy: 1e-9)  // ticks 1,5 … 1,9 → 5 / 0,5 s
    }

    func testMotionLevel() {
        XCTAssertEqual(MotionLevel.from(rotationRate: nil), .unknown)
        XCTAssertEqual(MotionLevel.from(rotationRate: .nan), .unknown)
        XCTAssertEqual(MotionLevel.from(rotationRate: 0.1), .stable)
        XCTAssertEqual(MotionLevel.from(rotationRate: 0.35), .moving)
        XCTAssertEqual(MotionLevel.from(rotationRate: 1.59), .moving)
        XCTAssertEqual(MotionLevel.from(rotationRate: 1.6), .fast)
        XCTAssertEqual(MotionLevel.from(rotationRate: -3), .fast)
        XCTAssertEqual(MotionLevel.stable.frenchLabel, "Stable")
        XCTAssertEqual(MotionLevel.fast.frenchLabel, "Rapide")
    }
}

final class ContextBufferTests: XCTestCase {

    private func obs(_ t: Double, hands: Int = 1, label: String? = nil) -> SceneObservation {
        SceneObservation(timestamp: t, handCount: hands, gestures: hands > 0 ? [.point] : [], trackedBox: nil,
                         trackedLabel: label, motion: .stable)
    }

    func testExpiresWithSimulatedClock() {
        var b = ContextBuffer(window: 5, capacity: 150)
        var clock = 100.0
        for _ in 0..<60 {             // 6 s à 10 Hz
            b.append(obs(clock))
            clock += 0.1
        }
        // Seules les 5 dernières secondes restent (≈ 51 observations, bornes incluses).
        let newest = b.observations.last!.timestamp
        XCTAssertTrue(b.observations.allSatisfy { $0.timestamp >= newest - 5 })
        XCTAssertGreaterThanOrEqual(b.count, 50)
        XCTAssertLessThanOrEqual(b.count, 51)
        // Ordre chronologique.
        XCTAssertEqual(b.observations.map(\.timestamp), b.observations.map(\.timestamp).sorted())

        // Le temps passe sans nouvelle observation.
        b.expire(now: newest + 4.95)
        XCTAssertLessThanOrEqual(b.count, 1)
        b.expire(now: newest + 10)
        XCTAssertEqual(b.count, 0)
    }

    func testCapacityBound() {
        var b = ContextBuffer(window: 5, capacity: 10)
        for i in 0..<25 { b.append(obs(Double(i) * 0.01)) }
        XCTAssertEqual(b.count, 10)
        XCTAssertEqual(b.observations.first?.timestamp ?? 0, 0.15, accuracy: 1e-9)
        XCTAssertEqual(b.capacity, 10)
        XCTAssertEqual(b.window, 5)
    }

    func testPurge() {
        var b = ContextBuffer()
        b.append(obs(1)); b.append(obs(2))
        b.purge()
        XCTAssertEqual(b.count, 0)
        XCTAssertNil(b.observation(secondsAgo: 0, now: 2))
    }

    func testObservationSecondsAgo() {
        var b = ContextBuffer(window: 5)
        for i in 0...50 { b.append(obs(10 + Double(i) * 0.1, label: i <= 25 ? "cup" : nil)) }   // 10,0 → 15,0
        let now = 15.0
        let three = b.observation(secondsAgo: 3, now: now)
        XCTAssertEqual(three?.timestamp ?? 0, 12.0, accuracy: 1e-9)
        XCTAssertEqual(three?.trackedLabel, "cup")
        XCTAssertEqual(b.observation(secondsAgo: 0, now: now)?.timestamp ?? 0, 15.0, accuracy: 1e-9)
        XCTAssertNil(b.observation(secondsAgo: 6, now: now), "hors fenêtre")
        XCTAssertNil(b.observation(secondsAgo: -1, now: now))
    }

    func testOutOfOrderAppendKeepsChronology() {
        var b = ContextBuffer()
        b.append(obs(1.0)); b.append(obs(1.2)); b.append(obs(1.1))
        XCTAssertEqual(b.observations.map(\.timestamp), [1.0, 1.1, 1.2])
    }
}

final class TimerEngineTests: XCTestCase {

    func testStartRemainingAndFinish() {
        var t = TimerEngine()
        XCTAssertNil(t.active)
        XCTAssertNil(t.remaining(now: 0))
        XCTAssertFalse(t.isFinished(now: 0))

        let a = t.start(duration: 300, now: 1000)
        XCTAssertEqual(a?.deadline, 1300)
        XCTAssertEqual(t.remaining(now: 1000.5) ?? 0, 299.5, accuracy: 1e-9)
        XCTAssertFalse(t.isFinished(now: 1299.9))
        XCTAssertTrue(t.isFinished(now: 1300))
        XCTAssertEqual(t.remaining(now: 2000), 0, "jamais négatif")
        XCTAssertTrue(t.isRunning(now: 1100))
        XCTAssertFalse(t.isRunning(now: 1400))
    }

    func testInvalidDurationsAreRejected() {
        var t = TimerEngine()
        XCTAssertNil(t.start(duration: 0, now: 0))
        XCTAssertNil(t.start(duration: -5, now: 0))
        XCTAssertNil(t.start(duration: 24 * 3600 + 1, now: 0))
        XCTAssertNil(t.start(duration: .infinity, now: 0))
        XCTAssertNil(t.start(duration: .nan, now: 0))
        XCTAssertNil(t.active)
        XCTAssertNotNil(t.start(duration: 24 * 3600, now: 0))
    }

    func testReplaceAndCancel() {
        var t = TimerEngine()
        let first = t.start(duration: 60, now: 0)
        let second = t.start(duration: 120, now: 10)
        XCTAssertNotEqual(first?.id, second?.id)
        XCTAssertEqual(t.active?.duration, 120)
        t.cancel()
        XCTAssertNil(t.active)
        XCTAssertNil(t.remaining(now: 20))
    }

    func testFormat() {
        XCTAssertEqual(TimerEngine.format(299), "4:59")
        XCTAssertEqual(TimerEngine.format(298.2), "4:59", "arrondi à la seconde supérieure")
        XCTAssertEqual(TimerEngine.format(300), "5:00")
        XCTAssertEqual(TimerEngine.format(0.3), "0:01")
        XCTAssertEqual(TimerEngine.format(0), "0:00")
        XCTAssertEqual(TimerEngine.format(-4), "0:00")
        XCTAssertEqual(TimerEngine.format(59), "0:59")
        XCTAssertEqual(TimerEngine.format(3723), "1:02:03")
        XCTAssertEqual(TimerEngine.format(36000), "10:00:00")
    }

    func testSpokenDuration() {
        XCTAssertEqual(TimerEngine.spokenDuration(300), "5 minutes")
        XCTAssertEqual(TimerEngine.spokenDuration(90), "1 minute 30 secondes")
        XCTAssertEqual(TimerEngine.spokenDuration(45), "45 secondes")
        XCTAssertEqual(TimerEngine.spokenDuration(1), "1 seconde")
        XCTAssertEqual(TimerEngine.spokenDuration(3600), "1 heure")
        XCTAssertEqual(TimerEngine.spokenDuration(5400), "1 heure 30 minutes")
        XCTAssertEqual(TimerEngine.spokenDuration(7322), "2 heures 2 minutes 2 secondes")
    }
}
