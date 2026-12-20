//
//  ObjectDetector.swift
//  Nexus Vision — couche Perception
//
//  Détecteur d'objets YOLOX-S (Core ML, 80 classes COCO), chargé par URL depuis le bundle
//  (`YOLOXs.mlmodelc`), sans dépendre de la classe générée par Xcode.
//
//  Contrat du modèle (docs/ARCHITECTURE.md, section v0.2) :
//  - entrée `image` : image 640×640 BGR, pixels 0–255 ;
//  - prétraitement « letterbox » YOLOX : r = min(640/w, 640/h), image redimensionnée par r
//    placée en HAUT À GAUCHE, reste rempli en gris (114,114,114) ;
//  - sortie `output` : MLMultiArray Float32 [1, 8400, 85] (cx, cy, w, h, objectness, 80 classes).
//  Le décodage (seuils, NMS, conversion en repère normalisé haut-gauche) est fait par
//  `YOLOXDecoder` (NexusCore).
//
//  N'est PAS thread-safe : une instance est utilisée par une seule file à la fois
//  (le tampon letterbox est réutilisé d'un appel à l'autre).
//

import Foundation
import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import NexusCore

final class ObjectDetector {

    /// Erreurs du détecteur (Core ML ou préparation de l'entrée).
    enum DetectorError: LocalizedError {
        case cannotCreateInputBuffer
        case missingOutput
        case unexpectedOutputShape([Int])
        case unsupportedOutputType

        var errorDescription: String? {
            switch self {
            case .cannotCreateInputBuffer: return "Impossible de préparer l'image d'entrée du détecteur."
            case .missingOutput: return "Le modèle n'a pas renvoyé de sortie « output »."
            case .unexpectedOutputShape(let s): return "Forme de sortie inattendue : \(s)."
            case .unsupportedOutputType: return "Type de sortie du modèle non pris en charge."
            }
        }
    }

    // MARK: - Contrat

    /// Côté de l'entrée carrée du modèle (640).
    let inputSize: Int

    /// Décodeur YOLOX (seuils modifiables).
    var decoder: YOLOXDecoder

    // MARK: - Constantes du modèle

    static let modelName = "YOLOXs"
    static let inputName = "image"
    static let outputName = "output"
    /// Valeur de remplissage du letterbox (gris YOLOX).
    static let padValue: CGFloat = 114.0 / 255.0

    /// URL du modèle compilé dans le bundle, nil s'il est absent (ajout : permet de distinguer
    /// « modèle absent » de « modèle illisible » dans l'UI).
    static func bundledModelURL() -> URL? {
        Bundle.main.url(forResource: modelName, withExtension: "mlmodelc")
    }

    // MARK: - État

    private let model: MLModel
    /// Contexte CoreImage partagé, SANS gestion des couleurs : les valeurs de pixels passent
    /// telles quelles (comme le cv2.resize de l'entraînement YOLOX).
    private let ciContext: CIContext
    /// Tampon letterbox BGRA 640×640 unique, réutilisé (prediction synchrone → réutilisation sûre).
    private var inputBuffer: CVPixelBuffer?
    /// Fond gris 640×640 (CIImage constante recadrée), composé sous l'image redimensionnée.
    private let padImage: CIImage

    // MARK: - Init

    /// nil si `YOLOXs.mlmodelc` est absent du bundle ou illisible. Peut prendre une à deux
    /// secondes (préparation Neural Engine) : à appeler hors du main thread.
    init?() {
        guard let url = ObjectDetector.bundledModelURL() else { return nil }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        guard let loaded = try? MLModel(contentsOf: url, configuration: configuration) else { return nil }
        model = loaded
        inputSize = 640
        decoder = YOLOXDecoder(inputSize: 640)
        ciContext = CIContext(options: [
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull(),
            .cacheIntermediates: false,
        ])
        let side = CGFloat(640)
        padImage = CIImage(color: CIColor(red: ObjectDetector.padValue,
                                          green: ObjectDetector.padValue,
                                          blue: ObjectDetector.padValue,
                                          alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: side, height: side))
    }

    // MARK: - Détection

    /// Letterbox + prédiction + décodage. Lève en cas d'erreur Core ML.
    func detect(pixelBuffer: CVPixelBuffer) throws -> [NexusCore.Detection] {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        return try detect(source: CIImage(cvPixelBuffer: pixelBuffer), width: width, height: height)
    }

    /// Variante pour une image fixe déjà droite (orientation .up).
    func detect(cgImage: CGImage) throws -> [NexusCore.Detection] {
        try detect(source: CIImage(cgImage: cgImage), width: cgImage.width, height: cgImage.height)
    }

    // MARK: - Interne

    private func detect(source: CIImage, width: Int, height: Int) throws -> [NexusCore.Detection] {
        guard width > 0, height > 0 else { return [] }
        let side = Double(inputSize)
        let r = min(side / Double(width), side / Double(height))
        let input = try letterbox(source, scale: r)

        let provider = try MLDictionaryFeatureProvider(dictionary: [
            ObjectDetector.inputName: MLFeatureValue(pixelBuffer: input)
        ])
        let prediction = try model.prediction(from: provider)
        guard let output = prediction.featureValue(for: ObjectDetector.outputName)?.multiArrayValue else {
            throw DetectorError.missingOutput
        }
        let imageSize = NSize(width: Double(width), height: Double(height))
        return try decode(output, scale: r, imageSize: imageSize)
    }

    /// Remplit le tampon 640×640 : gris 114 partout, image redimensionnée par `r` en HAUT À GAUCHE.
    /// CoreImage a l'origine en BAS à gauche et rend la ligne y = 639 en haut du tampon :
    /// on translate donc l'image redimensionnée de (640 − hauteur redimensionnée) vers le haut.
    private func letterbox(_ source: CIImage, scale r: Double) throws -> CVPixelBuffer {
        let buffer = try reusableInputBuffer()
        let side = CGFloat(inputSize)
        let cr = CGFloat(r)

        // Origine ramenée à (0,0) par sécurité (une CIImage issue d'un tampon commence en 0,0).
        let origin = source.extent.origin
        let normalized = (origin == .zero) ? source
            : source.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        let scaledHeight = normalized.extent.height * cr
        let placed = normalized
            .transformed(by: CGAffineTransform(scaleX: cr, y: cr))
            .transformed(by: CGAffineTransform(translationX: 0, y: side - scaledHeight))
        let composed = placed
            .composited(over: padImage)
            .cropped(to: CGRect(x: 0, y: 0, width: side, height: side))

        ciContext.render(composed, to: buffer,
                         bounds: CGRect(x: 0, y: 0, width: side, height: side),
                         colorSpace: nil)
        return buffer
    }

    /// Tampon BGRA 640×640 créé une fois (IOSurface + compatibilité Metal/CoreGraphics).
    private func reusableInputBuffer() throws -> CVPixelBuffer {
        if let existing = inputBuffer { return existing }
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, inputSize, inputSize,
                                         kCVPixelFormatType_32BGRA,
                                         attributes as CFDictionary, &created)
        guard status == kCVReturnSuccess, let buffer = created else {
            throw DetectorError.cannotCreateInputBuffer
        }
        inputBuffer = buffer
        return buffer
    }

    /// Lit la sortie [1, N, 85] (ou [N, 85]) sans copie si elle est contiguë en Float32,
    /// sinon via une copie sûre qui respecte `strides` (et convertit Float16/Double).
    private func decode(_ array: MLMultiArray, scale r: Double, imageSize: NSize) throws -> [NexusCore.Detection] {
        let shape = array.shape.map { $0.intValue }
        let strides = array.strides.map { $0.intValue }
        let rowLength = 5 + decoder.numClasses
        guard shape.count >= 2, shape.last == rowLength else {
            throw DetectorError.unexpectedOutputShape(shape)
        }
        // Toutes les dimensions de tête autres que celle des ancres doivent valoir 1.
        let anchorsDim = shape.count - 2
        guard shape[0..<anchorsDim].allSatisfy({ $0 == 1 }) else {
            throw DetectorError.unexpectedOutputShape(shape)
        }
        let numAnchors = shape[anchorsDim]
        let anchorStride = strides[anchorsDim]
        let valueStride = strides[anchorsDim + 1]
        let total = numAnchors * rowLength
        let contiguous = (valueStride == 1 && anchorStride == rowLength)

        switch array.dataType {
        case .float32:
            return array.withUnsafeBufferPointer(ofType: Float.self) { ptr -> [NexusCore.Detection] in
                if contiguous && ptr.count >= total {
                    let view = UnsafeBufferPointer(rebasing: ptr[0..<total])
                    return decoder.decode(view, numAnchors: numAnchors, scale: r, imageSize: imageSize)
                }
                let copy = Self.gather(ptr, numAnchors: numAnchors, rowLength: rowLength,
                                       anchorStride: anchorStride, valueStride: valueStride) { $0 }
                return decoder.decode(copy, numAnchors: numAnchors, scale: r, imageSize: imageSize)
            }
        case .double:
            let copy = array.withUnsafeBufferPointer(ofType: Double.self) { ptr in
                Self.gather(ptr, numAnchors: numAnchors, rowLength: rowLength,
                            anchorStride: anchorStride, valueStride: valueStride) { Float($0) }
            }
            return decoder.decode(copy, numAnchors: numAnchors, scale: r, imageSize: imageSize)
        default:
            #if arch(arm64)
            if array.dataType == .float16 {
                let copy = array.withUnsafeBufferPointer(ofType: Float16.self) { ptr in
                    Self.gather(ptr, numAnchors: numAnchors, rowLength: rowLength,
                                anchorStride: anchorStride, valueStride: valueStride) { Float($0) }
                }
                return decoder.decode(copy, numAnchors: numAnchors, scale: r, imageSize: imageSize)
            }
            #endif
            throw DetectorError.unsupportedOutputType
        }
    }

    /// Copie ligne par ligne en respectant les pas mémoire ; valeurs hors tampon → 0.
    private static func gather<S>(_ ptr: UnsafeBufferPointer<S>, numAnchors: Int, rowLength: Int,
                                  anchorStride: Int, valueStride: Int,
                                  convert: (S) -> Float) -> [Float] {
        var out = [Float](repeating: 0, count: numAnchors * rowLength)
        let count = ptr.count
        out.withUnsafeMutableBufferPointer { dst in
            for a in 0..<numAnchors {
                let rowBase = a * anchorStride
                let dstBase = a * rowLength
                for c in 0..<rowLength {
                    let index = rowBase + c * valueStride
                    if index >= 0 && index < count {
                        dst[dstBase + c] = convert(ptr[index])
                    }
                }
            }
        }
        return out
    }
}
