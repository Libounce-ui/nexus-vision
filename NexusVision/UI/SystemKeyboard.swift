//
//  SystemKeyboard.swift
//  Nexus Vision v0.5 système
//
//  Raccourcis du clavier (Bluetooth, Magic Keyboard) pour TOUTES les actions système du catalogue
//  (SystemActionCatalog, NexusCore) : boutons invisibles portant `.keyboardShortcut`. Sur iPad, maintenir ⌘
//  affiche leur liste (titres français). Les flèches et Entrée ne sont actives que dans l'accueil ou le
//  sélecteur, ⎋ seulement s'il y a un panneau ou une suggestion : la saisie dans un champ texte n'est pas gênée.
//  Lot 5 : un autre canal (UIKeyCommand, navigateur) peut appeler `SystemShell.handleKeyChord(_:)`.
//

import SwiftUI
import NexusCore

struct SystemShortcutLayer: View {
    @ObservedObject var system: SystemShell

    private var entries: [SystemActionInfo] {
        SystemActionCatalog.all.filter { $0.shortcut != nil && system.isAvailable($0.action) }
    }

    var body: some View {
        ZStack {
            ForEach(entries, id: \.title) { info in
                if let chord = info.shortcut, let key = SystemKeyMapping.keyEquivalent(chord) {
                    Button(info.title) {
                        system.run(info.action)
                    }
                    .keyboardShortcut(key, modifiers: SystemKeyMapping.modifiers(chord))
                }
            }
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }
}

enum SystemKeyMapping {
    static func keyEquivalent(_ chord: KeyChord) -> KeyEquivalent? {
        switch chord.key {
        case "escape": return .escape
        case "return": return .return
        case "leftArrow": return .leftArrow
        case "rightArrow": return .rightArrow
        case "upArrow": return .upArrow
        case "downArrow": return .downArrow
        case "tab": return .tab
        case "space": return .space
        default:
            guard chord.key.count == 1, let c = chord.key.first else { return nil }
            return KeyEquivalent(c)
        }
    }

    static func modifiers(_ chord: KeyChord) -> EventModifiers {
        var m: EventModifiers = []
        for modifier in chord.modifiers {
            switch modifier {
            case .command: m.insert(.command)
            case .shift: m.insert(.shift)
            case .option: m.insert(.option)
            case .control: m.insert(.control)
            }
        }
        return m
    }
}
