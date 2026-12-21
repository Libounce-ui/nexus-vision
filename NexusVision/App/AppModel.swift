//
//  AppModel.swift
//  Nexus Vision v0.3
//
//  Modèle central de l'application : possède la caméra, le traitement Vision, le mouvement,
//  le suivi des mains, le suivi des objets détectés (YOLOX-S → ObjectTracker), la scène nommée
//  (SceneCoordinator : vocabulaire ouvert SigLIP 2, sélection, ré-identification, contour SAM 2,
//  apprentissage), la mémoire de contexte (5 s, RAM), l'ordonnanceur de performance, le minuteur
//  et l'Assistant.
//  v0.4 (sélection) : gestes mains-libres par `SelectionGestureEngine` (NexusCore) — pincement MAINTENU
//  0,35 s et index pointé 0,8 s ; un geste sur une zone vide ne remplace plus la sélection.
//  v0.4 (modules) : `answers` (lecture de texte + IA Apple locale + questions), `gaze` (suivi du regard ARKit,
//  remplace CameraService quand il est actif), `captions` (sous-titres en direct). Un seul usage du micro à
//  la fois : dictée d'une question ↔ sous-titres. Voir docs/v04/integration.md.
//  Tout est local. Sont persistés : le consentement et les réglages (UserDefaults), les objets appris
//  (vecteurs seulement, Application Support) et les captures diagnostic demandées explicitement.
//
//  Trois sources d'images, un seul chemin de traitement (`process(_:)`) :
//   • caméra (VisionProcessor.process) ;
//   • mode photo : image fixe choisie par l'utilisateur (VisionProcessor.processStill en boucle) ;
//   • mode démo : mains, mug et bouteille synthétiques (`SyntheticHands`), sans caméra ni Vision.
//

import SwiftUI
import AVFoundation
import UIKit
import QuartzCore
import Combine
import NexusCore

// MARK: - Ligne de la console

struct ChatLine: Identifiable, Equatable {
    enum Role: Equatable { case user, assistant, system }

    let id: UUID
    let role: Role
    let text: String
    let date: Date

    init(role: Role, text: String, date: Date = Date()) {
        self.id = UUID()
        self.role = role
        self.text = text
        self.date = date
    }
}

/// Retour visuel d'un pincement (anneau qui se resserre au point de pincement).
struct PinchFeedback: Equatable {
    let id: Int
    let point: NPoint
    let found: Bool
    let date: Date
    /// v0.4 — légende courte sous l'anneau (« Rien ici · sélection gardée »), nil sinon.
    var caption: String? = nil
}

// MARK: - Porte d'entrée des images (thread-safe)

/// Compte les images caméra et dit si l'analyse est active. Lu/écrit depuis la file vidéo
/// et le main thread, protégé par un verrou.
final class FrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var analysisOn = true

    /// Appelé sur la file vidéo à chaque image. Renvoie vrai si l'image doit être analysée.
    func registerFrame() -> Bool {
        lock.lock(); defer { lock.unlock() }
        frames += 1
        return analysisOn
    }

    /// Nombre d'images reçues depuis le dernier appel (remis à zéro).
    func takeFrameCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = frames
        frames = 0
        return n
    }

    func setAnalysisEnabled(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        analysisOn = on
    }
}

/// Drapeau « occupé » thread-safe (mode photo : une seule analyse d'image fixe à la fois).
final class BusyFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false

    func tryBegin() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if busy { return false }
        busy = true
        return true
    }

    func end() {
        lock.lock(); defer { lock.unlock() }
        busy = false
    }
}

// MARK: - AppModel

@MainActor
final class AppModel: ObservableObject {

    enum Phase: Equatable { case consent, permissionDenied, running, stopped }

    // MARK: État publié (contrat ARCHITECTURE.md)

    @Published var phase: Phase = .consent
    @Published var analysisEnabled: Bool = true
    @Published var hands: [TrackedHand] = []
    @Published var tracking: TrackingState = .idle
    @Published var selectionLabels: [LabelScore] = []
    @Published var selectionTitle: String?
    @Published var pointerReticle: NPoint?
    @Published var mapperImageSize: NSize = NSize(width: 720, height: 1280)
    @Published var cameraFPS: Double = 0
    @Published var analysisFPS: Double = 0
    @Published var latencyP50: Double?
    @Published var latencyP95: Double?
    @Published var visionP50: Double?
    @Published var motionLevel: MotionLevel = .unknown
    @Published var roll: Double = 0
    @Published var pitch: Double = 0
    @Published var thermal: ProcessInfo.ThermalState = .nominal
    @Published var contextCount: Int = 0
    @Published var timerRemaining: Double?
    @Published var timerFinished: Bool = false
    @Published var transcript: [ChatLine] = []

    @Published var analysisRate: Double = 15 {
        didSet { analysisRateDidChange(oldValue: oldValue) }
    }
    @Published var showSkeleton: Bool = true {
        didSet { defaults.set(showSkeleton, forKey: Keys.skeleton) }
    }
    @Published var pinchToSelect: Bool = true {
        didSet {
            defaults.set(pinchToSelect, forKey: Keys.pinch)
            applyGestureSettings()
        }
    }
    /// v0.4 — sélection en pointant l'index (rayon + maintien 0,8 s).
    @Published var pointToSelect: Bool = true {
        didSet {
            defaults.set(pointToSelect, forKey: Keys.point)
            applyGestureSettings()
        }
    }
    @Published var speakReplies: Bool = false {
        didSet {
            defaults.set(speakReplies, forKey: Keys.voice)
            if !speakReplies { synthesizer.stopSpeaking(at: .immediate) }
        }
    }
    @Published var showDiagnostics: Bool = true {
        didSet { defaults.set(showDiagnostics, forKey: Keys.diagnostics) }
    }
    @Published var cameraPosition: CameraService.Position = .back

    // MARK: Réglages v0.2

    /// Affiche toutes les pistes d'objets détectés (boîtes fines + étiquette courte).
    @Published var showAllDetections: Bool = true {
        didSet { defaults.set(showAllDetections, forKey: Keys.showAll) }
    }
    /// Affiche les personnes détectées (jamais sélectionnables ni identifiées).
    @Published var showPeople: Bool = false {
        didSet {
            defaults.set(showPeople, forKey: Keys.showPeople)
            coordinator.showPeople = showPeople
            publishTracks()
            publishScene()
        }
    }
    /// Inverse le résultat gauche/droite des mains.
    @Published var swapHandedness: Bool = false {
        didSet {
            defaults.set(swapHandedness, forKey: Keys.swapHands)
            handEngine.swapHandedness = swapHandedness
        }
    }
    /// Détecteur d'objets YOLOX-S actif.
    @Published var detectorEnabled: Bool = true {
        didSet { detectorEnabledDidChange() }
    }
    /// Capture 1080p (défaut : iPad oui, iPhone non).
    @Published var highResolution: Bool = false {
        didSet {
            defaults.set(highResolution, forKey: Keys.highRes)
            if highResolution != oldValue { applyHighResolution() }
            gaze.source.outputLongSide = highResolution ? 1920 : 1280
        }
    }

    // MARK: État publié v0.3 (contrat « App v0.3 »)

    /// Objets de la scène, nommés (vocabulaire ouvert, objets appris ou classe détecteur).
    @Published private(set) var sceneObjects: [SceneObject] = []
    /// Sélection courante (nom précis, contour, phase de suivi).
    @Published private(set) var selection: SelectionInfo?
    /// Objet visé par la main la plus prête à pincer.
    @Published private(set) var hoveredObjectID: Int?
    /// Main la plus prête à pincer, 0…1 (pas de 0,05).
    @Published private(set) var pinchReadiness: Double = 0
    /// Point visé : milieu pouce-index de la main prête, ou point visé par le doigt pointé.
    @Published private(set) var aimPoint: NPoint?
    /// v0.4 — geste de sélection en cours (pincement maintenu, pointage : rayon, jauge, objet visé).
    @Published private(set) var gestureState: SelectionGestureState = .idle
    /// Temps par étage, niveau de charge et conseils.
    @Published private(set) var perf: PerfSnapshot = AppModel.emptyPerfSnapshot()
    /// « SigLIP 2 · 1 312 objets · SAM 2 ».
    @Published private(set) var recognitionStatus: String = "Chargement du vocabulaire…"
    /// Apprentissage en cours.
    @Published private(set) var teaching: TeachingState?
    /// Objets appris sur l'appareil.
    @Published private(set) var taughtObjects: [TaughtObjectSummary] = []
    /// Panneau Performance visible (persisté).
    @Published var showPerformance: Bool = false {
        didSet { defaults.set(showPerformance, forKey: Keys.showPerf) }
    }

    // MARK: État publié supplémentaire (utilisé par l'interface)

    /// Vrai quand la caméra tourne réellement (témoin « CAMÉRA ACTIVE »).
    @Published private(set) var cameraRunning: Bool = false
    /// Démarrage en cours (demande d'autorisation, configuration).
    @Published private(set) var isStarting: Bool = false
    /// Message d'erreur caméra éventuel (affiché sur l'écran « Caméra arrêtée »).
    @Published private(set) var cameraErrorMessage: String?
    /// Durée totale du minuteur actif (pour l'anneau de progression).
    @Published private(set) var timerDuration: Double?
    /// Sélection demandée mais pas encore segmentée.
    @Published private(set) var pendingPoint: NPoint?
    @Published private(set) var pendingRect: NRect?
    /// Dernière boîte de la sélection (dernière position connue si la cible est hors champ).
    @Published private(set) var lastTrackedBox: NRect?
    /// Identifiant de la sélection courante (nil = aucune).
    @Published private(set) var currentSelectionID: Int?
    /// Mode démo (simulation) : aucune caméra ni Vision, mains et objets synthétiques clairement signalés.
    @Published private(set) var isDemo: Bool = false
    /// Boîtes des objets simulés (dessin du fond de démo) ; nil hors démo.
    @Published private(set) var demoObjectBox: NRect?
    @Published private(set) var demoBottleBox: NRect?

    // Détection d'objets (v0.2, gardé pour compatibilité)

    /// Pistes confirmées à afficher (hors « person » sauf réglage).
    @Published private(set) var objectTracks: [ObjectTrack] = []
    /// Piste sélectionnée (nil si la sélection est hors piste ou perdue).
    @Published private(set) var selectedTrackID: Int?
    /// Contour de l'objet sélectionné, repère image normalisé, recalé sur la boîte courante.
    @Published private(set) var selectionContour: [NPoint] = []
    /// « À quoi ça sert ? » de l'objet sélectionné.
    @Published private(set) var selectionUsage: String?
    /// Catégorie française (Cuisine et vaisselle, Électronique…).
    @Published private(set) var selectionCategory: String?
    /// Origine du nom (« Vocabulaire SigLIP 2 », « Appris sur l'appareil », « Détecteur YOLOX-S », « Simulation »).
    @Published private(set) var selectionSource: String?
    /// État du détecteur, en français.
    @Published private(set) var detectorStatus: String = "—"
    /// Temps médian du détecteur (ms).
    @Published private(set) var detectorP50: Double?
    /// Anneau de pincement en cours.
    @Published private(set) var pinchFeedback: PinchFeedback?
    /// Message court et temporaire (« Aucun objet trouvé ici »).
    @Published private(set) var toastMessage: String?

    // Mode photo (v0.2)

    /// Image fixe analysée (droite) ; nil hors mode photo.
    @Published private(set) var stillImage: UIImage?

    // Capture diagnostic (v0.2)

    @Published private(set) var diagnosticCount: Int = 0
    @Published private(set) var isSavingDiagnostic: Bool = false
    /// Fichiers à partager (feuille de partage) après une capture.
    @Published var diagnosticShare: DiagnosticShare?

    // Suivi du regard (v0.4)

    /// Vrai pendant le mode Regard : l'aperçu ARKit remplace l'aperçu caméra, superposition du regard.
    @Published private(set) var gazeActive = false
    /// Feuille de consentement du suivi du regard.
    @Published var showGazeConsent = false

    var hasSelection: Bool { currentSelectionID != nil }
    var motionAvailable: Bool { motion.isAvailable || isDemo }
    var isPhotoMode: Bool { stillImage != nil }
    var detectorAvailable: Bool { vision.detectorAvailable }
    // v0.5 contour : suivi temps réel du contour, lu par l'overlay à la cadence de l'écran.
    var liveContour: LiveContourEngine { vision.liveContour }
    /// Meilleure hypothèse sur l'objet sélectionné (nom précis, usage).
    var selectionGuess: ObjectGuess? { coordinator.selectionGuess }

    /// Argument de lancement qui saute le consentement et démarre directement la démo (CI, captures).
    static let demoLaunchArgument = "-NexusDemo"
    /// `-NexusImage <chemin>` : démarre en mode photo sur cette image (CI, tests).
    static let imageLaunchArgument = "-NexusImage"
    /// Capture diagnostic automatique (4 s après le démarrage, ou 6 s après `-NexusSelectPoint`), sans partage (CI).
    static let autoDiagnosticArgument = "-NexusAutoDiagnostic"
    /// `-NexusSelectPoint x,y` : sélection simulée (toucher) au point normalisé, 3 s après le lancement (CI).
    static let selectPointArgument = "-NexusSelectPoint"

    // MARK: Modules

    let camera: CameraService
    private let vision: VisionProcessor
    private let motion: MotionService
    private let handEngine: HandTrackingEngine
    private let assistant: Assistant
    private let coordinator: SceneCoordinator
    /// v0.4 — Analyse détaillée, lecture de texte et questions (IA Apple locale). Observé par DetailSheet.
    let answers: AnswerService
    /// v0.4 — suivi du regard (ARKit monde + visage). Remplace CameraService quand il est actif.
    let gaze: GazeService
    /// v0.4 — sous-titres en direct (micro, sur l'appareil, texte en RAM seulement).
    let captions: CaptionService
    // v0.5 navigateur : fenêtres web flottantes pilotées aux mains, au toucher et au clavier (docs/v05/navigateur.md).
    let browser: BrowserController
    /// v0.5 système — coquille « OS » (applis ouvertes, accueil, sélecteur, suggestions, gestes, raccourcis).
    let system: SystemShell
    /// v0.5 voix — assistant vocal permanent (« Nexus », appui ou geste ; sur l'appareil, rien d'enregistré).
    let voiceAssistant: AssistantService
    private let objectTracker = ObjectTracker()
    /// v0.4 — pincement maintenu et pointage du doigt (NexusCore, testé).
    private let gestureEngine = SelectionGestureEngine()
    /// Horloge du suivi en mode photo (voir `objectTracker.update`).
    private var stillTrackerClock: Double = 0
    private var context = ContextBuffer(window: 5.0, capacity: 150)
    private var timerEngine = TimerEngine()
    private var latencyStats = RollingStats(capacity: 120)
    private var visionStats = RollingStats(capacity: 120)
    private var detectorStats = RollingStats(capacity: 120)
    private var frameTotalStats = RollingStats(capacity: 30)
    private var analysisMeter = RateMeter(window: 1.0)
    private var perfMonitor = PerfMonitor(window: 120)
    private var perfScheduler = PerfScheduler()
    private let gate = FrameGate()

    // MARK: Retours utilisateur

    private let synthesizer: AVSpeechSynthesizer
    private let lightHaptic: UIImpactFeedbackGenerator
    private let softHaptic: UIImpactFeedbackGenerator
    private let notifyHaptic: UINotificationFeedbackGenerator

    // MARK: État interne

    private let defaults = UserDefaults.standard
    private var isConfigured = false
    private var isCapturing = false
    private var userStopped = false
    private var resumeOnActive = false
    private var confidentIdentifier: String?
    private var thermalNoticeShown = false
    private var applyingThermalLimit = false
    private var timerFinishedAt: Double?
    private var lastMotionPublish: Double = 0
    private var lastTickTime: Double = 0
    private var fpsWindow: [(frames: Int, dt: Double)] = []
    private var tickTimer: Timer?
    private var thermalObserver: NSObjectProtocol?
    /// v0.4 — écran gardé allumé pendant les sous-titres.
    private var captionsIdleCancellable: AnyCancellable?

    // Reconnaissance (v0.3)

    private var recognitionReady = false
    private var recognitionProblem: String?
    private var recognitionTemperature: Double?
    private var lastPerfPlan: Double = 0
    private var currentLoadLevel: LoadLevel = .full
    private var lastEmbeddingKeys: [Int] = []
    private var lastEmbeddingSentAt: Double = 0

    /// Résultat d'analyse indépendant de la source (caméra, photo, démo).
    private struct FrameInput {
        var captureTime: Double
        var completedTime: Double
        var visionMilliseconds: Double
        var imageSize: NSize
        var hands: [HandPose]
        var tracking: TrackingState
        var detections: [NexusCore.Detection]
        var detectorMilliseconds: Double
        var embeddings: [EmbeddingData]
        var segmentation: SegmentationData?
        var timings: StageTimingData
    }

    private var confirmedTracks: [ObjectTrack] = []
    private var lastDetections: [NexusCore.Detection] = []
    private var lastDetectorMs: Double?
    private var pinchFeedbackCounter = 0
    private var toastToken = 0

    // MARK: État du mode photo

    private var stillCGImage: CGImage?
    private var stillTimer: Timer?
    private var lastStillAnalysis: Double = 0
    private var photoReturnPhase: Phase = .stopped
    private let stillBusy = BusyFlag()
    private let stillQueue = DispatchQueue(label: "nexus.vision.still", qos: .userInitiated)

    // MARK: État de la capture diagnostic

    private struct PendingDiagnostic {
        let id: Int
        let baseName: String
        var report: DiagnosticReport
        let share: Bool
    }

    private var pendingDiagnostic: PendingDiagnostic?
    private var diagnosticCounter = 0

    // MARK: État du mode démo

    private struct DemoSegmentationRequest {
        let id: Int
        let box: NRect?
        let point: NPoint?
        let due: Double
    }

    private var demoScene = SyntheticHands()
    private var demoTimer: Timer?
    private var demoStartTime: Double = 0
    private var lastDemoAnalysis: Double = 0
    private var demoAutoSelectPending = false
    private var demoSegmentationRequests: [DemoSegmentationRequest] = []
    private var nextDemoSegmentationID = 0
    private var demoFrameCounter = 0
    private var viewportSize: CGSize = .zero
    private static let defaultImageSize = NSize(width: 720, height: 1280)

    private enum Keys {
        static let consent = "nexus.consentAccepted.v1"
        static let rate = "nexus.analysisRate"
        static let skeleton = "nexus.showSkeleton"
        static let pinch = "nexus.pinchToSelect"
        static let point = "nexus.pointToSelect"
        static let voice = "nexus.speakReplies"
        static let diagnostics = "nexus.showDiagnostics"
        static let showAll = "nexus.showAllDetections"
        static let showPeople = "nexus.showPeople"
        static let swapHands = "nexus.swapHandedness"
        static let detector = "nexus.detectorEnabled"
        static let highRes = "nexus.highResolution"
        static let showPerf = "nexus.showPerformance"
    }

    private static let maxTranscript = 60
    /// Classe exclue de toute sélection.
    private static let personLabel = "person"

    // MARK: - Initialisation

    init() {
        camera = CameraService()
        vision = VisionProcessor()
        motion = MotionService()
        handEngine = HandTrackingEngine()
        assistant = Assistant()
        coordinator = SceneCoordinator()
        answers = AnswerService()
        gaze = GazeService()
        captions = CaptionService()
        browser = BrowserController() // v0.5 navigateur
        system = SystemShell()   // v0.5 système
        voiceAssistant = AssistantService()   // v0.5 voix
        synthesizer = AVSpeechSynthesizer()
        lightHaptic = UIImpactFeedbackGenerator(style: .light)
        softHaptic = UIImpactFeedbackGenerator(style: .soft)
        notifyHaptic = UINotificationFeedbackGenerator()

        // Réglages mémorisés (les observateurs didSet ne sont pas appelés dans init).
        let d = UserDefaults.standard
        let storedRate = d.double(forKey: Keys.rate)
        analysisRate = [10.0, 15.0, 30.0].contains(storedRate) ? storedRate : 15
        showSkeleton = (d.object(forKey: Keys.skeleton) as? Bool) ?? true
        pinchToSelect = (d.object(forKey: Keys.pinch) as? Bool) ?? true
        pointToSelect = (d.object(forKey: Keys.point) as? Bool) ?? true
        speakReplies = (d.object(forKey: Keys.voice) as? Bool) ?? false
        showDiagnostics = (d.object(forKey: Keys.diagnostics) as? Bool) ?? true
        showAllDetections = (d.object(forKey: Keys.showAll) as? Bool) ?? true
        showPeople = (d.object(forKey: Keys.showPeople) as? Bool) ?? false
        swapHandedness = (d.object(forKey: Keys.swapHands) as? Bool) ?? false
        detectorEnabled = (d.object(forKey: Keys.detector) as? Bool) ?? true
        showPerformance = (d.object(forKey: Keys.showPerf) as? Bool) ?? false
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        highResolution = (d.object(forKey: Keys.highRes) as? Bool) ?? isPad
        phase = d.bool(forKey: Keys.consent) ? .stopped : .consent
        transcript = [ChatLine(role: .assistant, text: Assistant.greeting)]

        // Branchements : caméra → Vision directement sur la file vidéo (sans passer par le main).
        vision.analysisRate = analysisRate
        vision.handsEnabled = true
        // v0.2 : la latéralité vient de HandTrackingEngine (géométrie + position), plus de Vision.
        vision.mirrorsChirality = false
        vision.detectorEnabled = detectorEnabled
        camera.highResolution = highResolution
        handEngine.handView = .egocentric
        handEngine.swapHandedness = swapHandedness
        applyGestureSettings()
        camera.onFrame = Self.makeFrameHandler(vision: vision, gate: gate)
        vision.onResult = Self.makeResultHandler(owner: self)
        vision.onImageSize = Self.makeImageSizeHandler(owner: self)
        // v0.4 : en mode Regard, ARKit réinjecte ses images dans le MÊME gestionnaire (FrameGate + VisionProcessor).
        gaze.source.onFrame = camera.onFrame
        gaze.source.outputLongSide = highResolution ? 1920 : 1280
        gaze.onSelect = { [weak self] point, trackID in
            self?.selectGazeTarget(point: point, trackID: trackID)
        }
        gaze.onRunningChanged = { [weak self] running in
            self?.gazeRunningChanged(running)
        }

        // Scène : les demandes de segmentation et de suivi Vision passent par le modèle (démo comprise).
        coordinator.showPeople = showPeople
        coordinator.requestSegmentation = { [weak self] box, positives, negatives in
            self?.performSegmentationRequest(box: box, positives: positives, negatives: negatives) ?? -1
        }
        coordinator.startVisionTracking = { [weak self] box in
            guard let self = self, !self.isDemo else { return nil }
            return self.vision.select(.rect(box))
        }
        coordinator.stopVisionTracking = { [weak self] in
            guard let self = self, !self.isDemo else { return }
            self.vision.clearSelection()
        }
        coordinator.live = vision.liveContour   // v0.5 contour

        // v0.4 — lecture de texte (OCR) et voix pour l'analyse détaillée.
        answers.textSource = { [weak self] box, completion in
            guard let self = self else { return }
            guard !self.isDemo else {
                completion(.failed("Mode démo : pas d'image réelle à lire."))
                return
            }
            // Caméra avant : image en miroir → le texte est remis à l'endroit avant lecture.
            let mirrored = !self.isPhotoMode && !self.gazeActive && self.cameraPosition == .front
            self.vision.requestTextRecognition(box: box, mirrored: mirrored, completion: completion)
        }
        answers.speak = { [weak self] text in self?.speak(text) }
        answers.stopSpeaking = { [weak self] in self?.synthesizer.stopSpeaking(at: .immediate) }

        // v0.5 voix — micro partagé (AudioHub) : sous-titres, dictée et assistant écoutent en même temps
        // (remplace la pause mutuelle de la v0.4). Image de la caméra pour l'IA locale, si elle sait la lire.
        voiceAssistant.imageProvider = { [weak self] completion in
            guard let self, !self.isDemo, !self.isPhotoMode else {
                completion(nil)
                return
            }
            self.vision.requestSnapshot(completion)
        }
        connectVoice()
        // Résumé de réunion par l'IA locale (bouton « Résumer » du panneau des sous-titres).
        captions.summarize = { [weak self] text in
            await self?.answers.summarizeTranscript(text)
        }

        // Ces rappels arrivent déjà sur le main thread.
        camera.onRunningChanged = { [weak self] running in
            MainActor.assumeIsolated { _ = self?.cameraRunningChanged(running) }
        }
        camera.onPositionChanged = { [weak self] position in
            MainActor.assumeIsolated { _ = self?.cameraPositionChanged(position) }
        }
        motion.onSample = { [weak self] sample in
            MainActor.assumeIsolated { _ = self?.handleMotion(sample) }
        }

        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.updateThermal() }
        }

        // Rafraîchissement des métriques, de la mémoire et du minuteur à 4 Hz.
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
        lastTickTime = Self.now()

        updateThermal()
        diagnosticCount = DiagnosticsIO.captureCount()
        detectorStatus = vision.detectorStatus

        // Vocabulaire ouvert et objets appris : chargés hors du main thread.
        DispatchQueue.global(qos: .userInitiated).async(execute: Self.makeRecognitionJob(owner: self))

        let args = ProcessInfo.processInfo.arguments
        let selectPoint = Self.launchSelectPoint(arguments: args)
        if let image = Self.launchImage(arguments: args) {
            // Image demandée au lancement : pas de caméra, donc pas de consentement (non mémorisé).
            analyzePhoto(image)
        } else if args.contains(Self.demoLaunchArgument) || args.contains(CaptionService.demoLaunchArgument) {
            // Démo demandée au lancement : pas de caméra, donc pas de consentement (non mémorisé).
            startDemo()
        } else if phase == .stopped {
            // Consentement déjà donné : on démarre directement.
            start()
        }
        // Sous-titres simulés (CI, `-NexusCaptionsDemo`) : impliquent la démo caméra pour que le HUD soit visible.
        if args.contains(CaptionService.demoLaunchArgument) {
            captions.startDemo()
        }
        // v0.5 système : branchement de la coquille (après les modules et les arguments de lancement).
        system.attach(self, arguments: args)

        // Écran gardé allumé tant que les sous-titres écoutent (publié sur le main thread par un service @MainActor).
        captionsIdleCancellable = captions.$isListening
            .removeDuplicates()
            .sink { [weak self] listening in
                // `@Published` émet AVANT l'affectation : on passe la nouvelle valeur.
                MainActor.assumeIsolated { _ = self?.refreshIdleTimer(captionsListening: listening) }
            }

        if let point = selectPoint {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                MainActor.assumeIsolated { _ = self?.performLaunchSelection(at: point) }
            }
        }
        if args.contains(Self.autoDiagnosticArgument) {
            // Avec une sélection simulée : capture 6 s après elle (nom précis et contour calculés).
            // Simulateur CI sans Neural Engine : SigLIP ~0,9 s, SAM 2 ~3 s par appel → délais larges.
            let delay: Double = selectPoint != nil ? 30 : 16
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated { _ = self?.captureDiagnostic(share: false) }
            }
        }
    }

    /// Image passée par `-NexusImage <chemin>` (chemin absolu, ou relatif à Documents puis au bundle).
    private static func launchImage(arguments args: [String]) -> UIImage? {
        guard let index = args.firstIndex(of: imageLaunchArgument), index + 1 < args.count else { return nil }
        let path = args[index + 1]
        if let image = UIImage(contentsOfFile: path) { return image }
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let url = docs.appendingPathComponent(path)
            if let image = UIImage(contentsOfFile: url.path) { return image }
        }
        if let url = Bundle.main.resourceURL?.appendingPathComponent(path),
           let image = UIImage(contentsOfFile: url.path) {
            return image
        }
        return nil
    }

    /// Point passé par `-NexusSelectPoint x,y` (normalisé, haut-gauche).
    private static func launchSelectPoint(arguments args: [String]) -> NPoint? {
        guard let index = args.firstIndex(of: selectPointArgument), index + 1 < args.count else { return nil }
        let parts = args[index + 1].split(separator: ",").compactMap { part -> Double? in
            Double(part.trimmingCharacters(in: .whitespaces))
        }
        guard parts.count == 2, parts[0].isFinite, parts[1].isFinite else { return nil }
        return NPoint(x: min(max(parts[0], 0), 1), y: min(max(parts[1], 0), 1))
    }

    private func performLaunchSelection(at point: NPoint) {
        guard phase == .running, isCapturing else { return }
        appendLine(.system, "Sélection simulée (CI) au point \(String(format: "%.2f", point.x)), \(String(format: "%.2f", point.y)).")
        selectAt(normalized: point)
    }

    nonisolated static func emptyPerfSnapshot() -> PerfSnapshot {
        PerfMonitor(window: 1).snapshot(level: .full)
    }

    // MARK: Fabriques de rappels (hors acteur principal : appelés sur d'autres files)

    nonisolated private static func makeFrameHandler(vision: VisionProcessor, gate: FrameGate) -> (CMSampleBuffer) -> Void {
        return { buffer in
            // File vidéo : on compte l'image et on l'envoie à Vision si l'analyse est active.
            if gate.registerFrame() {
                vision.process(buffer)
            }
        }
    }

    nonisolated private static func makeResultHandler(owner: AppModel) -> (FrameResult) -> Void {
        return { [weak owner] result in
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated { _ = owner?.handle(result) }
            }
        }
    }

    nonisolated private static func makeImageSizeHandler(owner: AppModel) -> (NSize) -> Void {
        return { [weak owner] size in
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated { _ = owner?.updateImageSize(size) }
            }
        }
    }

    /// Chargement du vocabulaire et des objets appris (file de fond), résultat renvoyé sur le main thread.
    nonisolated private static func makeRecognitionJob(owner: AppModel) -> @Sendable () -> Void {
        return { [weak owner] in
            let assets = RecognitionService.loadAll()
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated { _ = owner?.recognitionLoaded(assets) }
            }
        }
    }

    /// Analyse d'une image fixe sur une file de fond (jamais sur le main thread).
    nonisolated private static func makeStillJob(vision: VisionProcessor, image: CGImage, busy: BusyFlag) -> @Sendable () -> Void {
        return {
            vision.processStill(image, time: CACurrentMediaTime())
            busy.end()
        }
    }

    nonisolated private static func makeSnapshotHandler(owner: AppModel, id: Int) -> (CGImage?) -> Void {
        return { [weak owner] image in
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated { _ = owner?.finishDiagnostic(id: id, image: image) }
            }
        }
    }

    nonisolated private static func writeDiagnosticInBackground(report: DiagnosticReport, image: CGImage?,
                                                                baseName: String, share: Bool, owner: AppModel) {
        DispatchQueue.global(qos: .utility).async { [weak owner] in
            var jpeg: Data?
            if let image = image {
                jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.85)
            }
            var urls: [URL] = []
            var errorText: String?
            do {
                urls = try DiagnosticsIO.write(report: report, jpeg: jpeg, baseName: baseName)
            } catch {
                errorText = error.localizedDescription
            }
            let finalURLs = urls
            let finalError = errorText
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated {
                    _ = owner?.diagnosticWritten(urls: finalURLs, error: finalError, baseName: baseName, share: share)
                }
            }
        }
    }

    /// Horloge monotone (même base que le PTS des images et Core Motion).
    nonisolated static func now() -> Double { CACurrentMediaTime() }

    // MARK: - Consentement et démarrage

    func acceptConsent() {
        defaults.set(true, forKey: Keys.consent)
        start()
    }

    /// Démarre (ou relance) la caméra après vérification de l'autorisation.
    func start() {
        guard !isStarting else { return }
        if isDemo {
            leaveDemo()
            phase = .stopped
        }
        if isPhotoMode {
            leavePhoto()
            phase = .stopped
        }
        isStarting = true
        cameraErrorMessage = nil
        if phase == .consent { phase = .stopped }
        Task { [weak self] in
            await self?.startAsync()
        }
    }

    private func startAsync() async {
        defer { isStarting = false }
        var state = CameraService.authorizationState()
        if state == .notDetermined {
            let granted = await CameraService.requestAccess()
            state = granted ? .authorized : .denied
        }
        // La démo ou le mode photo ont pu être lancés pendant la demande d'autorisation : on n'y touche pas.
        guard !isDemo, !isPhotoMode else { return }
        guard state == .authorized else {
            phase = .permissionDenied
            return
        }
        userStopped = false
        startCapture()
    }

    private func startCapture() {
        guard !isDemo, !isPhotoMode else { return }
        camera.highResolution = highResolution
        if !isConfigured {
            do {
                try camera.configure(position: cameraPosition)
                isConfigured = true
            } catch {
                cameraErrorMessage = "Impossible de démarrer la caméra : \(error.localizedDescription)"
                phase = .stopped
                return
            }
        }
        resetPerception()
        vision.mirrorsChirality = false
        applyHandView()
        gate.setAnalysisEnabled(analysisEnabled)
        _ = gate.takeFrameCount()
        fpsWindow.removeAll()
        lastTickTime = Self.now()
        isCapturing = true
        camera.start()
        motion.start()
        phase = .running
    }

    /// Arrêt immédiat demandé par l'utilisateur : caméra coupée, mémoire purgée.
    /// En démo ou en mode photo : quitte le mode (même effet : boucle coupée, mémoire purgée).
    func stop() {
        userStopped = true
        resumeOnActive = false
        haltCapture()
        if isDemo || isPhotoMode {
            // Sous-titres simulés : terminés avec la démo (les vrais sous-titres restent indépendants de la caméra).
            if isDemo && captions.isSimulation { captions.stop() }
            let wasDemo = isDemo
            if isDemo { leaveDemo() }
            if isPhotoMode { leavePhoto() }
            appendLine(.system, wasDemo ? "Mode démo terminé." : "Mode photo terminé.")
            // Lancé par argument sans consentement : on repasse par l'écran de consentement.
            if !defaults.bool(forKey: Keys.consent) {
                phase = .consent
                return
            }
        }
        phase = .stopped
    }

    /// Coupe la capture et efface tout l'état de perception (sans changer la phase).
    private func haltCapture() {
        isCapturing = false
        demoTimer?.invalidate()
        demoTimer = nil
        stillTimer?.invalidate()
        stillTimer = nil
        demoObjectBox = nil
        demoBottleBox = nil
        camera.stop()
        // v0.4 : le mode Regard s'arrête avec la capture (caméras avant et arrière coupées).
        gaze.stop()
        gazeActive = false
        motion.stop()
        resetPerception()
        context.purge()
        contextCount = 0
        cameraFPS = 0
        analysisFPS = 0
        cameraRunning = false
        UIApplication.shared.isIdleTimerDisabled = captions.isListening
    }

    private func resetPerception() {
        vision.reset()
        handEngine.reset()
        objectTracker.reset()
        coordinator.reset()
        confirmedTracks = []
        lastDetections = []
        lastDetectorMs = nil
        if !objectTracks.isEmpty { objectTracks = [] }
        hands = []
        pointerReticle = nil
        gestureEngine.reset()
        setIfChanged(\.gestureState, .idle)
        lastEmbeddingKeys = []
        lastEmbeddingSentAt = 0
        demoSegmentationRequests = []
        setIfChanged(\.hoveredObjectID, nil)
        setIfChanged(\.pinchReadiness, 0)
        setIfChanged(\.aimPoint, nil)
        publishScene()
        publishSelection()
        analysisMeter.reset()
        latencyStats.reset()
        visionStats.reset()
        detectorStats.reset()
        frameTotalStats.reset()
        perfMonitor = PerfMonitor(window: 120)
        perfScheduler = PerfScheduler()
        latencyP50 = nil
        latencyP95 = nil
        visionP50 = nil
        detectorP50 = nil
        pinchFeedback = nil
    }

    /// Vue des mains pour la latéralité : caméra avant = image miroir ; arrière, photo, démo = égocentrique.
    private func applyHandView() {
        let mirrored = !isDemo && !isPhotoMode && cameraPosition == .front
        handEngine.handView = mirrored ? .mirroredFacing : .egocentric
    }

    // MARK: - Commandes de l'interface

    func toggleAnalysis() {
        setAnalysis(!analysisEnabled)
    }

    private func setAnalysis(_ on: Bool) {
        guard on != analysisEnabled else { return }
        analysisEnabled = on
        gate.setAnalysisEnabled(on)
        if !on {
            handEngine.reset()
            hands = []
            pointerReticle = nil
            analysisFPS = 0
            gestureEngine.reset()
            setIfChanged(\.gestureState, .idle)
            setIfChanged(\.pinchReadiness, 0)
            setIfChanged(\.aimPoint, nil)
            setIfChanged(\.hoveredObjectID, nil)
        }
        lightHaptic.impactOccurred()
    }

    func switchCamera() {
        guard !isDemo else {
            appendLine(.system, "Mode démo : aucune caméra à changer.")
            return
        }
        guard !isPhotoMode else {
            appendLine(.system, "Mode photo : aucune caméra à changer.")
            return
        }
        guard !gazeActive else {
            appendLine(.system, "Mode Regard : la caméra arrière est utilisée. Arrêtez le suivi du regard pour changer de caméra.")
            return
        }
        if isConfigured {
            camera.switchCamera()
        }
        cameraPosition = (cameraPosition == .back) ? .front : .back
        vision.mirrorsChirality = false
        applyHandView()
        // Le repère change : on oublie mains, objets et sélection.
        resetPerception()
        lightHaptic.impactOccurred()
    }

    /// Toucher : l'objet sous le doigt (piste du détecteur), sinon segmentation sous le point.
    func selectAt(normalized p: NPoint) {
        guard phase == .running, isCapturing else { return }
        guard analysisEnabled else {
            appendLine(.system, "Analyse en pause — reprenez-la pour sélectionner un objet.")
            return
        }
        let point = SceneGeometry.clamp(p)
        let outcome = coordinator.select(point: point, hands: [], negatives: [], radius: 0.03, now: Self.now())
        if outcome == .track { lightHaptic.impactOccurred() }
        publishSelection()
        publishScene()
    }

    /// Encadrement : la piste qui correspond au rectangle, sinon segmentation dans le rectangle.
    func selectRect(normalized r: NRect) {
        guard phase == .running, isCapturing else { return }
        let box = r.clampedToUnit()
        guard box.width >= 0.02, box.height >= 0.02 else {
            selectAt(normalized: r.center)
            return
        }
        guard analysisEnabled else {
            appendLine(.system, "Analyse en pause — reprenez-la pour sélectionner un objet.")
            return
        }
        let outcome = coordinator.select(rect: box, now: Self.now())
        if outcome == .track { lightHaptic.impactOccurred() }
        publishSelection()
        publishScene()
    }

    func clearSelection() {
        coordinator.clearSelection()
        // Le même objet pourra être re-sélectionné du regard.
        gaze.selectionCleared()
        publishSelection()
        publishScene()
    }

    // MARK: - v0.4 Suivi du regard

    /// Bouton « œil » : active / arrête le mode Regard. Consentement au premier lancement.
    func toggleGazeMode() {
        if gaze.isActive || gazeActive {
            stopGazeMode()
            return
        }
        guard GazeService.isSupported else {
            appendLine(.system, "Suivi du regard impossible sur cet appareil (caméra TrueDepth et suivi simultané requis).")
            showToast("Suivi du regard non pris en charge")
            return
        }
        guard !isDemo, !isPhotoMode, phase == .running, isCapturing else {
            appendLine(.system, "Lancez d'abord la caméra pour suivre le regard.")
            showToast("Lancez d'abord la caméra")
            return
        }
        guard gaze.hasConsent else {
            showGazeConsent = true
            return
        }
        startGazeMode()
    }

    /// Depuis les réglages : la feuille de consentement est portée par l'écran principal → après fermeture.
    func toggleGazeModeAfterDismiss() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            MainActor.assumeIsolated { _ = self?.toggleGazeMode() }
        }
    }

    /// Calibration demandée depuis les réglages : lancée une fois la feuille fermée (cibles plein écran).
    func calibrateGazeAfterDismiss() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            MainActor.assumeIsolated { _ = self?.gaze.calibrate() }
        }
    }

    /// Consentement accepté dans GazeConsentSheet.
    func acceptGazeConsent() {
        gaze.giveConsent()
        showGazeConsent = false
        startGazeMode()
    }

    /// Retire l'autorisation (réglages) : arrêt du mode Regard, calibrations effacées.
    func revokeGazeConsent() {
        stopGazeMode()
        gaze.revokeConsent()
    }

    private func startGazeMode() {
        guard !gaze.isActive, !isDemo, !isPhotoMode, phase == .running, isCapturing else { return }
        // Une seule session peut tenir la caméra arrière : AVFoundation s'arrête, ARKit prend le relais.
        camera.stop()
        if cameraPosition == .front {
            if isConfigured { camera.switchCamera() }
            cameraPosition = .back
        }
        vision.mirrorsChirality = false
        resetPerception()
        applyHandView()                                    // caméra arrière → vue égocentrique
        gaze.source.onFrame = camera.onFrame
        gaze.source.outputLongSide = highResolution ? 1920 : 1280
        if gaze.start() {
            gazeActive = true
            appendLine(.system, "Suivi du regard activé : caméra avant (votre visage) + caméra arrière, tout reste sur l'appareil.")
        } else {
            camera.start()
            if let message = gaze.errorMessage { appendLine(.system, message) }
        }
    }

    private func stopGazeMode() {
        guard gaze.isActive || gazeActive else { return }
        gaze.stop()
        gazeActive = false
        resetPerception()
        if phase == .running && isCapturing && !isDemo && !isPhotoMode {
            camera.start()
        }
        appendLine(.system, "Suivi du regard arrêté.")
    }

    /// Images ARKit reçues ou non. Échec ARKit (erreur, refus) pendant la capture : retour à la caméra classique.
    private func gazeRunningChanged(_ running: Bool) {
        cameraRunningChanged(running)
        if !running && !gaze.isActive && gazeActive {
            gazeActive = false
            if phase == .running && isCapturing && UIApplication.shared.applicationState != .background {
                resetPerception()
                camera.start()
                if let message = gaze.errorMessage { appendLine(.system, message) }
            }
        }
    }

    /// Sélection par le regard : la piste regardée (repli : l'objet sous le point regardé).
    private func selectGazeTarget(point: NPoint, trackID: Int) {
        guard phase == .running, isCapturing, analysisEnabled else { return }
        let target = SceneGeometry.clamp(point)
        let outcome = coordinator.select(trackID: trackID, point: target, negatives: [], now: Self.now())
        if outcome == .track {
            lightHaptic.impactOccurred()
            showPinchFeedback(at: target, found: true)
            publishSelection()
            publishScene()
        } else {
            selectAt(normalized: target)
        }
    }

    /// Envoie une demande texte à l'Assistant et exécute l'effet renvoyé.
    func send(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        appendLine(.user, trimmed)

        let t = Self.now()
        var selectionContext: SelectionContext?
        if let sel = coordinator.selection {
            let labels = coordinator.selectionRanked.map { LabelScore(identifier: $0.id, confidence: $0.score) }
            selectionContext = SelectionContext(selectionID: sel.id, labels: labels, isTracking: !sel.isSearching,
                                                guess: coordinator.selectionGuess)
        }
        context.expire(now: t)
        let scene = SceneSummary(handCount: hands.count,
                                 gestures: hands.map { $0.gesture },
                                 motion: motionLevel,
                                 contextCount: context.count)
        let reply = assistant.handle(trimmed, selection: selectionContext, timer: timerEngine, scene: scene, now: t)
        appendLine(.assistant, reply.text)
        perform(reply.effect, now: t)
        if speakReplies { speak(reply.text) }
    }

    /// Annule le minuteur depuis le widget (sans passer par l'Assistant).
    func cancelTimerFromWidget() {
        guard timerEngine.active != nil else { return }
        timerEngine.cancel()
        assistant.reset()
        timerRemaining = nil
        timerDuration = nil
        appendLine(.system, "Minuteur annulé.")
    }

    /// Masque la bannière « minuteur terminé ».
    func dismissTimerFinished() {
        timerFinished = false
        timerFinishedAt = nil
    }

    func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    /// Message court affiché ~2 s au centre du HUD.
    func showToast(_ text: String) {
        toastToken += 1
        let token = toastToken
        toastMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            MainActor.assumeIsolated { _ = self?.hideToast(token: token) }
        }
    }

    private func hideToast(token: Int) {
        if token == toastToken { toastMessage = nil }
    }

    // MARK: - Apprentissage sur l'appareil (v0.3)

    /// Apprend l'objet sélectionné sous ce nom : l'utilisateur le tourne lentement (≈ 12 vues).
    func startTeaching(name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch coordinator.startTeaching(name: clean, now: Self.now()) {
        case .started:
            lightHaptic.impactOccurred()
            appendLine(.system, "Apprentissage de « \(clean) » : tournez lentement l'objet devant la caméra.")
        case .refused(let message):
            showToast(message)
            appendLine(.system, message)
        case .learned(let learned):
            showToast("« \(learned) » appris")
            taughtDidChange()
        }
        publishScene()
        publishSelection()
    }

    func cancelTeaching() {
        guard coordinator.teachingState != nil else { return }
        coordinator.cancelTeaching()
        appendLine(.system, "Apprentissage annulé.")
        publishScene()
    }

    /// « Ce n'est pas ça » : apprend immédiatement ce nom pour l'objet sélectionné, puis affine.
    func correctSelection(name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch coordinator.correctSelection(name: clean, now: Self.now()) {
        case .learned(let learned):
            notifyHaptic.notificationOccurred(.success)
            showToast("Corrigé : « \(learned) »")
            appendLine(.system, "Corrigé : cet objet s'appelle « \(learned) » (appris sur l'appareil, vecteurs seulement).")
            taughtDidChange()
        case .started:
            lightHaptic.impactOccurred()
            appendLine(.system, "Apprentissage de « \(clean) » : tournez lentement l'objet devant la caméra.")
        case .refused(let message):
            showToast(message)
            appendLine(.system, message)
        }
        publishScene()
        publishSelection()
    }

    func deleteTaughtObject(id: String) {
        let name = coordinator.taughtStore.objects.first { $0.id == id }?.name
        coordinator.deleteTaught(id: id)
        taughtDidChange()
        if let n = name { appendLine(.system, "Objet appris supprimé : « \(n) ».") }
        publishScene()
        publishSelection()
    }

    func deleteAllTaughtObjects() {
        let count = coordinator.taughtStore.objects.count
        coordinator.deleteAllTaught()
        taughtDidChange()
        appendLine(.system, count > 0 ? "Objets appris supprimés (\(count))." : "Aucun objet appris à supprimer.")
        publishScene()
        publishSelection()
    }

    private func taughtDidChange() {
        RecognitionService.saveInBackground(coordinator.taughtStore)
        setIfChanged(\.taughtObjects, coordinator.taughtSummaries)
        setIfChanged(\.recognitionStatus, computeRecognitionStatus())
    }

    private func recognitionLoaded(_ assets: RecognitionAssets) {
        recognitionReady = true
        recognitionProblem = assets.problem
        recognitionTemperature = assets.classifier != nil ? assets.temperature : nil
        coordinator.setRecognition(vocabulary: assets.vocabulary, classifier: assets.classifier)
        coordinator.installLoadedTaught(assets.taught)
        setIfChanged(\.taughtObjects, coordinator.taughtSummaries)
        setIfChanged(\.recognitionStatus, computeRecognitionStatus())
        if let problem = assets.problem, !isDemo {
            appendLine(.system, problem + ".")
        }
        publishScene()
        publishSelection()
    }

    private func computeRecognitionStatus() -> String {
        if isDemo { return "Simulation · noms synthétiques" }
        guard recognitionReady else { return "Chargement du vocabulaire…" }
        var parts: [String] = []
        if coordinator.hasClassifier {
            parts.append(vision.embedderAvailable ? "SigLIP 2" : "SigLIP absent")
            parts.append("\(RecognitionService.frenchCount(coordinator.vocabularyCount)) objets")
        } else {
            parts.append(recognitionProblem ?? "Détecteur seul")
        }
        parts.append(vision.segmenterAvailable ? "SAM 2" : "contour Vision")
        let taught = coordinator.taughtStore.objects.count
        if taught > 0 { parts.append("\(taught) appris") }
        return parts.joined(separator: " · ")
    }

    // MARK: - Cycle de vie de la scène

    func scenePhaseChanged(_ newPhase: ScenePhase) {
        switch newPhase {
        case .background:
            enterBackground()
        case .active:
            becomeActive()
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    private func enterBackground() {
        resumeOnActive = (phase == .running) && !userStopped
        if phase == .running {
            haltCapture()
        }
        // Mémoire de contexte toujours purgée en arrière-plan.
        context.purge()
        contextCount = 0
        synthesizer.stopSpeaking(at: .immediate)
        // Sous-titres : micro coupé et texte effacé (rien ne survit hors de l'écran). Le regard et l'analyse
        // détaillée se purgent eux-mêmes (notification d'arrière-plan) ; `haltCapture` arrête aussi le regard.
        captions.purgeForBackground()
    }

    private func becomeActive() {
        switch phase {
        case .permissionDenied:
            // L'utilisateur revient peut-être des Réglages.
            if CameraService.authorizationState() == .authorized {
                start()
            }
        case .running:
            if resumeOnActive && !isCapturing {
                resumeOnActive = false
                if isDemo {
                    startDemoLoop()
                } else if isPhotoMode {
                    startStillLoop()
                } else {
                    startCapture()
                }
            }
        case .consent, .stopped:
            break
        }
        updateThermal()
        tick()
    }

    // MARK: - Résultats (main thread)

    private func handle(_ r: FrameResult) {
        var embeddings: [EmbeddingData] = []
        embeddings.reserveCapacity(r.embeddings.count)
        for e in r.embeddings {
            embeddings.append(EmbeddingData(key: e.key, box: e.box, vector: e.vector))
        }
        var segmentation: SegmentationData?
        if let s = r.segmentation {
            segmentation = SegmentationData(id: s.id, box: s.box, contour: s.contour, score: s.score,
                                            source: s.source, milliseconds: s.milliseconds)
        }
        let timings = StageTimingData(hands: r.timings.hands, detector: r.timings.detector,
                                      embedding: r.timings.embedding, segmentation: r.timings.segmentation,
                                      total: r.timings.total)
        let input = FrameInput(captureTime: r.captureTime,
                               completedTime: r.completedTime,
                               visionMilliseconds: r.visionMilliseconds,
                               imageSize: r.imageSize,
                               hands: r.hands,
                               tracking: r.tracking,
                               detections: r.detections,
                               detectorMilliseconds: r.detectorMilliseconds,
                               embeddings: embeddings,
                               segmentation: segmentation,
                               timings: timings)
        process(input)
    }

    /// Chemin unique : mains → objets → scène nommée → sélection → pincement → mémoire de contexte.
    private func process(_ r: FrameInput) {
        guard isCapturing, analysisEnabled else { return }
        let t = Self.now()
        analysisMeter.tick(at: t)

        let latencyMs = (r.completedTime - r.captureTime) * 1000
        if latencyMs.isFinite, latencyMs >= 0, latencyMs < 10_000 {
            latencyStats.add(latencyMs)
        }
        if r.visionMilliseconds.isFinite, r.visionMilliseconds >= 0 {
            visionStats.add(r.visionMilliseconds)
        }
        if r.detectorMilliseconds.isFinite, r.detectorMilliseconds > 0 {
            detectorStats.add(r.detectorMilliseconds)
            lastDetectorMs = r.detectorMilliseconds
        }
        recordPerformance(r, now: t)
        updateImageSize(r.imageSize)

        // Mains : suivi, latéralité, gestes stabilisés, « clic aérien ».
        let update = handEngine.update(poses: r.hands, timestamp: r.captureTime)
        if hands != update.hands { hands = update.hands }
        let pointing = update.hands.first { $0.gesture == .point || $0.gesture == .pinch }
        let reticle = pointing?.pointer
        if pointerReticle != reticle { pointerReticle = reticle }

        // Objets : détections (classes COCO + propositions) → pistes stables.
        lastDetections = r.detections
        // Image fixe : une passe peut durer plusieurs secondes (SAM 2, SigLIP sur CPU) ; le suivi compte alors
        // en « images » (1/15 s chacune) pour que les objets d'une photo immobile n'expirent jamais.
        let trackTime: Double
        if isPhotoMode {
            stillTrackerClock += 1.0 / 15.0
            trackTime = stillTrackerClock
        } else {
            trackTime = r.captureTime
        }
        confirmedTracks = objectTracker.update(detections: r.detections, timestamp: trackTime)
        publishTracks()

        // Scène : noms précis, sélection, ré-identification, contour, apprentissage.
        coordinator.embedderAvailable = !isDemo && vision.embedderAvailable
        coordinator.isStill = isPhotoMode
        coordinator.frameCaptureTime = (isPhotoMode || isDemo) ? nil : r.captureTime   // v0.5 contour
        let events = coordinator.update(confirmed: confirmedTracks, tracker: objectTracker, hands: update.hands,
                                        embeddings: r.embeddings, segmentation: r.segmentation,
                                        visionTracking: r.tracking, now: t)

        // Gestes de sélection (v0.4) : pincement MAINTENU ou index pointé, objet visé, déclenchement.
        // Les évènements bruts `pinchBegan` du suivi des mains ne sélectionnent plus rien (voir docs/v04/selection.md).
        // Horloge : celle des images (en mode photo, l'horloge du suivi, 1/15 s par passe).
        // v0.5 navigateur : les mains au-dessus d'une fenêtre web (ou qui la manipulent) vont au navigateur ;
        // seules les autres restent à la sélection d'objets.
        let selectionHands = browser.handleHands(update.hands, imageSize: mapperImageSize,
                                                 now: isPhotoMode ? trackTime : r.captureTime)
        updateGestures(hands: selectionHands, gestureTime: isPhotoMode ? trackTime : r.captureTime, now: t) // v0.5 navigateur : selectionHands

        handleSceneEvents(events)
        sendEmbeddingRequests(now: t, receivedOutputs: !r.embeddings.isEmpty)
        publishScene()
        publishSelection()

        // Mémoire de contexte (RAM, 5 s).
        var box: NRect?
        if case .tracking(let id, let b, _) = tracking, id == currentSelectionID { box = b }
        let observation = SceneObservation(timestamp: r.captureTime,
                                           handCount: hands.count,
                                           gestures: hands.map { $0.gesture },
                                           trackedBox: box,
                                           trackedLabel: box != nil ? confidentIdentifier : nil,
                                           motion: motionLevel)
        context.append(observation)
        if contextCount != context.count { contextCount = context.count }
    }

    private func updateImageSize(_ size: NSize) {
        guard size.width > 0, size.height > 0, size != mapperImageSize else { return }
        mapperImageSize = size
    }

    private func publishTracks() {
        let visible = confirmedTracks.filter { showPeople || $0.detection.label != Self.personLabel }
        if objectTracks != visible { objectTracks = visible }
    }

    /// Recadrages à encoder : renvoyés à la perception quand la liste change, quand un résultat arrive
    /// (la file est remplacée à chaque envoi) ou au moins toutes les 0,5 s.
    private func sendEmbeddingRequests(now t: Double, receivedOutputs: Bool) {
        guard !isDemo, coordinator.embedderAvailable else { return }
        let requests = coordinator.embeddingRequests(now: t)
        let keys = requests.map { $0.key }
        guard keys != lastEmbeddingKeys || receivedOutputs || t - lastEmbeddingSentAt > 0.5 else { return }
        vision.requestEmbeddings(requests)
        lastEmbeddingKeys = keys
        lastEmbeddingSentAt = t
    }

    /// Segmentation demandée par la scène : Vision (SAM 2 ou repli) ou simulation en démo.
    private func performSegmentationRequest(box: NRect?, positives: [NPoint], negatives: [NPoint]) -> Int {
        if isDemo {
            nextDemoSegmentationID += 1
            demoSegmentationRequests.append(DemoSegmentationRequest(id: nextDemoSegmentationID, box: box,
                                                                    point: positives.first, due: Self.now() + 0.2))
            return nextDemoSegmentationID
        }
        return vision.requestSegmentation(box: box, positives: positives, negatives: negatives)
    }

    // MARK: Publication de la scène et de la sélection

    private func publishScene() {
        let objects = coordinator.sceneObjects(hovered: hoveredObjectID)
        if sceneObjects != objects {
            sceneObjects = objects
            gaze.updateObjects(objects)                    // cibles du regard (léger : boîtes seulement)
        }
        setIfChanged(\.teaching, coordinator.teachingState)
    }

    /// Publie `selection` et les propriétés v0.2 qui en dérivent (titre, étiquettes, contour, état de suivi).
    private func publishSelection() {
        let info = coordinator.selectionInfo()
        setIfChanged(\.selection, info)
        let sel = coordinator.selection
        setIfChanged(\.currentSelectionID, sel?.id)
        setIfChanged(\.selectedTrackID, sel?.trackID)

        var state = TrackingState.idle
        if let s = sel {
            state = s.isSearching
                ? .lost(selectionID: s.id)
                : .tracking(selectionID: s.id, box: s.box, confidence: info?.confidence ?? 0)
        }
        setIfChanged(\.tracking, state)
        setIfChanged(\.lastTrackedBox, sel?.box)
        setIfChanged(\.selectionContour, info?.contour ?? [])

        let labels = coordinator.selectionRanked.map { g in
            LabelScore(identifier: g.name, confidence: (g.score * 100).rounded() / 100)
        }
        setIfChanged(\.selectionLabels, labels)
        setIfChanged(\.selectionUsage, info?.usage)
        setIfChanged(\.selectionCategory, info?.category)
        setIfChanged(\.selectionSource, info.map { Self.sourceText($0.source) })

        let pending = coordinator.pending
        setIfChanged(\.pendingPoint, pending?.point)
        setIfChanged(\.pendingRect, pending?.rect)

        var title: String?
        if let i = info, let s = sel {
            title = Self.makeSelectionTitle(i, gaveUp: s.gaveUp)
        } else if pending != nil {
            title = "Analyse…"
        }
        setIfChanged(\.selectionTitle, title)

        if let g = coordinator.selectionGuess, g.score >= coordinator.minConfidence {
            confidentIdentifier = g.id
        } else {
            confidentIdentifier = nil
        }
    }

    // MARK: Titres

    /// « Mug · 86 % », « Mug — hors champ, recherche… ».
    nonisolated static func makeSelectionTitle(_ info: SelectionInfo, gaveUp: Bool) -> String {
        switch info.phase {
        case .searching:
            return gaveUp ? "\(info.name) — introuvable" : "\(info.name) — hors champ, recherche…"
        case .reacquired:
            return "\(info.name) — retrouvé"
        case .tracking:
            guard info.confidence > 0 else { return info.name }
            return "\(info.name) · \(Int((info.confidence * 100).rounded())) %"
        }
    }

    nonisolated static func sourceText(_ source: LabelSource) -> String {
        switch source {
        case .detector: return "Détecteur YOLOX-S"
        case .vocabulary: return "Vocabulaire SigLIP 2"
        case .taught: return "Appris sur l'appareil"
        case .demo: return "Simulation"
        }
    }

    /// Titre d'une liste d'étiquettes (v0.2, conservé pour l'interface).
    nonisolated static func title(for labels: [LabelScore]) -> String {
        let kb = KnowledgeBase.shared
        switch ClassificationDecision.decide(labels) {
        case .confident(let top):
            let name = capitalizeFirst(kb.frenchName(for: top.identifier))
            let pct = Int((top.confidence * 100).rounded())
            return "\(name) · \(pct) %"
        case .uncertain(let candidates):
            var names: [String] = []
            for c in candidates {
                let n = kb.frenchName(for: c.identifier)
                if !names.contains(n) { names.append(n) }
                if names.count == 2 { break }
            }
            return "Incertain : " + names.joined(separator: " / ")
        case .nothing:
            return "Objet inconnu"
        }
    }

    /// « Tasse · 82 % » pour une piste sélectionnée.
    nonisolated static func trackTitle(label: String, percent: Int) -> String {
        let name = capitalizeFirst(KnowledgeBase.shared.frenchName(for: label))
        return "\(name) · \(percent) %"
    }

    /// « Tasse 82 % » pour l'étiquette courte d'une détection.
    nonisolated static func shortTag(label: String, score: Double) -> String {
        let name = capitalizeFirst(KnowledgeBase.shared.frenchName(for: label))
        let pct = Int((score * 100).rounded())
        return "\(name) \(pct) %"
    }

    nonisolated static func capitalizeFirst(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }

    /// Transformation affine « boîte au moment du calcul » → « boîte courante ».
    nonisolated static func mapContour(_ points: [NPoint], from a: NRect, to b: NRect) -> [NPoint] {
        SceneGeometry.mapContour(points, from: a, to: b)
    }

    // MARK: Gestes de sélection (v0.4)

    /// Réglages « Pincer » / « Pointer » → moteur de gestes.
    private func applyGestureSettings() {
        var config = gestureEngine.config
        config.pinchEnabled = pinchToSelect
        config.pointEnabled = pointToSelect
        gestureEngine.config = config
        if !pinchToSelect && !pointToSelect {
            setIfChanged(\.gestureState, .idle)
            setIfChanged(\.hoveredObjectID, nil)
            setIfChanged(\.aimPoint, nil)
        }
    }

    /// Pincement maintenu (0,35 s) ou index pointé (0,8 s) : état affiché à chaque image, action quand le
    /// geste aboutit. `gestureTime` : horloge des images ; `now` : horloge de la scène.
    private func updateGestures(hands: [TrackedHand], gestureTime: Double, now t: Double) {
        voiceAssistant.handleHands(hands, now: gestureTime)   // v0.5 voix — pincement pouce-majeur = parler
        var state = SelectionGestureState.idle
        var action: SelectionGestureAction?
        if pinchToSelect || pointToSelect {
            let aspect = mapperImageSize.height > 0 ? mapperImageSize.width / mapperImageSize.height : 1
            let result = gestureEngine.update(hands: hands, tracks: coordinator.selectableTracks,
                                              selectedTrackID: coordinator.selection?.trackID,
                                              aspect: aspect, now: gestureTime)
            state = result.state
            action = result.action
        }
        state.readiness = (state.readiness * 20).rounded() / 20
        state.progress = (state.progress * 20).rounded() / 20
        if isDemo, state.hoveredTrackID == nil || state.hoveredTrackID == coordinator.selection?.trackID,
           let bottle = confirmedTracks.first(where: { $0.detection.label == "bottle" }) {
            // Démo : la bouteille est « visée » pour montrer l'état survolé.
            state.hoveredTrackID = bottle.id
            state.readiness = max(state.readiness, 0.6)
        }

        // Petit retour au début d'un maintien de pincement (le « clic » vient quand il aboutit).
        if state.mode == .pinchHolding && gestureState.mode != .pinchHolding {
            softHaptic.impactOccurred(intensity: 0.4)
        }
        setIfChanged(\.gestureState, state)
        setIfChanged(\.pinchReadiness, state.readiness)
        setIfChanged(\.aimPoint, state.aim)
        setIfChanged(\.hoveredObjectID, (pinchToSelect || pointToSelect) ? state.hoveredTrackID : nil)

        if let action {
            handleGestureAction(action, now: t)
        }
    }

    /// Geste abouti. La sélection n'est remplacée que par un AUTRE objet désigné ; un pincement sur une zone
    /// vide ne touche pas à la sélection en cours (retour « Rien ici » seulement).
    private func handleGestureAction(_ action: SelectionGestureAction, now t: Double) {
        guard phase == .running, isCapturing, analysisEnabled else { return }
        // Regard + pincer (v0.4) : le pincement MAINTENU confirme l'objet regardé (le pointage garde son rôle).
        if gazeActive && gaze.selectionMode == .lookAndConfirm {
            switch action {
            case .selectTrack(_, _, _, false), .nothingHere:
                if gaze.confirmSelection() { return }
            default:
                break
            }
        }
        switch action {
        case .selectTrack(let trackID, let point, let handID, let byPointing):
            let hand = hands.first { $0.id == handID }
            var negatives: [NPoint] = []
            if let h = hand {
                var finger: [NPoint] = []
                if byPointing {
                    // Doigt pointé posé sur l'objet : le bout de l'index ne doit pas entrer dans le masque.
                    if let tip = h.pose[.indexTip] { finger.append(tip) }
                    if let dip = h.pose[.indexDIP] { finger.append(dip) }
                }
                negatives = Array((finger + PinchTargeter.negativePoints(h.pose)).prefix(8))
            }
            let outcome = coordinator.select(trackID: trackID, point: byPointing ? nil : point,
                                             negatives: negatives, now: t)
            if outcome == .track {
                lightHaptic.impactOccurred()
                showPinchFeedback(at: point, found: true)
            } else {
                showPinchFeedback(at: point, found: false, caption: "Objet perdu")
            }

        case .nothingHere(let point, let handID):
            if coordinator.selection != nil {
                // Sélection verrouillée : rien ne change.
                showPinchFeedback(at: point, found: false, caption: "Rien ici · sélection gardée")
                softHaptic.impactOccurred(intensity: 0.5)
                return
            }
            // Aucune sélection : masque sous le point (articulations de la main en points négatifs).
            let target = SceneGeometry.clamp(point)
            let negatives = hands.first(where: { $0.id == handID }).map { PinchTargeter.negativePoints($0.pose) } ?? []
            let regions = hands.map { HandRegion(pose: $0.pose) }
            let outcome = coordinator.select(point: target, hands: regions, negatives: negatives, now: t)
            if outcome == .track { lightHaptic.impactOccurred() }
            showPinchFeedback(at: target, found: outcome != .ignored)
        }
    }

    private func showPinchFeedback(at point: NPoint, found: Bool, caption: String? = nil) {
        pinchFeedbackCounter += 1
        let id = pinchFeedbackCounter
        pinchFeedback = PinchFeedback(id: id, point: point, found: found, date: Date(), caption: caption)
        let duration = caption == nil ? 0.9 : 1.6
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            MainActor.assumeIsolated { _ = self?.clearPinchFeedback(id: id) }
        }
    }

    private func clearPinchFeedback(id: Int) {
        if pinchFeedback?.id == id { pinchFeedback = nil }
    }

    // MARK: Événements de la scène

    private func handleSceneEvents(_ events: [SceneCoordinator.Event]) {
        for event in events {
            switch event {
            case .selectionCreated:
                lightHaptic.impactOccurred()
            case .nothingFound:
                showToast("Aucun objet trouvé ici")
                if let note = coordinator.lastFailureNote {
                    appendLine(.system, "Aucun objet trouvé ici : \(note).")
                    coordinator.lastFailureNote = nil
                }
                notifyHaptic.notificationOccurred(.warning)
            case .lost:
                softHaptic.impactOccurred(intensity: 0.6)
                showToast("Cible hors champ — je la cherche")
            case .reacquired(let name):
                softHaptic.impactOccurred()
                showToast("Retrouvé : \(name)")
            case .gaveUp:
                appendLine(.system, "Cible introuvable depuis 1 minute : touchez-la à nouveau ou effacez la sélection.")
            case .teachingCompleted(let name):
                notifyHaptic.notificationOccurred(.success)
                showToast("« \(name) » appris")
                appendLine(.system, "Objet appris sur l'appareil : « \(name) » (vecteurs seulement, supprimables dans les réglages).")
            case .teachingFailed(let message):
                showToast("Apprentissage interrompu")
                appendLine(.system, message)
            case .taughtChanged:
                taughtDidChange()
            }
        }
    }

    // MARK: - Effets de l'Assistant

    private func perform(_ effect: AssistantEffect, now t: Double) {
        switch effect {
        case .none:
            break
        case .startTimer(let seconds):
            if timerEngine.start(duration: seconds, now: t) != nil {
                timerFinished = false
                timerFinishedAt = nil
                updateTimer(now: t)
                lightHaptic.impactOccurred()
            } else {
                appendLine(.system, "Durée de minuteur invalide (entre 1 seconde et 24 heures).")
            }
        case .cancelTimer:
            timerEngine.cancel()
            timerRemaining = nil
            timerDuration = nil
        case .clearSelection:
            clearSelection()
        case .pauseAnalysis:
            setAnalysis(false)
        case .resumeAnalysis:
            setAnalysis(true)
        }
    }

    // MARK: - Performance (v0.3)

    private func recordPerformance(_ r: FrameInput, now t: Double) {
        let s = r.timings
        if s.hands > 0 { perfMonitor.record("hands", milliseconds: s.hands) }
        let detector = s.detector > 0 ? s.detector : r.detectorMilliseconds
        if detector > 0, detector.isFinite { perfMonitor.record("detector", milliseconds: detector) }
        if s.embedding > 0 { perfMonitor.record("embedding", milliseconds: s.embedding) }
        if s.segmentation > 0 { perfMonitor.record("segmentation", milliseconds: s.segmentation) }
        var total = s.total
        if total <= 0 { total = max(0, r.visionMilliseconds) + max(0, r.detectorMilliseconds) }
        if total > 0, total.isFinite, total < 10_000 {
            perfMonitor.record("total", milliseconds: total)
            frameTotalStats.add(total)
        }
        let latency = (t - r.captureTime) * 1000
        if latency.isFinite, latency >= 0, latency < 10_000 {
            perfMonitor.record("ui", milliseconds: latency)
        }
    }

    /// Ordonnanceur (~2 Hz) : détecteur 1 image sur N, recadrages SigLIP par image, contour périodique.
    private func planPerformance() {
        guard isCapturing else { return }
        let recent = frameTotalStats.p50 ?? 0
        let result = perfScheduler.plan(thermal: thermal.rawValue, recentFrameMs: recent)
        currentLoadLevel = result.level
        if !isDemo {
            var interval = result.plan.detectorInterval
            var embeddings = result.plan.embeddingsPerFrame
            var segmentation = result.plan.segmentationAllowed
            if isPhotoMode {
                // Image fixe : aucun budget temps réel ; le détecteur reverrait la même image.
                interval = 3
                embeddings = 3
                segmentation = true
            } else if hasSelection || teaching != nil {
                // Ce que l'utilisateur vient de demander passe toujours, même en charge minimale :
                // la file de la scène sert la sélection en premier ; v0.4 : 2 recadrages (serré + large)
                // tant que son nom n'est pas confirmé.
                embeddings = max(embeddings, coordinator.selectionNeedsEmbeddings ? 2 : 1)
            }
            if vision.detectorInterval != interval { vision.detectorInterval = interval }
            if vision.maxEmbeddingsPerFrame != embeddings { vision.maxEmbeddingsPerFrame = embeddings }
            coordinator.segmentationAllowed = segmentation
        } else {
            coordinator.segmentationAllowed = result.plan.segmentationAllowed
        }
        setIfChanged(\.perf, perfMonitor.snapshot(level: result.level))
    }

    // MARK: - Rafraîchissement périodique (4 Hz)

    private func tick() {
        let t = Self.now()

        // FPS caméra : images comptées sur la file vidéo, moyenne glissante ~1 s.
        let frames = gate.takeFrameCount()
        let dt = max(t - lastTickTime, 0.001)
        lastTickTime = t
        fpsWindow.append((frames: frames, dt: dt))
        if fpsWindow.count > 4 { fpsWindow.removeFirst(fpsWindow.count - 4) }
        let totalFrames = fpsWindow.reduce(0) { $0 + $1.frames }
        let totalDt = fpsWindow.reduce(0.0) { $0 + $1.dt }
        let camFPS = (isCapturing && totalDt > 0) ? Double(totalFrames) / totalDt : 0
        setIfChanged(\.cameraFPS, camFPS.rounded())

        let anaFPS = (isCapturing && analysisEnabled) ? analysisMeter.rate(at: t) : 0
        setIfChanged(\.analysisFPS, anaFPS.rounded())

        setIfChanged(\.latencyP50, latencyStats.p50.map { $0.rounded() })
        setIfChanged(\.latencyP95, latencyStats.p95.map { $0.rounded() })
        setIfChanged(\.visionP50, visionStats.p50.map { ($0 * 10).rounded() / 10 })
        setIfChanged(\.detectorP50, detectorStats.p50.map { $0.rounded() })

        let status = isDemo ? "Simulation (détections synthétiques)" : vision.detectorStatus
        setIfChanged(\.detectorStatus, status)
        setIfChanged(\.recognitionStatus, computeRecognitionStatus())

        if t - lastPerfPlan >= 0.5 {
            lastPerfPlan = t
            planPerformance()
        }

        context.expire(now: t)
        setIfChanged(\.contextCount, context.count)

        updateTimer(now: t)
        if timerFinished, let at = timerFinishedAt, t - at > 8 {
            dismissTimerFinished()
        }
    }

    private func setIfChanged<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppModel, T>, _ value: T) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }

    private func updateTimer(now t: Double) {
        guard let active = timerEngine.active else {
            if timerRemaining != nil { timerRemaining = nil }
            if timerDuration != nil { timerDuration = nil }
            return
        }
        if timerEngine.isFinished(now: t) {
            timerEngine.cancel()
            timerRemaining = nil
            timerDuration = nil
            timerFinished = true
            timerFinishedAt = t
            let text = "Minuteur de \(TimerEngine.spokenDuration(active.duration)) terminé."
            appendLine(.system, text)
            notifyHaptic.notificationOccurred(.success)
            if speakReplies { speak(text) }
        } else {
            setIfChanged(\.timerRemaining, timerEngine.remaining(now: t))
            setIfChanged(\.timerDuration, active.duration)
        }
    }

    // MARK: - Mouvement, thermique, réglages

    private func handleMotion(_ s: MotionService.Sample) {
        // ~15 Hz suffisent à l'affichage (le service livre ~30 Hz).
        guard s.timestamp - lastMotionPublish >= 1.0 / 15.0 else { return }
        lastMotionPublish = s.timestamp
        roll = s.roll
        pitch = s.pitch
        setIfChanged(\.motionLevel, MotionLevel.from(rotationRate: s.rotationRate))
    }

    private func updateThermal() {
        let state = ProcessInfo.processInfo.thermalState
        if thermal != state { thermal = state }
        if state.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            if analysisRate > 10 {
                applyingThermalLimit = true
                analysisRate = 10
                applyingThermalLimit = false
            }
            if !thermalNoticeShown {
                thermalNoticeShown = true
                appendLine(.system, "Appareil chaud : cadence d'analyse réduite à 10 /s.")
                notifyHaptic.notificationOccurred(.warning)
            }
        } else if state == .nominal {
            thermalNoticeShown = false
        }
    }

    private func analysisRateDidChange(oldValue: Double) {
        vision.analysisRate = analysisRate
        // La réduction thermique automatique ne remplace pas le choix de l'utilisateur.
        if !applyingThermalLimit {
            defaults.set(analysisRate, forKey: Keys.rate)
        }
        if analysisRate != oldValue {
            analysisMeter.reset()
        }
    }

    private func detectorEnabledDidChange() {
        defaults.set(detectorEnabled, forKey: Keys.detector)
        vision.detectorEnabled = detectorEnabled
        if !detectorEnabled {
            // Les pistes disparaissent tout de suite ; une sélection par piste passe en « recherche ».
            objectTracker.reset()
            confirmedTracks = []
            lastDetections = []
            publishTracks()
        }
        detectorStatus = isDemo ? "Simulation (détections synthétiques)" : vision.detectorStatus
    }

    /// Applique la résolution de capture (720p / 1080p) et reconfigure la caméra si elle tourne.
    private func applyHighResolution() {
        // CameraService applique le preset lui-même (file de session) si la session est configurée,
        // et à chaque configuration ultérieure.
        camera.highResolution = highResolution
        guard isConfigured, !isDemo, !isPhotoMode else { return }
        if isCapturing {
            // La taille d'image change : mains, objets et sélection repartent de zéro.
            resetPerception()
        }
        appendLine(.system, highResolution ? "Capture en haute résolution (1080p)." : "Capture en 720p.")
    }

    private func cameraRunningChanged(_ running: Bool) {
        // Jamais de témoin « CAMÉRA ACTIVE » en démo ou en mode photo : aucune caméra n'y tourne.
        // v0.4 : en mode Regard, la caméra est tenue par ARKit (l'arrêt d'AVFoundation peut arriver après).
        let source = running || (gazeActive && gaze.isRunning)
        let effective = source && isCapturing && !isDemo && !isPhotoMode
        if cameraRunning != effective { cameraRunning = effective }
        refreshIdleTimer()
    }

    /// Écran allumé : caméra active, démo en cours ou sous-titres à l'écoute.
    private func refreshIdleTimer(captionsListening: Bool? = nil) {
        let listening = captionsListening ?? captions.isListening
        UIApplication.shared.isIdleTimerDisabled = cameraRunning || (isDemo && isCapturing) || listening
    }

    private func cameraPositionChanged(_ position: CameraService.Position) {
        if cameraPosition != position {
            // Échec de bascule : retour à la caméra précédente.
            cameraPosition = position
            vision.mirrorsChirality = false
            applyHandView()
            resetPerception()
            appendLine(.system, "Changement de caméra impossible, caméra précédente conservée.")
        }
    }

    // MARK: - Mode photo (image fixe)

    /// Analyse une photo choisie par l'utilisateur (PhotosPicker, aucune permission photothèque)
    /// ou passée par `-NexusImage`. La caméra est arrêtée pendant ce mode.
    func analyzePhoto(_ image: UIImage) {
        guard let upright = DiagnosticsIO.uprightImage(image), let cg = upright.cgImage else {
            appendLine(.system, "Image illisible : impossible de l'analyser.")
            showToast("Image illisible")
            return
        }
        if !isPhotoMode {
            if isDemo {
                photoReturnPhase = defaults.bool(forKey: Keys.consent) ? .stopped : .consent
            } else if isCapturing {
                photoReturnPhase = .running
            } else {
                photoReturnPhase = (phase == .running) ? .stopped : phase
            }
        }
        if isDemo { leaveDemo() }
        haltCapture()
        stillImage = upright
        stillCGImage = cg
        userStopped = false
        resumeOnActive = false
        cameraErrorMessage = nil
        updateImageSize(NSize(width: Double(cg.width), height: Double(cg.height)))
        phase = .running
        appendLine(.system, "Mode photo : image fixe \(cg.width)×\(cg.height), analysée sur l'appareil. Touchez ou encadrez un objet.")
        startStillLoop()
    }

    /// Signale l'échec du chargement d'une photo choisie.
    func photoLoadFailed() {
        appendLine(.system, "Impossible de charger cette photo.")
        showToast("Photo illisible")
    }

    /// Quitte le mode photo et revient à l'état d'avant (caméra relancée si elle tournait).
    func exitPhotoMode() {
        guard isPhotoMode else { return }
        leavePhoto()
        appendLine(.system, "Mode photo terminé.")
        let target = photoReturnPhase
        if target == .running {
            phase = .stopped
            start()
        } else {
            phase = target
        }
    }

    private func leavePhoto() {
        haltCapture()
        stillImage = nil
        stillCGImage = nil
        coordinator.isStill = false
        mapperImageSize = Self.defaultImageSize
    }

    private func startStillLoop() {
        stillTimer?.invalidate()
        resetPerception()
        applyHandView()
        coordinator.isStill = true
        gate.setAnalysisEnabled(analysisEnabled)
        _ = gate.takeFrameCount()
        fpsWindow.removeAll()
        lastTickTime = Self.now()
        lastStillAnalysis = 0
        isCapturing = true
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.stillStep() }
        }
        RunLoop.main.add(timer, forMode: .common)
        stillTimer = timer
    }

    /// Envoie l'image fixe à Vision à la cadence d'analyse (une analyse à la fois).
    private func stillStep() {
        guard isPhotoMode, isCapturing, analysisEnabled, let cg = stillCGImage else { return }
        let t = Self.now()
        let interval = 1.0 / max(analysisRate, 1)
        guard t - lastStillAnalysis >= interval - 0.008 else { return }
        guard stillBusy.tryBegin() else { return }
        lastStillAnalysis = t
        _ = gate.registerFrame()
        stillQueue.async(execute: Self.makeStillJob(vision: vision, image: cg, busy: stillBusy))
    }

    // MARK: - Capture diagnostic

    /// Enregistre l'image actuelle et l'analyse dans Documents/Diagnostics (action explicite uniquement),
    /// puis propose la feuille de partage si `share`.
    func captureDiagnostic(share: Bool = true) {
        guard pendingDiagnostic == nil else { return }
        diagnosticCounter += 1
        let id = diagnosticCounter
        let date = Date()
        let base = DiagnosticsIO.baseName(for: date)
        let report = makeDiagnosticReport(date: date)
        pendingDiagnostic = PendingDiagnostic(id: id, baseName: base, report: report, share: share)
        isSavingDiagnostic = true

        if isDemo && isCapturing {
            let image = DiagnosticsIO.renderDemoSnapshot(size: mapperImageSize, detections: lastDetections, hands: hands)
            finishDiagnostic(id: id, image: image)
        } else if isPhotoMode, let cg = stillCGImage {
            // Mode photo : l'image analysée est l'image fixe elle-même.
            finishDiagnostic(id: id, image: cg)
        } else if isCapturing && analysisEnabled {
            vision.requestSnapshot(Self.makeSnapshotHandler(owner: self, id: id))
            // Sécurité : sans image sous 2,5 s, on enregistre l'analyse seule.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                MainActor.assumeIsolated { _ = self?.finishDiagnostic(id: id, image: nil) }
            }
        } else {
            finishDiagnostic(id: id, image: nil)
        }
    }

    /// Capture demandée depuis une feuille (réglages) : on laisse la feuille se fermer avant.
    func captureDiagnosticAfterDismiss() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            MainActor.assumeIsolated { _ = self?.captureDiagnostic(share: true) }
        }
    }

    private func finishDiagnostic(id: Int, image: CGImage?) {
        guard var pending = pendingDiagnostic, pending.id == id else { return }
        pendingDiagnostic = nil
        if let image = image {
            pending.report.snapshotFile = pending.baseName + ".jpg"
            pending.report.snapshotSize = NSize(width: Double(image.width), height: Double(image.height))
        }
        Self.writeDiagnosticInBackground(report: pending.report, image: image,
                                         baseName: pending.baseName, share: pending.share, owner: self)
    }

    private func diagnosticWritten(urls: [URL], error: String?, baseName: String, share: Bool) {
        isSavingDiagnostic = false
        diagnosticCount = DiagnosticsIO.captureCount()
        if let error = error {
            appendLine(.system, "Capture diagnostic impossible : \(error)")
            showToast("Capture diagnostic impossible")
            return
        }
        appendLine(.system, "Capture diagnostic enregistrée sur l'appareil : \(baseName) (Fichiers › Nexus Vision › Diagnostics).")
        notifyHaptic.notificationOccurred(.success)
        if share && !urls.isEmpty {
            diagnosticShare = DiagnosticShare(urls: urls)
        } else {
            showToast("Capture diagnostic enregistrée")
        }
    }

    /// Supprime toutes les captures diagnostic de l'appareil.
    func deleteAllDiagnostics() {
        let removed = DiagnosticsIO.deleteAll()
        diagnosticCount = DiagnosticsIO.captureCount()
        appendLine(.system, removed > 0 ? "Captures diagnostic supprimées (\(removed) fichiers)." : "Aucune capture diagnostic à supprimer.")
    }

    func refreshDiagnosticCount() {
        diagnosticCount = DiagnosticsIO.captureCount()
    }

    private var modeName: String {
        if isDemo { return "demo" }
        if isPhotoMode { return "photo" }
        if !isCapturing { return "arret" }
        if gazeActive { return "regard-arkit" }
        return cameraPosition == .back ? "camera-arriere" : "camera-avant"
    }

    private func makeDiagnosticReport(date: Date) -> DiagnosticReport {
        let device = UIDevice.current
        let kb = KnowledgeBase.shared

        let settings = DiagnosticSettings(analysisRate: analysisRate,
                                          analysisEnabled: analysisEnabled,
                                          cameraPosition: cameraPosition == .back ? "arriere" : "avant",
                                          highResolution: highResolution,
                                          detectorEnabled: detectorEnabled,
                                          showAllDetections: showAllDetections,
                                          showPeople: showPeople,
                                          swapHandedness: swapHandedness,
                                          pinchToSelect: pinchToSelect,
                                          showSkeleton: showSkeleton)

        let detector = DiagnosticDetector(enabled: detectorEnabled,
                                          available: isDemo ? false : vision.detectorAvailable,
                                          status: detectorStatus,
                                          lastMilliseconds: lastDetectorMs)

        var raw: [DiagnosticDetection] = []
        for d in lastDetections {
            raw.append(DiagnosticDetection(classIndex: d.classIndex, label: d.label,
                                           labelFR: kb.frenchName(for: d.label), score: d.score, box: d.box))
        }

        var tracks: [DiagnosticTrack] = []
        for track in confirmedTracks {
            let d = track.detection
            tracks.append(DiagnosticTrack(id: track.id, label: d.label, labelFR: kb.frenchName(for: d.label),
                                          score: d.score, box: d.box, hits: track.hits,
                                          isConfirmed: track.isConfirmed, isVisible: track.isVisible,
                                          ageSeconds: max(0, track.lastSeen - track.firstSeen)))
        }

        var selectionReport: DiagnosticSelection?
        if let sel = coordinator.selection, let info = coordinator.selectionInfo() {
            var labels: [DiagnosticLabel] = []
            for g in coordinator.selectionRanked {
                labels.append(DiagnosticLabel(identifier: g.id, confidence: g.score))
            }
            let state: String
            let phaseName: String
            switch info.phase {
            case .tracking:
                state = "suivi"
                phaseName = "tracking"
            case .searching:
                state = "perdue"
                phaseName = "searching"
            case .reacquired:
                state = "suivi"
                phaseName = "reacquired"
            }
            let source: String
            if isDemo {
                source = "demo"
            } else if sel.trackID != nil {
                source = "piste"
            } else if sel.visionTrackID != nil {
                source = "masque-suivi-vision"
            } else {
                source = "masque"
            }
            selectionReport = DiagnosticSelection(source: source, trackID: sel.trackID, title: selectionTitle,
                                                  labels: labels, state: state, box: sel.box, contour: info.contour,
                                                  name: info.name, article: info.article, category: info.category,
                                                  confidence: info.confidence, labelSource: info.source.rawValue,
                                                  alternatives: info.alternatives, phase: phaseName,
                                                  contourPointCount: info.contour.count,
                                                  contourSource: coordinator.selectionContourSource,
                                                  memoryEmbeddings: sel.memory.embeddings.count)
        }

        var handInfos: [DiagnosticHand] = []
        for hand in hands {
            var joints: [String: NPoint] = [:]
            for (joint, point) in hand.pose.joints {
                joints[joint.rawValue] = point
            }
            handInfos.append(DiagnosticHand(id: hand.id, handedness: hand.pose.chirality.rawValue,
                                            gesture: hand.gesture.rawValue, pointer: hand.pointer, joints: joints))
        }

        let metrics = DiagnosticMetrics(cameraFPS: cameraFPS, analysisFPS: analysisFPS,
                                        latencyP50: latencyStats.p50, latencyP95: latencyStats.p95,
                                        visionP50: visionStats.p50,
                                        detectorP50: detectorStats.p50, detectorP95: detectorStats.p95,
                                        contextCount: contextCount)

        var console: [DiagnosticConsoleLine] = []
        for line in transcript.suffix(30) {
            let role: String
            switch line.role {
            case .user: role = "utilisateur"
            case .assistant: role = "assistant"
            case .system: role = "systeme"
            }
            console.append(DiagnosticConsoleLine(date: DiagnosticsIO.isoString(line.date), role: role, text: line.text))
        }

        var objects: [DiagnosticSceneObject] = []
        for o in sceneObjects {
            objects.append(DiagnosticSceneObject(id: o.id, name: o.name, category: o.category,
                                                 confidence: o.confidence, source: o.source.rawValue,
                                                 isPending: o.isPending, isSelected: o.isSelected,
                                                 isHovered: o.isHovered, box: o.box))
        }

        let recognition = DiagnosticRecognition(vocabularyCount: coordinator.vocabularyCount,
                                                classifierReady: coordinator.hasClassifier,
                                                embedderAvailable: !isDemo && vision.embedderAvailable,
                                                segmenterAvailable: !isDemo && vision.segmenterAvailable,
                                                modelStatus: isDemo ? "simulation" : vision.modelStatus,
                                                problem: recognitionProblem,
                                                temperature: recognitionTemperature,
                                                detectorInterval: isDemo ? nil : vision.detectorInterval,
                                                maxEmbeddingsPerFrame: isDemo ? nil : vision.maxEmbeddingsPerFrame)

        var pinch = DiagnosticPinch(readiness: pinchReadiness, aimPoint: aimPoint, hoveredObjectID: hoveredObjectID)
        pinch.mode = gestureState.mode.rawValue
        pinch.progress = gestureState.progress

        // v0.4 — état du regard seulement (jamais de donnée du visage ni de point regardé).
        var gazeReport: DiagnosticGaze?
        if gazeActive || gaze.isActive {
            gazeReport = DiagnosticGaze(active: gaze.isActive, mode: gaze.mode.rawValue, state: gaze.state.rawValue,
                                        confidence: gaze.confidence, needsCalibration: gaze.needsCalibration,
                                        calibrationQuality: gaze.calibrationQuality, depthStatus: gaze.depthStatus,
                                        forwarded: gaze.source.forwardedCount, skipped: gaze.source.skippedCount,
                                        conversionMs: gaze.source.conversionMilliseconds)
            // v0.5 regard
            gazeReport?.accuracyDeg = gaze.accuracyDegrees
            gazeReport?.placementIssue = gaze.placementIssue?.rawValue
            gazeReport?.implicitSamples = gaze.implicitSampleCount
            gazeReport?.faceUpdateHz = gaze.faceUpdateRate
            gazeReport?.device = gaze.deviceName
        }

        return DiagnosticReport(date: DiagnosticsIO.isoString(date),
                                device: DiagnosticDevice(model: device.model,
                                                         machine: DiagnosticsIO.machineIdentifier(),
                                                         systemName: device.systemName,
                                                         systemVersion: device.systemVersion),
                                app: DiagnosticsIO.appInfo(),
                                mode: modeName,
                                settings: settings,
                                imageSize: mapperImageSize,
                                snapshotFile: nil,
                                snapshotSize: nil,
                                detector: detector,
                                rawDetections: raw,
                                tracks: tracks,
                                selection: selectionReport,
                                hands: handInfos,
                                metrics: metrics,
                                thermalState: DiagnosticsIO.thermalName(thermal),
                                console: console,
                                recognitionStatus: recognitionStatus,
                                recognition: recognition,
                                sceneObjects: objects,
                                pinch: pinch,
                                perf: perf,
                                taughtObjectCount: coordinator.taughtStore.objects.count,
                                gaze: gazeReport)
    }

    // MARK: - Mode démo (simulation)

    /// Démarre la simulation : coupe la vraie caméra (ou le mode photo), puis lance la boucle synthétique.
    func startDemo() {
        guard !isDemo else { return }
        if isPhotoMode { leavePhoto() }
        if isCapturing { haltCapture() }
        isDemo = true
        coordinator.syntheticGuesses = Self.demoGuesses()
        userStopped = false
        resumeOnActive = false
        cameraErrorMessage = nil
        phase = .running
        appendLine(.system, "Mode démo (simulation) : mains, mug et bouteille synthétiques, aucune caméra. Essayez « Qu'est-ce que c'est ? ».")
        setIfChanged(\.recognitionStatus, computeRecognitionStatus())
        startDemoLoop()
    }

    /// Quitte la simulation (sans relancer la caméra).
    func stopDemo() {
        guard isDemo else { return }
        stop()
    }

    /// La taille de la vue sert à choisir une image simulée aux mêmes proportions (pas de recadrage).
    func viewportChanged(_ size: CGSize) {
        guard size.width >= 1, size.height >= 1 else { return }
        viewportSize = size
        if isDemo { updateDemoGeometry() }
    }

    private func leaveDemo() {
        haltCapture()
        isDemo = false
        coordinator.syntheticGuesses = [:]
        mapperImageSize = Self.defaultImageSize
        UIApplication.shared.isIdleTimerDisabled = captions.isListening
    }

    /// Noms simulés (clairement signalés « SIMULATION » dans l'interface).
    nonisolated static func demoGuesses() -> [String: [ObjectGuess]] {
        let kitchen = "Cuisine et vaisselle"
        return [
            "cup": [
                ObjectGuess(id: "mug", name: "mug", article: "un mug", category: kitchen,
                            usage: "Sert à boire des boissons chaudes ; plus grand qu'une tasse.",
                            score: 0.86, similarity: 0.31, source: .vocabulary),
                ObjectGuess(id: "cup", name: "tasse", article: "une tasse", category: kitchen,
                            usage: "Sert à boire des boissons chaudes.",
                            score: 0.08, similarity: 0.27, source: .vocabulary),
                ObjectGuess(id: "drinking_glass", name: "verre", article: "un verre", category: kitchen,
                            usage: "Sert à boire.", score: 0.03, similarity: 0.24, source: .vocabulary),
            ],
            "bottle": [
                ObjectGuess(id: "water_bottle", name: "bouteille d'eau", article: "une bouteille d'eau",
                            category: kitchen, usage: "Sert à transporter de l'eau et à boire.",
                            score: 0.74, similarity: 0.29, source: .vocabulary),
                ObjectGuess(id: "bottle", name: "bouteille", article: "une bouteille", category: kitchen,
                            usage: "Sert à contenir et verser un liquide.",
                            score: 0.15, similarity: 0.27, source: .vocabulary),
            ],
        ]
    }

    private func startDemoLoop() {
        demoTimer?.invalidate()
        resetPerception()
        applyHandView()
        updateDemoGeometry()
        gate.setAnalysisEnabled(analysisEnabled)
        _ = gate.takeFrameCount()
        fpsWindow.removeAll()
        let t0 = Self.now()
        lastTickTime = t0
        demoStartTime = t0
        lastDemoAnalysis = 0
        demoFrameCounter = 0
        isCapturing = true
        // Sélection initiale du mug dès que sa piste est confirmée (quelques images).
        demoAutoSelectPending = true
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.demoStep() }
        }
        RunLoop.main.add(timer, forMode: .common)
        demoTimer = timer
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func updateDemoGeometry() {
        var image = Self.defaultImageSize
        if viewportSize.width >= 1, viewportSize.height >= 1 {
            image = NSize(width: (Double(viewportSize.width) * 2).rounded(),
                          height: (Double(viewportSize.height) * 2).rounded())
        }
        let aspect = image.width / image.height
        if abs(aspect - demoScene.aspect) > 0.001 {
            demoScene.aspect = aspect
            // Le repère a changé (rotation) : les pistes de mains et d'objets repartent de zéro.
            handEngine.reset()
            hands = []
            pointerReticle = nil
        }
        updateImageSize(image)
    }

    /// Bouteille simulée, posée à gauche du mug (même ligne de base).
    nonisolated private static func demoBottleBox(near cup: NRect) -> NRect {
        let w = cup.width * 0.55
        let h = cup.height * 1.5
        let cx = max(w / 2 + 0.02, cup.minX - 0.12 - w / 2)
        let cy = cup.maxY - h / 2
        return NRect(center: NPoint(x: cx, y: cy), width: w, height: h).clampedToUnit()
    }

    /// Masque simulé : l'objet (mug ou bouteille) sous le point ou recouvert par la boîte demandée.
    nonisolated private static func demoSegmentation(id: Int, box: NRect?, point: NPoint?,
                                                     cup: NRect, bottle: NRect) -> SegmentationData {
        var target: NRect?
        var isBottle = false
        if let b = box {
            let cupIoU = b.iou(cup)
            let bottleIoU = b.iou(bottle)
            if cupIoU >= bottleIoU && cupIoU > 0.1 {
                target = cup
            } else if bottleIoU > 0.1 {
                target = bottle
                isBottle = true
            }
        }
        if target == nil, let p = point ?? box?.center {
            if cup.insetBy(dx: -0.02, dy: -0.02).contains(p) {
                target = cup
            } else if bottle.insetBy(dx: -0.02, dy: -0.02).contains(p) {
                target = bottle
                isBottle = true
            }
        }
        guard let found = target else {
            return SegmentationData(id: id, box: NRect(x: 0, y: 0, width: 0, height: 0), contour: [],
                                    score: 0, source: "demo", milliseconds: 21)
        }
        let contour = isBottle ? SceneGeometry.bottle(in: found) : SceneGeometry.ellipse(in: found)
        return SegmentationData(id: id, box: found, contour: contour, score: 0.93, source: "demo", milliseconds: 21)
    }

    /// Une « image » simulée : comptée comme une image caméra, analysée selon la cadence choisie,
    /// puis passée au même traitement que les résultats Vision (détections synthétiques comprises).
    private func demoStep() {
        guard isDemo, isCapturing else { return }
        let captureTime = Self.now()
        let t = captureTime - demoStartTime

        let cupBox = demoScene.objectBox(at: t)
        let bottleBox = Self.demoBottleBox(near: cupBox)
        if demoObjectBox != cupBox { demoObjectBox = cupBox }
        if demoBottleBox != bottleBox { demoBottleBox = bottleBox }
        let attitude = demoScene.deviceAttitude(at: t)
        handleMotion(MotionService.Sample(rotationRate: attitude.rotationRate,
                                          roll: attitude.roll,
                                          pitch: attitude.pitch,
                                          timestamp: captureTime))

        guard gate.registerFrame() else { return }
        let interval = 1.0 / max(analysisRate, 1)
        guard captureTime - lastDemoAnalysis >= interval - 0.008 else { return }
        lastDemoAnalysis = captureTime
        demoFrameCounter += 1

        let started = Self.now()
        let poses = demoScene.poses(at: t)
        let detections = [
            NexusCore.Detection(classIndex: 41, label: "cup", score: 0.82, box: cupBox),
            NexusCore.Detection(classIndex: 39, label: "bottle", score: 0.67, box: bottleBox),
        ]
        var segmentation: SegmentationData?
        if let index = demoSegmentationRequests.firstIndex(where: { captureTime >= $0.due }) {
            let request = demoSegmentationRequests.remove(at: index)
            segmentation = Self.demoSegmentation(id: request.id, box: request.box, point: request.point,
                                                 cup: cupBox, bottle: bottleBox)
        }
        // Temps simulés (ordre de grandeur mesuré sur iPad Pro M4), pour le panneau Performance.
        let wobble = sin(t * 1.7)
        var timings = StageTimingData()
        timings.hands = 5.2 + 0.6 * wobble
        timings.detector = 9.1 + 0.8 * wobble
        timings.embedding = demoFrameCounter % 2 == 0 ? 6.4 + 0.5 * wobble : 0
        timings.segmentation = segmentation != nil ? 21 : 0
        timings.total = timings.hands + timings.detector + timings.embedding + timings.segmentation + 1.5
        let completed = Self.now()
        let input = FrameInput(captureTime: captureTime,
                               completedTime: completed,
                               visionMilliseconds: (completed - started) * 1000,
                               imageSize: mapperImageSize,
                               hands: poses,
                               tracking: .idle,
                               detections: detections,
                               detectorMilliseconds: timings.detector,
                               embeddings: [],
                               segmentation: segmentation,
                               timings: timings)
        process(input)

        if demoAutoSelectPending && t >= 0.6 && analysisEnabled {
            demoAutoSelectPending = false
            if currentSelectionID == nil {
                selectAt(normalized: demoScene.objectCenter(at: t))
            }
        }
    }

    // MARK: - Console et voix

    private func appendLine(_ role: ChatLine.Role, _ text: String) {
        transcript.append(ChatLine(role: role, text: text))
        if transcript.count > Self.maxTranscript {
            transcript.removeFirst(transcript.count - Self.maxTranscript)
        }
    }

    private func speak(_ text: String) {
        // v0.4 : sous-titres en profil « Salle » (sans anti-écho) → la voix de l'app serait sous-titrée.
        if captions.isListening && captions.audioProfile == .room {
            showToast("Réponse non lue : les sous-titres écoutent la salle.")
            return
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "fr-FR")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .word)
        }
        synthesizer.speak(utterance)
    }
}
