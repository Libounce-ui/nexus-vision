//
//  AudioHub.swift
//  Nexus Vision v0.5 — voix
//
//  Micro partagé : UNE seule capture (AVAudioEngine + session audio) pour les sous-titres, l'écoute du mot
//  « Nexus » de l'assistant et la dictée des questions. Remplace la mise en pause mutuelle de la v0.4 :
//  chaque usage s'abonne (`attach`) et se désabonne (`detach`) ; le micro s'ouvre au premier abonné et se
//  ferme au dernier.
//   • horloge commune : secondes « uptime » (`ProcessInfo.systemUptime`) au début de chaque tampon, continue
//     tant que le micro tourne (compte des échantillons) — tous les abonnés horodatent dans ce repère ;
//   • niveau et détection d'activité vocale (NexusCore `SpeechActivityDetector`) calculés une fois pour tous ;
//   • fenêtre audio récente (16 kHz mono, 30 s au plus, EN MÉMOIRE seulement) tenue uniquement si un abonné le
//     demande (correction Whisper des sous-titres), effacée à l'arrêt du micro. Rien n'est écrit sur disque.
//  Le bloc du micro tourne sur le fil audio temps réel : il ne touche à aucun objet @MainActor.
//

import Foundation
import AVFoundation
import NexusCore

/// Abonnement au micro partagé.
struct AudioHubToken: Hashable {
    let id: UUID
}

@MainActor
final class AudioHub: ObservableObject {
    static let shared = AudioHub()

    struct Client {
        /// « sous-titres », « assistant », « dictée » (diagnostic, témoin).
        var name: String
        /// true : annulation d'écho souhaitée ; false : refusée (voix éloignées) ; nil : indifférent.
        /// Un refus l'emporte (les sous-titres « Salle » gardent un son brut même si l'assistant écoute).
        var voiceProcessing: Bool?
        /// Garder les 30 dernières secondes d'audio en RAM (correction Whisper).
        var keepsRecentAudio = false
        /// Fil audio : tampon du micro et heure (repère du hub) de son premier échantillon.
        var onBuffer: (@Sendable (AVAudioPCMBuffer, Double) -> Void)?
        /// Fil principal : RMS linéaire (0…1), ~20 fois par seconde.
        var onLevel: ((Double) -> Void)?
        /// Fil principal : début / fin de parole (repère du hub).
        var onActivity: ((SpeechActivityEvent) -> Void)?
        /// Fil principal : le micro a été recâblé (changement de route, format d'entrée peut-être changé).
        var onRestart: (() -> Void)?
        /// Fil principal : micro suspendu par le système (appel…) ; l'abonnement reste actif et reprend seul
        /// si iOS le permet (`onRestart`).
        var onInterrupted: ((String) -> Void)?
        /// Fil principal : le hub a fermé le micro et RETIRÉ cet abonnement (échec, interruption sans reprise).
        var onStopped: ((String) -> Void)?

        init(name: String, voiceProcessing: Bool? = nil, keepsRecentAudio: Bool = false,
             onBuffer: (@Sendable (AVAudioPCMBuffer, Double) -> Void)? = nil,
             onLevel: ((Double) -> Void)? = nil,
             onActivity: ((SpeechActivityEvent) -> Void)? = nil,
             onRestart: (() -> Void)? = nil,
             onInterrupted: ((String) -> Void)? = nil,
             onStopped: ((String) -> Void)? = nil) {
            self.name = name
            self.voiceProcessing = voiceProcessing
            self.keepsRecentAudio = keepsRecentAudio
            self.onBuffer = onBuffer
            self.onLevel = onLevel
            self.onActivity = onActivity
            self.onRestart = onRestart
            self.onInterrupted = onInterrupted
            self.onStopped = onStopped
        }
    }

    // MARK: État publié

    /// Micro réellement ouvert.
    @Published private(set) var isRunning = false
    /// Parole détectée en ce moment (détection par énergie, aucune distinction des voix).
    @Published private(set) var isSpeechActive = false
    @Published private(set) var inputName: String?
    /// Usages abonnés (« sous-titres », « assistant »…).
    @Published private(set) var clientNames: [String] = []
    @Published private(set) var voiceProcessingEnabled = false

    /// Heure courante dans le repère du hub.
    var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Interne

    private let engine = AVAudioEngine()
    private let tapState = AudioHubTapState()
    private var clients: [AudioHubToken: Client] = [:]
    private var order: [AudioHubToken] = []
    private var detector = SpeechActivityDetector()
    private var lastLevelEmit: Double = 0
    private var savedSession: (category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                               options: AVAudioSession.CategoryOptions)?
    private var configuredMode: AVAudioSession.Mode?
    private var observers: [NSObjectProtocol] = []
    private var interrupted = false

    private init() {
        installObservers()
    }

    // MARK: - Abonnements

    /// Ouvre le micro si besoin et abonne `client`. Lève une erreur si le micro est indisponible.
    func attach(_ client: Client) throws -> AudioHubToken {
        let token = AudioHubToken(id: UUID())
        clients[token] = client
        order.append(token)
        publishClients()
        if let onBuffer = client.onBuffer { tapState.setConsumer(token.id, onBuffer) }
        tapState.setKeepsRecentAudio(clients.values.contains { $0.keepsRecentAudio })
        do {
            if isRunning {
                try reconfigureIfNeeded()
            } else {
                try startEngine()
            }
        } catch {
            removeClient(token)
            if clients.isEmpty { stopEngine() }
            throw error
        }
        return token
    }

    /// Désabonne ; le micro se ferme au dernier abonné.
    func detach(_ token: AudioHubToken) {
        guard clients[token] != nil else { return }
        removeClient(token)
        if clients.isEmpty {
            stopEngine()
        } else {
            tapState.setKeepsRecentAudio(clients.values.contains { $0.keepsRecentAudio })
            try? reconfigureIfNeeded()
        }
    }

    /// Audio récent (16 kHz mono) entre deux heures du hub ; vide si non tenu ou hors fenêtre.
    func recentAudio(from start: Double, to end: Double) -> [Float] {
        tapState.recentAudio(from: start, to: end)
    }

    /// Ferme tout (arrière-plan) : chaque abonné est prévenu, la fenêtre audio est effacée.
    func shutDownAll(reason: String) {
        let current = order.compactMap { clients[$0] }
        clients.removeAll()
        order.removeAll()
        tapState.removeAllConsumers()
        publishClients()
        stopEngine()
        for client in current { client.onStopped?(reason) }
    }

    private func removeClient(_ token: AudioHubToken) {
        clients[token] = nil
        order.removeAll { $0 == token }
        tapState.removeConsumer(token.id)
        publishClients()
    }

    private func publishClients() {
        clientNames = order.compactMap { clients[$0]?.name }
    }

    private var wantsVoiceProcessing: Bool {
        let prefs = clients.values.compactMap(\.voiceProcessing)
        if prefs.contains(false) { return false }
        return prefs.contains(true)
    }

    // MARK: - Moteur audio

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        if savedSession == nil {
            savedSession = (session.category, session.mode, session.categoryOptions)
        }
        // `.playAndRecord` : micro et synthèse vocale cohabitent ; sortie sur le haut-parleur (pas l'écouteur),
        // AirPods / Bluetooth autorisés. « Mesure » (traitement minimal) sauf si l'annulation d'écho est voulue.
        let mode: AVAudioSession.Mode = wantsVoiceProcessing ? .voiceChat : .measurement
        try session.setCategory(.playAndRecord, mode: mode, options: [.defaultToSpeaker, .allowBluetooth])
        // Tampons d'entrée courts : moins d'attente avant que le son n'atteigne la reconnaissance.
        try? session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true, options: [])
        configuredMode = mode
        inputName = session.currentRoute.inputs.first?.portName
    }

    private func restoreSession() {
        let session = AVAudioSession.sharedInstance()
        // Si un autre module a reconfiguré la session entre-temps, on n'y touche pas.
        if let mode = configuredMode, session.category == .playAndRecord, session.mode == mode {
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            if let saved = savedSession {
                try? session.setCategory(saved.category, mode: saved.mode, options: saved.options)
            }
        }
        savedSession = nil
        configuredMode = nil
        inputName = nil
    }

    private func startEngine() throws {
        guard !engine.isRunning else {
            isRunning = true
            return
        }
        try configureSession()
        try installTapAndStart()
        interrupted = false
        isRunning = true
    }

    private func installTapAndStart() throws {
        let input = engine.inputNode
        let wantsVP = wantsVoiceProcessing
        if input.isVoiceProcessingEnabled != wantsVP {
            try? input.setVoiceProcessingEnabled(wantsVP)
        }
        voiceProcessingEnabled = input.isVoiceProcessingEnabled
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptionError.noMicrophone }
        input.removeTap(onBus: 0)
        tapState.beginRun(at: ProcessInfo.processInfo.systemUptime)
        // iOS livre au mieux ~100 ms par tampon de tap, quelle que soit la taille demandée.
        input.installTap(onBus: 0, bufferSize: 2048, format: format,
                         block: Self.makeTap(state: tapState, owner: self))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    private func stopEngine() {
        if engine.isRunning || isRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        isRunning = false
        tapState.clearRecentAudio()
        detector.reset()
        if isSpeechActive { isSpeechActive = false }
        restoreSession()
    }

    /// Annulation d'écho changée par un nouvel abonné : session et entrée recâblées.
    private func reconfigureIfNeeded() throws {
        guard isRunning else { return }
        let wantsVP = wantsVoiceProcessing
        guard engine.inputNode.isVoiceProcessingEnabled != wantsVP else { return }
        try restartEngine()
    }

    private func restartEngine() throws {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        tapState.clearRecentAudio()
        detector.reset()
        try configureSession()
        try installTapAndStart()
        isRunning = true
        for token in order { clients[token]?.onRestart?() }
    }

    // MARK: - Fil principal : niveau et activité vocale

    fileprivate func handleFrame(rms: Double, start: Double, duration: Double) {
        guard isRunning else { return }
        let events = detector.process(rms: rms, start: start, duration: duration)
        if !events.isEmpty {
            let speaking = detector.isSpeaking
            if speaking != isSpeechActive { isSpeechActive = speaking }
            for event in events {
                for token in order { clients[token]?.onActivity?(event) }
            }
        }
        if start - lastLevelEmit >= 0.05 || start < lastLevelEmit {
            lastLevelEmit = start
            for token in order { clients[token]?.onLevel?(rms) }
        }
    }

    // MARK: - Interruptions et route audio

    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                            object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated { self?.handleInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.inputName = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        })
    }

    /// Changement de route (AirPods branchés / retirés…) : AVAudioEngine s'arrête et doit être recâblé.
    private func handleConfigurationChange() {
        guard isRunning, !clients.isEmpty, !interrupted else { return }
        do {
            try restartEngine()
        } catch {
            failAll("Micro perdu après un changement audio : \(CaptionService.describe(error))")
        }
    }

    private func handleInterruption(typeRaw: UInt?, optionsRaw: UInt?) {
        guard let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            guard isRunning else { return }
            interrupted = true
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            isRunning = false
            tapState.clearRecentAudio()
            detector.reset()
            if isSpeechActive { isSpeechActive = false }
            for token in order { clients[token]?.onInterrupted?("Interrompu (appel ou autre app)") }
        case .ended:
            guard interrupted else { return }
            interrupted = false
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw ?? 0)
            guard !clients.isEmpty else {
                restoreSession()
                return
            }
            if options.contains(.shouldResume) {
                do {
                    try restartEngine()
                } catch {
                    failAll("Micro indisponible après l'interruption.")
                }
            } else {
                failAll("Micro coupé par une interruption : relancez l'écoute.")
            }
        @unknown default:
            break
        }
    }

    private func handleMediaServicesReset() {
        savedSession = nil
        configuredMode = nil
        guard !clients.isEmpty else { return }
        do {
            try restartEngine()
        } catch {
            failAll("Audio réinitialisé par le système : relancez l'écoute.")
        }
    }

    /// Le micro ne peut pas repartir : tout le monde est désabonné et prévenu.
    private func failAll(_ message: String) {
        shutDownAll(reason: message)
    }

    // MARK: - Bloc du micro (fil audio)

    nonisolated private static func makeTap(state: AudioHubTapState, owner: AudioHub) -> AVAudioNodeTapBlock {
        let ref = AudioHubWeakRef(owner)
        return { buffer, _ in
            let start = state.process(buffer)
            let rms = AudioHubTapState.rms(buffer)
            let duration = buffer.format.sampleRate > 0 ? Double(buffer.frameLength) / buffer.format.sampleRate : 0
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    ref.hub?.handleFrame(rms: rms, start: start, duration: duration)
                }
            }
        }
    }
}

/// Référence faible transportable vers le hub (le bloc du micro ne le retient pas).
final class AudioHubWeakRef: @unchecked Sendable {
    weak var hub: AudioHub?
    init(_ hub: AudioHub) { self.hub = hub }
}

// MARK: - État partagé avec le fil audio (verrou)

/// Abonnés, horloge et fenêtre audio récente, lus et écrits sur le fil audio sous verrou.
final class AudioHubTapState: @unchecked Sendable {
    static let recentSampleRate: Double = 16_000
    static let recentCapacity = 16_000 * 30

    private let lock = NSLock()
    private var consumers: [UUID: @Sendable (AVAudioPCMBuffer, Double) -> Void] = [:]
    private var runStart: Double = 0
    private var framesSinceStart: Double = 0
    private var keepsRecentAudio = false
    private var converter: CaptionBufferConverter?
    // Anneau 16 kHz : `ring[(written - k) % capacity]` est l'échantillon k avant la fin.
    private var ring: [Float] = []
    private var written = 0
    private var ringEndTime: Double = 0

    func setConsumer(_ id: UUID, _ consumer: @escaping @Sendable (AVAudioPCMBuffer, Double) -> Void) {
        lock.lock(); defer { lock.unlock() }
        consumers[id] = consumer
    }

    func removeConsumer(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        consumers[id] = nil
    }

    func removeAllConsumers() {
        lock.lock(); defer { lock.unlock() }
        consumers.removeAll()
    }

    func setKeepsRecentAudio(_ keep: Bool) {
        lock.lock(); defer { lock.unlock() }
        keepsRecentAudio = keep
        if !keep { resetRing() }
    }

    func beginRun(at uptime: Double) {
        lock.lock(); defer { lock.unlock() }
        runStart = uptime
        framesSinceStart = 0
        resetRing()
    }

    func clearRecentAudio() {
        lock.lock(); defer { lock.unlock() }
        resetRing()
    }

    private func resetRing() {
        ring = []
        written = 0
        ringEndTime = 0
    }

    /// Fil audio : horodate le tampon, le transmet aux abonnés, alimente la fenêtre récente. Renvoie l'heure
    /// de son premier échantillon.
    func process(_ buffer: AVAudioPCMBuffer) -> Double {
        lock.lock()
        let rate = buffer.format.sampleRate > 0 ? buffer.format.sampleRate : 48_000
        let start = runStart + framesSinceStart / rate
        framesSinceStart += Double(buffer.frameLength)
        let targets = Array(consumers.values)
        let keep = keepsRecentAudio
        lock.unlock()

        for consumer in targets { consumer(buffer, start) }
        if keep { appendRecent(buffer, start: start) }
        return start
    }

    private func appendRecent(_ buffer: AVAudioPCMBuffer, start: Double) {
        if converter == nil {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.recentSampleRate,
                                             channels: 1, interleaved: false) else { return }
            converter = CaptionBufferConverter(outputFormat: format)
        }
        guard let converted = converter?.convert(buffer), let data = converted.floatChannelData else { return }
        let n = Int(converted.frameLength)
        guard n > 0 else { return }
        let duration = buffer.format.sampleRate > 0 ? Double(buffer.frameLength) / buffer.format.sampleRate : 0
        lock.lock(); defer { lock.unlock() }
        guard keepsRecentAudio else { return }
        if ring.isEmpty { ring = [Float](repeating: 0, count: Self.recentCapacity) }
        // Trou (micro recâblé) : la fenêtre repart de zéro pour rester contiguë.
        if written > 0, abs(start - ringEndTime) > 0.25 { resetRing(); ring = [Float](repeating: 0, count: Self.recentCapacity) }
        let samples = data[0]
        for i in 0..<n {
            ring[written % Self.recentCapacity] = samples[i]
            written += 1
        }
        ringEndTime = start + duration
    }

    func recentAudio(from start: Double, to end: Double) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        guard written > 0, end > start else { return [] }
        let available = min(written, Self.recentCapacity)
        let ringStart = ringEndTime - Double(available) / Self.recentSampleRate
        let s = max(start, ringStart)
        let e = min(end, ringEndTime)
        guard e > s else { return [] }
        // Positions (en échantillons) comptées depuis la fin de l'anneau.
        let fromEnd = Int(((ringEndTime - s) * Self.recentSampleRate).rounded())
        let toEnd = Int(((ringEndTime - e) * Self.recentSampleRate).rounded())
        let count = max(0, min(available, fromEnd) - toEnd)
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        let first = written - min(available, fromEnd)
        for k in 0..<count {
            out[k] = ring[(first + k) % Self.recentCapacity]
        }
        return out
    }

    /// RMS du premier canal (0 si le format n'est pas en flottants).
    static func rms(_ buffer: AVAudioPCMBuffer) -> Double {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let n = Int(buffer.frameLength)
        let samples = data[0]
        var sum: Float = 0
        for i in 0..<n {
            let s = samples[i]
            sum += s * s
        }
        return Double((sum / Float(n)).squareRoot())
    }
}
