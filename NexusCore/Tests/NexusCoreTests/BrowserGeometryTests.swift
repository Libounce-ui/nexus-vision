import XCTest
@testable import NexusCore

/// v0.5 navigateur — géométrie et transformation des fenêtres web flottantes.
final class BrowserGeometryTests: XCTestCase {

    private func window(scale: Double = 1, tiltX: Double = 0, tiltY: Double = 0) -> BrowserWindowTransform {
        BrowserWindowTransform(center: NPoint(x: 500, y: 400), size: NSize(width: 600, height: 500),
                               scale: scale, tiltX: tiltX, tiltY: tiltY)
    }

    private func assertClose(_ a: NPoint?, _ b: NPoint, accuracy: Double = 1e-6, file: StaticString = #filePath, line: UInt = #line) {
        guard let a else { return XCTFail("point nil", file: file, line: line) }
        XCTAssertEqual(a.x, b.x, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: accuracy, file: file, line: line)
    }

    // MARK: Projection

    func testFlatWindowIsATranslation() {
        let t = window()
        XCTAssertTrue(t.isFlat)
        assertClose(t.frameOrigin, NPoint(x: 200, y: 150))
        assertClose(t.project(NPoint(x: 0, y: 0)), NPoint(x: 200, y: 150))
        assertClose(t.project(NPoint(x: 600, y: 500)), NPoint(x: 800, y: 650))
        assertClose(t.project(NPoint(x: 300, y: 250)), NPoint(x: 500, y: 400))
    }

    func testScaleKeepsTheCenter() {
        let t = window(scale: 0.5)
        assertClose(t.project(NPoint(x: 300, y: 250)), NPoint(x: 500, y: 400))
        assertClose(t.project(NPoint(x: 0, y: 0)), NPoint(x: 350, y: 275))
        assertClose(t.project(NPoint(x: 600, y: 500)), NPoint(x: 650, y: 525))
    }

    func testUnprojectInvertsProject() {
        let cases: [(Double, Double, Double)] = [(1, 0, 0), (0.7, 20, 0), (1.3, 0, -25), (1, 35, 35), (0.5, -35, 12)]
        let locals = [NPoint(x: 0, y: 0), NPoint(x: 600, y: 0), NPoint(x: 123, y: 456), NPoint(x: 600, y: 500),
                      NPoint(x: 300, y: 26)]
        for (s, ax, ay) in cases {
            let t = window(scale: s, tiltX: ax, tiltY: ay)
            for p in locals {
                guard let screen = t.project(p) else { XCTFail("projection impossible"); continue }
                assertClose(t.unproject(screen), p, accuracy: 1e-6)
            }
        }
    }

    func testTiltXPositiveMakesTheTopRecede() {
        let t = window(tiltX: 25)
        let c = t.screenCorners
        let topWidth = c[1].x - c[0].x
        let bottomWidth = c[2].x - c[3].x
        XCTAssertLessThan(topWidth, bottomWidth, "le haut s'éloigne : il paraît plus étroit")
        XCTAssertGreaterThan(c[0].y, 150, "le haut se rapproche du centre en hauteur")
    }

    func testTiltYPositiveMakesTheRightEdgeRecede() {
        let t = window(tiltY: 25)
        let c = t.screenCorners
        let leftHeight = c[3].y - c[0].y
        let rightHeight = c[2].y - c[1].y
        XCTAssertLessThan(rightHeight, leftHeight, "le bord droit s'éloigne : il paraît plus court")
    }

    func testWholeFrameStaysInFrontOfTheEyeAtMaximumTilt() {
        for s in [0.5, 1.0, 1.6] {
            for ax in [-35.0, 35.0] {
                for ay in [-35.0, 35.0] {
                    let t = BrowserWindowTransform(center: NPoint(x: 600, y: 500), size: NSize(width: 1400, height: 1200),
                                                   scale: s, tiltX: ax, tiltY: ay)
                    for p in [NPoint(x: 0, y: 0), NPoint(x: 1400, y: 0), NPoint(x: 1400, y: 1200), NPoint(x: 0, y: 1200)] {
                        XCTAssertGreaterThan(t.frameHomography.w(p), 0.6)
                    }
                }
            }
        }
    }

    /// Le rendu de l'app = `projectionEffect(tiltHomography)` puis `scaleEffect(scale)` autour du centre :
    /// il doit tomber exactement sur `project`, sinon les mains viseraient à côté de ce qui est dessiné.
    func testRenderedCompositionMatchesProjection() {
        for (s, ax, ay) in [(1.0, 0.0, 0.0), (0.6, 18.0, -9.0), (1.4, -30.0, 30.0)] {
            let t = window(scale: s, tiltX: ax, tiltY: ay)
            let half = NPoint(x: t.size.width / 2, y: t.size.height / 2)
            for p in [NPoint(x: 10, y: 20), NPoint(x: 590, y: 480), NPoint(x: 300, y: 250)] {
                guard let tilted = t.tiltHomography.apply(p) else { XCTFail("projection impossible"); continue }
                let rendered = NPoint(x: t.center.x + s * (tilted.x - half.x), y: t.center.y + s * (tilted.y - half.y))
                assertClose(t.project(p), rendered, accuracy: 1e-6)
            }
        }
    }

    /// Les 16 coefficients `CATransform3D` (vecteur ligne, z = 0) donnent la même projection que l'homographie.
    func testTransform3DComponentsMatchHomography() {
        let h = window(scale: 0.9, tiltX: 12, tiltY: -20).tiltHomography
        let m = h.transform3DComponents
        XCTAssertEqual(m.count, 16)
        let p = NPoint(x: 77, y: 311)
        // [x y 0 1] · M
        let X = p.x * m[0] + p.y * m[4] + m[12]
        let Y = p.x * m[1] + p.y * m[5] + m[13]
        let W = p.x * m[3] + p.y * m[7] + m[15]
        assertClose(NPoint(x: X / W, y: Y / W), h.apply(p)!, accuracy: 1e-9)
        XCTAssertEqual(m[10], 1)
    }

    func testHomographyInverse() {
        let h = window(scale: 1.2, tiltX: -15, tiltY: 22).frameHomography
        guard let inv = h.inverted() else { return XCTFail("inverse") }
        let p = NPoint(x: 140, y: 380)
        assertClose(inv.apply(h.apply(p)!), p, accuracy: 1e-6)
        XCTAssertNil(BrowserHomography([1, 2, 0, 2, 4, 0, 0, 0, 1]).inverted(), "matrice singulière")
    }

    // MARK: Zones

    func testChromeLayoutFitsAndDoesNotOverlap() {
        for width in [320.0, 439.0, 440.0, 600.0, 1400.0] {
            let controls = BrowserChromeLayout.controls(width: width)
            XCTAssertEqual(controls.filter { $0.kind == .address }.count, 1)
            XCTAssertEqual(controls.contains { $0.kind == .forward }, width >= BrowserChromeLayout.compactWidth)
            for c in controls {
                XCTAssertGreaterThanOrEqual(c.rect.minX, 0)
                XCTAssertLessThanOrEqual(c.rect.maxX, width + 1e-9)
                XCTAssertLessThanOrEqual(c.rect.maxY, BrowserChromeLayout.titleBarHeight)
                XCTAssertGreaterThanOrEqual(c.rect.height, 40, "cible d'au moins 40 points")
            }
            for i in controls.indices {
                for j in controls.indices where j > i {
                    XCTAssertNil(controls[i].rect.intersection(controls[j].rect), "\(controls[i].kind) / \(controls[j].kind)")
                }
            }
        }
    }

    func testHitTestRegions() {
        let t = window()
        // Bouton fermer : cadre (6…46, 6…46) → écran (206…246, 156…196).
        XCTAssertEqual(t.hitTest(NPoint(x: 226, y: 176)), .control(.close))
        XCTAssertEqual(t.hitTest(NPoint(x: 500, y: 176)), .control(.address))
        XCTAssertEqual(t.hitTest(NPoint(x: 776, y: 176)), .control(.customize))
        XCTAssertEqual(t.hitTest(NPoint(x: 500, y: 153)), .titleBar)
        XCTAssertEqual(t.hitTest(NPoint(x: 500, y: 400)), .content(NPoint(x: 300, y: 198)))
        XCTAssertEqual(t.hitTest(NPoint(x: 790, y: 640)), .resizeHandle)
        XCTAssertNil(t.hitTest(NPoint(x: 195, y: 400)))
        XCTAssertEqual(t.hitTest(NPoint(x: 195, y: 400), margin: 14), .edge)
        XCTAssertNil(t.hitTest(NPoint(x: 100, y: 400), margin: 14))
        XCTAssertTrue(BrowserHitRegion.titleBar.isGrabArea)
        XCTAssertFalse(BrowserHitRegion.content(.zero).isGrabArea)
    }

    func testHitTestFollowsTheTiltedShape() {
        // Très incliné : le coin haut-droit recule ; un point juste dans le rectangle à plat peut être dehors.
        let t = window(tiltY: 35)
        let corners = t.screenCorners
        XCTAssertNotNil(t.hitTest(NPoint(x: 500, y: 400)))
        // Juste à l'intérieur du coin haut-droit projeté.
        let inside = NPoint(x: corners[1].x - 3, y: corners[1].y + 60)
        XCTAssertNotNil(t.hitTest(inside))
        // Le coin haut-droit du rectangle à plat est maintenant hors de la fenêtre.
        XCTAssertNil(t.hitTest(NPoint(x: 799, y: 151)))
    }

    // MARK: Bornes

    func testSanitizedClampsEverything() {
        let t = BrowserWindowTransform(center: NPoint(x: .nan, y: 3), size: NSize(width: 10, height: 99_999),
                                       scale: 9, tiltX: -90, tiltY: .infinity, opacity: 0).sanitized()
        XCTAssertEqual(t.center.x, 0)
        XCTAssertEqual(t.size.width, BrowserWindowTransform.minWidth)
        XCTAssertEqual(t.size.height, BrowserWindowTransform.maxHeight)
        XCTAssertEqual(t.scale, BrowserWindowTransform.maxScale)
        XCTAssertEqual(t.tiltX, -BrowserWindowTransform.maxTilt)
        XCTAssertEqual(t.tiltY, 0, "valeur non finie → neutre")
        XCTAssertEqual(t.opacity, BrowserWindowTransform.minOpacity)
    }

    func testKeepingReachablePullsTheWindowBack() {
        let viewport = NSize(width: 1000, height: 800)
        var t = window()
        t.center = NPoint(x: 3000, y: -900)
        let r = t.keepingReachable(in: viewport)
        let b = r.screenBounds
        XCTAssertLessThan(b.minX, viewport.width - 89)
        XCTAssertGreaterThanOrEqual(b.minY, -1e-6, "la barre de titre reste dans l'écran")
        // Une fenêtre déjà visible ne bouge pas.
        XCTAssertEqual(window().keepingReachable(in: viewport).center, window().center)
    }

    func testCenteredWindowFitsTheViewport() {
        let t = BrowserWindowTransform.centered(in: NSize(width: 390, height: 844), size: NSize(width: 620, height: 720))
        XCTAssertEqual(t.center, NPoint(x: 195, y: 422))
        XCTAssertLessThanOrEqual(t.size.width, 390 * 0.92 + 1e-9)
        XCTAssertGreaterThanOrEqual(t.size.width, BrowserWindowTransform.minWidth)
    }
}
