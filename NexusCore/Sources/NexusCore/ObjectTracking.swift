import Foundation

// MARK: - Piste d'objet

/// Objet détecté suivi d'une image à l'autre.
public struct ObjectTrack: Identifiable, Equatable, Sendable, Codable {
    /// Identifiant de session, jamais réutilisé (même après `ObjectTracker.reset()`).
    public let id: Int
    /// Dernière détection associée ; sa boîte est lissée (moyenne exponentielle).
    public var detection: Detection
    public var firstSeen: Double
    public var lastSeen: Double
    /// Nombre d'images associées.
    public var hits: Int
    /// hits >= confirmFrames.
    public var isConfirmed: Bool
    /// Associée à la dernière mise à jour.
    public var isVisible: Bool

    public init(id: Int, detection: Detection, firstSeen: Double, lastSeen: Double,
                hits: Int = 1, isConfirmed: Bool = false, isVisible: Bool = true) {
        self.id = id
        self.detection = detection
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.hits = hits
        self.isConfirmed = isConfirmed
        self.isVisible = isVisible
    }

    // Raccourcis vers la détection.
    public var label: String { detection.label }
    public var score: Double { detection.score }
    public var box: NRect { detection.box }
    public var classIndex: Int { detection.classIndex }
}

// MARK: - Suivi

/// Suivi multi-objets simple : association gloutonne par IoU décroissant (même classe obligatoire),
/// boîte lissée, oubli des pistes non vues depuis `maxMissedTime`.
///
/// Classe non thread-safe : à utiliser depuis une seule file.
public final class ObjectTracker {
    /// IoU minimale (boîte lissée de la piste / nouvelle détection) pour associer.
    public let iouMatch: Double
    /// Au-delà de ce délai sans association (secondes), la piste est supprimée.
    public let maxMissedTime: Double
    /// Nombre d'images associées avant qu'une piste soit renvoyée (filtre les détections d'une image).
    public let confirmFrames: Int
    /// Poids de l'ANCIENNE boîte dans la moyenne exponentielle (0 = pas de lissage).
    public let smoothing: Double

    private var all: [ObjectTrack] = []
    private var nextID = 1
    private var lastTimestamp: Double?

    public init(iouMatch: Double = 0.25, maxMissedTime: Double = 0.7, confirmFrames: Int = 2, smoothing: Double = 0.45) {
        self.iouMatch = iouMatch
        self.maxMissedTime = maxMissedTime
        self.confirmFrames = max(1, confirmFrames)
        self.smoothing = min(0.95, max(0, smoothing.isFinite ? smoothing : 0))
    }

    /// Toutes les pistes en mémoire (confirmées ou non, visibles ou manquées), par identifiant croissant.
    public var tracks: [ObjectTrack] { all }

    /// Piste encore en mémoire, `nil` si elle a été supprimée (ou jamais créée).
    public func track(id: Int) -> ObjectTrack? {
        all.first { $0.id == id }
    }

    /// Association gloutonne par IoU décroissant, même classe obligatoire ; boîte lissée ; pistes non vues depuis
    /// `maxMissedTime` supprimées. Renvoie les pistes confirmées (visibles ou manquées depuis < maxMissedTime),
    /// par identifiant croissant.
    public func update(detections: [Detection], timestamp: Double) -> [ObjectTrack] {
        // Horloge qui recule (redémarrage) : on repart sans piste, sans réutiliser d'identifiant.
        if let last = lastTimestamp, timestamp < last {
            all.removeAll()
        }
        lastTimestamp = timestamp

        // 1. Oubli des pistes trop anciennes.
        let maxMissed = maxMissedTime
        all.removeAll { timestamp - $0.lastSeen > maxMissed }

        // 2. Paires candidates (même classe, IoU suffisante), triées par IoU décroissant.
        var pairs: [(track: Int, det: Int, iou: Double)] = []
        for (ti, t) in all.enumerated() {
            for (di, d) in detections.enumerated() where d.classIndex == t.detection.classIndex {
                let iou = t.detection.box.iou(d.box)
                if iou > 0 && iou >= iouMatch {
                    pairs.append((track: ti, det: di, iou: iou))
                }
            }
        }
        pairs.sort { $0.iou > $1.iou }

        // 3. Association gloutonne.
        var detectionUsed = [Bool](repeating: false, count: detections.count)
        var trackUsed = [Bool](repeating: false, count: all.count)
        for p in pairs where !detectionUsed[p.det] && !trackUsed[p.track] {
            detectionUsed[p.det] = true
            trackUsed[p.track] = true
            var t = all[p.track]
            let d = detections[p.det]
            let box = smoothed(old: t.detection.box, new: d.box)
            t.detection = Detection(classIndex: d.classIndex, label: d.label, score: d.score, box: box)
            t.lastSeen = timestamp
            t.hits += 1
            t.isVisible = true
            t.isConfirmed = t.hits >= confirmFrames
            all[p.track] = t
        }

        // 4. Pistes non associées : manquées à cette image.
        for ti in all.indices where !trackUsed[ti] {
            all[ti].isVisible = false
        }

        // 5. Détections non associées : nouvelles pistes.
        for (di, d) in detections.enumerated() where !detectionUsed[di] {
            guard d.box.isValid else { continue }
            let track = ObjectTrack(id: nextID, detection: d, firstSeen: timestamp, lastSeen: timestamp,
                                    hits: 1, isConfirmed: confirmFrames <= 1, isVisible: true)
            all.append(track)
            nextID += 1
        }

        return all.filter { $0.isConfirmed }
    }

    /// Oublie toutes les pistes. Les identifiants continuent de croître : un identifiant mémorisé par
    /// l'appelant (sélection) ne désignera jamais une autre piste.
    public func reset() {
        all.removeAll()
        lastTimestamp = nil
    }

    private func smoothed(old: NRect, new: NRect) -> NRect {
        let a = smoothing
        let b = 1 - smoothing
        return NRect(x: a * old.x + b * new.x,
                     y: a * old.y + b * new.y,
                     width: a * old.width + b * new.width,
                     height: a * old.height + b * new.height)
    }
}

// MARK: - Résolution de la sélection

/// Choisit la piste désignée par un point (toucher, pincement) ou un rectangle.
public enum SelectionResolver {
    /// Parmi les pistes (hors `excluding`) dont la boîte agrandie de `margin` contient le point : la plus petite surface.
    /// Sinon la piste dont le bord est le plus proche, si distance <= radius. Sinon nil.
    public static func resolve(point: NPoint, tracks: [ObjectTrack], radius: Double = 0.08, margin: Double = 0.03,
                               excluding: Set<String> = ["person"]) -> ObjectTrack? {
        let candidates = tracks.filter { !excluding.contains($0.detection.label) }

        var inside: ObjectTrack?
        var insideArea = Double.infinity
        for t in candidates {
            let box = t.detection.box
            guard box.insetBy(dx: -margin, dy: -margin).contains(point) else { continue }
            if box.area < insideArea {
                inside = t
                insideArea = box.area
            }
        }
        if let found = inside { return found }

        var nearest: ObjectTrack?
        var nearestDistance = Double.infinity
        var nearestArea = Double.infinity
        for t in candidates {
            let box = t.detection.box
            let d = distance(from: point, to: box)
            guard d <= radius else { continue }
            if d < nearestDistance || (d == nearestDistance && box.area < nearestArea) {
                nearest = t
                nearestDistance = d
                nearestArea = box.area
            }
        }
        return nearest
    }

    /// Piste de meilleur IoU avec le rectangle (>= minIoU), ou dont le centre est dans le rectangle (la plus grande).
    public static func resolve(rect: NRect, tracks: [ObjectTrack], minIoU: Double = 0.15,
                               excluding: Set<String> = ["person"]) -> ObjectTrack? {
        let candidates = tracks.filter { !excluding.contains($0.detection.label) }

        var best: ObjectTrack?
        var bestIoU = 0.0
        for t in candidates {
            let iou = t.detection.box.iou(rect)
            if iou >= minIoU && iou > bestIoU {
                best = t
                bestIoU = iou
            }
        }
        if let found = best { return found }

        var largest: ObjectTrack?
        var largestArea = -1.0
        for t in candidates where rect.contains(t.detection.box.center) {
            if t.detection.box.area > largestArea {
                largest = t
                largestArea = t.detection.box.area
            }
        }
        return largest
    }

    /// Distance euclidienne d'un point au bord d'un rectangle (0 si le point est dedans).
    public static func distance(from p: NPoint, to r: NRect) -> Double {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}
