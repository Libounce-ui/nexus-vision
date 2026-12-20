//
//  DemoViews.swift
//  Nexus Vision v0.3
//
//  Mode démo (simulation) : fond animé qui remplace l'aperçu caméra (le badge « Simulation » de la
//  capsule du haut le signale toujours), et bouton d'entrée en démo des écrans sans caméra.
//  Rien ici ne touche la caméra : les mains et les objets (tasse, bouteille) viennent de
//  `SyntheticHands` / AppModel et passent par le même suivi d'objets que les vraies détections.
//

import SwiftUI
import NexusCore

// MARK: - Fond de démo

/// Dégradé sombre animé, filigrane « SIMULATION » et silhouettes de la tasse et de la bouteille
/// simulées (à la position des objets synthétiques, même repère que les superpositions).
struct DemoBackdrop: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            ZStack {
                TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: reduceMotion)) { context in
                    animatedGradient(t: context.date.timeIntervalSinceReferenceDate)
                }
                watermark
                if let box = model.demoBottleBox {
                    simulatedObject("waterbottle.fill", box: box, size: geo.size)
                }
                if let box = model.demoObjectBox {
                    simulatedObject("cup.and.saucer.fill", box: box, size: geo.size)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .accessibilityHidden(true)
    }

    private func animatedGradient(t: Double) -> some View {
        let a = t.truncatingRemainder(dividingBy: 3600)
        let glow = UnitPoint(x: 0.5 + 0.30 * cos(a / 6.0), y: 0.38 + 0.18 * sin(a / 5.0))
        return ZStack {
            LinearGradient(colors: [Color(hexRGB: 0x0B0F1A), Color(hexRGB: 0x151A2E), Color(hexRGB: 0x090B12)],
                           startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Theme.cyan.opacity(0.16), .clear],
                           center: glow, startRadius: 0, endRadius: 420)
            RadialGradient(colors: [Theme.violet.opacity(0.14), .clear],
                           center: UnitPoint(x: 1 - glow.x, y: 1 - glow.y), startRadius: 0, endRadius: 380)
        }
    }

    private var watermark: some View {
        Text("SIMULATION")
            .font(.system(size: 72, weight: .heavy, design: .rounded))
            .tracking(6)
            .foregroundStyle(Color.white.opacity(0.04))
            .lineLimit(1)
            .minimumScaleFactor(0.3)
            .rotationEffect(.degrees(-24))
            .padding(40)
    }

    private func simulatedObject(_ symbol: String, box: NRect, size: CGSize) -> some View {
        let mapper = AspectFillMapper(imageSize: model.mapperImageSize,
                                      viewSize: NSize(width: Double(size.width), height: Double(size.height)))
        let r = mapper.viewRect(fromNormalized: box)
        let w = CGFloat(r.width), h = CGFloat(r.height)
        return Image(systemName: symbol)
            .resizable()
            .scaledToFit()
            .foregroundStyle(LinearGradient(colors: [Color.white.opacity(0.6), Theme.violet.opacity(0.35)],
                                            startPoint: .top, endPoint: .bottom))
            .frame(width: max(w * 0.85, 1), height: max(h * 0.85, 1))
            .position(x: CGFloat(r.x) + w / 2, y: CGFloat(r.y) + h / 2)
    }
}

// MARK: - Bouton d'entrée en démo (écrans hors caméra)

struct DemoModeButton: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 6) {
            Button {
                model.startDemo()
            } label: {
                Label("Mode démo (simulation)", systemImage: "play.rectangle")
                    .frame(minWidth: 220)
            }
            .nexusGlassButton()
            .accessibilityHint("Affiche l'interface avec des mains et des objets simulés, sans caméra")

            Text("Mains et objets synthétiques, signalés comme tels. Aucune caméra.")
                .font(.hud(.caption))
                .foregroundStyle(Theme.textFaint)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
