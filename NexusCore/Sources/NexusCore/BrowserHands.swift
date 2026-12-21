import Foundation

// v0.5 navigateur — pilotage des fenêtres web aux mains (Swift pur, testé).
//
// Entrée : pour chaque main suivie, un curseur dans le repère ÉCRAN (points), la « préparation » du pincement
// (`PinchTargeter.readiness`, 0 main ouverte … 1 doigts joints) et le geste stabilisé. Le curseur est le milieu
// pouce-index (`BrowserHandCursor`) : il bouge peu quand les doigts se referment, le clic tombe là où l'on visait.
//
// Gestes :
//  • survol d'une fenêtre : curseur affiché, la main est « capturée » (la sélection d'objets ne la voit plus) ;
//  • pincement bref sans bouger = clic (bouton, champ d'adresse, lien, champ de la page) ;
//  • pincement maintenu (≥ 0,3 s) ou glissé sur la barre de titre / la bordure = saisir et déplacer ;
//  • pincement glissé dans la page = défilement (avec élan au relâcher) ;
//  • pincement glissé sur la poignée du coin = redimensionner ;
//  • deux mains pincées sur la même fenêtre : écart → distance (échelle), déplacement du milieu des deux mains
//    vers le haut / le bas → inclinaison autour de l'axe horizontal, vers la gauche / la droite → autour de l'axe
//    vertical ;
//  • relâcher garde la position.
// Arbitrage : un pincement commencé hors de toute fenêtre appartient à la scène (sélection d'objets) jusqu'au
// relâchement, même s'il passe ensuite au-dessus d'une fenêtre ; un pincement commencé sur une fenêtre lui
// appartient jusqu'au relâchement, même s'il en sort.

// MARK: - Curseur

public enum BrowserHandCursor {
    /// Point visé par une main, repère image normalisé : milieu pouce-index, à défaut le bout de l'index.
    public static func point(_ pose: HandPose) -> NPoint? {
        PinchTargeter.aimPoint(pose) ?? pose[.indexTip]
    }
}

// MARK: - Entrées / sorties

/// Une main vue par le navigateur à une image.
public struct BrowserHandInput: Equatable, Sendable {
    public var handID: Int
    /// Curseur, repère écran (points).
    public var cursor: NPoint
    /// 0 main ouverte … 1 doigts joints.
    public var readiness: Double
    public var gesture: HandGesture

    public init(handID: Int, cursor: NPoint, readiness: Double, gesture: HandGesture) {
        self.handID = handID
        self.cursor = cursor
        self.readiness = readiness.isFinite ? min(1, max(0, readiness)) : 0
        self.gesture = gesture
    }

    var isExcludedGesture: Bool { gesture == .fist || gesture == .openPalm }
}

/// Une fenêtre telle que le moteur la voit (de l'arrière vers l'avant dans le tableau passé à `update`).
public struct BrowserWindowSnapshot: Equatable, Sendable {
    public var id: Int
    public var transform: BrowserWindowTransform

    public init(id: Int, transform: BrowserWindowTransform) {
        self.id = id
        self.transform = transform
    }
}

public enum BrowserCursorPhase: String, Equatable, Sendable {
    /// Main au-dessus d'une fenêtre, doigts ouverts.
    case hovering
    /// Doigts joints, geste pas encore décidé (clic ou glisser).
    case pressed
    case moving
    case scrolling
    case resizing
    /// Une des deux mains d'une manipulation à deux mains.
    case twoHands
    /// Main engagée mais sans effet (l'autre main a lâché la manipulation à deux mains, ou fenêtre fermée).
    case inert
}

/// Curseur à dessiner (seulement pour les mains capturées par le navigateur).
public struct BrowserCursorState: Equatable, Sendable {
    public var handID: Int
    public var point: NPoint
    public var windowID: Int?
    public var region: BrowserHitRegion?
    public var readiness: Double
    public var phase: BrowserCursorPhase

    public init(handID: Int, point: NPoint, windowID: Int?, region: BrowserHitRegion?, readiness: Double,
                phase: BrowserCursorPhase) {
        self.handID = handID
        self.point = point
        self.windowID = windowID
        self.region = region
        self.readiness = readiness
        self.phase = phase
    }
}

public enum BrowserHandAction: Equatable, Sendable {
    /// Amener la fenêtre au premier plan (début d'un pincement sur elle).
    case focus(windowID: Int)
    /// Pincement bref : `region` est la zone sous le curseur AU DÉBUT du pincement.
    case click(windowID: Int, region: BrowserHitRegion)
    /// Défilement : déplacement du doigt dans le repère du contenu (y > 0 : le doigt descend).
    case scroll(windowID: Int, delta: NPoint, at: NPoint)
    /// Fin du défilement ; vitesse du doigt (points du contenu par seconde) pour l'élan.
    case scrollEnded(windowID: Int, velocity: NPoint)
    case move(windowID: Int, center: NPoint)
    case resize(windowID: Int, size: NSize, center: NPoint)
    /// Manipulation à deux mains : nouvelle échelle et inclinaisons (degrés).
    case transform(windowID: Int, scale: Double, tiltX: Double, tiltY: Double)
    /// Fin d'un déplacement, redimensionnement ou d'une manipulation à deux mains.
    case manipulationEnded(windowID: Int)
}

public struct BrowserHandOutput: Equatable, Sendable {
    public var cursors: [BrowserCursorState]
    public var actions: [BrowserHandAction]
    /// Mains qui appartiennent au navigateur à cette image : à retirer de la sélection d'objets.
    public var capturedHandIDs: Set<Int>

    public init(cursors: [BrowserCursorState] = [], actions: [BrowserHandAction] = [], capturedHandIDs: Set<Int> = []) {
        self.cursors = cursors
        self.actions = actions
        self.capturedHandIDs = capturedHandIDs
    }
}

// MARK: - Réglages

public struct BrowserHandConfig: Equatable, Sendable {
    /// Doigts joints (début du pincement).
    public var pressReadiness: Double = 0.85
    /// Hystérésis : le pincement tient tant que la préparation reste au-dessus.
    public var keepReadiness: Double = 0.62
    /// Doigts écartés : la main est (ré)armée en dessous.
    public var releaseReadiness: Double = 0.5
    /// Déplacement (points écran) au-delà duquel un pincement n'est plus un clic.
    public var clickSlop: Double = 16
    /// Durée maximale d'un clic (secondes).
    public var clickMaxDuration: Double = 0.9
    /// Maintien sur la barre de titre au-delà duquel la fenêtre est saisie même sans bouger.
    public var grabHoldDuration: Double = 0.3
    /// Marge autour des fenêtres (points du cadre) : survol et saisie par la bordure.
    public var hoverMargin: Double = 14
    /// Degrés d'inclinaison par point de déplacement du milieu des deux mains.
    public var tiltDegreesPerPoint: Double = 0.12
    /// Zone morte (points) du déplacement du milieu des deux mains avant toute inclinaison.
    public var tiltDeadZone: Double = 10
    /// Trou d'images (secondes) au-delà duquel tous les pincements sont annulés sans clic.
    public var maxFrameGap: Double = 0.5

    public init() {}
}

// MARK: - Moteur

/// Machine d'états des pincements sur les fenêtres web. Classe non thread-safe : à utiliser depuis une seule file.
public final class BrowserHandEngine {
    public var config: BrowserHandConfig

    private enum Owner: Equatable {
        case scene
        case window(Int)
    }

    private enum Mode: Equatable {
        case pending
        case moving(startCenter: NPoint)
        case scrolling
        case resizing(startSize: NSize, startCenter: NPoint)
        case twoHands
        case inert
    }

    private struct Press {
        var owner: Owner
        var region: BrowserHitRegion?
        var startPoint: NPoint
        var startTime: Double
        var lastPoint: NPoint
        var lastContentPoint: NPoint?
        var lastTime: Double
        var maxTravel: Double = 0
        var mode: Mode = .pending
        var velocity = NPoint.zero
    }

    private struct HandState {
        var armed = false
        var press: Press?
    }

    private struct TwoHands {
        var windowID: Int
        var handA: Int
        var handB: Int
        var startDistance: Double
        var startMid: NPoint
        var startScale: Double
        var startTiltX: Double
        var startTiltY: Double
    }

    private var hands: [Int: HandState] = [:]
    private var twoHands: TwoHands?
    private var lastTime: Double?

    public init(config: BrowserHandConfig = BrowserHandConfig()) {
        self.config = config
    }

    /// Vrai si une main manipule une fenêtre (pincement en cours sur une fenêtre).
    public var isManipulating: Bool {
        hands.values.contains { $0.press.map { $0.owner != .scene } ?? false }
    }

    public func reset() {
        hands.removeAll()
        twoHands = nil
        lastTime = nil
    }

    /// `windows` : de l'arrière vers l'avant (la dernière est au premier plan).
    public func update(hands inputs: [BrowserHandInput], windows: [BrowserWindowSnapshot], now: Double) -> BrowserHandOutput {
        let c = config
        var out = BrowserHandOutput()

        // Trou d'images ou horloge qui recule : on annule tout (aucun clic), les mains devront se réarmer.
        if let last = lastTime, now - last > c.maxFrameGap || now < last {
            endAll(&out, cancelled: true)
            hands.removeAll()
        }
        lastTime = now

        let byID = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })

        // Mains disparues : leur pincement est annulé (pas de clic).
        let present = Set(inputs.map { $0.handID })
        for id in Array(hands.keys) where !present.contains(id) {
            if hands[id]?.press != nil { release(id, out: &out, cancelled: true) }
            hands[id] = nil
        }

        for input in inputs.sorted(by: { $0.handID < $1.handID }) {
            var state = hands[input.handID] ?? HandState()
            let id = input.handID

            if state.press == nil {
                // Armement : la main doit avoir été vue doigts écartés.
                if input.gesture != .pinch && input.readiness < c.releaseReadiness { state.armed = true }
                let pressed = !input.isExcludedGesture && (input.gesture == .pinch || input.readiness >= c.pressReadiness)
                if pressed && state.armed {
                    state.armed = false
                    hands[id] = state
                    begin(input, windows: windows, out: &out)
                    state = hands[id] ?? state
                }
                hands[id] = state
            } else {
                let kept = input.gesture != .fist && (input.gesture == .pinch || input.readiness >= c.keepReadiness)
                if kept {
                    hands[id] = state
                    move(input, windows: byID, now: now, out: &out)
                } else {
                    hands[id] = state
                    release(id, out: &out, cancelled: false, now: now)
                    if input.gesture != .pinch && input.readiness < c.releaseReadiness {
                        hands[id]?.armed = true
                    }
                }
            }
        }

        // Manipulation à deux mains (après la mise à jour de toutes les mains).
        if let th = twoHands {
            if byID[th.windowID] != nil,
               let a = inputs.first(where: { $0.handID == th.handA }),
               let b = inputs.first(where: { $0.handID == th.handB }),
               hands[th.handA]?.press?.mode == .twoHands, hands[th.handB]?.press?.mode == .twoHands {
                let d = a.cursor.distance(to: b.cursor)
                let mid = NPoint.midpoint(a.cursor, b.cursor)
                let ratio = th.startDistance > 1 ? d / th.startDistance : 1
                let scale = min(BrowserWindowTransform.maxScale, max(BrowserWindowTransform.minScale, th.startScale * ratio))
                let dx = Self.deadZone(mid.x - th.startMid.x, c.tiltDeadZone)
                let dy = Self.deadZone(mid.y - th.startMid.y, c.tiltDeadZone)
                let maxT = BrowserWindowTransform.maxTilt
                // Mains qui montent (dy < 0) : le haut s'éloigne (tiltX > 0). Vers la droite : le bord droit s'éloigne.
                let tiltX = min(maxT, max(-maxT, th.startTiltX - dy * c.tiltDegreesPerPoint))
                let tiltY = min(maxT, max(-maxT, th.startTiltY + dx * c.tiltDegreesPerPoint))
                out.actions.append(.transform(windowID: th.windowID, scale: scale, tiltX: tiltX, tiltY: tiltY))
            } else {
                endTwoHands(&out)
            }
        }

        // Curseurs et mains capturées.
        for input in inputs.sorted(by: { $0.handID < $1.handID }) {
            let state = hands[input.handID]
            if let press = state?.press {
                guard case .window(let wid) = press.owner else { continue }
                let region = byID[wid]?.transform.hitTest(input.cursor, margin: c.hoverMargin)
                out.capturedHandIDs.insert(input.handID)
                out.cursors.append(BrowserCursorState(handID: input.handID, point: input.cursor, windowID: wid,
                                                      region: region, readiness: input.readiness,
                                                      phase: Self.phase(press.mode)))
            } else if let hit = Self.topHit(input.cursor, windows: windows, margin: c.hoverMargin) {
                out.capturedHandIDs.insert(input.handID)
                out.cursors.append(BrowserCursorState(handID: input.handID, point: input.cursor, windowID: hit.id,
                                                      region: hit.region, readiness: input.readiness, phase: .hovering))
            }
        }
        return out
    }

    // MARK: Étapes

    private func begin(_ input: BrowserHandInput, windows: [BrowserWindowSnapshot], out: inout BrowserHandOutput) {
        let id = input.handID
        let hit = Self.topHit(input.cursor, windows: windows, margin: config.hoverMargin)
        var press = Press(owner: .scene, region: nil, startPoint: input.cursor, startTime: lastTime ?? 0,
                          lastPoint: input.cursor, lastContentPoint: nil, lastTime: lastTime ?? 0)

        // Une autre main manipule déjà une fenêtre (sans deux mains en cours) : cette main la rejoint, sauf si elle
        // pince une AUTRE fenêtre.
        if twoHands == nil, let other = engagedHand(excluding: id),
           let w = windows.first(where: { $0.id == other.windowID }),
           hit == nil || hit?.id == other.windowID {
            startTwoHands(windowID: other.windowID, transform: w.transform, a: other.handID, aPoint: other.point,
                          b: id, bPoint: input.cursor, out: &out)
            press.owner = .window(other.windowID)
            press.region = hit?.region
            press.mode = .twoHands
            hands[id]?.press = press
            return
        }

        if let hit {
            press.owner = .window(hit.id)
            press.region = hit.region
            if case .content(let p) = hit.region { press.lastContentPoint = p }
            out.actions.append(.focus(windowID: hit.id))
        }
        hands[id]?.press = press
    }

    private func move(_ input: BrowserHandInput, windows: [Int: BrowserWindowSnapshot], now: Double,
                      out: inout BrowserHandOutput) {
        let id = input.handID
        guard var press = hands[id]?.press else { return }
        defer { hands[id]?.press = press }
        let dt = now - press.lastTime
        let travel = input.cursor.distance(to: press.startPoint)
        press.maxTravel = max(press.maxTravel, travel)

        guard case .window(let wid) = press.owner else {
            press.lastPoint = input.cursor
            press.lastTime = now
            return
        }
        guard let w = windows[wid] else {
            // Fenêtre fermée pendant le geste.
            press.mode = .inert
            return
        }
        let t = w.transform

        if press.mode == .pending, let region = press.region {
            let held = now - press.startTime
            switch region {
            case .titleBar, .edge, .control:
                if press.maxTravel > config.clickSlop || (held >= config.grabHoldDuration && region != .control(.address)
                                                            && !Self.isButton(region)) {
                    press.mode = .moving(startCenter: t.center)
                }
            case .content:
                if press.maxTravel > config.clickSlop { press.mode = .scrolling }
            case .resizeHandle:
                if press.maxTravel > config.clickSlop * 0.5 {
                    press.mode = .resizing(startSize: t.size, startCenter: t.center)
                }
            }
        }

        switch press.mode {
        case .moving(let startCenter):
            let center = NPoint(x: startCenter.x + input.cursor.x - press.startPoint.x,
                                y: startCenter.y + input.cursor.y - press.startPoint.y)
            out.actions.append(.move(windowID: wid, center: center))

        case .scrolling:
            if let local = Self.contentPoint(t, input.cursor) {
                if let last = press.lastContentPoint {
                    let delta = NPoint(x: local.x - last.x, y: local.y - last.y)
                    if delta.length > 0 {
                        out.actions.append(.scroll(windowID: wid, delta: delta, at: local))
                    }
                    if dt > 1e-3 {
                        let v = NPoint(x: delta.x / dt, y: delta.y / dt)
                        // Vitesse lissée (passe-bas) pour l'élan du relâcher.
                        press.velocity = NPoint(x: press.velocity.x * 0.5 + v.x * 0.5, y: press.velocity.y * 0.5 + v.y * 0.5)
                    }
                }
                press.lastContentPoint = local
            }

        case .resizing(let startSize, let startCenter):
            let s = max(t.scale, 0.01)
            let dw = (input.cursor.x - press.startPoint.x) / s
            let dh = (input.cursor.y - press.startPoint.y) / s
            let size = NSize(width: min(BrowserWindowTransform.maxWidth, max(BrowserWindowTransform.minWidth, startSize.width + dw)),
                             height: min(BrowserWindowTransform.maxHeight, max(BrowserWindowTransform.minHeight, startSize.height + dh)))
            // Coin haut-gauche fixe (approximation à plat) : le centre suit la moitié de l'agrandissement.
            let center = NPoint(x: startCenter.x + (size.width - startSize.width) * s / 2,
                                y: startCenter.y + (size.height - startSize.height) * s / 2)
            out.actions.append(.resize(windowID: wid, size: size, center: center))

        case .pending, .twoHands, .inert:
            break
        }
        press.lastPoint = input.cursor
        press.lastTime = now
    }

    private func release(_ id: Int, out: inout BrowserHandOutput, cancelled: Bool, now: Double? = nil) {
        guard let press = hands[id]?.press else { return }
        hands[id]?.press = nil
        guard case .window(let wid) = press.owner else { return }
        switch press.mode {
        case .pending:
            let duration = (now ?? press.lastTime) - press.startTime
            if !cancelled, press.maxTravel <= config.clickSlop, duration <= config.clickMaxDuration,
               let region = press.region {
                out.actions.append(.click(windowID: wid, region: region))
            }
        case .scrolling:
            out.actions.append(.scrollEnded(windowID: wid, velocity: cancelled ? .zero : press.velocity))
        case .moving, .resizing:
            out.actions.append(.manipulationEnded(windowID: wid))
        case .twoHands:
            endTwoHands(&out)
        case .inert:
            break
        }
    }

    private func startTwoHands(windowID: Int, transform t: BrowserWindowTransform, a: Int, aPoint: NPoint,
                               b: Int, bPoint: NPoint, out: inout BrowserHandOutput) {
        // La main déjà engagée termine proprement son geste en cours (déplacement, défilement…).
        if var pa = hands[a]?.press {
            switch pa.mode {
            case .moving, .resizing: out.actions.append(.manipulationEnded(windowID: windowID))
            case .scrolling: out.actions.append(.scrollEnded(windowID: windowID, velocity: .zero))
            default: break
            }
            pa.mode = .twoHands
            hands[a]?.press = pa
        }
        twoHands = TwoHands(windowID: windowID, handA: a, handB: b,
                            startDistance: max(1, aPoint.distance(to: bPoint)),
                            startMid: NPoint.midpoint(aPoint, bPoint),
                            startScale: t.scale, startTiltX: t.tiltX, startTiltY: t.tiltY)
        out.actions.append(.focus(windowID: windowID))
    }

    /// Fin de la manipulation à deux mains : la main restante devient inerte jusqu'à son relâchement (pas de saut).
    private func endTwoHands(_ out: inout BrowserHandOutput) {
        guard let th = twoHands else { return }
        twoHands = nil
        for id in [th.handA, th.handB] where hands[id]?.press?.mode == .twoHands {
            hands[id]?.press?.mode = .inert
        }
        out.actions.append(.manipulationEnded(windowID: th.windowID))
    }

    private func endAll(_ out: inout BrowserHandOutput, cancelled: Bool) {
        for id in Array(hands.keys).sorted() where hands[id]?.press != nil {
            release(id, out: &out, cancelled: cancelled)
        }
        endTwoHands(&out)
    }

    // MARK: Utilitaires

    /// Main (autre que `id`) qui pince actuellement une fenêtre, hors main inerte.
    private func engagedHand(excluding id: Int) -> (handID: Int, windowID: Int, point: NPoint)? {
        for key in hands.keys.sorted() where key != id {
            guard let p = hands[key]?.press, p.mode != .inert, case .window(let wid) = p.owner else { continue }
            return (key, wid, p.lastPoint)
        }
        return nil
    }

    /// Fenêtre la plus en avant sous le point (marge comprise).
    static func topHit(_ p: NPoint, windows: [BrowserWindowSnapshot], margin: Double) -> (id: Int, region: BrowserHitRegion)? {
        // D'abord sans marge (une fenêtre de devant gagne), puis avec la marge.
        for w in windows.reversed() {
            if let r = w.transform.hitTest(p, margin: 0) { return (w.id, r) }
        }
        for w in windows.reversed() {
            if let r = w.transform.hitTest(p, margin: margin) { return (w.id, r) }
        }
        return nil
    }

    static func contentPoint(_ t: BrowserWindowTransform, _ screen: NPoint) -> NPoint? {
        guard let p = t.unproject(screen) else { return nil }
        return NPoint(x: p.x, y: p.y - BrowserChromeLayout.titleBarHeight)
    }

    static func isButton(_ r: BrowserHitRegion) -> Bool {
        if case .control(let k) = r { return k != .address }
        return false
    }

    static func deadZone(_ v: Double, _ dz: Double) -> Double {
        if v > dz { return v - dz }
        if v < -dz { return v + dz }
        return 0
    }

    private static func phase(_ mode: Mode) -> BrowserCursorPhase {
        switch mode {
        case .pending: return .pressed
        case .moving: return .moving
        case .scrolling: return .scrolling
        case .resizing: return .resizing
        case .twoHands: return .twoHands
        case .inert: return .inert
        }
    }
}

// MARK: - Élan du défilement

/// Élan après un défilement aux mains : la vitesse décroît exponentiellement (constante de temps ≈ 0,33 s,
/// proche de la décélération « normale » d'iOS).
public struct BrowserScrollMomentum: Equatable, Sendable {
    public private(set) var velocity: NPoint
    public var timeConstant: Double
    public var stopSpeed: Double
    public static let maxSpeed = 4000.0

    public init(velocity: NPoint, timeConstant: Double = 0.33, stopSpeed: Double = 25) {
        let speed = velocity.length
        let k = speed > Self.maxSpeed && speed > 0 ? Self.maxSpeed / speed : 1
        self.velocity = velocity.x.isFinite && velocity.y.isFinite ? velocity * k : .zero
        self.timeConstant = max(0.05, timeConstant)
        self.stopSpeed = stopSpeed
    }

    public var isFinished: Bool { velocity.length < stopSpeed }

    /// Déplacement pendant `dt` secondes (intégrale exacte de la décroissance), puis mise à jour de la vitesse.
    public mutating func step(_ dt: Double) -> NPoint {
        guard dt > 0, dt.isFinite, !isFinished else { return .zero }
        let decay = exp(-dt / timeConstant)
        let factor = timeConstant * (1 - decay)
        let delta = velocity * factor
        velocity = velocity * decay
        return delta
    }
}
