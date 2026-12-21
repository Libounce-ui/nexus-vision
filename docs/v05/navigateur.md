# v0.5 — Navigateur flottant piloté aux mains + clavier Bluetooth (lot 5)

Statut : **prototype non compilé**. Le code a été écrit sans Mac ni compilateur Swift ; rien n'a été exécuté
(ni `swift test`, ni `xcodebuild`, ni essai sur appareil). La première vérification réelle sera la CI
GitHub Actions (`.github/workflows/ios.yml`).

## 1. Ce que fait le lot

- 1 à 3 **fenêtres web flottantes** (WKWebView) au-dessus de l'image caméra, cadre Liquid Glass
  (`nexusGlass`, repli matériau avant iOS 26), barre du haut : fermer, précédent, suivant (si largeur ≥ 440 pt),
  recharger / arrêter, barre d'adresse ou recherche, personnaliser. Page d'accueil native (aucun réseau tant
  qu'on n'a rien saisi). Moteur par défaut : **DuckDuckGo** (Qwant, Startpage, Ecosia, Google au choix).
- **Mains** (détection Vision existante, aucune nouvelle analyse d'image) : curseur, clic, défilement,
  déplacement, redimensionnement, distance et perspective à deux mains.
- **Toucher** : la page web se touche normalement ; barre du haut glissée = déplacer, pincement à deux doigts sur
  la barre = distance, poignée du coin = redimensionner.
- **Personnalisation** (panneau flottant) : largeur, hauteur, distance (échelle), opacité, inclinaisons
  haut/bas et gauche/droite, préréglages « À plat », « Bureau », « Recentrer », placement, moteur.
  Les réglages de la dernière fenêtre deviennent ceux des suivantes (UserDefaults, clé
  `nexus.browser.preferences.v1`, aucun historique ni cookie stocké par l'app).
- **Clavier Bluetooth** : raccourcis dans toute l'app, liste ⌘ sur iPad, astuce à la connexion du clavier.
- **API pour les autres lots** : `BrowserController.open(query:)`, vue autonome `BrowserLayer(controller:)`,
  crochets `KeyboardShortcuts.shared.onAssistant` / `onToggleCaptions` / `onReadText` / `onEscapeFallback`.

## 2. Architecture

| Fichier | Rôle |
|---|---|
| `NexusCore/Sources/NexusCore/BrowserGeometry.swift` | Transformation d'une fenêtre (centre, taille, échelle, inclinaisons, opacité), homographie 3×3, projection / déprojection, zones (barre, contrôles, contenu, poignée, bord), disposition de la barre. |
| `NexusCore/Sources/NexusCore/BrowserHands.swift` | `BrowserHandEngine` : mains → curseurs + actions (clic, défilement, déplacement, redimensionnement, deux mains), arbitrage avec la sélection d'objets ; `BrowserScrollMomentum` (élan). |
| `NexusCore/Sources/NexusCore/BrowserAddress.swift` | Résolution adresse / recherche (schémas non web refusés), moteurs, préférences (décodage tolérant), ancrage gyroscopique 3DoF. |
| `NexusCore/Sources/NexusCore/KeyboardShortcutTable.swift` | Table des raccourcis (touche, modificateurs, titre, groupe), raccourcis réservés au système. |
| `NexusVision/Browser/BrowserPage.swift` | Une page : WKWebView, KVO, navigation, défenses (téléchargements, fenêtres surgissantes, caméra / micro / capteurs refusés), clic et défilement aux mains par script isolé. |
| `NexusVision/Browser/BrowserController.swift` | État observable (fenêtres, focus, visibilité, préférences), API publique, routage des mains, élan, ancrage, magasin de données. |
| `NexusVision/Browser/BrowserLayer.swift` | Vue autonome : fenêtres, barre du haut, page d'accueil, curseurs, bandeau de saisie, messages, bouton du dock. |
| `NexusVision/Browser/BrowserCustomizePanel.swift` | Panneau de personnalisation + section « Navigateur » des réglages. |
| `NexusVision/Keyboard/KeyboardShortcuts.swift` | Exécution des raccourcis, menus (`Commands`), repli iPhone, détection du clavier (GameController). |

Tout le calcul (géométrie, gestes, arbitrage, adresses, table) est dans NexusCore, en Swift pur
(Foundation seulement), testé par XCTest. La partie iOS ne fait que l'affichage et WebKit.

### Rendu et repère

Repère unique : points du calque plein écran (zones sûres ignorées), le même que la vue caméra
(`AspectFillMapper`) et que les mains. Une fenêtre est dessinée par
`.projectionEffect(homographie d'inclinaison)` → `.scaleEffect(scale)` → `.position(center)` ; cette composition
est **exactement** `BrowserWindowTransform.frameHomography`, utilisée pour le ciblage aux mains (test
`testRenderedCompositionMatchesProjection`). Inclinaison : rotation autour de x puis de y, perspective
`d = max(900, 2,4 × max(L, H) × échelle)`, bornée à ±35°.

## 3. Gestes

Curseur : milieu pouce–index (`PinchTargeter.aimPoint`, plus stable que le bout de l'index au moment du
pincement), sinon le bout de l'index. Pincement : `PinchTargeter.readiness` avec hystérésis
(appui 0,85, maintien 0,62, relâche 0,5) ; une main doit d'abord être vue ouverte (« armée »).

| Geste | Où | Effet |
|---|---|---|
| Viser | fenêtre | anneau cyan (se remplit avec le pincement), contrôle survolé surligné en perspective |
| Pincer brièvement (< 0,9 s, < 16 pt) | contrôle | bouton (fermer, précédent, suivant, recharger, adresse, personnaliser) |
| Pincer brièvement | page | clic au point visé (champ texte → bandeau de saisie natif) |
| Pincer et glisser | page | défilement (avec élan au relâcher) |
| Pincer et glisser | barre du haut | déplacer |
| Pincer et maintenir 0,3 s | barre du haut | « attraper » puis déplacer |
| Pincer et glisser | poignée du coin | redimensionner (coin haut-gauche fixe) |
| Deux mains pincées | même fenêtre | écart → distance (échelle 0,5–1,6) ; montée / descente du milieu → inclinaison haut/bas ; glissement gauche/droite → inclinaison gauche/droite (zone morte 10 pt, 0,12°/pt) |
| Relâcher | — | la fenêtre garde sa position ; elle est ramenée si elle sort trop de l'écran (90 pt visibles) |

**Arbitrage** : une main qui survole une fenêtre, ou dont le pincement a commencé sur une fenêtre, appartient au
navigateur jusqu'au relâchement ; elle est retirée des mains passées à la sélection d'objets
(`AppModel.process` → `browser.handleHands` → `updateGestures(hands: selectionHands …)`). Un pincement commencé
hors fenêtre reste à la sélection, même s'il passe ensuite sur une fenêtre. Fenêtre de premier plan prioritaire.
Après une perte de main (> 0,5 s sans image), le geste est annulé sans clic. Si l'analyse s'arrête, les
curseurs disparaissent après 0,6 s.

**Toucher** : la page se touche directement (WKWebView, pincement pour zoomer dans la page) ; la barre du haut se
glisse ; pincement à deux doigts sur la barre = distance ; poignée = taille.

**Saisie** : un champ de page touché **aux mains** ouvre un bandeau natif en haut (texte relayé en direct dans le
champ, Entrée = valider / envoyer le formulaire) : utilisable au clavier Bluetooth ou au clavier à l'écran. Le
contenu d'un champ mot de passe n'est jamais lu par l'app (champ masqué, relais en écriture seule). Un champ
touché **au doigt** reçoit la frappe directement (comportement WebKit normal).

## 4. Raccourcis clavier

| Raccourci | Action | Raccourci | Action |
|---|---|---|---|
| ⌘L | Adresse ou recherche (ouvre une fenêtre s'il n'y en a pas) | ⌘B | Afficher / masquer le navigateur |
| ⌘T | Nouvelle fenêtre web | ⇧⌘P | Personnaliser la fenêtre |
| ⌘W | Fermer la fenêtre | ⌘0 | Fenêtre à plat et centrée |
| ⌘R | Recharger la page | ⌘= / ⌘- | Rapprocher / éloigner |
| ⌘[ / ⌘] | Page précédente / suivante | ⌘1 ⌘2 ⌘3 | Fenêtre 1, 2, 3 |
| ⇧⌘A | Parler à l'assistant (`onAssistant`) | ⇧⌘C | Sous-titres en direct |
| ⇧⌘R | Lire le texte de l'image | Échap | Fermer : saisie → barre d'adresse → panneau → navigateur → sélection |

- iPad : menus « Navigateur » et « Assistant » (`Scene.commands`) ; maintenir ⌘ affiche la liste avec les
  titres. iPhone : mêmes raccourcis en boutons invisibles dans `BrowserLayer` (les menus de scène n'y sont pas
  garantis) ; un double déclenchement (< 0,15 s) est ignoré.
- Aucune touche seule n'est prise sauf Échap : la frappe va dans les champs et les pages. ⌘C/⌘V/⌘X/⌘A/⌘Z,
  ⌘Tab, ⌘Espace, ⌘H sont réservés au système (test `testNoSystemReservedCombination`).
- **Tab / flèches** : non interceptées. iPadOS gère déjà le déplacement du focus au clavier (Tab, flèches,
  Espace) dans le HUD et les pages ; les intercepter casserait la saisie dans les pages.
- Connexion du clavier : `GCKeyboard` (notifications GameController) → message « Clavier connecté · maintenez ⌘… ».

## 5. Sécurité et vie privée

- **Aucune image caméra ni donnée de l'app n'est transmise aux pages.** Les scripts de l'app (clic, défilement,
  relais de saisie) s'exécutent dans un monde JavaScript isolé (`WKContentWorld.defaultClient`) et n'envoient
  que des coordonnées de clic ou le texte que l'utilisateur tape lui-même.
- Caméra et micro refusés (`requestMediaCapturePermissionFor` → `.deny`, et coupure forcée si un état de
  capture apparaît quand même) ; capteurs de mouvement refusés.
- Données des sites **non persistantes par défaut** (`WKWebsiteDataStore.nonPersistent()` partagé par la
  session, abandonné à la fermeture de la dernière fenêtre). Option « Garder les connexions » →
  `WKWebsiteDataStore.default()` ; « Effacer les données des sites » avec confirmation.
- Téléchargements bloqués (`shouldPerformDownload`, réponses non affichables ou `Content-Disposition:
  attachment`), fenêtres surgissantes bloquées (un lien cliqué vers une nouvelle fenêtre s'ouvre dans la même),
  schémas non web refusés (`javascript:`, `file:`, `data:` en cadre principal, `tel:`, `mailto:`…),
  lecture automatique des médias désactivée, pas de PiP, détecteurs de données désactivés.
- Les recherches partent vers le moteur choisi : c'est la seule donnée qui quitte l'appareil, à la demande.
- Aucune analyse biométrique, aucune surveillance : les mains ne servent qu'à piloter les fenêtres.

## 6. Modifications des fichiers partagés (liste exacte)

Toutes commentées `// v0.5 navigateur`, ajouts groupés, rien de reformaté ni déplacé.

1. `NexusVision/App/AppModel.swift`
   - après `let captions: CaptionService` : propriété `let browser: BrowserController` (+ commentaire) ;
   - dans `init()`, après `captions = CaptionService()` : `browser = BrowserController() // v0.5 navigateur` ;
   - dans `process(_:)`, avant les gestes de sélection : `let selectionHands = browser.handleHands(update.hands,
     imageSize: mapperImageSize, now: isPhotoMode ? trackTime : r.captureTime)` et l'appel
     `updateGestures(hands: update.hands, …)` devient `updateGestures(hands: selectionHands, …)`
     (seule ligne existante modifiée).
2. `NexusVision/UI/ContentView.swift` (`MainHUDView`)
   - après `cameraLayer(...)` : `if model.phase == .running { BrowserLayer(controller: model.browser) }` ;
   - avant `.sheet(isPresented: $showSettings)` : `.onAppear { KeyboardShortcuts.shared.attach(model: model) }`
     et `.onReceive(KeyboardShortcuts.shared.readTextRequests) { _ in showReadText = true }`.
3. `NexusVision/UI/HUDChrome.swift` (`ControlDock`) : avant le bouton « Capture diagnostic »,
   `if !compact { BrowserDockButton(controller: model.browser) }`.
4. `NexusVision/UI/SettingsView.swift` : `BrowserSettingsSection(controller: model.browser)` entre
   `GazeSettingsSection(...)` et `photoSection`.
5. `NexusVision/App/NexusVisionApp.swift` : `.commands { NexusKeyboardCommands() }` sur le `WindowGroup`.

Non modifiés : `project.yml` (les sources couvrent tout `NexusVision/`, les nouveaux dossiers sont inclus),
`.github/workflows/ios.yml`, `Diagnostics.swift`, Info.plist (WKWebView ne demande aucune permission).

Suggestion pour l'intégrateur (non faite) : une capture CI avec `-NexusDemo -NexusBrowserDemo` (ouvre au bout de
2,5 s une fenêtre inclinée sur une page locale, sans réseau).

## 7. À brancher par l'intégrateur

```swift
// Lot 2 (voix) — dans AppModel.init ou à la création d'AssistantService :
KeyboardShortcuts.shared.onAssistant = { [weak assistant] in assistant?.toggleListening() }
assistant.onOpenBrowser = { [weak self] query in self?.browser.open(query: query) }
```

Lot 6 (interface système) : `BrowserLayer(controller: model.browser)` est autonome (plein écran, zones sûres
ignorées, laisse passer les touchers hors fenêtres) ; état observable : `isVisible`, `windows`, `focusedWindow`,
`hasWindows` ; commandes : `show()`, `hide()`, `toggle()`, `open(query:)`, `newWindow()`, `closeFocused()`.
Si le lot 6 déplace le calque, retirer le bloc `// v0.5 navigateur` de `MainHUDView` et le bouton du dock.

## 8. Mesuré / non mesuré

- **Mesuré** : rien. Aucun test n'a été exécuté (pas de compilateur Swift sur la machine de développement).
- **Écrit mais non exécuté** : 4 fichiers de tests NexusCore (`BrowserGeometryTests`, `BrowserHandsTests`,
  `BrowserAddressTests`, `KeyboardShortcutTableTests`) : projection, aller-retour, zones, gestes à une et deux
  mains, arbitrage, hystérésis, perte de main, élan, adresses, préférences, ancrage, table des raccourcis.
- **Non mesuré** : précision réelle du curseur, taux de faux clics, délai main → action, fluidité du rendu
  projeté avec 3 WKWebView, mémoire (chaque WKWebView ≈ un processus WebContent), chauffe, batterie, dérive de
  l'ancrage gyroscopique.

## 9. Risques et limites

1. **Non compilé** : erreurs de type ou d'isolation possibles. Points les plus fragiles : signatures des
   méthodes de délégué WebKit (`@escaping @MainActor @Sendable` ; une signature presque juste est ignorée sans
   erreur — la valeur par défaut de WebKit est alors sûre : pas de fenêtre surgissante, permission demandée
   par le système, et la capture est de toute façon coupée par KVO) ; `callAsyncJavaScript` ; `Commands`.
2. **Toucher sous `projectionEffect`** : SwiftUI teste les touchers sur le cadre non transformé ; une fenêtre
   très inclinée peut répondre légèrement à côté de ce qu'on voit (les mains, elles, utilisent la vraie
   projection). WKWebView reçoit ses touchers via UIKit : à vérifier sur appareil.
3. **Liquid Glass sous transformation 3D** : l'effet de verre peut être aplati ou désactivé sous
   `projectionEffect` ; repli acceptable (matériau).
4. **Clic aux mains dans les iframes d'autres origines** : non atteignables par script (sécurité du
   navigateur) ; le clic touche le cadre, pas son contenu. Les vidéos plein écran / PiP sont désactivées.
5. **Focus programmatique** : ouverture de la barre d'adresse au clavier et bandeau de saisie dépendent de
   `@FocusState` ; sur iPhone sans clavier physique, le clavier à l'écran couvre une partie des fenêtres.
6. **Clavier AZERTY** : ⌘[ et ⌘] demandent ⌥ sur un clavier français ; iPadOS peut les remapper. ⌘= / ⌘-
   suivent la même règle. À vérifier avec le clavier de l'utilisateur.
7. **Échap global** : en tant que commande de menu, Échap peut prendre le pas sur la fermeture native d'une
   feuille ; Échap ferme alors d'abord ce qui est ouvert dans le navigateur, puis efface la sélection.
8. **Ancrage « dans le monde »** : 3DoF seulement (gyroscope, `CMMotionManager` séparé de `MotionService`) ;
   la translation de l'appareil n'est pas compensée et une dérive lente est possible (« Recentrer »).
   Un vrai ancrage 6DoF demanderait ARKit, qui prend la caméra à la place d'AVFoundation : écarté pour ne pas
   casser la chaîne caméra / Vision existante.
9. **Double curseur** : le réticule de pointage existant du HUD peut s'afficher en plus du curseur du
   navigateur ; à masquer par l'intégrateur si gênant (mains capturées = `capturedHandIDs`).
10. **Audio** : une page qui joue du son partage la session audio avec les sous-titres / l'assistant ; non testé.
11. **ATS** : les adresses saisies sans schéma passent en `https://` ; un site `http://` seul peut être refusé par
    App Transport Security (pas d'exception ajoutée à Info.plist, volontairement).
12. **Mémoire** : 3 fenêtres = 3 processus WebContent ; risque de fermeture par le système sur iPhone 12
    (rechargement automatique prévu si le processus est tué).

## 10. Protocole d'essai sur appareil (iPad Pro M4, iPhone 12)

Scènes autorisées seulement, personnes informées, aucun enregistrement.

1. CI verte (`swift test` NexusCore + `xcodebuild`), puis installation.
2. **Ouverture** : dock › globe (iPad) ou Réglages › Navigateur (iPhone) ; ⌘T ; recherche « météo paris » →
   page DuckDuckGo. Vérifier : aucune demande caméra / micro, aucun téléchargement (lien .zip), lien
   `target=_blank` ouvert dans la même fenêtre.
3. **Mains, à 40–60 cm** : 20 clics sur des liens → compter réussites / faux clics ; 10 défilements ;
   5 déplacements par la barre ; 5 redimensionnements ; deux mains : écart / inclinaison ×5. Noter le délai
   ressenti, les pertes de curseur, les sélections d'objet déclenchées par erreur (doit être 0 au-dessus d'une
   fenêtre).
4. **Toucher** : déplacer, redimensionner, distance, pincer pour zoomer dans la page, fenêtre inclinée à 30° :
   vérifier que les touchers tombent au bon endroit.
5. **Clavier Bluetooth** : connexion → message ; maintenir ⌘ → liste ; chaque raccourci du tableau ; frappe dans
   un champ de page (au doigt et aux mains via le bandeau) ; Échap en cascade ; disposition AZERTY.
6. **Vie privée** : sans « Garder les connexions », se connecter à un site, fermer toutes les fenêtres,
   rouvrir → déconnecté. Avec l'option → connecté ; « Effacer » → déconnecté. Mode avion : page d'accueil
   affichée, erreur de chargement propre.
7. **Ancré** : placement « Ancrées (gyroscope) », tourner l'appareil de ±30° → la fenêtre reste à peu près en
   place ; mesurer la dérive après 1 min.
8. **Ressources** : 3 fenêtres ouvertes 10 min (vidéo dans l'une) : mémoire (Diagnostics), chauffe, images/s de
   l'analyse, coupure en arrière-plan.
