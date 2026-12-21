//
//  TextReader.swift
//  Nexus Vision — couche Perception (v0.4)
//
//  Lecture de texte (OCR) sur l'appareil : Vision `VNRecognizeTextRequest`, niveau précis, français +
//  anglais, correction linguistique. Lit la zone de l'objet sélectionné (boîte + 10 % de marge) ou toute
//  l'image. Le recadrage est copié une fois (petit CGImage en mémoire), lu, puis libéré : aucune image
//  n'est conservée ni écrite. Appelé par `VisionProcessor.requestTextRecognition` sur une file dédiée,
//  hors du chemin temps réel.
//  v0.5 ia-locale : le recadrage est joint à la lecture (`TextReading.image`, RAM seulement) ; `AnswerService`
//  ne le garde que si le moteur voit l'image, et l'efface avec la conversation. Jamais écrit sur disque.
//

import Foundation
import CoreGraphics
import CoreImage
import QuartzCore
import Vision
import NexusCore

/// Résultat d'une lecture de texte.
struct TextReading: Equatable {
    /// Lignes lues, ordre Vision, repère image normalisé haut-gauche (image entière).
    var lines: [RecognizedLine]
    /// Zone lue (repère image normalisé haut-gauche) ; `NRect.unit` pour l'image entière.
    var region: NRect
    var isWholeImage: Bool
    /// Durée totale depuis la demande (attente de l'image comprise), en millisecondes.
    var milliseconds: Double
    /// Message en français si la lecture n'a pas pu se faire (pas d'image, zone trop petite, erreur Vision).
    var failure: String?
    /// v0.5 ia-locale — recadrage lu (RAM seulement, jamais écrit), pour l'IA locale qui voit l'image.
    var image: ReadingImage? = nil

    /// Lignes jointes par des retours à la ligne (texte brut, non nettoyé).
    var text: String { lines.map(\.text).joined(separator: "\n") }
    var isEmpty: Bool { lines.isEmpty }

    static func failed(_ message: String, region: NRect = .unit, isWholeImage: Bool = true,
                       milliseconds: Double = 0) -> TextReading {
        TextReading(lines: [], region: region, isWholeImage: isWholeImage, milliseconds: milliseconds,
                    failure: message)
    }
}

/// v0.5 ia-locale — image jointe à une lecture ; égalité par identité (pas de comparaison de pixels).
struct ReadingImage: Equatable {
    let image: CGImage

    static func == (lhs: ReadingImage, rhs: ReadingImage) -> Bool {
        lhs.image === rhs.image
    }
}

/// OCR Vision. Une instance par file ; `recognize` est synchrone (appeler hors du main thread).
final class TextReader {

    private enum Tuning {
        static let margin = 0.10                  // marge autour de la boîte (fraction de sa taille)
        static let minRegionPixels: CGFloat = 24  // zone plus petite (pixels) → refus
        static let targetLongSide: CGFloat = 1600 // petites zones agrandies jusqu'à ce grand côté…
        static let maxUpscale: CGFloat = 2.5      // … au plus ×2,5
        static let maxLines = 80
        static let languages = ["fr-FR", "en-US"]
    }

    /// Zone à lire : boîte agrandie de 10 % de chaque côté et bornée à l'image ; image entière si nil.
    static func readRegion(for box: NRect?) -> NRect {
        guard let box = box, box.isValid else { return .unit }
        let w = box.maxX - box.minX
        let h = box.maxY - box.minY
        let grown = NRect(x: box.minX - w * Tuning.margin, y: box.minY - h * Tuning.margin,
                          width: w * (1 + 2 * Tuning.margin), height: h * (1 + 2 * Tuning.margin))
        let clamped = grown.clampedToUnit()
        return clamped.isValid ? clamped : .unit
    }

    /// Copie (sRGB 8 bits) de la zone `region` de `source`, agrandie si elle est petite, retournée
    /// horizontalement si l'image analysée est en miroir (caméra avant). nil si la zone est trop petite.
    /// À appeler sur la file de traitement, pendant que le tampon caméra est encore valide.
    static func makeCrop(source: CIImage, region: NRect, mirrored: Bool, context: CIContext) -> CGImage? {
        let extent = source.extent
        guard extent.width > 0, extent.height > 0, extent.width.isFinite, extent.height.isFinite else { return nil }
        // Repère CoreImage : origine en BAS à gauche.
        let rect = CGRect(x: extent.minX + CGFloat(region.minX) * extent.width,
                          y: extent.minY + CGFloat(1 - region.maxY) * extent.height,
                          width: CGFloat(region.maxX - region.minX) * extent.width,
                          height: CGFloat(region.maxY - region.minY) * extent.height).integral
            .intersection(extent)
        guard !rect.isNull, rect.width >= Tuning.minRegionPixels, rect.height >= Tuning.minRegionPixels else {
            return nil
        }
        let longSide = max(rect.width, rect.height)
        let scale = min(Tuning.maxUpscale, max(1, Tuning.targetLongSide / longSide))
        var image = source
            .cropped(to: rect)
            .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let width = (rect.width * scale).rounded(.down)
        let height = (rect.height * scale).rounded(.down)
        if mirrored {
            // Texte remis à l'endroit : symétrie horizontale dans [0, width].
            image = image.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0))
        }
        guard width >= 1, height >= 1 else { return nil }
        return context.createCGImage(image, from: CGRect(x: 0, y: 0, width: width, height: height),
                                     format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    /// Lit le texte du recadrage. `region` : zone de l'image d'origine que couvre le recadrage (pour
    /// replacer les boîtes) ; `mirrored` : le recadrage a été retourné (on retourne les boîtes en retour).
    /// `requestedAt` : instant de la demande (CACurrentMediaTime) pour la durée affichée.
    func recognize(crop: CGImage, region: NRect, isWholeImage: Bool, mirrored: Bool,
                   requestedAt: Double) -> TextReading {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if let supported = try? request.supportedRecognitionLanguages() {
            let wanted = Tuning.languages.filter { supported.contains($0) }
            if !wanted.isEmpty { request.recognitionLanguages = wanted }
        } else {
            request.recognitionLanguages = Tuning.languages
        }

        let handler = VNImageRequestHandler(cgImage: crop, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return .failed("Lecture impossible : \(error.localizedDescription)", region: region,
                           isWholeImage: isWholeImage, milliseconds: Self.elapsed(since: requestedAt))
        }

        let observations: [VNRecognizedTextObservation] =
            ((request as VNRequest).results ?? []).compactMap { $0 as? VNRecognizedTextObservation }
        var lines: [RecognizedLine] = []
        lines.reserveCapacity(min(observations.count, Tuning.maxLines))
        for obs in observations.prefix(Tuning.maxLines) {
            guard let candidate = obs.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // Boîte Vision (bas-gauche, relative au recadrage) → haut-gauche, relative au recadrage.
            var local = VisionConvert.toCore(obs.boundingBox)
            if mirrored {
                local.x = 1 - local.maxX
            }
            // → repère de l'image entière.
            let w = region.maxX - region.minX
            let h = region.maxY - region.minY
            let box = NRect(x: region.minX + local.minX * w, y: region.minY + local.minY * h,
                            width: (local.maxX - local.minX) * w, height: (local.maxY - local.minY) * h)
                .clampedToUnit()
            lines.append(RecognizedLine(text: text, confidence: Double(candidate.confidence), box: box))
        }
        return TextReading(lines: lines, region: region, isWholeImage: isWholeImage,
                           milliseconds: Self.elapsed(since: requestedAt), failure: nil)
    }

    private static func elapsed(since start: Double) -> Double {
        max(0, (CACurrentMediaTime() - start) * 1000)
    }
}
