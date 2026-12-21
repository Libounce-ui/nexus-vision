//
//  SettingsView.swift
//  Nexus Vision v0.3
//
//  Réglages en liste groupée, en-tête en verre (état de la reconnaissance et du mode).
//  Sections : Reconnaissance, Objets appris (supprimables, avec confirmation), Analyse, Mains,
//  Assistant, Sous-titres (v0.4), Affichage et performance, Caméra, Suivi du regard (v0.4), Photo, Diagnostic,
//  Simulation, Vie privée, À propos.
//  Seuls ces réglages, le consentement et les objets appris (vecteurs uniquement) restent sur l'appareil.
//

import SwiftUI
import NexusCore

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var confirmCapture = false
    @State private var confirmDelete = false
    @State private var confirmForgetAll = false
    @State private var pendingForget: TaughtObjectSummary?

    var body: some View {
        NavigationStack {
            Form {
                headerSection
                recognitionSection
                taughtSection
                analysisSection
                handsSection
                assistantSection
                LocalModelSettingsSection()   // v0.5 ia-locale
                CaptionsSettingsSection(service: model.captions)
                // v0.5 système : « Affichage et performance » et « Diagnostic » ont rejoint l'espace Développeur
                // (lien dans cette section) ; displaySection / diagnosticSection restent définies ci-dessous.
                SystemSettingsSection(onCloseSettings: { dismiss() })
                // v0.5 voix — assistant vocal et correction Whisper des sous-titres.
                AssistantSettingsSection(assistant: model.voiceAssistant, onNeedsConsent: { dismiss() })
                SpeechModelSettingsSection(manager: SpeechModelManager.shared)
                cameraSection
                GazeSettingsSection(
                    gaze: model.gaze,
                    onToggle: {
                        if model.gaze.isActive || model.gaze.hasConsent {
                            model.toggleGazeMode()
                        } else {
                            // La feuille de consentement est portée par l'écran principal : on ferme d'abord.
                            dismiss()
                            model.toggleGazeModeAfterDismiss()
                        }
                    },
                    onCalibrate: {
                        dismiss()
                        model.calibrateGazeAfterDismiss()
                    },
                    onRevoke: { model.revokeGazeConsent() })
                BrowserSettingsSection(controller: model.browser) // v0.5 navigateur
                photoSection
                simulationSection
                privacySection
                aboutSection
            }
            .scrollContentBackground(.hidden)
            .background(NexusBackdrop())
            .navigationTitle("Réglages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
            .alert(DiagnosticTexts.confirmTitle, isPresented: $confirmCapture) {
                Button(DiagnosticTexts.confirmAction) {
                    // La feuille de partage s'ouvre depuis l'écran principal, une fois les réglages fermés.
                    dismiss()
                    model.captureDiagnosticAfterDismiss()
                }
                Button("Annuler", role: .cancel) {}
            } message: {
                Text(DiagnosticTexts.confirmMessage)
            }
            .alert(DiagnosticTexts.deleteTitle, isPresented: $confirmDelete) {
                Button("Supprimer", role: .destructive) { model.deleteAllDiagnostics() }
                Button("Annuler", role: .cancel) {}
            } message: {
                Text(DiagnosticTexts.deleteMessage)
            }
            .alert("Oublier tous les objets appris ?", isPresented: $confirmForgetAll) {
                Button("Tout oublier", role: .destructive) { model.deleteAllTaughtObjects() }
                Button("Annuler", role: .cancel) {}
            } message: {
                Text("Les \(model.taughtObjects.count) objets appris seront définitivement supprimés de cet appareil.")
            }
            .alert(Text("Oublier cet objet ?"), isPresented: forgetBinding, presenting: pendingForget) { item in
                Button("Oublier", role: .destructive) { model.deleteTaughtObject(id: item.id) }
                Button("Annuler", role: .cancel) {}
            } message: { item in
                Text("« \(item.name) » ne sera plus reconnu comme objet appris. Cette action est définitive.")
            }
        }
        .tint(Theme.cyan)
        .preferredColorScheme(.dark)
        .onAppear { model.refreshDiagnosticCount() }
        .onChange(of: model.stillImage) { _, newImage in
            // Photo choisie depuis les réglages : on ferme pour montrer l'analyse.
            if newImage != nil { dismiss() }
        }
    }

    private var forgetBinding: Binding<Bool> {
        Binding(get: { pendingForget != nil },
                set: { if !$0 { pendingForget = nil } })
    }

    // MARK: En-tête

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                NexusWordmark()
                HStack(spacing: 8) {
                    headerPill(sourceLabel, symbol: sourceSymbol, color: sourceColor)
                    headerPill(Theme.loadLabel(model.perf.level), symbol: "speedometer",
                               color: Theme.loadColor(model.perf.level))
                }
                Label(model.recognitionStatus.isEmpty ? model.detectorStatus : model.recognitionStatus,
                      systemImage: "sparkle.magnifyingglass")
                    .font(.hud(.footnote))
                    .foregroundStyle(Theme.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .nexusGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .accessibilityElement(children: .combine)
        }
    }

    private func headerPill(_ text: String, symbol: String, color: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.hud(.caption, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(minHeight: 26)
            .background(Capsule().fill(color.opacity(0.15)))
    }

    // MARK: Sections

    private var recognitionSection: some View {
        Section {
            LabeledContent("Reconnaissance") {
                Text(model.recognitionStatus.isEmpty ? "—" : model.recognitionStatus)
                    .multilineTextAlignment(.trailing)
            }
            Toggle("Détecteur d'objets (YOLOX-S)", isOn: $model.detectorEnabled)
            LabeledContent("État du détecteur") {
                Text(model.detectorStatus)
                    .multilineTextAlignment(.trailing)
            }
            Toggle("Afficher tous les objets reconnus", isOn: $model.showAllDetections)
            Toggle("Afficher les personnes", isOn: $model.showPeople)
        } header: {
            Text("Reconnaissance")
        } footer: {
            Text("Le détecteur trouve les objets ; chaque objet est ensuite nommé précisément parmi plus d'un millier d'objets du quotidien, sur l'appareil. Les personnes ne sont jamais sélectionnables ni identifiées.")
        }
    }

    private var taughtSection: some View {
        Section {
            if model.taughtObjects.isEmpty {
                Label("Aucun objet appris pour l'instant", systemImage: "graduationcap")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.taughtObjects) { item in
                    HStack(spacing: 12) {
                        Image(systemName: "graduationcap.fill")
                            .foregroundStyle(Theme.mint)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name)
                                .font(.hud(.body, weight: .medium))
                            Text("\(item.samples) vue\(item.samples > 1 ? "s" : "")")
                                .font(.hud(.caption))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button {
                            pendingForget = item
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(Theme.red)
                                .frame(width: Theme.minTouch, height: Theme.minTouch)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Oublier \(item.name)")
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingForget = item
                        } label: {
                            Label("Oublier", systemImage: "trash")
                        }
                    }
                }
                Button(role: .destructive) {
                    confirmForgetAll = true
                } label: {
                    Label("Oublier tous les objets appris", systemImage: "trash")
                }
            }
        } header: {
            Text("Objets appris")
        } footer: {
            Text("Pour apprendre un objet : sélectionnez-le, touchez « Apprendre », nommez-le et tournez-le devant la caméra. Seules des empreintes numériques sont gardées, sur cet appareil ; aucune image.")
        }
    }

    private var analysisSection: some View {
        Section {
            Picker("Cadence d'analyse", selection: $model.analysisRate) {
                Text("10 /s").tag(10.0)
                Text("15 /s").tag(15.0)
                Text("30 /s").tag(30.0)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Cadence d'analyse, en analyses par seconde")

            Toggle("Pincer et maintenir pour sélectionner", isOn: $model.pinchToSelect)
            Toggle("Pointer du doigt pour sélectionner", isOn: $model.pointToSelect)
        } header: {
            Text("Analyse")
        } footer: {
            Text("30 /s est plus fluide mais chauffe davantage ; en cas de surchauffe la charge est réduite automatiquement. Pincez en gardant les doigts joints ~⅓ s (l'anneau se remplit), ou pointez l'objet de l'index ~1 s ; un geste sur une zone vide ne change pas la sélection.")
        }
    }

    private var handsSection: some View {
        Section {
            Toggle("Afficher le squelette des mains", isOn: $model.showSkeleton)
            Toggle("Inverser gauche / droite", isOn: $model.swapHandedness)
        } header: {
            Text("Mains")
        } footer: {
            Text("La latéralité est estimée d'après la position et la forme de la main. Si « Main gauche » et « Main droite » sont inversées chez vous, activez ce réglage.")
        }
    }

    private var assistantSection: some View {
        Section {
            Toggle("Lire les réponses à voix haute", isOn: $model.speakReplies)
        } header: {
            Text("Assistant")
        } footer: {
            Text("Synthèse vocale française de l'appareil. Le micro ne sert que si vous dictez une question ou activez les sous-titres.")
        }
    }

    private var displaySection: some View {
        Section {
            Toggle("Mesures dans la barre (i/s, latence)", isOn: $model.showDiagnostics)
            Toggle("Panneau Performance", isOn: $model.showPerformance)
            LabeledContent("Charge", value: Theme.loadLabel(model.perf.level))
            LabeledContent("État thermique", value: Theme.thermalLabel(model.thermal))
            LabeledContent("Capteur de mouvement", value: model.motionAvailable ? "Disponible" : "Absent")
            LabeledContent("Source d'image", value: sourceLabel)
        } header: {
            Text("Affichage et performance")
        } footer: {
            Text("Le panneau Performance montre le temps de chaque étape (dernier / 95e centile, en millisecondes) et la façon dont la charge est adaptée.")
        }
    }

    private var cameraSection: some View {
        Section {
            Toggle("Haute résolution (1080p)", isOn: $model.highResolution)
            if !model.isDemo && !model.isPhotoMode {
                Button {
                    model.switchCamera()
                } label: {
                    Label("Changer de caméra", systemImage: "arrow.triangle.2.circlepath.camera")
                }
                Button(role: .destructive) {
                    model.stop()
                    dismiss()
                } label: {
                    Label("Arrêter la caméra maintenant", systemImage: "stop.circle")
                }
            }
        } header: {
            Text("Caméra")
        } footer: {
            Text("La haute résolution aide à reconnaître les objets de loin mais consomme et chauffe davantage.")
        }
    }

    private var photoSection: some View {
        Section {
            PhotoPickerButton {
                Label("Analyser une photo", systemImage: "photo.on.rectangle.angled")
            }
            if model.isPhotoMode {
                Button(role: .destructive) {
                    model.exitPhotoMode()
                    dismiss()
                } label: {
                    Label("Quitter le mode photo", systemImage: "xmark.circle")
                }
            }
        } header: {
            Text("Photo")
        } footer: {
            Text("Choisissez une image dans vos photos : elle est analysée sur l'appareil avec le même traitement que la caméra (qui est arrêtée pendant ce mode). Aucune autorisation d'accès à la photothèque n'est nécessaire.")
        }
    }

    private var diagnosticSection: some View {
        Section {
            Button {
                confirmCapture = true
            } label: {
                Label("Capturer l'image et l'analyse", systemImage: "doc.text.magnifyingglass")
            }
            .disabled(model.isSavingDiagnostic)
            LabeledContent("Captures enregistrées", value: "\(model.diagnosticCount)")
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Label("Supprimer toutes les captures", systemImage: "trash")
            }
            .disabled(model.diagnosticCount == 0)
        } header: {
            Text("Diagnostic")
        } footer: {
            Text("Uniquement sur votre demande : l'image actuelle et un rapport (objets, mains, réglages, performances) sont enregistrés sur cet appareil, dans Fichiers › Nexus Vision › Diagnostics, puis vous pouvez les partager. Rien n'est envoyé automatiquement.")
        }
    }

    private var simulationSection: some View {
        Section {
            if model.isDemo {
                Button(role: .destructive) {
                    model.stopDemo()
                    dismiss()
                } label: {
                    Label("Quitter le mode démo", systemImage: "xmark.circle")
                }
            } else {
                Button {
                    model.startDemo()
                    dismiss()
                } label: {
                    Label("Mode démo (simulation)", systemImage: "play.rectangle")
                }
            }
        } header: {
            Text("Simulation")
        } footer: {
            Text("Sans caméra : des mains, une tasse et une bouteille synthétiques animent l'interface pour la découvrir. Toujours signalé par le badge « Simulation ». Rien n'est capturé.")
        }
    }

    private var privacySection: some View {
        Section {
            PrivacyRow(icon: "cpu", title: "100 % sur l'appareil",
                       detail: "Mains, objets, texte lu, réponses de l'IA Apple et sous-titres sont calculés localement. Aucune connexion réseau, aucun compte.")
            // v0.5 ia-locale
            PrivacyRow(icon: "arrow.down.circle", title: "Modèle local : un seul téléchargement, sur accord",
                       detail: "Le modèle d'IA locale (IA locale ci-dessus) se télécharge une fois, quand vous l'acceptez, depuis Hugging Face, qui ne voit que votre adresse IP. Ensuite il fonctionne hors ligne : images, questions et réponses ne quittent pas l'appareil.")
            PrivacyRow(icon: "externaldrive.badge.xmark", title: "Rien n'est enregistré",
                       detail: "Aucune photo, vidéo ni journal automatique. Restent sur l'appareil : ces réglages, votre consentement, les objets appris (empreintes numériques, sans image) et les captures diagnostic que vous demandez — tous supprimables ici.")
            PrivacyRow(icon: "memorychip", title: "Mémoire de 5 secondes",
                       detail: "Un court contexte (mains, objet suivi, mouvement) reste en mémoire vive 5 s, puis est effacé. Il est purgé à l'arrêt et en arrière-plan.")
            PrivacyRow(icon: "mic.slash", title: "Micro seulement à votre demande",
                       detail: "Dictée d'une question ou sous-titres : témoin rouge visible, transcription sur l'appareil, voix non distinguées, texte effacé à l'arrêt et en arrière-plan.")
            // v0.5 voix
            PrivacyRow(icon: "waveform", title: "Assistant vocal : avec votre accord",
                       detail: "Écoute du mot « Nexus » seulement si vous l'activez, témoin visible, transcription et réponses sur l'appareil, voix non identifiées, rien d'enregistré ; tout s'arrête en arrière-plan. Le modèle Whisper facultatif se télécharge une fois, avec votre accord.")
            PrivacyRow(icon: "eye", title: "Suivi du regard : votre visage seulement",
                       detail: "Option expérimentale, avec votre accord : la caméra avant estime où VOUS regardez. Aucune image n'est gardée ; seuls des nombres de calibration, effaçables.")
            PrivacyRow(icon: "eye.slash", title: "Pas de reconnaissance de personnes",
                       detail: "Nexus ne cherche pas à identifier qui que ce soit. Les personnes ne sont jamais sélectionnables. Évitez de filmer des tiers sans leur accord.")
            PrivacyRow(icon: "exclamationmark.triangle", title: "Résultats indicatifs",
                       detail: "Le nom proposé peut être faux ; la confiance est affichée et vous pouvez corriger. En cas de doute, Nexus le dit.")
        } header: {
            Text("Vie privée")
        }
    }

    private var aboutSection: some View {
        Section {
            LabeledContent("Application", value: "Nexus Vision")
            LabeledContent("Version", value: versionString)
            Text("Prototype d'assistant de perception. Ne pas utiliser pour des décisions de sécurité.")
                .font(.hud(.footnote))
                .foregroundStyle(.secondary)
        } header: {
            Text("À propos")
        }
    }

    // MARK: Textes

    private var sourceLabel: String {
        if model.isDemo { return "Simulation" }
        if model.isPhotoMode { return "Photo (image fixe)" }
        return model.cameraPosition == .back ? "Caméra arrière" : "Caméra avant"
    }

    private var sourceSymbol: String {
        if model.isDemo { return "play.rectangle.fill" }
        if model.isPhotoMode { return "photo.fill" }
        return "camera.fill"
    }

    private var sourceColor: Color {
        if model.isDemo { return Theme.amber }
        if model.isPhotoMode { return Theme.mint }
        return Theme.cyan
    }

    private var versionString: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0.5"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "v\(short) (\(build))"
    }
}

struct PrivacyRow: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.hud(.body, weight: .semibold))
                .foregroundStyle(Theme.cyan)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.hud(.subheadline, weight: .semibold))
                Text(detail)
                    .font(.hud(.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
