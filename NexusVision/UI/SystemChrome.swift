//
//  SystemChrome.swift
//  Nexus Vision v0.5 système
//
//  Chrome « système » de l'appli Vision, remis à plat :
//   • SystemStatusBar : capsule du haut — témoin caméra / mode, heure, micro, pause, IA, chaleur ; toucher la
//     capsule ouvre le centre de contrôle. Les mesures (i/s, latence) ne s'affichent qu'en mode développeur ;
//   • SystemDock : accueil · applis (Vision, Sous-titres, Nexus, Navigateur, Lire, Regard) · applis ouvertes ·
//     arrêt (rouge, toujours là). Les actions de la sélection « bourgeonnent » au-dessus, comme en v0.4 ;
//   • emplacements (`SystemStatusSlot`, `SystemDockSlot`, `SystemConsoleSlot`) utilisés par MainHUDView :
//     ils choisissent l'interface v0.5 ou, en repli (réglage Développeur), TopStatusBar / ControlDock v0.4.
//  Ce qui a quitté le dock reste accessible : pause, photo, caméra avant/arrière, diagnostic, réglages
//  → centre de contrôle (et clavier, voix) ; diagnostic et performance → Développeur.
//

import SwiftUI
import NexusCore

// MARK: - Emplacements utilisés par MainHUDView (ContentView.swift)

/// Capsule du haut : v0.5 (SystemStatusBar) ou v0.4 (TopStatusBar) selon le réglage de repli.
struct SystemStatusSlot: View {
    @EnvironmentObject private var model: AppModel
    var compact: Bool

    var body: some View {
        SystemStatusSlotBody(system: model.system, compact: compact)
    }
}

private struct SystemStatusSlotBody: View {
    @ObservedObject var system: SystemShell
    var compact: Bool

    var body: some View {
        if system.classicInterface {
            TopStatusBar(compact: compact)
        } else {
            SystemStatusBar(system: system, compact: compact)
        }
    }
}

/// Dock : v0.5 (SystemDock) ou v0.4 (ControlDock). Les fermetures sont celles de MainHUDView (repli complet).
struct SystemDockSlot: View {
    @EnvironmentObject private var model: AppModel
    var axis: Axis
    var compact: Bool
    let onDiagnostic: () -> Void
    let onSettings: () -> Void
    let onTeach: () -> Void
    var onReadText: (() -> Void)? = nil

    var body: some View {
        SystemDockSlotBody(system: model.system, axis: axis, compact: compact, onDiagnostic: onDiagnostic,
                           onSettings: onSettings, onTeach: onTeach, onReadText: onReadText)
    }
}

private struct SystemDockSlotBody: View {
    @ObservedObject var system: SystemShell
    var axis: Axis
    var compact: Bool
    let onDiagnostic: () -> Void
    let onSettings: () -> Void
    let onTeach: () -> Void
    var onReadText: (() -> Void)?

    var body: some View {
        if system.classicInterface {
            ControlDock(axis: axis, compact: compact, onDiagnostic: onDiagnostic, onSettings: onSettings,
                        onTeach: onTeach, onReadText: onReadText)
        } else {
            SystemDock(system: system, axis: axis, compact: compact, onTeach: onTeach)
        }
    }
}

/// Console texte de la v0.4 : masquée quand une fenêtre (assistant, navigateur) occupe l'écran — l'assistant
/// la remplace alors (`AssistantPlaceholderView` en attendant le lot 2).
struct SystemConsoleSlot<Content: View>: View {
    @EnvironmentObject private var model: AppModel
    @ViewBuilder var content: () -> Content

    var body: some View {
        SystemConsoleSlotBody(system: model.system, content: content)
    }
}

private struct SystemConsoleSlotBody<Content: View>: View {
    @ObservedObject var system: SystemShell
    let content: () -> Content

    var body: some View {
        if system.classicInterface || system.visibleWindows(maxWindows: 2).isEmpty {
            content()
        }
    }
}

// MARK: - Heure

/// Heure locale (« 14:32 »), mise à jour à la minute.
struct SystemClockText: View {
    var font: Font = .metric(.subheadline, weight: .semibold)
    var color: Color = Theme.text

    var body: some View {
        TimelineView(.everyMinute) { context in
            Text(context.date, format: .dateTime.hour().minute())
                .font(font)
                .monospacedDigit()
                .foregroundStyle(color)
        }
    }
}

// MARK: - Capsule du haut

struct SystemStatusBar: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var system: SystemShell
    var compact: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content(showClock: true, showMetrics: showsMetrics)
            content(showClock: true, showMetrics: false)
            content(showClock: false, showMetrics: false)
        }
    }

    private var showsMetrics: Bool { system.developerMode && model.showDiagnostics }

    private func content(showClock: Bool, showMetrics: Bool) -> some View {
        HStack(spacing: 8) {
            // Le témoin caméra (et la sortie des modes photo / simulation) reste un bouton à part.
            ModeBadge()
            CaptionsMicIndicator(service: model.captions)
            AssistantMicIndicator(assistant: model.voiceAssistant)   // v0.5 intégration — témoin micro de l'assistant (lot 2)
            if !model.analysisEnabled {
                Button {
                    system.run(.toggleAnalysis)
                } label: {
                    Label("En pause", systemImage: "pause.fill")
                        .font(.hud(.caption, weight: .semibold))
                        .foregroundStyle(Theme.amber)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 26)
                        .background(Capsule().fill(Theme.amber.opacity(0.16)))
                        .frame(minHeight: Theme.minTouch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel("Analyse en pause. Toucher pour reprendre.")
            }
            Button {
                system.run(.showControlCenter)
            } label: {
                HStack(spacing: 8) {
                    if showClock {
                        SystemClockText()
                    }
                    ModelStatusDot()
                    if showMetrics {
                        Text(metricsText)
                            .font(.metric(.caption, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle((model.latencyP95 ?? 0) > 150 ? Theme.amber : Theme.textDim)
                    }
                    if model.thermal == .serious || model.thermal == .critical {
                        Image(systemName: "thermometer.high")
                            .font(.hud(.caption, weight: .bold))
                            .foregroundStyle(Theme.thermalColor(model.thermal))
                    }
                    Image(systemName: "chevron.down")
                        .font(.hud(.caption2, weight: .bold))
                        .foregroundStyle(Theme.textFaint)
                }
                .frame(minHeight: Theme.minTouch)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(controlAccessibility)
            .accessibilityHint("Ouvre le centre de contrôle")
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.leading, 12)
        .padding(.trailing, 14)
        .frame(minHeight: Theme.minTouch)
        .nexusGlass(in: Capsule())
    }

    private var metricsText: String {
        "\(format(model.analysisFPS)) i/s · \(format(model.latencyP50)) ms"
    }

    private var controlAccessibility: String {
        var parts = ["Centre de contrôle"]
        if model.thermal == .serious || model.thermal == .critical {
            parts.append("appareil \(Theme.thermalLabel(model.thermal).lowercased())")
        }
        return parts.joined(separator: ", ")
    }

    private func format(_ v: Double?) -> String {
        guard let v, v.isFinite else { return "—" }
        return String(Int(v.rounded()))
    }
}

// MARK: - Dock

struct SystemDock: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var system: SystemShell
    /// `.horizontal` : dock en bas ; `.vertical` : colonne sur le bord (iPhone en paysage).
    var axis: Axis
    /// Petit écran : moins d'applis (Vision et Regard restent sur l'accueil).
    var compact: Bool
    let onTeach: () -> Void

    @Namespace private var glassNamespace

    private var noCamera: Bool { model.isDemo || model.isPhotoMode }

    private var stopLabel: String {
        if model.isDemo { return "Quitter le mode démo" }
        if model.isPhotoMode { return "Quitter le mode photo" }
        return "Arrêter la caméra"
    }

    var body: some View {
        NexusGlassGroup(spacing: 14) {
            if axis == .horizontal {
                VStack(spacing: 10) {
                    if model.hasSelection {
                        HStack(spacing: 8) { selectionActions }
                    }
                    mainDock
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    if model.hasSelection {
                        VStack(spacing: 8) { selectionActions }
                    }
                    mainDock
                }
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.hasSelection)
    }

    // MARK: Dock principal

    private var dockApps: [NexusAppID] {
        var apps: [NexusAppID] = []
        if !compact { apps.append(.vision) }
        apps.append(.captions)
        apps.append(.assistant)
        apps.append(.browser)
        if !model.isDemo { apps.append(.readText) }
        if !compact && !noCamera && GazeService.isSupported { apps.append(.gaze) }
        return apps
    }

    private var mainDock: some View {
        let layout = axis == .horizontal ? AnyLayout(HStackLayout(spacing: 2)) : AnyLayout(VStackLayout(spacing: 2))
        return layout {
            DockButton(systemName: "circle.grid.2x2", label: "Accueil", color: Theme.text) {
                system.run(.showHome)
            }
            .accessibilityHint("Toutes les applis, l'heure et l'état du système")

            dockSeparator

            ForEach(dockApps, id: \.self) { id in
                appButton(id)
            }

            dockSeparator

            DockButton(systemName: "square.stack", label: "Applis ouvertes", color: Theme.text) {
                system.run(.showSwitcher)
            }
            .overlay(alignment: .topTrailing) {
                if openCount > 1 {
                    Text("\(openCount)")
                        .font(.metric(.caption2, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.85))
                        .padding(.horizontal, 5)
                        .frame(minWidth: 17, minHeight: 17)
                        .background(Capsule().fill(Theme.cyan))
                        .offset(x: -4, y: 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityValue("\(openCount) ouvertes")

            DockButton(systemName: "stop.fill", label: stopLabel, color: Theme.red) {
                model.stop()
            }
        }
        .padding(5)
        .nexusGlass(in: Capsule())
        .nexusGlassID("dock", in: glassNamespace)
    }

    private var openCount: Int { system.switcherItems.count }

    private var dockSeparator: some View {
        Group {
            if axis == .horizontal {
                Capsule().fill(Theme.hairline).frame(width: 1, height: 24)
            } else {
                Capsule().fill(Theme.hairline).frame(width: 24, height: 1)
            }
        }
        .padding(axis == .horizontal ? Edge.Set.horizontal : Edge.Set.vertical, 3)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func appButton(_ id: NexusAppID) -> some View {
        let d = NexusAppRegistry.descriptor(id)
        switch id {
        case .captions:
            // Même bouton qu'en v0.4 : marche / arrêt avec confirmation si du texte serait effacé.
            CaptionsDockButton(service: model.captions)
                .overlay(alignment: .bottom) { runningDot(system.isOpen(.captions)) }
        case .vision:
            DockButton(systemName: d.symbol, label: "Vision : revenir à la caméra", color: Theme.text) {
                system.focusVision()
            }
        case .gaze:
            DockButton(systemName: model.gazeActive ? "eye.fill" : "eye",
                       label: model.gazeActive ? "Arrêter le suivi du regard" : "Suivi du regard (expérimental)",
                       color: model.gazeActive ? Theme.violet : Theme.text) {
                system.run(.toggleGaze)
            }
        default:
            let open = system.isOpen(id)
            DockButton(systemName: open ? filledSymbol(d.symbol) : d.symbol,
                       label: open ? "\(d.title), ouverte" : d.title,
                       color: open ? Theme.cyan : Theme.text) {
                if open && system.stack.focused == id {
                    system.focusVision()
                } else {
                    system.run(.openApp(id))
                }
            }
            .overlay(alignment: .bottom) { runningDot(open) }
        }
    }

    private func runningDot(_ on: Bool) -> some View {
        Circle()
            .fill(Theme.cyan)
            .frame(width: 4, height: 4)
            .opacity(on ? 1 : 0)
            .offset(y: -3)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func filledSymbol(_ name: String) -> String {
        switch name {
        case "sparkles", "safari", "text.viewfinder": return name
        default: return name + ".fill"
        }
    }

    // MARK: Actions de la sélection (mêmes appels qu'en v0.4)

    @ViewBuilder
    private var selectionActions: some View {
        if axis == .vertical {
            actionCircle(id: "ask", systemName: "questionmark", label: "Qu'est-ce que c'est ?") {
                model.send("Qu'est-ce que c'est ?")
            }
            actionCircle(id: "use", systemName: "lightbulb", label: "À quoi ça sert ?") {
                model.send("À quoi ça sert ?")
            }
            actionCircle(id: "teach", systemName: "graduationcap", label: "Apprendre cet objet", action: onTeach)
            actionCircle(id: "clear", systemName: "xmark", label: "Effacer la sélection") {
                model.clearSelection()
            }
        } else {
            actionCapsule(id: "ask", title: compact ? "C'est quoi ?" : "Qu'est-ce que c'est ?",
                          systemName: compact ? nil : "questionmark.circle", label: "Qu'est-ce que c'est ?") {
                model.send("Qu'est-ce que c'est ?")
            }
            actionCapsule(id: "use", title: compact ? "Usage" : "À quoi ça sert ?",
                          systemName: compact ? nil : "lightbulb", label: "À quoi ça sert ?") {
                model.send("À quoi ça sert ?")
            }
            actionCapsule(id: "teach", title: "Apprendre", systemName: compact ? nil : "graduationcap",
                          label: "Apprendre cet objet", action: onTeach)
            actionCircle(id: "clear", systemName: "xmark", label: "Effacer la sélection") {
                model.clearSelection()
            }
        }
    }

    private func actionCapsule(id: String, title: String, systemName: String?, label: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemName {
                    Image(systemName: systemName)
                }
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.hud(.subheadline, weight: .semibold))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 14)
            .frame(minHeight: Theme.minTouch)
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle())
        .nexusGlass(in: Capsule(), tint: Theme.cyan.opacity(0.22), interactive: true)
        .nexusGlassID(id, in: glassNamespace)
        .transition(.scale(scale: 0.6).combined(with: .opacity))
        .accessibilityLabel(label)
    }

    private func actionCircle(id: String, systemName: String, label: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.text)
                .frame(width: Theme.minTouch, height: Theme.minTouch)
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle())
        .nexusGlass(in: Circle(), tint: id == "clear" ? nil : Theme.cyan.opacity(0.22), interactive: true)
        .nexusGlassID(id, in: glassNamespace)
        .transition(.scale(scale: 0.6).combined(with: .opacity))
        .accessibilityLabel(label)
    }
}
