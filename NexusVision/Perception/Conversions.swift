//
//  Conversions.swift
//  Nexus Vision — couche Perception
//
//  SEUL endroit de l'application où l'on passe du repère Vision (origine en BAS à gauche)
//  au repère « image normalisé » du cœur (origine en HAUT à gauche, y vers le bas, [0,1]).
//  Les images analysées sont déjà droites (connexion tournée), Vision reçoit toujours `.up`.
//

import CoreGraphics
import Vision
import NexusCore

// MARK: - Ponts CoreGraphics ↔ NexusCore (sans changement de repère)

extension NPoint {
    /// Copie brute d'un CGPoint (aucun retournement d'axe).
    init(_ p: CGPoint) {
        self.init(x: Double(p.x), y: Double(p.y))
    }

    /// Copie brute vers CGPoint (aucun retournement d'axe).
    var cgPoint: CGPoint {
        CGPoint(x: CGFloat(x), y: CGFloat(y))
    }
}

extension NRect {
    /// Copie brute d'un CGRect (standardisé : largeur/hauteur positives), sans retournement d'axe.
    init(_ r: CGRect) {
        let s = r.standardized
        self.init(x: Double(s.origin.x), y: Double(s.origin.y),
                  width: Double(s.size.width), height: Double(s.size.height))
    }

    /// Copie brute vers CGRect, sans retournement d'axe.
    var cgRect: CGRect {
        CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(height))
    }
}

// MARK: - Conversions Vision ↔ cœur

enum VisionConvert {

    /// Point Vision normalisé (origine bas-gauche) → point cœur (origine haut-gauche) : y = 1 - y.
    static func toCore(_ visionPoint: CGPoint) -> NPoint {
        NPoint(x: Double(visionPoint.x), y: 1.0 - Double(visionPoint.y))
    }

    /// Rectangle Vision normalisé → rectangle cœur : y_core = 1 - maxY_vision.
    static func toCore(_ visionRect: CGRect) -> NRect {
        let r = visionRect.standardized
        return NRect(x: Double(r.minX),
                     y: 1.0 - Double(r.maxY),
                     width: Double(r.width),
                     height: Double(r.height))
    }

    /// Rectangle cœur → rectangle Vision normalisé : y_vision = 1 - (y + hauteur).
    static func toVision(_ rect: NRect) -> CGRect {
        CGRect(x: CGFloat(rect.minX),
               y: CGFloat(1.0 - rect.maxY),
               width: CGFloat(rect.maxX - rect.minX),
               height: CGFloat(rect.maxY - rect.minY))
    }

    /// Table complète des 21 articulations Vision → articulations du cœur.
    /// `JointName` est une structure (RawRepresentable), d'où un dictionnaire plutôt qu'un `switch`.
    private static let jointTable: [VNHumanHandPoseObservation.JointName: HandJoint] = [
        .wrist: .wrist,

        .thumbCMC: .thumbCMC,
        .thumbMP: .thumbMP,
        .thumbIP: .thumbIP,
        .thumbTip: .thumbTip,

        .indexMCP: .indexMCP,
        .indexPIP: .indexPIP,
        .indexDIP: .indexDIP,
        .indexTip: .indexTip,

        .middleMCP: .middleMCP,
        .middlePIP: .middlePIP,
        .middleDIP: .middleDIP,
        .middleTip: .middleTip,

        .ringMCP: .ringMCP,
        .ringPIP: .ringPIP,
        .ringDIP: .ringDIP,
        .ringTip: .ringTip,

        .littleMCP: .littleMCP,
        .littlePIP: .littlePIP,
        .littleDIP: .littleDIP,
        .littleTip: .littleTip,
    ]

    /// Articulation du cœur correspondant à un nom d'articulation Vision (nil si inconnu).
    static func joint(_ name: VNHumanHandPoseObservation.JointName) -> HandJoint? {
        jointTable[name]
    }

    /// Convertit une observation de main Vision en `HandPose` du cœur.
    /// - Ne garde que les points de confiance ≥ `minConfidence`.
    /// - Renvoie nil si moins de 6 points fiables (main trop partielle pour être exploitable).
    /// - La latéralité (chirality, iOS 15+) est celle vue par Vision dans l'image analysée :
    ///   si l'image est en miroir (caméra avant), elle est inversée par rapport à la main réelle.
    static func handPose(from obs: VNHumanHandPoseObservation, minConfidence: Float = 0.3) -> HandPose? {
        let recognized: [VNHumanHandPoseObservation.JointName: VNRecognizedPoint]
        do {
            recognized = try obs.recognizedPoints(.all)
        } catch {
            return nil
        }

        var joints: [HandJoint: NPoint] = [:]
        var confidences: [HandJoint: Double] = [:]
        joints.reserveCapacity(21)
        confidences.reserveCapacity(21)

        for (name, point) in recognized {
            guard point.confidence >= minConfidence, let j = joint(name) else { continue }
            let loc = point.location
            // Garde-fou : on ignore les coordonnées non finies.
            guard loc.x.isFinite, loc.y.isFinite else { continue }
            joints[j] = toCore(loc)
            confidences[j] = Double(point.confidence)
        }

        guard joints.count >= 6 else { return nil }

        // Qualifié : le SDK iOS 18+ de Vision déclare aussi un type `Chirality`.
        let chirality: NexusCore.Chirality
        switch obs.chirality {
        case .left: chirality = .left
        case .right: chirality = .right
        case .unknown: chirality = .unknown
        @unknown default: chirality = .unknown
        }

        return HandPose(joints: joints, confidences: confidences, chirality: chirality)
    }
}
