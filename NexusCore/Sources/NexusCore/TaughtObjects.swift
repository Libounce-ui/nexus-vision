import Foundation

// MARK: - Objet appris

/// Objet nommé par l'utilisateur, mémorisé uniquement sous forme de vecteurs image (aucune image).
public struct TaughtObject: Codable, Equatable, Sendable, Identifiable {
    /// UUID (sans préfixe) ; l'hypothèse correspondante a l'id `"taught:<id>"`.
    public var id: String
    public var name: String
    public var createdAt: Double
    /// Vecteurs normalisés, diversifiés (plusieurs angles).
    public var embeddings: [[Float]]

    public init(id: String = UUID().uuidString, name: String, createdAt: Double, embeddings: [[Float]]) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.embeddings = embeddings
    }

    /// Cosinus maximal entre `query` (supposé normalisé) et les vecteurs de l'objet ; −1 sans vecteur.
    public func similarity(to query: [Float]) -> Float {
        EmbeddingMath.maxDot(query, embeddings)
    }
}

// MARK: - Magasin

/// Objets appris, persistés par l'appelant (JSON via `Codable`).
public struct TaughtObjectStore: Codable, Equatable, Sendable {
    /// Vecteurs maximum par objet.
    public static let maxSamplesPerObject = 24
    /// Objets maximum (le plus ancien est oublié au-delà).
    public static let maxObjects = 200
    /// Cosinus au-dessus duquel un nouveau vecteur est jugé quasi identique à un vecteur gardé (ignoré).
    public static let duplicateCosine: Float = 0.97

    public private(set) var objects: [TaughtObject]

    public init() {
        objects = []
    }

    /// Ajoute un objet. Si un objet du même nom existe (casse et espaces ignorés), ses vecteurs sont complétés et
    /// l'objet existant est renvoyé (même id). Vecteurs normalisés, quasi-doublons ignorés, au plus 24.
    @discardableResult
    public mutating func add(name: String, embeddings: [[Float]], now: Double) -> TaughtObject {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.nameKey(clean)
        if let i = objects.firstIndex(where: { Self.nameKey($0.name) == key }) {
            var samples = objects[i].embeddings
            EmbeddingMath.appendDiverse(embeddings, to: &samples, cap: Self.maxSamplesPerObject,
                                        maxCosine: Self.duplicateCosine)
            objects[i].embeddings = samples
            return objects[i]
        }
        var samples: [[Float]] = []
        EmbeddingMath.appendDiverse(embeddings, to: &samples, cap: Self.maxSamplesPerObject,
                                    maxCosine: Self.duplicateCosine)
        let object = TaughtObject(name: clean.isEmpty ? "objet" : clean, createdAt: now, embeddings: samples)
        objects.append(object)
        if objects.count > Self.maxObjects {
            objects.sort { $0.createdAt < $1.createdAt }
            objects.removeFirst(objects.count - Self.maxObjects)
        }
        return object
    }

    /// Complète un objet existant (≤ 24 vecteurs, quasi-doublons cos > 0,97 ignorés). Id inconnu : rien.
    public mutating func addSamples(id: String, embeddings: [[Float]]) {
        guard let i = objects.firstIndex(where: { $0.id == id }) else { return }
        var samples = objects[i].embeddings
        EmbeddingMath.appendDiverse(embeddings, to: &samples, cap: Self.maxSamplesPerObject,
                                    maxCosine: Self.duplicateCosine)
        objects[i].embeddings = samples
    }

    public mutating func remove(id: String) {
        objects.removeAll { $0.id == id }
    }

    public mutating func removeAll() {
        objects.removeAll()
    }

    public func object(id: String) -> TaughtObject? {
        objects.first { $0.id == id }
    }

    /// Objet le plus proche (cosinus maximal sur ses vecteurs), sans seuil ; `nil` si vide ou embedding inutilisable.
    public func bestMatch(_ embedding: [Float]) -> (object: TaughtObject, similarity: Double)? {
        guard EmbeddingMath.isUsable(embedding) else { return nil }
        let q = EmbeddingMath.normalized(embedding)
        var best: TaughtObject?
        var bestSim: Float = -2
        for o in objects where !o.embeddings.isEmpty {
            let s = o.similarity(to: q)
            if s > bestSim {
                bestSim = s
                best = o
            }
        }
        guard let found = best else { return nil }
        return (object: found, similarity: Double(bestSim))
    }

    static func nameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

// MARK: - Séance d'apprentissage

/// Collecte de vecteurs pendant que l'utilisateur tourne l'objet devant la caméra (~3 s).
public struct TeachingSession: Sendable {
    public let name: String
    /// Nombre de vecteurs visés (12 par défaut).
    public let targetSamples: Int
    /// Intervalle minimal entre deux vecteurs acceptés (secondes).
    public let minInterval: Double
    public private(set) var samples: [[Float]]
    private var lastAccepted: Double?

    public init(name: String, targetSamples: Int = 12, minInterval: Double = 0.15) {
        self.name = name
        self.targetSamples = max(1, targetSamples)
        self.minInterval = max(0, minInterval.isFinite ? minInterval : 0)
        self.samples = []
        self.lastAccepted = nil
    }

    /// Accepte le vecteur sauf si la séance est complète, s'il arrive moins de `minInterval` après le précédent
    /// accepté, s'il est inutilisable, de dimension différente ou quasi identique (cos > 0,97) à un vecteur gardé.
    /// Une horloge qui recule n'est pas considérée comme « trop tôt ».
    public mutating func offer(_ embedding: [Float], at time: Double) -> Bool {
        guard !isComplete, time.isFinite else { return false }
        if let last = lastAccepted, time >= last, time - last < minInterval { return false }
        let added = EmbeddingMath.appendDiverse([embedding], to: &samples, cap: targetSamples,
                                                maxCosine: TaughtObjectStore.duplicateCosine)
        guard added > 0 else { return false }
        lastAccepted = time
        return true
    }

    /// Avancement dans [0,1].
    public var progress: Double {
        min(1, Double(samples.count) / Double(targetSamples))
    }

    public var isComplete: Bool {
        samples.count >= targetSamples
    }
}
