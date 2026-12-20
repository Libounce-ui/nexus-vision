# Installer Nexus Vision sur l'iPad / l'iPhone sans Mac

Chaîne retenue : **code sur PC Windows → compilation sur GitHub Actions (macOS) → `NexusVision.ipa` non signée → AltStore Classic signe avec ton compte Apple gratuit → installation.**

Aucun abonnement Apple Developer (99 $/an) n'est nécessaire pour les tests. Limites du compte gratuit :
- l'app doit être **re-signée tous les 7 jours** (AltStore le fait automatiquement si AltServer tourne sur le PC, même Wi-Fi) ;
- **3 apps actives maximum** sur l'appareil, AltStore compris ;
- certaines fonctions Apple restent inaccessibles (aucune n'est utilisée par Nexus Vision v0.1 : caméra et gyroscope fonctionnent).

## 1. Récupérer l'IPA

1. Sur GitHub, ouvre le dépôt → onglet **Releases** → pré-version **« latest »** → télécharge `NexusVision.ipa`.
   (Ou onglet **Actions** → dernière exécution verte → artefact `NexusVision-ipa`, à dézipper.)
2. Copie l'IPA sur l'appareil (iCloud Drive, AirDrop depuis un autre appareil, ou câble via iTunes → Partage de fichiers), ou garde-la sur le PC.

## 2. Préparer le PC Windows (une seule fois)

1. Installe **iTunes** et **iCloud** depuis le site d'Apple (**pas** les versions du Microsoft Store, sources de problèmes connus avec AltServer).
2. Installe **AltServer** pour Windows depuis le site officiel : https://altstore.io (FAQ : https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows).
3. Lance AltServer **en administrateur** ; son icône apparaît dans la zone de notification.
4. Branche l'iPad/iPhone en USB, déverrouille-le, accepte « Faire confiance à cet ordinateur ».
5. Dans iTunes, coche « Synchroniser avec cet appareil via le Wi-Fi » (utile pour le renouvellement automatique).

## 3. Installer AltStore sur l'appareil (une seule fois)

1. Clic sur l'icône AltServer → **Install AltStore** → choisis ton appareil → entre ton identifiant Apple **dans la fenêtre d'AltServer** (il sert uniquement à demander le certificat gratuit à Apple).
2. Sur l'appareil : Réglages → Général → **VPN et gestion de l'appareil** → fais confiance à ton identifiant.
3. Active le **Mode développeur** : Réglages → Confidentialité et sécurité → Mode développeur → activer → redémarrer → confirmer.

## 4. Installer Nexus Vision

- **Depuis l'appareil** : ouvre l'IPA dans l'app Fichiers → Partager → **AltStore** ; ou dans AltStore → onglet **Mes apps** → **+** → choisis `NexusVision.ipa`.
- **Depuis le PC** : maintiens Maj et clique sur l'icône AltServer → **Sideload .ipa…** → choisis l'appareil et `NexusVision.ipa`.

Au premier lancement, Nexus Vision affiche un écran de consentement puis demande l'accès à la caméra.

## 5. Mettre à jour

À chaque `git push` sur `main`, GitHub recompile et remplace la pré-version « latest ». Réinstalle la nouvelle IPA par AltStore (même procédure) : les réglages de l'app sont conservés si l'identifiant de paquet ne change pas.

## Problèmes fréquents

| Symptôme | Piste |
|---|---|
| AltServer ne voit pas l'appareil | iTunes/iCloud de la version Apple, câble, appareil déverrouillé, AltServer en admin |
| « Maximum number of apps » | 3 apps max avec un compte gratuit : désactive une autre app sideloadée |
| App qui ne s'ouvre plus après 7 jours | Ouvre AltStore → **Refresh All** avec AltServer lancé sur le même Wi-Fi |
| Écran noir caméra | Réglages → Nexus Vision → Caméra activée ; vérifier qu'aucune autre app n'utilise la caméra |

Alternatives équivalentes : SideStore (renouvellement sans PC après installation) ou Sideloadly (Windows, signe à chaque installation).
