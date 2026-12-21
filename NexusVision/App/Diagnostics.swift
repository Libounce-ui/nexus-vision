//
//  Diagnostics.swift
//  Nexus Vision v0.2
//
//  Capture diagnostic (uniquement sur action explicite de l'utilisateur, ou argument CI
//  `-NexusAutoDiagnostic`) : rapport JSON lisible + image JPEG dans Documents/Diagnostics.
//  Ce fichier ne contient que des types Codable et des fonctions pures (aucun état).
//  Seules autres écritures disque de l'app : les objets appris par l'utilisateur (vecteurs seulement,
//  Application Support/TaughtObjects.json, voir RecognitionService.swift).
//

import Foundation
import UIKit
import NexusCore

// MARK: - Rapport (Codable)

struct DiagnosticReport: Codable {
    var format: String = "nexus-vision-diagnostic/2"
    var date: String
    var device: DiagnosticDevice
    var app: DiagnosticApp
    var mode: String
    var settings: DiagnosticSettings
    var imageSize: NSize
    var snapshotFile: String?
    var snapshotSize: NSize?
    var detector: DiagnosticDetector
    var rawDetections: [DiagnosticDetection]
    var tracks: [DiagnosticTrack]
    var selection: DiagnosticSelection?
    var hands: [DiagnosticHand]
    var metrics: DiagnosticMetrics
    var thermalState: String
    var console: [DiagnosticConsoleLine]
    // v0.3
    var recognitionStatus: String = ""
    var recognition: DiagnosticRecognition?
    var sceneObjects: [DiagnosticSceneObject] = []
    var pinch: DiagnosticPinch?
    var perf: PerfSnapshot?
    /// Nombre d'objets appris (aucun vecteur dans le rapport).
    var taughtObjectCount: Int = 0
    // v0.4 — suivi du regard (état seulement : jamais de donnée du visage ni de point regardé).
    var gaze: DiagnosticGaze?
}

/// v0.4 — état du suivi du regard (aucune donnée du visage).
struct DiagnosticGaze: Codable {
    var active: Bool
    var mode: String
    var state: String
    var confidence: Double
    var needsCalibration: Bool
    var calibrationQuality: String?
    var depthStatus: String
    var forwarded: Int
    var skipped: Int
    var conversionMs: Double
    // v0.5 regard — précision et conditions (aucune donnée du visage, aucun point regardé).
    var accuracyDeg: Double? = nil
    var placementIssue: String? = nil
    var implicitSamples: Int? = nil
    var faceUpdateHz: Double? = nil
    var device: String? = nil
}

/// État de la reconnaissance en vocabulaire ouvert (aucun vecteur).
struct DiagnosticRecognition: Codable {
    var vocabularyCount: Int
    var classifierReady: Bool
    var embedderAvailable: Bool
    var segmenterAvailable: Bool
    var modelStatus: String
    var problem: String?
    var temperature: Double?
    var detectorInterval: Int?
    var maxEmbeddingsPerFrame: Int?
}

/// Objet de la scène tel qu'affiché.
struct DiagnosticSceneObject: Codable {
    var id: Int
    var name: String
    var category: String?
    var confidence: Double
    var source: String
    var isPending: Bool
    var isSelected: Bool
    var isHovered: Bool
    var box: NRect
}

/// Main la plus prête à pincer.
struct DiagnosticPinch: Codable {
    var readiness: Double
    var aimPoint: NPoint?
    var hoveredObjectID: Int?
    /// v0.4 — geste en cours (`idle`, `pinchReady`, `pinchHolding`, `pointing`) et progression 0…1.
    var mode: String? = nil
    var progress: Double? = nil
}

struct DiagnosticDevice: Codable {
    var model: String
    var machine: String
    var systemName: String
    var systemVersion: String
}

struct DiagnosticApp: Codable {
    var version: String
    var build: String
}

struct DiagnosticSettings: Codable {
    var analysisRate: Double
    var analysisEnabled: Bool
    var cameraPosition: String
    var highResolution: Bool
    var detectorEnabled: Bool
    var showAllDetections: Bool
    var showPeople: Bool
    var swapHandedness: Bool
    var pinchToSelect: Bool
    var showSkeleton: Bool
}

struct DiagnosticDetector: Codable {
    var enabled: Bool
    var available: Bool
    var status: String
    var lastMilliseconds: Double?
}

struct DiagnosticDetection: Codable {
    var classIndex: Int
    var label: String
    var labelFR: String
    var score: Double
    var box: NRect
}

struct DiagnosticTrack: Codable {
    var id: Int
    var label: String
    var labelFR: String
    var score: Double
    var box: NRect
    var hits: Int
    var isConfirmed: Bool
    var isVisible: Bool
    var ageSeconds: Double
}

struct DiagnosticSelection: Codable {
    var source: String               // "detecteur" | "repli" | "demo"
    var trackID: Int?
    var title: String?
    var labels: [DiagnosticLabel]
    var state: String                // "suivi" | "perdue" | "analyse"
    var box: NRect?
    var contour: [NPoint]
    // v0.3
    var name: String?
    var article: String?
    var category: String?
    var confidence: Double?
    var labelSource: String?         // "detector" | "vocabulary" | "taught" | "demo"
    var alternatives: [String] = []
    var phase: String?               // "tracking" | "searching" | "reacquired"
    var contourPointCount: Int = 0
    var contourSource: String?       // "sam2" | "vision" | "demo"
    var memoryEmbeddings: Int = 0
}

struct DiagnosticLabel: Codable {
    var identifier: String
    var confidence: Double
}

struct DiagnosticHand: Codable {
    var id: Int
    var handedness: String
    var gesture: String
    var pointer: NPoint?
    var joints: [String: NPoint]
}

struct DiagnosticMetrics: Codable {
    var cameraFPS: Double
    var analysisFPS: Double
    var latencyP50: Double?
    var latencyP95: Double?
    var visionP50: Double?
    var detectorP50: Double?
    var detectorP95: Double?
    var contextCount: Int
}

struct DiagnosticConsoleLine: Codable {
    var date: String
    var role: String
    var text: String
}

/// Partage des fichiers d'une capture (feuille de partage).
struct DiagnosticShare: Identifiable {
    let id = UUID()
    let urls: [URL]
}

// MARK: - Outils (fonctions pures, appelables depuis n'importe quel thread)

enum DiagnosticsIO {

    /// Dossier Documents/Diagnostics (non créé ici).
    static func directoryURL() -> URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        return docs.appendingPathComponent("Diagnostics", isDirectory: true)
    }

    /// Nombre de captures (fichiers .json) présentes.
    static func captureCount() -> Int {
        guard let dir = directoryURL() else { return 0 }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasPrefix("diag-") && $0.hasSuffix(".json") }.count
    }

    /// Supprime toutes les captures. Renvoie le nombre de fichiers supprimés.
    @discardableResult
    static func deleteAll() -> Int {
        guard let dir = directoryURL() else { return 0 }
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        var removed = 0
        for name in names where name.hasPrefix("diag-") {
            let url = dir.appendingPathComponent(name)
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    /// Nom de base « diag-yyyyMMdd-HHmmss ».
    static func baseName(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "diag-" + f.string(from: date)
    }

    static func isoString(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    /// Identifiant matériel (ex. « iPad16,3 ») via utsname.
    static func machineIdentifier() -> String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        var result = ""
        for child in mirror.children {
            guard let value = child.value as? Int8, value != 0 else { continue }
            result.append(Character(UnicodeScalar(UInt8(bitPattern: value))))
        }
        return result.isEmpty ? "inconnu" : result
    }

    static func appInfo() -> DiagnosticApp {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return DiagnosticApp(version: short, build: build)
    }

    static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// Écrit le JPEG (facultatif) et le JSON. Renvoie les URL écrites (JPEG d'abord), ou lève.
    static func write(report: DiagnosticReport, jpeg: Data?, baseName: String) throws -> [URL] {
        guard let dir = directoryURL() else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        if let jpeg = jpeg {
            let imageURL = dir.appendingPathComponent(baseName + ".jpg")
            try jpeg.write(to: imageURL, options: .atomic)
            urls.append(imageURL)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(report)
        let jsonURL = dir.appendingPathComponent(baseName + ".json")
        try data.write(to: jsonURL, options: .atomic)
        urls.append(jsonURL)
        return urls
    }

    /// Image de démonstration (aucune caméra) : fond sombre, boîtes des détections et points des mains.
    static func renderDemoSnapshot(size: NSize, detections: [NexusCore.Detection], hands: [TrackedHand]) -> CGImage? {
        let longSide = max(size.width, size.height)
        guard longSide > 0 else { return nil }
        let factor = min(1.0, 1280.0 / longSide)
        let w = max(1.0, (size.width * factor).rounded())
        let h = max(1.0, (size.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format)
        let image = renderer.image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor(red: 0.03, green: 0.07, blue: 0.12, alpha: 1).cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
            cg.setLineWidth(3)
            cg.setStrokeColor(UIColor(red: 0.36, green: 0.88, blue: 1, alpha: 1).cgColor)
            for d in detections {
                let r = CGRect(x: d.box.x * w, y: d.box.y * h, width: d.box.width * w, height: d.box.height * h)
                cg.stroke(r)
            }
            cg.setFillColor(UIColor(red: 1, green: 0.71, blue: 0.28, alpha: 1).cgColor)
            for hand in hands {
                for point in hand.pose.joints.values {
                    let p = CGRect(x: point.x * w - 4, y: point.y * h - 4, width: 8, height: 8)
                    cg.fillEllipse(in: p)
                }
            }
            let text = "SIMULATION — aucune caméra" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 28),
                .foregroundColor: UIColor(red: 1, green: 0.71, blue: 0.28, alpha: 0.9),
            ]
            text.draw(at: CGPoint(x: 24, y: 24), withAttributes: attributes)
        }
        return image.cgImage
    }

    /// Image droite (orientation EXIF appliquée), réduite à `maxDimension` pixels sur le grand côté.
    static func uprightImage(_ image: UIImage, maxDimension: CGFloat = 2048) -> UIImage? {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let longSide = max(pixelWidth, pixelHeight)
        guard longSide >= 1 else { return nil }
        let factor = min(1, maxDimension / longSide)
        let target = CGSize(width: max(1, (pixelWidth * factor).rounded()),
                            height: max(1, (pixelHeight * factor).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let result = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return result.cgImage == nil ? nil : result
    }
}

// MARK: - Catégories COCO (libellés français)

enum COCOCategory {
    /// Catégorie française d'une classe COCO (ordre YOLOX, 0…79).
    static func frenchName(forClassIndex i: Int) -> String {
        switch i {
        case 0: return "Personne"
        case 1...8: return "Véhicule"
        case 9...13: return "Mobilier urbain"
        case 14...23: return "Animal"
        case 24...28: return "Accessoire"
        case 29...38: return "Sport et loisirs"
        case 39...45: return "Cuisine et vaisselle"
        case 46...55: return "Nourriture"
        case 56...61: return "Mobilier"
        case 62...67: return "Électronique"
        case 68...72: return "Électroménager"
        case 73...79: return "Objet du quotidien"
        default: return "Objet"
        }
    }
}
