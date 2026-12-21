# Nexus Vision v0.5 — Lot 3 « Regard » : précision, calibration, suivi

Statut : **prototype non compilé localement, non mesuré sur appareil**. Les algorithmes ont été vérifiés sur
des simulations (portages Python et tests XCTest synthétiques) ; aucune valeur de ce document n'est une mesure
sur iPad ou iPhone, sauf mention contraire. La compilation n'est possible que sur GitHub Actions.

Retour utilisateur v0.4 : « pas très précis… ça ne vient pas exactement là où je regarde », « il faut un truc
qui calibre mieux ». Appareils : iPad Pro M4 11" (iOS 26, caméra avant sur le grand côté en paysage) et
iPhone 12.

## 1. Sources d'erreur analysées

| Source | Effet attendu en v0.4 | Traitement v0.5 |
|---|---|---|
| **Modèle de calibration** : une seule affine 2D sur le point d'intersection écran (5 points) | Mélange gain de l'œil et gain de la tête : dès que la tête bouge ou que la distance change, le point « dépasse ». Simulation : 0,4–0,75° dans la pose de calibration, **4–6° après un petit mouvement de tête (±5°) ou de distance (38 → 30 cm)** | Correction **angulaire** de la direction de l'œil dans le repère de la tête (yaw, pitch), puis géométrie exacte (position des yeux + rotation de la tête + plan de l'écran). Invariant à la distance et à la pose par construction. Simulation : < 0,8° après le même mouvement |
| **Position de la caméra** : v0.4 supposait la caméra arrière au milieu du bord haut | Sur iPad Pro 11" M4 la caméra arrière est derrière le coin haut-droit vu de face (≈ 7 cm du milieu en portrait) : biais constant que la calibration affine compensait mal hors des 5 points | `GazeDeviceGeometry` : taille physique de l'écran et décalage de la caméra par modèle (identifiant machine ou définition native), conversions pour les 4 orientations, points ↔ mètres depuis les bornes réelles (zoom d'affichage) |
| **Fenêtre ≠ écran** (Stage Manager, Split View) | Décalage égal à la position de la fenêtre | Origine de la fenêtre convertie dans le repère de l'écran, cadre global des vues de superposition et de calibration |
| **Bruit du lookAtPoint ARKit** (~0,5–1° image à image, dépend de la lumière) | Point qui tremble | Stabilisateur (fixation = moyenne, saccade = saut immédiat, poursuite = filtre 1 €) avec seuils **en degrés** et seuil de fixation adapté au bruit mesuré |
| **Clignements partiels** | Biais vertical (pitch) pendant la fermeture | Images à paupières > 0,45 écartées de la calibration et de l'affinage |
| **Distance visage ↔ appareil** | Erreur angulaire constante ⇒ erreur en cm proportionnelle à la distance ; trop près, ARKit perd l'œil ; trop loin, le visage est petit | Placement guidé (fourchette iPad 30–45 cm idéal, 25–55 accepté ; iPhone 25–40 / 20–50) ; distance enregistrée avec la calibration ; incertitude gonflée si l'usage s'éloigne de cette distance |
| **Caméra avant sur le côté** (iPad en portrait) | Visage vu de biais : estimation moins fiable | Conseil : tenir l'iPad en paysage, caméra avant en haut ; calibration mémorisée **par orientation** |
| **Lumière** | Moins de points du visage, plus de bruit | Estimation de lumière ARKit activée ; indice « peu de lumière » |
| **Mode scène : parallaxe yeux / caméra arrière** | ≈ 2,3° à 1 m pour un écart de 8 cm, si la profondeur est la valeur par défaut (2 m) | Direction corrigée par la calibration écran avant profondeur/raycast ; incertitude majorée quand la profondeur est « 2 m par défaut » ; correction « fixer un objet puis le toucher » (v0.4) conservée |
| **Latence** | Publication bridée par `t - last >= 1/30` (flottant à la limite → ~20 Hz) + animation 0,05 s du point | Publication jusqu'à 60 Hz (seuil 0,9/60), point sans animation ajoutée |
| **Qualité affichée optimiste** | RMS d'apprentissage sur 5 points | Validation croisée (un point laissé de côté) + **vérification sur 5 autres cibles** affichée en degrés et en cm |
| **Filtre 1 € en unités normalisées anisotropes** | Lissage différent en x et y | Filtre en degrés (unités converties par `unitsPerDegree`) |
| **Cible = point du regard** | Une petite erreur fait tomber à côté d'un petit objet | Magnétisme probabiliste sur les objets suivis + temporisation sur l'objet, cercle d'incertitude visible |

## 2. Conception

### Repères
- **D (appareil)** : origine centre optique de la caméra arrière, x vers la droite, y vers le bas de l'interface,
  z vers l'intérieur de l'écran (s'éloigne de l'utilisateur ; les yeux ont z < 0). `D = A · c` avec A construit
  depuis `screenAxes` (rotation propre).
- **S (écran)** : points, origine en haut à gauche de l'écran physique, orientation d'interface.
- **H (tête)** : repère d'`ARFaceAnchor`, normalisé pour que +z pointe vers l'écran.

### Chaîne (mode écran)
1. `GazeCameraSource` construit une `GazeObservation` (yeux, rotation tête, direction brute dans la tête, clignement).
2. `GazeAngularModel.correct` : résidu (vrai − brut) de yaw / pitch = régression ridge sur
   `[1, y, p, y², p², y·p, yawTête, pitchTête]` (échelle 0,35 rad), nombre de termes 1 / 3 / 8 selon le nombre
   d'échantillons, λ choisi par validation croisée, repondération de Huber (3 itérations, ≤ 1/3 rejeté),
   correction bornée à ±25°.
3. Intersection exacte avec le plan de l'écran → point S → point de la vue.
4. `GazeStabilizer` : saccade > 3° confirmée à l'image suivante ; image isolée aberrante ignorée ; fixation
   (rayon RMS ≤ seuil adaptatif 1–2°, ≥ 0,12 s) = moyenne des 0,3 dernières secondes ; sinon filtre 1 €
   (minCutoff 0,8, beta 0,15).
5. `GazeMagnet` : probabilité a posteriori de chaque objet suivi (vraisemblance gaussienne du regard dans la
   boîte, fond uniforme, bonus ×2 à l'objet courant), entrée à 0,5, maintien à 0,2, délais de bascule 0,15 s
   et de perte 0,35 s.
6. `DwellSelector` (v0.4) sur l'objet choisi, ou regarder + pincer / cligner.

Incertitude : σ = √(σ_calib² + tremblement²), σ_calib = précision / 1,25 (≈ 4–5° sans calibration), majorée
loin de la distance de calibration, en mode scène et si le placement est mauvais. Cercle affiché = 1,5 σ
(~2 chances sur 3).

### Calibration guidée
1. **Placement** (`GazePlacement`, `GazePlacementPanel`) : jauge de distance en direct avec zone idéale,
   schéma de centrage, tête face à l'écran (≤ 15°), tête droite (≤ 12°), lumière (≥ 120 lm). Le bouton
   « Commencer » s'allume après 1 s de placement correct ; « Commencer quand même » reste possible.
   Justification de la fourchette : en deçà de ~25 cm le visage sort du champ TrueDepth et les yeux sont
   vus de trop près ; au-delà de ~50 cm (iPad) l'œil occupe peu de pixels et 1° d'erreur coûte > 0,9 cm.
   30–45 cm correspond à la tenue habituelle d'une tablette. **Hypothèse à vérifier** (protocole §6).
2. **9 ou 13 cibles** (`GazeCalibrationProcedure`, `GazeFixationCollector`) : 0,3 s de saccade ignorée,
   attente d'un regard stable (rayon ≤ 0,9° sur 0,2 s, tolérance relâchée ×2 après 1,5 s), collecte 0,8 s
   des images à ≤ 2° du centre de fixation, saccade pendant la collecte ⇒ recommence, abandon à 4,5 s. L'anneau
   ne se remplit que pendant la collecte.
3. **Vérification** sur 5 cibles différentes (affichées en menthe) : erreur moyenne, pire point (p95), en
   degrés et en cm à la distance mesurée. Peut être passée (précision alors « estimée » par validation croisée).
4. **Résultat** : pastilles des points de calibration (vert / ambre / rouge) touchables pour **refaire un
   point**, flèches cible → estimé des points de vérification ; « Enregistrer », « Revérifier », « Tout refaire ».
   Échec (< 6 points acquis) : « Reprendre les points manquants ».
5. **Stockage** : `GazeCalibrationStore` (clé `nexus.gaze.calibrations.v2`), un enregistrement par orientation
   d'écran, uniquement coefficients + erreurs + distance moyenne + compteurs + dates. Effaçable (réglages,
   retrait du consentement). L'ancienne clé v1 ne garde plus que la correction « scène » ; ses entrées écran
   (format v0.4 incompatible) sont oubliées.

### Affinage implicite (désactivable : « Affiner pendant l'usage »)
- **Toucher** d'un objet en mode Regard / écran : les observations stables 0,5 → 0,1 s avant le toucher
  (dispersion ≤ 2,5°) donnent un échantillon (poids 0,5) dont la cible est le point touché.
- **Pincement de confirmation** sur un **petit** objet (≤ 3 σ) : centre de l'objet, poids 0,35.
- Échantillon refusé si l'erreur actuelle dépasse 8° (l'utilisateur ne regardait pas ce qu'il a touché).
- `GazeImplicitRefiner` : 30 échantillons max (FIFO), mémoire vive. Avec les points de calibration de la
  session : réajustement accepté seulement s'il ne dégrade pas ces points (≤ +15 % + 0,2°). Sans eux (après
  redémarrage) : ancrage fort sur le modèle courant, changement ≤ 3°, doit améliorer. Sans calibration du tout :
  première correction créée après 6 échantillons si la validation croisée < 4° (précision marquée « estimée »).
- Seuls les coefficients mis à jour sont persistés ; les échantillons sont purgés à l'arrêt, en arrière-plan,
  à l'effacement et au retrait du consentement.

## 3. Fichiers

### Créés (lot Regard)
- `NexusCore/Sources/NexusCore/GazeGeometry.swift` — vecteurs / matrices, `GazeObservation`, orientations,
  `GazeDeviceGeometry` (iPad Pro 11" M4, iPhone 12, générique).
- `NexusCore/Sources/NexusCore/GazeModel.swift` — échantillons angulaires, `GazeAngularModel`, ajustement ridge
  robuste + validation croisée, statistiques, `GazeValidationResult`, `GazeCalibrationRecord` /
  `GazeCalibrationStore`.
- `NexusCore/Sources/NexusCore/GazeFiltering.swift` — collecteur de fixation, procédure de calibration,
  stabilisateur, magnétisme, placement + badge, fenêtre d'observations, affinage implicite.
- `NexusCore/Tests/NexusCoreTests/GazeV05Tests.swift` — 35 tests (voir §4).
- `docs/v05/regard.md` (ce document).

### Modifiés (fichiers du lot Regard)
- `NexusVision/Perception/GazeCameraSource.swift` — observation dans D, lumière, pixels/degré,
  `directionModel` (correction en mode scène), estimation de lumière activée.
- `NexusVision/App/GazeService.swift` — réécrit autour de la nouvelle chaîne ; **API v0.4 conservée**
  (toutes les propriétés et méthodes utilisées par AppModel / ContentView / SettingsView). Ajouts :
  `calibrationUI`, `uncertaintyRadius`, `placementIssue`, `accuracyText`, `accuracyDegrees`,
  `implicitSampleCount`, `currentDistance`, `implicitRefinementEnabled`, `calibrationPointCount`,
  `faceUpdateRate`, `deviceName`, `forceScreenCalibrationOnce`, `viewportChanged(_:origin:)`,
  `calibrationViewportChanged(_:)`, `noteTouchSelection(imagePoint:)`, `beginCalibrationTargets()`,
  `redoCalibrationPoint(_:)`, `resumeMissingCalibrationPoints()`, `restartValidation()`, `skipValidation()`,
  `restartCalibration()`, `saveCalibration()`. Type `GazeCalibrationStep` (v0.4, non utilisé ailleurs) supprimé,
  remplacé par `GazeCalibrationUI` / `GazeCalibrationReview`.
- `NexusVision/UI/GazeViews.swift` — superposition (cercle d'incertitude, sans animation du point, cadre global),
  badge (placement, précision), calibration guidée complète, panneau de placement, section de réglages
  (9 / 13 points, précision, « Affiner pendant l'usage », « Recalibrer l'écran » en mode scène).

### Modifications EXACTES dans les fichiers partagés (toutes marquées `// v0.5 regard`)
1. `NexusVision/UI/ContentView.swift` — gestionnaire de toucher de l'aperçu, **1 ligne ajoutée** avant
   `model.selectAt(normalized: p)` :
   `model.gaze.noteTouchSelection(imagePoint: p) // v0.5 regard : …` (sans effet hors mode Regard).
2. `NexusVision/App/Diagnostics.swift` — `struct DiagnosticGaze` : **5 champs optionnels ajoutés à la fin**,
   avec valeur par défaut (l'initialiseur existant reste valide) : `accuracyDeg: Double?`,
   `placementIssue: String?`, `implicitSamples: Int?`, `faceUpdateHz: Double?`, `device: String?`.
3. `NexusVision/App/AppModel.swift` — bloc du rapport de diagnostic, **5 lignes ajoutées** juste après
   l'appel `DiagnosticGaze(...)` (`gazeReport?.accuracyDeg = gaze.accuracyDegrees`, etc.).

Aucune modification de `HUDChrome.swift`, `SettingsView.swift`, `project.yml`, `.github/workflows/ios.yml`
(les nouveaux fichiers sont inclus automatiquement : sources de `NexusVision/` et du paquet NexusCore).

## 4. Ce qui est vérifié / ce qui ne l'est pas

Vérifié **par simulation uniquement** (modèle d'erreur ARKit synthétique : gain 0,72 en yaw, 0,62 en pitch,
biais 2–3°, termes croisés, bruit 1°) :
- ajustement : apprentissage 0,25°, validation croisée 0,73°, vérification 0,1–0,9° ; nouvelle pose de tête
  et distance < 0,8° (affine v0.4 : 4–6°) ; sans bruit < 0,07° ;
- point aberrant (+6°) rejeté seul ; correction bornée pour un modèle aberrant ;
- collecteur : saccade ignorée, fin en 1,3 s ; clignements ignorés ; regard ailleurs → recommence ; bruit 3° ou
  visage absent → abandon à 4,5 s ;
- stabilisateur : tremblement 0,7° → 0,14° en fixation ; saut à la 2ᵉ image d'une saccade ; poursuite 8°/s
  avec retard moyen < 1,2° ;
- magnétisme, hystérésis, boîtes minuscules ; placement et badge ; stockage (aucune clé de mesure du visage
  dans le JSON) ; affinage : biais de 1,5–3,5° divisé par ≥ 2 avec changement ≤ 3°.

Ces tests XCTest (`swift test` en CI) n'ont **pas** été exécutés localement (pas de Swift sous Windows).

**Non vérifié** : compilation de l'app (seulement relecture et contrôle par grep des symboles), précision réelle,
cadence réelle du visage (`faceUpdateHz` en diagnostic), géométrie physique des appareils (dimensions et
position des caméras = **hypothèses** de fiches techniques), comportement avec lunettes, chaleur et batterie.

## 5. Précision attendue (hypothèse, pas un fait)

Littérature et retours sur ARKit lookAtPoint : erreur typique 2–4° sans calibration personnelle, 1–2° avec.
Hypothèse v0.5 après calibration 9 points et bon placement : **1,5–2,5° en vérification**, soit ≈ 1–1,7 cm à
38 cm sur iPad ; moins bon avec des lunettes, à faible lumière, ou loin de la distance de calibration. En mode
scène : plusieurs degrés (dépend de la profondeur). Le magnétisme rend la sélection fiable sur des objets
d'au moins ~2 σ, pas en dessous.

## 6. Protocole d'essai sur appareil

1. iPad en paysage, caméra avant en haut, 35 cm, lumière intérieure normale : calibration 9 points + vérification.
   Noter l'erreur moyenne, le p95, la distance affichée. Recommencer 3 fois (répétabilité).
2. Même chose à 30 cm et 45 cm, puis **réutiliser** la calibration de 35 cm à 30 et 45 cm (« Revérifier »
   seulement) : l'erreur ne doit pas augmenter de plus de ~0,5°.
3. Tourner la tête de ±10° en gardant les yeux sur une cible fixe : le point doit rester sur la cible
   (v0.4 dérivait).
4. Portrait (caméra avant sur le côté) vs paysage ; 13 points vs 9 points.
5. Avec et sans lunettes (calibrer avec celles portées à l'usage).
6. iPhone 12 à 30 cm.
7. Diagnostic : `faceUpdateHz` (attendu 30–60), confiance, badge de placement ; chronométrer la calibration
   complète (attendu 20–30 s).
8. Usage 10 min en mode écran avec « Affiner pendant l'usage » : toucher une dizaine d'objets, puis
   « Revérifier » : la précision ne doit pas se dégrader.
9. Latence perçue (le point suit-il les saccades sans traîner ?), stabilité en fixation, sélection par
   temporisation sur petits / gros objets, faux déclenchements.
10. Chaleur et batterie sur 15 min (ARKit monde + visage + profondeur).
11. Mode avion, refus du consentement, passage en arrière-plan (arrêt immédiat, rien de conservé hors coefficients).

## 7. Risques

- **Compilation** (non compilé) : erreurs de typage possibles dans `GazeService.swift` / `GazeViews.swift`
  (gros fichiers réécrits) ; NexusCore est en Swift pur et couvert par les tests, plus sûr. Corriger au premier
  passage de CI.
- **Géométrie** : si la position réelle de la caméra arrière ou la taille de l'écran diffère des hypothèses,
  biais constant — largement absorbé par le terme constant de la calibration, mais pas totalement en cas de
  mouvement. Appareils non reconnus : modèle générique (caméra en haut à droite supposée).
- **Signe des axes** du repère D (`screenAxes`) : une erreur de signe serait visible immédiatement (point miroir) ;
  la calibration ne la corrigerait pas entièrement. Premier test à faire.
- **Cadence du visage** : si ARKit ne met à jour le visage qu'à 30 Hz en mode monde + visage, la collecte et la
  fixation restent valides (seuils en temps), mais la latence est plus grande.
- **Affinage implicite** : un utilisateur qui touche sans regarder pourrait dégrader la calibration ; bornes
  (8°, 3°, contrôle sur les points de calibration) et désactivation possible.
- **Mode scène** : la correction apprise sur l'écran (vergence proche) n'est qu'approchée pour des objets lointains.
- **Vie privée** : aucune image ni mesure du visage n'est stockée ; les diagnostics ne contiennent ni point regardé
  ni mesure du visage (seulement précision, cadence, type d'appareil).

## 8. Intégration (coordinateur)

- Fusionner les 3 petites modifications partagées (§3) : elles sont additives ; en cas de conflit, réappliquer
  les lignes marquées `// v0.5 regard`.
- Lancer la CI (`swift test` NexusCore puis build iOS) et corriger les éventuelles erreurs de compilation.
- Si un autre lot modifie le gestionnaire de toucher de `ContentView`, conserver l'appel
  `model.gaze.noteTouchSelection(imagePoint: p)` juste avant la sélection.
- Mettre à jour `docs/ARCHITECTURE.md` (pas de section Regard aujourd'hui) si souhaité.
