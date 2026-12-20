//
//  PhotoDiagnosticViews.swift
//  Nexus Vision v0.3
//
//  Composants du mode photo et de la capture diagnostic :
//   • PhotoPickerButton : sélecteur de photo système (PhotosPicker, aucune permission photothèque) ;
//   • PhotoModeButton : bouton « Analyser une photo » des écrans sans caméra ;
//   • StillImageBackdrop : l'image fixe en aspect-fill (même repère que les superpositions) ;
//   • ActivityView : feuille de partage des fichiers de diagnostic.
//

import SwiftUI
import PhotosUI
import UIKit

// MARK: - Textes partagés

enum DiagnosticTexts {
    static let confirmTitle = "Capture diagnostic"
    static let confirmMessage = "Enregistrer l'image actuelle et l'analyse sur cet appareil pour diagnostic ?"
    static let confirmAction = "Enregistrer"
    static let deleteTitle = "Supprimer toutes les captures ?"
    static let deleteMessage = "Les images et rapports de diagnostic enregistrés sur cet appareil seront définitivement supprimés."
}

// MARK: - Sélecteur de photo

/// Bouton qui ouvre le sélecteur de photos système, charge l'image choisie et lance le mode photo.
struct PhotoPickerButton<Content: View>: View {
    @EnvironmentObject private var model: AppModel
    @ViewBuilder var content: () -> Content

    @State private var item: PhotosPickerItem?

    var body: some View {
        PhotosPicker(selection: $item, matching: .images) {
            content()
        }
        .onChange(of: item) { _, newItem in
            guard let newItem else { return }
            item = nil
            load(newItem)
        }
    }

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

/// Bouton « Analyser une photo » des écrans sans caméra.
struct PhotoModeButton: View {
    var body: some View {
        VStack(spacing: 6) {
            PhotoPickerButton {
                Label("Analyser une photo", systemImage: "photo.on.rectangle.angled")
                    .frame(minWidth: 220)
            }
            .nexusGlassButton()
            .accessibilityHint("Choisissez une image dans vos photos ; elle est analysée sur l'appareil, sans caméra")

            Text("Image fixe analysée sur l'appareil. Rien n'est envoyé.")
                .font(.hud(.caption))
                .foregroundStyle(Theme.textFaint)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Fond du mode photo

/// L'image fixe en aspect-fill, centrée (identique à AspectFillMapper et à l'aperçu caméra).
struct StillImageBackdrop: View {
    let image: UIImage

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
        }
        .background(Color.black)
        .accessibilityHidden(true)
    }
}

// MARK: - Feuille de partage

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
