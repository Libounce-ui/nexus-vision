import XCTest
@testable import NexusCore

final class GazeTests: XCTestCase {

    // MARK: Ajustement affine

    func testAffineFitRecoversKnownMap() {
        let truth = AffineMap2D(a: 2.5, b: 0.3, c: 0.1, d: -0.2, e: 1.8, f: 0.4)
        let raws = [NPoint(x: 0, y: 0), NPoint(x: 0.1, y: 0), NPoint(x: 0, y: 0.1),
                    NPoint(x: 0.1, y: 0.1), NPoint(x: 0.05, y: 0.07)]
        let samples = raws.map { GazeSample(raw: $0, target: truth.apply($0)) }
        let fit = try! XCTUnwrap(GazeCalibrator.fit(samples))
        XCTAssertTrue(fit.isFullAffine)
        XCTAssertEqual(fit.map.a, truth.a, accuracy: 1e-9)
        XCTAssertEqual(fit.map.b, truth.b, accuracy: 1e-9)
        XCTAssertEqual(fit.map.c, truth.c, accuracy: 1e-9)
        XCTAssertEqual(fit.map.d, truth.d, accuracy: 1e-9)
        XCTAssertEqual(fit.map.e, truth.e, accuracy: 1e-9)
        XCTAssertEqual(fit.map.f, truth.f, accuracy: 1e-9)
        XCTAssertEqual(fit.rms, 0, accuracy: 1e-9)
    }

    func testAffineFitHandlesMirroredAxis() {
        // Axe x inversé (convention miroir possible côté ARKit) : la calibration doit l'absorber.
        let truth = AffineMap2D(a: -4, b: 0, c: 0.5, d: 0, e: 4, f: 0.2)
        let raws = [NPoint(x: 0, y: 0), NPoint(x: 0.1, y: 0.02), NPoint(x: -0.1, y: 0.05), NPoint(x: 0.03, y: 0.15)]
        let fit = try! XCTUnwrap(GazeCalibrator.fit(raws.map { GazeSample(raw: $0, target: truth.apply($0)) }))
        XCTAssertEqual(fit.map.a, -4, accuracy: 1e-9)
        XCTAssertLessThan(fit.map.determinant, 0)
    }

    func testAffineFitIsLeastSquaresWithNoise() {
        let truth = AffineMap2D(a: 3, b: 0, c: 0.5, d: 0, e: 3, f: 0.5)
        var samples: [GazeSample] = []
        let noise = [0.01, -0.012, 0.008, -0.004, 0.006, -0.01, 0.003, -0.002, 0.009]
        var k = 0
        for x in stride(from: -0.1, through: 0.1, by: 0.1) {
            for y in stride(from: -0.1, through: 0.1, by: 0.1) {
                var t = truth.apply(NPoint(x: x, y: y))
                t.x += noise[k % noise.count]
                t.y -= noise[(k + 3) % noise.count]
                k += 1
                samples.append(GazeSample(raw: NPoint(x: x, y: y), target: t))
            }
        }
        let fit = try! XCTUnwrap(GazeCalibrator.fit(samples))
        XCTAssertEqual(fit.map.a, 3, accuracy: 0.1)
        XCTAssertEqual(fit.map.e, 3, accuracy: 0.1)
        XCTAssertLessThan(fit.rms, 0.015)
    }

    func testCollinearPointsFallBackToTranslation() {
        let base = AffineMap2D.scaleTranslate(sx: 2, sy: 2, tx: 0, ty: 0)
        // Trois points alignés : affine impossible.
        let samples = [0.0, 0.1, 0.2].map { x in
            GazeSample(raw: NPoint(x: x, y: x), target: NPoint(x: 2 * x + 0.05, y: 2 * x - 0.03))
        }
        let fit = try! XCTUnwrap(GazeCalibrator.fit(samples, base: base))
        XCTAssertFalse(fit.isFullAffine)
        XCTAssertEqual(fit.map.a, 2, accuracy: 1e-12)
        XCTAssertEqual(fit.map.c, 0.05, accuracy: 1e-9)
        XCTAssertEqual(fit.map.f, -0.03, accuracy: 1e-9)
    }

    func testSingleSampleGivesTranslationAndEmptyGivesNil() {
        XCTAssertNil(GazeCalibrator.fit([]))
        let fit = try! XCTUnwrap(GazeCalibrator.fit([GazeSample(raw: NPoint(x: 0.4, y: 0.4),
                                                                target: NPoint(x: 0.5, y: 0.3))]))
        XCTAssertFalse(fit.isFullAffine)
        let p = fit.map.apply(NPoint(x: 0.4, y: 0.4))
        XCTAssertEqual(p.x, 0.5, accuracy: 1e-12)
        XCTAssertEqual(p.y, 0.3, accuracy: 1e-12)
    }

    func testCalibrationCodableRoundTrip() throws {
        let cal = GazeCalibration(map: AffineMap2D(a: 1, b: 2, c: 3, d: 4, e: 5, f: 6), rms: 0.03,
                                  sampleCount: 5, isFullAffine: true, createdAt: 100)
        let data = try JSONEncoder().encode(cal)
        XCTAssertEqual(try JSONDecoder().decode(GazeCalibration.self, from: data), cal)
        XCTAssertEqual(cal.qualityLabel, "Bonne")
    }

    // MARK: Session de calibration

    func testCalibrationSessionCollectsFiveTargets() {
        let truth = AffineMap2D(a: 5, b: 0, c: 0.5, d: 0, e: 5, f: 0.5)
        var session = GazeCalibrationSession()
        var t = 0.0
        var finished = false
        var steps = 0
        while !finished && steps < 2000 {
            steps += 1
            // Point brut = inverse de la vérité, avec une saccade (point aberrant) au début de chaque cible.
            let target = session.currentTarget ?? .zero
            let elapsed = session.targetProgress(at: t)
            var raw = NPoint(x: (target.x - 0.5) / 5, y: (target.y - 0.5) / 5)
            if elapsed < 0.1 { raw = NPoint(x: 0.3, y: -0.3) }
            if session.offer(raw: raw, at: t) == .finished { finished = true }
            t += 1.0 / 60.0
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(session.samples.count, 5)
        XCTAssertEqual(session.skipped, 0)
        let cal = try! XCTUnwrap(session.result(base: .identity, createdAt: 0))
        XCTAssertTrue(cal.isFullAffine)
        XCTAssertLessThan(cal.rms, 1e-6)
        let p = cal.map.apply(NPoint(x: 0.05, y: -0.02))
        let q = truth.apply(NPoint(x: 0.05, y: -0.02))
        XCTAssertEqual(p.x, q.x, accuracy: 1e-6)
        XCTAssertEqual(p.y, q.y, accuracy: 1e-6)
        // Une cible dure ~1,15 s : 5 cibles en moins de 7 s.
        XCTAssertLessThan(t, 7)
    }

    func testCalibrationSessionSkipsTargetWithoutFace() {
        var session = GazeCalibrationSession()
        var t = 0.0
        // Première cible : aucun visage pendant 3 s → abandonnée.
        var event = GazeCalibrationEvent.none
        while event == .none && t < 5 {
            event = session.offer(raw: nil, at: t)
            t += 1.0 / 60.0
        }
        XCTAssertEqual(event, .nextTarget(1))
        XCTAssertEqual(session.skipped, 1)
        XCTAssertGreaterThanOrEqual(t, 3.0)
        XCTAssertNil(session.result(base: .identity, createdAt: 0))
    }

    func testMedianIsRobust() {
        let m = GazeCalibrationSession.median([NPoint(x: 0, y: 0), NPoint(x: 1, y: 1), NPoint(x: 0.1, y: 0.1),
                                               NPoint(x: 0.12, y: 0.08), NPoint(x: 9, y: -9)])
        XCTAssertEqual(m.x, 0.12, accuracy: 1e-12)
        XCTAssertEqual(m.y, 0.08, accuracy: 1e-12)
    }

    // MARK: Fixation

    func testFixationDetectedAfterMinDuration() {
        var det = FixationDetector(maxDispersion: 0.05, minDuration: 0.3)
        var t = 0.0
        var first: Double?
        for i in 0..<40 {
            let jitter = (i % 2 == 0) ? 0.008 : -0.008
            if det.add(NPoint(x: 0.5 + jitter, y: 0.5 - jitter), at: t) != nil, first == nil { first = t }
            t += 1.0 / 60.0
        }
        let f = try! XCTUnwrap(first)
        XCTAssertEqual(f, 0.3, accuracy: 0.02)
        let fix = try! XCTUnwrap(det.current)
        XCTAssertEqual(fix.center.x, 0.5, accuracy: 0.01)
        XCTAssertGreaterThan(fix.duration, 0.6)
    }

    func testSaccadeBreaksFixation() {
        var det = FixationDetector(maxDispersion: 0.05, minDuration: 0.3)
        var t = 0.0
        for _ in 0..<30 { det.add(NPoint(x: 0.2, y: 0.2), at: t); t += 1.0 / 60.0 }
        XCTAssertNotNil(det.current)
        XCTAssertNil(det.add(NPoint(x: 0.8, y: 0.7), at: t))
        t += 1.0 / 60.0
        // Nouvelle fixation au nouvel endroit après 0,3 s.
        var found = false
        for _ in 0..<25 {
            if let f = det.add(NPoint(x: 0.8, y: 0.7), at: t) { found = true; XCTAssertEqual(f.center.x, 0.8, accuracy: 1e-9) }
            t += 1.0 / 60.0
        }
        XCTAssertTrue(found)
    }

    func testGapResetsFixation() {
        var det = FixationDetector(maxDispersion: 0.05, minDuration: 0.3, maxGap: 0.2)
        var t = 0.0
        for _ in 0..<30 { det.add(NPoint(x: 0.4, y: 0.4), at: t); t += 1.0 / 60.0 }
        XCTAssertNotNil(det.current)
        XCTAssertNil(det.add(NPoint(x: 0.4, y: 0.4), at: t + 0.5))
    }

    // MARK: Cible regardée

    private let cup = GazeCandidate(id: 1, box: NRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2))
    private let book = GazeCandidate(id: 2, box: NRect(x: 0.6, y: 0.2, width: 0.3, height: 0.4))

    func testTargeterNeedsSwitchDelayAndKeepsTargetNearEdge() {
        var tg = GazeTargeter(switchDelay: 0.2, loseDelay: 0.4)
        let cands = [cup, book]
        XCTAssertNil(tg.update(point: NPoint(x: 0.3, y: 0.3), candidates: cands, at: 0))
        XCTAssertNil(tg.update(point: NPoint(x: 0.3, y: 0.3), candidates: cands, at: 0.1))
        XCTAssertEqual(tg.update(point: NPoint(x: 0.3, y: 0.3), candidates: cands, at: 0.21), 1)
        // Juste hors de la boîte mais dans la marge collante : on garde.
        XCTAssertEqual(tg.update(point: NPoint(x: 0.45, y: 0.3), candidates: cands, at: 0.3), 1)
        // Passage bref sur le livre (< switchDelay) : on garde la tasse.
        XCTAssertEqual(tg.update(point: NPoint(x: 0.7, y: 0.3), candidates: cands, at: 0.35), 1)
        XCTAssertEqual(tg.update(point: NPoint(x: 0.3, y: 0.3), candidates: cands, at: 0.40), 1)
        // Regard prolongé sur le livre : bascule.
        _ = tg.update(point: NPoint(x: 0.7, y: 0.3), candidates: cands, at: 0.5)
        XCTAssertEqual(tg.update(point: NPoint(x: 0.7, y: 0.3), candidates: cands, at: 0.75), 2)
    }

    func testTargeterLosesTargetAfterDelayInEmptySpace() {
        var tg = GazeTargeter(switchDelay: 0.0, loseDelay: 0.4)
        XCTAssertEqual(tg.update(point: NPoint(x: 0.3, y: 0.3), candidates: [cup], at: 0), 1)
        XCTAssertEqual(tg.update(point: NPoint(x: 0.3, y: 0.9), candidates: [cup], at: 0.1), 1)
        XCTAssertEqual(tg.update(point: NPoint(x: 0.3, y: 0.9), candidates: [cup], at: 0.3), 1)
        XCTAssertNil(tg.update(point: NPoint(x: 0.3, y: 0.9), candidates: [cup], at: 0.55))
    }

    func testTargeterHoldsDuringMissingGazeAndDropsVanishedObject() {
        var tg = GazeTargeter(switchDelay: 0.0)
        XCTAssertEqual(tg.update(point: NPoint(x: 0.3, y: 0.3), candidates: [cup], at: 0), 1)
        XCTAssertEqual(tg.update(point: nil, candidates: [cup], at: 1.0), 1)
        XCTAssertNil(tg.update(point: nil, candidates: [book], at: 1.1))
    }

    func testTargeterPrefersSmallerInnerObject() {
        let pen = GazeCandidate(id: 3, box: NRect(x: 0.7, y: 0.3, width: 0.05, height: 0.05))
        var tg = GazeTargeter(switchDelay: 0.1)
        let cands = [book, pen]
        _ = tg.update(point: NPoint(x: 0.65, y: 0.5), candidates: cands, at: 0)
        XCTAssertEqual(tg.update(point: NPoint(x: 0.65, y: 0.5), candidates: cands, at: 0.15), 2)
        _ = tg.update(point: NPoint(x: 0.72, y: 0.32), candidates: cands, at: 0.2)
        XCTAssertEqual(tg.update(point: NPoint(x: 0.72, y: 0.32), candidates: cands, at: 0.35), 3)
    }

    func testNearestWithinRadius() {
        let c = GazeTargeter.candidate(at: NPoint(x: 0.43, y: 0.3), in: [cup], margin: 0.0, radius: 0.05)
        XCTAssertEqual(c?.id, 1)
        XCTAssertNil(GazeTargeter.candidate(at: NPoint(x: 0.5, y: 0.3), in: [cup], margin: 0.0, radius: 0.05))
    }

    // MARK: Sélection

    func testDwellSelectsOnceUntilGazeLeaves() {
        var sel = DwellSelector(mode: .dwell, dwellTime: 1.0)
        XCTAssertEqual(sel.update(target: 1, at: 0), .none)
        XCTAssertEqual(sel.update(target: 1, at: 0.5), .none)
        XCTAssertEqual(sel.progress(at: 0.5), 0.5, accuracy: 1e-9)
        XCTAssertEqual(sel.update(target: 1, at: 1.0), .select(id: 1))
        XCTAssertEqual(sel.update(target: 1, at: 2.5), .none)       // pas de re-sélection (effet Midas)
        XCTAssertEqual(sel.progress(at: 2.5), 0)
        XCTAssertEqual(sel.update(target: nil, at: 2.6), .none)
        XCTAssertEqual(sel.update(target: 1, at: 2.7), .none)
        XCTAssertEqual(sel.update(target: 1, at: 3.75), .select(id: 1))
    }

    func testDwellPausesWhileEyesClosed() {
        var sel = DwellSelector(mode: .dwell, dwellTime: 1.0)
        _ = sel.update(target: 1, at: 0)
        _ = sel.update(target: 1, at: 0.5)
        XCTAssertEqual(sel.update(target: 1, at: 1.0, paused: true), .none)
        XCTAssertEqual(sel.update(target: 1, at: 1.2), .none)    // 0,5 s yeux fermés non comptées
        XCTAssertEqual(sel.update(target: 1, at: 1.5), .select(id: 1))
    }

    func testLookAndConfirmNeedsArmingThenConfirmation() {
        var sel = DwellSelector(mode: .lookAndConfirm, dwellTime: 1.0, armTime: 0.4)
        _ = sel.update(target: 2, at: 0)
        XCTAssertEqual(sel.confirm(at: 0.2), .none)                  // pas encore armé
        XCTAssertEqual(sel.update(target: 2, at: 2.0), .none)        // jamais de sélection sans confirmation
        XCTAssertTrue(sel.isArmed(at: 2.0))
        XCTAssertEqual(sel.confirm(at: 2.0), .select(id: 2))
        XCTAssertEqual(sel.confirm(at: 2.1), .none)
    }

    // MARK: Clignement

    func testNaturalBlinkIgnoredLongBlinkDetected() {
        var b = BlinkDetector()
        var t = 0.0
        func feed(_ v: Double, _ duration: Double) -> Bool {
            var fired = false
            let end = t + duration
            while t < end - 1e-9 {
                if b.update(left: v, right: v, at: t) { fired = true }
                t += 1.0 / 60.0
            }
            return fired
        }
        XCTAssertFalse(feed(0.0, 0.5))
        XCTAssertFalse(feed(0.9, 0.15))   // clignement naturel
        XCTAssertFalse(feed(0.0, 0.5))
        XCTAssertFalse(feed(0.9, 0.6))    // volontaire : rien tant que fermé
        XCTAssertTrue(feed(0.0, 0.1))     // détecté à la réouverture
        XCTAssertFalse(feed(0.9, 2.0))    // trop long : yeux fermés, pas une commande
        XCTAssertFalse(feed(0.0, 0.1))
    }

    func testWinkWithOneEyeIsNotABlinkCommand() {
        var b = BlinkDetector()
        var fired = false
        var t = 0.0
        for _ in 0..<40 { if b.update(left: 0.95, right: 0.1, at: t) { fired = true }; t += 1.0 / 60.0 }
        for _ in 0..<10 { if b.update(left: 0.0, right: 0.0, at: t) { fired = true }; t += 1.0 / 60.0 }
        XCTAssertFalse(fired)
    }

    // MARK: Confiance

    func testConfidenceHeuristic() {
        let good = GazeConfidence.estimate(faceDistance: 0.4, blink: 0.05, calibrationRMS: 0.02, worldTrackingNormal: true)
        let uncal = GazeConfidence.estimate(faceDistance: 0.4, blink: 0.05, calibrationRMS: nil, worldTrackingNormal: true)
        let far = GazeConfidence.estimate(faceDistance: 1.0, blink: 0.05, calibrationRMS: 0.02, worldTrackingNormal: true)
        let closed = GazeConfidence.estimate(faceDistance: 0.4, blink: 0.9, calibrationRMS: 0.02, worldTrackingNormal: true)
        XCTAssertGreaterThan(good, 0.85)
        XCTAssertLessThan(uncal, good)
        XCTAssertLessThan(far, good)
        XCTAssertLessThan(closed, 0.05)
        XCTAssertEqual(GazeConfidence.lateralError(distance: 5, degrees: 3), 0.262, accuracy: 0.001)
    }

    func testStateLabels() {
        XCTAssertTrue(GazeState.tracking.hasGaze)
        XCTAssertFalse(GazeState.noFace.hasGaze)
        XCTAssertEqual(GazeState.eyesClosed.frenchLabel, "Yeux fermés")
        XCTAssertEqual(GazeTargetMode.screen.frenchLabel, "Écran")
    }
}
