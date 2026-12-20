import XCTest
@testable import NexusCore

/// Fabrique de poses synthétiques : main droite paume face caméra, doigts vers le haut.
/// Poignet en (0,5 ; 0,8), base du majeur en (0,5 ; 0,6) → taille de main 0,2.
enum PoseFactory {
    enum Thumb { case out, tucked, up, pinching }

    static let fingers: [(mcp: HandJoint, pip: HandJoint, dip: HandJoint, tip: HandJoint, x: Double)] = [
        (.indexMCP, .indexPIP, .indexDIP, .indexTip, 0.43),
        (.middleMCP, .middlePIP, .middleDIP, .middleTip, 0.50),
        (.ringMCP, .ringPIP, .ringDIP, .ringTip, 0.56),
        (.littleMCP, .littlePIP, .littleDIP, .littleTip, 0.62),
    ]

    /// `extended` : index, majeur, annulaire, auriculaire.
    static func make(extended: [Bool], thumb: Thumb, offset: NPoint = .zero) -> HandPose {
        var j: [HandJoint: NPoint] = [.wrist: NPoint(x: 0.5, y: 0.8)]
        for (i, f) in fingers.enumerated() {
            let x = f.x
            j[f.mcp] = NPoint(x: x, y: 0.6)
            if extended[i] {
                j[f.pip] = NPoint(x: x, y: 0.51)
                j[f.dip] = NPoint(x: x, y: 0.46)
                j[f.tip] = NPoint(x: x, y: 0.42)
            } else {
                j[f.pip] = NPoint(x: x, y: 0.53)
                j[f.dip] = NPoint(x: x, y: 0.58)
                j[f.tip] = NPoint(x: x, y: 0.63)
            }
        }
        j[.thumbCMC] = NPoint(x: 0.44, y: 0.76)
        switch thumb {
        case .out:
            j[.thumbMP] = NPoint(x: 0.38, y: 0.70); j[.thumbIP] = NPoint(x: 0.34, y: 0.66); j[.thumbTip] = NPoint(x: 0.30, y: 0.62)
        case .tucked:
            j[.thumbMP] = NPoint(x: 0.42, y: 0.68); j[.thumbIP] = NPoint(x: 0.45, y: 0.63); j[.thumbTip] = NPoint(x: 0.48, y: 0.60)
        case .up:
            j[.thumbMP] = NPoint(x: 0.40, y: 0.62); j[.thumbIP] = NPoint(x: 0.40, y: 0.50); j[.thumbTip] = NPoint(x: 0.40, y: 0.40)
        case .pinching:
            // Index plié vers le pouce, bouts qui se touchent.
            j[.indexPIP] = NPoint(x: 0.41, y: 0.52); j[.indexDIP] = NPoint(x: 0.39, y: 0.49); j[.indexTip] = NPoint(x: 0.38, y: 0.50)
            j[.thumbMP] = NPoint(x: 0.40, y: 0.68); j[.thumbIP] = NPoint(x: 0.38, y: 0.58); j[.thumbTip] = NPoint(x: 0.38, y: 0.51)
        }
        if offset != .zero {
            for (k, p) in j { j[k] = p + offset }
        }
        return HandPose(joints: j, chirality: .right)
    }

    static func openPalm(_ offset: NPoint = .zero) -> HandPose { make(extended: [true, true, true, true], thumb: .out, offset: offset) }
    static func fist(_ offset: NPoint = .zero) -> HandPose { make(extended: [false, false, false, false], thumb: .tucked, offset: offset) }
    static func point(_ offset: NPoint = .zero) -> HandPose { make(extended: [true, false, false, false], thumb: .tucked, offset: offset) }
    static func victory(_ offset: NPoint = .zero) -> HandPose { make(extended: [true, true, false, false], thumb: .tucked, offset: offset) }
    static func thumbsUp(_ offset: NPoint = .zero) -> HandPose { make(extended: [false, false, false, false], thumb: .up, offset: offset) }
    static func pinch(_ offset: NPoint = .zero) -> HandPose { make(extended: [false, false, false, false], thumb: .pinching, offset: offset) }
}

final class HandPoseTests: XCTestCase {

    func testHandScaleBoundingBoxAndBones() {
        let p = PoseFactory.openPalm()
        XCTAssertEqual(p.handScale ?? 0, 0.2, accuracy: 1e-12)
        XCTAssertEqual(p[.wrist], NPoint(x: 0.5, y: 0.8))
        let box = p.boundingBox
        XCTAssertNotNil(box)
        XCTAssertEqual(box?.maxY ?? 0, 0.8, accuracy: 1e-12)
        XCTAssertEqual(box?.minY ?? 0, 0.42, accuracy: 1e-12)

        XCTAssertEqual(HandPose.bones.count, 20)
        // Chaque articulation sauf le poignet est la fin d'exactement un segment.
        let ends = HandPose.bones.map { $0.1 }
        XCTAssertEqual(Set(ends).count, 20)
        XCTAssertFalse(ends.contains(.wrist))
        XCTAssertEqual(HandJoint.allCases.count, 21)

        XCTAssertNil(HandPose(joints: [:]).handScale)
        XCTAssertNil(HandPose(joints: [:]).boundingBox)
        XCTAssertNil(HandPose(joints: [.wrist: NPoint(x: 0.5, y: 0.5)]).handScale)
    }

    func testFrenchLabels() {
        XCTAssertEqual(Chirality.left.frenchLabel, "Gauche")
        XCTAssertEqual(Chirality.right.frenchLabel, "Droite")
        XCTAssertEqual(Chirality.unknown.frenchLabel, "?")
        XCTAssertEqual(HandGesture.pinch.frenchLabel, "Pincer")
        XCTAssertEqual(HandGesture.openPalm.symbol, "hand.raised")
        XCTAssertEqual(HandGesture.point.symbol, "hand.point.up.left")
        XCTAssertEqual(HandGesture.pinch.symbol, "hand.pinch")
        for g in HandGesture.allCases {
            XCTAssertFalse(g.frenchLabel.isEmpty)
            XCTAssertFalse(g.symbol.isEmpty)
        }
    }

    func testGestureClassification() {
        let c = GestureClassifier()
        XCTAssertEqual(c.classify(PoseFactory.openPalm()), .openPalm)
        XCTAssertEqual(c.classify(PoseFactory.fist()), .fist)
        XCTAssertEqual(c.classify(PoseFactory.point()), .point)
        XCTAssertEqual(c.classify(PoseFactory.victory()), .victory)
        XCTAssertEqual(c.classify(PoseFactory.thumbsUp()), .thumbsUp)
        XCTAssertEqual(c.classify(PoseFactory.pinch()), .pinch)
    }

    func testClassificationIsScaleAndTranslationInvariant() {
        let c = GestureClassifier()
        let shrink: (HandPose) -> HandPose = { pose in
            var j: [HandJoint: NPoint] = [:]
            for (k, p) in pose.joints { j[k] = NPoint(x: 0.2 + p.x * 0.5, y: 0.1 + p.y * 0.5) }
            return HandPose(joints: j)
        }
        XCTAssertEqual(c.classify(shrink(PoseFactory.openPalm())), .openPalm)
        XCTAssertEqual(c.classify(shrink(PoseFactory.fist())), .fist)
        XCTAssertEqual(c.classify(shrink(PoseFactory.pinch())), .pinch)
        XCTAssertEqual(c.classify(PoseFactory.point(NPoint(x: -0.2, y: 0.1))), .point)
    }

    func testFistWithThumbOverIndexIsNotAPinch() {
        // Dans le poing, pouce et index sont proches (rapport < 0,33) mais l'index est replié.
        let c = GestureClassifier()
        let fist = PoseFactory.fist()
        let ratio = c.pinchDistanceRatio(fist) ?? 1
        XCTAssertLessThan(ratio, c.pinchRatio)
        XCTAssertEqual(c.classify(fist), .fist)
    }

    func testMissingJointsGiveNone() {
        let c = GestureClassifier()
        var pose = PoseFactory.openPalm()
        pose.joints[.middleMCP] = nil       // plus de taille de main
        XCTAssertEqual(c.classify(pose), HandGesture.none)
        var partial = PoseFactory.point()
        partial.joints[.ringTip] = nil
        XCTAssertEqual(c.classify(partial), HandGesture.none)
        XCTAssertEqual(c.classify(HandPose(joints: [:])), HandGesture.none)
    }
}

final class HandTrackingTests: XCTestCase {
    private let dt = 1.0 / 30.0

    func testStableIDsWithTwoHandsAndShuffledOrder() {
        let engine = HandTrackingEngine()
        let left = NPoint(x: -0.25, y: 0)    // poignet en x = 0,25
        let right = NPoint(x: 0.2, y: 0)     // poignet en x = 0,7

        let first = engine.update(poses: [PoseFactory.openPalm(left), PoseFactory.openPalm(right)], timestamp: 0)
        XCTAssertEqual(first.hands.map(\.id), [1, 2])
        XCTAssertEqual(first.hands[0].pose[.wrist]?.x ?? 0, 0.25, accuracy: 1e-9)

        var t = 0.0
        for step in 1...10 {
            t += dt
            let drift = NPoint(x: Double(step) * 0.005, y: 0)
            // Ordre inversé dans le tableau : les identifiants doivent suivre les positions.
            let r = engine.update(poses: [PoseFactory.openPalm(right + drift), PoseFactory.openPalm(left + drift)], timestamp: t)
            XCTAssertEqual(r.hands.map(\.id), [1, 2])
            let h1 = r.hands.first(where: { $0.id == 1 })
            let h2 = r.hands.first(where: { $0.id == 2 })
            XCTAssertLessThan(h1?.pose[.wrist]?.x ?? 1, 0.5)
            XCTAssertGreaterThan(h2?.pose[.wrist]?.x ?? 0, 0.5)
        }
        XCTAssertEqual(engine.trackCount, 2)
    }

    func testGestureDebounce() {
        let engine = HandTrackingEngine(gestureFrames: 3)
        var t = 0.0
        var last: [TrackedHand] = []
        for _ in 0..<3 {
            last = engine.update(poses: [PoseFactory.openPalm()], timestamp: t).hands
            t += dt
        }
        XCTAssertEqual(last.first?.gesture, .openPalm)
        // Une seule image de poing ne suffit pas à changer le geste affiché.
        last = engine.update(poses: [PoseFactory.fist()], timestamp: t).hands; t += dt
        XCTAssertEqual(last.first?.gesture, .openPalm)
        last = engine.update(poses: [PoseFactory.openPalm()], timestamp: t).hands; t += dt
        XCTAssertEqual(last.first?.gesture, .openPalm)
        // Trois images consécutives : le geste change.
        for _ in 0..<3 {
            last = engine.update(poses: [PoseFactory.fist()], timestamp: t).hands
            t += dt
        }
        XCTAssertEqual(last.first?.gesture, .fist)
    }

    func testPinchBeganAndEndedEvents() {
        let engine = HandTrackingEngine(pinchFrames: 2)
        let sequence: [HandPose] = [
            PoseFactory.openPalm(), PoseFactory.openPalm(),
            PoseFactory.pinch(), PoseFactory.pinch(), PoseFactory.pinch(), PoseFactory.pinch(),
            PoseFactory.openPalm(), PoseFactory.openPalm(), PoseFactory.openPalm(),
        ]
        var allEvents: [(frame: Int, event: HandEvent)] = []
        var hands: [[TrackedHand]] = []
        for (i, pose) in sequence.enumerated() {
            let r = engine.update(poses: [pose], timestamp: Double(i) * dt)
            hands.append(r.hands)
            for e in r.events { allEvents.append((frame: i, event: e)) }
        }
        XCTAssertEqual(allEvents.count, 2, "\(allEvents)")
        guard allEvents.count == 2 else { return }

        // pinchBegan à la 2e image de pinch (index 3), une seule fois.
        XCTAssertEqual(allEvents[0].frame, 3)
        guard case let .pinchBegan(handID, at) = allEvents[0].event else {
            return XCTFail("premier évènement attendu : pinchBegan")
        }
        XCTAssertEqual(handID, 1)
        // Position brute : milieu des bouts du pouce (0,38 ; 0,51) et de l'index (0,38 ; 0,50).
        XCTAssertEqual(at.x, 0.38, accuracy: 1e-9)
        XCTAssertEqual(at.y, 0.505, accuracy: 1e-9)

        // pinchEnded après 2 images sans pinch (index 7).
        XCTAssertEqual(allEvents[1].frame, 7)
        XCTAssertEqual(allEvents[1].event, .pinchEnded(handID: 1))

        // Pendant le pinch, le geste affiché est « pinch » et le pointeur existe.
        XCTAssertEqual(hands[4].first?.gesture, .pinch)
        XCTAssertNotNil(hands[4].first?.pointer)
    }

    func testLostHandGetsNewIDAndEndsPinch() {
        let engine = HandTrackingEngine(pinchFrames: 2, lostAfter: 0.4)
        _ = engine.update(poses: [PoseFactory.pinch()], timestamp: 0)
        let began = engine.update(poses: [PoseFactory.pinch()], timestamp: dt)
        XCTAssertEqual(began.events.count, 1)

        // Brève disparition (< lostAfter) : même identifiant au retour.
        let gap = engine.update(poses: [], timestamp: 0.2)
        XCTAssertTrue(gap.hands.isEmpty)
        XCTAssertTrue(gap.events.isEmpty)
        let back = engine.update(poses: [PoseFactory.pinch()], timestamp: 0.3)
        XCTAssertEqual(back.hands.first?.id, 1)

        // Disparition longue : pinchEnded puis nouvel identifiant.
        let lost = engine.update(poses: [], timestamp: 1.0)
        XCTAssertEqual(lost.events, [.pinchEnded(handID: 1)])
        XCTAssertEqual(engine.trackCount, 0)
        let fresh = engine.update(poses: [PoseFactory.openPalm()], timestamp: 1.1)
        XCTAssertEqual(fresh.hands.first?.id, 2)
    }

    func testFarJumpCreatesNewTrack() {
        let engine = HandTrackingEngine(matchDistance: 0.25)
        _ = engine.update(poses: [PoseFactory.openPalm(NPoint(x: -0.3, y: 0))], timestamp: 0)
        let r = engine.update(poses: [PoseFactory.openPalm(NPoint(x: 0.3, y: 0))], timestamp: dt)
        XCTAssertEqual(r.hands.first?.id, 2)
    }

    func testResetAndClockGoingBackwards() {
        let engine = HandTrackingEngine()
        _ = engine.update(poses: [PoseFactory.openPalm()], timestamp: 10)
        let back = engine.update(poses: [PoseFactory.openPalm()], timestamp: 1)
        XCTAssertEqual(back.hands.count, 1)
        engine.reset()
        XCTAssertEqual(engine.trackCount, 0)
        let r = engine.update(poses: [PoseFactory.openPalm()], timestamp: 0)
        XCTAssertEqual(r.hands.first?.id, 1)
    }

    func testSmoothingReducesJitter() {
        let engine = HandTrackingEngine()
        var t = 0.0
        var outputs: [Double] = []
        for i in 0..<60 {
            let jitter = (i % 2 == 0 ? 1.0 : -1.0) * 0.004
            let r = engine.update(poses: [PoseFactory.openPalm(NPoint(x: jitter, y: 0))], timestamp: t)
            if i >= 30, let x = r.hands.first?.pose[.wrist]?.x { outputs.append(x) }
            t += dt
        }
        let spread = (outputs.max() ?? 0) - (outputs.min() ?? 0)
        XCTAssertLessThan(spread, 0.008 * 0.6, "le bruit d'alternance doit être atténué")
    }
}

final class SmoothingTests: XCTestCase {
    func testOneEuroFirstValuePassesThroughAndConverges() {
        var f = OneEuroFilter()
        XCTAssertEqual(f.filter(1.0, timestamp: 0), 1.0)
        var v = 0.0
        for i in 1...300 { v = f.filter(2.0, timestamp: Double(i) / 30) }
        XCTAssertEqual(v, 2.0, accuracy: 1e-3)
        f.reset()
        XCTAssertEqual(f.filter(5.0, timestamp: 100), 5.0)
    }

    func testOneEuroIgnoresNonIncreasingTimestamps() {
        var f = OneEuroFilter()
        _ = f.filter(1.0, timestamp: 1)
        let same = f.filter(10.0, timestamp: 1)
        XCTAssertEqual(same, 1.0)
        XCTAssertFalse(f.filter(.nan, timestamp: 2).isNaN)
    }

    func testPointFilter() {
        var p = PointFilter()
        XCTAssertEqual(p.filter(NPoint(x: 0.2, y: 0.4), timestamp: 0), NPoint(x: 0.2, y: 0.4))
        let next = p.filter(NPoint(x: 0.4, y: 0.4), timestamp: 1.0 / 30)
        XCTAssertGreaterThan(next.x, 0.2)
        XCTAssertLessThan(next.x, 0.4)
        XCTAssertEqual(next.y, 0.4, accuracy: 1e-12)
    }
}
