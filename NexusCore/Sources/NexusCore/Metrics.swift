import Foundation

/// Statistiques glissantes sur les `capacity` dernières valeurs (latences, durées Vision…).
public struct RollingStats: Sendable {
    public let capacity: Int
    private var buffer: [Double] = []
    private var next = 0

    public init(capacity: Int = 120) {
        self.capacity = Swift.max(1, capacity)
        buffer.reserveCapacity(self.capacity)
    }

    /// Ajoute une valeur ; les valeurs non finies sont ignorées.
    public mutating func add(_ value: Double) {
        guard value.isFinite else { return }
        if buffer.count < capacity {
            buffer.append(value)
        } else {
            buffer[next] = value
        }
        next = (next + 1) % capacity
    }

    public var count: Int { buffer.count }

    public var mean: Double? {
        guard !buffer.isEmpty else { return nil }
        return buffer.reduce(0, +) / Double(buffer.count)
    }

    public var minimum: Double? { buffer.min() }
    public var maximum: Double? { buffer.max() }

    /// `p` dans [0,100] (borné), interpolation linéaire entre les rangs.
    public func percentile(_ p: Double) -> Double? {
        guard !buffer.isEmpty, p.isFinite else { return nil }
        let sorted = buffer.sorted()
        if sorted.count == 1 { return sorted[0] }
        let clamped = Swift.min(100, Swift.max(0, p))
        let rank = clamped / 100 * Double(sorted.count - 1)
        let lo = Int(rank.rounded(.down))
        let hi = Swift.min(lo + 1, sorted.count - 1)
        let frac = rank - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * frac
    }

    public var p50: Double? { percentile(50) }
    public var p95: Double? { percentile(95) }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
        next = 0
    }
}

/// Fréquence d'évènements (images/s, analyses/s) sur une fenêtre glissante.
public struct RateMeter: Sendable {
    public let window: Double
    private var ticks: [Double] = []

    public init(window: Double = 1.0) {
        self.window = window > 0 ? window : 1.0
    }

    public mutating func tick(at t: Double) {
        ticks.append(t)
        // Purge de ce qui est sorti de la fenêtre (marge ×2 pour un `rate(at:)` légèrement en retard).
        let limit = t - window * 2
        if let firstKept = ticks.firstIndex(where: { $0 > limit }), firstKept > 0 {
            ticks.removeFirst(firstKept)
        }
        // Garde-fou mémoire.
        if ticks.count > 10_000 { ticks.removeFirst(ticks.count - 10_000) }
    }

    /// Évènements par seconde sur l'intervalle ]t − window, t].
    public func rate(at t: Double) -> Double {
        let lower = t - window
        var n = 0
        for x in ticks where x > lower && x <= t { n += 1 }
        return Double(n) / window
    }

    public mutating func reset() {
        ticks.removeAll()
    }
}
