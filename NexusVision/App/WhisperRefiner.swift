//
//  WhisperRefiner.swift
//  Nexus Vision v0.5 — voix
//
//  Correction des sous-titres par Whisper SUR L'APPAREIL (WhisperKit d'Argmax, licence MIT ; modèles Core ML
//  argmaxinc/whisperkit-coreml, licence MIT). Le texte d'Apple s'affiche tout de suite ; chaque phrase
//  terminée est retranscrite par Whisper puis remplacée (CaptionService + NexusCore `HybridCaptionMerger`).
//   • Modèle choisi selon l'appareil (NexusCore `WhisperModelCatalog`) : Large v3 Turbo compressé (~627 Mo)
//     sur iPad à puce M, Small (~487 Mo) sur iPhone 12, Base (~147 Mo) ailleurs.
//   • Téléchargement UNIQUEMENT après accord explicite (feuille de consentement, taille affichée, alerte hors
//     Wi-Fi), depuis huggingface.co ; stocké dans Application Support (exclu des sauvegardes), supprimable.
//   • Aucun audio n'est envoyé ni écrit : Whisper reçoit en mémoire les quelques secondes d'une phrase.
//   • Modèle déchargé en cas d'alerte mémoire et en arrière-plan.
//

import Foundation
import Combine
import UIKit
import Network
import NexusCore
#if canImport(WhisperKit)
import WhisperKit
#endif

@MainActor
final class SpeechModelManager: ObservableObject, SpeechRefining {
    static let shared = SpeechModelManager()

    enum State: Equatable {
        /// WhisperKit absent de cette compilation.
        case unavailable
        case notInstalled
        case downloading(Double?)
        /// Chargement / spécialisation Core ML (long au premier lancement).
        case preparing
        /// Installé, chargé à la demande.
        case installed
        /// Chargé en mémoire, prêt.
        case ready
        case failed(String)
    }

    // MARK: État publié

    @Published private(set) var state: State = .notInstalled
    /// Modèle installé (variante), nil si aucun.
    @Published private(set) var installedVariant: String?
    /// Correction activée par l'utilisateur (n'a d'effet qu'avec un modèle installé).
    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Keys.enabled) }
    }
    /// Modèle choisi pour le prochain téléchargement.
    @Published var selectedVariant: String
    /// Réseau cellulaire / point d'accès (téléchargement déconseillé).
    @Published private(set) var isExpensiveNetwork = false
    @Published private(set) var isOffline = false
    /// Durée de la dernière correction (s) et durée audio correspondante, pour le diagnostic.
    @Published private(set) var lastRefineSeconds: Double?
    @Published private(set) var lastAudioSeconds: Double?

    /// Modèles proposés pour cet appareil, le conseillé en premier.
    let options: [WhisperModelOption]
    let deviceIdentifier: String

    var recommended: WhisperModelOption { options.first ?? WhisperModelCatalog.base }
    var selectedOption: WhisperModelOption {
        WhisperModelCatalog.option(variant: selectedVariant) ?? recommended
    }
    var installedOption: WhisperModelOption? {
        installedVariant.flatMap { WhisperModelCatalog.option(variant: $0) }
    }

    static var isSupportedBuild: Bool {
        #if canImport(WhisperKit)
        return true
        #else
        return false
        #endif
    }

    // MARK: SpeechRefining

    var isRefinementActive: Bool {
        guard Self.isSupportedBuild, isEnabled, installedVariant != nil else { return false }
        switch state {
        case .installed, .ready, .preparing: return true
        default: return false
        }
    }

    func prepareRefinement() {
        guard isRefinementActive, state == .installed else { return }
        loadTask = Task { [weak self] in await self?.loadIfNeeded() }
    }

    func refine(_ samples: [Float]) async -> String? {
        guard isRefinementActive, !samples.isEmpty else { return nil }
        if state != .ready { await loadIfNeeded() }
        guard state == .ready else { return nil }
        let begin = ProcessInfo.processInfo.systemUptime
        let text = await worker.transcribe(samples)
        lastRefineSeconds = ProcessInfo.processInfo.systemUptime - begin
        lastAudioSeconds = Double(samples.count) / 16_000
        return text
    }

    // MARK: Interne

    private enum Keys {
        static let enabled = "nexus.voice.whisper.enabled.v1"
        static let variant = "nexus.voice.whisper.variant.v1"
        static let installed = "nexus.voice.whisper.installed.v1"
        static let folder = "nexus.voice.whisper.folder.v1"
    }

    private let defaults = UserDefaults.standard
    private let worker = WhisperWorker()
    private var downloadTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private let pathMonitor = NWPathMonitor()

    private init() {
        let identifier = Self.hardwareIdentifier()
        deviceIdentifier = identifier
        let memoryGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        options = WhisperModelCatalog.options(deviceIdentifier: identifier, physicalMemoryGB: memoryGB)
        let d = UserDefaults.standard
        isEnabled = (d.object(forKey: Keys.enabled) as? Bool) ?? true
        let stored = d.string(forKey: Keys.variant)
        selectedVariant = stored.flatMap { WhisperModelCatalog.option(variant: $0)?.variant }
            ?? (options.first ?? WhisperModelCatalog.base).variant
        if !Self.isSupportedBuild {
            state = .unavailable
        } else if let variant = d.string(forKey: Keys.installed), let folder = modelFolderURL(),
                  FileManager.default.fileExists(atPath: folder.path) {
            installedVariant = variant
            state = .installed
        } else {
            state = .notInstalled
        }
        installObservers()
    }

    // MARK: - Téléchargement (après consentement)

    /// Espace libre (octets) pour un téléchargement important.
    var freeDiskBytes: Int64? {
        let url = Self.storageRoot()
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    func hasRoomFor(_ option: WhisperModelOption) -> Bool {
        guard let free = freeDiskBytes else { return true }
        // Modèle + marge (spécialisation Core ML, fichiers temporaires).
        return free > Int64(option.downloadMB) * 2 * 1_048_576 + 300 * 1_048_576
    }

    /// Télécharge puis charge le modèle choisi. N'appeler qu'après l'accord de l'utilisateur.
    func download(_ option: WhisperModelOption) {
        #if canImport(WhisperKit)
        guard downloadTask == nil else { return }
        guard hasRoomFor(option) else {
            state = .failed("Espace insuffisant : il faut environ \(option.downloadMB * 2) Mo libres.")
            return
        }
        selectedVariant = option.variant
        defaults.set(option.variant, forKey: Keys.variant)
        state = .downloading(0)
        let base = Self.storageRoot()
        downloadTask = Task { [weak self] in
            do {
                let folder = try await WhisperKit.download(variant: option.variant, downloadBase: base,
                                                           progressCallback: { progress in
                    let fraction = progress.totalUnitCount > 0 ? progress.fractionCompleted : nil
                    Task { @MainActor in
                        SpeechModelManager.shared.downloadProgressed(fraction)
                    }
                })
                guard let self else { return }
                self.downloadTask = nil
                Self.excludeFromBackup(base)
                self.defaults.set(Self.relativePath(of: folder), forKey: Keys.folder)
                self.defaults.set(option.variant, forKey: Keys.installed)
                await self.worker.unload()
                self.installedVariant = option.variant
                self.state = .installed
                // Premier chargement tout de suite : tokenizer récupéré pendant que le réseau est là,
                // spécialisation Core ML faite une fois pour toutes.
                await self.loadIfNeeded()
            } catch {
                guard let self else { return }
                self.downloadTask = nil
                if error is CancellationError || Task.isCancelled {
                    self.state = self.installedVariant == nil ? .notInstalled : .installed
                } else {
                    self.state = .failed("Téléchargement impossible : \(error.localizedDescription)")
                }
            }
        }
        #endif
    }

    fileprivate func networkChanged(expensive: Bool, offline: Bool) {
        if isExpensiveNetwork != expensive { isExpensiveNetwork = expensive }
        if isOffline != offline { isOffline = offline }
    }

    fileprivate func downloadProgressed(_ fraction: Double?) {
        guard case .downloading = state else { return }
        state = .downloading(fraction)
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        state = installedVariant == nil ? .notInstalled : .installed
    }

    /// Supprime le modèle (fichiers et tokenizer) de l'appareil.
    func deleteModel() {
        downloadTask?.cancel()
        downloadTask = nil
        loadTask?.cancel()
        loadTask = nil
        Task { [weak self] in
            guard let self else { return }
            await self.worker.unload()
            try? FileManager.default.removeItem(at: Self.storageRoot())
            self.defaults.removeObject(forKey: Keys.installed)
            self.defaults.removeObject(forKey: Keys.folder)
            self.installedVariant = nil
            self.state = Self.isSupportedBuild ? .notInstalled : .unavailable
        }
    }

    /// Libère la mémoire (le modèle reste installé).
    func unload() {
        loadTask?.cancel()
        loadTask = nil
        Task { [weak self] in
            guard let self else { return }
            await self.worker.unload()
            if self.state == .ready || self.state == .preparing { self.state = .installed }
        }
    }

    var sizeOnDiskMB: Int? {
        guard installedVariant != nil else { return nil }
        let root = Self.storageRoot()
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey]) else {
            return nil
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return Int(total / 1_048_576)
    }

    // MARK: - Chargement

    private func loadIfNeeded() async {
        guard installedVariant != nil, let folder = modelFolderURL() else { return }
        switch state {
        case .ready, .preparing, .downloading: return
        default: break
        }
        state = .preparing
        let ok = await worker.load(folder: folder, tokenizerBase: Self.storageRoot())
        if case .preparing = state {
            state = ok ? .ready : .failed("Modèle Whisper illisible : supprimez-le puis téléchargez-le à nouveau (Wi-Fi conseillé).")
        }
    }

    private func modelFolderURL() -> URL? {
        guard let relative = defaults.string(forKey: Keys.folder), !relative.isEmpty else { return nil }
        return Self.storageRoot().appendingPathComponent(relative, isDirectory: true)
    }

    // MARK: - Stockage

    /// Application Support/NexusSpeechModels (le chemin du conteneur peut changer : on garde un chemin relatif).
    static func storageRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("NexusSpeechModels", isDirectory: true)
        if !FileManager.default.fileExists(atPath: root.path) {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            excludeFromBackup(root)
        }
        return root
    }

    private static func relativePath(of folder: URL) -> String {
        let root = storageRoot().standardizedFileURL.path
        let path = folder.standardizedFileURL.path
        guard path.hasPrefix(root) else { return folder.lastPathComponent }
        return String(path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    static func hardwareIdentifier() -> String {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "simulator"
        #else
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        let identifier = mirror.children.reduce(into: "") { result, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            result.append(Character(UnicodeScalar(UInt8(value))))
        }
        return identifier
        #endif
    }

    // MARK: - Mémoire, arrière-plan, réseau

    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.unload() }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.unload() }
        })
        pathMonitor.pathUpdateHandler = { path in
            let expensive = path.isExpensive
            let offline = path.status != .satisfied
            Task { @MainActor in
                SpeechModelManager.shared.networkChanged(expensive: expensive, offline: offline)
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "nexus.voice.network"))
    }
}

// MARK: - WhisperKit (file série)

/// Accès à WhisperKit, un appel à la fois (acteur). 16 kHz mono en entrée, texte français en sortie.
actor WhisperWorker {
    #if canImport(WhisperKit)
    private var kit: WhisperKit?
    #endif

    func load(folder: URL, tokenizerBase: URL) async -> Bool {
        #if canImport(WhisperKit)
        if kit != nil { return true }
        do {
            let config = WhisperKitConfig(modelFolder: folder.path,
                                          tokenizerFolder: tokenizerBase,
                                          verbose: false,
                                          logLevel: .error,
                                          prewarm: true,
                                          load: true,
                                          download: false)
            kit = try await WhisperKit(config)
            return true
        } catch {
            kit = nil
            return false
        }
        #else
        return false
        #endif
    }

    func unload() async {
        #if canImport(WhisperKit)
        if let kit {
            await kit.unloadModels()
        }
        kit = nil
        #endif
    }

    func transcribe(_ samples: [Float]) async -> String? {
        #if canImport(WhisperKit)
        guard let kit else { return nil }
        // Français imposé (pas de détection), pas d'horodatage, une seule relance en cas de texte douteux :
        // une phrase de quelques secondes doit sortir vite.
        let options = DecodingOptions(verbose: false,
                                      task: .transcribe,
                                      language: "fr",
                                      temperature: 0,
                                      temperatureFallbackCount: 1,
                                      usePrefillPrompt: true,
                                      detectLanguage: false,
                                      skipSpecialTokens: true,
                                      withoutTimestamps: true,
                                      suppressBlank: true)
        do {
            let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
            let text = results.map(\.text).joined(separator: " ")
            return WhisperTextFilter.clean(text)
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }
}
