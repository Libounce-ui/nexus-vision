//
//  ModelDownloader.swift
//  Nexus Vision v0.5 — lot « IA locale »
//
//  Téléchargement d'UN fichier de modèle depuis Hugging Face, avec reprise (en-tête Range) dans un fichier
//  partiel `<nom>.part`. Session éphémère dédiée : aucun cache HTTP (1,8 Go !), aucun cookie, aucun
//  identifiant envoyé ; attente du réseau (`waitsForConnectivity`) ; données mobiles seulement si
//  l'utilisateur l'a autorisé. Décisions de reprise : `ModelTransferPlan.decide` (NexusCore, testé).
//  Les événements sont rendus sur la file série du délégué ; `LocalModelStore` les ramène sur le main thread.
//

import Foundation
import QuartzCore
import CryptoKit
import NexusCore

/// Somme SHA-256 d'un fichier, par morceaux de 8 Mo (CryptoKit, accéléré). Appeler hors du main thread.
enum ModelFileHasher {
    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data? = try autoreleasepool { try handle.read(upToCount: 8 << 20) }
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return ModelIntegrity.hex(hasher.finalize())
    }

    /// Taille d'un fichier (octets), nil s'il n'existe pas.
    static func size(of url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return (attributes[.size] as? NSNumber)?.int64Value
    }
}

/// Un téléchargement de fichier (à usage unique).
final class ModelFileDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    enum Event {
        /// Octets du fichier présents sur le disque (partiel compris).
        case progress(Int64)
        /// Pas de réseau utilisable (ou Wi-Fi exigé) : la session attend.
        case waiting
        case finished
        case failed(ModelDownloadFailure)
        /// Arrêt demandé (pause, annulation) : le fichier partiel est gardé.
        case cancelled
    }

    private let url: URL
    private let partURL: URL
    private let startOffset: Int64
    private let allowCellular: Bool
    private let handler: (Event) -> Void
    private let queue: OperationQueue

    // État accédé uniquement sur `queue`.
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var failure: ModelDownloadFailure?
    private var alreadyComplete = false
    private var cancelledByUser = false
    private var lastReport = 0.0

    /// `handler` est appelé sur une file série interne (jamais le main thread).
    init(url: URL, partURL: URL, startOffset: Int64, allowCellular: Bool, handler: @escaping (Event) -> Void) {
        self.url = url
        self.partURL = partURL
        self.startOffset = max(0, startOffset)
        self.allowCellular = allowCellular
        self.handler = handler
        let queue = OperationQueue()
        queue.name = "nexus.model.download"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        self.queue = queue
        super.init()
    }

    func start() {
        queue.addOperation { [self] in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.waitsForConnectivity = true
            configuration.allowsCellularAccess = allowCellular
            configuration.allowsExpensiveNetworkAccess = allowCellular
            configuration.allowsConstrainedNetworkAccess = allowCellular
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 6 * 3600
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            let task = session.dataTask(with: makeRequest(url))
            self.session = session
            self.task = task
            task.resume()
        }
    }

    /// Arrête le transfert ; le fichier partiel reste pour une reprise.
    func cancel() {
        queue.addOperation { [self] in
            cancelledByUser = true
            if let task = task {
                task.cancel()
            } else {
                handler(.cancelled)
            }
        }
    }

    private func makeRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // Octets bruts : les positions de reprise portent sur le fichier tel quel.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range = ModelTransferPlan.rangeHeader(offset: startOffset) {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        return request
    }

    // MARK: Délégué (file `queue`)

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Hugging Face redirige vers son CDN : on garde la plage demandée, en HTTPS seulement.
        guard let target = request.url, target.scheme == "https" else {
            completionHandler(nil)
            return
        }
        var redirected = request
        redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range = ModelTransferPlan.rangeHeader(offset: startOffset) {
            redirected.setValue(range, forHTTPHeaderField: "Range")
        }
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        handler(.waiting)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = .server(status: 0)
            completionHandler(.cancel)
            return
        }
        let rangeStart = ModelTransferPlan.contentRangeStart(http.value(forHTTPHeaderField: "Content-Range"))
        switch ModelTransferPlan.decide(status: http.statusCode, requestedOffset: startOffset,
                                        contentRangeStart: rangeStart) {
        case .append:
            openFile(append: true)
        case .restart:
            openFile(append: false)
        case .alreadyComplete:
            alreadyComplete = true
            completionHandler(.cancel)
            return
        case .failure(let status):
            failure = .server(status: status)
            completionHandler(.cancel)
            return
        }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, let handle = handle else { return }
        do {
            try handle.write(contentsOf: data)
            written += Int64(data.count)
        } catch {
            failure = .storage(error.localizedDescription)
            dataTask.cancel()
            return
        }
        let now = CACurrentMediaTime()
        if now - lastReport >= 0.25 {
            lastReport = now
            handler(.progress(written))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let handle = handle {
            try? handle.synchronize()
            try? handle.close()
        }
        handle = nil
        self.task = nil
        session.finishTasksAndInvalidate()
        self.session = nil

        if let failure = failure {
            handler(.failed(failure))
        } else if alreadyComplete {
            handler(.progress(startOffset))
            handler(.finished)
        } else if cancelledByUser {
            handler(.cancelled)
        } else if let error = error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                handler(.cancelled)
            } else {
                handler(.failed(.network(error.localizedDescription)))
            }
        } else {
            handler(.progress(written))
            handler(.finished)
        }
    }

    // MARK: Fichier partiel

    private func openFile(append: Bool) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: partURL.path) {
            guard fm.createFile(atPath: partURL.path, contents: nil) else {
                failure = .storage("création de « \(partURL.lastPathComponent) » impossible")
                return
            }
        }
        do {
            let h = try FileHandle(forWritingTo: partURL)
            if append {
                written = Int64(try h.seekToEnd())
                if written != startOffset {
                    // Le fichier partiel a changé depuis la demande : on ne recolle pas des morceaux incertains.
                    try? h.close()
                    failure = .sizeMismatch(file: partURL.lastPathComponent, expected: startOffset, actual: written)
                    return
                }
            } else {
                try h.truncate(atOffset: 0)
                written = 0
            }
            handle = h
        } catch {
            failure = .storage(error.localizedDescription)
        }
    }
}
