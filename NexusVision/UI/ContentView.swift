//
//  ContentView.swift
//  Nexus Vision v0.3
//
//  Racine de l'interface : aiguille entre consentement, refus d'accès, caméra arrêtée et HUD.
//  HUD v0.3 (Liquid Glass) : caméra plein écran → dessin (contours, mains, anneau de pincement)
//  → zone de sélection tactile → étiquettes en verre des objets → chrome minimal :
//  capsule du haut, dock du bas (qui s'enrichit quand un objet est sélectionné), fiche de l'objet,
//  console repliable, panneaux optionnels (performance, minuteur, apprentissage).
//  Mises en page : iPad (régulier), iPhone portrait, iPhone paysage (hauteur compacte).
//  v0.4 : mode Regard (aperçu ARKit, point regardé, calibration, témoin, consentement), sous-titres en direct
//  (bandeau dans les 3 mises en page, et caméra arrêtée), feuille « Lire le texte » (bouton du dock).
//

import SwiftUI
import NexusCore

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.phase {
            case .consent:
                ConsentView()
                    .transition(.opacity)
            case .permissionDenied:
                PermissionDeniedView()
                    .transition(.opacity)
            case .running, .stopped:
                // v0.5 système : la coquille « OS » héberge MainHUDView (la Vision) et ajoute accueil,
                // applis ouvertes, fenêtres, centre de contrôle, suggestions et raccourcis.
                SystemRootView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: model.phase)
        .sheet(item: $model.diagnosticShare) { share in
            ActivityView(items: share.urls)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .persistentSystemOverlays(.hidden)
        .onChange(of: scenePhase) { _, newPhase in
            model.scenePhaseChanged(newPhase)
        }
    }
}

// MARK: - HUD principal

struct MainHUDView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @FocusState private var consoleFocused: Bool
    @State private var showSettings = false
    @State private var showTeach = false
    @State private var confirmDiagnostic = false
    /// v0.4 — feuille « Lire le texte » (toute l'image), ouverte par le dock.
    @State private var showReadText = false
    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?
    /// Choix de l'utilisateur pour la console (nil : dépliée sur iPad, repliée sur iPhone).
    @State private var consoleExpandedChoice: Bool?

    /// Seuil (points) sous lequel un geste est un simple toucher.
    private let tapThreshold: CGFloat = 12

    /// iPhone en paysage : peu de hauteur.
    private var isShort: Bool { verticalSizeClass == .compact }
    /// iPad (ou grande fenêtre) : largeur et hauteur régulières.
    private var isRegular: Bool { horizontalSizeClass == .regular && verticalSizeClass == .regular }
    /// iPhone en portrait.
    private var isPhonePortrait: Bool { !isRegular && !isShort }
    /// Saisie au clavier sur petit écran : on libère la place.
    private var typingCompact: Bool { consoleFocused && !isRegular }

    private var consoleExpanded: Binding<Bool> {
        Binding(get: { consoleExpandedChoice ?? isRegular },
                set: { consoleExpandedChoice = $0 })
    }

    private var hasTimer: Bool { model.timerRemaining != nil || model.timerFinished }

    var body: some View {
        GeometryReader { outer in
            ZStack {
                cameraLayer(safeInsets: outer.safeAreaInsets)

                // v0.5 navigateur : fenêtres web flottantes, au-dessus de l'image et sous le chrome du HUD.
                if model.phase == .running {
                    BrowserLayer(controller: model.browser)
                }

                if model.phase == .running {
                    hud
                        .transition(.opacity)
                    toastLayer
                } else {
                    StoppedView(onSettings: { showSettings = true })
                        .transition(.opacity)
                    // Les sous-titres peuvent tourner caméra coupée : bandeau et témoin restent visibles.
                    CaptionsSlot(service: model.captions)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }

                // v0.5 voix — assistant vocal : orbe (toucher = écoute, maintenir = parler) et bulle compacte,
                // visibles aussi caméra coupée (l'orbe sert de témoin tant que l'écoute est active).
                AssistantOverlay(assistant: model.voiceAssistant,
                                 alignment: isShort ? .top : .trailing,
                                 compact: !isRegular)
                    .padding(.top, isShort ? 4 : 0)

                // v0.4 — calibration du regard : plein écran, au-dessus de tout (seulement pendant la calibration).
                if model.gazeActive {
                    GazeCalibrationView(gaze: model.gaze)
                }
            }
            .frame(width: outer.size.width, height: outer.size.height)
        }
        .animation(.easeInOut(duration: 0.25), value: model.phase)
        .animation(.spring(response: 0.4, dampingFraction: 0.86), value: model.hasSelection)
        .animation(.spring(response: 0.4, dampingFraction: 0.86), value: model.teaching != nil)
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: model.showPerformance)
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: hasTimer)
        .animation(.easeOut(duration: 0.2), value: typingCompact)
        .animation(.easeOut(duration: 0.25), value: model.toastMessage)
        .animation(.easeInOut(duration: 0.25), value: model.gazeActive)
        // v0.5 navigateur : raccourcis du clavier Bluetooth (actions par défaut) et « Lire le texte » au clavier (⇧⌘R).
        .onAppear { KeyboardShortcuts.shared.attach(model: model) }
        .onReceive(KeyboardShortcuts.shared.readTextRequests) { _ in showReadText = true }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environmentObject(model)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showTeach) {
            TeachSheet()
                .environmentObject(model)
        }
        .sheet(isPresented: $showReadText) {
            DetailSheet(answers: model.answers, mode: .readText)
                .environmentObject(model)
        }
        .sheet(isPresented: $model.showGazeConsent) {
            GazeConsentSheet(onAccept: { model.acceptGazeConsent() },
                             onDecline: { model.showGazeConsent = false })
        }
        .alert(DiagnosticTexts.confirmTitle, isPresented: $confirmDiagnostic) {
            Button(DiagnosticTexts.confirmAction) { model.captureDiagnostic() }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text(DiagnosticTexts.confirmMessage)
        }
    }

    // MARK: Calque image

    /// Caméra / photo / démo + dessin + gestes + étiquettes : même cadre plein écran, sans zone sûre
    /// et indifférent au clavier (le repère de AspectFillMapper ne doit pas bouger).
    private func cameraLayer(safeInsets: EdgeInsets) -> some View {
        GeometryReader { geo in
            ZStack {
                backdrop
                if model.phase == .running {
                    OverlayView(model: model)
                    selectionLayer(size: geo.size)
                    ObjectLabelsLayer(model: model,
                                      viewSize: geo.size,
                                      reservedTop: safeInsets.top + (isShort ? 8 : 58),
                                      reservedBottom: safeInsets.bottom + (isShort ? 8 : 70))
                    if model.gazeActive {
                        GazeOverlayView(gaze: model.gaze)
                    }
                }
            }
            .onAppear { model.viewportChanged(geo.size) }
            .onChange(of: geo.size) { _, newSize in
                model.viewportChanged(newSize)
            }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var backdrop: some View {
        if let still = model.stillImage {
            // Mode photo : l'image fixe, même repère aspect-fill que l'aperçu.
            StillImageBackdrop(image: still)
        } else if model.isDemo {
            // Mode démo : aucun aperçu caméra, fond simulé clairement signalé.
            DemoBackdrop()
        } else if model.gazeActive {
            // Mode Regard : l'aperçu vient de la session ARKit (caméra arrière).
            GazePreviewView(session: model.gaze.source.session)
        } else {
            CameraPreviewView(camera: model.camera)
        }
    }

    // MARK: Chrome

    @ViewBuilder
    private var hud: some View {
        if isShort {
            landscapePhoneHUD
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
        } else if isRegular {
            regularHUD
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)
        } else {
            portraitPhoneHUD
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 8)
        }
    }

    /// iPad : capsule en haut, fiche en bas à gauche, console en bas à droite, dock centré.
    private var regularHUD: some View {
        ZStack {
            VStack(spacing: 10) {
                SystemStatusSlot(compact: false)   // v0.5 système (TopStatusBar en interface v0.4)
                floatingStatus
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)

            if model.showPerformance {
                PerformancePanel(width: 290)
                    .padding(.top, 56)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }

            VStack(spacing: 14) {
                Spacer(minLength: 0)
                HStack(alignment: .bottom, spacing: 16) {
                    SelectionCard(compact: false, onTeach: { showTeach = true })
                    Spacer(minLength: 0)
                    console(maxLines: 4, showChips: true)
                        .frame(width: 400)
                }
                CaptionsSlot(service: model.captions, maxWidth: 820)
                dock(axis: .horizontal, compact: false)
            }
        }
    }

    /// iPhone portrait : tout empilé ; la saisie au clavier masque fiche et dock.
    private var portraitPhoneHUD: some View {
        VStack(spacing: 10) {
            SystemStatusSlot(compact: true)   // v0.5 système (TopStatusBar en interface v0.4)
            floatingStatus
            if model.showPerformance && !typingCompact {
                PerformancePanel(width: 300)
            }
            Spacer(minLength: 0)
            if !typingCompact {
                SelectionCard(compact: true, onTeach: { showTeach = true })
            }
            console(maxLines: consoleFocused ? 2 : 3, showChips: !consoleFocused)
            if !typingCompact {
                CaptionsSlot(service: model.captions, compact: true)
                dock(axis: .horizontal, compact: true)
            }
        }
    }

    /// iPhone paysage : colonne de gauche (capsule, panneaux, fiche), console au centre, dock vertical à droite.
    private var landscapePhoneHUD: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                SystemStatusSlot(compact: true)   // v0.5 système (TopStatusBar en interface v0.4)
                floatingStatus
                if model.showPerformance && !consoleFocused {
                    PerformancePanel(width: 270)
                }
                Spacer(minLength: 0)
                if !consoleFocused {
                    SelectionCard(compact: true, onTeach: { showTeach = true })
                }
            }
            .frame(maxWidth: 300, maxHeight: .infinity, alignment: .topLeading)

            Spacer(minLength: 0)

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                CaptionsSlot(service: model.captions, compact: true, maxWidth: 420, bottomPadding: 8)
                console(maxLines: consoleFocused ? 1 : 2, showChips: !consoleFocused)
                    .frame(maxWidth: 330)
            }
            .frame(maxHeight: .infinity)

            if !consoleFocused {
                dock(axis: .vertical, compact: true)
                    .frame(maxHeight: .infinity)
            }
        }
    }

    /// Apprentissage en cours et minuteur, sous la capsule.
    @ViewBuilder
    private var floatingStatus: some View {
        // v0.4 — témoin obligatoire tant que la caméra avant suit le regard.
        if model.gazeActive {
            GazeStatusBadge(gaze: model.gaze,
                            onStop: { model.toggleGazeMode() },
                            onCalibrate: { model.gaze.calibrate() })
        }
        if let teaching = model.teaching {
            TeachingHUD(state: teaching) { model.cancelTeaching() }
        }
        if hasTimer {
            TimerWidget()
        }
    }

    private func console(maxLines: Int, showChips: Bool) -> some View {
        // v0.5 système : la console s'efface quand une fenêtre d'appli (assistant, navigateur) est affichée.
        SystemConsoleSlot {
            ConsoleView(focused: $consoleFocused,
                        expanded: consoleExpanded,
                        maxLines: maxLines,
                        showChips: showChips)
        }
    }

    private func dock(axis: Axis, compact: Bool) -> some View {
        // v0.5 système : dock du système (ControlDock en interface v0.4), mêmes actions.
        SystemDockSlot(axis: axis,
                       compact: compact,
                       onDiagnostic: { confirmDiagnostic = true },
                       onSettings: { showSettings = true },
                       onTeach: { showTeach = true },
                       onReadText: { showReadText = true })
    }

    private var toastLayer: some View {
        Group {
            if let message = model.toastMessage {
                ToastView(text: message)
                    .padding(.horizontal, 24)
                    .padding(.top, isShort ? 56 : (isRegular ? 64 : 58))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    // MARK: Accessibilité

    private var imageAccessibilityLabel: String {
        if model.isPhotoMode { return "Image fixe (mode photo)" }
        if model.isDemo { return "Image simulée (mode démo)" }
        return "Image de la caméra"
    }

    private var imageAccessibilityValue: String {
        var parts: [String] = []
        if let s = model.selection {
            parts.append("Sélection : \(s.name)")
        } else if let title = model.selectionTitle, model.hasSelection {
            parts.append("Sélection : \(title)")
        } else {
            parts.append("Aucune sélection")
        }
        let names = model.sceneObjects
            .filter { !$0.isSelected && $0.isShownInHUD(showAll: model.showAllDetections) && !$0.isGenericUnknown }
            .prefix(6)
            .map(\.name)
        if !names.isEmpty {
            parts.append("Objets reconnus : " + names.joined(separator: ", "))
        }
        return parts.joined(separator: ". ")
    }

    // MARK: Sélection tactile

    /// Toucher = objet sous le doigt ; glisser = rectangle. Seule la zone image libre reçoit ces gestes.
    private func selectionLayer(size: CGSize) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        if dragStart == nil { dragStart = value.startLocation }
                        let distance = hypot(value.translation.width, value.translation.height)
                        dragCurrent = distance >= tapThreshold ? value.location : nil
                    }
                    .onEnded { value in
                        defer {
                            dragStart = nil
                            dragCurrent = nil
                        }
                        // Clavier ouvert : un toucher sur l'image le ferme seulement.
                        if consoleFocused {
                            consoleFocused = false
                            return
                        }
                        let mapper = AspectFillMapper(imageSize: model.mapperImageSize,
                                                      viewSize: NSize(width: Double(size.width), height: Double(size.height)))
                        let distance = hypot(value.translation.width, value.translation.height)
                        if distance < tapThreshold {
                            let p = mapper.normalized(fromViewPoint: NPoint(value.location))
                            model.gaze.noteTouchSelection(imagePoint: p) // v0.5 regard : affinage implicite (sans effet hors mode Regard)
                            model.selectAt(normalized: p)
                        } else {
                            let viewRect = NRect(corner: NPoint(value.startLocation), corner: NPoint(value.location))
                            model.selectRect(normalized: mapper.normalized(fromViewRect: viewRect))
                        }
                    }
            )
            .overlay {
                if let start = dragStart, let current = dragCurrent {
                    DragSelectionRect(start: start, current: current)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(imageAccessibilityLabel)
            .accessibilityValue(imageAccessibilityValue)
            .accessibilityHint("Touchez un objet pour le sélectionner, glissez pour l'encadrer, ou, devant la caméra, pincez-le en maintenant les doigts joints ou pointez-le du doigt.")
            .accessibilityAddTraits(.allowsDirectInteraction)
    }
}

// MARK: - Emplacement des sous-titres

/// Bandeau des sous-titres seulement quand ils sont actifs : aucun espace réservé dans les piles sinon
/// (la mise en page sans sous-titres, mode démo compris, reste celle de la v0.3).
struct CaptionsSlot: View {
    @ObservedObject var service: CaptionService
    var compact: Bool = false
    var maxWidth: CGFloat = 820
    var bottomPadding: CGFloat = 0

    var body: some View {
        if service.isPresented {
            CaptionsOverlay(service: service, compact: compact, maxWidth: maxWidth)
                .padding(.bottom, bottomPadding)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

// MARK: - Rectangle de sélection en cours

struct DragSelectionRect: View {
    let start: CGPoint
    let current: CGPoint

    var body: some View {
        let rect = CGRect(x: min(start.x, current.x), y: min(start.y, current.y),
                          width: abs(current.x - start.x), height: abs(current.y - start.y))
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.cyan.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.white.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [6, 6]))
                )
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
