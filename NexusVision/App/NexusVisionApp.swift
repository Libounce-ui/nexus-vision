//
//  NexusVisionApp.swift
//  Nexus Vision v0.1
//
//  Point d'entrée. Une seule scène, interface sombre, modèle partagé via l'environnement.
//

import SwiftUI

@main
struct NexusVisionApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Theme.cyan)
        }
        // v0.5 navigateur : menus « Navigateur » / « Assistant » (raccourcis du clavier, liste ⌘ sur iPad).
        .commands { NexusKeyboardCommands() }
    }
}
