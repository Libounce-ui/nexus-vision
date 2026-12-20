# v0.4 — Intégration des lots (sélection, assistant, regard, sous-titres, reconnaissance)

Statut : **intégré dans le code, non compilé localement** (pas de Mac). La seule compilation fiable est la CI
GitHub Actions (`.github/workflows/ios.yml`). Rien n'a été committé ni poussé.

## 1. Ce qui a été branché

| Fichier | Branchements appliqués |
|---|---|
| `NexusVision/App/AppModel.swift` | modules `answers` (AnswerService), `gaze` (GazeService), `captions` (CaptionService) créés dans `init()` ; OCR + voix de l'assistant (`textSource`, `speak`, `stopSpeaking`) ; regard : `gazeActive`, `showGazeConsent`, `toggleGazeMode`, `acceptGazeConsent`, `revokeGazeConsent`, `start/stopGazeMode`, `gazeRunningChanged`, `selectGazeTarget`, `toggleGazeModeAfterDismiss`, `calibrateGazeAfterDismiss` ; `haltCapture` arrête le regard ; `switchCamera` refusé en mode Regard ; `clearSelection` → `gaze.selectionCleared()` ; `publishScene` → `gaze.updateObjects` ; `highResolution` → `gaze.source.outputLongSide` ; `handleGestureAction` : bloc « regarder + pincer » (selection.md §5.2) ; sous-titres : `-NexusCaptionsDemo`, purge en arrière-plan, arrêt de la simulation avec la démo, écran allumé (`refreshIdleTimer`), exclusion du micro, résumé local ; `speak` muet en profil « Salle » ; `planPerformance` : 2 recadrages tant que la sélection n'est pas confirmée ; diagnostic : `pinch.mode/progress`, `gaze` (état seulement), mode `regard-arkit`. |
| `NexusVision/App/SceneCoordinator.swift` | recognition.md §3 points 1 à 4 : `typealias GuessVotes = RecognitionEvidence`, `recognitionView`, `selectionNeedsEmbeddings`, `ingestEmbedding` (recadrage large), `reclassifyAll` (vues pondérées), `embeddingRequests` via `EmbeddingScheduler`, `isPending` = nom non confirmé ; `Selection.best` garde la classe du détecteur quand l'évidence s'abstient ; `selectionInfo` utilise `sel.best` ; constantes `selectedEmbeddingInterval` / `staleEmbeddingAge` supprimées (plus utilisées). |
| `NexusVision/App/AnswerService.swift` | `summarizeTranscript(_:)` (captions.md 1g), transcription bornée aux 6 000 derniers caractères (contexte ≈ 4 096 jetons). |
| `NexusVision/App/Diagnostics.swift` | `DiagnosticPinch.mode/progress` (optionnels), `DiagnosticReport.gaze: DiagnosticGaze?` (jamais de donnée du visage ni de point regardé). |
| `NexusVision/Perception/GazeCameraSource.swift` | appel du rappel de mesure séparé de `withLock { … }` (lecture plus sûre pour le compilateur). |
| `NexusVision/UI/ContentView.swift` | aperçu ARKit en mode Regard, `GazeOverlayView`, `GazeCalibrationView`, `GazeStatusBadge`, feuille de consentement ; sous-titres dans les 3 mises en page et caméra arrêtée (via `CaptionsSlot`) ; feuille « Lire le texte » (`DetailSheet(mode: .readText)`) ; consigne d'accessibilité pincer/pointer. |
| `NexusVision/UI/HUDChrome.swift` | dock : `CaptionsDockButton`, bouton œil (`!compact`, appareils compatibles), « Lire le texte » (`text.viewfinder`, masqué en démo) via `ControlDock.onReadText` (optionnel) ; capsule : `CaptionsMicIndicator`. |
| `NexusVision/UI/SettingsView.swift` | bascules pincer-maintenir / pointer, pied de section gestes, `CaptionsSettingsSection`, `GazeSettingsSection`, pied « micro » corrigé, lignes vie privée (micro, regard), version de repli 0.4. |
| `NexusVision/UI/ConsoleView.swift`, `TeachSheet.swift` | textes « pincez en maintenant ou pointez ». |
| `project.yml` | `MARKETING_VERSION` 0.4.0 ; `NSCameraUsageDescription` (texte lu + caméra avant pour le regard) ; `NSMicrophoneUsageDescription` et `NSSpeechRecognitionUsageDescription` (dictée ET sous-titres, sur l'appareil, rien d'enregistré) ; `OTHER_LDFLAGS: ["$(inherited)", "-weak_framework", "FoundationModels"]` (cible app). |

## 2. Conflits entre lots et décisions

1. **Un seul usage du micro** : `captions.onWillStartMicrophone` annule la dictée (`answers.dictation.cancel()`) ;
   `answers.dictation.onWillStart` met les sous-titres en pause (`captions.pause(reason:)`, sans effet s'ils ne
   tournent pas). La synthèse vocale ne parle pas pendant les sous-titres en profil « Salle » (toast) pour ne pas
   se sous-titrer elle-même.
2. **Regard + pincement** : le branchement de gaze.md (`handleHandEvent` / `handlePinch` / `firedPinchHands`)
   n'existe plus ; appliqué à la place : selection.md §5.2 en tête de `handleGestureAction` — en mode
   `lookAndConfirm`, un pincement MAINTENU (pas le pointage) confirme l'objet regardé.
3. **Regard → sélection** : `gaze.onSelect` passe par `coordinator.select(trackID:…)` (piste regardée, même chemin
   que le geste), repli `selectAt` si la piste a disparu (gaze.md proposait `selectAt` seul).
4. **Aperçu** : en mode Regard, `GazePreviewView(session:)` remplace `CameraPreviewView` ; les images ARKit sont
   réinjectées dans le même `camera.onFrame`. `cameraRunningChanged` tient compte d'ARKit (témoin caméra et écran
   allumé corrects) ; pas de relance de la caméra si l'échec ARKit arrive en arrière-plan.
5. **Écran allumé** : un seul calcul (`refreshIdleTimer`) = caméra active ‖ démo ‖ sous-titres à l'écoute ; l'abonnement
   Combine passe la NOUVELLE valeur de `isListening` (`@Published` émet avant l'affectation).
6. **Reconnaissance vs sélection** : `Selection.best` ne laisse plus « Objet » (abstention) remplacer la classe du
   détecteur ; la fiche (`selectionInfo`) suit `best`.
7. **Dock iPhone** : le bouton œil n'est que dans les réglages sur petit écran (dock compact ≤ 7 boutons) ;
   « Lire le texte » est un `DockButton` (même style que le dock) plutôt que `ReadTextButton` (bouton en verre).
8. **Sous-titres dans les piles** : `CaptionsOverlay` est un conteneur vide mais présent quand rien n'est affiché
   (il porte ses feuilles) ; il recevrait l'espacement des `VStack`. `CaptionsSlot` (ContentView) ne l'insère que
   si `service.isPresented` → mise en page v0.3 inchangée sans sous-titres (démo comprise).

## 3. Revue de compilation croisée (lecture, pas de compilateur)

Vérifiés : symboles et signatures utilisés entre lots (GazeService, GazeCameraSource, GazeViews, AnswerService,
QuestionDictation, DetailSheet, TextReader / `requestTextRecognition`, CaptionService / CaptionsView,
RecognitionEvidence / EmbeddingScheduler / CropCandidate / ViewQuality, `OpenVocabClassifier.view`,
SelectionGestures), absence de doublons de noms globaux entre NexusCore et l'app, accès `private`, isolation
`@MainActor` (rappels ARKit / audio fabriqués hors acteur), ordre d'initialisation des `let` dans `AppModel.init`,
`switch` sur `SelectionGestureMode` / `SelectionGestureAction` exhaustifs, aucun nouveau cas ajouté aux énumérations
existantes (Diagnostics, ConsoleView, DemoViews, PhotoDiagnosticViews, StatusScreens non concernés), init
mémoire de `DiagnosticReport` (nouveau champ en dernier, un seul appelant).

Corrigés pendant l'intégration (par moi ou les relectures déléguées) :
- `GazeCameraSource` : `withLock { _onMeasurement }?(measurement)` → variable locale.
- `CaptionService` : double affectation de `textSize` dans `init` ; demandes d'autorisation micro / parole en
  `nonisolated static` ; `try? await analyzer.cancelAndFinishNow()` → `await` (non `throws`). (captions.md, section
  Risques, mentionne encore `try?`.)
- `RecognitionEvidence` : seuil `isWide` 1,2 → 1,15 (cohérent avec le recadrage large demandé) ; limite des
  alternatives vérifiée avant l'ajout.
- `SceneCoordinator` : régression « Objet » au lieu du nom du détecteur sur la sélection (voir 2.6).

## 4. CI (`.github/workflows/ios.yml`) — non modifiée par ce lot

- Rien d'obligatoire pour la compilation : XcodeGen régénère l'Info.plist (nouvelles clés) ; pas de dépendance
  SPM ; FoundationModels / ARKit / Speech sont dans le SDK iOS 26 du runner `macos-26`.
- Le point 6 de recognition.md (vocabulaire v3 → v2) est traité par le coordinateur.
- Captures suggérées (étape simulateur), la démo des sous-titres ne demande aucune autorisation :
  ```bash
  xcrun simctl terminate "$DEV" $BID || true
  xcrun simctl launch "$DEV" $BID -NexusDemo -NexusCaptionsDemo; sleep 8; shoot "$DEV" 6-ipad-sous-titres; alive "$DEV" "sous-titres"
  xcrun simctl terminate "$DEV" $BID || true
  xcrun simctl launch "$DEV" $BID -NexusDemo -NexusCaptionsDemo -NexusCaptionsSummary; sleep 9; shoot "$DEV" 7-ipad-resume-reunion
  xcrun simctl terminate "$PHONE" $BID || true
  xcrun simctl launch "$PHONE" $BID -NexusDemo -NexusCaptionsDemo -NexusCaptionsPanel; sleep 9; shoot "$PHONE" 8-iphone-transcription
  ```
  (`-NexusCaptionsDemo` seul démarre aussi la démo caméra.)
- Utile : `otool -L …/NexusVision.app/NexusVision | grep FoundationModels` puis vérifier `LC_LOAD_WEAK_DYLIB`
  (`otool -l`) pour confirmer la liaison faible.
- Démo `-NexusDemo` : nouveaux éléments visibles = bouton sous-titres dans le dock ; regard (simulateur non
  compatible) et « Lire le texte » (masqué en démo) n'apparaissent pas.

## 5. Risques restants

- **Non compilé** : premier passage CI à surveiller (isolation des fermetures `captions.summarize` async et
  `sink` Combine, `Optional<RecognitionLevel> != .unknown`, motifs `case .selectTrack(_, _, _, false), .nothingHere`).
- Liaison faible : si `-weak_framework` + autolink posaient problème au lieu, retirer la ligne `OTHER_LDFLAGS` :
  le code reste derrière `#if canImport(FoundationModels)` + `@available(iOS 26.0, *)` ; vérifier alors le lancement
  sur un appareil iOS 17/18.
- Dock vertical iPhone paysage : 7 boutons × 46 pt ≈ 344 pt — juste sur iPhone 12 (390 pt de haut).
- Mode Regard : retour au premier plan → la capture reprend avec la caméra classique (le regard est à réactiver,
  volontairement). Le changement de caméra est refusé en mode Regard.
- `isPending` : avec SigLIP, les noms non confirmés s'affichent avec « … » plus souvent qu'en v0.3 (voulu) ; à juger
  sur l'iPad.
- `docs/ARCHITECTURE.md` n'a pas été mis à jour par ce lot (sections v0.4 des lots à reporter).
- Rien de mesuré sur appareil : délais IA, OCR, précision du regard, sous-titres, charge à 2 recadrages / image.
