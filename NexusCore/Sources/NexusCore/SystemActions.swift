import Foundation

// v0.5 système — table des actions système, partagée par l'interface tactile, les raccourcis clavier
// (lot 5), les commandes vocales « Nexus, … » (lot 2) et les gestes de la main (SystemGestures).
// Tout est déterministe : aucune sortie de modèle n'est interprétée comme une action.

// MARK: - Actions

public enum SystemAction: Equatable, Hashable, Sendable {
    // Navigation du système
    case showHome
    case showSwitcher
    case showControlCenter
    /// Retour : ferme le panneau système affiché (accueil, sélecteur, centre de contrôle) ou la suggestion.
    case dismiss
    case openApp(NexusAppID)
    case closeApp(NexusAppID)
    case closeFocusedApp
    /// Appli utilisée juste avant (comme ⌘⇥).
    case nextApp
    case previousApp
    /// Navigation dans une grille (accueil, sélecteur) au clavier ou au geste.
    case moveFocus(Int)
    case activateFocused

    // Vision et caméra
    case toggleAnalysis
    case switchCamera
    case startCamera
    case stopCamera
    case analyzePhoto
    case toggleDemo
    case clearSelection
    case askWhatIsIt
    case askWhatFor
    case analyzeSelection
    /// Sélectionne l'objet suivi `id` puis ouvre son analyse (suggestion « Analyser »).
    case analyzeObject(Int)
    case teachSelection

    // Applis à bascule
    case toggleCaptions
    case toggleGaze
    case calibrateGaze

    // Suggestions
    case acceptSuggestion
    case dismissSuggestion
    case setSuggestions(Bool)

    // Développeur
    case captureDiagnostic
    case togglePerformancePanel
}

// MARK: - Raccourcis clavier

public enum KeyModifier: String, CaseIterable, Sendable, Hashable, Comparable {
    case control, option, shift, command

    /// Ordre d'affichage macOS : ⌃ ⌥ ⇧ ⌘.
    public static func < (l: KeyModifier, r: KeyModifier) -> Bool {
        let order: [KeyModifier] = [.control, .option, .shift, .command]
        return order.firstIndex(of: l)! < order.firstIndex(of: r)!
    }

    public var glyph: String {
        switch self {
        case .control: return "⌃"
        case .option: return "⌥"
        case .shift: return "⇧"
        case .command: return "⌘"
        }
    }
}

/// Combinaison de touches. `key` : un caractère minuscule (« h », « , », « 1 ») ou une touche nommée
/// (« escape », « return », « leftArrow », « rightArrow », « upArrow », « downArrow », « tab », « space »).
public struct KeyChord: Equatable, Hashable, Sendable {
    public let key: String
    public let modifiers: Set<KeyModifier>

    public init(_ key: String, _ modifiers: Set<KeyModifier> = []) {
        self.key = key
        self.modifiers = modifiers
    }

    public static let namedKeys: Set<String> = ["escape", "return", "leftArrow", "rightArrow", "upArrow", "downArrow", "tab", "space"]

    public var isNamedKey: Bool { Self.namedKeys.contains(key) }

    /// « ⌘⇧H », « ⎋ », « ⌘, ».
    public var display: String {
        let mods = modifiers.sorted().map(\.glyph).joined()
        let k: String
        switch key {
        case "escape": k = "⎋"
        case "return": k = "↩"
        case "leftArrow": k = "←"
        case "rightArrow": k = "→"
        case "upArrow": k = "↑"
        case "downArrow": k = "↓"
        case "tab": k = "⇥"
        case "space": k = "Espace"
        default: k = key.uppercased()
        }
        return mods + k
    }
}

// MARK: - Fiche d'une action

/// Métadonnées d'une action : libellé, symbole, phrases d'exemple, raccourci, geste.
public struct SystemActionInfo: Equatable, Sendable {
    public let action: SystemAction
    public let title: String
    public let symbol: String
    /// Exemples de phrases reconnues par `SystemCommandParser` (aide, documentation, tests).
    public let voiceExamples: [String]
    public let shortcut: KeyChord?
    /// Geste de la main équivalent (description française), nil si aucun.
    public let gesture: String?
    /// Seulement en mode développeur.
    public let isDeveloper: Bool

    public init(action: SystemAction, title: String, symbol: String, voiceExamples: [String] = [],
                shortcut: KeyChord? = nil, gesture: String? = nil, isDeveloper: Bool = false) {
        self.action = action
        self.title = title
        self.symbol = symbol
        self.voiceExamples = voiceExamples
        self.shortcut = shortcut
        self.gesture = gesture
        self.isDeveloper = isDeveloper
    }
}

public enum SystemActionCatalog {
    /// Gestes système (texte d'aide, identique à SystemGestureRecognizer).
    public static let palmHoldGesture = "Main ouverte immobile 1 s"
    public static let palmLongHoldGesture = "Main ouverte immobile 2 s"
    public static let palmSwipeGesture = "Main ouverte balayée à gauche ou à droite"
    public static let palmToFistGesture = "Fermer la main (poing)"
    public static let thumbsUpGesture = "Pouce levé 0,6 s"

    /// Raccourci « ouvrir l'appli » : ⌘⌥ + initiale (V, S, N, W, L, R) ; réglages ⌘, ; développeur ⌘⌥D.
    public static func openShortcut(_ id: NexusAppID) -> KeyChord {
        switch id {
        case .vision: return KeyChord("v", [.command, .option])
        case .captions: return KeyChord("s", [.command, .option])
        case .assistant: return KeyChord("n", [.command, .option])
        case .browser: return KeyChord("w", [.command, .option])
        case .readText: return KeyChord("l", [.command, .option])
        case .gaze: return KeyChord("r", [.command, .option])
        case .settings: return KeyChord(",", [.command])
        case .developer: return KeyChord("d", [.command, .option])
        }
    }

    /// Les actions principales, dans l'ordre de l'aide (une fiche par action ; les « ouvrir » de chaque appli inclus).
    public static var all: [SystemActionInfo] {
        var list: [SystemActionInfo] = [
            SystemActionInfo(action: .showHome, title: "Accueil", symbol: "circle.grid.2x2",
                             voiceExamples: ["Nexus, accueil", "retour à l'accueil"],
                             shortcut: KeyChord("h", [.command, .shift]), gesture: palmHoldGesture),
            SystemActionInfo(action: .showSwitcher, title: "Applis ouvertes", symbol: "square.stack",
                             voiceExamples: ["montre les applis ouvertes", "changer d'appli"],
                             shortcut: KeyChord("a", [.command, .option]), gesture: palmLongHoldGesture),
            SystemActionInfo(action: .showControlCenter, title: "Centre de contrôle", symbol: "switch.2",
                             voiceExamples: ["ouvre le centre de contrôle"],
                             shortcut: KeyChord("c", [.command, .option])),
            SystemActionInfo(action: .dismiss, title: "Retour", symbol: "chevron.backward",
                             voiceExamples: ["retour"], shortcut: nil, // v0.5 intégration : Échap est porté par KeyboardShortcuts (lot 5), qui appelle perform(.dismiss)
                             gesture: palmHoldGesture + " (panneau ouvert)"),
            SystemActionInfo(action: .nextApp, title: "Appli précédente", symbol: "arrow.left.arrow.right",
                             voiceExamples: ["appli précédente", "reviens à l'appli d'avant"],
                             shortcut: KeyChord("`", [.command])),
            SystemActionInfo(action: .closeFocusedApp, title: "Fermer l'appli", symbol: "xmark.square",
                             voiceExamples: ["ferme l'appli", "ferme ça"],
                             shortcut: KeyChord("w", [.command, .shift])),
            SystemActionInfo(action: .moveFocus(-1), title: "Élément précédent", symbol: "chevron.left",
                             shortcut: KeyChord("leftArrow"), gesture: palmSwipeGesture),
            SystemActionInfo(action: .moveFocus(1), title: "Élément suivant", symbol: "chevron.right",
                             shortcut: KeyChord("rightArrow"), gesture: palmSwipeGesture),
            SystemActionInfo(action: .activateFocused, title: "Ouvrir l'élément choisi", symbol: "return",
                             shortcut: KeyChord("return"), gesture: palmToFistGesture),
            SystemActionInfo(action: .toggleAnalysis, title: "Pause / reprise de l'analyse", symbol: "pause.fill",
                             voiceExamples: ["pause", "reprends"],
                             shortcut: KeyChord("p", [.command, .option])),
            SystemActionInfo(action: .switchCamera, title: "Changer de caméra", symbol: "arrow.triangle.2.circlepath.camera",
                             voiceExamples: ["change de caméra"]),
            SystemActionInfo(action: .stopCamera, title: "Arrêter la caméra", symbol: "stop.fill",
                             voiceExamples: ["arrête la caméra", "coupe la caméra"],
                             shortcut: KeyChord(".", [.command, .shift])),
            SystemActionInfo(action: .startCamera, title: "Relancer la caméra", symbol: "video.fill",
                             voiceExamples: ["allume la caméra"]),
            SystemActionInfo(action: .analyzePhoto, title: "Analyser une photo", symbol: "photo.on.rectangle.angled",
                             voiceExamples: ["analyse une photo"]),
            SystemActionInfo(action: .toggleDemo, title: "Mode démo", symbol: "play.rectangle",
                             voiceExamples: ["lance le mode démo"]),
            SystemActionInfo(action: .analyzeSelection, title: "Analyser l'objet", symbol: "sparkle.magnifyingglass",
                             voiceExamples: ["analyse l'objet", "analyse ça"]),
            SystemActionInfo(action: .teachSelection, title: "Apprendre l'objet", symbol: "graduationcap",
                             voiceExamples: ["apprends cet objet"]),
            SystemActionInfo(action: .toggleCaptions, title: "Sous-titres", symbol: "captions.bubble",
                             voiceExamples: []),
            SystemActionInfo(action: .toggleGaze, title: "Suivi du regard", symbol: "eye",
                             voiceExamples: []),
            SystemActionInfo(action: .calibrateGaze, title: "Calibrer le regard", symbol: "scope",
                             voiceExamples: ["calibre le regard"]),
            SystemActionInfo(action: .acceptSuggestion, title: "Accepter la suggestion", symbol: "checkmark.circle",
                             voiceExamples: ["oui, vas-y"], gesture: thumbsUpGesture),
            SystemActionInfo(action: .dismissSuggestion, title: "Ignorer la suggestion", symbol: "xmark.circle",
                             voiceExamples: ["ignore la suggestion"]),
            SystemActionInfo(action: .setSuggestions(false), title: "Désactiver les suggestions", symbol: "lightbulb.slash",
                             voiceExamples: ["désactive les suggestions"]),
            SystemActionInfo(action: .setSuggestions(true), title: "Activer les suggestions", symbol: "lightbulb",
                             voiceExamples: ["active les suggestions"]),
            SystemActionInfo(action: .captureDiagnostic, title: "Capture diagnostic", symbol: "doc.text.magnifyingglass",
                             voiceExamples: ["capture diagnostic"], shortcut: KeyChord("d", [.command, .shift]),
                             isDeveloper: true),
            SystemActionInfo(action: .togglePerformancePanel, title: "Panneau Performance", symbol: "speedometer",
                             voiceExamples: ["affiche la performance"], isDeveloper: true),
        ]
        for d in NexusAppRegistry.all {
            list.append(SystemActionInfo(action: .openApp(d.id), title: "Ouvrir \(d.title)", symbol: d.symbol,
                                         voiceExamples: ["ouvre \(d.title.lowercased())"],
                                         shortcut: openShortcut(d.id), isDeveloper: d.isDeveloper))
        }
        return list
    }

    /// Fiche d'une action (les actions sans fiche dédiée reçoivent un libellé générique).
    public static func info(for action: SystemAction) -> SystemActionInfo {
        if let found = all.first(where: { $0.action == action }) { return found }
        switch action {
        case .closeApp(let id):
            let d = NexusAppRegistry.descriptor(id)
            return SystemActionInfo(action: action, title: "Fermer \(d.title)", symbol: "xmark")
        case .analyzeObject:
            return SystemActionInfo(action: action, title: "Analyser l'objet", symbol: "sparkle.magnifyingglass")
        case .moveFocus(let step):
            return SystemActionInfo(action: action, title: step < 0 ? "Élément précédent" : "Élément suivant",
                                    symbol: step < 0 ? "chevron.left" : "chevron.right")
        default:
            return SystemActionInfo(action: action, title: "Action", symbol: "circle")
        }
    }

    /// Action associée à un raccourci, nil si aucun.
    public static func action(for chord: KeyChord) -> SystemAction? {
        all.first(where: { $0.shortcut == chord })?.action
    }

    /// Raccourcis attribués à plusieurs actions (doit rester vide : vérifié par les tests).
    public static func conflictingShortcuts() -> [KeyChord] {
        var seen: [KeyChord: Int] = [:]
        for info in all {
            if let s = info.shortcut { seen[s, default: 0] += 1 }
        }
        return seen.filter { $0.value > 1 }.map { $0.key }
    }
}

// MARK: - Texte normalisé

public enum SystemText {
    /// Clé de comparaison : minuscules, sans accents, apostrophes et tirets → espaces, espaces simples.
    /// « Ouvre l'écran d'accueil ! » → « ouvre l ecran d accueil ».
    public static func key(_ text: String) -> String {
        let n = CommandParser.normalize(text)
            .replacingOccurrences(of: "'", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        return n.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    /// Vrai si `key` contient la phrase entière `phrase` (déjà normalisée), en mots entiers.
    public static func contains(_ key: String, _ phrase: String) -> Bool {
        (" " + key + " ").contains(" " + phrase + " ")
    }
}

// MARK: - Commandes vocales système

/// Analyseur des commandes vocales SYSTÈME (navigation entre applis, caméra, suggestions).
/// À appeler AVANT `CommandParser` (lot 2) : il renvoie nil pour tout ce qui n'est pas une commande système
/// sûre — questions sur l'objet, minuteur, pause / reprise restent à `CommandParser` et à l'Assistant.
public struct SystemCommandParser: Sendable {
    public init() {}

    private static let wakeWords: Set<String> = ["nexus", "nexis", "nexxus", "dis", "ok", "hey", "he"]
    private static let fillers: [String] = [
        "s il te plait", "s il vous plait", "stp", "svp", "est ce que tu peux", "est ce que", "tu peux",
        "peux tu", "pourrais tu", "tu pourrais", "je veux", "je voudrais", "j aimerais", "merci",
    ]
    private static let openVerbs: Set<String> = [
        "ouvre", "ouvrir", "ouvrez", "lance", "lancer", "lancez", "affiche", "afficher", "affichez",
        "montre", "montrer", "montrez", "active", "activer", "activez", "allume", "allumer", "demarre",
        "demarrer", "va", "aller", "passe", "mets", "mettre", "reviens", "revenir",
    ]
    private static let closeVerbs: Set<String> = [
        "ferme", "fermer", "fermez", "quitte", "quitter", "quittez", "desactive", "desactiver", "desactivez",
        "coupe", "couper", "coupez", "arrete", "arreter", "arretez", "masque", "masquer", "cache", "cacher",
        "eteins", "eteindre", "stoppe", "stop",
    ]

    /// Commande système reconnue, ou nil (laisser la phrase à `CommandParser` / l'Assistant).
    public func parse(_ text: String) -> SystemAction? {
        var key = SystemText.key(text)
        // Mot d'éveil et formules de politesse.
        var words = key.split(separator: " ").map(String.init)
        while let first = words.first, Self.wakeWords.contains(first) { words.removeFirst() }
        key = words.joined(separator: " ")
        // Exclusions (avant le retrait des formules : « qu'est-ce » contient « est ce ») :
        // questions et minuteur restent à l'Assistant.
        let rawWords = Set(words)
        if rawWords.contains("minuteur") || rawWords.contains("timer") || SystemText.contains(key, "qu est ce")
            || SystemText.contains(key, "c est quoi") || rawWords.contains("sert") || rawWords.contains("combien") {
            return nil
        }
        for filler in Self.fillers {
            key = (" " + key + " ").replacingOccurrences(of: " " + filler + " ", with: " ")
            key = key.split(separator: " ").joined(separator: " ")
        }
        guard !key.isEmpty else { return nil }
        words = key.split(separator: " ").map(String.init)
        let wordSet = Set(words)
        func has(_ phrase: String) -> Bool { SystemText.contains(key, phrase) }

        let open = !wordSet.isDisjoint(with: Self.openVerbs)
        let close = !wordSet.isDisjoint(with: Self.closeVerbs)
        let app = NexusAppRegistry.app(mentionedIn: key)

        // 1. Panneaux du système.
        if has("centre de controle") || has("centre de commande") {
            return close ? .dismiss : .showControlCenter
        }
        if has("applis ouvertes") || has("applications ouvertes") || has("apps ouvertes")
            || has("change d appli") || has("changer d appli") || has("change d application")
            || has("changer d application") || has("selecteur") || has("multitache") || has("multi tache") {
            return .showSwitcher
        }
        if has("ecran d accueil") || wordSet.contains("accueil") || key == "menu" || has("menu principal") {
            return close ? .dismiss : .showHome
        }
        if key == "retour" || key == "reviens" || key == "ferme le panneau" || key == "ferme le menu" {
            return .dismiss
        }
        if has("appli precedente") || has("application precedente") || has("app precedente")
            || has("appli d avant") || has("application d avant") {
            return .nextApp
        }
        if has("appli suivante") || has("application suivante") || has("app suivante") {
            return .previousApp
        }

        // 2. Suggestions.
        if wordSet.contains("suggestions") || wordSet.contains("suggestion") {
            if wordSet.contains("ignore") || wordSet.contains("ignorer") || (close && wordSet.contains("suggestion")) {
                return wordSet.contains("suggestions") ? .setSuggestions(false) : .dismissSuggestion
            }
            if close { return .setSuggestions(false) }
            if open || wordSet.contains("reactive") || wordSet.contains("remets") { return .setSuggestions(true) }
            return nil
        }

        // 3. Caméra et image.
        if wordSet.contains("camera") {
            if has("change de camera") || has("changer de camera") || has("autre camera") || has("camera avant")
                || has("camera arriere") || wordSet.contains("retourne") || wordSet.contains("bascule") {
                return .switchCamera
            }
            if close { return .stopCamera }
            if wordSet.contains("relance") || wordSet.contains("relancer") || open { return .startCamera }
        }
        if (wordSet.contains("photo") || wordSet.contains("image")) && (has("analyse une") || has("analyser une")
            || has("choisis une") || has("choisir une") || has("ouvre une")) {
            return .analyzePhoto
        }
        if has("mode demo") || wordSet.contains("simulation") {
            return .toggleDemo
        }

        // 4. Lecture, analyse, apprentissage.
        if has("lis le texte") || has("lire le texte") || has("lis ca") || has("lis moi") || has("lis ce texte")
            || has("lis l etiquette") || has("lis ce qui est ecrit") {
            return .openApp(.readText)
        }
        if has("analyse ca") || has("analyse l objet") || has("analyse cet objet") || has("analyser l objet")
            || has("analyse le produit") || has("analyse ce produit") {
            return .analyzeSelection
        }
        if has("apprends cet objet") || has("apprends l objet") || has("apprendre cet objet") || has("retiens cet objet") {
            return .teachSelection
        }
        if has("calibre le regard") || has("calibrer le regard") || has("calibration du regard") {
            return .calibrateGaze
        }

        // 5. Développeur.
        if has("capture diagnostic") || has("capture de diagnostic") || has("capture le diagnostic") {
            return .captureDiagnostic
        }
        if has("panneau performance") || has("la performance") || has("panneau de performance") {
            return .togglePerformancePanel
        }

        // 6. Ouvrir / fermer une appli nommée.
        if let app {
            if close { return app == .vision ? .stopCamera : .closeApp(app) }
            if open || words.count <= 3 { return app == .vision ? .openApp(.vision) : .openApp(app) }
            return nil
        }
        if close && (key == "ferme" || has("ferme ca") || has("ferme l appli") || has("ferme l application")
                     || has("ferme cette appli") || has("ferme cette application") || has("quitte l appli")
                     || has("ferme la fenetre") || has("ferme cette fenetre")) {
            return .closeFocusedApp
        }
        return nil
    }
}
