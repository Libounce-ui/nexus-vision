import Foundation

// MARK: - Sous-titres en direct (v0.4) — logique pure, sans micro ni framework Speech
//
// Le service de l'app (CaptionService) reçoit deux sortes de mises à jour du moteur de reconnaissance :
//  • du texte *volatil* (en cours, peut encore changer) — une seule « traîne » à la fois ;
//  • du texte *finalisé* (ne changera plus), horodaté en secondes depuis le début de la session.
// Ce fichier fusionne ces mises à jour en « répliques » découpées par les pauses (aucune distinction
// des voix : pas d'empreinte vocale, donc pas de biométrie des tiers), borne la mémoire, calcule des
// statistiques et une analyse déterministe de la conversation (mots-clés, questions, actions, dates).
// Tout reste en RAM ; rien n'est écrit ici.

// MARK: - Réglages

public struct CaptionConfig: Equatable, Sendable {
    /// Silence (s) au-delà duquel une nouvelle réplique commence.
    public var pauseThreshold: Double
    /// Durée maximale d'une réplique (s) avant d'en commencer une autre.
    public var maxLineDuration: Double
    /// Nombre maximal de mots d'une réplique.
    public var maxLineWords: Int
    /// Nombre maximal de répliques gardées en mémoire.
    public var maxLines: Int
    /// Âge maximal (s) d'une réplique par rapport à la plus récente (30 min par défaut).
    public var maxAge: Double

    public init(pauseThreshold: Double = 1.2,
                maxLineDuration: Double = 20,
                maxLineWords: Int = 45,
                maxLines: Int = 800,
                maxAge: Double = 30 * 60) {
        self.pauseThreshold = pauseThreshold
        self.maxLineDuration = maxLineDuration
        self.maxLineWords = max(1, maxLineWords)
        self.maxLines = max(1, maxLines)
        self.maxAge = maxAge
    }
}

// MARK: - Répliques

/// Réplique finalisée (texte qui ne changera plus).
public struct CaptionLine: Identifiable, Equatable, Sendable {
    public let id: Int
    public internal(set) var text: String
    /// Début et fin, en secondes depuis le début de la session.
    public internal(set) var start: Double
    public internal(set) var end: Double
    public internal(set) var wordCount: Int

    public init(id: Int, text: String, start: Double, end: Double) {
        self.id = id
        self.text = text
        self.start = start
        self.end = max(start, end)
        self.wordCount = CaptionText.wordCount(text)
    }

    public var duration: Double { max(0, end - start) }
}

/// Texte en cours de reconnaissance (une seule traîne).
public struct CaptionVolatile: Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = max(start, end)
    }
}

/// Ligne affichée : texte finalisé + éventuelle traîne volatile (affichée plus claire).
public struct CaptionDisplayLine: Identifiable, Equatable, Sendable {
    /// Identifiant de la réplique ; une traîne qui ouvre une nouvelle réplique reçoit déjà l'identifiant
    /// que portera cette réplique une fois finalisée (pas de saut visuel).
    public let id: Int
    public let finalText: String
    public let volatileText: String
    public let start: Double

    public init(id: Int, finalText: String, volatileText: String, start: Double) {
        self.id = id
        self.finalText = finalText
        self.volatileText = volatileText
        self.start = start
    }

    /// Texte complet (finalisé puis volatil).
    public var text: String { CaptionText.join(finalText, volatileText) }
}

// MARK: - Statistiques

public struct CaptionStats: Equatable, Sendable {
    public let lineCount: Int
    public let wordCount: Int
    /// Du début de la première réplique à la fin de la dernière (s).
    public let span: Double
    /// Somme des durées des répliques (s) — temps de parole approximatif.
    public let speakingTime: Double

    public init(lineCount: Int, wordCount: Int, span: Double, speakingTime: Double) {
        self.lineCount = lineCount
        self.wordCount = wordCount
        self.span = span
        self.speakingTime = speakingTime
    }

    /// Débit (mots par minute de parole) ; nil sous 5 s de parole.
    public var wordsPerMinute: Double? {
        guard speakingTime >= 5, wordCount > 0 else { return nil }
        return Double(wordCount) / (speakingTime / 60)
    }

    public static let empty = CaptionStats(lineCount: 0, wordCount: 0, span: 0, speakingTime: 0)
}

// MARK: - Transcription bornée

/// Transcription en mémoire : répliques finalisées + traîne volatile. Bornée en nombre et en âge.
public struct CaptionTranscript: Equatable, Sendable {
    public var config: CaptionConfig
    public private(set) var lines: [CaptionLine] = []
    public private(set) var volatile: CaptionVolatile?
    /// Change à chaque modification (utile pour l'interface : défilement, recalculs).
    public private(set) var revision: Int = 0
    /// Répliques retirées par les bornes (mémoire) depuis le dernier `clear()`.
    public private(set) var droppedLineCount: Int = 0
    /// Prochain identifiant (jamais réutilisé, même après `clear()`).
    public private(set) var nextID: Int = 1

    public init(config: CaptionConfig = CaptionConfig()) {
        self.config = config
    }

    public var isEmpty: Bool { lines.isEmpty && volatile == nil }

    /// Fin de la dernière réplique finalisée (0 si aucune).
    public var lastEnd: Double { lines.last?.end ?? 0 }

    // MARK: Mises à jour

    /// Remplace la traîne volatile (texte vide : la retire).
    public mutating func setVolatile(_ text: String, start: Double, end: Double) {
        let clean = CaptionText.clean(text)
        let (s, e) = sanitize(start: start, end: end)
        let new: CaptionVolatile? = clean.isEmpty ? nil : CaptionVolatile(text: clean, start: s, end: e)
        guard new != volatile else { return }
        volatile = new
        revision &+= 1
    }

    public mutating func clearVolatile() {
        guard volatile != nil else { return }
        volatile = nil
        revision &+= 1
    }

    /// Ajoute du texte finalisé. Il prolonge la dernière réplique si le silence qui précède est court
    /// (< `pauseThreshold`) et que la réplique reste sous les bornes de durée et de mots ; sinon il ouvre
    /// une nouvelle réplique. La traîne volatile qui chevauche ce texte est retirée.
    /// Renvoie l'identifiant de la réplique modifiée ou créée (nil si le texte est vide).
    @discardableResult
    public mutating func commit(_ text: String, start: Double, end: Double) -> Int? {
        let clean = CaptionText.clean(text)
        let (s, e) = sanitize(start: start, end: end)
        if let v = volatile, v.start < e - 1e-6 || (!clean.isEmpty && v.text == clean) {
            volatile = nil
            revision &+= 1
        }
        guard !clean.isEmpty else { return nil }
        let words = CaptionText.wordCount(clean)
        let id: Int
        if let last = lines.last, continues(last, start: s, end: e, words: words) {
            var merged = last
            merged.text = CaptionText.join(last.text, clean)
            merged.end = max(last.end, e)
            merged.wordCount = last.wordCount + words
            lines[lines.count - 1] = merged
            id = merged.id
        } else {
            let line = CaptionLine(id: nextID, text: clean, start: s, end: e)
            nextID += 1
            lines.append(line)
            id = line.id
        }
        prune()
        revision &+= 1
        return id
    }

    /// Efface tout (répliques et traîne). Les identifiants continuent de croître.
    public mutating func clear() {
        lines.removeAll()
        volatile = nil
        droppedLineCount = 0
        revision &+= 1
    }

    // MARK: Lecture

    /// Les `limit` dernières lignes à afficher, traîne volatile comprise.
    public func displayLines(limit: Int) -> [CaptionDisplayLine] {
        guard limit > 0 else { return [] }
        var out = lines.suffix(limit).map {
            CaptionDisplayLine(id: $0.id, finalText: $0.text, volatileText: "", start: $0.start)
        }
        if let v = volatile {
            if let last = lines.last, !out.isEmpty,
               continues(last, start: v.start, end: v.end, words: CaptionText.wordCount(v.text)) {
                out[out.count - 1] = CaptionDisplayLine(id: last.id, finalText: last.text,
                                                        volatileText: v.text, start: last.start)
            } else {
                out.append(CaptionDisplayLine(id: nextID, finalText: "", volatileText: v.text, start: v.start))
            }
        }
        return Array(out.suffix(limit))
    }

    /// Répliques contenant `query` (sans tenir compte des accents ni de la casse). Requête vide : toutes.
    public func search(_ query: String) -> [CaptionLine] {
        let q = CaptionText.fold(query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return lines }
        return lines.filter { CaptionText.fold($0.text).contains(q) }
    }

    public func stats() -> CaptionStats {
        guard let first = lines.first, let last = lines.last else { return .empty }
        var words = 0
        var speaking = 0.0
        for line in lines {
            words += line.wordCount
            speaking += line.duration
        }
        return CaptionStats(lineCount: lines.count, wordCount: words,
                            span: max(0, last.end - first.start), speakingTime: speaking)
    }

    /// Texte brut pour un partage manuel : une réplique par ligne, horodatée « [1:05] » si demandé.
    public func plainText(timestamps: Bool = true, includeVolatile: Bool = false) -> String {
        var rows = lines.map { line in
            timestamps ? "[\(Self.timestamp(line.start))] \(line.text)" : line.text
        }
        if includeVolatile, let v = volatile {
            rows.append(timestamps ? "[\(Self.timestamp(v.start))] \(v.text) (en cours)" : v.text)
        }
        return rows.joined(separator: "\n")
    }

    /// « 0:05 », « 12:34 », « 1:02:03 » (valeurs négatives ou non finies : « 0:00 »).
    public static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    // MARK: Interne

    private func continues(_ last: CaptionLine, start: Double, end: Double, words: Int) -> Bool {
        let gap = start - last.end
        guard gap < config.pauseThreshold else { return false }
        guard max(last.end, end) - last.start <= config.maxLineDuration else { return false }
        return last.wordCount + words <= config.maxLineWords
    }

    /// Temps non finis → fin de la dernière réplique ; fin jamais avant le début.
    private func sanitize(start: Double, end: Double) -> (Double, Double) {
        let fallback = lastEnd
        let s = start.isFinite ? start : fallback
        let e = end.isFinite ? end : s
        return (s, max(s, e))
    }

    private mutating func prune() {
        guard let newest = lines.last?.end else { return }
        var drop = 0
        let limit = newest - config.maxAge
        while drop < lines.count - 1, lines[drop].end < limit { drop += 1 }
        drop = max(drop, lines.count - config.maxLines)
        if drop > 0 {
            lines.removeFirst(drop)
            droppedLineCount += drop
        }
    }
}

// MARK: - Outils de texte

public enum CaptionText {
    /// Espaces normalisés, bords retirés.
    public static func clean(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// Concatène deux morceaux avec une espace (aucune si l'un est vide).
    public static func join(_ a: String, _ b: String) -> String {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }

    /// Nombre de mots (jetons séparés par des espaces contenant au moins une lettre ou un chiffre).
    public static func wordCount(_ text: String) -> Int {
        var count = 0
        for token in text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            if token.contains(where: { $0.isLetter || $0.isNumber }) { count += 1 }
        }
        return count
    }

    /// Minuscules, sans accents, apostrophes unifiées (« ' »), « œ » → « oe ».
    public static func fold(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for s in text.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars {
            if (0x0300...0x036F).contains(s.value) { continue }
            switch s.value {
            case 0x2019, 0x2018, 0x0060, 0x00B4, 0x02BC, 0x2032, 0x201B:
                scalars.append("'")
            default:
                scalars.append(s)
            }
        }
        return String(scalars)
            .replacingOccurrences(of: "œ", with: "oe")
            .replacingOccurrences(of: "æ", with: "ae")
    }

    /// Forme de recherche d'expressions : repliée, ponctuation → espaces, espaces simples, entourée
    /// d'espaces (« il faut » ne correspond qu'à des mots entiers).
    public static func phraseKey(_ text: String) -> String {
        var out = ""
        var lastWasSpace = true
        for c in fold(text) {
            if c.isLetter || c.isNumber || c == "'" || c == "-" {
                out.append(c)
                lastWasSpace = false
            } else if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }
        if out.hasSuffix(" ") { out.removeLast() }
        return " " + out + " "
    }

    /// Vrai si `text` contient l'expression `phrase` (mots entiers, sans accents ni casse).
    public static func contains(_ text: String, phrase: String) -> Bool {
        phraseKey(text).contains(phraseKey(phrase))
    }
}

// MARK: - Analyse de la conversation (déterministe)

public enum CaptionHighlightKind: String, Equatable, Sendable {
    case question
    case action
    case decision
}

/// Phrase remarquable (question, action, décision) d'une réplique.
public struct CaptionHighlight: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: CaptionHighlightKind
    public let text: String
    public let lineID: Int
    /// Début de la réplique (s depuis le début de la session).
    public let time: Double
    /// Date ou heure mentionnée dans la phrase (« jeudi prochain », « 14h30 »), s'il y en a une.
    public let when: String?

    public init(id: String, kind: CaptionHighlightKind, text: String, lineID: Int, time: Double, when: String?) {
        self.id = id
        self.kind = kind
        self.text = text
        self.lineID = lineID
        self.time = time
        self.when = when
    }
}

public struct CaptionKeyword: Equatable, Sendable {
    public let word: String
    public let count: Int

    public init(word: String, count: Int) {
        self.word = word
        self.count = count
    }
}

/// Résumé de réunion calculé localement, sans IA.
public struct CaptionSummary: Equatable, Sendable {
    public let stats: CaptionStats
    public let keywords: [CaptionKeyword]
    public let questions: [CaptionHighlight]
    /// Actions et décisions, dans l'ordre de la conversation.
    public let actions: [CaptionHighlight]
    /// Dates et heures mentionnées (uniques, dans l'ordre d'apparition).
    public let timeMentions: [String]

    public init(stats: CaptionStats, keywords: [CaptionKeyword], questions: [CaptionHighlight],
                actions: [CaptionHighlight], timeMentions: [String]) {
        self.stats = stats
        self.keywords = keywords
        self.questions = questions
        self.actions = actions
        self.timeMentions = timeMentions
    }

    public var decisions: [CaptionHighlight] { actions.filter { $0.kind == .decision } }

    public var isEmpty: Bool {
        keywords.isEmpty && questions.isEmpty && actions.isEmpty && timeMentions.isEmpty
    }

    public static let empty = CaptionSummary(stats: .empty, keywords: [], questions: [], actions: [], timeMentions: [])

    /// Version texte pour un partage manuel.
    public func text() -> String {
        var out: [String] = ["Résumé de la conversation (analyse locale, sans IA)"]
        let minutes = Int((stats.span / 60).rounded())
        var head = "\(stats.lineCount) répliques · \(stats.wordCount) mots · \(minutes) min"
        if let wpm = stats.wordsPerMinute { head += " · \(Int(wpm.rounded())) mots/min" }
        out.append(head)
        if !keywords.isEmpty {
            out.append("")
            out.append("Mots-clés : " + keywords.map { "\($0.word) (\($0.count))" }.joined(separator: ", "))
        }
        if !questions.isEmpty {
            out.append("")
            out.append("Questions :")
            out += questions.map { "• [\(CaptionTranscript.timestamp($0.time))] \($0.text)" }
        }
        if !actions.isEmpty {
            out.append("")
            out.append("Actions et décisions :")
            out += actions.map { h in
                let tag = h.kind == .decision ? "Décision" : "Action"
                let when = h.when.map { " (\($0))" } ?? ""
                return "• [\(CaptionTranscript.timestamp(h.time))] \(tag) : \(h.text)\(when)"
            }
        }
        if !timeMentions.isEmpty {
            out.append("")
            out.append("Dates et heures citées : " + timeMentions.joined(separator: ", "))
        }
        return out.joined(separator: "\n")
    }
}

public enum CaptionAnalyzer {

    /// Analyse les répliques : mots-clés fréquents (sans mots vides), questions, actions et décisions,
    /// dates et heures. Heuristiques simples et explicables — pas une compréhension du sens.
    public static func analyze(_ lines: [CaptionLine],
                               keywordLimit: Int = 10,
                               minKeywordCount: Int = 2,
                               highlightLimit: Int = 40) -> CaptionSummary {
        var questions: [CaptionHighlight] = []
        var actions: [CaptionHighlight] = []
        var mentions: [String] = []
        var seenMentions = Set<String>()

        for line in lines {
            for (index, sentence) in sentences(in: line.text).enumerated() {
                let times = timeExpressions(in: sentence)
                for t in times {
                    let key = CaptionText.fold(t)
                    if seenMentions.insert(key).inserted { mentions.append(t) }
                }
                if isQuestion(sentence) {
                    questions.append(CaptionHighlight(id: "\(line.id)-\(index)-q", kind: .question, text: sentence,
                                                      lineID: line.id, time: line.start, when: times.first))
                }
                if let kind = actionKind(sentence) {
                    actions.append(CaptionHighlight(id: "\(line.id)-\(index)-a", kind: kind, text: sentence,
                                                    lineID: line.id, time: line.start, when: times.first))
                }
            }
        }
        // On garde les plus récentes si la réunion est longue.
        if questions.count > highlightLimit { questions.removeFirst(questions.count - highlightLimit) }
        if actions.count > highlightLimit { actions.removeFirst(actions.count - highlightLimit) }
        if mentions.count > 12 { mentions.removeFirst(mentions.count - 12) }

        let stats: CaptionStats
        if let first = lines.first, let last = lines.last {
            stats = CaptionStats(lineCount: lines.count,
                                 wordCount: lines.reduce(0) { $0 + $1.wordCount },
                                 span: max(0, last.end - first.start),
                                 speakingTime: lines.reduce(0) { $0 + $1.duration })
        } else {
            stats = .empty
        }
        return CaptionSummary(stats: stats,
                              keywords: keywords(in: lines.map(\.text), limit: keywordLimit, minCount: minKeywordCount),
                              questions: questions,
                              actions: actions,
                              timeMentions: mentions)
    }

    // MARK: Phrases

    /// Découpe en phrases sur « . ? ! … » (le point entre deux chiffres ne coupe pas : « 3.5 »).
    public static func sentences(in text: String) -> [String] {
        let chars = Array(text)
        var out: [String] = []
        var current = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            current.append(c)
            let isTerminator = c == "?" || c == "!" || c == "…" ||
                (c == "." && !(i > 0 && i + 1 < chars.count && chars[i - 1].isNumber && chars[i + 1].isNumber))
            if isTerminator {
                // Ponctuation répétée (« ?! », « ... ») : rattachée à la même phrase.
                while i + 1 < chars.count, "?!.…".contains(chars[i + 1]) {
                    i += 1
                    current.append(chars[i])
                }
                let s = CaptionText.clean(current)
                if s.contains(where: { $0.isLetter || $0.isNumber }) { out.append(s) }
                current = ""
            }
            i += 1
        }
        let rest = CaptionText.clean(current)
        if rest.contains(where: { $0.isLetter || $0.isNumber }) { out.append(rest) }
        return out
    }

    private static let interrogativeStarts: [String] = [
        "qui", "quoi", "quand", "comment", "pourquoi", "combien", "quel", "quelle", "quels", "quelles",
        "lequel", "laquelle", "lesquels", "lesquelles", "qu'est-ce", "est-ce", "c'est quoi", "a quoi",
        "a qui", "de quoi", "depuis quand", "jusqu'a quand", "pour quoi", "pour qui", "avec qui",
    ]

    /// Mots entiers : « est-ce » couvre « est-ce que », « est-ce qu'il » (mais pas « n'est-ce pas »).
    private static let interrogativeAnywhere: [String] = [
        "est-ce", "est ce que", "c'est quoi", "qu'est-ce",
    ]

    /// Verbes courants suivis d'un pronom inversé (« pouvez-vous », « a-t-il »).
    private static let inversionVerbs: Set<String> = [
        "pouvez", "pourriez", "peux", "pourrais", "peut", "pourrait", "avez", "as", "a", "aurait", "auriez",
        "voulez", "voudriez", "veux", "voudrais", "veut", "savez", "sais", "sait", "etes", "es", "est",
        "faut", "faudrait", "fait", "faites", "fais", "vas", "va", "allez", "avons", "sommes", "doit",
        "dois", "devez", "devrait", "devrions", "connais", "connaissez", "penses", "pensez", "crois", "croyez",
    ]
    private static let inversionPronouns: Set<String> = ["vous", "tu", "il", "elle", "on", "ils", "elles", "nous", "je"]

    /// Question : « ? » final, « est-ce que », inversion (« pouvez-vous »), ou mot interrogatif en tête
    /// d'une phrase qui ne finit pas par « . » ou « ! » (la transcription n'a pas toujours de ponctuation).
    public static func isQuestion(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasSuffix("?") { return true }
        let key = CaptionText.phraseKey(trimmed)
        for p in interrogativeAnywhere where key.contains(CaptionText.phraseKey(p)) { return true }

        // Inversion verbe-pronom.
        for token in key.split(separator: " ") where token.contains("-") {
            let parts = token.split(separator: "-").map(String.init)
            guard parts.count >= 2, let verb = parts.first, let pronoun = parts.last else { continue }
            if inversionVerbs.contains(verb) && inversionPronouns.contains(pronoun) { return true }
        }

        let endsAsStatement = trimmed.hasSuffix(".") || trimmed.hasSuffix("!")
        guard !endsAsStatement else { return false }
        // « Où » : seulement avec l'accent (« ou » sans accent est la conjonction).
        if trimmed.lowercased().hasPrefix("où ") || trimmed.lowercased() == "où" { return true }
        for w in interrogativeStarts where key.hasPrefix(CaptionText.phraseKey(w)) { return true }
        return false
    }

    // MARK: Actions et décisions

    private static let decisionMarkers: [String] = [
        "on a decide", "nous avons decide", "j'ai decide", "c'est decide", "il est decide", "decision",
        "on part sur", "on valide", "c'est valide", "on retient", "on est d'accord", "nous sommes d'accord",
        "c'est acte", "adopte", "on garde", "on choisit", "on a choisi", "c'est tranche", "on tranche",
    ]

    private static let actionMarkers: [String] = [
        "il faut", "il faudra", "il faudrait", "on doit", "on devra", "on devrait", "nous devons",
        "nous devrons", "je dois", "tu dois", "vous devez", "a faire", "je m'en occupe", "je m'occupe",
        "tu t'en occupes", "qui s'en occupe", "je me charge", "tu te charges", "je vais", "on va",
        "nous allons", "tu peux", "vous pouvez", "peux-tu", "pouvez-vous", "pourrais-tu", "pourriez-vous",
        "n'oublie pas", "n'oubliez pas", "pense a", "pensez a", "penser a", "rappelle-moi", "rappelez-moi",
        "j'envoie", "je t'envoie", "je vous envoie", "envoyer", "on se retrouve", "rendez-vous", "deadline",
        "date limite", "echeance", "avant le", "avant la fin", "d'ici", "prochaine etape", "prochaines etapes",
        "a prevoir", "a preparer", "a envoyer", "a verifier", "a valider", "todo",
    ]

    /// `.decision`, `.action` ou nil. Une décision l'emporte sur une action.
    public static func actionKind(_ sentence: String) -> CaptionHighlightKind? {
        let key = CaptionText.phraseKey(sentence)
        for m in decisionMarkers where key.contains(CaptionText.phraseKey(m)) { return .decision }
        for m in actionMarkers where key.contains(CaptionText.phraseKey(m)) { return .action }
        return nil
    }

    // MARK: Dates et heures

    private static let timeRegex: NSRegularExpression? = {
        let apos = "['’]"
        let day = "(?:lundi|mardi|mercredi|jeudi|vendredi|samedi|dimanche)"
        let month = "(?:janvier|f[ée]vrier|mars|avril|mai|juin|juillet|ao[uû]t|septembre|octobre|novembre|d[ée]cembre)"
        let part = "(?:matin|midi|soir|apr[èe]s-midi)"
        let number = "(?:\\d+|une|un|deux|trois|quatre|cinq|six|sept|huit|dix|quinze|vingt|trente)"
        let unit = "(?:minutes?|heures?|jours?|semaines?|mois|ans?)"
        let alternatives = [
            // Date complète : « le 3 mars », « 1er avril 2027 »
            "(?:le\\s+)?(?:1er|[12]?\\d|3[01])\\s+\(month)(?:\\s+\\d{4})?",
            // « jeudi prochain », « lundi matin », « vendredi 12 »
            "\(day)(?:\\s+(?:prochain|dernier|\(part)|(?:1er|[12]?\\d|3[01])))?",
            // Heures : « 14h30 », « 9 h », « 14:30 », « midi », « minuit »
            "(?:[01]?\\d|2[0-3])\\s?h\\s?(?:[0-5]\\d)?(?![\\p{L}\\d])",
            "(?:[01]?\\d|2[0-3]):[0-5]\\d",
            "(?:[0-3]?\\d)/(?:[01]?\\d)(?:/\\d{2,4})?",
            // Relatifs
            "apr[èe]s-demain", "aujourd\(apos)hui", "demain(?:\\s+\(part))?",
            "ce\\s+(?:matin|midi|soir)", "cet\\s+apr[èe]s-midi", "cette\\s+semaine",
            "(?:la\\s+)?semaine\\s+prochaine", "(?:le\\s+)?mois\\s+prochain", "(?:l\(apos))?ann[ée]e\\s+prochaine",
            "fin\\s+(?:de\\s+(?:la\\s+)?semaine|du\\s+mois|d\(apos)ann[ée]e)",
            "dans\\s+\(number)\\s+\(unit)",
            "midi", "minuit",
        ]
        // Pas de lettre, chiffre ou tiret juste avant (« après-midi » ne donne pas « midi »).
        let pattern = "(?<![\\p{L}\\d-])(?:" + alternatives.joined(separator: "|") + ")(?![\\p{L}\\d])"
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Expressions de date ou d'heure, dans l'ordre (« jeudi prochain », « 14h30 », « demain matin »).
    public static func timeExpressions(in text: String) -> [String] {
        guard let regex = timeRegex, !text.isEmpty else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var out: [String] = []
        for match in regex.matches(in: text, options: [], range: range) {
            guard let r = Range(match.range, in: text) else { continue }
            let s = CaptionText.clean(String(text[r]))
            if !s.isEmpty { out.append(s) }
        }
        return out
    }

    // MARK: Mots-clés

    /// Mots vides français (forme repliée, sans accents) + mots de remplissage de l'oral.
    public static let stopWords: Set<String> = {
        let list = """
        a à ai aie aient aies ait alors as au aucun aucune aupres auquel aura aurai auraient aurais aurait auras aurez \
        auriez aurions aurons auront aussi autre autres aux auxquels avaient avais avait avant avec avez aviez avions \
        avoir avons ayant bah ben bien bon bonne bref ca car ce ceci cela celle celles celui cependant certain certains \
        ces cet cette ceux chacun chaque chez chose choses ci comme comment contre d dans de debut deja des depuis \
        derriere devant devrait doit donc dont du elle elles en encore enfin entre est et etaient etais etait etant ete \
        etre eu eux euh fait faire fais faisait faites faut font fois genre ha hein heu hum ici il ils j je jusqu jusque \
        juste l la la-bas laquelle le lequel les lesquelles lesquels leur leurs lui m ma mais me meme memes merci mes \
        moi moins mon n ne ni non nos notre nous o oh ok okay on ont or ou ouais oui par parce pas peu peut peut-etre \
        peuvent peux plus plutot pour pourquoi pourrait pouvait pouvoir puis puisque qu quand que quel quelle quelles \
        quels qui quoi rien s sa sans se sera serai seraient serais serait seras serez seriez serions serons seront ses \
        si sien sienne soi soient sois soit sommes son sont sous suis sur t ta tant te tes toi ton tous tout toute toutes \
        tres trop tu un une unes uns va vais vas voila vont vos votre vous vu y deux trois quatre cinq six sept huit neuf \
        dix cent mille premier premiere dire dit dis disait voir vois voit veux veut voulez vouloir sais sait savoir \
        allez aller allons fallait faudra faudrait falloir truc trucs machin vraiment voila voici apres-midi beaucoup \
        surtout toujours jamais deja ainsi assez autant autour aujourd'hui demain hier maintenant ensuite la-dessus \
        est-ce qu'est-ce c'est-a-dire vas-y allez-y dis-moi dites-moi a-t-il y-a-t-il peut-on va-t-on quelque quelques \
        chez tellement plein d'accord accord ouai mouais bon voila ils elles celle-ci celui-ci ceux-ci cela-dit lors \
        selon pendant vers via afin chaque autre personne gens etc parce-que puisqu lorsqu quoique tandis
        """
        return Set(list.split(whereSeparator: { $0 == " " || $0 == "\n" }).map { CaptionText.fold(String($0)) })
    }()

    /// Mots les plus fréquents (≥ `minCount` occurrences, ≥ 3 lettres, hors mots vides), du plus au moins
    /// fréquent (à égalité : ordre d'apparition). Les élisions sont retirées (« l'équipe » → « équipe »).
    public static func keywords(in texts: [String], limit: Int = 10, minCount: Int = 2) -> [CaptionKeyword] {
        var counts: [String: Int] = [:]
        var display: [String: String] = [:]
        var order: [String] = []
        for text in texts {
            for raw in rawTokens(text) {
                guard let token = keywordToken(raw) else { continue }
                let (surface, key) = token
                if counts[key] == nil {
                    order.append(key)
                    display[key] = surface
                }
                counts[key, default: 0] += 1
            }
        }
        let firstIndex = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        let ranked = order
            .filter { (counts[$0] ?? 0) >= max(1, minCount) }
            .sorted { a, b in
                let ca = counts[a] ?? 0, cb = counts[b] ?? 0
                if ca != cb { return ca > cb }
                return (firstIndex[a] ?? 0) < (firstIndex[b] ?? 0)
            }
        return ranked.prefix(max(0, limit)).map { CaptionKeyword(word: display[$0] ?? $0, count: counts[$0] ?? 0) }
    }

    /// Jetons en minuscules (lettres, chiffres, apostrophes, tirets).
    private static func rawTokens(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        for c in text.lowercased() {
            if c.isLetter || c.isNumber || c == "-" {
                current.append(c)
            } else if c == "'" || c == "’" || c == "ʼ" {
                current.append("'")
            } else if !current.isEmpty {
                out.append(current)
                current = ""
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// (forme affichée, clé repliée) d'un jeton retenu comme mot-clé possible, ou nil.
    private static func keywordToken(_ raw: String) -> (String, String)? {
        var surface = raw.trimmingCharacters(in: CharacterSet(charactersIn: "'-"))
        var key = CaptionText.fold(surface)
        guard !surface.isEmpty, !stopWords.contains(key) else { return nil }
        // Élision : « l'équipe », « qu'on », « jusqu'à » → partie après la dernière apostrophe.
        if let idx = surface.lastIndex(of: "'") {
            surface = String(surface[surface.index(after: idx)...])
            key = CaptionText.fold(surface)
        }
        guard !surface.isEmpty, !stopWords.contains(key) else { return nil }
        // Mot composé dont toutes les parties sont vides (« est-ce », « dis-moi »).
        if key.contains("-") {
            let parts = key.split(separator: "-").map(String.init)
            if parts.allSatisfy({ stopWords.contains($0) || $0 == "t" }) { return nil }
        }
        let letters = key.filter { $0.isLetter }.count
        guard letters >= 3 else { return nil }
        return (surface, key)
    }
}

// MARK: - Repli iOS 17–25 : quand clore une requête de reconnaissance

/// La reconnaissance classique (SFSpeechRecognizer) renvoie le texte cumulé d'une requête limitée à environ
/// une minute. On clôt donc la requête quand le texte ne change plus depuis `pause` secondes (fin de réplique)
/// ou à l'approche de la limite, puis on en ouvre une nouvelle sans perdre le texte.
public struct CaptionRotationPolicy: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        case keep
        /// Finaliser le texte courant (fin de réplique ou limite de durée) et ouvrir une nouvelle requête.
        case finalize(byLimit: Bool)
        /// Aucune parole depuis longtemps : relancer la requête sans rien finaliser.
        case restartSilently
    }

    public var pause: Double
    /// Au-delà, on clôt dès que le texte est stable `softStability` s.
    public var softLimit: Double
    public var softStability: Double
    /// Au-delà, on clôt quoi qu'il arrive.
    public var hardLimit: Double

    public private(set) var requestStart: Double
    public private(set) var text: String = ""
    public private(set) var firstTextTime: Double?
    public private(set) var lastChange: Double?

    public init(now: Double, pause: Double = 1.2, softLimit: Double = 45, softStability: Double = 0.5,
                hardLimit: Double = 55) {
        self.requestStart = now
        self.pause = pause
        self.softLimit = softLimit
        self.softStability = softStability
        self.hardLimit = hardLimit
    }

    public mutating func reset(now: Double) {
        requestStart = now
        text = ""
        firstTextTime = nil
        lastChange = nil
    }

    /// Nouveau texte partiel. Renvoie vrai s'il a changé.
    @discardableResult
    public mutating func observe(text newText: String, now: Double) -> Bool {
        let clean = CaptionText.clean(newText)
        guard clean != text else { return false }
        text = clean
        if clean.isEmpty {
            firstTextTime = nil
            lastChange = nil
        } else {
            if firstTextTime == nil { firstTextTime = now }
            lastChange = now
        }
        return true
    }

    public func decide(now: Double) -> Decision {
        let elapsed = now - requestStart
        guard !text.isEmpty, let changed = lastChange else {
            return elapsed >= hardLimit ? .restartSilently : .keep
        }
        let stable = now - changed
        if stable >= pause { return .finalize(byLimit: false) }
        if elapsed >= softLimit && stable >= softStability { return .finalize(byLimit: true) }
        if elapsed >= hardLimit { return .finalize(byLimit: true) }
        return .keep
    }

    /// Début estimé de la parole (premier texte moins un délai de reconnaissance, jamais avant la requête).
    public var segmentStart: Double {
        guard let first = firstTextTime else { return requestStart }
        return max(requestStart, first - 0.6)
    }

    /// Fin estimée de la parole (dernier changement de texte).
    public var segmentEnd: Double { lastChange ?? requestStart }
}

// MARK: - Niveau sonore

public enum CaptionLevel {
    /// RMS linéaire (0…1) → niveau affichable 0…1 (−55 dB → 0, −5 dB → 1).
    public static func normalized(rms: Double, floorDB: Double = -55, ceilingDB: Double = -5) -> Double {
        guard rms.isFinite, rms > 0, ceilingDB > floorDB else { return 0 }
        let db = 20 * log10(rms)
        return min(1, max(0, (db - floorDB) / (ceilingDB - floorDB)))
    }
}

// MARK: - Simulation (mode démo / CI)

/// Réunion fictive horodatée pour le mode démo : affichée avec la mention « SIMULATION », jamais
/// présentée comme une vraie transcription.
public enum CaptionDemo {
    public struct Line: Equatable, Sendable {
        public let offset: Double
        public let duration: Double
        public let text: String
    }

    public static let script: [Line] = [
        Line(offset: 0.0, duration: 3.6, text: "Bonjour à tous, on commence la réunion de suivi du prototype."),
        Line(offset: 5.2, duration: 4.4, text: "Les tests sur l'iPad montrent que la détection des objets est plus stable qu'avant."),
        Line(offset: 11.0, duration: 3.0, text: "Est-ce que le contour suit bien l'objet quand on bouge ?"),
        Line(offset: 15.4, duration: 4.8, text: "Pas encore, il faut améliorer le suivi du contour en mouvement rapide."),
        Line(offset: 21.6, duration: 3.4, text: "D'accord, je m'en occupe avant jeudi prochain."),
        Line(offset: 26.4, duration: 3.8, text: "Et pour les sous-titres, quel délai on vise sur l'iPad ?"),
        Line(offset: 31.6, duration: 4.6, text: "Moins d'une seconde pour le texte en cours, c'est ce qu'on mesure en ce moment."),
        Line(offset: 37.8, duration: 4.2, text: "On a décidé de garder tout le traitement sur l'appareil, sans envoi de données."),
        Line(offset: 43.6, duration: 3.8, text: "N'oubliez pas d'envoyer les mesures de chauffe demain matin."),
        Line(offset: 49.0, duration: 3.6, text: "On se retrouve vendredi à 14h30 pour faire le point sur le suivi."),
    ]

    /// Durée totale du script (s).
    public static var totalDuration: Double {
        script.map { $0.offset + $0.duration }.max() ?? 0
    }
}
