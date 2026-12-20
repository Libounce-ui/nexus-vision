import XCTest
@testable import NexusCore

/// Latéralité estimée par le cœur (la chirality de Vision est ignorée).
/// `PoseFactory` (HandTests.swift) donne une main dont l'indice géométrique vaut z > 0 (« droite »),
/// poignet en x = 0,5 ; sa symétrique horizontale donne z < 0 (« gauche »).
final class HandednessTests: XCTestCase {
    private let dt = 1.0 / 30.0

    /// Symétrie horizontale autour de x = 0,5 (le poignet de PoseFactory reste en place).
    private func mirrored(_ pose: HandPose) -> HandPose {
        var j: [HandJoint: NPoint] = [:]
        for (k, p) in pose.joints { j[k] = NPoint(x: 1 - p.x, y: p.y) }
        return HandPose(joints: j, confidences: pose.confidences, chirality: pose.chirality)
    }

    // MARK: Indice géométrique

    func testGeometricCueSignAndConfidence() {
        let estimator = HandednessEstimator()
        let (side, confidence) = estimator.geometric(PoseFactory.openPalm(), view: .egocentric)
        XCTAssertEqual(side, .right)
        XCTAssertGreaterThan(confidence, 0.5)
        XCTAssertLessThanOrEqual(confidence, 1)
        // Même signe dans les deux vues.
        XCTAssertEqual(estimator.geometric(PoseFactory.openPalm(), view: .mirroredFacing).0, .right)
        XCTAssertEqual(estimator.geometric(mirrored(PoseFactory.openPalm()), view: .egocentric).0, .left)
        // Points manquants.
        var partial = PoseFactory.openPalm()
        partial.joints[.littleMCP] = nil
        let missing = estimator.geometric(partial, view: .egocentric)
        XCTAssertEqual(missing.0, .unknown)
        XCTAssertEqual(missing.1, 0)
        XCTAssertEqual(Chirality.left.opposite, .right)
        XCTAssertEqual(Chirality.unknown.opposite, .unknown)
    }

    func testVoteHysteresis() {
        XCTAssertEqual(HandednessVote.decide([], current: .unknown), .unknown)
        XCTAssertEqual(HandednessVote.decide([0.1], current: .unknown), .unknown, "trop peu d'indices")
        XCTAssertEqual(HandednessVote.decide([0.5], current: .unknown), .right)
        XCTAssertEqual(HandednessVote.decide([-0.5, -0.4], current: .unknown), .left)
        XCTAssertEqual(HandednessVote.decide([1, 1, -1], current: .right), .right)
        XCTAssertEqual(HandednessVote.decide([1, -1, -1], current: .right), .right, "majorité pas assez nette")
        XCTAssertEqual(HandednessVote.decide([1, -1, -1, -1, -1], current: .right), .left)
    }

    // MARK: Moteur

    func testTwoHandsUseWristOrderAndIgnoreVisionChirality() {
        let engine = HandTrackingEngine()
        let leftOffset = NPoint(x: -0.25, y: 0)    // poignet en x = 0,25
        let rightOffset = NPoint(x: 0.2, y: 0)     // poignet en x = 0,7
        // Les deux poses ont la géométrie « droite » et Vision dit « droite » : seule la position compte.
        let r = engine.update(poses: [PoseFactory.openPalm(rightOffset), PoseFactory.openPalm(leftOffset)], timestamp: 0)
        XCTAssertEqual(r.hands.count, 2)
        let byX = r.hands.sorted { ($0.pose[.wrist]?.x ?? 0) < ($1.pose[.wrist]?.x ?? 0) }
        XCTAssertEqual(byX[0].pose.chirality, .left)
        XCTAssertEqual(byX[1].pose.chirality, .right)
    }

    func testStrongVerdictIsKeptWhenTheOtherHandLeaves() {
        let engine = HandTrackingEngine()
        let leftOffset = NPoint(x: -0.25, y: 0)
        let rightOffset = NPoint(x: 0.2, y: 0)
        var t = 0.0
        var leftID = 0
        for _ in 0..<5 {
            let r = engine.update(poses: [PoseFactory.openPalm(leftOffset), PoseFactory.openPalm(rightOffset)], timestamp: t)
            leftID = r.hands.first(where: { $0.pose.chirality == .left })?.id ?? -1
            t += dt
        }
        XCTAssertEqual(leftID, 1)
        // La main droite sort du champ ; la gauche reste seule alors que sa géométrie dit « droite ».
        for _ in 0..<30 {
            let r = engine.update(poses: [PoseFactory.openPalm(leftOffset)], timestamp: t)
            XCTAssertEqual(r.hands.count, 1)
            XCTAssertEqual(r.hands.first?.id, leftID)
            XCTAssertEqual(r.hands.first?.pose.chirality, .left, "verdict fort mémorisé")
            t += dt
        }
    }

    func testSingleHandUsesGeometryWithHysteresis() {
        let engine = HandTrackingEngine()
        var t = 0.0
        var last: TrackedHand?
        for _ in 0..<15 {
            last = engine.update(poses: [PoseFactory.openPalm()], timestamp: t).hands.first
            XCTAssertEqual(last?.pose.chirality, .right)
            t += dt
        }
        // Indices contraires : quelques images ne suffisent pas à changer d'avis…
        for _ in 0..<3 {
            last = engine.update(poses: [mirrored(PoseFactory.openPalm())], timestamp: t).hands.first
            t += dt
        }
        XCTAssertEqual(last?.pose.chirality, .right)
        // … une majorité nette, si.
        for _ in 0..<12 {
            last = engine.update(poses: [mirrored(PoseFactory.openPalm())], timestamp: t).hands.first
            t += dt
        }
        XCTAssertEqual(last?.pose.chirality, .left)
        XCTAssertEqual(last?.id, 1, "même piste tout du long")
    }

    func testSwapHandednessInvertsTheResult() {
        let engine = HandTrackingEngine()
        engine.swapHandedness = true
        let single = engine.update(poses: [PoseFactory.openPalm()], timestamp: 0)
        XCTAssertEqual(single.hands.first?.pose.chirality, .left)

        let pair = HandTrackingEngine()
        pair.swapHandedness = true
        pair.handView = .mirroredFacing
        let r = pair.update(poses: [PoseFactory.openPalm(NPoint(x: -0.25, y: 0)), PoseFactory.openPalm(NPoint(x: 0.2, y: 0))], timestamp: 0)
        let byX = r.hands.sorted { ($0.pose[.wrist]?.x ?? 0) < ($1.pose[.wrist]?.x ?? 0) }
        XCTAssertEqual(byX.map { $0.pose.chirality }, [.right, .left])
    }

    func testSyntheticSceneGetsLeftAndRight() {
        let scene = SyntheticHands()
        let engine = HandTrackingEngine()
        for n in 0..<90 {
            let t = Double(n) / 30
            let r = engine.update(poses: scene.poses(at: t), timestamp: t)
            XCTAssertEqual(r.hands.count, 2)
            XCTAssertEqual(r.hands.first(where: { $0.id == 1 })?.pose.chirality, .left, "main 0, t=\(t)")
            XCTAssertEqual(r.hands.first(where: { $0.id == 2 })?.pose.chirality, .right, "main 1, t=\(t)")
        }
    }
}
