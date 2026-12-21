//
//  LocalVLMEngine.swift
//  Nexus Vision v0.5 — lot « IA locale »
//
//  `LocalVLMEngine` : moteur de réponse sur l'appareil avec le modèle téléchargé (Qwen3-VL 2B qui voit
//  l'image, ou Qwen3 1.7B compact, texte seul), via MLX (`LocalVLMRuntime`).
//  - chargement paresseux (première question, ou préchauffage à l'ouverture de la feuille « Analyse »),
//    après vérification de la mémoire disponible (`os_proc_available_memory`) ; aucun recours à
//    l'entitlement increased-memory-limit ;
//  - déchargement : alerte mémoire, passage en arrière-plan, inactivité (90 s sous 6 Go, 5 min sinon),
//    surchauffe critique ; génération interrompue dès que l'app devient inactive (iOS interdit le GPU en
//    arrière-plan) ;
//  - flux de jetons (texte CUMULÉ, contrat `AnswerEngine`), consignes françaises, réponses courtes, image
//    réduite (≤ 448 px, multiples de 32), préchauffage d'un jeton ;
//  - une seule instance (`shared`) : le modèle n'est jamais chargé deux fois.
//  `RoutedAnswerEngine` : IA Apple si elle est réellement disponible, sinon ce moteur, selon le réglage
//  « Moteur de réponse » (`AnswerEngineRouting`, NexusCore).
//

import Foundation
import CoreGraphics
import QuartzCore
import UIKit
import os
import NexusCore

// MARK: - Erreurs

enum LocalVLMError: Error, Equatable {
    case notDownloaded
    case unsupportedDevice
    case insufficientMemory(required: Int64, available: Int64)
    case loadFailed(String)
    /// App devenue inactive, alerte mémoire, modèle supprimé : réponse arrêtée.
    case interrupted
}

// MARK: - Moteur local

@MainActor
final class LocalVLMEngine: AnswerEngine {

    static let shared = LocalVLMEngine(store: LocalModelStore.shared)

    let store: LocalModelStore
    let isOnDevice = true

    private let policy: ModelMemoryPolicy

    private var runtime: LocalVLMRuntime?
    private var loadedVariantID: String?
    private var loadTask: Task<LocalVLMRuntime, Error>?
    private var loadingVariantID: String?
    /// Incrémenté à chaque déchargement : un chargement terminé après coup est jeté.
    private var loadGeneration = 0
    private var lastError: LocalVLMError?
    private var warmedVariantID: String?

    private var generations: [Int: Task<Void, Never>] = [:]
    private var interruptions: [Int: LocalVLMError] = [:]
    private var nextGenerationID = 0
    private var lastUse = CACurrentMediaTime()
    private var idleTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    private init(store: LocalModelStore) {
        self.store = store
        self.policy = ModelMemoryPolicy.standard(physicalMemory: store.physicalMemory)

        store.onModelRemoved = { [weak self] id in
            guard let self = self, self.loadedVariantID == id || self.loadingVariantID == id else { return }
            self.unload(reason: .interrupted)
        }

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.handle(.memoryWarning) }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.handle(.enteredBackground) }
        })
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            // Pas de travail GPU hors premier plan : la réponse en cours s'arrête, le modèle reste chargé.
            MainActor.assumeIsolated { _ = self?.interruptAll(.interrupted) }
        })
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if ProcessInfo.processInfo.thermalState == .critical { _ = self?.handle(.thermalCritical) }
            }
        })
    }

    // MARK: AnswerEngine

    var displayName: String {
        let variant = store.readyVariant ?? store.selectedVariant
        return variant.acceptsImages ? "Qwen3-VL 2B · sur l'appareil" : "Qwen3 1.7B · sur l'appareil"
    }

    var acceptsImages: Bool {
        LocalVLMRuntime.isSupported && (store.readyVariant?.acceptsImages ?? false)
    }

    func availability() -> AnswerAvailability {
        guard LocalVLMRuntime.isSupported else {
            return .unavailable("Modèle local non téléchargé : indisponible dans le simulateur (MLX exige le GPU d'un iPhone ou d'un iPad réel).")
        }
        guard let variant = store.readyVariant else {
            return .unavailable(store.notReadyMessage)
        }
        if case .insufficientMemory(let required, let available)? = lastError {
            return AnswerAvailability(isAvailable: true,
                                      message: ModelMemoryPolicy.insufficientMemoryMessage(
                                        required: required, available: available,
                                        hasSmallerVariant: variant.acceptsImages))
        }
        if !LocalModelCatalog.isComfortable(variant, physicalMemory: store.physicalMemory) {
            return AnswerAvailability(isAvailable: true,
                                      message: "Modèle vision sur un appareil à moins de 6 Go : iOS peut fermer l'app faute de mémoire. Le modèle compact est conseillé (Réglages › IA locale).")
        }
        return .ready
    }

    /// Charge le modèle (et compile ses noyaux par un jeton d'essai) pour un premier mot plus rapide.
    func prewarm() {
        guard LocalVLMRuntime.isSupported, let variant = store.readyVariant, isAppActive else { return }
        let warmImage = variant.acceptsImages ? Self.makeWarmupImage() : nil
        let id = beginGeneration()
        let task = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer { self.endGeneration(id) }
            do {
                let runtime = try await self.ensureLoaded(variant)
                guard self.warmedVariantID != variant.id, self.interruptions[id] == nil else { return }
                self.warmedVariantID = variant.id
                let chunks = try await runtime.generate(
                    system: LocalModelPrompting.instructions(modelAcceptsImages: variant.acceptsImages,
                                                             imageAttached: warmImage != nil),
                    prompt: "Bonjour", image: warmImage, maxTokens: 1, temperature: 0,
                    prefillStepSize: self.policy.prefillStepSize, disableThinking: variant.kind == .text)
                for await _ in chunks {
                    if Task.isCancelled { break }
                }
            } catch {
                // L'erreur (mémoire, chargement) sera montrée à la prochaine demande.
            }
        }
        generations[id] = task
    }

    func stream(prompt: String, maxTokens: Int) -> AsyncThrowingStream<String, Error> {
        stream(prompt: prompt, image: nil, maxTokens: maxTokens)
    }

    func stream(prompt: String, image: CGImage?, maxTokens: Int) -> AsyncThrowingStream<String, Error> {
        let (output, continuation) = AsyncThrowingStream<String, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard let variant = store.readyVariant else {
            continuation.finish(throwing: LocalVLMRuntime.isSupported ? LocalVLMError.notDownloaded
                                                                      : LocalVLMError.unsupportedDevice)
            return output
        }
        let policy = self.policy
        let id = beginGeneration()
        let task = Task { @MainActor [weak self] in
            guard let self = self else {
                continuation.finish(throwing: CancellationError())
                return
            }
            defer { self.endGeneration(id) }
            do {
                let runtime = try await self.ensureLoaded(variant)
                try self.checkInterrupted(id)
                var sized: CGImage? = nil
                if variant.acceptsImages, let image = image {
                    sized = Self.resized(image, maxSide: policy.imageMaxSide)
                }
                let attached = sized != nil
                let chunks = try await runtime.generate(
                    system: LocalModelPrompting.instructions(modelAcceptsImages: variant.acceptsImages,
                                                             imageAttached: attached),
                    prompt: LocalModelPrompting.userMessage(prompt, imageAttached: attached),
                    image: sized,
                    maxTokens: LocalModelPrompting.clampTokens(maxTokens, kind: variant.kind),
                    temperature: 0.3,
                    prefillStepSize: policy.prefillStepSize,
                    disableThinking: variant.kind == .text)
                var raw = ""
                for await chunk in chunks {
                    if Task.isCancelled { break }
                    switch chunk {
                    case .text(let piece):
                        raw += piece
                        continuation.yield(LocalModelPrompting.visibleAnswer(raw))
                    case .stats(let promptTokens, let promptSeconds, let generatedTokens, let tokensPerSecond):
                        self.store.recordStats(LocalModelStats(
                            promptTokens: promptTokens, promptSeconds: promptSeconds,
                            generatedTokens: generatedTokens,
                            tokensPerSecond: tokensPerSecond.isFinite ? tokensPerSecond : 0))
                    }
                }
                try self.checkInterrupted(id)
                continuation.finish()
            } catch {
                if let reason = self.interruptions[id] {
                    continuation.finish(throwing: reason)
                } else {
                    continuation.finish(throwing: error)
                }
            }
        }
        generations[id] = task
        continuation.onTermination = { _ in task.cancel() }
        return output
    }

    func describe(_ error: Error) -> String {
        if let e = error as? LocalVLMError {
            switch e {
            case .notDownloaded:
                return store.notReadyMessage
            case .unsupportedDevice:
                return "Modèle local indisponible dans le simulateur : MLX exige le GPU d'un appareil réel."
            case .insufficientMemory(let required, let available):
                return ModelMemoryPolicy.insufficientMemoryMessage(
                    required: required, available: available,
                    hasSmallerVariant: store.selectedVariant.acceptsImages)
            case .loadFailed(let detail):
                return "Chargement du modèle local impossible (\(detail)). Si cela persiste, supprimez-le puis retéléchargez-le (Réglages › IA locale)."
            case .interrupted:
                return "Réponse interrompue (app quittée, mémoire faible ou modèle retiré). Reposez la question."
            }
        }
        if error is LocalVLMRuntimeError {
            return "Modèle local indisponible sur cet appareil."
        }
        return "Erreur du modèle local : \(error.localizedDescription)"
    }

    func isContextOverflow(_ error: Error) -> Bool { false }

    // MARK: Chargement

    private var isAppActive: Bool {
        UIApplication.shared.applicationState != .background
    }

    private func ensureLoaded(_ variant: LocalModelVariant) async throws -> LocalVLMRuntime {
        if let runtime = runtime, loadedVariantID == variant.id { return runtime }
        if loadedVariantID != nil, loadedVariantID != variant.id { releaseRuntime() }
        if let task = loadTask, loadingVariantID == variant.id {
            return try await awaitLoad(task, generation: loadGeneration, variant: variant)
        }
        guard LocalVLMRuntime.isSupported else { throw LocalVLMError.unsupportedDevice }
        guard isAppActive else { throw LocalVLMError.interrupted }
        if case .insufficient(let required, let available) =
            ModelMemoryPolicy.loadVerdict(required: variant.estimatedMemoryBytes, available: Self.availableMemory()) {
            let error = LocalVLMError.insufficientMemory(required: required, available: available)
            lastError = error
            store.setRuntimeState(.failed(describe(error)))
            throw error
        }
        let directory = store.directory(for: variant)
        let vision = variant.acceptsImages
        let cacheLimit = policy.cacheLimitBytes
        loadGeneration += 1
        let generation = loadGeneration
        let task = Task.detached(priority: .userInitiated) { () -> LocalVLMRuntime in
            try await LocalVLMRuntime.load(directory: directory, vision: vision, cacheLimitBytes: cacheLimit)
        }
        loadTask = task
        loadingVariantID = variant.id
        store.setRuntimeState(.loading)
        return try await awaitLoad(task, generation: generation, variant: variant)
    }

    private func awaitLoad(_ task: Task<LocalVLMRuntime, Error>, generation: Int,
                           variant: LocalModelVariant) async throws -> LocalVLMRuntime {
        do {
            let loaded = try await task.value
            // Déchargé (alerte mémoire, arrière-plan, suppression) pendant le chargement : on jette.
            guard generation == loadGeneration else { throw LocalVLMError.interrupted }
            if loadingVariantID == variant.id {
                loadTask = nil
                loadingVariantID = nil
            }
            if let existing = runtime, loadedVariantID == variant.id { return existing }
            runtime = loaded
            loadedVariantID = variant.id
            lastError = nil
            store.setRuntimeState(.loaded)
            return loaded
        } catch let error as LocalVLMError {
            throw error
        } catch {
            let failure = LocalVLMError.loadFailed(error.localizedDescription)
            if generation == loadGeneration {
                loadTask = nil
                loadingVariantID = nil
                lastError = failure
                store.setRuntimeState(.failed(describe(failure)))
            }
            throw failure
        }
    }

    /// Mémoire encore utilisable par l'app avant l'arrêt par iOS (nil si inconnue).
    nonisolated private static func availableMemory() -> Int64? {
        #if os(iOS)
        let available = os_proc_available_memory()
        return available > 0 ? Int64(available) : nil
        #else
        return nil
        #endif
    }

    // MARK: Déchargement

    private func handle(_ event: ModelMemoryEvent) {
        let busy = !generations.isEmpty
        guard policy.shouldUnload(event, isGenerating: busy) else { return }
        unload(reason: .interrupted)
    }

    /// Libère le modèle (la génération en cours est interrompue).
    func unload(reason: LocalVLMError) {
        interruptAll(reason)
        releaseRuntime()
    }

    private func releaseRuntime() {
        let hadModel = runtime != nil || loadTask != nil
        runtime = nil
        loadedVariantID = nil
        warmedVariantID = nil
        loadTask = nil
        loadingVariantID = nil
        loadGeneration += 1
        idleTask?.cancel()
        idleTask = nil
        if hadModel { LocalVLMRuntime.releaseCaches() }
        store.setRuntimeState(.unloaded)
    }

    private func interruptAll(_ reason: LocalVLMError) {
        for (id, task) in generations {
            interruptions[id] = reason
            task.cancel()
        }
    }

    private func checkInterrupted(_ id: Int) throws {
        if let reason = interruptions[id] { throw reason }
        if Task.isCancelled { throw CancellationError() }
    }

    private func beginGeneration() -> Int {
        nextGenerationID += 1
        idleTask?.cancel()
        idleTask = nil
        lastUse = CACurrentMediaTime()
        return nextGenerationID
    }

    private func endGeneration(_ id: Int) {
        generations[id] = nil
        interruptions[id] = nil
        lastUse = CACurrentMediaTime()
        if generations.isEmpty { scheduleIdleUnload() }
    }

    private func scheduleIdleUnload() {
        idleTask?.cancel()
        guard runtime != nil else { return }
        let timeout = policy.idleTimeout
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, timeout) * 1_000_000_000))
            guard !Task.isCancelled, let self = self else { return }
            let idle = CACurrentMediaTime() - self.lastUse
            if self.policy.shouldUnload(.idle(seconds: idle), isGenerating: !self.generations.isEmpty) {
                self.releaseRuntime()
            }
        }
    }

    // MARK: Image

    /// Copie réduite (sRGB 8 bits) à la taille de `LocalModelPrompting.imageTargetSize`. Quelques ms.
    static func resized(_ image: CGImage, maxSide: Int) -> CGImage? {
        guard let size = LocalModelPrompting.imageTargetSize(width: image.width, height: image.height,
                                                              maxSide: maxSide) else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context.makeImage()
    }

    /// Image grise 64 × 64 pour préchauffer l'encodeur d'image.
    private static func makeWarmupImage() -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        return context.makeImage()
    }
}

// MARK: - Choix du moteur

/// IA Apple si elle est réellement disponible, sinon le modèle local (réglage « Moteur de réponse »).
@MainActor
final class RoutedAnswerEngine: AnswerEngine {
    private let apple: (any AnswerEngine)?
    private let local: LocalVLMEngine
    private let store: LocalModelStore

    let isOnDevice = true

    init(apple: (any AnswerEngine)?, local: LocalVLMEngine, store: LocalModelStore) {
        self.apple = apple
        self.local = local
        self.store = store
    }

    private var route: AnswerEngineRoute {
        AnswerEngineRouting.route(preference: store.enginePreference,
                                  appleAvailable: apple?.availability().isAvailable ?? false,
                                  localReady: local.availability().isAvailable)
    }

    private var active: (any AnswerEngine)? {
        switch route {
        case .apple: return apple
        case .local: return local
        case .none: return nil
        }
    }

    var displayName: String {
        if let engine = active { return engine.displayName }
        return "IA locale indisponible"
    }

    var acceptsImages: Bool {
        route == .local && local.acceptsImages
    }

    func availability() -> AnswerAvailability {
        if let engine = active { return engine.availability() }
        switch store.enginePreference {
        case .apple:
            let reason = apple?.availability().message
                ?? "IA Apple indisponible : il faut iOS 26 et un appareil compatible Apple Intelligence."
            return .unavailable(reason + " Vous pouvez choisir « Modèle local » (Réglages › IA locale).")
        case .local:
            return .unavailable(local.availability().message ?? "Modèle local indisponible.")
        case .automatic:
            return .unavailable(local.availability().message ?? "Aucune IA locale disponible.")
        }
    }

    func prewarm() {
        active?.prewarm()
    }

    func stream(prompt: String, maxTokens: Int) -> AsyncThrowingStream<String, Error> {
        stream(prompt: prompt, image: nil, maxTokens: maxTokens)
    }

    func stream(prompt: String, image: CGImage?, maxTokens: Int) -> AsyncThrowingStream<String, Error> {
        guard let engine = active else {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: LocalVLMError.notDownloaded)
            }
        }
        return engine.stream(prompt: prompt, image: image, maxTokens: maxTokens)
    }

    func describe(_ error: Error) -> String {
        if error is LocalVLMError || error is LocalVLMRuntimeError { return local.describe(error) }
        return apple?.describe(error) ?? error.localizedDescription
    }

    func isContextOverflow(_ error: Error) -> Bool {
        apple?.isContextOverflow(error) ?? false
    }
}
