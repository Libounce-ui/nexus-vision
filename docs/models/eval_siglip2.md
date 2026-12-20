# Évaluation SigLIP 2 + vocabulaire sur LVIS v1 val (Core ML)

> Généré par `scripts/eval_lvis.py` (workflow `.github/workflows/models-v2.yml`). Mesure sur boîtes de **vérité terrain** : la qualité du détecteur (boîtes YOLOX, propositions) n'est pas incluse. Ce n'est ni un essai sur l'appareil ni une validation produit.

## Protocole

- Modèle évalué : `SigLIP2Image.mlpackage` (poids **mixed_mm16+int8**), prédiction Core ML (coremltools 9.0, `computeUnits = ALL`) sur macOS-26.7.3-arm64-arm-64bit.
- Vocabulaire : 1336 entrées, SHA-256 `d202d81c72ba0aca…` ; 1159 catégories LVIS couvertes sur 1203. Gabarits : « a photo of a {}. », « a photo of the {}. », « a close-up photo of a {}. », « a {} in a home. ».
- Données : annotations LVIS v1 val (CC BY 4.0), 300 images COCO val2017 tirées au hasard (graine 0) ; au plus 15 annotations par image, boîtes de côté max >= 8 px.
- Annotations parcourues : 3455 ; hors vocabulaire : 29 ; trop petites : 133 ; **évaluées : 2002**.
- Recadrage identique à l'app : carré centré sur la boîte, côté = max(l, h) x 1.15, borné à l'image, reste gris (128, 128, 128), 224x224 bilinéaire.
- Classement : cosinus avec chaque ligne de `text_embeddings.f16` ; bonne réponse = une entrée dont `lvis` est la catégorie de l'annotation. Sans fusion détecteur, sans objets appris, sans bonus COCO.

## Résultats

| Sous-ensemble | Annotations | Top-1 | Top-5 |
|---|---:|---:|---:|
| Toutes les boîtes | 2002 | 35.9 % | 59.2 % |
| Boîtes >= 64 px (côté max) | 937 | 48.9 % | 76.3 % |
| Boîtes < 64 px | 1065 | 24.4 % | 44.1 % |
| Catégories LVIS fréquentes (f) | 1899 | 35.9 % | 59.6 % |
| Catégories LVIS courantes (c) | 99 | 35.4 % | 49.5 % |
| Catégories LVIS rares (r) | 4 | 25.0 % | 100.0 % |

Remarque : les annotations LVIS ne sont pas exhaustives et certaines entrées du vocabulaire sont quasi synonymes (ex. mug / cup) ; une partie des « erreurs » top-1 sont des réponses acceptables. Le top-5 mesure ce que l'interface peut proposer en alternatives.

Cosinus de la meilleure réponse (calibrage du seuil `minConfidence`) :

| | médiane | 10e centile | 90e centile |
|---|---:|---:|---:|
| top-1 juste | 0.134 | 0.116 | 0.155 |
| top-1 faux | 0.120 | 0.099 | 0.142 |

SigLIP : probabilité = sigmoïde(112.67 x cos + (-16.77)) — `logitScale`/`logitBias` de `meta.json`.

## Calibrage du seuil de confiance (softmax sur tout le vocabulaire)

Les cosinus SigLIP sont petits (≈ 0,1) : la sigmoïde SigLIP donne presque toujours < 0,3. Pour un seuil `minConfidence`, utiliser la probabilité softmax du top-1 sur les N entrées, p1 = softmax(T x cos). Couverture = part des boîtes au-dessus du seuil ; précision = top-1 juste parmi elles.

| T | Seuil p1 | Couverture (toutes) | Précision (toutes) | Couverture (>= 64 px) | Précision (>= 64 px) |
|---|---:|---:|---:|---:|---:|
| 112.7 (logitScale) | 0.0 | 100.0 % | 35.9 % | 100.0 % | 48.9 % |
| 112.7 (logitScale) | 0.1 | 72.6 % | 47.3 % | 97.0 % | 50.1 % |
| 112.7 (logitScale) | 0.2 | 59.8 % | 53.7 % | 86.3 % | 54.6 % |
| 112.7 (logitScale) | 0.3 | 49.3 % | 59.5 % | 75.5 % | 59.1 % |
| 112.7 (logitScale) | 0.4 | 41.3 % | 63.7 % | 64.5 % | 63.2 % |
| 112.7 (logitScale) | 0.5 | 33.5 % | 69.2 % | 53.5 % | 68.3 % |
| 112.7 (logitScale) | 0.6 | 26.8 % | 74.5 % | 44.0 % | 73.3 % |
| 112.7 (logitScale) | 0.7 | 19.9 % | 78.2 % | 33.5 % | 75.2 % |
| 100 | 0.0 | 100.0 % | 35.9 % | 100.0 % | 48.9 % |
| 100 | 0.1 | 67.6 % | 49.9 % | 93.7 % | 51.5 % |
| 100 | 0.2 | 53.1 % | 56.8 % | 80.3 % | 56.6 % |
| 100 | 0.3 | 42.7 % | 63.0 % | 67.0 % | 62.3 % |
| 100 | 0.4 | 35.4 % | 67.8 % | 57.2 % | 66.4 % |
| 100 | 0.5 | 27.0 % | 73.6 % | 44.9 % | 71.5 % |
| 100 | 0.6 | 20.1 % | 78.6 % | 34.2 % | 75.9 % |
| 100 | 0.7 | 14.6 % | 81.6 % | 24.9 % | 79.0 % |

## Confusions les plus fréquentes (vérité -> réponse top-1)

| Vérité (LVIS) | Réponse | Nombre |
|---|---|---:|
| lightbulb | picture_frame | 7 |
| bicycle | bike_rack | 7 |
| carrot | orange | 6 |
| lightbulb | spotlight | 6 |
| boat | sail | 6 |
| bird | seagull | 5 |
| umbrella | parasol | 5 |
| boat | rowboat | 4 |
| apple | pear | 4 |
| tennis_racket | racket | 4 |
| jersey | softball | 4 |
| poster | parchment | 4 |
| bun | hot_dog | 4 |
| banana | cucumber | 4 |
| handle | doorknob | 4 |
| banana | potato | 4 |
| painting | picture_frame | 4 |
| carrot | broccoli | 4 |
| control | webcam | 3 |
| car_(automobile) | license_plate | 3 |
| car_(automobile) | minivan | 3 |
| headlight | coin | 3 |
| sunglasses | doll | 3 |
| ski_pole | skis | 3 |
| cake | brownie | 3 |

## Catégories (>= 8 annotations)

Les moins bien reconnues : boat 0.0 % (n=22), control 0.0 % (n=12), bird 0.0 % (n=18), bowl 0.0 % (n=8), cup 0.0 % (n=16), glove 0.0 % (n=25), plate 0.0 % (n=11), watch 0.0 % (n=8), taillight 0.0 % (n=9), poster 0.0 % (n=13), blanket 0.0 % (n=8), chair 0.0 % (n=9), handle 0.0 % (n=14), coat 0.0 % (n=9), magazine 0.0 % (n=9).

Les mieux reconnues : teddy_bear 100.0 % (n=11), giraffe 100.0 % (n=8), elephant 94.7 % (n=19), zebra 91.7 % (n=12), motorcycle 88.9 % (n=9), bus_(vehicle) 83.3 % (n=12), broccoli 83.3 % (n=12), flag 81.8 % (n=11), frisbee 77.8 % (n=9), horse 77.8 % (n=9), necklace 75.0 % (n=8), cupcake 75.0 % (n=12), cone 66.7 % (n=9), dog 66.7 % (n=9), backpack 66.7 % (n=9).

## Échantillon d'erreurs (tirage aléatoire)

| Image | Vérité | Taille (px) | Top-5 proposé | Rang de la vérité |
|---|---|---:|---|---|
| 000000386912 | telephone | 65 | telephone_booth, telephone, webcam, phone_stand, tv | 2 |
| 000000167067 | button | 13 | veil, bouquet, cling_film, carnation, tissue_paper | > 5 |
| 000000297396 | cake | 94 | brownie, chocolate_cake, pudding, whipped_cream, cake | 5 |
| 000000098853 | jean | 26 | blazer, baseball_cap, tarp, car, jacket | > 5 |
| 000000347693 | bed | 244 | rubber_gloves, glove, underwear, work_gloves, cast | > 5 |
| 000000319721 | boot | 40 | trousers, jeans, leggings, shorts, sweatpants | > 5 |
| 000000266981 | cab_(taxi) | 22 | police_car, motor_vehicle, car, pickup_truck, jeep | > 5 |
| 000000074209 | banana | 15 | roast_turkey, applesauce, orange, bell_pepper, salad | > 5 |
| 000000522713 | boat | 21 | airplane, seaplane, fighter_jet, blimp, jet_plane | > 5 |
| 000000389812 | pole | 37 | sheepdog, dog, wolf, puppy, pony | > 5 |
| 000000345027 | kite | 17 | diaper, doll, bathtub, bath_mat, webcam | > 5 |
| 000000415882 | curtain | 395 | doll, rag_doll, dollhouse, nightshirt, hair_curler | > 5 |
| 000000518770 | control | 17 | banner, spotlight, cube, traffic_light, webcam | > 5 |
| 000000052412 | minivan | 17 | camper, truck, bus, semi_truck, motor_vehicle | > 5 |
| 000000054967 | street_sign | 108 | security_camera, camera, webcam, parking_meter, stop_sign | > 5 |

## Temps Core ML sur l'exécuteur CI (informatif)

Machine virtuelle macOS de GitHub Actions : pas représentative d'un iPhone/iPad (Neural Engine et GPU virtualisés ou absents). Pendant l'évaluation : médiane 31.2 ms par recadrage (`ALL`, prétraitement Python inclus dans l'appel).

| Poids | computeUnits | Chargement (ms) | Médiane (ms) | 90e centile (ms) |
|---|---|---:|---:|---:|
| retenu | ALL | 516 | 31.1 | 31.5 |
| retenu | CPU_AND_GPU | 488 | 32.7 | 33.2 |
| retenu | CPU_AND_NE | 493 | 32.0 | 32.6 |
| retenu | CPU_ONLY | 574 | 32.3 | 32.9 |
| fp16 | ALL | 633 | 24.7 | 25.7 |
| fp16 | CPU_ONLY | 735 | 23.9 | 24.6 |

## Conversion (rappel de `scripts/convert_siglip2.py`)

- Variante retenue : **mixed_mm16+int8** (première variante de cosinus min >= 0.99 contre PyTorch FP32, 8 images COCO, CPU_ONLY).
- Poids gardés en float dans les variantes « +int8 » (analyse de sensibilité) : `m.vision_model.embeddings.position_embedding.weight`.

| Variante | Taille (Mo) | cos min | cos moyen |
|---|---:|---:|---:|
| fp16 | 184.7 | 0.97850 | 0.98355 |
| fp16+int8all | 92.8 | 0.90659 | 0.94804 |
| fp16+int8 | 92.9 | 0.97540 | 0.98253 |
| mixed_res | 185.2 | 0.97806 | 0.98353 |
| mixed_res+int8all | 92.9 | 0.90491 | 0.94794 |
| mixed_res+int8 | 93.3 | 0.97547 | 0.98260 |
| mixed_mm16 | 185.2 | 0.99543 | 0.99874 |
| mixed_mm16+int8all | 92.9 | 0.92167 | 0.96006 |
| mixed_mm16+int8 (retenue) | 93.4 | 0.99166 | 0.99771 |
| fp32 | 369.3 | 1.00000 | 1.00000 |
| fp32+int8all | 93.2 | 0.92062 | 0.96094 |
| fp32+int8 | 93.7 | 0.99848 | 0.99944 |

- Versions : torch 2.7.0, transformers 4.53.3, coremltools 9.0.

