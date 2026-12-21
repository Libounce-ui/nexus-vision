//
//  SceneCoordinator.swift
//  Nexus Vision v0.4
//
//  Logique de scène, indépendante de l'interface et de la source d'images (caméra, photo, démo) :
//   • noms précis des pistes (SigLIP 2 → OpenVocabClassifier), mémorisés par piste et fusionnés dans le temps
//     (v0.4 : évidence pondérée `RecognitionEvidence`, nom provisoire puis confirmé, abstention) ;
//   • file des recadrages à encoder (v0.4 : `EmbeddingScheduler` ; sélection non confirmée à chaque image) ;
//   • sélection : par piste (toucher, pincement maintenu, doigt pointé), ou par segmentation (SAM 2) sous le
//     point si aucune piste ;
//   • cycle de vie de la cible : suivie → (main devant : boîte gelée, reprise à la même place) → hors champ
//     (recherche par ré-identification) → retrouvée. v0.4 : la main qui pince ou passe devant ne « vole » plus
//     la sélection (`SelectionLock`) ;
//   • contour (v0.4, `ContourFollower`) : suit la boîte (translation + échelle) entre deux segmentations,
//     recalculé toutes les ~1 s ou quand la boîte change de forme, fondu de 0,25 s entre deux contours ;
//   • apprentissage instantané (TeachingSession) et correction (« Ce n'est pas ça »).
//   • v0.5 (lot « contour ») : contour VIVANT (`live`, suivi par flux optique à chaque image caméra) : cible,
//     images clés (contour SAM rapporté à l'instant de l'image segmentée), boîtes observées (dérive), zones des
//     mains ; segmentation redemandée selon `KeyframeNeed` (mouvement, apparence, dérive, âge) ; recadrages
//     serré + large de la même image FUSIONNÉS (`OpenVocabClassifier.fusedView`).
//  Utilisé uniquement depuis le main thread par AppModel. Les demandes à la perception passent par des
//  rappels (`requestSegmentation`, `startVisionTracking`, `stopVisionTracking`) fournis par AppModel.
//

import Foundation
import NexusCore

// MARK: - Données d'entrée (types de l'app, indépendants de VisionProcessor)

/// Vecteur SigLIP d'un recadrage. `key` = id de piste (> 0) ou −id de sélection hors piste (< 0).
struct EmbeddingData {
    var key: Int
    var box: NRect
    var vector: [Float]
}

/// Résultat de segmentation (SAM 2 ou repli Vision).
struct SegmentationData {
    var id: Int
    var box: NRect
    var contour: [NPoint]
    var score: Double
    var source: String
    var milliseconds: Double
}

/// Temps par étage (ms, 0 = non exécuté).
struct StageTimingData {
    var hands: Double = 0
    var detector: Double = 0
    var embedding: Double = 0
    var segmentation: Double = 0
    var total: Double = 0
}

// MARK: - Évidence accumulée (v0.4)

/// v0.4 — remplacé par `NexusCore.RecognitionEvidence` (même API : isEmpty, add, ranked, top ; + state, level).
typealias GuessVotes = RecognitionEvidence

// MARK: - Géométrie partagée

enum SceneGeometry {
    static func clamp(_ p: NPoint) -> NPoint {
        NPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1))
    }

    static func relative(_ p: NPoint, in box: NRect) -> NPoint {
        let w = max(box.width, 1e-6)
        let h = max(box.height, 1e-6)
        return NPoint(x: min(max((p.x - box.minX) / w, 0), 1), y: min(max((p.y - box.minY) / h, 0), 1))
    }

    static func absolute(_ rel: NPoint, in box: NRect) -> NPoint {
        NPoint(x: box.minX + rel.x * box.width, y: box.minY + rel.y * box.height)
    }

    /// Transformation affine « boîte au moment du calcul » → « boîte courante ».
    static func mapContour(_ points: [NPoint], from a: NRect, to b: NRect) -> [NPoint] {
        guard a.width > 1e-6, a.height > 1e-6 else { return points }
        let sx = b.width / a.width
        let sy = b.height / a.height
        return points.map { p in NPoint(x: b.minX + (p.x - a.minX) * sx, y: b.minY + (p.y - a.minY) * sy) }
    }

    /// Vrai si la boîte a changé de plus de ~30 % (IoU < 0,7).
    static func changed(_ a: NRect, _ b: NRect) -> Bool {
        a.iou(b) < 0.7
    }

    /// Contour simulé (ellipse légèrement inscrite) pour le mode démo.
    static func ellipse(in box: NRect, count: Int = 48) -> [NPoint] {
        let c = box.center
        let rx = box.width * 0.46
        let ry = box.height * 0.47
        var points: [NPoint] = []
        points.reserveCapacity(count)
        for i in 0..<count {
            let a = Double(i) / Double(count) * 2 * Double.pi
            points.append(NPoint(x: c.x + rx * cos(a), y: c.y + ry * sin(a)))
        }
        return points
    }

    /// Silhouette simulée de bouteille (goulot étroit, épaules, corps) pour le mode démo.
    static func bottle(in box: NRect) -> [NPoint] {
        let profile: [(Double, Double)] = [   // (y relatif, demi-largeur relative)
            (0.00, 0.16), (0.10, 0.16), (0.18, 0.20), (0.26, 0.40), (0.32, 0.46),
            (0.60, 0.46), (0.90, 0.46), (0.97, 0.42), (1.00, 0.36),
        ]
        let cx = box.center.x
        var right: [NPoint] = []
        var left: [NPoint] = []
        for (ry, hw) in profile {
            let y = box.minY + ry * box.height
            right.append(NPoint(x: cx + hw * box.width, y: y))
            left.append(NPoint(x: cx - hw * box.width, y: y))
        }
        return right + left.reversed()
    }
}

// MARK: - Coordinateur

@MainActor
final class SceneCoordinator {

    /// Événements à signaler à l'utilisateur (retour haptique, message court, persistance).
    enum Event: Equatable {
        case selectionCreated
        case nothingFound
        case lost
        case reacquired(name: String)
        case gaveUp
        case teachingCompleted(name: String)
        case teachingFailed(String)
        case taughtChanged
    }

    enum SelectOutcome: Equatable { case track, segmenting, ignored }

    enum TeachOutcome: Equatable {
        case started
        case learned(String)
        case refused(String)
    }

    /// Sélection demandée, en attente du masque (aucune piste sous le point).
    struct PendingSelection {
        let id: Int
        var point: NPoint?
        var rect: NRect?
        var requestedAt: Double
    }

    /// Cible sélectionnée (état interne complet).
    struct Selection {
        let id: Int
        var trackID: Int?
        var visionTrackID: Int?
        var box: NRect
        var detectorLabel: String?
        var memory: TargetMemory
        var votes = GuessVotes()
        /// Nom provisoire (classe détecteur) tant qu'aucun vecteur n'a été classé.
        var provisional: ObjectGuess?
        /// Point visé, relatif à la boîte.
        var anchor: NPoint?
        /// Contour qui suit la boîte (fondu entre deux segmentations).
        var contour = ContourFollower()
        var contourSource: String?
        var contourRequestID: Int?
        var contourRequestedAt: Double = -100
        var contourAttempts = 0
        var phase: SelectionPhase = .tracking
        var reacquiredAt: Double = 0
        var lastEmbeddingAt: Double = -100
        var lastSeen: Double
        var gaveUp = false
        /// v0.4 — boîte gelée depuis (piste disparue ou suivi accroché à une main) ; nil = suivie normalement.
        var occludedSince: Double?
        /// Une main a couvert la cible pendant l'occlusion (délai de grâce long, reprise du suivi Vision).
        var occludedByHand = false
        /// La piste suivie glisse sur une main depuis (boîte gardée, piste lâchée après 1 s).
        var driftSince: Double?

        var isSearching: Bool {
            if case .searching = phase { return true }
            return false
        }

        /// v0.4 — « objet » (abstention de l'évidence) ne remplace pas la classe du détecteur.
        var best: ObjectGuess? {
            if let g = votes.top, votes.level != .unknown { return g }
            return provisional ?? votes.top
        }
    }

    private struct LabelEntry {
        var embedding: [Float]
        var box: NRect
        var time: Double
        var votes = GuessVotes()
    }

    // MARK: Rappels vers la perception (fournis par AppModel)

    var requestSegmentation: @MainActor (NRect?, [NPoint], [NPoint]) -> Int = { _, _, _ in -1 }
    var startVisionTracking: @MainActor (NRect) -> Int? = { _ in nil }
    var stopVisionTracking: @MainActor () -> Void = {}

    // MARK: v0.5 — contour vivant

    /// Suivi temps réel du contour (perception), fourni par AppModel. Inactif sans `frameCaptureTime`.
    var live: LiveContourSink?
    /// Instant de capture (horloge hôte) de l'image de la mise à jour en cours ; nil en démo et en mode photo.
    var frameCaptureTime: Double?
    /// Boîtes récentes de la sélection par instant de capture (≈ 2,5 s) : un masque calculé sur une image passée
    /// est comparé et rapporté à la boîte de CETTE image.
    private var boxHistory: [(id: Int, time: Double, box: NRect)] = []
    static let boxHistoryDuration = 2.5

    // MARK: Réglages

    private(set) var classifier: OpenVocabClassifier?
    private(set) var vocabulary: Vocabulary?
    /// Encodeur d'images (SigLIP) disponible : sinon aucun vecteur, noms du détecteur seulement.
    var embedderAvailable = false
    /// L'ordonnanceur autorise le rafraîchissement périodique du contour.
    var segmentationAllowed = true
    /// Mode photo : image fixe (pas de suivi Vision, contour calculé une fois).
    var isStill = false
    /// Raison du dernier « rien trouvé » (affichée dans la console pour le diagnostic).
    var lastFailureNote: String?
    var showPeople = false
    /// Démo : hypothèses synthétiques par libellé détecteur ([0] = nom affiché).
    var syntheticGuesses: [String: [ObjectGuess]] = [:]

    var minConfidence: Double { classifier?.config.minConfidence ?? 0.30 }
    var hasClassifier: Bool { classifier != nil }
    var vocabularyCount: Int { classifier?.usableCount ?? (vocabulary?.entries.count ?? 0) }

    // MARK: État

    private(set) var taughtStore = TaughtObjectStore()
    private(set) var tracks: [ObjectTrack] = []
    private var cache: [Int: LabelEntry] = [:]
    private(set) var selection: Selection?
    private(set) var pending: PendingSelection?
    private var nextSelectionID = 1
    /// Zones des mains de la dernière image (occlusion, points négatifs, exclusion des cibles).
    private(set) var handRegions: [HandRegion] = []
    /// Horloge de la dernière mise à jour (fondu du contour).
    private var clock: Double = 0

    private var teachingSession: TeachingSession?
    private var teachingTargetID: String?
    private var teachingStartedAt: Double = 0
    private(set) var teachingState: TeachingState?

    static let personLabel = "person"
    static let pendingTimeout = 3.0
    /// Recalcul périodique du contour (secondes).
    static let contourRefresh = 1.0
    /// Délai minimal entre deux recalculs déclenchés par un changement de forme de la boîte.
    static let contourMinInterval = 0.35
    /// Contour introuvable après plusieurs essais : on réessaie moins souvent.
    static let contourBackoff = 3.0
    /// Main devant l'objet (couverture ≥) : pas de recalcul, l'ancien contour suit la boîte.
    static let contourHandCoverage = 0.4
    /// Recadrage SigLIP couvert par une main (≥) : pas ajouté à la mémoire de ré-identification.
    static let memoryHandCoverage = 0.6
    /// Piste qui suit une main depuis plus longtemps : lâchée (boîte gelée, reprise à la même place).
    static let driftDetachAfter = 1.0
    static let reacquiredDuration = 1.5
    static let giveUpAfter = 60.0
    static let teachingTimeout = 25.0

    // MARK: Configuration

    func setRecognition(vocabulary: Vocabulary?, classifier: OpenVocabClassifier?) {
        self.vocabulary = vocabulary
        self.classifier = classifier
        reclassifyAll()
    }

    /// Objets appris chargés au lancement ; ceux appris entre-temps sont fusionnés.
    func installLoadedTaught(_ loaded: TaughtObjectStore) {
        var merged = loaded
        for o in taughtStore.objects {
            merged.add(name: o.name, embeddings: o.embeddings, now: o.createdAt)
        }
        taughtStore = merged
        reclassifyAll()
    }

    var taughtSummaries: [TaughtObjectSummary] {
        taughtStore.objects.map { TaughtObjectSummary(id: $0.id, name: $0.name, samples: $0.embeddings.count) }
    }

    /// Oublie la scène et la sélection (changement de caméra, arrière-plan…). Garde les objets appris.
    func reset() {
        if selection?.visionTrackID != nil { stopVisionTracking() }
        live?.clearTarget()      // v0.5
        boxHistory = []
        tracks = []
        cache = [:]
        selection = nil
        pending = nil
        handRegions = []
        teachingSession = nil
        teachingTargetID = nil
        teachingState = nil
    }

    // MARK: Requêtes de scène

    func isPerson(_ d: NexusCore.Detection) -> Bool { d.label == Self.personLabel }

    /// Pistes sélectionnables (jamais les personnes).
    var selectableTracks: [ObjectTrack] { tracks.filter { !isPerson($0.detection) } }

    private func detectorLabel(_ d: NexusCore.Detection?) -> String? {
        guard let d = d, d.classIndex >= 0 else { return nil }
        return d.label
    }

    /// Hypothèse depuis la seule classe détecteur (fiche du vocabulaire, sinon base embarquée).
    func detectorGuess(_ d: NexusCore.Detection) -> ObjectGuess? {
        guard d.classIndex >= 0, !isPerson(d) else { return nil }
        if let synthetic = syntheticGuesses[d.label]?.first { return synthetic }
        if let c = classifier { return c.guess(forDetector: d) }
        if let entry = vocabulary?.entry(forCOCO: d.label) {
            return ObjectGuess(id: entry.id, name: entry.fr, article: entry.frArticle, category: entry.category,
                               usage: entry.usage.isEmpty ? nil : entry.usage, score: d.score, similarity: 0,
                               source: .detector)
        }
        let kb = KnowledgeBase.shared
        let fiche = kb.fiche(for: d.label)
        let name = fiche?.name ?? kb.frenchName(for: d.label)
        return ObjectGuess(id: d.label, name: name, article: fiche?.withArticle ?? name,
                           category: COCOCategory.frenchName(forClassIndex: d.classIndex), usage: fiche?.usage,
                           score: d.score, similarity: 0, source: .detector)
    }

    /// Classement d'un vecteur : vocabulaire ouvert + objets appris (+ indice détecteur).
    func classify(_ vector: [Float], detector d: NexusCore.Detection?) -> [ObjectGuess] {
        var det: NexusCore.Detection?
        if let d = d, d.classIndex >= 0, !isPerson(d) { det = d }
        if let c = classifier {
            return c.classify(vector, detector: det, taught: taughtStore.objects)
        }
        var out: [ObjectGuess] = []
        if let m = taughtStore.bestMatch(vector), m.similarity >= OpenVocabConfig().taughtThreshold {
            out.append(ObjectGuess(id: ObjectGuess.taughtPrefix + m.object.id, name: m.object.name,
                                   article: m.object.name, category: "Objet appris", usage: nil,
                                   score: min(1, max(0.55, m.similarity)), similarity: m.similarity, source: .taught))
        }
        if let det = det, let g = detectorGuess(det) { out.append(g) }
        return out
    }

    /// v0.4 — vue pondérée d'un recadrage pour `RecognitionEvidence` (taille, bord, recadrage large).
    /// v0.5 : `wideVector` (recadrage large de la même image) → vue fusionnée (probabilités, large × 0,7).
    func recognitionView(_ vector: [Float], detector d: NexusCore.Detection?, box: NRect,
                         wide: Bool, wideVector: [Float]? = nil) -> RecognitionView {
        var det: NexusCore.Detection?
        if let d = d, d.classIndex >= 0, !isPerson(d) { det = d }
        let weight = ViewQuality.weight(box: box, imageSize: nil, wide: wide)
        if let c = classifier {
            if let w = wideVector, !wide {
                return c.fusedView(tight: vector, wide: w, detector: det, taught: taughtStore.objects, weight: weight,
                                   wideWeight: ViewQuality.wideCropFactor)
            }
            return c.view(vector, detector: det, taught: taughtStore.objects, weight: weight)
        }
        var v = RecognitionView(weight: weight)
        let list = classify(vector, detector: d)
        v.taught = list.filter { $0.source == .taught }
        v.detector = list.first { $0.source == .detector }
        return v
    }

    /// v0.4 — la sélection n'a pas encore de nom confirmé (AppModel : 2 recadrages par image).
    var selectionNeedsEmbeddings: Bool {
        guard let s = selection, !s.isSearching else { return false }
        return !s.votes.isConfirmed
    }

    /// Meilleure hypothèse de la sélection (pour l'Assistant).
    var selectionGuess: ObjectGuess? { selection?.best }

    // MARK: Mise à jour par image

    func update(confirmed: [ObjectTrack], tracker: ObjectTracker, hands: [TrackedHand],
                embeddings: [EmbeddingData], segmentation: SegmentationData?,
                visionTracking: TrackingState, now: Double) -> [Event] {
        var events: [Event] = []
        tracks = confirmed
        clock = now
        handRegions = hands.map { HandRegion(pose: $0.pose) }

        // Les pistes supprimées par le suivi n'ont plus de nom en cache.
        if !cache.isEmpty {
            let alive = Set(tracker.tracks.map { $0.id })
            cache = cache.filter { alive.contains($0.key) }
        }

        // v0.5 : un recadrage serré suivi du large de la même clé (même image) → une seule vue fusionnée.
        var index = 0
        while index < embeddings.count {
            let e = embeddings[index]
            if index + 1 < embeddings.count, Self.isWidePair(e, embeddings[index + 1]) {
                ingestEmbedding(e, wide: embeddings[index + 1].vector, tracker: tracker, now: now, events: &events)
                index += 2
            } else {
                ingestEmbedding(e, tracker: tracker, now: now, events: &events)
                index += 1
            }
        }
        // Le contour d'un recalcul est appliqué APRÈS la mise à jour de la boîte : le masque et la boîte
        // viennent alors de la même image.
        var contourResult: SegmentationData?
        if let s = segmentation, !ingestPendingSegmentation(s, now: now, events: &events) {
            contourResult = s
        }
        // Image fixe : la segmentation peut être lente (simulateur, CPU) ; on attend plus longtemps.
        if let p = pending, now - p.requestedAt > (isStill ? Self.pendingTimeout * 3 : Self.pendingTimeout) {
            pending = nil
            lastFailureNote = "segmentation trop lente (> \(Int(isStill ? Self.pendingTimeout * 3 : Self.pendingTimeout)) s)"
            events.append(.nothingFound)
        }
        updateSelection(tracker: tracker, hands: hands, visionTracking: visionTracking, contourResult: contourResult,
                        now: now, events: &events)
        recordBox()     // v0.5
        syncLive()      // v0.5
        updateTeaching(now: now, events: &events)
        return events
    }

    // MARK: v0.5 — contour vivant et fusion des recadrages

    /// `b` est le recadrage large (× 1,4) de `a` (même clé, même image).
    static func isWidePair(_ a: EmbeddingData, _ b: EmbeddingData) -> Bool {
        a.key == b.key && !a.vector.isEmpty && !b.vector.isEmpty
            && EmbeddingScheduler.isWide(requested: b.box, reference: a.box)
            && !EmbeddingScheduler.isWide(requested: a.box, reference: b.box)
    }

    private func recordBox() {
        guard let t = frameCaptureTime, let sel = selection, !sel.isSearching else { return }
        boxHistory.append((id: sel.id, time: t, box: sel.box))
        let oldest = t - Self.boxHistoryDuration
        boxHistory.removeAll { $0.time < oldest || $0.id != sel.id }
    }

    /// Boîte de la sélection `id` à l'image capturée à `time` (la plus proche, à 0,12 s près).
    private func historicalBox(id: Int, at time: Double) -> NRect? {
        var best: (dt: Double, box: NRect)?
        for entry in boxHistory where entry.id == id {
            let dt = abs(entry.time - time)
            if dt <= 0.12 && (best == nil || dt < best!.dt) { best = (dt, entry.box) }
        }
        return best?.box
    }

    /// Instant de l'image sur laquelle la segmentation `id` a été calculée (nil : démo, photo, inconnu).
    private func segmentationTime(_ id: Int) -> Double? {
        guard frameCaptureTime != nil, !isStill else { return nil }
        return live?.segmentationCaptureTime(id: id)
    }

    /// Tient le suivi temps réel à jour : cible, zones des mains, boîte réellement observée (contrôle de dérive).
    private func syncLive() {
        guard let live = live else { return }
        guard let t = frameCaptureTime, !isStill, let sel = selection, !sel.isSearching else {
            if live.liveTargetID != nil { live.clearTarget() }
            return
        }
        live.setOccluders(handRegions.map { $0.box })
        if live.liveTargetID != sel.id {
            let contour = sel.contour.isEmpty ? [] : sel.contour.contour(in: sel.box, now: clock)
            live.setTarget(id: sel.id, box: sel.box, contour: contour, captureTime: t)
            return
        }
        // Boîte vue à cette image (piste visible ou suivi Vision), pas une boîte gelée ou glissée sur une main.
        if sel.occludedSince == nil && sel.driftSince == nil && sel.lastSeen == clock {
            live.observe(id: sel.id, box: sel.box, captureTime: t)
        }
        // Contour connu ici mais pas du suivi (image clé refusée, hors historique) : on lui donne le contour actuel.
        if !sel.contour.isEmpty && live.keyframeNeed(id: sel.id) == .missing {
            live.setKeyframe(id: sel.id, contour: sel.contour.contour(in: sel.box, now: clock), captureTime: t)
        }
    }

    /// Raison de redemander un contour selon le suivi temps réel (nil : suivi inactif pour cette sélection).
    private func liveKeyframeNeed(_ sel: Selection) -> KeyframeNeed? {
        guard let live = live, frameCaptureTime != nil, !isStill, live.liveTargetID == sel.id else { return nil }
        return live.keyframeNeed(id: sel.id)
    }

    /// `wide` (v0.5) : vecteur du recadrage large de la même image, fusionné avec `e` en une seule vue.
    private func ingestEmbedding(_ e: EmbeddingData, wide wideVector: [Float]? = nil, tracker: ObjectTracker,
                                 now: Double, events: inout [Event]) {
        guard !e.vector.isEmpty else { return }
        if e.key < 0 {
            // Sélection hors piste.
            guard var sel = selection, sel.trackID == nil, e.key == -sel.id, !sel.isSearching else { return }
            // v0.4 : vue pondérée ; le recadrage large (×1,4) vote mais n'entre ni en mémoire ni en apprentissage.
            let wide = EmbeddingScheduler.isWide(requested: e.box, reference: sel.box)
            sel.votes.add(recognitionView(e.vector, detector: nil, box: e.box, wide: wide,
                                          wideVector: wide ? nil : wideVector))
            if !wide && shouldRemember(sel, box: e.box) { sel.memory.remember(e.vector, box: e.box, at: now) }
            sel.memory.guess = sel.votes.top
            sel.lastEmbeddingAt = now
            selection = sel
            if !wide { offerTeaching(e.vector, now: now, events: &events) }
            return
        }
        let track = tracker.track(id: e.key)
        let detection = track?.detection
        if let d = detection, isPerson(d) { return }   // jamais de vecteur de personne
        let wide = EmbeddingScheduler.isWide(requested: e.box, reference: track?.box ?? e.box)
        let view = recognitionView(e.vector, detector: detection, box: e.box, wide: wide,
                                   wideVector: wide ? nil : wideVector)
        var entry = cache[e.key] ?? LabelEntry(embedding: e.vector, box: wide ? (track?.box ?? e.box) : e.box,
                                                time: now)
        if !wide {   // le cache garde le recadrage serré (reclassement, ré-identification)
            entry.embedding = e.vector
            entry.box = e.box
        }
        entry.time = now
        entry.votes.add(view)
        cache[e.key] = entry

        if var sel = selection, sel.trackID == e.key {
            sel.votes.add(view)
            if !wide && shouldRemember(sel, box: e.box) { sel.memory.remember(e.vector, box: e.box, at: now) }
            sel.memory.guess = sel.votes.top
            sel.lastEmbeddingAt = now
            selection = sel
            if !wide { offerTeaching(e.vector, now: now, events: &events) }
        }
    }

    /// Mémoire de ré-identification : pas de vue dont le recadrage est surtout une main (sauf apprentissage,
    /// ou mémoire encore vide). Sinon l'objet « ressemble à la main » et n'est plus retrouvé une fois posé.
    private func shouldRemember(_ sel: Selection, box: NRect) -> Bool {
        if teachingSession != nil || sel.memory.embeddings.isEmpty { return true }
        return SelectionLock.handCoverage(of: box, hands: handRegions) < Self.memoryHandCoverage
    }

    /// Résultat d'une sélection en attente (masque sous le point). Renvoie vrai s'il a été consommé.
    private func ingestPendingSegmentation(_ s: SegmentationData, now: Double, events: inout [Event]) -> Bool {
        guard let p = pending, s.id == p.id else { return false }
        pending = nil
        let box = s.box.clampedToUnit()
        guard s.contour.count >= 3, box.width > 0.004, box.height > 0.004, box.area <= 0.85 else {
            lastFailureNote = "masque refusé (source \(s.source), \(s.contour.count) points, aire \(Int(box.area * 100)) %)"
            events.append(.nothingFound)
            return true
        }
        createSelection(fromMask: box, contour: s.contour, source: s.source, point: p.point, now: now)
        events.append(.selectionCreated)
        return true
    }

    /// Recalcul du contour de la sélection : appliqué si c'est la réponse attendue et si le masque est cohérent
    /// avec la boîte suivie ; sinon l'ancien contour continue de suivre la boîte.
    private func applyContour(_ s: SegmentationData, to sel: inout Selection, now: Double) {
        guard let expected = sel.contourRequestID, s.id == expected else { return }
        sel.contourRequestID = nil
        let box = s.box.clampedToUnit()
        guard s.contour.count >= 3, box.width > 1e-4, box.height > 1e-4, box.area <= 0.85 else { return }
        // v0.5 : la segmentation est asynchrone — le masque vient d'une image PASSÉE (`captured`) : il est comparé
        // à la boîte de cette image-là, et le contour vivant le replace directement à la position actuelle.
        let captured = segmentationTime(s.id)
        let reference = captured.flatMap { historicalBox(id: sel.id, at: $0) } ?? sel.box
        // Masque du fond ou de la main (IoU faible avec la boîte suivie) : refusé.
        let minIoU = sel.contour.isEmpty ? 0.15 : 0.3
        guard box.iou(reference) >= minIoU else { return }
        // Points absolus calculés sur l'image segmentée : référence = boîte suivie de cette même image.
        sel.contour.setContour(s.contour, box: reference, now: now)
        sel.contourSource = s.source
        if let t = captured, live?.liveTargetID == sel.id {
            live?.setKeyframe(id: sel.id, contour: s.contour, captureTime: t)
        }
    }

    // MARK: Sélection

    /// Toucher ou pincement au point `p` (repère image). `hands` : zones des mains (exclues de la cible),
    /// `negatives` : articulations de la main qui pince (points négatifs pour la segmentation).
    @discardableResult
    /// `radius` : tolérance hors boîte (pincement 0,10 ; toucher 0,03 — un toucher précis à côté d'un objet
    /// détecté vise autre chose, qu'on segmente).
    func select(point p: NPoint, hands: [HandRegion], negatives: [NPoint], radius: Double = 0.10, now: Double) -> SelectOutcome {
        let point = SceneGeometry.clamp(p)
        if let t = PinchTargeter.target(point: point, tracks: selectableTracks, hands: hands, radius: radius) {
            selectTrack(t, point: point, negatives: negatives, now: now)
            return .track
        }
        // Aucune piste : masque sous le point. L'ancienne sélection reste affichée jusqu'au résultat.
        let id = requestSegmentation(nil, [point], negatives)
        pending = PendingSelection(id: id, point: point, rect: nil, requestedAt: now)
        return .segmenting
    }

    /// v0.4 — sélection d'une piste déjà désignée par un geste (pincement maintenu, doigt pointé).
    /// `point` : point visé (ancre du contour) ; nil pour le pointage (le bout du doigt n'est pas sur l'objet,
    /// ou il l'est mais c'est le doigt qu'on verrait). `.ignored` si la piste a disparu entre-temps.
    @discardableResult
    func select(trackID: Int, point: NPoint?, negatives: [NPoint], now: Double) -> SelectOutcome {
        guard let t = selectableTracks.first(where: { $0.id == trackID }) else { return .ignored }
        clock = now
        selectTrack(t, point: point.map { SceneGeometry.clamp($0) }, negatives: negatives, now: now)
        return .track
    }

    @discardableResult
    func select(rect r: NRect, now: Double) -> SelectOutcome {
        let box = r.clampedToUnit()
        if let t = SelectionResolver.resolve(rect: box, tracks: selectableTracks) {
            selectTrack(t, point: nil, negatives: [], now: now)
            return .track
        }
        let id = requestSegmentation(box, [box.center], [])
        pending = PendingSelection(id: id, point: nil, rect: box, requestedAt: now)
        return .segmenting
    }

    func clearSelection() {
        if selection?.visionTrackID != nil { stopVisionTracking() }
        live?.clearTarget()      // v0.5
        selection = nil
        pending = nil
        if teachingSession != nil {
            teachingSession = nil
            teachingTargetID = nil
            teachingState = nil
        }
    }

    private func nextID() -> Int {
        let id = nextSelectionID
        nextSelectionID += 1
        return id
    }

    private func replaceSelection(with sel: Selection) {
        if selection?.visionTrackID != nil { stopVisionTracking() }
        if teachingSession != nil {
            teachingSession = nil
            teachingTargetID = nil
            teachingState = nil
        }
        selection = sel
    }

    private func selectTrack(_ t: ObjectTrack, point: NPoint?, negatives: [NPoint], now: Double) {
        pending = nil
        if var sel = selection, sel.trackID == t.id {
            // Même objet : on met seulement à jour le point visé et le contour.
            if let p = point { sel.anchor = SceneGeometry.relative(p, in: t.box) }
            sel.occludedSince = nil
            sel.occludedByHand = false
            sel.driftSince = nil
            selection = sel
            requestContour(now: now, negatives: negatives, force: true)
            return
        }
        let label = detectorLabel(t.detection)
        var sel = Selection(id: nextID(), trackID: t.id, visionTrackID: nil, box: t.box, detectorLabel: label,
                            memory: TargetMemory(guess: nil, detectorLabel: label, box: t.box, time: now),
                            lastSeen: now)
        if let entry = cache[t.id] {
            sel.votes = entry.votes
            sel.memory.remember(entry.embedding, box: entry.box, at: now)
            sel.lastEmbeddingAt = entry.time
        } else if let list = syntheticGuesses[t.detection.label], !list.isEmpty {
            sel.votes.add(list)
        }
        sel.provisional = detectorGuess(t.detection)
        sel.memory.guess = sel.best
        if let p = point { sel.anchor = SceneGeometry.relative(p, in: t.box) }
        replaceSelection(with: sel)
        requestContour(now: now, negatives: negatives, force: true)
    }

    /// Nouvelle sélection depuis un masque (aucune piste sous le point au moment du geste).
    private func createSelection(fromMask box: NRect, contour: [NPoint], source: String, point: NPoint?, now: Double) {
        var sel = Selection(id: nextID(), trackID: nil, visionTrackID: nil, box: box, detectorLabel: nil,
                            memory: TargetMemory(guess: nil, detectorLabel: nil, box: box, time: now),
                            lastSeen: now)
        sel.contour.setContour(contour, box: box, now: now)
        sel.contourSource = source
        sel.contourRequestedAt = now
        sel.contourAttempts = 1
        if let p = point { sel.anchor = SceneGeometry.relative(p, in: box) }
        // Une piste recouvre-t-elle déjà le masque ? (proposition sans classe, objet COCO mal visé…)
        if let t = SelectionLock.rebind(lastBox: box, label: nil, tracks: selectableTracks, hands: handRegions,
                                        minIoU: 0.45) {
            attach(&sel, to: t)
            if let entry = cache[t.id] {
                sel.votes = entry.votes
                sel.memory.remember(entry.embedding, box: entry.box, at: now)
                sel.lastEmbeddingAt = entry.time
            }
        }
        replaceSelection(with: sel)
        if sel.trackID == nil && !isStill {
            // Suivi Vision de la boîte (VNTrackObjectRequest) jusqu'à ce qu'une piste du détecteur la recouvre.
            if var current = selection {
                current.visionTrackID = startVisionTracking(box)
                selection = current
            }
        }
    }

    /// Rattache la sélection à une piste du détecteur, sans déformer le contour déjà calculé.
    private func attach(_ sel: inout Selection, to t: ObjectTrack) {
        sel.contour.rebase(from: sel.box, to: t.box)
        sel.trackID = t.id
        sel.box = t.box
        sel.occludedSince = nil
        sel.occludedByHand = false
        sel.driftSince = nil
        if sel.detectorLabel == nil { sel.detectorLabel = detectorLabel(t.detection) }
        if sel.memory.detectorLabel == nil { sel.memory.detectorLabel = sel.detectorLabel }
        if sel.provisional == nil { sel.provisional = detectorGuess(t.detection) }
    }

    private func negatives(for hands: [TrackedHand], near box: NRect) -> [NPoint] {
        var out: [NPoint] = []
        for h in hands {
            let region = HandRegion(pose: h.pose)
            guard region.box.intersection(box) != nil else { continue }
            out.append(contentsOf: PinchTargeter.negativePoints(h.pose))
        }
        return Array(out.prefix(8))
    }

    /// Points positifs du prompt SAM : à la sélection, le point visé (sinon le centre) ; aux recalculs, le
    /// centre de la boîte, plus le point visé s'il est bien à l'intérieur (pas sur un bord où il toucherait le fond).
    private func contourPositives(_ sel: Selection, force: Bool) -> [NPoint] {
        let center = sel.box.center
        guard let a = sel.anchor else { return [center] }
        let anchor = SceneGeometry.absolute(a, in: sel.box)
        if force { return [anchor] }
        let inner = a.x >= 0.15 && a.x <= 0.85 && a.y >= 0.15 && a.y <= 0.85
        if inner && anchor.distance(to: center) > 0.01 { return [center, anchor] }
        return [center]
    }

    private func requestContour(now: Double, negatives: [NPoint], force: Bool) {
        guard var sel = selection, !sel.isSearching, sel.occludedSince == nil else { return }
        // La perception ne garde qu'une demande de segmentation : ne jamais écraser une sélection en attente.
        guard pending == nil else { return }
        if !force {
            if sel.contourRequestID != nil && now - sel.contourRequestedAt < (isStill ? 10 : 2.5) { return }
            let age = now - sel.contourRequestedAt
            if isStill {
                if !sel.contour.isEmpty || sel.contourAttempts >= 3 { return }
                if age < Self.contourRefresh { return }
            } else {
                let hasContour = !sel.contour.isEmpty
                guard segmentationAllowed || !hasContour else { return }
                // Main devant l'objet : le masque serait faux ; l'ancien contour suit la boîte.
                if hasContour && SelectionLock.handCoverage(of: sel.box, hands: handRegions) >= Self.contourHandCoverage {
                    return
                }
                if hasContour, let need = liveKeyframeNeed(sel) {
                    // v0.5 : contour vivant — nouvelle image clé seulement si le suivi le demande (mouvement,
                    // apparence, dérive, âge), au plus toutes les 0,35 s ; immobile : toutes les 3 s.
                    guard need != .none, age >= Self.contourMinInterval else { return }
                } else {
                    let period = (!hasContour && sel.contourAttempts >= 4) ? Self.contourBackoff : Self.contourRefresh
                    let reshaped = hasContour && age >= Self.contourMinInterval && sel.contour.needsRefresh(for: sel.box)
                    guard age >= period || reshaped else { return }
                }
            }
        }
        // Prompt : boîte suivie + point(s) positif(s) + articulations des mains proches en négatif.
        sel.contourRequestID = requestSegmentation(sel.box, contourPositives(sel, force: force), negatives)
        sel.contourRequestedAt = now
        sel.contourAttempts += 1
        selection = sel
    }

    // MARK: Cycle de vie de la cible

    private var isTeaching: Bool { teachingSession != nil }

    /// Boîte gelée : la piste a disparu (ou le suivi s'est accroché à une main). On attend une reprise à la même
    /// place pendant un délai de grâce (long si une main est devant l'objet).
    private func beginOcclusion(_ sel: inout Selection, now: Double, byHand: Bool) {
        if sel.occludedSince == nil { sel.occludedSince = now }
        if byHand { sel.occludedByHand = true }
    }

    private func updateSelection(tracker: ObjectTracker, hands: [TrackedHand], visionTracking: TrackingState,
                                 contourResult: SegmentationData?, now: Double, events: inout [Event]) {
        guard var sel = selection else { return }

        if case .searching(let since) = sel.phase {
            if let found = reidentify(sel, since: since, now: now) {
                sel.trackID = found.id
                sel.box = found.box
                sel.phase = .reacquired
                sel.reacquiredAt = now
                sel.lastSeen = now
                sel.gaveUp = false
                sel.contour.reset()
                sel.contourRequestID = nil
                sel.contourRequestedAt = -100
                sel.occludedSince = nil
                sel.occludedByHand = false
                sel.driftSince = nil
                if sel.detectorLabel == nil { sel.detectorLabel = detectorLabel(found.detection) }
                if let entry = cache[found.id] {
                    sel.memory.remember(entry.embedding, box: found.box, at: now)
                    sel.lastEmbeddingAt = entry.time
                }
                selection = sel
                events.append(.reacquired(name: sel.best.map { Self.capitalized($0.name) } ?? "Objet"))
                requestContour(now: now, negatives: negatives(for: hands, near: found.box), force: true)
            } else if !sel.gaveUp && now - since > Self.giveUpAfter {
                sel.gaveUp = true
                selection = sel
                events.append(.gaveUp)
            }
            return
        }

        if sel.phase == .reacquired && now - sel.reacquiredAt >= Self.reacquiredDuration {
            sel.phase = .tracking
        }

        let coverage = SelectionLock.handCoverage(of: sel.box, hands: handRegions)
        let byHand = coverage >= SelectionLock.occlusionCoverage
        var lost = false

        if let tid = sel.trackID {
            if let t = tracker.track(id: tid) {
                if t.isVisible {
                    if !isTeaching && SelectionLock.isHandDrift(previous: sel.box, candidate: t.box, hands: handRegions) {
                        // La piste a glissé sur la main qui passait devant : la boîte reste où était l'objet ;
                        // au-delà de `driftDetachAfter` la piste est lâchée (reprise à la même place ensuite).
                        let since = sel.driftSince ?? now
                        sel.driftSince = since
                        if now - since > Self.driftDetachAfter {
                            sel.trackID = nil
                            sel.driftSince = nil
                            beginOcclusion(&sel, now: now, byHand: true)
                        }
                    } else {
                        sel.driftSince = nil
                        sel.occludedSince = nil
                        sel.occludedByHand = false
                        sel.box = t.box
                        sel.lastSeen = now
                        sel.memory.lastBox = t.box
                        sel.memory.lastSeen = now
                    }
                }
            } else {
                // Piste supprimée (objet caché par la main, raté du détecteur ou sortie du champ).
                sel.trackID = nil
                sel.driftSince = nil
                beginOcclusion(&sel, now: now, byHand: byHand)
            }
        } else if let vid = sel.visionTrackID {
            switch visionTracking {
            case .tracking(let id, let box, _) where id == vid:
                if !isTeaching && SelectionLock.isHandDrift(previous: sel.box, candidate: box, hands: handRegions) {
                    // Le suivi Vision s'est accroché à la main : arrêté, boîte gelée, repris quand la main part.
                    stopVisionTracking()
                    sel.visionTrackID = nil
                    beginOcclusion(&sel, now: now, byHand: true)
                } else {
                    sel.box = box
                    sel.lastSeen = now
                    sel.memory.lastBox = box
                    sel.memory.lastSeen = now
                }
            case .lost(let id) where id == vid:
                stopVisionTracking()
                sel.visionTrackID = nil
                beginOcclusion(&sel, now: now, byHand: byHand)
            default:
                break
            }
        }

        // Hors piste : rattachement à une piste du détecteur qui recouvre la boîte (même place, libellé
        // compatible, jamais la main) ; sinon, si la boîte est gelée, délai de grâce.
        if sel.trackID == nil {
            let minIoU = sel.occludedSince != nil ? 0.35 : 0.5
            if let t = SelectionLock.rebind(lastBox: sel.box, label: sel.detectorLabel, tracks: selectableTracks,
                                            hands: handRegions, minIoU: minIoU) {
                if sel.visionTrackID != nil {
                    stopVisionTracking()
                    sel.visionTrackID = nil
                }
                attach(&sel, to: t)
                sel.lastSeen = now
                sel.memory.lastBox = t.box
                sel.memory.lastSeen = now
                if let entry = cache[t.id] {
                    sel.memory.remember(entry.embedding, box: entry.box, at: now)
                }
            } else if sel.visionTrackID == nil, let since = sel.occludedSince {
                if byHand { sel.occludedByHand = true }
                if sel.occludedByHand && coverage < SelectionLock.clearCoverage && !isStill,
                   let vid = startVisionTracking(sel.box) {
                    // La main a quitté l'objet : le suivi Vision repart de la dernière boîte.
                    sel.visionTrackID = vid
                    sel.occludedSince = nil
                    sel.occludedByHand = false
                } else if now - since > SelectionLock.grace(occludedByHand: sel.occludedByHand) {
                    lost = true
                }
            }
        }

        if lost {
            if sel.visionTrackID != nil {
                stopVisionTracking()
                sel.visionTrackID = nil
            }
            sel.trackID = nil
            sel.phase = .searching(since: now)
            sel.contourRequestID = nil
            sel.gaveUp = false
            sel.occludedSince = nil
            sel.occludedByHand = false
            sel.driftSince = nil
            selection = sel
            events.append(.lost)
            return
        }

        if let s = contourResult {
            applyContour(s, to: &sel, now: now)
        }
        selection = sel
        requestContour(now: now, negatives: negatives(for: hands, near: sel.box), force: false)
    }

    /// Ré-identification : par vecteurs (SigLIP) si la mémoire en a ; sinon, ou à défaut dans les 5 premières
    /// secondes, une piste compatible à la dernière position.
    private func reidentify(_ sel: Selection, since: Double, now: Double) -> ObjectTrack? {
        let visible = selectableTracks.filter { $0.isVisible }
        guard !visible.isEmpty else { return nil }
        if !sel.memory.embeddings.isEmpty {
            var candidates: [ReIDCandidate] = []
            for t in visible {
                guard let e = cache[t.id], now - e.time < 3.0 else { continue }
                candidates.append(ReIDCandidate(trackID: t.id, embedding: e.embedding, box: t.box,
                                                detectorLabel: detectorLabel(t.detection)))
            }
            if let m = ReIdentifier.match(sel.memory, candidates: candidates),
               let found = visible.first(where: { $0.id == m.candidate.trackID }) {
                return found
            }
            guard now - since < 5 else { return nil }
            return SelectionLock.rebind(lastBox: sel.memory.lastBox, label: sel.detectorLabel, tracks: visible,
                                        hands: handRegions, minIoU: 0.4)
        }
        guard let label = sel.detectorLabel else { return nil }
        var best: ObjectTrack?
        var bestIoU = 0.3
        for t in visible where detectorLabel(t.detection) == label {
            let iou = t.box.iou(sel.memory.lastBox)
            if iou >= bestIoU {
                bestIoU = iou
                best = t
            }
        }
        return best
    }

    // MARK: File des recadrages à encoder

    /// v0.4 — ordre et cadence décidés par `EmbeddingScheduler` (NexusCore, testé) : sélection non confirmée
    /// encodée à chaque image (serré + large pendant les premières vues), candidats de ré-identification,
    /// pistes jamais vues (plus grandes d'abord), pistes provisoires, pistes confirmées à rafraîchir.
    func embeddingRequests(now: Double, limit: Int = 6) -> [EmbeddingRequest] {
        guard embedderAvailable else { return [] }
        var candidates: [CropCandidate] = []
        // Pas de recadrage de la sélection quand sa boîte est gelée (main devant) : on encoderait la main.
        if let sel = selection, !sel.isSearching, sel.occludedSince == nil {
            let teaching = teachingSession != nil || (sel.memory.embeddings.isEmpty && sel.votes.isConfirmed)
            candidates.append(CropCandidate(key: sel.trackID ?? -sel.id, box: sel.box, role: .selection,
                                            state: sel.votes.state, views: sel.votes.viewCount,
                                            lastEmbeddingAt: sel.lastEmbeddingAt, teaching: teaching))
        }
        let visible = selectableTracks.filter { $0.isVisible }
        if let sel = selection, case .searching(let since) = sel.phase, !sel.gaveUp {
            for t in visible where (cache[t.id]?.time ?? -1) < since {
                candidates.append(CropCandidate(key: t.id, box: t.box, role: .reidentification, state: .empty))
            }
        }
        for t in visible {
            let entry = cache[t.id]
            candidates.append(CropCandidate(key: t.id, box: t.box, role: .track,
                                            state: entry?.votes.state ?? .empty, views: entry?.votes.viewCount ?? 0,
                                            lastEmbeddingAt: entry?.time, lastBox: entry?.box))
        }
        return EmbeddingScheduler().plan(candidates, now: now, limit: limit)
            .map { EmbeddingRequest(key: $0.key, box: $0.box) }
    }

    // MARK: Sorties pour l'interface

    func sceneObjects(hovered: Int?) -> [SceneObject] {
        var out: [SceneObject] = []
        let selectedTrack = selection?.trackID
        for t in tracks {
            let d = t.detection
            if isPerson(d) {
                guard showPeople else { continue }
                out.append(SceneObject(id: t.id, box: t.box, name: "Personne", category: nil, confidence: d.score,
                                       source: .detector, isPending: false, isSelected: false, isHovered: false))
                continue
            }
            let isSelected = t.id == selectedTrack
            let isHovered = t.id == hovered
            let entry = cache[t.id]
            var guess: ObjectGuess?
            var pendingName = false
            if isSelected, let g = selection?.best {
                guess = g
                // v0.4 : nom provisoire (« … ») tant qu'il n'est pas confirmé par l'évidence accumulée.
                pendingName = embedderAvailable && selection?.votes.isConfirmed != true
            } else if let v = entry?.votes, let g = v.top, v.level != .unknown, g.score >= minConfidence || v.isConfirmed {
                guess = g
                pendingName = embedderAvailable && !v.isConfirmed
            } else if let g = detectorGuess(d) {
                guess = g
                pendingName = embedderAvailable && entry == nil
            }
            if let g = guess {
                out.append(SceneObject(id: t.id, box: t.box, name: Self.capitalized(g.name), category: g.category,
                                       confidence: g.score, source: g.source, isPending: pendingName,
                                       isSelected: isSelected, isHovered: isHovered))
            } else if isSelected || isHovered {
                // Proposition sans nom sûr : visible seulement si on la vise ou la sélectionne.
                out.append(SceneObject(id: t.id, box: t.box, name: "Objet", category: nil,
                                       confidence: entry?.votes.top?.score ?? d.score, source: .detector,
                                       isPending: embedderAvailable && entry == nil,
                                       isSelected: isSelected, isHovered: isHovered))
            }
        }
        return out
    }

    func selectionInfo() -> SelectionInfo? {
        guard let sel = selection else { return nil }
        let ranked = sel.votes.ranked
        // v0.4 : `best` garde la classe du détecteur quand l'évidence s'abstient (« objet »).
        let top = sel.best
        let name: String
        if let g = top {
            name = Self.capitalized(g.name)
        } else {
            name = embedderAvailable ? "Analyse…" : "Objet inconnu"
        }
        var alternatives: [String] = []
        for g in ranked.dropFirst() where g.score >= 0.03 {
            let n = Self.capitalized(g.name)
            if n != name && !alternatives.contains(n) { alternatives.append(n) }
            if alternatives.count == 3 { break }
        }
        // Dernier contour replacé dans la boîte courante (fondu si un nouveau contour vient d'arriver) ; v0.5 : le
        // contour vivant à l'instant de cette image s'il est disponible (suit la forme, pas seulement la boîte).
        var contour: [NPoint] = sel.isSearching ? [] : sel.contour.contour(in: sel.box, now: clock)
        if !sel.isSearching, let t = frameCaptureTime, !isStill, let frame = live?.frame(id: sel.id, at: t),
           frame.contour.count >= 3 {
            contour = frame.contour
        }
        return SelectionInfo(trackID: sel.trackID, box: sel.box, name: name,
                             article: top?.article ?? "un objet", category: top?.category, usage: top?.usage,
                             confidence: top?.score ?? 0, source: top?.source ?? .detector,
                             alternatives: alternatives, contour: contour, phase: sel.phase)
    }

    var selectionRanked: [ObjectGuess] {
        guard let sel = selection else { return [] }
        let ranked = sel.votes.ranked
        if ranked.isEmpty, let p = sel.provisional { return [p] }
        return ranked
    }

    var selectionContourSource: String? { selection?.contourSource }

    static func capitalized(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }

    // MARK: Apprentissage

    func startTeaching(name: String, now: Double) -> TeachOutcome {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return .refused("Donnez un nom à l'objet.") }
        guard let sel = selection else { return .refused("Sélectionnez d'abord un objet (toucher ou pincer).") }
        guard embedderAvailable else { return .refused("Apprentissage indisponible : modèle SigLIP absent.") }
        if sel.isSearching { return .refused("Objet hors champ : visez-le d'abord.") }
        var session = TeachingSession(name: clean, targetSamples: 12)
        // Les vues déjà mémorisées comptent (horloge antérieure : jamais « trop tôt »).
        for (i, v) in sel.memory.embeddings.suffix(4).enumerated() {
            _ = session.offer(v, at: now - 10 + Double(i) * 0.2)
        }
        teachingSession = session
        teachingTargetID = nil
        teachingStartedAt = now
        teachingState = TeachingState(name: clean, progress: session.progress, message: "Tournez lentement l'objet…")
        return .started
    }

    func cancelTeaching() {
        teachingSession = nil
        teachingTargetID = nil
        teachingState = nil
    }

    /// « Ce n'est pas ça » : apprend tout de suite ce nom avec les vecteurs déjà vus, puis complète quelques angles.
    func correctSelection(name: String, now: Double) -> TeachOutcome {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return .refused("Donnez le bon nom de l'objet.") }
        guard let sel = selection else { return .refused("Aucun objet sélectionné.") }
        let vectors = sel.memory.embeddings
        guard !vectors.isEmpty else {
            // Aucun vecteur encore : apprentissage classique.
            return startTeaching(name: clean, now: now)
        }
        let object = taughtStore.add(name: clean, embeddings: vectors, now: Date().timeIntervalSince1970)
        reclassifyAll()
        if embedderAvailable && !sel.isSearching {
            teachingSession = TeachingSession(name: object.name, targetSamples: 6)
            teachingTargetID = object.id
            teachingStartedAt = now
            teachingState = TeachingState(name: object.name, progress: 0,
                                          message: "Corrigé. Tournez un peu l'objet pour affiner…")
        }
        return .learned(object.name)
    }

    func deleteTaught(id: String) {
        taughtStore.remove(id: id)
        if teachingTargetID == id { cancelTeaching() }
        reclassifyAll()
    }

    func deleteAllTaught() {
        taughtStore.removeAll()
        if teachingTargetID != nil { cancelTeaching() }
        reclassifyAll()
    }

    private func offerTeaching(_ vector: [Float], now: Double, events: inout [Event]) {
        guard var session = teachingSession else { return }
        if session.offer(vector, at: now) {
            teachingSession = session
            if var state = teachingState {
                state.progress = session.progress
                teachingState = state
            }
        }
        if session.isComplete {
            finishTeaching(session, events: &events)
        }
    }

    private func finishTeaching(_ session: TeachingSession, events: inout [Event]) {
        let name: String
        if let id = teachingTargetID, let existing = taughtStore.objects.first(where: { $0.id == id }) {
            taughtStore.addSamples(id: id, embeddings: session.samples)
            name = existing.name
        } else {
            name = taughtStore.add(name: session.name, embeddings: session.samples,
                                   now: Date().timeIntervalSince1970).name
        }
        teachingSession = nil
        teachingTargetID = nil
        teachingState = nil
        reclassifyAll()
        events.append(.teachingCompleted(name: name))
        events.append(.taughtChanged)
    }

    private func updateTeaching(now: Double, events: inout [Event]) {
        guard let session = teachingSession else { return }
        guard let sel = selection else {
            cancelTeaching()
            events.append(.teachingFailed("Apprentissage annulé : plus d'objet sélectionné."))
            return
        }
        if now - teachingStartedAt > Self.teachingTimeout {
            if session.samples.count >= 4 {
                finishTeaching(session, events: &events)
            } else {
                cancelTeaching()
                events.append(.teachingFailed("Pas assez de vues de l'objet : réessayez plus près, en le tournant lentement."))
            }
            return
        }
        let message: String
        if sel.isSearching {
            message = "Objet hors champ : revenez dessus…"
        } else if teachingTargetID != nil {
            message = "Corrigé. Tournez un peu l'objet pour affiner…"
        } else {
            message = "Tournez lentement l'objet…"
        }
        if var state = teachingState, state.message != message || state.progress != session.progress {
            state.message = message
            state.progress = session.progress
            teachingState = state
        }
    }

    /// Reclasse tout ce qui est en mémoire (après un apprentissage, une suppression ou le chargement du vocabulaire).
    private func reclassifyAll() {
        let tracker = tracks
        for (key, entry) in cache {
            let detection = tracker.first { $0.id == key }?.detection
            var fresh = GuessVotes()
            fresh.add(recognitionView(entry.embedding, detector: detection, box: entry.box, wide: false))
            var updated = entry
            updated.votes = fresh
            cache[key] = updated
        }
        guard var sel = selection else { return }
        let detection = sel.trackID.flatMap { id in tracker.first { $0.id == id }?.detection }
        if !sel.memory.embeddings.isEmpty {
            var fresh = GuessVotes()
            for v in sel.memory.embeddings {
                fresh.add(recognitionView(v, detector: detection, box: sel.box, wide: false))
            }
            sel.votes = fresh
            sel.memory.guess = sel.votes.top
        }
        selection = sel
    }
}
