//
//  SystemRootView.swift
//  Nexus Vision v0.5 système
//
//  Racine de la coquille « OS » (affichée par ContentView quand la caméra tourne ou est arrêtée).
//  Calques, du fond vers l'avant :
//   1. la Vision : MainHUDView de la v0.4, intacte (caméra, contours, mains, étiquettes, fiche, sous-titres),
//      avec la capsule et le dock du système branchés dans ses emplacements (SystemChrome) ;
//   2. les fenêtres des applis ouvertes (assistant, navigateur) ;
//   3. la suggestion du moment et l'anneau du geste « main ouverte » ;
//   4. la barre du bas (accueil / applis ouvertes) ;
//   5. le panneau système : accueil, sélecteur d'applis ou centre de contrôle ;
//   6. les raccourcis clavier (invisibles).
//  Les feuilles du système (Réglages, Développeur, Lire le texte, Analyse, Apprentissage), le sélecteur de
//  photos et les confirmations (diagnostic, arrêt des sous-titres) sont portés ici.
//  Pendant la calibration du regard, tout s'efface sauf la Vision (cibles plein écran).
//

import SwiftUI
import PhotosUI
import UIKit
import NexusCore

struct SystemRootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        SystemRootContent(system: model.system)
    }
}

private struct SystemRootContent: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var system: SystemShell
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    @State private var photoItem: PhotosPickerItem?

    private var isShort: Bool { verticalSizeClass == .compact }
    private var isRegular: Bool { horizontalSizeClass == .regular && verticalSizeClass == .regular }
    private var showsShell: Bool { !system.isCalibratingGaze }

    var body: some View {
        ZStack {
            MainHUDView()

            if showsShell {
                SystemWindowsLayer(system: system, isRegular: isRegular, isShort: isShort)

                if system.panel == nil {
                    topIndicators
                    HomeGrabber(onHome: { system.run(.showHome) },
                                onSwitcher: { system.run(.showSwitcher) })
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, isShort ? 0 : 2)
                        .ignoresSafeArea(.container, edges: .bottom)
                }

                panelLayer
            }

            SystemShortcutLayer(system: system)
        }
        .animation(SystemMotion.panel, value: system.panel)
        .animation(SystemMotion.quick, value: system.suggestion)
        .animation(SystemMotion.quick, value: system.gestureProgress > 0)
        .defersSystemGestures(on: .bottom)
        .sheet(item: $system.modal) { modal in
            modalSheet(for: modal)
        }
        .photosPicker(isPresented: $system.showPhotoPicker, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, newItem in
            guard let newItem else { return }
            photoItem = nil
            load(newItem)
        }
        .alert(DiagnosticTexts.confirmTitle, isPresented: $system.confirmDiagnostic) {
            Button(DiagnosticTexts.confirmAction) { model.captureDiagnostic() }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text(DiagnosticTexts.confirmMessage)
        }
        .captionsStopConfirmation(service: model.captions, isPresented: $system.confirmCaptionsStop, onShare: nil)
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active { system.purgeEphemeral() }
        }
    }

    // MARK: Indicateurs du haut (suggestion, geste)

    private var topIndicators: some View {
        VStack(spacing: 8) {
            if let suggestion = system.suggestion {
                SuggestionChip(suggestion: suggestion,
                               onAccept: { system.acceptSuggestion() },
                               onDismiss: { system.dismissSuggestion() })
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if system.gestureProgress > 0 {
                SystemGestureFeedback(progress: system.gestureProgress, panelOpen: false)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, isShort ? 8 : (isRegular ? 72 : 62))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: Panneaux système

    @ViewBuilder
    private var panelLayer: some View {
        if let panel = system.panel {
            ZStack {
                SystemPanelBackdrop(dim: panel == .controlCenter ? 0.25 : 0.42) {
                    system.showPanel(nil)
                }
                switch panel {
                case .home:
                    HomeView(system: system, compact: !isRegular)
                        .transition(.scale(scale: 0.97).combined(with: .opacity))
                case .switcher:
                    AppSwitcherView(system: system, compact: !isRegular, short: isShort)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                case .controlCenter:
                    ControlCenterView(system: system, compact: !isRegular)
                        .padding(.horizontal, isRegular ? 20 : 12)
                        .padding(.top, isShort ? 6 : 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: isRegular ? .topTrailing : .top)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if system.gestureProgress > 0 {
                    SystemGestureFeedback(progress: system.gestureProgress, panelOpen: true)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 24)
                        .transition(.opacity)
                }
            }
            .transition(.opacity)
            .zIndex(10)
        }
    }

    // MARK: Feuilles

    @ViewBuilder
    private func modalSheet(for modal: SystemModal) -> some View {
        switch modal {
        case .settings:
            SettingsView()
                .environmentObject(model)
                .presentationDetents([.medium, .large])
        case .developer:
            DeveloperSheet()
                .environmentObject(model)
                .presentationDetents([.medium, .large])
        case .readText:
            DetailSheet(answers: model.answers, mode: .readText)
                .environmentObject(model)
        case .analyzeObject:
            DetailSheet(answers: model.answers, mode: .object)
                .environmentObject(model)
        case .teach:
            TeachSheet()
                .environmentObject(model)
        }
    }

    // MARK: Photo (action « Analyser une photo » au clavier ou à la voix)

    private func load(_ picked: PhotosPickerItem) {
        let model = self.model
        Task { @MainActor in
            do {
                let data = try await picked.loadTransferable(type: Data.self)
                if let data, let image = UIImage(data: data) {
                    model.analyzePhoto(image)
                } else {
                    model.photoLoadFailed()
                }
            } catch {
                model.photoLoadFailed()
            }
        }
    }
}
