import XCTest
@testable import NexusCore

/// v0.5 — regard plus précis : géométrie, modèle angulaire, ajustement robuste, fixation, calibration guidée,
/// stabilisation, magnétisme, placement, stockage, affinage implicite.
/// Les erreurs « ARKit » sont SYNTHÉTIQUES (gain < 1, biais, non-linéarité) : elles servent à vérifier les
/// algorithmes, pas à prédire la précision réelle.
final class GazeV05Tests: XCTestCase {

    private let deg = Double.pi / 180

    // MARK: Outils de simulation

    /// Générateur pseudo-aléatoire déterministe (LCG 64 bits) + loi normale (Box–Muller).
    private struct LCG {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(UInt64(1) << 53)
        }
        mutating func gauss() -> Double {
            let u1 = max(next(), 1e-12), u2 = next()
            return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
        }
    }

    /// Utilisateur simulé devant un iPad Pro 11" en paysage, avec une erreur ARKit synthétique.
    private struct Viewer {
        var geometry = GazeDeviceGeometry.iPadPro11M4
        var orientation = GazeScreenOrientation.landscapeRight
        var eye: GazeVec3
        var head: GazeMat3
        var yawBias = 2.0

        static func standard() -> Viewer {
            let g = GazeDeviceGeometry.iPadPro11M4
            let c = g.screenCenterDevice(.landscapeRight)
            let d = Double.pi / 180
            return Viewer(eye: GazeVec3(c.x + 0.01, c.y - 0.02, -0.38),
                          head: GazeMat3.rotationY(3 * d) * GazeMat3.rotationX(5 * d))
        }

        func rawAngles(trueYaw ty: Double, truePitch tp: Double) -> (Double, Double) {
            let d = Double.pi / 180
            return (0.72 * ty + yawBias * d + 0.15 * tp * ty, 0.62 * tp - 3 * d + 0.25 * ty * ty)
        }

        func target(_ u: NPoint) -> GazeVec3 {
            let pts = geometry.screenPoints(orientation)
            return geometry.devicePoint(fromScreenPoint: NPoint(x: u.x * pts.width, y: u.y * pts.height),
                                        orientation: orientation)
        }

        func observation(at target: GazeVec3, t: Double, noiseDeg: Double = 0, rng: inout LCG,
                         blink: Double = 0) -> GazeObservation {
            let d = Double.pi / 180
            let dir = (target - eye).normalized()!
            let a = GazeAngles.of(head.applyTransposed(dir))
            let r = rawAngles(trueYaw: a.yaw, truePitch: a.pitch)
            let raw = GazeAngles.direction(yaw: r.0 + rng.gauss() * noiseDeg * d,
                                           pitch: r.1 + rng.gauss() * noiseDeg * d)
            return GazeObservation(timestamp: t, eye: eye, headRotation: head, rawDirectionHead: raw, blink: blink)!
        }

        func sample(_ u: NPoint, weight: Double = 1) -> GazeAngleSample {
            var rng = LCG(state: 1)
            let tg = target(u)
            return GazeAngleSample.make(observation: observation(at: tg, t: 0, rng: &rng), target: tg,
                                        weight: weight)!
        }
    }

    private let validationTargets = GazeCalibrationProcedure.defaultValidationTargets

    // MARK: Géométrie

    func testObservationNormalizesReversedHeadFrame() {
        // Repère tête dont +z s'éloigne de l'écran : tourné de 180° autour de y, direction dans D inchangée.
        let reversed = GazeMat3.rotationY(Double.pi)
        let rawHead = GazeVec3(0.1, 0.05, -1).normalized()!
        let o = GazeObservation(timestamp: 0, eye: GazeVec3(0, 0, -0.4), headRotation: reversed,
                                rawDirectionHead: rawHead)!
        XCTAssertGreaterThan(o.head.c2.z, 0.99)
        XCTAssertGreaterThan(o.rawDirection.z, 0)
        let before = reversed.apply(rawHead)
        let after = o.rawDirectionDevice
        XCTAssertEqual(GazeAngles.degreesBetween(before, after), 0, accuracy: 1e-9)
    }

    func testObservationRejectsUserBehindScreenOrBackwardGaze() {
        XCTAssertNil(GazeObservation(timestamp: 0, eye: GazeVec3(0, 0, 0.3), headRotation: .identity,
                                     rawDirectionHead: GazeVec3(0, 0, 1)))
        XCTAssertNil(GazeObservation(timestamp: 0, eye: GazeVec3(0, 0, -0.4), headRotation: .identity,
                                     rawDirectionHead: GazeVec3(1, 0, 0.05)))
    }

    func testScreenIntersectionAndAngles() {
        let o = GazeObservation(timestamp: 0, eye: GazeVec3(0, 0, -0.4), headRotation: .identity,
                                rawDirectionHead: GazeVec3(0.1, 0.05, 0.4))!
        let p = try! XCTUnwrap(o.screenPoint(headDirection: o.rawDirection))
        XCTAssertEqual(p.x, 0.1, accuracy: 1e-9)
        XCTAssertEqual(p.y, 0.05, accuracy: 1e-9)
        XCTAssertEqual(o.distance, 0.4, accuracy: 1e-12)
        let a = GazeAngles.of(GazeVec3(0.3, -0.2, 0.9))
        let back = GazeAngles.direction(yaw: a.yaw, pitch: a.pitch)
        XCTAssertEqual(GazeAngles.degreesBetween(back, GazeVec3(0.3, -0.2, 0.9).normalized()!), 0, accuracy: 1e-9)
    }

    func testDeviceGeometryRoundTripsInEveryOrientation() {
        let g = GazeDeviceGeometry.iPadPro11M4
        XCTAssertEqual(g.pointsPerMeter, 834 / (1668.0 / 264 * 0.0254), accuracy: 1e-6)
        for o in GazeScreenOrientation.allCases {
            let p = NPoint(x: 123.4, y: 456.7)
            let d = g.devicePoint(fromScreenPoint: p, orientation: o)
            let back = g.screenPoint(fromDevice: NPoint(x: d.x, y: d.y), orientation: o)
            XCTAssertEqual(back.x, p.x, accuracy: 1e-9)
            XCTAssertEqual(back.y, p.y, accuracy: 1e-9)
            // La caméra arrière est dans l'emprise de l'écran (derrière lui) dans toutes les orientations.
            let c = g.cameraOffset(o), s = g.screenSize(o)
            XCTAssertTrue(c.x >= 0 && c.x <= s.width && c.y >= 0 && c.y <= s.height, "\(o)")
        }
        // Portrait : caméra en haut à droite vue de face ; paysage droite : en haut à gauche.
        XCTAssertGreaterThan(g.cameraOffset(.portrait).x, g.portraitScreenSize.width * 0.8)
        XCTAssertLessThan(g.cameraOffset(.landscapeRight).x, 0.02)
        XCTAssertLessThan(g.cameraOffset(.landscapeRight).y, 0.02)
        XCTAssertGreaterThan(g.cameraOffset(.landscapeLeft).x, 0.2)
        XCTAssertEqual(g.pointsPerDegree(atDistance: 0.35), 0.35 * tan(deg) * g.pointsPerMeter, accuracy: 1e-9)
    }

    // MARK: Ajustement

    func testFitRecoversSyntheticArkitErrorAndGeneralizesToNewHeadPose() {
        let viewer = Viewer.standard()
        let cal = GazeCalibrationProcedure.nineTargets.map { viewer.sample($0) }
        let report = try! XCTUnwrap(GazeModelFitter.fit(cal))
        XCTAssertEqual(report.model.featureCount, 8)
        XCTAssertLessThan(report.trainErrorDeg, 0.2)

        let val = validationTargets.map { viewer.sample($0) }
        for s in val {
            XCTAssertLessThan(report.model.errorDegrees(s), 0.3)
            XCTAssertGreaterThan(GazeAngularModel.identity.errorDegrees(s), 3)   // sans correction : plusieurs degrés
        }
        // Tête tournée et plus près : le modèle angulaire reste juste (la v0.4 affine se dégradait ici).
        var moved = viewer
        moved.eye = GazeVec3(viewer.eye.x + 0.04, viewer.eye.y - 0.02, -0.30)
        moved.head = GazeMat3.rotationY(-6 * deg) * GazeMat3.rotationX(-4 * deg)
        for u in validationTargets {
            XCTAssertLessThan(report.model.errorDegrees(moved.sample(u)), 0.5)
        }
    }

    func testPredictedScreenPointLandsOnTarget() {
        let viewer = Viewer.standard()
        let report = GazeModelFitter.fit(GazeCalibrationProcedure.nineTargets.map { viewer.sample($0) })!
        var rng = LCG(state: 3)
        let u = NPoint(x: 0.64, y: 0.8)
        let tg = viewer.target(u)
        let o = viewer.observation(at: tg, t: 0, rng: &rng)
        let p = try! XCTUnwrap(report.model.screenPoint(o))
        // < 3 mm sur l'écran à 38 cm.
        XCTAssertLessThan(hypot(p.x - tg.x, p.y - tg.y), 0.003)
    }

    func testRobustFitRejectsOutlierPoint() {
        let viewer = Viewer.standard()
        var cal = GazeCalibrationProcedure.thirteenTargets.map { viewer.sample($0) }
        cal[3].trueYaw += 6 * deg          // point mal fixé : regardait ailleurs
        let report = try! XCTUnwrap(GazeModelFitter.fit(cal))
        XCTAssertTrue(report.rejected[3])
        XCTAssertEqual(report.rejected.filter { $0 }.count, 1)
        for (i, r) in report.residualsDeg.enumerated() where i != 3 {
            XCTAssertLessThan(r, 1.0)
        }
    }

    func testCrossValidationIsMorePessimisticThanTrainingError() {
        let viewer = Viewer.standard()
        var rng = LCG(state: 11)
        let cal = GazeCalibrationProcedure.nineTargets.map { u -> GazeAngleSample in
            var s = viewer.sample(u)
            s.trueYaw += rng.gauss() * 0.4 * deg
            s.truePitch += rng.gauss() * 0.4 * deg
            return s
        }
        let report = try! XCTUnwrap(GazeModelFitter.fit(cal))
        let cv = try! XCTUnwrap(report.cvErrorDeg)
        XCTAssertGreaterThan(cv, report.trainErrorDeg)
        XCTAssertTrue(GazeModelFitter.defaultLambdas.contains(report.lambda))
    }

    func testFeatureCountGrowsWithSampleCount() {
        let viewer = Viewer.standard()
        let all = GazeCalibrationProcedure.nineTargets.map { viewer.sample($0) }
        XCTAssertNil(GazeModelFitter.fit([]))
        XCTAssertEqual(GazeModelFitter.fit(Array(all.prefix(2)))?.model.featureCount, 1)
        XCTAssertEqual(GazeModelFitter.fit(Array(all.prefix(5)))?.model.featureCount, 3)
        XCTAssertEqual(GazeModelFitter.fit(all)?.model.featureCount, 8)
        XCTAssertNil(GazeModelFitter.fit(Array(all.prefix(4)))?.cvErrorDeg)
    }

    func testStrongPriorKeepsCoefficientsNearPrior() {
        let viewer = Viewer.standard()
        let prior = GazeModelFitter.fit(GazeCalibrationProcedure.nineTargets.map { viewer.sample($0) })!.model
        var shifted = viewer
        shifted.yawBias = 6
        let few = [NPoint(x: 0.5, y: 0.5), NPoint(x: 0.3, y: 0.3)].map { shifted.sample($0) }
        let anchored = GazeModelFitter.fit(few, prior: prior, priorStrength: 1000)!.model
        XCTAssertLessThan(GazeImplicitRefiner.maxChangeDeg(from: prior, to: anchored), 0.2)
        let free = GazeModelFitter.fit(few, prior: prior, priorStrength: 0)!.model
        XCTAssertGreaterThan(GazeImplicitRefiner.maxChangeDeg(from: prior, to: free), 1)
    }

    func testLinearSolveAndErf() {
        let x = try! XCTUnwrap(GazeLinearAlgebra.solve([[2, 1, 0], [1, 3, 1], [0, 1, 4]], [3, 5, 5]))
        XCTAssertEqual(x[0], 1, accuracy: 1e-12)
        XCTAssertEqual(x[1], 1, accuracy: 1e-12)
        XCTAssertEqual(x[2], 1, accuracy: 1e-12)
        XCTAssertNil(GazeLinearAlgebra.solve([[1, 2], [2, 4]], [1, 2]))
        XCTAssertEqual(GazeStatistics.erf(0), 0, accuracy: 1e-7)
        XCTAssertEqual(GazeStatistics.erf(1), 0.8427008, accuracy: 1e-6)
        XCTAssertEqual(GazeStatistics.erf(-1), -0.8427008, accuracy: 1e-6)
        XCTAssertEqual(GazeStatistics.normalCDF(1.959964), 0.975, accuracy: 1e-5)
        XCTAssertEqual(GazeStatistics.quantile([1, 2, 3, 4, 5], 0.5), 3, accuracy: 1e-12)
        XCTAssertEqual(GazeStatistics.median([5, 1, 3, 2]), 2.5, accuracy: 1e-12)
    }

    func testCorrectionIsBoundedForAberrantModel() {
        let crazy = GazeAngularModel(yaw: [10, 0, 0], pitch: [-10, 0, 0])
        let c = crazy.correct(rawYaw: 0, rawPitch: 0, headYaw: 0, headPitch: 0)
        XCTAssertEqual(c.yaw, 25 * deg, accuracy: 1e-12)
        XCTAssertEqual(c.pitch, -25 * deg, accuracy: 1e-12)
        XCTAssertFalse(GazeAngularModel(yaw: [0, 0], pitch: [0, 0]).isFinite)   // 2 caractéristiques : invalide
    }

    // MARK: Fixation (collecte d'une cible)

    private func runCollector(_ c: inout GazeFixationCollector, maxTime: Double = 6,
                              frame: (Double) -> GazeObservation?) -> Double {
        var t = 0.0
        var i = 0
        while !c.isFinished && t < maxTime {
            t = Double(i) / 60
            i += 1
            c.offer(frame(t), at: t)
        }
        return t
    }

    private func observation(yawDeg: Double, pitchDeg: Double, t: Double, blink: Double = 0) -> GazeObservation {
        GazeObservation(timestamp: t, eye: GazeVec3(0, 0, -0.4), headRotation: .identity,
                        rawDirectionHead: GazeAngles.direction(yaw: yawDeg * deg, pitch: pitchDeg * deg),
                        blink: blink)!
    }

    func testCollectorWaitsForStableGazeAndRejectsSaccade() {
        var rng = LCG(state: 5)
        var c = GazeFixationCollector()
        let end = runCollector(&c) { t in
            if t < 0.25 {   // encore sur la cible précédente
                return self.observation(yawDeg: -15 + rng.gauss() * 0.3, pitchDeg: 8 + rng.gauss() * 0.3, t: t)
            }
            return self.observation(yawDeg: 5 + rng.gauss() * 0.3, pitchDeg: -2 + rng.gauss() * 0.3, t: t)
        }
        XCTAssertEqual(c.phase, .done)
        XCTAssertLessThan(end, 1.6)
        XCTAssertGreaterThanOrEqual(c.accepted.count, 40)
        for o in c.accepted {
            XCTAssertGreaterThan(GazeAngles.of(o.rawDirectionDevice).yaw / deg, 2)   // aucune image de la saccade
        }
        XCTAssertEqual(c.progress, 1)
    }

    func testCollectorIgnoresBlinks() {
        var rng = LCG(state: 6)
        var c = GazeFixationCollector()
        _ = runCollector(&c) { t in
            if t.truncatingRemainder(dividingBy: 0.5) < 0.1 {
                return self.observation(yawDeg: 5, pitchDeg: -8, t: t, blink: 0.8)   // paupières baissées
            }
            return self.observation(yawDeg: 5 + rng.gauss() * 0.3, pitchDeg: -2 + rng.gauss() * 0.3, t: t, blink: 0.05)
        }
        XCTAssertEqual(c.phase, .done)
        for o in c.accepted { XCTAssertLessThan(o.blink, 0.45) }
    }

    func testCollectorRestartsAfterLookingAway() {
        var rng = LCG(state: 7)
        var c = GazeFixationCollector()
        _ = runCollector(&c) { t in
            if t >= 0.8 && t < 1.1 { return self.observation(yawDeg: 20, pitchDeg: 0, t: t) }
            return self.observation(yawDeg: 5 + rng.gauss() * 0.3, pitchDeg: -2 + rng.gauss() * 0.3, t: t)
        }
        XCTAssertEqual(c.phase, .done)
        XCTAssertGreaterThanOrEqual(c.restarts, 1)
        for o in c.accepted { XCTAssertLessThan(GazeAngles.of(o.rawDirectionDevice).yaw / deg, 10) }
    }

    func testCollectorTimesOutOnNoisyOrMissingGaze() {
        var rng = LCG(state: 8)
        var noisy = GazeFixationCollector()
        let end = runCollector(&noisy) { t in
            self.observation(yawDeg: rng.gauss() * 3, pitchDeg: rng.gauss() * 3, t: t)
        }
        XCTAssertEqual(noisy.phase, .timedOut)
        XCTAssertEqual(end, 4.5, accuracy: 0.05)
        var missing = GazeFixationCollector()
        _ = runCollector(&missing) { _ in nil }
        XCTAssertEqual(missing.phase, .timedOut)
    }

    // MARK: Procédure de calibration complète

    /// Simule un utilisateur qui suit les cibles (0,2 s de latence de saccade, bruit 0,3°).
    private func drive(_ p: inout GazeCalibrationProcedure, viewer: Viewer, until stop: (GazeCalibrationProcedure) -> Bool,
                       noiseDeg: Double = 0.3, startTime: Double = 0, maxTime: Double = 90,
                       face: Bool = true) -> Double {
        var rng = LCG(state: 21)
        var t = startTime
        var previous = viewer.target(NPoint(x: 0.5, y: 0.5))
        var current: NPoint?
        var changedAt = t
        while !stop(p) && t < startTime + maxTime {
            guard let target = p.currentTarget else { break }
            if target != current {
                current = target
                changedAt = t
            }
            let tg = viewer.target(target)
            let looking = t - changedAt < 0.2 ? previous : tg
            let obs = face ? viewer.observation(at: looking, t: t, noiseDeg: noiseDeg, rng: &rng) : nil
            if p.offer(obs, targetDevice: tg, at: t) { previous = tg }
            t += 1.0 / 60
        }
        return t
    }

    func testProcedureCalibratesValidatesAndMeasuresAccuracy() {
        let viewer = Viewer.standard()
        var p = GazeCalibrationProcedure()
        XCTAssertEqual(p.stage, .calibrating)
        XCTAssertEqual(p.currentTarget, GazeCalibrationProcedure.nineTargets[0])
        let end = drive(&p, viewer: viewer) { $0.stage == .review || $0.stage == .failed }
        XCTAssertEqual(p.stage, .review)
        XCTAssertEqual(p.acquiredCalibrationCount, 9)
        XCTAssertLessThan(end, 30)                                   // ~1,3 s par cible
        let v = try! XCTUnwrap(p.validationResult)
        XCTAssertEqual(v.errorsDeg.count, 5)
        XCTAssertLessThan(v.meanDeg, 1.0)
        XCTAssertGreaterThan(v.meanDistance, 0.3)
        XCTAssertEqual(v.meanErrorCentimeters, v.meanDistance * tan(v.meanDeg * deg) * 100, accuracy: 1e-9)
        let record = try! XCTUnwrap(p.record(orientation: .landscapeRight, createdAt: 10))
        XCTAssertEqual(record.sampleCount, 14)
        XCTAssertEqual(record.validationErrorDeg ?? -1, v.meanDeg, accuracy: 1e-12)
        XCTAssertTrue(record.isValid)
        XCTAssertEqual(p.calibrationErrorsDeg.compactMap { $0 }.count, 9)
    }

    func testProcedureRedoesOnePointThenReturnsToReview() {
        let viewer = Viewer.standard()
        var p = GazeCalibrationProcedure()
        var t = drive(&p, viewer: viewer) { $0.stage == .review }
        XCTAssertEqual(p.stage, .review)
        p.redo(calibrationPoint: 2)
        XCTAssertEqual(p.stage, .calibrating)
        XCTAssertTrue(p.isRedoing)
        XCTAssertEqual(p.currentTarget, GazeCalibrationProcedure.nineTargets[2])
        t = drive(&p, viewer: viewer, until: { $0.stage == .review }, startTime: t + 1)
        XCTAssertEqual(p.stage, .review)
        XCTAssertFalse(p.isRedoing)
        XCTAssertNotNil(p.validationResult)                       // recalculée sans nouvelle collecte
        p.restartValidation()
        XCTAssertEqual(p.stage, .validating)
        XCTAssertNil(p.validationResult)
    }

    func testProcedureFailsWithoutFaceThenResumesMissingPoints() {
        let viewer = Viewer.standard()
        var p = GazeCalibrationProcedure()
        _ = drive(&p, viewer: viewer, until: { $0.stage == .failed || $0.stage == .review }, face: false)
        XCTAssertEqual(p.stage, .failed)
        XCTAssertNotNil(p.failureReason)
        XCTAssertNil(p.record(orientation: .portrait, createdAt: 0))
        p.resumeMissing()
        XCTAssertEqual(p.stage, .calibrating)
        XCTAssertEqual(p.index, 0)
    }

    // MARK: Stabilisation (fixation, saccade, poursuite)

    func testStabilizerRemovesJitterDuringFixation() {
        var rng = LCG(state: 42)
        var st = GazeStabilizer()
        var outs: [NPoint] = []
        var fixations = 0
        for i in 0..<120 {
            let t = Double(i) / 60
            let o = st.update(NPoint(x: 10 + 0.5 * rng.gauss(), y: 5 + 0.5 * rng.gauss()), unitsPerDegree: 1, at: t)
            if t >= 0.4 {
                outs.append(o.point)
                if o.motion == .fixation { fixations += 1 }
            }
        }
        let mx = outs.reduce(0) { $0 + $1.x } / Double(outs.count)
        let my = outs.reduce(0) { $0 + $1.y } / Double(outs.count)
        let spread = (outs.reduce(0.0) { $0 + ($1.x - mx) * ($1.x - mx) + ($1.y - my) * ($1.y - my) }
                      / Double(outs.count)).squareRoot()
        XCTAssertLessThan(spread, 0.25)                 // bruit brut ≈ 0,7° → < 0,25°
        XCTAssertEqual(mx, 10, accuracy: 0.2)
        XCTAssertGreaterThan(Double(fixations) / Double(outs.count), 0.8)
    }

    func testStabilizerJumpsOnConfirmedSaccadeAndIgnoresSingleOutlier() {
        var rng = LCG(state: 9)
        var st = GazeStabilizer()
        var t = 0.0
        for i in 0..<60 {
            t = Double(i) / 60
            _ = st.update(NPoint(x: 10 + 0.3 * rng.gauss(), y: 5 + 0.3 * rng.gauss()), unitsPerDegree: 1, at: t)
        }
        // Image isolée aberrante : ignorée.
        t += 1.0 / 60
        let outlier = st.update(NPoint(x: 18, y: 5), unitsPerDegree: 1, at: t)
        XCTAssertEqual(outlier.point.x, 10, accuracy: 0.5)
        t += 1.0 / 60
        _ = st.update(NPoint(x: 10, y: 5), unitsPerDegree: 1, at: t)
        // Saccade vraie (2 images au nouvel endroit) : saut immédiat, sans retard de filtre.
        t += 1.0 / 60
        _ = st.update(NPoint(x: 20 + 0.3 * rng.gauss(), y: 5), unitsPerDegree: 1, at: t)
        t += 1.0 / 60
        let jumped = st.update(NPoint(x: 20 + 0.3 * rng.gauss(), y: 5), unitsPerDegree: 1, at: t)
        XCTAssertEqual(jumped.point.x, 20, accuracy: 0.6)
        XCTAssertEqual(jumped.motion, .saccade)
    }

    func testStabilizerFollowsSmoothPursuitWithSmallLag() {
        var rng = LCG(state: 3)
        var st = GazeStabilizer()
        var errors: [Double] = []
        for i in 0..<150 {
            let t = Double(i) / 60
            let truth = 8 * t
            let o = st.update(NPoint(x: truth + 0.2 * rng.gauss(), y: 0.2 * rng.gauss()), unitsPerDegree: 1, at: t)
            if t > 0.5 { errors.append(abs(o.point.x - truth)) }
        }
        XCTAssertLessThan(errors.reduce(0, +) / Double(errors.count), 1.2)
        XCTAssertLessThan(errors.max() ?? 99, 1.6)
    }

    func testStabilizerThresholdsScaleWithUnits() {
        var a = GazeStabilizer(), b = GazeStabilizer()
        var rng = LCG(state: 4)
        for i in 0..<90 {
            let t = Double(i) / 60
            let p = NPoint(x: 3 + 0.4 * rng.gauss(), y: -2 + 0.4 * rng.gauss())
            let oa = a.update(p, unitsPerDegree: 1, at: t)
            let ob = b.update(NPoint(x: p.x * 50, y: p.y * 50), unitsPerDegree: 50, at: t)
            XCTAssertEqual(ob.point.x, oa.point.x * 50, accuracy: 1e-6)
            XCTAssertEqual(ob.motion, oa.motion)
        }
    }

    func testOneEuroSmoothsAtRestAndBetaReducesLag() {
        var rng = LCG(state: 12)
        var slow = OneEuroFilter(minCutoff: 1.0, beta: 0)
        var fast = OneEuroFilter(minCutoff: 1.0, beta: 0.5)
        var rawSq = 0.0, outSq = 0.0
        for i in 0..<120 {
            let t = Double(i) / 60
            let v = rng.gauss()
            let o = slow.filter(v, timestamp: t)
            if i > 30 { rawSq += v * v; outSq += o * o }
        }
        XCTAssertLessThan(outSq, rawSq * 0.3)
        slow.reset()
        var lagSlow = 0.0, lagFast = 0.0
        for i in 0..<60 {
            let t = Double(i) / 60
            let v = 20 * t
            lagSlow = v - slow.filter(v, timestamp: t)
            lagFast = v - fast.filter(v, timestamp: t)
        }
        XCTAssertLessThan(lagFast, lagSlow * 0.5)
    }

    // MARK: Magnétisme

    private let cup = GazeCandidate(id: 1, box: NRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2))
    private let book = GazeCandidate(id: 2, box: NRect(x: 0.6, y: 0.2, width: 0.3, height: 0.4))
    private let sigma = NSize(width: 0.04, height: 0.04)

    func testMagnetPicksMostProbableObjectWithinUncertainty() {
        // Regard juste à côté de la tasse (moins d'un σ) : la tasse est choisie quand même.
        let post = GazeMagnet.posteriors(point: NPoint(x: 0.43, y: 0.3), sigma: sigma, candidates: [cup, book],
                                         boostID: nil, stickiness: 2, backgroundDensity: 1, backgroundPrior: 1)
        XCTAssertGreaterThan(post.objects[1] ?? 0, 0.75)
        XCTAssertLessThan(post.objects[2] ?? 1, 0.01)
        var m = GazeMagnet(switchDelay: 0)
        XCTAssertEqual(m.update(point: NPoint(x: 0.43, y: 0.3), sigma: sigma, candidates: [cup, book], at: 0), 1)
        // Loin de tout : le fond l'emporte, la cible se perd après le délai.
        XCTAssertEqual(m.update(point: NPoint(x: 0.5, y: 0.85), sigma: sigma, candidates: [cup, book], at: 0.1), 1)
        XCTAssertNil(m.update(point: NPoint(x: 0.5, y: 0.85), sigma: sigma, candidates: [cup, book], at: 0.5))
        var fresh = GazeMagnet(switchDelay: 0)
        XCTAssertNil(fresh.update(point: NPoint(x: 0.5, y: 0.85), sigma: sigma, candidates: [cup, book], at: 0))
    }

    func testMagnetPrefersSmallObjectInsideLargeOneOnlyWhenClose() {
        let pen = GazeCandidate(id: 3, box: NRect(x: 0.7, y: 0.3, width: 0.05, height: 0.05))
        let near = GazeMagnet.posteriors(point: NPoint(x: 0.72, y: 0.32), sigma: sigma, candidates: [book, pen],
                                         boostID: nil, stickiness: 2, backgroundDensity: 1, backgroundPrior: 1)
        XCTAssertGreaterThan(near.objects[3] ?? 0, 0.8)
        let far = GazeMagnet.posteriors(point: NPoint(x: 0.65, y: 0.5), sigma: sigma, candidates: [book, pen],
                                        boostID: nil, stickiness: 2, backgroundDensity: 1, backgroundPrior: 1)
        XCTAssertGreaterThan(far.objects[2] ?? 0, 0.8)
    }

    func testMagnetHysteresisAndDelays() {
        let a = GazeCandidate(id: 1, box: NRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2))
        let b = GazeCandidate(id: 2, box: NRect(x: 0.4, y: 0.2, width: 0.2, height: 0.2))
        var m = GazeMagnet(switchDelay: 0.15)
        XCTAssertNil(m.update(point: NPoint(x: 0.3, y: 0.3), sigma: sigma, candidates: [a, b], at: 0))
        XCTAssertEqual(m.update(point: NPoint(x: 0.3, y: 0.3), sigma: sigma, candidates: [a, b], at: 0.16), 1)
        // Juste de l'autre côté de la frontière : le bonus de la cible courante la garde.
        XCTAssertEqual(m.update(point: NPoint(x: 0.41, y: 0.3), sigma: sigma, candidates: [a, b], at: 0.3), 1)
        XCTAssertEqual(m.update(point: NPoint(x: 0.41, y: 0.3), sigma: sigma, candidates: [a, b], at: 0.6), 1)
        // Franchement sur B : bascule après le délai seulement.
        XCTAssertEqual(m.update(point: NPoint(x: 0.5, y: 0.3), sigma: sigma, candidates: [a, b], at: 0.7), 1)
        XCTAssertEqual(m.update(point: NPoint(x: 0.5, y: 0.3), sigma: sigma, candidates: [a, b], at: 0.9), 2)
        // Pas de regard : on garde ; objet disparu : on perd.
        XCTAssertEqual(m.update(point: nil, sigma: sigma, candidates: [a, b], at: 1.5), 2)
        XCTAssertNil(m.update(point: nil, sigma: sigma, candidates: [a], at: 1.6))
    }

    func testLikelihoodIsBoundedForTinyBoxes() {
        let tiny = NRect(x: 0.5, y: 0.5, width: 0, height: 0)
        let l = GazeMagnet.likelihood(point: NPoint(x: 0.5, y: 0.5), sigma: sigma, box: tiny)
        XCTAssertEqual(l, 1 / (2 * Double.pi * 0.04 * 0.04), accuracy: 1)
        XCTAssertTrue(l.isFinite)
    }

    // MARK: Placement

    func testPlacementDistanceCenteringHeadAndLight() {
        let g = GazeDeviceGeometry.iPadPro11M4
        let o = GazeScreenOrientation.landscapeRight
        let center = g.screenCenterDevice(o), size = g.screenSize(o)
        func place(_ eye: GazeVec3, _ head: GazeMat3 = .identity, light: Double? = 800) -> GazePlacement {
            let obs = GazeObservation(timestamp: 0, eye: eye, headRotation: head, rawDirectionHead: GazeVec3(0, 0, 1))
            return GazePlacement.evaluate(observation: obs, screenCenter: center, screenSize: size, light: light,
                                          ranges: .pad)
        }
        let good = place(GazeVec3(center.x, center.y, -0.38))
        XCTAssertTrue(good.isAcceptable)
        XCTAssertTrue(good.distanceIsIdeal)
        XCTAssertEqual(good.distance ?? 0, 0.38, accuracy: 1e-12)
        XCTAssertEqual(place(GazeVec3(center.x, center.y, -0.20)).issues.first, .tooClose)
        XCTAssertEqual(place(GazeVec3(center.x, center.y, -0.70)).issues.first, .tooFar)
        let ok = place(GazeVec3(center.x, center.y, -0.52))
        XCTAssertTrue(ok.isAcceptable)
        XCTAssertFalse(ok.distanceIsIdeal)
        XCTAssertTrue(place(GazeVec3(center.x + 0.12, center.y, -0.38)).issues.contains(.offCenter))
        XCTAssertTrue(place(GazeVec3(center.x, center.y, -0.38), .rotationY(25 * deg)).issues.contains(.headTurned))
        XCTAssertTrue(place(GazeVec3(center.x, center.y, -0.38), .rotationZ(20 * deg)).issues.contains(.headTilted))
        XCTAssertTrue(place(GazeVec3(center.x, center.y, -0.38), light: 40).issues.contains(.lowLight))
        let none = GazePlacement.evaluate(observation: nil, screenCenter: center, screenSize: size, light: nil,
                                          ranges: .pad)
        XCTAssertEqual(none.issues, [.noFace])
        XCTAssertNotNil(none.primaryHint)
    }

    func testPlacementMonitorDebouncesBadge() {
        var m = GazePlacementMonitor(raiseDelay: 1.0, clearDelay: 0.6)
        let bad = GazePlacement(distance: 0.2, offset: nil, headAngleDeg: nil, headRollDeg: nil, light: nil,
                                distanceIsIdeal: false, issues: [.tooClose])
        let good = GazePlacement(distance: 0.38, offset: nil, headAngleDeg: nil, headRollDeg: nil, light: nil,
                                 distanceIsIdeal: true, issues: [])
        XCTAssertNil(m.update(bad, at: 0))
        XCTAssertNil(m.update(bad, at: 0.5))
        XCTAssertNil(m.update(good, at: 0.6))         // trop court : rien
        XCTAssertNil(m.update(bad, at: 0.7))
        XCTAssertEqual(m.update(bad, at: 1.75), .tooClose)
        XCTAssertEqual(m.update(good, at: 2.0), .tooClose)
        XCTAssertNil(m.update(good, at: 2.7))
    }

    // MARK: Stockage des coefficients

    func testCalibrationStoreRoundTripAndContainsNoFaceData() throws {
        let viewer = Viewer.standard()
        let model = GazeModelFitter.fit(GazeCalibrationProcedure.nineTargets.map { viewer.sample($0) })!.model
        let rec = GazeCalibrationRecord(orientation: .landscapeLeft, model: model, sampleCount: 14, cvErrorDeg: 0.8,
                                        validationErrorDeg: 1.1, validationP95Deg: 1.9, meanDistance: 0.38,
                                        createdAt: 100)
        var store = GazeCalibrationStore()
        store.set(rec)
        XCTAssertEqual(store.record(for: .landscapeLeft), rec)
        XCTAssertNil(store.record(for: .portrait))
        let data = try XCTUnwrap(store.encoded())
        let decoded = GazeCalibrationStore(data: data)
        XCTAssertEqual(decoded, store)
        XCTAssertEqual(decoded.record(for: .landscapeLeft)?.accuracyDeg ?? 0, 1.1, accuracy: 1e-12)
        XCTAssertEqual(rec.qualityLabel, "Très bonne")

        // Seulement des coefficients, des erreurs et des compteurs : aucune position du visage ni de regard.
        let json = String(decoding: data, as: UTF8.self)
        for forbidden in ["eye", "head\"", "rawDirection", "timestamp", "blink", "trueYaw"] {
            XCTAssertFalse(json.contains(forbidden), forbidden)
        }

        store.remove(.landscapeLeft)
        XCTAssertTrue(store.isEmpty)
        store.set(rec)
        store.removeAll()
        XCTAssertTrue(store.isEmpty)
    }

    func testCalibrationStoreDropsObsoleteOrInvalidEntries() throws {
        var old = GazeCalibrationRecord(orientation: .portrait, model: .identity, sampleCount: 9, cvErrorDeg: nil,
                                        validationErrorDeg: nil, validationP95Deg: nil, meanDistance: 0.35,
                                        createdAt: 0)
        old.version = 1
        // 2 coefficients : nombre de caractéristiques invalide (NaN ne s'encode pas en JSON).
        let broken = GazeCalibrationRecord(orientation: .landscapeRight, model: GazeAngularModel(yaw: [0, 0], pitch: [0, 0]),
                                           sampleCount: 9, cvErrorDeg: nil, validationErrorDeg: nil,
                                           validationP95Deg: nil, meanDistance: 0.35, createdAt: 0)
        let misplaced = GazeCalibrationRecord(orientation: .landscapeLeft, model: .identity, sampleCount: 9,
                                              cvErrorDeg: nil, validationErrorDeg: nil, validationP95Deg: nil,
                                              meanDistance: 0.35, createdAt: 0)
        let data = try JSONEncoder().encode(["screen.portrait": old, "screen.landscapeRight": broken,
                                             "screen.portraitUpsideDown": misplaced])
        XCTAssertTrue(GazeCalibrationStore(data: data).isEmpty)
        XCTAssertTrue(GazeCalibrationStore(data: Data("pas du json".utf8)).isEmpty)
        XCTAssertTrue(GazeCalibrationStore(data: nil).isEmpty)
        XCTAssertEqual(GazeCalibrationRecord.quality(forDegrees: 3), "Moyenne")
        XCTAssertEqual(GazeCalibrationRecord.quality(forDegrees: 5), "Faible")
    }

    // MARK: Affinage implicite

    func testImplicitRefinementCorrectsDriftWithoutCalibrationPoints() {
        let viewer = Viewer.standard()
        let model = GazeModelFitter.fit(GazeCalibrationProcedure.nineTargets.map { viewer.sample($0) })!.model
        var drifted = viewer
        drifted.yawBias = 3.5                     // +1,5° de biais (ex. lunettes remises)
        var refiner = GazeImplicitRefiner()
        for i in 0..<12 {
            let u = NPoint(x: 0.2 + 0.6 * Double((i * 37) % 11) / 10, y: 0.2 + 0.6 * Double((i * 53) % 7) / 6)
            XCTAssertTrue(refiner.add(drifted.sample(u, weight: 0.5), current: model))
        }
        XCTAssertTrue(refiner.samples.allSatisfy { $0.kind == .implicit })
        let report = try! XCTUnwrap(refiner.refit(base: [], current: model))
        let fresh = validationTargets.map { drifted.sample($0) }
        let before = fresh.map { model.errorDegrees($0) }.reduce(0, +) / Double(fresh.count)
        let after = fresh.map { report.model.errorDegrees($0) }.reduce(0, +) / Double(fresh.count)
        XCTAssertGreaterThan(before, 1.5)
        XCTAssertLessThan(after, before * 0.5)
        XCTAssertLessThanOrEqual(GazeImplicitRefiner.maxChangeDeg(from: model, to: report.model), 3)
    }

    func testImplicitRefinerRejectsImplausibleSamplesAndStaysBounded() {
        let viewer = Viewer.standard()
        let model = GazeModelFitter.fit(GazeCalibrationProcedure.nineTargets.map { viewer.sample($0) })!.model
        var refiner = GazeImplicitRefiner(capacity: 30)
        var wrong = viewer.sample(NPoint(x: 0.5, y: 0.5))
        wrong.trueYaw += 15 * deg               // l'utilisateur ne regardait pas ce qu'il a touché
        XCTAssertFalse(refiner.add(wrong, current: model))
        for i in 0..<40 {
            refiner.add(viewer.sample(NPoint(x: 0.1 + 0.02 * Double(i), y: 0.5)), current: model)
        }
        XCTAssertEqual(refiner.samples.count, 30)
        XCTAssertEqual(refiner.acceptedCount, 40)
        let base = GazeCalibrationProcedure.nineTargets.map { viewer.sample($0) }
        XCTAssertNotNil(refiner.refit(base: base, current: model))   // cohérent : accepté
        refiner.removeAll()
        XCTAssertNil(refiner.refit(base: base, current: model))
    }

    func testObservationWindowFindsStableGazeBeforeTouch() {
        var w = GazeObservationWindow(span: 1.0)
        var rng = LCG(state: 30)
        for i in 0..<60 {
            let t = Double(i) / 60
            w.append(observation(yawDeg: 4 + rng.gauss() * 0.3, pitchDeg: 1 + rng.gauss() * 0.3, t: t))
        }
        let touch = 59.0 / 60 + 0.05
        let stable = try! XCTUnwrap(w.stableObservations(before: touch))
        XCTAssertGreaterThanOrEqual(stable.count, 6)
        XCTAssertTrue(stable.allSatisfy { $0.timestamp <= touch - 0.06 })
        XCTAssertLessThanOrEqual(w.items.count, 61)

        var moving = GazeObservationWindow()
        for i in 0..<60 {
            let t = Double(i) / 60
            moving.append(observation(yawDeg: -20 + 60 * t, pitchDeg: 0, t: t))
        }
        XCTAssertNil(moving.stableObservations(before: touch))
    }
}
