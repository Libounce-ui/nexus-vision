//
//  ObjectLabels.swift
//  Nexus Vision v0.4
//
//  Étiquettes en verre des objets reconnus (« Mug · 86 % »), une seule par objet, posées au-dessus
//  de la boîte par un placement glouton (`ChipPlanner`) :
//   • priorité : sélectionné > visé > confiance ;
//   • essaie au-dessus, en dessous, puis dans la boîte ; jamais hors écran ni sous les barres ;
//   • une étiquette qui chevaucherait une étiquette déjà posée est masquée (fondu), sauf visé / sélectionné.
//  La taille des étiquettes est estimée (police Dynamic Type courante) : le calcul reste très léger à
//  la cadence caméra. L'objet visé (main prête à pincer ou index pointé) a une étiquette agrandie avec
//  une consigne adaptée au geste (v0.4 : « Pincez et maintenez », « Maintenez… », « Gardez le doigt pointé »).
//  Couche purement visuelle : aucun toucher.
//

import SwiftUI
import UIKit
import NexusCore

// MARK: - Couche des étiquettes

struct ObjectLabelsLayer: View {
    @ObservedObject var model: AppModel
    /// Taille de la vue (plein écran, même repère que le Canvas).
    let viewSize: CGSize
    /// Bandes réservées en haut et en bas (barres de l'interface + zones sûres).
    let reservedTop: CGFloat
    let reservedBottom: CGFloat

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Au-delà, les étiquettes de plus faible priorité ne sont pas posées (lisibilité).
    private static let maxChips = 10

    var body: some View {
        let mapper = AspectFillMapper(imageSize: model.mapperImageSize,
                                      viewSize: NSize(width: Double(viewSize.width), height: Double(viewSize.height)))
        let objects = displayedObjects
        let hint = Self.hint(mode: model.gestureState.mode, pinch: model.pinchToSelect, point: model.pointToSelect)
        let area = CGRect(x: 8, y: reservedTop,
                          width: max(0, viewSize.width - 16),
                          height: max(0, viewSize.height - reservedTop - reservedBottom))
        let metrics = ChipMetrics.current()
        let items = objects.map { object in
            ChipPlanner.Item(id: object.id,
                             box: mapper.viewRect(fromNormalized: object.box).cgRect,
                             size: ChipPlanner.estimatedSize(object, hint: hint, metrics: metrics),
                             priority: Self.priority(of: object))
        }
        let plan = ChipPlanner.plan(items, in: area)

        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(objects) { object in
                let placement = plan[object.id]
                ObjectChip(object: object, hint: hint)
                    .position(placement?.center ?? CGPoint(x: -500, y: -500))
                    .opacity(placement?.visible == true ? 1 : 0)
                    .transition(.opacity)
            }
        }
        .frame(width: viewSize.width, height: viewSize.height)
        .animation(.spring(response: 0.3, dampingFraction: 0.82), value: model.hoveredObjectID)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var displayedObjects: [SceneObject] {
        let showAll = model.showAllDetections
        let shown = model.sceneObjects.filter { $0.isShownInHUD(showAll: showAll) }
        guard shown.count > Self.maxChips else { return shown }
        let sorted = shown.sorted { Self.priority(of: $0) > Self.priority(of: $1) }
        return Array(sorted.prefix(Self.maxChips))
    }

    /// Consigne sous le nom de l'objet visé, selon le geste en cours.
    static func hint(mode: SelectionGestureMode, pinch: Bool, point: Bool) -> ChipHint? {
        switch mode {
        case .pinchHolding:
            return ChipHint(text: "Maintenez…", symbol: "hand.pinch.fill")
        case .pointing:
            return ChipHint(text: "Gardez le doigt pointé", symbol: "hand.point.up.left.fill")
        case .pinchReady, .idle:
            if pinch { return ChipHint(text: "Pincez et maintenez", symbol: "hand.pinch") }
            if point { return ChipHint(text: "Pointez du doigt", symbol: "hand.point.up.left") }
            return nil
        }
    }

    static func priority(of object: SceneObject) -> Double {
        if object.isSelected { return 200 }
        if object.isHovered { return 100 }
        return object.confidence
    }
}

// MARK: - Étiquette

/// Consigne affichée sous le nom de l'objet visé.
struct ChipHint: Equatable {
    var text: String
    var symbol: String
}

struct ObjectChip: View {
    let object: SceneObject
    let hint: ChipHint?

    var body: some View {
        let hovered = object.isHovered && !object.isSelected
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                if object.isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Theme.cyan)
                } else if object.source == .taught {
                    Image(systemName: "graduationcap.fill")
                        .foregroundStyle(Theme.mint)
                }
                titleText
                if object.isPending {
                    PendingDots()
                } else if !object.isGenericUnknown {
                    Text("\(Int((object.confidence * 100).rounded())) %")
                        .monospacedDigit()
                        .foregroundStyle(Theme.textDim)
                }
            }
            .font(.hud(hovered ? .subheadline : .caption, weight: .semibold))
            if hovered, let hint = hint {
                Label(hint.text, systemImage: hint.symbol)
                    .font(.hud(.caption2, weight: .medium))
                    .foregroundStyle(Theme.cyan)
            }
        }
        .lineLimit(1)
        .foregroundStyle(Theme.text)
        .padding(.horizontal, hovered ? 12 : 9)
        .padding(.vertical, hovered ? 7 : 4)
        .fixedSize()
        .nexusGlass(in: RoundedRectangle(cornerRadius: hovered ? 16 : 12, style: .continuous),
                    tint: (hovered || object.isSelected) ? Theme.cyan.opacity(0.30) : nil)
        .shadow(color: Theme.cyan.opacity(hovered ? 0.35 : 0), radius: hovered ? 10 : 0)
    }

    @ViewBuilder
    private var titleText: some View {
        if object.isPending && object.isGenericUnknown {
            EmptyView()
        } else {
            Text(ChipPlanner.displayName(object))
        }
    }
}

/// « … » qui scintille doucement pendant le calcul du nom précis.
struct PendingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        Text("…")
            .foregroundStyle(Theme.cyan)
            .opacity(dim ? 0.3 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                    dim = true
                }
            }
            .accessibilityLabel("nom en cours d'analyse")
    }
}

// MARK: - Placement glouton

/// Tailles de police courantes (Dynamic Type), pour estimer la taille des étiquettes.
struct ChipMetrics {
    var caption: CGFloat
    var subheadline: CGFloat
    var caption2: CGFloat

    @MainActor
    static func current() -> ChipMetrics {
        ChipMetrics(caption: UIFont.preferredFont(forTextStyle: .caption1).pointSize,
                    subheadline: UIFont.preferredFont(forTextStyle: .subheadline).pointSize,
                    caption2: UIFont.preferredFont(forTextStyle: .caption2).pointSize)
    }
}

enum ChipPlanner {
    struct Item {
        var id: Int
        var box: CGRect
        var size: CGSize
        var priority: Double
    }

    struct Placement {
        var center: CGPoint
        var visible: Bool
    }

    /// Priorité à partir de laquelle une étiquette est toujours affichée (visé, sélectionné).
    static let forcedPriority: Double = 100
    static let gap: CGFloat = 6

    static func displayName(_ object: SceneObject) -> String {
        OverlayRenderer.truncated(object.name, limit: 28)
    }

    /// Taille estimée (largeur moyenne d'un caractère ≈ 0,56 × corps, SF semi-gras) + marges.
    static func estimatedSize(_ object: SceneObject, hint: ChipHint?, metrics: ChipMetrics) -> CGSize {
        let hovered = object.isHovered && !object.isSelected
        let fs = hovered ? metrics.subheadline : metrics.caption
        var w: CGFloat = 0
        var parts = 0
        if object.isSelected || object.source == .taught {
            w += fs * 1.15; parts += 1
        }
        if !(object.isPending && object.isGenericUnknown) {
            w += CGFloat(displayName(object).count) * fs * 0.56; parts += 1
        }
        if object.isPending {
            w += fs * 0.9; parts += 1
        } else if !object.isGenericUnknown {
            w += fs * 2.3; parts += 1
        }
        w += CGFloat(max(parts - 1, 0)) * 5
        var h = fs * 1.25
        if hovered, let hint = hint {
            let hintWidth = CGFloat(hint.text.count) * metrics.caption2 * 0.54 + metrics.caption2 * 1.3
            w = max(w, hintWidth)
            h += metrics.caption2 * 1.25 + 2
        }
        let padX: CGFloat = hovered ? 12 : 9
        let padY: CGFloat = hovered ? 7 : 4
        return CGSize(width: ceil(w + 2 * padX), height: ceil(h + 2 * padY))
    }

    /// Centre de chaque étiquette ; `visible == false` si elle chevaucherait une étiquette prioritaire.
    static func plan(_ items: [Item], in area: CGRect) -> [Int: Placement] {
        var result: [Int: Placement] = [:]
        var placed: [CGRect] = []
        let order = items.sorted { $0.priority > $1.priority }
        for item in order {
            let size = item.size
            let box = item.box
            let x = box.midX - size.width / 2
            let candidates = [
                CGPoint(x: x, y: box.minY - size.height - gap),   // au-dessus
                CGPoint(x: x, y: box.maxY + gap),                 // en dessous
                CGPoint(x: x, y: box.minY + gap),                 // dans la boîte, en haut
                CGPoint(x: x, y: box.midY - size.height / 2),     // au centre
            ]
            var chosen: CGRect?
            for c in candidates {
                let r = clamp(CGRect(origin: c, size: size), into: area)
                if !placed.contains(where: { $0.insetBy(dx: -3, dy: -3).intersects(r) }) {
                    chosen = r
                    break
                }
            }
            if let r = chosen {
                placed.append(r)
                result[item.id] = Placement(center: CGPoint(x: r.midX, y: r.midY), visible: true)
            } else {
                let r = clamp(CGRect(origin: candidates[0], size: size), into: area)
                let forced = item.priority >= forcedPriority
                if forced { placed.append(r) }
                result[item.id] = Placement(center: CGPoint(x: r.midX, y: r.midY), visible: forced)
            }
        }
        return result
    }

    /// Ramène `r` dans `area` (si `r` est plus grand, il est calé en haut à gauche).
    static func clamp(_ r: CGRect, into area: CGRect) -> CGRect {
        var o = r.origin
        o.x = min(max(o.x, area.minX), max(area.minX, area.maxX - r.width))
        o.y = min(max(o.y, area.minY), max(area.minY, area.maxY - r.height))
        return CGRect(origin: o, size: r.size)
    }
}
