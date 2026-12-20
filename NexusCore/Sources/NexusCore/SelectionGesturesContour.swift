import Foundation

// Contour qui suit l'objet sélectionné (v0.4) : entre deux segmentations (SAM 2 ou repli Vision), le
// dernier contour est exprimé relativement à la boîte suivie et la suit (translation + échelle) ; un nouveau
// contour remplace l'ancien par un fondu court (pas de saut). Swift pur, testé par `swift test`.

// MARK: - Outils de contour

public enum ContourMath {
    /// Rééchantillonne un contour fermé en `count` points régulièrement espacés le long du périmètre.
    /// Renvoie le contour tel quel s'il a moins de 3 points ou un périmètre nul.
    public static func resample(_ points: [NPoint], count: Int) -> [NPoint] {
        let pts = points.filter { $0.x.isFinite && $0.y.isFinite }
        guard pts.count >= 3, count >= 3 else { return pts }
        let n = pts.count
        var lengths: [Double] = []
        lengths.reserveCapacity(n)
        var perimeter = 0.0
        for i in 0..<n {
            let d = pts[i].distance(to: pts[(i + 1) % n])
            lengths.append(d)
            perimeter += d
        }
        guard perimeter > 1e-12 else { return pts }
        let step = perimeter / Double(count)
        var out: [NPoint] = []
        out.reserveCapacity(count)
        var segment = 0
        var segmentStart = 0.0   // abscisse curviligne du début du segment courant
        for k in 0..<count {
            let s = Double(k) * step
            while segment < n - 1 && segmentStart + lengths[segment] < s {
                segmentStart += lengths[segment]
                segment += 1
            }
            let a = pts[segment]
            let b = pts[(segment + 1) % n]
            let l = lengths[segment]
            let u = l > 1e-12 ? min(1, max(0, (s - segmentStart) / l)) : 0
            out.append(NPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u))
        }
        return out
    }

    /// Réordonne `points` (même nombre de points que `reference`) pour coller au mieux à `reference` :
    /// meilleur décalage circulaire, dans le même sens ou en sens inverse (évite qu'un fondu « tourne »).
    public static func align(_ points: [NPoint], to reference: [NPoint]) -> [NPoint] {
        let n = points.count
        guard n >= 3, reference.count == n else { return points }
        let reversed = Array(points.reversed())
        var best = points
        var bestCost = Double.infinity
        for candidate in [points, reversed] {
            for shift in 0..<n {
                var cost = 0.0
                for i in 0..<n {
                    let p = candidate[(i + shift) % n]
                    let q = reference[i]
                    let dx = p.x - q.x, dy = p.y - q.y
                    cost += dx * dx + dy * dy
                    if cost >= bestCost { break }
                }
                if cost < bestCost {
                    bestCost = cost
                    var rotated: [NPoint] = []
                    rotated.reserveCapacity(n)
                    for i in 0..<n { rotated.append(candidate[(i + shift) % n]) }
                    best = rotated
                }
            }
        }
        return best
    }

    /// Exprime des points absolus relativement à une boîte (0…1 dans la boîte ; peut déborder).
    public static func relative(_ points: [NPoint], to box: NRect) -> [NPoint] {
        let w = max(box.width, 1e-9), h = max(box.height, 1e-9)
        return points.map { NPoint(x: ($0.x - box.minX) / w, y: ($0.y - box.minY) / h) }
    }

    /// Points relatifs → absolus dans une boîte.
    public static func absolute(_ points: [NPoint], in box: NRect) -> [NPoint] {
        points.map { NPoint(x: box.minX + $0.x * box.width, y: box.minY + $0.y * box.height) }
    }
}

// MARK: - Contour qui suit

/// Dernier contour connu de la cible, exprimé relativement à la boîte suivie au moment du calcul ;
/// `contour(in:now:)` le replace dans la boîte courante. Un nouveau contour arrive par un fondu de
/// `blendDuration` secondes depuis le contour affiché.
public struct ContourFollower: Equatable, Sendable {
    /// Nombre de points du contour rééchantillonné.
    public var pointCount: Int
    /// Durée du fondu entre deux contours (secondes).
    public var blendDuration: Double

    /// Boîte de référence du contour courant (boîte suivie à l'image du calcul).
    public private(set) var base: NRect?
    /// Contour cible, relatif à `base`.
    private var target: [NPoint] = []
    /// Contour de départ du fondu, relatif à `base`.
    private var start: [NPoint] = []
    private var blendStart: Double = -1e9

    public init(pointCount: Int = 96, blendDuration: Double = 0.25) {
        self.pointCount = max(3, pointCount)
        self.blendDuration = max(0, blendDuration)
    }

    public var isEmpty: Bool { target.isEmpty }

    public mutating func reset() {
        base = nil
        target = []
        start = []
        blendStart = -1e9
    }

    /// Nouveau contour (points absolus) calculé quand la boîte suivie valait `box`. Moins de 3 points : ignoré.
    public mutating func setContour(_ points: [NPoint], box: NRect, now: Double) {
        guard box.width > 1e-6, box.height > 1e-6 else { return }
        let sampled = ContourMath.resample(points, count: pointCount)
        guard sampled.count == pointCount else { return }
        let fresh = ContourMath.relative(sampled, to: box)
        if let old = base, !target.isEmpty {
            // Contour affiché à cet instant, ré-exprimé dans la nouvelle boîte de référence.
            let shown = ContourMath.absolute(blended(now: now), in: old)
            let shownRel = ContourMath.relative(shown, to: box)
            target = ContourMath.align(fresh, to: shownRel)
            start = shownRel
            blendStart = now
        } else {
            target = fresh
            start = fresh
            blendStart = now - blendDuration
        }
        base = box
    }

    /// Change de boîte de référence sans bouger le contour à l'écran (ex. rattachement à une piste du
    /// détecteur) : `oldBox` = boîte courante avant le changement, `newBox` = nouvelle boîte suivie.
    public mutating func rebase(from oldBox: NRect, to newBox: NRect) {
        guard base != nil, !target.isEmpty, oldBox.width > 1e-6, oldBox.height > 1e-6,
              newBox.width > 1e-6, newBox.height > 1e-6 else { return }
        target = ContourMath.relative(ContourMath.absolute(target, in: oldBox), to: newBox)
        start = ContourMath.relative(ContourMath.absolute(start, in: oldBox), to: newBox)
        base = newBox
    }

    /// Contour affiché dans la boîte courante (points absolus, repère image normalisé). Vide si aucun contour.
    public func contour(in box: NRect, now: Double) -> [NPoint] {
        guard !target.isEmpty, box.width > 1e-6, box.height > 1e-6 else { return [] }
        return ContourMath.absolute(blended(now: now), in: box)
    }

    /// Vrai pendant le fondu.
    public func isBlending(now: Double) -> Bool {
        blendDuration > 0 && now - blendStart < blendDuration
    }

    /// Faut-il recalculer le contour ? Oui sans contour, ou si la boîte a changé de forme (largeur ou hauteur
    /// hors de [0,8 ; 1,25] × la référence) ou s'est déplacée de plus de la moitié de sa taille (changement
    /// de point de vue : la simple translation/échelle ne suffit plus).
    public func needsRefresh(for box: NRect) -> Bool {
        guard let b = base, !target.isEmpty else { return true }
        guard b.width > 1e-6, b.height > 1e-6 else { return true }
        let rw = box.width / b.width
        let rh = box.height / b.height
        if rw < 0.8 || rw > 1.25 || rh < 0.8 || rh > 1.25 { return true }
        return box.center.distance(to: b.center) > 0.5 * max(b.width, b.height)
    }

    private func blended(now: Double) -> [NPoint] {
        guard start.count == target.count, blendDuration > 0 else { return target }
        let raw = (now - blendStart) / blendDuration
        guard raw < 1 else { return target }
        let u = max(0, raw)
        let s = u * u * (3 - 2 * u)   // smoothstep
        var out: [NPoint] = []
        out.reserveCapacity(target.count)
        for i in 0..<target.count {
            let a = start[i], b = target[i]
            out.append(NPoint(x: a.x + (b.x - a.x) * s, y: a.y + (b.y - a.y) * s))
        }
        return out
    }
}
