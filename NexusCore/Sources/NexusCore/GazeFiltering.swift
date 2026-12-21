import Foundation

// Suivi du regard v0.5 — détection de fixation, calibration guidée, filtrage, « magnétisme », placement,
// affinage implicite. Foundation seulement ; tout est en mémoire vive.

// MARK: - Fixation pendant une cible de calibration

/// Attend un regard STABLE sur la cible, puis collecte ~0,8 s d'images proches du centre de fixation.
/// Les saccades (regard qui part ailleurs plus de `breakTime`) font recommencer la collecte ; les clignements et
/// les trous de mesure sont ignorés. Les seuils se relâchent si la mesure est très bruitée (jusqu'à ×2).
public struct GazeFixationCollector: Sendable {
    public enum Phase: String, Sendable {
        case settling       // temps de saccade vers la cible
        case searching      // en attente d'un regard stable
        case collecting     // regard stable : collecte
        case done           // assez d'images
        case timedOut       // abandon (visage perdu, regard instable)
    }

    public var settleTime: Double
    public var stableWindow: Double
    /// Rayon RMS maximal (degrés) des directions sur `stableWindow` pour déclarer la fixation.
    public var stableRadiusDeg: Double
    /// Écart maximal (degrés) au centre de fixation pour accepter une image.
    public var acceptRadiusDeg: Double
    public var collectDuration: Double
    public var minCollect: Double
    public var maxTime: Double
    public var maxBlink: Double
    public var breakTime: Double
    public var maxGap: Double

    public private(set) var phase: Phase = .settling
    public private(set) var accepted: [GazeObservation] = []
    public private(set) var collectedTime: Double = 0
    /// Collectes recommencées après une saccade.
    public private(set) var restarts = 0

    private var start: Double?
    private var lastTime: Double?
    private var window: [(t: Double, yaw: Double, pitch: Double)] = []
    private var center: (yaw: Double, pitch: Double)?
    private var outsideSince: Double?
    private var lastAcceptTime: Double?

    public init(settleTime: Double = 0.3, stableWindow: Double = 0.2, stableRadiusDeg: Double = 0.9,
                acceptRadiusDeg: Double = 2.0, collectDuration: Double = 0.8, minCollect: Double = 0.4,
                maxTime: Double = 4.5, maxBlink: Double = 0.45, breakTime: Double = 0.15, maxGap: Double = 0.25) {
        self.settleTime = settleTime
        self.stableWindow = stableWindow
        self.stableRadiusDeg = stableRadiusDeg
        self.acceptRadiusDeg = acceptRadiusDeg
        self.collectDuration = collectDuration
        self.minCollect = minCollect
        self.maxTime = maxTime
        self.maxBlink = maxBlink
        self.breakTime = breakTime
        self.maxGap = maxGap
    }

    public var isFinished: Bool { phase == .done || phase == .timedOut }

    /// 0…1 : remplissage de l'anneau (seulement pendant la collecte, pour montrer que la fixation est détectée).
    public var progress: Double {
        switch phase {
        case .done: return 1
        case .collecting: return min(collectedTime / max(collectDuration, 1e-3), 1)
        default: return 0
        }
    }

    @discardableResult
    public mutating func offer(_ observation: GazeObservation?, at t: Double) -> Phase {
        if isFinished { return phase }
        if start == nil { start = t }
        let elapsed = t - (start ?? t)
        defer { lastTime = t }

        if elapsed >= maxTime {
            phase = collectedTime >= minCollect ? .done : .timedOut
            return phase
        }
        if let last = lastTime, t - last > maxGap {
            window.removeAll()
            if phase == .collecting { restartCollection() }
        }
        guard let o = observation, o.blink <= maxBlink else { return phase }

        let a = GazeAngles.of(o.rawDirectionDevice)
        let yaw = a.yaw / GazeAngles.degree, pitch = a.pitch / GazeAngles.degree
        window.append((t, yaw, pitch))
        while let f = window.first, t - f.t > stableWindow { window.removeFirst() }

        if elapsed < settleTime {
            phase = .settling
            return phase
        }
        // Mesure très bruitée : on relâche progressivement les seuils après 1,5 s.
        let relax = 1 + min(max(elapsed - 1.5, 0) * 0.5, 1.0)

        switch phase {
        case .settling, .searching:
            phase = .searching
            if let first = window.first, t - first.t >= stableWindow * 0.75, window.count >= 4,
               Self.rmsRadius(window.map { ($0.yaw, $0.pitch) }) <= stableRadiusDeg * relax {
                let m = Self.mean(window.map { ($0.yaw, $0.pitch) })
                center = m
                phase = .collecting
                outsideSince = nil
                lastAcceptTime = nil
                accept(o, yaw: yaw, pitch: pitch, at: t)
            }
        case .collecting:
            guard let c = center else {
                phase = .searching
                return phase
            }
            let d = GazeAngles.degreesBetween(yaw1: yaw * GazeAngles.degree, pitch1: pitch * GazeAngles.degree,
                                              yaw2: c.yaw * GazeAngles.degree, pitch2: c.pitch * GazeAngles.degree)
            if d <= acceptRadiusDeg * relax {
                outsideSince = nil
                accept(o, yaw: yaw, pitch: pitch, at: t)
            } else {
                if outsideSince == nil { outsideSince = t }
                if let s = outsideSince, t - s >= breakTime {
                    // Saccade : le regard a quitté la cible. On recommence (les images déjà prises sont douteuses).
                    restartCollection()
                    restarts += 1
                    phase = .searching
                }
            }
        case .done, .timedOut:
            break
        }
        if phase == .collecting && collectedTime >= collectDuration { phase = .done }
        return phase
    }

    private mutating func accept(_ o: GazeObservation, yaw: Double, pitch: Double, at t: Double) {
        accepted.append(o)
        if let last = lastAcceptTime { collectedTime += min(max(t - last, 0), 0.05) }
        lastAcceptTime = t
        // Centre = moyenne courante des images acceptées (suit une lente dérive de la tête).
        if var c = center {
            let n = Double(accepted.count)
            c.yaw += (yaw - c.yaw) / max(n, 1)
            c.pitch += (pitch - c.pitch) / max(n, 1)
            center = c
        }
    }

    private mutating func restartCollection() {
        accepted.removeAll()
        collectedTime = 0
        center = nil
        outsideSince = nil
        lastAcceptTime = nil
        if phase == .collecting { phase = .searching }
    }

    static func mean(_ pts: [(Double, Double)]) -> (yaw: Double, pitch: Double) {
        guard !pts.isEmpty else { return (0, 0) }
        let n = Double(pts.count)
        return (pts.reduce(0) { $0 + $1.0 } / n, pts.reduce(0) { $0 + $1.1 } / n)
    }

    /// Rayon RMS autour de la moyenne (même unité que l'entrée).
    static func rmsRadius(_ pts: [(Double, Double)]) -> Double {
        guard pts.count > 1 else { return 0 }
        let m = mean(pts)
        let s = pts.reduce(0.0) { acc, p in
            let dx = p.0 - m.yaw, dy = p.1 - m.pitch
            return acc + dx * dx + dy * dy
        }
        return (s / Double(pts.count)).squareRoot()
    }
}

// MARK: - Procédure de calibration (≥ 9 points + vérification)

/// Calibration guidée : N cibles (9 par défaut, 13 possible) avec détection de fixation, ajustement robuste,
/// puis cibles de VÉRIFICATION jamais utilisées pour l'ajustement → précision mesurée en degrés.
/// Chaque point peut être refait depuis l'écran de résultat.
public struct GazeCalibrationProcedure: Sendable {
    public enum Stage: String, Sendable {
        case calibrating, validating, review, failed
    }

    public struct PointResult: Equatable, Sendable {
        /// Cible, repère normalisé de la vue plein écran.
        public var target: NPoint
        /// Médiane des images acceptées.
        public var sample: GazeAngleSample
        /// Image médiane (pour dessiner le point estimé ; mémoire vive seulement).
        public var representative: GazeObservation
        public var restarts: Int
    }

    /// 3×3 : centre, coins, milieux des bords (marges 8 % / 10 %).
    public static let nineTargets: [NPoint] = [
        NPoint(x: 0.5, y: 0.5),
        NPoint(x: 0.08, y: 0.1), NPoint(x: 0.92, y: 0.1), NPoint(x: 0.92, y: 0.9), NPoint(x: 0.08, y: 0.9),
        NPoint(x: 0.5, y: 0.1), NPoint(x: 0.92, y: 0.5), NPoint(x: 0.5, y: 0.9), NPoint(x: 0.08, y: 0.5),
    ]
    /// 9 + 4 points intermédiaires.
    public static let thirteenTargets: [NPoint] = nineTargets + [
        NPoint(x: 0.29, y: 0.3), NPoint(x: 0.71, y: 0.3), NPoint(x: 0.71, y: 0.7), NPoint(x: 0.29, y: 0.7),
    ]
    /// Cibles de vérification, distinctes des cibles de calibration.
    public static let defaultValidationTargets: [NPoint] = [
        NPoint(x: 0.36, y: 0.2), NPoint(x: 0.8, y: 0.36), NPoint(x: 0.64, y: 0.8), NPoint(x: 0.2, y: 0.64),
        NPoint(x: 0.5, y: 0.38),
    ]

    public let calibrationTargets: [NPoint]
    public let validationTargets: [NPoint]
    public var minCalibrationPoints: Int

    public private(set) var stage: Stage = .calibrating
    public private(set) var index = 0
    public private(set) var calibration: [PointResult?]
    public private(set) var validation: [PointResult?]
    /// Ajustement sur les points de calibration seuls (c'est lui qui est vérifié).
    public private(set) var fit: GazeFitReport?
    public private(set) var validationResult: GazeValidationResult?
    public private(set) var failureReason: String?
    public private(set) var collector: GazeFixationCollector
    private let collectorTemplate: GazeFixationCollector
    private var redoing: Int?
    private var lastTarget: GazeVec3 = .zero

    public init(calibrationTargets: [NPoint] = GazeCalibrationProcedure.nineTargets,
                validationTargets: [NPoint] = GazeCalibrationProcedure.defaultValidationTargets,
                collector: GazeFixationCollector = GazeFixationCollector(), minCalibrationPoints: Int = 6) {
        self.calibrationTargets = calibrationTargets
        self.validationTargets = validationTargets
        self.calibration = Array(repeating: nil, count: calibrationTargets.count)
        self.validation = Array(repeating: nil, count: validationTargets.count)
        self.collector = collector
        self.collectorTemplate = collector
        self.minCalibrationPoints = min(max(minCalibrationPoints, 3), max(calibrationTargets.count, 3))
    }

    public var currentTarget: NPoint? {
        switch stage {
        case .calibrating: return index < calibrationTargets.count ? calibrationTargets[index] : nil
        case .validating: return index < validationTargets.count ? validationTargets[index] : nil
        case .review, .failed: return nil
        }
    }

    /// Nombre de cibles de l'étape en cours.
    public var stageCount: Int { stage == .validating ? validationTargets.count : calibrationTargets.count }

    public var isRedoing: Bool { redoing != nil }

    public var acquiredCalibrationCount: Int { calibration.compactMap { $0 }.count }

    /// Donne l'image courante. `targetDevice` : cible courante dans D (m), calculée par l'appelant.
    /// Renvoie vrai si l'étape ou la cible a changé.
    @discardableResult
    public mutating func offer(_ observation: GazeObservation?, targetDevice: GazeVec3, at t: Double) -> Bool {
        guard stage == .calibrating || stage == .validating else { return false }
        lastTarget = targetDevice
        collector.offer(observation, at: t)
        guard collector.isFinished else { return false }

        let result = makeResult()
        if stage == .calibrating {
            calibration[index] = result
            if redoing != nil {
                redoing = nil
                refit()
                revalidate()
                stage = .review
            } else {
                // Cible suivante encore manquante (après un échec, seules les manquantes sont redemandées).
                index += 1
                while index < calibrationTargets.count && calibration[index] != nil { index += 1 }
                if index >= calibrationTargets.count { finishCalibration() }
            }
        } else {
            validation[index] = result.map { (r: PointResult) -> PointResult in
                var v = r
                v.sample.kind = .validation
                return v
            }
            index += 1
            if index >= validationTargets.count {
                revalidate()
                stage = .review
            }
        }
        collector = collectorTemplate
        return true
    }

    private func makeResult() -> PointResult? {
        guard collector.phase == .done, let target = currentTarget else { return nil }
        let obs = collector.accepted
        let samples = obs.compactMap { GazeAngleSample.make(observation: $0, target: lastTarget) }
        guard samples.count >= 3, let median = GazeAngleSample.median(samples) else { return nil }
        // Image représentative : celle dont le regard brut est le plus proche de la médiane.
        let rep = obs.min(by: { a, b in
            let ra = a.rawAngles, rb = b.rawAngles
            let da = abs(ra.yaw - median.rawYaw) + abs(ra.pitch - median.rawPitch)
            let db = abs(rb.yaw - median.rawYaw) + abs(rb.pitch - median.rawPitch)
            return da < db
        }) ?? obs[obs.count / 2]
        return PointResult(target: target, sample: median, representative: rep, restarts: collector.restarts)
    }

    private mutating func finishCalibration() {
        let samples = calibration.compactMap { $0?.sample }
        guard samples.count >= minCalibrationPoints else {
            stage = .failed
            failureReason = "\(samples.count) point\(samples.count > 1 ? "s" : "") acquis sur \(calibrationTargets.count) : gardez le visage face à l'appareil, à bonne distance, et fixez chaque point."
            return
        }
        refit()
        guard fit != nil else {
            stage = .failed
            failureReason = "Ajustement impossible avec ces mesures : recommencez."
            return
        }
        stage = .validating
        index = 0
    }

    private mutating func refit() {
        let samples = calibration.compactMap { $0?.sample }
        if let f = GazeModelFitter.fit(samples) { fit = f }
    }

    private mutating func revalidate() {
        let samples = validation.compactMap { $0?.sample }
        guard let model = fit?.model, !samples.isEmpty else {
            validationResult = nil
            return
        }
        validationResult = GazeValidationResult.evaluate(model: model, samples: samples)
    }

    /// Refaire une cible de calibration depuis l'écran de résultat (le modèle et la vérification sont recalculés).
    public mutating func redo(calibrationPoint i: Int) {
        guard i >= 0, i < calibrationTargets.count, stage == .review else { return }
        stage = .calibrating
        index = i
        redoing = i
        collector = collectorTemplate
    }

    /// Après un échec : redemande seulement les cibles manquantes.
    public mutating func resumeMissing() {
        guard stage == .failed, let first = calibration.firstIndex(where: { $0 == nil }) else { return }
        stage = .calibrating
        index = first
        redoing = nil
        failureReason = nil
        collector = collectorTemplate
    }

    /// Refaire toute la vérification (le modèle ne change pas).
    public mutating func restartValidation() {
        guard fit != nil, stage == .review else { return }
        validation = Array(repeating: nil, count: validationTargets.count)
        validationResult = nil
        stage = .validating
        index = 0
        collector = collectorTemplate
    }

    /// Passer la vérification (la précision ne sera alors qu'estimée par validation croisée).
    public mutating func skipValidation() {
        guard stage == .validating, fit != nil else { return }
        stage = .review
        collector = collectorTemplate
        revalidate()
    }

    /// Tous les échantillons acquis (calibration + vérification) — gardés en mémoire vive pour l'affinage.
    public var allSamples: [GazeAngleSample] {
        calibration.compactMap { $0?.sample } + validation.compactMap { $0?.sample }
    }

    /// Modèle final : ajusté sur la calibration ET la vérification (plus de données). La précision affichée
    /// reste celle mesurée AVANT d'inclure les points de vérification.
    public func finalReport() -> GazeFitReport? {
        let samples = allSamples
        guard !samples.isEmpty else { return nil }
        return GazeModelFitter.fit(samples) ?? fit
    }

    public func record(orientation: GazeScreenOrientation, createdAt: Double) -> GazeCalibrationRecord? {
        guard stage == .review, let final = finalReport() else { return nil }
        let samples = allSamples
        return GazeCalibrationRecord(orientation: orientation, model: final.model, sampleCount: samples.count,
                                     cvErrorDeg: fit?.cvErrorDeg ?? final.cvErrorDeg,
                                     validationErrorDeg: validationResult?.meanDeg,
                                     validationP95Deg: validationResult?.p95Deg,
                                     meanDistance: GazeStatistics.mean(samples.map { $0.distance }),
                                     createdAt: createdAt)
    }

    /// Erreur (degrés) de chaque point de calibration sous le modèle courant (nil = point manquant).
    public var calibrationErrorsDeg: [Double?] {
        guard let model = fit?.model else { return calibration.map { _ in nil } }
        return calibration.map { $0.map { model.errorDegrees($0.sample) } }
    }
}

// MARK: - Stabilisation du point regardé

/// Anti-tremblement : fixation (moyenne), saccade (saut immédiat, sans retard), poursuite (filtre 1 €).
/// Les seuils sont en DEGRÉS : l'appelant donne le facteur `unitsPerDegree` de ses unités (points d'écran,
/// pixels d'image).
public struct GazeStabilizer: Sendable {
    public enum Motion: String, Sendable, Codable {
        case fixation, saccade, pursuit
    }

    public struct Output: Equatable, Sendable {
        public var point: NPoint
        public var motion: Motion
        /// Tremblement courant (rayon RMS, degrés) sur les 0,3 dernières secondes.
        public var jitterDeg: Double
    }

    /// Un saut plus grand (degrés), confirmé par l'image suivante, est une saccade.
    public var saccadeDeg: Double
    /// Rayon RMS maximal (degrés) d'une fixation.
    public var fixationDeg: Double
    public var fixationMinDuration: Double
    public var fixationMaxSpan: Double
    public var fixationAverageSpan: Double
    public var maxGap: Double

    private var fx: OneEuroFilter
    private var fy: OneEuroFilter
    private var output: (x: Double, y: Double)?
    private var lastT: Double?
    private var run: [(t: Double, x: Double, y: Double)] = []
    private var recent: [(t: Double, x: Double, y: Double)] = []
    private var pending: (t: Double, x: Double, y: Double)?
    private var motion: Motion = .pursuit
    private var saccadeAt: Double?
    private var scale: Double = 1

    public init(minCutoff: Double = 0.8, beta: Double = 0.15, dCutoff: Double = 1.0, saccadeDeg: Double = 3.0,
                fixationDeg: Double = 1.0, fixationMinDuration: Double = 0.12, fixationMaxSpan: Double = 0.6,
                fixationAverageSpan: Double = 0.3, maxGap: Double = 0.25) {
        fx = OneEuroFilter(minCutoff: minCutoff, beta: beta, dCutoff: dCutoff)
        fy = OneEuroFilter(minCutoff: minCutoff, beta: beta, dCutoff: dCutoff)
        self.saccadeDeg = saccadeDeg
        self.fixationDeg = fixationDeg
        self.fixationMinDuration = fixationMinDuration
        self.fixationMaxSpan = fixationMaxSpan
        self.fixationAverageSpan = fixationAverageSpan
        self.maxGap = maxGap
    }

    public var currentMotion: Motion { motion }

    public mutating func update(_ p: NPoint, unitsPerDegree: Double, at t: Double) -> Output {
        let s = max(unitsPerDegree, 1e-9)
        guard p.x.isFinite, p.y.isFinite else {
            return Output(point: current(s) ?? p, motion: motion, jitterDeg: jitter())
        }
        if let lt = lastT, t - lt > maxGap || t < lt { reset() }
        defer { lastT = t }
        scale = s
        let x = p.x / s, y = p.y / s

        guard let o = output else {
            seed(x, y, at: t)
            motion = .pursuit
            return Output(point: p, motion: motion, jitterDeg: 0)
        }

        // Saccade : grand saut confirmé par 2 images voisines → on saute tout de suite (aucun retard de filtre).
        let d = hypot(x - o.x, y - o.y)
        if d > saccadeDeg {
            if let pd = pending, hypot(x - pd.x, y - pd.y) < saccadeDeg * 0.8 {
                let mx = (x + pd.x) / 2, my = (y + pd.y) / 2
                seed(mx, my, at: t)
                run = [pd, (t, x, y)]
                recent = run
                motion = .saccade
                saccadeAt = t
                pending = nil
                return Output(point: NPoint(x: mx * s, y: my * s), motion: motion, jitterDeg: jitter())
            }
            // Image isolée (clignement, mesure aberrante) : ignorée tant qu'elle n'est pas confirmée.
            pending = (t, x, y)
            return Output(point: NPoint(x: o.x * s, y: o.y * s), motion: motion, jitterDeg: jitter())
        }
        pending = nil

        run.append((t, x, y))
        recent.append((t, x, y))
        while let f = recent.first, t - f.t > 0.3 { recent.removeFirst() }
        while let f = run.first, t - f.t > fixationMaxSpan { run.removeFirst() }
        // La course de fixation ne garde que des points groupés et sans dérive.
        while run.count > 2 && (Self.radius(run) > fixationDeg || Self.drift(run) > fixationDeg * 0.8) {
            run.removeFirst()
        }
        let ex = fx.filter(x, timestamp: t), ey = fy.filter(y, timestamp: t)

        if let first = run.first, t - first.t >= fixationMinDuration, run.count >= 3 {
            let tail = run.filter { t - $0.t <= fixationAverageSpan }
            let n = Double(max(tail.count, 1))
            output = (tail.reduce(0) { $0 + $1.x } / n, tail.reduce(0) { $0 + $1.y } / n)
            motion = .fixation
        } else {
            output = (ex, ey)
            if let sa = saccadeAt, t - sa < 0.1 { motion = .saccade } else { motion = .pursuit }
        }
        let out = output ?? (x: ex, y: ey)
        return Output(point: NPoint(x: out.x * s, y: out.y * s), motion: motion, jitterDeg: jitter())
    }

    public mutating func reset() {
        fx.reset()
        fy.reset()
        output = nil
        run.removeAll()
        recent.removeAll()
        pending = nil
        saccadeAt = nil
        motion = .pursuit
        lastT = nil
    }

    private mutating func seed(_ x: Double, _ y: Double, at t: Double) {
        fx.reset()
        fy.reset()
        _ = fx.filter(x, timestamp: t)
        _ = fy.filter(y, timestamp: t)
        output = (x, y)
        run = [(t, x, y)]
        recent = [(t, x, y)]
    }

    private func current(_ s: Double) -> NPoint? {
        output.map { NPoint(x: $0.x * s, y: $0.y * s) }
    }

    private func jitter() -> Double {
        Self.radius(recent)
    }

    static func radius(_ pts: [(t: Double, x: Double, y: Double)]) -> Double {
        guard pts.count > 1 else { return 0 }
        let n = Double(pts.count)
        let mx = pts.reduce(0) { $0 + $1.x } / n, my = pts.reduce(0) { $0 + $1.y } / n
        let s = pts.reduce(0.0) { $0 + ($1.x - mx) * ($1.x - mx) + ($1.y - my) * ($1.y - my) }
        return (s / n).squareRoot()
    }

    /// Écart entre la moyenne de la moitié récente et celle de la moitié ancienne.
    static func drift(_ pts: [(t: Double, x: Double, y: Double)]) -> Double {
        guard pts.count >= 6 else { return 0 }
        let h = pts.count / 2
        let a = pts[..<h], b = pts[h...]
        let ax = a.reduce(0) { $0 + $1.x } / Double(a.count), ay = a.reduce(0) { $0 + $1.y } / Double(a.count)
        let bx = b.reduce(0) { $0 + $1.x } / Double(b.count), by = b.reduce(0) { $0 + $1.y } / Double(b.count)
        return hypot(bx - ax, by - ay)
    }
}

// MARK: - Magnétisme : objet le plus probable sous le regard

/// Choisit l'objet suivi le plus PROBABLE compte tenu de l'incertitude du regard (gaussienne d'écart-type σ),
/// plutôt que l'objet sous un point. Vraisemblance d'un objet = probabilité que le regard tombe là si l'on
/// regarde un point quelconque de sa boîte : Px·Py / aire (bornée pour les petits objets par la densité
/// gaussienne). Un « fond » uniforme représente « aucun objet ». Hystérésis : bonus à l'objet courant,
/// délai de changement, délai de perte.
public struct GazeMagnet: Sendable {
    public var stickiness: Double
    /// Densité du fond (repère normalisé, aire 1).
    public var backgroundDensity: Double
    public var backgroundPrior: Double
    public var enterProbability: Double
    public var stayProbability: Double
    public var switchDelay: Double
    public var loseDelay: Double

    public private(set) var currentID: Int?
    /// Probabilité a posteriori de l'objet courant (0 si aucun).
    public private(set) var currentProbability: Double = 0
    private var pendingID: Int?
    private var pendingSince: Double?
    private var weakSince: Double?

    public init(stickiness: Double = 2.0, backgroundDensity: Double = 1.0, backgroundPrior: Double = 1.0,
                enterProbability: Double = 0.5, stayProbability: Double = 0.2, switchDelay: Double = 0.15,
                loseDelay: Double = 0.35) {
        self.stickiness = stickiness
        self.backgroundDensity = backgroundDensity
        self.backgroundPrior = backgroundPrior
        self.enterProbability = enterProbability
        self.stayProbability = stayProbability
        self.switchDelay = switchDelay
        self.loseDelay = loseDelay
    }

    /// Vraisemblance du point regardé si l'on regarde la boîte (densité, repère normalisé).
    public static func likelihood(point g: NPoint, sigma: NSize, box: NRect) -> Double {
        func axis(_ v: Double, _ lo: Double, _ hi: Double, _ s: Double) -> Double {
            let sd = max(s, 1e-6)
            let w = hi - lo
            if w < 1e-6 {
                let z = (v - (lo + hi) / 2) / sd
                return exp(-0.5 * z * z) / (sd * (2 * Double.pi).squareRoot())
            }
            let p = GazeStatistics.normalCDF((hi - v) / sd) - GazeStatistics.normalCDF((lo - v) / sd)
            return max(p, 0) / w
        }
        return axis(g.x, box.minX, box.maxX, sigma.width) * axis(g.y, box.minY, box.maxY, sigma.height)
    }

    /// Probabilités a posteriori de chaque objet et du fond.
    public static func posteriors(point: NPoint, sigma: NSize, candidates: [GazeCandidate], boostID: Int?,
                                  stickiness: Double, backgroundDensity: Double,
                                  backgroundPrior: Double) -> (objects: [Int: Double], background: Double) {
        var scores: [Int: Double] = [:]
        var total = max(backgroundDensity * backgroundPrior, 1e-12)
        for c in candidates {
            var l = likelihood(point: point, sigma: sigma, box: c.box)
            if c.id == boostID { l *= max(stickiness, 1) }
            if l.isFinite {
                scores[c.id] = l
                total += l
            }
        }
        var out: [Int: Double] = [:]
        for (id, s) in scores { out[id] = s / total }
        return (out, max(backgroundDensity * backgroundPrior, 1e-12) / total)
    }

    /// Met à jour avec le point regardé (nil = pas de regard : la cible est gardée telle quelle).
    @discardableResult
    public mutating func update(point: NPoint?, sigma: NSize, candidates: [GazeCandidate], at t: Double) -> Int? {
        if let id = currentID, !candidates.contains(where: { $0.id == id }) {
            currentID = nil
            currentProbability = 0
            weakSince = nil
        }
        guard let p = point, p.x.isFinite, p.y.isFinite else { return currentID }

        let post = Self.posteriors(point: p, sigma: sigma, candidates: candidates, boostID: currentID,
                                   stickiness: stickiness, backgroundDensity: backgroundDensity,
                                   backgroundPrior: backgroundPrior)
        let best = post.objects.max { a, b in a.value < b.value || (a.value == b.value && a.key > b.key) }

        if let id = currentID {
            let pc = post.objects[id] ?? 0
            currentProbability = pc
            if pc >= stayProbability {
                weakSince = nil
            } else {
                if weakSince == nil { weakSince = t }
                if let w = weakSince, t - w >= loseDelay {
                    currentID = nil
                    currentProbability = 0
                    weakSince = nil
                }
            }
        }

        if let b = best, b.key != currentID, b.value >= enterProbability,
           b.value > (currentID.flatMap { post.objects[$0] } ?? 0) {
            if pendingID != b.key {
                pendingID = b.key
                pendingSince = t
            }
            if let s = pendingSince, t - s >= switchDelay {
                currentID = b.key
                currentProbability = b.value
                pendingID = nil
                pendingSince = nil
                weakSince = nil
            }
        } else {
            pendingID = nil
            pendingSince = nil
        }
        return currentID
    }

    public mutating func reset() {
        currentID = nil
        currentProbability = 0
        pendingID = nil
        pendingSince = nil
        weakSince = nil
    }
}

// MARK: - Placement (distance, centrage, tête, lumière)

public enum GazePlacementIssue: String, Sendable, CaseIterable {
    case noFace, tooClose, tooFar, offCenter, headTurned, headTilted, lowLight

    public var frenchHint: String {
        switch self {
        case .noFace: return "Visage non vu : placez-vous face à l'appareil"
        case .tooClose: return "Trop près : reculez un peu"
        case .tooFar: return "Trop loin : rapprochez-vous"
        case .offCenter: return "Centrez votre visage devant l'écran"
        case .headTurned: return "Tournez le visage vers l'écran"
        case .headTilted: return "Redressez la tête"
        case .lowLight: return "Peu de lumière : éclairez la pièce"
        }
    }

    public var shortLabel: String {
        switch self {
        case .noFace: return "visage non vu"
        case .tooClose: return "trop près"
        case .tooFar: return "trop loin"
        case .offCenter: return "décentré"
        case .headTurned: return "tête tournée"
        case .headTilted: return "tête penchée"
        case .lowLight: return "peu de lumière"
        }
    }
}

/// Plages de placement. Justification (hypothèses à mesurer) :
///  • trop près (< 25 cm iPad) : le visage sort du champ de la caméra avant, l'écran couvre ±25° et plus,
///    zone où l'estimation des yeux est la moins linéaire ;
///  • trop loin (> 55 cm) : moins de pixels sur les yeux → plus de bruit, et l'erreur en cm grandit avec la distance ;
///  • idéal 30–45 cm (iPad), 25–40 cm (iPhone) : distance de lecture habituelle, Face ID fonctionne de 25 à 50 cm.
public struct GazePlacementRanges: Equatable, Sendable {
    public var idealMin: Double
    public var idealMax: Double
    public var acceptMin: Double
    public var acceptMax: Double
    /// Décalage maximal du milieu des yeux par rapport au centre de l'écran, en fraction de sa taille.
    public var maxOffCenter: Double
    /// Angle maximal (degrés) entre l'axe du visage et la direction yeux → centre de l'écran.
    public var maxHeadAngleDeg: Double
    public var maxRollDeg: Double
    /// Lumière ambiante minimale (estimation ARKit, lumens ; ~1000 = intérieur bien éclairé).
    public var minLight: Double

    public init(idealMin: Double, idealMax: Double, acceptMin: Double, acceptMax: Double, maxOffCenter: Double = 0.35,
                maxHeadAngleDeg: Double = 15, maxRollDeg: Double = 12, minLight: Double = 120) {
        self.idealMin = idealMin
        self.idealMax = idealMax
        self.acceptMin = acceptMin
        self.acceptMax = acceptMax
        self.maxOffCenter = maxOffCenter
        self.maxHeadAngleDeg = maxHeadAngleDeg
        self.maxRollDeg = maxRollDeg
        self.minLight = minLight
    }

    public static let pad = GazePlacementRanges(idealMin: 0.30, idealMax: 0.45, acceptMin: 0.25, acceptMax: 0.55)
    public static let phone = GazePlacementRanges(idealMin: 0.25, idealMax: 0.40, acceptMin: 0.20, acceptMax: 0.50)
}

public struct GazePlacement: Equatable, Sendable {
    /// Distance yeux ↔ écran (m).
    public var distance: Double?
    /// Milieu des yeux par rapport au centre de l'écran (fraction de largeur / hauteur ; 0 = centré).
    public var offset: NPoint?
    /// Angle (degrés) entre l'axe du visage et la direction vers le centre de l'écran.
    public var headAngleDeg: Double?
    public var headRollDeg: Double?
    public var light: Double?
    public var distanceIsIdeal: Bool
    /// Problèmes, du plus important au moins important.
    public var issues: [GazePlacementIssue]

    public var isAcceptable: Bool { issues.isEmpty }
    public var primaryHint: String? { issues.first?.frenchHint }

    public static let noFace = GazePlacement(distance: nil, offset: nil, headAngleDeg: nil, headRollDeg: nil,
                                             light: nil, distanceIsIdeal: false, issues: [.noFace])

    public static func evaluate(observation o: GazeObservation?, screenCenter: GazeVec3, screenSize: NSize,
                                light: Double?, ranges: GazePlacementRanges) -> GazePlacement {
        guard let o = o else {
            var p = GazePlacement.noFace
            p.light = light
            if let l = light, l < ranges.minLight { p.issues.append(.lowLight) }
            return p
        }
        let d = o.distance
        var issues: [GazePlacementIssue] = []
        if d < ranges.acceptMin { issues.append(.tooClose) }
        if d > ranges.acceptMax { issues.append(.tooFar) }
        let off = NPoint(x: (o.eye.x - screenCenter.x) / max(screenSize.width, 1e-3),
                         y: (o.eye.y - screenCenter.y) / max(screenSize.height, 1e-3))
        if abs(off.x) > ranges.maxOffCenter || abs(off.y) > ranges.maxOffCenter { issues.append(.offCenter) }
        var headAngle: Double?
        if let toCenter = (screenCenter - o.eye).normalized() {
            headAngle = GazeAngles.degreesBetween(o.head.c2, toCenter)
            if let a = headAngle, a > ranges.maxHeadAngleDeg { issues.append(.headTurned) }
        }
        let roll = o.headRollDegrees
        if abs(roll) > ranges.maxRollDeg { issues.append(.headTilted) }
        if let l = light, l.isFinite, l < ranges.minLight { issues.append(.lowLight) }
        return GazePlacement(distance: d, offset: off, headAngleDeg: headAngle, headRollDeg: roll, light: light,
                             distanceIsIdeal: d >= ranges.idealMin && d <= ranges.idealMax, issues: issues)
    }
}

/// Badge discret pendant l'usage : un problème n'apparaît qu'après `raiseDelay` et disparaît après `clearDelay`
/// sans lui (pas de clignotement).
public struct GazePlacementMonitor: Sendable {
    public var raiseDelay: Double
    public var clearDelay: Double
    public private(set) var shown: GazePlacementIssue?
    private var candidate: GazePlacementIssue?
    private var candidateSince: Double?
    private var okSince: Double?

    public init(raiseDelay: Double = 1.0, clearDelay: Double = 0.6) {
        self.raiseDelay = raiseDelay
        self.clearDelay = clearDelay
    }

    @discardableResult
    public mutating func update(_ p: GazePlacement, at t: Double) -> GazePlacementIssue? {
        guard let issue = p.issues.first else {
            candidate = nil
            candidateSince = nil
            if shown != nil {
                if okSince == nil { okSince = t }
                if let s = okSince, t - s >= clearDelay {
                    shown = nil
                    okSince = nil
                }
            }
            return shown
        }
        okSince = nil
        if issue == shown { return shown }
        if candidate != issue {
            candidate = issue
            candidateSince = t
        }
        if let s = candidateSince, t - s >= raiseDelay {
            shown = issue
            candidate = nil
            candidateSince = nil
        }
        return shown
    }

    public mutating func reset() {
        shown = nil
        candidate = nil
        candidateSince = nil
        okSince = nil
    }
}

// MARK: - Fenêtre d'observations récentes et affinage implicite

/// Dernières observations (≤ `span` s), pour retrouver où l'on regardait juste AVANT un toucher.
public struct GazeObservationWindow: Sendable {
    public var span: Double
    public private(set) var items: [GazeObservation] = []

    public init(span: Double = 1.0) {
        self.span = span
    }

    public mutating func append(_ o: GazeObservation) {
        if let last = items.last, o.timestamp < last.timestamp { items.removeAll() }
        items.append(o)
        while let f = items.first, o.timestamp - f.timestamp > span { items.removeFirst() }
    }

    public mutating func removeAll() { items.removeAll() }

    /// Observations entre `t − from` et `t − to`, si le regard était stable (80 % à moins de `maxSpreadDeg`
    /// de la médiane) ; on ne garde que celles-là. nil sinon.
    public func stableObservations(before t: Double, from: Double = 0.45, to: Double = 0.06, minCount: Int = 6,
                                   maxSpreadDeg: Double = 2.5, maxBlink: Double = 0.45) -> [GazeObservation]? {
        let slice = items.filter { $0.timestamp >= t - from && $0.timestamp <= t - to && $0.blink <= maxBlink }
        guard slice.count >= minCount else { return nil }
        let angles = slice.map { GazeAngles.of($0.rawDirectionDevice) }
        let my = GazeStatistics.median(angles.map { $0.yaw }), mp = GazeStatistics.median(angles.map { $0.pitch })
        var kept: [GazeObservation] = []
        for (i, a) in angles.enumerated()
        where GazeAngles.degreesBetween(yaw1: a.yaw, pitch1: a.pitch, yaw2: my, pitch2: mp) <= maxSpreadDeg {
            kept.append(slice[i])
        }
        guard kept.count >= minCount, Double(kept.count) >= 0.8 * Double(slice.count) else { return nil }
        return kept
    }
}

/// Affinage continu : chaque sélection CONFIRMÉE (toucher, pincement sur un petit objet) ajoute un échantillon
/// local, borné (FIFO), en mémoire vive. Le modèle n'est remplacé que s'il ne dégrade pas la calibration.
public struct GazeImplicitRefiner: Sendable {
    public var capacity: Int
    /// Au-delà, l'utilisateur ne regardait probablement pas ce qu'il a touché : échantillon refusé.
    public var maxErrorDeg: Double
    public var minSamplesWithoutBase: Int
    public private(set) var samples: [GazeAngleSample] = []
    /// Total accepté depuis le début (compteur).
    public private(set) var acceptedCount = 0

    public init(capacity: Int = 30, maxErrorDeg: Double = 8, minSamplesWithoutBase: Int = 3) {
        self.capacity = max(capacity, 1)
        self.maxErrorDeg = maxErrorDeg
        self.minSamplesWithoutBase = max(minSamplesWithoutBase, 1)
    }

    /// Ajoute un échantillon plausible. Vrai si accepté.
    @discardableResult
    public mutating func add(_ s: GazeAngleSample, current: GazeAngularModel) -> Bool {
        guard s.isFinite, s.weight > 0, current.errorDegrees(s) <= maxErrorDeg else { return false }
        var sample = s
        sample.kind = .implicit
        samples.append(sample)
        if samples.count > capacity { samples.removeFirst(samples.count - capacity) }
        acceptedCount += 1
        return true
    }

    public mutating func removeAll() {
        samples.removeAll()
    }

    /// Nouveau modèle (ou nil : pas assez de données, ou refus car il dégraderait la calibration).
    /// - base : points de calibration encore en mémoire (vide après un redémarrage de l'app).
    public func refit(base: [GazeAngleSample], current: GazeAngularModel) -> GazeFitReport? {
        guard !samples.isEmpty else { return nil }
        if base.isEmpty {
            guard samples.count >= minSamplesWithoutBase,
                  let r = GazeModelFitter.fit(samples, prior: current, priorStrength: 2.0) else { return nil }
            // Sans les points d'origine, on limite le changement : ≤ 3° sur une grille de directions usuelles.
            guard Self.maxChangeDeg(from: current, to: r.model) <= 3 else { return nil }
            let before = GazeStatistics.mean(samples.map { current.errorDegrees($0) })
            let after = GazeStatistics.mean(samples.map { r.model.errorDegrees($0) })
            return after < before ? r : nil
        }
        guard let r = GazeModelFitter.fit(base + samples) else { return nil }
        let before = GazeStatistics.mean(base.map { current.errorDegrees($0) })
        let after = GazeStatistics.mean(base.map { r.model.errorDegrees($0) })
        return after <= before * 1.15 + 0.2 ? r : nil
    }

    /// Plus grand écart (degrés) entre deux modèles sur une grille ±20° (tête de face).
    public static func maxChangeDeg(from a: GazeAngularModel, to b: GazeAngularModel) -> Double {
        var worst = 0.0
        let steps = [-20.0, -10, 0, 10, 20].map { $0 * GazeAngles.degree }
        for y in steps {
            for p in steps {
                let ca = a.correct(rawYaw: y, rawPitch: p, headYaw: 0, headPitch: 0)
                let cb = b.correct(rawYaw: y, rawPitch: p, headYaw: 0, headPitch: 0)
                worst = max(worst, GazeAngles.degreesBetween(yaw1: ca.yaw, pitch1: ca.pitch,
                                                             yaw2: cb.yaw, pitch2: cb.pitch))
            }
        }
        return worst
    }
}
