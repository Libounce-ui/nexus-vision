# Tête v3 : reconnaissance ajustée sur des images réelles (SigLIP 2 gelé)

Statut : **pipeline écrit et testé sur données synthétiques, jamais exécuté sur LVIS.** Aucun chiffre de ce
document n'est mesuré : les résultats attendus (§ 6) sont des hypothèses à vérifier avec le rapport du workflow.

## 1. Pourquoi

Retour terrain v0.3 : « la détection est mieux mais se trompe, on n'est jamais sûr, ça met du temps ». Mesure v2
(`docs/models/eval_siglip2.md`) : top-1 35,9 %, top-5 59,2 % sur LVIS val. Les vecteurs texte seuls (zéro-shot)
confondent des noms voisins et leurs probabilités ne sont pas calibrées (le seuil 0,30 de l'app est arbitraire).

## 2. Méthode (pas de réentraînement de SigLIP 2)

L'encodeur image (Core ML int8 de `models-v2`) **ne change pas** : pas de nouveau `.mlpackage`, pas de conversion
macOS. On apprend uniquement les 1 336 lignes de classes, dans le **même format** que `text_embeddings.f16`.

1. **Recadrages identiques à l'app** (`scripts/head_v3_common.py`, `app_square`/`render_square`) : boîte × 1,15,
   côté ≥ 8 px, carré **décalé pour rester dans l'image** (comme `PixelSquare.around`), gris 0,5 hors image,
   bilinéaire sans anticrénelage, 224 px. Vues : `tight` (app), `wide` (× 1,4 en plus, comme le recadrage large
   du planificateur), `jitter` (boîte bruitée ±10 %, simule le suivi). Train/dev : `mixed` (serré ou bruité 50/50).
   NB : `eval_lvis.py` (v2) centrait le carré sans le décaler ; les chiffres « Référence v2 » du rapport v3 sont
   donc recalculés avec le recadrage de l'app et peuvent différer légèrement de `eval_siglip2.md`.
2. **Embeddings** : `google/siglip2-base-patch16-224` (révision `75de2d55…`, PyTorch CPU fp32, même normalisation
   que l'app). Images COCO téléchargées **une par une en mémoire**, jamais écrites sur disque ni redistribuées.
3. **Vecteurs texte v3** (`embed_vocabulary.py --template-set v3 --lvis … --max-names 4`) : 8 gabarits (les 4 de v2
   + « cropped / blurry / dark / small ») × jusqu'à 4 noms (anglais du vocabulaire + synonymes LVIS), moyenne
   normalisée. Le script choisit v2 ou v3 comme initialisation selon le top-1 zéro-shot sur le dev.
4. **Tête cosinus** (`head_v3_lib.py`, numpy) : logit = s·cos(x, ŵ_c) ; lignes initialisées par le texte ; seules
   les classes ayant des données bougent ; rappel L2 vers l'initialisation (0,5) ; Adam 3e-4, 40 époques.
5. **WiSE-FT** : w = normalise((1−α)·texte + α·ajusté). **γ** (calibrated stacking) retranché au cosinus des
   classes entraînées pour ne pas écraser les classes sans données. α ∈ {0…1}, γ ∈ {0…0,03} choisis sur le dev avec
   20 % des classes cachées à l'entraînement (objectif : moyenne harmonique vues / non vues).
6. **Calibrage** : température T par minimum de NLL sur le dev ; seuils pour une précision visée (nom précis 70 %,
   confirmation 80 %, famille / catégorie 75 %) ; ECE sur 10 intervalles, courbe de fiabilité dans le rapport.
7. **Export** (`out/Vocabulary/`) : `text_embeddings.f16` (N × 768, float16 LE, normalisé), `vocabulary.json`
   inchangé, `meta.json` = champs v2 + `logitScale` = T, `logitBias` 0, `siglipLogitScale/Bias` d'origine,
   `calibration {temperature, preciseThreshold, confirmScore, familyThreshold, categoryThreshold, ece…}`,
   `head {version: 3, alpha, gamma, …}`, `rowBias` (facultatif, unités de cosinus : logit = T·(cos + rowBias)).
   L'app v0.3 lit ce fichier sans rien changer (lignes plus justes + `logitScale` calibré) ; l'app v0.4 lit en plus
   seuils et `rowBias` (`RecognitionService.swift`).

## 3. Données et licences

| Élément | Licence / conditions | Usage |
| --- | --- | --- |
| SigLIP 2 base patch16-224 | Apache-2.0 | encodeur image et texte (inchangé) |
| Annotations LVIS v1 (train, val) | CC BY 4.0 (LVIS, Gupta et al. 2019) | boîtes, catégories, synonymes |
| Images COCO 2017 | Flickr : chaque image a sa licence (`license` 1…8) ; le consortium COCO ne détient pas les droits | téléchargées en mémoire, **jamais redistribuées** |

- **Filtre `strict` (défaut, seul publiable)** : images sous licences COCO 4 (CC BY 2.0), 7 (« No known copyright
  restrictions ») et 8 (United States Government Work). Exclut les licences NC/ND/SA (1, 2, 3, 5, 6). `all` sert
  seulement à mesurer l'écart ; le workflow refuse alors de publier.
- **Attribution** : `HEAD_V3_IMAGE_CREDITS.csv` (id image, licence, `coco_url`, `flickr_url`) est joint à l'artefact
  et à la release. Les vecteurs publiés sont des moyennes dérivées de milliers de recadrages ; aucune image ni
  recadrage n'est publié.
- **À valider (hypothèse, pas un avis juridique)** : statut des poids dérivés d'images CC BY pour une distribution
  commerciale ; à confirmer avant tout usage commercial (BUSINESS.md). Open Images V7 (annotations CC BY 4.0,
  images CC BY 2.0 annoncées) est la piste suivante pour plus de données sous licence ouverte ; non intégrée.
- `MODEL_LICENSES.txt` de l'archive v3 reprend ces points.

## 4. Budget (GitHub Actions `ubuntu-latest` gratuit, dépôt public)

4 vCPU, 16 Go, ~14 Go de disque, 6 h max par job. Hypothèse de débit ViT-B/16 fp32 CPU : 3 à 8 recadrages/s.

| Étape | Défaut | Borne |
| --- | --- | --- |
| Installation + tests + LVIS (≈ 1,3 Go zip train) | ~10 min | cache `lvis-v1-train-val-v1` |
| Vecteurs texte v3 (≈ 1 336 × 8 × ≤ 4 phrases) | ~10–25 min | — |
| Extraction val (500 images, vues tight + wide) | ≤ 35 min | `--max-minutes`, reprise sur cache |
| Extraction dev (10 % des images train) | ≤ 15 min | idem |
| Extraction train (≤ 20 / classe, ≤ 8 / image) | ≤ 80 min | idem |
| Entraînement + grille α/γ + rapport (numpy) | ~5–15 min | — |

Total visé ≈ 2,5–3 h (timeout du job : 350 min). Les embeddings (`.npz`, quelques dizaines de Mo) sont mis en cache
(`head-v3-emb-…`) et dans l'artefact `head-v3-reports` : un second lancement reprend où le premier s'est arrêté
(empreinte de configuration vérifiée) et peut augmenter `max_per_class` sans tout refaire.

## 5. Lancer

Prérequis : le workflow doit être sur la branche par défaut de `Libounce-ui/nexus-vision` (contrainte de
`workflow_dispatch`) ; **le push et le lancement restent à décider par l'utilisateur.**

```bash
python -I scripts/test_head_v3.py                         # tests locaux (numpy + Pillow suffisent)
gh workflow run head-v3.yml -f publish=false              # mesure seulement (artefacts head-v3, head-v3-reports)
gh workflow run head-v3.yml -f publish=true               # publie la pré-version models-v3 SI amélioration + strict
```

Lecture : résumé du job (rapport complet), artefact `head-v3` (`Vocabulary.zip`, `MODEL_LICENSES.txt`,
`eval_head_v3.md`, crédits). La publication est refusée automatiquement si la tête ne bat pas la référence v2 en
top-1, si les classes non vues perdent plus de 5 points, ou si les licences ne sont pas `strict`.
En local (long, CPU) : mêmes commandes que les étapes du workflow, avec `requirements-head-v3.txt` + torch CPU.

## 6. Résultats attendus (hypothèses, non mesurés)

- Top-1 LVIS val : + 3 à + 8 points pour les classes ayant des données d'entraînement ; classes sans données
  ≈ inchangées (WiSE-FT + γ). Gain plus fort sur les objets moyens / grands que sur les très petits (< 32 px).
- ECE nettement réduite par la température ; seuils calibrés → moins de faux noms affichés avec assurance, plus
  d'abstentions « objet » / famille quand l'image est ambiguë.
- Limites : LVIS = photos COCO (Flickr), pas des vues de lunettes ; vues `strict` plus rares pour certaines classes
  (classes rares possiblement sans exemple) ; aucun gain sur les objets absents du vocabulaire.

## 7. Fichiers

`scripts/head_v3_common.py` (recadrage app, LVIS, licences, téléchargement), `scripts/head_v3_lib.py` (tête,
calibrage, métriques), `scripts/extract_embeddings_v3.py`, `scripts/train_head_v3.py`, `scripts/test_head_v3.py`,
`scripts/requirements-head-v3.txt`, `scripts/embed_vocabulary.py` (gabarits v3, synonymes LVIS ; défaut inchangé),
`.github/workflows/head-v3.yml`.
