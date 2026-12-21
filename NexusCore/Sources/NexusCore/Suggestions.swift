import Foundation

// v0.5 système — suggestions intelligentes, LOCALES et DÉTERMINISTES.
// Règles simples sur des données minimales (noms des objets visibles, gestes des mains, présence de parole,
// applis ouvertes) ; aucune image, aucun texte entendu. L'historique (dernières suggestions, refus) ne vit
// qu'en mémoire vive, borné, et `reset()` le purge (arrêt de la caméra, arrière-plan).
// Discrètes : une seule à la fois, intervalle minimal, délai avant de reproposer, refus mémorisés pour la
// session, désactivables (`isEnabled`).

// MARK: - Entrées

/// Objet visible, tel que la scène le publie (nom affiché, déjà en français).
public struct SuggestionObject: Equatable, Sendable {
    public var id: Int
    public var name: String
    public var category: String?
    public var confidence: Double
    public var box: NRect
    public var isSelected: Bool
    /// Nom pas encore confirmé (« … ») : ignoré par les règles.
    public var isPending: Bool

    public init(id: Int, name: String, category: String? = nil, confidence: Double, box: NRect,
                isSelected: Bool = false, isPending: Bool = false) {
        self.id = id
        self.name = name
        self.category = category
        self.confidence = confidence
        self.box = box
        self.isSelected = isSelected
        self.isPending = isPending
    }
}

/// Main visible : geste stabilisé et point de visée (bout de l'index, ou poignet).
public struct SuggestionHand: Equatable, Sendable {
    public var gesture: HandGesture
    public var point: NPoint

    public init(gesture: HandGesture, point: NPoint) {
        self.gesture = gesture
        self.point = point
    }
}

/// Contexte d'une évaluation (≈ 2 fois par seconde).
public struct SuggestionContext: Equatable, Sendable {
    /// Horloge monotone, secondes.
    public var time: Double
    public var objects: [SuggestionObject]
    public var hands: [SuggestionHand]
    public var hasSelection: Bool
    /// Quelqu'un parle (détection d'activité vocale de l'assistant, lot 2) ; faux si le micro est coupé.
    public var speechDetected: Bool
    /// Applis ouvertes (sous-titres, navigateur…) ou feuille affichée (lire le texte).
    public var openApps: Set<NexusAppID>
    /// Une image réelle est analysée (faux en simulation : rien à lire).
    public var canReadText: Bool
    /// Moment inopportun : feuille ouverte, saisie, apprentissage, calibration, panneau système, message.
    public var isBusy: Bool

    public init(time: Double, objects: [SuggestionObject] = [], hands: [SuggestionHand] = [],
                hasSelection: Bool = false, speechDetected: Bool = false, openApps: Set<NexusAppID> = [],
                canReadText: Bool = true, isBusy: Bool = false) {
        self.time = time
        self.objects = objects
        self.hands = hands
        self.hasSelection = hasSelection
        self.speechDetected = speechDetected
        self.openApps = openApps
        self.canReadText = canReadText
        self.isBusy = isBusy
    }
}

// MARK: - Sorties

public enum SuggestionKind: String, CaseIterable, Sendable, Codable {
    /// Quelqu'un parle → sous-titres.
    case captions
    /// Médicament, emballage, produit → analyse détaillée.
    case analyze
    /// Texte probable (livre, panneau, ticket…) → lire le texte.
    case readText
    /// Main tendue vers un objet sans sélection → astuce de geste.
    case gestureTip
}

public struct Suggestion: Equatable, Sendable, Identifiable {
    public let id: Int
    public let kind: SuggestionKind
    /// « Lire le texte ? »
    public let title: String
    /// « Un livre est visible. »
    public let detail: String
    /// Symbole SF Symbols.
    public let symbol: String
    /// Action proposée ; nil pour une simple astuce.
    public let action: SystemAction?
    /// Libellé du bouton (« Lire »), nil pour une astuce.
    public let actionTitle: String?
    /// Clé de limitation (type + sujet normalisé).
    public let key: String
    public let shownAt: Double
    public let expiresAt: Double
}

/// Réglages de discrétion (valeurs par défaut choisies pour rester rares).
public struct SuggestionPolicy: Equatable, Sendable {
    /// Intervalle minimal entre deux suggestions affichées.
    public var minInterval: Double = 25
    /// Durée d'affichage avant disparition (ignorée).
    public var visibleDuration: Double = 9
    /// Délai avant de reproposer la même chose après qu'elle a été affichée ou ignorée.
    public var repeatCooldown: Double = 240
    /// Délai avant de reproposer le même TYPE après un refus explicite.
    public var dismissCooldown: Double = 900
    /// Délai avant de reproposer la même chose une fois acceptée.
    public var acceptCooldown: Double = 300
    /// Refus d'un même type après lesquels il se tait jusqu'à `reset()`.
    public var maxDismissalsPerKind: Int = 2
    /// Astuces de geste par session.
    public var maxGestureTips: Int = 2
    /// Confiance minimale d'un objet.
    public var minConfidence: Double = 0.5
    /// Durée pendant laquelle la condition doit tenir.
    public var objectStableDuration: Double = 1.5
    public var speechStableDuration: Double = 2.0
    public var handStableDuration: Double = 1.2
    /// Marge autour de la boîte de l'objet pour « main proche » (repère normalisé).
    public var handNearMargin: Double = 0.06
    /// Taille maximale de l'historique de limitation (clés).
    public var maxHistory: Int = 64

    public init() {}
}

// MARK: - Règles

public enum SuggestionRules {
    /// Mots (normalisés, `SystemText.key`) d'objets qui portent du texte à lire.
    public static let textWords: [String] = [
        "livre", "livres", "journal", "magazine", "cahier", "carnet", "brochure", "bande dessinee", "annuaire",
        "affiche", "panneau", "plaque de rue", "ticket", "recu", "facture", "menu", "carte de visite",
        "carte postale", "carte de voeux", "enveloppe", "lettre", "courrier", "document", "feuille", "page",
        "etiquette", "notice", "mode d emploi", "tableau blanc", "ecriteau", "prospectus", "calendrier",
    ]
    /// Mots de médicaments et d'emballages à analyser (texte + prudence).
    public static let analyzeWords: [String] = [
        "medicament", "medicaments", "comprime", "comprimes", "gelule", "gelules", "plaquette", "pilulier",
        "collyre", "inhalateur", "sirop", "pommade", "creme", "seringue", "flacon", "boite", "emballage",
        "paquet", "carton", "conserve", "sachet", "bocal", "tube", "bombe aerosol", "produit", "detergent",
        "lessive", "javel", "insecticide",
    ]
    /// Jamais de lecture ni d'analyse proposée : documents personnels ou de tiers (vie privée).
    public static let sensitiveWords: [String] = [
        "carte d identite", "passeport", "permis", "carte bancaire", "carte de credit", "cheque", "chequier",
        "carte d acces", "carte vitale", "ordonnance", "badge", "personne", "visage",
    ]
    /// Faux positifs évidents des mots ci-dessus.
    public static let excludedWords: [String] = [
        "boite aux lettres", "boite a chapeau", "boite a cigares", "boite d allumettes", "panneau solaire",
        "carton a dessin", "creme glacee", "page de garde",
    ]

    static func matches(_ key: String, _ words: [String]) -> Bool {
        words.contains { SystemText.contains(key, $0) }
    }

    /// Texte de l'objet (nom + catégorie) normalisé.
    static func objectKey(_ o: SuggestionObject) -> String {
        SystemText.key(o.name + " " + (o.category ?? ""))
    }

    public static func isSensitive(_ o: SuggestionObject) -> Bool {
        matches(SystemText.key(o.name), sensitiveWords)
    }

    public static func isTextBearing(_ o: SuggestionObject) -> Bool {
        let k = SystemText.key(o.name)
        return !isSensitive(o) && !matches(k, excludedWords) && matches(k, textWords)
    }

    /// Médicament (nom, ou catégorie « Santé » avec un mot de médicament) ou emballage.
    public static func needsAnalysis(_ o: SuggestionObject) -> Bool {
        let k = SystemText.key(o.name)
        guard !isSensitive(o), !matches(k, excludedWords) else { return false }
        return matches(k, analyzeWords)
    }
}

/// Candidat calculé par les règles (avant stabilité et limitation).
public struct SuggestionCandidate: Equatable, Sendable {
    public var kind: SuggestionKind
    public var key: String
    public var title: String
    public var detail: String
    public var symbol: String
    public var action: SystemAction?
    public var actionTitle: String?
}

// MARK: - Moteur

public struct SuggestionEngine: Sendable {
    public var policy: SuggestionPolicy
    /// Désactivé : plus aucune suggestion, la suggestion visible disparaît.
    public var isEnabled: Bool {
        didSet { if !isEnabled { current = nil; since = [:] } }
    }
    /// Suggestion affichée (au plus une).
    public private(set) var current: Suggestion?

    private var since: [String: Double] = [:]
    private var lastShownAt: Double?
    private var cooldownUntil: [String: Double] = [:]
    private var kindCooldownUntil: [SuggestionKind: Double] = [:]
    private var dismissals: [SuggestionKind: Int] = [:]
    private var tipsShown = 0
    private var nextID = 1

    public init(policy: SuggestionPolicy = SuggestionPolicy(), isEnabled: Bool = true) {
        self.policy = policy
        self.isEnabled = isEnabled
    }

    /// Candidats du contexte, par priorité décroissante (captions > analyze > readText > gestureTip).
    public static func candidates(_ ctx: SuggestionContext, policy: SuggestionPolicy = SuggestionPolicy()) -> [SuggestionCandidate] {
        var out: [SuggestionCandidate] = []

        if ctx.speechDetected && !ctx.openApps.contains(.captions) {
            out.append(SuggestionCandidate(kind: .captions, key: "captions", title: "Afficher les sous-titres ?",
                                           detail: "Quelqu'un parle près de vous.", symbol: "captions.bubble",
                                           action: .openApp(.captions), actionTitle: "Sous-titres"))
        }

        let usable = ctx.objects
            .filter { !$0.isPending && $0.confidence >= policy.minConfidence }
            .sorted { l, r in
                if l.isSelected != r.isSelected { return l.isSelected }
                if l.confidence != r.confidence { return l.confidence > r.confidence }
                return l.id < r.id
            }

        if ctx.canReadText, let o = usable.first(where: SuggestionRules.needsAnalysis) {
            let name = SystemText.key(o.name)
            let action: SystemAction = o.isSelected ? .analyzeSelection : .analyzeObject(o.id)
            out.append(SuggestionCandidate(kind: .analyze, key: "analyze|" + name, title: "Analyser \(Self.withArticle(o.name)) ?",
                                           detail: "Lire l'étiquette et vérifier les précautions.",
                                           symbol: "sparkle.magnifyingglass", action: action, actionTitle: "Analyser"))
        }

        if ctx.canReadText && !ctx.openApps.contains(.readText),
           let o = usable.first(where: { SuggestionRules.isTextBearing($0) && !SuggestionRules.needsAnalysis($0) }) {
            let name = SystemText.key(o.name)
            out.append(SuggestionCandidate(kind: .readText, key: "readText|" + name, title: "Lire le texte ?",
                                           detail: "\(Self.capitalized(Self.withIndefinite(o.name))) est visible.",
                                           symbol: "text.viewfinder", action: .openApp(.readText), actionTitle: "Lire"))
        }

        if !ctx.hasSelection {
            let reaching = ctx.hands.first { hand in
                guard hand.gesture != .pinch && hand.gesture != .fist else { return false }
                return usable.contains { o in
                    o.box.insetBy(dx: -policy.handNearMargin, dy: -policy.handNearMargin).contains(hand.point)
                }
            }
            if let hand = reaching {
                let pointing = hand.gesture == .point
                out.append(SuggestionCandidate(
                    kind: .gestureTip, key: "gestureTip",
                    title: pointing ? "Gardez le doigt pointé" : "Pincez pour sélectionner",
                    detail: pointing ? "Visez l'objet environ 1 s pour le sélectionner."
                                     : "Joignez le pouce et l'index sur l'objet et maintenez ⅓ s.",
                    symbol: pointing ? "hand.point.up.left" : "hand.pinch", action: nil, actionTitle: nil))
            }
        }
        return out
    }

    /// Évalue le contexte ; renvoie la suggestion à afficher (la même tant qu'elle n'a pas expiré).
    @discardableResult
    public mutating func update(_ ctx: SuggestionContext) -> Suggestion? {
        let now = ctx.time
        guard isEnabled else {
            current = nil
            return nil
        }

        // 1. Suggestion visible : expirée, devenue inutile ou moment inopportun → elle disparaît.
        if let shown = current {
            let satisfied: Bool
            switch shown.kind {
            case .captions: satisfied = ctx.openApps.contains(.captions)
            case .readText: satisfied = ctx.openApps.contains(.readText)
            case .analyze: satisfied = false
            case .gestureTip: satisfied = ctx.hasSelection
            }
            if satisfied {
                cooldownUntil[shown.key] = now + policy.acceptCooldown
                current = nil
                trimHistory()
            } else if now >= shown.expiresAt || ctx.isBusy {
                cooldownUntil[shown.key] = now + policy.repeatCooldown
                current = nil
                trimHistory()
            } else {
                return shown
            }
        }

        // 2. Conditions qui tiennent dans la durée.
        let candidates = Self.candidates(ctx, policy: policy)
        let keys = Set(candidates.map(\.key))
        since = since.filter { keys.contains($0.key) }
        for c in candidates where since[c.key] == nil {
            since[c.key] = now
        }
        if ctx.isBusy { return nil }
        if let last = lastShownAt, now - last < policy.minInterval { return nil }

        for c in candidates {
            guard let start = since[c.key], now - start >= stableDuration(c.kind) else { continue }
            if let until = cooldownUntil[c.key], now < until { continue }
            if let until = kindCooldownUntil[c.kind], now < until { continue }
            if (dismissals[c.kind] ?? 0) >= policy.maxDismissalsPerKind { continue }
            if c.kind == .gestureTip && tipsShown >= policy.maxGestureTips { continue }
            let s = Suggestion(id: nextID, kind: c.kind, title: c.title, detail: c.detail, symbol: c.symbol,
                               action: c.action, actionTitle: c.actionTitle, key: c.key,
                               shownAt: now, expiresAt: now + policy.visibleDuration)
            nextID += 1
            if c.kind == .gestureTip { tipsShown += 1 }
            lastShownAt = now
            current = s
            since[c.key] = nil
            return s
        }
        return nil
    }

    /// L'utilisateur ferme la suggestion : ce type se tait longtemps ; après `maxDismissalsPerKind` refus,
    /// jusqu'à `reset()`.
    public mutating func dismiss(at time: Double) {
        guard let shown = current else { return }
        dismissals[shown.kind, default: 0] += 1
        kindCooldownUntil[shown.kind] = time + policy.dismissCooldown
        cooldownUntil[shown.key] = time + policy.dismissCooldown
        current = nil
        trimHistory()
    }

    /// L'utilisateur accepte : renvoie l'action à exécuter (nil pour une astuce).
    public mutating func accept(at time: Double) -> SystemAction? {
        guard let shown = current else { return nil }
        cooldownUntil[shown.key] = time + policy.acceptCooldown
        current = nil
        trimHistory()
        return shown.action
    }

    /// Purge complète de l'historique en mémoire (arrêt, arrière-plan). Le réglage `isEnabled` est conservé.
    public mutating func reset() {
        current = nil
        since = [:]
        lastShownAt = nil
        cooldownUntil = [:]
        kindCooldownUntil = [:]
        dismissals = [:]
        tipsShown = 0
    }

    /// Nombre de clés gardées en mémoire (tests : l'historique reste borné).
    public var historyCount: Int { cooldownUntil.count + since.count }

    private func stableDuration(_ kind: SuggestionKind) -> Double {
        switch kind {
        case .captions: return policy.speechStableDuration
        case .gestureTip: return policy.handStableDuration
        case .analyze, .readText: return policy.objectStableDuration
        }
    }

    private mutating func trimHistory() {
        guard cooldownUntil.count > policy.maxHistory else { return }
        // Garde les délais les plus lointains (les plus récents).
        let kept = cooldownUntil.sorted { $0.value > $1.value }.prefix(policy.maxHistory)
        cooldownUntil = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    // MARK: Textes

    static func capitalized(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }

    /// « l'objet » pour un nom générique, sinon « le / la » simple selon la dernière lettre (repli prudent).
    static func withArticle(_ name: String) -> String {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return "l'objet" }
        let lower = n.lowercased()
        if let first = lower.unicodeScalars.first, "aeiouyhàâéèêîïôûœ".unicodeScalars.contains(first) {
            return "l'" + lower
        }
        return (Self.isFeminine(lower) ? "la " : "le ") + lower
    }

    /// « un livre », « une affiche ».
    static func withIndefinite(_ name: String) -> String {
        let lower = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !lower.isEmpty else { return "un objet" }
        return (Self.isFeminine(lower) ? "une " : "un ") + lower
    }

    /// Heuristique de genre (premier mot, normalisé) : suffisante pour un libellé court, jamais pour une action.
    static func isFeminine(_ name: String) -> Bool {
        let head = SystemText.key(name).split(separator: " ").first.map(String.init) ?? ""
        let masculine: Set<String> = ["livre", "magazine", "journal", "ticket", "menu", "panneau", "carnet",
                                      "cahier", "document", "courrier", "calendrier", "tableau", "flacon",
                                      "tube", "paquet", "carton", "sachet", "bocal", "pilulier", "collyre",
                                      "sirop", "inhalateur", "comprime", "medicament", "emballage", "produit",
                                      "prospectus", "ecriteau", "recu"]
        let feminine: Set<String> = ["affiche", "boite", "lettre", "feuille", "page", "etiquette", "notice",
                                     "plaquette", "pommade", "creme", "seringue", "conserve", "brochure", "bande",
                                     "carte", "enveloppe", "facture", "plaque", "bombe", "lessive", "gelule"]
        if masculine.contains(head) { return false }
        if feminine.contains(head) { return true }
        return head.hasSuffix("tion") || head.hasSuffix("ette") || head.hasSuffix("elle")
    }
}
