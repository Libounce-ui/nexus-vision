import XCTest
@testable import NexusCore

/// v0.5 système — suggestions locales : règles, stabilité, limitation de fréquence, désactivation, purge.
final class SuggestionEngineTests: XCTestCase {

    private func object(_ id: Int, _ name: String, confidence: Double = 0.8, selected: Bool = false,
                        pending: Bool = false, box: NRect = NRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)) -> SuggestionObject {
        SuggestionObject(id: id, name: name, confidence: confidence, box: box, isSelected: selected, isPending: pending)
    }

    private func context(_ t: Double, objects: [SuggestionObject] = [], hands: [SuggestionHand] = [],
                         selection: Bool = false, speech: Bool = false, open: Set<NexusAppID> = [],
                         canRead: Bool = true, busy: Bool = false) -> SuggestionContext {
        SuggestionContext(time: t, objects: objects, hands: hands, hasSelection: selection, speechDetected: speech,
                          openApps: open, canReadText: canRead, isBusy: busy)
    }

    // MARK: Règles

    func testTextAndAnalysisRules() {
        XCTAssertTrue(SuggestionRules.isTextBearing(object(1, "Livre")))
        XCTAssertTrue(SuggestionRules.isTextBearing(object(1, "Panneau stop")))
        XCTAssertTrue(SuggestionRules.isTextBearing(object(1, "Ticket de caisse")))
        XCTAssertFalse(SuggestionRules.isTextBearing(object(1, "Mug")))
        XCTAssertFalse(SuggestionRules.isTextBearing(object(1, "Panneau solaire")))
        XCTAssertTrue(SuggestionRules.needsAnalysis(object(1, "Flacon de médicaments")))
        XCTAssertTrue(SuggestionRules.needsAnalysis(object(1, "Plaquette de médicaments")))
        XCTAssertTrue(SuggestionRules.needsAnalysis(object(1, "Boîte de conserve")))
        XCTAssertFalse(SuggestionRules.needsAnalysis(object(1, "Boîte aux lettres")))
        XCTAssertFalse(SuggestionRules.needsAnalysis(object(1, "Chaise")))
    }

    func testSensitiveDocumentsAreNeverSuggested() {
        for name in ["Carte d'identité", "Carte bancaire", "Chéquier", "Passeport"] {
            let o = object(1, name)
            XCTAssertTrue(SuggestionRules.isSensitive(o), name)
            XCTAssertFalse(SuggestionRules.isTextBearing(o), name)
            XCTAssertFalse(SuggestionRules.needsAnalysis(o), name)
        }
        var engine = SuggestionEngine()
        for t in stride(from: 100.0, through: 110.0, by: 0.5) {
            XCTAssertNil(engine.update(context(t, objects: [object(1, "Carte d'identité")])))
        }
    }

    func testCandidatesPriority() {
        let ctx = context(0,
                          objects: [object(1, "Livre"), object(2, "Flacon de médicaments", box: NRect(x: 0.1, y: 0.1, width: 0.1, height: 0.1))],
                          hands: [SuggestionHand(gesture: .openPalm, point: NPoint(x: 0.45, y: 0.38))],
                          speech: true)
        let kinds = SuggestionEngine.candidates(ctx).map(\.kind)
        XCTAssertEqual(kinds, [.captions, .analyze, .readText, .gestureTip])
    }

    func testCandidatesRespectContext() {
        // Sous-titres déjà ouverts, simulation (rien à lire), sélection en cours : aucun candidat.
        let ctx = context(0, objects: [object(1, "Livre"), object(2, "Médicament")],
                          hands: [SuggestionHand(gesture: .openPalm, point: NPoint(x: 0.5, y: 0.5))],
                          selection: true, speech: true, open: [.captions], canRead: false)
        XCTAssertEqual(SuggestionEngine.candidates(ctx), [])
        // Nom en cours ou confiance faible : ignorés.
        let weak = context(0, objects: [object(1, "Livre", confidence: 0.2), object(2, "Journal", pending: true)])
        XCTAssertEqual(SuggestionEngine.candidates(weak), [])
        // Pincement en cours : pas d'astuce (l'utilisateur sait déjà faire).
        let pinching = context(0, objects: [object(1, "Mug")],
                               hands: [SuggestionHand(gesture: .pinch, point: NPoint(x: 0.5, y: 0.5))])
        XCTAssertEqual(SuggestionEngine.candidates(pinching), [])
    }

    func testAnalyzeActionDependsOnSelection() {
        let free = SuggestionEngine.candidates(context(0, objects: [object(7, "Médicament")]))
        XCTAssertEqual(free.first?.action, .analyzeObject(7))
        let selected = SuggestionEngine.candidates(context(0, objects: [object(7, "Médicament", selected: true)], selection: true))
        XCTAssertEqual(selected.first?.action, .analyzeSelection)
        XCTAssertEqual(selected.first?.title, "Analyser le médicament ?")
    }

    // MARK: Moteur

    func testNeedsStabilityBeforeShowing() {
        var engine = SuggestionEngine()
        let book = [object(1, "Livre")]
        XCTAssertNil(engine.update(context(100, objects: book)))
        XCTAssertNil(engine.update(context(101, objects: book)))
        let s = engine.update(context(101.6, objects: book))
        XCTAssertEqual(s?.kind, .readText)
        XCTAssertEqual(s?.detail, "Un livre est visible.")
        XCTAssertEqual(s?.action, .openApp(.readText))
        // Condition interrompue : le chrono repart.
        var other = SuggestionEngine()
        XCTAssertNil(other.update(context(100, objects: book)))
        XCTAssertNil(other.update(context(101, objects: [])))
        XCTAssertNil(other.update(context(102, objects: book)))
        XCTAssertNil(other.update(context(103, objects: book)))
        XCTAssertNotNil(other.update(context(103.6, objects: book)))
    }

    func testVisibleSuggestionStaysThenExpiresWithoutRepeating() {
        var engine = SuggestionEngine()
        let book = [object(1, "Livre")]
        engine.update(context(100, objects: book))
        let first = engine.update(context(101.5, objects: book))
        XCTAssertNotNil(first)
        XCTAssertEqual(engine.update(context(105, objects: book))?.id, first?.id, "même suggestion tant qu'elle est visible")
        XCTAssertNil(engine.update(context(110.6, objects: book)), "expirée après 9 s")
        XCTAssertNil(engine.current)
        // Même livre : pas avant le délai de répétition (240 s).
        for t in stride(from: 130.0, through: 340.0, by: 10) {
            XCTAssertNil(engine.update(context(t, objects: book)), "t = \(t)")
        }
        XCTAssertNotNil(engine.update(context(351, objects: book)))
    }

    func testMinimumIntervalBetweenDifferentSuggestions() {
        var engine = SuggestionEngine()
        let book = [object(1, "Livre")]
        engine.update(context(100, objects: book))
        XCTAssertNotNil(engine.update(context(101.5, objects: book)))
        engine.dismiss(at: 102)
        // Quelqu'un parle juste après : rien avant 25 s depuis la dernière suggestion.
        XCTAssertNil(engine.update(context(103, speech: true)))
        XCTAssertNil(engine.update(context(110, speech: true)))
        XCTAssertNil(engine.update(context(126, speech: true)))
        let captions = engine.update(context(127, speech: true))
        XCTAssertEqual(captions?.kind, .captions)
        XCTAssertEqual(captions?.action, .openApp(.captions))
    }

    func testDismissSilencesTheKindThenMutesIt() {
        var policy = SuggestionPolicy()
        policy.minInterval = 0
        policy.dismissCooldown = 50
        var engine = SuggestionEngine(policy: policy)
        let book = [object(1, "Livre")]
        let journal = [object(2, "Journal")]
        engine.update(context(100, objects: book))
        XCTAssertNotNil(engine.update(context(102, objects: book)))
        engine.dismiss(at: 102)
        // Autre texte, même type : silence pendant le délai de refus.
        engine.update(context(103, objects: journal))
        XCTAssertNil(engine.update(context(110, objects: journal)))
        XCTAssertNotNil(engine.update(context(153, objects: journal)))
        engine.dismiss(at: 153)
        // Deuxième refus : ce type se tait jusqu'à la purge.
        let magazine = [object(3, "Magazine")]
        engine.update(context(300, objects: magazine))
        XCTAssertNil(engine.update(context(310, objects: magazine)))
        XCTAssertNil(engine.update(context(5000, objects: magazine)))
        // Les autres types restent possibles.
        engine.update(context(5001, speech: true))
        XCTAssertEqual(engine.update(context(5004, speech: true))?.kind, .captions)
        // Purge (arrêt, arrière-plan) : tout est oublié.
        engine.reset()
        XCTAssertNil(engine.current)
        engine.update(context(6000, objects: magazine))
        XCTAssertEqual(engine.update(context(6002, objects: magazine))?.kind, .readText)
    }

    func testAcceptReturnsActionAndSatisfiedSuggestionDisappears() {
        var engine = SuggestionEngine()
        engine.update(context(100, speech: true))
        XCTAssertEqual(engine.update(context(102.5, speech: true))?.kind, .captions)
        XCTAssertEqual(engine.accept(at: 103), .openApp(.captions))
        XCTAssertNil(engine.current)
        XCTAssertNil(engine.accept(at: 104), "rien à accepter")

        var other = SuggestionEngine()
        other.update(context(100, speech: true))
        XCTAssertNotNil(other.update(context(102.5, speech: true)))
        // L'utilisateur ouvre lui-même les sous-titres : la suggestion n'a plus lieu d'être.
        XCTAssertNil(other.update(context(103, speech: true, open: [.captions])))
        XCTAssertNil(other.current)
    }

    func testBusyHidesAndBlocks() {
        var engine = SuggestionEngine()
        let book = [object(1, "Livre")]
        engine.update(context(100, objects: book, busy: true))
        XCTAssertNil(engine.update(context(105, objects: book, busy: true)), "jamais pendant une feuille ou une saisie")
        XCTAssertNotNil(engine.update(context(106, objects: book)), "condition stable déjà mesurée")
        XCTAssertNil(engine.update(context(107, objects: book, busy: true)), "disparaît si le moment devient inopportun")
    }

    func testDisableClearsAndBlocks() {
        var engine = SuggestionEngine()
        let book = [object(1, "Livre")]
        engine.update(context(100, objects: book))
        XCTAssertNotNil(engine.update(context(102, objects: book)))
        engine.isEnabled = false
        XCTAssertNil(engine.current)
        for t in stride(from: 103.0, through: 400.0, by: 20) {
            XCTAssertNil(engine.update(context(t, objects: [object(2, "Journal")], speech: true)))
        }
        engine.isEnabled = true
        engine.update(context(500, speech: true))
        XCTAssertNotNil(engine.update(context(503, speech: true)))
    }

    func testGestureTipLimitedPerSession() {
        var policy = SuggestionPolicy()
        policy.minInterval = 0
        policy.repeatCooldown = 0
        var engine = SuggestionEngine(policy: policy)
        let mug = [object(1, "Mug")]
        let hand = [SuggestionHand(gesture: .openPalm, point: NPoint(x: 0.5, y: 0.5))]
        var shown = 0
        var t = 100.0
        while t < 400 {
            if let s = engine.update(context(t, objects: mug, hands: hand)), s.shownAt == t {
                XCTAssertEqual(s.kind, .gestureTip)
                XCTAssertNil(s.action)
                shown += 1
            }
            t += 0.5
        }
        XCTAssertEqual(shown, policy.maxGestureTips)
        // Une sélection réussie fait disparaître l'astuce visible.
        var other = SuggestionEngine()
        other.update(context(100, objects: mug, hands: hand))
        XCTAssertNotNil(other.update(context(101.5, objects: mug, hands: hand)))
        XCTAssertNil(other.update(context(102, objects: mug, hands: hand, selection: true)))
    }

    func testHistoryStaysBounded() {
        var policy = SuggestionPolicy()
        policy.minInterval = 0
        policy.objectStableDuration = 0
        policy.maxHistory = 4
        var engine = SuggestionEngine(policy: policy)
        var t = 100.0
        for i in 0..<30 {
            // Un texte différent à chaque fois, accepté : une clé de limitation de plus à chaque tour.
            XCTAssertNotNil(engine.update(context(t, objects: [object(i, "Livre \(i)")])), "tour \(i)")
            _ = engine.accept(at: t)
            t += 1
            XCTAssertLessThanOrEqual(engine.historyCount, policy.maxHistory + SuggestionKind.allCases.count)
        }
    }

    func testFrenchLabels() {
        XCTAssertEqual(SuggestionEngine.withArticle("Inhalateur"), "l'inhalateur")
        XCTAssertEqual(SuggestionEngine.withArticle("Boîte de conserve"), "la boîte de conserve")
        XCTAssertEqual(SuggestionEngine.withArticle("Flacon de médicaments"), "le flacon de médicaments")
        XCTAssertEqual(SuggestionEngine.withIndefinite("Affiche"), "une affiche")
        XCTAssertEqual(SuggestionEngine.withIndefinite("Journal"), "un journal")
        XCTAssertEqual(SuggestionEngine.capitalized("un livre"), "Un livre")
    }
}
