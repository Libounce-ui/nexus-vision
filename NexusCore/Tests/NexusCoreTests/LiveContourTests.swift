import XCTest
@testable import NexusCore

// v0.5, lot « contour » : mouvement image à image (flux optique épars), contour vivant (images clés asynchrones,
// prédiction, fondu, politique de segmentation, recalage) et compteurs de segmentation.
// Les cas de flux optique ont été vérifiés au préalable sur un portage Python fidèle de l'algorithme
// (erreur max ≤ 0,06 px sur ces quatre mouvements).

/// Bruit de valeurs lissé, déterministe (texture de test continue : l'image déformée est exacte).
private struct ValueNoise {
    let spacing: Double
    let gw: Int
    let gh: Int
    let values: [Double]

    init(seed: UInt64, width: Int, height: Int, spacing: Int) {
        var s = seed
        self.spacing = Double(spacing)
        gw = width / spacing + 3
        gh = height / spacing + 3
        var v: [Double] = []
        for _ in 0..<(gw * gh) {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            v.append(Double(s >> 11) / Double(UInt64(1) << 53) * 255)
        }
        values = v
    }

    func callAsFunction(_ x: Double, _ y: Double) -> Double {
        let gx = min(max(x / spacing + 1, 0), Double(gw) - 1.001)
        let gy = min(max(y / spacing + 1, 0), Double(gh) - 1.001)
        let x0 = Int(gx), y0 = Int(gy)
        var fx = gx - Double(x0), fy = gy - Double(y0)
        fx = fx * fx * (3 - 2 * fx)
        fy = fy * fy * (3 - 2 * fy)
        let a = values[y0 * gw + x0] + (values[y0 * gw + x0 + 1] - values[y0 * gw + x0]) * fx
        let b = values[(y0 + 1) * gw + x0] + (values[(y0 + 1) * gw + x0 + 1] - values[(y0 + 1) * gw + x0]) * fx
        return a + (b - a) * fy
    }
}

/// Scène 120 × 120 : disque texturé (rayon 30, centre (60, 60)) déplacé par `motion` sur un fond texturé fixe.
private enum FlowScene {
    static let size = 120
    static let background = ValueNoise(seed: 7, width: size, height: size, spacing: 3)
    static let object = ValueNoise(seed: 11, width: size, height: size, spacing: 3)

    static func render(_ motion: Affine2D) -> GrayImage {
        let inverse = motion.inverse ?? .identity
        var pixels: [Float] = []
        pixels.reserveCapacity(size * size)
        for y in 0..<size {
            for x in 0..<size {
                let u = inverse.apply(NPoint(x: Double(x), y: Double(y)))
                let inside = u.distance(to: NPoint(x: 60, y: 60)) < 30
                pixels.append(Float(inside ? object(u.x, u.y) : background(Double(x), Double(y))))
            }
        }
        return GrayImage(width: size, height: size, pixels: pixels)
    }

    /// Chaîne complète de `LiveContourEngine` : masque, coins, translation grossière, LK, similarité.
    static func estimate(_ motion: Affine2D) -> (fit: MotionFit.Result, features: Int)? {
        let a = FlowPyramid(render(.identity), levels: 3)
        let b = FlowPyramid(render(motion), levels: 3)
        let polygon = (0..<32).map { k -> NPoint in
            let t = 2 * Double.pi * Double(k) / 32
            return NPoint(x: 60 + 24 * cos(t), y: 60 + 24 * sin(t))
        }
        let mask = PolygonMask.rasterize(polygon, width: size, height: size)
        let features = SparseFlow.goodFeatures(a.base, gradX: a.gradX[0], gradY: a.gradY[0], mask: mask,
                                               maxCount: 48, cell: 10, border: 7)
        let top = a.levels.count - 1
        let scale = Double(1 << top)
        var points: [NPoint] = []
        for y in stride(from: 0, to: size, by: 1 << top) {
            for x in stride(from: 0, to: size, by: 1 << top) where mask[y * size + x] {
                points.append(NPoint(x: (Double(x) + 0.5) / scale - 0.5, y: (Double(y) + 0.5) / scale - 0.5))
            }
        }
        guard let shift = SparseFlow.coarseShift(prev: a.levels[top], next: b.levels[top], points: points,
                                                 center: .zero, radius: 6) else { return nil }
        let guess = NPoint(x: shift.x * scale, y: shift.y * scale)
        let tracked = SparseFlow.track(features, guesses: [NPoint](repeating: guess, count: features.count),
                                       from: a, to: b)
        let pairs = tracked.compactMap { $0 }
        guard let fit = MotionFit.similarity(from: pairs.map(\.start), to: pairs.map(\.end)) else { return nil }
        return (fit, features.count)
    }
}

private func maxError(_ x: Affine2D, _ y: Affine2D, points: [NPoint]) -> Double {
    points.map { x.apply($0).distance(to: y.apply($0)) }.max() ?? .infinity
}

private func circle(center: NPoint, radius: Double, count: Int = 64) -> [NPoint] {
    (0..<count).map { k in
        let t = 2 * Double.pi * Double(k) / Double(count)
        return NPoint(x: center.x + radius * cos(t), y: center.y + radius * sin(t))
    }
}

private func square(_ r: NRect) -> [NPoint] {
    [NPoint(x: r.minX, y: r.minY), NPoint(x: r.maxX, y: r.minY), NPoint(x: r.maxX, y: r.maxY),
     NPoint(x: r.minX, y: r.maxY)]
}

final class LiveContourTests: XCTestCase {

    // MARK: Transformations

    func testAffineSimilarityWithAspectDecomposes() {
        let aspect = 16.0 / 9.0
        let center = NPoint(x: 0.5, y: 0.4)
        let t = Affine2D.similarity(scale: 1.1, angle: 0.2, about: center, translation: NPoint(x: 0.1, y: -0.05),
                                    aspect: aspect)
        let moved = t.apply(center)
        XCTAssertEqual(moved.x, 0.6, accuracy: 1e-12)
        XCTAssertEqual(moved.y, 0.35, accuracy: 1e-12)
        let parts = t.decomposed(aspect: aspect)
        XCTAssertEqual(parts.scale, 1.1, accuracy: 1e-12)
        XCTAssertEqual(parts.angle, 0.2, accuracy: 1e-12)
        // Une rotation en repère isotrope conserve les distances en pixels (x × aspect).
        let p = NPoint(x: 0.7, y: 0.4)
        let q = t.apply(p)
        let d0 = (p.x - center.x) * aspect, d1x = (q.x - moved.x) * aspect, d1y = q.y - moved.y
        XCTAssertEqual((d1x * d1x + d1y * d1y).squareRoot(), 1.1 * abs(d0), accuracy: 1e-12)
    }

    func testAffineComposeInverseAndBoxMapping() {
        let s = Affine2D.similarity(scale: 0.9, angle: -0.3, about: NPoint(x: 0.2, y: 0.7),
                                    translation: NPoint(x: 0.05, y: 0.02))
        let m = Affine2D(a: 1.2, b: 0.1, c: -0.05, d: 0.8, tx: 0.1, ty: -0.2)
        let p = NPoint(x: 0.3, y: 0.6)
        let composed = s.then(m)
        let direct = m.apply(s.apply(p))
        XCTAssertEqual(composed.apply(p).x, direct.x, accuracy: 1e-12)
        XCTAssertEqual(composed.apply(p).y, direct.y, accuracy: 1e-12)
        guard let inv = composed.inverse else { return XCTFail("inversible") }
        let back = inv.apply(composed.apply(p))
        XCTAssertEqual(back.x, p.x, accuracy: 1e-12)
        XCTAssertEqual(back.y, p.y, accuracy: 1e-12)
        XCTAssertNil(Affine2D(a: 1, b: 2, c: 2, d: 4).inverse)

        let from = NRect(x: 0.1, y: 0.2, width: 0.2, height: 0.1)
        let to = NRect(x: 0.5, y: 0.5, width: 0.4, height: 0.3)
        let map = Affine2D.mapping(from: from, to: to)
        let box = Affine2D.boundingBox(map.apply(square(from)))
        XCTAssertEqual(box.minX, to.minX, accuracy: 1e-12)
        XCTAssertEqual(box.minY, to.minY, accuracy: 1e-12)
        XCTAssertEqual(box.maxX, to.maxX, accuracy: 1e-12)
        XCTAssertEqual(box.maxY, to.maxY, accuracy: 1e-12)
        XCTAssertEqual(Affine2D.boundingBox([]), .zero)
    }

    // MARK: Image et masque

    func testLuminanceFromBGRARegionAndBlocks() {
        let w = 40, h = 24, bytesPerRow = w * 4 + 16
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * h)
        for y in 0..<h {
            for x in 0..<w {
                let o = y * bytesPerRow + x * 4
                bytes[o] = UInt8(x * 5)          // B
                bytes[o + 1] = UInt8(y * 10)     // G
                bytes[o + 2] = 200               // R
                bytes[o + 3] = 255
            }
        }
        let image = bytes.withUnsafeBytes { raw in
            GrayImage.luminance(bgra: raw.baseAddress!, byteCount: raw.count, bytesPerRow: bytesPerRow,
                                imageWidth: w, imageHeight: h, x0: 4, y0: 2, regionWidth: 32, regionHeight: 20,
                                factor: 2)
        }
        guard let g = image else { return XCTFail("région lisible") }
        XCTAssertEqual(g.width, 16)
        XCTAssertEqual(g.height, 10)
        // Pixel (3, 1) : bloc x 10…11, y 4…5 → B moyen 52,5, G moyen 45.
        let expected = 0.114 * 52.5 + 0.587 * 45 + 0.299 * 200
        XCTAssertEqual(Double(g.value(3, 1)), expected, accuracy: 1e-3)
        // Région hors image : nil ; tampon trop court : nil.
        let outside = bytes.withUnsafeBytes { raw in
            GrayImage.luminance(bgra: raw.baseAddress!, byteCount: raw.count, bytesPerRow: bytesPerRow,
                                imageWidth: w, imageHeight: h, x0: 60, y0: 0, regionWidth: 32, regionHeight: 20,
                                factor: 1)
        }
        XCTAssertNil(outside)
        let short = bytes.withUnsafeBytes { raw in
            GrayImage.luminance(bgra: raw.baseAddress!, byteCount: 100, bytesPerRow: bytesPerRow,
                                imageWidth: w, imageHeight: h, x0: 0, y0: 0, regionWidth: 32, regionHeight: 20,
                                factor: 1)
        }
        XCTAssertNil(short)
    }

    func testPolygonMaskAndClear() {
        var mask = PolygonMask.rasterize(square(NRect(x: 2.5, y: 2.5, width: 5, height: 4)), width: 12, height: 10)
        XCTAssertEqual(mask.filter { $0 }.count, 5 * 4)       // centres 3…7 × 3…6
        XCTAssertTrue(mask[3 * 12 + 3])
        XCTAssertFalse(mask[2 * 12 + 3])
        PolygonMask.clear(&mask, width: 12, height: 10, minX: 3, minY: 3, maxX: 4, maxY: 6)
        XCTAssertEqual(mask.filter { $0 }.count, 3 * 4)
        XCTAssertEqual(PolygonMask.rasterize([], width: 4, height: 4).filter { $0 }.count, 0)
    }

    func testPyramidAndGradients() {
        let ramp = GrayImage(width: 64, height: 48, pixels: (0..<(64 * 48)).map { Float($0 % 64) * 2 })
        let pyramid = FlowPyramid(ramp, levels: 3)
        XCTAssertEqual(pyramid.levels.count, 3)
        XCTAssertEqual(pyramid.levels[2].width, 16)
        XCTAssertEqual(pyramid.levels[2].height, 12)
        XCTAssertEqual(Double(pyramid.gradX[0].value(10, 10)), 2, accuracy: 1e-6)
        XCTAssertEqual(Double(pyramid.gradY[0].value(10, 10)), 0, accuracy: 1e-6)
        XCTAssertEqual(Double(ramp.sample(10.25, 3)), 20.5, accuracy: 1e-5)
        // Un niveau de plus passerait sous 12 px de côté : arrêt.
        XCTAssertEqual(FlowPyramid(ramp, levels: 5).levels.count, 3)
    }

    // MARK: Flux optique

    func testSparseFlowRecoversObjectMotion() {
        let center = NPoint(x: 60, y: 60)
        let cases: [Affine2D] = [
            .similarity(scale: 1, angle: 0, about: center, translation: NPoint(x: 2.5, y: -1.5)),
            .similarity(scale: 1, angle: 0, about: center, translation: NPoint(x: 12, y: 8)),
            .similarity(scale: 0.95, angle: -0.08, about: center, translation: NPoint(x: -18, y: 5)),
            .similarity(scale: 1.08, angle: 0.1, about: center, translation: NPoint(x: 20, y: -14)),
        ]
        let probes = [NPoint(x: 40, y: 40), NPoint(x: 80, y: 40), NPoint(x: 40, y: 80), NPoint(x: 80, y: 80), center]
        for motion in cases {
            guard let result = FlowScene.estimate(motion) else { return XCTFail("mouvement estimé") }
            XCTAssertGreaterThanOrEqual(result.features, 12)
            XCTAssertGreaterThanOrEqual(result.fit.inliers, 10)
            XCTAssertLessThan(maxError(result.fit.transform, motion, points: probes), 0.3,
                              "mouvement \(motion)")
        }
    }

    func testFeaturesStayInsideMask() {
        let image = FlowScene.render(.identity)
        let g = image.gradients()
        let polygon = square(NRect(x: 30, y: 30, width: 40, height: 40))
        let mask = PolygonMask.rasterize(polygon, width: 120, height: 120)
        let features = SparseFlow.goodFeatures(image, gradX: g.x, gradY: g.y, mask: mask, maxCount: 20)
        XCTAssertFalse(features.isEmpty)
        XCTAssertLessThanOrEqual(features.count, 20)
        for p in features {
            XCTAssertTrue(mask[Int(p.y) * 120 + Int(p.x)])
        }
        // Image uniforme : aucun coin.
        let flat = GrayImage(width: 60, height: 60, fill: 128)
        let fg = flat.gradients()
        XCTAssertTrue(SparseFlow.goodFeatures(flat, gradX: fg.x, gradY: fg.y, mask: nil, maxCount: 10).isEmpty)
    }

    func testMotionFitRejectsOutliers() {
        let truth = Affine2D.similarity(scale: 1.05, angle: 0.07, about: NPoint(x: 50, y: 50),
                                        translation: NPoint(x: 3, y: -2))
        var from: [NPoint] = [], to: [NPoint] = []
        for k in 0..<20 {
            let p = NPoint(x: 20 + Double(k % 5) * 15, y: 20 + Double(k / 5) * 15)
            from.append(p)
            to.append(truth.apply(p))
        }
        for k in 0..<6 {        // fond immobile ou main : faux appariements
            let p = NPoint(x: 10 + Double(k) * 12, y: 90)
            from.append(p)
            to.append(NPoint(x: p.x + 9, y: p.y - 7))
        }
        guard let fit = MotionFit.similarity(from: from, to: to) else { return XCTFail("ajustement") }
        XCTAssertEqual(fit.inliers, 20)
        XCTAssertEqual(fit.total, 26)
        XCTAssertLessThan(maxError(fit.transform, truth, points: from), 1e-6)
        XCTAssertNil(MotionFit.similarity(from: [.zero, .zero], to: [.zero, .zero]))
        let shift = MotionFit.translation(from: [.zero, NPoint(x: 1, y: 1)], to: [NPoint(x: 2, y: 0), NPoint(x: 3, y: 1)])
        XCTAssertEqual(shift?.transform.tx ?? 0, 2, accuracy: 1e-12)
    }

    // MARK: Contour vivant

    /// Le contour d'une image passée (segmentation en retard) s'affiche directement à la position actuelle.
    func testLateKeyframeLandsOnCurrentPosition() {
        var tracker = LiveContourTracker()
        let box = NRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)
        tracker.setTarget(id: 1, box: box, contour: [], time: 0)
        XCTAssertEqual(tracker.keyframeNeed(), .missing)
        XCTAssertEqual(tracker.frame(at: 0, id: 1)?.contour, [])
        XCTAssertNil(tracker.frame(at: 0, id: 2))
        for k in 1...10 {
            tracker.ingest(motion: .translation(0.01, 0), quality: 1, time: 0.04 * Double(k))
        }
        // SAM a segmenté l'image t = 0,12 (l'objet était 0,03 plus à droite) ; résultat livré à t = 0,40.
        let atCapture = circle(center: NPoint(x: 0.53, y: 0.5), radius: 0.08)
        XCTAssertTrue(tracker.setKeyframe(contour: atCapture, time: 0.12))
        for k in 11...20 {
            tracker.ingest(motion: .translation(0.01, 0), quality: 1, time: 0.04 * Double(k))
        }
        guard let frame = tracker.frame(at: 0.04 * 20, id: 1) else { return XCTFail("contour") }
        XCTAssertEqual(frame.contour.count, tracker.config.pointCount)
        XCTAssertEqual(frame.box.center.x, 0.70, accuracy: 2e-3)
        XCTAssertEqual(frame.box.center.y, 0.50, accuracy: 2e-3)
        XCTAssertEqual(frame.box.width, 0.16, accuracy: 2e-3)
        XCTAssertFalse(frame.isPredicted)
        // L'objet a parcouru plus d'une demi-taille depuis l'image clé : nouvelle segmentation demandée.
        XCTAssertEqual(tracker.keyframeNeed(), .moved)
        XCTAssertEqual(tracker.keyframes, 1)
    }

    func testInterpolationAndClampedPrediction() {
        var tracker = LiveContourTracker()
        tracker.setTarget(id: 3, box: NRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2), contour: [], time: 0)
        for k in 1...10 {
            tracker.ingest(motion: .translation(0.01, 0), quality: 1, time: 0.04 * Double(k))
        }
        XCTAssertEqual(tracker.transform(at: 0.06)?.tx ?? 0, 0.015, accuracy: 1e-9)
        // Vitesse ≈ 0,25 / s : prédiction à + 50 ms, bornée à + 100 ms.
        XCTAssertEqual(tracker.transform(at: 0.45)?.tx ?? 0, 0.1125, accuracy: 1e-3)
        XCTAssertEqual(tracker.transform(at: 1.4)?.tx ?? 0, 0.125, accuracy: 1e-3)
        XCTAssertEqual(tracker.frame(at: 0.45)?.isPredicted, true)
        XCTAssertNil(tracker.frame(at: 0.95))   // plus d'image suivie depuis 0,5 s
        XCTAssertGreaterThan(tracker.speed, 1.0)
        // Mouvement inconnu (main devant) : la forme reste en place, la vitesse s'amortit.
        tracker.ingest(motion: nil, quality: 0, time: 0.44)
        XCTAssertEqual(tracker.transform(at: 0.44)?.tx ?? 0, 0.1, accuracy: 1e-12)
        XCTAssertEqual(tracker.framesHeld, 1)
    }

    func testCrossfadeHasNoJump() {
        var tracker = LiveContourTracker()
        let box = NRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)
        tracker.setTarget(id: 5, box: box, contour: square(box), time: 0)
        tracker.ingest(motion: .identity, quality: 1, time: 0.04)
        let before = tracker.frame(at: 0.04)?.contour ?? []
        XCTAssertTrue(tracker.setKeyframe(contour: circle(center: NPoint(x: 0.5, y: 0.5), radius: 0.1), time: 0.04))
        let after = tracker.frame(at: 0.04)?.contour ?? []
        XCTAssertEqual(before.count, after.count)
        for (p, q) in zip(before, after) {
            XCTAssertEqual(p.distance(to: q), 0, accuracy: 1e-12)
        }
        var previous = after
        var t = 0.05
        while t <= 0.3 {
            let shape = tracker.frame(at: t)?.contour ?? []
            XCTAssertEqual(shape.count, previous.count)
            let step = zip(shape, previous).map { $0.distance(to: $1) }.max() ?? 0
            XCTAssertLessThan(step, 0.01)
            previous = shape
            t += 0.01
        }
        // Fondu terminé : tous les points sur le cercle.
        for p in previous {
            XCTAssertEqual(p.distance(to: NPoint(x: 0.5, y: 0.5)), 0.1, accuracy: 2e-3)
        }
    }

    func testKeyframePolicy() {
        let box = NRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)
        let center = NPoint(x: 0.5, y: 0.5)
        func fresh() -> LiveContourTracker {
            var t = LiveContourTracker()
            t.setTarget(id: 1, box: box, contour: square(box), time: 0)
            t.ingest(motion: .identity, quality: 1, time: 0.04)
            return t
        }
        XCTAssertEqual(LiveContourTracker().keyframeNeed(), .none)
        XCTAssertEqual(fresh().keyframeNeed(), .none)

        var rotating = fresh()
        for k in 2...5 {
            rotating.ingest(motion: .similarity(scale: 1, angle: 0.05, about: center, translation: .zero),
                            quality: 1, time: 0.04 * Double(k))
        }
        XCTAssertEqual(rotating.keyframeNeed(), .moved)

        var zooming = fresh()
        for k in 2...5 {
            zooming.ingest(motion: .similarity(scale: 1.05, angle: 0, about: center, translation: .zero),
                           quality: 1, time: 0.04 * Double(k))
        }
        XCTAssertEqual(zooming.keyframeNeed(), .moved)

        var blurred = fresh()
        for k in 2...21 { blurred.ingest(motion: .identity, quality: 0.1, time: 0.04 * Double(k)) }
        XCTAssertEqual(blurred.keyframeNeed(), .appearance)

        var still = fresh()
        for k in 2...64 { still.ingest(motion: .identity, quality: 1, time: 0.05 * Double(k)) }
        XCTAssertEqual(still.keyframeNeed(), .stale)              // immobile, image clé de plus de 3 s (3,2 s)
        XCTAssertTrue(still.setKeyframe(contour: square(box), time: 3.0))
        XCTAssertEqual(still.keyframeNeed(), .none)

        var drifting = fresh()
        drifting.observe(box: NRect(x: 0.55, y: 0.4, width: 0.2, height: 0.2), time: 0.04)
        XCTAssertEqual(drifting.keyframeNeed(), .none)            // une seule observation : patience
        drifting.observe(box: NRect(x: 0.55, y: 0.4, width: 0.2, height: 0.2), time: 0.04)
        XCTAssertEqual(drifting.keyframeNeed(), .drift)
        drifting.observe(box: box, time: 0.04)
        XCTAssertEqual(drifting.keyframeNeed(), .none)
    }

    func testLostTrackReseedsOnDetectorBox() {
        var tracker = LiveContourTracker()
        let box = NRect(x: 0.2, y: 0.4, width: 0.2, height: 0.2)
        tracker.setTarget(id: 9, box: box, contour: square(box), time: 0)
        let seen = NRect(x: 0.6, y: 0.35, width: 0.25, height: 0.25)
        for k in 1...3 {
            let t = 0.04 * Double(k)
            tracker.ingest(motion: .identity, quality: 0.2, time: t)
            tracker.observe(box: seen, time: t)
        }
        XCTAssertEqual(tracker.reseeds, 1)
        guard let frame = tracker.frame(at: 0.12) else { return XCTFail("contour") }
        XCTAssertEqual(frame.box.minX, seen.minX, accuracy: 1e-9)
        XCTAssertEqual(frame.box.minY, seen.minY, accuracy: 1e-9)
        XCTAssertEqual(frame.box.maxX, seen.maxX, accuracy: 1e-9)
        XCTAssertEqual(frame.box.maxY, seen.maxY, accuracy: 1e-9)
        XCTAssertEqual(tracker.keyframeNeed(), .drift)            // contour à refaire après recalage
    }

    func testFastMotionIgnoresLaggingDetectorBox() {
        var tracker = LiveContourTracker()
        let box = NRect(x: 0.1, y: 0.4, width: 0.2, height: 0.2)
        tracker.setTarget(id: 4, box: box, contour: square(box), time: 0)
        for k in 1...6 {
            tracker.ingest(motion: .translation(0.04, 0), quality: 1, time: 0.04 * Double(k))   // 0,04 par image : ~5 tailles / s
        }
        XCTAssertGreaterThan(tracker.speed, tracker.config.maxObserveSpeed)
        for k in 4...6 { tracker.observe(box: box, time: 0.04 * Double(k)) }   // boîte restée en arrière
        XCTAssertEqual(tracker.reseeds, 0)
        XCTAssertEqual(tracker.keyframeNeed(), .moved)
    }

    func testKeyframeRejectedWhenOutsideHistory() {
        var none = LiveContourTracker()
        XCTAssertFalse(none.setKeyframe(contour: square(.unit), time: 0))
        var tracker = LiveContourTracker()
        tracker.setTarget(id: 2, box: NRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2), contour: [], time: 0)
        for k in 1...40 { tracker.ingest(motion: .identity, quality: 1, time: 0.1 * Double(k)) }
        XCTAssertFalse(tracker.setKeyframe(contour: circle(center: NPoint(x: 0.5, y: 0.5), radius: 0.1), time: 0.5))
        XCTAssertFalse(tracker.setKeyframe(contour: [NPoint(x: 0, y: 0)], time: 3.9))
        XCTAssertTrue(tracker.setKeyframe(contour: circle(center: NPoint(x: 0.5, y: 0.5), radius: 0.1), time: 3.5))
        tracker.clear()
        XCTAssertFalse(tracker.isActive)
        XCTAssertNil(tracker.frame(at: 4))
    }

    // MARK: Compteurs

    func testSegmentationCounters() {
        var c = SegmentationCounters()
        XCTAssertEqual(c.summary, "aucune segmentation")
        c.computeUnits = "GPU"
        c.recordSAM(.mask, encoderMs: 300, decoderMs: 60)
        c.recordSAM(.empty)
        c.recordSAM(.degenerate)
        c.recordSAM(.mask)
        c.recordResult(source: "sam2", milliseconds: 400)
        c.recordResult(source: "vision", milliseconds: 100)
        c.recordResult(source: "none", milliseconds: 50)
        XCTAssertEqual(c.samAttempts, 4)
        XCTAssertEqual(c.emptyShare, 0.5, accuracy: 1e-12)
        XCTAssertEqual(c.requests, 3)
        XCTAssertEqual(c.visionMasks, 1)
        XCTAssertEqual(c.failures, 1)
        XCTAssertEqual(c.encoderMilliseconds, 300, accuracy: 1e-9)
        XCTAssertTrue(c.summary.hasPrefix("SAM 2 GPU : 2/4 masques (vides 50 %, dégénérés 1)"), c.summary)
        XCTAssertTrue(c.summary.contains("Vision 1"))
    }
}
