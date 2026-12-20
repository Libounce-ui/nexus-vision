import Foundation

// MARK: - Entrée du vocabulaire

/// Un objet du quotidien du vocabulaire ouvert : noms anglais (pour le modèle SigLIP) et fiche française
/// (pour l'utilisateur). Format décrit dans `docs/ARCHITECTURE.md` (v0.3, « Format du vocabulaire »).
public struct VocabularyEntry: Codable, Equatable, Sendable {
    /// Identifiant unique snake_case ascii (« mug », « cell_phone »).
    public var id: String
    /// Nom français en minuscules (« mug »).
    public var fr: String
    /// Nom français avec article (« un mug »).
    public var frArticle: String
    /// 1 à 4 noms anglais, le premier est le principal.
    public var en: [String]
    public var category: String
    public var usage: String
    /// Classe COCO parente (libellé exact de `COCO.labels`), ou `nil`.
    public var coco: String?
    /// Catégorie LVIS v1, ou `nil`.
    public var lvis: String?

    public init(id: String, fr: String, frArticle: String, en: [String], category: String, usage: String,
                coco: String? = nil, lvis: String? = nil) {
        self.id = id
        self.fr = fr
        self.frArticle = frArticle
        self.en = en
        self.category = category
        self.usage = usage
        self.coco = coco
        self.lvis = lvis
    }

    private enum CodingKeys: String, CodingKey {
        case id, fr, frArticle, en, category, usage, coco, lvis
    }

    /// Décodage tolérant : seuls `id` et `fr` sont obligatoires ; `frArticle` → `fr`, `en` → `[id]`,
    /// `category` → « Divers », `usage` → "".
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        fr = try c.decode(String.self, forKey: .fr)
        frArticle = try c.decodeIfPresent(String.self, forKey: .frArticle) ?? fr
        let names = try c.decodeIfPresent([String].self, forKey: .en) ?? []
        en = names.isEmpty ? [id.replacingOccurrences(of: "_", with: " ")] : names
        category = try c.decodeIfPresent(String.self, forKey: .category) ?? "Divers"
        usage = try c.decodeIfPresent(String.self, forKey: .usage) ?? ""
        coco = try c.decodeIfPresent(String.self, forKey: .coco)
        lvis = try c.decodeIfPresent(String.self, forKey: .lvis)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(fr, forKey: .fr)
        try c.encode(frArticle, forKey: .frArticle)
        try c.encode(en, forKey: .en)
        try c.encode(category, forKey: .category)
        try c.encode(usage, forKey: .usage)
        try c.encodeIfPresent(coco, forKey: .coco)
        try c.encodeIfPresent(lvis, forKey: .lvis)
    }
}

// MARK: - Vocabulaire

/// Liste ordonnée d'entrées ; la ligne i de la matrice des vecteurs texte correspond à `entries[i]`.
public struct Vocabulary: Sendable {
    public let entries: [VocabularyEntry]
    private let indexByID: [String: Int]
    private let indexByCOCO: [String: Int]

    /// En cas d'identifiants en double, la première entrée gagne pour `entry(id:)` / `index(of:)`.
    public init(entries: [VocabularyEntry]) {
        self.entries = entries
        var byID: [String: Int] = [:]
        var byCOCO: [String: Int] = [:]
        for (i, e) in entries.enumerated() {
            if byID[e.id] == nil { byID[e.id] = i }
            if let c = e.coco {
                let key = Self.normalizedCOCO(c)
                if byCOCO[key] == nil { byCOCO[key] = i }
            }
        }
        indexByID = byID
        indexByCOCO = byCOCO
    }

    /// Format `{"version":1,"entries":[…]}`. Lève l'erreur de `JSONDecoder` si le JSON est invalide.
    public static func load(from data: Data) throws -> Vocabulary {
        struct File: Decodable {
            let version: Int?
            let entries: [VocabularyEntry]
        }
        let file = try JSONDecoder().decode(File.self, from: data)
        return Vocabulary(entries: file.entries)
    }

    public var count: Int { entries.count }

    public func entry(id: String) -> VocabularyEntry? {
        guard let i = indexByID[id] else { return nil }
        return entries[i]
    }

    public func index(of id: String) -> Int? {
        indexByID[id]
    }

    /// Entrée dont l'`id` est le libellé COCO normalisé (« cell phone » → `cell_phone`) ; à défaut, la première
    /// entrée dont `coco` vaut ce libellé. Jamais d'entrée pour « person ».
    public func entry(forCOCO label: String) -> VocabularyEntry? {
        let key = Self.normalizedCOCO(label)
        guard !key.isEmpty, key != "person" else { return nil }
        if let i = indexByID[key] { return entries[i] }
        if let i = indexByCOCO[key] { return entries[i] }
        return nil
    }

    /// Indice de `entry(forCOCO:)`.
    public func index(forCOCO label: String) -> Int? {
        guard let e = entry(forCOCO: label) else { return nil }
        return indexByID[e.id]
    }

    /// « Cell Phone », « cell-phone » → `cell_phone`.
    public static func normalizedCOCO(_ label: String) -> String {
        label.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
    }
}
