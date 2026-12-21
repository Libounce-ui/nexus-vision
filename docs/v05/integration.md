# v0.5 — Intégration des six lots

Statut : six lots fusionnés dans `dev/v0.5`. Compilation : CI GitHub Actions sur le dépôt public (branche `ci/v0.5`).
Rien n'a été mesuré sur l'appareil.

| Lot | Doc | Branche d'origine |
|---|---|---|
| 1. IA locale (MLX, Qwen3-VL / Qwen3) | [ia-locale.md](ia-locale.md) | `worktree-agent-aced0890017fe2363` |
| 2. Voix (AudioHub, Whisper, assistant « Nexus ») | [voix.md](voix.md) | `worktree-agent-a3309bdb3490cfb52` |
| 3. Regard | [regard.md](regard.md) | `worktree-agent-af2d1b9cc396c0deb` |
| 4. Contour + fusion des recadrages | [contour.md](contour.md) | `worktree-agent-aed9f687b30017013` |
| 5. Navigateur + clavier Bluetooth | [navigateur.md](navigateur.md) | `worktree-agent-a87a8683b35efc7ef` |
| 6. Interface système | [systeme.md](systeme.md) | `worktree-agent-a1f5935dda321ec42` |

## Branchements faits à l'intégration

1. **Navigateur ↔ coquille système.** Les fenêtres web restent dessinées une seule fois, par `BrowserLayer` dans
   `MainHUDView`. Dans `SystemAppContent`, `.browser` est vide et `providesOwnChrome(.browser)` vaut vrai.
   `SystemShell.open/close(.browser)` appelle `browser.show()/hide()`, et la pile d'applis suit `browser.$isVisible`.
2. **Assistant ↔ coquille système.** `.assistant` est un service d'écoute : sa bulle est `AssistantOverlay`, il n'y a pas
   de fenêtre, sinon la console v0.4 serait masquée tant qu'il écoute. Ouvrir l'appli démarre l'écoute, la fermer
   l'arrête. Le témoin `AssistantMicIndicator` est ajouté à la nouvelle capsule (`SystemStatusBar`), en plus de la v0.4.
3. **Voix → système.**
   - `AssistantService.onSystemCommand` est appelé pour les intentions `.question` / `.ruleCommand`, avant l'assistant
     à règles et l'IA. Il passe par `SystemShell.handleVoiceCommand`, ou par « oui » → `perform(.acceptSuggestion)`
     quand une suggestion est affichée.
   - Les intentions propres à l'assistant (lire, sous-titres, navigateur, stop) gardent la priorité.
   - `onSpeechHeard` → `system.reportSpeechActivity` : un booléen, qui retombe après 4 s.
4. **Voix → navigateur** : `onOpenBrowser` → `browser.open(query:)`.
5. **Clavier → assistant** : `KeyboardShortcuts.shared.onAssistant` → `voiceAssistant.toggleListening()` (⇧⌘A).
6. **Raccourcis sans doublon.**
   - Le système passe en ⌥⌘ pour : applis ouvertes (⌥⌘A), centre de contrôle (⌥⌘C) et pause de l'analyse (⌥⌘P).
     Les combinaisons ⇧⌘A, ⇧⌘C et ⇧⌘P restent au lot 5 : assistant, sous-titres et personnalisation de fenêtre.
   - Échap n'est porté que par `KeyboardShortcuts`. Ordre : fenêtre web, puis panneau système (`perform(.dismiss)`),
     puis la sélection.
7. **Regard.** La coquille observe `GazeService.$calibrationUI`, puisque l'API v0.5 du lot 3 a remplacé
   `calibrationStep`.
8. **Réglages.**
   - Les sections IA locale, assistant et Whisper sont ajoutées.
   - « Affichage » et « Diagnostic » sont rangées dans l'espace Développeur (lot 6).

## Corrections apportées par la CI

- `SystemShell` utilisait encore `gaze.$calibrationStep`, une API de la v0.4 : l'appel passe à `$calibrationUI`.
- Test `testPromptIsBoundedAndDropsCaptionsFirst` : il cherchait le nom du bloc, que les consignes citent. Il cherche
  maintenant l'en-tête `<<< PAROLES ENTENDUES`.
