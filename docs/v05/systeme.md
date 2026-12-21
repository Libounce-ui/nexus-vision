# Nexus Vision v0.5 — Lot 6 : refonte en « OS » propre

Statut : **prototype non compilé localement**. Il n'y a ni Mac ni Swift sur le poste de développement : seule la CI
GitHub Actions (`.github/workflows/ios.yml`, Xcode 26, SDK iOS 26) compile l'app et lance les tests NexusCore.
Rien n'a été mesuré sur un appareil. Les parties suivantes ont été vérifiées hors Swift, par des portages Python :
l'analyseur de commandes vocales (tous les cas de test passent) et le moteur de suggestions. Les tests de gestes ont
été suivis à la main.

## 1. Objectif

Avant ce lot, l'app avait l'air d'une « application de test » :

- un dock de 8 boutons mêlant fonctions et outils ;
- des mesures techniques dans la capsule du haut ;
- aucune notion d'applis ouvertes.

Ce lot pose une coquille de système :

- un accueil sur la caméra ;
- des applis ouvertes avec un sélecteur façon iPad ;
- plusieurs applis visibles à la fois ;
- un centre de contrôle ;
- des suggestions locales discrètes ;
- toutes les actions accessibles par le toucher, le geste, la voix (lot 2) et le clavier (lot 5).

Aucune fonction existante n'est retirée. L'ancienne interface reste disponible en repli : *Réglages › Développeur ›
Interface v0.4*.

## 2. Conception

| Couche | Rôle | Fichier |
|---|---|---|
| `NexusAppID`, `NexusAppRegistry`, `AppStack` | registre des applis, pile des applis ouvertes (pur, testé) | `NexusCore/SystemApps.swift` |
| `SystemAction`, `SystemActionCatalog`, `SystemCommandParser`, `KeyChord` | table unique des actions + raccourcis + phrases + gestes | `NexusCore/SystemActions.swift` |
| `SuggestionEngine`, `SuggestionRules`, `SuggestionPolicy` | suggestions déterministes, limitées, coupables | `NexusCore/Suggestions.swift` |
| `SystemGestureRecognizer` | gestes système de la main | `NexusCore/SystemGestures.swift` |
| `SystemShell` (@MainActor) | état de la coquille, **porte unique `perform(_:)`** | `NexusVision/App/SystemShell.swift` |
| `SystemRootView` | calques : Vision → fenêtres → suggestion → barre du bas → panneaux → raccourcis | `NexusVision/UI/SystemRootView.swift` |
| `HomeView`, `AppSwitcherView`, `ControlCenterView` | accueil, sélecteur, centre de contrôle | `HomeView.swift`, `AppSwitcherView.swift`, `SystemControlCenter.swift` |
| `SystemWindowsLayer`, `SystemAppContent` | fenêtres flottantes, registre des vues d'applis (branchements) | `SystemWindows.swift` |
| `SystemStatusBar`, `SystemDock`, emplacements `System*Slot` | capsule et dock remis à plat (repli v0.4) | `SystemChrome.swift` |
| `SuggestionChip`, `SystemGestureFeedback`, `HomeGrabber` | petits éléments | `SuggestionsView.swift` |
| `SystemSettingsSection`, `DeveloperSettingsView`, `ShortcutsHelpView` | réglages Système et espace Développeur | `SystemSettings.swift` |
| `SystemShortcutLayer` | raccourcis clavier du catalogue | `SystemKeyboard.swift` |

### 2.1 Applis

Chaque appli a une **présentation** qui décide comment elle s'affiche :

| Appli | Présentation | Comment elle s'affiche |
|---|---|---|
| Vision | `base` | Fond du système, toujours ouverte, ne se ferme pas : on coupe la caméra avec le bouton rouge. |
| Sous-titres | `overlay` | Bandeau v0.4. L'état vient de `CaptionService`. |
| Nexus (assistant) | `window` | Fenêtre. |
| Navigateur | `window` | Fenêtre. |
| Regard | `mode` | L'état vient de `GazeService`. |
| Lire le texte | `modal` | Feuille. |
| Réglages | `modal` | Feuille. |
| Développeur | `modal` | Feuille, visible seulement en mode développeur. |

`AppStack.order` liste les applis de la plus ancienne à la plus récente. La Vision joue le rôle de « bureau » :
quand on la ramène au premier plan, les fenêtres plus anciennes qu'elle sont rangées. Elles restent ouvertes dans le
sélecteur.

Nombre de fenêtres visibles :

- **iPad** : 2. La plus récente est à droite, la précédente à gauche.
- **iPhone portrait** : 1, en bas.
- **iPhone paysage** : 1, à droite.

### 2.2 Maquette texte (iPad, Vision + Nexus + Navigateur + sous-titres)

```
┌──────────────────────────────────────────────────────────────────────────┐
│ (● Caméra) (🎙)            ( 14:32  ● ⌄ )               [Analyser ✕]      │ capsule : toucher = centre de contrôle
│ ┌ Navigateur ───────── ⤡ ✕ ┐     [suggestion]     ┌ Nexus ─────────── ⤡ ✕ ┐│
│ │                          │                      │ Vous : c'est quoi ?   ││
│ │  (lot 5)                 │   ◻ tasse 92 %       │ Nexus : une tasse…    ││
│ │                          │                      │ [chips] [champ ⏎]     ││
│ └──────────────────────────┘                      └───────────────────────┘│
│        « … et donc on se retrouve demain à dix heures »  (sous-titres)     │
│   ( ⊞ │ 👁 💬 ✦ 🧭 📄 👁‍🗨 │ ▣³ ■ )                                           │ dock
│                              ━━━━━━                                       │ barre : accueil / applis ouvertes
└──────────────────────────────────────────────────────────────────────────┘

Accueil (main ouverte 1 s, ⇧⌘H, « Nexus, accueil », barre du bas) :
  14:32                                             Nexus Vision v0.5  ✕
  mardi 21 décembre
  (● Caméra active) (IA locale prête) (🎙 sous-titres) (87 %) (Tiède)
  ┌ Vision ────┐ ┌ Sous-titres ┐ ┌ Nexus ─────┐ ┌ Navigateur ┐
  │ 3 objets   │ │ Écoute      │ │ dernière…  │ │ Ouvert     │
  └────────────┘ └─────────────┘ └────────────┘ └────────────┘
  ┌ Lire le texte ┐ ┌ Regard ┐ ┌ Réglages ┐ (┌ Développeur ┐)
  ✋ main ouverte… · 🎤 « Nexus, ouvre… » · ⌨ ⇧⌘H ⌥⌘A ⌥⌘C ⎋

Applis ouvertes (main ouverte 2 s, ⌥⌘A, barre glissée haut) :
  [ Navigateur ] [ Nexus ✕ ] [ Sous-titres ✕ ] [ Vision ]   ← la précédente est choisie d'office
  glisser une carte vers le haut = fermer · toucher = y revenir
```

### 2.3 Ce qui a quitté le dock, et où le retrouver

| v0.4 (dock) | v0.5 |
|---|---|
| Pause / reprise | Pastille « En pause » de la capsule, centre de contrôle, ⌥⌘P, « pause » / « reprends » (CommandParser) |
| Changer de caméra | Centre de contrôle, « Nexus, change de caméra » |
| Photo | Centre de contrôle, *Réglages › Photo*, « Nexus, analyse une photo » |
| Diagnostic | *Réglages › Système › Développeur*, tuile du centre de contrôle (mode développeur), ⇧⌘D (mode développeur) |
| Réglages | Accueil, centre de contrôle, ⌘, , « Nexus, ouvre les réglages » |
| Démo | Centre de contrôle (en plus de *Réglages › Simulation*) |
| Regard | Dock (iPad), accueil, centre de contrôle, *Réglages* |
| Lire le texte, sous-titres, arrêt | Restent dans le dock |
| Actions de la sélection | Inchangées : elles « bourgeonnent » au-dessus du dock |
| Mesures i/s et latence | Capsule, en mode développeur seulement |
| Panneau Performance | *Réglages › Système › Développeur* |

## 3. Parcours utilisateur (à vérifier sur appareil)

1. **Accueil puis appli.**
   - Ouvrir l'accueil : main ouverte immobile 1 s, la barre du bas, ⇧⌘H ou « Nexus, accueil ».
   - Ouvrir une appli : toucher sa carte, ← → puis ↩, ou balayer la main ouverte puis fermer le poing.
2. **Changer d'appli.**
   - Ouvrir le sélecteur : main ouverte 2 s, barre du bas glissée haut, ⌥⌘A ou bouton « Applis ouvertes » du dock.
   - Revenir à une appli : toucher sa carte.
   - Fermer une appli : glisser la carte vers le haut ou toucher ✕.
   - ⌘` passe à l'appli précédente.
3. **Plusieurs applis à la fois.** Exemple : Vision + sous-titres + Nexus + Navigateur, qui donne 2 fenêtres sur iPad.
   - ⤡ range une fenêtre (elle reste ouverte).
   - ✕ ferme la fenêtre.
   - ⇧⌘W ferme l'appli au premier plan.
4. **Centre de contrôle.**
   - Ouverture : toucher la capsule du haut, ⌥⌘C ou « Nexus, centre de contrôle ».
   - Contenu : pause, caméra, sous-titres, regard, lire le texte, photo, démo, suggestions, Réglages, arrêter.
5. **Suggestions.**
   - Elles apparaissent en haut au centre, une seule à la fois, pendant 9 s.
   - Accepter : bouton ou pouce levé. « oui » reste à `CommandParser` : le lot 2 devra appeler
     `perform(.acceptSuggestion)` quand une suggestion est visible (`system.suggestion != nil`).
   - Ignorer : ✕, ⎋, ou « Nexus, ignore la suggestion ».
   - Désactiver : centre de contrôle, *Réglages › Système*, ou « Nexus, désactive les suggestions ».
6. **Non-régression.** Il faut vérifier les parcours v0.4 : sélection au toucher et par pincement, fiche, Analyser ·
   Questions, apprendre, minuteur, console, sous-titres et leur résumé, regard et calibration, photo, démo, capture
   diagnostic, partage, réglages.
7. **Repli.** *Réglages › Système › Développeur › Interface v0.4* rend l'ancienne capsule et l'ancien dock. Accueil,
   sélecteur et raccourcis restent actifs.

## 4. Suggestions : règles et vie privée

- **Entrées.** Uniquement l'instant présent : objets visibles (nom, catégorie, confiance, cadre), gestes des mains,
  « quelqu'un parle » (un booléen fourni par le lot 2, jamais de contenu) et applis ouvertes.
- **Règles**, par ordre de priorité :
  1. Parole détectée pendant 2 s → « Activer les sous-titres ».
  2. Médicament ou emballage stable pendant 1,5 s → « Analyser ».
  3. Objet porteur de texte (livre, journal, notice…) → « Lire le texte ».
  4. Main ouverte ou pointée au voisinage d'un objet, sans sélection → astuce de geste (au plus 2 par session).
- **Jamais** pour un document sensible : carte d'identité, passeport, carte bancaire, chéquier, carte Vitale,
  ordonnance, badge, personne ou visage.
- **Limites.**
  - Au plus une suggestion visible.
  - 25 s minimum entre deux suggestions, et rien pendant une feuille, un panneau, un toast, le minuteur ou la
    calibration.
  - 240 s avant de reproposer la même suggestion, 900 s après un refus, et une catégorie se tait après 2 refus.
  - La suggestion disparaît dès que l'action est déjà en cours, par exemple quand les sous-titres sont déjà ouverts.
- **Données.**
  - Les clés de recharge (cooldown) sont gardées en RAM uniquement, 64 au plus.
  - Elles sont purgées à l'arrêt de la caméra, en arrière-plan et quand les suggestions sont désactivées.
  - Seuls 4 booléens sont persistés, dans UserDefaults : `nexus.system.suggestions`, `.handGestures`,
    `.developerMode` et `.classicInterface`.

## 5. Changements EXACTS dans les fichiers partagés

Tous sont marqués `// v0.5 système`. Aucun code d'un autre lot n'a été déplacé.

| Fichier | Changement |
|---|---|
| `NexusVision/UI/ContentView.swift` | `ContentView` affiche `SystemRootView()` au lieu de `MainHUDView()`, pour les phases `.running` et `.stopped`. `SystemRootView` héberge `MainHUDView`. Les 3 appels `TopStatusBar(compact:)` deviennent `SystemStatusSlot(compact:)`. Le corps de `dock(axis:compact:)` devient `SystemDockSlot(...)`, avec les mêmes fermetures. Le corps de `console(maxLines:showChips:)` est enveloppé dans `SystemConsoleSlot { ConsoleView(...) }`. |
| `NexusVision/App/AppModel.swift` | 3 ajouts : la propriété `let system: SystemShell`, l'affectation `system = SystemShell()` dans `init`, et `system.attach(self, arguments: args)` juste après `captions.startDemo()`. |
| `NexusVision/UI/SettingsView.swift` | Dans le `Form`, `displaySection` est remplacée par `SystemSettingsSection(onCloseSettings: { dismiss() })` et la ligne `diagnosticSection` est retirée. Les deux propriétés privées restent définies mais inutilisées : leur contenu est dans `DeveloperSettingsView`. |
| `.github/workflows/ios.yml` | Étape « Essai de lancement… », bloc 3c, ajouté après la capture 8. Il produit 7 captures : `9-ipad-accueil`, `10-ipad-applis-ouvertes`, `11-ipad-multi-applis`, `12-ipad-centre-controle`, `13-ipad-suggestion`, `14-iphone-accueil` et `15-iphone-fenetre`. Chacune est précédée de `terminate` et suivie de `alive`. |

Fichiers **non modifiés** : `HUDChrome.swift` (ControlDock et TopStatusBar restent utilisés en repli),
`Diagnostics.swift` et `project.yml` (XcodeGen inclut tout le dossier `NexusVision`).

Nouveaux arguments de lancement :

- `-NexusHome` : accueil.
- `-NexusSwitcher` : Nexus et Navigateur ouverts, puis le sélecteur.
- `-NexusWindows` : Nexus et Navigateur ouverts, sans panneau.
- `-NexusControlCenter` : centre de contrôle.
- `-NexusSpeechDemo` : parole simulée au bout de 2 s, pour la suggestion « sous-titres ».

Les arguments existants sont inchangés : `-NexusDemo`, `-NexusImage`, `-NexusSelectPoint`, `-NexusAutoDiagnostic`,
`-NexusCaptionsDemo`, `-NexusCaptionsSummary`, `-NexusCaptionsPanel`.

## 6. Points de branchement pour les autres lots

- **Lot 2 (assistant vocal « Nexus »)**
  - Pour chaque phrase transcrite, appeler **d'abord** `model.system.handleVoiceCommand(texte) -> Bool`, puis
    `CommandParser` et `AppModel.send` si le résultat est `false`. Le mot d'éveil (nexus, ok, dis…) est retiré par
    `SystemCommandParser`. Pause, reprise, oui, stop et minuteur restent à `CommandParser`.
  - `model.system.reportSpeechActivity(Bool)` signale que quelqu'un parle ; c'est un booléen seul.
  - Vue : dans `SystemAppContent.body` (`SystemWindows.swift`), remplacer `AssistantPlaceholderView()` par la vue du
    lot, par exemple `AssistantView(...)`. L'appli s'ouvre avec `.openApp(.assistant)` et ses noms parlés sont
    assistant, nexus, discussion.
- **Lot 5 (navigateur et clavier Bluetooth)**
  - Vue : remplacer `BrowserPlaceholderView()` par `BrowserLayer(...)`. Si le navigateur gère son propre cadre (taille
    et perspective réglées à la main), faire renvoyer `true` à `SystemAppContent.providesOwnChrome(.browser)` : la vue
    est alors posée plein écran, sans fenêtre système.
  - Clavier : `SystemShortcutLayer` couvre déjà tout le catalogue. Un autre canal (UIKeyCommand, `KeyboardShortcuts`)
    peut appeler `model.system.handleKeyChord(KeyChord("h", [.command, .shift])) -> Bool`.
  - `SystemActionCatalog.conflictingShortcuts()` est testé : ajouter les raccourcis du navigateur au catalogue, ou
    éviter ⇧⌘H/A/C/W/P/D/. , ⌘⌥V/S/N/W/L/R/D, ⌘, et ⌘`.
- **Lot 1 (IA locale)** : la pastille « IA locale » de l'accueil lit `model.answers.availability`. Il suffit que le
  nouveau moteur passe par `AnswerService`.
- **Lot 3 (regard)** : l'appli Regard appelle `model.toggleGazeMode()`. La coquille s'efface pendant
  `gaze.calibrationStep != nil`.
- **Toute action** passe par `model.system.perform(SystemAction)`. Une nouvelle action s'ajoute à `SystemAction` et
  à `SystemActionCatalog.all` (titre, phrase, raccourci, geste), puis se traite dans `SystemShell.perform`.

## 7. Risques et limites

- **Non compilé.** Les symboles ont été vérifiés par recherche dans le code, mais aucune exécution n'a eu lieu. Les
  premières erreurs de compilation éventuelles viendront de la CI.
- **Raccourcis.** Les boutons invisibles portant `.keyboardShortcut`, dans un cadre de 0 × 0 et d'opacité 0,
  fonctionnent d'habitude sur iPadOS, mais ce n'est pas vérifié ici. Si ça échoue, le lot 5 doit appeler
  `handleKeyChord` depuis `UIKeyCommand`. ⇧⌘A et ⇧⌘H pourraient entrer en conflit avec les raccourcis du navigateur
  (lot 5).
- **Gestes de la main.**
  - Faux déclenchements possibles : une main ouverte immobile 1 s ouvre l'accueil. On peut couper ce geste dans
    *Réglages › Système*. Il est désactivé en démo, pendant une feuille, l'apprentissage et la calibration.
  - Le sens des balayages en caméra avant (`mirrored`) n'est pas inversé : c'est à vérifier.
  - Les seuils sont à régler sur appareil : 1 s, 2 s, 0,12 de balayage, 0,6 s pour le poing.
- **Barre du bas.** `defersSystemGestures(on: .bottom)` retarde le geste « accueil » d'iOS. Le premier glissement va
  à l'app : c'est voulu, mais à valider.
- **Superpositions.** Sur iPhone portrait, la fenêtre (50 % de la hauteur) peut couvrir la fiche de sélection ou le
  bandeau de sous-titres. Il faut la ranger (⤡) pour les voir.
- **Feuilles.** Les feuilles du système sont portées par `SystemRootView`, celles de la v0.4 par `MainHUDView`. Une
  seule s'affiche à la fois. Ouvrir l'une pendant que l'autre est affichée est ignoré par SwiftUI.
- **Performance.** Coût ajouté : un minuteur à 2 Hz (suggestions) et une souscription aux mains à 30 Hz (gestes,
  avec une publication de l'anneau limitée).
- **Assistant.** Le remplaçant de l'assistant n'est qu'une console texte. La voix vient avec le lot 2.

## 8. Protocole d'essai

1. **CI.**
   - `swift test` (NexusCore) doit passer, y compris les nouveaux tests : `SystemAppsTests`, `SystemActionsTests`,
     `SuggestionEngineTests` et `SystemGestureTests`.
   - La compilation de l'app doit réussir.
   - Les captures 9 à 15 doivent exister, sans `::error::` de `alive`.
2. **Captures.**
   - 9 et 14 : heure, pastilles et cartes lisibles.
   - 10 : 4 cartes, Nexus choisie d'office.
   - 11 : 2 fenêtres et le bandeau de sous-titres.
   - 12 : centre de contrôle en haut à droite.
   - 13 : suggestion « Activer les sous-titres ».
   - 15 : une fenêtre en bas.
3. **Appareil** (iPhone 12 et iPad), en scène autorisée, chaque parcours du §3 :
   - noter les pertes, le délai ressenti et les faux déclenchements de gestes sur 5 minutes de manipulation normale ;
   - vérifier la chauffe ;
   - mode avion : tout marche, l'IA locale peut être indisponible.
4. **Accessibilité.**
   - VoiceOver : cartes annoncées avec leur état, « Fermer » en action personnalisée, ⎋ (geste Z) ferme les
     panneaux.
   - Dynamic Type jusqu'à xxxLarge : la capsule se replie (sans heure), les grilles passent sur plusieurs lignes.
   - Contraste : texte blanc à 92 % sur verre assombri.
5. **Vie privée.**
   - Après passage en arrière-plan, la suggestion a disparu et l'historique est vide (la même suggestion peut
     revenir).
   - Aucune nouvelle clé UserDefaults en dehors des 4 booléens.
