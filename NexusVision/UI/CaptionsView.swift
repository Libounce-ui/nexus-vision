//
//  CaptionsView.swift
//  Nexus Vision v0.4
//
//  Interface des sous-titres en direct (CaptionService) :
//   • CaptionsOverlay      — bandeau en bas de l'écran par-dessus la caméra (gros texte, 1 à 4 lignes,
//                            texte en cours plus clair, défilement doux) + panneau et confirmations ;
//   • CaptionsPanel        — feuille « Transcription » (historique, recherche, tailles, contraste, partage
//                            manuel, effacer) et « Résumé » (analyse locale, résumé IA facultatif) ;
//   • CaptionsDockButton   — bouton « Sous-titres » du dock ;
//   • CaptionsMicIndicator — témoin « Micro · sous-titres » pour la capsule du haut ;
//   • CaptionsSettingsSection — section des Réglages.
//  Accessibilité (sourds et malentendants) : taille réglable jusqu'à « Géant », contraste élevé, fond opaque,
//  Dynamic Type, VoiceOver (libellés, valeur du bandeau), cibles tactiles ≥ 44 pt.
//

import SwiftUI
import NexusCore

// MARK: - Calque principal

/// À poser en bas du HUD (au-dessus du dock). Ne prend de place que lorsque les sous-titres sont actifs.
struct CaptionsOverlay: View {
    @ObservedObject var service: CaptionService
    /// iPhone : texte un peu plus petit, marges réduites.
    var compact: Bool = false
    var maxWidth: CGFloat = 820

    @State private var showPanel = false
    @State private var panelTab: CaptionsPanel.Tab = .transcript
    @State private var confirmStop = false
    @State private var appliedLaunchArguments = false

    var body: some View {
        VStack(spacing: 0) {
            if service.isPresented {
                CaptionsBanner(service: service,
                               compact: compact,
                               onExpand: { openPanel(.transcript) },
                               onStop: requestStop)
                    .frame(maxWidth: maxWidth)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.86), value: service.isPresented)
        .sheet(isPresented: $showPanel) {
            CaptionsPanel(service: service, initialTab: panelTab)
        }
        .captionsStopConfirmation(service: service, isPresented: $confirmStop, onShare: { openPanel(.transcript) })
        .onAppear(perform: applyLaunchArguments)
    }

    private func openPanel(_ tab: CaptionsPanel.Tab) {
        panelTab = tab
        showPanel = true
    }

    private func requestStop() {
        if service.transcript.isEmpty {
            service.stop()
        } else {
            confirmStop = true
        }
    }

    /// CI : `-NexusCaptionsPanel` / `-NexusCaptionsSummary` ouvrent le panneau peu après le lancement.
    private func applyLaunchArguments() {
        guard !appliedLaunchArguments else { return }
        appliedLaunchArguments = true
        let args = ProcessInfo.processInfo.arguments
        let tab: CaptionsPanel.Tab?
        if args.contains(CaptionService.summaryLaunchArgument) {
            tab = .summary
        } else if args.contains(CaptionService.panelLaunchArgument) {
            tab = .transcript
        } else {
            tab = nil
        }
        guard let tab else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            openPanel(tab)
        }
    }
}

// MARK: - Bandeau

struct CaptionsBanner: View {
    @ObservedObject var service: CaptionService
    var compact: Bool = false
    let onExpand: () -> Void
    let onStop: () -> Void

    @ScaledMetric(relativeTo: .title2) private var baseSize: CGFloat = 24
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let bottomID = "captions.bottom"

    private var fontSize: CGFloat { baseSize * CGFloat(service.textSize.scale) * (compact ? 0.88 : 1) }
    private var rows: Int { min(4, max(1, service.bannerLines)) }
    private var textHeight: CGFloat { fontSize * 1.32 * CGFloat(rows) + 4 }
    private var opaque: Bool { service.opaqueBackground || service.highContrast }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            statusRow
            if !service.transcript.isEmpty {
                captionText
            } else if service.state == .listening {
                Text("À l'écoute… les paroles s'afficheront ici.")
                    .font(.system(size: fontSize * 0.8, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textDim)
                    .frame(maxWidth: .infinity, minHeight: fontSize * 1.4, alignment: .leading)
            }
            if let notice = service.notice {
                Text(notice)
                    .font(.hud(.caption, weight: .medium))
                    .foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, compact ? 12 : 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(CaptionsBackground(opaque: opaque))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sous-titres en direct")
    }

    // MARK: En-tête : témoin, niveau, commandes

    private var header: some View {
        HStack(spacing: 6) {
            CaptionsStatusPill(service: service)
            if service.state == .listening {
                CaptionsLevelMeter(meter: service.meter, color: service.isSimulation ? Theme.amber : Theme.red)
            }
            Spacer(minLength: 0)
            DockButton(systemName: pauseSymbol, label: pauseLabel,
                       color: service.isPaused ? Theme.amber : Theme.text) {
                service.togglePause()
            }
            DockButton(systemName: "arrow.up.left.and.arrow.down.right",
                       label: "Ouvrir la transcription complète", color: Theme.text, action: onExpand)
            DockButton(systemName: "xmark", label: "Arrêter les sous-titres et effacer le texte",
                       color: Theme.red, action: onStop)
        }
    }

    private var pauseSymbol: String {
        switch service.state {
        case .failed: return "arrow.clockwise"
        case .paused, .idle: return "play.fill"
        default: return "pause.fill"
        }
    }

    private var pauseLabel: String {
        switch service.state {
        case .failed: return "Réessayer"
        case .paused, .idle: return "Reprendre l'écoute"
        default: return "Mettre en pause (micro coupé, texte gardé)"
        }
    }

    // MARK: État (préparation, téléchargement, erreur)

    @ViewBuilder
    private var statusRow: some View {
        switch service.state {
        case .preparing(let message):
            HStack(spacing: 10) {
                ProgressView().tint(Theme.cyan)
                Text(message)
                    .font(.hud(.subheadline, weight: .medium))
                    .foregroundStyle(Theme.text)
            }
            .accessibilityElement(children: .combine)
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 6) {
                Text("Téléchargement du modèle français d'Apple (une seule fois)…")
                    .font(.hud(.subheadline, weight: .medium))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let fraction {
                    ProgressView(value: fraction).tint(Theme.cyan)
                } else {
                    ProgressView().progressViewStyle(.linear).tint(Theme.cyan)
                }
            }
            .accessibilityElement(children: .combine)
        case .failed(let message):
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.amber)
                Text(message)
                    .font(.hud(.subheadline, weight: .medium))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        case .paused(let reason?):
            Text(reason)
                .font(.hud(.caption, weight: .medium))
                .foregroundStyle(Theme.amber)
        default:
            EmptyView()
        }
    }

    // MARK: Texte

    private var captionText: some View {
        let lines = service.displayLines(limit: 6)
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: fontSize * 0.25) {
                        ForEach(lines) { line in
                            CaptionLineText(line: line, fontSize: fontSize, highContrast: service.highContrast)
                                .id(line.id)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: textHeight, alignment: .bottomLeading)
                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomID)
                }
            }
            .scrollDisabled(true)
            .frame(height: textHeight)
            .mask(
                LinearGradient(stops: [.init(color: .clear, location: 0),
                                       .init(color: .black, location: rows > 1 ? 0.22 : 0.05),
                                       .init(color: .black, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            )
            .onAppear {
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
            .onChange(of: service.transcript.revision) { _, _ in
                // v0.5 : pendant la parole (texte en cours), le bandeau suit sans animation (pas de retard
                // d'affichage) ; seule la fin d'une réplique glisse en douceur.
                if reduceMotion || service.transcript.volatile != nil {
                    proxy.scrollTo(Self.bottomID, anchor: .bottom)
                } else {
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(Self.bottomID, anchor: .bottom)
                    }
                }
            }
            .onChange(of: fontSize) { _, _ in
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onExpand)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Dernières paroles")
        .accessibilityValue(lines.suffix(2).map(\.text).joined(separator: " "))
        .accessibilityHint("Touchez deux fois pour ouvrir la transcription complète.")
        .accessibilityAddTraits([.isButton, .updatesFrequently])
    }
}

/// Une réplique : texte finalisé + texte en cours (plus clair).
struct CaptionLineText: View {
    let line: CaptionDisplayLine
    let fontSize: CGFloat
    let highContrast: Bool

    var body: some View {
        Text(attributed)
            .font(.system(size: fontSize, weight: .semibold, design: .rounded))
            .lineSpacing(fontSize * 0.06)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .shadow(color: Color.black.opacity(highContrast ? 0 : 0.55), radius: 2, x: 0, y: 1)
    }

    private var attributed: AttributedString {
        var result = AttributedString(line.finalText)
        result.foregroundColor = highContrast ? Color.white : Theme.text
        if !line.volatileText.isEmpty {
            var tail = AttributedString((line.finalText.isEmpty ? "" : " ") + line.volatileText)
            tail.foregroundColor = highContrast ? Color(white: 0.8) : Theme.textDim
            result.append(tail)
        }
        return result
    }
}

/// Verre Liquid Glass par défaut ; fond noir opaque (contraste maximal) sur demande.
struct CaptionsBackground: ViewModifier {
    var opaque: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
        if opaque {
            content
                .background(shape.fill(Color.black.opacity(0.9)))
                .overlay(shape.stroke(Color.white.opacity(0.25), lineWidth: 1))
        } else {
            content.nexusGlass(in: shape)
        }
    }
}

// MARK: - Témoins

/// Pastille d'état : « Micro · sous-titres » (rouge, micro ouvert), « SIMULATION », « En pause »…
struct CaptionsStatusPill: View {
    @ObservedObject var service: CaptionService

    var body: some View {
        HStack(spacing: 6) {
            if service.isListening && !service.isSimulation {
                RecordingDot()
            } else {
                Image(systemName: symbol)
                    .font(.hud(.caption, weight: .bold))
                    .foregroundStyle(color)
            }
            Text(title)
                .font(.hud(.caption, weight: .semibold))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
        .background(Capsule().fill(color.opacity(0.2)))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var title: String {
        if service.isSimulation {
            return service.isPaused ? "SIMULATION · pause" : "SIMULATION"
        }
        switch service.state {
        case .listening: return "Micro · sous-titres"
        case .preparing, .downloading: return "Préparation"
        case .paused: return "En pause"
        case .failed: return "Erreur"
        case .idle: return "Sous-titres"
        }
    }

    private var symbol: String {
        if service.isSimulation { return "play.rectangle.fill" }
        switch service.state {
        case .listening: return "mic.fill"
        case .preparing, .downloading: return "hourglass"
        case .paused: return "pause.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .idle: return "captions.bubble"
        }
    }

    private var color: Color {
        if service.isSimulation { return Theme.amber }
        switch service.state {
        case .listening: return Theme.red
        case .preparing, .downloading: return Theme.cyan
        case .paused, .failed: return Theme.amber
        case .idle: return Theme.textDim
        }
    }

    private var accessibilityText: String {
        if service.isSimulation { return "Simulation des sous-titres, aucun micro utilisé" }
        switch service.state {
        case .listening: return "Micro actif, sous-titres en cours"
        case .preparing, .downloading: return "Sous-titres en préparation"
        case .paused: return "Sous-titres en pause, micro coupé"
        case .failed: return "Sous-titres en erreur, micro coupé"
        case .idle: return "Sous-titres désactivés"
        }
    }
}

/// Témoin pour la capsule du haut : visible seulement quand les sous-titres sont actifs.
struct CaptionsMicIndicator: View {
    @ObservedObject var service: CaptionService

    var body: some View {
        if service.isPresented {
            CaptionsStatusPill(service: service)
        }
    }
}

/// Petit vu-mètre (niveau du micro). Observe seulement le niveau : le texte n'est pas redessiné.
struct CaptionsLevelMeter: View {
    @ObservedObject var meter: CaptionMeter
    var color: Color = Theme.red

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(meter.history.enumerated()), id: \.offset) { _, value in
                Capsule()
                    .fill(color.opacity(0.9))
                    .frame(width: 3, height: 4 + 16 * CGFloat(value))
            }
        }
        .frame(height: 22)
        .animation(.linear(duration: 0.08), value: meter.history)
        .accessibilityHidden(true)
    }
}

// MARK: - Bouton du dock

struct CaptionsDockButton: View {
    @ObservedObject var service: CaptionService
    @State private var confirmStop = false

    var body: some View {
        DockButton(systemName: service.isPresented ? "captions.bubble.fill" : "captions.bubble",
                   label: service.isPresented ? "Arrêter les sous-titres" : "Activer les sous-titres (micro)",
                   color: iconColor) {
            if !service.isPresented {
                service.start()
            } else if service.transcript.isEmpty {
                service.stop()
            } else {
                confirmStop = true
            }
        }
        .accessibilityHint(hint)
        .captionsStopConfirmation(service: service, isPresented: $confirmStop, onShare: nil)
    }

    private var hint: String {
        if service.isPresented { return "Coupe le micro et efface le texte." }
        return "Affiche en direct ce que disent les personnes autour de vous. Traitement sur l'appareil, rien n'est enregistré."
    }

    private var iconColor: Color {
        if service.isListening { return Theme.red }
        if service.isPresented { return Theme.amber }
        return Theme.text
    }
}

// MARK: - Confirmation d'arrêt

struct CaptionsStopConfirmation: ViewModifier {
    @ObservedObject var service: CaptionService
    @Binding var isPresented: Bool
    var onShare: (() -> Void)?

    func body(content: Content) -> some View {
        content.confirmationDialog("Arrêter les sous-titres ?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Arrêter et effacer le texte", role: .destructive) {
                service.stop()
            }
            if let onShare {
                Button("Ouvrir la transcription pour la partager") {
                    onShare()
                }
            }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Le texte n'est gardé qu'en mémoire : il sera effacé. Partagez-le d'abord si vous voulez le conserver.")
        }
    }
}

extension View {
    func captionsStopConfirmation(service: CaptionService, isPresented: Binding<Bool>,
                                  onShare: (() -> Void)?) -> some View {
        modifier(CaptionsStopConfirmation(service: service, isPresented: isPresented, onShare: onShare))
    }
}

// MARK: - Panneau « Transcription » / « Résumé »

struct CaptionShareItem: Identifiable {
    let id = UUID()
    let text: String
}

struct CaptionsPanel: View {
    enum Tab: Hashable {
        case transcript
        case summary
    }

    @ObservedObject var service: CaptionService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var tab: Tab
    @State private var query = ""
    @State private var confirmClear = false
    @State private var confirmStop = false
    @State private var shareItem: CaptionShareItem?
    @State private var scrollTarget: Int?
    @State private var followLive = true

    @ScaledMetric(relativeTo: .body) private var rowBase: CGFloat = 19

    private static let liveID = "captions.live"

    init(service: CaptionService, initialTab: Tab = .transcript) {
        _service = ObservedObject(wrappedValue: service)
        _tab = State(initialValue: initialTab)
    }

    private var rowSize: CGFloat { rowBase * CGFloat(service.textSize.scale) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Affichage", selection: $tab) {
                    Text("Transcription").tag(Tab.transcript)
                    Text("Résumé").tag(Tab.summary)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                Group {
                    switch tab {
                    case .transcript: transcriptTab
                    case .summary: summaryTab
                    }
                }
                .frame(maxHeight: .infinity)

                controlBar
            }
            .background(panelBackground)
            .navigationTitle("Sous-titres en direct")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                        prompt: "Rechercher dans le texte")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { displayMenu }
                ToolbarItem(placement: .topBarTrailing) { shareMenu }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
        }
        .tint(Theme.cyan)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .nexusSheetBackground()
        .sheet(item: $shareItem) { item in
            ActivityView(items: [item.text])
        }
        .captionsStopConfirmation(service: service, isPresented: $confirmStop, onShare: nil)
        .alert("Effacer le texte ?", isPresented: $confirmClear) {
            Button("Effacer", role: .destructive) { service.clearText() }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("La transcription en mémoire sera effacée. L'écoute continue si elle est active.")
        }
    }

    @ViewBuilder
    private var panelBackground: some View {
        if service.highContrast {
            Color.black.ignoresSafeArea()
        } else {
            NexusBackdrop()
        }
    }

    // MARK: Barre d'outils

    private var displayMenu: some View {
        Menu {
            Picker("Taille du texte", selection: $service.textSize) {
                ForEach(CaptionService.TextSize.allCases) { size in
                    Text(size.label).tag(size)
                }
            }
            Toggle("Contraste élevé", isOn: $service.highContrast)
            Toggle("Fond opaque du bandeau", isOn: $service.opaqueBackground)
            Toggle("Horodatage", isOn: $service.showTimestamps)
        } label: {
            Label("Affichage", systemImage: "textformat.size")
        }
        .accessibilityLabel("Options d'affichage : taille du texte, contraste")
    }

    private var shareMenu: some View {
        Menu {
            Button {
                shareItem = CaptionShareItem(text: service.exportText(includeSummary: false))
            } label: {
                Label("Partager la transcription", systemImage: "doc.plaintext")
            }
            Button {
                shareItem = CaptionShareItem(text: service.exportText(includeSummary: true))
            } label: {
                Label("Partager avec le résumé", systemImage: "list.bullet.rectangle")
            }
        } label: {
            Label("Partager", systemImage: "square.and.arrow.up")
        }
        .disabled(service.transcript.isEmpty)
        .accessibilityHint("Partage manuel du texte. Rien n'est enregistré automatiquement.")
    }

    // MARK: Transcription

    @ViewBuilder
    private var transcriptTab: some View {
        let lines = service.transcript.search(query)
        if service.transcript.isEmpty {
            ContentUnavailableView("Aucune transcription",
                                   systemImage: "captions.bubble",
                                   description: Text(emptyHint))
        } else if lines.isEmpty && !query.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            ScrollViewReader { proxy in
                List {
                    if service.isSimulation {
                        simulationNote
                            .listRowBackground(Color.clear)
                    }
                    if service.transcript.droppedLineCount > 0 {
                        Text("Mémoire bornée : les répliques les plus anciennes (plus de 30 min) ont été retirées.")
                            .font(.hud(.caption))
                            .foregroundStyle(Theme.textFaint)
                            .listRowBackground(Color.clear)
                    }
                    ForEach(lines) { line in
                        CaptionHistoryRow(line: line,
                                          query: query,
                                          fontSize: rowSize,
                                          showTimestamp: service.showTimestamps,
                                          highContrast: service.highContrast,
                                          isTarget: line.id == scrollTarget)
                            .id(line.id)
                            .listRowBackground(Color.clear)
                    }
                    if query.trimmingCharacters(in: .whitespaces).isEmpty, let live = service.transcript.volatile {
                        liveRow(live)
                            .id(Self.liveID)
                            .listRowBackground(Color.clear)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .onAppear {
                    if let target = scrollTarget {
                        proxy.scrollTo(target, anchor: .center)
                    } else {
                        scrollToEnd(proxy, animated: false)
                    }
                }
                .onChange(of: service.transcript.revision) { _, _ in
                    guard followLive, query.isEmpty else { return }
                    scrollToEnd(proxy, animated: !reduceMotion)
                }
                .onChange(of: scrollTarget) { _, target in
                    guard let target else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }
        }
    }

    private var emptyHint: String {
        if service.isStartingOrRunning {
            return "Les paroles entendues s'afficheront ici."
        }
        return "Activez les sous-titres : ce que disent les personnes autour de vous s'affichera ici, sans enregistrement."
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, animated: Bool) {
        let live = service.transcript.volatile != nil
        let lastID = service.transcript.lines.last?.id
        guard live || lastID != nil else { return }
        let scroll: () -> Void = {
            if live {
                proxy.scrollTo(Self.liveID, anchor: .bottom)
            } else if let lastID {
                proxy.scrollTo(lastID, anchor: .bottom)
            }
        }
        if animated {
            withAnimation(.easeOut(duration: 0.2), scroll)
        } else {
            scroll()
        }
    }

    private func liveRow(_ live: CaptionVolatile) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if service.showTimestamps {
                Text(CaptionTranscript.timestamp(live.start))
                    .font(.metric(.caption))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textFaint)
                    .frame(minWidth: 44, alignment: .trailing)
            }
            Text(live.text)
                .font(.system(size: rowSize, weight: .medium, design: .rounded))
                .foregroundStyle(service.highContrast ? Color(white: 0.8) : Theme.textDim)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("En cours : \(live.text)")
    }

    private var simulationNote: some View {
        Label("SIMULATION — texte fictif, aucun micro utilisé.", systemImage: "play.rectangle.fill")
            .font(.hud(.footnote, weight: .semibold))
            .foregroundStyle(Theme.amber)
    }

    // MARK: Résumé

    private var summaryTab: some View {
        let summary = service.summary()
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if service.isSimulation { simulationNote }
                statsGrid(summary.stats)
                if service.canSummarize { aiSection }
                if summary.isEmpty {
                    Text(service.transcript.lines.isEmpty
                         ? "Pas encore de texte finalisé à analyser."
                         : "Rien de marquant repéré pour l'instant (questions, actions, dates).")
                        .font(.hud(.subheadline))
                        .foregroundStyle(Theme.textDim)
                }
                if !summary.keywords.isEmpty { keywordsSection(summary.keywords) }
                if !summary.questions.isEmpty {
                    highlightSection(title: "Questions", symbol: "questionmark.bubble", items: summary.questions)
                }
                if !summary.actions.isEmpty {
                    highlightSection(title: "Actions et décisions", symbol: "checklist", items: summary.actions)
                }
                if !summary.timeMentions.isEmpty { timeSection(summary.timeMentions) }
                Text("Analyse locale et déterministe : repérage par mots et tournures, pas une compréhension du sens. Les voix ne sont pas distinguées ; une nouvelle ligne commence après une pause.")
                    .font(.hud(.caption))
                    .foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func sectionTitle(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.rounded(.headline))
            .foregroundStyle(Theme.text)
            .accessibilityAddTraits(.isHeader)
    }

    private func statsGrid(_ stats: CaptionStats) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 10) {
            statTile("Durée", CaptionTranscript.timestamp(stats.span))
            statTile("Mots", "\(stats.wordCount)")
            statTile("Mots / min", stats.wordsPerMinute.map { "\(Int($0.rounded()))" } ?? "—")
            statTile("Répliques", "\(stats.lineCount)")
        }
    }

    private func statTile(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.hud(.caption, weight: .medium))
                .foregroundStyle(Theme.textDim)
            Text(value)
                .font(.metric(.title3, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.text)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.smallRadius, style: .continuous).fill(Theme.fill))
        .accessibilityElement(children: .combine)
    }

    private var aiSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Résumé par l'IA de l'appareil", symbol: "sparkles")
            if service.isSummarizing {
                HStack(spacing: 10) {
                    ProgressView().tint(Theme.cyan)
                    Text("Résumé en cours…")
                        .font(.hud(.subheadline))
                        .foregroundStyle(Theme.textDim)
                }
            } else if let ai = service.aiSummary {
                Text(ai)
                    .font(.system(size: rowSize * 0.9, weight: .regular, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                service.requestAISummary()
            } label: {
                Label(service.aiSummary == nil ? "Résumer" : "Mettre à jour le résumé", systemImage: "sparkles")
            }
            .nexusGlassButton()
            .disabled(service.isSummarizing || service.transcript.lines.isEmpty)
            Text("Traitement sur l'appareil, lancé seulement à votre demande.")
                .font(.hud(.caption))
                .foregroundStyle(Theme.textFaint)
        }
    }

    private func keywordsSection(_ keywords: [CaptionKeyword]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Mots-clés", symbol: "tag")
            CaptionFlowLayout(spacing: 8) {
                ForEach(keywords, id: \.word) { k in
                    Button {
                        query = k.word
                        tab = .transcript
                    } label: {
                        HStack(spacing: 5) {
                            Text(k.word)
                                .font(.hud(.subheadline, weight: .semibold))
                            Text("\(k.count)")
                                .font(.metric(.caption))
                                .foregroundStyle(Theme.textDim)
                        }
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 12)
                        .frame(minHeight: Theme.minTouch)
                        .background(Capsule().fill(Theme.cyan.opacity(0.16)))
                    }
                    .buttonStyle(PressScaleStyle())
                    .accessibilityLabel("\(k.word), \(k.count) fois")
                    .accessibilityHint("Rechercher ce mot dans la transcription")
                }
            }
        }
    }

    private func highlightSection(title: String, symbol: String, items: [CaptionHighlight]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(title, symbol: symbol)
            ForEach(items) { item in
                Button {
                    query = ""
                    followLive = false
                    scrollTarget = item.lineID
                    tab = .transcript
                } label: {
                    CaptionHighlightRow(item: item, fontSize: rowSize * 0.9)
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityHint("Afficher ce passage dans la transcription")
            }
        }
    }

    private func timeSection(_ mentions: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Dates et heures citées", symbol: "calendar")
            CaptionFlowLayout(spacing: 8) {
                ForEach(mentions, id: \.self) { m in
                    Text(m)
                        .font(.hud(.subheadline, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Theme.violet.opacity(0.18)))
                }
            }
        }
    }

    // MARK: Commandes du bas

    private var controlBar: some View {
        HStack(spacing: 10) {
            CaptionsStatusPill(service: service)
            Spacer(minLength: 0)
            if !followLive && tab == .transcript {
                Button {
                    followLive = true
                    scrollTarget = nil
                } label: {
                    Label("Suivre", systemImage: "arrow.down.to.line")
                }
                .nexusGlassButton()
                .accessibilityLabel("Revenir au texte en direct")
            }
            if service.state == .idle {
                Button {
                    service.start()
                } label: {
                    Label("Démarrer", systemImage: "captions.bubble.fill")
                }
                .nexusProminentButton(tint: Theme.cyan)
            } else {
                Button {
                    service.togglePause()
                } label: {
                    Label(pauseTitle, systemImage: pauseSymbol)
                }
                .nexusGlassButton()
                Button {
                    if service.transcript.isEmpty { service.stop() } else { confirmStop = true }
                } label: {
                    Label("Arrêter", systemImage: "stop.fill")
                        .foregroundStyle(Theme.red)
                }
                .nexusGlassButton()
                .accessibilityLabel("Arrêter les sous-titres et effacer le texte")
            }
            Menu {
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Label("Effacer le texte", systemImage: "trash")
                }
                .disabled(service.transcript.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 22, weight: .semibold))
                    .frame(width: Theme.minTouch, height: Theme.minTouch)
            }
            .accessibilityLabel("Plus d'options")
        }
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var pauseTitle: String {
        switch service.state {
        case .failed: return "Réessayer"
        case .paused: return "Reprendre"
        default: return "Pause"
        }
    }

    private var pauseSymbol: String {
        switch service.state {
        case .failed: return "arrow.clockwise"
        case .paused: return "play.fill"
        default: return "pause.fill"
        }
    }
}

// MARK: - Lignes du panneau

struct CaptionHistoryRow: View {
    let line: CaptionLine
    let query: String
    let fontSize: CGFloat
    let showTimestamp: Bool
    let highContrast: Bool
    var isTarget: Bool = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if showTimestamp {
                Text(CaptionTranscript.timestamp(line.start))
                    .font(.metric(.caption))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textFaint)
                    .frame(minWidth: 44, alignment: .trailing)
            }
            Text(highlighted)
                .font(.system(size: fontSize, weight: .medium, design: .rounded))
                .foregroundStyle(highContrast ? Color.white : Theme.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, isTarget ? 6 : 0)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isTarget ? Theme.cyan.opacity(0.14) : Color.clear)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(showTimestamp ? "À \(CaptionTranscript.timestamp(line.start)) : \(line.text)" : line.text)
    }

    /// Occurrences de la recherche surlignées (sans tenir compte des accents ni de la casse).
    private var highlighted: AttributedString {
        var attributed = AttributedString(line.text)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return attributed }
        var searchStart = attributed.startIndex
        while searchStart < attributed.endIndex,
              let range = attributed[searchStart...].range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) {
            attributed[range].backgroundColor = Theme.cyan.opacity(0.4)
            attributed[range].foregroundColor = Color.white
            searchStart = range.upperBound
        }
        return attributed
    }
}

struct CaptionHighlightRow: View {
    let item: CaptionHighlight
    let fontSize: CGFloat

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 6) {
                Text(item.text)
                    .font(.system(size: fontSize, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(kindLabel)
                        .font(.hud(.caption, weight: .semibold))
                        .foregroundStyle(color)
                    Text(CaptionTranscript.timestamp(item.time))
                        .font(.metric(.caption))
                        .foregroundStyle(Theme.textFaint)
                    if let when = item.when {
                        Label(when, systemImage: "calendar")
                            .font(.hud(.caption, weight: .semibold))
                            .foregroundStyle(Theme.violet)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.smallRadius, style: .continuous).fill(Theme.fill))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch item.kind {
        case .question: return "questionmark.circle.fill"
        case .action: return "checkmark.circle"
        case .decision: return "seal.fill"
        }
    }

    private var color: Color {
        switch item.kind {
        case .question: return Theme.cyan
        case .action: return Theme.mint
        case .decision: return Theme.violet
        }
    }

    private var kindLabel: String {
        switch item.kind {
        case .question: return "Question"
        case .action: return "Action"
        case .decision: return "Décision"
        }
    }
}

// MARK: - Disposition en flux (puces)

struct CaptionFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        let width = proposal.width ?? widest
        return CGSize(width: width.isFinite ? width : widest, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Réglages

struct CaptionsSettingsSection: View {
    @ObservedObject var service: CaptionService

    var body: some View {
        Section {
            Picker("Taille du texte", selection: $service.textSize) {
                ForEach(CaptionService.TextSize.allCases) { size in
                    Text(size.label).tag(size)
                }
            }
            Picker("Lignes dans le bandeau", selection: $service.bannerLines) {
                ForEach(1...4, id: \.self) { n in
                    Text("\(n)").tag(n)
                }
            }
            Toggle("Contraste élevé", isOn: $service.highContrast)
            Toggle("Fond opaque du bandeau", isOn: $service.opaqueBackground)
            Toggle("Horodatage dans la transcription", isOn: $service.showTimestamps)
            Picker("Captation", selection: $service.audioProfile) {
                ForEach(CaptionService.AudioProfile.allCases) { profile in
                    Text(profile.label).tag(profile)
                }
            }
            if service.modernEngineSupported {
                Toggle("Moteur iOS 26 (SpeechAnalyzer)", isOn: $service.preferModernEngine)
            }
            LabeledContent("Moteur actif", value: service.engineKind.label)
            // v0.5 voix — correction Whisper (réglages dans « Reconnaissance vocale précise »).
            if service.isRefining {
                LabeledContent("Correction Whisper",
                               value: "active · \(service.refinedCount) corrigée(s), \(service.keptAppleCount) gardée(s)")
            }
            if let input = service.inputName {
                LabeledContent("Entrée audio", value: input)
            }
        } header: {
            Text("Sous-titres en direct")
        } footer: {
            Text("Le micro ne s'ouvre que lorsque vous activez les sous-titres (témoin rouge « Micro · sous-titres »). La reconnaissance se fait sur l'appareil et ne distingue pas les voix. Le texte reste en mémoire : il est effacé à l'arrêt et quand l'app passe en arrière-plan ; seul un partage manuel le fait sortir. Sous iOS 26, le modèle français d'Apple peut être téléchargé une fois par le système.")
        }
    }
}
