import Foundation

// v0.5 navigateur — barre d'adresse, moteurs de recherche et préférences gardées sur l'appareil (Swift pur, testé).

// MARK: - Moteurs de recherche

/// Moteur utilisé quand la saisie n'est pas une adresse. DuckDuckGo par défaut (pas de profilage publicitaire).
public enum BrowserSearchEngine: String, CaseIterable, Sendable, Codable {
    case duckDuckGo, qwant, startpage, ecosia, google

    public var label: String {
        switch self {
        case .duckDuckGo: return "DuckDuckGo"
        case .qwant: return "Qwant"
        case .startpage: return "Startpage"
        case .ecosia: return "Ecosia"
        case .google: return "Google"
        }
    }

    /// Adresse de base ; la requête est ajoutée encodée après `q=`.
    var base: String {
        switch self {
        case .duckDuckGo: return "https://duckduckgo.com/?q="
        case .qwant: return "https://www.qwant.com/?q="
        case .startpage: return "https://www.startpage.com/do/search?q="
        case .ecosia: return "https://www.ecosia.org/search?q="
        case .google: return "https://www.google.com/search?q="
        }
    }

    /// Adresse de recherche pour `query` (encodage strict : seuls les caractères non réservés restent tels quels).
    public func searchURL(for query: String) -> String {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let encoded = q.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return base + encoded
    }
}

// MARK: - Saisie de la barre d'adresse

public enum BrowserAddressResolution: Equatable, Sendable {
    /// Adresse web à charger (http ou https).
    case url(String)
    /// Recherche avec le moteur choisi (adresse de recherche complète).
    case search(query: String, url: String)
    /// Schéma refusé (javascript:, file:, data:, tel:, applications…).
    case blocked(scheme: String)
    /// Saisie vide.
    case empty

    /// Adresse à charger, s'il y en a une.
    public var loadableURL: String? {
        switch self {
        case .url(let u): return u
        case .search(_, let u): return u
        case .blocked, .empty: return nil
        }
    }
}

public enum BrowserAddress {
    /// Seuls schémas chargés par le navigateur.
    public static let allowedSchemes: Set<String> = ["http", "https"]

    /// Adresse, recherche ou refus pour une saisie libre.
    /// Règles : « http(s)://… » tel quel ; autre schéma explicite (« javascript: », « file: », « tel: »…) refusé ;
    /// sans espace et ressemblant à un nom de domaine, « localhost » ou une adresse IP → https:// ; sinon recherche.
    public static func resolve(_ input: String, engine: BrowserSearchEngine) -> BrowserAddressResolution {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }

        if let scheme = explicitScheme(text) {
            if allowedSchemes.contains(scheme) {
                guard let comps = URLComponents(string: text), let host = comps.host, !host.isEmpty else {
                    return .search(query: text, url: engine.searchURL(for: text))
                }
                return .url(text)
            }
            // « recette : crêpes » ou « javascript: alert(1) » avec espaces : une recherche, sans danger.
            if text.contains(where: { $0.isWhitespace }) {
                return .search(query: text, url: engine.searchURL(for: text))
            }
            return .blocked(scheme: scheme)
        }

        if !text.contains(where: { $0.isWhitespace }), looksLikeHost(text) {
            return .url("https://" + text)
        }
        return .search(query: text, url: engine.searchURL(for: text))
    }

    /// Texte court affiché dans la barre quand elle n'est pas en édition : l'hôte sans « www. ».
    public static func displayHost(_ url: String?) -> String {
        guard let url, let comps = URLComponents(string: url), let host = comps.host, !host.isEmpty else {
            return ""
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// Schéma explicite en minuscules (« https », « javascript », « mailto »…), `nil` si la saisie n'en a pas.
    /// « exemple.fr:8080 » (port) et « localhost:3000 » ne sont pas des schémas.
    static func explicitScheme(_ text: String) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let scheme = String(text[text.startIndex..<colon]).lowercased()
        guard let first = scheme.first, first.isLetter,
              scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".") })
        else { return nil }
        let rest = text[text.index(after: colon)...]
        // « hôte:port » : chiffres seulement après les deux-points (jusqu'au premier « / »).
        let portPart = rest.prefix { $0 != "/" }
        if !portPart.isEmpty, portPart.allSatisfy({ $0.isNumber }), !rest.hasPrefix("//") {
            if scheme == "localhost" || scheme.contains(".") { return nil }
        }
        return scheme
    }

    /// Nom de domaine plausible (au moins un point et une extension alphabétique de 2 lettres ou plus), « localhost »
    /// ou adresse IPv4, avec port et chemin éventuels.
    static func looksLikeHost(_ text: String) -> Bool {
        let hostPart = text.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        var host = String(hostPart)
        if let colon = host.lastIndex(of: ":") {
            let port = host[host.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy({ $0.isNumber }) else { return false }
            host = String(host[host.startIndex..<colon])
        }
        let lower = host.lowercased()
        if lower == "localhost" { return true }
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 4, labels.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy { $0.isNumber } }),
           labels.allSatisfy({ (Int($0) ?? 999) <= 255 }) {
            return true
        }
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }) else { return false }
        guard let tld = labels.last, tld.count >= 2, tld.allSatisfy({ $0.isLetter }) else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        for label in labels {
            if label.hasPrefix("-") || label.hasSuffix("-") { return false }
            if label.unicodeScalars.contains(where: { !allowed.contains($0) }) { return false }
        }
        return true
    }
}

// MARK: - Préférences

/// Mode de placement des fenêtres.
public enum BrowserAnchorMode: String, CaseIterable, Sendable, Codable {
    /// Fixées à l'écran (par défaut).
    case screen
    /// Ancrées dans le monde par le gyroscope (rotation seulement, expérimental).
    case world

    public var label: String {
        switch self {
        case .screen: return "Fixées à l'écran"
        case .world: return "Ancrées (gyroscope)"
        }
    }
}

/// Préférences du navigateur, gardées en local (UserDefaults, JSON). Aucune donnée de navigation n'y figure.
public struct BrowserPreferences: Equatable, Sendable, Codable {
    public var engine: BrowserSearchEngine = .duckDuckGo
    /// Garder cookies et connexions entre les sessions (magasin persistant de WebKit). Faux par défaut.
    public var keepLogins: Bool = false
    public var anchorMode: BrowserAnchorMode = .screen
    /// Réglages appliqués aux nouvelles fenêtres (le centre est ignoré).
    public var windowSize: NSize = NSize(width: 620, height: 720)
    public var scale: Double = 1
    public var tiltX: Double = 0
    public var tiltY: Double = 0
    public var opacity: Double = 0.97

    public static let storageKey = "nexus.browser.preferences.v1"

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case engine, keepLogins, anchorMode, windowSize, scale, tiltX, tiltY, opacity
    }

    /// Décodage champ par champ : une clé absente (ancienne version) garde sa valeur par défaut.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BrowserPreferences()
        engine = (try? c.decodeIfPresent(BrowserSearchEngine.self, forKey: .engine)) ?? d.engine
        keepLogins = (try? c.decodeIfPresent(Bool.self, forKey: .keepLogins)) ?? d.keepLogins
        anchorMode = (try? c.decodeIfPresent(BrowserAnchorMode.self, forKey: .anchorMode)) ?? d.anchorMode
        windowSize = (try? c.decodeIfPresent(NSize.self, forKey: .windowSize)) ?? d.windowSize
        scale = (try? c.decodeIfPresent(Double.self, forKey: .scale)) ?? d.scale
        tiltX = (try? c.decodeIfPresent(Double.self, forKey: .tiltX)) ?? d.tiltX
        tiltY = (try? c.decodeIfPresent(Double.self, forKey: .tiltY)) ?? d.tiltY
        opacity = (try? c.decodeIfPresent(Double.self, forKey: .opacity)) ?? d.opacity
    }

    /// Valeurs bornées (préférences d'une ancienne version ou corrompues).
    public func sanitized() -> BrowserPreferences {
        var p = self
        let t = BrowserWindowTransform(center: .zero, size: windowSize, scale: scale, tiltX: tiltX, tiltY: tiltY,
                                       opacity: opacity).sanitized()
        p.windowSize = t.size
        p.scale = t.scale
        p.tiltX = t.tiltX
        p.tiltY = t.tiltY
        p.opacity = t.opacity
        return p
    }

    /// Retient la présentation d'une fenêtre pour les suivantes (sans sa position).
    public mutating func remember(_ t: BrowserWindowTransform) {
        let s = t.sanitized()
        windowSize = s.size
        scale = s.scale
        tiltX = s.tiltX
        tiltY = s.tiltY
        opacity = s.opacity
    }

    /// Nouvelle fenêtre centrée dans la vue avec ces réglages.
    public func newWindowTransform(in viewport: NSize) -> BrowserWindowTransform {
        BrowserWindowTransform.centered(in: viewport, size: windowSize, scale: scale, tiltX: tiltX, tiltY: tiltY,
                                        opacity: opacity)
    }

    public func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    /// Décodage tolérant : préférences absentes ou illisibles → valeurs par défaut.
    public static func decode(_ data: Data?) -> BrowserPreferences {
        guard let data, let p = try? JSONDecoder().decode(BrowserPreferences.self, from: data) else {
            return BrowserPreferences()
        }
        return p.sanitized()
    }
}

// MARK: - Ancrage dans le monde (gyroscope)

/// Orientation de l'interface (repère de l'écran par rapport à l'appareil).
public enum BrowserScreenOrientation: String, Sendable, Codable {
    case portrait, portraitUpsideDown, landscapeLeft, landscapeRight
}

/// Ancrage « 3 degrés de liberté » : la rotation de l'appareil (vitesse du gyroscope, repère de l'appareil :
/// x à droite et y vers le haut en portrait, z hors de l'écran) est intégrée, et les fenêtres sont décalées à
/// l'écran du même angle en sens inverse, comme un objet posé devant soi. Les déplacements (marcher) ne sont pas
/// compensés : pas de profondeur sans ARKit, et ARKit remplacerait la capture AVFoundation actuelle.
public struct BrowserWorldAnchor: Equatable, Sendable {
    /// Rotation cumulée autour de x et de y (radians), repère de l'appareil.
    public private(set) var thetaX: Double = 0
    public private(set) var thetaY: Double = 0
    /// Rotation cumulée bornée (au-delà, la fenêtre est de toute façon hors champ).
    public static let maxAngle = 1.2

    public init() {}

    public mutating func reset() {
        thetaX = 0
        thetaY = 0
    }

    /// Ajoute la rotation pendant `dt` secondes (vitesses en rad/s, repère de l'appareil).
    public mutating func integrate(rateX: Double, rateY: Double, dt: Double) {
        guard dt > 0, dt < 0.5, rateX.isFinite, rateY.isFinite else { return }
        thetaX = min(Self.maxAngle, max(-Self.maxAngle, thetaX + rateX * dt))
        thetaY = min(Self.maxAngle, max(-Self.maxAngle, thetaY + rateY * dt))
    }

    /// Décalage à appliquer aux fenêtres (points écran) depuis le dernier `reset`.
    /// Un point fixe droit devant apparaît, après une petite rotation θ, dans la direction (tan θy, −tan θx) du
    /// repère de l'appareil ; on la ramène aux axes de l'écran (x à droite, y vers le bas) selon l'orientation.
    public func screenOffset(orientation: BrowserScreenOrientation, pointsPerRadian ppr: Double) -> NPoint {
        let ox = tan(thetaY)
        let oy = -tan(thetaX)
        let k = ppr.isFinite ? ppr : 0
        switch orientation {
        case .portrait: return NPoint(x: ox * k, y: -oy * k)
        case .portraitUpsideDown: return NPoint(x: -ox * k, y: oy * k)
        case .landscapeLeft: return NPoint(x: oy * k, y: ox * k)
        case .landscapeRight: return NPoint(x: -oy * k, y: -ox * k)
        }
    }

    /// Points par radian à l'écran pour une caméra de champ `longSideFOVDegrees` sur le grand côté de l'image
    /// (≈ 64° pour la caméra grand-angle arrière, valeur approchée), en tenant compte du recadrage aspect-fill.
    public static func pointsPerRadian(mapper: AspectFillMapper, longSideFOVDegrees: Double = 64) -> Double {
        let d = mapper.displayedImageSize
        let long = max(d.width, d.height)
        let half = max(1, min(170, longSideFOVDegrees)) * Double.pi / 360
        guard long > 0 else { return 0 }
        // Projection en perspective : demi-grand côté = f · tan(demi-champ) → f = (long / 2) / tan(demi-champ).
        return (long / 2) / tan(half)
    }
}
