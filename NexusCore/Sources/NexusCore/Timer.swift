import Foundation

/// Minuteur actif : échéance calculée sur une horloge monotone (secondes).
public struct ActiveTimer: Equatable, Sendable {
    public let id: Int
    public let duration: Double
    public let deadline: Double

    public init(id: Int, duration: Double, deadline: Double) {
        self.id = id
        self.duration = duration
        self.deadline = deadline
    }

    /// Instant de démarrage (deadline − duration).
    public var startedAt: Double { deadline - duration }
}

/// Un seul minuteur au premier plan. Le temps restant se calcule toujours depuis l'échéance,
/// jamais en décrémentant un compteur.
public struct TimerEngine: Sendable {
    /// Durée maximale acceptée : 24 h.
    public static let maximumDuration: Double = 24 * 3600

    public private(set) var active: ActiveTimer?
    private var nextID = 1

    public init() {}

    /// Démarre (ou remplace) le minuteur. `nil` si la durée est nulle, négative, non finie ou > 24 h.
    @discardableResult
    public mutating func start(duration: Double, now: Double) -> ActiveTimer? {
        guard duration.isFinite, duration > 0, duration <= Self.maximumDuration, now.isFinite else { return nil }
        let timer = ActiveTimer(id: nextID, duration: duration, deadline: now + duration)
        nextID += 1
        active = timer
        return timer
    }

    public mutating func cancel() {
        active = nil
    }

    /// Temps restant (≥ 0), `nil` si aucun minuteur.
    public func remaining(now: Double) -> Double? {
        guard let a = active else { return nil }
        return max(0, a.deadline - now)
    }

    public func isFinished(now: Double) -> Bool {
        guard let a = active else { return false }
        return now >= a.deadline
    }

    /// Indique si un minuteur tourne encore (actif et non terminé).
    public func isRunning(now: Double) -> Bool {
        active != nil && !isFinished(now: now)
    }

    /// « 4:59 », « 1:02:03 » — arrondi à la seconde supérieure (un minuteur affiche 0:01 jusqu'au bout).
    public static func format(_ seconds: Double) -> String {
        let total = wholeSeconds(seconds, roundingUp: true)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return "\(h):\(twoDigits(m)):\(twoDigits(s))"
        }
        return "\(m):\(twoDigits(s))"
    }

    /// « 5 minutes », « 1 minute 30 secondes », « 45 secondes », « 1 heure 15 minutes ».
    public static func spokenDuration(_ seconds: Double) -> String {
        let total = wholeSeconds(seconds, roundingUp: false)
        if total == 0 { return "0 seconde" }
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        var parts: [String] = []
        if h > 0 { parts.append("\(h) heure" + (h > 1 ? "s" : "")) }
        if m > 0 { parts.append("\(m) minute" + (m > 1 ? "s" : "")) }
        if s > 0 { parts.append("\(s) seconde" + (s > 1 ? "s" : "")) }
        return parts.joined(separator: " ")
    }

    private static func wholeSeconds(_ seconds: Double, roundingUp: Bool) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let capped = min(seconds, 1_000 * 3600)
        // Tolérance pour les erreurs d'arrondi flottant (ex. 299.0000000001 → 299 et non 300).
        let value = roundingUp ? (capped - 1e-6).rounded(.up) : capped.rounded()
        return max(0, Int(value))
    }

    private static func twoDigits(_ v: Int) -> String {
        v < 10 ? "0\(v)" : "\(v)"
    }
}
