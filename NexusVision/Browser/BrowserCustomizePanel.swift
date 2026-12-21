//
//  BrowserCustomizePanel.swift
//  Nexus Vision v0.5 — navigateur
//
//  Panneau flottant de personnalisation de la fenêtre active (taille, distance, inclinaison, opacité, placement)
//  et section « Navigateur » des réglages (moteur, connexions, données des sites). Les réglages d'une fenêtre
//  deviennent ceux des fenêtres suivantes (préférences locales, UserDefaults ; jamais d'historique ni de cookie).
//

import SwiftUI
import NexusCore

struct BrowserCustomizePanel: View {
    @ObservedObject var controller: BrowserController
    @ObservedObject var window: BrowserWindow

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.hairline)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sizeSection
                    perspectiveSection
                    placementSection
                    searchSection
                    Text("Aux mains : pincez et glissez la barre du haut pour déplacer, la poignée du coin pour redimensionner ; à deux mains, écartez pour rapprocher, montez / glissez pour incliner.")
                        .font(.hud(.caption))
                        .foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
            }
        }
        .nexusGlass(in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .onDisappear { controller.commit(window.id) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "slider.horizontal.3")
                .foregroundStyle(Theme.cyan)
            VStack(alignment: .leading, spacing: 1) {
                Text("Fenêtre")
                    .font(.rounded(.headline, weight: .bold))
                    .foregroundStyle(Theme.text)
                Text(window.page.title.isEmpty ? "Nouvelle page" : window.page.title)
                    .font(.hud(.caption))
                    .foregroundStyle(Theme.textDim)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            GlassIconButton(systemName: "xmark", label: "Fermer le panneau", size: 40) {
                controller.showCustomize = false
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
    }

    // MARK: Sections

    private var sizeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Taille et distance")
            slider("Largeur", value: binding(\.size.width), range: BrowserWindowTransform.minWidth...maxWidth, step: 10,
                   text: "\(Int(window.transform.size.width)) pt")
            slider("Hauteur", value: binding(\.size.height), range: BrowserWindowTransform.minHeight...maxHeight, step: 10,
                   text: "\(Int(window.transform.size.height)) pt")
            slider("Distance", value: binding(\.scale),
                   range: BrowserWindowTransform.minScale...BrowserWindowTransform.maxScale, step: 0.05,
                   text: String(format: "%.2f×", window.transform.scale))
            slider("Opacité", value: binding(\.opacity), range: BrowserWindowTransform.minOpacity...1, step: 0.05,
                   text: "\(Int((window.transform.opacity * 100).rounded())) %")
        }
    }

    private var perspectiveSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Perspective")
            slider("Inclinaison haut / bas", value: binding(\.tiltX),
                   range: -BrowserWindowTransform.maxTilt...BrowserWindowTransform.maxTilt, step: 1,
                   text: "\(Int(window.transform.tiltX.rounded()))°")
            slider("Inclinaison gauche / droite", value: binding(\.tiltY),
                   range: -BrowserWindowTransform.maxTilt...BrowserWindowTransform.maxTilt, step: 1,
                   text: "\(Int(window.transform.tiltY.rounded()))°")
            HStack(spacing: 8) {
                pill("À plat", systemImage: "rectangle") {
                    controller.update(window.id) { t in
                        t.tiltX = 0
                        t.tiltY = 0
                    }
                    controller.commit(window.id)
                }
                pill("Bureau", systemImage: "rectangle.portrait.bottomhalf.inset.filled") {
                    controller.update(window.id) { t in
                        t.tiltX = -18
                        t.tiltY = 0
                    }
                    controller.commit(window.id)
                }
                pill("Recentrer", systemImage: "scope") {
                    controller.resetWindow(window.id)
                }
            }
        }
    }

    private var placementSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Placement")
            Picker("Placement", selection: $controller.preferences.anchorMode) {
                ForEach(BrowserAnchorMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            if controller.preferences.anchorMode == .world {
                Text("Expérimental : les fenêtres compensent la rotation de l'appareil (gyroscope), pas vos déplacements. « Recentrer » les ramène devant vous.")
                    .font(.hud(.caption))
                    .foregroundStyle(Theme.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var searchSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Recherche")
            Picker("Moteur", selection: $controller.preferences.engine) {
                ForEach(BrowserSearchEngine.allCases, id: \.self) { engine in
                    Text(engine.label).tag(engine)
                }
            }
            .pickerStyle(.menu)
            .tint(Theme.cyan)
        }
    }

    // MARK: Éléments

    private var maxWidth: Double {
        min(BrowserWindowTransform.maxWidth, max(BrowserWindowTransform.minWidth + 10, Double(controller.viewportSize.width) * 1.2))
    }

    private var maxHeight: Double {
        min(BrowserWindowTransform.maxHeight, max(BrowserWindowTransform.minHeight + 10, Double(controller.viewportSize.height) * 1.2))
    }

    private func binding(_ keyPath: WritableKeyPath<BrowserWindowTransform, Double>) -> Binding<Double> {
        Binding(get: { window.transform[keyPath: keyPath] },
                set: { value in controller.update(window.id) { t in t[keyPath: keyPath] = value } })
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.hud(.caption2, weight: .bold))
            .foregroundStyle(Theme.textFaint)
            .accessibilityAddTraits(.isHeader)
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double,
                        text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.hud(.subheadline, weight: .medium))
                    .foregroundStyle(Theme.text)
                Spacer()
                Text(text)
                    .font(.metric(.caption))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textDim)
            }
            Slider(value: value, in: range, step: step, onEditingChanged: { editing in
                if !editing { controller.commit(window.id) }
            })
            .tint(Theme.cyan)
            .accessibilityLabel(title)
            .accessibilityValue(text)
        }
    }

    private func pill(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.hud(.caption, weight: .semibold))
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 10)
                .frame(minHeight: 36)
                .background(Capsule().fill(Theme.fill))
                .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle())
    }
}

// MARK: - Réglages

/// Section « Navigateur » de SettingsView.
struct BrowserSettingsSection: View {
    @ObservedObject var controller: BrowserController
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false

    var body: some View {
        Section {
            Button {
                controller.show()
                dismiss()
            } label: {
                Label(controller.hasWindows ? "Afficher le navigateur" : "Ouvrir le navigateur", systemImage: "globe")
            }
            Picker("Moteur de recherche", selection: $controller.preferences.engine) {
                ForEach(BrowserSearchEngine.allCases, id: \.self) { engine in
                    Text(engine.label).tag(engine)
                }
            }
            Toggle("Garder les connexions aux sites", isOn: $controller.preferences.keepLogins)
            Picker("Placement des fenêtres", selection: $controller.preferences.anchorMode) {
                ForEach(BrowserAnchorMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            Button("Effacer les données des sites", role: .destructive) {
                confirmClear = true
            }
            .confirmationDialog("Effacer les données des sites ?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Effacer", role: .destructive) { controller.clearWebsiteData() }
                Button("Annuler", role: .cancel) {}
            } message: {
                Text("Cookies, connexions, caches et stockage de tous les sites ouverts dans Nexus Vision.")
            }
        } header: {
            Text("Navigateur")
        } footer: {
            Text("Les pages ne reçoivent jamais l'image de la caméra ni les données de l'app ; caméra, micro et capteurs de mouvement leur sont refusés ; fenêtres surgissantes et téléchargements sont bloqués. Sans « Garder les connexions », cookies et caches restent en mémoire et sont effacés quand la dernière fenêtre se ferme ; avec, ils sont gardés par WebKit jusqu'à « Effacer ». Les recherches partent vers le moteur choisi (DuckDuckGo par défaut). Clavier : ⌘L adresse, ⌘T fenêtre, ⌘W fermer, Échap.")
        }
    }
}
