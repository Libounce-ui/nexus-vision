import Foundation

/// Point de vue de la caméra sur les mains de l'utilisateur.
public enum HandView: String, Sendable, Codable {
    /// Caméra arrière : la caméra voit à peu près ce que voit l'utilisateur (dos des mains le plus souvent).
    case egocentric
    /// Caméra avant, image miroir (paumes le plus souvent tournées vers la caméra).
    case mirroredFacing
}

public extension Chirality {
    /// Gauche ↔ droite ; `.unknown` reste `.unknown`.
    var opposite: Chirality {
        switch self {
        case .left: return .right
        case .right: return .left
        case .unknown: return .unknown
        }
    }
}

/// Estimation de la latéralité (main gauche / droite) à partir de la géométrie de la main seule.
///
/// La latéralité fournie par Vision s'est révélée fausse sur le terrain (« droite » presque toujours) :
/// elle n'est pas utilisée.
public struct HandednessEstimator: Sendable {
    public init() {}

    /// Indice géométrique : z = (indexMCP − wrist) × (littleMCP − wrist) (repère haut-gauche, y vers le bas).
    /// z > 0 → droite, z < 0 → gauche, pour les deux vues (dos de la main en egocentric ; paume en miroir).
    /// Renvoie (chirality, confidence 0…1) ; confiance ~ |z| / handScale², .unknown si points manquants.
    ///
    /// Limite connue : une main droite dont on voit la PAUME en vue egocentric (ou le dos en miroir) donne z < 0.
    /// C'est pourquoi le moteur de suivi privilégie la position relative quand deux mains sont visibles.
    public func geometric(_ pose: HandPose, view: HandView) -> (Chirality, Double) {
        // Le signe est le même dans les deux vues (cf. contrat) : `view` est gardé pour d'éventuels réglages futurs.
        _ = view
        guard let wrist = pose[.wrist], let index = pose[.indexMCP], let little = pose[.littleMCP] else {
            return (.unknown, 0)
        }
        let a = index - wrist
        let b = little - wrist
        let z = a.x * b.y - a.y * b.x
        let scale = pose.handScale ?? max(a.length, b.length)
        guard z.isFinite, scale.isFinite, scale > 1e-6, z != 0 else { return (.unknown, 0) }
        let confidence = min(1, abs(z) / (scale * scale))
        return (z > 0 ? .right : .left, confidence)
    }
}

/// Vote glissant pondéré avec hystérésis (utilisé par `HandTrackingEngine` quand une seule main est visible).
public enum HandednessVote {
    /// Poids total minimal pour se prononcer la première fois.
    public static let minimumWeightToDecide = 0.3
    /// Majorité (en fraction signée du poids total) nécessaire pour se prononcer la première fois.
    public static let decideRatio = 0.2
    /// Poids total minimal pour changer d'avis.
    public static let minimumWeightToSwitch = 1.0
    /// Majorité nette exigée pour changer d'avis : 0,4 ⇔ ~70 % du poids pour l'autre main.
    public static let switchRatio = 0.4

    /// `votes` : +confiance pour « droite », −confiance pour « gauche ». `current` : verdict actuel.
    public static func decide(_ votes: [Double], current: Chirality) -> Chirality {
        var sum = 0.0
        var total = 0.0
        for v in votes where v.isFinite {
            sum += v
            total += abs(v)
        }
        guard total > 1e-9 else { return current }
        let ratio = sum / total
        switch current {
        case .unknown:
            if total >= minimumWeightToDecide && abs(ratio) >= decideRatio {
                return ratio > 0 ? .right : .left
            }
            return .unknown
        case .right:
            return (total >= minimumWeightToSwitch && ratio <= -switchRatio) ? .left : .right
        case .left:
            return (total >= minimumWeightToSwitch && ratio >= switchRatio) ? .right : .left
        }
    }
}
