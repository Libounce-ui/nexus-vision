import XCTest
@testable import NexusCore

final class GeometryTests: XCTestCase {

    private func assertClose(_ a: NPoint, _ b: NPoint, accuracy: Double = 1e-9, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: accuracy, "x", file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: accuracy, "y", file: file, line: line)
    }

    // MARK: NPoint / NRect

    func testPointArithmetic() {
        let a = NPoint(x: 1, y: 2), b = NPoint(x: 4, y: 6)
        XCTAssertEqual(a.distance(to: b), 5, accuracy: 1e-12)
        XCTAssertEqual(a + b, NPoint(x: 5, y: 8))
        XCTAssertEqual(b - a, NPoint(x: 3, y: 4))
        XCTAssertEqual(a * 2, NPoint(x: 2, y: 4))
        XCTAssertEqual(NPoint.midpoint(a, b), NPoint(x: 2.5, y: 4))
        XCTAssertEqual(NPoint.zero, NPoint(x: 0, y: 0))
    }

    func testRectFromCornersIsNormalized() {
        let r = NRect(corner: NPoint(x: 0.8, y: 0.9), corner: NPoint(x: 0.2, y: 0.1))
        XCTAssertEqual(r.x, 0.2, accuracy: 1e-12)
        XCTAssertEqual(r.y, 0.1, accuracy: 1e-12)
        XCTAssertEqual(r.width, 0.6, accuracy: 1e-12)
        XCTAssertEqual(r.height, 0.8, accuracy: 1e-12)
        assertClose(r.center, NPoint(x: 0.5, y: 0.5))
        XCTAssertTrue(r.contains(NPoint(x: 0.2, y: 0.1)))   // bord inclus
        XCTAssertFalse(r.contains(NPoint(x: 0.1, y: 0.5)))
    }

    func testRectCenterInit() {
        let r = NRect(center: NPoint(x: 0.5, y: 0.5), width: 0.2, height: 0.4)
        XCTAssertEqual(r.minX, 0.4, accuracy: 1e-12)
        XCTAssertEqual(r.maxY, 0.7, accuracy: 1e-12)
        XCTAssertEqual(r.area, 0.08, accuracy: 1e-12)
    }

    func testIntersectionAndIoU() {
        let a = NRect(x: 0, y: 0, width: 0.5, height: 0.5)
        let b = NRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let inter = a.intersection(b)
        XCTAssertNotNil(inter)
        XCTAssertEqual(inter?.area ?? 0, 0.0625, accuracy: 1e-12)
        // union = 0.25 + 0.25 − 0.0625 = 0.4375
        XCTAssertEqual(a.iou(b), 0.0625 / 0.4375, accuracy: 1e-12)
        XCTAssertEqual(a.iou(a), 1, accuracy: 1e-12)

        let far = NRect(x: 0.6, y: 0.6, width: 0.1, height: 0.1)
        XCTAssertNil(a.intersection(far))
        XCTAssertEqual(a.iou(far), 0)

        // Bords qui se touchent seulement : intersection vide.
        let touching = NRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        XCTAssertNil(a.intersection(touching))
        XCTAssertEqual(a.iou(touching), 0)

        // Rectangle de taille nulle : pas de division par zéro.
        XCTAssertEqual(NRect.zero.iou(NRect.zero), 0)
    }

    func testClampAndInset() {
        let r = NRect(x: -0.2, y: 0.5, width: 0.5, height: 0.8).clampedToUnit()
        XCTAssertEqual(r.x, 0, accuracy: 1e-12)
        XCTAssertEqual(r.y, 0.5, accuracy: 1e-12)
        XCTAssertEqual(r.width, 0.3, accuracy: 1e-12)
        XCTAssertEqual(r.height, 0.5, accuracy: 1e-12)
        let outside = NRect(x: 1.5, y: 1.5, width: 0.2, height: 0.2).clampedToUnit()
        XCTAssertEqual(outside.area, 0)

        let inset = NRect(x: 0, y: 0, width: 1, height: 1).insetBy(dx: 0.1, dy: 0.2)
        XCTAssertEqual(inset.x, 0.1, accuracy: 1e-12)
        XCTAssertEqual(inset.y, 0.2, accuracy: 1e-12)
        XCTAssertEqual(inset.width, 0.8, accuracy: 1e-12)
        XCTAssertEqual(inset.height, 0.6, accuracy: 1e-12)
        let collapsed = NRect(x: 0, y: 0, width: 0.1, height: 0.1).insetBy(dx: 1, dy: 1)
        XCTAssertEqual(collapsed.width, 0)
        assertClose(collapsed.center, NPoint(x: 0.05, y: 0.05))
        let grown = NRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2).insetBy(dx: -0.1, dy: -0.1)
        XCTAssertEqual(grown.width, 0.4, accuracy: 1e-12)
    }

    // MARK: AspectFillMapper

    func testAspectFillPortraitPhone() {
        // iPhone 12 en portrait : image 720×1280, vue 390×844 points.
        let m = AspectFillMapper(imageSize: NSize(width: 720, height: 1280), viewSize: NSize(width: 390, height: 844))
        XCTAssertEqual(m.scale, 844.0 / 1280.0, accuracy: 1e-12)
        // Le centre de l'image est au centre de la vue.
        assertClose(m.viewPoint(fromNormalized: NPoint(x: 0.5, y: 0.5)), NPoint(x: 195, y: 422))
        // La hauteur remplit exactement la vue, la largeur déborde des deux côtés (bandes rognées).
        assertClose(m.viewPoint(fromNormalized: NPoint(x: 0.5, y: 0)), NPoint(x: 195, y: 0))
        assertClose(m.viewPoint(fromNormalized: NPoint(x: 0.5, y: 1)), NPoint(x: 195, y: 844))
        let left = m.viewPoint(fromNormalized: NPoint(x: 0, y: 0.5))
        XCTAssertLessThan(left.x, 0)
        let displayedWidth = 720 * m.scale
        let crop = (displayedWidth - 390) / 2 / displayedWidth
        XCTAssertEqual(m.normalized(fromViewPoint: NPoint(x: 0, y: 0)).x, crop, accuracy: 1e-12)
        XCTAssertEqual(m.visibleNormalizedRect.minX, crop, accuracy: 1e-12)
        XCTAssertEqual(m.visibleNormalizedRect.maxX, 1 - crop, accuracy: 1e-12)
        XCTAssertEqual(m.visibleNormalizedRect.minY, 0, accuracy: 1e-12)
    }

    func testAspectFillRoundTripPortraitLandscapeAndBands() {
        let cases: [(NSize, NSize)] = [
            (NSize(width: 720, height: 1280), NSize(width: 390, height: 844)),    // portrait iPhone
            (NSize(width: 1280, height: 720), NSize(width: 844, height: 390)),    // paysage iPhone
            (NSize(width: 720, height: 1280), NSize(width: 834, height: 1210)),   // portrait iPad 11"
            (NSize(width: 1280, height: 720), NSize(width: 1210, height: 834)),   // paysage iPad 11"
            (NSize(width: 720, height: 1280), NSize(width: 1210, height: 834)),   // image portrait dans vue paysage : grosses bandes rognées
            (NSize(width: 640, height: 480), NSize(width: 320, height: 240)),     // même rapport : aucun rognage
        ]
        let points = [NPoint(x: 0, y: 0), NPoint(x: 1, y: 1), NPoint(x: 0.25, y: 0.75), NPoint(x: 0.5, y: 0.5),
                      NPoint(x: -0.1, y: 1.2), NPoint(x: 0.9, y: 0.05)]
        for (image, view) in cases {
            let m = AspectFillMapper(imageSize: image, viewSize: view)
            // Aspect-fill : l'image couvre toute la vue.
            XCTAssertGreaterThanOrEqual(image.width * m.scale, view.width - 1e-9)
            XCTAssertGreaterThanOrEqual(image.height * m.scale, view.height - 1e-9)
            for p in points {
                let back = m.normalized(fromViewPoint: m.viewPoint(fromNormalized: p))
                assertClose(back, p, accuracy: 1e-9)
            }
            // Coins de la vue → toujours dans [0,1].
            for corner in [NPoint(x: 0, y: 0), NPoint(x: view.width, y: view.height)] {
                let n = m.normalized(fromViewPoint: corner)
                XCTAssertTrue((-1e-9...1 + 1e-9).contains(n.x) && (-1e-9...1 + 1e-9).contains(n.y), "\(image) \(view) \(n)")
            }
            // Rectangles.
            let r = NRect(x: 0.2, y: 0.3, width: 0.4, height: 0.25)
            let vr = m.viewRect(fromNormalized: r)
            let back = m.normalized(fromViewRect: vr)
            XCTAssertEqual(back.x, r.x, accuracy: 1e-9)
            XCTAssertEqual(back.y, r.y, accuracy: 1e-9)
            XCTAssertEqual(back.width, r.width, accuracy: 1e-9)
            XCTAssertEqual(back.height, r.height, accuracy: 1e-9)
            XCTAssertEqual(vr.width / vr.height, (r.width * image.width) / (r.height * image.height), accuracy: 1e-9)
        }
    }

    func testAspectFillSameRatioIsPlainScaling() {
        let m = AspectFillMapper(imageSize: NSize(width: 640, height: 480), viewSize: NSize(width: 320, height: 240))
        XCTAssertEqual(m.scale, 0.5, accuracy: 1e-12)
        assertClose(m.viewPoint(fromNormalized: NPoint(x: 1, y: 1)), NPoint(x: 320, y: 240))
        assertClose(m.normalized(fromViewPoint: NPoint(x: 80, y: 60)), NPoint(x: 0.25, y: 0.25))
    }

    func testAspectFillDegenerateSizesDoNotCrash() {
        let m = AspectFillMapper(imageSize: NSize(width: 0, height: 0), viewSize: NSize(width: 390, height: 844))
        XCTAssertEqual(m.scale, 1)
        let p = m.normalized(fromViewPoint: NPoint(x: 10, y: 10))
        XCTAssertTrue(p.x.isFinite && p.y.isFinite)
    }
}
