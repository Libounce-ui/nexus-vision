import Foundation

// v0.5 ia-locale — téléchargement d'un modèle local : machine d'états, plan de reprise, espace disque,
// réponses HTTP de reprise (Range), conseils réseau. Logique pure (Foundation seulement), testée.

// MARK: - Échecs

/// Raison d'un échec de téléchargement, avec un message français.
public enum ModelDownloadFailure: Equatable, Sendable {
    /// Réseau perdu ou serveur injoignable (reprise possible).
    case network(String)
    /// Réponse HTTP inattendue.
    case server(status: Int)
    /// Pas assez d'espace libre (octets).
    case insufficientStorage(needed: Int64, available: Int64)
    /// Fichier reçu de la mauvaise taille.
    case sizeMismatch(file: String, expected: Int64, actual: Int64)
    /// Somme SHA-256 différente de celle épinglée : fichier effacé.
    case checksumMismatch(file: String)
    /// Écriture impossible sur l'appareil.
    case storage(String)
    /// Adresse invalide (catalogue incohérent).
    case invalidURL(file: String)

    public var message: String {
        switch self {
        case .network(let detail):
            return detail.isEmpty ? "Connexion perdue. Le téléchargement reprendra où il s'est arrêté."
                                  : "Connexion perdue (\(detail)). Le téléchargement reprendra où il s'est arrêté."
        case .server(let status):
            return "Le serveur Hugging Face a répondu \(status). Réessayez plus tard."
        case .insufficientStorage(let needed, let available):
            return "Espace insuffisant : il faut \(LocalModelFormat.bytes(needed)) libres, il reste \(LocalModelFormat.bytes(available))."
        case .sizeMismatch(let file, _, _):
            return "Fichier « \(file) » incomplet ou altéré : il a été effacé, relancez le téléchargement."
        case .checksumMismatch(let file):
            return "Somme de contrôle incorrecte pour « \(file) » : fichier effacé par sécurité, relancez le téléchargement."
        case .storage(let detail):
            return "Écriture impossible sur l'appareil : \(detail)"
        case .invalidURL(let file):
            return "Adresse de téléchargement invalide pour « \(file) »."
        }
    }

    /// « Réessayer » a du sens (sinon il faut d'abord libérer de l'espace, par exemple).
    public var isRetryable: Bool {
        switch self {
        case .network, .server, .sizeMismatch, .checksumMismatch, .storage: return true
        case .insufficientStorage, .invalidURL: return false
        }
    }
}

// MARK: - Machine d'états

/// Étape du téléchargement d'une variante.
public enum ModelDownloadPhase: Equatable, Sendable {
    case notDownloaded
    /// Feuille de consentement affichée (taille, réseau, espace libre).
    case awaitingConsent
    case downloading(received: Int64, total: Int64)
    /// Réseau indisponible (ou Wi-Fi exigé) : le transfert attend.
    case waitingForNetwork(received: Int64, total: Int64)
    /// En pause (demande de l'utilisateur, app en arrière-plan, relance de l'app) : reprise possible.
    case paused(received: Int64, total: Int64)
    /// Vérification de la somme d'un fichier.
    case verifying(file: String, received: Int64, total: Int64)
    case ready
    case failed(ModelDownloadFailure, received: Int64, total: Int64)
}

/// Événements qui font avancer la machine.
public enum ModelDownloadEvent: Equatable, Sendable {
    /// « Télécharger… » : ouvre la feuille de consentement.
    case requestDownload
    /// Feuille fermée sans accepter.
    case consentDeclined
    /// Transfert lancé (après consentement) ou repris.
    case start(received: Int64, total: Int64)
    case progress(received: Int64)
    case waitingForNetwork
    case networkBack
    case pause
    /// Un fichier est complet : vérification de sa somme.
    case verify(file: String)
    /// Tous les fichiers sont présents et vérifiés.
    case verified
    case fail(ModelDownloadFailure)
    /// Annulation : fichiers partiels effacés.
    case cancel
    /// Suppression du modèle installé (ou des fichiers partiels).
    case delete
    /// État retrouvé sur le disque au lancement.
    case foundInstalled
    case foundPartial(received: Int64, total: Int64)
}

/// Machine d'états du téléchargement. `handle` renvoie faux si l'événement est ignoré dans l'état courant.
public struct ModelDownloadMachine: Equatable, Sendable {
    public private(set) var phase: ModelDownloadPhase
    /// État avant la feuille de consentement (pour y revenir si elle est refusée).
    private var beforeConsent: ModelDownloadPhase?

    public init(phase: ModelDownloadPhase = .notDownloaded) {
        self.phase = phase
        self.beforeConsent = nil
    }

    @discardableResult
    public mutating func handle(_ event: ModelDownloadEvent) -> Bool {
        guard let next = transition(from: phase, on: event) else { return false }
        if case .awaitingConsent = next, phase != .awaitingConsent {
            beforeConsent = phase
        } else if case .awaitingConsent = phase {
            beforeConsent = nil
        }
        phase = next
        return true
    }

    private func transition(from phase: ModelDownloadPhase, on event: ModelDownloadEvent) -> ModelDownloadPhase? {
        switch (phase, event) {

        // Au lancement.
        case (.notDownloaded, .foundInstalled), (.paused, .foundInstalled), (.failed, .foundInstalled):
            return .ready
        case (.notDownloaded, .foundPartial(let r, let t)):
            return .paused(received: Self.clamp(r, t), total: max(0, t))

        // Consentement.
        case (.notDownloaded, .requestDownload), (.failed, .requestDownload), (.paused, .requestDownload):
            return .awaitingConsent
        case (.awaitingConsent, .consentDeclined):
            return beforeConsent ?? .notDownloaded
        case (.awaitingConsent, .start(let r, let t)),
             (.paused, .start(let r, let t)),
             (.failed, .start(let r, let t)),
             (.notDownloaded, .start(let r, let t)):
            return .downloading(received: Self.clamp(r, t), total: max(0, t))

        // Transfert.
        case (.downloading(_, let t), .progress(let r)),
             (.waitingForNetwork(_, let t), .progress(let r)),
             (.verifying(_, _, let t), .progress(let r)):
            return .downloading(received: Self.clamp(r, t), total: t)
        case (.downloading(let r, let t), .waitingForNetwork):
            return .waitingForNetwork(received: r, total: t)
        case (.waitingForNetwork(let r, let t), .networkBack):
            return .downloading(received: r, total: t)
        case (.downloading(let r, let t), .pause),
             (.waitingForNetwork(let r, let t), .pause),
             (.verifying(_, let r, let t), .pause):
            return .paused(received: r, total: t)
        case (.downloading(let r, let t), .verify(let file)),
             (.verifying(_, let r, let t), .verify(let file)):
            return .verifying(file: file, received: r, total: t)
        case (.downloading, .verified), (.verifying, .verified):
            return .ready
        case (.downloading(let r, let t), .fail(let f)),
             (.waitingForNetwork(let r, let t), .fail(let f)),
             (.verifying(_, let r, let t), .fail(let f)),
             (.paused(let r, let t), .fail(let f)):
            return .failed(f, received: r, total: t)
        case (.awaitingConsent, .fail(let f)):
            return .failed(f, received: 0, total: 0)

        // Annulation et suppression.
        case (.downloading, .cancel), (.waitingForNetwork, .cancel), (.verifying, .cancel),
             (.paused, .cancel), (.failed, .cancel), (.awaitingConsent, .cancel):
            return .notDownloaded
        case (.ready, .delete), (.paused, .delete), (.failed, .delete):
            return .notDownloaded

        default:
            return nil
        }
    }

    private static func clamp(_ received: Int64, _ total: Int64) -> Int64 {
        min(max(0, received), max(0, total))
    }

    // MARK: Lecture

    public var received: Int64 {
        switch phase {
        case .downloading(let r, _), .waitingForNetwork(let r, _), .paused(let r, _), .verifying(_, let r, _),
             .failed(_, let r, _):
            return r
        default:
            return 0
        }
    }

    public var total: Int64 {
        switch phase {
        case .downloading(_, let t), .waitingForNetwork(_, let t), .paused(_, let t), .verifying(_, _, let t),
             .failed(_, _, let t):
            return t
        default:
            return 0
        }
    }

    /// Avancement 0…1, ou nil s'il n'y a pas de transfert.
    public var fraction: Double? {
        switch phase {
        case .downloading, .waitingForNetwork, .paused, .verifying, .failed:
            guard total > 0 else { return 0 }
            return min(1, max(0, Double(received) / Double(total)))
        case .ready:
            return 1
        case .notDownloaded, .awaitingConsent:
            return nil
        }
    }

    public var isReady: Bool { phase == .ready }

    /// Un transfert tourne (ou attend le réseau, ou vérifie).
    public var isActive: Bool {
        switch phase {
        case .downloading, .waitingForNetwork, .verifying: return true
        default: return false
        }
    }

    public var canRequestDownload: Bool {
        switch phase {
        case .notDownloaded: return true
        case .failed(let f, _, _): return f.isRetryable || received == 0
        default: return false
        }
    }

    public var canPause: Bool {
        switch phase {
        case .downloading, .waitingForNetwork: return true
        default: return false
        }
    }

    public var canResume: Bool {
        switch phase {
        case .paused: return true
        case .failed(let f, _, _): return f.isRetryable
        default: return false
        }
    }

    public var canCancel: Bool {
        switch phase {
        case .downloading, .waitingForNetwork, .verifying, .paused: return true
        case .failed: return received > 0
        default: return false
        }
    }

    public var canDelete: Bool { phase == .ready }

    /// État en français pour l'interface.
    public var statusText: String {
        switch phase {
        case .notDownloaded:
            return "Modèle non téléchargé"
        case .awaitingConsent:
            return "En attente de votre accord"
        case .downloading(let r, let t):
            return "Téléchargement : \(LocalModelFormat.percent(fraction ?? 0)) (\(LocalModelFormat.bytes(r)) sur \(LocalModelFormat.bytes(t)))"
        case .waitingForNetwork:
            return "En attente du réseau (\(LocalModelFormat.percent(fraction ?? 0)))"
        case .paused:
            return "En pause à \(LocalModelFormat.percent(fraction ?? 0)) : reprise possible"
        case .verifying(let file, _, _):
            return "Vérification de « \(file) »…"
        case .ready:
            return "Prêt · fonctionne hors ligne"
        case .failed(let f, _, _):
            return f.message
        }
    }
}

// MARK: - Plan de reprise

/// Ce qu'il reste à télécharger, d'après ce qui est déjà sur le disque.
public struct ModelTransferPlan: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var file: LocalModelFile
        /// Octets déjà présents dans le fichier partiel (reprise à cette position).
        public var offset: Int64
        /// Fichier final déjà vérifié.
        public var isComplete: Bool

        public init(file: LocalModelFile, offset: Int64, isComplete: Bool) {
            self.file = file
            self.offset = offset
            self.isComplete = isComplete
        }

        /// Il ne reste que la vérification (fichier partiel complet).
        public var needsOnlyVerification: Bool { !isComplete && offset == file.size }
    }

    public var items: [Item]

    public init(items: [Item]) {
        self.items = items
    }

    /// `completed` : fichiers finaux présents (déjà vérifiés) ; `partialSizes` : taille des fichiers
    /// partiels. Un partiel plus grand que prévu est recommencé à zéro.
    public static func make(files: [LocalModelFile], completed: Set<String>,
                            partialSizes: [String: Int64]) -> ModelTransferPlan {
        let items = files.map { file -> Item in
            if completed.contains(file.name) {
                return Item(file: file, offset: file.size, isComplete: true)
            }
            let partial = partialSizes[file.name] ?? 0
            let offset = (partial < 0 || partial > file.size) ? 0 : partial
            return Item(file: file, offset: offset, isComplete: false)
        }
        return ModelTransferPlan(items: items)
    }

    public var totalBytes: Int64 { items.reduce(0) { $0 + $1.file.size } }
    public var receivedBytes: Int64 { items.reduce(0) { $0 + $1.offset } }
    public var remainingBytes: Int64 { max(0, totalBytes - receivedBytes) }
    public var isComplete: Bool { items.allSatisfy(\.isComplete) }
    /// Prochain fichier à traiter (téléchargement ou vérification), dans l'ordre du catalogue.
    public var next: Item? { items.first { !$0.isComplete } }

    /// En-tête `Range` pour reprendre à `offset` (nil si l'on part de zéro).
    public static func rangeHeader(offset: Int64) -> String? {
        offset > 0 ? "bytes=\(offset)-" : nil
    }

    /// Début d'un en-tête `Content-Range: bytes 100-999/1000` (nil si absent ou illisible).
    public static func contentRangeStart(_ header: String?) -> Int64? {
        guard let header = header?.trimmingCharacters(in: .whitespaces).lowercased(),
              header.hasPrefix("bytes ") else { return nil }
        let rest = header.dropFirst("bytes ".count)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return Int64(rest[rest.startIndex..<dash].trimmingCharacters(in: .whitespaces))
    }

    /// Comment traiter la réponse HTTP d'une demande partant de `requestedOffset`.
    public enum ResumeDecision: Equatable, Sendable {
        /// Ajouter à la suite du fichier partiel.
        case append
        /// Le serveur renvoie le fichier entier : repartir de zéro.
        case restart
        /// Rien à recevoir : le fichier partiel est déjà complet.
        case alreadyComplete
        case failure(status: Int)
    }

    public static func decide(status: Int, requestedOffset: Int64, contentRangeStart: Int64?) -> ResumeDecision {
        switch status {
        case 206:
            if requestedOffset > 0, contentRangeStart == requestedOffset { return .append }
            // Plage inattendue : on ne peut pas recoller les morceaux.
            return contentRangeStart == 0 ? .restart : .failure(status: status)
        case 200:
            return .restart
        case 416:
            return requestedOffset > 0 ? .alreadyComplete : .failure(status: status)
        default:
            return .failure(status: status)
        }
    }

    // MARK: Espace disque

    /// Marge de sécurité : 5 % de ce qui reste, au moins 200 Mo (le système a besoin d'air).
    public static func requiredFreeSpace(remaining: Int64) -> Int64 {
        let r = max(0, remaining)
        return r + max(200_000_000, r / 20)
    }

    public enum StorageVerdict: Equatable, Sendable {
        case enough
        /// Espace inconnu (le système ne l'a pas dit) : on tente quand même.
        case unknown
        case insufficient(needed: Int64, available: Int64)
    }

    public static func storageVerdict(remaining: Int64, available: Int64?) -> StorageVerdict {
        guard let available = available, available >= 0 else { return .unknown }
        let needed = requiredFreeSpace(remaining: remaining)
        return available >= needed ? .enough : .insufficient(needed: needed, available: available)
    }
}

// MARK: - Réseau

/// Type de connexion, pour conseiller avant un gros téléchargement.
public enum ModelNetworkKind: String, Equatable, Sendable {
    case wifi, wired, cellular, other, offline
}

public enum ModelNetworkAdvice {
    /// Avertissement à afficher dans la feuille de consentement (nil si tout va bien).
    public static func warning(kind: ModelNetworkKind, isExpensive: Bool, isConstrained: Bool,
                               bytes: Int64) -> String? {
        let size = LocalModelFormat.bytes(bytes)
        switch kind {
        case .offline:
            return "Pas de connexion pour le moment : le téléchargement attendra le réseau."
        case .cellular:
            return "Vous êtes en données mobiles : \(size) seraient décomptés de votre forfait. Wi-Fi conseillé."
        case .wifi, .wired, .other:
            if isConstrained {
                return "Mode données réduites actif : le téléchargement de \(size) peut être bloqué ou lent."
            }
            if isExpensive {
                return "Connexion facturée à l'usage (partage de connexion ?) : \(size) à télécharger. Wi-Fi conseillé."
            }
            return nil
        }
    }

    /// Le transfert peut partir maintenant avec ce réglage (sinon : attente du Wi-Fi).
    public static func canTransfer(kind: ModelNetworkKind, isExpensive: Bool, allowCellular: Bool) -> Bool {
        switch kind {
        case .offline: return false
        case .cellular: return allowCellular
        case .wifi, .wired, .other: return allowCellular || !isExpensive
        }
    }
}
