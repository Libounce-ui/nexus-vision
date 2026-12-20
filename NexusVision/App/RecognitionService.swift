//
//  RecognitionService.swift
//  Nexus Vision v0.3
//
//  Chargement du vocabulaire ouvert (vecteurs texte SigLIP 2 pré-calculés en CI) et des objets appris.
//  Fonctions pures, appelées hors du main thread ; aucune n'interrompt l'app si un fichier manque :
//  sans vocabulaire, l'app passe en mode « détecteur seul » avec les fiches COCO.
//
//  Fichiers du bundle (copiés par project.yml depuis NexusVision/Resources/Models/Vocabulary) :
//    Vocabulary/vocabulary.json, Vocabulary/text_embeddings.f16, Vocabulary/meta.json
//  Objets appris : Application Support/TaughtObjects.json (vecteurs et noms seulement, aucune image).
//

import Foundation
import NexusCore

/// Résultat du chargement (valeurs, aucune référence vers l'interface).
struct RecognitionAssets: Sendable {
    var vocabulary: Vocabulary?
    var classifier: OpenVocabClassifier?
    /// Explication en français si le vocabulaire est absent ou invalide.
    var problem: String?
    var temperature: Double
    var taught: TaughtObjectStore
}

enum RecognitionService {

    static let subdirectory = "Vocabulary"
    static let taughtFileName = "TaughtObjects.json"

    /// Contenu de `meta.json` (champs facultatifs : un fichier partiel ne bloque rien).
    struct Meta: Decodable {
        var dim: Int?
        var count: Int?
        var logitScale: Double?
        var logitBias: Double?
        var model: String?
    }

    /// Cherche une ressource dans `Vocabulary/` puis à la racine du bundle.
    static func resourceURL(_ name: String, _ ext: String, bundle: Bundle = .main) -> URL? {
        if let url = bundle.url(forResource: name, withExtension: ext, subdirectory: subdirectory) { return url }
        if let url = bundle.url(forResource: name, withExtension: ext, subdirectory: "Models/" + subdirectory) { return url }
        return bundle.url(forResource: name, withExtension: ext)
    }

    /// Température du softmax : `logitScale` de SigLIP est parfois publié en log (≈ 4,7) ou déjà exponentié (≈ 110).
    static func temperature(from meta: Meta?) -> Double {
        guard let s = meta?.logitScale, s.isFinite, s > 0 else { return OpenVocabConfig().temperature }
        let t = s < 10 ? exp(s) : s
        return min(max(t, 1), 1000)
    }

    /// Charge tout (vocabulaire + objets appris). Long (quelques dizaines de ms) : jamais sur le main thread.
    static func loadAll() -> RecognitionAssets {
        let taught = loadTaughtStore()
        guard let vocabURL = resourceURL("vocabulary", "json") else {
            return RecognitionAssets(vocabulary: nil, classifier: nil,
                                     problem: "Vocabulaire absent (détecteur seul, 80 classes COCO)",
                                     temperature: OpenVocabConfig().temperature, taught: taught)
        }
        let vocabulary: Vocabulary
        do {
            let data = try Data(contentsOf: vocabURL, options: .mappedIfSafe)
            vocabulary = try Vocabulary.load(from: data)
        } catch {
            return RecognitionAssets(vocabulary: nil, classifier: nil,
                                     problem: "Vocabulaire illisible (détecteur seul)",
                                     temperature: OpenVocabConfig().temperature, taught: taught)
        }

        var meta: Meta?
        if let metaURL = resourceURL("meta", "json"), let data = try? Data(contentsOf: metaURL) {
            meta = try? JSONDecoder().decode(Meta.self, from: data)
        }
        let temperature = Self.temperature(from: meta)
        let dim = (meta?.dim ?? 0) > 0 ? (meta?.dim ?? 768) : 768

        guard let matrixURL = resourceURL("text_embeddings", "f16"),
              let matrixData = try? Data(contentsOf: matrixURL, options: .mappedIfSafe),
              let matrix = EmbeddingMatrix(halfData: matrixData, dim: dim) else {
            return RecognitionAssets(vocabulary: vocabulary, classifier: nil,
                                     problem: "Vecteurs texte absents (fiches COCO seulement)",
                                     temperature: temperature, taught: taught)
        }
        guard matrix.rows == vocabulary.entries.count, matrix.rows > 0 else {
            // Désaccord vocabulaire / matrice : un mauvais alignement donnerait de faux noms. On s'abstient.
            return RecognitionAssets(vocabulary: vocabulary, classifier: nil,
                                     problem: "Vocabulaire et vecteurs incohérents (\(vocabulary.entries.count) / \(matrix.rows))",
                                     temperature: temperature, taught: taught)
        }
        var config = OpenVocabConfig()
        config.temperature = temperature
        let classifier = OpenVocabClassifier(vocabulary: vocabulary, text: matrix, config: config)
        return RecognitionAssets(vocabulary: vocabulary, classifier: classifier, problem: nil,
                                 temperature: temperature, taught: taught)
    }

    // MARK: Objets appris (Application Support, vecteurs seulement)

    static func taughtStoreURL() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent(taughtFileName)
    }

    static func loadTaughtStore() -> TaughtObjectStore {
        guard let url = taughtStoreURL(), let data = try? Data(contentsOf: url) else { return TaughtObjectStore() }
        return (try? JSONDecoder().decode(TaughtObjectStore.self, from: data)) ?? TaughtObjectStore()
    }

    /// Écrit le magasin (atomique). Magasin vide : le fichier est supprimé.
    static func saveTaughtStore(_ store: TaughtObjectStore) throws {
        guard let url = taughtStoreURL() else { throw CocoaError(.fileNoSuchFile) }
        if store.objects.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(store)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static let saveQueue = DispatchQueue(label: "nexus.vision.taught-objects", qos: .utility)

    /// Écriture en arrière-plan, dans l'ordre des demandes (file série).
    static func saveInBackground(_ store: TaughtObjectStore) {
        saveQueue.async {
            do {
                try saveTaughtStore(store)
            } catch {
                NSLog("Nexus Vision : enregistrement des objets appris impossible (%@)", error.localizedDescription)
            }
        }
    }

    /// « 1 312 » (espace fine insécable, usage français).
    static func frenchCount(_ n: Int) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? String(n)
    }
}
