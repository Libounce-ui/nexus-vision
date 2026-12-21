import XCTest
@testable import NexusCore

/// v0.5 système — registre des applis et pile des applis ouvertes.
final class SystemAppsTests: XCTestCase {

    // MARK: Registre

    func testRegistryDescribesEveryAppOnce() {
        let all = NexusAppRegistry.all
        XCTAssertEqual(all.map(\.id), NexusAppID.allCases)
        XCTAssertEqual(Set(all.map(\.title)).count, all.count, "titres uniques")
        for d in all {
            XCTAssertFalse(d.title.isEmpty)
            XCTAssertFalse(d.symbol.isEmpty)
            XCTAssertFalse(d.spokenNames.isEmpty, "\(d.id) doit avoir un nom prononçable")
            for name in d.spokenNames {
                XCTAssertEqual(SystemText.key(name), name, "nom déjà normalisé : \(name)")
            }
        }
    }

    func testOnlyVisionIsPinnedAndBase() {
        for d in NexusAppRegistry.all {
            XCTAssertEqual(d.isPinned, d.id == .vision)
            XCTAssertEqual(d.presentation == .base, d.id == .vision)
        }
        XCTAssertEqual(NexusAppRegistry.descriptor(.captions).presentation, .overlay)
        XCTAssertEqual(NexusAppRegistry.descriptor(.browser).presentation, .window)
        XCTAssertEqual(NexusAppRegistry.descriptor(.assistant).presentation, .window)
        XCTAssertEqual(NexusAppRegistry.descriptor(.gaze).presentation, .mode)
        XCTAssertFalse(NexusAppRegistry.descriptor(.settings).appearsInSwitcher)
        XCTAssertTrue(NexusAppRegistry.descriptor(.captions).usesMicrophone)
    }

    func testHomeHidesDeveloperUnlessEnabled() {
        XCTAssertFalse(NexusAppRegistry.homeApps(developerMode: false).contains { $0.id == .developer })
        XCTAssertTrue(NexusAppRegistry.homeApps(developerMode: true).contains { $0.id == .developer })
        XCTAssertEqual(NexusAppRegistry.homeApps(developerMode: false).first?.id, .vision)
    }

    func testAppMentionedPrefersLongestName() {
        XCTAssertEqual(NexusAppRegistry.app(mentionedIn: "ouvre le navigateur"), .browser)
        XCTAssertEqual(NexusAppRegistry.app(mentionedIn: "va sur internet"), .browser)
        XCTAssertEqual(NexusAppRegistry.app(mentionedIn: "active les sous titres"), .captions)
        XCTAssertEqual(NexusAppRegistry.app(mentionedIn: "ouvre lire le texte"), .readText)
        XCTAssertEqual(NexusAppRegistry.app(mentionedIn: "active le suivi du regard"), .gaze)
        XCTAssertEqual(NexusAppRegistry.app(mentionedIn: "ouvre les outils de developpement"), .developer)
        XCTAssertNil(NexusAppRegistry.app(mentionedIn: "regarder la tele"), "mots entiers seulement")
        XCTAssertNil(NexusAppRegistry.app(mentionedIn: "bonjour"))
    }

    // MARK: Pile

    func testStackStartsWithVisionFocused() {
        let stack = AppStack()
        XCTAssertEqual(stack.order, [.vision])
        XCTAssertEqual(stack.focused, .vision)
        XCTAssertEqual(stack.switcherApps, [.vision])
    }

    func testOpenMovesToFrontAndFocusFollowsWindows() {
        var stack = AppStack()
        XCTAssertTrue(stack.open(.browser))
        XCTAssertTrue(stack.open(.captions))
        XCTAssertEqual(stack.order, [.vision, .browser, .captions])
        // Les sous-titres (bandeau) ne prennent pas le clavier : le navigateur garde le premier plan.
        XCTAssertEqual(stack.focused, .browser)
        stack.open(.assistant)
        XCTAssertEqual(stack.focused, .assistant)
        stack.open(.browser)
        XCTAssertEqual(stack.order, [.vision, .captions, .assistant, .browser])
        XCTAssertEqual(stack.focused, .browser)
        XCTAssertEqual(stack.switcherApps, [.browser, .assistant, .captions, .vision])
    }

    func testModalAppsAreNeverInTheStack() {
        var stack = AppStack()
        XCTAssertFalse(stack.open(.settings))
        XCTAssertFalse(stack.open(.readText))
        XCTAssertFalse(stack.open(.developer))
        XCTAssertEqual(stack.order, [.vision])
    }

    func testCloseRefusesVisionAndUnknown() {
        var stack = AppStack([.browser])
        XCTAssertFalse(stack.close(.vision))
        XCTAssertFalse(stack.close(.captions))
        XCTAssertTrue(stack.close(.browser))
        XCTAssertEqual(stack.order, [.vision])
        XCTAssertEqual(stack.focused, .vision)
    }

    func testSetRunningKeepsOrderOfOthers() {
        var stack = AppStack([.browser, .assistant])
        stack.setRunning(.captions, true)
        stack.setRunning(.captions, true)   // déjà ouverte : ordre inchangé
        XCTAssertEqual(stack.order, [.vision, .browser, .assistant, .captions])
        stack.open(.browser)
        stack.setRunning(.captions, true)
        XCTAssertEqual(stack.order, [.vision, .assistant, .captions, .browser], "pas de remontée d'une appli déjà ouverte")
        stack.setRunning(.captions, false)
        XCTAssertEqual(stack.order, [.vision, .assistant, .browser])
        stack.setRunning(.vision, false)
        XCTAssertTrue(stack.isOpen(.vision), "la vision ne se ferme jamais")
    }

    func testVisibleWindowsAndSlots() {
        var stack = AppStack([.assistant, .browser])
        XCTAssertEqual(stack.visibleWindows(maxWindows: 2), [.assistant, .browser])
        XCTAssertEqual(stack.slot(for: .browser, maxWindows: 2), .primary)
        XCTAssertEqual(stack.slot(for: .assistant, maxWindows: 2), .secondary)
        // iPhone : une seule fenêtre dessinée, l'autre reste ouverte (sélecteur).
        XCTAssertEqual(stack.visibleWindows(maxWindows: 1), [.browser])
        XCTAssertNil(stack.slot(for: .assistant, maxWindows: 1))
        XCTAssertTrue(stack.isOpen(.assistant))
        XCTAssertEqual(stack.visibleWindows(maxWindows: 0), [])
        stack.open(.assistant)
        XCTAssertEqual(stack.slot(for: .assistant, maxWindows: 1), .primary)
        XCTAssertNil(stack.slot(for: .vision, maxWindows: 2), "la vision n'est pas une fenêtre")
    }

    func testVisionActsAsDesktop() {
        var stack = AppStack([.assistant, .browser, .captions])
        XCTAssertEqual(stack.focused, .browser)
        // Retour à la vision : les fenêtres se rangent (toujours ouvertes), la vision a le premier plan.
        stack.open(.vision)
        XCTAssertEqual(stack.visibleWindows(maxWindows: 2), [])
        XCTAssertEqual(stack.focused, .vision)
        XCTAssertTrue(stack.isOpen(.assistant) && stack.isOpen(.browser))
        XCTAssertEqual(stack.switcherApps.first, .vision)
        // Rouvrir une fenêtre la remet seule au-dessus de la vision.
        stack.open(.browser)
        XCTAssertEqual(stack.visibleWindows(maxWindows: 2), [.browser])
        XCTAssertEqual(stack.focused, .browser)
    }

    func testNeighborCyclesLikeCommandTab() {
        let stack = AppStack([.captions, .browser])   // ordre : vision, captions, browser
        XCTAssertEqual(stack.neighbor(1), .captions, "l'appli d'avant")
        XCTAssertEqual(stack.neighbor(2), .vision)
        XCTAssertEqual(stack.neighbor(3), .browser, "en boucle")
        XCTAssertEqual(stack.neighbor(-1), .vision)
        XCTAssertEqual(AppStack().neighbor(1), .vision)
    }
}
