import Foundation

// Suivi du regard v0.5 — géométrie pure (Foundation seulement, nombres Double).
// Repères utilisés :
//  • D (appareil) : origine = centre optique de la caméra ARRIÈRE ; x = droite de l'interface, y = bas de
//    l'interface, z = vers l'intérieur de l'écran (on s'éloigne de l'utilisateur). Repère direct.
//    L'utilisateur est devant l'écran : z < 0. L'écran est le plan z = 0 (à ~5 mm près : épaisseur de l'appareil).
//  • S (écran) : comme D mais origine au coin haut-gauche de la zone d'affichage (orientation courante).
//  • H (tête) : repère de l'ancre du visage ARKit, normalisé pour que +z sorte du visage vers l'écran.
// Les conversions ARKit (simd) → ces types sont faites dans l'app ; ici tout est testable sans appareil.

// MARK: - Vecteurs et rotations

public struct GazeVec3: Equatable, Sendable, Codable {
    public var x: Double
    public var y: Double
    public var z: Double

    public init(_ x: Double, _ y: Double, _ z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }

    public static let zero = GazeVec3(0, 0, 0)

    public static func + (l: GazeVec3, r: GazeVec3) -> GazeVec3 { GazeVec3(l.x + r.x, l.y + r.y, l.z + r.z) }
    public static func - (l: GazeVec3, r: GazeVec3) -> GazeVec3 { GazeVec3(l.x - r.x, l.y - r.y, l.z - r.z) }
    public static func * (v: GazeVec3, s: Double) -> GazeVec3 { GazeVec3(v.x * s, v.y * s, v.z * s) }
    public static prefix func - (v: GazeVec3) -> GazeVec3 { GazeVec3(-v.x, -v.y, -v.z) }

    public func dot(_ o: GazeVec3) -> Double { x * o.x + y * o.y + z * o.z }

    public func cross(_ o: GazeVec3) -> GazeVec3 {
        GazeVec3(y * o.z - z * o.y, z * o.x - x * o.z, x * o.y - y * o.x)
    }

    public var length: Double { dot(self).squareRoot() }

    public var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite }

    /// Vecteur unitaire, nil si nul ou non fini.
    public func normalized() -> GazeVec3? {
        let l = length
        guard l > 1e-12, l.isFinite else { return nil }
        return self * (1 / l)
    }
}

/// Matrice 3×3 donnée par ses colonnes (images des axes x, y, z du repère source).
public struct GazeMat3: Equatable, Sendable, Codable {
    public var c0: GazeVec3
    public var c1: GazeVec3
    public var c2: GazeVec3

    public init(columns c0: GazeVec3, _ c1: GazeVec3, _ c2: GazeVec3) {
        self.c0 = c0
        self.c1 = c1
        self.c2 = c2
    }

    public static let identity = GazeMat3(columns: GazeVec3(1, 0, 0), GazeVec3(0, 1, 0), GazeVec3(0, 0, 1))

    /// Rotation d'angle `radians` autour de x, y ou z (utile aux tests et aux simulations).
    public static func rotationX(_ a: Double) -> GazeMat3 {
        GazeMat3(columns: GazeVec3(1, 0, 0), GazeVec3(0, cos(a), sin(a)), GazeVec3(0, -sin(a), cos(a)))
    }

    public static func rotationY(_ a: Double) -> GazeMat3 {
        GazeMat3(columns: GazeVec3(cos(a), 0, -sin(a)), GazeVec3(0, 1, 0), GazeVec3(sin(a), 0, cos(a)))
    }

    public static func rotationZ(_ a: Double) -> GazeMat3 {
        GazeMat3(columns: GazeVec3(cos(a), sin(a), 0), GazeVec3(-sin(a), cos(a), 0), GazeVec3(0, 0, 1))
    }

    public func apply(_ v: GazeVec3) -> GazeVec3 { c0 * v.x + c1 * v.y + c2 * v.z }

    /// Transposée appliquée (= inverse pour une rotation).
    public func applyTransposed(_ v: GazeVec3) -> GazeVec3 { GazeVec3(c0.dot(v), c1.dot(v), c2.dot(v)) }

    public static func * (a: GazeMat3, b: GazeMat3) -> GazeMat3 {
        GazeMat3(columns: a.apply(b.c0), a.apply(b.c1), a.apply(b.c2))
    }

    public var determinant: Double { c0.dot(c1.cross(c2)) }

    public var isFinite: Bool { c0.isFinite && c1.isFinite && c2.isFinite }

    /// Gram–Schmidt (colonnes 0 puis 1, la 3e par produit vectoriel) ; nil si dégénérée.
    public func orthonormalized() -> GazeMat3? {
        guard let x = c0.normalized() else { return nil }
        guard let y = (c1 - x * x.dot(c1)).normalized() else { return nil }
        var z = x.cross(y)
        if z.dot(c2) < 0 { z = -z }   // conserve l'orientation de la 3e colonne
        return GazeMat3(columns: x, y, z)
    }
}

// MARK: - Angles

/// Angles d'une direction (z vers l'avant) : lacet = atan2(x, z), tangage = atan2(y, √(x²+z²)).
public enum GazeAngles {
    public static let degree = Double.pi / 180

    public static func of(_ v: GazeVec3) -> (yaw: Double, pitch: Double) {
        (atan2(v.x, v.z), atan2(v.y, (v.x * v.x + v.z * v.z).squareRoot()))
    }

    /// Inverse de `of` : direction unitaire.
    public static func direction(yaw: Double, pitch: Double) -> GazeVec3 {
        GazeVec3(cos(pitch) * sin(yaw), sin(pitch), cos(pitch) * cos(yaw))
    }

    /// Angle entre deux directions, en degrés (stable pour les petits angles).
    public static func degreesBetween(_ a: GazeVec3, _ b: GazeVec3) -> Double {
        let c = a.cross(b).length
        let d = a.dot(b)
        return atan2(c, d) / degree
    }

    /// Écart angulaire entre deux couples (lacet, tangage) en degrés (approximation locale).
    public static func degreesBetween(yaw1: Double, pitch1: Double, yaw2: Double, pitch2: Double) -> Double {
        let dy = (yaw1 - yaw2) * cos((pitch1 + pitch2) / 2)
        let dp = pitch1 - pitch2
        return (dy * dy + dp * dp).squareRoot() / degree
    }
}

// MARK: - Observation (une image ARKit)

/// Mesure du regard d'UNE image, dans le repère D. Jamais enregistrée (mémoire vive seulement).
public struct GazeObservation: Equatable, Sendable {
    /// Secondes (horloge de l'ARFrame).
    public var timestamp: Double
    /// Milieu des yeux (centres des globes), en mètres, repère D. z < 0.
    public var eye: GazeVec3
    /// Rotation tête → D ; +z de la tête vers l'écran.
    public var head: GazeMat3
    /// Direction brute du regard estimée par ARKit, repère tête, unitaire, z > 0.
    public var rawDirection: GazeVec3
    /// Fermeture maximale des deux yeux 0…1.
    public var blink: Double

    /// Normalise et vérifie. nil si la mesure est aberrante (utilisateur derrière l'écran, regard vers l'arrière…).
    public init?(timestamp: Double, eye: GazeVec3, headRotation: GazeMat3, rawDirectionHead: GazeVec3,
                 blink: Double = 0) {
        guard timestamp.isFinite, eye.isFinite, eye.z < -0.05, eye.z > -3,
              let rot = headRotation.orthonormalized(), rot.determinant > 0.5,
              var raw = rawDirectionHead.normalized() else { return nil }
        var h = rot
        // Convention ARKit : +z sort du visage. Si ce n'est pas le cas (vers l'arrière de l'écran), on tourne
        // le repère tête de 180° autour de y (rotation propre) : seul le sens des axes x et z change.
        if h.apply(GazeVec3(0, 0, 1)).z < 0 {
            h = GazeMat3(columns: -h.c0, h.c1, -h.c2)
            raw = GazeVec3(-raw.x, raw.y, -raw.z)
        }
        guard raw.z > 0.2 else { return nil }   // > ~78° hors de l'axe du visage : mesure non plausible
        self.timestamp = timestamp
        self.eye = eye
        self.head = h
        self.rawDirection = raw
        self.blink = blink.isFinite ? min(max(blink, 0), 1) : 1
    }

    /// Distance perpendiculaire yeux ↔ plan de l'écran (m).
    public var distance: Double { -eye.z }

    public var rawAngles: (yaw: Double, pitch: Double) { GazeAngles.of(rawDirection) }

    /// Orientation de la tête par rapport à l'appareil (angles de son axe +z dans D).
    public var headAngles: (yaw: Double, pitch: Double) { GazeAngles.of(head.c2) }

    /// Roulis de la tête (degrés, −90…90) : angle de l'axe x de la tête dans le plan de l'écran.
    public var headRollDegrees: Double {
        var a = atan2(head.c0.y, head.c0.x) / GazeAngles.degree
        while a > 90 { a -= 180 }
        while a <= -90 { a += 180 }
        return a
    }

    /// Direction brute dans D (tête + yeux).
    public var rawDirectionDevice: GazeVec3 { head.apply(rawDirection) }

    /// Direction (repère tête) des yeux vers un point de D.
    public func headDirection(toward p: GazeVec3) -> GazeVec3? {
        guard let d = (p - eye).normalized() else { return nil }
        return head.applyTransposed(d)
    }

    /// Intersection avec l'écran (plan z = 0 de D) d'une direction exprimée dans le repère tête : point xy (m).
    public func screenPoint(headDirection d: GazeVec3) -> NPoint? {
        let dd = head.apply(d)
        guard dd.z > 1e-4 else { return nil }
        let t = -eye.z / dd.z
        guard t > 0, t.isFinite else { return nil }
        let p = eye + dd * t
        return NPoint(x: p.x, y: p.y)
    }
}

// MARK: - Géométrie de l'appareil

/// Orientation de l'interface (mêmes noms que UIInterfaceOrientation).
public enum GazeScreenOrientation: String, Sendable, Codable, CaseIterable {
    case portrait, portraitUpsideDown, landscapeLeft, landscapeRight

    public var isLandscape: Bool { self == .landscapeLeft || self == .landscapeRight }

    public var frenchLabel: String {
        switch self {
        case .portrait: return "portrait"
        case .portraitUpsideDown: return "portrait inversé"
        case .landscapeLeft: return "paysage (gauche)"
        case .landscapeRight: return "paysage (droite)"
        }
    }
}

/// Position de la zone d'affichage par rapport à la caméra arrière. Valeurs de FICHE TECHNIQUE et
/// d'estimation (taille d'écran = pixels / densité ; caméra = position approximative de l'objectif grand-angle) :
/// hypothèses à vérifier sur l'appareil. Une erreur de position est absorbée en grande partie par le biais de
/// la calibration, sauf quand la distance au visage change beaucoup (≈ 0,3° par cm d'erreur et 10 cm d'écart).
public struct GazeDeviceGeometry: Equatable, Sendable, Codable {
    public var name: String
    /// Zone d'affichage en portrait (m).
    public var portraitScreenSize: NSize
    /// Centre optique de la caméra arrière, vu de FACE en portrait, depuis le coin haut-gauche de l'écran (m).
    public var portraitCameraOffset: NPoint
    /// Taille de l'écran en points (portrait), pour la conversion points ↔ mètres.
    public var portraitScreenPoints: NSize

    public init(name: String, portraitScreenSize: NSize, portraitCameraOffset: NPoint, portraitScreenPoints: NSize) {
        self.name = name
        self.portraitScreenSize = portraitScreenSize
        self.portraitCameraOffset = portraitCameraOffset
        self.portraitScreenPoints = portraitScreenPoints
    }

    /// iPad Pro 11" (M4) : 1668×2420 px à 264 ppp → 160,5 × 232,8 mm ; boîtier 177,5 × 249,7 mm ;
    /// caméra arrière en haut à gauche du DOS → en haut à droite vue de face, objectif estimé à ~14 mm des bords.
    public static let iPadPro11M4 = GazeDeviceGeometry(
        name: "iPad Pro 11 pouces (M4)",
        portraitScreenSize: NSize(width: 1668.0 / 264 * 0.0254, height: 2420.0 / 264 * 0.0254),
        portraitCameraOffset: NPoint(x: 0.1550, y: 0.0056),
        portraitScreenPoints: NSize(width: 834, height: 1210))

    /// iPhone 12 : 1170×2532 px à 460 ppp → 64,6 × 139,8 mm ; boîtier 71,5 × 146,7 mm ;
    /// objectif grand-angle estimé à ~11 mm des bords (en haut à droite vu de face).
    public static let iPhone12 = GazeDeviceGeometry(
        name: "iPhone 12",
        portraitScreenSize: NSize(width: 1170.0 / 460 * 0.0254, height: 2532.0 / 460 * 0.0254),
        portraitCameraOffset: NPoint(x: 0.0570, y: 0.0075),
        portraitScreenPoints: NSize(width: 390, height: 844))

    /// Repli générique : taille déduite des pixels et d'une densité supposée ; caméra en haut à droite.
    public static func generic(nativePixels: NSize, pixelsPerInch: Double, pointsPerPixel: Double,
                               name: String = "Appareil générique") -> GazeDeviceGeometry {
        let w = min(nativePixels.width, nativePixels.height), h = max(nativePixels.width, nativePixels.height)
        let ppi = max(pixelsPerInch, 1)
        let size = NSize(width: w / ppi * 0.0254, height: h / ppi * 0.0254)
        return GazeDeviceGeometry(name: name, portraitScreenSize: size,
                                  portraitCameraOffset: NPoint(x: size.width - 0.010, y: 0.006),
                                  portraitScreenPoints: NSize(width: w * pointsPerPixel, height: h * pointsPerPixel))
    }

    /// Points par mètre (identique sur les deux axes pour un écran à pixels carrés).
    public var pointsPerMeter: Double {
        guard portraitScreenSize.width > 0 else { return 5000 }
        return portraitScreenPoints.width / portraitScreenSize.width
    }

    /// Taille de l'écran (m) dans l'orientation donnée.
    public func screenSize(_ o: GazeScreenOrientation) -> NSize {
        o.isLandscape ? NSize(width: portraitScreenSize.height, height: portraitScreenSize.width) : portraitScreenSize
    }

    /// Taille de l'écran (points) dans l'orientation donnée.
    public func screenPoints(_ o: GazeScreenOrientation) -> NSize {
        o.isLandscape ? NSize(width: portraitScreenPoints.height, height: portraitScreenPoints.width) : portraitScreenPoints
    }

    /// Caméra arrière (m) depuis le coin haut-gauche de l'écran dans l'orientation donnée.
    /// Paysage droite (bouton/port USB-C à droite) : le haut du portrait passe à gauche.
    public func cameraOffset(_ o: GazeScreenOrientation) -> NPoint {
        let W = portraitScreenSize.width, H = portraitScreenSize.height
        let c = portraitCameraOffset
        switch o {
        case .portrait: return c
        case .portraitUpsideDown: return NPoint(x: W - c.x, y: H - c.y)
        case .landscapeRight: return NPoint(x: c.y, y: W - c.x)
        case .landscapeLeft: return NPoint(x: H - c.y, y: c.x)
        }
    }

    /// Point de l'écran (points, repère de l'écran entier dans l'orientation donnée) → D (m, z = 0).
    public func devicePoint(fromScreenPoint p: NPoint, orientation o: GazeScreenOrientation) -> GazeVec3 {
        let ppm = pointsPerMeter
        let c = cameraOffset(o)
        return GazeVec3(p.x / ppm - c.x, p.y / ppm - c.y, 0)
    }

    /// Point xy de D (m) → point de l'écran (points).
    public func screenPoint(fromDevice p: NPoint, orientation o: GazeScreenOrientation) -> NPoint {
        let ppm = pointsPerMeter
        let c = cameraOffset(o)
        return NPoint(x: (p.x + c.x) * ppm, y: (p.y + c.y) * ppm)
    }

    /// Centre de l'écran dans D (m).
    public func screenCenterDevice(_ o: GazeScreenOrientation) -> GazeVec3 {
        let s = screenSize(o)
        let c = cameraOffset(o)
        return GazeVec3(s.width / 2 - c.x, s.height / 2 - c.y, 0)
    }

    /// Points de l'écran couverts par un degré à `distance` m (pour convertir les seuils angulaires).
    public func pointsPerDegree(atDistance distance: Double) -> Double {
        max(distance, 0.05) * tan(GazeAngles.degree) * pointsPerMeter
    }
}
