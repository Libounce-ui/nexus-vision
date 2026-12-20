import Foundation

/// Main suivie d'une image à l'autre.
public struct TrackedHand: Identifiable, Equatable, Sendable {
    /// Identifiant de session, stable tant que la main reste suivie.
    public let id: Int
    /// Pose lissée.
    public var pose: HandPose
    /// Geste stabilisé (anti-rebond).
    public var gesture: HandGesture
    /// Bout de l'index (ou milieu pouce/index si pinch).
    public var pointer: NPoint?

    public init(id: Int, pose: HandPose, gesture: HandGesture, pointer: NPoint?) {
        self.id = id
        self.pose = pose
        self.gesture = gesture
        self.pointer = pointer
    }
}

public enum HandEvent: Equatable, Sendable {
    /// Pinch stable depuis `pinchFrames` images → « clic aérien ».
    case pinchBegan(handID: Int, at: NPoint)
    case pinchEnded(handID: Int)
}

/// Suivi multi-mains : association par plus proche voisin (poignet), lissage « 1 € » par articulation,
/// anti-rebond des gestes, détection de pincements stables et latéralité (gauche / droite) estimée par le
/// cœur : `TrackedHand.pose.chirality` porte ce résultat, la latéralité fournie par Vision est ignorée.
///
/// Classe non thread-safe : à utiliser depuis une seule file.
public final class HandTrackingEngine {
    private struct Track {
        let id: Int
        var filters: [HandJoint: PointFilter] = [:]
        var lastSeen: Double
        var anchor: NPoint
        var smoothedPose: HandPose
        var candidate: HandGesture = .none
        var candidateCount: Int = 0
        var stable: HandGesture = .none
        var pinchCount: Int = 0
        var releaseCount: Int = 0
        var pinching: Bool = false
        var pointer: NPoint?
        // Latéralité.
        /// Indices géométriques récents : +confiance = droite, −confiance = gauche.
        var handednessVotes: [Double] = []
        /// Verdict « fort » (deux mains visibles, ordre des poignets), gardé tant que la piste vit.
        var strongChirality: Chirality = .unknown
        /// État de l'hystérésis du vote glissant.
        var votedChirality: Chirality = .unknown
        /// Résultat avant l'éventuelle inversion `swapHandedness`.
        var chirality: Chirality = .unknown
    }

    public let classifier: GestureClassifier
    public let matchDistance: Double
    public let gestureFrames: Int
    public let pinchFrames: Int
    public let lostAfter: Double

    /// Réglages du filtre « 1 € » des articulations. En coordonnées normalisées (vitesses ~0,1 à 3 /s),
    /// un `beta` de l'ordre de 1 à 5 est nécessaire pour que le filtre s'ouvre pendant les mouvements ;
    /// la valeur par défaut de `PointFilter` (0,02) lisserait presque comme un passe-bas fixe.
    /// À modifier avant le premier `update` (les filtres existants gardent leurs réglages).
    public var filterMinCutoff: Double = 1.5
    public var filterBeta: Double = 4.0
    public var filterDCutoff: Double = 1.0

    /// Point de vue de la caméra (caméra arrière par défaut).
    public var handView: HandView = .egocentric
    /// Réglage « inverser gauche/droite » : inverse le résultat final.
    public var swapHandedness: Bool = false
    /// Taille de la fenêtre du vote glissant (images où l'indice géométrique est disponible).
    public var handednessWindow: Int = 15
    /// Écart minimal entre les poignets (en x normalisé) pour appliquer la règle « deux mains ».
    /// En dessous (mains superposées ou bras croisés), chaque main garde sa règle « une main ».
    public var twoHandsMinSeparation: Double = 0.03

    private let handedness = HandednessEstimator()
    private var tracks: [Track] = []
    private var nextID = 1
    private var lastTimestamp: Double?

    public init(classifier: GestureClassifier = GestureClassifier(), matchDistance: Double = 0.25,
                gestureFrames: Int = 3, pinchFrames: Int = 2, lostAfter: Double = 0.4) {
        self.classifier = classifier
        self.matchDistance = matchDistance
        self.gestureFrames = max(1, gestureFrames)
        self.pinchFrames = max(1, pinchFrames)
        self.lostAfter = lostAfter
    }

    /// Nombre de pistes en mémoire (y compris les mains momentanément invisibles).
    public var trackCount: Int { tracks.count }

    /// À appeler à chaque image analysée. `timestamp` en secondes (horloge monotone).
    public func update(poses: [HandPose], timestamp: Double) -> (hands: [TrackedHand], events: [HandEvent]) {
        var events: [HandEvent] = []

        // Horloge qui recule (redémarrage de la caméra) : on repart de zéro.
        if let last = lastTimestamp, timestamp < last {
            for t in tracks where t.pinching { events.append(.pinchEnded(handID: t.id)) }
            tracks.removeAll()
        }
        lastTimestamp = timestamp

        // 1. Oubli des pistes perdues depuis trop longtemps.
        var kept: [Track] = []
        for t in tracks {
            if timestamp - t.lastSeen > lostAfter {
                if t.pinching { events.append(.pinchEnded(handID: t.id)) }
            } else {
                kept.append(t)
            }
        }
        tracks = kept

        // 2. Association gloutonne par distance croissante entre ancres.
        let anchors: [NPoint?] = poses.map { $0.anchor }
        var pairs: [(track: Int, pose: Int, d: Double)] = []
        for (ti, t) in tracks.enumerated() {
            for (pi, a) in anchors.enumerated() {
                guard let a = a else { continue }
                let d = t.anchor.distance(to: a)
                if d < matchDistance { pairs.append((track: ti, pose: pi, d: d)) }
            }
        }
        pairs.sort { $0.d < $1.d }
        var trackForPose: [Int: Int] = [:]
        var usedTracks = Set<Int>()
        for p in pairs where trackForPose[p.pose] == nil && !usedTracks.contains(p.track) {
            trackForPose[p.pose] = p.track
            usedTracks.insert(p.track)
        }

        // 3. Mise à jour des pistes associées, création des nouvelles.
        var visibleIndices: [Int] = []
        for (pi, pose) in poses.enumerated() {
            guard let anchor = anchors[pi] else { continue }   // pose vide : ignorée
            let ti: Int
            if let existing = trackForPose[pi] {
                ti = existing
            } else {
                tracks.append(Track(id: nextID, lastSeen: timestamp, anchor: anchor, smoothedPose: pose))
                nextID += 1
                ti = tracks.count - 1
            }
            update(trackAt: ti, with: pose, anchor: anchor, timestamp: timestamp, events: &events)
            visibleIndices.append(ti)
        }

        // 4. Latéralité (la chirality fournie par Vision est ignorée).
        assignHandedness(visibleIndices)

        let swap = swapHandedness
        let hands = visibleIndices
            .map { tracks[$0] }
            .sorted { $0.id < $1.id }
            .map { (t: Track) -> TrackedHand in
                var pose = t.smoothedPose
                pose.chirality = swap ? t.chirality.opposite : t.chirality
                return TrackedHand(id: t.id, pose: pose, gesture: t.pinching ? .pinch : t.stable, pointer: t.pointer)
            }
        return (hands, events)
    }

    /// Règles de latéralité, dans l'ordre :
    /// 1. Deux mains visibles (poignets assez écartés) : la plus à gauche dans l'image (x le plus petit) est la
    ///    GAUCHE, l'autre la DROITE (vrai en vue egocentric comme en miroir tant que les bras ne se croisent pas).
    ///    Ce verdict « fort » est mémorisé dans la piste.
    /// 2. Sinon, pour chaque main : verdict fort mémorisé s'il existe, sinon vote glissant de l'indice
    ///    géométrique pondéré par sa confiance, avec hystérésis.
    /// 3. L'inversion `swapHandedness` est appliquée à la sortie.
    private func assignHandedness(_ visible: [Int]) {
        if visible.count == 2 {
            let i = visible[0], j = visible[1]
            let xi = tracks[i].anchor.x, xj = tracks[j].anchor.x
            if abs(xi - xj) >= twoHandsMinSeparation {
                let (left, right) = xi < xj ? (i, j) : (j, i)
                tracks[left].strongChirality = .left
                tracks[left].votedChirality = .left
                tracks[left].chirality = .left
                tracks[right].strongChirality = .right
                tracks[right].votedChirality = .right
                tracks[right].chirality = .right
                return
            }
        }
        for ti in visible {
            var t = tracks[ti]
            if t.strongChirality != .unknown {
                t.chirality = t.strongChirality
            } else {
                t.votedChirality = HandednessVote.decide(t.handednessVotes, current: t.votedChirality)
                t.chirality = t.votedChirality
            }
            tracks[ti] = t
        }
    }

    private func update(trackAt ti: Int, with pose: HandPose, anchor: NPoint, timestamp: Double, events: inout [HandEvent]) {
        var t = tracks[ti]
        t.lastSeen = timestamp
        t.anchor = anchor

        // Lissage par articulation (seulement les points présents à cette image).
        var smoothed: [HandJoint: NPoint] = [:]
        for (joint, p) in pose.joints {
            var f = t.filters[joint] ?? PointFilter(minCutoff: filterMinCutoff, beta: filterBeta, dCutoff: filterDCutoff)
            smoothed[joint] = f.filter(p, timestamp: timestamp)
            t.filters[joint] = f
        }
        // La latéralité est fixée plus tard (assignHandedness) ; celle de Vision n'est pas reprise.
        t.smoothedPose = HandPose(joints: smoothed, confidences: pose.confidences, chirality: t.chirality)

        // Indice géométrique de latéralité sur la pose brute, ajouté au vote glissant.
        let (side, confidence) = handedness.geometric(pose, view: handView)
        if side != .unknown {
            t.handednessVotes.append(side == .right ? confidence : -confidence)
            let window = max(1, handednessWindow)
            if t.handednessVotes.count > window {
                t.handednessVotes.removeFirst(t.handednessVotes.count - window)
            }
        }

        // Geste brut sur la pose non lissée (pas de retard), puis anti-rebond.
        let raw = classifier.classify(pose)
        if raw == t.candidate {
            t.candidateCount += 1
        } else {
            t.candidate = raw
            t.candidateCount = 1
        }
        if t.candidateCount >= gestureFrames {
            t.stable = t.candidate
        }

        // Pincement stable → évènements.
        if raw == .pinch {
            t.pinchCount += 1
            t.releaseCount = 0
        } else {
            t.releaseCount += 1
            t.pinchCount = 0
        }

        let smoothedPinch = Self.pinchPoint(smoothed)

        if !t.pinching && t.pinchCount >= pinchFrames {
            t.pinching = true
            // Le « clic » utilise la pose brute : pas de retard dû au lissage.
            if let at = Self.pinchPoint(pose.joints) ?? smoothedPinch {
                events.append(.pinchBegan(handID: t.id, at: at))
            }
        } else if t.pinching && t.releaseCount >= pinchFrames {
            t.pinching = false
            events.append(.pinchEnded(handID: t.id))
        }

        // Pointeur : milieu pouce/index pendant un pinch, sinon bout de l'index.
        if t.pinching || t.stable == .pinch {
            t.pointer = smoothedPinch
        } else {
            t.pointer = smoothed[.indexTip]
        }

        tracks[ti] = t
    }

    private static func pinchPoint(_ joints: [HandJoint: NPoint]) -> NPoint? {
        if let a = joints[.thumbTip], let b = joints[.indexTip] { return NPoint.midpoint(a, b) }
        return joints[.indexTip]
    }

    public func reset() {
        tracks.removeAll()
        nextID = 1
        lastTimestamp = nil
    }
}
