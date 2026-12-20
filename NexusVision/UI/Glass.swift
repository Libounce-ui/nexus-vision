//
//  Glass.swift
//  Nexus Vision v0.3
//
//  SEUL fichier qui touche aux API Liquid Glass (iOS 26). Partout ailleurs on appelle :
//   • `.nexusGlass(in:tint:interactive:)`      — verre sur une forme ;
//   • `NexusGlassGroup(spacing:) { … }`          — conteneur (fusion / morphing des verres voisins) ;
//   • `.nexusGlassID(_:in:)`                     — identité de morphing dans un conteneur ;
//   • `.nexusProminentButton(tint:)` / `.nexusGlassButton()` — styles de boutons ;
//   • `GlassIconButton`                          — bouton rond 44+ pt.
//  Sous iOS 17–25 : repli en matériau `.ultraThinMaterial` + teinte + filet fin.
//

import SwiftUI

// MARK: - Verre sur une forme

struct NexusGlassModifier<S: Shape>: ViewModifier {
    var shape: S
    var tint: Color?
    var interactive: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(Self.makeGlass(tint: tint, interactive: interactive), in: shape)
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        shape.fill(tint.map { $0.opacity(0.22) } ?? Color.black.opacity(0.16))
                    }
                }
                .overlay {
                    shape.stroke(Color.white.opacity(0.18), lineWidth: 0.75)
                }
        }
    }

    @available(iOS 26.0, *)
    static func makeGlass(tint: Color?, interactive: Bool) -> Glass {
        var glass = Glass.regular
        if let tint {
            glass = glass.tint(tint)
        }
        if interactive {
            glass = glass.interactive()
        }
        return glass
    }
}

extension View {
    /// Liquid Glass (iOS 26) ou matériau translucide (iOS 17–25) sur `shape`.
    /// `tint` : teinte légère (passer une couleur déjà atténuée, ex. `Theme.cyan.opacity(0.35)`).
    /// `interactive` : réaction au toucher (boutons) — seulement sur les éléments touchables.
    func nexusGlass<S: Shape>(in shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(NexusGlassModifier(shape: shape, tint: tint, interactive: interactive))
    }

    /// Verre en capsule (forme par défaut).
    func nexusGlass(tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(NexusGlassModifier(shape: Capsule(), tint: tint, interactive: interactive))
    }

    /// Identité de morphing Liquid Glass (sans effet avant iOS 26).
    @ViewBuilder
    func nexusGlassID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }
}

// MARK: - Conteneur

/// `GlassEffectContainer` sous iOS 26 (les verres proches fusionnent et se transforment),
/// simple contenu avant.
struct NexusGlassGroup<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            // Fermeture passée telle quelle (pas de littéral) : indépendant du constructeur de résultat.
            GlassEffectContainer(spacing: spacing, content: content)
        } else {
            content()
        }
    }
}

// MARK: - Styles de boutons

/// Repli iOS 17 du bouton principal : capsule pleine teintée.
struct FallbackProminentButtonStyle: ButtonStyle {
    var tint: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.hud(.headline, weight: .semibold))
            .foregroundStyle(Color.black.opacity(0.85))
            .padding(.horizontal, 22)
            .frame(minHeight: 50)
            .background(Capsule().fill(tint))
            .overlay(Capsule().stroke(Color.white.opacity(0.35), lineWidth: 0.75))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

/// Repli iOS 17 du bouton secondaire : capsule en matériau.
struct FallbackGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.hud(.subheadline, weight: .semibold))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 18)
            .frame(minHeight: Theme.minTouch)
            .background(Capsule().fill(.ultraThinMaterial))
            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

/// Légère réduction au toucher (boutons dont le verre est posé à l'extérieur).
struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.75), value: configuration.isPressed)
    }
}

struct NexusProminentButtonModifier: ViewModifier {
    var tint: Color

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .tint(tint)
        } else {
            content.buttonStyle(FallbackProminentButtonStyle(tint: tint))
        }
    }
}

struct NexusGlassButtonModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .buttonStyle(.glass)
                .controlSize(.large)
        } else {
            content.buttonStyle(FallbackGlassButtonStyle())
        }
    }
}

extension View {
    /// Bouton principal : `.glassProminent` (iOS 26) ou capsule pleine.
    func nexusProminentButton(tint: Color = Theme.cyan) -> some View {
        modifier(NexusProminentButtonModifier(tint: tint))
    }

    /// Bouton secondaire : `.glass` (iOS 26) ou capsule en matériau.
    func nexusGlassButton() -> some View {
        modifier(NexusGlassButtonModifier())
    }
}

// MARK: - Bouton rond en verre

/// Bouton rond (≥ 44 pt) : icône SF Symbols sur verre interactif, teinte optionnelle.
struct GlassIconButton: View {
    let systemName: String
    let label: String
    var tint: Color? = nil
    var iconColor: Color = Theme.text
    var size: CGFloat = 50
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size * 0.36, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: max(size, Theme.minTouch), height: max(size, Theme.minTouch))
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle())
        .nexusGlass(in: Circle(), tint: tint, interactive: true)
        .accessibilityLabel(label)
    }
}

/// Contenu d'un bouton rond en verre, pour les contrôles qui ne sont pas des `Button`
/// (ex. `PhotosPicker`).
struct GlassIconLabel: View {
    let systemName: String
    var iconColor: Color = Theme.text
    var size: CGFloat = 50

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.36, weight: .semibold))
            .foregroundStyle(iconColor)
            .frame(width: max(size, Theme.minTouch), height: max(size, Theme.minTouch))
            .contentShape(Circle())
    }
}

// MARK: - Fond des feuilles

extension View {
    /// Sous iOS 26 les feuilles sont déjà en Liquid Glass ; avant, matériau translucide.
    @ViewBuilder
    func nexusSheetBackground() -> some View {
        if #available(iOS 26.0, *) {
            self
        } else {
            self.presentationBackground(.ultraThinMaterial)
        }
    }
}
