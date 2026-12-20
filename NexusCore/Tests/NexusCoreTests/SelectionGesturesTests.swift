import XCTest
@testable import NexusCore

// Tests de la sélection mains-libres v0.4 : pincement maintenu, pointage, verrouillage, contour qui suit.

private func track(_ id: Int, _ label: String, _ box: NRect, classIndex: Int? = nil,
                   visible: Bool = true) -> ObjectTrack {
    let ci = classIndex ?? (COCO.index(of: label) ?? -1)
    return ObjectTrack(id: id, detection: Detection(classIndex: ci, label: label, score: 0.8, box: box),
                       firstSeen: 0, lastSeen: 0, hits: 3, isConfirmed: true, isVisible: visible)
}

private func assertPoint(_ p: NPoint?, _ x: Double, _ y: Double, accuracy: Double = 1e-6,
                         file: StaticString = #filePath, line: UInt = #line) {
    guard let p = p else { return XCTFail("point absent", file: file, line: line) }
    XCTAssertEqual(p.x, x, accuracy: accuracy, file: file, line: line)
    XCTAssertEqual(p.y, y, accuracy: accuracy, file: file, line: line)
}

// MARK: - Pincement maintenu

final class PinchHoldTests: XCTestCase {
    private let aim = NPoint(x: 0.4, y: 0.5)

    private func released(_ id: Int = 1, at p: NPoint? = nil) -> PinchSample {
        PinchSample(handID: id, readiness: 0.1, aim: p ?? aim, gesture: .none)
    }

    private func pressed(_ id: Int = 1, at p: NPoint? = nil, gesture: HandGesture = .pinch) -> PinchSample {
        PinchSample(handID: id, readiness: 1, aim: p ?? aim, gesture: gesture)
    }

    func testShortPinchIsIgnored() {
        var t = PinchHoldTracker()
        _ = t.update([released()], now: 0)
        var fired = 0
        for k in 1...3 {
            let out = t.update([pressed()], now: Double(k) / 15)
            if out.fired { fired += 1 }
            XCTAssertEqual(out.handID, 1)
            XCTAssertLessThan(out.progress, 1)
        }
        let out = t.update([released()], now: 4.0 / 15)
        XCTAssertFalse(out.fired)
        XCTAssertNil(out.handID)
        XCTAssertEqual(fired, 0, "un pincement de 0,2 s ne sélectionne rien")
    }

    func testHeldPinchFiresOnceAfterHoldThenRearms() {
        var t = PinchHoldTracker()
        _ = t.update([released()], now: 0)
        var fireTimes: [Double] = []
        for k in 1...15 {
            let now = Double(k) / 15
            if t.update([pressed()], now: now).fired { fireTimes.append(now) }
        }
        XCTAssertEqual(fireTimes.count, 1)
        // Maintien commencé à 1/15 s : déclenché à la première image où 0,35 s sont écoulées.
        XCTAssertEqual(fireTimes.first ?? 0, 7.0 / 15, accuracy: 1e-9)
        // Doigts écartés puis à nouveau joints et maintenus : nouvelle sélection possible.
        _ = t.update([released()], now: 1.1)
        var again = 0
        for k in 1...10 {
            if t.update([pressed()], now: 1.1 + Double(k) / 15).fired { again += 1 }
        }
        XCTAssertEqual(again, 1)
    }

    func testHandEnteringAlreadyPinchedNeedsARelease() {
        var t = PinchHoldTracker()
        for k in 0...20 {
            XCTAssertFalse(t.update([pressed()], now: Double(k) / 15).fired, "main jamais vue ouverte : non armée")
        }
        _ = t.update([released()], now: 1.5)
        var fired = false
        for k in 1...10 where t.update([pressed()], now: 1.5 + Double(k) / 15).fired { fired = true }
        XCTAssertTrue(fired)
    }

    func testMovingPinchRestartsAndNeverFiresWhileMoving() {
        var t = PinchHoldTracker()
        _ = t.update([released()], now: 0)
        // Doigts joints mais la main se déplace de 0,03 par image : jamais 0,35 s au même endroit.
        for k in 1...20 {
            let p = NPoint(x: 0.2 + 0.03 * Double(k), y: 0.5)
            XCTAssertFalse(t.update([pressed(at: p)], now: Double(k) / 15).fired)
        }
        // La main s'arrête : sélection 0,35 s plus tard.
        let stop = NPoint(x: 0.2 + 0.03 * 20, y: 0.5)
        var fireTime: Double?
        for k in 21...35 {
            let now = Double(k) / 15
            if t.update([pressed(at: stop)], now: now).fired, fireTime == nil { fireTime = now }
        }
        XCTAssertNotNil(fireTime)
        // Le dernier maintien a commencé dans la tolérance de déplacement juste avant l'arrêt.
        XCTAssertGreaterThan((fireTime ?? 0) - 20.0 / 15, 0.25)
        XCTAssertLessThan((fireTime ?? 0) - 20.0 / 15, 0.5)
    }

    func testHandLeavingCancelsHoldAndDoesNothingAfterFire() {
        var t = PinchHoldTracker()
        _ = t.update([released()], now: 0)
        _ = t.update([pressed()], now: 0.1)
        _ = t.update([pressed()], now: 0.2)
        let gone = t.update([], now: 0.3)
        XCTAssertFalse(gone.fired)
        XCTAssertNil(gone.handID)
        XCTAssertEqual(t.phase, .idle)
        // Après un déclenchement, la main qui part ne produit rien.
        _ = t.update([released()], now: 1)
        var fired = false
        for k in 1...8 where t.update([pressed()], now: 1 + Double(k) / 15).fired { fired = true }
        XCTAssertTrue(fired)
        let out = t.update([], now: 2)
        XCTAssertEqual(out, PinchHoldTracker.Output())
        XCTAssertEqual(t.phase, .idle)
    }

    func testFistAndOpenPalmNeverPinch() {
        var t = PinchHoldTracker()
        _ = t.update([released()], now: 0)
        for k in 1...15 {
            XCTAssertFalse(t.update([pressed(gesture: .fist)], now: Double(k) / 15).fired)
        }
        for k in 16...30 {
            XCTAssertFalse(t.update([pressed(gesture: .openPalm)], now: Double(k) / 15).fired)
        }
    }

    func testFrameGapRestartsHold() {
        var t = PinchHoldTracker()
        _ = t.update([released()], now: 0)
        _ = t.update([pressed()], now: 0.1)
        _ = t.update([pressed()], now: 0.2)
        // 0,4 s sans image : le maintien repart de zéro (sinon il aurait abouti ici).
        XCTAssertFalse(t.update([pressed()], now: 0.6).fired)
        XCTAssertFalse(t.update([pressed()], now: 0.8).fired)
        XCTAssertTrue(t.update([pressed()], now: 0.96).fired)
    }

    func testReadinessHysteresisKeepsHold() {
        var t = PinchHoldTracker()
        _ = t.update([released()], now: 0)
        _ = t.update([PinchSample(handID: 1, readiness: 0.9, aim: aim, gesture: .none)], now: 0.1)
        // Légère ouverture (0,7 ≥ seuil de maintien 0,65) : le maintien continue.
        let mid = t.update([PinchSample(handID: 1, readiness: 0.7, aim: aim, gesture: .none)], now: 0.3)
        XCTAssertEqual(mid.handID, 1)
        XCTAssertTrue(t.update([PinchSample(handID: 1, readiness: 0.7, aim: aim, gesture: .none)], now: 0.46).fired)
    }

    func testTwoHandsOnlyOneHolds() {
        var t = PinchHoldTracker()
        _ = t.update([released(1), released(2)], now: 0)
        let out = t.update([PinchSample(handID: 1, readiness: 0.9, aim: aim, gesture: .none),
                            pressed(2, at: NPoint(x: 0.7, y: 0.5))], now: 0.1)
        XCTAssertEqual(out.handID, 2, "la main la plus « jointe » pilote")
    }
}

// MARK: - Pointage

final class PointingTests: XCTestCase {
    private let pose = PoseFactory.point()   // index vertical : base (0,43 ; 0,60) → bout (0,43 ; 0,42)

    private var ray: PointingRay {
        guard let r = PointingTargeter.ray(pose) else {
            XCTFail("rayon attendu")
            return PointingRay(base: .zero, tip: .zero, direction: NPoint(x: 0, y: -1), aspect: 1)
        }
        return r
    }

    private var hands: [HandRegion] { [HandRegion(pose: pose)] }

    func testRayFollowsTheIndex() {
        let r = ray
        assertPoint(r.tip, 0.43, 0.42)
        assertPoint(r.base, 0.43, 0.60)
        XCTAssertEqual(r.direction.x, 0, accuracy: 1e-9)
        XCTAssertEqual(r.direction.y, -1, accuracy: 1e-9)
        assertPoint(r.exitPoint, 0.43, 0)
        // Index incliné à 45° (repère isotrope) : la direction le suit.
        var tilted = pose
        tilted.joints[.indexPIP] = NPoint(x: 0.47, y: 0.56)
        tilted.joints[.indexDIP] = NPoint(x: 0.51, y: 0.52)
        tilted.joints[.indexTip] = NPoint(x: 0.55, y: 0.48)
        let d = PointingTargeter.ray(tilted)?.direction
        XCTAssertEqual(d?.x ?? 0, 0.5.squareRoot(), accuracy: 1e-9)
        XCTAssertEqual(d?.y ?? 0, -(0.5.squareRoot()), accuracy: 1e-9)
    }

    func testRayNeedsAnExtendedIndex() {
        XCTAssertNil(PointingTargeter.ray(PoseFactory.fist()), "index replié : pas de rayon")
        var noTip = pose
        noTip.joints[.indexTip] = nil
        XCTAssertNil(PointingTargeter.ray(noTip))
        XCTAssertTrue(PointingTargeter.isPointing(TrackedHand(id: 1, pose: pose, gesture: .point, pointer: nil)))
        XCTAssertFalse(PointingTargeter.isPointing(TrackedHand(id: 1, pose: PoseFactory.openPalm(), gesture: .openPalm,
                                                               pointer: nil)))
        // Classifieur hésitant (.none) mais index tendu, autres doigts repliés : pointage accepté.
        XCTAssertTrue(PointingTargeter.isPointing(TrackedHand(id: 1, pose: pose, gesture: .none, pointer: nil)))
        XCTAssertFalse(PointingTargeter.isPointing(TrackedHand(id: 1, pose: PoseFactory.victory(), gesture: .none,
                                                               pointer: nil)))
    }

    func testFirstObjectAlongTheRayWins() {
        let cup = track(1, "cup", NRect(x: 0.38, y: 0.20, width: 0.10, height: 0.10))
        let bottle = track(2, "bottle", NRect(x: 0.38, y: 0.02, width: 0.10, height: 0.08))
        let t = PointingTargeter.target(ray: ray, tracks: [bottle, cup], hands: hands)
        XCTAssertEqual(t?.trackID, 1)
        XCTAssertEqual(t?.kind, .ray)
        assertPoint(t?.point, 0.43, 0.25)   // milieu de la traversée
        // Même résultat avec une image portrait (repère isotrope).
        let portrait = PointingTargeter.ray(pose, aspect: 720.0 / 1280.0)
        XCTAssertNotNil(portrait)
        if let p = portrait {
            XCTAssertEqual(PointingTargeter.target(ray: p, tracks: [bottle, cup], hands: hands)?.trackID, 1)
        }
    }

    func testObjectOnTheTableIsPreferredToTheTable() {
        let table = track(1, "dining table", NRect(x: 0, y: 0, width: 1, height: 0.35))
        let cup = track(2, "cup", NRect(x: 0.40, y: 0.20, width: 0.06, height: 0.06))
        XCTAssertEqual(PointingTargeter.target(ray: ray, tracks: [table, cup], hands: hands)?.trackID, 2)
        XCTAssertEqual(PointingTargeter.target(ray: ray, tracks: [table], hands: hands)?.trackID, 1)
    }

    func testFingertipOnTheObjectAimsAtTheFingertip() {
        let box = track(1, "cell phone", NRect(x: 0.40, y: 0.38, width: 0.08, height: 0.08))
        let far = track(2, "cup", NRect(x: 0.38, y: 0.05, width: 0.10, height: 0.10))
        let t = PointingTargeter.target(ray: ray, tracks: [far, box], hands: hands)
        XCTAssertEqual(t?.trackID, 1)
        XCTAssertEqual(t?.kind, .fingertip)
        assertPoint(t?.point, 0.43, 0.42)
    }

    func testLargeBackgroundAroundTheHandDoesNotCaptureTheFinger() {
        let room = track(1, "couch", NRect(x: 0, y: 0, width: 1, height: 1))
        let cup = track(2, "cup", NRect(x: 0.38, y: 0.10, width: 0.10, height: 0.10))
        XCTAssertEqual(PointingTargeter.target(ray: ray, tracks: [room, cup], hands: hands)?.trackID, 2)
        // Rien d'autre : le fond qui contient le doigt reste désignable.
        XCTAssertEqual(PointingTargeter.target(ray: ray, tracks: [room], hands: hands)?.trackID, 1)
    }

    func testConeToleranceAroundTheRay() {
        let near = track(1, "cup", NRect(x: 0.455, y: 0.10, width: 0.045, height: 0.10))
        let t = PointingTargeter.target(ray: ray, tracks: [near], hands: hands)
        XCTAssertEqual(t?.trackID, 1)
        XCTAssertEqual(t?.kind, .cone)
        let off = track(2, "bottle", NRect(x: 0.55, y: 0.10, width: 0.05, height: 0.10))
        XCTAssertNil(PointingTargeter.target(ray: ray, tracks: [off], hands: hands))
        // Derrière le doigt : jamais.
        let behind = track(3, "remote", NRect(x: 0.40, y: 0.88, width: 0.06, height: 0.06))
        XCTAssertNil(PointingTargeter.target(ray: ray, tracks: [behind], hands: hands))
    }

    func testHandsAndPeopleAreNeverTargets() {
        let region = HandRegion(pose: pose).box
        let handBlob = track(1, "object", region, classIndex: -1)
        XCTAssertNil(PointingTargeter.target(ray: ray, tracks: [handBlob], hands: hands))
        let person = track(2, "person", NRect(x: 0.30, y: 0.0, width: 0.3, height: 0.35))
        XCTAssertNil(PointingTargeter.target(ray: ray, tracks: [person], hands: hands))
    }

    func testRayBoxIntersection() {
        let r = ray
        let hit = r.intersection(with: NRect(x: 0.40, y: 0.10, width: 0.06, height: 0.10))
        XCTAssertEqual(hit?.enter ?? -1, 0.22, accuracy: 1e-9)
        XCTAssertEqual(hit?.exit ?? -1, 0.32, accuracy: 1e-9)
        XCTAssertNil(r.intersection(with: NRect(x: 0.50, y: 0.10, width: 0.06, height: 0.10)))
        XCTAssertEqual(r.angle(to: NRect(x: 0.40, y: 0.10, width: 0.06, height: 0.10)), 0)
    }
}

// MARK: - Maintien du doigt pointé

final class PointingDwellTests: XCTestCase {
    func testDwellFiresOnceAfterDurationWithShortTolerance() {
        var d = PointingDwell(duration: 0.8, tolerance: 0.2)
        XCTAssertEqual(d.update(target: 5, now: 0).progress, 0, accuracy: 1e-9)
        XCTAssertEqual(d.update(target: 5, now: 0.4).progress, 0.5, accuracy: 1e-9)
        // Cible perdue 0,1 s : la jauge continue.
        let blink = d.update(target: nil, now: 0.5)
        XCTAssertFalse(blink.fire)
        XCTAssertEqual(blink.progress, 0.625, accuracy: 1e-9)
        let done = d.update(target: 5, now: 0.81)
        XCTAssertTrue(done.fire)
        XCTAssertFalse(d.update(target: 5, now: 0.9).fire, "un seul déclenchement par objet")
        XCTAssertFalse(d.update(target: 5, now: 2.0).fire)
    }

    func testDwellRestartsOnNewTargetOrLongLoss() {
        var d = PointingDwell(duration: 0.8, tolerance: 0.2)
        _ = d.update(target: 5, now: 0)
        _ = d.update(target: 5, now: 0.6)
        XCTAssertEqual(d.update(target: 6, now: 0.7).progress, 0, accuracy: 1e-9, "autre objet : jauge à zéro")
        _ = d.update(target: nil, now: 1.0)
        XCTAssertNil(d.trackID, "perte > 0,2 s : remise à zéro")
        XCTAssertEqual(d.update(target: 6, now: 1.05).progress, 0, accuracy: 1e-9)
        XCTAssertTrue(d.update(target: 6, now: 1.9).fire)
    }
}

// MARK: - Moteur de gestes

final class SelectionGestureEngineTests: XCTestCase {
    private func hand(_ pose: HandPose, _ gesture: HandGesture, id: Int = 1) -> TrackedHand {
        TrackedHand(id: id, pose: pose, gesture: gesture, pointer: pose[.indexTip])
    }

    /// Main ouverte (armement) puis pincement maintenu ; renvoie les actions et le dernier état.
    private func pinchHold(_ engine: SelectionGestureEngine, tracks: [ObjectTrack], frames: Int = 12,
                           selected: Int? = nil) -> (actions: [SelectionGestureAction], last: SelectionGestureState) {
        var actions: [SelectionGestureAction] = []
        var last = SelectionGestureState.idle
        let open = engine.update(hands: [hand(PoseFactory.openPalm(), .openPalm)], tracks: tracks,
                                 selectedTrackID: selected, aspect: 1, now: 0)
        if let a = open.action { actions.append(a) }
        for k in 1...frames {
            let r = engine.update(hands: [hand(PoseFactory.pinch(), .pinch)], tracks: tracks,
                                  selectedTrackID: selected, aspect: 1, now: Double(k) / 15)
            if let a = r.action { actions.append(a) }
            last = r.state
        }
        return (actions, last)
    }

    func testHeldPinchSelectsTheObjectUnderTheFingers() {
        let engine = SelectionGestureEngine()
        let cup = track(7, "cup", NRect(x: 0.33, y: 0.46, width: 0.10, height: 0.10))
        let r = pinchHold(engine, tracks: [cup])
        XCTAssertEqual(r.actions.count, 1)
        guard case .selectTrack(let id, let point, let handID, let byPointing)? = r.actions.first else {
            return XCTFail("sélection attendue")
        }
        XCTAssertEqual(id, 7)
        XCTAssertEqual(handID, 1)
        XCTAssertFalse(byPointing)
        assertPoint(point, 0.38, 0.505)
    }

    func testPinchProgressIsVisibleBeforeSelection() {
        let engine = SelectionGestureEngine()
        let cup = track(7, "cup", NRect(x: 0.33, y: 0.46, width: 0.10, height: 0.10))
        let r = pinchHold(engine, tracks: [cup], frames: 4)
        XCTAssertTrue(r.actions.isEmpty)
        XCTAssertEqual(r.last.mode, .pinchHolding)
        XCTAssertEqual(r.last.hoveredTrackID, 7)
        XCTAssertGreaterThan(r.last.progress, 0.5)
        XCTAssertLessThan(r.last.progress, 1)
    }

    func testHeldPinchOnEmptySpaceOnlyReportsNothingHere() {
        let engine = SelectionGestureEngine()
        let far = track(3, "cup", NRect(x: 0.85, y: 0.05, width: 0.05, height: 0.05))
        let r = pinchHold(engine, tracks: [far])
        XCTAssertEqual(r.actions.count, 1)
        guard case .nothingHere(_, let handID)? = r.actions.first else { return XCTFail("« rien ici » attendu") }
        XCTAssertEqual(handID, 1)
    }

    func testHandLeavingAfterSelectionProducesNothing() {
        let engine = SelectionGestureEngine()
        let cup = track(7, "cup", NRect(x: 0.33, y: 0.46, width: 0.10, height: 0.10))
        _ = pinchHold(engine, tracks: [cup])
        for k in 0..<10 {
            let r = engine.update(hands: [], tracks: [cup], selectedTrackID: 7, aspect: 1, now: 1 + Double(k) / 15)
            XCTAssertNil(r.action)
            XCTAssertEqual(r.state.mode, .idle)
        }
    }

    func testPointingDwellSelectsButNeverReselectsTheSelection() {
        let cup = track(4, "cup", NRect(x: 0.38, y: 0.20, width: 0.10, height: 0.10))
        let pointing = hand(PoseFactory.point(), .point)
        let engine = SelectionGestureEngine()
        var actions: [SelectionGestureAction] = []
        var state = SelectionGestureState.idle
        for k in 0...9 {
            let r = engine.update(hands: [pointing], tracks: [cup], selectedTrackID: nil, aspect: 1, now: Double(k) * 0.1)
            if let a = r.action { actions.append(a) }
            if k == 4 { state = r.state }
        }
        XCTAssertEqual(state.mode, .pointing)
        XCTAssertEqual(state.hoveredTrackID, 4)
        XCTAssertEqual(state.progress, 0.5, accuracy: 1e-9)
        assertPoint(state.rayOrigin, 0.43, 0.42)
        XCTAssertNotNil(state.rayEnd)
        XCTAssertEqual(actions.count, 1)
        guard case .selectTrack(let id, _, _, let byPointing)? = actions.first else { return XCTFail("sélection attendue") }
        XCTAssertEqual(id, 4)
        XCTAssertTrue(byPointing)

        let again = SelectionGestureEngine()
        for k in 0...15 {
            let r = again.update(hands: [pointing], tracks: [cup], selectedTrackID: 4, aspect: 1, now: Double(k) * 0.1)
            XCTAssertNil(r.action, "déjà sélectionné : rien")
            XCTAssertEqual(r.state.progress, 0)
        }
    }

    func testDisabledGesturesDoNothing() {
        var config = SelectionGestureConfig()
        config.pinchEnabled = false
        config.pointEnabled = false
        let engine = SelectionGestureEngine(config: config)
        let cup = track(7, "cup", NRect(x: 0.33, y: 0.46, width: 0.10, height: 0.10))
        let r = pinchHold(engine, tracks: [cup])
        XCTAssertTrue(r.actions.isEmpty)
        XCTAssertEqual(r.last.mode, .idle)
    }

    func testOpenHandShowsNoAim() {
        let engine = SelectionGestureEngine()
        let r = engine.update(hands: [hand(PoseFactory.openPalm(), .openPalm)], tracks: [], selectedTrackID: nil,
                              aspect: 1, now: 0)
        XCTAssertEqual(r.state.mode, .idle)
        XCTAssertNil(r.state.aim)
    }
}

// MARK: - Verrouillage

final class SelectionLockTests: XCTestCase {
    private let hand = HandRegion(box: NRect(x: 0.55, y: 0.45, width: 0.20, height: 0.25))
    private let object = NRect(x: 0.40, y: 0.40, width: 0.10, height: 0.10)

    func testDriftOntoTheHandIsDetected() {
        let onHand = NRect(x: 0.56, y: 0.46, width: 0.18, height: 0.23)
        XCTAssertTrue(SelectionLock.isHandDrift(previous: object, candidate: onHand, hands: [hand]))
        XCTAssertFalse(SelectionLock.isHandDrift(previous: object, candidate: onHand, hands: []))
        // L'objet bouge à peine : pas de glissement.
        let jitter = NRect(x: 0.41, y: 0.40, width: 0.10, height: 0.10)
        XCTAssertFalse(SelectionLock.isHandDrift(previous: object, candidate: jitter, hands: [hand]))
        // Petit objet tenu en main et déplacé : suivi normal.
        let held = NRect(x: 0.60, y: 0.50, width: 0.05, height: 0.05)
        XCTAssertFalse(SelectionLock.isHandDrift(previous: object, candidate: held, hands: [hand]))
    }

    func testCoverageAndGrace() {
        XCTAssertEqual(SelectionLock.handCoverage(of: NRect(x: 0.6, y: 0.5, width: 0.1, height: 0.1), hands: [hand]), 1,
                       accuracy: 1e-12)
        XCTAssertEqual(SelectionLock.handCoverage(of: object, hands: [hand]), 0)
        XCTAssertEqual(SelectionLock.handCoverage(of: object, hands: []), 0)
        XCTAssertGreaterThan(SelectionLock.grace(occludedByHand: true), SelectionLock.grace(occludedByHand: false))
    }

    func testRebindAtTheSamePlace() {
        let cup = track(1, "cup", NRect(x: 0.41, y: 0.41, width: 0.10, height: 0.10))
        let bottle = track(2, "bottle", NRect(x: 0.40, y: 0.40, width: 0.10, height: 0.10))
        let blob = track(3, "object", NRect(x: 0.405, y: 0.40, width: 0.10, height: 0.10), classIndex: -1)
        let hidden = track(4, "cup", NRect(x: 0.40, y: 0.40, width: 0.10, height: 0.10), visible: false)
        let person = track(5, "person", NRect(x: 0.40, y: 0.40, width: 0.10, height: 0.10))
        let far = track(6, "cup", NRect(x: 0.80, y: 0.80, width: 0.10, height: 0.10))

        XCTAssertEqual(SelectionLock.rebind(lastBox: object, label: "cup", tracks: [bottle, cup, hidden, person, far],
                                            hands: [])?.id, 1)
        // Sans classe connue (sélection par masque) : la meilleure superposition, quelle que soit la classe.
        XCTAssertEqual(SelectionLock.rebind(lastBox: object, label: nil, tracks: [cup, bottle], hands: [])?.id, 2)
        // Une proposition sans classe est compatible avec tout.
        XCTAssertEqual(SelectionLock.rebind(lastBox: object, label: "cup", tracks: [blob, bottle], hands: [])?.id, 3)
        XCTAssertNil(SelectionLock.rebind(lastBox: object, label: "cup", tracks: [hidden, person, far], hands: []))
        // Boîte qui est la main elle-même : jamais reprise.
        let handBlob = track(7, "object", hand.box, classIndex: -1)
        XCTAssertNil(SelectionLock.rebind(lastBox: hand.box, label: nil, tracks: [handBlob], hands: [hand]))
    }
}

// MARK: - Contour qui suit

final class ContourFollowerTests: XCTestCase {
    private let square = [NPoint(x: 0, y: 0), NPoint(x: 1, y: 0), NPoint(x: 1, y: 1), NPoint(x: 0, y: 1)]

    func testResampleIsEvenlySpaced() {
        let r = ContourMath.resample(square, count: 8)
        let expected = [(0.0, 0.0), (0.5, 0.0), (1.0, 0.0), (1.0, 0.5), (1.0, 1.0), (0.5, 1.0), (0.0, 1.0), (0.0, 0.5)]
        XCTAssertEqual(r.count, 8)
        for (p, e) in zip(r, expected) { assertPoint(p, e.0, e.1, accuracy: 1e-9) }
        XCTAssertEqual(ContourMath.resample([NPoint(x: 0, y: 0), NPoint(x: 1, y: 1)], count: 8).count, 2)
    }

    func testAlignUndoesShiftAndReversal() {
        let ref = ContourMath.resample(square, count: 8)
        let shifted = Array(ref[3...] + ref[..<3])
        XCTAssertEqual(ContourMath.align(shifted, to: ref), ref)
        XCTAssertEqual(ContourMath.align(Array(ref.reversed()), to: ref), ref)
    }

    func testContourFollowsTheBox() {
        var f = ContourFollower(pointCount: 8, blendDuration: 0.25)
        XCTAssertTrue(f.isEmpty)
        XCTAssertEqual(f.contour(in: NRect(x: 0, y: 0, width: 1, height: 1), now: 0), [])
        f.setContour(square, box: NRect(x: 0, y: 0, width: 1, height: 1), now: 0)
        let moved = f.contour(in: NRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2), now: 0)
        XCTAssertEqual(moved.count, 8)
        assertPoint(moved[0], 0.5, 0.5)
        assertPoint(moved[2], 0.7, 0.5)
        assertPoint(moved[4], 0.7, 0.7)
    }

    func testNewContourBlendsWithoutJump() {
        var f = ContourFollower(pointCount: 8, blendDuration: 0.25)
        let box = NRect(x: 0, y: 0, width: 1, height: 1)
        f.setContour(square, box: box, now: 0)
        let inner = [NPoint(x: 0.25, y: 0.25), NPoint(x: 0.75, y: 0.25), NPoint(x: 0.75, y: 0.75), NPoint(x: 0.25, y: 0.75)]
        f.setContour(inner, box: box, now: 1)
        assertPoint(f.contour(in: box, now: 1)[0], 0, 0)            // pas de saut à l'arrivée
        assertPoint(f.contour(in: box, now: 1.125)[0], 0.125, 0.125) // mi-fondu (smoothstep 0,5)
        assertPoint(f.contour(in: box, now: 1.3)[0], 0.25, 0.25)     // fondu terminé
        XCTAssertTrue(f.isBlending(now: 1.1))
        XCTAssertFalse(f.isBlending(now: 1.3))
    }

    func testRebaseKeepsTheContourInPlace() {
        var f = ContourFollower(pointCount: 8, blendDuration: 0.25)
        let a = NRect(x: 0, y: 0, width: 1, height: 1)
        let b = NRect(x: 0, y: 0, width: 2, height: 2)
        f.setContour(square, box: a, now: 0)
        f.rebase(from: a, to: b)
        XCTAssertEqual(f.base, b)
        let c = f.contour(in: b, now: 1)
        assertPoint(c[0], 0, 0)
        assertPoint(c[2], 1, 0)
        f.reset()
        XCTAssertTrue(f.isEmpty)
        XCTAssertNil(f.base)
    }

    func testRefreshWhenTheBoxChangesShape() {
        var f = ContourFollower()
        let base = NRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)
        XCTAssertTrue(f.needsRefresh(for: base), "aucun contour")
        f.setContour(square.map { NPoint(x: 0.4 + $0.x * 0.2, y: 0.4 + $0.y * 0.2) }, box: base, now: 0)
        XCTAssertFalse(f.needsRefresh(for: base))
        XCTAssertFalse(f.needsRefresh(for: NRect(x: 0.45, y: 0.4, width: 0.2, height: 0.2)), "simple translation")
        XCTAssertTrue(f.needsRefresh(for: NRect(x: 0.4, y: 0.4, width: 0.26, height: 0.2)), "plus large")
        XCTAssertTrue(f.needsRefresh(for: NRect(x: 0.55, y: 0.4, width: 0.2, height: 0.2)), "grand déplacement")
    }
}
