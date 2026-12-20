# Nexus Vision v0.1 — architecture et contrats

Nexus Vision est le premier module de perception de Nexus OS (nom de travail), en application iOS/iPadOS native.
Cibles de test : iPad Pro M4 11" (appareil principal) et iPhone 12 (appareil secondaire). Pas de Mac :
compilation sur GitHub Actions (macOS), IPA non signée, installation par AltStore (signature par compte Apple gratuit).

Ce document fixe les **contrats exacts** entre les modules. Tout code doit respecter ces signatures.

## Principes

- 100 % local : aucun appel réseau, aucun SDK tiers, aucun compte. Frameworks Apple uniquement.
- Rien n'est enregistré sur disque (pas d'image, pas de vidéo, pas de journal de contenu). Mémoire de contexte en RAM, 5 s, purgée à l'arrêt et en arrière-plan.
- Le cœur (`NexusCore`) est du Swift pur (Foundation seulement, **pas** de CoreGraphics/UIKit/Vision), testable sur Linux/Windows/macOS avec `swift test`.
- Les actions sont déterministes (règles françaises locales). Aucune sortie de modèle n'exécute d'action directement.
- Le modèle de classification ne donne qu'une catégorie générique ; en cas de doute on s'abstient.
- Swift 5 language mode, iOS 17.0 minimum, universel iPhone + iPad.

## Arborescence

```
project.yml                     XcodeGen (génère NexusVision.xcodeproj sur le runner macOS)
NexusCore/                      Swift package pur, testé par `swift test`
  Package.swift                 swift-tools-version 5.9, library "NexusCore", platforms iOS 17 / macOS 14
  Sources/NexusCore/*.swift
  Tests/NexusCoreTests/*.swift  XCTest
NexusVision/
  App/        NexusVisionApp.swift, AppModel.swift
  Perception/ CameraService.swift, VisionProcessor.swift, MotionService.swift, Conversions.swift
  UI/         ContentView.swift, CameraPreviewView.swift, OverlayView.swift, HUD*.swift, DemoViews.swift, Theme.swift ...
  Resources/  Assets.xcassets (AppIcon, AccentColor)
.github/workflows/ios.yml       tests du cœur + build IPA non signée
```

## Conventions de coordonnées (CRITIQUE)

- **Repère « image normalisé » du cœur** : origine en HAUT à gauche, x vers la droite, y vers le BAS, valeurs dans [0,1],
  relatif à l'image **droite** (déjà tournée dans l'orientation de l'interface).
- Vision renvoie une origine en BAS à gauche : la conversion `y_core = 1 - y_vision` se fait **uniquement** dans
  `NexusVision/Perception/Conversions.swift`.
- La connexion de la sortie vidéo est tournée (`videoRotationAngle`) pour livrer des buffers droits ; Vision reçoit donc
  toujours `.up`. Caméra avant : `isVideoMirrored = true` sur la connexion de sortie pour coïncider avec l'aperçu.
- L'aperçu utilise `resizeAspectFill`. La conversion image ↔ vue passe par `AspectFillMapper` (cœur, testé).

## NexusCore — API publique (toutes `public`)

### Geometry.swift
```swift
public struct NPoint: Equatable, Hashable, Sendable, Codable {
    public var x: Double; public var y: Double
    public init(x: Double, y: Double)
    public static let zero: NPoint
    public func distance(to other: NPoint) -> Double
    public static func + (l: NPoint, r: NPoint) -> NPoint
    public static func - (l: NPoint, r: NPoint) -> NPoint
    public static func * (l: NPoint, s: Double) -> NPoint
    public static func midpoint(_ a: NPoint, _ b: NPoint) -> NPoint
}
public struct NSize: Equatable, Hashable, Sendable, Codable {
    public var width: Double; public var height: Double
    public init(width: Double, height: Double)
}
public struct NRect: Equatable, Hashable, Sendable, Codable {
    public var x: Double; public var y: Double; public var width: Double; public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double)
    public init(center: NPoint, width: Double, height: Double)
    public init(corner a: NPoint, corner b: NPoint)          // rectangle normalisé depuis 2 coins quelconques
    public var minX: Double { get }; public var maxX: Double { get }
    public var minY: Double { get }; public var maxY: Double { get }
    public var center: NPoint { get }; public var area: Double { get }
    public func contains(_ p: NPoint) -> Bool
    public func intersection(_ other: NRect) -> NRect?        // nil si vide
    public func iou(_ other: NRect) -> Double
    public func clampedToUnit() -> NRect                      // borné à [0,1]x[0,1]
    public func insetBy(dx: Double, dy: Double) -> NRect
}
/// Conversion entre repère image normalisé (haut-gauche) et points de la vue (points UIKit), mode aspect-fill.
public struct AspectFillMapper: Equatable, Sendable {
    public var imageSize: NSize   // taille en pixels de l'image droite analysée (ex. 720x1280 en portrait)
    public var viewSize: NSize    // taille de la vue en points
    public init(imageSize: NSize, viewSize: NSize)
    public var scale: Double { get }                          // max(vw/iw, vh/ih)
    public func viewPoint(fromNormalized p: NPoint) -> NPoint
    public func normalized(fromViewPoint p: NPoint) -> NPoint // peut sortir de [0,1] si hors image
    public func viewRect(fromNormalized r: NRect) -> NRect
    public func normalized(fromViewRect r: NRect) -> NRect
}
```

### Hand.swift
```swift
public enum HandJoint: String, CaseIterable, Sendable, Codable {
    case wrist
    case thumbCMC, thumbMP, thumbIP, thumbTip
    case indexMCP, indexPIP, indexDIP, indexTip
    case middleMCP, middlePIP, middleDIP, middleTip
    case ringMCP, ringPIP, ringDIP, ringTip
    case littleMCP, littlePIP, littleDIP, littleTip
}
public enum Chirality: String, Sendable, Codable { case left, right, unknown
    public var frenchLabel: String { get } }           // "Gauche", "Droite", "?"
public struct HandPose: Equatable, Sendable {
    public var joints: [HandJoint: NPoint]               // repère image normalisé, seulement les points fiables
    public var confidences: [HandJoint: Double]
    public var chirality: Chirality
    public init(joints: [HandJoint: NPoint], confidences: [HandJoint: Double] = [:], chirality: Chirality = .unknown)
    public subscript(_ j: HandJoint) -> NPoint? { get }
    public var handScale: Double? { get }                // distance wrist→middleMCP (taille de main), nil si absent
    public var boundingBox: NRect? { get }
    public static let bones: [(HandJoint, HandJoint)]    // 20 segments du squelette pour le dessin
}
public enum HandGesture: String, CaseIterable, Sendable, Codable {
    case none, openPalm, fist, point, pinch, victory, thumbsUp
    public var frenchLabel: String { get }   // "—", "Main ouverte", "Poing", "Pointer", "Pincer", "V", "Pouce levé"
    public var symbol: String { get }        // nom SF Symbol, ex. "hand.raised", "hand.point.up.left", "hand.pinch"
}
public struct GestureClassifier: Sendable {
    public var pinchRatio: Double            // défaut 0.33 : distance(thumbTip,indexTip)/handScale < pinchRatio → pinch
    public init(pinchRatio: Double = 0.33)
    public func classify(_ hand: HandPose) -> HandGesture
}
```

### Smoothing.swift
```swift
public struct OneEuroFilter: Sendable {
    public init(minCutoff: Double = 1.2, beta: Double = 0.02, dCutoff: Double = 1.0)
    public mutating func filter(_ value: Double, timestamp: Double) -> Double
    public mutating func reset()
}
public struct PointFilter: Sendable {
    public init(minCutoff: Double = 1.2, beta: Double = 0.02, dCutoff: Double = 1.0)
    public mutating func filter(_ p: NPoint, timestamp: Double) -> NPoint
    public mutating func reset()
}
```

### HandTracking.swift
```swift
public struct TrackedHand: Identifiable, Equatable, Sendable {
    public let id: Int                       // identifiant de session, stable tant que la main reste suivie
    public var pose: HandPose                // lissée
    public var gesture: HandGesture          // geste stabilisé (anti-rebond)
    public var pointer: NPoint?              // bout de l'index (ou milieu pouce/index si pinch)
}
public enum HandEvent: Equatable, Sendable {
    case pinchBegan(handID: Int, at: NPoint) // pinch stable depuis `pinchFrames` images → « clic aérien »
    case pinchEnded(handID: Int)
}
public final class HandTrackingEngine {
    public init(classifier: GestureClassifier = GestureClassifier(), matchDistance: Double = 0.25,
                gestureFrames: Int = 3, pinchFrames: Int = 2, lostAfter: Double = 0.4)
    /// À appeler à chaque image analysée. `timestamp` en secondes (horloge monotone).
    public func update(poses: [HandPose], timestamp: Double) -> (hands: [TrackedHand], events: [HandEvent])
    public func reset()
}
```

### Metrics.swift
```swift
public struct RollingStats: Sendable {
    public init(capacity: Int = 120)
    public mutating func add(_ value: Double)
    public var count: Int { get }
    public var mean: Double? { get }
    public func percentile(_ p: Double) -> Double?     // p dans [0,100], interpolation linéaire
    public var p50: Double? { get }; public var p95: Double? { get }
    public mutating func reset()
}
public struct RateMeter: Sendable {
    public init(window: Double = 1.0)
    public mutating func tick(at t: Double)
    public func rate(at t: Double) -> Double             // événements par seconde sur la fenêtre
    public mutating func reset()
}
```

### Motion.swift
```swift
public enum MotionLevel: String, Sendable, Codable { case stable, moving, fast, unknown
    public var frenchLabel: String { get }             // "Stable", "Mouvement", "Rapide", "Inconnu"
    /// magnitude de la vitesse de rotation en rad/s : < 0.35 stable, < 1.6 moving, sinon fast
    public static func from(rotationRate: Double?) -> MotionLevel
}
```

### ContextBuffer.swift
```swift
public struct SceneObservation: Equatable, Sendable {
    public var timestamp: Double
    public var handCount: Int
    public var gestures: [HandGesture]
    public var trackedBox: NRect?
    public var trackedLabel: String?                   // identifiant de catégorie, pas de nom de personne
    public var motion: MotionLevel
    public init(timestamp: Double, handCount: Int, gestures: [HandGesture], trackedBox: NRect?, trackedLabel: String?, motion: MotionLevel)
}
public struct ContextBuffer: Sendable {
    public init(window: Double = 5.0, capacity: Int = 150)
    public var window: Double { get }; public var capacity: Int { get }
    public private(set) var observations: [SceneObservation]   // du plus ancien au plus récent
    public var count: Int { get }
    public mutating func append(_ o: SceneObservation)         // expire aussi selon o.timestamp, borne la capacité
    public mutating func expire(now: Double)
    public mutating func purge()
    public func observation(secondsAgo: Double, now: Double) -> SceneObservation?   // la plus proche, nil si hors fenêtre
}
```

### Synthetic.swift (mode démo — simulation explicitement signalée)
```swift
public struct SyntheticHands: Sendable {
    public var aspect: Double                 // largeur / hauteur de l'image simulée (défaut 720/1280)
    public var handSize: Double               // poignet → base du majeur, fraction du petit côté (0,15)
    public var phaseDuration: Double          // 3 s : main 1 « pointer » sur [0,3), « pincer » sur [3,6)…
    public var transitionDuration: Double     // fondu 0,35 s entre deux poses
    public var objectLabels: [LabelScore]     // cup 0,82 / bowl 0,07 / bottle 0,03
    public init(aspect: Double = 720.0 / 1280.0, handSize: Double = 0.15, phaseDuration: Double = 3.0, transitionDuration: Double = 0.35)
    public func poses(at t: Double) -> [HandPose]          // [main 0 gauche ouverte qui ondule, main 1 droite pointer/pincer]
    public func expectedSecondHandGesture(at t: Double) -> HandGesture
    public func objectCenter(at t: Double) -> NPoint       // trajectoire lente de la « tasse »
    public func objectBox(at t: Double) -> NRect
    public func pinchTarget(at t: Double) -> NPoint        // point de pincement de la main 1 (dans objectBox)
    public func deviceAttitude(at t: Double) -> (roll: Double, pitch: Double, rotationRate: Double)
}
```

### Timer.swift
```swift
public struct ActiveTimer: Equatable, Sendable {
    public let id: Int; public let duration: Double; public let deadline: Double
}
public struct TimerEngine: Sendable {
    public init()
    public private(set) var active: ActiveTimer?
    @discardableResult public mutating func start(duration: Double, now: Double) -> ActiveTimer?   // nil si duration <= 0 ou > 24 h
    public mutating func cancel()
    public func remaining(now: Double) -> Double?      // >= 0, nil si aucun minuteur
    public func isFinished(now: Double) -> Bool
    public static func format(_ seconds: Double) -> String        // "4:59", "1:02:03" (arrondi supérieur à la seconde)
    public static func spokenDuration(_ seconds: Double) -> String // "5 minutes", "1 minute 30 secondes", "45 secondes"
}
```

### Commands.swift
```swift
public enum Command: Equatable, Sendable {
    case whatIsIt               // « qu'est-ce que c'est », « c'est quoi », « quoi », « identifie »
    case whatIsItFor            // « à quoi ça sert », « ça sert à quoi », « utilité »
    case startTimer(seconds: Double)
    case timerMissingDuration   // « lance un minuteur » sans durée
    case invalidDuration        // durée nulle/négative/> 24 h
    case cancelTimer            // « annule (le minuteur) », « stop minuteur »
    case timerStatus            // « combien de temps reste », « temps restant »
    case confirm                // « oui », « ok », « confirme », « vas-y »
    case deny                   // « non », « laisse »
    case clearSelection         // « efface », « oublie », « désélectionne », « reset »
    case pauseAnalysis          // « pause », « arrête l'analyse »
    case resumeAnalysis         // « reprends », « relance l'analyse »
    case describeScene          // « que vois-tu », « décris », « combien de mains »
    case help                   // « aide », « que sais-tu faire »
    case unknown(String)
}
public struct CommandParser: Sendable {
    public init()
    public func parse(_ text: String) -> Command
    /// Durée en secondes depuis du texte français : « 5 min », « cinq minutes », « 1 h 30 », « 2 min 30 s »,
    /// « 90 secondes », « une minute et demie », « une demi-heure », « 5min ». nil si aucune durée.
    public func parseDuration(_ text: String) -> Double?
    public static func normalize(_ text: String) -> String   // minuscules, sans accents, apostrophes unifiées, espaces simples
}
```

### Knowledge.swift
```swift
public struct ObjectFiche: Equatable, Sendable {
    public let key: String            // ex. "cup"
    public let name: String           // "tasse"
    public let withArticle: String    // "une tasse"
    public let summary: String        // phrase courte générique
    public let usage: String          // « À quoi ça sert ? »
}
public struct LabelScore: Equatable, Sendable {
    public let identifier: String; public let confidence: Double
    public init(identifier: String, confidence: Double)
}
public enum ClassificationDecision: Equatable, Sendable {
    case confident(LabelScore)
    case uncertain([LabelScore])      // 1 à 3 candidats plausibles
    case nothing
    /// confident si top >= minConfidence ET (top - second) >= minMargin ; uncertain si top >= floor ; sinon nothing.
    public static func decide(_ labels: [LabelScore], minConfidence: Double = 0.35, minMargin: Double = 0.10, floor: Double = 0.12) -> ClassificationDecision
}
public struct KnowledgeBase: Sendable {
    public static let shared: KnowledgeBase
    /// Fiche pour un identifiant du classifieur Apple (VNClassifyImageRequest), via table d'alias
    /// (ex. "cup","mug","coffee_mug" → cup ; "bottle","water_bottle","wine_bottle" → bottle ; "book","notebook" → book).
    public func fiche(for identifier: String) -> ObjectFiche?
    /// Nom français lisible : fiche.name si connu, sinon table de traduction, sinon identifiant avec "_" → " ".
    public func frenchName(for identifier: String) -> String
    public var supportedKeys: [String] { get }   // au moins : cup, bottle, book, phone, laptop, keyboard, mouse, glasses, plant, chair, pen, scissors, key, watch, headphones, remote, bowl, plate, fork, spoon, knife, apple, banana, screen, lamp, bag, shoe, clock, toy, food
}
```

### Assistant.swift
```swift
public struct SelectionContext: Equatable, Sendable {
    public var selectionID: Int
    public var labels: [LabelScore]          // trié par confiance décroissante, vide si pas encore classé
    public var isTracking: Bool              // false si la piste est perdue
    public init(selectionID: Int, labels: [LabelScore], isTracking: Bool)
}
public struct SceneSummary: Equatable, Sendable {
    public var handCount: Int; public var gestures: [HandGesture]; public var motion: MotionLevel; public var contextCount: Int
    public init(handCount: Int, gestures: [HandGesture], motion: MotionLevel, contextCount: Int)
}
public enum AssistantEffect: Equatable, Sendable {
    case none, startTimer(seconds: Double), cancelTimer, clearSelection, pauseAnalysis, resumeAnalysis
}
public struct AssistantReply: Equatable, Sendable {
    public var text: String; public var effect: AssistantEffect
    public init(text: String, effect: AssistantEffect = .none)
}
public final class Assistant {
    public init(parser: CommandParser = CommandParser(), knowledge: KnowledgeBase = .shared)
    /// Traite une demande texte. Ne modifie pas le minuteur : renvoie un effet que l'appelant exécute.
    /// Si un minuteur est actif et qu'on en demande un autre : demande confirmation (« oui » → effet startTimer).
    public func handle(_ text: String, selection: SelectionContext?, timer: TimerEngine, scene: SceneSummary, now: Double) -> AssistantReply
    public func reset()                     // oublie la confirmation en attente
    public static let greeting: String
}
```

## NexusVision (app) — contrats internes

### Perception/Conversions.swift
```swift
import CoreGraphics; import Vision; import NexusCore
extension NPoint { init(_ p: CGPoint); var cgPoint: CGPoint }
extension NRect  { init(_ r: CGRect);  var cgRect: CGRect }
enum VisionConvert {
    static func toCore(_ visionPoint: CGPoint) -> NPoint          // y = 1 - y
    static func toCore(_ visionRect: CGRect) -> NRect             // y = 1 - maxY
    static func toVision(_ rect: NRect) -> CGRect
    static func joint(_ name: VNHumanHandPoseObservation.JointName) -> HandJoint?
    static func handPose(from obs: VNHumanHandPoseObservation, minConfidence: Float = 0.3) -> HandPose?
}
```

### Perception/CameraService.swift
```swift
final class CameraService: NSObject {
    enum Position { case back, front }
    enum AuthorizationState { case notDetermined, authorized, denied }
    let session: AVCaptureSession
    var onFrame: ((CMSampleBuffer) -> Void)?           // appelé sur la file vidéo (`videoQueue`)
    var onRunningChanged: ((Bool) -> Void)?            // appelé sur le main thread
    private(set) var position: Position
    static func authorizationState() -> AuthorizationState
    static func requestAccess() async -> Bool
    func configure(position: Position) throws           // preset .hd1280x720, BGRA, alwaysDiscardsLateVideoFrames
    func start()                                       // sur une file de session dédiée
    func stop()
    func switchCamera()
    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer)   // pour RotationCoordinator
}
```
Rotation : `AVCaptureDevice.RotationCoordinator(device:previewLayer:)` (iOS 17) — on applique
`videoRotationAngleForHorizonLevelCapture` à la connexion de sortie vidéo et `videoRotationAngleForHorizonLevelPreview`
à la connexion de l'aperçu, en observant les changements (KVO).

### Perception/VisionProcessor.swift
```swift
struct FrameResult {
    var frameID: Int
    var captureTime: Double            // secondes, horloge hôte (CMSampleBuffer PTS)
    var completedTime: Double          // secondes, CACurrentMediaTime()
    var visionMilliseconds: Double
    var imageSize: NSize               // taille de l'image droite analysée
    var hands: [HandPose]
    var tracking: TrackingState
    var classification: ClassificationOutput?   // présent seulement à l'image où une sélection vient d'être classée
}
enum TrackingState: Equatable { case idle; case tracking(selectionID: Int, box: NRect, confidence: Double); case lost(selectionID: Int) }
struct ClassificationOutput { var selectionID: Int; var labels: [LabelScore]; var box: NRect }
enum SelectionRequest { case point(NPoint); case rect(NRect) }

final class VisionProcessor {
    var analysisRate: Double                   // analyses/s visées (10, 15, 30) ; les images en trop sont ignorées
    var handsEnabled: Bool
    var onResult: ((FrameResult) -> Void)?     // appelé sur la file de traitement ; l'appelant renvoie sur le main
    var onImageSize: ((NSize) -> Void)?
    init()
    func process(_ sampleBuffer: CMSampleBuffer)   // appelé depuis la file vidéo ; un seul traitement en vol
    func select(_ request: SelectionRequest) -> Int  // retourne le nouvel selectionID ; traité à l'image suivante
    func clearSelection()
    func reset()                                  // vide tout l'état (piste, séquence)
}
```
Traitement : `VNDetectHumanHandPoseRequest` (maximumHandCount 2) ; sélection : point → `VNGenerateObjectnessBasedSaliencyImageRequest`
pour trouver l'objet sous le doigt (le plus petit boîte saillante contenant le point, sinon carré de 22 % du petit côté) ;
classification `VNClassifyImageRequest` avec `regionOfInterest` ; suivi `VNTrackObjectRequest` (`.accurate`) avec un
`VNSequenceRequestHandler` ; confiance < 0.3 → `lost` (jamais de réattribution automatique).

### Perception/MotionService.swift
```swift
final class MotionService {
    struct Sample { var rotationRate: Double; var roll: Double; var pitch: Double; var timestamp: Double }
    var onSample: ((Sample) -> Void)?          // main thread, ~30 Hz
    var isAvailable: Bool { get }
    func start(); func stop()
}
```

### App/AppModel.swift (`@MainActor final class AppModel: ObservableObject`)
Propriétés `@Published` lues par l'interface :
```swift
enum Phase { case consent, permissionDenied, running, stopped }
@Published var phase: Phase
@Published var analysisEnabled: Bool
@Published var hands: [TrackedHand]
@Published var tracking: TrackingState
@Published var selectionLabels: [LabelScore]
@Published var selectionTitle: String?         // ex. "Tasse · 82 %" ou "Incertain : tasse / bol"
@Published var pointerReticle: NPoint?         // bout d'index de la main qui pointe
@Published var mapperImageSize: NSize          // taille de l'image analysée (défaut 720x1280)
@Published var cameraFPS: Double, analysisFPS: Double
@Published var latencyP50: Double?, latencyP95: Double?, visionP50: Double?   // millisecondes
@Published var motionLevel: MotionLevel, roll: Double, pitch: Double
@Published var thermal: ProcessInfo.ThermalState
@Published var contextCount: Int
@Published var timerRemaining: Double?        // secondes
@Published var timerFinished: Bool
@Published var transcript: [ChatLine]          // ChatLine: Identifiable { id, role: .user/.assistant/.system, text, date }
@Published var analysisRate: Double            // 10 / 15 / 30
@Published var showSkeleton: Bool, pinchToSelect: Bool, speakReplies: Bool, showDiagnostics: Bool
@Published var cameraPosition: CameraService.Position
let camera: CameraService
```
Méthodes : `acceptConsent()`, `start()`, `stop()`, `toggleAnalysis()`, `switchCamera()`,
`selectAt(normalized: NPoint)`, `selectRect(normalized: NRect)`, `clearSelection()`, `send(_ text: String)`,
`scenePhaseChanged(_ phase: ScenePhase)` (arrière-plan → stop + purge), `openSettings()` (réglages iOS).

Mode démo (simulation) : `@Published private(set) var isDemo: Bool`, `demoObjectBox: NRect?` ;
`startDemo()`, `stopDemo()`, `viewportChanged(_ size: CGSize)` (image simulée aux proportions de la vue).
Aucune caméra ni Vision : un `Timer` main à 30 Hz compte une « image » (FPS CAM), produit un `FrameResult`
synthétique à la cadence d'analyse choisie et le passe à `handle(_:)` (même chemin : HandTrackingEngine → gestes →
pincement → sélection → ContextBuffer → métriques). Sélection simulée : l'objet si le point/rectangle le touche
(classification simulée après 0,35 s), sinon zone « non reconnue ». Le témoin « CAMÉRA ACTIVE » n'apparaît jamais
en démo (badge ambre « SIMULATION — aucune caméra » à la place). Arrêt et purge en arrière-plan comme la caméra.
Déclenchement : bouton sur les écrans « Caméra arrêtée » / « Accès refusé », réglages, ou argument de lancement
`-NexusDemo` (saute le consentement sans le mémoriser ; utilisé pour capturer le HUD en CI).

---

# v0.2 — détecteur d'objets, contour, latéralité, photo, diagnostic

Retours terrain v0.1 (iPad Pro M4, 20/12/2026) qui motivent la v0.2 :
le classifieur générique d'Apple renvoie des matières/scènes (« bois ») et pas des objets ; la saillance donne une
boîte couvrant presque tout l'écran ; la latéralité de Vision est fausse (« droite » presque toujours) ; le pincement de
loin ne sélectionne rien ; on ne voit pas ce que l'app identifie.

## Modèle de détection (contrat entre la conversion et l'app)

- **YOLOX-S** (Megvii, licence **Apache-2.0**, poids COCO officiels `yolox_s.pth` release 0.1.1rc0), 80 classes COCO.
- Fichier : `NexusVision/Resources/Models/YOLOXs.mlpackage` — **non versionné** (`.gitignore`), produit par
  `.github/workflows/model.yml` et publié en asset `YOLOXs.mlpackage.zip` de la release GitHub **`models-v1`** ;
  la CI de l'app le télécharge avant XcodeGen. Xcode le compile en `YOLOXs.mlmodelc` dans le bundle.
- Entrée : nom **`image`**, `ImageType` **640×640**, `color_layout` **BGR**, `scale = 1.0`, `bias = 0` (pixels 0–255, pas de normalisation).
  Prétraitement côté app (« letterbox » YOLOX) : `r = min(640/w, 640/h)`, image redimensionnée par `r` et placée
  **en haut à gauche**, reste rempli en gris **(114,114,114)**.
- Sortie : nom **`output`**, `MLMultiArray` **Float32** forme **[1, 8400, 85]**, contiguë. Par ligne : `cx, cy, w, h`
  en pixels de l'entrée 640, `objectness` (sigmoïde appliquée), 80 probabilités de classe (sigmoïdes appliquées).
  Score d'une classe = `objectness × prob_classe`.
- L'app charge le modèle par URL (`Bundle.main.url(forResource: "YOLOXs", withExtension: "mlmodelc")`), sans dépendre
  de la classe générée ; modèle absent → détecteur indisponible, l'app continue (repli) et l'affiche.

## NexusCore v0.2 — ajouts publics (Foundation seulement)

### Detection.swift
```swift
public struct Detection: Equatable, Sendable {
    public var classIndex: Int          // 0..79 (COCO)
    public var label: String            // nom COCO anglais : "cup", "bottle", "mouse", "couch"…
    public var score: Double            // objectness × prob classe
    public var box: NRect               // repère image normalisé haut-gauche
    public init(classIndex: Int, label: String, score: Double, box: NRect)
}
public enum COCO {
    public static let labels: [String]  // 80 noms COCO officiels dans l'ordre YOLOX (0 = "person", 41 = "cup", 39 = "bottle", 64 = "mouse", 57 = "couch"…)
    public static let personIndex: Int  // 0
}
public struct YOLOXDecoder: Sendable {
    public var inputSize: Int; public var scoreThreshold: Double; public var nmsThreshold: Double
    public var maxDetections: Int; public var numClasses: Int
    public init(inputSize: Int = 640, scoreThreshold: Double = 0.30, nmsThreshold: Double = 0.45, maxDetections: Int = 40, numClasses: Int = 80)
    /// `output` : [numAnchors × (5 + numClasses)] aplati ligne par ligne. `scale` = r du letterbox.
    /// `imageSize` = taille en pixels de l'image d'origine. Boîtes converties : pixels 640 → /r → normalisées, bornées à [0,1].
    public func decode(_ output: UnsafeBufferPointer<Float>, numAnchors: Int, scale: Double, imageSize: NSize) -> [Detection]
    public func decode(_ output: [Float], numAnchors: Int, scale: Double, imageSize: NSize) -> [Detection]
    /// NMS par classe, tri par score décroissant, au plus maxDetections.
    public static func nms(_ detections: [Detection], iouThreshold: Double, maxDetections: Int) -> [Detection]
}
```

### ObjectTracking.swift
```swift
public struct ObjectTrack: Identifiable, Equatable, Sendable {
    public let id: Int                  // identifiant de session, jamais réutilisé
    public var detection: Detection     // dernière détection associée, boîte lissée (EMA)
    public var firstSeen: Double; public var lastSeen: Double
    public var hits: Int                // nb d'images associées
    public var isConfirmed: Bool        // hits >= confirmFrames
    public var isVisible: Bool          // associée à la dernière mise à jour
}
public final class ObjectTracker {
    public init(iouMatch: Double = 0.25, maxMissedTime: Double = 0.7, confirmFrames: Int = 2, smoothing: Double = 0.45)
    /// Association gloutonne par IoU décroissant, même classe obligatoire ; boîte lissée ; pistes non vues depuis
    /// maxMissedTime supprimées. Renvoie les pistes confirmées (visibles ou manquées depuis < maxMissedTime).
    public func update(detections: [Detection], timestamp: Double) -> [ObjectTrack]
    public func track(id: Int) -> ObjectTrack?    // nil si supprimée
    public var tracks: [ObjectTrack] { get }
    public func reset()
}
public enum SelectionResolver {
    /// Parmi les pistes (hors `excluding`) dont la boîte agrandie de `margin` contient le point : la plus petite surface.
    /// Sinon la piste dont le bord est le plus proche, si distance <= radius. Sinon nil.
    public static func resolve(point: NPoint, tracks: [ObjectTrack], radius: Double = 0.08, margin: Double = 0.03, excluding: Set<String> = ["person"]) -> ObjectTrack?
    /// Piste de meilleur IoU avec le rectangle (>= minIoU), ou dont le centre est dans le rectangle (la plus grande).
    public static func resolve(rect: NRect, tracks: [ObjectTrack], minIoU: Double = 0.15, excluding: Set<String> = ["person"]) -> ObjectTrack?
}
```

### Handedness.swift (+ intégration dans HandTrackingEngine)
```swift
public enum HandView: String, Sendable { case egocentric /* caméra arrière : la caméra voit à peu près ce que voit l'utilisateur */
                                         case mirroredFacing /* caméra avant, image miroir */ }
public struct HandednessEstimator: Sendable {
    public init()
    /// Indice géométrique : z = (indexMCP − wrist) × (littleMCP − wrist) (repère haut-gauche, y vers le bas).
    /// z > 0 → droite, z < 0 → gauche, pour les deux vues (dos de la main en egocentric ; paume en miroir).
    /// Renvoie (chirality, confidence 0…1) ; confiance ~ |z| / handScale², .unknown si points manquants.
    public func geometric(_ pose: HandPose, view: HandView) -> (Chirality, Double)
}
// HandTrackingEngine : nouveaux membres publics
//   public var handView: HandView            (défaut .egocentric)
//   public var swapHandedness: Bool          (réglage « inverser gauche/droite », défaut false)
// Règles (dans l'ordre) :
//  1. Deux mains suivies : celle dont le poignet a le plus petit x est la GAUCHE, l'autre la DROITE (vrai dans les deux vues
//     tant que les bras ne se croisent pas). Ce verdict « fort » est mémorisé dans la piste.
//  2. Une seule main : si la piste a un verdict fort mémorisé, on le garde ; sinon vote glissant (15 images) de l'indice
//     géométrique pondéré par sa confiance, avec hystérésis (il faut une majorité nette pour changer).
//  3. swapHandedness inverse le résultat final. La `chirality` fournie par Vision est ignorée.
//  TrackedHand.pose.chirality porte le résultat.
```

### Knowledge v0.2
- Une **fiche française pour chacune des 79 classes COCO hors « person »** (clé = nom COCO), avec nom, article, résumé
  générique et usage (« À quoi ça sert ? »). « person » : pas de fiche d'usage ; réponse fixe « une personne — Nexus ne
  cherche pas à identifier qui c'est ». Les anciennes clés/alias v0.1 restent valides.
- `public func isObjectLabel(_ identifier: String) -> Bool` : vrai seulement pour des identifiants qui désignent un
  objet ayant une fiche (filtre les matières, scènes, couleurs, textures du classifieur Apple : wood, metal, plastic,
  textile, indoor, structure…).
- `public static let materialAndSceneWords: Set<String>` (utilisé par le filtre).

## App v0.2 — contrats internes

### Perception/ObjectDetector.swift
```swift
final class ObjectDetector {
    init?()                                   // nil si YOLOXs.mlmodelc absent ; MLModelConfiguration computeUnits = .all
    let inputSize: Int                        // 640
    var decoder: YOLOXDecoder
    /// Letterbox (CIContext → CVPixelBuffer BGRA 640×640 prérempli 114) + prediction + decode. Lève en cas d'erreur Core ML.
    func detect(pixelBuffer: CVPixelBuffer) throws -> [Detection]
    func detect(cgImage: CGImage) throws -> [Detection]
}
```

### VisionProcessor v0.2 (ajouts, l'existant reste)
```swift
struct ContourOutput { var requestID: Int; var box: NRect; var points: [NPoint] }   // contour fermé, repère image normalisé, ≤ 160 points
// FrameResult : nouveaux champs
//   var detections: [Detection]           // toutes les détections de l'image (vide si détecteur off/indisponible)
//   var detectorMilliseconds: Double
//   var contour: ContourOutput?           // présent à l'image où un contour demandé a été calculé
var detectorEnabled: Bool                  // défaut true
var detectorAvailable: Bool { get }        // modèle chargé
var detectorStatus: String { get }         // texte FR pour l'UI ("YOLOX-S prêt", "Modèle absent"…)
/// Calcule à l'image suivante le contour de l'objet dans `box` (VNGenerateForegroundInstanceMaskRequest, iOS 17,
/// instance sous `point` sinon la plus grande dans la boîte ; contour via VNDetectContoursRequest ou marche sur le masque).
/// Échec/indisponible (simulateur) → ContourOutput avec points vides.
func requestContour(box: NRect, point: NPoint?) -> Int
/// Mode photo : analyse une image fixe déjà droite avec le même pipeline (mains, détecteur, contour, repli). `time` monotone.
func processStill(_ image: CGImage, time: Double)
/// Copie réduite (≤ 1280 px) de la prochaine image analysée, pour la capture diagnostic. Rappel sur la file de traitement.
func requestSnapshot(_ completion: @escaping (CGImage?) -> Void)
```
Repli objet non détecté (`select(.point)`) : boîte serrée issue du masque d'avant-plan sous le point (au lieu de la
saillance), classification Apple **filtrée par `KnowledgeBase.isObjectLabel`** ; rien de fiable → « Objet inconnu ».
La boîte de repli ne dépasse jamais 60 % de la surface de l'image.

### AppModel v0.2 (ajouts)
- `ObjectTracker` alimenté par `FrameResult.detections` ; `@Published var objectTracks: [ObjectTrack]` (hors « person »
  sauf réglage) ; `@Published var selectedTrackID: Int?` ; sélection par `SelectionResolver` (toucher, rectangle,
  pincement). Piste sélectionnée supprimée → « Cible perdue — touchez à nouveau » (jamais de réattribution).
  Aucune piste sous le point → repli `vision.select(.point)`.
- Contour : à la sélection puis toutes les ~1,2 s, `vision.requestContour(box:point:)` ; contour stocké relativement à
  sa boîte et redessiné en suivant la boîte courante de la piste. `@Published var selectionContour: [NPoint]`.
- L'Assistant reçoit la sélection avec `labels = [LabelScore(identifier: track.label, confidence: track.score)]`.
- Réglages : `showAllDetections` (défaut true), `showPeople` (défaut false), `swapHandedness`, `detectorEnabled`,
  `highResolution` (1080p, défaut true sur iPad).
- **Mode photo** : `@Published var stillImage: UIImage?` ; `analyzePhoto(_:)` (PhotosPicker, aucune permission
  photothèque nécessaire) ; argument de lancement `-NexusImage <chemin>` ; boucle `processStill` à la cadence d'analyse ;
  badge « PHOTO — image fixe ».
- **Capture diagnostic** (uniquement sur action explicite + confirmation) : `captureDiagnostic()` écrit dans
  `Documents/Diagnostics/diag-<date>.jpg` + `.json` (détections, pistes, sélection, mains avec points, métriques,
  réglages, modèle d'appareil, version iOS/app), puis feuille de partage. `deleteAllDiagnostics()`. Visible dans
  l'app Fichiers (Info.plist `UIFileSharingEnabled`, `LSSupportsOpeningDocumentsInPlace`). Argument
  `-NexusAutoDiagnostic` : capture automatique 4 s après le démarrage (CI).

---

# v0.3 — Reconnaissance en vocabulaire ouvert, contour SAM 2, apprentissage sur l'appareil, Liquid Glass

Retour terrain v0.2 (iPad Pro M4, latence 35 ms) : objets hors des 80 classes COCO → « matières » ; mauvaise tenue
selon l'angle ; le pincement ne sélectionne pas (il faut toucher) ; la cible disparaît quand on regarde ailleurs puis
revient ; pas de contour sur l'appareil ; interface jugée laide.

## Principe

1. **YOLOX-S** (inchangé) donne des boîtes : 80 classes COCO **+ propositions sans classe** (objectness seule).
2. **SigLIP 2 B/16-224** (Google, Apache-2.0) encode le recadrage de chaque objet en un vecteur de 768 valeurs.
   On le compare aux vecteurs texte **pré-calculés en CI** d'un vocabulaire de ~1 300 objets du quotidien
   (noms anglais pour le modèle, fiche française pour l'utilisateur). Aucun entraînement : vocabulaire ouvert.
3. **Apprentissage instantané sur l'appareil** : l'utilisateur nomme un objet et le tourne 3 s devant la caméra ;
   on stocke 12–24 vecteurs image (plusieurs angles). Reconnaissance par plus proche voisin. Pas de réseau, pas de GPU.
4. **Ré-identification** : la cible sélectionnée garde ses vecteurs ; si elle sort du champ puis revient, on la
   retrouve parmi les nouveaux objets par similarité (+ même classe détecteur).
5. **SAM 2.1 tiny** (Apple Core ML, Apache-2.0) : contour précis à partir d'une boîte et de points
   (point positif = pincement, points négatifs = articulations de la main pour ne pas segmenter les doigts).
   Repli : `VNGenerateForegroundInstanceMaskRequest`.
6. **Ordonnanceur de performance** : mesure chaque étage, adapte la charge (détecteur 1 image sur N, nombre de
   recadrages SigLIP par image) selon le temps et la chauffe ; tout est visible dans un panneau Performance et le JSON
   de diagnostic.

## Modèles (release `models-v2`, workflow `.github/workflows/models-v2.yml`)

| Fichier (dans `NexusVision/Resources/Models/`) | Contenu |
|---|---|
| `SigLIP2Image.mlpackage` | entrée `image` : ImageType **RGB 224×224** (le modèle normalise : `x/127.5 − 1`) ; sortie `embedding` : Float32 (ou Float16) **[1, 768] L2-normalisé dans le graphe**. Poids quantifiés 8 bits. |
| `Vocabulary/vocabulary.json` | copie EXACTE du vocabulaire utilisé pour les vecteurs texte (même ordre). |
| `Vocabulary/text_embeddings.f16` | N×768 Float16 petit-boutiste, L2-normalisés, ligne i = `entries[i]`. |
| `Vocabulary/meta.json` | `{"dim":768,"count":N,"logitScale":…,"logitBias":…,"model":"google/siglip2-base-patch16-224","templates":[…],"vocabularySHA256":"…"}` |
| `SAM2/SAM2_1TinyImageEncoderFLOAT16.mlpackage`, `…PromptEncoderFLOAT16…`, `…MaskDecoderFLOAT16…` | tels que publiés par `apple/coreml-sam2.1-tiny` ; noms d'entrées/sorties documentés dans `docs/models/sam2_spec.txt` |

La CI de l'app télécharge `models-v1` (YOLOX) et `models-v2` (zips `SigLIP2Image.mlpackage.zip`,
`Vocabulary.zip`, `SAM2.zip`) ; chaque modèle absent désactive seulement sa fonction (l'app reste utilisable).

Source du vocabulaire : `data/vocabulary/vocabulary.json` dans le dépôt (le workflow models-v2 en fait la copie).

### Format du vocabulaire

```json
{ "version": 1,
  "entries": [
    { "id": "mug", "fr": "mug", "frArticle": "un mug", "en": ["mug", "coffee mug"],
      "category": "Cuisine et vaisselle", "usage": "Sert à boire des boissons chaudes ; plus grand qu'une tasse.",
      "coco": "cup", "lvis": "mug" } ] }
```
- `id` unique snake_case ascii ; `en` : 1 à 4 noms anglais (le 1er = principal) ; `coco` : classe COCO parente
  (libellé exact de `COCO.labels`) ou absent ; `lvis` : nom de catégorie LVIS v1 ou absent.
- Les 79 classes COCO hors « person » ont chacune une entrée dont `id` == libellé COCO avec espaces → `_`
  (ex. `cell_phone`, `coco: "cell phone"`).
- `category` ∈ { Cuisine et vaisselle, Nourriture et boissons, Mobilier, Électronique, Bureau et papeterie,
  Vêtements et accessoires, Salle de bain et hygiène, Outils et bricolage, Maison et décoration, Sport et loisirs,
  Jouets et jeux, Musique, Véhicules et transport, Animaux, Plantes et nature, Santé, Extérieur et ville, Divers }.
- Aucune entrée désignant une personne, un groupe humain, une partie du corps humain ou une identité.

## NexusCore v0.3 (Swift pur, Foundation)

```swift
// Vocabulary.swift
public struct VocabularyEntry: Codable, Equatable, Sendable {
    public var id: String; public var fr: String; public var frArticle: String; public var en: [String]
    public var category: String; public var usage: String; public var coco: String?; public var lvis: String?
}
public struct Vocabulary: Sendable {
    public let entries: [VocabularyEntry]
    public init(entries: [VocabularyEntry])
    public static func load(from data: Data) throws -> Vocabulary        // format {"version":1,"entries":[…]}
    public func entry(id: String) -> VocabularyEntry?
    public func index(of id: String) -> Int?
    public func entry(forCOCO label: String) -> VocabularyEntry?          // entrée dont id == label COCO normalisé
}

// Embedding.swift
public enum EmbeddingMath {
    public static func normalized(_ v: [Float]) -> [Float]
    public static func dot(_ a: [Float], _ b: [Float]) -> Float        // = cosinus si normalisés
}
public enum HalfFloat { public static func decode(_ data: Data) -> [Float] }   // binary16 petit-boutiste, sans Float16
public struct EmbeddingMatrix: Sendable {
    public let rows: Int; public let dim: Int; public let values: [Float]   // ligne-majeur
    public init(rows: Int, dim: Int, values: [Float])
    public init?(halfData: Data, dim: Int)
    public func similarities(to query: [Float]) -> [Float]               // produit scalaire avec chaque ligne
}

// OpenVocabulary.swift
public enum LabelSource: String, Codable, Sendable { case detector, vocabulary, taught, demo }
public struct ObjectGuess: Equatable, Sendable, Codable {
    public var id: String          // id d'entrée, "taught:<uuid>", ou libellé COCO
    public var name: String        // nom français (minuscule, ex. "mug")
    public var article: String     // "un mug"
    public var category: String?
    public var usage: String?
    public var score: Double       // confiance 0…1 affichable
    public var similarity: Double  // cosinus brut
    public var source: LabelSource
    public init(id:name:article:category:usage:score:similarity:source:)
}
public struct OpenVocabConfig: Sendable {
    public var temperature: Double = 100     // échelle softmax sur les cosinus (logitScale de SigLIP)
    public var cocoAgreementBonus: Double = 0.03   // bonus de cosinus aux entrées dont coco == classe détecteur
    public var minConfidence: Double = 0.30
    public var taughtThreshold: Double = 0.80      // cosinus image-image pour un objet appris
    public var detectorTrust: Double = 0.60        // score détecteur au-dessus duquel la classe COCO prime en cas de désaccord
    public init()
}
public struct OpenVocabClassifier: Sendable {
    public init(vocabulary: Vocabulary, text: EmbeddingMatrix, config: OpenVocabConfig = .init())
    /// Liste triée (≤ 5) ; [0] = meilleure hypothèse après fusion (appris > vocabulaire précis > classe détecteur).
    public func classify(_ embedding: [Float], detector: Detection?, taught: [TaughtObject]) -> [ObjectGuess]
    /// Hypothèse depuis la seule classe détecteur (pas d'embedding) : fiche du vocabulaire si elle existe.
    public func guess(forDetector detection: Detection) -> ObjectGuess
}

// TaughtObjects.swift
public struct TaughtObject: Codable, Equatable, Sendable, Identifiable {
    public var id: String; public var name: String; public var createdAt: Double; public var embeddings: [[Float]]
}
public struct TaughtObjectStore: Codable, Equatable, Sendable {
    public private(set) var objects: [TaughtObject]
    public init()
    @discardableResult public mutating func add(name: String, embeddings: [[Float]], now: Double) -> TaughtObject
    public mutating func addSamples(id: String, embeddings: [[Float]])   // ≤ 24, ignore les quasi-doublons (cos > 0.97)
    public mutating func remove(id: String); public mutating func removeAll()
    public func bestMatch(_ embedding: [Float]) -> (object: TaughtObject, similarity: Double)?
}
public struct TeachingSession: Sendable {
    public let name: String; public let targetSamples: Int   // 12 par défaut
    public private(set) var samples: [[Float]]
    public init(name: String, targetSamples: Int = 12, minInterval: Double = 0.15)
    public mutating func offer(_ embedding: [Float], at time: Double) -> Bool   // refuse si trop tôt ou quasi-doublon
    public var progress: Double { get }; public var isComplete: Bool { get }
}

// ReIdentification.swift
public struct ReIDCandidate: Equatable, Sendable { public var trackID: Int; public var embedding: [Float]; public var box: NRect; public var detectorLabel: String?; public init(…) }
public struct TargetMemory: Codable, Equatable, Sendable {
    public var guess: ObjectGuess?; public var detectorLabel: String?
    public private(set) var embeddings: [[Float]]      // ≤ 8, glissant, diversifié
    public var lastBox: NRect; public var lastSeen: Double
    public init(guess: ObjectGuess?, detectorLabel: String?, box: NRect, time: Double)
    public mutating func remember(_ embedding: [Float], box: NRect, at time: Double)
}
public enum ReIdentifier {
    /// Meilleur candidat au-dessus du seuil (bonus si même classe détecteur, malus sinon) ; nil sinon.
    public static func match(_ memory: TargetMemory, candidates: [ReIDCandidate], minSimilarity: Double = 0.78) -> (candidate: ReIDCandidate, similarity: Double)?
}

// PinchTargeting.swift
public struct HandRegion: Equatable, Sendable {
    public init(pose: HandPose)                // boîte englobante des articulations, agrandie de 15 %
    public var box: NRect
    public func coverage(of rect: NRect) -> Double   // fraction de `rect` couverte par la main
}
public enum PinchTargeter {
    public static func aimPoint(_ pose: HandPose) -> NPoint?          // milieu pouce-index
    public static func readiness(_ pose: HandPose) -> Double           // 0 main ouverte … 1 doigts joints (normalisé par la taille de la main)
    /// Objet visé : exclut « person » et les boîtes couvertes ≥ 50 % par une main ; préfère la plus petite boîte
    /// contenant le point, sinon la plus proche dans `radius`.
    public static func target(point: NPoint, tracks: [ObjectTrack], hands: [HandRegion], radius: Double = 0.10) -> ObjectTrack?
    public static func negativePoints(_ pose: HandPose) -> [NPoint]   // ≤ 8 points (bouts des doigts, jointures) pour SAM
}

// Performance.swift
public struct StageStats: Codable, Equatable, Sendable { public var name: String; public var last: Double; public var p50: Double; public var p95: Double; public var count: Int }
public enum LoadLevel: String, Codable, Sendable { case full, reduced, minimal }
public struct StagePlan: Equatable, Sendable { public var detectorInterval: Int; public var embeddingsPerFrame: Int; public var segmentationAllowed: Bool }
public struct PerfSnapshot: Codable, Equatable, Sendable { public var stages: [StageStats]; public var level: LoadLevel; public var advice: [String] }
public final class PerfMonitor {
    public init(window: Int = 120)
    public func record(_ stage: String, milliseconds: Double)
    public func snapshot(level: LoadLevel) -> PerfSnapshot     // conseils en français (ex. « SigLIP lent : 1 recadrage/image »)
}
public struct PerfScheduler: Sendable {
    public init(targetFrameMs: Double = 66)
    /// thermal : 0 nominal … 3 critique. Plein régime si tout tient dans le budget, réduit sinon.
    public mutating func plan(thermal: Int, recentFrameMs: Double) -> (plan: StagePlan, level: LoadLevel)
}
```
- `YOLOXDecoder` : `public var proposalObjectness: Double? = nil`. Si défini, une ancre dont la meilleure classe
  reste sous `scoreThreshold` mais dont l'objectness ≥ `proposalObjectness` donne une `Detection(classIndex: -1,
  label: "object", score: objectness, …)` ; NMS entre elles, supprimées si IoU > 0.5 avec une détection classée,
  ≤ 8 propositions. `COCO.isLabel("object") == false`.
- `SelectionContext` gagne `public var guess: ObjectGuess? = nil` (paramètre par défaut dans l'init). Quand il est
  présent, l'assistant l'utilise (nom, article, usage, alternatives si confiance basse) à la place de `labels`.
- `KnowledgeBase` : `public func fiche(for guess: ObjectGuess) -> ObjectFiche?`.

## Perception v0.3 (NexusVision/Perception)

```swift
struct EmbeddingRequest { var key: Int; var box: NRect }                     // key = id de piste (ou de demande)
struct EmbeddingOutput { var key: Int; var box: NRect; var vector: [Float] } // 768, normalisé
struct SegmentationOutput {
    var id: Int; var box: NRect          // boîte serrée du masque (repère image normalisé haut-gauche)
    var contour: [NPoint]                // fermé, ≤ 160 points, vide = échec
    var score: Double; var source: String  // "sam2" | "vision"
    var milliseconds: Double
}
struct StageTimings { var hands = 0.0, detector = 0.0, embedding = 0.0, segmentation = 0.0, total = 0.0 } // ms, 0 = non exécuté
// FrameResult gagne (valeurs par défaut) :
//   var embeddings: [EmbeddingOutput] = []
//   var segmentation: SegmentationOutput? = nil
//   var timings = StageTimings()
// et `detections` contient aussi les propositions (classIndex == -1, label "object").
// VisionProcessor gagne :
//   var embedderAvailable: Bool { get }; var segmenterAvailable: Bool { get }; var modelStatus: String { get }
//   var detectorInterval: Int { get set }          // 1…3 (ordonnanceur)
//   var maxEmbeddingsPerFrame: Int { get set }     // 0…3
//   func requestEmbeddings(_ requests: [EmbeddingRequest])   // remplace la file d'attente ; servis au fil des images
//   func requestSegmentation(box: NRect?, positives: [NPoint], negatives: [NPoint]) -> Int
//   requestContour(box:point:) reste (implémenté via la segmentation, résultat aussi dans `contour`)
```
- Les trois modèles Core ML tournent sur la même file sérialisée (`detectorQueue`), `computeUnits = .all`.
- Recadrage SigLIP : carré autour de la boîte agrandie de 15 %, borné à l'image, complété en gris, 224×224 RGB.
- SAM 2 : encode un recadrage carré autour de la boîte (×1.6) ou du point (35 % du petit côté) ; prompt boîte +
  points positifs/négatifs ; meilleur des 3 masques ; contour → repère image complet.
- Mode photo et `processStill` passent par le même chemin.

## App v0.3 (NexusVision/App) — surface utilisée par l'interface

Types (fichier `App/SceneModels.swift`) :
```swift
struct SceneObject: Identifiable, Equatable {
    let id: Int                 // id de piste
    var box: NRect
    var name: String            // « Mug », « Chargeur de téléphone », « Objet » si inconnu
    var category: String?
    var confidence: Double      // 0…1
    var source: LabelSource     // NexusCore
    var isPending: Bool         // nom précis en cours de calcul (affiche le nom détecteur ou « … »)
    var isSelected: Bool
    var isHovered: Bool         // visé par une main prête à pincer
}
enum SelectionPhase: Equatable { case tracking, searching(since: Double), reacquired }
struct SelectionInfo: Equatable {
    var trackID: Int?; var box: NRect?
    var name: String; var article: String; var category: String?; var usage: String?
    var confidence: Double; var source: LabelSource
    var alternatives: [String]          // 0…3 autres noms possibles
    var contour: [NPoint]               // repère image normalisé haut-gauche
    var phase: SelectionPhase
}
struct TeachingState: Equatable { var name: String; var progress: Double; var message: String }
struct TaughtObjectSummary: Identifiable, Equatable { var id: String; var name: String; var samples: Int }
```
AppModel ajoute (et garde tout l'existant) :
```swift
@Published private(set) var sceneObjects: [SceneObject]
@Published private(set) var selection: SelectionInfo?
@Published private(set) var hoveredObjectID: Int?
@Published private(set) var pinchReadiness: Double          // main la plus prête, 0…1
@Published private(set) var aimPoint: NPoint?                // point visé par la main prête
@Published private(set) var perf: PerfSnapshot
@Published private(set) var recognitionStatus: String       // « SigLIP 2 · 1 312 objets · SAM 2 »
@Published private(set) var teaching: TeachingState?
@Published private(set) var taughtObjects: [TaughtObjectSummary]
@Published var showPerformance: Bool                         // persisté
func startTeaching(name: String)        // sur la sélection courante ; refuse (toast) sans sélection
func cancelTeaching()
func correctSelection(name: String)     // « Ce n'est pas ça » → apprend ce nom à partir des vecteurs déjà vus
func deleteTaughtObject(id: String); func deleteAllTaughtObjects()
```
Les objets appris sont stockés **uniquement sur l'appareil** (`Application Support/TaughtObjects.json`, vecteurs
seulement, aucune image), supprimables dans les réglages.

Arguments de lancement CI : `-NexusSelectPoint x,y` (sélection simulée au point normalisé après 3 s, en mode photo).
Le JSON de diagnostic gagne `sceneObjects`, `selection` (avec nombre de points de contour, source du contour),
`perf`, `recognitionStatus`.
