import Foundation

// MARK: - Seuils de décision

/// Seuils de la décision hiérarchique (probabilités ou masses moyennes, dans [0,1]). Les valeurs par défaut
/// conviennent au vocabulaire v2 (softmax non calibrée) ; le vocabulaire v3 fournit des seuils calibrés
/// (`meta.json` → `calibration`), copiés dans `OpenVocabConfig.thresholds` puis transmis par chaque vue.
public struct RecognitionThresholds: Equatable, Sendable {
    /// Nom précis affiché si sa probabilité moyenne atteint ce seuil.
    public var precise: Double = 0.40
    /// Sinon, nom de la famille COCO (« tasse » pour mug / verre à shot / tasse à thé) si sa masse l'atteint.
    public var family: Double = 0.50
    /// Sinon, « objet » + catégorie générale (« Cuisine et vaisselle ») si sa masse l'atteint.
    public var category: Double = 0.55
    /// Score minimal pour passer de « provisoire » à « confirmé ».
    public var confirm: Double = 0.50
    /// Score moyen minimal d'un objet appris (scores d'objet appris : 0,55…1 quand il est reconnu).
    public var taught: Double = 0.55
    /// Exigence supplémentaire pour un nom précis « enfant » quand le détecteur est très sûr de la classe parente
    /// (ex. détecteur sûr de « cup » : « verre à shot » doit dépasser `precise` + 0,15, sinon on dit « tasse »).
    public var detectorChildMargin: Double = 0.15

    public init() {}

    /// Seuils bornés à [0,02 ; 0,98] (valeurs lues dans un fichier).
    public func clamped() -> RecognitionThresholds {
        func c(_ v: Double, _ fallback: Double) -> Double { v.isFinite ? min(max(v, 0.02), 0.98) : fallback }
        let d = RecognitionThresholds()
        var t = self
        t.precise = c(precise, d.precise)
        t.family = c(family, d.family)
        t.category = c(category, d.category)
        t.confirm = c(confirm, d.confirm)
        t.taught = c(taught, d.taught)
        t.detectorChildMargin = detectorChildMargin.isFinite ? min(max(detectorChildMargin, 0), 0.5) : d.detectorChildMargin
        return t
    }
}

// MARK: - Vue d'un recadrage

/// Ce qu'un recadrage apporte (produit par `OpenVocabClassifier.view`). Scores = probabilités (entrées),
/// masses (familles, catégories), scores d'objets appris, score du détecteur.
public struct RecognitionView: Equatable, Sendable {
    /// Meilleures entrées du vocabulaire (score = probabilité).
    public var entries: [ObjectGuess] = []
    /// Entrées parentes COCO (« tasse ») ; score = masse de toute la famille.
    public var families: [ObjectGuess] = []
    /// Masse de probabilité par catégorie du vocabulaire.
    public var categories: [String: Double] = [:]
    /// Objets appris reconnus (score 0,55…1).
    public var taught: [ObjectGuess] = []
    /// Hypothèse du détecteur (détection classée seulement), score = score du détecteur.
    public var detector: ObjectGuess?
    /// Classe COCO normalisée du détecteur.
    public var detectorParent: String?
    /// Détecteur « très sûr » (≥ `OpenVocabConfig.detectorVeto`).
    public var detectorSure: Bool = false
    /// Qualité de la vue (`ViewQuality.weight`), 0…2.
    public var weight: Double
    /// Seuils du classifieur (calibrés si le vocabulaire en fournit).
    public var thresholds: RecognitionThresholds?

    public init(weight: Double = 1) {
        self.weight = weight
    }
}

// MARK: - Décision

/// État de la reconnaissance d'un objet suivi.
public enum RecognitionState: String, Codable, Sendable {
    /// Aucune vue.
    case empty
    /// Proposition affichée tout de suite, susceptible de changer (l'interface la marque « … »).
    case provisional
    /// Décision ferme : ne change que sur une évidence nettement meilleure et répétée.
    case confirmed
}

/// Niveau de précision du nom affiché (du plus précis au moins précis).
public enum RecognitionLevel: Int, Codable, Sendable, Comparable {
    case taught = 0
    case precise = 1
    case family = 2
    case detector = 3
    case category = 4
    case unknown = 5

    public static func < (a: RecognitionLevel, b: RecognitionLevel) -> Bool { a.rawValue < b.rawValue }
}

/// Nom retenu pour l'affichage.
public struct RecognitionDecision: Equatable, Sendable {
    /// Hypothèse affichée ; `score` = probabilité / masse moyenne courante. « objet » si abstention.
    public var guess: ObjectGuess
    public var level: RecognitionLevel
    /// Clé stable (« e:mug », « f:cup », « c:Cuisine et vaisselle », « t:taught:… », « d:cup », « u »).
    public var key: String
}

/// Réglages de l'accumulation.
public struct EvidenceConfig: Equatable, Sendable {
    /// Oubli par nouvelle vue (0,85 : une vue d'il y a 10 recadrages pèse ~20 %).
    public var decay: Double = 0.85
    /// Poids cumulé minimal pour confirmer (≈ 2 bonnes vues).
    public var minConfirmWeight: Double = 1.6
    /// Une seule vue très nette suffit à confirmer un nom précis au-dessus de ce score…
    public var instantConfirmScore: Double = 0.85
    /// … si cette vue pèse au moins autant.
    public var instantConfirmWeight: Double = 0.8
    /// Nombre de mises à jour consécutives donnant la même décision pour confirmer ou changer.
    public var stableUpdates: Int = 2
    /// Avance de score demandée pour remplacer un nom confirmé de même niveau ou plus précis.
    public var switchMargin: Double = 0.12
    /// Sous ce score, le nom confirmé est abandonné (retour à « provisoire »).
    public var dropScore: Double = 0.22
    /// Autres noms proposés.
    public var maxAlternatives: Int = 4

    public init() {}
}

// MARK: - Accumulation d'évidence

/// Accumule les vues d'un même objet (plusieurs images, angles, recadrages serré / large) et décide du nom.
///
/// - Chaque vue est pondérée (`RecognitionView.weight` : taille, bord, mouvement, recadrage large) ; les anciennes
///   vues s'effacent (`decay`). Scores affichés = moyennes pondérées des probabilités (ou masses).
/// - **Décision hiérarchique** : objet appris → nom précis (≥ `precise`, plus exigeant pour un « enfant » quand le
///   détecteur est sûr du parent) → famille COCO (≥ `family`, la famille du détecteur sûr d'abord) → détecteur
///   très sûr → « objet » + catégorie (≥ `category`) → « objet ». Jamais un faux nom précis faute de mieux.
/// - **Provisoire puis confirmé** : la première vue donne tout de suite une proposition ; la confirmation exige un
///   score ≥ `confirm` et `stableUpdates` décisions identiques avec un poids cumulé ≥ `minConfirmWeight` (ou une
///   seule vue nette ≥ `instantConfirmScore`). Un nom confirmé ne change que si une autre décision est stable ET
///   plus précise ou meilleure de `switchMargin` ; il tombe sous `dropScore` → retour à provisoire.
///
/// API compatible avec l'ancien `GuessVotes` de l'app (`isEmpty`, `add(_ guesses:)`, `ranked`, `top`).
public struct RecognitionEvidence: Equatable, Sendable {
    public var config: EvidenceConfig
    public var thresholds: RecognitionThresholds
    public private(set) var state: RecognitionState = .empty
    public private(set) var viewCount = 0
    /// Poids cumulé (avec oubli).
    public private(set) var totalWeight = 0.0
    /// Nom retenu (stable) ; nil sans vue.
    public private(set) var decision: RecognitionDecision?

    private struct Slot: Equatable, Sendable {
        var sum: Double
        var guess: ObjectGuess
    }

    private var entrySlots: [String: Slot] = [:]
    private var familySlots: [String: Slot] = [:]
    private var taughtSlots: [String: Slot] = [:]
    private var categorySums: [String: Double] = [:]
    private var detectorSlot: Slot?
    private var detectorParent: String?
    private var detectorSure = false
    private var lastWeight = 0.0
    private var recent: [String] = []
    private let followsViewThresholds: Bool

    static let maxEntries = 32
    static let maxFamilies = 12
    static let maxTaught = 8

    /// `thresholds` nil : seuils de la dernière vue (ceux du classifieur, calibrés si possible).
    public init(thresholds: RecognitionThresholds? = nil, config: EvidenceConfig = .init()) {
        self.config = config
        self.thresholds = thresholds ?? RecognitionThresholds()
        self.followsViewThresholds = thresholds == nil
    }

    public var isEmpty: Bool { viewCount == 0 }
    public var isConfirmed: Bool { state == .confirmed }
    public var level: RecognitionLevel? { decision?.level }

    /// Hypothèse affichée (score courant).
    public var top: ObjectGuess? { decision?.guess }

    /// Autres noms précis possibles (score moyen décroissant), sans le nom affiché.
    public var alternatives: [ObjectGuess] {
        let shownID = decision?.guess.id
        var out: [ObjectGuess] = []
        let taught = taughtSlots.values.sorted { $0.sum > $1.sum }
        let entries = entrySlots.values.sorted { a, b in a.sum != b.sum ? a.sum > b.sum : a.guess.id < b.guess.id }
        let limit = max(0, config.maxAlternatives)
        for s in taught + entries where s.guess.id != shownID && !out.contains(where: { $0.id == s.guess.id }) {
            // Limite testée avant l'ajout (maxAlternatives = 0 : aucune alternative).
            guard out.count < limit else { break }
            var g = s.guess
            g.score = mean(s.sum)
            out.append(g)
        }
        return out
    }

    /// [nom affiché] + alternatives (compatibilité `GuessVotes.ranked`).
    public var ranked: [ObjectGuess] {
        guard let d = decision else { return [] }
        return [d.guess] + alternatives
    }

    /// Probabilité moyenne courante d'une entrée du vocabulaire (0 si jamais vue).
    public func score(ofEntry id: String) -> Double {
        entrySlots[id].map { mean($0.sum) } ?? 0
    }

    // MARK: Ajout

    /// Ajoute une vue. Ignorée si son poids est nul ou si elle n'apporte rien.
    public mutating func add(_ view: RecognitionView) {
        let w = view.weight.isFinite ? min(max(view.weight, 0), 2) : 0
        guard w > 0 else { return }
        guard !view.entries.isEmpty || !view.taught.isEmpty || !view.families.isEmpty || view.detector != nil else {
            return
        }
        if followsViewThresholds, let t = view.thresholds { thresholds = t }
        let k = config.decay.isFinite ? min(max(config.decay, 0), 1) : 0.85
        for key in Array(entrySlots.keys) { entrySlots[key]?.sum *= k }
        for key in Array(familySlots.keys) { familySlots[key]?.sum *= k }
        for key in Array(taughtSlots.keys) { taughtSlots[key]?.sum *= k }
        for key in Array(categorySums.keys) { categorySums[key]? *= k }
        detectorSlot?.sum *= k
        totalWeight = totalWeight * k + w

        for g in view.entries { Self.accumulate(&entrySlots, key: g.id, guess: g, weight: w) }
        for g in view.families { Self.accumulate(&familySlots, key: g.parent ?? g.id, guess: g, weight: w) }
        for g in view.taught { Self.accumulate(&taughtSlots, key: g.id, guess: g, weight: w) }
        for (c, m) in view.categories where m.isFinite && m > 0 {
            categorySums[c, default: 0] += w * min(m, 1)
        }
        if let d = view.detector, d.score.isFinite {
            if var slot = detectorSlot, slot.guess.id == d.id {
                slot.sum += w * Self.unit(d.score)
                slot.guess = d
                detectorSlot = slot
            } else {
                detectorSlot = Slot(sum: w * Self.unit(d.score), guess: d)
            }
        }
        detectorParent = view.detectorParent
        detectorSure = view.detectorSure && view.detectorParent != nil
        lastWeight = w
        viewCount += 1
        prune()
        update()
    }

    /// Compatibilité avec l'ancien vote : liste d'hypothèses (classify) vue comme une vue de poids `weight`.
    /// Les hypothèses `.taught` vont aux objets appris, `.detector` au détecteur, les autres aux entrées ;
    /// familles et catégories sont estimées depuis `parent` / `category` des hypothèses présentes.
    public mutating func add(_ guesses: [ObjectGuess], weight: Double = 1) {
        var v = RecognitionView(weight: weight)
        var family: [String: Double] = [:]
        var categories: [String: Double] = [:]
        for g in guesses where g.score.isFinite {
            switch g.source {
            case .taught:
                v.taught.append(g)
            case .detector:
                if v.detector == nil {
                    v.detector = g
                    if !g.isPerson && g.id != "object" {
                        v.detectorParent = g.parent
                        v.detectorSure = g.parent != nil && g.score >= OpenVocabConfig().detectorVeto
                    }
                }
            case .vocabulary, .demo:
                v.entries.append(g)
                if let p = g.parent { family[p, default: 0] += g.score }
                if let c = g.category { categories[c, default: 0] += g.score }
            }
        }
        for (p, mass) in family.sorted(by: { $0.key < $1.key }) {
            guard var payload = guesses.first(where: { $0.id == p && $0.source != .taught }) else { continue }
            payload.score = min(1, mass)
            payload.parent = p
            v.families.append(payload)
        }
        v.categories = categories
        add(v)
    }

    // MARK: Détails

    private static func unit(_ x: Double) -> Double { x.isFinite ? min(max(x, 0), 1) : 0 }

    private static func accumulate(_ table: inout [String: Slot], key: String, guess: ObjectGuess, weight: Double) {
        guard guess.score.isFinite else { return }
        let value = weight * unit(guess.score)
        if var slot = table[key] {
            slot.sum += value
            slot.guess = guess
            table[key] = slot
        } else {
            table[key] = Slot(sum: value, guess: guess)
        }
    }

    private func mean(_ sum: Double) -> Double {
        totalWeight > 0 ? min(1, max(0, sum / totalWeight)) : 0
    }

    private mutating func prune() {
        func keep(_ table: inout [String: Slot], _ n: Int) {
            guard table.count > n else { return }
            let kept = table.sorted { a, b in a.value.sum != b.value.sum ? a.value.sum > b.value.sum : a.key < b.key }
                .prefix(n)
            var t: [String: Slot] = [:]
            for (k, v) in kept { t[k] = v }
            table = t
        }
        keep(&entrySlots, Self.maxEntries)
        keep(&familySlots, Self.maxFamilies)
        keep(&taughtSlots, Self.maxTaught)
        entrySlots = entrySlots.filter { $0.value.sum > 1e-6 }
        familySlots = familySlots.filter { $0.value.sum > 1e-6 }
        taughtSlots = taughtSlots.filter { $0.value.sum > 1e-6 }
    }

    private static func best(_ table: [String: Slot]) -> (key: String, slot: Slot)? {
        var out: (key: String, slot: Slot)?
        for (k, s) in table {
            if let o = out {
                if s.sum > o.slot.sum || (s.sum == o.slot.sum && k < o.key) { out = (key: k, slot: s) }
            } else {
                out = (key: k, slot: s)
            }
        }
        return out
    }

    private func withScore(_ g: ObjectGuess, _ score: Double) -> ObjectGuess {
        var out = g
        out.score = score
        return out
    }

    /// Décision que l'évidence actuelle donnerait, sans hystérésis.
    func candidate() -> RecognitionDecision? {
        guard viewCount > 0 else { return nil }
        let th = thresholds
        if let t = Self.best(taughtSlots), mean(t.slot.sum) >= th.taught {
            return RecognitionDecision(guess: withScore(t.slot.guess, mean(t.slot.sum)), level: .taught,
                                       key: "t:" + t.key)
        }
        let topEntry = Self.best(entrySlots)
        if let e = topEntry {
            var need = th.precise
            if detectorSure, let dp = detectorParent, e.slot.guess.parent == dp {
                let parentEntryID = familySlots[dp]?.guess.id ?? dp
                if e.slot.guess.id != parentEntryID { need += th.detectorChildMargin }
            }
            let m = mean(e.slot.sum)
            if m >= need {
                return RecognitionDecision(guess: withScore(e.slot.guess, m), level: .precise, key: "e:" + e.key)
            }
        }
        if detectorSure, let dp = detectorParent, let f = familySlots[dp], mean(f.sum) >= th.family {
            return RecognitionDecision(guess: withScore(f.guess, mean(f.sum)), level: .family, key: "f:" + dp)
        }
        if let f = Self.best(familySlots), mean(f.slot.sum) >= th.family {
            return RecognitionDecision(guess: withScore(f.slot.guess, mean(f.slot.sum)), level: .family,
                                       key: "f:" + f.key)
        }
        // Détecteur très sûr (ou seul indice, ex. vecteur inutilisable, personne) : son nom plutôt que « objet ».
        if let d = detectorSlot, detectorSure || topEntry == nil, d.guess.id != "object" {
            return RecognitionDecision(guess: withScore(d.guess, Self.unit(d.guess.score)), level: .detector,
                                       key: "d:" + d.guess.id)
        }
        var bestCategory: (name: String, sum: Double)?
        for (c, s) in categorySums {
            if let b = bestCategory, !(s > b.sum || (s == b.sum && c < b.name)) { continue }
            bestCategory = (name: c, sum: s)
        }
        if let c = bestCategory, mean(c.sum) >= th.category {
            let g = ObjectGuess(id: "category:" + c.name, name: "objet", article: "un objet", category: c.name,
                                usage: nil, score: mean(c.sum), similarity: 0, source: .vocabulary)
            return RecognitionDecision(guess: g, level: .category, key: "c:" + c.name)
        }
        let s = topEntry.map { mean($0.slot.sum) } ?? 0
        let g = ObjectGuess(id: "object", name: "objet", article: "un objet", category: nil, usage: nil,
                            score: s, similarity: 0, source: topEntry == nil ? .detector : .vocabulary)
        return RecognitionDecision(guess: g, level: .unknown, key: "u")
    }

    /// Score courant de la décision affichée (pour l'hystérésis).
    private func currentScore(_ d: RecognitionDecision) -> Double {
        let body = String(d.key.dropFirst(2))
        switch d.level {
        case .taught: return taughtSlots[body].map { mean($0.sum) } ?? 0
        case .precise: return entrySlots[body].map { mean($0.sum) } ?? 0
        case .family: return familySlots[body].map { mean($0.sum) } ?? 0
        case .detector:
            guard let slot = detectorSlot, slot.guess.id == body else { return 0 }
            return Self.unit(slot.guess.score)
        case .category: return categorySums[body].map { mean($0) } ?? 0
        case .unknown: return 0
        }
    }

    private func isStable(_ key: String) -> Bool {
        let n = max(1, config.stableUpdates)
        guard recent.count >= n else { return false }
        return recent.suffix(n).allSatisfy { $0 == key }
    }

    private func canConfirm(_ c: RecognitionDecision) -> Bool {
        guard c.level != .unknown, c.guess.score >= thresholds.confirm else { return false }
        if (c.level == .precise || c.level == .taught) && c.guess.score >= config.instantConfirmScore
            && lastWeight >= config.instantConfirmWeight {
            return true
        }
        if c.level == .detector { return isStable(c.key) }
        return totalWeight >= config.minConfirmWeight && isStable(c.key)
    }

    private mutating func update() {
        guard let cand = candidate() else { return }
        recent.append(cand.key)
        if recent.count > 8 { recent.removeFirst(recent.count - 8) }
        guard state == .confirmed, let shown = decision else {
            decision = cand
            state = canConfirm(cand) ? .confirmed : .provisional
            return
        }
        if cand.key == shown.key {
            decision = cand
            return
        }
        let shownScore = currentScore(shown)
        if shownScore < config.dropScore {
            decision = cand
            state = canConfirm(cand) ? .confirmed : .provisional
        } else if cand.level != .unknown && isStable(cand.key)
                    && (cand.level < shown.level || cand.guess.score >= shownScore + config.switchMargin) {
            decision = cand
        } else {
            var kept = shown
            kept.guess.score = shownScore
            decision = kept
        }
    }
}

// MARK: - Qualité d'une vue

/// Poids d'un recadrage dans l'accumulation : petits objets, objets coupés par le bord, images bougées et
/// recadrages larges comptent moins (mesures LVIS : top-1 ≈ 24 % sous 64 px contre ≈ 49 % au-dessus).
public enum ViewQuality {
    /// Facteur du recadrage large (contexte utile mais objet plus petit dans l'image).
    public static let wideCropFactor = 0.7

    /// `box` normalisée ; `imageSize` en pixels (nil : côté supposé de 1000 px) ; `motion` 0 (immobile) … 1 (rapide).
    public static func weight(box: NRect, imageSize: NSize? = nil, motion: Double = 0, wide: Bool = false) -> Double {
        let b = box.clampedToUnit()
        let w = b.maxX - b.minX, h = b.maxY - b.minY
        guard w > 0, h > 0 else { return 0 }
        let iw = (imageSize?.width ?? 0) > 0 ? imageSize!.width : 1000
        let ih = (imageSize?.height ?? 0) > 0 ? imageSize!.height : 1000
        let side = max(w * iw, h * ih)
        var q = min(max((side - 24) / (112 - 24), 0.15), 1)
        let edge = 0.005
        if b.minX < edge || b.minY < edge || b.maxX > 1 - edge || b.maxY > 1 - edge { q *= 0.7 }
        let m = motion.isFinite ? min(max(motion, 0), 1) : 0
        q *= 1 - 0.6 * m
        if wide { q *= wideCropFactor }
        return min(max(q, 0.05), 1)
    }

    /// Mouvement 0…1 entre deux boîtes successives d'une piste : déplacement du centre rapporté à la taille de
    /// la boîte, par seconde (2 tailles / s = 1). 0 sans boîte précédente ou durée nulle.
    public static func motion(previous: NRect?, current: NRect, dt: Double) -> Double {
        guard let p = previous, dt > 1e-3, dt.isFinite else { return 0 }
        let size = max(current.maxX - current.minX, current.maxY - current.minY, 1e-3)
        let v = p.center.distance(to: current.center) / size / dt
        return v.isFinite ? min(max(v / 2, 0), 1) : 0
    }
}

// MARK: - Planification des recadrages à encoder

/// Recadrage demandé à l'encodeur.
public enum CropKind: String, Codable, Sendable {
    /// Recadrage de l'app (boîte × 1,15).
    case tight
    /// Boîte agrandie × `EmbeddingScheduler.wideScale` (contexte) pour lever l'ambiguïté au début.
    case wide
}

public struct CropRequest: Equatable, Sendable {
    public var key: Int
    public var box: NRect
    public var kind: CropKind

    public init(key: Int, box: NRect, kind: CropKind) {
        self.key = key
        self.box = box
        self.kind = kind
    }
}

/// Un objet candidat à l'encodage.
public struct CropCandidate: Equatable, Sendable {
    public enum Role: Int, Sendable {
        /// La cible sélectionnée (ou l'objet en cours d'apprentissage).
        case selection = 0
        /// Candidat pour retrouver la cible perdue.
        case reidentification = 1
        /// Autre piste visible.
        case track = 2
    }

    public var key: Int
    public var box: NRect
    public var role: Role
    public var state: RecognitionState
    public var views: Int
    /// Heure du dernier vecteur reçu (nil : jamais).
    public var lastEmbeddingAt: Double?
    /// Boîte du dernier vecteur reçu.
    public var lastBox: NRect?
    /// Apprentissage en cours : un vecteur à chaque image.
    public var teaching: Bool

    public init(key: Int, box: NRect, role: Role, state: RecognitionState, views: Int = 0,
                lastEmbeddingAt: Double? = nil, lastBox: NRect? = nil, teaching: Bool = false) {
        self.key = key
        self.box = box
        self.role = role
        self.state = state
        self.views = views
        self.lastEmbeddingAt = lastEmbeddingAt
        self.lastBox = lastBox
        self.teaching = teaching
    }
}

/// Ordre des recadrages : la sélection non confirmée à CHAQUE image (serré, plus large pendant les premières
/// vues), puis les candidats de ré-identification, les pistes jamais vues (plus grandes d'abord), les pistes
/// provisoires (plus anciennes d'abord), enfin les pistes confirmées à rafraîchir (anciennes ou boîte changée).
public struct EmbeddingScheduler: Equatable, Sendable {
    /// Agrandissement du recadrage large (en plus du × 1,15 de l'encodeur).
    public static let wideScale = 1.4
    /// Intervalle de la sélection une fois confirmée.
    public var confirmedSelectionInterval: Double = 0.8
    /// Intervalle minimal des pistes provisoires.
    public var provisionalInterval: Double = 0.15
    /// Rafraîchissement des pistes confirmées.
    public var confirmedRefresh: Double = 2.0
    /// Rafraîchissement anticipé si la boîte a changé (IoU < 0,7).
    public var changedRefresh: Double = 0.4
    /// Recadrage large ajouté tant que la sélection non confirmée a moins de vues que cela.
    /// v0.5 : 6 (au lieu de 3) — le large n'est plus une vue à part mais fusionné avec le serré de la même
    /// image (`OpenVocabClassifier.fusedView`, + 3 points de top-1 mesurés sur LVIS) : une paire = une vue.
    public var wideViews: Int = 6
    /// v0.5 : la sélection confirmée est rafraîchie par une paire serré + large (fusionnée) plutôt qu'un serré seul.
    public var wideOnConfirmedRefresh = true

    public init() {}

    /// Boîte agrandie autour de son centre, bornée à [0,1].
    public static func wideBox(_ box: NRect) -> NRect {
        NRect(center: box.center, width: (box.maxX - box.minX) * wideScale,
              height: (box.maxY - box.minY) * wideScale).clampedToUnit()
    }

    /// Vrai si `requested` (boîte renvoyée avec le vecteur) est un recadrage large de `reference` (boîte de la piste).
    public static func isWide(requested: NRect, reference: NRect) -> Bool {
        let a = max(requested.maxX - requested.minX, requested.maxY - requested.minY)
        let b = max(reference.maxX - reference.minX, reference.maxY - reference.minY)
        guard b > 1e-6 else { return false }
        // Borné par un bord, le recadrage large fait encore ≥ × 1,2 (1,4 − 0,2) : seuil 1,15 et non 1,2,
        // sinon l'arrondi flottant le classerait « serré » (et il écraserait le vecteur serré du cache).
        return a >= b * 1.15
    }

    public func plan(_ candidates: [CropCandidate], now: Double, limit: Int) -> [CropRequest] {
        guard limit > 0 else { return [] }
        var out: [CropRequest] = []
        var used = Set<String>()
        func add(_ c: CropCandidate, _ kind: CropKind) {
            guard out.count < limit else { return }
            let box = kind == .wide ? Self.wideBox(c.box) : c.box.clampedToUnit()
            guard box.maxX - box.minX > 0.004, box.maxY - box.minY > 0.004 else { return }
            let id = "\(c.key)/\(kind.rawValue)"
            guard !used.contains(id) else { return }
            used.insert(id)
            out.append(CropRequest(key: c.key, box: box, kind: kind))
        }
        func age(_ c: CropCandidate) -> Double {
            guard let t = c.lastEmbeddingAt else { return .infinity }
            return now - t
        }

        for c in candidates where c.role == .selection {
            let urgent = c.teaching || c.state != .confirmed
            let interval = urgent ? 0 : confirmedSelectionInterval
            guard age(c) >= interval else { continue }
            add(c, .tight)
            if !c.teaching && ((c.state != .confirmed && c.views < wideViews)
                               || (c.state == .confirmed && wideOnConfirmedRefresh)) {
                add(c, .wide)
            }
        }
        for c in candidates where c.role == .reidentification { add(c, .tight) }

        let tracks = candidates.filter { $0.role == .track }
        let fresh = tracks.filter { $0.lastEmbeddingAt == nil || $0.state == .empty }
            .sorted { $0.box.area > $1.box.area }
        for c in fresh { add(c, .tight) }
        let provisional = tracks.filter { $0.lastEmbeddingAt != nil && $0.state == .provisional && age($0) >= provisionalInterval }
            .sorted { age($0) > age($1) }
        for c in provisional { add(c, .tight) }
        let stale = tracks.filter { c in
            guard c.lastEmbeddingAt != nil, c.state == .confirmed else { return false }
            let a = age(c)
            if a >= confirmedRefresh { return true }
            if a >= changedRefresh, let last = c.lastBox, last.iou(c.box) < 0.7 { return true }
            return false
        }.sorted { age($0) > age($1) }
        for c in stale { add(c, .tight) }
        return out
    }
}
