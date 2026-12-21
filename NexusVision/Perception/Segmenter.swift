//
//  Segmenter.swift
//  Nexus Vision — couche Perception (v0.3)
//
//  Contour précis d'un objet à partir d'une boîte et/ou de points :
//  1. SAM 2.1 tiny (Apple Core ML, Apache-2.0) : 3 modèles compilés dans le bundle
//     `SAM2_1TinyImageEncoderFLOAT16`, `SAM2_1TinyPromptEncoderFLOAT16`, `SAM2_1TinyMaskDecoderFLOAT16`
//     (`.mlmodelc`, racine du bundle ou sous-dossier `SAM2`). Fonctionne aussi sur simulateur (CPU).
//  2. Repli : `VNGenerateForegroundInstanceMaskRequest` (iOS 17, pas sur simulateur).
//
//  Entrées/sorties SAM 2 (source : huggingface/sam2-studio `SAM2-Demo/Common/SAM2.swift` et le script de
//  conversion huggingface/segment-anything-2, branche coreml-conversion, `coreml/export.py`) :
//  - encodeur d'image : entrée `image` ImageType 1024×1024 (normalisation dans le modèle), sorties
//    `image_embedding` [1,256,64,64], `feats_s0` [1,32,256,256], `feats_s1` [1,64,128,128] ;
//  - encodeur de prompt : entrées `points` [1,N,2] Float32 (coordonnées en pixels de l'entrée 1024, origine
//    haut-gauche) et `labels` [1,N] Int32 (0 = négatif, 1 = positif, 2 = coin haut-gauche de boîte,
//    3 = coin bas-droit), N ∈ 1…16 ; sorties `sparse_embeddings` [1,N+1,256], `dense_embeddings` [1,256,64,64] ;
//  - décodeur : entrées `image_embedding`, `sparse_embedding` (formes énumérées [1,2…15,256] → N ≤ 14),
//    `dense_embedding`, `feats_s0`, `feats_s1` ; sorties `low_res_masks` [1,3,256,256] (logits, seuil 0)
//    et `scores` [1,3] (IoU prédite, on garde le meilleur masque).
//  Les noms sont relus dans les descriptions des modèles au chargement (avec repli par mots-clés) :
//  s'ils diffèrent, SAM 2 est déclaré indisponible avec un message, jamais de crash.
//
//  Contour : plus grand composant 8-connexe du masque (celui sous le point positif s'il existe),
//  marche de Moore sur le bord, simplification Ramer-Douglas-Peucker ≤ 160 points, repère image normalisé
//  haut-gauche de l'image complète.
//
//  N'est PAS thread-safe : utilisé uniquement sur UNE file sérialisée (v0.5 : `nexus.vision.segmentation`,
//  hors de la boucle d'analyse ; `ForegroundMasker` et `ContourTools` sont utilisables depuis n'importe quelle file).
//
//  v0.5 (lot « contour ») : compteurs de diagnostic (`counters` : masques, vides, dégénérés, erreurs, durées par
//  étage) ; sortie dégénérée (logits constants, cas du simulateur) détectée puis décodeur relancé avec des copies
//  de ses entrées, puis sur CPU seul ; unités de calcul GPU + CPU par défaut (le Neural Engine reste au détecteur
//  et à SigLIP 2), réglables par l'argument de lancement `-NexusSAMUnits all|gpu|ane|cpu`.
//

import Foundation
import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Vision
import QuartzCore
import NexusCore

// MARK: - Types

struct SegmentationPrompt {
    var box: NRect?
    var positives: [NPoint]
    var negatives: [NPoint]
}

struct SegmentationResult {
    var box: NRect              // boîte serrée du masque (ou zone demandée en cas d'échec)
    var contour: [NPoint]       // fermé, ≤ 160 points, vide = échec
    var score: Double
    var source: String          // "sam2" | "vision" | "none"
}

// MARK: - Segmenter

final class Segmenter {

    private enum Tuning {
        static let boxCropGrow = 1.6            // carré autour de la boîte ×1,6
        static let pointCropFraction = 0.35     // carré autour du point : 35 % du petit côté
        static let minCropSide = 32.0
        static let visionRegionGrow = 1.4       // repli Vision : zone = boîte ×1,4
        static let maxContourPoints = 160
        static let maxPositives = 4
        static let maxPromptPoints = 14         // décodeur : sparse ≤ 15 = N + 1 (point de remplissage)
        static let maxSAMFailures = 5           // erreurs Core ML consécutives avant d'abandonner SAM 2
        static let minMaskFraction = 0.0008     // masque plus petit (fraction du recadrage) → échec
        static let visionScore = 0.5            // confiance conventionnelle du repli Vision
    }

    private var sam: SAM2Engine?
    private let masker: ForegroundMasker
    private var samFailures = 0
    /// Dernier message d'erreur SAM 2 (diagnostic), nil si aucune.
    private(set) var lastSAMError: String?
    /// v0.5 — compteurs de diagnostic (panneau Performance, JSON de diagnostic).
    private(set) var counters = SegmentationCounters()

    init(sam: SAM2Engine?, masker: ForegroundMasker = ForegroundMasker()) {
        self.sam = sam
        self.masker = masker
        counters.computeUnits = sam?.unitsLabel ?? ""
    }

    var samAvailable: Bool { sam != nil }
    var visionAvailable: Bool { ForegroundMasker.isSupported }
    var isAvailable: Bool { samAvailable || visionAvailable }

    /// Segmente l'objet désigné. Ne lève jamais : échec → contour vide (source "none").
    func segment(source: CIImage, imageWidth: Int, imageHeight: Int, prompt: SegmentationPrompt) -> SegmentationResult {
        let started = CACurrentMediaTime()
        let r = segmentOnce(source: source, imageWidth: imageWidth, imageHeight: imageHeight, prompt: prompt)
        counters.recordResult(source: r.source, milliseconds: (CACurrentMediaTime() - started) * 1000)
        counters.computeUnits = sam?.unitsLabel ?? (ForegroundMasker.isSupported ? "absent" : "")
        return r
    }

    private func segmentOnce(source: CIImage, imageWidth: Int, imageHeight: Int,
                             prompt: SegmentationPrompt) -> SegmentationResult {
        let fallbackBox = Self.requestedRegion(prompt, imageWidth: imageWidth, imageHeight: imageHeight)
        failureNote = sam == nil ? "SAM 2 absent" : "?"
        guard imageWidth > 0, imageHeight > 0, fallbackBox != nil else {
            return SegmentationResult(box: .zero, contour: [], score: 0, source: "none (prompt vide)")
        }

        if let engine = sam {
            do {
                if let r = try segmentWithSAM(engine, source: source, imageWidth: imageWidth,
                                              imageHeight: imageHeight, prompt: prompt) {
                    samFailures = 0
                    lastSAMError = nil
                    return r
                }
                samFailures = 0
            } catch {
                counters.recordSAM(.error)
                samFailures += 1
                lastSAMError = PerceptionModelError.describe(error)
                failureNote = "erreur SAM : \(PerceptionModelError.describe(error))"
                if samFailures >= Tuning.maxSAMFailures {
                    sam = nil
                }
            }
        }
        if ForegroundMasker.isSupported,
           let r = segmentWithVision(source: source, imageWidth: imageWidth, imageHeight: imageHeight, prompt: prompt) {
            return r
        }
        // Source « none (raison) » : la raison remonte jusqu'à la console (diagnostic).
        return SegmentationResult(box: fallbackBox ?? .zero, contour: [], score: 0, source: "none (\(failureNote))")
    }

    /// Raison du dernier échec SAM (diagnostic).
    private var failureNote = "?"

    // MARK: SAM 2

    private func segmentWithSAM(_ engine: SAM2Engine, source: CIImage, imageWidth: Int, imageHeight: Int,
                                prompt: SegmentationPrompt) throws -> SegmentationResult? {
        guard let crop = Self.samCrop(prompt, imageWidth: imageWidth, imageHeight: imageHeight) else { return nil }
        let side = Double(engine.inputSide)

        // Points dans le repère de l'entrée 1024 (haut-gauche). Boîte d'abord (comme SAM2ImagePredictor).
        var points: [SAMPoint] = []
        func local(_ p: NPoint) -> (Double, Double)? {
            let l = crop.toLocal(p, imageWidth: imageWidth, imageHeight: imageHeight)
            guard l.u >= 0, l.u <= 1, l.v >= 0, l.v <= 1 else { return nil }
            return (l.u * side, l.v * side)
        }
        if let box = prompt.box?.clampedToUnit(), box.isValid {
            let a = crop.toLocal(NPoint(x: box.minX, y: box.minY), imageWidth: imageWidth, imageHeight: imageHeight)
            let b = crop.toLocal(NPoint(x: box.maxX, y: box.maxY), imageWidth: imageWidth, imageHeight: imageHeight)
            points.append(SAMPoint(x: Self.clamp(a.u, 0, 1) * side, y: Self.clamp(a.v, 0, 1) * side, label: 2))
            points.append(SAMPoint(x: Self.clamp(b.u, 0, 1) * side, y: Self.clamp(b.v, 0, 1) * side, label: 3))
        }
        var seed: (u: Double, v: Double)?
        for p in prompt.positives.prefix(Tuning.maxPositives) {
            guard points.count < Tuning.maxPromptPoints, let l = local(p) else { continue }
            points.append(SAMPoint(x: l.0, y: l.1, label: 1))
            if seed == nil { seed = (l.0 / side, l.1 / side) }
        }
        for p in prompt.negatives {
            guard points.count < Tuning.maxPromptPoints else { break }
            guard let l = local(p) else { continue }
            points.append(SAMPoint(x: l.0, y: l.1, label: 0))
        }
        guard !points.isEmpty else { failureNote = "aucun point dans le recadrage"; return nil }
        if seed == nil, let box = prompt.box?.clampedToUnit(), box.isValid {
            let c = crop.toLocal(box.center, imageWidth: imageWidth, imageHeight: imageHeight)
            seed = (c.u, c.v)
        }

        let mask = try engine.segment(source: source, imageWidth: imageWidth, imageHeight: imageHeight,
                                      crop: crop, points: points)
        // v0.5 : logits constants (sortie Core ML inutilisable, même après relance) → repli Vision, compté à part.
        guard !mask.degenerate else {
            counters.recordSAM(.degenerate, encoderMs: mask.encoderMilliseconds, decoderMs: mask.decoderMilliseconds)
            failureNote = "SAM dégénéré (\(mask.stats))"
            return nil
        }
        let w = mask.width, h = mask.height
        var seedPixel: (x: Int, y: Int)?
        if let s = seed {
            seedPixel = (x: Int(s.u * Double(w)), y: Int(s.v * Double(h)))
        }
        let onCount = mask.bits.reduce(0) { $0 + Int($1) }
        guard let component = ContourTools.component(grid: mask.bits, width: w, height: h, seed: seedPixel) else {
            counters.recordSAM(.empty, encoderMs: mask.encoderMilliseconds, decoderMs: mask.decoderMilliseconds)
            failureNote = "masque vide (\(onCount)/\(w * h) px, score \(String(format: "%.2f", mask.score)), \(mask.stats), \(points.count) points)"
            return nil
        }
        // Rejets : masque minuscule, ou couvrant tout le recadrage (gris compris).
        let minCount = max(12, Int(Double(w * h) * Tuning.minMaskFraction))
        let fillsCrop = component.minX <= 0 && component.minY <= 0 && component.maxX >= w - 1 && component.maxY >= h - 1
        guard component.count >= minCount, !fillsCrop else {
            counters.recordSAM(.empty, encoderMs: mask.encoderMilliseconds, decoderMs: mask.decoderMilliseconds)
            failureNote = fillsCrop ? "masque = tout le recadrage (\(component.count) px)"
                                    : "masque trop petit (\(component.count) < \(minCount) px, total \(onCount))"
            return nil
        }

        counters.recordSAM(.mask, encoderMs: mask.encoderMilliseconds, decoderMs: mask.decoderMilliseconds)
        let localContour = ContourTools.traceBoundary(component)
        guard localContour.count >= 3 else { failureNote = "contour introuvable"; return nil }
        let global = localContour.map { crop.toGlobal(u: $0.x, v: $0.y, imageWidth: imageWidth, imageHeight: imageHeight) }
        let imageSize = NSize(width: Double(imageWidth), height: Double(imageHeight))
        let contour = ContourTools.simplifyClosed(global, maxPoints: Tuning.maxContourPoints, imageSize: imageSize)
        guard contour.count >= 3 else { failureNote = "contour simplifié vide"; return nil }

        let a = crop.toGlobal(u: Double(component.minX) / Double(w), v: Double(component.minY) / Double(h),
                              imageWidth: imageWidth, imageHeight: imageHeight)
        let b = crop.toGlobal(u: Double(component.maxX + 1) / Double(w), v: Double(component.maxY + 1) / Double(h),
                              imageWidth: imageWidth, imageHeight: imageHeight)
        let box = NRect(corner: a, corner: b).clampedToUnit()
        let score = mask.score.isFinite ? Self.clamp(mask.score, 0, 1) : 0
        return SegmentationResult(box: box, contour: contour, score: score, source: "sam2")
    }

    // MARK: Repli Vision

    private func segmentWithVision(source: CIImage, imageWidth: Int, imageHeight: Int,
                                   prompt: SegmentationPrompt) -> SegmentationResult? {
        let imageSize = NSize(width: Double(imageWidth), height: Double(imageHeight))
        let seed: NPoint? = prompt.positives.first ?? prompt.box.map { $0.clampedToUnit().center }
        let region: NRect
        if let box = prompt.box?.clampedToUnit(), box.isValid {
            region = Self.fittedInUnit(Self.scaled(box, by: Tuning.visionRegionGrow))
        } else if let p = seed {
            let side = Tuning.pointCropFraction * Double(min(imageWidth, imageHeight))
            let sq = PixelSquare.around(centerX: p.x * Double(imageWidth), centerY: p.y * Double(imageHeight),
                                        side: side, imageWidth: imageWidth, imageHeight: imageHeight)
            region = NRect(x: sq.x / Double(imageWidth), y: sq.y / Double(imageHeight),
                           width: sq.side / Double(imageWidth), height: sq.side / Double(imageHeight)).clampedToUnit()
        } else {
            return nil
        }

        // Zone locale d'abord, puis image entière (instance sous le point seulement).
        var attempts: [(NRect, Bool)] = [(region, true)]
        if seed != nil { attempts.append((NRect.unit, false)) }
        for (area, allowLargest) in attempts {
            guard let map = masker.instanceMap(source: source, imageSize: imageSize, region: area) else { continue }
            var label = 0
            if let p = seed { label = map.label(near: p) }
            if label == 0 && allowLargest { label = map.largestInstance() }
            guard label != 0 else { continue }
            let seedPixel = seed.flatMap { map.pixel(of: $0) }
            guard let component = map.component(of: label, seed: seedPixel) else { continue }
            let local = ContourTools.traceBoundary(component)
            guard local.count >= 3 else { continue }
            let global = local.map { map.toGlobal($0) }
            let contour = ContourTools.simplifyClosed(global, maxPoints: Tuning.maxContourPoints, imageSize: imageSize)
            guard contour.count >= 3 else { continue }
            let a = map.toGlobal(NPoint(x: Double(component.minX) / Double(component.width),
                                        y: Double(component.minY) / Double(component.height)))
            let b = map.toGlobal(NPoint(x: Double(component.maxX + 1) / Double(component.width),
                                        y: Double(component.maxY + 1) / Double(component.height)))
            return SegmentationResult(box: NRect(corner: a, corner: b).clampedToUnit(), contour: contour,
                                      score: Tuning.visionScore, source: "vision")
        }
        return nil
    }

    // MARK: Géométrie

    /// Recadrage SAM : carré autour de la boîte ×1,6, sinon l'image entière (point seul).
    private static func samCrop(_ prompt: SegmentationPrompt, imageWidth: Int, imageHeight: Int) -> PixelSquare? {
        let maxSide = Double(max(imageWidth, imageHeight))
        if let box = prompt.box?.clampedToUnit(), box.isValid {
            return PixelSquare.around(box: box, grow: Tuning.boxCropGrow, minSide: Tuning.minCropSide,
                                      maxSide: maxSide, imageWidth: imageWidth, imageHeight: imageHeight)
        }
        if let p = prompt.positives.first, p.x.isFinite, p.y.isFinite {
            // Point seul : l'image ENTIÈRE (SAM est conçu pour ça). Un petit carré autour du point coupait
            // les objets plus grands que lui, et leur masque « remplit tout » était rejeté (CI v0.3).
            return PixelSquare.around(centerX: Double(imageWidth) / 2, centerY: Double(imageHeight) / 2,
                                      side: maxSide, imageWidth: imageWidth, imageHeight: imageHeight)
        }
        return nil
    }

    /// Zone demandée (repère normalisé), utilisée comme boîte en cas d'échec. nil si le prompt est vide.
    private static func requestedRegion(_ prompt: SegmentationPrompt, imageWidth: Int, imageHeight: Int) -> NRect? {
        if let box = prompt.box?.clampedToUnit(), box.isValid { return box }
        guard let p = prompt.positives.first, p.x.isFinite, p.y.isFinite, imageWidth > 0, imageHeight > 0 else {
            return nil
        }
        let side = Tuning.pointCropFraction * Double(min(imageWidth, imageHeight))
        let w = side / Double(imageWidth), h = side / Double(imageHeight)
        return fittedInUnit(NRect(x: clamp(p.x, 0, 1) - w / 2, y: clamp(p.y, 0, 1) - h / 2, width: w, height: h))
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        guard v.isFinite else { return lo }
        return min(max(v, lo), hi)
    }

    private static func scaled(_ r: NRect, by factor: Double) -> NRect {
        let w = (r.maxX - r.minX) * factor
        let h = (r.maxY - r.minY) * factor
        let c = r.center
        return NRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)
    }

    /// Ramène une boîte dans [0,1]² en la décalant (taille conservée si ≤ 1).
    private static func fittedInUnit(_ r: NRect) -> NRect {
        let w = min(max(r.maxX - r.minX, 0), 1)
        let h = min(max(r.maxY - r.minY, 0), 1)
        let x = min(max(r.minX.isFinite ? r.minX : 0, 0), 1 - w)
        let y = min(max(r.minY.isFinite ? r.minY : 0, 0), 1 - h)
        return NRect(x: x, y: y, width: w, height: h)
    }
}

// MARK: - SAM 2.1 (Core ML)

/// Point du prompt SAM, en pixels de l'entrée du modèle (0…inputSide, haut-gauche).
struct SAMPoint {
    var x: Double
    var y: Double
    var label: Int      // 0 négatif, 1 positif, 2 coin haut-gauche, 3 coin bas-droit
}

/// Masque binaire du meilleur des masques SAM (1 = objet), résolution du décodeur (256×256).
struct SAMMask {
    var bits: [UInt8]
    var width: Int
    var height: Int
    var score: Double
    var stats: String = ""     // diagnostic : min / max des logits, valeurs non finies, type, forme
    /// v0.5 — logits constants ou non finis : sortie inutilisable (≠ masque simplement vide).
    var degenerate = false
    var encoderMilliseconds = 0.0
    var decoderMilliseconds = 0.0
}

final class SAM2Engine {

    static let encoderName = "SAM2_1TinyImageEncoderFLOAT16"
    static let promptEncoderName = "SAM2_1TinyPromptEncoderFLOAT16"
    static let decoderName = "SAM2_1TinyMaskDecoderFLOAT16"
    private static let subdirectories = ["SAM2", "Models/SAM2", "Models"]

    /// URL des 3 modèles compilés, nil si l'un manque.
    static func modelURLs() -> (encoder: URL, prompt: URL, decoder: URL)? {
        let encoder = ModelLookup.compiledModelURL(named: encoderName, subdirectories: subdirectories)
            ?? ModelLookup.compiledModelURL(containing: ["sam2", "imageencoder"], subdirectories: subdirectories)
        let prompt = ModelLookup.compiledModelURL(named: promptEncoderName, subdirectories: subdirectories)
            ?? ModelLookup.compiledModelURL(containing: ["sam2", "promptencoder"], subdirectories: subdirectories)
        let decoder = ModelLookup.compiledModelURL(named: decoderName, subdirectories: subdirectories)
            ?? ModelLookup.compiledModelURL(containing: ["sam2", "maskdecoder"], subdirectories: subdirectories)
        guard let e = encoder, let p = prompt, let d = decoder else { return nil }
        return (e, p, d)
    }

    /// Côté de l'entrée image (1024 attendu).
    let inputSide: Int

    private let encoder: MLModel
    private let promptEncoder: MLModel
    private let decoder: MLModel
    private let renderer: SquareCropRenderer

    // Noms résolus au chargement.
    private let imageInput: String
    private let embeddingOutput: String, s0Output: String, s1Output: String
    private let pointsInput: String, labelsInput: String
    private let pointsType: MLMultiArrayDataType, labelsType: MLMultiArrayDataType
    private let sparseOutput: String, denseOutput: String
    private let decImage: String, decSparse: String, decDense: String, decS0: String, decS1: String
    private let masksOutput: String, scoresOutput: String

    /// v0.5 — unités de calcul (argument de lancement `-NexusSAMUnits all|gpu|ane|cpu`, défaut GPU + CPU :
    /// le Neural Engine reste libre pour YOLOX et SigLIP 2, qui tournent en même temps que SAM 2 désormais).
    static func requestedUnits() -> (units: MLComputeUnits, label: String) {
        let args = ProcessInfo.processInfo.arguments
        let value = args.firstIndex(of: "-NexusSAMUnits").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        switch value?.lowercased() {
        case "all": return (.all, "toutes unités")
        case "ane": return (.cpuAndNeuralEngine, "ANE")
        case "cpu": return (.cpuOnly, "CPU")
        default: return (.cpuAndGPU, "GPU")
        }
    }

    /// Libellé des unités de calcul (diagnostic) ; « décodeur CPU » après bascule.
    var unitsLabel: String { useCPUDecoder ? "\(baseUnitsLabel), décodeur CPU" : baseUnitsLabel }
    private let baseUnitsLabel: String
    private let decoderURL: URL
    /// v0.5 — décodeur CPU seul, chargé à la première sortie dégénérée.
    private var cpuDecoder: MLModel?
    private var useCPUDecoder = false
    private var cpuDecoderFailed = false
    /// Type déclaré de chaque entrée du décodeur (copies de relance).
    private let decoderInputTypes: [String: MLMultiArrayDataType]

    /// Charge les 3 modèles et vérifie les noms. Lève avec un message français.
    init() throws {
        guard let urls = SAM2Engine.modelURLs() else {
            throw PerceptionModelError.missingFeature("SAM 2 : modèles absents du bundle")
        }
        let configuration = MLModelConfiguration()
        let requested = SAM2Engine.requestedUnits()
        configuration.computeUnits = requested.units
        baseUnitsLabel = requested.label
        decoderURL = urls.decoder
        let enc = try MLModel(contentsOf: urls.encoder, configuration: configuration)
        let pro = try MLModel(contentsOf: urls.prompt, configuration: configuration)
        let dec = try MLModel(contentsOf: urls.decoder, configuration: configuration)

        func need(_ name: String?, _ what: String) throws -> String {
            guard let n = name else { throw PerceptionModelError.missingFeature("SAM 2 : \(what) introuvable") }
            return n
        }

        let encIn = enc.modelDescription.inputDescriptionsByName
        let encOut = enc.modelDescription.outputDescriptionsByName
        let image = try need(ModelLookup.featureName(in: encIn, preferred: ["image"], containing: ["image"], type: .image)
                                ?? ModelLookup.firstName(in: encIn, type: .image), "entrée « image »")
        let embedding = try need(ModelLookup.featureName(in: encOut, preferred: ["image_embedding"],
                                                         containing: ["embedding"]), "sortie « image_embedding »")
        let s0 = try need(ModelLookup.featureName(in: encOut, preferred: ["feats_s0"], containing: ["s0"]),
                          "sortie « feats_s0 »")
        let s1 = try need(ModelLookup.featureName(in: encOut, preferred: ["feats_s1"], containing: ["s1"]),
                          "sortie « feats_s1 »")
        let side: Int
        if let s = ModelLookup.squareImageSide(encIn[image]) {
            side = s
        } else if encIn[image]?.imageConstraint == nil {
            side = 1024
        } else {
            throw PerceptionModelError.missingFeature("SAM 2 : entrée image non carrée")
        }

        let proIn = pro.modelDescription.inputDescriptionsByName
        let proOut = pro.modelDescription.outputDescriptionsByName
        let points = try need(ModelLookup.featureName(in: proIn, preferred: ["points"], containing: ["point"]),
                              "entrée « points »")
        let labels = try need(ModelLookup.featureName(in: proIn, preferred: ["labels"], containing: ["label"]),
                              "entrée « labels »")
        let sparse = try need(ModelLookup.featureName(in: proOut, preferred: ["sparse_embeddings"], containing: ["sparse"]),
                              "sortie « sparse_embeddings »")
        let dense = try need(ModelLookup.featureName(in: proOut, preferred: ["dense_embeddings"], containing: ["dense"]),
                             "sortie « dense_embeddings »")

        let decIn = dec.modelDescription.inputDescriptionsByName
        let decOut = dec.modelDescription.outputDescriptionsByName
        let dImage = try need(ModelLookup.featureName(in: decIn, preferred: ["image_embedding"], containing: ["image"]),
                              "entrée décodeur « image_embedding »")
        let dSparse = try need(ModelLookup.featureName(in: decIn, preferred: ["sparse_embedding", "sparse_embeddings"],
                                                       containing: ["sparse"]), "entrée décodeur « sparse_embedding »")
        let dDense = try need(ModelLookup.featureName(in: decIn, preferred: ["dense_embedding", "dense_embeddings"],
                                                      containing: ["dense"]), "entrée décodeur « dense_embedding »")
        let dS0 = try need(ModelLookup.featureName(in: decIn, preferred: ["feats_s0"], containing: ["s0"]),
                           "entrée décodeur « feats_s0 »")
        let dS1 = try need(ModelLookup.featureName(in: decIn, preferred: ["feats_s1"], containing: ["s1"]),
                           "entrée décodeur « feats_s1 »")
        let masks = try need(ModelLookup.featureName(in: decOut, preferred: ["low_res_masks"], containing: ["mask"]),
                             "sortie « low_res_masks »")
        let scores = try need(ModelLookup.featureName(in: decOut, preferred: ["scores"], containing: ["score"])
                                ?? ModelLookup.featureName(in: decOut, preferred: [], containing: ["iou"]),
                              "sortie « scores »")

        encoder = enc
        promptEncoder = pro
        decoder = dec
        inputSide = side
        imageInput = image
        embeddingOutput = embedding
        s0Output = s0
        s1Output = s1
        pointsInput = points
        labelsInput = labels
        pointsType = proIn[points]?.multiArrayConstraint?.dataType ?? .float32
        labelsType = proIn[labels]?.multiArrayConstraint?.dataType ?? .int32
        sparseOutput = sparse
        denseOutput = dense
        decImage = dImage
        decSparse = dSparse
        decDense = dDense
        decS0 = dS0
        decS1 = dS1
        masksOutput = masks
        scoresOutput = scores
        var types: [String: MLMultiArrayDataType] = [:]
        for name in [dImage, dSparse, dDense, dS0, dS1] {
            if let t = decIn[name]?.multiArrayConstraint?.dataType { types[name] = t }
        }
        decoderInputTypes = types
        // Gris neutre pour les zones hors image.
        renderer = SquareCropRenderer(side: side, grey: 0.5)
    }

    /// Encode le recadrage, encode le prompt, décode et renvoie le meilleur masque seuillé (logit > 0).
    func segment(source: CIImage, imageWidth: Int, imageHeight: Int, crop: PixelSquare,
                 points: [SAMPoint]) throws -> SAMMask {
        guard !points.isEmpty else { throw PerceptionModelError.invalidCrop }

        // 1) Encodeur d'image.
        let encoderStart = CACurrentMediaTime()
        let buffer = try renderer.render(source, imageWidth: imageWidth, imageHeight: imageHeight, crop: crop)
        let encoded = try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            imageInput: MLFeatureValue(pixelBuffer: buffer)
        ]))
        guard let embedding = encoded.featureValue(for: embeddingOutput)?.multiArrayValue else {
            throw PerceptionModelError.missingOutput(embeddingOutput)
        }
        guard let s0 = encoded.featureValue(for: s0Output)?.multiArrayValue else {
            throw PerceptionModelError.missingOutput(s0Output)
        }
        guard let s1 = encoded.featureValue(for: s1Output)?.multiArrayValue else {
            throw PerceptionModelError.missingOutput(s1Output)
        }

        // 2) Encodeur de prompt.
        let n = points.count
        let pointArray = try MLMultiArray(shape: [NSNumber(value: 1), NSNumber(value: n), NSNumber(value: 2)],
                                          dataType: pointsType)
        let labelArray = try MLMultiArray(shape: [NSNumber(value: 1), NSNumber(value: n)], dataType: labelsType)
        // Écriture directe en mémoire (pas mémoire respecté) : l'affectation par NSNumber dans un tableau
        // Float16 ne garantit rien selon la version d'iOS (CI v0.3 : masques vides, score 0,99).
        let pStrides = pointArray.strides.map { $0.intValue }
        let lStrides = labelArray.strides.map { $0.intValue }
        for (i, p) in points.enumerated() {
            MLArrayWriter.set(pointArray, elementOffset: i * pStrides[1], value: Float(p.x))
            MLArrayWriter.set(pointArray, elementOffset: i * pStrides[1] + pStrides[2], value: Float(p.y))
            MLArrayWriter.set(labelArray, elementOffset: i * lStrides[1], value: Float(p.label))
        }
        let prompted = try promptEncoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            pointsInput: MLFeatureValue(multiArray: pointArray),
            labelsInput: MLFeatureValue(multiArray: labelArray),
        ]))
        guard let sparse = prompted.featureValue(for: sparseOutput)?.multiArrayValue else {
            throw PerceptionModelError.missingOutput(sparseOutput)
        }
        guard let dense = prompted.featureValue(for: denseOutput)?.multiArrayValue else {
            throw PerceptionModelError.missingOutput(denseOutput)
        }

        // 3) Décodeur.
        let decoderStart = CACurrentMediaTime()
        let inputs: [String: MLMultiArray] = [decImage: embedding, decSparse: sparse, decDense: dense,
                                              decS0: s0, decS1: s1]
        let preferLargest = !points.contains { $0.label == 2 }
        var mask = try decode(inputs, model: useCPUDecoder ? (cpuDecoder ?? decoder) : decoder,
                              preferLargest: preferLargest)
        // v0.5 : sortie dégénérée (logits constants) → relance avec des copies contiguës des entrées (dans le
        // type déclaré : hypothèse d'entrées IOSurface mal relues), puis décodeur CPU seul (hypothèse
        // `conv_transpose` mal exécuté, cf. docs/models/sam2_spec.txt). Une bascule CPU réussie est gardée.
        if mask.degenerate {
            var copies: [String: MLMultiArray] = [:]
            for (name, array) in inputs {
                copies[name] = MLMultiArray(concatenating: [array], axis: 0,
                                            dataType: decoderInputTypes[name] ?? array.dataType)
            }
            let retried = try decode(copies, model: decoder, preferLargest: preferLargest)
            if !retried.degenerate {
                mask = retried
            } else if !cpuDecoderFailed, let cpu = loadCPUDecoder() {
                let onCPU = try decode(copies, model: cpu, preferLargest: preferLargest)
                if !onCPU.degenerate {
                    useCPUDecoder = true
                    mask = onCPU
                } else {
                    cpuDecoderFailed = true   // pas mieux sur CPU : on ne réessaie plus
                    mask.stats += " · relances (copies, CPU) dégénérées"
                }
            } else {
                mask.stats += " · relance (copies) dégénérée"
            }
        }
        mask.encoderMilliseconds = (decoderStart - encoderStart) * 1000
        mask.decoderMilliseconds = (CACurrentMediaTime() - decoderStart) * 1000
        return mask
    }

    private func decode(_ inputs: [String: MLMultiArray], model: MLModel, preferLargest: Bool) throws -> SAMMask {
        var dictionary: [String: Any] = [:]
        for (name, array) in inputs { dictionary[name] = MLFeatureValue(multiArray: array) }
        let decoded = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: dictionary))
        guard let rawMasks = decoded.featureValue(for: masksOutput)?.multiArrayValue else {
            throw PerceptionModelError.missingOutput(masksOutput)
        }
        // Copie Float32 contiguë faite par Core ML lui-même (indépendante du stockage Float16 / IOSurface).
        let masks = rawMasks.dataType == .float32
            ? rawMasks
            : MLMultiArray(concatenating: [rawMasks], axis: 0, dataType: .float32)
        let scores = decoded.featureValue(for: scoresOutput)?.multiArrayValue
        return try Self.bestMask(masks, scores: scores, preferLargest: preferLargest)
    }

    private func loadCPUDecoder() -> MLModel? {
        if let d = cpuDecoder { return d }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        do {
            let d = try MLModel(contentsOf: decoderURL, configuration: configuration)
            cpuDecoder = d
            return d
        } catch {
            cpuDecoderFailed = true
            return nil
        }
    }

    /// Meilleur masque de [1, M, H, W] (ou [M, H, W], [H, W]), seuil logit > 0.
    /// Avec une boîte : score maximal. Point seul (`preferLargest`) : SAM rend partie / objet / ensemble ;
    /// mesuré en CI (docs/models/sam2_spec.txt) le score max choisit souvent une partie (IoU 0,56) :
    /// on prend le plus grand masque dont le score est à moins de 0,12 du meilleur.
    private static func bestMask(_ masks: MLMultiArray, scores: MLMultiArray?, preferLargest: Bool = false) throws -> SAMMask {
        let shape = masks.shape.map { $0.intValue }
        let strides = masks.strides.map { $0.intValue }
        let c = shape.count
        guard c >= 2, strides.count == c else {
            throw PerceptionModelError.unexpectedOutput("masques \(shape)")
        }
        let h = shape[c - 2], w = shape[c - 1]
        let maskCount = c >= 3 ? shape[c - 3] : 1
        let maskStride = c >= 3 ? strides[c - 3] : 0
        guard w > 0, h > 0, maskCount > 0, shape.prefix(max(0, c - 3)).allSatisfy({ $0 == 1 }) else {
            throw PerceptionModelError.unexpectedOutput("masques \(shape)")
        }

        var best = 0
        var bestScore = 0.0
        if let s = scores, let values = MLArrayReader.vector(s), !values.isEmpty {
            var top = -Float.infinity
            for (i, v) in values.prefix(maskCount).enumerated() where v.isFinite && v > top {
                top = v
                best = i
            }
            bestScore = top.isFinite ? Double(top) : 0
        }

        let rowStride = strides[c - 2], colStride = strides[c - 1]
        if preferLargest, maskCount > 1, let s = scores, let values = MLArrayReader.vector(s), values.count >= maskCount {
            var bestArea = -1
            for i in 0..<maskCount where values[i].isFinite && Double(values[i]) >= bestScore - 0.12 {
                let offset = i * maskStride
                guard let l = MLArrayReader.gather(masks, count: w * h, elementOffset: { k in
                    offset + (k / w) * rowStride + (k % w) * colStride
                }) else { continue }
                var area = 0
                for v in l where v > 0 { area += 1 }
                // Un masque qui couvre presque tout le recadrage est le fond, pas l'objet.
                if area > bestArea && area < (w * h * 9) / 10 {
                    bestArea = area
                    best = i
                    bestScore = Double(values[i])
                }
            }
        }
        let base = best * maskStride
        guard let logits = MLArrayReader.gather(masks, count: w * h, elementOffset: { i in
            base + (i / w) * rowStride + (i % w) * colStride
        }) else {
            throw PerceptionModelError.unexpectedOutput("masques (type \(masks.dataType.rawValue))")
        }
        var bits = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) where logits[i] > 0 {
            bits[i] = 1
        }
        var lo = Float.infinity, hi = -Float.infinity, bad = 0
        for v in logits { if v.isFinite { lo = min(lo, v); hi = max(hi, v) } else { bad += 1 } }
        let stats = String(format: "logits %.2f…%.2f, %d non finis, type %d, forme %@, pas %@, masque %d",
                           lo, hi, bad, masks.dataType.rawValue, "\(shape)", "\(strides)", best)
        // v0.5 : logits tous égaux (ou aucun fini) = sortie inutilisable, pas un « objet absent ».
        let degenerate = !(lo.isFinite && hi.isFinite) || hi - lo < 1e-4
        return SAMMask(bits: bits, width: w, height: h, score: bestScore, stats: stats, degenerate: degenerate)
    }
}

// MARK: - Repli Vision : masque d'instances d'avant-plan (iOS 17)

final class ForegroundMasker {

    /// `VNGenerateForegroundInstanceMaskRequest` ne fonctionne pas sur simulateur.
    static var isSupported: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }

    private let context: CIContext
    private let minCropPixels = 16

    init(context: CIContext = PerceptionCI.context) {
        self.context = context
    }

    /// Carte des instances d'avant-plan d'une zone (repère cœur), copiée en mémoire. La zone est RECADRÉE
    /// avant Vision : le masque couvre exactement la zone. nil sur simulateur, en cas d'erreur ou sans instance.
    /// Thread-safe (requête et gestionnaire créés à chaque appel).
    func instanceMap(source: CIImage, imageSize: NSize, region: NRect) -> ForegroundInstanceMap? {
        let W = Int(imageSize.width.rounded()), H = Int(imageSize.height.rounded())
        guard W > 0, H > 0 else { return nil }
        let r = region.clampedToUnit()
        let x0 = max(0, min(W, Int((r.minX * Double(W)).rounded(.down))))
        let y0 = max(0, min(H, Int((r.minY * Double(H)).rounded(.down))))
        let x1 = max(0, min(W, Int((r.maxX * Double(W)).rounded(.up))))
        let y1 = max(0, min(H, Int((r.maxY * Double(H)).rounded(.up))))
        guard x1 - x0 >= minCropPixels, y1 - y0 >= minCropPixels else { return nil }

        // Repère CoreImage : origine en BAS à gauche → y_ci = H − y1.
        let ciRect = CGRect(x: x0, y: H - y1, width: x1 - x0, height: y1 - y0)
        let base = source.extent.origin
        let cropped = source
            .cropped(to: ciRect.offsetBy(dx: base.x, dy: base.y))
            .transformed(by: CGAffineTransform(translationX: -(ciRect.minX + base.x), y: -(ciRect.minY + base.y)))

        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(ciImage: cropped, orientation: .up, options: [.ciContext: context])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        let results: [VNInstanceMaskObservation] = (request.results ?? []).compactMap { $0 as? VNInstanceMaskObservation }
        guard let observation = results.first, !observation.allInstances.isEmpty,
              let labels = Self.copyLabels(observation.instanceMask) else { return nil }

        let crop = NRect(x: Double(x0) / Double(W), y: Double(y0) / Double(H),
                         width: Double(x1 - x0) / Double(W), height: Double(y1 - y0) / Double(H))
        return ForegroundInstanceMap(labels: labels.values, width: labels.width, height: labels.height, crop: crop)
    }

    /// Copie le masque d'instances (0 = fond, n = instance n ; ligne 0 = haut) en octets.
    /// Formats : OneComponent8 (attendu), OneComponent32Float, OneComponent16Half (lu en bits).
    private static func copyLabels(_ buffer: CVPixelBuffer) -> (values: [UInt8], width: Int, height: Int)? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return nil }
        let format = CVPixelBufferGetPixelFormatType(buffer)

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        var values = [UInt8](repeating: 0, count: width * height)
        if format == kCVPixelFormatType_OneComponent8 {
            guard bytesPerRow >= width else { return nil }
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for x in 0..<width { values[y * width + x] = row[x] }
            }
        } else if format == kCVPixelFormatType_OneComponent32Float {
            guard bytesPerRow >= width * 4 else { return nil }
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float.self)
                for x in 0..<width {
                    let v = row[x]
                    values[y * width + x] = v.isFinite ? UInt8(max(0, min(255, v.rounded()))) : 0
                }
            }
        } else if format == kCVPixelFormatType_OneComponent16 {
            guard bytesPerRow >= width * 2 else { return nil }
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width { values[y * width + x] = UInt8(min(255, Int(row[x]))) }
            }
        } else if format == kCVPixelFormatType_OneComponent16Half {
            guard bytesPerRow >= width * 2 else { return nil }
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width {
                    let v = MLArrayReader.halfToFloat(row[x])
                    values[y * width + x] = v.isFinite ? UInt8(max(0, min(255, v.rounded()))) : 0
                }
            }
        } else {
            return nil
        }
        return (values, width, height)
    }
}

/// Carte d'instances d'une zone recadrée. Repère local : pixels du masque, origine en haut à gauche.
struct ForegroundInstanceMap {
    let labels: [UInt8]
    let width: Int
    let height: Int
    /// Zone couverte par le masque, repère cœur global (le masque est étiré sur toute la zone).
    let crop: NRect

    private static let voteRadius = 3

    /// Point local normalisé de la zone (haut-gauche) → point cœur global.
    func toGlobal(_ p: NPoint) -> NPoint {
        NPoint(x: crop.minX + p.x * (crop.maxX - crop.minX), y: crop.minY + p.y * (crop.maxY - crop.minY))
    }

    /// Pixel du masque sous un point global, nil s'il est hors zone.
    func pixel(of point: NPoint) -> (x: Int, y: Int)? {
        let cw = crop.maxX - crop.minX, ch = crop.maxY - crop.minY
        guard cw > 0, ch > 0 else { return nil }
        let lx = (point.x - crop.minX) / cw, ly = (point.y - crop.minY) / ch
        guard lx >= 0, lx <= 1, ly >= 0, ly <= 1 else { return nil }
        return (x: min(width - 1, max(0, Int(lx * Double(width)))),
                y: min(height - 1, max(0, Int(ly * Double(height)))))
    }

    /// Instance sous le point global (vote dans un petit voisinage si le point tombe sur le fond). 0 = aucune.
    func label(near point: NPoint) -> Int {
        guard let p = pixel(of: point) else { return 0 }
        let center = Int(labels[p.y * width + p.x])
        if center != 0 { return center }
        var votes: [Int: Int] = [:]
        let r = Self.voteRadius
        for y in max(0, p.y - r)...min(height - 1, p.y + r) {
            for x in max(0, p.x - r)...min(width - 1, p.x + r) {
                let l = Int(labels[y * width + x])
                if l != 0 { votes[l, default: 0] += 1 }
            }
        }
        return votes.max(by: { $0.value < $1.value })?.key ?? 0
    }

    /// Instance ayant le plus de pixels. 0 = aucune.
    func largestInstance() -> Int {
        var counts = [Int](repeating: 0, count: 256)
        for l in labels where l != 0 { counts[Int(l)] += 1 }
        var best = 0, bestCount = 0
        for (l, c) in counts.enumerated() where c > bestCount {
            best = l
            bestCount = c
        }
        return best
    }

    /// Boîte englobante (repère cœur global) de tous les pixels de l'instance.
    func boundingBox(of label: Int) -> NRect? {
        guard label > 0, label < 256 else { return nil }
        let target = UInt8(label)
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let rowBase = y * width
            for x in 0..<width where labels[rowBase + x] == target {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let a = toGlobal(NPoint(x: Double(minX) / Double(width), y: Double(minY) / Double(height)))
        let b = toGlobal(NPoint(x: Double(maxX + 1) / Double(width), y: Double(maxY + 1) / Double(height)))
        return NRect(corner: a, corner: b).clampedToUnit()
    }

    /// Composant 8-connexe de l'instance (celui sous `seed` s'il existe, sinon le plus grand).
    func component(of label: Int, seed: (x: Int, y: Int)?) -> BinaryMask? {
        guard label > 0, label < 256 else { return nil }
        let target = UInt8(label)
        var grid = [UInt8](repeating: 0, count: labels.count)
        for i in 0..<labels.count where labels[i] == target { grid[i] = 1 }
        return ContourTools.component(grid: grid, width: width, height: height, seed: seed)
    }
}

// MARK: - Outils de contour (Swift pur sur des masques binaires)

/// Masque binaire d'un composant (1 = objet), avec sa boîte en pixels (inclusive) et son nombre de pixels.
struct BinaryMask {
    let bits: [UInt8]
    let width: Int
    let height: Int
    let minX: Int, minY: Int, maxX: Int, maxY: Int
    let count: Int

    func isSet(_ x: Int, _ y: Int) -> Bool {
        x >= 0 && y >= 0 && x < width && y < height && bits[y * width + x] != 0
    }
}

enum ContourTools {

    /// Composant 8-connexe de `grid` (≠ 0 = allumé) : celui qui contient `seed` (ou le pixel allumé le plus
    /// proche dans un rayon de `seedRadius`), sinon le plus grand. nil si la grille est vide.
    static func component(grid: [UInt8], width: Int, height: Int, seed: (x: Int, y: Int)?,
                          seedRadius: Int = 4) -> BinaryMask? {
        let count = width * height
        guard width > 0, height > 0, grid.count >= count else { return nil }
        var ids = [Int32](repeating: 0, count: count)
        var sizes: [Int] = [0]
        var boxes: [(minX: Int, minY: Int, maxX: Int, maxY: Int)] = [(0, 0, -1, -1)]
        var stack: [Int] = []
        stack.reserveCapacity(1024)
        var nextID: Int32 = 0

        for start in 0..<count where grid[start] != 0 && ids[start] == 0 {
            nextID += 1
            ids[start] = nextID
            stack.append(start)
            var size = 0
            var bx0 = width, by0 = height, bx1 = -1, by1 = -1
            while let index = stack.popLast() {
                size += 1
                let x = index % width, y = index / width
                if x < bx0 { bx0 = x }
                if x > bx1 { bx1 = x }
                if y < by0 { by0 = y }
                if y > by1 { by1 = y }
                for dy in -1...1 {
                    let ny = y + dy
                    if ny < 0 || ny >= height { continue }
                    for dx in -1...1 {
                        if dx == 0 && dy == 0 { continue }
                        let nx = x + dx
                        if nx < 0 || nx >= width { continue }
                        let n = ny * width + nx
                        if grid[n] != 0 && ids[n] == 0 {
                            ids[n] = nextID
                            stack.append(n)
                        }
                    }
                }
            }
            sizes.append(size)
            boxes.append((minX: bx0, minY: by0, maxX: bx1, maxY: by1))
        }
        guard nextID > 0 else { return nil }

        var chosen: Int32 = 0
        if let s = seed {
            let sx = min(max(s.x, 0), width - 1), sy = min(max(s.y, 0), height - 1)
            let direct = ids[sy * width + sx]
            if direct != 0 {
                chosen = direct
            } else {
                var bestDistance = Int.max
                let r = max(0, seedRadius)
                for y in max(0, sy - r)...min(height - 1, sy + r) {
                    for x in max(0, sx - r)...min(width - 1, sx + r) {
                        let id = ids[y * width + x]
                        guard id != 0 else { continue }
                        let d = (x - sx) * (x - sx) + (y - sy) * (y - sy)
                        if d < bestDistance {
                            bestDistance = d
                            chosen = id
                        }
                    }
                }
            }
        }
        if chosen == 0 {
            var bestSize = 0
            for id in 1...Int(nextID) where sizes[id] > bestSize {
                bestSize = sizes[id]
                chosen = Int32(id)
            }
        }
        guard chosen > 0 else { return nil }

        var bits = [UInt8](repeating: 0, count: count)
        for i in 0..<count where ids[i] == chosen { bits[i] = 1 }
        let box = boxes[Int(chosen)]
        return BinaryMask(bits: bits, width: width, height: height,
                          minX: box.minX, minY: box.minY, maxX: box.maxX, maxY: box.maxY,
                          count: sizes[Int(chosen)])
    }

    /// Marche sur le bord (Moore, 8-voisins) du composant, depuis son pixel le plus haut puis le plus à gauche.
    /// Repère local normalisé haut-gauche (centres des pixels).
    static func traceBoundary(_ component: BinaryMask) -> [NPoint] {
        let w = component.width, h = component.height
        guard w > 0, h > 0, component.maxX >= component.minX, component.maxY >= component.minY else { return [] }
        var start: (x: Int, y: Int)?
        outer: for y in component.minY...component.maxY {
            for x in component.minX...component.maxX where component.isSet(x, y) {
                start = (x, y)
                break outer
            }
        }
        guard let s = start else { return [] }

        // Voisins dans le sens horaire (y vers le bas) : O, NO, N, NE, E, SE, S, SO.
        let dirs: [(dx: Int, dy: Int)] = [(-1, 0), (-1, -1), (0, -1), (1, -1), (1, 0), (1, 1), (0, 1), (-1, 1)]
        func index(of dx: Int, _ dy: Int) -> Int {
            dirs.firstIndex(where: { $0.dx == dx && $0.dy == dy }) ?? 0
        }

        var points: [(Int, Int)] = [(s.x, s.y)]
        var current = s
        var backtrack = (x: s.x - 1, y: s.y)     // on « arrive » de l'ouest (vide)
        var second: (x: Int, y: Int)?
        let maxSteps = 4 * w * h + 8
        var steps = 0
        while steps < maxSteps {
            steps += 1
            let b = index(of: backtrack.x - current.x, backtrack.y - current.y)
            var found: (x: Int, y: Int)?
            var previous = backtrack
            for k in 1...8 {
                let d = dirs[(b + k) % 8]
                let candidate = (x: current.x + d.dx, y: current.y + d.dy)
                if component.isSet(candidate.x, candidate.y) {
                    found = candidate
                    break
                }
                previous = candidate
            }
            guard let next = found else { break }   // pixel isolé
            // Critère d'arrêt (Jacob) : retour au départ en repartant vers le même deuxième pixel.
            if current.x == s.x && current.y == s.y, let sec = second, sec.x == next.x && sec.y == next.y {
                break
            }
            if second == nil { second = next }
            backtrack = previous
            current = next
            if !(current.x == s.x && current.y == s.y) {
                points.append((current.x, current.y))
            }
        }
        return points.map { NPoint(x: (Double($0.0) + 0.5) / Double(w), y: (Double($0.1) + 0.5) / Double(h)) }
    }

    /// Simplifie un polygone fermé (Ramer-Douglas-Peucker, tolérance en pixels de l'image, augmentée
    /// jusqu'à ≤ maxPoints), puis décimation régulière si nécessaire. Points bornés à [0,1].
    static func simplifyClosed(_ points: [NPoint], maxPoints: Int, imageSize: NSize) -> [NPoint] {
        guard points.count > 3 else { return points }
        let sx = max(imageSize.width, 1), sy = max(imageSize.height, 1)
        let pixels = points.map { NPoint(x: $0.x * sx, y: $0.y * sy) }
        var epsilon = 1.0
        var simplified = pixels
        var attempts = 0
        repeat {
            simplified = rdpClosed(pixels, epsilon: epsilon)
            epsilon *= 1.6
            attempts += 1
        } while simplified.count > maxPoints && attempts < 16
        if simplified.count > maxPoints {
            let step = Double(simplified.count) / Double(maxPoints)
            let source = simplified
            simplified = (0..<maxPoints).map { source[min(source.count - 1, Int(Double($0) * step))] }
        }
        return simplified.map { NPoint(x: min(1, max(0, $0.x / sx)), y: min(1, max(0, $0.y / sy))) }
    }

    /// RDP sur un polygone fermé : coupé au point le plus éloigné du premier, chaque moitié simplifiée.
    private static func rdpClosed(_ pts: [NPoint], epsilon: Double) -> [NPoint] {
        guard pts.count > 3 else { return pts }
        var far = 0, farDist = -1.0
        for (i, p) in pts.enumerated() {
            let d = p.distance(to: pts[0])
            if d > farDist { farDist = d; far = i }
        }
        guard far > 0 else { return [pts[0]] }
        let first = rdp(Array(pts[0...far]), epsilon: epsilon)
        let second = rdp(Array(pts[far...]) + [pts[0]], epsilon: epsilon)
        return first + second.dropFirst().dropLast()
    }

    /// RDP itératif sur une polyligne ouverte (extrémités conservées).
    private static func rdp(_ pts: [NPoint], epsilon: Double) -> [NPoint] {
        guard pts.count > 2 else { return pts }
        var keep = [Bool](repeating: false, count: pts.count)
        keep[0] = true
        keep[pts.count - 1] = true
        var stack: [(Int, Int)] = [(0, pts.count - 1)]
        while let (a, b) = stack.popLast() {
            guard b > a + 1 else { continue }
            var maxD = -1.0, index = a
            for i in (a + 1)..<b {
                let d = segmentDistance(pts[i], pts[a], pts[b])
                if d > maxD { maxD = d; index = i }
            }
            if maxD > epsilon {
                keep[index] = true
                stack.append((a, index))
                stack.append((index, b))
            }
        }
        return pts.enumerated().compactMap { keep[$0.offset] ? $0.element : nil }
    }

    private static func segmentDistance(_ p: NPoint, _ a: NPoint, _ b: NPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        guard len2 > 0 else { return p.distance(to: a) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        return p.distance(to: NPoint(x: a.x + t * dx, y: a.y + t * dy))
    }
}
