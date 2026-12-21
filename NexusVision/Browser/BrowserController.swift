//
//  BrowserController.swift
//  Nexus Vision v0.5 — navigateur
//
//  État observable du navigateur flottant : 1 à 3 fenêtres web au-dessus de l'image caméra, pilotées aux mains
//  (BrowserHandEngine, NexusCore), au toucher et au clavier Bluetooth (KeyboardShortcuts).
//
//  API pour les autres lots :
//   • `open(query:)` : ouvre le navigateur sur une recherche ou une adresse (nil : nouvelle fenêtre vide) — à
//     brancher sur `AssistantService.onOpenBrowser` ;
//   • `isVisible`, `windows`, `show()`, `hide()`, `toggle()` : pour l'interface « système » (le navigateur y est une
//     appli) ; la vue autonome est `BrowserLayer(controller:)` ;
//   • `handleHands(_:imageSize:now:)` : appelé par AppModel à chaque image ; renvoie les mains LAISSÉES à la
//     sélection d'objets (celles au-dessus d'une fenêtre ou qui la manipulent sont retirées).
//
//  Vie privée : aucune image caméra ni donnée de l'app n'est transmise aux pages ; données des sites non
//  persistantes par défaut (magasin en mémoire, effacé quand la dernière fenêtre se ferme) ; préférences
//  d'affichage seulement dans UserDefaults.
//

import SwiftUI
import WebKit
import CoreMotion
import QuartzCore
import NexusCore

// MARK: - Fenêtre

@MainActor
final class BrowserWindow: ObservableObject, Identifiable {
    let id: Int
    let page: BrowserPage
    @Published var transform: BrowserWindowTransform

    init(id: Int, page: BrowserPage, transform: BrowserWindowTransform) {
        self.id = id
        self.page = page
        self.transform = transform
    }
}

/// Curseurs des mains (objet séparé : publié à chaque image sans redessiner les fenêtres).
@MainActor
final class BrowserPointerModel: ObservableObject {
    @Published var cursors: [BrowserCursorState] = []
}

/// Bandeau de saisie natif pour un champ de page touché aux mains.
struct BrowserTextRelay: Equatable, Identifiable {
    let id: Int
    let windowID: Int
    var label: String
    var text: String
    var isSecure: Bool
}

/// Demande de focus de la barre d'adresse d'une fenêtre (compteur : chaque demande est un nouvel évènement).
struct BrowserAddressFocusRequest: Equatable {
    var windowID: Int
    var serial: Int
}

// MARK: - Contrôleur

@MainActor
final class BrowserController: ObservableObject {
    static let maxWindows = 3
    /// `-NexusBrowserDemo` : ouvre une fenêtre inclinée sur une page locale (CI, captures ; aucun réseau).
    static let demoLaunchArgument = "-NexusBrowserDemo"

    /// De l'arrière vers l'avant : la dernière est au premier plan.
    @Published private(set) var windows: [BrowserWindow] = []
    @Published private(set) var focusedID: Int?
    /// Calque affiché (les fenêtres restent ouvertes quand il est masqué).
    @Published private(set) var isVisible = false
    @Published var showCustomize = false
    @Published private(set) var addressFocus: BrowserAddressFocusRequest?
    /// Fenêtre dont la barre d'adresse est en édition (pour Échap).
    @Published var editingAddressID: Int?
    @Published var textRelay: BrowserTextRelay?
    @Published private(set) var notice: String?
    @Published var preferences: BrowserPreferences {
        didSet {
            guard preferences != oldValue else { return }
            savePreferences()
            if preferences.anchorMode != oldValue.anchorMode { refreshMotion() }
            if preferences.keepLogins != oldValue.keepLogins { sessionStore = nil }
        }
    }

    let pointer: BrowserPointerModel

    /// Taille du calque plein écran (points) : repère des fenêtres et des curseurs.
    private(set) var viewportSize: CGSize = .zero
    private let engine = BrowserHandEngine()
    private var nextID = 1
    private var addressSerial = 0
    private var relaySerial = 0
    private var noticeToken = 0
    /// Magasin non persistant partagé par les fenêtres de la session (effacé à la fermeture de la dernière).
    private var sessionStore: WKWebsiteDataStore?

    // Élan du défilement et ancrage gyroscopique : une seule horloge à 60 Hz, active seulement si besoin.
    private struct Momentum {
        var windowID: Int
        var point: NPoint
        var momentum: BrowserScrollMomentum
    }
    private var momentum: Momentum?
    private var frameTimer: Timer?
    private var lastFrameTime: Double = 0
    private let motionManager = CMMotionManager()
    private var anchor = BrowserWorldAnchor()
    private var anchorOffset = NPoint.zero
    private var lastMotionTime: Double?
    private var lastImageSize = NSize(width: 720, height: 1280)
    private var manipulating = false
    private var handFrameSerial = 0
    private var staleCheckPending = false

    init() {
        let data = UserDefaults.standard.data(forKey: BrowserPreferences.storageKey)
        preferences = BrowserPreferences.decode(data)
        pointer = BrowserPointerModel()
        KeyboardShortcuts.shared.browser = self
        if ProcessInfo.processInfo.arguments.contains(Self.demoLaunchArgument) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                MainActor.assumeIsolated { _ = self?.openDemo() }
            }
        }
    }

    var focusedWindow: BrowserWindow? {
        guard let id = focusedID else { return windows.last }
        return windows.first { $0.id == id } ?? windows.last
    }

    var hasWindows: Bool { !windows.isEmpty }

    // MARK: Ouverture / fermeture

    /// Ouvre le navigateur : `query` = recherche ou adresse (résolue avec le moteur choisi) ; nil = fenêtre vide
    /// avec la barre d'adresse prête. Au-delà de 3 fenêtres, la recherche s'ouvre dans la fenêtre au premier plan.
    func open(query: String?) {
        isVisible = true
        let text = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty {
            newWindow()
            return
        }
        let resolution = BrowserAddress.resolve(text, engine: preferences.engine)
        guard let address = resolution.loadableURL else {
            if case .blocked(let scheme) = resolution { showNotice("Adresse « \(scheme): » refusée") }
            return
        }
        let target: BrowserWindow?
        if windows.count < Self.maxWindows {
            target = makeWindow()
        } else {
            target = focusedWindow
            showNotice("3 fenêtres au maximum : ouverte dans la fenêtre active")
        }
        guard let w = target else { return }
        focus(w.id)
        w.page.load(address)
    }

    /// Nouvelle fenêtre vide, barre d'adresse en édition.
    func newWindow() {
        isVisible = true
        guard windows.count < Self.maxWindows else {
            showNotice("3 fenêtres au maximum")
            if let w = focusedWindow { requestAddressFocus(w.id) }
            return
        }
        let w = makeWindow()
        focus(w.id)
        requestAddressFocus(w.id)
    }

    func close(_ id: Int) {
        guard let index = windows.firstIndex(where: { $0.id == id }) else { return }
        let w = windows.remove(at: index)
        w.page.tearDown()
        if focusedID == id { focusedID = windows.last?.id }
        if textRelay?.windowID == id { textRelay = nil }
        if editingAddressID == id { editingAddressID = nil }
        if momentum?.windowID == id { momentum = nil }
        if windows.isEmpty {
            showCustomize = false
            isVisible = false
            engine.reset()
            pointer.cursors = []
            // Session terminée : les cookies et caches en mémoire sont abandonnés.
            if !preferences.keepLogins { sessionStore = nil }
        }
        refreshMotion()
        refreshTimer()
    }

    func closeFocused() {
        guard isVisible, let w = focusedWindow else { return }
        close(w.id)
    }

    func show() {
        if windows.isEmpty { newWindow() } else { isVisible = true }
        refreshMotion()
    }

    func hide() {
        isVisible = false
        showCustomize = false
        textRelay = nil
        editingAddressID = nil
        engine.reset()
        pointer.cursors = []
        refreshMotion()
    }

    func toggle() {
        if isVisible && hasWindows { hide() } else { show() }
    }

    func focus(_ id: Int) {
        guard let index = windows.firstIndex(where: { $0.id == id }) else { return }
        if index != windows.count - 1 {
            let w = windows.remove(at: index)
            windows.append(w)
        }
        if focusedID != id { focusedID = id }
    }

    func focus(index: Int) {
        // Ordre d'ouverture (identifiants croissants), pas l'ordre d'empilement.
        let ordered = windows.sorted { $0.id < $1.id }
        guard index >= 0, index < ordered.count else { return }
        isVisible = true
        focus(ordered[index].id)
    }

    func requestAddressFocus(_ id: Int? = nil) {
        guard let target = id ?? focusedWindow?.id else { return }
        isVisible = true
        focus(target)
        addressSerial += 1
        addressFocus = BrowserAddressFocusRequest(windowID: target, serial: addressSerial)
    }

    /// Saisie validée dans la barre d'adresse d'une fenêtre.
    func submitAddress(_ text: String, in id: Int) {
        guard let w = windows.first(where: { $0.id == id }) else { return }
        let resolution = BrowserAddress.resolve(text, engine: preferences.engine)
        switch resolution {
        case .blocked(let scheme):
            showNotice("Adresse « \(scheme): » refusée")
        case .empty:
            break
        case .url, .search:
            if let address = resolution.loadableURL { w.page.load(address) }
        }
    }

    func goBack() { focusedWindow?.page.goBack() }
    func goForward() { focusedWindow?.page.goForward() }
    func reload() { focusedWindow?.page.reload() }

    /// Échap : ferme ce qui est ouvert, du plus récent au plus large. Renvoie faux si rien n'était à fermer.
    @discardableResult
    func escape() -> Bool {
        if textRelay != nil { endTextRelay(); return true }
        if editingAddressID != nil { editingAddressID = nil; return true }
        if showCustomize { showCustomize = false; return true }
        if isVisible && hasWindows { hide(); return true }
        return false
    }

    // MARK: Présentation des fenêtres

    func update(_ id: Int, _ change: (inout BrowserWindowTransform) -> Void) {
        guard let w = windows.first(where: { $0.id == id }) else { return }
        var t = w.transform
        change(&t)
        t = t.sanitized()
        if t != w.transform { w.transform = t }
    }

    /// Fin d'une manipulation (mains, toucher, réglages) : la fenêtre reste attrapable et ses réglages deviennent
    /// ceux des nouvelles fenêtres.
    func commit(_ id: Int) {
        guard let w = windows.first(where: { $0.id == id }) else { return }
        if preferences.anchorMode == .screen {
            let vp = NSize(width: Double(viewportSize.width), height: Double(viewportSize.height))
            let reachable = w.transform.keepingReachable(in: vp)
            if reachable != w.transform { w.transform = reachable }
        }
        preferences.remember(w.transform)
    }

    func resetWindow(_ id: Int? = nil) {
        guard let w = id.flatMap({ i in windows.first { $0.id == i } }) ?? focusedWindow else { return }
        let vp = NSize(width: Double(viewportSize.width), height: Double(viewportSize.height))
        let t = BrowserWindowTransform.centered(in: vp, size: w.transform.size, scale: w.transform.scale,
                                                opacity: w.transform.opacity)
        w.transform = t
        anchor.reset()
        anchorOffset = .zero
        commit(w.id)
    }

    func nudgeScale(_ delta: Double) {
        guard let w = focusedWindow else { return }
        update(w.id) { $0.scale += delta }
        commit(w.id)
    }

    func viewportChanged(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != viewportSize else { return }
        let first = viewportSize == .zero
        viewportSize = size
        guard !first else { return }
        // Rotation de l'écran : les fenêtres restent attrapables.
        let vp = NSize(width: Double(size.width), height: Double(size.height))
        for w in windows {
            let t = w.transform.keepingReachable(in: vp)
            if t != w.transform { w.transform = t }
        }
    }

    private func makeWindow() -> BrowserWindow {
        let config = makeConfiguration()
        let page = BrowserPage(configuration: config)
        page.onNotice = { [weak self] text in self?.showNotice(text) }
        let vp = NSize(width: Double(viewportSize.width), height: Double(viewportSize.height))
        var t = preferences.newWindowTransform(in: vp)
        // Fenêtres suivantes décalées pour ne pas se recouvrir exactement.
        let offset = Double(windows.count) * 36
        t.center = NPoint(x: t.center.x + offset, y: t.center.y + offset)
        let w = BrowserWindow(id: nextID, page: page, transform: t.keepingReachable(in: vp))
        nextID += 1
        windows.append(w)
        refreshMotion()
        return w
    }

    private func makeConfiguration() -> WKWebViewConfiguration {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = dataStore()
        c.allowsInlineMediaPlayback = true
        c.allowsPictureInPictureMediaPlayback = false
        // Rien ne démarre seul (son compris) : la page ne coupe ni les sous-titres ni l'assistant.
        c.mediaTypesRequiringUserActionForPlayback = .all
        c.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Pas de liens « téléphone / adresse » ajoutés par iOS (ils ouvriraient d'autres apps).
        c.dataDetectorTypes = []
        // Mise en page mobile : mieux adaptée à une fenêtre flottante de 600 points.
        c.defaultWebpagePreferences.preferredContentMode = .mobile
        return c
    }

    private func dataStore() -> WKWebsiteDataStore {
        if preferences.keepLogins { return WKWebsiteDataStore.default() }
        if let s = sessionStore { return s }
        let s = WKWebsiteDataStore.nonPersistent()
        sessionStore = s
        return s
    }

    /// Efface cookies, caches et stockage des sites (magasin persistant et magasin de la session).
    func clearWebsiteData() {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: Date.distantPast) { [weak self] in
            MainActor.assumeIsolated { _ = self?.showNotice("Données des sites effacées") }
        }
        sessionStore?.removeData(ofTypes: types, modifiedSince: Date.distantPast) {}
    }

    // MARK: Messages

    func showNotice(_ text: String) {
        noticeToken += 1
        let token = noticeToken
        notice = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            MainActor.assumeIsolated { _ = self?.clearNotice(token) }
        }
    }

    private func clearNotice(_ token: Int) {
        if noticeToken == token { notice = nil }
    }

    // MARK: Bandeau de saisie (champ de page touché aux mains)

    func updateTextRelay(_ text: String) {
        guard var relay = textRelay else { return }
        relay.text = text
        textRelay = relay
        windows.first { $0.id == relay.windowID }?.page.setEditableText(text, submit: false)
    }

    func submitTextRelay() {
        guard let relay = textRelay else { return }
        windows.first { $0.id == relay.windowID }?.page.setEditableText(relay.text, submit: true)
        textRelay = nil
    }

    func endTextRelay() {
        guard let relay = textRelay else { return }
        windows.first { $0.id == relay.windowID }?.page.blurEditable()
        textRelay = nil
    }

    // MARK: Mains

    /// Une image du suivi des mains. Renvoie les mains laissées à la sélection d'objets.
    /// `imageSize` : image analysée (repère des mains) ; `now` : horloge des images (secondes).
    func handleHands(_ hands: [TrackedHand], imageSize: NSize, now: Double) -> [TrackedHand] {
        lastImageSize = imageSize
        guard isVisible, !windows.isEmpty, viewportSize.width > 0, viewportSize.height > 0 else {
            if !pointer.cursors.isEmpty { pointer.cursors = [] }
            return hands
        }
        let mapper = AspectFillMapper(imageSize: imageSize,
                                      viewSize: NSize(width: Double(viewportSize.width), height: Double(viewportSize.height)))
        var inputs: [BrowserHandInput] = []
        inputs.reserveCapacity(hands.count)
        for h in hands {
            guard let p = BrowserHandCursor.point(h.pose) else { continue }
            inputs.append(BrowserHandInput(handID: h.id, cursor: mapper.viewPoint(fromNormalized: p),
                                           readiness: PinchTargeter.readiness(h.pose), gesture: h.gesture))
        }
        let snapshots = windows.map { BrowserWindowSnapshot(id: $0.id, transform: $0.transform) }
        let out = engine.update(hands: inputs, windows: snapshots, now: now)
        for action in out.actions { apply(action) }
        if pointer.cursors != out.cursors { pointer.cursors = out.cursors }
        handFrameSerial += 1
        if !out.cursors.isEmpty { scheduleStaleCheck() }
        guard !out.capturedHandIDs.isEmpty else { return hands }
        return hands.filter { !out.capturedHandIDs.contains($0.id) }
    }

    /// Plus d'images des mains (analyse en pause, caméra arrêtée) : curseurs effacés, gestes annulés sans clic.
    private func scheduleStaleCheck() {
        guard !staleCheckPending else { return }
        staleCheckPending = true
        let serial = handFrameSerial
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            MainActor.assumeIsolated { _ = self?.staleCheck(serial) }
        }
    }

    private func staleCheck(_ serial: Int) {
        staleCheckPending = false
        if handFrameSerial == serial {
            engine.reset()
            manipulating = false
            if !pointer.cursors.isEmpty { pointer.cursors = [] }
        } else if !pointer.cursors.isEmpty {
            scheduleStaleCheck()
        }
    }

    private func apply(_ action: BrowserHandAction) {
        switch action {
        case .focus(let id):
            if momentum?.windowID == id { momentum = nil }
            focus(id)

        case .click(let id, let region):
            click(id, region: region)

        case .scroll(let id, let delta, let at):
            guard let w = windows.first(where: { $0.id == id }) else { return }
            w.page.scroll(by: delta, at: at, contentSize: w.transform.contentSize)
            momentum = nil

        case .scrollEnded(let id, let velocity):
            guard let w = windows.first(where: { $0.id == id }) else { return }
            let m = BrowserScrollMomentum(velocity: velocity)
            if !m.isFinished {
                momentum = Momentum(windowID: w.id, point: NPoint(x: w.transform.contentSize.width / 2,
                                                                  y: w.transform.contentSize.height / 2),
                                    momentum: m)
                refreshTimer()
            }

        case .move(let id, let center):
            manipulating = true
            update(id) { $0.center = center }

        case .resize(let id, let size, let center):
            manipulating = true
            update(id) { t in
                t.size = size
                t.center = center
            }

        case .transform(let id, let scale, let tiltX, let tiltY):
            manipulating = true
            update(id) { t in
                t.scale = scale
                t.tiltX = tiltX
                t.tiltY = tiltY
            }

        case .manipulationEnded(let id):
            manipulating = false
            commit(id)
        }
    }

    private func click(_ id: Int, region: BrowserHitRegion) {
        guard let w = windows.first(where: { $0.id == id }) else { return }
        switch region {
        case .control(let kind):
            switch kind {
            case .close: close(id)
            case .back: w.page.goBack()
            case .forward: w.page.goForward()
            case .reload: w.page.reload()
            case .address: requestAddressFocus(id)
            case .customize:
                focus(id)
                showCustomize.toggle()
            }
        case .content(let point):
            if !w.page.hasContent {
                // Page d'accueil native : le clic ouvre la saisie de l'adresse.
                requestAddressFocus(id)
                return
            }
            w.page.click(at: point, contentSize: w.transform.contentSize) { [weak self] info in
                guard let self, let info else { return }
                self.relaySerial += 1
                self.textRelay = BrowserTextRelay(id: self.relaySerial, windowID: id, label: info.label,
                                                  text: info.value, isSecure: info.isSecure)
            }
        case .titleBar, .edge, .resizeHandle:
            break
        }
    }

    // MARK: Horloge 60 Hz (élan, ancrage)

    private func refreshTimer() {
        let needed = momentum != nil || (preferences.anchorMode == .world && motionManager.isDeviceMotionActive)
        if needed && frameTimer == nil {
            lastFrameTime = CACurrentMediaTime()
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { _ = self?.frameTick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            frameTimer = timer
        } else if !needed, let t = frameTimer {
            t.invalidate()
            frameTimer = nil
        }
    }

    private func frameTick() {
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0, now - lastFrameTime))
        lastFrameTime = now

        if var m = momentum {
            if let w = windows.first(where: { $0.id == m.windowID }) {
                let delta = m.momentum.step(dt)
                let moved = w.page.scroll(by: delta, at: m.point, contentSize: w.transform.contentSize,
                                          allowSubframe: false)
                momentum = (m.momentum.isFinished || !moved) ? nil : m
            } else {
                momentum = nil
            }
        }

        if preferences.anchorMode == .world, isVisible, let motion = motionManager.deviceMotion {
            let t = motion.timestamp
            if let last = lastMotionTime {
                anchor.integrate(rateX: motion.rotationRate.x, rateY: motion.rotationRate.y, dt: t - last)
            }
            lastMotionTime = t
            let mapper = AspectFillMapper(imageSize: lastImageSize,
                                          viewSize: NSize(width: Double(viewportSize.width), height: Double(viewportSize.height)))
            let ppr = BrowserWorldAnchor.pointsPerRadian(mapper: mapper)
            let offset = anchor.screenOffset(orientation: Self.interfaceOrientation(), pointsPerRadian: ppr)
            let d = NPoint(x: offset.x - anchorOffset.x, y: offset.y - anchorOffset.y)
            anchorOffset = offset
            // Une fenêtre tenue à la main suit la main, pas le gyroscope.
            if !manipulating, d.length > 0.05 {
                for w in windows {
                    var tr = w.transform
                    tr.center = NPoint(x: tr.center.x + d.x, y: tr.center.y + d.y)
                    w.transform = tr
                }
            }
        }
        refreshTimer()
    }

    /// Mises à jour du gyroscope seulement en mode « ancré », fenêtres visibles (instance séparée de MotionService :
    /// rien ne change pour la caméra ni pour l'analyse).
    private func refreshMotion() {
        let wanted = preferences.anchorMode == .world && isVisible && !windows.isEmpty && motionManager.isDeviceMotionAvailable
        if wanted && !motionManager.isDeviceMotionActive {
            anchor.reset()
            anchorOffset = .zero
            lastMotionTime = nil
            motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
            motionManager.startDeviceMotionUpdates()
        } else if !wanted && motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
        refreshTimer()
    }

    private static func interfaceOrientation() -> BrowserScreenOrientation {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return .portrait
        }
        switch scene.interfaceOrientation {
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return .portrait
        }
    }

    // MARK: Préférences

    private func savePreferences() {
        if let data = preferences.encoded() {
            UserDefaults.standard.set(data, forKey: BrowserPreferences.storageKey)
        }
    }

    // MARK: Démo

    private func openDemo() {
        guard windows.isEmpty else { return }
        isVisible = true
        let w = makeWindow()
        update(w.id) { t in
            t.tiltY = 14
            t.tiltX = -6
            t.scale = 0.9
        }
        focus(w.id)
        w.page.loadLocalHTML(Self.demoHTML)
    }

    private static let demoHTML = """
        <!doctype html><html lang="fr"><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        body { font: 17px -apple-system, sans-serif; margin: 0; padding: 24px; background: #0b1220; color: #e6f2ff; }
        h1 { font-size: 26px; margin: 0 0 8px; } p { line-height: 1.5; color: #b8c7d9; }
        .card { background: #13203a; border-radius: 16px; padding: 16px; margin: 14px 0; }
        a { color: #5ce1ff; } input { font-size: 17px; padding: 10px; border-radius: 10px; border: 1px solid #345; width: 90%; }
        </style></head><body>
        <h1>Navigateur Nexus</h1>
        <p>Page locale de démonstration : aucune connexion réseau.</p>
        <div class="card"><b>Pincer bref</b> : cliquer · <b>pincer et glisser</b> : défiler.</div>
        <div class="card"><b>Barre de titre</b> : pincer et maintenir pour déplacer.</div>
        <div class="card"><b>Deux mains</b> : écarter pour rapprocher, monter ou glisser pour incliner.</div>
        <div class="card"><input placeholder="Champ de saisie"></div>
        <p>Clavier : ⌘L adresse, ⌘T fenêtre, ⌘W fermer, Échap pour quitter.</p>
        </body></html>
        """
}
