# Capture diagnostic — faire analyser ce que voit l'app

But : quand un objet est mal reconnu, une main mal étiquetée ou un contour raté, enregistrer **sur demande** l'image
et tout ce que l'app a compris, puis le transmettre pour analyse et correction.

## Sur l'iPad / l'iPhone

1. Dans Nexus Vision, vise la scène qui pose problème.
2. Touche le bouton **Capture diagnostic** (icône dans les contrôles, ou Réglages → Diagnostic) et confirme.
3. L'app enregistre deux fichiers dans `Sur mon iPad › Nexus Vision › Diagnostics` (app **Fichiers**) :
   - `diag-AAAAMMJJ-HHMMSS.jpg` : l'image analysée (réduite à 1280 px) ;
   - `diag-AAAAMMJJ-HHMMSS.json` : détections du modèle, objet suivi et contour, mains (points, geste, gauche/droite),
     FPS et latences, réglages, modèle d'appareil et version d'iOS.
4. La feuille de partage s'ouvre : choisis **Enregistrer dans Fichiers → iCloud Drive** (le plus simple avec Windows).

Rien n'est enregistré sans cette action. Réglages → Diagnostic → **Supprimer toutes les captures** efface tout.
Évite de capturer des personnes sans leur accord.

## Sur le PC

iCloud pour Windows (déjà installé pour AltServer) synchronise iCloud Drive dans `C:\Users\<toi>\iCloudDrive`.
Copie les fichiers dans `D:\Smart GLass\diagnostics\` (dossier ignoré par git : les images ne partent jamais sur GitHub)
et demande à Claude de les analyser.

## Dans la CI

Le workflow lance l'app sur simulateur avec `-NexusImage <photo> -NexusAutoDiagnostic` sur les photos de
`scripts/test_images.txt` et publie les JSON + captures d'écran dans l'artefact `captures-simulateur`.
