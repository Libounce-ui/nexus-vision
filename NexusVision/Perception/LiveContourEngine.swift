//
//  LiveContourEngine.swift
//  Nexus Vision — couche Perception (v0.5, lot « contour »)
//
//  Contour qui suit l'objet sélectionné à CHAQUE image caméra (30 i/s), indépendamment de la boucle d'analyse
//  (15 i/s, détecteur, SigLIP, mains) et de la segmentation (SAM 2, asynchrone, ~1 image clé / s) :
//   1. `offer` (file vidéo) : si une cible existe et que la file du suivi est libre, l'image lui est confiée
//      (jamais d'empilement : image ignorée sinon) ;
//   2. file du suivi : région d'intérêt = contour prédit × 1,5, réduite à ~128 px de luminance (lecture directe du
//      tampon BGRA, aucune copie conservée de l'image) ; coins de Shi–Tomasi DANS le contour (moins les mains) ;
//      translation grossière (niveau réduit de la pyramide) puis Lucas–Kanade pyramidal aller-retour ;
//      similarité robuste → `LiveContourTracker.ingest` (NexusCore) ;
//   3. main thread : `SceneCoordinator` fournit cible, images clés (avec l'instant de l'image segmentée), boîtes
//      du détecteur et zones des mains ; `OverlayView` lit `frame(forDisplayAt:)` à la cadence de l'écran, avec
//      compensation du retard de l'aperçu (`displayLatency`).
//  Mémoire : une seule pyramide de ~128 px gardée (image précédente), purgée par `clear()` (arrêt, arrière-plan,
//  changement de caméra). Rien n'est enregistré.
//  Réglages de mesure (arguments de lancement) : `-NexusNoLiveContour` (désactive, pour comparer),
//  `-NexusContourLatency <ms>` (retard de l'aperçu compensé, défaut 40 ms).
//  Thread-safe : état protégé par un verrou ; calcul hors verrou sur une file sérialisée.
//

import Foundation
import CoreVideo
import QuartzCore
import NexusCore

/// Ce que la scène (main thread) envoie au suivi temps réel du contour.
protocol LiveContourSink: AnyObject {
    /// Cible courante (nil si aucune).
    var liveTargetID: Int? { get }
    func setTarget(id: Int, box: NRect, contour: [NPoint], captureTime: Double)
    @discardableResult
    func setKeyframe(id: Int, contour: [NPoint], captureTime: Double) -> Bool
    func observe(id: Int, box: NRect, captureTime: Double)
    func setOccluders(_ boxes: [NRect])
    func clearTarget()
    func keyframeNeed(id: Int) -> KeyframeNeed
    /// Instant de l'image sur laquelle la segmentation `id` a été calculée (nil si inconnue).
    func segmentationCaptureTime(id: Int) -> Double?
    func frame(id: Int, at time: Double) -> LiveContourFrame?
}

final class LiveContourEngine: LiveContourSink {

    private enum Tuning {
        static let patchSide = 128.0          // côté visé de la région réduite (pixels)
        static let roiGrow = 1.5              // région = boîte du contour × 1,5
        static let minROISide = 48.0          // pixels de l'image
        static let pyramidLevels = 3
        static let maxFeatures = 48
        static let featureCell = 10
        static let minPairs = 6
        static let coarseRadius = 6           // pixels du niveau le plus réduit (× 4 au niveau 0)
        static let maxCoarsePoints = 300
        static let maskShrink = 0.85          // coins pris dans le contour réduit de 15 % (pas de bord avec le fond)
        static let occluderGrow = 1.2
        static let maxGap = 0.25              // au-delà (s), on ne relie pas deux images
        static let maxFrameScaleChange = 0.25 // |ln s| par image au-delà : mesure rejetée
        static let maxFrameRotation = 0.3
        static let segmentationMemory = 24
    }

    static let disabledByLaunch = ProcessInfo.processInfo.arguments.contains("-NexusNoLiveContour")

    /// Retard de l'aperçu caméra par rapport à l'instant de capture (secondes) : le contour est dessiné tel qu'il
    /// était à `maintenant − displayLatency`, comme l'image affichée sous lui.
    let displayLatency: Double

    private let lock = NSLock()
    private var tracker = LiveContourTracker()
    private var occluders: [NRect] = []
    private var generation = 0
    private var busy = false
    private var segmentationTimes: [(id: Int, time: Double)] = []
    private var segmentation = SegmentationCounters()
    private var dropped = 0
    private var processed = 0
    private var failedMeasures = 0
    private var lastMilliseconds = 0.0
    private var meanMilliseconds = 0.0

    private let queue = DispatchQueue(label: "nexus.vision.contour", qos: .userInitiated)

    /// Image précédente (file `queue` seulement).
    private struct Patch {
        var generation: Int
        var pyramid: FlowPyramid
        var originX: Int
        var originY: Int
        var factor: Int
        var time: Double
        var imageWidth: Int
        var imageHeight: Int
    }
    private var previous: Patch?

    init() {
        let args = ProcessInfo.processInfo.arguments
        var latency = 0.040
        if let i = args.firstIndex(of: "-NexusContourLatency"), i + 1 < args.count, let ms = Double(args[i + 1]),
           ms.isFinite, ms >= 0, ms <= 300 {
            latency = ms / 1000
        }
        displayLatency = latency
    }

    // MARK: Entrée caméra (file vidéo)

    /// Confie l'image au suivi si une cible existe et que le suivi est libre. Appelé pour CHAQUE image caméra.
    func offer(_ pixelBuffer: CVPixelBuffer, captureTime: Double) {
        guard !Self.disabledByLaunch, captureTime.isFinite else { return }
        let accepted: Bool = withLock {
            guard tracker.isActive else { return false }
            if busy {
                dropped += 1
                return false
            }
            busy = true
            return true
        }
        guard accepted else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            autoreleasepool {
                self.process(pixelBuffer, captureTime: captureTime)
            }
            self.withLock { self.busy = false }
        }
    }

    // MARK: LiveContourSink (main thread)

    var liveTargetID: Int? { withLock { tracker.targetID } }

    func setTarget(id: Int, box: NRect, contour: [NPoint], captureTime: Double) {
        withLock {
            tracker.setTarget(id: id, box: box, contour: contour, time: captureTime)
            generation += 1
        }
    }

    @discardableResult
    func setKeyframe(id: Int, contour: [NPoint], captureTime: Double) -> Bool {
        withLock {
            guard tracker.targetID == id else { return false }
            return tracker.setKeyframe(contour: contour, time: captureTime)
        }
    }

    func observe(id: Int, box: NRect, captureTime: Double) {
        withLock {
            guard tracker.targetID == id else { return }
            tracker.observe(box: box, time: captureTime)
        }
    }

    func setOccluders(_ boxes: [NRect]) {
        withLock { occluders = boxes }
    }

    func clearTarget() {
        withLock {
            tracker.clear()
            occluders = []
            generation += 1
        }
    }

    func keyframeNeed(id: Int) -> KeyframeNeed {
        withLock { tracker.targetID == id ? tracker.keyframeNeed() : .none }
    }

    func segmentationCaptureTime(id: Int) -> Double? {
        withLock { segmentationTimes.last(where: { $0.id == id })?.time }
    }

    func frame(id: Int, at time: Double) -> LiveContourFrame? {
        withLock { tracker.frame(at: time, id: id) }
    }

    /// Contour à dessiner maintenant (horloge hôte `CACurrentMediaTime()`), retard de l'aperçu compensé.
    func frame(forDisplayAt hostTime: Double, id: Int) -> LiveContourFrame? {
        frame(id: id, at: hostTime - displayLatency)
    }

    // MARK: Perception (autres files)

    /// La segmentation `id` est lancée sur l'image capturée à `captureTime`.
    func noteSegmentation(id: Int, captureTime: Double) {
        withLock {
            segmentationTimes.append((id: id, time: captureTime))
            if segmentationTimes.count > Tuning.segmentationMemory {
                segmentationTimes.removeFirst(segmentationTimes.count - Tuning.segmentationMemory)
            }
        }
    }

    func updateSegmentationCounters(_ counters: SegmentationCounters) {
        withLock { segmentation = counters }
    }

    var segmentationCounters: SegmentationCounters { withLock { segmentation } }

    /// Arrêt, arrière-plan, changement de caméra : cible, image précédente et historique oubliés.
    func clear() {
        clearTarget()
        queue.async { [weak self] in self?.previous = nil }
    }

    /// Une ligne pour le panneau Performance et le diagnostic.
    var statusLine: String {
        let (seg, frames, held, drops, fails, ms, active) = withLock {
            (segmentation, tracker.framesTracked, tracker.framesHeld, dropped, failedMeasures, meanMilliseconds,
             tracker.isActive)
        }
        if Self.disabledByLaunch { return "Contour vivant désactivé (-NexusNoLiveContour) · \(seg.summary)" }
        var parts = ["Suivi \(String(format: "%.1f", ms)) ms/img"]
        let total = frames + held
        if total > 0 {
            parts.append("tenu \(Int((Double(held) / Double(total) * 100).rounded())) %")
        }
        if drops > 0 { parts.append("sautées \(drops)") }
        if fails > 0 { parts.append("mesures rejetées \(fails)") }
        if !active { parts.append("inactif") }
        return parts.joined(separator: " · ") + " · " + seg.summary
    }

    // MARK: Traitement (file `queue`)

    private func process(_ buffer: CVPixelBuffer, captureTime t: Double) {
        let started = CACurrentMediaTime()
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard width >= 32, height >= 32, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
            return
        }
        let aspect = Double(width) / Double(height)
        let prevTime = previous?.time

        // 1) État courant (sous verrou) : contour prédit maintenant et à l'image précédente, mouvement prédit.
        let snapshot: (generation: Int, polygon: [NPoint], prevPolygon: [NPoint], predicted: Affine2D,
                       occluders: [NRect], lastTime: Double)? = withLock {
            guard tracker.isActive, let last = tracker.lastTime else { return nil }
            tracker.setAspect(aspect)
            let polygon = tracker.polygon(at: t)
            var prevPolygon: [NPoint] = []
            var predicted = Affine2D.identity
            if let p = prevTime {
                prevPolygon = tracker.polygon(at: p)
                if let a = tracker.transform(at: p), let b = tracker.transform(at: t), let inv = a.inverse {
                    predicted = inv.then(b)
                }
            }
            return (generation, polygon, prevPolygon, predicted, occluders, last)
        }
        guard let s = snapshot else {
            previous = nil
            return
        }
        guard s.polygon.count >= 3, t > s.lastTime else { return }   // image déjà vue ou plus ancienne

        // 2) Région d'intérêt (pixels) et facteur de réduction (stable d'une image à l'autre : hystérésis).
        let box = Affine2D.boundingBox(s.polygon)
        let w = Double(width), h = Double(height)
        guard box.width.isFinite, box.height.isFinite, box.center.x.isFinite, box.center.y.isFinite else { return }
        // Bornées avant toute conversion entière.
        let side = min(max(max(box.width * w, box.height * h) * Tuning.roiGrow, Tuning.minROISide), max(w, h))
        let cx = min(max(box.center.x, -1), 2) * w, cy = min(max(box.center.y, -1), 2) * h
        let ideal = max(1, Int((side / Tuning.patchSide).rounded(.up)))
        var factor = ideal
        if let p = previous, p.generation == s.generation, p.imageWidth == width, p.imageHeight == height,
           Double(ideal) <= Double(p.factor) * 1.5, Double(ideal) >= Double(p.factor) / 1.5 {
            factor = p.factor
        }
        let roiW = min(width, Int(side.rounded(.up))), roiH = min(height, Int(side.rounded(.up)))
        let x0 = min(max(0, Int((cx - Double(roiW) / 2).rounded(.down))), width - roiW)
        let y0 = min(max(0, Int((cy - Double(roiH) / 2).rounded(.down))), height - roiH)

        // 3) Luminance réduite (tampon verrouillé le temps de la lecture seulement).
        var gray: GrayImage?
        if CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess {
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                gray = GrayImage.luminance(bgra: UnsafeRawPointer(base), byteCount: bytesPerRow * height,
                                           bytesPerRow: bytesPerRow, imageWidth: width, imageHeight: height,
                                           x0: x0, y0: y0, regionWidth: roiW, regionHeight: roiH, factor: factor)
            }
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        guard let image = gray else { return }
        let pyramid = FlowPyramid(image, levels: Tuning.pyramidLevels)
        let current = Patch(generation: s.generation, pyramid: pyramid, originX: x0, originY: y0, factor: factor,
                            time: t, imageWidth: width, imageHeight: height)

        // 4) Mouvement depuis l'image précédente (même cible, même facteur, écart court).
        var motion: Affine2D?
        var quality = 0.0
        var measured = false
        if let p = previous, p.generation == s.generation, p.factor == factor, p.imageWidth == width,
           p.imageHeight == height, t > p.time, t - p.time <= Tuning.maxGap, s.prevPolygon.count >= 3 {
            measured = true
            if let m = estimateMotion(from: p, to: current, polygon: s.prevPolygon, occluders: s.occluders,
                                      predicted: s.predicted) {
                motion = m.transform
                quality = m.quality
            }
        }
        previous = current

        let ms = (CACurrentMediaTime() - started) * 1000
        withLock {
            guard generation == s.generation, tracker.isActive else { return }
            if measured {
                tracker.ingest(motion: motion, quality: quality, time: t)
                if motion == nil { failedMeasures += 1 }
            } else if let last = tracker.lastTime, t > last {
                // Première image de la cible, facteur de réduction changé ou trou : pas de mesure possible ;
                // on prolonge le mouvement prédit (vitesse constante, nulle pour une nouvelle cible).
                tracker.ingest(motion: prevTime == nil ? .identity : s.predicted, quality: tracker.quality, time: t)
            }
            processed += 1
            lastMilliseconds = ms
            meanMilliseconds = processed == 1 ? ms : meanMilliseconds + (ms - meanMilliseconds) * 0.1
        }
    }

    /// Mouvement (repère normalisé) de l'objet entre deux régions réduites. nil si la mesure n'est pas fiable.
    private func estimateMotion(from a: Patch, to b: Patch, polygon: [NPoint], occluders: [NRect],
                                predicted: Affine2D) -> (transform: Affine2D, quality: Double)? {
        let W = Double(a.imageWidth), H = Double(a.imageHeight)
        let f = Double(a.factor)
        let half = (f - 1) / 2
        // Normalisé ↔ index de pixel de l'image (centre du pixel k en k) ↔ coordonnées d'une région réduite.
        func toPatch(_ p: NPoint, _ patch: Patch) -> NPoint {
            NPoint(x: (p.x * W - 0.5 - Double(patch.originX) - half) / f,
                   y: (p.y * H - 0.5 - Double(patch.originY) - half) / f)
        }
        func toPixels(_ u: NPoint, _ patch: Patch) -> NPoint {
            NPoint(x: Double(patch.originX) + u.x * f + half, y: Double(patch.originY) + u.y * f + half)
        }
        let base = a.pyramid.base
        // Masque : contour réduit de 15 % autour de son centre, moins les mains (agrandies de 20 %).
        guard let c = Affine2D.centroid(polygon) else { return nil }
        let shrunk = polygon.map { NPoint(x: c.x + ($0.x - c.x) * Tuning.maskShrink, y: c.y + ($0.y - c.y) * Tuning.maskShrink) }
        var mask = PolygonMask.rasterize(shrunk.map { toPatch($0, a) }, width: base.width, height: base.height)
        for o in occluders {
            let g = Tuning.occluderGrow
            let r = NRect(center: o.center, width: o.width * g, height: o.height * g)
            let p0 = toPatch(NPoint(x: r.minX, y: r.minY), a), p1 = toPatch(NPoint(x: r.maxX, y: r.maxY), a)
            PolygonMask.clear(&mask, width: base.width, height: base.height, minX: p0.x, minY: p0.y,
                              maxX: p1.x, maxY: p1.y)
        }
        let config = SparseFlow.Config()
        let features = SparseFlow.goodFeatures(base, gradX: a.pyramid.gradX[0], gradY: a.pyramid.gradY[0], mask: mask,
                                               maxCount: Tuning.maxFeatures, cell: Tuning.featureCell,
                                               border: config.radius + 2)
        guard features.count >= Tuning.minPairs else { return nil }

        // Translation grossière au niveau le plus réduit, centrée sur la prédiction (vitesse constante).
        let top = min(a.pyramid.levels.count, b.pyramid.levels.count) - 1
        let scale = Double(1 << top)
        let centerA = toPatch(c, a)
        let centerB = toPatch(predicted.apply(c), b)
        var guess = NPoint(x: centerB.x - centerA.x, y: centerB.y - centerA.y)
        if top >= 1 {
            var points: [NPoint] = []
            let stride = 1 << top
            var y = 0
            while y < base.height {
                var x = 0
                while x < base.width {
                    if mask[y * base.width + x] {
                        points.append(NPoint(x: (Double(x) + 0.5) / scale - 0.5, y: (Double(y) + 0.5) / scale - 0.5))
                    }
                    x += stride
                }
                y += stride
            }
            if points.count > Tuning.maxCoarsePoints {
                let step = Double(points.count) / Double(Tuning.maxCoarsePoints)
                let source = points
                points = (0..<Tuning.maxCoarsePoints).map { source[min(source.count - 1, Int(Double($0) * step))] }
            }
            if points.count >= 8,
               let shift = SparseFlow.coarseShift(prev: a.pyramid.levels[top], next: b.pyramid.levels[top],
                                                  points: points,
                                                  center: NPoint(x: guess.x / scale, y: guess.y / scale),
                                                  radius: Tuning.coarseRadius) {
                guess = NPoint(x: shift.x * scale, y: shift.y * scale)
            }
        }

        // Lucas–Kanade pyramidal aller-retour, puis similarité robuste en pixels de l'image.
        let tracked = SparseFlow.track(features, guesses: [NPoint](repeating: guess, count: features.count),
                                       from: a.pyramid, to: b.pyramid, config: config)
        var from: [NPoint] = [], to: [NPoint] = []
        for case let p? in tracked {
            from.append(toPixels(p.start, a))
            to.append(toPixels(p.end, b))
        }
        guard from.count >= Tuning.minPairs,
              let fit = MotionFit.similarity(from: from, to: to, threshold: max(0.75, 0.6 * f)),
              fit.inliers >= Tuning.minPairs else { return nil }
        let parts = fit.transform.decomposed()
        guard abs(log(max(parts.scale, 1e-6))) <= Tuning.maxFrameScaleChange,
              abs(parts.angle) <= Tuning.maxFrameRotation else { return nil }
        // Pixels → normalisé : n = (k + 0,5) / taille.
        let toNormalized = Affine2D(a: 1 / W, d: 1 / H, tx: 0.5 / W, ty: 0.5 / H)
        let fromNormalized = Affine2D(a: W, d: H, tx: -0.5, ty: -0.5)
        let m = fromNormalized.then(fit.transform).then(toNormalized)
        guard m.isFinite else { return nil }
        return (m, Double(fit.inliers) / Double(features.count))
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
