import Foundation

// MARK: - Détection

/// Objet détecté par le modèle YOLOX dans une image.
///
/// Nom potentiellement proche d'autres frameworks côté app : en cas d'ambiguïté, qualifier en
/// `NexusCore.Detection`.
public struct Detection: Equatable, Sendable, Codable {
    /// Indice de classe COCO, 0…79.
    public var classIndex: Int
    /// Nom COCO anglais : "cup", "bottle", "mouse", "couch"…
    public var label: String
    /// objectness × probabilité de la classe, dans [0,1].
    public var score: Double
    /// Boîte dans le repère image normalisé du cœur (haut-gauche, y vers le bas), bornée à [0,1].
    public var box: NRect

    public init(classIndex: Int, label: String, score: Double, box: NRect) {
        self.classIndex = classIndex
        self.label = label
        self.score = score
        self.box = box
    }
}

// MARK: - Classes COCO

/// Les 80 classes COCO dans l'ordre exact de YOLOX (`yolox/data/datasets/coco_classes.py`).
public enum COCO {
    public static let labels: [String] = [
        "person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck", "boat",
        "traffic light", "fire hydrant", "stop sign", "parking meter", "bench", "bird", "cat", "dog",
        "horse", "sheep", "cow", "elephant", "bear", "zebra", "giraffe", "backpack", "umbrella",
        "handbag", "tie", "suitcase", "frisbee", "skis", "snowboard", "sports ball", "kite",
        "baseball bat", "baseball glove", "skateboard", "surfboard", "tennis racket", "bottle",
        "wine glass", "cup", "fork", "knife", "spoon", "bowl", "banana", "apple", "sandwich", "orange",
        "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch", "potted plant",
        "bed", "dining table", "toilet", "tv", "laptop", "mouse", "remote", "keyboard", "cell phone",
        "microwave", "oven", "toaster", "sink", "refrigerator", "book", "clock", "vase", "scissors",
        "teddy bear", "hair drier", "toothbrush",
    ]

    /// Indice de la classe « person ».
    public static let personIndex: Int = 0

    /// Indice d'un nom COCO, tolérant à la casse et aux séparateurs ("cell_phone", "Cell Phone" → 67).
    public static func index(of label: String) -> Int? {
        indexByCanonicalLabel[canonical(label)]
    }

    /// Indique si l'identifiant est un des 80 noms COCO (mêmes tolérances que `index(of:)`).
    public static func isLabel(_ label: String) -> Bool {
        index(of: label) != nil
    }

    private static let indexByCanonicalLabel: [String: Int] = {
        var d: [String: Int] = [:]
        for (i, l) in labels.enumerated() { d[canonical(l)] = i }
        return d
    }()

    private static func canonical(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
    }
}

// MARK: - Décodeur YOLOX

/// Décode la sortie brute de YOLOX (`[1, numAnchors, 5 + numClasses]`, Float32 contiguë) en détections.
///
/// Par ligne : `cx, cy, w, h` en pixels de l'entrée carrée (`inputSize`), `objectness` (sigmoïde déjà
/// appliquée), puis les probabilités de classe (sigmoïdes déjà appliquées).
/// Score d'une ancre = objectness × probabilité de sa meilleure classe.
public struct YOLOXDecoder: Sendable {
    public var inputSize: Int
    public var scoreThreshold: Double
    public var nmsThreshold: Double
    public var maxDetections: Int
    public var numClasses: Int
    /// Suppression entre classes différentes : une détection dont la boîte recouvre (IoU >) celle d'une
    /// détection mieux notée d'une AUTRE classe est retirée (même objet vu comme « tasse » et « bouteille »).
    /// Seuil élevé : seules les boîtes quasi identiques sont fusionnées. `nil` désactive (NMS par classe seule).
    public var crossClassIoU: Double?
    /// v0.3 — propositions sans classe. Si défini, une ancre dont la meilleure classe reste sous `scoreThreshold`
    /// mais dont l'objectness ≥ `proposalObjectness` donne une `Detection(classIndex: -1, label: "object",
    /// score: objectness, …)`. NMS entre propositions, suppression si IoU > `proposalSuppressionIoU` avec une
    /// détection classée, au plus `maxProposals`. `nil` (défaut) : comportement v0.2 inchangé.
    public var proposalObjectness: Double? = nil
    public var maxProposals: Int = 8
    public var proposalSuppressionIoU: Double = 0.5

    /// Libellé et indice des propositions sans classe.
    public static let proposalLabel = "object"
    public static let proposalClassIndex = -1

    public init(inputSize: Int = 640, scoreThreshold: Double = 0.30, nmsThreshold: Double = 0.45,
                maxDetections: Int = 40, numClasses: Int = 80) {
        self.inputSize = inputSize
        self.scoreThreshold = scoreThreshold
        self.nmsThreshold = nmsThreshold
        self.maxDetections = maxDetections
        self.numClasses = numClasses
        self.crossClassIoU = 0.9
    }

    /// `output` : [numAnchors × (5 + numClasses)] aplati ligne par ligne. `scale` = r du letterbox
    /// (`min(inputSize / largeur, inputSize / hauteur)`, image placée en haut à gauche).
    /// `imageSize` = taille en pixels de l'image d'origine. Boîtes converties : pixels d'entrée → /r →
    /// normalisées par `imageSize`, bornées à [0,1]. Résultat trié par score décroissant.
    public func decode(_ output: UnsafeBufferPointer<Float>, numAnchors: Int, scale: Double, imageSize: NSize) -> [Detection] {
        let rowLength = 5 + numClasses
        guard numClasses > 0, numAnchors > 0, let base = output.baseAddress,
              scale.isFinite, scale > 0,
              imageSize.width.isFinite, imageSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0
        else { return [] }

        // Tenseur plus court qu'annoncé : on ne lit jamais au-delà du tampon.
        let anchors = min(numAnchors, output.count / rowLength)
        guard anchors > 0 else { return [] }

        let threshold = Float(max(0, scoreThreshold))
        // Propositions : seuil d'objectness propre (nil → désactivé, +∞ jamais atteint).
        var proposalThreshold = Float.infinity
        if let p = proposalObjectness, p.isFinite { proposalThreshold = Float(max(0, p)) }
        let objectnessGate = min(threshold, proposalThreshold)
        let kx = 1.0 / (scale * imageSize.width)
        let ky = 1.0 / (scale * imageSize.height)
        let labels = COCO.labels

        var candidates: [Detection] = []
        candidates.reserveCapacity(128)
        var proposals: [Detection] = []

        var row = base
        for _ in 0..<anchors {
            defer { row += rowLength }

            // Les probabilités de classe sont ≤ 1 : si l'objectness seule est sous le seuil,
            // le score l'est aussi. Ce test rejette l'immense majorité des 8400 ancres sans boucle
            // sur les classes. (NaN → comparaison fausse → rejeté.)
            let objectness = row[4]
            guard objectness >= objectnessGate else { continue }

            var best = 0
            var bestProb = row[5]
            var c = 1
            while c < numClasses {
                let p = row[5 + c]
                if p > bestProb {
                    bestProb = p
                    best = c
                }
                c += 1
            }
            let score = objectness * bestProb
            let classified = score >= threshold && score.isFinite
            let proposal = !classified && objectness >= proposalThreshold && objectness.isFinite
            guard classified || proposal else { continue }

            let cx = Double(row[0])
            let cy = Double(row[1])
            let w = Double(row[2])
            let h = Double(row[3])
            guard cx.isFinite, cy.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else { continue }

            let x0 = Self.clamp01((cx - w / 2) * kx)
            let y0 = Self.clamp01((cy - h / 2) * ky)
            let x1 = Self.clamp01((cx + w / 2) * kx)
            let y1 = Self.clamp01((cy + h / 2) * ky)
            guard x1 > x0, y1 > y0 else { continue }

            let box = NRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            if classified {
                let label = best < labels.count ? labels[best] : "classe \(best)"
                candidates.append(Detection(classIndex: best, label: label, score: Double(score), box: box))
            } else {
                proposals.append(Detection(classIndex: Self.proposalClassIndex, label: Self.proposalLabel,
                                           score: Double(min(1, objectness)), box: box))
            }
        }

        let perClass = Self.nms(candidates, iouThreshold: nmsThreshold, maxDetections: maxDetections)
        var classifiedResult = perClass
        if let cross = crossClassIoU {
            classifiedResult = Self.suppressAcrossClasses(perClass, iouThreshold: cross)
        }
        guard !proposals.isEmpty, maxProposals > 0 else { return classifiedResult }

        // Propositions : NMS entre elles (même classIndex −1), puis retrait de celles qui recouvrent une détection
        // classée, au plus `maxProposals`.
        let suppression = proposalSuppressionIoU
        let nmsProposals = Self.nms(proposals, iouThreshold: nmsThreshold, maxDetections: proposals.count)
        var keptProposals: [Detection] = []
        for p in nmsProposals {
            if classifiedResult.contains(where: { $0.box.iou(p.box) > suppression }) { continue }
            keptProposals.append(p)
            if keptProposals.count >= maxProposals { break }
        }
        guard !keptProposals.isEmpty else { return classifiedResult }
        return (classifiedResult + keptProposals).sorted { $0.score > $1.score }
    }

    /// Variante tableau (tests, appelants sans pointeur).
    public func decode(_ output: [Float], numAnchors: Int, scale: Double, imageSize: NSize) -> [Detection] {
        output.withUnsafeBufferPointer { buffer in
            decode(buffer, numAnchors: numAnchors, scale: scale, imageSize: imageSize)
        }
    }

    /// NMS par classe, tri par score décroissant, au plus `maxDetections`.
    /// Une détection est supprimée si son IoU avec une détection déjà gardée de la même classe dépasse `iouThreshold`.
    public static func nms(_ detections: [Detection], iouThreshold: Double, maxDetections: Int) -> [Detection] {
        guard maxDetections > 0, !detections.isEmpty else { return [] }
        let sorted = detections.sorted { $0.score > $1.score }
        var kept: [Detection] = []
        kept.reserveCapacity(min(maxDetections, sorted.count))
        for d in sorted {
            var suppressed = false
            for k in kept where k.classIndex == d.classIndex {
                if k.box.iou(d.box) > iouThreshold {
                    suppressed = true
                    break
                }
            }
            if !suppressed {
                kept.append(d)
                if kept.count >= maxDetections { break }
            }
        }
        return kept
    }

    /// Retire les détections presque superposées (IoU > seuil) à une détection mieux notée d'une autre classe.
    /// Entrée supposée triée par score décroissant (sortie de `nms`) ; l'ordre est conservé.
    public static func suppressAcrossClasses(_ detections: [Detection], iouThreshold: Double) -> [Detection] {
        var kept: [Detection] = []
        kept.reserveCapacity(detections.count)
        for d in detections {
            var suppressed = false
            for k in kept where k.classIndex != d.classIndex {
                if k.box.iou(d.box) > iouThreshold {
                    suppressed = true
                    break
                }
            }
            if !suppressed { kept.append(d) }
        }
        return kept
    }

    private static func clamp01(_ v: Double) -> Double { min(1, max(0, v)) }
}
