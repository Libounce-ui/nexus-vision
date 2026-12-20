import Foundation

/// Observation résumée d'une image : aucune image, aucun pixel, aucun nom de personne.
public struct SceneObservation: Equatable, Sendable {
    public var timestamp: Double
    public var handCount: Int
    public var gestures: [HandGesture]
    public var trackedBox: NRect?
    /// Identifiant de catégorie (ex. "cup"), jamais un nom de personne.
    public var trackedLabel: String?
    public var motion: MotionLevel

    public init(timestamp: Double, handCount: Int, gestures: [HandGesture], trackedBox: NRect?, trackedLabel: String?, motion: MotionLevel) {
        self.timestamp = timestamp
        self.handCount = handCount
        self.gestures = gestures
        self.trackedBox = trackedBox
        self.trackedLabel = trackedLabel
        self.motion = motion
    }
}

/// Mémoire de contexte courte, en RAM uniquement : fenêtre glissante (5 s par défaut) et capacité bornée.
/// À purger à l'arrêt et au passage en arrière-plan.
public struct ContextBuffer: Sendable {
    public let window: Double
    public let capacity: Int
    /// Du plus ancien au plus récent.
    public private(set) var observations: [SceneObservation] = []

    public init(window: Double = 5.0, capacity: Int = 150) {
        self.window = window > 0 ? window : 5.0
        self.capacity = max(1, capacity)
    }

    public var count: Int { observations.count }
    public var isEmpty: Bool { observations.isEmpty }
    public var latest: SceneObservation? { observations.last }

    /// Ajoute une observation (en gardant l'ordre chronologique), expire selon le temps le plus récent
    /// et borne la capacité en retirant les plus anciennes.
    public mutating func append(_ o: SceneObservation) {
        guard o.timestamp.isFinite else { return }
        if let last = observations.last, o.timestamp < last.timestamp {
            let idx = observations.firstIndex(where: { $0.timestamp > o.timestamp }) ?? observations.count
            observations.insert(o, at: idx)
        } else {
            observations.append(o)
        }
        let now = observations.last?.timestamp ?? o.timestamp
        expire(now: now)
        if observations.count > capacity {
            observations.removeFirst(observations.count - capacity)
        }
    }

    /// Retire ce qui est plus vieux que `now − window`.
    public mutating func expire(now: Double) {
        let limit = now - window
        observations.removeAll { $0.timestamp < limit }
    }

    /// Vide tout (arrêt, arrière-plan, demande de l'utilisateur).
    public mutating func purge() {
        observations.removeAll()
    }

    /// Observation la plus proche de `now − secondsAgo` ; `nil` si cet instant est hors fenêtre
    /// (négatif ou plus ancien que `window`) ou si la mémoire est vide.
    public func observation(secondsAgo: Double, now: Double) -> SceneObservation? {
        guard secondsAgo.isFinite, secondsAgo >= 0, secondsAgo <= window else { return nil }
        let target = now - secondsAgo
        let limit = now - window
        var best: SceneObservation?
        var bestDistance = Double.infinity
        for o in observations where o.timestamp >= limit && o.timestamp <= now {
            let d = abs(o.timestamp - target)
            if d < bestDistance {
                bestDistance = d
                best = o
            }
        }
        return best
    }
}
