//
//  SceneCoordinator.swift
//  Nexus Vision v0.3
//
//  Logique de scène, indépendante de l'interface et de la source d'images (caméra, photo, démo) :
//   • noms précis des pistes (SigLIP 2 → OpenVocabClassifier), mémorisés par piste et fusionnés dans le temps
//     (vote exponentiel : plusieurs angles stabilisent le nom) ;
//   • file des recadrages à encoder (sélection d'abord, puis pistes sans nom, puis noms anciens ou boîtes changées) ;
//   • sélection : par piste (toucher, pincement), ou par segmentation (SAM 2) sous le point si aucune piste ;
//   • cycle de vie de la cible : suivie → hors champ (recherche par ré-identification) → retrouvée ;
//   • contour : demandé à la sélection puis toutes les ~1,5 s, recalé sur la boîte entre deux calculs ;
//   • apprentissage instantané (TeachingSession) et correction (« Ce n'est pas ça »).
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

// MARK: - Vote des hypothèses dans le temps

/// Moyenne exponentielle des scores par identifiant d'hypothèse : un nom doit revenir sur plusieurs
/// recadrages (angles) pour s'imposer, ce qui évite le scintillement et les erreurs d'un seul angle.
struct GuessVotes {
    private struct Vote {
        var guess: ObjectGuess
        var score: Double
    }

    private var table: [String: Vote] = [:]
    /// Poids de l'ancien score.
    static let keep = 0.6
    static let maxEntries = 8

    var isEmpty: Bool { table.isEmpty }

    mutating func add(_ guesses: [ObjectGuess]) {
        guard !guesses.isEmpty else { return }
        var incoming: [String: ObjectGuess] = [:]
        for g in guesses where incoming[g.id] == nil && g.score.isFinite {
            incoming[g.id] = g
        }
        if table.isEmpty {
            for (id, g) in incoming {
                table[id] = Vote(guess: g, score: g.score)
            }
            return
        }
        var next: [String: Vote] = [:]
        for (id, vote) in table {
            let fresh = incoming[id]
            let s = fresh?.score ?? 0
            next[id] = Vote(guess: fresh ?? vote.guess, score: Self.keep * vote.score + (1 - Self.keep) * s)
        }
        for (id, g) in incoming where next[id] == nil {
            next[id] = Vote(guess: g, score: (1 - Self.keep) * g.score)
        }
        let kept = next.values.filter { $0.score >= 0.01 }.sorted { $0.score > $1.score }.prefix(Self.maxEntries)
        var rebuilt: [String: Vote] = [:]
        for v in kept { rebuilt[v.guess.id] = v }
        table = rebuilt
    }

    /// Hypothèses triées, score = score voté.
    var ranked: [ObjectGuess] {
        table.values
            .sorted { a, b in a.score != b.score ? a.score > b.score : a.guess.id < b.guess.id }
            .map { v -> ObjectGuess in
                var g = v.guess
                g.score = min(1, max(0, v.score))
                return g
            }
    }

    var top: ObjectGuess? { ranked.first }
}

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

    struct HoverState: Equatable {
        var readiness: Double
        var aim: NPoint?
        var hoveredID: Int?
        var handID: Int?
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
        var contourBase: NRect?
        var contourPoints: [NPoint] = []
        var contourSource: String?
        var contourRequestID: Int?
        var contourRequestedAt: Double = -100
        var contourAttempts = 0
        var phase: SelectionPhase = .tracking
        var reacquiredAt: Double = 0
        var lastEmbeddingAt: Double = -100
        var lastSeen: Double
        var gaveUp = false

        var isSearching: Bool {
            if case .searching = phase { return true }
            return false
        }

        var best: ObjectGuess? { votes.top ?? provisional }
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

    private var teachingSession: TeachingSession?
    private var teachingTargetID: String?
    private var teachingStartedAt: Double = 0
    private(set) var teachingState: TeachingState?

    static let personLabel = "person"
    static let pendingTimeout = 3.0
    static let contourRefresh = 1.5
    static let reacquiredDuration = 1.5
    static let giveUpAfter = 60.0
    static let selectedEmbeddingInterval = 0.8
    static let staleEmbeddingAge = 2.0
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
        tracks = []
        cache = [:]
        selection = nil
        pending = nil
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

    /// Meilleure hypothèse de la sélection (pour l'Assistant).
    var selectionGuess: ObjectGuess? { selection?.best }

    // MARK: Mise à jour par image

    func update(confirmed: [ObjectTrack], tracker: ObjectTracker, hands: [TrackedHand],
                embeddings: [EmbeddingData], segmentation: SegmentationData?,
                visionTracking: TrackingState, now: Double) -> [Event] {
        var events: [Event] = []
        tracks = confirmed

        // Les pistes supprimées par le suivi n'ont plus de nom en cache.
        if !cache.isEmpty {
            let alive = Set(tracker.tracks.map { $0.id })
            cache = cache.filter { alive.contains($0.key) }
        }

        for e in embeddings {
            ingestEmbedding(e, tracker: tracker, now: now, events: &events)
        }
        if let s = segmentation {
            ingestSegmentation(s, now: now, events: &events)
        }
        // Image fixe : la segmentation peut être lente (simulateur, CPU) ; on attend plus longtemps.
        if let p = pending, now - p.requestedAt > (isStill ? Self.pendingTimeout * 3 : Self.pendingTimeout) {
            pending = nil
            lastFailureNote = "segmentation trop lente (> \(Int(isStill ? Self.pendingTimeout * 3 : Self.pendingTimeout)) s)"
            events.append(.nothingFound)
        }
        updateSelection(tracker: tracker, hands: hands, visionTracking: visionTracking, now: now, events: &events)
        updateTeaching(now: now, events: &events)
        return events
    }

    private func ingestEmbedding(_ e: EmbeddingData, tracker: ObjectTracker, now: Double, events: inout [Event]) {
        guard !e.vector.isEmpty else { return }
        if e.key < 0 {
            // Sélection hors piste.
            guard var sel = selection, sel.trackID == nil, e.key == -sel.id, !sel.isSearching else { return }
            sel.votes.add(classify(e.vector, detector: nil))
            sel.memory.remember(e.vector, box: e.box, at: now)
            sel.memory.guess = sel.votes.top
            sel.lastEmbeddingAt = now
            selection = sel
            offerTeaching(e.vector, now: now, events: &events)
            return
        }
        let detection = tracker.track(id: e.key)?.detection
        if let d = detection, isPerson(d) { return }   // jamais de vecteur de personne
        let guesses = classify(e.vector, detector: detection)
        var entry = cache[e.key] ?? LabelEntry(embedding: e.vector, box: e.box, time: now)
        entry.embedding = e.vector
        entry.box = e.box
        entry.time = now
        entry.votes.add(guesses)
        cache[e.key] = entry

        if var sel = selection, sel.trackID == e.key {
            sel.votes.add(guesses)
            sel.memory.remember(e.vector, box: e.box, at: now)
            sel.memory.guess = sel.votes.top
            sel.lastEmbeddingAt = now
            selection = sel
            offerTeaching(e.vector, now: now, events: &events)
        }
    }

    private func ingestSegmentation(_ s: SegmentationData, now: Double, events: inout [Event]) {
        if let p = pending, s.id == p.id {
            pending = nil
            let box = s.box.clampedToUnit()
            guard s.contour.count >= 3, box.width > 0.004, box.height > 0.004, box.area <= 0.85 else {
                lastFailureNote = "masque refusé (source \(s.source), \(s.contour.count) points, aire \(Int(box.area * 100)) %)"
                events.append(.nothingFound)
                return
            }
            createSelection(fromMask: box, contour: s.contour, source: s.source, point: p.point, now: now)
            events.append(.selectionCreated)
            return
        }
        guard var sel = selection, let expected = sel.contourRequestID, s.id == expected else { return }
        sel.contourRequestID = nil
        if s.contour.count >= 3, s.box.width > 1e-4, s.box.height > 1e-4 {
            // Points absolus calculés sur (presque) cette image : référence = boîte courante.
            sel.contourBase = sel.box
            sel.contourPoints = s.contour
            sel.contourSource = s.source
        }
        selection = sel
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
        sel.contourBase = box
        sel.contourPoints = contour
        sel.contourSource = source
        sel.contourRequestedAt = now
        sel.contourAttempts = 1
        if let p = point { sel.anchor = SceneGeometry.relative(p, in: box) }
        // Une piste recouvre-t-elle déjà le masque ? (proposition sans classe, objet COCO mal visé…)
        if let t = bestOverlap(box, minIoU: 0.45) {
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
        if let base = sel.contourBase, !sel.contourPoints.isEmpty {
            sel.contourPoints = SceneGeometry.mapContour(sel.contourPoints, from: base, to: sel.box)
        }
        sel.trackID = t.id
        sel.box = t.box
        sel.contourBase = t.box
        if sel.detectorLabel == nil { sel.detectorLabel = detectorLabel(t.detection) }
        if sel.memory.detectorLabel == nil { sel.memory.detectorLabel = sel.detectorLabel }
        if sel.provisional == nil { sel.provisional = detectorGuess(t.detection) }
    }

    private func bestOverlap(_ box: NRect, minIoU: Double) -> ObjectTrack? {
        var best: ObjectTrack?
        var bestIoU = minIoU
        for t in selectableTracks where t.isVisible {
            let iou = t.box.iou(box)
            if iou >= bestIoU {
                bestIoU = iou
                best = t
            }
        }
        return best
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

    private func requestContour(now: Double, negatives: [NPoint], force: Bool) {
        guard var sel = selection, !sel.isSearching else { return }
        // La perception ne garde qu'une demande de segmentation : ne jamais écraser une sélection en attente.
        guard pending == nil else { return }
        if !force {
            if sel.contourRequestID != nil && now - sel.contourRequestedAt < (isStill ? 10 : 2.5) { return }
            if isStill {
                if !sel.contourPoints.isEmpty || sel.contourAttempts >= 3 { return }
                if now - sel.contourRequestedAt < Self.contourRefresh { return }
            } else {
                guard segmentationAllowed || sel.contourPoints.isEmpty else { return }
                if now - sel.contourRequestedAt < Self.contourRefresh { return }
            }
        }
        var positives: [NPoint] = []
        if let a = sel.anchor { positives = [SceneGeometry.absolute(a, in: sel.box)] }
        sel.contourRequestID = requestSegmentation(sel.box, positives, negatives)
        sel.contourRequestedAt = now
        sel.contourAttempts += 1
        selection = sel
    }

    // MARK: Cycle de vie de la cible

    private func updateSelection(tracker: ObjectTracker, hands: [TrackedHand], visionTracking: TrackingState,
                                 now: Double, events: inout [Event]) {
        guard var sel = selection else { return }

        if case .searching(let since) = sel.phase {
            if let found = reidentify(sel, now: now) {
                sel.trackID = found.id
                sel.box = found.box
                sel.phase = .reacquired
                sel.reacquiredAt = now
                sel.lastSeen = now
                sel.gaveUp = false
                sel.contourPoints = []
                sel.contourBase = nil
                sel.contourRequestID = nil
                sel.contourRequestedAt = -100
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

        var lost = false
        if let tid = sel.trackID {
            if let t = tracker.track(id: tid) {
                if t.isVisible {
                    sel.box = t.box
                    sel.lastSeen = now
                    sel.memory.lastBox = t.box
                    sel.memory.lastSeen = now
                }
            } else {
                lost = true
            }
        } else {
            if let vid = sel.visionTrackID {
                switch visionTracking {
                case .tracking(let id, let box, _) where id == vid:
                    sel.box = box
                    sel.lastSeen = now
                    sel.memory.lastBox = box
                    sel.memory.lastSeen = now
                case .lost(let id) where id == vid:
                    lost = true
                default:
                    break
                }
            }
            if !lost, let t = bestOverlap(sel.box, minIoU: 0.5) {
                if sel.visionTrackID != nil {
                    stopVisionTracking()
                    sel.visionTrackID = nil
                }
                attach(&sel, to: t)
                if let entry = cache[t.id] {
                    sel.memory.remember(entry.embedding, box: entry.box, at: now)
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
            selection = sel
            events.append(.lost)
            return
        }

        selection = sel
        requestContour(now: now, negatives: negatives(for: hands, near: sel.box), force: false)
    }

    /// Ré-identification : par vecteurs (SigLIP) si la mémoire en a, sinon même classe détecteur près de
    /// la dernière position.
    private func reidentify(_ sel: Selection, now: Double) -> ObjectTrack? {
        let visible = selectableTracks.filter { $0.isVisible }
        guard !visible.isEmpty else { return nil }
        if !sel.memory.embeddings.isEmpty {
            var candidates: [ReIDCandidate] = []
            for t in visible {
                guard let e = cache[t.id], now - e.time < 3.0 else { continue }
                candidates.append(ReIDCandidate(trackID: t.id, embedding: e.embedding, box: t.box,
                                                detectorLabel: detectorLabel(t.detection)))
            }
            guard let m = ReIdentifier.match(sel.memory, candidates: candidates) else { return nil }
            return visible.first { $0.id == m.candidate.trackID }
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

    /// Ordre : sélection (ou objet appris en cours), candidats de ré-identification, pistes sans nom,
    /// pistes au nom ancien (> 2 s) ou dont la boîte a changé de plus de 30 %.
    func embeddingRequests(now: Double, limit: Int = 6) -> [EmbeddingRequest] {
        guard embedderAvailable else { return [] }
        var out: [EmbeddingRequest] = []
        var used = Set<Int>()
        func add(_ key: Int, _ box: NRect) {
            guard out.count < limit, !used.contains(key), box.width > 0.004, box.height > 0.004 else { return }
            used.insert(key)
            out.append(EmbeddingRequest(key: key, box: box))
        }

        if let sel = selection, !sel.isSearching {
            let key = sel.trackID ?? -sel.id
            var interval = Self.selectedEmbeddingInterval
            if teachingSession != nil || sel.memory.embeddings.isEmpty { interval = 0 }
            if now - sel.lastEmbeddingAt >= interval { add(key, sel.box) }
        }

        let visible = selectableTracks.filter { $0.isVisible }
        if let sel = selection, case .searching(let since) = sel.phase, !sel.gaveUp {
            for t in visible where (cache[t.id]?.time ?? -1) < since {
                add(t.id, t.box)
            }
        }

        let unlabeled = visible.filter { cache[$0.id] == nil }.sorted { $0.box.area > $1.box.area }
        for t in unlabeled { add(t.id, t.box) }

        var stale: [(track: ObjectTrack, age: Double)] = []
        for t in visible {
            guard let e = cache[t.id] else { continue }
            let age = now - e.time
            if age >= Self.staleEmbeddingAge || (age >= 0.4 && SceneGeometry.changed(e.box, t.box)) {
                stale.append((track: t, age: age))
            }
        }
        stale.sort { $0.age > $1.age }
        for s in stale { add(s.track.id, s.track.box) }
        return out
    }

    // MARK: Pincement : main la plus prête et objet visé

    func hover(hands: [TrackedHand]) -> HoverState {
        var bestHand: TrackedHand?
        var bestReadiness = -1.0
        for h in hands {
            let r = PinchTargeter.readiness(h.pose)
            if r.isFinite && r > bestReadiness {
                bestReadiness = r
                bestHand = h
            }
        }
        guard let hand = bestHand else { return HoverState(readiness: 0, aim: nil, hoveredID: nil, handID: nil) }
        let readiness = min(1, max(0, bestReadiness))
        var aim: NPoint?
        var hovered: Int?
        if readiness >= 0.3, let a = PinchTargeter.aimPoint(hand.pose) {
            aim = SceneGeometry.clamp(a)
            if readiness >= 0.45 {
                let regions = hands.map { HandRegion(pose: $0.pose) }
                hovered = PinchTargeter.target(point: SceneGeometry.clamp(a), tracks: selectableTracks, hands: regions)?.id
            }
        }
        return HoverState(readiness: readiness, aim: aim, hoveredID: hovered, handID: hand.id)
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
                pendingName = selection?.votes.isEmpty == true && embedderAvailable
            } else if let g = entry?.votes.top, g.score >= minConfidence {
                guess = g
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
        let top = ranked.first ?? sel.provisional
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
        var contour: [NPoint] = []
        if !sel.isSearching, let base = sel.contourBase, !sel.contourPoints.isEmpty {
            contour = SceneGeometry.mapContour(sel.contourPoints, from: base, to: sel.box)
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
            fresh.add(classify(entry.embedding, detector: detection))
            var updated = entry
            updated.votes = fresh
            cache[key] = updated
        }
        guard var sel = selection else { return }
        let detection = sel.trackID.flatMap { id in tracker.first { $0.id == id }?.detection }
        if !sel.memory.embeddings.isEmpty {
            var fresh = GuessVotes()
            for v in sel.memory.embeddings {
                fresh.add(classify(v, detector: detection))
            }
            sel.votes = fresh
            sel.memory.guess = sel.votes.top
        }
        selection = sel
    }
}
