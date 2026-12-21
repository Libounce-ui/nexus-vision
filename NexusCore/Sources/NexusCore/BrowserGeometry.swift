import Foundation

// v0.5 navigateur — géométrie des fenêtres web flottantes (Swift pur, testé par `swift test`).
//
// Repères :
//  • « écran » : points de la vue plein écran (origine en HAUT à gauche, y vers le BAS), c'est-à-dire le repère
//    de sortie de `AspectFillMapper.viewPoint` (la vue caméra et le calque du navigateur ignorent tous deux les
//    zones sûres) ;
//  • « cadre » (local) : points de la fenêtre AVANT échelle et inclinaison, origine en haut à gauche du cadre,
//    barre de titre comprise (0…largeur × 0…hauteur) ;
//  • « contenu » : points de la page web, origine en haut à gauche de la zone web (sous la barre de titre).
//
// Projection (identique au rendu de l'app) : le cadre est centré sur `center`, mis à l'échelle `scale`, tourné
// de `tiltX` autour de l'axe horizontal puis de `tiltY` autour de l'axe vertical, puis projeté en perspective
// depuis un œil placé à `perspectiveDistance` points devant l'écran. L'app rend exactement cette transformation
// (`tiltHomography` en `projectionEffect`, puis `scaleEffect(scale)` autour du centre), si bien que le test de
// position des mains (`unproject`) tombe exactement sous ce qui est dessiné.

// MARK: - Homographie 3×3

/// Homographie plane 3×3, convention « vecteur ligne » de Core Animation et SwiftUI : [x y 1] · M = [X Y W],
/// point projeté (X/W, Y/W). `m` est rangée ligne par ligne (m11 m12 m13 m21 … m33).
public struct BrowserHomography: Equatable, Sendable {
    public var m: [Double]

    public init(_ m: [Double]) {
        precondition(m.count == 9, "BrowserHomography : 9 coefficients attendus")
        self.m = m
    }

    public static let identity = BrowserHomography([1, 0, 0, 0, 1, 0, 0, 0, 1])

    /// Composante homogène W d'un point (> 0 devant l'œil).
    public func w(_ p: NPoint) -> Double {
        p.x * m[2] + p.y * m[5] + m[8]
    }

    /// Point transformé ; `nil` si W est nul, négatif (derrière l'œil) ou non fini.
    public func apply(_ p: NPoint) -> NPoint? {
        let X = p.x * m[0] + p.y * m[3] + m[6]
        let Y = p.x * m[1] + p.y * m[4] + m[7]
        let W = w(p)
        guard W.isFinite, W > 1e-9 else { return nil }
        let out = NPoint(x: X / W, y: Y / W)
        guard out.x.isFinite, out.y.isFinite else { return nil }
        return out
    }

    public var determinant: Double {
        m[0] * (m[4] * m[8] - m[5] * m[7])
            - m[1] * (m[3] * m[8] - m[5] * m[6])
            + m[2] * (m[3] * m[7] - m[4] * m[6])
    }

    /// Inverse (adjointe / déterminant) ; `nil` si la matrice est singulière.
    public func inverted() -> BrowserHomography? {
        let det = determinant
        guard det.isFinite, abs(det) > 1e-12 else { return nil }
        let a = m
        let inv: [Double] = [
            (a[4] * a[8] - a[5] * a[7]) / det,
            (a[2] * a[7] - a[1] * a[8]) / det,
            (a[1] * a[5] - a[2] * a[4]) / det,
            (a[5] * a[6] - a[3] * a[8]) / det,
            (a[0] * a[8] - a[2] * a[6]) / det,
            (a[2] * a[3] - a[0] * a[5]) / det,
            (a[3] * a[7] - a[4] * a[6]) / det,
            (a[1] * a[6] - a[0] * a[7]) / det,
            (a[0] * a[4] - a[1] * a[3]) / det,
        ]
        return BrowserHomography(inv)
    }

    /// Les 16 coefficients d'un `CATransform3D` équivalent (m11 … m44), pour un point d'entrée de z nul :
    /// la colonne z est neutre, la colonne w porte la perspective.
    public var transform3DComponents: [Double] {
        [m[0], m[1], 0, m[2],
         m[3], m[4], 0, m[5],
         0, 0, 1, 0,
         m[6], m[7], 0, m[8]]
    }
}

// MARK: - Mise en page de la barre de titre

/// Contrôle de la barre de titre d'une fenêtre web (positions fixes, partagées par le rendu et le test des mains).
public struct BrowserChromeControl: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable, Codable {
        case close, back, forward, reload, address, customize
    }

    public var kind: Kind
    /// Rectangle dans le repère du cadre (points, avant échelle).
    public var rect: NRect

    public init(kind: Kind, rect: NRect) {
        self.kind = kind
        self.rect = rect
    }
}

public enum BrowserChromeLayout {
    /// Hauteur de la barre de titre (points du cadre).
    public static let titleBarHeight = 52.0
    /// Côté de la poignée de redimensionnement (coin bas-droit).
    public static let handleSize = 44.0
    /// Rayon des coins de la fenêtre.
    public static let cornerRadius = 24.0
    static let padding = 6.0
    static let button = 40.0
    static let gap = 2.0
    /// En dessous de cette largeur, le bouton « suivant » disparaît (place de la barre d'adresse).
    public static let compactWidth = 440.0

    /// Contrôles pour une largeur de cadre donnée : fermer, précédent, (suivant), recharger, adresse, personnaliser.
    public static func controls(width: Double) -> [BrowserChromeControl] {
        let w = max(width, 1)
        let y = (titleBarHeight - button) / 2
        var out: [BrowserChromeControl] = []
        var x = padding
        func add(_ kind: BrowserChromeControl.Kind) {
            out.append(BrowserChromeControl(kind: kind, rect: NRect(x: x, y: y, width: button, height: button)))
            x += button + gap
        }
        add(.close)
        add(.back)
        if w >= compactWidth { add(.forward) }
        add(.reload)
        let customizeX = w - padding - button
        let addressX = x + 4
        let addressWidth = max(40, customizeX - 6 - addressX)
        out.append(BrowserChromeControl(kind: .address, rect: NRect(x: addressX, y: y, width: addressWidth, height: button)))
        out.append(BrowserChromeControl(kind: .customize, rect: NRect(x: customizeX, y: y, width: button, height: button)))
        return out
    }
}

// MARK: - Zone touchée

/// Partie d'une fenêtre sous un point.
public enum BrowserHitRegion: Equatable, Sendable {
    /// Barre de titre hors contrôles : saisir pour déplacer.
    case titleBar
    /// Bouton ou champ de la barre de titre.
    case control(BrowserChromeControl.Kind)
    /// Page web ; point dans le repère du contenu.
    case content(NPoint)
    /// Poignée de redimensionnement (coin bas-droit).
    case resizeHandle
    /// Bordure élargie autour de la fenêtre (marge de tolérance) : saisir pour déplacer.
    case edge

    /// Les zones qui déplacent la fenêtre quand on les saisit.
    public var isGrabArea: Bool {
        switch self {
        case .titleBar, .edge, .control: return true
        case .content, .resizeHandle: return false
        }
    }
}

// MARK: - Transformation d'une fenêtre

/// Position, taille, distance (échelle), inclinaison et opacité d'une fenêtre web flottante.
public struct BrowserWindowTransform: Equatable, Hashable, Sendable, Codable {
    /// Centre du cadre, repère écran (points).
    public var center: NPoint
    /// Taille du cadre (points, barre de titre comprise), AVANT échelle : c'est la taille de mise en page de la page.
    public var size: NSize
    /// « Distance » : échelle visuelle (1 = taille réelle, < 1 = plus loin).
    public var scale: Double
    /// Inclinaison autour de l'axe horizontal, en degrés ; > 0 : le haut s'éloigne.
    public var tiltX: Double
    /// Inclinaison autour de l'axe vertical, en degrés ; > 0 : le bord droit s'éloigne.
    public var tiltY: Double
    /// Opacité de la fenêtre (0,35…1).
    public var opacity: Double

    public static let minWidth = 320.0
    public static let maxWidth = 1400.0
    public static let minHeight = 260.0
    public static let maxHeight = 1200.0
    public static let minScale = 0.5
    public static let maxScale = 1.6
    public static let maxTilt = 35.0
    public static let minOpacity = 0.35

    public init(center: NPoint, size: NSize, scale: Double = 1, tiltX: Double = 0, tiltY: Double = 0, opacity: Double = 1) {
        self.center = center
        self.size = size
        self.scale = scale
        self.tiltX = tiltX
        self.tiltY = tiltY
        self.opacity = opacity
    }

    /// Valeurs bornées ; une valeur non finie est remplacée par la valeur neutre.
    public func sanitized() -> BrowserWindowTransform {
        func clamp(_ v: Double, _ lo: Double, _ hi: Double, _ fallback: Double) -> Double {
            guard v.isFinite else { return fallback }
            return min(hi, max(lo, v))
        }
        var t = self
        t.center = NPoint(x: center.x.isFinite ? center.x : 0, y: center.y.isFinite ? center.y : 0)
        t.size = NSize(width: clamp(size.width, Self.minWidth, Self.maxWidth, 560),
                       height: clamp(size.height, Self.minHeight, Self.maxHeight, 640))
        t.scale = clamp(scale, Self.minScale, Self.maxScale, 1)
        t.tiltX = clamp(tiltX, -Self.maxTilt, Self.maxTilt, 0)
        t.tiltY = clamp(tiltY, -Self.maxTilt, Self.maxTilt, 0)
        t.opacity = clamp(opacity, Self.minOpacity, 1, 1)
        return t
    }

    /// Vrai si la fenêtre est à plat (aucune inclinaison).
    public var isFlat: Bool { abs(tiltX) < 1e-9 && abs(tiltY) < 1e-9 }

    /// Distance de l'œil à l'écran (points). Assez grande pour que tout le cadre reste devant l'œil
    /// (W ≥ 0,7 pour 35° d'inclinaison) ; proportionnelle à la taille affichée : même « force » de perspective
    /// quelle que soit la taille.
    public var perspectiveDistance: Double {
        max(900, 2.4 * max(size.width, size.height) * max(scale, 0.01))
    }

    /// Coin haut-gauche du cadre NON transformé, repère écran (là où SwiftUI le pose avant les effets).
    public var frameOrigin: NPoint {
        NPoint(x: center.x - size.width / 2, y: center.y - size.height / 2)
    }

    /// Inclinaison seule, dans le repère du cadre (échelle 1, distance de l'œil divisée par l'échelle) : c'est la
    /// matrice que l'app passe à `projectionEffect` ; `scaleEffect(scale)` autour du centre complète le rendu.
    /// (Une perspective de distance d appliquée après l'échelle s équivaut à une perspective de distance d/s
    /// appliquée avant, suivie de l'échelle.)
    public var tiltHomography: BrowserHomography {
        Self.homography(width: size.width, height: size.height, scale: 1,
                        tiltX: tiltX, tiltY: tiltY,
                        distance: perspectiveDistance / max(scale, 0.01))
    }

    /// Transformation complète dans le repère du cadre (échelle comprise) : point du cadre → point du cadre projeté.
    public var frameHomography: BrowserHomography {
        Self.homography(width: size.width, height: size.height, scale: scale,
                        tiltX: tiltX, tiltY: tiltY, distance: perspectiveDistance)
    }

    /// Point du cadre → point de l'écran ; `nil` si le point passe derrière l'œil (impossible dans les bornes).
    public func project(_ local: NPoint) -> NPoint? {
        guard let p = frameHomography.apply(local) else { return nil }
        let o = frameOrigin
        return NPoint(x: p.x + o.x, y: p.y + o.y)
    }

    /// Point de l'écran → point du cadre (inverse exact de `project`) ; `nil` si incalculable.
    public func unproject(_ screen: NPoint) -> NPoint? {
        guard let inv = frameHomography.inverted() else { return nil }
        let o = frameOrigin
        let p = NPoint(x: screen.x - o.x, y: screen.y - o.y)
        // Rayon de vue qui ne coupe pas le plan de la fenêtre devant l'œil : rien à toucher.
        guard let local = inv.apply(p) else { return nil }
        guard frameHomography.w(local) > 1e-9 else { return nil }
        return local
    }

    /// Les 4 coins à l'écran (haut-gauche, haut-droit, bas-droit, bas-gauche).
    public var screenCorners: [NPoint] {
        let w = size.width, h = size.height
        let locals = [NPoint(x: 0, y: 0), NPoint(x: w, y: 0), NPoint(x: w, y: h), NPoint(x: 0, y: h)]
        return locals.map { project($0) ?? center }
    }

    /// Rectangle englobant à l'écran.
    public var screenBounds: NRect {
        let c = screenCorners
        let xs = c.map { $0.x }, ys = c.map { $0.y }
        return NRect(x: xs.min() ?? center.x, y: ys.min() ?? center.y,
                     width: (xs.max() ?? center.x) - (xs.min() ?? center.x),
                     height: (ys.max() ?? center.y) - (ys.min() ?? center.y))
    }

    /// Quadrilatère d'un rectangle du cadre à l'écran (pour surligner un contrôle).
    public func screenQuad(of rect: NRect) -> [NPoint] {
        let locals = [NPoint(x: rect.minX, y: rect.minY), NPoint(x: rect.maxX, y: rect.minY),
                      NPoint(x: rect.maxX, y: rect.maxY), NPoint(x: rect.minX, y: rect.maxY)]
        return locals.compactMap { project($0) }
    }

    /// Taille de la zone web (sous la barre de titre).
    public var contentSize: NSize {
        NSize(width: size.width, height: max(0, size.height - BrowserChromeLayout.titleBarHeight))
    }

    /// Zone sous un point de l'écran ; `margin` (points du cadre) élargit la fenêtre d'une bordure « saisissable ».
    public func hitTest(_ screen: NPoint, margin: Double = 0) -> BrowserHitRegion? {
        guard let p = unproject(screen) else { return nil }
        let w = size.width, h = size.height
        let m = max(0, margin)
        guard p.x >= -m, p.x <= w + m, p.y >= -m, p.y <= h + m else { return nil }
        if p.x < 0 || p.x > w || p.y < 0 || p.y > h { return .edge }
        if p.y < BrowserChromeLayout.titleBarHeight {
            for c in BrowserChromeLayout.controls(width: w) where c.rect.contains(p) {
                return .control(c.kind)
            }
            return .titleBar
        }
        let hs = BrowserChromeLayout.handleSize
        if p.x >= w - hs && p.y >= h - hs { return .resizeHandle }
        return .content(NPoint(x: p.x, y: p.y - BrowserChromeLayout.titleBarHeight))
    }

    /// Centre ramené pour qu'au moins `minVisible` points de la barre de titre restent à l'écran (la fenêtre reste
    /// attrapable). Repère écran, approximation par le rectangle englobant.
    public func keepingReachable(in viewport: NSize, minVisible: Double = 90) -> BrowserWindowTransform {
        guard viewport.width > 0, viewport.height > 0 else { return self }
        var t = self
        let b = screenBounds
        let keep = min(minVisible, b.width / 2, b.height / 2)
        var dx = 0.0, dy = 0.0
        if b.maxX < keep { dx = keep - b.maxX }
        if b.minX > viewport.width - keep { dx = (viewport.width - keep) - b.minX }
        // Verticalement on garde la barre de titre (haut de la fenêtre) dans l'écran.
        let barTop = b.minY
        if barTop < 0 { dy = -barTop }
        if barTop > viewport.height - keep { dy = (viewport.height - keep) - barTop }
        t.center = NPoint(x: center.x + dx, y: center.y + dy)
        return t
    }

    /// Fenêtre par défaut, centrée dans la vue, taille bornée à 92 % de la vue.
    public static func centered(in viewport: NSize, size: NSize, scale: Double = 1, tiltX: Double = 0,
                                tiltY: Double = 0, opacity: Double = 1) -> BrowserWindowTransform {
        let vw = viewport.width > 0 ? viewport.width : 1024
        let vh = viewport.height > 0 ? viewport.height : 768
        let w = min(size.width, max(minWidth, vw * 0.92 / max(scale, 0.01)))
        let h = min(size.height, max(minHeight, vh * 0.80 / max(scale, 0.01)))
        return BrowserWindowTransform(center: NPoint(x: vw / 2, y: vh / 2), size: NSize(width: w, height: h),
                                      scale: scale, tiltX: tiltX, tiltY: tiltY, opacity: opacity).sanitized()
    }

    /// Homographie « cadre → cadre projeté » : centrage, échelle, Rx(tiltX), Ry(tiltY), perspective d, recentrage.
    static func homography(width W: Double, height H: Double, scale s: Double,
                           tiltX: Double, tiltY: Double, distance d: Double) -> BrowserHomography {
        let a = tiltX * Double.pi / 180
        let b = tiltY * Double.pi / 180
        let ca = cos(a), sa = sin(a), cb = cos(b), sb = sin(b)
        let dist = max(d, 1)
        // Chaque grandeur est une forme linéaire [coef de u, coef de v, constante] du point (u, v) du cadre.
        let x: [Double] = [s, 0, -s * W / 2]
        let y: [Double] = [0, s, -s * H / 2]
        func lin(_ p: Double, _ f: [Double], _ q: Double, _ g: [Double]) -> [Double] {
            [p * f[0] + q * g[0], p * f[1] + q * g[1], p * f[2] + q * g[2]]
        }
        // Rx(a) puis Ry(b), z vers l'œil (y vers le bas : le haut du cadre a y < 0).
        let x2 = lin(cb, x, sa * sb, y)
        let y2 = lin(0, x, ca, y)
        let z2 = lin(-sb, x, sa * cb, y)
        // w = 1 − z/d ; U = x2 + (W/2)·w ; V = y2 + (H/2)·w.
        let w: [Double] = [-z2[0] / dist, -z2[1] / dist, 1 - z2[2] / dist]
        let U = lin(1, x2, W / 2, w)
        let V = lin(1, y2, H / 2, w)
        // Convention vecteur ligne : ligne 0 = coefficients de u, ligne 1 = de v, ligne 2 = constantes.
        return BrowserHomography([U[0], V[0], w[0],
                                  U[1], V[1], w[1],
                                  U[2], V[2], w[2]])
    }
}
