import XCTest
@testable import NexusCore

final class AssistantTests: XCTestCase {
    private var assistant: Assistant!
    private let scene = SceneSummary(handCount: 1, gestures: [.point], motion: .stable, contextCount: 42)

    override func setUp() {
        super.setUp()
        assistant = Assistant()
    }

    private func ask(_ text: String, selection: SelectionContext? = nil, timer: TimerEngine = TimerEngine(),
                     scene: SceneSummary? = nil, now: Double = 0) -> AssistantReply {
        assistant.handle(text, selection: selection, timer: timer, scene: scene ?? self.scene, now: now)
    }

    private func selection(_ labels: [(String, Double)], tracking: Bool = true) -> SelectionContext {
        SelectionContext(selectionID: 1, labels: labels.map { LabelScore(identifier: $0.0, confidence: $0.1) }, isTracking: tracking)
    }

    // MARK: Parcours de démo

    func testDemoCupWhatIsItThenWhatIsItFor() {
        let cup = selection([("cup", 0.82), ("bowl", 0.06)])
        let r1 = ask("Qu'est-ce que c'est ?", selection: cup)
        XCTAssertEqual(r1.effect, .none)
        XCTAssertTrue(r1.text.contains("une tasse"), r1.text)
        XCTAssertTrue(r1.text.contains("82"), r1.text)

        let r2 = ask("À quoi ça sert ?", selection: cup)
        XCTAssertEqual(r2.effect, .none)
        XCTAssertTrue(r2.text.hasPrefix("Une tasse : sert à boire"), r2.text)
    }

    func testWhatIsItWithoutSelectionInvitesToTouchOrPinch() {
        let r = ask("c'est quoi")
        XCTAssertTrue(r.text.contains("Touchez"), r.text)
        XCTAssertTrue(r.text.contains("pincez"), r.text)
        let r2 = ask("à quoi ça sert")
        XCTAssertTrue(r2.text.contains("Sélectionnez"), r2.text)
    }

    func testPendingClassification() {
        let r = ask("qu'est-ce que c'est", selection: selection([]))
        XCTAssertTrue(r.text.contains("Analyse en cours"), r.text)
        let r2 = ask("à quoi ça sert", selection: selection([]))
        XCTAssertTrue(r2.text.contains("Analyse en cours"), r2.text)
    }

    func testUncertainProposesCandidatesAndAbstains() {
        let sel = selection([("cup", 0.40), ("bowl", 0.36)])
        let r = ask("c'est quoi", selection: sel)
        XCTAssertTrue(r.text.contains("pas sûr"), r.text)
        XCTAssertTrue(r.text.contains("tasse") && r.text.contains("bol"), r.text)
        let r2 = ask("à quoi ça sert", selection: sel)
        XCTAssertTrue(r2.text.contains("pas sûr"), r2.text)
        XCTAssertFalse(r2.text.contains("boire"), "abstention : pas d'usage affirmé")
    }

    func testSynonymLabelsAreMergedBeforeDeciding() {
        // « mug » et « cup » désignent la même fiche : la marge se calcule contre « bowl ».
        let sel = selection([("mug", 0.45), ("cup", 0.40), ("bowl", 0.12)])
        let r = ask("c'est quoi", selection: sel)
        XCTAssertTrue(r.text.hasPrefix("C'est probablement une tasse"), r.text)
    }

    func testNothingRecognized() {
        let r = ask("c'est quoi", selection: selection([("cup", 0.05)]))
        XCTAssertTrue(r.text.contains("ne reconnais pas"), r.text)
    }

    func testLostTrack() {
        let r = ask("c'est quoi", selection: selection([("cup", 0.82)], tracking: false))
        XCTAssertTrue(r.text.contains("perdu"), r.text)
        let r2 = ask("c'est quoi", selection: selection([], tracking: false))
        XCTAssertTrue(r2.text.contains("perdu"), r2.text)
        let r3 = ask("à quoi ça sert", selection: selection([("cup", 0.82)], tracking: false))
        XCTAssertTrue(r3.text.contains("ne le vois plus"), r3.text)
    }

    func testNoFicheForCategory() {
        // v0.2 : « dog » a une fiche COCO ; « tree » n'a qu'une traduction.
        let r = ask("à quoi ça sert", selection: selection([("tree", 0.9)]))
        XCTAssertTrue(r.text.contains("arbre"), r.text)
        XCTAssertTrue(r.text.contains("pas de fiche"), r.text)
    }

    // MARK: v0.2 — sélection par le détecteur d'objets (labels COCO)

    func testDetectorBottleSelection() {
        let bottle = selection([("bottle", 0.74)])
        let r1 = ask("Qu'est-ce que c'est ?", selection: bottle)
        XCTAssertTrue(r1.text.hasPrefix("C'est une bouteille (74"), r1.text)
        XCTAssertTrue(r1.text.contains("ne peux pas savoir"), r1.text)
        let r2 = ask("À quoi ça sert ?", selection: bottle)
        XCTAssertTrue(r2.text.hasPrefix("Une bouteille : sert à"), r2.text)
        XCTAssertTrue(r2.text.contains("liquide"), r2.text)
    }

    func testDetectorLabelsWithSpacesAndPlural() {
        let phone = ask("c'est quoi", selection: selection([("cell phone", 0.8)]))
        XCTAssertTrue(phone.text.hasPrefix("C'est un téléphone (80"), phone.text)
        let couch = ask("à quoi ça sert", selection: selection([("couch", 0.7)]))
        XCTAssertTrue(couch.text.hasPrefix("Un canapé : sert à s'asseoir"), couch.text)
        let skis = ask("c'est quoi", selection: selection([("skis", 0.8)]))
        XCTAssertTrue(skis.text.hasPrefix("Ce sont des skis (80"), skis.text)
        let skisUsage = ask("à quoi ça sert", selection: selection([("skis", 0.8)]))
        XCTAssertTrue(skisUsage.text.hasPrefix("Des skis : servent à glisser"), skisUsage.text)
    }

    func testMediumDetectorScoreStaysCautious() {
        let medium = ask("c'est quoi", selection: selection([("cup", 0.42)]))
        XCTAssertTrue(medium.text.hasPrefix("C'est probablement une tasse (42"), medium.text)
        let low = ask("c'est quoi", selection: selection([("cup", 0.3)]))
        XCTAssertTrue(low.text.contains("pas sûr"), low.text)
        let lowUsage = ask("à quoi ça sert", selection: selection([("cup", 0.3)]))
        XCTAssertFalse(lowUsage.text.contains("boire"), "abstention : pas d'usage affirmé")
    }

    func testPersonIsNeverIdentified() {
        let person = selection([("person", 0.95)])
        let r1 = ask("qu'est-ce que c'est", selection: person)
        XCTAssertEqual(r1.text, KnowledgeBase.personReply)
        XCTAssertTrue(r1.text.contains("identifier"))
        let r2 = ask("à quoi ça sert", selection: person)
        XCTAssertEqual(r2.text, KnowledgeBase.personUsageReply)
        XCTAssertFalse(r2.text.contains("sert à"))
    }

    // MARK: Minuteur

    func testStartTimerWhenNoneActive() {
        let r = ask("Lance un minuteur de cinq minutes")
        XCTAssertEqual(r.effect, .startTimer(seconds: 300))
        XCTAssertTrue(r.text.contains("5 minutes"), r.text)
        XCTAssertFalse(assistant.isAwaitingConfirmation)
    }

    func testReplacementNeedsConfirmationThenYes() {
        var timer = TimerEngine()
        timer.start(duration: 300, now: 0)
        let ask1 = ask("minuteur de 2 minutes", timer: timer, now: 10)
        XCTAssertEqual(ask1.effect, .none, "on ne remplace pas sans confirmation")
        XCTAssertTrue(ask1.text.contains("oui ou non"), ask1.text)
        XCTAssertTrue(ask1.text.contains("4:50"), ask1.text)
        XCTAssertTrue(assistant.isAwaitingConfirmation)

        let yes = ask("oui", timer: timer, now: 12)
        XCTAssertEqual(yes.effect, .startTimer(seconds: 120))
        XCTAssertFalse(assistant.isAwaitingConfirmation)

        let again = ask("oui", timer: timer, now: 13)
        XCTAssertEqual(again.effect, .none)
        XCTAssertTrue(again.text.contains("rien à confirmer"), again.text)
    }

    func testReplacementDenied() {
        var timer = TimerEngine()
        timer.start(duration: 300, now: 0)
        _ = ask("minuteur de 2 minutes", timer: timer, now: 10)
        let no = ask("non", timer: timer, now: 11)
        XCTAssertEqual(no.effect, .none)
        XCTAssertTrue(no.text.contains("garde"), no.text)
        XCTAssertFalse(assistant.isAwaitingConfirmation)
    }

    func testBareCancelDuringConfirmationMeansNo() {
        var timer = TimerEngine()
        timer.start(duration: 300, now: 0)
        _ = ask("minuteur de 2 minutes", timer: timer, now: 10)
        let r = ask("annule", timer: timer, now: 11)
        XCTAssertEqual(r.effect, .none, "le minuteur en cours n'est pas coupé")
        XCTAssertFalse(assistant.isAwaitingConfirmation)
        // Mais « annule le minuteur » reste explicite.
        _ = ask("minuteur de 2 minutes", timer: timer, now: 20)
        let explicit = ask("annule le minuteur", timer: timer, now: 21)
        XCTAssertEqual(explicit.effect, .cancelTimer)
        XCTAssertFalse(assistant.isAwaitingConfirmation)
    }

    func testConfirmationExpiresAndIsDroppedByOtherCommands() {
        var timer = TimerEngine()
        timer.start(duration: 600, now: 0)
        _ = ask("minuteur de 2 minutes", timer: timer, now: 10)
        XCTAssertEqual(ask("oui", timer: timer, now: 100).effect, .none, "confirmation périmée")

        _ = ask("minuteur de 2 minutes", timer: timer, now: 110)
        _ = ask("c'est quoi", timer: timer, now: 111)
        XCTAssertEqual(ask("oui", timer: timer, now: 112).effect, .none, "une autre demande abandonne la confirmation")

        _ = ask("minuteur de 2 minutes", timer: timer, now: 120)
        assistant.reset()
        XCTAssertFalse(assistant.isAwaitingConfirmation)
        XCTAssertEqual(ask("oui", timer: timer, now: 121).effect, .none)
    }

    func testDoubleSendIsIgnored() {
        // L'appelant a lancé le minuteur à t = 0 suite à la première demande ; la même phrase arrive encore.
        var timer = TimerEngine()
        let first = ask("Lance un minuteur de cinq minutes", timer: timer, now: 0)
        guard case .startTimer(let s) = first.effect else { return XCTFail() }
        timer.start(duration: s, now: 0)
        let second = ask("Lance un minuteur de cinq minutes", timer: timer, now: 0.8)
        XCTAssertEqual(second.effect, .none)
        XCTAssertTrue(second.text.contains("déjà lancé"), second.text)
        XCTAssertFalse(assistant.isAwaitingConfirmation)
        // Bien plus tard, la même demande devient une vraie demande de remplacement.
        let later = ask("Lance un minuteur de cinq minutes", timer: timer, now: 60)
        XCTAssertTrue(assistant.isAwaitingConfirmation)
        XCTAssertEqual(later.effect, .none)
    }

    func testFinishedTimerIsReplacedWithoutConfirmation() {
        var timer = TimerEngine()
        timer.start(duration: 60, now: 0)
        let r = ask("minuteur 3 minutes", timer: timer, now: 100)
        XCTAssertEqual(r.effect, .startTimer(seconds: 180))
    }

    func testCancelAndStatus() {
        XCTAssertEqual(ask("annule").effect, .none)
        XCTAssertTrue(ask("annule").text.contains("Aucun minuteur"))

        var timer = TimerEngine()
        timer.start(duration: 300, now: 0)
        let status = ask("combien de temps reste-t-il ?", timer: timer, now: 1.2)
        XCTAssertTrue(status.text.contains("4:59"), status.text)
        XCTAssertEqual(status.effect, .none)

        let cancel = ask("annule le minuteur", timer: timer, now: 2)
        XCTAssertEqual(cancel.effect, .cancelTimer)
        XCTAssertTrue(cancel.text.contains("annulé"), cancel.text)

        let finished = ask("temps restant", timer: timer, now: 400)
        XCTAssertTrue(finished.text.contains("terminé"), finished.text)
        XCTAssertTrue(ask("temps restant").text.contains("Aucun minuteur"))
    }

    func testMissingAndInvalidDuration() {
        let missing = ask("lance un minuteur")
        XCTAssertEqual(missing.effect, .none)
        XCTAssertTrue(missing.text.contains("combien de temps"), missing.text)
        let invalid = ask("minuteur de 0 minute")
        XCTAssertEqual(invalid.effect, .none)
        XCTAssertTrue(invalid.text.contains("invalide"), invalid.text)
        XCTAssertEqual(ask("minuteur de -5 minutes").effect, .none)
    }

    // MARK: Scène, effets simples, aide, inconnu

    func testDescribeScene() {
        let s = SceneSummary(handCount: 2, gestures: [.point, .pinch], motion: .stable, contextCount: 42)
        let r = ask("que vois-tu ?", scene: s)
        XCTAssertTrue(r.text.contains("2 mains"), r.text)
        XCTAssertTrue(r.text.contains("pointer") && r.text.contains("pincer"), r.text)
        XCTAssertTrue(r.text.contains("stable"), r.text)
        XCTAssertTrue(r.text.contains("42"), r.text)

        let empty = ask("décris la scène", scene: SceneSummary(handCount: 0, gestures: [], motion: .unknown, contextCount: 0))
        XCTAssertTrue(empty.text.contains("aucune main"), empty.text)

        let withObject = ask("que vois-tu", selection: selection([("cup", 0.9)]))
        XCTAssertTrue(withObject.text.contains("tasse"), withObject.text)
    }

    func testSimpleEffects() {
        XCTAssertEqual(ask("efface", selection: selection([("cup", 0.9)])).effect, .clearSelection)
        XCTAssertEqual(ask("pause").effect, .pauseAnalysis)
        XCTAssertEqual(ask("reprends").effect, .resumeAnalysis)
    }

    func testHelpAndUnknown() {
        let help = ask("aide")
        XCTAssertTrue(help.text.contains("minuteur"), help.text)
        XCTAssertEqual(help.effect, .none)

        let unknown = ask("blablabla")
        XCTAssertEqual(unknown.effect, .none)
        XCTAssertTrue(unknown.text.contains("aide"), unknown.text)
        XCTAssertTrue(ask("").text.contains("aide"))
        XCTAssertTrue(ask("mets le minuteur en pause").text.contains("pause"))

        XCTAssertFalse(Assistant.greeting.isEmpty)
    }
}
