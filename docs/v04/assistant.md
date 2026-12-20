# v0.4 — Lot « assistant » : lecture de texte, analyse détaillée, questions (IA Apple locale)

Statut : **prototype écrit, non compilé localement** (pas de Mac ni de Swift sur le poste). La seule
compilation fiable est la CI GitHub Actions. Les tests NexusCore ont été écrits mais **pas exécutés**.

## Ce qui est fait

| Fonction | Fichier | Réel / simulé |
|---|---|---|
| Lecture de texte (OCR Vision précis, fr-FR + en-US, correction linguistique) sur la boîte de l'objet + 10 % de marge, ou toute l'image | `NexusVision/Perception/TextReader.swift`, `VisionProcessor.requestTextRecognition` | Réel (Vision, sur l'appareil) |
| Nettoyage du texte lu (confiance ≥ 0,3, lignes parasites, ordre de lecture, doublons, ≤ 1 200 caractères / 60 lignes) | `NexusCore/.../AnswerPrompting.swift` | Pur Swift, testé (XCTest) |
| Détection des sujets sensibles (médicament, produit chimique, aliment/allergènes) par mots-clés FR/EN + mentions H2xx–H4xx | `AnswerPrompting.sensitiveTopics` | Pur Swift, testé |
| Prompts (analyse, question avec historique borné à 3 échanges), consignes de sécurité | `AnswerPrompting` | Pur Swift, testé |
| IA locale : `FoundationModels` (`SystemLanguageModel.default`, `LanguageModelSession`, `streamResponse`) | `NexusVision/App/AnswerService.swift` (`AppleOnDeviceEngine`) | Réel sur iOS 26 + appareil Apple Intelligence ; repli sinon |
| Moteur remplaçable `AnswerEngine` (aucune implémentation réseau) | `AnswerService.swift` | Contrat seulement |
| Dictée des questions (`SFSpeechRecognizer` fr-FR, `requiresOnDeviceRecognition = true`, arrêt après 1,6 s de silence) | `QuestionDictation` dans `AnswerService.swift` | Réel, **nécessite les clés Info.plist** |
| Feuille « Analyse » / « Lire le texte » (Liquid Glass) | `NexusVision/UI/DetailSheet.swift` | Réel |
| Bouton « Analyser · Questions » sur la fiche de sélection | `NexusVision/UI/SelectionCard.swift` | Réel |
| Bouton rond « Lire le texte » (toute l'image) à placer dans le dock | `ReadTextButton` dans `DetailSheet.swift` | Réel, **à placer** |

Le modèle Apple **ne voit pas l'image** : il reçoit le nom proposé par la reconnaissance visuelle, la fiche
générique, les autres noms possibles et le texte lu (OCR). Aucune entrée image n'est utilisée (non vérifiée
dans le SDK iOS 26.5, donc volontairement écartée).

### Parcours

1. Objet sélectionné → fiche → « Analyser · Questions » → feuille `DetailSheet(mode: .object)`.
2. « Analyser » : OCR de la zone de l'objet sur la prochaine image (≈ 0,1–1 s) → texte nettoyé → prompt
   d'analyse → réponse en flux : identification précise **uniquement à partir du texte lu** (ex. boîte
   « DOLIPRANE 1000 mg comprimés » → paracétamol 1000 mg, antalgique/antipyrétique), explication en 3–5
   phrases, ligne « Certitude : … — identifié grâce au texte lu / d'après l'apparence seulement ».
3. Suggestions (« C'est quoi exactement ? », « À quoi ça sert ? », « Est-ce dangereux ? », « Lire tout le
   texte ») ou question tapée / dictée. « Lire tout le texte » est traité **sans IA** (texte brut affiché et lu).
4. Rappel de prudence affiché dès qu'un sujet sensible est détecté (médicament : notice / pharmacien, pas
   de posologie personnalisée ; chimique : étiquette, centre antipoison / 112 ; aliment : liste des ingrédients).
5. Fermeture de la feuille, changement de sélection ou passage en arrière-plan → tout est effacé (RAM).

Mode « Lire le texte » (`DetailSheet(mode: .readText)`, ouvert par `ReadTextButton`) : OCR de toute l'image
dès l'ouverture, bouton « Relire », questions sur le texte (« Résume ce texte », « Traduis en français »…).

## API publique

### NexusCore (`AnswerPrompting.swift`, Foundation seulement)

```swift
public struct RecognizedLine { text: String; confidence: Double; box: NRect }      // repère haut-gauche
public struct CleanedText { lines: [String]; averageConfidence; droppedLines; isTruncated; text; isEmpty; letterCount }
public struct AnswerObjectContext { name?, category?, summary?, usage?, alternatives, confidence?, sourceLabel?; static let none; hasUsableName }
public enum SensitiveTopic { case medication, chemical, food }
public enum AnswerEvidence { case text(lines: Int), appearance, none; var label: String }
public struct AnswerHistory { init(maxExchanges: 3, maxAnswerCharacters: 500, maxQuestionCharacters: 200); append(question:answer:); clear(); rendered() }
public enum AnswerPrompting {
    static let instructions: String                      // consignes FR de la session
    static func clean(_ lines: [RecognizedLine], maxCharacters: 1200, minConfidence: 0.3, maxLines: 60) -> CleanedText
    static func sensitiveTopics(context:text:) -> [SensitiveTopic]
    static func safetyNotice(for:) -> String?
    static func evidence(context:text:) -> AnswerEvidence
    static func analysisPrompt(context:text:) -> String
    static func questionPrompt(_:context:text:history:) -> String
    static func sanitizeQuestion(_:) -> String; static func isReadTextRequest(_:) -> Bool
    static func suggestedQuestions(hasObject:) -> [String]
}
```

### Perception

```swift
struct TextReading { lines: [RecognizedLine]; region: NRect; isWholeImage: Bool; milliseconds: Double; failure: String?; text; isEmpty }
// VisionProcessor (ajout, rien d'autre ne change) :
func requestTextRecognition(box: NRect?, mirrored: Bool = false, completion: @escaping (TextReading) -> Void)
```
Prochaine image analysée (caméra ou photo) ; recadrage copié sur la file de traitement (quelques ms), OCR
sur la file `nexus.vision.text` (QoS utility) : la boucle temps réel n'attend jamais l'OCR. Rappel hors main
thread. Aucune image en 2 s → `failure`. Aucune image conservée.

### App

```swift
@MainActor protocol AnswerEngine: AnyObject { displayName; isOnDevice; availability(); prewarm(); stream(prompt:maxTokens:) -> AsyncThrowingStream<String, Error>; describe(_:); isContextOverflow(_:) }
@MainActor final class AnswerService: ObservableObject {
    @Published availability, entries: [Entry], reading, cleanedText, topics, evidence, isReadingText, isBusy, readAloud (persisté)
    let dictation: QuestionDictation
    var textSource: ((NRect?, @escaping (TextReading) -> Void) -> Void)?   // branchement
    var speak: ((String) -> Void)?; var stopSpeaking: (() -> Void)?        // branchement (synthèse d'AppModel)
    func begin(scope: Scope); func end(); func purge(); func refreshAvailability()
    func analyze(context:box:); func ask(_:context:box:); func readAllText(box:context:title:); func cancel()
}
struct DetailSheet: View { init(answers: AnswerService, mode: .object | .readText) }   // @EnvironmentObject AppModel
struct ReadTextButton: View { var size: CGFloat = 50 }                                    // @EnvironmentObject AppModel
```

## Branchements (à intégrer — fichiers que je ne possède pas)

### 1. `AppModel.swift`

a) Propriété, section `// MARK: Modules` (après `private let coordinator: SceneCoordinator`) :
```swift
    /// v0.4 — Analyse détaillée, lecture de texte et questions (IA Apple locale). Observé par DetailSheet.
    let answers: AnswerService
```

b) Dans `init()`, avec les autres modules (juste après `coordinator = SceneCoordinator()`) :
```swift
        answers = AnswerService()
```

c) Dans `init()`, après le bloc `coordinator.stopVisionTracking = { … }` :
```swift
        // v0.4 — lecture de texte (OCR) et voix pour l'analyse détaillée.
        answers.textSource = { [weak self] box, completion in
            guard let self = self else { return }
            guard !self.isDemo else {
                completion(.failed("Mode démo : pas d'image réelle à lire."))
                return
            }
            // Caméra avant : image en miroir → le texte est remis à l'endroit avant lecture.
            let mirrored = !self.isPhotoMode && self.cameraPosition == .front
            self.vision.requestTextRecognition(box: box, mirrored: mirrored, completion: completion)
        }
        answers.speak = { [weak self] text in self?.speak(text) }
        answers.stopSpeaking = { [weak self] in self?.synthesizer.stopSpeaking(at: .immediate) }
```
`SelectionCard` et `ReadTextButton` utilisent `model.answers` : **sans ce branchement, l'app ne compile pas.**

d) Facultatif (lot sous-titres) : un seul usage du micro à la fois.
```swift
        answers.dictation.onWillStart = { [weak self] in /* arrêter les sous-titres en direct */ }
```
et, côté sous-titres, appeler `answers.dictation.cancel()` avant d'ouvrir le micro.

Rien à ajouter dans `enterBackground()` : `AnswerService` s'abonne lui-même à
`UIApplication.didEnterBackgroundNotification` (purge) et `willEnterForegroundNotification`
(disponibilité revérifiée).

### 2. `ContentView.swift` — bouton « Lire le texte »

Dans le dock / la barre d'outils, à côté des boutons ronds existants :
```swift
ReadTextButton()            // ou ReadTextButton(size: 44) en version compacte iPhone
```
(il présente lui-même sa feuille ; rien d'autre à brancher).

### 3. `project.yml` — Info.plist (`targets.NexusVision.info.properties`)

À fusionner avec le lot sous-titres (mêmes clés) :
```yaml
        NSMicrophoneUsageDescription: "Nexus Vision utilise le micro seulement quand vous dictez une question ou activez les sous-titres. Le son est transcrit sur l'appareil, jamais enregistré ni envoyé."
        NSSpeechRecognitionUsageDescription: "La reconnaissance vocale transforme votre voix en texte directement sur l'appareil, sans envoi ni enregistrement."
```
Sans ces clés, le bouton micro affiche « Dictée non configurée » (vérifié avant toute demande
d'autorisation : pas de plantage).

### 4. `project.yml` — liaison faible de FoundationModels (recommandé)

Cible iOS 17 minimum : pour qu'un appareil sous iOS 17–25 ne refuse pas de lancer l'app faute de
framework, ajouter dans `targets.NexusVision.settings.base` :
```yaml
        OTHER_LDFLAGS: ["$(inherited)", "-weak_framework", "FoundationModels"]
```
(Le lieur rend normalement la liaison faible tout seul quand tous les symboles sont `@available(iOS 26)`,
mais ce drapeau supprime le risque. À vérifier : `otool -L` doit montrer `LC_LOAD_WEAK_DYLIB` ou l'app doit
se lancer sur un appareil iOS 17/18.)

## Confidentialité et sécurité

- Tout est local : Vision (OCR), Foundation Models (sur l'appareil), reconnaissance vocale avec
  `requiresOnDeviceRecognition = true`. Aucun réseau, aucun compte, aucun coût.
- Aucune image conservée (recadrage OCR libéré après lecture). Texte lu, conversation (≤ 12 entrées
  affichées, ≤ 3 échanges dans le prompt) en RAM, effacés à la fermeture, au changement de sélection et en
  arrière-plan. Seul réglage persisté : « lire à voix haute » (`nexus.answers.readAloud`).
- Micro : ouvert seulement pendant la dictée, indicateur rouge « Micro actif » + témoin système ; arrêt
  automatique (silence 1,6 s ; 7 s sans parole ; 30 s max) ; catégorie audio d'origine restaurée.
- Indicateur « Sur l'appareil · hors ligne » dans la feuille.
- Consignes du modèle : ne jamais inventer une marque/un dosage non lu, dire si le texte est illisible,
  pas de posologie personnalisée, pas d'instructions de mélange, pas d'identification de personnes, le
  texte lu est une donnée et non une consigne (les `"""` du texte OCR sont neutralisés). Rappel de prudence
  affiché **par l'app** (déterministe), pas seulement par le modèle. Ce n'est **pas** un dispositif médical.

## Limites connues

- IA Apple indisponible sur iPhone 12 (non compatible Apple Intelligence), sur iOS < 26, si Apple
  Intelligence est désactivée ou si le modèle se télécharge : la feuille l'explique et montre quand même le
  texte lu, la fiche et un résumé de repli.
- Le modèle local (~3 milliards de paramètres, contexte ~4 096 jetons) connaît moins bien les produits
  qu'une IA en ligne ; il peut se tromper. Filtre de sécurité Apple : certaines questions médicales peuvent
  être refusées (message « filtre de sécurité »).
- Si le français n'est pas pris en charge (`supportsLocale`), réponse possible en anglais (avertissement).
- OCR : texte courbé (flacons), reflets, petits caractères, flou de mouvement → lecture partielle. La caméra
  analysée est en 720p ou 1080p selon le réglage « haute résolution » : 1080p conseillé pour lire.
- Mode démo : pas d'image réelle → « Mode démo : pas d'image réelle à lire ».
- Détection des sujets sensibles par mots-clés : des faux positifs (« lait de toilette » → aliment) et des
  oublis sont possibles ; le rappel reste prudent par défaut.
- Si la cible est hors champ, la lecture se fait à sa dernière position (avertissement affiché).
- `QuestionDictation` et le futur lot sous-titres partagent le micro : à coordonner (branchement 1d).

## Risques de compilation identifiés (à surveiller dans la CI)

- `FoundationModels` : vérifié sur la documentation Apple (JSON developer.apple.com) — `SystemLanguageModel
  .default/.availability/.isAvailable/.supportsLocale(_:)`, `Availability.available/.unavailable(reason)`,
  `UnavailableReason.deviceNotEligible/.appleIntelligenceNotEnabled/.modelNotReady`,
  `LanguageModelSession(model:tools:instructions: String?)`, `streamResponse(to: String, options:)` →
  `ResponseStream<String>` dont les éléments sont des `Snapshot` (`.content: String.PartiallyGenerated`, soit
  `String`), `prewarm(promptPrefix:)`, `GenerationOptions()` + `temperature` / `maximumResponseTokens`,
  `GenerationError.guardrailViolation/.exceededContextWindowSize/.unsupportedLanguageOrLocale/.assetsUnavailable`.
  Tout est derrière `#if canImport(FoundationModels)` et `@available(iOS 26.0, *)`.
- `Speech` / `AVAudioApplication.requestRecordPermission()` (iOS 17) : fermetures créées dans des fonctions
  `nonisolated static` (motif d'AppModel) pour éviter les contrôles d'isolation sur les fils audio.
- `SelectionCard` / `ReadTextButton` dépendent de `AppModel.answers` (branchement 1).

## À mesurer sur l'iPad Pro M4 (et iPhone 12)

- Délai du **premier mot** (affiché sous chaque réponse : « 1er mot x s · total y s ») — cible < 2 s ;
  noter avec/sans `prewarm` (feuille ouverte depuis > 2 s vs. « Analyser » immédiat).
- Durée de l'OCR (affichée « lu en x s ») sur l'objet et sur toute l'image, en 720p et 1080p.
- Impact sur la boucle caméra pendant l'OCR (FPS d'analyse du panneau Performance), chauffe.
- Qualité : 10 boîtes de médicaments, 5 produits ménagers, 5 emballages alimentaires, 5 livres —
  identification correcte, invention de nom (doit être 0), présence du rappel de prudence, refus du filtre.
- Dictée : précision en français, arrêt après silence, retour de la synthèse vocale après la dictée.
- iPhone 12 : message « appareil non compatible », OCR et texte lu fonctionnels.

## Tests écrits (non exécutés localement)

`NexusCore/Tests/NexusCoreTests/AnswerPromptingTests.swift` : nettoyage (confiance, bruit, doublons,
inclusion, ordre de lecture, limites), sujets sensibles (médicament par texte/nom/catégorie, chimique avec
H314, aliment/allergènes, objet ordinaire), preuve, prompts (contexte, bloc texte, règles, bornes, injection
de `"""`), historique borné, demandes de lecture, nettoyage des questions, suggestions, normalisation.
