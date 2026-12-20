import Foundation

// Sélection mains-libres v0.4 : pincement « appuyer-maintenir », pointage du doigt (rayon + maintien) et
// verrouillage de la cible (la main qui passe devant ne vole pas la sélection).
// Swift pur (Foundation) : testé par `swift test`, utilisé par l'app (AppModel, SceneCoordinator).

// MARK: - Pincement appuyer-maintenir

/// Réglages du pincement maintenu.
public struct PinchHoldConfig: Equatable, Sendable {
    /// Durée du maintien avant sélection (secondes). Un pincement plus court est ignoré.
    public var holdDuration: Double = 0.35
    /// Préparation (0…1, `PinchTargeter.readiness`) à partir de laquelle les doigts sont « joints ».
    public var pressReadiness: Double = 0.85
    /// Hystérésis : pendant le maintien, on reste « joint » au-dessus de ce seuil.
    public var keepReadiness: Double = 0.65
    /// Doigts nettement écartés : la main est (ré)armée en dessous de ce seuil.
    public var releaseReadiness: Double = 0.5
    /// Déplacement maximal du point visé pendant le maintien (repère normalisé) ; au-delà le maintien repart
    /// de zéro au nouveau point (une main qui bouge ne sélectionne pas).
    public var maxDrift: Double = 0.06
    /// Trou entre deux images (secondes) au-delà duquel un maintien en cours repart de zéro.
    public var maxFrameGap: Double = 0.3

    public init() {}
}

/// Ce que le détecteur de pincement voit d'une main à une image.
public struct PinchSample: Equatable, Sendable {
    public var handID: Int
    /// 0 main ouverte … 1 doigts joints.
    public var readiness: Double
    /// Milieu pouce-index (nil si un des deux bouts manque).
    public var aim: NPoint?
    /// Geste stabilisé du suivi des mains.
    public var gesture: HandGesture

    public init(handID: Int, readiness: Double, aim: NPoint?, gesture: HandGesture) {
        self.handID = handID
        self.readiness = readiness.isFinite ? min(1, max(0, readiness)) : 0
        self.aim = aim
        self.gesture = gesture
    }

    public init(hand: TrackedHand) {
        self.init(handID: hand.id, readiness: PinchTargeter.readiness(hand.pose),
                  aim: PinchTargeter.aimPoint(hand.pose), gesture: hand.gesture)
    }

    /// Un poing ou une main ouverte ne pincent jamais (pouce posé sur l'index d'un poing, etc.).
    var isExcludedGesture: Bool { gesture == .fist || gesture == .openPalm }

    func isPressed(_ c: PinchHoldConfig) -> Bool {
        guard aim != nil, !isExcludedGesture else { return false }
        return gesture == .pinch || readiness >= c.pressReadiness
    }

    func isKept(_ c: PinchHoldConfig) -> Bool {
        guard aim != nil, !isExcludedGesture else { return false }
        return gesture == .pinch || readiness >= c.keepReadiness
    }

    func isReleased(_ c: PinchHoldConfig) -> Bool {
        gesture != .pinch && readiness < c.releaseReadiness
    }
}

/// Machine d'états du pincement maintenu :
/// `idle` → (doigts joints, main armée) → `holding` → (maintien ≥ `holdDuration`, point stable) → sélection
/// → `waitingRelease` → (doigts écartés) → `idle`.
/// Une main n'est armée qu'après avoir été vue doigts écartés : une main qui entre dans le champ déjà
/// « pincée », ou des doigts qui se croisent en bougeant, ne déclenchent rien. La disparition de la main
/// annule un maintien en cours mais n'a AUCUN effet sur une sélection déjà faite.
public struct PinchHoldTracker: Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case holding(handID: Int, since: Double, origin: NPoint)
        case waitingRelease(handID: Int)
    }

    public struct Output: Equatable, Sendable {
        /// Main qui maintient (ou vient de déclencher).
        public var handID: Int?
        /// Point visé courant par cette main.
        public var point: NPoint?
        /// Avancement du maintien, 0…1.
        public var progress: Double
        /// Vrai à l'image où le maintien aboutit (une seule fois par pincement).
        public var fired: Bool

        public init(handID: Int? = nil, point: NPoint? = nil, progress: Double = 0, fired: Bool = false) {
            self.handID = handID
            self.point = point
            self.progress = progress
            self.fired = fired
        }
    }

    public var config: PinchHoldConfig
    public private(set) var phase: Phase = .idle
    private var armed: Set<Int> = []
    private var lastTime: Double?

    public init(config: PinchHoldConfig = PinchHoldConfig()) {
        self.config = config
    }

    /// Mains armées (vues doigts écartés depuis leur dernier déclenchement).
    public var armedHands: Set<Int> { armed }

    public mutating func reset() {
        phase = .idle
        armed = []
        lastTime = nil
    }

    public mutating func update(_ samples: [PinchSample], now: Double) -> Output {
        let c = config
        let gap = lastTime.map { now - $0 } ?? 0
        lastTime = now

        // Trou d'images (ou horloge qui recule) : un maintien en cours repart de zéro.
        if gap > c.maxFrameGap || gap < 0 {
            if case .holding(let id, _, _) = phase {
                phase = .idle
                armed.insert(id)
            }
        }

        let ids = Set(samples.map { $0.handID })
        armed = armed.intersection(ids)
        for s in samples where s.isReleased(c) {
            armed.insert(s.handID)
        }

        switch phase {
        case .waitingRelease(let id):
            if !ids.contains(id) || armed.contains(id) {
                phase = .idle
            } else {
                return Output()
            }

        case .holding(let id, let since, let origin):
            guard let s = samples.first(where: { $0.handID == id }), s.isKept(c), let aim = s.aim else {
                // Doigts relâchés trop tôt, poing, main perdue : rien n'est sélectionné. La main reste armée
                // si elle l'était (le maintien n'a pas abouti).
                phase = .idle
                if ids.contains(id) { armed.insert(id) }
                return startIfPossible(samples, now: now)
            }
            if aim.distance(to: origin) > c.maxDrift {
                // La main bouge : on repart de zéro au nouveau point.
                phase = .holding(handID: id, since: now, origin: aim)
                return Output(handID: id, point: aim, progress: 0, fired: false)
            }
            let progress = c.holdDuration > 0 ? (now - since) / c.holdDuration : 1
            if progress >= 1 {
                phase = .waitingRelease(handID: id)
                armed.remove(id)
                return Output(handID: id, point: aim, progress: 1, fired: true)
            }
            return Output(handID: id, point: aim, progress: max(0, progress), fired: false)

        case .idle:
            break
        }
        return startIfPossible(samples, now: now)
    }

    /// Démarre un maintien sur la main armée la plus « jointe ».
    private mutating func startIfPossible(_ samples: [PinchSample], now: Double) -> Output {
        let c = config
        var best: PinchSample?
        for s in samples where s.isPressed(c) && armed.contains(s.handID) {
            if let b = best {
                if s.readiness > b.readiness || (s.readiness == b.readiness && s.handID < b.handID) { best = s }
            } else {
                best = s
            }
        }
        guard let s = best, let aim = s.aim else { return Output() }
        phase = .holding(handID: s.handID, since: now, origin: aim)
        if c.holdDuration <= 0 {
            phase = .waitingRelease(handID: s.handID)
            armed.remove(s.handID)
            return Output(handID: s.handID, point: aim, progress: 1, fired: true)
        }
        return Output(handID: s.handID, point: aim, progress: 0, fired: false)
    }
}

// MARK: - Pointage du doigt

/// Rayon 2D porté par l'index tendu : de l'articulation de base (MCP) vers le bout, prolongé dans l'image.
/// Les calculs d'angle se font dans un repère isotrope (x × `aspect`, `aspect` = largeur / hauteur de l'image)
/// pour qu'un cône de 7° reste un cône de 7° à l'écran.
public struct PointingRay: Equatable, Sendable {
    /// Articulation de base de l'index (repère image normalisé).
    public var base: NPoint
    /// Bout de l'index (origine du rayon).
    public var tip: NPoint
    /// Direction unitaire dans le repère isotrope.
    public var direction: NPoint
    /// Largeur / hauteur de l'image.
    public var aspect: Double

    public init(base: NPoint, tip: NPoint, direction: NPoint, aspect: Double) {
        self.base = base
        self.tip = tip
        self.direction = direction
        self.aspect = aspect
    }

    func iso(_ p: NPoint) -> NPoint { NPoint(x: p.x * aspect, y: p.y) }
    func normalized(fromIso p: NPoint) -> NPoint { NPoint(x: p.x / aspect, y: p.y) }

    /// Point du rayon à la distance `t` (repère isotrope) du bout du doigt, en repère normalisé.
    public func point(at t: Double) -> NPoint {
        let o = iso(tip)
        return normalized(fromIso: NPoint(x: o.x + direction.x * t, y: o.y + direction.y * t))
    }

    /// Distance (repère isotrope) jusqu'à la sortie de l'image ([0,1]², bout du doigt supposé dedans).
    public var exitDistance: Double {
        let o = iso(tip)
        var t = Double.infinity
        if direction.x > 1e-9 { t = min(t, (aspect - o.x) / direction.x) }
        if direction.x < -1e-9 { t = min(t, (0 - o.x) / direction.x) }
        if direction.y > 1e-9 { t = min(t, (1 - o.y) / direction.y) }
        if direction.y < -1e-9 { t = min(t, (0 - o.y) / direction.y) }
        return t.isFinite ? max(0, t) : 0
    }

    /// Point où le rayon quitte l'image (pour le dessin).
    public var exitPoint: NPoint { point(at: exitDistance) }

    /// Entrée et sortie du rayon dans une boîte (méthode des dalles), `nil` si le rayon la manque.
    /// `enter` vaut 0 si le bout du doigt est déjà dans la boîte.
    public func intersection(with box: NRect) -> (enter: Double, exit: Double)? {
        let o = iso(tip)
        let minP = iso(NPoint(x: box.minX, y: box.minY))
        let maxP = iso(NPoint(x: box.maxX, y: box.maxY))
        var t0 = 0.0
        var t1 = Double.infinity
        let axes: [(o: Double, d: Double, lo: Double, hi: Double)] = [
            (o.x, direction.x, minP.x, maxP.x),
            (o.y, direction.y, minP.y, maxP.y),
        ]
        for a in axes {
            if abs(a.d) < 1e-12 {
                if a.o < a.lo || a.o > a.hi { return nil }
            } else {
                var ta = (a.lo - a.o) / a.d
                var tb = (a.hi - a.o) / a.d
                if ta > tb { swap(&ta, &tb) }
                t0 = max(t0, ta)
                t1 = min(t1, tb)
                if t0 > t1 { return nil }
            }
        }
        guard t1.isFinite else { return nil }
        return (enter: t0, exit: t1)
    }

    /// Angle (radians) entre le rayon et la boîte : 0 si le rayon la traverse, sinon angle sous lequel le
    /// point de la boîte le plus proche de la droite est vu depuis le bout du doigt. `nil` si la boîte est
    /// derrière le doigt.
    public func angle(to box: NRect) -> Double? {
        if intersection(with: box) != nil { return 0 }
        let o = iso(tip)
        let c = iso(box.center)
        let along = (c.x - o.x) * direction.x + (c.y - o.y) * direction.y
        guard along > 1e-6 else { return nil }
        // Point du rayon en face du centre, puis point de la boîte le plus proche de ce point.
        let q = NPoint(x: o.x + direction.x * along, y: o.y + direction.y * along)
        let lo = iso(NPoint(x: box.minX, y: box.minY))
        let hi = iso(NPoint(x: box.maxX, y: box.maxY))
        let nearest = NPoint(x: min(max(q.x, lo.x), hi.x), y: min(max(q.y, lo.y), hi.y))
        let v = NPoint(x: nearest.x - o.x, y: nearest.y - o.y)
        let forward = v.x * direction.x + v.y * direction.y
        guard forward > 1e-6 else { return nil }
        let side = abs(v.x * direction.y - v.y * direction.x)
        return atan2(side, forward)
    }
}

/// Objet désigné par le doigt.
public struct PointingTarget: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        /// Le bout du doigt est sur l'objet (main devant l'objet).
        case fingertip
        /// Le rayon traverse l'objet.
        case ray
        /// Objet le plus proche du rayon dans le cône.
        case cone
    }

    public var trackID: Int
    /// Point visé (bout du doigt, milieu de la traversée du rayon, ou point de l'objet le plus proche du rayon).
    public var point: NPoint
    public var kind: Kind

    public init(trackID: Int, point: NPoint, kind: Kind) {
        self.trackID = trackID
        self.point = point
        self.kind = kind
    }
}

public enum PointingTargeter {
    /// Longueur minimale de l'index (MCP → bout) / taille de main pour un rayon fiable.
    public static let minFingerRatio = 0.35
    /// Longueur minimale absolue de l'index (repère normalisé).
    public static let minFingerLength = 0.012
    /// Demi-angle du cône de tolérance (≈ 7°).
    public static let coneHalfAngle = 0.12
    /// Une boîte qui contient le bout du doigt n'est prise d'office que si elle est petite (≤ 20 % de l'image)
    /// ou si la main n'est pas entièrement dedans (base de l'index hors de la boîte) ; sinon c'est un fond
    /// (table, canapé) et on suit le rayon.
    public static let fingertipMaxArea = 0.20

    /// Index tendu : geste « pointer » stabilisé, ou index nettement tendu avec majeur et annulaire repliés
    /// (doigts non joints) quand le classifieur hésite.
    public static func isPointing(_ hand: TrackedHand) -> Bool {
        if hand.gesture == .point { return true }
        guard hand.gesture == .none else { return false }
        let pose = hand.pose
        guard let wrist = pose[.wrist], let ip = pose[.indexPIP], let it = pose[.indexTip],
              let mp = pose[.middlePIP], let mt = pose[.middleTip],
              let rp = pose[.ringPIP], let rt = pose[.ringTip] else { return false }
        let indexOut = wrist.distance(to: it) > wrist.distance(to: ip) * 1.12
        let middleIn = wrist.distance(to: mt) < wrist.distance(to: mp) * 1.05
        let ringIn = wrist.distance(to: rt) < wrist.distance(to: rp) * 1.05
        return indexOut && middleIn && ringIn && PinchTargeter.readiness(pose) < 0.5
    }

    /// Rayon de l'index : direction principale des articulations de l'index (MCP, PIP, DIP, bout), orientée de
    /// la base vers le bout. `nil` si l'index est trop court (replié ou de face) ou incomplet.
    public static func ray(_ pose: HandPose, aspect: Double = 1) -> PointingRay? {
        let a = (aspect.isFinite && aspect > 0.05) ? aspect : 1
        guard let base = pose[.indexMCP], let tip = pose[.indexTip] else { return nil }
        let length = base.distance(to: tip)
        guard length.isFinite, length >= minFingerLength else { return nil }
        if let s = PinchTargeter.handScale(pose), length < minFingerRatio * s { return nil }

        func iso(_ p: NPoint) -> NPoint { NPoint(x: p.x * a, y: p.y) }
        var pts: [NPoint] = [iso(base)]
        if let p = pose[.indexPIP] { pts.append(iso(p)) }
        if let p = pose[.indexDIP] { pts.append(iso(p)) }
        pts.append(iso(tip))

        let chord = NPoint(x: iso(tip).x - iso(base).x, y: iso(tip).y - iso(base).y)
        var dir = chord
        if pts.count >= 3 {
            // Axe principal (covariance 2×2) : moins sensible au bruit d'une seule articulation.
            let n = Double(pts.count)
            let mx = pts.reduce(0) { $0 + $1.x } / n
            let my = pts.reduce(0) { $0 + $1.y } / n
            var sxx = 0.0, syy = 0.0, sxy = 0.0
            for p in pts {
                sxx += (p.x - mx) * (p.x - mx)
                syy += (p.y - my) * (p.y - my)
                sxy += (p.x - mx) * (p.y - my)
            }
            let theta = 0.5 * atan2(2 * sxy, sxx - syy)
            var axis = NPoint(x: cos(theta), y: sin(theta))
            if axis.x * chord.x + axis.y * chord.y < 0 { axis = NPoint(x: -axis.x, y: -axis.y) }
            dir = axis
        }
        let len = (dir.x * dir.x + dir.y * dir.y).squareRoot()
        guard len > 1e-9, len.isFinite else { return nil }
        return PointingRay(base: base, tip: tip, direction: NPoint(x: dir.x / len, y: dir.y / len), aspect: a)
    }

    /// Objet désigné par le rayon. Candidats : pistes hors « person », boîtes valides, pas la main elle-même
    /// (`PinchTargeter.isCoveredByHand`). Ordre :
    /// 1. bout du doigt SUR un objet (petit, ou main pas entièrement dedans) → le plus petit, point = bout du doigt ;
    /// 2. objets traversés par le rayon devant le doigt : un objet qui en contient un autre traversé est écarté
    ///    (on préfère l'objet posé sur la table à la table), puis le premier rencontré ;
    /// 3. à défaut, objets qui contiennent le bout du doigt (fond) → le plus petit ;
    /// 4. à défaut, objet le plus proche du rayon dans le cône `coneHalfAngle`.
    public static func target(ray: PointingRay, tracks: [ObjectTrack], hands: [HandRegion],
                              coneHalfAngle: Double = PointingTargeter.coneHalfAngle) -> PointingTarget? {
        let candidates = tracks.filter { t in
            guard Vocabulary.normalizedCOCO(t.label) != "person", t.box.isValid, t.box.area > 0 else { return false }
            return !PinchTargeter.isCoveredByHand(t.box, isProposal: t.classIndex < 0, hands: hands)
        }
        guard !candidates.isEmpty else { return nil }

        // 1. Bout du doigt sur l'objet.
        var holder: ObjectTrack?
        for t in candidates where t.box.contains(ray.tip) {
            let accepted = t.box.area <= fingertipMaxArea || !t.box.contains(ray.base)
            guard accepted else { continue }
            if holder == nil || t.box.area < holder!.box.area { holder = t }
        }
        if let h = holder {
            return PointingTarget(trackID: h.id, point: ray.tip, kind: .fingertip)
        }

        // 2. Traversée par le rayon, devant le doigt.
        var hits: [(track: ObjectTrack, enter: Double, exit: Double)] = []
        var backgrounds: [(track: ObjectTrack, enter: Double, exit: Double)] = []
        for t in candidates {
            guard let i = ray.intersection(with: t.box) else { continue }
            if t.box.contains(ray.tip) {
                backgrounds.append((track: t, enter: i.enter, exit: i.exit))
            } else {
                hits.append((track: t, enter: i.enter, exit: i.exit))
            }
        }
        if !hits.isEmpty {
            let kept = hits.filter { h in
                !hits.contains { other in other.track.id != h.track.id && PointingTargeter.encloses(h.track.box, other.track.box) }
            }
            let pool = kept.isEmpty ? hits : kept
            var best = pool[0]
            for h in pool.dropFirst() {
                if h.enter < best.enter || (h.enter == best.enter && h.track.box.area < best.track.box.area) {
                    best = h
                }
            }
            return PointingTarget(trackID: best.track.id, point: ray.point(at: 0.5 * (best.enter + best.exit)), kind: .ray)
        }

        // 3. Fond qui contient le doigt (aucun objet devant).
        if !backgrounds.isEmpty {
            var best = backgrounds[0]
            for b in backgrounds.dropFirst() where b.track.box.area < best.track.box.area { best = b }
            return PointingTarget(trackID: best.track.id, point: ray.point(at: 0.5 * (best.enter + best.exit)), kind: .ray)
        }

        // 4. Cône de tolérance.
        var coneBest: ObjectTrack?
        var coneAngle = Double.infinity
        for t in candidates {
            guard let a = ray.angle(to: t.box), a <= coneHalfAngle else { continue }
            if a < coneAngle || (a == coneAngle && t.box.area < (coneBest?.box.area ?? .infinity)) {
                coneBest = t
                coneAngle = a
            }
        }
        guard let c = coneBest else { return nil }
        let center = c.box.center
        let p = NPoint(x: min(max(center.x, c.box.minX), c.box.maxX), y: min(max(center.y, c.box.minY), c.box.maxY))
        return PointingTarget(trackID: c.id, point: p, kind: .cone)
    }

    /// Vrai si `outer` contient entièrement `inner` (et n'est pas la même boîte).
    static func encloses(_ outer: NRect, _ inner: NRect) -> Bool {
        outer.minX <= inner.minX && outer.minY <= inner.minY && outer.maxX >= inner.maxX && outer.maxY >= inner.maxY
            && outer.area > inner.area * 1.05
    }
}

/// Maintien du doigt pointé sur le même objet : la sélection a lieu après `duration` secondes stables.
/// Une perte brève de la cible (≤ `tolerance`) ne remet pas la jauge à zéro. Un seul déclenchement par
/// objet visé.
public struct PointingDwell: Sendable {
    public var duration: Double
    public var tolerance: Double
    public private(set) var trackID: Int?
    private var since: Double = 0
    private var lastSeen: Double = 0
    private var fired = false

    public init(duration: Double = 0.8, tolerance: Double = 0.2) {
        self.duration = duration
        self.tolerance = tolerance
    }

    public mutating func reset() {
        trackID = nil
        since = 0
        lastSeen = 0
        fired = false
    }

    /// `target` : objet visé à cette image (nil : aucun). Renvoie la jauge 0…1 et le déclenchement.
    public mutating func update(target: Int?, now: Double) -> (progress: Double, fire: Bool) {
        if let t = target {
            if t != trackID {
                trackID = t
                since = now
                fired = false
            }
            lastSeen = now
        } else {
            guard trackID != nil, now - lastSeen <= tolerance else {
                reset()
                return (0, false)
            }
        }
        if fired { return (0, false) }
        let progress = duration > 0 ? min(1, max(0, (now - since) / duration)) : 1
        if progress >= 1 && target != nil {
            fired = true
            return (1, true)
        }
        return (progress, false)
    }
}

// MARK: - Moteur de sélection par gestes

public enum SelectionGestureMode: String, Equatable, Sendable {
    /// Aucune main prête.
    case idle
    /// Main qui se prépare à pincer (anneau de préparation).
    case pinchReady
    /// Pincement maintenu en cours (anneau de progression).
    case pinchHolding
    /// Index pointé (rayon + jauge).
    case pointing
}

/// État affichable du geste en cours (publié à chaque image).
public struct SelectionGestureState: Equatable, Sendable {
    public var mode: SelectionGestureMode
    public var handID: Int?
    /// Point visé (pincement : milieu pouce-index ; pointage : point visé sur l'objet).
    public var aim: NPoint?
    /// Main la plus prête à pincer, 0…1.
    public var readiness: Double
    /// Avancement du maintien (pincement) ou de la jauge (pointage), 0…1.
    public var progress: Double
    /// Objet visé (surbrillance).
    public var hoveredTrackID: Int?
    /// Rayon du doigt (pointage) : du bout du doigt jusqu'à l'objet visé ou au bord de l'image.
    public var rayOrigin: NPoint?
    public var rayEnd: NPoint?

    public init(mode: SelectionGestureMode = .idle, handID: Int? = nil, aim: NPoint? = nil, readiness: Double = 0,
                progress: Double = 0, hoveredTrackID: Int? = nil, rayOrigin: NPoint? = nil, rayEnd: NPoint? = nil) {
        self.mode = mode
        self.handID = handID
        self.aim = aim
        self.readiness = readiness
        self.progress = progress
        self.hoveredTrackID = hoveredTrackID
        self.rayOrigin = rayOrigin
        self.rayEnd = rayEnd
    }

    public static let idle = SelectionGestureState()
}

/// Action demandée par un geste abouti.
public enum SelectionGestureAction: Equatable, Sendable {
    /// Sélectionner cette piste (pincement maintenu ou doigt pointé assez longtemps).
    case selectTrack(trackID: Int, point: NPoint, handID: Int, byPointing: Bool)
    /// Pincement maintenu sur une zone sans objet : retour visuel seulement, la sélection en cours est GARDÉE.
    case nothingHere(point: NPoint, handID: Int)
}

public struct SelectionGestureConfig: Equatable, Sendable {
    public var pinch = PinchHoldConfig()
    public var pinchEnabled = true
    public var pointEnabled = true
    /// Maintien du doigt pointé avant sélection (secondes).
    public var pointDwell = 0.8
    /// Préparation à partir de laquelle on montre l'anneau au point visé.
    public var showAimReadiness = 0.3
    /// Préparation à partir de laquelle l'objet sous l'anneau est mis en surbrillance.
    public var hoverReadiness = 0.45

    public init() {}
}

/// Combine pincement maintenu et pointage. Une seule main pilote à la fois ; le pincement est prioritaire.
/// Classe non thread-safe : à utiliser depuis une seule file.
public final class SelectionGestureEngine {
    public var config: SelectionGestureConfig {
        didSet {
            pinch.config = config.pinch
            dwell.duration = config.pointDwell
            if !config.pinchEnabled { pinch.reset() }
            if !config.pointEnabled { dwell.reset() }
        }
    }

    private var pinch: PinchHoldTracker
    private var dwell: PointingDwell
    private var pointingHandID: Int?

    public init(config: SelectionGestureConfig = SelectionGestureConfig()) {
        self.config = config
        self.pinch = PinchHoldTracker(config: config.pinch)
        self.dwell = PointingDwell(duration: config.pointDwell)
    }

    public func reset() {
        pinch.reset()
        dwell.reset()
        pointingHandID = nil
    }

    /// À appeler à chaque image analysée. `tracks` : pistes sélectionnables ; `selectedTrackID` : piste de la
    /// sélection courante (le pointage ne la re-sélectionne pas) ; `aspect` : largeur / hauteur de l'image.
    public func update(hands: [TrackedHand], tracks: [ObjectTrack], selectedTrackID: Int?, aspect: Double,
                       now: Double) -> (state: SelectionGestureState, action: SelectionGestureAction?) {
        let regions = hands.map { HandRegion(pose: $0.pose) }
        let samples = hands.map { PinchSample(hand: $0) }
        var state = SelectionGestureState()
        state.readiness = samples.map { $0.readiness }.max() ?? 0

        // 1. Pincement maintenu (prioritaire).
        if config.pinchEnabled {
            let out = pinch.update(samples, now: now)
            if let id = out.handID, let p = out.point {
                let target = PinchTargeter.target(point: p, tracks: tracks, hands: regions)
                state.mode = .pinchHolding
                state.handID = id
                state.aim = p
                state.progress = min(1, max(0, out.progress))
                state.hoveredTrackID = target?.id
                dwell.reset()
                pointingHandID = nil
                var action: SelectionGestureAction?
                if out.fired {
                    if let t = target {
                        action = .selectTrack(trackID: t.id, point: p, handID: id, byPointing: false)
                    } else {
                        action = .nothingHere(point: p, handID: id)
                    }
                }
                return (state, action)
            }
        }

        // 2. Pointage : on garde la même main tant qu'elle pointe.
        if config.pointEnabled {
            var pointing: (hand: TrackedHand, ray: PointingRay)?
            var ordered = hands
            if let pid = pointingHandID, let i = ordered.firstIndex(where: { $0.id == pid }) {
                let current = ordered.remove(at: i)
                ordered.insert(current, at: 0)
            }
            for h in ordered where PointingTargeter.isPointing(h) {
                if let r = PointingTargeter.ray(h.pose, aspect: aspect) {
                    pointing = (hand: h, ray: r)
                    break
                }
            }
            if let p = pointing {
                if pointingHandID != p.hand.id {
                    pointingHandID = p.hand.id
                    dwell.reset()
                }
                let target = PointingTargeter.target(ray: p.ray, tracks: tracks, hands: regions)
                state.mode = .pointing
                state.handID = p.hand.id
                state.rayOrigin = p.ray.tip
                state.rayEnd = target?.point ?? p.ray.exitPoint
                state.aim = target?.point
                state.hoveredTrackID = target?.trackID
                let dwellTarget = (target?.trackID == selectedTrackID) ? nil : target?.trackID
                let r = dwell.update(target: dwellTarget, now: now)
                state.progress = r.progress
                var action: SelectionGestureAction?
                if r.fire, let t = target {
                    action = .selectTrack(trackID: t.trackID, point: t.point, handID: p.hand.id, byPointing: true)
                }
                return (state, action)
            }
        }
        dwell.reset()
        pointingHandID = nil

        // 3. Main qui se prépare à pincer : anneau au point visé, objet visé en surbrillance.
        guard config.pinchEnabled else { return (state, nil) }
        var best: PinchSample?
        for s in samples where !s.isExcludedGesture {
            if best == nil || s.readiness > best!.readiness { best = s }
        }
        if let b = best, b.readiness >= config.showAimReadiness, let aim = b.aim {
            state.mode = .pinchReady
            state.handID = b.handID
            state.aim = aim
            if b.readiness >= config.hoverReadiness {
                state.hoveredTrackID = PinchTargeter.target(point: aim, tracks: tracks, hands: regions)?.id
            }
        }
        return (state, nil)
    }
}

// MARK: - Verrouillage de la cible

/// Règles qui empêchent la sélection de « partir » avec la main qui passe devant l'objet.
public enum SelectionLock {
    /// Couverture au-delà de laquelle une main est considérée devant l'objet (occlusion).
    public static let occlusionCoverage = 0.2
    /// Couverture en dessous de laquelle la main a quitté l'objet (reprise du suivi).
    public static let clearCoverage = 0.1
    /// Délai de grâce quand la piste disparaît sous une main (secondes).
    public static let handOcclusionGrace = 4.0
    /// Délai de grâce sans main (raté du détecteur, secondes).
    public static let plainGrace = 0.6

    /// Plus grande fraction de `box` couverte par une main.
    public static func handCoverage(of box: NRect, hands: [HandRegion]) -> Double {
        hands.map { $0.coverage(of: box) }.max() ?? 0
    }

    /// Vrai si la nouvelle boîte du suivi ressemble à une main (IoU ≥ 0,5 avec sa zone) ET s'est déplacée de
    /// plus d'un quart de la taille de la boîte précédente : le suivi s'est accroché à la main qui passait devant.
    /// Un objet tenu, plus petit que la main, n'est pas concerné.
    public static func isHandDrift(previous: NRect, candidate: NRect, hands: [HandRegion]) -> Bool {
        guard previous.area > 0, candidate.area > 0 else { return false }
        let moved = previous.center.distance(to: candidate.center) > 0.25 * max(previous.width, previous.height)
        guard moved else { return false }
        for h in hands where h.box.area > 0 {
            if h.box.iou(candidate) >= 0.5 && h.coverage(of: candidate) >= 0.6 { return true }
        }
        return false
    }

    /// Délai de grâce avant de déclarer la cible perdue.
    public static func grace(occludedByHand: Bool) -> Double {
        occludedByHand ? handOcclusionGrace : plainGrace
    }

    /// Libellés compatibles : même classe, ou l'un des deux sans classe (proposition / masque).
    public static func compatible(_ label: String?, _ track: ObjectTrack) -> Bool {
        guard let l = label, track.classIndex >= 0 else { return true }
        return l == track.label
    }

    /// Piste qui reprend la cible à la même place après une occlusion : visible, hors « person », pas la main
    /// elle-même, libellé compatible, meilleur IoU ≥ `minIoU` avec la dernière boîte.
    public static func rebind(lastBox: NRect, label: String?, tracks: [ObjectTrack], hands: [HandRegion],
                              minIoU: Double = 0.35) -> ObjectTrack? {
        var best: ObjectTrack?
        var bestIoU = minIoU
        for t in tracks where t.isVisible && t.box.isValid {
            guard Vocabulary.normalizedCOCO(t.label) != "person", compatible(label, t) else { continue }
            guard !PinchTargeter.isCoveredByHand(t.box, isProposal: t.classIndex < 0, hands: hands) else { continue }
            let iou = t.box.iou(lastBox)
            if iou >= bestIoU {
                bestIoU = iou
                best = t
            }
        }
        return best
    }
}
