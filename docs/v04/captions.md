# v0.4 — Sous-titres en direct (lot « captions »)

Afficher en direct ce que disent les personnes autour de l'utilisateur (réunions, personnes sourdes ou
malentendantes), avec une transcription consultable et un « Résumé de réunion » local.

Choix validés avec l'utilisateur :
- **aucune distinction des voix** (pas d'empreinte vocale, donc pas de biométrie des tiers) : une nouvelle
  « réplique » commence après une pause (> 1,2 s) ou quand la réplique devient trop longue ;
- activation **explicite**, témoin rouge visible « Micro · sous-titres » tant que le micro est ouvert ;
- **rien d'enregistré** : texte en RAM seulement, effacé à l'arrêt et au passage en arrière-plan ;
  export uniquement par un partage manuel (feuille de partage) ;
- tout sur l'appareil, hors ligne (exception : sous iOS 26, le système peut télécharger **une fois** le
  modèle français d'Apple via `AssetInventory` ; la progression est affichée).

## Statut (simulation / prototype / réel)

| Élément | Fichier | Statut |
|---|---|---|
| Modèle de transcription borné, répliques par pauses, recherche, export, statistiques | `NexusCore/Sources/NexusCore/Captions.swift` | Réel, testé (`swift test`) |
| Analyse de conversation déterministe (mots-clés, questions, actions/décisions, dates/heures) | idem | Réel, testé — heuristiques, pas de compréhension du sens |
| Politique de relance du moteur classique (pause, limite ~1 min) | idem (`CaptionRotationPolicy`) | Réel, testé |
| Moteur iOS 26 `SpeechAnalyzer` + `SpeechTranscriber` (fr-FR, volatil + final, `AssetInventory`) | `NexusVision/App/CaptionService.swift` (`AnalyzerCaptionEngine`) | Prototype : **non compilé localement**, non mesuré sur iPad |
| Repli iOS 17–25 `SFSpeechRecognizer` sur l'appareil (`requiresOnDeviceRecognition = true`) | idem (`LegacyCaptionEngine`) | Prototype, non mesuré |
| Micro `AVAudioEngine`, session audio, interruptions, route (AirPods), autorisations | idem (`CaptionAudioCapture`, `CaptionService`) | Prototype, non mesuré |
| Bandeau Liquid Glass, panneau Transcription / Résumé, bouton du dock, témoin, réglages | `NexusVision/UI/CaptionsView.swift` | Prototype |
| Mode démo `-NexusCaptionsDemo` (faux transcript marqué « SIMULATION ») | `CaptionService.startDemo()` + `CaptionDemo` (NexusCore) | Simulation explicite |
| Résumé par IA locale | point d'extension `CaptionService.summarize` | Contrat seulement (à brancher sur `AnswerService`) |

Rien n'a pu être compilé ici (pas de Mac ni de Swift) : la CI GitHub Actions est la première compilation.

## API

### NexusCore (`Captions.swift`, Foundation seulement)

```swift
public struct CaptionConfig { pauseThreshold = 1.2; maxLineDuration = 20; maxLineWords = 45; maxLines = 800; maxAge = 1800 }
public struct CaptionLine: Identifiable { id; text; start; end; wordCount; duration }       // réplique finalisée
public struct CaptionVolatile { text; start; end }                                          // texte en cours
public struct CaptionDisplayLine: Identifiable { id; finalText; volatileText; start; text }
public struct CaptionTranscript {
    var config; private(set) lines; volatile; revision; droppedLineCount; nextID
    var isEmpty; lastEnd
    mutating func setVolatile(_ text:, start:, end:)      // remplace la traîne (vide → retirée)
    mutating func clearVolatile()
    @discardableResult mutating func commit(_ text:, start:, end:) -> Int?   // fusion si pause < seuil
    mutating func clear()
    func displayLines(limit:) -> [CaptionDisplayLine]       // traîne volatile comprise, id stable
    func search(_ query:) -> [CaptionLine]                 // sans accents ni casse
    func stats() -> CaptionStats                            // mots, durée, temps de parole, mots/min
    func plainText(timestamps: Bool = true, includeVolatile: Bool = false) -> String
    static func timestamp(_ seconds:) -> String            // « 1:05 », « 1:02:03 »
}
public enum CaptionText { clean, join, wordCount, fold, phraseKey, contains(_:phrase:) }
public enum CaptionAnalyzer {
    static func analyze(_ lines:, keywordLimit: 10, minKeywordCount: 2, highlightLimit: 40) -> CaptionSummary
    static func sentences(in:) / isQuestion(_:) / actionKind(_:) / timeExpressions(in:) / keywords(in:limit:minCount:)
    static let stopWords: Set<String>
}
public struct CaptionSummary { stats; keywords; questions; actions (actions + décisions); timeMentions; decisions; isEmpty; text() }
public struct CaptionRotationPolicy { observe(text:now:); decide(now:) -> .keep | .finalize(byLimit:) | .restartSilently; segmentStart; segmentEnd }
public enum CaptionLevel { static func normalized(rms:) -> Double }   // −55 dB → 0, −5 dB → 1
public enum CaptionDemo { static let script: [Line]; static var totalDuration }
```

### App (`CaptionService.swift`)

```swift
@MainActor final class CaptionService: ObservableObject {
    enum State { idle, preparing(String), downloading(Double?), listening, paused(String?), failed(String) }
    enum EngineKind { none, speechAnalyzer, legacy, simulation }
    enum AudioProfile { room /* .measurement */, conversation /* .voiceChat + traitement de la voix (anti-écho) */ }
    enum TextSize { standard, large, extraLarge, huge, giant }   // ×0,85 … ×2,2

    static let demoLaunchArgument = "-NexusCaptionsDemo"
    static let panelLaunchArgument = "-NexusCaptionsPanel"
    static let summaryLaunchArgument = "-NexusCaptionsSummary"

    @Published private(set) var state, transcript, engineKind, isSimulation, isListening, inputName, notice,
                                aiSummary, isSummarizing, canSummarize
    let meter: CaptionMeter                      // vu-mètre, observable à part (le texte n'est pas redessiné 20×/s)
    @Published var textSize, opaqueBackground, highContrast, bannerLines, showTimestamps, audioProfile,
                   preferModernEngine           // préférences persistées (UserDefaults) — jamais le texte
    var summarize: ((String) async -> String?)?  // point d'extension IA locale (bouton « Résumer »)
    var onWillStartMicrophone: (() -> Void)?     // un seul usage du micro à la fois (dictée)
    var isPresented, isStartingOrRunning, isPaused, modernEngineSupported

    func start()                 // autorisations → session audio → SpeechAnalyzer (iOS 26) sinon repli
    func pause(reason:)          // micro coupé tout de suite, texte gardé, finalisation du texte en cours
    func resume(); func togglePause()
    func stop()                  // micro coupé ET texte effacé
    func purgeForBackground()    // = stop() (appelé en arrière-plan)
    func clearText()             // efface sans couper l'écoute
    func startDemo()             // simulation « SIMULATION », sans micro ni autorisation
    func displayLines(limit:) -> [CaptionDisplayLine]
    func summary() -> CaptionSummary              // en cache tant que le texte finalisé ne change pas
    func exportText(includeSummary:) -> String    // pour le partage manuel
    func requestAISummary()                       // appelle `summarize` (fenêtre des ~6 000 derniers caractères)
}
```

### Interface (`CaptionsView.swift`)

- `CaptionsOverlay(service:compact:maxWidth:)` — bandeau + panneau + confirmation d'arrêt ; lit les arguments
  `-NexusCaptionsPanel` / `-NexusCaptionsSummary` (ouverture du panneau 1,5 s après l'apparition).
- `CaptionsDockButton(service:)` — démarre ; si actif : arrête (confirmation si du texte existe).
- `CaptionsMicIndicator(service:)` — pastille pour la capsule du haut (invisible si inactif).
- `CaptionsSettingsSection(service:)` — section de `Form`.
- Interne : `CaptionsBanner`, `CaptionsPanel`, `CaptionsStatusPill`, `CaptionsLevelMeter`, `CaptionLineText`,
  `CaptionHistoryRow`, `CaptionHighlightRow`, `CaptionFlowLayout`, modificateur `captionsStopConfirmation`.

Composants existants réutilisés : `nexusGlass`, `DockButton`, `RecordingDot`, `NexusBackdrop`, `ActivityView`,
`nexusGlassButton`, `nexusProminentButton`, `nexusSheetBackground`, `PressScaleStyle`, `Theme`.

## Branchements (à intégrer — je n'ai modifié aucun fichier existant)

### 1. `NexusVision/App/AppModel.swift`

a) Propriété, à côté des modules (`let camera: CameraService`) :
```swift
    /// Sous-titres en direct (micro, sur l'appareil, texte en RAM seulement).
    let captions = CaptionService()
```
(`CaptionService()` est `@MainActor` ; si le compilateur refuse l'initialiseur par défaut de la propriété,
déclarer `let captions: CaptionService` et écrire `captions = CaptionService()` dans `init()` avec les autres
modules.)

b) Arguments de lancement, dans `init()`, remplacer :
```swift
        } else if args.contains(Self.demoLaunchArgument) {
```
par :
```swift
        } else if args.contains(Self.demoLaunchArgument) || args.contains(CaptionService.demoLaunchArgument) {
```
puis, juste après le bloc `if let image … else if … else if phase == .stopped { start() }` :
```swift
        // Sous-titres simulés (CI) : implique la démo caméra pour que le HUD soit visible.
        if args.contains(CaptionService.demoLaunchArgument) {
            captions.startDemo()
        }
```

c) Purge en arrière-plan, dans `enterBackground()` (après `synthesizer.stopSpeaking(at: .immediate)`) :
```swift
        // Sous-titres : micro coupé et texte effacé (rien ne survit hors de l'écran).
        captions.purgeForBackground()
```

d) Fin de la démo caméra : dans `stop()`, au début du bloc `if isDemo || isPhotoMode {` :
```swift
            if isDemo && captions.isSimulation { captions.stop() }
```
(Les vrais sous-titres, eux, restent indépendants de la caméra : un utilisateur sourd peut les garder caméra
coupée — voir ContentView 2d pour que le bandeau et son témoin restent visibles.)

e) Écran allumé pendant les sous-titres. Remplacer dans `cameraRunningChanged(_:)` :
```swift
        UIApplication.shared.isIdleTimerDisabled = effective || (isDemo && isCapturing)
```
par :
```swift
        UIApplication.shared.isIdleTimerDisabled = effective || (isDemo && isCapturing) || captions.isListening
```
remplacer les deux `UIApplication.shared.isIdleTimerDisabled = false` (dans `haltCapture()` et `leaveDemo()`) par :
```swift
        UIApplication.shared.isIdleTimerDisabled = captions.isListening
```
et ajouter (nécessite `import Combine` en tête de fichier et une propriété
`private var captionsIdleCancellable: AnyCancellable?`), à la fin de `init()` :
```swift
        captionsIdleCancellable = captions.$isListening
            .removeDuplicates()
            .sink { [weak self] listening in
                guard let self else { return }
                UIApplication.shared.isIdleTimerDisabled = listening || self.cameraRunning || (self.isDemo && self.isCapturing)
            }
```

f) Un seul usage du micro à la fois (lot assistant : `answers.dictation`), à la fin de `init()` une fois
`answers` créé :
```swift
        captions.onWillStartMicrophone = { [weak self] in self?.answers.dictation.cancel() }
        answers.dictation.onWillStart = { [weak self] in
            self?.captions.pause(reason: "Pause pendant la dictée d'une question")
        }
```
`CaptionService` ne touche à la session audio à l'arrêt que si elle est encore dans sa configuration
(`.playAndRecord` + son mode) : il ne casse pas une dictée qui l'aurait reprise entre-temps.

g) Résumé par l'IA locale (facultatif). Ajouter dans `AnswerService` (lot assistant, `engine` y est privé) :
```swift
    /// Résumé d'une transcription de sous-titres par l'IA de l'appareil ; nil si indisponible ou en erreur.
    func summarizeTranscript(_ transcript: String) async -> String? {
        guard engine.availability().isAvailable else { return nil }
        let prompt = """
        Voici la transcription automatique d'une conversation en français. Les voix ne sont pas distinguées et la \
        reconnaissance peut contenir des erreurs. Résume-la en 3 à 6 puces courtes : sujets, décisions, actions à \
        faire (avec les dates citées), questions restées ouvertes. N'invente rien et n'attribue aucun propos à une \
        personne précise.

        \(transcript)
        """
        var last = ""
        do {
            for try await partial in engine.stream(prompt: prompt, maxTokens: 400) { last = partial }
        } catch {
            return nil
        }
        let result = last.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
```
puis dans `AppModel.init()` :
```swift
        captions.summarize = { [weak self] text in await self?.answers.summarizeTranscript(text) }
```
(si l'IA répond nil, le panneau affiche « Résumé indisponible pour le moment. »). Le bouton
« Résumer » n'apparaît que si `summarize` est branché. Attention : si `AppleOnDeviceEngine` garde une session
avec historique, il faut une session neuve pour ce résumé (sinon mélange avec les questions sur les objets).

h) Synthèse vocale (`speak(_:)`) — cohabitation, voir plus bas. Facultatif, pour ne pas sous-titrer la propre
voix de l'app en mode « Salle », au début de `speak(_:)` :
```swift
        if captions.isListening && captions.audioProfile == .room {
            showToast("Réponse non lue : les sous-titres écoutent la salle.")
            return
        }
```

### 2. `NexusVision/UI/ContentView.swift` (`MainHUDView`)

a) iPad (`regularHUD`), dans le `VStack(spacing: 14)` du bas, entre le `HStack` (fiche + console) et le dock :
```swift
                CaptionsOverlay(service: model.captions, maxWidth: 820)
```
b) iPhone portrait (`portraitPhoneHUD`), juste avant `if !typingCompact { dock(...) }` :
```swift
            if !typingCompact {
                CaptionsOverlay(service: model.captions, compact: true)
            }
```
c) iPhone paysage (`landscapePhoneHUD`), dans la colonne centrale, avant `console(maxLines: …)` :
```swift
                CaptionsOverlay(service: model.captions, compact: true, maxWidth: 420)
```
d) Caméra arrêtée : dans `body`, branche `else` (où se trouve `StoppedView`), pour que le bandeau et son témoin
restent visibles si les sous-titres tournent sans caméra :
```swift
                    StoppedView(onSettings: { showSettings = true })
                        .transition(.opacity)
                    CaptionsOverlay(service: model.captions)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                        .frame(maxHeight: .infinity, alignment: .bottom)
```
(Optionnel : un bouton « Sous-titres seulement » dans `StoppedView` : `CaptionsDockButton(service: model.captions)`.)

### 3. `NexusVision/UI/HUDChrome.swift` (le dock et la capsule y sont définis)

a) `ControlDock.mainDock`, après le `PhotoPickerButton { … }` :
```swift
            CaptionsDockButton(service: model.captions)
```
b) `TopStatusBar.content(showName:showMetrics:)`, juste après `ModeBadge()` :
```swift
            CaptionsMicIndicator(service: model.captions)
```

### 4. `NexusVision/UI/SettingsView.swift`

a) Dans le `Form`, après `assistantSection` :
```swift
                CaptionsSettingsSection(service: model.captions)
```
b) Le pied de `assistantSection` dit « Le micro n'est pas utilisé » : devient faux. Remplacer par :
```swift
            Text("Synthèse vocale française de l'appareil. Le micro ne sert que si vous dictez une question ou activez les sous-titres.")
```
c) `privacySection` : ajouter une ligne (style existant `PrivacyRow` si adapté) : « Sous-titres : micro ouvert
seulement à votre demande (témoin rouge), transcription sur l'appareil, voix non distinguées, texte effacé à
l'arrêt et en arrière-plan. »

### 5. `project.yml` (section `info: properties`, qui génère `Info.plist`) — à fusionner avec le lot assistant

```yaml
        NSMicrophoneUsageDescription: "Nexus Vision utilise le micro seulement quand vous dictez une question ou activez les sous-titres. Le son est transcrit sur l'appareil, jamais enregistré ni envoyé."
        NSSpeechRecognitionUsageDescription: "La reconnaissance vocale transforme en texte, directement sur l'appareil, votre voix (dictée) ou les paroles autour de vous (sous-titres), sans envoi ni enregistrement."
```
Sans `NSMicrophoneUsageDescription`, iOS **termine l'app** à la première demande d'accès au micro.

### 6. CI (`.github/workflows/ios.yml`, étape des captures simulateur) — facultatif

```bash
          xcrun simctl terminate "$DEV" $BID || true
          xcrun simctl launch "$DEV" $BID -NexusDemo -NexusCaptionsDemo; sleep 8; shoot "$DEV" 6-ipad-sous-titres; alive "$DEV" "sous-titres"
          xcrun simctl terminate "$DEV" $BID || true
          xcrun simctl launch "$DEV" $BID -NexusDemo -NexusCaptionsDemo -NexusCaptionsSummary; sleep 9; shoot "$DEV" 7-ipad-resume-reunion
          xcrun simctl terminate "$PHONE" $BID || true
          xcrun simctl launch "$PHONE" $BID -NexusDemo -NexusCaptionsDemo -NexusCaptionsPanel; sleep 9; shoot "$PHONE" 8-iphone-transcription
```
La démo ne demande aucune autorisation (aucun micro) : elle tourne sur le simulateur.

### 7. `docs/ARCHITECTURE.md`

Ajouter une section « v0.4 — Sous-titres en direct » reprenant la partie **API** ci-dessus.

## Fonctionnement

### Moteurs
1. **iOS 26** (`AnalyzerCaptionEngine`) : `SpeechTranscriber.isAvailable` →
   `SpeechTranscriber.supportedLocale(equivalentTo: fr-FR)` → `SpeechTranscriber(locale:, transcriptionOptions: [],
   reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])` → `AssetInventory.status(forModules:)`,
   si besoin `assetInstallationRequest(supporting:)` + `downloadAndInstall()` (progression `request.progress`
   affichée) → `SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:)` → `SpeechAnalyzer(modules:)`,
   `prepareToAnalyze(in:)`, `start(inputSequence:)` sur un `AsyncStream<AnalyzerInput>` alimenté par le tap du
   micro (conversion `AVAudioConverter` vers le format de l'analyseur — sans elle : aucun texte et aucune erreur).
   Résultats : `result.text` (AttributedString → String), `result.range` (CMTimeRange → secondes), `result.isFinal`.
   Arrêt : `finalizeAndFinishThroughEndOfInput()` (garde-fou 3 s → `cancelAndFinishNow()`).
   Référence : WWDC25 « Bring advanced speech-to-text to your app with SpeechAnalyzer » et la page
   developer.apple.com `SpeechAnalyzer` (vérifiées : signatures `status(forModules:)`, `AnalyzerInput(buffer:)`,
   `ReportingOption.volatileResults`, `ResultAttributeOption.audioTimeRange`, `supportedLocales { get async }`).
2. **Repli** (`LegacyCaptionEngine`, iOS 17–25, ou si le moteur iOS 26 échoue / est désactivé dans les
   réglages) : `SFSpeechRecognizer(locale: fr-FR)` ; si `supportsOnDeviceRecognition == false` → message clair et
   **aucun envoi serveur** ; `requiresOnDeviceRecognition = true`, `addsPunctuation = true`, résultats partiels.
   La requête est close et relancée quand le texte ne change plus depuis 1,2 s (fin de réplique), après 45 s dès
   0,5 s de stabilité, et de force à 55 s (limite ~1 min) ; le texte courant est livré comme finalisé avant
   chaque relance (`CaptionRotationPolicy`, testée). Erreur 1110 (« aucune parole ») ignorée ; 4 autres erreurs
   de suite → échec affiché.

### Audio et cohabitation avec la synthèse vocale
- Session `.playAndRecord`, options `[.defaultToSpeaker, .allowBluetooth]` (AirPods en entrée ; sortie sur le
  haut-parleur, pas l'écouteur). Mode `.measurement` (profil « Salle », traitement minimal, recommandé par Apple
  pour la reconnaissance, meilleur pour des voix éloignées) ou `.voiceChat` + `setVoiceProcessingEnabled(true)`
  (profil « Conversation », annulation d'écho).
- La configuration précédente de la session (catégorie, mode, options) est mémorisée et **restaurée** à la pause
  ou à l'arrêt : `AVSpeechSynthesizer` de `AppModel` retrouve son comportement d'avant. Pendant l'écoute, il
  parle à travers la même session (`.playAndRecord` autorise la lecture) : **en profil « Salle », la voix de
  l'app est elle-même sous-titrée** (pas d'anti-écho) — branchement facultatif 1h, ou profil « Conversation ».
- Interruptions (appel, Siri, autre app) : pause avec la raison affichée ; reprise automatique si le système
  indique `.shouldResume`, sinon bouton Reprendre. Changement de route (AirPods branchés / retirés) :
  `AVAudioEngineConfigurationChange` → tap réinstallé au nouveau format (le repli ouvre une nouvelle requête).
  `mediaServicesWereReset` → pause + redémarrage.
- Autorisations : micro (`AVAudioApplication.requestRecordPermission`) puis reconnaissance vocale
  (`SFSpeechRecognizer.requestAuthorization`, demandée aussi pour le moteur iOS 26 par prudence) ; refus → message
  indiquant le chemin dans Réglages, rien d'autre ne démarre.
- Le tap audio tourne sur le fil temps réel : il ne touche à aucun objet `@MainActor` (fabriques `nonisolated`,
  objets `@unchecked Sendable` verrouillés) ; le niveau est renvoyé au plus 20 fois/s sur le fil principal.

### Répliques et mémoire
- Pas d'identification de la personne qui parle. Le changement de réplique est seulement une pause ≥ 1,2 s, ou
  une réplique > 20 s / > 45 mots.
- Traîne volatile affichée plus claire, à la suite de la dernière réplique ; quand elle est finalisée elle garde le
  même identifiant (pas de saut).
- Mémoire bornée : 800 répliques au plus, rien de plus vieux que 30 min avant la plus récente ; le panneau signale
  le retrait. Texte jamais écrit sur disque ; préférences d'affichage seules dans `UserDefaults`.

### Analyse « Résumé de réunion » (locale, déterministe)
- Mots-clés : fréquence ≥ 2, ≥ 3 lettres, sans mots vides français ni mots de remplissage de l'oral (« euh »,
  « ben »…), élisions retirées (« l'équipe » → « équipe »).
- Questions : « ? » final, « est-ce que », inversion (« pouvez-vous », « a-t-il »), ou mot interrogatif en tête
  d'une phrase qui ne finit pas par « . » (« Quand on aura fini, on part. » n'est pas une question).
- Actions / décisions : expressions (« il faut », « on doit », « à faire », « je m'en occupe », « n'oubliez pas »,
  « on se retrouve »… / « on a décidé », « c'est validé », « on part sur »…), mots entiers seulement.
- Dates et heures : « jeudi prochain », « demain matin », « le 3 mars », « 14h30 », « 10:15 », « dans deux
  semaines »… (expression régulière ICU, accents tolérés).
- Un toucher sur une question/action ouvre la transcription à ce passage ; un mot-clé lance la recherche.

### Interface
- Bandeau en bas, Liquid Glass (repli matériau iOS 17), ou fond noir opaque / contraste élevé ; texte arrondi
  semi-gras, taille ×0,85 à ×2,2 au-dessus de Dynamic Type ; 1 à 4 lignes ; défilement doux (instantané si
  « Réduire les animations ») ; fondu en haut. Commandes toujours visibles : pause/reprise, agrandir, arrêter.
- Pastille « Micro · sous-titres » (point rouge pulsé) dès que le micro est ouvert ; « SIMULATION » en ambre en démo.
- Arrêter = effacer : confirmation si du texte existe, avec accès au partage d'abord.
- Panneau : onglets Transcription (recherche sans accents, surlignage, horodatage, texte sélectionnable, suivi du
  direct) et Résumé (statistiques, IA locale si branchée, mots-clés, questions, actions/décisions, dates) ;
  menus Affichage et Partager (transcription seule ou avec résumé) ; Effacer.
- VoiceOver : bandeau = élément « Dernières paroles » (valeur = 2 dernières lignes, trait « mise à jour
  fréquente »), pastilles et boutons libellés en français, rangées de l'historique lues « À 1:05 : … ».

## Tests

`NexusCore/Tests/NexusCoreTests/CaptionsTests.swift` (22 tests) : fusion/scission des répliques (pause, mots,
durée), texte vide, temps non finis, traîne volatile (continuation, nouvelle ligne avec identifiant futur,
chevauchement), bornes mémoire (nombre, âge, identifiants jamais réutilisés), statistiques et mots/min,
horodatage, recherche sans accents, export texte, outils de texte, découpage en phrases, questions (positifs et
négatifs), actions/décisions, dates/heures (dont « après-midi » ≠ « midi », « 3 habitants » ≠ « 3 h »),
mots-clés, analyse complète du script démo, politique de relance, niveau sonore.
**Non exécutés ici** (pas de Swift local) : ils tournent dans la CI (`swift test`).

## Risques de compilation repérés (à surveiller au premier passage CI)

- `analyzer.cancelAndFinishNow()` : documenté `async` non `throws` ; appelé avec `try? await` (simple
  avertissement si non `throws`, compile dans les deux cas).
- `.allowBluetooth` peut être déprécié dans le SDK iOS 26 (renommé `.allowBluetoothHFP`) : avertissement seulement.
- Fermetures `@MainActor` stockées dans `CaptionAudioCapture` et appelées via `MainActor.assumeIsolated` depuis
  `DispatchQueue.main` : correct en Swift 5 ; d'éventuels avertissements de `Sendable`.
- `SFSpeechRecognizer.recognitionTask(with:resultHandler:)` reçoit une fermeture non `@Sendable` fabriquée hors
  acteur : avertissement possible avec le SDK iOS 26, pas d'erreur en mode Swift 5.
- Dépendances à des types d'autres fichiers : `DockButton`, `RecordingDot` (HUDChrome), `ActivityView`
  (PhotoDiagnosticViews), `NexusBackdrop` (StatusScreens) — si un autre lot les renomme, adapter.

## Limites

- Pas de distinction des voix (choix de vie privée) : une pause n'est pas toujours un changement de personne,
  et deux personnes qui s'enchaînent sans pause restent dans la même réplique.
- Qualité dépendante de la distance, du bruit, des voix superposées et de l'accent ; pas de vocabulaire
  personnalisé avec SpeechAnalyzer (iOS 26.0).
- Le repli classique coupe au plus tard à 55 s de parole continue : quelques mots peuvent être tronqués à la
  relance.
- Analyse de conversation = repérage par expressions, pas compréhension ; faux positifs possibles (« on va »).
- Le résumé IA (si branché) dépend d'Apple Intelligence ; il n'est lancé que sur demande.
- Pas une aide auditive certifiée ni un dispositif médical.

## À mesurer sur l'iPad Pro M4 (et l'iPhone 12)

1. Délai parole → texte volatil, et → texte finalisé (cible : < 1 s pour le volatil), moteurs iOS 26 et classique.
2. Exactitude (taux d'erreur de mots) sur un texte lu, à 1 m, 3 m et 5 m ; salle calme / bruyante ; profils
   « Salle » et « Conversation » ; micro intégré et AirPods.
3. Premier lancement iOS 26 : présence du modèle français, durée du téléchargement, comportement hors ligne.
4. Pertes de texte aux relances du repli (pause, 45 s, 55 s) ; interruptions (appel), AirPods branchés / retirés.
5. Mémoire sur 30 min de réunion (bornes), CPU, chauffe et batterie avec caméra + sous-titres simultanés.
6. Cohabitation avec la synthèse vocale (réponses lues) et avec la dictée d'une question.
7. Lisibilité (tailles, contraste) avec des personnes sourdes ou malentendantes, si elles l'acceptent.
