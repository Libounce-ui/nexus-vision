//
//  LocalVLMRuntime.swift
//  Nexus Vision v0.5 — lot « IA locale »
//
//  Seul fichier qui importe MLX (mlx-swift 0.30.6, mlx-swift-lm 2.30.6) : chargement d'un modèle depuis
//  son dossier local (aucun réseau : `ModelConfiguration(directory:)`), génération en flux, libération.
//  Isolé volontairement : il n'importe pas NexusCore (évite toute ambiguïté de noms entre modules) et ne
//  dépend d'aucun type de l'app. Les autres fichiers ne voient que `LocalVLMRuntime` et `LocalVLMChunk`.
//
//  MLX exige le GPU d'un appareil réel : dans le simulateur (et si les paquets MLX manquent), une version
//  vide est compilée (`isSupported == false`), qui refuse tout chargement.
//

import Foundation
import CoreGraphics

/// Morceau produit pendant la génération.
enum LocalVLMChunk: Sendable {
    /// Texte NON cumulé (à ajouter au précédent).
    case text(String)
    /// Statistiques de fin (jetons du prompt, durée du préremplissage, jetons produits, jetons/s).
    case stats(promptTokens: Int, promptSeconds: Double, generatedTokens: Int, tokensPerSecond: Double)
}

/// Erreurs du moteur d'exécution.
enum LocalVLMRuntimeError: Error {
    case unsupported
}

#if canImport(MLX) && canImport(MLXLMCommon) && canImport(MLXVLM) && canImport(MLXLLM) && !targetEnvironment(simulator)

import CoreImage
import MLX
import MLXLMCommon
import MLXVLM
import MLXLLM

/// Modèle chargé (poids en mémoire GPU). `ModelContainer` sérialise l'accès au modèle : la classe peut
/// être partagée entre tâches.
final class LocalVLMRuntime: @unchecked Sendable {
    static let isSupported = true

    let acceptsImages: Bool
    private let container: MLXLMCommon.ModelContainer

    private init(container: MLXLMCommon.ModelContainer, acceptsImages: Bool) {
        self.container = container
        self.acceptsImages = acceptsImages
    }

    /// Charge le modèle du dossier `directory` (fichiers vérifiés au préalable). Long (lecture de ~1–2 Go) :
    /// à appeler hors du main thread. `vision` : Qwen3-VL (MLXVLM) ; sinon Qwen3 texte (MLXLLM).
    static func load(directory: URL, vision: Bool, cacheLimitBytes: Int) async throws -> LocalVLMRuntime {
        MLX.Memory.cacheLimit = cacheLimitBytes
        let configuration = MLXLMCommon.ModelConfiguration(directory: directory)
        let container: MLXLMCommon.ModelContainer
        if vision {
            container = try await VLMModelFactory.shared.loadContainer(configuration: configuration)
        } else {
            container = try await LLMModelFactory.shared.loadContainer(configuration: configuration)
        }
        return LocalVLMRuntime(container: container, acceptsImages: vision)
    }

    /// Génère une réponse. `image` (déjà réduite) n'est utilisée que par un modèle vision.
    /// Arrêter la lecture du flux (ou annuler la tâche qui le lit) arrête la génération en quelques ms.
    func generate(system: String, prompt: String, image: CGImage?, maxTokens: Int, temperature: Float,
                  prefillStepSize: Int, disableThinking: Bool) async throws -> AsyncStream<LocalVLMChunk> {
        var images: [MLXLMCommon.UserInput.Image] = []
        if acceptsImages, let image = image {
            images.append(.ciImage(CIImage(cgImage: image)))
        }
        let chat: [MLXLMCommon.Chat.Message] = [
            .system(system),
            .user(prompt, images: images),
        ]
        let context: [String: any Sendable]? = disableThinking ? ["enable_thinking": false] : nil
        let input = MLXLMCommon.UserInput(chat: chat, processing: .init(), additionalContext: context)
        let lmInput = try await container.prepare(input: input)
        let parameters = MLXLMCommon.GenerateParameters(maxTokens: maxTokens, temperature: temperature,
                                                         topP: 0.9, repetitionPenalty: 1.05,
                                                         prefillStepSize: prefillStepSize)
        let generations = try await container.generate(input: lmInput, parameters: parameters)
        return AsyncStream { continuation in
            let task = Task {
                for await generation in generations {
                    if Task.isCancelled { break }
                    switch generation {
                    case .chunk(let text):
                        continuation.yield(.text(text))
                    case .info(let info):
                        continuation.yield(.stats(promptTokens: info.promptTokenCount,
                                                  promptSeconds: info.promptTime,
                                                  generatedTokens: info.generationTokenCount,
                                                  tokensPerSecond: info.tokensPerSecond))
                    default:
                        break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Rend au système les tampons GPU en cache (après libération du modèle).
    static func releaseCaches() {
        MLX.Memory.clearCache()
    }
}

#else

/// Simulateur (ou paquets MLX absents) : aucun modèle local possible.
final class LocalVLMRuntime: @unchecked Sendable {
    static let isSupported = false
    let acceptsImages = false

    static func load(directory: URL, vision: Bool, cacheLimitBytes: Int) async throws -> LocalVLMRuntime {
        throw LocalVLMRuntimeError.unsupported
    }

    func generate(system: String, prompt: String, image: CGImage?, maxTokens: Int, temperature: Float,
                  prefillStepSize: Int, disableThinking: Bool) async throws -> AsyncStream<LocalVLMChunk> {
        throw LocalVLMRuntimeError.unsupported
    }

    static func releaseCaches() {}
}

#endif
