import Foundation

/// Intention reconnue dans une demande française. Les règles sont déterministes et locales :
/// aucune sortie de modèle n'est interprétée comme une action.
public enum Command: Equatable, Sendable {
    case whatIsIt               // « qu'est-ce que c'est », « c'est quoi », « quoi », « identifie »
    case whatIsItFor            // « à quoi ça sert », « ça sert à quoi », « utilité »
    case startTimer(seconds: Double)
    case timerMissingDuration   // « lance un minuteur » sans durée
    case invalidDuration        // durée nulle/négative/> 24 h
    case cancelTimer            // « annule (le minuteur) », « stop minuteur »
    case timerStatus            // « combien de temps reste », « temps restant »
    case confirm                // « oui », « ok », « confirme », « vas-y »
    case deny                   // « non », « laisse »
    case clearSelection         // « efface », « oublie », « désélectionne », « reset »
    case pauseAnalysis          // « pause », « arrête l'analyse »
    case resumeAnalysis         // « reprends », « relance l'analyse »
    case describeScene          // « que vois-tu », « décris », « combien de mains »
    case help                   // « aide », « que sais-tu faire »
    case unknown(String)        // texte d'origine (sans espaces superflus)
}

/// Analyseur de commandes françaises (texte tapé ou transcription finale).
public struct CommandParser: Sendable {
    public init() {}

    // MARK: - API publique

    public func parse(_ text: String) -> Command {
        let original = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = Self.tokens(Self.normalize(text))
        guard !t.isEmpty else { return .unknown(original) }

        let words = Set(t)
        let joined = " " + t.joined(separator: " ") + " "
        func has(_ set: Set<String>) -> Bool { !words.isDisjoint(with: set) }
        func phrase(_ candidates: [String]) -> Bool {
            candidates.contains { joined.contains(" \($0) ") }
        }

        let timerWord = has(Self.timerWords) || phrase(["compte a rebours"])
        let startVerb = has(Self.startVerbs)
        let cancelVerb = has(Self.cancelVerbs)
        let analysisWord = has(Self.analysisWords)
        let selectionWord = has(Self.selectionWords)
        let duration = Self.scanDuration(t)

        // 1. Minuteur explicitement visé par une annulation : « annule le minuteur », « stop minuteur ».
        if timerWord && cancelVerb {
            return .cancelTimer
        }
        // 2. Pas de pause de minuteur pour l'instant : on ne devine pas.
        if timerWord && has(Self.pauseWords) {
            return .unknown(original)
        }
        // 3. Temps restant.
        let statusPhrase = has(["restant", "restante", "statut", "status"]) || phrase([
            "combien de temps", "temps qui reste", "il reste", "reste t il", "reste combien",
            "ou en est", "ca en est ou", "en est ou", "il en reste", "reste encore",
        ])
        if statusPhrase && !(startVerb && duration != nil) {
            return .timerStatus
        }
        // 4. Démarrage d'un minuteur.
        if let d = duration {
            let onlyDuration = t.indices.allSatisfy { d.used.contains($0) || Self.durationFillers.contains(t[$0]) }
            if timerWord || startVerb || onlyDuration {
                return Self.timerCommand(seconds: d.seconds)
            }
        } else if timerWord {
            // Réponse à une demande de remplacement : « oui, remplace le minuteur », « non, laisse le minuteur ».
            if let first = t.first {
                if Self.confirmLeading.contains(first) || has(["remplace", "remplacer", "remplacez"]) {
                    return .confirm
                }
                if Self.denyLeading.contains(first) || has(["laisse", "laissez", "garde", "garder", "gardez"]) {
                    return .deny
                }
            }
            // « minuteur de 10 » : un nombre nu après le mot minuteur s'entend en minutes.
            if let n = Self.bareNumber(t) {
                return Self.timerCommand(seconds: n * 60)
            }
            if startVerb || has(["un", "une", "nouveau", "nouvel", "autre"]) {
                return .timerMissingDuration
            }
            return .timerStatus
        }
        // 5. Aide.
        if has(Self.helpWords)
            || (has(["sais", "peux", "pouvez", "savez", "sait", "peut"]) && has(["faire"]))
            || phrase(["comment ca marche", "comment ca fonctionne", "comment t utiliser", "comment tu marches", "mode d emploi"]) {
            return .help
        }
        // 6. Analyse : pause / reprise.
        if has(Self.pauseWords) || (has(Self.stopVerbs) && analysisWord)
            || phrase(["arrete de regarder", "arrete de suivre", "arrete d analyser"]) {
            return .pauseAnalysis
        }
        if has(Self.resumeWords) || (has(Self.restartVerbs) && analysisWord) {
            return .resumeAnalysis
        }
        // 7. Réponses courtes oui / non (énoncé entièrement composé de mots d'accord ou de refus).
        if words.isSubset(of: Self.confirmCore.union(Self.replyFillers)) && has(Self.confirmCore) {
            return .confirm
        }
        if words.isSubset(of: Self.denyCore.union(Self.replyFillers)) && has(Self.denyCore) {
            return .deny
        }
        // 8. Effacement de la sélection.
        if has(Self.clearWords) || (selectionWord && (cancelVerb || has(["change", "changer", "nouvelle", "nouvel", "autre"]))) {
            return .clearSelection
        }
        // 9. Annulation nue : « annule », « stop », « arrête » → le minuteur (c'est la seule action annulable).
        if cancelVerb && !analysisWord && !selectionWord {
            return .cancelTimer
        }
        // 10. Utilité (avant « quoi » : « à quoi ça sert »).
        if has(Self.usageWords) || phrase(["pour quoi faire", "a quoi bon", "on s en sert", "comment on l utilise"]) {
            return .whatIsItFor
        }
        // 11. Description de la scène (avant « qu'est-ce que » : « qu'est-ce que tu vois »).
        if has(Self.sceneWords) || phrase(["combien de main", "que se passe", "qu y a t il", "y a quoi", "il y a quoi"]) {
            return .describeScene
        }
        // 12. Identification.
        if has(Self.identifyWords) || t == ["ca"] || phrase([
            "qu est ce", "c est quoi", "quel est cet", "quel est ce", "quelle est cette", "quel objet",
            "quelle chose", "ce que c est", "c quoi", "c koi", "quest ce",
        ]) {
            return .whatIsIt
        }
        // 13. Réponses qui commencent par oui / non.
        if let first = t.first {
            if Self.confirmLeading.contains(first) { return .confirm }
            if Self.denyLeading.contains(first) { return .deny }
        }
        return .unknown(original)
    }

    /// Durée en secondes depuis du texte français : « 5 min », « cinq minutes », « 1 h 30 », « 2 min 30 s »,
    /// « 90 secondes », « une minute et demie », « une demi-heure », « 5min ». nil si aucune durée.
    /// Une durée négative (« -5 min », « moins cinq minutes ») est renvoyée négative ; « 0 minute » renvoie 0.
    public func parseDuration(_ text: String) -> Double? {
        Self.scanDuration(Self.tokens(Self.normalize(text)))?.seconds
    }

    /// Minuscules, sans accents, apostrophes unifiées (« ' »), ponctuation retirée, espaces simples.
    /// Les tirets sont conservés (« vas-y », « quatre-vingt-dix ») ; la virgule décimale devient un point.
    public static func normalize(_ text: String) -> String {
        // 1. Minuscules puis suppression des diacritiques combinants (fonctionne aussi hors Apple).
        var scalars = String.UnicodeScalarView()
        for s in text.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars {
            if (0x0300...0x036F).contains(s.value) { continue }
            scalars.append(s)
        }
        let chars = Array(String(scalars))

        // 2. Caractère par caractère.
        var out = ""
        out.reserveCapacity(chars.count)
        for (i, c) in chars.enumerated() {
            switch c {
            case "'", "’", "‘", "`", "´", "ʼ", "′", "‛":
                out.append("'")
            case "œ":
                out += "oe"
            case "æ":
                out += "ae"
            case "ß":
                out += "ss"
            case "-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}", "\u{2212}":
                out.append("-")
            case ",", ".":
                let prevDigit = i > 0 && isDigit(chars[i - 1])
                let nextDigit = i + 1 < chars.count && isDigit(chars[i + 1])
                out.append(prevDigit && nextDigit ? "." : " ")
            default:
                if c.isLetter || isDigit(c) {
                    out.append(c)
                } else {
                    out.append(" ")   // ponctuation, symboles, espaces de toute sorte
                }
            }
        }
        // 3. Espaces simples, sans bords.
        return out.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    // MARK: - Découpage en mots

    /// Mots du texte normalisé : coupe sur espaces, apostrophes et tirets ; sépare chiffres et lettres
    /// (« 1h30 » → 1 h 30, « 5min » → 5 min) ; un tiret collé devant un chiffre devient « moins ».
    static func tokens(_ normalized: String) -> [String] {
        var result: [String] = []
        var current = ""
        var currentIsNumber = false
        let chars = Array(normalized)

        func flush() {
            if !current.isEmpty { result.append(current) }
            current = ""
        }

        for (i, c) in chars.enumerated() {
            if c == " " || c == "'" {
                flush()
            } else if c == "-" {
                flush()
                let nextIsDigit = i + 1 < chars.count && isDigit(chars[i + 1])
                let startsWord = i == 0 || chars[i - 1] == " "
                if nextIsDigit && startsWord { result.append("moins") }
            } else if isDigit(c) || (c == "." && currentIsNumber && !current.isEmpty) {
                if !current.isEmpty && !currentIsNumber { flush() }
                current.append(c)
                currentIsNumber = true
            } else {
                if !current.isEmpty && currentIsNumber { flush() }
                current.append(c)
                currentIsNumber = false
            }
        }
        flush()
        return result
    }

    private static func isDigit(_ c: Character) -> Bool {
        c >= "0" && c <= "9"
    }

    // MARK: - Durées

    struct DurationMatch {
        var seconds: Double
        var used: Set<Int>
    }

    static let unitSeconds: [String: Double] = [
        "s": 1, "sec": 1, "secs": 1, "seconde": 1, "secondes": 1, "second": 1, "seconds": 1,
        "m": 60, "mn": 60, "mns": 60, "min": 60, "mins": 60, "minute": 60, "minutes": 60, "minut": 60,
        "h": 3600, "hr": 3600, "hrs": 3600, "heure": 3600, "heures": 3600, "hour": 3600, "hours": 3600,
    ]

    private static func timerCommand(seconds: Double) -> Command {
        guard seconds.isFinite, seconds > 0, seconds <= TimerEngine.maximumDuration else { return .invalidDuration }
        return .startTimer(seconds: seconds)
    }

    /// Repère toutes les durées « nombre + unité » et les additionne (« 1 h 30 », « 2 min 30 s »,
    /// « une minute et demie », « un quart d'heure », « une demi-heure »).
    static func scanDuration(_ t: [String]) -> DurationMatch? {
        var total = 0.0
        var found = false
        var negative = false
        var used = Set<Int>()
        var lastUnit: Double?
        var lastEnd = -10          // index qui suit le dernier composant
        var i = 0

        func adjacentToLast(_ j: Int) -> Bool {
            j == lastEnd || (j == lastEnd + 1 && t[lastEnd] == "et")
        }

        while i < t.count {
            // « et demie » / « et quart » juste après un composant.
            if t[i] == "et", let u = lastUnit, i == lastEnd, i + 1 < t.count {
                let next = t[i + 1]
                if next == "demi" || next == "demie" {
                    total += 0.5 * u; used.formUnion([i, i + 1]); i += 2; lastEnd = i; continue
                }
                if next == "quart" {
                    total += 0.25 * u; used.formUnion([i, i + 1]); i += 2; lastEnd = i; continue
                }
            }

            // Signe moins.
            var j = i
            var neg = false
            if t[j] == "moins", j + 1 < t.count, number(in: t, at: j + 1) != nil {
                neg = true
                j += 1
            }

            // « demi-heure », « quart d'heure » sans nombre.
            if let fr = fractionUnit(in: t, at: j) {
                total += fr.seconds
                found = true
                if neg { negative = true }
                for k in i..<(j + fr.length) { used.insert(k) }
                lastUnit = nil
                i = j + fr.length
                lastEnd = i
                continue
            }

            if let num = number(in: t, at: j) {
                let value = num.value
                let nLen = num.length
                let k = j + nLen
                // nombre + unité
                if k < t.count, let u = unitSeconds[t[k]] {
                    total += value * u
                    found = true
                    if neg { negative = true }
                    for x in i...k { used.insert(x) }
                    lastUnit = u
                    i = k + 1
                    lastEnd = i
                    continue
                }
                // nombre + « demi » / « quart(s) d' » + unité
                if k < t.count, let fr = fractionUnit(in: t, at: k) {
                    total += value * fr.seconds
                    found = true
                    if neg { negative = true }
                    for x in i..<(k + fr.length) { used.insert(x) }
                    lastUnit = nil
                    i = k + fr.length
                    lastEnd = i
                    continue
                }
                // nombre nu juste après un composant : « 1 h 30 » → minutes, « 2 min 30 » → secondes.
                let isArticle = t[j] == "un" || t[j] == "une"
                if let u = lastUnit, u > 1, !isArticle, !neg, adjacentToLast(j), value < 60 {
                    total += value * (u / 60)
                    found = true
                    for x in i..<k { used.insert(x) }
                    if j == lastEnd + 1 { used.insert(lastEnd) }   // le « et » intercalé
                    lastUnit = u / 60
                    i = k
                    lastEnd = i
                    continue
                }
                i = j + max(1, nLen)
                continue
            }
            i += 1
        }
        guard found else { return nil }
        return DurationMatch(seconds: negative ? -total : total, used: used)
    }

    /// « demi heure » → 1800 ; « quart d heure » / « quarts d heure » → 900 (par quart). Renvoie (secondes, longueur).
    private static func fractionUnit(in t: [String], at j: Int) -> (seconds: Double, length: Int)? {
        guard j < t.count else { return nil }
        let w = t[j]
        if w == "demi" || w == "demie", j + 1 < t.count, let u = unitSeconds[t[j + 1]] {
            return (seconds: 0.5 * u, length: 2)
        }
        if w == "quart" || w == "quarts" {
            var k = j + 1
            if k < t.count && (t[k] == "d" || t[k] == "de") { k += 1 }
            if k < t.count, let u = unitSeconds[t[k]] {
                return (seconds: 0.25 * u, length: k - j + 1)
            }
        }
        return nil
    }

    /// Nombre nu (chiffres ou lettres, pas l'article « un/une ») pour « minuteur de 10 ». Signé.
    private static func bareNumber(_ t: [String]) -> Double? {
        var i = 0
        while i < t.count {
            if t[i] == "un" || t[i] == "une" { i += 1; continue }
            var j = i
            var neg = false
            if t[j] == "moins", j + 1 < t.count { neg = true; j += 1 }
            if let num = number(in: t, at: j) {
                return neg ? -num.value : num.value
            }
            i = j + 1
        }
        return nil
    }

    // MARK: - Nombres

    static let unitNumbers: [String: Int] = [
        "zero": 0, "un": 1, "une": 1, "deux": 2, "trois": 3, "quatre": 4, "cinq": 5, "six": 6, "sept": 7,
        "huit": 8, "neuf": 9, "dix": 10, "onze": 11, "douze": 12, "treize": 13, "quatorze": 14,
        "quinze": 15, "seize": 16,
    ]
    static let tensNumbers: [String: Int] = [
        "vingt": 20, "vingts": 20, "trente": 30, "quarante": 40, "cinquante": 50, "soixante": 60,
    ]

    /// Nombre à la position `j` : chiffres (« 5 », « 1.5 ») ou lettres (« vingt et un », « quatre vingt dix »,
    /// « soixante douze », « cent vingt »). Renvoie (valeur, nombre de mots consommés).
    static func number(in t: [String], at j: Int) -> (value: Double, length: Int)? {
        guard j < t.count else { return nil }
        let first = t[j]
        if let c = first.first, isDigit(c) {
            guard let v = Double(first), v.isFinite else { return nil }
            return (value: v, length: 1)
        }
        var value = 0
        var any = false
        var k = j
        loop: while k < t.count {
            let w = t[k]
            if w == "et", any, k + 1 < t.count {
                let r = value % 100
                let next = t[k + 1]
                if (next == "un" || next == "une") && [20, 30, 40, 50, 60].contains(r) {
                    value += 1; k += 2; continue
                }
                if next == "onze" && r == 60 {
                    value += 11; k += 2; continue
                }
                break loop
            }
            if let u = unitNumbers[w] {
                if !any {
                    value = u; any = true; k += 1
                    if u == 0 { break loop }
                    continue
                }
                let r = value % 100
                let ok: Bool
                if r == 0 && value >= 100 {
                    ok = true                                           // cent deux
                } else if (r == 10 || r == 70 || r == 90) && (7...9).contains(u) {
                    ok = true                                           // dix-sept, soixante-dix-sept
                } else if [20, 30, 40, 50].contains(r) && (1...9).contains(u) {
                    ok = true                                           // vingt-deux
                } else if (r == 60 || r == 80) && (1...19).contains(u) {
                    ok = true                                           // soixante-douze, quatre-vingt-dix
                } else {
                    ok = false
                }
                if ok { value += u; k += 1; continue }
                break loop
            }
            if let tv = tensNumbers[w] {
                let r = value % 100
                if tv == 20 && any && r == 4 { value += 76; k += 1; continue }   // quatre-vingt(s)
                if !any { value = tv; any = true; k += 1; continue }
                if r == 0 && value >= 100 { value += tv; k += 1; continue }
                break loop
            }
            if w == "cent" || w == "cents" {
                if !any { value = 100; any = true; k += 1; continue }
                if value > 0 && value < 10 { value *= 100; k += 1; continue }
                break loop
            }
            break loop
        }
        return any ? (value: Double(value), length: k - j) : nil
    }

    // MARK: - Lexique

    static let timerWords: Set<String> = [
        "minuteur", "minuteurs", "minuterie", "timer", "timers", "chrono", "chronometre", "decompte",
        "rebours", "alarme", "sonnerie",
    ]
    static let startVerbs: Set<String> = [
        "lance", "lancer", "lances", "lancez", "relance", "relancer", "demarre", "demarrer", "demarrez",
        "mets", "met", "mettre", "mettez", "regle", "regler", "reglez", "programme", "programmer",
        "programmez", "active", "activer", "commence", "commencer", "cree", "creer", "start", "fais",
        "faire", "faites", "part", "compte", "compter", "rappelle", "rappeler", "previens", "prevenir",
        "nouveau", "nouvel", "chronometre",
    ]
    static let cancelVerbs: Set<String> = [
        "annule", "annuler", "annulez", "annulation", "stop", "stoppe", "stopper", "stoppez",
        "arrete", "arreter", "arretez", "supprime", "supprimer", "supprimez", "coupe", "couper",
        "enleve", "enlever", "retire", "retirer", "efface", "effacer", "eteins", "eteindre",
    ]
    static let stopVerbs: Set<String> = [
        "arrete", "arreter", "arretez", "stop", "stoppe", "stopper", "coupe", "couper", "desactive",
        "desactiver", "eteins", "eteindre", "cesse", "suspends",
    ]
    static let restartVerbs: Set<String> = [
        "relance", "relancer", "redemarre", "redemarrer", "active", "activer", "reactive", "reactiver",
        "rallume", "rallumer", "lance", "lancer", "demarre", "demarrer", "remets", "allume", "allumer",
    ]
    static let pauseWords: Set<String> = ["pause", "suspends", "suspend", "suspendre", "fige", "figer", "gele"]
    static let resumeWords: Set<String> = [
        "reprends", "reprendre", "reprend", "reprenez", "reprise", "continue", "continuer", "continuez",
        "resume", "play",
    ]
    static let analysisWords: Set<String> = [
        "analyse", "analyser", "analyses", "analysis", "vision", "detection", "detecter", "regarder",
        "camera", "perception", "suivi", "suivre", "reconnaissance", "observation", "observer", "scan",
        "scanner",
    ]
    static let selectionWords: Set<String> = ["selection", "selectionne", "objet", "cible", "choix", "pointage"]
    static let clearWords: Set<String> = [
        "efface", "effacer", "effacez", "oublie", "oublier", "oubliez", "deselectionne", "deselectionner",
        "deselection", "reset", "reinitialise", "reinitialiser", "raz", "lache", "relache",
    ]
    static let helpWords: Set<String> = [
        "aide", "aider", "aidez", "help", "commandes", "commande", "fonctionnalites", "fonctions",
        "capacites", "tuto", "tutoriel",
    ]
    static let usageWords: Set<String> = [
        "sert", "servir", "servent", "sers", "utilite", "usage", "utilisation", "utilise", "utiliser",
        "utilisent", "fonction",
    ]
    static let sceneWords: Set<String> = [
        "vois", "voit", "voyez", "vu", "decris", "decrire", "decrit", "decrivez", "description", "scene",
        "gestes", "geste", "autour", "memoire", "contexte", "mains", "regardes",
    ]
    static let identifyWords: Set<String> = [
        "quoi", "koi", "identifie", "identifier", "identifies", "identifiez", "identification",
        "reconnais", "reconnait", "reconnaitre", "kesako", "quesaco", "kezako",
    ]
    static let confirmCore: Set<String> = [
        "oui", "ouais", "ouaip", "ok", "okay", "okey", "accord", "confirme", "confirmer", "confirmez",
        "confirmation", "vas", "go", "valide", "valider", "validez", "yes", "yep", "remplace", "remplacer",
        "remplacez", "parfait", "carrement", "absolument", "evidemment", "volontiers", "exactement",
        "entendu", "affirmatif",
    ]
    static let denyCore: Set<String> = [
        "non", "nan", "nope", "no", "laisse", "laisser", "laissez", "tomber", "garde", "garder", "gardez",
        "negatif", "jamais", "pas", "surtout",
    ]
    static let replyFillers: Set<String> = [
        "d", "y", "c", "est", "bon", "bien", "sur", "merci", "s", "il", "te", "vous", "plait", "svp", "stp",
        "le", "la", "l", "fais", "faites", "alors", "euh", "bah", "ben", "allez", "tout", "a", "fait",
        "cela", "ca", "maintenant", "ancien", "actuel", "celui", "ci", "plutot", "rien", "comme",
    ]
    static let confirmLeading: Set<String> = ["oui", "ouais", "ok", "okay", "yes", "daccord"]
    static let denyLeading: Set<String> = ["non", "nan", "no"]
    static let durationFillers: Set<String> = [
        "de", "d", "pendant", "dans", "pour", "en", "s", "il", "te", "plait", "svp", "stp", "et", "a",
        "environ", "juste", "seulement", "tout", "pile",
    ]
}
