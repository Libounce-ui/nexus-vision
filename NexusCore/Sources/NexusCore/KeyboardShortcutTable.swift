import Foundation

// v0.5 clavier — table des raccourcis du clavier physique (Bluetooth), Swift pur et testée.
// L'app la traduit en commandes SwiftUI (`.commands` + `.keyboardShortcut`) : sur iPad, maintenir ⌘ affiche la liste
// avec ces titres (découvrabilité). Aucune touche seule (lettre, flèche, Tab) n'est interceptée, sauf Échap :
// la frappe va naturellement dans les champs (barre d'adresse, pages web, assistant).

public enum KeyboardCommandID: String, CaseIterable, Sendable, Codable {
    case focusAddress, newWindow, closeWindow, reload, back, forward
    case toggleBrowser, customizeWindow, resetWindow, bringCloser, pushAway
    case window1, window2, window3
    case escape
    case assistant, captions, readText
}

/// Modificateurs (sous-ensemble de ceux du clavier).
public struct KeyboardModifierSet: OptionSet, Hashable, Sendable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let command = KeyboardModifierSet(rawValue: 1 << 0)
    public static let shift = KeyboardModifierSet(rawValue: 1 << 1)
    public static let option = KeyboardModifierSet(rawValue: 1 << 2)
    public static let control = KeyboardModifierSet(rawValue: 1 << 3)

    /// Symboles dans l'ordre d'Apple : ⌃ ⌥ ⇧ ⌘.
    public var symbols: String {
        var s = ""
        if contains(.control) { s += "⌃" }
        if contains(.option) { s += "⌥" }
        if contains(.shift) { s += "⇧" }
        if contains(.command) { s += "⌘" }
        return s
    }
}

public enum KeyboardCommandGroup: String, CaseIterable, Sendable, Codable {
    case browser, assistant, general

    public var title: String {
        switch self {
        case .browser: return "Navigateur"
        case .assistant: return "Assistant"
        case .general: return "Général"
        }
    }
}

public struct KeyboardShortcutEntry: Equatable, Sendable, Identifiable {
    public var id: KeyboardCommandID
    /// Touche : un caractère (« l », « [ », « 1 », « = ») ou « escape ».
    public var key: String
    public var modifiers: KeyboardModifierSet
    /// Titre de découvrabilité (affiché en maintenant ⌘ sur iPad).
    public var title: String
    public var group: KeyboardCommandGroup

    public init(id: KeyboardCommandID, key: String, modifiers: KeyboardModifierSet, title: String,
                group: KeyboardCommandGroup) {
        self.id = id
        self.key = key
        self.modifiers = modifiers
        self.title = title
        self.group = group
    }

    public static let escapeKey = "escape"

    /// Libellé court : « ⌘⇧C », « Échap ».
    public var display: String {
        let k = key == Self.escapeKey ? "Échap" : key.uppercased()
        return modifiers.symbols + k
    }
}

public enum KeyboardShortcutTable {
    public static let entries: [KeyboardShortcutEntry] = [
        KeyboardShortcutEntry(id: .focusAddress, key: "l", modifiers: [.command],
                              title: "Adresse ou recherche", group: .browser),
        KeyboardShortcutEntry(id: .newWindow, key: "t", modifiers: [.command],
                              title: "Nouvelle fenêtre web", group: .browser),
        KeyboardShortcutEntry(id: .closeWindow, key: "w", modifiers: [.command],
                              title: "Fermer la fenêtre", group: .browser),
        KeyboardShortcutEntry(id: .reload, key: "r", modifiers: [.command],
                              title: "Recharger la page", group: .browser),
        KeyboardShortcutEntry(id: .back, key: "[", modifiers: [.command],
                              title: "Page précédente", group: .browser),
        KeyboardShortcutEntry(id: .forward, key: "]", modifiers: [.command],
                              title: "Page suivante", group: .browser),
        KeyboardShortcutEntry(id: .toggleBrowser, key: "b", modifiers: [.command],
                              title: "Afficher ou masquer le navigateur", group: .browser),
        KeyboardShortcutEntry(id: .customizeWindow, key: "p", modifiers: [.command, .shift],
                              title: "Personnaliser la fenêtre", group: .browser),
        KeyboardShortcutEntry(id: .resetWindow, key: "0", modifiers: [.command],
                              title: "Fenêtre à plat et centrée", group: .browser),
        KeyboardShortcutEntry(id: .bringCloser, key: "=", modifiers: [.command],
                              title: "Rapprocher la fenêtre", group: .browser),
        KeyboardShortcutEntry(id: .pushAway, key: "-", modifiers: [.command],
                              title: "Éloigner la fenêtre", group: .browser),
        KeyboardShortcutEntry(id: .window1, key: "1", modifiers: [.command],
                              title: "Fenêtre 1", group: .browser),
        KeyboardShortcutEntry(id: .window2, key: "2", modifiers: [.command],
                              title: "Fenêtre 2", group: .browser),
        KeyboardShortcutEntry(id: .window3, key: "3", modifiers: [.command],
                              title: "Fenêtre 3", group: .browser),
        KeyboardShortcutEntry(id: .assistant, key: "a", modifiers: [.command, .shift],
                              title: "Parler à l'assistant", group: .assistant),
        KeyboardShortcutEntry(id: .captions, key: "c", modifiers: [.command, .shift],
                              title: "Sous-titres en direct", group: .assistant),
        KeyboardShortcutEntry(id: .readText, key: "r", modifiers: [.command, .shift],
                              title: "Lire le texte de l'image", group: .assistant),
        KeyboardShortcutEntry(id: .escape, key: KeyboardShortcutEntry.escapeKey, modifiers: [],
                              title: "Fermer ou quitter le mode", group: .general),
    ]

    /// Combinaisons réservées par iPadOS / iOS (accueil, Spotlight, sélecteur d'apps, captures, Dock…) :
    /// jamais utilisées par l'app.
    public static let reservedBySystem: [(key: String, modifiers: KeyboardModifierSet)] = [
        (" ", [.command]), ("\t", [.command]), ("h", [.command]), ("q", [.command]),
        ("3", [.command, .shift]), ("4", [.command, .shift]), ("5", [.command, .shift]),
        ("d", [.command, .option]), ("h", [.command, .shift]), ("a", [.command, .control]),
        ("c", [.command]), ("v", [.command]), ("x", [.command]), ("z", [.command]), ("a", [.command]),
    ]

    public static func entry(_ id: KeyboardCommandID) -> KeyboardShortcutEntry? {
        entries.first { $0.id == id }
    }

    /// Commande pour une touche et des modificateurs (touche comparée sans casse).
    public static func lookup(key: String, modifiers: KeyboardModifierSet) -> KeyboardCommandID? {
        let k = key.lowercased()
        return entries.first { $0.key.lowercased() == k && $0.modifiers == modifiers }?.id
    }

    public static func entries(in group: KeyboardCommandGroup) -> [KeyboardShortcutEntry] {
        entries.filter { $0.group == group }
    }

    /// Touche seule (sans ⌘, ⌥ ni ⌃) qui volerait la frappe dans un champ : seule Échap est permise.
    public static func stealsTyping(_ e: KeyboardShortcutEntry) -> Bool {
        let hasChord = !e.modifiers.intersection([.command, .option, .control]).isEmpty
        return !hasChord && e.key != KeyboardShortcutEntry.escapeKey
    }
}
