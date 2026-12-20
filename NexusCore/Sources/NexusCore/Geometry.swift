import Foundation

// MARK: - NPoint

/// Point dans le repère « image normalisé » du cœur :
/// origine en HAUT à gauche, x vers la droite, y vers le BAS, valeurs usuelles dans [0,1].
public struct NPoint: Equatable, Hashable, Sendable, Codable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = NPoint(x: 0, y: 0)

    public func distance(to other: NPoint) -> Double {
        let dx = x - other.x
        let dy = y - other.y
        return (dx * dx + dy * dy).squareRoot()
    }

    public static func + (l: NPoint, r: NPoint) -> NPoint {
        NPoint(x: l.x + r.x, y: l.y + r.y)
    }

    public static func - (l: NPoint, r: NPoint) -> NPoint {
        NPoint(x: l.x - r.x, y: l.y - r.y)
    }

    public static func * (l: NPoint, s: Double) -> NPoint {
        NPoint(x: l.x * s, y: l.y * s)
    }

    public static func midpoint(_ a: NPoint, _ b: NPoint) -> NPoint {
        NPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    }

    /// Norme du vecteur (distance à l'origine).
    public var length: Double { (x * x + y * y).squareRoot() }
}

// MARK: - NSize

public struct NSize: Equatable, Hashable, Sendable, Codable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public static let zero = NSize(width: 0, height: 0)
}

// MARK: - NRect

/// Rectangle aligné sur les axes ; (x, y) est le coin HAUT-gauche dans le repère du cœur.
public struct NRect: Equatable, Hashable, Sendable, Codable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(center: NPoint, width: Double, height: Double) {
        self.init(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
    }

    /// Rectangle normalisé (largeur/hauteur positives) depuis deux coins quelconques.
    public init(corner a: NPoint, corner b: NPoint) {
        self.init(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    public static let zero = NRect(x: 0, y: 0, width: 0, height: 0)
    public static let unit = NRect(x: 0, y: 0, width: 1, height: 1)

    public var minX: Double { min(x, x + width) }
    public var maxX: Double { max(x, x + width) }
    public var minY: Double { min(y, y + height) }
    public var maxY: Double { max(y, y + height) }
    public var center: NPoint { NPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2) }
    public var area: Double { (maxX - minX) * (maxY - minY) }

    /// Inclusif sur les bords.
    public func contains(_ p: NPoint) -> Bool {
        p.x >= minX && p.x <= maxX && p.y >= minY && p.y <= maxY
    }

    /// Intersection, `nil` si elle est vide (aire nulle).
    public func intersection(_ other: NRect) -> NRect? {
        let x0 = max(minX, other.minX)
        let y0 = max(minY, other.minY)
        let x1 = min(maxX, other.maxX)
        let y1 = min(maxY, other.maxY)
        guard x1 > x0, y1 > y0 else { return nil }
        return NRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Intersection sur union, dans [0,1].
    public func iou(_ other: NRect) -> Double {
        guard let inter = intersection(other) else { return 0 }
        let union = area + other.area - inter.area
        guard union > 0 else { return 0 }
        return min(1, max(0, inter.area / union))
    }

    /// Rectangle borné à [0,1]×[0,1] (largeur/hauteur nulles si entièrement dehors).
    public func clampedToUnit() -> NRect {
        let x0 = Self.clamp01(minX)
        let y0 = Self.clamp01(minY)
        let x1 = Self.clamp01(maxX)
        let y1 = Self.clamp01(maxY)
        return NRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }

    /// Rétrécit (dx, dy > 0) ou agrandit (< 0) de chaque côté. Ne devient jamais négatif :
    /// un retrait trop grand donne un rectangle de taille nulle centré.
    public func insetBy(dx: Double, dy: Double) -> NRect {
        let c = center
        let w = max(0, (maxX - minX) - 2 * dx)
        let h = max(0, (maxY - minY) - 2 * dy)
        return NRect(center: c, width: w, height: h)
    }

    /// Indique si toutes les valeurs sont finies et la taille positive.
    public var isValid: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite && width > 0 && height > 0
    }

    private static func clamp01(_ v: Double) -> Double { min(1, max(0, v)) }
}

// MARK: - AspectFillMapper

/// Conversion entre repère image normalisé (haut-gauche) et points de la vue (points UIKit), mode aspect-fill.
///
/// En aspect-fill, l'image est agrandie jusqu'à couvrir toute la vue puis centrée : les bandes
/// qui dépassent sont rognées. Un point de la vue tombe donc toujours dans l'image, mais un point
/// normalisé proche du bord peut se trouver hors de la vue.
public struct AspectFillMapper: Equatable, Sendable {
    /// Taille en pixels de l'image droite analysée (ex. 720×1280 en portrait).
    public var imageSize: NSize
    /// Taille de la vue en points.
    public var viewSize: NSize

    public init(imageSize: NSize, viewSize: NSize) {
        self.imageSize = imageSize
        self.viewSize = viewSize
    }

    private var isDegenerate: Bool {
        !(imageSize.width > 0 && imageSize.height > 0 && viewSize.width > 0 && viewSize.height > 0)
    }

    /// max(vw/iw, vh/ih) ; 1 si une des tailles est nulle (cas dégénéré, pour éviter les divisions par zéro).
    public var scale: Double {
        guard !isDegenerate else { return 1 }
        return max(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
    }

    /// Taille de l'image affichée, en points (≥ taille de la vue).
    public var displayedImageSize: NSize {
        NSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    /// Décalage du coin haut-gauche de l'image affichée par rapport à la vue (≤ 0 en aspect-fill).
    public var offset: NPoint {
        let d = displayedImageSize
        return NPoint(x: (viewSize.width - d.width) / 2, y: (viewSize.height - d.height) / 2)
    }

    /// Partie de l'image (en coordonnées normalisées) réellement visible dans la vue.
    public var visibleNormalizedRect: NRect {
        normalized(fromViewRect: NRect(x: 0, y: 0, width: viewSize.width, height: viewSize.height))
    }

    public func viewPoint(fromNormalized p: NPoint) -> NPoint {
        let d = displayedImageSize
        let o = offset
        return NPoint(x: o.x + p.x * d.width, y: o.y + p.y * d.height)
    }

    /// Peut sortir de [0,1] si le point de la vue est hors de l'image (impossible en aspect-fill
    /// à l'intérieur de la vue, possible pour un point hors de la vue).
    public func normalized(fromViewPoint p: NPoint) -> NPoint {
        let d = displayedImageSize
        let o = offset
        guard d.width > 0, d.height > 0 else { return .zero }
        return NPoint(x: (p.x - o.x) / d.width, y: (p.y - o.y) / d.height)
    }

    public func viewRect(fromNormalized r: NRect) -> NRect {
        let a = viewPoint(fromNormalized: NPoint(x: r.minX, y: r.minY))
        let b = viewPoint(fromNormalized: NPoint(x: r.maxX, y: r.maxY))
        return NRect(corner: a, corner: b)
    }

    public func normalized(fromViewRect r: NRect) -> NRect {
        let a = normalized(fromViewPoint: NPoint(x: r.minX, y: r.minY))
        let b = normalized(fromViewPoint: NPoint(x: r.maxX, y: r.maxY))
        return NRect(corner: a, corner: b)
    }
}
