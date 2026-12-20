import XCTest
@testable import NexusCore

/// v0.3 — l'assistant utilise `SelectionContext.guess` (vocabulaire ouvert, objet appris) à la place de `labels`.
final class AssistantGuessTests: XCTestCase {
    private var assistant: Assistant!
    private let scene = SceneSummary(handCount: 1, gestures: [.pinch], motion: .stable, contextCount: 3)

    override func setUp() {
        super.setUp()
        assistant = Assistant()
    }

    private func ask(_ text: String, _ selection: SelectionContext?) -> AssistantReply {
        assistant.handle(text, selection: selection, timer: TimerEngine(), scene: scene, now: 0)
    }

    private func mug(_ score: Double, usage: String? = "Sert à boire des boissons chaudes ; plus grand qu'une tasse.") -> ObjectGuess {
        ObjectGuess(id: "mug", name: "mug", article: "un mug", category: "Cuisine et vaisselle", usage: usage,
                    score: score, similarity: 0.3, source: .vocabulary)
    }

    private func sel(_ g: ObjectGuess?, tracking: Bool = true, alternatives: [String] = [],
                     labels: [LabelScore] = []) -> SelectionContext {
        SelectionContext(selectionID: 1, labels: labels, isTracking: tracking, guess: g, alternatives: alternatives)
    }

    func testDefaultInitKeepsV02Behaviour() {
        let s = SelectionContext(selectionID: 1, labels: [LabelScore(identifier: "cup", confidence: 0.82)], isTracking: true)
        XCTAssertNil(s.guess)
        XCTAssertEqual(s.alternatives, [])
        XCTAssertTrue(ask("c'est quoi", s).text.contains("une tasse"))
    }

    func testConfidentGuessWithCategory() {
        let r = ask("Qu'est-ce que c'est ?", sel(mug(0.82)))
        XCTAssertTrue(r.text.hasPrefix("C'est un mug (82\u{00A0}%)."), r.text)
        XCTAssertTrue(r.text.contains("Catégorie : Cuisine et vaisselle."), r.text)
        XCTAssertFalse(r.text.contains("probablement"), r.text)
    }

    func testGuessHasPriorityOverLabels() {
        let s = sel(mug(0.9), labels: [LabelScore(identifier: "wood", confidence: 0.9)])
        XCTAssertTrue(ask("c'est quoi", s).text.contains("un mug"))
    }

    func testMediumConfidenceMentionsAlternatives() {
        let r = ask("c'est quoi", sel(mug(0.42), alternatives: ["une tasse", "un bol", "un verre"]))
        XCTAssertTrue(r.text.contains("probablement un mug (42"), r.text)
        XCTAssertTrue(r.text.contains("une tasse ou un bol"), r.text)
        XCTAssertFalse(r.text.contains("un verre"), "au plus 2 alternatives : \(r.text)")
        // Sans alternative : pas de « ou peut-être ».
        let r2 = ask("c'est quoi", sel(mug(0.42)))
        XCTAssertFalse(r2.text.contains("Ou peut-être"), r2.text)
    }

    func testLowConfidenceIsUncertain() {
        let r = ask("c'est quoi", sel(mug(0.2), alternatives: ["une tasse"]))
        XCTAssertTrue(r.text.hasPrefix("Je ne suis pas sûr"), r.text)
        XCTAssertTrue(r.text.contains("un mug") && r.text.contains("une tasse"), r.text)
        let u = ask("à quoi ça sert", sel(mug(0.2)))
        XCTAssertTrue(u.text.contains("pas sûr"), u.text)
        XCTAssertFalse(u.text.contains("boire"), "abstention : \(u.text)")
    }

    func testUsageFromGuess() {
        let r = ask("à quoi ça sert ?", sel(mug(0.8)))
        XCTAssertEqual(r.text, "Un mug : sert à boire des boissons chaudes ; plus grand qu'une tasse.")
        let medium = ask("à quoi ça sert ?", sel(mug(0.4)))
        XCTAssertTrue(medium.text.hasPrefix("Probablement un mug : sert à boire"), medium.text)
    }

    func testUsageFallsBackToBuiltinFicheForDetectorGuess() {
        let g = ObjectGuess(id: "cup", name: "tasse", article: "une tasse", category: nil, usage: nil,
                            score: 0.7, similarity: 0, source: .detector)
        XCTAssertTrue(ask("à quoi ça sert", sel(g)).text.hasPrefix("Une tasse : sert à boire"))
        let unknown = ObjectGuess(id: "object", name: "objet", article: "un objet", category: nil, usage: nil,
                                  score: 0.7, similarity: 0, source: .detector)
        XCTAssertTrue(ask("à quoi ça sert", sel(unknown)).text.contains("pas de fiche"))
    }

    func testTaughtObject() {
        let g = ObjectGuess(id: "taught:42", name: "ma gourde", article: "ma gourde", category: "Objet appris",
                            usage: nil, score: 0.9, similarity: 0.93, source: .taught)
        XCTAssertEqual(ask("c'est quoi", sel(g)).text, "C'est ma gourde (objet que vous m'avez appris).")
        XCTAssertTrue(ask("à quoi ça sert", sel(g)).text.contains("objet que vous m'avez appris"))
        XCTAssertTrue(ask("c'est quoi", sel(g, tracking: false)).text.contains("perdu de vue"))
    }

    func testLostTargetWithGuess() {
        let r = ask("c'est quoi", sel(mug(0.8), tracking: false))
        XCTAssertTrue(r.text.contains("perdu de vue") && r.text.contains("probablement un mug"), r.text)
        let u = ask("à quoi ça sert", sel(mug(0.8), tracking: false))
        XCTAssertTrue(u.text.hasPrefix("Je ne le vois plus"), u.text)
        let low = ask("c'est quoi", sel(mug(0.1), tracking: false))
        XCTAssertEqual(low.text, "J'ai perdu l'objet de vue. Sélectionnez-le à nouveau.")
    }

    func testPersonGuessNeverIdentifies() {
        let g = ObjectGuess(id: "person", name: "personne", article: "une personne", category: nil, usage: nil,
                            score: 0.9, similarity: 0, source: .detector)
        XCTAssertEqual(ask("c'est quoi", sel(g)).text, KnowledgeBase.personReply)
        XCTAssertEqual(ask("à quoi ça sert", sel(g)).text, KnowledgeBase.personUsageReply)
    }

    func testPluralArticle() {
        let g = ObjectGuess(id: "skis", name: "skis", article: "des skis", category: "Sport et loisirs",
                            usage: "Servent à glisser sur la neige.", score: 0.7, similarity: 0.3, source: .vocabulary)
        XCTAssertTrue(ask("c'est quoi", sel(g)).text.hasPrefix("Ce sont des skis"))
    }

    func testDescribeSceneUsesGuessName() {
        let r = ask("que vois-tu", sel(mug(0.8)))
        XCTAssertTrue(r.text.contains("Objet suivi : mug."), r.text)
    }

    func testKnowledgeFicheForGuess() {
        let kb = KnowledgeBase.shared
        let f = kb.fiche(for: mug(0.8))
        XCTAssertEqual(f?.name, "mug")
        XCTAssertEqual(f?.withArticle, "un mug")
        XCTAssertEqual(f?.summary, "Catégorie : Cuisine et vaisselle.")
        XCTAssertTrue(f?.usage.hasPrefix("Sert à boire") ?? false)
        // Sans usage : fiche embarquée de l'identifiant.
        let cup = ObjectGuess(id: "cup", name: "tasse", article: "une tasse", category: nil, usage: nil,
                              score: 0.7, similarity: 0, source: .detector)
        XCTAssertEqual(kb.fiche(for: cup)?.key, "cup")
        let taught = ObjectGuess(id: "taught:1", name: "x", article: "x", category: nil, usage: "Sert à tout.",
                                 score: 0.9, similarity: 0.9, source: .taught)
        XCTAssertNil(kb.fiche(for: taught))
        let person = ObjectGuess(id: "person", name: "personne", article: "une personne", category: nil,
                                 usage: "x", score: 0.9, similarity: 0, source: .detector)
        XCTAssertNil(kb.fiche(for: person))
        // L'ancienne surcharge (identifiant texte) reste disponible.
        XCTAssertEqual(kb.fiche(for: "cup")?.name, "tasse")
    }
}
