import Foundation

// MARK: - v0.5 voix — geste « parler » : pincement pouce-MAJEUR maintenu
//
// Distinct de la sélection (pincement pouce-INDEX maintenu 0,35 s, index pointé 0,8 s — docs/v04/selection.md) :
// le bout du pouce touche le bout du majeur, l'index reste écarté (sinon c'est un pincement de sélection).
// Tant que le geste est tenu, l'assistant écoute la demande ; il se termine quand les doigts s'écartent.
// Armement comme la sélection : une main doit d'abord être vue doigts écartés (une main qui entre dans le
// champ déjà « pincée » ne déclenche rien), et il faut relâcher pour recommencer.

public struct TalkGestureConfig: Equatable, Sendable {
    /// Pouce-majeur / taille de la main sous ce rapport : doigts joints.
    public var pressRatio: Double = 0.24
    /// Au-dessus : doigts écartés (hystérésis).
    public var releaseRatio: Double = 0.38
    /// Pouce-index / taille de la main au-dessus de ce rapport : l'index est bien écarté.
    public var indexMinRatio: Double = 0.42
    /// Maintien nécessaire avant de commencer l'écoute (s).
    public var holdDuration: Double = 0.30
    /// Relâchement toléré avant de terminer (s) : une image ratée ne coupe pas la parole.
    public var releaseGrace: Double = 0.25
    /// Main absente plus longtemps : fin du geste (s).
    public var maxFrameGap: Double = 0.5

    public init() {}
}

public enum TalkGestureEvent: Equatable, Sendable {
    case began(handID: Int)
    case ended(handID: Int)
}

public struct TalkGestureTracker: Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case holding(handID: Int, since: Double)
        case active(handID: Int)
    }

    public var config: TalkGestureConfig
    public private(set) var phase: Phase = .idle
    /// Avancement du maintien (0…1), pour un anneau éventuel.
    public private(set) var progress: Double = 0

    private var armed: Set<Int> = []
    private var mustRelease: Set<Int> = []
    private var releasedSince: Double?
    private var lastSeen: Double = 0

    public init(config: TalkGestureConfig = TalkGestureConfig()) {
        self.config = config
    }

    public var isActive: Bool {
        if case .active = phase { return true }
        return false
    }

    /// Rapport distance pouce-majeur / taille de la main, nil si incalculable.
    public static func middlePinchRatio(_ pose: HandPose) -> Double? {
        guard let s = pose.handScale, let t = pose[.thumbTip], let m = pose[.middleTip] else { return nil }
        return t.distance(to: m) / s
    }

    /// Rapport distance pouce-index / taille de la main, nil si incalculable.
    public static func indexRatio(_ pose: HandPose) -> Double? {
        guard let s = pose.handScale, let t = pose[.thumbTip], let i = pose[.indexTip] else { return nil }
        return t.distance(to: i) / s
    }

    /// Doigts joints au sens du geste « parler » : pouce-majeur proches, index écarté, majeur non replié
    /// dans la paume (un poing pouce sur le majeur ne compte pas).
    public func isPressed(_ pose: HandPose) -> Bool {
        guard let m = Self.middlePinchRatio(pose), m < config.pressRatio,
              let i = Self.indexRatio(pose), i > config.indexMinRatio,
              let s = pose.handScale, let wrist = pose[.wrist],
              let tip = pose[.middleTip], let mcp = pose[.middleMCP] else { return false }
        return wrist.distance(to: tip) > wrist.distance(to: mcp) + 0.15 * s
    }

    func isKept(_ pose: HandPose) -> Bool {
        guard let m = Self.middlePinchRatio(pose) else { return false }
        return m < config.releaseRatio
    }

    func isOpen(_ pose: HandPose) -> Bool {
        guard let m = Self.middlePinchRatio(pose) else { return false }
        return m >= config.releaseRatio
    }

    public mutating func update(hands: [TrackedHand], now: Double) -> TalkGestureEvent? {
        let byID = Dictionary(hands.map { ($0.id, $0.pose) }, uniquingKeysWith: { a, _ in a })
        // Armement : main vue doigts écartés.
        for (id, pose) in byID where isOpen(pose) {
            armed.insert(id)
            mustRelease.remove(id)
        }
        armed = armed.intersection(byID.keys)
        mustRelease = mustRelease.intersection(byID.keys)

        switch phase {
        case .idle:
            progress = 0
            if let found = byID.first(where: { armed.contains($0.key) && !mustRelease.contains($0.key) && isPressed($0.value) }) {
                phase = .holding(handID: found.key, since: now)
                lastSeen = now
            }
            return nil

        case .holding(let id, let since):
            guard let pose = byID[id], isKept(pose) else {
                if byID[id] == nil && now - lastSeen <= config.maxFrameGap { return nil }
                phase = .idle
                progress = 0
                return nil
            }
            lastSeen = now
            progress = min(1, (now - since) / max(0.01, config.holdDuration))
            if now - since >= config.holdDuration {
                phase = .active(handID: id)
                armed.remove(id)
                mustRelease.insert(id)
                releasedSince = nil
                progress = 1
                return .began(handID: id)
            }
            return nil

        case .active(let id):
            if let pose = byID[id] {
                lastSeen = now
                if isKept(pose) {
                    releasedSince = nil
                    return nil
                }
                if releasedSince == nil { releasedSince = now }
                if let r = releasedSince, now - r >= config.releaseGrace {
                    return finish(id)
                }
                return nil
            }
            if now - lastSeen > config.maxFrameGap {
                return finish(id)
            }
            return nil
        }
    }

    /// Arrêt (analyse coupée, arrière-plan) : termine un geste en cours.
    public mutating func reset() -> TalkGestureEvent? {
        defer {
            armed.removeAll()
            mustRelease.removeAll()
            releasedSince = nil
            progress = 0
        }
        if case .active(let id) = phase {
            phase = .idle
            return .ended(handID: id)
        }
        phase = .idle
        return nil
    }

    private mutating func finish(_ id: Int) -> TalkGestureEvent {
        phase = .idle
        progress = 0
        releasedSince = nil
        return .ended(handID: id)
    }
}
