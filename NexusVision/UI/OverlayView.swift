//
//  OverlayView.swift
//  Nexus Vision v0.4
//
//  Dessin au-dessus de l'image (caméra, photo ou démo), dans UN seul Canvas (rapide à la cadence
//  caméra) :
//   • objets reconnus : contour fin arrondi (blanc 60 %) ; objet visé par une main : halo cyan ;
//   • objet sélectionné : VRAI contour (`selection.contour`) en courbe lissée, trait en dégradé
//     cyan → violet animé, léger remplissage et halo ; sinon boîte serrée arrondie ;
//   • mains : squelette fin (si activé) ; anneau de pincement au point visé, rempli selon
//     `pinchReadiness` ;
//   • v0.4 — gestes de sélection (`gestureState`) : pincement maintenu = anneau de progression qui se remplit
//     en 0,35 s ; index pointé = rayon discret du bout du doigt vers l'objet visé + jauge (0,8 s) ;
//   • retours : pincement (anneau qui se resserre, « Rien ici » en ambre), sélection en attente, rectangle
//     tracé au doigt.
//   • v0.5 (lot « contour ») : le contour de la sélection est relu à CHAQUE image d'écran (≤ 60 Hz) dans le suivi
//     temps réel (`LiveContourEngine`), à l'instant de l'image affichée (retard de l'aperçu compensé) : il colle
//     à l'objet sans attendre la publication du modèle (15 i/s).
//  Les étiquettes en verre sont des vues SwiftUI à part (ObjectLabelsLayer).
//  Toutes les conversions image → vue passent par AspectFillMapper.
//

import SwiftUI
import QuartzCore
import NexusCore

/// Forme de la sélection à dessiner.
struct OverlaySelection {
    var box: NRect?
    var contour: [NPoint]
    var searching: Bool
}

/// Instantané des données de dessin (le Canvas ne lit jamais le modèle).
struct OverlaySnapshot {
    var imageSize: NSize
    var hands: [TrackedHand]
    var showSkeleton: Bool
    var objects: [SceneObject]
    var selection: OverlaySelection?
    var aimPoint: NPoint?
    var pinchReadiness: Double
    var showPinchRing: Bool
    var pendingPoint: NPoint?
    var pendingRect: NRect?
    var pinch: PinchFeedback?
    var reticle: NPoint?
    var reduceMotion: Bool
    /// v0.4 — geste de sélection en cours.
    var gesture: SelectionGestureState = .idle

    /// Vrai si quelque chose est animé dans le temps (dégradé de sélection, pulsations).
    var needsAnimation: Bool {
        if reduceMotion { return false }
        if selection != nil || pendingPoint != nil || pendingRect != nil || pinch != nil { return true }
        return false
    }
}

struct OverlayView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let snapshot = makeSnapshot()
        let live = liveTarget(snapshot)
        // v0.5 : contour vivant → 60 Hz, et jamais en pause (suivre l'objet n'est pas une animation décorative).
        TimelineView(.animation(minimumInterval: live != nil ? 1.0 / 60.0 : 1.0 / 30.0,
                                paused: !snapshot.needsAnimation && live == nil)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                var frame = snapshot
                if let l = live {
                    frame.selection = Self.liveSelection(snapshot.selection, engine: l.engine, id: l.id,
                                                         hostTime: CACurrentMediaTime())
                }
                OverlayRenderer.draw(frame, in: ctx, size: size, time: t)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// v0.5 — suivi temps réel de la sélection courante (nil : pas de sélection suivie, cible perdue, démo, photo).
    private func liveTarget(_ snapshot: OverlaySnapshot) -> (engine: LiveContourEngine, id: Int)? {
        guard !LiveContourEngine.disabledByLaunch, let id = model.currentSelectionID,
              let selection = snapshot.selection, !selection.searching else { return nil }
        let engine = model.liveContour
        guard engine.liveTargetID == id else { return nil }
        return (engine, id)
    }

    /// v0.5 — sélection dessinée d'après le suivi temps réel : contour suivi ; sans contour encore connu, boîte
    /// suivie et dernier contour publié recalé sur elle. Suivi périmé → sélection publiée telle quelle.
    static func liveSelection(_ published: OverlaySelection?, engine: LiveContourEngine, id: Int,
                              hostTime: Double) -> OverlaySelection? {
        guard let base = published, !base.searching,
              let frame = engine.frame(forDisplayAt: hostTime, id: id), frame.box.isValid else { return published }
        if frame.contour.count >= 3 {
            return OverlaySelection(box: frame.box, contour: frame.contour, searching: false)
        }
        var contour = base.contour
        if contour.count >= 3, let box = base.box, box.isValid {
            contour = SceneGeometry.mapContour(contour, from: box, to: frame.box)
        }
        return OverlaySelection(box: frame.box, contour: contour, searching: false)
    }

    private func makeSnapshot() -> OverlaySnapshot {
        let showAll = model.showAllDetections
        let objects = model.sceneObjects.filter { !$0.isSelected && $0.isShownInHUD(showAll: showAll) }

        var selection: OverlaySelection?
        if let s = model.selection {
            var searching = false
            if case .searching = s.phase { searching = true }
            selection = OverlaySelection(box: s.box, contour: s.contour, searching: searching)
        } else if model.hasSelection {
            // Repli : sélection sans fiche v0.3 (ex. analyse locale) — état de suivi existant.
            switch model.tracking {
            case .tracking(_, let box, _):
                selection = OverlaySelection(box: box, contour: model.selectionContour, searching: false)
            case .lost:
                selection = OverlaySelection(box: model.lastTrackedBox, contour: [], searching: true)
            case .idle:
                selection = nil
            }
        }

        return OverlaySnapshot(
            imageSize: model.mapperImageSize,
            hands: model.hands,
            showSkeleton: model.showSkeleton,
            objects: objects,
            selection: selection,
            aimPoint: model.aimPoint,
            pinchReadiness: model.pinchReadiness,
            showPinchRing: (model.pinchToSelect || model.pointToSelect) && model.analysisEnabled,
            pendingPoint: model.pendingPoint,
            pendingRect: model.pendingRect,
            pinch: model.pinchFeedback,
            reticle: model.pointerReticle,
            reduceMotion: reduceMotion,
            gesture: model.gestureState
        )
    }
}

// MARK: - Rendu

enum OverlayRenderer {

    /// Part maximale de l'écran qu'une boîte de repli peut couvrir.
    static let maxFallbackCoverage: CGFloat = 0.6

    static func draw(_ s: OverlaySnapshot, in ctx: GraphicsContext, size: CGSize, time t: Double) {
        guard size.width > 1, size.height > 1, s.imageSize.width > 0, s.imageSize.height > 0 else { return }
        let mapper = AspectFillMapper(imageSize: s.imageSize,
                                      viewSize: NSize(width: Double(size.width), height: Double(size.height)))

        drawObjects(s.objects, mapper: mapper, in: ctx)

        if let selection = s.selection {
            drawSelection(selection, mapper: mapper, in: ctx, canvas: size,
                          time: t, animated: !s.reduceMotion)
        }

        if s.showSkeleton {
            for hand in s.hands {
                drawHand(hand, mapper: mapper, in: ctx)
            }
        }

        drawPending(s, mapper: mapper, in: ctx, canvas: size, time: t)

        if let pinch = s.pinch {
            let p = mapper.viewPoint(fromNormalized: pinch.point).cgPoint
            drawPinchFeedback(pinch, at: p, animated: !s.reduceMotion, in: ctx, time: t)
            if let caption = pinch.caption {
                drawCaption(caption, at: CGPoint(x: p.x, y: p.y + 48), in: ctx, canvas: size)
            }
        }

        let g = s.gesture
        if s.showPinchRing && g.mode == .pointing {
            drawPointing(g, mapper: mapper, in: ctx)
        } else if s.showPinchRing && g.mode == .pinchHolding, let aim = g.aim {
            let p = mapper.viewPoint(fromNormalized: aim).cgPoint
            drawPinchHold(at: p, progress: g.progress, in: ctx)
        } else if s.showPinchRing, let aim = s.aimPoint {
            let p = mapper.viewPoint(fromNormalized: aim).cgPoint
            drawPinchRing(at: p, readiness: s.pinchReadiness, in: ctx)
        } else if let reticle = s.reticle {
            let p = mapper.viewPoint(fromNormalized: reticle).cgPoint
            drawPointer(at: p, in: ctx)
        }
    }

    // MARK: Objets

    private static func drawObjects(_ objects: [SceneObject], mapper: AspectFillMapper, in ctx: GraphicsContext) {
        for object in objects {
            let r = mapper.viewRect(fromNormalized: object.box).cgRect
            guard r.width > 4, r.height > 4 else { continue }
            let radius = min(14, min(r.width, r.height) * 0.16)
            let shape = Path(roundedRect: r, cornerRadius: radius, style: .continuous)
            if object.isHovered {
                ctx.stroke(shape, with: .color(Theme.cyan.opacity(0.18)), lineWidth: 10)
                ctx.stroke(shape, with: .color(Theme.cyan.opacity(0.35)), lineWidth: 4.5)
                ctx.fill(shape, with: .color(Theme.cyan.opacity(0.07)))
                ctx.stroke(shape, with: .color(Color.white.opacity(0.95)), lineWidth: 1.6)
            } else {
                // Ombre très légère pour rester lisible sur fond clair.
                ctx.stroke(shape, with: .color(Color.black.opacity(0.18)), lineWidth: 2.5)
                ctx.stroke(shape, with: .color(Color.white.opacity(object.isPending ? 0.38 : 0.6)), lineWidth: 1)
            }
        }
    }

    // MARK: Sélection

    private static func drawSelection(_ sel: OverlaySelection, mapper: AspectFillMapper,
                                      in ctx: GraphicsContext, canvas: CGSize,
                                      time t: Double, animated: Bool) {
        var path: Path?
        if sel.contour.count >= 3 && !sel.searching {
            var points: [CGPoint] = []
            points.reserveCapacity(sel.contour.count)
            // Au-delà de 120 points, un sur deux suffit (le lissage fait le reste).
            let step = sel.contour.count > 120 ? 2 : 1
            var i = 0
            while i < sel.contour.count {
                points.append(mapper.viewPoint(fromNormalized: sel.contour[i]).cgPoint)
                i += step
            }
            path = catmullRomClosedPath(points)
        } else if let box = sel.box {
            let r = mapper.viewRect(fromNormalized: box).cgRect
            guard r.width > 2, r.height > 2 else { return }
            if coverage(of: r, in: canvas) > maxFallbackCoverage {
                // Jamais de grand cadre : repère discret au centre.
                let c = CGPoint(x: r.midX, y: r.midY)
                let ring = Path(ellipseIn: CGRect(x: c.x - 12, y: c.y - 12, width: 24, height: 24))
                ctx.stroke(ring, with: .color(Theme.cyan), lineWidth: 2)
                return
            }
            let radius = min(18, min(r.width, r.height) * 0.2)
            path = Path(roundedRect: r, cornerRadius: radius, style: .continuous)
        }
        guard let path else { return }

        if sel.searching {
            // Cible hors champ : dernière position, en pointillés discrets.
            ctx.stroke(path, with: .color(Color.white.opacity(0.45)),
                       style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [6, 7]))
            return
        }

        let bounds = path.boundingRect
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let angle = animated ? Angle.radians(t * 1.4) : .zero
        let breathe = animated ? 0.5 + 0.5 * sin(t * 2.2) : 0.5
        let style = StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round)

        ctx.fill(path, with: .color(Theme.cyan.opacity(0.10)))
        ctx.stroke(path, with: .color(Theme.violet.opacity(0.10 + 0.08 * breathe)),
                   style: StrokeStyle(lineWidth: 16, lineCap: .round, lineJoin: .round))
        ctx.stroke(path, with: .color(Theme.cyan.opacity(0.22 + 0.10 * breathe)),
                   style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
        ctx.stroke(path, with: .conicGradient(Theme.selectionGradient, center: center, angle: angle), style: style)
    }

    // MARK: Mains

    private static func drawHand(_ hand: TrackedHand, mapper: AspectFillMapper, in ctx: GraphicsContext) {
        let color = Theme.handColor(hand.pose.chirality)
        let pose = hand.pose

        var bones = Path()
        for (a, b) in HandPose.bones {
            guard let pa = pose[a], let pb = pose[b] else { continue }
            bones.move(to: mapper.viewPoint(fromNormalized: pa).cgPoint)
            bones.addLine(to: mapper.viewPoint(fromNormalized: pb).cgPoint)
        }
        ctx.stroke(bones, with: .color(Color.black.opacity(0.22)),
                   style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        ctx.stroke(bones, with: .color(color.opacity(0.85)),
                   style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))

        var dots = Path()
        for (joint, point) in pose.joints {
            let v = mapper.viewPoint(fromNormalized: point).cgPoint
            let r: CGFloat
            switch joint {
            case .thumbTip, .indexTip: r = 3.6
            case .middleTip, .ringTip, .littleTip, .wrist: r = 2.8
            default: r = 2.0
            }
            dots.addEllipse(in: CGRect(x: v.x - r, y: v.y - r, width: r * 2, height: r * 2))
        }
        ctx.fill(dots, with: .color(color))
    }

    // MARK: Anneau de pincement

    /// Cercle au point visé : vide quand la main est ouverte, rempli quand les doigts se joignent.
    private static func drawPinchRing(at p: CGPoint, readiness: Double, in ctx: GraphicsContext) {
        let k = CGFloat(min(max(readiness, 0), 1))
        let r: CGFloat = 20 - 4 * k
        let circle = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)

        if k > 0.85 {
            let glow = Path(ellipseIn: circle.insetBy(dx: -5, dy: -5))
            ctx.stroke(glow, with: .color(Theme.cyan.opacity(0.28)), lineWidth: 7)
        }
        // Piste.
        ctx.stroke(Path(ellipseIn: circle), with: .color(Color.black.opacity(0.25)), lineWidth: 3.5)
        ctx.stroke(Path(ellipseIn: circle), with: .color(Color.white.opacity(0.55)), lineWidth: 1.4)
        // Progression.
        if k > 0.02 {
            var arc = Path()
            arc.addArc(center: p, radius: r, startAngle: .degrees(-90),
                       endAngle: .degrees(-90 + 360 * Double(k)), clockwise: false)
            ctx.stroke(arc, with: .color(Theme.cyan), style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
        }
        // Remplissage central.
        let inner = 3 + (r - 5) * k
        let disc = Path(ellipseIn: CGRect(x: p.x - inner, y: p.y - inner, width: inner * 2, height: inner * 2))
        ctx.fill(disc, with: .color(Color.white.opacity(0.30 + 0.55 * Double(k))))
    }

    /// Pincement maintenu : anneau qui se remplit en `holdDuration` (0,35 s) ; à 100 % la sélection a lieu.
    private static func drawPinchHold(at p: CGPoint, progress: Double, in ctx: GraphicsContext) {
        let k = CGFloat(min(max(progress, 0), 1))
        let r: CGFloat = 19
        let circle = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
        ctx.stroke(Path(ellipseIn: circle.insetBy(dx: -5, dy: -5)), with: .color(Theme.cyan.opacity(0.15 + 0.25 * Double(k))),
                   lineWidth: 7)
        ctx.stroke(Path(ellipseIn: circle), with: .color(Color.black.opacity(0.3)), lineWidth: 5)
        ctx.stroke(Path(ellipseIn: circle), with: .color(Color.white.opacity(0.45)), lineWidth: 1.4)
        if k > 0.01 {
            var arc = Path()
            arc.addArc(center: p, radius: r, startAngle: .degrees(-90),
                       endAngle: .degrees(-90 + 360 * Double(k)), clockwise: false)
            ctx.stroke(arc, with: .color(Theme.cyan), style: StrokeStyle(lineWidth: 3.6, lineCap: .round))
        }
        let inner: CGFloat = 5 + 6 * k
        let disc = Path(ellipseIn: CGRect(x: p.x - inner, y: p.y - inner, width: inner * 2, height: inner * 2))
        ctx.fill(disc, with: .color(Color.white.opacity(0.55 + 0.4 * Double(k))))
    }

    /// Index pointé : rayon discret (pointillés) du bout du doigt vers l'objet visé ou le bord de l'image ;
    /// sur l'objet visé, jauge de maintien (0,8 s).
    private static func drawPointing(_ g: SelectionGestureState, mapper: AspectFillMapper, in ctx: GraphicsContext) {
        guard let o = g.rayOrigin, let e = g.rayEnd else { return }
        let a = mapper.viewPoint(fromNormalized: o).cgPoint
        let b = mapper.viewPoint(fromNormalized: e).cgPoint
        var line = Path()
        line.move(to: a)
        line.addLine(to: b)
        ctx.stroke(line, with: .color(Color.black.opacity(0.22)), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        ctx.stroke(line, with: .color(Color.white.opacity(g.hoveredTrackID != nil ? 0.75 : 0.45)),
                   style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [5, 6]))
        let tip = Path(ellipseIn: CGRect(x: a.x - 3.5, y: a.y - 3.5, width: 7, height: 7))
        ctx.fill(tip, with: .color(Color.white.opacity(0.85)))

        guard g.hoveredTrackID != nil, let aim = g.aim else {
            // Rien sous le rayon : petit cercle creux au bout.
            let end = Path(ellipseIn: CGRect(x: b.x - 5, y: b.y - 5, width: 10, height: 10))
            ctx.stroke(end, with: .color(Color.white.opacity(0.5)), lineWidth: 1.2)
            return
        }
        let p = mapper.viewPoint(fromNormalized: aim).cgPoint
        let k = CGFloat(min(max(g.progress, 0), 1))
        let r: CGFloat = 16
        let circle = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
        ctx.stroke(Path(ellipseIn: circle), with: .color(Color.black.opacity(0.28)), lineWidth: 4.5)
        ctx.stroke(Path(ellipseIn: circle), with: .color(Color.white.opacity(0.6)), lineWidth: 1.3)
        if k > 0.01 {
            var arc = Path()
            arc.addArc(center: p, radius: r, startAngle: .degrees(-90),
                       endAngle: .degrees(-90 + 360 * Double(k)), clockwise: false)
            ctx.stroke(arc, with: .color(Theme.cyan), style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
        }
        let dot = Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6))
        ctx.fill(dot, with: .color(Theme.cyan))
    }

    /// Repère discret d'un doigt qui pointe (sans anneau de pincement).
    private static func drawPointer(at p: CGPoint, in ctx: GraphicsContext) {
        let r: CGFloat = 7
        let dot = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
        ctx.fill(dot, with: .color(Color.white.opacity(0.35)))
        ctx.stroke(dot, with: .color(Color.white.opacity(0.9)), lineWidth: 1.2)
    }

    // MARK: Sélection en attente

    private static func drawPending(_ s: OverlaySnapshot, mapper: AspectFillMapper,
                                    in ctx: GraphicsContext, canvas: CGSize, time t: Double) {
        if let p = s.pendingPoint {
            let v = mapper.viewPoint(fromNormalized: p).cgPoint
            let phase = s.reduceMotion ? 0.5 : (t.truncatingRemainder(dividingBy: 1.1)) / 1.1
            let radius = 10 + CGFloat(phase) * 26
            let ring = Path(ellipseIn: CGRect(x: v.x - radius, y: v.y - radius, width: radius * 2, height: radius * 2))
            ctx.stroke(ring, with: .color(Theme.cyan.opacity(0.9 * (1 - phase))), lineWidth: 2)
            let core = Path(ellipseIn: CGRect(x: v.x - 4, y: v.y - 4, width: 8, height: 8))
            ctx.fill(core, with: .color(Color.white))
            drawCaption("Analyse…", at: CGPoint(x: v.x, y: v.y - 44), in: ctx, canvas: canvas)
        }
        if let pr = s.pendingRect {
            let r = mapper.viewRect(fromNormalized: pr).cgRect
            let radius = min(14, min(r.width, r.height) * 0.15)
            let shape = Path(roundedRect: r, cornerRadius: radius, style: .continuous)
            let dashPhase = s.reduceMotion ? 0 : CGFloat(t * 24)
            ctx.fill(shape, with: .color(Theme.cyan.opacity(0.06)))
            ctx.stroke(shape, with: .color(Color.white.opacity(0.8)),
                       style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [6, 6], dashPhase: dashPhase))
            drawCaption("Analyse…", at: CGPoint(x: r.midX, y: r.minY - 18), in: ctx, canvas: canvas)
        }
    }

    // MARK: Pincement

    /// Anneau qui se resserre au point de pincement (cyan : objet trouvé ; ambre : rien ici).
    private static func drawPinchFeedback(_ pinch: PinchFeedback, at p: CGPoint, animated: Bool,
                                          in ctx: GraphicsContext, time t: Double) {
        let color = pinch.found ? Theme.cyan : Theme.amber
        let age = t - pinch.date.timeIntervalSinceReferenceDate
        var radius: CGFloat = 14
        var opacity: Double = 0.9
        if animated {
            guard age >= -0.05, age < 0.9 else { return }
            let shrink = CGFloat(min(max(age / 0.4, 0), 1))
            radius = 40 - 28 * shrink
            opacity = age < 0.45 ? 1 : max(0, 1 - (age - 0.45) / 0.45)
        }
        let ring = Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
        ctx.stroke(ring, with: .color(color.opacity(opacity * 0.3)), lineWidth: 8)
        ctx.stroke(ring, with: .color(color.opacity(opacity)), lineWidth: 2.2)
    }

    // MARK: Outils

    /// Petite légende sur pastille sombre, gardée dans le canevas.
    private static func drawCaption(_ text: String, at point: CGPoint, in ctx: GraphicsContext, canvas: CGSize) {
        let resolved = ctx.resolve(Text(text).font(.hud(.caption, weight: .semibold)).foregroundColor(.white))
        let size = resolved.measure(in: CGSize(width: 240, height: 60))
        let w = ceil(size.width) + 18, h = ceil(size.height) + 8
        var origin = CGPoint(x: point.x - w / 2, y: point.y - h / 2)
        origin.x = min(max(origin.x, 8), max(8, canvas.width - w - 8))
        origin.y = min(max(origin.y, 8), max(8, canvas.height - h - 8))
        let rect = CGRect(origin: origin, size: CGSize(width: w, height: h))
        let shape = Path(roundedRect: rect, cornerRadius: h / 2, style: .continuous)
        ctx.fill(shape, with: .color(Color.black.opacity(0.55)))
        ctx.stroke(shape, with: .color(Color.white.opacity(0.18)), lineWidth: 0.75)
        ctx.draw(resolved, in: rect.insetBy(dx: 9, dy: 4))
    }

    /// Chemin fermé lissé par splines de Catmull-Rom (passe par tous les points).
    static func catmullRomClosedPath(_ pts: [CGPoint]) -> Path {
        var path = Path()
        let n = pts.count
        guard n >= 3 else { return path }
        path.move(to: pts[0])
        for i in 0..<n {
            let p0 = pts[(i - 1 + n) % n]
            let p1 = pts[i]
            let p2 = pts[(i + 1) % n]
            let p3 = pts[(i + 2) % n]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            path.addCurve(to: p2, control1: c1, control2: c2)
        }
        path.closeSubpath()
        return path
    }

    /// Part du canevas couverte par le rectangle (0…1).
    static func coverage(of r: CGRect, in canvas: CGSize) -> CGFloat {
        let bounds = CGRect(origin: .zero, size: canvas)
        let inter = r.intersection(bounds)
        if inter.isNull || inter.isEmpty { return 0 }
        let total = max(canvas.width * canvas.height, 1)
        return (inter.width * inter.height) / total
    }

    /// Tronque un texte à `limit` caractères (avec « … »).
    static func truncated(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let cut = text.prefix(limit).trimmingCharacters(in: .whitespaces)
        return cut + "…"
    }
}
