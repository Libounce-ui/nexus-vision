//
//  LocalModelSettingsSection.swift
//  Nexus Vision v0.5 — lot « IA locale »
//
//  Réglages › « IA locale » : moteur de réponse, modèle (vision 1,8 Go ou compact 980 Mo), état du
//  téléchargement (progression, pause, reprise, annulation, suppression), mémoire, licence, révision.
//  `LocalModelConsentSheet` : accord explicite avant tout téléchargement (taille, source, réseau, espace
//  libre, données mobiles désactivées par défaut). Aussi ouverte depuis la feuille « Analyse ».
//

import SwiftUI
import NexusCore

struct LocalModelSettingsSection: View {
    @ObservedObject var store: LocalModelStore = .shared

    @State private var consentVariant: LocalModelVariant?
    @State private var confirmDelete = false

    var body: some View {
        let variant = store.selectedVariant
        let machine = store.machine(for: variant)
        Section {
            Picker("Moteur de réponse", selection: $store.enginePreference) {
                ForEach(AnswerEnginePreference.allCases) { preference in
                    Text(preference.label).tag(preference)
                }
            }
            Picker("Modèle local", selection: $store.selectedVariantID) {
                ForEach(LocalModelCatalog.all, id: \.id) { candidate in
                    Text(candidate.id == store.recommendedVariant.id
                         ? "\(candidate.displayName) (recommandé)" : candidate.displayName)
                        .tag(candidate.id)
                }
            }
            Text(variant.summary)
                .font(.hud(.footnote))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            statusRow(machine)
            actionRows(variant: variant, machine: machine)

            LabeledContent("Voit l'image", value: variant.acceptsImages ? "Oui" : "Non (texte lu seulement)")
            LabeledContent("Taille", value: LocalModelFormat.bytes(variant.totalBytes))
            LabeledContent("Mémoire de l'appareil", value: LocalModelFormat.bytes(Int64(clamping: store.physicalMemory)))
            if store.isSupported {
                LabeledContent("En mémoire", value: store.runtimeState.label)
            }
            if let stats = store.lastStats {
                LabeledContent("Dernière réponse",
                               value: "\(stats.generatedTokens) jetons · \(String(format: "%.1f", stats.tokensPerSecond)) jetons/s")
            }
            LabeledContent("Licence", value: variant.license)
            LabeledContent("Source", value: "\(variant.repository) @ \(variant.shortRevision)")
        } header: {
            Text("IA locale")
        } footer: {
            Text(footerText)
        }
        .sheet(item: $consentVariant, onDismiss: {
            for candidate in LocalModelCatalog.all {
                if case .awaitingConsent = store.machine(for: candidate).phase { store.declineConsent(candidate) }
            }
        }) { candidate in
            LocalModelConsentSheet(store: store, variant: candidate) { consentVariant = nil }
        }
        .alert("Supprimer le modèle ?", isPresented: $confirmDelete) {
            Button("Supprimer", role: .destructive) { store.deleteModel(variant) }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("\(LocalModelFormat.bytes(variant.totalBytes)) seront libérés. Il faudra le retélécharger pour l'utiliser.")
        }
    }

    private var footerText: String {
        if !store.isSupported {
            return "Le modèle local exige le GPU d'un iPhone ou d'un iPad réel : indisponible dans le simulateur, aucun téléchargement n'y est proposé."
        }
        return "Téléchargé une seule fois depuis Hugging Face (révision fixe, somme SHA-256 vérifiée), puis tout se fait sur l'appareil, hors ligne : ni image, ni question, ni réponse ne sortent. Le modèle est rangé dans l'app (exclu des sauvegardes) et se décharge de la mémoire après inactivité ou en arrière-plan. « Automatique » utilise l'IA Apple si elle est disponible (elle ne voit pas l'image), sinon ce modèle."
    }

    @ViewBuilder
    private func statusRow(_ machine: ModelDownloadMachine) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: statusIcon(machine))
                    .foregroundStyle(statusColor(machine))
                Text(store.isSupported ? machine.statusText : "Modèle non téléchargé · indisponible dans le simulateur")
                    .font(.hud(.subheadline, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if machine.isActive || isPaused(machine), let fraction = machine.fraction {
                ProgressView(value: fraction)
                    .tint(Theme.cyan)
                if case .waitingForNetwork = machine.phase {
                    Text(store.network.kind == .offline ? "Pas de réseau." : "Réseau actuel : \(store.network.label). Wi-Fi attendu (données mobiles non autorisées).")
                        .font(.hud(.footnote))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func actionRows(variant: LocalModelVariant, machine: ModelDownloadMachine) -> some View {
        if store.isSupported {
            if machine.canRequestDownload {
                Button {
                    store.requestDownload(variant)
                    consentVariant = variant
                } label: {
                    Label("Télécharger… (\(LocalModelFormat.bytes(variant.totalBytes)))", systemImage: "arrow.down.circle")
                }
            }
            if machine.canPause {
                Button { store.pauseDownload(variant) } label: {
                    Label("Mettre en pause", systemImage: "pause.circle")
                }
            }
            if machine.canResume {
                Button { store.resumeDownload(variant) } label: {
                    Label("Reprendre le téléchargement", systemImage: "arrow.clockwise.circle")
                }
            }
            if machine.canCancel {
                Button(role: .destructive) { store.cancelDownload(variant) } label: {
                    Label("Annuler et effacer", systemImage: "xmark.circle")
                }
            }
            if machine.canDelete {
                Button(role: .destructive) { confirmDelete = true } label: {
                    Label("Supprimer le modèle", systemImage: "trash")
                }
            }
            if store.isBusyWithOtherVariant(than: variant) {
                Text("Un autre modèle est en cours de téléchargement : le lancer ici le mettra en pause.")
                    .font(.hud(.footnote))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func isPaused(_ machine: ModelDownloadMachine) -> Bool {
        if case .paused = machine.phase { return true }
        return false
    }

    private func statusIcon(_ machine: ModelDownloadMachine) -> String {
        guard store.isSupported else { return "desktopcomputer.trianglebadge.exclamationmark" }
        switch machine.phase {
        case .ready: return "checkmark.seal.fill"
        case .downloading, .verifying: return "arrow.down.circle.fill"
        case .waitingForNetwork: return "wifi.exclamationmark"
        case .paused: return "pause.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .notDownloaded, .awaitingConsent: return "icloud.and.arrow.down"
        }
    }

    private func statusColor(_ machine: ModelDownloadMachine) -> Color {
        guard store.isSupported else { return Theme.amber }
        switch machine.phase {
        case .ready: return Theme.mint
        case .failed: return Theme.red
        case .paused, .waitingForNetwork: return Theme.amber
        default: return Theme.cyan
        }
    }
}

// MARK: - Consentement

/// Accord avant le téléchargement : rien ne part sans ce bouton.
struct LocalModelConsentSheet: View {
    @ObservedObject var store: LocalModelStore
    let variant: LocalModelVariant
    let onDone: () -> Void

    @State private var allowCellular = false

    var body: some View {
        let plan = store.plan(for: variant)
        let verdict = ModelTransferPlan.storageVerdict(remaining: plan.remainingBytes, available: store.freeBytes)
        let warning = ModelNetworkAdvice.warning(kind: store.network.kind, isExpensive: store.network.isExpensive,
                                                 isConstrained: store.network.isConstrained,
                                                 bytes: plan.remainingBytes)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(variant.displayName)
                            .font(.hud(.title3, weight: .bold))
                        Text(variant.summary)
                            .font(.hud(.subheadline))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        infoRow("arrow.down.circle", "Taille",
                                plan.receivedBytes > 0
                                ? "\(LocalModelFormat.bytes(plan.remainingBytes)) restants sur \(LocalModelFormat.bytes(plan.totalBytes))"
                                : LocalModelFormat.bytes(plan.totalBytes))
                        infoRow("internaldrive", "Espace libre", freeSpaceText(verdict))
                        infoRow("wifi", "Réseau", store.network.label)
                        infoRow("server.rack", "Source", "huggingface.co · \(variant.repository) · révision \(variant.shortRevision)")
                        infoRow("checkmark.shield", "Vérification", "Taille et somme SHA-256 de chaque fichier")
                        infoRow("doc.text", "Licence", variant.license)
                    }
                    .padding(14)
                    .nexusGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                    if let warning = warning {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.hud(.footnote, weight: .semibold))
                            .foregroundStyle(Theme.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Toggle("Autoriser les données mobiles", isOn: $allowCellular)
                        .font(.hud(.subheadline))
                        .tint(Theme.cyan)

                    Text("Hugging Face voit seulement votre adresse IP et les fichiers demandés (aucun compte, aucun identifiant). Une fois téléchargé, le modèle fonctionne hors ligne : images, questions et réponses restent sur l'appareil. Le téléchargement continue un court moment si l'app passe en arrière-plan, puis se met en pause et reprend à votre retour.")
                        .font(.hud(.footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if case .insufficient(let needed, _) = verdict {
                        Text("Libérez au moins \(LocalModelFormat.bytes(needed)) avant de télécharger.")
                            .font(.hud(.footnote, weight: .semibold))
                            .foregroundStyle(Theme.red)
                    }

                    Button {
                        store.startDownload(variant, allowCellular: allowCellular)
                        onDone()
                    } label: {
                        Text("Télécharger \(LocalModelFormat.bytes(plan.remainingBytes))")
                            .font(.hud(.headline, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: Theme.minTouch)
                    }
                    .nexusProminentButton()
                    .disabled(isInsufficient(verdict) || !store.isSupported)
                }
                .padding(20)
            }
            .navigationTitle("Télécharger le modèle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") {
                        store.declineConsent(variant)
                        onDone()
                    }
                }
            }
        }
        .nexusSheetBackground()
        .onAppear { store.refreshFreeSpace() }
    }

    private func infoRow(_ icon: String, _ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(Theme.cyan)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.hud(.caption, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.hud(.subheadline))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func freeSpaceText(_ verdict: ModelTransferPlan.StorageVerdict) -> String {
        guard let free = store.freeBytes else { return "Inconnu" }
        switch verdict {
        case .insufficient(let needed, _):
            return "\(LocalModelFormat.bytes(free)) — insuffisant (il faut \(LocalModelFormat.bytes(needed)))"
        default:
            return LocalModelFormat.bytes(free)
        }
    }

    private func isInsufficient(_ verdict: ModelTransferPlan.StorageVerdict) -> Bool {
        if case .insufficient = verdict { return true }
        return false
    }
}
