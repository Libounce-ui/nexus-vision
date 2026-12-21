//
//  AppSwitcherView.swift
//  Nexus Vision v0.5 système
//
//  Sélecteur d'applis façon iPad : cartes des applis ouvertes (la plus récente à gauche, l'appli d'avant
//  choisie d'office), aperçu VIVANT de chacune (objets vus, dernières paroles, dernière réponse…),
//  toucher pour y revenir, glisser vers le haut ou ✕ pour la fermer. La Vision ne se ferme pas (fond).
//  Les aperçus sont des résumés en direct, pas des captures d'écran : rien n'est photographié.
//

import SwiftUI
import NexusCore

struct AppSwitcherView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var system: SystemShell
    var compact: Bool
    /// iPhone en paysage : cartes plus basses.
    var short: Bool

    private var cardSize: CGSize {
        if short { return CGSize(width: 220, height: 196) }
        if compact { return CGSize(width: 236, height: 300) }
        return CGSize(width: 286, height: 360)
    }

    var body: some View {
        VStack(spacing: short ? 10 : 18) {
            header
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: compact ? 14 : 22) {
                        ForEach(Array(system.switcherItems.enumerated()), id: \.element) { index, id in
                            SwitcherCard(id: id,
                                         size: cardSize,
                                         isFocused: system.focusIndex == index,
                                         onOpen: { open(id) },
                                         onClose: closeAction(for: id))
                                .id(id)
                                .transition(.asymmetric(insertion: .opacity,
                                                        removal: .move(edge: .top).combined(with: .opacity)))
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 14)
                }
                .onChange(of: system.focusIndex) { _, index in
                    let items = system.switcherItems
                    guard items.indices.contains(index) else { return }
                    withAnimation(SystemMotion.quick) { proxy.scrollTo(items[index], anchor: .center) }
                }
            }
            .animation(SystemMotion.window, value: system.switcherItems)
            footer
        }
        .frame(maxHeight: .infinity)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { system.showPanel(nil) }
    }

    private func closeAction(for id: NexusAppID) -> (() -> Void)? {
        guard !NexusAppRegistry.descriptor(id).isPinned else { return nil }
        return { system.run(.closeApp(id)) }
    }

    private func open(_ id: NexusAppID) {
        if id == .vision {
            system.focusVision()
        } else {
            system.run(.openApp(id))
        }
    }

    private var header: some View {
        HStack {
            Text("Applis ouvertes")
                .font(.rounded(.title3, weight: .bold))
                .foregroundStyle(Theme.text)
                .accessibilityAddTraits(.isHeader)
            Text("\(system.switcherItems.count)")
                .font(.metric(.subheadline, weight: .semibold))
                .foregroundStyle(Theme.textDim)
            Spacer()
            Button {
                system.run(.showHome)
            } label: {
                Label("Accueil", systemImage: "circle.grid.2x2")
                    .font(.hud(.subheadline, weight: .semibold))
            }
            .nexusGlassButton()
        }
        .padding(.horizontal, 28)
    }

    private var footer: some View {
        Text("Touchez une carte pour y revenir · glissez-la vers le haut pour la fermer · main ouverte balayée puis poing")
            .font(.hud(.footnote))
            .foregroundStyle(Theme.textDim)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Carte

struct SwitcherCard: View {
    let id: NexusAppID
    let size: CGSize
    let isFocused: Bool
    let onOpen: () -> Void
    let onClose: (() -> Void)?

    @State private var dragY: CGFloat = 0

    private var descriptor: NexusAppDescriptor { NexusAppRegistry.descriptor(id) }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        AppTileIcon(id: id, size: 32)
                        Text(descriptor.title)
                            .font(.rounded(.headline, weight: .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Spacer(minLength: 40)
                    }
                    SwitcherPreview(id: id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(Color.black.opacity(0.28))
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                .padding(14)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            }
            .buttonStyle(PressScaleStyle())

            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.hud(.caption, weight: .bold))
                        .foregroundStyle(Theme.textDim)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Theme.fill))
                        .frame(width: Theme.minTouch, height: Theme.minTouch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .padding(6)
                .accessibilityLabel("Fermer \(descriptor.title)")
            }
        }
        .nexusGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous),
                    tint: isFocused ? Theme.cyan.opacity(0.18) : nil)
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(Theme.cyan.opacity(isFocused ? 0.9 : 0), lineWidth: 2)
        )
        .scaleEffect(isFocused ? 1.0 : 0.96)
        .offset(y: dragY)
        .opacity(1 - Double(min(0.7, max(0, -dragY) / 320)))
        .simultaneousGesture(closeDrag)
        .animation(SystemMotion.quick, value: isFocused)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(descriptor.title)
        .accessibilityAddTraits(isFocused ? .isSelected : [])
        .accessibilityAction(named: "Fermer") { onClose?() }
    }

    /// Glisser vers le haut : fermer (pas pour la Vision). Les balayages horizontaux restent au défilement.
    private var closeDrag: some Gesture {
        DragGesture(minimumDistance: 16)
            .onChanged { value in
                guard onClose != nil, abs(value.translation.height) > abs(value.translation.width) else { return }
                dragY = min(0, value.translation.height)
            }
            .onEnded { value in
                guard let onClose else { return }
                let vertical = abs(value.translation.height) > abs(value.translation.width)
                if vertical && (value.translation.height < -110 || value.predictedEndTranslation.height < -260) {
                    withAnimation(SystemMotion.quick) { dragY = -size.height }
                    onClose()
                } else {
                    withAnimation(SystemMotion.window) { dragY = 0 }
                }
            }
    }
}

// MARK: - Aperçu vivant

struct SwitcherPreview: View {
    @EnvironmentObject private var model: AppModel
    let id: NexusAppID

    var body: some View {
        switch id {
        case .vision: visionPreview
        case .captions: CaptionsPreview(service: model.captions)
        case .assistant: assistantPreview
        case .browser: placeholder("safari", "Navigateur", "Page vierge — le navigateur arrive avec le lot 5.")
        case .gaze: placeholder("eye", "Regard", model.gazeActive ? "Suivi actif. Pincez en regardant pour choisir." : "Arrêté")
        case .readText, .settings, .developer:
            placeholder(NexusAppRegistry.descriptor(id).symbol, NexusAppRegistry.descriptor(id).title, "")
        }
    }

    private var visionPreview: some View {
        let names = model.sceneObjects
            .filter { !$0.isGenericUnknown && $0.isShownInHUD(showAll: model.showAllDetections) }
            .prefix(4)
            .map(\.name)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: model.isDemo ? "play.rectangle.fill" : (model.isPhotoMode ? "photo.fill" : "video.fill"))
                Text(model.isDemo ? "Simulation" : (model.isPhotoMode ? "Photo" : (model.cameraRunning ? "Caméra" : "Caméra coupée")))
            }
            .font(.hud(.caption, weight: .semibold))
            .foregroundStyle(model.isDemo ? Theme.amber : Theme.textDim)
            if let selection = model.selection {
                Label(selection.name, systemImage: "scope")
                    .font(.hud(.subheadline, weight: .semibold))
                    .foregroundStyle(Theme.cyan)
                    .lineLimit(1)
            }
            ForEach(names, id: \.self) { name in
                Text("· \(name)")
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
            }
            if names.isEmpty && model.selection == nil {
                Text("Rien de reconnu pour l'instant")
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.textFaint)
            }
            Spacer(minLength: 0)
            Image(systemName: "viewfinder")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Theme.textFaint)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var assistantPreview: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(model.transcript.suffix(3)) { line in
                Text(line.text)
                    .font(.hud(.footnote, weight: line.role == .user ? .semibold : .regular))
                    .foregroundStyle(line.role == .user ? Theme.cyan : Theme.text)
                    .lineLimit(3)
            }
            Spacer(minLength: 0)
        }
    }

    private func placeholder(_ symbol: String, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Theme.textDim)
            Text(title)
                .font(.hud(.subheadline, weight: .semibold))
                .foregroundStyle(Theme.text)
            if !detail.isEmpty {
                Text(detail)
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}

/// Dernières lignes des sous-titres (observe le service : mise à jour en direct).
private struct CaptionsPreview: View {
    @ObservedObject var service: CaptionService

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: service.isListening ? "mic.fill" : "mic.slash")
                Text(service.isListening ? "Écoute" : "En pause")
            }
            .font(.hud(.caption, weight: .semibold))
            .foregroundStyle(service.isListening ? Theme.red : Theme.textDim)
            ForEach(service.transcript.lines.suffix(3)) { line in
                Text(line.text)
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
            }
            if let live = service.transcript.volatile {
                Text(live.text)
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.textDim)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
    }
}
