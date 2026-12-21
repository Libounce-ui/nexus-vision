//
//  SystemControlCenter.swift
//  Nexus Vision v0.5 système
//
//  Centre de contrôle (toucher la capsule du haut, ⌥⌘C, « Nexus, centre de contrôle ») : les commandes
//  qui ont quitté le dock — pause de l'analyse, caméra avant / arrière, regard, sous-titres, lire le texte,
//  photo, démo, suggestions — plus, en mode développeur, diagnostic, performance et mesures.
//  En bas : Réglages et l'arrêt de la caméra (rouge, comme le bouton du dock).
//

import SwiftUI
import NexusCore

struct ControlCenterView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var system: SystemShell
    var compact: Bool

    private var noCamera: Bool { model.isDemo || model.isPhotoMode }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 4)
    }

    var body: some View {
        // Sans défilement quand tout tient (cas courant) ; défilement sur un iPhone en paysage.
        ViewThatFits(in: .vertical) {
            panelContent
            ScrollView { panelContent }
                .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: compact ? .infinity : 400)
        .nexusGlass(in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { system.showPanel(nil) }
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            SystemStatusPills()
            LazyVGrid(columns: columns, alignment: .center, spacing: 14) {
                tiles
            }
            if system.developerMode {
                Text("Développeur")
                    .font(.hud(.caption, weight: .semibold))
                    .foregroundStyle(Theme.textFaint)
                    .accessibilityAddTraits(.isHeader)
                LazyVGrid(columns: columns, alignment: .center, spacing: 14) {
                    developerTiles
                }
            }
            footer
        }
        .padding(18)
    }

    private var header: some View {
        HStack {
            Text("Centre de contrôle")
                .font(.rounded(.headline, weight: .bold))
                .foregroundStyle(Theme.text)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            SystemClockText()
            Button {
                system.showPanel(nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.hud(.caption, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Theme.fill))
                    .frame(width: Theme.minTouch, height: Theme.minTouch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel("Fermer le centre de contrôle")
        }
    }

    @ViewBuilder
    private var tiles: some View {
        ControlTile(symbol: model.analysisEnabled ? "pause.fill" : "play.fill",
                    title: model.analysisEnabled ? "Pause" : "Reprendre",
                    isOn: !model.analysisEnabled, tint: Theme.amber,
                    accessibility: model.analysisEnabled ? "Mettre l'analyse en pause" : "Reprendre l'analyse") {
            system.run(.toggleAnalysis)
        }
        ControlTile(symbol: "arrow.triangle.2.circlepath.camera",
                    title: model.cameraPosition == .back ? "Caméra avant" : "Caméra arrière",
                    isOn: false, isEnabled: !noCamera && !model.gazeActive && model.phase == .running,
                    accessibility: model.cameraPosition == .back ? "Passer à la caméra avant" : "Passer à la caméra arrière") {
            system.run(.switchCamera)
        }
        ControlTile(symbol: "captions.bubble", title: "Sous-titres", isOn: model.captions.isPresented,
                    tint: Theme.mint,
                    accessibility: model.captions.isPresented ? "Arrêter les sous-titres" : "Activer les sous-titres (micro)") {
            system.run(.toggleCaptions)
        }
        if GazeService.isSupported {
            ControlTile(symbol: model.gazeActive ? "eye.fill" : "eye", title: "Regard", isOn: model.gazeActive,
                        tint: Theme.violet, isEnabled: !noCamera,
                        accessibility: model.gazeActive ? "Arrêter le suivi du regard" : "Suivi du regard (expérimental)") {
                system.run(.toggleGaze)
            }
        }
        ControlTile(symbol: "text.viewfinder", title: "Lire le texte", isOn: false,
                    isEnabled: !model.isDemo && model.phase == .running,
                    accessibility: "Lire le texte de l'image") {
            system.run(.openApp(.readText))
        }
        PhotoPickerButton {
            ControlTileLabel(symbol: "photo.on.rectangle.angled", title: "Photo", isOn: model.isPhotoMode, tint: Theme.mint)
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel("Analyser une photo")
        .accessibilityHint("Choisissez une image : elle est analysée sur l'appareil, la caméra est arrêtée")
        ControlTile(symbol: "play.rectangle", title: model.isDemo ? "Quitter la démo" : "Démo", isOn: model.isDemo,
                    tint: Theme.amber,
                    accessibility: model.isDemo ? "Quitter le mode démo" : "Mode démo (simulation)") {
            system.run(.toggleDemo)
        }
        ControlTile(symbol: system.suggestionsEnabled ? "lightbulb.fill" : "lightbulb.slash", title: "Suggestions",
                    isOn: system.suggestionsEnabled, tint: Theme.cyan,
                    accessibility: system.suggestionsEnabled ? "Désactiver les suggestions" : "Activer les suggestions") {
            system.run(.setSuggestions(!system.suggestionsEnabled))
        }
    }

    @ViewBuilder
    private var developerTiles: some View {
        ControlTile(symbol: model.isSavingDiagnostic ? "hourglass" : "doc.text.magnifyingglass", title: "Diagnostic",
                    isOn: false, isEnabled: !model.isSavingDiagnostic,
                    accessibility: "Capture diagnostic : enregistrer l'image et l'analyse") {
            system.run(.captureDiagnostic)
        }
        ControlTile(symbol: "speedometer", title: "Performance", isOn: model.showPerformance, tint: Theme.cyan,
                    accessibility: "Panneau Performance") {
            system.run(.togglePerformancePanel)
        }
        ControlTile(symbol: "gauge.with.dots.needle.33percent", title: "Mesures", isOn: model.showDiagnostics,
                    tint: Theme.cyan, accessibility: "Mesures dans la capsule (i/s, latence)") {
            model.showDiagnostics.toggle()
        }
        ControlTile(symbol: "rectangle.on.rectangle", title: "Interface v0.4", isOn: system.classicInterface,
                    tint: Theme.amber, accessibility: "Revenir à la capsule et au dock de la v0.4") {
            system.classicInterface.toggle()
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                system.run(.openApp(.settings))
            } label: {
                Label("Réglages", systemImage: "gearshape")
                    .frame(maxWidth: .infinity)
            }
            .nexusGlassButton()

            if model.phase == .running {
                Button {
                    system.run(.stopCamera)
                } label: {
                    Label(model.isDemo ? "Quitter la démo" : (model.isPhotoMode ? "Quitter la photo" : "Arrêter"),
                          systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .nexusProminentButton(tint: Theme.red)
                .accessibilityLabel(model.isDemo ? "Quitter le mode démo" : (model.isPhotoMode ? "Quitter le mode photo" : "Arrêter la caméra"))
            } else {
                Button {
                    system.run(.startCamera)
                } label: {
                    Label("Caméra", systemImage: "video.fill")
                        .frame(maxWidth: .infinity)
                }
                .nexusProminentButton(tint: Theme.cyan)
                .accessibilityLabel("Relancer la caméra")
            }
        }
    }
}

// MARK: - Tuile

struct ControlTileLabel: View {
    let symbol: String
    let title: String
    var isOn: Bool
    var tint: Color = Theme.cyan

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(isOn ? Color.black.opacity(0.82) : Theme.text)
                .frame(width: 54, height: 54)
                .background(Circle().fill(isOn ? tint : Theme.fill))
                .overlay(Circle().stroke(Theme.hairline, lineWidth: isOn ? 0 : 0.75))
            Text(title)
                .font(.hud(.caption2, weight: .medium))
                .foregroundStyle(Theme.textDim)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

struct ControlTile: View {
    let symbol: String
    let title: String
    var isOn: Bool
    var tint: Color = Theme.cyan
    var isEnabled: Bool = true
    var accessibility: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ControlTileLabel(symbol: symbol, title: title, isOn: isOn, tint: tint)
        }
        .buttonStyle(PressScaleStyle())
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityLabel(accessibility ?? title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
