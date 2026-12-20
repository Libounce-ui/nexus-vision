import Foundation

/// Filtre « 1 € » (Casiez, Roussel, Vogel, CHI 2012) : lisse fortement quand le signal est lent,
/// réduit le retard quand il bouge vite. `timestamp` en secondes, croissant.
public struct OneEuroFilter: Sendable {
    public var minCutoff: Double
    public var beta: Double
    public var dCutoff: Double

    private var lastValue: Double?
    private var lastDerivative: Double = 0
    private var lastTimestamp: Double?

    public init(minCutoff: Double = 1.2, beta: Double = 0.02, dCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.dCutoff = dCutoff
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2.0 * Double.pi * max(cutoff, 1e-6))
        return 1.0 / (1.0 + tau / dt)
    }

    public mutating func filter(_ value: Double, timestamp: Double) -> Double {
        guard value.isFinite else { return lastValue ?? value }
        guard let prev = lastValue, let prevT = lastTimestamp else {
            lastValue = value
            lastTimestamp = timestamp
            lastDerivative = 0
            return value
        }
        let dt = timestamp - prevT
        // Horodatage identique ou qui recule : on garde l'état sans l'abîmer.
        guard dt > 1e-9 else { return prev }

        let rawDerivative = (value - prev) / dt
        let aD = Self.alpha(cutoff: dCutoff, dt: dt)
        let derivative = lastDerivative + aD * (rawDerivative - lastDerivative)
        let cutoff = minCutoff + beta * abs(derivative)
        let a = Self.alpha(cutoff: cutoff, dt: dt)
        let filtered = prev + a * (value - prev)

        lastValue = filtered
        lastDerivative = derivative
        lastTimestamp = timestamp
        return filtered
    }

    public mutating func reset() {
        lastValue = nil
        lastDerivative = 0
        lastTimestamp = nil
    }
}

/// Deux filtres « 1 € » indépendants pour x et y.
public struct PointFilter: Sendable {
    private var fx: OneEuroFilter
    private var fy: OneEuroFilter

    public init(minCutoff: Double = 1.2, beta: Double = 0.02, dCutoff: Double = 1.0) {
        fx = OneEuroFilter(minCutoff: minCutoff, beta: beta, dCutoff: dCutoff)
        fy = OneEuroFilter(minCutoff: minCutoff, beta: beta, dCutoff: dCutoff)
    }

    public mutating func filter(_ p: NPoint, timestamp: Double) -> NPoint {
        NPoint(x: fx.filter(p.x, timestamp: timestamp), y: fy.filter(p.y, timestamp: timestamp))
    }

    public mutating func reset() {
        fx.reset()
        fy.reset()
    }
}
