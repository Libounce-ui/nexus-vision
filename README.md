# Nexus Vision (iOS / iPadOS)

Assistant de vision sur iPad et iPhone : caméra plein écran, interface Liquid Glass, suivi de deux mains et gestes,
**pincer pour sélectionner**, détection d'objets (YOLOX-S), **reconnaissance en vocabulaire ouvert de 1 336 objets
du quotidien** (SigLIP 2) avec fiche française « à quoi ça sert », contour (SAM 2.1), **objets appris sur
l'appareil** en quelques secondes, ré-identification de la cible, commandes texte en français. Tout tourne sur
l'appareil, sans réseau.

```
NexusCore/        Swift pur (vocabulaire, suivi, gestes, ré-identification, ordonnanceur…) + tests — `swift test`
NexusVision/      App SwiftUI : App/ (modèle), Perception/ (caméra, Core ML, Vision), UI/ (Liquid Glass)
data/vocabulary/  Vocabulaire (noms anglais pour le modèle, fiches françaises)
scripts/          Conversion et évaluation des modèles (CI macOS)
docs/             Architecture, mesures, diagnostic, installation
```

## Compilation (sans Mac)

GitHub Actions (`macos-26`) : tests de `NexusCore` → modèles depuis les releases `models-v1` / `models-v2` →
projet XcodeGen → IPA non signée → essais sur simulateur (mode démo + vraies photos) → pré-version **latest**.

Installer : onglet **Releases → latest → `NexusVision.ipa`**, puis AltStore ([docs/INSTALL_ALTSTORE.md](docs/INSTALL_ALTSTORE.md)).

## Modèles et licences

| Modèle | Rôle | Licence |
|---|---|---|
| YOLOX-S (Megvii) | détection, 80 classes COCO | Apache-2.0 |
| SigLIP 2 B/16-224 (Google) | reconnaissance en vocabulaire ouvert | Apache-2.0 |
| SAM 2.1 tiny (Meta, conversion Core ML Apple) | contour | Apache-2.0 |
| Catégories LVIS / COCO | noms d'objets, évaluation | CC BY 4.0 |

Détails et mesures : [docs/models/](docs/models/), [docs/NEXUS_VISION_v0.1.md](docs/NEXUS_VISION_v0.1.md).

## Aperçu (simulateur, mode démo)

| iPad | iPhone |
|---|---|
| ![iPad](docs/captures/4-ipad-demo-b.png) | ![iPhone](docs/captures/5-iphone-demo.png) |

Captures du simulateur de la CI en mode démo : elles montrent l'interface, pas des performances.

Code publié pour la compilation ; tous droits réservés sauf mention contraire.
