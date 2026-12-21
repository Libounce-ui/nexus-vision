//
//  GazeCameraSource.swift
//  Nexus Vision v0.4 — suivi du regard
//
//  Session ARKit « monde + visage » : `ARWorldTrackingConfiguration` avec `userFaceTrackingEnabled`.
//  ARKit filme la scène avec la caméra ARRIÈRE (image `capturedImage`, suivi du monde) et, EN MÊME
//  TEMPS, le visage de l'utilisateur avec la caméra TrueDepth avant (`ARFaceAnchor` : yeux, `lookAtPoint`,
//  clignements). Aucune image de la caméra avant n'est exposée ni conservée : seulement l'ancre du visage.
//
//  En mode Regard, cette source REMPLACE CameraService (une seule session peut tenir la caméra arrière) :
//  chaque image arrière est tournée « droite » (orientation de l'interface), convertie en BGRA (même format
//  que CameraService), réduite (grand côté 1280 par défaut), emballée dans un CMSampleBuffer horodaté avec
//  `frame.timestamp` (même horloge que CACurrentMediaTime) et transmise au MÊME `onFrame` → VisionProcessor.
//
//  Pour chaque image ARKit on calcule aussi une mesure de regard (`GazeMeasurement`) :
//   • rayon du regard dans l'espace monde (origine : milieu des yeux ; direction : axes des yeux + lookAtPoint) ;
//   • intersection avec le plan de l'appareil (cas « je regarde l'ÉCRAN ») en mètres, axes de l'interface ;
//   • point regardé dans la scène (cas « je regarde le monde réel ») : profondeur LiDAR si disponible,
//     sinon raycast ARKit sur plans estimés, sinon distance par défaut (2 m), projeté dans l'image arrière.
//  Rien n'est enregistré.
//
//  v0.5 regard : chaque mesure porte aussi une `GazeObservation` (NexusCore) dans le repère de l'APPAREIL
//  (origine caméra arrière, axes droite / bas de l'interface, z vers l'intérieur de l'écran) : milieu des yeux,
//  rotation de la tête, direction brute du regard dans la tête. La calibration angulaire (GazeAngularModel) corrige
//  cette direction ; en mode scène, la direction corrigée est utilisée pour la profondeur et la projection.
//  Estimation de lumière activée (indice « peu de lumière » du placement guidé).
//

import Foundation
import ARKit
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import QuartzCore
import UIKit
import simd
import NexusCore

// MARK: - Mesure

/// D'où vient la distance du point regardé dans la scène.
enum GazeHitSource: String {
    case depth          // carte de profondeur LiDAR (sceneDepth)
    case raycast        // plan estimé ARKit
    case remembered     // dernière distance mesurée (raycast limité en cadence)
    case defaultDistance
    case none
}

/// Mesure produite pour une image ARKit (file ARKit), sans calibration ni lissage.
struct GazeMeasurement {
    /// Secondes, horloge hôte (= `ARFrame.timestamp`, comparable à CACurrentMediaTime()).
    var timestamp: Double
    var faceDetected: Bool
    /// Fermeture des yeux 0 (ouvert) … 1 (fermé), blendShapes eyeBlinkLeft / eyeBlinkRight.
    var blinkLeft: Double
    var blinkRight: Double
    /// Distance visage ↔ caméra arrière, en mètres.
    var faceDistance: Double?
    var worldTrackingNormal: Bool
    /// Intersection du rayon avec le plan de l'appareil : mètres, axes (droite, bas) de l'interface,
    /// origine = centre optique de la caméra arrière. nil si le rayon ne coupe pas ce plan.
    var screenPlaneRaw: NPoint?
    /// Point regardé dans l'image arrière droite (repère normalisé haut-gauche), non calibré.
    var sceneRaw: NPoint?
    /// Distance (m) du point regardé le long du rayon.
    var sceneDistance: Double?
    var sceneHitSource: GazeHitSource
    /// Taille de l'image droite transmise au pipeline.
    var imageSize: NSize
    /// Orientation d'interface utilisée pour cette mesure.
    var orientation: UIInterfaceOrientation
    // v0.5 regard
    /// Observation dans le repère de l'appareil (nil sans visage ou si la mesure est aberrante).
    var observation: GazeObservation? = nil
    /// Lumière ambiante estimée par ARKit (lumens, caméra arrière ; ~1000 = intérieur éclairé).
    var lightIntensity: Double? = nil
    /// Pixels de l'image transmise couverts par 1° près du centre (focale × tan 1°).
    var pixelsPerDegree: Double? = nil
}

// MARK: - Source

final class GazeCameraSource: NSObject, ARSessionDelegate {

    /// Suivi simultané monde + visage disponible (TrueDepth + puce compatible ; pas sur les iPad 2020).
    static var isSupported: Bool {
        ARWorldTrackingConfiguration.isSupported && ARWorldTrackingConfiguration.supportsUserFaceTracking
    }

    /// Profondeur LiDAR lissée disponible (iPad Pro M4 : oui ; iPhone 12 : non).
    static var supportsDepth: Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth)
    }

    let session = ARSession()
    /// File des rappels ARKit (images, mesures).
    let arQueue = DispatchQueue(label: "nexus.vision.gaze.arkit", qos: .userInitiated)

    // MARK: Rappels

    /// Même contrat que `CameraService.onFrame` : appelé sur `arQueue`, buffer BGRA droit, à ne pas conserver.
    var onFrame: ((CMSampleBuffer) -> Void)? {
        get { withLock { _onFrame } }
        set { withLock { _onFrame = newValue } }
    }

    /// Appelé sur `arQueue` à chaque image ARKit.
    var onMeasurement: ((GazeMeasurement) -> Void)? {
        get { withLock { _onMeasurement } }
        set { withLock { _onMeasurement = newValue } }
    }

    /// Main thread, seulement quand l'état change.
    var onRunningChanged: ((Bool) -> Void)?
    /// Main thread : message d'erreur en français.
    var onError: ((String) -> Void)?

    // MARK: Réglages (lus sur arQueue)

    /// Orientation de l'interface (fixée depuis le main thread). `.unknown` = portrait.
    var interfaceOrientation: UIInterfaceOrientation {
        get { withLock { _orientation } }
        set { withLock { _orientation = newValue } }
    }

    /// Cadence maximale de transmission au pipeline (ARKit tourne à 60 i/s : 30 → une image sur 2).
    var maxForwardRate: Double {
        get { withLock { _maxForwardRate } }
        set { withLock { _maxForwardRate = min(max(newValue, 5), 60) } }
    }

    /// Grand côté de l'image transmise (1280 ≈ 720p ; 1920 = pleine résolution ARKit).
    var outputLongSide: Int {
        get { withLock { _outputLongSide } }
        set { withLock { _outputLongSide = min(max(newValue, 640), 1920) } }
    }

    /// Distance par défaut du point regardé quand rien n'est mesuré (m).
    var defaultDistance: Float = 2.0

    /// v0.5 regard — correction angulaire du regard (calibration écran de l'orientation courante), appliquée
    /// à la direction utilisée en mode scène. nil = direction ARKit brute.
    var directionModel: GazeAngularModel? {
        get { withLock { _directionModel } }
        set { withLock { _directionModel = newValue } }
    }

    // MARK: Diagnostic

    private(set) var depthEnabled = false
    var forwardedCount: Int { withLock { _forwarded } }
    var skippedCount: Int { withLock { _skipped } }
    /// Durée moyenne (glissante) de conversion d'une image, en ms.
    var conversionMilliseconds: Double { withLock { _conversionMs } }

    // MARK: État interne

    private let lock = NSLock()
    private var _onFrame: ((CMSampleBuffer) -> Void)?
    private var _onMeasurement: ((GazeMeasurement) -> Void)?
    private var _orientation: UIInterfaceOrientation = .portrait
    private var _maxForwardRate: Double = 30
    private var _outputLongSide: Int = 1280
    private var _delivering = false
    private var _forwarded = 0
    private var _skipped = 0
    private var _conversionMs = 0.0
    private var _directionModel: GazeAngularModel?

    // arQueue uniquement.
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private var pool: CVPixelBufferPool?
    private var poolSize: (Int, Int) = (0, 0)
    private var lastForwardTime: Double?
    private var reportedRunning = false
    private var lastRaycastTime: Double = 0
    private var rememberedDistance: Float?
    private var axesCache: [Int: (simd_double2, simd_double2)] = [:]

    // Main thread uniquement.
    private var lastNotifiedRunning: Bool?
    private var wantsDepth = false
    private var retriedWithoutDepth = false

    override init() {
        super.init()
        session.delegate = self
        session.delegateQueue = arQueue
    }

    // MARK: - Démarrage / arrêt (main thread)

    /// Lance la session (caméra arrière + visage). `depth` : profondeur LiDAR si disponible.
    func start(depth: Bool = true) {
        guard Self.isSupported else {
            onError?("Cet appareil ne permet pas de suivre le regard en même temps que la caméra arrière.")
            notifyRunning(false)
            return
        }
        wantsDepth = depth
        retriedWithoutDepth = false
        run(depth: depth && Self.supportsDepth)
    }

    private func run(depth: Bool) {
        let config = ARWorldTrackingConfiguration()
        config.userFaceTrackingEnabled = true
        config.isLightEstimationEnabled = true      // v0.5 regard : indice « peu de lumière »
        config.environmentTexturing = .none
        config.planeDetection = []          // les plans « estimés » du raycast n'en ont pas besoin
        if depth {
            config.frameSemantics.insert(.smoothedSceneDepth)
        }
        depthEnabled = depth
        arQueue.async { [weak self] in
            guard let self = self else { return }
            self.lastForwardTime = nil
            self.reportedRunning = false
            self.rememberedDistance = nil
            self.axesCache.removeAll()
        }
        withLock { _delivering = true }
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    /// Arrêt immédiat : plus aucune image ni mesure transmise dès le retour ; caméras coupées.
    func stop() {
        withLock { _delivering = false }
        session.pause()
        notifyRunning(false)
        arQueue.async { [weak self] in
            guard let self = self else { return }
            self.pool = nil
            self.poolSize = (0, 0)
            self.lastForwardTime = nil
            self.reportedRunning = false
            self.rememberedDistance = nil
            self.axesCache.removeAll()
        }
    }

    // MARK: - ARSessionDelegate (arQueue)

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard withLock({ _delivering }) else { return }
        if !reportedRunning {
            reportedRunning = true
            DispatchQueue.main.async { [weak self] in self?.notifyRunning(true) }
        }
        let orientation = normalizedOrientation(interfaceOrientation)
        let size = outputSize(for: frame.camera.imageResolution, orientation: orientation)

        let measurement = measure(frame: frame, orientation: orientation, imageSize: size)
        let measurementHandler = withLock { _onMeasurement }
        measurementHandler?(measurement)

        forwardIfNeeded(frame: frame, orientation: orientation, size: size)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        let message = Self.describe(error)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            // Profondeur + visage refusés ensemble sur cet appareil : on réessaie sans profondeur.
            if self.depthEnabled && !self.retriedWithoutDepth && self.withLock({ self._delivering }) {
                self.retriedWithoutDepth = true
                self.run(depth: false)
                return
            }
            self.withLock { self._delivering = false }
            self.notifyRunning(false)
            self.onError?(message)
        }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        arQueue.async { [weak self] in self?.reportedRunning = false }
        DispatchQueue.main.async { [weak self] in self?.notifyRunning(false) }
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        // Les images reprennent seules ; `reportedRunning` repassera à vrai à la première image.
    }

    // MARK: - Mesure du regard (arQueue)

    private func measure(frame: ARFrame, orientation: UIInterfaceOrientation, imageSize: CGSize) -> GazeMeasurement {
        let camera = frame.camera
        var worldNormal = false
        if case .normal = camera.trackingState { worldNormal = true }

        var m = GazeMeasurement(timestamp: frame.timestamp, faceDetected: false, blinkLeft: 0, blinkRight: 0,
                                faceDistance: nil, worldTrackingNormal: worldNormal, screenPlaneRaw: nil,
                                sceneRaw: nil, sceneDistance: nil, sceneHitSource: .none,
                                imageSize: NSize(width: Double(imageSize.width), height: Double(imageSize.height)),
                                orientation: orientation)

        guard let face = frame.anchors.lazy.compactMap({ $0 as? ARFaceAnchor }).first, face.isTracked else {
            return m
        }
        m.faceDetected = true
        m.blinkLeft = face.blendShapes[.eyeBlinkLeft]?.doubleValue ?? 0
        m.blinkRight = face.blendShapes[.eyeBlinkRight]?.doubleValue ?? 0

        let camT = camera.transform
        let invCam = camT.inverse
        guard let ray = Self.gazeRay(face: face, cameraTransform: camT) else { return m }
        let origin = ray.origin
        var dir = ray.direction

        m.faceDistance = Double(simd_length(origin - gzXYZ(camT.columns.3)))
        if let light = frame.lightEstimate?.ambientIntensity, light.isFinite {
            m.lightIntensity = Double(light)
        }
        let fx = Double(camera.intrinsics.columns.0.x)
        let sensorLong = Double(max(camera.imageResolution.width, camera.imageResolution.height))
        let outLong = Double(max(imageSize.width, imageSize.height))
        if fx > 0, sensorLong > 0 {
            m.pixelsPerDegree = fx * (outLong / sensorLong) * tan(Double.pi / 180)
        }

        // 1) Plan de l'appareil (z = 0 dans le repère caméra). Le visage est DERRIÈRE la caméra arrière (z > 0),
        //    le regard part vers l'avant de la caméra (z décroissant).
        let oc = gzXYZ(invCam * simd_float4(origin, 1))
        let dc = gzXYZ(invCam * simd_float4(dir, 0))
        let axes = screenAxes(camera: camera, orientation: orientation, viewport: imageSize)
        if dc.z < -1e-4 {
            let t = -oc.z / dc.z
            if t > 0, let axes = axes {
                let p = oc + t * dc
                let x = Double(p.x), y = Double(p.y)
                m.screenPlaneRaw = NPoint(x: x * axes.0.x + y * axes.1.x, y: x * axes.0.y + y * axes.1.y)
            }
        }

        // v0.5 regard — observation dans le repère de l'appareil D = (droite, bas, vers l'écran) :
        //   D = A · c, A = [[ax.x, ay.x, 0], [ax.y, ay.y, 0], [0, 0, −1]] (rotation propre : l'image a y vers le bas).
        if let axes = axes {
            let ax = axes.0, ay = axes.1
            func toDevice(_ c: simd_float3) -> GazeVec3 {
                let x = Double(c.x), y = Double(c.y)
                return GazeVec3(x * ax.x + y * ay.x, x * ax.y + y * ay.y, -Double(c.z))
            }
            let faceInCamera = invCam * face.transform
            let head = GazeMat3(columns: toDevice(gzXYZ(faceInCamera.columns.0)),
                                toDevice(gzXYZ(faceInCamera.columns.1)),
                                toDevice(gzXYZ(faceInCamera.columns.2)))
            let dirFace = gzXYZ(face.transform.inverse * simd_float4(dir, 0))
            let observation = GazeObservation(timestamp: frame.timestamp, eye: toDevice(oc), headRotation: head,
                                              rawDirectionHead: GazeVec3(Double(dirFace.x), Double(dirFace.y),
                                                                         Double(dirFace.z)),
                                              blink: max(m.blinkLeft, m.blinkRight))
            m.observation = observation
            // Mode scène : direction corrigée par la calibration (D → caméra = Aᵀ, puis caméra → monde).
            if let model = directionModel, let o = observation {
                let d = o.head.apply(model.correctedDirection(o))
                let cam = simd_float3(Float(ax.x * d.x + ax.y * d.y), Float(ay.x * d.x + ay.y * d.y), Float(-d.z))
                let world = gzXYZ(camT * simd_float4(cam, 0))
                let len = simd_length(world)
                if len > 1e-5, len.isFinite { dir = world / len }
            }
        }

        // 2) Point regardé dans la scène.
        var distance: Float?
        var source = GazeHitSource.none
        if let depth = frame.smoothedSceneDepth ?? frame.sceneDepth,
           let d = Self.marchDepth(depth.depthMap, camera: camera, invCam: invCam, origin: origin, dir: dir) {
            distance = d
            source = .depth
        }
        if distance == nil {
            // Raycast limité à ~10 /s ; entre deux, on garde la dernière distance.
            if frame.timestamp - lastRaycastTime >= 0.1 {
                lastRaycastTime = frame.timestamp
                let query = ARRaycastQuery(origin: origin, direction: dir, allowing: .estimatedPlane, alignment: .any)
                if let hit = session.raycast(query).first {
                    let d = simd_length(gzXYZ(hit.worldTransform.columns.3) - origin)
                    if d.isFinite && d > 0.15 {
                        distance = d
                        source = .raycast
                    }
                }
            }
            if distance == nil, let r = rememberedDistance {
                distance = r
                source = .remembered
            }
        }
        if let d = distance, source != .remembered {
            rememberedDistance = d
        }
        let finalDistance = distance ?? defaultDistance
        if distance == nil { source = .defaultDistance }

        let target = origin + finalDistance * dir
        let tc = gzXYZ(invCam * simd_float4(target, 1))
        if tc.z < -0.05 {   // devant la caméra arrière
            let p = camera.projectPoint(target, orientation: orientation, viewportSize: imageSize)
            let nx = Double(p.x / imageSize.width), ny = Double(p.y / imageSize.height)
            if nx.isFinite && ny.isFinite {
                m.sceneRaw = NPoint(x: nx, y: ny)
                m.sceneDistance = Double(finalDistance)
                m.sceneHitSource = source
            }
        }
        return m
    }

    /// Rayon du regard en coordonnées monde : origine au milieu des yeux ; direction = moyenne des axes +Z des
    /// deux yeux et du vecteur yeux → `lookAtPoint` (repère du visage), orientée vers l'avant de la caméra arrière.
    static func gazeRay(face: ARFaceAnchor, cameraTransform camT: simd_float4x4)
        -> (origin: simd_float3, direction: simd_float3)? {
        let faceT = face.transform
        let leftW = faceT * face.leftEyeTransform
        let rightW = faceT * face.rightEyeTransform
        let origin = (gzXYZ(leftW.columns.3) + gzXYZ(rightW.columns.3)) * 0.5

        let eyeMidFace = (gzXYZ(face.leftEyeTransform.columns.3) + gzXYZ(face.rightEyeTransform.columns.3)) * 0.5
        let lookFace = face.lookAtPoint - eyeMidFace
        var lookW = gzXYZ(faceT * simd_float4(lookFace, 0))
        var eyesZ = gzXYZ(leftW.columns.2) + gzXYZ(rightW.columns.2)

        let lookLen = simd_length(lookW), eyesLen = simd_length(eyesZ)
        var dir: simd_float3
        if lookLen > 1e-5 && eyesLen > 1e-5 {
            lookW /= lookLen
            eyesZ /= eyesLen
            if simd_dot(eyesZ, lookW) < 0 { eyesZ = -eyesZ }
            dir = eyesZ + lookW
        } else if eyesLen > 1e-5 {
            dir = eyesZ / eyesLen
        } else if lookLen > 1e-5 {
            dir = lookW / lookLen
        } else {
            return nil
        }
        let len = simd_length(dir)
        guard len > 1e-5, len.isFinite, origin.x.isFinite, origin.y.isFinite, origin.z.isFinite else { return nil }
        dir /= len
        // L'utilisateur est derrière l'appareil et regarde vers l'avant de la caméra arrière (−Z caméra).
        let cameraForward = -gzXYZ(camT.columns.2)
        if simd_dot(dir, cameraForward) < 0 { dir = -dir }
        return (origin, dir)
    }

    /// Axes (droite, bas) de l'image droite exprimés depuis les axes x, y de la caméra, déduits de
    /// `projectPoint` (cohérent avec la rotation appliquée aux images). Mis en cache par orientation.
    private func screenAxes(camera: ARCamera, orientation: UIInterfaceOrientation, viewport: CGSize)
        -> (simd_double2, simd_double2)? {
        if let cached = axesCache[orientation.rawValue] { return cached }
        let camT = camera.transform
        func world(_ v: simd_float3) -> simd_float3 { gzXYZ(camT * simd_float4(v, 1)) }
        let p0 = camera.projectPoint(world(simd_float3(0, 0, -1)), orientation: orientation, viewportSize: viewport)
        let px = camera.projectPoint(world(simd_float3(0.05, 0, -1)), orientation: orientation, viewportSize: viewport)
        let py = camera.projectPoint(world(simd_float3(0, 0.05, -1)), orientation: orientation, viewportSize: viewport)
        func axis(_ a: CGPoint) -> simd_double2? {
            let v = simd_double2(Double(a.x - p0.x), Double(a.y - p0.y))
            let l = simd_length(v)
            guard l > 1e-6, l.isFinite else { return nil }
            let n = v / l
            return simd_double2(n.x.rounded(), n.y.rounded())
        }
        guard let ax = axis(px), let ay = axis(py) else { return nil }
        axesCache[orientation.rawValue] = (ax, ay)
        return (ax, ay)
    }

    /// Marche le long du rayon dans la carte de profondeur (repère capteur, 256×192 Float32) :
    /// premier pas où le point passe derrière la surface mesurée, interpolé. nil si rien de fiable.
    static func marchDepth(_ map: CVPixelBuffer, camera: ARCamera, invCam: simd_float4x4,
                           origin: simd_float3, dir: simd_float3) -> Float? {
        guard CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32 else { return nil }
        guard CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let width = CVPixelBufferGetWidth(map)
        let height = CVPixelBufferGetHeight(map)
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        guard width > 0, height > 0 else { return nil }
        let viewport = CGSize(width: width, height: height)

        var previous: (d: Float, diff: Float)?
        var d: Float = 0.25
        while d <= 8 {
            let p = origin + d * dir
            let depthAlongCamera = -gzXYZ(invCam * simd_float4(p, 1)).z
            if depthAlongCamera > 0.05 {
                // Image capteur = orientation .landscapeRight.
                let uv = camera.projectPoint(p, orientation: .landscapeRight, viewportSize: viewport)
                // Bornes vérifiées AVANT la conversion en Int (une valeur énorme ferait planter `Int(_:)`).
                if uv.x.isFinite, uv.y.isFinite, uv.x >= 0, uv.y >= 0,
                   uv.x < CGFloat(width), uv.y < CGFloat(height) {
                    let u = Int(uv.x), v = Int(uv.y)
                    do {
                        let row = base.advanced(by: v * rowBytes).assumingMemoryBound(to: Float32.self)
                        let surface = row[u]
                        if surface.isFinite, surface > 0.05 {
                            let diff = depthAlongCamera - surface
                            if diff >= 0 {
                                if let prev = previous, prev.diff < 0 {
                                    let f = prev.diff / (prev.diff - diff)
                                    return prev.d + f * (d - prev.d)
                                }
                                return d
                            }
                            previous = (d, diff)
                        }
                    }
                }
            }
            d *= 1.12
        }
        return nil
    }

    // MARK: - Transmission des images (arQueue)

    private func forwardIfNeeded(frame: ARFrame, orientation: UIInterfaceOrientation, size: CGSize) {
        guard let handler = withLock({ _onFrame }) else { return }
        let t = frame.timestamp
        let rate = withLock { _maxForwardRate }
        // Abandon d'images : au plus `rate` i/s (une image sur 2 à 60 i/s) ; VisionProcessor ignore en plus
        // les images qui arrivent pendant un traitement (comme avec CameraService).
        if let last = lastForwardTime, t - last >= 0, t - last < (1.0 / rate) * 0.9 {
            withLock { _skipped += 1 }
            return
        }
        lastForwardTime = t

        let start = CACurrentMediaTime()
        guard let buffer = renderUpright(frame.capturedImage, orientation: orientation, size: size),
              let sample = Self.makeSampleBuffer(buffer, timestamp: t) else {
            withLock { _skipped += 1 }
            return
        }
        let ms = (CACurrentMediaTime() - start) * 1000
        withLock {
            _forwarded += 1
            _conversionMs = _conversionMs == 0 ? ms : _conversionMs * 0.9 + ms * 0.1
        }
        handler(sample)
    }

    /// Image capteur (YUV 420 biplanaire, orientation .landscapeRight) → BGRA droite, réduite à `size`.
    private func renderUpright(_ captured: CVPixelBuffer, orientation: UIInterfaceOrientation,
                               size: CGSize) -> CVPixelBuffer? {
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0, let pool = pixelBufferPool(width: w, height: h) else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let output = out else { return nil }

        var image = CIImage(cvPixelBuffer: captured).oriented(Self.imageOrientation(for: orientation))
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        image = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        image = image.transformed(by: CGAffineTransform(scaleX: size.width / extent.width,
                                                        y: size.height / extent.height))
        ciContext.render(image, to: output, bounds: CGRect(origin: .zero, size: size), colorSpace: colorSpace)
        return output
    }

    private func pixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pool = pool, poolSize == (width, height) { return pool }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let poolAttributes: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 4]
        var created: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary,
                                      attributes as CFDictionary, &created) == kCVReturnSuccess,
              let made = created else { return nil }
        pool = made
        poolSize = (width, height)
        return made
    }

    static func makeSampleBuffer(_ buffer: CVPixelBuffer, timestamp: Double) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                           formatDescriptionOut: &format) == noErr,
              let description = format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(seconds: timestamp, preferredTimescale: 1_000_000_000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                       formatDescription: description, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    // MARK: - Géométrie d'image

    /// L'image capteur ARKit est en orientation `.landscapeRight` ; rotation pour la rendre droite.
    static func imageOrientation(for orientation: UIInterfaceOrientation) -> CGImagePropertyOrientation {
        switch orientation {
        case .landscapeRight: return .up
        case .landscapeLeft: return .down
        case .portraitUpsideDown: return .left
        default: return .right   // portrait
        }
    }

    private func normalizedOrientation(_ o: UIInterfaceOrientation) -> UIInterfaceOrientation {
        o == .unknown ? .portrait : o
    }

    /// Taille de l'image droite transmise : résolution ARKit tournée, grand côté ≤ `outputLongSide`, dimensions paires.
    private func outputSize(for resolution: CGSize, orientation: UIInterfaceOrientation) -> CGSize {
        let landscape = orientation == .landscapeLeft || orientation == .landscapeRight
        let srcW = landscape ? resolution.width : resolution.height
        let srcH = landscape ? resolution.height : resolution.width
        let long = max(srcW, srcH)
        guard long > 0 else { return CGSize(width: 960, height: 1280) }
        let scale = min(1, CGFloat(withLock { _outputLongSide }) / long)
        func even(_ v: CGFloat) -> CGFloat { max(2, (v * scale / 2).rounded() * 2) }
        return CGSize(width: even(srcW), height: even(srcH))
    }

    // MARK: - Utilitaires

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Main thread.
    private func notifyRunning(_ running: Bool) {
        guard lastNotifiedRunning != running else { return }
        lastNotifiedRunning = running
        onRunningChanged?(running)
    }

    static func describe(_ error: Error) -> String {
        if let ar = error as? ARError {
            switch ar.code {
            case .cameraUnauthorized:
                return "Accès à la caméra refusé : autorisez-le dans Réglages pour suivre le regard."
            case .unsupportedConfiguration:
                return "Le suivi du regard n'est pas pris en charge sur cet appareil."
            case .sensorUnavailable, .sensorFailed:
                return "Capteur indisponible (caméra avant ou arrière). Réessayez."
            default:
                break
            }
        }
        return "Suivi du regard interrompu : \(error.localizedDescription)"
    }
}

/// Partie xyz d'un vecteur homogène (nom unique pour éviter tout conflit d'extension).
@inline(__always)
func gzXYZ(_ v: simd_float4) -> simd_float3 {
    simd_float3(v.x, v.y, v.z)
}
