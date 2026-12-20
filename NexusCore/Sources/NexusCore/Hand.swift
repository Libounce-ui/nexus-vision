import Foundation

// MARK: - Articulations

/// Les 21 points d'une main (même découpage que `VNHumanHandPoseObservation`).
public enum HandJoint: String, CaseIterable, Sendable, Codable {
    case wrist
    case thumbCMC, thumbMP, thumbIP, thumbTip
    case indexMCP, indexPIP, indexDIP, indexTip
    case middleMCP, middlePIP, middleDIP, middleTip
    case ringMCP, ringPIP, ringDIP, ringTip
    case littleMCP, littlePIP, littleDIP, littleTip
}

/// Latéralité de la main. En entrée de `HandTrackingEngine`, celle de la détection (ignorée depuis la v0.2) ;
/// en sortie (`TrackedHand.pose.chirality`), celle estimée par le moteur.
public enum Chirality: String, Sendable, Codable {
    case left, right, unknown

    public var frenchLabel: String {
        switch self {
        case .left: return "Gauche"
        case .right: return "Droite"
        case .unknown: return "?"
        }
    }
}

// MARK: - Pose

/// Pose d'une main dans le repère image normalisé du cœur (haut-gauche, y vers le bas).
public struct HandPose: Equatable, Sendable {
    /// Seulement les points jugés fiables par la détection.
    public var joints: [HandJoint: NPoint]
    public var confidences: [HandJoint: Double]
    public var chirality: Chirality

    public init(joints: [HandJoint: NPoint], confidences: [HandJoint: Double] = [:], chirality: Chirality = .unknown) {
        self.joints = joints
        self.confidences = confidences
        self.chirality = chirality
    }

    public subscript(_ j: HandJoint) -> NPoint? {
        joints[j]
    }

    /// Taille de la main : distance poignet → base du majeur ; `nil` si un des deux points manque.
    public var handScale: Double? {
        guard let w = joints[.wrist], let m = joints[.middleMCP] else { return nil }
        let d = w.distance(to: m)
        return d > 1e-6 ? d : nil
    }

    /// Boîte englobante des points connus ; `nil` si aucun point.
    public var boundingBox: NRect? {
        guard let first = joints.values.first else { return nil }
        var x0 = first.x, x1 = first.x, y0 = first.y, y1 = first.y
        for p in joints.values {
            x0 = min(x0, p.x); x1 = max(x1, p.x)
            y0 = min(y0, p.y); y1 = max(y1, p.y)
        }
        return NRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Point d'ancrage pour le suivi : le poignet, sinon le centre de la boîte englobante.
    public var anchor: NPoint? {
        joints[.wrist] ?? boundingBox?.center
    }

    /// 20 segments du squelette, pour le dessin.
    public static let bones: [(HandJoint, HandJoint)] = [
        (.wrist, .thumbCMC), (.thumbCMC, .thumbMP), (.thumbMP, .thumbIP), (.thumbIP, .thumbTip),
        (.wrist, .indexMCP), (.indexMCP, .indexPIP), (.indexPIP, .indexDIP), (.indexDIP, .indexTip),
        (.wrist, .middleMCP), (.middleMCP, .middlePIP), (.middlePIP, .middleDIP), (.middleDIP, .middleTip),
        (.wrist, .ringMCP), (.ringMCP, .ringPIP), (.ringPIP, .ringDIP), (.ringDIP, .ringTip),
        (.wrist, .littleMCP), (.littleMCP, .littlePIP), (.littlePIP, .littleDIP), (.littleDIP, .littleTip),
    ]
}

// MARK: - Gestes

public enum HandGesture: String, CaseIterable, Sendable, Codable {
    case none, openPalm, fist, point, pinch, victory, thumbsUp

    public var frenchLabel: String {
        switch self {
        case .none: return "—"
        case .openPalm: return "Main ouverte"
        case .fist: return "Poing"
        case .point: return "Pointer"
        case .pinch: return "Pincer"
        case .victory: return "V"
        case .thumbsUp: return "Pouce levé"
        }
    }

    /// Nom de symbole SF Symbols (iOS 17).
    public var symbol: String {
        switch self {
        case .none: return "hand.raised.slash"
        case .openPalm: return "hand.raised"
        case .fist: return "hand.raised.fill"
        case .point: return "hand.point.up.left"
        case .pinch: return "hand.pinch"
        case .victory: return "hand.raised.fingers.spread"
        case .thumbsUp: return "hand.thumbsup"
        }
    }
}

/// Classifieur de gestes à base de règles géométriques, invariant à l'échelle (tout est rapporté
/// à `handScale`) et en grande partie à la rotation (distances au poignet plutôt que direction absolue).
public struct GestureClassifier: Sendable {
    /// distance(thumbTip, indexTip) / handScale < pinchRatio → pinch.
    public var pinchRatio: Double
    /// Un doigt est tendu si dist(poignet, bout) > dist(poignet, PIP) × extendedRatio.
    public var extendedRatio: Double = 1.12
    /// Un doigt est replié si dist(poignet, bout) < dist(poignet, PIP) × foldedRatio.
    public var foldedRatio: Double = 1.0

    public init(pinchRatio: Double = 0.33) {
        self.pinchRatio = pinchRatio
    }

    enum FingerState { case extended, folded, ambiguous }

    private static let fingers: [(mcp: HandJoint, pip: HandJoint, tip: HandJoint)] = [
        (.indexMCP, .indexPIP, .indexTip),
        (.middleMCP, .middlePIP, .middleTip),
        (.ringMCP, .ringPIP, .ringTip),
        (.littleMCP, .littlePIP, .littleTip),
    ]

    /// Rapport distance pouce-index / taille de main, `nil` si incalculable.
    public func pinchDistanceRatio(_ hand: HandPose) -> Double? {
        guard let s = hand.handScale, let t = hand[.thumbTip], let i = hand[.indexTip] else { return nil }
        return t.distance(to: i) / s
    }

    public func classify(_ hand: HandPose) -> HandGesture {
        guard let scale = hand.handScale, let wrist = hand[.wrist] else { return .none }

        // 1. Pincement : bouts du pouce et de l'index proches, ET index non replié dans la paume
        //    (sinon un poing serré, pouce sur l'index, passerait pour un pinch).
        if let ratio = pinchDistanceRatio(hand), ratio < pinchRatio,
           let indexTip = hand[.indexTip], let indexMCP = hand[.indexMCP],
           wrist.distance(to: indexTip) > wrist.distance(to: indexMCP) + 0.15 * scale {
            return .pinch
        }

        // 2. État de chaque doigt long.
        var states: [FingerState] = []
        for f in Self.fingers {
            guard let pip = hand[f.pip], let tip = hand[f.tip] else { return .none }
            let dTip = wrist.distance(to: tip)
            let dPip = wrist.distance(to: pip)
            if dTip > dPip * extendedRatio {
                states.append(.extended)
            } else if dTip < dPip * foldedRatio {
                states.append(.folded)
            } else {
                states.append(.ambiguous)
            }
        }
        let index = states[0], middle = states[1], ring = states[2], little = states[3]

        if states.allSatisfy({ $0 == .extended }) {
            return .openPalm
        }
        if index == .extended && middle == .extended && ring == .folded && little == .folded {
            return .victory
        }
        if index == .extended && middle == .folded && ring == .folded && little == .folded {
            return .point
        }
        if states.allSatisfy({ $0 == .folded }) {
            return isThumbUp(hand, scale: scale) ? .thumbsUp : .fist
        }
        return .none
    }

    /// Pouce tendu (loin de la base de l'index) ET point le plus haut de la main (y le plus petit).
    private func isThumbUp(_ hand: HandPose, scale: Double) -> Bool {
        guard let tip = hand[.thumbTip], let indexMCP = hand[.indexMCP] else { return false }
        guard tip.distance(to: indexMCP) > 0.7 * scale else { return false }
        let others = hand.joints.filter { j, _ in
            j != .thumbTip && j != .thumbIP && j != .thumbMP && j != .thumbCMC
        }
        guard let highestOther = others.values.map({ $0.y }).min() else { return false }
        return tip.y < highestOther - 0.2 * scale
    }
}
