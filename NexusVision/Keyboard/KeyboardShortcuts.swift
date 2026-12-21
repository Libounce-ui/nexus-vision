//
//  KeyboardShortcuts.swift
//  Nexus Vision v0.5 — clavier Bluetooth
//
//  Raccourcis du clavier physique pour toute l'app (table : NexusCore/KeyboardShortcutTable) :
//   • `NexusKeyboardCommands` (Scene.commands) : menus « Navigateur » et « Assistant ». Sur iPad, maintenir ⌘
//     affiche la liste avec les titres de découvrabilité ; sous iPadOS 26, ils apparaissent aussi dans la barre
//     des menus. Ces commandes marchent quel que soit le champ actif (barre d'adresse, page web, console).
//   • `KeyboardShortcutFallbackButtons` : mêmes raccourcis en boutons invisibles, sur iPhone seulement (où les
//     menus de l'app ne sont pas garantis) ; un double déclenchement est ignoré (`perform`, 0,15 s).
//   • Aucune touche seule n'est interceptée (sauf Échap) : la frappe va dans les champs et les pages web.
//     Tab et flèches : navigation au clavier d'iPadOS (Réglages › Accessibilité › Clavier), non interceptées.
//   • Détection du clavier (GameController, GCKeyboard) : astuce affichée à la connexion.
//
//  Crochets pour l'intégration (lot voix + assistant) : `onAssistant` (ex. `AssistantService.toggleListening`),
//  `onToggleCaptions`, `onReadText`, `onEscapeFallback`. Par défaut : sous-titres via `model.captions`, lecture
//  du texte via `readTextRequests` (écoutée par MainHUDView), Échap efface la sélection.
//

import SwiftUI
import UIKit
import Combine
import QuartzCore
import GameController
import NexusCore

@MainActor
final class KeyboardShortcuts: ObservableObject {
    static let shared = KeyboardShortcuts()

    /// Parler à l'assistant (⇧⌘A). À brancher : `{ assistant.toggleListening() }`.
    var onAssistant: (() -> Void)?
    /// Sous-titres (⇧⌘C). Par défaut : démarrer, ou pause / reprise (le texte n'est jamais effacé au clavier).
    var onToggleCaptions: (() -> Void)?
    /// Lire le texte de l'image (⇧⌘R). Par défaut : `readTextRequests`.
    var onReadText: (() -> Void)?
    /// Échap quand le navigateur n'a rien à fermer. Par défaut : effacer la sélection.
    var onEscapeFallback: (() -> Void)?

    weak var browser: BrowserController?
    /// Demandes « Lire le texte » (MainHUDView ouvre sa feuille).
    let readTextRequests = PassthroughSubject<Void, Never>()

    @Published private(set) var keyboardConnected = false

    private weak var model: AppModel?
    private var observers: [NSObjectProtocol] = []
    private var lastCommand: KeyboardCommandID?
    private var lastCommandTime: Double = 0

    private init() {}

    /// Branche les actions par défaut sur le modèle (appelé par MainHUDView à l'apparition).
    func attach(model: AppModel) {
        guard self.model !== model else { return }
        self.model = model
        if onEscapeFallback == nil {
            // v0.5 intégration : Échap ferme d'abord un panneau système (accueil, sélecteur…), sinon la sélection.
            onEscapeFallback = { [weak model] in
                guard let model else { return }
                if !model.system.perform(.dismiss) { model.clearSelection() }
            }
        }
        startMonitoring()
    }

    // MARK: Exécution

    func perform(_ id: KeyboardCommandID) {
        // Même commande reçue deux fois (menu + bouton de repli) : ignorée.
        let now = CACurrentMediaTime()
        if lastCommand == id && now - lastCommandTime < 0.15 { return }
        lastCommand = id
        lastCommandTime = now

        let b = browser
        switch id {
        case .focusAddress:
            guard let b else { return }
            if b.hasWindows { b.requestAddressFocus() } else { b.newWindow() }
        case .newWindow:
            b?.newWindow()
        case .closeWindow:
            b?.closeFocused()
        case .reload:
            if b?.isVisible == true { b?.reload() }
        case .back:
            if b?.isVisible == true { b?.goBack() }
        case .forward:
            if b?.isVisible == true { b?.goForward() }
        case .toggleBrowser:
            b?.toggle()
        case .customizeWindow:
            guard let b, b.hasWindows else { return }
            b.show()
            b.showCustomize.toggle()
        case .resetWindow:
            if b?.isVisible == true { b?.resetWindow() }
        case .bringCloser:
            if b?.isVisible == true { b?.nudgeScale(0.1) }
        case .pushAway:
            if b?.isVisible == true { b?.nudgeScale(-0.1) }
        case .window1:
            b?.focus(index: 0)
        case .window2:
            b?.focus(index: 1)
        case .window3:
            b?.focus(index: 2)
        case .escape:
            if b?.escape() == true { return }
            onEscapeFallback?()
        case .assistant:
            if let f = onAssistant {
                f()
            } else {
                model?.showToast("Assistant vocal pas encore branché")
            }
        case .captions:
            if let f = onToggleCaptions {
                f()
            } else if let c = model?.captions {
                if !c.isPresented {
                    c.start()
                } else if c.transcript.isEmpty {
                    c.stop()
                } else {
                    c.togglePause()
                }
            }
        case .readText:
            if let f = onReadText { f() } else { readTextRequests.send(()) }
        }
    }

    // MARK: Clavier connecté

    private func startMonitoring() {
        guard observers.isEmpty else { return }
        keyboardConnected = GCKeyboard.coalesced != nil
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.keyboardChanged(connected: true) }
        })
        observers.append(center.addObserver(forName: .GCKeyboardDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.keyboardChanged(connected: false) }
        })
    }

    private func keyboardChanged(connected: Bool) {
        let was = keyboardConnected
        keyboardConnected = connected || GCKeyboard.coalesced != nil
        guard connected, !was else { return }
        if UIDevice.current.userInterfaceIdiom == .pad {
            model?.showToast("Clavier connecté · maintenez ⌘ pour voir les raccourcis")
        } else {
            model?.showToast("Clavier connecté · ⌘L adresse · ⌘T fenêtre · ⇧⌘A assistant")
        }
    }
}

// MARK: - Traduction SwiftUI

extension KeyboardShortcutEntry {
    var keyEquivalent: KeyEquivalent {
        if key == Self.escapeKey { return .escape }
        return KeyEquivalent(key.first ?? " ")
    }

    var eventModifiers: EventModifiers {
        var m: EventModifiers = []
        if modifiers.contains(.command) { m.insert(.command) }
        if modifiers.contains(.shift) { m.insert(.shift) }
        if modifiers.contains(.option) { m.insert(.option) }
        if modifiers.contains(.control) { m.insert(.control) }
        return m
    }
}

/// Un raccourci de la table, en bouton (titre = titre de découvrabilité).
struct KeyboardCommandButton: View {
    let entry: KeyboardShortcutEntry

    var body: some View {
        Button(entry.title) {
            KeyboardShortcuts.shared.perform(entry.id)
        }
        .keyboardShortcut(entry.keyEquivalent, modifiers: entry.eventModifiers)
    }
}

/// Menus de l'app (iPad : liste ⌘ et barre des menus). À poser sur la scène : `.commands { NexusKeyboardCommands() }`.
struct NexusKeyboardCommands: Commands {
    var body: some Commands {
        CommandMenu(KeyboardCommandGroup.browser.title) {
            ForEach(KeyboardShortcutTable.entries(in: .browser)) { entry in
                KeyboardCommandButton(entry: entry)
            }
        }
        CommandMenu(KeyboardCommandGroup.assistant.title) {
            ForEach(KeyboardShortcutTable.entries(in: .assistant) + KeyboardShortcutTable.entries(in: .general)) { entry in
                KeyboardCommandButton(entry: entry)
            }
        }
    }
}

/// Repli iPhone : les mêmes raccourcis en boutons invisibles dans la vue (sans effet sur iPad, où les menus
/// suffisent et où des doublons apparaîtraient dans la liste ⌘).
struct KeyboardShortcutFallbackButtons: View {
    var body: some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            ZStack {
                ForEach(KeyboardShortcutTable.entries) { entry in
                    KeyboardCommandButton(entry: entry)
                }
            }
            .frame(width: 1, height: 1)
            .opacity(0.001)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
