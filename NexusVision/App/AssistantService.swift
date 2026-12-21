//
//  AssistantService.swift
//  Nexus Vision v0.5 — voix
//
//  Assistant vocal permanent, entièrement sur l'appareil :
//   • écoute le mot « Nexus » dans la transcription locale (NexusCore `WakeWordMatcher`, tolérant :
//     « Nexusse », « Next us »…), ou un appui « parler » (bouton maintenu, pincement pouce-majeur tenu,
//     raccourci clavier branché par un autre lot via `startPushToTalk()` / `stopPushToTalk()`) ;
//   • capte la demande jusqu'au silence (NexusCore `RequestEndPolicy`) ;
//   • exécute d'abord les commandes déterministes (lire le texte, sous-titres, navigateur, sélection,
//     minuteur…) — `VoiceCommandParser` ; sinon interroge l'IA locale avec un contexte BORNÉ (objets suivis,
//     sélection, regard, texte lu à la demande, fin des sous-titres s'ils tournent, image de la caméra si le
//     moteur l'accepte) — `AssistantPrompting` ;
//   • répond à voix haute (meilleure voix française installée), phrase par phrase, interruptible
//     (« Nexus, stop », « stop », appui, geste). Sa propre voix n'est ni sous-titrée ni prise pour une demande.
//  Vie privée : consentement au premier usage, témoin visible tant que le micro est ouvert, rien n'est
//  enregistré (texte en RAM, effacé en arrière-plan), aucune distinction ni identification des voix, aucun
//  réseau. Ne fonctionne qu'app ouverte (iOS coupe le micro en arrière-plan).
//  Micro : celui des sous-titres s'ils tournent (aucun second moteur), sinon son propre moteur de
//  reconnaissance sur le micro partagé (`AudioHub`).
//

import Foundation
import Combine
import UIKit
import AVFoundation
import CoreGraphics
import NexusCore
#if canImport(Speech)
import Speech
#endif

@MainActor
final class AssistantService: ObservableObject {

    enum Phase: Equatable {
        case off
        /// Autorisations, moteur de reconnaissance en préparation.
        case starting
        /// Micro ouvert, attend « Nexus ».
        case listening
        /// Demande en cours de dictée (`manual` : appui maintenu).
        case capturing(manual: Bool)
        /// Réponse en préparation (lecture du texte, IA locale).
        case thinking
        case speaking
        case failed(String)
    }

    /// Dernier échange affiché dans la bulle.
    struct Exchange: Identifiable, Equatable {
        let id: Int
        var request: String
        var reply: String
        var isStreaming: Bool
        /// Commande exécutée sans l'IA.
        var isCommand: Bool
    }

    // MARK: État publié

    @Published private(set) var phase: Phase = .off
    /// Texte de la demande en cours de dictée.
    @Published private(set) var liveRequest = ""
    @Published private(set) var exchange: Exchange?
    /// Message court (erreur, information).
    @Published private(set) var notice: String?
    /// Avancement du geste « parler » (0…1).
    @Published private(set) var talkProgress: Double = 0
    /// L'écoute passe par les sous-titres (sinon par le moteur propre de l'assistant).
    @Published private(set) var listensThroughCaptions = false
    @Published var showsConsent = false
    @Published private(set) var hasConsent: Bool

    // MARK: Préférences (persistées — jamais le texte)

    /// Écouter dès l'ouverture de l'app (après le premier consentement).
    @Published var listenOnLaunch: Bool {
        didSet { defaults.set(listenOnLaunch, forKey: Keys.onLaunch) }
    }
    @Published var speaksAnswers: Bool {
        didSet {
            defaults.set(speaksAnswers, forKey: Keys.speaks)
            if !speaksAnswers { stopSpeaking() }
        }
    }
    /// Joindre l'image de la caméra à la question (seulement si l'IA locale sait lire une image).
    @Published var sendsCameraImage: Bool {
        didSet { defaults.set(sendsCameraImage, forKey: Keys.image) }
    }
    /// Pincement pouce-majeur maintenu = parler.
    @Published var talkGestureEnabled: Bool {
        didSet {
            defaults.set(talkGestureEnabled, forKey: Keys.gesture)
            if !talkGestureEnabled { endTalkGesture() }
        }
    }

    // MARK: Branchements (AppModel)

    /// Objets suivis, sélection, objet regardé, fin des sous-titres (sans image).
    var contextProvider: (() -> AssistantSceneContext)?
    /// Lecture (OCR) de toute l'image ; rappel sur n'importe quelle file, nil si aucun texte.
    var textReader: ((@escaping (String?) -> Void) -> Void)?
    /// Image courante de la caméra (≤ 1280 px) ; rappel sur n'importe quelle file, nil si indisponible.
    var imageProvider: ((@escaping (CGImage?) -> Void) -> Void)?
    /// IA locale (moteur de AnswerService).
    var engineProvider: (() -> (any AnswerEngine)?)?
    var onCaptions: ((Bool) -> Void)?
    /// Navigateur (lot navigateur) : nil = ouvrir, sinon rechercher.
    var onOpenBrowser: ((String?) -> Void)?
    /// Sélection par nom (nil : l'objet regardé ou visé) ; renvoie le nom sélectionné, nil si rien.
    var onSelect: ((String?) -> String?)?
    var onClearSelection: (() -> Void)?
    /// Assistant à règles existant (minuteur, pause…) : réponse et vrai si elle a déjà été dite.
    var onRuleCommand: ((String) -> (reply: String?, spoken: Bool))?
    /// v0.5 intégration — commandes système (accueil, applis, suggestion acceptée…) : vrai si prise.
    var onSystemCommand: ((String) -> Bool)?
    /// v0.5 intégration — quelqu'un parle (aucun contenu transmis) : alimente la suggestion « sous-titres ».
    var onSpeechHeard: (() -> Void)?
    /// Vrai pendant la dictée d'une question (le mot d'éveil est ignoré).
    var isWakeSuppressed: (() -> Bool)?

    /// Sous-titres : si leur moteur tourne, l'assistant écoute à travers lui.
    weak var captions: CaptionService? {
        didSet { subscribeCaptions() }
    }

    var isOn: Bool {
        switch phase {
        case .off, .failed: return false
        default: return true
        }
    }

    var isCapturing: Bool {
        if case .capturing = phase { return true }
        return false
    }

    // MARK: Interne

    private enum Keys {
        static let consent = "nexus.voice.assistant.consent.v1"
        static let onLaunch = "nexus.voice.assistant.onLaunch.v1"
        static let speaks = "nexus.voice.assistant.speaks.v1"
        static let image = "nexus.voice.assistant.image.v1"
        static let gesture = "nexus.voice.assistant.gesture.v1"
    }

    private enum Tuning {
        static let answerTokens = 260
        static let readTextTimeout = 3.0
        static let imageTimeout = 2.0
        static let echoGuard = 0.8
        static let bubbleLinger = 14.0
        static let maxReadAloud = 700
    }

    private let defaults = UserDefaults.standard
    private let matcher = WakeWordMatcher()
    private let parser = VoiceCommandParser()
    private let synthesizer = AVSpeechSynthesizer()
    private let speechDelegate = AssistantSpeechDelegate()
    private var voice: AVSpeechSynthesisVoice?
    private var talkTracker = TalkGestureTracker()

    private var sessionGeneration = 0
    private var ownEngine: (any CaptionEngine)?
    private var ownEngineStarting = false
    private var captionsCancellable: AnyCancellable?

    private var capture: WakeRequestCapture?
    private var policy: RequestEndPolicy?
    private var captureTimer: Timer?
    /// Tout mot dont le milieu est avant cette heure (repère du micro) a déjà servi.
    private var consumedUntil: Double = -.infinity
    private var lastResultEnd: Double = 0
    /// Énoncé en cours (non finalisé), pour un appui « parler » au milieu d'une phrase.
    private var currentUtterance = ""
    /// Après la voix de synthèse : courte garde contre son écho.
    private var echoGuardUntil: Double = 0
    /// Lancé par un appui alors que l'assistant était éteint : il se rééteint après la réponse.
    private var returnsToOffAfterRequest = false
    private var wasOnBeforeBackground = false

    private var history = AnswerHistory(maxExchanges: 3)
    private var answerTask: Task<Void, Never>?
    private var nextExchangeID = 0
    private var lastAnswer: String?
    /// Texte dit (ou en cours) pour reconnaître l'écho de la synthèse.
    private var spokenText = ""
    private var pendingUtterances = Set<ObjectIdentifier>()
    private var answerStreaming = false
    /// La voix a été coupée pendant la réponse en cours : la suite s'affiche sans être dite.
    private var answerMuted = false
    private var bubbleTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    init() {
        let d = UserDefaults.standard
        hasConsent = d.bool(forKey: Keys.consent)
        listenOnLaunch = (d.object(forKey: Keys.onLaunch) as? Bool) ?? false
        speaksAnswers = (d.object(forKey: Keys.speaks) as? Bool) ?? true
        sendsCameraImage = (d.object(forKey: Keys.image) as? Bool) ?? true
        talkGestureEnabled = (d.object(forKey: Keys.gesture) as? Bool) ?? true
        voice = Self.bestFrenchVoice()
        speechDelegate.owner = self
        synthesizer.delegate = speechDelegate
        installObservers()
    }

    // MARK: - API publique

    /// Bouton / raccourci : allume ou éteint l'écoute permanente.
    func toggleListening() {
        if isOn {
            stop()
        } else {
            guard ensureConsent() else { return }
            returnsToOffAfterRequest = false
            start()
        }
    }

    /// Appui « parler » (bouton maintenu, geste, raccourci) : écoute la demande jusqu'au relâchement.
    func startPushToTalk() {
        guard ensureConsent() else { return }
        if !isOn {
            returnsToOffAfterRequest = true
            start()
        }
        switch phase {
        case .speaking:
            cancelAnswer()
            stopSpeaking()
        case .thinking:
            cancelAnswer()
        case .capturing(manual: true):
            return
        default:
            break
        }
        beginCapture(mode: .manual, utterance: currentUtterance, utteranceIsFinal: false)
    }

    func stopPushToTalk() {
        guard case .capturing(manual: true) = phase else { return }
        policy?.released(now: AudioHub.shared.now)
    }

    /// Démarrage automatique (préférence « Écouter dès l'ouverture »), jamais sans consentement.
    func startIfPreferred() {
        guard listenOnLaunch, hasConsent, !isOn else { return }
        returnsToOffAfterRequest = false
        start()
    }

    func acceptConsent() {
        hasConsent = true
        defaults.set(true, forKey: Keys.consent)
        showsConsent = false
        returnsToOffAfterRequest = false
        start()
    }

    func declineConsent() {
        showsConsent = false
    }

    /// Retire le consentement : l'assistant s'éteint et redemandera.
    func revokeConsent() {
        stop()
        hasConsent = false
        defaults.set(false, forKey: Keys.consent)
        listenOnLaunch = false
    }

    /// Fait taire la voix (la réponse reste affichée et continue de s'écrire, sans être dite).
    func stopSpeaking() {
        if answerStreaming { answerMuted = true }
        let wasSpeaking = synthesizer.isSpeaking || !pendingUtterances.isEmpty
        pendingUtterances.removeAll()
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        guard wasSpeaking else { return }
        echoGuardUntil = AudioHub.shared.now + Tuning.echoGuard
        if case .speaking = phase {
            if answerStreaming {
                phase = .thinking
            } else {
                afterReply()
            }
        }
    }

    func dismissBubble() {
        bubbleTask?.cancel()
        exchange = nil
        notice = nil
    }

    /// Geste « parler » : à appeler à chaque image analysée (mains suivies).
    func handleHands(_ hands: [TrackedHand], now: Double) {
        guard talkGestureEnabled, hasConsent else {
            if talkProgress != 0 { talkProgress = 0 }
            return
        }
        let event = talkTracker.update(hands: hands, now: now)
        let progress = (talkTracker.progress * 10).rounded() / 10
        if progress != talkProgress { talkProgress = progress }
        switch event {
        case .began?:
            startPushToTalk()
        case .ended?:
            stopPushToTalk()
        case nil:
            break
        }
    }

    // MARK: - Écoute

    private func ensureConsent() -> Bool {
        guard hasConsent else {
            showsConsent = true
            return false
        }
        return true
    }

    private func start() {
        sessionGeneration += 1
        notice = nil
        phase = .starting
        consumedUntil = AudioHub.shared.now
        updateSource()
    }

    /// Tout est coupé ; la conversation reste en mémoire jusqu'à l'arrière-plan.
    func stop() {
        sessionGeneration += 1
        finishCapture(deliver: false, quiet: true)
        cancelAnswer()
        stopSpeaking()
        stopOwnEngine()
        endTalkGesture()
        listensThroughCaptions = false
        liveRequest = ""
        returnsToOffAfterRequest = false
        phase = .off
    }

    private func fail(_ message: String) {
        stop()
        notice = message
        phase = .failed(message)
    }

    private func subscribeCaptions() {
        // `@Published` émet avant l'affectation : livraison au tour suivant du fil principal, état relu.
        captionsCancellable = captions?.$isListening
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { _ = self?.updateSource() }
            }
    }

    /// Choisit la source de reconnaissance : les sous-titres s'ils tournent, sinon le moteur propre.
    private func updateSource() {
        guard isOn else { return }
        if captions?.providesRecognition == true {
            stopOwnEngine()
            listensThroughCaptions = true
            if phase == .starting { phase = .listening }
        } else {
            listensThroughCaptions = false
            if ownEngine == nil && !ownEngineStarting { startOwnEngine() }
        }
    }

    private func startOwnEngine() {
        #if canImport(Speech)
        ownEngineStarting = true
        let gen = sessionGeneration
        Task { [weak self] in
            let micGranted = await CaptionService.requestMicrophonePermission()
            var speechGranted = false
            if micGranted { speechGranted = await CaptionService.requestSpeechPermission() }
            guard let self else { return }
            guard self.sessionGeneration == gen, self.isOn else {
                self.ownEngineStarting = false
                return
            }
            guard micGranted else {
                self.ownEngineStarting = false
                self.fail("Micro refusé : autorisez-le dans Réglages › Nexus Vision pour parler à l'assistant.")
                return
            }
            guard speechGranted else {
                self.ownEngineStarting = false
                self.fail("Reconnaissance vocale refusée : autorisez-la dans Réglages › Nexus Vision (elle reste sur l'appareil).")
                return
            }
            var started: (any CaptionEngine)?
            var problem: String?
            if #available(iOS 26.0, *) {
                let kind: AnalyzerCaptionEngine.Kind = SpeechTranscriber.isAvailable ? .transcriber : .dictation
                let modern = AnalyzerCaptionEngine(delegate: self, kind: kind, voiceProcessing: true,
                                                   fastResults: false, clientName: "assistant")
                self.ownEngine = modern
                do {
                    try await modern.start()
                    started = modern
                } catch {
                    modern.cancel()
                    if self.ownEngine === modern { self.ownEngine = nil }
                    problem = CaptionService.describe(error)
                }
            }
            if started == nil, self.sessionGeneration == gen, self.isOn {
                let legacy = LegacyCaptionEngine(delegate: self, voiceProcessing: true, clientName: "assistant")
                self.ownEngine = legacy
                do {
                    try await legacy.start()
                    started = legacy
                } catch {
                    legacy.cancel()
                    if self.ownEngine === legacy { self.ownEngine = nil }
                    problem = CaptionService.describe(error)
                }
            }
            self.ownEngineStarting = false
            guard self.sessionGeneration == gen, self.isOn else {
                started?.cancel()
                if let started, self.ownEngine === started { self.ownEngine = nil }
                return
            }
            guard started != nil else {
                self.fail(problem ?? "Reconnaissance vocale indisponible.")
                return
            }
            if self.phase == .starting { self.phase = .listening }
            // Les sous-titres ont pu démarrer entre-temps.
            self.updateSource()
        }
        #else
        fail("Reconnaissance vocale indisponible.")
        #endif
    }

    private func stopOwnEngine() {
        let engine = ownEngine
        ownEngine = nil
        engine?.cancel()
    }

    /// Résultat de reconnaissance (moteur propre ou sous-titres), repère du micro partagé.
    func handleRecognized(_ result: CaptionEngineResult, fromCaptions: Bool) {
        guard isOn, fromCaptions == listensThroughCaptions else { return }
        lastResultEnd = max(lastResultEnd, result.end)
        let fresh = freshText(result)
        currentUtterance = result.isFinal ? "" : fresh
        guard !fresh.isEmpty || isCapturing else { return }
        if !fresh.isEmpty && phase != .speaking { onSpeechHeard?() } // v0.5 intégration
        let now = AudioHub.shared.now

        switch phase {
        case .speaking:
            // Seule une vraie demande d'arrêt compte pendant que l'app parle (pas son propre écho).
            if SpeechEchoFilter.isBargeIn(heard: fresh, spoken: spokenText, parser: parser, matcher: matcher) {
                consumedUntil = max(consumedUntil, result.end)
                cancelAnswer()
                stopSpeaking()
                afterReply()
            }
        case .thinking:
            if let match = matcher.match(in: fresh), isStop(parser.parse(match.remainder)) {
                consumedUntil = max(consumedUntil, result.end)
                cancelAnswer()
                afterReply()
            }
        case .listening:
            if isWakeSuppressed?() == true { return }
            if now < echoGuardUntil, SpeechEchoFilter.isLikelyEcho(heard: fresh, spoken: spokenText) { return }
            guard matcher.match(in: fresh) != nil else { return }
            beginCapture(mode: .wakeWord, utterance: fresh, utteranceIsFinal: result.isFinal)
        case .capturing:
            guard var c = capture else { return }
            let before = c.text
            if result.isFinal { c.final(fresh) } else { c.volatile(fresh) }
            capture = c
            if c.text != before {
                policy?.textChanged(now: now)
                liveRequest = c.text
            }
        case .off, .starting, .failed:
            break
        }
    }

    /// Mots pas encore utilisés (une demande traitée ne redéclenche pas le mot d'éveil).
    private func freshText(_ result: CaptionEngineResult) -> String {
        if result.words.isEmpty {
            return result.end > consumedUntil ? CaptionText.clean(result.text) : ""
        }
        return TimedSpeech.joined(result.words.filter { $0.mid > consumedUntil })
    }

    private func isStop(_ intent: VoiceIntent) -> Bool {
        intent == .stopSpeaking || intent == .stopListening
    }

    // MARK: - Demande

    private func beginCapture(mode: WakeRequestCapture.Mode, utterance: String, utteranceIsFinal: Bool) {
        bubbleTask?.cancel()
        let now = AudioHub.shared.now
        let c = WakeRequestCapture(mode: mode, utterance: utterance, utteranceIsFinal: utteranceIsFinal,
                                   matcher: matcher)
        capture = c
        var p = RequestEndPolicy(now: now)
        if !c.isEmpty { p.textChanged(now: now) }
        policy = p
        liveRequest = c.text
        notice = nil
        phase = .capturing(manual: mode == .manual)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        captureTimer?.invalidate()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.checkCaptureEnd() }
        }
        RunLoop.main.add(timer, forMode: .common)
        captureTimer = timer
    }

    private func checkCaptureEnd() {
        guard case .capturing(let manual) = phase, let c = capture, let p = policy else {
            captureTimer?.invalidate()
            captureTimer = nil
            return
        }
        // Moteur pas encore prêt (appui pendant le démarrage) : on attend qu'il écoute.
        if ownEngineStarting && !listensThroughCaptions { return }
        switch p.decide(now: AudioHub.shared.now, hasText: !c.isEmpty,
                        speechActive: AudioHub.shared.isSpeechActive, manual: manual) {
        case .wait:
            break
        case .finish:
            finishCapture(deliver: true, quiet: false)
        case .cancel:
            finishCapture(deliver: false, quiet: false)
        }
    }

    private func finishCapture(deliver: Bool, quiet: Bool) {
        captureTimer?.invalidate()
        captureTimer = nil
        guard let c = capture else { return }
        capture = nil
        policy = nil
        consumedUntil = max(consumedUntil, lastResultEnd)
        currentUtterance = ""
        let text = c.text
        liveRequest = ""
        guard !quiet else { return }
        if deliver && !text.isEmpty {
            handleRequest(text)
        } else {
            notice = "Je n'ai rien entendu."
            scheduleBubbleHide()
            afterReply()
        }
    }

    private func handleRequest(_ text: String) {
        let intent = parser.parse(text)
        nextExchangeID += 1
        exchange = Exchange(id: nextExchangeID, request: text, reply: "", isStreaming: false, isCommand: true)
        // v0.5 intégration : les commandes système passent avant l'assistant à règles et l'IA locale
        // (les intentions propres à l'assistant — lire, sous-titres, navigateur, stop — restent prioritaires).
        switch intent {
        case .question, .ruleCommand:
            if let onSystemCommand, onSystemCommand(text) {
                reply("D'accord.", speak: false)
                return
            }
        default:
            break
        }
        switch intent {
        case .empty:
            exchange = nil
            afterReply()
        case .stopSpeaking:
            exchange = nil
            stopSpeaking()
            afterReply()
        case .stopListening:
            reply("D'accord, je n'écoute plus.", speak: false)
            stop()
        case .readText:
            readTextAloud()
        case .captions(let on):
            if let onCaptions {
                onCaptions(on)
                reply(on ? "Sous-titres activés." : "Sous-titres coupés.")
            } else {
                reply("Les sous-titres ne sont pas disponibles ici.")
            }
        case .openBrowser(let query):
            if let onOpenBrowser {
                onOpenBrowser(query)
                reply(query.map { "Je cherche « \($0) »." } ?? "J'ouvre le navigateur.")
            } else {
                reply("Le navigateur n'est pas disponible dans cette version.")
            }
        case .select(let target):
            if let name = onSelect?(target) {
                reply("\(name) sélectionné.")
            } else if let target {
                reply("Je ne vois pas « \(target) » parmi les objets repérés.")
            } else {
                reply("Regarde ou vise l'objet à sélectionner, puis redemande.")
            }
        case .clearSelection:
            onClearSelection?()
            reply("Sélection effacée.")
        case .repeatLast:
            if let lastAnswer {
                reply(lastAnswer)
            } else {
                reply("Je n'ai encore rien dit.")
            }
        case .ruleCommand(let command):
            let answer = onRuleCommand?(command)
            reply(answer?.reply ?? "D'accord.", speak: !(answer?.spoken ?? false))
        case .question(let question):
            ask(question)
        }
    }

    /// Réponse immédiate (commande) : affichée, dite si la voix est activée.
    private func reply(_ text: String, speak: Bool = true) {
        if var e = exchange {
            e.reply = text
            e.isStreaming = false
            exchange = e
        }
        lastAnswer = text
        if speak && speaksAnswers && enqueueSpeech(text) {
            phase = .speaking
        } else {
            afterReply()
        }
        scheduleBubbleHide()
    }

    private func readTextAloud() {
        guard let textReader else {
            reply("La lecture du texte n'est pas disponible ici.")
            return
        }
        phase = .thinking
        updateExchange(reply: "Lecture du texte…", streaming: true)
        let gen = sessionGeneration
        answerTask = Task { [weak self] in
            let text = await Self.awaitCallback(timeout: Tuning.readTextTimeout, textReader)
            guard let self, self.sessionGeneration == gen, self.phase == .thinking else { return }
            if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let spoken = AssistantPrompting.bounded(CaptionText.clean(text), max: Tuning.maxReadAloud, keepEnd: false)
                self.reply(spoken)
            } else {
                self.reply("Je ne vois pas de texte lisible. Approche le texte de la caméra.")
            }
        }
    }

    private func ask(_ question: String) {
        guard let engine = engineProvider?() else {
            reply("L'IA locale n'est pas disponible.")
            return
        }
        let availability = engine.availability()
        guard availability.isAvailable else {
            reply(availability.message ?? "L'IA locale n'est pas disponible pour le moment.")
            return
        }
        phase = .thinking
        if var e = exchange {
            e.isCommand = false
            e.isStreaming = true
            exchange = e
        }
        spokenText = ""
        answerStreaming = true
        answerMuted = false
        let gen = sessionGeneration
        let wantsImage = sendsCameraImage && engine.acceptsImages
        answerTask = Task { [weak self] in
            guard let self else { return }
            var context = self.contextProvider?() ?? .empty
            if AssistantPrompting.needsReadText(question), let reader = self.textReader {
                context.readText = await Self.awaitCallback(timeout: Tuning.readTextTimeout, reader)
            }
            var image: CGImage?
            if wantsImage, let provider = self.imageProvider {
                image = await Self.awaitCallback(timeout: Tuning.imageTimeout, provider)
            }
            context.hasImage = image != nil
            guard self.sessionGeneration == gen, !Task.isCancelled else { return }
            let prompt = AssistantPrompting.prompt(question: question, context: context, history: self.history)
            var accumulated = ""
            var consumed = 0
            do {
                for try await chunk in engine.stream(prompt: prompt, image: image, maxTokens: Tuning.answerTokens) {
                    guard self.sessionGeneration == gen, !Task.isCancelled else { return }
                    // Contrat : texte cumulé ; un moteur qui enverrait des morceaux est aussi accepté.
                    if chunk.hasPrefix(accumulated) { accumulated = chunk } else { accumulated += chunk }
                    self.updateExchange(reply: AssistantPrompting.speakable(accumulated), streaming: true)
                    let ready = AssistantPrompting.spokenSentences(from: accumulated, consumed: consumed, final: false)
                    consumed = ready.consumed
                    for sentence in ready.sentences { self.speakDuringAnswer(sentence) }
                }
                guard self.sessionGeneration == gen, !Task.isCancelled else { return }
                let rest = AssistantPrompting.spokenSentences(from: accumulated, consumed: consumed, final: true)
                for sentence in rest.sentences { self.speakDuringAnswer(sentence) }
                self.answerFinished(question: question, answer: AssistantPrompting.speakable(accumulated))
            } catch {
                guard self.sessionGeneration == gen, !Task.isCancelled else { return }
                if engine.isContextOverflow(error) { self.history.clear() }
                self.answerStreaming = false
                self.reply("Je n'ai pas pu répondre : \(engine.describe(error))")
            }
        }
    }

    private func speakDuringAnswer(_ sentence: String) {
        guard speaksAnswers, !answerMuted else { return }
        if enqueueSpeech(sentence) { phase = .speaking }
    }

    private func answerFinished(question: String, answer: String) {
        answerStreaming = false
        let final = answer.isEmpty ? "Je n'ai pas de réponse." : answer
        updateExchange(reply: final, streaming: false)
        lastAnswer = final
        if !answer.isEmpty { history.append(question: question, answer: answer) }
        scheduleBubbleHide()
        if pendingUtterances.isEmpty { afterReply() }
    }

    private func cancelAnswer() {
        answerTask?.cancel()
        answerTask = nil
        answerStreaming = false
        if var e = exchange, e.isStreaming {
            e.isStreaming = false
            exchange = e
        }
    }

    private func updateExchange(reply: String, streaming: Bool) {
        guard var e = exchange else { return }
        e.reply = reply
        e.isStreaming = streaming
        exchange = e
    }

    /// Fin d'une réponse (ou d'une demande vide) : retour à l'écoute, ou extinction après un appui isolé.
    private func afterReply() {
        guard isOn else { return }
        if case .capturing = phase { return }
        if answerStreaming || !pendingUtterances.isEmpty { return }
        if returnsToOffAfterRequest {
            stop()
        } else {
            phase = .listening
        }
    }

    private func scheduleBubbleHide() {
        bubbleTask?.cancel()
        bubbleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Tuning.bubbleLinger * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            guard !self.isCapturing, self.phase != .thinking, self.phase != .speaking else { return }
            self.exchange = nil
            self.notice = nil
        }
    }

    // MARK: - Voix

    /// Met une phrase dans la file de la synthèse ; faux si rien n'est dit.
    @discardableResult
    private func enqueueSpeech(_ text: String) -> Bool {
        let clean = AssistantPrompting.speakable(text)
        guard !clean.isEmpty else { return false }
        let utterance = AVSpeechUtterance(string: clean)
        utterance.voice = voice ?? AVSpeechSynthesisVoice(language: "fr-FR")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.02
        spokenText = CaptionText.join(spokenText, clean)
        if spokenText.count > 1200 { spokenText = String(spokenText.suffix(1200)) }
        pendingUtterances.insert(ObjectIdentifier(utterance))
        synthesizer.speak(utterance)
        return true
    }

    fileprivate func utteranceEnded(_ id: ObjectIdentifier) {
        guard pendingUtterances.remove(id) != nil else { return }
        guard pendingUtterances.isEmpty else { return }
        echoGuardUntil = AudioHub.shared.now + Tuning.echoGuard
        consumedUntil = max(consumedUntil, lastResultEnd)
        if case .speaking = phase {
            if answerStreaming {
                phase = .thinking
            } else {
                afterReply()
            }
        }
    }

    /// Vrai si `text` entendu par le micro est la voix de l'assistant (non sous-titrée).
    func isOwnVoice(_ text: String) -> Bool {
        let speaking = synthesizer.isSpeaking || !pendingUtterances.isEmpty
        guard speaking || AudioHub.shared.now < echoGuardUntil else { return false }
        return SpeechEchoFilter.isLikelyEcho(heard: text, spoken: spokenText)
    }

    static func bestFrenchVoice() -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            voice.language.hasPrefix("fr")
                && !voice.voiceTraits.contains(.isNoveltyVoice)
                && !voice.voiceTraits.contains(.isPersonalVoice)
        }
        func rank(_ v: AVSpeechSynthesisVoice) -> Int {
            let quality: Int
            switch v.quality {
            case .premium: quality = 2
            case .enhanced: quality = 1
            default: quality = 0
            }
            return quality * 10 + (v.language == "fr-FR" ? 1 : 0)
        }
        return voices.max(by: { rank($0) < rank($1) }) ?? AVSpeechSynthesisVoice(language: "fr-FR")
    }

    // MARK: - Geste

    private func endTalkGesture() {
        if talkTracker.reset() != nil { stopPushToTalk() }
        if talkProgress != 0 { talkProgress = 0 }
    }

    // MARK: - Arrière-plan : tout est coupé et effacé

    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.enterBackground() }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.enterForeground() }
        })
    }

    private func enterBackground() {
        wasOnBeforeBackground = isOn && !returnsToOffAfterRequest
        stop()
        history.clear()
        exchange = nil
        notice = nil
        lastAnswer = nil
        spokenText = ""
        if case .failed = phase { phase = .off }
    }

    private func enterForeground() {
        guard wasOnBeforeBackground else { return }
        wasOnBeforeBackground = false
        start()
    }

    // MARK: - Utilitaires

    /// Attend un rappel (n'importe quelle file) au plus `timeout` secondes.
    private static func awaitCallback<T>(timeout: Double,
                                         _ body: (@escaping (T?) -> Void) -> Void) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = AssistantResumeOnce(continuation)
            body { value in once.resume(value) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { once.resume(nil) }
        }
    }
}

// MARK: - Moteur de reconnaissance propre (quand les sous-titres ne tournent pas)

extension AssistantService: CaptionEngineDelegate {
    func captionEngine(_ engine: any CaptionEngine, preparing message: String) {
        guard engine === ownEngine, phase == .starting else { return }
        notice = message
    }

    func captionEngine(_ engine: any CaptionEngine, downloadProgress: Double?) {
        guard engine === ownEngine else { return }
        let percent = downloadProgress.map { " \(Int(($0 * 100).rounded())) %" } ?? ""
        notice = "Installation du français (Apple)…\(percent)"
    }

    func captionEngine(_ engine: any CaptionEngine, result: CaptionEngineResult) {
        guard engine === ownEngine else { return }
        if case .starting = phase { phase = .listening }
        if notice?.hasPrefix("Installation") == true || notice?.hasPrefix("Préparation") == true { notice = nil }
        handleRecognized(result, fromCaptions: false)
    }

    func captionEngine(_ engine: any CaptionEngine, level rms: Double) {}

    func captionEngineFailed(_ engine: any CaptionEngine, message: String) {
        guard engine === ownEngine else { return }
        ownEngine = nil
        engine.cancel()
        fail(message)
    }
}

// MARK: - Délégué de la synthèse vocale

/// Fin des phrases dites (le délégué peut être appelé hors du fil principal).
final class AssistantSpeechDelegate: NSObject, AVSpeechSynthesizerDelegate {
    weak var owner: AssistantService?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        notify(utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        notify(utterance)
    }

    private func notify(_ utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.owner?.utteranceEnded(id)
            }
        }
    }
}

/// Reprise unique d'une continuation (rappel ou délai, le premier gagne).
final class AssistantResumeOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?

    init(_ continuation: CheckedContinuation<T?, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T?) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}
