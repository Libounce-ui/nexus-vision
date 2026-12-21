import Foundation

// v0.5 système — registre des « applis » de la coquille Nexus et pile des applis ouvertes.
// Logique pure (Foundation seulement), testée dans SystemAppsTests. L'interface (SwiftUI) lit ces
// descriptions ; les vues réelles de chaque appli sont branchées côté app (SystemAppContent).

// MARK: - Identifiants

/// Une « appli » de la coquille système. L'ordre des cas est l'ordre d'affichage sur l'accueil.
public enum NexusAppID: String, CaseIterable, Codable, Sendable, Hashable {
    /// Vision : caméra plein écran, objets, sélection (toujours présente, en fond).
    case vision
    /// Sous-titres en direct (bandeau qui cohabite avec tout).
    case captions
    /// Assistant « Nexus » (lot 2) ; en attendant : la console texte existante.
    case assistant
    /// Navigateur flottant (lot 5).
    case browser
    /// Lire le texte de toute l'image (OCR + questions).
    case readText
    /// Suivi du regard (mode de la vision).
    case gaze
    /// Réglages.
    case settings
    /// Outils de développement : mesures, performance, captures diagnostic.
    case developer
}

/// Façon dont une appli s'affiche par rapport aux autres.
public enum NexusAppPresentation: String, Sendable, Codable {
    /// Couche plein écran toujours présente (la caméra).
    case base
    /// Bandeau qui cohabite avec toutes les autres (sous-titres).
    case overlay
    /// Fenêtre flottante au-dessus de la caméra (assistant, navigateur).
    case window
    /// Mode de l'appli de base (regard) : pas de fenêtre, un témoin.
    case mode
    /// Feuille modale (lire le texte, réglages, développeur) : jamais dans le sélecteur.
    case modal
}

/// Description d'une appli (textes français, symbole SF Symbols).
public struct NexusAppDescriptor: Equatable, Sendable, Identifiable {
    public let id: NexusAppID
    /// « Sous-titres ».
    public let title: String
    /// Phrase courte affichée sur la carte de l'accueil.
    public let subtitle: String
    /// Nom de symbole SF Symbols (iOS 17).
    public let symbol: String
    public let presentation: NexusAppPresentation
    /// Ne se ferme pas (la vision reste le fond du système).
    public let isPinned: Bool
    /// A besoin d'une image réelle (caméra ou photo) : grisée en simulation ou caméra coupée.
    public let needsImage: Bool
    /// Utilise le micro (témoin obligatoire).
    public let usesMicrophone: Bool
    /// Réservée au mode développeur sur l'accueil.
    public let isDeveloper: Bool
    /// Noms prononcés, normalisés (minuscules, sans accents, sans apostrophes ni tirets).
    public let spokenNames: [String]

    public init(id: NexusAppID, title: String, subtitle: String, symbol: String,
                presentation: NexusAppPresentation, isPinned: Bool = false, needsImage: Bool = false,
                usesMicrophone: Bool = false, isDeveloper: Bool = false, spokenNames: [String]) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.presentation = presentation
        self.isPinned = isPinned
        self.needsImage = needsImage
        self.usesMicrophone = usesMicrophone
        self.isDeveloper = isDeveloper
        self.spokenNames = spokenNames
    }

    /// Apparaît dans le sélecteur d'applis quand elle est ouverte.
    public var appearsInSwitcher: Bool { presentation != .modal }
}

// MARK: - Registre

public enum NexusAppRegistry {
    /// Toutes les applis, dans l'ordre de l'accueil.
    public static var all: [NexusAppDescriptor] { NexusAppID.allCases.map(descriptor) }

    /// Description d'une appli (switch exhaustif : un nouveau cas oblige à la décrire).
    public static func descriptor(_ id: NexusAppID) -> NexusAppDescriptor {
        switch id {
        case .vision:
            return NexusAppDescriptor(id: .vision, title: "Vision", subtitle: "Objets, sélection, contour",
                                      symbol: "viewfinder", presentation: .base, isPinned: true,
                                      spokenNames: ["vision", "camera", "objets"])
        case .captions:
            return NexusAppDescriptor(id: .captions, title: "Sous-titres", subtitle: "Paroles en direct",
                                      symbol: "captions.bubble", presentation: .overlay, usesMicrophone: true,
                                      spokenNames: ["sous titres", "sous titre", "soustitres", "transcription"])
        case .assistant:
            return NexusAppDescriptor(id: .assistant, title: "Nexus", subtitle: "Assistant, questions",
                                      symbol: "sparkles", presentation: .window,
                                      spokenNames: ["assistant", "nexus", "console", "discussion", "conversation"])
        case .browser:
            return NexusAppDescriptor(id: .browser, title: "Navigateur", subtitle: "Internet en fenêtre",
                                      symbol: "safari", presentation: .window,
                                      spokenNames: ["navigateur", "internet", "web", "navigation"])
        case .readText:
            return NexusAppDescriptor(id: .readText, title: "Lire le texte", subtitle: "Texte de l'image",
                                      symbol: "text.viewfinder", presentation: .modal, needsImage: true,
                                      spokenNames: ["lire le texte", "lecture du texte", "lecture", "lecteur de texte"])
        case .gaze:
            return NexusAppDescriptor(id: .gaze, title: "Regard", subtitle: "Choisir des yeux",
                                      symbol: "eye", presentation: .mode, needsImage: true,
                                      spokenNames: ["suivi du regard", "regard", "yeux"])
        case .settings:
            return NexusAppDescriptor(id: .settings, title: "Réglages", subtitle: "Préférences, vie privée",
                                      symbol: "gearshape", presentation: .modal,
                                      spokenNames: ["reglages", "parametres", "preferences"])
        case .developer:
            return NexusAppDescriptor(id: .developer, title: "Développeur", subtitle: "Mesures, diagnostic",
                                      symbol: "hammer", presentation: .modal, isDeveloper: true,
                                      spokenNames: ["outils de developpement", "outils developpeur", "mode developpeur", "developpeur"])
        }
    }

    /// Applis de l'accueil (l'appli Développeur seulement en mode développeur).
    public static func homeApps(developerMode: Bool) -> [NexusAppDescriptor] {
        all.filter { developerMode || !$0.isDeveloper }
    }

    /// Appli nommée dans une phrase déjà normalisée (`SystemText.key`), nom le plus long d'abord
    /// (« lire le texte » avant « texte »). nil si aucune.
    public static func app(mentionedIn key: String) -> NexusAppID? {
        let padded = " " + key + " "
        var best: (id: NexusAppID, length: Int)?
        for d in all {
            for name in d.spokenNames where padded.contains(" " + name + " ") {
                if best == nil || name.count > best!.length {
                    best = (d.id, name.count)
                }
            }
        }
        return best?.id
    }
}

// MARK: - Pile des applis ouvertes

/// Emplacement d'une fenêtre visible.
public enum WindowSlot: String, Sendable, Equatable {
    /// Fenêtre la plus récente (à droite sur iPad, en bas sur iPhone).
    case primary
    /// Fenêtre précédente, visible seulement si la place le permet (à gauche sur iPad).
    case secondary
}

/// Applis ouvertes, de la moins récente à la plus récente. La vision est toujours présente et ne se ferme pas.
/// Les applis modales n'y entrent jamais (une feuille n'est pas une appli « ouverte »).
public struct AppStack: Equatable, Sendable {
    /// Ordre d'usage : le dernier élément est le plus récent.
    public private(set) var order: [NexusAppID]

    public init() {
        order = [.vision]
    }

    /// Pile initialisée avec ces applis (dans cet ordre) ; la vision est ajoutée en tête si absente.
    public init(_ apps: [NexusAppID]) {
        order = [.vision]
        for app in apps { open(app) }
    }

    public func isOpen(_ id: NexusAppID) -> Bool { order.contains(id) }

    /// Appli au premier plan (qui reçoit le clavier) : la plus récente entre la vision et les fenêtres.
    /// Bandeau (sous-titres) et mode (regard) ne prennent jamais le premier plan.
    public var focused: NexusAppID {
        order.last { id in
            let p = NexusAppRegistry.descriptor(id).presentation
            return p == .window || p == .base
        } ?? .vision
    }

    /// Ouvre (ou ramène au premier plan) une appli. Faux pour une appli modale (non suivie).
    @discardableResult
    public mutating func open(_ id: NexusAppID) -> Bool {
        guard NexusAppRegistry.descriptor(id).appearsInSwitcher else { return false }
        order.removeAll { $0 == id }
        order.append(id)
        return true
    }

    /// Ferme une appli. Faux si elle est épinglée (vision) ou n'était pas ouverte.
    @discardableResult
    public mutating func close(_ id: NexusAppID) -> Bool {
        guard !NexusAppRegistry.descriptor(id).isPinned, order.contains(id) else { return false }
        order.removeAll { $0 == id }
        return true
    }

    /// Synchronise une appli dont l'état vient d'un service (sous-titres, regard) sans changer l'ordre
    /// des autres : ajout en plus récent quand elle démarre, retrait quand elle s'arrête.
    public mutating func setRunning(_ id: NexusAppID, _ running: Bool) {
        if running {
            if !order.contains(id) { open(id) }
        } else {
            close(id)
        }
    }

    /// Applis du sélecteur, de la plus récente à la moins récente.
    public var switcherApps: [NexusAppID] { Array(order.reversed()) }

    /// Fenêtres visibles (au plus `maxWindows`), de la moins récente à la plus récente.
    /// La vision sert de « bureau » : ramenée au premier plan, elle masque les fenêtres plus anciennes
    /// qu'elle (elles restent ouvertes dans le sélecteur). Les fenêtres au-delà de `maxWindows` non plus.
    public func visibleWindows(maxWindows: Int) -> [NexusAppID] {
        guard maxWindows > 0 else { return [] }
        let afterVision = order.lastIndex(of: .vision).map { order[($0 + 1)...] } ?? order[...]
        let windows = afterVision.filter { NexusAppRegistry.descriptor($0).presentation == .window }
        return Array(windows.suffix(maxWindows))
    }

    /// Emplacement d'une fenêtre visible, nil si elle n'est pas dessinée.
    public func slot(for id: NexusAppID, maxWindows: Int) -> WindowSlot? {
        let visible = visibleWindows(maxWindows: maxWindows)
        guard let index = visible.firstIndex(of: id) else { return nil }
        return index == visible.count - 1 ? .primary : .secondary
    }

    /// Appli suivante (`step` > 0) ou précédente (< 0) dans le sélecteur, en boucle, à partir de la plus récente.
    /// Comme ⌘⇥ : `step` = 1 désigne l'appli utilisée juste avant.
    public func neighbor(_ step: Int) -> NexusAppID {
        let list = switcherApps
        guard list.count > 1 else { return list.first ?? .vision }
        let n = list.count
        let i = ((step % n) + n) % n
        return list[i]
    }
}
