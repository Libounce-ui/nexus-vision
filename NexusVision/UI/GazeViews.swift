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

// MARK: - Superposition (point de regard, objet regardé)

struct GazeOverlayView: View {
    @ObservedObject var gaze: GazeService

    var body: some View {
        GeometryReader { geo in
            let mapper = AspectFillMapper(imageSize: gaze.imageSize,
                                          viewSize: NSize(width: Double(geo.size.width), height: Double(geo.size.height)))
            ZStack {
                if gaze.isActive, gaze.calibrationStep == nil, let box = gaze.fixationBox {
                    let r = mapper.viewRect(fromNormalized: box).cgRect
                    GazeFixationHighlight(progress: gaze.fixationProgress,
                                          armedHint: gaze.selectionMode == .lookAndConfirm && gaze.fixationProgress >= 1)
                        .frame(width: max(r.width, 24), height: max(r.height, 24))
                        .position(x: r.midX, y: r.midY)
                        .transition(.opacity)
                }
                if gaze.isActive, gaze.showGazePoint, gaze.calibrationStep == nil, let p = gaze.gazePoint {
                    let v = mapper.viewPoint(fromNormalized: p).cgPoint
                    GazeDot(confidence: gaze.confidence, fixating: gaze.isFixating)
                        .position(v)
                        .animation(.linear(duration: 0.05), value: v)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.easeOut(duration: 0.15), value: gaze.fixationTarget)
            .onAppear { gaze.viewportChanged(geo.size) }
            .onChange(of: geo.size) { _, newSize in gaze.viewportChanged(newSize) }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// Cercle flou discret ; plus net quand le regard est fixé, plus pâle quand la confiance baisse.
struct GazeDot: View {
    var confidence: Double
    var fixating: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(Theme.cyan.opacity(0.30))
                .frame(width: 46, height: 46)
                .blur(radius: fixating ? 5 : 9)
            Circle()
                .stroke(Color.white.opacity(0.55), lineWidth: 1)
                .frame(width: fixating ? 18 : 26, height: fixating ? 18 : 26)
            Circle()
                .fill(Color.white.opacity(0.85))
                .frame(width: 5, height: 5)
        }
        .opacity(0.35 + 0.65 * min(max(confidence, 0), 1))
        .animation(.easeOut(duration: 0.2), value: fixating)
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
                if gaze.calibrationStep == nil && gaze.sceneCorrection == nil {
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
        .accessibilityElement(children: .contain)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { pulse = true }
        }
    }

    private var detail: String {
        var parts = [gaze.state.frenchLabel, gaze.mode.frenchLabel]
        if gaze.state.hasGaze { parts.append("\(Int((gaze.confidence * 100).rounded())) %") }
        if gaze.mode == .scene { parts.append(gaze.depthStatus) }
        if let q = gaze.calibrationQuality { parts.append("calib. \(q.lowercased())") }
        else if gaze.needsCalibration { parts.append("non calibré") }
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

// MARK: - Calibration

/// Mode écran : fond assombri, une cible à la fois (5), à fixer ~1 s. Mode scène : consignes « fixez un objet réel »
/// puis « touchez-le à l'écran ». Couvre tout l'écran (même repère que l'aperçu) ; n'apparaît que pendant la calibration.
struct GazeCalibrationView: View {
    @ObservedObject var gaze: GazeService

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                if let step = gaze.calibrationStep {
                    Color.black.opacity(0.62)
                    GazeCalibrationTarget(progress: step.progress)
                        .position(x: step.target.x * w, y: step.target.y * h)
                        .id(step.index)
                        .transition(.scale.combined(with: .opacity))
                    screenPanel(step)
                        .frame(maxWidth: min(w - 32, 420))
                        .position(x: w / 2, y: step.target.y > 0.55 ? h * 0.32 : h * 0.68)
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
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: gaze.calibrationStep?.index)
        }
        .ignoresSafeArea()
        .allowsHitTesting(gaze.calibrationStep != nil || gaze.sceneCorrection != nil)
    }

    private func screenPanel(_ step: GazeCalibrationStep) -> some View {
        VStack(spacing: 10) {
            Text("Calibration du regard · \(step.index + 1)/\(step.count)")
                .font(.hud(.headline, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text("Fixez le point lumineux sans bouger la tête jusqu'à ce que l'anneau soit plein. Tenez l'appareil comme d'habitude.")
                .font(.hud(.subheadline))
                .foregroundStyle(Theme.textDim)
                .multilineTextAlignment(.center)
            Button("Annuler") { gaze.cancelCalibration() }
                .nexusGlassButton()
        }
        .padding(18)
        .nexusGlass(in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
    }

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

/// Cible de calibration : point central + anneau qui se remplit.
struct GazeCalibrationTarget: View {
    var progress: Double

    var body: some View {
        ZStack {
            Circle()
                .fill(Theme.cyan.opacity(0.18))
                .frame(width: 64, height: 64)
            Circle()
                .stroke(Color.white.opacity(0.25), lineWidth: 3)
                .frame(width: 44, height: 44)
            Circle()
                .trim(from: 0, to: min(max(progress, 0), 1))
                .stroke(Theme.cyan, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 44, height: 44)
            Circle()
                .fill(Color.white)
                .frame(width: 10, height: 10)
                .shadow(color: Theme.cyan, radius: 6)
        }
        .animation(.linear(duration: 0.1), value: progress)
        .accessibilityHidden(true)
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

            Button(gaze.mode == .screen ? "Calibrer (5 points)" : "Corriger sur 3 objets") { onCalibrate() }
                .disabled(!gaze.isActive)

            Button("Effacer la calibration", role: .destructive) { gaze.resetCalibration() }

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
        return "Caméra avant (votre visage) + caméra arrière en même temps, tout sur l'appareil, rien d'enregistré. « Écran » : vous regardez l'aperçu (calibrez 5 points). « Scène réelle » : vous regardez au-delà de l'appareil (préfiguration lunettes ; précision de quelques degrés, soit ~25 cm à 5 m)."
    }
}
