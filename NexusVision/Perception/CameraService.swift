//
//  CameraService.swift
//  Nexus Vision — couche Perception
//
//  Capture vidéo AVFoundation : session dédiée, sortie BGRA déjà tournée « droite »
//  (RotationCoordinator iOS 17), miroir pour la caméra avant, gestion des interruptions.
//  Aucune image n'est conservée : chaque CMSampleBuffer est transmis à `onFrame` puis relâché.
//

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore

final class CameraService: NSObject {

    // MARK: - Types publics (contrat)

    enum Position { case back, front }
    enum AuthorizationState { case notDetermined, authorized, denied }

    /// Erreurs de configuration (ajout au contrat).
    enum CameraError: LocalizedError {
        case noCamera
        case cannotAddInput
        case cannotAddOutput

        var errorDescription: String? {
            switch self {
            case .noCamera: return "Aucune caméra disponible sur cet appareil."
            case .cannotAddInput: return "Impossible d'utiliser la caméra (entrée refusée par la session)."
            case .cannotAddOutput: return "Impossible de recevoir les images de la caméra."
            }
        }
    }

    // MARK: - Propriétés du contrat

    let session = AVCaptureSession()

    /// File série sur laquelle arrivent les images (`onFrame`).
    let videoQueue = DispatchQueue(label: "nexus.vision.camera.video", qos: .userInitiated)

    /// Appelé sur la file vidéo (`videoQueue`). Le buffer ne doit pas être conservé au-delà du traitement.
    var onFrame: ((CMSampleBuffer) -> Void)? {
        get { withStateLock { _onFrame } }
        set { withStateLock { _onFrame = newValue } }
    }

    /// Appelé sur le main thread (dédoublonné : seulement quand l'état change).
    var onRunningChanged: ((Bool) -> Void)?

    /// Appelé sur le main thread quand la position effective change (ajout au contrat :
    /// utile après `switchCamera()`, qui est asynchrone, ou en cas d'échec et de retour arrière).
    var onPositionChanged: ((Position) -> Void)?

    /// Position de la caméra. Mise à jour immédiatement par `switchCamera()` (valeur visée),
    /// puis rétablie si la reconfiguration échoue.
    private(set) var position: Position {
        get { withStateLock { _position } }
        set { withStateLock { _position = newValue } }
    }

    /// Nombre d'images abandonnées par AVFoundation (retard) depuis la création (ajout, diagnostic).
    var droppedFrameCount: Int { withStateLock { _droppedFrames } }

    /// v0.2 — capture en 1080p (`.hd1920x1080`) si vrai et supporté par la caméra, sinon 720p.
    /// Défaut false. Appliqué tout de suite si la session est configurée (sur la file de session,
    /// sans toucher à l'entrée ni à la rotation), et à chaque `configure` / changement de caméra.
    var highResolution: Bool {
        get { withStateLock { _highResolution } }
        set {
            let changed: Bool = withStateLock {
                let c = _highResolution != newValue
                _highResolution = newValue
                return c
            }
            guard changed else { return }
            sessionQueue.async {
                guard self.isConfigured else { return }
                self.session.beginConfiguration()
                let presetChanged = self.applySessionPreset()
                self.session.commitConfiguration()
                if presetChanged { self.reapplyConnectionState() }
            }
        }
    }

    /// v0.2 — preset effectivement appliqué (diagnostic), ex. "1920×1080".
    var activePresetDescription: String { withStateLock { _activePresetDescription } }

    // MARK: - État interne

    /// File série dédiée à la configuration et au démarrage/arrêt de la session.
    private let sessionQueue = DispatchQueue(label: "nexus.vision.camera.session", qos: .userInitiated)
    private let sessionQueueKey = DispatchSpecificKey<UInt8>()

    // Protégés par `stateLock` (lus depuis plusieurs files).
    private let stateLock = NSLock()
    private var _onFrame: ((CMSampleBuffer) -> Void)?
    private var _position: Position = .back
    private var _isDelivering = false
    private var _droppedFrames = 0
    private var _highResolution = false
    private var _activePresetDescription = "—"

    // Accédés uniquement sur `sessionQueue`.
    private let videoOutput = AVCaptureVideoDataOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var isConfigured = false
    private var wantsRunning = false
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservations: [NSKeyValueObservation] = []

    // Accédé uniquement sur le main thread.
    private var lastReportedRunning: Bool?

    private var notificationTokens: [NSObjectProtocol] = []

    // MARK: - Cycle de vie

    override init() {
        super.init()
        sessionQueue.setSpecific(key: sessionQueueKey, value: 1)
        observeSessionNotifications()
    }

    deinit {
        rotationObservations.forEach { $0.invalidate() }
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: - Autorisations

    static func authorizationState() -> AuthorizationState {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    static func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .video)
    }

    // MARK: - Configuration

    /// Configure (ou reconfigure) la session de façon synchrone sur la file de session.
    /// Preset .hd1920x1080 si `highResolution` et supporté, sinon .hd1280x720 (repli .high), BGRA,
    /// `alwaysDiscardsLateVideoFrames`.
    func configure(position: Position) throws {
        try onSessionQueueSync {
            try self.configureSession(position: position)
        }
    }

    /// Démarre la session (file de session). Sans effet tant que `configure` n'a pas réussi.
    func start() {
        setDelivering(true)
        sessionQueue.async {
            self.wantsRunning = true
            guard self.isConfigured else {
                self.notifyRunning(false)
                return
            }
            if !self.session.isRunning {
                self.session.startRunning()   // bloquant : jamais sur le main thread
            }
            self.notifyRunning(self.session.isRunning && !self.session.isInterrupted)
        }
    }

    /// Arrêt immédiat : plus aucune image n'est transmise dès le retour de l'appel,
    /// l'arrêt matériel suit sur la file de session.
    func stop() {
        setDelivering(false)
        notifyRunning(false)
        sessionQueue.async {
            self.wantsRunning = false
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    /// Bascule avant/arrière. `position` est mise à jour tout de suite (valeur visée) ;
    /// la reconfiguration (begin/commitConfiguration) se fait sur la file de session
    /// et recrée le RotationCoordinator. En cas d'échec, retour à la caméra précédente.
    func switchCamera() {
        let previous = position
        let target: Position = (previous == .back) ? .front : .back
        position = target
        sessionQueue.async {
            do {
                try self.configureSession(position: target)
                self.notifyPosition(target)
            } catch {
                // Retour arrière propre vers la caméra précédente. Si l'ancienne entrée a été
                // remise en place par `configureSession`, sa connexion est neuve : on réapplique
                // miroir et rotation.
                try? self.configureSession(position: previous)
                self.session.beginConfiguration()
                self.applyOutputConnectionSettings(position: previous)
                self.session.commitConfiguration()
                self.rebuildRotationCoordinator()
                self.position = previous
                self.notifyPosition(previous)
            }
        }
    }

    /// Associe la couche d'aperçu (pour le RotationCoordinator). Peut arriver avant ou après `configure`.
    /// Si la couche n'est pas encore reliée à la session, elle l'est ici (main thread).
    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        let attach = { [weak self, weak layer] in
            guard let self = self, let layer = layer else { return }
            if layer.session !== self.session {
                layer.session = self.session
            }
            self.sessionQueue.async { [weak self, weak layer] in
                guard let self = self, let layer = layer else { return }
                if self.previewLayer === layer, self.rotationCoordinator != nil { return }
                self.previewLayer = layer
                self.rebuildRotationCoordinator()
            }
        }
        if Thread.isMainThread {
            attach()
        } else {
            DispatchQueue.main.async(execute: attach)
        }
    }

    // MARK: - Configuration interne (file de session)

    private func configureSession(position: Position) throws {
        let devicePosition: AVCaptureDevice.Position = (position == .back) ? .back : .front

        // Déjà configurée sur la bonne caméra : seul le preset peut avoir changé (résolution).
        if isConfigured, let current = videoInput, current.device.position == devicePosition {
            self.position = position
            session.beginConfiguration()
            let presetChanged = applySessionPreset()
            session.commitConfiguration()
            if presetChanged { reapplyConnectionState() }
            return
        }

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: devicePosition) else {
            throw CameraError.noCamera
        }
        let newInput = try AVCaptureDeviceInput(device: device)

        session.beginConfiguration()
        var commitDone = false
        defer {
            if !commitDone { session.commitConfiguration() }
        }

        // Caméra pendant le multitâche iPad (Split View, Stage Manager) si l'appareil le permet.
        if session.isMultitaskingCameraAccessSupported && !session.isMultitaskingCameraAccessEnabled {
            session.isMultitaskingCameraAccessEnabled = true
        }

        // Remplacement de l'entrée (avec retour arrière si la nouvelle est refusée).
        let oldInput = videoInput
        if let oldInput = oldInput {
            session.removeInput(oldInput)
        }
        guard session.canAddInput(newInput) else {
            if let oldInput = oldInput, session.canAddInput(oldInput) {
                session.addInput(oldInput)
            }
            throw CameraError.cannotAddInput
        }
        session.addInput(newInput)
        videoInput = newInput

        // Preset après l'entrée (dépend de la caméra) : 1080p si demandé, sinon 720p, sinon « high ».
        applySessionPreset()

        // Sortie vidéo : ajoutée une seule fois.
        if !session.outputs.contains(videoOutput) {
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_32BGRA)
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            guard session.canAddOutput(videoOutput) else {
                throw CameraError.cannotAddOutput
            }
            session.addOutput(videoOutput)
        }

        applyOutputConnectionSettings(position: position)

        session.commitConfiguration()
        commitDone = true

        isConfigured = true
        self.position = position

        // Nouveau device → nouveau coordinateur de rotation (applique aussi l'angle initial).
        rebuildRotationCoordinator()
    }

    /// Preset voulu d'après `highResolution` (sans vérifier qu'il est supporté).
    private func desiredPreset() -> AVCaptureSession.Preset {
        let high = withStateLock { _highResolution }
        return high ? .hd1920x1080 : .hd1280x720
    }

    /// Applique le meilleur preset supporté. À appeler entre begin/commitConfiguration. File de session.
    /// Renvoie vrai si le preset a changé.
    @discardableResult
    private func applySessionPreset() -> Bool {
        let wanted = desiredPreset()
        let candidates: [AVCaptureSession.Preset] = (wanted == .hd1920x1080)
            ? [.hd1920x1080, .hd1280x720, .high]
            : [.hd1280x720, .high]
        for preset in candidates where session.canSetSessionPreset(preset) {
            let changed = session.sessionPreset != preset
            if changed {
                session.sessionPreset = preset
            }
            let description: String
            switch preset {
            case .hd1920x1080: description = "1920×1080"
            case .hd1280x720: description = "1280×720"
            default: description = "high"
            }
            withStateLock { _activePresetDescription = description }
            return changed
        }
        return false
    }

    /// Après un changement de preset : réapplique miroir et angle de rotation courant sur la connexion
    /// de sortie (par sécurité, au cas où la connexion aurait été réinitialisée). File de session.
    private func reapplyConnectionState() {
        session.beginConfiguration()
        applyOutputConnectionSettings(position: position)
        session.commitConfiguration()
        if let coordinator = rotationCoordinator {
            applyCaptureRotation(coordinator.videoRotationAngleForHorizonLevelCapture)
        }
    }

    /// Connexion de sortie (recréée à chaque changement d'entrée) : miroir pour la caméra avant,
    /// pour que l'image analysée coïncide avec l'aperçu. File de session.
    private func applyOutputConnectionSettings(position: Position) {
        guard let connection = videoOutput.connection(with: .video) else { return }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = (position == .front)
        }
    }

    // MARK: - Rotation (RotationCoordinator, iOS 17)

    /// Recrée le coordinateur quand le device et/ou la couche d'aperçu changent. File de session.
    private func rebuildRotationCoordinator() {
        rotationObservations.forEach { $0.invalidate() }
        rotationObservations.removeAll()
        rotationCoordinator = nil

        guard let device = videoInput?.device else { return }
        let layer = previewLayer
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotationCoordinator = coordinator

        // Angle pour la sortie vidéo (buffers livrés « droits ») : appliqué sur la file de session.
        let captureObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture,
                                                     options: [.initial, .new]) { [weak self] coord, _ in
            let angle = coord.videoRotationAngleForHorizonLevelCapture
            self?.sessionQueue.async { [weak self] in
                self?.applyCaptureRotation(angle)
            }
        }
        rotationObservations.append(captureObservation)

        // Angle pour l'aperçu : appliqué sur le main thread (couche tenue faiblement).
        if let layer = layer {
            let previewObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview,
                                                         options: [.initial, .new]) { [weak layer] coord, _ in
                let angle = coord.videoRotationAngleForHorizonLevelPreview
                DispatchQueue.main.async { [weak layer] in
                    guard let layer = layer else { return }
                    CameraService.applyPreviewRotation(angle, to: layer)
                }
            }
            rotationObservations.append(previewObservation)
        }
    }

    /// File de session.
    private func applyCaptureRotation(_ angle: CGFloat) {
        guard let connection = videoOutput.connection(with: .video),
              connection.isVideoRotationAngleSupported(angle),
              connection.videoRotationAngle != angle else { return }
        connection.videoRotationAngle = angle
    }

    /// Main thread. La connexion d'aperçu peut ne pas encore exister (session sans entrée) :
    /// dans ce cas l'angle sera réappliqué à la recréation du coordinateur (après `configure`).
    private static func applyPreviewRotation(_ angle: CGFloat, to layer: AVCaptureVideoPreviewLayer) {
        guard let connection = layer.connection,
              connection.isVideoRotationAngleSupported(angle),
              connection.videoRotationAngle != angle else { return }
        connection.videoRotationAngle = angle
    }

    // MARK: - Interruptions et erreurs

    private func observeSessionNotifications() {
        let center = NotificationCenter.default

        let interrupted = center.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                                             object: session, queue: nil) { [weak self] _ in
            // Appel entrant, autre app au premier plan, multitâche, pression système…
            self?.notifyRunning(false)
        }

        let ended = center.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
                                       object: session, queue: nil) { [weak self] _ in
            guard let self = self else { return }
            self.sessionQueue.async {
                // AVFoundation relance normalement seule ; on s'assure de l'état voulu.
                if self.wantsRunning && self.isConfigured && !self.session.isRunning {
                    self.session.startRunning()
                }
                self.notifyRunning(self.wantsRunning && self.session.isRunning && !self.session.isInterrupted)
            }
        }

        let runtimeError = center.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                              object: session, queue: nil) { [weak self] note in
            guard let self = self else { return }
            self.notifyRunning(false)
            // On cherche l'erreur dans userInfo sans dépendre du nom exact de la clé.
            let avError = note.userInfo?.values.lazy.compactMap { $0 as? AVError }.first
            guard avError?.code == .mediaServicesWereReset else { return }
            // Services média réinitialisés : relance si l'utilisateur voulait la caméra.
            self.sessionQueue.async {
                if self.wantsRunning && self.isConfigured && !self.session.isRunning {
                    self.session.startRunning()
                }
                self.notifyRunning(self.wantsRunning && self.session.isRunning)
            }
        }

        notificationTokens = [interrupted, ended, runtimeError]
    }

    // MARK: - Utilitaires

    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    private var isDelivering: Bool { withStateLock { _isDelivering } }

    private func setDelivering(_ value: Bool) {
        withStateLock { _isDelivering = value }
    }

    /// Exécute sur la file de session, de façon synchrone, sans interblocage si on y est déjà.
    private func onSessionQueueSync<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: sessionQueueKey) != nil {
            return try work()
        }
        return try sessionQueue.sync(execute: work)
    }

    /// Transmet l'état « en marche » sur le main thread, seulement s'il change.
    private func notifyRunning(_ running: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.lastReportedRunning != running else { return }
            self.lastReportedRunning = running
            self.onRunningChanged?(running)
        }
    }

    private func notifyPosition(_ position: Position) {
        DispatchQueue.main.async { [weak self] in
            self?.onPositionChanged?(position)
        }
    }
}

// MARK: - Délégué de sortie vidéo (file vidéo)

extension CameraService: AVCaptureVideoDataOutputSampleBufferDelegate {

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        // Après stop(), plus rien n'est transmis, même si la session tourne encore un instant.
        guard isDelivering, let handler = onFrame else { return }
        handler(sampleBuffer)
    }

    func captureOutput(_ output: AVCaptureOutput,
                       didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        withStateLock { _droppedFrames += 1 }
    }
}
