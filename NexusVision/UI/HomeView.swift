//
//  HomeView.swift
//  Nexus Vision v0.5 système
//
//  Accueil du système, posé sur la caméra (qui continue d'être analysée) : grande heure et date, état
//  du système (caméra, IA locale, micro, batterie, chaleur), cartes des applis
//  (ouvertes signalées par un point), aide aux gestes / à la voix / au clavier.
//  Éléments partagés avec le sélecteur et le centre de contrôle : AppTileIcon, SystemAppStatus,
//  SystemPanelBackdrop, SystemStatusPills.
//

import SwiftUI
import UIKit
import NexusCore

// MARK: - Couleurs des applis

enum SystemPalette {
    static func tint(for id: NexusAppID) -> Color {
        switch id {
        case .vision: return Theme.cyan
        case .captions: return Theme.mint
        case .assistant: return Theme.violet
        case .browser: return Color(hexRGB: 0x7FB2FF)
        case .readText: return Theme.amber
        case .gaze: return Color(hexRGB: 0xFF8AD8)
        case .settings: return Color(hexRGB: 0xC9CED8)
        case .developer: return Color(hexRGB: 0xFFD27A)
        }
    }
}

/// Icône d'appli : pastille arrondie dégradée, symbole sombre (contraste élevé sur le verre).
struct AppTileIcon: View {
    let id: NexusAppID
    var size: CGFloat = 44

    var body: some View {
        let tint = SystemPalette.tint(for: id)
        RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
            .fill(LinearGradient(colors: [tint, tint.opacity(0.62)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .stroke(Color.white.opacity(0.35), lineWidth: 0.75)
            )
            .overlay(
                Image(systemName: NexusAppRegistry.descriptor(id).symbol)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.78))
            )
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: - État d'une appli (texte court, en direct)

enum SystemAppStatus {
    @MainActor
    static func text(for id: NexusAppID, model: AppModel, system: SystemShell) -> String {
        switch id {
        case .vision:
            if model.phase != .running { return "Caméra coupée" }
            if let s = model.selection { return "Sélection : \(s.name)" }
            let count = model.sceneObjects.filter { !$0.isGenericUnknown && $0.isShownInHUD(showAll: true) }.count
            let source = model.isDemo ? "Simulation · " : (model.isPhotoMode ? "Photo · " : "")
            switch count {
            case 0: return source + "Rien de reconnu pour l'instant"
            case 1: return source + "1 objet reconnu"
            default: return source + "\(count) objets reconnus"
            }
        case .captions:
            if model.captions.isListening { return "Écoute en cours" }
            if model.captions.isPresented { return "En pause" }
            return "Paroles en direct, sur l'appareil"
        case .assistant:
            if let last = model.transcript.last(where: { $0.role == .assistant }) {
                return last.text
            }
            return "Questions, minuteur, aide"
        case .browser:
            return system.isOpen(.browser) ? "Ouvert" : "Internet en fenêtre"
        case .readText:
            if model.isDemo { return "Indisponible en simulation" }
            if model.phase != .running { return "Caméra coupée" }
            return "Texte de toute l'image"
        case .gaze:
            if !GazeService.isSupported { return "Non pris en charge ici" }
            if model.gazeActive { return "Actif" }
            return "Expérimental · iPad Pro"
        case .settings:
            return "Préférences, vie privée"
        case .developer:
            let fps = model.analysisFPS.isFinite ? Int(model.analysisFPS.rounded()) : 0
            return "\(fps) i/s · charge \(Theme.loadLabel(model.perf.level).lowercased())"
        }
    }

    /// L'appli peut s'ouvrir maintenant (sinon carte atténuée, toucher = message d'explication).
    @MainActor
    static func isAvailable(_ id: NexusAppID, model: AppModel) -> Bool {
        switch id {
        case .readText: return !model.isDemo && model.phase == .running
        case .gaze: return GazeService.isSupported && !model.isDemo && !model.isPhotoMode
        default: return true
        }
    }
}

// MARK: - Fond des panneaux

/// Voile sur la caméra : matériau + assombrissement ; toucher le fond ferme le panneau.
struct SystemPanelBackdrop: View {
    var dim: Double = 0.42
    let onTap: () -> Void

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Color.black.opacity(dim)
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .accessibilityElement()
        .accessibilityLabel("Fermer")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onTap() }
    }
}

// MARK: - Pastilles d'état

struct SystemStatusPills: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { pills }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) { cameraPill; AIStatusPill(answers: model.answers) }
                HStack(spacing: 8) { micPill; batteryPill; thermalPill }
            }
        }
    }

    @ViewBuilder
    private var pills: some View {
        cameraPill
        AIStatusPill(answers: model.answers)
        micPill
        batteryPill
        thermalPill
    }

    @ViewBuilder
    private var cameraPill: some View {
        if model.isDemo {
            StatusPill(text: "Simulation", symbol: "play.rectangle.fill", color: Theme.amber)
        } else if model.isPhotoMode {
            StatusPill(text: "Photo", symbol: "photo.fill", color: Theme.mint)
        } else if model.cameraRunning {
            StatusPill(text: model.cameraPosition == .back ? "Caméra active" : "Caméra avant active",
                       symbol: "video.fill", color: Theme.red)
        } else {
            StatusPill(text: "Caméra coupée", symbol: "video.slash", color: Theme.textDim)
        }
    }

    @ViewBuilder
    private var micPill: some View {
        if model.captions.isListening {
            StatusPill(text: "Micro · sous-titres", symbol: "mic.fill", color: Theme.red)
        }
    }

    @ViewBuilder
    private var batteryPill: some View {
        let level = UIDevice.current.batteryLevel
        if level >= 0 {
            let percent = Int((level * 100).rounded())
            let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
            StatusPill(text: "\(percent) %", symbol: charging ? "battery.100.bolt" : batterySymbol(percent),
                       color: percent <= 15 && !charging ? Theme.red : Theme.text,
                       accessibility: "Batterie \(percent) pour cent\(charging ? ", en charge" : "")")
        }
    }

    @ViewBuilder
    private var thermalPill: some View {
        if model.thermal != .nominal {
            StatusPill(text: Theme.thermalLabel(model.thermal), symbol: "thermometer.medium",
                       color: Theme.thermalColor(model.thermal),
                       accessibility: "Appareil \(Theme.thermalLabel(model.thermal).lowercased())")
        }
    }

    private func batterySymbol(_ percent: Int) -> String {
        switch percent {
        case ..<13: return "battery.0"
        case ..<38: return "battery.25"
        case ..<63: return "battery.50"
        case ..<88: return "battery.75"
        default: return "battery.100"
        }
    }
}

/// État de l'IA locale (moteur de réponse ; lot 1 remplace le moteur, l'état reste celui-ci).
struct AIStatusPill: View {
    @ObservedObject var answers: AnswerService

    var body: some View {
        if answers.availability.isAvailable {
            StatusPill(text: "IA locale prête", symbol: "cpu", color: Theme.mint)
        } else if answers.availability == .checking {
            StatusPill(text: "IA locale…", symbol: "cpu", color: Theme.textDim)
        } else {
            StatusPill(text: "IA locale indisponible", symbol: "cpu", color: Theme.amber,
                       accessibility: "IA locale indisponible. \(answers.availability.message ?? "")")
        }
    }
}

struct StatusPill: View {
    let text: String
    let symbol: String
    var color: Color = Theme.text
    var accessibility: String? = nil

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.hud(.caption, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(Capsule().fill(color.opacity(0.14)))
            .overlay(Capsule().stroke(color.opacity(0.22), lineWidth: 0.5))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibility ?? text)
    }
}

// MARK: - Accueil

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var system: SystemShell
    /// iPhone (ou fenêtre étroite) : grille plus serrée.
    var compact: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: compact ? 18 : 24) {
                header
                SystemStatusPills()
                grid
                hints
            }
            .padding(.horizontal, compact ? 18 : 32)
            .padding(.top, compact ? 20 : 36)
            .padding(.bottom, 28)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { system.showPanel(nil) }
    }

    // MARK: En-tête

    private var header: some View {
        HStack(alignment: .top) {
            TimelineView(.everyMinute) { context in
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.date, format: .dateTime.hour().minute())
                        .font(.system(.largeTitle, design: .rounded).weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(Theme.text)
                    Text(context.date, format: .dateTime.weekday(.wide).day().month(.wide))
                        .font(.hud(.subheadline, weight: .medium))
                        .foregroundStyle(Theme.textDim)
                }
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 12)
            NexusWordmark(showVersion: true, style: .headline)
                .padding(.top, 6)
            GlassIconButton(systemName: "xmark", label: "Fermer l'accueil", size: 44) {
                system.showPanel(nil)
            }
            .padding(.leading, 6)
        }
    }

    // MARK: Grille des applis

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: compact ? 148 : 176), spacing: compact ? 12 : 14)]
    }

    private var grid: some View {
        let items = system.homeItems
        return LazyVGrid(columns: columns, alignment: .leading, spacing: compact ? 12 : 14) {
            ForEach(Array(items.enumerated()), id: \.element) { index, id in
                HomeAppCard(id: id,
                            status: SystemAppStatus.text(for: id, model: model, system: system),
                            isOpen: system.isOpen(id) && id != .vision,
                            isAvailable: SystemAppStatus.isAvailable(id, model: model),
                            isFocused: system.showsFocus && system.focusIndex == index,
                            onOpen: {
                                system.setFocus(index)
                                system.run(.openApp(id))
                            },
                            onClose: closeAction(for: id))
            }
        }
    }

    private func closeAction(for id: NexusAppID) -> (() -> Void)? {
        guard system.isOpen(id), !NexusAppRegistry.descriptor(id).isPinned else { return nil }
        return { system.run(.closeApp(id)) }
    }

    // MARK: Aide

    private var hints: some View {
        VStack(alignment: .leading, spacing: 6) {
            hintRow("hand.raised", "Main ouverte immobile 1 s : accueil · 2 s : applis ouvertes · poing : ouvrir")
            hintRow("waveform", "Dites « Nexus, ouvre le navigateur », « Nexus, accueil »…")
            hintRow("keyboard", "Clavier : ⇧⌘H accueil · ⇧⌘A applis ouvertes · ⇧⌘C centre de contrôle · ⎋ retour")
        }
        .padding(.top, 4)
    }

    private func hintRow(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.hud(.footnote))
            .foregroundStyle(Theme.textDim)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Carte d'appli

struct HomeAppCard: View {
    let id: NexusAppID
    let status: String
    let isOpen: Bool
    let isAvailable: Bool
    let isFocused: Bool
    let onOpen: () -> Void
    let onClose: (() -> Void)?

    private var descriptor: NexusAppDescriptor { NexusAppRegistry.descriptor(id) }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    AppTileIcon(id: id, size: 44)
                    Spacer(minLength: 4)
                    if isOpen {
                        Text("Ouverte")
                            .font(.hud(.caption2, weight: .semibold))
                            .foregroundStyle(Theme.cyan)
                            .padding(.horizontal, 7)
                            .frame(minHeight: 20)
                            .background(Capsule().fill(Theme.cyan.opacity(0.16)))
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(descriptor.title)
                        .font(.rounded(.headline, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(status)
                        .font(.hud(.footnote))
                        .foregroundStyle(Theme.textDim)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 124, alignment: .topLeading)
            .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .buttonStyle(PressScaleStyle())
        .nexusGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous),
                    tint: isFocused ? Theme.cyan.opacity(0.22) : nil, interactive: true)
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Theme.cyan, lineWidth: isFocused ? 2 : 0)
        )
        .opacity(isAvailable ? 1 : 0.55)
        .contextMenu {
            if let onClose {
                Button(role: .destructive, action: onClose) {
                    Label("Fermer \(descriptor.title)", systemImage: "xmark")
                }
            }
        }
        .accessibilityLabel("\(descriptor.title). \(status)\(isOpen ? ". Ouverte" : "")")
        .accessibilityHint(isAvailable ? "Ouvre \(descriptor.title)" : "Indisponible pour l'instant")
        .accessibilityAddTraits(isFocused ? .isSelected : [])
    }
}
