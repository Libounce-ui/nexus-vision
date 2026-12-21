//
//  SystemSettings.swift
//  Nexus Vision v0.5 système
//
//  Réglages du système :
//   • SystemSettingsSection : section « Système » des Réglages (suggestions, gestes de la main, rappel des
//     raccourcis) + lien vers l'espace Développeur. Remplace dans le Form les anciennes sections
//     « Affichage et performance » et « Diagnostic », dont le contenu a déménagé ci-dessous (rien n'est perdu) ;
//   • DeveloperSettingsView : espace Développeur (mode développeur, interface v0.4, mesures, panneau
//     Performance, charge, chaleur, capteur, source, captures diagnostic) ;
//   • DeveloperSheet : le même espace en feuille (appli « Développeur » de l'accueil, ⌘⌥D) ;
//   • ShortcutsHelpView : liste des raccourcis clavier, commandes vocales et gestes (SystemActionCatalog).
//

import SwiftUI
import NexusCore

// MARK: - Section « Système » des Réglages

struct SystemSettingsSection: View {
    @EnvironmentObject private var model: AppModel
    /// Ferme la feuille des Réglages (capture diagnostic : la feuille de partage s'ouvre depuis l'écran principal).
    let onCloseSettings: () -> Void

    var body: some View {
        SystemSettingsToggles(system: model.system, onCloseSettings: onCloseSettings)
    }
}

/// Corps de la section (observe la coquille pour que les interrupteurs suivent).
private struct SystemSettingsToggles: View {
    @ObservedObject var system: SystemShell
    let onCloseSettings: () -> Void

    var body: some View {
        Section {
            Toggle("Suggestions intelligentes", isOn: $system.suggestionsEnabled)
            Toggle("Gestes système de la main", isOn: $system.handGesturesEnabled)
            NavigationLink {
                ShortcutsHelpView(developerMode: system.developerMode)
            } label: {
                Label("Gestes, voix et clavier", systemImage: "keyboard")
            }
            NavigationLink {
                DeveloperSettingsView(onCloseSheet: onCloseSettings)
            } label: {
                Label("Développeur", systemImage: "hammer")
            }
        } header: {
            Text("Système")
        } footer: {
            Text("Les suggestions (lire un texte, sous-titres, analyser un objet) sont calculées sur l'appareil, à partir de ce que la caméra voit à l'instant ; au plus une à la fois, rarement, et jamais pour un document d'identité, une carte bancaire ou une personne. Rien n'est enregistré. Gestes : main ouverte immobile 1 s = accueil, 2 s = applis ouvertes ; pouce levé = accepter une suggestion. Mesures, performance et captures diagnostic sont dans Développeur.")
        }
    }
}

// MARK: - Espace Développeur

struct DeveloperSettingsView: View {
    @EnvironmentObject private var model: AppModel
    /// Ferme la feuille qui contient cette vue (Réglages ou Développeur).
    let onCloseSheet: () -> Void

    @State private var confirmCapture = false
    @State private var confirmDelete = false

    var body: some View {
        DeveloperForm(system: model.system, confirmCapture: $confirmCapture, confirmDelete: $confirmDelete)
            .scrollContentBackground(.hidden)
            .background(NexusBackdrop())
            .navigationTitle("Développeur")
            .navigationBarTitleDisplayMode(.inline)
            .alert(DiagnosticTexts.confirmTitle, isPresented: $confirmCapture) {
                Button(DiagnosticTexts.confirmAction) {
                    // La feuille de partage s'ouvre depuis l'écran principal, une fois la feuille fermée.
                    onCloseSheet()
                    model.captureDiagnosticAfterDismiss()
                }
                Button("Annuler", role: .cancel) {}
            } message: {
                Text(DiagnosticTexts.confirmMessage)
            }
            .alert(DiagnosticTexts.deleteTitle, isPresented: $confirmDelete) {
                Button("Supprimer", role: .destructive) { model.deleteAllDiagnostics() }
                Button("Annuler", role: .cancel) {}
            } message: {
                Text(DiagnosticTexts.deleteMessage)
            }
            .onAppear { model.refreshDiagnosticCount() }
    }
}

private struct DeveloperForm: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var system: SystemShell
    @Binding var confirmCapture: Bool
    @Binding var confirmDelete: Bool

    var body: some View {
        Form {
            Section {
                Toggle("Mode développeur", isOn: $system.developerMode)
                Toggle("Interface v0.4 (capsule et dock d'origine)", isOn: $system.classicInterface)
            } header: {
                Text("Système")
            } footer: {
                Text("Le mode développeur ajoute l'appli Développeur à l'accueil, les tuiles Diagnostic et Performance au centre de contrôle et les mesures dans la capsule. L'interface v0.4 remet la barre d'état et le dock de la version précédente (repli en cas de souci).")
            }

            Section {
                Toggle("Mesures dans la capsule (i/s, latence)", isOn: $model.showDiagnostics)
                Toggle("Panneau Performance", isOn: $model.showPerformance)
                LabeledContent("Charge", value: Theme.loadLabel(model.perf.level))
                LabeledContent("État thermique", value: Theme.thermalLabel(model.thermal))
                LabeledContent("Capteur de mouvement", value: model.motionAvailable ? "Disponible" : "Absent")
                LabeledContent("Source d'image", value: sourceLabel)
            } header: {
                Text("Affichage et performance")
            } footer: {
                Text("Les mesures de la capsule ne s'affichent qu'en mode développeur. Le panneau Performance montre le temps de chaque étape (dernier / 95e centile, en millisecondes) et la façon dont la charge est adaptée.")
            }

            Section {
                Button {
                    confirmCapture = true
                } label: {
                    Label("Capturer l'image et l'analyse", systemImage: "doc.text.magnifyingglass")
                }
                .disabled(model.isSavingDiagnostic)
                LabeledContent("Captures enregistrées", value: "\(model.diagnosticCount)")
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    Label("Supprimer toutes les captures", systemImage: "trash")
                }
                .disabled(model.diagnosticCount == 0)
            } header: {
                Text("Diagnostic")
            } footer: {
                Text("Uniquement sur votre demande : l'image actuelle et un rapport (objets, mains, réglages, performances) sont enregistrés sur cet appareil, dans Fichiers › Nexus Vision › Diagnostics, puis vous pouvez les partager. Rien n'est envoyé automatiquement.")
            }
        }
    }

    private var sourceLabel: String {
        if model.isDemo { return "Simulation" }
        if model.isPhotoMode { return "Photo (image fixe)" }
        return model.cameraPosition == .back ? "Caméra arrière" : "Caméra avant"
    }
}

/// L'espace Développeur en feuille autonome.
struct DeveloperSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            DeveloperSettingsView(onCloseSheet: { dismiss() })
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Fermer") { dismiss() }
                    }
                }
        }
        .tint(Theme.cyan)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Aide : gestes, voix, clavier

struct ShortcutsHelpView: View {
    let developerMode: Bool

    private var entries: [SystemActionInfo] {
        SystemActionCatalog.all.filter { developerMode || !$0.isDeveloper }
    }

    var body: some View {
        List {
            Section {
                ForEach(gestureEntries, id: \.title) { info in
                    helpRow(info.title, symbol: info.symbol, detail: info.gesture ?? "")
                }
            } header: {
                Text("Gestes de la main")
            } footer: {
                Text("Les gestes système sont désactivés pendant une feuille, l'apprentissage, la calibration du regard et en simulation.")
            }
            Section {
                ForEach(entries.filter { !$0.voiceExamples.isEmpty }, id: \.title) { info in
                    helpRow(info.title, symbol: info.symbol,
                            detail: info.voiceExamples.prefix(2).map { "« \($0) »" }.joined(separator: " · "))
                }
            } header: {
                Text("Voix (« Nexus, … »)")
            }
            Section {
                ForEach(entries.filter { $0.shortcut != nil }, id: \.title) { info in
                    HStack {
                        Label(info.title, systemImage: info.symbol)
                            .font(.hud(.subheadline))
                        Spacer()
                        Text(info.shortcut?.display ?? "")
                            .font(.metric(.subheadline, weight: .semibold))
                            .foregroundStyle(Theme.textDim)
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Clavier (Bluetooth)")
            }
        }
        .scrollContentBackground(.hidden)
        .background(NexusBackdrop())
        .navigationTitle("Gestes, voix et clavier")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var gestureEntries: [SystemActionInfo] {
        entries.filter { $0.gesture != nil }
    }

    private func helpRow(_ title: String, symbol: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: symbol)
                .font(.hud(.subheadline, weight: .semibold))
            if !detail.isEmpty {
                Text(detail)
                    .font(.hud(.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
