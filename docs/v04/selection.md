# v0.4 — Lot « sélection » : sélection mains-libres fiable, sélection qui reste, contour qui suit

Statut : **prototype codé, non compilé localement** (pas de Mac ni de Swift sur le poste). Les tests
`NexusCore` ont été écrits mais pas exécutés ; ils passeront par la CI (`swift test`). Aucune mesure sur iPad.

## Retour terrain (iPad Pro M4, v0.3)

« Quand je sélectionne un objet, soit je pointe du doigt et ça ne marche pas, soit je pince, mais quand je lève
la main ça arrête de sélectionner. Le plus facile c'est de toucher l'écran (ce qu'il n'y aura pas en lunettes). »
« Le contour ne capte pas très bien l'objet, même au ralenti. »

## 1. Diagnostic (lecture du code v0.3)

Pourquoi la sélection « s'arrête » quand la main se lève ou s'en va : plusieurs causes s'additionnent.

1. **Pincement de secours déclenché par accident.** `AppModel.checkReadinessPinch` déclenchait un pincement après
   seulement **2 images** où la préparation pouce-index dépassait 0,85 (rapport pouce-index / taille de main ≤ 0,25).
   Quand la main bouge, se tourne ou sort du champ par le bas, les bouts du pouce et de l'index se superposent en 2D
   ou sont mal estimés par Vision : 2 images suffisent (≈ 0,13 s à 15 i/s). La main était réarmée dès que les doigts
   s'écartaient (< 0,5), donc « relâcher puis baisser la main » produisait souvent un second pincement.
   Le garde-fou `lastPinchAt` (0,8 s) ne protégeait pas au-delà.
2. **Un pincement sur une zone vide remplaçait la sélection.** `handlePinch` → `coordinator.select(point:)` : sans
   piste sous le point, une segmentation SAM 2 était demandée au point visé ; le masque renvoyé (bout de table, mur,
   manche, la main elle-même) devenait une **nouvelle** sélection (`createSelection` → `replaceSelection`). Le
   pincement accidentel de 1. tombait justement sur une zone vide (la main est en train de partir).
   Pendant l'attente, `pending` bloquait aussi les recalculs de contour.
3. **La main qui pince cache l'objet → piste supprimée → « hors champ ».** Le pincement se fait DEVANT l'objet :
   le détecteur ne le voit plus, sa piste est supprimée après 0,7 s (`ObjectTracker.maxMissedTime`), la sélection
   passait aussitôt en `.searching` (« hors champ, recherche… », pointillés).
4. **La ré-identification échouait ensuite.** Quand la main part, l'objet réapparaît sous une **nouvelle** piste.
   Les vecteurs SigLIP mémorisés pour la ré-identification avaient été calculés pendant que la main couvrait
   l'objet (recadrage « objet + main ») : similarité < 0,78 avec l'objet seul → jamais retrouvé, puis « introuvable ».
   Sans vecteur, seule la même classe COCO à la même place était acceptée (rien pour une proposition sans classe).
5. **Le suivi Vision s'accrochait à la main.** Pour un objet hors vocabulaire du détecteur (sélection par masque),
   la boîte est suivie par `VNTrackObjectRequest` (corrélation d'apparence). La main qui passe devant, plus
   contrastée, « emporte » la boîte : la sélection suivait la main hors du champ puis était perdue.
6. **Pointer du doigt n'était pas implémenté** : le geste « pointer » ne servait qu'au réticule.

Contour (« ne capte pas bien l'objet ») :

7. Le contour d'un recalcul était recalé sur la boîte de l'image **précédente** (appliqué avant la mise à jour de la
   boîte) : décalage d'une image, visible en mouvement.
8. Recalcul toutes les 1,5 s seulement, sans tenir compte des changements de forme de la boîte ; nouveau contour
   affiché d'un coup (saut) ; recalculs acceptés même quand la main couvrait l'objet (masque de la main ou de
   l'objet amputé) ou quand le masque ne correspondait pas à la boîte suivie (fond).

## 2. Ce qui est fait

### Pincement « appuyer-maintenir » (`PinchHoldTracker`, NexusCore)
- Sélection seulement après **0,35 s** de doigts joints au même endroit (dérive ≤ 0,06 du point visé ; au-delà le
  maintien repart de zéro au nouveau point : une main qui bouge ne sélectionne jamais).
- Un pincement fugace ou accidentel est ignoré. Hystérésis : joint ≥ 0,85, maintenu ≥ 0,65, relâché < 0,5.
- **Armement** : une main doit avoir été vue doigts écartés avant de pouvoir pincer (une main qui entre dans le champ
  déjà « pincée » ne déclenche rien) ; après un déclenchement, il faut relâcher pour recommencer.
- Poing et main ouverte ne pincent jamais. Trou d'images > 0,3 s : le maintien repart de zéro.
- Anneau de progression autour du point visé (se remplit en 0,35 s), retour haptique léger au début, « clic » à la
  sélection.
- Les évènements bruts `HandEvent.pinchBegan` du suivi des mains **ne sélectionnent plus rien** ; le pincement de
  secours `checkReadinessPinch` est supprimé (remplacé par le seuil de préparation dans `PinchSample`).

### Pointer du doigt (`PointingTargeter`, `PointingDwell`, NexusCore)
- Index tendu : geste stabilisé `.point`, ou (classifieur hésitant `.none`) index tendu + majeur et annulaire repliés
  + doigts non joints.
- Rayon 2D : axe principal des articulations de l'index (MCP, PIP, DIP, bout), orienté base → bout, prolongé dans
  l'image ; angles calculés en repère isotrope (x × largeur/hauteur). Index trop court (< 0,35 × taille de main) :
  pas de rayon.
- Cible, dans l'ordre : (1) **bout du doigt SUR un objet** (main devant l'objet ; objet ≤ 20 % de l'image ou main pas
  entièrement dedans) → point visé = bout du doigt ; (2) premier objet traversé devant le doigt, un objet qui en
  contient un autre traversé est écarté (la tasse plutôt que la table) ; (3) à défaut, le fond qui contient le doigt ;
  (4) à défaut, l'objet le plus proche du rayon dans un cône de ±7°. Mains (boîtes « main ») et personnes exclues.
- Surbrillance de l'objet visé + jauge autour du point visé ; sélection après **0,8 s** stables sur le même objet
  (perte de la cible ≤ 0,2 s tolérée). L'objet déjà sélectionné n'est pas re-sélectionné (pas de jauge).
- Rayon visible discret (pointillés blancs du bout du doigt à l'objet, ou au bord de l'image).
- Note lunettes : avec une caméra près de l'œil, on vise naturellement « œil → bout du doigt », donc l'objet est
  sous le bout du doigt dans l'image : c'est le cas (1). Sur l'iPad (caméra loin de l'œil), le rayon du doigt (2–4).

### Sélection verrouillée (`SelectionLock`, NexusCore + `SceneCoordinator`)
La sélection ne change que par : pincer/pointer un **autre** objet, toucher un objet, « × » / effacer, commande
vocale ou texte existante.
- Pincement maintenu sur une zone **sans objet** quand une sélection existe : retour « Rien ici · sélection gardée »
  (anneau ambre), sélection inchangée. Sans sélection : comme avant, segmentation sous le point.
- Le **toucher** garde le comportement v0.3 (toucher une zone vide segmente et peut remplacer la sélection : geste
  délibéré et précis).
- **Main qui passe devant / piste supprimée** : la boîte est **gelée** à la dernière position (phase `.tracking`,
  contour toujours affiché) ; reprise immédiate par une piste compatible à la même place (IoU ≥ 0,35, même classe ou
  sans classe, jamais une boîte « main ») ; délai de grâce 4 s si une main couvrait l'objet, 0,6 s sinon, puis
  seulement « hors champ » (ré-identification comme avant).
- **Suivi accroché à la main** (`isHandDrift` : nouvelle boîte qui ressemble à une main, IoU ≥ 0,5, et s'est déplacée
  de plus d'¼ de sa taille) : la boîte n'est pas suivie ; suivi Vision arrêté puis relancé sur la dernière boîte quand
  la main quitte l'objet (couverture < 10 %) ; piste du détecteur lâchée après 1 s de glissement. Désactivé pendant
  l'apprentissage (l'objet est alors tenu en main).
- Mémoire de ré-identification : les recadrages couverts à ≥ 60 % par une main ne sont plus mémorisés (sauf
  apprentissage ou mémoire vide). Les votes de nom continuent (objet tenu en main = cas d'usage principal).
- Ré-identification : à défaut de correspondance des vecteurs, dans les 5 premières secondes, une piste compatible à
  la dernière position (IoU ≥ 0,4).
- La main qui a pincé sort du champ : rien ne change pour la sélection.

### Contour qui suit (`ContourFollower`, `ContourMath`, NexusCore + `SceneCoordinator`)
- Le dernier contour est rééchantillonné (96 points) et exprimé **relativement à la boîte suivie de l'image où le
  masque a été calculé** (corrige le décalage d'une image) ; il suit la boîte (translation + échelle) entre deux
  segmentations, au lieu d'être figé ou de disparaître.
- Recalcul toutes les **1 s**, ou dès 0,35 s si la boîte a changé de forme (largeur/hauteur hors ×0,8…×1,25) ou s'est
  déplacée de plus de la moitié de sa taille. Contour introuvable après 4 essais : un essai toutes les 3 s.
- Prompt SAM : boîte suivie + point central positif (+ point visé s'il est bien intérieur ; à la sélection, le point
  visé seul comme en v0.3) + articulations des mains proches en négatif (pointage : bout et DIP de l'index en plus).
- Pas de recalcul quand une main couvre ≥ 40 % de l'objet (l'ancien contour suit la boîte) ni pendant une occlusion.
- Masque refusé (ancien contour gardé) s'il est vide, > 85 % de l'image ou d'IoU < 0,3 avec la boîte suivie.
- **Fondu de 0,25 s** (smoothstep) entre l'ancien et le nouveau contour, points alignés (décalage circulaire / sens)
  pour éviter qu'il « tourne » : plus de saut.
- Repli Vision inchangé : `SceneCoordinator` ne fait que consommer `SegmentationData` (SAM 2 ou Vision) ; un échec de
  SAM (masque vide, cas du simulateur CI) laisse la perception utiliser son repli, comme avant.
- L'ordonnanceur garde la main : `segmentationAllowed == false` → plus de recalcul périodique (sauf contour absent).

## 3. API publique ajoutée (NexusCore, Foundation seulement)

`NexusCore/Sources/NexusCore/SelectionGestures.swift` :
```swift
public struct PinchHoldConfig: Equatable, Sendable {      // holdDuration 0.35, pressReadiness 0.85, keepReadiness 0.65,
    public init() }                                        // releaseReadiness 0.5, maxDrift 0.06, maxFrameGap 0.3
public struct PinchSample: Equatable, Sendable {
    public var handID: Int; public var readiness: Double; public var aim: NPoint?; public var gesture: HandGesture
    public init(handID:readiness:aim:gesture:); public init(hand: TrackedHand) }
public struct PinchHoldTracker: Sendable {
    public enum Phase { case idle, holding(handID:since:origin:), waitingRelease(handID:) }
    public struct Output { handID: Int?; point: NPoint?; progress: Double; fired: Bool }
    public init(config:); public var config; public private(set) var phase; public var armedHands: Set<Int>
    public mutating func update(_ samples: [PinchSample], now: Double) -> Output
    public mutating func reset() }
public struct PointingRay { base, tip: NPoint; direction: NPoint (unitaire, isotrope); aspect: Double
    func point(at:) -> NPoint; var exitDistance; var exitPoint
    func intersection(with: NRect) -> (enter: Double, exit: Double)?; func angle(to: NRect) -> Double? }
public struct PointingTarget { trackID: Int; point: NPoint; kind: .fingertip | .ray | .cone }
public enum PointingTargeter {
    static func isPointing(_ hand: TrackedHand) -> Bool
    static func ray(_ pose: HandPose, aspect: Double = 1) -> PointingRay?
    static func target(ray:tracks:hands:coneHalfAngle:) -> PointingTarget? }
public struct PointingDwell { init(duration: 0.8, tolerance: 0.2); mutating func update(target: Int?, now:) -> (progress, fire); reset() }
public enum SelectionGestureMode: String { case idle, pinchReady, pinchHolding, pointing }
public struct SelectionGestureState: Equatable, Sendable {
    mode; handID: Int?; aim: NPoint?; readiness; progress; hoveredTrackID: Int?; rayOrigin: NPoint?; rayEnd: NPoint?
    static let idle }
public enum SelectionGestureAction: Equatable, Sendable {
    case selectTrack(trackID: Int, point: NPoint, handID: Int, byPointing: Bool)
    case nothingHere(point: NPoint, handID: Int) }
public struct SelectionGestureConfig { pinch; pinchEnabled; pointEnabled; pointDwell 0.8; showAimReadiness 0.3; hoverReadiness 0.45 }
public final class SelectionGestureEngine {
    public var config: SelectionGestureConfig
    public func update(hands:tracks:selectedTrackID:aspect:now:) -> (state: SelectionGestureState, action: SelectionGestureAction?)
    public func reset() }
public enum SelectionLock {
    static occlusionCoverage 0.2, clearCoverage 0.1, handOcclusionGrace 4, plainGrace 0.6
    static func handCoverage(of:hands:) -> Double
    static func isHandDrift(previous:candidate:hands:) -> Bool
    static func grace(occludedByHand:) -> Double
    static func compatible(_ label: String?, _ track: ObjectTrack) -> Bool
    static func rebind(lastBox:label:tracks:hands:minIoU: 0.35) -> ObjectTrack? }
```
`NexusCore/Sources/NexusCore/SelectionGesturesContour.swift` :
```swift
public enum ContourMath { resample(_:count:); align(_:to:); relative(_:to:); absolute(_:in:) }
public struct ContourFollower: Equatable, Sendable {
    init(pointCount: 96, blendDuration: 0.25); var base: NRect? { get }; var isEmpty
    mutating func setContour(_ points: [NPoint], box: NRect, now: Double)
    mutating func rebase(from: NRect, to: NRect); mutating func reset()
    func contour(in box: NRect, now: Double) -> [NPoint]; func isBlending(now:) -> Bool
    func needsRefresh(for box: NRect) -> Bool }
```
`PinchTargeting.swift` et `HandTracking.swift` : **inchangés** (leurs tests aussi).

## 4. App (fichiers de ce lot)

- `App/AppModel.swift` (parties pincement/survol/sélection/réglages seulement) :
  - `@Published private(set) var gestureState: SelectionGestureState` (nouveau) ; `pinchReadiness`, `aimPoint`,
    `hoveredObjectID` restent publiés (alimentés par le moteur) ;
  - `@Published var pointToSelect: Bool` (nouveau, persisté `nexus.pointToSelect`, défaut vrai) ; `pinchToSelect`
    pilote aussi le moteur ;
  - `PinchFeedback` gagne `caption: String?` (défaut nil) ;
  - supprimés : `readyFrames`, `firedPinchHands`, `lastPinchAt`, `updateHover`, `handleHandEvent`,
    `checkReadinessPinch`, `handlePinch` ; remplacés par `applyGestureSettings`, `updateGestures`,
    `handleGestureAction` ;
  - horloge des gestes = horloge des images (`captureTime`) ; en mode photo, l'horloge du suivi (1/15 s par passe).
- `App/SceneCoordinator.swift` : `select(trackID:point:negatives:now:)` (nouveau), `handRegions` (lecture),
  `HoverState`/`hover(hands:)` supprimés (remplacés par le moteur), cycle de vie verrouillé et contour qui suit
  (section 2). `contourRefresh` passe de 1,5 s à 1 s.
- `UI/OverlayView.swift` : rayon + jauge (pointage), anneau de progression (pincement maintenu), légende sous
  l'anneau de retour (« Rien ici · sélection gardée »). `OverlaySnapshot.gesture` (défaut `.idle`).
- `UI/ObjectLabels.swift` : consigne de l'étiquette visée selon le geste (`ChipHint`) : « Pincez et maintenez »,
  « Maintenez… », « Gardez le doigt pointé », « Pointez du doigt » (pincement désactivé).
  `ObjectChip(object:hint:)` et `ChipPlanner.estimatedSize(_:hint:metrics:)` remplacent le paramètre `pinchHint`.

Parcours préservés : toucher / encadrer (inchangés), mode démo (`-NexusDemo` : la main synthétique pointe puis pince
la tasse déjà sélectionnée → la sélection reste visible, la bouteille reste « visée »), mode photo CI
(`-NexusPhoto`/`-NexusImage` + `-NexusSelectPoint` : chemin du toucher), diagnostic (`DiagnosticPinch` toujours
rempli avec `pinchReadiness`, `aimPoint`, `hoveredObjectID`).

## 5. Branchements (fichiers que ce lot ne possède pas)

### 5.1 `NexusVision/UI/SettingsView.swift` (ligne ~211)
Remplacer :
```swift
            Toggle("Pincer pour sélectionner", isOn: $model.pinchToSelect)
```
par :
```swift
            Toggle("Pincer et maintenir pour sélectionner", isOn: $model.pinchToSelect)
            Toggle("Pointer du doigt pour sélectionner", isOn: $model.pointToSelect)
```

### 5.2 Lot « regard » (`docs/v04/gaze.md` §6.1, intégration dans AppModel)
Le branchement prévu dans `handleHandEvent(_:now:)` / `handlePinch` / `firedPinchHands` **n'existe plus**. Le
pincement qui confirme l'objet regardé doit passer par le pincement MAINTENU. Dans
`AppModel.handleGestureAction(_:now:)`, juste après la ligne
`guard phase == .running, isCapturing, analysisEnabled else { return }`, insérer :
```swift
        // Regard + pincer (lot gaze) : le pincement maintenu confirme l'objet regardé.
        if gazeActive && gaze.selectionMode == .lookAndConfirm {
            switch action {
            case .selectTrack(_, _, _, false), .nothingHere:
                if gaze.confirmSelection() { return }
            default:
                break
            }
        }
```
(Le `clearSelection()` → `gaze.selectionCleared()` du lot regard reste valable.)

### 5.3 Facultatif — `NexusVision/App/Diagnostics.swift`
Pour suivre les gestes dans le JSON : ajouter à `DiagnosticPinch` `var mode: String? = nil` et
`var progress: Double? = nil`, puis dans `AppModel` (construction de `DiagnosticPinch`, ligne
`let pinch = DiagnosticPinch(readiness: pinchReadiness, aimPoint: aimPoint, hoveredObjectID: hoveredObjectID)`) :
```swift
        var pinch = DiagnosticPinch(readiness: pinchReadiness, aimPoint: aimPoint, hoveredObjectID: hoveredObjectID)
        pinch.mode = gestureState.mode.rawValue
        pinch.progress = gestureState.progress
```

### 5.4 Facultatif — textes
`UI/ConsoleView.swift` l.116 et `UI/TeachSheet.swift` l.103 : « pincez » → « pincez (en maintenant) ou pointez ».

Info.plist : **aucune** entrée nouvelle (ni micro, ni caméra frontale, ni réseau).

## 6. Tests écrits (non exécutés localement)

`NexusCore/Tests/NexusCoreTests/SelectionGesturesTests.swift` (≈ 35 tests) :
- pincement : court ignoré ; maintenu → une seule sélection à 0,35 s puis réarmement ; main entrée déjà pincée ;
  main qui bouge ne sélectionne pas ; main qui part (pendant / après) ; poing et main ouverte ; trou d'images ;
  hystérésis ; deux mains ;
- pointage : direction du rayon (vertical, 45°), index replié, premier objet traversé (paysage et portrait), tasse
  plutôt que table, bout du doigt sur l'objet, grand fond autour de la main, cône, mains/personnes exclues,
  intersection rayon-boîte ; jauge de maintien (tolérance, un seul déclenchement, changement de cible) ;
- moteur : pincement maintenu sélectionne l'objet sous les doigts, progression visible avant, « rien ici » sur une
  zone vide, la main qui part ne produit rien, pointage 0,8 s puis jamais de re-sélection, gestes désactivés ;
- verrouillage : glissement sur la main, objet tenu non concerné, couverture, reprise à la même place (classe,
  proposition, invisible, personne, main) ;
- contour : rééchantillonnage régulier, alignement (décalage, sens), suivi de la boîte, fondu sans saut, changement
  de référence, besoin de recalcul.

## 7. Simulé / réel, et ce qui reste à mesurer sur l'iPad

- Réel (code) : moteur de gestes, verrouillage, contour qui suit — sur les vraies sorties Vision / YOLOX / SAM 2.
- Simulé : mode démo uniquement (mains et objets synthétiques, contour en ellipse).
- À mesurer (scènes autorisées, avec et sans mouvement de caméra) :
  1. pincements accidentels / 10 min de main libre (attendu : 0) ; délai perçu du pincement maintenu (0,35 s
     ressenti trop long ou trop court ?) ;
  2. taux de réussite du pointage à 0,5 m, 1 m, 2 m ; index fortement raccourci (doigt pointé vers l'avant) :
     le classifieur rend-il `.point` ? (sinon élargir `isPointing`) ;
  3. sélection conservée après : pincer puis baisser la main ; passer la main devant l'objet ; prendre l'objet en
     main et le reposer ;
  4. contour : écart visuel en mouvement lent / rapide, coût SAM 2 à 1 recalcul/s (ms, chauffe), fréquence des
     masques refusés ;
  5. latence totale geste → sélection affichée.

## 8. Limites connues

- Le rayon est 2D : un objet « derrière » un autre sur la ligne de visée est choisi selon l'ordre dans l'image,
  pas la profondeur. Pas de profondeur (LiDAR) utilisée.
- Une boîte gelée pendant une occlusion ne suit pas un mouvement de caméra (≤ 4 s avec main, ≤ 0,6 s sans).
- `isHandDrift` peut confondre un gros objet tenu en main (taille d'une main) avec la main : la boîte reste alors
  sur place jusqu'à la reprise (sauf pendant l'apprentissage, où la règle est désactivée).
- Toucher une zone vide remplace toujours la sélection (comportement v0.3 gardé volontairement).
- SAM 2 sur simulateur CI : masques vides (cause non résolue, hors lot) ; le repli Vision reste utilisé.
