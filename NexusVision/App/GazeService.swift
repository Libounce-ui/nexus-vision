//
//  GazeService.swift
//  Nexus Vision v0.4 → v0.5 regard (expérimental)
//
//  Service autonome observé directement par l'interface. Il pilote `GazeCameraSource` (ARKit monde + visage)
//  et transforme chaque mesure en point regardé, puis en objet regardé et en sélection.
//
//  v0.5 regard — chaîne de traitement (mode « écran ») :
//   1. observation ARKit dans le repère de l'appareil (yeux, rotation de la tête, regard brut dans la tête) ;
//   2. correction ANGULAIRE propre à l'utilisateur (GazeAngularModel, calibration 9/13 points + vérification),
//      puis géométrie exacte : intersection avec l'écran, position réelle de la caméra arrière (GazeDeviceGeometry) ;
//   3. stabilisation (GazeStabilizer : fixation = moyenne, saccade = saut immédiat, poursuite = filtre 1 €) ;
//   4. « magnétisme » (GazeMagnet) : objet suivi le plus probable dans le cercle d'incertitude ;
//   5. temporisation SUR L'OBJET (DwellSelector) ou regarder + pincer / cligner.
//  Placement guidé (distance, centrage, tête, lumière) avant la calibration et badge discret pendant l'usage.
//  Affinage implicite : un toucher ou un pincement confirmé sur un petit objet devient un échantillon (mémoire vive,
//  borné, désactivable). Mode « scène » : la direction corrigée sert à la profondeur (GazeCameraSource), puis la
//  correction « fixer un objet / le toucher » (affine v0.4) s'applique toujours.
//
//  Vie privée : aucune image, aucune mesure du visage n'est enregistrée. Seuls des coefficients et des erreurs
//  (GazeCalibrationRecord, par orientation) sont stockés, effaçables. Les échantillons restent en mémoire vive et
//  sont purgés à l'arrêt et en arrière-plan. Activation explicite, consentement, témoin visible.
//

import Foundation
import QuartzCore
import SwiftUI
import UIKit
import NexusCore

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

/// v0.5 regard — état de la calibration guidée (affiché par GazeCalibrationView, repère normalisé de cette vue).
struct GazeCalibrationUI: Equatable {
    enum Stage: Equatable {
        case placement, calibrating, validating, review, failed
    }
    var stage: Stage
    var index: Int = 0
    var count: Int = 0
    var target: NPoint?
    /// Remplissage de l'anneau (seulement quand la fixation est détectée).
    var progress: Double = 0
    /// Regard stable détecté sur la cible.
    var fixating: Bool = false
    var placement: GazePlacement = .noFace
    /// 0…1 : placement correct maintenu (le bouton « Commencer » s'allume à 1).
    var placementProgress: Double = 0
    var redoing: Bool = false
    var failureReason: String?
    var review: GazeCalibrationReview?
}

/// v0.5 regard — résultat affiché après la vérification.
struct GazeCalibrationReview: Equatable {
    struct Marker: Equatable, Identifiable {
        var id: Int
        var target: NPoint
        /// Point estimé (vérification seulement), repère normalisé de la vue de calibration.
        var estimate: NPoint?
        var errorDeg: Double?
        var missing: Bool
    }
    var calibration: [Marker]
    var validation: [Marker]
    var meanDeg: Double?
    var p95Deg: Double?
    var cvDeg: Double?
    /// Distance moyenne (m).
    var distance: Double
    var meanErrorCm: Double?
    var quality: String
    var canSave: Bool
}

@MainActor
final class GazeService: ObservableObject {

    // MARK: Publiés

    /// Mode Regard demandé (session ARKit lancée).
    @Published private(set) var isActive = false
    /// Images reçues (témoin « Suivi du regard actif »).
    @Published private(set) var isRunning = false
    @Published private(set) var state: GazeState = .off
    /// Point regardé stabilisé, repère image normalisé (haut-gauche) de l'image analysée.
    @Published private(set) var gazePoint: NPoint?
    @Published private(set) var confidence: Double = 0
    @Published private(set) var isFixating = false
    /// Piste (id d'objet de la scène) regardée, choisie par magnétisme.
    @Published private(set) var fixationTarget: Int?
    /// Boîte de cette piste (repère image).
    @Published private(set) var fixationBox: NRect?
    /// Temporisation de sélection 0…1 (anneau). En mode confirmation : 1 = prêt à pincer / cligner.
    @Published private(set) var fixationProgress: Double = 0
    @Published private(set) var needsCalibration = true
    /// « Très bonne », « Bonne », « Moyenne », « Faible », nil si non calibré.
    @Published private(set) var calibrationQuality: String?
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

    // v0.5 regard
    /// Calibration guidée en cours (placement, cibles, vérification, résultat).
    @Published private(set) var calibrationUI: GazeCalibrationUI? = nil
    /// Rayon du cercle d'incertitude (points de la vue) : ~2 chances sur 3 que le regard soit dedans.
    @Published private(set) var uncertaintyRadius: Double = 0
    /// Badge discret pendant l'usage (distance, centrage, tête, lumière).
    @Published private(set) var placementIssue: GazePlacementIssue? = nil
    /// « 1,8° ≈ 1,2 cm à 38 cm » (précision mesurée en vérification, sinon estimée).
    @Published private(set) var accuracyText: String? = nil
    /// Échantillons d'usage intégrés à la calibration de cette orientation.
    @Published private(set) var implicitSampleCount = 0
    /// Distance yeux ↔ écran (m, arrondie au cm).
    @Published private(set) var currentDistance: Double? = nil
    /// Affinage pendant l'usage (toucher / pincement confirmé → échantillon local).
    @Published var implicitRefinementEnabled: Bool {
        didSet {
            defaults.set(implicitRefinementEnabled, forKey: Keys.implicitRefine)
            if !implicitRefinementEnabled { refiners = [:] }
        }
    }
    /// 9 ou 13 cibles.
    @Published var calibrationPointCount: Int {
        didSet { defaults.set(calibrationPointCount, forKey: Keys.calibrationPoints) }
    }

    /// Diagnostic : cadence de mise à jour du visage (Hz), mesurée.
    private(set) var faceUpdateRate: Double = 0
    /// Modèle d'appareil utilisé pour la géométrie écran ↔ caméra.
    var deviceName: String { geometry.name }
    var isCalibrating: Bool { calibrationUI != nil }
    /// Précision attendue de la calibration courante (degrés), nil si non calibré.
    var accuracyDegrees: Double? { currentRecord?.accuracyDeg }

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
        /// v0.4 : ne garde plus que la correction « scène » (affine image).
        static let calibrations = "nexus.gaze.calibrations.v1"
        /// v0.5 : coefficients angulaires par orientation (GazeCalibrationStore).
        static let calibrationsV2 = "nexus.gaze.calibrations.v2"
        static let mode = "nexus.gaze.mode"
        static let selectionMode = "nexus.gaze.selectionMode"
        static let showPoint = "nexus.gaze.showPoint"
        static let implicitRefine = "nexus.gaze.implicitRefine"
        static let calibrationPoints = "nexus.gaze.calibrationPoints"
    }

    private let defaults = UserDefaults.standard
    private let dwellTime = 1.0
    private var store = GazeCalibrationStore()
    private var sceneCalibration: GazeCalibration?
    private var geometry: GazeDeviceGeometry
    private var viewSize = CGSize(width: 390, height: 844)
    /// Origine de la vue de superposition dans la fenêtre (points).
    private var overlayOrigin = CGPoint.zero
    /// Cadre de la vue de calibration dans la fenêtre (nil : même cadre que la superposition).
    private var calibrationFrame: CGRect?
    /// Origine de la fenêtre dans l'écran (Stage Manager, Split View).
    private var windowOrigin = CGPoint.zero
    private var orientation: UIInterfaceOrientation = .portrait
    private var screenOrientation: GazeScreenOrientation = .portrait

    private var stabilizer = GazeStabilizer()
    private var magnet = GazeMagnet()
    private var selector: DwellSelector
    private var blink = BlinkDetector()
    private var monitor = GazePlacementMonitor()
    private var candidates: [GazeCandidate] = []
    private var lastPublishTime: Double = 0
    private var lastDistancePublish: Double = 0
    private var lastSigmaPoints: Double = 40
    private var noiseEMA: Double = 0.6

    // Calibration guidée (mémoire vive).
    private var procedure: GazeCalibrationProcedure?
    private var placementGoodSince: Double?
    private var lastPlacementPublish: Double = 0
    /// Prochaine calibration demandée = écran même en mode scène (réglages).
    var forceScreenCalibrationOnce = false

    // Affinage implicite (mémoire vive, purgée à l'arrêt).
    private var observationWindow = GazeObservationWindow(span: 1.0)
    private var baseSamples: [GazeScreenOrientation: [GazeAngleSample]] = [:]
    private var refiners: [GazeScreenOrientation: GazeImplicitRefiner] = [:]

    // Cadence du visage.
    private var faceRateStart: Double?
    private var faceUpdates = 0
    private var lastEye: GazeVec3?

    // Correction scène (v0.4).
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
        let d = UserDefaults.standard
        hasConsent = d.bool(forKey: Keys.consent)
        mode = GazeTargetMode(rawValue: d.string(forKey: Keys.mode) ?? "") ?? .screen
        let sel = GazeSelectionMode(rawValue: d.string(forKey: Keys.selectionMode) ?? "") ?? .dwell
        selectionMode = sel
        showGazePoint = (d.object(forKey: Keys.showPoint) as? Bool) ?? true
        implicitRefinementEnabled = (d.object(forKey: Keys.implicitRefine) as? Bool) ?? true
        calibrationPointCount = d.integer(forKey: Keys.calibrationPoints) >= 13 ? 13 : 9
        selector = DwellSelector(mode: sel, dwellTime: 1.0, armTime: 0.4)
        geometry = UIDevice.current.userInterfaceIdiom == .pad ? .iPadPro11M4 : .iPhone12
        store = GazeCalibrationStore(data: d.data(forKey: Keys.calibrationsV2))
        loadSceneCalibration()

        // Fabriqué hors du MainActor : ce rappel est appelé sur la file ARKit.
        source.onMeasurement = Self.makeMeasurementHandler(owner: self)
        source.onRunningChanged = { [weak self] running in
            MainActor.assumeIsolated { self?.runningChanged(running) }
        }
        source.onError = { [weak self] message in
            MainActor.assumeIsolated { self?.failed(message) }
        }
        // Arrière-plan : arrêt immédiat, rien ne tourne caméra cachée ; mémoire vive purgée.
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        geometry = Self.detectGeometry(scene: nil, fallback: geometry)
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
        source.directionModel = currentRecord?.model
        source.start(depth: true)
        depthStatus = GazeCameraSource.supportsDepth ? "LiDAR" : "Plans estimés"
        return true
    }

    /// Arrêt immédiat : session ARKit coupée (caméras avant et arrière), état et mémoire vive purgés.
    func stop() {
        guard isActive || isRunning else {
            purgeVolatile()
            return
        }
        source.stop()
        isActive = false
        isRunning = false
        state = .off
        procedure = nil
        calibrationUI = nil
        cancelSceneCorrection()
        resetTargeting()
        purgeVolatile()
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
        viewportChanged(size, origin: overlayOrigin)
    }

    /// v0.5 regard — taille ET position (repère de la fenêtre) de la superposition.
    func viewportChanged(_ size: CGSize, origin: CGPoint) {
        guard size.width >= 1, size.height >= 1 else { return }
        viewSize = size
        overlayOrigin = origin
        refreshOrientation()
        refreshCalibrationState()
    }

    /// v0.5 regard — cadre (repère de la fenêtre) de la vue de calibration.
    func calibrationViewportChanged(_ frame: CGRect) {
        guard frame.width >= 1, frame.height >= 1 else { return }
        calibrationFrame = frame
    }

    /// Confirmation externe (pincement) en mode « regarder + confirmer ». Vrai si une sélection a eu lieu :
    /// l'appelant n'applique alors pas son propre ciblage par la main.
    @discardableResult
    func confirmSelection() -> Bool {
        guard isActive, calibrationUI == nil else { return false }
        let event = selector.confirm(at: Self.now())
        if case .select(let id) = event { noteConfirmedObject(id) }
        return apply(event)
    }

    /// La sélection a été effacée par l'utilisateur : le même objet pourra être re-sélectionné du regard.
    func selectionCleared() {
        selector.clearLastSelection()
    }

    /// v0.5 regard — toucher de l'image (repère image normalisé) : on regardait très probablement là juste avant.
    /// Devient un échantillon d'affinage si le regard était stable et plausible. Sans effet hors mode Regard.
    func noteTouchSelection(imagePoint p: NPoint) {
        guard isActive, mode == .screen, implicitRefinementEnabled, calibrationUI == nil, sceneCorrection == nil,
              p.x.isFinite, p.y.isFinite else { return }
        let view = currentMapper().viewPoint(fromNormalized: p)
        addImplicitSample(target: devicePoint(fromOverlay: view), weight: 0.5, at: Self.now())
    }

    // MARK: - Calibration

    /// Mode écran : placement guidé puis 9 (ou 13) cibles + vérification. Mode scène : correction « fixer un objet
    /// puis le toucher » si l'écran est déjà calibré (sinon calibration écran d'abord, elle corrige aussi la scène).
    func calibrate() {
        guard isActive else { return }
        resetTargeting()
        let forceScreen = forceScreenCalibrationOnce
        forceScreenCalibrationOnce = false
        if mode == .scene && currentRecord != nil && !forceScreen {
            procedure = nil
            calibrationUI = nil
            cancelSceneCorrection()
            sceneSamples = []
            startSceneRound()
            return
        }
        cancelSceneCorrection()
        procedure = nil
        placementGoodSince = nil
        calibrationUI = GazeCalibrationUI(stage: .placement)
    }

    /// Placement validé : début des cibles.
    func beginCalibrationTargets() {
        guard let ui = calibrationUI, ui.stage == .placement else { return }
        let targets = calibrationPointCount >= 13 ? GazeCalibrationProcedure.thirteenTargets
                                                  : GazeCalibrationProcedure.nineTargets
        let p = GazeCalibrationProcedure(calibrationTargets: targets)
        procedure = p
        calibrationUI = makeUI(from: p, base: ui)
    }

    func redoCalibrationPoint(_ index: Int) {
        guard var p = procedure else { return }
        p.redo(calibrationPoint: index)
        procedure = p
        refreshCalibrationUI()
    }

    func resumeMissingCalibrationPoints() {
        guard var p = procedure else { return }
        p.resumeMissing()
        procedure = p
        refreshCalibrationUI()
    }

    func restartValidation() {
        guard var p = procedure else { return }
        p.restartValidation()
        procedure = p
        refreshCalibrationUI()
    }

    func skipValidation() {
        guard var p = procedure else { return }
        p.skipValidation()
        procedure = p
        refreshCalibrationUI()
    }

    /// Tout recommencer (retour au placement).
    func restartCalibration() {
        guard calibrationUI != nil else { return }
        procedure = nil
        placementGoodSince = nil
        calibrationUI = GazeCalibrationUI(stage: .placement)
    }

    /// Enregistre la calibration (coefficients seulement) pour l'orientation courante.
    func saveCalibration() {
        guard let p = procedure,
              let record = p.record(orientation: screenOrientation, createdAt: Date().timeIntervalSince1970) else {
            notice = "Calibration non enregistrée : pas assez de points."
            return
        }
        store.set(record)
        persistStore()
        baseSamples[screenOrientation] = p.allSamples
        refiners[screenOrientation] = nil
        procedure = nil
        calibrationUI = nil
        refreshCalibrationState()
        notice = "Calibration enregistrée (\(screenOrientation.frenchLabel)) · \(accuracyText ?? "")"
        resetTargeting()
    }

    func cancelCalibration() {
        procedure = nil
        calibrationUI = nil
        cancelSceneCorrection()
    }

    /// Efface toutes les calibrations mémorisées (et les échantillons en mémoire vive).
    func resetCalibration() {
        store.removeAll()
        sceneCalibration = nil
        defaults.removeObject(forKey: Keys.calibrationsV2)
        defaults.removeObject(forKey: Keys.calibrations)
        purgeVolatile()
        refreshCalibrationState()
    }

    /// Mode scène, phase « toucher » : l'utilisateur touche l'objet qu'il fixait (point de la VUE en points).
    func registerSceneTouch(viewPoint: CGPoint) {
        guard var step = sceneCorrection, step.phase == .touch, let raw = pendingSceneRaw else { return }
        let target = currentMapper().normalized(fromViewPoint: NPoint(x: Double(viewPoint.x), y: Double(viewPoint.y)))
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
        sceneCalibration = GazeCalibration(map: fit.map, rms: fit.rms, sampleCount: sceneSamples.count,
                                           isFullAffine: fit.isFullAffine, createdAt: Date().timeIntervalSince1970)
        persistSceneCalibration()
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
            screenOrientation = Self.screenOrientation(m.orientation)
            stabilizer.reset()
            magnet.reset()
            observationWindow.removeAll()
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

        let observation = m.faceDetected ? m.observation : nil
        trackFaceRate(observation, at: t)
        let gazeObservation = newState.hasGaze ? observation : nil
        let placement = GazePlacement.evaluate(observation: observation,
                                               screenCenter: geometry.screenCenterDevice(screenOrientation),
                                               screenSize: geometry.screenSize(screenOrientation),
                                               light: m.lightIntensity, ranges: placementRanges)
        if t - lastDistancePublish >= 0.2 {
            lastDistancePublish = t
            let d = observation.map { ($0.distance * 100).rounded() / 100 }
            if currentDistance != d { currentDistance = d }
        }

        // Calibration guidée : collecte seulement, aucune sélection.
        if let ui = calibrationUI {
            let updated = calibrationStep(ui, observation: gazeObservation, placement: placement, at: t)
            if calibrationUI != nil && calibrationUI != updated { calibrationUI = updated }
            return
        }

        // Badge de placement pendant l'usage (anti-clignotement).
        let issue = monitor.update(placement, at: t)
        if placementIssue != issue { placementIssue = issue }

        // Correction scène, phase « fixer ».
        if let step = sceneCorrection, case .look = step.phase {
            collectSceneLook(m, state: newState, at: t)
            return
        }

        if mode == .screen, let o = gazeObservation { observationWindow.append(o) }

        // Point regardé (points de la vue) et facteur points / degré.
        let mapper = currentMapper()
        var viewPoint: NPoint?
        var pointsPerDegree = 1.0
        switch mode {
        case .screen:
            if let o = gazeObservation, let p = currentModel.screenPoint(o) {
                viewPoint = overlayPoint(fromDevice: p)
                pointsPerDegree = geometry.pointsPerDegree(atDistance: o.distance)
            }
        case .scene:
            if newState.hasGaze, let raw = m.sceneRaw {
                let corrected = sceneCalibration?.map.apply(raw) ?? raw
                viewPoint = mapper.viewPoint(fromNormalized: corrected)
                let ppd = m.pixelsPerDegree ?? (imageSize.width / 60)
                pointsPerDegree = max(ppd * mapper.scale, 1)
            }
        }
        if let v = viewPoint, !isPlausible(v) { viewPoint = nil }

        // Correction scène, phase « toucher » : l'utilisateur regarde l'écran pour toucher ; aucune sélection.
        if sceneCorrection != nil {
            var p: NPoint?
            if let v = viewPoint {
                p = mapper.normalized(fromViewPoint: stabilizer.update(v, unitsPerDegree: pointsPerDegree, at: t).point)
            }
            publish(point: p, fixating: false, radius: 0, observation: observation, m: m, at: t)
            return
        }

        if let v = viewPoint {
            let out = stabilizer.update(v, unitsPerDegree: pointsPerDegree, at: t)
            adaptFixationThreshold(out)
            let sigmaDeg = (pow(baseSigmaDegrees(distance: observation?.distance, hit: m.sceneHitSource), 2)
                            + pow(out.jitterDeg, 2)).squareRoot()
            let sigmaPoints = sigmaDeg * pointsPerDegree
            lastSigmaPoints = sigmaPoints
            let aim = mapper.normalized(fromViewPoint: out.point)
            let shown = mapper.displayedImageSize
            let sigma = NSize(width: sigmaPoints / max(shown.width, 1), height: sigmaPoints / max(shown.height, 1))
            let target = magnet.update(point: aim, sigma: sigma, candidates: candidates, at: t)
            var event = selector.update(target: target, at: t)
            if event == .none, voluntaryBlink { event = selector.confirm(at: t) }
            _ = apply(event, aim: aim)
            publish(point: aim, fixating: out.motion == .fixation, radius: 1.5 * sigmaPoints,
                    observation: observation, m: m, at: t)
        } else {
            // Pas de regard (visage perdu, yeux fermés) : la cible est conservée, la temporisation est figée.
            let target = magnet.update(point: nil, sigma: NSize(width: 0.05, height: 0.05), candidates: candidates, at: t)
            var event = selector.update(target: target, at: t, paused: true)
            if voluntaryBlink { event = selector.confirm(at: t) }
            _ = apply(event, aim: nil)
            publish(point: nil, fixating: false, radius: 0, observation: observation, m: m, at: t)
        }
    }

    /// Écart-type du regard (degrés) hors tremblement : précision de la calibration, ou ~4–5° sans calibration.
    private func baseSigmaDegrees(distance: Double?, hit: GazeHitSource) -> Double {
        let record = currentRecord
        // Erreur moyenne d'une loi de Rayleigh ≈ 1,25 σ.
        var s = (record?.accuracyDeg ?? 5) / 1.25
        if let r = record, let d = distance, r.meanDistance > 0 {
            let ratio = d / r.meanDistance
            if ratio < 0.75 || ratio > 1.33 { s *= 1.3 }   // loin de la distance de calibration
        }
        if mode == .scene {
            s = max(s, 1.6)
            if hit == .defaultDistance { s *= 1.3 }       // parallaxe yeux / caméra non corrigée
        }
        if placementIssue != nil { s *= 1.2 }
        return min(max(s, 0.5), 8)
    }

    /// Le seuil de fixation suit le bruit réellement mesuré (ARKit varie selon l'appareil et la lumière).
    private func adaptFixationThreshold(_ out: GazeStabilizer.Output) {
        guard out.motion != .saccade, out.jitterDeg.isFinite else { return }
        noiseEMA = noiseEMA * 0.98 + min(out.jitterDeg, 3) * 0.02
        stabilizer.fixationDeg = min(max(1.0, 1.3 * noiseEMA), 2.0)
    }

    private func isPlausible(_ v: NPoint) -> Bool {
        guard v.x.isFinite, v.y.isFinite else { return false }
        let w = Double(viewSize.width), h = Double(viewSize.height)
        return v.x > -0.25 * w && v.x < 1.25 * w && v.y > -0.25 * h && v.y < 1.25 * h
    }

    private func publish(point: NPoint?, fixating: Bool, radius: Double, observation: GazeObservation?,
                         m: GazeMeasurement, at t: Double) {
        let target = magnet.currentID
        if fixationTarget != target {
            fixationTarget = target
            fixationBox = target.flatMap { id in candidates.first(where: { $0.id == id })?.box }
        }
        // Jusqu'à 60 Hz (le point suit l'œil sans animation ajoutée).
        guard t - lastPublishTime >= 0.9 / 60.0 || point == nil else { return }
        lastPublishTime = t
        if gazePoint != point { gazePoint = point }
        if isFixating != fixating { isFixating = fixating }
        let r = (radius / 2).rounded() * 2
        if uncertaintyRadius != r { uncertaintyRadius = r }
        let progress = (selector.progress(at: t) * 20).rounded() / 20
        if fixationProgress != progress { fixationProgress = progress }
        let accuracy = mode == .screen ? currentRecord?.accuracyDeg : (sceneCalibration != nil ? 2.5 : currentRecord?.accuracyDeg)
        var c = point == nil ? 0 : GazeConfidence.estimate(
            faceDistance: observation?.distance ?? m.faceDistance, blink: (m.blinkLeft + m.blinkRight) / 2,
            calibrationRMS: accuracy.map { $0 / 50 }, worldTrackingNormal: m.worldTrackingNormal || mode == .screen)
        if placementIssue != nil { c *= 0.8 }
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

    // MARK: - Calibration guidée (main thread)

    private var placementRanges: GazePlacementRanges {
        UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone
    }

    private func calibrationStep(_ current: GazeCalibrationUI, observation: GazeObservation?,
                                 placement: GazePlacement, at t: Double) -> GazeCalibrationUI {
        var ui = current
        switch ui.stage {
        case .placement:
            if placement.isAcceptable {
                if placementGoodSince == nil { placementGoodSince = t }
            } else {
                placementGoodSince = nil
            }
            guard t - lastPlacementPublish >= 0.1 else { return ui }
            lastPlacementPublish = t
            ui.placement = Self.rounded(placement)
            ui.placementProgress = placementGoodSince.map { (min((t - $0) / 1.0, 1) * 10).rounded() / 10 } ?? 0
        case .calibrating, .validating:
            guard var p = procedure, let target = p.currentTarget else { return ui }
            _ = p.offer(observation, targetDevice: calibrationDevicePoint(target), at: t)
            procedure = p
            ui = makeUI(from: p, base: ui)
            // Pendant les cibles, seuls les problèmes changent l'affichage (pas les distances au millimètre).
            if ui.placement.issues != placement.issues { ui.placement = Self.rounded(placement) }
        case .review, .failed:
            break
        }
        return ui
    }

    private func refreshCalibrationUI() {
        guard let p = procedure, let ui = calibrationUI else { return }
        calibrationUI = makeUI(from: p, base: ui)
    }

    private func makeUI(from p: GazeCalibrationProcedure, base: GazeCalibrationUI) -> GazeCalibrationUI {
        var ui = base
        switch p.stage {
        case .calibrating: ui.stage = .calibrating
        case .validating: ui.stage = .validating
        case .review: ui.stage = .review
        case .failed: ui.stage = .failed
        }
        ui.index = p.index
        ui.count = p.stageCount
        ui.target = p.currentTarget
        ui.progress = (p.collector.progress * 20).rounded() / 20
        ui.fixating = p.collector.phase == .collecting || p.collector.phase == .done
        ui.redoing = p.isRedoing
        ui.failureReason = p.failureReason
        ui.review = p.stage == .review ? makeReview(p) : nil
        return ui
    }

    private func makeReview(_ p: GazeCalibrationProcedure) -> GazeCalibrationReview {
        let model = p.fit?.model
        let errors = p.calibrationErrorsDeg
        var calibration: [GazeCalibrationReview.Marker] = []
        for (i, target) in p.calibrationTargets.enumerated() {
            calibration.append(.init(id: i, target: target, estimate: nil,
                                     errorDeg: i < errors.count ? errors[i] : nil, missing: p.calibration[i] == nil))
        }
        var validation: [GazeCalibrationReview.Marker] = []
        for (j, target) in p.validationTargets.enumerated() {
            var estimate: NPoint?
            var error: Double?
            if let r = p.validation[j], let m = model {
                error = m.errorDegrees(r.sample)
                if let d = m.screenPoint(r.representative) { estimate = calibrationNormalized(fromDevice: d) }
            }
            validation.append(.init(id: 100 + j, target: target, estimate: estimate, errorDeg: error,
                                    missing: p.validation[j] == nil))
        }
        let v = p.validationResult
        let distance = GazeStatistics.mean(p.allSamples.map { $0.distance })
        let mean = v?.meanDeg
        return GazeCalibrationReview(
            calibration: calibration, validation: validation, meanDeg: mean, p95Deg: v?.p95Deg,
            cvDeg: p.fit?.cvErrorDeg, distance: distance,
            meanErrorCm: mean.map { GazeValidationResult.centimeters(degrees: $0, distance: distance) },
            quality: GazeCalibrationRecord.quality(forDegrees: mean ?? p.fit?.cvErrorDeg ?? 5),
            canSave: p.fit != nil)
    }

    /// Placement arrondi (évite de redessiner pour des variations au millimètre).
    private static func rounded(_ p: GazePlacement) -> GazePlacement {
        var r = p
        r.distance = p.distance.map { ($0 * 200).rounded() / 200 }
        r.offset = p.offset.map { NPoint(x: ($0.x * 50).rounded() / 50, y: ($0.y * 50).rounded() / 50) }
        r.headAngleDeg = p.headAngleDeg.map { $0.rounded() }
        r.headRollDeg = p.headRollDeg.map { $0.rounded() }
        r.light = p.light.map { ($0 / 50).rounded() * 50 }
        return r
    }

    // MARK: - Repères : appareil (m) ↔ écran ↔ fenêtre ↔ vues

    /// Point xy de D (m) → point de la vue de superposition (points).
    private func overlayPoint(fromDevice p: NPoint) -> NPoint {
        let s = geometry.screenPoint(fromDevice: p, orientation: screenOrientation)
        return NPoint(x: s.x - Double(windowOrigin.x + overlayOrigin.x), y: s.y - Double(windowOrigin.y + overlayOrigin.y))
    }

    /// Point de la vue de superposition (points) → D (m, plan de l'écran).
    private func devicePoint(fromOverlay v: NPoint) -> GazeVec3 {
        let s = NPoint(x: v.x + Double(windowOrigin.x + overlayOrigin.x), y: v.y + Double(windowOrigin.y + overlayOrigin.y))
        return geometry.devicePoint(fromScreenPoint: s, orientation: screenOrientation)
    }

    private var calibrationRect: CGRect {
        calibrationFrame ?? CGRect(origin: overlayOrigin, size: viewSize)
    }

    /// Cible de calibration (repère normalisé de la vue de calibration) → D (m).
    private func calibrationDevicePoint(_ u: NPoint) -> GazeVec3 {
        let f = calibrationRect
        let s = NPoint(x: Double(windowOrigin.x + f.minX) + u.x * Double(f.width),
                       y: Double(windowOrigin.y + f.minY) + u.y * Double(f.height))
        return geometry.devicePoint(fromScreenPoint: s, orientation: screenOrientation)
    }

    private func calibrationNormalized(fromDevice p: NPoint) -> NPoint {
        let f = calibrationRect
        let s = geometry.screenPoint(fromDevice: p, orientation: screenOrientation)
        return NPoint(x: (s.x - Double(windowOrigin.x + f.minX)) / max(Double(f.width), 1),
                      y: (s.y - Double(windowOrigin.y + f.minY)) / max(Double(f.height), 1))
    }

    private func currentMapper() -> AspectFillMapper {
        AspectFillMapper(imageSize: imageSize,
                         viewSize: NSize(width: Double(viewSize.width), height: Double(viewSize.height)))
    }

    // MARK: - Affinage implicite

    /// Pincement confirmé sur un PETIT objet : son centre devient la cible (sur un grand objet, on ne sait pas
    /// quel point était regardé → pas d'échantillon).
    private func noteConfirmedObject(_ id: Int) {
        guard mode == .screen, implicitRefinementEnabled, let box = candidates.first(where: { $0.id == id })?.box
        else { return }
        let r = currentMapper().viewRect(fromNormalized: box)
        guard max(r.width, r.height) <= max(3 * lastSigmaPoints, 60) else { return }
        addImplicitSample(target: devicePoint(fromOverlay: r.center), weight: 0.35, at: Self.now())
    }

    private func addImplicitSample(target: GazeVec3, weight: Double, at t: Double) {
        guard let obs = observationWindow.stableObservations(before: t, from: 0.5, to: 0.1) else { return }
        let samples = obs.compactMap { GazeAngleSample.make(observation: $0, target: target, weight: weight,
                                                            kind: .implicit) }
        guard samples.count >= 4, let sample = GazeAngleSample.median(samples) else { return }
        let o = screenOrientation
        var refiner = refiners[o] ?? GazeImplicitRefiner()
        let current = currentModel
        guard refiner.add(sample, current: current) else {
            refiners[o] = refiner
            return
        }
        refiners[o] = refiner
        let now = Date().timeIntervalSince1970
        if var record = store.record(for: o) {
            if let report = refiner.refit(base: baseSamples[o] ?? [], current: current) {
                record.model = report.model
                record.implicitSampleCount += 1
                record.updatedAt = now
                store.set(record)
                persistStore()
            }
        } else if refiner.samples.count >= 6, let report = GazeModelFitter.fit(refiner.samples),
                  let cv = report.cvErrorDeg, cv < 4 {
            // Jamais calibré : les sélections d'usage suffisent à créer une première correction (précision estimée).
            let record = GazeCalibrationRecord(orientation: o, model: report.model, sampleCount: report.sampleCount,
                                               cvErrorDeg: cv, validationErrorDeg: nil, validationP95Deg: nil,
                                               meanDistance: GazeStatistics.mean(refiner.samples.map { $0.distance }),
                                               implicitSampleCount: refiner.samples.count, createdAt: now)
            store.set(record)
            persistStore()
        }
        refreshCalibrationState()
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

    private var currentRecord: GazeCalibrationRecord? { store.record(for: screenOrientation) }

    private var currentModel: GazeAngularModel { currentRecord?.model ?? .identity }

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
        procedure = nil
        calibrationUI = nil
        cancelSceneCorrection()
        resetTargeting()
        purgeVolatile()
        onRunningChanged?(false)
    }

    private func resetTargeting() {
        stabilizer.reset()
        magnet.reset()
        selector.reset()
        blink.reset()
        monitor.reset()
        gazePoint = nil
        isFixating = false
        fixationTarget = nil
        fixationBox = nil
        fixationProgress = 0
        uncertaintyRadius = 0
        placementIssue = nil
    }

    /// Mémoire vive : observations récentes et échantillons (jamais écrits sur le disque).
    private func purgeVolatile() {
        observationWindow.removeAll()
        baseSamples = [:]
        refiners = [:]
        lastEye = nil
        faceRateStart = nil
        faceUpdates = 0
    }

    private func trackFaceRate(_ o: GazeObservation?, at t: Double) {
        if faceRateStart == nil { faceRateStart = t }
        if let o = o, o.eye != lastEye {
            faceUpdates += 1
            lastEye = o.eye
        }
        if let s = faceRateStart, t - s >= 2 {
            faceUpdateRate = (Double(faceUpdates) / (t - s) * 10).rounded() / 10
            faceRateStart = t
            faceUpdates = 0
        }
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

    private func activeScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    private func refreshOrientation() {
        let scene = activeScene()
        let o = scene?.interfaceOrientation ?? .portrait
        orientation = o == .unknown ? .portrait : o
        screenOrientation = Self.screenOrientation(orientation)
        source.interfaceOrientation = orientation
        if let scene = scene {
            geometry = Self.detectGeometry(scene: scene, fallback: geometry)
            if let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
                let origin = window.convert(CGPoint.zero, to: scene.screen.coordinateSpace)
                if origin.x.isFinite && origin.y.isFinite { windowOrigin = origin }
            }
        }
    }

    private func refreshCalibrationState() {
        let record = currentRecord
        source.directionModel = record?.model
        let needs = mode == .screen && record == nil
        if needsCalibration != needs { needsCalibration = needs }
        let q: String?
        if mode == .scene, let scene = sceneCalibration {
            q = scene.qualityLabel
        } else {
            q = record?.qualityLabel
        }
        if calibrationQuality != q { calibrationQuality = q }
        var text: String?
        if let r = record {
            let cm = GazeValidationResult.centimeters(degrees: r.accuracyDeg, distance: r.meanDistance)
            text = "\(Self.french(r.accuracyDeg))° ≈ \(Self.french(cm)) cm à \(Int((r.meanDistance * 100).rounded())) cm"
            if r.validationErrorDeg == nil { text = (text ?? "") + " (estimée)" }
        }
        if accuracyText != text { accuracyText = text }
        let count = record?.implicitSampleCount ?? 0
        if implicitSampleCount != count { implicitSampleCount = count }
    }

    private func persistStore() {
        if let data = store.encoded() {
            defaults.set(data, forKey: Keys.calibrationsV2)
        }
    }

    /// v0.4 : seule la correction « scène » reste dans l'ancien format ; les anciennes entrées écran sont oubliées.
    private func loadSceneCalibration() {
        guard let data = defaults.data(forKey: Keys.calibrations),
              let stored = try? JSONDecoder().decode([String: GazeCalibration].self, from: data) else { return }
        if let scene = stored[Self.sceneKey], scene.version == GazeCalibration.currentVersion, scene.map.isFinite {
            sceneCalibration = scene
        }
        if stored.keys.contains(where: { $0 != Self.sceneKey }) { persistSceneCalibration() }
    }

    private func persistSceneCalibration() {
        guard let scene = sceneCalibration else {
            defaults.removeObject(forKey: Keys.calibrations)
            return
        }
        if let data = try? JSONEncoder().encode([Self.sceneKey: scene]) {
            defaults.set(data, forKey: Keys.calibrations)
        }
    }

    private static let sceneKey = "scene"

    private static func screenOrientation(_ o: UIInterfaceOrientation) -> GazeScreenOrientation {
        switch o {
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        case .portraitUpsideDown: return .portraitUpsideDown
        default: return .portrait
        }
    }

    /// Géométrie de l'appareil : modèle exact si reconnu (identifiant ou définition de l'écran), sinon générique.
    /// La taille en POINTS suit l'écran réel (zoom d'affichage « Plus d'espace »).
    private static func detectGeometry(scene: UIWindowScene?, fallback: GazeDeviceGeometry) -> GazeDeviceGeometry {
        let id = DiagnosticsIO.machineIdentifier()
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        guard let screen = scene?.screen else {
            if id == "iPad16,3" || id == "iPad16,4" { return .iPadPro11M4 }
            if id == "iPhone13,2" { return .iPhone12 }
            return fallback
        }
        let native = screen.nativeBounds.size
        let pw = Double(min(native.width, native.height)), ph = Double(max(native.width, native.height))
        var g: GazeDeviceGeometry
        if id == "iPad16,3" || id == "iPad16,4" || (pw == 1668 && ph == 2420) {
            g = .iPadPro11M4
        } else if id == "iPhone13,2" || (pw == 1170 && ph == 2532) {
            g = .iPhone12
        } else {
            g = .generic(nativePixels: NSize(width: pw, height: ph), pixelsPerInch: isPad ? 264 : 460,
                         pointsPerPixel: 1 / Double(max(screen.nativeScale, 1)), name: isPad ? "iPad" : "iPhone")
        }
        let b = screen.bounds.size
        let bw = Double(min(b.width, b.height)), bh = Double(max(b.width, b.height))
        if bw > 0 && bh > 0 { g.portraitScreenPoints = NSize(width: bw, height: bh) }
        return g
    }

    /// Nombre à une décimale, virgule française.
    private static func french(_ x: Double) -> String {
        String(format: "%.1f", x).replacingOccurrences(of: ".", with: ",")
    }

    private static func now() -> Double { CACurrentMediaTime() }
}
