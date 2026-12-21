//
//  ModelStore.swift
//  Nexus Vision v0.5 — lot « IA locale »
//
//  Gestion des modèles locaux téléchargeables (`LocalModelCatalog`, NexusCore) :
//  - téléchargement DIRECT depuis huggingface.co, à une révision épinglée, seulement après la feuille de
//    consentement (taille, réseau, espace libre) ; jamais automatique, jamais dans le simulateur (donc
//    jamais en CI) ;
//  - progression, pause, reprise (fichiers `.part` + Range), annulation, suppression ;
//  - vérification de la taille et de la somme SHA-256 de chaque fichier avant de le garder ;
//  - stockage dans Application Support/NexusModels, exclu de la sauvegarde iCloud/iTunes (invisible dans
//    Fichiers) ; un fichier témoin `nexus-verified.json` marque un modèle complet et vérifié ;
//  - réglages persistés : variante choisie, moteur de réponse préféré.
//  Machine d'états, plan de reprise et vérifications : NexusCore (`ModelDownloadMachine`, `ModelTransferPlan`,
//  `ModelIntegrity`), testés.
//

import Foundation
import UIKit
import Network
import NexusCore

/// Dernières mesures de génération (affichées dans les réglages ; RAM seulement).
struct LocalModelStats: Equatable {
    var promptTokens: Int
    var promptSeconds: Double
    var generatedTokens: Int
    var tokensPerSecond: Double
}

/// État du modèle en mémoire.
enum LocalModelRuntimeState: Equatable {
    case unloaded
    case loading
    case loaded
    case failed(String)

    var label: String {
        switch self {
        case .unloaded: return "Non chargé (chargé à la première question)"
        case .loading: return "Chargement en mémoire…"
        case .loaded: return "Chargé en mémoire"
        case .failed(let message): return message
        }
    }
}

/// Réseau courant (NWPathMonitor ; aucune autorisation requise, rien d'enregistré).
struct LocalModelNetworkStatus: Equatable {
    var kind: ModelNetworkKind = .other
    var isExpensive = false
    var isConstrained = false

    var label: String {
        switch kind {
        case .wifi: return isExpensive ? "Wi-Fi (facturé à l'usage)" : "Wi-Fi"
        case .wired: return "Ethernet"
        case .cellular: return "Données mobiles"
        case .other: return "Connecté"
        case .offline: return "Hors ligne"
        }
    }
}

@MainActor
final class LocalModelStore: ObservableObject {

    static let shared = LocalModelStore()

    // MARK: État publié

    @Published private(set) var machines: [String: ModelDownloadMachine] = [:]
    @Published var selectedVariantID: String {
        didSet { UserDefaults.standard.set(selectedVariantID, forKey: Keys.variant) }
    }
    @Published var enginePreference: AnswerEnginePreference {
        didSet { UserDefaults.standard.set(enginePreference.rawValue, forKey: Keys.preference) }
    }
    @Published private(set) var network = LocalModelNetworkStatus()
    @Published private(set) var runtimeState: LocalModelRuntimeState = .unloaded
    @Published private(set) var lastStats: LocalModelStats? = nil
    @Published private(set) var freeBytes: Int64? = nil

    /// Mémoire physique de l'appareil (octets).
    let physicalMemory: UInt64
    let recommendedVariant: LocalModelVariant

    /// Appelé quand un modèle est supprimé ou annulé (le moteur le décharge).
    var onModelRemoved: ((String) -> Void)?

    // MARK: État interne

    private enum Keys {
        static let variant = "nexus.localModel.variant.v1"
        static let preference = "nexus.answers.enginePreference.v1"
    }
    private static let markerName = "nexus-verified.json"
    private static let partSuffix = ".part"

    private struct Transfer {
        let variantID: String
        let token: Int
        var allowCellular: Bool
        var downloader: ModelFileDownloader?
        /// Octets des fichiers déjà terminés (le fichier en cours s'y ajoute).
        var baseReceived: Int64
    }

    private struct VerifiedMarker: Codable {
        var id: String
        var revision: String
        var files: [String: String]
    }

    private var transfer: Transfer?
    private var transferToken = 0
    /// Données mobiles autorisées dans la feuille de consentement, par variante (pour les reprises).
    private var cellularConsent: [String: Bool] = [:]
    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "nexus.model.network", qos: .utility)
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Variante à reprendre au retour au premier plan (transfert suspendu par iOS).
    private var resumeOnForeground: (id: String, allowCellular: Bool)?
    private var observers: [NSObjectProtocol] = []

    private init() {
        let memory = ProcessInfo.processInfo.physicalMemory
        physicalMemory = memory
        let recommended = LocalModelCatalog.recommended(physicalMemory: memory)
        recommendedVariant = recommended
        let storedID = UserDefaults.standard.string(forKey: Keys.variant)
        selectedVariantID = storedID.flatMap { LocalModelCatalog.variant(id: $0)?.id } ?? recommended.id
        let storedPreference = UserDefaults.standard.string(forKey: Keys.preference)
        enginePreference = storedPreference.flatMap { AnswerEnginePreference(rawValue: $0) } ?? .automatic

        scanDisk()

        monitor.pathUpdateHandler = Self.makePathHandler(owner: self)
        monitor.start(queue: monitorQueue)

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.enteredBackground() }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.enteringForeground() }
        })
    }

    // MARK: Lecture

    var selectedVariant: LocalModelVariant {
        LocalModelCatalog.variant(id: selectedVariantID) ?? recommendedVariant
    }

    func machine(for variant: LocalModelVariant) -> ModelDownloadMachine {
        machines[variant.id] ?? ModelDownloadMachine()
    }

    var selectedMachine: ModelDownloadMachine { machine(for: selectedVariant) }

    /// Variante choisie, si elle est téléchargée et vérifiée (le moteur local l'utilise).
    var readyVariant: LocalModelVariant? {
        selectedMachine.isReady ? selectedVariant : nil
    }

    /// MLX fonctionne ici (faux dans le simulateur) : sinon aucun téléchargement n'est proposé.
    var isSupported: Bool { LocalVLMRuntime.isSupported }

    /// Un transfert est en cours pour une autre variante que `variant`.
    func isBusyWithOtherVariant(than variant: LocalModelVariant) -> Bool {
        guard let t = transfer else { return false }
        return t.variantID != variant.id
    }

    /// Message quand le modèle local n'est pas prêt (pour la feuille « Analyse »).
    var notReadyMessage: String {
        let variant = selectedVariant
        let m = machine(for: variant)
        switch m.phase {
        case .downloading, .waitingForNetwork, .verifying:
            return "Modèle local en cours de téléchargement (\(LocalModelFormat.percent(m.fraction ?? 0))) : il sera utilisable à la fin, hors ligne."
        case .paused:
            return "Téléchargement du modèle local en pause (\(LocalModelFormat.percent(m.fraction ?? 0))) : reprenez-le dans Réglages › IA locale."
        case .failed(let failure, _, _):
            return "Téléchargement du modèle local interrompu : \(failure.message)"
        case .ready:
            return "Modèle local prêt."
        case .notDownloaded, .awaitingConsent:
            return "Modèle local non téléchargé : touchez « Télécharger » (\(LocalModelFormat.bytes(variant.totalBytes)), une seule fois, Wi-Fi conseillé). Il fonctionnera ensuite hors ligne."
        }
    }

    // MARK: Fichiers

    /// Application Support/NexusModels (créé et exclu de la sauvegarde au premier téléchargement).
    var rootURL: URL? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true) else { return nil }
        return support.appendingPathComponent("NexusModels", isDirectory: true)
    }

    /// Dossier d'une variante (même sans le créer).
    func directory(for variant: LocalModelVariant) -> URL {
        let root = rootURL ?? FileManager.default.temporaryDirectory.appendingPathComponent("NexusModels", isDirectory: true)
        return root.appendingPathComponent(variant.folderName, isDirectory: true)
    }

    private func finalURL(_ file: LocalModelFile, in variant: LocalModelVariant) -> URL {
        directory(for: variant).appendingPathComponent(file.name, isDirectory: false)
    }

    private func partURL(_ file: LocalModelFile, in variant: LocalModelVariant) -> URL {
        directory(for: variant).appendingPathComponent(file.name + Self.partSuffix, isDirectory: false)
    }

    /// Ce qui est déjà sur le disque pour `variant`.
    func plan(for variant: LocalModelVariant) -> ModelTransferPlan {
        var completed: Set<String> = []
        var partial: [String: Int64] = [:]
        for file in variant.files {
            if ModelFileHasher.size(of: finalURL(file, in: variant)) == file.size {
                completed.insert(file.name)
            } else if let size = ModelFileHasher.size(of: partURL(file, in: variant)) {
                partial[file.name] = size
            }
        }
        return ModelTransferPlan.make(files: variant.files, completed: completed, partialSizes: partial)
    }

    private func markerIsValid(for variant: LocalModelVariant) -> Bool {
        let url = directory(for: variant).appendingPathComponent(Self.markerName)
        guard let data = try? Data(contentsOf: url),
              let marker = try? JSONDecoder().decode(VerifiedMarker.self, from: data) else { return false }
        guard marker.id == variant.id, marker.revision == variant.revision else { return false }
        return variant.files.allSatisfy { marker.files[$0.name] == $0.sha256 }
    }

    private func writeMarker(for variant: LocalModelVariant) throws {
        var files: [String: String] = [:]
        for file in variant.files { files[file.name] = file.sha256 }
        let marker = VerifiedMarker(id: variant.id, revision: variant.revision, files: files)
        let data = try JSONEncoder().encode(marker)
        try data.write(to: directory(for: variant).appendingPathComponent(Self.markerName), options: .atomic)
    }

    /// État de chaque variante d'après le disque (au lancement).
    private func scanDisk() {
        var result: [String: ModelDownloadMachine] = [:]
        for variant in LocalModelCatalog.all {
            var machine = ModelDownloadMachine()
            if FileManager.default.fileExists(atPath: directory(for: variant).path) {
                let plan = plan(for: variant)
                if plan.isComplete && markerIsValid(for: variant) {
                    machine.handle(.foundInstalled)
                } else if plan.receivedBytes > 0 {
                    machine.handle(.foundPartial(received: plan.receivedBytes, total: plan.totalBytes))
                }
            }
            result[variant.id] = machine
        }
        machines = result
    }

    /// Espace libre pour un usage important (iOS peut libérer des caches pour l'obtenir).
    func refreshFreeSpace() {
        guard let url = rootURL?.deletingLastPathComponent() else { freeBytes = nil; return }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        freeBytes = values?.volumeAvailableCapacityForImportantUsage
    }

    private func prepareDirectory(for variant: LocalModelVariant) throws {
        guard var root = rootURL else { throw CocoaError(.fileNoSuchFile) }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        try fm.createDirectory(at: directory(for: variant), withIntermediateDirectories: true)
    }

    // MARK: Actions (interface)

    /// « Télécharger… » : la feuille de consentement va s'afficher.
    func requestDownload(_ variant: LocalModelVariant) {
        guard isSupported else { return }
        refreshFreeSpace()
        update(variant) { $0.handle(.requestDownload) }
    }

    /// Feuille fermée sans accepter.
    func declineConsent(_ variant: LocalModelVariant) {
        update(variant) { $0.handle(.consentDeclined) }
    }

    /// Consentement donné (ou reprise) : lance le transfert.
    func startDownload(_ variant: LocalModelVariant, allowCellular: Bool) {
        guard isSupported else { return }
        if let current = transfer {
            if current.variantID == variant.id { return }
            // Un seul transfert à la fois : l'autre variante est mise en pause.
            if let other = LocalModelCatalog.variant(id: current.variantID) { pauseDownload(other) }
        }
        let plan = plan(for: variant)
        refreshFreeSpace()
        if case .insufficient(let needed, let available) =
            ModelTransferPlan.storageVerdict(remaining: plan.remainingBytes, available: freeBytes) {
            update(variant) { m in
                if !m.handle(.start(received: plan.receivedBytes, total: plan.totalBytes)) { return }
                m.handle(.fail(.insufficientStorage(needed: needed, available: available)))
            }
            return
        }
        do {
            try prepareDirectory(for: variant)
        } catch {
            update(variant) { m in
                m.handle(.start(received: plan.receivedBytes, total: plan.totalBytes))
                m.handle(.fail(.storage(error.localizedDescription)))
            }
            return
        }
        cellularConsent[variant.id] = allowCellular
        transferToken += 1
        transfer = Transfer(variantID: variant.id, token: transferToken, allowCellular: allowCellular,
                            downloader: nil, baseReceived: 0)
        update(variant) { $0.handle(.start(received: plan.receivedBytes, total: plan.totalBytes)) }
        beginBackgroundTime()
        processNext(variant)
    }

    /// Reprise après une pause ou un échec réessayable (sans nouvelle feuille de consentement).
    func resumeDownload(_ variant: LocalModelVariant) {
        startDownload(variant, allowCellular: cellularConsent[variant.id] ?? false)
    }

    func pauseDownload(_ variant: LocalModelVariant) {
        guard let t = transfer, t.variantID == variant.id else { return }
        transfer = nil
        t.downloader?.cancel()
        update(variant) { $0.handle(.pause) }
        endBackgroundTime()
    }

    /// Annulation : transfert arrêté, fichiers de la variante effacés.
    func cancelDownload(_ variant: LocalModelVariant) {
        if let t = transfer, t.variantID == variant.id {
            transfer = nil
            t.downloader?.cancel()
            endBackgroundTime()
        }
        if resumeOnForeground?.id == variant.id { resumeOnForeground = nil }
        removeFiles(of: variant)
        update(variant) { $0.handle(.cancel) }
        onModelRemoved?(variant.id)
    }

    /// Suppression du modèle installé (ou d'un téléchargement en pause / en échec).
    func deleteModel(_ variant: LocalModelVariant) {
        if let t = transfer, t.variantID == variant.id { cancelDownload(variant); return }
        removeFiles(of: variant)
        update(variant) { m in
            if !m.handle(.delete) { m.handle(.cancel) }
        }
        onModelRemoved?(variant.id)
        refreshFreeSpace()
    }

    private func removeFiles(of variant: LocalModelVariant) {
        try? FileManager.default.removeItem(at: directory(for: variant))
    }

    // MARK: Enchaînement des fichiers

    private func isCurrent(_ token: Int, _ variant: LocalModelVariant) -> Bool {
        guard let t = transfer else { return false }
        return t.token == token && t.variantID == variant.id
    }

    private func processNext(_ variant: LocalModelVariant) {
        guard let t = transfer, t.variantID == variant.id else { return }
        let plan = plan(for: variant)
        guard let item = plan.next else {
            finish(variant)
            return
        }
        transfer?.baseReceived = plan.receivedBytes - item.offset
        if item.needsOnlyVerification {
            verify(item.file, of: variant, token: t.token)
            return
        }
        guard let url = variant.downloadURL(for: item.file) else {
            fail(variant, .invalidURL(file: item.file.name))
            return
        }
        let downloader = ModelFileDownloader(url: url, partURL: partURL(item.file, in: variant),
                                             startOffset: item.offset, allowCellular: t.allowCellular,
                                             handler: Self.makeDownloadHandler(owner: self, variantID: variant.id,
                                                                               fileName: item.file.name,
                                                                               token: t.token))
        transfer?.downloader = downloader
        downloader.start()
    }

    /// Rappel du téléchargeur (file série) → main thread. Fabriqué hors acteur.
    nonisolated private static func makeDownloadHandler(owner: LocalModelStore, variantID: String, fileName: String,
                                                        token: Int) -> (ModelFileDownloader.Event) -> Void {
        return { [weak owner] event in
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated {
                    _ = owner?.handleDownloadEvent(event, variantID: variantID, fileName: fileName, token: token)
                }
            }
        }
    }

    private func handleDownloadEvent(_ event: ModelFileDownloader.Event, variantID: String, fileName: String,
                                     token: Int) {
        guard let variant = LocalModelCatalog.variant(id: variantID), isCurrent(token, variant),
              let file = variant.file(named: fileName) else { return }
        switch event {
        case .progress(let bytes):
            let received = (transfer?.baseReceived ?? 0) + bytes
            update(variant) { $0.handle(.progress(received: received)) }
        case .waiting:
            update(variant) { $0.handle(.waitingForNetwork) }
        case .finished:
            transfer?.downloader = nil
            verify(file, of: variant, token: token)
        case .failed(let failure):
            transfer?.downloader = nil
            switch failure {
            case .sizeMismatch, .checksumMismatch:
                try? FileManager.default.removeItem(at: partURL(file, in: variant))
            default:
                break
            }
            fail(variant, failure)
        case .cancelled:
            break   // pause ou annulation : déjà traitées
        }
    }

    /// Taille puis SHA-256 (CryptoKit, hors main thread) ; fichier gardé seulement s'il est exact.
    private func verify(_ file: LocalModelFile, of variant: LocalModelVariant, token: Int) {
        update(variant) { $0.handle(.verify(file: file.name)) }
        let part = partURL(file, in: variant)
        let final = finalURL(file, in: variant)
        Task { @MainActor [weak self] in
            let size = ModelFileHasher.size(of: part) ?? -1
            var verdict = ModelIntegrity.verdict(for: file, actualSize: size, actualSHA256: nil)
            if verdict == .ok {
                let digest = await Task.detached(priority: .utility) { () -> String? in
                    try? ModelFileHasher.sha256Hex(of: part)
                }.value
                verdict = ModelIntegrity.verdict(for: file, actualSize: size, actualSHA256: digest ?? "")
            }
            guard let self = self, self.isCurrent(token, variant) else { return }
            if let failure = ModelIntegrity.failure(for: verdict, file: file) {
                try? FileManager.default.removeItem(at: part)
                self.fail(variant, failure)
                return
            }
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
                try fm.moveItem(at: part, to: final)
            } catch {
                self.fail(variant, .storage(error.localizedDescription))
                return
            }
            self.processNext(variant)
        }
    }

    private func finish(_ variant: LocalModelVariant) {
        do {
            try writeMarker(for: variant)
        } catch {
            fail(variant, .storage(error.localizedDescription))
            return
        }
        transfer = nil
        update(variant) { m in
            if !m.handle(.verified) {
                m.handle(.foundInstalled)
            }
        }
        endBackgroundTime()
        refreshFreeSpace()
    }

    private func fail(_ variant: LocalModelVariant, _ failure: ModelDownloadFailure) {
        if let t = transfer, t.variantID == variant.id {
            t.downloader?.cancel()
            transfer = nil
        }
        update(variant) { $0.handle(.fail(failure)) }
        endBackgroundTime()
    }

    private func update(_ variant: LocalModelVariant, _ body: (inout ModelDownloadMachine) -> Void) {
        var machine = machines[variant.id] ?? ModelDownloadMachine()
        body(&machine)
        if machines[variant.id] != machine {
            machines[variant.id] = machine
        }
    }

    // MARK: Arrière-plan

    private func beginBackgroundTime() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "nexus.model.download") { [weak self] in
            MainActor.assumeIsolated { _ = self?.backgroundTimeExpired() }
        }
    }

    private func endBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// iOS va suspendre l'app : pause propre (fichier partiel gardé), reprise au retour.
    private func backgroundTimeExpired() {
        if let t = transfer, let variant = LocalModelCatalog.variant(id: t.variantID) {
            resumeOnForeground = (t.variantID, t.allowCellular)
            pauseDownload(variant)
        }
        endBackgroundTime()
    }

    private func enteredBackground() {
        // Le transfert continue tant qu'iOS accorde du temps (`beginBackgroundTask`), puis passe en pause.
        if let t = transfer {
            resumeOnForeground = (t.variantID, t.allowCellular)
        }
    }

    private func enteringForeground() {
        refreshFreeSpace()
        guard let pending = resumeOnForeground else { return }
        resumeOnForeground = nil
        guard transfer == nil, let variant = LocalModelCatalog.variant(id: pending.id) else { return }
        if case .paused = machine(for: variant).phase {
            startDownload(variant, allowCellular: pending.allowCellular)
        }
    }

    // MARK: Réseau

    nonisolated private static func makePathHandler(owner: LocalModelStore) -> @Sendable (NWPath) -> Void {
        return { [weak owner] path in
            let status = Self.status(from: path)
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated {
                    _ = owner?.networkChanged(status)
                }
            }
        }
    }

    nonisolated private static func status(from path: NWPath) -> LocalModelNetworkStatus {
        guard path.status == .satisfied else {
            return LocalModelNetworkStatus(kind: .offline, isExpensive: false, isConstrained: false)
        }
        let kind: ModelNetworkKind
        if path.usesInterfaceType(.wifi) {
            kind = .wifi
        } else if path.usesInterfaceType(.wiredEthernet) {
            kind = .wired
        } else if path.usesInterfaceType(.cellular) {
            kind = .cellular
        } else {
            kind = .other
        }
        return LocalModelNetworkStatus(kind: kind, isExpensive: path.isExpensive, isConstrained: path.isConstrained)
    }

    private func networkChanged(_ status: LocalModelNetworkStatus) {
        if status != network { network = status }
    }

    // MARK: Moteur (appelé par LocalVLMEngine)

    func setRuntimeState(_ state: LocalModelRuntimeState) {
        if runtimeState != state { runtimeState = state }
    }

    func recordStats(_ stats: LocalModelStats) {
        lastStats = stats
    }
}
