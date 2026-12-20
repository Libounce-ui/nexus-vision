//
//  CaptionService.swift
//  Nexus Vision v0.4
//
//  Sous-titres en direct de ce qui se dit autour de l'utilisateur, entièrement sur l'appareil.
//   • iOS 26 : SpeechAnalyzer + SpeechTranscriber (français), texte volatil (en cours) + finalisé,
//     modèle de langue installé par AssetInventory si besoin (progression affichée).
//   • iOS 17–25, ou moteur iOS 26 indisponible : SFSpeechRecognizer fr-FR avec
//     `requiresOnDeviceRecognition = true` (jamais d'envoi serveur) ; requête relancée à chaque pause
//     et avant la limite d'environ une minute, sans perdre le texte.
//  Vie privée : activé explicitement, témoin « Micro · sous-titres » visible, aucune distinction des voix
//  (pas d'empreinte vocale), texte en RAM seulement — effacé à l'arrêt et en arrière-plan. Export
//  uniquement par un partage manuel. Aucun réseau (hors téléchargement système du modèle Apple, iOS 26).
//  Logique pure (répliques, bornes, analyse) : NexusCore/Captions.swift.
//

import Foundation
import Combine
import AVFoundation
import CoreMedia
import NexusCore
#if canImport(Speech)
import Speech
#endif

// MARK: - Contrats internes des moteurs

@MainActor
protocol CaptionEngine: AnyObject {
    /// Démarre le micro et la reconnaissance (lève une erreur si impossible).
    func start() async throws
    /// Coupe le micro tout de suite (synchrone) ; `stop()` finalise ensuite le texte.
    func stopCapture()
    /// Arrêt propre : coupe le micro puis livre le texte encore en cours comme finalisé.
    func stop() async
    /// Arrêt immédiat, sans rien livrer (purge).
    func cancel()
}

@MainActor
protocol CaptionEngineDelegate: AnyObject {
    func captionEngine(_ engine: any CaptionEngine, preparing message: String)
    /// Téléchargement du modèle de langue (0…1, nil si inconnu).
    func captionEngine(_ engine: any CaptionEngine, downloadProgress: Double?)
    /// Temps en secondes depuis le début de la session de sous-titres.
    func captionEngine(_ engine: any CaptionEngine, volatileText: String, start: Double, end: Double)
    func captionEngine(_ engine: any CaptionEngine, finalText: String, start: Double, end: Double)
    /// RMS linéaire du micro (0…1), ~20 fois par seconde.
    func captionEngine(_ engine: any CaptionEngine, level rms: Double)
    func captionEngineFailed(_ engine: any CaptionEngine, message: String)
}

enum CaptionError: LocalizedError {
    case noMicrophone
    case languageUnsupported
    case modernUnavailable
    case onDeviceUnsupported
    case recognizerUnavailable
    case audioFormat
    case speechUnavailable

    var errorDescription: String? {
        switch self {
        case .noMicrophone:
            return "Aucun micro disponible."
        case .languageUnsupported:
            return "Le français n'est pas pris en charge par la reconnaissance vocale de cet appareil."
        case .modernUnavailable:
            return "La transcription iOS 26 n'est pas disponible sur cet appareil."
        case .onDeviceUnsupported:
            return "Cet appareil ne sait pas reconnaître le français hors ligne. Rien n'est envoyé à un serveur : les sous-titres sont donc indisponibles ici."
        case .recognizerUnavailable:
            return "La reconnaissance vocale est momentanément indisponible. Réessayez dans un instant."
        case .audioFormat:
            return "Format audio du micro non pris en charge."
        case .speechUnavailable:
            return "La reconnaissance vocale n'est pas disponible sur cet appareil."
        }
    }
}

// MARK: - Niveau sonore (objet séparé : le vu-mètre se redessine sans redessiner le texte)

@MainActor
final class CaptionMeter: ObservableObject {
    static let barCount = 7
    @Published private(set) var history: [Double] = Array(repeating: 0, count: 7)
    private var smoothed: Double = 0

    var level: Double { history.last ?? 0 }

    func push(_ value: Double) {
        let v = min(1, max(0, value.isFinite ? value : 0))
        // Attaque rapide, retombée douce.
        smoothed = v > smoothed ? v : smoothed * 0.7 + v * 0.3
        var h = history
        h.append(smoothed)
        if h.count > Self.barCount { h.removeFirst(h.count - Self.barCount) }
        history = h
    }

    func reset() {
        smoothed = 0
        history = Array(repeating: 0, count: Self.barCount)
    }
}

// MARK: - Service

@MainActor
final class CaptionService: ObservableObject {

    enum State: Equatable {
        case idle
        case preparing(String)
        /// Téléchargement du modèle de langue français (iOS 26), progression 0…1 si connue.
        case downloading(Double?)
        case listening
        /// En pause : micro coupé, texte gardé. Raison facultative (interruption…).
        case paused(String?)
        /// Échec : micro coupé, texte gardé.
        case failed(String)
    }

    enum EngineKind: String {
        case none
        case speechAnalyzer
        case legacy
        case simulation

        var label: String {
            switch self {
            case .none: return "—"
            case .speechAnalyzer: return "SpeechAnalyzer (iOS 26, sur l'appareil)"
            case .legacy: return "Reconnaissance classique (sur l'appareil)"
            case .simulation: return "Simulation"
            }
        }
    }

    /// Captation : salle (mode « mesure », traitement minimal, meilleur pour des voix éloignées) ou
    /// conversation proche (annulation d'écho : utile si l'app parle aussi).
    enum AudioProfile: String, CaseIterable, Identifiable {
        case room
        case conversation

        var id: String { rawValue }
        var label: String {
            switch self {
            case .room: return "Salle (voix éloignées)"
            case .conversation: return "Conversation (anti-écho)"
            }
        }
    }

    enum TextSize: Int, CaseIterable, Identifiable {
        case standard = 0, large, extraLarge, huge, giant

        var id: Int { rawValue }
        var scale: Double {
            switch self {
            case .standard: return 0.85
            case .large: return 1.0
            case .extraLarge: return 1.3
            case .huge: return 1.7
            case .giant: return 2.2
            }
        }
        var label: String {
            switch self {
            case .standard: return "Normal"
            case .large: return "Grand"
            case .extraLarge: return "Très grand"
            case .huge: return "Énorme"
            case .giant: return "Géant"
            }
        }
    }

    /// `-NexusCaptionsDemo` : démarre les sous-titres simulés au lancement (CI, captures).
    static let demoLaunchArgument = "-NexusCaptionsDemo"
    /// `-NexusCaptionsPanel` : ouvre le panneau « Transcription » au lancement (CI, captures).
    static let panelLaunchArgument = "-NexusCaptionsPanel"
    /// `-NexusCaptionsSummary` : ouvre le panneau sur l'onglet « Résumé » (CI, captures).
    static let summaryLaunchArgument = "-NexusCaptionsSummary"

    // MARK: État publié

    @Published private(set) var state: State = .idle
    @Published private(set) var transcript = CaptionTranscript()
    @Published private(set) var engineKind: EngineKind = .none
    @Published private(set) var isSimulation = false
    /// Vrai seulement quand le micro est réellement ouvert (témoin rouge).
    @Published private(set) var isListening = false
    @Published private(set) var inputName: String?
    /// Information non bloquante (repli sur l'ancien moteur, interruption…).
    @Published private(set) var notice: String?
    @Published private(set) var aiSummary: String?
    @Published private(set) var isSummarizing = false
    @Published private(set) var canSummarize = false

    /// Vu-mètre (objet observable à part).
    let meter: CaptionMeter

    // MARK: Préférences (persistées — jamais le texte)

    @Published var textSize: TextSize {
        didSet { defaults.set(textSize.rawValue, forKey: Keys.textSize) }
    }
    @Published var opaqueBackground: Bool {
        didSet { defaults.set(opaqueBackground, forKey: Keys.opaque) }
    }
    @Published var highContrast: Bool {
        didSet { defaults.set(highContrast, forKey: Keys.contrast) }
    }
    /// Lignes visibles dans le bandeau (1 à 4, 3 par défaut).
    @Published var bannerLines: Int {
        didSet { defaults.set(min(4, max(1, bannerLines)), forKey: Keys.lines) }
    }
    @Published var showTimestamps: Bool {
        didSet { defaults.set(showTimestamps, forKey: Keys.timestamps) }
    }
    @Published var audioProfile: AudioProfile {
        didSet {
            defaults.set(audioProfile.rawValue, forKey: Keys.profile)
            restartIfListening()
        }
    }
    /// iOS 26 : SpeechAnalyzer (sinon reconnaissance classique). Désactivable pour comparer les deux.
    @Published var preferModernEngine: Bool {
        didSet {
            defaults.set(preferModernEngine, forKey: Keys.modern)
            restartIfListening()
        }
    }

    /// Point d'extension : résumé par une IA locale (ex. Apple Foundation Models, branché par AnswerService).
    /// Reçoit le texte brut de la transcription, renvoie un résumé ou nil. Jamais appelé sans action de
    /// l'utilisateur (bouton « Résumer »).
    var summarize: ((String) async -> String?)? {
        didSet { canSummarize = summarize != nil }
    }

    /// Appelé juste avant d'ouvrir le micro : un seul usage du micro à la fois (ex. annuler la dictée
    /// d'une question de AnswerService).
    var onWillStartMicrophone: (() -> Void)?

    /// Bandeau visible : session en cours ou texte encore en mémoire.
    var isPresented: Bool { state != .idle || !transcript.isEmpty }

    /// Démarrage, téléchargement ou écoute en cours.
    var isStartingOrRunning: Bool {
        switch state {
        case .preparing, .downloading, .listening: return true
        case .idle, .paused, .failed: return false
        }
    }

    var isPaused: Bool {
        if case .paused = state { return true }
        return false
    }

    /// Moteur iOS 26 disponible dans ce système (le modèle peut encore manquer).
    var modernEngineSupported: Bool {
        #if canImport(Speech)
        if #available(iOS 26.0, *) { return SpeechTranscriber.isAvailable }
        #endif
        return false
    }

    // MARK: Interne

    private enum Keys {
        static let textSize = "nexus.captions.textSize.v1"
        static let opaque = "nexus.captions.opaque.v1"
        static let contrast = "nexus.captions.contrast.v1"
        static let lines = "nexus.captions.lines.v1"
        static let timestamps = "nexus.captions.timestamps.v1"
        static let profile = "nexus.captions.profile.v1"
        static let modern = "nexus.captions.modern.v1"
    }

    private struct SavedSession {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
    }

    private let defaults = UserDefaults.standard
    private var engine: (any CaptionEngine)?
    private var startTask: Task<Void, Never>?
    /// Change à chaque démarrage / pause / arrêt : un démarrage asynchrone périmé s'abandonne.
    private var generation = 0
    /// Change à chaque effacement : un résumé IA arrivé après l'effacement est ignoré.
    private var clearCount = 0
    private var sessionStartUptime: Double?
    private var savedSession: SavedSession?
    private var sessionActive = false
    private var configuredMode: AVAudioSession.Mode = .measurement
    private var observers: [NSObjectProtocol] = []
    private var resumeAfterInterruption = false

    // Résumé local mis en cache (recalculé seulement quand le texte finalisé change).
    private var summaryKey = ""
    private var summaryCache = CaptionSummary.empty

    // Simulation
    private var demoTimer: Timer?
    private var demoIndex = 0
    private var demoLoopBase: Double = 0
    private var demoPausedAt: Double?

    init() {
        meter = CaptionMeter()
        let d = UserDefaults.standard
        // Une seule affectation par propriété avant la fin de l'initialisation (pas de setter sur self partiel).
        textSize = d.object(forKey: Keys.textSize) == nil
            ? .large
            : (TextSize(rawValue: d.integer(forKey: Keys.textSize)) ?? .large)
        opaqueBackground = (d.object(forKey: Keys.opaque) as? Bool) ?? false
        highContrast = (d.object(forKey: Keys.contrast) as? Bool) ?? false
        let storedLines = d.integer(forKey: Keys.lines)
        bannerLines = (1...4).contains(storedLines) ? storedLines : 3
        showTimestamps = (d.object(forKey: Keys.timestamps) as? Bool) ?? true
        audioProfile = AudioProfile(rawValue: d.string(forKey: Keys.profile) ?? "") ?? .room
        preferModernEngine = (d.object(forKey: Keys.modern) as? Bool) ?? true
        installObservers()
    }

    // MARK: - Commandes

    /// Démarre (ou reprend après une pause) l'écoute. Le texte déjà présent est gardé.
    func start() {
        guard !isStartingOrRunning else { return }
        if isSimulation {
            if isPaused { resumeDemo() }
            return
        }
        generation += 1
        let gen = generation
        notice = nil
        state = .preparing("Autorisations…")
        startTask = Task { [weak self] in
            await self?.startAsync(generation: gen)
        }
    }

    /// Coupe le micro, garde le texte (partage ou reprise possibles).
    func pause(reason: String? = nil) {
        if isSimulation {
            pauseDemo()
            return
        }
        guard isStartingOrRunning else { return }
        generation += 1
        startTask?.cancel()
        startTask = nil
        let stopping = engine
        stopping?.stopCapture()   // micro coupé immédiatement
        isListening = false
        meter.reset()
        state = .paused(reason)
        Task { [weak self] in
            await stopping?.stop()
            guard let self else { return }
            if let stopping, self.engine === stopping { self.engine = nil }
            if !self.isStartingOrRunning { self.deactivateAudioSession() }
        }
    }

    func resume() {
        if isSimulation {
            resumeDemo()
        } else {
            start()
        }
    }

    func togglePause() {
        if isPaused || state == .idle {
            resume()
        } else if case .failed = state {
            start()
        } else {
            pause()
        }
    }

    /// Arrêt complet : micro coupé et **texte effacé** de la mémoire.
    func stop() {
        generation += 1
        clearCount += 1
        startTask?.cancel()
        startTask = nil
        stopDemoTimer()
        let current = engine
        engine = nil
        current?.cancel()
        isListening = false
        isSimulation = false
        engineKind = .none
        meter.reset()
        transcript.clear()
        aiSummary = nil
        isSummarizing = false
        notice = nil
        sessionStartUptime = nil
        demoPausedAt = nil
        resumeAfterInterruption = false
        state = .idle
        deactivateAudioSession()
    }

    /// Passage en arrière-plan : tout est coupé et effacé (rien ne survit hors de l'écran).
    func purgeForBackground() {
        guard isPresented || isSimulation else { return }
        stop()
    }

    /// Efface le texte sans couper l'écoute.
    func clearText() {
        clearCount += 1
        transcript.clear()
        aiSummary = nil
        isSummarizing = false
    }

    // MARK: - Lecture

    func displayLines(limit: Int) -> [CaptionDisplayLine] {
        transcript.displayLines(limit: limit)
    }

    /// Analyse locale (mots-clés, questions, actions, dates), en cache tant que le texte finalisé ne change pas.
    func summary() -> CaptionSummary {
        let lines = transcript.lines
        let key = "\(lines.count)-\(lines.last?.id ?? 0)-\(lines.last?.wordCount ?? 0)-\(transcript.droppedLineCount)"
        if key != summaryKey {
            summaryKey = key
            summaryCache = CaptionAnalyzer.analyze(lines)
        }
        return summaryCache
    }

    /// Texte à partager (action manuelle de l'utilisateur uniquement).
    func exportText(includeSummary: Bool) -> String {
        var parts: [String] = []
        let date = Date().formatted(date: .abbreviated, time: .shortened)
        parts.append("Transcription Nexus Vision — \(date)")
        if isSimulation {
            parts.append("SIMULATION — texte fictif, aucun micro utilisé.")
        } else {
            parts.append("Reconnaissance vocale sur l'appareil ; les voix ne sont pas distinguées.")
        }
        parts.append("")
        parts.append(transcript.plainText(timestamps: true, includeVolatile: true))
        if includeSummary {
            parts.append("")
            parts.append(summary().text())
            if let aiSummary {
                parts.append("")
                parts.append("Résumé (IA de l'appareil) :")
                parts.append(aiSummary)
            }
        }
        return parts.joined(separator: "\n")
    }

    /// Demande un résumé à l'IA locale branchée sur `summarize` (si disponible).
    func requestAISummary() {
        guard let summarize, !isSummarizing else { return }
        // Fenêtre bornée : les ~6 000 derniers caractères (contexte limité des modèles locaux).
        var text = transcript.plainText(timestamps: false)
        if text.count > 6000 { text = String(text.suffix(6000)) }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let token = clearCount
        isSummarizing = true
        Task { [weak self] in
            let result = await summarize(text)
            guard let self, self.clearCount == token else { return }
            self.isSummarizing = false
            self.aiSummary = result ?? "Résumé indisponible pour le moment."
        }
    }

    // MARK: - Démarrage

    private func startAsync(generation gen: Int) async {
        // 1. Autorisations : micro puis reconnaissance vocale.
        let micGranted = await Self.requestMicrophonePermission()
        guard gen == generation else { return }
        guard micGranted else {
            fail("Micro refusé. Pour les sous-titres, autorisez le micro dans Réglages > Nexus Vision.")
            return
        }
        #if canImport(Speech)
        let speechGranted = await Self.requestSpeechPermission()
        guard gen == generation else { return }
        guard speechGranted else {
            fail("Reconnaissance vocale refusée. Autorisez-la dans Réglages > Nexus Vision (elle reste sur l'appareil).")
            return
        }

        // 2. Session audio partagée (compatible avec la synthèse vocale de l'assistant).
        state = .preparing("Ouverture du micro…")
        onWillStartMicrophone?()
        do {
            try configureAudioSession()
        } catch {
            fail("Impossible d'ouvrir le micro : \(error.localizedDescription)")
            return
        }
        if sessionStartUptime == nil { sessionStartUptime = Self.uptime() }
        let offset = sessionTime()
        let voiceProcessing = audioProfile == .conversation

        // 3. Moteur iOS 26, puis repli.
        var modernProblem: String?
        if #available(iOS 26.0, *), preferModernEngine {
            if SpeechTranscriber.isAvailable {
                let modern = AnalyzerCaptionEngine(delegate: self, timeOffset: offset, voiceProcessing: voiceProcessing)
                engine = modern
                do {
                    try await modern.start()
                    guard gen == generation else {
                        await modern.stop()
                        return
                    }
                    engineKind = .speechAnalyzer
                    didStartListening()
                    return
                } catch {
                    if engine === modern { engine = nil }
                    modern.cancel()
                    guard gen == generation else { return }
                    modernProblem = Self.describe(error)
                }
            } else {
                modernProblem = CaptionError.modernUnavailable.errorDescription
            }
        }

        state = .preparing("Reconnaissance classique…")
        let legacy = LegacyCaptionEngine(delegate: self, timeOffset: offset, voiceProcessing: voiceProcessing)
        engine = legacy
        do {
            try await legacy.start()
            guard gen == generation else {
                await legacy.stop()
                return
            }
            engineKind = .legacy
            if let modernProblem {
                notice = "Moteur iOS 26 indisponible (\(modernProblem)) — reconnaissance classique, toujours sur l'appareil."
            }
            didStartListening()
        } catch {
            if engine === legacy { engine = nil }
            legacy.cancel()
            guard gen == generation else { return }
            deactivateAudioSession()
            fail(Self.describe(error))
        }
        #else
        fail(CaptionError.speechUnavailable.errorDescription ?? "Reconnaissance vocale indisponible.")
        #endif
    }

    private func didStartListening() {
        isListening = true
        state = .listening
        inputName = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName
    }

    private func fail(_ message: String) {
        isListening = false
        meter.reset()
        state = .failed(message)
    }

    private func restartIfListening() {
        guard !isSimulation, state == .listening else { return }
        pause(reason: nil)
        start()
    }

    // MARK: - Session audio

    /// `.playAndRecord` : le micro et la synthèse vocale (AVSpeechSynthesizer de AppModel) cohabitent.
    /// Sortie forcée sur le haut-parleur (pas l'écouteur), AirPods / Bluetooth autorisés en entrée.
    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        if savedSession == nil {
            savedSession = SavedSession(category: session.category, mode: session.mode, options: session.categoryOptions)
        }
        let mode: AVAudioSession.Mode = audioProfile == .room ? .measurement : .voiceChat
        try session.setCategory(.playAndRecord, mode: mode, options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true, options: [])
        sessionActive = true
        configuredMode = mode
        inputName = session.currentRoute.inputs.first?.portName
    }

    /// Rend la session audio dans son état d'avant (la synthèse vocale retrouve sa configuration).
    /// Si un autre module a reconfiguré la session entre-temps (dictée…), on n'y touche pas.
    private func deactivateAudioSession() {
        guard sessionActive || savedSession != nil else { return }
        let session = AVAudioSession.sharedInstance()
        let stillOurs = session.category == .playAndRecord && session.mode == configuredMode
        guard stillOurs else {
            sessionActive = false
            savedSession = nil
            inputName = nil
            return
        }
        if sessionActive {
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            sessionActive = false
        }
        if let saved = savedSession {
            try? session.setCategory(saved.category, mode: saved.mode, options: saved.options)
            savedSession = nil
        }
        inputName = nil
    }

    // MARK: - Interruptions et route audio

    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleRouteChange()
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMediaServicesReset()
            }
        })
    }

    private func handleInterruption(typeRaw: UInt?, optionsRaw: UInt?) {
        guard let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            guard !isSimulation, isStartingOrRunning else { return }
            resumeAfterInterruption = true
            pause(reason: "Interrompu (appel ou autre app)")
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw ?? 0)
            if resumeAfterInterruption, isPaused, options.contains(.shouldResume) {
                resumeAfterInterruption = false
                start()
            } else if resumeAfterInterruption {
                resumeAfterInterruption = false
                notice = "Sous-titres en pause après une interruption : touchez Reprendre."
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange() {
        guard sessionActive else { return }
        // Le moteur se recâble seul (notification de configuration de AVAudioEngine) ; on met le nom à jour.
        inputName = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName
    }

    private func handleMediaServicesReset() {
        sessionActive = false
        savedSession = nil
        guard !isSimulation, isStartingOrRunning else { return }
        pause(reason: "Audio réinitialisé par le système")
        start()
    }

    // MARK: - Horloge

    private static func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

    /// Secondes depuis le début de la session de sous-titres (pauses comprises).
    private func sessionTime() -> Double {
        guard let start = sessionStartUptime else { return 0 }
        return max(0, Self.uptime() - start)
    }

    // MARK: - Autorisations

    // `nonisolated` : les rappels d'autorisation arrivent sur une file quelconque ; une fermeture formée
    // dans un contexte @MainActor pourrait y être vérifiée (et planter) à l'exécution.
    nonisolated static func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    #if canImport(Speech)
    nonisolated static func requestSpeechPermission() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        @unknown default:
            return false
        }
    }
    #endif

    static func describe(_ error: Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return error.localizedDescription
    }

    // MARK: - Simulation (mode démo / CI)

    /// Faux transcript horodaté, clairement marqué « SIMULATION » : aucun micro, aucune autorisation.
    /// La séance simulée commence « 24 s plus tôt » pour que les captures montrent déjà du texte.
    func startDemo() {
        stop()
        isSimulation = true
        engineKind = .simulation
        state = .listening
        notice = nil
        let lead = 24.0
        sessionStartUptime = Self.uptime() - lead
        demoLoopBase = 0
        demoIndex = 0
        for line in CaptionDemo.script where line.offset + line.duration <= lead {
            transcript.commit(line.text, start: line.offset, end: line.offset + line.duration)
            demoIndex += 1
        }
        startDemoTimer()
    }

    private func startDemoTimer() {
        demoTimer?.invalidate()
        demoTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.demoTick()
            }
        }
        demoTick()
    }

    private func stopDemoTimer() {
        demoTimer?.invalidate()
        demoTimer = nil
    }

    private func pauseDemo() {
        guard isSimulation, !isPaused else { return }
        stopDemoTimer()
        demoPausedAt = Self.uptime()
        meter.reset()
        state = .paused(nil)
    }

    private func resumeDemo() {
        guard isSimulation, isPaused else { return }
        // Le temps de pause ne compte pas dans le script simulé.
        if let pausedAt = demoPausedAt, let start = sessionStartUptime {
            sessionStartUptime = start + (Self.uptime() - pausedAt)
        }
        demoPausedAt = nil
        state = .listening
        startDemoTimer()
    }

    private func demoTick() {
        guard isSimulation, state == .listening else { return }
        let now = sessionTime()
        let script = CaptionDemo.script
        if demoIndex >= script.count {
            // Boucle après 6 s de silence.
            meter.push(0.03)
            if now >= demoLoopBase + CaptionDemo.totalDuration + 6 {
                demoLoopBase = now
                demoIndex = 0
            }
            return
        }
        let line = script[demoIndex]
        let start = demoLoopBase + line.offset
        let end = start + line.duration
        guard now >= start else {
            meter.push(0.04)
            return
        }
        if now >= end {
            transcript.commit(line.text, start: start, end: end)
            demoIndex += 1
            meter.push(0.05)
            return
        }
        let words = line.text.split(separator: " ")
        let fraction = (now - start) / line.duration
        let shown = max(1, min(words.count, Int((Double(words.count) * fraction).rounded(.up))))
        transcript.setVolatile(words.prefix(shown).joined(separator: " "), start: start, end: now)
        // Niveau simulé : oscillation régulière pendant la « parole ».
        meter.push(0.45 + 0.3 * abs(sin(now * 7.3)))
    }
}

// MARK: - Événements des moteurs

extension CaptionService: CaptionEngineDelegate {
    func captionEngine(_ engine: any CaptionEngine, preparing message: String) {
        guard engine === self.engine, isStartingOrRunning else { return }
        state = .preparing(message)
    }

    func captionEngine(_ engine: any CaptionEngine, downloadProgress: Double?) {
        guard engine === self.engine, isStartingOrRunning else { return }
        state = .downloading(downloadProgress.map { min(1, max(0, $0)) })
    }

    func captionEngine(_ engine: any CaptionEngine, volatileText: String, start: Double, end: Double) {
        guard engine === self.engine else { return }
        transcript.setVolatile(volatileText, start: start, end: end)
    }

    func captionEngine(_ engine: any CaptionEngine, finalText: String, start: Double, end: Double) {
        guard engine === self.engine else { return }
        transcript.commit(finalText, start: start, end: end)
    }

    func captionEngine(_ engine: any CaptionEngine, level rms: Double) {
        guard engine === self.engine, isListening else { return }
        meter.push(CaptionLevel.normalized(rms: rms))
    }

    func captionEngineFailed(_ engine: any CaptionEngine, message: String) {
        guard engine === self.engine else { return }
        self.engine = nil
        engine.cancel()
        generation += 1
        deactivateAudioSession()
        fail(message)
    }
}

// MARK: - Capture micro (AVAudioEngine)

/// Mesure du niveau au plus toutes les 50 ms (utilisée seulement sur le fil audio).
private final class CaptionLevelThrottle: @unchecked Sendable {
    private var last: Double = 0
    func shouldEmit() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - last >= 0.05 else { return false }
        last = now
        return true
    }
}

/// Micro via AVAudioEngine. Le bloc du tap tourne sur le fil audio temps réel : il ne touche à aucun objet
/// @MainActor ; le niveau est renvoyé sur le fil principal.
final class CaptionAudioCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var configObserver: NSObjectProtocol?
    private var onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var onLevel: (@MainActor (Double) -> Void)?
    private var onConfigurationChange: (@MainActor () -> Void)?
    private var voiceProcessing = false
    private(set) var isRunning = false

    func start(voiceProcessing: Bool,
               onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
               onLevel: @escaping @MainActor (Double) -> Void,
               onConfigurationChange: @escaping @MainActor () -> Void) throws {
        self.voiceProcessing = voiceProcessing
        self.onBuffer = onBuffer
        self.onLevel = onLevel
        self.onConfigurationChange = onConfigurationChange
        try startEngine()
        if configObserver == nil {
            // Changement de route (AirPods branchés / retirés…) : AVAudioEngine s'arrête et doit être recâblé.
            configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                    object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isRunning else { return }
                    self.onConfigurationChange?()
                }
            }
        }
    }

    /// Réinstalle le tap au nouveau format d'entrée (après un changement de configuration).
    func restart() throws {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        isRunning = false
        try startEngine()
    }

    func stop() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
    }

    private func startEngine() throws {
        let input = engine.inputNode
        if input.isVoiceProcessingEnabled != voiceProcessing {
            try? input.setVoiceProcessingEnabled(voiceProcessing)
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptionError.noMicrophone }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format,
                         block: Self.makeTap(onBuffer: onBuffer, onLevel: onLevel))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        isRunning = true
    }

    private static func makeTap(onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?,
                                onLevel: (@MainActor (Double) -> Void)?) -> AVAudioNodeTapBlock {
        let throttle = CaptionLevelThrottle()
        return { buffer, _ in
            onBuffer?(buffer)
            guard let onLevel, throttle.shouldEmit() else { return }
            let rms = CaptionAudioCapture.rms(buffer)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    onLevel(rms)
                }
            }
        }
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

/// Conversion du format du micro (souvent 48 kHz) vers le format exigé par l'analyseur (sinon : aucun texte,
/// aucune erreur). Utilisé uniquement sur le fil audio.
final class CaptionBufferConverter: @unchecked Sendable {
    let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?

    init(outputFormat: AVAudioFormat) {
        self.outputFormat = outputFormat
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let inputFormat = buffer.format
        if inputFormat == outputFormat { return buffer }
        if converter == nil || converter?.inputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: outputFormat)
            converter?.primeMethod = AVAudioConverterPrimeMethod.none
        }
        guard let converter, inputFormat.sampleRate > 0 else { return nil }
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var conversionError: NSError?
        var consumed = false
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

#if canImport(Speech)

// MARK: - Moteur iOS 26 : SpeechAnalyzer + SpeechTranscriber

@available(iOS 26.0, *)
@MainActor
final class AnalyzerCaptionEngine: CaptionEngine {
    private weak var delegate: CaptionEngineDelegate?
    private let timeOffset: Double
    private let voiceProcessing: Bool
    private let capture = CaptionAudioCapture()
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private var stopped = false
    private var cancelled = false

    init(delegate: CaptionEngineDelegate, timeOffset: Double, voiceProcessing: Bool) {
        self.delegate = delegate
        self.timeOffset = timeOffset
        self.voiceProcessing = voiceProcessing
    }

    func start() async throws {
        guard SpeechTranscriber.isAvailable else { throw CaptionError.modernUnavailable }
        delegate?.captionEngine(self, preparing: "Préparation du français…")
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "fr-FR")) else {
            throw CaptionError.languageUnsupported
        }
        let transcriber = SpeechTranscriber(locale: locale,
                                            transcriptionOptions: [],
                                            reportingOptions: [.volatileResults],
                                            attributeOptions: [.audioTimeRange])
        try await ensureAssets(for: transcriber)
        guard !stopped else { return }

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw CaptionError.audioFormat
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.continuation = continuation

        // Résultats : volatils (remplacés) puis finalisés, horodatés par leur plage audio.
        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    let start = CMTimeGetSeconds(result.range.start)
                    let end = CMTimeGetSeconds(CMTimeRangeGetEnd(result.range))
                    self?.deliver(text: text, start: start, end: end, isFinal: result.isFinal)
                }
            } catch {
                self?.resultsFailed(error)
            }
        }

        try? await analyzer.prepareToAnalyze(in: format)
        guard !stopped else { return }
        try await analyzer.start(inputSequence: stream)
        try capture.start(voiceProcessing: voiceProcessing,
                          onBuffer: Self.makeFeeder(format: format, continuation: continuation),
                          onLevel: { [weak self] rms in
                              guard let self else { return }
                              self.delegate?.captionEngine(self, level: rms)
                          },
                          onConfigurationChange: { [weak self] in
                              self?.configurationChanged()
                          })
    }

    func stopCapture() {
        capture.stop()
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        progressTask?.cancel()
        capture.stop()
        continuation?.finish()
        continuation = nil
        guard let analyzer else {
            resultsTask?.cancel()
            return
        }
        // Finalise le texte en cours ; garde-fou de 3 s.
        let finishing = Task {
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
        }
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled {
                await analyzer.cancelAndFinishNow()   // `async`, ne lève pas (doc Apple)
            }
        }
        _ = await finishing.value
        watchdog.cancel()
        _ = await resultsTask?.value
        self.analyzer = nil
    }

    func cancel() {
        cancelled = true
        stopped = true
        progressTask?.cancel()
        capture.stop()
        continuation?.finish()
        continuation = nil
        resultsTask?.cancel()
        if let analyzer {
            Task {
                await analyzer.cancelAndFinishNow()
            }
        }
        analyzer = nil
    }

    // MARK: Interne

    private func ensureAssets(for transcriber: SpeechTranscriber) async throws {
        let status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .installed:
            return
        case .unsupported:
            throw CaptionError.languageUnsupported
        default:
            break
        }
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return }
        delegate?.captionEngine(self, downloadProgress: 0)
        let progress = request.progress
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let fraction = progress.totalUnitCount > 0 ? progress.fractionCompleted : nil
                self.delegate?.captionEngine(self, downloadProgress: fraction)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        defer {
            progressTask?.cancel()
            progressTask = nil
        }
        try await request.downloadAndInstall()
        delegate?.captionEngine(self, preparing: "Modèle français installé.")
    }

    private func deliver(text: String, start: Double, end: Double, isFinal: Bool) {
        guard !cancelled else { return }
        let s = start.isFinite ? start + timeOffset : timeOffset
        let e = end.isFinite ? end + timeOffset : s
        if isFinal {
            delegate?.captionEngine(self, finalText: text, start: s, end: e)
        } else {
            delegate?.captionEngine(self, volatileText: text, start: s, end: e)
        }
    }

    private func resultsFailed(_ error: Error) {
        guard !stopped, !cancelled else { return }
        if error is CancellationError { return }
        delegate?.captionEngineFailed(self, message: "La transcription s'est arrêtée : \(CaptionService.describe(error))")
    }

    private func configurationChanged() {
        guard !stopped else { return }
        do {
            try capture.restart()
        } catch {
            delegate?.captionEngineFailed(self, message: "Micro perdu après un changement audio : \(CaptionService.describe(error))")
        }
    }

    nonisolated private static func makeFeeder(format: AVAudioFormat,
                                               continuation: AsyncStream<AnalyzerInput>.Continuation)
        -> @Sendable (AVAudioPCMBuffer) -> Void {
        let converter = CaptionBufferConverter(outputFormat: format)
        return { buffer in
            guard let converted = converter.convert(buffer) else { return }
            continuation.yield(AnalyzerInput(buffer: converted))
        }
    }
}

// MARK: - Repli iOS 17–25 : SFSpeechRecognizer sur l'appareil

/// Requête courante, partagée avec le fil audio (verrou).
final class CaptionRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    /// Installe `new` et renvoie l'ancienne requête (à clore par l'appelant).
    func replace(with new: SFSpeechAudioBufferRecognitionRequest?) -> SFSpeechAudioBufferRecognitionRequest? {
        lock.lock()
        defer { lock.unlock() }
        let old = request
        request = new
        return old
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        request?.append(buffer)
    }
}

@MainActor
final class LegacyCaptionEngine: CaptionEngine {
    private weak var delegate: CaptionEngineDelegate?
    private let timeOffset: Double
    private let startUptime: Double
    private let voiceProcessing: Bool
    private let capture = CaptionAudioCapture()
    private let box = CaptionRequestBox()
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var policy: CaptionRotationPolicy
    private var tick: Timer?
    private var consecutiveFailures = 0
    private var stopped = false

    init(delegate: CaptionEngineDelegate, timeOffset: Double, voiceProcessing: Bool) {
        self.delegate = delegate
        self.timeOffset = timeOffset
        self.voiceProcessing = voiceProcessing
        self.startUptime = ProcessInfo.processInfo.systemUptime
        self.policy = CaptionRotationPolicy(now: timeOffset)
    }

    private func now() -> Double {
        timeOffset + ProcessInfo.processInfo.systemUptime - startUptime
    }

    func start() async throws {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "fr-FR")) else {
            throw CaptionError.languageUnsupported
        }
        // Jamais de reconnaissance sur serveur : sans modèle local, pas de sous-titres.
        guard recognizer.supportsOnDeviceRecognition else { throw CaptionError.onDeviceUnsupported }
        guard recognizer.isAvailable else { throw CaptionError.recognizerUnavailable }
        recognizer.queue = OperationQueue.main
        recognizer.defaultTaskHint = .dictation
        self.recognizer = recognizer
        beginRequest()
        do {
            try capture.start(voiceProcessing: voiceProcessing,
                              onBuffer: Self.makeAppender(box),
                              onLevel: { [weak self] rms in
                                  guard let self else { return }
                                  self.delegate?.captionEngine(self, level: rms)
                              },
                              onConfigurationChange: { [weak self] in
                                  self?.configurationChanged()
                              })
        } catch {
            shutDown(finalize: false)
            throw error
        }
        tick = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkRotation()
            }
        }
    }

    func stopCapture() {
        tick?.invalidate()
        tick = nil
        capture.stop()
    }

    func stop() async {
        shutDown(finalize: true)
    }

    func cancel() {
        shutDown(finalize: false)
    }

    // MARK: Requêtes

    private func beginRequest() {
        guard let recognizer, !stopped else { return }
        generation += 1
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        box.replace(with: request)?.endAudio()
        policy.reset(now: now())
        task = recognizer.recognitionTask(with: request,
                                          resultHandler: Self.makeResultHandler(owner: self, generation: generation))
    }

    private func restartRequest() {
        task?.cancel()
        task = nil
        beginRequest()
    }

    /// Livre le texte courant comme finalisé (réplique terminée).
    private func finalizeCurrent() {
        guard !policy.text.isEmpty else { return }
        delegate?.captionEngine(self, finalText: policy.text, start: policy.segmentStart, end: policy.segmentEnd)
        policy.reset(now: now())
    }

    private func checkRotation() {
        guard !stopped else { return }
        switch policy.decide(now: now()) {
        case .keep:
            break
        case .finalize:
            finalizeCurrent()
            restartRequest()
        case .restartSilently:
            restartRequest()
        }
    }

    private func handleResult(generation gen: Int, text: String?, isFinal: Bool,
                              errorDomain: String?, errorCode: Int?, errorMessage: String?) {
        guard !stopped, gen == generation else { return }
        if let text, policy.observe(text: text, now: now()), !policy.text.isEmpty {
            delegate?.captionEngine(self, volatileText: policy.text, start: policy.segmentStart, end: policy.segmentEnd)
            consecutiveFailures = 0
        }
        if isFinal {
            finalizeCurrent()
            restartRequest()
            return
        }
        guard let errorCode else { return }
        finalizeCurrent()
        // 1110 : aucune parole détectée — normal dans un silence.
        let noSpeech = errorDomain == "kAFAssistantErrorDomain" && errorCode == 1110
        consecutiveFailures = noSpeech ? 0 : consecutiveFailures + 1
        if consecutiveFailures >= 4 {
            let detail = errorMessage ?? "erreur \(errorCode)"
            delegate?.captionEngineFailed(self, message: "La reconnaissance vocale s'est arrêtée (\(detail)).")
            return
        }
        // Petite attente avant de relancer (évite une boucle serrée en cas d'erreur répétée).
        task?.cancel()
        task = nil
        let expected = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, self.generation == expected else { return }
                self.beginRequest()
            }
        }
    }

    private func configurationChanged() {
        guard !stopped else { return }
        finalizeCurrent()
        do {
            try capture.restart()
            restartRequest()   // le format d'entrée a pu changer : nouvelle requête
        } catch {
            delegate?.captionEngineFailed(self, message: "Micro perdu après un changement audio : \(CaptionService.describe(error))")
        }
    }

    private func shutDown(finalize: Bool) {
        guard !stopped else { return }
        tick?.invalidate()
        tick = nil
        capture.stop()
        if finalize { finalizeCurrent() }
        stopped = true
        generation += 1
        task?.cancel()
        task = nil
        box.replace(with: nil)?.endAudio()
    }

    // MARK: Fabriques non isolées (appelées hors du fil principal)

    nonisolated private static func makeAppender(_ box: CaptionRequestBox) -> @Sendable (AVAudioPCMBuffer) -> Void {
        return { buffer in box.append(buffer) }
    }

    nonisolated private static func makeResultHandler(owner: LegacyCaptionEngine, generation: Int)
        -> (SFSpeechRecognitionResult?, Error?) -> Void {
        return { [weak owner] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let nsError = error.map { $0 as NSError }
            let domain = nsError?.domain
            let code = nsError?.code
            let message = nsError?.localizedDescription
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    owner?.handleResult(generation: generation, text: text, isFinal: isFinal,
                                        errorDomain: domain, errorCode: code, errorMessage: message)
                }
            }
        }
    }
}

#endif
