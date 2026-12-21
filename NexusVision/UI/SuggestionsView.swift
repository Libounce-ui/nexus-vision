//
//  SuggestionsView.swift
//  Nexus Vision v0.5 système
//
//  Petits éléments discrets de la coquille :
//   • SuggestionChip : la suggestion du moment (une seule), bouton d'action, ✕ pour l'ignorer ;
//     pouce levé = accepter (geste), ⎋ = ignorer (clavier). Disparaît seule après quelques secondes ;
//   • SystemGestureFeedback : anneau qui se remplit pendant le maintien « main ouverte » ;
//   • HomeGrabber : barre du bas — toucher ou glisser vers le haut = accueil, plus haut = applis ouvertes.
//

import SwiftUI
import NexusCore

// MARK: - Suggestion

struct SuggestionChip: View {
    let suggestion: Suggestion
    let onAccept: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: suggestion.symbol)
                .font(.hud(.body, weight: .semibold))
                .foregroundStyle(Theme.cyan)
                .frame(width: 38, height: 38)
                .background(Circle().fill(Theme.cyan.opacity(0.16)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.title)
                    .font(.hud(.subheadline, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text(suggestion.detail)
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.textDim)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if let actionTitle = suggestion.actionTitle {
                Button(action: onAccept) {
                    Text(actionTitle)
                        .font(.hud(.subheadline, weight: .semibold))
                        .foregroundStyle(Color.black.opacity(0.85))
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 34)
                        .background(Capsule().fill(Theme.cyan))
                        .frame(minHeight: Theme.minTouch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel(actionTitle)
                .accessibilityHint("Ou levez le pouce")
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.hud(.caption, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: Theme.minTouch, height: Theme.minTouch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel("Ignorer la suggestion")
        }
        .padding(.leading, 10)
        .padding(.vertical, 6)
        .padding(.trailing, 2)
        .frame(maxWidth: 480)
        .nexusGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous), tint: Theme.cyan.opacity(0.10))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggestion : \(suggestion.title) \(suggestion.detail)")
    }
}

// MARK: - Maintien « main ouverte »

struct SystemGestureFeedback: View {
    let progress: Double
    let panelOpen: Bool

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().stroke(Theme.fill, lineWidth: 3)
                Circle()
                    .trim(from: 0, to: CGFloat(min(max(progress, 0), 1)))
                    .stroke(Theme.cyan, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.cyan)
            }
            .frame(width: 26, height: 26)
            Text(panelOpen ? "Main ouverte… retour" : "Main ouverte… accueil")
                .font(.hud(.footnote, weight: .semibold))
                .foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 38)
        .nexusGlass(in: Capsule())
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Barre du bas

struct HomeGrabber: View {
    let onHome: () -> Void
    let onSwitcher: () -> Void

    @State private var drag: CGFloat = 0

    var body: some View {
        Capsule()
            .fill(Color.white.opacity(0.6))
            .frame(width: 120, height: 5)
            .shadow(color: .black.opacity(0.4), radius: 2)
            .offset(y: drag * 0.25)
            .frame(width: 200, height: 26)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in drag = min(0, value.translation.height) }
                    .onEnded { value in
                        let dy = min(value.translation.height, value.predictedEndTranslation.height * 0.6)
                        withAnimation(SystemMotion.quick) { drag = 0 }
                        if dy < -150 {
                            onSwitcher()
                        } else if dy < -24 {
                            onHome()
                        }
                    }
            )
            .onTapGesture(perform: onHome)
            .accessibilityElement()
            .accessibilityLabel("Barre système")
            .accessibilityHint("Touchez ou glissez vers le haut pour l'accueil ; plus haut pour les applis ouvertes")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onHome() }
            .accessibilityAction(named: "Applis ouvertes") { onSwitcher() }
    }
}
