import Foundation

// MARK: - Types

/// Statistiques d'un étage (ms) sur la fenêtre glissante.
public struct StageStats: Codable, Equatable, Sendable {
    public var name: String
    public var last: Double
    public var p50: Double
    public var p95: Double
    public var count: Int

    public init(name: String, last: Double, p50: Double, p95: Double, count: Int) {
        self.name = name
        self.last = last
        self.p50 = p50
        self.p95 = p95
        self.count = count
    }
}

/// Niveau de charge appliqué par l'ordonnanceur.
public enum LoadLevel: String, Codable, Sendable, CaseIterable {
    case full, reduced, minimal

    /// Plan d'exécution associé.
    public var plan: StagePlan {
        switch self {
        case .full: return .full
        case .reduced: return .reduced
        case .minimal: return .minimal
        }
    }

    public var frenchLabel: String {
        switch self {
        case .full: return "Plein régime"
        case .reduced: return "Réduit"
        case .minimal: return "Minimal"
        }
    }

    /// 2 = plein, 1 = réduit, 0 = minimal.
    var rank: Int {
        switch self {
        case .full: return 2
        case .reduced: return 1
        case .minimal: return 0
        }
    }

    static func from(rank: Int) -> LoadLevel {
        switch rank {
        case 2...: return .full
        case 1: return .reduced
        default: return .minimal
        }
    }

    var lowered: LoadLevel { Self.from(rank: rank - 1) }
    var raised: LoadLevel { Self.from(rank: rank + 1) }
}

/// Ce que la perception a le droit de faire à chaque image.
public struct StagePlan: Equatable, Sendable {
    /// Détecteur exécuté 1 image sur N (1…3).
    public var detectorInterval: Int
    /// Recadrages SigLIP par image (0…3).
    public var embeddingsPerFrame: Int
    /// Contour SAM 2 autorisé.
    public var segmentationAllowed: Bool

    public init(detectorInterval: Int, embeddingsPerFrame: Int, segmentationAllowed: Bool) {
        self.detectorInterval = detectorInterval
        self.embeddingsPerFrame = embeddingsPerFrame
        self.segmentationAllowed = segmentationAllowed
    }

    public static let full = StagePlan(detectorInterval: 1, embeddingsPerFrame: 2, segmentationAllowed: true)
    public static let reduced = StagePlan(detectorInterval: 2, embeddingsPerFrame: 1, segmentationAllowed: true)
    public static let minimal = StagePlan(detectorInterval: 3, embeddingsPerFrame: 0, segmentationAllowed: false)
}

/// Photographie des performances pour le panneau Performance et le JSON de diagnostic.
public struct PerfSnapshot: Codable, Equatable, Sendable {
    public var stages: [StageStats]
    public var level: LoadLevel
    public var advice: [String]

    public init(stages: [StageStats], level: LoadLevel, advice: [String]) {
        self.stages = stages
        self.level = level
        self.advice = advice
    }

    public static let empty = PerfSnapshot(stages: [], level: .full, advice: [])

    public func stage(_ name: String) -> StageStats? {
        stages.first { $0.name == name }
    }
}

// MARK: - Mesure

/// Mesure les étages (ms) sur une fenêtre glissante de `window` valeurs par étage. Thread-safe (verrou).
///
/// Noms d'étages reconnus pour les conseils : « hands », « detector », « embedding », « segmentation », « total ».
public final class PerfMonitor {
    public let window: Int
    private var samples: [String: [Double]] = [:]
    private var order: [String] = []
    private let lock = NSLock()

    /// Seuils (ms, p95) au-delà desquels un conseil est émis.
    public var detectorSlowMs = 30.0
    public var embeddingSlowMs = 25.0
    public var segmentationSlowMs = 150.0
    public var handsSlowMs = 20.0
    public var frameBudgetMs = 66.0

    public init(window: Int = 120) {
        self.window = max(1, window)
    }

    /// Ignore les valeurs non finies ou négatives.
    public func record(_ stage: String, milliseconds: Double) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        var list = samples[stage] ?? []
        if list.isEmpty && samples[stage] == nil { order.append(stage) }
        list.append(milliseconds)
        if list.count > window { list.removeFirst(list.count - window) }
        samples[stage] = list
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        samples.removeAll()
        order.removeAll()
    }

    /// Statistiques d'un étage, `nil` s'il n'a jamais été mesuré.
    public func stats(_ stage: String) -> StageStats? {
        lock.lock()
        defer { lock.unlock() }
        return makeStats(stage)
    }

    /// Étages dans l'ordre de première mesure, avec conseils en français.
    public func snapshot(level: LoadLevel) -> PerfSnapshot {
        lock.lock()
        let stages = order.compactMap { makeStats($0) }
        lock.unlock()
        return PerfSnapshot(stages: stages, level: level, advice: advice(stages, level: level))
    }

    private func makeStats(_ stage: String) -> StageStats? {
        guard let list = samples[stage], let last = list.last else { return nil }
        let sorted = list.sorted()
        return StageStats(name: stage, last: last, p50: Self.percentile(sorted, 0.50),
                          p95: Self.percentile(sorted, 0.95), count: list.count)
    }

    /// Percentile par interpolation linéaire entre rangs (type 7) sur un tableau trié ; 0 si vide.
    public static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        guard sorted.count > 1 else { return sorted[0] }
        let p = max(0, min(1, q)) * Double(sorted.count - 1)
        let lo = Int(p.rounded(.down))
        let hi = min(sorted.count - 1, lo + 1)
        let f = p - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * f
    }

    private func advice(_ stages: [StageStats], level: LoadLevel) -> [String] {
        var out: [String] = []
        func p95(_ name: String) -> Double? { stages.first { $0.name == name }?.p95 }
        if let t = p95("total"), t > frameBudgetMs {
            out.append("Image lente (p95 \(Self.ms(t))) : au-delà du budget de \(Self.ms(frameBudgetMs)).")
        }
        if let d = p95("detector"), d > detectorSlowMs {
            out.append("Détecteur lent (p95 \(Self.ms(d))) : 1 image sur 2.")
        }
        if let e = p95("embedding"), e > embeddingSlowMs {
            out.append("SigLIP lent (p95 \(Self.ms(e))) : 1 recadrage/image.")
        }
        if let s = p95("segmentation"), s > segmentationSlowMs {
            out.append("SAM 2 lent (p95 \(Self.ms(s))) : contour moins fréquent.")
        }
        if let h = p95("hands"), h > handsSlowMs {
            out.append("Suivi des mains lent (p95 \(Self.ms(h))).")
        }
        switch level {
        case .full: break
        case .reduced: out.append("Charge réduite : détecteur 1 image sur 2, 1 recadrage SigLIP par image.")
        case .minimal: out.append("Charge minimale : détecteur 1 image sur 3, reconnaissance et contour suspendus.")
        }
        if out.isEmpty && !stages.isEmpty {
            out.append("Tout tient dans le budget.")
        }
        return out
    }

    static func ms(_ v: Double) -> String {
        "\(Int(v.rounded()))\u{00A0}ms"
    }
}

// MARK: - Ordonnanceur

/// Adapte la charge au temps d'image mesuré et à la chauffe, avec hystérésis :
/// - `downgradeAfter` images de suite au-dessus du budget → un niveau plus bas ;
/// - `upgradeAfter` images de suite sous `upgradeMargin × budget` → un niveau plus haut ;
/// - entre les deux, les compteurs repartent à zéro (aucun changement).
/// La chauffe s'applique immédiatement comme plafond : thermal ≥ 2 → au mieux réduit, 3 → minimal.
public struct PerfScheduler: Sendable {
    public let targetFrameMs: Double
    public var downgradeAfter: Int = 5
    public var upgradeAfter: Int = 30
    public var upgradeMargin: Double = 0.7

    /// Niveau dicté par le seul budget (avant plafond thermique).
    public private(set) var budgetLevel: LoadLevel = .full
    /// Dernier niveau renvoyé.
    public private(set) var level: LoadLevel = .full
    private var overStreak = 0
    private var underStreak = 0

    public init(targetFrameMs: Double = 66) {
        self.targetFrameMs = targetFrameMs.isFinite && targetFrameMs > 0 ? targetFrameMs : 66
    }

    /// thermal : 0 nominal … 3 critique (`ProcessInfo.ThermalState.rawValue`). `recentFrameMs` non fini ou ≤ 0 :
    /// pas de mise à jour du budget.
    public mutating func plan(thermal: Int, recentFrameMs: Double) -> (plan: StagePlan, level: LoadLevel) {
        if recentFrameMs.isFinite && recentFrameMs > 0 {
            if recentFrameMs > targetFrameMs {
                overStreak += 1
                underStreak = 0
                if overStreak >= max(1, downgradeAfter) {
                    budgetLevel = budgetLevel.lowered
                    overStreak = 0
                }
            } else if recentFrameMs < targetFrameMs * upgradeMargin {
                underStreak += 1
                overStreak = 0
                if underStreak >= max(1, upgradeAfter) {
                    budgetLevel = budgetLevel.raised
                    underStreak = 0
                }
            } else {
                overStreak = 0
                underStreak = 0
            }
        }
        let cap: LoadLevel = thermal >= 3 ? .minimal : (thermal >= 2 ? .reduced : .full)
        let effective = LoadLevel.from(rank: min(budgetLevel.rank, cap.rank))
        level = effective
        return (plan: effective.plan, level: effective)
    }

    public mutating func reset() {
        budgetLevel = .full
        level = .full
        overStreak = 0
        underStreak = 0
    }
}
