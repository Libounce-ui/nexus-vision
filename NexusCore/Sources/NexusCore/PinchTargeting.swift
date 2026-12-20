import Foundation

// MARK: - Zone de la main

/// Zone occupée par une main à l'image (boîte englobante des articulations agrandie de 15 %).
public struct HandRegion: Equatable, Sendable {
    public var box: NRect

    /// Boîte englobante des articulations connues, agrandie de 15 % (7,5 % de chaque côté) ; `.zero` sans point.
    public init(pose: HandPose) {
        guard let b = pose.boundingBox else {
            box = .zero
            return
        }
        let w = b.maxX - b.minX
        let h = b.maxY - b.minY
        box = b.insetBy(dx: -0.075 * w, dy: -0.075 * h)
    }

    public init(box: NRect) {
        self.box = box
    }

    /// Fraction de `rect` couverte par la main, dans [0,1] (0 si `rect` est vide).
    public func coverage(of rect: NRect) -> Double {
        let a = rect.area
        guard a > 0, let inter = box.intersection(rect) else { return 0 }
        return min(1, max(0, inter.area / a))
    }
}

// MARK: - Visée par pincement

/// Visée d'un objet à la main : point visé, « préparation » du pincement et choix de la piste visée.
public enum PinchTargeter {
    /// Rapport pouce-index / taille de main au-dessous duquel la préparation vaut 1 (doigts joints).
    public static let touchingRatio = 0.10
    /// Rapport au-dessus duquel la préparation vaut 0 (main ouverte).
    public static let openRatio = 1.10
    /// Couverture par une main à partir de laquelle une boîte peut être exclue.
    public static let handCoverageLimit = 0.5
    /// Une boîte couverte par la main n'est exclue que si elle ressemble à la main elle-même : IoU avec la zone de
    /// la main ≥ ce seuil pour une proposition sans classe (classIndex −1)…
    public static let proposalHandIoU = 0.4
    /// … et ≥ ce seuil pour une détection classée (le détecteur prend parfois la main pour une télécommande).
    /// Un objet tenu ou pincé, plus petit que la main, reste donc visable.
    public static let classifiedHandIoU = 0.6

    /// Milieu pouce-index ; `nil` si l'un des deux bouts manque.
    public static func aimPoint(_ pose: HandPose) -> NPoint? {
        guard let t = pose[.thumbTip], let i = pose[.indexTip] else { return nil }
        return NPoint.midpoint(t, i)
    }

    /// Taille de main robuste : poignet → base du majeur, à défaut poignet → base de l'index, à défaut largeur de
    /// paume (base de l'index → base de l'auriculaire). `nil` si rien n'est calculable.
    public static func handScale(_ pose: HandPose) -> Double? {
        if let s = pose.handScale { return s }
        if let w = pose[.wrist], let i = pose[.indexMCP] {
            let d = w.distance(to: i)
            if d > 1e-6 { return d }
        }
        if let i = pose[.indexMCP], let l = pose[.littleMCP] {
            let d = i.distance(to: l)
            if d > 1e-6 { return d }
        }
        return nil
    }

    /// 0 main ouverte … 1 doigts joints. Distance pouce-index divisée par la taille de la main (fonctionne pour une
    /// main loin de la caméra), puis linéaire entre `openRatio` (0) et `touchingRatio` (1). 0 si incalculable.
    public static func readiness(_ pose: HandPose) -> Double {
        guard let s = handScale(pose), let t = pose[.thumbTip], let i = pose[.indexTip] else { return 0 }
        let ratio = t.distance(to: i) / s
        guard ratio.isFinite else { return 0 }
        let r = (openRatio - ratio) / (openRatio - touchingRatio)
        return max(0, min(1, r))
    }

    /// Objet visé : exclut « person » et les boîtes couvertes ≥ 50 % par une main quand elles ressemblent à la main
    /// elle-même (voir `isCoveredByHand`) ; préfère la plus petite boîte contenant le point, sinon la plus proche (distance
    /// au bord) dans `radius`, à égalité la plus petite. `nil` sinon.
    public static func target(point: NPoint, tracks: [ObjectTrack], hands: [HandRegion], radius: Double = 0.10) -> ObjectTrack? {
        let candidates = tracks.filter { t in
            guard Vocabulary.normalizedCOCO(t.label) != "person", t.box.isValid else { return false }
            return !isCoveredByHand(t.box, isProposal: t.classIndex < 0, hands: hands)
        }

        var inside: ObjectTrack?
        var insideArea = Double.infinity
        for t in candidates where t.box.contains(point) {
            if t.box.area < insideArea {
                inside = t
                insideArea = t.box.area
            }
        }
        if let found = inside { return found }

        var nearest: ObjectTrack?
        var nearestDistance = Double.infinity
        var nearestArea = Double.infinity
        for t in candidates {
            let d = SelectionResolver.distance(from: point, to: t.box)
            guard d <= radius else { continue }
            if d < nearestDistance || (d == nearestDistance && t.box.area < nearestArea) {
                nearest = t
                nearestDistance = d
                nearestArea = t.box.area
            }
        }
        return nearest
    }

    /// Vrai si une main couvre ≥ 50 % de la boîte ET que la boîte ressemble à la main (IoU avec la zone de la main
    /// ≥ `proposalHandIoU` pour une proposition, ≥ `classifiedHandIoU` pour une détection classée).
    public static func isCoveredByHand(_ box: NRect, isProposal: Bool = true, hands: [HandRegion]) -> Bool {
        let minIoU = isProposal ? proposalHandIoU : classifiedHandIoU
        for h in hands where h.box.area > 0 {
            if h.coverage(of: box) >= handCoverageLimit && h.box.iou(box) >= minIoU {
                return true
            }
        }
        return false
    }

    /// Points négatifs pour SAM (≤ 8) : articulations éloignées du point de pincement, pour ne pas segmenter les
    /// doigts. Les bouts du pouce et de l'index (autour du point positif) ne sont jamais inclus.
    public static func negativePoints(_ pose: HandPose) -> [NPoint] {
        let order: [HandJoint] = [
            .middleTip, .ringTip, .littleTip, .wrist, .indexPIP, .thumbIP, .middlePIP, .ringPIP,
            .littlePIP, .middleMCP, .indexMCP, .thumbMP,
        ]
        var out: [NPoint] = []
        for j in order {
            guard let p = pose[j], p.x.isFinite, p.y.isFinite else { continue }
            out.append(p)
            if out.count == 8 { break }
        }
        return out
    }
}
