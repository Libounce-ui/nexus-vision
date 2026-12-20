import Foundation

// Suivi du regard v0.4 — logique pure (Foundation seulement).
// Les maths 3D (ARKit, simd) restent dans l'app ; ici on ne manipule que des points 2D déjà projetés :
//  • calibration affine 2D par moindres carrés (point brut → point visé) ;
//  • session de calibration (5 cibles fixées ~1 s) ;
//  • détection de fixation par dispersion (I-DT glissant) ;
//  • cible regardée parmi des boîtes, avec hystérésis ;
//  • sélection par le regard (temporisation seule, ou regarder + confirmer) ;
//  • clignement volontaire (long) ;
//  • confiance affichable.

// MARK: - État

/// État du suivi du regard, affiché à l'utilisateur.
public enum GazeState: String, Sendable, Codable, CaseIterable {
    case off            // arrêté
    case starting       // session en cours de démarrage
    case unsupported    // appareil incompatible (pas de TrueDepth / pas de suivi simultané)
    case noFace         // aucun visage de l'utilisateur vu par la caméra avant
    case eyesClosed     // yeux fermés / clignement
    case tracking       // regard estimé
    case limited        // regard estimé mais suivi du monde dégradé (mouvement rapide, peu de texture…)

    public var frenchLabel: String {
        switch self {
        case .off: return "Regard arrêté"
        case .starting: return "Démarrage…"
        case .unsupported: return "Non compatible"
        case .noFace: return "Visage non détecté"
        case .eyesClosed: return "Yeux fermés"
        case .tracking: return "Regard suivi"
        case .limited: return "Suivi limité"
        }
    }

    /// Un point de regard peut être publié.
    public var hasGaze: Bool { self == .tracking || self == .limited }
}

/// Où l'utilisateur regarde.
public enum GazeTargetMode: String, Sendable, Codable, CaseIterable {
    /// L'utilisateur regarde l'ÉCRAN (l'aperçu caméra). Cas normal sur iPad / iPhone tenu devant soi.
    case screen
    /// L'utilisateur regarde la scène réelle par-dessus / à côté de l'appareil (préfiguration lunettes).
    case scene

    public var frenchLabel: String {
        switch self {
        case .screen: return "Écran"
        case .scene: return "Scène réelle"
        }
    }
}

// MARK: - Transformation affine 2D

/// u = a·x + b·y + c ; v = d·x + e·y + f.
public struct AffineMap2D: Codable, Equatable, Sendable {
    public var a: Double, b: Double, c: Double
    public var d: Double, e: Double, f: Double

    public init(a: Double, b: Double, c: Double, d: Double, e: Double, f: Double) {
        self.a = a; self.b = b; self.c = c
        self.d = d; self.e = e; self.f = f
    }

    public static let identity = AffineMap2D(a: 1, b: 0, c: 0, d: 0, e: 1, f: 0)

    /// Mise à l'échelle puis translation : u = sx·x + tx ; v = sy·y + ty.
    public static func scaleTranslate(sx: Double, sy: Double, tx: Double, ty: Double) -> AffineMap2D {
        AffineMap2D(a: sx, b: 0, c: tx, d: 0, e: sy, f: ty)
    }

    public func apply(_ p: NPoint) -> NPoint {
        NPoint(x: a * p.x + b * p.y + c, y: d * p.x + e * p.y + f)
    }

    /// Déterminant de la partie linéaire (0 → transformation dégénérée).
    public var determinant: Double { a * e - b * d }

    public var isFinite: Bool {
        [a, b, c, d, e, f].allSatisfy { $0.isFinite }
    }

    /// Même partie linéaire, translation ajoutée.
    public func translated(dx: Double, dy: Double) -> AffineMap2D {
        AffineMap2D(a: a, b: b, c: c + dx, d: d, e: e, f: f + dy)
    }
}

/// Une paire de calibration : point brut mesuré → point réellement regardé.
public struct GazeSample: Codable, Equatable, Sendable {
    public var raw: NPoint
    public var target: NPoint

    public init(raw: NPoint, target: NPoint) {
        self.raw = raw
        self.target = target
    }
}

/// Ajustement d'une transformation affine par moindres carrés.
public enum GazeCalibrator {
    /// Résultat d'un ajustement.
    public struct Fit: Equatable, Sendable {
        public var map: AffineMap2D
        /// Écart quadratique moyen sur les paires (unités de `target`).
        public var rms: Double
        /// Vrai si l'ajustement est affine complet ; faux si seule une translation a été corrigée.
        public var isFullAffine: Bool
    }

    /// Ajuste `target ≈ map(raw)`.
    /// - ≥ 3 paires non alignées : affine complète (6 paramètres) ;
    /// - 1 ou 2 paires, ou points alignés : `base` + translation moyenne ;
    /// - aucune paire : nil.
    public static func fit(_ samples: [GazeSample], base: AffineMap2D = .identity) -> Fit? {
        let valid = samples.filter {
            $0.raw.x.isFinite && $0.raw.y.isFinite && $0.target.x.isFinite && $0.target.y.isFinite
        }
        guard !valid.isEmpty else { return nil }
        let n = Double(valid.count)

        if valid.count >= 3 {
            // Centrage : les termes croisés avec la constante s'annulent, il reste un système 2×2 par axe.
            let mx = valid.reduce(0) { $0 + $1.raw.x } / n
            let my = valid.reduce(0) { $0 + $1.raw.y } / n
            let mu = valid.reduce(0) { $0 + $1.target.x } / n
            let mv = valid.reduce(0) { $0 + $1.target.y } / n
            var sxx = 0.0, sxy = 0.0, syy = 0.0
            var sxu = 0.0, syu = 0.0, sxv = 0.0, syv = 0.0
            for s in valid {
                let x = s.raw.x - mx, y = s.raw.y - my
                let u = s.target.x - mu, v = s.target.y - mv
                sxx += x * x; sxy += x * y; syy += y * y
                sxu += x * u; syu += y * u
                sxv += x * v; syv += y * v
            }
            let det = sxx * syy - sxy * sxy
            // Seuil relatif : points (presque) alignés ou confondus → repli translation.
            let scale = max(sxx, syy)
            if scale > 1e-18, det > 1e-6 * scale * scale {
                let a = (sxu * syy - syu * sxy) / det
                let b = (syu * sxx - sxu * sxy) / det
                let d = (sxv * syy - syv * sxy) / det
                let e = (syv * sxx - sxv * sxy) / det
                let map = AffineMap2D(a: a, b: b, c: mu - a * mx - b * my,
                                      d: d, e: e, f: mv - d * mx - e * my)
                if map.isFinite {
                    return Fit(map: map, rms: rms(map, valid), isFullAffine: true)
                }
            }
        }

        // Translation seule autour de `base`.
        var dx = 0.0, dy = 0.0
        for s in valid {
            let p = base.apply(s.raw)
            dx += s.target.x - p.x
            dy += s.target.y - p.y
        }
        let map = base.translated(dx: dx / n, dy: dy / n)
        guard map.isFinite else { return nil }
        return Fit(map: map, rms: rms(map, valid), isFullAffine: false)
    }

    public static func rms(_ map: AffineMap2D, _ samples: [GazeSample]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(0.0) { acc, s in
            let d = map.apply(s.raw).distance(to: s.target)
            return acc + d * d
        }
        return (sum / Double(samples.count)).squareRoot()
    }
}

/// Calibration mémorisée (paramètres seulement, aucune image).
public struct GazeCalibration: Codable, Equatable, Sendable {
    public var map: AffineMap2D
    /// Écart résiduel (unités normalisées de la vue ou de l'image).
    public var rms: Double
    public var sampleCount: Int
    public var isFullAffine: Bool
    /// Secondes depuis 1970 (affichage « calibré il y a… »).
    public var createdAt: Double
    public var version: Int

    public static let currentVersion = 1

    public init(map: AffineMap2D, rms: Double, sampleCount: Int, isFullAffine: Bool, createdAt: Double,
                version: Int = GazeCalibration.currentVersion) {
        self.map = map
        self.rms = rms
        self.sampleCount = sampleCount
        self.isFullAffine = isFullAffine
        self.createdAt = createdAt
        self.version = version
    }

    /// Qualité lisible : écart résiduel en % de la diagonale de référence.
    public var qualityLabel: String {
        if rms < 0.04 { return "Bonne" }
        if rms < 0.08 { return "Moyenne" }
        return "Faible"
    }
}

// MARK: - Session de calibration (5 cibles)

public enum GazeCalibrationEvent: Equatable, Sendable {
    case none
    /// On passe à la cible d'indice donné (la précédente est acquise ou abandonnée).
    case nextTarget(Int)
    case finished
}

/// Calibration guidée : l'utilisateur fixe chaque cible ~1 s. On ignore le début (saccade), puis on prend la
/// médiane des points bruts. Une cible sans assez de mesures (visage perdu…) est abandonnée après `maxTimePerTarget`.
public struct GazeCalibrationSession: Sendable {
    /// Centre puis 4 coins (repère normalisé de la vue, haut-gauche).
    public static let defaultTargets: [NPoint] = [
        NPoint(x: 0.5, y: 0.5),
        NPoint(x: 0.14, y: 0.16),
        NPoint(x: 0.86, y: 0.16),
        NPoint(x: 0.86, y: 0.84),
        NPoint(x: 0.14, y: 0.84),
    ]

    public let targets: [NPoint]
    public var settleTime: Double
    public var collectTime: Double
    public var maxTimePerTarget: Double
    public var minSamples: Int

    public private(set) var index: Int = 0
    public private(set) var samples: [GazeSample] = []
    public private(set) var skipped: Int = 0
    private var targetStart: Double?
    private var collected: [NPoint] = []

    public init(targets: [NPoint] = GazeCalibrationSession.defaultTargets, settleTime: Double = 0.35,
                collectTime: Double = 0.8, maxTimePerTarget: Double = 3.0, minSamples: Int = 6) {
        self.targets = targets
        self.settleTime = settleTime
        self.collectTime = collectTime
        self.maxTimePerTarget = maxTimePerTarget
        self.minSamples = minSamples
    }

    public var isComplete: Bool { index >= targets.count }

    public var currentTarget: NPoint? { isComplete ? nil : targets[index] }

    /// Avancement global 0…1.
    public var progress: Double {
        guard !targets.isEmpty else { return 1 }
        return min(Double(index) / Double(targets.count), 1)
    }

    /// Avancement de la cible courante 0…1 (pour l'anneau qui se remplit).
    public func targetProgress(at t: Double) -> Double {
        guard let start = targetStart, !isComplete else { return 0 }
        return min(max((t - start) / (settleTime + collectTime), 0), 1)
    }

    /// Donne une mesure brute (nil = pas de regard valide à cet instant).
    public mutating func offer(raw: NPoint?, at t: Double) -> GazeCalibrationEvent {
        guard !isComplete else { return .finished }
        if targetStart == nil { targetStart = t }
        let start = targetStart ?? t
        let elapsed = t - start

        if let p = raw, p.x.isFinite, p.y.isFinite, elapsed >= settleTime {
            collected.append(p)
        }

        let enough = collected.count >= minSamples && elapsed >= settleTime + collectTime
        let timedOut = elapsed >= maxTimePerTarget
        guard enough || timedOut else { return .none }

        if collected.count >= minSamples, let target = currentTarget {
            samples.append(GazeSample(raw: Self.median(collected), target: target))
        } else {
            skipped += 1
        }
        index += 1
        collected.removeAll()
        targetStart = isComplete ? nil : t
        return isComplete ? .finished : .nextTarget(index)
    }

    /// Recommence la cible courante (ex. visage perdu longtemps).
    public mutating func restartCurrentTarget() {
        collected.removeAll()
        targetStart = nil
    }

    /// Calibration résultante, nil s'il y a moins de 3 cibles acquises.
    public func result(base: AffineMap2D, createdAt: Double) -> GazeCalibration? {
        guard samples.count >= 3, let fit = GazeCalibrator.fit(samples, base: base) else { return nil }
        return GazeCalibration(map: fit.map, rms: fit.rms, sampleCount: samples.count,
                               isFullAffine: fit.isFullAffine, createdAt: createdAt)
    }

    /// Médiane par axe (robuste aux clignements et aux saccades résiduelles).
    public static func median(_ points: [NPoint]) -> NPoint {
        guard !points.isEmpty else { return .zero }
        func med(_ v: [Double]) -> Double {
            let s = v.sorted()
            let m = s.count / 2
            return s.count % 2 == 0 ? (s[m - 1] + s[m]) / 2 : s[m]
        }
        return NPoint(x: med(points.map { $0.x }), y: med(points.map { $0.y }))
    }
}

// MARK: - Fixation

public struct GazeFixation: Equatable, Sendable {
    public var center: NPoint
    public var start: Double
    public var duration: Double
    /// Dispersion courante (maxX−minX + maxY−minY).
    public var dispersion: Double
}

/// Détection de fixation par dispersion (I-DT glissant) : le regard est « fixé » quand les points des
/// `minDuration` dernières secondes tiennent dans une dispersion < `maxDispersion`.
public struct FixationDetector: Sendable {
    /// Unités normalisées (image ou vue). 0,06 ≈ 6 % de la largeur.
    public var maxDispersion: Double
    public var minDuration: Double
    /// Trou de mesure au-delà duquel on repart de zéro (visage perdu, clignement long).
    public var maxGap: Double
    /// Fenêtre utilisée pour le centre (les points plus anciens sont oubliés, la fixation continue).
    public var centerWindow: Double

    private var window: [(p: NPoint, t: Double)] = []
    private var runStart: Double?
    public private(set) var current: GazeFixation?

    public init(maxDispersion: Double = 0.06, minDuration: Double = 0.3, maxGap: Double = 0.2,
                centerWindow: Double = 0.6) {
        self.maxDispersion = maxDispersion
        self.minDuration = minDuration
        self.maxGap = maxGap
        self.centerWindow = max(centerWindow, minDuration)
    }

    @discardableResult
    public mutating func add(_ p: NPoint, at t: Double) -> GazeFixation? {
        guard p.x.isFinite, p.y.isFinite else { return current }
        if let last = window.last, t - last.t > maxGap || t < last.t {
            window.removeAll()
            runStart = nil
        }
        window.append((p, t))
        if runStart == nil { runStart = t }

        // Dispersion trop grande : on retire les plus anciens ; la « course » repart du premier restant.
        while window.count > 1 && Self.dispersion(window.map { $0.p }) > maxDispersion {
            window.removeFirst()
            runStart = window.first?.t
        }
        // Vieillissement : la fixation continue, mais le centre suit les points récents.
        while window.count > 1, let first = window.first, t - first.t > centerWindow {
            window.removeFirst()
        }

        let start = runStart ?? t
        let duration = t - start
        guard duration >= minDuration else {
            current = nil
            return nil
        }
        let pts = window.map { $0.p }
        let n = Double(pts.count)
        let center = NPoint(x: pts.reduce(0) { $0 + $1.x } / n, y: pts.reduce(0) { $0 + $1.y } / n)
        current = GazeFixation(center: center, start: start, duration: duration,
                               dispersion: Self.dispersion(pts))
        return current
    }

    public mutating func reset() {
        window.removeAll()
        runStart = nil
        current = nil
    }

    public static func dispersion(_ pts: [NPoint]) -> Double {
        guard let first = pts.first else { return 0 }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in pts.dropFirst() {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return (maxX - minX) + (maxY - minY)
    }
}

// MARK: - Cible regardée

/// Un objet candidat (repère image normalisé).
public struct GazeCandidate: Equatable, Sendable {
    public var id: Int
    public var box: NRect

    public init(id: Int, box: NRect) {
        self.id = id
        self.box = box
    }
}

/// Objet regardé avec hystérésis : on garde la cible tant que le regard reste près de sa boîte ;
/// on n'en change qu'après `switchDelay` ; on la perd après `loseDelay` hors de sa zone collante.
public struct GazeTargeter: Sendable {
    /// Marge ajoutée autour d'une boîte pour y ENTRER (imprécision du regard).
    public var enterMargin: Double
    /// Marge (plus large) pour y RESTER.
    public var stickMargin: Double
    /// Distance maximale au bord pour viser une boîte qui ne contient pas le point.
    public var radius: Double
    public var switchDelay: Double
    public var loseDelay: Double

    public private(set) var currentID: Int?
    private var pendingID: Int?
    private var pendingSince: Double?
    private var outsideSince: Double?

    public init(enterMargin: Double = 0.03, stickMargin: Double = 0.07, radius: Double = 0.06,
                switchDelay: Double = 0.2, loseDelay: Double = 0.4) {
        self.enterMargin = enterMargin
        self.stickMargin = stickMargin
        self.radius = radius
        self.switchDelay = switchDelay
        self.loseDelay = loseDelay
    }

    /// Candidat « brut » sous le point : la plus petite boîte (agrandie de `margin`) qui le contient,
    /// sinon la plus proche par le bord à moins de `radius`.
    public static func candidate(at p: NPoint, in candidates: [GazeCandidate], margin: Double,
                                 radius: Double) -> GazeCandidate? {
        let containing = candidates.filter { $0.box.insetBy(dx: -margin, dy: -margin).contains(p) }
        if let best = containing.min(by: { $0.box.area < $1.box.area }) { return best }
        var nearest: (GazeCandidate, Double)?
        for c in candidates {
            let d = edgeDistance(p, c.box)
            if d <= radius, nearest == nil || d < nearest!.1 { nearest = (c, d) }
        }
        return nearest?.0
    }

    public static func edgeDistance(_ p: NPoint, _ r: NRect) -> Double {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// Met à jour avec le point regardé (nil = pas de regard : la cible est conservée telle quelle).
    @discardableResult
    public mutating func update(point: NPoint?, candidates: [GazeCandidate], at t: Double) -> Int? {
        // Cible disparue de la scène.
        if let id = currentID, !candidates.contains(where: { $0.id == id }) {
            currentID = nil
            outsideSince = nil
        }
        guard let p = point else { return currentID }

        if let id = currentID, let cur = candidates.first(where: { $0.id == id }),
           cur.box.insetBy(dx: -stickMargin, dy: -stickMargin).contains(p) {
            outsideSince = nil
            // Un objet plus petit, à l'intérieur de la cible, peut la remplacer (ex. un stylo sur un livre).
            if let inner = Self.candidate(at: p, in: candidates, margin: 0, radius: 0), inner.id != id,
               inner.box.area < cur.box.area * 0.5 {
                return consider(inner.id, at: t)
            }
            pendingID = nil
            pendingSince = nil
            return currentID
        }

        let best = Self.candidate(at: p, in: candidates, margin: enterMargin, radius: radius)
        if let best = best {
            return consider(best.id, at: t)
        }
        // Rien sous le regard : on perd la cible après `loseDelay`.
        pendingID = nil
        pendingSince = nil
        if currentID != nil {
            if outsideSince == nil { outsideSince = t }
            if let since = outsideSince, t - since >= loseDelay {
                currentID = nil
                outsideSince = nil
            }
        }
        return currentID
    }

    private mutating func consider(_ id: Int, at t: Double) -> Int? {
        if currentID == nil && pendingID == nil {
            // Première cible : même délai, pour ignorer les saccades qui traversent un objet.
            pendingID = id
            pendingSince = t
        } else if pendingID != id {
            pendingID = id
            pendingSince = t
        }
        if let since = pendingSince, pendingID == id, t - since >= switchDelay {
            currentID = id
            pendingID = nil
            pendingSince = nil
            outsideSince = nil
        }
        return currentID
    }

    public mutating func reset() {
        currentID = nil
        pendingID = nil
        pendingSince = nil
        outsideSince = nil
    }
}

// MARK: - Sélection par le regard

public enum GazeSelectionMode: String, Sendable, Codable, CaseIterable {
    /// Mode simple : regarder l'objet `dwellTime` secondes le sélectionne.
    case dwell
    /// Regarder (≥ `armTime`) puis confirmer : pincement OU clignement volontaire (long).
    case lookAndConfirm

    public var frenchLabel: String {
        switch self {
        case .dwell: return "Regarder 1 s"
        case .lookAndConfirm: return "Regarder + pincer / cligner"
        }
    }
}

public enum GazeSelectionEvent: Equatable, Sendable {
    case none
    case select(id: Int)
}

/// Temporisation de sélection. Une cible déjà sélectionnée ne l'est pas à nouveau tant que le regard ne l'a
/// pas quittée (évite l'effet « Midas »).
public struct DwellSelector: Sendable {
    public var mode: GazeSelectionMode
    public var dwellTime: Double
    public var armTime: Double

    public private(set) var targetID: Int?
    private var since: Double?
    private var lastSelectedID: Int?
    private var lastTime: Double = 0

    public init(mode: GazeSelectionMode = .dwell, dwellTime: Double = 1.0, armTime: Double = 0.4) {
        self.mode = mode
        self.dwellTime = dwellTime
        self.armTime = armTime
    }

    /// Avancement 0…1 de la temporisation (anneau affiché). En mode confirmation : 1 = armé.
    public func progress(at t: Double) -> Double {
        guard let id = targetID, let s = since, id != lastSelectedID else { return 0 }
        let needed = mode == .dwell ? dwellTime : armTime
        return min(max((t - s) / max(needed, 1e-3), 0), 1)
    }

    /// Prêt à recevoir une confirmation (mode `lookAndConfirm`).
    public func isArmed(at t: Double) -> Bool {
        mode == .lookAndConfirm && progress(at: t) >= 1
    }

    /// À appeler à chaque mise à jour avec la cible regardée courante. `paused` (yeux fermés) fige le compteur.
    public mutating func update(target: Int?, at t: Double, paused: Bool = false) -> GazeSelectionEvent {
        defer { lastTime = t }
        if paused {
            // Décale le départ pour ne pas compter le temps yeux fermés.
            if let s = since { since = s + max(t - lastTime, 0) }
            return .none
        }
        if target != targetID {
            targetID = target
            since = target == nil ? nil : t
            if target != lastSelectedID { lastSelectedID = nil }
            return .none
        }
        guard mode == .dwell, let id = targetID, id != lastSelectedID, let s = since else { return .none }
        if t - s >= dwellTime {
            lastSelectedID = id
            return .select(id: id)
        }
        return .none
    }

    /// Confirmation (pincement, clignement volontaire). Sélectionne si la cible est armée.
    public mutating func confirm(at t: Double) -> GazeSelectionEvent {
        guard mode == .lookAndConfirm, let id = targetID, id != lastSelectedID, progress(at: t) >= 1 else {
            return .none
        }
        lastSelectedID = id
        return .select(id: id)
    }

    /// Oublie la dernière sélection (ex. sélection effacée par l'utilisateur).
    public mutating func clearLastSelection() {
        lastSelectedID = nil
    }

    public mutating func reset() {
        targetID = nil
        since = nil
        lastSelectedID = nil
    }
}

// MARK: - Clignement volontaire

/// Un clignement naturel dure ~0,1–0,3 s ; un clignement volontaire « long » (les deux yeux fermés
/// entre `minClosed` et `maxClosed`) sert de confirmation.
public struct BlinkDetector: Sendable {
    public var closeThreshold: Double
    public var openThreshold: Double
    public var minClosed: Double
    public var maxClosed: Double

    private var closedSince: Double?
    public private(set) var isClosed = false

    public init(closeThreshold: Double = 0.6, openThreshold: Double = 0.35, minClosed: Double = 0.4,
                maxClosed: Double = 1.5) {
        self.closeThreshold = closeThreshold
        self.openThreshold = openThreshold
        self.minClosed = minClosed
        self.maxClosed = maxClosed
    }

    /// `left`/`right` : coefficients de fermeture 0 (ouvert) … 1 (fermé). Renvoie vrai à la RÉOUVERTURE
    /// qui termine un clignement volontaire.
    public mutating func update(left: Double, right: Double, at t: Double) -> Bool {
        let both = min(left, right)     // les deux yeux doivent être fermés
        if !isClosed {
            if both >= closeThreshold {
                isClosed = true
                closedSince = t
            }
            return false
        }
        // Hystérésis : réouverture quand au moins un œil est franchement ouvert.
        if both < openThreshold {
            isClosed = false
            defer { closedSince = nil }
            guard let s = closedSince else { return false }
            let d = t - s
            return d >= minClosed && d <= maxClosed
        }
        return false
    }

    public mutating func reset() {
        closedSince = nil
        isClosed = false
    }
}

// MARK: - Confiance

public enum GazeConfidence {
    /// Confiance affichable 0…1 (heuristique, à valider par mesure).
    /// - faceDistance : distance visage–appareil en mètres (nil = inconnue) ;
    /// - blink : fermeture moyenne des yeux 0…1 ;
    /// - calibrationRMS : écart résiduel de la calibration (nil = non calibré) ;
    /// - worldTrackingNormal : suivi du monde ARKit normal (utile en mode scène).
    public static func estimate(faceDistance: Double?, blink: Double, calibrationRMS: Double?,
                                worldTrackingNormal: Bool) -> Double {
        var c = 1.0
        if let d = faceDistance, d.isFinite {
            if d < 0.18 { c *= 0.5 }                       // trop près : yeux mal vus
            else if d > 0.7 { c *= max(0.25, 1 - (d - 0.7) * 1.5) }   // loin : précision angulaire en baisse
        } else {
            c *= 0.6
        }
        c *= max(0, 1 - max(blink - 0.2, 0) * 1.6)
        if let r = calibrationRMS, r.isFinite {
            c *= min(max(1 - r * 5, 0.3), 1)
        } else {
            c *= 0.4
        }
        if !worldTrackingNormal { c *= 0.7 }
        return min(max(c, 0), 1)
    }

    /// Taille (en mètres) de l'incertitude latérale à `distance` mètres pour une erreur angulaire donnée.
    public static func lateralError(distance: Double, degrees: Double) -> Double {
        distance * tan(degrees * Double.pi / 180)
    }
}
