import XCTest
@testable import NexusCore

final class PinchTargetingTests: XCTestCase {

    private func track(_ id: Int, _ label: String, _ box: NRect, classIndex: Int? = nil) -> ObjectTrack {
        let ci = classIndex ?? (COCO.index(of: label) ?? -1)
        return ObjectTrack(id: id, detection: Detection(classIndex: ci, label: label, score: 0.8, box: box),
                           firstSeen: 0, lastSeen: 0, hits: 3, isConfirmed: true)
    }

    /// Pose réduite (main loin de la caméra) : homothétie de rapport `k` autour de (cx, cy).
    private func scaled(_ pose: HandPose, _ k: Double, cx: Double = 0.7, cy: Double = 0.3) -> HandPose {
        var j: [HandJoint: NPoint] = [:]
        for (key, p) in pose.joints { j[key] = NPoint(x: cx + (p.x - 0.5) * k, y: cy + (p.y - 0.6) * k) }
        return HandPose(joints: j)
    }

    // MARK: Point visé et préparation

    func testAimPointIsThumbIndexMidpoint() {
        let p = PoseFactory.pinch()
        let aim = PinchTargeter.aimPoint(p)
        XCTAssertEqual(aim?.x ?? 0, 0.38, accuracy: 1e-12)
        XCTAssertEqual(aim?.y ?? 0, 0.505, accuracy: 1e-12)
        var missing = p
        missing.joints[.thumbTip] = nil
        XCTAssertNil(PinchTargeter.aimPoint(missing))
    }

    func testReadinessOpenVersusPinch() {
        XCTAssertEqual(PinchTargeter.readiness(PoseFactory.openPalm()), 0, accuracy: 1e-9)
        XCTAssertEqual(PinchTargeter.readiness(PoseFactory.pinch()), 1, accuracy: 1e-9)
        let fistLike = PinchTargeter.readiness(PoseFactory.point())
        XCTAssertGreaterThan(fistLike, 0)
        XCTAssertLessThanOrEqual(fistLike, 1)
    }

    func testReadinessIsMonotonicWhenFingersClose() {
        let base = PoseFactory.openPalm()
        guard let index = base[.indexTip] else { return XCTFail("indexTip") }
        var previous = -1.0
        // L'écart pouce-index passe de 0,30 à 0 (taille de main 0,2).
        for step in 0...30 {
            let gap = 0.30 - Double(step) * 0.01
            var p = base
            p.joints[.thumbTip] = NPoint(x: index.x - gap, y: index.y)
            let r = PinchTargeter.readiness(p)
            XCTAssertGreaterThanOrEqual(r, previous - 1e-12, "gap \(gap)")
            XCTAssertTrue((0...1).contains(r))
            previous = r
        }
        XCTAssertEqual(previous, 1, accuracy: 1e-9)
        // Écart égal au seuil de pincement du classifieur (0,33 × taille) : déjà bien « prête ».
        var p = base
        p.joints[.thumbTip] = NPoint(x: index.x - 0.33 * 0.2, y: index.y)
        XCTAssertGreaterThan(PinchTargeter.readiness(p), 0.7)
    }

    func testReadinessAndGestureWorkForAFarAwayHand() {
        let far = scaled(PoseFactory.pinch(), 0.2)
        XCTAssertEqual(far.handScale ?? 0, 0.04, accuracy: 1e-9)
        XCTAssertEqual(PinchTargeter.readiness(far), PinchTargeter.readiness(PoseFactory.pinch()), accuracy: 1e-9)
        XCTAssertEqual(GestureClassifier().classify(far), .pinch, "pincement normalisé par la taille de la main")
        let farOpen = scaled(PoseFactory.openPalm(), 0.2)
        XCTAssertEqual(PinchTargeter.readiness(farOpen), 0, accuracy: 1e-9)
        XCTAssertNotEqual(GestureClassifier().classify(farOpen), .pinch)
    }

    func testReadinessFallbackScaleAndMissingJoints() {
        var p = PoseFactory.pinch()
        p.joints[.wrist] = nil
        // Repli sur la largeur de paume (indexMCP → littleMCP).
        XCTAssertNotNil(PinchTargeter.handScale(p))
        XCTAssertGreaterThan(PinchTargeter.readiness(p), 0.9)
        p.joints[.indexMCP] = nil
        XCTAssertNil(PinchTargeter.handScale(p))
        XCTAssertEqual(PinchTargeter.readiness(p), 0)
        var q = PoseFactory.pinch()
        q.joints[.indexTip] = nil
        XCTAssertEqual(PinchTargeter.readiness(q), 0)
        XCTAssertEqual(PinchTargeter.readiness(HandPose(joints: [:])), 0)
    }

    // MARK: Zone de la main

    func testHandRegionIsEnlargedBoundingBox() {
        let r = HandRegion(pose: PoseFactory.openPalm())
        // Boîte brute : x 0,30…0,62 (0,32), y 0,42…0,80 (0,38).
        XCTAssertEqual(r.box.width, 0.32 * 1.15, accuracy: 1e-9)
        XCTAssertEqual(r.box.height, 0.38 * 1.15, accuracy: 1e-9)
        XCTAssertEqual(r.box.center.x, 0.46, accuracy: 1e-9)
        XCTAssertEqual(r.box.center.y, 0.61, accuracy: 1e-9)
        XCTAssertEqual(HandRegion(pose: HandPose(joints: [:])).box, .zero)
    }

    func testCoverage() {
        let h = HandRegion(box: NRect(x: 0, y: 0, width: 0.5, height: 0.5))
        XCTAssertEqual(h.coverage(of: NRect(x: 0.1, y: 0.1, width: 0.1, height: 0.1)), 1, accuracy: 1e-12)
        XCTAssertEqual(h.coverage(of: NRect(x: 0.4, y: 0.1, width: 0.2, height: 0.1)), 0.5, accuracy: 1e-12)
        XCTAssertEqual(h.coverage(of: NRect(x: 0.6, y: 0.6, width: 0.1, height: 0.1)), 0)
        XCTAssertEqual(h.coverage(of: .zero), 0)
    }

    // MARK: Cible

    private let hand = HandRegion(box: NRect(x: 0.3, y: 0.4, width: 0.3, height: 0.4))
    private let point = NPoint(x: 0.42, y: 0.44)

    func testPersonIsExcluded() {
        let tracks = [track(1, "person", NRect(x: 0, y: 0, width: 1, height: 1)),
                      track(2, "cup", NRect(x: 0.8, y: 0.8, width: 0.1, height: 0.1))]
        XCTAssertNil(PinchTargeter.target(point: point, tracks: tracks, hands: []))
        let near = NPoint(x: 0.75, y: 0.85)
        XCTAssertEqual(PinchTargeter.target(point: near, tracks: tracks, hands: [])?.id, 2)
    }

    func testHandShapedBoxIsExcludedButHeldObjectIsNot() {
        let handBox = track(1, "object", NRect(x: 0.32, y: 0.42, width: 0.26, height: 0.36))   // la main elle-même
        let table = track(2, "dining table", NRect(x: 0, y: 0.3, width: 1, height: 0.7))
        XCTAssertEqual(PinchTargeter.target(point: point, tracks: [handBox, table], hands: [hand])?.id, 2)
        // Sans main connue, la proposition (plus petite) gagnerait.
        XCTAssertEqual(PinchTargeter.target(point: point, tracks: [handBox, table], hands: [])?.id, 1)
        // Petit objet tenu entre les doigts : couvert par la zone de la main mais bien plus petit → visable.
        let pen = track(3, "object", NRect(x: 0.40, y: 0.42, width: 0.05, height: 0.05))
        XCTAssertEqual(PinchTargeter.target(point: point, tracks: [handBox, table, pen], hands: [hand])?.id, 3)
    }

    func testClassifiedDetectionsNeedCloserHandOverlapToBeExcluded() {
        // IoU 0,5 avec la zone de la main : proposition exclue, détection classée gardée.
        let box = NRect(x: 0.3, y: 0.4, width: 0.3, height: 0.2)
        XCTAssertTrue(PinchTargeter.isCoveredByHand(box, isProposal: true, hands: [hand]))
        XCTAssertFalse(PinchTargeter.isCoveredByHand(box, isProposal: false, hands: [hand]))
        let remote = track(1, "remote", box)
        XCTAssertEqual(PinchTargeter.target(point: point, tracks: [remote], hands: [hand])?.id, 1)
        let blob = track(2, "object", box, classIndex: -1)
        XCTAssertNil(PinchTargeter.target(point: point, tracks: [blob], hands: [hand]))
    }

    func testPrefersSmallestContainingBox() {
        let big = track(1, "laptop", NRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6))
        let small = track(2, "mouse", NRect(x: 0.4, y: 0.4, width: 0.1, height: 0.1))
        let elsewhere = track(3, "cup", NRect(x: 0.9, y: 0.9, width: 0.05, height: 0.05))
        XCTAssertEqual(PinchTargeter.target(point: point, tracks: [big, small, elsewhere], hands: [])?.id, 2)
        XCTAssertEqual(PinchTargeter.target(point: NPoint(x: 0.25, y: 0.25), tracks: [big, small], hands: [])?.id, 1)
    }

    func testNearestWithinRadius() {
        let a = track(1, "cup", NRect(x: 0.5, y: 0.5, width: 0.1, height: 0.1))      // bord à 0,05 du point
        let b = track(2, "bottle", NRect(x: 0.58, y: 0.5, width: 0.1, height: 0.1))  // bord à 0,13
        let p = NPoint(x: 0.45, y: 0.55)
        XCTAssertEqual(PinchTargeter.target(point: p, tracks: [b, a], hands: [])?.id, 1)
        XCTAssertNil(PinchTargeter.target(point: p, tracks: [a, b], hands: [], radius: 0.03))
        XCTAssertNil(PinchTargeter.target(point: p, tracks: [], hands: []))
    }

    func testNegativePoints() {
        let p = PoseFactory.openPalm()
        let negatives = PinchTargeter.negativePoints(p)
        XCTAssertEqual(negatives.count, 8)
        XCTAssertFalse(negatives.contains(p[.thumbTip]!))
        XCTAssertFalse(negatives.contains(p[.indexTip]!))
        XCTAssertTrue(negatives.contains(p[.wrist]!))
        XCTAssertEqual(PinchTargeter.negativePoints(HandPose(joints: [:])), [])
        let partial = HandPose(joints: [.wrist: NPoint(x: 0.5, y: 0.9), .thumbTip: NPoint(x: 0.4, y: 0.5)])
        XCTAssertEqual(PinchTargeter.negativePoints(partial), [NPoint(x: 0.5, y: 0.9)])
    }
}
