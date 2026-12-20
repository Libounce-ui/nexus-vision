# v0.4 — Lot « reconnaissance » : plus sûre, plus rapide, entraînée sur des images réelles

Statut : **prototype codé, non compilé localement** (pas de Mac ni de Swift). Tests `NexusCore` écrits, non
exécutés (CI `swift test`). Scripts Python testés localement sur données synthétiques (`python -I
scripts/test_head_v3.py` : tout passe ; `train_head_v3.py` exécuté de bout en bout sur faux embeddings). Le
workflow `head-v3.yml` n'a **jamais tourné** : aucun chiffre LVIS v3 n'existe encore. Aucune mesure sur iPad.

## Retour terrain (iPad Pro M4, v0.3)

« La détection est mieux mais elle se trompe parfois, on n'est jamais sûr, ça prend du temps avant qu'elle trouve.
Entraîne-la sur plus de données, de la façon la plus intelligente. »

## 1. Diagnostic (code v0.3)

1. **Un seul recadrage par objet toutes les 0,8 s** pour la sélection (`selectedEmbeddingInterval`), 2 s pour les
   autres : le nom met plusieurs secondes à se stabiliser.
2. **Vote EMA (`GuessVotes`, keep 0,6)** : pas de notion de qualité de vue (petit objet, objet coupé, flou) ni
   d'état « sûr » ; un nom faux d'une vue médiocre pèse autant qu'une bonne vue.
3. **Pas d'abstention** : on affiche toujours le meilleur nom précis, même à 0,31 ; d'où « verre à shot » pour une
   tasse. Le détecteur YOLOX très sûr (« cup » 0,9) n'empêche pas un nom voisin absurde d'une autre famille.
4. **Probabilités non calibrées** (vecteurs texte seuls, `logitScale` SigLIP) : 0,5 ne veut pas dire « juste une
   fois sur deux ».

## 2. Ce qui change

### a. Données réelles (CI) — `docs/models/head_v3.md`

SigLIP 2 reste gelé ; on ajuste les lignes de classes sur des recadrages LVIS réels (identiques à ceux de l'app),
interpolées vers le texte (WiSE-FT), température et seuils calibrés. Même format que `models-v2` : l'app v0.3 en
profite déjà ; l'app v0.4 lit en plus `calibration` et `rowBias`. Publication `models-v3` uniquement si le
rapport montre une amélioration et que les licences sont `strict`.

### b. Fusion avec le détecteur — `OpenVocabulary.swift`

- `OpenVocabConfig.detectorVeto` (0,85) : YOLOX très sûr → les entrées rattachées à **une autre** classe COCO sont
  écartées (probabilité 0, masse non redistribuée : prudence), les entrées sans parent perdent `vetoPenalty` (0,02).
- `rowBias` (v3) ajouté au cosinus ; `ObjectGuess.parent` (classe COCO normalisée).
- `distribution(_:detector:)` (probabilités complètes) et `view(_:detector:taught:weight:)` → `RecognitionView`
  (8 meilleures entrées, masses des familles COCO et des catégories, objets appris, indice du détecteur).
- `classify` inchangé dans son contrat (les tests existants restent valables).

### c. Évidence accumulée, provisoire puis confirmé — `RecognitionEvidence.swift` (nouveau)

- `RecognitionEvidence` : moyenne pondérée des vues avec oubli 0,85 ; poids = `ViewQuality.weight` (taille en px,
  bord ×0,7, mouvement ×(1−0,6 m), recadrage large ×0,7).
- **Décision hiérarchique** : objet appris → nom précis (≥ `precise` ; +0,15 pour un nom « enfant » quand le
  détecteur est sûr du parent) → famille COCO (« tasse », celle du détecteur sûr d'abord) → détecteur très sûr →
  « objet » + catégorie → « objet ». Jamais un nom précis faux faute de mieux.
- **États** : `.provisional` dès la 1re vue (nom affiché tout de suite, marqué « … ») ; `.confirmed` quand le score
  ≥ `confirm` et 2 décisions identiques avec un poids ≥ 1,6 (≈ 2 bonnes vues, < 0,2 s quand la sélection est
  encodée à chaque image) ou une seule vue nette ≥ 0,85. « objet » n'est jamais confirmé. Hystérésis : un nom
  confirmé ne change que pour une décision stable ET plus précise ou meilleure de 0,12 ; sous 0,22 il est lâché.
- API compatible `GuessVotes` (`isEmpty`, `add([ObjectGuess])`, `ranked`, `top`) : le remplacement est un alias.
- Seuils : `RecognitionThresholds` (défauts v2 : précis 0,40, famille 0,50, catégorie 0,55, confirmation 0,50) ;
  v3 : ceux de `meta.json` (bornés 0,02…0,98, confirmation ≥ précis).

### d. Recadrages prioritaires — `EmbeddingScheduler`

Sélection non confirmée encodée **à chaque image** (serré + large ×1,4 pendant les 3 premières vues), puis
candidats de ré-identification, pistes jamais vues (plus grandes d'abord), pistes provisoires (≥ 0,15 s), pistes
confirmées à rafraîchir (≥ 2 s, ou ≥ 0,4 s si la boîte a bougé, IoU < 0,7). Sélection confirmée : toutes les 0,8 s.

### e. Chargement — `RecognitionService.swift`

`meta.json` : `calibration.temperature` prioritaire sur `logitScale` ; seuils → `config.thresholds` ; `rowBias`
lu à part (exactement N valeurs finies, |b| ≤ 0,2, sinon ignoré). `RecognitionAssets.headVersion` (2 ou 3) et
`calibrated`. Vocabulaire v2 : comportement v0.3 + nouvelles règles par défaut.

## 3. Branchements (fichiers d'autres lots — NON modifiés, code exact à insérer)

Les numéros de ligne sont ceux de la version lue le 20/12 ; `SceneCoordinator.swift` est aussi modifié par le lot
« sélection » : se repérer aux noms de fonctions. Les étapes 1 à 3 suffisent à un premier essai ; 1 seule compile.

### 1. `SceneCoordinator.swift` — remplacer le vote (obligatoire, minimal)

Supprimer tout le bloc `// MARK: - Vote des hypothèses dans le temps` … fin de `struct GuessVotes { … }` (≈ l. 53–104)
et mettre à la place :

```swift
// MARK: - Évidence accumulée (v0.4)

/// v0.4 — remplacé par `NexusCore.RecognitionEvidence` (même API : isEmpty, add, ranked, top ; + state, level).
typealias GuessVotes = RecognitionEvidence
```

### 2. `SceneCoordinator.swift` — vues pondérées (après `func classify(_:detector:)`)

```swift
    /// v0.4 — vue pondérée d'un recadrage pour `RecognitionEvidence` (taille, bord, recadrage large).
    func recognitionView(_ vector: [Float], detector d: NexusCore.Detection?, box: NRect,
                         wide: Bool) -> RecognitionView {
        var det: NexusCore.Detection?
        if let d = d, d.classIndex >= 0, !isPerson(d) { det = d }
        let weight = ViewQuality.weight(box: box, imageSize: nil, wide: wide)
        if let c = classifier {
            return c.view(vector, detector: det, taught: taughtStore.objects, weight: weight)
        }
        var v = RecognitionView(weight: weight)
        let list = classify(vector, detector: d)
        v.taught = list.filter { $0.source == .taught }
        v.detector = list.first { $0.source == .detector }
        return v
    }

    /// v0.4 — la sélection n'a pas encore de nom confirmé (AppModel : 2 recadrages par image).
    var selectionNeedsEmbeddings: Bool {
        guard let s = selection, !s.isSearching else { return false }
        return !s.votes.isConfirmed
    }
```

Dans `ingestEmbedding(_:tracker:now:events:)` :

```swift
        if e.key < 0 {
            guard var sel = selection, sel.trackID == nil, e.key == -sel.id, !sel.isSearching else { return }
            let wide = EmbeddingScheduler.isWide(requested: e.box, reference: sel.box)
            sel.votes.add(recognitionView(e.vector, detector: nil, box: e.box, wide: wide))
            if !wide && shouldRemember(sel, box: e.box) { sel.memory.remember(e.vector, box: e.box, at: now) }
            sel.memory.guess = sel.votes.top
            sel.lastEmbeddingAt = now
            selection = sel
            if !wide { offerTeaching(e.vector, now: now, events: &events) }
            return
        }
        let track = tracker.track(id: e.key)
        let detection = track?.detection
        if let d = detection, isPerson(d) { return }   // jamais de vecteur de personne
        let wide = EmbeddingScheduler.isWide(requested: e.box, reference: track?.box ?? e.box)
        let view = recognitionView(e.vector, detector: detection, box: e.box, wide: wide)
        var entry = cache[e.key] ?? LabelEntry(embedding: e.vector, box: e.box, time: now)
        if !wide {   // le cache garde le recadrage serré (reclassement, ré-identification)
            entry.embedding = e.vector
            entry.box = e.box
        }
        entry.time = now
        entry.votes.add(view)
        cache[e.key] = entry

        if var sel = selection, sel.trackID == e.key {
            sel.votes.add(view)
            if !wide && shouldRemember(sel, box: e.box) { sel.memory.remember(e.vector, box: e.box, at: now) }
            sel.memory.guess = sel.votes.top
            sel.lastEmbeddingAt = now
            selection = sel
            if !wide { offerTeaching(e.vector, now: now, events: &events) }
        }
```

(Si le lot « sélection » a ajouté d'autres lignes dans cette fonction, les garder ; seules changent les lignes
`votes.add`, `remember`, `offerTeaching` et la mise à jour de `entry.embedding/box`.)

Dans `reclassifyAll()` : remplacer `fresh.add(classify(entry.embedding, detector: detection))` par
`fresh.add(recognitionView(entry.embedding, detector: detection, box: entry.box, wide: false))` et, pour la
sélection, `fresh.add(classify(v, detector: detection))` par
`fresh.add(recognitionView(v, detector: detection, box: sel.box, wide: false))`.

### 3. `SceneCoordinator.swift` — file des recadrages

Remplacer le corps de `embeddingRequests(now:limit:)` (garder la signature) :

```swift
    func embeddingRequests(now: Double, limit: Int = 6) -> [EmbeddingRequest] {
        guard embedderAvailable else { return [] }
        var candidates: [CropCandidate] = []
        // Pas de recadrage de la sélection quand sa boîte est gelée (main devant) : on encoderait la main.
        if let sel = selection, !sel.isSearching, sel.occludedSince == nil {
            let teaching = teachingSession != nil || (sel.memory.embeddings.isEmpty && sel.votes.isConfirmed)
            candidates.append(CropCandidate(key: sel.trackID ?? -sel.id, box: sel.box, role: .selection,
                                            state: sel.votes.state, views: sel.votes.viewCount,
                                            lastEmbeddingAt: sel.lastEmbeddingAt, teaching: teaching))
        }
        let visible = selectableTracks.filter { $0.isVisible }
        if let sel = selection, case .searching(let since) = sel.phase, !sel.gaveUp {
            for t in visible where (cache[t.id]?.time ?? -1) < since {
                candidates.append(CropCandidate(key: t.id, box: t.box, role: .reidentification, state: .empty))
            }
        }
        for t in visible {
            let entry = cache[t.id]
            candidates.append(CropCandidate(key: t.id, box: t.box, role: .track,
                                            state: entry?.votes.state ?? .empty, views: entry?.votes.viewCount ?? 0,
                                            lastEmbeddingAt: entry?.time, lastBox: entry?.box))
        }
        return EmbeddingScheduler().plan(candidates, now: now, limit: limit)
            .map { EmbeddingRequest(key: $0.key, box: $0.box) }
    }
```

`selectedEmbeddingInterval` / `staleEmbeddingAge` deviennent inutilisés (les laisser ou les supprimer).
`VisionProcessor` accepte déjà deux demandes de même clé (liste servie dans l'ordre) et renvoie la boîte demandée,
ce qui permet de reconnaître le recadrage large (`EmbeddingScheduler.isWide`).

### 4. `SceneCoordinator.swift` — affichage « provisoire »

Dans `sceneObjects(hovered:)` :

```swift
            if isSelected, let g = selection?.best {
                guess = g
                pendingName = embedderAvailable && selection?.votes.isConfirmed != true
            } else if let v = entry?.votes, let g = v.top, v.level != .unknown, g.score >= minConfidence || v.isConfirmed {
                guess = g
                pendingName = embedderAvailable && !v.isConfirmed
            } else if let g = detectorGuess(d) {
```

(`isPending` → l'interface affiche déjà le nom suivi de `PendingDots`.) Facultatif pour l'UI : ajouter à
`SelectionInfo` un `isConfirmed: Bool` (= `sel.votes.isConfirmed`) et `level` pour écrire « Tasse ? » ou « peut-être ».

### 5. `AppModel.swift` — `planPerformance()`

```swift
            } else if hasSelection || teaching != nil {
                // Ce que l'utilisateur vient de demander passe toujours, même en charge minimale :
                // la file de la scène sert la sélection en premier ; 2 recadrages (serré + large) tant que
                // son nom n'est pas confirmé.
                embeddings = max(embeddings, coordinator.selectionNeedsEmbeddings ? 2 : 1)
            }
```

### 6. `.github/workflows/ios.yml` — vocabulaire v3 s'il existe, sinon v2

```diff
-          fetch() {   # $1 = asset, $2 = dossier d'extraction ; renvoie 1 si l'asset est absent
-            rm -rf "$2" && mkdir -p "$2"
-            gh release download models-v2 -p "$1" -D /tmp/models-v2 --clobber || return 1
-            ditto -x -k "/tmp/models-v2/$1" "$2"
-          }
+          fetch() {   # $1 = asset, $2 = dossier d'extraction, $3 = release (models-v2 par défaut) ; 1 si absent
+            R="${3:-models-v2}"
+            rm -rf "$2" && mkdir -p "$2"
+            gh release download "$R" -p "$1" -D "/tmp/$R" --clobber || return 1
+            ditto -x -k "/tmp/$R/$1" "$2"
+          }
@@
-          if fetch Vocabulary.zip /tmp/x-vocab; then
+          # v0.4 : vocabulaire v3 (tête ajustée sur images réelles, seuils calibrés) s'il est publié, sinon v2.
+          if fetch Vocabulary.zip /tmp/x-vocab models-v3 || fetch Vocabulary.zip /tmp/x-vocab models-v2; then
```

Le reste du bloc (copie de `vocabulary.json`, `text_embeddings.f16`, `meta.json`) est inchangé : même format.
Titre de l'étape à adapter (« release models-v2, vocabulaire models-v3 si présent »).

## 4. Tests

- `NexusCore/Tests/NexusCoreTests/RecognitionEvidenceTests.swift` : veto du détecteur (autre classe écartée,
  masse non redistribuée), tasse vs verre à shot (famille si détecteur sûr, nom précis sinon), contenu d'une vue,
  personne jamais classée, `rowBias`, provisoire → confirmé, confirmation immédiate d'une vue nette, hystérésis,
  poids faible, famille → nom précis, abstention catégorie / « objet » (jamais confirmé), objet appris,
  oubli, seuils de la vue / fixes / bornés, compatibilité listes, `ViewQuality`, `wideBox`, ordre et cadence du
  planificateur.
- Tests existants (`OpenVocabularyTests`, `VocabularyEmbeddingTests`, …) : vérifiés à la main sous la nouvelle
  règle de veto (seuil 0,85 au-dessus des scores détecteur utilisés) ; non exécutés.
- Python : `scripts/test_head_v3.py` (recadrage app, gradient, tête synthétique, WiSE/γ, température, ECE,
  décision, export f16, sélection et licences).

## 5. À mesurer sur iPad (non fait)

Temps jusqu'au premier nom et jusqu'au nom confirmé après sélection ; taux de noms confirmés faux ; taux
d'abstention (« objet », famille) ; scintillement (changements de nom / minute) ; coût des 2 recadrages par image
(ms, chauffe) ; v2 vs v3 sur la même scène. Limites : `ViewQuality` suppose une image de 1000 px (pas de taille
transmise) et n'utilise pas le flou ; le mouvement (`ViewQuality.motion`) n'est pas branché.

## 6. Fichiers

Créés : `NexusCore/Sources/NexusCore/RecognitionEvidence.swift`,
`NexusCore/Tests/NexusCoreTests/RecognitionEvidenceTests.swift`, `scripts/head_v3_common.py`,
`scripts/head_v3_lib.py`, `scripts/extract_embeddings_v3.py`, `scripts/train_head_v3.py`,
`scripts/test_head_v3.py`, `scripts/requirements-head-v3.txt`, `.github/workflows/head-v3.yml`,
`docs/models/head_v3.md`, ce document.
Modifiés : `NexusCore/Sources/NexusCore/OpenVocabulary.swift`, `NexusVision/App/RecognitionService.swift`,
`scripts/embed_vocabulary.py` (options v3, défaut inchangé).
