//
//  MotionService.swift
//  Nexus Vision — couche Perception
//
//  Mouvement de l'appareil via Core Motion (fusion capteurs « device motion »).
//  Aucune autorisation requise pour CMDeviceMotion. Rien n'est enregistré.
//

import Foundation
import CoreMotion

final class MotionService {

    /// Échantillon de mouvement transmis à l'application.
    struct Sample {
        /// Norme de la vitesse de rotation (rad/s).
        var rotationRate: Double
        /// Roulis (radians), depuis `attitude`.
        var roll: Double
        /// Tangage (radians), depuis `attitude`.
        var pitch: Double
        /// Horodatage Core Motion (secondes depuis le démarrage de l'appareil,
        /// même base que `CACurrentMediaTime()`).
        var timestamp: Double
    }

    /// Appelé sur le main thread, ~30 Hz.
    var onSample: ((Sample) -> Void)?

    /// Gestionnaire gardé en propriété (il doit vivre aussi longtemps que les mises à jour).
    private let manager = CMMotionManager()

    /// Fréquence visée des échantillons (Hz).
    private let updateHz: Double = 30

    /// Vrai si l'appareil fournit le « device motion » (gyroscope + accéléromètre fusionnés).
    var isAvailable: Bool { manager.isDeviceMotionAvailable }

    /// Vrai si les mises à jour sont en cours (ajout utilitaire).
    var isRunning: Bool { manager.isDeviceMotionActive }

    init() {}

    deinit {
        manager.stopDeviceMotionUpdates()
    }

    /// Démarre les mises à jour sur la file principale. Sans effet si indisponible ou déjà actif.
    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / updateHz
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
            guard let self = self, error == nil, let motion = motion else { return }
            let r = motion.rotationRate
            let magnitude = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()
            let sample = Sample(rotationRate: magnitude.isFinite ? magnitude : 0,
                                roll: motion.attitude.roll,
                                pitch: motion.attitude.pitch,
                                timestamp: motion.timestamp)
            self.onSample?(sample)
        }
    }

    /// Arrête les mises à jour (immédiat).
    func stop() {
        guard manager.isDeviceMotionActive else { return }
        manager.stopDeviceMotionUpdates()
    }
}
