import XCTest
@testable import NexusCore

final class DetectionTests: XCTestCase {
    private let rowLength = 85

    private func emptyTensor(anchors: Int) -> [Float] {
        [Float](repeating: 0, count: anchors * rowLength)
    }

    /// Écrit une ancre : boîte (cx, cy, w, h) en pixels de l'entrée 640, objectness, une classe et sa probabilité.
    private func put(_ t: inout [Float], anchor: Int, cx: Float, cy: Float, w: Float, h: Float,
                     objectness: Float, classIndex: Int, prob: Float) {
        let o = anchor * rowLength
        t[o] = cx
        t[o + 1] = cy
        t[o + 2] = w
        t[o + 3] = h
        t[o + 4] = objectness
        t[o + 5 + classIndex] = prob
    }

    // MARK: COCO

    func testCocoLabelsMatchYOLOXOrder() {
        XCTAssertEqual(COCO.labels.count, 80)
        XCTAssertEqual(Set(COCO.labels).count, 80)
        XCTAssertEqual(COCO.labels[COCO.personIndex], "person")
        XCTAssertEqual(COCO.labels[1], "bicycle")
        XCTAssertEqual(COCO.labels[39], "bottle")
        XCTAssertEqual(COCO.labels[41], "cup")
        XCTAssertEqual(COCO.labels[57], "couch")
        XCTAssertEqual(COCO.labels[62], "tv")
        XCTAssertEqual(COCO.labels[64], "mouse")
        XCTAssertEqual(COCO.labels[67], "cell phone")
        XCTAssertEqual(COCO.labels[79], "toothbrush")
        XCTAssertEqual(COCO.index(of: "cell_phone"), 67)
        XCTAssertEqual(COCO.index(of: "Cell Phone"), 67)
        XCTAssertNil(COCO.index(of: "wood"))
        XCTAssertTrue(COCO.isLabel("hot dog"))
        XCTAssertFalse(COCO.isLabel("mug"))
    }

    // MARK: Décodeur

    /// Image 1280×720 → r = min(640/1280, 640/720) = 0,5 ; image réduite 640×360 en haut à gauche.
    private let imageSize = NSize(width: 1280, height: 720)
    private let scale = 0.5

    private func syntheticTensor() -> [Float] {
        var t = emptyTensor(anchors: 8)
        // Objet 1 : tasse, score 0,9 × 0,9 = 0,81.
        put(&t, anchor: 0, cx: 320, cy: 180, w: 100, h: 200, objectness: 0.9, classIndex: 41, prob: 0.9)
        // Doublon de la tasse (décalé de 5 px), score 0,72 → supprimé par la NMS.
        put(&t, anchor: 1, cx: 325, cy: 182, w: 100, h: 200, objectness: 0.8, classIndex: 41, prob: 0.9)
        // Même boîte vue comme « bouteille », score 0,45 → retirée par la suppression entre classes (IoU > 0,9).
        put(&t, anchor: 2, cx: 320, cy: 180, w: 100, h: 200, objectness: 0.9, classIndex: 39, prob: 0.5)
        // Objet 2 : souris, score 0,7 × 0,8 = 0,56.
        put(&t, anchor: 3, cx: 100, cy: 300, w: 40, h: 30, objectness: 0.7, classIndex: 64, prob: 0.8)
        // Sous le seuil (0,25), classe faible (0,18), objectness faible (0,2).
        put(&t, anchor: 4, cx: 500, cy: 100, w: 50, h: 50, objectness: 0.5, classIndex: 0, prob: 0.5)
        put(&t, anchor: 5, cx: 500, cy: 250, w: 50, h: 50, objectness: 0.9, classIndex: 56, prob: 0.2)
        put(&t, anchor: 6, cx: 200, cy: 100, w: 50, h: 50, objectness: 0.2, classIndex: 13, prob: 1.0)
        // Ancre 7 : zéros.
        return t
    }

    func testDecodeTwoObjectsWithDuplicatesAndLetterbox() {
        let decoder = YOLOXDecoder()
        let result = decoder.decode(syntheticTensor(), numAnchors: 8, scale: scale, imageSize: imageSize)
        XCTAssertEqual(result.map(\.label), ["cup", "mouse"], "\(result)")
        guard result.count == 2 else { return }

        let cup = result[0]
        XCTAssertEqual(cup.classIndex, 41)
        XCTAssertEqual(cup.score, 0.81, accuracy: 1e-5)
        // Coins en pixels 640 : (270, 80)–(370, 280) → /0,5 → (540, 160)–(740, 560) → /1280, /720.
        XCTAssertEqual(cup.box.x, 540.0 / 1280.0, accuracy: 1e-6)
        XCTAssertEqual(cup.box.y, 160.0 / 720.0, accuracy: 1e-6)
        XCTAssertEqual(cup.box.width, 200.0 / 1280.0, accuracy: 1e-6)
        XCTAssertEqual(cup.box.height, 400.0 / 720.0, accuracy: 1e-6)

        let mouse = result[1]
        XCTAssertEqual(mouse.classIndex, 64)
        XCTAssertEqual(mouse.score, 0.56, accuracy: 1e-5)
        XCTAssertEqual(mouse.box.x, 160.0 / 1280.0, accuracy: 1e-6)
        XCTAssertEqual(mouse.box.y, 570.0 / 720.0, accuracy: 1e-6)
        XCTAssertEqual(mouse.box.width, 80.0 / 1280.0, accuracy: 1e-6)
        XCTAssertEqual(mouse.box.height, 60.0 / 720.0, accuracy: 1e-6)
    }

    func testCrossClassSuppressionCanBeDisabled() {
        var decoder = YOLOXDecoder()
        decoder.crossClassIoU = nil
        let result = decoder.decode(syntheticTensor(), numAnchors: 8, scale: scale, imageSize: imageSize)
        XCTAssertEqual(result.map(\.label), ["cup", "mouse", "bottle"], "NMS par classe seule")
        XCTAssertEqual(result.last?.score ?? 0, 0.45, accuracy: 1e-5)
    }

    func testScoreThreshold() {
        let strict = YOLOXDecoder(scoreThreshold: 0.6)
        XCTAssertEqual(strict.decode(syntheticTensor(), numAnchors: 8, scale: scale, imageSize: imageSize).map(\.label), ["cup"])
        let none = YOLOXDecoder(scoreThreshold: 0.95)
        XCTAssertTrue(none.decode(syntheticTensor(), numAnchors: 8, scale: scale, imageSize: imageSize).isEmpty)
    }

    func testBoxesAreClampedToImage() {
        var t = emptyTensor(anchors: 1)
        // Déborde à droite (650 px → 1300 > 1280) et en bas (370 px → 740 > 720).
        put(&t, anchor: 0, cx: 630, cy: 350, w: 40, h: 40, objectness: 0.9, classIndex: 73, prob: 0.9)
        let result = YOLOXDecoder().decode(t, numAnchors: 1, scale: scale, imageSize: imageSize)
        XCTAssertEqual(result.count, 1)
        guard let box = result.first?.box else { return }
        XCTAssertEqual(box.minX, 1220.0 / 1280.0, accuracy: 1e-6)
        XCTAssertEqual(box.maxX, 1, accuracy: 1e-9)
        XCTAssertEqual(box.maxY, 1, accuracy: 1e-9)
        XCTAssertEqual(result.first?.label, "book")
    }

    func testBufferAndArrayVariantsAgreeAndShortTensorIsSafe() {
        let t = syntheticTensor()
        let decoder = YOLOXDecoder()
        let fromArray = decoder.decode(t, numAnchors: 8, scale: scale, imageSize: imageSize)
        let fromBuffer = t.withUnsafeBufferPointer { decoder.decode($0, numAnchors: 8, scale: scale, imageSize: imageSize) }
        XCTAssertEqual(fromArray, fromBuffer)
        // Plus d'ancres annoncées que présentes : pas de lecture hors tampon.
        XCTAssertEqual(decoder.decode(t, numAnchors: 8400, scale: scale, imageSize: imageSize), fromArray)
        // Entrées invalides.
        XCTAssertTrue(decoder.decode(t, numAnchors: 8, scale: 0, imageSize: imageSize).isEmpty)
        XCTAssertTrue(decoder.decode(t, numAnchors: 8, scale: scale, imageSize: .zero).isEmpty)
        XCTAssertTrue(decoder.decode([], numAnchors: 8, scale: scale, imageSize: imageSize).isEmpty)
    }

    func testNMSIsPerClassSortedAndCapped() {
        let a = Detection(classIndex: 41, label: "cup", score: 0.9, box: NRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        let b = Detection(classIndex: 41, label: "cup", score: 0.7, box: NRect(x: 0.11, y: 0.1, width: 0.2, height: 0.2))
        let c = Detection(classIndex: 39, label: "bottle", score: 0.8, box: NRect(x: 0.11, y: 0.1, width: 0.2, height: 0.2))
        let d = Detection(classIndex: 41, label: "cup", score: 0.6, box: NRect(x: 0.6, y: 0.6, width: 0.2, height: 0.2))
        let kept = YOLOXDecoder.nms([b, d, c, a], iouThreshold: 0.45, maxDetections: 40)
        XCTAssertEqual(kept, [a, c, d], "b supprimée (même classe que a), c gardée (autre classe)")
        XCTAssertEqual(YOLOXDecoder.nms([b, d, c, a], iouThreshold: 0.45, maxDetections: 1), [a])
        XCTAssertTrue(YOLOXDecoder.nms([], iouThreshold: 0.45, maxDetections: 10).isEmpty)
        XCTAssertEqual(YOLOXDecoder.suppressAcrossClasses([a, c, d], iouThreshold: 0.5), [a, d])
    }
}
