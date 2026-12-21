//
//  AssistantView.swift
//  Nexus Vision v0.5 — voix
//
//  Interface de l'assistant vocal : orbe en verre (toucher = écoute permanente, maintenir = parler), bulle de
//  conversation compacte, témoin « Micro · Nexus » de la barre d'état, réglages et feuille de consentement.
//

import SwiftUI
import NexusCore

// MARK: - Calque principal (orbe + bulle)

struct AssistantOverlay: View {
    @ObservedObject var assistant: AssistantService
    /// `.trailing` : orbe au bord droit, bulle à sa gauche ; `.top` : orbe en haut, bulle dessous.
    var alignment: Alignment = .trailing
    var compact = false

    var body: some View {
        content
            .padding(alignment == .top ? .top : .trailing, alignment == .top ? 6 : 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
            .animation(.spring(response: 0.35, dampingFraction: 0.86), value: assistant.phase)
            .animation(.spring(response: 0.35, dampingFraction: 0.86), value: assistant.exchange)
            .animation(.easeOut(duration: 0.2), value: assistant.liveRequest)
            .sheet(isPresented: $assistant.showsConsent) {
                AssistantConsentSheet(onAccept: { assistant.acceptConsent() },
                                      onDecline: { assistant.declineConsent() })
            }
    }

    @ViewBuilder
    private var content: some View {
        if alignment == .top {
            VStack(spacing: 8) {
                AssistantOrb(assistant: assistant, size: compact ? 46 : 54)
                AssistantBubble(assistant: assistant, maxWidth: compact ? 300 : 360)
            }
        } else {
            HStack(alignment: .center, spacing: 10) {
                AssistantBubble(assistant: assistant, maxWidth: compact ? 260 : 360)
                AssistantOrb(assistant: assistant, size: compact ? 46 : 54)
            }
        }
    }
}

// MARK: - Orbe

/// Toucher : écoute permanente (mot « Nexus ») ; maintenir : parler tant que le doigt reste posé.
struct AssistantOrb: View {
    @ObservedObject var assistant: AssistantService
    var size: CGFloat = 54
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pressStarted = false
    @State private var pushing = false
    @State private var holdTask: Task<Void, Never>?
    @State private var pulse = false

    var body: some View {
        ZStack {
            if assistant.isOn && !reduceMotion {
                Circle()
                    .stroke(color.opacity(pulse ? 0.0 : 0.55), lineWidth: 2)
                    .scaleEffect(pulse ? 1.35 : 1.0)
                    .frame(width: size, height: size)
                    .animation(.easeOut(duration: 1.4).repeatForever(autoreverses: false), value: pulse)
                    .onAppear { pulse = true }
                    .onDisappear { pulse = false }
            }
            if assistant.talkProgress > 0 && assistant.talkProgress < 1 {
                Circle()
                    .trim(from: 0, to: assistant.talkProgress)
                    .stroke(Theme.mint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: size + 6, height: size + 6)
            }
            Image(systemName: symbol)
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(assistant.isOn ? color : Theme.textDim)
                .symbolEffect(.variableColor.iterative, isActive: assistant.phase == .speaking && !reduceMotion)
                .frame(width: max(size, Theme.minTouch), height: max(size, Theme.minTouch))
                .contentShape(Circle())
                .nexusGlass(in: Circle(), tint: assistant.isOn ? color.opacity(0.28) : nil, interactive: true)
                .scaleEffect(pressStarted ? 0.94 : 1)
        }
        .gesture(pressGesture)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Touchez pour activer ou couper l'écoute. Maintenez pour parler.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { assistant.toggleListening() }
    }

    private var pressGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard !pressStarted else { return }
                pressStarted = true
                holdTask?.cancel()
                holdTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard !Task.isCancelled, pressStarted else { return }
                    pushing = true
                    assistant.startPushToTalk()
                }
            }
            .onEnded { _ in
                holdTask?.cancel()
                holdTask = nil
                pressStarted = false
                if pushing {
                    pushing = false
                    assistant.stopPushToTalk()
                } else {
                    assistant.toggleListening()
                }
            }
    }

    private var symbol: String {
        switch assistant.phase {
        case .off: return "waveform"
        case .starting: return "hourglass"
        case .listening: return "waveform"
        case .capturing: return "mic.fill"
        case .thinking: return "ellipsis"
        case .speaking: return "speaker.wave.2.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var color: Color {
        switch assistant.phase {
        case .off: return Theme.textDim
        case .starting: return Theme.cyan
        case .listening: return Theme.cyan
        case .capturing: return Theme.red
        case .thinking: return Theme.violet
        case .speaking: return Theme.mint
        case .failed: return Theme.amber
        }
    }

    private var accessibilityLabel: String {
        switch assistant.phase {
        case .off: return "Assistant vocal Nexus, éteint"
        case .starting: return "Assistant vocal Nexus, démarrage"
        case .listening: return "Assistant vocal Nexus, à l'écoute du mot Nexus"
        case .capturing: return "Assistant vocal Nexus, je vous écoute"
        case .thinking: return "Assistant vocal Nexus, réflexion"
        case .speaking: return "Assistant vocal Nexus, réponse en cours"
        case .failed(let message): return "Assistant vocal Nexus, erreur : \(message)"
        }
    }
}

// MARK: - Bulle

struct AssistantBubble: View {
    @ObservedObject var assistant: AssistantService
    var maxWidth: CGFloat = 360

    private var isVisible: Bool {
        assistant.isCapturing || assistant.exchange != nil || assistant.notice != nil
    }

    var body: some View {
        if isVisible {
            VStack(alignment: .leading, spacing: 6) {
                header
                if assistant.isCapturing {
                    Text(assistant.liveRequest.isEmpty ? "Je t'écoute…" : "« \(assistant.liveRequest) »")
                        .font(.hud(.subheadline, weight: .semibold))
                        .foregroundStyle(assistant.liveRequest.isEmpty ? Theme.textDim : Theme.text)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let exchange = assistant.exchange {
                    Text("« \(exchange.request) »")
                        .font(.hud(.footnote))
                        .foregroundStyle(Theme.textDim)
                        .lineLimit(2)
                    if !exchange.reply.isEmpty {
                        Text(exchange.reply)
                            .font(.hud(.subheadline))
                            .foregroundStyle(Theme.text)
                            .lineLimit(7)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if exchange.isStreaming || assistant.phase == .thinking {
                        Text("…")
                            .font(.hud(.subheadline, weight: .bold))
                            .foregroundStyle(Theme.violet)
                    }
                }
                if let notice = assistant.notice {
                    Text(notice)
                        .font(.hud(.caption))
                        .foregroundStyle(Theme.amber)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: maxWidth, alignment: .leading)
            .nexusGlass(in: RoundedRectangle(cornerRadius: Theme.smallRadius + 4, style: .continuous),
                        tint: Theme.cyan.opacity(0.12))
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
            .accessibilityElement(children: .combine)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: assistant.exchange?.isCommand == true ? "bolt.fill" : "sparkles")
                .font(.hud(.caption2, weight: .bold))
                .foregroundStyle(Theme.cyan)
            Text(title)
                .font(.hud(.caption, weight: .semibold))
                .foregroundStyle(Theme.textDim)
            Spacer(minLength: 8)
            if assistant.phase == .speaking {
                Button {
                    assistant.stopSpeaking()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.hud(.caption, weight: .bold))
                        .foregroundStyle(Theme.text)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Faire taire la réponse")
            } else if !assistant.isCapturing {
                Button {
                    assistant.dismissBubble()
                } label: {
                    Image(systemName: "xmark")
                        .font(.hud(.caption, weight: .bold))
                        .foregroundStyle(Theme.textDim)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Fermer la bulle")
            }
        }
    }

    private var title: String {
        switch assistant.phase {
        case .capturing(let manual): return manual ? "Nexus · parlez" : "Nexus · je t'écoute"
        case .thinking: return "Nexus · réflexion"
        case .speaking: return "Nexus · réponse"
        default: return "Nexus"
        }
    }
}

// MARK: - Témoin de la barre d'état

/// Témoin obligatoire tant que l'assistant a le micro ouvert.
struct AssistantMicIndicator: View {
    @ObservedObject var assistant: AssistantService

    var body: some View {
        if assistant.isOn {
            HStack(spacing: 6) {
                RecordingDot()
                Text(title)
                    .font(.hud(.caption, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(Capsule().fill(Theme.cyan.opacity(0.2)))
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Micro ouvert pour l'assistant vocal Nexus")
        }
    }

    private var title: String {
        switch assistant.phase {
        case .starting: return "Nexus · démarrage"
        case .capturing: return "Nexus · écoute"
        case .thinking: return "Nexus · réflexion"
        case .speaking: return "Nexus · parle"
        default: return "Micro · Nexus"
        }
    }
}

// MARK: - Consentement

struct AssistantConsentSheet: View {
    var onAccept: () -> Void
    var onDecline: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(Theme.cyan)
                    Text("Assistant vocal « Nexus »")
                        .font(.hud(.title3, weight: .semibold))
                        .foregroundStyle(Theme.text)
                }
                point("mic", "Tant que l'écoute est active, le micro reste ouvert pour repérer le mot « Nexus ». Dites « Nexus » puis votre demande, ou maintenez le bouton (ou pincez pouce et majeur) pour parler.")
                point("cpu", "Tout est transcrit et analysé sur l'appareil : rien n'est envoyé, rien n'est enregistré. Le texte reste en mémoire et s'efface quand l'app passe en arrière-plan.")
                point("record.circle", "Le témoin « Micro · Nexus » reste affiché tant que le micro est ouvert. Touchez le bouton pour arrêter. L'écoute ne fonctionne qu'app ouverte.")
                point("person.2.slash", "Les voix ne sont ni distinguées ni identifiées. Les personnes autour de vous peuvent être entendues : prévenez-les et coupez l'écoute si elles ne le souhaitent pas.")
                point("camera.viewfinder", "Pour répondre, l'assistant peut utiliser les objets repérés, le texte lu à votre demande, les sous-titres en cours et, si l'IA locale le permet, l'image de la caméra (désactivable dans les réglages).")
                point("exclamationmark.triangle", "Réponses indicatives : l'IA peut se tromper. Ce n'est ni un dispositif médical ni un système de sécurité.")
                VStack(spacing: 10) {
                    Button(action: onAccept) {
                        Text("Activer l'assistant vocal")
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

// MARK: - Réglages

struct AssistantSettingsSection: View {
    @ObservedObject var assistant: AssistantService
    /// La feuille de consentement est portée par l'écran principal : les réglages se ferment d'abord.
    var onNeedsConsent: () -> Void = {}

    var body: some View {
        Section {
            Toggle("Écoute permanente (« Nexus »)", isOn: Binding(
                get: { assistant.isOn },
                set: { on in
                    guard on != assistant.isOn else { return }
                    if on && !assistant.hasConsent {
                        // Réglages fermés d'abord, puis la feuille de consentement de l'écran principal.
                        onNeedsConsent()
                        let target = assistant
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            MainActor.assumeIsolated { target.toggleListening() }
                        }
                    } else {
                        assistant.toggleListening()
                    }
                }))
            Toggle("Écouter dès l'ouverture de l'app", isOn: $assistant.listenOnLaunch)
                .disabled(!assistant.hasConsent)
            Toggle("Réponses à voix haute", isOn: $assistant.speaksAnswers)
            Toggle("Joindre l'image de la caméra à l'IA", isOn: $assistant.sendsCameraImage)
            Toggle("Geste « parler » (pouce + majeur)", isOn: $assistant.talkGestureEnabled)
            if assistant.isOn {
                LabeledContent("Écoute", value: assistant.listensThroughCaptions
                               ? "via les sous-titres"
                               : "reconnaissance de l'assistant")
            }
            if case .failed(let message) = assistant.phase {
                Text(message)
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.amber)
            }
            if assistant.hasConsent {
                Button("Retirer mon accord", role: .destructive) {
                    assistant.revokeConsent()
                }
            }
        } header: {
            Text("Assistant vocal")
        } footer: {
            Text("Dites « Nexus » puis votre demande (« Nexus, lis le texte », « Nexus, c'est quoi ? », « Nexus, cherche la météo »), ou maintenez le bouton en forme d'onde. « Stop » ou « Nexus, stop » coupe la réponse. Les commandes simples sont exécutées sans IA ; les questions vont à l'IA locale. Tout reste sur l'appareil, rien n'est enregistré, les voix ne sont pas identifiées.")
        }
    }
}
