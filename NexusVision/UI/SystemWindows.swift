//
//  SystemWindows.swift
//  Nexus Vision v0.5 système
//
//  Fenêtres flottantes au-dessus de la caméra (applis `.window` : assistant, navigateur) et registre des
//  VUES des applis. Disposition : iPad → jusqu'à 2 fenêtres (la plus récente à droite, la précédente à
//  gauche) ; iPhone → 1 fenêtre (en bas en portrait, à droite en paysage). La caméra et ses sous-titres
//  restent visibles autour : « plusieurs applis à la fois ».
//
//  POINTS DE BRANCHEMENT (intégration) — voir docs/v05/systeme.md §6 :
//   • lot 2 (assistant « Nexus ») : remplacer `AssistantPlaceholderView()` dans `SystemAppContent` par la vue
//     du lot (ex. `AssistantView(service: model.assistantService)`) ;
//   • lot 5 (navigateur) : remplacer `BrowserPlaceholderView()` par `BrowserLayer(controller: …)`. Si le
//     navigateur gère lui-même son cadre (taille, perspective réglées à la main), renvoyer `true` pour `.browser`
//     dans `SystemAppContent.providesOwnChrome(_:)` : la vue est alors posée plein écran, sans cadre système.
//

import SwiftUI
import NexusCore

// MARK: - Registre des vues

struct SystemAppContent: View {
    let id: NexusAppID

    /// L'appli dessine elle-même sa fenêtre (cadre, poignées) : pas de cadre système autour.
    static func providesOwnChrome(_ id: NexusAppID) -> Bool {
        switch id {
        // v0.5 intégration : BrowserLayer (lot 5) est posé par MainHUDView avec son propre cadre.
        case .browser, .assistant: return true
        default: return false
        }
    }

    var body: some View {
        switch id {
        case .assistant:
            // BRANCHEMENT lot 2 : AssistantView du lot « voix » à la place du remplaçant.
            // v0.5 intégration : la conversation s'affiche dans AssistantOverlay (lot 2, MainHUDView).
            EmptyView()
        case .browser:
            // v0.5 intégration : les fenêtres web sont dessinées par BrowserLayer dans MainHUDView (une seule instance).
            EmptyView()
        case .vision, .captions, .readText, .gaze, .settings, .developer:
            // Pas des fenêtres : vision = fond, sous-titres = bandeau, regard = mode, autres = feuilles.
            EmptyView()
        }
    }
}

// MARK: - Calque des fenêtres

struct SystemWindowsLayer: View {
    @ObservedObject var system: SystemShell
    /// iPad (largeur et hauteur régulières).
    var isRegular: Bool
    /// iPhone en paysage.
    var isShort: Bool

    private var maxWindows: Int { isRegular ? 2 : 1 }

    var body: some View {
        GeometryReader { geo in
            let windows = system.visibleWindows(maxWindows: maxWindows)
            ZStack {
                ForEach(windows, id: \.self) { id in
                    let slot = system.stack.slot(for: id, maxWindows: maxWindows) ?? .primary
                    if SystemAppContent.providesOwnChrome(id) {
                        SystemAppContent(id: id)
                            .transition(.opacity)
                    } else {
                        SystemWindow(system: system, id: id, isFocused: system.stack.focused == id)
                            .frame(width: windowSize(geo.size).width, height: windowSize(geo.size).height)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment(slot))
                            .padding(insets)
                            .transition(.scale(scale: 0.94, anchor: anchor(slot)).combined(with: .opacity))
                            .zIndex(slot == .primary ? 2 : 1)
                    }
                }
            }
            .animation(SystemMotion.window, value: windows)
        }
    }

    private func windowSize(_ size: CGSize) -> CGSize {
        if isRegular {
            let width = min(470, (size.width - 64) / 2)
            return CGSize(width: max(280, width), height: max(260, size.height - 66 - 118))
        }
        if isShort {
            return CGSize(width: min(430, size.width * 0.46), height: max(200, size.height - 12))
        }
        return CGSize(width: max(260, size.width - 24), height: min(480, max(260, size.height * 0.5)))
    }

    private func alignment(_ slot: WindowSlot) -> Alignment {
        if isRegular { return slot == .primary ? .topTrailing : .topLeading }
        if isShort { return .trailing }
        return .bottom
    }

    private func anchor(_ slot: WindowSlot) -> UnitPoint {
        if isRegular { return slot == .primary ? .topTrailing : .topLeading }
        if isShort { return .trailing }
        return .bottom
    }

    /// Marges : sous la capsule du haut, au-dessus du dock (ou à côté du dock vertical en paysage).
    private var insets: EdgeInsets {
        if isRegular { return EdgeInsets(top: 66, leading: 20, bottom: 118, trailing: 20) }
        if isShort { return EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 72) }
        return EdgeInsets(top: 60, leading: 12, bottom: 80, trailing: 12)
    }
}

// MARK: - Fenêtre

struct SystemWindow: View {
    @ObservedObject var system: SystemShell
    let id: NexusAppID
    let isFocused: Bool

    private var descriptor: NexusAppDescriptor { NexusAppRegistry.descriptor(id) }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Rectangle().fill(Theme.hairline).frame(height: 0.5)
            SystemAppContent(id: id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .nexusGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(Color.white.opacity(isFocused ? 0.32 : 0.12), lineWidth: isFocused ? 1 : 0.75)
        )
        .shadow(color: Color.black.opacity(isFocused ? 0.35 : 0.2), radius: isFocused ? 24 : 12, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Fenêtre \(descriptor.title)")
    }

    private var titleBar: some View {
        HStack(spacing: 10) {
            AppTileIcon(id: id, size: 26)
            Text(descriptor.title)
                .font(.rounded(.subheadline, weight: .semibold))
                .foregroundStyle(isFocused ? Theme.text : Theme.textDim)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            windowButton("arrow.down.right.and.arrow.up.left", label: "Ranger \(descriptor.title) (reste ouverte)") {
                system.focusVision()
            }
            windowButton("xmark", label: "Fermer \(descriptor.title)") {
                system.run(.closeApp(id))
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(minHeight: 48)
    }

    private func windowButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.hud(.caption, weight: .bold))
                .foregroundStyle(Theme.textDim)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Theme.fill))
                .frame(width: Theme.minTouch, height: Theme.minTouch)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(label)
    }
}

// MARK: - Remplaçant : assistant (console texte de la v0.4, sans double verre)

/// Dialogue avec l'Assistant existant (`model.send`, `model.transcript`) en attendant l'assistant vocal du lot 2.
struct AssistantPlaceholderView: View {
    @EnvironmentObject private var model: AppModel
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    private struct Chip: Hashable {
        let title: String
        let command: String
    }

    private static let chips: [Chip] = [
        Chip(title: "Qu'est-ce que c'est ?", command: "Qu'est-ce que c'est ?"),
        Chip(title: "À quoi ça sert ?", command: "À quoi ça sert ?"),
        Chip(title: "Minuteur 5 min", command: "Lance un minuteur de 5 minutes"),
        Chip(title: "Que vois-tu ?", command: "Que vois-tu ?"),
        Chip(title: "Aide", command: "Aide"),
    ]

    var body: some View {
        VStack(spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(model.transcript.suffix(40)) { line in
                            bubble(line)
                                .id(line.id)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                }
                .onAppear { scrollToEnd(proxy) }
                .onChange(of: model.transcript.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.2)) { scrollToEnd(proxy) }
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Self.chips, id: \.self) { chip in
                        Button {
                            model.send(chip.command)
                        } label: {
                            Text(chip.title)
                                .font(.hud(.footnote, weight: .medium))
                                .foregroundStyle(Theme.text)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 32)
                                .background(Capsule().fill(Theme.fill))
                                .frame(minHeight: Theme.minTouch)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressScaleStyle())
                    }
                }
                .padding(.horizontal, 14)
            }

            HStack(spacing: 8) {
                TextField("Demandez à Nexus…", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.hud(.body))
                    .foregroundStyle(Theme.text)
                    .submitLabel(.send)
                    .focused($fieldFocused)
                    .onSubmit(send)
                    .padding(.horizontal, 14)
                    .frame(minHeight: Theme.minTouch)
                    .background(Capsule().fill(Theme.fill))
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(draft.trimmingCharacters(in: .whitespaces).isEmpty ? Theme.textFaint : Theme.cyan)
                        .frame(width: Theme.minTouch, height: Theme.minTouch)
                }
                .buttonStyle(PressScaleStyle())
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Envoyer")
            }
            .padding(.horizontal, 12)

            Label("Assistant vocal « Nexus » : à venir (lot 2). Tout reste sur l'appareil.", systemImage: "waveform")
                .font(.hud(.caption2))
                .foregroundStyle(Theme.textFaint)
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        // Commande système d'abord (« ouvre le navigateur »), sinon l'Assistant.
        if !model.system.handleVoiceCommand(text) {
            model.send(text)
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        if let last = model.transcript.last?.id {
            proxy.scrollTo(last, anchor: .bottom)
        }
    }

    private func bubble(_ line: ChatLine) -> some View {
        let isUser = line.role == .user
        return HStack {
            if isUser { Spacer(minLength: 40) }
            Text(line.text)
                .font(.hud(.subheadline, weight: isUser ? .semibold : .regular))
                .foregroundStyle(line.role == .system ? Theme.textDim : Theme.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(isUser ? Theme.cyan.opacity(0.22) : Theme.fill)
                )
                .fixedSize(horizontal: false, vertical: true)
            if !isUser { Spacer(minLength: 40) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel((isUser ? "Vous : " : "Nexus : ") + line.text)
    }
}

// MARK: - Remplaçant : navigateur

struct BrowserPlaceholderView: View {
    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            Image(systemName: "safari")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Theme.textDim)
            Text("Navigateur")
                .font(.rounded(.title3, weight: .bold))
                .foregroundStyle(Theme.text)
            Text("Fenêtre web flottante, réglable à la main (taille, perspective) et clavier Bluetooth : arrive avec le lot 5.")
                .font(.hud(.subheadline))
                .foregroundStyle(Theme.textDim)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Label("Aucune page chargée, aucune connexion dans cette version.", systemImage: "lock.shield")
                .font(.hud(.footnote))
                .foregroundStyle(Theme.textFaint)
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}
