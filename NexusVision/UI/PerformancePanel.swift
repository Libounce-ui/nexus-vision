//
//  PerformancePanel.swift
//  Nexus Vision v0.3
//
//  Petit panneau en verre (réglage « Panneau Performance ») : temps de chaque étage (dernier et
//  95e centile, en ms) d'après `perf.stages`, niveau de charge de l'ordonnanceur (Plein régime /
//  Réduit / Minimal), conseils, plus i/s, chauffe et mouvement ; v0.5 : ligne contour vivant + SAM 2.
//

import SwiftUI
import NexusCore

struct PerformancePanel: View {
    @EnvironmentObject private var model: AppModel
    var width: CGFloat = 270

    /// Largeur réservée aux barres.
    private var barWidth: CGFloat { max(60, width - 150) }

    var body: some View {
        let perf = model.perf
        let scale = max(66, perf.stages.map(\.p95).max() ?? 0, perf.stages.map(\.last).max() ?? 0)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Label("Performance", systemImage: "speedometer")
                    .font(.hud(.footnote, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Spacer(minLength: 4)
                Text(Theme.loadLabel(perf.level))
                    .font(.hud(.caption2, weight: .bold))
                    .foregroundStyle(Theme.loadColor(perf.level))
                    .padding(.horizontal, 8)
                    .frame(minHeight: 22)
                    .background(Capsule().fill(Theme.loadColor(perf.level).opacity(0.16)))
                    .accessibilityLabel("Charge : \(Theme.loadLabel(perf.level))")
            }

            if perf.stages.isEmpty {
                Text("Mesures en cours…")
                    .font(.hud(.caption))
                    .foregroundStyle(Theme.textDim)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(perf.stages.filter { $0.count > 0 && ($0.p95 > 0.5 || $0.name != "ui") }, id: \.name) { stage in
                        StageRow(stage: stage, scale: scale, barWidth: barWidth)
                    }
                }
            }

            HStack(spacing: 10) {
                metric("\(format(model.analysisFPS)) i/s")
                metric("\(format(model.latencyP50)) ms")
                Label(Theme.thermalLabel(model.thermal), systemImage: "thermometer.medium")
                    .foregroundStyle(Theme.thermalColor(model.thermal))
                Label(model.motionLevel.frenchLabel, systemImage: "gyroscope")
                    .foregroundStyle(Theme.motionColor(model.motionLevel))
            }
            .font(.hud(.caption2, weight: .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.7)

            // v0.5 : contour vivant (coût du suivi par image, images tenues) et segmentation (SAM 2 / Vision).
            Label(model.liveContour.statusLine, systemImage: "scribble.variable")
                .font(.hud(.caption2))
                .foregroundStyle(Theme.textDim)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            if !perf.advice.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(perf.advice.prefix(3).enumerated()), id: \.offset) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: "lightbulb.min")
                                .foregroundStyle(Theme.amber)
                            Text(item.element)
                                .foregroundStyle(Theme.textDim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.hud(.caption2))
                    }
                }
            }
        }
        .padding(14)
        .frame(width: width, alignment: .leading)
        .nexusGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Panneau performance")
        .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .topTrailing)))
    }

    private func metric(_ text: String) -> some View {
        Text(text)
            .font(.metric(.caption2, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(Theme.text)
    }

    private func format(_ v: Double?) -> String {
        guard let v, v.isFinite else { return "—" }
        return String(Int(v.rounded()))
    }
}

/// Une ligne : nom de l'étage, barre (dernier temps + repère du p95), valeurs.
struct StageRow: View {
    let stage: StageStats
    let scale: Double
    let barWidth: CGFloat

    var body: some View {
        let lastW = barWidth * CGFloat(min(max(stage.last / scale, 0), 1))
        let p95X = barWidth * CGFloat(min(max(stage.p95 / scale, 0), 1))
        let color = Self.color(for: stage.p95)
        HStack(spacing: 8) {
            Text(Self.frenchName(stage.name))
                .font(.hud(.caption2, weight: .medium))
                .foregroundStyle(Theme.textDim)
                .lineLimit(1)
                .frame(width: 62, alignment: .leading)
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.fill)
                    .frame(width: barWidth, height: 5)
                Capsule().fill(color)
                    .frame(width: max(3, lastW), height: 5)
                Capsule().fill(Color.white.opacity(0.85))
                    .frame(width: 2, height: 10)
                    .offset(x: max(0, min(p95X, barWidth) - 1))
            }
            .frame(width: barWidth, height: 10)
            .animation(.easeOut(duration: 0.25), value: stage.last)
            Text("\(Int(stage.last.rounded()))/\(Int(stage.p95.rounded()))")
                .font(.metric(.caption2, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .fixedSize()
                .transaction { $0.animation = nil }   // pas de fondu entre chiffres (illisible)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Self.frenchName(stage.name)) : dernier \(Int(stage.last.rounded())) millisecondes, 95e centile \(Int(stage.p95.rounded()))")
    }

    static func color(for ms: Double) -> Color {
        if ms > 66 { return Theme.red }
        if ms > 33 { return Theme.amber }
        return Theme.mint
    }

    /// Noms d'étage lisibles (les noms internes viennent du PerfMonitor).
    static func frenchName(_ name: String) -> String {
        switch name.lowercased() {
        case "hands", "mains": return "Mains"
        case "detector", "yolox", "detection": return "Détecteur"
        case "embedding", "siglip", "siglip2", "embeddings", "vocabulary": return "SigLIP"
        case "reid", "reidentification": return "Ré-ident."
        case "segmentation", "sam", "sam2", "contour": return "Contour"
        case "total", "frame": return "Total"
        case "tracking", "suivi": return "Suivi"
        default: return AppModel.capitalizeFirst(name)
        }
    }
}
