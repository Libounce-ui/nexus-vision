import Foundation

// Suivi du regard v0.5 — modèle de correction ANGULAIRE (Foundation seulement).
//
// Pourquoi angulaire : ARKit estime la rotation des yeux DANS la tête avec un gain et un biais propres à chaque
// personne, alors que la pose de la tête (ancre du visage) est bien mesurée. La v0.4 corrigeait le point d'impact
// sur l'écran par une seule affine : la même correction s'appliquait aux mouvements de tête et aux mouvements des
// yeux, et elle dépendait de la distance. Ici on corrige seulement l'angle œil-dans-tête :
//   vrai = brut + f(brut, pose de la tête)      (lacet et tangage séparés, f polynomiale d'ordre 2 + tête)
// puis on refait la géométrie exacte (position des yeux, rotation de la tête, plan de l'écran).
// L'apprentissage est linéaire : pour chaque cible connue, la direction VRAIE dans le repère tête se calcule
// directement (cible − yeux, ramenée dans la tête). Ajustement ridge avec validation croisée (un point laissé de
// côté) et repondération robuste de Huber.

// MARK: - Échantillon

/// Un couple (regard brut, regard vrai) exprimé en angles du repère tête. Mémoire vive seulement.
public struct GazeAngleSample: Equatable, Sendable {
    public enum Kind: String, Sendable, Codable {
        case calibration    // cible de calibration
        case validation     // cible de vérification (non utilisée pour l'ajustement mesuré)
        case implicit       // sélection confirmée pendant l'usage (toucher, pincement)
    }

    public var rawYaw: Double
    public var rawPitch: Double
    public var headYaw: Double
    public var headPitch: Double
    public var trueYaw: Double
    public var truePitch: Double
    /// Distance yeux ↔ écran (m).
    public var distance: Double
    public var weight: Double
    public var kind: Kind

    public init(rawYaw: Double, rawPitch: Double, headYaw: Double, headPitch: Double, trueYaw: Double,
                truePitch: Double, distance: Double, weight: Double = 1, kind: Kind = .calibration) {
        self.rawYaw = rawYaw
        self.rawPitch = rawPitch
        self.headYaw = headYaw
        self.headPitch = headPitch
        self.trueYaw = trueYaw
        self.truePitch = truePitch
        self.distance = distance
        self.weight = weight
        self.kind = kind
    }

    public var isFinite: Bool {
        [rawYaw, rawPitch, headYaw, headPitch, trueYaw, truePitch, distance, weight].allSatisfy { $0.isFinite }
    }

    /// Échantillon d'une image : observation + cible (point de D, m).
    public static func make(observation o: GazeObservation, target: GazeVec3, weight: Double = 1,
                            kind: Kind = .calibration) -> GazeAngleSample? {
        guard let d = o.headDirection(toward: target), d.z > 0.2 else { return nil }
        let raw = o.rawAngles, head = o.headAngles, truth = GazeAngles.of(d)
        let s = GazeAngleSample(rawYaw: raw.yaw, rawPitch: raw.pitch, headYaw: head.yaw, headPitch: head.pitch,
                                trueYaw: truth.yaw, truePitch: truth.pitch, distance: o.distance,
                                weight: weight, kind: kind)
        return s.isFinite ? s : nil
    }

    /// Médiane composante par composante (robuste aux saccades résiduelles et aux clignements).
    public static func median(_ samples: [GazeAngleSample]) -> GazeAngleSample? {
        guard let first = samples.first else { return nil }
        func med(_ key: (GazeAngleSample) -> Double) -> Double { GazeStatistics.median(samples.map(key)) }
        return GazeAngleSample(rawYaw: med { $0.rawYaw }, rawPitch: med { $0.rawPitch },
                               headYaw: med { $0.headYaw }, headPitch: med { $0.headPitch },
                               trueYaw: med { $0.trueYaw }, truePitch: med { $0.truePitch },
                               distance: med { $0.distance }, weight: first.weight, kind: first.kind)
    }
}

// MARK: - Modèle

/// Correction du regard dans le repère tête. Ne contient que des coefficients (aucune mesure du visage).
public struct GazeAngularModel: Codable, Equatable, Sendable {
    /// Échelle des angles dans les caractéristiques (rad) : ±0,35 rad ≈ ±20° → caractéristiques ≈ ±1.
    public static let featureScale = 0.35
    /// Nombres de caractéristiques possibles : biais ; + linéaire ; + ordre 2 et tête.
    public static let featureCounts = [1, 3, 8]

    /// Coefficients du RÉSIDU (vrai − brut) en lacet, puis en tangage (radians).
    public var yaw: [Double]
    public var pitch: [Double]

    public init(yaw: [Double], pitch: [Double]) {
        let n = min(yaw.count, pitch.count)
        self.yaw = Array(yaw.prefix(n))
        self.pitch = Array(pitch.prefix(n))
    }

    /// Aucune correction (regard ARKit tel quel).
    public static let identity = GazeAngularModel(yaw: [0], pitch: [0])

    public var featureCount: Int { yaw.count }

    public var isFinite: Bool {
        !yaw.isEmpty && Self.featureCounts.contains(yaw.count) && yaw.count == pitch.count
            && yaw.allSatisfy { $0.isFinite } && pitch.allSatisfy { $0.isFinite }
    }

    /// [1, y, p, y², p², y·p, lacet tête, tangage tête], angles divisés par `featureScale`.
    public static func features(rawYaw: Double, rawPitch: Double, headYaw: Double, headPitch: Double,
                                count: Int) -> [Double] {
        let s = 1 / featureScale
        let y = rawYaw * s, p = rawPitch * s
        let all = [1, y, p, y * y, p * p, y * p, headYaw * s, headPitch * s]
        return Array(all.prefix(max(1, min(count, all.count))))
    }

    /// Mêmes coefficients étendus à `count` caractéristiques (zéros ajoutés).
    public func padded(to count: Int) -> GazeAngularModel {
        guard count > featureCount else { return self }
        let pad = [Double](repeating: 0, count: count - featureCount)
        return GazeAngularModel(yaw: yaw + pad, pitch: pitch + pad)
    }

    /// Angles corrigés (rad).
    public func correct(rawYaw: Double, rawPitch: Double, headYaw: Double, headPitch: Double)
        -> (yaw: Double, pitch: Double) {
        let f = Self.features(rawYaw: rawYaw, rawPitch: rawPitch, headYaw: headYaw, headPitch: headPitch,
                              count: featureCount)
        var dy = 0.0, dp = 0.0
        for k in 0..<min(f.count, yaw.count) {
            dy += yaw[k] * f[k]
            dp += pitch[k] * f[k]
        }
        // Garde-fou : une correction de plus de 25° signale un modèle aberrant → on la borne.
        let limit = 25 * GazeAngles.degree
        dy = min(max(dy, -limit), limit)
        dp = min(max(dp, -limit), limit)
        return (rawYaw + dy, rawPitch + dp)
    }

    /// Direction corrigée, repère tête.
    public func correctedDirection(_ o: GazeObservation) -> GazeVec3 {
        let r = o.rawAngles, h = o.headAngles
        let c = correct(rawYaw: r.yaw, rawPitch: r.pitch, headYaw: h.yaw, headPitch: h.pitch)
        return GazeAngles.direction(yaw: c.yaw, pitch: c.pitch)
    }

    /// Point regardé sur l'écran (m, plan z = 0 de D).
    public func screenPoint(_ o: GazeObservation) -> NPoint? {
        o.screenPoint(headDirection: correctedDirection(o))
    }

    /// Erreur angulaire (degrés) de ce modèle sur un échantillon.
    public func errorDegrees(_ s: GazeAngleSample) -> Double {
        let c = correct(rawYaw: s.rawYaw, rawPitch: s.rawPitch, headYaw: s.headYaw, headPitch: s.headPitch)
        return GazeAngles.degreesBetween(yaw1: c.yaw, pitch1: c.pitch, yaw2: s.trueYaw, pitch2: s.truePitch)
    }
}

// MARK: - Ajustement

/// Résultat d'un ajustement.
public struct GazeFitReport: Equatable, Sendable {
    public var model: GazeAngularModel
    public var lambda: Double
    /// Erreur angulaire RMS sur les échantillons retenus (optimiste : ce sont les points d'apprentissage).
    public var trainErrorDeg: Double
    /// Erreur RMS en validation croisée « un point laissé de côté » (nil si < 5 échantillons).
    public var cvErrorDeg: Double?
    /// Erreur par échantillon (même ordre que l'entrée), modèle complet.
    public var residualsDeg: [Double]
    /// Échantillons écartés (aberrants) par la repondération robuste.
    public var rejected: [Bool]
    public var sampleCount: Int

    public var usedCount: Int { rejected.filter { !$0 }.count }
}

public enum GazeModelFitter {
    /// Grille de régularisation essayée en validation croisée.
    public static let defaultLambdas: [Double] = [0.001, 0.003, 0.01, 0.03, 0.1, 0.3, 1, 3]
    /// Poids relatif de la pénalité par caractéristique : biais presque libre, ordre 2 et tête plus contraints.
    static let penaltyShape: [Double] = [0.01, 1, 1, 3, 3, 3, 2, 2]

    /// Nombre de caractéristiques selon le nombre d'échantillons (on n'ajuste pas 8 paramètres sur 4 points).
    public static func featureCount(forSamples n: Int) -> Int {
        if n < 3 { return 1 }
        if n < 8 { return 3 }
        return 8
    }

    /// Ajuste un modèle.
    /// - prior : modèle de départ (ex. calibration mémorisée). La pénalité tire les coefficients vers lui ;
    ///   `priorStrength` > 0 l'ancre en plus (cas de l'affinage sans les points de calibration d'origine).
    /// - nil si aucun échantillon exploitable.
    public static func fit(_ samples: [GazeAngleSample], prior: GazeAngularModel? = nil, priorStrength: Double = 0,
                           lambdas: [Double] = defaultLambdas, robust: Bool = true) -> GazeFitReport? {
        let valid = samples.enumerated().filter { $0.element.isFinite && $0.element.weight > 0 }
        guard !valid.isEmpty else { return nil }
        let n = valid.count
        let k = max(featureCount(forSamples: n), prior?.featureCount ?? 1)
        let priorModel = (prior?.isFinite == true ? prior! : GazeAngularModel.identity).padded(to: k)

        let X = valid.map { e in
            GazeAngularModel.features(rawYaw: e.element.rawYaw, rawPitch: e.element.rawPitch,
                                      headYaw: e.element.headYaw, headPitch: e.element.headPitch, count: k)
        }
        let ry = valid.map { $0.element.trueYaw - $0.element.rawYaw }
        let rp = valid.map { $0.element.truePitch - $0.element.rawPitch }
        let baseWeights = valid.map { $0.element.weight }
        let pts = valid.map { $0.element }

        func penalties(_ lambda: Double) -> [Double] {
            (0..<k).map { lambda * penaltyShape[$0] + max(priorStrength, 0) }
        }
        func solveModel(_ w: [Double], _ lambda: Double, excluding skip: Int? = nil) -> GazeAngularModel? {
            var ww = w
            if let s = skip { ww[s] = 0 }
            let pen = penalties(lambda)
            guard let by = ridge(X, ry, ww, penalties: pen, prior: priorModel.yaw),
                  let bp = ridge(X, rp, ww, penalties: pen, prior: priorModel.pitch) else { return nil }
            let m = GazeAngularModel(yaw: by, pitch: bp)
            return m.isFinite ? m : nil
        }
        func looError(_ w: [Double], _ lambda: Double) -> Double? {
            guard n >= 5 else { return nil }
            var sum = 0.0, count = 0
            for i in 0..<n where w[i] > 0 {
                guard let m = solveModel(w, lambda, excluding: i) else { return nil }
                let e = m.errorDegrees(pts[i])
                sum += e * e
                count += 1
            }
            return count > 0 ? (sum / Double(count)).squareRoot() : nil
        }

        // 1) Choix de λ par validation croisée (si assez de points).
        var lambda = 0.1
        if n >= 5, lambdas.count > 1 {
            var best: (Double, Double)?
            for l in lambdas {
                if let e = looError(baseWeights, l), best == nil || e < best!.1 { best = (l, e) }
            }
            if let b = best { lambda = b.0 }
        } else if let only = lambdas.first, lambdas.count == 1 {
            lambda = only
        }

        // 2) Repondération robuste (Huber) : les points mal fixés pèsent moins, les aberrants sont écartés.
        var weights = baseWeights
        guard var model = solveModel(weights, lambda) else { return nil }
        var rejected = [Bool](repeating: false, count: n)
        if robust && n >= 6 {
            for _ in 0..<3 {
                let e = pts.map { model.errorDegrees($0) }
                let sigma = max(1.4826 * GazeStatistics.median(e), 0.3)
                let c = 1.5 * sigma
                for i in 0..<n {
                    if e[i] > max(4 * sigma, 2.0) {
                        weights[i] = 0
                        rejected[i] = true
                    } else {
                        weights[i] = baseWeights[i] * (e[i] <= c ? 1 : c / e[i])
                        rejected[i] = false
                    }
                }
                // Jamais plus d'un tiers d'écartés : sinon le problème est ailleurs (on garde tout).
                if rejected.filter({ $0 }).count * 3 > n {
                    weights = baseWeights
                    rejected = [Bool](repeating: false, count: n)
                }
                guard let m = solveModel(weights, lambda) else { break }
                model = m
            }
        }

        let residuals = pts.map { model.errorDegrees($0) }
        var sum = 0.0, wsum = 0.0
        for i in 0..<n where !rejected[i] {
            sum += baseWeights[i] * residuals[i] * residuals[i]
            wsum += baseWeights[i]
        }
        let train = wsum > 0 ? (sum / wsum).squareRoot() : 0
        let cv = looError(weights, lambda)

        // Résultats dans l'ordre d'entrée (les échantillons invalides comptent comme écartés).
        var allResiduals = [Double](repeating: .nan, count: samples.count)
        var allRejected = [Bool](repeating: true, count: samples.count)
        for (j, e) in valid.enumerated() {
            allResiduals[e.offset] = residuals[j]
            allRejected[e.offset] = rejected[j]
        }
        return GazeFitReport(model: model, lambda: lambda, trainErrorDeg: train, cvErrorDeg: cv,
                             residualsDeg: allResiduals, rejected: allRejected, sampleCount: n)
    }

    /// Ridge pondéré tiré vers `prior` : (XᵀWX + Λ) β = XᵀW y + Λ β₀.
    static func ridge(_ X: [[Double]], _ y: [Double], _ w: [Double], penalties: [Double],
                      prior: [Double]) -> [Double]? {
        guard let k = X.first?.count, k > 0, X.count == y.count, y.count == w.count else { return nil }
        var A = [[Double]](repeating: [Double](repeating: 0, count: k), count: k)
        var b = [Double](repeating: 0, count: k)
        for i in 0..<X.count where w[i] > 0 {
            let xi = X[i]
            for r in 0..<k {
                b[r] += w[i] * xi[r] * y[i]
                for c in 0..<k { A[r][c] += w[i] * xi[r] * xi[c] }
            }
        }
        for r in 0..<k {
            let pen = r < penalties.count ? penalties[r] : penalties.last ?? 0
            let p0 = r < prior.count ? prior[r] : 0
            A[r][r] += pen
            b[r] += pen * p0
        }
        return GazeLinearAlgebra.solve(A, b)
    }
}

// MARK: - Algèbre et statistiques

public enum GazeLinearAlgebra {
    /// Élimination de Gauss avec pivot partiel. nil si la matrice est (quasi) singulière.
    public static func solve(_ A: [[Double]], _ b: [Double]) -> [Double]? {
        let n = b.count
        guard n > 0, A.count == n, A.allSatisfy({ $0.count == n }) else { return nil }
        var m = A
        var v = b
        var scale = 0.0
        for row in m { for x in row { scale = max(scale, abs(x)) } }
        guard scale > 0, scale.isFinite else { return nil }
        for col in 0..<n {
            var pivot = col
            for r in (col + 1)..<max(n, col + 1) where abs(m[r][col]) > abs(m[pivot][col]) { pivot = r }
            guard abs(m[pivot][col]) > 1e-12 * scale else { return nil }
            if pivot != col {
                m.swapAt(pivot, col)
                v.swapAt(pivot, col)
            }
            for r in (col + 1)..<max(n, col + 1) {
                let f = m[r][col] / m[col][col]
                if f == 0 { continue }
                for c in col..<n { m[r][c] -= f * m[col][c] }
                v[r] -= f * v[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s = v[r]
            for c in (r + 1)..<max(n, r + 1) { s -= m[r][c] * x[c] }
            x[r] = s / m[r][r]
        }
        return x.allSatisfy { $0.isFinite } ? x : nil
    }
}

public enum GazeStatistics {
    public static func median(_ values: [Double]) -> Double {
        let v = values.filter { $0.isFinite }.sorted()
        guard !v.isEmpty else { return 0 }
        let m = v.count / 2
        return v.count % 2 == 0 ? (v[m - 1] + v[m]) / 2 : v[m]
    }

    /// Quantile par interpolation linéaire (q dans 0…1).
    public static func quantile(_ values: [Double], _ q: Double) -> Double {
        let v = values.filter { $0.isFinite }.sorted()
        guard !v.isEmpty else { return 0 }
        guard v.count > 1 else { return v[0] }
        let pos = min(max(q, 0), 1) * Double(v.count - 1)
        let lo = Int(pos.rounded(.down)), hi = min(lo + 1, v.count - 1)
        let f = pos - Double(lo)
        return v[lo] * (1 - f) + v[hi] * f
    }

    public static func mean(_ values: [Double]) -> Double {
        let v = values.filter { $0.isFinite }
        return v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count)
    }

    /// Fonction d'erreur (Abramowitz & Stegun 7.1.26, erreur < 1,5e-7), sans dépendre de la libm.
    public static func erf(_ x: Double) -> Double {
        let sign: Double = x < 0 ? -1 : 1
        let ax = abs(x)
        let t = 1 / (1 + 0.3275911 * ax)
        let poly = t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429))))
        return sign * (1 - poly * exp(-ax * ax))
    }

    /// Fonction de répartition de la loi normale centrée réduite.
    public static func normalCDF(_ x: Double) -> Double {
        0.5 * (1 + GazeStatistics.erf(x / 2.0.squareRoot()))
    }
}

// MARK: - Validation

/// Précision MESURÉE sur des cibles qui n'ont pas servi à l'ajustement.
public struct GazeValidationResult: Equatable, Sendable {
    public var errorsDeg: [Double]
    public var meanDeg: Double
    public var medianDeg: Double
    /// 95e centile (avec 4–5 points, c'est presque le maximum).
    public var p95Deg: Double
    public var meanDistance: Double

    public static func evaluate(model: GazeAngularModel, samples: [GazeAngleSample]) -> GazeValidationResult? {
        let valid = samples.filter { $0.isFinite }
        guard !valid.isEmpty else { return nil }
        let errors = valid.map { model.errorDegrees($0) }
        return GazeValidationResult(errorsDeg: errors, meanDeg: GazeStatistics.mean(errors),
                                    medianDeg: GazeStatistics.median(errors),
                                    p95Deg: GazeStatistics.quantile(errors, 0.95),
                                    meanDistance: GazeStatistics.mean(valid.map { $0.distance }))
    }

    /// Erreur moyenne convertie en cm sur l'écran à la distance mesurée.
    public var meanErrorCentimeters: Double { Self.centimeters(degrees: meanDeg, distance: meanDistance) }

    public static func centimeters(degrees: Double, distance: Double) -> Double {
        distance * tan(degrees * GazeAngles.degree) * 100
    }

    public var qualityLabel: String { GazeCalibrationRecord.quality(forDegrees: meanDeg) }
}

// MARK: - Stockage (coefficients seulement)

/// Calibration mémorisée pour une orientation. Ne contient AUCUNE mesure du visage : des coefficients, des
/// erreurs et une distance moyenne.
public struct GazeCalibrationRecord: Codable, Equatable, Sendable {
    public static let currentVersion = 2

    public var version: Int
    public var orientation: GazeScreenOrientation
    public var model: GazeAngularModel
    public var sampleCount: Int
    public var cvErrorDeg: Double?
    public var validationErrorDeg: Double?
    public var validationP95Deg: Double?
    /// Distance moyenne pendant la calibration (m).
    public var meanDistance: Double
    /// Échantillons d'usage (toucher, pincement) déjà intégrés (compteur seulement).
    public var implicitSampleCount: Int
    public var createdAt: Double
    public var updatedAt: Double

    public init(orientation: GazeScreenOrientation, model: GazeAngularModel, sampleCount: Int, cvErrorDeg: Double?,
                validationErrorDeg: Double?, validationP95Deg: Double?, meanDistance: Double,
                implicitSampleCount: Int = 0, createdAt: Double, updatedAt: Double? = nil,
                version: Int = GazeCalibrationRecord.currentVersion) {
        self.version = version
        self.orientation = orientation
        self.model = model
        self.sampleCount = sampleCount
        self.cvErrorDeg = cvErrorDeg
        self.validationErrorDeg = validationErrorDeg
        self.validationP95Deg = validationP95Deg
        self.meanDistance = meanDistance
        self.implicitSampleCount = implicitSampleCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// Erreur attendue (degrés) : mesurée en vérification si possible, sinon validation croisée, sinon 4°.
    public var accuracyDeg: Double { validationErrorDeg ?? cvErrorDeg ?? 4 }

    public var qualityLabel: String { Self.quality(forDegrees: accuracyDeg) }

    public static func quality(forDegrees d: Double) -> String {
        if d < 1.5 { return "Très bonne" }
        if d < 2.5 { return "Bonne" }
        if d < 4 { return "Moyenne" }
        return "Faible"
    }

    public var isValid: Bool {
        version == Self.currentVersion && model.isFinite && meanDistance.isFinite && meanDistance > 0
    }
}

/// Ensemble des calibrations (une par orientation), sérialisé en JSON. Supprimable en entier ou par orientation.
public struct GazeCalibrationStore: Equatable, Sendable {
    public private(set) var records: [String: GazeCalibrationRecord] = [:]

    public init() {}

    /// Décode ; ignore silencieusement les entrées d'une autre version ou non valides.
    public init(data: Data?) {
        guard let data = data,
              let decoded = try? JSONDecoder().decode([String: GazeCalibrationRecord].self, from: data) else { return }
        records = decoded.filter { $0.value.isValid && $0.key == Self.key($0.value.orientation) }
    }

    public static func key(_ o: GazeScreenOrientation) -> String { "screen.\(o.rawValue)" }

    public func encoded() -> Data? { try? JSONEncoder().encode(records) }

    public func record(for o: GazeScreenOrientation) -> GazeCalibrationRecord? { records[Self.key(o)] }

    public mutating func set(_ r: GazeCalibrationRecord) {
        guard r.isValid else { return }
        records[Self.key(r.orientation)] = r
    }

    public mutating func remove(_ o: GazeScreenOrientation) { records[Self.key(o)] = nil }

    public mutating func removeAll() { records = [:] }

    public var isEmpty: Bool { records.isEmpty }
}
