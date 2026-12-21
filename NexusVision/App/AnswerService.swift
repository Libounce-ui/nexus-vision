//
//  AnswerService.swift
//  Nexus Vision v0.4
//
//  Analyse détaillée, lecture de texte et questions libres sur l'objet sélectionné (ou sur le texte de
//  toute l'image), avec l'IA Apple LOCALE (framework FoundationModels, iOS 26, sur l'appareil, hors ligne).
//  - OCR : demandé via `textSource` (branché sur `VisionProcessor.requestTextRecognition`), nettoyé par
//    `AnswerPrompting.clean` (NexusCore) ;
//  - réponses en flux (`streamResponse`), affichées au fil de l'eau, durée du premier mot mesurée ;
//  - conversation courte en RAM (`AnswerHistory`, 3 échanges), effacée au changement de sélection, à la
//    fermeture de la feuille et en arrière-plan ; rien n'est écrit sur disque, aucun réseau ;
//  - moteur remplaçable (`AnswerEngine`) : aujourd'hui l'IA Apple ou « indisponible » (iOS < 26,
//    appareil non compatible). Aucun moteur réseau n'est implémenté.
//  - v0.5 ia-locale : moteur choisi par `RoutedAnswerEngine` (IA Apple si disponible, sinon modèle local
//    MLX téléchargé une fois : `LocalVLMEngine`, `LocalModelStore`) ; le moteur qui voit l'image reçoit le
//    recadrage de l'objet en plus du texte lu (`stream(prompt:image:maxTokens:)`). docs/v05/ia-locale.md.
//  Dictée des questions : `QuestionDictation` (reconnaissance vocale française SUR L'APPAREIL, arrêt
//  automatique après un silence).
//

import Foundation
import SwiftUI
import UIKit
import AVFoundation
import Speech
import QuartzCore
import NexusCore
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Moteur de réponse (remplaçable)

/// Disponibilité du moteur, avec la raison en français.
struct AnswerAvailability: Equatable {
    var isAvailable: Bool
    /// Raison de l'indisponibilité, ou avertissement.
    var message: String?

    static let ready = AnswerAvailability(isAvailable: true, message: nil)
    static let checking = AnswerAvailability(isAvailable: false, message: "Vérification de l'IA locale…")
    static func unavailable(_ message: String) -> AnswerAvailability {
        AnswerAvailability(isAvailable: false, message: message)
    }
}

/// Moteur de réponse. Contrat : `stream` renvoie le texte CUMULÉ de la réponse (chaque élément remplace
/// le précédent). Un futur moteur en ligne devra passer par le consentement et le budget (AGENTS.md).
@MainActor
protocol AnswerEngine: AnyObject {
    /// « IA Apple · sur l'appareil ».
    var displayName: String { get }
    /// Vrai si tout se fait sur l'appareil (aucun envoi).
    var isOnDevice: Bool { get }
    func availability() -> AnswerAvailability
    /// Prépare le modèle (chargement en mémoire) pour réduire le délai du premier mot.
    func prewarm()
    func stream(prompt: String, maxTokens: Int) -> AsyncThrowingStream<String, Error>
    /// Message français pour une erreur du moteur.
    func describe(_ error: Error) -> String
    /// L'erreur vient d'un contexte trop long : l'historique doit être vidé.
    func isContextOverflow(_ error: Error) -> Bool
    /// v0.5 ia-locale — le moteur voit l'image passée à `stream(prompt:image:maxTokens:)`.
    var acceptsImages: Bool { get }
    /// v0.5 ia-locale — comme `stream(prompt:maxTokens:)` (texte CUMULÉ), avec une image facultative
    /// (recadrage de l'objet ou vue entière). Un moteur qui ne voit pas l'image l'ignore.
    func stream(prompt: String, image: CGImage?, maxTokens: Int) -> AsyncThrowingStream<String, Error>
}

/// v0.5 ia-locale — par défaut : pas d'image, la variante avec image retombe sur le flux texte.
@MainActor
extension AnswerEngine {
    var acceptsImages: Bool { false }

    func stream(prompt: String, image: CGImage?, maxTokens: Int) -> AsyncThrowingStream<String, Error> {
        stream(prompt: prompt, maxTokens: maxTokens)
    }
}

/// Repli : aucune IA locale (iOS < 26 ou SDK sans FoundationModels).
@MainActor
final class UnavailableAnswerEngine: AnswerEngine {
    let displayName = "IA locale indisponible"
    let isOnDevice = true

    func availability() -> AnswerAvailability {
        .unavailable("IA locale indisponible sur cet appareil : il faut iOS 26 et un appareil compatible Apple Intelligence (iPhone 15 Pro ou plus récent, iPad avec puce M1 ou plus récente).")
    }

    func prewarm() {}

    func stream(prompt: String, maxTokens: Int) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: CancellationError())
        }
    }

    func describe(_ error: Error) -> String { error.localizedDescription }
    func isContextOverflow(_ error: Error) -> Bool { false }
}

#if canImport(FoundationModels)
/// IA Apple sur l'appareil (Foundation Models, iOS 26). Le modèle ne voit pas l'image : texte seulement.
/// Une session neuve par demande (consignes fixes) : l'historique est maîtrisé par `AnswerHistory`.
@available(iOS 26.0, *)
@MainActor
final class AppleOnDeviceEngine: AnswerEngine {
    let displayName = "IA Apple · sur l'appareil"
    let isOnDevice = true

    private let instructions: String
    /// Session préparée par `prewarm`, utilisée par la demande suivante.
    private var prewarmed: LanguageModelSession?

    init(instructions: String) {
        self.instructions = instructions
    }

    func availability() -> AnswerAvailability {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            if !model.supportsLocale(Locale(identifier: "fr_FR")) {
                return AnswerAvailability(isAvailable: true,
                                          message: "Le français n'est pas pris en charge par l'IA Apple de cet appareil : réponses possibles en anglais.")
            }
            return .ready
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return .unavailable("Cet appareil n'est pas compatible Apple Intelligence : l'IA locale n'est pas disponible.")
            case .appleIntelligenceNotEnabled:
                return .unavailable("Activez Apple Intelligence (Réglages › Apple Intelligence et Siri) pour utiliser l'IA locale.")
            case .modelNotReady:
                return .unavailable("Le modèle d'IA Apple se télécharge ou se prépare. Réessayez dans quelques minutes.")
            @unknown default:
                return .unavailable("IA Apple indisponible pour le moment.")
            }
        }
    }

    func prewarm() {
        guard prewarmed == nil, SystemLanguageModel.default.isAvailable else { return }
        let session = makeSession()
        session.prewarm()
        prewarmed = session
    }

    func stream(prompt: String, maxTokens: Int) -> AsyncThrowingStream<String, Error> {
        let session = prewarmed ?? makeSession()
        prewarmed = nil
        var options = GenerationOptions()
        options.temperature = 0.3
        options.maximumResponseTokens = maxTokens
        let responses = session.streamResponse(to: prompt, options: options)
        return AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                do {
                    for try await snapshot in responses {
                        continuation.yield(snapshot.content)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                // La session reste vivante jusqu'à la fin du flux.
                withExtendedLifetime(session) {}
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func describe(_ error: Error) -> String {
        if let generation = error as? LanguageModelSession.GenerationError {
            switch generation {
            case .guardrailViolation:
                return "L'IA Apple a refusé de répondre (filtre de sécurité). Pour un médicament ou un produit, consultez la notice ou un pharmacien."
            case .exceededContextWindowSize:
                return "Trop de texte pour l'IA locale : la conversation a été réinitialisée, reposez la question."
            case .unsupportedLanguageOrLocale:
                return "Langue non prise en charge par l'IA Apple."
            case .assetsUnavailable:
                return "Le modèle d'IA Apple n'est pas prêt (téléchargement en cours ?). Réessayez plus tard."
            default:
                return generation.localizedDescription
            }
        }
        return error.localizedDescription
    }

    func isContextOverflow(_ error: Error) -> Bool {
        if let generation = error as? LanguageModelSession.GenerationError,
           case .exceededContextWindowSize = generation {
            return true
        }
        return false
    }

    private func makeSession() -> LanguageModelSession {
        LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
    }
}
#endif

// MARK: - Service

/// Analyse détaillée + questions + lecture de texte. Observé directement par `DetailSheet`.
@MainActor
final class AnswerService: ObservableObject {

    /// Sujet de la conversation : un objet sélectionné (id de sélection) ou toute l'image.
    enum Scope: Equatable {
        case object(Int)
        case wholeImage
    }

    /// Une demande et sa réponse.
    struct Entry: Identifiable, Equatable {
        enum Kind: Equatable { case analysis, question, readText }
        enum Status: Equatable {
            case readingText, thinking, streaming, done, cancelled
            case failed(String)
            /// IA indisponible : `answer` contient le repli (fiche + texte lu).
            case unavailable(String)
        }

        let id: Int
        var kind: Kind
        /// « Analyse détaillée », la question posée, ou « Lire le texte ».
        var title: String
        var answer: String
        var status: Status
        /// Délai du premier mot (s) et durée totale (s), mesurés depuis l'envoi au modèle.
        var firstWordSeconds: Double?
        var totalSeconds: Double?

        var isFinished: Bool {
            switch status {
            case .done, .cancelled, .failed, .unavailable: return true
            case .readingText, .thinking, .streaming: return false
            }
        }
    }

    // MARK: État publié

    @Published private(set) var availability: AnswerAvailability = .checking
    @Published private(set) var entries: [Entry] = []
    /// Dernière lecture de texte (brute) et sa version nettoyée.
    @Published private(set) var reading: TextReading? = nil
    @Published private(set) var cleanedText: CleanedText? = nil
    @Published private(set) var topics: [SensitiveTopic] = []
    @Published private(set) var evidence: AnswerEvidence = .none
    @Published private(set) var isReadingText = false
    /// Une demande est en cours (lecture ou génération).
    @Published private(set) var isBusy = false
    /// Lire les réponses à voix haute (persisté).
    @Published var readAloud: Bool = false {
        didSet {
            UserDefaults.standard.set(readAloud, forKey: Self.readAloudKey)
            if !readAloud { stopSpeaking?() }
        }
    }

    /// Dictée des questions (micro, sur l'appareil).
    let dictation: QuestionDictation

    var engineName: String { engine.displayName }
    var isOnDevice: Bool { engine.isOnDevice }
    /// Rappel de prudence pour les sujets sensibles détectés (nil si aucun).
    var safetyNotice: String? { AnswerPrompting.safetyNotice(for: topics) }

    // MARK: Branchements (AppModel)

    /// Lit le texte dans `box` (nil = toute l'image) de la prochaine image ; rappel sur n'importe quelle file.
    var textSource: ((NRect?, @escaping (TextReading) -> Void) -> Void)?
    /// Lit un texte à voix haute (synthèse existante d'AppModel).
    var speak: ((String) -> Void)?
    var stopSpeaking: (() -> Void)?

    // MARK: État interne

    private static let readAloudKey = "nexus.answers.readAloud"
    private static let maxEntries = 12
    private static let analysisTokens = 380
    private static let questionTokens = 320

    private let engine: any AnswerEngine
    private var scope: Scope?
    private var history = AnswerHistory()
    private var currentTask: Task<Void, Never>?
    private var activeEntryID: Int?
    private var nextEntryID = 0
    /// Incrémenté à chaque lecture/annulation : une lecture arrivée en retard est ignorée.
    private var readGeneration = 0
    private var pendingAfterRead: (() -> Void)?
    private var observers: [NSObjectProtocol] = []
    /// v0.5 ia-locale — recadrage de la dernière lecture (RAM seulement), envoyé au moteur qui voit l'image ;
    /// effacé avec la conversation (`purge`).
    private var capturedImage: CGImage?

    init(engine: (any AnswerEngine)? = nil) {
        if let engine = engine {
            self.engine = engine
        } else {
            self.engine = AnswerService.makeDefaultEngine()
        }
        dictation = QuestionDictation()
        readAloud = UserDefaults.standard.bool(forKey: AnswerService.readAloudKey)
        availability = self.engine.availability()

        // Purge en arrière-plan ; disponibilité revérifiée au retour (Apple Intelligence activée entre-temps).
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.purge() }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.refreshAvailability() }
        })
    }

    /// v0.5 ia-locale — IA Apple si elle est réellement disponible, sinon le modèle local téléchargé
    /// (réglage « Moteur de réponse », `RoutedAnswerEngine`), sinon indisponible avec invitation à télécharger.
    private static func makeDefaultEngine() -> any AnswerEngine {
        var apple: (any AnswerEngine)? = nil
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            apple = AppleOnDeviceEngine(instructions: AnswerPrompting.instructions)
        }
        #endif
        return RoutedAnswerEngine(apple: apple, local: LocalVLMEngine.shared, store: LocalModelStore.shared)
    }

    /// v0.5 ia-locale — moteur courant, pour les autres modules (assistant permanent) qui appellent
    /// `stream(prompt:image:maxTokens:)` directement. Le modèle local est partagé (une seule copie en mémoire).
    var answerEngine: any AnswerEngine { engine }

    // MARK: Cycle de vie

    /// À l'ouverture de la feuille : nouveau sujet → conversation effacée ; prépare le modèle.
    func begin(scope newScope: Scope) {
        if scope != newScope {
            purge()
            scope = newScope
        }
        refreshAvailability()
        if availability.isAvailable { engine.prewarm() }
    }

    /// À la fermeture de la feuille : tout est effacé (texte lu, conversation, dictée).
    func end() {
        purge()
        scope = nil
    }

    func refreshAvailability() {
        let value = engine.availability()
        if value != availability { availability = value }
    }

    /// Efface tout (RAM) : demande en cours, dictée, voix, texte lu, conversation.
    func purge() {
        cancelCurrent(markAs: .cancelled)
        dictation.cancel()
        stopSpeaking?()
        entries = []
        reading = nil
        cleanedText = nil
        topics = []
        evidence = .none
        history.clear()
        capturedImage = nil   // v0.5 ia-locale
        isReadingText = false
        isBusy = false
    }

    // MARK: Demandes

    /// « Analyser » : lit le texte de l'objet, puis demande une identification précise et une explication.
    func analyze(context: AnswerObjectContext, box: NRect?) {
        let id = startEntry(kind: .analysis, title: "Analyse détaillée", status: .readingText)
        captureText(box: box, context: context) { [weak self] in
            guard let self = self else { return }
            let prompt = AnswerPrompting.analysisPrompt(context: context, text: self.cleanedText)
            self.generate(entryID: id, prompt: prompt, question: "Analyse détaillée de l'objet",
                          maxTokens: Self.analysisTokens, context: context)
        }
    }

    /// Question libre. « Lire tout le texte » est traité sans l'IA. Le texte est lu d'abord s'il ne l'a
    /// pas encore été pour ce sujet.
    func ask(_ question: String, context: AnswerObjectContext, box: NRect?) {
        let q = AnswerPrompting.sanitizeQuestion(question)
        guard !q.isEmpty else { return }
        if AnswerPrompting.isReadTextRequest(q) {
            readAllText(box: box, context: context, title: q)
            return
        }
        let needsText = cleanedText == nil
        let id = startEntry(kind: .question, title: q, status: needsText ? .readingText : .thinking)
        let run: () -> Void = { [weak self] in
            guard let self = self else { return }
            let prompt = AnswerPrompting.questionPrompt(q, context: context, text: self.cleanedText,
                                                        history: self.history)
            self.generate(entryID: id, prompt: prompt, question: q, maxTokens: Self.questionTokens,
                          context: context)
        }
        if needsText {
            captureText(box: box, context: context, then: run)
        } else {
            run()
        }
    }

    /// « Lire le texte » : OCR seul (sans IA), texte affiché et lu à voix haute si activé.
    func readAllText(box: NRect?, context: AnswerObjectContext = .none, title: String = "Lire le texte") {
        let id = startEntry(kind: .readText, title: title, status: .readingText)
        let start = CACurrentMediaTime()
        captureText(box: box, context: context) { [weak self] in
            guard let self = self else { return }
            let text = self.cleanedText ?? .empty
            let failure = self.reading?.failure
            self.update(id) { e in
                if let failure = failure {
                    e.status = .failed(failure)
                } else if text.isEmpty {
                    e.answer = "Aucun texte lisible. Rapprochez-vous, évitez les reflets et tenez l'objet immobile."
                    e.status = .done
                } else {
                    e.answer = text.text
                    e.status = .done
                }
                e.totalSeconds = CACurrentMediaTime() - start
            }
            self.finishBusy(id)
            if self.readAloud, failure == nil, !text.isEmpty { self.speak?(text.text) }
        }
    }

    /// Arrête la demande en cours (lecture ou génération).
    func cancel() {
        cancelCurrent(markAs: .cancelled)
        isReadingText = false
        isBusy = false
    }

    /// v0.4 (sous-titres) — résumé d'une transcription par l'IA de l'appareil ; nil si indisponible ou en
    /// erreur. Session neuve (le moteur en crée une par demande) : rien n'est mélangé avec les questions sur
    /// les objets ; la conversation de la feuille « Analyse » n'est pas touchée.
    func summarizeTranscript(_ transcript: String) async -> String? {
        guard engine.availability().isAvailable else { return nil }
        var text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // Contexte du modèle local ≈ 4 096 jetons : on garde la fin de la conversation (~6 000 caractères).
        if text.count > 6_000 {
            text = "[…] " + String(text.suffix(6_000))
        }
        let prompt = """
        Voici la transcription automatique d'une conversation en français. Les voix ne sont pas distinguées et la \
        reconnaissance peut contenir des erreurs. Résume-la en 3 à 6 puces courtes : sujets, décisions, actions à \
        faire (avec les dates citées), questions restées ouvertes. N'invente rien et n'attribue aucun propos à une \
        personne précise.

        \(text)
        """
        var last = ""
        do {
            for try await partial in engine.stream(prompt: prompt, maxTokens: 400) {
                if Task.isCancelled { return nil }
                last = partial
            }
        } catch {
            return nil
        }
        let result = last.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    /// Lit une réponse à voix haute (bouton).
    func speakEntry(_ entry: Entry) {
        let text = entry.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        speak?(text)
    }

    // MARK: Étapes

    private func startEntry(kind: Entry.Kind, title: String, status: Entry.Status) -> Int {
        cancelCurrent(markAs: .cancelled)
        stopSpeaking?()
        nextEntryID += 1
        let id = nextEntryID
        entries.append(Entry(id: id, kind: kind, title: title, answer: "", status: status,
                             firstWordSeconds: nil, totalSeconds: nil))
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        activeEntryID = id
        isBusy = true
        return id
    }

    /// Lit le texte (sans bloquer le main thread), met à jour `reading`/`cleanedText`/`topics`/`evidence`,
    /// puis appelle `then` sur le main thread. Une nouvelle demande ou une annulation invalide l'attente.
    private func captureText(box: NRect?, context: AnswerObjectContext, then: @escaping () -> Void) {
        readGeneration += 1
        let generation = readGeneration
        guard let source = textSource else {
            apply(.failed("Lecture de texte non branchée."), context: context)
            then()
            return
        }
        isReadingText = true
        pendingAfterRead = then
        source(box, Self.makeReadingHandler(owner: self, generation: generation, context: context))
    }

    nonisolated private static func makeReadingHandler(owner: AnswerService, generation: Int,
                                                       context: AnswerObjectContext) -> (TextReading) -> Void {
        return { [weak owner] reading in
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated {
                    _ = owner?.readingArrived(reading, generation: generation, context: context)
                }
            }
        }
    }

    private func readingArrived(_ reading: TextReading, generation: Int, context: AnswerObjectContext) {
        guard generation == readGeneration, let then = pendingAfterRead else { return }
        pendingAfterRead = nil
        isReadingText = false
        apply(reading, context: context)
        then()
    }

    private func apply(_ reading: TextReading, context: AnswerObjectContext) {
        self.reading = reading
        // v0.5 ia-locale — l'image n'est gardée que si le moteur la voit.
        capturedImage = engine.acceptsImages ? reading.image?.image : nil
        let cleaned = AnswerPrompting.clean(reading.lines)
        cleanedText = cleaned
        topics = AnswerPrompting.sensitiveTopics(context: context, text: cleaned)
        evidence = AnswerPrompting.evidence(context: context, text: cleaned)
    }

    private func generate(entryID: Int, prompt: String, question: String, maxTokens: Int,
                          context: AnswerObjectContext) {
        guard activeEntryID == entryID else { return }
        refreshAvailability()
        guard availability.isAvailable else {
            let reason = availability.message ?? "IA locale indisponible."
            update(entryID) { e in
                e.answer = self.fallbackAnswer(context: context)
                e.status = .unavailable(reason)
            }
            finishBusy(entryID)
            return
        }

        update(entryID) { $0.status = .thinking }
        let start = CACurrentMediaTime()
        // v0.5 ia-locale — recadrage de l'objet (et texte lu, dans le prompt) pour le moteur qui voit l'image.
        let image = engine.acceptsImages ? capturedImage : nil
        let stream = engine.stream(prompt: prompt, image: image, maxTokens: maxTokens)
        currentTask = Task { [weak self] in
            do {
                for try await text in stream {
                    if Task.isCancelled { break }
                    self?.streamed(text, entryID: entryID, start: start)
                }
                if Task.isCancelled { return }
                self?.completed(entryID: entryID, question: question, start: start)
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                self?.failed(entryID: entryID, error: error, start: start)
            }
        }
    }

    private func streamed(_ text: String, entryID: Int, start: Double) {
        update(entryID) { e in
            if e.firstWordSeconds == nil,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                e.firstWordSeconds = CACurrentMediaTime() - start
            }
            e.answer = text
            e.status = .streaming
        }
    }

    private func completed(entryID: Int, question: String, start: Double) {
        var finalText = ""
        update(entryID) { e in
            e.answer = e.answer.trimmingCharacters(in: .whitespacesAndNewlines)
            e.totalSeconds = CACurrentMediaTime() - start
            if e.answer.isEmpty {
                e.status = .failed("Réponse vide de l'IA locale. Reformulez la question.")
            } else {
                e.status = .done
                finalText = e.answer
            }
        }
        currentTask = nil
        finishBusy(entryID)
        guard !finalText.isEmpty else { return }
        history.append(question: question, answer: finalText)
        if readAloud { speak?(finalText) }
    }

    private func failed(entryID: Int, error: Error, start: Double) {
        if engine.isContextOverflow(error) { history.clear() }
        let message = engine.describe(error)
        update(entryID) { e in
            e.status = .failed(message)
            e.totalSeconds = CACurrentMediaTime() - start
        }
        currentTask = nil
        finishBusy(entryID)
    }

    private func finishBusy(_ entryID: Int) {
        guard activeEntryID == entryID else { return }
        activeEntryID = nil
        isBusy = false
    }

    /// Annule la demande active (génération et lecture en attente) et marque son entrée.
    private func cancelCurrent(markAs status: Entry.Status) {
        currentTask?.cancel()
        currentTask = nil
        readGeneration += 1
        pendingAfterRead = nil
        if let id = activeEntryID {
            update(id) { e in
                if !e.isFinished { e.status = status }
            }
        }
        activeEntryID = nil
    }

    private func update(_ id: Int, _ body: (inout Entry) -> Void) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        var entry = entries[i]
        body(&entry)
        if entry != entries[i] { entries[i] = entry }
    }

    /// Réponse de repli sans IA : ce que l'on sait (nom, fiche) et ce qui a été lu.
    private func fallbackAnswer(context: AnswerObjectContext) -> String {
        var parts: [String] = []
        if context.hasUsableName, let name = context.name {
            var line = "Reconnu d'après l'apparence : \(name)"
            if let c = context.confidence { line += " (\(Int((min(max(c, 0), 1) * 100).rounded())) %)" }
            parts.append(line + ".")
            if let usage = context.usage, !usage.isEmpty { parts.append(usage) }
        }
        if let text = cleanedText, !text.isEmpty {
            parts.append("Texte lu :\n" + text.text)
        } else if reading != nil {
            parts.append("Aucun texte lisible sur l'objet.")
        }
        return parts.joined(separator: "\n\n")
    }
}

// MARK: - Dictée des questions

/// Dictée française sur l'appareil (`SFSpeechRecognizer`, `requiresOnDeviceRecognition`), arrêt automatique
/// après ~1,6 s de silence (7 s sans rien entendre, 30 s au plus). Rien n'est enregistré : l'audio n'est
/// que transmis à la reconnaissance, en mémoire. Un seul usage du micro à la fois (`onWillStart`).
@MainActor
final class QuestionDictation: ObservableObject {
    @Published private(set) var isListening = false
    @Published private(set) var partialText = ""
    /// Erreur ou permission manquante, en français.
    @Published private(set) var message: String? = nil

    /// Appelé juste avant d'ouvrir le micro (ex. arrêter les sous-titres en direct).
    var onWillStart: (() -> Void)?

    private enum Tuning {
        static let silenceAfterSpeech = 1.6
        static let silenceBeforeSpeech = 7.0
        static let maxDuration = 30.0
    }

    private var audioEngine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var onFinish: ((String) -> Void)?
    private var timer: Timer?
    private var startedAt = 0.0
    private var lastChangeAt = 0.0
    private var token = 0
    private var savedCategory: AVAudioSession.Category?
    private var savedMode: AVAudioSession.Mode = .default
    private var savedOptions: AVAudioSession.CategoryOptions = []
    /// v0.5 voix — abonnement au micro partagé (AudioHub) pendant la dictée.
    private var hubToken: AudioHubToken?

    /// Les autorisations micro et reconnaissance vocale sont déclarées dans l'Info.plist (sinon iOS
    /// arrêterait l'app à la demande d'autorisation).
    static var isConfigured: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
            && Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil
    }

    func toggle(onFinish: @escaping (String) -> Void) {
        if isListening {
            finish(deliver: true)
        } else {
            start(onFinish: onFinish)
        }
    }

    func start(onFinish: @escaping (String) -> Void) {
        guard !isListening else { return }
        message = nil
        guard Self.isConfigured else {
            message = "Dictée non configurée : autorisations micro et reconnaissance vocale absentes."
            return
        }
        self.onFinish = onFinish
        token += 1
        let current = token
        Task { [weak self] in
            let speech = await Self.speechAuthorization()
            let microphone = await Self.microphoneAuthorization()
            guard let self = self, self.token == current else { return }
            guard speech == .authorized else {
                self.message = "Reconnaissance vocale refusée : autorisez-la dans Réglages › Nexus Vision."
                return
            }
            guard microphone else {
                self.message = "Micro refusé : autorisez-le dans Réglages › Nexus Vision."
                return
            }
            self.begin()
        }
    }

    /// Arrête et envoie ce qui a été entendu.
    func stop() {
        finish(deliver: true)
    }

    /// Arrête sans rien envoyer.
    func cancel() {
        token += 1
        finish(deliver: false)
        partialText = ""
    }

    // MARK: Démarrage

    private func begin() {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "fr-FR")), recognizer.isAvailable else {
            message = "Reconnaissance vocale française indisponible pour le moment."
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            message = "Dictée hors ligne en français indisponible sur cet appareil (Réglages › Général › Clavier : activez la dictée en français)."
            return
        }
        onWillStart?()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.taskHint = .dictation
        request.addsPunctuation = true

        // v0.5 voix — micro partagé (AudioHub) au lieu d'un AVAudioEngine et d'une session propres : les
        // sous-titres et l'assistant vocal restent ouverts pendant la dictée.
        do {
            hubToken = try AudioHub.shared.attach(AudioHub.Client(
                name: "dictée",
                onBuffer: Self.makeHubFeeder(request: request),
                onStopped: { [weak self] _ in
                    self?.hubToken = nil
                    self?.finish(deliver: true)
                }))
        } catch {
            message = "Micro indisponible : \(error.localizedDescription)"
            return
        }

        token += 1
        let current = token
        self.recognizer = recognizer
        self.request = request
        task = recognizer.recognitionTask(with: request,
                                          resultHandler: Self.makeResultHandler(owner: self, token: current))
        partialText = ""
        startedAt = CACurrentMediaTime()
        lastChangeAt = startedAt
        isListening = true

        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.checkSilence() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    nonisolated private static func speechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    nonisolated private static func microphoneAuthorization() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    /// Bloc du micro (fil audio) : transmet les échantillons à la reconnaissance, rien d'autre.
    nonisolated private static func makeTap(request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        return { buffer, _ in
            request.append(buffer)
        }
    }

    /// v0.5 voix — même rôle, pour le micro partagé.
    nonisolated private static func makeHubFeeder(request: SFSpeechAudioBufferRecognitionRequest)
        -> @Sendable (AVAudioPCMBuffer, Double) -> Void {
        return { buffer, _ in
            request.append(buffer)
        }
    }

    nonisolated private static func makeResultHandler(owner: QuestionDictation,
                                                      token: Int) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        return { [weak owner] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated {
                    _ = owner?.handle(text: text, isFinal: isFinal, failed: failed, token: token)
                }
            }
        }
    }

    // MARK: Suivi

    private func handle(text: String?, isFinal: Bool, failed: Bool, token: Int) {
        guard token == self.token, isListening else { return }
        if let text = text, text != partialText {
            partialText = text
            lastChangeAt = CACurrentMediaTime()
        }
        if isFinal || failed {
            if failed && partialText.isEmpty { message = "Je n'ai rien entendu." }
            finish(deliver: true)
        }
    }

    private func checkSilence() {
        guard isListening else { return }
        let now = CACurrentMediaTime()
        let heard = !partialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if heard && now - lastChangeAt >= Tuning.silenceAfterSpeech {
            finish(deliver: true)
        } else if !heard && now - startedAt >= Tuning.silenceBeforeSpeech {
            message = "Je n'ai rien entendu."
            finish(deliver: false)
        } else if now - startedAt >= Tuning.maxDuration {
            finish(deliver: true)
        }
    }

    // MARK: Arrêt

    private func finish(deliver: Bool) {
        let text = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        let wasListening = isListening
        timer?.invalidate()
        timer = nil
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        // v0.5 voix — micro partagé : on se désabonne (la session audio est rendue par AudioHub).
        if let hubToken {
            AudioHub.shared.detach(hubToken)
            self.hubToken = nil
        }
        request?.endAudio()
        task?.cancel()
        audioEngine = nil
        request = nil
        task = nil
        recognizer = nil
        isListening = false
        token += 1
        if wasListening && savedCategory != nil { restoreAudioSession() }   // v0.5 voix : seulement sans AudioHub
        let callback = onFinish
        onFinish = nil
        if deliver, wasListening, !text.isEmpty {
            callback?(text)
        }
    }

    private func restoreAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        if let category = savedCategory {
            try? session.setCategory(category, mode: savedMode, options: savedOptions)
        }
        savedCategory = nil
    }
}

// MARK: - v0.5 voix

extension AnswerService {
    /// v0.5 voix — moteur d'IA locale partagé avec l'assistant vocal (`AssistantService`).
    var assistantEngine: any AnswerEngine { engine }
}
