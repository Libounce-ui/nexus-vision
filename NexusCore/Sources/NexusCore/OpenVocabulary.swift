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
    /// v0.4 — classe COCO parente normalisée (« cup » pour mug, verre à shot…), `nil` si aucune.
    public var parent: String?

    public init(id: String, name: String, article: String, category: String?, usage: String?,
                score: Double, similarity: Double, source: LabelSource, parent: String? = nil) {
        self.id = id
        self.name = name
        self.article = article
        self.category = category
        self.usage = usage
        self.score = score
        self.similarity = similarity
        self.source = source
        self.parent = parent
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
    /// Échelle softmax appliquée aux cosinus (logitScale de SigLIP, ou température calibrée du vocabulaire v3).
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
    /// v0.4 — score détecteur au-dessus duquel YOLOX est jugé « très sûr » : les entrées rattachées à une AUTRE
    /// classe COCO sont écartées du classement (leur probabilité n'est pas redistribuée) et les entrées sans classe
    /// parente perdent `vetoPenalty` de cosinus. Empêche « tasse » de devenir un nom voisin absurde.
    public var detectorVeto: Double = 0.85
    /// v0.4 — malus de cosinus des entrées sans classe COCO parente quand le détecteur est très sûr.
    public var vetoPenalty: Double = 0.02
    /// v0.4 — seuils de décision transmis à l'accumulation d'évidence (calibrés par le vocabulaire v3 si présent).
    public var thresholds = RecognitionThresholds()
    /// v0.4 — entrées gardées par vue (`view(_:detector:taught:weight:)`).
    public var viewTopK: Int = 8

    public init() {}
}

// MARK: - Classifieur en vocabulaire ouvert

/// Fusionne objets appris, vocabulaire ouvert et classe du détecteur.
///
/// Ordre de fusion de `classify` :
/// 1. **Objets appris** : chaque objet dont le meilleur cosinus ≥ `taughtThreshold` passe en tête (plus proche d'abord).
/// 2. **Vocabulaire** : cosinus avec chaque ligne + `rowBias` (vocabulaire v3) + `cocoAgreementBonus` aux entrées
///    dont `coco` est la classe du détecteur (détection classée seulement) ; score = softmax(cosinus × `temperature`).
///    Détecteur très sûr (≥ `detectorVeto`) : entrées d'une autre classe COCO écartées, entrées sans parent pénalisées.
/// 3. **Détecteur fiable** : si le score détecteur ≥ `detectorTrust`, que la meilleure entrée du vocabulaire n'a
///    pas la même classe COCO parente (ou n'en a pas) et que son score < `vocabularyDoubt`, l'entrée du vocabulaire
///    de la classe détecteur (`Vocabulary.entry(forCOCO:)`) passe devant le vocabulaire (source `.detector`,
///    score = score du détecteur).
/// 4. **Incertitude** : la liste est toujours renvoyée ; si `[0].score < minConfidence`, l'appelant l'affiche comme
///    incertaine (`isConfident(_:)` renvoie `false`).
///
/// v0.4 : `view(_:detector:taught:weight:)` produit une vue compacte (meilleures entrées, masses des familles COCO
/// et des catégories) à accumuler dans `RecognitionEvidence`, qui décide du nom affiché (précis, famille, catégorie,
/// « objet ») et de son état provisoire / confirmé.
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
    /// v0.4 — biais par ligne ajouté au cosinus (`meta.json` → `rowBias`, vocabulaire v3) ; vide = aucun.
    public let rowBias: [Float]
    /// Classe COCO parente normalisée de chaque entrée utilisable (`nil` sans parent).
    private let parents: [String?]

    public init(vocabulary: Vocabulary, text: EmbeddingMatrix, config: OpenVocabConfig = .init(),
                rowBias: [Float]? = nil) {
        self.vocabulary = vocabulary
        self.text = text
        self.config = config
        let n = min(vocabulary.entries.count, text.rows)
        self.usableCount = n
        if let b = rowBias, b.count >= n, n > 0, b.prefix(n).allSatisfy({ $0.isFinite }) {
            self.rowBias = Array(b.prefix(n))
        } else {
            self.rowBias = []
        }
        var p: [String?] = []
        p.reserveCapacity(n)
        for i in 0..<n {
            if let c = vocabulary.entries[i].coco {
                let key = Vocabulary.normalizedCOCO(c)
                p.append(key.isEmpty ? nil : key)
            } else {
                p.append(nil)
            }
        }
        self.parents = p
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

        // 1. Objets appris.
        var results: [ObjectGuess] = usable ? taughtGuesses(query, taught: taught, limit: limit) : []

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
        let parent = Vocabulary.normalizedCOCO(detection.label)
        if let e = vocabulary.entry(forCOCO: detection.label) {
            return ObjectGuess(id: e.id, name: e.fr, article: e.frArticle, category: e.category,
                               usage: e.usage.isEmpty ? nil : e.usage, score: score, similarity: 0, source: .detector,
                               parent: parent)
        }
        let kb = KnowledgeBase.shared
        return ObjectGuess(id: detection.label, name: kb.frenchName(for: detection.label),
                           article: kb.frenchNameWithArticle(for: detection.label), category: nil,
                           usage: kb.fiche(for: detection.label)?.usage, score: score, similarity: 0, source: .detector,
                           parent: parent)
    }

    // MARK: v0.4 — distribution complète et vue compacte

    /// Probabilités (softmax sur toutes les entrées utilisables, après biais, accord et veto du détecteur).
    /// Les entrées écartées par un détecteur très sûr valent 0 (leur masse n'est PAS redistribuée : prudence).
    /// `nil` si l'embedding est inutilisable, de mauvaise dimension, ou si la détection est une personne.
    public func distribution(_ embedding: [Float], detector: Detection?) -> [Double]? {
        if let d = detector, Self.isPerson(d) { return nil }
        guard EmbeddingMath.isUsable(embedding), embedding.count == text.dim, usableCount > 0 else { return nil }
        let s = scored(EmbeddingMath.normalized(embedding), detector: detector)
        return s.probabilities
    }

    /// Vue compacte d'un recadrage pour `RecognitionEvidence` : `viewTopK` meilleures entrées (score = probabilité),
    /// masses des familles COCO présentes (et de celle du détecteur), masses de toutes les catégories, objets appris
    /// reconnus, hypothèse du détecteur. `weight` : qualité de la vue (`ViewQuality.weight`).
    public func view(_ embedding: [Float], detector: Detection?, taught: [TaughtObject],
                     weight: Double = 1) -> RecognitionView {
        let header = viewHeader(embedding, detector: detector, taught: taught, weight: weight)
        var v = header.view
        guard let q = header.query else { return v }
        let s = scored(q, detector: detector)
        fillVocabulary(&v, probabilities: s.probabilities,
                       top: topIndices(s.adjusted, excluded: s.excluded, limit: max(1, config.viewTopK)), sims: s.sims)
        return v
    }

    /// v0.5 : vue FUSIONNÉE d'un recadrage serré et d'un recadrage large (× 1,4) du même objet, sur la même image :
    /// p = (p_serré + w · p_large) / (1 + w), w = `wideWeight` (0,7). Recette mesurée sur LVIS v1 val (vocabulaire
    /// v2, sans réentraînement) : top-1 38,5 % contre 35,4 % pour le serré seul. On fusionne les PROBABILITÉS
    /// (pas les embeddings). Objets appris et similarités affichées : recadrage serré. Entrées classées par
    /// probabilité fusionnée. Un des deux embeddings inutilisable → vue simple de l'autre (le large pondéré par
    /// `min(1, wideWeight)`).
    public func fusedView(tight: [Float], wide: [Float], detector: Detection?, taught: [TaughtObject],
                          weight: Double = 1, wideWeight: Double = 0.7) -> RecognitionView {
        let wideOK = EmbeddingMath.isUsable(wide) && wide.count == text.dim
        let w = wideWeight.isFinite ? max(0, wideWeight) : 0
        let header = viewHeader(tight, detector: detector, taught: taught, weight: weight)
        var v = header.view
        if let d = detector, Self.isPerson(d) { return v }
        guard let q = header.query else {
            // Serré inutilisable : le large seul, comme une vue large ordinaire.
            return wideOK ? view(wide, detector: detector, taught: taught, weight: weight * min(1, w)) : v
        }
        let st = scored(q, detector: detector)
        guard wideOK, w > 0 else {
            fillVocabulary(&v, probabilities: st.probabilities,
                           top: topIndices(st.adjusted, excluded: st.excluded, limit: max(1, config.viewTopK)),
                           sims: st.sims)
            return v
        }
        let sw = scored(EmbeddingMath.normalized(wide), detector: detector)
        let n = min(st.probabilities.count, sw.probabilities.count)
        var p = [Double](repeating: 0, count: n)
        for i in 0..<n {
            p[i] = st.excluded[i] ? 0 : (st.probabilities[i] + w * sw.probabilities[i]) / (1 + w)
        }
        var rank = [Float](repeating: 0, count: n)
        for i in 0..<n { rank[i] = p[i] > 0 ? Float(log(p[i])) : -Float.greatestFiniteMagnitude }
        fillVocabulary(&v, probabilities: p, top: topIndices(rank, excluded: st.excluded, limit: max(1, config.viewTopK)),
                       sims: st.sims)
        return v
    }

    /// En-tête commun des vues : qualité, seuils, hypothèse du détecteur, objets appris. `query` = embedding
    /// normalisé, nil quand le vocabulaire ne doit pas être consulté (personne, embedding inutilisable).
    private func viewHeader(_ embedding: [Float], detector: Detection?, taught: [TaughtObject],
                            weight: Double) -> (view: RecognitionView, query: [Float]?) {
        var v = RecognitionView(weight: weight)
        v.thresholds = config.thresholds
        if let d = detector {
            v.detector = guess(forDetector: d)
            if Self.isPerson(d) { return (v, nil) }   // jamais de vocabulaire ni d'objet appris pour une personne
            if !Self.isProposal(d) {
                v.detectorParent = Vocabulary.normalizedCOCO(d.label)
                v.detectorSure = d.score.isFinite && d.score >= config.detectorVeto
            } else {
                v.detector = nil   // proposition : aucun indice
            }
        }
        guard EmbeddingMath.isUsable(embedding) else { return (v, nil) }
        let query = EmbeddingMath.normalized(embedding)
        v.taught = taughtGuesses(query, taught: taught, limit: 3)
        guard query.count == text.dim, usableCount > 0 else { return (v, nil) }
        return (v, query)
    }

    /// Entrées (`top`, score = probabilité), masses des familles COCO présentes (et de celle du détecteur) et
    /// masses de toutes les catégories.
    private func fillVocabulary(_ v: inout RecognitionView, probabilities p: [Double], top: [Int], sims: [Float]) {
        let entries = vocabulary.entries
        func sim(_ i: Int) -> Double { i < sims.count ? Double(sims[i]) : 0 }
        v.entries = top.map { i in entryGuess(i, score: p[i], similarity: sim(i), source: .vocabulary) }

        var familyMass: [String: Double] = [:]
        var categoryMass: [String: Double] = [:]
        for i in 0..<min(usableCount, p.count) where p[i] > 0 {
            if let parent = parents[i] { familyMass[parent, default: 0] += p[i] }
            categoryMass[entries[i].category, default: 0] += p[i]
        }
        v.categories = categoryMass
        var familyKeys: [String] = []
        for i in top { if let k = parents[i], !familyKeys.contains(k) { familyKeys.append(k) } }
        if let h = v.detectorParent, !familyKeys.contains(h) { familyKeys.append(h) }
        for key in familyKeys {
            guard let fi = vocabulary.index(forCOCO: key), fi < usableCount else { continue }
            let mass = familyMass[key] ?? 0
            v.families.append(entryGuess(fi, score: mass, similarity: sim(fi), source: .vocabulary))
        }
    }

    // MARK: Détails

    static func isPerson(_ d: Detection) -> Bool {
        Vocabulary.normalizedCOCO(d.label) == "person" || (d.classIndex == COCO.personIndex && d.label.isEmpty)
    }

    static func isProposal(_ d: Detection) -> Bool {
        d.classIndex < 0 || !COCO.isLabel(d.label)
    }

    private func entryGuess(_ i: Int, score: Double, similarity: Double, source: LabelSource) -> ObjectGuess {
        let e = vocabulary.entries[i]
        return ObjectGuess(id: e.id, name: e.fr, article: e.frArticle, category: e.category,
                           usage: e.usage.isEmpty ? nil : e.usage, score: score, similarity: similarity,
                           source: source, parent: i < parents.count ? parents[i] : nil)
    }

    /// Objets appris dont le meilleur cosinus ≥ `taughtThreshold`, plus proche d'abord (≤ `limit`).
    private func taughtGuesses(_ query: [Float], taught: [TaughtObject], limit: Int) -> [ObjectGuess] {
        var matches: [(object: TaughtObject, similarity: Float)] = []
        for object in taught {
            let s = object.similarity(to: query)
            if Double(s) >= config.taughtThreshold { matches.append((object: object, similarity: s)) }
        }
        matches.sort { $0.similarity > $1.similarity }
        return matches.prefix(limit).map { taughtGuess($0.object, similarity: Double($0.similarity)) }
    }

    private func taughtGuess(_ object: TaughtObject, similarity: Double) -> ObjectGuess {
        // Cosinus [seuil, 1] → score [0,55 ; 1].
        let thr = config.taughtThreshold
        let t = thr < 1 ? (similarity - thr) / (1 - thr) : 1
        let score = max(0, min(1, 0.55 + 0.45 * t))
        return ObjectGuess(id: ObjectGuess.taughtPrefix + object.id, name: object.name, article: object.name,
                           category: "Objet appris", usage: nil, score: score, similarity: similarity, source: .taught)
    }

    /// Cosinus bruts, scores ajustés (unités de cosinus), entrées écartées, probabilités softmax.
    private struct Scored {
        var sims: [Float]
        var adjusted: [Float]
        var excluded: [Bool]
        var probabilities: [Double]
        var hint: String?
    }

    private func scored(_ query: [Float], detector: Detection?) -> Scored {
        let sims = text.similarities(to: query)
        let n = usableCount

        // Classe détecteur utilisable comme indice (détection classée seulement).
        var hint: String?
        var sure = false
        if let d = detector, !Self.isProposal(d) {
            hint = Vocabulary.normalizedCOCO(d.label)
            sure = d.score.isFinite && d.score >= config.detectorVeto
        }

        let bonus = Float(config.cocoAgreementBonus)
        let penalty = Float(max(0, config.vetoPenalty))
        var adjusted = [Float](repeating: 0, count: n)
        var excluded = [Bool](repeating: false, count: n)
        var maxValue = -Float.infinity
        for i in 0..<n {
            var a = i < sims.count ? sims[i] : -1
            if !a.isFinite { a = -1 }
            if !rowBias.isEmpty { a += rowBias[i] }
            if let h = hint {
                if let parent = parents[i] {
                    if parent == h {
                        a += bonus
                    } else if sure {
                        excluded[i] = true
                    }
                } else if sure {
                    a -= penalty
                }
            }
            adjusted[i] = a
            if a > maxValue { maxValue = a }
        }

        // Softmax (Double) sur toutes les entrées, écartées comprises (leur masse reste « incertaine »).
        let temperature = config.temperature.isFinite && config.temperature > 0 ? config.temperature : 1
        var probabilities = [Double](repeating: 0, count: n)
        var sum = 0.0
        if maxValue.isFinite {
            for i in 0..<n {
                let e = exp(Double(adjusted[i] - maxValue) * temperature)
                probabilities[i] = e
                sum += e
            }
        }
        if sum > 0, sum.isFinite {
            for i in 0..<n { probabilities[i] = excluded[i] ? 0 : probabilities[i] / sum }
        } else {
            probabilities = [Double](repeating: 0, count: n)
        }
        return Scored(sims: sims, adjusted: adjusted, excluded: excluded, probabilities: probabilities, hint: hint)
    }

    /// Top-k (insertion ; égalité → indice le plus petit d'abord), entrées écartées ignorées.
    private func topIndices(_ adjusted: [Float], excluded: [Bool], limit: Int) -> [Int] {
        var top: [Int] = []
        top.reserveCapacity(limit + 1)
        for i in 0..<adjusted.count where !excluded[i] {
            let v = adjusted[i]
            if top.count == limit, let last = top.last, adjusted[last] >= v { continue }
            var pos = top.count
            while pos > 0 && adjusted[top[pos - 1]] < v { pos -= 1 }
            top.insert(i, at: pos)
            if top.count > limit { top.removeLast() }
        }
        return top
    }

    private func vocabularyGuesses(_ query: [Float], detector: Detection?, limit: Int) -> [ObjectGuess] {
        let s = scored(query, detector: detector)
        let top = topIndices(s.adjusted, excluded: s.excluded, limit: limit)
        guard !top.isEmpty else { return [] }
        var guesses: [ObjectGuess] = top.map { i in
            entryGuess(i, score: s.probabilities[i], similarity: Double(s.sims[i]), source: .vocabulary)
        }

        // 3. Détecteur fiable en désaccord avec un vocabulaire hésitant.
        if let d = detector, let h = s.hint, d.score >= config.detectorTrust, let first = guesses.first,
           first.score < config.vocabularyDoubt {
            let firstParent = top.first.flatMap { parents[$0] }
            if firstParent != h, let di = vocabulary.index(forCOCO: d.label), di < usableCount {
                var g = entryGuess(di, score: max(0, min(1, d.score)), similarity: Double(s.sims[di]),
                                   source: .detector)
                g.parent = h
                guesses.removeAll { $0.id == g.id }
                guesses.insert(g, at: 0)
                if guesses.count > limit { guesses.removeLast(guesses.count - limit) }
            }
        }
        return guesses
    }
}
