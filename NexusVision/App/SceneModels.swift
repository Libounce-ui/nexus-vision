//
//  SceneModels.swift
//  Nexus Vision v0.3
//
//  Types publiés par AppModel et lus par l'interface (contrat docs/ARCHITECTURE.md, section « App v0.3 »).
//  Valeurs simples, sans logique : la fusion et le suivi vivent dans SceneCoordinator.
//

import Foundation
import NexusCore

/// Un objet de la scène tel qu'affiché (une piste du détecteur, nommée par le vocabulaire ouvert si possible).
struct SceneObject: Identifiable, Equatable {
    /// Identifiant de piste (`ObjectTrack.id`).
    let id: Int
    var box: NRect
    /// « Mug », « Chargeur de téléphone », « Objet » si inconnu.
    var name: String
    var category: String?
    /// Confiance 0…1.
    var confidence: Double
    var source: LabelSource
    /// Nom précis en cours de calcul (on affiche le nom du détecteur ou « … »).
    var isPending: Bool
    var isSelected: Bool
    /// Visé par une main prête à pincer.
    var isHovered: Bool
}

/// Cycle de vie de la cible sélectionnée.
enum SelectionPhase: Equatable {
    /// La cible est suivie (piste du détecteur ou suivi Vision).
    case tracking
    /// La cible est sortie du champ : on la cherche parmi les nouveaux objets (ré-identification).
    case searching(since: Double)
    /// La cible vient d'être retrouvée (≈ 1,5 s, puis `.tracking`).
    case reacquired
}

/// La sélection courante, prête à afficher.
struct SelectionInfo: Equatable {
    /// Piste suivie (nil : sélection hors piste ou cible perdue).
    var trackID: Int?
    /// Boîte courante ; pendant `.searching`, dernière position connue.
    var box: NRect?
    /// Nom affiché (majuscule initiale), « Analyse… » tant qu'aucune hypothèse n'existe.
    var name: String
    /// « un mug ».
    var article: String
    var category: String?
    var usage: String?
    var confidence: Double
    var source: LabelSource
    /// 0…3 autres noms possibles.
    var alternatives: [String]
    /// Contour, repère image normalisé haut-gauche (vide si inconnu ou cible perdue).
    var contour: [NPoint]
    var phase: SelectionPhase
}

/// Apprentissage en cours (« Tournez lentement l'objet… »).
struct TeachingState: Equatable {
    var name: String
    /// 0…1.
    var progress: Double
    var message: String
}

/// Objet appris, pour la liste des réglages (aucun vecteur exposé).
struct TaughtObjectSummary: Identifiable, Equatable {
    var id: String
    var name: String
    var samples: Int
}
