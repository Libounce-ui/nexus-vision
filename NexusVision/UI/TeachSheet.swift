//
//  TeachSheet.swift
//  Nexus Vision v0.3
//
//  Feuille « Apprendre un objet » : champ « Nom de l'objet », suggestions (nom actuel, autres
//  hypothèses), bouton Commencer. La feuille se ferme dès le début de l'apprentissage pour laisser
//  la caméra visible ; la progression s'affiche alors dans le bandeau flottant `TeachingHUD`.
//  Seuls des vecteurs numériques sont gardés, sur l'appareil (jamais d'image).
//

import SwiftUI
import NexusCore

struct TeachSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @FocusState private var fieldFocused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canStart: Bool { !trimmed.isEmpty && model.hasSelection && model.teaching == nil }

    private var suggestions: [String] {
        var list: [String] = []
        if let s = model.selection {
            let current = AppModel.capitalizeFirst(s.name)
            if !current.isEmpty && current.lowercased() != SceneObject.hudUnknownName.lowercased() {
                list.append(current)
            }
            for alt in s.alternatives {
                let a = AppModel.capitalizeFirst(alt)
                if !list.contains(a) { list.append(a) }
            }
        }
        return Array(list.prefix(4))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: "graduationcap.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(
                                LinearGradient(colors: [Theme.cyan, Theme.violet],
                                               startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 52, height: 52)
                            .nexusGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Apprendre un objet")
                                .font(.rounded(.title3, weight: .bold))
                                .foregroundStyle(Theme.text)
                            Text("Donnez-lui un nom, puis tournez-le lentement devant la caméra pendant environ 3 secondes, sous plusieurs angles.")
                                .font(.hud(.subheadline))
                                .foregroundStyle(Theme.textDim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    TextField("Nom de l'objet", text: $name)
                        .font(.hud(.body))
                        .focused($fieldFocused)
                        .submitLabel(.go)
                        .textInputAutocapitalization(.sentences)
                        .autocorrectionDisabled(false)
                        .onSubmit(start)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 50)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.fill))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(fieldFocused ? Theme.cyan.opacity(0.6) : Theme.hairline, lineWidth: 1)
                        )
                        .accessibilityLabel("Nom de l'objet")

                    if !suggestions.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(suggestions, id: \.self) { s in
                                    Button {
                                        name = s
                                    } label: {
                                        Text(s)
                                            .font(.hud(.footnote, weight: .medium))
                                            .foregroundStyle(Theme.text)
                                            .padding(.horizontal, 12)
                                            .frame(minHeight: 34)
                                            .background(Capsule().fill(Theme.fill))
                                            .frame(minHeight: Theme.minTouch)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(PressScaleStyle())
                                    .accessibilityLabel("Utiliser le nom \(s)")
                                }
                            }
                        }
                    }

                    if !model.hasSelection {
                        Label("Sélectionnez d'abord l'objet : touchez-le, pincez-le en maintenant ou pointez-le.",
                              systemImage: "exclamationmark.circle")
                            .font(.hud(.footnote, weight: .medium))
                            .foregroundStyle(Theme.amber)
                    }

                    Button(action: start) {
                        Label("Commencer", systemImage: "sparkles")
                            .frame(maxWidth: .infinity)
                    }
                    .nexusProminentButton(tint: Theme.cyan)
                    .disabled(!canStart)
                    .accessibilityHint("Ferme cette feuille ; tournez ensuite l'objet devant la caméra")

                    Label("Seules des empreintes numériques de l'objet sont gardées, sur cet appareil. Aucune image n'est enregistrée. Vous pouvez les supprimer dans Réglages › Objets appris.",
                          systemImage: "lock.shield")
                        .font(.hud(.caption))
                        .foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Apprendre")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .nexusSheetBackground()
        .preferredColorScheme(.dark)
        .tint(Theme.cyan)
        .onAppear { fieldFocused = true }
    }

    private func start() {
        guard canStart else { return }
        model.startTeaching(name: trimmed)
        dismiss()
    }
}
