//
//  SelectionCard.swift
//  Nexus Vision v0.3
//
//  Fiche en verre de l'objet sélectionné : nom en grand, article et catégorie, barre de confiance,
//  « À quoi ça sert », autres noms possibles (« Pas ça ? » → `correctSelection(name:)`), origine
//  du nom (Détecteur / Vocabulaire / Appris) et état du suivi (« Cible hors champ — je la cherche… »,
//  « Retrouvée »). iPad : carte flottante en bas à gauche ; iPhone : carte pleine largeur au-dessus
//  du dock (version compacte).
//  v0.4 : bouton « Analyser · Questions » → `DetailSheet` (lecture du texte, IA Apple locale, questions).
//

import SwiftUI
import NexusCore

/// Contenu affiché par la fiche (depuis `SelectionInfo`, ou repli sur l'état v0.2).
struct SelectionCardContent: Equatable {
    var name: String
    var article: String?
    var category: String?
    var usage: String?
    var confidence: Double?
    var source: LabelSource?
    var sourceText: String?
    var alternatives: [String]
    var searching: Bool
    var reacquired: Bool

    @MainActor
    static func make(from model: AppModel) -> SelectionCardContent? {
        if let s = model.selection {
            var searching = false
            var reacquired = false
            switch s.phase {
            case .searching: searching = true
            case .reacquired: reacquired = true
            case .tracking: break
            }
            let article = s.article.trimmingCharacters(in: .whitespaces)
            return SelectionCardContent(
                name: AppModel.capitalizeFirst(s.name),
                article: article.isEmpty ? nil : article,
                category: s.category,
                usage: s.usage,
                confidence: s.confidence,
                source: s.source,
                sourceText: nil,
                alternatives: Array(s.alternatives.prefix(3)),
                searching: searching,
                reacquired: reacquired)
        }
        guard model.hasSelection else { return nil }
        var lost = false
        if case .lost = model.tracking { lost = true }
        return SelectionCardContent(
            name: model.selectionTitle ?? "Analyse…",
            article: nil,
            category: model.selectionCategory,
            usage: model.selectionUsage,
            confidence: nil,
            source: nil,
            sourceText: model.selectionSource,
            alternatives: [],
            searching: lost,
            reacquired: false)
    }
}

struct SelectionCard: View {
    @EnvironmentObject private var model: AppModel
    /// Version compacte (iPhone) : moins de lignes pour l'usage.
    var compact: Bool
    /// Ouvre la feuille « Apprendre » (pour donner un autre nom).
    let onTeach: () -> Void
    /// v0.4 — feuille « Analyse » (texte lu, IA locale, questions).
    @State private var showDetail = false

    var body: some View {
        if let content = SelectionCardContent.make(from: model) {
            card(content)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func card(_ c: SelectionCardContent) -> some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            header(c)

            if c.searching {
                SearchingRow()
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(c.name)
                    .font(.rounded(compact ? .title3 : .title2, weight: .bold))
                    .foregroundStyle(c.searching ? Theme.textDim : Theme.text)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle = subtitle(c) {
                    Text(subtitle)
                        .font(.hud(.subheadline))
                        .foregroundStyle(Theme.textDim)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }

            if let confidence = c.confidence, !c.searching {
                ConfidenceBar(value: confidence)
            }

            if let usage = c.usage, !usage.isEmpty, !c.searching {
                Text(usage)
                    .font(.hud(compact ? .footnote : .callout))
                    .foregroundStyle(Theme.text.opacity(0.9))
                    .lineLimit(compact ? 2 : 4)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !c.searching && (!c.alternatives.isEmpty || c.source != nil) {
                alternativesRow(c)
            }

            analyzeButton(c)
        }
        .padding(compact ? 14 : 18)
        .frame(maxWidth: compact ? .infinity : 360, alignment: .leading)
        .nexusGlass(in: RoundedRectangle(cornerRadius: compact ? 24 : 28, style: .continuous))
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: c)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Objet sélectionné")
        .sheet(isPresented: $showDetail) {
            DetailSheet(answers: model.answers, mode: .object)
                .environmentObject(model)
        }
    }

    // MARK: « Analyser · Questions » (v0.4)

    private func analyzeButton(_ c: SelectionCardContent) -> some View {
        Button {
            showDetail = true
        } label: {
            Label("Analyser · Questions", systemImage: "sparkle.magnifyingglass")
                .font(.hud(compact ? .footnote : .subheadline, weight: .semibold))
                .foregroundStyle(Theme.cyan)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(Capsule().fill(Theme.cyan.opacity(0.14)))
                .overlay(Capsule().stroke(Theme.cyan.opacity(0.35), lineWidth: 0.5))
                .frame(minHeight: Theme.minTouch)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle())
        .disabled(c.searching)
        .opacity(c.searching ? 0.5 : 1)
        .accessibilityLabel("Analyser l'objet et poser des questions")
        .accessibilityHint("Lit le texte de l'objet et l'identifie précisément avec l'IA de l'appareil")
    }

    // MARK: En-tête

    private func header(_ c: SelectionCardContent) -> some View {
        HStack(spacing: 8) {
            if let source = c.source {
                SourceBadge(source: source)
            } else if let text = c.sourceText {
                Label(text, systemImage: "wand.and.rays")
                    .font(.hud(.caption, weight: .semibold))
                    .foregroundStyle(Theme.textDim)
                    .lineLimit(1)
            }
            if c.reacquired {
                Label("Retrouvée", systemImage: "checkmark.circle.fill")
                    .font(.hud(.caption, weight: .semibold))
                    .foregroundStyle(Theme.mint)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 24)
                    .background(Capsule().fill(Theme.mint.opacity(0.16)))
                    .transition(.scale.combined(with: .opacity))
            }
            Spacer(minLength: 4)
            Button {
                model.clearSelection()
            } label: {
                Image(systemName: "xmark")
                    .font(.hud(.caption, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Theme.fill))
                    .frame(width: Theme.minTouch, height: Theme.minTouch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            .padding(.vertical, -10)
            .padding(.trailing, -10)
            .accessibilityLabel("Effacer la sélection")
        }
    }

    private func subtitle(_ c: SelectionCardContent) -> String? {
        var parts: [String] = []
        if let a = c.article, !a.isEmpty { parts.append(a) }
        if let cat = c.category, !cat.isEmpty { parts.append(cat) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: « Pas ça ? »

    private func alternativesRow(_ c: SelectionCardContent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Pas ça ?")
                .font(.hud(.caption, weight: .semibold))
                .foregroundStyle(Theme.textFaint)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(c.alternatives, id: \.self) { alt in
                        Button {
                            model.correctSelection(name: alt)
                        } label: {
                            Text(AppModel.capitalizeFirst(alt))
                                .font(.hud(.footnote, weight: .medium))
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 32)
                                .background(Capsule().fill(Theme.fill))
                                .overlay(Capsule().stroke(Theme.hairline, lineWidth: 0.5))
                                .frame(minHeight: Theme.minTouch)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressScaleStyle())
                        .accessibilityLabel("C'est plutôt : \(alt)")
                        .accessibilityHint("Corrige le nom et l'apprend pour la suite")
                    }
                    Button(action: onTeach) {
                        Label("Autre nom…", systemImage: "pencil")
                            .font(.hud(.footnote, weight: .medium))
                            .foregroundStyle(Theme.cyan)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 32)
                            .background(Capsule().fill(Theme.cyan.opacity(0.14)))
                            .frame(minHeight: Theme.minTouch)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle())
                    .accessibilityLabel("Donner un autre nom à cet objet")
                }
            }
            .padding(.vertical, -6)
        }
    }
}

// MARK: - Éléments

/// Origine du nom : Détecteur / Vocabulaire / Appris / Simulation.
struct SourceBadge: View {
    let source: LabelSource

    var body: some View {
        let color = Theme.sourceColor(source)
        Label(Theme.sourceLabel(source), systemImage: Theme.sourceSymbol(source))
            .font(.hud(.caption, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(minHeight: 24)
            .background(Capsule().fill(color.opacity(0.15)))
            .accessibilityLabel("Origine du nom : \(Theme.sourceLabel(source))")
    }
}

/// Barre de confiance arrondie + pourcentage.
struct ConfidenceBar: View {
    let value: Double

    var body: some View {
        let v = min(max(value, 0), 1)
        let color = Theme.confidenceColor(v)
        HStack(spacing: 10) {
            Capsule()
                .fill(Theme.fill)
                .frame(height: 6)
                .overlay(alignment: .leading) {
                    GeometryReader { geo in
                        Capsule()
                            .fill(LinearGradient(colors: [color.opacity(0.75), color],
                                                 startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(6, geo.size.width * CGFloat(v)))
                    }
                }
                .clipShape(Capsule())
            Text("\(Int((v * 100).rounded())) %")
                .font(.metric(.caption, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(color)
                .frame(minWidth: 42, alignment: .trailing)
            if v < 0.45 {
                Text("incertain")
                    .font(.hud(.caption2, weight: .medium))
                    .foregroundStyle(Theme.amber)
            }
        }
        .animation(.easeOut(duration: 0.3), value: v)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Confiance \(Int((v * 100).rounded())) pour cent\(v < 0.45 ? ", incertain" : "")")
    }
}

/// « Cible hors champ — je la cherche… » avec icône pulsée.
struct SearchingRow: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "scope")
                .foregroundStyle(Theme.amber)
                .symbolEffect(.pulse)
            Text("Cible hors champ — je la cherche…")
                .font(.hud(.subheadline, weight: .medium))
                .foregroundStyle(Theme.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
