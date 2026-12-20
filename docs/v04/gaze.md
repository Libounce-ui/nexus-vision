# v0.4 — Lot « gaze » : suivi du regard (expérimental)

Statut : **prototype écrit, non compilé localement (pas de Mac), non essayé sur appareil.** Les tests NexusCore
(`GazeTests`) tournent dans la CI (`swift test`). Toute précision indiquée ici est une **hypothèse à mesurer**.

Demande : « capter mes yeux et la caméra devant en même temps, pour voir ce que l'on regarde précisément, même loin ».
Cible future : lunettes. Aujourd'hui : iPad Pro M4 11" tenu devant soi (et iPhone 12).

## 1. Faisabilité sur iOS

- **Oui, c'est possible** avec ARKit : `ARWorldTrackingConfiguration` + `userFaceTrackingEnabled = true`, si
  `ARWorldTrackingConfiguration.supportsUserFaceTracking` (caméra TrueDepth avant + puce A12 ou plus ; Apple précise
  que les iPad de 2020 ne le permettent pas). ARKit filme la scène avec la caméra **arrière** (`ARFrame.capturedImage`)
  et suit **en même temps** le visage de l'utilisateur avec la caméra **avant** : `ARFaceAnchor` dans l'espace monde
  (`transform`, `leftEyeTransform`, `rightEyeTransform`, `lookAtPoint`, `blendShapes`). Doc Apple : « Combining user
  face-tracking and world tracking » (l'ancre du visage est située **derrière** la caméra arrière, là où est l'utilisateur).
- On n'obtient **aucune image** de la caméra avant dans ce mode (seulement l'ancre) — c'est aussi mieux pour la vie privée.
- Profondeur LiDAR (`.smoothedSceneDepth`, iPad Pro M4) en même temps que le visage : réponse de forum Apple positive,
  **pas de garantie officielle**. Le code l'active si `supportsFrameSemantics(.smoothedSceneDepth)` et, si la session
  échoue, la relance automatiquement **sans** profondeur (raycast sur plans estimés, puis 2 m par défaut).
- `supportsUserFaceTracking` sur iPad Pro M4 : attendu vrai, **à vérifier** (réglages → l'interrupteur est grisé sinon).
- Une seule session peut tenir la caméra arrière : en mode Regard, **ARKit remplace CameraService** (AVFoundation est
  arrêté), et les images ARKit sont réinjectées dans le même pipeline.

## 2. Géométrie : deux cas

1. **`.screen` — je regarde l'ÉCRAN** (cas normal avec l'iPad tenu devant soi). Le rayon part du milieu des yeux et
   coupe le plan de l'appareil (plan z = 0 du repère caméra arrière, l'écran lui est parallèle à ~5 mm près). On obtient
   un point en mètres (axes droite/bas de l'interface, origine = caméra arrière). Une **calibration 5 points** (affine
   2D, moindres carrés) relie ce point au point de l'écran (repère normalisé de la vue), puis `AspectFillMapper` donne
   le point dans l'image analysée → objet regardé dans l'aperçu. Sans calibration : estimation physique grossière
   (caméra supposée au milieu du bord supérieur, taille d'écran déduite de la densité : 264 ppp iPad, 460 ppp iPhone 12).
2. **`.scene` — je regarde le monde réel** par-dessus / à côté de l'appareil (préfiguration lunettes). Le rayon part des
   yeux, **traverse l'appareil** et atteint la scène derrière lui. Distance du point regardé : marche le long du rayon
   dans la carte de profondeur LiDAR (premier passage derrière la surface, interpolé) → sinon `ARRaycastQuery`
   (origine = yeux, direction = regard, `.estimatedPlane`, ≤ 10 /s, dernière distance mémorisée) → sinon 2 m. Le point
   3D est projeté dans l'image arrière avec `ARCamera.projectPoint(_:orientation:viewportSize:)`. Correction guidée :
   « fixez un objet net au-delà de l'appareil 2,5 s, puis touchez-le à l'écran » × 3 (translation si 1–2 paires,
   affine dès 3).

Direction du regard (app, simd) : moyenne normalisée des axes +Z des deux yeux (repère monde) et du vecteur
milieu-des-yeux → `lookAtPoint` (repère du visage, transformé par l'ancre), orientée vers l'avant de la caméra arrière
(garde-fou contre une convention de signe inattendue). La calibration affine absorbe aussi un éventuel miroir d'axe.

## 3. Fichiers

| Fichier | Rôle |
|---|---|
| `NexusCore/Sources/NexusCore/Gaze.swift` | logique pure : affine, calibration 5 points, fixation, cible regardée, sélection, clignement, confiance |
| `NexusCore/Tests/NexusCoreTests/GazeTests.swift` | 24 tests |
| `NexusVision/Perception/GazeCameraSource.swift` | session ARKit, mesure du regard (rayon, plan, scène), conversion des images → `onFrame` |
| `NexusVision/App/GazeService.swift` | `@MainActor final class GazeService: ObservableObject` |
| `NexusVision/UI/GazeViews.swift` | aperçu ARKit, point de regard, surlignage, témoin, calibration, consentement, bouton, section réglages |

`CameraService.swift` **n'a pas été modifié** (pas nécessaire : on réutilise son `onFrame` tel quel).

## 4. Intégration au pipeline caméra

- `CameraService` livre du **BGRA** droit (connexion tournée) ; `VisionProcessor.process` lit
  `CMSampleBufferGetImageBuffer` + PTS et passe `orientation: .up` à Vision ; détecteur / SigLIP / SAM partent d'un
  `CIImage(cvPixelBuffer:)`. ARKit donne du **YUV 420 biplanaire full range** en orientation capteur `.landscapeRight`.
- Conversion (dans `GazeCameraSource`, file ARKit) : `CIImage(cvPixelBuffer:).oriented(o)` avec
  `.landscapeRight → .up`, `.landscapeLeft → .down`, `.portrait → .right`, `.portraitUpsideDown → .left`, mise à
  l'échelle (grand côté 1280 par défaut, 1920 en haute résolution), rendu `CIContext` dans un `CVPixelBufferPool`
  **BGRA** (IOSurface, Metal), puis `CMVideoFormatDescriptionCreateForImageBuffer` +
  `CMSampleBufferCreateReadyWithImageBuffer`, PTS = `frame.timestamp` (même horloge que `CACurrentMediaTime`).
  Résultat : **même format et même orientation que CameraService** → mains, objets, SigLIP, contour sans changement.
  Image 4:3 (ex. 960×1280 en portrait) au lieu de 16:9 : `onImageSize` met à jour `mapperImageSize`, et `ARSCNView`
  affiche l'aperçu en aspect-fill, donc les superpositions restent alignées.
- Débit : ARKit ~60 i/s → au plus 30 i/s transmises (une sur deux, `maxForwardRate`), puis VisionProcessor ignore
  les images qui arrivent pendant un traitement (comme avec `alwaysDiscardsLateVideoFrames`). On ne retient jamais
  d'`ARFrame` : seul le tampon BGRA copié part dans le pipeline.
- Aperçu : `GazePreviewView` (`ARSCNView` sur la session du service, 30 i/s, scène vide).

## 5. API publique

### NexusCore (`Gaze.swift`, Foundation seulement)
```swift
public enum GazeState: String, Sendable, Codable, CaseIterable { case off, starting, unsupported, noFace, eyesClosed, tracking, limited
    public var frenchLabel: String; public var hasGaze: Bool }
public enum GazeTargetMode: String, Sendable, Codable, CaseIterable { case screen, scene; public var frenchLabel: String }
public struct AffineMap2D: Codable, Equatable, Sendable {      // u = a x + b y + c ; v = d x + e y + f
    public static let identity: AffineMap2D
    public static func scaleTranslate(sx:sy:tx:ty:) -> AffineMap2D
    public func apply(_ p: NPoint) -> NPoint; public var determinant: Double; public var isFinite: Bool
    public func translated(dx:dy:) -> AffineMap2D }
public struct GazeSample: Codable, Equatable, Sendable { public var raw: NPoint; public var target: NPoint }
public enum GazeCalibrator {
    public struct Fit { public var map: AffineMap2D; public var rms: Double; public var isFullAffine: Bool }
    /// ≥ 3 paires non alignées : affine ; sinon base + translation moyenne ; aucune : nil.
    public static func fit(_ samples: [GazeSample], base: AffineMap2D = .identity) -> Fit?
    public static func rms(_ map: AffineMap2D, _ samples: [GazeSample]) -> Double }
public struct GazeCalibration: Codable, Equatable, Sendable { map, rms, sampleCount, isFullAffine, createdAt, version; qualityLabel }
public enum GazeCalibrationEvent { case none, nextTarget(Int), finished }
public struct GazeCalibrationSession {      // 5 cibles (centre + 4 coins), 0,35 s ignorées puis médiane sur 0,8 s, abandon à 3 s
    public static let defaultTargets: [NPoint]
    public mutating func offer(raw: NPoint?, at t: Double) -> GazeCalibrationEvent
    public var currentTarget: NPoint?; public var progress: Double; public func targetProgress(at:) -> Double
    public func result(base: AffineMap2D, createdAt: Double) -> GazeCalibration?   // nil si < 3 cibles acquises
    public static func median(_ points: [NPoint]) -> NPoint }
public struct FixationDetector {            // I-DT glissant : dispersion (Δx+Δy) < 0,06 pendant ≥ 0,3 s
    public mutating func add(_ p: NPoint, at t: Double) -> GazeFixation?; public var current: GazeFixation?; reset() }
public struct GazeCandidate { public var id: Int; public var box: NRect }
public struct GazeTargeter {                // marge d'entrée 0,03, marge collante 0,07, changement après 0,2 s, perte après 0,4 s
    public mutating func update(point: NPoint?, candidates: [GazeCandidate], at t: Double) -> Int?
    public static func candidate(at:in:margin:radius:) -> GazeCandidate? }
public enum GazeSelectionMode { case dwell /* regarder 1 s */, lookAndConfirm /* regarder 0,4 s + pincer / cligner */ }
public struct DwellSelector {               // jamais de re-sélection du même objet tant que le regard ne l'a pas quitté
    public mutating func update(target: Int?, at t: Double, paused: Bool = false) -> GazeSelectionEvent
    public mutating func confirm(at t: Double) -> GazeSelectionEvent
    public func progress(at:) -> Double; public func isArmed(at:) -> Bool; clearLastSelection(); reset() }
public struct BlinkDetector {               // deux yeux fermés 0,4–1,5 s = clignement volontaire (un clin d'œil ne compte pas)
    public mutating func update(left: Double, right: Double, at t: Double) -> Bool; public var isClosed: Bool }
public enum GazeConfidence { estimate(faceDistance:blink:calibrationRMS:worldTrackingNormal:) -> Double
                             lateralError(distance:degrees:) -> Double }
```

### App
```swift
// Perception/GazeCameraSource.swift
struct GazeMeasurement { timestamp, faceDetected, blinkLeft, blinkRight, faceDistance, worldTrackingNormal,
                         screenPlaneRaw: NPoint? /* m */, sceneRaw: NPoint? /* image normalisée */, sceneDistance,
                         sceneHitSource: GazeHitSource, imageSize: NSize, orientation }
final class GazeCameraSource: NSObject, ARSessionDelegate {
    static var isSupported: Bool; static var supportsDepth: Bool
    let session: ARSession
    var onFrame: ((CMSampleBuffer) -> Void)?          // MÊME contrat que CameraService.onFrame
    var onMeasurement: ((GazeMeasurement) -> Void)?   // file ARKit
    var onRunningChanged: ((Bool) -> Void)?; var onError: ((String) -> Void)?   // main
    var interfaceOrientation: UIInterfaceOrientation; var maxForwardRate: Double /* 30 */; var outputLongSide: Int /* 1280 */
    func start(depth: Bool = true); func stop()
    var forwardedCount: Int; var skippedCount: Int; var conversionMilliseconds: Double; var depthEnabled: Bool }

// App/GazeService.swift
@MainActor final class GazeService: ObservableObject {
    @Published private(set) var isActive, isRunning: Bool; state: GazeState
    @Published private(set) var gazePoint: NPoint?          // repère image normalisé, lissé (filtre 1 €)
    @Published private(set) var confidence: Double; isFixating: Bool
    @Published private(set) var fixationTarget: Int?; fixationBox: NRect?; fixationProgress: Double
    @Published private(set) var needsCalibration: Bool; calibrationQuality: String?
    @Published private(set) var calibrationStep: GazeCalibrationStep?; sceneCorrection: GazeSceneCorrectionStep?
    @Published private(set) var imageSize: NSize; depthStatus: String; errorMessage: String?; hasConsent: Bool
    @Published var notice: String?; mode: GazeTargetMode; selectionMode: GazeSelectionMode; showGazePoint: Bool
    let source: GazeCameraSource
    var onSelect: ((NPoint, Int) -> Void)?; var onRunningChanged: ((Bool) -> Void)?
    static var isSupported: Bool
    func giveConsent(); func revokeConsent()
    @discardableResult func start() -> Bool; func stop()
    func updateObjects(_ objects: [SceneObject]); func viewportChanged(_ size: CGSize)
    @discardableResult func confirmSelection() -> Bool; func selectionCleared()
    func calibrate(); func cancelCalibration(); func resetCalibration()
    func registerSceneTouch(viewPoint: CGPoint); func finishSceneCorrection() }
```
Persistance (UserDefaults, paramètres seulement) : `nexus.gaze.consent.v1`, `nexus.gaze.calibrations.v1`
(dictionnaire `screen.<orientation>` / `scene` → `GazeCalibration` JSON, 6 nombres + écart), `nexus.gaze.mode`,
`nexus.gaze.selectionMode`, `nexus.gaze.showPoint`.

## 6. Branchements (à intégrer — fichiers non possédés par ce lot)

### 6.1 `NexusVision/App/AppModel.swift`

**Propriétés** (près de `let camera: CameraService`) :
```swift
    /// v0.4 — suivi du regard (ARKit monde + visage). Remplace CameraService quand il est actif.
    let gaze = GazeService()
    /// Vrai pendant le mode Regard (l'interface bascule l'aperçu ARKit et la superposition).
    @Published private(set) var gazeActive = false
    /// Feuille de consentement du suivi du regard.
    @Published var showGazeConsent = false
```

**init**, juste après `vision.onImageSize = Self.makeImageSizeHandler(owner: self)` :
```swift
        // v0.4 : ARKit réinjecte ses images dans le MÊME gestionnaire (FrameGate + VisionProcessor).
        gaze.source.onFrame = camera.onFrame
        gaze.onSelect = { [weak self] point, _ in
            self?.selectAt(normalized: point)
        }
        gaze.onRunningChanged = { [weak self] running in
            self?.gazeRunningChanged(running)
        }
```
(`gaze.onSelect` / `onRunningChanged` sont appelés sur le main thread par un service `@MainActor` : pas besoin de
`assumeIsolated`. Si le compilateur le demande, entourer de `MainActor.assumeIsolated { … }` comme les autres rappels.)

**Méthodes** (nouvelle section, par ex. après `switchCamera()`) :
```swift
    // MARK: - v0.4 Suivi du regard

    /// Bouton « œil » : active / arrête le mode Regard. Consentement au premier lancement.
    func toggleGazeMode() {
        if gaze.isActive {
            stopGazeMode()
            return
        }
        guard GazeService.isSupported else {
            appendLine(.system, "Suivi du regard impossible sur cet appareil (caméra TrueDepth et suivi simultané requis).")
            return
        }
        guard !isDemo, !isPhotoMode, phase == .running, isCapturing else {
            appendLine(.system, "Lancez d'abord la caméra pour suivre le regard.")
            return
        }
        guard gaze.hasConsent else {
            showGazeConsent = true
            return
        }
        startGazeMode()
    }

    /// Consentement accepté dans GazeConsentSheet.
    func acceptGazeConsent() {
        gaze.giveConsent()
        showGazeConsent = false
        startGazeMode()
    }

    /// Retire l'autorisation (réglages) : arrêt du mode Regard, calibrations effacées.
    func revokeGazeConsent() {
        stopGazeMode()
        gaze.revokeConsent()
    }

    private func startGazeMode() {
        guard !gaze.isActive, phase == .running, isCapturing else { return }
        // Une seule session peut tenir la caméra arrière : AVFoundation s'arrête, ARKit prend le relais.
        camera.stop()
        if cameraPosition == .front {
            if isConfigured { camera.switchCamera() }
            cameraPosition = .back
        }
        resetPerception()
        applyHandView()                                    // caméra arrière → vue égocentrique
        gaze.source.onFrame = camera.onFrame
        gaze.source.outputLongSide = highResolution ? 1920 : 1280
        if gaze.start() {
            gazeActive = true
            appendLine(.system, "Suivi du regard activé : caméra avant (votre visage) + caméra arrière, tout reste sur l'appareil.")
        } else {
            camera.start()
            if let message = gaze.errorMessage { appendLine(.system, message) }
        }
    }

    private func stopGazeMode() {
        guard gaze.isActive || gazeActive else { return }
        gaze.stop()
        gazeActive = false
        resetPerception()
        if phase == .running && isCapturing {
            camera.start()
        }
        appendLine(.system, "Suivi du regard arrêté.")
    }

    private func gazeRunningChanged(_ running: Bool) {
        cameraRunningChanged(running)
        // Échec ARKit (erreur, refus) pendant la capture : retour automatique à la caméra classique.
        if !running && !gaze.isActive && gazeActive {
            gazeActive = false
            if phase == .running && isCapturing {
                resetPerception()
                camera.start()
                if let message = gaze.errorMessage { appendLine(.system, message) }
            }
        }
    }
```

**`haltCapture()`** : juste après `camera.stop()` (donc après `isCapturing = false`) :
```swift
        gaze.stop()
        gazeActive = false
```

**`publishScene()`** : remplacer `if sceneObjects != objects { sceneObjects = objects }` par :
```swift
        if sceneObjects != objects {
            sceneObjects = objects
            gaze.updateObjects(objects)
        }
```

**`switchCamera()`** : en tête, après les gardes démo/photo :
```swift
        guard !gazeActive else {
            appendLine(.system, "Mode Regard : la caméra arrière est utilisée. Arrêtez le suivi du regard pour changer de caméra.")
            return
        }
```

**`handleHandEvent(_:now:)`**, cas `.pinchBegan` : remplacer le corps par :
```swift
        case .pinchBegan(let handID, let at):
            lightHaptic.impactOccurred(intensity: 0.7)
            firedPinchHands.insert(handID)
            // v0.4 : en mode « regarder + pincer », le pincement confirme l'objet regardé.
            if gazeActive && gaze.selectionMode == .lookAndConfirm && gaze.confirmSelection() {
                break
            }
            if pinchToSelect {
                handlePinch(handID: handID, at: at, now: t)
            }
```

**`clearSelection()`** : ajouter `gaze.selectionCleared()` (le même objet pourra être re-sélectionné du regard).

**`highResolution` didSet** (optionnel) : `gaze.source.outputLongSide = highResolution ? 1920 : 1280`.

### 6.2 `NexusVision/UI/ContentView.swift` (MainHUDView)

`backdrop` : insérer avant le `else` final :
```swift
        } else if model.gazeActive {
            // Mode Regard : l'aperçu vient de la session ARKit (caméra arrière).
            GazePreviewView(session: model.gaze.source.session)
```

`cameraLayer(safeInsets:)` : dans le `if model.phase == .running { … }`, après `ObjectLabelsLayer(…)` :
```swift
                    if model.gazeActive {
                        GazeOverlayView(gaze: model.gaze)
                    }
```

`body`, dans le `ZStack` principal, après `toastLayer` (au-dessus de tout, plein écran) :
```swift
                if model.gazeActive {
                    GazeCalibrationView(gaze: model.gaze)
                }
```

`floatingStatus` : ajouter en tête (témoin obligatoire tant que la caméra avant est utilisée) :
```swift
        if model.gazeActive {
            GazeStatusBadge(gaze: model.gaze,
                            onStop: { model.toggleGazeMode() },
                            onCalibrate: { model.gaze.calibrate() })
        }
```

Feuille de consentement (à côté des autres `.sheet` de MainHUDView) :
```swift
        .sheet(isPresented: $model.showGazeConsent) {
            GazeConsentSheet(onAccept: { model.acceptGazeConsent() },
                             onDecline: { model.showGazeConsent = false })
        }
```

### 6.3 `NexusVision/UI/HUDChrome.swift` (ControlDock.mainDock)
Après le bouton de bascule de caméra (`if !noCamera { … }`) :
```swift
            if !noCamera && GazeService.isSupported {
                DockButton(systemName: model.gazeActive ? "eye.fill" : "eye",
                           label: model.gazeActive ? "Arrêter le suivi du regard" : "Suivi du regard (expérimental)",
                           color: model.gazeActive ? Theme.violet : Theme.text) {
                    model.toggleGazeMode()
                }
            }
```
(`GazeToggleButton(gaze:action:)` existe aussi pour un bouton rond en verre hors du dock.)

### 6.4 `NexusVision/UI/SettingsView.swift`
Dans le `Form`, après `cameraSection` :
```swift
                GazeSettingsSection(
                    gaze: model.gaze,
                    onToggle: {
                        if model.gaze.isActive || model.gaze.hasConsent {
                            model.toggleGazeMode()
                        } else {
                            // La feuille de consentement est portée par l'écran principal : on ferme d'abord.
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { model.toggleGazeMode() }
                        }
                    },
                    onCalibrate: {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { model.gaze.calibrate() }
                    },
                    onRevoke: { model.revokeGazeConsent() })
```

### 6.5 `project.yml` → Info.plist
Remplacer `NSCameraUsageDescription` par :
```yaml
        NSCameraUsageDescription: "Nexus Vision analyse l'image de la caméra directement sur l'appareil pour suivre vos mains et l'objet que vous sélectionnez. Si vous activez le suivi du regard (expérimental), la caméra avant observe aussi votre visage, uniquement pour estimer où vous regardez. Rien n'est envoyé, et rien n'est enregistré sauf si vous demandez une capture de diagnostic."
```
Aucune autre clé : ARKit utilise l'autorisation caméra ; pas de `UIRequiredDeviceCapabilities: arkit` (l'app doit
rester installable sans suivi du regard). ARKit, SceneKit, CoreImage et CoreMedia sont liés automatiquement (`import`).

### 6.6 Diagnostic (optionnel)
Ajouter au JSON : `gaze: { active, mode, state, confidence, needsCalibration, calibrationQuality, depthStatus,
forwarded: gaze.source.forwardedCount, skipped: gaze.source.skippedCount, conversionMs: gaze.source.conversionMilliseconds }`.
Ne jamais y mettre de données du visage.

## 7. Vie privée

- Activation explicite (bouton œil / réglage), **consentement** au premier lancement (`GazeConsentSheet`, texte clair).
- La caméra avant ne sert qu'à l'ancre du visage de l'UTILISATEUR (ARKit ne fournit pas l'image avant dans ce mode) ;
  aucune image, aucune ancre, aucun point de regard n'est enregistré. Seuls des paramètres de calibration (6 nombres +
  écart par orientation) sont stockés, effaçables (« Effacer la calibration », « Retirer l'autorisation »).
- Témoin permanent « Suivi du regard actif » avec bouton ✕ ; arrêt immédiat (`session.pause()`, plus aucune image
  transmise dès le retour de `stop()`) ; arrêt automatique en arrière-plan (le service s'observe lui-même + `haltCapture`).
- Visages de tiers vus par la caméra arrière : non analysés (ARKit ne suit en mode monde que le visage de la caméra
  avant ; le pipeline objets reste inchangé, « personne » masquée par défaut).
- Pas de réseau.

## 8. Précision attendue (hypothèses à mesurer) et limites

- `lookAtPoint` / axes des yeux d'ARKit : estimation **grossière** (mélange orientation de la tête + yeux), ordre de
  grandeur **3–5° sans calibration, ~2–3° calibré** (hypothèse, pas une mesure). Sur l'écran à 35 cm : 3° ≈ 1,8 cm,
  soit ~8 % de la largeur d'un iPad 11" en paysage → suffisant pour des objets moyens, pas pour un petit texte.
- « Même loin » : l'erreur latérale vaut `distance × tan(erreur)` — 3° ≈ **10 cm à 2 m, 26 cm à 5 m**, 52 cm à 10 m
  (`GazeConfidence.lateralError`). Au loin on vise des objets, pas des détails. Les lunettes futures (caméras
  oculaires dédiées, type Pupil Labs Neon) sont la voie pour < 1–1,5°.
- Mode scène : sans LiDAR (iPhone 12), la distance vient de plans estimés ou vaut 2 m → erreur de parallaxe si
  l'objet est plus proche/loin (l'écart yeux–caméra est surtout dans l'axe du regard, l'effet latéral reste faible).
- Calibration écran par orientation ; à refaire si la tenue change beaucoup (distance, angle). Le biais angulaire
  résiduel grandit avec la distance visage–écran.
- Lunettes / visage : verres épais, reflets, faible lumière, visage hors champ de la caméra avant (iPad tenu trop
  bas/haut) → `Visage non détecté`. Les clignements figent la temporisation (pas de fausse sélection).
- Effet « Midas » : en mode « Regarder 1 s » un objet regardé se sélectionne seul ; il n'est pas re-sélectionné tant
  que le regard ne l'a pas quitté. Mode « Regarder + pincer / cligner » pour un contrôle strict.
- Débit et chauffe : ARKit (2 caméras + suivi du monde + LiDAR) + rendu SceneKit + conversion CI + pipeline complet :
  probablement plus chaud que le mode caméra seul. L'ordonnanceur existant réduit la charge d'analyse.

## 9. Ce qui est réel / simulé

- Réel : session ARKit, ancre du visage, rayon, intersection plan, profondeur/raycast, conversion d'images, calibration,
  fixation, ciblage, sélection, clignement. Rien n'est simulé ; il n'y a **pas** de mode démo pour le regard.
- Non vérifié : compilation (CI), comportement sur appareil, conventions exactes de signe ARKit (la calibration
  absorbe une inversion d'axe ; garde-fou d'orientation du rayon dans `gazeRay`).

## 10. À mesurer sur l'iPad Pro M4 (protocole proposé)

1. `supportsUserFaceTracking` et compatibilité `smoothedSceneDepth` + visage (état « LiDAR » dans le témoin en mode scène).
2. Cadence réelle ARKit (i/s CAM affichées = images transmises), `conversionMilliseconds`, latence p50/p95 du pipeline.
3. Précision écran : après calibration, fixer 9 points de contrôle (grille 3×3) ; mesurer l'erreur moyenne et p95 en
   cm et en degrés à 35 cm ; refaire sans calibration ; refaire avec lunettes.
4. Précision scène : 5 objets à 1, 2, 3, 5 m ; taux de bonne cible et délai regard → surlignage, avec et sans LiDAR.
5. Stabilité : pertes de visage, faux déclenchements en mode « Regarder 1 s » sur 2 minutes d'usage normal.
6. Chauffe et batterie sur 10 minutes (état thermique, % batterie), comparé au mode caméra seul.

## 11. Risques de compilation repérés

- `session.raycast(_:)` appelé depuis la file du délégué ARKit (autorisé à notre connaissance ; sinon le déplacer).
- Rappels ARKit / SwiftUI en Swift 5 : avertissements de concurrence possibles (pas d'erreurs attendues).
- `onTapGesture(coordinateSpace: .local)` (iOS 17) dans `GazeCalibrationView`.
- `ARSCNView` (SceneKit) : seul usage de SceneKit dans l'app.
- Noms globaux ajoutés : `gzXYZ(_:)` (fonction), types `Gaze*`, `AffineMap2D`, `FixationDetector`, `DwellSelector`,
  `BlinkDetector` — vérifier l'absence de doublons avec les autres lots.
