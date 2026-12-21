//
//  HUDChrome.swift
//  Nexus Vision v0.3
//
//  « Chrome » minimal posé sur la caméra, en Liquid Glass :
//   • TopStatusBar : capsule du haut — nom, mode (Caméra / Photo / Simulation), état du modèle,
//     pause, i/s et latence (si diagnostics), chauffe si elle devient gênante ;
//   • ControlDock : dock du bas (pause, photo, caméra, diagnostic, réglages, arrêt). Quand un objet
//     est sélectionné, le dock « bourgeonne » : « Qu'est-ce que c'est ? », « À quoi ça sert ? »,
//     « Apprendre », effacer (morphing GlassEffectContainer sous iOS 26) ;
//   • TimerWidget, ToastView, TeachingHUD.
//  v0.4 : dock + sous-titres (micro), « Lire le texte », suivi du regard (iPad / grands écrans) ; témoin
//  « Micro · sous-titres » dans la capsule du haut.
//

import SwiftUI
import NexusCore

// MARK: - Capsule du haut

struct TopStatusBar: View {
    @EnvironmentObject private var model: AppModel
    var compact: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content(showName: true, showMetrics: model.showDiagnostics)
            content(showName: false, showMetrics: model.showDiagnostics)
            content(showName: false, showMetrics: false)
        }
    }

    private func content(showName: Bool, showMetrics: Bool) -> some View {
        HStack(spacing: 10) {
            if showName {
                HStack(spacing: 4) {
                    Text("Nexus")
                        .foregroundStyle(Theme.text)
                    if !compact {
                        Text("Vision")
                            .foregroundStyle(Theme.textDim)
                    }
                }
                .font(.rounded(.subheadline, weight: .bold))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Nexus Vision")
            }
            ModeBadge()
            CaptionsMicIndicator(service: model.captions)
            AssistantMicIndicator(assistant: model.voiceAssistant)   // v0.5 voix — témoin micro de l'assistant
            if !model.analysisEnabled {
                Label("En pause", systemImage: "pause.fill")
                    .font(.hud(.caption, weight: .semibold))
                    .foregroundStyle(Theme.amber)
                    .labelStyle(.titleAndIcon)
                    .accessibilityLabel("Analyse en pause")
            }
            ModelStatusDot()
            if showMetrics {
                Text(metricsText)
                    .font(.metric(.caption, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(latencyWarn ? Theme.amber : Theme.textDim)
                    .accessibilityLabel(metricsAccessibility)
            }
            if model.thermal == .serious || model.thermal == .critical {
                Image(systemName: "thermometer.high")
                    .font(.hud(.caption, weight: .bold))
                    .foregroundStyle(Theme.thermalColor(model.thermal))
                    .accessibilityLabel("Appareil \(Theme.thermalLabel(model.thermal).lowercased())")
            }
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .frame(minHeight: Theme.minTouch)
        .nexusGlass(in: Capsule())
    }

    private var metricsText: String {
        let fps = format(model.analysisFPS)
        let lat = format(model.latencyP50)
        return "\(fps) i/s · \(lat) ms"
    }

    private var metricsAccessibility: String {
        "\(format(model.analysisFPS)) analyses par seconde, latence \(format(model.latencyP50)) millisecondes"
    }

    private var latencyWarn: Bool { (model.latencyP95 ?? 0) > 150 }

    private func format(_ v: Double?) -> String {
        guard let v, v.isFinite else { return "—" }
        return String(Int(v.rounded()))
    }
}

/// Mode de la source d'image. En photo / simulation, toucher le badge quitte le mode.
struct ModeBadge: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.isDemo {
            exitBadge(title: "Simulation", symbol: "play.rectangle.fill", color: Theme.amber,
                      label: "Simulation, aucune caméra. Toucher pour quitter.") {
                model.stopDemo()
            }
        } else if model.isPhotoMode {
            exitBadge(title: "Photo", symbol: "photo.fill", color: Theme.mint,
                      label: "Photo, image fixe. Toucher pour quitter le mode photo.") {
                model.exitPhotoMode()
            }
        } else if model.cameraRunning {
            HStack(spacing: 6) {
                RecordingDot()
                Text("Caméra")
                    .font(.hud(.caption, weight: .semibold))
                    .foregroundStyle(Theme.text)
            }
            .padding(.horizontal, 9)
            .frame(minHeight: 26)
            .background(Capsule().fill(Theme.red.opacity(0.16)))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Caméra active")
        } else {
            Label("Caméra coupée", systemImage: "video.slash")
                .font(.hud(.caption, weight: .semibold))
                .foregroundStyle(Theme.textDim)
        }
    }

    private func exitBadge(title: String, symbol: String, color: Color, label: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                Text(title)
                Image(systemName: "xmark.circle.fill")
                    .opacity(0.75)
            }
            .font(.hud(.caption, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .frame(minHeight: 26)
            .background(Capsule().fill(color.opacity(0.18)))
            .frame(minHeight: Theme.minTouch)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(label)
    }
}

/// Pastille d'état de la reconnaissance (vert : modèles prêts ; ambre : repli ; gris : désactivé).
struct ModelStatusDot: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .shadow(color: color.opacity(0.7), radius: 3)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibility)
    }

    private var color: Color {
        if model.isDemo { return Theme.amber }
        if !model.detectorEnabled { return Theme.textFaint }
        return model.detectorAvailable ? Theme.mint : Theme.amber
    }

    private var accessibility: String {
        if model.isDemo { return "Reconnaissance simulée" }
        if !model.detectorEnabled { return "Détecteur désactivé" }
        let status = model.recognitionStatus.isEmpty ? model.detectorStatus : model.recognitionStatus
        return "Reconnaissance : \(status)"
    }
}

/// Point rouge pulsé du témoin caméra.
struct RecordingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(Theme.red)
            .frame(width: 8, height: 8)
            .shadow(color: Theme.red.opacity(0.8), radius: dim ? 1 : 4)
            .opacity(dim ? 0.5 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                    dim = true
                }
            }
    }
}

// MARK: - Dock

struct ControlDock: View {
    @EnvironmentObject private var model: AppModel
    /// `.horizontal` : dock en bas ; `.vertical` : colonne sur le bord (iPhone en paysage).
    var axis: Axis
    /// Petit écran : moins de boutons, libellés courts.
    var compact: Bool
    let onDiagnostic: () -> Void
    let onSettings: () -> Void
    let onTeach: () -> Void
    /// v0.4 — ouvre la feuille « Lire le texte » (toute l'image) ; nil = pas de bouton.
    var onReadText: (() -> Void)? = nil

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

    private var mainDock: some View {
        let layout = axis == .horizontal ? AnyLayout(HStackLayout(spacing: 2)) : AnyLayout(VStackLayout(spacing: 2))
        return layout {
            DockButton(systemName: model.analysisEnabled ? "pause.fill" : "play.fill",
                       label: model.analysisEnabled ? "Mettre l'analyse en pause" : "Reprendre l'analyse",
                       color: model.analysisEnabled ? Theme.text : Theme.amber) {
                model.toggleAnalysis()
            }
            PhotoPickerButton {
                DockIcon(systemName: "photo.on.rectangle.angled", color: Theme.text)
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel("Analyser une photo")
            .accessibilityHint("Choisissez une image : elle est analysée sur l'appareil, la caméra est arrêtée")
            // v0.4 — sous-titres en direct (micro, sur l'appareil).
            CaptionsDockButton(service: model.captions)
            if !noCamera {
                DockButton(systemName: "arrow.triangle.2.circlepath.camera",
                           label: model.cameraPosition == .back ? "Passer à la caméra avant" : "Passer à la caméra arrière",
                           color: model.gazeActive ? Theme.textFaint : Theme.text) {
                    model.switchCamera()
                }
            }
            // v0.4 — suivi du regard (expérimental). Petit écran : seulement dans les réglages (place du dock).
            if !noCamera && !compact && GazeService.isSupported {
                DockButton(systemName: model.gazeActive ? "eye.fill" : "eye",
                           label: model.gazeActive ? "Arrêter le suivi du regard" : "Suivi du regard (expérimental)",
                           color: model.gazeActive ? Theme.violet : Theme.text) {
                    model.toggleGazeMode()
                }
            }
            // v0.4 — lire le texte de toute l'image (OCR + questions à l'IA locale). Rien à lire en démo.
            if let onReadText, !model.isDemo {
                DockButton(systemName: "text.viewfinder",
                           label: "Lire le texte de l'image",
                           color: Theme.text,
                           action: onReadText)
            }
            // v0.5 navigateur : fenêtres web flottantes (iPad ; sur iPhone : Réglages › Navigateur ou ⌘B).
            if !compact {
                BrowserDockButton(controller: model.browser)
            }
            if !compact {
                DockButton(systemName: model.isSavingDiagnostic ? "hourglass" : "doc.text.magnifyingglass",
                           label: "Capture diagnostic : enregistrer l'image et l'analyse",
                           color: Theme.text,
                           action: onDiagnostic)
                    .disabled(model.isSavingDiagnostic)
            }
            DockButton(systemName: "gearshape.fill", label: "Réglages", color: Theme.text, action: onSettings)
            DockButton(systemName: "stop.fill", label: stopLabel, color: Theme.red) {
                model.stop()
            }
        }
        .padding(5)
        .nexusGlass(in: Capsule())
        .nexusGlassID("dock", in: glassNamespace)
    }

    // MARK: Actions de la sélection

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

/// Icône d'un bouton du dock (44 pt).
struct DockIcon: View {
    let systemName: String
    var color: Color = Theme.text

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 46, height: 46)
            .contentShape(Circle())
    }
}

/// Bouton sans verre propre, posé dans la capsule du dock.
struct DockButton: View {
    let systemName: String
    let label: String
    var color: Color = Theme.text
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            DockIcon(systemName: systemName, color: color)
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(label)
    }
}

// MARK: - Minuteur

struct TimerWidget: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.timerFinished {
            finishedView
        } else if let remaining = model.timerRemaining {
            runningView(remaining: remaining)
        }
    }

    private func runningView(remaining: Double) -> some View {
        let duration = max(model.timerDuration ?? remaining, 0.001)
        let progress = min(max(remaining / duration, 0), 1)
        return HStack(spacing: 10) {
            ZStack {
                Circle()
                    .stroke(Theme.fill, lineWidth: 3.5)
                Circle()
                    .trim(from: 0, to: CGFloat(progress))
                    .stroke(Theme.cyan, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.25), value: progress)
                Image(systemName: "timer")
                    .font(.hud(.caption, weight: .semibold))
                    .foregroundStyle(Theme.cyan)
            }
            .frame(width: 28, height: 28)

            Text(TimerEngine.format(remaining))
                .font(.metric(.headline, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.text)

            Button {
                model.cancelTimerFromWidget()
            } label: {
                Image(systemName: "xmark")
                    .font(.hud(.caption, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: Theme.minTouch, height: Theme.minTouch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel("Annuler le minuteur")
        }
        .padding(.leading, 10)
        .nexusGlass(in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Minuteur : \(TimerEngine.spokenDuration(remaining)) restantes")
        .transition(.opacity.combined(with: .scale(scale: 0.92)))
    }

    private var finishedView: some View {
        Button {
            model.dismissTimerFinished()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "bell.fill")
                    .symbolEffect(.pulse)
                Text("Minuteur terminé")
                    .font(.hud(.subheadline, weight: .semibold))
                Image(systemName: "xmark")
                    .font(.hud(.caption, weight: .bold))
                    .opacity(0.7)
            }
            .foregroundStyle(Theme.amber)
            .padding(.horizontal, 16)
            .frame(minHeight: Theme.minTouch)
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle())
        .nexusGlass(in: Capsule(), tint: Theme.amber.opacity(0.25), interactive: true)
        .accessibilityLabel("Minuteur terminé. Toucher pour masquer.")
        .transition(.opacity.combined(with: .scale(scale: 0.92)))
    }
}

// MARK: - Message court

struct ToastView: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(Theme.cyan)
            Text(text)
                .foregroundStyle(Theme.text)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .font(.hud(.subheadline, weight: .semibold))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .nexusGlass(in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Apprentissage en cours

/// Bandeau flottant pendant l'apprentissage : la caméra reste visible pour tourner l'objet.
struct TeachingHUD: View {
    let state: TeachingState
    let onCancel: () -> Void

    var body: some View {
        let progress = min(max(state.progress, 0), 1)
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .stroke(Theme.fill, lineWidth: 5)
                Circle()
                    .trim(from: 0, to: CGFloat(progress))
                    .stroke(AngularGradient(gradient: Theme.selectionGradient, center: .center),
                            style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.25), value: progress)
                Text("\(Int((progress * 100).rounded()))")
                    .font(.metric(.caption, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.text)
            }
            .frame(width: 46, height: 46)

            VStack(alignment: .leading, spacing: 2) {
                Text("Apprentissage · \(state.name)")
                    .font(.hud(.subheadline, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Text(state.message)
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.textDim)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 320, alignment: .leading)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.hud(.footnote, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: Theme.minTouch, height: Theme.minTouch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel("Annuler l'apprentissage")
        }
        .padding(.leading, 12)
        .padding(.vertical, 8)
        .padding(.trailing, 4)
        .nexusGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous), tint: Theme.violet.opacity(0.18))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Apprentissage de \(state.name), \(Int((progress * 100).rounded())) pour cent. \(state.message)")
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}
