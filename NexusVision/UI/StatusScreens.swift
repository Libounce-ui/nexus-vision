//
//  StatusScreens.swift
//  Nexus Vision v0.3
//
//  Écrans hors caméra : consentement (premier lancement), accès caméra refusé, caméra arrêtée.
//  Même langage visuel que le HUD : fond sombre doux, carte en verre, bouton principal en verre
//  proéminent. Les deux derniers proposent le mode photo (image fixe) et le mode démo (simulation).
//

import SwiftUI

// MARK: - Fond et logo

/// Fond sombre avec deux halos colorés (statique : aucun coût d'animation).
struct NexusBackdrop: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hexRGB: 0x07090F), Color(hexRGB: 0x0E1324), Color(hexRGB: 0x06070B)],
                           startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Theme.cyan.opacity(0.22), .clear],
                           center: UnitPoint(x: 0.2, y: 0.15), startRadius: 10, endRadius: 460)
            RadialGradient(colors: [Theme.violet.opacity(0.20), .clear],
                           center: UnitPoint(x: 0.85, y: 0.85), startRadius: 10, endRadius: 480)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// Compatibilité : ancien nom du fond.
typealias HUDBackdrop = NexusBackdrop

/// Logo « Nexus Vision » + version.
struct NexusWordmark: View {
    var showVersion = true
    var style: Font.TextStyle = .title3

    /// « v0.3 » depuis CFBundleShortVersionString (« 0.3.0 » → « v0.3 »).
    static let versionLabel: String = {
        let full = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let parts = full.split(separator: ".").prefix(2)
        return "v" + parts.joined(separator: ".")
    }()

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "viewfinder.circle.fill")
                .foregroundStyle(LinearGradient(colors: [Theme.cyan, Theme.violet],
                                                startPoint: .topLeading, endPoint: .bottomTrailing))
            Text("Nexus")
                .foregroundStyle(Theme.text)
            Text("Vision")
                .foregroundStyle(Theme.textDim)
            if showVersion {
                Text(Self.versionLabel)
                    .font(.metric(.caption2, weight: .semibold))
                    .foregroundStyle(Theme.textFaint)
            }
        }
        .font(.rounded(style, weight: .bold))
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Nexus Vision, version \(Self.versionLabel.dropFirst())")
    }
}

// MARK: - Consentement

struct ConsentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ZStack {
            NexusBackdrop()
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 8) {
                        NexusWordmark(style: .title)
                        Text("Assistant de perception — prototype")
                            .font(.hud(.subheadline))
                            .foregroundStyle(Theme.textDim)
                    }
                    .padding(.top, 32)

                    VStack(alignment: .leading, spacing: 18) {
                        Text("Avant de commencer")
                            .font(.rounded(.title3, weight: .bold))
                            .foregroundStyle(Theme.text)

                        ConsentPoint(icon: "camera.viewfinder", title: "Caméra uniquement",
                                     detail: "Nexus Vision utilise la caméra pour suivre vos mains et reconnaître l'objet que vous désignez. Le micro n'est pas utilisé.")
                        ConsentPoint(icon: "cpu", title: "Tout reste sur l'appareil",
                                     detail: "L'analyse se fait localement. Rien n'est envoyé sur Internet, aucun compte n'est nécessaire.")
                        ConsentPoint(icon: "externaldrive.badge.xmark", title: "Rien n'est enregistré",
                                     detail: "Aucune photo, vidéo ni journal automatique. Seul un contexte de 5 secondes reste en mémoire vive, effacé à l'arrêt et en arrière-plan. Les objets que vous apprenez sont gardés sous forme d'empreintes numériques (jamais d'image), supprimables à tout moment.")
                        ConsentPoint(icon: "stop.circle", title: "Arrêt à tout moment", tint: Theme.red,
                                     detail: "Le témoin rouge « Caméra » reste visible en haut de l'écran pendant la capture, et le bouton rouge du dock coupe la caméra immédiatement.")
                        ConsentPoint(icon: "eye.slash", title: "Respect des autres",
                                     detail: "Pas de reconnaissance de personnes. Évitez de filmer des tiers sans leur accord.")
                        ConsentPoint(icon: "exclamationmark.triangle", title: "Résultats indicatifs", tint: Theme.amber,
                                     detail: "Les noms d'objets proposés peuvent être faux ; Nexus indique sa confiance et vous pouvez le corriger.")
                    }
                    .padding(22)
                    .nexusGlass(in: RoundedRectangle(cornerRadius: 30, style: .continuous))
                    .frame(maxWidth: 580)

                    Button {
                        model.acceptConsent()
                    } label: {
                        Label("J'ai compris — activer la caméra", systemImage: "checkmark.shield")
                            .font(.hud(.headline, weight: .semibold))
                    }
                    .nexusProminentButton(tint: Theme.cyan)
                    .accessibilityHint("Demande l'autorisation d'utiliser la caméra")

                    Text("iOS vous demandera ensuite l'autorisation d'accéder à la caméra.")
                        .font(.hud(.footnote))
                        .foregroundStyle(Theme.textFaint)
                        .multilineTextAlignment(.center)
                        .padding(.bottom, 28)
                }
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity)
            }
        }
    }
}

struct ConsentPoint: View {
    let icon: String
    let title: String
    var tint: Color = Theme.cyan
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.hud(.body, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 36, height: 36)
                .background(Circle().fill(tint.opacity(0.14)))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.hud(.headline, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(detail)
                    .font(.hud(.subheadline))
                    .foregroundStyle(Theme.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Carte d'état commune

/// Carte centrée en verre : icône, titre, texte, puis actions.
struct StatusCard<Actions: View>: View {
    let icon: String
    var iconColor: Color = Theme.textDim
    let title: String
    let message: String
    var note: String?
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        ZStack {
            NexusBackdrop()
            ScrollView {
                VStack(spacing: 22) {
                    NexusWordmark()
                        .padding(.top, 24)
                    VStack(spacing: 14) {
                        Image(systemName: icon)
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundStyle(iconColor)
                            .frame(width: 72, height: 72)
                            .background(Circle().fill(iconColor.opacity(0.14)))
                            .accessibilityHidden(true)
                        Text(title)
                            .font(.rounded(.title3, weight: .bold))
                            .foregroundStyle(Theme.text)
                            .multilineTextAlignment(.center)
                        Text(message)
                            .font(.hud(.subheadline))
                            .foregroundStyle(Theme.textDim)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        if let note {
                            Text(note)
                                .font(.hud(.footnote))
                                .foregroundStyle(Theme.amber)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        VStack(spacing: 14) {
                            actions()
                        }
                        .padding(.top, 6)
                    }
                    .padding(24)
                    .frame(maxWidth: 480)
                    .nexusGlass(in: RoundedRectangle(cornerRadius: 30, style: .continuous))
                }
                .padding(20)
                .frame(maxWidth: .infinity)
            }
        }
    }
}

// MARK: - Accès refusé

struct PermissionDeniedView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        StatusCard(icon: "video.slash.fill", iconColor: Theme.amber,
                   title: "Accès à la caméra refusé",
                   message: "Nexus Vision a besoin de la caméra pour fonctionner. Autorisez-la dans Réglages › Nexus Vision › Caméra. Rien n'est enregistré ni envoyé.") {
            Button {
                model.openSettings()
            } label: {
                Label("Ouvrir les Réglages", systemImage: "gearshape")
                    .font(.hud(.headline, weight: .semibold))
            }
            .nexusProminentButton(tint: Theme.cyan)

            Button {
                model.start()
            } label: {
                Text("Réessayer")
                    .frame(minWidth: 220)
            }
            .nexusGlassButton()

            PhotoModeButton()
            DemoModeButton()
        }
    }
}

// MARK: - Caméra arrêtée

struct StoppedView: View {
    @EnvironmentObject private var model: AppModel
    let onSettings: () -> Void

    var body: some View {
        if model.isStarting {
            ZStack {
                NexusBackdrop()
                VStack(spacing: 16) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(Theme.cyan)
                        .controlSize(.large)
                    Text("Démarrage de la caméra…")
                        .font(.rounded(.headline, weight: .semibold))
                        .foregroundStyle(Theme.text)
                }
                .padding(28)
                .nexusGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            }
        } else {
            StatusCard(icon: "video.slash", iconColor: Theme.textDim,
                       title: "Caméra arrêtée",
                       message: "Aucune image n'est capturée ni analysée. La mémoire de contexte a été effacée.",
                       note: model.cameraErrorMessage) {
                Button {
                    model.start()
                } label: {
                    Label("Relancer la caméra", systemImage: "video.fill")
                        .font(.hud(.headline, weight: .semibold))
                }
                .nexusProminentButton(tint: Theme.cyan)

                PhotoModeButton()
                DemoModeButton()

                Button(action: onSettings) {
                    Label("Réglages", systemImage: "gearshape")
                        .frame(minWidth: 220)
                }
                .nexusGlassButton()
            }
        }
    }
}
