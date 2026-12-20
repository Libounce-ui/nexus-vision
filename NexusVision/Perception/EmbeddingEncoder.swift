//
//  EmbeddingEncoder.swift
//  Nexus Vision — couche Perception (v0.3)
//
//  Encodeur d'images SigLIP 2 B/16-224 (Core ML, `SigLIP2Image.mlmodelc`) : recadrage carré d'un objet →
//  vecteur de 768 valeurs L2-normalisé, comparé ensuite aux vecteurs texte du vocabulaire (NexusCore).
//
//  Contrat du modèle (docs/ARCHITECTURE.md, v0.3) : entrée `image` ImageType RGB 224×224 (le modèle
//  normalise lui-même : x/127.5 − 1) ; sortie `embedding` [1, 768] Float32 ou Float16, normalisée dans le
//  graphe (on renormalise quand même par sécurité). Les noms réels sont relus dans la description du modèle
//  au chargement (repli sur la première entrée image / la première sortie tableau).
//
//  Ce fichier contient aussi les outils partagés avec `Segmenter` :
//  - `PerceptionCI` : contexte CoreImage partagé sans gestion des couleurs ;
//  - `PixelSquare` / `SquareCropRenderer` : recadrage carré (repère pixels haut-gauche) rendu dans un tampon
//    BGRA réutilisé, complété en gris hors de l'image ;
//  - `MLArrayReader` : lecture sûre (pas mémoire, Float32/Float16/Double/Int32) des MLMultiArray ;
//  - `ModelLookup` : recherche des modèles compilés dans le bundle et des noms d'entrées/sorties.
//
//  Les images analysées sont déjà droites (connexion tournée, orientation `.up`), comme pour ObjectDetector :
//  aucune rotation n'est appliquée ici.
//
//  N'est PAS thread-safe : utilisé uniquement sur la file sérialisée du détecteur.
//

import Foundation
import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import NexusCore

// MARK: - Erreurs communes

enum PerceptionModelError: LocalizedError {
    case cannotCreateBuffer
    case invalidCrop
    case missingFeature(String)
    case missingOutput(String)
    case unexpectedOutput(String)

    var errorDescription: String? {
        switch self {
        case .cannotCreateBuffer: return "Impossible de préparer l'image d'entrée du modèle."
        case .invalidCrop: return "Zone d'image invalide."
        case .missingFeature(let s): return s
        case .missingOutput(let name): return "Le modèle n'a pas renvoyé « \(name) »."
        case .unexpectedOutput(let s): return "Sortie inattendue : \(s)."
        }
    }

    /// Texte court en français pour l'UI.
    static func describe(_ error: Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return error.localizedDescription
    }
}

// MARK: - Contexte CoreImage partagé

enum PerceptionCI {
    /// Sans gestion des couleurs : les valeurs de pixels passent telles quelles. Thread-safe.
    static let context: CIContext = CIContext(options: [
        .workingColorSpace: NSNull(),
        .outputColorSpace: NSNull(),
        .cacheIntermediates: false,
    ])
}

// MARK: - Recadrage carré

/// Carré en pixels de l'image droite, origine en HAUT à gauche. Peut déborder de l'image
/// (la partie hors image est rendue en gris).
struct PixelSquare: Equatable {
    var x: Double
    var y: Double
    var side: Double

    /// Carré de côté `side` centré sur `center` (pixels), décalé pour rester dans l'image quand c'est
    /// possible ; si le côté dépasse une dimension de l'image, il la couvre entièrement sur cet axe.
    static func around(centerX cx: Double, centerY cy: Double, side: Double,
                       imageWidth: Int, imageHeight: Int) -> PixelSquare {
        let w = Double(max(imageWidth, 1)), h = Double(max(imageHeight, 1))
        let s = max(side.isFinite ? side : 1, 1)
        let x = clampPosition(cx - s / 2, side: s, extent: w)
        let y = clampPosition(cy - s / 2, side: s, extent: h)
        return PixelSquare(x: x, y: y, side: s)
    }

    /// Carré autour d'une boîte normalisée : côté = plus grand côté de la boîte × `grow`,
    /// borné à [minSide, maxSide] pixels.
    static func around(box: NRect, grow: Double, minSide: Double, maxSide: Double,
                       imageWidth: Int, imageHeight: Int) -> PixelSquare {
        let w = Double(max(imageWidth, 1)), h = Double(max(imageHeight, 1))
        let bw = (box.maxX - box.minX) * w, bh = (box.maxY - box.minY) * h
        var side = max(bw, bh) * grow
        side = min(max(side, minSide), max(minSide, maxSide))
        let c = box.center
        return around(centerX: c.x * w, centerY: c.y * h, side: side, imageWidth: imageWidth, imageHeight: imageHeight)
    }

    /// Point local du carré (u, v dans [0,1], haut-gauche) → point normalisé de l'image, borné à [0,1].
    func toGlobal(u: Double, v: Double, imageWidth: Int, imageHeight: Int) -> NPoint {
        let w = Double(max(imageWidth, 1)), h = Double(max(imageHeight, 1))
        let gx = (x + u * side) / w
        let gy = (y + v * side) / h
        return NPoint(x: min(max(gx, 0), 1), y: min(max(gy, 0), 1))
    }

    /// Point normalisé de l'image → point local du carré (u, v ; hors [0,1] si en dehors).
    func toLocal(_ p: NPoint, imageWidth: Int, imageHeight: Int) -> (u: Double, v: Double) {
        let w = Double(max(imageWidth, 1)), h = Double(max(imageHeight, 1))
        guard side > 0 else { return (u: -1, v: -1) }
        return (u: (p.x * w - x) / side, v: (p.y * h - y) / side)
    }

    /// Position bornée : dans [0, extent − side] si le carré tient, sinon dans [extent − side, 0].
    private static func clampPosition(_ value: Double, side: Double, extent: Double) -> Double {
        let lower = min(0, extent - side)
        let upper = max(0, extent - side)
        let v = value.isFinite ? value : 0
        return min(max(v, lower), upper)
    }
}

/// Rend un carré de l'image dans un tampon BGRA `side`×`side` réutilisé (fond gris).
/// Non thread-safe (tampon unique, prédiction Core ML synchrone → réutilisation sûre).
final class SquareCropRenderer {
    let side: Int
    private var buffer: CVPixelBuffer?
    private let padImage: CIImage
    private let context: CIContext

    init(side: Int, grey: CGFloat = 0.5, context: CIContext = PerceptionCI.context) {
        self.side = max(1, side)
        self.context = context
        let s = CGFloat(self.side)
        padImage = CIImage(color: CIColor(red: grey, green: grey, blue: grey, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: s, height: s))
    }

    /// `source` : image droite (extent de taille imageWidth × imageHeight). `crop` en pixels haut-gauche.
    func render(_ source: CIImage, imageWidth: Int, imageHeight: Int, crop: PixelSquare) throws -> CVPixelBuffer {
        guard imageWidth > 0, imageHeight > 0, crop.side.isFinite, crop.side >= 1,
              crop.x.isFinite, crop.y.isFinite else { throw PerceptionModelError.invalidCrop }
        let output = try reusableBuffer()
        let out = CGFloat(side)
        let scale = out / CGFloat(crop.side)

        let origin = source.extent.origin
        let base = (origin == .zero) ? source
            : source.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        // Repère CoreImage : origine en BAS à gauche. Bas du carré : y_ci = H − (y + côté).
        let ciBottom = CGFloat(Double(imageHeight) - (crop.y + crop.side))
        let placed = base
            .transformed(by: CGAffineTransform(translationX: -CGFloat(crop.x), y: -ciBottom))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let composed = placed
            .composited(over: padImage)
            .cropped(to: CGRect(x: 0, y: 0, width: out, height: out))
        context.render(composed, to: output, bounds: CGRect(x: 0, y: 0, width: out, height: out), colorSpace: nil)
        return output
    }

    private func reusableBuffer() throws -> CVPixelBuffer {
        if let existing = buffer { return existing }
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, side, side, kCVPixelFormatType_32BGRA,
                                         attributes as CFDictionary, &created)
        guard status == kCVReturnSuccess, let made = created else { throw PerceptionModelError.cannotCreateBuffer }
        buffer = made
        return made
    }
}

// MARK: - Écriture des MLMultiArray

enum MLArrayWriter {
    /// Écrit `value` à la position `elementOffset` (en éléments) : Float32, Float16 (bits), Double, Int32.
    static func set(_ array: MLMultiArray, elementOffset: Int, value: Float) {
        let type = array.dataType
        array.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer, _: [Int]) -> Void in
            switch type {
            case .float32:
                let o = elementOffset * 4
                guard o >= 0, o + 4 <= raw.count else { return }
                raw.storeBytes(of: value, toByteOffset: o, as: Float.self)
            case .int32:
                let o = elementOffset * 4
                guard o >= 0, o + 4 <= raw.count else { return }
                raw.storeBytes(of: Int32(value.rounded()), toByteOffset: o, as: Int32.self)
            case .double:
                let o = elementOffset * 8
                guard o >= 0, o + 8 <= raw.count else { return }
                raw.storeBytes(of: Double(value), toByteOffset: o, as: Double.self)
            case .float16:
                let o = elementOffset * 2
                guard o >= 0, o + 2 <= raw.count else { return }
                raw.storeBytes(of: floatToHalf(value), toByteOffset: o, as: UInt16.self)
            default:
                return
            }
        }
    }

    /// Float32 → IEEE 754 binary16 (arrondi au plus proche, saturation à l'infini, sous-normaux).
    static func floatToHalf(_ f: Float) -> UInt16 {
        let bits = f.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF)
        var mant = bits & 0x007F_FFFF
        if exp == 0xFF { return sign | 0x7C00 | (mant != 0 ? 0x0200 : 0) }
        let e = exp - 127 + 15
        if e >= 0x1F { return sign | 0x7C00 }
        if e <= 0 {
            if e < -10 { return sign }
            mant |= 0x0080_0000
            let shift = UInt32(14 - e)
            var half = mant >> shift
            if (mant >> (shift - 1)) & 1 == 1 { half += 1 }
            return sign | UInt16(half)
        }
        var half = UInt32(e) << 10 | (mant >> 13)
        if mant & 0x1000 != 0 { half += 1 }   // arrondi (le report sur l'exposant reste correct)
        return sign | UInt16(truncatingIfNeeded: half)
    }
}

// MARK: - Lecture des MLMultiArray

enum MLArrayReader {

    /// Lit `count` éléments aux positions (en éléments) données par `elementOffset`, convertis en Float.
    /// Types : Float32, Float16 (lu en bits, sans le type Float16), Double, Int32. nil sinon ou hors tampon.
    static func gather(_ array: MLMultiArray, count: Int, elementOffset: (Int) -> Int) -> [Float]? {
        guard count > 0 else { return [] }
        let type = array.dataType
        let size: Int
        switch type {
        case .float32, .int32: size = 4
        case .double: size = 8
        case .float16: size = 2
        default: return nil
        }
        // Sorties Float16 volumineuses (masques SAM 2) : Core ML les range dans un CVPixelBuffer (IOSurface).
        // Sans verrou, la lecture rendait des zéros (CI v0.3). On lit alors la mémoire du tampon verrouillé,
        // ligne par ligne (bytesPerRow peut inclure un bourrage).
        if let pb = array.pixelBuffer {
            return gatherPixelBuffer(pb, array: array, size: size, count: count, elementOffset: elementOffset)
        }
        var out = [Float](repeating: 0, count: count)
        var ok = true
        array.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Void in
            let total = raw.count
            for i in 0..<count {
                let offset = elementOffset(i) * size
                guard offset >= 0, offset + size <= total else {
                    ok = false
                    return
                }
                let value: Float
                switch type {
                case .float32:
                    value = raw.load(fromByteOffset: offset, as: Float.self)
                case .int32:
                    value = Float(raw.load(fromByteOffset: offset, as: Int32.self))
                case .double:
                    value = Float(raw.load(fromByteOffset: offset, as: Double.self))
                default:
                    value = halfToFloat(raw.load(fromByteOffset: offset, as: UInt16.self))
                }
                out[i] = value
            }
        }
        return ok ? out : nil
    }

    private static func gatherPixelBuffer(_ pb: CVPixelBuffer, array: MLMultiArray, size: Int, count: Int,
                                          elementOffset: (Int) -> Int) -> [Float]? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let rows = CVPixelBufferGetHeight(pb)
        // Largeur logique d'une ligne = dernière dimension du tableau.
        let rowLength = max(array.shape.last?.intValue ?? 1, 1)
        let total = bytesPerRow * rows
        let type = array.dataType
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let flat = elementOffset(i)
            let byte = (flat / rowLength) * bytesPerRow + (flat % rowLength) * size
            guard flat >= 0, byte + size <= total else { return nil }
            let p = base.advanced(by: byte)
            switch type {
            case .float32: out[i] = p.load(as: Float.self)
            case .int32: out[i] = Float(p.load(as: Int32.self))
            case .double: out[i] = Float(p.load(as: Double.self))
            default: out[i] = halfToFloat(p.load(as: UInt16.self))
            }
        }
        return out
    }

    /// Vecteur de la dernière dimension d'un tableau [1, …, 1, N] (pas mémoire respecté).
    static func vector(_ array: MLMultiArray) -> [Float]? {
        let shape = array.shape.map { $0.intValue }
        let strides = array.strides.map { $0.intValue }
        guard let n = shape.last, n > 0, strides.count == shape.count,
              shape.dropLast().allSatisfy({ $0 == 1 }) else { return nil }
        let stride = strides[strides.count - 1]
        return gather(array, count: n, elementOffset: { $0 * stride })
    }

    /// IEEE 754 binary16 → Float32 (normaux, sous-normaux, infinis, NaN).
    static func halfToFloat(_ h: UInt16) -> Float {
        let sign = UInt32(h & 0x8000) << 16
        let exponent = Int((h >> 10) & 0x1F)
        let mantissa = UInt32(h & 0x03FF)
        let bits: UInt32
        if exponent == 0 {
            if mantissa == 0 {
                bits = sign
            } else {
                var e = -1
                var m = mantissa
                repeat {
                    e += 1
                    m <<= 1
                } while (m & 0x0400) == 0
                bits = sign | (UInt32(127 - 15 - e) << 23) | ((m & 0x03FF) << 13)
            }
        } else if exponent == 31 {
            bits = sign | 0x7F80_0000 | (mantissa << 13)
        } else {
            bits = sign | (UInt32(exponent - 15 + 127) << 23) | (mantissa << 13)
        }
        return Float(bitPattern: bits)
    }

    /// Normalisation L2 défensive (vecteur nul ou non fini → renvoyé tel quel / zéros).
    static func normalized(_ v: [Float]) -> [Float] {
        var sum: Float = 0
        for x in v where x.isFinite { sum += x * x }
        let norm = sum.squareRoot()
        guard norm > 1e-12, norm.isFinite else { return v.map { $0.isFinite ? $0 : 0 } }
        return v.map { $0.isFinite ? $0 / norm : 0 }
    }
}

// MARK: - Recherche des modèles et des noms

enum ModelLookup {

    /// Modèle compilé `<name>.mlmodelc` à la racine du bundle (Xcode aplatit les dossiers de ressources
    /// pour les modèles compilés), sinon dans les sous-dossiers donnés.
    static func compiledModelURL(named name: String, subdirectories: [String] = []) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") { return url }
        for sub in subdirectories {
            if let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc", subdirectory: sub) { return url }
        }
        return nil
    }

    /// Premier modèle compilé du bundle (racine et sous-dossiers donnés) dont le nom (minuscules)
    /// contient tous les `tokens`.
    static func compiledModelURL(containing tokens: [String], subdirectories: [String] = []) -> URL? {
        var candidates: [URL] = Bundle.main.urls(forResourcesWithExtension: "mlmodelc", subdirectory: nil) ?? []
        for sub in subdirectories {
            candidates += Bundle.main.urls(forResourcesWithExtension: "mlmodelc", subdirectory: sub) ?? []
        }
        let sorted = candidates.sorted { $0.lastPathComponent < $1.lastPathComponent }
        return sorted.first { url in
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            return tokens.allSatisfy { name.contains($0) }
        }
    }

    /// Nom d'entrée/sortie : d'abord un nom préféré présent, sinon le premier nom (ordre alphabétique)
    /// contenant tous les `tokens` ; `type` facultatif impose le type de la caractéristique.
    static func featureName(in descriptions: [String: MLFeatureDescription], preferred: [String],
                            containing tokens: [String], type: MLFeatureType? = nil) -> String? {
        for name in preferred {
            if let d = descriptions[name], type == nil || d.type == type { return name }
        }
        guard !tokens.isEmpty else { return nil }
        for name in descriptions.keys.sorted() {
            let lower = name.lowercased()
            guard tokens.allSatisfy({ lower.contains($0) }) else { continue }
            if let d = descriptions[name], type == nil || d.type == type { return name }
        }
        return nil
    }

    /// Premier nom (ordre alphabétique) d'un type donné.
    static func firstName(in descriptions: [String: MLFeatureDescription], type: MLFeatureType) -> String? {
        descriptions.keys.sorted().first { descriptions[$0]?.type == type }
    }

    /// Côté d'une entrée image carrée (nil si non carrée ou absente).
    static func squareImageSide(_ description: MLFeatureDescription?) -> Int? {
        guard let c = description?.imageConstraint, c.pixelsWide > 0, c.pixelsWide == c.pixelsHigh else { return nil }
        return c.pixelsWide
    }
}

// MARK: - Encodeur SigLIP 2

final class EmbeddingEncoder {

    static let modelName = "SigLIP2Image"
    /// Boîte agrandie de 15 % avant le recadrage carré.
    static let boxGrow = 1.15
    /// Plus petit côté de recadrage accepté (pixels de l'image).
    static let minCropSide = 8.0

    static func bundledModelURL() -> URL? {
        ModelLookup.compiledModelURL(named: modelName, subdirectories: ["Models", "SigLIP2"])
    }

    /// Dimension du vecteur (768 attendu ; lue dans la description du modèle quand elle est connue).
    let dimension: Int
    /// Côté de l'entrée image (224 attendu).
    let inputSide: Int
    /// Noms réellement utilisés (diagnostic).
    let inputName: String
    let outputName: String

    private let model: MLModel
    private let renderer: SquareCropRenderer

    /// Charge le modèle compilé. Peut prendre une à deux secondes : hors du main thread.
    init(url: URL) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let loaded = try MLModel(contentsOf: url, configuration: configuration)
        let description = loaded.modelDescription
        let inputs = description.inputDescriptionsByName
        let outputs = description.outputDescriptionsByName

        guard let input = ModelLookup.featureName(in: inputs, preferred: ["image"], containing: ["image"], type: .image)
                ?? ModelLookup.firstName(in: inputs, type: .image) else {
            throw PerceptionModelError.missingFeature("SigLIP 2 : entrée image introuvable")
        }
        guard let output = ModelLookup.featureName(in: outputs, preferred: ["embedding"], containing: ["embed"],
                                                   type: .multiArray)
                ?? ModelLookup.firstName(in: outputs, type: .multiArray) else {
            throw PerceptionModelError.missingFeature("SigLIP 2 : sortie « embedding » introuvable")
        }
        let side: Int
        if let s = ModelLookup.squareImageSide(inputs[input]) {
            side = s
        } else if inputs[input]?.imageConstraint == nil {
            side = 224
        } else {
            throw PerceptionModelError.missingFeature("SigLIP 2 : entrée image non carrée")
        }
        let shape = outputs[output]?.multiArrayConstraint?.shape.map { $0.intValue } ?? []
        let dim = shape.last ?? 0

        model = loaded
        inputName = input
        outputName = output
        inputSide = side
        dimension = dim > 0 ? dim : 768
        renderer = SquareCropRenderer(side: side, grey: 0.5)
    }

    /// Vecteur L2-normalisé du recadrage carré autour de `box` (repère image normalisé haut-gauche).
    /// `source` : image droite de taille imageWidth × imageHeight. Lève en cas d'erreur Core ML.
    func embed(source: CIImage, imageWidth: Int, imageHeight: Int, box: NRect) throws -> [Float] {
        let clamped = box.clampedToUnit()
        guard clamped.isValid else { throw PerceptionModelError.invalidCrop }
        let maxSide = Double(max(imageWidth, imageHeight))
        let crop = PixelSquare.around(box: clamped, grow: Self.boxGrow, minSide: Self.minCropSide, maxSide: maxSide,
                                      imageWidth: imageWidth, imageHeight: imageHeight)
        let buffer = try renderer.render(source, imageWidth: imageWidth, imageHeight: imageHeight, crop: crop)
        let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: buffer)])
        let prediction = try model.prediction(from: provider)
        guard let array = prediction.featureValue(for: outputName)?.multiArrayValue else {
            throw PerceptionModelError.missingOutput(outputName)
        }
        guard let raw = MLArrayReader.vector(array), !raw.isEmpty else {
            let shape = array.shape.map { $0.intValue }
            throw PerceptionModelError.unexpectedOutput("\(outputName) \(shape)")
        }
        return MLArrayReader.normalized(raw)
    }
}
