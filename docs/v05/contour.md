# v0.5 — Contour qui suit instantanément + fusion des recadrages (lot 4)

Statut : **prototype non compilé localement** (pas de Mac). Algorithme de suivi vérifié numériquement sur un
portage Python fidèle ; code Swift vérifié par relecture et `grep` des signatures. Rien n'est mesuré sur appareil.
Les tests NexusCore ajoutés tournent dans la CI (`swift test`).

## 1. Diagnostic (v0.4)

Retour utilisateur : « le contour lag toujours autant : je bouge, il ne suit pas très bien l'objet ».

| Cause | Effet |
|---|---|
| SAM 2 (encodeur ~316 ms + décodeur ~70 ms en CI, VM) tournait **dans** l'image d'analyse, sur la file du détecteur, et `analyze` attendait (`group.wait()`). | Toutes les ~1 s (ou 0,35 s si la boîte change de forme), mains, détecteur, suivi et publication **gelés** pendant la segmentation ; images caméra perdues ; à-coups. |
| Ce temps gonflait `timings.total` → `PerfScheduler` passait en « réduit / minimal ». | Détecteur 1 image sur 2–3 → boîte mise à jour à 5–7,5 Hz. |
| Entre deux masques, le contour suivait la **boîte du détecteur** (translation + échelle, `ContourFollower`), boîte lissée (EMA 0,45 ≈ 0,8 image de retard), mise à jour à la cadence d'analyse (15 Hz). | Retard ≈ latence capture→résultat (40–60 ms) + EMA (~55 ms) + publication / redessin SwiftUI (≤ 33 ms) ≈ **120–180 ms** derrière l'aperçu, sans rotation ni déformation, plus les à-coups SAM. |
| Le contour était placé dans les coordonnées de l'image analysée, sans prédiction ; l'overlay ne bougeait qu'à chaque publication du modèle (TimelineView 30 Hz en pause sans animation). | Contour visiblement « en retard » sur l'image affichée. |

## 2. Conception

### 2.1 Suivi à chaque image caméra (`LiveContourEngine` + NexusCore `SparseFlow` / `LiveContour`)

1. `VisionProcessor.process` confie **chaque** image (30 i/s) à `LiveContourEngine.offer` avant le filtre de
   cadence d'analyse. Une seule image en vol sur la file `nexus.vision.contour` ; si elle est occupée, l'image est
   ignorée (jamais d'empilement).
2. Région d'intérêt = contour prédit × 1,5 (≥ 48 px), réduite d'un facteur entier pour faire ~128 px
   (hystérésis du facteur), luminance lue directement dans le tampon BGRA (aucune copie d'image gardée).
3. Coins de Shi–Tomasi **dans** le contour réduit de 15 % (pas de coin sur le bord objet/fond), zones des mains
   (agrandies de 20 %) exclues ; ≤ 48 coins, un par cellule de 10 px.
4. Translation grossière : recherche SAD (moyennes retirées) ±6 px au niveau le plus réduit de la pyramide
   (= ±24 px de la région réduite), centrée sur la prédiction à vitesse constante. Sans elle, Lucas–Kanade
   échouait sur les grands déplacements (prototype : 3/21 à 8/21 points suivis, ajustement faux).
5. Lucas–Kanade pyramidal (3 niveaux, fenêtre 11×11, ≤ 12 itérations) + contrôle aller-retour (≤ 1 px).
6. Similarité robuste (échelle + rotation + translation) : hypothèses à deux paires puis moindres carrés sur les
   paires cohérentes (seuil max(0,75 px, 0,6 × facteur)). Mesure rejetée si |ln échelle| > 0,25 ou |rotation| >
   0,3 rad par image, ou < 6 paires → forme gardée (main devant, flou).
7. `LiveContourTracker` (NexusCore, pur) accumule T(t) : repère de référence → image t (historique 3 s).
   - **Image clé** (masque SAM calculé sur l'image t_k, livré plus tard) : ramenée par T(t_k)⁻¹ dans le repère de
     référence, donc affichée directement à la position **actuelle** ; fondu smoothstep 0,2 s depuis le contour
     affiché (aucun saut).
   - **Affichage** : interpolation dans l'historique, ou prédiction à vitesse constante (≤ 0,1 s) ; l'overlay
     dessine l'instant `CACurrentMediaTime() − 40 ms` (retard de l'aperçu, réglable) à 60 Hz, sans attendre la
     publication du modèle.
   - **Politique d'images clés** (`KeyframeNeed`) : `missing` (pas encore de contour), `drift` (IoU avec la boîte
     du détecteur < 0,5 deux fois de suite), `moved` (|ln échelle| > 0,15, rotation > 0,17 rad, déplacement > 0,5
     taille depuis l'image clé), `appearance` (part de points cohérents lissée < 0,45), `stale` (> 1,2 s en
     mouvement, > 3 s immobile). `SceneCoordinator` demande alors SAM au plus toutes les 0,35 s, une seule en vol.
   - **Recalage** : IoU < 0,25 trois fois de suite → tout l'historique est recalé sur la boîte du détecteur.
     Comparaison désactivée au-delà de 1,5 taille/s (boîte lissée en retard pendant un geste rapide).
   - Plus d'image suivie depuis 0,5 s → plus de contour vivant (repli : contour publié qui suit la boîte).

### 2.2 Segmentation asynchrone

- `VisionProcessor` lance SAM 2 / Vision sur `nexus.vision.segmentation` (QoS userInitiated, priorité relative
  −8), **une en vol**, l'image retenue le temps du calcul ; le résultat est livré par l'image analysée suivante.
  `analyze` n'attend plus jamais la segmentation ; `timings.segmentation` n'entre plus dans `total` (le
  scheduler ne se dégrade plus à cause de SAM).
- `LiveContourEngine.noteSegmentation(id:captureTime:)` mémorise l'instant de l'image segmentée ;
  `SceneCoordinator` compare le masque à la boîte de **cette** image (historique 2,5 s) et l'envoie comme image
  clé avec son instant.
- Une remise à zéro (`reset`, arrêt, arrière-plan) change la génération : le résultat en vol est ignoré ; cible,
  historique et image précédente du suivi sont purgés (`liveContour.clear()`).

### 2.3 SAM 2 : vérification et diagnostic

Relecture contre `docs/models/sam2_spec.txt` (export Apple coreml-sam2 / sam2-studio) : normalisation dans le
modèle (entrée 0–255), points en pixels de l'entrée 1024 du **recadrage** (coins de boîte labels 2/3 d'abord,
positifs 1, négatifs 0), types FLOAT16 déclarés respectés (`MLArrayWriter`, conversions demi-précision
vérifiées), pas de `mask_input` / `has_mask_input` dans cet export, sortie `low_res_masks` [1,3,256,256] en logits
seuillés à 0, `scores` [1,3]. **Aucune erreur trouvée dans le chemin de l'app.** Hypothèse pour les masques vides
du simulateur (logits tous à 0 même après copie Float32, scores IoU valides) : chemin de sur-échantillonnage du
décodeur (`conv_transpose`, avertissement E5RT « Could not infer a new output shape ») ou entrées IOSurface mal
relues. Ajouts :
- détection d'une sortie **dégénérée** (logits constants ou non finis) distincte d'un masque vide ;
- relance du décodeur avec des copies contiguës de ses entrées (type déclaré), puis décodeur **CPU seul** (gardé
  s'il marche) ; sinon repli Vision ;
- unités de calcul par défaut **GPU + CPU** (le Neural Engine reste au détecteur et à SigLIP 2, qui tournent
  désormais en même temps que SAM) ; argument de lancement `-NexusSAMUnits all|gpu|ane|cpu` ;
- compteurs `SegmentationCounters` : demandes, masques SAM, vides, dégénérés, erreurs, repli Vision, échecs, durée
  moyenne, encodeur / décodeur ; affichés dans le panneau Performance et dans `modelStatus` (JSON de diagnostic).

### 2.4 Fusion des recadrages (reconnaissance)

Mesure LVIS v1 val fournie : fusionner les **probabilités** du recadrage serré et du recadrage large × 1,4 (poids
0,7) donne top-1 38,5 % contre 35,4 % pour le serré seul, sans réentraînement. La v0.4 ne suivait pas la
recette : le large était une vue d'évidence séparée (poids × 0,7, serré décru × 0,85 → rapport effectif ≈ 0,82),
le serré seul pouvait confirmer avant l'arrivée du large, et le large ne servait que ~2 images.
- `OpenVocabClassifier.fusedView(tight:wide:…, wideWeight: 0.7)` : p = (p_serré + 0,7 p_large) / 1,7 sur la
  distribution complète (mêmes biais, accord et veto du détecteur), entrées classées par probabilité fusionnée,
  familles et catégories recalculées, objets appris sur le serré. `view(...)` inchangé (code commun factorisé).
- `EmbeddingScheduler` : paire serré + large pendant les 6 premières vues de la sélection non confirmée (au lieu
  de 3) et aussi au rafraîchissement de la sélection confirmée.
- `VisionProcessor.takePendingWork` ne coupe jamais une paire (même clé consécutive) entre deux images ;
  `SceneCoordinator` fusionne la paire en **une** vue. Un large seul garde l'ancien comportement.
- Vocabulaire v2 conservé (tête v3 non publiée, régresse sur les grandes boîtes).

## 3. Modifications des fichiers partagés (liste exacte)

Seul fichier partagé touché : **`NexusVision/App/AppModel.swift`**, 3 ajouts commentés `// v0.5 contour`
(+4 lignes, aucune suppression, rien de reformaté) :
1. accesseur après `detectorAvailable` : `var liveContour: LiveContourEngine { vision.liveContour }` ;
2. dans `init`, après `coordinator.stopVisionTracking = …` : `coordinator.live = vision.liveContour` ;
3. dans `process(_ r: FrameInput)`, juste avant `coordinator.update(` :
   `coordinator.frameCaptureTime = (isPhotoMode || isDemo) ? nil : r.captureTime`.

Non touchés : ContentView, HUDChrome, SettingsView, Diagnostics, project.yml (sources par dossier),
.github/workflows/ios.yml.

Fichiers propres au lot : NexusCore `SparseFlow.swift`, `LiveContour.swift` (nouveaux), `OpenVocabulary.swift`
(`fusedView` + factorisation), `RecognitionEvidence.swift` (planificateur) ; tests `LiveContourTests.swift`
(nouveau), `RecognitionEvidenceTests.swift` (2 attentes du planificateur mises à jour, 2 tests de fusion) ; app
`LiveContourEngine.swift` (nouveau), `VisionProcessor.swift`, `Segmenter.swift`, `SceneCoordinator.swift`,
`OverlayView.swift`, `PerformancePanel.swift`.

## 4. Mesuré / non mesuré

| Élément | Statut |
|---|---|
| Flux optique + similarité sur scène synthétique (disque texturé 120 px, 4 mouvements jusqu'à 24 px, échelle 0,95–1,08, rotation ±0,1 rad) | **Vérifié** sur portage Python fidèle : erreur max 0,06 px ; repris en test Swift (seuil 0,3 px). |
| Rejet de 23 % de faux appariements groupés | Vérifié (Python) ; test Swift. |
| Compilation Swift, tests Swift | **Non exécutés localement** : CI. |
| Coût du suivi par image | **Non mesuré.** Estimation ~2–5 ms (A14, Release) par image sur sa file ; affiché « Suivi x ms/img ». |
| Latence perçue contour / objet | Non mesurée (protocole §6). |
| SAM 2 sur appareil (GPU), part de masques vides / dégénérés | Non mesuré : compteurs ajoutés. |
| Gain top-1 de la fusion | Mesure LVIS fournie (38,5 % vs 35,4 %) ; non remesuré dans l'app. |

## 5. Budget et risques

- **Budget** : le suivi tourne sur sa propre file (une image en vol, ROI ~128 px) ; il ne bloque ni la boucle
  d'analyse ni le main thread. SAM n'est plus dans `total` : le scheduler retrouve son niveau. La fusion coûte au
  plus +1 recadrage SigLIP par image tant que la sélection n'est pas confirmée (déjà 2 recadrages par image dans
  ce cas en v0.4), et une paire toutes les 0,8 s ensuite ; la règle « jamais couper une paire » peut dépasser
  `maxEmbeddingsPerFrame` d'un recadrage.
- **Concurrence matérielle** : SAM (GPU) en parallèle du détecteur / SigLIP (ANE) et des mains (Vision) peut
  ralentir l'analyse ou l'aperçu ; à vérifier (protocole), sinon `-NexusSAMUnits ane|all`.
- **Tampons caméra** : une image retenue pendant SAM (~0,3–1 s) + une brièvement par le suivi ; risque de pertes
  d'images si le pool est petit (`alwaysDiscardsLateVideoFrames`).
- **Objets peu texturés / reflets / flou** : peu de coins → forme tenue sur place, puis dérive détectée par la
  boîte → nouvelle image clé ou recalage. Objet déformable : similarité seulement (pas de déformation) entre
  deux images clés.
- **Main qui manipule l'objet** : zones des mains exclues des coins ; si la main couvre l'objet, la forme est
  tenue ; la boîte gelée n'est pas comparée.
- **Retard de l'aperçu** : 40 ms supposés (non mesurés) ; trop grand → contour légèrement en avance, trop petit
  → en retard. Réglable `-NexusContourLatency <ms>`.
- **Sélection depuis un point** : la segmentation étant asynchrone, la sélection apparaît après la durée de SAM
  (comme avant, mais sans geler l'analyse) ; une demande attend la fin d'une segmentation en vol.
- **Vie privée** : aucune image conservée (pyramide ~128 px de l'image précédente seulement, purgée à l'arrêt et
  en arrière-plan) ; aucun traitement biométrique ; rien n'est enregistré ni envoyé.
- **Licences** : aucun ajout externe (Lucas–Kanade, Shi–Tomasi, similarité : implémentation propre, Swift pur).

## 6. Protocole d'essai sur appareil (iPad Pro M4, iPhone 12)

Scènes autorisées, sans tiers. Panneau Performance affiché.
1. **Référence** : lancer avec `-NexusNoLiveContour` (comportement v0.4 sans suivi temps réel, mais SAM
   asynchrone). Sélectionner une tasse texturée ; déplacer la caméra lentement puis vite (≈ 1 objet/s), tourner,
   approcher. Filmer l'écran (60 i/s) pour mesurer le retard contour / objet (images de décalage).
2. **v0.5** : même scène sans argument. Relever : « Suivi x ms/img », « tenu y % », « sautées », SAM « vides / dégénérés »,
   i/s d'analyse, latence p50, chauffe après 5 min.
3. Objet posé immobile 30 s : vérifier qu'une segmentation n'est demandée que toutes les ~3 s (compteur de demandes).
4. Main qui saisit et déplace l'objet ; main qui passe devant ; objet peu texturé (boîte blanche) ; flou de bouger.
5. SAM : comparer `-NexusSAMUnits gpu` (défaut), `ane`, `all` : durées encodeur / décodeur, masques dégénérés,
   effet sur les i/s d'analyse.
6. Retard d'aperçu : `-NexusContourLatency 0`, `40`, `80` ; garder la valeur où le contour ne précède ni ne
   suit l'objet lors d'un balayage.
7. Reconnaissance : 10 objets ambigus (tasse / mug, bouteille / flacon) : nom confirmé et délai, comparé à la v0.4.
8. Mode avion, arrière-plan puis retour, changement de caméra : pas de contour fantôme, pas de crash.

## 7. À l'intégration

- Résoudre les éventuels conflits d'`AppModel.swift` en gardant les 3 lignes `// v0.5 contour`.
- Vérifier que la CI compile (types `LiveContourSink`, `KeyframeNeed` ; `DispatchQoS(qosClass:relativePriority:)`)
  et que `swift test` passe (`LiveContourTests`, `RecognitionFusionTests`).
- Si un autre lot change `OverlayView` / `PerformancePanel`, conserver l'appel `liveTarget` / `liveSelection` et
  la ligne « contour vivant ».
