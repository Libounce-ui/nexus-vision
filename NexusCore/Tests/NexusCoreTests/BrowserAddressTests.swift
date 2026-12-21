import XCTest
@testable import NexusCore

/// v0.5 navigateur — barre d'adresse, moteurs de recherche, préférences locales, ancrage gyroscopique.
final class BrowserAddressTests: XCTestCase {

    private let ddg = BrowserSearchEngine.duckDuckGo

    // MARK: Adresses

    func testEmptyInput() {
        XCTAssertEqual(BrowserAddress.resolve("   ", engine: ddg), .empty)
    }

    func testDomainsBecomeHTTPS() {
        XCTAssertEqual(BrowserAddress.resolve("lemonde.fr", engine: ddg), .url("https://lemonde.fr"))
        XCTAssertEqual(BrowserAddress.resolve(" fr.wikipedia.org/wiki/Paris ", engine: ddg),
                       .url("https://fr.wikipedia.org/wiki/Paris"))
        XCTAssertEqual(BrowserAddress.resolve("localhost:8080", engine: ddg), .url("https://localhost:8080"))
        XCTAssertEqual(BrowserAddress.resolve("exemple.fr:8080/chemin", engine: ddg), .url("https://exemple.fr:8080/chemin"))
        XCTAssertEqual(BrowserAddress.resolve("192.168.1.10", engine: ddg), .url("https://192.168.1.10"))
    }

    func testExplicitHTTPAddressesAreKept() {
        XCTAssertEqual(BrowserAddress.resolve("https://www.service-public.fr/x?y=1", engine: ddg),
                       .url("https://www.service-public.fr/x?y=1"))
        XCTAssertEqual(BrowserAddress.resolve("HTTP://Example.com", engine: ddg), .url("HTTP://Example.com"))
    }

    func testTextBecomesASearch() {
        XCTAssertEqual(BrowserAddress.resolve("météo paris", engine: ddg),
                       .search(query: "météo paris", url: "https://duckduckgo.com/?q=m%C3%A9t%C3%A9o%20paris"))
        XCTAssertEqual(BrowserAddress.resolve("chat", engine: .qwant).loadableURL, "https://www.qwant.com/?q=chat")
        XCTAssertEqual(BrowserAddress.resolve("a.b", engine: ddg).loadableURL, "https://duckduckgo.com/?q=a.b")
        XCTAssertEqual(BrowserAddress.resolve("1+1=2 & co", engine: ddg).loadableURL,
                       "https://duckduckgo.com/?q=1%2B1%3D2%20%26%20co")
        // Deux-points dans une phrase : recherche, pas un schéma refusé.
        if case .search = BrowserAddress.resolve("recette : crêpes", engine: ddg) {} else { XCTFail("recherche attendue") }
        if case .search = BrowserAddress.resolve("recette: crêpes", engine: ddg) {} else { XCTFail("recherche attendue") }
    }

    func testDangerousSchemesAreBlocked() {
        XCTAssertEqual(BrowserAddress.resolve("javascript:alert(1)", engine: ddg), .blocked(scheme: "javascript"))
        XCTAssertEqual(BrowserAddress.resolve("file:///etc/passwd", engine: ddg), .blocked(scheme: "file"))
        XCTAssertEqual(BrowserAddress.resolve("data:text/html,<b>x</b>", engine: ddg), .blocked(scheme: "data"))
        XCTAssertEqual(BrowserAddress.resolve("tel:0600000000", engine: ddg), .blocked(scheme: "tel"))
        XCTAssertEqual(BrowserAddress.resolve("mailto:a@b.fr", engine: ddg), .blocked(scheme: "mailto"))
        XCTAssertNil(BrowserAddress.resolve("javascript:alert(1)", engine: ddg).loadableURL)
    }

    func testEveryEngineBuildsAnHTTPSURL() {
        for e in BrowserSearchEngine.allCases {
            let u = e.searchURL(for: "nexus vision")
            XCTAssertTrue(u.hasPrefix("https://"), e.rawValue)
            XCTAssertTrue(u.hasSuffix("nexus%20vision"), e.rawValue)
            XCTAssertNotNil(URL(string: u), e.rawValue)
            XCTAssertFalse(e.label.isEmpty)
        }
        XCTAssertEqual(BrowserPreferences().engine, .duckDuckGo, "moteur par défaut respectueux de la vie privée")
    }

    func testDisplayHost() {
        XCTAssertEqual(BrowserAddress.displayHost("https://www.lemonde.fr/international"), "lemonde.fr")
        XCTAssertEqual(BrowserAddress.displayHost("https://duckduckgo.com/?q=x"), "duckduckgo.com")
        XCTAssertEqual(BrowserAddress.displayHost(nil), "")
        XCTAssertEqual(BrowserAddress.displayHost("pas une adresse"), "")
    }

    // MARK: Préférences

    func testPreferencesDefaultsArePrivate() {
        let p = BrowserPreferences()
        XCTAssertFalse(p.keepLogins, "données des sites non persistantes par défaut")
        XCTAssertEqual(p.anchorMode, .screen)
    }

    func testPreferencesRoundTrip() {
        var p = BrowserPreferences()
        p.engine = .ecosia
        p.keepLogins = true
        p.anchorMode = .world
        p.scale = 0.8
        p.tiltY = -12
        let back = BrowserPreferences.decode(p.encoded())
        XCTAssertEqual(back, p)
    }

    func testPreferencesDecodingIsTolerant() {
        XCTAssertEqual(BrowserPreferences.decode(nil), BrowserPreferences())
        XCTAssertEqual(BrowserPreferences.decode(Data("pas du json".utf8)), BrowserPreferences())
        let partial = BrowserPreferences.decode(Data(#"{"engine":"qwant"}"#.utf8))
        XCTAssertEqual(partial.engine, .qwant)
        XCTAssertEqual(partial.windowSize, BrowserPreferences().windowSize)
        let wild = BrowserPreferences.decode(Data(#"{"scale":9,"tiltX":-90,"opacity":0,"engine":"inconnu"}"#.utf8))
        XCTAssertEqual(wild.scale, BrowserWindowTransform.maxScale)
        XCTAssertEqual(wild.tiltX, -BrowserWindowTransform.maxTilt)
        XCTAssertEqual(wild.opacity, BrowserWindowTransform.minOpacity)
        XCTAssertEqual(wild.engine, .duckDuckGo, "moteur inconnu → défaut")
    }

    func testRememberAppliesToNewWindowsButNotThePosition() {
        var p = BrowserPreferences()
        let t = BrowserWindowTransform(center: NPoint(x: 9, y: 9), size: NSize(width: 500, height: 400),
                                       scale: 0.75, tiltX: 10, tiltY: -5, opacity: 0.6)
        p.remember(t)
        let n = p.newWindowTransform(in: NSize(width: 1200, height: 900))
        XCTAssertEqual(n.center, NPoint(x: 600, y: 450))
        XCTAssertEqual(n.size, NSize(width: 500, height: 400))
        XCTAssertEqual(n.scale, 0.75)
        XCTAssertEqual(n.tiltX, 10)
        XCTAssertEqual(n.tiltY, -5)
        XCTAssertEqual(n.opacity, 0.6)
    }

    // MARK: Ancrage gyroscopique

    func testWorldAnchorPortrait() {
        var a = BrowserWorldAnchor()
        // L'appareil tourne vers la gauche (rotation positive autour de y) : le monde glisse vers la droite.
        a.integrate(rateX: 0, rateY: 0.5, dt: 0.2)
        let o = a.screenOffset(orientation: .portrait, pointsPerRadian: 1000)
        XCTAssertEqual(o.x, tan(0.1) * 1000, accuracy: 1e-9)
        XCTAssertEqual(o.y, 0, accuracy: 1e-9)
        // L'appareil bascule vers le haut (rotation positive autour de x) : le monde descend.
        var b = BrowserWorldAnchor()
        b.integrate(rateX: 0.5, rateY: 0, dt: 0.2)
        XCTAssertGreaterThan(b.screenOffset(orientation: .portrait, pointsPerRadian: 1000).y, 0)
    }

    func testWorldAnchorFollowsInterfaceOrientation() {
        var a = BrowserWorldAnchor()
        a.integrate(rateX: 0, rateY: 0.5, dt: 0.2)
        let left = a.screenOffset(orientation: .landscapeLeft, pointsPerRadian: 1000)
        let right = a.screenOffset(orientation: .landscapeRight, pointsPerRadian: 1000)
        let upside = a.screenOffset(orientation: .portraitUpsideDown, pointsPerRadian: 1000)
        XCTAssertEqual(left.x, 0, accuracy: 1e-9)
        XCTAssertGreaterThan(left.y, 0)
        XCTAssertEqual(right.y, -left.y, accuracy: 1e-9)
        XCTAssertLessThan(upside.x, 0)
    }

    func testWorldAnchorIgnoresBadSamplesAndClamps() {
        var a = BrowserWorldAnchor()
        a.integrate(rateX: 1, rateY: 1, dt: 3)          // trou trop grand : ignoré
        a.integrate(rateX: .nan, rateY: 1, dt: 0.01)
        XCTAssertEqual(a.thetaX, 0)
        XCTAssertEqual(a.thetaY, 0)
        for _ in 0..<1000 { a.integrate(rateX: 5, rateY: -5, dt: 0.1) }
        XCTAssertEqual(a.thetaX, BrowserWorldAnchor.maxAngle)
        XCTAssertEqual(a.thetaY, -BrowserWorldAnchor.maxAngle)
        a.reset()
        XCTAssertEqual(a.screenOffset(orientation: .portrait, pointsPerRadian: 800), .zero)
    }

    func testPointsPerRadian() {
        let mapper = AspectFillMapper(imageSize: NSize(width: 1280, height: 720), viewSize: NSize(width: 1280, height: 720))
        XCTAssertEqual(BrowserWorldAnchor.pointsPerRadian(mapper: mapper, longSideFOVDegrees: 90), 640, accuracy: 1e-6)
    }
}
