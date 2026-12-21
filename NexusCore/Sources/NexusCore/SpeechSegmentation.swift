import Foundation

// MARK: - v0.5 voix — segmentation de la parole et fusion « Apple rapide + Whisper précis »
//
// Schéma hybride des sous-titres :
//  1. le moteur d'Apple (SpeechAnalyzer) affiche tout de suite un texte provisoire (volatil puis finalisé) ;
//  2. un détecteur d'activité vocale (énergie, bruit de fond adaptatif) découpe l'audio en segments ;
//  3. chaque segment terminé est retranscrit par Whisper (sur l'appareil) ;
//  4. le texte de Whisper REMPLACE le texte d'Apple de ce segment (repérage par les horodatages) ;
//     si Whisper échoue, tarde ou produit un texte douteux, le texte d'Apple est gardé.
// Tout est pur (Foundation) et testé ; l'horloge est celle du micro partagé (secondes d'audio capté).
// Aucune distinction des voix : un segment est seulement « de la parole entre deux silences ».

// MARK: - Parole horodatée

/// Morceau de transcription horodaté (un mot, ou un groupe si le moteur ne donne pas les mots).
public struct TimedSpeech: Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        let s = start.isFinite ? start : 0
        self.start = s
        self.end = end.isFinite ? max(s, end) : s
    }

    public var mid: Double { (start + end) / 2 }

    /// Texte joint (espaces simples) d'une suite de morceaux.
    public static func joined(_ parts: [TimedSpeech]) -> String {
        CaptionText.clean(parts.map(\.text).joined(separator: " "))
    }
}

// MARK: - Détection d'activité vocale

public struct SpeechActivityConfig: Equatable, Sendable {
    /// Niveau minimal (dBFS) pour parler de voix, quel que soit le bruit de fond.
    public var minSpeechLevelDB: Double = -52
    /// Marge au-dessus du bruit de fond estimé (dB).
    public var marginDB: Double = 9
    /// Voix continue nécessaire pour ouvrir un segment (s).
    public var startDuration: Double = 0.12
    /// Silence qui ferme un segment (s).
    public var endSilence: Double = 0.65
    /// Marge ajoutée avant le début détecté (attaque des mots) (s).
    public var preRoll: Double = 0.30
    /// Marge ajoutée après la dernière voix (s).
    public var postRoll: Double = 0.20
    /// Segment coupé de force au-delà (s) : Whisper travaille par fenêtres de 30 s, la latence reste bornée.
    public var maxSegment: Double = 14
    /// Segment plus court ignoré (clic, toux) (s).
    public var minSegment: Double = 0.35
    /// Bruit de fond initial (dBFS).
    public var initialNoiseDB: Double = -60

    public init() {}
}

public enum SpeechActivityEvent: Equatable, Sendable {
    /// Début de parole ; `at` inclut le pré-roulement.
    case speechStarted(at: Double)
    /// Segment terminé (silence) ou coupé de force (`forced`, la parole continue dans un nouveau segment).
    case segment(start: Double, end: Double, forced: Bool)
    /// Le segment ouvert était trop court : abandonné.
    case discarded
}

/// Détecteur d'activité vocale par énergie, à bruit de fond adaptatif. Une trame = un tampon du micro.
public struct SpeechActivityDetector: Sendable {
    public var config: SpeechActivityConfig
    public private(set) var noiseFloorDB: Double
    public private(set) var isSpeaking = false
    /// Début (avec pré-roulement) du segment ouvert.
    public private(set) var openStart: Double?

    private var candidateStart: Double?
    private var speechStart: Double = 0
    private var lastVoiceEnd: Double = 0

    public init(config: SpeechActivityConfig = SpeechActivityConfig()) {
        self.config = config
        self.noiseFloorDB = config.initialNoiseDB
    }

    public static func decibels(rms: Double) -> Double {
        guard rms.isFinite, rms > 1e-9 else { return -180 }
        return 20 * log10(rms)
    }

    /// Seuil de voix courant (dBFS).
    public var thresholdDB: Double { max(config.minSpeechLevelDB, noiseFloorDB + config.marginDB) }

    public mutating func reset() {
        noiseFloorDB = config.initialNoiseDB
        isSpeaking = false
        openStart = nil
        candidateStart = nil
        speechStart = 0
        lastVoiceEnd = 0
    }

    /// Traite une trame : `rms` linéaire (0…1), `start` et `duration` en secondes.
    public mutating func process(rms: Double, start: Double, duration: Double) -> [SpeechActivityEvent] {
        let level = Self.decibels(rms: rms)
        let end = start + max(0, duration)
        let voiced = level >= thresholdDB
        adaptNoise(level: level, voiced: voiced)
        var events: [SpeechActivityEvent] = []

        if voiced {
            if !isSpeaking {
                if candidateStart == nil { candidateStart = start }
                if let c = candidateStart, end - c >= config.startDuration {
                    isSpeaking = true
                    speechStart = c
                    let open = max(0, c - config.preRoll)
                    openStart = open
                    events.append(.speechStarted(at: open))
                }
            }
            lastVoiceEnd = end
            if isSpeaking, let open = openStart, end - open >= config.maxSegment {
                // Coupe forcée : la parole continue dans un nouveau segment (sans pré-roulement : pas de doublon).
                events.append(.segment(start: open, end: end, forced: true))
                openStart = end
                speechStart = end
                events.append(.speechStarted(at: end))
            }
        } else {
            if !isSpeaking {
                candidateStart = nil
            } else if end - lastVoiceEnd >= config.endSilence {
                events.append(contentsOf: close())
            }
        }
        return events
    }

    /// Arrêt du micro : ferme le segment ouvert s'il y en a un.
    public mutating func flush() -> [SpeechActivityEvent] {
        guard isSpeaking else {
            candidateStart = nil
            return []
        }
        return close()
    }

    private mutating func close() -> [SpeechActivityEvent] {
        let open = openStart ?? max(0, speechStart - config.preRoll)
        isSpeaking = false
        openStart = nil
        candidateStart = nil
        if lastVoiceEnd - speechStart >= config.minSegment {
            return [.segment(start: open, end: lastVoiceEnd + config.postRoll, forced: false)]
        }
        return [.discarded]
    }

    private mutating func adaptNoise(level: Double, voiced: Bool) {
        guard level > -170 else { return }
        if level < noiseFloorDB {
            // Le bruit baisse : suivi rapide.
            noiseFloorDB += (level - noiseFloorDB) * 0.3
        } else if !voiced {
            noiseFloorDB += (level - noiseFloorDB) * 0.05
        } else {
            // Voix : montée très lente (bruit fort et continu, ex. ventilation).
            noiseFloorDB += (level - noiseFloorDB) * 0.002
        }
        noiseFloorDB = min(-25, max(-90, noiseFloorDB))
    }
}

// MARK: - Filtre des textes de Whisper

/// Nettoyage et rejet des « hallucinations » classiques de Whisper (texte inventé sur un silence ou du bruit).
public enum WhisperTextFilter {
    /// Phrases (repliées, sans accents) typiques des sous-titres d'entraînement, jamais dites en vrai ici.
    public static let hallucinationPhrases: [String] = [
        "amara.org", "sous-titres realises par", "sous-titrage st", "sous-titrage societe radio-canada",
        "sous-titres par", "merci d'avoir regarde", "abonnez-vous", "n'oubliez pas de vous abonner",
        "sous-titrage fr", "transcription par", "subtitles by", "thanks for watching",
    ]

    /// Texte nettoyé (balises [Musique], (rires), ♪ retirés ; répétitions en boucle repliées), nil si vide ou douteux.
    public static func clean(_ raw: String) -> String? {
        var text = removeBracketed(raw)
        text = text.replacingOccurrences(of: "♪", with: " ")
            .replacingOccurrences(of: "*", with: " ")
        text = CaptionText.clean(text)
        guard !text.isEmpty else { return nil }
        let folded = CaptionText.fold(text)
        for phrase in hallucinationPhrases where folded.contains(phrase) {
            return nil
        }
        text = collapseRepeats(text)
        guard CaptionText.wordCount(text) > 0 else { return nil }
        return text
    }

    /// Retire `[…]` et `(…)` (annotations de Whisper : « [Musique] », « (applaudissements) »).
    static func removeBracketed(_ text: String) -> String {
        var out = ""
        var depth = 0
        for c in text {
            if c == "[" || c == "(" {
                depth += 1
            } else if c == "]" || c == ")" {
                if depth > 0 { depth -= 1 } else { out.append(c) }
            } else if depth == 0 {
                out.append(c)
            }
        }
        return out
    }

    /// Un même mot répété plus de 3 fois de suite est ramené à 3 (boucle de décodage).
    static func collapseRepeats(_ text: String) -> String {
        var words: [Substring] = []
        var run = 0
        var last = ""
        for w in text.split(separator: " ") {
            let key = CaptionText.fold(String(w)).trimmingCharacters(in: .punctuationCharacters)
            if key == last && !key.isEmpty {
                run += 1
            } else {
                run = 1
                last = key
            }
            if run <= 3 { words.append(w) }
        }
        return words.joined(separator: " ")
    }
}

// MARK: - Fusion hybride

public struct HybridCaptionConfig: Equatable, Sendable {
    /// Au-delà (s après la fin du segment), un segment non corrigé garde le texte d'Apple.
    public var maxRefineDelay: Double = 6
    /// Débit maximal plausible (mots/s) d'un texte de Whisper.
    public var maxWordsPerSecond: Double = 6
    /// Whisper ne peut pas produire plus de mots que `appleWords × maxWordsRatio + slack`.
    public var maxWordsRatio: Double = 3
    public var wordsSlack: Int = 6
    /// Segment trop court pour accepter un texte de Whisper qu'Apple n'a pas entendu (s).
    public var minSegmentForWhisperOnly: Double = 0.6

    public init() {}
}

/// Texte à ajouter à la transcription (`CaptionTranscript.commit`).
public struct HybridCaptionCommit: Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    /// Vrai si le texte vient de Whisper (corrigé), faux si c'est celui d'Apple.
    public var refined: Bool

    public init(text: String, start: Double, end: Double, refined: Bool) {
        self.text = text
        self.start = start
        self.end = end
        self.refined = refined
    }
}

/// Fusionne le texte provisoire d'Apple et les corrections de Whisper, segment par segment, dans l'ordre.
public struct HybridCaptionMerger: Sendable {

    public enum WindowState: Equatable, Sendable {
        /// Parole en cours.
        case open
        /// Segment fermé, correction demandée à `since`.
        case waiting(since: Double)
        case refined(String)
        case failed
    }

    public struct Window: Equatable, Sendable {
        public let id: Int
        public var start: Double
        /// nil tant que la parole continue.
        public var end: Double?
        public var state: WindowState

        public func covers(_ t: Double) -> Bool {
            t >= start && t <= (end ?? .infinity)
        }
    }

    public var config: HybridCaptionConfig
    public private(set) var windows: [Window] = []
    /// Mots finalisés par Apple, pas encore passés dans la transcription.
    public private(set) var finals: [TimedSpeech] = []
    /// Mots volatils d'Apple (remplacés à chaque mise à jour).
    public private(set) var volatileWords: [TimedSpeech] = []
    /// Tout mot dont le milieu est ≤ à cette heure est déjà traité (affiché ou remplacé).
    public private(set) var committedUntil: Double = -.infinity
    public private(set) var refinedCount = 0
    public private(set) var keptAppleCount = 0
    private var nextWindowID = 1

    public init(config: HybridCaptionConfig = HybridCaptionConfig()) {
        self.config = config
    }

    public var openWindow: Window? { windows.last.flatMap { $0.state == .open ? $0 : nil } }

    public func window(id: Int) -> Window? { windows.first { $0.id == id } }

    // MARK: Segments (détection d'activité vocale)

    /// Début de parole : ouvre un segment (sans effet si un segment est déjà ouvert). Renvoie son identifiant.
    @discardableResult
    public mutating func speechStarted(at t: Double) -> Int {
        if let open = openWindow { return open.id }
        let start = max(t, committedUntil)
        let w = Window(id: nextWindowID, start: start, end: nil, state: .open)
        nextWindowID += 1
        windows.append(w)
        return w.id
    }

    /// Segment fermé : renvoie l'identifiant à faire corriger par Whisper (nil si déjà dépassé).
    public mutating func speechEnded(start: Double, end: Double, now: Double) -> Int? {
        guard end > committedUntil else {
            if let i = windows.lastIndex(where: { $0.state == .open }) { windows.remove(at: i) }
            return nil
        }
        if let i = windows.lastIndex(where: { $0.state == .open }) {
            windows[i].end = max(windows[i].start, end)
            windows[i].state = .waiting(since: now)
            return windows[i].id
        }
        let s = max(start, committedUntil)
        let w = Window(id: nextWindowID, start: s, end: max(s, end), state: .waiting(since: now))
        nextWindowID += 1
        windows.append(w)
        return w.id
    }

    /// Segment trop court (clic, toux) : retiré ; ses éventuels mots d'Apple seront gardés tels quels.
    public mutating func discardOpenWindow() {
        if let i = windows.lastIndex(where: { $0.state == .open }) { windows.remove(at: i) }
    }

    // MARK: Texte d'Apple

    /// Nouveau texte volatil d'Apple (remplace le précédent).
    public mutating func appleVolatile(_ words: [TimedSpeech]) {
        volatileWords = words.filter { !CaptionText.clean($0.text).isEmpty }
    }

    /// Texte finalisé d'Apple couvrant l'audio jusqu'à `rangeEnd` : le volatil de cette plage est retiré.
    public mutating func appleFinal(_ words: [TimedSpeech], rangeEnd: Double) {
        let cut = words.map(\.end).max().map { max($0, rangeEnd) } ?? rangeEnd
        volatileWords.removeAll { $0.mid <= cut }
        let fresh = words.filter { $0.mid > committedUntil && !CaptionText.clean($0.text).isEmpty }
        finals.append(contentsOf: fresh)
        finals.sort { $0.start < $1.start }
    }

    // MARK: Corrections de Whisper

    public mutating func refined(id: Int, text: String) {
        guard let i = windows.firstIndex(where: { $0.id == id }) else { return }
        if case .waiting = windows[i].state {
            windows[i].state = .refined(text)
        }
    }

    public mutating func refinementFailed(id: Int) {
        guard let i = windows.firstIndex(where: { $0.id == id }) else { return }
        if case .waiting = windows[i].state {
            windows[i].state = .failed
        }
    }

    // MARK: Sortie

    /// Ce qui peut être ajouté à la transcription maintenant, dans l'ordre chronologique.
    public mutating func flush(now: Double) -> [HybridCaptionCommit] {
        var out: [HybridCaptionCommit] = []
        while true {
            guard let w = windows.first else {
                // Aucun segment : le texte finalisé d'Apple passe tel quel.
                if let c = commitFinals(where: { _ in true }) { out.append(c) }
                break
            }
            // Mots finalisés avant ce segment (parole non détectée) : texte d'Apple.
            if let c = commitFinals(where: { $0.mid < w.start }) { out.append(c) }

            switch w.state {
            case .open:
                return out
            case .waiting(let since):
                guard now - since >= config.maxRefineDelay else { return out }
                windows[0].state = .failed
                continue
            case .refined(let raw):
                windows.removeFirst()
                let covered = finals.filter { w.covers($0.mid) }
                let appleWords = (covered + volatileWords.filter { w.covers($0.mid) && $0.mid > committedUntil })
                    .reduce(0) { $0 + CaptionText.wordCount($1.text) }
                if let text = accept(raw, window: w, appleWords: appleWords) {
                    finals.removeAll { w.covers($0.mid) }
                    let end = w.end ?? w.start
                    out.append(HybridCaptionCommit(text: text, start: w.start, end: end, refined: true))
                    committedUntil = max(committedUntil, end)
                    refinedCount += 1
                } else {
                    keptAppleCount += 1
                    if let c = commitFinals(where: { w.covers($0.mid) }) { out.append(c) }
                }
            case .failed:
                windows.removeFirst()
                keptAppleCount += 1
                if let c = commitFinals(where: { w.covers($0.mid) }) { out.append(c) }
            }
        }
        return out
    }

    /// Arrêt : les segments non corrigés gardent le texte d'Apple, tout le finalisé est rendu.
    public mutating func finishAll(now: Double) -> [HybridCaptionCommit] {
        for i in windows.indices {
            switch windows[i].state {
            case .open, .waiting:
                windows[i].state = .failed
                if windows[i].end == nil { windows[i].end = .infinity }
            case .refined, .failed:
                break
            }
        }
        var out = flush(now: now)
        if let c = commitFinals(where: { _ in true }) { out.append(c) }
        windows.removeAll()
        volatileWords.removeAll()
        return out
    }

    public mutating func reset() {
        windows.removeAll()
        finals.removeAll()
        volatileWords.removeAll()
        committedUntil = -.infinity
        refinedCount = 0
        keptAppleCount = 0
    }

    /// Texte provisoire à afficher (traîne volatile de la transcription) : corrections en attente d'un segment
    /// antérieur, mots d'Apple non encore remplacés. nil si rien.
    public var display: TimedSpeech? {
        var parts: [TimedSpeech] = []
        let refinedWindows = windows.compactMap { w -> (Window, String)? in
            if case .refined(let t) = w.state, let clean = WhisperTextFilter.clean(t) { return (w, clean) }
            return nil
        }
        for (w, text) in refinedWindows {
            parts.append(TimedSpeech(text: text, start: w.start, end: w.end ?? w.start))
        }
        let apple = (finals + volatileWords).filter { word in
            word.mid > committedUntil && !refinedWindows.contains { $0.0.covers(word.mid) }
        }
        parts.append(contentsOf: apple)
        guard !parts.isEmpty else { return nil }
        parts.sort { $0.start < $1.start }
        let text = TimedSpeech.joined(parts)
        guard !text.isEmpty else { return nil }
        return TimedSpeech(text: text, start: parts.first!.start, end: parts.map(\.end).max() ?? parts.first!.end)
    }

    // MARK: Interne

    private mutating func commitFinals(where predicate: (TimedSpeech) -> Bool) -> HybridCaptionCommit? {
        let chosen = finals.filter(predicate)
        guard !chosen.isEmpty else { return nil }
        finals.removeAll(where: predicate)
        let text = TimedSpeech.joined(chosen)
        committedUntil = max(committedUntil, chosen.map(\.mid).max() ?? committedUntil)
        guard !text.isEmpty else { return nil }
        return HybridCaptionCommit(text: text, start: chosen.first!.start,
                                   end: chosen.map(\.end).max() ?? chosen.first!.end, refined: false)
    }

    /// Texte de Whisper retenu (nettoyé), ou nil s'il est douteux → texte d'Apple gardé.
    func accept(_ raw: String, window w: Window, appleWords: Int) -> String? {
        guard let text = WhisperTextFilter.clean(raw) else { return nil }
        let words = CaptionText.wordCount(text)
        let duration = max(0.1, (w.end ?? w.start) - w.start)
        if Double(words) > max(3, duration * config.maxWordsPerSecond) { return nil }
        if appleWords == 0 {
            return duration >= config.minSegmentForWhisperOnly ? text : nil
        }
        if Double(words) > Double(appleWords) * config.maxWordsRatio + Double(config.wordsSlack) { return nil }
        return text
    }
}

// MARK: - Choix du modèle Whisper selon l'appareil

/// Modèle Whisper Core ML (dépôt argmaxinc/whisperkit-coreml, licence MIT). Tailles mesurées sur le dépôt
/// (somme des fichiers, décembre 2026). La mémoire vive est une estimation à mesurer sur l'appareil.
public struct WhisperModelOption: Equatable, Sendable, Identifiable {
    public let variant: String
    public let title: String
    public let detail: String
    public let downloadMB: Int
    public let estimatedMemoryMB: Int

    public var id: String { variant }

    public init(variant: String, title: String, detail: String, downloadMB: Int, estimatedMemoryMB: Int) {
        self.variant = variant
        self.title = title
        self.detail = detail
        self.downloadMB = downloadMB
        self.estimatedMemoryMB = estimatedMemoryMB
    }
}

public enum WhisperDeviceClass: String, Equatable, Sendable {
    /// iPad / Mac à puce M (M1 et plus récents).
    case appleSiliconM
    /// A16 et plus récents (iPhone 14 Pro…, iPad mini A17 Pro).
    case recentA
    /// A14, A15 (iPhone 12, 13…).
    case midA
    /// A13 et plus anciens.
    case oldA
    /// Simulateur ou identifiant inconnu.
    case unknown
}

public enum WhisperModelCatalog {
    public static let largeTurbo = WhisperModelOption(
        variant: "openai_whisper-large-v3-v20240930_626MB",
        title: "Whisper Large v3 Turbo (compressé)",
        detail: "Le plus précis. Conseillé sur iPad à puce M.",
        downloadMB: 627, estimatedMemoryMB: 900)
    public static let small = WhisperModelOption(
        variant: "openai_whisper-small",
        title: "Whisper Small",
        detail: "Bon compromis pour iPhone. Plus lent et moins précis que Large.",
        downloadMB: 487, estimatedMemoryMB: 600)
    public static let base = WhisperModelOption(
        variant: "openai_whisper-base",
        title: "Whisper Base",
        detail: "Léger et rapide, mais souvent moins précis en français que la reconnaissance d'Apple.",
        downloadMB: 147, estimatedMemoryMB: 250)

    public static let all: [WhisperModelOption] = [largeTurbo, small, base]

    public static func option(variant: String) -> WhisperModelOption? {
        all.first { $0.variant == variant }
    }

    /// Classe de puce d'après l'identifiant matériel (« iPad16,3 », « iPhone13,2 »), comme la table de
    /// compatibilité de WhisperKit (config.json du dépôt de modèles).
    public static func deviceClass(_ identifier: String) -> WhisperDeviceClass {
        let id = identifier.trimmingCharacters(in: .whitespaces)
        // Exceptions A-series parmi des préfixes M.
        let recentExceptions: Set<String> = ["iPad15,7", "iPad15,8", "iPad16,1", "iPad16,2"]
        if recentExceptions.contains(id) { return .recentA }
        let midExceptions: Set<String> = ["iPad13,1", "iPad13,2", "iPad13,18", "iPad13,19", "iPad14,1", "iPad14,2"]
        if midExceptions.contains(id) { return .midA }
        if id.hasPrefix("Mac") || id.hasPrefix("MacBook") || id.hasPrefix("iMac") { return .appleSiliconM }
        if id.hasPrefix("iPad"), let major = majorNumber(id, prefix: "iPad") {
            if major >= 13 { return .appleSiliconM }     // iPad13,4+ (M1), iPad14,3+ (M2), iPad15/16 (M3, M4)
            if major == 12 { return .oldA }
            return .oldA
        }
        if id.hasPrefix("iPhone"), let major = majorNumber(id, prefix: "iPhone") {
            if major >= 15 { return .recentA }           // iPhone15,x = iPhone 14 Pro (A16) et plus récents
            if major >= 13 { return .midA }              // iPhone13 (A14), iPhone14 (A15)
            return .oldA
        }
        return .unknown
    }

    /// Modèles proposés, le conseillé en premier.
    public static func options(deviceIdentifier: String, physicalMemoryGB: Double) -> [WhisperModelOption] {
        switch deviceClass(deviceIdentifier) {
        case .appleSiliconM:
            return [largeTurbo, small, base]
        case .recentA:
            return physicalMemoryGB >= 7.0 ? [largeTurbo, small, base] : [small, base]
        case .midA:
            return [small, base]
        case .oldA, .unknown:
            return [base]
        }
    }

    public static func recommended(deviceIdentifier: String, physicalMemoryGB: Double) -> WhisperModelOption {
        options(deviceIdentifier: deviceIdentifier, physicalMemoryGB: physicalMemoryGB).first ?? base
    }

    private static func majorNumber(_ id: String, prefix: String) -> Int? {
        let rest = id.dropFirst(prefix.count)
        let digits = rest.prefix { $0.isNumber }
        return Int(digits)
    }
}
