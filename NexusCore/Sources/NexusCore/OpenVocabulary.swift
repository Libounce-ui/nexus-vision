import Foundation

// MARK: - Hypothèse d'objet

/// Origine du nom affiché.
public enum LabelSource: String, Codable, Sendable {
    /// Classe du détecteur YOLOX (80 classes COCO) ou proposition sans classe.
    case detector
    /// Vocabulaire ouvert (SigLIP 2 image ↔ vecteurs texte).
    case vocabulary
    /// Objet appris par l'utilisateur sur l'appareil.
    case taught
    /// Démonstration / simulation.
    case demo
}

/// Une hypothèse sur l'identité d'un objet, prête à afficher.
public struct ObjectGuess: Equatable, Sendable, Codable {
    /// Id d'entrée du vocabulaire, `"taught:<id>"` pour un objet appris, ou libellé COCO.
    public var id: String
    /// Nom français (minuscule, ex. « mug »).
    public var name: String
    /// Nom avec article (« un mug »).
    public var article: String
    public var category: String?
    public var usage: String?
    /// Confiance affichable dans [0,1].
    public var score: Double
    /// Cosinus brut (0 pour une hypothèse venant du seul détecteur).
    public var similarity: Double
    public var source: LabelSource

    public init(id: String, name: String, article: String, category: String?, usage: String?,
                score: Double, similarity: Double, source: LabelSource) {
        self.id = id
        self.name = name
        self.article = article
        self.category = category
        self.usage = usage
        self.score = score
        self.similarity = similarity
        self.source = source
    }

    /// Préfixe des identifiants d'objets appris.
    public static let taughtPrefix = "taught:"

    /// Id de l'objet appris (`TaughtObject.id`) si `source == .taught`.
    public var taughtObjectID: String? {
        guard id.hasPrefix(Self.taughtPrefix) else { return nil }
        return String(id.dropFirst(Self.taughtPrefix.count))
    }

    /// Hypothèse « personne » (catégorie seulement, jamais d'identification).
    public var isPerson: Bool { id == "person" }
}

// MARK: - Réglages

public struct OpenVocabConfig: Sendable {
    /// Échelle softmax appliquée aux cosinus (logitScale de SigLIP).
    public var temperature: Double = 100
    /// Bonus de cosinus pour les entrées dont `coco` == classe du détecteur.
    public var cocoAgreementBonus: Double = 0.03
    /// Sous ce score, l'hypothèse [0] doit être présentée comme incertaine par l'appelant (`isConfident`).
    public var minConfidence: Double = 0.30
    /// Cosinus image-image minimal pour reconnaître un objet appris.
    public var taughtThreshold: Double = 0.80
    /// Score du détecteur au-dessus duquel sa classe COCO prime en cas de désaccord avec un vocabulaire hésitant.
    public var detectorTrust: Double = 0.60
    /// Score du vocabulaire sous lequel une classe détecteur fiable et en désaccord passe devant.
    public var vocabularyDoubt: Double = 0.50
    /// Nombre maximal d'hypothèses renvoyées.
    public var maxResults: Int = 5

    public init() {}
}

// MARK: - Classifieur en vocabulaire ouvert

/// Fusionne objets appris, vocabulaire ouvert et classe du détecteur.
///
/// Ordre de fusion de `classify` :
/// 1. **Objets appris** : chaque objet dont le meilleur cosinus ≥ `taughtThreshold` passe en tête (plus proche d'abord).
/// 2. **Vocabulaire** : cosinus avec chaque ligne + `cocoAgreementBonus` aux entrées dont `coco` est la classe du
///    détecteur (détection classée seulement) ; score = softmax(cosinus × `temperature`).
/// 3. **Détecteur fiable** : si le score détecteur ≥ `detectorTrust`, que la meilleure entrée du vocabulaire n'a
///    pas la même classe COCO parente (ou n'en a pas) et que son score < `vocabularyDoubt`, l'entrée du vocabulaire
///    de la classe détecteur (`Vocabulary.entry(forCOCO:)`) passe devant le vocabulaire (source `.detector`,
///    score = score du détecteur).
/// 4. **Incertitude** : la liste est toujours renvoyée ; si `[0].score < minConfidence`, l'appelant l'affiche comme
///    incertaine (`isConfident(_:)` renvoie `false`).
///
/// Personnes : une détection « person » ne passe jamais par le vocabulaire ni les objets appris
/// (pas de reconnaissance de personnes) ; `classify` renvoie alors `[guess(forDetector:)]` (« personne »).
/// Propositions (classIndex −1) : aucun indice détecteur.
public struct OpenVocabClassifier: Sendable {
    public let vocabulary: Vocabulary
    public let text: EmbeddingMatrix
    public var config: OpenVocabConfig

    /// Nombre d'entrées réellement utilisables (min(entrées, lignes de la matrice)).
    public let usableCount: Int

    public init(vocabulary: Vocabulary, text: EmbeddingMatrix, config: OpenVocabConfig = .init()) {
        self.vocabulary = vocabulary
        self.text = text
        self.config = config
        self.usableCount = min(vocabulary.entries.count, text.rows)
    }

    /// Dimension attendue des embeddings image.
    public var dim: Int { text.dim }

    /// Vrai si l'hypothèse peut être affirmée (score ≥ `minConfidence`).
    public func isConfident(_ guess: ObjectGuess) -> Bool {
        guess.score >= config.minConfidence
    }

    /// Liste triée (≤ `maxResults`, 5 par défaut) ; [0] = meilleure hypothèse après fusion
    /// (appris > vocabulaire précis > classe détecteur). Vide seulement sans embedding exploitable ni détection.
    public func classify(_ embedding: [Float], detector: Detection?, taught: [TaughtObject]) -> [ObjectGuess] {
        if let d = detector, Self.isPerson(d) {
            return [guess(forDetector: d)]
        }
        let limit = max(1, config.maxResults)
        let usable = EmbeddingMath.isUsable(embedding)
        let query = usable ? EmbeddingMath.normalized(embedding) : []

        var results: [ObjectGuess] = []

        // 1. Objets appris.
        if usable {
            var matches: [(object: TaughtObject, similarity: Float)] = []
            for object in taught {
                let s = object.similarity(to: query)
                if Double(s) >= config.taughtThreshold { matches.append((object: object, similarity: s)) }
            }
            matches.sort { $0.similarity > $1.similarity }
            for m in matches.prefix(limit) {
                results.append(taughtGuess(m.object, similarity: Double(m.similarity)))
            }
        }

        // 2-3. Vocabulaire.
        var vocab: [ObjectGuess] = []
        if usable && query.count == text.dim && usableCount > 0 {
            vocab = vocabularyGuesses(query, detector: detector, limit: limit)
        } else if let d = detector {
            vocab = [guess(forDetector: d)]
        }

        var seen = Set(results.map { $0.id })
        for g in vocab where !seen.contains(g.id) {
            results.append(g)
            seen.insert(g.id)
        }
        if results.count > limit { results.removeLast(results.count - limit) }
        return results
    }

    /// Hypothèse depuis la seule classe détecteur (pas d'embedding) : fiche du vocabulaire si elle existe,
    /// sinon base de connaissances embarquée. « person » → « personne » ; proposition → « objet ».
    public func guess(forDetector detection: Detection) -> ObjectGuess {
        let score = detection.score.isFinite ? max(0, min(1, detection.score)) : 0
        if Self.isPerson(detection) {
            return ObjectGuess(id: "person", name: "personne", article: "une personne", category: nil, usage: nil,
                               score: score, similarity: 0, source: .detector)
        }
        if Self.isProposal(detection) {
            return ObjectGuess(id: "object", name: "objet", article: "un objet", category: nil, usage: nil,
                               score: score, similarity: 0, source: .detector)
        }
        if let e = vocabulary.entry(forCOCO: detection.label) {
            return ObjectGuess(id: e.id, name: e.fr, article: e.frArticle, category: e.category,
                               usage: e.usage.isEmpty ? nil : e.usage, score: score, similarity: 0, source: .detector)
        }
        let kb = KnowledgeBase.shared
        return ObjectGuess(id: detection.label, name: kb.frenchName(for: detection.label),
                           article: kb.frenchNameWithArticle(for: detection.label), category: nil,
                           usage: kb.fiche(for: detection.label)?.usage, score: score, similarity: 0, source: .detector)
    }

    // MARK: Détails

    static func isPerson(_ d: Detection) -> Bool {
        Vocabulary.normalizedCOCO(d.label) == "person" || (d.classIndex == COCO.personIndex && d.label.isEmpty)
    }

    static func isProposal(_ d: Detection) -> Bool {
        d.classIndex < 0 || !COCO.isLabel(d.label)
    }

    private func taughtGuess(_ object: TaughtObject, similarity: Double) -> ObjectGuess {
        // Cosinus [seuil, 1] → score [0,55 ; 1].
        let thr = config.taughtThreshold
        let t = thr < 1 ? (similarity - thr) / (1 - thr) : 1
        let score = max(0, min(1, 0.55 + 0.45 * t))
        return ObjectGuess(id: ObjectGuess.taughtPrefix + object.id, name: object.name, article: object.name,
                           category: "Objet appris", usage: nil, score: score, similarity: similarity, source: .taught)
    }

    private func vocabularyGuesses(_ query: [Float], detector: Detection?, limit: Int) -> [ObjectGuess] {
        let sims = text.similarities(to: query)
        let n = usableCount
        let entries = vocabulary.entries

        // Classe détecteur utilisable comme indice (détection classée seulement).
        var hint: String?
        if let d = detector, !Self.isProposal(d) { hint = Vocabulary.normalizedCOCO(d.label) }

        let bonus = Float(config.cocoAgreementBonus)
        var adjusted = [Float](repeating: 0, count: n)
        var maxValue = -Float.infinity
        for i in 0..<n {
            var a = sims[i]
            if !a.isFinite { a = -1 }
            if let h = hint, let c = entries[i].coco, Vocabulary.normalizedCOCO(c) == h { a += bonus }
            adjusted[i] = a
            if a > maxValue { maxValue = a }
        }

        // Softmax (Double) sur toutes les entrées.
        let temperature = config.temperature.isFinite && config.temperature > 0 ? config.temperature : 1
        var sum = 0.0
        for i in 0..<n { sum += exp(Double(adjusted[i] - maxValue) * temperature) }
        guard sum > 0, sum.isFinite else { return [] }

        // Top-k (insertion ; égalité → indice le plus petit d'abord).
        var top: [Int] = []
        top.reserveCapacity(limit + 1)
        for i in 0..<n {
            let v = adjusted[i]
            if top.count == limit, let last = top.last, adjusted[last] >= v { continue }
            var pos = top.count
            while pos > 0 && adjusted[top[pos - 1]] < v { pos -= 1 }
            top.insert(i, at: pos)
            if top.count > limit { top.removeLast() }
        }

        var guesses: [ObjectGuess] = top.map { i in
            let e = entries[i]
            let score = exp(Double(adjusted[i] - maxValue) * temperature) / sum
            return ObjectGuess(id: e.id, name: e.fr, article: e.frArticle, category: e.category,
                               usage: e.usage.isEmpty ? nil : e.usage, score: score, similarity: Double(sims[i]),
                               source: .vocabulary)
        }

        // 3. Détecteur fiable en désaccord avec un vocabulaire hésitant.
        if let d = detector, let h = hint, d.score >= config.detectorTrust, let first = guesses.first,
           first.score < config.vocabularyDoubt {
            let firstParent = top.first.flatMap { entries[$0].coco }.map { Vocabulary.normalizedCOCO($0) }
            if firstParent != h, let di = vocabulary.index(forCOCO: d.label), di < n {
                let e = entries[di]
                let g = ObjectGuess(id: e.id, name: e.fr, article: e.frArticle, category: e.category,
                                    usage: e.usage.isEmpty ? nil : e.usage, score: max(0, min(1, d.score)),
                                    similarity: Double(sims[di]), source: .detector)
                guesses.removeAll { $0.id == e.id }
                guesses.insert(g, at: 0)
                if guesses.count > limit { guesses.removeLast(guesses.count - limit) }
            }
        }
        return guesses
    }
}
