//
//  CameraPreviewView.swift
//  Nexus Vision v0.1
//
//  Aperçu caméra plein écran : une UIView dont la couche est un AVCaptureVideoPreviewLayer
//  en mode aspect-fill (même convention que AspectFillMapper pour les superpositions).
//

import SwiftUI
import AVFoundation
import UIKit

struct CameraPreviewView: UIViewRepresentable {
    let camera: CameraService

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.session = camera.session
        // Pour le RotationCoordinator (rotation de l'aperçu et des images analysées).
        camera.attachPreviewLayer(view.previewLayer)
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        if uiView.previewLayer.session !== camera.session {
            uiView.previewLayer.session = camera.session
            camera.attachPreviewLayer(uiView.previewLayer)
        }
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        var previewLayer: AVCaptureVideoPreviewLayer {
            // La couche est garantie par layerClass.
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}
