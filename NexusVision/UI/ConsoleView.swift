//
//  ConsoleView.swift
//  Nexus Vision v0.3
//
//  Console texte repliable, en verre :
//   • repliée : une capsule avec la dernière réponse de Nexus (toucher pour déplier) ;
//   • dépliée : dernières lignes du dialogue, champ « Demandez à Nexus… », envoyer, commandes rapides.
//  Comportement inchangé : `model.send(_:)`, historique `model.transcript`.
//

import SwiftUI

struct ConsoleView: View {
    @EnvironmentObject private var model: AppModel
    var focused: FocusState<Bool>.Binding
    @Binding var expanded: Bool
    var maxLines: Int
    var showChips: Bool

    @State private var draft = ""

    /// Puces rapides : libellé affiché → phrase envoyée à l'Assistant.
    private static let quickCommands: [QuickCommand] = [
        QuickCommand(title: "Qu'est-ce que c'est ?", command: "Qu'est-ce que c'est ?", icon: "questionmark.circle"),
        QuickCommand(title: "À quoi ça sert ?", command: "À quoi ça sert ?", icon: "lightbulb"),
        QuickCommand(title: "Minuteur 5 min", command: "Lance un minuteur de 5 minutes", icon: "timer"),
        QuickCommand(title: "Annuler", command: "Annule le minuteur", icon: "xmark.circle"),
        QuickCommand(title: "Aide", command: "Aide", icon: "info.circle"),
    ]

    var body: some View {
        Group {
            if expanded {
                expandedPanel
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
            } else {
                collapsedPill
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.85), value: expanded)
    }

    // MARK: Replié

    private var lastLine: ChatLine? {
        model.transcript.last { $0.role != .user } ?? model.transcript.last
    }

    private var collapsedPill: some View {
        Button {
            expanded = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Theme.cyan)
                Text(lastLine?.text ?? "Demandez à Nexus…")
                    .font(.hud(.subheadline, weight: lastLine == nil ? .regular : .medium))
                    .foregroundStyle(lastLine == nil ? Theme.textDim : Theme.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up")
                    .font(.hud(.caption, weight: .bold))
                    .foregroundStyle(Theme.textDim)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle())
        .nexusGlass(in: Capsule(), interactive: true)
        .accessibilityLabel(lastLine.map { "Console. Dernier message : \($0.text)" } ?? "Console : demander à Nexus")
        .accessibilityHint("Déplie la console")
    }

    // MARK: Déplié

    private var expandedPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Label("Nexus", systemImage: "sparkles")
                    .font(.hud(.subheadline, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Spacer(minLength: 4)
                Button {
                    focused.wrappedValue = false
                    expanded = false
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.hud(.caption, weight: .bold))
                        .foregroundStyle(Theme.textDim)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Theme.fill))
                        .frame(width: Theme.minTouch, height: Theme.minTouch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .padding(.vertical, -10)
                .padding(.trailing, -8)
                .accessibilityLabel("Replier la console")
            }

            transcript
            inputRow
            if showChips {
                chips
            }
        }
        .padding(14)
        .nexusGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var transcript: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.transcript.isEmpty {
                Text("Touchez un objet, pincez-le en maintenant ou pointez-le du doigt, puis demandez « Qu'est-ce que c'est ? ».")
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(model.transcript.suffix(maxLines)) { line in
                ChatLineView(line: line)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.2), value: model.transcript.last?.id)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Dialogue avec Nexus")
    }

    private var inputRow: some View {
        HStack(spacing: 4) {
            TextField("Demandez à Nexus…", text: $draft)
                .font(.hud(.body))
                .foregroundStyle(Theme.text)
                .focused(focused)
                .submitLabel(.send)
                .textInputAutocapitalization(.sentences)
                .onSubmit(submit)
                .accessibilityLabel("Demande à Nexus")
            Button(action: submit) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(canSend ? Theme.cyan : Theme.textFaint)
                    .frame(width: Theme.minTouch, height: Theme.minTouch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            .disabled(!canSend)
            .accessibilityLabel("Envoyer")
        }
        .padding(.leading, 14)
        .padding(.trailing, 2)
        .frame(minHeight: 46)
        .background(Capsule().fill(Theme.fill))
        .overlay(Capsule().stroke(focused.wrappedValue ? Theme.cyan.opacity(0.55) : Theme.hairline, lineWidth: 0.75))
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Self.quickCommands) { item in
                    QuickChip(title: item.title, systemImage: item.icon) {
                        model.send(item.command)
                    }
                    .accessibilityHint("Envoie « \(item.command) » à Nexus")
                }
            }
        }
        .padding(.vertical, -4)
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        guard canSend else { return }
        model.send(draft)
        draft = ""
    }
}

/// Commande rapide de la console.
struct QuickCommand: Identifiable, Sendable {
    let title: String
    let command: String
    let icon: String
    var id: String { title }
}

/// Puce discrète (dans un panneau déjà en verre : pas de verre imbriqué).
struct QuickChip: View {
    let title: String
    var systemImage: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.hud(.caption, weight: .semibold))
                        .foregroundStyle(Theme.cyan)
                }
                Text(title)
                    .font(.hud(.footnote, weight: .medium))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(Capsule().fill(Theme.fill))
            .frame(minHeight: Theme.minTouch)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle())
    }
}

// MARK: - Ligne du dialogue

struct ChatLineView: View {
    let line: ChatLine

    var body: some View {
        switch line.role {
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(line.text)
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.text)
                    .lineLimit(3)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.cyan.opacity(0.22)))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Vous : \(line.text)")
        case .assistant:
            Text(line.text)
                .font(.hud(.subheadline, weight: .medium))
                .foregroundStyle(Color.white)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Nexus : \(line.text)")
        case .system:
            Label(line.text, systemImage: "info.circle")
                .font(.hud(.caption))
                .foregroundStyle(Theme.amber)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Système : \(line.text)")
        }
    }
}
