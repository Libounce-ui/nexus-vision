//
//  GazeViews.swift
//  Nexus Vision v0.4 — suivi du regard (expérimental)
//
//  • GazePreviewView      : aperçu caméra arrière de la session ARKit (remplace CameraPreviewView en mode Regard) ;
//  • GazeOverlayView      : point de regard discret (cercle flou) + objet regardé surligné avec anneau de temporisation ;
//  • GazeStatusBadge      : témoin « Suivi du regard actif » (obligatoire), état, qualité, calibrer, arrêter ;
//  • GazeCalibrationView  : 5 cibles à fixer (mode écran) ou correction guidée (mode scène) ;
//  • GazeConsentSheet     : consentement au premier lancement ;
//  • GazeToggleButton / GazeSettingsSection : bouton du dock et section des réglages.
//  Toutes les positions passent par AspectFillMapper (repère image normalisé ↔ points de la vue plein écran).
//

import SwiftUI
import ARKit
import SceneKit
import NexusCore

// MARK: - Aperçu ARKit

/// Image de la caméra arrière de la session ARKit, en aspect-fill (même convention que l'aperçu AVFoundation).
/// La session appartient à GazeService : la vue ne la lance ni ne l'arrête.
struct GazePreviewView: UIViewRepresentable {
    let session: ARSession

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = session
        view.scene = SCNScene()
        view.automaticallyUpdatesLighting = false
        view.rendersCameraGrain = false
        view.rendersMotionBlur = false
        view.preferredFramesPerSecond = 30
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {
        if uiView.session !== session {
            uiView.session = session
        }
    }
}

// MARK: - Superposition (point de regard, cercle d'incertitude, objet regardé)

struct GazeOverlayView: View {
    @ObservedObject var gaze: GazeService

    var body: some View {
        GeometryReader { geo in
            let mapper = AspectFillMapper(imageSize: gaze.imageSize,
                                          viewSize: NSize(width: Double(geo.size.width), height: Double(geo.size.height)))
            ZStack {
                if gaze.isActive, gaze.calibrationUI == nil, let box = gaze.fixationBox {
                    let r = mapper.viewRect(fromNormalized: box).cgRect
                    GazeFixationHighlight(progress: gaze.fixationProgress,
                                          armedHint: gaze.selectionMode == .lookAndConfirm && gaze.fixationProgress >= 1)
                        .frame(width: max(r.width, 24), height: max(r.height, 24))
                        .position(x: r.midX, y: r.midY)
                        .transition(.opacity)
                }
                if gaze.isActive, gaze.showGazePoint, gaze.calibrationUI == nil, let p = gaze.gazePoint {
                    let v = mapper.viewPoint(fromNormalized: p).cgPoint
                    // v0.5 regard : cercle d'incertitude (~2 chances sur 3 que le regard soit dedans).
                    if gaze.uncertaintyRadius >= 8 {
                        GazeUncertaintyRing(radius: gaze.uncertaintyRadius, fixating: gaze.isFixating)
                            .position(v)
                    }
                    // Pas d'animation ajoutée : le point suit l'œil sans retard supplémentaire.
                    GazeDot(confidence: gaze.confidence, fixating: gaze.isFixating)
                        .position(v)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.easeOut(duration: 0.15), value: gaze.fixationTarget)
            .onAppear { gaze.viewportChanged(geo.size, origin: geo.frame(in: .global).origin) }
            .onChange(of: geo.size) { _, newSize in
                gaze.viewportChanged(newSize, origin: geo.frame(in: .global).origin)
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// Point de regard discret ; plus net quand le regard est fixé, plus pâle quand la confiance baisse.
struct GazeDot: View {
    var confidence: Double
    var fixating: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(Theme.cyan.opacity(0.30))
                .frame(width: 30, height: 30)
                .blur(radius: fixating ? 4 : 7)
            Circle()
                .stroke(Color.white.opacity(0.6), lineWidth: 1)
                .frame(width: fixating ? 14 : 20, height: fixating ? 14 : 20)
            Circle()
                .fill(Color.white.opacity(0.9))
                .frame(width: 5, height: 5)
        }
        .opacity(0.35 + 0.65 * min(max(confidence, 0), 1))
        .animation(.easeOut(duration: 0.2), value: fixating)
    }
}

/// v0.5 regard — cercle d'incertitude : rayon = 1,5 σ (précision mesurée + tremblement courant).
struct GazeUncertaintyRing: View {
    var radius: Double
    var fixating: Bool

    var body: some View {
        Circle()
            .strokeBorder(Theme.cyan.opacity(fixating ? 0.45 : 0.28),
                          style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            .background(Circle().fill(Theme.cyan.opacity(0.05)))
            .frame(width: CGFloat(radius * 2), height: CGFloat(radius * 2))
            .animation(.easeOut(duration: 0.25), value: radius)
    }
}

/// Cadre de l'objet regardé ; l'anneau se remplit pendant la temporisation.
struct GazeFixationHighlight: View {
    var progress: Double
    var armedHint: Bool

    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.violet.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .trim(from: 0, to: min(max(progress, 0), 1))
                .stroke(AngularGradient(gradient: Theme.selectionGradient, center: .center),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
            if armedHint {
                Label("Pincez ou clignez longuement", systemImage: "hand.pinch")
                    .font(.hud(.caption2, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .nexusGlass(tint: Theme.violet.opacity(0.3))
                    .fixedSize()
                    .offset(y: -30)
            }
        }
        .animation(.linear(duration: 0.1), value: progress)
    }
}

// MARK: - Témoin et état

/// Témoin visible tant que le suivi du regard est actif (exigence vie privée), avec état et commandes.
struct GazeStatusBadge: View {
    @ObservedObject var gaze: GazeService
    var onStop: () -> Void
    var onCalibrate: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "eye.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.violet)
                    .opacity(pulse ? 0.55 : 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Suivi du regard actif")
                        .font(.hud(.caption, weight: .semibold))
                        .foregroundStyle(Theme.text)
                    Text(detail)
                        .font(.hud(.caption2))
                        .foregroundStyle(stateColor)
                        .lineLimit(1)
                }
                if gaze.calibrationUI == nil && gaze.sceneCorrection == nil {
                    Button(action: onCalibrate) {
                        Text(gaze.needsCalibration ? "Calibrer" : "Recalibrer")
                            .font(.hud(.caption, weight: .semibold))
                            .foregroundStyle(gaze.needsCalibration ? Theme.amber : Theme.text)
                            .padding(.horizontal, 10)
                            .frame(minHeight: Theme.minTouch)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle())
                    .accessibilityLabel(gaze.needsCalibration ? "Calibrer le regard" : "Recalibrer le regard")
                }
                Button(action: onStop) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.text)
                        .frame(width: Theme.minTouch, height: Theme.minTouch)
                        .contentShape(Circle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel("Arrêter le suivi du regard")
            }
            .padding(.leading, 14)
            .padding(.trailing, 2)
            .nexusGlass(tint: Theme.violet.opacity(0.28))

            // v0.5 regard : badge discret quand on sort de la bonne position.
            if let issue = gaze.placementIssue, gaze.calibrationUI == nil {
                Label(placementText(issue), systemImage: issue.symbolName)
                    .font(.hud(.caption2, weight: .semibold))
                    .foregroundStyle(Theme.amber)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .nexusGlass(tint: Theme.amber.opacity(0.18))
                    .transition(.opacity)
                    .accessibilityLabel(issue.frenchHint)
            }

            if let message = gaze.errorMessage ?? gaze.notice {
                Text(message)
                    .font(.hud(.caption))
                    .foregroundStyle(gaze.errorMessage != nil ? Theme.amber : Theme.text)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .nexusGlass(in: RoundedRectangle(cornerRadius: Theme.smallRadius, style: .continuous))
                    .frame(maxWidth: 420)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: gaze.notice)
        .animation(.easeOut(duration: 0.25), value: gaze.placementIssue)
        .accessibilityElement(children: .contain)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { pulse = true }
        }
    }

    private func placementText(_ issue: GazePlacementIssue) -> String {
        if let d = gaze.currentDistance, issue == .tooClose || issue == .tooFar {
            return "\(issue.frenchHint) (\(Int((d * 100).rounded())) cm)"
        }
        return issue.frenchHint
    }

    private var detail: String {
        var parts = [gaze.state.frenchLabel, gaze.mode.frenchLabel]
        if gaze.state.hasGaze { parts.append("\(Int((gaze.confidence * 100).rounded())) %") }
        if gaze.mode == .scene { parts.append(gaze.depthStatus) }
        if let q = gaze.calibrationQuality {
            if let a = gaze.accuracyDegrees, gaze.mode == .screen {
                parts.append("calib. \(q.lowercased()) \(GazeFormat.degrees(a))")
            } else {
                parts.append("calib. \(q.lowercased())")
            }
        } else if gaze.needsCalibration {
            parts.append("non calibré")
        }
        return parts.joined(separator: " · ")
    }

    private var stateColor: Color {
        switch gaze.state {
        case .tracking: return gaze.confidence >= 0.5 ? Theme.mint : Theme.textDim
        case .limited, .eyesClosed, .starting: return Theme.textDim
        case .noFace, .unsupported: return Theme.amber
        case .off: return Theme.textFaint
        }
    }
}

extension GazePlacementIssue {
    /// Symbole SF du badge.
    var symbolName: String {
        switch self {
        case .noFace: return "faceid"
        case .tooClose: return "arrow.down.left.and.arrow.up.right"
        case .tooFar: return "arrow.up.right.and.arrow.down.left"
        case .offCenter: return "scope"
        case .headTurned: return "arrow.left.and.right"
        case .headTilted: return "rotate.right"
        case .lowLight: return "lightbulb"
        }
    }
}

/// Mise en forme française des mesures.
enum GazeFormat {
    static func number(_ x: Double, digits: Int = 1) -> String {
        String(format: "%.\(digits)f", x).replacingOccurrences(of: ".", with: ",")
    }

    static func degrees(_ x: Double) -> String { "\(number(x))°" }

    static func centimeters(_ meters: Double) -> String { "\(Int((meters * 100).rounded())) cm" }
}

// MARK: - Calibration

/// v0.5 regard — calibration guidée plein écran : placement (distance, centrage, tête, lumière), 9 ou 13 cibles
/// avec détection de fixation, vérification sur 5 autres cibles, résultat (précision mesurée, points à refaire).
/// Mode scène : correction guidée v0.4 (« fixez un objet réel », puis « touchez-le »).
struct GazeCalibrationView: View {
    @ObservedObject var gaze: GazeService

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                if let ui = gaze.calibrationUI {
                    Color.black.opacity(ui.stage == .placement ? 0.55 : 0.74)
                        .contentShape(Rectangle())
                    switch ui.stage {
                    case .placement:
                        GazePlacementPanel(gaze: gaze, ui: ui)
                            .frame(maxWidth: min(w - 32, 460))
                            .position(x: w / 2, y: h / 2)
                    case .calibrating, .validating:
                        if let target = ui.target {
                            GazeCalibrationTarget(progress: ui.progress, fixating: ui.fixating,
                                                  tint: ui.stage == .validating ? Theme.mint : Theme.cyan)
                                .position(x: target.x * w, y: target.y * h)
                                .id("\(ui.stage == .validating ? "v" : "c")\(ui.index)")
                                .transition(.scale.combined(with: .opacity))
                            collectPanel(ui)
                                .frame(maxWidth: min(w - 32, 380))
                                .position(x: w / 2, y: target.y > 0.5 ? h * 0.27 : h * 0.73)
                        }
                    case .review:
                        if let review = ui.review {
                            reviewMarkers(review, w: w, h: h)
                            reviewPanel(review)
                                .frame(maxWidth: min(w - 32, 460))
                                .position(x: w / 2, y: h / 2)
                        }
                    case .failed:
                        failedPanel(ui)
                            .frame(maxWidth: min(w - 32, 420))
                            .position(x: w / 2, y: h / 2)
                    }
                } else if let sc = gaze.sceneCorrection {
                    if sc.phase == .touch {
                        // Capte le toucher n'importe où : c'est l'objet que l'utilisateur fixait.
                        Color.black.opacity(0.001)
                            .contentShape(Rectangle())
                            .onTapGesture(coordinateSpace: .local) { location in
                                gaze.registerSceneTouch(viewPoint: location)
                            }
                    }
                    scenePanel(sc)
                        .frame(maxWidth: min(w - 32, 440))
                        .position(x: w / 2, y: h * 0.2)
                }
            }
            .frame(width: w, height: h)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: gaze.calibrationUI?.index)
            .animation(.easeInOut(duration: 0.25), value: gaze.calibrationUI?.stage)
            .onAppear { gaze.calibrationViewportChanged(geo.frame(in: .global)) }
            .onChange(of: geo.size) { _, _ in gaze.calibrationViewportChanged(geo.frame(in: .global)) }
        }
        .ignoresSafeArea()
        .allowsHitTesting(gaze.calibrationUI != nil || gaze.sceneCorrection != nil)
    }

    // MARK: Cibles

    private func collectPanel(_ ui: GazeCalibrationUI) -> some View {
        let validating = ui.stage == .validating
        return VStack(spacing: 8) {
            Text(validating ? "Vérification · \(ui.index + 1)/\(ui.count)"
                            : (ui.redoing ? "Point à refaire" : "Calibration · \(ui.index + 1)/\(ui.count)"))
                .font(.hud(.subheadline, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text(ui.fixating ? "Regard stable : continuez à fixer…"
                             : "Fixez le point. L'anneau se remplit dès que votre regard est stable.")
                .font(.hud(.caption))
                .foregroundStyle(ui.fixating ? Theme.mint : Theme.textDim)
                .multilineTextAlignment(.center)
            if let issue = ui.placement.issues.first {
                Label(issue.frenchHint, systemImage: issue.symbolName)
                    .font(.hud(.caption2, weight: .semibold))
                    .foregroundStyle(Theme.amber)
            }
            HStack(spacing: 10) {
                Button("Annuler") { gaze.cancelCalibration() }
                    .nexusGlassButton()
                if validating {
                    Button("Passer") { gaze.skipValidation() }
                        .nexusGlassButton()
                        .accessibilityLabel("Passer la vérification")
                }
            }
        }
        .padding(14)
        .nexusGlass(in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .opacity(0.9)
    }

    // MARK: Résultat

    @ViewBuilder
    private func reviewMarkers(_ review: GazeCalibrationReview, w: CGFloat, h: CGFloat) -> some View {
        // Vérification : cible (anneau blanc) → point estimé (cyan), avec l'erreur.
        ForEach(review.validation) { m in
            let target = CGPoint(x: m.target.x * w, y: m.target.y * h)
            if let e = m.estimate {
                let est = CGPoint(x: e.x * w, y: e.y * h)
                Path { path in
                    path.move(to: target)
                    path.addLine(to: est)
                }
                .stroke(Theme.cyan.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                Circle()
                    .fill(Theme.cyan)
                    .frame(width: 9, height: 9)
                    .position(est)
            }
            Circle()
                .stroke(Color.white.opacity(0.8), lineWidth: 1.5)
                .frame(width: 18, height: 18)
                .position(target)
            Text(m.errorDeg.map { GazeFormat.degrees($0) } ?? "—")
                .font(.hud(.caption2, weight: .semibold).monospacedDigit())
                .foregroundStyle(Theme.text)
                .position(x: target.x, y: target.y + 20)
        }
        // Calibration : pastilles touchables pour refaire un point.
        ForEach(review.calibration) { m in
            Button {
                gaze.redoCalibrationPoint(m.id)
            } label: {
                ZStack {
                    Circle()
                        .fill(markerColor(m).opacity(m.missing ? 0.15 : 0.85))
                        .frame(width: 16, height: 16)
                    Circle()
                        .stroke(markerColor(m), lineWidth: 1.5)
                        .frame(width: 22, height: 22)
                }
                .frame(width: Theme.minTouch, height: Theme.minTouch)
                .contentShape(Circle())
            }
            .buttonStyle(PressScaleStyle())
            .position(x: m.target.x * w, y: m.target.y * h)
            .accessibilityLabel(m.missing ? "Point \(m.id + 1) manquant, toucher pour le refaire"
                                          : "Point \(m.id + 1), erreur \(m.errorDeg.map { GazeFormat.degrees($0) } ?? "inconnue"), toucher pour le refaire")
        }
    }

    private func markerColor(_ m: GazeCalibrationReview.Marker) -> Color {
        guard !m.missing, let e = m.errorDeg else { return Theme.red }
        if e < 1.5 { return Theme.mint }
        if e < 3 { return Theme.amber }
        return Theme.red
    }

    private func reviewPanel(_ r: GazeCalibrationReview) -> some View {
        VStack(spacing: 10) {
            Text("Précision du regard · \(r.quality)")
                .font(.hud(.headline, weight: .semibold))
                .foregroundStyle(Theme.text)
            if let mean = r.meanDeg {
                Text("Mesurée sur 5 points de vérification : \(GazeFormat.degrees(mean))"
                     + (r.meanErrorCm.map { " ≈ \(GazeFormat.number($0)) cm" } ?? "")
                     + " à \(GazeFormat.centimeters(r.distance))")
                    .font(.hud(.subheadline))
                    .foregroundStyle(Theme.text)
                    .multilineTextAlignment(.center)
                if let p95 = r.p95Deg {
                    Text("Pire point ≈ \(GazeFormat.degrees(p95))"
                         + (r.cvDeg.map { " · validation croisée \(GazeFormat.degrees($0))" } ?? ""))
                        .font(.hud(.caption))
                        .foregroundStyle(Theme.textDim)
                }
            } else {
                Text("Vérification passée : précision seulement estimée"
                     + (r.cvDeg.map { " (\(GazeFormat.degrees($0)), validation croisée)" } ?? "") + ".")
                    .font(.hud(.subheadline))
                    .foregroundStyle(Theme.textDim)
                    .multilineTextAlignment(.center)
            }
            Text("Touchez une pastille pour refaire ce point (rouge : manquant ou mauvais).")
                .font(.hud(.caption))
                .foregroundStyle(Theme.textDim)
                .multilineTextAlignment(.center)
            VStack(spacing: 8) {
                Button {
                    gaze.saveCalibration()
                } label: {
                    Text("Enregistrer").frame(maxWidth: .infinity)
                }
                .nexusProminentButton(tint: Theme.cyan)
                .disabled(!r.canSave)
                HStack(spacing: 8) {
                    Button("Revérifier") { gaze.restartValidation() }
                        .nexusGlassButton()
                    Button("Tout refaire") { gaze.restartCalibration() }
                        .nexusGlassButton()
                    Button("Annuler") { gaze.cancelCalibration() }
                        .nexusGlassButton()
                }
            }
        }
        .padding(18)
        .nexusGlass(in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
    }

    private func failedPanel(_ ui: GazeCalibrationUI) -> some View {
        VStack(spacing: 10) {
            Text("Calibration incomplète")
                .font(.hud(.headline, weight: .semibold))
                .foregroundStyle(Theme.amber)
            Text(ui.failureReason ?? "Pas assez de points acquis.")
                .font(.hud(.subheadline))
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
            VStack(spacing: 8) {
                Button {
                    gaze.resumeMissingCalibrationPoints()
                } label: {
                    Text("Reprendre les points manquants").frame(maxWidth: .infinity)
                }
                .nexusProminentButton(tint: Theme.cyan)
                HStack(spacing: 8) {
                    Button("Tout refaire") { gaze.restartCalibration() }
                        .nexusGlassButton()
                    Button("Annuler") { gaze.cancelCalibration() }
                        .nexusGlassButton()
                }
            }
        }
        .padding(18)
        .nexusGlass(in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
    }

    // MARK: Correction scène (v0.4)

    private func scenePanel(_ sc: GazeSceneCorrectionStep) -> some View {
        VStack(spacing: 10) {
            Text("Correction du regard · \(sc.round)/\(sc.rounds)")
                .font(.hud(.headline, weight: .semibold))
                .foregroundStyle(Theme.text)
            switch sc.phase {
            case .look(let remaining):
                Text("Regardez un petit objet net AU-DELÀ de l'appareil (pas l'écran) et gardez-le fixé.")
                    .font(.hud(.subheadline))
                    .foregroundStyle(Theme.textDim)
                    .multilineTextAlignment(.center)
                Text(String(format: "%.1f s", remaining))
                    .font(.hud(.title3, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Theme.cyan)
            case .touch:
                Text("Touchez maintenant cet objet sur l'écran.")
                    .font(.hud(.subheadline, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 10) {
                Button("Annuler") { gaze.cancelCalibration() }
                    .nexusGlassButton()
                if sc.pairs >= 1 {
                    Button("Terminer") { gaze.finishSceneCorrection() }
                        .nexusProminentButton(tint: Theme.cyan)
                }
            }
        }
        .padding(18)
        .nexusGlass(in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
    }
}

/// v0.5 regard — placement guidé : distance en direct (zone idéale), centrage, tête droite, lumière.
struct GazePlacementPanel: View {
    @ObservedObject var gaze: GazeService
    var ui: GazeCalibrationUI

    private var ranges: GazePlacementRanges {
        UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone
    }

    var body: some View {
        let p = ui.placement
        VStack(alignment: .leading, spacing: 12) {
            Text("Avant de calibrer")
                .font(.hud(.headline, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text(UIDevice.current.userInterfaceIdiom == .pad
                 ? "Tenez l'iPad comme pendant l'usage, de préférence en paysage caméra avant en haut, à hauteur des yeux."
                 : "Tenez l'iPhone comme pendant l'usage, à hauteur des yeux.")
                .font(.hud(.caption))
                .foregroundStyle(Theme.textDim)
                .fixedSize(horizontal: false, vertical: true)

            distanceGauge(p.distance)

            HStack(alignment: .top, spacing: 14) {
                centeringMap(p)
                VStack(alignment: .leading, spacing: 6) {
                    check("Distance", ok: p.distance != nil && !p.issues.contains(.tooClose) && !p.issues.contains(.tooFar),
                          detail: p.distance.map { GazeFormat.centimeters($0) + (p.distanceIsIdeal ? " · idéal" : "") } ?? "—")
                    check("Visage centré", ok: p.offset != nil && !p.issues.contains(.offCenter), detail: nil)
                    check("Face à l'écran", ok: p.headAngleDeg != nil && !p.issues.contains(.headTurned),
                          detail: p.headAngleDeg.map { "\(Int($0))°" })
                    check("Tête droite", ok: p.headRollDeg != nil && !p.issues.contains(.headTilted),
                          detail: p.headRollDeg.map { "\(Int(abs($0)))°" })
                    check("Lumière", ok: !p.issues.contains(.lowLight), detail: nil)
                }
            }

            Text(p.primaryHint ?? "Parfait : gardez cette position pendant la calibration (≈ 20 s).")
                .font(.hud(.subheadline, weight: .semibold))
                .foregroundStyle(p.isAcceptable ? Theme.mint : Theme.amber)
                .fixedSize(horizontal: false, vertical: true)
            Text("Lunettes : calibrez avec celles que vous portez pendant l'usage. Seuls des coefficients sont gardés, jamais d'image ni de mesure du visage.")
                .font(.hud(.caption2))
                .foregroundStyle(Theme.textFaint)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                Button {
                    gaze.beginCalibrationTargets()
                } label: {
                    Text(ui.placementProgress >= 1 ? "Commencer (\(gaze.calibrationPointCount) points)"
                                                   : "Placement en cours…")
                        .frame(maxWidth: .infinity)
                }
                .nexusProminentButton(tint: Theme.cyan)
                .disabled(ui.placementProgress < 1)
                HStack(spacing: 8) {
                    if !p.issues.contains(.noFace) && ui.placementProgress < 1 {
                        Button("Commencer quand même") { gaze.beginCalibrationTargets() }
                            .nexusGlassButton()
                    }
                    Button("Annuler") { gaze.cancelCalibration() }
                        .nexusGlassButton()
                }
            }
        }
        .padding(18)
        .nexusGlass(in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .animation(.easeOut(duration: 0.15), value: ui.placement)
    }

    /// Jauge 15–70 cm : zone acceptable (ambre), zone idéale (menthe), repère de la distance mesurée.
    private func distanceGauge(_ distance: Double?) -> some View {
        let lo = 0.15, hi = 0.70
        func x(_ d: Double, _ width: CGFloat) -> CGFloat { CGFloat((min(max(d, lo), hi) - lo) / (hi - lo)) * width }
        return VStack(alignment: .leading, spacing: 4) {
            GeometryReader { g in
                let wd = g.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.10))
                    Capsule().fill(Theme.amber.opacity(0.30))
                        .frame(width: x(ranges.acceptMax, wd) - x(ranges.acceptMin, wd))
                        .offset(x: x(ranges.acceptMin, wd))
                    Capsule().fill(Theme.mint.opacity(0.55))
                        .frame(width: x(ranges.idealMax, wd) - x(ranges.idealMin, wd))
                        .offset(x: x(ranges.idealMin, wd))
                    if let d = distance {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 14, height: 14)
                            .shadow(color: .black.opacity(0.4), radius: 2)
                            .offset(x: x(d, wd) - 7)
                    }
                }
            }
            .frame(height: 14)
            HStack {
                Text("Trop près").font(.hud(.caption2)).foregroundStyle(Theme.textFaint)
                Spacer()
                Text("Idéal \(Int(ranges.idealMin * 100))–\(Int(ranges.idealMax * 100)) cm")
                    .font(.hud(.caption2, weight: .semibold)).foregroundStyle(Theme.mint)
                Spacer()
                Text("Trop loin").font(.hud(.caption2)).foregroundStyle(Theme.textFaint)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Distance du visage")
        .accessibilityValue(distance.map { GazeFormat.centimeters($0) } ?? "visage non détecté")
    }

    /// Écran schématisé : le point = milieu des yeux face à l'écran ; le cercle = zone centrée.
    private func centeringMap(_ p: GazePlacement) -> some View {
        let w: CGFloat = 96, h: CGFloat = 68
        let maxOff = CGFloat(ranges.maxOffCenter)
        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.white.opacity(0.35), lineWidth: 1)
            Ellipse()
                .stroke(Theme.mint.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .frame(width: w * maxOff * 2, height: h * maxOff * 2)
            if let o = p.offset {
                Circle()
                    .fill(p.issues.contains(.offCenter) ? Theme.amber : Theme.mint)
                    .frame(width: 10, height: 10)
                    .offset(x: CGFloat(min(max(o.x, -0.5), 0.5)) * w, y: CGFloat(min(max(o.y, -0.5), 0.5)) * h)
            }
        }
        .frame(width: w, height: h)
        .accessibilityHidden(true)
    }

    private func check(_ title: String, ok: Bool, detail: String?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ok ? Theme.mint : Theme.amber)
            Text(title)
                .font(.hud(.caption))
                .foregroundStyle(Theme.text)
            if let detail = detail {
                Text(detail)
                    .font(.hud(.caption).monospacedDigit())
                    .foregroundStyle(Theme.textDim)
            }
        }
    }
}

/// Cible de calibration : point central + anneau qui se remplit (seulement quand le regard est stable).
struct GazeCalibrationTarget: View {
    var progress: Double
    var fixating: Bool = true
    var tint: Color = Theme.cyan

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathe = false

    var body: some View {
        ZStack {
            Circle()
                .fill(tint.opacity(fixating ? 0.22 : 0.12))
                .frame(width: 64, height: 64)
                .scaleEffect(breathe && !fixating ? 1.15 : 1)
            Circle()
                .stroke(Color.white.opacity(0.25), lineWidth: 3)
                .frame(width: 44, height: 44)
            Circle()
                .trim(from: 0, to: min(max(progress, 0), 1))
                .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 44, height: 44)
            Circle()
                .fill(Color.white)
                .frame(width: 8, height: 8)
                .shadow(color: tint, radius: 6)
        }
        .animation(.linear(duration: 0.1), value: progress)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { breathe = true }
        }
    }
}

// MARK: - Consentement

struct GazeConsentSheet: View {
    var onAccept: () -> Void
    var onDecline: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    Image(systemName: "eye")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(Theme.violet)
                    Text("Suivi du regard (expérimental)")
                        .font(.hud(.title3, weight: .semibold))
                        .foregroundStyle(Theme.text)
                }
                point("faceid", "La caméra avant (TrueDepth / Face ID) observe VOTRE visage uniquement pour estimer où vous regardez, pendant que la caméra arrière filme la scène.")
                point("lock.shield", "Tout est calculé sur l'appareil. Aucune image de votre visage ni de la scène n'est enregistrée ou envoyée.")
                point("slider.horizontal.3", "Seuls quelques nombres de calibration sont mémorisés ; vous pouvez les effacer dans les réglages.")
                point("record.circle", "Le témoin « Suivi du regard actif » reste affiché tant que c'est actif ; touchez ✕ pour arrêter. Tout s'arrête quand l'app passe en arrière-plan.")
                point("person.2.slash", "Les visages des autres personnes ne sont pas analysés.")
                point("scope", "Précision limitée (quelques degrés) : c'est une aide expérimentale, pas un dispositif médical ni de sécurité.")
                VStack(spacing: 10) {
                    Button(action: onAccept) {
                        Text("Activer le suivi du regard")
                            .frame(maxWidth: .infinity)
                    }
                    .nexusProminentButton(tint: Theme.cyan)
                    Button(action: onDecline) {
                        Text("Pas maintenant")
                            .frame(maxWidth: .infinity)
                    }
                    .nexusGlassButton()
                }
                .padding(.top, 6)
            }
            .padding(24)
        }
        .nexusSheetBackground()
        .presentationDetents([.large])
    }

    private func point(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.cyan)
                .frame(width: 24)
            Text(text)
                .font(.hud(.subheadline))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Bouton du dock

struct GazeToggleButton: View {
    @ObservedObject var gaze: GazeService
    var size: CGFloat = 50
    var action: () -> Void

    var body: some View {
        GlassIconButton(systemName: gaze.isActive ? "eye.fill" : "eye",
                        label: gaze.isActive ? "Arrêter le suivi du regard" : "Activer le suivi du regard",
                        tint: gaze.isActive ? Theme.violet.opacity(0.35) : nil,
                        iconColor: gaze.isActive ? Theme.violet : Theme.text,
                        size: size,
                        action: action)
    }
}

// MARK: - Réglages

/// Section « Suivi du regard (expérimental) » des réglages.
struct GazeSettingsSection: View {
    @ObservedObject var gaze: GazeService
    /// Active / désactive le mode Regard (AppModel bascule la caméra).
    var onToggle: () -> Void
    /// Ferme les réglages puis lance la calibration.
    var onCalibrate: () -> Void
    /// Retire l'autorisation (AppModel arrête le mode Regard et relance la caméra).
    var onRevoke: () -> Void

    var body: some View {
        Section {
            Toggle("Suivi du regard (expérimental)",
                   isOn: Binding(get: { gaze.isActive }, set: { newValue in
                       if newValue != gaze.isActive { onToggle() }
                   }))
                .disabled(!GazeService.isSupported)

            Picker("Je regarde", selection: $gaze.mode) {
                ForEach(GazeTargetMode.allCases, id: \.self) { m in
                    Text(m.frenchLabel).tag(m)
                }
            }
            .pickerStyle(.segmented)

            Picker("Sélection", selection: $gaze.selectionMode) {
                ForEach(GazeSelectionMode.allCases, id: \.self) { m in
                    Text(m.frenchLabel).tag(m)
                }
            }

            Toggle("Afficher le point de regard", isOn: $gaze.showGazePoint)

            // v0.5 regard : calibration 9 / 13 points + vérification, précision mesurée, affinage pendant l'usage.
            Picker("Points de calibration", selection: $gaze.calibrationPointCount) {
                Text("9 (≈ 20 s)").tag(9)
                Text("13 (plus précis)").tag(13)
            }

            if let accuracy = gaze.accuracyText {
                LabeledContent("Précision (\(gaze.calibrationQuality ?? "—"))", value: accuracy)
            } else {
                LabeledContent("Précision", value: "non calibré pour cette orientation")
            }

            Toggle("Affiner pendant l'usage", isOn: $gaze.implicitRefinementEnabled)

            if gaze.mode == .screen || gaze.accuracyDegrees == nil {
                Button("Calibrer (\(gaze.calibrationPointCount) points)") { onCalibrate() }
                    .disabled(!gaze.isActive)
            } else {
                Button("Corriger sur 3 objets") { onCalibrate() }
                    .disabled(!gaze.isActive)
                Button("Recalibrer l'écran (\(gaze.calibrationPointCount) points)") {
                    gaze.forceScreenCalibrationOnce = true
                    onCalibrate()
                }
                .disabled(!gaze.isActive)
            }

            Button("Effacer les calibrations", role: .destructive) { gaze.resetCalibration() }

            if gaze.hasConsent {
                Button("Retirer l'autorisation", role: .destructive) { onRevoke() }
            }
        } header: {
            Text("Suivi du regard")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        if !GazeService.isSupported {
            return "Non compatible : il faut une caméra TrueDepth (Face ID) capable de fonctionner avec la caméra arrière."
        }
        return "Caméra avant (votre visage) + caméra arrière en même temps, tout sur l'appareil. Seuls des coefficients de calibration sont gardés (une par orientation, effaçables), jamais d'image ni de mesure du visage. « Écran » : vous regardez l'aperçu ; tenez-vous à 30–45 cm (iPad) ou 25–40 cm (iPhone). « Affiner pendant l'usage » : chaque objet touché ou pincé corrige un peu la calibration (en mémoire, borné). « Scène réelle » : vous regardez au-delà de l'appareil (préfiguration lunettes ; précision de quelques degrés, soit ~25 cm à 5 m)."
    }
}
