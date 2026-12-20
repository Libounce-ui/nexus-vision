import Foundation

// MARK: - Calcul vectoriel

/// Opérations sur les vecteurs d'embedding (Float32, boucles simples, sans Accelerate).
public enum EmbeddingMath {
    /// Vecteur de norme 1. Un vecteur nul, vide ou non fini est renvoyé tel quel.
    public static func normalized(_ v: [Float]) -> [Float] {
        var s: Float = 0
        for x in v { s += x * x }
        guard s > 0, s.isFinite else { return v }
        let inv = 1 / s.squareRoot()
        return v.map { $0 * inv }
    }

    /// Produit scalaire sur les `min(a.count, b.count)` premières valeurs (= cosinus si les deux sont normalisés).
    public static func dot(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        var s: Float = 0
        a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                for i in 0..<n { s += pa[i] * pb[i] }
            }
        }
        return s
    }

    /// Cosinus entre deux vecteurs quelconques (0 si l'un est nul ou si les tailles diffèrent).
    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var ab: Float = 0, aa: Float = 0, bb: Float = 0
        for i in 0..<a.count {
            ab += a[i] * b[i]
            aa += a[i] * a[i]
            bb += b[i] * b[i]
        }
        guard aa > 0, bb > 0 else { return 0 }
        return ab / (aa.squareRoot() * bb.squareRoot())
    }

    /// Toutes les valeurs finies, au moins une non nulle.
    public static func isUsable(_ v: [Float]) -> Bool {
        guard !v.isEmpty else { return false }
        var nonZero = false
        for x in v {
            guard x.isFinite else { return false }
            if x != 0 { nonZero = true }
        }
        return nonZero
    }

    /// Cosinus maximal entre `v` (normalisé) et une liste de vecteurs normalisés ; `-1` si la liste est vide.
    public static func maxDot(_ v: [Float], _ list: [[Float]]) -> Float {
        var best: Float = -1
        for e in list {
            let d = dot(v, e)
            if d > best { best = d }
        }
        return best
    }

    /// Ajoute à `samples` les candidats utilisables, normalisés, de même dimension que l'existant, dont le cosinus
    /// avec chaque échantillon gardé reste ≤ `maxCosine` (diversité des angles), sans dépasser `cap`.
    /// Renvoie le nombre d'échantillons ajoutés.
    @discardableResult
    public static func appendDiverse(_ candidates: [[Float]], to samples: inout [[Float]], cap: Int,
                                     maxCosine: Float = 0.97) -> Int {
        var added = 0
        for c in candidates {
            guard samples.count < cap else { break }
            guard isUsable(c) else { continue }
            let n = normalized(c)
            if let first = samples.first, first.count != n.count { continue }
            if !samples.isEmpty && maxDot(n, samples) > maxCosine { continue }
            samples.append(n)
            added += 1
        }
        return added
    }
}

// MARK: - Demi-précision

/// Flottants IEEE 754 binary16 petit-boutistes, décodés par manipulation de bits (pas de type `Float16`,
/// indisponible sur macOS Intel et selon les SDK).
public enum HalfFloat {
    /// Décode `data.count / 2` valeurs (un octet final isolé est ignoré).
    public static func decode(_ data: Data) -> [Float] {
        let count = data.count / 2
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            out.withUnsafeMutableBufferPointer { dst in
                for i in 0..<count {
                    let lo = UInt16(raw[2 * i])
                    let hi = UInt16(raw[2 * i + 1])
                    dst[i] = toFloat(lo | (hi << 8))
                }
            }
        }
        return out
    }

    /// Valeur d'un motif binary16 : signe 1 bit, exposant 5 bits (biais 15), mantisse 10 bits.
    public static func toFloat(_ h: UInt16) -> Float {
        let sign = UInt32(h & 0x8000) << 16
        let exponent = UInt32((h >> 10) & 0x1F)
        let mantissa = UInt32(h & 0x03FF)
        if exponent == 0 {
            if mantissa == 0 { return Float(bitPattern: sign) }          // ±0
            // Sous-normal : mantisse × 2^-24 (exact en Float32).
            let magnitude = Float(mantissa) * (1.0 / 16_777_216.0)
            return sign != 0 ? -magnitude : magnitude
        }
        if exponent == 0x1F {
            // ±infini (mantisse nulle) ou NaN (mantisse conservée).
            return Float(bitPattern: sign | 0x7F80_0000 | (mantissa << 13))
        }
        // Normal : exposant rebiaisé de 15 à 127.
        return Float(bitPattern: sign | ((exponent + 112) << 23) | (mantissa << 13))
    }

    /// Motif binary16 le plus proche (arrondi au pair), avec débordement vers ±infini et sous-normaux.
    public static func fromFloat(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exponent = Int((bits >> 23) & 0xFF)
        let mantissa = bits & 0x007F_FFFF
        if exponent == 0xFF {
            return sign | 0x7C00 | (mantissa != 0 ? 0x0200 : 0)
        }
        let e = exponent - 127 + 15
        if e >= 0x1F { return sign | 0x7C00 }
        if e <= 0 {
            if e < -10 { return sign }
            let m = mantissa | 0x0080_0000
            let shift = UInt32(14 - e)
            var half = m >> shift
            let remainder = m & ((UInt32(1) << shift) - 1)
            let halfway = UInt32(1) << (shift - 1)
            if remainder > halfway || (remainder == halfway && (half & 1) == 1) { half += 1 }
            return sign | UInt16(half)
        }
        var half = (UInt32(e) << 10) | (mantissa >> 13)
        let remainder = mantissa & 0x1FFF
        if remainder > 0x1000 || (remainder == 0x1000 && (half & 1) == 1) { half += 1 }
        return sign | UInt16(half)
    }

    /// Encode en binary16 petit-boutiste (tests, outils).
    public static func encode(_ values: [Float]) -> Data {
        var bytes = [UInt8]()
        bytes.reserveCapacity(values.count * 2)
        for v in values {
            let h = fromFloat(v)
            bytes.append(UInt8(h & 0xFF))
            bytes.append(UInt8(h >> 8))
        }
        return Data(bytes)
    }
}

// MARK: - Matrice d'embeddings

/// Matrice ligne-majeur de vecteurs (ex. N × 768 vecteurs texte du vocabulaire).
public struct EmbeddingMatrix: Sendable {
    public let rows: Int
    public let dim: Int
    public let values: [Float]

    /// Les lignes incomplètes sont ignorées : `rows` est borné à `values.count / dim`.
    public init(rows: Int, dim: Int, values: [Float]) {
        let d = max(0, dim)
        let r = d > 0 ? min(max(0, rows), values.count / d) : 0
        self.rows = r
        self.dim = d
        self.values = values.count == r * d ? values : Array(values.prefix(r * d))
    }

    /// Depuis des lignes (toutes de la taille de la première ; les autres sont ignorées).
    public init(rowVectors: [[Float]]) {
        let d = rowVectors.first?.count ?? 0
        var flat: [Float] = []
        flat.reserveCapacity(rowVectors.count * d)
        var r = 0
        for v in rowVectors where v.count == d && d > 0 {
            flat.append(contentsOf: v)
            r += 1
        }
        self.init(rows: r, dim: d, values: flat)
    }

    /// Données binary16 petit-boutistes ; `nil` si vides ou si leur taille n'est pas un multiple de `2 × dim`.
    public init?(halfData: Data, dim: Int) {
        guard dim > 0, !halfData.isEmpty, halfData.count % (2 * dim) == 0 else { return nil }
        let v = HalfFloat.decode(halfData)
        self.init(rows: v.count / dim, dim: dim, values: v)
    }

    /// Ligne `i` (vide si hors bornes).
    public func row(_ i: Int) -> [Float] {
        guard i >= 0, i < rows else { return [] }
        return Array(values[(i * dim)..<((i + 1) * dim)])
    }

    /// Produit scalaire de `query` avec chaque ligne (sur `min(dim, query.count)` valeurs).
    public func similarities(to query: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: rows)
        let n = min(dim, query.count)
        guard rows > 0, n > 0 else { return out }
        let d = dim
        let r = rows
        values.withUnsafeBufferPointer { m in
            query.withUnsafeBufferPointer { q in
                out.withUnsafeMutableBufferPointer { o in
                    guard let mb = m.baseAddress, let qb = q.baseAddress else { return }
                    for i in 0..<r {
                        let rowPtr = mb + i * d
                        var s: Float = 0
                        var k = 0
                        while k < n {
                            s += rowPtr[k] * qb[k]
                            k += 1
                        }
                        o[i] = s
                    }
                }
            }
        }
        return out
    }
}
