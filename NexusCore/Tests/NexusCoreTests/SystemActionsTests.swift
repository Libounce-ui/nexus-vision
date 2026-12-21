import XCTest
@testable import NexusCore

/// v0.5 système — table des actions, raccourcis clavier et commandes vocales système.
final class SystemActionsTests: XCTestCase {
    private let parser = SystemCommandParser()

    private func assertParse(_ text: String, _ expected: SystemAction?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(parser.parse(text), expected, "« \(text) »", file: file, line: line)
    }

    // MARK: Table

    func testCatalogHasNoShortcutConflict() {
        XCTAssertEqual(SystemActionCatalog.conflictingShortcuts(), [])
    }

    func testEveryAppCanBeOpenedByShortcutAndVoice() {
        for id in NexusAppID.allCases {
            let info = SystemActionCatalog.info(for: .openApp(id))
            XCTAssertEqual(info.action, .openApp(id))
            XCTAssertNotNil(info.shortcut, "raccourci pour \(id)")
            XCTAssertEqual(SystemActionCatalog.action(for: SystemActionCatalog.openShortcut(id)), .openApp(id))
            let d = NexusAppRegistry.descriptor(id)
            for name in d.spokenNames {
                let spoken = parser.parse("Nexus, ouvre \(name)")
                if id == .vision {
                    // « ouvre la caméra » relance la caméra ; la coquille traite les deux de la même façon.
                    XCTAssertTrue(spoken == .startCamera || spoken == .openApp(.vision), "« ouvre \(name) »")
                } else {
                    XCTAssertEqual(spoken, .openApp(id), "« ouvre \(name) »")
                }
            }
        }
    }

    func testVoiceExamplesParseToTheirAction() {
        // Pause / reprise et « oui » restent à CommandParser (Assistant) : exceptions voulues.
        let delegated: Set<SystemAction> = [.toggleAnalysis, .acceptSuggestion]
        for info in SystemActionCatalog.all where !delegated.contains(info.action) {
            for example in info.voiceExamples {
                XCTAssertEqual(parser.parse(example), info.action, "« \(example) » → \(info.title)")
            }
        }
    }

    func testSystemGesturesAreDocumented() {
        let withGesture = SystemActionCatalog.all.filter { $0.gesture != nil }.map(\.action)
        XCTAssertTrue(withGesture.contains(.showHome))
        XCTAssertTrue(withGesture.contains(.showSwitcher))
        XCTAssertTrue(withGesture.contains(.activateFocused))
        XCTAssertTrue(withGesture.contains(.acceptSuggestion))
    }

    func testKeyChordDisplay() {
        XCTAssertEqual(KeyChord("h", [.shift, .command]).display, "⇧⌘H")
        XCTAssertEqual(KeyChord("escape").display, "⎋")
        XCTAssertEqual(KeyChord(",", [.command]).display, "⌘,")
        XCTAssertEqual(KeyChord("v", [.command, .option]).display, "⌥⌘V")
        XCTAssertTrue(KeyChord("leftArrow").isNamedKey)
        XCTAssertFalse(KeyChord("a").isNamedKey)
    }

    func testInfoFallbacks() {
        XCTAssertEqual(SystemActionCatalog.info(for: .closeApp(.browser)).title, "Fermer Navigateur")
        XCTAssertEqual(SystemActionCatalog.info(for: .analyzeObject(4)).action, .analyzeObject(4))
        XCTAssertEqual(SystemActionCatalog.info(for: .moveFocus(-3)).symbol, "chevron.left")
    }

    // MARK: Texte

    func testSystemTextKey() {
        XCTAssertEqual(SystemText.key("Ouvre l'écran d'accueil !"), "ouvre l ecran d accueil")
        XCTAssertEqual(SystemText.key("  Sous-titres  "), "sous titres")
        XCTAssertTrue(SystemText.contains("ouvre le navigateur", "navigateur"))
        XCTAssertFalse(SystemText.contains("ouvre le navigateurs", "navigateur"))
    }

    // MARK: Commandes vocales

    func testNavigationCommands() {
        assertParse("Nexus, accueil", .showHome)
        assertParse("Retour à l'écran d'accueil", .showHome)
        assertParse("ferme l'accueil", .dismiss)
        assertParse("Montre-moi les applis ouvertes", .showSwitcher)
        assertParse("changer d'application", .showSwitcher)
        assertParse("Nexus ouvre le centre de contrôle s'il te plaît", .showControlCenter)
        assertParse("retour", .dismiss)
        assertParse("appli précédente", .nextApp)
        assertParse("application suivante", .previousApp)
    }

    func testOpenAndCloseApps() {
        assertParse("Nexus, ouvre le navigateur", .openApp(.browser))
        assertParse("Est-ce que tu peux lancer internet ?", .openApp(.browser))
        assertParse("active les sous-titres", .openApp(.captions))
        assertParse("Sous-titres", .openApp(.captions))
        assertParse("désactive les sous-titres", .closeApp(.captions))
        assertParse("ferme le navigateur", .closeApp(.browser))
        assertParse("quitte l'assistant", .closeApp(.assistant))
        assertParse("active le suivi du regard", .openApp(.gaze))
        assertParse("arrête le regard", .closeApp(.gaze))
        assertParse("ouvre les réglages", .openApp(.settings))
        assertParse("ferme ça", .closeFocusedApp)
        assertParse("ferme la fenêtre", .closeFocusedApp)
    }

    func testCameraAndObjectCommands() {
        assertParse("Arrête la caméra", .stopCamera)
        assertParse("coupe la caméra", .stopCamera)
        assertParse("rallume, enfin allume la caméra", .startCamera)
        assertParse("passe à la caméra avant", .switchCamera)
        assertParse("change de caméra", .switchCamera)
        assertParse("Lis le texte", .openApp(.readText))
        assertParse("lis-moi l'étiquette", .openApp(.readText))
        assertParse("analyse ça", .analyzeSelection)
        assertParse("analyse une photo", .analyzePhoto)
        assertParse("apprends cet objet", .teachSelection)
        assertParse("calibre le regard", .calibrateGaze)
        assertParse("lance le mode démo", .toggleDemo)
    }

    func testSuggestionCommands() {
        assertParse("désactive les suggestions", .setSuggestions(false))
        assertParse("réactive les suggestions", .setSuggestions(true))
        assertParse("ignore la suggestion", .dismissSuggestion)
        assertParse("ferme la suggestion", .dismissSuggestion)
    }

    func testLeavesAssistantCommandsAlone() {
        // Ces phrases sont pour CommandParser / l'Assistant : le parseur système ne doit rien prendre.
        assertParse("Qu'est-ce que c'est ?", nil)
        assertParse("à quoi ça sert ?", nil)
        assertParse("lance un minuteur de 5 minutes", nil)
        assertParse("arrête le minuteur", nil)
        assertParse("stop", nil)
        assertParse("pause", nil)
        assertParse("reprends", nil)
        assertParse("arrête de regarder", nil)
        assertParse("arrête l'analyse", nil)
        assertParse("oui", nil)
        assertParse("Nexus", nil)
        assertParse("", nil)
        assertParse("le navigateur est un peu lent aujourd'hui", nil)
        assertParse("combien de temps pour les sous-titres", nil)
    }
}
