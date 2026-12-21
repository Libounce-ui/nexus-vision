//
//  SystemShell.swift
//  Nexus Vision v0.5 système
//
//  Coquille « OS » : applis ouvertes (AppStack, NexusCore), panneau système affiché (accueil, sélecteur
//  d'applis, centre de contrôle), feuille modale, suggestions locales (SuggestionEngine) et gestes de
//  navigation (SystemGestureRecognizer). Une seule porte d'entrée pour TOUTES les actions système :
//  `perform(_:)` — appelée par l'interface tactile, le clavier (SystemShortcutLayer, lot 5), la voix
//  (`handleVoiceCommand`, lot 2) et les gestes de la main.
//  Possédée par AppModel (`model.system`), attachée à la fin de `AppModel.init` (`attach(_:arguments:)`).
//  Vie privée : rien d'autre que 4 réglages (booléens) n'est persisté ; l'historique des suggestions vit en RAM
//  et est purgé à l'arrêt de la caméra et en arrière-plan. Voir docs/v05/systeme.md.
//

import SwiftUI
import Combine
import UIKit
import QuartzCore
import NexusCore

/// Panneau système affiché par-dessus les applis.
enum SystemPanel: String, Equatable {
    case home
    case switcher
    case controlCenter
}

/// Feuille modale du système (une à la fois).
enum SystemModal: String, Identifiable, Equatable {
    case settings
    case developer
    case readText
    case analyzeObject
    case teach

    var id: String { rawValue }
}

/// Animations communes de la coquille (sobres, sans rebond marqué).
enum SystemMotion {
    static let panel = Animation.spring(response: 0.42, dampingFraction: 0.9)
    static let window = Animation.spring(response: 0.38, dampingFraction: 0.88)
    static let quick = Animation.easeOut(duration: 0.2)
}

@MainActor
final class SystemShell: ObservableObject {

    // MARK: État publié

    /// Applis ouvertes (la vision toujours en fond).
    @Published private(set) var stack = AppStack()
    /// Panneau système affiché, nil = applis seules.
    @Published private(set) var panel: SystemPanel?
    /// Feuille modale (réglages, développeur, lire le texte, analyse, apprentissage).
    @Published var modal: SystemModal?
    /// Sélecteur de photos système (action « Analyser une photo » au clavier / à la voix).
    @Published var showPhotoPicker = false
    /// Confirmation d'une capture diagnostic demandée au clavier ou à la voix.
    @Published var confirmDiagnostic = false
    /// Confirmation de l'arrêt des sous-titres (le texte sera effacé) depuis le sélecteur.
    @Published var confirmCaptionsStop = false
    /// Suggestion visible (au plus une).
    @Published private(set) var suggestion: Suggestion?
    /// Élément choisi au clavier ou au geste dans l'accueil / le sélecteur.
    @Published private(set) var focusIndex = 0
    /// Focus affiché seulement après une navigation au clavier ou au geste (pas au toucher).
    @Published private(set) var showsFocus = false
    /// Progression 0…1 du maintien « main ouverte » (anneau), 0 sinon.
    @Published private(set) var gestureProgress: Double = 0
    /// Calibration du regard en cours : la coquille s'efface (cibles plein écran).
    @Published private(set) var isCalibratingGaze = false
    /// Lot 2 — activité vocale détectée autour de l'utilisateur (alimente la suggestion « sous-titres »).
    @Published private(set) var speechActivity = false

    // MARK: Réglages (UserDefaults, booléens seulement)

    @Published var suggestionsEnabled: Bool {
        didSet {
            defaults.set(suggestionsEnabled, forKey: Keys.suggestions)
            engine.isEnabled = suggestionsEnabled
            if !suggestionsEnabled { suggestion = nil }
        }
    }
    /// Gestes système de la main (main ouverte, poing, pouce levé).
    @Published var handGesturesEnabled: Bool {
        didSet {
            defaults.set(handGesturesEnabled, forKey: Keys.gestures)
            if !handGesturesEnabled { recognizer.reset(); gestureProgress = 0 }
        }
    }
    /// Mode développeur : appli Développeur sur l'accueil, mesures dans la capsule, raccourci diagnostic.
    @Published var developerMode: Bool {
        didSet { defaults.set(developerMode, forKey: Keys.developer) }
    }
    /// Repli : capsule et dock de la v0.4 (ControlDock, TopStatusBar) au lieu de ceux du système.
    @Published var classicInterface: Bool {
        didSet { defaults.set(classicInterface, forKey: Keys.classic) }
    }

    // MARK: Arguments de lancement (CI, captures)

    /// Accueil affiché au lancement.
    static let homeLaunchArgument = "-NexusHome"
    /// Assistant + navigateur ouverts, puis sélecteur d'applis affiché.
    static let switcherLaunchArgument = "-NexusSwitcher"
    /// Assistant + navigateur ouverts (plusieurs applis visibles), sans panneau.
    static let windowsLaunchArgument = "-NexusWindows"
    /// Centre de contrôle affiché au lancement.
    static let controlCenterLaunchArgument = "-NexusControlCenter"
    /// Parole SIMULÉE autour de l'utilisateur après 2 s (fait apparaître la suggestion « sous-titres »).
    static let speechDemoArgument = "-NexusSpeechDemo"

    // MARK: Interne

    private weak var model: AppModel?
    private var engine: SuggestionEngine
    private var recognizer = SystemGestureRecognizer()
    private let parser = SystemCommandParser()
    private var timer: Timer?
    private var cancellables: Set<AnyCancellable> = []
    private let defaults = UserDefaults.standard

    private enum Keys {
        static let suggestions = "nexus.system.suggestions"
        static let gestures = "nexus.system.handGestures"
        static let developer = "nexus.system.developerMode"
        static let classic = "nexus.system.classicInterface"
    }

    init() {
        let d = UserDefaults.standard
        let enabled = (d.object(forKey: Keys.suggestions) as? Bool) ?? true
        suggestionsEnabled = enabled
        handGesturesEnabled = (d.object(forKey: Keys.gestures) as? Bool) ?? true
        developerMode = (d.object(forKey: Keys.developer) as? Bool) ?? false
        classicInterface = (d.object(forKey: Keys.classic) as? Bool) ?? false
        engine = SuggestionEngine(isEnabled: enabled)
        // Niveau de batterie pour l'accueil et le centre de contrôle (lecture seule, rien n'est gardé).
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    /// Branche la coquille sur le modèle (appelé une fois, à la fin de `AppModel.init`).
    func attach(_ model: AppModel, arguments: [String]) {
        guard self.model == nil else { return }
        self.model = model

        // v0.5 intégration : le navigateur (lot 5) dessine ses fenêtres dans MainHUDView ; la pile suit sa visibilité.
        model.browser.$isVisible
            .removeDuplicates()
            .sink { [weak self] visible in
                MainActor.assumeIsolated {
                    guard let self, self.stack.isOpen(.browser) != visible else { return }
                    withAnimation(SystemMotion.window) { self.stack.setRunning(.browser, visible) }
                }
            }
            .store(in: &cancellables)

        // Mains → gestes système (publié sur le main thread par AppModel ; valeur NOUVELLE passée par @Published).
        model.$hands
            .sink { [weak self] hands in
                MainActor.assumeIsolated { _ = self?.handsChanged(hands) }
            }
            .store(in: &cancellables)
        // Arrêt de la caméra : purge de l'historique des suggestions et des gestes.
        model.$phase
            .removeDuplicates()
            .sink { [weak self] phase in
                MainActor.assumeIsolated { _ = self?.phaseChanged(phase) }
            }
            .store(in: &cancellables)
        // Calibration du regard : la coquille s'efface.
        model.gaze.$calibrationUI // v0.5 intégration : GazeService v0.5 (lot 3) publie calibrationUI
            .map { $0 != nil }
            .removeDuplicates()
            .sink { [weak self] calibrating in
                MainActor.assumeIsolated { _ = self?.setCalibrating(calibrating) }
            }
            .store(in: &cancellables)

        // Suggestions et synchronisation des applis à état propre (sous-titres, regard) : 2 fois par seconde.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        if arguments.contains(Self.switcherLaunchArgument) || arguments.contains(Self.windowsLaunchArgument) {
            stack.open(.assistant)
            stack.open(.browser)
        }
        if arguments.contains(Self.homeLaunchArgument) {
            panel = .home
        } else if arguments.contains(Self.switcherLaunchArgument) {
            syncServiceApps()
            panel = .switcher
            focusIndex = min(1, switcherItems.count - 1)
        } else if arguments.contains(Self.controlCenterLaunchArgument) {
            panel = .controlCenter
        }
        if arguments.contains(Self.speechDemoArgument) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                MainActor.assumeIsolated { _ = self?.reportSpeechActivity(true) }
            }
        }
    }

    // MARK: - Points de branchement (lots 2 et 5)

    /// Lot 2 — phrase transcrite (« Nexus, ouvre le navigateur ») : commande système exécutée, vrai si prise.
    /// À appeler AVANT `CommandParser` / `AppModel.send` ; faux = laisser la phrase à l'Assistant.
    @discardableResult
    func handleVoiceCommand(_ text: String) -> Bool {
        guard let action = parser.parse(text) else { return false }
        return perform(action)
    }

    /// Lot 2 — activité vocale (quelqu'un parle). Jamais de contenu : un booléen.
    func reportSpeechActivity(_ active: Bool) {
        if speechActivity != active { speechActivity = active }
    }

    /// Lot 5 — raccourci clavier reçu par un autre canal (UIKeyCommand, clavier Bluetooth) : vrai si pris.
    @discardableResult
    func handleKeyChord(_ chord: KeyChord) -> Bool {
        guard let action = SystemActionCatalog.action(for: chord), isAvailable(action) else { return false }
        return perform(action)
    }

    // MARK: - Lecture

    func isOpen(_ id: NexusAppID) -> Bool {
        switch id {
        case .captions: return model?.captions.isPresented ?? stack.isOpen(.captions)
        case .gaze: return model?.gazeActive ?? stack.isOpen(.gaze)
        case .readText: return modal == .readText
        case .settings: return modal == .settings
        case .developer: return modal == .developer
        case .vision, .assistant, .browser: return stack.isOpen(id)
        }
    }

    /// Fenêtres dessinées (2 côte à côte sur iPad, 1 sur iPhone).
    func visibleWindows(maxWindows: Int) -> [NexusAppID] {
        stack.visibleWindows(maxWindows: maxWindows)
    }

    /// Applis de l'accueil, dans l'ordre.
    var homeItems: [NexusAppID] {
        NexusAppRegistry.homeApps(developerMode: developerMode).map(\.id)
    }

    /// Applis du sélecteur, de la plus récente à la moins récente.
    var switcherItems: [NexusAppID] { stack.switcherApps }

    /// L'action a un sens maintenant (raccourcis : flèches et Entrée seulement dans un panneau…).
    func isAvailable(_ action: SystemAction) -> Bool {
        switch action {
        case .moveFocus, .activateFocused:
            return panel == .home || panel == .switcher
        case .dismiss:
            return panel != nil || suggestion != nil
        case .acceptSuggestion, .dismissSuggestion:
            return suggestion != nil
        case .captureDiagnostic, .togglePerformancePanel:
            return developerMode
        case .openApp(.developer):
            return developerMode
        default:
            return true
        }
    }

    // MARK: - Actions

    /// Même chose que `perform`, sans résultat : pratique dans les fermetures `() -> Void` de l'interface.
    func run(_ action: SystemAction) {
        perform(action)
    }

    /// Exécute une action système. Vrai si elle a été prise en compte.
    @discardableResult
    func perform(_ action: SystemAction) -> Bool {
        guard let model else { return false }
        switch action {
        case .showHome:
            showPanel(.home)
        case .showSwitcher:
            showPanel(.switcher)
        case .showControlCenter:
            showPanel(panel == .controlCenter ? nil : .controlCenter)
        case .dismiss:
            if panel != nil {
                showPanel(nil)
            } else if suggestion != nil {
                dismissSuggestion()
            } else {
                return false
            }
        case .openApp(let id):
            open(id)
        case .closeApp(let id):
            close(id)
        case .closeFocusedApp:
            let id = stack.focused
            guard id != .vision else {
                model.showToast("Aucune fenêtre à fermer")
                return false
            }
            close(id)
        case .nextApp:
            open(stack.neighbor(1))
        case .previousApp:
            open(stack.neighbor(-1))
        case .moveFocus(let step):
            moveFocus(step)
        case .activateFocused:
            activateFocused()
        case .toggleAnalysis:
            model.toggleAnalysis()
            model.showToast(model.analysisEnabled ? "Analyse reprise" : "Analyse en pause")
        case .switchCamera:
            model.switchCamera()
        case .startCamera:
            if model.phase == .running && !model.isDemo && !model.isPhotoMode {
                open(.vision)
            } else {
                model.start()
            }
        case .stopCamera:
            showPanel(nil)
            model.stop()
        case .analyzePhoto:
            showPanel(nil)
            showPhotoPicker = true
        case .toggleDemo:
            showPanel(nil)
            if model.isDemo { model.stopDemo() } else { model.startDemo() }
        case .clearSelection:
            model.clearSelection()
        case .askWhatIsIt:
            model.send("Qu'est-ce que c'est ?")
        case .askWhatFor:
            model.send("À quoi ça sert ?")
        case .analyzeSelection:
            guard model.hasSelection else {
                model.showToast("Sélectionnez d'abord un objet")
                return false
            }
            present(.analyzeObject)
        case .analyzeObject(let id):
            return analyzeObject(id, model: model)
        case .teachSelection:
            guard model.hasSelection else {
                model.showToast("Sélectionnez d'abord un objet")
                return false
            }
            present(.teach)
        case .toggleCaptions:
            if isOpen(.captions) { close(.captions) } else { open(.captions) }
        case .toggleGaze:
            if isOpen(.gaze) { close(.gaze) } else { open(.gaze) }
        case .calibrateGaze:
            guard model.gazeActive else {
                model.showToast("Activez d'abord le suivi du regard")
                return false
            }
            showPanel(nil)
            model.gaze.calibrate()
        case .acceptSuggestion:
            acceptSuggestion()
        case .dismissSuggestion:
            dismissSuggestion()
        case .setSuggestions(let on):
            suggestionsEnabled = on
            model.showToast(on ? "Suggestions activées" : "Suggestions désactivées")
        case .captureDiagnostic:
            guard developerMode else { return false }
            showPanel(nil)
            confirmDiagnostic = true
        case .togglePerformancePanel:
            guard developerMode else { return false }
            model.showPerformance.toggle()
        }
        return true
    }

    /// Affiche (ou masque, nil) un panneau système.
    func showPanel(_ newPanel: SystemPanel?) {
        if newPanel == .switcher { syncServiceApps() }
        let start: Int
        switch newPanel {
        case .switcher: start = min(1, max(0, switcherItems.count - 1))   // comme sur iPad : l'appli d'avant
        default: start = 0
        }
        withAnimation(SystemMotion.panel) {
            panel = newPanel
            focusIndex = start
            showsFocus = false
        }
        recognizer.reset()
        gestureProgress = 0
    }

    /// Ouvre une appli (ou la ramène au premier plan).
    func open(_ id: NexusAppID) {
        guard let model else { return }
        let d = NexusAppRegistry.descriptor(id)
        if d.needsImage && (model.isDemo || model.phase != .running) {
            model.showToast("\(d.title) : il faut une image réelle (caméra ou photo)")
            return
        }
        withAnimation(SystemMotion.panel) { panel = nil }
        switch id {
        case .vision:
            if model.phase != .running { model.start() }
            withAnimation(SystemMotion.window) { _ = stack.open(.vision) }
        case .captions:
            if !model.captions.isPresented { model.captions.start() }
            stack.setRunning(.captions, true)
        case .assistant:
            // v0.5 intégration : l'assistant (lot 2) est un service d'écoute avec sa bulle (AssistantOverlay) ;
            // il n'ouvre pas de fenêtre (sinon la console serait masquée tant qu'il écoute).
            if !model.voiceAssistant.isOn { model.voiceAssistant.toggleListening() }
        case .browser:
            withAnimation(SystemMotion.window) { _ = stack.open(id) }
            model.browser.show() // v0.5 intégration
        case .readText:
            present(.readText)
        case .gaze:
            // Consentement, compatibilité et témoin : gérés par AppModel (feuille de consentement au premier usage).
            if !model.gazeActive { model.toggleGazeMode() }
        case .settings:
            present(.settings)
        case .developer:
            present(.developer)
        }
    }

    /// Ferme une appli. La vision ne se ferme pas (c'est le fond du système : on arrête la caméra à la place).
    func close(_ id: NexusAppID) {
        guard let model else { return }
        switch id {
        case .vision:
            model.showToast("La vision reste en fond — bouton rouge pour couper la caméra")
        case .captions:
            if model.captions.transcript.isEmpty {
                model.captions.stop()
                stack.setRunning(.captions, false)
            } else {
                // Le texte serait effacé : confirmation (même feuille que le bouton du dock).
                confirmCaptionsStop = true
            }
        case .gaze:
            if model.gazeActive { model.toggleGazeMode() }
            stack.setRunning(.gaze, false)
        case .assistant:
            model.voiceAssistant.stop() // v0.5 intégration
            withAnimation(SystemMotion.window) { _ = stack.close(id) }
        case .browser:
            withAnimation(SystemMotion.window) { _ = stack.close(id) }
            model.browser.hide() // v0.5 intégration
        case .readText, .settings, .developer:
            if modal != nil { modal = nil }
        }
    }

    /// Vision au premier plan : fenêtres rangées (toujours ouvertes), panneaux fermés.
    func focusVision() {
        withAnimation(SystemMotion.window) {
            panel = nil
            stack.open(.vision)
        }
    }

    func present(_ newModal: SystemModal) {
        withAnimation(SystemMotion.panel) { panel = nil }
        modal = newModal
    }

    func acceptSuggestion() {
        let action = engine.accept(at: CACurrentMediaTime())
        withAnimation(SystemMotion.quick) { suggestion = nil }
        if let action { perform(action) }
    }

    func dismissSuggestion() {
        engine.dismiss(at: CACurrentMediaTime())
        withAnimation(SystemMotion.quick) { suggestion = nil }
    }

    /// Élément touché dans l'accueil ou le sélecteur (le focus suit, sans anneau).
    func setFocus(_ index: Int) {
        focusIndex = index
    }

    /// Arrière-plan : purge des données éphémères (historique des suggestions, gestes, activité vocale).
    func purgeEphemeral() {
        engine.reset()
        recognizer.reset()
        suggestion = nil
        gestureProgress = 0
        speechActivity = false
    }

    // MARK: - Navigation au clavier / au geste

    private var focusItems: [NexusAppID] {
        switch panel {
        case .home: return homeItems
        case .switcher: return switcherItems
        default: return []
        }
    }

    private func moveFocus(_ step: Int) {
        let items = focusItems
        guard !items.isEmpty else { return }
        let n = items.count
        withAnimation(SystemMotion.quick) {
            focusIndex = (((focusIndex + step) % n) + n) % n
            showsFocus = true
        }
    }

    private func activateFocused() {
        let items = focusItems
        guard items.indices.contains(focusIndex) else { return }
        let id = items[focusIndex]
        if panel == .switcher && id == .vision {
            focusVision()
        } else {
            open(id)
        }
    }

    // MARK: - Analyse d'un objet proposé par une suggestion

    private func analyzeObject(_ id: Int, model: AppModel) -> Bool {
        guard let object = model.sceneObjects.first(where: { $0.id == id }) else {
            model.showToast("L'objet n'est plus visible")
            return false
        }
        if object.isSelected {
            present(.analyzeObject)
            return true
        }
        model.selectAt(normalized: object.box.center)
        // Laisse la sélection s'établir (nom, contour) avant d'ouvrir l'analyse.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            MainActor.assumeIsolated { _ = self?.presentAnalysisIfSelected() }
        }
        return true
    }

    private func presentAnalysisIfSelected() {
        guard let model, model.hasSelection, modal == nil else { return }
        present(.analyzeObject)
    }

    // MARK: - Boucle

    private func tick() {
        guard let model else { return }
        syncServiceApps()
        evaluateSuggestions(model)
    }

    /// Sous-titres et regard ont leur propre état (services) : la pile les suit.
    private func syncServiceApps() {
        guard let model else { return }
        let captionsOn = model.captions.isPresented
        if stack.isOpen(.captions) != captionsOn { stack.setRunning(.captions, captionsOn) }
        if stack.isOpen(.gaze) != model.gazeActive { stack.setRunning(.gaze, model.gazeActive) }
    }

    private func evaluateSuggestions(_ model: AppModel) {
        guard suggestionsEnabled else {
            if suggestion != nil { suggestion = nil }
            return
        }
        let objects = model.sceneObjects.map { o in
            SuggestionObject(id: o.id, name: o.name, category: o.category, confidence: o.confidence,
                             box: o.box, isSelected: o.isSelected, isPending: o.isPending)
        }
        let hands = model.hands.compactMap { h -> SuggestionHand? in
            guard let p = h.pointer ?? h.pose.anchor else { return nil }
            return SuggestionHand(gesture: h.gesture, point: p)
        }
        var open = Set(stack.order)
        if model.captions.isPresented { open.insert(.captions) }
        if modal == .readText { open.insert(.readText) }
        let busy = modal != nil || panel != nil || isCalibratingGaze
            || model.phase != .running || model.teaching != nil || model.toastMessage != nil
            || model.timerRemaining != nil || model.timerFinished || model.showGazeConsent
            || model.diagnosticShare != nil || model.gazeActive
        let ctx = SuggestionContext(time: CACurrentMediaTime(), objects: objects, hands: hands,
                                    hasSelection: model.hasSelection, speechDetected: speechActivity,
                                    openApps: open, canReadText: !model.isDemo, isBusy: busy)
        let next = engine.update(ctx)
        if next != suggestion {
            withAnimation(SystemMotion.quick) { suggestion = next }
        }
    }

    private func handsChanged(_ hands: [TrackedHand]) {
        guard let model, handGesturesEnabled, !model.isDemo, model.phase == .running,
              modal == nil, model.teaching == nil, !isCalibratingGaze else {
            if gestureProgress != 0 { gestureProgress = 0 }
            return
        }
        let event = recognizer.update(hands: hands, time: CACurrentMediaTime(), panelVisible: panel != nil,
                                      suggestionVisible: suggestion != nil)
        let progress = recognizer.holdProgress
        // Publication limitée (l'anneau n'a pas besoin de 30 mises à jour par seconde).
        if (progress == 0) != (gestureProgress == 0) || abs(progress - gestureProgress) >= 0.05 {
            gestureProgress = progress
        }
        if let event {
            perform(event.action)
        }
    }

    private func phaseChanged(_ phase: AppModel.Phase) {
        if phase != .running {
            engine.reset()
            recognizer.reset()
            if suggestion != nil { suggestion = nil }
            gestureProgress = 0
        }
    }

    private func setCalibrating(_ calibrating: Bool) {
        isCalibratingGaze = calibrating
        if calibrating {
            showPanel(nil)
            if suggestion != nil { suggestion = nil }
        }
    }
}
