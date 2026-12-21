import Foundation

// Contour qui suit en temps réel (v0.5, lot « contour ») — Swift pur, testé par `swift test`.
//
// Principe : la segmentation (SAM 2 ou repli Vision) est lente et asynchrone ; elle ne fournit que des IMAGES
// CLÉS (contour exact d'une image passée, à l'instant `t_k`). Entre deux images clés, le mouvement de l'objet est
// estimé à CHAQUE image caméra (flux optique épars sur l'objet → similarité) et accumulé : T(t) envoie le repère
// de référence vers l'image de l'instant t. Le contour affiché à l'instant t vaut T(t)·contour_ref.
//  • une image clé calculée sur l'image t_k arrive en retard : elle est ramenée dans le repère de référence par
//    T(t_k)⁻¹ (historique des transformations), donc affichée directement à la bonne place ;
//  • fondu enchaîné (smoothstep, 0,2 s) entre l'ancien et le nouveau contour, dans le repère de référence ;
//  • affichage entre deux images caméra (et compensation du retard d'affichage) : interpolation dans
//    l'historique, ou prédiction à vitesse constante (≤ 0,1 s) au-delà de la dernière image suivie ;
//  • politique d'images clés : contour absent, dérive par rapport à la boîte du détecteur, mouvement accumulé
//    (échelle, rotation, déplacement), apparence (qualité du suivi), âge ;
//  • recalage sur la boîte du détecteur si le suivi a manifestement décroché.
// Repère : image normalisée haut-gauche [0,1]². Les rotations sont calculées en repère isotrope (x × aspect).

// MARK: - Transformation affine

/// p' = (a·x + b·y + tx, c·x + d·y + ty).
public struct Affine2D: Equatable, Sendable {
    public var a: Double
    public var b: Double
    public var c: Double
    public var d: Double
    public var tx: Double
    public var ty: Double

    public init(a: Double = 1, b: Double = 0, c: Double = 0, d: Double = 1, tx: Double = 0, ty: Double = 0) {
        self.a = a
        self.b = b
        self.c = c
        self.d = d
        self.tx = tx
        self.ty = ty
    }

    public static let identity = Affine2D()

    public static func translation(_ dx: Double, _ dy: Double) -> Affine2D {
        Affine2D(tx: dx, ty: dy)
    }

    /// Similarité autour de `center` : rotation `angle` (radians, de +x vers +y) et échelle `scale` calculées en
    /// repère isotrope (x × `aspect`, `aspect` = largeur / hauteur de l'image), puis translation `translation`.
    public static func similarity(scale: Double, angle: Double, about center: NPoint, translation: NPoint,
                                  aspect: Double = 1) -> Affine2D {
        let k = aspect.isFinite && aspect > 0 ? aspect : 1
        let cs = scale * cos(angle), sn = scale * sin(angle)
        // D⁻¹ · s·R · D avec D = diag(k, 1).
        let a = cs, b = -sn / k, c = sn * k, d = cs
        return Affine2D(a: a, b: b, c: c, d: d,
                        tx: center.x + translation.x - (a * center.x + b * center.y),
                        ty: center.y + translation.y - (c * center.x + d * center.y))
    }

    /// Boîte `from` envoyée sur la boîte `to` (échelle par axe + translation). Boîte vide : translation des centres.
    public static func mapping(from r: NRect, to s: NRect) -> Affine2D {
        let rw = r.maxX - r.minX, rh = r.maxY - r.minY
        guard rw > 1e-9, rh > 1e-9 else {
            return .translation(s.center.x - r.center.x, s.center.y - r.center.y)
        }
        let sx = (s.maxX - s.minX) / rw, sy = (s.maxY - s.minY) / rh
        return Affine2D(a: sx, d: sy, tx: s.minX - sx * r.minX, ty: s.minY - sy * r.minY)
    }

    @inline(__always)
    public func apply(_ p: NPoint) -> NPoint {
        NPoint(x: a * p.x + b * p.y + tx, y: c * p.x + d * p.y + ty)
    }

    public func apply(_ points: [NPoint]) -> [NPoint] {
        points.map { apply($0) }
    }

    /// `self` puis `next` : p ↦ next(self(p)).
    public func then(_ next: Affine2D) -> Affine2D {
        Affine2D(a: next.a * a + next.b * c, b: next.a * b + next.b * d,
                 c: next.c * a + next.d * c, d: next.c * b + next.d * d,
                 tx: next.a * tx + next.b * ty + next.tx, ty: next.c * tx + next.d * ty + next.ty)
    }

    public var determinant: Double { a * d - b * c }

    public var inverse: Affine2D? {
        let det = determinant
        guard det.isFinite, abs(det) > 1e-12 else { return nil }
        let ia = d / det, ib = -b / det, ic = -c / det, id = a / det
        return Affine2D(a: ia, b: ib, c: ic, d: id, tx: -(ia * tx + ib * ty), ty: -(ic * tx + id * ty))
    }

    public var isFinite: Bool {
        a.isFinite && b.isFinite && c.isFinite && d.isFinite && tx.isFinite && ty.isFinite
    }

    /// Échelle moyenne (√|det|) et angle (radians) en repère isotrope (x × `aspect`).
    public func decomposed(aspect: Double = 1) -> (scale: Double, angle: Double) {
        let k = aspect.isFinite && aspect > 0 ? aspect : 1
        // Partie linéaire en repère isotrope : D · L · D⁻¹ = [a, b·k ; c/k, d].
        let ia = a, ib = b * k, ic = c / k, id = d
        return (abs(determinant).squareRoot(), atan2(ic - ib, ia + id))
    }

    /// Interpolation coefficient par coefficient (transformations proches : images successives).
    public static func lerp(_ x: Affine2D, _ y: Affine2D, _ u: Double) -> Affine2D {
        let v = min(max(u.isFinite ? u : 0, 0), 1)
        return Affine2D(a: x.a + (y.a - x.a) * v, b: x.b + (y.b - x.b) * v, c: x.c + (y.c - x.c) * v,
                        d: x.d + (y.d - x.d) * v, tx: x.tx + (y.tx - x.tx) * v, ty: x.ty + (y.ty - x.ty) * v)
    }

    /// Boîte englobante de points (vide → `.zero`).
    public static func boundingBox(_ points: [NPoint]) -> NRect {
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        for p in points where p.x.isFinite && p.y.isFinite {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        guard minX <= maxX, minY <= maxY else { return .zero }
        return NRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Centre de gravité des sommets (vide → nil).
    public static func centroid(_ points: [NPoint]) -> NPoint? {
        guard !points.isEmpty else { return nil }
        var x = 0.0, y = 0.0
        for p in points { x += p.x; y += p.y }
        return NPoint(x: x / Double(points.count), y: y / Double(points.count))
    }
}

// MARK: - Réglages et sorties

public struct LiveContourConfig: Equatable, Sendable {
    /// Points du contour rééchantillonné.
    public var pointCount = 96
    /// Fondu enchaîné entre deux images clés (secondes).
    public var blendDuration = 0.2
    /// Historique des transformations gardé (secondes) : doit couvrir le retard de la segmentation.
    public var historyDuration = 3.0
    /// Prédiction maximale au-delà de la dernière image suivie (secondes).
    public var maxPrediction = 0.1
    /// Sans nouvelle image suivie depuis ce délai, plus de contour « vivant » (repli de l'appelant).
    public var staleAfter = 0.5
    /// Poids de la mesure instantanée dans la vitesse lissée.
    public var velocityGain = 0.5
    /// Vitesse maximale prise en compte pour la prédiction (tailles d'objet par seconde).
    public var maxSpeed = 4.0
    /// Image clé périmée après ce délai si l'objet bouge, `maxKeyframeAgeStill` s'il est immobile.
    public var maxKeyframeAge = 1.2
    public var maxKeyframeAgeStill = 3.0
    /// Sous cette vitesse (tailles / s), l'objet est jugé immobile.
    public var stillSpeed = 0.08
    /// Mouvement accumulé depuis l'image clé qui demande un nouveau contour : |ln échelle|, rotation (rad),
    /// déplacement du centre (tailles d'objet).
    public var maxScaleChange = 0.15
    public var maxRotation = 0.17
    public var maxShift = 0.5
    /// Qualité du suivi (part de points cohérents, lissée) sous laquelle l'apparence a changé.
    public var minQuality = 0.45
    /// Recoupement avec la boîte du détecteur : sous `driftIoU` pendant `driftStreak` observations → nouvelle
    /// image clé ; sous `lostIoU` pendant `reseedStreak` observations → recalage sur la boîte du détecteur.
    public var driftIoU = 0.5
    public var lostIoU = 0.25
    public var driftStreak = 2
    public var reseedStreak = 3
    /// Au-delà de cette vitesse (tailles / s), la boîte du détecteur (lissée, en retard) n'est pas comparée.
    public var maxObserveSpeed = 1.5

    public init() {}
}

/// Ce qu'il faut dessiner à un instant donné.
public struct LiveContourFrame: Equatable, Sendable {
    public var targetID: Int
    /// Contour (repère image normalisé) ; vide si aucun contour n'est encore connu (boîte seule).
    public var contour: [NPoint]
    /// Boîte englobante du contour (ou de la boîte suivie), bornée à l'image.
    public var box: NRect
    public var time: Double
    /// Qualité lissée du suivi (0…1).
    public var quality: Double
    /// Instant postérieur à la dernière image suivie (prédiction à vitesse constante).
    public var isPredicted: Bool
}

/// Raison de demander une nouvelle segmentation (image clé).
public enum KeyframeNeed: String, Sendable, Equatable {
    case none
    /// Aucun contour : seulement la boîte.
    case missing
    /// Le contour ne recoupe plus la boîte du détecteur.
    case drift
    /// Changement d'échelle, rotation ou déplacement depuis l'image clé.
    case moved
    /// Le suivi perd ses points (forme ou apparence changée, flou).
    case appearance
    /// Image clé trop ancienne.
    case stale
}

// MARK: - Suivi du contour

public struct LiveContourTracker: Equatable, Sendable {

    private struct Velocity: Equatable, Sendable {
        var vx = 0.0, vy = 0.0      // unités normalisées / s
        var logScale = 0.0          // / s
        var angle = 0.0             // rad / s (repère isotrope)

        func blended(with m: Velocity, gain g: Double) -> Velocity {
            Velocity(vx: vx + (m.vx - vx) * g, vy: vy + (m.vy - vy) * g,
                     logScale: logScale + (m.logScale - logScale) * g, angle: angle + (m.angle - angle) * g)
        }

        func scaled(_ k: Double) -> Velocity {
            Velocity(vx: vx * k, vy: vy * k, logScale: logScale * k, angle: angle * k)
        }
    }

    public var config: LiveContourConfig
    public private(set) var targetID: Int?
    /// Largeur / hauteur de l'image (rotations en repère isotrope).
    public private(set) var aspect: Double = 1
    /// Vrai dès qu'un vrai contour est connu (sinon : rectangle de la boîte).
    public private(set) var hasContour = false
    /// Qualité lissée du suivi (part de points cohérents).
    public private(set) var quality: Double = 1
    public private(set) var framesTracked = 0
    public private(set) var framesHeld = 0
    public private(set) var reseeds = 0
    public private(set) var keyframes = 0

    /// Contour cible et contour de départ du fondu, dans le repère de référence.
    private var target: [NPoint] = []
    private var start: [NPoint] = []
    private var blendStart = -1e9
    /// Historique (temps croissants) des transformations référence → image.
    private var times: [Double] = []
    private var transforms: [Affine2D] = []
    private var keyTime = 0.0
    private var keyTransform = Affine2D.identity
    private var velocity = Velocity()
    private var driftCount = 0
    private var driftFlag = false

    public init(config: LiveContourConfig = .init()) {
        self.config = config
    }

    public var isActive: Bool { targetID != nil }
    /// Instant de la dernière image suivie (ou de la cible).
    public var lastTime: Double? { times.last }

    public mutating func clear() {
        targetID = nil
        hasContour = false
        target = []
        start = []
        blendStart = -1e9
        times = []
        transforms = []
        keyTime = 0
        keyTransform = .identity
        velocity = Velocity()
        quality = 1
        driftCount = 0
        driftFlag = false
    }

    public mutating func setAspect(_ value: Double) {
        if value.isFinite && value > 0 { aspect = value }
    }

    /// Nouvelle cible à l'instant `time` : contour absolu (≥ 3 points) ou, à défaut, rectangle de `box`.
    public mutating func setTarget(id: Int, box: NRect, contour: [NPoint], time: Double) {
        clear()   // les compteurs (diagnostic) sont gardés
        let b = box.clampedToUnit()
        let shape: [NPoint]
        if contour.count >= 3 {
            shape = contour
            hasContour = true
        } else {
            shape = [NPoint(x: b.minX, y: b.minY), NPoint(x: b.maxX, y: b.minY),
                     NPoint(x: b.maxX, y: b.maxY), NPoint(x: b.minX, y: b.maxY)]
        }
        let sampled = ContourMath.resample(shape, count: config.pointCount)
        guard sampled.count >= 3, time.isFinite else {
            clear()
            return
        }
        targetID = id
        target = sampled
        start = sampled
        blendStart = time - config.blendDuration
        times = [time]
        transforms = [.identity]
        keyTime = time
        keyTransform = .identity
    }

    /// Image clé : contour absolu calculé sur l'image de l'instant `time` (peut être antérieure à la dernière
    /// image suivie). Ramenée dans le repère de référence, fondu depuis le contour affiché. Refusée (false) sans
    /// cible, avec moins de 3 points ou si `time` précède l'historique.
    @discardableResult
    public mutating func setKeyframe(contour: [NPoint], time: Double) -> Bool {
        guard targetID != nil, contour.count >= 3, time.isFinite, let first = times.first, let now = times.last,
              time >= first - 0.05, let tk = transform(at: time), let inverse = tk.inverse else { return false }
        let fresh = ContourMath.resample(inverse.apply(contour), count: config.pointCount)
        guard fresh.count == config.pointCount else { return false }
        let shown = blended(at: now)
        if shown.count == fresh.count {
            target = ContourMath.align(fresh, to: shown)
            start = shown
            blendStart = now
        } else {
            target = fresh
            start = fresh
            blendStart = now - config.blendDuration
        }
        hasContour = true
        keyTime = time
        keyTransform = tk
        driftCount = 0
        driftFlag = false
        keyframes += 1
        return true
    }

    /// Mouvement mesuré entre l'image précédente et l'image de l'instant `time` (repère normalisé).
    /// nil = mouvement inconnu (trop peu de points, main devant) : la forme reste en place, la vitesse s'amortit.
    /// `measured` : qualité de la mesure (0…1, part de points cohérents).
    public mutating func ingest(motion: Affine2D?, quality measured: Double, time: Double) {
        guard targetID != nil, let lastT = times.last, let last = transforms.last, time.isFinite, time > lastT else {
            return
        }
        let dt = time - lastT
        var next = last
        if let m = motion, m.isFinite, abs(m.determinant) > 1e-9, Self.isPlausible(last.then(m).apply(target)) {
            next = last.then(m)
            if dt < 0.25, let c = Affine2D.centroid(last.apply(target)) {
                let moved = m.apply(c)
                let parts = m.decomposed(aspect: aspect)
                let instant = Velocity(vx: (moved.x - c.x) / dt, vy: (moved.y - c.y) / dt,
                                       logScale: log(max(parts.scale, 1e-6)) / dt, angle: parts.angle / dt)
                velocity = velocity.blended(with: instant, gain: config.velocityGain)
            } else {
                velocity = Velocity()
            }
            framesTracked += 1
        } else {
            velocity = velocity.scaled(0.5)
            framesHeld += 1
        }
        let q = measured.isFinite ? min(max(measured, 0), 1) : 0
        quality += (q - quality) * 0.3
        times.append(time)
        transforms.append(next)
        // Historique borné (au moins 2 entrées).
        let oldest = time - config.historyDuration
        var drop = 0
        while drop < times.count - 2 && times[drop] < oldest { drop += 1 }
        if drop > 0 {
            times.removeFirst(drop)
            transforms.removeFirst(drop)
        }
    }

    /// Boîte du détecteur (ou du suivi Vision) observée à l'instant `time` : contrôle de dérive, recalage.
    public mutating func observe(box: NRect, time: Double) {
        guard targetID != nil, time.isFinite, let first = times.first, time >= first - 0.05,
              let t = transform(at: time) else { return }
        let observed = box.clampedToUnit()
        // Boîte du détecteur lissée (moyenne exponentielle) donc en retard pendant un mouvement rapide : comparée
        // seulement quand le suivi est lent (un suivi décroché perd sa vitesse : il est alors bien contrôlé).
        guard observed.isValid, speed <= config.maxObserveSpeed else { return }
        let predicted = Affine2D.boundingBox(t.apply(target))
        let iou = predicted.iou(observed)
        if iou < config.driftIoU {
            driftCount += 1
        } else {
            driftCount = 0
            driftFlag = false
        }
        if driftCount >= config.driftStreak { driftFlag = true }
        if iou < config.lostIoU && driftCount >= config.reseedStreak {
            // Le suivi a décroché : toute l'histoire est recalée sur la boîte observée.
            let correction = Affine2D.mapping(from: predicted, to: observed)
            transforms = transforms.map { $0.then(correction) }
            keyTransform = keyTransform.then(correction)
            velocity = Velocity()
            reseeds += 1
            driftCount = 0
            driftFlag = true
        }
    }

    /// Transformation référence → image à l'instant `t` : interpolée dans l'historique, ou prolongée à vitesse
    /// constante au-delà de la dernière image (au plus `maxPrediction`). nil sans cible.
    public func transform(at t: Double) -> Affine2D? {
        guard targetID != nil, let lastT = times.last, let last = transforms.last, t.isFinite else { return nil }
        if t >= lastT {
            let dt = min(t - lastT, config.maxPrediction)
            guard dt > 0 else { return last }
            return last.then(prediction(dt, from: last))
        }
        if t <= times[0] { return transforms[0] }
        // Recherche dichotomique de times[i] ≤ t < times[i+1].
        var lo = 0, hi = times.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if times[mid] <= t { lo = mid } else { hi = mid }
        }
        let span = times[hi] - times[lo]
        let u = span > 0 ? (t - times[lo]) / span : 0
        return Affine2D.lerp(transforms[lo], transforms[hi], u)
    }

    /// Contour cible (sans fondu) à l'instant `t` : sert de masque au suivi. Vide sans cible.
    public func polygon(at t: Double) -> [NPoint] {
        guard let tr = transform(at: t) else { return [] }
        return tr.apply(target)
    }

    /// Ce qu'il faut dessiner à l'instant `t` ; nil sans cible, pour une autre cible, ou si plus aucune image
    /// n'a été suivie depuis `staleAfter`.
    public func frame(at t: Double, id: Int? = nil) -> LiveContourFrame? {
        guard let tid = targetID, id == nil || id == tid, let lastT = times.last, t.isFinite,
              t - lastT <= config.staleAfter, let tr = transform(at: t) else { return nil }
        let shape = tr.apply(blended(at: t))
        let box = Affine2D.boundingBox(shape).clampedToUnit()
        return LiveContourFrame(targetID: tid, contour: hasContour ? shape : [], box: box, time: t,
                                quality: quality, isPredicted: t > lastT)
    }

    /// Vitesse du centre en tailles d'objet par seconde.
    public var speed: Double {
        guard let last = transforms.last else { return 0 }
        let box = Affine2D.boundingBox(last.apply(target))
        let size = max(box.width, box.height, 1e-3)
        return (velocity.vx * velocity.vx + velocity.vy * velocity.vy).squareRoot() / size
    }

    /// Faut-il une nouvelle segmentation ? (L'appelant borne la fréquence et n'en garde qu'une en vol.)
    public func keyframeNeed() -> KeyframeNeed {
        guard targetID != nil, let last = transforms.last, let lastT = times.last else { return .none }
        if !hasContour { return .missing }
        if driftFlag { return .drift }
        if let inverse = keyTransform.inverse {
            let since = inverse.then(last)                 // image clé → maintenant
            let parts = since.decomposed(aspect: aspect)
            let keyShape = keyTransform.apply(target)
            let keyBox = Affine2D.boundingBox(keyShape)
            let size = max(keyBox.width, keyBox.height, 1e-3)
            let shift = Affine2D.centroid(keyShape).map { since.apply($0).distance(to: $0) / size } ?? 0
            if abs(log(max(parts.scale, 1e-6))) > config.maxScaleChange || abs(parts.angle) > config.maxRotation
                || shift > config.maxShift {
                return .moved
            }
        }
        let age = lastT - keyTime
        if quality < config.minQuality && age >= 0.6 { return .appearance }
        let maxAge = speed < config.stillSpeed ? config.maxKeyframeAgeStill : config.maxKeyframeAge
        if age > maxAge { return .stale }
        return .none
    }

    // MARK: Détails

    /// Forme encore dans un voisinage raisonnable de l'image (mesure aberrante sinon : forme gardée).
    private static func isPlausible(_ shape: [NPoint]) -> Bool {
        let b = Affine2D.boundingBox(shape)
        let c = b.center
        return b.width.isFinite && b.height.isFinite && b.width <= 3 && b.height <= 3 && b.width > 1e-4
            && b.height > 1e-4 && c.x >= -1 && c.x <= 2 && c.y >= -1 && c.y <= 2
    }

    /// Contour du fondu à l'instant `t`, repère de référence.
    private func blended(at t: Double) -> [NPoint] {
        guard start.count == target.count, config.blendDuration > 0 else { return target }
        let raw = (t - blendStart) / config.blendDuration
        guard raw < 1 else { return target }
        let u = max(0, raw)
        let s = u * u * (3 - 2 * u)
        var out: [NPoint] = []
        out.reserveCapacity(target.count)
        for i in 0..<target.count {
            let p = start[i], q = target[i]
            out.append(NPoint(x: p.x + (q.x - p.x) * s, y: p.y + (q.y - p.y) * s))
        }
        return out
    }

    /// Mouvement prédit pendant `dt` (vitesse lissée, bornée), autour du centre courant.
    private func prediction(_ dt: Double, from last: Affine2D) -> Affine2D {
        let shape = last.apply(target)
        guard let c = Affine2D.centroid(shape) else { return .identity }
        let box = Affine2D.boundingBox(shape)
        let size = max(box.width, box.height, 1e-3)
        var vx = velocity.vx, vy = velocity.vy
        let v = (vx * vx + vy * vy).squareRoot()
        let vmax = config.maxSpeed * size
        if v > vmax, v > 0 {
            vx *= vmax / v
            vy *= vmax / v
        }
        let logScale = min(max(velocity.logScale * dt, -0.2), 0.2)
        let angle = min(max(velocity.angle * dt, -0.3), 0.3)
        return Affine2D.similarity(scale: exp(logScale), angle: angle, about: c,
                                   translation: NPoint(x: vx * dt, y: vy * dt), aspect: aspect)
    }
}

// MARK: - Compteurs de segmentation (diagnostic)

/// Compteurs de la segmentation (SAM 2 puis repli Vision), pour le panneau Performance et le JSON de diagnostic.
public struct SegmentationCounters: Equatable, Sendable {
    public enum SAMOutcome: Sendable { case mask, empty, degenerate, error }

    public var requests = 0
    public var samMasks = 0
    /// Masque SAM vide, minuscule ou couvrant tout le recadrage.
    public var samEmpty = 0
    /// Logits constants (sortie Core ML inutilisable, cas observé au simulateur).
    public var samDegenerate = 0
    public var samErrors = 0
    public var visionMasks = 0
    public var failures = 0
    /// Durées (ms) : dernière demande complète, moyenne glissante, et moyennes par étage SAM.
    public var lastMilliseconds = 0.0
    public var meanMilliseconds = 0.0
    public var encoderMilliseconds = 0.0
    public var decoderMilliseconds = 0.0
    /// Unités de calcul de SAM 2 (« GPU », « ANE », « CPU », « décodeur CPU »).
    public var computeUnits = ""

    public init() {}

    public var samAttempts: Int { samMasks + samEmpty + samDegenerate + samErrors }

    /// Part des essais SAM sans masque utilisable (vides + dégénérés), 0…1.
    public var emptyShare: Double {
        samAttempts > 0 ? Double(samEmpty + samDegenerate) / Double(samAttempts) : 0
    }

    public mutating func recordSAM(_ outcome: SAMOutcome, encoderMs: Double = 0, decoderMs: Double = 0) {
        switch outcome {
        case .mask: samMasks += 1
        case .empty: samEmpty += 1
        case .degenerate: samDegenerate += 1
        case .error: samErrors += 1
        }
        if encoderMs > 0, encoderMs.isFinite { encoderMilliseconds = Self.ema(encoderMilliseconds, encoderMs) }
        if decoderMs > 0, decoderMs.isFinite { decoderMilliseconds = Self.ema(decoderMilliseconds, decoderMs) }
    }

    /// Fin d'une demande : `source` "sam2", "vision" ou autre (échec).
    public mutating func recordResult(source: String, milliseconds: Double) {
        requests += 1
        if source == "vision" { visionMasks += 1 } else if source != "sam2" { failures += 1 }
        if milliseconds.isFinite, milliseconds >= 0 {
            lastMilliseconds = milliseconds
            meanMilliseconds = requests == 1 ? milliseconds : Self.ema(meanMilliseconds, milliseconds)
        }
    }

    /// « SAM 2 GPU : 12/15 masques (vides 20 %) · Vision 2 · 180 ms ».
    public var summary: String {
        var parts: [String] = []
        let units = computeUnits.isEmpty ? "" : " \(computeUnits)"
        if samAttempts > 0 {
            var s = "SAM 2\(units) : \(samMasks)/\(samAttempts) masques (vides \(Int((emptyShare * 100).rounded())) %"
            if samDegenerate > 0 { s += ", dégénérés \(samDegenerate)" }
            if samErrors > 0 { s += ", erreurs \(samErrors)" }
            parts.append(s + ")")
        }
        if visionMasks > 0 { parts.append("Vision \(visionMasks)") }
        if failures > 0 { parts.append("échecs \(failures)") }
        if requests > 0 { parts.append("\(Int(meanMilliseconds.rounded())) ms") }
        return parts.isEmpty ? "aucune segmentation" : parts.joined(separator: " · ")
    }

    private static func ema(_ old: Double, _ value: Double) -> Double {
        old <= 0 ? value : old + (value - old) * 0.2
    }
}
