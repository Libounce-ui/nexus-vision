import Foundation

/// Ce que l'application sait de l'objet sélectionné au moment de la question.
public struct SelectionContext: Equatable, Sendable {
    public var selectionID: Int
    /// Trié par confiance décroissante, vide si pas encore classé.
    public var labels: [LabelScore]
    /// `false` si la piste est perdue.
    public var isTracking: Bool
    /// v0.3 — hypothèse fusionnée (vocabulaire ouvert, objet appris ou détecteur). Prioritaire sur `labels`.
    public var guess: ObjectGuess?
    /// v0.3 — autres noms possibles (avec article de préférence, ex. « une tasse »), cités quand la confiance de
    /// `guess` est basse (< 0,5). 0 à 3 éléments utiles.
    public var alternatives: [String]

    public init(selectionID: Int, labels: [LabelScore], isTracking: Bool, guess: ObjectGuess? = nil,
                alternatives: [String] = []) {
        self.selectionID = selectionID
        self.labels = labels
        self.isTracking = isTracking
        self.guess = guess
        self.alternatives = alternatives
    }
}

/// Résumé de la scène courante (aucune image, aucune identité).
public struct SceneSummary: Equatable, Sendable {
    public var handCount: Int
    public var gestures: [HandGesture]
    public var motion: MotionLevel
    public var contextCount: Int

    public init(handCount: Int, gestures: [HandGesture], motion: MotionLevel, contextCount: Int) {
        self.handCount = handCount
        self.gestures = gestures
        self.motion = motion
        self.contextCount = contextCount
    }
}

/// Effet demandé à l'appelant : l'assistant ne touche jamais lui-même au minuteur ni à la caméra.
public enum AssistantEffect: Equatable, Sendable {
    case none, startTimer(seconds: Double), cancelTimer, clearSelection, pauseAnalysis, resumeAnalysis
}

public struct AssistantReply: Equatable, Sendable {
    public var text: String
    public var effect: AssistantEffect

    public init(text: String, effect: AssistantEffect = .none) {
        self.text = text
        self.effect = effect
    }
}

/// Assistant à règles : réponses françaises courtes pour le HUD, effets déterministes.
///
/// Classe non thread-safe (état : confirmation en attente) ; à utiliser depuis le main actor.
public final class Assistant {
    public let parser: CommandParser
    public let knowledge: KnowledgeBase

    /// Délai au-delà duquel une demande de remplacement de minuteur est oubliée.
    public var confirmationTimeout: Double = 30
    /// Deux demandes identiques dans cet intervalle sont considérées comme un double envoi.
    public var duplicateWindow: Double = 3
    /// Score à partir duquel une classe du détecteur (nom COCO) est annoncée sans « probablement ».
    public var assertiveConfidence: Double = 0.5
    /// v0.3 — sous ce score, une hypothèse (`SelectionContext.guess`) n'est pas affirmée et l'usage n'est pas donné.
    public var guessMinConfidence: Double = 0.30

    private var pendingTimer: (seconds: Double, askedAt: Double)?

    public init(parser: CommandParser = CommandParser(), knowledge: KnowledgeBase = .shared) {
        self.parser = parser
        self.knowledge = knowledge
    }

    public static let greeting = "Bonjour, je suis Nexus. Touchez ou pincez un objet puis demandez « Qu'est-ce que c'est ? ». Dites « aide » pour la liste des commandes."

    /// Indique si une confirmation (oui / non) est attendue.
    public var isAwaitingConfirmation: Bool { pendingTimer != nil }

    /// Oublie la confirmation en attente.
    public func reset() {
        pendingTimer = nil
    }

    /// Traite une demande texte. Ne modifie pas le minuteur : renvoie un effet que l'appelant exécute.
    /// Si un minuteur est actif et qu'on en demande un autre : demande confirmation (« oui » → effet startTimer).
    public func handle(_ text: String, selection: SelectionContext?, timer: TimerEngine, scene: SceneSummary, now: Double) -> AssistantReply {
        // Confirmation périmée : on l'oublie.
        if let p = pendingTimer, now - p.askedAt > confirmationTimeout || now < p.askedAt {
            pendingTimer = nil
        }

        var command = parser.parse(text)

        // Pendant une confirmation, un « annule » nu veut dire « non, laisse tomber », pas « coupe le minuteur ».
        if pendingTimer != nil, command == .cancelTimer, !mentionsTimer(text) {
            command = .deny
        }

        // Toute autre demande que oui / non / nouveau minuteur abandonne la confirmation.
        switch command {
        case .confirm, .deny, .startTimer:
            break
        default:
            pendingTimer = nil
        }

        switch command {
        case .whatIsIt:
            return AssistantReply(text: whatIsIt(selection))
        case .whatIsItFor:
            return AssistantReply(text: whatIsItFor(selection))
        case .startTimer(let seconds):
            return startTimer(seconds: seconds, timer: timer, now: now)
        case .timerMissingDuration:
            return AssistantReply(text: "Pour combien de temps ? Par exemple : « minuteur de 5 minutes ».")
        case .invalidDuration:
            return AssistantReply(text: "Durée invalide : choisissez entre 1 seconde et 24 heures.")
        case .cancelTimer:
            guard timer.active != nil else {
                return AssistantReply(text: "Aucun minuteur en cours.")
            }
            let text = timer.isFinished(now: now) ? "Minuteur arrêté." : "Minuteur annulé."
            return AssistantReply(text: text, effect: .cancelTimer)
        case .timerStatus:
            return AssistantReply(text: timerStatus(timer, now: now))
        case .confirm:
            guard let p = pendingTimer else {
                return AssistantReply(text: "Il n'y a rien à confirmer.")
            }
            pendingTimer = nil
            return AssistantReply(text: "C'est fait : nouveau minuteur de \(TimerEngine.spokenDuration(p.seconds)).",
                                  effect: .startTimer(seconds: p.seconds))
        case .deny:
            guard pendingTimer != nil else {
                return AssistantReply(text: "D'accord.")
            }
            pendingTimer = nil
            if let r = timer.remaining(now: now), !timer.isFinished(now: now) {
                return AssistantReply(text: "D'accord, je garde le minuteur actuel (\(TimerEngine.format(r)) restantes).")
            }
            return AssistantReply(text: "D'accord, je ne change rien.")
        case .clearSelection:
            let text = selection == nil ? "Il n'y avait pas de sélection." : "Sélection effacée."
            return AssistantReply(text: text, effect: .clearSelection)
        case .pauseAnalysis:
            return AssistantReply(text: "Analyse en pause. Dites « reprends » pour continuer.", effect: .pauseAnalysis)
        case .resumeAnalysis:
            return AssistantReply(text: "Analyse relancée.", effect: .resumeAnalysis)
        case .describeScene:
            return AssistantReply(text: describe(scene, selection: selection))
        case .help:
            return AssistantReply(text: Self.helpText)
        case .unknown(let original):
            return AssistantReply(text: unknownReply(original))
        }
    }

    // MARK: - Objet

    private func whatIsIt(_ selection: SelectionContext?) -> String {
        guard let sel = selection else {
            return "Aucun objet sélectionné. Touchez-le à l'écran ou pincez-le, puis redemandez."
        }
        if let g = sel.guess {
            return whatIsIt(guess: g, selection: sel)
        }
        let decision = decide(sel.labels)
        if !sel.isTracking {
            if case .confident(let top) = decision, !knowledge.isPersonLabel(top.identifier) {
                return "Je l'ai perdu de vue. C'était probablement \(article(top.identifier)) ; sélectionnez-le à nouveau pour vérifier."
            }
            return "J'ai perdu l'objet de vue. Sélectionnez-le à nouveau."
        }
        if sel.labels.isEmpty {
            return "Analyse en cours… Redemandez dans un instant."
        }
        switch decision {
        case .confident(let top):
            // Personne : catégorie seulement, jamais d'identification.
            if knowledge.isPersonLabel(top.identifier) {
                return KnowledgeBase.personReply
            }
            let pct = Self.percent(top.confidence)
            let name = article(top.identifier)
            let verb = name.hasPrefix("des ") ? "Ce sont" : "C'est"     // « Ce sont des skis »
            // Classe du détecteur d'objets (nom COCO) avec un score net : affirmation directe, le pourcentage
            // reste affiché. Sinon (classifieur générique, score moyen) : « probablement ».
            let base: String
            if COCO.isLabel(top.identifier) && top.confidence >= assertiveConfidence {
                base = "\(verb) \(name) (\(pct))."
            } else {
                base = "\(verb) probablement \(name) (\(pct))."
            }
            if let fiche = knowledge.fiche(for: top.identifier) {
                return base + " " + fiche.summary
            }
            return base
        case .uncertain(let candidates):
            let list = candidates.map { "\(article($0.identifier)) (\(Self.percent($0.confidence)))" }
            return "Je ne suis pas sûr : peut-être \(Self.joinedWithOu(list)). Rapprochez-vous ou changez d'angle."
        case .nothing:
            return "Je ne reconnais pas cet objet avec assez de confiance. Rapprochez-vous ou améliorez l'éclairage."
        }
    }

    private func whatIsItFor(_ selection: SelectionContext?) -> String {
        guard let sel = selection else {
            return "Sélectionnez d'abord un objet : touchez-le ou pincez-le."
        }
        if let g = sel.guess {
            return whatIsItFor(guess: g, selection: sel)
        }
        let decision = decide(sel.labels)
        if !sel.isTracking {
            if case .confident(let top) = decision, let fiche = knowledge.fiche(for: top.identifier) {
                return "Je ne le vois plus, mais d'après l'analyse : " + usageSentence(fiche)
            }
            return "J'ai perdu l'objet de vue. Sélectionnez-le à nouveau."
        }
        if sel.labels.isEmpty {
            return "Analyse en cours… Redemandez dans un instant."
        }
        switch decision {
        case .confident(let top):
            if knowledge.isPersonLabel(top.identifier) {
                return KnowledgeBase.personUsageReply
            }
            if let fiche = knowledge.fiche(for: top.identifier) {
                return usageSentence(fiche)
            }
            return "Je pense que c'est \(article(top.identifier)), mais je n'ai pas de fiche pour cette catégorie."
        case .uncertain(let candidates):
            let names = candidates.map { article($0.identifier) }
            return "Je ne suis pas sûr de ce que c'est (peut-être \(Self.joinedWithOu(names))). Je préfère ne pas répondre : rapprochez-vous puis redemandez."
        case .nothing:
            return "Je ne reconnais pas l'objet, donc je ne peux pas dire à quoi il sert."
        }
    }

    // MARK: - Objet (v0.3, hypothèse fusionnée)

    private func isPersonGuess(_ g: ObjectGuess) -> Bool {
        g.isPerson || g.name == "personne" || knowledge.isPersonLabel(g.id)
    }

    /// Nom avec article ; le nom nu si l'article est vide.
    private static func spoken(_ g: ObjectGuess) -> String {
        let a = g.article.trimmingCharacters(in: .whitespaces)
        return a.isEmpty ? g.name : a
    }

    private func alternativesText(_ sel: SelectionContext, excluding g: ObjectGuess) -> String? {
        let alts = sel.alternatives
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != g.name && $0 != g.article }
        guard !alts.isEmpty else { return nil }
        return Self.joinedWithOu(Array(alts.prefix(2)))
    }

    private func whatIsIt(guess g: ObjectGuess, selection sel: SelectionContext) -> String {
        if isPersonGuess(g) { return KnowledgeBase.personReply }
        let name = Self.spoken(g)
        if g.source == .taught {
            if !sel.isTracking {
                return "Je l'ai perdu de vue. C'était \(name) (objet que vous m'avez appris) ; sélectionnez-le à nouveau pour vérifier."
            }
            return "C'est \(name) (objet que vous m'avez appris)."
        }
        let score = g.score.isFinite ? g.score : 0
        if !sel.isTracking {
            if score >= guessMinConfidence {
                return "Je l'ai perdu de vue. C'était probablement \(name) ; sélectionnez-le à nouveau pour vérifier."
            }
            return "J'ai perdu l'objet de vue. Sélectionnez-le à nouveau."
        }
        let pct = Self.percent(score)
        let verb = name.hasPrefix("des ") ? "Ce sont" : "C'est"
        let alts = alternativesText(sel, excluding: g)
        if score < guessMinConfidence {
            var list = "\(name) (\(pct))"
            if let a = alts { list += ", " + a }
            return "Je ne suis pas sûr : peut-être \(list). Rapprochez-vous ou changez d'angle."
        }
        var text: String
        if score >= 0.5 {
            text = "\(verb) \(name) (\(pct))."
        } else {
            text = "\(verb) probablement \(name) (\(pct))."
            if let a = alts { text += " Ou peut-être \(a)." }
        }
        if let c = g.category, !c.isEmpty {
            text += " Catégorie : \(c)."
        }
        return text
    }

    private func whatIsItFor(guess g: ObjectGuess, selection sel: SelectionContext) -> String {
        if isPersonGuess(g) { return KnowledgeBase.personUsageReply }
        let name = Self.spoken(g)
        if g.source == .taught {
            return "C'est \(name), un objet que vous m'avez appris : je n'ai pas de fiche d'usage pour lui."
        }
        let score = g.score.isFinite ? g.score : 0
        let fiche = knowledge.fiche(for: g)
        if !sel.isTracking {
            if score >= guessMinConfidence, let f = fiche {
                return "Je ne le vois plus, mais d'après l'analyse : " + usageSentence(f)
            }
            return "J'ai perdu l'objet de vue. Sélectionnez-le à nouveau."
        }
        if score < guessMinConfidence {
            var names = name
            if let a = alternativesText(sel, excluding: g) { names += ", " + a }
            return "Je ne suis pas sûr de ce que c'est (peut-être \(names)). Je préfère ne pas répondre : rapprochez-vous puis redemandez."
        }
        guard let f = fiche else {
            return "Je pense que c'est \(name), mais je n'ai pas de fiche d'usage pour cet objet."
        }
        if score < 0.5 {
            return "Probablement " + Self.lowercasedFirst(f.withArticle) + " : " + Self.lowercasedFirst(f.usage)
        }
        return usageSentence(f)
    }

    /// « Une tasse : sert à boire… »
    private func usageSentence(_ fiche: ObjectFiche) -> String {
        Self.capitalizedFirst(fiche.withArticle) + " : " + Self.lowercasedFirst(fiche.usage)
    }

    /// Décision après fusion des étiquettes qui désignent la même fiche (« cup » et « mug » → tasse) :
    /// on garde la meilleure confiance du groupe, sans additionner.
    private func decide(_ labels: [LabelScore]) -> ClassificationDecision {
        var best: [String: LabelScore] = [:]
        var order: [String] = []
        for l in labels where l.confidence.isFinite {
            let group = knowledge.key(for: l.identifier) ?? KnowledgeBase.canonical(l.identifier)
            if let existing = best[group] {
                if l.confidence > existing.confidence { best[group] = l }
            } else {
                best[group] = l
                order.append(group)
            }
        }
        let merged = order.compactMap { best[$0] }
        return ClassificationDecision.decide(merged)
    }

    private func article(_ identifier: String) -> String {
        knowledge.frenchNameWithArticle(for: identifier)
    }

    // MARK: - Minuteur

    private func startTimer(seconds: Double, timer: TimerEngine, now: Double) -> AssistantReply {
        let spoken = TimerEngine.spokenDuration(seconds)
        if let active = timer.active, !timer.isFinished(now: now) {
            // Double envoi (même demande répétée aussitôt) : on ne redemande rien.
            if abs(active.duration - seconds) < 0.5 && now - active.startedAt >= 0 && now - active.startedAt < duplicateWindow {
                pendingTimer = nil
                return AssistantReply(text: "Le minuteur de \(spoken) est déjà lancé.")
            }
            pendingTimer = (seconds: seconds, askedAt: now)
            let remaining = TimerEngine.format(timer.remaining(now: now) ?? 0)
            return AssistantReply(text: "Un minuteur tourne déjà (\(remaining) restantes). Le remplacer par un minuteur de \(spoken) ? Répondez oui ou non.")
        }
        pendingTimer = nil
        return AssistantReply(text: "Minuteur de \(spoken) lancé.", effect: .startTimer(seconds: seconds))
    }

    private func timerStatus(_ timer: TimerEngine, now: Double) -> String {
        guard let active = timer.active, let remaining = timer.remaining(now: now) else {
            return "Aucun minuteur en cours."
        }
        if timer.isFinished(now: now) {
            return "Le minuteur est terminé. Dites « stop » pour l'arrêter."
        }
        return "Il reste \(TimerEngine.format(remaining)) sur le minuteur de \(TimerEngine.spokenDuration(active.duration))."
    }

    // MARK: - Scène

    private func describe(_ scene: SceneSummary, selection: SelectionContext?) -> String {
        var parts: [String] = []
        switch scene.handCount {
        case ..<1: parts.append("Je ne vois aucune main.")
        case 1: parts.append("Je vois une main")
        default: parts.append("Je vois \(scene.handCount) mains")
        }
        if scene.handCount >= 1 {
            let gestures = scene.gestures.filter { $0 != .none }.map { $0.frenchLabel.lowercased() }
            if gestures.isEmpty {
                parts[0] += "."
            } else {
                parts[0] += " (geste" + (gestures.count > 1 ? "s" : "") + " : " + gestures.joined(separator: ", ") + ")."
            }
        }
        switch scene.motion {
        case .stable: parts.append("La caméra est stable.")
        case .moving: parts.append("La caméra bouge.")
        case .fast: parts.append("La caméra bouge vite.")
        case .unknown: parts.append("Mouvement de la caméra inconnu.")
        }
        if let sel = selection {
            if !sel.isTracking {
                parts.append("L'objet sélectionné est perdu de vue.")
            } else if let g = sel.guess, !isPersonGuess(g) {
                parts.append("Objet suivi : \(g.name).")
            } else if case .confident(let top) = decide(sel.labels) {
                parts.append("Objet suivi : \(knowledge.frenchName(for: top.identifier)).")
            } else {
                parts.append("Un objet est sélectionné.")
            }
        }
        let n = scene.contextCount
        parts.append("Mémoire courte : \(n) observation" + (n > 1 ? "s" : "") + " sur 5 s, en RAM seulement.")
        return parts.joined(separator: " ")
    }

    // MARK: - Divers

    public static let helpText = """
    Je peux : identifier l'objet touché (« qu'est-ce que c'est ? »), dire à quoi il sert (« à quoi ça sert ? »), \
    lancer, annuler ou consulter un minuteur (« minuteur 5 minutes », « annule », « temps restant »), \
    décrire la scène (« que vois-tu ? »), effacer la sélection (« efface ») et mettre l'analyse en pause (« pause », « reprends »). \
    Tout reste sur l'appareil.
    """

    private func unknownReply(_ original: String) -> String {
        if original.isEmpty {
            return "Je n'ai rien reçu. Dites « aide » pour voir ce que je sais faire."
        }
        let norm = CommandParser.normalize(original)
        if norm.contains("minuteur") && norm.contains("pause") {
            return "Je ne sais pas encore mettre un minuteur en pause. Je peux l'annuler ou en lancer un autre."
        }
        return "Je n'ai pas compris. Je réponds à des commandes simples : dites « aide » pour les voir."
    }

    private func mentionsTimer(_ text: String) -> Bool {
        let words = Set(CommandParser.tokens(CommandParser.normalize(text)))
        return !words.isDisjoint(with: CommandParser.timerWords)
    }

    static func percent(_ confidence: Double) -> String {
        let p = Int((max(0, min(1, confidence)) * 100).rounded())
        return "\(p)\u{00A0}%"
    }

    static func joinedWithOu(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default: return items.dropLast().joined(separator: ", ") + " ou " + items[items.count - 1]
        }
    }

    static func capitalizedFirst(_ s: String) -> String {
        guard let f = s.first else { return s }
        return String(f).uppercased() + s.dropFirst()
    }

    static func lowercasedFirst(_ s: String) -> String {
        guard let f = s.first else { return s }
        return String(f).lowercased() + s.dropFirst()
    }
}
