import Foundation

// v0.5 ia-locale — catalogue des modèles locaux téléchargeables (logique pure, Foundation seulement).
//
// Chaque variante est épinglée : dépôt Hugging Face, révision (commit git), liste EXACTE des fichiers avec
// leur taille et leur SHA-256. Les sommes des gros fichiers viennent des métadonnées LFS de Hugging Face ;
// celles des petits fichiers ont été calculées sur les fichiers de la révision épinglée (docs/v05/ia-locale.md).
// Le téléchargement se fait directement depuis huggingface.co (aucune copie sur notre dépôt).

/// Un fichier d'un modèle local, vérifié par sa taille et sa somme SHA-256 (hexadécimal minuscule).
public struct LocalModelFile: Equatable, Sendable {
    public var name: String
    public var size: Int64
    public var sha256: String

    public init(name: String, size: Int64, sha256: String) {
        self.name = name
        self.size = size
        self.sha256 = sha256
    }
}

/// Nature du modèle : vision-langage (voit l'image) ou texte seul.
public enum LocalModelKind: String, Equatable, Sendable {
    case vision
    case text
}

/// Une variante de modèle local (une révision précise d'un dépôt Hugging Face).
public struct LocalModelVariant: Equatable, Sendable, Identifiable {
    public var id: String
    /// « Qwen3-VL 2B (vision) ».
    public var displayName: String
    /// Phrase courte pour l'interface.
    public var summary: String
    public var kind: LocalModelKind
    /// Dépôt Hugging Face (« mlx-community/Qwen3-VL-2B-Instruct-4bit »).
    public var repository: String
    /// Révision épinglée (commit git complet).
    public var revision: String
    public var files: [LocalModelFile]
    /// Licence du modèle (code ET poids), en clair.
    public var license: String
    /// Modèle d'origine (« Qwen/Qwen3-VL-2B-Instruct »).
    public var baseModel: String
    /// Mémoire estimée une fois chargé et en génération (poids + cache + activations), en octets.
    public var estimatedMemoryBytes: Int64

    public init(id: String, displayName: String, summary: String, kind: LocalModelKind, repository: String,
                revision: String, files: [LocalModelFile], license: String, baseModel: String,
                estimatedMemoryBytes: Int64) {
        self.id = id
        self.displayName = displayName
        self.summary = summary
        self.kind = kind
        self.repository = repository
        self.revision = revision
        self.files = files
        self.license = license
        self.baseModel = baseModel
        self.estimatedMemoryBytes = estimatedMemoryBytes
    }

    /// Le modèle voit l'image (recadrage de l'objet ou image entière).
    public var acceptsImages: Bool { kind == .vision }

    /// Taille totale à télécharger (octets).
    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    /// Révision abrégée (12 caractères) pour l'affichage et le nom de dossier.
    public var shortRevision: String { String(revision.prefix(12)) }

    /// Nom du dossier local : change avec la révision (une nouvelle révision = un nouveau dossier).
    public var folderName: String { "\(id)-\(shortRevision)" }

    /// Adresse de téléchargement direct d'un fichier sur Hugging Face, à la révision épinglée.
    public func downloadURL(for file: LocalModelFile) -> URL? {
        LocalModelCatalog.downloadURL(repository: repository, revision: revision, file: file.name)
    }

    public func file(named name: String) -> LocalModelFile? {
        files.first { $0.name == name }
    }
}

/// Catalogue fixe des variantes et choix selon la mémoire de l'appareil.
public enum LocalModelCatalog {

    /// Au-dessus de ce seuil de mémoire physique (octets), la variante « vision » est recommandée.
    /// Un appareil vendu « 6 Go » déclare un peu moins de 6 Gio ; l'iPhone 12 (4 Go) déclare ≈ 3,7 Go,
    /// l'iPad Pro M4 8 Go ou 16 Go.
    public static let visionMemoryThreshold: UInt64 = 5_500_000_000

    /// Qwen3-VL 2B Instruct, quantifié 4 bits pour MLX (langage 4 bits, encodeur d'image en bf16).
    /// Licence Apache-2.0 (Qwen/Qwen3-VL-2B-Instruct et conversion mlx-community).
    public static let vision = LocalModelVariant(
        id: "qwen3-vl-2b-4bit",
        displayName: "Qwen3-VL 2B (vision)",
        summary: "Voit l'image de la caméra et répond en français.",
        kind: .vision,
        repository: "mlx-community/Qwen3-VL-2B-Instruct-4bit",
        revision: "9c4f5209e57b31f4b9dfba735de3fb983739c9cc",
        files: [
            LocalModelFile(name: "config.json", size: 7_137,
                           sha256: "6e992843f82cbaf02e8eae2f1c803f8a56f70951fa8a1f30fc1bf8d9ec2d7ec3"),
            LocalModelFile(name: "generation_config.json", size: 269,
                           sha256: "1e241830b48b397cb0900101421df5450baddc7adf01e5fc86b5615865f3bae4"),
            LocalModelFile(name: "preprocessor_config.json", size: 782,
                           sha256: "93585062a80db5e8ca038efc7726a3e6411d9db948472d81d63c6303993be8c5"),
            LocalModelFile(name: "tokenizer_config.json", size: 5_445,
                           sha256: "81ec7bb9530159b326c0bef1d0b6c33d392090524014ea3f0123a3c1eb9c2af5"),
            LocalModelFile(name: "chat_template.jinja", size: 5_292,
                           sha256: "3636d0f0bd6bef02654cdffdc447b79cb2cef8ab02cc75267345946291a489e4"),
            LocalModelFile(name: "tokenizer.json", size: 11_422_654,
                           sha256: "aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4"),
            LocalModelFile(name: "model.safetensors", size: 1_782_040_921,
                           sha256: "4750d95a2162829e127a94e83ac350d498d02070aab216c4687da48804a06ffb"),
        ],
        license: "Apache-2.0 (Qwen, Alibaba Cloud)",
        baseModel: "Qwen/Qwen3-VL-2B-Instruct",
        estimatedMemoryBytes: 2_250_000_000)

    /// Qwen3 1.7B, quantifié 4 bits pour MLX : texte seul (reçoit le nom reconnu et le texte lu, pas l'image).
    /// Pour les appareils à 4 Go de mémoire (iPhone 12). Licence Apache-2.0.
    public static let compact = LocalModelVariant(
        id: "qwen3-1.7b-4bit",
        displayName: "Qwen3 1.7B (compact, texte)",
        summary: "Plus léger ; ne voit pas l'image : répond d'après le nom reconnu et le texte lu.",
        kind: .text,
        repository: "mlx-community/Qwen3-1.7B-4bit",
        revision: "3b1b1768f8f8cf8351c712464f906e86c2b8269e",
        files: [
            LocalModelFile(name: "config.json", size: 937,
                           sha256: "507a6701220524eb8b283425bf0856a9ae4f21f4052e563896ddd668994b1dc7"),
            LocalModelFile(name: "tokenizer_config.json", size: 9_706,
                           sha256: "253153d0738ceb4c668d2eff957714dd2bea0b56de772a9fdccd96cbf517e6a0"),
            LocalModelFile(name: "tokenizer.json", size: 11_422_654,
                           sha256: "aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4"),
            LocalModelFile(name: "model.safetensors", size: 968_080_210,
                           sha256: "0e86d9677e519323849eac1bc272caae88567a481ff188c431f70be543d9995f"),
        ],
        license: "Apache-2.0 (Qwen, Alibaba Cloud)",
        baseModel: "Qwen/Qwen3-1.7B",
        estimatedMemoryBytes: 1_300_000_000)

    public static let all: [LocalModelVariant] = [vision, compact]

    public static func variant(id: String) -> LocalModelVariant? {
        all.first { $0.id == id }
    }

    /// Variante recommandée selon la mémoire physique : vision à partir de ~6 Go, compacte en dessous.
    public static func recommended(physicalMemory: UInt64) -> LocalModelVariant {
        physicalMemory >= visionMemoryThreshold ? vision : compact
    }

    /// La variante tient confortablement sur cet appareil (sinon : avertissement, risque d'arrêt par iOS).
    public static func isComfortable(_ variant: LocalModelVariant, physicalMemory: UInt64) -> Bool {
        switch variant.kind {
        case .vision: return physicalMemory >= visionMemoryThreshold
        case .text: return true
        }
    }

    /// `https://huggingface.co/<dépôt>/resolve/<révision>/<fichier>` ; nil si un élément est invalide.
    public static func downloadURL(repository: String, revision: String, file: String) -> URL? {
        let parts = repository.split(separator: "/")
        guard parts.count == 2, parts.allSatisfy({ isSafeComponent(String($0)) }),
              isSafeComponent(revision), isSafeComponent(file) else { return nil }
        return URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file)")
    }

    /// Lettres, chiffres, « . », « _ », « - » seulement (pas de « .. », pas de « / »).
    static func isSafeComponent(_ s: String) -> Bool {
        guard !s.isEmpty, s != ".", s != "..", !s.contains("..") else { return false }
        return s.unicodeScalars.allSatisfy { c in
            (c.value >= 0x30 && c.value <= 0x39) || (c.value >= 0x41 && c.value <= 0x5A)
                || (c.value >= 0x61 && c.value <= 0x7A) || c == "." || c == "_" || c == "-"
        }
    }
}

// MARK: - Formats français

/// Tailles et pourcentages en français (« 1,8 Go », « 980 Mo », « 42 % »), en unités décimales comme iOS.
public enum LocalModelFormat {

    public static func bytes(_ value: Int64) -> String {
        let v = Double(max(0, value))
        if v >= 1_000_000_000 {
            return decimal(v / 1_000_000_000, fractionDigits: v >= 10_000_000_000 ? 0 : 1) + " Go"
        }
        if v >= 1_000_000 {
            return decimal(v / 1_000_000, fractionDigits: 0) + " Mo"
        }
        if v >= 1_000 {
            return decimal(v / 1_000, fractionDigits: 0) + " Ko"
        }
        return "\(Int64(v)) o"
    }

    /// « 42 % » (arrondi à l'entier, borné à 0…100).
    public static func percent(_ fraction: Double) -> String {
        let f = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        return "\(Int((f * 100).rounded(.down))) %"
    }

    /// Nombre avec virgule décimale (indépendant de la langue de l'appareil, pour les tests).
    static func decimal(_ value: Double, fractionDigits: Int) -> String {
        guard fractionDigits > 0 else { return "\(Int(value.rounded()))" }
        let factor = pow(10.0, Double(fractionDigits))
        let scaled = Int((value * factor).rounded())
        let whole = scaled / Int(factor)
        let frac = scaled % Int(factor)
        var fracText = "\(frac)"
        while fracText.count < fractionDigits { fracText = "0" + fracText }
        return "\(whole),\(fracText)"
    }
}
