//
//  Theme.swift
//  Nexus Vision v0.3
//
//  Palette et typographie. Direction v0.3 : sobre, inspirée de Liquid Glass — verre clair sur la
//  caméra, accents cyan → violet pour la sélection, couleurs d'état discrètes. Typographie système
//  (SF Pro), chiffres à chasse fixe pour les métriques.
//

import SwiftUI
import NexusCore

enum Theme {
    /// Cyan glacier — accent principal (#5CE1FF). Utilisé aussi par NexusVisionApp (.tint).
    static let cyan = Color(hexRGB: 0x5CE1FF)
    /// Violet — second ton du dégradé de sélection (#A78BFA).
    static let violet = Color(hexRGB: 0xA78BFA)
    /// Ambre — avertissements (#FFB547).
    static let amber = Color(hexRGB: 0xFFB547)
    /// Rouge — caméra active / arrêt (#FF5A64).
    static let red = Color(hexRGB: 0xFF5A64)
    /// Vert doux — état stable, réussite.
    static let mint = Color(hexRGB: 0x7CF5B0)

    /// Texte principal (blanc 92 %).
    static let text = Color.white.opacity(0.92)
    /// Texte secondaire.
    static let textDim = Color.white.opacity(0.62)
    /// Texte tertiaire (légendes).
    static let textFaint = Color.white.opacity(0.42)
    /// Remplissage discret dans un panneau en verre (puces, champs).
    static let fill = Color.white.opacity(0.10)
    /// Filet discret.
    static let hairline = Color.white.opacity(0.16)

    /// Dégradé de la sélection.
    static let selectionGradient = Gradient(colors: [cyan, violet, cyan])

    static let cornerRadius: CGFloat = 22
    static let smallRadius: CGFloat = 14
    /// Taille minimale d'une cible tactile.
    static let minTouch: CGFloat = 44

    /// Couleur discrète d'une main selon sa latéralité.
    static func handColor(_ chirality: Chirality) -> Color {
        switch chirality {
        case .left: return Color(hexRGB: 0xC4B5FD)    // lavande
        case .right: return Color(hexRGB: 0x8BE9FF)   // cyan pâle
        case .unknown: return Color.white
        }
    }

    /// Compatibilité : couleur par identifiant de main.
    static func handColor(_ id: Int) -> Color {
        let palette: [Color] = [Color(hexRGB: 0x8BE9FF), Color(hexRGB: 0xC4B5FD), mint, Color(hexRGB: 0xFF8AD8)]
        return palette[abs(id) % palette.count]
    }

    static func motionColor(_ level: MotionLevel) -> Color {
        switch level {
        case .stable: return mint
        case .moving: return cyan
        case .fast: return amber
        case .unknown: return textDim
        }
    }

    static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "Normal"
        case .fair: return "Tiède"
        case .serious: return "Chaud"
        case .critical: return "Critique"
        @unknown default: return "?"
        }
    }

    static func thermalColor(_ state: ProcessInfo.ThermalState) -> Color {
        switch state {
        case .nominal: return mint
        case .fair: return text
        case .serious: return amber
        case .critical: return red
        @unknown default: return textDim
        }
    }

    /// Couleur d'une confiance 0…1.
    static func confidenceColor(_ c: Double) -> Color {
        if c >= 0.7 { return mint }
        if c >= 0.45 { return cyan }
        return amber
    }

    /// Libellé, icône et couleur de l'origine d'un nom.
    static func sourceLabel(_ source: LabelSource) -> String {
        switch source {
        case .detector: return "Détecteur"
        case .vocabulary: return "Vocabulaire"
        case .taught: return "Appris"
        case .demo: return "Simulation"
        default: return "Analyse"
        }
    }

    static func sourceSymbol(_ source: LabelSource) -> String {
        switch source {
        case .detector: return "cpu"
        case .vocabulary: return "text.book.closed"
        case .taught: return "graduationcap.fill"
        case .demo: return "play.rectangle"
        default: return "sparkle"
        }
    }

    static func sourceColor(_ source: LabelSource) -> Color {
        switch source {
        case .detector: return cyan
        case .vocabulary: return violet
        case .taught: return mint
        case .demo: return amber
        default: return textDim
        }
    }

    static func loadLabel(_ level: LoadLevel) -> String {
        switch level {
        case .full: return "Plein régime"
        case .reduced: return "Réduit"
        case .minimal: return "Minimal"
        default: return "—"
        }
    }

    static func loadColor(_ level: LoadLevel) -> Color {
        switch level {
        case .full: return mint
        case .reduced: return amber
        case .minimal: return red
        default: return textDim
        }
    }
}

extension Color {
    /// Couleur depuis une valeur hexadécimale 0xRRGGBB.
    init(hexRGB: UInt32, opacity: Double = 1) {
        let r = Double((hexRGB >> 16) & 0xFF) / 255
        let g = Double((hexRGB >> 8) & 0xFF) / 255
        let b = Double(hexRGB & 0xFF) / 255
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

extension Font {
    /// Texte d'interface : SF Pro, suit Dynamic Type.
    static func hud(_ style: Font.TextStyle, weight: Font.Weight = .regular) -> Font {
        Font.system(style).weight(weight)
    }

    /// Titres doux : SF arrondie, suit Dynamic Type.
    static func rounded(_ style: Font.TextStyle, weight: Font.Weight = .semibold) -> Font {
        Font.system(style, design: .rounded).weight(weight)
    }

    /// Métriques : chasse fixe, suit Dynamic Type.
    static func metric(_ style: Font.TextStyle, weight: Font.Weight = .medium) -> Font {
        Font.system(style, design: .monospaced).weight(weight)
    }
}

// MARK: - Latéralité affichée

extension Chirality {
    /// « Main gauche », « Main droite », ou « Main » si inconnue.
    var handLabel: String {
        switch self {
        case .left: return "Main gauche"
        case .right: return "Main droite"
        case .unknown: return "Main"
        }
    }
}

// MARK: - Règles d'affichage des objets

extension SceneObject {
    /// Nom d'un objet non reconnu (contrat App v0.3).
    static let hudUnknownName = "Objet"

    /// Vrai si le nom est l'inconnu générique « Objet ».
    var isGenericUnknown: Bool {
        name.trimmingCharacters(in: .whitespaces).lowercased() == Self.hudUnknownName.lowercased()
    }

    /// Objet dessiné (contour + étiquette) : jamais les inconnus, sauf s'ils sont visés ou sélectionnés
    /// (ou en cours de nommage) ; avec « Afficher toutes les détections » désactivé, seulement visé / sélectionné.
    func isShownInHUD(showAll: Bool) -> Bool {
        if isSelected || isHovered { return true }
        guard showAll else { return false }
        if isGenericUnknown && !isPending { return false }
        return true
    }
}
