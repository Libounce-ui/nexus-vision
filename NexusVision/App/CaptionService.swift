//
//  CaptionService.swift
//  Nexus Vision v0.4 (v0.5 voix : micro partagé, DictationTranscriber, correction Whisper)
//
//  Sous-titres en direct de ce qui se dit autour de l'utilisateur, entièrement sur l'appareil.
//   • iOS 26 : SpeechAnalyzer + SpeechTranscriber (français), texte volatil (en cours) + finalisé,
//     modèle de langue installé par AssetInventory si besoin (progression affichée). Sans SpeechTranscriber
//     (appareil ancien, simulateur) : DictationTranscriber, du même framework (v0.5).
//   • v0.5 : micro partagé (`AudioHub`) avec l'assistant vocal et la dictée ; modèle Apple gardé en mémoire
//     entre deux séances ; option « Correction Whisper » (`SpeechRefining`) : le texte d'Apple s'affiche tout
//     de suite, puis chaque phrase terminée est retranscrite par Whisper sur l'appareil et remplacée
//     (NexusCore `HybridCaptionMerger`) ; l'audio récent n'est gardé qu'en RAM (30 s au plus).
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

/// v0.5 voix — résultat d'un moteur : texte de l'énoncé en cours (volatil, remplacé à chaque mise à jour) ou
/// finalisé. Heures dans le repère du micro partagé (`AudioHub`, secondes « uptime »).
struct CaptionEngineResult: Equatable {
    var text: String
    var start: Double
    var end: Double
    var isFinal: Bool
    /// Mots horodatés si le moteur les donne (SpeechAnalyzer), sinon vide.
    var words: [TimedSpeech]
}

@MainActor
protocol CaptionEngineDelegate: AnyObject {
    func captionEngine(_ engine: any CaptionEngine, preparing message: String)
    /// Téléchargement du modèle de langue (0…1, nil si inconnu).
    func captionEngine(_ engine: any CaptionEngine, downloadProgress: Double?)
    /// v0.5 : texte volatil ou finalisé, horodaté dans le repère du micro partagé.
    func captionEngine(_ engine: any CaptionEngine, result: CaptionEngineResult)
    /// RMS linéaire du micro (0…1), ~20 fois par seconde.
    func captionEngine(_ engine: any CaptionEngine, level rms: Double)
    func captionEngineFailed(_ engine: any CaptionEngine, message: String)
}

/// v0.5 voix — correction des sous-titres par un second moteur sur l'appareil (Whisper, `SpeechModelManager`).
@MainActor
protocol SpeechRefining: AnyObject {
    /// Correction activée par l'utilisateur et modèle installé.
    var isRefinementActive: Bool { get }
    /// Charge le modèle en arrière-plan (au démarrage des sous-titres).
    func prepareRefinement()
    /// Texte de l'audio (16 kHz mono), nil si échec. Appels traités l'un après l'autre.
    func refine(_ samples: [Float]) async -> String?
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
        /// v0.5 : DictationTranscriber (iOS 26) quand SpeechTranscriber manque.
        case dictation
        case legacy
        case simulation

        var label: String {
            switch self {
            case .none: return "—"
            case .speechAnalyzer: return "SpeechAnalyzer (iOS 26, sur l'appareil)"
            case .dictation: return "Dictée iOS 26 (DictationTranscriber, sur l'appareil)"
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
    /// v0.5 : correction Whisper active pour la séance en cours.
    @Published private(set) var isRefining = false
    /// v0.5 : phrases corrigées par Whisper / gardées telles qu'Apple les a entendues (séance en cours).
    @Published private(set) var refinedCount = 0
    @Published private(set) var keptAppleCount = 0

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

    /// Appelé juste avant d'ouvrir le micro. v0.5 : le micro est partagé (`AudioHub`), plus besoin d'annuler la
    /// dictée ; gardé pour compatibilité.
    var onWillStartMicrophone: (() -> Void)?

    /// v0.5 voix — correction Whisper (nil : pas de correction).
    weak var refiner: SpeechRefining?
    /// v0.5 voix — chaque résultat brut du moteur (repère du micro partagé), AVANT filtrage : l'assistant y
    /// cherche le mot « Nexus » sans ouvrir un second moteur de reconnaissance.
    var onRecognizedSpeech: ((CaptionEngineResult) -> Void)?
    /// v0.5 voix — vrai si le texte entendu est la voix de synthèse de l'app (non sous-titrée).
    var isOwnVoice: ((String) -> Bool)?

    /// v0.5 : un moteur de reconnaissance réel tourne (l'assistant peut écouter à travers lui).
    var providesRecognition: Bool { isListening && !isSimulation && engine != nil }

    /// v0.5 : fin récente du texte (finalisé et en cours), pour le contexte de l'assistant.
    func recentText(maxCharacters: Int) -> String {
        let text = transcript.plainText(timestamps: false, includeVolatile: true)
        guard text.count > maxCharacters else { return text }
        return String(text.suffix(maxCharacters))
    }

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

    /// Moteur iOS 26 disponible dans ce système (le modèle peut encore manquer). v0.5 : sans SpeechTranscriber,
    /// DictationTranscriber (même framework) prend le relais.
    var modernEngineSupported: Bool {
        #if canImport(Speech)
        if #available(iOS 26.0, *) { return true }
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

    private let defaults = UserDefaults.standard
    private var engine: (any CaptionEngine)?
    private var startTask: Task<Void, Never>?
    /// Change à chaque démarrage / pause / arrêt : un démarrage asynchrone périmé s'abandonne.
    private var generation = 0
    /// Change à chaque effacement : un résumé IA arrivé après l'effacement est ignoré.
    private var clearCount = 0
    private var sessionStartUptime: Double?
    private var observers: [NSObjectProtocol] = []
    // v0.5 — fusion Apple + Whisper (nil : pas de correction pendant cette séance).
    private var merger: HybridCaptionMerger?
    private var refineToken: AudioHubToken?
    private var refineTimer: Timer?
    private var refineSession = 0
    private var pendingRefinements = 0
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
            // v0.5 : le texte encore en attente de correction garde la version d'Apple.
            if !self.isStartingOrRunning { self.endRefinement(commit: true) }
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
        endRefinement(commit: false)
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

        // 2. Micro partagé (AudioHub : session `.playAndRecord`, compatible avec la synthèse vocale).
        state = .preparing("Ouverture du micro…")
        onWillStartMicrophone?()
        if sessionStartUptime == nil { sessionStartUptime = Self.uptime() }
        let voiceProcessing = audioProfile == .conversation
        // v0.5 — correction Whisper : seulement avec les moteurs iOS 26 (mots horodatés).
        let refining = refiner?.isRefinementActive == true
        if refining { refiner?.prepareRefinement() }

        // 3. Moteur iOS 26 (SpeechTranscriber, sinon DictationTranscriber), puis repli.
        var modernProblem: String?
        if #available(iOS 26.0, *), preferModernEngine {
            let kind: AnalyzerCaptionEngine.Kind = SpeechTranscriber.isAvailable ? .transcriber : .dictation
            // Avec la correction Whisper, Apple vise la vitesse (Whisper corrige la précision ensuite).
            let modern = AnalyzerCaptionEngine(delegate: self, kind: kind, voiceProcessing: voiceProcessing,
                                               fastResults: refining, clientName: "sous-titres")
            engine = modern
            do {
                try await modern.start()
                guard gen == generation else {
                    await modern.stop()
                    return
                }
                engineKind = kind == .transcriber ? .speechAnalyzer : .dictation
                if refining { beginRefinement() }
                didStartListening()
                return
            } catch {
                if engine === modern { engine = nil }
                modern.cancel()
                guard gen == generation else { return }
                modernProblem = Self.describe(error)
            }
        }

        state = .preparing("Reconnaissance classique…")
        let legacy = LegacyCaptionEngine(delegate: self, voiceProcessing: voiceProcessing, clientName: "sous-titres")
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
            fail(Self.describe(error))
        }
        #else
        fail(CaptionError.speechUnavailable.errorDescription ?? "Reconnaissance vocale indisponible.")
        #endif
    }

    private func didStartListening() {
        isListening = true
        state = .listening
        inputName = AudioHub.shared.inputName ?? AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName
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
        // v0.5 : la réinitialisation des services audio est gérée par AudioHub (micro recâblé pour tous).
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
        guard isListening else { return }
        // AudioHub recâble le micro (notification de configuration de AVAudioEngine) ; on met le nom à jour.
        inputName = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName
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

    func captionEngine(_ engine: any CaptionEngine, result: CaptionEngineResult) {
        guard engine === self.engine else { return }
        onRecognizedSpeech?(result)
        // v0.5 : la voix de synthèse de l'app (assistant) n'est pas sous-titrée.
        if !result.text.isEmpty, let isOwnVoice, isOwnVoice(result.text) {
            if !result.isFinal && merger == nil { transcript.clearVolatile() }
            return
        }
        if merger != nil {
            let words = result.words.isEmpty
                ? [TimedSpeech(text: result.text, start: result.start, end: result.end)]
                : result.words
            if result.isFinal {
                merger?.appleFinal(words, rangeEnd: result.end)
            } else {
                merger?.appleVolatile(words)
            }
            flushRefinement()
            return
        }
        let s = sessionTime(fromHub: result.start)
        let e = sessionTime(fromHub: result.end)
        if result.isFinal {
            transcript.commit(result.text, start: s, end: e)
        } else {
            transcript.setVolatile(result.text, start: s, end: e)
        }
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
        endRefinement(commit: true)
        fail(message)
    }
}

// MARK: - v0.5 voix : correction Whisper (fusion hybride)

extension CaptionService {
    /// Heure du micro partagé → secondes depuis le début de la séance de sous-titres.
    func sessionTime(fromHub t: Double) -> Double {
        guard let start = sessionStartUptime, t.isFinite else { return 0 }
        return max(0, t - start)
    }

    fileprivate func beginRefinement() {
        endRefinement(commit: true)
        refineSession += 1
        pendingRefinements = 0
        merger = HybridCaptionMerger()
        let session = refineSession
        // Second abonnement au micro, sans tampon : activité vocale (segments) et fenêtre audio récente.
        let client = AudioHub.Client(name: "correction", voiceProcessing: nil, keepsRecentAudio: true,
                                     onActivity: { [weak self] event in
                                         guard let self, self.refineSession == session else { return }
                                         self.handleActivity(event)
                                     })
        do {
            refineToken = try AudioHub.shared.attach(client)
        } catch {
            merger = nil
            return
        }
        isRefining = true
        refinedCount = 0
        keptAppleCount = 0
        refineTimer?.invalidate()
        refineTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.flushRefinement() }
        }
    }

    /// Fin de la correction : `commit` → le texte en attente garde la version d'Apple ; sinon il est jeté.
    fileprivate func endRefinement(commit: Bool) {
        refineTimer?.invalidate()
        refineTimer = nil
        if let token = refineToken {
            AudioHub.shared.detach(token)
            refineToken = nil
        }
        refineSession += 1
        pendingRefinements = 0
        if commit, var m = merger {
            for c in m.finishAll(now: AudioHub.shared.now) {
                transcript.commit(c.text, start: sessionTime(fromHub: c.start), end: sessionTime(fromHub: c.end))
            }
            transcript.clearVolatile()
        }
        merger = nil
        isRefining = false
    }

    private func handleActivity(_ event: SpeechActivityEvent) {
        guard merger != nil else { return }
        switch event {
        case .speechStarted(let at):
            _ = merger?.speechStarted(at: at)
        case .segment(let start, let end, _):
            if let id = merger?.speechEnded(start: start, end: end, now: AudioHub.shared.now) {
                requestRefinement(id: id, start: start, end: end)
            }
        case .discarded:
            merger?.discardOpenWindow()
        }
        flushRefinement()
    }

    private func requestRefinement(id: Int, start: Double, end: Double) {
        // Correction en retard (appareil lent) : on garde Apple plutôt que d'accumuler du retard.
        guard let refiner, refiner.isRefinementActive, pendingRefinements < 2 else {
            merger?.refinementFailed(id: id)
            keptAppleCount += 1
            return
        }
        let samples = AudioHub.shared.recentAudio(from: start, to: end)
        guard samples.count >= Int(AudioHubTapState.recentSampleRate * 0.3) else {
            merger?.refinementFailed(id: id)
            return
        }
        pendingRefinements += 1
        let session = refineSession
        Task { [weak self] in
            let text = await refiner.refine(samples)
            guard let self, self.refineSession == session else { return }
            self.pendingRefinements = max(0, self.pendingRefinements - 1)
            if let text {
                self.merger?.refined(id: id, text: text)
            } else {
                self.merger?.refinementFailed(id: id)
            }
            self.flushRefinement()
        }
    }

    /// Ajoute ce qui est prêt à la transcription et affiche le reste comme texte en cours.
    fileprivate func flushRefinement() {
        guard merger != nil else { return }
        let commits = merger?.flush(now: AudioHub.shared.now) ?? []
        for c in commits {
            transcript.commit(c.text, start: sessionTime(fromHub: c.start), end: sessionTime(fromHub: c.end))
        }
        if let d = merger?.display {
            transcript.setVolatile(d.text, start: sessionTime(fromHub: d.start), end: sessionTime(fromHub: d.end))
        } else {
            transcript.clearVolatile()
        }
        let refined = merger?.refinedCount ?? 0
        let kept = merger?.keptAppleCount ?? 0
        if refined != refinedCount { refinedCount = refined }
        if kept != keptAppleCount { keptAppleCount = kept }
    }
}

// MARK: - v0.5 : micro partagé (AudioHub) — plus de capture propre à chaque moteur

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

/// v0.5 — origine et continuité du flux envoyé à l'analyseur (fil audio, verrou). L'heure 0 de l'analyseur
/// correspond à l'heure (repère du hub) du premier tampon ; un trou (micro recâblé) est signalé à l'analyseur
/// par `bufferStartTime`, sans jamais chevaucher le tampon précédent.
final class AnalyzerFeedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var originTime: Double?
    private var nextSeconds: Double = 0

    var origin: Double? {
        lock.lock(); defer { lock.unlock() }
        return originTime
    }

    /// Heure de début (secondes depuis l'origine) du tampon de `frames` échantillons pris à `hubTime`.
    func startSeconds(hubTime: Double, frames: AVAudioFrameCount, sampleRate: Double) -> (seconds: Double, samples: Int64) {
        lock.lock(); defer { lock.unlock() }
        if originTime == nil { originTime = hubTime }
        let rate = sampleRate > 0 ? sampleRate : 16_000
        let desired = Int64(((hubTime - (originTime ?? hubTime)) * rate).rounded())
        let next = Int64((nextSeconds * rate).rounded())
        let start = max(desired, next)
        nextSeconds = Double(start + Int64(frames)) / rate
        return (Double(start) / rate, start)
    }
}

#if canImport(Speech)

// MARK: - Moteur iOS 26 : SpeechAnalyzer + SpeechTranscriber (ou DictationTranscriber)

@available(iOS 26.0, *)
@MainActor
final class AnalyzerCaptionEngine: CaptionEngine {
    enum Kind {
        /// SpeechTranscriber : le plus précis, appareils récents.
        case transcriber
        /// DictationTranscriber : compatible avec plus d'appareils (ponctuation, finalisations fréquentes).
        case dictation
    }

    private weak var delegate: CaptionEngineDelegate?
    private let kind: Kind
    private let voiceProcessing: Bool
    private let fastResults: Bool
    private let clientName: String
    private let clock = AnalyzerFeedClock()
    private var hubToken: AudioHubToken?
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private var stopped = false
    private var cancelled = false

    /// Mots que la reconnaissance doit savoir écrire (pris en compte par DictationTranscriber).
    static let contextualStrings = ["Nexus", "Nexus Vision"]

    init(delegate: CaptionEngineDelegate, kind: Kind, voiceProcessing: Bool, fastResults: Bool, clientName: String) {
        self.delegate = delegate
        self.kind = kind
        self.voiceProcessing = voiceProcessing
        self.fastResults = fastResults
        self.clientName = clientName
    }

    func start() async throws {
        delegate?.captionEngine(self, preparing: "Préparation du français…")
        let french = Locale(identifier: "fr-FR")
        let modules: [any SpeechModule]
        switch kind {
        case .transcriber:
            guard SpeechTranscriber.isAvailable else { throw CaptionError.modernUnavailable }
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: french) else {
                throw CaptionError.languageUnsupported
            }
            // v0.4 : volatils seulement. v0.5 : `fastResults` (fenêtre de contexte réduite, texte plus rapide)
            // quand Whisper corrige derrière ; sinon la précision prime.
            let reporting: Set<SpeechTranscriber.ReportingOption> = fastResults
                ? [.volatileResults, .fastResults]
                : [.volatileResults]
            let transcriber = SpeechTranscriber(locale: locale,
                                                transcriptionOptions: [],
                                                reportingOptions: reporting,
                                                attributeOptions: [.audioTimeRange])
            modules = [transcriber]
            resultsTask = Task { [weak self] in
                do {
                    for try await result in transcriber.results {
                        self?.deliver(text: result.text, range: result.range, isFinal: result.isFinal)
                    }
                } catch {
                    self?.resultsFailed(error)
                }
            }
        case .dictation:
            guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: french) else {
                throw CaptionError.languageUnsupported
            }
            let dictation = DictationTranscriber(locale: locale,
                                                 contentHints: [],
                                                 transcriptionOptions: [.punctuation],
                                                 reportingOptions: [.volatileResults, .frequentFinalization],
                                                 attributeOptions: [.audioTimeRange])
            modules = [dictation]
            resultsTask = Task { [weak self] in
                do {
                    for try await result in dictation.results {
                        self?.deliver(text: result.text, range: result.range, isFinal: result.isFinal)
                    }
                } catch {
                    self?.resultsFailed(error)
                }
            }
        }
        try await ensureAssets(for: modules)
        guard !stopped else { return }

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
            throw CaptionError.audioFormat
        }
        // v0.5 : modèle gardé en mémoire pour la durée de l'app (redémarrage des sous-titres sans rechargement),
        // priorité « utilisateur » (le texte doit suivre la parole).
        let analyzer = SpeechAnalyzer(modules: modules,
                                      options: SpeechAnalyzer.Options(priority: .userInitiated,
                                                                      modelRetention: .processLifetime))
        self.analyzer = analyzer
        let context = AnalysisContext()
        context.contextualStrings[.general] = Self.contextualStrings
        try? await analyzer.setContext(context)
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.continuation = continuation

        try? await analyzer.prepareToAnalyze(in: format)
        guard !stopped else { return }
        try await analyzer.start(inputSequence: stream)
        hubToken = try AudioHub.shared.attach(AudioHub.Client(
            name: clientName,
            voiceProcessing: voiceProcessing ? true : (clientName == "sous-titres" ? false : nil),
            onBuffer: Self.makeFeeder(format: format, continuation: continuation, clock: clock),
            onLevel: { [weak self] rms in
                guard let self else { return }
                self.delegate?.captionEngine(self, level: rms)
            },
            onStopped: { [weak self] message in
                self?.hubStopped(message)
            }))
    }

    func stopCapture() {
        if let hubToken {
            AudioHub.shared.detach(hubToken)
            self.hubToken = nil
        }
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        progressTask?.cancel()
        stopCapture()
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
        stopCapture()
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

    private func ensureAssets(for modules: [any SpeechModule]) async throws {
        let status = await AssetInventory.status(forModules: modules)
        switch status {
        case .installed:
            return
        case .unsupported:
            throw CaptionError.languageUnsupported
        default:
            break
        }
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: modules) else { return }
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

    private func deliver(text: AttributedString, range: CMTimeRange, isFinal: Bool) {
        guard !cancelled else { return }
        let origin = clock.origin ?? AudioHub.shared.now
        let rangeStart = CMTimeGetSeconds(range.start)
        let rangeEnd = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
        let s = rangeStart.isFinite ? origin + rangeStart : origin
        let e = rangeEnd.isFinite ? origin + rangeEnd : s
        let words = Self.timedWords(text, origin: origin)
        let result = CaptionEngineResult(text: String(text.characters), start: s, end: max(s, e),
                                         isFinal: isFinal, words: words)
        delegate?.captionEngine(self, result: result)
    }

    /// Mots horodatés (attribut `audioTimeRange` de chaque morceau du texte) ; la ponctuation sans heure est
    /// collée au mot précédent.
    private static func timedWords(_ text: AttributedString, origin: Double) -> [TimedSpeech] {
        var out: [TimedSpeech] = []
        for run in text.runs {
            let piece = String(text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            if let timeRange = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] {
                let s = CMTimeGetSeconds(timeRange.start)
                let e = CMTimeGetSeconds(CMTimeRangeGetEnd(timeRange))
                if s.isFinite, e.isFinite {
                    out.append(TimedSpeech(text: piece, start: origin + s, end: origin + e))
                    continue
                }
            }
            guard !out.isEmpty else { continue }
            let glue = piece.first.map { ",.;:!?…)»".contains($0) } ?? false
            out[out.count - 1].text += glue ? piece : " " + piece
        }
        return out
    }

    private func resultsFailed(_ error: Error) {
        guard !stopped, !cancelled else { return }
        if error is CancellationError { return }
        delegate?.captionEngineFailed(self, message: "La transcription s'est arrêtée : \(CaptionService.describe(error))")
    }

    private func hubStopped(_ message: String) {
        hubToken = nil
        guard !stopped else { return }
        delegate?.captionEngineFailed(self, message: message)
    }

    nonisolated private static func makeFeeder(format: AVAudioFormat,
                                               continuation: AsyncStream<AnalyzerInput>.Continuation,
                                               clock: AnalyzerFeedClock)
        -> @Sendable (AVAudioPCMBuffer, Double) -> Void {
        let converter = CaptionBufferConverter(outputFormat: format)
        return { buffer, hubTime in
            guard let converted = converter.convert(buffer) else { return }
            let rate = converted.format.sampleRate
            let start = clock.startSeconds(hubTime: hubTime, frames: converted.frameLength, sampleRate: rate)
            let time = CMTime(value: start.samples, timescale: CMTimeScale(max(1, rate.rounded())))
            continuation.yield(AnalyzerInput(buffer: converted, bufferStartTime: time))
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
    private let voiceProcessing: Bool
    private let clientName: String
    private var hubToken: AudioHubToken?
    private let box = CaptionRequestBox()
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var policy: CaptionRotationPolicy
    private var tick: Timer?
    private var consecutiveFailures = 0
    private var stopped = false

    init(delegate: CaptionEngineDelegate, voiceProcessing: Bool, clientName: String) {
        self.delegate = delegate
        self.voiceProcessing = voiceProcessing
        self.clientName = clientName
        self.policy = CaptionRotationPolicy(now: ProcessInfo.processInfo.systemUptime)
    }

    /// v0.5 : repère du micro partagé (secondes « uptime »).
    private func now() -> Double {
        ProcessInfo.processInfo.systemUptime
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
            hubToken = try AudioHub.shared.attach(AudioHub.Client(
                name: clientName,
                voiceProcessing: voiceProcessing ? true : (clientName == "sous-titres" ? false : nil),
                onBuffer: Self.makeAppender(box),
                onLevel: { [weak self] rms in
                    guard let self else { return }
                    self.delegate?.captionEngine(self, level: rms)
                },
                onRestart: { [weak self] in
                    self?.configurationChanged()
                },
                onStopped: { [weak self] message in
                    guard let self else { return }
                    self.hubToken = nil
                    guard !self.stopped else { return }
                    self.delegate?.captionEngineFailed(self, message: message)
                }))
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
        detachHub()
    }

    private func detachHub() {
        if let hubToken {
            AudioHub.shared.detach(hubToken)
            self.hubToken = nil
        }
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
        delegate?.captionEngine(self, result: CaptionEngineResult(text: policy.text, start: policy.segmentStart,
                                                                  end: policy.segmentEnd, isFinal: true, words: []))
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
            delegate?.captionEngine(self, result: CaptionEngineResult(text: policy.text, start: policy.segmentStart,
                                                                      end: policy.segmentEnd, isFinal: false, words: []))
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

    /// Micro recâblé par AudioHub : le format d'entrée a pu changer → nouvelle requête.
    private func configurationChanged() {
        guard !stopped else { return }
        finalizeCurrent()
        restartRequest()
    }

    private func shutDown(finalize: Bool) {
        guard !stopped else { return }
        tick?.invalidate()
        tick = nil
        detachHub()
        if finalize { finalizeCurrent() }
        stopped = true
        generation += 1
        task?.cancel()
        task = nil
        box.replace(with: nil)?.endAudio()
    }

    // MARK: Fabriques non isolées (appelées hors du fil principal)

    nonisolated private static func makeAppender(_ box: CaptionRequestBox) -> @Sendable (AVAudioPCMBuffer, Double) -> Void {
        return { buffer, _ in box.append(buffer) }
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
