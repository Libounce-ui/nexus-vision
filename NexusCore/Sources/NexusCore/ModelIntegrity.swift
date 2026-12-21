import Foundation

// v0.5 ia-locale — vérification des fichiers d'un modèle local : SHA-256 (implémentation pure, FIPS 180-4),
// comparaison avec la somme épinglée, contrôle de taille. Sur l'appareil, l'app calcule la somme des gros
// fichiers avec CryptoKit (accéléré) et compare avec `ModelIntegrity.verdict` ; l'implémentation pure sert
// aux tests et de référence.

/// SHA-256 incrémental (données ajoutées par morceaux).
public struct SHA256Digester: Sendable {
    private var state: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]
    private var pending: [UInt8] = []
    private var length: UInt64 = 0

    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    public init() {}

    public mutating func update(_ bytes: [UInt8]) {
        length &+= UInt64(bytes.count)
        var index = 0
        if !pending.isEmpty {
            let take = min(64 - pending.count, bytes.count)
            pending.append(contentsOf: bytes[0..<take])
            index = take
            if pending.count == 64 {
                let block = pending
                processBlock(block, at: 0)
                pending.removeAll(keepingCapacity: true)
            }
        }
        while bytes.count - index >= 64 {
            processBlock(bytes, at: index)
            index += 64
        }
        if index < bytes.count {
            pending.append(contentsOf: bytes[index..<bytes.count])
        }
    }

    public mutating func update(_ data: Data) {
        update([UInt8](data))
    }

    /// Somme finale (32 octets). Le digesteur est remis à zéro.
    public mutating func finalize() -> [UInt8] {
        let bitLength = length &* 8
        var tail = pending
        tail.append(0x80)
        while tail.count % 64 != 56 { tail.append(0) }
        for i in (0..<8).reversed() {
            tail.append(UInt8(truncatingIfNeeded: bitLength >> (UInt64(i) * 8)))
        }
        var offset = 0
        while offset < tail.count {
            processBlock(tail, at: offset)
            offset += 64
        }
        var out: [UInt8] = []
        out.reserveCapacity(32)
        for word in state {
            out.append(UInt8(truncatingIfNeeded: word >> 24))
            out.append(UInt8(truncatingIfNeeded: word >> 16))
            out.append(UInt8(truncatingIfNeeded: word >> 8))
            out.append(UInt8(truncatingIfNeeded: word))
        }
        self = SHA256Digester()
        return out
    }

    @inline(__always)
    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x >> n) | (x << (32 - n))
    }

    private mutating func processBlock(_ data: [UInt8], at start: Int) {
        var w = [UInt32](repeating: 0, count: 64)
        for t in 0..<16 {
            let j = start + t * 4
            let b0 = UInt32(data[j]) << 24
            let b1 = UInt32(data[j + 1]) << 16
            let b2 = UInt32(data[j + 2]) << 8
            let b3 = UInt32(data[j + 3])
            w[t] = b0 | b1 | b2 | b3
        }
        for t in 16..<64 {
            let x = w[t - 15]
            let y = w[t - 2]
            let s0 = Self.rotr(x, 7) ^ Self.rotr(x, 18) ^ (x >> 3)
            let s1 = Self.rotr(y, 17) ^ Self.rotr(y, 19) ^ (y >> 10)
            w[t] = w[t - 16] &+ s0 &+ w[t - 7] &+ s1
        }
        var a = state[0], b = state[1], c = state[2], d = state[3]
        var e = state[4], f = state[5], g = state[6], h = state[7]
        for t in 0..<64 {
            let bigS1 = Self.rotr(e, 6) ^ Self.rotr(e, 11) ^ Self.rotr(e, 25)
            let ch = (e & f) ^ (~e & g)
            let temp1 = h &+ bigS1 &+ ch &+ Self.k[t] &+ w[t]
            let bigS0 = Self.rotr(a, 2) ^ Self.rotr(a, 13) ^ Self.rotr(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let temp2 = bigS0 &+ maj
            h = g
            g = f
            f = e
            e = d &+ temp1
            d = c
            c = b
            b = a
            a = temp1 &+ temp2
        }
        state[0] = state[0] &+ a
        state[1] = state[1] &+ b
        state[2] = state[2] &+ c
        state[3] = state[3] &+ d
        state[4] = state[4] &+ e
        state[5] = state[5] &+ f
        state[6] = state[6] &+ g
        state[7] = state[7] &+ h
    }
}

/// Résultat de la vérification d'un fichier.
public enum ModelIntegrityVerdict: Equatable, Sendable {
    case ok
    case sizeMismatch(expected: Int64, actual: Int64)
    case checksumMismatch
    /// Somme épinglée illisible (catalogue incohérent) : on refuse par prudence.
    case invalidExpectedChecksum
}

public enum ModelIntegrity {

    /// Hexadécimal minuscule.
    public static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        let digits = Array("0123456789abcdef")
        var out = ""
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return out
    }

    /// SHA-256 (hexadécimal) de données en mémoire.
    public static func sha256Hex(_ data: Data) -> String {
        var digester = SHA256Digester()
        digester.update(data)
        return hex(digester.finalize())
    }

    /// Somme normalisée (minuscules, sans espaces) si elle fait 64 chiffres hexadécimaux, sinon nil.
    public static func normalizedChecksum(_ value: String) -> String? {
        let s = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digits: ClosedRange<Unicode.Scalar> = "0"..."9"
        let letters: ClosedRange<Unicode.Scalar> = "a"..."f"
        guard s.count == 64, s.unicodeScalars.allSatisfy({ digits.contains($0) || letters.contains($0) })
        else { return nil }
        return s
    }

    /// Taille d'abord (rapide), puis somme si elle est fournie (nil = pas encore calculée).
    public static func verdict(for file: LocalModelFile, actualSize: Int64, actualSHA256: String?) -> ModelIntegrityVerdict {
        guard let expected = normalizedChecksum(file.sha256) else { return .invalidExpectedChecksum }
        guard actualSize == file.size else { return .sizeMismatch(expected: file.size, actual: actualSize) }
        guard let actual = actualSHA256 else { return .ok }
        return normalizedChecksum(actual) == expected ? .ok : .checksumMismatch
    }

    /// Échec de téléchargement correspondant à un verdict négatif (nil si `ok`).
    public static func failure(for verdict: ModelIntegrityVerdict, file: LocalModelFile) -> ModelDownloadFailure? {
        switch verdict {
        case .ok: return nil
        case .sizeMismatch(let expected, let actual):
            return .sizeMismatch(file: file.name, expected: expected, actual: actual)
        case .checksumMismatch, .invalidExpectedChecksum:
            return .checksumMismatch(file: file.name)
        }
    }
}
