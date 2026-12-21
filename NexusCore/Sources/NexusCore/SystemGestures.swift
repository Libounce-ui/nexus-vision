import Foundation

// v0.5 système — gestes de la main pour naviguer sans écran tactile (futures lunettes).
// Déterministe, sur les gestes déjà stabilisés par HandTrackingEngine (`TrackedHand.gesture`) :
//  • main ouverte immobile 1 s → accueil ; maintenue 2 s → sélecteur d'applis ;
//    panneau déjà ouvert : main ouverte immobile 1 s → retour ;
//  • panneau ouvert : main ouverte balayée à gauche / à droite → élément précédent / suivant ;
//  • panneau ouvert : main ouverte puis poing → ouvrir l'élément choisi (seulement si la main a été montrée
//    panneau déjà ouvert, ou a servi à naviguer : la main qui vient d'ouvrir l'accueil ne lance rien) ;
//  • suggestion visible : pouce levé 0,6 s → accepter.
// Distinct du pincement maintenu et du pointage (sélection d'objet), qui restent à SelectionGestureEngine.

public enum SystemGestureEvent: Equatable, Sendable {
    case showHome
    case showSwitcher
    case dismiss
    case moveFocus(Int)
    case activate
    case acceptSuggestion

    /// Action système correspondante (table commune avec le clavier et la voix).
    public var action: SystemAction {
        switch self {
        case .showHome: return .showHome
        case .showSwitcher: return .showSwitcher
        case .dismiss: return .dismiss
        case .moveFocus(let step): return .moveFocus(step)
        case .activate: return .activateFocused
        case .acceptSuggestion: return .acceptSuggestion
        }
    }
}

public struct SystemGestureRecognizer: Sendable {
    /// Main ouverte immobile → premier palier (accueil, ou retour si un panneau est ouvert).
    public var holdDuration: Double = 1.0
    /// Main ouverte immobile → second palier (sélecteur d'applis).
    public var longHoldDuration: Double = 2.0
    /// Mouvement toléré pendant le maintien (repère normalisé) ; au-delà, le chrono repart.
    public var stillTolerance: Double = 0.05
    /// Déplacement horizontal d'un balayage.
    public var swipeDistance: Double = 0.12
    /// Délai maximal main ouverte → poing.
    public var fistWindow: Double = 0.6
    /// Pouce levé maintenu.
    public var thumbsUpDuration: Double = 0.6
    /// Intervalle minimal entre deux événements.
    public var cooldown: Double = 0.45
    /// Absence tolérée de la main ouverte (images manquées) avant de considérer qu'elle est relâchée.
    public var releaseTimeout: Double = 0.25

    /// Progression 0…1 vers le prochain palier du maintien (anneau de l'interface), 0 sans maintien.
    public private(set) var holdProgress: Double = 0

    private struct PalmHold: Sendable {
        var id: Int
        var start: Double
        var origin: NPoint
        var swipeOrigin: NPoint
        var lastSeen: Double
        var fired: Int
        var panelAtStart: Bool
        var moved: Bool
    }

    private struct ThumbHold: Sendable {
        var id: Int
        var start: Double
        var fired: Bool
    }

    private var palm: PalmHold?
    private var thumb: ThumbHold?
    private var lastEventAt: Double = -Double.infinity

    public init() {}

    /// Oublie tout maintien en cours.
    public mutating func reset() {
        palm = nil
        thumb = nil
        holdProgress = 0
        lastEventAt = -Double.infinity
    }

    /// Une image de mains. `panelVisible` : accueil, sélecteur ou centre de contrôle affiché.
    /// `mirrored` : inverse le sens des balayages (image en miroir).
    public mutating func update(hands: [TrackedHand], time: Double, panelVisible: Bool,
                                suggestionVisible: Bool, mirrored: Bool = false) -> SystemGestureEvent? {
        holdProgress = 0

        // 1. Pouce levé : accepter la suggestion visible.
        if suggestionVisible, let t = hands.first(where: { $0.gesture == .thumbsUp }) {
            if var hold = thumb, hold.id == t.id {
                if !hold.fired && time - hold.start >= thumbsUpDuration && cooled(time) {
                    hold.fired = true
                    thumb = hold
                    return emit(.acceptSuggestion, at: time)
                }
            } else {
                thumb = ThumbHold(id: t.id, start: time, fired: false)
            }
        } else {
            thumb = nil
        }

        // 2. Main ouverte : maintien, balayage.
        if let h = hands.first(where: { $0.gesture == .openPalm }), let p = h.pose.anchor {
            guard var hold = palm, hold.id == h.id, time - hold.lastSeen <= releaseTimeout else {
                palm = PalmHold(id: h.id, start: time, origin: p, swipeOrigin: p, lastSeen: time,
                                fired: 0, panelAtStart: panelVisible, moved: false)
                return nil
            }
            hold.lastSeen = time

            if panelVisible {
                let dx = (p.x - hold.swipeOrigin.x) * (mirrored ? -1 : 1)
                if abs(dx) >= swipeDistance {
                    hold.swipeOrigin = p
                    hold.origin = p
                    hold.start = time
                    hold.moved = true
                    palm = hold
                    return cooled(time) ? emit(.moveFocus(dx > 0 ? 1 : -1), at: time) : nil
                }
            }
            if p.distance(to: hold.origin) > stillTolerance {
                // La main bouge : le chrono repart d'ici (un geste pour attraper un objet ne déclenche rien).
                hold.origin = p
                hold.start = time
                if !panelVisible { hold.swipeOrigin = p }
            }

            let elapsed = time - hold.start
            var event: SystemGestureEvent?
            if hold.panelAtStart {
                if hold.fired == 0 && !hold.moved {
                    if elapsed >= holdDuration {
                        hold.fired = 1
                        event = .dismiss
                    } else {
                        holdProgress = min(1, elapsed / holdDuration)
                    }
                }
            } else if !hold.moved {
                if hold.fired == 0 {
                    if elapsed >= holdDuration {
                        hold.fired = 1
                        event = .showHome
                    } else {
                        holdProgress = min(1, elapsed / holdDuration)
                    }
                } else if hold.fired == 1 {
                    if elapsed >= longHoldDuration {
                        hold.fired = 2
                        event = .showSwitcher
                    } else {
                        holdProgress = min(1, max(0, (elapsed - holdDuration) / (longHoldDuration - holdDuration)))
                    }
                }
            }
            palm = hold
            if let event, cooled(time) {
                return emit(event, at: time)
            }
            return nil
        }

        // 3. Main ouverte relâchée : poing juste après → ouvrir l'élément choisi.
        if let hold = palm {
            let fist = hands.contains { $0.id == hold.id && $0.gesture == .fist }
            if fist && panelVisible && (hold.panelAtStart || hold.moved) && time - hold.lastSeen <= fistWindow {
                palm = nil
                return cooled(time) ? emit(.activate, at: time) : nil
            }
            if time - hold.lastSeen > max(releaseTimeout, fistWindow) {
                palm = nil
            }
        }
        return nil
    }

    private func cooled(_ time: Double) -> Bool { time - lastEventAt >= cooldown }

    private mutating func emit(_ event: SystemGestureEvent, at time: Double) -> SystemGestureEvent {
        lastEventAt = time
        return event
    }
}
