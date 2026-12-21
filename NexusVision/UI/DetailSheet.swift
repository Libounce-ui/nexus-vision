//
//  DetailSheet.swift
//  Nexus Vision v0.4
//
//  Feuille « Analyse » (Liquid Glass) de l'objet sélectionné, ou « Lire le texte » de toute l'image :
//  bouton Analyser (lit le texte puis demande à l'IA Apple locale), section « Texte lu » repliable,
//  réponses en flux avec délai du premier mot, rappel de prudence (médicaments, produits chimiques,
//  aliments), suggestions de questions, champ question + dictée, indicateur « Sur l'appareil · hors ligne ».
//  Tout est effacé à la fermeture ou au changement de sélection.
//  `ReadTextButton` : bouton rond à placer dans le dock pour ouvrir le mode « Lire le texte ».
//  v0.5 ia-locale : sans IA Apple, bouton « Télécharger le modèle… » (feuille de consentement), avancement
//  du téléchargement, « Chargement du modèle en mémoire… », disponibilité revérifiée quand le modèle change.
//

import SwiftUI
import UIKit
import NexusCore

struct DetailSheet: View {
    enum Mode: Equatable {
        /// Objet sélectionné : analyse détaillée et questions.
        case object
        /// Toute l'image : lecture de texte et questions sur le texte.
        case readText
    }

    @EnvironmentObject private var model: AppModel
    @ObservedObject var answers: AnswerService
    let mode: Mode

    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var showText = false
    @ObservedObject private var localModels = LocalModelStore.shared   // v0.5 ia-locale
    @State private var consentVariant: LocalModelVariant?   // v0.5 ia-locale

    private var isObjectMode: Bool { mode == .object }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header
                        if let notice = answers.availability.message {
                            availabilityBanner(notice, blocking: !answers.availability.isAvailable)
                        }
                        localModelStatus   // v0.5 ia-locale
                        actions
                        if let notice = answers.safetyNotice {
                            SafetyNoticeCard(text: notice)
                        }
                        textSection
                        ForEach(answers.entries) { entry in
                            AnswerEntryCard(entry: entry, onSpeak: { answers.speakEntry(entry) })
                                .id(entry.id)
                        }
                        suggestions
                        privacyFooter
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: answers.entries.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
            .safeAreaInset(edge: .bottom) {
                QuestionBar(answers: answers, dictation: answers.dictation, question: $question,
                            placeholder: isObjectMode ? "Une question sur cet objet…" : "Une question sur ce texte…",
                            onSend: send)
            }
            .navigationTitle(isObjectMode ? "Analyse" : "Lire le texte")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        answers.readAloud.toggle()
                    } label: {
                        Image(systemName: answers.readAloud ? "speaker.wave.2.fill" : "speaker.slash")
                    }
                    .accessibilityLabel(answers.readAloud ? "Lecture à voix haute activée" : "Lecture à voix haute désactivée")
                    .accessibilityHint("Lit les réponses à voix haute")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .nexusSheetBackground()
        .preferredColorScheme(.dark)
        .tint(Theme.cyan)
        .onAppear(perform: start)
        .onDisappear { answers.end() }
        .onChange(of: model.currentSelectionID) { _, newID in
            guard isObjectMode else { return }
            if let id = newID {
                answers.begin(scope: .object(id))   // nouvel objet : conversation effacée
            } else {
                dismiss()
            }
        }
        // v0.5 ia-locale — modèle téléchargé, supprimé, chargé ou moteur changé : disponibilité revérifiée.
        .onChange(of: localModels.machines) { _, _ in answers.refreshAvailability() }
        .onChange(of: localModels.runtimeState) { _, _ in answers.refreshAvailability() }
        .onChange(of: localModels.enginePreference) { _, _ in answers.refreshAvailability() }
        .onChange(of: localModels.selectedVariantID) { _, _ in answers.refreshAvailability() }
        .sheet(item: $consentVariant, onDismiss: {
            let variant = localModels.selectedVariant
            if case .awaitingConsent = localModels.machine(for: variant).phase { localModels.declineConsent(variant) }
        }) { variant in
            LocalModelConsentSheet(store: localModels, variant: variant) { consentVariant = nil }
        }
    }

    // MARK: v0.5 ia-locale — modèle local

    /// Bouton de téléchargement (si aucune IA n'est prête), avancement, chargement en mémoire.
    @ViewBuilder
    private var localModelStatus: some View {
        let variant = localModels.selectedVariant
        let machine = localModels.machine(for: variant)
        if localModels.runtimeState == .loading && answers.availability.isAvailable {
            Label("Chargement du modèle en mémoire… (quelques secondes, la première fois)", systemImage: "memorychip")
                .font(.hud(.footnote, weight: .medium))
                .foregroundStyle(Theme.textDim)
        } else if localModels.isSupported && !answers.availability.isAvailable {
            if machine.canRequestDownload {
                Button {
                    localModels.requestDownload(variant)
                    consentVariant = variant
                } label: {
                    Label("Télécharger le modèle… (\(LocalModelFormat.bytes(variant.totalBytes)))",
                          systemImage: "arrow.down.circle")
                        .font(.hud(.subheadline, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: Theme.minTouch)
                }
                .nexusProminentButton()
            } else if machine.canResume {
                Button {
                    localModels.resumeDownload(variant)
                } label: {
                    Label("Reprendre le téléchargement", systemImage: "arrow.clockwise.circle")
                        .font(.hud(.subheadline, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: Theme.minTouch)
                }
                .nexusGlassButton()
            } else if machine.isActive, let fraction = machine.fraction {
                ProgressView(value: fraction)
                    .tint(Theme.cyan)
                    .accessibilityLabel("Téléchargement du modèle \(LocalModelFormat.percent(fraction))")
            }
        }
    }

    // MARK: Contexte

    private var context: AnswerObjectContext {
        isObjectMode ? AnswerObjectContext.make(from: model) : .none
    }

    /// Zone à lire : objet sélectionné (dernière boîte connue), ou toute l'image.
    private var readBox: NRect? {
        guard isObjectMode else { return nil }
        return model.selection?.box ?? model.lastTrackedBox
    }

    private var isSearching: Bool {
        if case .searching = model.selection?.phase { return true }
        return false
    }

    private func start() {
        if isObjectMode {
            answers.begin(scope: .object(model.currentSelectionID ?? -1))
        } else {
            answers.begin(scope: .wholeImage)
            if answers.entries.isEmpty { answers.readAllText(box: nil) }
        }
    }

    private func send(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        answers.ask(q, context: context, box: readBox)
        question = ""
    }

    // MARK: En-tête

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: isObjectMode ? "sparkle.magnifyingglass" : "text.viewfinder")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: [Theme.cyan, Theme.violet],
                                                startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 52, height: 52)
                .nexusGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.rounded(.title3, weight: .bold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .accessibilityAddTraits(.isHeader)
                OnDeviceBadge(available: answers.availability.isAvailable, name: answers.engineName)
                if isObjectMode && isSearching {
                    Label("Cible hors champ : la lecture se fera à sa dernière position.", systemImage: "scope")
                        .font(.hud(.caption, weight: .medium))
                        .foregroundStyle(Theme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var title: String {
        guard isObjectMode else { return "Texte de l'image" }
        if let s = model.selection { return AppModel.capitalizeFirst(s.name) }
        return model.selectionTitle ?? "Objet sélectionné"
    }

    private func availabilityBanner(_ message: String, blocking: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(message, systemImage: blocking ? "exclamationmark.triangle.fill" : "info.circle")
                .font(.hud(.footnote, weight: .medium))
                .foregroundStyle(blocking ? Theme.amber : Theme.textDim)
                .fixedSize(horizontal: false, vertical: true)
            if blocking {
                Text("Le texte lu et la fiche de l'objet restent disponibles.")
                    .font(.hud(.caption))
                    .foregroundStyle(Theme.textDim)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nexusGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous),
                    tint: blocking ? Theme.amber.opacity(0.18) : nil)
    }

    // MARK: Actions

    private var actions: some View {
        HStack(spacing: 10) {
            if answers.isBusy {
                Button {
                    answers.cancel()
                } label: {
                    Label("Arrêter", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .nexusGlassButton()
                .accessibilityHint("Interrompt la lecture ou la réponse en cours")
            } else if isObjectMode {
                Button {
                    answers.analyze(context: context, box: readBox)
                } label: {
                    Label("Analyser", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .nexusProminentButton(tint: Theme.cyan)
                .disabled(!model.hasSelection)
                .accessibilityHint("Lit le texte de l'objet puis l'identifie précisément")

                Button {
                    answers.readAllText(box: readBox, context: context)
                } label: {
                    Label("Lire le texte", systemImage: "text.viewfinder")
                }
                .nexusGlassButton()
                .disabled(!model.hasSelection)
            } else {
                Button {
                    answers.readAllText(box: nil)
                } label: {
                    Label("Relire le texte", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .nexusProminentButton(tint: Theme.cyan)
            }
        }
    }

    // MARK: Texte lu

    @ViewBuilder
    private var textSection: some View {
        if answers.isReadingText {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Lecture du texte…")
                    .font(.hud(.subheadline, weight: .medium))
                    .foregroundStyle(Theme.textDim)
            }
            .accessibilityElement(children: .combine)
        } else if let reading = answers.reading {
            VStack(alignment: .leading, spacing: 8) {
                DisclosureGroup(isExpanded: $showText) {
                    textBody(reading)
                        .padding(.top, 8)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(textTitle)
                            .font(.hud(.subheadline, weight: .semibold))
                            .foregroundStyle(Theme.text)
                        Text(textSubtitle(reading))
                            .font(.hud(.caption))
                            .foregroundStyle(Theme.textDim)
                    }
                }
                .tint(Theme.textDim)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .nexusGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    private var textTitle: String {
        let n = answers.cleanedText?.lines.count ?? 0
        switch n {
        case 0: return "Texte lu : rien de lisible"
        case 1: return "Texte lu (1 ligne)"
        default: return "Texte lu (\(n) lignes)"
        }
    }

    private func textSubtitle(_ reading: TextReading) -> String {
        var parts: [String] = []
        if isObjectMode { parts.append(answers.evidence.label) }
        parts.append("lu en " + Self.seconds(reading.milliseconds / 1000))
        if let cleaned = answers.cleanedText, cleaned.isTruncated { parts.append("tronqué") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func textBody(_ reading: TextReading) -> some View {
        if let failure = reading.failure {
            Label(failure, systemImage: "exclamationmark.circle")
                .font(.hud(.footnote, weight: .medium))
                .foregroundStyle(Theme.amber)
                .fixedSize(horizontal: false, vertical: true)
        } else if let cleaned = answers.cleanedText, !cleaned.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(cleaned.text)
                    .font(.hud(.body))
                    .foregroundStyle(Theme.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button {
                        answers.speak?(cleaned.text)
                    } label: {
                        Label("Écouter", systemImage: "speaker.wave.2")
                    }
                    .nexusGlassButton()
                    Button {
                        UIPasteboard.general.string = cleaned.text
                    } label: {
                        Label("Copier", systemImage: "doc.on.doc")
                    }
                    .nexusGlassButton()
                }
            }
        } else {
            Text("Aucun texte lisible. Rapprochez-vous, évitez les reflets et tenez l'objet immobile.")
                .font(.hud(.footnote))
                .foregroundStyle(Theme.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Suggestions

    private var suggestions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(AnswerPrompting.suggestedQuestions(hasObject: isObjectMode), id: \.self) { s in
                    Button {
                        send(s)
                    } label: {
                        Text(s)
                            .font(.hud(.footnote, weight: .medium))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .background(Capsule().fill(Theme.fill))
                            .overlay(Capsule().stroke(Theme.hairline, lineWidth: 0.5))
                            .frame(minHeight: Theme.minTouch)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle())
                    .disabled(isObjectMode && !model.hasSelection)
                    .accessibilityLabel("Demander : \(s)")
                }
            }
        }
    }

    private var privacyFooter: some View {
        Label("Tout reste sur cet appareil : aucune image, aucun texte ni aucune question n'est envoyé ou enregistré. La conversation est effacée à la fermeture.",
              systemImage: "lock.shield")
            .font(.hud(.caption))
            .foregroundStyle(Theme.textFaint)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// « 1,2 s » (séparateur décimal de la langue).
    static func seconds(_ value: Double) -> String {
        let v = value.isFinite ? max(0, value) : 0
        return v.formatted(.number.precision(.fractionLength(1))) + " s"
    }
}

// MARK: - Contexte depuis AppModel

extension AnswerObjectContext {
    /// Ce que l'application sait de l'objet sélectionné (nom, autres noms, catégorie, fiche).
    @MainActor
    static func make(from model: AppModel) -> AnswerObjectContext {
        guard let s = model.selection else {
            guard model.hasSelection else { return .none }
            return AnswerObjectContext(name: model.selectionTitle ?? "objet", category: model.selectionCategory,
                                       usage: model.selectionUsage)
        }
        var summary: String?
        if let guess = model.selectionGuess, let fiche = KnowledgeBase.shared.fiche(for: guess) {
            summary = fiche.summary
        }
        return AnswerObjectContext(name: s.name, category: s.category, summary: summary, usage: s.usage,
                                   alternatives: s.alternatives, confidence: s.confidence,
                                   sourceLabel: sourceLabel(s.source))
    }

    private static func sourceLabel(_ source: LabelSource) -> String {
        switch source {
        case .detector: return "détecteur d'objets (80 classes)"
        case .vocabulary: return "vocabulaire ouvert"
        case .taught: return "appris par l'utilisateur"
        case .demo: return "simulation"
        default: return "reconnaissance visuelle"
        }
    }
}

// MARK: - Éléments

/// « Sur l'appareil · hors ligne » (ou IA indisponible).
private struct OnDeviceBadge: View {
    let available: Bool
    let name: String

    var body: some View {
        let color = available ? Theme.mint : Theme.amber
        Label(available ? "Sur l'appareil · hors ligne" : "IA locale indisponible",
              systemImage: available ? "lock.shield.fill" : "exclamationmark.shield")
            .font(.hud(.caption, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(minHeight: 24)
            .background(Capsule().fill(color.opacity(0.15)))
            .accessibilityLabel(available ? "\(name), traitement sur l'appareil, hors ligne" : "IA locale indisponible")
    }
}

/// Rappel de prudence (médicament, produit chimique, aliment).
private struct SafetyNoticeCard: View {
    let text: String

    var body: some View {
        Label {
            Text(text)
                .font(.hud(.footnote, weight: .medium))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "cross.case.fill")
                .foregroundStyle(Theme.amber)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nexusGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), tint: Theme.amber.opacity(0.16))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Prudence. \(text)")
    }
}

/// Une demande et sa réponse (en flux).
private struct AnswerEntryCard: View {
    let entry: AnswerService.Entry
    let onSpeak: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.hud(.caption, weight: .semibold))
                    .foregroundStyle(Theme.cyan)
                Text(entry.title)
                    .font(.hud(.subheadline, weight: .semibold))
                    .foregroundStyle(Theme.textDim)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if entry.isFinished, !entry.answer.isEmpty {
                    Button(action: onSpeak) {
                        Image(systemName: "speaker.wave.2")
                            .font(.hud(.footnote, weight: .semibold))
                            .foregroundStyle(Theme.textDim)
                            .frame(width: Theme.minTouch, height: Theme.minTouch)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle())
                    .padding(.vertical, -10)
                    .accessibilityLabel("Lire cette réponse à voix haute")
                }
            }

            if !entry.answer.isEmpty {
                Text(entry.answer)
                    .font(.hud(.body))
                    .foregroundStyle(Theme.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .animation(nil, value: entry.answer)
            }

            statusRow
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nexusGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var icon: String {
        switch entry.kind {
        case .analysis: return "sparkles"
        case .question: return "questionmark.bubble"
        case .readText: return "text.viewfinder"
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch entry.status {
        case .readingText:
            progress("Lecture du texte…")
        case .thinking:
            progress("Réflexion sur l'appareil…")
        case .streaming:
            timing
        case .done:
            timing
        case .cancelled:
            Text("Interrompu")
                .font(.hud(.caption, weight: .medium))
                .foregroundStyle(Theme.textFaint)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .font(.hud(.footnote, weight: .medium))
                .foregroundStyle(Theme.amber)
                .fixedSize(horizontal: false, vertical: true)
        case .unavailable(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.hud(.footnote, weight: .medium))
                .foregroundStyle(Theme.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.hud(.caption, weight: .medium))
                .foregroundStyle(Theme.textDim)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var timing: some View {
        let parts = timingParts
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(.metric(.caption2))
                .foregroundStyle(Theme.textFaint)
        }
    }

    private var timingParts: [String] {
        var parts: [String] = []
        if let first = entry.firstWordSeconds { parts.append("1er mot " + DetailSheet.seconds(first)) }
        if let total = entry.totalSeconds { parts.append("total " + DetailSheet.seconds(total)) }
        return parts
    }
}

/// Champ question + dictée + envoi, en bas de la feuille.
private struct QuestionBar: View {
    @ObservedObject var answers: AnswerService
    @ObservedObject var dictation: QuestionDictation
    @Binding var question: String
    let placeholder: String
    let onSend: (String) -> Void

    @FocusState private var focused: Bool

    private var trimmed: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if dictation.isListening {
                HStack(spacing: 8) {
                    Image(systemName: "mic.fill")
                        .foregroundStyle(Theme.red)
                        .symbolEffect(.pulse)
                    Text(dictation.partialText.isEmpty ? "Micro actif — parlez…" : dictation.partialText)
                        .font(.hud(.footnote, weight: .medium))
                        .foregroundStyle(Theme.text)
                        .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Micro actif. \(dictation.partialText)")
            } else if let message = dictation.message {
                Text(message)
                    .font(.hud(.caption, weight: .medium))
                    .foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                TextField(placeholder, text: $question)
                    .font(.hud(.body))
                    .focused($focused)
                    .submitLabel(.send)
                    .onSubmit(sendTyped)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.fill))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(focused ? Theme.cyan.opacity(0.6) : Theme.hairline, lineWidth: 1)
                    )
                    .accessibilityLabel("Question")

                GlassIconButton(systemName: dictation.isListening ? "stop.fill" : "mic.fill",
                                label: dictation.isListening ? "Arrêter la dictée" : "Dicter une question",
                                tint: dictation.isListening ? Theme.red.opacity(0.35) : nil,
                                iconColor: dictation.isListening ? Theme.red : Theme.text,
                                size: 48) {
                    focused = false
                    answers.stopSpeaking?()
                    dictation.toggle { text in
                        onSend(text)
                    }
                }

                GlassIconButton(systemName: "arrow.up", label: "Envoyer la question",
                                tint: trimmed.isEmpty ? nil : Theme.cyan.opacity(0.35),
                                iconColor: trimmed.isEmpty ? Theme.textFaint : Theme.text,
                                size: 48, action: sendTyped)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(.ultraThinMaterial)
    }

    private func sendTyped() {
        guard !trimmed.isEmpty else { return }
        focused = false
        onSend(trimmed)
    }
}

// MARK: - Bouton « Lire le texte » (dock)

/// Bouton rond « Lire le texte » (toute l'image, sans sélection) ; ouvre `DetailSheet` en mode lecture.
/// À placer dans le dock / la barre d'outils (`ContentView`).
struct ReadTextButton: View {
    @EnvironmentObject private var model: AppModel
    var size: CGFloat = 50
    @State private var showSheet = false

    var body: some View {
        GlassIconButton(systemName: "text.viewfinder", label: "Lire le texte", size: size) {
            showSheet = true
        }
        .accessibilityHint("Lit le texte visible dans toute l'image, sur l'appareil")
        .sheet(isPresented: $showSheet) {
            DetailSheet(answers: model.answers, mode: .readText)
                .environmentObject(model)
        }
    }
}
