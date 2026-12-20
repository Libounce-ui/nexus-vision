import Foundation

// MARK: - Fiches

/// Fiche locale décrivant une CATÉGORIE générique d'objet. Elle ne déduit jamais le contenu
/// (d'une bouteille, d'un sac…), le titre d'un livre ou l'identité d'une personne.
public struct ObjectFiche: Equatable, Sendable {
    public let key: String            // ex. "cup"
    public let name: String           // "tasse"
    public let withArticle: String    // "une tasse"
    public let summary: String        // phrase courte générique
    public let usage: String          // « À quoi ça sert ? »

    public init(key: String, name: String, withArticle: String, summary: String, usage: String) {
        self.key = key
        self.name = name
        self.withArticle = withArticle
        self.summary = summary
        self.usage = usage
    }
}

/// Étiquette du classifieur et sa confiance dans [0,1].
public struct LabelScore: Equatable, Sendable {
    public let identifier: String
    public let confidence: Double

    public init(identifier: String, confidence: Double) {
        self.identifier = identifier
        self.confidence = confidence
    }
}

/// Décision d'abstention : on n'affirme une catégorie que si elle est nettement en tête.
public enum ClassificationDecision: Equatable, Sendable {
    case confident(LabelScore)
    case uncertain([LabelScore])      // 1 à 3 candidats plausibles
    case nothing

    /// confident si top >= minConfidence ET (top - second) >= minMargin ; uncertain si top >= floor ; sinon nothing.
    public static func decide(_ labels: [LabelScore], minConfidence: Double = 0.35, minMargin: Double = 0.10, floor: Double = 0.12) -> ClassificationDecision {
        let sorted = labels
            .filter { $0.confidence.isFinite && !$0.identifier.isEmpty }
            .sorted { $0.confidence > $1.confidence }
        guard let top = sorted.first else { return .nothing }
        let second = sorted.count > 1 ? sorted[1].confidence : 0
        if top.confidence >= minConfidence && top.confidence - second >= minMargin {
            return .confident(top)
        }
        if top.confidence >= floor {
            let candidates = sorted.filter { $0.confidence >= floor }.prefix(3)
            return .uncertain(Array(candidates))
        }
        return .nothing
    }
}

// MARK: - Base de connaissances

/// Fiches françaises embarquées + table d'alias vers les identifiants du classifieur Apple
/// (`VNClassifyImageRequest`, identifiants anglais en minuscules avec « _ »).
public struct KnowledgeBase: Sendable {
    public static let shared = KnowledgeBase()

    private let fiches: [String: ObjectFiche]
    private let aliases: [String: String]
    private let translations: [String: String]
    private let excluded: Set<String>

    public init() {
        var f: [String: ObjectFiche] = [:]
        for fiche in Self.builtinFiches { f[fiche.key] = fiche }
        for fiche in Self.cocoFiches { f[fiche.key] = fiche }
        fiches = f

        var a: [String: String] = [:]
        for (key, ids) in Self.builtinAliases {
            a[Self.canonical(key)] = key
            for id in ids { a[Self.canonical(id)] = key }
        }
        // v0.2 : les noms COCO (et leurs alias) passent après ceux de la v0.1 et les priment en cas de collision.
        for fiche in Self.cocoFiches {
            a[Self.canonical(fiche.key)] = fiche.key
        }
        for (key, ids) in Self.cocoAliases {
            for id in ids { a[Self.canonical(id)] = key }
        }
        aliases = a
        translations = Self.builtinTranslations
        excluded = Self.builtinExclusions
    }

    /// Clés des fiches disponibles, triées. Les clés v0.2 sont les noms COCO tels quels (« cell phone », « tv »…).
    public var supportedKeys: [String] {
        fiches.keys.sorted()
    }

    // MARK: v0.2 — objets, personnes, matières

    /// Vrai seulement pour un identifiant qui désigne un OBJET ayant une fiche. Filtre les matières, scènes,
    /// couleurs et textures que renvoie le classifieur générique d'Apple (wood, metal, plastic, textile,
    /// indoor, structure…), ainsi que les personnes (jamais de fiche).
    public func isObjectLabel(_ identifier: String) -> Bool {
        let id = Self.canonical(identifier)
        guard !id.isEmpty, !Self.materialAndSceneWords.contains(id), !isPersonLabel(id) else { return false }
        return fiche(for: id) != nil
    }

    /// Identifiants désignant une personne (catégorie seulement : Nexus n'identifie jamais qui c'est).
    public func isPersonLabel(_ identifier: String) -> Bool {
        let id = Self.canonical(identifier)
        if Self.personWords.contains(id) { return true }
        if let s = Self.singular(id), Self.personWords.contains(s) { return true }
        return false
    }

    /// Réponse fixe à « qu'est-ce que c'est ? » pour une personne.
    public static let personReply = "C'est une personne — Nexus ne cherche pas à identifier qui c'est."
    /// Réponse fixe à « à quoi ça sert ? » pour une personne.
    public static let personUsageReply = "C'est une personne, pas un objet : je n'ai pas de fiche d'usage, et Nexus ne cherche pas à identifier qui c'est."

    /// Matières, scènes, couleurs, textures et catégories trop vagues renvoyées par le classifieur d'Apple
    /// (identifiants canoniques : minuscules, « _ »). Utilisé par `isObjectLabel(_:)`.
    /// Ne contient volontairement ni « glass » (fiche « verre ») ni « orange » (classe COCO).
    public static let materialAndSceneWords: Set<String> = [
        // Matières
        "wood", "wood_processed", "wooden", "lumber", "plywood", "timber", "metal", "steel", "iron", "aluminum",
        "aluminium", "copper", "brass", "chrome", "plastic", "plastic_wrap", "rubber", "foam", "textile",
        "fabric", "cloth", "cotton", "wool", "silk", "denim", "velvet", "leather", "suede", "felt", "lace",
        "paper", "cardboard", "carton", "stone", "rock", "concrete", "cement", "brick", "marble", "granite",
        "ceramic", "porcelain", "clay", "tile", "tiles", "material", "materials", "surface",
        // Scènes, lieux, éléments d'architecture
        "structure", "indoor", "outdoor", "interior", "interior_room", "interior_design", "room", "home",
        "house", "building", "architecture", "office", "kitchen", "bathroom", "bedroom", "living_room",
        "wall", "floor", "flooring", "ceiling", "window", "door", "stairs", "hallway", "street", "road",
        "city", "landscape", "nature", "sky", "cloud", "clouds", "land", "ground", "grass", "water",
        "liquid", "sand", "snow", "night", "sunset", "sunlight", "light", "lighting", "shadow", "darkness",
        // Couleurs, motifs, textures, aspect de l'image
        "color", "colour", "red", "blue", "green", "yellow", "purple", "pink", "brown", "black", "white",
        "gray", "grey", "beige", "gold", "silver", "pattern", "texture", "striped", "stripes", "plaid",
        "polka_dots", "checkered", "abstract", "blurry", "blur", "screenshot", "text", "document",
        "handwriting", "illustration", "art", "drawing", "painting", "graphics",
        // Catégories trop vagues pour une fiche
        "object", "thing", "item", "machine", "equipment", "device", "furniture", "decoration", "accessory",
        "accessories", "consumer_electronics", "electronics", "tableware", "kitchenware", "container",
    ]

    static let personWords: Set<String> = [
        "person", "people", "human", "adult", "child", "kid", "baby", "toddler", "teen", "teenager",
        "man", "woman", "boy", "girl", "men", "women", "children", "face", "selfie", "portrait", "crowd",
    ]

    /// Fiche pour un identifiant du classifieur Apple, via la table d'alias
    /// (ex. "cup","mug","coffee_mug" → cup ; "bottle","water_bottle","wine_bottle" → bottle ; "book","notebook" → book).
    /// Un identifiant inconnu renvoie `nil`.
    public func fiche(for identifier: String) -> ObjectFiche? {
        guard let k = self.key(for: identifier) else { return nil }
        return fiches[k]
    }

    /// v0.3 — fiche d'une hypothèse fusionnée. Objet appris ou personne : `nil`. Hypothèse avec usage (entrée du
    /// vocabulaire) : fiche construite depuis l'hypothèse (nom, article, usage ; résumé = catégorie). Sinon fiche
    /// embarquée de son identifiant (classe COCO du détecteur), ou `nil`.
    public func fiche(for guess: ObjectGuess) -> ObjectFiche? {
        if guess.source == .taught || guess.isPerson || isPersonLabel(guess.id) { return nil }
        if let usage = guess.usage?.trimmingCharacters(in: .whitespacesAndNewlines), !usage.isEmpty {
            let summary = guess.category.map { "Catégorie : \($0)." } ?? ""
            let article = guess.article.isEmpty ? guess.name : guess.article
            return ObjectFiche(key: guess.id, name: guess.name, withArticle: article, summary: summary, usage: usage)
        }
        return fiche(for: guess.id)
    }

    /// Clé de fiche correspondant à un identifiant du classifieur, `nil` si aucune.
    /// Essaie : identifiant exact, singulier, puis dernier mot d'un composé (« door_key » → key).
    public func key(for identifier: String) -> String? {
        let id = Self.canonical(identifier)
        guard !id.isEmpty, !excluded.contains(id) else { return nil }
        if let k = aliases[id] { return k }
        if let s = Self.singular(id), let k = aliases[s] { return k }
        if let last = id.split(separator: "_").last.map(String.init), last != id {
            if let k = aliases[last] { return k }
            if let s = Self.singular(last), let k = aliases[s] { return k }
        }
        return nil
    }

    /// Nom français lisible : fiche.name si connu, sinon table de traduction, sinon identifiant avec "_" → " ".
    public func frenchName(for identifier: String) -> String {
        if let f = fiche(for: identifier) { return f.name }
        if let t = translation(for: identifier) { return Self.stripArticle(t) }
        return Self.canonical(identifier).replacingOccurrences(of: "_", with: " ")
    }

    /// Nom français avec article (« une tasse », « un chien ») ; à défaut le nom nu.
    public func frenchNameWithArticle(for identifier: String) -> String {
        if let f = fiche(for: identifier) { return f.withArticle }
        if let t = translation(for: identifier) { return t }
        return Self.canonical(identifier).replacingOccurrences(of: "_", with: " ")
    }

    /// Indique si l'identifiant a une traduction ou une fiche.
    public func isKnown(_ identifier: String) -> Bool {
        fiche(for: identifier) != nil || translation(for: identifier) != nil
    }

    private func translation(for identifier: String) -> String? {
        let id = Self.canonical(identifier)
        if let t = translations[id] { return t }
        if let s = Self.singular(id), let t = translations[s] { return t }
        return nil
    }

    // MARK: Outils

    static func canonical(_ identifier: String) -> String {
        identifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
    }

    /// Singulier naïf anglais : "knives" → "knife", "glasses" reste géré par alias, "cups" → "cup".
    static func singular(_ id: String) -> String? {
        if id.hasSuffix("ives"), id.count > 4 { return String(id.dropLast(3)) + "fe" }
        if id.hasSuffix("ies"), id.count > 3 { return String(id.dropLast(3)) + "y" }
        if id.hasSuffix("ches") || id.hasSuffix("shes") || id.hasSuffix("xes") { return String(id.dropLast(2)) }
        if id.hasSuffix("s"), !id.hasSuffix("ss"), id.count > 2 { return String(id.dropLast()) }
        return nil
    }

    static func stripArticle(_ s: String) -> String {
        for prefix in ["de la ", "de l'", "un ", "une ", "des ", "du ", "le ", "la ", "les ", "l'"] where s.hasPrefix(prefix) {
            return String(s.dropFirst(prefix.count))
        }
        return s
    }

    // MARK: Données — fiches

    static let builtinFiches: [ObjectFiche] = [
        ObjectFiche(key: "cup", name: "tasse", withArticle: "une tasse",
                    summary: "Petit récipient à anse pour boire.",
                    usage: "Sert à boire des boissons, souvent chaudes : café, thé, chocolat."),
        ObjectFiche(key: "bottle", name: "bouteille", withArticle: "une bouteille",
                    summary: "Récipient à col étroit qui se ferme. Je ne peux pas savoir ce qu'elle contient.",
                    usage: "Sert à conserver, transporter et verser un liquide. Son contenu ne se déduit pas de l'image : vérifiez l'étiquette."),
        ObjectFiche(key: "book", name: "livre", withArticle: "un livre",
                    summary: "Pages reliées sous une couverture (livre, cahier ou carnet). Je ne lis ni le titre ni le contenu.",
                    usage: "Sert à lire, apprendre ou prendre des notes, selon le type."),
        ObjectFiche(key: "phone", name: "téléphone", withArticle: "un téléphone",
                    summary: "Téléphone portable à écran tactile.",
                    usage: "Sert à appeler, envoyer des messages, photographier et utiliser des applications."),
        ObjectFiche(key: "laptop", name: "ordinateur portable", withArticle: "un ordinateur portable",
                    summary: "Ordinateur pliable avec écran et clavier intégrés.",
                    usage: "Sert à travailler, écrire, naviguer et communiquer, y compris en déplacement."),
        ObjectFiche(key: "keyboard", name: "clavier", withArticle: "un clavier",
                    summary: "Ensemble de touches pour saisir du texte.",
                    usage: "Sert à écrire et à commander un ordinateur ou un autre appareil."),
        ObjectFiche(key: "mouse", name: "souris", withArticle: "une souris",
                    summary: "Petit périphérique de pointage tenu dans la main.",
                    usage: "Sert à déplacer le pointeur et à cliquer sur un écran d'ordinateur."),
        ObjectFiche(key: "glasses", name: "lunettes", withArticle: "des lunettes",
                    summary: "Monture à deux verres portée devant les yeux.",
                    usage: "Sert à corriger la vue ou à protéger les yeux, du soleil par exemple."),
        ObjectFiche(key: "plant", name: "plante", withArticle: "une plante",
                    summary: "Plante, souvent d'intérieur et en pot.",
                    usage: "Sert à décorer et à apporter de la verdure ; elle a besoin de lumière et d'eau."),
        ObjectFiche(key: "chair", name: "chaise", withArticle: "une chaise",
                    summary: "Siège à dossier pour une personne.",
                    usage: "Sert à s'asseoir, par exemple à table ou au bureau."),
        ObjectFiche(key: "pen", name: "stylo", withArticle: "un stylo",
                    summary: "Instrument d'écriture à encre.",
                    usage: "Sert à écrire, signer ou dessiner sur du papier."),
        ObjectFiche(key: "pencil", name: "crayon", withArticle: "un crayon",
                    summary: "Instrument d'écriture à mine.",
                    usage: "Sert à écrire ou dessiner ; le trait s'efface souvent avec une gomme."),
        ObjectFiche(key: "scissors", name: "ciseaux", withArticle: "des ciseaux",
                    summary: "Outil à deux lames articulées.",
                    usage: "Sert à couper du papier, du tissu ou du carton. Attention aux lames."),
        ObjectFiche(key: "key", name: "clé", withArticle: "une clé",
                    summary: "Petit objet, souvent métallique, qui actionne une serrure.",
                    usage: "Sert à ouvrir ou fermer une serrure : porte, cadenas, véhicule."),
        ObjectFiche(key: "watch", name: "montre", withArticle: "une montre",
                    summary: "Petite horloge portée au poignet.",
                    usage: "Sert à lire l'heure ; certaines mesurent aussi l'activité."),
        ObjectFiche(key: "headphones", name: "casque audio", withArticle: "un casque audio",
                    summary: "Casque ou écouteurs qui se portent sur ou dans les oreilles.",
                    usage: "Sert à écouter de la musique, des appels ou des vidéos sans déranger les autres."),
        ObjectFiche(key: "remote", name: "télécommande", withArticle: "une télécommande",
                    summary: "Boîtier à boutons qui pilote un appareil à distance.",
                    usage: "Sert à commander une télévision ou un autre appareil sans le toucher."),
        ObjectFiche(key: "bowl", name: "bol", withArticle: "un bol",
                    summary: "Récipient rond et creux, sans anse.",
                    usage: "Sert à manger des céréales, de la soupe ou une salade, ou à mélanger."),
        ObjectFiche(key: "plate", name: "assiette", withArticle: "une assiette",
                    summary: "Pièce de vaisselle plate ou creuse.",
                    usage: "Sert à servir et à manger un repas."),
        ObjectFiche(key: "fork", name: "fourchette", withArticle: "une fourchette",
                    summary: "Couvert muni de dents.",
                    usage: "Sert à piquer les aliments et à les porter à la bouche."),
        ObjectFiche(key: "spoon", name: "cuillère", withArticle: "une cuillère",
                    summary: "Couvert au creux arrondi.",
                    usage: "Sert à manger des aliments liquides ou mous, et à mélanger."),
        ObjectFiche(key: "knife", name: "couteau", withArticle: "un couteau",
                    summary: "Lame munie d'un manche.",
                    usage: "Sert à couper les aliments ou d'autres matières. Attention à la lame."),
        ObjectFiche(key: "apple", name: "pomme", withArticle: "une pomme",
                    summary: "Fruit rond à peau rouge, verte ou jaune.",
                    usage: "Se mange crue ou cuite ; c'est un en-cas courant."),
        ObjectFiche(key: "banana", name: "banane", withArticle: "une banane",
                    summary: "Fruit allongé à peau jaune.",
                    usage: "Se mange une fois épluchée ; c'est un en-cas énergétique."),
        ObjectFiche(key: "screen", name: "écran", withArticle: "un écran",
                    summary: "Écran d'affichage : moniteur ou télévision.",
                    usage: "Sert à afficher des images, des vidéos ou l'interface d'un appareil."),
        ObjectFiche(key: "lamp", name: "lampe", withArticle: "une lampe",
                    summary: "Source de lumière électrique, posée ou fixée.",
                    usage: "Sert à éclairer une pièce ou un plan de travail."),
        ObjectFiche(key: "bag", name: "sac", withArticle: "un sac",
                    summary: "Contenant souple à poignées ou à bretelles. Je ne vois pas ce qu'il contient.",
                    usage: "Sert à transporter des affaires."),
        ObjectFiche(key: "shoe", name: "chaussure", withArticle: "une chaussure",
                    summary: "Article qui couvre et protège le pied.",
                    usage: "Sert à marcher en protégeant le pied."),
        ObjectFiche(key: "clock", name: "horloge", withArticle: "une horloge",
                    summary: "Instrument qui affiche l'heure, posé ou accroché.",
                    usage: "Sert à indiquer l'heure ; certaines servent aussi de réveil."),
        ObjectFiche(key: "toy", name: "jouet", withArticle: "un jouet",
                    summary: "Objet conçu pour jouer.",
                    usage: "Sert au jeu et au divertissement, souvent des enfants."),
        ObjectFiche(key: "food", name: "aliment", withArticle: "un aliment",
                    summary: "Quelque chose qui se mange. Je ne peux pas en déterminer la composition.",
                    usage: "Sert à se nourrir. Vérifiez vous-même la fraîcheur et les allergènes."),
        ObjectFiche(key: "glass", name: "verre", withArticle: "un verre",
                    summary: "Récipient pour boire, souvent transparent. Je ne peux pas savoir ce qu'il contient.",
                    usage: "Sert à boire de l'eau ou d'autres boissons."),
    ]

    // MARK: Données — fiches COCO (v0.2)

    /// Fiches des classes COCO qui n'avaient pas de fiche v0.1 du même nom. Avec les 16 fiches v0.1 dont la clé
    /// est déjà un nom COCO (bottle, cup, fork, knife, spoon, bowl, banana, apple, chair, laptop, mouse, remote,
    /// keyboard, book, clock, scissors), les 79 classes hors « person » ont une fiche. Clé = nom COCO exact.
    static let cocoFiches: [ObjectFiche] = [
        // Véhicules et rue
        ObjectFiche(key: "bicycle", name: "vélo", withArticle: "un vélo",
                    summary: "Véhicule à deux roues mû par des pédales.",
                    usage: "Sert à se déplacer en pédalant, pour les trajets ou le sport."),
        ObjectFiche(key: "car", name: "voiture", withArticle: "une voiture",
                    summary: "Véhicule à moteur à quatre roues. Je ne reconnais ni la marque ni le modèle.",
                    usage: "Sert à transporter des personnes et des affaires sur la route."),
        ObjectFiche(key: "motorcycle", name: "moto", withArticle: "une moto",
                    summary: "Véhicule motorisé à deux roues.",
                    usage: "Sert à se déplacer rapidement sur la route ; le casque est indispensable."),
        ObjectFiche(key: "airplane", name: "avion", withArticle: "un avion",
                    summary: "Appareil volant à ailes et à moteurs.",
                    usage: "Sert à transporter des passagers ou des marchandises par les airs."),
        ObjectFiche(key: "bus", name: "bus", withArticle: "un bus",
                    summary: "Grand véhicule de transport en commun.",
                    usage: "Sert à transporter de nombreux passagers sur des lignes régulières."),
        ObjectFiche(key: "train", name: "train", withArticle: "un train",
                    summary: "Convoi de voitures roulant sur des rails.",
                    usage: "Sert à transporter des voyageurs ou des marchandises sur de longues distances."),
        ObjectFiche(key: "truck", name: "camion", withArticle: "un camion",
                    summary: "Véhicule lourd destiné au transport.",
                    usage: "Sert à transporter des marchandises ou du matériel."),
        ObjectFiche(key: "boat", name: "bateau", withArticle: "un bateau",
                    summary: "Embarcation qui flotte et navigue sur l'eau.",
                    usage: "Sert à se déplacer, pêcher ou transporter des charges sur l'eau."),
        ObjectFiche(key: "traffic light", name: "feu de circulation", withArticle: "un feu de circulation",
                    summary: "Signal lumineux rouge, orange et vert au bord de la route.",
                    usage: "Sert à régler la circulation : on s'arrête au rouge, on passe au vert."),
        ObjectFiche(key: "fire hydrant", name: "bouche d'incendie", withArticle: "une bouche d'incendie",
                    summary: "Borne raccordée au réseau d'eau, sur le trottoir.",
                    usage: "Sert aux pompiers à se brancher sur l'eau pour éteindre un incendie."),
        ObjectFiche(key: "stop sign", name: "panneau stop", withArticle: "un panneau stop",
                    summary: "Panneau octogonal rouge marqué STOP.",
                    usage: "Sert à imposer un arrêt complet avant de repartir prudemment."),
        ObjectFiche(key: "parking meter", name: "parcmètre", withArticle: "un parcmètre",
                    summary: "Borne de paiement du stationnement.",
                    usage: "Sert à payer le temps de stationnement d'un véhicule."),
        ObjectFiche(key: "bench", name: "banc", withArticle: "un banc",
                    summary: "Siège allongé pour plusieurs personnes.",
                    usage: "Sert à s'asseoir et à se reposer, souvent dehors."),
        // Animaux (catégorie seulement, jamais l'espèce ou la race exacte)
        ObjectFiche(key: "bird", name: "oiseau", withArticle: "un oiseau",
                    summary: "Animal à plumes et à bec ; je ne reconnais pas l'espèce.",
                    usage: "C'est un animal, pas un objet ; mieux vaut l'observer sans le déranger."),
        ObjectFiche(key: "cat", name: "chat", withArticle: "un chat",
                    summary: "Petit félin, souvent animal de compagnie ; je ne reconnais pas la race.",
                    usage: "C'est un animal de compagnie : il a besoin de nourriture, d'eau et d'attention."),
        ObjectFiche(key: "dog", name: "chien", withArticle: "un chien",
                    summary: "Animal de compagnie ; je ne reconnais pas la race.",
                    usage: "C'est un animal de compagnie : il a besoin de promenades et de soins. Demandez avant de caresser un chien inconnu."),
        ObjectFiche(key: "horse", name: "cheval", withArticle: "un cheval",
                    summary: "Grand mammifère herbivore à crinière.",
                    usage: "C'est un animal : on le monte pour l'équitation ou il aide aux travaux des champs."),
        ObjectFiche(key: "sheep", name: "mouton", withArticle: "un mouton",
                    summary: "Animal d'élevage à laine épaisse.",
                    usage: "C'est un animal d'élevage, surtout pour sa laine, son lait ou sa viande."),
        ObjectFiche(key: "cow", name: "vache", withArticle: "une vache",
                    summary: "Grand animal d'élevage.",
                    usage: "C'est un animal d'élevage, surtout pour son lait ou sa viande."),
        ObjectFiche(key: "elephant", name: "éléphant", withArticle: "un éléphant",
                    summary: "Très grand mammifère à trompe.",
                    usage: "C'est un animal sauvage, protégé dans de nombreux pays : on l'observe à distance."),
        ObjectFiche(key: "bear", name: "ours", withArticle: "un ours",
                    summary: "Grand mammifère au pelage épais.",
                    usage: "C'est un animal sauvage potentiellement dangereux : gardez vos distances."),
        ObjectFiche(key: "zebra", name: "zèbre", withArticle: "un zèbre",
                    summary: "Équidé sauvage à rayures noires et blanches.",
                    usage: "C'est un animal sauvage, qu'on observe dans la savane ou dans un parc animalier."),
        ObjectFiche(key: "giraffe", name: "girafe", withArticle: "une girafe",
                    summary: "Mammifère au très long cou.",
                    usage: "C'est un animal sauvage, qu'on observe dans la savane ou dans un parc animalier."),
        // Accessoires
        ObjectFiche(key: "backpack", name: "sac à dos", withArticle: "un sac à dos",
                    summary: "Sac porté sur le dos grâce à deux bretelles. Je ne vois pas ce qu'il contient.",
                    usage: "Sert à transporter des affaires en gardant les mains libres."),
        ObjectFiche(key: "umbrella", name: "parapluie", withArticle: "un parapluie",
                    summary: "Toile tendue sur une armature pliable, avec un manche.",
                    usage: "Sert à se protéger de la pluie, ou parfois du soleil."),
        ObjectFiche(key: "handbag", name: "sac à main", withArticle: "un sac à main",
                    summary: "Petit sac porté à la main ou à l'épaule. Je ne vois pas ce qu'il contient.",
                    usage: "Sert à garder sur soi ses petites affaires : portefeuille, clés, téléphone."),
        ObjectFiche(key: "tie", name: "cravate", withArticle: "une cravate",
                    summary: "Bande de tissu nouée autour du col.",
                    usage: "Sert d'accessoire vestimentaire, souvent avec une chemise, pour une tenue habillée."),
        ObjectFiche(key: "suitcase", name: "valise", withArticle: "une valise",
                    summary: "Bagage rigide ou souple, souvent à roulettes. Je ne vois pas ce qu'elle contient.",
                    usage: "Sert à transporter vêtements et affaires en voyage."),
        // Sport et loisirs
        ObjectFiche(key: "frisbee", name: "frisbee", withArticle: "un frisbee",
                    summary: "Disque léger en plastique.",
                    usage: "Sert à jouer en le lançant et en le rattrapant, à deux ou plus."),
        ObjectFiche(key: "skis", name: "skis", withArticle: "des skis",
                    summary: "Paire de longues planches fixées aux chaussures.",
                    usage: "Servent à glisser sur la neige."),
        ObjectFiche(key: "snowboard", name: "snowboard", withArticle: "un snowboard",
                    summary: "Planche unique fixée aux deux pieds.",
                    usage: "Sert à descendre les pentes enneigées en glissant."),
        ObjectFiche(key: "sports ball", name: "ballon", withArticle: "un ballon",
                    summary: "Balle ou ballon de sport ; je ne distingue pas toujours le sport.",
                    usage: "Sert à jouer : on le lance, on le frappe ou on le fait rebondir selon le sport."),
        ObjectFiche(key: "kite", name: "cerf-volant", withArticle: "un cerf-volant",
                    summary: "Voile légère retenue par une ficelle.",
                    usage: "Sert à jouer dehors en le faisant voler grâce au vent."),
        ObjectFiche(key: "baseball bat", name: "batte de baseball", withArticle: "une batte de baseball",
                    summary: "Long bâton arrondi, plus épais à une extrémité.",
                    usage: "Sert à frapper la balle au baseball."),
        ObjectFiche(key: "baseball glove", name: "gant de baseball", withArticle: "un gant de baseball",
                    summary: "Gros gant rembourré.",
                    usage: "Sert à attraper la balle au baseball sans se faire mal."),
        ObjectFiche(key: "skateboard", name: "skateboard", withArticle: "un skateboard",
                    summary: "Planche montée sur quatre roulettes.",
                    usage: "Sert à rouler et à faire des figures ; casque et protections conseillés."),
        ObjectFiche(key: "surfboard", name: "planche de surf", withArticle: "une planche de surf",
                    summary: "Longue planche profilée qui flotte.",
                    usage: "Sert à glisser sur les vagues."),
        ObjectFiche(key: "tennis racket", name: "raquette de tennis", withArticle: "une raquette de tennis",
                    summary: "Cadre tendu de cordes, avec un manche.",
                    usage: "Sert à frapper la balle au tennis."),
        // Vaisselle et aliments
        ObjectFiche(key: "wine glass", name: "verre à pied", withArticle: "un verre à pied",
                    summary: "Verre monté sur un pied. Je ne peux pas savoir ce qu'il contient.",
                    usage: "Sert à boire à table, souvent du vin ou de l'eau."),
        ObjectFiche(key: "sandwich", name: "sandwich", withArticle: "un sandwich",
                    summary: "Garniture entre deux tranches de pain. Je ne peux pas en déterminer la composition.",
                    usage: "Se mange en repas rapide ; vérifiez vous-même les ingrédients et les allergènes."),
        ObjectFiche(key: "orange", name: "orange", withArticle: "une orange",
                    summary: "Agrume rond à peau orange.",
                    usage: "Se mange épluchée ou se presse en jus."),
        ObjectFiche(key: "broccoli", name: "brocoli", withArticle: "un brocoli",
                    summary: "Légume vert en petits bouquets.",
                    usage: "Se mange cuit, à la vapeur par exemple, ou cru."),
        ObjectFiche(key: "carrot", name: "carotte", withArticle: "une carotte",
                    summary: "Légume racine allongé, orange.",
                    usage: "Se mange crue, râpée ou cuite."),
        ObjectFiche(key: "hot dog", name: "hot-dog", withArticle: "un hot-dog",
                    summary: "Saucisse dans un petit pain. Je ne peux pas en déterminer la composition.",
                    usage: "Se mange en repas rapide ; vérifiez vous-même les ingrédients."),
        ObjectFiche(key: "pizza", name: "pizza", withArticle: "une pizza",
                    summary: "Pâte garnie cuite au four. Je ne peux pas en déterminer la garniture exacte.",
                    usage: "Se mange en plat principal, souvent à partager."),
        ObjectFiche(key: "donut", name: "beignet", withArticle: "un beignet",
                    summary: "Beignet en anneau (donut), souvent glacé.",
                    usage: "Se mange en dessert ou au goûter."),
        ObjectFiche(key: "cake", name: "gâteau", withArticle: "un gâteau",
                    summary: "Pâtisserie sucrée. Je ne peux pas en déterminer la composition.",
                    usage: "Se mange en dessert ou pour une fête ; vérifiez vous-même les allergènes."),
        // Mobilier
        ObjectFiche(key: "couch", name: "canapé", withArticle: "un canapé",
                    summary: "Grand siège rembourré à dossier, pour plusieurs personnes.",
                    usage: "Sert à s'asseoir à plusieurs ou à se détendre, souvent dans le salon."),
        ObjectFiche(key: "potted plant", name: "plante en pot", withArticle: "une plante en pot",
                    summary: "Plante cultivée dans un pot ; je ne reconnais pas l'espèce.",
                    usage: "Sert à décorer et à apporter de la verdure ; elle a besoin de lumière et d'eau."),
        ObjectFiche(key: "bed", name: "lit", withArticle: "un lit",
                    summary: "Meuble muni d'un matelas pour s'allonger.",
                    usage: "Sert à dormir et à se reposer."),
        ObjectFiche(key: "dining table", name: "table", withArticle: "une table",
                    summary: "Meuble à plateau posé sur des pieds.",
                    usage: "Sert à prendre les repas, à poser des objets ou à travailler."),
        ObjectFiche(key: "toilet", name: "toilettes", withArticle: "des toilettes",
                    summary: "Cuvette de WC avec abattant.",
                    usage: "Servent aux besoins naturels ; on tire la chasse d'eau après usage."),
        // Électronique et électroménager
        ObjectFiche(key: "tv", name: "télévision", withArticle: "une télévision",
                    summary: "Écran destiné aux programmes et aux vidéos. Je ne reconnais ni la marque ni le modèle.",
                    usage: "Sert à regarder des émissions, des films ou des vidéos, et parfois à jouer."),
        ObjectFiche(key: "cell phone", name: "téléphone", withArticle: "un téléphone",
                    summary: "Téléphone portable. Je ne reconnais ni la marque ni le modèle.",
                    usage: "Sert à appeler, envoyer des messages, photographier et utiliser des applications."),
        ObjectFiche(key: "microwave", name: "micro-ondes", withArticle: "un micro-ondes",
                    summary: "Petit four électrique à porte vitrée.",
                    usage: "Sert à réchauffer ou décongeler rapidement des aliments ; pas de métal à l'intérieur."),
        ObjectFiche(key: "oven", name: "four", withArticle: "un four",
                    summary: "Appareil de cuisson fermé.",
                    usage: "Sert à cuire ou rôtir des plats ; attention, il chauffe fort."),
        ObjectFiche(key: "toaster", name: "grille-pain", withArticle: "un grille-pain",
                    summary: "Petit appareil électrique à fentes.",
                    usage: "Sert à griller des tranches de pain."),
        ObjectFiche(key: "sink", name: "évier", withArticle: "un évier",
                    summary: "Bac muni d'un robinet, dans une cuisine ou une salle de bain.",
                    usage: "Sert à se laver les mains, faire la vaisselle ou prendre de l'eau."),
        ObjectFiche(key: "refrigerator", name: "réfrigérateur", withArticle: "un réfrigérateur",
                    summary: "Grand appareil qui garde au froid. Je ne vois pas ce qu'il contient.",
                    usage: "Sert à conserver les aliments et les boissons au frais."),
        // Maison et hygiène
        ObjectFiche(key: "vase", name: "vase", withArticle: "un vase",
                    summary: "Récipient décoratif.",
                    usage: "Sert à présenter des fleurs dans de l'eau, ou simplement à décorer."),
        ObjectFiche(key: "teddy bear", name: "ours en peluche", withArticle: "un ours en peluche",
                    summary: "Jouet en peluche en forme d'ours.",
                    usage: "Sert de doudou ou de jouet, souvent pour les enfants."),
        ObjectFiche(key: "hair drier", name: "sèche-cheveux", withArticle: "un sèche-cheveux",
                    summary: "Appareil électrique qui souffle de l'air chaud.",
                    usage: "Sert à sécher et coiffer les cheveux ; à tenir loin de l'eau."),
        ObjectFiche(key: "toothbrush", name: "brosse à dents", withArticle: "une brosse à dents",
                    summary: "Petite brosse à long manche.",
                    usage: "Sert à se brosser les dents, idéalement deux fois par jour."),
    ]

    /// Identifiants plausibles du classifieur d'Apple (et variantes) → clé COCO.
    static let cocoAliases: [String: [String]] = [
        "bicycle": ["bike", "bicycles", "mountain_bike", "road_bike"],
        "car": ["automobile", "sports_car", "sedan", "race_car", "hatchback", "convertible"],
        "motorcycle": ["motorbike", "motorcycles"],
        "airplane": ["aeroplane", "plane", "aircraft", "airliner", "jet", "jetliner"],
        "bus": ["buses", "school_bus", "city_bus", "minibus"],
        "train": ["trains", "locomotive", "tram", "subway_train"],
        "truck": ["lorry", "pickup_truck", "fire_truck", "trucks"],
        "boat": ["ship", "sailboat", "canoe", "kayak", "yacht", "boats"],
        "traffic light": ["traffic_signal", "stoplight", "traffic_lights"],
        "fire hydrant": ["hydrant"],
        "stop sign": ["stop_signs"],
        "parking meter": ["parking_meters"],
        "bench": ["park_bench", "benches"],
        "bird": ["birds", "parrot", "pigeon", "sparrow"],
        "cat": ["kitten", "cats", "housecat", "kitty"],
        "dog": ["puppy", "dogs", "puppies"],
        "horse": ["pony", "horses"],
        "sheep": ["lamb"],
        "cow": ["cattle", "calf", "cows"],
        "elephant": ["elephants"],
        "bear": ["polar_bear", "brown_bear", "grizzly_bear", "bears"],
        "zebra": ["zebras"],
        "giraffe": ["giraffes"],
        "backpack": ["rucksack", "schoolbag", "knapsack", "backpacks"],
        "umbrella": ["parasol", "umbrellas"],
        "handbag": ["purse", "handbags", "clutch_bag"],
        "tie": ["necktie", "bow_tie"],
        "suitcase": ["luggage", "baggage", "trolley_bag", "suitcases"],
        "frisbee": ["flying_disc"],
        "skis": ["ski"],
        "snowboard": ["snowboards"],
        "sports ball": ["ball", "football", "soccer_ball", "basketball", "tennis_ball", "volleyball",
                        "rugby_ball", "beach_ball", "golf_ball", "balls"],
        "kite": ["kites"],
        "baseball bat": ["bat_baseball"],
        "baseball glove": ["baseball_mitt", "mitt"],
        "skateboard": ["skateboards"],
        "surfboard": ["surf_board", "surfboards"],
        "tennis racket": ["racket", "racquet", "tennis_racquet"],
        "wine glass": ["wineglass", "champagne_glass", "goblet"],
        "sandwich": ["sandwiches", "sub_sandwich"],
        "orange": ["oranges", "mandarin", "tangerine", "clementine"],
        "broccoli": ["brocoli"],
        "carrot": ["carrots"],
        "hot dog": ["hotdog", "hot_dogs"],
        "pizza": ["pizzas"],
        "donut": ["doughnut", "donuts", "doughnuts"],
        "cake": ["cakes", "birthday_cake"],
        "couch": ["sofa", "settee", "loveseat"],
        "potted plant": ["potted_plants"],
        "bed": ["beds"],
        "dining table": ["table", "kitchen_table", "dinner_table", "tables"],
        "toilet": ["toilet_seat", "wc"],
        "tv": ["tv_set", "tvs"],
        "cell phone": ["cellular_phone", "cell_phones"],
        "microwave": ["microwave_oven"],
        "oven": ["ovens"],
        "toaster": ["toasters"],
        "sink": ["kitchen_sink", "washbasin", "wash_basin", "sinks"],
        "refrigerator": ["fridge", "refrigerators"],
        "vase": ["vases"],
        "teddy bear": ["teddy", "teddy_bears"],
        "hair drier": ["hair_dryer", "hairdryer", "blow_dryer", "blowdryer", "hair_driers"],
        "toothbrush": ["toothbrushes", "electric_toothbrush"],
    ]

    // MARK: Données — alias (identifiants du classifieur → clé de fiche)

    /// Identifiants plausibles de `VNClassifyImageRequest` ; ceux qui n'existent pas sont sans effet.
    static let builtinAliases: [String: [String]] = [
        "cup": ["cups", "mug", "mugs", "coffee_mug", "tea_cup", "teacup", "coffee_cup", "espresso_cup",
                "measuring_cup", "paper_cup", "cup_or_mug"],
        "bottle": ["water_bottle", "wine_bottle", "beer_bottle", "plastic_bottle", "glass_bottle",
                   "soda_bottle", "milk_bottle", "baby_bottle", "pop_bottle", "flask", "thermos",
                   "vacuum_flask", "sports_bottle"],
        "book": ["books", "notebook", "textbook", "novel", "paperback", "hardcover", "comic_book",
                 "notepad", "diary", "booklet", "sketchbook", "book_jacket"],
        // v0.2 : les identifiants qui sont aussi des noms COCO (cell_phone, tv, potted_plant, backpack, handbag,
        // teddy_bear, wine_glass) et quelques synonymes directs (rucksack, schoolbag, purse, teddy) renvoient
        // désormais vers la fiche COCO, plus précise (cf. `cocoAliases`).
        "phone": ["cellphone", "mobile_phone", "smartphone", "smart_phone", "telephone",
                  "iphone", "cellular_telephone", "mobile", "phones"],
        "laptop": ["laptop_computer", "notebook_computer", "macbook", "netbook"],
        "keyboard": ["computer_keyboard", "typewriter_keyboard"],
        "mouse": ["computer_mouse"],
        "glasses": ["eyeglasses", "eyewear", "sunglasses", "spectacles", "goggles", "reading_glasses",
                    "eye_glasses"],
        "plant": ["houseplant", "house_plant", "pot_plant", "flowerpot", "succulent",
                  "succulent_plant", "cactus", "bonsai"],
        "chair": ["chairs", "armchair", "office_chair", "folding_chair", "rocking_chair", "high_chair"],
        "pen": ["ballpoint", "ballpoint_pen", "fountain_pen", "ink_pen"],
        "pencil": ["pencils", "colored_pencil", "mechanical_pencil", "crayon"],
        "scissors": ["shears"],
        "key": ["keys", "door_key", "car_key", "house_key"],
        "watch": ["wristwatch", "wrist_watch", "smartwatch", "smart_watch", "digital_watch"],
        "headphones": ["headphone", "headset", "earphones", "earphone", "earbuds", "earbud"],
        "remote": ["remote_control", "tv_remote", "remote_controller"],
        "bowl": ["bowls", "mixing_bowl", "soup_bowl", "salad_bowl", "cereal_bowl"],
        "plate": ["plates", "dinner_plate"],
        "fork": ["forks"],
        "spoon": ["spoons", "teaspoon", "tablespoon", "soup_spoon", "wooden_spoon"],
        "knife": ["knives", "kitchen_knife", "table_knife", "butter_knife", "pocket_knife", "chef_knife",
                  "steak_knife"],
        "apple": ["apples", "green_apple", "red_apple"],
        "banana": ["bananas"],
        "screen": ["monitor", "computer_monitor", "computer_screen", "display", "television",
                   "flat_screen", "television_set", "tv_monitor"],   // « tv » → fiche COCO « tv »
        "lamp": ["desk_lamp", "table_lamp", "floor_lamp", "lampshade", "reading_lamp", "bedside_lamp"],
        "bag": ["tote_bag", "tote", "shopping_bag",
                "paper_bag", "plastic_bag", "messenger_bag", "satchel", "shoulder_bag"],
        "shoe": ["shoes", "sneaker", "sneakers", "boot", "boots", "sandal", "sandals", "high_heels",
                 "footwear", "slipper", "slippers", "loafer"],
        "clock": ["wall_clock", "alarm_clock", "analog_clock", "digital_clock"],
        "toy": ["toys", "stuffed_animal", "stuffed_toy", "plush", "plush_toy",
                "doll", "toy_car", "lego", "action_figure", "rubber_duck", "figurine"],
        "food": ["meal", "snack", "fruit", "vegetable", "vegetables", "produce", "dessert", "fast_food",
                 "baked_goods"],
        "glass": ["drinking_glass", "beer_glass", "glassware", "tumbler", "shot_glass"],
    ]

    /// Composés dont le dernier mot tromperait la recherche (« toilet_bowl » n'est pas un bol).
    static let builtinExclusions: Set<String> = [
        "toilet_bowl", "license_plate", "licence_plate", "power_plant", "pitch_fork", "pitchfork",
        "piano_key", "keyboard_key", "hot_plate", "play_pen", "pig_pen", "field_mouse", "world_cup",
        "punching_bag", "sleeping_bag", "tea_bag", "air_bag", "bean_bag", "sun_screen", "smoke_screen",
        "tuning_fork", "road_fork", "sea_plant",
        // v0.2 (dernier mot = nom COCO trompeur)
        "flower_bed", "river_bed", "sea_bed", "truck_bed", "heat_sink", "zip_tie", "cable_tie",
        "railroad_tie", "gummy_bear", "dutch_oven", "prairie_dog", "sea_horse", "rocking_horse",
        "saw_horse", "sea_cow", "cotton_ball", "disco_ball", "meat_ball", "eye_ball", "crystal_ball",
        "periodic_table", "water_table",
    ]

    // MARK: Données — traductions (identifiants courants sans fiche)

    static let builtinTranslations: [String: String] = [
        // Personnes et êtres vivants (catégories seulement, jamais d'identité)
        "person": "une personne", "people": "des personnes", "adult": "un adulte", "child": "un enfant",
        "baby": "un bébé", "hand": "une main", "finger": "un doigt", "animal": "un animal",
        "dog": "un chien", "cat": "un chat", "bird": "un oiseau", "fish": "un poisson",
        "tree": "un arbre", "flower": "une fleur",
        // Mobilier et pièce
        "table": "une table", "desk": "un bureau", "sofa": "un canapé", "couch": "un canapé",
        "bed": "un lit", "door": "une porte", "window": "une fenêtre", "wall": "un mur",
        "floor": "le sol", "ceiling": "un plafond", "carpet": "un tapis", "rug": "un tapis",
        "curtain": "un rideau", "shelf": "une étagère", "bookshelf": "une bibliothèque",
        "cabinet": "un placard", "drawer": "un tiroir", "stool": "un tabouret", "furniture": "un meuble",
        "mirror": "un miroir", "pillow": "un oreiller", "cushion": "un coussin", "blanket": "une couverture",
        "vase": "un vase", "candle": "une bougie", "basket": "un panier", "box": "une boîte",
        "cardboard_box": "un carton", "container": "un récipient", "jar": "un bocal", "can": "une canette",
        // Cuisine
        "sink": "un évier", "refrigerator": "un réfrigérateur", "fridge": "un réfrigérateur",
        "oven": "un four", "microwave": "un micro-ondes", "kettle": "une bouilloire",
        "coffee_maker": "une cafetière", "toaster": "un grille-pain", "pot": "une casserole",
        "pan": "une poêle", "frying_pan": "une poêle", "cutting_board": "une planche à découper",
        "napkin": "une serviette de table", "tablecloth": "une nappe", "teapot": "une théière",
        "jug": "une carafe", "pitcher": "un pichet", "tableware": "de la vaisselle",
        "utensil": "un ustensile", "kitchen_utensil": "un ustensile de cuisine", "dish": "un plat",
        "cookware": "un ustensile de cuisson",
        // Aliments et boissons (catégorie seulement)
        "bread": "du pain", "cake": "un gâteau", "pizza": "une pizza", "sandwich": "un sandwich",
        "cheese": "du fromage", "egg": "un œuf", "orange": "une orange", "lemon": "un citron",
        "tomato": "une tomate", "carrot": "une carotte", "potato": "une pomme de terre",
        "salad": "une salade", "cookie": "un biscuit", "chocolate": "du chocolat",
        "beverage": "une boisson", "drink": "une boisson", "coffee": "du café", "tea": "du thé",
        "water": "de l'eau",
        // Électronique
        "computer": "un ordinateur", "tablet": "une tablette", "ipad": "une tablette",
        "camera": "un appareil photo", "printer": "une imprimante", "cable": "un câble",
        "cord": "un câble", "charger": "un chargeur", "battery": "une pile",
        "light_bulb": "une ampoule", "speaker": "une enceinte", "microphone": "un micro",
        "game_controller": "une manette", "electronics": "un appareil électronique",
        "calculator": "une calculatrice",
        // Bureau et papeterie
        "paper": "du papier", "document": "un document", "envelope": "une enveloppe",
        "magazine": "un magazine", "newspaper": "un journal", "marker": "un feutre",
        "eraser": "une gomme", "ruler": "une règle", "stapler": "une agrafeuse", "tape": "du ruban adhésif",
        // Vêtements et accessoires
        "clothing": "un vêtement", "hat": "un chapeau", "cap": "une casquette", "shirt": "une chemise",
        "t_shirt": "un t-shirt", "jacket": "une veste", "coat": "un manteau", "jeans": "un jean",
        "sock": "une chaussette", "glove": "un gant", "scarf": "une écharpe", "umbrella": "un parapluie",
        "wallet": "un portefeuille", "coin": "une pièce", "suitcase": "une valise", "luggage": "une valise",
        // Hygiène et ménage
        "toothbrush": "une brosse à dents", "comb": "un peigne", "hairbrush": "une brosse à cheveux",
        "soap": "du savon", "sponge": "une éponge", "towel": "une serviette", "trash_can": "une poubelle",
        "bucket": "un seau", "broom": "un balai",
        // Outils, loisirs, transport
        "tool": "un outil", "hammer": "un marteau", "screwdriver": "un tournevis", "ball": "un ballon",
        "guitar": "une guitare", "piano": "un piano", "bicycle": "un vélo", "car": "une voiture",
        // Matières et décor
        "sky": "le ciel", "wood": "du bois", "plastic": "du plastique", "textile": "du tissu",
        "structure": "une structure", "indoor": "un intérieur", "room": "une pièce",
    ]
}
