//
//  BrowserLayer.swift
//  Nexus Vision v0.5 — navigateur
//
//  Vue autonome du navigateur flottant, posée au-dessus de l'image caméra (et sous le chrome du HUD) :
//  fenêtres web en Liquid Glass, curseurs des mains, panneau de personnalisation, bandeau de saisie, messages.
//  Plein écran, zones sûres ignorées : même repère que la vue caméra (AspectFillMapper) et que BrowserHandEngine.
//  Les zones vides laissent passer les touchers vers la sélection d'objets.
//
//  Rendu d'une fenêtre = exactement la projection de NexusCore (BrowserWindowTransform) :
//  `.projectionEffect(tiltHomography)` puis `.scaleEffect(scale)` puis `.position(center)`.
//

import SwiftUI
import WebKit
import QuartzCore
import NexusCore

struct BrowserLayer: View {
    @ObservedObject var controller: BrowserController

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if controller.isVisible {
                    ForEach(controller.windows) { window in
                        BrowserWindowView(window: window, page: window.page, controller: controller)
                    }
                    BrowserCursorOverlay(pointer: controller.pointer, controller: controller)
                        .allowsHitTesting(false)
                }

                overlays(size: geo.size)

                KeyboardShortcutFallbackButtons()
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .onAppear { controller.viewportChanged(geo.size) }
            .onChange(of: geo.size) { _, newSize in
                controller.viewportChanged(newSize)
            }
        }
        .ignoresSafeArea()
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: controller.isVisible)
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: controller.showCustomize)
        .animation(.easeOut(duration: 0.2), value: controller.notice)
    }

    @ViewBuilder
    private func overlays(size: CGSize) -> some View {
        let compact = size.width < 600
        if controller.isVisible, controller.showCustomize, let window = controller.focusedWindow {
            BrowserCustomizePanel(controller: controller, window: window)
                .frame(width: min(340, size.width - 24))
                .frame(maxHeight: max(200, size.height - (compact ? 150 : 170)))
                .padding(.trailing, 12)
                .frame(width: size.width, height: size.height, alignment: compact ? .bottom : .trailing)
                .padding(.bottom, compact ? 24 : 0)
                .transition(.move(edge: .trailing).combined(with: .opacity))
        }
        if let relay = controller.textRelay {
            BrowserTextRelayBar(controller: controller, relay: relay)
                .id(relay.id)
                .frame(maxWidth: min(620, size.width - 24))
                .padding(.top, 70)
                .frame(width: size.width, height: size.height, alignment: .top)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
        if let notice = controller.notice {
            ToastView(text: notice)
                .padding(.top, controller.textRelay == nil ? 110 : 140)
                .frame(width: size.width, height: size.height, alignment: .top)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }
}

// MARK: - Fenêtre

struct BrowserWindowView: View {
    @ObservedObject var window: BrowserWindow
    @ObservedObject var page: BrowserPage
    @ObservedObject var controller: BrowserController

    @FocusState private var addressFocused: Bool
    @State private var addressText = ""
    @State private var dragStart: BrowserWindowTransform?
    @State private var resizeStart: BrowserWindowTransform?
    @State private var magnifyStart: Double?

    private var isFocused: Bool { controller.focusedID == window.id || controller.windows.count == 1 }

    var body: some View {
        let t = window.transform
        let shape = RoundedRectangle(cornerRadius: CGFloat(BrowserChromeLayout.cornerRadius), style: .continuous)
        return VStack(spacing: 0) {
            titleBar(t)
            content(t)
        }
        .frame(width: CGFloat(t.size.width), height: CGFloat(t.size.height))
        .nexusGlass(in: shape, tint: isFocused ? Theme.cyan.opacity(0.10) : nil)
        .clipShape(shape)
        .overlay {
            shape.stroke(isFocused ? Theme.cyan.opacity(0.55) : Color.white.opacity(0.18),
                         lineWidth: isFocused ? 1.5 : 0.75)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomTrailing) { resizeGrip }
        .shadow(color: Color.black.opacity(0.35), radius: 22, y: 10)
        .opacity(t.opacity)
        .projectionEffect(ProjectionTransform(Self.caTransform(t.tiltHomography)))
        .scaleEffect(CGFloat(t.scale))
        .position(x: CGFloat(t.center.x), y: CGFloat(t.center.y))
        .onAppear { addressText = displayAddress }
        .onChange(of: controller.addressFocus) { _, request in
            guard let request, request.windowID == window.id else { return }
            addressText = page.urlString ?? ""
            addressFocused = true
        }
        .onChange(of: addressFocused) { _, focused in
            if focused {
                if addressText == displayAddress { addressText = page.urlString ?? "" }
                controller.editingAddressID = window.id
            } else {
                addressText = displayAddress
                if controller.editingAddressID == window.id { controller.editingAddressID = nil }
            }
        }
        .onChange(of: controller.editingAddressID) { _, id in
            if id != window.id && addressFocused { addressFocused = false }
        }
        .onChange(of: page.urlString) { _, _ in
            if !addressFocused { addressText = displayAddress }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Fenêtre web : \(page.title.isEmpty ? "nouvelle page" : page.title)")
    }

    /// Texte de la barre hors édition : l'hôte de la page (vide sur la page d'accueil).
    private var displayAddress: String {
        BrowserAddress.displayHost(page.urlString)
    }

    // MARK: Barre de titre

    private func titleBar(_ t: BrowserWindowTransform) -> some View {
        let controls = BrowserChromeLayout.controls(width: t.size.width)
        return ZStack(alignment: .topLeading) {
            // Fond « saisissable » : glisser = déplacer, pincer (deux doigts) = distance.
            Color.white.opacity(0.001)
                .contentShape(Rectangle())
                .gesture(moveGesture)
                .simultaneousGesture(magnifyGesture)
                .onTapGesture { controller.focus(window.id) }

            ForEach(controls, id: \.kind) { c in
                control(c)
                    .frame(width: CGFloat(c.rect.width), height: CGFloat(c.rect.height))
                    .offset(x: CGFloat(c.rect.x), y: CGFloat(c.rect.y))
            }

            if page.isLoading {
                ProgressBar(progress: page.progress)
                    .frame(width: CGFloat(t.size.width), height: 2)
                    .offset(y: CGFloat(BrowserChromeLayout.titleBarHeight) - 2)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: CGFloat(t.size.width), height: CGFloat(BrowserChromeLayout.titleBarHeight), alignment: .topLeading)
    }

    @ViewBuilder
    private func control(_ c: BrowserChromeControl) -> some View {
        switch c.kind {
        case .close:
            chromeButton("xmark", label: "Fermer la fenêtre", color: Theme.text) { controller.close(window.id) }
        case .back:
            chromeButton("chevron.backward", label: "Page précédente", color: page.canGoBack ? Theme.text : Theme.textFaint) {
                page.goBack()
            }
        case .forward:
            chromeButton("chevron.forward", label: "Page suivante", color: page.canGoForward ? Theme.text : Theme.textFaint) {
                page.goForward()
            }
        case .reload:
            chromeButton(page.isLoading ? "xmark.circle" : "arrow.clockwise",
                         label: page.isLoading ? "Arrêter le chargement" : "Recharger la page",
                         color: page.hasContent ? Theme.text : Theme.textFaint) {
                if page.isLoading { page.stopLoading() } else { page.reload() }
            }
        case .address:
            addressField
        case .customize:
            chromeButton("slider.horizontal.3", label: "Personnaliser la fenêtre",
                         color: controller.showCustomize && isFocused ? Theme.cyan : Theme.text) {
                controller.focus(window.id)
                controller.showCustomize.toggle()
            }
        }
    }

    private func chromeButton(_ symbol: String, label: String, color: Color, action: @escaping () -> Void) -> some View {
        Button {
            controller.focus(window.id)
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Theme.fill))
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(label)
    }

    private var addressField: some View {
        HStack(spacing: 6) {
            Image(systemName: page.urlString?.hasPrefix("https://") == true ? "lock.fill" : "magnifyingglass")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textDim)
            TextField("Rechercher ou saisir une adresse", text: $addressText)
                .font(.hud(.subheadline, weight: .medium))
                .foregroundStyle(Theme.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.webSearch)
                .submitLabel(.go)
                .focused($addressFocused)
                .onSubmit {
                    controller.submitAddress(addressText, in: window.id)
                    addressFocused = false
                }
            if addressFocused && !addressText.isEmpty {
                Button {
                    addressText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.textFaint)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel("Effacer l'adresse")
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Capsule().fill(addressFocused ? Color.white.opacity(0.16) : Theme.fill))
        .overlay(Capsule().stroke(addressFocused ? Theme.cyan.opacity(0.6) : Color.clear, lineWidth: 1))
        .contentShape(Capsule())
        .onTapGesture {
            controller.focus(window.id)
            addressFocused = true
        }
    }

    // MARK: Contenu

    private func content(_ t: BrowserWindowTransform) -> some View {
        ZStack {
            BrowserWebView(webView: page.webView)
            if !page.hasContent {
                BrowserStartView(engine: controller.preferences.engine,
                                 keepLogins: controller.preferences.keepLogins) {
                    controller.requestAddressFocus(window.id)
                }
            }
        }
        .frame(width: CGFloat(t.contentSize.width), height: CGFloat(t.contentSize.height))
        .background(Color.black.opacity(0.85))
    }

    // MARK: Gestes au toucher

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in
                if dragStart == nil {
                    dragStart = window.transform
                    controller.focus(window.id)
                }
                guard let start = dragStart else { return }
                controller.update(window.id) { t in
                    t.center = NPoint(x: start.center.x + Double(value.translation.width),
                                      y: start.center.y + Double(value.translation.height))
                }
            }
            .onEnded { _ in
                dragStart = nil
                controller.commit(window.id)
            }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if magnifyStart == nil { magnifyStart = window.transform.scale }
                guard let start = magnifyStart else { return }
                controller.update(window.id) { t in t.scale = start * Double(value.magnification) }
            }
            .onEnded { _ in
                magnifyStart = nil
                controller.commit(window.id)
            }
    }

    /// Poignée du coin bas-droit : glisser = redimensionner (coin haut-gauche fixe).
    private var resizeGrip: some View {
        let side = CGFloat(BrowserChromeLayout.handleSize)
        return Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(Theme.text)
            .frame(width: 30, height: 30)
            .background(Circle().fill(Color.black.opacity(0.45)))
            .frame(width: side, height: side)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        if resizeStart == nil {
                            resizeStart = window.transform
                            controller.focus(window.id)
                        }
                        guard let start = resizeStart else { return }
                        let s = max(start.scale, 0.01)
                        let w = min(BrowserWindowTransform.maxWidth,
                                    max(BrowserWindowTransform.minWidth, start.size.width + Double(value.translation.width) / s))
                        let h = min(BrowserWindowTransform.maxHeight,
                                    max(BrowserWindowTransform.minHeight, start.size.height + Double(value.translation.height) / s))
                        controller.update(window.id) { t in
                            t.size = NSize(width: w, height: h)
                            t.center = NPoint(x: start.center.x + (w - start.size.width) * s / 2,
                                              y: start.center.y + (h - start.size.height) * s / 2)
                        }
                    }
                    .onEnded { _ in
                        resizeStart = nil
                        controller.commit(window.id)
                    }
            )
            .accessibilityLabel("Redimensionner la fenêtre")
    }

    // MARK: Projection

    /// Homographie du cœur (vecteur ligne) → CATransform3D équivalent pour `ProjectionTransform`.
    static func caTransform(_ h: BrowserHomography) -> CATransform3D {
        let m = h.transform3DComponents.map { CGFloat($0) }
        return CATransform3D(m11: m[0], m12: m[1], m13: m[2], m14: m[3],
                             m21: m[4], m22: m[5], m23: m[6], m24: m[7],
                             m31: m[8], m32: m[9], m33: m[10], m34: m[11],
                             m41: m[12], m42: m[13], m43: m[14], m44: m[15])
    }
}

/// Barre de progression fine sous la barre de titre.
private struct ProgressBar: View {
    let progress: Double

    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(LinearGradient(colors: [Theme.cyan, Theme.violet], startPoint: .leading, endPoint: .trailing))
                .frame(width: max(8, geo.size.width * CGFloat(min(1, max(0, progress)))))
        }
    }
}

// MARK: - WKWebView

struct BrowserWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Page d'accueil native

struct BrowserStartView: View {
    let engine: BrowserSearchEngine
    let keepLogins: Bool
    let onSearch: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "globe")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(Theme.cyan)
                    .padding(.top, 28)
                Text("Nexus Web")
                    .font(.rounded(.title2, weight: .bold))
                    .foregroundStyle(Theme.text)
                Button(action: onSearch) {
                    Label("Rechercher avec \(engine.label) ou saisir une adresse", systemImage: "magnifyingglass")
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .nexusGlassButton()
                VStack(alignment: .leading, spacing: 10) {
                    hint("hand.pinch", "Pincer brièvement : cliquer")
                    hint("hand.draw", "Pincer et glisser dans la page : défiler")
                    hint("rectangle.and.hand.point.up.left", "Pincer et maintenir la barre du haut : déplacer")
                    hint("arrow.up.left.and.arrow.down.right", "Deux mains : écarter pour rapprocher, monter ou glisser pour incliner")
                    hint("keyboard", "Clavier : ⌘L adresse · ⌘T fenêtre · ⌘W fermer · Échap")
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: Theme.smallRadius, style: .continuous).fill(Theme.fill))
                Text(keepLogins
                     ? "Caméra et micro refusés aux sites · connexions gardées (Réglages)"
                     : "Caméra et micro refusés aux sites · données des sites effacées à la fermeture")
                    .font(.hud(.caption))
                    .foregroundStyle(Theme.textFaint)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .background(Color.black.opacity(0.55))
    }

    private func hint(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .frame(width: 22)
                .foregroundStyle(Theme.cyan)
            Text(text)
                .foregroundStyle(Theme.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.hud(.footnote, weight: .medium))
    }
}

// MARK: - Curseurs des mains

struct BrowserCursorOverlay: View {
    @ObservedObject var pointer: BrowserPointerModel
    let controller: BrowserController

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Contrôle survolé : surligné dans la perspective de la fenêtre.
            ForEach(highlights, id: \.handID) { h in
                Path { path in
                    guard let first = h.quad.first else { return }
                    path.move(to: CGPoint(x: first.x, y: first.y))
                    for p in h.quad.dropFirst() { path.addLine(to: CGPoint(x: p.x, y: p.y)) }
                    path.closeSubpath()
                }
                .fill(Theme.cyan.opacity(h.pressed ? 0.35 : 0.18))
            }
            if let pair = twoHandPair {
                Path { path in
                    path.move(to: CGPoint(x: pair.0.x, y: pair.0.y))
                    path.addLine(to: CGPoint(x: pair.1.x, y: pair.1.y))
                }
                .stroke(Theme.violet.opacity(0.8), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 6]))
            }
            ForEach(pointer.cursors, id: \.handID) { c in
                BrowserCursorView(state: c)
                    .position(x: CGFloat(c.point.x), y: CGFloat(c.point.y))
            }
        }
    }

    private struct Highlight {
        let handID: Int
        let quad: [NPoint]
        let pressed: Bool
    }

    private var highlights: [Highlight] {
        pointer.cursors.compactMap { c -> Highlight? in
            guard case .control(let kind)? = c.region, let wid = c.windowID,
                  let w = controller.windows.first(where: { $0.id == wid }) else { return nil }
            let t = w.transform
            guard let rect = BrowserChromeLayout.controls(width: t.size.width).first(where: { $0.kind == kind })?.rect else {
                return nil
            }
            let quad = t.screenQuad(of: rect)
            guard quad.count == 4 else { return nil }
            return Highlight(handID: c.handID, quad: quad, pressed: c.phase == .pressed)
        }
    }

    private var twoHandPair: (NPoint, NPoint)? {
        let two = pointer.cursors.filter { $0.phase == .twoHands }
        guard two.count == 2 else { return nil }
        return (two[0].point, two[1].point)
    }
}

struct BrowserCursorView: View {
    let state: BrowserCursorState

    var body: some View {
        ZStack {
            Circle()
                .fill(color.opacity(isEngaged ? 0.30 : 0.10))
                .frame(width: size, height: size)
            Circle()
                .trim(from: 0, to: CGFloat(isEngaged ? 1 : min(1, max(0, state.readiness))))
                .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: size, height: size)
            Circle()
                .stroke(Color.white.opacity(0.5), lineWidth: 1)
                .frame(width: size, height: size)
            if isEngaged {
                Circle().fill(color).frame(width: 8, height: 8)
            }
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.text)
                    .padding(5)
                    .background(Circle().fill(Color.black.opacity(0.55)))
                    .offset(x: 20, y: -20)
            }
        }
        .shadow(color: color.opacity(0.6), radius: 4)
        .animation(.easeOut(duration: 0.12), value: state.phase)
    }

    private var isEngaged: Bool { state.phase != .hovering }

    private var size: CGFloat { state.phase == .hovering ? 30 : 24 }

    private var color: Color {
        switch state.phase {
        case .hovering: return Theme.cyan
        case .pressed: return Theme.mint
        case .moving, .resizing, .twoHands: return Theme.violet
        case .scrolling: return Theme.cyan
        case .inert: return Theme.textFaint
        }
    }

    private var symbol: String? {
        switch state.phase {
        case .moving: return "arrow.up.and.down.and.arrow.left.and.right"
        case .scrolling: return "arrow.up.arrow.down"
        case .resizing: return "arrow.up.left.and.arrow.down.right"
        case .twoHands: return "rotate.3d"
        case .hovering, .pressed, .inert: return nil
        }
    }
}

// MARK: - Bandeau de saisie (champ de page touché aux mains)

struct BrowserTextRelayBar: View {
    @ObservedObject var controller: BrowserController
    let relay: BrowserTextRelay

    @FocusState private var focused: Bool
    @State private var text = ""

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "keyboard")
                .foregroundStyle(Theme.cyan)
            field
                .font(.hud(.body, weight: .medium))
                .foregroundStyle(Theme.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.send)
                .focused($focused)
                .onSubmit { controller.submitTextRelay() }
            Button("Valider") { controller.submitTextRelay() }
                .font(.hud(.subheadline, weight: .semibold))
                .buttonStyle(PressScaleStyle())
                .foregroundStyle(Theme.cyan)
                .frame(minHeight: Theme.minTouch)
            GlassIconButton(systemName: "xmark", label: "Fermer la saisie", size: 40) {
                controller.endTextRelay()
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .nexusGlass(in: Capsule())
        .onAppear {
            text = relay.text
            focused = true
        }
        .onChange(of: text) { _, value in
            controller.updateTextRelay(value)
        }
    }

    @ViewBuilder
    private var field: some View {
        let placeholder = relay.label.isEmpty ? "Texte pour la page" : relay.label
        if relay.isSecure {
            SecureField(placeholder, text: $text)
        } else {
            TextField(placeholder, text: $text)
        }
    }
}

// MARK: - Bouton du dock

/// Bouton « Navigateur » du dock (HUDChrome) : ouvre ou masque les fenêtres web.
struct BrowserDockButton: View {
    @ObservedObject var controller: BrowserController

    var body: some View {
        DockButton(systemName: "globe",
                   label: controller.isVisible ? "Masquer le navigateur" : "Ouvrir le navigateur",
                   color: controller.isVisible ? Theme.cyan : Theme.text) {
            controller.toggle()
        }
        .accessibilityHint("Fenêtres web flottantes, pilotées aux mains, au toucher ou au clavier (⌘B).")
    }
}
