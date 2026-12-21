# Nexus Vision v0.1 — périmètre, décisions, essais

**Statut : prototype logiciel.** Ce n'est ni un produit validé ni une mesure sur matériel tant que les essais ci-dessous
n'ont pas été faits sur l'iPad Pro M4 et l'iPhone 12. Toutes les valeurs cibles sont des hypothèses à mesurer.

## Pourquoi iOS d'abord (écart assumé avec PLAN_ANDROID.md)

PLAN_ANDROID.md prévoyait Android. Le matériel disponible est un iPad Pro M4 11" et un iPhone 12, sans Mac.
Décision (19/12/2026) : premier prototype de perception en **Swift/SwiftUI natif**, compilé sur GitHub Actions,
installé avec AltStore. Le cœur `NexusCore` (règles, minuteur, mémoire, géométrie, gestes) est en Swift pur et ne
dépend d'aucun framework Apple : il reste portable et sert de référence de comportement pour un futur portage Android.
Les lots et critères de PLAN_ANDROID.md restent la référence fonctionnelle.

## Ce que fait la v0.1

| Fonction | Implémentation | État |
|---|---|---|
| Caméra plein écran avant/arrière, portrait/paysage | AVFoundation, `RotationCoordinator` iOS 17 | Prototype |
| Interface HUD transparente originale | SwiftUI | Prototype |
| Détection et suivi de 2 mains, squelette 21 points | Vision `VNDetectHumanHandPoseRequest` + suivi d'identifiants et filtre One-Euro (NexusCore) | Prototype |
| Gestes : main ouverte, poing, pointer, pincer, V, pouce levé | Règles géométriques (NexusCore) | Prototype, seuils à régler |
| « Clic aérien » : pincer pour sélectionner | Évènement `pinchBegan` stabilisé | Prototype — simule le futur regard + confirmation |
| Sélection tactile : toucher un objet ou tracer un rectangle | Saillance d'objet Vision sous le doigt, sinon carré | Prototype |
| Suivi de l'objet sélectionné | `VNTrackObjectRequest`, abandon si confiance < 0,3, jamais de réattribution | Prototype |
| « Qu'est-ce que c'est ? » / « À quoi ça sert ? » | Classifieur intégré `VNClassifyImageRequest` + fiches françaises génériques, abstention si doute | Prototype |
| Minuteur (« lance un minuteur de cinq minutes »), annulation, confirmation avant remplacement | Règles françaises locales (NexusCore) | Prototype |
| Mouvement de l'appareil | Core Motion : niveau stable / mouvement / rapide + horizon | Indicateur seulement (pas encore de compensation) |
| Mémoire de contexte 5 s | Tampon circulaire RAM, 150 observations max, purgé à l'arrêt et en arrière-plan | Prototype |
| Mesures | FPS caméra et analyse, latence capture → résultat p50/p95, temps Vision, état thermique | Prototype |
| Mode démo (simulation) | Mains et cible synthétiques passant par le même pipeline, badge ambre « SIMULATION », sans caméra | Outil de démonstration et de test (CI) — n'est pas une mesure |
| Vie privée | Consentement au 1er lancement, indicateur caméra active, arrêt immédiat, aucun réseau, aucune écriture d'image | Prototype |

Hors périmètre v0.1 : voix (v0.5), YOLO/détection multi-objets (v0.2), compensation du mouvement (v0.3),
modèles génératifs ou distants, lunettes.

## Décisions techniques

- **Frameworks Apple uniquement.** Pas de YOLO (licence Ultralytics AGPL-3.0/Enterprise à qualifier avant toute
  distribution) ni de MediaPipe pour la v0.1 : Vision fournit mains, saillance, suivi et classification sur l'appareil,
  sans téléchargement ni licence tierce. YOLO converti en Core ML reste le candidat v0.2 après vérification de licence.
- **Le classifieur Apple** reconnaît des catégories génériques (en anglais), traduites et reliées à ~30 fiches.
  Il ne lit pas d'étiquette, ne déduit pas de contenu, et les catégories de personnes sont filtrées.
- **Repère unique** : coordonnées normalisées haut-gauche de l'image droite ; conversions isolées et testées.
- **Cadence** : 15 analyses/s par défaut (réglable 10/15/30) ; une seule analyse en vol, images en retard ignorées ;
  baisse automatique à 10/s si l'état thermique devient « sérieux ».
- **Swift 5 language mode**, iOS 17 minimum, universel iPhone/iPad.

## Essais à mener sur appareil (à remplir)

Consigner pour chaque essai : appareil, version d'iOS, cadence, lumière, durée.

| # | Essai | Critère proposé | iPad M4 | iPhone 12 |
|---|---|---|---|---|
| 1 | Installation propre via AltStore, premier lancement en mode avion | L'app démarre, consentement puis caméra | | |
| 2 | Refus de la caméra puis autorisation via Réglages | Écran explicatif, reprise sans relancer | | |
| 3 | Toucher une tasse / une bouteille / un livre (10 fois chacun) | ≥ 8/10 bonnes catégories ou abstention, 0 affirmation fausse répétée | | |
| 4 | « Qu'est-ce que c'est ? » puis « À quoi ça sert ? » | Réponse de fiche cohérente | | |
| 5 | « Lance un minuteur de cinq minutes », remplacement, annulation | Confirmation demandée, annulation effective | | |
| 6 | Mains : 2 mains, chaque geste 10 fois | Geste correct ≥ 8/10, identifiants stables | | |
| 7 | Pincer pour sélectionner | Sélection au point pincé, pas de double déclenchement | | |
| 8 | Suivi d'un objet déplacé lentement puis caché | Suit, puis « cible perdue » sans changer d'objet | | |
| 9 | Latence affichée après 1 min (p50 / p95) | À relever ; objectif exploratoire < 100 ms p95 | | |
| 10 | 15 min caméra + analyse | Relever FPS, état thermique, batterie | | |
| 11 | Passage en arrière-plan puis retour | Caméra coupée, mémoire purgée, reprise | | |

## Prochaines versions

v0.2 détection multi-objets (YOLO Core ML après licence) · v0.3 compensation du mouvement (gyroscope + flux optique) ·
v0.4 requêtes temporelles sur la mémoire 5 s (« où était la tasse il y a 3 s ? ») · v0.5 voix à la demande ·
v0.6+ routage de modèles (voir PLAN_ANDROID.md lot 5).

---

# v0.2 (20/12/2026) — suite aux premiers essais sur iPad Pro M4

| Retour terrain v0.1 | Correction v0.2 |
|---|---|
| Matières (« bois ») au lieu d'objets | Détecteur **YOLOX-S** (Apache-2.0, 80 objets COCO) en Core ML ; 79 fiches françaises « à quoi ça sert » ; le classifieur Apple ne sert plus qu'en repli, filtré (plus de matières/scènes) |
| Gros carré sur tout l'écran | Boîtes serrées du détecteur ; **contour réel** de l'objet sélectionné (masque d'avant-plan Vision) ; aucune boîte > 60 % de l'écran |
| On ne sait pas ce qu'il identifie | Toutes les détections affichées en direct (« Tasse 82 % ») ; panneau Cible avec catégorie et usage |
| Main droite pour n'importe quelle main | Latéralité calculée par Nexus : ordre des poignets quand les deux mains sont visibles (verdict mémorisé), sinon géométrie + vote ; réglage « Inverser » |
| Pincer de loin ne marche pas | Le pincement choisit l'objet détecté sous les doigts ou le plus proche ; anneau de retour + message si rien |
| Analyser à distance | **Capture diagnostic** sur demande (image + JSON), voir [DIAGNOSTIC.md](DIAGNOSTIC.md) ; **mode photo** |

Vérifié en CI (simulateur iPad, CPU) : sur 5 photos COCO, l'app retrouve les objets attendus avec les mêmes scores
que la référence PyTorch (souris 0,94, ordinateur 0,95, canapé 0,93, tasse 0,90…). Latence simulateur ~220 ms (CPU) :
**à mesurer sur l'iPad** (Neural Engine). Le contour n'est pas disponible sur simulateur : à vérifier sur appareil.
Limite connue : une seule main vue par la paume avec la caméra arrière peut être mal étiquetée (réglage « Inverser »).

---

# v0.3 (20/12/2026) — vocabulaire ouvert, apprentissage, Liquid Glass

Retour terrain v0.2 : latence 35 ms sur iPad Pro M4 ; objets hors COCO → « matières » ; dépend de l'angle ; le
pincement ne sélectionne pas ; la cible disparaît quand on regarde ailleurs ; pas de contour ; interface jugée laide.

| Demande | v0.3 |
|---|---|
| Nommer précisément « énormément » d'objets, sans entraînement long | **SigLIP 2 B/16** (Google, Apache-2.0) : vocabulaire ouvert de **1 336 objets** (LVIS + objets modernes), fiche française pour chacun ; fusion avec YOLOX |
| Entraîner très vite | **« Apprendre cet objet »** : 3 s en tournant l'objet → vecteurs mémorisés sur l'appareil (pas de réseau, pas de GPU, pas d'images stockées) ; « Pas ça ? » corrige le nom |
| Plusieurs angles | vote sur plusieurs vecteurs par objet ; objets appris multi-angles |
| Pincer pour sélectionner | point visé (anneau qui se remplit), objet survolé en surbrillance, sélection au pincement, déclencheur de secours |
| La cible disparaît | **ré-identification** : la cible garde ses vecteurs et est retrouvée quand elle revient dans le champ |
| Contour | **SAM 2.1 tiny** (Apple Core ML, Apache-2.0) + repli Vision |
| Rapidité | ordonnanceur de charge (mesures par étage, chauffe) + panneau Performance |
| Interface | refonte **Liquid Glass** (iOS 26, repli iOS 17) |

## Mesuré (CI, pas sur appareil)

- SigLIP 2 Core ML vs PyTorch : cosinus min 0,992 (poids 8 bits, 93 Mo).
- LVIS v1 val, boîtes vérité terrain, 1 336 classes : top-1 **35,9 %**, top-5 **59,2 %** ; boîtes ≥ 64 px : top-1 **48,9 %**,
  top-5 **76,3 %** (détails : [models/eval_siglip2.md](models/eval_siglip2.md)). Les petits objets restent faibles.
- Photos de test : les objets reçoivent des noms précis (« Écran d'ordinateur », « Fauteuil à bascule », « Plateau »,
  « Bibliothèque », « Réfrigérateur »…), quelques confusions (tasse → « verre à shot »).
- SAM 2 en Python sur macOS : IoU 0,94 (boîte + point). **Dans l'app sur simulateur, le masque sort vide** (logits à 0) :
  cause non résolue (piste : convolution transposée du décodeur sur le moteur Core ML du simulateur). Sur l'appareil,
  l'échec retombe sur le contour Vision ; la console de diagnostic donne la raison exacte.
- Simulateur CI sans Neural Engine : SigLIP ~1 s, SAM 2 ~3 s par appel. **Latence réelle à mesurer sur l'iPad.**

## Limites connues

- Quota GitHub Actions macOS du dépôt privé épuisé le 20/12 : CI arrêtée ; dernière IPA testée : release `v0.3-beta`.
- IPA ~160 Mo (trois modèles).

---

# v0.4 (20/12/2026) — sélection mains libres, lecture + IA locale, sous-titres, regard

Retour terrain v0.3 : reconnaissance meilleure mais lente et « jamais sûre » ; contour faible ; pointer ne marche pas ;
pincer puis lever la main « arrête de sélectionner » ; besoin de précision (« quel médicament ? »), de questions libres,
de lecture de texte, de sous-titres de conversation, de suivi du regard.

| Lot | v0.4 (détails : docs/v04/*.md) |
|---|---|
| Sélection | cause trouvée : pincement de secours déclenché en 0,13 s (doigts croisés en levant la main) → nouvelle sélection sur la table/le mur. Maintenant : pincer-maintenir 0,35 s, pointer du doigt 0,8 s, pincer dans le vide garde la sélection, sélection gelée sous la main (4 s), mémoire de ré-identification sans la main |
| Contour | suit la boîte entre deux calculs, recalcul 1 s, fondu ; SAM 2 renvoie toujours un masque vide sur simulateur (même copié en Float32) → repli Vision ; état sur l'iPad inconnu (diagnostic nécessaire) |
| Lecture + IA | OCR Vision (fr/en) sur l'objet ; IA Apple locale (FoundationModels, iOS 26, iPad M4) : identification précise à partir du texte lu, questions au clavier/à la voix, rappel « notice / pharmacien » affiché par l'app pour les médicaments ; iPhone 12 : texte lu + fiche seulement |
| Reconnaissance | accumulation d'évidence multi-vues (provisoire → confirmé), veto du détecteur sûr (≥ 0,85), 2 recadrages tant que non confirmé ; tête « v3 » apprise en CI sur embeddings SigLIP de recadrages LVIS (images COCO à licence permissive), compatible avec le format v2 — résultats LVIS à venir |
| Sous-titres | SpeechAnalyzer (iOS 26) / SFSpeechRecognizer sur l'appareil, fr-FR, voyant micro, rien d'enregistré, sans distinction des voix (choix vie privée), résumé de réunion déterministe + résumé IA locale |
| Regard | ARKit monde + visage (caméra avant TrueDepth) : point regardé dans l'image arrière, calibration 5 points, fixation 1 s ou regarder + pincer ; précision attendue 2-5° (hypothèse) |

CI (dépôt public `nexus-vision`, macOS 26) : 335 tests NexusCore, 0 échec ; app compilée du premier coup ; démo OK.
Non mesuré : tout ce qui touche l'appareil (délais IA, OCR, sous-titres, regard, chauffe).

---

# v0.5 (21/12/2026) — IA locale, assistant « Nexus », navigateur aux mains, interface système

Retour terrain v0.4 : regard « pas exactement là où je regarde » ; contour qui traîne quand on bouge ; IA Apple
indisponible pour l'utilisateur (et absente de l'iPhone 12) ; sous-titres : mots mal compris et retard ; demandes :
navigateur piloté aux mains, clavier Bluetooth, assistant vocal permanent (inspiration : OpenAI Skydive, qui n'est
qu'une fonction ChatGPT pour Mac, payante, sans API et indisponible dans l'UE → équivalent local), interface « OS »
plutôt qu'« appli de test ».

| Lot | v0.5 (détails : docs/v05/*.md) |
|---|---|
| IA locale | MLX Swift (MIT) ; **Qwen3-VL-2B-Instruct 4 bits** (Apache-2.0, 1,8 Go, voit l'image) par défaut sur iPad, **Qwen3-1.7B 4 bits** (Apache-2.0, 980 Mo, texte) par défaut sur iPhone 12 ; téléchargés sur accord depuis Hugging Face (révision et SHA-256 épinglés), hors ligne ensuite ; IA Apple utilisée si disponible ; écartés pour licence : Qwen2.5-VL, FastVLM, LFM2-VL, Gemma |
| Voix | micro partagé (AudioHub) ; sous-titres Apple plus rapides (résultats rapides, bandeau non animé) + **correction Whisper** sur l'appareil (WhisperKit, MIT ; large-v3-turbo ~627 Mo iPad, small ~487 Mo iPhone, téléchargé sur accord) ; **assistant « Nexus »** : mot d'éveil tolérant, appui maintenu ou pincement pouce-majeur, commandes déterministes avant l'IA, contexte borné (objets, sélection, regard, texte lu, sous-titres, image), réponse parlée interruptible, rien d'enregistré, voyant micro |
| Regard | cause : correction affine unique sur 5 points mêlant œil et tête (erreur simulée 4-6° dès que la tête ou la distance bouge), caméra arrière mal placée, fenêtre ignorée, ~20 Hz ; maintenant : correction angulaire dans le repère de la tête + géométrie exacte, placement guidé (30-45 cm iPad), 9/13 cibles avec fixation, vérification sur 5 cibles (précision affichée), affinage implicite borné, filtre fixation/saccade, magnétisme vers l'objet, cercle d'incertitude ; précision attendue 1,5-2,5° (hypothèse) |
| Contour | cause : SAM 2 bloquait l'analyse (~0,3-0,4 s/s) et le contour ne suivait que la boîte à 15 Hz (retard estimé 120-180 ms) ; maintenant : SAM asynchrone, suivi du masque à chaque image (flux optique épars, similitude robuste), prédiction, overlay 60 Hz ; SAM relu contre la spec (pas d'erreur trouvée), sorties dégénérées détectées et compteurs ajoutés |
| Reconnaissance | fusion des probabilités serré + large ×1,4 (poids 0,7), recette mesurée sur LVIS : top-1 38,5 % contre 35,4 % ; vocabulaire v2 conservé (tête v3 : +1,1 point global mais −2,6 points sur les grosses boîtes → non publiée) |
| Navigateur + clavier | fenêtres web flottantes (WKWebView) : curseur à l'index, pincer = clic, saisir la barre = déplacer, deux mains = taille + perspective ; DuckDuckGo par défaut ; données des sites non persistantes par défaut, caméra/micro refusés aux sites ; raccourcis Bluetooth (⌘L, ⌘T, ⌘W, ⌘R, ⇧⌘A assistant, ⇧⌘C sous-titres, ⇧⌘R lire le texte…) |
| Interface système | accueil, sélecteur d'applis, centre de contrôle, fenêtres (2 sur iPad), suggestions locales limitées et désactivables, gestes système (main ouverte), outils de développement rangés dans « Développeur », interface v0.4 en repli |
