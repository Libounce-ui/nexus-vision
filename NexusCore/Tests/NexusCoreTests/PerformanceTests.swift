import XCTest
@testable import NexusCore

final class PerfMonitorTests: XCTestCase {

    func testPercentiles() {
        let sorted = (1...100).map { Double($0) }
        XCTAssertEqual(PerfMonitor.percentile(sorted, 0.5), 50.5, accuracy: 1e-9)
        XCTAssertEqual(PerfMonitor.percentile(sorted, 0.95), 95.05, accuracy: 1e-9)
        XCTAssertEqual(PerfMonitor.percentile(sorted, 0), 1)
        XCTAssertEqual(PerfMonitor.percentile(sorted, 1), 100)
        XCTAssertEqual(PerfMonitor.percentile([], 0.5), 0)
        XCTAssertEqual(PerfMonitor.percentile([7], 0.95), 7)
    }

    func testRecordStatsAndWindow() {
        let m = PerfMonitor(window: 10)
        for i in 1...20 { m.record("detector", milliseconds: Double(i)) }
        let s = m.stats("detector")
        XCTAssertEqual(s?.count, 10)
        XCTAssertEqual(s?.last, 20)
        // Fenêtre = 11…20.
        XCTAssertEqual(s?.p50 ?? 0, 15.5, accuracy: 1e-9)
        XCTAssertEqual(s?.p95 ?? 0, 19.55, accuracy: 1e-9)
        XCTAssertNil(m.stats("embedding"))
    }

    func testInvalidValuesIgnored() {
        let m = PerfMonitor()
        m.record("hands", milliseconds: .nan)
        m.record("hands", milliseconds: -1)
        m.record("hands", milliseconds: .infinity)
        XCTAssertNil(m.stats("hands"))
        m.record("hands", milliseconds: 4)
        XCTAssertEqual(m.stats("hands")?.count, 1)
    }

    func testSnapshotOrderAndAdvice() {
        let m = PerfMonitor()
        for _ in 0..<20 {
            m.record("hands", milliseconds: 5)
            m.record("detector", milliseconds: 12)
            m.record("embedding", milliseconds: 40)
            m.record("total", milliseconds: 50)
        }
        let snap = m.snapshot(level: .full)
        XCTAssertEqual(snap.stages.map { $0.name }, ["hands", "detector", "embedding", "total"])
        XCTAssertEqual(snap.level, .full)
        XCTAssertEqual(snap.stage("embedding")?.p95, 40)
        XCTAssertTrue(snap.advice.contains { $0.hasPrefix("SigLIP lent") && $0.contains("1 recadrage/image") }, "\(snap.advice)")
        XCTAssertFalse(snap.advice.contains { $0.hasPrefix("Détecteur lent") })

        let reduced = m.snapshot(level: .reduced)
        XCTAssertTrue(reduced.advice.contains { $0.hasPrefix("Charge réduite") })
    }

    func testAllWithinBudgetAdvice() {
        let m = PerfMonitor()
        XCTAssertEqual(m.snapshot(level: .full).advice, [])
        m.record("total", milliseconds: 30)
        XCTAssertEqual(m.snapshot(level: .full).advice, ["Tout tient dans le budget."])
        m.reset()
        XCTAssertTrue(m.snapshot(level: .full).stages.isEmpty)
    }

    func testSnapshotCodable() throws {
        let m = PerfMonitor()
        m.record("segmentation", milliseconds: 200)
        let snap = m.snapshot(level: .minimal)
        XCTAssertTrue(snap.advice.contains { $0.hasPrefix("SAM 2 lent") })
        let back = try JSONDecoder().decode(PerfSnapshot.self, from: JSONEncoder().encode(snap))
        XCTAssertEqual(back, snap)
    }
}

final class PerfSchedulerTests: XCTestCase {

    func testPlansPerLevel() {
        XCTAssertEqual(LoadLevel.full.plan, StagePlan(detectorInterval: 1, embeddingsPerFrame: 2, segmentationAllowed: true))
        XCTAssertEqual(LoadLevel.reduced.plan, StagePlan(detectorInterval: 2, embeddingsPerFrame: 1, segmentationAllowed: true))
        XCTAssertEqual(LoadLevel.minimal.plan, StagePlan(detectorInterval: 3, embeddingsPerFrame: 0, segmentationAllowed: false))
    }

    func testStartsFullWithinBudget() {
        var s = PerfScheduler()
        for _ in 0..<50 {
            let r = s.plan(thermal: 0, recentFrameMs: 30)
            XCTAssertEqual(r.level, .full)
            XCTAssertEqual(r.plan, .full)
        }
    }

    func testDowngradeNeedsConsecutiveSlowFrames() {
        var s = PerfScheduler(targetFrameMs: 66)
        for _ in 0..<4 { XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 90).level, .full) }
        // Une image dans le budget remet le compteur à zéro.
        XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 60).level, .full)
        for _ in 0..<4 { XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 90).level, .full) }
        XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 90).level, .reduced)
        // Toujours lent : encore 5 images → minimal, puis on y reste.
        for _ in 0..<4 { XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 90).level, .reduced) }
        XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 90).level, .minimal)
        for _ in 0..<10 { XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 200).level, .minimal) }
    }

    func testHysteresisOnUpgrade() {
        var s = PerfScheduler(targetFrameMs: 66)
        for _ in 0..<5 { _ = s.plan(thermal: 0, recentFrameMs: 100) }
        XCTAssertEqual(s.level, .reduced)
        // Juste sous le budget (bande morte 46…66 ms) : pas de remontée, même longtemps.
        for _ in 0..<100 { XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 55).level, .reduced) }
        // Rapide (< 70 % du budget) : remontée après 30 images de suite seulement.
        for _ in 0..<29 { XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 30).level, .reduced) }
        XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 30).level, .full)
    }

    func testNoFlipFlopOnAlternatingFrames() {
        var s = PerfScheduler(targetFrameMs: 66)
        var changes = 0
        var last = LoadLevel.full
        for i in 0..<200 {
            let level = s.plan(thermal: 0, recentFrameMs: i % 2 == 0 ? 80 : 40).level
            if level != last { changes += 1 }
            last = level
        }
        XCTAssertEqual(changes, 0)
    }

    func testThermalCapsImmediately() {
        var s = PerfScheduler()
        XCTAssertEqual(s.plan(thermal: 1, recentFrameMs: 20).level, .full)
        XCTAssertEqual(s.plan(thermal: 2, recentFrameMs: 20).level, .reduced)
        XCTAssertEqual(s.plan(thermal: 3, recentFrameMs: 20).plan, .minimal)
        XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 20).level, .full, "le plafond thermique ne pénalise pas le budget")
        XCTAssertEqual(s.budgetLevel, .full)
    }

    func testInvalidFrameTimeIsIgnored() {
        var s = PerfScheduler()
        for _ in 0..<20 { XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: .nan).level, .full) }
        for _ in 0..<20 { XCTAssertEqual(s.plan(thermal: 0, recentFrameMs: 0).level, .full) }
        for _ in 0..<5 { _ = s.plan(thermal: 0, recentFrameMs: 100) }
        XCTAssertEqual(s.level, .reduced)
        s.reset()
        XCTAssertEqual(s.level, .full)
    }
}
