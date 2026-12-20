import XCTest
@testable import NexusCore

/// v0.3 — propositions sans classe du décodeur YOLOX.
final class DetectionProposalTests: XCTestCase {
    private let rowLength = 85
    private let imageSize = NSize(width: 640, height: 640)

    private func tensor(_ anchors: Int) -> [Float] {
        [Float](repeating: 0, count: anchors * rowLength)
    }

    private func put(_ t: inout [Float], _ anchor: Int, cx: Float, cy: Float, w: Float, h: Float,
                     objectness: Float, classIndex: Int, prob: Float) {
        let o = anchor * rowLength
        t[o] = cx; t[o + 1] = cy; t[o + 2] = w; t[o + 3] = h; t[o + 4] = objectness
        t[o + 5 + classIndex] = prob
    }

    private func decoder(_ proposal: Double?) -> YOLOXDecoder {
        var d = YOLOXDecoder()
        d.proposalObjectness = proposal
        return d
    }

    func testObjectIsNotACocoLabel() {
        XCTAssertFalse(COCO.isLabel("object"))
        XCTAssertEqual(YOLOXDecoder.proposalLabel, "object")
        XCTAssertEqual(YOLOXDecoder.proposalClassIndex, -1)
        XCTAssertNil(YOLOXDecoder().proposalObjectness)
    }

    func testProposalFromHighObjectnessLowClassScore() {
        var t = tensor(3)
        put(&t, 0, cx: 100, cy: 100, w: 80, h: 80, objectness: 0.9, classIndex: 41, prob: 0.9)   // tasse 0,81
        put(&t, 1, cx: 400, cy: 400, w: 60, h: 100, objectness: 0.7, classIndex: 56, prob: 0.2)  // 0,14 : objet inconnu
        put(&t, 2, cx: 500, cy: 100, w: 40, h: 40, objectness: 0.3, classIndex: 56, prob: 0.2)   // objectness trop faible
        let without = decoder(nil).decode(t, numAnchors: 3, scale: 1, imageSize: imageSize)
        XCTAssertEqual(without.map(\.label), ["cup"])

        let with = decoder(0.5).decode(t, numAnchors: 3, scale: 1, imageSize: imageSize)
        XCTAssertEqual(with.map(\.label), ["cup", "object"])
        guard with.count == 2 else { return }
        let p = with[1]
        XCTAssertEqual(p.classIndex, -1)
        XCTAssertEqual(p.score, 0.7, accuracy: 1e-6)
        XCTAssertEqual(p.box.x, 370.0 / 640.0, accuracy: 1e-6)
        XCTAssertEqual(p.box.height, 100.0 / 640.0, accuracy: 1e-6)
    }

    func testProposalOverlappingClassifiedDetectionIsRemoved() {
        var t = tensor(2)
        put(&t, 0, cx: 200, cy: 200, w: 100, h: 100, objectness: 0.9, classIndex: 39, prob: 0.8)
        put(&t, 1, cx: 205, cy: 200, w: 100, h: 100, objectness: 0.95, classIndex: 0, prob: 0.1)
        let r = decoder(0.5).decode(t, numAnchors: 2, scale: 1, imageSize: imageSize)
        XCTAssertEqual(r.map(\.label), ["bottle"])
    }

    func testProposalsNMSAndCap() {
        var t = tensor(14)
        // Deux propositions quasi superposées : une seule reste (la meilleure).
        put(&t, 0, cx: 50, cy: 50, w: 40, h: 40, objectness: 0.80, classIndex: 1, prob: 0.05)
        put(&t, 1, cx: 52, cy: 50, w: 40, h: 40, objectness: 0.85, classIndex: 2, prob: 0.05)
        // Douze propositions séparées (objectness décroissante).
        for i in 0..<12 {
            let x = Float(120 + (i % 6) * 80)
            let y = Float(200 + (i / 6) * 200)
            put(&t, 2 + i, cx: x, cy: y, w: 40, h: 40, objectness: 0.79 - Float(i) * 0.01, classIndex: 3, prob: 0.05)
        }
        let r = decoder(0.5).decode(t, numAnchors: 14, scale: 1, imageSize: imageSize)
        XCTAssertTrue(r.allSatisfy { $0.classIndex == -1 })
        XCTAssertEqual(r.count, 8)
        XCTAssertEqual(r[0].score, 0.85, accuracy: 1e-6)
        XCTAssertFalse(r.contains { abs($0.score - 0.80) < 1e-6 }, "doublon supprimé par la NMS")
        for i in 1..<r.count { XCTAssertGreaterThanOrEqual(r[i - 1].score, r[i].score) }

        var capped = decoder(0.5)
        capped.maxProposals = 3
        XCTAssertEqual(capped.decode(t, numAnchors: 14, scale: 1, imageSize: imageSize).count, 3)
    }

    func testProposalThresholdBelowScoreThreshold() {
        // Objectness 0,25 sous le seuil de score (0,30) mais au-dessus du seuil de proposition (0,2).
        var t = tensor(1)
        put(&t, 0, cx: 300, cy: 300, w: 50, h: 50, objectness: 0.25, classIndex: 10, prob: 0.9)
        XCTAssertEqual(decoder(0.2).decode(t, numAnchors: 1, scale: 1, imageSize: imageSize).map(\.label), ["object"])
        XCTAssertTrue(decoder(0.3).decode(t, numAnchors: 1, scale: 1, imageSize: imageSize).isEmpty)
    }

    func testProposalsAreTrackedSeparatelyFromClasses() {
        let tracker = ObjectTracker(confirmFrames: 1)
        let p = Detection(classIndex: -1, label: "object", score: 0.7, box: NRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        let c = Detection(classIndex: 41, label: "cup", score: 0.8, box: NRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        let a = tracker.update(detections: [p], timestamp: 0)
        let b = tracker.update(detections: [p, c], timestamp: 0.03)
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(b.count, 2)
        XCTAssertEqual(b.first { $0.classIndex == -1 }?.id, a[0].id)
    }
}
