import XCTest
@testable import NexusCore

/// Mode démo : la scène synthétique doit produire les gestes annoncés et passer correctement
/// dans la même chaîne que les vrais résultats (suivi, anti-rebond, pincement).
final class SyntheticHandsTests: XCTestCase {

    /// Portrait iPhone, portrait 720×1280, carré, paysage iPad, paysage iPhone.
    private let aspects: [Double] = [390.0 / 844.0, 720.0 / 1280.0, 1.0, 1194.0 / 834.0, 844.0 / 390.0]

    func testGesturesAtKeyInstants() {
        let classifier = GestureClassifier()
        for aspect in aspects {
            let scene = SyntheticHands(aspect: aspect)
            for t in [0.0, 1.5, 4.5, 7.5, 10.5, 13.0] {
                let poses = scene.poses(at: t)
                XCTAssertEqual(poses.count, 2)
                XCTAssertEqual(classifier.classify(poses[0]), .openPalm, "main 0, t=\(t), aspect=\(aspect)")
                XCTAssertEqual(classifier.classify(poses[1]), scene.expectedSecondHandGesture(at: t),
                               "main 1, t=\(t), aspect=\(aspect)")
                XCTAssertEqual(poses[0].chirality, .left)
                XCTAssertEqual(poses[1].chirality, .right)
                XCTAssertEqual(poses[0].joints.count, HandJoint.allCases.count)
                XCTAssertEqual(poses[1].joints.count, HandJoint.allCases.count)
            }
        }
        let scene = SyntheticHands()
        XCTAssertEqual(scene.expectedSecondHandGesture(at: 1.5), .point)
        XCTAssertEqual(scene.expectedSecondHandGesture(at: 4.5), .pinch)
        XCTAssertEqual(scene.expectedSecondHandGesture(at: 7.5), .point)
    }

    func testWavingHandStaysOpenAndAllPointsStayInImage() {
        let classifier = GestureClassifier()
        for aspect in aspects {
            let scene = SyntheticHands(aspect: aspect)
            for n in 0..<(30 * 13) {
                let t = Double(n) / 30
                let poses = scene.poses(at: t)
                XCTAssertEqual(classifier.classify(poses[0]), .openPalm, "t=\(t), aspect=\(aspect)")
                for p in poses[0].joints.values.map({ $0 }) + poses[1].joints.values.map({ $0 }) {
                    XCTAssertTrue(p.x > 0 && p.x < 1 && p.y > 0 && p.y < 1, "point hors image t=\(t)")
                }
            }
        }
    }

    func testEngineSeesStableGesturesAndPinchSelectsTheObject() {
        let scene = SyntheticHands()
        let engine = HandTrackingEngine()
        var pinchBegan: [(t: Double, at: NPoint)] = []
        var ids = Set<Int>()
        var sawPoint = false, sawPinch = false, sawOpen = false
        for n in 0..<(30 * 13) {
            let t = Double(n) / 30
            let update = engine.update(poses: scene.poses(at: t), timestamp: 100 + t)
            XCTAssertEqual(update.hands.count, 2)
            for h in update.hands { ids.insert(h.id) }
            for e in update.events {
                if case .pinchBegan(_, let at) = e { pinchBegan.append((t, at)) }
            }
            let gestures = update.hands.map { $0.gesture }
            if gestures.contains(.openPalm) { sawOpen = true }
            if gestures.contains(.point) { sawPoint = true }
            if gestures.contains(.pinch) { sawPinch = true }
        }
        // Deux pistes stables, jamais recréées.
        XCTAssertEqual(ids, [1, 2])
        XCTAssertTrue(sawOpen && sawPoint && sawPinch)
        // Pincements à ~3 s et ~9 s (phases « pincer » de 3 à 6 s et de 9 à 12 s), tous sur l'objet.
        XCTAssertEqual(pinchBegan.count, 2)
        for p in pinchBegan {
            XCTAssertTrue(scene.objectBox(at: p.t).contains(p.at), "pincement hors objet à t=\(p.t)")
        }
    }

    func testDeviceAttitudeIsStableAndObjectBoxInsideImage() {
        let scene = SyntheticHands()
        for n in 0..<200 {
            let t = Double(n) * 0.1
            let a = scene.deviceAttitude(at: t)
            XCTAssertEqual(MotionLevel.from(rotationRate: a.rotationRate), .stable)
            let box = scene.objectBox(at: t)
            XCTAssertTrue(box.minX > 0 && box.maxX < 1 && box.minY > 0 && box.maxY < 1)
            XCTAssertTrue(box.contains(scene.pinchTarget(at: t)))
        }
        // Temps non fini : pas de plantage.
        XCTAssertEqual(scene.expectedSecondHandGesture(at: .nan), .point)
        XCTAssertEqual(scene.poses(at: .infinity).count, 2)
        XCTAssertFalse(scene.objectLabels.isEmpty)
    }
}
