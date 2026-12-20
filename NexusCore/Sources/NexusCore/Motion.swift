import Foundation

/// Niveau de mouvement de l'appareil, déduit de la vitesse de rotation du gyroscope.
public enum MotionLevel: String, Sendable, Codable {
    case stable, moving, fast, unknown

    public var frenchLabel: String {
        switch self {
        case .stable: return "Stable"
        case .moving: return "Mouvement"
        case .fast: return "Rapide"
        case .unknown: return "Inconnu"
        }
    }

    /// Magnitude de la vitesse de rotation en rad/s : < 0.35 stable, < 1.6 moving, sinon fast.
    /// `nil` ou valeur non finie (capteur absent) → unknown.
    public static func from(rotationRate: Double?) -> MotionLevel {
        guard let r = rotationRate, r.isFinite else { return .unknown }
        let m = abs(r)
        if m < 0.35 { return .stable }
        if m < 1.6 { return .moving }
        return .fast
    }
}
