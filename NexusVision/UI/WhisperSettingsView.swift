//
//  WhisperSettingsView.swift
//  Nexus Vision v0.5 — voix
//
//  Réglages « Reconnaissance vocale précise » : modèle Whisper sur l'appareil (choix, téléchargement avec
//  accord explicite, suppression), correction des sous-titres activable.
//

import SwiftUI
import NexusCore

struct SpeechModelSettingsSection: View {
    @ObservedObject var manager: SpeechModelManager
    @State private var confirmDownload = false
    @State private var confirmDelete = false

    var body: some View {
        Section {
            if manager.state == .unavailable {
                Text("Non incluse dans cette version de l'app.")
                    .foregroundStyle(.secondary)
            } else {
                Toggle("Corriger les sous-titres avec Whisper", isOn: $manager.isEnabled)
                if let installed = manager.installedOption {
                    LabeledContent("Modèle installé", value: installed.title)
                    if let mb = manager.sizeOnDiskMB {
                        LabeledContent("Place utilisée", value: "\(mb) Mo")
                    }
                }
                statusRow
                if manager.installedVariant == nil || manager.installedVariant != manager.selectedVariant {
                    Picker("Modèle", selection: $manager.selectedVariant) {
                        ForEach(manager.options) { option in
                            Text(label(for: option)).tag(option.variant)
                        }
                    }
                    Text(manager.selectedOption.detail)
                        .font(.hud(.footnote))
                        .foregroundStyle(.secondary)
                }
                actionButtons
                if let seconds = manager.lastRefineSeconds, let audio = manager.lastAudioSeconds {
                    LabeledContent("Dernière phrase corrigée",
                                   value: "\(format(seconds)) s pour \(format(audio)) s d'audio")
                }
            }
        } header: {
            Text("Reconnaissance vocale précise")
        } footer: {
            Text("Le texte d'Apple s'affiche tout de suite, puis chaque phrase terminée est retranscrite par Whisper sur l'appareil et remplacée si le résultat est fiable. L'audio n'est ni enregistré ni envoyé : seules les dernières secondes restent en mémoire le temps de la correction. Le modèle (licence MIT, WhisperKit d'Argmax) se télécharge une fois depuis huggingface.co, avec votre accord ; il est supprimable ici.")
        }
        .alert("Télécharger \(manager.selectedOption.title) ?", isPresented: $confirmDownload) {
            Button("Télécharger") { manager.download(manager.selectedOption) }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text(downloadMessage)
        }
        .alert("Supprimer le modèle Whisper ?", isPresented: $confirmDelete) {
            Button("Supprimer", role: .destructive) { manager.deleteModel() }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Les sous-titres garderont la reconnaissance d'Apple. Vous pourrez le télécharger à nouveau.")
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch manager.state {
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 6) {
                Text("Téléchargement…")
                if let fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }
            }
        case .preparing:
            HStack(spacing: 8) {
                ProgressView()
                Text("Préparation du modèle (la première fois peut prendre quelques minutes)…")
                    .font(.hud(.footnote))
            }
        case .ready:
            Label("Prêt", systemImage: "checkmark.circle.fill")
                .foregroundStyle(Theme.mint)
        case .installed:
            Label("Installé (chargé au démarrage des sous-titres)", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(.hud(.footnote))
                .foregroundStyle(Theme.amber)
        case .notInstalled, .unavailable:
            EmptyView()
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch manager.state {
        case .downloading:
            Button("Annuler le téléchargement", role: .cancel) { manager.cancelDownload() }
        default:
            if manager.installedVariant != manager.selectedVariant {
                Button(manager.installedVariant == nil
                       ? "Télécharger (~\(manager.selectedOption.downloadMB) Mo)"
                       : "Remplacer par ce modèle (~\(manager.selectedOption.downloadMB) Mo)") {
                    confirmDownload = true
                }
                .disabled(manager.isOffline)
                if manager.isOffline {
                    Text("Aucune connexion : le téléchargement est impossible pour le moment.")
                        .font(.hud(.footnote))
                        .foregroundStyle(.secondary)
                }
            }
            if manager.installedVariant != nil {
                if manager.state == .ready {
                    Button("Libérer la mémoire") { manager.unload() }
                }
                Button("Supprimer le modèle", role: .destructive) { confirmDelete = true }
            }
        }
    }

    private var downloadMessage: String {
        let option = manager.selectedOption
        var parts = ["Environ \(option.downloadMB) Mo depuis huggingface.co (dépôt argmaxinc/whisperkit-coreml, licence MIT), puis une préparation sur l'appareil. Environ \(option.estimatedMemoryMB) Mo de mémoire pendant les sous-titres."]
        if manager.isExpensiveNetwork {
            parts.append("Vous n'êtes pas en Wi-Fi : le téléchargement peut consommer votre forfait.")
        }
        if !manager.hasRoomFor(option) {
            parts.append("Espace libre insuffisant sur l'appareil.")
        }
        parts.append("Aucune donnée personnelle n'est envoyée.")
        return parts.joined(separator: "\n\n")
    }

    private func label(for option: WhisperModelOption) -> String {
        let recommended = option.variant == manager.recommended.variant ? " · conseillé" : ""
        return "\(option.title) — \(option.downloadMB) Mo\(recommended)"
    }

    private func format(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)))
    }
}
