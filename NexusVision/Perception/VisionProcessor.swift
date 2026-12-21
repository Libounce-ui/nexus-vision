//
//  VisionProcessor.swift
//  Nexus Vision — couche Perception (v0.3)
//
//  Analyse des images caméra (déjà droites → orientation `.up`) ou d'une image fixe (mode photo) :
//  - poses de mains (VNDetectHumanHandPoseRequest, 2 mains max) sur la file de traitement ;
//  - EN PARALLÈLE, sur la file sérialisée du détecteur (tous les modèles Core ML, computeUnits .all) :
//      1. YOLOX-S (`ObjectDetector`) : 80 classes COCO + propositions sans classe (`classIndex == -1`,
//         label "object"), une image sur `detectorInterval` (sinon détections précédentes réutilisées) ;
//      2. SigLIP 2 (`EmbeddingEncoder`) : vecteurs des recadrages demandés (`requestEmbeddings`),
//         au plus `maxEmbeddingsPerFrame` par image, dans l'ordre de la file ;
//      3. (v0.5 : sur SA PROPRE file, voir plus bas) ;
//  - v0.5 (lot « contour ») : segmentation demandée (`Segmenter` : SAM 2.1 tiny, repli
//    VNGenerateForegroundInstanceMaskRequest) ASYNCHRONE sur `nexus.vision.segmentation` (une en vol, jamais
//    d'attente dans la boucle d'analyse) ; résultat livré par l'image analysée suivante, avec l'instant de
//    l'image segmentée (`liveContour.segmentationCaptureTime`) ;
//  - v0.5 : `liveContour` (`LiveContourEngine`) suit le contour sélectionné à CHAQUE image caméra (flux optique
//    épars), indépendamment de la cadence d'analyse ;
//  - repli de sélection (point → détection sous le point, sinon boîte du masque d'avant-plan, ou rectangle),
//    classification Apple seulement si SigLIP 2 est indisponible, filtrée (objets ayant une fiche, ni matières
//    ni scènes, jamais de personnes) ;
//  - suivi de l'objet sélectionné en repli (VNTrackObjectRequest + VNSequenceRequestHandler) ;
//  - copie réduite de l'image analysée sur demande (capture diagnostic) ;
//  - v0.4 : lecture de texte sur demande (`requestTextRecognition`) : recadrage copié sur la file de
//    traitement, OCR Vision sur une file à part (la boucle temps réel n'attend jamais l'OCR).
//  Un seul traitement en vol : les images qui arrivent pendant un traitement sont ignorées (jamais empilées).
//  Aucune image n'est conservée au-delà du traitement (sauf l'image fixe du mode photo, mise en cache
//  tant qu'elle est analysée) ; toute erreur Vision/Core ML donne un résultat partiel, jamais un crash.
//  Les modèles sont chargés hors du main thread au démarrage ; chacun absent ne désactive que sa fonction.
//

import Foundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import QuartzCore
import Vision
import NexusCore

// MARK: - Types du contrat

struct FrameResult {
    var frameID: Int
    var captureTime: Double            // secondes, horloge hôte (CMSampleBuffer PTS) ou temps fourni (photo)
    var completedTime: Double          // secondes, CACurrentMediaTime()
    var visionMilliseconds: Double     // temps Vision sur la file de traitement (hors modèles Core ML)
    var imageSize: NSize               // taille de l'image droite analysée
    var hands: [HandPose]
    var tracking: TrackingState
    var classification: ClassificationOutput?   // présent seulement à l'image où une sélection vient d'être classée
    // v0.2 — valeurs par défaut : l'initialiseur membre à membre reste compatible avec la v0.1 (mode démo).
    var detections: [NexusCore.Detection] = []  // détections de l'image, propositions comprises (classIndex −1)
    var detectorMilliseconds: Double = 0        // durée du détecteur (0 = non exécuté à cette image)
    var contour: ContourOutput? = nil           // présent à l'image où un contour demandé a été calculé
    // v0.3
    var embeddings: [EmbeddingOutput] = []
    var segmentation: SegmentationOutput? = nil
    var timings = StageTimings()
}

enum TrackingState: Equatable {
    case idle
    case tracking(selectionID: Int, box: NRect, confidence: Double)
    case lost(selectionID: Int)
}

struct ClassificationOutput {
    var selectionID: Int
    var labels: [LabelScore]
    var box: NRect
}

enum SelectionRequest {
    case point(NPoint)
    case rect(NRect)
}

/// Contour fermé de l'objet, repère image normalisé haut-gauche, ≤ 160 points.
/// `box` est la boîte DEMANDÉE (bornée à l'image) : le contour peut être stocké relativement à elle.
/// `points` vide = échec ou indisponible.
struct ContourOutput {
    var requestID: Int
    var box: NRect
    var points: [NPoint]
}

/// v0.3 — demande de vecteur SigLIP 2 pour un recadrage. `key` = id de piste (ou de demande).
struct EmbeddingRequest: Equatable {
    var key: Int
    var box: NRect
}

/// v0.3 — vecteur (768, normalisé) du recadrage demandé.
struct EmbeddingOutput: Equatable {
    var key: Int
    var box: NRect
    var vector: [Float]
}

/// v0.3 — résultat d'une segmentation demandée.
struct SegmentationOutput: Equatable {
    var id: Int
    var box: NRect                 // boîte serrée du masque (repère image normalisé haut-gauche)
    var contour: [NPoint]          // fermé, ≤ 160 points, vide = échec
    var score: Double
    var source: String             // "sam2" | "vision" ("none" en cas d'échec)
    var milliseconds: Double
}

/// v0.3 — durées par étage, en millisecondes (0 = non exécuté à cette image).
struct StageTimings: Equatable {
    var hands = 0.0, detector = 0.0, embedding = 0.0, segmentation = 0.0, total = 0.0
}

// MARK: - Processeur

final class VisionProcessor {

    // MARK: Réglages (lisibles/modifiables depuis n'importe quel thread)

    /// Analyses par seconde visées (10, 15, 30). Les images en trop sont ignorées (d'après le PTS).
    var analysisRate: Double {
        get { withLock { _analysisRate } }
        set { withLock { _analysisRate = newValue } }
    }

    /// Détection des mains active. Le suivi d'objet fonctionne indépendamment de ce réglage.
    var handsEnabled: Bool {
        get { withLock { _handsEnabled } }
        set { withLock { _handsEnabled = newValue } }
    }

    /// Inverse Gauche/Droite des mains détectées par Vision (caméra avant).
    /// (Depuis la v0.2, HandTrackingEngine recalcule la latéralité et ignore celle de Vision.)
    var mirrorsChirality: Bool {
        get { withLock { _mirrorsChirality } }
        set { withLock { _mirrorsChirality = newValue } }
    }

    /// v0.2 — détecteur d'objets actif (défaut true). Sans effet si le modèle est absent.
    var detectorEnabled: Bool {
        get { withLock { _detectorEnabled } }
        set { withLock { _detectorEnabled = newValue } }
    }

    /// v0.2 — modèle YOLOX-S chargé et utilisable.
    var detectorAvailable: Bool { withLock { _detector != nil } }

    /// v0.2 — état du détecteur en français, pour l'UI.
    var detectorStatus: String {
        withLock { currentDetectorStatus() }
    }

    /// v0.3 — SigLIP 2 chargé et utilisable.
    var embedderAvailable: Bool { withLock { _embedder != nil } }

    /// v0.3 — une segmentation peut être calculée (SAM 2 chargé, ou repli Vision sur appareil).
    var segmenterAvailable: Bool { withLock { _segmenterAvailable } }

    /// v0.3 — état des trois modèles en français (« YOLOX-S prêt · SigLIP 2 prêt · SAM 2.1 prêt »).
    var modelStatus: String {
        let base = withLock { [currentDetectorStatus(), _embedderStatus, _segmenterStatus].joined(separator: " · ") }
        return base + " · " + liveContour.statusLine   // v0.5 : contour vivant + compteurs SAM 2
    }

    /// v0.5 — contour qui suit l'objet sélectionné à chaque image caméra (thread-safe).
    let liveContour = LiveContourEngine()

    /// v0.3 — le détecteur tourne une image sur N (1…3) ; les autres images réutilisent ses détections.
    var detectorInterval: Int {
        get { withLock { _detectorInterval } }
        set { withLock { _detectorInterval = min(max(newValue, 1), 3) } }
    }

    /// v0.3 — nombre maximal de recadrages SigLIP 2 encodés par image (0…3).
    var maxEmbeddingsPerFrame: Int {
        get { withLock { _maxEmbeddingsPerFrame } }
        set { withLock { _maxEmbeddingsPerFrame = min(max(newValue, 0), 3) } }
    }

    /// Appelé sur la file de traitement ; l'appelant renvoie sur le main thread.
    var onResult: ((FrameResult) -> Void)? {
        get { withLock { _onResult } }
        set { withLock { _onResult = newValue } }
    }

    /// Appelé sur la file de traitement quand la taille de l'image analysée change (rotation, caméra, photo).
    var onImageSize: ((NSize) -> Void)? {
        get { withLock { _onImageSize } }
        set { withLock { _onImageSize = newValue } }
    }

    // MARK: Compteurs de diagnostic

    /// Images ignorées parce qu'un traitement était déjà en vol.
    var skippedBusyCount: Int { withLock { _skippedBusy } }
    /// Images ignorées par la limitation de cadence (`analysisRate`).
    var skippedThrottleCount: Int { withLock { _skippedThrottle } }
    /// Images effectivement analysées.
    var analyzedCount: Int { withLock { _analyzed } }

    // MARK: Constantes

    private enum Tuning {
        static let maxHands = 2
        static let handMinConfidence: Float = 0.3
        static let trackingLostConfidence: Float = 0.3
        static let maskBoxGrow = 1.08           // boîte issue du masque agrandie de 8 % (masque basse résolution)
        static let minBoxSide = 0.08            // taille min d'une sélection (fraction de l'image)
        static let maxBoxSide = 0.85            // taille max d'une sélection
        static let fallbackMaxArea = 0.60       // la boîte de repli ne dépasse jamais 60 % de l'image
        static let fallbackSquare = 0.22        // carré de repli : 22 % du petit côté
        static let localCropSide = 0.45         // 2e essai du masque : carré de 45 % du petit côté autour du point
        static let detectionHitMargin = 0.02    // marge autour d'une détection pour un point de sélection
        static let labelMinConfidence: Float = 0.01
        static let maxLabels = 5
        static let personAbstainConfidence: Float = 0.5   // personne dominante → on s'abstient
        static let throttleTolerance = 0.85     // tolérance de gigue sur l'intervalle entre images
        static let minTrackedSide = 0.01        // boîte suivie quasi vide → perdue
        static let minEmbeddingPixels = 4.0     // recadrage plus petit (pixels) → ignoré
        static let snapshotMaxSide: CGFloat = 1280
        static let stillMaxSide: CGFloat = 1920 // image fixe ramenée à ≤ 1920 px (même coût qu'une image caméra)
        static let snapshotTimeout = 2.0        // aucun traitement pendant ce délai → rappel avec nil
        static let maxDetectorFailures = 20     // erreurs Core ML consécutives avant d'abandonner le détecteur
        static let maxEmbedderFailures = 20     // idem pour SigLIP 2
        static let proposalObjectness = 0.35    // propositions YOLOX sans classe
    }

    /// Mots qui désignent des personnes dans la taxonomie du classifieur Apple :
    /// ces étiquettes ne sont jamais renvoyées (on ne classe jamais de personnes).
    private static let personTokens: Set<String> = [
        "people", "person", "persons", "human", "humans", "adult", "adults",
        "child", "children", "kid", "kids", "baby", "babies", "infant", "toddler",
        "teen", "teenager", "boy", "girl", "man", "men", "woman", "women",
        "portrait", "selfie", "crowd", "face", "faces", "family", "bride", "groom",
        "wedding", "couple", "senior", "elderly", "athlete", "player", "dancer",
        "audience", "spectator", "student", "students", "worker", "soldier",
    ]

    private enum LoadState { case loading, ready, failed }

    /// v0.4 — lecture de texte en attente de la prochaine image.
    private struct TextJob {
        var region: NRect
        var isWholeImage: Bool
        var mirrored: Bool
        var requestedAt: Double
        var completion: (TextReading) -> Void
    }

    /// Segmentation en attente (une seule ; une nouvelle demande remplace la précédente).
    private struct SegmentationJob {
        var id: Int
        var box: NRect?
        var positives: [NPoint]
        var negatives: [NPoint]
        /// Demande v0.2 (`requestContour`) : le résultat remplit aussi `FrameResult.contour`.
        var isContour: Bool
    }

    // MARK: État protégé par `lock`

    private let lock = NSLock()
    private var _analysisRate: Double = 15
    private var _handsEnabled = true
    private var _mirrorsChirality = false
    private var _detectorEnabled = true
    private var _detector: ObjectDetector?
    private var _detectorStatus = "Chargement de YOLOX-S…"
    private var _embedder: EmbeddingEncoder?
    private var _embedderState: LoadState = .loading
    private var _embedderStatus = "Chargement de SigLIP 2…"
    private var _segmenter: Segmenter?
    private var _segmenterAvailable = false
    private var _segmenterStatus = "Chargement de SAM 2…"
    private var _detectorInterval = 1
    private var _maxEmbeddingsPerFrame = 2
    private var _onResult: ((FrameResult) -> Void)?
    private var _onImageSize: ((NSize) -> Void)?
    private var _busy = false
    private var _lastAcceptedPTS: Double?
    private var _selectionCounter = 0
    private var _pendingSelection: (id: Int, request: SelectionRequest)?
    private var _pendingClear = false
    private var _pendingReset = false
    private var _segmentationCounter = 0
    private var _pendingSegmentation: SegmentationJob?
    private var _pendingEmbeddings: [EmbeddingRequest] = []
    private var _snapshotCounter = 0
    private var _pendingSnapshots: [Int: (CGImage?) -> Void] = [:]
    private var _textCounter = 0
    private var _pendingTextJobs: [Int: TextJob] = [:]
    private var _skippedBusy = 0
    private var _skippedThrottle = 0
    private var _analyzed = 0
    // v0.5 — segmentation asynchrone : une en vol ; résultat repris par l'image analysée suivante ; une remise à
    // zéro change la génération (résultat en vol ignoré).
    private var _segmentationInFlight = false
    private var _segmentationGeneration = 0
    private var _finishedSegmentation: FinishedSegmentation?

    private struct FinishedSegmentation {
        var job: SegmentationJob
        var output: SegmentationOutput
        var available: Bool
        var samError: String?
        var generation: Int
    }

    // MARK: État de la file de traitement (accédé uniquement sur `processingQueue`)

    private let processingQueue = DispatchQueue(label: "nexus.vision.processing", qos: .userInitiated)
    /// File sérialisée des modèles Core ML (YOLOX, SigLIP 2, SAM 2) : leurs instances ne sont utilisées que là.
    private let detectorQueue = DispatchQueue(label: "nexus.vision.detector", qos: .userInitiated)
    /// v0.4 — file de l'OCR (priorité plus basse que la boucle temps réel) ; `textReader` n'est utilisé que là.
    private let textQueue = DispatchQueue(label: "nexus.vision.text", qos: .utility)
    /// v0.5 — file de la segmentation (SAM 2 / Vision) : `Segmenter` n'est utilisé que là. Priorité un peu sous la
    /// boucle d'analyse (détecteur, mains) pour ne pas la retarder.
    private let segmentationQueue = DispatchQueue(label: "nexus.vision.segmentation",
                                                  qos: DispatchQoS(qosClass: .userInitiated, relativePriority: -8))
    private let textReader = TextReader()
    private let handRequest: VNDetectHumanHandPoseRequest
    private var classifyRequest: VNClassifyImageRequest?
    private var sequenceHandler = VNSequenceRequestHandler()
    private var trackRequest: VNTrackObjectRequest?
    private var trackedSelectionID: Int?
    private var trackingState: TrackingState = .idle
    private var lastImageSize: NSize?
    private var frameCounter = 0
    private var detectorFailures = 0
    private var embedderFailures = 0
    /// Dernières détections calculées (réutilisées quand le détecteur saute une image).
    private var lastDetections: [NexusCore.Detection]?
    private var framesSinceDetection = 0
    /// Image fixe en cours d'analyse, convertie une fois en tampon BGRA.
    private var stillCache: (image: CGImage, buffer: CVPixelBuffer)?
    /// Masque d'avant-plan Vision (repli de sélection). Thread-safe.
    private let foregroundMasker = ForegroundMasker()
    /// Contexte CoreImage partagé, sans gestion des couleurs (valeurs de pixels inchangées).
    private let ciContext = PerceptionCI.context

    // MARK: - Init

    init() {
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = Tuning.maxHands
        handRequest = request
        loadModels()
    }

    /// Chargement des modèles hors du main thread (préparation Neural Engine : jusqu'à quelques secondes),
    /// dans l'ordre YOLOX-S → SigLIP 2 → SAM 2 ; chacun est utilisable dès qu'il est prêt.
    private func loadModels() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let detector = VisionProcessor.loadDetector()
            self?.install(detector: detector.detector, status: detector.status)
            guard self != nil else { return }

            let embedder = VisionProcessor.loadEmbedder()
            self?.install(embedder: embedder.encoder, status: embedder.status)
            guard self != nil else { return }

            let segmenter = VisionProcessor.loadSegmenter()
            self?.install(segmenter: segmenter.segmenter, status: segmenter.status)
        }
    }

    private static func loadDetector() -> (detector: ObjectDetector?, status: String) {
        guard ObjectDetector.bundledModelURL() != nil else { return (nil, "YOLOX-S absent — repli Vision") }
        guard let detector = ObjectDetector() else { return (nil, "Modèle illisible (YOLOXs)") }
        detector.decoder.proposalObjectness = Tuning.proposalObjectness
        return (detector, "YOLOX-S prêt")
    }

    private static func loadEmbedder() -> (encoder: EmbeddingEncoder?, status: String) {
        guard let url = EmbeddingEncoder.bundledModelURL() else {
            return (nil, "SigLIP 2 absent — noms limités aux 80 classes")
        }
        do {
            let encoder = try EmbeddingEncoder(url: url)
            return (encoder, "SigLIP 2 prêt")
        } catch {
            return (nil, "SigLIP 2 illisible : \(PerceptionModelError.describe(error))")
        }
    }

    private static func loadSegmenter() -> (segmenter: Segmenter, status: String) {
        var engine: SAM2Engine?
        var status: String
        if SAM2Engine.modelURLs() == nil {
            status = ForegroundMasker.isSupported ? "SAM 2 absent — contour Vision"
                                                  : "SAM 2 absent — pas de contour sur simulateur"
        } else {
            do {
                engine = try SAM2Engine()
                status = "SAM 2.1 prêt"
            } catch {
                let reason = PerceptionModelError.describe(error)
                status = ForegroundMasker.isSupported ? "SAM 2 illisible (\(reason)) — contour Vision"
                                                      : "SAM 2 illisible (\(reason))"
            }
        }
        return (Segmenter(sam: engine), status)
    }

    private func install(detector: ObjectDetector?, status: String) {
        withLock {
            _detector = detector
            _detectorStatus = status
        }
    }

    private func install(embedder: EmbeddingEncoder?, status: String) {
        withLock {
            _embedder = embedder
            _embedderState = embedder != nil ? .ready : .failed
            _embedderStatus = status
            if embedder == nil { _pendingEmbeddings = [] }
        }
    }

    private func install(segmenter: Segmenter, status: String) {
        let available = segmenter.isAvailable
        withLock {
            _segmenter = segmenter
            _segmenterAvailable = available
            _segmenterStatus = status
        }
    }

    /// À appeler sous verrou.
    private func currentDetectorStatus() -> String {
        if _detector != nil && !_detectorEnabled { return "YOLOX-S en pause" }
        return _detectorStatus
    }

    // MARK: - API du contrat

    /// Appelé depuis la file vidéo. Ignore l'image si un traitement est en vol ou si la cadence
    /// visée est dépassée ; sinon la confie à la file de traitement.
    func process(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsSeconds = CMTimeGetSeconds(pts)
        // PTS = horloge hôte, comparable à CACurrentMediaTime().
        let captureTime = (pts.isValid && ptsSeconds.isFinite) ? ptsSeconds : CACurrentMediaTime()

        // v0.5 : le contour vivant voit CHAQUE image (il ignore celle-ci s'il est occupé ou sans cible).
        liveContour.offer(pixelBuffer, captureTime: captureTime)

        let accepted: Bool = withLock {
            if _busy {
                _skippedBusy += 1
                return false
            }
            let rate = min(max(_analysisRate.isFinite ? _analysisRate : 15, 1), 60)
            let minInterval = 1.0 / rate
            if let last = _lastAcceptedPTS {
                let dt = captureTime - last
                // dt < 0 : horloge repartie (changement de caméra) → on accepte et on repart de là.
                if dt >= 0 && dt < minInterval * Tuning.throttleTolerance {
                    _skippedThrottle += 1
                    return false
                }
            }
            _busy = true
            _lastAcceptedPTS = captureTime
            return true
        }
        guard accepted else { return }

        processingQueue.async { [weak self] in
            guard let self = self else { return }
            autoreleasepool {
                self.analyze(pixelBuffer: pixelBuffer, captureTime: captureTime)
            }
            self.withLock {
                self._busy = false
                self._analyzed += 1
            }
        }
    }

    /// Mode photo : analyse une image fixe DÉJÀ DROITE (orientation .up) avec le même pipeline
    /// (mains, détecteur, vecteurs, segmentation, repli, suivi). `time` monotone, repris dans `captureTime`.
    /// Ignorée si un traitement est en vol (l'appelant boucle à la cadence d'analyse) ; les demandes de
    /// vecteurs restantes sont servies au fil des passages successifs.
    /// L'image est ramenée à ≤ 1920 px de grand côté : `imageSize` est alors la taille réduite.
    func processStill(_ image: CGImage, time: Double) {
        let accepted: Bool = withLock {
            if _busy {
                _skippedBusy += 1
                return false
            }
            _busy = true
            return true
        }
        guard accepted else { return }

        processingQueue.async { [weak self] in
            guard let self = self else { return }
            autoreleasepool {
                if let buffer = self.stillBuffer(for: image) {
                    self.analyze(pixelBuffer: buffer, captureTime: time)
                }
            }
            self.withLock {
                self._busy = false
                self._analyzed += 1
            }
        }
    }

    /// Demande une sélection, traitée à l'image suivante. Retourne le nouvel identifiant.
    func select(_ request: SelectionRequest) -> Int {
        withLock {
            _selectionCounter += 1
            _pendingSelection = (_selectionCounter, request)
            return _selectionCounter
        }
    }

    /// v0.3 — remplace la file des vecteurs à calculer ; servis au fil des images (≤ maxEmbeddingsPerFrame
    /// par image, dans l'ordre). Ignoré (file vidée) si SigLIP 2 est indisponible.
    func requestEmbeddings(_ requests: [EmbeddingRequest]) {
        withLock {
            if _embedderState == .failed {
                _pendingEmbeddings = []
            } else {
                _pendingEmbeddings = requests
            }
        }
    }

    /// v0.3 — segmente à l'image suivante l'objet désigné par une boîte et/ou des points (positifs : sur
    /// l'objet ; négatifs : à exclure, ex. doigts). Une seule demande en attente : une nouvelle demande
    /// (segmentation ou contour) remplace la précédente, qui ne recevra pas de réponse.
    /// Échec/indisponible → `SegmentationOutput` au contour vide.
    func requestSegmentation(box: NRect?, positives: [NPoint], negatives: [NPoint]) -> Int {
        withLock {
            _segmentationCounter += 1
            _pendingSegmentation = SegmentationJob(id: _segmentationCounter, box: box, positives: positives,
                                                   negatives: negatives, isContour: false)
            return _segmentationCounter
        }
    }

    /// v0.2 — calcule à l'image suivante le contour de l'objet dans `box` (point sous le doigt facultatif).
    /// Passe par la segmentation : le résultat remplit `contour` ET `segmentation` (même identifiant).
    /// Une nouvelle demande remplace la précédente. Échec → `ContourOutput` aux points vides.
    func requestContour(box: NRect, point: NPoint?) -> Int {
        withLock {
            _segmentationCounter += 1
            _pendingSegmentation = SegmentationJob(id: _segmentationCounter, box: box,
                                                   positives: point.map { [$0] } ?? [],
                                                   negatives: [], isContour: true)
            return _segmentationCounter
        }
    }

    /// v0.2 — copie réduite (≤ 1280 px) de la prochaine image analysée. Rappel sur la file de traitement.
    /// Si aucune image n'est analysée dans les 2 s (caméra arrêtée), rappel avec nil.
    func requestSnapshot(_ completion: @escaping (CGImage?) -> Void) {
        let token: Int = withLock {
            _snapshotCounter += 1
            _pendingSnapshots[_snapshotCounter] = completion
            return _snapshotCounter
        }
        processingQueue.asyncAfter(deadline: .now() + Tuning.snapshotTimeout) { [weak self] in
            guard let self = self else { return }
            let expired = self.withLock { self._pendingSnapshots.removeValue(forKey: token) }
            expired?(nil)
        }
    }

    /// v0.4 — lit le texte (OCR précis, français + anglais) sur la PROCHAINE image analysée (caméra ou
    /// photo) : dans `box` agrandie de 10 %, ou dans toute l'image si `box` est nil. `mirrored` : l'image
    /// analysée est en miroir (caméra avant) → le recadrage est remis à l'endroit avant lecture.
    /// Le recadrage est copié sur la file de traitement (le tampon caméra est rendu aussitôt), l'OCR tourne
    /// sur une file à part ; aucune image n'est conservée. Rappel sur cette file (jamais le main thread).
    /// Aucune image analysée dans les 2 s (caméra arrêtée, mode démo) → `TextReading.failed`.
    func requestTextRecognition(box: NRect?, mirrored: Bool = false,
                                completion: @escaping (TextReading) -> Void) {
        let region = TextReader.readRegion(for: box)
        let requestedAt = CACurrentMediaTime()
        let job = TextJob(region: region, isWholeImage: box == nil || region == .unit, mirrored: mirrored,
                          requestedAt: requestedAt, completion: completion)
        let token: Int = withLock {
            _textCounter += 1
            _pendingTextJobs[_textCounter] = job
            return _textCounter
        }
        processingQueue.asyncAfter(deadline: .now() + Tuning.snapshotTimeout) { [weak self] in
            guard let self = self else { return }
            let expired = self.withLock { self._pendingTextJobs.removeValue(forKey: token) }
            guard let job = expired else { return }
            job.completion(.failed("Aucune image analysée : la caméra est arrêtée ou en pause.",
                                   region: job.region, isWholeImage: job.isWholeImage,
                                   milliseconds: (CACurrentMediaTime() - job.requestedAt) * 1000))
        }
    }

    /// Oublie la sélection de repli (en attente ou suivie). Ne touche pas aux contours/vecteurs demandés.
    func clearSelection() {
        withLock {
            _pendingSelection = nil
            _pendingClear = true
        }
        // Applique aussi hors flux d'images (ex. caméra arrêtée) pour libérer le suivi.
        processingQueue.async { [weak self] in
            self?.applyPendingClearOrReset()
        }
    }

    /// Vide tout l'état : sélection, piste, séquence, cadence, taille d'image, demandes en attente
    /// (contour, segmentation, vecteurs), détections mémorisées, image fixe.
    func reset() {
        withLock {
            _pendingSelection = nil
            _pendingSegmentation = nil
            _pendingEmbeddings = []
            _pendingClear = true
            _pendingReset = true
            _lastAcceptedPTS = nil
            _segmentationGeneration += 1      // v0.5 : segmentation en vol ignorée
            _finishedSegmentation = nil
        }
        liveContour.clear()                   // v0.5 : cible, historique et image précédente purgés
        processingQueue.async { [weak self] in
            self?.applyPendingClearOrReset()
        }
    }

    // MARK: - Traitement (file de traitement)

    /// Résultats des modèles Core ML, remplis sur `detectorQueue`, lus après `DispatchGroup.wait()`.
    private final class CoreMLOutcome {
        var detections: [NexusCore.Detection] = []
        var detectorMilliseconds: Double = 0
        var detectorError: Error?
        var embeddings: [EmbeddingOutput] = []
        var embeddingMilliseconds: Double = 0
        var embeddingError: Error?
        var embeddingSuccesses = 0
    }

    /// Travail pris sous verrou au début d'une image.
    private struct PendingWork {
        var selection: (id: Int, request: SelectionRequest)?
        var hands: Bool
        var mirror: Bool
        var detector: ObjectDetector?
        var detectorInterval: Int
        var embedder: EmbeddingEncoder?
        var embeddings: [EmbeddingRequest]
        var segmenter: Segmenter?
        var segmentation: SegmentationJob?
        var snapshots: [Int: (CGImage?) -> Void]
        var textJobs: [Int: TextJob]
    }

    private func takePendingWork() -> PendingWork {
        withLock { () -> PendingWork in
            let selection = _pendingSelection
            _pendingSelection = nil

            // Segmentation : prise seulement quand le segmenteur est chargé (sinon elle attend) et qu'aucune
            // n'est en vol (v0.5 : asynchrone, une à la fois ; une nouvelle demande remplace celle qui attend).
            var segmentation: SegmentationJob?
            if _segmenter != nil && !_segmentationInFlight {
                segmentation = _pendingSegmentation
                _pendingSegmentation = nil
                if segmentation != nil { _segmentationInFlight = true }
            }

            // Vecteurs : file FIFO, au plus N par image ; vidée si SigLIP 2 est indisponible.
            var embeddings: [EmbeddingRequest] = []
            if _embedder != nil {
                var n = min(max(_maxEmbeddingsPerFrame, 0), _pendingEmbeddings.count)
                // v0.5 : un recadrage serré et son large (même clé, consécutifs) partent sur la MÊME image
                // (fusion des probabilités dans `SceneCoordinator`) : jamais coupés en deux.
                if n > 0, n < _pendingEmbeddings.count, _pendingEmbeddings[n - 1].key == _pendingEmbeddings[n].key {
                    n += 1
                }
                if n > 0 {
                    embeddings = Array(_pendingEmbeddings.prefix(n))
                    _pendingEmbeddings.removeFirst(n)
                }
            } else if _embedderState == .failed {
                _pendingEmbeddings = []
            }

            let snapshots = _pendingSnapshots
            _pendingSnapshots = [:]
            let textJobs = _pendingTextJobs
            _pendingTextJobs = [:]
            return PendingWork(selection: selection,
                               hands: _handsEnabled,
                               mirror: _mirrorsChirality,
                               detector: _detectorEnabled ? _detector : nil,
                               detectorInterval: min(max(_detectorInterval, 1), 3),
                               embedder: _embedder,
                               embeddings: embeddings,
                               segmenter: _segmenter,
                               segmentation: segmentation,
                               snapshots: snapshots,
                               textJobs: textJobs)
        }
    }

    private func analyze(pixelBuffer: CVPixelBuffer, captureTime: Double) {
        let frameStart = CACurrentMediaTime()
        frameCounter += 1
        let frameID = frameCounter

        // 1) Commandes en attente (effacement/remise à zéro, puis sélection, demandes, capture).
        applyPendingClearOrReset()
        let pending = takePendingWork()

        // 2) Taille de l'image droite ; un changement (rotation, caméra, photo) invalide la piste et les
        //    détections mémorisées.
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let imageSize = NSize(width: Double(width), height: Double(height))
        if lastImageSize != imageSize {
            let hadSize = lastImageSize != nil
            lastImageSize = imageSize
            lastDetections = nil
            framesSinceDetection = 0
            if hadSize, let id = trackedSelectionID {
                stopTracking(then: .lost(selectionID: id))
            } else if hadSize {
                sequenceHandler = VNSequenceRequestHandler()
            }
            onImageSize?(imageSize)
        }

        let source = CIImage(cvPixelBuffer: pixelBuffer)

        // 3) Modèles Core ML sur leur file sérialisée, EN PARALLÈLE des mains.
        var runDetector = false
        if pending.detector != nil {
            runDetector = lastDetections == nil || framesSinceDetection + 1 >= pending.detectorInterval
        } else {
            lastDetections = nil
            framesSinceDetection = 0
        }
        // v0.5 : la segmentation part sur sa propre file (jamais attendue ici).
        if let job = pending.segmentation, let segmenter = pending.segmenter {
            startSegmentation(job, segmenter: segmenter, source: source, width: width, height: height,
                              captureTime: captureTime)
        }
        let group = DispatchGroup()
        let outcome = CoreMLOutcome()
        if runDetector || !pending.embeddings.isEmpty {
            let detector = runDetector ? pending.detector : nil
            let embedder = pending.embedder
            let embeddingRequests = pending.embeddings
            group.enter()
            detectorQueue.async {
                autoreleasepool {
                    VisionProcessor.runCoreML(outcome: outcome, pixelBuffer: pixelBuffer, source: source,
                                              width: width, height: height, detector: detector,
                                              embedder: embedder, embeddingRequests: embeddingRequests)
                }
                group.leave()
            }
        }

        var visionSeconds = 0.0
        var stepStart = CACurrentMediaTime()
        let imageHandler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])

        // 4) Mains.
        var hands: [HandPose] = []
        var handsMilliseconds = 0.0
        if pending.hands {
            hands = detectHands(with: imageHandler)
            if pending.mirror {
                hands = hands.map { pose in
                    var p = pose
                    switch p.chirality {
                    case .left: p.chirality = .right
                    case .right: p.chirality = .left
                    case .unknown: break
                    }
                    return p
                }
            }
            handsMilliseconds = (CACurrentMediaTime() - stepStart) * 1000
        }

        // 5) Attente des modèles (jamais plus d'une image en vol : pas d'empilement).
        visionSeconds += CACurrentMediaTime() - stepStart
        group.wait()
        stepStart = CACurrentMediaTime()

        // 6) Détections : nouvelles, ou réutilisées si le détecteur a sauté cette image.
        var detections: [NexusCore.Detection] = []
        var detectorMilliseconds = 0.0
        if pending.detector != nil {
            if runDetector {
                noteDetectorOutcome(error: outcome.detectorError)
                detectorMilliseconds = outcome.detectorMilliseconds
                framesSinceDetection = 0
                if outcome.detectorError == nil {
                    detections = outcome.detections
                    lastDetections = detections
                } else {
                    lastDetections = nil
                }
            } else {
                detections = lastDetections ?? []
                framesSinceDetection += 1
            }
        }
        if !pending.embeddings.isEmpty {
            noteEmbedderOutcome(error: outcome.embeddingError, successes: outcome.embeddingSuccesses)
        }

        // 7) Segmentation terminée depuis l'image précédente (v0.5 : asynchrone, calculée sur une image
        //    antérieure) ; contour v0.2 si la demande venait de `requestContour`.
        let finished = takeFinishedSegmentation()
        if let f = finished {
            noteSegmenterOutcome(available: f.available, samError: f.samError)
        }
        var segmentation = finished?.output
        var contour: ContourOutput?
        if let job = finished?.job, job.isContour, let seg = segmentation {
            let requested = (job.box ?? seg.box).clampedToUnit()
            contour = ContourOutput(requestID: job.id, box: requested, points: seg.contour)
        }

        // 8) Nouvelle sélection de repli : boîte, étiquettes, initialisation du suivi.
        var classification: ClassificationOutput?
        var selectionStartedThisFrame = false
        if let selection = pending.selection {
            let resolved = resolveSelection(for: selection.request, imageSize: imageSize, source: source,
                                            detections: detections)
            var labels = resolved.preferred
            // Classification Apple (matières/scènes exclues) seulement sans SigLIP 2 : sinon le nom précis
            // vient des vecteurs (`requestEmbeddings`) calculés par l'appelant.
            if pending.embedder == nil {
                let apple = classify(box: resolved.box, handler: imageHandler)
                for label in apple where labels.count < Tuning.maxLabels {
                    if !labels.contains(where: { $0.identifier == label.identifier }) {
                        labels.append(label)
                    }
                }
            }
            classification = ClassificationOutput(selectionID: selection.id, labels: labels, box: resolved.box)
            startTracking(selectionID: selection.id, box: resolved.box)
            selectionStartedThisFrame = true
        }

        // 9) Suivi (indépendant de `handsEnabled`).
        updateTracking(pixelBuffer: pixelBuffer, firstFrame: selectionStartedThisFrame)
        visionSeconds += CACurrentMediaTime() - stepStart

        // 10) Copie réduite demandée (hors mesure Vision).
        if !pending.snapshots.isEmpty {
            let image = makeSnapshot(source)
            for (_, completion) in pending.snapshots.sorted(by: { $0.key < $1.key }) {
                completion(image)
            }
        }

        // 10 bis) v0.4 — lecture de texte : recadrage copié ici (quelques ms), OCR sur sa propre file.
        if !pending.textJobs.isEmpty {
            startTextRecognition(pending.textJobs, source: source)
        }

        // 11) Publication. Si un effacement est arrivé pendant le traitement, on ne republie pas l'ancienne
        //     piste ; une remise à zéro annule aussi les résultats des demandes.
        var tracking = trackingState
        var embeddings = outcome.embeddings
        let (clearedMeanwhile, resetMeanwhile) = withLock { (_pendingClear || _pendingReset, _pendingReset) }
        if clearedMeanwhile {
            tracking = .idle
            classification = nil
        }
        if resetMeanwhile {
            contour = nil
            segmentation = nil
            embeddings = []
        }

        var timings = StageTimings()
        timings.hands = handsMilliseconds
        timings.detector = detectorMilliseconds
        timings.embedding = outcome.embeddingMilliseconds
        timings.segmentation = finished?.output.milliseconds ?? 0   // v0.5 : hors `total` (autre file)
        let completed = CACurrentMediaTime()
        timings.total = (completed - frameStart) * 1000

        var result = FrameResult(frameID: frameID,
                                 captureTime: captureTime,
                                 completedTime: completed,
                                 visionMilliseconds: visionSeconds * 1000,
                                 imageSize: imageSize,
                                 hands: hands,
                                 tracking: tracking,
                                 classification: classification)
        result.detections = detections
        result.detectorMilliseconds = detectorMilliseconds
        result.contour = contour
        result.embeddings = embeddings
        result.segmentation = segmentation
        result.timings = timings
        onResult?(result)
    }

    /// v0.4 — copie les recadrages (file de traitement) puis lance l'OCR sur `textQueue`.
    private func startTextRecognition(_ jobs: [Int: TextJob], source: CIImage) {
        let reader = textReader
        for (_, job) in jobs.sorted(by: { $0.key < $1.key }) {
            let crop = TextReader.makeCrop(source: source, region: job.region, mirrored: job.mirrored,
                                           context: ciContext)
            textQueue.async {
                autoreleasepool {
                    let reading: TextReading
                    if let crop = crop {
                        var read = reader.recognize(crop: crop, region: job.region, isWholeImage: job.isWholeImage,
                                                    mirrored: job.mirrored, requestedAt: job.requestedAt)
                        read.image = ReadingImage(image: crop)   // v0.5 ia-locale (RAM seulement)
                        reading = read
                    } else {
                        reading = .failed("Zone trop petite pour lire du texte : rapprochez l'objet.",
                                          region: job.region, isWholeImage: job.isWholeImage,
                                          milliseconds: (CACurrentMediaTime() - job.requestedAt) * 1000)
                    }
                    job.completion(reading)
                }
            }
        }
    }

    /// Exécuté sur `detectorQueue` : détecteur, puis vecteurs (v0.5 : la segmentation a sa propre file). Ne lève
    /// jamais.
    private static func runCoreML(outcome: CoreMLOutcome, pixelBuffer: CVPixelBuffer, source: CIImage,
                                  width: Int, height: Int, detector: ObjectDetector?,
                                  embedder: EmbeddingEncoder?, embeddingRequests: [EmbeddingRequest]) {
        if let detector = detector {
            let start = CACurrentMediaTime()
            do {
                outcome.detections = try detector.detect(pixelBuffer: pixelBuffer)
            } catch {
                outcome.detectorError = error
            }
            outcome.detectorMilliseconds = (CACurrentMediaTime() - start) * 1000
        }

        if let embedder = embedder, !embeddingRequests.isEmpty {
            let start = CACurrentMediaTime()
            for request in embeddingRequests {
                let box = request.box.clampedToUnit()
                guard box.isValid,
                      box.width * Double(width) >= Tuning.minEmbeddingPixels,
                      box.height * Double(height) >= Tuning.minEmbeddingPixels else { continue }
                do {
                    let vector = try embedder.embed(source: source, imageWidth: width, imageHeight: height, box: box)
                    outcome.embeddings.append(EmbeddingOutput(key: request.key, box: box, vector: vector))
                    outcome.embeddingSuccesses += 1
                } catch {
                    outcome.embeddingError = error
                }
            }
            outcome.embeddingMilliseconds = (CACurrentMediaTime() - start) * 1000
        }
    }

    /// v0.5 — lance la segmentation sur `segmentationQueue` (l'image reste retenue le temps du calcul). Le
    /// résultat est repris par `takeFinishedSegmentation` à l'image analysée suivante.
    private func startSegmentation(_ job: SegmentationJob, segmenter: Segmenter, source: CIImage, width: Int,
                                   height: Int, captureTime: Double) {
        let generation = withLock { _segmentationGeneration }
        let live = liveContour
        live.noteSegmentation(id: job.id, captureTime: captureTime)
        segmentationQueue.async { [weak self] in
            var finished: FinishedSegmentation?
            autoreleasepool {
                let start = CACurrentMediaTime()
                let prompt = SegmentationPrompt(box: job.box, positives: job.positives, negatives: job.negatives)
                let r = segmenter.segment(source: source, imageWidth: width, imageHeight: height, prompt: prompt)
                let ms = (CACurrentMediaTime() - start) * 1000
                let output = SegmentationOutput(id: job.id, box: r.box, contour: r.contour, score: r.score,
                                                source: r.source, milliseconds: ms)
                live.updateSegmentationCounters(segmenter.counters)
                finished = FinishedSegmentation(job: job, output: output, available: segmenter.isAvailable,
                                                samError: segmenter.samAvailable ? nil : segmenter.lastSAMError,
                                                generation: generation)
            }
            guard let self = self else { return }
            self.withLock {
                self._segmentationInFlight = false
                if let f = finished, f.generation == self._segmentationGeneration {
                    self._finishedSegmentation = f
                }
            }
        }
    }

    /// v0.5 — segmentation terminée (une seule gardée ; nil si aucune ou annulée par une remise à zéro).
    private func takeFinishedSegmentation() -> FinishedSegmentation? {
        withLock { () -> FinishedSegmentation? in
            let f = _finishedSegmentation
            _finishedSegmentation = nil
            guard let finished = f, finished.generation == _segmentationGeneration else { return nil }
            return finished
        }
    }

    /// Applique un effacement / une remise à zéro en attente. Idempotent. File de traitement.
    private func applyPendingClearOrReset() {
        let (clear, reset) = withLock { () -> (Bool, Bool) in
            let c = _pendingClear, r = _pendingReset
            _pendingClear = false
            _pendingReset = false
            return (c, r)
        }
        if clear || reset {
            stopTracking(then: .idle)
        }
        if reset {
            lastImageSize = nil
            lastDetections = nil
            framesSinceDetection = 0
            stillCache = nil
        }
    }

    /// Erreurs Core ML du détecteur : après trop d'échecs consécutifs, il est abandonné
    /// (l'app continue en repli et l'affiche). File de traitement.
    private func noteDetectorOutcome(error: Error?) {
        if let error = error {
            detectorFailures += 1
            let message = PerceptionModelError.describe(error)
            let giveUp = detectorFailures >= Tuning.maxDetectorFailures
            withLock {
                if giveUp {
                    _detector = nil
                    _detectorStatus = "Détecteur arrêté : \(message)"
                } else {
                    _detectorStatus = "Erreur YOLOX-S : \(message)"
                }
            }
        } else if detectorFailures > 0 {
            detectorFailures = 0
            withLock {
                if _detector != nil { _detectorStatus = "YOLOX-S prêt" }
            }
        }
    }

    /// Erreurs de SigLIP 2 : abandon après trop d'échecs consécutifs (l'app garde les noms du détecteur).
    private func noteEmbedderOutcome(error: Error?, successes: Int) {
        if successes > 0 {
            if embedderFailures > 0 {
                embedderFailures = 0
                withLock {
                    if _embedder != nil { _embedderStatus = "SigLIP 2 prêt" }
                }
            }
            return
        }
        guard let error = error else { return }
        embedderFailures += 1
        let message = PerceptionModelError.describe(error)
        let giveUp = embedderFailures >= Tuning.maxEmbedderFailures
        withLock {
            if giveUp {
                _embedder = nil
                _embedderState = .failed
                _pendingEmbeddings = []
                _embedderStatus = "SigLIP 2 arrêté : \(message)"
            } else {
                _embedderStatus = "Erreur SigLIP 2 : \(message)"
            }
        }
    }

    /// SAM 2 abandonné après des erreurs répétées → repli Vision (ou plus de contour sur simulateur).
    private func noteSegmenterOutcome(available: Bool, samError: String?) {
        withLock {
            _segmenterAvailable = available
            if let message = samError {
                let fallback = ForegroundMasker.isSupported ? " — contour Vision" : ""
                _segmenterStatus = "SAM 2 arrêté : \(message)\(fallback)"
            }
        }
    }

    // MARK: Mains

    private func detectHands(with handler: VNImageRequestHandler) -> [HandPose] {
        do {
            try handler.perform([handRequest])
        } catch {
            return []
        }
        let observations: [VNHumanHandPoseObservation] = Self.observations(of: handRequest)
        return observations.compactMap {
            VisionConvert.handPose(from: $0, minConfidence: Tuning.handMinConfidence)
        }
    }

    // MARK: Sélection de repli

    /// Boîte de l'objet sélectionné (repère cœur) et étiquettes prioritaires (détection YOLOX éventuelle).
    private func resolveSelection(for request: SelectionRequest, imageSize: NSize, source: CIImage,
                                  detections: [NexusCore.Detection]) -> (box: NRect, preferred: [LabelScore]) {
        switch request {
        case .rect(let r):
            let box = Self.makeRect(minX: min(r.minX, r.maxX), minY: min(r.minY, r.maxY),
                                    maxX: max(r.minX, r.maxX), maxY: max(r.minY, r.maxY))
            return (Self.constrained(Self.fittedInUnit(box)), [])

        case .point(let raw):
            let point = NPoint(x: Self.clamp01(raw.x), y: Self.clamp01(raw.y))

            // a) Une détection de cette image contient le point : on la prend (étiquette seulement si
            //    elle est classée ; une proposition sans classe ne donne qu'une boîte).
            if let hit = Self.smallestDetection(containing: point, in: detections) {
                let box = Self.capArea(Self.constrained(hit.box.clampedToUnit()),
                                       maxArea: Tuning.fallbackMaxArea, around: point)
                let labels = hit.classIndex >= 0 ? [LabelScore(identifier: hit.label, confidence: hit.score)] : []
                return (box, labels)
            }

            // b) Boîte serrée du masque d'avant-plan sous le point.
            if let box = foregroundBox(at: point, source: source, imageSize: imageSize) {
                return (box, [])
            }

            // c) Carré de repli centré sur le point.
            return (Self.fallbackSquare(at: point, imageSize: imageSize), [])
        }
    }

    /// Boîte de l'instance d'avant-plan sous le point : image entière d'abord, puis carré local autour
    /// du point (objets lointains/petits que l'image entière ne sépare pas). Jamais plus de 60 % de l'image.
    private func foregroundBox(at point: NPoint, source: CIImage, imageSize: NSize) -> NRect? {
        var oversized: NRect?

        // 1) Image entière.
        if let map = foregroundMasker.instanceMap(source: source, imageSize: imageSize, region: NRect.unit) {
            let label = map.label(near: point)
            if label != 0, let raw = map.boundingBox(of: label) {
                let box = Self.constrained(Self.fittedInUnit(Self.scaled(raw, by: Tuning.maskBoxGrow)))
                if box.area <= Tuning.fallbackMaxArea {
                    return box
                }
                oversized = box
            }
        }

        // 2) Carré local autour du point.
        let iw = max(imageSize.width, 1), ih = max(imageSize.height, 1)
        let side = Tuning.localCropSide * min(iw, ih)
        let local = Self.fittedInUnit(Self.makeRect(minX: point.x - side / iw / 2, minY: point.y - side / ih / 2,
                                                    maxX: point.x + side / iw / 2, maxY: point.y + side / ih / 2))
        if let map = foregroundMasker.instanceMap(source: source, imageSize: imageSize, region: local) {
            let label = map.label(near: point)
            if label != 0, let raw = map.boundingBox(of: label) {
                let box = Self.constrained(Self.fittedInUnit(Self.scaled(raw, by: Tuning.maskBoxGrow)))
                return Self.capArea(box, maxArea: Tuning.fallbackMaxArea, around: point)
            }
        }

        // 3) Instance trop grande de l'image entière : réduite autour du point.
        if let box = oversized {
            return Self.capArea(box, maxArea: Tuning.fallbackMaxArea, around: point)
        }
        return nil
    }

    /// Classification générique de la zone (repli sans SigLIP 2) : top 5, uniquement des OBJETS ayant une
    /// fiche (`KnowledgeBase.isObjectLabel`), jamais de matières ni de scènes
    /// (`KnowledgeBase.materialAndSceneWords`), jamais de personnes. Vide en cas d'erreur.
    private func classify(box: NRect, handler: VNImageRequestHandler) -> [LabelScore] {
        let request: VNClassifyImageRequest
        if let existing = classifyRequest {
            request = existing
        } else {
            request = VNClassifyImageRequest()
            classifyRequest = request
        }
        let roi = VisionConvert.toVision(box).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !roi.isNull, roi.width > 0.001, roi.height > 0.001 else { return [] }
        request.regionOfInterest = roi

        do {
            try handler.perform([request])
        } catch {
            return []
        }
        let observations: [VNClassificationObservation] = Self.observations(of: request)

        // Une personne domine la zone : on s'abstient complètement.
        if observations.contains(where: { $0.confidence >= Tuning.personAbstainConfidence && Self.isPersonLabel($0.identifier) }) {
            return []
        }

        let knowledge = KnowledgeBase.shared
        return observations
            .filter { $0.confidence > Tuning.labelMinConfidence
                && !Self.isPersonLabel($0.identifier)
                && !Self.isMaterialOrScene($0.identifier)
                && knowledge.isObjectLabel($0.identifier) }
            .sorted { $0.confidence > $1.confidence }
            .prefix(Tuning.maxLabels)
            .map { LabelScore(identifier: $0.identifier, confidence: Double($0.confidence)) }
    }

    // MARK: Suivi

    private func startTracking(selectionID: Int, box: NRect) {
        // Nouvelle sélection : on abandonne toute piste précédente (nouvelle séquence).
        stopTracking(then: .idle)
        let initial = VNDetectedObjectObservation(boundingBox: VisionConvert.toVision(box))
        let request = VNTrackObjectRequest(detectedObjectObservation: initial)
        request.trackingLevel = .accurate
        trackRequest = request
        trackedSelectionID = selectionID
        trackingState = .tracking(selectionID: selectionID, box: box, confidence: 1.0)
    }

    private func updateTracking(pixelBuffer: CVPixelBuffer, firstFrame: Bool) {
        guard let request = trackRequest, let id = trackedSelectionID else { return }
        do {
            try sequenceHandler.perform([request], on: pixelBuffer, orientation: .up)
        } catch {
            // À l'image de sélection, on garde la boîte initiale ; ensuite, erreur = piste perdue.
            if !firstFrame { stopTracking(then: .lost(selectionID: id)) }
            return
        }
        let results: [VNDetectedObjectObservation] = Self.observations(of: request)
        guard let observation = results.first else {
            if !firstFrame { stopTracking(then: .lost(selectionID: id)) }
            return
        }
        let box = VisionConvert.toCore(observation.boundingBox).clampedToUnit()
        let usable = observation.confidence >= Tuning.trackingLostConfidence
            && (box.maxX - box.minX) > Tuning.minTrackedSide
            && (box.maxY - box.minY) > Tuning.minTrackedSide
        if usable {
            request.inputObservation = observation
            trackingState = .tracking(selectionID: id, box: box, confidence: Double(observation.confidence))
        } else if firstFrame {
            // Initialisation peu fiable : on garde la boîte de départ, on jugera à l'image suivante.
            return
        } else {
            // Confiance < 0.3 → perdue ; jamais de réattribution automatique.
            stopTracking(then: .lost(selectionID: id))
        }
    }

    /// Arrête le suivi et libère la séquence (nouveau handler → trackers Vision libérés).
    private func stopTracking(then state: TrackingState) {
        if let request = trackRequest {
            request.isLastFrame = true
        }
        trackRequest = nil
        trackedSelectionID = nil
        sequenceHandler = VNSequenceRequestHandler()
        trackingState = state
    }

    // MARK: Images (photo, capture)

    /// Copie réduite (≤ 1280 px de grand côté) de l'image analysée, en sRGB 8 bits. nil si échec.
    private func makeSnapshot(_ source: CIImage) -> CGImage? {
        let extent = source.extent
        guard extent.width > 0, extent.height > 0, extent.width.isFinite, extent.height.isFinite else { return nil }
        let scale = min(1, Tuning.snapshotMaxSide / max(extent.width, extent.height))
        let image = source
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rect = CGRect(x: 0, y: 0,
                          width: (extent.width * scale).rounded(.down),
                          height: (extent.height * scale).rounded(.down))
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        return ciContext.createCGImage(image, from: rect, format: .RGBA8,
                                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    /// Tampon BGRA de l'image fixe (converti une seule fois tant que la même image est analysée).
    private func stillBuffer(for image: CGImage) -> CVPixelBuffer? {
        if let cached = stillCache, cached.image === image { return cached.buffer }
        stillCache = nil
        guard image.width > 0, image.height > 0 else { return nil }
        let longSide = CGFloat(max(image.width, image.height))
        let scale = min(1, Tuning.stillMaxSide / longSide)
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))

        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        var created: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &created) == kCVReturnSuccess,
              let buffer = created else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        stillCache = (image, buffer)
        return buffer
    }

    // MARK: - Utilitaires

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Résultats typés d'une requête (via la classe de base, sans dépendre des surcharges typées du SDK).
    private static func observations<T: VNObservation>(of request: VNRequest) -> [T] {
        (request.results ?? []).compactMap { $0 as? T }
    }

    private static func isPersonLabel(_ identifier: String) -> Bool {
        let lower = identifier.lowercased()
        if personTokens.contains(lower) { return true }
        let tokens = lower.split(whereSeparator: { $0 == "_" || $0 == " " || $0 == "-" || $0 == "," })
        return tokens.contains { personTokens.contains(String($0)) }
    }

    /// Matière, texture ou scène (« wood », « indoor », « wood_processed »…) : jamais un nom d'objet.
    /// Exclu si l'identifiant entier, ou chacun de ses mots, appartient à `KnowledgeBase.materialAndSceneWords`.
    private static func isMaterialOrScene(_ identifier: String) -> Bool {
        let words = KnowledgeBase.materialAndSceneWords
        let lower = identifier.lowercased()
        if words.contains(lower) { return true }
        let tokens = lower.split(whereSeparator: { $0 == "_" || $0 == " " || $0 == "-" || $0 == "," })
        guard !tokens.isEmpty else { return false }
        return tokens.allSatisfy { words.contains(String($0)) }
    }

    /// Plus petite détection (hors personnes) dont la boîte, légèrement agrandie, contient le point.
    private static func smallestDetection(containing point: NPoint,
                                          in detections: [NexusCore.Detection]) -> NexusCore.Detection? {
        let m = Tuning.detectionHitMargin
        return detections
            .filter { $0.classIndex != COCO.personIndex && $0.label != "person" }
            .filter { $0.box.insetBy(dx: -m, dy: -m).contains(point) }
            .min(by: { $0.box.area < $1.box.area })
    }

    private static func clamp01(_ v: Double) -> Double {
        guard v.isFinite else { return 0.5 }
        return min(max(v, 0), 1)
    }

    private static func makeRect(minX: Double, minY: Double, maxX: Double, maxY: Double) -> NRect {
        NRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// Agrandit (ou réduit) une boîte autour de son centre.
    private static func scaled(_ r: NRect, by factor: Double) -> NRect {
        let w = (r.maxX - r.minX) * factor
        let h = (r.maxY - r.minY) * factor
        let c = NPoint(x: (r.minX + r.maxX) / 2, y: (r.minY + r.maxY) / 2)
        return makeRect(minX: c.x - w / 2, minY: c.y - h / 2, maxX: c.x + w / 2, maxY: c.y + h / 2)
    }

    /// Ramène une boîte dans [0,1]² en la DÉCALANT (taille conservée si ≤ 1), sans la déformer.
    private static func fittedInUnit(_ r: NRect) -> NRect {
        let w = min(max(r.maxX - r.minX, 0), 1)
        let h = min(max(r.maxY - r.minY, 0), 1)
        let x = min(max(r.minX.isFinite ? r.minX : 0, 0), 1 - w)
        let y = min(max(r.minY.isFinite ? r.minY : 0, 0), 1 - h)
        return NRect(x: x, y: y, width: w, height: h)
    }

    /// Impose les tailles min/max par côté (autour du centre), puis ramène dans l'image.
    private static func constrained(_ r: NRect) -> NRect {
        let w = min(max(r.maxX - r.minX, Tuning.minBoxSide), Tuning.maxBoxSide)
        let h = min(max(r.maxY - r.minY, Tuning.minBoxSide), Tuning.maxBoxSide)
        let c = NPoint(x: (r.minX + r.maxX) / 2, y: (r.minY + r.maxY) / 2)
        return fittedInUnit(makeRect(minX: c.x - w / 2, minY: c.y - h / 2, maxX: c.x + w / 2, maxY: c.y + h / 2))
    }

    /// Réduit une boîte trop grande (aire > maxArea) en gardant ses proportions, positionnée au plus
    /// près du point tout en restant dans la boîte d'origine.
    private static func capArea(_ r: NRect, maxArea: Double, around point: NPoint) -> NRect {
        let area = r.area
        guard area > maxArea, area > 0 else { return r }
        let f = (maxArea / area).squareRoot()
        let w = (r.maxX - r.minX) * f
        let h = (r.maxY - r.minY) * f
        let cx = min(max(point.x, r.minX + w / 2), r.maxX - w / 2)
        let cy = min(max(point.y, r.minY + h / 2), r.maxY - h / 2)
        return fittedInUnit(makeRect(minX: cx - w / 2, minY: cy - h / 2, maxX: cx + w / 2, maxY: cy + h / 2))
    }

    /// Carré de repli centré sur le point : 22 % du petit côté, vraiment carré en pixels
    /// (donc à l'écran, l'aperçu conservant le rapport d'aspect).
    private static func fallbackSquare(at point: NPoint, imageSize: NSize) -> NRect {
        let iw = imageSize.width > 0 ? imageSize.width : 1
        let ih = imageSize.height > 0 ? imageSize.height : 1
        let side = Tuning.fallbackSquare * min(iw, ih)
        let w = side / iw
        let h = side / ih
        return fittedInUnit(makeRect(minX: point.x - w / 2, minY: point.y - h / 2,
                                     maxX: point.x + w / 2, maxY: point.y + h / 2))
    }
}
