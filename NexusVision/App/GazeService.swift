//
//  GazeService.swift
//  Nexus Vision v0.4 — suivi du regard (expérimental)
//
//  Service autonome observé directement par l'interface. Il pilote `GazeCameraSource` (ARKit monde + visage),
//  transforme chaque mesure brute en point regardé (calibration → lissage 1 € → fixation → objet regardé →
//  sélection) et publie le résultat. AppModel n'a qu'à : basculer la caméra (CameraService ↔ ARKit), lui
//  passer les objets de la scène et recevoir `onSelect`.
//
//  Deux cas géométriques :
//   • `.screen` : l'utilisateur regarde l'ÉCRAN (aperçu). Le rayon des yeux coupe le plan de l'appareil ;
//     une calibration 5 points (affine) relie ce point au point de l'écran, puis l'écran à l'image.
//   • `.scene` : l'utilisateur regarde le monde réel par-dessus l'appareil (préfiguration lunettes). Le rayon
//     traverse l'appareil et atteint la scène (LiDAR / raycast / 2 m) ; projeté dans l'image arrière. Une
//     correction guidée (« fixez un objet puis touchez-le ») corrige le biais.
//
//  Vie privée : la caméra avant ne sert qu'à estimer le regard de l'UTILISATEUR ; aucune image n'est
//  conservée ; seuls des paramètres de calibration (6 nombres par orientation) sont stockés sur l'appareil.
//  Activation explicite, consentement au premier lancement, témoin visible, arrêt en arrière-plan.
//

import Foundation
import QuartzCore
import SwiftUI
import UIKit
import NexusCore

/// Étape de calibration affichée (repère normalisé de la VUE plein écran).
struct GazeCalibrationStep: Equatable {
    var index: Int
    var count: Int
    var target: NPoint
    var progress: Double
}

/// Étape de la correction en mode scène.
struct GazeSceneCorrectionStep: Equatable {
    enum Phase: Equatable {
        case look(remaining: Double)   // fixer un objet réel
        case touch                     // toucher cet objet à l'écran
    }
    var round: Int          // 1…rounds
    var rounds: Int
    var phase: Phase
    var pairs: Int          // paires acquises
}

@MainActor
final class GazeService: ObservableObject {

    // MARK: Publiés

    /// Mode Regard demandé (session ARKit lancée).
    @Published private(set) var isActive = false
    /// Images reçues (témoin « Suivi du regard actif »).
    @Published private(set) var isRunning = false
    @Published private(set) var state: GazeState = .off
    /// Point regardé lissé, repère image normalisé (haut-gauche) de l'image analysée.
    @Published private(set) var gazePoint: NPoint?
    @Published private(set) var confidence: Double = 0
    @Published private(set) var isFixating = false
    /// Piste (id d'objet de la scène) regardée, avec hystérésis.
    @Published private(set) var fixationTarget: Int?
    /// Boîte de cette piste (repère image).
    @Published private(set) var fixationBox: NRect?
    /// Temporisation de sélection 0…1 (anneau). En mode confirmation : 1 = prêt à pincer / cligner.
    @Published private(set) var fixationProgress: Double = 0
    @Published private(set) var needsCalibration = true
    /// « Bonne », « Moyenne », « Faible », nil si non calibré.
    @Published private(set) var calibrationQuality: String?
    @Published private(set) var calibrationStep: GazeCalibrationStep?
    @Published private(set) var sceneCorrection: GazeSceneCorrectionStep?
    /// Taille de l'image analysée (pour AspectFillMapper).
    @Published private(set) var imageSize = NSize(width: 960, height: 1280)
    /// « LiDAR », « Plans estimés », « 2 m par défaut ».
    @Published private(set) var depthStatus = "—"
    @Published private(set) var errorMessage: String?
    /// Message court (fin de calibration…), effacé seul après 4 s.
    @Published var notice: String? {
        didSet {
            guard let text = notice, text != oldValue else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                MainActor.assumeIsolated {
                    if self?.notice == text { self?.notice = nil }
                }
            }
        }
    }
    @Published private(set) var hasConsent: Bool

    @Published var mode: GazeTargetMode {
        didSet {
            defaults.set(mode.rawValue, forKey: Keys.mode)
            resetTargeting()
            refreshCalibrationState()
        }
    }
    @Published var selectionMode: GazeSelectionMode {
        didSet {
            defaults.set(selectionMode.rawValue, forKey: Keys.selectionMode)
            selector = DwellSelector(mode: selectionMode, dwellTime: dwellTime, armTime: 0.4)
        }
    }
    /// Afficher le point de regard (le surlignage de l'objet reste visible).
    @Published var showGazePoint: Bool {
        didSet { defaults.set(showGazePoint, forKey: Keys.showPoint) }
    }

    // MARK: Branchements

    let source = GazeCameraSource()
    /// Sélection par le regard : point (repère image) dans l'objet regardé, id de piste.
    var onSelect: ((NPoint, Int) -> Void)?
    /// Témoin caméra : vrai quand les images ARKit arrivent.
    var onRunningChanged: ((Bool) -> Void)?

    static var isSupported: Bool { GazeCameraSource.isSupported }

    // MARK: Interne

    private enum Keys {
        static let consent = "nexus.gaze.consent.v1"
        static let calibrations = "nexus.gaze.calibrations.v1"
        static let mode = "nexus.gaze.mode"
        static let selectionMode = "nexus.gaze.selectionMode"
        static let showPoint = "nexus.gaze.showPoint"
    }

    private let defaults = UserDefaults.standard
    private let dwellTime = 1.0
    private var calibrations: [String: GazeCalibration] = [:]
    private var viewSize = CGSize(width: 390, height: 844)
    private var orientation: UIInterfaceOrientation = .portrait

    private var filter = PointFilter(minCutoff: 0.8, beta: 0.6, dCutoff: 1.0)
    private var fixation = FixationDetector(maxDispersion: 0.06, minDuration: 0.3, maxGap: 0.25)
    private var targeter = GazeTargeter()
    private var selector: DwellSelector
    private var blink = BlinkDetector()
    private var candidates: [GazeCandidate] = []
    private var lastValidTime: Double?
    private var lastPublishTime: Double = 0

    private var calibrationSession: GazeCalibrationSession?
    private var sceneSamples: [GazeSample] = []
    private var sceneLookStart: Double?
    private var sceneLookRaw: [NPoint] = []
    private var pendingSceneRaw: NPoint?
    private let sceneRounds = 3
    private let sceneLookDuration = 2.5

    /// Jeton d'observation (le service vit aussi longtemps que l'application).
    private var backgroundObserver: NSObjectProtocol?

    // MARK: - Cycle de vie

    init() {
        hasConsent = defaults.bool(forKey: Keys.consent)
        mode = GazeTargetMode(rawValue: defaults.string(forKey: Keys.mode) ?? "") ?? .screen
        let sel = GazeSelectionMode(rawValue: defaults.string(forKey: Keys.selectionMode) ?? "") ?? .dwell
        selectionMode = sel
        showGazePoint = (defaults.object(forKey: Keys.showPoint) as? Bool) ?? true
        selector = DwellSelector(mode: sel, dwellTime: 1.0, armTime: 0.4)
        if let data = defaults.data(forKey: Keys.calibrations),
           let stored = try? JSONDecoder().decode([String: GazeCalibration].self, from: data) {
            calibrations = stored.filter { $0.value.version == GazeCalibration.currentVersion && $0.value.map.isFinite }
        }

        // Fabriqué hors du MainActor : ce rappel est appelé sur la file ARKit.
        source.onMeasurement = Self.makeMeasurementHandler(owner: self)
        source.onRunningChanged = { [weak self] running in
            MainActor.assumeIsolated { self?.runningChanged(running) }
        }
        source.onError = { [weak self] message in
            MainActor.assumeIsolated { self?.failed(message) }
        }
        // Arrière-plan : arrêt immédiat, rien ne tourne caméra cachée.
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        refreshOrientation()
        refreshCalibrationState()
    }

    nonisolated private static func makeMeasurementHandler(owner: GazeService) -> (GazeMeasurement) -> Void {
        return { [weak owner] m in
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated { owner?.handle(m) }
            }
        }
    }

    // MARK: - Consentement

    /// À appeler quand l'utilisateur accepte le texte de consentement (GazeConsentSheet).
    func giveConsent() {
        defaults.set(true, forKey: Keys.consent)
        hasConsent = true
    }

    /// Retire le consentement (réglages) : arrêt et oubli des calibrations.
    func revokeConsent() {
        stop()
        defaults.set(false, forKey: Keys.consent)
        hasConsent = false
        resetCalibration()
    }

    // MARK: - Démarrage / arrêt

    /// Lance ARKit. L'appelant (AppModel) doit AVOIR ARRÊTÉ CameraService avant et lui avoir passé le même
    /// `onFrame` (`source.onFrame = camera.onFrame`). Refuse sans consentement ou sur appareil incompatible.
    @discardableResult
    func start() -> Bool {
        errorMessage = nil
        guard Self.isSupported else {
            state = .unsupported
            errorMessage = "Suivi du regard impossible sur cet appareil (caméra TrueDepth et suivi simultané requis)."
            return false
        }
        guard hasConsent else { return false }
        guard !isActive else { return true }
        refreshOrientation()
        resetTargeting()
        isActive = true
        state = .starting
        source.start(depth: true)
        depthStatus = GazeCameraSource.supportsDepth ? "LiDAR" : "Plans estimés"
        return true
    }

    /// Arrêt immédiat : session ARKit coupée (caméras avant et arrière), état purgé.
    func stop() {
        guard isActive || isRunning else { return }
        source.stop()
        isActive = false
        isRunning = false
        state = .off
        calibrationSession = nil
        calibrationStep = nil
        cancelSceneCorrection()
        resetTargeting()
        gazePoint = nil
        confidence = 0
    }

    // MARK: - Entrées de l'application

    /// Objets de la scène (AppModel → à chaque publication de `sceneObjects`).
    func updateObjects(_ objects: [SceneObject]) {
        candidates = objects.map { GazeCandidate(id: $0.id, box: $0.box) }
        if let id = fixationTarget {
            let box = objects.first(where: { $0.id == id })?.box
            if fixationBox != box { fixationBox = box }
        }
    }

    /// Taille de la vue plein écran de l'aperçu (GazeOverlayView l'appelle).
    func viewportChanged(_ size: CGSize) {
        guard size.width >= 1, size.height >= 1 else { return }
        viewSize = size
        refreshOrientation()
        refreshCalibrationState()
    }

    /// Confirmation externe (pincement) en mode « regarder + confirmer ». Vrai si une sélection a eu lieu :
    /// l'appelant n'applique alors pas son propre ciblage par la main.
    @discardableResult
    func confirmSelection() -> Bool {
        guard isActive else { return false }
        return apply(selector.confirm(at: Self.now()))
    }

    /// La sélection a été effacée par l'utilisateur : le même objet pourra être re-sélectionné du regard.
    func selectionCleared() {
        selector.clearLastSelection()
    }

    // MARK: - Calibration

    /// Mode écran : 5 cibles. Mode scène : correction guidée (fixer un objet réel, puis le toucher).
    func calibrate() {
        guard isActive else { return }
        resetTargeting()
        switch mode {
        case .screen:
            sceneCorrection = nil
            calibrationSession = GazeCalibrationSession()
            if let s = calibrationSession, let target = s.currentTarget {
                calibrationStep = GazeCalibrationStep(index: 0, count: s.targets.count, target: target, progress: 0)
            }
        case .scene:
            calibrationSession = nil
            calibrationStep = nil
            cancelSceneCorrection()
            sceneSamples = []
            startSceneRound()
        }
    }

    func cancelCalibration() {
        calibrationSession = nil
        calibrationStep = nil
        cancelSceneCorrection()
    }

    /// Efface toutes les calibrations mémorisées.
    func resetCalibration() {
        calibrations = [:]
        defaults.removeObject(forKey: Keys.calibrations)
        refreshCalibrationState()
    }

    /// Mode scène, phase « toucher » : l'utilisateur touche l'objet qu'il fixait (point de la VUE en points).
    func registerSceneTouch(viewPoint: CGPoint) {
        guard var step = sceneCorrection, step.phase == .touch, let raw = pendingSceneRaw else { return }
        let mapper = AspectFillMapper(imageSize: imageSize,
                                      viewSize: NSize(width: Double(viewSize.width), height: Double(viewSize.height)))
        let target = mapper.normalized(fromViewPoint: NPoint(x: Double(viewPoint.x), y: Double(viewPoint.y)))
        sceneSamples.append(GazeSample(raw: raw, target: target))
        pendingSceneRaw = nil
        step.pairs = sceneSamples.count
        if step.round >= step.rounds {
            finishSceneCorrection()
        } else {
            sceneCorrection = step
            startSceneRound()
        }
    }

    /// Termine la correction de scène avec les paires déjà acquises (≥ 1).
    func finishSceneCorrection() {
        defer { cancelSceneCorrection() }
        guard let fit = GazeCalibrator.fit(sceneSamples, base: .identity) else {
            notice = "Correction annulée : aucun point acquis."
            return
        }
        let cal = GazeCalibration(map: fit.map, rms: fit.rms, sampleCount: sceneSamples.count,
                                  isFullAffine: fit.isFullAffine, createdAt: Date().timeIntervalSince1970)
        calibrations[Self.sceneKey] = cal
        persistCalibrations()
        refreshCalibrationState()
        notice = fit.isFullAffine
            ? "Correction du regard enregistrée (\(sceneSamples.count) points)."
            : "Décalage du regard corrigé (\(sceneSamples.count) point\(sceneSamples.count > 1 ? "s" : ""))."
    }

    // MARK: - Traitement des mesures (main thread)

    private func handle(_ m: GazeMeasurement) {
        guard isActive else { return }
        let t = m.timestamp
        if imageSize != m.imageSize { imageSize = m.imageSize }
        if m.orientation != orientation {
            orientation = m.orientation
            refreshCalibrationState()
        }

        // État.
        let closure = (m.blinkLeft + m.blinkRight) / 2
        var voluntaryBlink = false
        if m.faceDetected {
            voluntaryBlink = blink.update(left: m.blinkLeft, right: m.blinkRight, at: t)
        } else {
            blink.reset()
        }
        let eyesClosed = m.faceDetected && (blink.isClosed || closure > 0.55)
        let newState: GazeState
        if !m.faceDetected { newState = .noFace }
        else if eyesClosed { newState = .eyesClosed }
        else { newState = m.worldTrackingNormal || mode == .screen ? .tracking : .limited }
        if state != newState { state = newState }
        updateDepthStatus(m.sceneHitSource)

        // Calibration écran en cours : on ne fait que collecter.
        if var session = calibrationSession {
            let raw: NPoint? = (newState.hasGaze) ? m.screenPlaneRaw : nil
            let event = session.offer(raw: raw, at: t)
            calibrationSession = session
            switch event {
            case .finished:
                finishScreenCalibration(session)
            case .none, .nextTarget:
                if let target = session.currentTarget {
                    let step = GazeCalibrationStep(index: session.index, count: session.targets.count,
                                                   target: target, progress: session.targetProgress(at: t))
                    if calibrationStep != step { calibrationStep = step }
                }
            }
            return
        }

        // Correction scène, phase « fixer ».
        if let step = sceneCorrection, case .look = step.phase {
            collectSceneLook(m, state: newState, at: t)
            return
        }

        // Point regardé.
        var point: NPoint?
        if newState.hasGaze {
            point = calibratedPoint(m)
        }

        // Correction scène, phase « toucher » : l'utilisateur regarde l'écran pour toucher ; aucune sélection.
        if sceneCorrection != nil {
            let smoothed = point.map { filter.filter($0, timestamp: t) }
            publish(point: smoothed, fixating: false, m: m, at: t)
            return
        }

        if let p = point {
            if let last = lastValidTime, t - last > 0.3 {
                filter.reset()
                fixation.reset()
            }
            lastValidTime = t
            let smoothed = filter.filter(p, timestamp: t)
            let fix = fixation.add(smoothed, at: t)
            let aim = fix?.center ?? smoothed
            let target = targeter.update(point: aim, candidates: candidates, at: t)
            var event = selector.update(target: target, at: t)
            if event == .none, voluntaryBlink { event = selector.confirm(at: t) }
            _ = apply(event, aim: aim)
            publish(point: smoothed, fixating: fix != nil, m: m, at: t)
        } else {
            // Pas de regard (visage perdu, yeux fermés) : la cible est conservée, la temporisation est figée.
            let target = targeter.update(point: nil, candidates: candidates, at: t)
            var event = selector.update(target: target, at: t, paused: true)
            if voluntaryBlink { event = selector.confirm(at: t) }
            _ = apply(event, aim: nil)
            publish(point: nil, fixating: false, m: m, at: t)
        }
    }

    /// Mesure brute → point image normalisé (calibration appliquée).
    private func calibratedPoint(_ m: GazeMeasurement) -> NPoint? {
        switch mode {
        case .screen:
            guard let raw = m.screenPlaneRaw else { return nil }
            let map = calibrations[screenKey]?.map ?? defaultScreenMap()
            let v = map.apply(raw)                    // repère normalisé de la vue
            let mapper = AspectFillMapper(imageSize: imageSize,
                                          viewSize: NSize(width: Double(viewSize.width), height: Double(viewSize.height)))
            let viewPoint = NPoint(x: v.x * Double(viewSize.width), y: v.y * Double(viewSize.height))
            return Self.bounded(mapper.normalized(fromViewPoint: viewPoint))
        case .scene:
            guard let raw = m.sceneRaw else { return nil }
            let corrected = calibrations[Self.sceneKey]?.map.apply(raw) ?? raw
            return Self.bounded(corrected)
        }
    }

    private func publish(point: NPoint?, fixating: Bool, m: GazeMeasurement, at t: Double) {
        let target = targeter.currentID
        if fixationTarget != target {
            fixationTarget = target
            fixationBox = target.flatMap { id in candidates.first(where: { $0.id == id })?.box }
        }
        // Le reste à ~30 Hz au plus (le rendu SwiftUI n'a pas besoin de 60 Hz).
        guard t - lastPublishTime >= 1.0 / 30.0 || point == nil else { return }
        lastPublishTime = t
        if gazePoint != point { gazePoint = point }
        if isFixating != fixating { isFixating = fixating }
        let progress = (selector.progress(at: t) * 20).rounded() / 20
        if fixationProgress != progress { fixationProgress = progress }
        let rms = mode == .screen ? calibrations[screenKey]?.rms : calibrations[Self.sceneKey]?.rms
        let c = point == nil ? 0 : GazeConfidence.estimate(
            faceDistance: m.faceDistance, blink: (m.blinkLeft + m.blinkRight) / 2,
            calibrationRMS: rms, worldTrackingNormal: m.worldTrackingNormal || mode == .screen)
        let rounded = (c * 20).rounded() / 20
        if confidence != rounded { confidence = rounded }
    }

    @discardableResult
    private func apply(_ event: GazeSelectionEvent, aim: NPoint? = nil) -> Bool {
        guard case .select(let id) = event else { return false }
        let box = candidates.first(where: { $0.id == id })?.box
        // Point transmis : le regard s'il est dans la boîte, sinon le centre de la boîte.
        var point = box?.center ?? aim ?? gazePoint ?? NPoint(x: 0.5, y: 0.5)
        if let a = aim ?? gazePoint, let b = box, b.contains(a) { point = a }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onSelect?(point, id)
        return true
    }

    // MARK: - Calibration écran

    private func finishScreenCalibration(_ session: GazeCalibrationSession) {
        calibrationSession = nil
        calibrationStep = nil
        guard let cal = session.result(base: defaultScreenMap(), createdAt: Date().timeIntervalSince1970) else {
            notice = "Calibration incomplète (\(session.samples.count)/\(session.targets.count) points) : gardez le visage face à l'appareil et réessayez."
            return
        }
        calibrations[screenKey] = cal
        persistCalibrations()
        refreshCalibrationState()
        let percent = Int((cal.rms * 100).rounded())
        notice = "Calibration \(cal.qualityLabel.lowercased()) (écart ≈ \(percent) % de l'écran)."
        resetTargeting()
    }

    /// Estimation physique grossière sans calibration : caméra arrière supposée au milieu du bord supérieur
    /// de l'écran, taille de l'écran déduite de la densité de pixels. Erreur de plusieurs centimètres :
    /// la calibration est conseillée.
    private func defaultScreenMap() -> AffineMap2D {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        // iPad Pro 11" (M4) : 264 ppp, échelle 2 ; iPhone 12 : 460 ppp, échelle 3.
        let ppi: Double = isPad ? 264 : 460
        let scale: Double = isPad ? 2 : 3
        let pointsPerMeter = (ppi / scale) / 0.0254
        let widthM = max(Double(viewSize.width) / pointsPerMeter, 0.02)
        let heightM = max(Double(viewSize.height) / pointsPerMeter, 0.02)
        return .scaleTranslate(sx: 1 / widthM, sy: 1 / heightM, tx: 0.5, ty: 0)
    }

    // MARK: - Correction scène

    private func startSceneRound() {
        let round = (sceneCorrection?.round ?? 0) + 1
        sceneLookStart = nil
        sceneLookRaw = []
        pendingSceneRaw = nil
        sceneCorrection = GazeSceneCorrectionStep(round: round, rounds: sceneRounds,
                                                  phase: .look(remaining: sceneLookDuration),
                                                  pairs: sceneSamples.count)
    }

    private func collectSceneLook(_ m: GazeMeasurement, state: GazeState, at t: Double) {
        guard var step = sceneCorrection else { return }
        if sceneLookStart == nil { sceneLookStart = t }
        let elapsed = t - (sceneLookStart ?? t)
        // On garde la dernière seconde (après la saccade vers l'objet).
        if elapsed >= sceneLookDuration - 1.0, state.hasGaze, let raw = m.sceneRaw {
            sceneLookRaw.append(raw)
        }
        if elapsed >= sceneLookDuration {
            if sceneLookRaw.count >= 6 {
                pendingSceneRaw = GazeCalibrationSession.median(sceneLookRaw)
                step.phase = .touch
            } else {
                // Regard non mesuré : on recommence cette manche.
                sceneLookStart = t
                sceneLookRaw = []
                step.phase = .look(remaining: sceneLookDuration)
                notice = "Regard non détecté — gardez le visage face à l'appareil."
            }
            sceneCorrection = step
            return
        }
        let remaining = (max(sceneLookDuration - elapsed, 0) * 10).rounded() / 10
        let phase = GazeSceneCorrectionStep.Phase.look(remaining: remaining)
        if step.phase != phase {
            step.phase = phase
            sceneCorrection = step
        }
    }

    private func cancelSceneCorrection() {
        sceneCorrection = nil
        sceneLookStart = nil
        sceneLookRaw = []
        pendingSceneRaw = nil
    }

    // MARK: - Utilitaires

    private func runningChanged(_ running: Bool) {
        let effective = running && isActive
        if isRunning != effective { isRunning = effective }
        onRunningChanged?(effective)
    }

    private func failed(_ message: String) {
        errorMessage = message
        isActive = false
        isRunning = false
        state = .off
        calibrationSession = nil
        calibrationStep = nil
        cancelSceneCorrection()
        resetTargeting()
        onRunningChanged?(false)
    }

    private func resetTargeting() {
        filter.reset()
        fixation.reset()
        targeter.reset()
        selector.reset()
        blink.reset()
        lastValidTime = nil
        gazePoint = nil
        isFixating = false
        fixationTarget = nil
        fixationBox = nil
        fixationProgress = 0
    }

    private func updateDepthStatus(_ source: GazeHitSource) {
        guard mode == .scene else { return }
        let label: String
        switch source {
        case .depth: label = "LiDAR"
        case .raycast, .remembered: label = "Plans estimés"
        case .defaultDistance: label = "2 m par défaut"
        case .none: return
        }
        if depthStatus != label { depthStatus = label }
    }

    private func refreshOrientation() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let o = scene?.interfaceOrientation ?? .portrait
        orientation = o == .unknown ? .portrait : o
        source.interfaceOrientation = orientation
    }

    private func refreshCalibrationState() {
        let cal = mode == .screen ? calibrations[screenKey] : calibrations[Self.sceneKey]
        let needs = mode == .screen && cal == nil
        if needsCalibration != needs { needsCalibration = needs }
        let q = cal?.qualityLabel
        if calibrationQuality != q { calibrationQuality = q }
    }

    private var screenKey: String {
        switch orientation {
        case .landscapeLeft: return "screen.landscapeLeft"
        case .landscapeRight: return "screen.landscapeRight"
        case .portraitUpsideDown: return "screen.portraitUpsideDown"
        default: return "screen.portrait"
        }
    }

    private static let sceneKey = "scene"

    private func persistCalibrations() {
        if let data = try? JSONEncoder().encode(calibrations) {
            defaults.set(data, forKey: Keys.calibrations)
        }
    }

    private static func bounded(_ p: NPoint) -> NPoint? {
        guard p.x.isFinite, p.y.isFinite else { return nil }
        // Un peu de marge hors image (bord de l'écran) ; au-delà, le point n'a pas de sens.
        guard p.x > -0.25, p.x < 1.25, p.y > -0.25, p.y < 1.25 else { return nil }
        return p
    }

    private static func now() -> Double { CACurrentMediaTime() }
}
