import Foundation

// Mouvement image à image (v0.5, lot « contour ») — Swift pur, sans framework image, testé par `swift test` :
//  • `GrayImage` : niveaux de gris 0…255, lecture d'une région BGRA réduite d'un facteur entier ;
//  • `PolygonMask` : remplissage d'un polygone (pair-impair) en grille de booléens ;
//  • `FlowPyramid` / `SparseFlow` : coins de Shi–Tomasi dans un masque, recherche grossière d'une translation
//    (SAD centrée sur le masque, niveau le plus réduit), Lucas–Kanade pyramidal avec contrôle aller-retour ;
//  • `MotionFit` : similarité (échelle + rotation + translation) robuste (hypothèses à deux paires + moindres carrés).
// Convention : le centre du pixel (i, j) a pour coordonnées continues (i, j) ; origine en haut à gauche.
// Entre niveaux de pyramide (moyenne 2×2) : x_L = (x_0 + 0,5) / 2^L − 0,5 ; un déplacement se divise par 2^L.

// MARK: - Image en niveaux de gris

public struct GrayImage: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public private(set) var pixels: [Float]

    /// `pixels` ligne par ligne ; complété par des zéros (ou tronqué) à `width × height`.
    public init(width: Int, height: Int, pixels: [Float]) {
        let w = max(1, width), h = max(1, height)
        var p = pixels
        if p.count < w * h { p.append(contentsOf: [Float](repeating: 0, count: w * h - p.count)) }
        if p.count > w * h { p.removeLast(p.count - w * h) }
        self.width = w
        self.height = h
        self.pixels = p
    }

    public init(width: Int, height: Int, fill: Float) {
        let w = max(1, width), h = max(1, height)
        self.width = w
        self.height = h
        self.pixels = [Float](repeating: fill, count: w * h)
    }

    /// Valeur du pixel, coordonnées bornées aux bords.
    @inline(__always)
    public func value(_ x: Int, _ y: Int) -> Float {
        let cx = x < 0 ? 0 : (x >= width ? width - 1 : x)
        let cy = y < 0 ? 0 : (y >= height ? height - 1 : y)
        return pixels[cy * width + cx]
    }

    /// Interpolation bilinéaire, bords répétés (valeur non finie → bord haut-gauche).
    @inline(__always)
    public func sample(_ x: Double, _ y: Double) -> Float {
        let maxX = Double(width - 1), maxY = Double(height - 1)
        let sx = x.isFinite ? min(max(x, 0), maxX) : 0
        let sy = y.isFinite ? min(max(y, 0), maxY) : 0
        let x0 = Int(sx), y0 = Int(sy)          // ≥ 0 : troncature = partie entière
        let x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let fx = Float(sx - Double(x0)), fy = Float(sy - Double(y0))
        let r0 = y0 * width, r1 = y1 * width
        let a = pixels[r0 + x0] + (pixels[r0 + x1] - pixels[r0 + x0]) * fx
        let b = pixels[r1 + x0] + (pixels[r1 + x1] - pixels[r1 + x0]) * fx
        return a + (b - a) * fy
    }

    /// Image deux fois plus petite (moyenne 2×2 ; côté impair : dernière colonne / ligne ignorée). Côté ≥ 1.
    public func halved() -> GrayImage {
        let w = max(1, width / 2), h = max(1, height / 2)
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let ya = min(2 * y, height - 1) * width
            let yb = min(2 * y + 1, height - 1) * width
            for x in 0..<w {
                let xa = min(2 * x, width - 1), xb = min(2 * x + 1, width - 1)
                out[y * w + x] = (pixels[ya + xa] + pixels[ya + xb] + pixels[yb + xa] + pixels[yb + xb]) * 0.25
            }
        }
        return GrayImage(width: w, height: h, pixels: out)
    }

    /// Gradients centrés ((droite − gauche) / 2, (bas − haut) / 2), bords répétés.
    public func gradients() -> (x: GrayImage, y: GrayImage) {
        var gx = [Float](repeating: 0, count: width * height)
        var gy = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let up = max(y - 1, 0) * width, down = min(y + 1, height - 1) * width, row = y * width
            for x in 0..<width {
                let left = max(x - 1, 0), right = min(x + 1, width - 1)
                gx[row + x] = (pixels[row + right] - pixels[row + left]) * 0.5
                gy[row + x] = (pixels[down + x] - pixels[up + x]) * 0.5
            }
        }
        return (GrayImage(width: width, height: height, pixels: gx), GrayImage(width: width, height: height, pixels: gy))
    }

    /// Luminance (Rec. 601) d'une région d'une image BGRA 8 bits (ligne 0 = haut), réduite d'un facteur entier :
    /// chaque pixel de sortie = moyenne d'au plus 4 × 4 échantillons de son bloc `factor × factor`.
    /// Région bornée à l'image ; sortie ≥ 8 × 8 sinon nil (de même si le tampon est trop petit).
    public static func luminance(bgra base: UnsafeRawPointer, byteCount: Int, bytesPerRow: Int,
                                 imageWidth: Int, imageHeight: Int,
                                 x0: Int, y0: Int, regionWidth: Int, regionHeight: Int, factor: Int) -> GrayImage? {
        let f = max(1, factor)
        guard imageWidth > 0, imageHeight > 0, bytesPerRow >= imageWidth * 4,
              byteCount >= bytesPerRow * (imageHeight - 1) + imageWidth * 4 else { return nil }
        let rx0 = min(max(x0, 0), imageWidth), ry0 = min(max(y0, 0), imageHeight)
        let rx1 = min(max(x0 + regionWidth, 0), imageWidth), ry1 = min(max(y0 + regionHeight, 0), imageHeight)
        let w = (rx1 - rx0) / f, h = (ry1 - ry0) / f
        guard w >= 8, h >= 8 else { return nil }
        let step = max(1, f / 4)
        var offsets: [Int] = []
        var o = 0
        while o < f {
            offsets.append(o)
            o += step
        }
        let norm = 1 / Float(offsets.count * offsets.count)
        var out = [Float](repeating: 0, count: w * h)
        for j in 0..<h {
            for i in 0..<w {
                var sum: Float = 0
                for sy in offsets {
                    let row = (ry0 + j * f + sy) * bytesPerRow
                    for sx in offsets {
                        let byte = row + (rx0 + i * f + sx) * 4
                        let b = Float(base.load(fromByteOffset: byte, as: UInt8.self))
                        let g = Float(base.load(fromByteOffset: byte + 1, as: UInt8.self))
                        let r = Float(base.load(fromByteOffset: byte + 2, as: UInt8.self))
                        sum += 0.114 * b + 0.587 * g + 0.299 * r
                    }
                }
                out[j * w + i] = sum * norm
            }
        }
        return GrayImage(width: w, height: h, pixels: out)
    }
}

// MARK: - Masque de polygone

public enum PolygonMask {
    /// Pixels (centres en coordonnées entières) à l'intérieur du polygone fermé (règle pair-impair).
    /// `polygon` en coordonnées de la grille. Moins de 3 sommets : masque vide.
    public static func rasterize(_ polygon: [NPoint], width: Int, height: Int) -> [Bool] {
        let w = max(0, width), h = max(0, height)
        var mask = [Bool](repeating: false, count: w * h)
        let pts = polygon.filter { $0.x.isFinite && $0.y.isFinite }
        guard pts.count >= 3, w > 0, h > 0 else { return mask }
        var xs: [Double] = []
        for y in 0..<h {
            let yc = Double(y)
            xs.removeAll(keepingCapacity: true)
            for k in 0..<pts.count {
                let a = pts[k], b = pts[(k + 1) % pts.count]
                // Arête demi-ouverte [min, max) : un sommet n'est compté qu'une fois.
                if (a.y <= yc && b.y > yc) || (b.y <= yc && a.y > yc) {
                    xs.append(a.x + (yc - a.y) / (b.y - a.y) * (b.x - a.x))
                }
            }
            guard xs.count >= 2 else { continue }
            xs.sort()
            var k = 0
            while k + 1 < xs.count {
                // Bornées avant conversion entière (jamais de dépassement d'`Int`).
                let from = max(0, Int(min(max(xs[k], -1), Double(w)).rounded(.up)))
                let to = min(w - 1, Int(min(max(xs[k + 1], -1), Double(w)).rounded(.down)))
                if from <= to {
                    for x in from...to { mask[y * w + x] = true }
                }
                k += 2
            }
        }
        return mask
    }

    /// Efface un rectangle (coordonnées de la grille, bornes incluses) du masque.
    public static func clear(_ mask: inout [Bool], width: Int, height: Int, minX: Double, minY: Double,
                             maxX: Double, maxY: Double) {
        guard width > 0, height > 0, mask.count >= width * height,
              minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite else { return }
        func bounded(_ v: Double, _ n: Int) -> Double { min(max(v, -1), Double(n)) }
        let x0 = max(0, Int(bounded(minX, width).rounded(.down))), x1 = min(width - 1, Int(bounded(maxX, width).rounded(.up)))
        let y0 = max(0, Int(bounded(minY, height).rounded(.down))), y1 = min(height - 1, Int(bounded(maxY, height).rounded(.up)))
        guard x0 <= x1, y0 <= y1 else { return }
        for y in y0...y1 {
            for x in x0...x1 { mask[y * width + x] = false }
        }
    }
}

// MARK: - Pyramide

/// Pyramide d'une image (niveau 0 = pleine résolution) et gradients de chaque niveau.
public struct FlowPyramid: Sendable {
    public let levels: [GrayImage]
    public let gradX: [GrayImage]
    public let gradY: [GrayImage]

    /// `levels` niveaux au plus ; on s'arrête quand le petit côté passerait sous `minSide`.
    public init(_ image: GrayImage, levels: Int, minSide: Int = 12) {
        var list = [image]
        while list.count < max(1, levels) {
            let last = list[list.count - 1]
            guard min(last.width, last.height) / 2 >= minSide else { break }
            list.append(last.halved())
        }
        var gx: [GrayImage] = []
        var gy: [GrayImage] = []
        for l in list {
            let g = l.gradients()
            gx.append(g.x)
            gy.append(g.y)
        }
        self.levels = list
        self.gradX = gx
        self.gradY = gy
    }

    public var base: GrayImage { levels[0] }
}

// MARK: - Flux optique épars

public enum SparseFlow {

    public struct Config: Equatable, Sendable {
        /// Demi-côté de la fenêtre de Lucas–Kanade (fenêtre (2r+1)²).
        public var radius = 5
        public var iterations = 12
        /// Arrêt quand la correction est sous ce seuil (pixels du niveau).
        public var epsilon = 0.02
        /// Plus petite valeur propre moyenne (par pixel, niveaux de gris²) : en dessous, zone trop uniforme.
        public var minEigen = 1.0
        /// Résidu moyen maximal (niveaux de gris) au niveau 0.
        public var maxResidual = 22.0
        /// Écart toléré au retour (pixels) pour le contrôle aller-retour.
        public var backwardTolerance = 1.0
        public init() {}
    }

    /// Point suivi : départ (image précédente) et arrivée (image suivante), en pixels de chaque image.
    public struct TrackedPoint: Equatable, Sendable {
        public var start: NPoint
        public var end: NPoint
        public var residual: Double
    }

    /// Coins de Shi–Tomasi (plus petite valeur propre du tenseur de structure 5 × 5), le meilleur de chaque
    /// cellule `cell × cell` (dans `mask` s'il est donné), gardés au-dessus de max(`minEigen`, 5 % du meilleur),
    /// au plus `maxCount`, plus forts d'abord. Coordonnées en pixels de l'image.
    public static func goodFeatures(_ image: GrayImage, gradX: GrayImage, gradY: GrayImage, mask: [Bool]?,
                                    maxCount: Int, cell: Int = 10, border: Int = 7,
                                    minEigen: Double = 2.0) -> [NPoint] {
        let w = image.width, h = image.height
        let r = 2
        let b = max(border, r + 1)
        guard maxCount > 0, cell > 0, w > 2 * b + 1, h > 2 * b + 1,
              gradX.width == w, gradX.height == h, gradY.width == w, gradY.height == h else { return [] }
        if let m = mask, m.count < w * h { return [] }
        // Images intégrales de Ix², IxIy, Iy² ((w+1) × (h+1)).
        let sw = w + 1
        var sxx = [Double](repeating: 0, count: sw * (h + 1))
        var sxy = sxx
        var syy = sxx
        for y in 0..<h {
            var rxx = 0.0, rxy = 0.0, ryy = 0.0
            for x in 0..<w {
                let gx = Double(gradX.pixels[y * w + x]), gy = Double(gradY.pixels[y * w + x])
                rxx += gx * gx
                rxy += gx * gy
                ryy += gy * gy
                let i = (y + 1) * sw + x + 1
                sxx[i] = sxx[i - sw] + rxx
                sxy[i] = sxy[i - sw] + rxy
                syy[i] = syy[i - sw] + ryy
            }
        }
        func box(_ s: [Double], _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Double {
            s[y1 * sw + x1] - s[y0 * sw + x1] - s[y1 * sw + x0] + s[y0 * sw + x0]
        }
        let n = Double((2 * r + 1) * (2 * r + 1))
        var picks: [(lambda: Double, x: Int, y: Int)] = []
        var best = 0.0
        var cy = b
        while cy < h - b {
            var cx = b
            while cx < w - b {
                var cellBest = -1.0, bx = -1, by = -1
                for y in cy..<min(cy + cell, h - b) {
                    for x in cx..<min(cx + cell, w - b) {
                        if let m = mask, !m[y * w + x] { continue }
                        let a = box(sxx, x - r, y - r, x + r + 1, y + r + 1) / n
                        let bb = box(sxy, x - r, y - r, x + r + 1, y + r + 1) / n
                        let c = box(syy, x - r, y - r, x + r + 1, y + r + 1) / n
                        let half = (a - c) / 2
                        let lambda = (a + c) / 2 - (half * half + bb * bb).squareRoot()
                        if lambda > cellBest {
                            cellBest = lambda
                            bx = x
                            by = y
                        }
                    }
                }
                if bx >= 0 {
                    picks.append((lambda: cellBest, x: bx, y: by))
                    best = max(best, cellBest)
                }
                cx += cell
            }
            cy += cell
        }
        let threshold = max(minEigen, 0.05 * best)
        let kept = picks.filter { $0.lambda >= threshold }.sorted { p, q in
            if p.lambda != q.lambda { return p.lambda > q.lambda }
            return p.y != q.y ? p.y < q.y : p.x < q.x
        }
        return kept.prefix(maxCount).map { NPoint(x: Double($0.x), y: Double($0.y)) }
    }

    /// Translation entière (affinée à ± 0,5 px par parabole) qui aligne au mieux `points` de `prev` dans `next`,
    /// cherchée dans ± `radius` autour de `center` (même niveau de pyramide). Coût : moyenne des écarts absolus,
    /// moyennes retirées (insensible à un changement d'exposition). nil sans point.
    public static func coarseShift(prev: GrayImage, next: GrayImage, points: [NPoint], center: NPoint,
                                   radius: Int) -> NPoint? {
        guard !points.isEmpty, radius >= 0, center.x.isFinite, center.y.isFinite else { return nil }
        let side = 2 * radius + 1
        let ref = points.map { Double(prev.sample($0.x, $0.y)) }
        let refMean = ref.reduce(0, +) / Double(ref.count)
        var costs = [Double](repeating: .infinity, count: side * side)
        var candidate = [Double](repeating: 0, count: points.count)
        var bestIndex = 0
        var bestCost = Double.infinity
        for j in 0..<side {
            for i in 0..<side {
                let ox = center.x + Double(i - radius), oy = center.y + Double(j - radius)
                var mean = 0.0
                for (k, p) in points.enumerated() {
                    let v = Double(next.sample(p.x + ox, p.y + oy))
                    candidate[k] = v
                    mean += v
                }
                mean /= Double(points.count)
                var cost = 0.0
                for k in 0..<points.count {
                    cost += abs((ref[k] - refMean) - (candidate[k] - mean))
                }
                cost /= Double(points.count)
                costs[j * side + i] = cost
                if cost < bestCost {
                    bestCost = cost
                    bestIndex = j * side + i
                }
            }
        }
        let bi = bestIndex % side, bj = bestIndex / side
        func parabola(_ minus: Double, _ c0: Double, _ plus: Double) -> Double {
            let den = minus - 2 * c0 + plus
            guard den > 1e-12, minus.isFinite, plus.isFinite else { return 0 }
            return min(0.5, max(-0.5, 0.5 * (minus - plus) / den))
        }
        let sx = (bi > 0 && bi < side - 1) ? parabola(costs[bj * side + bi - 1], bestCost, costs[bj * side + bi + 1]) : 0
        let sy = (bj > 0 && bj < side - 1) ? parabola(costs[(bj - 1) * side + bi], bestCost, costs[(bj + 1) * side + bi]) : 0
        return NPoint(x: center.x + Double(bi - radius) + sx, y: center.y + Double(bj - radius) + sy)
    }

    /// Lucas–Kanade pyramidal (Bouguet) avec déplacement initial `guesses[i]` (pixels du niveau 0) et contrôle
    /// aller-retour. Renvoie un élément par point (nil = perdu : zone uniforme, résidu fort, sortie d'image,
    /// retour incohérent).
    public static func track(_ points: [NPoint], guesses: [NPoint], from a: FlowPyramid, to b: FlowPyramid,
                             config: Config = .init()) -> [TrackedPoint?] {
        let n = (2 * config.radius + 1) * (2 * config.radius + 1)
        var buffers = Buffers(count: n)
        var out: [TrackedPoint?] = []
        out.reserveCapacity(points.count)
        for (k, p) in points.enumerated() {
            let g = k < guesses.count ? guesses[k] : .zero
            guard let forward = lucasKanade(p, guess: g, from: a, to: b, config: config, buffers: &buffers),
                  let back = lucasKanade(forward.point, guess: NPoint(x: p.x - forward.point.x, y: p.y - forward.point.y),
                                         from: b, to: a, config: config, buffers: &buffers),
                  back.point.distance(to: p) <= config.backwardTolerance else {
                out.append(nil)
                continue
            }
            out.append(TrackedPoint(start: p, end: forward.point, residual: forward.residual))
        }
        return out
    }

    private struct Buffers {
        var value: [Float]
        var gx: [Float]
        var gy: [Float]
        init(count: Int) {
            value = [Float](repeating: 0, count: count)
            gx = value
            gy = value
        }
    }

    private static func lucasKanade(_ point: NPoint, guess: NPoint, from a: FlowPyramid, to b: FlowPyramid,
                                    config: Config, buffers: inout Buffers) -> (point: NPoint, residual: Double)? {
        let levels = min(a.levels.count, b.levels.count)
        guard levels > 0, point.x.isFinite, point.y.isFinite, guess.x.isFinite, guess.y.isFinite else { return nil }
        let r = max(1, config.radius)
        let n = Double((2 * r + 1) * (2 * r + 1))
        let top = levels - 1
        var gx = guess.x / Double(1 << top), gy = guess.y / Double(1 << top)
        var dx = 0.0, dy = 0.0, residual = 0.0
        for level in stride(from: top, through: 0, by: -1) {
            let s = Double(1 << level)
            let px = (point.x + 0.5) / s - 0.5, py = (point.y + 0.5) / s - 0.5
            let image = a.levels[level], imageX = a.gradX[level], imageY = a.gradY[level], target = b.levels[level]
            var sxx = 0.0, sxy = 0.0, syy = 0.0
            var k = 0
            for j in -r...r {
                for i in -r...r {
                    let x = px + Double(i), y = py + Double(j)
                    let ix = imageX.sample(x, y), iy = imageY.sample(x, y)
                    buffers.value[k] = image.sample(x, y)
                    buffers.gx[k] = ix
                    buffers.gy[k] = iy
                    sxx += Double(ix * ix)
                    sxy += Double(ix * iy)
                    syy += Double(iy * iy)
                    k += 1
                }
            }
            let det = sxx * syy - sxy * sxy
            let half = (sxx - syy) / 2
            let lambda = (sxx + syy) / 2 - (half * half + sxy * sxy).squareRoot()
            var vx = 0.0, vy = 0.0
            if det > 1e-9 && lambda / n >= config.minEigen {
                for _ in 0..<max(1, config.iterations) {
                    var bx = 0.0, by = 0.0
                    k = 0
                    for j in -r...r {
                        for i in -r...r {
                            let d = Double(buffers.value[k]
                                           - target.sample(px + Double(i) + gx + vx, py + Double(j) + gy + vy))
                            bx += d * Double(buffers.gx[k])
                            by += d * Double(buffers.gy[k])
                            k += 1
                        }
                    }
                    let ex = (syy * bx - sxy * by) / det
                    let ey = (sxx * by - sxy * bx) / det
                    guard ex.isFinite, ey.isFinite else { return nil }
                    vx += ex
                    vy += ey
                    if ex * ex + ey * ey < config.epsilon * config.epsilon { break }
                }
            } else if level == 0 {
                return nil   // zone trop uniforme à pleine résolution
            }
            if level > 0 {
                gx = 2 * (gx + vx)
                gy = 2 * (gy + vy)
            } else {
                dx = gx + vx
                dy = gy + vy
                var sum = 0.0
                k = 0
                for j in -r...r {
                    for i in -r...r {
                        sum += abs(Double(buffers.value[k] - target.sample(px + Double(i) + dx, py + Double(j) + dy)))
                        k += 1
                    }
                }
                residual = sum / n
            }
        }
        let end = NPoint(x: point.x + dx, y: point.y + dy)
        let w = Double(b.levels[0].width), h = Double(b.levels[0].height)
        guard end.x.isFinite, end.y.isFinite, end.x >= -0.5, end.y >= -0.5, end.x <= w - 0.5, end.y <= h - 0.5,
              residual <= config.maxResidual else { return nil }
        return (end, residual)
    }
}

// MARK: - Ajustement d'un mouvement

public enum MotionFit {

    public struct Result: Equatable, Sendable {
        /// Transformation de `from` vers `to`.
        public var transform: Affine2D
        public var inliers: Int
        public var total: Int
        /// Écart quadratique moyen des points gardés (unités des points).
        public var rms: Double
    }

    /// Similarité q ≈ s·R·p + t (repère isotrope, ex. pixels), robuste : hypothèses à deux paires (jeu fixe et
    /// déterministe d'au plus 3 n paires), on garde celle qui explique le plus de paires à moins de `threshold`,
    /// puis `rounds` passes de moindres carrés sur ses paires cohérentes. Résiste à une forte part de faux
    /// appariements groupés (fond, main). nil si moins de 3 paires utilisables ou moins de 3 cohérentes.
    public static func similarity(from p: [NPoint], to q: [NPoint], threshold: Double = 0.75,
                                  rounds: Int = 3) -> Result? {
        let count = min(p.count, q.count)
        let index = (0..<count).filter { p[$0].x.isFinite && p[$0].y.isFinite && q[$0].x.isFinite && q[$0].y.isFinite }
        let n = index.count
        guard n >= 3, threshold > 0 else { return nil }
        func residual(_ t: Affine2D, _ k: Int) -> Double { t.apply(p[k]).distance(to: q[k]) }
        func inliers(_ t: Affine2D) -> [Int] { index.filter { residual(t, $0) < threshold } }
        // 1) Hypothèses à deux paires.
        let offsets = Array(Set([max(1, n / 2), max(1, n / 3), max(1, n / 4) + 1])).sorted()
        var best: (count: Int, cost: Double, transform: Affine2D)?
        for i in 0..<n {
            for offset in offsets {
                let j = (i + offset) % n
                guard j != i else { continue }
                let pi = p[index[i]], pj = p[index[j]], qi = q[index[i]], qj = q[index[j]]
                let dpx = pj.x - pi.x, dpy = pj.y - pi.y
                let den = dpx * dpx + dpy * dpy
                guard den > 1e-12 else { continue }
                let dqx = qj.x - qi.x, dqy = qj.y - qi.y
                let a = (dqx * dpx + dqy * dpy) / den, b = (dqy * dpx - dqx * dpy) / den
                let t = Affine2D(a: a, b: -b, c: b, d: a, tx: qi.x - (a * pi.x - b * pi.y),
                                 ty: qi.y - (b * pi.x + a * pi.y))
                guard t.isFinite else { continue }
                var hits = 0
                var cost = 0.0
                for k in index {
                    let r = residual(t, k)
                    if r < threshold {
                        hits += 1
                        cost += r
                    }
                }
                if best == nil || hits > best!.count || (hits == best!.count && cost < best!.cost) {
                    best = (hits, cost, t)
                }
            }
        }
        guard var transform = best?.transform else { return nil }
        // 2) Moindres carrés sur les paires cohérentes, jusqu'à stabilité.
        var kept = inliers(transform)
        for _ in 0..<max(0, rounds) {
            guard kept.count >= 3, let t = leastSquares(p, q, kept) else { break }
            transform = t
            let next = inliers(t)
            if next == kept { break }
            kept = next
        }
        guard kept.count >= 3 else { return nil }
        var s2 = 0.0
        for k in kept {
            let r = residual(transform, k)
            s2 += r * r
        }
        return Result(transform: transform, inliers: kept.count, total: n, rms: (s2 / Double(kept.count)).squareRoot())
    }

    /// Translation médiane (repli quand il y a trop peu de points pour une similarité). nil sans paire.
    public static func translation(from p: [NPoint], to q: [NPoint]) -> Result? {
        let count = min(p.count, q.count)
        var dxs: [Double] = [], dys: [Double] = []
        for i in 0..<count where p[i].x.isFinite && p[i].y.isFinite && q[i].x.isFinite && q[i].y.isFinite {
            dxs.append(q[i].x - p[i].x)
            dys.append(q[i].y - p[i].y)
        }
        guard !dxs.isEmpty else { return nil }
        dxs.sort()
        dys.sort()
        let t = Affine2D.translation(dxs[dxs.count / 2], dys[dys.count / 2])
        var inliers = 0
        var s2 = 0.0
        for i in 0..<count {
            let d = t.apply(p[i]).distance(to: q[i])
            if d < 1.5 {
                inliers += 1
                s2 += d * d
            }
        }
        return Result(transform: t, inliers: inliers, total: dxs.count,
                      rms: inliers > 0 ? (s2 / Double(inliers)).squareRoot() : .infinity)
    }

    /// Moindres carrés fermés d'une similarité sur les paires `index`.
    private static func leastSquares(_ p: [NPoint], _ q: [NPoint], _ index: [Int]) -> Affine2D? {
        var pmx = 0.0, pmy = 0.0, qmx = 0.0, qmy = 0.0
        for i in index {
            pmx += p[i].x; pmy += p[i].y
            qmx += q[i].x; qmy += q[i].y
        }
        let n = Double(index.count)
        pmx /= n; pmy /= n; qmx /= n; qmy /= n
        var sxx = 0.0, sa = 0.0, sb = 0.0
        for i in index {
            let px = p[i].x - pmx, py = p[i].y - pmy
            let qx = q[i].x - qmx, qy = q[i].y - qmy
            sxx += px * px + py * py
            sa += px * qx + py * qy
            sb += px * qy - py * qx
        }
        guard sxx > 1e-12 else { return nil }
        let a = sa / sxx, b = sb / sxx
        // q = [a −b; b a] p + t
        let t = Affine2D(a: a, b: -b, c: b, d: a, tx: qmx - (a * pmx - b * pmy), ty: qmy - (b * pmx + a * pmy))
        return t.isFinite ? t : nil
    }
}
