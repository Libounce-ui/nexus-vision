import Foundation

/// Scène synthétique du **mode démo (simulation)** : deux mains animées et un objet (« tasse ») qui se
/// déplace lentement, sans caméra. Sert à montrer le HUD hors appareil réel et à exercer la même chaîne
/// que les vrais résultats (suivi des mains → gestes → pincement → mémoire de contexte → métriques).
/// Toute donnée produite ici doit être présentée comme simulée.
///
/// - Main 0 (gauche, à gauche de l'image) : main ouverte qui ondule.
/// - Main 1 (droite) : alterne « pointer » et « pincer » toutes les `phaseDuration` secondes
///   (pointer sur [0, d), pincer sur [d, 2d), etc.), le point de pincement tombant sur l'objet.
///
/// Repère image normalisé du cœur (haut-gauche, y vers le bas). Les mains sont dessinées dans un repère
/// isotrope (unité = petit côté de l'image) puis converties avec `aspect` (largeur / hauteur de l'image),
/// pour garder des proportions naturelles à l'écran en portrait comme en paysage.
public struct SyntheticHands: Sendable {
    /// Largeur / hauteur de l'image simulée (0,5625 = portrait 720×1280).
    public var aspect: Double
    /// Taille de main (poignet → base du majeur), en fraction du petit côté.
    public var handSize: Double
    /// Durée de chaque phase « pointer » puis « pincer » de la main 1 (secondes).
    public var phaseDuration: Double
    /// Durée du fondu entre deux poses (secondes).
    public var transitionDuration: Double
    /// Scores simulés de l'objet (catégorie générique, jamais une personne).
    public var objectLabels: [LabelScore]

    public init(aspect: Double = 720.0 / 1280.0,
                handSize: Double = 0.15,
                phaseDuration: Double = 3.0,
                transitionDuration: Double = 0.35) {
        self.aspect = aspect
        self.handSize = handSize
        self.phaseDuration = phaseDuration
        self.transitionDuration = transitionDuration
        self.objectLabels = [
            LabelScore(identifier: "cup", confidence: 0.82),
            LabelScore(identifier: "bowl", confidence: 0.07),
            LabelScore(identifier: "bottle", confidence: 0.03),
        ]
    }

    // MARK: Conversion isotrope → normalisé

    private var safeAspect: Double { (aspect.isFinite && aspect > 0.05) ? aspect : 720.0 / 1280.0 }
    /// Facteurs pour passer d'un décalage isotrope (unité = petit côté) au repère normalisé.
    private var sx: Double { min(1.0, 1.0 / safeAspect) }
    private var sy: Double { min(1.0, safeAspect) }

    private func toNormalized(_ offset: NPoint) -> NPoint {
        NPoint(x: offset.x * sx, y: offset.y * sy)
    }

    // MARK: Objet simulé

    /// Taille de l'objet en unités isotropes (petit côté).
    private static let objectIsoSize = NSize(width: 0.17, height: 0.19)

    /// Centre de l'objet : trajectoire lente (Lissajous) au centre-droit de l'image.
    public func objectCenter(at t: Double) -> NPoint {
        NPoint(x: 0.62 + 0.06 * sin(2 * Double.pi * t / 16.0),
               y: 0.42 + 0.035 * sin(2 * Double.pi * t / 11.0 + 0.7))
    }

    /// Boîte de l'objet simulé (repère normalisé).
    public func objectBox(at t: Double) -> NRect {
        NRect(center: objectCenter(at: t),
              width: Self.objectIsoSize.width * sx,
              height: Self.objectIsoSize.height * sy)
    }

    /// Point visé par la main 1 (partie basse de l'objet) : c'est là que tombe le pincement.
    public func pinchTarget(at t: Double) -> NPoint {
        let c = objectCenter(at: t)
        return NPoint(x: c.x, y: c.y + 0.2 * Self.objectIsoSize.height * sy)
    }

    // MARK: Attitude simulée de l'appareil

    /// Roulis / tangage (radians) et vitesse de rotation (rad/s) d'un appareil tenu presque immobile.
    public func deviceAttitude(at t: Double) -> (roll: Double, pitch: Double, rotationRate: Double) {
        let wr = 2 * Double.pi / 7.0, wp = 2 * Double.pi / 5.0
        let roll = 0.05 * sin(wr * t)
        let pitch = 0.035 * sin(wp * t + 1.0)
        let dRoll = 0.05 * wr * cos(wr * t)
        let dPitch = 0.035 * wp * cos(wp * t + 1.0)
        return (roll, pitch, (dRoll * dRoll + dPitch * dPitch).squareRoot())
    }

    // MARK: Gestes attendus

    /// Geste que la main 1 présente à l'instant `t` hors fondu (`.point` ou `.pinch`).
    public func expectedSecondHandGesture(at t: Double) -> HandGesture {
        phase(at: t).index % 2 == 0 ? .point : .pinch
    }

    /// Numéro de phase de la main 1 et temps écoulé dans cette phase (temps borné et fini).
    private func phase(at t: Double) -> (index: Int, elapsed: Double, time: Double) {
        let time = t.isFinite ? min(max(t, 0), 1.0e7) : 0
        let d = max(phaseDuration.isFinite ? phaseDuration : 3.0, 0.1)
        let k = Int((time / d).rounded(.down))
        return (k, time - Double(k) * d, time)
    }

    // MARK: Poses

    /// Poses des deux mains à l'instant `t` (secondes depuis le début de la démo).
    public func poses(at t: Double) -> [HandPose] {
        let time = t.isFinite ? t : 0
        return [wavingHand(at: time), pointingHand(at: time)]
    }

    /// Main 0 : main gauche ouverte, qui ondule autour du poignet.
    private func wavingHand(at t: Double) -> HandPose {
        let w = 2 * Double.pi / 1.8
        let wrist = NPoint(x: 0.29 + 0.025 * sin(w * t + Double.pi / 2),
                           y: 0.68 + 0.008 * sin(2 * w * t))
        let theta = 0.28 * sin(w * t)
        var local = Self.openPalmLocal
        // Léger mouvement des doigts (éventail qui respire).
        for (i, f) in Self.fingerJoints.enumerated() {
            let wiggle = 0.05 * sin(2 * w * t + Double(i))
            guard let mcp = local[f.mcp] else { continue }
            for j in [f.pip, f.dip, f.tip] {
                if let p = local[j] { local[j] = Self.rotate(p - mcp, by: wiggle) + mcp }
            }
        }
        // Main gauche : symétrie horizontale du modèle (main droite).
        var joints: [HandJoint: NPoint] = [:]
        for (j, p) in local {
            let mirrored = NPoint(x: -p.x, y: p.y)
            joints[j] = wrist + toNormalized(Self.rotate(mirrored, by: -theta) * handSize)
        }
        return Self.pose(joints, chirality: .left)
    }

    /// Main 1 : main droite qui alterne pointer / pincer, ancrée sur l'objet.
    private func pointingHand(at t: Double) -> HandPose {
        let (k, inPhase, time) = phase(at: t)
        let target = k % 2 == 0 ? Self.pointLocal : Self.pinchLocal
        let previous = k % 2 == 0 ? Self.pinchLocal : Self.pointLocal
        // Première phase : pas de fondu (on démarre directement en « pointer »).
        let raw = (k == 0 || transitionDuration <= 0) ? 1.0 : min(max(inPhase / transitionDuration, 0), 1)
        let s = raw * raw * (3 - 2 * raw)   // smoothstep

        let theta = -0.12 + 0.05 * sin(2 * Double.pi * time / 5.0)
        let anchor = pinchTarget(at: time)
        let pinchPoint = Self.pinchPointLocal
        var joints: [HandJoint: NPoint] = [:]
        for j in HandJoint.allCases {
            guard let a = previous[j], let b = target[j] else { continue }
            let p = a + (b - a) * s
            joints[j] = anchor + toNormalized(Self.rotate(p - pinchPoint, by: theta) * handSize)
        }
        return Self.pose(joints, chirality: .right)
    }

    private static func pose(_ joints: [HandJoint: NPoint], chirality: Chirality) -> HandPose {
        var conf: [HandJoint: Double] = [:]
        for j in joints.keys { conf[j] = 0.9 }
        return HandPose(joints: joints, confidences: conf, chirality: chirality)
    }

    private static func rotate(_ p: NPoint, by a: Double) -> NPoint {
        let c = cos(a), s = sin(a)
        return NPoint(x: p.x * c - p.y * s, y: p.x * s + p.y * c)
    }

    // MARK: Modèle de main (main droite, paume face caméra, doigts vers le haut, poignet à l'origine)
    // Unité : taille de main (poignet → base du majeur = 1). y négatif = vers le haut de l'image.

    private static let fingerJoints: [(mcp: HandJoint, pip: HandJoint, dip: HandJoint, tip: HandJoint)] = [
        (.indexMCP, .indexPIP, .indexDIP, .indexTip),
        (.middleMCP, .middlePIP, .middleDIP, .middleTip),
        (.ringMCP, .ringPIP, .ringDIP, .ringTip),
        (.littleMCP, .littlePIP, .littleDIP, .littleTip),
    ]
    private static let mcps: [NPoint] = [
        NPoint(x: -0.32, y: -0.94), NPoint(x: 0, y: -1.0), NPoint(x: 0.28, y: -0.95), NPoint(x: 0.52, y: -0.85),
    ]
    /// Distances MCP → PIP, DIP, bout pour chaque doigt tendu.
    private static let lengths: [(Double, Double, Double)] = [
        (0.45, 0.72, 0.92), (0.50, 0.80, 1.00), (0.47, 0.75, 0.94), (0.36, 0.57, 0.74),
    ]

    private static func base() -> [HandJoint: NPoint] {
        var j: [HandJoint: NPoint] = [.wrist: .zero, .thumbCMC: NPoint(x: -0.30, y: -0.22)]
        for (i, f) in fingerJoints.enumerated() { j[f.mcp] = mcps[i] }
        return j
    }

    private static func extend(_ j: inout [HandJoint: NPoint], finger i: Int, angle: Double) {
        let f = fingerJoints[i], m = mcps[i], l = lengths[i]
        let dir = NPoint(x: sin(angle), y: -cos(angle))
        j[f.pip] = m + dir * l.0
        j[f.dip] = m + dir * l.1
        j[f.tip] = m + dir * l.2
    }

    private static func fold(_ j: inout [HandJoint: NPoint], finger i: Int) {
        let f = fingerJoints[i], m = mcps[i]
        j[f.pip] = m + NPoint(x: 0, y: -0.36)
        j[f.dip] = m + NPoint(x: 0.02, y: -0.14)
        j[f.tip] = m + NPoint(x: 0.03, y: 0.08)
    }

    static let openPalmLocal: [HandJoint: NPoint] = {
        var j = base()
        for (i, a) in [-0.20, -0.04, 0.12, 0.28].enumerated() { extend(&j, finger: i, angle: a) }
        j[.thumbMP] = NPoint(x: -0.55, y: -0.45)
        j[.thumbIP] = NPoint(x: -0.75, y: -0.62)
        j[.thumbTip] = NPoint(x: -0.92, y: -0.78)
        return j
    }()

    static let pointLocal: [HandJoint: NPoint] = {
        var j = base()
        extend(&j, finger: 0, angle: -0.06)
        for i in 1...3 { fold(&j, finger: i) }
        // Pouce replié sur les doigts.
        j[.thumbMP] = NPoint(x: -0.38, y: -0.52)
        j[.thumbIP] = NPoint(x: -0.22, y: -0.74)
        j[.thumbTip] = NPoint(x: -0.04, y: -0.86)
        return j
    }()

    static let pinchLocal: [HandJoint: NPoint] = {
        var j = base()
        for i in 1...3 { fold(&j, finger: i) }
        // Index courbé vers le pouce, bouts qui se touchent.
        j[.indexPIP] = NPoint(x: -0.45, y: -1.38)
        j[.indexDIP] = NPoint(x: -0.55, y: -1.53)
        j[.indexTip] = NPoint(x: -0.60, y: -1.50)
        j[.thumbMP] = NPoint(x: -0.50, y: -0.60)
        j[.thumbIP] = NPoint(x: -0.60, y: -1.05)
        j[.thumbTip] = NPoint(x: -0.62, y: -1.44)
        return j
    }()

    /// Milieu pouce/index de la pose « pincer » (point d'ancrage de la main 1 sur l'objet).
    static let pinchPointLocal: NPoint = {
        NPoint.midpoint(pinchLocal[.thumbTip] ?? .zero, pinchLocal[.indexTip] ?? .zero)
    }()
}
