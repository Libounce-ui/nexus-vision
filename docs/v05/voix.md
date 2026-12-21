# Nexus Vision v0.5 — Lot 2 « Voix »

Sous-titres plus rapides et plus justes, micro partagé, correction Whisper sur l'appareil, assistant vocal
permanent « Nexus ».

**Statut : prototype, rien n'est compilé ni mesuré.** Pas de Mac ni de Swift en local : tout a été écrit sans
compilateur, symboles vérifiés à la main (code du dépôt, documentation Apple, sources de WhisperKit 1.1.1).
Les tests NexusCore ont été déroulés à la main, pas exécutés. Première vérification réelle : CI GitHub Actions.

> **Dépendance au lot 1.** `AssistantService` appelle `engine.acceptsImages` et
> `engine.stream(prompt: String, image: CGImage?, maxTokens: Int) -> AsyncThrowingStream<String, Error>` sur
> `AnswerEngine`. Le lot 1 ajoute ces deux membres. **Sans eux, cette branche ne compile pas.** Elle n'ajoute
> rien à `AnswerEngine`.

## 1. Diagnostic des sous-titres v0.4

| Constat (code v0.4) | Effet | Correction v0.5 |
|---|---|---|
| `SpeechTranscriber` sans `.fastResults` | texte volatil lent | `.fastResults` quand la correction Whisper est active (Apple ne sert alors que d'affichage immédiat) |
| `SpeechAnalyzer` sans `Options` | modèle rechargé à chaque session | `Options(priority: .userInitiated, modelRetention: .processLifetime)` |
| Pas de contexte | « Nexus » mal compris | `AnalysisContext.contextualStrings[.general] = ["Nexus", "Nexus Vision"]` |
| `SpeechTranscriber` seul | rien si le module manque | repli `DictationTranscriber` (même framework, iOS 26) puis `SFSpeechRecognizer` |
| Bandeau : défilement animé 0,22 s à **chaque** révision | retard visible pendant la parole | aucun défilement animé tant que du texte volatil existe ; 0,18 s seulement à la fin d'une réplique |
| Session audio et moteur propres à chaque service, pause mutuelle | sous-titres coupés pendant une dictée | un seul micro partagé (`AudioHub`) |
| Tampon du micro de 2048 trames | inchangé (≈ 43 ms à 48 kHz ; iOS impose ≥ ~100 ms par bloc) | — |

Mots mal compris : en plus des contextual strings, la correction Whisper (§3) retranscrit chaque phrase.

## 2. Micro partagé — `AudioHub` (nouveau, `NexusVision/App/AudioHub.swift`)

- Un `AVAudioEngine` et une session `.playAndRecord` (`.defaultToSpeaker`, `.allowBluetooth`, IO 20 ms).
  Les abonnés s'y branchent (`attach(Client)` → jeton, `detach`) : sous-titres, correction Whisper,
  assistant, dictée d'une question. Le moteur s'arrête quand le dernier abonné part.
- Annulation d'écho : `Client.voiceProcessing` (`true` souhaitée, `false` refusée, `nil` indifférent).
  **Un refus l'emporte** : les sous-titres en profil « Salle » gardent un son brut. Mode `.voiceChat` si
  annulation d'écho, `.measurement` sinon.
- Horloge commune : heure du premier échantillon de chaque bloc en secondes « uptime » (début du flux + trames /
  fréquence). Tous les moteurs rendent leurs résultats dans ce repère.
- Détection de parole (NexusCore `SpeechActivityDetector`) et niveau (≈ 20/s) sur le fil principal.
- Anneau RAM 16 kHz mono de 30 s, seulement si un abonné le demande (`keepsRecentAudio`, correction Whisper).
  Jamais écrit. Purgé à l'arrêt.
- Interruptions (appel), changement de route, reset des services média : redémarrage ou échec propre, avec rappel
  à chaque abonné.

## 3. Correction Whisper sur l'appareil

- Apple affiche le texte tout de suite (volatil). La détection de parole découpe des segments. À la fin de
  chacun, Whisper retranscrit l'audio du segment (anneau RAM). NexusCore `HybridCaptionMerger` remplace la
  phrase d'Apple si Whisper est fiable, ou garde Apple. `WhisperTextFilter` écarte les hallucinations : vide,
  « Sous-titres réalisés par… », répétitions, musique.
- Seulement avec les moteurs iOS 26 (horodatage par mot). Au plus 2 corrections en attente. ≥ 0,3 s d'audio.
- `SpeechModelManager` (`NexusVision/App/WhisperRefiner.swift`) gère le modèle : choix selon l'appareil
  (NexusCore `WhisperModelCatalog`), téléchargement **après accord explicite** (taille, alerte hors Wi-Fi,
  espace libre ≥ 2 × taille + 300 Mo), progression, annulation, suppression. Il décharge le modèle sur alerte
  mémoire et en arrière-plan.
- Stockage : `Application Support/NexusSpeechModels`, exclu des sauvegardes, chemin relatif mémorisé.
- Décodage : français forcé, température 0, une seule reprise, sans horodatage.

| Appareil | Choix proposés (conseillé en premier) |
|---|---|
| iPad à puce M (dont iPad Pro M4) | Large v3 Turbo compressé (~627 Mo), Small (~487 Mo), Base (~147 Mo) |
| iPhone récent ≥ 7 Go de RAM | Large v3 Turbo, Small, Base |
| iPhone 12–15 (4–6 Go, dont iPhone 12) | Small, Base |
| Ancien ou inconnu | Base |

Réglages : section « Reconnaissance vocale précise » (`NexusVision/UI/WhisperSettingsView.swift`).

## 4. Assistant vocal permanent (`AssistantService.swift`, `AssistantView.swift`)

- **Déclenchement** : mot « Nexus », reconnu avec tolérance (NexusCore `WakeWordMatcher` : clé phonétique +
  distance d'édition ≤ 1 ; « Nexusse », « Next us », « Nexxus »…). Ou appui « parler » : orbe maintenue
  ≥ 0,3 s, ou pincement **pouce-majeur** tenu 0,3 s, index tendu (NexusCore `TalkGestureTracker`, ne gêne pas
  le pincement pouce-index de sélection).
- **API publique** : `toggleListening()`, `startPushToTalk()`, `stopPushToTalk()`, `stopSpeaking()`,
  `handleHands(_:now:)`. Ce sont les points d'entrée pour un raccourci clavier Bluetooth (lot clavier).
- **Écoute** : si les sous-titres tournent, l'assistant lit leurs résultats (`onRecognizedSpeech`). Il n'y a
  alors aucun second moteur. Sinon, il lance son propre moteur (SpeechTranscriber / DictationTranscriber /
  SFSpeech) sur `AudioHub`, avec annulation d'écho.
- **Fin de la demande** : NexusCore `RequestEndPolicy`. Silence de 1,1 s après la parole, 6 s sans parole,
  20 s au plus. En appui, fin 0,6 à 1,6 s après le relâchement.
- **Commandes déterministes d'abord** (NexusCore `VoiceCommandParser`) :
  - stop, arrête d'écouter ;
  - lis le texte (OCR de toute l'image) ;
  - sous-titres oui/non ;
  - ouvre le navigateur, cherche… : rappel `onOpenBrowser`, laissé **nil** pour le lot navigateur (l'assistant
    répond alors qu'il manque) ;
  - sélectionne la tasse, sélectionne ça (objet regardé, sinon visé) ;
  - efface la sélection ;
  - répète ;
  - commandes courtes de l'assistant à règles existant (minuteur, pause, aide), via `AppModel.send`.
- **Sinon, l'IA locale** (`AnswerService.assistantEngine`) reçoit un contexte borné (NexusCore
  `AssistantPrompting`, 3 200 caractères au plus) :
  - objets suivis (8 au plus), sélection, objet regardé ;
  - texte lu seulement si la question le demande ;
  - fin des sous-titres (500 caractères) s'ils tournent ;
  - 3 derniers échanges ;
  - l'image de la caméra seulement si `engine.acceptsImages` et si le réglage le permet.

  Les blocs de données sont délimités et marqués comme données (protection contre l'injection par texte lu).
- **Réponse** : affichée au fil de l'eau. Elle est dite phrase par phrase par la meilleure voix française
  installée : premium, puis enhanced, puis défaut ; fr-FR préféré ; ni voix « novelty » ni Personal Voice.
  - **Interruptible** : « stop », « Nexus, stop », bouton stop, nouvel appui. NexusCore `SpeechEchoFilter`
    distingue une vraie demande d'arrêt de l'écho de la synthèse.
  - **Sa propre voix** n'est ni sous-titrée (`captions.isOwnVoice`) ni prise pour un mot d'éveil (garde de
    0,8 s après la parole).
- **Interface** : orbe en verre, à droite (iPad, iPhone portrait) ou en haut (iPhone paysage). Toucher : écoute
  permanente. Maintenir : parler. Bulle compacte avec la demande et la réponse, qui disparaît après 14 s.
  Témoin « Micro · Nexus » dans la barre d'état. Section « Assistant vocal » dans les réglages.

## 5. Vie privée

- Consentement au premier usage (feuille dédiée), révocable dans les réglages. Jamais de démarrage automatique
  sans lui. « Écouter dès l'ouverture » est désactivé par défaut et jamais actif en démo ou en CI.
- Témoin visible tant que le micro est ouvert (barre d'état + orbe animée).
- Rien n'est enregistré. Texte en RAM, audio seulement dans l'anneau de 30 s de la correction. Tout est purgé en
  arrière-plan : assistant arrêté, historique effacé, modèle Whisper déchargé.
- Aucune distinction ni identification des voix. La feuille de consentement demande de prévenir les personnes
  autour.
- Aucun réseau, sauf le téléchargement du modèle Whisper après accord (huggingface.co). Voir aussi le risque
  « tokenizer » au §9.
- Seules les préférences sont persistées, jamais le texte.

## 6. Fichiers

**Nouveaux** :
- NexusCore :
  - `NexusCore/Sources/NexusCore/SpeechSegmentation.swift`
  - `NexusCore/Sources/NexusCore/VoiceAssistant.swift`
  - `NexusCore/Sources/NexusCore/TalkGesture.swift`
  - `NexusCore/Tests/NexusCoreTests/SpeechSegmentationTests.swift`
  - `NexusCore/Tests/NexusCoreTests/VoiceAssistantTests.swift`
- App :
  - `NexusVision/App/AudioHub.swift`
  - `NexusVision/App/WhisperRefiner.swift`
  - `NexusVision/App/AssistantService.swift`
  - `NexusVision/App/AppModel+Voice.swift`
  - `NexusVision/UI/AssistantView.swift`
  - `NexusVision/UI/WhisperSettingsView.swift`

**Fichiers du lot, réécrits** : `NexusVision/App/CaptionService.swift` et `NexusVision/UI/CaptionsView.swift`.
- `CaptionService.swift` : moteurs sur `AudioHub`, résultats horodatés `CaptionEngineResult`, protocole
  `SpeechRefining`, correction hybride, `.dictation`, `onRecognizedSpeech`, `isOwnVoice`,
  `providesRecognition`, `recentText(maxCharacters:)`. La gestion de session propre est supprimée.
- `CaptionsView.swift` : défilement sans animation pendant le volatil, ligne « Correction Whisper » dans les
  réglages.

### Modifications exactes des fichiers partagés (toutes marquées `// v0.5 voix`)

- `NexusVision/App/AppModel.swift` :
  1. propriété `let voiceAssistant: AssistantService` après `let captions` ;
  2. `voiceAssistant = AssistantService()` dans `init`, après `captions = CaptionService()` ;
  3. les 5 lignes de pause mutuelle v0.4 (`captions.onWillStartMicrophone = …`,
     `answers.dictation.onWillStart = …`) sont **remplacées** par `voiceAssistant.imageProvider = …`
     (`vision.requestSnapshot`, nil en démo et en mode photo) et `connectVoice()` ;
  4. une ligne en tête de `updateGestures` : `voiceAssistant.handleHands(hands, now: gestureTime)`.
- `NexusVision/UI/ContentView.swift` : `AssistantOverlay(...)` dans le `ZStack` de `MainHUDView`, après le
  `if model.phase == .running … else …`, avant la calibration du regard.
- `NexusVision/UI/HUDChrome.swift` : `AssistantMicIndicator(assistant: model.voiceAssistant)` après
  `CaptionsMicIndicator` dans `TopStatusBar`.
- `NexusVision/UI/SettingsView.swift` : `AssistantSettingsSection` et `SpeechModelSettingsSection` après
  `CaptionsSettingsSection`, et une `PrivacyRow` « Assistant vocal : avec votre accord ».
- `project.yml` :
  - paquet `WhisperKit` (`https://github.com/argmaxinc/argmax-oss-swift`, `exactVersion: 1.1.1`) ;
  - dépendance de cible `package: WhisperKit / product: WhisperKit` ;
  - textes `NSMicrophoneUsageDescription` et `NSSpeechRecognitionUsageDescription` (mention de l'assistant
    « Nexus »).

  L'`Info.plist` est généré par XcodeGen et n'est pas versionné.
- Non modifiés : `Diagnostics.swift` et `.github/workflows/ios.yml`. `xcodebuild` résout le paquet SPM tout
  seul.

### `AnswerService.swift` (lot 1) : changements minimaux et isolés

- `QuestionDictation.begin()` : la dictée s'abonne à `AudioHub` (`hubToken`, `makeHubFeeder`). Elle
  n'a plus sa propre session ni son propre `AVAudioEngine`.
- `finish()` : désabonnement.
- `restoreAudioSession()` : appelée seulement si une session avait été sauvegardée.
- Extension en fin de fichier : `var assistantEngine: any AnswerEngine { engine }`.
- `makeTap(request:)` reste (inutilisé).

## 7. Licences (vérifiées sur les dépôts, décembre 2026)

| Composant | Licence | Usage |
|---|---|---|
| WhisperKit / argmax-oss-swift 1.1.1 (Argmax) | MIT | correction des sous-titres |
| ArgmaxCore / External (code repris de swift-transformers, Hugging Face) | Apache-2.0 | dans le paquet |
| swift-argument-parser (Apple) | Apache-2.0 | dépendance du paquet, outil en ligne de commande seulement |
| Modèles `argmaxinc/whisperkit-coreml` (conversions Core ML d'OpenAI Whisper) | MIT | téléchargés après accord |
| Speech, AVFoundation, AVSpeechSynthesizer (Apple) | SDK système | — |

Aucune licence AGPL ni non commerciale. Rien n'est acheté ni ouvert comme compte. Hugging Face est accédé sans
jeton.

## 8. Mesuré / non mesuré

**Rien n'a été mesuré.** Pas de compilation, pas de test exécuté, pas d'essai sur appareil.

Non mesuré :
- délai du premier mot et de la correction ;
- taux d'erreur avant et après Whisper ;
- mémoire et chauffe avec Large Turbo sur M4 et Small sur iPhone 12 ;
- fiabilité du mot d'éveil (faux positifs, faux négatifs) ;
- écho en haut-parleur.

`SpeechModelManager` expose `lastRefineSeconds` et `lastAudioSeconds` pour les premières mesures.

## 9. Risques ouverts

1. **Dépendance au lot 1** (`acceptsImages`, `stream(prompt:image:maxTokens:)`) : compilation impossible sans
   eux.
2. `AttributeScopes.SpeechAttributes.TimeRangeAttribute.Value` est supposé `CMTimeRange` (non confirmé par la
   documentation consultée). En cas d'erreur, adapter `timedWords` dans `AnalyzerCaptionEngine.deliver`.
3. WhisperKit 1.1.1 n'a pas encore été compilé avec Xcode 26 ni pour le simulateur sur cette CI.
4. **Tokenizer** : au premier chargement, WhisperKit va chercher le tokenizer sur huggingface.co. Le réseau est
   donc requis une fois, juste après le téléchargement. Hors ligne avant ce moment, l'état passe à « échec » et
   on garde Apple.
5. Profil « Salle » : sans annulation d'écho, la voix de l'assistant peut être captée. Filtres textuels
   seulement (`SpeechEchoFilter`, garde de 0,8 s).
6. L'écran n'est pas gardé allumé quand seul l'assistant écoute : `refreshIdleTimer` d'AppModel est privé et ne
   suit que les sous-titres.
7. Appui « parler » depuis l'état éteint : le démarrage du moteur fait perdre ~1 s de parole.
8. Faux positif de règle : une phrase de ≤ 5 mots contenant « gèle », « gel »… (ex. « il gèle demain ») est
   prise pour « pause ».
9. Commandes à règles : si « Réponses à voix haute » de l'app est actif, la réponse est dite par le
   synthétiseur d'AppModel. Ce synthétiseur n'est pas filtré comme écho par l'assistant.
10. Concurrence : mode Swift 5. Des avertissements Sendable sont probables (fermetures `Timer`, `CGImage`), sans
    erreur attendue.

## 10. Essais sur appareil (à faire)

1. CI : compilation appareil + simulateur, `swift test` NexusCore.
2. iPad M4 :
   - sous-titres Apple seuls ;
   - délai perçu ;
   - « Nexus » dans le texte ;
   - téléchargement Large Turbo (Wi-Fi), première préparation, correction de phrases, mémoire, chauffe sur
     10 min.
3. iPhone 12 : idem avec Small, puis Base. Repli `DictationTranscriber` si `SpeechTranscriber` est
   indisponible.
4. Assistant :
   - consentement, témoin ;
   - « Nexus, c'est quoi ? » avec un objet sélectionné ;
   - « Nexus, lis le texte » ;
   - « Nexus, sous-titres » ;
   - « stop » pendant la réponse ;
   - appui maintenu ;
   - pincement pouce-majeur ;
   - avec puis sans sous-titres actifs (bascule de source) ;
   - casque Bluetooth ;
   - appel entrant ;
   - arrière-plan (tout s'arrête et s'efface).
5. Dictée d'une question avec sous-titres actifs : plus de pause, aucune perte.
6. Mode avion : tout marche sauf le téléchargement du modèle.
7. Refus du micro, puis refus de la reconnaissance vocale : messages clairs.
