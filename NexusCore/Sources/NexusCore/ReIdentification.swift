import Foundation

// MARK: - Candidat

/// Objet visible à l'image courante, candidat pour retrouver la cible perdue.
public struct ReIDCandidate: Equatable, Sendable {
    public var trackID: Int
    public var embedding: [Float]
    public var box: NRect
    /// Classe COCO du détecteur ; `nil` ou « object » (proposition) = inconnue.
    public var detectorLabel: String?

    public init(trackID: Int, embedding: [Float], box: NRect, detectorLabel: String? = nil) {
        self.trackID = trackID
        self.embedding = embedding
        self.box = box
        self.detectorLabel = detectorLabel
    }
}

// MARK: - Mémoire de la cible

/// Ce qu'on garde de la cible sélectionnée pour la retrouver quand elle revient dans le champ.
public struct TargetMemory: Codable, Equatable, Sendable {
    /// Vecteurs gardés au maximum.
    public static let capacity = 8

    public var guess: ObjectGuess?
    public var detectorLabel: String?
    /// ≤ 8 vecteurs normalisés, diversifiés (cos ≤ 0,97 entre eux). Glissant : au-delà de 8, le plus ancien est
    /// oublié SAUF le premier (vue au moment de la sélection), toujours conservé.
    public private(set) var embeddings: [[Float]]
    public var lastBox: NRect
    public var lastSeen: Double

    public init(guess: ObjectGuess?, detectorLabel: String?, box: NRect, time: Double) {
        self.guess = guess
        self.detectorLabel = detectorLabel
        self.embeddings = []
        self.lastBox = box
        self.lastSeen = time
    }

    /// Met à jour la boîte et l'heure ; ajoute le vecteur s'il est utilisable, de même dimension et assez différent.
    public mutating func remember(_ embedding: [Float], box: NRect, at time: Double) {
        lastBox = box
        lastSeen = time
        guard EmbeddingMath.isUsable(embedding) else { return }
        let n = EmbeddingMath.normalized(embedding)
        if let first = embeddings.first, first.count != n.count { return }
        if !embeddings.isEmpty && EmbeddingMath.maxDot(n, embeddings) > TaughtObjectStore.duplicateCosine { return }
        if embeddings.count >= Self.capacity {
            embeddings.remove(at: Self.capacity > 1 ? 1 : 0)
        }
        embeddings.append(n)
    }
}

// MARK: - Ré-identification

public enum ReIdentifier {
    /// Bonus de similarité quand le candidat a la même classe détecteur que la cible.
    public static let sameLabelBonus = 0.03
    /// Malus quand les deux classes sont connues et différentes.
    public static let differentLabelPenalty = 0.05

    /// Meilleur candidat dont la similarité ajustée ≥ `minSimilarity` ; `nil` sinon (ou si la mémoire est vide).
    /// Similarité = cosinus maximal entre le candidat et les vecteurs de la mémoire, +0,03 si même classe
    /// détecteur, −0,05 si les deux classes sont connues et différentes. La similarité renvoyée est l'ajustée.
    /// Égalité : le premier candidat de la liste gagne.
    public static func match(_ memory: TargetMemory, candidates: [ReIDCandidate],
                             minSimilarity: Double = 0.78) -> (candidate: ReIDCandidate, similarity: Double)? {
        guard !memory.embeddings.isEmpty else { return nil }
        let targetLabel = known(memory.detectorLabel)
        var best: ReIDCandidate?
        var bestScore = -Double.infinity
        for c in candidates {
            let score = similarity(memory, c, targetLabel: targetLabel)
            if score > bestScore {
                bestScore = score
                best = c
            }
        }
        guard let found = best, bestScore >= minSimilarity else { return nil }
        return (candidate: found, similarity: bestScore)
    }

    /// Similarité ajustée d'un candidat (−∞ si son vecteur est inutilisable ou de dimension différente).
    public static func similarity(_ memory: TargetMemory, _ candidate: ReIDCandidate) -> Double {
        similarity(memory, candidate, targetLabel: known(memory.detectorLabel))
    }

    private static func similarity(_ memory: TargetMemory, _ c: ReIDCandidate, targetLabel: String?) -> Double {
        guard EmbeddingMath.isUsable(c.embedding),
              let first = memory.embeddings.first, first.count == c.embedding.count
        else { return -Double.infinity }
        let q = EmbeddingMath.normalized(c.embedding)
        var score = Double(EmbeddingMath.maxDot(q, memory.embeddings))
        if let a = targetLabel, let b = known(c.detectorLabel) {
            score += a == b ? sameLabelBonus : -differentLabelPenalty
        }
        return score
    }

    /// Classe normalisée, `nil` si absente, vide ou proposition (« object »).
    static func known(_ label: String?) -> String? {
        guard let l = label else { return nil }
        let n = Vocabulary.normalizedCOCO(l)
        guard !n.isEmpty, n != "object" else { return nil }
        return n
    }
}
