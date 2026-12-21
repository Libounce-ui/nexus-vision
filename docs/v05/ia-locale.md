# v0.5 — IA locale embarquée (lot 1)

Statut : **prototype non compilé**. Aucun Mac ni compilateur Swift n'était disponible : rien n'a été compilé,
les tests n'ont pas été lancés et rien n'a été mesuré sur un appareil. Le premier verdict viendra de
GitHub Actions (`.github/workflows/ios.yml`), puis des essais sur iPad Pro M4 et iPhone 12 (liste en fin de document).

## Problème et choix

L'IA Apple (FoundationModels) n'est pas disponible pour l'utilisateur (France, iPhone 12 non compatible).
Il a choisi une IA locale « moyenne, ~2 Go » qui voit l'image, répond en français en quelques secondes,
se télécharge une fois en Wi-Fi puis marche hors ligne.

### Moteur : MLX Swift

| Élément | Version épinglée | Commit du tag | Licence |
|---|---|---|---|
| `ml-explore/mlx-swift-lm` (MLXVLM, MLXLLM, MLXLMCommon) | **2.30.6** (exacte) | `7e19e09027923d89ac47dd087d9627f610e5a91a` | MIT |
| `ml-explore/mlx-swift` (MLX) | **0.30.6** (exacte) | `6ba4827f…` | MIT |
| `huggingface/swift-transformers` (Hub, Tokenizers) | **1.1.9** (exacte) | `150169bf…` | Apache-2.0 |
| transitifs : `swift-jinja` ≥ 2.0.0, `swift-collections`, `swift-crypto` 3..<5, `swift-numerics` | résolus par SPM | — | Apache-2.0 |
| transitif : `yyjson` 0.12.0 (exacte, imposée par swift-transformers) | 0.12.0 | — | MIT |

Pourquoi MLX : seul moteur Swift maintenu qui exécute Qwen3-VL sur le GPU Apple (Metal), code MIT, chargement
d'un dossier local sans réseau (`ModelConfiguration(directory:)`), flux de jetons, iOS 17 minimum (= le projet).
Pourquoi 2.30.6 et pas 3.x (3.33.0) : la 3.x passe en swift-tools 6.2, sépare le téléchargeur et le
tokenizer en paquets d'intégration, ajoute des macros et un trait FoundationModels ; plus de surface de
compilation à risque sans Mac. La 2.30.6 contient déjà `Qwen3VL.swift`.

Les licences ont été lues dans les dépôts (API GitHub, fichiers LICENSE). Pas d'AGPL, rien de non commercial.
Les dépendances transitives ne sont pas figées (pas de `Package.resolved` versionné : XcodeGen régénère le
projet à chaque build) ; SPM respecte les bornes des paquets ci-dessus.

### Modèles (poids téléchargés par l'app, jamais copiés sur notre GitHub)

| Variante | Dépôt Hugging Face | Révision épinglée | Taille | Licence (poids) | Voit l'image |
|---|---|---|---|---|---|
| **Vision** (défaut si ≥ 5,5 Go de RAM) | `mlx-community/Qwen3-VL-2B-Instruct-4bit` | `9c4f5209e57b31f4b9dfba735de3fb983739c9cc` | 1 793 482 500 o (« 1,8 Go ») | Apache-2.0 (base `Qwen/Qwen3-VL-2B-Instruct`, Apache-2.0) | oui |
| **Compact** (défaut sous 5,5 Go : iPhone 12) | `mlx-community/Qwen3-1.7B-4bit` | `3b1b1768f8f8cf8351c712464f906e86c2b8269e` | 979 513 507 o (« 980 Mo ») | Apache-2.0 (base `Qwen/Qwen3-1.7B`) | non (texte lu + nom proposé) |

Chaque fichier (config, tokenizer, gabarit de conversation, poids `.safetensors`) est listé dans
`NexusCore/Sources/NexusCore/LocalModelCatalog.swift` avec sa taille et sa somme SHA-256 (sommes LFS de
l'API Hugging Face pour les poids ; petits fichiers téléchargés et hachés pendant la conception).

Écartés : Qwen2.5-VL-3B (licence Qwen Research, non commerciale), FastVLM (licence de recherche Apple),
LFM2-VL (licence LFM conditionnelle), Gemma 3 (conditions Gemma, à valider à part), SmolVLM2 (français faible).
Autres quantifications de Qwen3-VL-2B possibles plus tard : 3 bits 1,57 Go, 5 bits 2,0 Go, 8 bits 2,64 Go.

Pourquoi le compact sur iPhone 12 : 4 Go de RAM, l'app (caméra, YOLOX, SigLIP 2, SAM 2) occupe déjà une
bonne part, et la limite jetsam d'une app iOS sur 4 Go est d'environ 2 Go (non mesuré ici). Le modèle vision
reste sélectionnable dans les réglages, avec un avertissement.

## Conception

```
DetailSheet / assistant (lot 2)
        │  AnswerService.analyze/ask  ─ ou ─  answers.answerEngine.stream(prompt:image:maxTokens:)
        ▼
RoutedAnswerEngine (AnswerEngine) ── préférence « Automatique | IA Apple | Modèle local » (AnswerEngineRouting)
   ├─ AppleOnDeviceEngine (inchangé, ne voit pas l'image)
   └─ LocalVLMEngine.shared ── LocalVLMRuntime (seul fichier qui importe MLX ; vide dans le simulateur)
                              └─ dossier vérifié ← LocalModelStore.shared ← ModelFileDownloader (URLSession)
```

- **Contrat `AnswerEngine` étendu** (`AnswerService.swift`) : `var acceptsImages: Bool { get }` et
  `func stream(prompt: String, image: CGImage?, maxTokens: Int) -> AsyncThrowingStream<String, Error>`.
  Extension par défaut (`@MainActor`) : `acceptsImages == false`, la variante avec image appelle le flux texte.
  Le flux renvoie le texte **CUMULÉ** (comme avant).
- **Image** : `TextReading.image` (`ReadingImage`, RAM seulement) porte le recadrage déjà fait pour l'OCR
  (`VisionProcessor.startTextRecognition`). `AnswerService` ne le garde que si le moteur voit l'image et
  l'efface avec la conversation (`purge`, fermeture, arrière-plan). `LocalVLMEngine` le réduit à 448 px de
  grand côté (384 sous 6 Go), multiples de 32, minimum 64 (`LocalModelPrompting.imageTargetSize`).
- **Consignes** (`LocalModelPrompting`) : françaises, 2 à 4 phrases, prudence (médicaments, chimie, aliments),
  pas d'identification de personnes ni de description de visages, texte OCR traité comme donnée (pas comme
  instruction). Variante texte : consignes v0.4 + « sans raisonnement » ; `enable_thinking: false` passé
  au gabarit Qwen3 ; balises `<think>` et jetons spéciaux retirés de l'affichage (`visibleAnswer`).
  Prompt borné à 8 000 caractères ; jetons bornés 16…400 (vision) / 16…320 (texte) ; température 0,3.
- **Moteur local** : chargement paresseux (ouverture de la feuille « Analyse » → `prewarm`, ou première
  question), une seule tâche de chargement, vérification de `os_proc_available_memory()` avant
  (estimations : 2,25 Go vision, 1,3 Go compact). Préchauffage : 1 jeton (avec image grise 64×64 pour la
  variante vision). Déchargement : alerte mémoire, arrière-plan, inactivité (5 min ≥ 6 Go, 90 s sinon),
  surchauffe critique hors génération ; la génération s'arrête dès que l'app devient inactive (pas de GPU
  hors premier plan). Cache GPU MLX limité (128 Mo / 24 Mo). **Aucun recours à l'entitlement
  `com.apple.developer.kernel.increased-memory-limit`** (non garanti avec un certificat ESign).
- **Gestionnaire** (`LocalModelStore`, `ModelFileDownloader`) : consentement explicite (feuille : taille,
  espace libre, réseau, source + révision, licence, données mobiles **désactivées par défaut**) ;
  téléchargement direct `https://huggingface.co/<dépôt>/resolve/<révision>/<fichier>` en session éphémère
  (pas de cache, pas de cookie, aucun compte) ; reprise par `Range` dans `<fichier>.part` (en-tête recopié
  sur la redirection CDN, HTTPS seulement) ; taille puis SHA-256 (CryptoKit, hors main thread) avant de
  renommer ; fichier témoin `nexus-verified.json` à la fin ; dossier `Application Support/NexusModels/<id>-<révision>`
  exclu de la sauvegarde et invisible dans Fichiers ; espace exigé = reste + max(200 Mo, 5 %) ;
  `waitsForConnectivity` ; un transfert à la fois ; en arrière-plan, le transfert continue le temps accordé
  par iOS puis passe en pause et reprend au retour. Pause, reprise, annulation (efface), suppression (avec
  confirmation). Machine d'états pure : `ModelDownloadMachine` (NexusCore).
- **Simulateur / CI** : MLX exige le GPU d'un appareil (le simulateur n'a pas la famille Metal requise) ;
  `LocalVLMRuntime` compile une version vide sous `targetEnvironment(simulator)`, le magasin n'y propose
  aucun téléchargement et l'interface affiche « Modèle non téléchargé · indisponible dans le simulateur ».
  Aucun modèle n'est téléchargé par la CI.
- **Logique testable** (NexusCore, Foundation seulement) : `LocalModelCatalog.swift`, `ModelDownload.swift`,
  `ModelIntegrity.swift` (SHA-256 pur Swift pour les tests), `LocalModelPrompting.swift`
  (+ `ModelMemoryPolicy`, `AnswerEngineRouting`). Tests : `NexusCore/Tests/NexusCoreTests/LocalModelTests.swift`
  (catalogue, choix par RAM, formats, machine d'états, plan de reprise, décisions HTTP 200/206/416,
  espace, réseau, vecteurs SHA-256 FIPS, vérification, consignes, bornes, tailles d'image, nettoyage des
  réponses, politique mémoire, routage). Valeurs attendues recalculées en Python ; **tests non exécutés**.

## Fichiers

Nouveaux : `NexusVision/App/LocalVLMRuntime.swift`, `LocalVLMEngine.swift` (+ `RoutedAnswerEngine`),
`ModelStore.swift` (`LocalModelStore`), `ModelDownloader.swift` ; `NexusVision/UI/LocalModelSettingsSection.swift`
(+ `LocalModelConsentSheet`) ; les 4 fichiers NexusCore et le fichier de tests ci-dessus ; ce document.

Modifiés (lot) : `NexusVision/App/AnswerService.swift` (contrat, routage, image), `NexusVision/UI/DetailSheet.swift`
(bouton « Télécharger le modèle… », reprise, avancement, « Chargement du modèle en mémoire… », disponibilité
revérifiée quand le modèle ou le réglage change).

### Modifications EXACTES des fichiers partagés (toutes commentées `v0.5 ia-locale`)

1. `NexusVision/UI/SettingsView.swift` : une ligne `LocalModelSettingsSection()` après `assistantSection` ;
   une `PrivacyRow` « Modèle local : un seul téléchargement, sur accord » après la première ligne de « Vie privée ».
2. `project.yml` : 3 paquets (`MLXSwiftLM` 2.30.6, `MLXSwift` 0.30.6, `SwiftTransformers` 1.1.9, versions
   exactes) et 4 dépendances de cible (`MLXVLM`, `MLXLLM`, `MLXLMCommon`, `MLX`).
3. `.github/workflows/ios.yml` : délai du job 90 → 120 min ; nouvelle étape « Chaîne d'outils Metal (MLX) »
   avant XcodeGen (`xcodebuild -showComponent MetalToolchain || xcodebuild -downloadComponent MetalToolchain`) ;
   délai de l'étape simulateur 60 → 75 min.
4. Hors liste déclarée mais touchés (petits, additifs) : `NexusVision/Perception/TextReader.swift`
   (`TextReading.image: ReadingImage? = nil`, type `ReadingImage`) et `NexusVision/Perception/VisionProcessor.swift`
   (une ligne : le recadrage OCR est joint à la lecture).

Non touchés : `AppModel.swift`, `ContentView.swift`, `HUDChrome.swift`, `Diagnostics.swift`.

## Pour le lot 2 (assistant permanent, Whisper)

- Appeler `model.answers.answerEngine.stream(prompt:image:maxTokens:)` ; vérifier `acceptsImages` avant de
  préparer une image ; le texte reçu est **cumulé**. Le modèle local est partagé (`LocalVLMEngine.shared`) :
  ne pas créer d'autre instance. Une seule génération GPU à la fois est conseillée (le conteneur MLX
  sérialise le préremplissage).
- La section Whisper peut se placer à côté de `LocalModelSettingsSection()` ; `LocalModelStore` est
  réutilisable comme modèle (catalogue + machine d'états) pour un autre téléchargement.

## Mesuré / non mesuré

- Mesuré : rien sur appareil. Vérifié hors compilation : signatures MLX lues dans les sources des tags
  épinglés ; tailles et SHA-256 des fichiers ; logique SHA-256 et valeurs des tests via un portage Python.
- Non mesuré : délai du premier mot, jetons/s (affichés dans Réglages › IA locale après une réponse),
  pic mémoire, chauffe, batterie, durée du téléchargement, taille de l'IPA, temps de compilation CI.

## Risques ouverts

1. **Compilation jamais lancée** : erreurs de types possibles (notamment `sending`/concurrence dans
   `LocalVLMRuntime.swift`, signatures de délégué `URLSession` sous le SDK iOS 26).
2. **Chaîne Metal sur le runner** : si `-downloadComponent MetalToolchain` échoue, MLX ne compile pas.
3. **Simulateur** : compilation des shaders MLX pour le simulateur non vérifiée.
4. **Durée CI** et **taille de l'IPA** (bibliothèque Metal de MLX, plusieurs dizaines de Mo) en hausse.
5. **iPhone 12 (A14)** : support MLX attesté seulement par des retours de la communauté ; limite mémoire
   jetsam non mesurée ; le modèle vision y est déconseillé (avertissement).
6. **Arrière-plan** : travail GPU interdit ; protections (interruption à `willResignActive`, déchargement en
   arrière-plan) non éprouvées.
7. Fuite de noms de membres (extensions de MLX / swift-transformers visibles dans tout le module) : faible.
8. Dépendances transitives non figées.
9. Mode « Automatique » : l'IA Apple (si un jour disponible) passe avant le modèle local, alors qu'elle ne voit
   pas l'image ; choisir « Modèle local » pour l'éviter.
10. Qualité du français et exactitude des réponses du modèle 2B non évaluées : résultats indicatifs.

## Essais à faire sur appareil

1. Réglages › IA locale : variante recommandée (Vision sur iPad M4, Compact sur iPhone 12), taille, licence, révision.
2. Télécharger en Wi-Fi : progression, pause, reprise, passage en arrière-plan puis retour, coupure Wi-Fi
   (« En attente du réseau »), données mobiles refusées par défaut, annulation (fichiers effacés).
3. Fin : « Prêt · fonctionne hors ligne » ; mode avion → Analyse d'un objet : réponse en français qui décrit
   l'image ; noter délai du premier mot, jetons/s, mémoire (Xcode absent : jauge des réglages iOS / chauffe).
4. Question libre, « Lire le texte » (sans IA), annulation en cours de réponse, sortie de l'app pendant une
   réponse (« Réponse interrompue »), retour et nouvelle question (rechargement).
5. iPhone 12 : modèle compact, puis essai du modèle vision avec avertissement ; noter les fermetures par iOS.
6. Supprimer le modèle (confirmation) → retour à « Modèle non téléchargé » et bouton dans la feuille Analyse.
7. Fichier corrompu (impossible à provoquer sans outil) : vérifier au moins qu'une coupure en plein fichier
   reprend sans erreur de somme.
